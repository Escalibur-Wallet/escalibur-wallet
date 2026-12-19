import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Trocar e ordem limite na DEX nativa do XRP Ledger, entre o XRP e os tokens da lista
/// curada (`TokenRegistry`).
///
/// Troca: um `OfferCreate` com tfSell e tfFillOrKill. O dono entrega exatamente o valor
/// de entrada (TakerGets) e recebe pelo menos o minimo (TakerPays), ou nada acontece:
/// quem garante o minimo e a rede, pelas marcas e valores gravados na oferta, nao a
/// cotacao. A cotacao sai do livro de ofertas lido em dois servidores no mesmo ledger, e
/// e conferida contra o preco de referencia do mercado, como nas outras redes (revisao de 17/10/2026; antes, um livro ralo
/// e longe do preco de mercado passava sem aviso, porque o impacto so comparava com a melhor oferta do proprio livro). Desde
/// 09/12/2026 (decisao do dono, o criterio da EVM), mais de 5% pior ja nao recusa: a tela avisa e pede o aceite, e o plano
/// confere o aceite contra a referencia lida de novo.
///
/// Ordem limite: o mesmo `OfferCreate`, so com tfSell, que fica no livro ate executar,
/// vencer (`Expiration`) ou ser cancelado.
///
/// Se a conta ainda nao aceita o token comprado, o plano leva antes um `TrustSet` do
/// planejador, na Sequence anterior a da oferta. Nada e assinado aqui.
struct XRPLTradeEngine: TradeEngine {
    let reader: XRPLReader
    /// Os tokens do XRP Ledger que a troca aceita.
    let tokens: [Asset]
    /// O preco de referencia (CoinGecko), por outro caminho que nao o livro.
    let prices: any TradePriceOracle

    /// Sem token curado nao ha par para trocar, e a rede fica fora da aba Trocar.
    init?(reader: XRPLReader = .shared, tokens: [Asset] = XRPLEngineSupport.registryAssets,
          prices: any TradePriceOracle = MarketPriceOracle.shared) {
        let usable = tokens.filter { XRPLEngineSupport.curated($0) != nil }
        guard !usable.isEmpty else { return nil }
        self.reader = reader
        self.tokens = usable
        self.prices = prices
    }

    var curated: [XRPLCuratedAsset] { tokens.compactMap(XRPLEngineSupport.curated) }

    var supportsLimitOrders: Bool { true }

    var limitCustodyNote: String {
        kitText("O valor fica na sua conta, reservado pela oferta, até executar, vencer (se tiver prazo) ou você cancelar pelas ordens abertas. Enquanto a oferta estiver no livro, a rede prende a reserva de um objeto em XRP.")
    }

    static let provider = kitText("DEX do XRP Ledger")
    /// A troca e tudo ou nada na hora; o `Expiration` so existe porque a oferta sempre
    /// leva um. O `LastLedgerSequence` (uns 80 segundos) vence antes.
    static let swapExpiration: TimeInterval = 5 * 60
    /// Na Escalibur Cold, a transacao vale 150 ledgers (300 com a linha de confianca antes, uns 20 minutos): a oferta tudo ou
    /// nada leva um Expiration que passa disso, para nunca entrar ja vencida e so pagar a taxa.
    static let coldSwapExpiration: TimeInterval = 30 * 60
    /// Limite da linha de confianca que a troca abre: um trilhao de unidades, na pratica
    /// sem teto para um token de valor unitario.
    static let trustLimit = "1000000000000"

    // MARK: Cotacao

