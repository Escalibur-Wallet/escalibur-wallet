import EscaliburCore
import Foundation

// O contrato entre as redes e o assinador.
//
// EscaliburChains monta a transacao e diz, byte a byte, o que precisa ser assinado.
// EscaliburKeys deriva a chave, assina, confere a assinatura e devolve. Nenhum lado
// faz o trabalho do outro: a rede nunca ve chave privada, e o assinador nunca decide
// o que assinar.

/// Como a assinatura e feita e em que formato ela volta.
public enum SignatureScheme: String, Sendable, Codable {
    /// ECDSA secp256k1, low-S, em DER. Bitcoin, Litecoin, Dogecoin, XRP Ledger.
    case ecdsaDER
    /// ECDSA secp256k1, low-S, `r || s` (64 bytes) mais o id de recuperacao. EVM, Tron.
    case ecdsaRecoverable
    /// Ed25519 sobre a mensagem inteira (nao sobre um digesto). Solana, Stellar, TON.
    case ed25519
    /// Schnorr BIP-340 com a chave ajustada pelo BIP-86. Taproot.
    case schnorrBIP340
    /// Ed25519 com chave estendida BIP32-Ed25519, da chave mestra Icarus (CIP-3), sobre o
    /// hash de 32 bytes do corpo da transacao. Cardano.
    case ed25519Cardano
}

/// Uma assinatura que a transacao precisa.
public struct SigningRequest: Sendable, Equatable {
    /// Qual chave: o caminho a partir da seed da carteira.
    public let path: DerivationPath
    public let curve: Curve
    public let scheme: SignatureScheme
    /// Digesto de 32 bytes (ECDSA, Schnorr) ou a mensagem inteira (Ed25519),
    /// **sempre calculado localmente** a partir dos campos da transacao.
    public let payload: [UInt8]
    /// A chave publica que a chave derivada tem de ter: 33 bytes comprimidos na
    /// secp256k1, 32 na Ed25519. O assinador recusa se nao bater, e isso pega caminho
    /// errado antes de uma assinatura sair com a chave de outra conta.
    public let expectedPublicKey: [UInt8]

    public init(path: DerivationPath, curve: Curve, scheme: SignatureScheme, payload: [UInt8], expectedPublicKey: [UInt8]) {
        self.path = path
        self.curve = curve
        self.scheme = scheme
        self.payload = payload
        self.expectedPublicKey = expectedPublicKey
    }
}

/// O que o assinador devolve para cada `SigningRequest`, na mesma ordem.
public struct ProducedSignature: Sendable, Equatable {
    /// DER (ecdsaDER), `r || s` (ecdsaRecoverable), 64 bytes (ed25519, schnorr).
    public let bytes: [UInt8]
    /// So em ecdsaRecoverable: 0 ou 1.
    public let recoveryID: UInt8?

    public init(bytes: [UInt8], recoveryID: UInt8? = nil) {
        self.bytes = bytes
        self.recoveryID = recoveryID
    }
}

/// Quanto tempo a transacao tem de valer na rede, entre o plano e a transmissao, nas redes que levam o prazo dentro da
/// propria transacao (Tron, XRP Ledger, Stellar).
public enum SigningWindow: Sendable, Equatable {
    /// Assinada neste aparelho logo depois da revisao: o prazo curto de cada rede (Tron 60 s, XRP 20 ledgers, Stellar
    /// 180 s).
    case immediate
    /// Assinada na Escalibur Cold: a revisao no aparelho, sem pressa, o toque da entrega e a leitura dos QR da volta (o
    /// aparelho mostra o codigo por no maximo 3 minutos depois de assinar) levam minutos. A transacao vale 10 minutos:
    /// passou disso, a rede recusa e nada sai.
    case coldDevice

    /// O prazo da fria, em segundos.
    public static let coldSeconds: Int64 = 600
}

/// A transacao pronta para transmitir.
public struct SignedTransaction: Sendable, Equatable, Codable {
    public let chainID: String
    public let raw: [UInt8]
    /// A forma que o provedor da rede recebe: hex, base64, JSON. Transmitir sempre
    /// estes mesmos bytes, nunca reassinar: na Solana e no XRP Ledger com Ed25519 a
    /// reassinatura muda o id da transacao.
    public let encoded: String
    /// O identificador que o explorador de blocos entende.
    public let id: String

