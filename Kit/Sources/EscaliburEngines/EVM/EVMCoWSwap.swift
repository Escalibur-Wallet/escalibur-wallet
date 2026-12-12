import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

// A troca imediata pela CoW (docs/blockchain.md 3.3, "Ordem grande pela CoW").
//
// A CoW entra na rodada da troca imediata como mais um provedor, mas executa diferente:
// em vez de uma transacao com calldata, uma ordem assinada (EIP-712) que os solvers
// disputam no leilao seguinte, com a liquidez das DEX e dos formadores de mercado. Para
// ordem grande e a fonte mais funda: em 10/10/2026, vender US$ 20 mi de ETH por USDC na
// Ethereum perdia 0,61% pela CoW, contra 1,35% na KyberSwap e 2,09% na Velora.
//
// - O minimo e o `buyAmount` da cotacao da CoW (ja sem a taxa de rede e sem a da CoW)
//   menos a tolerancia do dono, e vai gravado na ordem: chega ele ou mais. A tela mostra
//   exatamente esse numero, e o plano assina exatamente ele.
// - Execucao parcial ligada, valendo 30 minutos: o que nao couber de uma vez sai em
//   partes, cada uma pelo minimo ou mais; o que sobrar no fim fica na carteira, sem custo.
// - Compara com os agregadores pelo liquido do garantido. O da CoW so desconta a
//   autorizacao e o embrulho do nativo: a taxa de rede da troca ja saiu da cotacao.
// - Ancora: com preco de referencia, a cotacao fica a no maximo 5% dele, para pior ou
//   para melhor. Melhor demais e cotacao inflada: so ganharia a disputa para nunca
//   executar. Sem referencia, so junto de outra cotacao dos agregadores, e no maximo 5%
//   acima da melhor estimativa deles.
// - Uma ordem aberta por token vendido (docs/seguranca.md 4.5): com ordem aberta vendendo
//   o mesmo token, a CoW fica de fora da troca imediata.
//
// Ordem grande, em partes: quando a cotacao cheia da CoW perde mais de 0,3% para a
// referencia, a rodada cota tambem 25% do valor. Se o preco dessa fracao, aplicado ao
// valor inteiro, render um minimo pelo menos 0,2% maior que o da troca de uma vez, a tela
// oferece a troca em partes: a mesma ordem, com esse minimo, valendo 1 hora. A cada
// leilao os solvers preenchem o que cabe nesse preco, e entre um leilao e outro a
// liquidez volta aos pools pelos arbitradores.

/// A cotacao da CoW pelo valor cheio, ja ancorada e com o custo de executar.
struct EVMCoWCandidate: Sendable {
    let quote: CoWQuote
    /// O minimo que a ordem grava: o cotado menos a tolerancia.
    let guaranteed: BigUInt
    /// Autorizacao e embrulho do nativo, em unidades do token comprado.
    let cost: BigUInt
    let needsApproval: Bool
    /// Quanto a cotacao fica abaixo da referencia, em bps. nil sem referencia.
    let deviationBps: Int?
    let parts: TradeQuote.Parts?

    var net: TradeSignedAmount { .difference(guaranteed, cost) }
}

extension EVMTradeEngine {
    static let basisPoints = BigUInt(10_000)
    static let cowAnchorBps = 500
    static let partsTriggerBps = 30
    static let partsSampleShareBps = 2_500
    static let partsMinimumGainBps = 20
    /// Gas do `deposit()` do nativo embrulhado, so para comparar (o plano le o exato).
    static let wrapGasForRanking: UInt64 = 50_000

    /// Os tokens da ordem: o embrulhado quando vende o nativo; a sentinela da CoW quando
    /// compra o nativo.
    static func cowTokens(_ intent: TradeIntent) -> (sell: EVMAddress, buy: EVMAddress)? {
        let sell: EVMAddress
        switch intent.sell {
        case .token(let token): sell = token.contract
        case .native(let chain):
            guard let wrapped = CoWProtocol.wrappedNative(on: chain) else { return nil }
            sell = wrapped.contract
        }
        return (sell, intent.buy.contract ?? CoWProtocol.buyNativeToken)
    }

