import EscaliburChains
import EscaliburCore
import Foundation

// "Refazer quando vencer" em qualquer livro (pedido do dono, 29/11/2026): a ordem so na CoW, so na 1inch e nas duas. O
// registro e o mesmo no iOS e no Android (`LimitRenewal`); o que sobra para refazer e decidido pela rede, nunca so por uma API.

/// Uma ordem limite que o dono pediu para refazer quando vencer. Sem servidor, e com a chave so no aparelho, nada refaz a
/// ordem sozinho: quem assina e o dono. O app guarda os dados da ordem nos metadados cifrados (rede, ativos, valor, preco e
/// prazo; nada de segredo), avisa quando o prazo acaba e, na abertura seguinte, pergunta se refaz.
public struct LimitRenewal: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// O id que o envio devolveu primeiro: o UID da CoW (so na CoW e nas duas), o hash da ordem da 1inch (so na 1inch).
    public let orderID: String
    public let walletID: UUID
    public let chainID: String
    public let sellAssetID: String
    public let buyAssetID: String
    public let amountIn: BigUInt
    public let minimumOut: BigUInt
    public let validFor: TimeInterval
    public let expiresAt: Date
    /// Onde a ordem estava. nil: a CoW (os registros de antes deste campo).
    public var venue: LimitOrderVenue?
    /// Nas duas: o hash da ordem irma na 1inch.
    public var oneInchHash: String?
    /// Na 1inch (so nela ou nas duas): a faixa do invalidador da ordem, onde a rede diz se ela foi preenchida ou cancelada.
    public var oneInchSlot: UInt64?
    /// A edicao ou a renovacao em curso (M4 partes 2 e 3, 08/12/2026): este registro e a ORDEM NOVA a criar (rede, ativos,
    /// valor, minimo, prazo e livro), e `replacement` e a antiga cujo cancelamento ja saiu. Gravado ao enviar o
    /// cancelamento; sai quando a nova sai ou o dono desiste. Nunca vira ordem sozinho: ao abrir o app, o motor le a prova
    /// (`CancellationWait.replacementState`) e, provada, a tela pergunta e abre a revisao na etapa 2. `nil` no registro de
    /// "refazer quando vencer" de sempre.
    public var replacement: Replacement?

    /// A ordem antiga de uma edicao ou renovacao em curso, e o que a prova do cancelamento precisa. Nada de segredo, e nada
    /// alem do que a lista cifrada ja guarda das ordens (ids, faixa, transacoes de cancelamento e o bloco base).
    public struct Replacement: Codable, Equatable, Hashable, Sendable {
        public let oldOrderID: String
        public let oldVenue: LimitOrderVenue
        public var cowCancelTx: String?
        public var cowCancelBase: CoWCancelBase?
        public var oneInchHash: String?
        public var oneInchSlot: UInt64?
        public var oneInchCancelTx: String?
        public var oneInchCancelBase: OneInchCancelBase?
        /// O que a lista mostrava como ja vendido da antiga quando o dono abriu a edicao: a prova exige nao passar disto.
        public let shownSold: BigUInt
        public let savedAt: Date
        /// A antiga tinha "refazer quando vencer": a nova herda (fase B do "Renovar todas"). Opcional: o registro de antes le nil.
        public var renewLimit: Bool?
        /// O id da ordem NOVA (UID da CoW e, ou, hash da 1inch), anotado quando a etapa 2 a envia (fecho de 08/12/2026, M3).
        /// Com ele, a nova ja saiu: o registro sai sem pergunta. Opcional: o registro de antes le nil.
        public var newOrderIDs: [String]?
        /// As ordens novas de OUTRAS trocas da mesma carteira, criadas enquanto este registro existia: nunca servem de prova
        /// de que a nova deste saiu (no "Renovar todas" com duas ordens iguais, a nova da primeira nao e a da segunda).
        public var foreignOrderIDs: [String]?
        /// Os ids da ordem NOVA que a etapa 2 tentou enviar (revisao final de 08/12/2026, M1 das ordens), anotados ANTES do
        /// envio, do plano assinado (`LimitRenewal.plannedOrderIDs`): o UID da CoW e, ou, o hash da 1inch. O app que fecha
        /// entre o envio e a resposta (ou a resposta incerta) deixava o registro sem id, e a retomada perguntava de novo
        /// "Criar a ordem nova?" com a primeira ja criada: a ordem saia em dobro. Com eles, a retomada pergunta a REDE
        /// pelo id (`LimitReplacements.settle`). Sai na recusa firme. Opcional: o registro de antes le nil.
        public var attemptedOrderIDs: [String]?
        /// "Renovar todas" na quente (14/12/2026, pedido do dono): a antiga da CoW foi cancelada FORA DA CADEIA (a assinatura
        /// `OrderCancellations` de todo o lote), aceita pela CoW nesta hora. Sem transacao nem base: a prova e outra
        /// (`requireCoWCancelledOffchain`), e nunca e lida como `invalidateOrder`. Opcional: o registro de antes le nil.
        public var cowCancelOffchainAt: Date?
        /// "Renovar todas" em lote (14/12/2026): a antiga da CoW deste registro sai no cancelamento fora da cadeia do lote. Gravado
        /// ANTES de a assinatura ir a CoW: sem a hora do aceite (o app morreu no meio, ou a resposta nao veio certa), a retomada
        /// pergunta a API pela ordem e so anota a hora quando a API a mostra cancelada; aberta, o registro sai (a antiga continua).
        /// Opcional: o registro de antes le nil.
        public var cowOffchainBatch: Bool?
        /// "Renovar todas" em lote (14/12/2026): a ordem nova e a gemea da ordem que FICA no outro livro (o id dela: o UID da CoW
        /// quando a nova vai a 1inch, o hash da 1inch quando a nova vai a CoW), com o prazo exato dela. Sem isto, a retomada
        /// criaria uma ordem com outro prazo, que nao e gemea. Opcional: o registro de antes le nil.
        public var twinOf: String?
        /// Pentest de 15/12/2026, I3: "Renovar todas": a hora de onde o prazo (`validFor`) da ordem nova conta, a mesma de toda
        /// a rodada. Opcional: o registro de antes le nil (o prazo conta da montagem, como antes).
        public var deadlineBase: Date?
        /// "Renovar todas" em lote (correcao D de 14/12/2026): a hora do ULTIMO envio do cancelamento fora da cadeia desta antiga
        /// da CoW, gravada ANTES do envio (a gravacao que o precede; o reenvio por `prepareCoWCancel` grava de novo, so para
        /// frente). A folga de "a CoW ainda mostra aberta" (`RenewBatchDriver.offchainMarkerGrace`) conta daqui, nunca de
        /// `savedAt`: o dono pode ficar minutos na revisao, e a folga contada do plano tirava o registro na hora, com a antiga
        /// cancelada e a API atrasada. nil: a mensagem desta antiga nunca saiu. Opcional: o registro de antes le nil.
        public var cowCancelSentAt: Date?
        /// A primeira leitura da API com a antiga ABERTA num registro marcado sem `cowCancelSentAt` (a mensagem nunca saiu): a
        /// folga desse registro conta daqui (correcao D). Nunca e prova de envio. Opcional: o registro de antes le nil.
        public var cowOpenSeenAt: Date?
        /// A hora da ultima gravacao dos ids tentados (`attemptedOrderIDs`) pelo lote (correcao G de 14/12/2026): o reenvio de
        /// uma ordem nova ja tentada so sai depois de `RenewBatchDriver.presenceAfterAttempt` disto e de duas leituras de
        /// presenca espacadas. Opcional: o registro de antes le nil.
        public var attemptedAt: Date?
        /// Pentest de 15/12/2026, A8: o registro foi gravado pelo "Renovar todas" em lote. Ele so sai pelos ids tentados ou
        /// enviados (`attemptedOrderIDs`, `newOrderIDs`), nunca pela ordem aberta parecida (`alreadyCreated`): no lote, outra
        /// linha igual cria uma ordem que passaria por esta. Opcional: o registro de antes le nil.
        public var batch: Bool?
        /// Pentest de 15/12/2026, A1: quem anotou a ULTIMA tentativa (`notingAttempt`): o envio do lote grava o dele e, logo
        /// antes de enviar, confere que ainda e o dele. Outra tela (o lote de novo, ou a pergunta de uma ordem so, que grava
        /// nil) que anotou depois leva a ordem; este envio nao sai. Opcional: o registro de antes le nil.
        public var attemptedBy: String?
        /// Pentest de 15/12/2026, N4: o lote grava `false` junto com o registro que tem uma transacao de cancelamento da 1inch, e
        /// so passa a `true` numa gravacao propria logo ANTES de transmitir aquela transacao. `false` depois de uma folga curta
        /// (`CancellationWait.neverBroadcastAfter`) com a transacao sem resposta da rede: o cancelamento nunca saiu do aparelho
        /// (o app morreu, travou ou a transmissao parou antes dele), e o registro sai logo, sem esperar as 24 h. nil: o registro
        /// de uma ordem so, ou o de antes deste campo (vale a regra de sempre).
        public var cancelBroadcast: Bool?
        /// Pentest de 15/12/2026, N4: a hora em que o lote gravou o registro (a folga do "nunca transmitido" conta daqui; o
        /// `savedAt` e a hora do plano, que pode ser minutos antes). Opcional: o registro de antes le nil.
        public var cancelSavedAt: Date?
        /// Auditoria 7 de 18/12/2026, LOW-1: a hora da PRIMEIRA leitura `.unknown` da presenca da ordem nova (`orderPresence`)
        /// para a tentativa ATUAL (`attemptedOrderIDs`). Sai (nil) sempre que a tentativa muda (`notingAttempt`,
        /// `clearingAttempt`) e quando a rede responde (`.exists`, `.absent`). O "Desistir" da troca presa conta o dia de
        /// silencio daqui, nunca de `attemptedAt`: uma so leitura sem rede um dia depois nao e um dia sem resposta.
        /// Opcional: o registro de antes le nil.
        public var presenceUnknownSince: Date?

        public init(oldOrderID: String, oldVenue: LimitOrderVenue, cowCancelTx: String? = nil, cowCancelBase: CoWCancelBase? = nil,
                    oneInchHash: String? = nil, oneInchSlot: UInt64? = nil, oneInchCancelTx: String? = nil,
                    oneInchCancelBase: OneInchCancelBase? = nil, shownSold: BigUInt, savedAt: Date = .now,
                    presenceUnknownSince: Date? = nil) {
            self.oldOrderID = oldOrderID
            self.oldVenue = oldVenue
            self.cowCancelTx = cowCancelTx
            self.cowCancelBase = cowCancelBase
            self.oneInchHash = oneInchHash
            self.oneInchSlot = oneInchSlot
            self.oneInchCancelTx = oneInchCancelTx
            self.oneInchCancelBase = oneInchCancelBase
            self.shownSold = shownSold
            self.savedAt = savedAt
            self.presenceUnknownSince = presenceUnknownSince
        }

        public func hash(into hasher: inout Hasher) { hasher.combine(oldOrderID) }

        /// LOW-1: a presenca da ordem nova da tentativa atual esta sem resposta ha mais de `interval`, contado da primeira
        /// leitura `.unknown` (`presenceUnknownSince`). Uma hora no futuro (relogio que voltou) conta como agora: false.
        public func presenceUnknown(longerThan interval: TimeInterval, now: Date) -> Bool {
            guard let since = presenceUnknownSince else { return false }
            return now.timeIntervalSince(min(since, now)) > interval
        }

        /// A referencia do cancelamento da CoW, para a prova (`requireCoWCancelled`). O fora da cadeia (`cowCancelOffchainAt`)
        /// so sem transacao na rede: os dois juntos sao um registro que nao fecha, e nada se prova (nil).
        public var cowCancel: CoWCancelReference? {
            guard oldVenue != .oneInch, let uid = Hex.decode(oldOrderID), uid.count == CoWProtocol.uidLength else { return nil }
            if let accepted = cowCancelOffchainAt {
                guard cowCancelTx == nil, cowCancelBase == nil else { return nil }
                return CoWCancelReference(offchainUID: uid, acceptedAt: accepted)
            }
            guard let transaction = cowCancelTx else { return nil }
            return CoWCancelReference(uid: uid, transaction: transaction, base: cowCancelBase)
        }

        /// A referencia do cancelamento da 1inch (a antiga so da 1inch, ou a irma de uma dupla).
        public var oneInchCancel: OneInchCancelReference? {
            let hashText = oldVenue == .oneInch ? oldOrderID : oneInchHash
            guard let hashText, let hash = Hex.decode(hashText), hash.count == 32, let transaction = oneInchCancelTx else { return nil }
            return OneInchCancelReference(orderHash: hash, transaction: transaction, base: oneInchCancelBase)
        }
    }

    /// O prefixo do id do registro de uma edicao em curso: nunca colide com o de "refazer quando vencer" da mesma ordem.
    public static let replacementPrefix = "edicao:"
    public var isReplacement: Bool { replacement != nil }

    public var id: String { orderID }
    /// Quanto depois do prazo o registro que a rede nunca consegue responder e aposentado (`TradeEngine.renewalLeft`).
    public static let retirement: TimeInterval = 30 * 86_400
    /// O livro, com o registro antigo na CoW.
    public var book: LimitOrderVenue { venue ?? .cow }

    public init(orderID: String, walletID: UUID, chainID: String, sellAssetID: String, buyAssetID: String, amountIn: BigUInt,
                minimumOut: BigUInt, validFor: TimeInterval, expiresAt: Date, venue: LimitOrderVenue? = nil, oneInchHash: String? = nil,
                oneInchSlot: UInt64? = nil) {
        self.orderID = orderID
        self.walletID = walletID
        self.chainID = chainID
        self.sellAssetID = sellAssetID
        self.buyAssetID = buyAssetID
        self.amountIn = amountIn
        self.minimumOut = minimumOut
        self.validFor = validFor
        self.expiresAt = expiresAt
        self.venue = venue
        self.oneInchHash = oneInchHash
        self.oneInchSlot = oneInchSlot
    }

    /// O registro desta ordem, do plano enviado e dos ids que o motor devolveu (`submit`). O livro sai do que foi assinado:
    /// a ordem nas duas cuja parte da 1inch foi recusada ou ficou sem resposta certa (o envio devolve so o UID da CoW)
    /// continua registrada como nas duas, com o hash e a faixa da 1inch tirados do plano. Ela ja foi assinada e vale no
    /// contrato ate o prazo, fora do livro: como so da CoW, o refazer nao leria a faixa dela e refaria por cima de uma ordem
    /// que pode ter executado (pentest final de 07/12/2026). O prazo vem da propria ordem: o `validTo` da CoW (os 4 ultimos bytes do UID de 56 bytes), a expiracao gravada nos traits da 1inch; o hash de 32
    /// bytes da 1inch nunca e lido como UID. nil quando nada confere.
    public init?(plan: SigningPlan?, ids: [String], request: LimitOrderRequest) {
        guard let first = ids.first else { return nil }
        let validFor = request.validFor ?? CoWProtocol.untilCancelledValidity
        func make(_ expiresAt: Date, venue: LimitOrderVenue?, hash: String?, slot: UInt64?) -> LimitRenewal {
            LimitRenewal(orderID: first, walletID: request.walletID, chainID: request.chain.id, sellAssetID: request.sell.id,
                         buyAssetID: request.buy.id, amountIn: request.amountIn, minimumOut: request.minimumOut, validFor: validFor,
                         expiresAt: expiresAt, venue: venue, oneInchHash: hash, oneInchSlot: slot)
        }
        let cowValidTo = Self.cowValidTo(first)
        if let oneInch = plan.flatMap(Self.oneInchOrder) {
            // O plano tem a mensagem da 1inch e o primeiro id e um UID da CoW: nas duas, tenha a 1inch aceitado ou nao.
            if let cowValidTo {
                self = make(Date(timeIntervalSince1970: TimeInterval(cowValidTo)), venue: .both, hash: oneInch.hash, slot: oneInch.slot)
                return
            }
            guard first.lowercased() == oneInch.hash else { return nil }
            self = make(Date(timeIntervalSince1970: TimeInterval(oneInch.expiration)), venue: .oneInch, hash: nil, slot: oneInch.slot)
            return
        }
        guard let cowValidTo else { return nil }
        self = make(Date(timeIntervalSince1970: TimeInterval(cowValidTo)), venue: nil, hash: nil, slot: nil)
    }

    /// Os ids da ordem que este plano cria, tirados do que foi assinado e antes de qualquer envio: o UID da CoW (o digesto
    /// EIP-712 da ordem, o dono e o `validTo`, `GPv2Order.packOrderUidParams`) e o hash da ordem da 1inch (o digesto dela),
    /// nesta ordem, como o `submit` os devolve. Hex minusculo com `0x`. Vazio no plano sem ordem assinada.
    public static func plannedOrderIDs(_ plan: SigningPlan) -> [String] {
        var cow: String?
        var oneInch: String?
        for case let message as EIP712ValidatedMessage in plan.transactions {
            switch message.typedData.domain["name"] {
            case .string(CoWProtocol.domainName)?:
                let validTo: UInt32?
                switch message.typedData.message["validTo"] {
                case .string(let text)?, .number(let text)?: validTo = UInt32(text)
                default: validTo = nil
                }
                guard let validTo, message.digest.count == 32 else { continue }
                let uid = message.digest + message.account.address.bytes + withUnsafeBytes(of: validTo.bigEndian) { Array($0) }
                cow = Hex.encode(uid, prefix: true).lowercased()
            case .string(OneInchProtocol.domainName)?:
                oneInch = Hex.encode(message.digest, prefix: true).lowercased()
            default: continue
            }
        }
        return [cow, oneInch].compactMap { $0 }
    }

    /// Se a etapa 2 de uma edicao precisa dos ids da ordem nova antes do envio (auditoria de 17/12/2026, item 1): so o plano
    /// de rede EVM com uma ordem assinada por EIP-712 (a CoW, a 1inch) carrega o id dela. A oferta do XRP Ledger e a ordem da
    /// Stellar so ganham id ao entrar na rede: nada a anotar antes, e a etapa 2 sai sem a trava (antes era recusada sempre).
    public static func attemptIDsRequired(_ plan: SigningPlan) -> Bool {
        plan.chain.family == .evm && plan.transactions.contains { $0 is EIP712ValidatedMessage }
    }

    /// Auditoria de 17/12/2026, M2: os ids da tentativa da etapa 2, com as transacoes ja assinadas (antes do envio). Na EVM, os
    /// da ordem EIP-712 (`plannedOrderIDs`). No XRP Ledger e na Stellar a oferta so ganha id na rede, mas o hash da transacao
    /// que a cria e sabido antes do envio: o id da tentativa e o dessa transacao, com o limite de tempo dela
    /// (`LimitAttemptTransaction`: o `LastLedgerSequence` no XRP Ledger, o `maxTime` na Stellar), de onde a retomada prova que
    /// ela entrou (`.exists`) ou que nao entra mais (`.absent`), pelo `TradeEngine.orderPresence` de cada rede. Vazio: o plano
    /// nao e de ordem nessas redes, ou as assinadas nao conferem com ele.
    public static func attemptIDs(plan: SigningPlan, signed: [SignedTransaction]) -> [String] {
        if plan.transactions.contains(where: { $0 is EIP712ValidatedMessage }) { return plannedOrderIDs(plan) }
        if plan.chain.id == Chain.xrpl.id {
            guard signed.count == plan.transactions.count,
                  let index = plan.transactions.lastIndex(where: { transaction in
                      guard let xrpl = transaction as? XRPLTransaction, case .offerCreate = xrpl.body else { return false }
                      return true
                  }),
                  let offer = plan.transactions[index] as? XRPLTransaction,
                  // F5 (18/12/2026): com o `Sequence` da conta, para a prova de ausencia sem historico. As transacoes do app nunca
                  // usam Ticket (`XRPLTransaction` sempre grava `Sequence` maior que zero, e nao tem o campo `TicketSequence`).
                  let attempt = LimitAttemptTransaction(chainID: Chain.xrpl.id, hash: signed[index].id, bound: UInt64(offer.lastLedgerSequence),
                                                        sequence: offer.sequence)
            else { return [] }
            return [attempt.id]
        }
        if plan.chain.id == Chain.stellar.id {
            guard plan.transactions.count == 1, let planned = plan.transactions.first as? StellarTransaction,
                  let maxTime = planned.tx.timeBounds?.maxTime, maxTime != 0,
                  signed.count <= 1, signed.allSatisfy({ $0.id.lowercased() == Hex.encode(planned.hash).lowercased() }),
                  let attempt = LimitAttemptTransaction(chainID: Chain.stellar.id, hash: Hex.encode(planned.hash), bound: maxTime)
            else { return [] }
            return [attempt.id]
        }
        return []
    }

    /// M2: se a etapa 2 deste plano de ordem tem de anotar os ids da tentativa antes do envio (`attemptIDs(plan:signed:)`): na
    /// EVM com a ordem EIP-712, e sempre no XRP Ledger e na Stellar. Exigida e vazia, nada sai (nao ha como provar depois).
    public static func attemptIDsRequired(_ plan: SigningPlan, signed: [SignedTransaction]) -> Bool {
        attemptIDsRequired(plan) || plan.chain.id == Chain.xrpl.id || plan.chain.id == Chain.stellar.id
    }

    /// O `validTo` de um UID da CoW (56 bytes, hex com `0x`). Outro tamanho, nil.
    static func cowValidTo(_ id: String) -> UInt32? {
        guard id.hasPrefix("0x"), let uid = Hex.decode(id), uid.count == CoWProtocol.uidLength else { return nil }
        return CoWProtocol.validTo(ofUID: uid)
    }

    /// A ordem da 1inch do plano (a mensagem EIP-712 do dominio da 1inch): o hash, a faixa e a expiracao, dos traits assinados.
    static func oneInchOrder(_ plan: SigningPlan) -> (hash: String, slot: UInt64, expiration: UInt64)? {
        for case let message as EIP712ValidatedMessage in plan.transactions {
            guard message.typedData.domain["name"] == .string(OneInchProtocol.domainName) else { continue }
            let traits: BigUInt?
            switch message.typedData.message["makerTraits"] {
            case .string(let text)?, .number(let text)?: traits = BigUInt(decimal: text)
            default: traits = nil
            }
            guard let traits else { return nil }
            return (Hex.encode(message.digest, prefix: true).lowercased(), OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: traits)),
                    OneInchProtocol.expiration(ofTraits: traits))
        }
        return nil
    }
}