    func quote(_ request: TradeRequest) async throws -> TradeQuote {
        let (sell, buy) = try sides(request.chain, request.sell, request.buy)
        try TradeMath.requireSlippage(request.slippageBasisPoints)
        guard !request.amountIn.isZero else { throw SendEngineError.message(kitText("Digite um valor maior que zero.")) }
        do {
            async let market = MarketReference.reference(amountIn: request.amountIn, sell: request.sell, buy: request.buy, oracle: prices)
            let offers = try await reader.bookOffers(gets: buy.book, pays: sell.book, limit: XRPLReader.maxBookOffers)
            guard let fill = XRPLBookFill.fill(offers, amountIn: request.amountIn, sell: sell, buy: buy) else {
                throw SendEngineError.message(
                    kitText("O livro de ofertas de \(request.sell.symbol) por \(request.buy.symbol) não cobre este valor agora. Tente um valor menor.")
                )
            }
            let marketReference = await market
            let minimum = TradeMath.minimumOut(fill.out, slippageBasisPoints: request.slippageBasisPoints)
            guard !minimum.isZero else { throw SendEngineError.message(kitText("Com esta tolerância o mínimo a receber seria zero.")) }
            var quote = TradeQuote(
                sell: request.sell, buy: request.buy, amountIn: request.amountIn,
                expectedOut: fill.out, minimumOut: minimum,
                priceImpactPercent: TradeMath.impactPercent(
                    amountIn: request.amountIn, out: fill.out, referenceIn: fill.bestPays, referenceOut: fill.bestGets
                ),
                // O piso do protocolo: a taxa do XRP Ledger fica em fracoes de centavo.
                networkFees: [.init(asset: .native(request.chain), amount: XRPLPlanner.minimumFeeDrops)],
                providerFeeNote: kitText("Sem taxa de provedor: a troca acontece no livro de ofertas do XRP Ledger. O emissor do token pode cobrar taxa de transferência."),
                legs: [.init(provider: Self.provider, fraction: 1, amountIn: request.amountIn, expectedOut: fill.out)],
                alternatives: [], providersCompared: 1, needsApproval: false,
                expiresAt: Date().addingTimeInterval(TradeMath.quoteLifetime),
                // Sem preco de referencia: a caixa de aceite do dono (checagem final de 16/11/2026, M3).
                unanchored: marketReference.oracleOut == nil
            )
            // O desvio contra a referencia (decisao do dono em 09/12/2026, o criterio da EVM): acima de 5% a tela avisa e pede o
            // aceite, acima de 15% em vermelho com a perda. Antes, acima de 5% a cotacao era recusada aqui.
            quote.marketDeviationBps = marketReference.deviationBps(expected: fill.out)
            return quote
        } catch {
            throw XRPLEngineSupport.translate(error)
        }
    }

    // MARK: Planos

    /// A oferta tudo ou nada da cotacao que o dono viu: entrega `amountIn`, recebe no
    /// minimo `quote.minimumOut`, conferidos na transacao montada.
    func plan(_ request: TradeRequest, quote: TradeQuote) async throws -> SigningPlan {
        let (sell, buy) = try sides(request.chain, request.sell, request.buy)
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
        try XRPLEngineSupport.owner(request.account)
        // O mercado de agora, de novo: a cotacao pode ter passado e o preco andado ate o dono tocar em revisar. O desvio de
        // agora tem de caber no aceite do dono (a mesma faixa, no maximo 1 ponto pior); sem aceite, acima de 5% recusa, como
        // antes. A oferta e tudo ou nada pelo minimo da cotacao: o livro nao e lido de novo aqui.
        let reference = await MarketReference.reference(amountIn: request.amountIn, sell: request.sell, buy: request.buy, oracle: prices)
        let gap = reference.deviationBps(expected: quote.expectedOut)
        try TradeMath.requireBelowMarket(gap, request: request, reread: true)
        let plan = try await offerPlan(
            walletID: request.walletID, account: request.account, sell: sell, buy: buy, give: request.amountIn, receive: quote.minimumOut,
            expiration: Date().addingTimeInterval(request.signsOnColdDevice ? Self.coldSwapExpiration : Self.swapExpiration),
            timeInForce: .fillOrKill, window: request.signsOnColdDevice ? .coldDevice : .immediate
        )
        // A revisao repete o aviso de abaixo do preco de mercado, com o desvio medido aqui e, acima de 15%, a perda.
        // O impacto a partir de 15% (09/12/2026): o aviso vermelho com a perda, pelo impacto que `requireAccepted` conferiu contra
        // o aceite e pelo esperado da oferta, de onde sai o minimo dela. Abaixo de 15%, nada muda.
        let warned = plan.addingWarnings(TradeImpactGap.severeReviewWarnings(percent: quote.priceImpactPercent, expectedOut: quote.expectedOut)
            + TradeMarketGap.reviewWarnings(deviationBps: gap, expectedOut: quote.expectedOut))
        return quote.unanchored ? warned.addingWarnings([.uncomparedPrice]) : warned
    }

