import EscaliburCore
import Foundation

// A validacao de uma cotacao, fail-closed (docs/seguranca.md 4.3, docs/blockchain.md 3.5).
//
// Entra a proposta crua do provedor (to, value, data e o que ele anuncia), sai uma
// `ValidatedTradeQuote` ou uma recusa. A ordem das conferencias:
//
//  1. chainId e `from` da resposta, se vierem, batem com a rede compilada e o dono;
//  2. `to` e o router compilado daquele provedor naquela rede; o spender declarado
//     (approvalAddress) e o compilado;
//  3. a guarda de chamada (EVMCallGuard) recusa tipo 4, permit, setApprovalForAll e
//     seletor fora da lista do router, e decodifica os argumentos de forma canonica;
//  4. o decodificador do provedor le os campos que importam e recusa o que nao entende;
//  5. o resumo decodificado e conferido contra a intencao: tokens, valor, destinatario,
//     msg.value, taxa de integrador igual a compilada, taxa do provedor ate o teto,
//     prazo, e `minOut >= o minimo que o app calculou com a tolerancia do dono`;
//  6. sanidade contra o preco de oraculo e degraus de impacto de preco.
//
// O ranking usa o garantido decodificado, nunca o `expectedOut` que o provedor anuncia
// (inflar o anunciado e justamente como um provedor malicioso venceria a disputa).

/// O que o provedor devolveu, sem nenhuma conferencia ainda.
public struct TradeProposal: Sendable, Equatable {
    public let provider: TradeProvider
    /// O chainId que a resposta declara, se declara.
    public let chainID: UInt64?
    /// O `from` que a resposta declara, se declara.
    public let from: EVMAddress?
    public let to: EVMAddress
    public let value: BigUInt
    public let data: [UInt8]
    /// O que o provedor anuncia como saida provavel. Serve para o minimo do app e para a
    /// tela ("estimado"), nunca para ranquear.
    public let expectedOut: BigUInt
    /// O spender que a resposta declara (approvalAddress, tokenTransferProxy).
    public let spender: EVMAddress?
    /// Gas que o provedor estima. So para comparar provedores; o plano estima o seu.
    public let gasEstimate: UInt64?
    /// Pools ou DEXes da rota, em minusculas. `nil` quando a rota e opaca (a divisao
    /// entre provedores so usa rotas conhecidas e disjuntas).
    public let routeSources: Set<String>?
    /// Impacto de preco em bps, pelos valores em dolar que o provedor informa.
    public let reportedPriceImpactBps: Int?
    /// A1: o que o pool paga antes de qualquer taxa do token, quando o provedor manda (o `GrossAmountOut` da KyberSwap). So a
    /// comparacao com o oraculo usa; nunca o minimo nem o ranking.
    public var grossEstimate: BigUInt?

    public init(
        provider: TradeProvider, chainID: UInt64?, from: EVMAddress?, to: EVMAddress, value: BigUInt, data: [UInt8],
        expectedOut: BigUInt, spender: EVMAddress?, gasEstimate: UInt64?, routeSources: Set<String>?,
        reportedPriceImpactBps: Int?
    ) {
        self.provider = provider
        self.chainID = chainID
        self.from = from
        self.to = to
        self.value = value
        self.data = data
        self.expectedOut = expectedOut
        self.spender = spender
        self.gasEstimate = gasEstimate
        self.routeSources = routeSources
        self.reportedPriceImpactBps = reportedPriceImpactBps
    }
}

/// A referencia de mercado que o chamador passa: a saida esperada pelo preco de
/// oraculo (CoinGecko pelo MarketService). Oraculo e cotacao chegam pelo mesmo caminho,
/// entao isto e sanidade, nao garantia (docs/seguranca.md 4.3 item 7).
public struct TradeMarketReference: Sendable, Equatable {
    /// Quanto do token comprado `amountIn` vale pelo oraculo, em unidades do token.
    public let oracleOut: BigUInt?

    public static let none = TradeMarketReference(oracleOut: nil)

    public init(oracleOut: BigUInt?) {
        self.oracleOut = oracleOut
    }

    /// A partir de precos em dolar (texto decimal, como o oraculo devolve): converte
    /// `amountIn` para unidades do token comprado com aritmetica inteira exata.
    public init(amountIn: BigUInt, sell: TradeAsset, buy: TradeAsset, sellPriceUSD: String, buyPriceUSD: String) {
        self.init(amountIn: amountIn, sellDecimals: sell.decimals, buyDecimals: buy.decimals, sellPriceUSD: sellPriceUSD, buyPriceUSD: buyPriceUSD)
    }

