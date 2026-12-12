import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

// A rodada de cotacao da troca EVM e a traducao do resultado para o `TradeQuote` da tela.
//
// O agregador pergunta a Velora, KyberSwap, LI.FI, De¹ e Uniswap em paralelo, valida cada calldata
// (EscaliburChains/Trade/TradeValidator) e ranqueia pelo liquido do garantido. O que a
// tela chama de "voce recebe no minimo" e a soma dos garantidos decodificados das
// calldatas escolhidas, nunca o que o provedor anuncia.

/// Um pedido de troca ja conferido: conta, ativos da lista curada e a intencao.
struct EVMTradeContext: Sendable {
    let chain: Chain
    let account: EVMAccount
    let sell: EVMResolvedAsset
    let buy: EVMResolvedAsset
    private(set) var intent: TradeIntent
    /// A mesma intencao com um endereco sorteado nesta rodada no lugar do dono: e a que vai aos
    /// agregadores enquanto o dono so cota. Cada um montava a transacao para o endereco dele, a
    /// cada 15 s, antes de ele decidir (auditoria de privacidade, 22/10/2026). A validacao confere
    /// a calldata contra o endereco sorteado do mesmo jeito; o plano pede a troca de novo, com o
    /// dono, so ao provedor escolhido.
    private(set) var quoteIntent: TradeIntent

    init(_ request: TradeRequest, chain: Chain, quoteAddress: (EVMAddress) -> EVMAddress = { _ in EVMTradeContext.randomAddress() }) throws {
        guard request.chain.id == chain.id else { throw EVMEngineFailure.wrongChain }
        self.chain = chain
        account = try EVMEngineSupport.account(request.account, chain: chain)
        sell = try EVMEngineSupport.resolve(request.sell, on: chain, allowUnlisted: true)
        buy = try EVMEngineSupport.resolve(request.buy, on: chain, allowUnlisted: true)
        guard let slippage = UInt32(exactly: request.slippageBasisPoints) else { throw TradeRefusal.slippageOutOfRange(0) }
        intent = try TradeIntent(
            owner: account.address, sell: sell.tradeAsset(on: chain), buy: buy.tradeAsset(on: chain),
            amountIn: request.amountIn, slippageBps: slippage
        )
        var quoteIntent = try TradeIntent(
            owner: quoteAddress(account.address), sell: intent.sell, buy: intent.buy, amountIn: intent.amountIn, slippageBps: intent.slippageBps
        )
        // A fria: o prazo dos routers aguenta encostar, revisar e ler o QR.
        if request.signsOnColdDevice {
            intent.routerDeadline = TradeIntent.coldRouterDeadline
            quoteIntent.routerDeadline = TradeIntent.coldRouterDeadline
            // O firmware le a calldata dos routers locais e ainda so conhece a venda de moeda nativa sem a devolucao da
            // sobra (`TradeIntent.refundsNativeLeftover`); a simulacao recusa a que deixaria sobra no router.
            intent.refundsNativeLeftover = false
            quoteIntent.refundsNativeLeftover = false
        }
        self.quoteIntent = quoteIntent
    }

    /// A taxa medida do token (`EVMTradeEngine.transferFee`) nas duas intencoes: a do dono e a que vai aos agregadores.
    mutating func applying(_ fee: TradeTransferFee?) {
        intent.transferFee = fee
        quoteIntent.transferFee = fee
    }

    /// Um endereco que ninguem controla e que nao liga a ninguem: 20 bytes sorteados. Sem
    /// sorteio possivel, um endereco fixo de fora (o mesmo para todo mundo), nunca o do dono.
    static func randomAddress() -> EVMAddress {
        for _ in 0..<4 {
            if let bytes = try? SecureRandom.bytes(20), let address = EVMAddress(bytes: bytes), !address.isZero { return address }
        }
        return EVMAddress(bytes: Array(repeating: 0x11, count: 20))!
    }

