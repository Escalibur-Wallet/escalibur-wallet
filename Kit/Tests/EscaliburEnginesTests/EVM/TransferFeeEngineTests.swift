import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines

/// As travas do motor para token com taxa na transferencia (pedido do dono em 08/12/2026): a sonda so para token fora
/// da lista, guardada na sessao e medida de novo no plano; a compra recusada acima de 30% ou com a venda barrada; o
/// aceite acima de 10%.
@Suite("Motor EVM: taxa do token na transferencia")
struct TransferFeeEngineTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness

    static let unlisted = Asset(chainID: Chain.base.id, kind: .token(contract: "0x1234567890abcdef1234567890abcdef12345678"), symbol: "TAXA",
                                name: "Taxa", decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)

    static func context(sell: Asset, buy: Asset) throws -> EVMTradeContext {
        let request = TradeRequest(walletID: UUID(), chain: .base, account: try EVMTestAccounts.testAccount(on: .base), sell: sell, buy: buy,
                                   amountIn: BigUInt(1_000_000), slippageBasisPoints: 115)
        return try EVMTradeContext(request, chain: .base)
    }

    static func engine(_ state: FakeTradeChain) throws -> EVMTradeEngine {
        H.engine(state: state, sources: [], transport: try H.baseTransport())
    }

    @Test("Compra: acima de 30% recusa; venda barrada na sonda recusa; 2% passa e vai so no lado comprado")
    func purchase() async throws {
        let context = try Self.context(sell: F.usdc, buy: Self.unlisted)
        let state = FakeTradeChain()
        await state.setFeeReadings([.measured(buyBps: 3_100, sellBps: 0)])
        await #expect(throws: EVMEngineFailure.transferFeeTooHigh(bps: 3_100)) { _ = try await Self.engine(state).transferFee(context, fresh: true) }
        // A taxa de venda tambem conta: quem compra precisa conseguir vender.
        await state.setFeeReadings([.measured(buyBps: 0, sellBps: 4_000)])
        await #expect(throws: EVMEngineFailure.transferFeeTooHigh(bps: 4_000)) { _ = try await Self.engine(state).transferFee(context, fresh: true) }
        await state.setFeeReadings([.saleBlocked])
        await #expect(throws: EVMEngineFailure.transferFeeSaleBlocked) { _ = try await Self.engine(state).transferFee(context, fresh: true) }
        await state.setFeeReadings([.measured(buyBps: 200, sellBps: 200)])
        #expect(try await Self.engine(state).transferFee(context, fresh: true) == TradeTransferFee(sellBps: 0, buyBps: 200))
    }

    @Test("Venda do que o dono ja tem: nada e barrado aqui (a simulacao decide); a taxa vai no lado vendido")
    func sale() async throws {
        let context = try Self.context(sell: Self.unlisted, buy: F.usdc)
        let state = FakeTradeChain()
        await state.setFeeReadings([.measured(buyBps: 4_000, sellBps: 4_000)])
        #expect(try await Self.engine(state).transferFee(context, fresh: true) == TradeTransferFee(sellBps: 4_000, buyBps: 0))
        await state.setFeeReadings([.saleBlocked])
        #expect(try await Self.engine(state).transferFee(context, fresh: true) == nil)
    }

    @Test("Token da lista e moeda nativa: sem sonda; nada medido (sem par, fontes discordando): nil, segue como antes")
    func listed() async throws {
        let state = FakeTradeChain()
        await state.setFeeReadings([.measured(buyBps: 200, sellBps: 200)])
        #expect(try await Self.engine(state).transferFee(try Self.context(sell: F.usdc, buy: .native(.base)), fresh: true) == nil)
        #expect(await state.feeReads == 0)
        await state.setFeeReadings([nil])
        #expect(try await Self.engine(state).transferFee(try Self.context(sell: F.usdc, buy: Self.unlisted), fresh: true) == nil)
    }

    @Test("KISHU na lista (08/12/2026): marcado como token com taxa, passa pela sonda; USDC e a nativa nao ganham leitura; o KISHU de outro contrato e imitacao")
    func listedWithFee() throws {
        let kishu = try #require(TokenRegistry.find(chainID: "ethereum", contract: "0xa2b4c0af19cc16a6cfacce81f192b024d625817d"))
        #expect(kishu.isVerified && kishu.decimals == 9 && kishu.symbol == "KISHU" && kishu.coingeckoID == "kishu-inu")
        let resolved = try EVMEngineSupport.resolve(kishu, on: .ethereum)
        #expect(EVMTradeEngine.unlistedToken(resolved, chain: .ethereum) != nil)
        let usdc = try #require(TokenRegistry.assets(on: .ethereum).first { $0.symbol == "USDC" })
        #expect(EVMTradeEngine.unlistedToken(try EVMEngineSupport.resolve(usdc, on: .ethereum), chain: .ethereum) == nil)
        #expect(EVMTradeEngine.unlistedToken(try EVMEngineSupport.resolve(.native(.ethereum), on: .ethereum), chain: .ethereum) == nil)
        #expect(TokenSafety.imitates(symbol: "KISHU", name: "Kishu Inu", chainID: "ethereum",
                                     kind: .token(contract: "0x1234567890abcdef1234567890abcdef12345678")))
        #expect(!TokenSafety.imitates(symbol: "KISHU", name: "Kishu Inu", chainID: "ethereum", kind: kishu.kind))
    }

    @Test("A taxa que muda entre a cotacao e o plano: a cotacao usa a guardada; o plano mede de novo e vale a nova")
    func changesAtPlan() async throws {
        let context = try Self.context(sell: F.usdc, buy: Self.unlisted)
        let state = FakeTradeChain()
        await state.setFeeReadings([.measured(buyBps: 200, sellBps: 200), .measured(buyBps: 1_500, sellBps: 1_500)])
        let engine = try Self.engine(state)
        #expect(try await engine.transferFee(context, fresh: false) == TradeTransferFee(sellBps: 0, buyBps: 200))
        #expect(try await engine.transferFee(context, fresh: false) == TradeTransferFee(sellBps: 0, buyBps: 200))
        #expect(await state.feeReads == 1)
        let planned = try await engine.transferFee(context, fresh: true)
        let reads = await state.feeReads
        #expect(planned == TradeTransferFee(sellBps: 0, buyBps: 1_500) && reads == 2)
        // Acima de 10%, o aceite tem de cobrir a taxa medida no plano: o aceite dado aos 12% nao vale para 15%.
        #expect(throws: EVMEngineFailure.transferFeeNotAccepted(bps: 1_500)) { try EVMTradeEngine.checkTransferFeeConsent(planned, accepted: nil) }
        #expect(throws: EVMEngineFailure.transferFeeNotAccepted(bps: 1_500)) { try EVMTradeEngine.checkTransferFeeConsent(planned, accepted: 1_200) }
        try EVMTradeEngine.checkTransferFeeConsent(planned, accepted: 1_500)
        try EVMTradeEngine.checkTransferFeeConsent(TradeTransferFee(sellBps: 0, buyBps: 200), accepted: nil)
    }

    @Test("C1: a perda medida na simulacao conta acima de max(50 bps, metade da tolerancia), e so a partir dai")
    func unmeasuredThreshold() {
        // Tolerancia de 1,15%: o piso e 57 bps.
        #expect(EVMTradeEngine.unmeasuredLossBps(expected: 1_000_000, received: 994_300, slippageBps: 115) == nil)
        #expect(EVMTradeEngine.unmeasuredLossBps(expected: 1_000_000, received: 994_200, slippageBps: 115) == 58)
        // Tolerancia pequena: vale o piso de 50 bps.
        #expect(EVMTradeEngine.unmeasuredLossBps(expected: 1_000_000, received: 995_000, slippageBps: 10) == nil)
        #expect(EVMTradeEngine.unmeasuredLossBps(expected: 1_000_000, received: 980_000, slippageBps: 10) == 200)
        // Recebeu o esperado ou mais, ou nada esperado: nada.
        #expect(EVMTradeEngine.unmeasuredLossBps(expected: 1_000_000, received: 1_000_000, slippageBps: 100) == nil)
        #expect(EVMTradeEngine.unmeasuredLossBps(expected: 0, received: 0, slippageBps: 100) == nil)
    }

    @Test("C1: a perda achada na simulacao fica na sessao, para o par, e vale sobre a sonda que mede menos ou nada (a sonda nova que mede ZERO a apaga: TradeCloseoutTests)")
    func simulatedFeeSticks() async throws {
        let context = try Self.context(sell: F.usdc, buy: Self.unlisted)
        let state = FakeTradeChain()
        await state.setFeeReadings([.measured(buyBps: 100, sellBps: 100), nil, .measured(buyBps: 900, sellBps: 900)])
        let engine = try Self.engine(state)
        let key = EVMTradeEngine.simulatedFeeKey(try EVMAddress("0x1234567890abcdef1234567890abcdef12345678"), intent: context.intent)
        await engine.services.simulatedFees.store(.measured(buyBps: 400, sellBps: 400), key: key)
        var simulated = TradeTransferFee(sellBps: 0, buyBps: 400)
        simulated.fromSimulation = true
        // A sonda mede 1% (a perda maior e de outro caminho): vale a da simulacao, com a marca, na cotacao (guardada) e no plano.
        #expect(try await engine.transferFee(context, fresh: true) == simulated)
        #expect(try await engine.transferFee(context, fresh: false) == simulated)
        // A sonda sem resposta: a da simulacao continua.
        #expect(try await engine.transferFee(context, fresh: true) == simulated)
        // A sonda que mede mais vale, e ai o numero e dela (sem a marca).
        #expect(try await engine.transferFee(context, fresh: true) == TradeTransferFee(sellBps: 0, buyBps: 900))
        #expect(EVMTradeEngine.worse(.saleBlocked, .measured(buyBps: 400, sellBps: 400)).reading == .saleBlocked)
    }
}
