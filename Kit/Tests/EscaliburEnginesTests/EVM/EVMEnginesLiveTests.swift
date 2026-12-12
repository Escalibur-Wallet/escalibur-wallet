import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines

/// Os motores EVM contra os provedores reais, so com ESCALIBUR_REDE=1. **So leitura: nada
/// e assinado nem transmitido.** Os planos saem com o estado real e param antes do
/// assinador.
///
/// A conta e a "Binance 8" (0xF977...aceC), carteira quente de exchange com saldo nativo e
/// USDC na Base e na Ethereum, sem codigo; a chave publica foi recuperada de uma
/// assinatura na cadeia (ver `EVMTestAccounts`). O destino e a "Binance 14", sem codigo.
/// A chave da EIP-155 nao entra aqui: o endereco dela tem delegacao para um sweeper.
@Suite("Motores EVM ao vivo", .enabled(if: ProcessInfo.processInfo.environment["ESCALIBUR_REDE"] == "1"), .serialized)
struct EVMEnginesLiveTests {
    typealias A = EVMTestAccounts

    /// O detalhe so sai com ESCALIBUR_REDE_DETALHE=1.
    static func note(_ text: @autoclosure () -> String) {
        if ProcessInfo.processInfo.environment["ESCALIBUR_REDE_DETALHE"] == "1" { print("[ao vivo] " + text()) }
    }

    static func usdc(_ chain: Chain) throws -> Asset {
        try #require(TokenRegistry.assets(on: chain).first { $0.symbol == "USDC" })
    }

    static func send(_ chain: Chain, asset: Asset, amount: BigUInt, sendAll: Bool = false) -> SendRequest {
        SendRequest(walletID: UUID(), chain: chain, asset: asset, account: A.binance8(on: chain), destination: A.binance14.checksummed,
                    tag: nil, amount: amount, sendAll: sendAll, feeLevel: .normal, utxoUsage: nil)
    }

    @Test("Envio com estado real na Base e na Ethereum: nativo e USDC, destino conferido no plano", arguments: [Chain.base, .ethereum])
    func sendPlans(chain: Chain) async throws {
        let engine = try #require(SendEngines.engine(for: chain))
        let info = try await engine.destination(A.binance14.checksummed, chain: chain)
        #expect(!info.isContract)

        let native = try await engine.plan(Self.send(chain, asset: .native(chain), amount: 1_000))
        #expect(native.review.kind == .send)
        #expect(native.review.recipient == A.binance14.checksummed)
        #expect(native.transactions.count == 1)

        // USDC: a transferencia exata passa pelo eth_call de dois provedores antes de sair.
        let token = try await engine.plan(Self.send(chain, asset: try Self.usdc(chain), amount: 1))
        #expect(token.review.recipient == A.binance14.checksummed)
        let transaction = try #require(token.transactions.first as? EVMTransaction)
        #expect(transaction.data == ERC20.transfer(to: A.binance14, amount: 1))

        let spendable = try await engine.spendable(Self.send(chain, asset: .native(chain), amount: 0, sendAll: true))
        #expect(spendable.amount > 0)
        let tokenSpendable = try await engine.spendable(Self.send(chain, asset: try Self.usdc(chain), amount: 0, sendAll: true))
        #expect(tokenSpendable.amount > 0)
        let nonce = (native.transactions.first as? EVMTransaction)?.nonce
        Self.note("\(chain.id): nativo e USDC planejados, nonce \(nonce.map(String.init) ?? "-"), avisos \(token.review.warnings)")
    }

    // MARK: Segunda leva

    /// O que a Binance 8 (a unica conta de teste com chave publica conhecida) tem nas
    /// redes novas, conferido em 26/09/2026: XPL e 100 milhoes de USDT0 na Plasma; ETH na
    /// Linea e S na Sonic, sem stablecoin. Na X Layer, na Unichain e na Celo ela nao paga
    /// a taxa: o estado real dessas redes e conferido em EVMReaderLiveTests.secondWaveState,
    /// por endereco, e o plano completo espera uma conta com saldo e chave publica.
    static let secondWave: [(chain: Chain, stablecoin: String?)] = [(.plasma, "USDT"), (.linea, nil), (.sonic, nil)]

