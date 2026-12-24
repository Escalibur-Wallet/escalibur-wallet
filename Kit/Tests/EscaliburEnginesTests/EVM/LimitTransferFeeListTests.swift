@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// A ordem limite de um token com taxa em cada transferencia (15/12/2026): a lista do app decide antes de qualquer pergunta,
/// igual para todo dono; o comprado fora da lista com a sonda sem resposta nao vira "a CoW recusa" (a ordem saia na 1inch e
/// nunca executava), nao e guardado e nao tem livro nenhum; a sonda sem resposta no vendido nao e guardada.
@Suite("Ordem limite: a lista dos tokens com taxa e a sonda sem resposta", .oneInchOn)
struct LimitTransferFeeListTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests
    typealias P = LimitPairSupportTests

    static let kishu = TokenRegistry.find(chainID: "ethereum", contract: "0xA2b4C0Af19cC16a6CfAcCe81F192B024d625817D")!
    static let usdcEthereum = TokenRegistry.find(chainID: "ethereum", contract: "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48")!
    static let unlistedContract = "0x1111111111111111111111111111111111111111"
    static let unlisted = Asset(chainID: "base", kind: .token(contract: unlistedContract), symbol: "XYZ", name: "XYZ", decimals: 18,
                                coingeckoID: nil, isStablecoin: false, origin: .custom)

    static let unchecked = SendEngineError.message("Não deu para conferir se este token cobra taxa na transferência. Tente de novo.")
    static let onSellCaution = SendEngineError.message("Este token cobra taxa em cada transferência, então a ordem vai só pela 1inch. Ela executa quando o preço passar um pouco do seu, o bastante para cobrir essa taxa.")

    /// O motor na Ethereum (onde a lista tem o KISHU), com a CoW e a sonda de mentira.
    static func ethereum(_ answer: CoWPairSupport) async throws -> (EVMTradeEngine, FakeCoW, FakeTradeChain) {
        let cow = FakeCoW()
        await cow.setPairAnswer(answer)
        let state = FakeTradeChain()
        let reader = EVMReader(transport: try H.baseTransport(), rpc: [Chain.ethereum.id: testProviders("a", "b", "c")], history: [:],
                               privateRelays: testProviders("relay1", "relay2"))
        var services = EVMTradeServices(
            aggregator: TradeAggregator(sources: []), chainState: state, reader: reader, cow: cow, prices: FakeOracle(prices: nil),
            pendingOrders: EVMPendingLimitOrders(), confirmation: EVMConfirmationPolicy(interval: .milliseconds(1), attempts: 3)
        )
        services.oneInch = FakeOneInch()
        return (EVMTradeEngine(chain: .ethereum, services: services)!, cow, state)
    }

    static func ethereumRequest(sell: Asset, buy: Asset, _ venue: LimitOrderVenue) throws -> LimitOrderRequest {
        LimitOrderRequest(walletID: UUID(), chain: .ethereum, account: try EVMTestAccounts.testAccount(on: .ethereum), sell: sell, buy: buy,
                          amountIn: 1_000_000_000_000, minimumOut: 1_000_000, validFor: 7 * 86_400, venue: venue)
    }

    static func unlistedRequest(_ venue: LimitOrderVenue) throws -> LimitOrderRequest {
        LimitOrderRequest(walletID: UUID(), chain: .base, account: try EVMTestAccounts.testAccount(on: .base), sell: F.usdc, buy: unlisted,
                          amountIn: F.amount, minimumOut: E.minimumOut, validFor: 7 * 86_400, venue: venue)
    }

    // MARK: A lista do app primeiro

    /// BNBFROG (24/12/2026): a taxa so no pool da DEX nao barra a ordem limite; a troca imediata segue medindo a taxa.
    @Test("BNBFROG: taxa so no pool, a ordem limite segue a CoW como os outros da lista; KISHU continua barrado")
    func poolOnlyFeeToken() async throws {
        let frog = try #require(TokenRegistry.find(chainID: "bnb", contract: "0x64da67a12a46f1ddf337393e2da12ed0a507ad3d"))
        let contract = "0x64da67A12a46f1DDF337393e2dA12eD0A507Ad3D"
        #expect(TokenRegistry.chargesTransferFee(chainID: "bnb", contract: contract))
        #expect(!TokenRegistry.chargesFeeOnEveryTransfer(chainID: "bnb", contract: contract))
        #expect(TokenRegistry.chargesFeeOnEveryTransfer(chainID: "ethereum", contract: "0xA2b4C0Af19cC16a6CfAcCe81F192B024d625817D"))
        let cow = FakeCoW()
        await cow.setPairAnswer(.supported)
        let reader = EVMReader(transport: try H.baseTransport(), rpc: [Chain.bnb.id: testProviders("a", "b", "c")], history: [:],
                               privateRelays: testProviders("relay1", "relay2"))
        var services = EVMTradeServices(
            aggregator: TradeAggregator(sources: []), chainState: FakeTradeChain(), reader: reader, cow: cow, prices: FakeOracle(prices: nil),
            pendingOrders: EVMPendingLimitOrders(), confirmation: EVMConfirmationPolicy(interval: .milliseconds(1), attempts: 3)
        )
        services.oneInch = FakeOneInch()
        let engine = try #require(EVMTradeEngine(chain: .bnb, services: services))
        let bnb = Asset.native(.bnb)
        #expect(await engine.limitOrderSupport(sell: bnb, buy: frog, amountIn: nil) == .open)
        #expect(await engine.limitOrderSupport(sell: frog, buy: bnb, amountIn: nil) == .open)
        #expect(LimitOrderVenue.options(chain: .bnb, sell: bnb, buy: frog, cold: false, support: .open).contains(.cow))
        #expect(LimitOrderVenue.options(chain: .bnb, sell: frog, buy: bnb, cold: false, support: .open).contains(.cow))
        #expect(await !cow.pairQuestions.isEmpty)
    }

    @Test("Comprar KISHU: nenhum livro, diga a CoW o que disser, sem pergunta a CoW nem sonda", arguments: [
        CoWPairSupport.supported, .unknown, .unsupported("UnsupportedToken"),
    ])
    func listedFeeTokenBought(answer: CoWPairSupport) async throws {
        let (engine, cow, state) = try await Self.ethereum(answer)
        #expect(await engine.limitOrderSupport(sell: Self.usdcEthereum, buy: Self.kishu, amountIn: nil) == .transferFee)
        #expect(await engine.limitOrderSupportIfAnswered(sell: Self.usdcEthereum, buy: Self.kishu) == .transferFee)
        for venue in LimitOrderVenue.allCases {
            await #expect(throws: P.transferFee) {
                _ = try await engine.planLimitOrder(Self.ethereumRequest(sell: Self.usdcEthereum, buy: Self.kishu, venue))
            }
        }
        #expect(await cow.pairQuestions.isEmpty)
        #expect(await state.transferProbes.isEmpty)
        #expect(await state.reads.isEmpty)
        #expect(LimitOrderVenue.options(chain: .ethereum, sell: Self.usdcEthereum, buy: Self.kishu, cold: false, support: .transferFee).isEmpty)
    }

    @Test("Vender KISHU: so a 1inch, com o aviso em cautela, diga a CoW o que disser, sem pergunta a CoW nem sonda", arguments: [
        CoWPairSupport.supported, .unknown, .unsupported("UnsupportedToken"),
    ])
    func listedFeeTokenSold(answer: CoWPairSupport) async throws {
        let (engine, cow, state) = try await Self.ethereum(answer)
        let support = await engine.limitOrderSupport(sell: Self.kishu, buy: Self.usdcEthereum, amountIn: nil)
        #expect(support == .transferFeeOnSell)
        #expect(await engine.limitOrderSupportIfAnswered(sell: Self.kishu, buy: Self.usdcEthereum) == .transferFeeOnSell)
        let offered = LimitOrderVenue.options(chain: .ethereum, sell: Self.kishu, buy: Self.usdcEthereum, cold: false, support: support)
        #expect(offered == [.oneInch])
        #expect(support.noticeIsCaution(oneInchOffered: true))
        for venue in [LimitOrderVenue.cow, .both] {
            await #expect(throws: Self.onSellCaution) {
                _ = try await engine.planLimitOrder(Self.ethereumRequest(sell: Self.kishu, buy: Self.usdcEthereum, venue))
            }
        }
        // So na 1inch a recusa nao vem (o Renovar de uma ordem so da 1inch que vende KISHU continua como antes).
        try await engine.requireLimitSupport(Self.ethereumRequest(sell: Self.kishu, buy: Self.usdcEthereum, .oneInch))
        #expect(await cow.pairQuestions.isEmpty)
        #expect(await state.transferProbes.isEmpty)
    }

    @Test("Comprar KISHU com a moeda da rede vendida, e vender KISHU pela moeda da rede: as mesmas respostas da lista")
    func listedFeeTokenWithNative() async throws {
        let (engine, cow, _) = try await Self.ethereum(.supported)
        let eth = Asset.native(.ethereum)
        #expect(await engine.limitOrderSupport(sell: eth, buy: Self.kishu, amountIn: nil) == .transferFee)
        let support = await engine.limitOrderSupport(sell: Self.kishu, buy: eth, amountIn: nil)
        #expect(support == .transferFeeOnSell)
        // A compra da moeda da rede nao vai a 1inch: nenhum livro, e o aviso nao sugere a 1inch.
        #expect(LimitOrderVenue.options(chain: .ethereum, sell: Self.kishu, buy: eth, cold: false, support: support).isEmpty)
        #expect(support.notice(oneInchOffered: false) == "Este token cobra taxa em cada transferência. A CoW não negocia com ele. Use a troca imediata.")
        #expect(await cow.pairQuestions.isEmpty)
    }

    // MARK: O comprado fora da lista, com a sonda sem resposta

    @Test("Comprado fora da lista, a CoW recusa e a sonda sem resposta (nil ou erro): nenhum livro, nada guardado, a ordem recusada")
    func unlistedBuyProbeWithoutAnswer() async throws {
        for failure in [false, true] {
            let (engine, cow, state, transport) = try await P.setup(.unsupported("UnsupportedToken"))
            let token = try EVMAddress(Self.unlistedContract)
            if failure { await state.failProbe(token) }
            #expect(await engine.limitOrderSupport(sell: F.usdc, buy: Self.unlisted, amountIn: nil) == .transferFeeUnchecked)
            #expect(await engine.limitOrderSupportIfAnswered(sell: F.usdc, buy: Self.unlisted) == .transferFeeUnchecked)
            // So o comprado foi sondado, e nada foi guardado: as duas perguntas foram a CoW e a sonda.
            #expect(await state.transferProbes == [token, token])
            #expect(await cow.pairQuestions.count == 2)
            for venue in LimitOrderVenue.allCases {
                await #expect(throws: Self.unchecked) { _ = try await engine.planLimitOrder(Self.unlistedRequest(venue)) }
            }
            #expect(transport.calls("eth_sendRawTransaction").isEmpty)
            #expect(await state.reads.isEmpty)
            #expect(LimitOrderVenue.options(chain: .base, sell: F.usdc, buy: Self.unlisted, cold: false, support: .transferFeeUnchecked).isEmpty)
            #expect(!LimitOrderPairSupport.transferFeeUnchecked.noticeIsCaution(oneInchOffered: false))
            // A sonda volta a responder: a resposta de sempre.
            let (later, _, laterState, _) = try await P.setup(.unsupported("UnsupportedToken"))
            await laterState.setTaxed(token, true)
            #expect(await later.limitOrderSupport(sell: F.usdc, buy: Self.unlisted, amountIn: nil) == .transferFee)
        }
    }

    @Test("Comprado fora da lista e a CoW recusa: a sonda que responde decide como antes, e a resposta e guardada")
    func unlistedBuyProbeAnswers() async throws {
        let token = try EVMAddress(Self.unlistedContract)
        // Perde valor: nenhum livro, guardado (a segunda pergunta nem vai a CoW).
        let (taxed, taxedCoW, taxedState, _) = try await P.setup(.unsupported("UnsupportedToken"))
        await taxedState.setTaxed(token, true)
        #expect(await taxed.limitOrderSupport(sell: F.usdc, buy: Self.unlisted, amountIn: nil) == .transferFee)
        #expect(await taxed.limitOrderSupport(sell: F.usdc, buy: Self.unlisted, amountIn: nil) == .transferFee)
        #expect(await taxedCoW.pairQuestions.count == 1)
        // Chega inteiro, e o vendido tambem: a CoW recusa, so 1inch, guardado.
        let (clean, cleanCoW, cleanState, _) = try await P.setup(.unsupported("UnsupportedToken"))
        await cleanState.setTaxed(token, false)
        await cleanState.setTaxed(F.usdcToken.contract, false)
        #expect(await clean.limitOrderSupport(sell: F.usdc, buy: Self.unlisted, amountIn: nil) == .cowRefuses)
        #expect(await clean.limitOrderSupport(sell: F.usdc, buy: Self.unlisted, amountIn: nil) == .cowRefuses)
        #expect(await cleanCoW.pairQuestions.count == 1)
        #expect(await cleanState.transferProbes == [token, F.usdcToken.contract])
    }

    @Test("A sonda sem resposta no vendido: a CoW recusa (a 1inch vale nos dois casos), sem guardar; a proxima que medir mostra a taxa")
    func soldProbeWithoutAnswerNotCached() async throws {
        let (engine, cow, state, _) = try await P.setup(.unsupported("UnsupportedToken"))
        await state.setTaxed(try EVMAddress("0x4200000000000000000000000000000000000006"), false)
        await state.failProbe(F.usdcToken.contract)
        #expect(await engine.limitOrderSupport(sell: F.usdc, buy: E.weth, amountIn: nil) == .cowRefuses)
        await state.setTaxed(F.usdcToken.contract, true)
        await state.clearFailingProbes()
        #expect(await engine.limitOrderSupport(sell: F.usdc, buy: E.weth, amountIn: nil) == .transferFeeOnSell)
        #expect(await cow.pairQuestions.count == 2)
    }

    // MARK: A CoW sem resposta

    @Test("A CoW sem resposta e o comprado fora da lista: a sonda decide antes; chega inteiro, o de sempre (sem resposta)")
    func cowSilentUnlistedBuy() async throws {
        let token = try EVMAddress(Self.unlistedContract)
        let (silent, _, state, _) = try await P.setup(.unknown)
        // Sem resposta da sonda: nenhum livro (antes saia "aberto").
        #expect(await silent.limitOrderSupport(sell: F.usdc, buy: Self.unlisted, amountIn: nil) == .transferFeeUnchecked)
        #expect(await silent.limitOrderSupportIfAnswered(sell: F.usdc, buy: Self.unlisted) == .transferFeeUnchecked)
        // Chega inteiro: o de sempre, `nil` para o Editar e o Renovar e "aberto" no formulario.
        await state.setTaxed(token, false)
        #expect(await silent.limitOrderSupportIfAnswered(sell: F.usdc, buy: Self.unlisted) == nil)
        #expect(await silent.limitOrderSupport(sell: F.usdc, buy: Self.unlisted, amountIn: nil) == .open)
        // Perde valor: nenhum livro.
        await state.setTaxed(token, true)
        #expect(await silent.limitOrderSupport(sell: F.usdc, buy: Self.unlisted, amountIn: nil) == .transferFee)
        // O par comum da lista com a CoW sem resposta: nada muda, e a sonda nem roda.
        let (listed, _, listedState, _) = try await P.setup(.unknown)
        #expect(await listed.limitOrderSupport(sell: F.usdc, buy: E.weth, amountIn: nil) == .open)
        #expect(await listed.limitOrderSupportIfAnswered(sell: F.usdc, buy: E.weth) == nil)
        #expect(await listedState.transferProbes.isEmpty)
    }

    // MARK: O botao do formulario espera so quando precisa

    @Test("O botao espera a resposta so com o comprado fora da lista ou da lista com taxa")
    func formAwaitsAnswer() {
        #expect(LimitOrderPairSupport.awaitsAnswer(chain: .ethereum, buy: Self.kishu))
        #expect(LimitOrderPairSupport.awaitsAnswer(chain: .base, buy: Self.unlisted))
        #expect(!LimitOrderPairSupport.awaitsAnswer(chain: .base, buy: E.weth))
        #expect(!LimitOrderPairSupport.awaitsAnswer(chain: .base, buy: F.usdc))
        #expect(!LimitOrderPairSupport.awaitsAnswer(chain: .ethereum, buy: Self.usdcEthereum))
        #expect(!LimitOrderPairSupport.awaitsAnswer(chain: .ethereum, buy: Asset.native(.ethereum)))
        #expect(!LimitOrderPairSupport.awaitsAnswer(chain: .xrpl, buy: Asset.native(.xrpl)))
        #expect(!LimitOrderPairSupport.awaitsAnswer(chain: .base, buy: nil))
        // O token de outra rede nao conta (o par ainda nao e desta rede).
        #expect(!LimitOrderPairSupport.awaitsAnswer(chain: .base, buy: Self.kishu))
    }

    // MARK: Renovar todas

    @Test("Renovar todas: com taxa no vendido so a 1inch renova; com taxa no comprado, medida ou sem medida, nada (a antiga fica)")
    func batchPlanner() throws {
        let rows = try RenewBatchTests.rows()
        // Taxa no vendido: a linha so da 1inch renova so na 1inch.
        let onSell = try RenewBatchTests.plan([rows.oneInch], .oneInch, support: .transferFeeOnSell)
        #expect(onSell.skipped.isEmpty)
        #expect(onSell.networks.first?.creates.map(\.venue) == [.oneInch])
        // A linha da CoW na CoW, e a so da 1inch nas duas: fora, sem cancelar nada.
        let cow = try RenewBatchTests.plan([rows.cow], .cow, support: .transferFeeOnSell)
        #expect(cow.skipped.map(\.reason) == [.pairRefused] && cow.networks.isEmpty)
        let both = try RenewBatchTests.plan([rows.oneInch], .both, support: .transferFeeOnSell)
        #expect(both.skipped.map(\.reason) == [.pairRefused] && both.networks.isEmpty)
        // A linha da CoW pedida so na 1inch: a gemea dela na 1inch, a da CoW fica.
        let twin = try RenewBatchTests.plan([rows.cow], .oneInch, support: .transferFeeOnSell)
        #expect(twin.networks.first?.creates.map(\.venue) == [.oneInch])
        // Taxa no comprado, ou sem saber: nenhuma linha sai, nem so na 1inch.
        for support in [LimitOrderPairSupport.transferFee, .transferFeeUnchecked] {
            for (row, books) in [(rows.oneInch, LimitOrderVenue.oneInch), (rows.cow, .oneInch), (rows.cow, .cow), (rows.pair, .both)] {
                let plan = try RenewBatchTests.plan([row], books, support: support)
                #expect(plan.networks.isEmpty, "\(support) \(books)")
                #expect(plan.skipped.count == 1, "\(support) \(books)")
            }
        }
    }
}