/// Editar uma ordem aberta mudando so o "Refazer quando vencer" (pedido do dono, 09/12/2026): o interruptor nao faz parte da
/// ordem assinada, e cancelar para criar a mesma ordem cobrava a taxa da rede e pedia assinatura por nada. Quando a tela pede
/// exatamente a ordem aberta e so o interruptor mudou, o app grava (ou tira) o registro de refazer DESTA ordem, no formato de
/// sempre, sem rede, sem taxa e sem assinatura. Mais tarde, a renovacao passa pela revisao de sempre, com Face ID, PIN ou a
/// Cold. A mesma regra no iOS e no Android.
///
/// Em todo livro que a renovacao refaz (10/12/2026): so na CoW, so na 1inch e as gemeas nas duas. O registro e campo por campo
/// o que o envio grava quando a mesma ordem nasce com o interruptor ligado (`LimitRenewal(plan:ids:request:)`): na CoW, o UID e
/// o `validTo` dele, sem livro; so na 1inch, o hash da ordem, o livro, a faixa e a expiracao, do registro local dela
/// (`OneInchOrderRecord`); nas duas, o UID da CoW, o livro, o hash e a faixa da gemea e o `validTo` da CoW, dos registros das
/// gemeas (`DualLimitTwin`) e da ordem da 1inch. A edicao de valor, preco ou prazo continua so da ordem so da CoW: na da
/// 1inch e nas gemeas, o Editar muda so o interruptor (`onlyRenew`).
public enum LimitRenewOnlyEdit {
    public enum Change: Equatable, Sendable {
        /// Ligar: o registro da ordem aberta.
        case turnOn(LimitRenewal)
        /// Desligar: tirar o registro desta ordem (pelo id dela: o UID da CoW, nas duas tambem; o hash, so na 1inch).
        case turnOff(orderID: String)
    }