    public init(chainID: String, raw: [UInt8], encoded: String, id: String) {
        self.chainID = chainID
        self.raw = raw
        self.encoded = encoded
        self.id = id
    }
}

/// Uma transacao que sabe dizer o que precisa ser assinado e se montar depois.
public protocol SignableTransaction: Sendable {
    var chain: Chain { get }
    var signingRequests: [SigningRequest] { get }
    func assemble(with signatures: [ProducedSignature]) throws -> SignedTransaction
}

public enum SigningError: Error, Equatable, Sendable {
    case wrongSignatureCount
    case malformedSignature
    case expired
}

// MARK: Plano

/// Um lote de transacoes que passou pela validacao e pode ser assinado.
///
/// **O inicializador e interno a EscaliburChains.** Nenhum outro modulo, nem os motores
/// de EscaliburEngines nem o app, constroi um plano: ele so nasce dos planejadores das
/// redes, que conferem a intencao do dono contra o que vai ser assinado. De fora, a
/// unica composicao generica e somar avisos (`addingWarnings`). Encadear planos para
/// assinar de uma vez (`sequence`) tambem e interno: so os compositores nomeados de
/// cada rede (`TradePlanner.combineSplit`, `XRPLPlanner.combineTrustlineAndOffer`)
/// juntam planos, e cada um deriva tipo, titulo, linhas e movimentos dos planos que
/// junta. Nenhum motor escreve a revisao. O assinador de EscaliburKeys so aceita este
/// tipo, entao "assinar sem validar" nao compila.
public struct SigningPlan: Sendable {
    public let id: UUID
    public let walletID: UUID
    public let chain: Chain
    /// O que a tela de revisao mostra, ja decodificado. Nunca o JSON do provedor.
    public let review: PlanReview
    public let transactions: [any SignableTransaction]
    public let createdAt: Date

    /// Um plano vale 60 segundos. Passou disso, recota e reconstroi: nonce, taxa e
    /// cotacao ficam velhos, e uma assinatura sobre dado velho nao sai.
    public static let lifetime: TimeInterval = 60

    init(walletID: UUID, chain: Chain, review: PlanReview, transactions: [any SignableTransaction], createdAt: Date = .now) {
        self.init(id: UUID(), walletID: walletID, chain: chain, review: review, transactions: transactions, createdAt: createdAt)
    }

    private init(id: UUID, walletID: UUID, chain: Chain, review: PlanReview, transactions: [any SignableTransaction], createdAt: Date) {
        self.id = id
        self.walletID = walletID
        self.chain = chain
        self.review = review
        self.transactions = transactions
        self.createdAt = createdAt
    }

    public func isExpired(now: Date = .now) -> Bool {
        now.timeIntervalSince(createdAt) > Self.lifetime
    }

    // MARK: Composicao

    public enum CompositionError: Error, Equatable, Sendable {
        /// Nenhum plano para encadear.
        case empty
        /// Planos de carteiras ou de redes diferentes nao se assinam juntos.
        case mixedPlans
        /// Um envio dentro de uma troca ou ordem: a revisao chamaria de troca uma
        /// transferencia para outra pessoa.
        case sendInsideTrade
        /// As partes nao formam a operacao que o compositor junta (tipo, ativo, conta,
        /// sequencia ou valores diferentes do que cada parte validou).
        case partsDoNotMatch
    }

    /// O mesmo plano com avisos a mais, os que so o motor sabe (endereco parecido com
    /// um ja usado, primeiro envio). Transacoes, destino, titulo, linhas, identidade e
    /// prazo nao mudam; aviso repetido nao entra.
    public func addingWarnings(_ warnings: [PlanReview.Warning]) -> SigningPlan {
        let fresh = warnings.reduce(into: [PlanReview.Warning]()) { out, warning in
            if !review.warnings.contains(warning), !out.contains(warning) { out.append(warning) }
        }
        guard !fresh.isEmpty else { return self }
        let updated = PlanReview(
            kind: review.kind, title: review.title, lines: review.lines, warnings: review.warnings + fresh,
            transactionCount: review.transactionCount, recipient: review.recipient, recipientTag: review.recipientTag,
            outgoing: review.outgoing, incomingMinimum: review.incomingMinimum, beneficiary: review.beneficiary,
            acknowledgement: review.acknowledgement, worstCaseOutgoing: review.worstCaseOutgoing
        )
        return SigningPlan(id: id, walletID: walletID, chain: chain, review: updated, transactions: transactions, createdAt: createdAt)
    }

