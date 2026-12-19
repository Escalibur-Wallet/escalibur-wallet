import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Trocar e ordem limite na DEX nativa da Stellar, entre o XLM e os ativos da lista
/// curada.
///
/// Troca: `PathPaymentStrictSend` para a propria conta. O que protege o dono e o
/// `destMin`, que o `StellarPlanner` grava na transacao a partir da cotacao e da
/// tolerancia, e que a rede garante seja qual for a rota. Por isso a cotacao nao vem de
/// uma Horizon so (auditoria 2, A1):
/// - as duas Horizons cotam, e o minimo ancora na maior: uma que cota baixo nao rebaixa o
///   minimo; uma que infla so faz a troca falhar, sem perda;
/// - a rota so passa por XLM e ativos da lista curada, nunca por um livro qualquer;
/// - com preco de referencia do mercado, a cotacao mais de 5% pior so troca com o aceite do dono, conferido no plano
///   contra a rota lida de novo (decisao do dono em 09/12/2026, o criterio da EVM; antes recusava), e acima de 2% a
///   revisao avisa.
/// Se a conta ainda nao aceita o ativo comprado, o `ChangeTrust` vai na mesma transacao.
///
/// Ordem limite: `ManageSellOffer`, com o preco calculado localmente do minimo digitado.
struct StellarTradeEngine: TradeEngine {
    let reader: StellarReader
    let prices: any TradePriceOracle
    /// O relogio do maxTime da fria. Os testes usam a hora das respostas gravadas.
    let now: @Sendable () -> Date

    init(reader: StellarReader = StellarReader(), prices: any TradePriceOracle = MarketPriceOracle.shared,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.reader = reader
        self.prices = prices
        self.now = now
    }

    /// Por onde uma rota pode passar: XLM e os ativos da lista curada.
    static var allowedPath: [StellarAsset] { [.native] + StellarEngineSupport.allowedAssets }

    /// A maior das cotacoes das duas Horizons; nil se nenhuma achou rota.
    static func higher(_ quotes: [StellarPathQuote?]) -> StellarPathQuote? {
        quotes.compactMap { $0 }.max { $0.receiveAmount < $1.receiveAmount }
    }

    var supportsLimitOrders: Bool { true }

    var limitCustodyNote: String {
        kitText("O valor fica na sua conta, reservado pela oferta, até executar ou você cancelar pelas ordens abertas. A Stellar não tem prazo para ofertas: ela fica aberta até executar ou ser cancelada, e prende uma reserva de XLM enquanto isso.")
    }

    static let provider = kitText("DEX da Stellar")

    // MARK: Cotacao

    /// A maior das rotas strict send das duas Horizons, e o minimo que a transacao vai
    /// garantir a partir dela.
    ///
    /// O impacto no preco compara com uma cotacao de um milesimo do valor no mesmo par.
    func quote(_ request: TradeRequest) async throws -> TradeQuote {
        let (sell, buy) = try pair(request.chain, request.sell, request.buy)
        try TradeMath.requireSlippage(request.slippageBasisPoints)
        guard !request.amountIn.isZero else { throw SendEngineError.message(kitText("Digite um valor maior que zero.")) }
        let referenceIn = request.amountIn / BigUInt(1_000)
        do {
            async let both = reader.quoteStrictSendOnBoth(send: sell, amount: request.amountIn, receive: buy, allowedPath: Self.allowedPath)
            async let small = referenceQuote(send: sell, amount: referenceIn, receive: buy)
            async let market = MarketReference.reference(amountIn: request.amountIn, sell: request.sell, buy: request.buy, oracle: prices)
            guard let route = Self.higher(try await both) else { throw SendEngineError.message(Self.noRoute(request)) }
            let marketReference = await market
            let minimum = TradeMath.minimumOut(route.receiveAmount, slippageBasisPoints: request.slippageBasisPoints)
            guard !minimum.isZero else { throw StellarPlanError.minimumReceiveZero }
            let reference = await small
            let impact = reference.flatMap {
                TradeMath.impactPercent(amountIn: request.amountIn, out: route.receiveAmount, referenceIn: $0.sendAmount, referenceOut: $0.receiveAmount)
            }
            var quote = TradeQuote(
                sell: request.sell, buy: request.buy, amountIn: request.amountIn,
                expectedOut: route.receiveAmount, minimumOut: minimum, priceImpactPercent: impact,
                // Uma operacao pelo piso da rede: a taxa da Stellar fica em fracoes de centavo.
                networkFees: [.init(asset: .native(request.chain), amount: StellarLimits.minFeePerOperation)],
                providerFeeNote: kitText("Sem taxa de provedor: a troca acontece direto na DEX da Stellar."),
                legs: [.init(provider: Self.provider, fraction: 1, amountIn: request.amountIn, expectedOut: route.receiveAmount)],
                alternatives: [], providersCompared: 1, needsApproval: false,
                expiresAt: Date().addingTimeInterval(TradeMath.quoteLifetime),
                // Sem preco de referencia: a caixa de aceite do dono (checagem final de 16/11/2026, M3).
                unanchored: marketReference.oracleOut == nil
            )
            // O desvio contra a referencia (decisao do dono em 09/12/2026, o criterio da EVM): acima de 5% a tela avisa e pede o
            // aceite, acima de 15% em vermelho com a perda. Antes, acima de 5% a cotacao era recusada aqui.
            quote.marketDeviationBps = marketReference.deviationBps(expected: route.receiveAmount)
            return quote
        } catch {
            throw StellarEngineSupport.translate(error)
        }
    }

