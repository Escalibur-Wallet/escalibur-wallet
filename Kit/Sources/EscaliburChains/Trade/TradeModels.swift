import EscaliburCore
import Foundation

// A troca na EVM: o vocabulario comum.
//
// O provedor propoe, o app decide (docs/seguranca.md 4.1). Tudo que chega de um
// agregador e tratado como hostil: a calldata e decodificada aqui, conferida contra a
// intencao do dono e so entao vira plano. Esta pasta e pura: nao busca nada, nao
// assina nada. A rede (EscaliburNetwork/Trade) cota e le o estado; o assinador so
// recebe o `SigningPlan` que sai daqui.

/// Os provedores, todos sem API key (docs/blockchain.md 3.1): quatro agregadores e a
/// Uniswap, a PancakeSwap e a ShibaSwap diretas, cotadas nos contratos delas e com a
/// calldata montada pelo app. Provedor
/// com key (1inch, 0x, OKX) entra depois, pelo relay.
public enum TradeProvider: String, Sendable, Hashable, CaseIterable, Codable {
    case velora
    case kyberSwap
    case lifi
    case de1
    case uniswap
    case pancakeswap
    case shibaswap

    public var displayName: String {
        switch self {
        case .velora: return "Velora"
        case .kyberSwap: return "KyberSwap"
        case .lifi: return "LI.FI"
        case .de1: return "De¹"
        case .uniswap: return "Uniswap"
        case .pancakeswap: return "PancakeSwap"
        case .shibaswap: return "ShibaSwap"
        }
    }

    /// Cotada nos contratos, pela leitura de um RPC so, e nao por uma API de fora: as diretas
    /// juntas contam como uma fonte para a ancora sem preco de referencia, ou um RPC
    /// mal-intencionado rebaixaria o minimo das duas de uma vez (auditoria 6, A6-06).
    public var quotedOnChain: Bool {
        switch self {
        case .uniswap, .pancakeswap, .shibaswap: return true
        case .velora, .kyberSwap, .lifi, .de1: return false
        }
    }

    /// Executa a troca de um token que cobra taxa em cada transferencia com o minimo valendo para o que chega a carteira
    /// (simulado ao vivo com o KISHU na Ethereum em 08/12/2026, compra e venda):
    /// - KyberSwap (MetaAggregationRouterV2) e De¹ (OpenOceanExchange): o router mede o saldo de quem recebe antes e
    ///   depois e reverte com "Return amount is not enough" abaixo do minimo; o executor deles aceita que chegue ao pool
    ///   menos que o enviado.
    /// - ShibaSwap: so monta as funcoes `...SupportingFeeOnTransferTokens` do Router02, que medem o saldo de `to`.
    /// Fora: a LI.FI confere o minimo no que o contrato dela recebeu, antes de repassar ao dono (a taxa sai depois da
    /// conferencia: de 566,6 recebidos, 555,3 chegaram), e recusa a venda ("TRANSFER_FROM_FAILED"); a Uniswap v3 e v4 e a
    /// PancakeSwap conferem o que o pool entregou, nao o que chegou, e o pool v3 exige receber o valor inteiro; a Velora nao
    /// teve rota para o KISHU, e sem medir ela fica de fora.
    public var executesTransferFeeTokens: Bool {
        switch self {
        case .kyberSwap, .de1, .shibaswap: return true
        case .velora, .lifi, .uniswap, .pancakeswap: return false
        }
    }
}

/// O que se vende ou se compra: a moeda nativa da rede ou um token da lista curada.
/// Token definido por resposta de provedor nao existe aqui (docs/seguranca.md 5.4).
public enum TradeAsset: Sendable, Hashable {
    case native(Chain)
    case token(EVMToken)

    public var chain: Chain {
        switch self {
        case .native(let chain): return chain
        case .token(let token): return token.chain
        }
    }

    public var symbol: String {
        switch self {
        case .native(let chain): return chain.nativeSymbol
        case .token(let token): return token.symbol
        }
    }

