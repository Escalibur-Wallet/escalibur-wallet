@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburEngines

/// A ordem limite, o cancelamento e a linha de confianca do XRP Ledger e da Stellar assinados na Escalibur Cold: o prazo da
/// fria gravado na transacao (LastLedgerSequence, timeBounds) e a conferencia dele pela hora da rede antes de transmitir.
/// Tudo contra respostas gravadas, sem rede.
@Suite("Escalibur Cold: prazo da ordem limite no XRP Ledger e na Stellar")
struct ColdLedgerTradeEngineTests {
    typealias N = XRPLTestNetwork
    typealias X = XRPLTradeTests
    typealias S = StellarEngineTests
    typealias T = StellarTradeTests

    // MARK: XRP Ledger

    static func xrpLimit(cold: Bool) async throws -> SigningPlan {
        try await X.engine(try N.fake()).planLimitOrder(LimitOrderRequest(
            walletID: UUID(), chain: .xrpl, account: TestAccounts.xrpl, sell: X.xrp, buy: X.rlusd,
            amountIn: 5_000_000, minimumOut: 8_000_000, validFor: 86_400, signsOnColdDevice: cold
        ))
    }

    static func lastLedgers(_ plan: SigningPlan) -> [UInt32] {
        plan.transactions.compactMap { ($0 as? XRPLTransaction)?.lastLedgerSequence }
    }

    @Test("XRP pela fria: a linha de confianca e a oferta (dois pedidos) valem 300 ledgers; assinadas aqui, 20")
    func xrpLimitWindow() async throws {
        let cold = try await Self.xrpLimit(cold: true)
        #expect(cold.review.kind == .limitOrder && cold.transactions.count == 2)
        #expect(Self.lastLedgers(cold) == [N.ledger + XRPLPlanner.coldPairLedgerWindow, N.ledger + XRPLPlanner.coldPairLedgerWindow])
        let hot = try await Self.xrpLimit(cold: false)
        #expect(Self.lastLedgers(hot) == [N.ledger + XRPLPlanner.ledgerWindow, N.ledger + XRPLPlanner.ledgerWindow])
        // O resto do plano nao muda com quem assina: mesmas Sequences, mesma oferta.
        let (coldOffer, hotOffer) = (try X.offer(cold).1, try X.offer(hot).1)
        #expect(coldOffer.takerGets == hotOffer.takerGets && coldOffer.takerPays == hotOffer.takerPays && coldOffer.options == hotOffer.options)
        #expect(XRPLPlanner.validityLedgers(.coldDevice) == 150 && XRPLPlanner.validityLedgers(.coldDevice, requests: 2) == 300)
        #expect(XRPLPlanner.validityLedgers(.immediate, requests: 2) == 20)
    }

    @Test("XRP pela fria: o cancelamento vale 150 ledgers; o quente, 20")
    func xrpCancelWindow() async throws {
        let fake = try N.fake()
        fake.on("account_offers") { _, params in params["account"] as? String == N.owner ? X.accountOffers() : nil }
        let engine = try X.engine(fake)
        let open = try #require(try await engine.openOrders(account: TestAccounts.xrpl).first)
        let cold = try await engine.planCancel(open, walletID: UUID(), account: TestAccounts.xrpl, via: .onchain, nonceQueue: nil,
                                               signsOnColdDevice: true)
        #expect(cold.review.kind == .cancelOrder && Self.lastLedgers(cold) == [N.ledger + XRPLPlanner.coldLedgerWindow])
        let hot = try await engine.planCancel(open, walletID: UUID(), account: TestAccounts.xrpl)
        #expect(Self.lastLedgers(hot) == [N.ledger + XRPLPlanner.ledgerWindow])
    }