    /// Oferta que fica no livro: entrega `amountIn`, recebe no minimo `minimumOut`
    /// (calculado pelo app a partir do preco digitado), ate `validFor`. Assinada na Escalibur Cold, o LastLedgerSequence e o
    /// da fria (`XRPLPlanner.validityLedgers`).
    func planLimitOrder(_ request: LimitOrderRequest) async throws -> SigningPlan {
        let (sell, buy) = try sides(request.chain, request.sell, request.buy)
        try XRPLEngineSupport.owner(request.account)
        return try await offerPlan(
            walletID: request.walletID, account: request.account, sell: sell, buy: buy, give: request.amountIn, receive: request.minimumOut,
            // Sem prazo pedido, a oferta vai sem Expiration: fica ate executar ou o dono cancelar.
            expiration: request.validFor.map { Date().addingTimeInterval($0) }, timeInForce: .goodTilExpiration,
            window: request.signsOnColdDevice ? .coldDevice : .immediate, batch: request.batch, limitOrder: true
        )
    }

    /// Le a conta, o ledger e as linhas de confianca dos dois lados e monta a oferta,
    /// com o `TrustSet` antes quando a conta ainda nao aceita o token comprado.
    /// `limitOrder`: a ordem limite vendendo XRP sem saldo para a venda, a taxa e a reserva recusa com os numeros do
    /// planejador (`LimitNativeShortfall`), para o "Max" da tela descer.
    private func offerPlan(
        walletID: UUID, account owner: DerivedAccount, sell: XRPLTradeSide, buy: XRPLTradeSide, give: BigUInt, receive: BigUInt,
        expiration: Date?, timeInForce: XRPLTimeInForce, window: SigningWindow, batch: LimitOrderRequest.LimitOrderBatch? = nil,
        limitOrder: Bool = false
    ) async throws -> SigningPlan {
        do {
            async let ledgerState = reader.ledgerState()
            async let accountState = reader.accountState(address: owner.address)
            async let sellLine = line(sell, account: owner.address)
            async let buyLine = line(buy, account: owner.address)
            let ledger = try await ledgerState
            var account = try await accountState
            // Uma ordem da lista "Para assinar" da fria, assinada com as anteriores antes de qualquer uma ir a rede: a
            // Sequence segue as transacoes delas, a reserva conta os objetos delas e o saldo conta o que elas vendem.
            let others = batch?.othersSelling ?? BigUInt()
            if let batch {
                guard let ahead = UInt32(exactly: batch.plannedAhead) else { throw XRPLPlanError.transaction(.invalidSequence) }
                account.sequenceReadings = try account.sequenceReadings.map { sequence in
                    let (next, overflow) = sequence.addingReportingOverflow(ahead)
                    guard !overflow else { throw XRPLPlanError.transaction(.invalidSequence) }
                    return next
                }
                account.ownerCount += batch.objectsAhead
                if sell.isXRP { account.balance = account.balance.subtractingReportingUnderflow(others) ?? BigUInt() }
            }
            if !sell.isXRP {
                // O planejador confere a reserva e o XRP; o saldo do token vendido e daqui.
                guard let line = try await sellLine,
                      let held = XRPLUnits.units(line.balance, decimals: sell.asset.decimals, roundingUp: false), held >= give + others
                else { throw SendEngineError.message(kitText("Saldo de \(sell.asset.symbol) insuficiente para esta ordem.")) }
            }
            let boughtLine = try await buyLine
            let needsTrustline = !buy.isXRP && boughtLine == nil && !(batch?.trustlinesAhead.contains(buy.asset.id) ?? false)
            // Na fria, com a linha antes ou numa lista "Para assinar", sao varios pedidos: as transacoes valem o prazo de dois.
            let requests = needsTrustline || batch != nil ? 2 : 1

            var trust: SigningPlan?
            if needsTrustline, let token = buy.curated {
                let line = try XRPLPlanner.planTrustline(
                    XRPLTrustlineIntent(currency: token.currency, issuer: token.issuer, limit: Self.trustLimit),
                    signer: try .init(path: owner.path, publicKey: owner.publicKey), account: account, ledger: ledger,
                    curated: curated, walletID: walletID, window: window, requests: requests
                )
                account = try XRPLPlanComposer.stateAfter(line, account: account)
                trust = line
            }
            let offer = try XRPLPlanner.planOffer(
                XRPLOfferIntent(
                    give: sell.offerAsset(give), receiveAtLeast: buy.offerAsset(receive), expiration: expiration,
                    sell: true, passive: false, timeInForce: timeInForce
                ),
                signer: try .init(path: owner.path, publicKey: owner.publicKey), account: account, ledger: ledger,
                curated: curated, walletID: walletID, window: window, requests: requests
            )
            try Self.verify(offer, sell: sell, buy: buy, give: give, receive: receive, timeInForce: timeInForce)
            // Tipo, titulo, linhas e movimentos sao do planejador; com a linha de
            // confianca antes, quem junta e o compositor de EscaliburChains.
            guard let trust else { return offer }
            return try XRPLPlanner.combineTrustlineAndOffer(trust: trust, offer: offer)
        } catch {
            let shown = XRPLEngineSupport.translate(error)
            if limitOrder, let short = LimitNativeShortfall.from(error, sellsNative: sell.isXRP, amountIn: give,
                                                                 message: (shown as? LocalizedError)?.errorDescription ?? "") { throw short }
            throw shown
        }
    }