    public var decimals: Int {
        switch self {
        case .native(let chain): return chain.nativeDecimals
        case .token(let token): return Int(token.decimals)
        }
    }

    /// O contrato ERC-20; `nil` para a moeda nativa.
    public var contract: EVMAddress? {
        if case .token(let token) = self { return token.contract }
        return nil
    }

    public var isNative: Bool { contract == nil }

    /// Como cada router escreve a moeda nativa. Velora, KyberSwap, De¹ e CoW usam
    /// 0xEeee...EEeE; a LI.FI e a Uniswap, o endereco zero. Um token de verdade nunca mora em
    /// nenhum dos dois.
    func routerAddress(nativeSentinel: EVMAddress) -> EVMAddress {
        contract ?? nativeSentinel
    }
}

enum TradeConstants {
    /// 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE: "moeda nativa" em Velora, KyberSwap,
    /// De¹ e CoW (ERC20Utils.isETH da Augustus, `ETH_ADDRESS` do MetaAggregationRouterV2,
    /// `BUY_ETH_ADDRESS` do GPv2Transfer).
    static let eeeeSentinel = EVMAddress(uncheckedBytes: [UInt8](repeating: 0xEE, count: 20))
    static let basisPoints = BigUInt(10_000)
}

/// A intencao do dono: vender exatamente `amountIn` de `sell` por `buy`, aceitando
/// receber ate `slippageBps` a menos que a cotacao, com o destino sendo a propria conta.
public struct TradeIntent: Sendable, Equatable {
    /// Tolerancia maxima que a carteira aceita: 10%. Acima disso, o "minimo garantido"
    /// deixa de proteger, e impacto acima de 15% ja bloqueia de qualquer forma.
    public static let maxSlippageBps: UInt32 = 1_000

    public let chain: Chain
    /// A conta que vende e recebe. O planejamento confere que e a conta que assina.
    public let owner: EVMAddress
    public let sell: TradeAsset
    public let buy: TradeAsset
    public let amountIn: BigUInt
    public let slippageBps: UInt32
    /// O prazo que os routers locais (PancakeSwap, ShibaSwap, Uniswap) gravam na calldata, contado da cotacao. Na quente, 10
    /// minutos; quem assina e a Escalibur Cold (encostar, revisar, a passphrase so la, ler o QR), 20, o teto que o
    /// validador aceita (`TradeValidator.maxDeadline`).
    public var routerDeadline: TimeInterval = TradeIntent.hotRouterDeadline

    /// A venda da moeda nativa pelos routers locais (Uniswap v3 e v4, PancakeSwap) fecha a calldata devolvendo ao dono o que
    /// o pool nao usou: num pool que nao absorve o valor inteiro, o router cobra do `msg.value` so o que o pool levou, e a
    /// sobra ficava no router, de onde qualquer um a tira (pentest final de 07/12/2026). `false` so com a Escalibur Cold: o
    /// firmware le a calldata e ainda so conhece a forma sem a devolucao; la, a simulacao recusa a troca que deixaria sobra.
    public var refundsNativeLeftover = true

    public static let hotRouterDeadline: TimeInterval = 10 * 60
    public static let coldRouterDeadline: TimeInterval = 20 * 60

    /// So na hora do plano: o minimo que a tela mostrou para esta troca (numa divisao, a parte desta perna). A transacao
    /// montada garante pelo menos este numero, e nao um minimo recalculado da recotacao: o preco oscila para os dois lados
    /// entre a cotacao e o plano, e o minimo recalculado caia abaixo do mostrado em perto de metade das trocas (visto no
    /// aparelho do dono em 07/12/2026). O minimo mostrado ja leva a tolerancia do dono. A recotacao que nem espera
    /// entregar este numero nao vira plano (`TradeShownMinimumMiss`). `nil` na cotacao.
    public var shownMinimumOut: BigUInt?