    /// O mesmo para qualquer rede, pelas casas de cada lado.
    public init(amountIn: BigUInt, sellDecimals: Int, buyDecimals: Int, sellPriceUSD: String, buyPriceUSD: String) {
        guard let sellPrice = TradeDecimal(sellPriceUSD), let buyPrice = TradeDecimal(buyPriceUSD), !buyPrice.mantissa.isZero,
              (0...36).contains(sellDecimals), (0...36).contains(buyDecimals)
        else {
            self.oracleOut = nil
            return
        }
        // out = amountIn * sellPrice / buyPrice * 10^(buyDecimals - sellDecimals)
        var numerator = amountIn * sellPrice.mantissa * BigUInt.power(of: 10, buyPrice.scale + buyDecimals)
        var denominator = buyPrice.mantissa * BigUInt.power(of: 10, sellPrice.scale + sellDecimals)
        if denominator.isZero { denominator = 1; numerator = 0 }
        self.oracleOut = numerator / denominator
    }

    /// A referencia de uma parte do valor (uma perna da divisao): o mesmo preco, para `part`
    /// de `whole`. Sem isto, a perna de 50% pareceria pagar metade do mercado e seria recusada.
    public func portion(_ part: BigUInt, of whole: BigUInt) -> TradeMarketReference {
        guard let oracleOut, !whole.isZero, part != whole else { return self }
        return TradeMarketReference(oracleOut: oracleOut * part / whole)
    }

    /// Quanto `expected` fica abaixo da referencia, em bps (negativo = melhor). nil sem
    /// referencia.
    public func deviationBps(expected: BigUInt) -> Int? {
        guard let oracle = oracleOut, !oracle.isZero else { return nil }
        return TradeMath.deviationBps(actual: expected, reference: oracle)
    }

    /// A sanidade das trocas de todas as redes (docs/seguranca.md 4.3 item 7): pior que a
    /// referencia em mais de 5% recusa, a menos que o dono tenha aceitado esse desvio na tela (`accepted`, a regra de
    /// `TradeMarketGap.covers`: a mesma faixa, no maximo 1 ponto pior; decisao do dono em 09/12/2026 para a Solana, a
    /// Stellar e o XRPL, como na EVM). Sem aceite, o de sempre: acima de 5% recusa. Devolve o desvio para a tela avisar
    /// acima de 2%. Referencia e cotacao chegam por caminhos que o app nao controla, entao isto e sanidade, nao garantia:
    /// a garantia e o minimo gravado na transacao.
    @discardableResult
    public func check(expected: BigUInt, accepted: Int? = nil) throws -> Int? {
        guard let deviation = deviationBps(expected: expected) else { return nil }
        guard TradeMarketGap.covers(accepted: accepted, current: deviation) else { throw TradeRefusal.priceFarFromOracle(deviationBps: deviation) }
        return deviation
    }

    /// Acima do degrau de aviso (2%).
    public static func warns(_ deviation: Int?) -> Bool {
        guard let deviation else { return false }
        return deviation > TradeRiskAssessment.oracleWarnBps
    }
}

/// A cotacao abaixo do preco de referencia, na troca imediata EVM (decisao do dono em 08/12/2026): aviso e aceite, sem
/// recusa por preco. Ate 5% nada; de 5% a 15% o aviso com a porcentagem e a caixa de aceite; acima de 15% o aviso em
/// vermelho, com a perda em moeda. O aceite vale para a faixa e para o desvio vistos: cai se a cotacao nova muda de faixa
/// ou piora alem de `marginBps`.
public enum TradeMarketGap {
    public enum Band: Int, Sendable, Comparable {
        case none, warn, severe
        public static func < (lhs: Band, rhs: Band) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public static let warnBps = 500
    public static let severeBps = 1_500
    /// Quanto o desvio pode piorar desde o aceite sem derruba-lo: 1 ponto percentual.
    public static let marginBps = 100

    public static func band(_ deviationBps: Int?) -> Band {
        guard let deviationBps, deviationBps > warnBps else { return .none }
        return deviationBps > severeBps ? .severe : .warn
    }

    /// O aceite dado a `accepted` cobre a cotacao com `current`? Sem aviso em `current`, sim. Com aviso: a mesma faixa e
    /// o desvio no maximo `marginBps` pior que o aceito.
    public static func covers(accepted: Int?, current: Int?) -> Bool {
        let now = band(current)
        guard now != .none else { return true }
        guard let accepted, let current, band(accepted) == now else { return false }
        return current <= accepted + marginBps
    }