    /// A oferta montada entrega exatamente o pedido, pede exatamente o minimo e so leva
    /// as marcas esperadas.
    static func verify(
        _ plan: SigningPlan, sell: XRPLTradeSide, buy: XRPLTradeSide, give: BigUInt, receive: BigUInt, timeInForce: XRPLTimeInForce
    ) throws {
        let expected: XRPLOfferOptions = timeInForce == .fillOrKill ? [.sell, .fillOrKill] : [.sell]
        guard plan.transactions.count == 1, let transaction = plan.transactions.first as? XRPLTransaction,
              case .offerCreate(let offer) = transaction.body,
              offer.takerGets == (try sell.amount(give)), offer.takerPays == (try buy.amount(receive)), offer.options == expected
        else { throw XRPLPlanError.transaction(.redundant) }
    }

    // MARK: Ordens abertas

    /// As ofertas abertas da conta, lidas em dois servidores no mesmo ledger. So as de XRP
    /// e tokens da lista: o valor de um token sai das casas que a lista da a ele, e sem
    /// elas a tela nao teria como mostrar nem conferir a oferta.
    func openOrders(account: DerivedAccount) async throws -> [OpenOrder] {
        do {
            let owner = try XRPLEngineSupport.owner(account)
            let offers = try await reader.accountOffers(account: owner)
            return offers.compactMap(openOrder)
        } catch {
            throw XRPLEngineSupport.translate(error)
        }
    }

    func openOrder(_ offer: XRPLAccountOffer) -> OpenOrder? {
        guard let sell = listed(offer.takerGets), let buy = listed(offer.takerPays),
              let remaining = XRPLUnits.units(offer.takerGets, decimals: sell.decimals, roundingUp: false),
              let minimum = XRPLUnits.units(offer.takerPays, decimals: buy.decimals, roundingUp: true)
        else { return nil }
        return OpenOrder(
            id: String(offer.sequence), chain: .xrpl, sellAssetID: sell.id, buyAssetID: buy.id,
            remainingSell: remaining, minimumBuy: minimum,
            expiresAt: offer.expiration.map { Date(timeIntervalSince1970: XRPLPlanner.rippleEpoch + TimeInterval($0)) },
            sources: 2, cancellations: [.onchain]
        )
    }