    /// A taxa que o token vendido ou o comprado cobra em cada transferencia, medida na sonda (`TransferFeeProbe.fees`, duas
    /// fontes de acordo). `nil`: token da lista, ou a sonda nao mediu. Com ela, o esperado e o minimo sao os que chegam a
    /// carteira, ja sem a taxa (`TradeTransferFee.delivered`), e so os routers que conferem o minimo no saldo de quem
    /// recebe disputam a troca (`TradeProvider.executesTransferFeeTokens`). A tolerancia continua a do dono.
    public var transferFee: TradeTransferFee?

    public init(owner: EVMAddress, sell: TradeAsset, buy: TradeAsset, amountIn: BigUInt, slippageBps: UInt32) throws {
        let chain = sell.chain
        guard chain.family == .evm, chain.evmChainID != nil else { throw TradeRefusal.notEVMChain }
        guard buy.chain.id == chain.id else { throw TradeRefusal.assetsOnDifferentChains }
        guard sell != buy else { throw TradeRefusal.sameAsset }
        guard !amountIn.isZero else { throw TradeRefusal.zeroAmount }
        guard slippageBps >= 1, slippageBps <= Self.maxSlippageBps else { throw TradeRefusal.slippageOutOfRange(slippageBps) }
        guard !owner.isZero else { throw TradeRefusal.recipientMismatch(owner) }
        self.chain = chain
        self.owner = owner
        self.sell = sell
        self.buy = buy
        self.amountIn = amountIn
        self.slippageBps = slippageBps
    }

    /// O minimo que o app aceita para uma cotacao que promete `expected`:
    /// `expected * (1 - tolerancia)`, arredondado para baixo. E o app que calcula, com a
    /// tolerancia do dono; o `minOut` que o provedor escreveu na calldata tem de ficar
    /// acima disto.
    public func minimumOut(forExpected expected: BigUInt) -> BigUInt {
        expected * (TradeConstants.basisPoints - BigUInt(slippageBps)) / TradeConstants.basisPoints
    }

    /// O minimo que a transacao leva para uma recotacao que promete `expected`: o da tolerancia do dono e, no plano, nunca
    /// abaixo do que a tela mostrou. Com a recotacao acima da cotacao da tela, vale o da tolerancia (maior que o mostrado);
    /// abaixo, o mostrado.
    public func plannedMinimumOut(forExpected expected: BigUInt) -> BigUInt {
        let tolerated = minimumOut(forExpected: expected)
        guard let shownMinimumOut, shownMinimumOut > tolerated else { return tolerated }
        return shownMinimumOut
    }

    /// O piso da folga entre o que a recotacao espera e o minimo mostrado, quando e o mostrado que vale: 5 bps.
    public static let shownRoomFloorBps: UInt32 = 5

    /// O piso da folga em partes por 100 milhoes: o maior entre `shownRoomFloorBps` e um quarto da tolerancia do dono.
    public var shownRoomFloorE8: UInt64 {
        max(UInt64(Self.shownRoomFloorBps) * 10_000, UInt64(slippageBps) * 10_000 / 4)
    }

    /// Quando o minimo mostrado e o que vale (maior que o da tolerancia do dono) e a recotacao espera so um fio acima
    /// dele, a transacao sairia com tolerancia perto de zero e reverteria na rede ao menor movimento (fora da Ethereum,
    /// com a taxa paga). `false` quando a folga `(esperado - mostrado) / esperado` fica abaixo do piso: o plano nao sai, e
    /// a tela pede outra cotacao. Sem minimo mostrado, ou com o da tolerancia valendo, sempre `true`.
    public func shownMinimumLeavesRoom(forExpected expected: BigUInt) -> Bool {
        guard let shownMinimumOut, shownMinimumOut > minimumOut(forExpected: expected) else { return true }
        guard !expected.isZero, let room = expected.subtractingReportingUnderflow(shownMinimumOut) else { return false }
        return room * BigUInt(100_000_000) >= expected * BigUInt(shownRoomFloorE8)
    }