    /// A perda contra a referencia, em unidades do token comprado, de uma cotacao que entrega `expectedOut` com desvio
    /// `deviationBps`: `referencia - esperado`, com `referencia = esperado / (1 - desvio)`.
    public static func loss(expectedOut: BigUInt, deviationBps: Int) -> BigUInt {
        guard deviationBps > 0, deviationBps < 10_000 else { return 0 }
        return expectedOut * BigUInt(UInt64(deviationBps)) / BigUInt(UInt64(10_000 - deviationBps))
    }

    /// O aviso da revisao para o plano abaixo do preco de mercado, igual em todas as redes da troca imediata: na faixa do
    /// aviso (acima de 5%), a porcentagem; na vermelha (acima de 15%), tambem a perda contra a referencia, em unidades do
    /// token comprado. `deviationBps` e o desvio medido no plano; `expectedOut`, o esperado com que ele foi medido.
    public static func reviewWarnings(deviationBps: Int?, expectedOut: BigUInt) -> [PlanReview.Warning] {
        guard let deviationBps else { return [] }
        switch band(deviationBps) {
        case .none: return []
        case .warn: return [.belowMarket(bps: deviationBps, loss: nil)]
        case .severe: return [.belowMarket(bps: deviationBps, loss: loss(expectedOut: expectedOut, deviationBps: deviationBps))]
        }
    }
}

/// O impacto no preco acima de 15%, na troca imediata (decisao do dono em 09/12/2026): aviso vermelho e aceite, sem recusa.
/// Antes a troca era recusada (`priceImpactTooHigh`, o botao "Impacto no preço alto demais"). Como o aceite de abaixo do
/// mercado (`TradeMarketGap`), o aceite vale para o impacto visto: cai se a cotacao nova sai da faixa vermelha ou piora mais de
/// `marginBps`. O motor confere no plano (`TradeRequest.acceptedPriceImpactBps`), nao so a tela. Os degraus de 1% (aviso) e de
/// 5% (confirmacao na tela) continuam como estavam.
public enum TradeImpactGap {
    /// A faixa vermelha: a partir de 15%, o mesmo degrau de `PriceImpact.level` na tela.
    public static let severeBps = 1_500
    /// Quanto o impacto pode piorar desde o aceite sem derruba-lo: 1 ponto percentual.
    public static let marginBps = TradeMarketGap.marginBps

    public static func isSevere(_ bps: Int?) -> Bool {
        guard let bps else { return false }
        return bps >= severeBps
    }

    /// O aceite dado ao impacto `accepted` cobre o impacto `current`? Fora da faixa vermelha, sim (os outros degraus sao da
    /// tela). Nela: o aceite tambem da faixa vermelha, e o impacto de agora no maximo `marginBps` pior que o aceito.
    public static func covers(accepted: Int?, current: Int?) -> Bool {
        guard isSevere(current), let current else { return true }
        guard let accepted, isSevere(accepted) else { return false }
        return current <= accepted + marginBps
    }

    /// O impacto em bps a partir da porcentagem que a cotacao leva (`TradeQuote.priceImpactPercent`), para baixo, com uma
    /// folga de arredondamento do `Double` (15,01% vira 1.501, nunca 1.500). `nil` sem impacto conhecido; infinito satura
    /// (e cai na faixa vermelha).
    public static func bps(percent: Double?) -> Int? {
        guard let percent, !percent.isNaN else { return nil }
        let scaled = (percent * 100 + 1e-6).rounded(.down)
        return Int(max(-1_000_000, min(scaled, 1_000_000)))
    }

    /// A porcentagem esta na faixa vermelha, pela mesma conta em bps do aceite e da tela.
    public static func isSevere(percent: Double) -> Bool {
        isSevere(bps(percent: percent))
    }

    /// Na faixa vermelha: quanto o dono recebe a menos que pelo preco de uma troca pequena do mesmo par, em unidades do token
    /// comprado, de uma rota que entrega `expectedOut` com impacto `impactBps` (a mesma conta da perda contra a referencia,
    /// `TradeMarketGap.loss`). `nil` fora da faixa vermelha, ou quando a conta nao sai (impacto de 100%).
    public static func loss(expectedOut: BigUInt, impactBps: Int?) -> BigUInt? {
        guard isSevere(impactBps), let impactBps else { return nil }
        let loss = TradeMarketGap.loss(expectedOut: expectedOut, deviationBps: impactBps)
        return loss.isZero ? nil : loss
    }