    /// O `Asset` da carteira de um lado da oferta: XRP, ou token da lista pela moeda e emissor.
    func listed(_ amount: XRPLAmount) -> Asset? {
        switch amount {
        case .xrp: return Asset.native(.xrpl)
        case .issued(let issued):
            return tokens.first { XRPLEngineSupport.curated($0).map { $0.currency == issued.currency && $0.issuer == issued.issuerAddress } ?? false }
        }
    }

    /// `OfferCancel` da oferta, depois de conferir nos dois servidores que ela ainda esta
    /// aberta: cancelar a que nao existe so gastaria a taxa.
    func planCancel(
        _ order: OpenOrder, walletID: UUID, account: DerivedAccount, via: OpenOrder.Cancellation, nonceQueue: PendingNonceQueue?
    ) async throws -> SigningPlan {
        try await planCancel(order, walletID: walletID, account: account, via: via, nonceQueue: nonceQueue, signsOnColdDevice: false)
    }

    /// Assinado na Escalibur Cold, o cancelamento leva o LastLedgerSequence da fria.
    func planCancel(
        _ order: OpenOrder, walletID: UUID, account: DerivedAccount, via: OpenOrder.Cancellation, nonceQueue: PendingNonceQueue?,
        signsOnColdDevice: Bool
    ) async throws -> SigningPlan {
        guard via == .onchain, order.chain == .xrpl, let sequence = UInt32(order.id) else {
            throw SendEngineError.message(kitText("Esta oferta não é do XRP Ledger."))
        }
        do {
            let owner = try XRPLEngineSupport.owner(account)
            async let offers = reader.accountOffers(account: owner)
            async let ledgerState = reader.ledgerState()
            async let accountState = reader.accountState(address: owner)
            guard try await offers.contains(where: { $0.sequence == sequence }) else {
                throw SendEngineError.message(kitText("Esta oferta não está mais aberta: já executou, venceu ou foi cancelada."))
            }
            return try XRPLPlanner.planCancelOffer(
                XRPLCancelOfferIntent(offerSequence: sequence), signer: try .init(path: account.path, publicKey: account.publicKey),
                account: try await accountState, ledger: try await ledgerState, walletID: walletID,
                window: signsOnColdDevice ? .coldDevice : .immediate
            )
        } catch {
            throw XRPLEngineSupport.translate(error)
        }
    }

    // MARK: Transmissao

    /// Antes de transmitir o que a Escalibur Cold assinou: o LastLedgerSequence de cada transacao contra o ultimo ledger
    /// validado, a mesma conta do `submit`. Uma so vencida e o plano inteiro vencido: a oferta sem a linha de confianca
    /// antes dela nao entra, e a linha sozinha so prenderia a reserva.
    func expiry(of signed: [SignedTransaction], plan: SigningPlan) async -> SignedExpiry {
        guard plan.chain == .xrpl, !signed.isEmpty, signed.count == plan.transactions.count else { return .unknown }
        let lasts = signed.compactMap { XRPLEngineSupport.lastLedgerSequence($0.raw) }
        guard lasts.count == signed.count, let ledger = try? await reader.ledgerState() else { return .unknown }
        return Self.expiry(lastLedgers: lasts, validated: ledger.validatedLedgerIndex)
    }

    static func expiry(lastLedgers: [UInt32], validated: UInt32) -> SignedExpiry {
        guard !lastLedgers.isEmpty else { return .unknown }
        return lastLedgers.allSatisfy { $0 > validated } ? .valid : .expired
    }

