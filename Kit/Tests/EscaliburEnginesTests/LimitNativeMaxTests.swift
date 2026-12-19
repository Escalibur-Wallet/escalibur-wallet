@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// "Max" na moeda nativa numa ordem limite (caca de bugs de 19/12/2026): o valor que o "Max" da, depois de no maximo uma
/// descida pela recusa do proprio planejador (`LimitNativeShortfall.fitted`), passa no planejador de verdade, em cada familia
/// com ordem limite (CoW na EVM, XRP Ledger, Stellar). E nunca sobe.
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
        // A reserva antes do plano: a da oferta e a taxa no XRP Ledger e na Stellar; na EVM, o plano diz.
        #expect(LimitNativeShortfall.reserveBeforePlan(.xrpl) == 201_000)
        #expect(LimitNativeShortfall.reserveBeforePlan(.stellar) == 5_100_000)
        #expect(LimitNativeShortfall.reserveBeforePlan(.base) == 0)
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

    @Test("EVM, CoW: o Max (o saldo inteiro) e recusado; o valor descido pelos numeros da recusa passa, mesmo com o gas 10% mais caro")
    func cowMaxFits() throws {
        let balance = BigUInt(decimal: "500000000000000000")!
        let max = balance - LimitNativeShortfall.reserveBeforePlan(.base)
        var refused: LimitNativeShortfall?
        do { _ = try Self.cowPlan(max, state: Self.cowState(balance: balance)) } catch {
            refused = LimitNativeShortfall.from(error, sellsNative: true, amountIn: max, message: "m")
        }
        let short = try #require(refused)
        let fitted = try #require(short.fitted)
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

    static func maxFits(chain: Chain, _ plan: (BigUInt) async throws -> SigningPlan) async throws {
        let max = try await Self.spendable(plan) - LimitNativeShortfall.reserveBeforePlan(chain)
        do {
            let built = try await plan(max)
            #expect(built.review.outgoing?.amount == max, "\(chain.id)")
        } catch let short as LimitNativeShortfall {
            // A linha de confianca do comprado ainda falta: uma descida, e passa.
            let fitted = try #require(short.fitted, "\(chain.id)")
            #expect(fitted < max)
            let built = try await plan(fitted)
            #expect(built.review.outgoing?.amount == fitted, "\(chain.id)")
        }
    }

    @Test("XRP Ledger: o Max deixa a reserva da oferta e a taxa; com a linha de confianca a abrir, uma descida; e passa")
    func xrpMaxFits() async throws {
        let engine = try X.engine(try XRPLTestNetwork.fake())
        try await Self.maxFits(chain: .xrpl) { try await engine.planLimitOrder(Self.xrpRequest($0)) }
    }

    // MARK: Stellar

    @Test("Stellar: o Max deixa a reserva da oferta e a taxa; com a linha de confianca a abrir, uma descida; e passa")
    func stellarMaxFits() async throws {
        let engine = StellarTradeEngine(reader: S.reader(try S.network()), prices: StellarTradeTests.noPrices)
        try await Self.maxFits(chain: .stellar) { amount in
            try await engine.planLimitOrder(LimitOrderRequest(
                walletID: UUID(), chain: .stellar, account: TestAccounts.stellar, sell: S.xlm, buy: S.usdc, amountIn: amount,
                minimumOut: amount / 5, validFor: nil
            ))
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