    /// O aviso da revisao para o impacto `percent` da rota do plano, que entrega `expectedOut`: na faixa vermelha, com a perda
    /// (`loss`), que a tela mostra em vermelho; abaixo dela, so a porcentagem, o aviso de sempre. O motor passa o impacto que
    /// ele confere contra o aceite do dono (`TradeImpactGap.covers`), e o esperado com que esse impacto foi medido.
    public static func reviewWarning(percent: Double, expectedOut: BigUInt) -> PlanReview.Warning {
        .highPriceImpact(percent: percent, loss: loss(expectedOut: expectedOut, impactBps: bps(percent: percent)))
    }

    /// So a faixa vermelha, nas redes em que a revisao nao mostrava o impacto (Stellar e XRPL): abaixo de 15%, nada muda.
    public static func severeReviewWarnings(percent: Double?, expectedOut: BigUInt) -> [PlanReview.Warning] {
        guard let percent, isSevere(percent: percent) else { return [] }
        return [reviewWarning(percent: percent, expectedOut: expectedOut)]
    }
}

/// O risco de mercado de uma cotacao, em degraus.
public struct TradeRiskAssessment: Sendable, Equatable {
    public enum Level: Int, Sendable, Comparable {
        /// Nada a mostrar alem do normal.
        case normal
        /// Aviso visivel na revisao (impacto acima de 1%, preco 2% pior que o oraculo).
        case visible
        /// Exige confirmacao explicita do dono (impacto acima de 5%).
        case confirm

        public static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    // Degraus de docs/seguranca.md 4.3 e do pedido do dono. Acima de 15% o impacto ja nao recusa: aviso vermelho e aceite
    // (`TradeImpactGap`, decisao do dono em 09/12/2026).
    public static let impactVisibleBps = 100
    public static let impactConfirmBps = 500
    public static let oracleWarnBps = 200
    public static let oracleBlockBps = 500

    /// Impacto de preco em bps, se conhecido.
    public let priceImpactBps: Int?
    /// Quanto a cotacao e pior que o oraculo, em bps (negativo = melhor).
    public let oracleDeviationBps: Int?
    public let level: Level

    public var requiresConfirmation: Bool { level == .confirm }

    /// O aviso do impacto na revisao, para a rota que entrega `expectedOut` (o esperado da cotacao validada que o impacto
    /// acompanha): acima de 1%, a porcentagem; a partir de 15%, tambem a perda (`TradeImpactGap.reviewWarning`).
    public func warnings(expectedOut: BigUInt) -> [PlanReview.Warning] {
        guard let impact = priceImpactBps, impact > Self.impactVisibleBps else { return [] }
        return [TradeImpactGap.reviewWarning(percent: Double(impact) / 100, expectedOut: expectedOut)]
    }

    /// Avalia o risco de mercado. Nada aqui recusa por preco: o impacto acima de 15% (decisao do dono em 09/12/2026) e o
    /// desvio acima de 5% (08/12/2026) seguem com aviso e aceite, conferidos pelo motor no plano.
    static func assess(expectedOut: BigUInt, oracleOut: BigUInt?, reportedImpactBps: Int?) throws -> TradeRiskAssessment {
        var deviation: Int?
        if let oracle = oracleOut, !oracle.isZero {
            deviation = TradeMath.deviationBps(actual: expectedOut, reference: oracle)
        }
        // Decisao do dono em 08/12/2026: na troca imediata EVM, a cotacao pior que a referencia NAO e recusada por preco.
        // Acima de 5% a tela avisa com a porcentagem e pede o aceite (`TradeMarketGap`, `TradeQuote.belowMarketBps`); acima
        // de 15% o aviso fica vermelho, com a perda em moeda. O dono ve exatamente quanto recebe, e o minimo mostrado fica
        // fixado. Antes: `priceFarFromOracle` acima de 5%, o que travava a compra de KISHU (pool 6% a 10% abaixo da
        // referencia) e a venda de Volt Inu. As outras redes continuam com `TradeMarketReference.check`.
        //
        // Sem impacto informado, o desvio do oraculo e a melhor medida que existe, mas so ate o degrau do aviso: acima dele
        // o desvio tem o caminho proprio (aviso e aceite), e nao vira "impacto" para nao pedir aceite duas vezes com outro nome.
        // Decisao do dono em 09/12/2026: o impacto acima de 15% (o que o PROVEDOR informa) tambem nao recusa mais aqui. A tela
        // avisa em vermelho com a perda e pede o aceite; o motor confere o aceite contra a recotacao no plano
        // (`TradeImpactGap.covers`, `EVMTradeEngine.planLegs`). Antes: `priceImpactTooHigh`.
        let impact = reportedImpactBps.map { max(0, $0) } ?? deviation.flatMap { $0 > TradeMarketGap.warnBps ? nil : max(0, $0) }

        var level = Level.normal
        if let impact, impact > impactVisibleBps { level = max(level, .visible) }
        if let impact, impact > impactConfirmBps { level = max(level, .confirm) }
        if let deviation, deviation > oracleWarnBps { level = max(level, .visible) }
        return TradeRiskAssessment(priceImpactBps: impact, oracleDeviationBps: deviation, level: level)
    }
}

/// Uma cotacao que passou por toda a validacao. So nasce aqui: o inicializador e
/// interno ao modulo, e o planejamento so aceita este tipo.
public struct ValidatedTradeQuote: Sendable, Equatable {
    /// Uma cotacao validada vale 60 s, o mesmo que um plano (docs/seguranca.md 4.2).
    public static let lifetime: TimeInterval = 60