    /// A mudanca, ou nil quando a edicao segue como sempre (cancelar e criar; na da 1inch e nas gemeas, nada). Tudo tem de ser
    /// exatamente o da ordem aberta, pelos termos dela (os valores em unidades da rede, nunca o texto arredondado da tela):
    /// - o interruptor mudou (`renew` diferente de `wasRenewing`);
    /// - a mesma rede, e uma rede com refazer (`CoWProtocol.supports`, o `LimitRenewalCenter.supports`; na da 1inch e nas
    ///   duas, tambem `OneInchProtocol.supports`);
    /// - o mesmo livro: o pedido no livro da ordem (`venue(of:sibling:)`); mudou o livro, e outra ordem;
    /// - vista pelo livro (`sources > 0`) e nao recusada por ele;
    /// - o mesmo par (os `Asset.id`);
    /// - nada vendido ainda (`totalSell == remainingSell`: o registro guarda o valor inteiro e o minimo da ordem, e a
    ///   renovacao desconta o que a rede diz vendido), o mesmo valor e exatamente o mesmo minimo;
    /// - o prazo que a tela mostrou ao abrir a edicao (`shownValidFor`): o dono nao mexeu nele. A ordem continua com o prazo
    ///   dela; o registro guarda o prazo da propria ordem e este prazo para a ordem refeita;
    /// - desta conta e com o prazo da ordem: o dono e o `validTo` escritos no UID da CoW; na da 1inch, o registro local dela
    ///   (o dono, a faixa, a expiracao, os valores, sem cancelamento enviado, o hash refeito e a forma da Escalibur);
    /// - so na CoW: sem irma na 1inch e sem marca de gemea;
    /// - so na 1inch: sem irma e sem marca de gemea, sem registro de gemeas com este hash, e com o registro local dela;
    /// - nas duas (`sibling`, a da 1inch da mesma linha): as duas abertas sem execucao (`bothOpen` nas duas e no registro
    ///   das gemeas, nenhuma executada, fechada, cancelada ou com cancelamento enviado), ligadas uma a outra nos dois sentidos,
    ///   com os mesmos termos e o mesmo prazo, e o registro das gemeas e o da ordem da 1inch desta carteira e desta conta.
    /// Qualquer duvida (o estado do par sem prova, um registro que falta), nil. Desligar so tira o registro. Ligar exige um
    /// prazo (a ordem "ate cancelar" nao vence).
    public static func change(order: OpenOrder, request: LimitOrderRequest, shownValidFor: TimeInterval?, wasRenewing: Bool,
                              renew: Bool, sibling: OpenOrder? = nil, twins: [DualLimitTwin] = [],
                              oneInchRecords: [OneInchOrderRecord] = []) -> Change? {
        guard renew != wasRenewing else { return nil }
        guard CoWProtocol.supports(request.chain), order.chain.id == request.chain.id else { return nil }
        guard order.sources > 0, !order.refusedByBook else { return nil }
        guard order.sellAssetID == request.sell.id, order.buyAssetID == request.buy.id else { return nil }
        guard let total = order.totalSell, total == order.remainingSell, !order.remainingSell.isZero,
              request.amountIn == order.remainingSell, request.minimumOut == order.minimumBuy else { return nil }
        guard request.validFor == shownValidFor else { return nil }
        guard let account = try? EVMAddress(request.account.address), let expires = order.expiresAt else { return nil }
        let target: Target?
        switch (order.venue, sibling) {
        case (.cow, nil):
            target = cowOnly(order, account: account, expires: expires)
        case (.cow, let sibling?):
            target = pair(cow: order, oneInch: sibling, request: request, account: account, expires: expires, twins: twins,
                          records: oneInchRecords)
        case (.oneInch, nil):
            target = oneInchOnly(order, request: request, account: account, expires: expires, twins: twins, records: oneInchRecords)
        default:
            target = nil
        }
        guard let target, request.venue == target.venue else { return nil }
        if target.venue != .cow { guard OneInchProtocol.supports(request.chain) else { return nil } }
        guard renew else { return .turnOff(orderID: target.orderID) }
        guard let validFor = request.validFor else { return nil }
        if target.venue == .cow {
            // O registro da ordem so da CoW e o do envio sem plano (a lista da fria): o UID basta.
            guard let record = LimitRenewal(plan: nil, ids: [target.orderID], request: request), record.orderID == target.orderID,
                  record.book == .cow, record.expiresAt == target.expiresAt else { return nil }
            return .turnOn(record)
        }
        return .turnOn(LimitRenewal(orderID: target.orderID, walletID: request.walletID, chainID: request.chain.id,
                                    sellAssetID: request.sell.id, buyAssetID: request.buy.id, amountIn: request.amountIn,
                                    minimumOut: request.minimumOut, validFor: validFor, expiresAt: target.expiresAt,
                                    venue: target.venue, oneInchHash: target.oneInchHash, oneInchSlot: target.oneInchSlot))
    }

    /// O livro da ordem aberta, o que a tela de editar mostra e pede (o seletor de livro nao aparece na edicao): nas duas
    /// quando a linha traz a irma da 1inch; senao, o da propria ordem.
    public static func venue(of order: OpenOrder, sibling: OpenOrder?) -> LimitOrderVenue {
        sibling != nil && order.venue == .cow ? .both : order.venue
    }

    /// A ordem que o Editar abre so para o "Refazer quando vencer": a da 1inch e a de um par nas duas. Editar valor, preco ou
    /// prazo substitui so uma ordem so da CoW (a revisao cancela uma ordem e cria outra na CoW): nelas, o botao fica no
    /// "Salvar", apagado ate o interruptor mudar, e a tela diz como mudar o resto (`onlyRenewNote`).
    public static func onlyRenew(_ order: OpenOrder, sibling: OpenOrder?) -> Bool {
        order.venue == .oneInch || order.siblingID != nil || sibling != nil
    }

    /// O Editar aparece para a da 1inch e para as gemeas so quando o interruptor desta ordem pode ser gravado: as mesmas
    /// regras de `change`, com os termos da propria ordem. Fora disso, a linha fica como sempre (so o cancelar).
    public static func offersEdit(order: OpenOrder, sibling: OpenOrder?, walletID: UUID, account: DerivedAccount, sell: Asset,
                                  buy: Asset, twins: [DualLimitTwin], oneInchRecords: [OneInchOrderRecord]) -> Bool {
        guard onlyRenew(order, sibling: sibling) else { return false }
        let request = LimitOrderRequest(walletID: walletID, chain: order.chain, account: account, sell: sell, buy: buy,
                                        amountIn: order.remainingSell, minimumOut: order.minimumBuy, validFor: 86_400,
                                        venue: venue(of: order, sibling: sibling))
        return change(order: order, request: request, shownValidFor: 86_400, wasRenewing: false, renew: true, sibling: sibling,
                      twins: twins, oneInchRecords: oneInchRecords) != nil
    }

