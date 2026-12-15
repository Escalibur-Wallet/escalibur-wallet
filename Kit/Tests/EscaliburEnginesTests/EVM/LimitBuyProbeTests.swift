@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// O comprado fora da lista do app passa pela sonda da taxa diga a CoW o que disser (15/12/2026), e a sonda que nunca
/// responde (a rede sem a v2 na carteira, o token sem par) tem o aviso dela, sem tentar de novo. Com a CoW cotando, o que a
/// sonda achar (ou nao conseguir medir) tira so a 1inch; sem a CoW, nenhum livro.
@Suite("Ordem limite: a sonda no comprado fora da lista, com e sem a CoW", .oneInchOn)
struct LimitBuyProbeTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias P = LimitPairSupportTests
    typealias L = LimitTransferFeeListTests

    enum Probe: String, CaseIterable, Sendable { case loses, intact, silent, failing, noPair }

    static var token: EVMAddress { get throws { try EVMAddress(L.unlistedContract) } }

    /// A sonda de mentira respondendo como pedido para o comprado fora da lista.
    static func arrange(_ state: FakeTradeChain, _ probe: Probe) async throws {
        switch probe {
        case .loses: await state.setTaxed(try Self.token, true)
        case .intact: await state.setTaxed(try Self.token, false)
        case .silent: break
        case .failing: await state.failProbe(try Self.token)
        case .noPair: await state.setNoPair(try Self.token)
        }
        // O vendido (USDC, da lista) chega inteiro: so o comprado decide.
        await state.setTaxed(F.usdcToken.contract, false)
    }

    // MARK: A rede com a sonda (Base)

    /// O que sai de cada resposta da CoW com cada resposta da sonda, e se fica guardado (a pergunta seguinte nao vai a
    /// CoW nem a sonda).
    static func expected(_ cow: CoWPairSupport, _ probe: Probe) -> (support: LimitOrderPairSupport, answered: LimitOrderPairSupport?, cached: Bool) {
        switch (cow, probe) {
        case (.supported, .loses): return (.transferFeeCoWOnly, .transferFeeCoWOnly, true)
        case (.supported, .intact): return (.open, .open, true)
        case (.supported, .silent), (.supported, .failing): return (.transferFeeUncheckedCoWOnly, .transferFeeUncheckedCoWOnly, false)
        case (.supported, .noPair): return (.transferFeeUncheckableCoWOnly, .transferFeeUncheckableCoWOnly, true)
        // Pentest de 15/12/2026, L5: com a CoW sem resposta, nada e guardado.
        case (.unknown, .loses): return (.transferFee, .transferFee, false)
        case (.unknown, .intact): return (.open, nil, false)
        case (.unknown, .silent), (.unknown, .failing): return (.transferFeeUnchecked, .transferFeeUnchecked, false)
        case (.unknown, .noPair): return (.transferFeeUncheckableToken, .transferFeeUncheckableToken, false)
        case (.unsupported, .loses): return (.transferFee, .transferFee, true)
        case (.unsupported, .intact): return (.cowRefuses, .cowRefuses, true)
        case (.unsupported, .silent), (.unsupported, .failing): return (.transferFeeUnchecked, .transferFeeUnchecked, false)
        case (.unsupported, .noPair): return (.transferFeeUncheckableToken, .transferFeeUncheckableToken, true)
        }
    }

    @Test("Base, comprado fora da lista: cada resposta da CoW com cada resposta da sonda", arguments: [
        CoWPairSupport.supported, .unknown, .unsupported("UnsupportedToken"),
    ], Probe.allCases)
    func everyCombination(cowAnswer: CoWPairSupport, probe: Probe) async throws {
        let (engine, cow, state, transport) = try await P.setup(cowAnswer)
        try await Self.arrange(state, probe)
        let want = Self.expected(cowAnswer, probe)
        #expect(await engine.limitOrderSupportIfAnswered(sell: F.usdc, buy: L.unlisted) == want.answered)
        #expect(await engine.limitOrderSupport(sell: F.usdc, buy: L.unlisted, amountIn: nil) == want.support)
        // A sonda rodou sempre no comprado, mesmo com a CoW cotando.
        #expect(await state.transferProbes.first == (try Self.token))
        // Guardado: a segunda pergunta nem foi a CoW. Sem guardar: foi.
        #expect(await cow.pairQuestions.count == (want.cached ? 1 : 2), "\(want)")
        // Os livros oferecidos e a recusa do motor para cada livro.
        let offered = LimitOrderVenue.options(chain: .base, sell: F.usdc, buy: L.unlisted, cold: false, support: want.support)
        let expectedOffer: [LimitOrderVenue] = switch want.support {
        case .open: [.both, .oneInch, .cow]
        case .cowRefuses: [.oneInch]
        case .transferFeeCoWOnly, .transferFeeUncheckedCoWOnly, .transferFeeUncheckableCoWOnly: [.cow]
        default: []
        }
        #expect(offered == expectedOffer)
        for venue in LimitOrderVenue.allCases where !offered.contains(venue) {
            let refusal = SendEngineError.message(want.support.notice(oneInchOffered: offered.contains(.oneInch))!)
            await #expect(throws: refusal) { _ = try await engine.planLimitOrder(L.unlistedRequest(venue)) }
        }
        // O que a recusa chegou a fazer: nada lido do dono, nada enviado.
        #expect(transport.calls("eth_sendRawTransaction").isEmpty)
        if offered.isEmpty || offered == [.cow] || offered == [.oneInch] { #expect(await state.reads.isEmpty) }
        // "So a CoW": a CoW passa na conferencia do motor.
        if offered == [.cow] { try await engine.requireLimitSupport(try L.unlistedRequest(.cow)) }
        // Tentar de novo so quando pode mudar.
        #expect(want.support.checksAgain == (probe == .silent || probe == .failing))
    }

    @Test("O comprado da lista sem taxa: a CoW cotando, a sonda nem roda (o caminho rapido de sempre)")
    func listedBuyFastPath() async throws {
        let (engine, _, state, _) = try await P.setup(.supported)
        #expect(await engine.limitOrderSupport(sell: F.usdc, buy: EVMOneInchEngineTests.weth, amountIn: nil) == .open)
        #expect(await state.transferProbes.isEmpty)
    }

    // MARK: A rede sem a sonda (Polygon, Avalanche, Linea)

    /// O motor numa rede sem a v2 na carteira, com a CoW e a sonda de mentira.
    static func engine(on chain: Chain, _ answer: CoWPairSupport) async throws -> (EVMTradeEngine, FakeCoW, FakeTradeChain) {
        let cow = FakeCoW()
        await cow.setPairAnswer(answer)
        let state = FakeTradeChain()
        let reader = EVMReader(transport: try H.baseTransport(), rpc: [chain.id: testProviders("a", "b", "c")], history: [:],
                               privateRelays: testProviders("relay1", "relay2"))
        var services = EVMTradeServices(
            aggregator: TradeAggregator(sources: []), chainState: state, reader: reader, cow: cow, prices: FakeOracle(prices: nil),
            pendingOrders: EVMPendingLimitOrders(), confirmation: EVMConfirmationPolicy(interval: .milliseconds(1), attempts: 3)
        )
        services.oneInch = FakeOneInch()
        return (EVMTradeEngine(chain: chain, services: services)!, cow, state)
    }

    static func unlisted(on chain: Chain) -> Asset {
        Asset(chainID: chain.id, kind: .token(contract: L.unlistedContract), symbol: "XYZ", name: "XYZ", decimals: 18, coingeckoID: nil,
              isStablecoin: false, origin: .custom)
    }

    @Test("Sem a sonda na rede: o aviso da rede, nenhuma pergunta a sonda, guardado e sem tentar de novo; com a CoW cotando, so a CoW",
          arguments: [Chain.polygon, .linea, .plasma])
    func networkWithoutProbe(chain: Chain) async throws {
        #expect(EVMSellSimulation.router(on: chain) == nil)
        #expect(!TradeStateReader.transferProbeAvailable(on: chain))
        let sell = Asset.native(chain)
        let buy = Self.unlisted(on: chain)
        for (answer, want) in [(CoWPairSupport.unknown, LimitOrderPairSupport.transferFeeUncheckable),
                               (.unsupported("UnsupportedToken"), .transferFeeUncheckable), (.supported, .transferFeeUncheckableCoWOnly)] {
            let (engine, cow, state) = try await Self.engine(on: chain, answer)
            #expect(await engine.limitOrderSupport(sell: sell, buy: buy, amountIn: nil) == want)
            #expect(await engine.limitOrderSupportIfAnswered(sell: sell, buy: buy) == want)
            #expect(await state.transferProbes.isEmpty)
            // L5: a CoW sem resposta nao fica guardada; a segunda pergunta vai a ela de novo.
            if case .unknown = answer { #expect(await cow.pairQuestions.count == 2) } else { #expect(await cow.pairQuestions.count == 1) }
            #expect(!want.checksAgain)
            let offered = LimitOrderVenue.options(chain: chain, sell: sell, buy: buy, cold: false, support: want)
            #expect(offered == (want == .transferFeeUncheckableCoWOnly ? [.cow] : []))
        }
        // A Avalanche nem tem a troca (sem duas fontes que simulam): nenhuma ordem limite la, com ou sem a sonda.
        #expect(EVMTradeEngine(chain: .avalanche, services: try await Self.engine(on: .base, .unknown).0.services) == nil)
        // As redes com a sonda seguem com ela.
        for chain in [Chain.ethereum, .base, .arbitrum, .bnb] { #expect(TradeStateReader.transferProbeAvailable(on: chain), "\(chain.id)") }
    }

    // MARK: Os avisos

    @Test("Os avisos: o da rede e o do token, sem tentar de novo; os de \"so a CoW\" em cautela")
    func notices() {
        #expect(LimitOrderPairSupport.transferFeeUncheckable.notice(oneInchOffered: false)
            == "Nesta rede a carteira não consegue conferir se este token cobra taxa na transferência, então não cria ordem limite de compra dele. Use a troca imediata.")
        #expect(LimitOrderPairSupport.transferFeeUncheckableToken.notice(oneInchOffered: false)
            == "Para este token a carteira não consegue conferir se ele cobra taxa na transferência, então não cria ordem limite de compra dele. Use a troca imediata.")
        #expect(LimitOrderPairSupport.transferFeeCoWOnly.notice(oneInchOffered: false)
            == "Este token cobra taxa em cada transferência. A 1inch não executa ordem limite com ele, então a ordem vai só pela CoW. O mínimo mostrado é antes da taxa do próprio token: pode chegar menos que ele.")
        #expect(LimitOrderPairSupport.transferFeeUncheckedCoWOnly.notice(oneInchOffered: false)
            == "Não deu para conferir se este token cobra taxa na transferência. Enquanto isso, a ordem vai só pela CoW. O mínimo mostrado é antes da taxa do próprio token: pode chegar menos que ele.")
        #expect(LimitOrderPairSupport.transferFeeUncheckableCoWOnly.notice(oneInchOffered: false)
            == "A carteira não consegue conferir se este token cobra taxa na transferência, então a ordem de compra dele vai só pela CoW. O mínimo mostrado é antes da taxa do próprio token: pode chegar menos que ele.")
        for support in [LimitOrderPairSupport.transferFeeCoWOnly, .transferFeeUncheckedCoWOnly, .transferFeeUncheckableCoWOnly] {
            #expect(support.noticeIsCaution(oneInchOffered: false))
            #expect(support.cowTrades && !support.oneInchTrades)
        }
        for support in [LimitOrderPairSupport.transferFee, .transferFeeUnchecked, .transferFeeUncheckable, .transferFeeUncheckableToken] {
            #expect(!support.noticeIsCaution(oneInchOffered: false))
            #expect(!support.cowTrades && !support.oneInchTrades)
        }
        #expect(LimitOrderPairSupport.transferFeeUnchecked.checksAgain && LimitOrderPairSupport.transferFeeUncheckedCoWOnly.checksAgain)
        #expect(!LimitOrderPairSupport.transferFeeUncheckable.checksAgain && !LimitOrderPairSupport.transferFeeUncheckableToken.checksAgain)
        #expect(!LimitOrderPairSupport.transferFeeUncheckableCoWOnly.checksAgain)
        // O livro marcado na tela com "so a CoW": a CoW, nunca "Nas duas".
        #expect(LimitOrderVenue.effective(.both, chain: .base, sell: F.usdc, buy: L.unlisted, cold: false, support: .transferFeeCoWOnly) == .cow)
    }

    // MARK: A leitura do par

    @Test("O par v2: as duas fontes no zero e sem par (permanente); fontes que discordam, sem resposta")
    func pairLookup() {
        let zero = "0x" + String(repeating: "0", count: 64)
        let pair = "0x" + String(repeating: "0", count: 24) + String(repeating: "ab", count: 20)
        #expect(TradeStateReader.pairLookup([zero, zero]) == .none)
        #expect(TradeStateReader.pairLookup([pair, pair]) == .found(EVMAddress(bytes: [UInt8](repeating: 0xab, count: 20))!))
        #expect(TradeStateReader.pairLookup([pair, zero]) == .disagree)
        #expect(TradeStateReader.pairLookup([pair]) == .disagree)
        #expect(TransferFeeProbe.Answer.noPair.isPermanent && TransferFeeProbe.Answer.unavailableOnNetwork.isPermanent)
        #expect(!TransferFeeProbe.Answer.unanswered.isPermanent)
    }

    // MARK: Renovar todas e a gemea

    @Test("Renovar todas e a gemea: com \"so a CoW\" nada vai a 1inch; sem livro, nada sai")
    func batchAndTwin() throws {
        let rows = try RenewBatchTests.rows()
        for support in [LimitOrderPairSupport.transferFeeCoWOnly, .transferFeeUncheckedCoWOnly, .transferFeeUncheckableCoWOnly] {
            // A linha da CoW renova na CoW; nas duas ou so na 1inch, nada sai.
            let cow = try RenewBatchTests.plan([rows.cow], .cow, support: support)
            #expect(cow.networks.first?.creates.map(\.venue) == [.cow], "\(support)")
            for (row, books) in [(rows.oneInch, LimitOrderVenue.oneInch), (rows.cow, .oneInch), (rows.pair, .both)] {
                let plan = try RenewBatchTests.plan([row], books, support: support)
                #expect(plan.networks.isEmpty, "\(support) \(books)")
            }
        }
        for support in [LimitOrderPairSupport.transferFeeUncheckable, .transferFeeUncheckableToken] {
            for (row, books) in [(rows.oneInch, LimitOrderVenue.oneInch), (rows.cow, .oneInch), (rows.cow, .cow), (rows.pair, .both)] {
                let plan = try RenewBatchTests.plan([row], books, support: support)
                #expect(plan.networks.isEmpty && plan.skipped.count == 1, "\(support) \(books)")
            }
        }
    }
}