    /// O maior desvio contra a referencia entre os esperados (a rota lida de novo, a cotacao da tela), com o esperado dele.
    /// `nil` sem referencia.
    static func worstGap(_ reference: TradeMarketReference, expected: [BigUInt]) -> (deviation: Int, expected: BigUInt)? {
        expected.compactMap { out in reference.deviationBps(expected: out).map { (deviation: $0, expected: out) } }
            .max { $0.deviation < $1.deviation }
    }

    /// A cotacao de referencia do impacto. Sem ela, o impacto fica desconhecido; a troca
    /// nao depende dela.
    ///
    /// Esta pode passar por qualquer ativo: so serve de regua do impacto, e uma regua mais
    /// favoravel so faz o impacto parecer maior (mais cautela), nunca muda o minimo.
    private func referenceQuote(send: StellarAsset, amount: BigUInt, receive: StellarAsset) async -> StellarPathQuote? {
        guard !amount.isZero else { return nil }
        return try? await reader.quoteStrictSend(send: send, amount: amount, receive: receive)
    }

    // MARK: Plano

    /// O plano da cotacao que o dono viu: `destMin` igual ao minimo da cotacao, conferido
    /// na transacao montada. A rota e lida de novo agora; se ela ja nao entrega o minimo,
    /// recusa antes de assinar, em vez de deixar a rede recusar e cobrar a taxa.
    func plan(_ request: TradeRequest, quote: TradeQuote) async throws -> SigningPlan {
        let (sell, buy) = try pair(request.chain, request.sell, request.buy)
        try TradeMath.requireSlippage(request.slippageBasisPoints)
        try TradeMath.requireCurrent(quote, for: request)
        // Sem preco de referencia, a troca so vira plano com o aceite do dono, como na EVM (checagem final de
        // 16/11/2026, M3): as duas fontes daqui saem do mesmo tipo de servidor, que uma autoridade coagida forja juntas.
        guard !quote.unanchored || request.acceptsUnanchored else {
            throw SendEngineError.message(kitText("Não há preço de referência do mercado para comparar. Marque que entende o risco para trocar."))
        }
        // A cotacao abaixo do preco de mercado (acima de 5%) ou com impacto a partir de 15% so vira plano com o aceite do dono que
        // a cobre (decisoes do dono de 08/12 e 09/12/2026, como na EVM).
        try TradeMath.requireAccepted(quote, for: request)
        let source = try StellarEngineSupport.source(request.account)
        do {
            async let owner = reader.ownerAccount(source.account)
            async let networkState = reader.networkState()
            async let fresh = reader.quoteStrictSendOnBoth(send: sell, amount: request.amountIn, receive: buy, allowedPath: Self.allowedPath)
            async let market = MarketReference.reference(amountIn: request.amountIn, sell: request.sell, buy: request.buy, oracle: prices)
            let network = try await networkState
            guard let account = try await owner else { throw SendEngineError.message(StellarEngineSupport.accountMissing) }
            guard let route = Self.higher(try await fresh), route.receiveAmount >= quote.minimumOut else {
                throw SendEngineError.message(TradeMath.priceMoved)
            }
            // O desvio medido de novo, contra a referencia de agora: o da rota lida agora e o da cotacao da tela (de onde sai o
            // `destMin`), o pior dos dois. Tem de caber no aceite do dono (a mesma faixa, no maximo 1 ponto pior); sem aceite,
            // o desvio que passou a pedir aviso nao vira plano.
            let reference = await market
            let gap = Self.worstGap(reference, expected: [route.receiveAmount, quote.expectedOut])
            try TradeMath.requireBelowMarket(gap?.deviation, request: request, reread: true)
            // Na Escalibur Cold, a transacao vale 10 minutos, de um relogio conferido contra o ultimo ledger.
            let context = try await planContext(walletID: request.walletID, source: source, account: account, network: network,
                                                cold: request.signsOnColdDevice)
            // O planejador confere a rota contra a lista e a cotacao contra a referencia, com o aceite do dono.
            let plan = try StellarPlanner.planSwap(
                send: sell, amount: request.amountIn, receive: buy, quotedReceive: quote.expectedOut,
                slippageBasisPoints: UInt32(request.slippageBasisPoints), path: route.path, reference: reference,
                acceptedBelowMarketBps: request.acceptedBelowMarketBps, context: context
            )
            guard let swap = Self.swap(in: plan), swap.sendAsset == sell, swap.sendAmount == request.amountIn,
                  swap.destAsset == buy, swap.destination == StellarMuxedAccount(account: source.account),
                  swap.destMin == quote.minimumOut
            else { throw SendEngineError.message(TradeMath.priceMoved) }
            // A revisao repete o aviso de abaixo do preco de mercado, com o desvio medido aqui e, acima de 15%, a perda.
            // O impacto a partir de 15% (09/12/2026): o aviso vermelho com a perda, pelo impacto que `requireAccepted` conferiu
            // contra o aceite e pelo esperado com que ele foi medido, o `quotedReceive` da transacao. Abaixo de 15%, nada muda.
            let warned = plan.addingWarnings(TradeImpactGap.severeReviewWarnings(percent: quote.priceImpactPercent, expectedOut: quote.expectedOut)
                + TradeMarketGap.reviewWarnings(deviationBps: gap?.deviation, expectedOut: gap?.expected ?? quote.expectedOut))
            return quote.unanchored ? warned.addingWarnings([.uncomparedPrice]) : warned
        } catch {
            throw StellarEngineSupport.translate(error)
        }
    }