    /// Auditoria de 17/12/2026, M2: a oferta nova de uma edicao (a tentativa da etapa 2, `LimitAttemptTransaction`: o hash do
    /// `OfferCreate` e o `LastLedgerSequence` dele) entrou na rede? Pelo `tx` dos servidores de sempre (`XRPLReader.status`):
    /// validada com tesSUCCESS (a oferta ficou no livro ou ja cruzou): `.exists`. Validada com falha (nenhuma oferta), ou nao
    /// achada com a busca completa ate o `LastLedgerSequence` dita por todos os donos (depois dele ela nao entra mais):
    /// `.absent`. O resto (pendente, nao achada ainda, sem resposta, fontes discordando): `.unknown`, que nunca vira "criar de
    /// novo".
    ///
    /// Auditoria de 18/12/2026, F5: o "nao achada com a busca completa" precisa de todos os donos, e o dono que guarda pouco
    /// historico (`Endpoints.xrplPrunedHistory`, a Ankr com umas duas semanas) responde so `txnNotFound` para sempre: a tentativa
    /// ficava "sem resposta" para sempre. Com o `Sequence` no id (o formato novo), a ausencia tambem se prova sem historico pela
    /// conta (`sequenceProof`). O id de antes, sem o `Sequence`, segue exatamente como era.
    func orderPresence(ids: [String], account: DerivedAccount, oneInchRecords: [OneInchOrderRecord]) async -> OrderPresence {
        guard let attempts = LimitAttemptTransaction.all(ids, chainID: Chain.xrpl.id) else { return .unknown }
        var readings: [OrderPresence] = []
        // A conta, lida uma vez para todas as tentativas com `Sequence` (e so se alguma precisar).
        var accountRead: XRPLAccountState??
        for attempt in attempts {
            guard let last = UInt32(exactly: attempt.bound) else { return .unknown }
            switch try? await reader.status(of: attempt.hash.uppercased(), lastLedgerSequence: last) {
            case .confirmed?: return .exists
            case .failed?: readings.append(.absent)
            default:
                guard let sequence = attempt.sequence else {
                    readings.append(.unknown)
                    continue
                }
                // Auditoria 6 de 18/12/2026, I8: a leitura estrita (`ledger_index` e `validated: true` dos dois donos).
                if accountRead == nil { accountRead = .some(try? await reader.accountState(address: account.address, strictLedger: true)) }
                readings.append(Self.sequenceProof(transactionSequence: sequence, lastLedgerSequence: last, account: accountRead ?? nil))
            }
        }
        return LimitAttemptTransaction.combine(readings)
    }

    /// F5: a transacao de `Sequence` S e `LastLedgerSequence` L nunca entrou e nao entra mais quando, num ledger VALIDADO depois
    /// de L, a conta ainda tem `Sequence` menor ou igual a S: toda transacao aplicada (tambem a que falha com tec) consome o
    /// `Sequence` dela, e depois de L ela nao pode mais ser aplicada. A conta vem do quorum de sempre das leituras de conta
    /// (`XRPLReader.accountState`: dois donos diferentes no mesmo ledger validado, fixado pelas pontas validadas), e os dois
    /// `Sequence` lidos tem de ser iguais. `Sequence` da conta maior que S: alguma transacao usou esse numero (pode ter sido esta),
    /// e nada se conclui daqui. Sem a leitura, com o ledger ainda nao depois de L, ou com os donos discordando: `.unknown`.
    static func sequenceProof(transactionSequence: UInt32, lastLedgerSequence: UInt32, account: XRPLAccountState?) -> OrderPresence {
        guard let account, let ledger = account.ledgerIndex, ledger > lastLedgerSequence, account.sequenceReadings.count >= 2,
              let read = account.sequenceReadings.first, account.sequenceReadings.allSatisfy({ $0 == read })
        else { return .unknown }
        return read <= transactionSequence ? .absent : .unknown
    }

