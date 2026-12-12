@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// O provedor que trocou o contrato atras do router depois desta versao do app (a LI.FI trocou a GenericSwapFacetV3 das
/// oito redes; pentest final de 07/12/2026). A cotacao dele passava no validador, ganhava o ranking e so era recusada ao
/// revisar, no lugar da troca; numa divisao, derrubava a troca inteira. Agora sai da rodada na cotacao, e, se so o plano
/// ve a troca do contrato, a troca vai pela proxima rota. Nada e assinado para o contrato que nao e o fixado.
@Suite("Motor EVM: contrato do router diferente do fixado")
struct EVMTradeRouterPinTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness

    static let refused = SendEngineError.message("O contrato do provedor não confere com o que a carteira conhece. Troca bloqueada.")

    @Test("Cotacao: o provedor com o contrato trocado nem entra no ranking nem nas alternativas; os outros seguem")
    func quoteDropsChangedPin() async throws {
        let state = FakeTradeChain()
        await state.setChangedPins([.lifi])
        let engine = H.engine(state: state, sources: try H.sources(EVMCallCounter()), transport: try H.baseTransport())
        let quote = try await engine.quote(F.request(acceptsUnanchored: true))
        let named = quote.legs.map(\.provider) + quote.alternatives.map(\.provider)
        #expect(!named.contains("LI.FI"))
        #expect(named.contains("Velora") && named.contains("KyberSwap") && named.contains("De¹"))
        // So os routers com pin sao lidos (LI.FI e De¹ na Base).
        #expect(await state.quotePinChecks == 2)

        // A leitura repete a cada cotacao da tela, inclusive a da rodada guardada: ela nao conta falha no disjuntor
        // (revisao de 08/12/2026: tres leituras tiravam o provedor de todos os pares por 60 segundos).
        for _ in 0..<4 { _ = try await engine.quote(F.request(acceptsUnanchored: true)) }
        #expect(await state.quotePinChecks == 10)
        #expect(await engine.services.aggregator.pool.available().map(\.name).contains(TradeProvider.lifi.rawValue))

        // Sem contrato trocado, a LI.FI esta na rodada.
        let clean = H.engine(sources: try H.sources(EVMCallCounter()), transport: try H.baseTransport())
        let full = try await clean.quote(F.request(acceptsUnanchored: true))
        #expect((full.legs.map(\.provider) + full.alternatives.map(\.provider)).contains("LI.FI"))
    }

    @Test("Cotacao: o unico provedor da rodada com o contrato trocado nao cota")
    func quoteWithOnlyChangedPin() async throws {
        let state = FakeTradeChain()
        await state.setChangedPins([.lifi])
        let lifi = try #require(try F.proposals().first { $0.provider == .lifi })
        let engine = H.engine(state: state, sources: try H.sources(EVMCallCounter(), proposals: [lifi]), transport: try H.baseTransport())
        await #expect(throws: SendEngineError.self) { _ = try await engine.quote(F.request(acceptsUnanchored: true)) }
    }

    /// A cotacao em que o dono escolheu a LI.FI, com a leitura do pin falhando na cotacao (o no fora do ar): a LI.FI fica
    /// na rodada, e so o plano ve o contrato trocado.
    static func chosenLiFi(_ engine: EVMTradeEngine, _ request: TradeRequest) async throws -> TradeQuote {
        let quote = try await engine.quote(request)
        if quote.legs.map(\.provider) == ["LI.FI"] { return quote }
        let lifi = try #require(quote.alternatives.first { $0.provider == "LI.FI" })
        return try #require(quote.choosing(lifi))
    }

    @Test("Plano: o contrato trocado so visto no plano manda a troca pela proxima cotacao, e a revisao diz qual executa")
    func planReroutes() async throws {
        let state = FakeTradeChain()
        await state.setChangedPins([.lifi], readableAtQuote: false)
        let engine = H.engine(state: state, sources: try H.sources(EVMCallCounter()), transport: try H.baseTransport())
        let request = try F.request(acceptsUnanchored: true)
        let quote = try await Self.chosenLiFi(engine, request)
        #expect(!quote.alternatives.isEmpty)

        let plan = try await engine.plan(request, quote: quote)
        let reads = await state.reads.map(\.provider)
        let fallback = try #require(reads.last)
        #expect(reads.first == .lifi && fallback != .lifi)
        let swap = try #require(plan.transactions.last as? EVMTransaction)
        #expect(swap.to == TradeAllowlist.router(for: fallback, on: .base)?.address)
        #expect(swap.to != TradeAllowlist.lifiDiamond)
        #expect(plan.transactions.allSatisfy { ($0 as? EVMTransaction)?.to != TradeAllowlist.lifiDiamond })
        #expect(plan.review.lines.contains { $0.label == "Provedor" && $0.value == fallback.displayName })
        let note = try #require(plan.review.lines.first { $0.label == "Rota escolhida" })
        #expect(note.value == "O contrato da LI.FI não confere com o que a carteira conhece. Escolhemos a próxima melhor cotação, a da \(fallback.displayName), que passou na simulação.")
        #expect(!note.value.contains("\u{2014}"))
        let labels = plan.review.lines.map(\.label)
        #expect(labels.firstIndex(of: "Rota escolhida") == labels.firstIndex(of: "Provedor").map { $0 + 1 })
    }

    @Test("Plano: sem outra rota que passe, a recusa de sempre, e nada e assinado para o contrato trocado")
    func planRefusesWithoutAlternative() async throws {
        // Todos os routers com pin trocados e as outras rotas revertendo na simulacao.
        let state = FakeTradeChain(failingSimulationProviders: Set(TradeProvider.allCases).subtracting([.lifi, .de1]))
        await state.setChangedPins([.lifi, .de1], readableAtQuote: false)
        let engine = H.engine(state: state, sources: try H.sources(EVMCallCounter()), transport: try H.baseTransport())
        let request = try F.request(acceptsUnanchored: true)
        let quote = try await Self.chosenLiFi(engine, request)
        await #expect(throws: Self.refused) { _ = try await engine.plan(request, quote: quote) }
    }

    @Test("Divisao: a perna com o contrato trocado nao derruba a troca; ela vai inteira por outra cotacao")
    func splitReroutes() async throws {
        let counter = EVMCallCounter()
        let total = F.amount * BigUInt(2)
        let velora = try F.validated(.velora)
        let lifi = try F.validated(.lifi)
        let quote = TradeQuote(
            sell: F.usdc, buy: .native(.base), amountIn: total, expectedOut: velora.expectedOut + lifi.expectedOut,
            minimumOut: velora.guaranteedOut + lifi.guaranteedOut, priceImpactPercent: nil, networkFees: [], providerFeeNote: nil,
            legs: [
                .init(provider: "Velora", fraction: 0.5, amountIn: F.amount, expectedOut: velora.expectedOut),
                .init(provider: "LI.FI", fraction: 0.5, amountIn: F.amount, expectedOut: lifi.expectedOut),
            ],
            alternatives: [.init(provider: "LI.FI", out: 0), .init(provider: "PancakeSwap", out: 0)], providersCompared: 4, needsApproval: true,
            expiresAt: .now.addingTimeInterval(60)
        )
        // A PancakeSwap cota os 200 USDC inteiros, com o mesmo estimado somado das duas pernas.
        let single = try EVMTradeEngineTests.pancake(amount: total, expectedOut: quote.expectedOut)
        let proposals = try F.proposals().filter { [.velora, .lifi].contains($0.provider) }
        let sources = try H.sources(counter, proposals: proposals)
            + [RecordedQuoteSource(provider: .pancakeswap, proposal: single, amountIn: total, counter: counter)]

        let state = FakeTradeChain(tokenBalance: BigUInt(250_000_000))
        await state.setChangedPins([.lifi], readableAtQuote: false)
        let engine = H.engine(state: state, sources: sources, transport: try H.baseTransport())
        let plan = try await engine.plan(try F.request(amount: total, acceptsUnanchored: true), quote: quote)
        #expect(await state.reads.map(\.provider) == [.velora, .lifi, .pancakeswap])
        // A divisao nao chegou a ser simulada em sequencia: parou na perna do contrato trocado.
        #expect(await state.sequences.isEmpty)
        let swap = try #require(plan.transactions.last as? EVMTransaction)
        #expect(plan.transactions.count == 2 && swap.to == TradeAllowlist.router(for: .pancakeswap, on: .base)?.address)
        #expect(plan.transactions.allSatisfy { ($0 as? EVMTransaction)?.to != TradeAllowlist.lifiDiamond })
        #expect(plan.review.lines.contains {
            $0.label == "Rota escolhida" && $0.value.hasPrefix("O contrato da LI.FI não confere com o que a carteira conhece. Escolhemos a próxima melhor cotação, a da PancakeSwap")
        })
    }

    @Test("O que conta como recusa do contrato do router, e o que conta como recusa da simulacao")
    func classification() {
        let address = F.pool
        for refusal in [TradeRefusal.routerHasNoCode, .routerPinMissing, .routerPinMismatch(found: address)] {
            #expect(EVMTradeEngine.failedRouterPin(refusal) && !EVMTradeEngine.failedInSimulation(refusal))
        }
        #expect(EVMTradeEngine.failedInSimulation(.simulationLeftAtRouter(token: address)))
        for refusal in [TradeRefusal.quoteExpired, .ownerMismatch, .riskNotConfirmed, .simulationUnavailable, .insufficientTokenBalance(needed: 2, available: 1)] {
            #expect(!EVMTradeEngine.failedRouterPin(refusal) && !EVMTradeEngine.failedInSimulation(refusal))
        }
    }

    @Test("A rodada sem um provedor: sai do ranking e passa a constar como recusado")
    func excluding() async throws {
        let aggregator = TradeAggregator(sources: try H.sources(EVMCallCounter()))
        let set = await aggregator.quote(try F.intent(), market: .none, costs: TradeCostModel(gasPriceWei: 6_000_000, l1FeePerTransactionWei: F.l1Fee, nativeToBuy: .identity))
        #expect(set.ranked.contains { $0.quote.provider == .lifi })
        let without = set.excluding([.lifi, .shibaswap]) { .refused($0, .routerPinMissing) }
        #expect(!without.ranked.contains { $0.quote.provider == .lifi } && without.ranked.count == set.ranked.count - 1)
        #expect(without.failures[.lifi] == .refused(.lifi, .routerPinMissing))
        // Quem nao estava no ranking nao ganha falha nova.
        #expect(without.failures[.shibaswap] == set.failures[.shibaswap])
        #expect(without.ranked.map(\.quote.provider) == set.ranked.map(\.quote.provider).filter { $0 != .lifi })
    }
}
