@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// A troca com a Escalibur Cold: as mesmas fontes da quente (decisao do dono, 27/11/2026: a fria faz tudo o que a quente faz,
/// so muda quem assina), a divisao entre elas, e o prazo dos routers que aguenta encostar, revisar e ler o QR.
@Suite("Motor EVM: troca pela Escalibur Cold")
struct EVMColdTradeTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness

    static func coldRequest(amount: BigUInt = F.amount) throws -> TradeRequest {
        TradeRequest(walletID: UUID(), chain: .base, account: try EVMTestAccounts.testAccount(on: .base), sell: F.usdc,
                     buy: .native(.base), amountIn: amount, slippageBasisPoints: 50, acceptsUnanchored: true, signsOnColdDevice: true)
    }

    /// Todas as respostas gravadas: a maior calldata, a da De1 (6.212 B), cabe nos 8.192 que o aparelho le numa troca.
    static func readable() throws -> [TradeProposal] { try F.proposals() }

    @Test("Com a fria, as fontes sao as da quente: os agregadores e a Uniswap sao consultados e a escolhida e a mesma")
    func mesmasFontes() async throws {
        #expect(!(try F.request()).signsOnColdDevice)
        let coldCounter = EVMCallCounter()
        let cold = try await H.engine(sources: try H.sources(coldCounter, proposals: try Self.readable()), transport: try H.baseTransport())
            .quote(try Self.coldRequest())
        let hotCounter = EVMCallCounter()
        let hot = try await H.engine(sources: try H.sources(hotCounter, proposals: try Self.readable()), transport: try H.baseTransport())
            .quote(F.request(acceptsUnanchored: true))
        #expect(cold.legs.map(\.provider) == hot.legs.map(\.provider))
        #expect(Set(cold.alternatives.map(\.provider)) == Set(hot.alternatives.map(\.provider)))
        for proposal in try Self.readable() {
            #expect(await coldCounter.count(proposal.provider.rawValue) == (await hotCounter.count(proposal.provider.rawValue)), "\(proposal.provider)")
        }
        // A escolhida nesta rodada nao e um router local: e um agregador, que a fria agora assina.
        #expect(cold.legs.allSatisfy { EVMTradeQuoteMapping.provider(named: $0.provider) != .pancakeswap })
    }

    @Test("Fontes da fria por rede: as sete do aparelho, cada uma nas redes dele; Unichain e Sonic desde 27/11; X Layer sem nenhuma")
    func fontesPorRede() async throws {
        #expect(TradeRequest.coldSignableProviders == [.pancakeswap, .shibaswap, .uniswap, .velora, .kyberSwap, .lifi, .de1])
        #expect(TradeRequest.coldProviders(on: .base) == TradeRequest.coldSignableProviders)
        #expect(TradeRequest.coldProviders(on: .linea) == [.pancakeswap, .shibaswap, .uniswap, .kyberSwap, .de1])
        #expect(TradeRequest.coldProviders(on: .plasma) == [.pancakeswap, .shibaswap, .kyberSwap])
        #expect(TradeRequest.coldProviders(on: .unichain) == [.pancakeswap, .shibaswap, .uniswap, .velora, .kyberSwap, .de1])
        #expect(TradeRequest.coldProviders(on: .sonic) == [.pancakeswap, .shibaswap, .kyberSwap, .lifi])
        #expect(TradeRequest.coldProviders(on: .xlayer).isEmpty)
        #expect(TradeRequest.coldMaximumCalldata == 8_192)
    }

    @Test("Com a fria, a rota da De1 de 6.212 B (acima da assinatura generica, abaixo dos 8.192 da troca) vira cotacao")
    func rotaDaDe1() async throws {
        let de1 = try F.proposals().filter { $0.provider == .de1 }
        let size = try #require(de1.first).data.count
        #expect(size > 6_144 && size <= TradeRequest.coldMaximumCalldata)
        let engine = H.engine(sources: try H.sources(EVMCallCounter(), proposals: de1), transport: try H.baseTransport())
        let quote = try await engine.makeQuote(try Self.coldRequest())
        #expect(quote.legs.first.flatMap { EVMTradeQuoteMapping.provider(named: $0.provider) } == .de1)
    }

    @Test("Com a fria e nenhuma fonte com rota: o mesmo erro da quente")
    func semRota() async throws {
        let engine = H.engine(sources: try H.sources(EVMCallCounter(), proposals: []), transport: try H.baseTransport())
        await #expect(throws: EVMEngineFailure.noQuote) { _ = try await engine.makeQuote(try Self.coldRequest()) }
        await #expect(throws: EVMEngineFailure.noQuote) { _ = try await engine.makeQuote(F.request(acceptsUnanchored: true)) }
    }

    @Test("Prazo dos routers: 20 minutos com a fria, 10 na quente, e a perna de uma divisao herda o da intencao")
    func prazo() throws {
        #expect(TradeIntent.hotRouterDeadline == 600 && TradeIntent.coldRouterDeadline == 1200)
        #expect(TradeIntent.coldRouterDeadline <= TradeValidator.maxDeadline)
        let fria = try EVMTradeContext(try Self.coldRequest(), chain: .base)
        #expect(fria.intent.routerDeadline == 1200 && fria.quoteIntent.routerDeadline == 1200)
        #expect(try fria.intent.withAmount(1).routerDeadline == 1200)
        let quente = try EVMTradeContext(try F.request(), chain: .base)
        #expect(quente.intent.routerDeadline == 600 && quente.quoteIntent.routerDeadline == 600)
        // O cache da cotacao separa as duas.
        #expect(TradeAggregator.cacheKey(fria.intent, nil) != TradeAggregator.cacheKey(quente.intent, nil))
    }

    @Test("A calldata da PancakeSwap e da ShibaSwap com o prazo de 20 minutos passa pelo validador; acima disso, recusa")
    func prazoNaCalldata() throws {
        var intent = try F.intent()
        intent.routerDeadline = TradeIntent.coldRouterDeadline
        let deployment = try #require(PancakeDeployment.on(.base))
        func proposta(_ seconds: TimeInterval) throws -> TradeProposal {
            let built = try PancakeCalldata.encode(route: .v3(tokens: [F.usdcToken.contract, deployment.wrappedNative], fees: [500]), intent: intent,
                                                   minimumOut: intent.minimumOut(forExpected: 1_100), deadline: UInt64(Date().addingTimeInterval(seconds).timeIntervalSince1970),
                                                   deployment: deployment)
            return TradeProposal(provider: .pancakeswap, chainID: 8453, from: intent.owner, to: deployment.router, value: built.value, data: built.data,
                                 expectedOut: 1_100, spender: deployment.router, gasEstimate: 170_000, routeSources: nil, reportedPriceImpactBps: nil)
        }
        let valida = try TradeValidator.validate(try proposta(intent.routerDeadline - 1), intent: intent)
        #expect(valida.decoded.deadline != nil)
        #expect(throws: TradeRefusal.self) { try TradeValidator.validate(try proposta(intent.routerDeadline + 120), intent: intent) }
    }

    // MARK: A ordem imediata da CoW

    /// A CoW contra a melhor das fontes que o aparelho le (`readable`).
    static func coldEngine(cowFactor: Int) throws -> (EVMTradeEngine, BigUInt) {
        let best = try #require(try Self.readable().map(\.expectedOut).max())
        let cowOut = best * BigUInt(cowFactor) / BigUInt(1_000)
        let engine = H.engine(cow: FakeCoW(quotes: [F.amount: cowOut]), sources: try H.sources(EVMCallCounter(), proposals: try Self.readable()),
                              transport: try H.baseTransport())
        return (engine, cowOut)
    }

    @Test("Com a fria e a CoW na rede: a CoW garante mais que a melhor fonte e vira a ordem imediata, com as fontes de alternativa")
    func cowGanha() async throws {
        let (engine, cowOut) = try Self.coldEngine(cowFactor: 1_020)
        let quote = try await engine.quote(try Self.coldRequest())
        #expect(quote.execution == .order)
        #expect(quote.legs.count == 1 && quote.legs[0].provider == EVMTradeEngine.coldCoWProvider)
        #expect(quote.minimumOut == (try F.intent()).minimumOut(forExpected: cowOut))
        #expect(quote.alternatives.contains { EVMTradeQuoteMapping.provider(named: $0.provider) != nil })
    }

    @Test("Com a fria: a melhor fonte garante mais que a CoW e fica a transacao")
    func routerGanha() async throws {
        let (engine, _) = try Self.coldEngine(cowFactor: 970)
        let quote = try await engine.quote(try Self.coldRequest())
        #expect(quote.execution == .transactions)
        #expect(quote.legs.allSatisfy { EVMTradeQuoteMapping.provider(named: $0.provider) != nil })
    }

    @Test("O plano da ordem imediata da fria: Order de venda, para o dono, sem taxa, valendo 30 minutos, com o minimo da cotacao")
    func planoDaOrdemImediata() async throws {
        let (engine, _) = try Self.coldEngine(cowFactor: 1_020)
        let request = try Self.coldRequest()
        let quote = try await engine.quote(request)
        let plan = try await engine.plan(request, quote: quote)
        #expect(plan.review.kind == .swap && !plan.review.title.hasSuffix("em partes"))
        #expect(plan.review.lines.contains { $0.label == "Prazo" && $0.value.hasPrefix("30 minutos") })
        let order = try #require(plan.transactions.last as? EIP712ValidatedMessage)
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)
        #expect(order.typedData.message["receiver"] == .string(owner.checksummed))
        #expect(order.typedData.message["kind"] == .string("sell") && order.typedData.message["feeAmount"] == .string("0"))
        #expect(order.typedData.message["buyAmount"] == .string(quote.minimumOut.decimalString))
        #expect(order.typedData.message["partiallyFillable"] == .bool(true))
        if case .number(let text)? = order.typedData.message["validTo"], let validTo = Double(text) {
            #expect(abs(validTo - Date().timeIntervalSince1970 - CoWProtocol.instantValidity) < 30)
        } else {
            Issue.record("validTo")
        }
        // A cotacao da ordem imediata so planeja com a fria.
        await #expect(throws: (any Error).self) { _ = try await engine.plan(try F.request(acceptsUnanchored: true), quote: quote) }
    }

    // MARK: "Assinar tudo na Cold"

    static let carteira = UUID()

    static func limit(_ batch: LimitOrderRequest.LimitOrderBatch?, sell: Asset = F.usdc, minimum: String = "40000000000000000") throws -> LimitOrderRequest {
        LimitOrderRequest(walletID: carteira, chain: .base, account: try EVMTestAccounts.testAccount(on: .base), sell: sell, buy: sell == F.usdc ? .native(.base) : F.usdc,
                          amountIn: F.amount, minimumOut: BigUInt(decimal: minimum)!, validFor: 7 * 86_400, batch: batch)
    }

    @Test("Lista Para assinar: a primeira do token autoriza a soma exata, a seguinte nao autoriza de novo, os nonces seguem")
    func listaJunta() async throws {
        let cow = FakeCoW()
        let engine = H.engine(cow: cow, sources: [], transport: try H.baseTransport())
        let a = try await engine.planLimitOrder(try Self.limit(.init(othersSelling: F.amount, allowanceCoveredByEarlier: false, plannedAhead: 0)))
        let b = try await engine.planLimitOrder(try Self.limit(.init(othersSelling: F.amount, allowanceCoveredByEarlier: true, plannedAhead: 1),
                                                               minimum: "41000000000000000"))
        let approve = try #require(a.transactions.first as? EVMTransaction)
        #expect(a.transactions.count == 2 && approve.data == ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: F.amount * BigUInt(2)))
        #expect(b.transactions.count == 1 && b.transactions[0] is EIP712ValidatedMessage)
        // Outra autorizacao depois da primeira: o nonce seguinte.
        let c = try await engine.planLimitOrder(try Self.limit(.init(othersSelling: 0, allowanceCoveredByEarlier: false, plannedAhead: 1)))
        let approveC = try #require(c.transactions.first as? EVMTransaction)
        #expect(approveC.nonce == approve.nonce + 1)

        let junto = try SigningPlan.limitOrderBatch([a, b])
        #expect(junto.transactions.count == 3 && junto.review.kind == .limitOrder && junto.review.title == "2 ordens limite")
        #expect(throws: SigningPlan.CompositionError.self) { try SigningPlan.limitOrderBatch([]) }

        // Enviadas na ordem da lista, depois de assinadas todas: a autorizacao da soma e as duas ordens.
        let ra = try await engine.submit(try EVMTestAccounts.sign(a), plan: a)
        let rb = try await engine.submit(try EVMTestAccounts.sign(b), plan: b)
        #expect(ra.count == 1 && rb.count == 1 && ra != rb)
        #expect(await cow.submitted.count == 2)
    }

    @Test("Lista Para assinar: vender a moeda nativa nao entra junto (o embrulho e por ordem)")
    func listaSemNativo() async throws {
        let engine = H.engine(cow: FakeCoW(), sources: [], transport: try H.baseTransport())
        let nativo = LimitOrderRequest(walletID: UUID(), chain: .base, account: try EVMTestAccounts.testAccount(on: .base), sell: .native(.base),
                                       buy: F.usdc, amountIn: 1_000_000_000_000_000, minimumOut: 1_000_000, validFor: 7 * 86_400,
                                       batch: .init(othersSelling: 0, allowanceCoveredByEarlier: false, plannedAhead: 0))
        await #expect(throws: (any Error).self) { _ = try await engine.planLimitOrder(nativo) }
    }

    // MARK: Folga do prazo pela calldata

    @Test("A folga da fria sai do prazo gravado na calldata (menos 60 s), da PancakeSwap, da ShibaSwap e da Uniswap; sem prazo legivel, da hora do plano")
    func folgaPeloPrazoReal() throws {
        let intent = try F.intent()
        let deployment = try #require(PancakeDeployment.on(.base))
        let prazo: UInt64 = 1_900_000_000
        let pancake = try PancakeCalldata.encode(route: .v3(tokens: [F.usdcToken.contract, deployment.wrappedNative], fees: [500]), intent: intent,
                                                 minimumOut: 1, deadline: prazo, deployment: deployment)
        #expect(TradeRouterDeadline.read(pancake.data) == prazo)
        let plano = Date(timeIntervalSince1970: 1_000)
        #expect(TradeRouterDeadline.broadcastCutoff(data: pancake.data, planCreatedAt: plano) == Date(timeIntervalSince1970: TimeInterval(prazo) - 60))

        let weth = try EVMAddress("0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2")
        let shiba = try ShibaSwapCalldata.encode(path: [F.usdcToken.contract, weth], intent: intent, minimumOut: 1, deadline: prazo + 7)
        #expect(TradeRouterDeadline.read(shiba.data) == prazo + 7)
        #expect(TradeRouterDeadline.broadcastCutoff(data: shiba.data, planCreatedAt: plano) == Date(timeIntervalSince1970: TimeInterval(prazo + 7) - 60))

        // O Universal Router da Uniswap: o prazo e o terceiro argumento do execute.
        let uniswap = try UniswapCalldata.execute.encodeCall([.bytes([0x00]), .array([.bytes([])]), .uint(BigUInt(prazo + 9))])
        #expect(TradeRouterDeadline.read(uniswap) == prazo + 9)

        // Outro formato (um agregador, ou bytes quaisquer): sem prazo legivel, 19 minutos da hora do plano.
        #expect(TradeRouterDeadline.read([0x12, 0x34, 0x56, 0x78, 0]) == nil)
        #expect(TradeRouterDeadline.broadcastCutoff(data: [0x12, 0x34, 0x56, 0x78], planCreatedAt: plano)
                == plano.addingTimeInterval(TradeIntent.coldRouterDeadline - 60))
        // A calldata que o cliente monta com o prazo da fria: o corte fica 19 minutos depois da cotacao, nao do plano.
        var fria = intent
        fria.routerDeadline = TradeIntent.coldRouterDeadline
        let agora = Date()
        let montada = try PancakeCalldata.encode(route: .v3(tokens: [F.usdcToken.contract, deployment.wrappedNative], fees: [500]), intent: fria,
                                                 minimumOut: 1, deadline: UInt64(agora.addingTimeInterval(fria.routerDeadline).timeIntervalSince1970),
                                                 deployment: deployment)
        let corte = TradeRouterDeadline.broadcastCutoff(data: montada.data, planCreatedAt: agora.addingTimeInterval(90))
        #expect(abs(corte.timeIntervalSince(agora) - (19 * 60)) < 2)
    }
}