    /// Oferta de venda no livro: entrega `amountIn`, recebe no minimo `minimumOut`. A
    /// Stellar nao expira ofertas, entao `validFor` nao tem onde ir; a revisao diz isso. Assinada na Escalibur Cold, a
    /// transacao vale 10 minutos (`SigningWindow.coldDevice`), contados de um relogio conferido antes contra o ultimo ledger.
    func planLimitOrder(_ request: LimitOrderRequest) async throws -> SigningPlan {
        let (sell, buy) = try pair(request.chain, request.sell, request.buy)
        let source = try StellarEngineSupport.source(request.account)
        do {
            async let owner = reader.ownerAccount(source.account)
            async let networkState = reader.networkState()
            let network = try await networkState
            guard let state = try await owner else { throw SendEngineError.message(StellarEngineSupport.accountMissing) }
            let account = try Self.ahead(state, batch: request.batch, sell: sell, buy: buy, buyID: request.buy.id)
            let context = try await planContext(walletID: request.walletID, source: source, account: account, network: network,
                                                cold: request.signsOnColdDevice)
            return try StellarPlanner.planLimitOrder(
                sell: sell, amount: request.amountIn, buy: buy, minimumReceive: request.minimumOut, context: context
            )
        } catch {
            let shown = StellarEngineSupport.translate(error)
            // Vendendo XLM sem saldo para a venda, a taxa e a reserva: os numeros do planejador vao junto, para o "Max" descer.
            if let short = LimitNativeShortfall.from(error, sellsNative: sell.isNative, amountIn: request.amountIn,
                                                     message: (shown as? LocalizedError)?.errorDescription ?? "") { throw short }
            throw shown
        }
    }