    /// A nota da tela de editar (no lugar de "Mude o que quiser") e do detalhe da ordem, na da 1inch e nas gemeas.
    public static let onlyRenewNote = kitText("Nesta ordem, Editar muda só o Refazer quando vencer, sem cancelar nem assinar nada. Para mudar valor, preço ou prazo, cancele a ordem e crie de novo.")

    /// O que o registro leva de cada livro.
    struct Target {
        let venue: LimitOrderVenue
        let orderID: String
        let expiresAt: Date
        var oneInchHash: String?
        var oneInchSlot: UInt64?
    }

    /// O dono e o `validTo` do UID da CoW, com o prazo da ordem.
    static func cowUID(_ id: String, account: EVMAddress, expires: Date) -> UInt32? {
        guard id.hasPrefix("0x"), let uid = Hex.decode(id), uid.count == CoWProtocol.uidLength,
              let owner = CoWProtocol.owner(ofUID: uid), owner == account, let validTo = CoWProtocol.validTo(ofUID: uid),
              expires.timeIntervalSince1970 == TimeInterval(validTo) else { return nil }
        return validTo
    }

    static func cowOnly(_ order: OpenOrder, account: EVMAddress, expires: Date) -> Target? {
        guard order.siblingID == nil, order.twin == nil, let validTo = cowUID(order.id, account: account, expires: expires) else { return nil }
        return Target(venue: .cow, orderID: order.id, expiresAt: Date(timeIntervalSince1970: TimeInterval(validTo)))
    }

    /// O registro local da ordem da 1inch: desta carteira, desta rede e desta conta, com os termos da ordem, sem cancelamento
    /// enviado, o hash refeito e a forma da Escalibur (`checkSolo`).
    static func oneInchRecord(hash: String, request: LimitOrderRequest, account: EVMAddress, validTo: UInt32,
                              records: [OneInchOrderRecord]) -> OneInchOrderRecord? {
        let matching = records.filter { $0.orderHash.lowercased() == hash.lowercased() }
        guard matching.count == 1, let record = matching.first, record.walletID == request.walletID,
              record.chainID == request.chain.id, record.maker == account, record.validTo == validTo,
              record.makingAmount == request.amountIn, record.takingAmount == request.minimumOut, record.cancelTx == nil,
              let order = record.order, (try? order.checkSolo(owner: account)) != nil else { return nil }
        return record
    }

    static func oneInchOnly(_ order: OpenOrder, request: LimitOrderRequest, account: EVMAddress, expires: Date,
                            twins: [DualLimitTwin], records: [OneInchOrderRecord]) -> Target? {
        let hash = order.id.lowercased()
        guard order.siblingID == nil, order.twin == nil, hash.hasPrefix("0x"), Hex.decode(hash)?.count == 32,
              !twins.contains(where: { $0.oneInchHash.lowercased() == hash }),
              expires.timeIntervalSince1970 >= 0, expires.timeIntervalSince1970 <= TimeInterval(UInt32.max) else { return nil }
        let validTo = UInt32(expires.timeIntervalSince1970)
        guard TimeInterval(validTo) == expires.timeIntervalSince1970,
              let record = oneInchRecord(hash: hash, request: request, account: account, validTo: validTo, records: records),
              record.cowUID == nil else { return nil }
        return Target(venue: .oneInch, orderID: record.orderHash, expiresAt: Date(timeIntervalSince1970: TimeInterval(record.validTo)),
                      oneInchSlot: record.slot)
    }

    static func pair(cow: OpenOrder, oneInch: OpenOrder, request: LimitOrderRequest, account: EVMAddress, expires: Date,
                     twins: [DualLimitTwin], records: [OneInchOrderRecord]) -> Target? {
        let uid = cow.id.lowercased(), hash = oneInch.id.lowercased()
        // As duas ordens da linha: abertas sem execucao, ligadas uma a outra, com os mesmos termos e o mesmo prazo.
        guard cow.twin == .bothOpen, oneInch.twin == .bothOpen, oneInch.venue == .oneInch, cow.siblingID?.lowercased() == hash,
              oneInch.siblingID?.lowercased() == uid, oneInch.chain.id == cow.chain.id, oneInch.sources > 0, !oneInch.refusedByBook,
              oneInch.sellAssetID == cow.sellAssetID, oneInch.buyAssetID == cow.buyAssetID,
              oneInch.totalSell == oneInch.remainingSell, oneInch.remainingSell == cow.remainingSell,
              oneInch.minimumBuy == cow.minimumBuy, oneInch.expiresAt == expires,
              let validTo = cowUID(cow.id, account: account, expires: expires) else { return nil }
        // O registro das gemeas: um so, desta carteira e desta conta, sem nada executado, fechado, cancelado ou com
        // cancelamento enviado (o estado sem prova, como "conferindo se executou antes", nunca passa).
        let matching = twins.filter { $0.cowUID.lowercased() == uid }
        guard matching.count == 1, let twin = matching.first, twin.oneInchHash.lowercased() == hash, twin.walletID == request.walletID,
              twin.chainID == request.chain.id, twin.owner == account, twin.validTo == validTo,
              twin.sellAssetID == request.sell.id, twin.buyAssetID == request.buy.id, twin.sellAmount == request.amountIn,
              twin.minimumBuy == request.minimumOut, twin.mark == .bothOpen, !twin.oneInchFilled, !twin.oneInchClosed,
              twin.cowFilledAmount.isZero, !twin.cowCancelledOnChain, twin.bothFilledAt == nil, twin.oneInchCancelTx == nil,
              twin.cowCancelTx == nil, twin.oneInchEndedUnknown != true, twin.oneInchEndedElsewhere != true,
              twin.cowFilledBeforeCancel != true else { return nil }
        // O registro da ordem da 1inch: a mesma faixa, o mesmo prazo e a mesma gemea na CoW. A ordem que ja estava so na 1inch e
        // ganhou a gemea na CoW depois (`LimitTwinOffer`) segue com o registro de quando nasceu, sem UID: quem as liga e o
        // registro das gemeas, ja conferido acima (o unico com este UID, com este hash).
        guard let record = oneInchRecord(hash: hash, request: request, account: account, validTo: validTo, records: records),
              record.slot == twin.oneInchSlot, record.cowUID.map({ $0.lowercased() == uid }) ?? true else { return nil }
        return Target(venue: .both, orderID: twin.cowUID, expiresAt: Date(timeIntervalSince1970: TimeInterval(validTo)),
                      oneInchHash: twin.oneInchHash.lowercased(), oneInchSlot: twin.oneInchSlot)
    }

    /// A lista com a mudanca: ligar troca o registro desta ordem pelo novo; desligar tira o de refazer desta ordem (pelo id
    /// dela, ou pelo hash da gemea na 1inch), e o de uma edicao em curso (`replacement`) fica.
    public static func applying(_ change: Change, to list: [LimitRenewal]) -> [LimitRenewal] {
        switch change {
        case .turnOn(let record):
            return list.filter { $0.orderID.lowercased() != record.orderID.lowercased() } + [record]
        case .turnOff(let orderID):
            let id = orderID.lowercased()
            return list.filter { $0.isReplacement || ($0.orderID.lowercased() != id && $0.oneInchHash?.lowercased() != id) }
        }
    }

    /// O aviso curto depois de gravar, e a ordem fica como estava.
    public static func saved(_ change: Change) -> String {
        switch change {
        case .turnOn: return kitText("Salvo. Quando a ordem vencer, o app pergunta se refaz com o mesmo preço.")
        case .turnOff: return kitText("Salvo. A ordem não vai ser refeita quando vencer.")
        }
    }
}

/// O que sobra de uma ordem vencida, pela rede.
public enum LimitRenewalLeft: Equatable, Sendable {
    /// A rede nao respondeu, as fontes discordam ou falta a hora da rede: o registro fica, e a pergunta vem depois. Nunca se
    /// adivinha.
    case unknown
    /// Ainda vale.
    case open
    /// Terminou: o registro sai, sem pergunta. `executed`: a CoW preenchida inteira, ou a faixa da 1inch so com o bit 0 (que
    /// e executada ou cancelada fora deste app: a palavra 1 sozinha nao prova execucao, e ninguem mostra este campo como
    /// "executou"); senao cancelada ou encerrada por fora.
    case done(executed: Bool)
    /// Venceu com isto a vender: a pergunta de refazer, com quanto ja tinha saido (de 0 a 1).
    case redo(remaining: BigUInt, filledFraction: Double)
}

extension TradeEngine {
    /// O que sobra para refazer de `record`, vencida, lido na rede (pentest final de 07/12/2026: o lado seguro de quem vai
    /// refazer e "nao refaz", o contrario do lado seguro da lista):
    /// - o prazo e pela hora da rede (`chainTime`, o menor tempo do ultimo bloco de duas fontes, com a folga do bloco,
    ///   `SignedOrders.expiryMargin`), nunca pelo relogio do aparelho: adiantado, ele refazia uma ordem ainda viva, e as duas
    ///   executavam. Sem a hora da rede, `unknown`;
    /// - a faixa da 1inch e lida estrita (as duas fontes iguais): fontes discordando, `unknown`, nunca "aberta";
    /// - so na 1inch (tudo ou nada): a faixa fechada de qualquer jeito, nada; aberta depois do prazo, o valor inteiro;
    /// - a da CoW (so nela e nas duas): o `filledAmount(uid)` da rede, estrito, cruzado com o `executedSellAmount` da API.
    ///   No maximo (cancelada na rede, e o maximo apaga o que foi preenchido), nada. Maior que o da API (a API atrasada, ou
    ///   mentindo), sem pergunta agora: `unknown`;
    /// - nas duas: a faixa da 1inch fechada de qualquer jeito, nada (sem prova de que nao executou, refazer venderia de novo).
    /// `now` ficou so para os testes antigos: quem decide o prazo e a rede.
    public func renewalLeft(_ record: LimitRenewal, account: DerivedAccount, now: Date = Date()) async -> LimitRenewalLeft {
        let clock = await chainTime()
        let left = await readLeft(record, account: account, clock: clock)
        // Sem resposta para sempre (a API da CoW que nunca devolve a ordem, o registro sem a faixa da 1inch): o registro
        // ficava nos metadados e era consultado a cada abertura, sem fim. Passados `LimitRenewal.retirement` do prazo, pela
        // hora da rede, ele sai sem pergunta: nada e refeito, e a ordem, vencida ha tanto, ja nao executa.
        if left == .unknown, let clock, clock >= record.expiresAt.addingTimeInterval(LimitRenewal.retirement) {
            return .done(executed: false)
        }
        return left
    }