    /// A mesma intencao com outro valor: a perna de uma divisao. O minimo mostrado nao segue: e do valor inteiro, e quem
    /// planeja diz a parte de cada perna.
    public func withAmount(_ amount: BigUInt) throws -> TradeIntent {
        var leg = try TradeIntent(owner: owner, sell: sell, buy: buy, amountIn: amount, slippageBps: slippageBps)
        leg.routerDeadline = routerDeadline
        leg.refundsNativeLeftover = refundsNativeLeftover
        leg.transferFee = transferFee
        return leg
    }
}

/// A taxa que um token cobra em cada transferencia, em bps do valor enviado (pedido do dono em 08/12/2026, com o KISHU:
/// de cada 100 enviados chegam 98). `sellBps`: a do token vendido, no caminho da carteira ao pool; `buyBps`: a do token
/// comprado, no caminho do pool a carteira. Zero no lado que nao cobra (ou que e nativo).
public struct TradeTransferFee: Sendable, Equatable {
    public let sellBps: UInt32
    public let buyBps: UInt32
    /// A origem (fecho de 08/12/2026, M1): a perda nao veio da sonda em duas fontes, e sim da simulacao da troca do dono
    /// (`EVMTradeEngine.unmeasuredFee`). A carteira nao afirma que o token cobra: a tela diz "Na simulação chegou X% a
    /// menos", e a troca so sai com o aceite do dono em QUALQUER valor.
    public var fromSimulation = false

    /// Acima disto (10% por transferencia), a troca so sai com o aceite explicito do dono.
    public static let consentBps: UInt32 = 1_000
    /// Acima disto (30%), a carteira nao compra o token.
    public static let refuseBps: UInt32 = 3_000

    public static let none = TradeTransferFee(sellBps: 0, buyBps: 0)

    public init(sellBps: UInt32, buyBps: UInt32) {
        self.sellBps = min(sellBps, 10_000)
        self.buyBps = min(buyBps, 10_000)
    }

    public var isZero: Bool { sellBps == 0 && buyBps == 0 }
    /// A maior das duas: a que a tela mostra e a que decide o aceite.
    public var maxBps: UInt32 { max(sellBps, buyBps) }
    public var needsConsent: Bool { fromSimulation ? !isZero : maxBps > Self.consentBps }

    /// O que fica para a carteira de cada unidade que o provedor estima, em partes por 100 milhoes: `(1 - venda)(1 - compra)`,
    /// ou o medido na simulacao da troca (`estimateKeepE8`).
    public var keepE8: UInt64 { estimateKeepE8 ?? modelKeepE8 }

    /// O modelo: o estimado do provedor e o bruto do pool, e cada lado perde a taxa dele uma vez.
    public var modelKeepE8: UInt64 { UInt64(10_000 - sellBps) * UInt64(10_000 - buyBps) }

    /// Fecho de 08/12/2026 (medido ao vivo com o BNBFROG na BNB): o estimado de alguns provedores ja vem SEM a taxa do token
    /// (a KyberSwap desconta a taxa que o token cobra so nas transferencias do pool), e descontar de novo pelo modelo deixava
    /// a estimativa e o minimo 9% abaixo do que chega; a trava do minimo frouxo disparava, e a segunda tentativa morria no
    /// validador ("O preço mudou" em toda compra). Quando a simulacao da troca, em duas fontes que fecham, mostra que chega
    /// mais que o modelo previa, o plano refaz a calldata com esta fracao medida no lugar do modelo: o estimado passa a ser o
    /// que a simulacao entregou (nunca acima do bruto que o provedor anunciou), e o minimo sobe com ele. So sobe: `nil` ou
    /// maior que `modelKeepE8`. A taxa medida na sonda continua a mesma, para a tela e para a escolha dos provedores.
    public var estimateKeepE8: UInt64?

    /// O que chega a carteira, para baixo, de uma cotacao que estima `gross`: a venda chega ao pool sem a taxa (e o que sai
    /// de um pool cresce menos que a entrada, entao a conta e conservadora) e a compra perde a taxa no caminho ate o dono.
    public func delivered(_ gross: BigUInt) -> BigUInt {
        gross * BigUInt(keepE8) / BigUInt(100_000_000)
    }