    // MARK: Ordens abertas

    /// As ofertas abertas da conta nas duas Horizons, juntas. Na Stellar a oferta nao vence.
    func openOrders(account: DerivedAccount) async throws -> [OpenOrder] {
        let source = try StellarEngineSupport.source(account)
        do {
            return try await reader.offersOnBoth(source.account).compactMap { entry in
                Self.openOrder(entry.offer, sources: entry.sources)
            }
        } catch {
            throw StellarEngineSupport.translate(error)
        }
    }

    static func openOrder(_ offer: StellarOpenOffer, sources: Int) -> OpenOrder? {
        guard offer.priceNumerator > 0, offer.priceDenominator > 0 else { return nil }
        // O minimo pelo que falta: quantidade x n/d, para baixo, como a rede executa.
        let minimum = offer.amount * BigUInt(UInt64(offer.priceNumerator)) / BigUInt(UInt64(offer.priceDenominator))
        return OpenOrder(
            id: String(offer.id), chain: .stellar, sellAssetID: assetID(offer.selling), buyAssetID: assetID(offer.buying),
            remainingSell: offer.amount, minimumBuy: minimum, expiresAt: nil, sources: sources, cancellations: [.onchain]
        )
    }

    /// O `Asset.id` de um ativo da Stellar (a Stellar sempre conta 7 casas).
    static func assetID(_ asset: StellarAsset) -> String {
        guard let issuer = asset.issuer else { return Asset.native(.stellar).id }
        return "\(Chain.stellar.id):\(asset.code):\(issuer.address)"
    }

    /// `ManageSellOffer` com quantidade zero, com os ativos da oferta como as Horizons a
    /// mostram agora, nunca como a tela mandou.
    func planCancel(
        _ order: OpenOrder, walletID: UUID, account: DerivedAccount, via: OpenOrder.Cancellation, nonceQueue: PendingNonceQueue?
    ) async throws -> SigningPlan {
        try await planCancel(order, walletID: walletID, account: account, via: via, nonceQueue: nonceQueue, signsOnColdDevice: false)
    }

    /// Assinado na Escalibur Cold, o cancelamento vale 10 minutos, como a ordem.
    func planCancel(
        _ order: OpenOrder, walletID: UUID, account: DerivedAccount, via: OpenOrder.Cancellation, nonceQueue: PendingNonceQueue?,
        signsOnColdDevice: Bool
    ) async throws -> SigningPlan {
        guard via == .onchain, order.chain == .stellar, let offerID = Int64(order.id) else {
            throw SendEngineError.message(kitText("Esta oferta não é da Stellar."))
        }
        let source = try StellarEngineSupport.source(account)
        do {
            async let offers = reader.offersOnBoth(source.account)
            async let owner = reader.ownerAccount(source.account)
            async let networkState = reader.networkState()
            guard let offer = try await offers.first(where: { $0.offer.id == offerID })?.offer else {
                throw SendEngineError.message(kitText("Esta oferta não está mais aberta: já executou ou foi cancelada."))
            }
            guard let state = try await owner else { throw SendEngineError.message(StellarEngineSupport.accountMissing) }
            let context = try await planContext(walletID: walletID, source: source, account: state, network: try await networkState,
                                                cold: signsOnColdDevice)
            return try StellarPlanner.planCancelOrder(offerID: offerID, selling: offer.selling, buying: offer.buying, context: context)
        } catch {
            throw StellarEngineSupport.translate(error)
        }
    }

