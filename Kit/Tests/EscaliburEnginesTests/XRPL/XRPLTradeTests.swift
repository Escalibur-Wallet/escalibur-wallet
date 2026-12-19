@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburEngines

/// A troca e a ordem limite na DEX do XRP Ledger, com o livro gravado.
///
/// A lista curada da carteira ainda nao tem token do XRP Ledger; aqui o RLUSD entra como
/// lista curada de teste (emissor conferido por gateway_balances, ver o LEIA-ME).
@Suite("Troca no XRP Ledger com respostas gravadas")
struct XRPLTradeTests {
    typealias N = XRPLTestNetwork

    static let rlusd = Asset(
        chainID: "xrpl", kind: .issued(code: "524C555344000000000000000000000000000000", issuer: "rMxCKbEDwqr76QuheSUMdEGf4B9xJ8m5De"),
        symbol: "RLUSD", name: "Ripple USD", decimals: 6, coingeckoID: nil, isStablecoin: true
    )
    static let xrp = Asset.native(.xrpl)

    static func engine(_ fake: FakeRPC) throws -> XRPLTradeEngine {
        try #require(XRPLTradeEngine(reader: N.reader(fake), tokens: [rlusd]))
    }

    /// `acceptsUnanchored`: sem preco de referencia a troca pede o aceite do dono (checagem final de 16/11/2026, M3);
    /// os testes sem oraculo marcam o aceite, como o dono faria, e o teste da caixa desmarca.
    static func request(sell: Asset = xrp, buy: Asset = rlusd, amount: BigUInt = 10_000_000, bps: Int = 50,
                        acceptsUnanchored: Bool = true) -> TradeRequest {
        TradeRequest(walletID: UUID(), chain: .xrpl, account: TestAccounts.xrpl, sell: sell, buy: buy, amountIn: amount, slippageBasisPoints: bps,
                     acceptsUnanchored: acceptsUnanchored)
    }