    /// A CoW pelo valor cheio, ancorada na referencia quando ha. nil se a rede nao tem
    /// CoW, se ja ha ordem aberta vendendo o mesmo token, se a CoW nao cotou ou se a
    /// cotacao fica longe demais da referencia.
    /// A CoW da cotacao sem esperar por ela (`CoWCandidateCache`).
    func cowInBackground(_ context: EVMTradeContext, market: EVMTradeMarket) async -> EVMCoWCandidate? {
        guard CoWProtocol.supports(chain), Self.cowTokens(context.intent) != nil else { return nil }
        let intent = context.intent
        let key = [chain.id, Hex.encode(intent.owner.bytes), String(describing: intent.sell), String(describing: intent.buy),
                   String(describing: intent.amountIn), String(intent.slippageBps)].joined(separator: "|")
        let cache = services.cowCandidates
        let (candidate, refresh) = await cache.lookup(key)
        if refresh, await cache.begin(chain: chain.id) {
            let engine = self
            let chainID = chain.id
            Task.detached(priority: .utility) {
                let fresh = await engine.cowCandidate(context, market: market)
                await cache.store(key, chain: chainID, fresh)
            }
        }
        return candidate
    }

    func cowCandidate(_ context: EVMTradeContext, market: EVMTradeMarket) async -> EVMCoWCandidate? {
        guard CoWProtocol.supports(chain), let tokens = Self.cowTokens(context.intent) else { return nil }
        let intent = context.intent
        let owner = context.account.address
        let cow = services.cow
        let chain = self.chain
        // A cotacao vai com o endereco sorteado da rodada. As ordens abertas do dono sao uma
        // consulta a parte, guardada por 5 minutos: nao sai a cada recotacao.
        async let open = try? services.openOrders.total(owner: owner, sellToken: tokens.sell, chain: chain) {
            try await cow.openSellTotal(owner: owner, sellToken: tokens.sell, chain: chain)
        }
        async let allowance = try? services.chainState.quoteAllowance(chain: chain, token: tokens.sell, owner: owner, spender: CoWProtocol.vaultRelayer)
        guard let quote = try? await cow.quote(sellToken: tokens.sell, buyToken: tokens.buy, sellAmount: intent.amountIn, owner: context.quoteIntent.owner,
                                              chain: chain, appData: .limitOrder),
              let openTotal = await open, openTotal.isZero
        else { return nil }

        let deviation = market.reference.deviationBps(expected: quote.buyAmount)
        if let deviation, abs(deviation) > Self.cowAnchorBps { return nil }

        // Custo: a autorizacao, sempre que ela nao e exatamente o valor (o planejador
        // ajusta para o exato), e o embrulho de quem vende o nativo.
        let current = (await allowance) ?? 0
        let needsApproval = current != intent.amountIn
        var gas: UInt64 = needsApproval ? market.costs.approveGas : 0
        var transactions: UInt64 = needsApproval ? 1 : 0
        if intent.sell.isNative {
            gas += Self.wrapGasForRanking
            transactions += 1
        }
        let wei = BigUInt(gas) * market.costs.gasPriceWei + market.costs.l1FeePerTransactionWei * BigUInt(transactions)
        let guaranteed = intent.minimumOut(forExpected: quote.buyAmount)

        var parts: TradeQuote.Parts?
        if let deviation, deviation > Self.partsTriggerBps {
            // A amostra da troca em partes tambem vai com o endereco sorteado da rodada.
            parts = await partsOption(intent: intent, quoteOwner: context.quoteIntent.owner, tokens: tokens, guaranteed: guaranteed, market: market)
        }
        return EVMCoWCandidate(quote: quote, guaranteed: guaranteed, cost: market.costs.nativeToBuy.apply(wei),
                               needsApproval: needsApproval, deviationBps: deviation, parts: parts)
    }