    /// A tolerancia a pedir a uma API que calcula o minimo sobre o estimado bruto, para que ele caia no minimo liquido que o
    /// app exige: `1 - (1 - taxas)(1 - base)`, em partes por 100 milhoes e para baixo (o minimo da API fica no exigido ou
    /// acima). `base`: a tolerancia do dono, ou a fixada no minimo mostrado, tambem em partes por 100 milhoes.
    public func apiToleranceE8(base: UInt64) -> UInt64 {
        let keep = BigUInt(keepE8) * BigUInt(100_000_000 - min(base, 100_000_000))
        let kept = (keep + BigUInt(99_999_999)) / BigUInt(100_000_000)
        return 100_000_000 - (kept.uint64 ?? 100_000_000)
    }
}

/// No plano, a recotacao nao alcanca o minimo que a tela mostrou (`TradeIntent.shownMinimumOut`). `expected`: o que ela
/// espera entregar agora; `guaranteed`: o minimo decodificado da calldata. Com `expected >= shown` e `guaranteed < shown`,
/// a calldata pode ser pedida de novo com a tolerancia que fixa o minimo mostrado (`TradeAggregator.requote`); com
/// `expected < shown`, o preco mudou, e a tela pede outra cotacao.
public struct TradeShownMinimumMiss: Error, Equatable, Sendable {
    public let expected: BigUInt
    public let guaranteed: BigUInt
    public let shown: BigUInt

    public init(expected: BigUInt, guaranteed: BigUInt, shown: BigUInt) {
        self.expected = expected
        self.guaranteed = guaranteed
        self.shown = shown
    }

    /// A recotacao ainda espera entregar o minimo mostrado: falta so a calldata garantir.
    public var canPin: Bool { expected >= shown }
}