    func readLeft(_ record: LimitRenewal, account: DerivedAccount, clock: Date?) async -> LimitRenewalLeft {
        switch record.book {
        case .cow:
            return await cowLeft(record, account: account, clock: clock)
        case .oneInch:
            guard let slot = record.oneInchSlot, let state = try? await oneInchSlotStateStrict(account: account, slot: slot) else { return .unknown }
            switch state {
            case .filled: return .done(executed: true)
            case .cancelled, .endedElsewhere: return .done(executed: false)
            case .open:
                guard let clock else { return .unknown }
                guard Self.expired(record, clock: clock) else { return .open }
                return record.amountIn.isZero ? .done(executed: false) : .redo(remaining: record.amountIn, filledFraction: 0)
            }
        case .both:
            // Sem a faixa no registro, nao ha como saber da 1inch: fica.
            guard let slot = record.oneInchSlot, let state = try? await oneInchSlotStateStrict(account: account, slot: slot) else { return .unknown }
            switch state {
            case .filled: return .done(executed: true)
            // Fechada sem execucao provada (palavra 3, ou encerrada por fora): a 1inch pode ter executado logo antes do
            // cancelamento (os bits so somam). Refazer o que falta da CoW venderia de novo: o registro sai sem a pergunta,
            // e o dono refaz a mao, pela lista, que passa pela prova (revisao de 07/12/2026).
            case .cancelled, .endedElsewhere: return .done(executed: false)
            case .open: return await cowLeft(record, account: account, clock: clock)
            }
        }
    }

    /// Passou do prazo pela hora da rede, com a folga do bloco.
    static func expired(_ record: LimitRenewal, clock: Date) -> Bool {
        clock >= record.expiresAt.addingTimeInterval(SignedOrders.expiryMargin)
    }

    /// O que sobra da ordem da CoW: a API diz o andamento, e a rede confere.
    func cowLeft(_ record: LimitRenewal, account: DerivedAccount, clock: Date?) async -> LimitRenewalLeft {
        guard let progress = try? await orderProgress(id: record.orderID, account: account),
              let chainFilled = try? await cowFilledStrict(id: record.orderID, account: account) else { return .unknown }
        // Cancelada na rede: o maximo apaga o que foi preenchido, e nada diz que ela nao executou antes. Sem pergunta.
        if chainFilled == BigUInt.uint256Max { return .done(executed: false) }
        // A rede mostra mais vendido que a API: a pergunta sairia com um resto maior que o real. Fica para depois.
        if chainFilled > progress.soldSell { return .unknown }
        switch progress.state {
        case .filled: return .done(executed: true)
        case .cancelled: return .done(executed: false)
        case .open, .expired:
            // "Vencida" da API (ou do relogio do aparelho) nao basta: o contrato compara o prazo com o bloco.
            guard let clock else { return .unknown }
            guard Self.expired(record, clock: clock) else { return .open }
            let remaining = record.amountIn - min(progress.soldSell, record.amountIn)
            return remaining.isZero ? .done(executed: true) : .redo(remaining: remaining, filledFraction: progress.fraction)
        }
    }
}

/// As transicoes do registro de uma edicao ou renovacao em curso (M4 partes 2 e 3, 08/12/2026), iguais no iOS e no Android.
/// O registro vai para a lista cifrada de sempre (`limitRenewals`) ANTES de o cancelamento sair: a gravacao recusada volta
/// como erro e o cancelamento nao e enviado, para nunca existir "antiga cancelada, nova nao criada e nada anotado".
public enum LimitReplacements {
    /// O registro: a ordem nova a criar (rede, ativos, valor, minimo, prazo e livro) e a antiga, cujo cancelamento sai agora.
    public static func record(walletID: UUID, chainID: String, sellAssetID: String, buyAssetID: String, amountIn: BigUInt,
                              minimumOut: BigUInt, validFor: TimeInterval?, venue: LimitOrderVenue, old: OpenOrder,
                              cancelTransaction: String?, oneInchSlot: UInt64?, oneInchCancelTx: String? = nil,
                              renewLimit: Bool = false, now: Date = .now, oneInchCancelBase: OneInchCancelBase? = nil,
                              cowCancelOffchainAt: Date? = nil) -> LimitRenewal {
        let shownSold = (old.totalSell ?? old.remainingSell).subtractingReportingUnderflow(old.remainingSell) ?? BigUInt()
        var record = LimitRenewal(
            orderID: LimitRenewal.replacementPrefix + old.id, walletID: walletID, chainID: chainID, sellAssetID: sellAssetID,
            buyAssetID: buyAssetID, amountIn: amountIn, minimumOut: minimumOut, validFor: validFor ?? CoWProtocol.untilCancelledValidity,
            expiresAt: old.expiresAt ?? now.addingTimeInterval(LimitRenewal.retirement), venue: venue
        )
        // 14/12/2026 (correcao do bug da renovacao com parte na 1inch): a base do cancelamento da 1inch (o bloco em que a
        // faixa estava aberta, `planOneInchCancel`) agora entra no registro. Antes ela so vivia no motor (`pendingOneInch`) e
        // nada a gravava aqui: a prova (`requireOneInchClosed`) sem base nunca saia, e a troca ficava "esperando" ate a
        // desistencia de 3 horas. O fora da cadeia da CoW (`cowCancelOffchainAt`) nunca vem junto com uma transacao na rede.
        record.replacement = LimitRenewal.Replacement(
            oldOrderID: old.id, oldVenue: old.venue,
            cowCancelTx: old.venue == .oneInch || cowCancelOffchainAt != nil ? nil : cancelTransaction,
            oneInchHash: old.venue == .oneInch ? nil : old.siblingID, oneInchSlot: oneInchSlot,
            oneInchCancelTx: old.venue == .oneInch ? cancelTransaction : oneInchCancelTx, oneInchCancelBase: oneInchCancelBase,
            shownSold: shownSold, savedAt: now
        )
        record.replacement?.renewLimit = renewLimit ? true : nil
        if old.venue != .oneInch { record.replacement?.cowCancelOffchainAt = cowCancelOffchainAt }
        return record
    }

    /// O cancelamento da 1inch da antiga (so na 1inch, ou a irma de um par) depois de montado ou enviado: a transacao e a base
    /// (`OneInchCancelReference`) no registro da troca, para a prova (`requireOneInchClosed`). Correcao de 14/12/2026: antes
    /// nada gravava a base aqui, e a troca com parte na 1inch nunca ficava pronta. Quem chama (iOS e Android): logo depois de
    /// `TradeEngine.submit` devolver `TradeSubmission.oneInchCancels` (ou, no "Renovar todas", ANTES de transmitir, com
    /// `RenewBatchEngine.oneInchCancelReferences`), junto com `DualLimitTwinStore.noteOneInchCancel` / o equivalente do
    /// Android, na mesma gravacao. So o registro desta ordem antiga, e so com o hash dela (o id, so na 1inch; a irma, no par).
    public static func updatingOneInchCancel(oldOrderID: String, reference: OneInchCancelReference, in list: [LimitRenewal]) -> [LimitRenewal] {
        list.map { record in
            guard record.orderID == LimitRenewal.replacementPrefix + oldOrderID, var replacement = record.replacement else { return record }
            let hash = (replacement.oldVenue == .oneInch ? replacement.oldOrderID : replacement.oneInchHash)?.lowercased()
            guard hash == reference.hashText else { return record }
            replacement.oneInchCancelTx = reference.transaction
            replacement.oneInchCancelBase = reference.base
            var updated = record
            updated.replacement = replacement
            return updated
        }
    }

    /// A lista com o registro (o de antes da mesma ordem antiga sai). `persist` grava; recusada, o erro sobe e a lista de quem
    /// chamou nao muda.
    public static func adding(_ record: LimitRenewal, to list: [LimitRenewal], persist: ([LimitRenewal]) throws -> Void) throws -> [LimitRenewal] {
        var next = list.filter { $0.orderID != record.orderID }
        next.append(record)
        try persist(next)
        return next
    }

    /// Sem o registro desta ordem antiga: a nova saiu, o dono desistiu, ou o cancelamento falhou.
    public static func removing(oldOrderID: String, from list: [LimitRenewal]) -> [LimitRenewal] {
        list.filter { $0.orderID != LimitRenewal.replacementPrefix + oldOrderID }
    }

    /// Depois do envio: a transacao e o bloco base do cancelamento da CoW que o motor devolveu (a prova precisa deles).
    public static func updatingCoWCancel(oldOrderID: String, transaction: String, base: CoWCancelBase?, in list: [LimitRenewal]) -> [LimitRenewal] {
        list.map { record in
            guard record.orderID == LimitRenewal.replacementPrefix + oldOrderID, var replacement = record.replacement else { return record }
            replacement.cowCancelTx = transaction
            replacement.cowCancelBase = base
            var updated = record
            updated.replacement = replacement
            return updated
        }
    }

    /// Os registros de edicao em curso de qualquer carteira (o aviso agendado "Falta criar a ordem nova" e um so no iOS).
    public static func pendingAny(_ list: [LimitRenewal]) -> [LimitRenewal] {
        list.filter { $0.isReplacement }
    }

    /// Os registros de edicao em curso desta carteira.
    public static func pending(_ list: [LimitRenewal], wallet: UUID) -> [LimitRenewal] {
        list.filter { $0.isReplacement && $0.walletID == wallet }
    }

    /// Pentest de 15/12/2026, F6: os registros de edicao em curso desta carteira e os de outras carteiras com a mesma conta na
    /// rede do registro (`sameAccount(carteira, rede)`: o app compara o endereco das duas nela). E o que o planejador do lote
    /// precisa (`RenewBatchPlanner.plan`, `pending`): a gravacao do lote recusa a troca em curso de qualquer carteira.
    public static func pendingSameAccount(_ list: [LimitRenewal], wallet: UUID,
                                          sameAccount: (_ wallet: UUID, _ chainID: String) -> Bool) -> [LimitRenewal] {
        list.filter { $0.isReplacement && ($0.walletID == wallet || sameAccount($0.walletID, $0.chainID)) }
    }