    @Test("Redes novas: envio nativo e de stablecoin com estado real, destino conferido no plano", arguments: secondWave.indices)
    func secondWaveSendPlans(index: Int) async throws {
        let (chain, stablecoin) = Self.secondWave[index]
        let engine = try #require(SendEngines.engine(for: chain))
        let info = try await engine.destination(A.binance14.checksummed, chain: chain)
        #expect(!info.isContract)

        let native = try await engine.plan(Self.send(chain, asset: .native(chain), amount: 1_000))
        #expect(native.review.kind == .send)
        #expect(native.review.recipient == A.binance14.checksummed)
        let transaction = try #require(native.transactions.first as? EVMTransaction)
        #expect(transaction.chainID == chain.evmChainID)
        #expect(transaction.transactionType == 2)

        if let stablecoin {
            let asset = try #require(TokenRegistry.assets(on: chain).first { $0.symbol == stablecoin })
            let token = try await engine.plan(Self.send(chain, asset: asset, amount: 1))
            #expect(token.review.recipient == A.binance14.checksummed)
            let call = try #require(token.transactions.first as? EVMTransaction)
            #expect(call.data == ERC20.transfer(to: A.binance14, amount: 1))
            if case .token(let contract) = asset.kind { #expect(call.to.checksummed == contract) }
        }
        Self.note("\(chain.id): nativo planejado, nonce \(transaction.nonce)\(stablecoin.map { ", \($0) planejado" } ?? "")")
    }

    @Test("Redes novas com troca: cotacao validada contra a allowlist; plano simulado onde a conta tem saldo",
          arguments: [Chain.plasma, .linea, .unichain, .sonic])
    func secondWaveTrade(chain: Chain) async throws {
        let engine = try #require(TradeEngines.engine(for: chain))
        let buy = try #require(TokenRegistry.assets(on: chain).first { $0.isStablecoin })
        // Uns poucos centavos da moeda nativa: 0,1 XPL, 0,0001 ETH, 1 S.
        let amount: BigUInt = switch chain.id {
        case "plasma": BigUInt(decimal: "100000000000000000")!
        case "sonic": BigUInt(decimal: "1000000000000000000")!
        default: BigUInt(decimal: "100000000000000")!
        }
        let request = TradeRequest(walletID: UUID(), chain: chain, account: A.binance8(on: chain), sell: .native(chain),
                                   buy: buy, amountIn: amount, slippageBasisPoints: 100)
        let quote = try await engine.quote(request)
        #expect(quote.providersCompared >= 1)
        #expect(quote.minimumOut > 0 && quote.minimumOut <= quote.expectedOut)
        for leg in quote.legs {
            let provider = try #require(TradeProvider.allCases.first { $0.displayName == leg.provider })
            #expect(TradeAllowlist.router(for: provider, on: chain) != nil, "\(chain.id) \(leg.provider)")
        }
        if ["plasma", "sonic"].contains(chain.id) {
            let plan = try await engine.plan(request, quote: quote)
            expectIntent(plan, request, quote)
            #expect(plan.review.kind == .swap)
            #expect(plan.review.lines.contains { $0.label.hasSuffix("Taxa da Escalibur") && $0.value == "Sem taxa da Escalibur" })
        }
        Self.note("\(chain.id): \(quote.providersCompared) provedores, pernas \(quote.legs.map(\.provider)), minimo \(quote.minimumOut)")
    }

    @Test("Troca na Base: rodada entre provedores, recotacao e plano com a simulacao real")
    func tradeBase() async throws {
        let engine = try #require(TradeEngines.engine(for: .base))
        let request = TradeRequest(walletID: UUID(), chain: .base, account: A.binance8(on: .base), sell: .native(.base),
                                   buy: try Self.usdc(.base), amountIn: BigUInt(1_000_000_000_000_000), slippageBasisPoints: 50)
        let quote = try await engine.quote(request)
        #expect(quote.providersCompared >= 1)
        #expect(quote.minimumOut > 0 && quote.minimumOut <= quote.expectedOut)
        #expect(!quote.needsApproval)
        let plan = try await engine.plan(request, quote: quote)
        expectIntent(plan, request, quote)
        #expect(plan.review.kind == .swap)
        #expect(plan.review.transactionCount == plan.transactions.count)
        #expect(plan.review.lines.contains { $0.label.hasSuffix("Taxa da Escalibur") && $0.value == "Sem taxa da Escalibur" })
        Self.note("base: \(quote.providersCompared) provedores, pernas \(quote.legs.map(\.provider)), minimo \(quote.minimumOut), "
            + "impacto \(quote.priceImpactPercent.map { "\($0)%" } ?? "-"), plano com \(plan.transactions.count) transacao(oes)")
    }

    @Test("USDC por SHIB na Ethereum, autorizar e trocar (o caso do aparelho do dono em 07/12/2026): o plano que sai passa na conferencia da tela; o que nao sai diz por que, e nunca e \"o plano nao confere\"")
    func tradeEthereumShib() async throws {
        let engine = try #require(TradeEngines.engine(for: .ethereum))
        let shib = try #require(TokenRegistry.assets(on: .ethereum).first { $0.symbol == "SHIB" })
        var planned = 0
        for amount in [BigUInt(109_148_457), BigUInt(54_574_228), BigUInt(54_574_228)] {
            let request = TradeRequest(walletID: UUID(), chain: .ethereum, account: A.binance8(on: .ethereum), sell: try Self.usdc(.ethereum),
                                       buy: shib, amountIn: amount, slippageBasisPoints: 115)
            let quote = try await engine.quote(request)
            #expect(quote.minimumOut > 0 && quote.minimumOut <= quote.expectedOut)
            do {
                let plan = try await engine.plan(request, quote: quote)
                // A conferencia da tela (`PlanIntentCheck.trade` com o minimo mostrado): a mesma dos dois apps.
                expectIntent(plan, request, quote)
                #expect(plan.review.kind == .swap && plan.review.outgoing?.amount == amount)
                #expect(plan.review.incomingMinimum.map { $0.amount >= quote.minimumOut } == true)
                planned += 1
                Self.note("ethereum USDC por SHIB \(amount): pernas \(quote.legs.map(\.provider)), minimo mostrado \(quote.minimumOut), "
                    + "minimo do plano \(plan.review.incomingMinimum?.amount ?? 0), \(plan.transactions.count) transacao(oes), "
                    + "rota \(plan.review.lines.first { $0.label == "Rota escolhida" }?.value ?? "a da cotacao")")
            } catch let error as SendEngineError {
                // O preco que andou entre a cotacao e o plano, ou os nos publicos sem resposta: a tela diz isso.
                Self.note("ethereum USDC por SHIB \(amount): pernas \(quote.legs.map(\.provider)), sem plano: \(error.errorDescription ?? "")")
                #expect(error.errorDescription?.contains("não confere com a troca pedida") != true)
            }
        }
        Self.note("ethereum USDC por SHIB: \(planned) de 3 planos")
    }

    @Test("USDC por SHIB na Ethereum, repetido: com o minimo mostrado gravado na transacao, todo plano sai (antes, perto de metade parava em \"O preco mudou\")")
    func tradeEthereumShibRepeated() async throws {
        let engine = try #require(TradeEngines.engine(for: .ethereum))
        let shib = try #require(TokenRegistry.assets(on: .ethereum).first { $0.symbol == "SHIB" })
        let attempts = 8
        var planned = 0, priceMoved = 0, tighter = 0
        for round in 0..<attempts {
            // Valores diferentes: a rodada guardada (10 s) nao responde pela seguinte.
            let amount = BigUInt(100_000_000 + UInt64(round) * 3_141_593)
            let request = TradeRequest(walletID: UUID(), chain: .ethereum, account: A.binance8(on: .ethereum), sell: try Self.usdc(.ethereum),
                                       buy: shib, amountIn: amount, slippageBasisPoints: 115)
            let quote = try await engine.quote(request)
            // O dono olha a cotacao por alguns segundos antes de revisar: o preco anda nesse meio tempo.
            try await Task.sleep(for: .seconds(4))
            do {
                let plan = try await engine.plan(request, quote: quote)
                expectIntent(plan, request, quote)
                let minimum = try #require(plan.review.incomingMinimum).amount
                #expect(minimum >= quote.minimumOut)
                planned += 1
                if minimum == quote.minimumOut || minimum - quote.minimumOut <= quote.minimumOut / BigUInt(1_000_000) { tighter += 1 }
                Self.note("USDC por SHIB \(round + 1)/\(attempts): pernas \(quote.legs.map(\.provider)), minimo mostrado \(quote.minimumOut), "
                    + "minimo do plano \(minimum), rota \(plan.review.lines.first { $0.label == "Rota escolhida" }?.value ?? "a da cotacao")")
            } catch let error as SendEngineError {
                let text = error.errorDescription ?? ""
                if text.hasPrefix("O preço mudou") { priceMoved += 1 }
                Self.note("USDC por SHIB \(round + 1)/\(attempts): pernas \(quote.legs.map(\.provider)), sem plano: \(text)")
                #expect(!text.contains("não confere com a troca pedida"))
            }
        }
        Self.note("USDC por SHIB repetido: \(planned) de \(attempts) planos; \(tighter) com o minimo mostrado (a recotacao veio abaixo da tela); "
            + "\(priceMoved) com \"O preço mudou\"")
        // Com o piso da folga (revisao de 08/12/2026: o maior entre 5 bps e um quarto da tolerancia), a recotacao que espera
        // so um fio acima do minimo mostrado diz "O preco mudou" em vez de sair com tolerancia perto de zero. O esperado e
        // a grande maioria virar plano; o que nao vira so pode ser por esse motivo.
        #expect(planned + priceMoved == attempts)
        #expect(planned * 2 > attempts)
    }

    @Test("USDC por SHIB na Ethereum, um plano por provedor da rodada: cada um grava o minimo mostrado ou diz por que nao")
    func tradeEthereumShibEachProvider() async throws {
        let engine = try #require(TradeEngines.engine(for: .ethereum))
        let shib = try #require(TokenRegistry.assets(on: .ethereum).first { $0.symbol == "SHIB" })
        let request = TradeRequest(walletID: UUID(), chain: .ethereum, account: A.binance8(on: .ethereum), sell: try Self.usdc(.ethereum),
                                   buy: shib, amountIn: BigUInt(87_654_321), slippageBasisPoints: 115)
        let quote = try await engine.quote(request)
        var quotes = [quote]
        for alternative in quote.alternatives { if let chosen = quote.choosing(alternative) { quotes.append(chosen) } }
        try await Task.sleep(for: .seconds(4))
        for shown in quotes where shown.legs.count == 1 {
            do {
                let plan = try await engine.plan(request, quote: shown)
                expectIntent(plan, request, shown)
                let minimum = try #require(plan.review.incomingMinimum).amount
                #expect(minimum >= shown.minimumOut)
                Self.note("por provedor, \(shown.legs[0].provider): minimo mostrado \(shown.minimumOut), minimo do plano \(minimum), "
                    + "executa \(plan.review.lines.first { $0.label == "Provedor" }?.value ?? "?")")
            } catch let error as SendEngineError {
                Self.note("por provedor, \(shown.legs[0].provider): sem plano: \(error.errorDescription ?? "")")
                #expect(error.errorDescription?.contains("não confere com a troca pedida") != true)
            }
        }
    }

    @Test("Ordem limite na Base: estado real, embrulho e autorizacao simulados, sem assinar nem enviar")
    func limitOrderBase() async throws {
        let engine = try #require(TradeEngines.engine(for: .base))
        let request = LimitOrderRequest(walletID: UUID(), chain: .base, account: A.binance8(on: .base), sell: .native(.base),
                                        buy: try Self.usdc(.base), amountIn: BigUInt(1_000_000_000_000_000), minimumOut: 10_000_000,
                                        validFor: 86_400)
        let plan = try await engine.planLimitOrder(request)
        expectIntent(plan, request)
        #expect(plan.review.kind == .limitOrder)
        #expect(plan.transactions.last is EIP712ValidatedMessage)
        Self.note("base: ordem limite com \(plan.review.transactionCount) etapas: \(plan.review.title)")
    }

    @Test("Historico real da Base e da BNB Chain; X Layer e Sonic dizem que ainda nao tem")
    func activity() async throws {
        let base = try #require(ActivitySources.source(for: .base))
        let entries = try await base.history(chain: .base, account: A.binance8(on: .base), usage: nil)
        #expect(!entries.isEmpty)
        #expect(entries.allSatisfy { $0.chainID == "base" })
        Self.note("base: \(entries.count) itens, \(entries.filter(\.suspicious).count) suspeitos")
        let bnb = try #require(ActivitySources.source(for: .bnb))
        let bnbEntries = try await bnb.history(chain: .bnb, account: A.binance8(on: .bnb), usage: nil)
        #expect(bnbEntries.allSatisfy { $0.chainID == "bnb" })
        Self.note("bnb: \(bnbEntries.count) itens pela Alchemy")
        for chain in [Chain.xlayer, .sonic] {
            let source = try #require(ActivitySources.source(for: chain))
            await #expect(throws: SendEngineError.self) { _ = try await source.history(chain: chain, account: A.binance8(on: chain), usage: nil) }
        }
    }
}