    public let intent: TradeIntent
    public let router: TradeRouter
    public let to: EVMAddress
    public let value: BigUInt
    public let data: [UInt8]
    public let decoded: DecodedSwap
    /// O estimado para a tela: o anunciado, limitado pelo teto do router quando ha.
    public let expectedOut: BigUInt
    /// O minimo que o app exigiu: `expected * (1 - tolerancia)` e, no plano, nunca abaixo do que a tela mostrou.
    public let requiredMinimum: BigUInt
    public let assessment: TradeRiskAssessment
    public let gasEstimate: UInt64?
    public let routeSources: Set<String>?
    public let validatedAt: Date

    public var provider: TradeProvider { router.provider }
    /// O que chega, no minimo, pelo codigo do router. E o numero que ranqueia.
    public var guaranteedOut: BigUInt { decoded.guaranteedOut }
    public var spender: EVMAddress { router.spender }

    /// No plano, o minimo mostrado na tela ficou acima do que a tolerancia do dono daria sobre a recotacao: a transacao
    /// tem menos folga que a tolerancia, porque o preco caiu desde a cotacao. Uma simulacao que falha nesta condicao fala
    /// do preco, nao do provedor.
    public var shownMinimumBinds: Bool {
        guard let shown = intent.shownMinimumOut else { return false }
        return shown > intent.minimumOut(forExpected: expectedOut)
    }

    public func isExpired(now: Date = .now) -> Bool {
        now.timeIntervalSince(validatedAt) > Self.lifetime || now < validatedAt.addingTimeInterval(-5)
    }
}

public enum TradeValidator {
    /// Prazo maximo aceito numa calldata que tem prazo.
    public static let maxDeadline: TimeInterval = 20 * 60
    /// Folga de arredondamento no minimo, em unidades do token comprado: a poeira de
    /// 1 wei da Augustus e o arredondamento para cima/baixo de cada API.
    static let roundingSlack = BigUInt(2)