    var sellIsStable: Bool { Self.isStable(sell, chain: chain) }
    var buyIsStable: Bool { Self.isStable(buy, chain: chain) }

    static func isStable(_ asset: EVMResolvedAsset, chain: Chain) -> Bool {
        guard case .token(let token) = asset else { return false }
        return TokenRegistry.find(chainID: chain.id, contract: token.contract.checksummed)?.isStablecoin == true
    }

    /// O id do CoinGecko de um ativo resolvido: o da rede para o nativo, o da lista para
    /// o token.
    static func coingeckoID(_ asset: EVMResolvedAsset, chain: Chain) -> String? {
        switch asset {
        case .native: return chain.coingeckoID
        case .token(let token): return TokenRegistry.find(chainID: chain.id, contract: token.contract.checksummed)?.coingeckoID
        }
    }
}

/// O que a rodada precisa alem da intencao: o custo de executar, igual para todos os
/// provedores, e a referencia de mercado.
struct EVMTradeMarket: Sendable {
    let gasPriceWei: BigUInt
    let costs: TradeCostModel
    let reference: TradeMarketReference
    /// US$ 5 em unidades do token comprado: o ganho minimo absoluto para dividir entre
    /// provedores (docs/blockchain.md 3.3). `nil` sem preco, e ai nao ha divisao.
    let minimumSplitGain: BigUInt?

    /// Tamanho de calldata usado so para estimar a taxa L1 na comparacao. As calldatas
    /// de troca vistas ficam entre 1 e 2 KB; o plano le a taxa do tamanho exato.
    static let comparisonCalldataSize = 2_000

    static func read(_ context: EVMTradeContext, services: EVMTradeServices) async throws -> EVMTradeMarket {
        let chain = context.chain
        // So a taxa: o nonce e o saldo do dono nao entram no ranking, e o endereco dele nao vai aos RPCs a cada rodada.
        async let fees = services.chainState.quoteFees(chain: chain)
        async let l1 = services.chainState.l1DataFee(chain: chain, calldataSize: comparisonCalldataSize)
        let nativeID = chain.coingeckoID
        let sellID = EVMTradeContext.coingeckoID(context.sell, chain: chain)
        let buyID = EVMTradeContext.coingeckoID(context.buy, chain: chain)
        // Sem preco, a troca continua: so a sanidade contra o oraculo e a conversao do gas
        // ficam de fora. O minimo garantido nunca depende de preco.
        let prices = (try? await services.prices.usdPrices(Array(Set([nativeID] + [sellID, buyID].compactMap { $0 })))) ?? [:]
        let (baseFee, tips) = try await fees
        let gasPrice = gasPriceWei(baseFee: baseFee, tips: tips, chain: chain)
        return make(
            context: context, gasPriceWei: gasPrice, l1Fee: try await l1 ?? 0, nativePrice: prices[nativeID],
            sellPrice: sellID.flatMap { prices[$0] }, buyPrice: buyID.flatMap { prices[$0] }
        )
    }

    static func make(
        context: EVMTradeContext, gasPriceWei: BigUInt, l1Fee: BigUInt, nativePrice: String?, sellPrice: String?, buyPrice: String?
    ) -> EVMTradeMarket {
        let intent = context.intent
        var reference = TradeMarketReference.none
        if let sellPrice, let buyPrice {
            reference = TradeMarketReference(amountIn: intent.amountIn, sell: intent.sell, buy: intent.buy, sellPriceUSD: sellPrice, buyPriceUSD: buyPrice)
        } else if context.sellIsStable, context.buyIsStable {
            // Dois stablecoins da lista: a paridade e a referencia, sem perguntar a ninguem.
            reference = TradeMarketReference(amountIn: intent.amountIn, sell: intent.sell, buy: intent.buy, sellPriceUSD: "1", buyPriceUSD: "1")
        }
        // Gas convertido para o token comprado pela mesma taxa para todos. Sem preco, a
        // conversao da zero e o ranking fica so pelo garantido, igual para todos.
        var rate = TradeRate(numerator: 0, denominator: 1)
        if intent.buy.isNative {
            rate = .identity
        } else if let nativePrice, let buyPrice,
                  let converted = TradeRate.nativeToBuy(chain: context.chain, buy: intent.buy, nativePriceUSD: nativePrice, buyPriceUSD: buyPrice) {
            rate = converted
        }
        var gain: BigUInt?
        if let buyPrice, let price = TradeDecimal(buyPrice), !price.isZero {
            gain = BigUInt(5) * BigUInt.power(of: 10, intent.buy.decimals + price.scale) / price.mantissa
        }
        return EVMTradeMarket(
            gasPriceWei: gasPriceWei, costs: TradeCostModel(gasPriceWei: gasPriceWei, l1FeePerTransactionWei: l1Fee, nativeToBuy: rate),
            reference: reference, minimumSplitGain: gain
        )
    }