    @Test("Checagem final M3: sem preco de referencia a cotacao vem sem comparacao, o plano pede o aceite e a revisao avisa")
    func unanchoredWithoutReference() async throws {
        let engine = try Self.engine(try N.fake())
        let quote = try await engine.quote(Self.request())
        #expect(quote.unanchored)
        await #expect(throws: SendEngineError.message("Não há preço de referência do mercado para comparar. Marque que entende o risco para trocar.")) {
            _ = try await engine.plan(Self.request(acceptsUnanchored: false), quote: quote)
        }
        #expect(try await engine.plan(Self.request(), quote: quote).review.warnings.contains(.uncomparedPrice))
    }

    static func offer(_ plan: SigningPlan) throws -> (XRPLTransaction, XRPLOfferCreate) {
        let transaction = try #require(plan.transactions.last as? XRPLTransaction)
        guard case .offerCreate(let offer) = transaction.body else { throw EngineFixture.Missing(name: "OfferCreate") }
        return (transaction, offer)
    }

    @Test("Sem token curado nao ha troca, e o registro segue a lista da carteira")
    func registry() {
        #expect(XRPLTradeEngine(reader: N.reader(FakeRPC()), tokens: []) == nil)
        #expect((EngineRegistry.xrplTrade(.xrpl) == nil) == XRPLEngineSupport.registryAssets.isEmpty)
    }

    @Test("Cotacao pelo livro: ofertas do melhor preco para o pior, minimo pela tolerancia")
    func quote() async throws {
        let quote = try await Self.engine(try N.fake()).quote(Self.request())
        // 10 XRP a uns 0,6445 XRP por RLUSD: pouco mais de 15,5 RLUSD.
        #expect((15_400_000...15_600_000).contains(quote.expectedOut))
        #expect(quote.minimumOut == TradeMath.minimumOut(quote.expectedOut, slippageBasisPoints: 50))
        let impact = try #require(quote.priceImpactPercent)
        #expect(impact >= 0 && impact < 1)
        #expect(!quote.needsApproval && quote.legs.first?.provider == XRPLTradeEngine.provider)
    }

    /// Precos fixos de referencia, sem rede.
    struct FixedPrices: TradePriceOracle {
        let prices: [String: String]
        func usdPrices(_ ids: [String]) async throws -> [String: String] { prices }
    }

    /// O mesmo RLUSD, agora com id de preco, para a referencia existir.
    static let pricedRLUSD = Asset(chainID: "xrpl", kind: rlusd.kind, symbol: "RLUSD", name: "Ripple USD", decimals: 6,
                                   coingeckoID: "ripple-usd", isStablecoin: true)

    static func engine(xrpUSD: String) throws -> XRPLTradeEngine {
        try #require(XRPLTradeEngine(reader: N.reader(try N.fake()), tokens: [pricedRLUSD],
                                     prices: FixedPrices(prices: ["ripple": xrpUSD, "ripple-usd": "1"])))
    }

    @Test("Revisao de 17/10/2026 e decisao de 09/12/2026: livro longe do preco de mercado cota com o aviso e so planeja com o aceite; perto, passa")
    func farFromMarket() async throws {
        let request = Self.request(buy: Self.pricedRLUSD, acceptsUnanchored: false)
        // O livro da uns 1,55 RLUSD por XRP. Com o XRP a US$ 1,55, passa sem aviso.
        let quote = try await Self.engine(xrpUSD: "1.55").quote(request)
        // Com a referencia, sem a marca de sem comparacao e sem o aviso (checagem final de 16/11/2026).
        #expect(!quote.unanchored && quote.belowMarketBps == nil)
        let calm = try await Self.engine(xrpUSD: "1.55").plan(request, quote: quote)
        #expect(!calm.review.warnings.contains(.uncomparedPrice))
        #expect(!calm.review.warnings.contains { if case .belowMarket = $0 { true } else { false } })
        #expect((15_400_000...15_600_000).contains(quote.expectedOut))
        // Com o XRP a US$ 2, o livro paga uns 22% abaixo do mercado: antes recusava; agora cota com o aviso vermelho e a perda.
        let red = try await Self.engine(xrpUSD: "2").quote(request)
        let gap = try #require(red.belowMarketBps)
        #expect(TradeMarketGap.band(gap) == .severe && (red.belowMarketLoss ?? 0) > 0 && red.minimumOut == quote.minimumOut)
        // E o plano confere de novo: o mercado andou depois da cotacao, e sem aceite nao sai.
        await #expect(throws: SendEngineError.message("A diferença para o preço de mercado mudou desde a cotação. Atualize a cotação e confira de novo.")) {
            _ = try await Self.engine(xrpUSD: "2").plan(request, quote: quote)
        }
    }

    @Test("Abaixo do preco de mercado (09/12/2026, como na EVM): sem aceite recusa; com o aceite do desvio visto sai com o minimo de sempre e o aviso na revisao; o desvio que piora mais de 1 ponto, ou muda de faixa, recusa")
    func belowMarketNeedsAcceptance() async throws {
        var request = Self.request(buy: Self.pricedRLUSD, acceptsUnanchored: false)
        // Com o XRP a US$ 1,70: o livro fica uns 9% abaixo, na faixa do aviso.
        let quote = try await Self.engine(xrpUSD: "1.70").quote(request)
        let deviation = try #require(quote.belowMarketBps)
        #expect(TradeMarketGap.band(deviation) == .warn)
        await #expect(throws: SendEngineError.message("Esta cotação está abaixo do preço de mercado. Marque que entende para trocar.")) {
            _ = try await Self.engine(xrpUSD: "1.70").plan(request, quote: quote)
        }
        request.acceptedBelowMarketBps = deviation
        let plan = try await Self.engine(xrpUSD: "1.70").plan(request, quote: quote)
        expectIntent(plan, request, quote)
        #expect(plan.review.warnings.contains(.belowMarket(bps: deviation, loss: nil)))
        // O minimo gravado na oferta e o da cotacao, como sempre.
        #expect(plan.review.incomingMinimum?.amount == quote.minimumOut)
        // Dentro de 1 ponto (o XRP a US$ 1,71), sai; o mercado andou mais (US$ 1,78), recusa.
        _ = try await Self.engine(xrpUSD: "1.71").plan(request, quote: quote)
        await #expect(throws: SendEngineError.message("A diferença para o preço de mercado mudou desde a cotação. Atualize a cotação e confira de novo.")) {
            _ = try await Self.engine(xrpUSD: "1.78").plan(request, quote: quote)
        }
        // A faixa vermelha (o XRP a US$ 2): o aceite da faixa do aviso nao cobre; o da vermelha cobre, com a perda na revisao.
        let red = try await Self.engine(xrpUSD: "2").quote(request)
        await #expect(throws: SendEngineError.message("A diferença para o preço de mercado mudou desde a cotação. Atualize a cotação e confira de novo.")) {
            _ = try await Self.engine(xrpUSD: "2").plan(request, quote: red)
        }
        request.acceptedBelowMarketBps = red.belowMarketBps
        let redPlan = try await Self.engine(xrpUSD: "2").plan(request, quote: red)
        #expect(redPlan.review.warnings.contains { if case .belowMarket(_, let loss?) = $0 { loss > 0 } else { false } })
    }

    @Test("Impacto a partir de 15% (09/12/2026): o plano so sai com o aceite do impacto visto, na faixa vermelha e no maximo 1 ponto melhor")
    func severeImpactNeedsAcceptance() async throws {
        let engine = try Self.engine(try N.fake())
        let base = try await engine.quote(Self.request())
        func with(impact: Double) -> TradeQuote {
            TradeQuote(sell: base.sell, buy: base.buy, amountIn: base.amountIn, expectedOut: base.expectedOut, minimumOut: base.minimumOut,
                       priceImpactPercent: impact, networkFees: base.networkFees, providerFeeNote: base.providerFeeNote, legs: base.legs,
                       alternatives: [], providersCompared: 1, needsApproval: false, expiresAt: base.expiresAt, unanchored: base.unanchored)
        }
        let severe = with(impact: 18)
        await #expect(throws: SendEngineError.message("O impacto no preço desta troca é alto. Marque que entende para trocar.")) {
            _ = try await engine.plan(Self.request(), quote: severe)
        }
        var request = Self.request()
        request.acceptedPriceImpactBps = 1_800
        let plan = try await engine.plan(request, quote: severe)
        expectIntent(plan, request, severe)
        // A revisao repete o aviso vermelho, com a perda medida no esperado da oferta pelo impacto conferido.
        let loss = try #require(TradeImpactGap.loss(expectedOut: severe.expectedOut, impactBps: 1_800))
        #expect(loss == TradeMarketGap.loss(expectedOut: severe.expectedOut, deviationBps: 1_800) && loss == severe.severeImpactLoss)
        #expect(Self.impactWarnings(plan) == [.highPriceImpact(percent: 18, loss: loss)])
        // O aceite mais de 1 ponto melhor que o impacto, ou da faixa de 5% a 15%, nao cobre.
        request.acceptedPriceImpactBps = 1_650
        await #expect(throws: SendEngineError.message("O impacto no preço subiu desde a cotação. Atualize a cotação e confirme de novo.")) {
            _ = try await engine.plan(request, quote: severe)
        }
        request.acceptedPriceImpactBps = 1_000
        await #expect(throws: SendEngineError.message("O impacto no preço subiu desde a cotação. Atualize a cotação e confirme de novo.")) {
            _ = try await engine.plan(request, quote: severe)
        }
        // Abaixo de 15%, nada a aceitar no motor (o degrau de 5% e da tela, como sempre), e a revisao do XRPL segue sem aviso de
        // impacto, como antes.
        #expect(Self.impactWarnings(try await engine.plan(Self.request(), quote: with(impact: 10))).isEmpty)
        #expect(Self.impactWarnings(try await engine.plan(Self.request(), quote: with(impact: 14.99))).isEmpty)
    }

    /// Os avisos de impacto no preco da revisao.
    static func impactWarnings(_ plan: SigningPlan) -> [PlanReview.Warning] {
        plan.review.warnings.filter { if case .highPriceImpact = $0 { true } else { false } }
    }

    @Test("Livro que nao cobre o valor: recusa em vez de cotar pela metade")
    func thinBook() async throws {
        await #expect(throws: SendEngineError.self) {
            _ = try await Self.engine(try N.fake()).quote(Self.request(amount: 1_000_000_000_000))
        }
    }

    @Test("Plano sem linha de confianca: TrustSet e depois a oferta tudo ou nada, em Sequences seguidas")
    func planWithTrustline() async throws {
        let engine = try Self.engine(try N.fake())
        let request = Self.request()
        let quote = try await engine.quote(request)
        let plan = try await engine.plan(request, quote: quote)
        expectIntent(plan, request, quote)
        #expect(plan.review.kind == .swap && plan.review.transactionCount == 2)
        #expect(plan.review.title == "Trocar 10 XRP por RLUSD")
        #expect(plan.review.lines.first?.label == "Transações")

        let trust = try #require(plan.transactions.first as? XRPLTransaction)
        guard case .trustSet(let line) = trust.body else { Issue.record("esperava TrustSet primeiro"); return }
        #expect(line.limit.currency.code == "524C555344000000000000000000000000000000")
        let (transaction, offer) = try Self.offer(plan)
        #expect(trust.sequence == 568_912 && transaction.sequence == 568_913)
        #expect(offer.options == [.sell, .fillOrKill])
        #expect(offer.takerGets == .xrp(drops: 10_000_000))
        let minimum = try XRPLDecimal(XRPLUnits.decimalText(quote.minimumOut, decimals: 6))
        guard case .issued(let pays) = offer.takerPays else { Issue.record("esperava RLUSD"); return }
        #expect(pays.value == minimum && pays.issuerAddress == "rMxCKbEDwqr76QuheSUMdEGf4B9xJ8m5De")
        // c-219: o cartao das duas transacoes diz o que vai assinado aqui: a linha de confianca, e nao a autorizacao da EVM.
        let note = try #require(TradeTransactionsNote.message(plan.chain.family))
        #expect(note.hasPrefix("A linha de confiança do token vai antes e a troca logo depois") && !note.contains("autorização"))
        #expect(TradeTransactionsNote.title(count: plan.review.transactionCount) == "Você vai assinar 2 transações de uma vez")
    }

    @Test("c-219: o texto do cartao das varias transacoes, por familia de rede")
    func transactionsNoteByFamily() {
        #expect(TradeTransactionsNote.message(.evm)?.hasPrefix("A autorização do token vai antes e a troca logo depois") == true)
        #expect(TradeTransactionsNote.message(.xrpl)?.contains("a reserva dela fica presa enquanto a linha existir") == true)
        // A Stellar leva o ChangeTrust na mesma transacao, e a Solana assina uma so: sem texto que nao se sabe.
        for family in [ChainFamily.stellar, .solana, .tron, .utxo] { #expect(TradeTransactionsNote.message(family) == nil) }
    }

    @Test("Vender RLUSD sem ter a linha: recusa com o saldo do token")
    func sellWithoutBalance() async throws {
        let engine = try Self.engine(try N.fake())
        let request = Self.request(sell: Self.rlusd, buy: Self.xrp, amount: 5_000_000)
        let quote = try await engine.quote(request)
        await #expect(throws: SendEngineError.message("Saldo de RLUSD insuficiente para esta ordem.")) {
            _ = try await engine.plan(request, quote: quote)
        }
    }

    @Test("Ordem limite: a oferta fica no livro so com tfSell, com Expiration, e abre a linha antes")
    func limitOrder() async throws {
        let before = Date()
        let plan = try await Self.engine(try N.fake()).planLimitOrder(LimitOrderRequest(
            walletID: UUID(), chain: .xrpl, account: TestAccounts.xrpl, sell: Self.xrp, buy: Self.rlusd,
            amountIn: 5_000_000, minimumOut: 8_000_000, validFor: 86_400
        ))
        #expect(plan.review.kind == .limitOrder && plan.transactions.count == 2)
        let (_, offer) = try Self.offer(plan)
        #expect(offer.options == [.sell])
        let expiration = try #require(offer.expiration)
        let expected = try #require(XRPLPlanner.rippleTime(before.addingTimeInterval(86_400)))
        #expect(expiration >= expected && expiration <= expected + 5)
        // Auditoria de 17/12/2026, item 1: a oferta nao tem id antes de entrar na rede, e a etapa 2 da edicao sai sem pedir um.
        #expect(LimitRenewal.plannedOrderIDs(plan).isEmpty && !LimitRenewal.attemptIDsRequired(plan))
    }

    @Test("Transmissao em ordem: a oferta so sai se a linha de confianca foi aceita")
    func submitInOrder() async throws {
        let engine = try Self.engine(try N.fake())
        let request = Self.request()
        let plan = try await engine.plan(request, quote: try await engine.quote(request))
        let signed = try plan.transactions.map(N.signed)

        let fine = try N.fake(submit: { params in
            let blob = params["tx_blob"] as? String ?? ""
            let id = signed.first { $0.encoded == blob }?.id ?? ""
            return N.submitted("tesSUCCESS", hash: id)
        })
        #expect(try await Self.engine(fine).submit(signed, plan: plan) == signed.map(\.id))

        let failed = try N.fake(submit: { _ in N.submitted("tecNO_LINE_INSUF_RESERVE", hash: signed[0].id) })
        await #expect(throws: SendEngineError.self) { _ = try await Self.engine(failed).submit(signed, plan: plan) }
        #expect(failed.calls.filter { $0.method == "submit" }.count == 1)
    }

    @Test("Ordem limite ate cancelar: a oferta vai sem Expiration")
    func limitOrderWithoutExpiry() async throws {
        let plan = try await Self.engine(try N.fake()).planLimitOrder(LimitOrderRequest(
            walletID: UUID(), chain: .xrpl, account: TestAccounts.xrpl, sell: Self.xrp, buy: Self.rlusd,
            amountIn: 5_000_000, minimumOut: 8_000_000, validFor: nil
        ))
        let (transaction, offer) = try Self.offer(plan)
        #expect(offer.expiration == nil && transaction.unsigned[.expiration] == nil)
        #expect(plan.review.lines.contains { $0.label == "Validade" && $0.value.contains("Não expira") })
        #expect(plan.review.outgoing == PlanReview.Movement(assetID: "xrpl:native", amount: 5_000_000))
        #expect(plan.review.incomingMinimum == PlanReview.Movement(assetID: Self.rlusd.id, amount: 8_000_000))
    }

    /// `account_offers` do dono, montado aqui no formato do rippled: uma oferta de 5 XRP
    /// por 8 RLUSD sem prazo, uma com prazo e uma de token fora da lista.
    static func accountOffers(ledger: UInt32 = N.ledger) -> Data {
        let rlusd = #"{"currency":"524C555344000000000000000000000000000000","issuer":"rMxCKbEDwqr76QuheSUMdEGf4B9xJ8m5De","value":"8"}"#
        let other = #"{"currency":"USD","issuer":"rvYAfWj5gh67oV6fW32ZzP3Aw4Eubs59B","value":"3"}"#
        let json = """
        {"result":{"account":"\(N.owner)","ledger_index":\(ledger),"validated":true,"offers":[
        {"flags":131072,"quality":"0.0000016","seq":568900,"taker_gets":"5000000","taker_pays":\(rlusd)},
        {"flags":131072,"quality":"0.0000016","seq":568901,"taker_gets":"5000000","taker_pays":\(rlusd),"expiration":843920000},
        {"flags":0,"quality":"1","seq":568902,"taker_gets":"1000000","taker_pays":\(other)}
        ],"status":"success"}}
        """
        return Data(json.utf8)
    }

    @Test("Ofertas abertas: dois servidores no mesmo ledger; OfferCancel so da oferta que ainda esta aberta")
    func openOffersAndCancel() async throws {
        let fake = try N.fake()
        fake.on("account_offers") { _, params in
            params["account"] as? String == N.owner ? Self.accountOffers() : nil
        }
        let engine = try Self.engine(fake)
        let orders = try await engine.openOrders(account: TestAccounts.xrpl)
        // A de token fora da lista fica de fora: sem as casas dela, a tela nao mostra o valor.
        #expect(orders.map(\.id) == ["568900", "568901"])
        let open = try #require(orders.first)
        #expect(open.sell == Self.xrp && open.buyAssetID == Self.rlusd.id)
        #expect(open.remainingSell == 5_000_000 && open.minimumBuy == 8_000_000)
        #expect(open.expiresAt == nil && open.sources == 2 && open.cancellations == [.onchain])
        #expect(orders[1].expiresAt == Date(timeIntervalSince1970: 946_684_800 + 843_920_000))
        #expect(fake.calls.filter { $0.method == "account_offers" }.count == 2)

        let plan = try await engine.planCancel(open, walletID: UUID(), account: TestAccounts.xrpl)
        #expect(plan.review.kind == .cancelOrder && plan.review.title == "Cancelar a oferta 568900")
        let transaction = try #require(plan.transactions.first as? XRPLTransaction)
        guard case .offerCancel(let cancel) = transaction.body else { Issue.record("esperava OfferCancel"); return }
        #expect(cancel.offerSequence == 568_900)

        let gone = OpenOrder(id: "568899", chain: .xrpl, sellAssetID: open.sellAssetID, buyAssetID: open.buyAssetID,
                             remainingSell: 1, minimumBuy: 1, expiresAt: nil, sources: 2, cancellations: [.onchain])
        await #expect(throws: SendEngineError.message("Esta oferta não está mais aberta: já executou, venceu ou foi cancelada.")) {
            _ = try await engine.planCancel(gone, walletID: UUID(), account: TestAccounts.xrpl)
        }
    }
}
