@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// "Max" na moeda nativa numa ordem limite (caca de bugs de 19/12/2026; c-222): no XRP Ledger e na Stellar o valor do toque ja
/// passa no planejador de verdade, com a linha de confianca aberta e sem ela; na EVM (e em qualquer recusa que sobre), uma
/// descida automatica so, so no "Max" (`LimitNativeShortfall.autoRefit`), passa. O valor digitado nunca muda sozinho, e nunca sobe.
@Suite("Ordem limite: o Max na nativa cabe no plano")
struct LimitNativeMaxTests {
    typealias X = XRPLTradeTests
    typealias S = StellarEngineTests

    // MARK: A regra

    @Test("O que cabe: o pedido menos o que faltou, com um quarto da taxa e da reserva de folga; so desce; sem sobra, nil")
    func fittedRule() throws {
        // Pediu 100 de venda; a taxa e a reserva sao 8; havia 104: faltaram 4, mais 2 de folga.
        let short = LimitNativeShortfall(needed: 108, available: 104, amountIn: 100, message: "m")
        #expect(short.fitted == 94)
        // So a taxa ja nao cabe (o que faltou nao e da venda): nada a descer.
        #expect(LimitNativeShortfall(needed: 8, available: 4, amountIn: 100, message: "m").fitted == nil)
        // Nada sobra.
        #expect(LimitNativeShortfall(needed: 108, available: 5, amountIn: 100, message: "m").fitted == nil)
        // Nao faltou nada: nada a descer.
        #expect(LimitNativeShortfall(needed: 100, available: 100, amountIn: 100, message: "m").fitted == nil)
        // A recusa de outra coisa, ou vendendo um token, fica a de sempre.
        #expect(LimitNativeShortfall.from(CoWRefusal.zeroBuyAmount, sellsNative: true, amountIn: 1, message: "m") == nil)
        #expect(LimitNativeShortfall.from(XRPLPlanError.insufficientFunds(spendable: 1, required: 2), sellsNative: false, amountIn: 1,
                                          message: "m") == nil)
        let token = try StellarAsset(code: "USDC", issuer: "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN")
        #expect(LimitNativeShortfall.from(StellarPlanError.insufficientBalance(available: 1, required: 2, asset: token),
                                          sellsNative: true, amountIn: 1, message: "m") == nil)
        // A reserva antes do plano: por transacao, a do objeto novo e a taxa no teto; com a linha a abrir, duas. Na EVM, o plano diz.
        #expect(LimitNativeShortfall.reserveBeforePlan(.xrpl, opensTrustline: false) == 201_000)
        #expect(LimitNativeShortfall.reserveBeforePlan(.xrpl, opensTrustline: true) == 402_000)
        #expect(LimitNativeShortfall.reserveBeforePlan(.stellar, opensTrustline: false) == 5_100_000)
        #expect(LimitNativeShortfall.reserveBeforePlan(.stellar, opensTrustline: true) == 10_200_000)
        #expect(LimitNativeShortfall.reserveBeforePlan(.base, opensTrustline: true) == 0)
        // A linha conta como nova quando a conta nao mostra saldo do comprado (o lado seguro); a nativa nunca pede linha.
        #expect(LimitNativeShortfall.opensTrustline(buy: X.rlusd, held: nil))
        #expect(LimitNativeShortfall.opensTrustline(buy: X.rlusd, held: 0))
        #expect(!LimitNativeShortfall.opensTrustline(buy: X.rlusd, held: 5))
        #expect(!LimitNativeShortfall.opensTrustline(buy: X.xrp, held: nil))
        // A linha sob o "Voce vende".
        #expect(LimitNativeShortfall.maxNote(.xrpl) == "Máx. já sem a taxa e a reserva da rede")
        #expect(LimitNativeShortfall.maxNote(.stellar) == "Máx. já sem a taxa e a reserva da rede")
        #expect(LimitNativeShortfall.maxNote(.base) == "Máx. já sem a taxa da rede")
    }

    @Test("A descida automatica: so no Max, uma vez por toque, e so com o valor do campo; o digitado fica com a recusa de sempre")
    func autoRefitRule() {
        let short = LimitNativeShortfall(needed: 108, available: 104, amountIn: 100, message: "m")
        #expect(LimitNativeShortfall.autoRefit(short, maxActive: true, alreadyRefitted: false, fieldAmount: 100) == 94)
        // O valor digitado: nunca desce sozinho.
        #expect(LimitNativeShortfall.autoRefit(short, maxActive: false, alreadyRefitted: false, fieldAmount: 100) == nil)
        // A segunda recusa do mesmo toque: o erro do planejador, sem laco.
        #expect(LimitNativeShortfall.autoRefit(short, maxActive: true, alreadyRefitted: true, fieldAmount: 100) == nil)
        // O campo ja mudou: a recusa era de outro valor.
        #expect(LimitNativeShortfall.autoRefit(short, maxActive: true, alreadyRefitted: false, fieldAmount: 99) == nil)
        // Nada que caiba: a recusa de sempre.
        #expect(LimitNativeShortfall.autoRefit(LimitNativeShortfall(needed: 8, available: 4, amountIn: 100, message: "m"),
                                               maxActive: true, alreadyRefitted: false, fieldAmount: 100) == nil)
    }

    // MARK: EVM (CoW)

    static func cowState(balance: BigUInt, baseFee: BigUInt = 5_000_000_000) -> CoWChainState {
        CoWChainState(
            network: EVMNetworkState(chain: .base, pendingNonces: [3, 3], baseFeePerGas: baseFee,
                                     priorityFees: EVMPriorityFees(slow: 1_000_000, normal: 1_000_000, fast: 1_000_000),
                                     gasEstimate: 46_000, l1DataFee: BigUInt(1_000_000_000), nativeBalance: balance, destinationHasCode: true),
            sellToken: EVMTokenState(contractHasCode: true, balance: 0, allowance: 0),
            wrapGasEstimate: 30_000, wrapL1DataFee: BigUInt(1_000_000_000), openOrdersSellTotal: 0
        )
    }

    static func cowPlan(_ amount: BigUInt, state: CoWChainState, now: Date = Date(timeIntervalSince1970: 1_800_000_000),
                        extraMinimum: BigUInt = 0) throws -> CoWLimitOrderPlan {
        let account = try EVMEngineSupport.account(try EVMTestAccounts.testAccount(on: .base), chain: .base)
        let sell = try EVMEngineSupport.resolve(.native(.base), on: .base, allowUnlisted: true).tradeAsset(on: .base)
        let buy = try EVMEngineSupport.resolve(EVMTradeFixtures.usdc, on: .base, allowUnlisted: true).tradeAsset(on: .base)
        // 1 ETH = 3.000 USDC, arredondado para cima.
        let wei = BigUInt(decimal: "1000000000000000000")!
        let minimum = (amount * 3_000_000_000 + wei - 1) / wei + extraMinimum
        let intent = try CoWLimitOrderIntent(owner: account.address, sell: sell, buy: buy, sellAmount: amount, buyAmount: minimum,
                                             validFor: 7 * 86_400, partiallyFillable: true)
        return try CoWPlanner.planLimitOrder(walletID: UUID(), account: account, intent: intent, state: state, stackingConfirmed: true,
                                             now: now)
    }

    @Test("EVM, CoW: o Max (o saldo inteiro) e recusado; a descida automatica, uma so, passa, mesmo com o gas 10% mais caro")
    func cowMaxFits() throws {
        let balance = BigUInt(decimal: "500000000000000000")!
        let max = balance - LimitNativeShortfall.reserveBeforePlan(.base, opensTrustline: false)
        var refused: LimitNativeShortfall?
        do { _ = try Self.cowPlan(max, state: Self.cowState(balance: balance)) } catch {
            refused = LimitNativeShortfall.from(error, sellsNative: true, amountIn: max, message: "m")
        }
        let short = try #require(refused)
        let fitted = try #require(LimitNativeShortfall.autoRefit(short, maxActive: true, alreadyRefitted: false, fieldAmount: max))
        #expect(fitted < max)
        let plan = try Self.cowPlan(fitted, state: Self.cowState(balance: balance))
        #expect(plan.signingPlan.review.outgoing?.amount == fitted)
        // O gas subiu um pouco entre a recusa e a revisao de novo: a folga ainda cobre.
        _ = try Self.cowPlan(fitted, state: Self.cowState(balance: balance, baseFee: 5_500_000_000))
    }

    // MARK: XRP Ledger

    static func xrpRequest(_ amount: BigUInt) -> LimitOrderRequest {
        LimitOrderRequest(walletID: UUID(), chain: .xrpl, account: TestAccounts.xrpl, sell: X.xrp, buy: X.rlusd, amountIn: amount,
                          minimumOut: amount * 8 / 5, validFor: 86_400)
    }

    /// O "Max" da tela: o que o saldo deixa mover (o gastavel do planejador, a mesma conta da reserva atual), menos a reserva
    /// antes do plano. O gastavel sai da recusa de um pedido grande demais.
    static func spendable(_ plan: (BigUInt) async throws -> SigningPlan) async throws -> BigUInt {
        do {
            _ = try await plan(BigUInt(100_000_000_000_000))
            Issue.record("um pedido de 100 milhoes passou")
            return 0
        } catch let short as LimitNativeShortfall {
            return short.available
        }
    }

    /// O Max do toque (`free` menos `reserveBeforePlan`) passa no planejador de primeira, sem descida.
    static func tapFits(chain: Chain, free: BigUInt, opensTrustline: Bool, _ plan: (BigUInt) async throws -> SigningPlan) async throws {
        let max = free - LimitNativeShortfall.reserveBeforePlan(chain, opensTrustline: opensTrustline)
        let built = try await plan(max)
        #expect(built.review.outgoing?.amount == max, "\(chain.id) linha a abrir: \(opensTrustline)")
    }

    /// A descida automatica: o Max contado sem a linha que falta e recusado; uma descida so, so no Max, e passa.
    static func refitOnce(_ max: BigUInt, _ plan: (BigUInt) async throws -> SigningPlan) async throws {
        var refused: LimitNativeShortfall?
        do { _ = try await plan(max) } catch let short as LimitNativeShortfall { refused = short }
        let short = try #require(refused)
        #expect(LimitNativeShortfall.autoRefit(short, maxActive: false, alreadyRefitted: false, fieldAmount: max) == nil)
        let fitted = try #require(LimitNativeShortfall.autoRefit(short, maxActive: true, alreadyRefitted: false, fieldAmount: max))
        #expect(fitted < max)
        let built = try await plan(fitted)
        #expect(built.review.outgoing?.amount == fitted)
    }

    /// A conta do dono com a linha de RLUSD aberta (com saldo), no ledger pedido: o resto da rede gravada igual.
    static func xrpEngine(line: Bool) throws -> XRPLTradeEngine {
        let fake = try XRPLTestNetwork.fake()
        if line {
            fake.on("account_lines") { _, params in
                guard params["account"] as? String == XRPLTestNetwork.owner, let ledger = params["ledger_index"] as? Int else { return nil }
                guard case .issued(let code, let issuer) = X.rlusd.kind else { return nil }
                return try JSONSerialization.data(withJSONObject: ["result": [
                    "account": XRPLTestNetwork.owner, "ledger_index": ledger, "validated": true, "status": "success",
                    "lines": [["account": issuer, "currency": code, "balance": "5", "limit": "1000000000"]],
                ] as [String: Any]])
            }
        }
        return try X.engine(fake)
    }

    @Test("XRP Ledger: o Max do toque passa de primeira, com a linha de confianca aberta e sem ela; contado sem a que falta, uma descida")
    func xrpMaxFits() async throws {
        // O livre da tela e o gastavel do planejador (o saldo menos a reserva atual da conta): sai da recusa de um pedido grande,
        // com a linha ja aberta (sem a linha, a recusa viria depois da reserva dela).
        let opened = try Self.xrpEngine(line: true)
        let free = try await Self.spendable { try await opened.planLimitOrder(Self.xrpRequest($0)) }
        try await Self.tapFits(chain: .xrpl, free: free, opensTrustline: false) { try await opened.planLimitOrder(Self.xrpRequest($0)) }
        let missing = try Self.xrpEngine(line: false)
        try await Self.tapFits(chain: .xrpl, free: free, opensTrustline: true) { try await missing.planLimitOrder(Self.xrpRequest($0)) }
        try await Self.refitOnce(free - LimitNativeShortfall.reserveBeforePlan(.xrpl, opensTrustline: false)) {
            try await missing.planLimitOrder(Self.xrpRequest($0))
        }
    }

    // MARK: Stellar

    /// A conta gravada tem a linha de USDC (com saldo, 3 subentradas); sem ela, a mesma conta com 2 subentradas.
    static func stellarEngine(line: Bool) throws -> StellarTradeEngine {
        guard !line else { return StellarTradeEngine(reader: S.reader(try S.network()), prices: StellarTradeTests.noPrices) }
        var owner: [String: Data] = [:]
        for name in ["sdf", "lobstr"] {
            var json = try #require(try JSONSerialization.jsonObject(with: try EngineFixture.data("stellar", "account-dono-\(name).json")) as? [String: Any])
            let balances = try #require(json["balances"] as? [[String: Any]])
            #expect(json["subentry_count"] as? Int == 3)
            json["balances"] = balances.filter { $0["asset_code"] as? String != "USDC" }
            json["subentry_count"] = 2
            owner[name] = try JSONSerialization.data(withJSONObject: json)
        }
        return StellarTradeEngine(reader: S.reader(try S.network(owner: owner)), prices: StellarTradeTests.noPrices)
    }

    static func stellarRequest(_ amount: BigUInt) -> LimitOrderRequest {
        LimitOrderRequest(walletID: UUID(), chain: .stellar, account: TestAccounts.stellar, sell: S.xlm, buy: S.usdc, amountIn: amount,
                          minimumOut: amount / 5, validFor: nil)
    }

    @Test("Stellar: o Max do toque passa de primeira, com a linha de confianca aberta e sem ela; contado sem a que falta, uma descida")
    func stellarMaxFits() async throws {
        // O livre da tela: o saldo menos a reserva atual (2 + subentradas, 0,5 XLM cada) e o preso em ofertas. A recusa de um pedido
        // grande diz o gastavel com as subentradas novas do plano (1 com a linha aberta, 2 sem ela): o livre e ele mais elas.
        let opened = try Self.stellarEngine(line: true)
        let freeOpened = try await Self.spendable { try await opened.planLimitOrder(Self.stellarRequest($0)) } + 5_000_000
        #expect(freeOpened.description == "7260154908499")  // 726.017,9908499 XLM menos 5 x 0,5
        try await Self.tapFits(chain: .stellar, free: freeOpened, opensTrustline: false) { try await opened.planLimitOrder(Self.stellarRequest($0)) }
        let missing = try Self.stellarEngine(line: false)
        let freeMissing = try await Self.spendable { try await missing.planLimitOrder(Self.stellarRequest($0)) } + 2 * 5_000_000
        #expect(freeMissing.description == "7260159908499")  // menos 4 x 0,5
        try await Self.tapFits(chain: .stellar, free: freeMissing, opensTrustline: true) { try await missing.planLimitOrder(Self.stellarRequest($0)) }
        try await Self.refitOnce(freeMissing - LimitNativeShortfall.reserveBeforePlan(.stellar, opensTrustline: false)) {
            try await missing.planLimitOrder(Self.stellarRequest($0))
        }
    }
}