    /// baseFee mais a gorjeta do plano, dentro dos limites do perfil da rede: o mesmo preco
    /// que o plano usaria.
    static func gasPriceWei(_ state: EVMNetworkState, chain: Chain) -> BigUInt {
        gasPriceWei(baseFee: state.baseFeePerGas, tips: state.priorityFees, chain: chain)
    }

    /// A gorjeta e a do plano (`EVMTradeEngine.planTip`), e nao sempre a normal: na Ethereum o plano usa a rapida com piso
    /// de 0,05 gwei, e a cotacao com a normal (~0,01 gwei) dizia uma taxa varias vezes menor. Com "vender tudo" em ETH, a
    /// reserva da taxa saia dessa cotacao (`TradeQuote.nativeReserveForMax`, a taxa estimada vezes tres) e nao cobria a
    /// taxa maxima do plano, que recusava com saldo insuficiente (M1, 08/12/2026). Com a mesma gorjeta, tres vezes
    /// `gas * (base + gorjeta)` cobre sempre o maximo do plano para o mesmo gas, `1,5 * gas * (2 * base + gorjeta)`.
    static func gasPriceWei(baseFee: BigUInt, tips: EVMPriorityFees, chain: Chain) -> BigUInt {
        let wanted = EVMTradeEngine.planTip(tips, chain: chain)
        guard let profile = EVMFeeProfile.for(chain) else { return baseFee + wanted }
        let tip = min(max(wanted, profile.minPriorityFee), profile.maxPriorityFee)
        return baseFee + tip
    }
}

extension TradeCostModel {
    func with(allowances: [EVMAddress: BigUInt]) -> TradeCostModel {
        TradeCostModel(gasPriceWei: gasPriceWei, l1FeePerTransactionWei: l1FeePerTransactionWei, nativeToBuy: nativeToBuy,
                       approveGas: approveGas, allowances: allowances)
    }
}

/// Uma perna da troca escolhida: a cotacao validada e a fracao do total.
struct EVMTradeLeg: Sendable {
    let quote: ValidatedTradeQuote
    let shareBps: Int
}