    /// Uma ordem da lista "Para assinar" da fria, assinada com as anteriores antes de qualquer uma ir a rede: a sequencia
    /// segue as transacoes delas, as subentradas contam as ofertas e linhas delas, o saldo do vendido desconta o que elas
    /// vendem, e a linha que uma delas ja abre conta como aberta (vazia), para esta nao abrir de novo.
    static func ahead(_ state: StellarAccountState, batch: LimitOrderRequest.LimitOrderBatch?, sell: StellarAsset, buy: StellarAsset,
                      buyID: String) throws -> StellarAccountState {
        guard let batch else { return state }
        guard let ahead = Int64(exactly: batch.plannedAhead), state.sequence <= Int64.max - ahead else { throw StellarPlanError.sequenceOverflow }
        let others = batch.othersSelling
        var lines = state.trustlines.map { line -> StellarTrustline in
            guard line.asset == sell, !others.isZero else { return line }
            return StellarTrustline(asset: line.asset, balance: line.balance.subtractingReportingUnderflow(others) ?? BigUInt(),
                                    limit: line.limit, buyingLiabilities: line.buyingLiabilities,
                                    sellingLiabilities: line.sellingLiabilities, isAuthorized: line.isAuthorized)
        }
        if !buy.isNative, state.trustline(for: buy) == nil, batch.trustlinesAhead.contains(buyID) {
            lines.append(StellarTrustline(asset: buy, balance: 0, limit: BigUInt(UInt64(StellarLimits.trustlineLimit))))
        }
        let balance = sell.isNative ? state.balance.subtractingReportingUnderflow(others) ?? BigUInt() : state.balance
        return StellarAccountState(
            account: state.account, sequence: state.sequence + ahead, balance: balance, subentryCount: state.subentryCount + batch.objectsAhead,
            sellingLiabilities: state.sellingLiabilities, numSponsoring: state.numSponsoring, numSponsored: state.numSponsored, trustlines: lines
        )
    }

    /// O contexto do plano. Na Escalibur Cold, o maxTime de 10 minutos sai do relogio do aparelho, conferido antes contra o
    /// fechamento do ultimo ledger (`StellarPlanner.checkClock`), como no envio pela fria.
    private func planContext(walletID: UUID, source: StellarSource, account: StellarAccountState, network: StellarNetworkState,
                             cold: Bool) async throws -> StellarPlanContext {
        let now = cold ? self.now() : Date()
        if cold { try StellarPlanner.checkClock(networkTime: try await reader.ledgerCloseTime(), now: now) }
        return StellarPlanContext(
            walletID: walletID, source: source, account: account, network: network, allowedAssets: StellarEngineSupport.allowedAssets,
            now: now, window: cold ? .coldDevice : .immediate
        )
    }

    // MARK: Transmissao

    /// Auditoria de 17/12/2026, M2: a folga alem do `maxTime` antes de "nao achada" valer como "nao entra mais": uma Horizon
    /// atrasada na ingestao ainda pode nao mostrar uma transacao do ledger que a outra ja fechou.
    static let absentAfterMaxTime: UInt64 = 120

    /// M2: a ordem nova de uma edicao (a tentativa da etapa 2, `LimitAttemptTransaction`: o hash da transacao e o `maxTime`
    /// dela) entrou na rede? Pelas duas Horizons de sempre (`StellarReader.status`): no ledger com sucesso, `.exists`; no ledger
    /// com falha (nenhuma oferta), `.absent`; nao achada pelas duas com o ultimo ledger fechado (lido ANTES) passado do
    /// `maxTime` mais a folga (`absentAfterMaxTime`), `.absent` (a rede nao aceita mais a transacao). O resto: `.unknown`.
    func orderPresence(ids: [String], account: DerivedAccount, oneInchRecords: [OneInchOrderRecord]) async -> OrderPresence {
        guard let attempts = LimitAttemptTransaction.all(ids, chainID: Chain.stellar.id) else { return .unknown }
        // A hora da rede antes das consultas: a transacao que nao estava nas duas depois dela nao entra mais.
        let closed = try? await reader.ledgerCloseTime()
        var readings: [OrderPresence] = []
        for attempt in attempts {
            switch try? await reader.status(hash: attempt.hash) {
            case .confirmed?: return .exists
            case .failed?: readings.append(.absent)
            case .notFound?:
                let (limit, overflow) = attempt.bound.addingReportingOverflow(Self.absentAfterMaxTime)
                let past = !overflow && (closed.map { UInt64(max(0, $0.timeIntervalSince1970)) > limit } ?? false)
                readings.append(past ? .absent : .unknown)
            default: readings.append(.unknown)
            }
        }
        return LimitAttemptTransaction.combine(readings)
    }