    /// A ordem antiga, refeita do registro para a etapa 2 da revisao: o que ela precisa e o id, o livro, a irma, a rede e o
    /// "vendido mostrado" (`totalSell - remainingSell`).
    public static func oldOrder(_ record: LimitRenewal, chain: Chain) -> OpenOrder? {
        guard let replacement = record.replacement else { return nil }
        return OpenOrder(id: replacement.oldOrderID, chain: chain, sellAssetID: record.sellAssetID, buyAssetID: record.buyAssetID,
                         remainingSell: 0, minimumBuy: 0, expiresAt: nil, sources: 1, cancellations: [.onchain],
                         totalSell: replacement.shownSold, venue: replacement.oldVenue, siblingID: replacement.oneInchHash)
    }

    public static let notSaved = kitText("Não deu para anotar a troca da ordem neste aparelho. O cancelamento não foi enviado: a ordem antiga continua aberta.")
    public static let readyQuestion = kitText("O cancelamento confirmou. Criar a ordem nova agora?")
    public static let coldNote = kitText("Com a Escalibur Cold, a ordem nova só pode ser criada com o aparelho encostado nesta sessão do app.")
}

/// M3 (revisao final de 08/12/2026): a ordem nova da retomada (e da etapa 2 da mesma sessao) comparada com o preco de AGORA, nos
/// dois apps. O mesmo degrau da tela da ordem limite: abaixo de 98% do mercado pede aceite; abaixo de 50%, bloqueia.
public enum LimitResumeCheck: Equatable, Sendable {
    case fine
    case below(Double)
    case farBelow(Double)
    case unknown

    /// `sellPrice` e `buyPrice` em dolar; o preco da ordem e o minimo sobre o valor vendido.
    public static func of(amountIn: BigUInt, minimumOut: BigUInt, sellDecimals: Int, buyDecimals: Int,
                          sellPrice: Double?, buyPrice: Double?) -> LimitResumeCheck {
        guard let sellPrice, let buyPrice, sellPrice > 0, buyPrice > 0 else { return .unknown }
        let sold = Double(amountIn.decimalString).map { $0 / pow(10, Double(sellDecimals)) } ?? 0
        let bought = Double(minimumOut.decimalString).map { $0 / pow(10, Double(buyDecimals)) } ?? 0
        guard sold > 0, bought > 0 else { return .unknown }
        let ratio = (bought / sold) / (sellPrice / buyPrice)
        if ratio < 0.5 { return .farBelow((1 - ratio) * 100) }
        if ratio < 0.98 { return .below((1 - ratio) * 100) }
        return .fine
    }

    /// O texto do alerta: ativo, valor e preco, e o degrau.
    public func text(sell: String, amount: String, buy: String, minimum: String) -> String {
        let order = kitText("Vender \(amount) \(sell) por no mínimo \(minimum) \(buy).")
        switch self {
        case .fine: return order
        case .unknown: return order + " " + kitText("Sem preço de mercado agora para comparar: confira antes de criar.")
        case .below(let percent):
            return order + " " + kitText("Este preço está \(Self.percent(percent))% abaixo do mercado de agora.")
        case .farBelow(let percent):
            return order + " " + kitText("Este preço está \(Self.percent(percent))% abaixo do mercado de agora. A ordem nova não sai por aqui: crie de novo pela troca.")
        }
    }

    public var blocks: Bool { if case .farBelow = self { return true }; return false }
    public var needsConsent: Bool { switch self { case .below, .unknown: return true; default: return false } }

    /// O percentual com uma casa, truncado ("9,9" para 9,96). A casa sai da conta inteira dos decimos (`Int(value * 10) % 10`,
    /// o mesmo truncamento em direcao ao zero do `truncatingRemainder` de antes): o `fmod` que ele chamava era simbolo novo no
    /// nucleo do Android (simbolos-swift-android.lock, 11/12/2026). Os valores daqui sao percentuais (de 2 a 100); acima de
    /// 9e17, onde `value * 10` ja nao cabe num Int, a casa e 0.
    static func percent(_ value: Double) -> String {
        let tenths = value * 10
        let digit = abs(tenths) < 9e18 ? Int(tenths) % 10 : 0
        return NumberStyle.current.decimal(String(Int(value)), String(format: "%01d", digit))
    }
}

extension LimitReplacements {
    /// B4: o registro de "refazer quando vencer" da ordem que esta sendo trocada nao vira pergunta propria.
    public static func inReplacement(_ orderID: String, list: [LimitRenewal]) -> Bool {
        list.contains { $0.replacement?.oldOrderID.lowercased() == orderID.lowercased() }
    }

    /// Pentest de 15/12/2026, N1 e N2: as ordens antigas (ids minusculos) de todas as trocas em curso da lista: a antiga de cada
    /// registro e a irma dela na 1inch (`oneInchHash`). Com `wallet` e `chainID`, so as daquela carteira e rede.
    public static func busyIDs(_ list: [LimitRenewal], wallet: UUID? = nil, chainID: String? = nil) -> Set<String> {
        Set(list.flatMap { record -> [String] in
            guard let replacement = record.replacement else { return [] }
            if let wallet, record.walletID != wallet { return [] }
            if let chainID, record.chainID != chainID { return [] }
            return [replacement.oldOrderID, replacement.oneInchHash].compactMap { $0?.lowercased() }
        })
    }

    /// Pentest de 15/12/2026, N1: a troca em curso que segura estas ordens (a antiga ou a irma dela, sem caixa), de qualquer
    /// carteira e de qualquer caminho (o lote ou uma ordem so). `ownSavedAt`: a troca que a PROPRIA tela gravou (o "Enviar de
    /// novo" grava de novo o mesmo registro), reconhecida pela hora em que foi gravada e por nao ser do lote; qualquer outra segura.
    public static func blocking(_ orderIDs: [String], in list: [LimitRenewal], ownSavedAt: Date? = nil) -> LimitRenewal? {
        let wanted = Set(orderIDs.map { $0.lowercased() })
        guard !wanted.isEmpty else { return nil }
        return list.first { record in
            guard let replacement = record.replacement else { return false }
            if let ownSavedAt, replacement.savedAt == ownSavedAt, replacement.batch != true { return false }
            return [replacement.oldOrderID, replacement.oneInchHash].contains { $0.map { wanted.contains($0.lowercased()) } ?? false }
        }
    }

    /// Pentest de 15/12/2026, N1: a ordem (ou a irma dela) esta numa troca em curso. A lista de ordens desliga o Editar, o
    /// Renovar e o Cancelar dela enquanto isso (a marca de "cancelando" da lista vence em minutos; o registro, nao).
    public static func inRenewal(_ order: OpenOrder, list: [LimitRenewal]) -> Bool {
        blocking([order.id, order.siblingID].compactMap { $0 }, in: list) != nil
    }

    /// Pentest de 15/12/2026, N1: o registro de uma ordem so (Editar ou Renovar uma linha), gravado so se nenhuma outra troca em
    /// curso segura a antiga ou a irma dela; senao, o erro com `inProgress` sobe, e nada e cancelado. `adding` sozinho trocava o
    /// registro do lote pelo desta tela, e os dois caminhos podiam criar uma ordem nova no lugar da mesma antiga.
    public static func addingSingle(_ record: LimitRenewal, old: OpenOrder, to list: [LimitRenewal], ownSavedAt: Date?,
                                    persist: ([LimitRenewal]) throws -> Void) throws -> [LimitRenewal] {
        let ids = [old.id, old.siblingID].compactMap { $0 } + [record.replacement?.oldOrderID, record.replacement?.oneInchHash].compactMap { $0 }
        if blocking(ids, in: list, ownSavedAt: ownSavedAt) != nil { throw SendEngineError.message(inProgress) }
        return try adding(record, to: list, persist: persist)
    }

    /// Pentest de 15/12/2026, N4: a marca de transmitido (`Replacement.cancelBroadcast = true`) nos registros desta carteira cujo
    /// cancelamento da 1inch (o hash da antiga so na 1inch, ou a irma do par) e um destes `hashes`, com esta transacao. nil:
    /// algum hash sem o registro (ja saiu, ou e de outra transacao): a lista nao muda e a transacao nao pode sair.
    /// `transactions`: as transacoes do bloco pelas referencias da 1inch (`OneInchCancelReference.transaction`), as mesmas
    /// gravadas nos registros.
    public static func notingCancelBroadcast(hashes: [String], transactions: [String]?, wallet: UUID, in list: [LimitRenewal]) -> [LimitRenewal]? {
        var left = Set(hashes.map { $0.lowercased() })
        let wantedTransactions = transactions.map { Set($0.map { $0.lowercased() }) }
        let next = list.map { record -> LimitRenewal in
            guard record.walletID == wallet, var replacement = record.replacement,
                  let hash = (replacement.oldVenue == .oneInch ? replacement.oldOrderID : replacement.oneInchHash)?.lowercased(),
                  left.contains(hash) else { return record }
            if let wantedTransactions, !wantedTransactions.contains(replacement.oneInchCancelTx?.lowercased() ?? "") { return record }
            left.remove(hash)
            replacement.cancelBroadcast = true
            var updated = record
            updated.replacement = replacement
            return updated
        }
        return left.isEmpty ? next : nil
    }

    /// Pentest de 15/12/2026, N3 e N4: a marca de transmitido desfeita (a transmissao nao saiu depois da marca: o app travou).
    public static func notingCancelNotBroadcast(hashes: [String], wallet: UUID, in list: [LimitRenewal]) -> [LimitRenewal] {
        let wanted = Set(hashes.map { $0.lowercased() })
        return list.map { record in
            guard record.walletID == wallet, var replacement = record.replacement, replacement.cancelBroadcast == true,
                  let hash = (replacement.oldVenue == .oneInch ? replacement.oldOrderID : replacement.oneInchHash)?.lowercased(),
                  wanted.contains(hash) else { return record }
            replacement.cancelBroadcast = false
            var updated = record
            updated.replacement = replacement
            return updated
        }
    }