/// Por que uma cotacao, uma calldata ou um plano foi recusado. Toda recusa e final:
/// nao existe "assinar mesmo assim".
public enum TradeRefusal: Error, Equatable, Sendable {
    // Intencao
    case notEVMChain
    case assetsOnDifferentChains
    case sameAsset
    case zeroAmount
    case slippageOutOfRange(UInt32)
    // Provedor e contrato
    case providerNotOnChain(TradeProvider)
    case chainIDMismatch
    case senderMismatch(EVMAddress)
    case routerNotAllowed(EVMAddress)
    case spenderNotAllowed(EVMAddress)
    case selectorNotAllowed([UInt8])
    case callRefused(EVMCallRefusal)
    /// A calldata decodifica, mas tem um campo que a carteira nao aceita (permit nao
    /// vazio, flag desconhecida, lista de tamanho errado). O texto diz qual.
    case malformed(String)
    // Conferencia contra a intencao
    case recipientMismatch(EVMAddress)
    case sellTokenMismatch
    case buyTokenMismatch
    case amountInMismatch(expected: BigUInt, found: BigUInt)
    case valueMismatch(expected: BigUInt, found: BigUInt)
    case zeroMinimumOut
    case minimumOutTooLow(found: BigUInt, required: BigUInt)
    case deadlineTooFar(seconds: UInt64)
    case deadlineExpired
    case integratorFeeMismatch
    /// Taxa de integrador nao verificavel na calldata daquele provedor: com taxa ligada,
    /// o provedor sai da disputa em vez de cobrar as cegas.
    case integratorFeeNotVerifiable(TradeProvider)
    case providerFeeTooHigh(bps: UInt32)
    // Mercado
    case priceFarFromOracle(deviationBps: Int)
    /// Sem preco de referencia e com uma cotacao so: o minimo sairia do numero do proprio
    /// provedor, sem nada para comparar (auditoria 2, M5). Na EVM o motor segue com a cotacao sem
    /// comparacao e o aceite do dono (`TradeValidator.unanchored`, 05/11/2026).
    case noPriceAnchor
    // O impacto acima de 15% deixou de recusar aqui (decisao do dono em 09/12/2026): aviso e aceite, conferido no plano
    // (`TradeImpactGap`). O caso `priceImpactTooHigh` saiu com a recusa.
    // Plano
    case quoteExpired
    case ownerMismatch
    case riskNotConfirmed
    case routerHasNoCode
    case routerPinMissing
    case routerPinMismatch(found: EVMAddress)
    case insufficientTokenBalance(needed: BigUInt, available: BigUInt)
    case missingTokenState
    case missingApprovalGas
    case plan(EVMPlanError)
    // Simulacao (docs/seguranca.md 4.9)
    case simulationUnavailable
    case simulationFailed(call: Int)
    /// A troca executaria, mas entregaria menos que o minimo garantido (o contrato reverte pelo minimo):
    /// o que acontece com moeda que cobra taxa na compra ou na venda, ou com o preco que andou.
    case simulationBelowMinimum(call: Int)
    case simulationShape
    case simulationSpentTooMuch(found: BigUInt, allowed: BigUInt)
    /// A autorizacao ao spender nao terminou em zero na simulacao (08/12/2026): a troca deixaria parte dela valendo.
    case simulationAllowanceLeft(found: BigUInt)
    case simulationReceivedTooLittle(found: BigUInt, required: BigUInt)
    case simulationUnexpectedTransfer(token: EVMAddress)
    case simulationUnexpectedApproval(token: EVMAddress, spender: EVMAddress)
    /// Um router local (Uniswap, PancakeSwap) terminaria a troca com mais deste ativo do que tinha: sobra do que o dono
    /// mandou, que ficaria la para quem a tirasse.
    case simulationLeftAtRouter(token: EVMAddress)
    /// Token com taxa na transferencia: o router deste provedor confere o minimo antes da ultima transferencia (ou nao
    /// aceita que chegue menos que o enviado), e o garantido da calldata nao seria o que chega a carteira. Sai da disputa.
    case transferFeeUnsupported(TradeProvider)
    /// Ja descontada a taxa do token, a troca entregaria menos que o minimo: o preco ou a taxa mudou desde a cotacao.
    case simulationBelowMinimumAfterFee
}

/// A taxa de integrador que a carteira aceita ver na calldata: destinatario e bps.
/// Compilada, por provedor e rede. **Hoje zero em todos** (docs/blockchain.md 3.7: a
/// taxa so liga depois do parecer juridico sobre PSAV).
public struct TradeFeeTerms: Sendable, Equatable {
    /// `nil` = sem taxa. Com taxa, o endereco da empresa naquela rede (multisig ou
    /// cold, rotacionado por release).
    public let recipient: EVMAddress?
    public let bps: UInt32

    public static let none = TradeFeeTerms(recipient: nil, bps: 0)

    public init(recipient: EVMAddress?, bps: UInt32) {
        self.recipient = recipient
        self.bps = bps
    }

    public var isNone: Bool { recipient == nil && bps == 0 }
}

public enum TradeFeeSchedule {
    /// A taxa da Escalibur. Para ligar: um literal por provedor e rede aqui, com o
    /// endereco da empresa, e os decodificadores passam a exigir exatamente esse par.
    /// A config remota nunca liga nem muda taxa.
    public static func escaliburFee(provider: TradeProvider, chain: Chain) -> TradeFeeTerms {
        .none
    }

    /// Teto da taxa que o proprio provedor embute na calldata, em bps do valor vendido.
    /// LI.FI: 0,25% fixos ("LIFI Fixed Fee", visto ao vivo em 25/09/2026, pago via
    /// FeeForwarder dentro do swapData). Os outros nao cobram na calldata: a Velora sem
    /// parceiro fica com a sobra acima da cotacao, o que so reduz o estimado, nunca o
    /// garantido.
    static func providerFeeCeilingBps(_ provider: TradeProvider) -> UInt32 {
        provider == .lifi ? 25 : 0
    }
}