    @Test("XRP: vencida quando o ledger validado chega ao LastLedgerSequence de qualquer uma das duas; nada vai ao submit")
    func xrpExpiry() async throws {
        let plan = try await Self.xrpLimit(cold: true)
        let signed = try plan.transactions.map(N.signed)
        let last = try #require(Self.lastLedgers(plan).first)
        func answer(validated: UInt32, _ signed: [SignedTransaction]) async throws -> SignedExpiry {
            let info = try EngineFixture.data("xrpl", "server_info.json", replacing: [("\"seq\":107244179", "\"seq\":\(validated)")])
            let fake = try N.fake(serverInfo: info)
            let engine = try X.engine(fake)
            let result = await engine.expiry(of: signed, plan: plan)
            #expect(!fake.calls.contains { $0.method == "submit" })
            return result
        }
        #expect(try await answer(validated: N.ledger, signed) == .valid)
        #expect(try await answer(validated: last - 1, signed) == .valid)
        #expect(try await answer(validated: last, signed) == .expired)
        // Uma assinatura so, para um plano de duas: nada se conclui.
        #expect(try await answer(validated: last, [signed[0]]) == .unknown)
        let offline = try X.engine(FakeRPC())
        #expect(await offline.expiry(of: signed, plan: plan) == .unknown)
        // A conta das duas: uma vencida vence o plano inteiro.
        #expect(XRPLTradeEngine.expiry(lastLedgers: [200, 100], validated: 100) == .expired)
        #expect(XRPLTradeEngine.expiry(lastLedgers: [200, 201], validated: 199) == .valid)
        #expect(XRPLTradeEngine.expiry(lastLedgers: [], validated: 1) == .unknown)
    }

    @Test("XRP pela fria: a troca imediata leva o prazo da fria e uma Expiration que passa dele")
    func xrpSwapWindow() async throws {
        let engine = try X.engine(try N.fake())
        func request(cold: Bool) -> TradeRequest {
            TradeRequest(walletID: UUID(), chain: .xrpl, account: TestAccounts.xrpl, sell: X.xrp, buy: X.rlusd, amountIn: 10_000_000,
                         slippageBasisPoints: 50, acceptsUnanchored: true, signsOnColdDevice: cold)
        }
        let before = Date()
        let cold = try await engine.plan(request(cold: true), quote: try await engine.quote(request(cold: true)))
        #expect(cold.review.kind == .swap && cold.transactions.count == 2)
        #expect(Self.lastLedgers(cold) == [N.ledger + XRPLPlanner.coldPairLedgerWindow, N.ledger + XRPLPlanner.coldPairLedgerWindow])
        let (_, offer) = try X.offer(cold)
        #expect(offer.options == [.sell, .fillOrKill])
        let expiration = try #require(offer.expiration)
        let expected = try #require(XRPLPlanner.rippleTime(before.addingTimeInterval(XRPLTradeEngine.coldSwapExpiration)))
        // Entre a hora de antes e a de depois do plano (a maquina carregada leva segundos entre as duas).
        let latest = try #require(XRPLPlanner.rippleTime(Date().addingTimeInterval(XRPLTradeEngine.coldSwapExpiration)))
        #expect(expiration >= expected && expiration <= latest + 1)
        let hot = try await engine.plan(request(cold: false), quote: try await engine.quote(request(cold: false)))
        #expect(Self.lastLedgers(hot) == [N.ledger + XRPLPlanner.ledgerWindow, N.ledger + XRPLPlanner.ledgerWindow])
    }

    // MARK: Stellar

    @Test("Stellar pela fria: a troca imediata vale 10 minutos, do relogio conferido contra o ultimo ledger")
    func stellarSwapWindow() async throws {
        let engine = Self.stellarEngine(try S.network(), offset: 30)
        let request = TradeRequest(walletID: UUID(), chain: .stellar, account: TestAccounts.stellar, sell: S.xlm, buy: S.usdc,
                                   amountIn: 1_000_000_000, slippageBasisPoints: 50, acceptsUnanchored: true, signsOnColdDevice: true)
        let plan = try await engine.plan(request, quote: try await engine.quote(request))
        #expect(plan.review.kind == .swap)
        #expect(try Self.maxTime(plan) == UInt64(Self.ledgerClose.timeIntervalSince1970) + 30 + UInt64(SigningWindow.coldSeconds))
    }

    static let ledgerClose = ColdDeadlineTests.ledgerClose