    /// Pentest de 15/12/2026, N4: tira os registros destas antigas (desta carteira) que AINDA estao como nunca transmitidos
    /// (`cancelBroadcast == false`), na mesma gravacao que le a marca. Devolve a lista e as antigas (minusculas) que sairam.
    public static func droppingNeverBroadcast(oldOrderIDs: [String], wallet: UUID, in list: [LimitRenewal]) -> ([LimitRenewal], Set<String>) {
        let wanted = Set(oldOrderIDs.map { $0.lowercased() })
        var gone = Set<String>()
        let next = list.filter { record in
            guard record.walletID == wallet, let replacement = record.replacement, replacement.cancelBroadcast == false,
                  wanted.contains(replacement.oldOrderID.lowercased()) else { return true }
            gone.insert(replacement.oldOrderID.lowercased())
            return false
        }
        return (next, gone)
    }

    /// Pentest de 15/12/2026, N1: a recusa do Editar, do Renovar e do Cancelar de uma ordem que ja esta numa troca em curso.
    public static let inProgress = kitText("Esta ordem já está sendo trocada (uma edição ou renovação em curso). Nada foi enviado agora: espere a troca terminar na lista de ordens abertas.")

    /// B4 e M3 (fecho de 08/12/2026): as trocas cuja ordem nova ja saiu, pelo id da antiga; o registro delas sai sem pergunta.
    ///
    /// A prova e o id da ordem nova, anotado no envio da etapa 2 (`Replacement.newOrderIDs`). Antes bastava uma ordem aberta
    /// com os mesmos ativos, minimo e valor, criada depois do registro: no "Renovar todas" com duas ordens iguais, a nova da
    /// primeira passava por nova da segunda, e a segunda antiga ficava cancelada, sem nova e sem pergunta.
    ///
    /// Para o registro sem id (o de antes deste campo, ou o app que fechou entre o envio e a anotacao), a ordem aberta igual
    /// ainda vale, com tudo isto: nao e a propria antiga (nem a irma dela na 1inch), nem a nova de outra troca
    /// (`foreignOrderIDs`, e as dos registros desta lista); mesma rede e mesmo livro; criada depois do registro; e cada ordem
    /// aberta prova UM registro so.
    /// Pentest de 15/12/2026, A8: a antiga (e a irma da 1inch) de QUALQUER registro da lista nunca prova outro registro, e
    /// o registro do lote (`Replacement.batch`) nunca sai por esta regra.
    public static func alreadyCreated(_ records: [LimitRenewal], open: [OpenOrder]) -> Set<String> {
        var created = Set<String>()
        var claimed = Set<String>()
        let olds = Set(records.flatMap { record in [record.replacement?.oldOrderID, record.replacement?.oneInchHash].compactMap { $0?.lowercased() } })
        for record in records {
            guard let replacement = record.replacement, let ids = replacement.newOrderIDs, !ids.isEmpty else { continue }
            created.insert(replacement.oldOrderID)
            claimed.formUnion(ids.map { $0.lowercased() })
        }
        for record in records.sorted(by: { ($0.replacement?.savedAt ?? .distantPast) < ($1.replacement?.savedAt ?? .distantPast) }) {
            guard let replacement = record.replacement, !created.contains(replacement.oldOrderID), replacement.batch != true else { continue }
            // A ordem que OUTRA troca tentou enviar (`attemptedOrderIDs`) tambem nao e prova desta.
            let attemptedByOthers = records.filter { $0.orderID != record.orderID }.flatMap { $0.replacement?.attemptedOrderIDs ?? [] }
            let excluded = Set(([replacement.oldOrderID, replacement.oneInchHash].compactMap { $0 } + (replacement.foreignOrderIDs ?? [])
                                + attemptedByOthers).map { $0.lowercased() }).union(olds)
            let venue = record.venue ?? .cow
            let proof = open.first { order in
                let ids = [order.id, order.siblingID].compactMap { $0?.lowercased() }
                return order.chain.id == record.chainID && order.venue == venue
                    && ids.allSatisfy { !excluded.contains($0) && !claimed.contains($0) }
                    && order.sellAssetID == record.sellAssetID && order.buyAssetID == record.buyAssetID && order.minimumBuy == record.minimumOut
                    && (order.totalSell ?? order.remainingSell) == record.amountIn && (order.createdAt.map { $0 >= replacement.savedAt } ?? false)
            }
            guard let proof else { continue }
            created.insert(replacement.oldOrderID)
            claimed.formUnion([proof.id, proof.siblingID].compactMap { $0?.lowercased() })
        }
        return created
    }

    /// O mesmo, para um registro so.
    public static func alreadyCreated(_ record: LimitRenewal, open: [OpenOrder]) -> Bool {
        guard let old = record.replacement?.oldOrderID else { return false }
        return alreadyCreated([record], open: open).contains(old)
    }

    /// A etapa 2 enviou a ordem nova: o registro desta troca sai, e os ids da nova ficam nos outros registros de troca da
    /// mesma carteira como ordens que nao sao deles (`foreignOrderIDs`). Uma gravacao so.
    public static func finishing(oldOrderID: String, newIDs: [String], in list: [LimitRenewal]) -> [LimitRenewal] {
        let wallet = list.first { $0.orderID == LimitRenewal.replacementPrefix + oldOrderID }?.walletID
        return removing(oldOrderID: oldOrderID, from: list).map { record in
            guard !newIDs.isEmpty, record.walletID == wallet, var replacement = record.replacement else { return record }
            replacement.foreignOrderIDs = Array(Set((replacement.foreignOrderIDs ?? []) + newIDs)).sorted()
            var updated = record
            updated.replacement = replacement
            return updated
        }
    }

    /// Pentest de 15/12/2026, A8: ordens novas sem troca (as gemeas sem antiga do lote) que sairam: os ids viram "de outra
    /// troca" (`foreignOrderIDs`) em todos os registros de troca desta carteira, e nunca provam um deles.
    public static func notingForeign(_ ids: [String], wallet: UUID, in list: [LimitRenewal]) -> [LimitRenewal] {
        guard !ids.isEmpty else { return list }
        return list.map { record in
            guard record.walletID == wallet, var replacement = record.replacement else { return record }
            replacement.foreignOrderIDs = Array(Set((replacement.foreignOrderIDs ?? []) + ids.map { $0.lowercased() })).sorted()
            var updated = record
            updated.replacement = replacement
            return updated
        }
    }

    /// A gravacao da retirada foi recusada: o id da ordem nova fica no registro (na memoria), para a proxima leitura saber
    /// que ela ja saiu e tentar a retirada de novo, sem perguntar.
    public static func notingNewOrder(oldOrderID: String, ids: [String], in list: [LimitRenewal]) -> [LimitRenewal] {
        list.map { record in
            guard !ids.isEmpty, record.orderID == LimitRenewal.replacementPrefix + oldOrderID, var replacement = record.replacement else { return record }
            replacement.newOrderIDs = ids
            var updated = record
            updated.replacement = replacement
            return updated
        }
    }
}

/// Auditoria de 17/12/2026, M2: o id de uma tentativa da etapa 2 que e uma transacao (XRP Ledger, Stellar), gravado em
/// `Replacement.attemptedOrderIDs` como os ids da EVM: `tx:<rede>:<hash em hex minusculo>:<limite>`. O limite e o ultimo
/// momento em que a transacao ainda pode entrar: o `LastLedgerSequence` no XRP Ledger, o `maxTime` (segundos Unix) na Stellar.
/// Nunca e confundido com o id de uma ordem aberta (as do XRP Ledger e da Stellar sao numeros; as da EVM, hex com `0x`).
///
/// Auditoria de 18/12/2026, F5: no XRP Ledger o id leva tambem o `Sequence` da conta na transacao
/// (`tx:xrpl:<hash>:<LastLedgerSequence>:<Sequence>`), de onde a ausencia se prova sem historico: num ledger validado depois do
/// `LastLedgerSequence`, a conta ainda com `Sequence` menor ou igual ao da transacao nunca a aplicou, e ela nao entra mais
/// (`XRPLTradeEngine.orderPresence`). O id de antes (sem o `Sequence`) continua lido, e se comporta como antes.
public struct LimitAttemptTransaction: Sendable, Equatable, Hashable {
    public let chainID: String
    /// O hash da transacao, em hex minusculo, sem `0x`.
    public let hash: String
    public let bound: UInt64
    /// F5: o `Sequence` da conta na transacao (so no XRP Ledger); nil no id de antes e na Stellar.
    public let sequence: UInt32?

    static let prefix = "tx:"

    public init?(chainID: String, hash: String, bound: UInt64, sequence: UInt32? = nil) {
        let clean = (hash.hasPrefix("0x") ? String(hash.dropFirst(2)) : hash).lowercased()
        guard !chainID.isEmpty, !chainID.contains(":"), clean.count == 64, Hex.decode(clean)?.count == 32, bound > 0,
              sequence.map({ $0 > 0 }) ?? true else { return nil }
        self.chainID = chainID
        self.hash = clean
        self.bound = bound
        self.sequence = sequence
    }

    /// Le o id gravado; nil para qualquer outro id (o da EVM, o de uma ordem aberta). Tres partes depois de `tx:` (o de antes) ou
    /// quatro (com o `Sequence`, F5).
    public init?(id: String) {
        guard id.hasPrefix(Self.prefix) else { return nil }
        let parts = id.dropFirst(Self.prefix.count).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3 || parts.count == 4, let bound = UInt64(parts[2]) else { return nil }
        var sequence: UInt32?
        if parts.count == 4 {
            guard let read = UInt32(parts[3]) else { return nil }
            sequence = read
        }
        self.init(chainID: String(parts[0]), hash: String(parts[1]), bound: bound, sequence: sequence)
    }

    public var id: String {
        let base = "\(Self.prefix)\(chainID):\(hash):\(bound)"
        return sequence.map { base + ":\($0)" } ?? base
    }

    /// As tentativas desta rede entre os ids; nil se algum id nao for uma tentativa desta rede (nada a provar por aqui).
    public static func all(_ ids: [String], chainID: String) -> [LimitAttemptTransaction]? {
        let attempts = ids.compactMap(LimitAttemptTransaction.init(id:))
        guard !ids.isEmpty, attempts.count == ids.count, attempts.allSatisfy({ $0.chainID == chainID }) else { return nil }
        return attempts
    }

    /// A presenca de varias tentativas: uma que entrou basta para `.exists`; `.absent` so com todas ausentes.
    public static func combine(_ readings: [OrderPresence]) -> OrderPresence {
        if readings.contains(.exists) { return .exists }
        return !readings.isEmpty && readings.allSatisfy { $0 == .absent } ? .absent : .unknown
    }
}