/// A remontagem calada da revisao da ordem limite (caca de bugs de 19/12/2026): o "Válida até" que muda de minuto e a taxa que
/// desce nao derrubam os aceites; o minimo, a taxa que sobe, o valor, qualquer outra linha derrubam. Com o planejador da CoW de
/// verdade.
@Suite("Ordem limite: a remontagem calada so derruba os aceites quando algo aceito mudou")
struct LimitQuietRebuildTests {
    typealias M = LimitNativeMaxTests
    static let amount = BigUInt(decimal: "100000000000000000")!
    static let first = Date(timeIntervalSince1970: 1_800_000_030)
    /// 50 segundos depois (`quietRefreshAfter`): o prazo passa para o minuto seguinte.
    static let later = first.addingTimeInterval(50)

    static func review(at now: Date, baseFee: BigUInt = 5_000_000_000, extraMinimum: BigUInt = 0, amount: BigUInt = amount) throws -> PlanReview {
        try M.cowPlan(amount, state: M.cowState(balance: BigUInt(decimal: "2000000000000000000")!, baseFee: baseFee), now: now,
                      extraMinimum: extraMinimum).signingPlan.review
    }

    @Test("O prazo de outro minuto: a revisao muda, os aceites ficam; a taxa que desce ou fica tambem")
    func keeps() throws {
        let shown = try Self.review(at: Self.first)
        let rebuilt = try Self.review(at: Self.later)
        #expect(rebuilt != shown)
        let changed = zip(rebuilt.lines, shown.lines).filter { $0 != $1 }
        #expect(changed.count == 1 && changed.first?.0.role == .expiry)
        #expect(rebuilt.keepsAcknowledgements(of: shown))
        #expect(shown.keepsAcknowledgements(of: shown))
        // O gas desceu: a taxa mostrada desce, e os aceites ficam.
        #expect(try Self.review(at: Self.later, baseFee: 4_000_000_000).keepsAcknowledgements(of: shown))
    }