    static func stellarEngine(_ fake: FakeHTTP, offset: TimeInterval) -> StellarTradeEngine {
        StellarTradeEngine(reader: S.reader(fake), prices: T.noPrices, now: { Self.ledgerClose.addingTimeInterval(offset) })
    }

    static func maxTime(_ plan: SigningPlan) throws -> UInt64 {
        let tx = try #require(plan.transactions.first as? StellarTransaction)
        return try #require(tx.tx.timeBounds).maxTime
    }

    static func stellarLimit(cold: Bool, offset: TimeInterval = 30) async throws -> SigningPlan {
        try await Self.stellarEngine(try S.network(), offset: offset).planLimitOrder(LimitOrderRequest(
            walletID: UUID(), chain: .stellar, account: TestAccounts.stellar, sell: S.usdc, buy: S.xlm,
            amountIn: 100_000_000, minimumOut: 500_000_000, validFor: nil, signsOnColdDevice: cold
        ))
    }

    @Test("Stellar pela fria: a ordem e o cancelamento valem 10 minutos, de um relogio conferido contra o ultimo ledger")
    func stellarWindow() async throws {
        let close = UInt64(Self.ledgerClose.timeIntervalSince1970)
        let cold = try await Self.stellarLimit(cold: true)
        let coldMax = try Self.maxTime(cold)
        #expect(cold.review.kind == .limitOrder && coldMax == close + 30 + UInt64(SigningWindow.coldSeconds))
        for offset in [StellarPlanner.maxClockSkew + 1, -3_600] {
            await #expect(throws: SendEngineError.message(StellarPlanError.deviceClockSkew.reason), "\(offset)") {
                _ = try await Self.stellarLimit(cold: true, offset: offset)
            }
        }
        // O quente nao le o relogio do ledger e continua com 180 s do relogio de agora.
        let before = UInt64(Date().timeIntervalSince1970)
        let hot = try await Self.stellarLimit(cold: false, offset: 3_600)
        let hotMax = try Self.maxTime(hot)
        #expect(hotMax >= before + StellarLimits.validitySeconds && hotMax <= before + StellarLimits.validitySeconds + 5)