/// A ordem nova de uma troca em curso existe na rede? (`TradeEngine.orderPresence`.)
public enum OrderPresence: Sendable, Equatable {
    /// O livro (ou o contrato) conhece a ordem, em qualquer estado: aberta, executada, cancelada ou vencida.
    case exists
    /// O livro respondeu que nao tem nenhum dos ids.
    case absent
    /// Sem resposta que sirva: nunca vira "nao existe".
    case unknown
}

extension LimitReplacements {
    /// Antes do envio da etapa 2: os ids da ordem nova que vai sair ficam no registro da troca (somados aos de uma tentativa
    /// anterior: a ordem de qualquer tentativa que exista na rede prova que a nova saiu). `at` (o lote, correcao G de
    /// 14/12/2026): a hora desta gravacao vai junto (`attemptedAt`), e o reenvio espera a partir dela.
    /// `by` (pentest de 15/12/2026, A1): quem tenta agora (o envio do lote, um por rodada); nil, uma tela de uma ordem so. Cada
    /// anotacao troca o dono da tentativa: o lote que nao e mais o dono nao envia.
    public static func notingAttempt(oldOrderID: String, ids: [String], in list: [LimitRenewal], at: Date? = nil,
                                     by: String? = nil) -> [LimitRenewal] {
        list.map { record in
            guard !ids.isEmpty, record.orderID == LimitRenewal.replacementPrefix + oldOrderID, var replacement = record.replacement else { return record }
            var all = replacement.attemptedOrderIDs ?? []
            for id in ids.map({ $0.lowercased() }) where !all.contains(id) { all.append(id) }
            replacement.attemptedOrderIDs = all
            replacement.attemptedBy = by
            if let at { replacement.attemptedAt = max(replacement.attemptedAt ?? at, at) }
            // Tentativa nova: o silencio da rede conta de novo (LOW-1).
            replacement.presenceUnknownSince = nil
            var updated = record
            updated.replacement = replacement
            return updated
        }
    }

    /// A recusa firme (`TradeRefusedForSure`): a ordem destes ids nao foi criada, e eles saem do registro.
    public static func clearingAttempt(oldOrderID: String, ids: [String], in list: [LimitRenewal]) -> [LimitRenewal] {
        let refused = Set(ids.map { $0.lowercased() })
        return list.map { record in
            guard record.orderID == LimitRenewal.replacementPrefix + oldOrderID, var replacement = record.replacement,
                  let attempted = replacement.attemptedOrderIDs else { return record }
            let left = attempted.filter { !refused.contains($0.lowercased()) }
            replacement.attemptedOrderIDs = left.isEmpty ? nil : left
            // A tentativa mudou: o silencio da rede conta de novo (LOW-1).
            if left.count != attempted.count { replacement.presenceUnknownSince = nil }
            if left.isEmpty {
                replacement.attemptedAt = nil
                replacement.attemptedBy = nil
            }
            var updated = record
            updated.replacement = replacement
            return updated
        }
    }

    /// O que a retomada faz com cada troca em curso antes de ler a prova do cancelamento, pelo id da antiga.
    public struct Settled: Sendable, Equatable {
        /// A ordem nova ja saiu: o registro sai sem pergunta.
        public var created = Set<String>()
        /// Sem resposta da rede (o id tentado, ou a lista de ordens da rede do registro): nada e perguntado nesta leitura.
        public var waiting = Set<String>()
        /// Com id tentado e a rede dizendo que a ordem nao existe, nesta leitura: quem chama guarda a hora
        /// (`absentSince`), e a leitura seguinte nao precisa esperar de novo para a segunda consulta.
        public var absent = Set<String>()
        /// Auditoria de 17/12/2026, M1: a chave com que quem chama guarda a hora da ausencia de cada antiga de `absent`
        /// (`absentSince[absentKeys[old]] = agora`): o id da antiga MAIS os ids tentados (`absenceKey`). Uma tentativa nova muda
        /// a chave, e a contagem recomeca.
        public var absentKeys = [String: String]()
    }

    /// M1 (17/12/2026): a chave da memoria de ausencia de uma troca: o id da antiga, os ids tentados (ordenados, minusculos) e
    /// a hora da ultima tentativa gravada (`attemptedAt`, em segundos; "-" sem ela). A ausencia vista numa tentativa nunca conta
    /// como a segunda leitura de outra tentativa, feita depois (outros ids, ou os mesmos reenviados mais tarde).
    public static func absenceKey(_ replacement: LimitRenewal.Replacement) -> String {
        let ids = (replacement.attemptedOrderIDs ?? []).map { $0.lowercased() }.sorted()
        let at = replacement.attemptedAt.map { String(Int64($0.timeIntervalSince1970.rounded(.down))) } ?? "-"
        return [replacement.oldOrderID, ids.joined(separator: ","), at].joined(separator: "|")
    }

    /// A retomada (revisao final de 08/12/2026, M1 das ordens), igual no iOS e no Android. Para cada troca em curso:
    /// - com o id da nova anotado depois do envio (`newOrderIDs`): criada;
    /// - com ids tentados (`attemptedOrderIDs`): pergunta a REDE pelo id (`presence`). Existe em qualquer estado, criada. Nao
    ///   existe em DUAS leituras espacadas (`recheck`), segue para a pergunta. Sem resposta, espera;
    /// - o resto (sem id tentado, ou tentado e ausente) passa pela ordem aberta igual (`alreadyCreated`), mas so contra uma
    ///   leitura de AGORA das ordens da rede do registro (`openOrders`, nil sem resposta): sem a leitura, espera. Antes a
    ///   lista vinha da memoria da tela, vazia na abertura do app, e "nenhuma ordem igual" era so falta de leitura.
    ///
    /// `absentSince`: quando uma leitura ANTERIOR ja viu a ordem tentada ausente (pela chave `Settled.absentKeys`, o id da
    /// antiga com os ids tentados). Com pelo menos `recheck` desde entao, a consulta desta leitura e a segunda, e nao ha
    /// espera (a lista de ordens rele a cada poucos segundos, e cada leitura ficaria parada na espera).
    ///
    /// Auditoria de 17/12/2026, M1: com `attemptedAt` gravado (`notingAttempt(..., at:)`), nenhuma ausencia conta antes de
    /// `attemptedAt + RenewBatchDriver.presenceAfterAttempt` (a API da ordem recem-enviada ainda atrasada), nem a lida antes
    /// disso (a troca fica em `waiting`, fora de `absent`, e quem chama limpa a anotacao velha). Quem chama guarda a hora pela
    /// chave `Settled.absentKeys` (a do id da antiga so ainda e lida, com a mesma regra do prazo).
    public static func settle(_ pending: [LimitRenewal], recheck: Duration = .seconds(15), absentSince: [String: Date] = [:],
                              now: Date = .now,
                              presence: @Sendable (LimitRenewal) async -> OrderPresence,
                              openOrders: @Sendable (_ chainID: String) async -> [OpenOrder]?) async -> Settled {
        var settled = Settled()
        var rest = [LimitRenewal]()
        var asking = [LimitRenewal]()
        for record in pending {
            guard let replacement = record.replacement else { continue }
            if let ids = replacement.newOrderIDs, !ids.isEmpty {
                settled.created.insert(replacement.oldOrderID)
                continue
            }
            guard let attempted = replacement.attemptedOrderIDs, !attempted.isEmpty else {
                // Pentest de 15/12/2026, A8: o registro do lote sem id tentado nunca sai pela ordem parecida; fica para o lote
                // (ou para a pergunta de sempre).
                if replacement.batch != true { rest.append(record) }
                continue
            }
            asking.append(record)
        }
        // Bug hunt H6 (17/12/2026): as presencas de todas as trocas tentadas, ate 4 ao mesmo tempo (antes uma atras da outra, e
        // cada ausente parava 15 s ali dentro). A ausente vista pela primeira vez nao espera aqui: fica em espera nesta leitura
        // (`absent` para quem chama anotar a hora) e a leitura seguinte, passado `recheck`, e a segunda consulta.
        let asked = asking
        let presences = await withoutActuallyEscaping(presence) { presence in
            (try? await OrderedReads.run(count: asked.count, width: 4) { index in await presence(asked[index]) }) ?? asked.map { _ in .unknown }
        }
        for (record, read) in zip(asked, presences) {
            guard let replacement = record.replacement else { continue }
            switch read {
            case .exists: settled.created.insert(replacement.oldOrderID)
            case .unknown: settled.waiting.insert(replacement.oldOrderID)
            case .absent:
                // M1: a ausencia so conta passado o prazo da ultima tentativa gravada; antes dele, espera (e nada e anotado).
                let earliest = replacement.attemptedAt?.addingTimeInterval(RenewBatchDriver.presenceAfterAttempt)
                if let earliest, now < earliest {
                    settled.waiting.insert(replacement.oldOrderID)
                    continue
                }
                let key = absenceKey(replacement)
                let since = absentSince[key] ?? absentSince[replacement.oldOrderID]
                // Uma ausencia anotada antes do prazo desta tentativa (de uma tentativa anterior): nao conta, e nesta leitura a
                // troca fica fora de `absent` (quem chama limpa a anotacao velha; a leitura seguinte anota de novo).
                if let since, let earliest, since < earliest {
                    settled.waiting.insert(replacement.oldOrderID)
                    continue
                }
                settled.absent.insert(replacement.oldOrderID)
                settled.absentKeys[replacement.oldOrderID] = key
                let seenBefore = since.map { Duration.seconds(now.timeIntervalSince($0)) >= recheck } ?? false
                if !seenBefore {
                    settled.waiting.insert(replacement.oldOrderID)
                } else if replacement.batch != true {
                    rest.append(record)
                }
            }
        }
        var reads = [String: [OpenOrder]]()
        var unread = Set<String>()
        for chainID in Set(rest.map(\.chainID)).sorted() {
            if let orders = await openOrders(chainID) { reads[chainID] = orders } else { unread.insert(chainID) }
        }
        let context = pending.filter { record in !rest.contains { $0.orderID == record.orderID } }
        let created = alreadyCreated(rest.filter { !unread.contains($0.chainID) } + context, open: reads.values.flatMap { $0 })
        for record in rest {
            guard let old = record.replacement?.oldOrderID else { continue }
            if created.contains(old) { settled.created.insert(old) } else if unread.contains(record.chainID) { settled.waiting.insert(old) }
        }
        return settled
    }
}