    /// O mesmo plano com os avisos de impacto no preco trocados por `warning`, no lugar do primeiro deles. So o compositor da
    /// troca dividida chama (`TradePlanner.combineSplit`): na faixa vermelha, um aviso so, o da troca inteira, em vez de um
    /// por perna. Sem aviso de impacto, o plano volta igual.
    func replacingImpactWarnings(with warning: PlanReview.Warning) -> SigningPlan {
        guard let first = review.warnings.firstIndex(where: { if case .highPriceImpact = $0 { true } else { false } }) else { return self }
        var warnings = review.warnings
        warnings[first] = warning
        warnings = warnings.enumerated().filter { index, warning in
            if index == first { return true }
            if case .highPriceImpact = warning { return false }
            return true
        }.map(\.element)
        let updated = PlanReview(
            kind: review.kind, title: review.title, lines: review.lines, warnings: warnings,
            transactionCount: review.transactionCount, recipient: review.recipient, recipientTag: review.recipientTag,
            outgoing: review.outgoing, incomingMinimum: review.incomingMinimum, beneficiary: review.beneficiary,
            acknowledgement: review.acknowledgement, worstCaseOutgoing: review.worstCaseOutgoing
        )
        return SigningPlan(id: id, walletID: walletID, chain: chain, review: updated, transactions: transactions, createdAt: createdAt)
    }

    /// O mesmo plano com uma linha a mais na revisao, logo depois da linha `after` (ou no
    /// comeco, se ela nao existe). So os compositores de EscaliburChains chamam: o motor
    /// nao escreve linha. Transacoes, titulo, movimentos e prazo nao mudam.
    func addingLine(_ line: PlanReview.Line, after label: String) -> SigningPlan {
        var lines = review.lines
        let index = lines.firstIndex { $0.label == label }.map { $0 + 1 } ?? 0
        lines.insert(line, at: index)
        let updated = PlanReview(
            kind: review.kind, title: review.title, lines: lines, warnings: review.warnings,
            transactionCount: review.transactionCount, recipient: review.recipient, recipientTag: review.recipientTag,
            outgoing: review.outgoing, incomingMinimum: review.incomingMinimum, beneficiary: review.beneficiary,
            acknowledgement: review.acknowledgement, worstCaseOutgoing: review.worstCaseOutgoing
        )
        return SigningPlan(id: id, walletID: walletID, chain: chain, review: updated, transactions: transactions, createdAt: createdAt)
    }

    /// Varias ordens limite da CoW assinadas de uma vez na Escalibur Cold ("Assinar tudo na Cold"): os planos de cada
    /// ordem, na ordem da lista, em sequencia, com "Etapa n ·" em cada linha. Cada plano continua sendo enviado pelo motor
    /// com o proprio id; este so junta o que se assina, para a conferencia de tudo ou nada.
    public static func limitOrderBatch(_ plans: [SigningPlan]) throws -> SigningPlan {
        guard !plans.isEmpty, plans.allSatisfy({ $0.review.kind == .limitOrder }) else { throw CompositionError.partsDoNotMatch }
        return try sequence(plans, kind: .limitOrder, title: kitText("\(plans.count) ordens limite"), lead: [], stepPrefix: true,
                            outgoing: nil, incomingMinimum: nil, beneficiary: plans[0].review.beneficiary)
    }

    /// "Renovar todas" na quente (pedido do dono, 14/12/2026): os cancelamentos de uma rede numa confirmacao so (as transacoes
    /// `cancelOrders` da 1inch e as mensagens `OrderCancellations` da CoW), na ordem dada, com "Etapa n ·" em cada linha. So
    /// cancelamentos ja validados pelos planejadores, sem valor que saia da carteira. Cada plano continua sendo enviado pelo
    /// motor com o proprio id e a sua fatia das assinaturas; este so junta o que se assina.
    public static func cancellationBatch(_ plans: [SigningPlan]) throws -> SigningPlan {
        guard !plans.isEmpty, plans.allSatisfy({ $0.review.kind == .cancelOrder && ($0.review.outgoing?.amount ?? 0) == 0
                                                    && $0.review.incomingMinimum == nil && $0.review.recipient == nil })
        else { throw CompositionError.partsDoNotMatch }
        return try sequence(plans, kind: .cancelOrder, title: kitText("\(plans.count) cancelamentos"), lead: [], stepPrefix: true,
                            outgoing: nil, incomingMinimum: nil, beneficiary: nil)
    }