        let fake = try S.network()
        fake.on("horizon-a.test/accounts/\(S.owner)/offers", data: T.offers([111]))
        fake.on("horizon-b.test/accounts/\(S.owner)/offers", data: T.offers([111]))
        let engine = Self.stellarEngine(fake, offset: 30)
        let open = try #require(try await engine.openOrders(account: TestAccounts.stellar).first)
        let cancel = try await engine.planCancel(open, walletID: UUID(), account: TestAccounts.stellar, via: .onchain, nonceQueue: nil,
                                                 signsOnColdDevice: true)
        let cancelMax = try Self.maxTime(cancel)
        #expect(cancel.review.kind == .cancelOrder && cancelMax == close + 30 + UInt64(SigningWindow.coldSeconds))
    }

    @Test("Stellar: vencida quando o ultimo ledger fechou no maxTime ou depois; id de outra transacao ou sem leitura, nada se conclui")
    func stellarExpiry() async throws {
        func planned(maxTimeOffset: TimeInterval) async throws -> (SigningPlan, SignedTransaction) {
            let now = Self.ledgerClose.addingTimeInterval(maxTimeOffset - TimeInterval(StellarLimits.validitySeconds))
            let plan = try await StellarSendEngine(reader: S.reader(try S.network()), now: { now })
                .plan(ColdDeadlineTests.stellarRequest(window: .immediate))
            let tx = try #require(plan.transactions.first as? StellarTransaction)
            return (plan, SignedTransaction(chainID: "stellar", raw: [], encoded: "", id: Hex.encode(tx.hash)))
        }
        let engine = Self.stellarEngine(try S.network(), offset: 0)
        let (valid, validSigned) = try await planned(maxTimeOffset: 1)
        #expect(await engine.expiry(of: [validSigned], plan: valid) == .valid)
        let (edge, edgeSigned) = try await planned(maxTimeOffset: 0)
        #expect(await engine.expiry(of: [edgeSigned], plan: edge) == .expired)
        #expect(await engine.expiry(of: [validSigned], plan: edge) == .unknown)
        #expect(await Self.stellarEngine(FakeHTTP(), offset: 0).expiry(of: [edgeSigned], plan: edge) == .unknown)
    }

    // MARK: Lista "Para assinar"

    @Test("XRP, lista Para assinar: a ordem seguinte pula a Sequence das anteriores e nao abre de novo a linha que uma delas abre")
    func xrpListAhead() async throws {
        let engine = try X.engine(try N.fake())
        func request(_ batch: LimitOrderRequest.LimitOrderBatch?) -> LimitOrderRequest {
            LimitOrderRequest(walletID: UUID(), chain: .xrpl, account: TestAccounts.xrpl, sell: X.xrp, buy: X.rlusd, amountIn: 5_000_000,
                              minimumOut: 8_000_000, validFor: nil, batch: batch, signsOnColdDevice: true)
        }
        let first = try await engine.planLimitOrder(request(nil))
        let base = try #require((first.transactions.first as? XRPLTransaction)?.sequence)
        #expect(first.transactions.count == 2)
        let next = try await engine.planLimitOrder(request(.init(othersSelling: 5_000_000, allowanceCoveredByEarlier: false, plannedAhead: 2,
                                                                 objectsAhead: 2, trustlinesAhead: [X.rlusd.id])))
        #expect(next.transactions.count == 1)
        let offer = try #require(next.transactions.first as? XRPLTransaction)
        #expect(offer.sequence == base + 2 && offer.lastLedgerSequence == N.ledger + XRPLPlanner.coldPairLedgerWindow)
    }

    @Test("Stellar, lista Para assinar: sequencia, subentradas, saldo vendido e a linha aberta antes contam no estado da proxima")
    func stellarListAhead() throws {
        let usdc = try StellarAsset(code: "USDC", issuer: "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN")
        let other = try StellarAsset(code: "EURC", issuer: "GB3FQB7JYQ37PVYL3DE7ZWYMQCDXZFQBLA23HHJOYA3MIOHCSLT3BCYY")
        let account = try #require(StellarAccountID(address: S.owner))
        let state = StellarAccountState(account: account, sequence: 100, balance: 50_000_000, subentryCount: 1,
                                        trustlines: [StellarTrustline(asset: usdc, balance: 30_000_000, limit: 1_000_000_000)])
        #expect(try StellarTradeEngine.ahead(state, batch: nil, sell: usdc, buy: other, buyID: "x") == state)
        let batch = LimitOrderRequest.LimitOrderBatch(othersSelling: 10_000_000, allowanceCoveredByEarlier: false, plannedAhead: 3,
                                                      objectsAhead: 4, trustlinesAhead: ["stellar:EURC:GB3FQB7JYQ37PVYL3DE7ZWYMQCDXZFQBLA23HHJOYA3MIOHCSLT3BCYY"])
        let after = try StellarTradeEngine.ahead(state, batch: batch, sell: usdc, buy: other,
                                                 buyID: "stellar:EURC:GB3FQB7JYQ37PVYL3DE7ZWYMQCDXZFQBLA23HHJOYA3MIOHCSLT3BCYY")
        #expect(after.sequence == 103 && after.subentryCount == 5 && after.balance == 50_000_000)
        #expect(after.trustline(for: usdc)?.balance == 20_000_000 && after.trustline(for: other)?.balance == 0)
        // Vendendo o XLM, o saldo nativo desconta o que as anteriores vendem.
        #expect(try StellarTradeEngine.ahead(state, batch: batch, sell: .native, buy: other, buyID: "y").balance == 40_000_000)
    }

    @Test("Os outros motores de troca nao conferem prazo: nada se conclui")
    func defaults() async throws {
        let engine = try #require(TradeEngines.engine(for: .ethereum))
        let plan = try ColdDeadlineTests.anyPlan()
        #expect(await engine.expiry(of: [], plan: plan) == .unknown)
    }
}