    /// Antes de transmitir o que a Escalibur Cold assinou: o maxTime gravado na transacao contra o fechamento do ultimo
    /// ledger, a mesma conta do envio (`StellarSendEngine.expiry`).
    func expiry(of signed: [SignedTransaction], plan: SigningPlan) async -> SignedExpiry {
        guard plan.chain == .stellar, signed.count == 1, plan.transactions.count == 1, let transaction = signed.first,
              let planned = plan.transactions.first as? StellarTransaction,
              transaction.id.lowercased() == Hex.encode(planned.hash).lowercased(),
              let maxTime = planned.tx.timeBounds?.maxTime, maxTime != 0,
              let closed = try? await reader.ledgerCloseTime()
        else { return .unknown }
        return UInt64(max(0, closed.timeIntervalSince1970)) >= maxTime ? .expired : .valid
    }

    ///
    /// Auditoria de 19/12/2026, M1: na troca imediata, a falha antes do primeiro byte (o plano que nao confere, os bytes do
    /// primeiro envelope que nao conferem) vem como `TradeRefusedForSure`: nada saiu. O que a rede responde, ou deixa sem
    /// resposta, segue incerto. O app tira o registro da troca sem resposta so na primeira tentativa.
    func submit(_ signed: [SignedTransaction], plan: SigningPlan) async throws -> [String] {
        let swap = plan.review.kind == .swap
        guard plan.chain == .stellar, !signed.isEmpty, signed.count == plan.transactions.count else {
            if swap { throw TradeRefusedForSure(reason: NetworkFailureText.inconsistent) }
            throw SendEngineError.message(NetworkFailureText.inconsistent)
        }
        if swap {
            do {
                _ = try StellarEngineSupport.localHash(signed[0])
            } catch {
                throw TradeRefusedForSure(reason: (error as? LocalizedError)?.errorDescription ?? NetworkFailureText.inconsistent)
            }
        }
        var ids: [String] = []
        for transaction in signed {
            ids.append(try await StellarEngineSupport.broadcast(transaction, reader: reader))
        }
        return ids
    }

    // MARK: Apoio

    struct Swap: Equatable {
        let sendAsset: StellarAsset
        let sendAmount: BigUInt
        let destination: StellarMuxedAccount
        let destAsset: StellarAsset
        let destMin: BigUInt
    }

    /// O path payment decodificado da transacao do plano.
    static func swap(in plan: SigningPlan) -> Swap? {
        guard plan.transactions.count == 1, let transaction = plan.transactions.first as? StellarTransaction else { return nil }
        let payments: [Swap] = transaction.tx.operations.compactMap { operation in
            guard case .pathPaymentStrictSend(let sendAsset, let sendAmount, let destination, let destAsset, let destMin, _) = operation.body,
                  sendAmount > 0, destMin > 0
            else { return nil }
            return Swap(
                sendAsset: sendAsset, sendAmount: BigUInt(UInt64(sendAmount)), destination: destination,
                destAsset: destAsset, destMin: BigUInt(UInt64(destMin))
            )
        }
        return payments.count == 1 ? payments[0] : nil
    }

    private func pair(_ chain: Chain, _ sellAsset: Asset, _ buyAsset: Asset) throws -> (StellarAsset, StellarAsset) {
        guard chain == .stellar else { throw SendEngineError.message(NetworkFailureText.wrongAccount) }
        let sell = try StellarEngineSupport.stellar(sellAsset)
        let buy = try StellarEngineSupport.stellar(buyAsset)
        guard sell != buy else { throw SendEngineError.message(StellarPlanError.sameAsset.reason) }
        return (sell, buy)
    }

    static func noRoute(_ request: TradeRequest) -> String {
        kitText("Nenhuma rota troca \(request.sell.symbol) por \(request.buy.symbol) na Stellar agora. Tente um valor menor.")
    }
}