    public static func validate(
        _ received: TradeProposal, intent: TradeIntent, market: TradeMarketReference = .none, now: Date = .now
    ) throws -> ValidatedTradeQuote {
        // A Velora passou a pôr no fim da calldata o sufixo de atribuicao ERC-8021 (o
        // "builder code" da Base, visto ao vivo em 17/10/2026), e a decodificacao estrita
        // recusava a cotacao inteira. O sufixo sai aqui, so no formato exato; o que a
        // carteira assina e o resto, que ela decodificou inteiro. Lixo em outro formato
        // continua recusado como sobra.
        var proposal = received
        if received.provider == .velora, let stripped = ERC8021.stripped(received.data) {
            proposal = TradeProposal(
                provider: received.provider, chainID: received.chainID, from: received.from, to: received.to, value: received.value,
                data: stripped, expectedOut: received.expectedOut, spender: received.spender, gasEstimate: received.gasEstimate,
                routeSources: received.routeSources, reportedPriceImpactBps: received.reportedPriceImpactBps
            )
        }
        let chain = intent.chain
        guard let chainID = chain.evmChainID else { throw TradeRefusal.notEVMChain }
        if let declared = proposal.chainID, declared != chainID { throw TradeRefusal.chainIDMismatch }
        if let from = proposal.from, from != intent.owner { throw TradeRefusal.senderMismatch(from) }

        guard let router = TradeAllowlist.router(for: proposal.provider, on: chain) else {
            throw TradeRefusal.providerNotOnChain(proposal.provider)
        }
        // Token com taxa na transferencia: so o router que confere o minimo no que chega a carteira.
        let fee = intent.transferFee.flatMap { $0.isZero ? nil : $0 }
        if fee != nil, !proposal.provider.executesTransferFeeTokens { throw TradeRefusal.transferFeeUnsupported(proposal.provider) }
        guard proposal.to == router.address else { throw TradeRefusal.routerNotAllowed(proposal.to) }
        if let spender = proposal.spender, spender != router.spender { throw TradeRefusal.spenderNotAllowed(spender) }
        guard proposal.data.count >= 4 else { throw TradeRefusal.callRefused(.malformedCalldata) }
        let selector = Array(proposal.data.prefix(4))
        guard router.selectors.contains(selector) else { throw TradeRefusal.selectorNotAllowed(selector) }

        let integrator = TradeFeeSchedule.escaliburFee(provider: proposal.provider, chain: chain)
        let context = TradeDecodeContext(intent: intent, router: router, fee: integrator, value: proposal.value)
        let decoded = try decode(proposal, router: router, context: context)

        // Tokens e valor.
        let sentinel = router.nativeSentinel
        guard decoded.sellToken == intent.sell.routerAddress(nativeSentinel: sentinel) else { throw TradeRefusal.sellTokenMismatch }
        guard decoded.buyToken == intent.buy.routerAddress(nativeSentinel: sentinel) else { throw TradeRefusal.buyTokenMismatch }
        guard decoded.amountIn == intent.amountIn else {
            throw TradeRefusal.amountInMismatch(expected: intent.amountIn, found: decoded.amountIn)
        }
        // msg.value: o valor inteiro so se vende nativo; zero em qualquer outro caso.
        let expectedValue = intent.sell.isNative ? intent.amountIn : BigUInt()
        guard proposal.value == expectedValue else { throw TradeRefusal.valueMismatch(expected: expectedValue, found: proposal.value) }
        guard decoded.recipient == intent.owner else { throw TradeRefusal.recipientMismatch(decoded.recipient) }

        // Taxas.
        guard decoded.integratorFee == integrator else { throw TradeRefusal.integratorFeeMismatch }
        let ceiling = TradeFeeSchedule.providerFeeCeilingBps(proposal.provider)
        if !decoded.providerFeeAmount.isZero {
            let bps = TradeMath.ceilBps(decoded.providerFeeAmount, of: intent.amountIn)
            guard bps <= ceiling else { throw TradeRefusal.providerFeeTooHigh(bps: bps) }
        }

        // Prazo, quando o router confere um (auditoria 2, B5). Nenhum dos quatro routers
        // da v1 confere prazo na funcao aceita; conferido no fonte verificado (Sourcify,
        // Ethereum) em 26/09/2026:
        // - Velora, AugustusV6 `swapExactAmountIn`: `GenericData` nao tem prazo, e nada
        //   no contrato le `block.timestamp` fora do permit;
        // - KyberSwap, MetaAggregationRouterV2 `swap`: `SwapDescriptionV2` nao tem prazo;
        //   o router so confere prazo no modo simples (`SimpleSwapData.deadline`), que a
        //   carteira recusa. A API poe um prazo nos dados do executor (20 minutos por
        //   padrao, pela especificacao da API; o valor aparece nas gravacoes), mas o
        //   executor e opaco e sem codigo verificado, e a carteira nao conta com ele;
        // - LI.FI, GenericSwapFacetV3: nenhum argumento de prazo; `block.timestamp` so
        //   entra nos eventos. Prazos de DEX dentro das `callData` sao opacos;
        // - De¹, OpenOceanExchange `swap`/`simpleSwap`: sem prazo, so no permit.
        // A Uniswap confere: `execute(commands, inputs, deadline)` do Universal Router
        // recusa depois do prazo (`checkDeadline`), e o decodificador preenche `deadline`.
        // O minimo protege o preco; a execucao tardia so e dita na revisao
        // (`TradePlanner.deadlineLine`). Um router que confira prazo tem o decodificador
        // preenchendo `deadline`, e aqui ele tem de estar entre agora e 20 minutos.
        try checkDeadline(decoded.deadline, now: now)

        // O minimo: calculado pelo app, com a tolerancia do dono, a partir do estimado. Com a taxa do token, o estimado e o
        // que chega a carteira (`TradeTransferFee.delivered`): o minimo do dono vale sobre ele, e o router destes provedores
        // confere o minimo da calldata no saldo de quem recebe, entao o garantido decodificado ja e liquido.
        var gross = proposal.expectedOut
        if let cap = decoded.outputCap, cap < gross { gross = cap }
        let expected = fee?.delivered(gross) ?? gross
        let required = intent.minimumOut(forExpected: expected)
        guard !decoded.guaranteedOut.isZero else { throw TradeRefusal.zeroMinimumOut }
        guard decoded.guaranteedOut + roundingSlack >= required else {
            throw TradeRefusal.minimumOutTooLow(found: decoded.guaranteedOut, required: required)
        }
        // No plano, alem disso: o minimo decodificado nunca fica abaixo do que a tela mostrou, sem folga, e a recotacao tem
        // de esperar entregar pelo menos esse numero. Maior que o mostrado passa: e melhor para o dono.
        var minimum = required
        if let shown = intent.shownMinimumOut {
            guard expected >= shown, decoded.guaranteedOut >= shown else {
                throw TradeShownMinimumMiss(expected: expected, guaranteed: decoded.guaranteedOut, shown: shown)
            }
            if shown > minimum { minimum = shown }
        }

        // A sanidade contra o oraculo compara o preco do mercado, antes da taxa do token: a taxa e mostrada a parte.
        // A1: o bruto do pool, quando o provedor manda e ele e maior (a KyberSwap ja desconta a taxa do primeiro salto). Com
        // folga de 3% acima do estimado no maximo: um bruto inventado nao passa a sanidade sozinho.
        var oracleGross = gross
        if fee != nil, let reported = received.grossEstimate, reported > gross, reported <= gross * BigUInt(10_300) / BigUInt(10_000) {
            oracleGross = reported
        }
        let assessment = try TradeRiskAssessment.assess(
            expectedOut: oracleGross, oracleOut: market.oracleOut, reportedImpactBps: proposal.reportedPriceImpactBps
        )
        return ValidatedTradeQuote(
            intent: intent, router: router, to: proposal.to, value: proposal.value, data: proposal.data,
            decoded: decoded, expectedOut: expected, requiredMinimum: minimum, assessment: assessment,
            gasEstimate: proposal.gasEstimate, routeSources: proposal.routeSources, validatedAt: now
        )
    }