    /// Planos ja validados, assinados de uma vez e transmitidos na ordem dada (a
    /// autorizacao antes da troca, as pernas de uma divisao, a linha de confianca antes
    /// da oferta).
    ///
    /// **Interno.** So os compositores nomeados das redes chamam, com tipo, titulo,
    /// abertura e movimentos que eles derivaram dos proprios planos. A revisao e a soma
    /// das revisoes: as linhas de abertura (`lead`), depois as de cada plano, com
    /// "Etapa n ·" na frente quando `stepPrefix`, sem as de rotulo em `omitting` (o que a
    /// abertura ja resume). Linha de conferencia caractere a caractere (`verbatim`) nunca
    /// sai, mesmo com o rotulo na lista. Troca e ordem nao levam envio dentro. Os avisos
    /// de todos entram, sem repeticao. O prazo conta do plano mais antigo.
    static func sequence(
        _ plans: [SigningPlan], kind: PlanReview.Kind, title: String, lead: [PlanReview.Line],
        stepPrefix: Bool = false, omitting labels: Set<String> = [],
        outgoing: PlanReview.Movement?, incomingMinimum: PlanReview.Movement?, beneficiary: String?
    ) throws -> SigningPlan {
        guard let first = plans.first else { throw CompositionError.empty }
        guard plans.allSatisfy({ $0.walletID == first.walletID && $0.chain.id == first.chain.id }) else {
            throw CompositionError.mixedPlans
        }
        if kind == .swap || kind == .limitOrder {
            guard !plans.contains(where: { $0.review.kind == .send || $0.review.recipient != nil }) else {
                throw CompositionError.sendInsideTrade
            }
        }
        var lines = lead
        for (index, plan) in plans.enumerated() {
            for line in plan.review.lines where line.verbatim || !labels.contains(line.label) {
                lines.append(PlanReview.Line(
                    stepPrefix ? kitText("Etapa \(index + 1) · \(line.label)") : line.label, line.value, verbatim: line.verbatim, role: line.role
                ))
            }
        }
        var warnings: [PlanReview.Warning] = []
        for warning in plans.flatMap(\.review.warnings) where !warnings.contains(warning) { warnings.append(warning) }
        let transactions = plans.flatMap(\.transactions)
        let review = PlanReview(
            kind: kind, title: title, lines: lines, warnings: warnings, transactionCount: transactions.count,
            outgoing: outgoing, incomingMinimum: incomingMinimum, beneficiary: beneficiary
        )
        return SigningPlan(
            walletID: first.walletID, chain: first.chain, review: review, transactions: transactions,
            createdAt: plans.map(\.createdAt).min() ?? first.createdAt
        )
    }
}