enum EVMTradeQuoteMapping {
    /// O `TradeQuote` da tela a partir das pernas escolhidas e do ranking.
    static func quote(
        sell: Asset, buy: Asset, amountIn: BigUInt, legs: [EVMTradeLeg], ranked: [TradeCandidate], allowances: [EVMAddress: BigUInt],
        costs: TradeCostModel, chain: Chain, unanchored: Bool = false, alternativesFrom: Set<TradeProvider>? = nil
    ) -> TradeQuote {
        let chosen = Set(legs.map(\.quote.provider))
        let isSplit = legs.count > 1
        let impact = legs.compactMap(\.quote.assessment.priceImpactBps).max()
        let notes = legs.compactMap { providerFeeNote($0.quote) }
        let sellsToken = legs.first?.quote.intent.sell.isNative == false
        var quote = TradeQuote(
            sell: sell, buy: buy, amountIn: amountIn,
            expectedOut: legs.reduce(BigUInt()) { $0 + $1.quote.expectedOut },
            minimumOut: legs.reduce(BigUInt()) { $0 + $1.quote.guaranteedOut },
            priceImpactPercent: impact.map { Double($0) / 100 },
            // Uma transacao por perna, cada uma com a autorizacao que faltar. Sem preco do gas
            // (custo zerado), a tela manda ver na revisao.
            networkFees: costs.gasPriceWei.isZero ? [] : [TradeQuote.NetworkFee(
                asset: .native(chain), amount: legs.reduce(BigUInt()) { $0 + TradeRanking.gas(of: $1.quote, costs: costs).wei }
            )],
            providerFeeNote: notes.isEmpty ? nil : notes.joined(separator: " "),
            legs: legs.map { leg in
                TradeQuote.Leg(
                    provider: leg.quote.provider.displayName, fraction: Double(leg.shareBps) / 10_000,
                    amountIn: leg.quote.intent.amountIn, expectedOut: leg.quote.expectedOut, minimumOut: leg.quote.guaranteedOut
                )
            },
            // Cada alternativa e uma cotacao de um provedor so, pelo valor inteiro, com o
            // garantido dela. Numa divisao, os proprios provedores das pernas tambem sao
            // alternativa ("tudo por um so"). Na cotacao sem comparacao, so as que passaram pelas
            // travas (`alternativesFrom`).
            alternatives: ranked.filter {
                (isSplit || !chosen.contains($0.quote.provider)) && (alternativesFrom?.contains($0.quote.provider) ?? true)
            }.map {
                TradeQuote.Alternative(provider: $0.quote.provider.displayName, out: $0.quote.guaranteedOut,
                                       deviationBps: $0.quote.assessment.oracleDeviationBps)
            },
            // Na cotacao sem comparacao, so as que ficaram na rodada, como as alternativas.
            providersCompared: alternativesFrom.map { kept in ranked.filter { kept.contains($0.quote.provider) }.count } ?? ranked.count,
            needsApproval: sellsToken && legs.contains { (allowances[$0.quote.spender] ?? 0) < $0.quote.intent.amountIn || $0.quote.router.viaPermit2 },
            expiresAt: (legs.map(\.quote.validatedAt).min() ?? .now).addingTimeInterval(ValidatedTradeQuote.lifetime),
            // So a cotacao sem comparacao de uma fonte so chega com `alternativesFrom` (EVMTradeEngine.aggregatorQuote).
            unanchored: unanchored, singleSource: unanchored && alternativesFrom != nil
        )
        // O desvio contra a referencia (a pior perna, cada uma contra a parte dela): acima de 5%, aviso e aceite.
        quote.marketDeviationBps = legs.compactMap(\.quote.assessment.oracleDeviationBps).max()
        return quote
    }

    /// O que o proprio provedor cobra, dito como fato. A taxa da Escalibur e zero e a tela
    /// ja diz isso.
    static func providerFeeNote(_ quote: ValidatedTradeQuote) -> String? {
        switch quote.provider {
        case .lifi:
            let fee = quote.decoded.providerFeeAmount
            guard !fee.isZero, !quote.intent.amountIn.isZero,
                  let bps = (fee * BigUInt(10_000) / quote.intent.amountIn).uint64 else { return nil }
            return kitText("A LI.FI fica com \(EVMEngineText.percent(bps: Int(bps))) do valor vendido, já descontado do mínimo garantido.")
        case .velora:
            return kitText("A Velora fica com o que vier acima da estimativa. O mínimo garantido não muda.")
        case .de1:
            return kitText("A De¹ embute a própria taxa na rota. O mínimo garantido já considera essa taxa.")
        case .kyberSwap, .uniswap, .pancakeswap, .shibaswap:
            return nil
        }
    }

    /// O provedor de uma perna pelo nome que a tela mostra.
    static func provider(named name: String) -> TradeProvider? {
        TradeProvider.allCases.first { $0.displayName == name }
    }
}