    /// O minimo ancorado fora do proprio provedor (auditoria 2, M5).
    ///
    /// Cada cotacao ja exige `minOut >= esperado x (1 - tolerancia)`, mas o esperado e o
    /// numero que o proprio provedor anuncia: um provedor que cota baixo rebaixa o proprio
    /// minimo. Por isso a troca so segue com uma ancora de fora (ou, com uma fonte so, marcada
    /// sem comparacao e com o aceite do dono, `unanchored`):
    /// - com preco de referencia, cada cotacao leva o desvio contra ela (acima de 5%, aviso e aceite do dono: `TradeMarketGap`);
    /// - sem referencia, cotacoes validas de pelo menos duas fontes, e so ficam as que garantem
    ///   o minimo calculado da maior estimativa entre elas. As diretas (Uniswap, PancakeSwap,
    ///   ShibaSwap) saem do mesmo RPC e contam como uma fonte so (auditoria 6, A6-06).
    public static func anchored(_ quotes: [ValidatedTradeQuote], market: TradeMarketReference) throws -> [ValidatedTradeQuote] {
        guard !quotes.isEmpty, market.oracleOut == nil else { return quotes }
        guard sourceCount(quotes) >= 2 else { throw TradeRefusal.noPriceAnchor }
        return try keptAtHighest(quotes)
    }

    /// Sem referencia e com uma fonte so, onde `anchored` recusa (pedido do dono, 05/11/2026): a troca
    /// pode seguir marcada como sem comparacao (`TradeQuote.unanchored`), e so revisa com o aceite do
    /// dono. Nao ha ancora de fora; entre as cotacoes dessa fonte (as diretas saem do mesmo RPC), ficam
    /// as que garantem o minimo da maior estimativa, como na regra de duas fontes.
    public static func unanchored(_ quotes: [ValidatedTradeQuote], market: TradeMarketReference) throws -> [ValidatedTradeQuote] {
        guard !quotes.isEmpty, market.oracleOut == nil, sourceCount(quotes) == 1 else { throw TradeRefusal.noPriceAnchor }
        return try keptAtHighest(quotes)
    }

    /// As fontes independentes: as diretas contam como uma so.
    static func sourceCount(_ quotes: [ValidatedTradeQuote]) -> Int {
        Set(quotes.map { $0.provider.quotedOnChain ? nil : $0.provider }).count
    }