    @Test("O minimo, a taxa que sobe ou o valor mudaram: os aceites caem")
    func resets() throws {
        let shown = try Self.review(at: Self.first)
        #expect(!(try Self.review(at: Self.later, extraMinimum: 1)).keepsAcknowledgements(of: shown))
        #expect(!(try Self.review(at: Self.first, extraMinimum: 1)).keepsAcknowledgements(of: shown))
        #expect(!(try Self.review(at: Self.later, baseFee: 6_000_000_000)).keepsAcknowledgements(of: shown))
        #expect(!(try Self.review(at: Self.later, amount: Self.amount - 1)).keepsAcknowledgements(of: shown))
        // Uma linha de prazo ou de taxa trocada por outra (outro rotulo) nunca passa, nem um aviso novo.
        let relabeled = PlanReview(kind: shown.kind, title: shown.title, lines: shown.lines.map {
            $0.role == .expiry ? PlanReview.Line("Outra", $0.value, role: .expiry) : $0
        }, warnings: shown.warnings, transactionCount: shown.transactionCount, outgoing: shown.outgoing,
           incomingMinimum: shown.incomingMinimum, beneficiary: shown.beneficiary)
        #expect(!relabeled.keepsAcknowledgements(of: shown))
        let warned = PlanReview(kind: shown.kind, title: shown.title, lines: shown.lines, warnings: shown.warnings + [.unlimitedApproval],
                                transactionCount: shown.transactionCount, outgoing: shown.outgoing,
                                incomingMinimum: shown.incomingMinimum, beneficiary: shown.beneficiary)
        #expect(!warned.keepsAcknowledgements(of: shown))
    }
}