    /// O preco de 25% do valor, aplicado ao valor inteiro: o minimo da troca em partes,
    /// quando rende pelo menos 0,2% mais que `single`.
    func partsOption(intent: TradeIntent, quoteOwner: EVMAddress, tokens: (sell: EVMAddress, buy: EVMAddress), guaranteed single: BigUInt,
                     market: EVMTradeMarket) async -> TradeQuote.Parts? {
        let share = BigUInt(Self.partsSampleShareBps)
        let sample = intent.amountIn * share / EVMTradeEngine.basisPoints
        guard !sample.isZero,
              let quote = try? await services.cow.quote(sellToken: tokens.sell, buyToken: tokens.buy, sellAmount: sample,
                                                       owner: quoteOwner, chain: chain, appData: .limitOrder)
        else { return nil }
        let expected = quote.buyAmount * intent.amountIn / sample
        guard let deviation = market.reference.deviationBps(expected: expected), abs(deviation) <= Self.cowAnchorBps else { return nil }
        let minimum = intent.minimumOut(forExpected: expected)
        let required = single + single * BigUInt(Self.partsMinimumGainBps) / EVMTradeEngine.basisPoints
        guard minimum >= required else { return nil }
        return TradeQuote.Parts(expectedOut: expected, minimumOut: minimum, sampleShareBps: Self.partsSampleShareBps,
                                validFor: CoWProtocol.partsValidity)
    }

    /// Sem referencia, a CoW so vale junto de outra cotacao, a ate 5% da melhor estimativa
    /// dos agregadores, para cima ou para baixo (como a referencia faz). Sem o piso, com
    /// nenhum agregador ancorado a CoW levava sozinha e assinava um minimo pior do que o
    /// que a outra fonte garantia.
    static func cowAnchored(_ candidate: EVMCoWCandidate, aggregatorExpected: [BigUInt]) -> Bool {
        if candidate.deviationBps != nil { return true }
        guard let best = aggregatorExpected.max() else { return false }
        let band = best * BigUInt(cowAnchorBps) / EVMTradeEngine.basisPoints
        return candidate.quote.buyAmount <= best + band && candidate.quote.buyAmount + band >= best
    }

    // MARK: Plano

    /// A troca em partes pela CoW: a ordem assinada com exatamente o minimo das partes que a
    /// tela mostrou, com execucao parcial. A troca de uma vez nunca vai para o leilao.
    /// `instant`: a ordem imediata da fria (30 minutos, o minimo da cotacao), e nao a troca em partes (1 hora).
    func makeCoWSwapPlan(_ request: TradeRequest, quote: TradeQuote, instant: Bool = false) async throws -> SigningPlan {
        let context = try EVMTradeContext(request, chain: chain)
        guard quote.sell == request.sell, quote.buy == request.buy, quote.amountIn == request.amountIn else {
            throw EVMEngineFailure.quoteMismatch
        }
        guard quote.expiresAt > services.now() else { throw EVMEngineFailure.quoteExpired }
        guard supportsLimitOrders else { throw EVMEngineFailure.limitOrdersUnavailable }
        if instant {
            guard request.signsOnColdDevice, !request.inParts, quote.execution == .order, quote.legs.count == 1,
                  quote.legs[0].provider == Self.coldCoWProvider
            else { throw EVMEngineFailure.quoteMismatch }
        } else {
            guard request.inParts, quote.parts != nil else { throw EVMEngineFailure.quoteMismatch }
        }
        let minimum = instant ? quote.minimumOut : quote.minimumOut(inParts: true)
        // B4 (revisao final de 08/12/2026): a referencia do mercado lida de novo agora. A ordem (em partes, ou a imediata da
        // fria) so e oferecida dentro de `cowAnchorBps` da referencia e nao tem aviso nem aceite de "abaixo do mercado": se a
        // estimativa dela passou a ficar mais de 5% abaixo da referencia de agora, o plano nao sai, e a tela cota de novo. Sem
        // referencia (a cotacao sem comparacao, com o aceite proprio), nada a conferir aqui.
        let expected = instant ? quote.expectedOut : quote.parts?.expectedOut ?? quote.expectedOut
        let market = try await EVMTradeMarket.read(context, services: services)
        if let deviation = market.reference.deviationBps(expected: expected), deviation > Self.cowAnchorBps {
            throw EVMEngineFailure.priceMoved
        }
        let account = context.account
        let sell = context.intent.sell
        let buy = context.intent.buy
        let intent = try CoWLimitOrderIntent(
            owner: account.address, sell: sell, buy: buy, sellAmount: request.amountIn, buyAmount: minimum,
            validFor: instant ? CoWProtocol.instantValidity : CoWProtocol.partsValidity, partiallyFillable: true,
            style: instant ? .instant : .parts
        )
        guard intent.buyAmount == minimum, let sellToken = intent.orderSellToken else { throw EVMEngineFailure.limitPriceNotRepresentable }

        let open = try await services.cow.openSellTotal(owner: account.address, sellToken: sellToken.contract, chain: chain)
        guard open.isZero else { throw EVMEngineFailure.openOrderExists }
        let read = try await services.chainState.readCoW(intent: intent, openOrdersSellTotal: open, localNextNonce: request.nonceQueue?.nextNonce)
        let state = CoWChainState(
            network: read.network.applying(request.nonceQueue), sellToken: read.sellToken, wrapGasEstimate: read.wrapGasEstimate,
            wrapL1DataFee: read.wrapL1DataFee, openOrdersSellTotal: read.openOrdersSellTotal
        )
        let now = Date()
        let plan = try CoWPlanner.planLimitOrder(walletID: request.walletID, account: account, intent: intent, state: state, now: now)
        await services.pendingOrders.store(plan, now: now)
        return plan.signingPlan
    }