    /// As cotacoes que garantem o minimo calculado da maior estimativa entre elas.
    static func keptAtHighest(_ quotes: [ValidatedTradeQuote]) throws -> [ValidatedTradeQuote] {
        guard let anchor = quotes.map(\.expectedOut).max() else { throw TradeRefusal.noPriceAnchor }
        let kept = quotes.filter { $0.guaranteedOut + roundingSlack >= $0.intent.minimumOut(forExpected: anchor) }
        guard !kept.isEmpty else {
            let best = quotes.map(\.guaranteedOut).max() ?? BigUInt()
            throw TradeRefusal.minimumOutTooLow(found: best, required: quotes[0].intent.minimumOut(forExpected: anchor))
        }
        return kept
    }

    /// Prazo ate 20 minutos a frente; vencido ou mais longe, recusa.
    static func checkDeadline(_ deadline: UInt64?, now: Date) throws {
        guard let deadline else { return }
        let current = UInt64(max(0, now.timeIntervalSince1970))
        guard deadline > current else { throw TradeRefusal.deadlineExpired }
        guard deadline - current <= UInt64(maxDeadline) else { throw TradeRefusal.deadlineTooFar(seconds: deadline - current) }
    }

    /// Passa a calldata pela guarda de chamada com as regras do router: seletor, lista
    /// de recusas e decodificacao canonica; depois o decodificador do provedor.
    static func decode(_ proposal: TradeProposal, router: TradeRouter, context: TradeDecodeContext) throws -> DecodedSwap {
        let rules = router.functions.map { function in
            EVMContractCallRule(contract: router.address, function: function) { arguments, _ in
                _ = try router.decode(function: function, arguments: arguments, context: context)
            }
        }
        let call: EVMDecodedCall
        do {
            call = try EVMCallGuard.inspect(
                EVMCallProposal(transactionType: 2, to: proposal.to, value: proposal.value, data: proposal.data),
                policy: EVMCallPolicy(contractRules: rules)
            )
        } catch let refusal as EVMCallRefusal {
            if case .unknownSelector(let selector) = refusal { throw TradeRefusal.selectorNotAllowed(selector) }
            throw TradeRefusal.callRefused(refusal)
        }
        guard case .contractCall(let contract, let signature, let arguments, _) = call, contract == router.address,
              let function = router.functions.first(where: { $0.signature == signature })
        else { throw TradeRefusal.callRefused(.malformedCalldata) }
        return try router.decode(function: function, arguments: arguments, context: context)
    }
}

/// Contas inteiras de bps, sem Double.
enum TradeMath {
    /// ceil(part * 10000 / whole), saturado em UInt32.
    static func ceilBps(_ part: BigUInt, of whole: BigUInt) -> UInt32 {
        guard !whole.isZero else { return UInt32.max }
        let bps = (part * TradeConstants.basisPoints + whole - 1) / whole
        return bps.uint64.map { UInt32(min($0, UInt64(UInt32.max))) } ?? UInt32.max
    }

    /// Quanto `actual` fica abaixo de `reference`, em bps. Negativo se acima.
    static func deviationBps(actual: BigUInt, reference: BigUInt) -> Int {
        guard !reference.isZero else { return 0 }
        if actual <= reference {
            let bps = (reference - actual) * TradeConstants.basisPoints / reference
            return Int(min(bps.uint64 ?? 1_000_000, 1_000_000))
        }
        let bps = (actual - reference) * TradeConstants.basisPoints / reference
        return -Int(min(bps.uint64 ?? 1_000_000, 1_000_000))
    }
}

/// O sufixo de atribuicao da ERC-8021 no fim de uma calldata:
/// `codigos || tamanho (1 byte) || esquema (1 byte, 0) || 0x8021 x 8 (16 bytes)`. O contrato
/// nao le esses bytes; eles so dizem quem montou a transacao.
enum ERC8021 {
    static let marker: [UInt8] = (0..<16).map { $0 % 2 == 0 ? 0x80 : 0x21 }

    /// A calldata sem o sufixo, se ele esta la no formato exato: esquema 0, codigos curtos em
    /// ASCII (letras minusculas, numeros, `_` e `,`), e o que sobra alinhado como ABI
    /// (seletor e palavras de 32 bytes). Senao, nil.
    static func stripped(_ data: [UInt8]) -> [UInt8]? {
        guard data.count > 4 + 18, Array(data.suffix(16)) == marker else { return nil }
        let schema = data[data.count - 17]
        let length = Int(data[data.count - 18])
        guard schema == 0, (1...64).contains(length), data.count >= 4 + 18 + length else { return nil }
        let codes = data[(data.count - 18 - length)..<(data.count - 18)]
        guard codes.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5f || $0 == 0x2c }) else { return nil }
        let rest = Array(data.prefix(data.count - 18 - length))
        guard (rest.count - 4) % 32 == 0 else { return nil }
        return rest
    }
}