/// O alto da folha da ordem (caca de bugs de 19/12/2026): o total com o minimo inteiro; sem o minimo inteiro, o que falta com
/// o minimo dele; nunca o total com o minimo do que falta.
@Suite("Ordem limite: o alto da folha junta o total com o minimo inteiro")
struct OpenOrderHeadlineTests {
    static func order(total: BigUInt?, remaining: BigUInt, minimum: BigUInt, totalMinimum: BigUInt?) -> OpenOrder {
        var order = OpenOrder(id: "0x01", chain: .base, sellAssetID: "base:native", buyAssetID: "base:usdc", remainingSell: remaining,
                              minimumBuy: minimum, expiresAt: nil, sources: 1, cancellations: [.offchain], totalSell: total)
        order.totalMinimumBuy = totalMinimum
        return order
    }

    @Test("10 ETH por 30.000, 6 executados: o alto e 10 por 30.000; sem o minimo inteiro, 4 por 12.000; sem execucao, a ordem")
    func headline() {
        let partial = Self.order(total: 10, remaining: 4, minimum: 12_000, totalMinimum: 30_000)
        #expect(partial.headline == (10, 30_000))
        #expect(Self.order(total: 10, remaining: 4, minimum: 12_000, totalMinimum: nil).headline == (4, 12_000))
        #expect(Self.order(total: 10, remaining: 10, minimum: 30_000, totalMinimum: 30_000).headline == (10, 30_000))
        #expect(Self.order(total: nil, remaining: 4, minimum: 12_000, totalMinimum: nil).headline == (4, 12_000))
    }

    @Test("A ordem da CoW lida do livro leva o minimo inteiro assinado")
    func cowCarriesTotalMinimum() throws {
        let uid = [UInt8](repeating: 7, count: 56)
        let someone = try EVMAddress("0x1111111111111111111111111111111111111111")
        let status = CoWOrderStatus(uid: uid, status: .open, invalidated: false, owner: someone, sellToken: someone, buyToken: someone,
                                    receiver: someone, sellAmount: 10, buyAmount: 30_000, validTo: 1_900_000_000,
                                    executedSellAmount: 6, executedBuyAmount: 18_000)
        let order = EVMTradeEngine.openOrder(chain: .base)(status)
        #expect(order.remainingSell == 4 && order.minimumBuy == 12_000 && order.totalMinimumBuy == 30_000)
        #expect(order.headline == (10, 30_000))
    }
}