    // MARK: Andamento

    public func orderProgress(id: String, account: DerivedAccount) async throws -> OrderProgress {
        do {
            guard supportsLimitOrders else { throw EVMEngineFailure.limitOrdersUnavailable }
            let owner = try EVMEngineSupport.account(account, chain: chain)
            guard id.hasPrefix("0x"), let uid = Hex.decode(id), uid.count == CoWProtocol.uidLength,
                  CoWProtocol.owner(ofUID: uid) == owner.address
            else { throw EVMEngineFailure.invalidOrderReference }
            let status = try await services.cow.order(uid: uid, chain: chain, expected: nil)
            guard status.owner == owner.address else { throw EVMEngineFailure.invalidOrderReference }
            return Self.progress(status, now: Date())
        } catch {
            throw EVMEngineMessages.userFacing(error, .orderProgress, chain: chain)
        }
    }

    static func progress(_ status: CoWOrderStatus, now: Date) -> OrderProgress {
        let state: OrderProgress.State
        switch status.status {
        case .fulfilled: state = .filled
        case .cancelled: state = .cancelled
        case .expired: state = .expired
        case .open, .presignaturePending, .unknown:
            if status.invalidated {
                state = .cancelled
            } else if TimeInterval(status.validTo) <= now.timeIntervalSince1970 {
                state = .expired
            } else {
                state = .open
            }
        }
        return OrderProgress(
            id: Hex.encode(status.uid, prefix: true), state: state, totalSell: status.sellAmount,
            soldSell: min(status.executedSellAmount, status.sellAmount), receivedBuy: status.executedBuyAmount,
            minimumBuy: status.buyAmount, expiresAt: Date(timeIntervalSince1970: TimeInterval(status.validTo))
        )
    }
}

extension TradeQuote {
    /// A troca pelos agregadores com a troca em partes da CoW como opcao, quando ela garante
    /// pelo menos 0,2% mais que esta. A CoW de uma vez nao entra nas alternativas: a troca
    /// imediata nao vai para o leilao.
    func adding(cow: EVMCoWCandidate?) -> TradeQuote {
        guard let cow else { return self }
        var option: Parts?
        if let parts = cow.parts {
            let required = minimumOut + minimumOut * BigUInt(EVMTradeEngine.partsMinimumGainBps) / EVMTradeEngine.basisPoints
            if parts.minimumOut >= required { option = parts }
        }
        var quote = TradeQuote(
            sell: sell, buy: buy, amountIn: amountIn, expectedOut: expectedOut, minimumOut: minimumOut,
            priceImpactPercent: priceImpactPercent, networkFees: networkFees, providerFeeNote: providerFeeNote, legs: legs,
            alternatives: alternatives, providersCompared: providersCompared,
            needsApproval: needsApproval, expiresAt: expiresAt, execution: execution, parts: option, unanchored: unanchored,
            singleSource: singleSource
        )
        quote.transferFee = transferFee
        quote.marketDeviationBps = marketDeviationBps
        quote.isPartial = isPartial
        return quote
    }
}