    /// Transmite na ordem do plano. A proxima so sai se a anterior foi aceita pelo
    /// servidor (tesSUCCESS ou na fila): uma linha de confianca que falhou nao deixa a
    /// troca seguir.
    ///
    /// Auditoria de 19/12/2026, M1: na troca imediata, a falha antes do primeiro byte (o plano que nao confere, o ledger que nao
    /// foi lido, os bytes ou o prazo do primeiro passo) vem como `TradeRefusedForSure`: nada saiu. O app tira o registro da troca
    /// sem resposta so na primeira tentativa. O resto segue incerto: o primeiro passo que "entrou e falhou" (`tec`) so e final no
    /// ledger validado, e a recusa de um servidor (`tem`, `tef`) pode vir depois de outro que calou com os bytes na mao (o leitor
    /// passa ao seguinte quando um nao responde). A ordem limite segue como antes.
    func submit(_ signed: [SignedTransaction], plan: SigningPlan) async throws -> [String] {
        let swap = plan.review.kind == .swap
        func notSent(_ error: Error) -> Error {
            guard swap, !(error is CancellationError) else { return error }
            return TradeRefusedForSure(reason: (error as? LocalizedError)?.errorDescription ?? NetworkFailureText.refused)
        }
        guard plan.chain == .xrpl, !signed.isEmpty, signed.count == plan.transactions.count else {
            throw notSent(SendEngineError.message(NetworkFailureText.inconsistent))
        }
        let ledger: XRPLLedgerState
        do {
            ledger = try await reader.ledgerState()
        } catch {
            throw notSent(XRPLEngineSupport.translate(error))
        }
        do {
            _ = try XRPLSendEngine.readyToSubmit(signed[0], validatedLedger: ledger.validatedLedgerIndex)
        } catch {
            throw notSent(error)
        }
        var ids: [String] = []
        for (index, transaction) in signed.enumerated() {
            let result: (id: String, provisional: String?)
            do {
                result = try await XRPLSendEngine.submit(transaction, validatedLedger: ledger.validatedLedgerIndex, reader: reader)
            } catch let error as SendEngineError where index > 0 {
                throw SendEngineError.message(kitText("O primeiro passo foi enviado; o seguinte não saiu. \(error.errorDescription ?? NetworkFailureText.refused)"))
            }
            ids.append(result.id)
            if index < signed.count - 1, let provisional = result.provisional, provisional != "tesSUCCESS", provisional != "terQUEUED" {
                throw SendEngineError.message(kitText("O primeiro passo entrou na rede e falhou, e só a taxa foi cobrada. O resto não foi enviado."))
            }
        }
        return ids
    }

    // MARK: Apoio

    private func line(_ side: XRPLTradeSide, account: String) async throws -> XRPLTrustLine? {
        guard let token = side.curated else { return nil }
        return try await reader.trustLine(account: account, currency: token.currency, issuer: token.issuer)
    }

    private func sides(_ chain: Chain, _ sellAsset: Asset, _ buyAsset: Asset) throws -> (XRPLTradeSide, XRPLTradeSide) {
        guard chain == .xrpl else { throw SendEngineError.message(NetworkFailureText.wrongAccount) }
        let sell = try side(sellAsset)
        let buy = try side(buyAsset)
        guard sell.asset.id != buy.asset.id else { throw SendEngineError.message(XRPLEngineSupport.text(.sameAssetBothSides)) }
        guard !(sell.isXRP && buy.isXRP) else { throw SendEngineError.message(XRPLEngineSupport.text(.xrpBothSides)) }
        return (sell, buy)
    }

    private func side(_ asset: Asset) throws -> XRPLTradeSide {
        if asset == Asset.native(.xrpl) { return XRPLTradeSide(asset: asset, curated: nil) }
        guard tokens.contains(where: { $0.id == asset.id }), let token = XRPLEngineSupport.curated(asset) else {
            throw SendEngineError.message(XRPLEngineSupport.text(.assetNotCurated(currency: asset.symbol, issuer: "")))
        }
        return XRPLTradeSide(asset: asset, curated: token)
    }
}