/// O resumo que a tela de revisao mostra, montado pela validacao.
public struct PlanReview: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case send, swap, approve, limitOrder, cancelOrder, trustline, revoke, bridge
        /// Tirar da conta o contrato instalado por delegacao EIP-7702 (`EVMDelegationRevoke`).
        case removeDelegation
    }

    public struct Line: Sendable, Equatable {
        /// O que a linha e, para quem decide pela linha e nao pelo texto: o rotulo sai
        /// no idioma do aparelho, o papel nao muda.
        public enum Role: Sendable, Equatable {
            case plain
            /// O destino do envio, como entrou na transacao.
            case recipient
            /// O valor que sai na troca, conferido de novo antes de assinar.
            case sold
            /// Contrato, mint, emissor ou conta de token: diz qual e o ativo, nao para
            /// quem vai. A revisao do envio deixa de fora (pedido do dono, 14/10/2026).
            case assetReference
            /// O que a transacao deixa guardado numa conta da propria carteira: o deposito do "Preparar a Solana" (ou o que
            /// ele completa, ou "nenhum deposito novo"). A espera da fria mostra esta linha, achada pelo papel e nao pelo texto.
            case deposit
            /// Ate quando a ordem vale ("Válida até", "Expira em"): conta do relogio na hora da montagem. A remontagem calada
            /// da revisao (`keepsAcknowledgements`) deixa so ela mudar sem derrubar os aceites.
            case expiry
            /// Uma taxa da rede, com o valor na menor unidade da nativa. Na remontagem calada, a taxa que desce ou fica igual
            /// nao derruba os aceites; a que sobe derruba.
            case networkFee(BigUInt)
            /// c-221: a linha "Prazo na cadeia" de uma rota cujo contrato nao confere prazo (`TradePlanner.deadlineLine`): a
            /// troca presa na rede pode executar bem mais tarde. A fila de nonces marca a troca assim (`StuckSwaps`).
            case noOnChainDeadline
        }

        public let label: String
        public let value: String
        /// Valor que se confere caractere por caractere (endereco, tag): vai para a
        /// placa clara, em mono.
        public let verbatim: Bool
        public let role: Role

        public init(_ label: String, _ value: String, verbatim: Bool = false, role: Role = .plain) {
            self.label = label
            self.value = value
            self.verbatim = verbatim
            self.role = role
        }
    }

    public enum Warning: Sendable, Equatable {
        case firstSendToAddress
        case lookalikeAddress(known: String)
        case noDestinationTag
        case destinationIsContract
        /// O impacto no preco da troca imediata. `loss`: na faixa vermelha (a partir de 15%, `TradeImpactGap.isSevere`), quanto
        /// o dono recebe a menos que pelo preco de uma troca pequena do mesmo par, em unidades do token comprado, medido pelo
        /// motor na rota do plano (`TradeImpactGap.reviewWarning`); a tela mostra o aviso em vermelho, com a perda na moeda do
        /// dono quando tem o preco (09/12/2026). `nil` abaixo de 15%, ou quando a conta nao sai (impacto de 100%).
        case highPriceImpact(percent: Double, loss: BigUInt?)
        case unlimitedApproval
        case highFee(percentOfAmount: Double)
        case unverifiedToken(symbol: String)
        case activatesAccount(minimum: String)
        /// A ponte toca a BNB: la o USDC, o USDT e o ETH sao os da Binance (Binance-Peg),
        /// nao os da Circle nem os da Tether (revisao da ponte BNB, 14/10/2026, M1).
        case binancePeg(symbol: String)
        /// A troca vai para a fila publica da rede: um robo de sanduiche pode levar o que
        /// ficar entre a estimativa e o minimo garantido (auditoria 4, M2). O plano continua levando o fato, mas a revisao
        /// nao o mostra mais (pedido do dono, 14/12/2026; `shownInReview`).
        case publicMempool
        /// Os avisos que a revisao mostra: todos, menos o da fila publica (pedido do dono, 14/12/2026). O minimo garantido,
        /// o impacto no preco e o "abaixo do mercado" continuam na tela; nada do plano nem das recusas muda.
        public var shownInReview: Bool {
            if case .publicMempool = self { return false }
            return true
        }

        /// A cotacao nao teve com o que ser comparada: so uma fonte respondeu e o preco de
        /// referencia do mercado estava fora. O dono marcou que entende o risco (05/11/2026).
        case uncomparedPrice
        /// A troca fica abaixo do preco de referencia do mercado (acima de 5%), medido na recotacao do plano: a revisao
        /// repete o aviso do formulario (B6, revisao final de 08/12/2026). `bps`: o desvio. `loss`: acima de 15%, a perda
        /// contra a referencia em unidades do token comprado; a tela a mostra na moeda do dono quando tem o preco.
        case belowMarket(bps: Int, loss: BigUInt?)
    }

    /// Quanto de qual ativo, em unidades da rede. O ativo e o `Asset.id` da lista
    /// (`TokenRegistry`), o mesmo que a tela usa.
    public struct Movement: Sendable, Equatable {
        public let assetID: String
        public let amount: BigUInt

        public init(assetID: String, amount: BigUInt) {
            self.assetID = assetID
            self.amount = amount
        }
    }

    public let kind: Kind
    /// "Enviar 50 XRP", "Trocar 0,5 ETH por USDC".
    public let title: String
    public let lines: [Line]
    public let warnings: [Warning]
    /// Quantas transacoes o dono vai assinar neste plano.
    public let transactionCount: Int
    /// Num envio: o destino exatamente como entrou na transacao, e a tag, o memo ou o
    /// comentario que foi junto. O app confere contra o que o dono digitou antes de
    /// mostrar a revisao e de novo antes de assinar (`Address.sameRecipient`).
    public let recipient: String?
    public let recipientTag: String?
    /// O que sai da carteira: no envio, o valor enviado; na troca e na ordem, o valor
    /// vendido. Preenchido so pelo planejador, das transacoes que ele montou; o app
    /// confere contra o ativo e o valor pedidos antes de revisar e antes de assinar.
    public let outgoing: Movement?
    /// Na troca e na ordem: o minimo que entra, garantido pela transacao.
    public let incomingMinimum: Movement?
    /// Na troca e na ordem: quem recebe o que entra. Sempre a propria conta do dono.
    public let beneficiary: String?
    /// O que o dono tem de marcar antes de assinar, na caixa de aceite do app (a ordem nas duas: as duas podem executar,
    /// e ele venderia o dobro). nil: nada a marcar. A tela nao deixa assinar sem a marca.
    public let acknowledgement: String?
    /// O que pode sair no pior caso, quando e mais que `outgoing` (a ordem nas duas: as duas executam, e sai o dobro). nil:
    /// o mesmo que `outgoing`. E o valor que a camada de voz mede (`voiceOutgoing`); a conferencia do plano segue em `outgoing`.
    public let worstCaseOutgoing: Movement?

    /// O valor que a confirmacao por voz mede: o pior caso, quando houver.
    public var voiceOutgoing: Movement? { worstCaseOutgoing ?? outgoing }

    /// A revisao montada de novo em silencio (a ordem limite pouco antes de o plano vencer) ainda vale os aceites dados nesta
    /// (`shown`)? So quando nada com que o dono concordou mudou (caca de bugs de 19/12/2026): antes, qualquer diferenca
    /// derrubava os aceites, e o "Válida até", contado do relogio, mudava de minuto quase sempre. Pode mudar so:
    /// - a linha do prazo (`Line.Role.expiry`), que conta da hora da montagem, pelo mesmo prazo pedido;
    /// - uma taxa da rede (`Line.Role.networkFee`) que desceu ou ficou igual.
    /// Qualquer outra coisa (o tipo, o titulo, o valor, o minimo, o preco, o livro, o destino, a autorizacao, uma taxa que
    /// subiu, um aviso, o aceite pedido, uma linha a mais ou a menos) derruba os aceites. Igual ao iOS e ao Android.
    public func keepsAcknowledgements(of shown: PlanReview) -> Bool {
        guard kind == shown.kind, title == shown.title, warnings == shown.warnings, transactionCount == shown.transactionCount,
              recipient == shown.recipient, recipientTag == shown.recipientTag, outgoing == shown.outgoing,
              incomingMinimum == shown.incomingMinimum, beneficiary == shown.beneficiary, acknowledgement == shown.acknowledgement,
              worstCaseOutgoing == shown.worstCaseOutgoing, lines.count == shown.lines.count else { return false }
        for (new, old) in zip(lines, shown.lines) where new != old {
            guard new.label == old.label, new.verbatim == old.verbatim else { return false }
            switch (new.role, old.role) {
            case (.expiry, .expiry): continue
            case (.networkFee(let now), .networkFee(let before)) where now <= before: continue
            default: return false
            }
        }
        return true
    }

    public init(
        kind: Kind, title: String, lines: [Line], warnings: [Warning] = [], transactionCount: Int = 1,
        recipient: String? = nil, recipientTag: String? = nil,
        outgoing: Movement? = nil, incomingMinimum: Movement? = nil, beneficiary: String? = nil, acknowledgement: String? = nil,
        worstCaseOutgoing: Movement? = nil
    ) {
        self.acknowledgement = acknowledgement
        self.worstCaseOutgoing = worstCaseOutgoing
        self.kind = kind
        self.title = title
        self.lines = lines
        self.warnings = warnings
        self.transactionCount = transactionCount
        self.recipient = recipient
        self.recipientTag = recipientTag
        self.outgoing = outgoing
        self.incomingMinimum = incomingMinimum
        self.beneficiary = beneficiary
    }
}