/// A CoW da cotacao imediata, fora do caminho da tela (decisao do dono, 08/12/2026). O "optimal" da CoW leva 3,8 a 4,4 s
/// na Ethereum, Arbitrum e BNB, contra 0,2 a 0,9 s dos agregadores (medido em 08/12/2026), e na troca imediata da quente
/// ela so oferece a troca em partes. A cotacao usa a CoW da rodada anterior do mesmo pedido, se houver, e pede outra em
/// segundo plano; a opcao "Em partes" aparece na rodada seguinte (15 s). Uma CoW por rede de cada vez, para nao empilhar
/// pedidos enquanto o dono digita. Com a fria e com "Em partes" escolhido, a cotacao espera a CoW, como antes. Nada daqui
/// autoriza assinatura: o plano em partes cota a CoW de novo.
actor CoWCandidateCache {
    static let lifetime: TimeInterval = 45
    static let refreshAfter: TimeInterval = 10
    private var entries: [String: (candidate: EVMCoWCandidate?, at: Date)] = [:]
    private var running = Set<String>()

    /// A CoW guardada para o pedido e se e hora de pedir outra.
    func lookup(_ key: String, now: Date = .now) -> (candidate: EVMCoWCandidate?, refresh: Bool) {
        guard let entry = entries[key], now.timeIntervalSince(entry.at) < Self.lifetime else { return (nil, true) }
        return (entry.candidate, now.timeIntervalSince(entry.at) >= Self.refreshAfter)
    }

    /// Reserva a vaga da rede; `false` se ja ha uma CoW em andamento nela.
    func begin(chain: String) -> Bool { running.insert(chain).inserted }

    func store(_ key: String, chain: String, _ candidate: EVMCoWCandidate?, now: Date = .now) {
        running.remove(chain)
        if entries.count > 32 { entries = entries.filter { now.timeIntervalSince($0.value.at) < Self.lifetime } }
        entries[key] = (candidate, now)
    }
}

/// A divisao entre provedores calculada em segundo plano (`EVMTradeEngine.splitInBackground`), com as mesmas regras do
/// `CoWCandidateCache`: guardada 45 s, pedida de novo depois de 10 s, uma por rede de cada vez.
actor SplitCache {
    struct Entry: Sendable {
        let legs: [EVMTradeLeg]
        let requiredGain: BigUInt
    }

    private var entries: [String: (entry: Entry?, at: Date)] = [:]
    private var running = Set<String>()

    func lookup(_ key: String, now: Date = .now) -> (entry: Entry?, refresh: Bool) {
        guard let stored = entries[key], now.timeIntervalSince(stored.at) < CoWCandidateCache.lifetime else { return (nil, true) }
        return (stored.entry, now.timeIntervalSince(stored.at) >= CoWCandidateCache.refreshAfter)
    }

    func begin(chain: String) -> Bool { running.insert(chain).inserted }

    func store(_ key: String, chain: String, _ entry: Entry?, now: Date = .now) {
        running.remove(chain)
        if entries.count > 32 { entries = entries.filter { now.timeIntervalSince($0.value.at) < CoWCandidateCache.lifetime } }
        entries[key] = (entry, now)
    }
}

/// Como a cotacao imediata da quente trata a CoW.
enum CoWInQuote: Sendable {
    /// Usa a da rodada anterior e pede outra em segundo plano (`CoWCandidateCache`).
    case background
    /// Espera a CoW e a rodada inteira dos agregadores (os testes com respostas gravadas).
    case await
}

/// As ordens abertas do dono na CoW por token, guardadas por 5 minutos para a cotacao: a API da
/// CoW nao recebe o endereco a cada recotacao. O plano consulta de novo, sem o cache.
actor CoWOpenOrdersCache {
    static let lifetime: TimeInterval = 5 * 60
    private var entries: [String: (total: BigUInt, at: Date)] = [:]

    func total(owner: EVMAddress, sellToken: EVMAddress, chain: Chain, read: @Sendable () async throws -> BigUInt) async throws -> BigUInt {
        let key = "\(chain.id)|\(owner)|\(sellToken)"
        if let entry = entries[key], Date().timeIntervalSince(entry.at) < Self.lifetime { return entry.total }
        let total = try await read()
        if entries.count > 64 { entries.removeAll() }
        entries[key] = (total, Date())
        return total
    }
}
