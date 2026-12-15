import EscaliburCore
import Foundation

// A ordem limite nas duas (decisao do dono, 29/11/2026): uma ordem na CoW e uma gemea na 1inch, independentes, com a mesma
// venda, o mesmo preco limite e o mesmo prazo. Nada na rede amarra as duas (o livro publico da 1inch recusa predicado, e uma
// conta comum nao tem como fazer a da CoW morrer sozinha): as duas podem executar, e o dono vende o dobro. O laco mora so
// aqui, no registro que o app guarda (`DualLimitTwin`), o mesmo no iOS e no Android, e serve para tres coisas:
// 1. ligar as duas na lista de ordens (a da CoW pelo UID, a da 1inch pelo hash), numa linha so com as etiquetas;
// 2. o aviso: quando a rede mostra uma das duas executada, o app avisa que a outra ainda vale e pode ser cancelada pela lista;
// 3. o cancelamento da 1inch na rede sem a API (os traits refeitos da faixa e do prazo).
// O app nao cancela nada sozinho (decisao do dono, 07/12/2026): ate essa data o dono assinava junto o cancelamento da CoW, e
// o vigia o enviava quando a da 1inch executava. Saiu: sao duas ordens separadas, e o dono decide se cancela a outra.
// Quem diz que algo executou e a rede, nunca uma API: `filledAmount(uid)` no GPv2Settlement (o menor de duas fontes) e a
// faixa do invalidador da 1inch (as duas fontes concordando).

/// O registro das duas ordens gemeas de uma ordem nas duas. So dado publico (os ids, os valores, o prazo): o app guarda nos
/// metadados cifrados, e a checagem de segundo plano guarda uma copia minima fora deles (`DualLimitTwinWatchEntry`), so para
/// avisar. Da copia de fora nada volta aos metadados: o que executou ou fechou vem so da leitura da rede.
public struct DualLimitTwin: Codable, Equatable, Identifiable, Sendable {
    public let walletID: UUID
    public let chainID: String
    /// O UID da ordem da CoW (hex com `0x`).
    public let cowUID: String
    /// O hash da ordem gemea na 1inch (hex com `0x`).
    public let oneInchHash: String
    /// A faixa do invalidador da gemea na 1inch: onde a rede diz se ela foi preenchida ou cancelada.
    public let oneInchSlot: UInt64
    /// O prazo das duas (o mesmo).
    public let validTo: UInt32
    /// O que cada uma vende e o minimo que recebe (os mesmos nas duas), para a lista mostrar as duas executadas.
    public let sellAssetID: String
    public let buyAssetID: String
    public let sellAmount: BigUInt
    public let minimumBuy: BigUInt

    /// O que a rede ja mostrou. Executar e para sempre: uma vez verdadeiro, fica.
    public var oneInchFilled = false
    /// A faixa da gemea da 1inch fechada na rede sem a palavra 1 (cancelada pelo dono, ou encerrada por fora): nao executa
    /// mais. Sozinho nao quer dizer "fechada sem executar": a palavra 3 tambem e "executada e cancelada depois" (a corrida do
    /// cancelamento), e so a prova (`oneInchCancelProved`) separa as duas (revisao de 07/12/2026).
    public var oneInchClosed = false
    /// Quanto da da CoW a rede ja liquidou (so cresce).
    public var cowFilledAmount: BigUInt = 0
    /// A da CoW cancelada na rede (`invalidateOrder`).
    public var cowCancelledOnChain = false
    /// Quando a rede mostrou as duas executadas.
    public var bothFilledAt: Date?
    /// A transacao `cancelOrders` do dono para a da 1inch: a palavra 3 da faixa nao separa "cancelada" de "executada e depois
    /// cancelada", e a prova (`OneInchCancelOutcome`) precisa do bloco dela. Opcional para os registros de antes.
    public var oneInchCancelTx: String?
    /// A prova de que o cancelamento da 1inch chegou antes de qualquer execucao ja foi lida (`OneInchCancelOutcome.cancelledFirst`).
    /// Gravada na primeira prova: dali em diante, a palavra fechada basta, sem ler a rede de novo.
    public var oneInchCancelProved: Bool?
    /// O bloco em que duas fontes leram a faixa aberta, logo antes de montar o cancelamento (`OneInchCancelBase`): a prova le
    /// os `OrderFilled` dali ate o bloco do cancelamento, sem estado historico.
    public var oneInchCancelBase: OneInchCancelBase?
    /// A faixa fechou com bits que este app nao liga (outra carteira com a mesma frase): sem o cancelamento do dono guardado,
    /// nao ha como provar que nao executou antes.
    public var oneInchEndedElsewhere: Bool?
    /// A faixa da 1inch so com o bit 0 (a palavra 1) e nenhum `OrderFilled` desta ordem achado na rede (ainda): a palavra 1
    /// sozinha nao prova execucao, porque o `cancelOrder(makerTraits, hash)` avulso (pelo site da 1inch) liga o mesmo bit
    /// sem `OrderFilled` (pentest final de 07/12/2026). Encerrada na rede: executada, ou cancelada fora deste app. Vira
    /// `oneInchFilled` quando a busca de logs acha o `OrderFilled` nas duas fontes.
    public var oneInchEndedUnknown: Bool?
    /// A transacao `invalidateOrder` do dono para a da CoW e a base dela (`CoWCancelBase`): o `filledAmount` no maximo nao
    /// diz se a ordem executou antes, e a prova (`TradeStateReader.cowCancelOutcome`) precisa do bloco do cancelamento.
    public var cowCancelTx: String?
    public var cowCancelBase: CoWCancelBase?
    /// A prova de que o cancelamento da CoW chegou sem nenhum `Trade` desta ordem desde a base ja foi lida.
    public var cowCancelProved: Bool?
    /// A prova mostrou um `Trade` desta ordem entre a base e o cancelamento: a da CoW executou (em parte ou inteira) antes de
    /// ser cancelada, sem a leitura do `filledAmount` ter visto.
    public var cowFilledBeforeCancel: Bool?
    /// A ordem da 1inch das gemeas pode ter saido do aparelho? A mesma marca do registro dela (`OneInchOrderRecord.attempted`,
    /// 14/12/2026): falso, gravado antes do envio e ainda nao enviado; verdadeiro, gravado logo antes do POST; nil, os de
    /// antes e os gravados sem a marca (pode ter saido). Falso e sem envio em curso neste processo, a gemea nao liga nada
    /// (`OneInchOrderRecords.neverSent`): a da CoW, se foi, e uma ordem so dela.
    public var oneInchAttempted: Bool?

    public var id: String { cowUID }

    // Os registros de antes de 07/12/2026 trazem tambem `cowCancellation`, `cancellationSentAt`, `cancellationAccepted`,
    // `oneInchFilledAt` e `cancellationRefused`: o Codable ignora as chaves que nao conhece, e a proxima gravacao as tira.

    public init(walletID: UUID, chainID: String, cowUID: String, oneInchHash: String, oneInchSlot: UInt64, validTo: UInt32,
                sellAssetID: String, buyAssetID: String, sellAmount: BigUInt, minimumBuy: BigUInt) {
        self.walletID = walletID
        self.chainID = chainID
        self.cowUID = cowUID
        self.oneInchHash = oneInchHash
        self.oneInchSlot = oneInchSlot
        self.validTo = validTo
        self.sellAssetID = sellAssetID
        self.buyAssetID = buyAssetID
        self.sellAmount = sellAmount
        self.minimumBuy = minimumBuy
    }

    /// O que a lista mostra das duas.
    public enum Mark: Sendable, Equatable {
        /// Nenhuma executou: as duas valem, e as duas podem executar.
        case bothOpen
        /// A da 1inch executou e a da CoW ainda vale: o dono decide se a cancela.
        case oneInchFilledCowOpen
        /// A da CoW executou (em parte ou inteira) e a da 1inch ainda vale: so o cancelamento na rede a derruba.
        case stillValidOnOneInch
        /// As duas executaram: o dono vendeu o dobro.
        case bothFilled
        /// A da 1inch fechou na rede, mas ainda sem a prova de que nao executou antes do fechamento (a palavra 3 tambem e
        /// "executada e cancelada depois"), e a da CoW segue aberta: o par continua ligado, e a da CoW nao se edita nem se
        /// renova ate a prova (revisao de 07/12/2026).
        case oneInchClosedUnproven
        /// A da 1inch fechou na rede sem executar, com a prova (`oneInchCancelProved`), e a da CoW segue aberta sem execucao:
        /// a da CoW volta a ser uma ordem simples (sem a nota do dobro, com o Editar).
        case onlyCoWOpen
        /// A da CoW foi cancelada na rede, com a prova de que nao executou alem do que ja se sabia (`cowCancelProved`), e a
        /// da 1inch segue aberta: a da 1inch volta a ser uma ordem simples.
        case onlyOneInchOpen
        /// A da CoW foi cancelada na rede (o `filledAmount` no maximo) e ainda nao ha a prova de que nao executou antes: o
        /// maximo apaga o que foi preenchido. A da 1inch segue aberta e ligada ao par, sem afirmar que a da CoW nao executou.
        case cowCancelledUnproven
        /// Nada mais a fazer (canceladas, vencidas, uma executou e a outra morreu).
        case settled
    }

    public var cowFilled: Bool { !cowFilledAmount.isZero || cowFilledBeforeCancel == true }

    /// A da 1inch fechou na rede com a prova de que nao executou antes.
    public var oneInchClosedProved: Bool { oneInchClosed && oneInchCancelProved == true }

    public var mark: Mark {
        if oneInchFilled && cowFilled { return .bothFilled }
        if oneInchFilled { return cowCancelledOnChain ? .settled : .oneInchFilledCowOpen }
        // Fechada sem prova, com a da CoW ainda valendo: a da 1inch pode ter executado antes do cancelamento.
        if oneInchClosed && !oneInchClosedProved && !cowCancelledOnChain { return .oneInchClosedUnproven }
        if cowFilled { return oneInchClosed ? .settled : .stillValidOnOneInch }
        if oneInchClosed && cowCancelledOnChain { return .settled }
        if oneInchClosed { return .onlyCoWOpen }
        if cowCancelledOnChain { return cowCancelProved == true ? .onlyOneInchOpen : .cowCancelledUnproven }
        return .bothOpen
    }

    /// Quando o registro pode sair, com o prazo pelo relogio de `now` (so os testes; o app passa a hora da rede).
    public func retired(now: Date) -> Bool {
        retired(now: now, chainTime: now)
    }

    /// Quando o registro pode sair: as duas executadas ficam 7 dias na lista; as duas encerradas na rede, ou uma executada e a
    /// outra cancelada na rede, ja; senao, 1 hora depois do prazo, pela hora da rede (`chainTime`, o menor tempo do ultimo bloco de duas fontes, como
    /// `SendEngine.expiry`), e nao pelo relogio do aparelho, que pode estar adiantado. Sem a hora da rede, o prazo nao
    /// aposenta nada (revisao de 07/12/2026).
    public func retired(now: Date, chainTime: Date?) -> Bool {
        if let bothFilledAt { return now.timeIntervalSince(bothFilledAt) > 7 * 86_400 }
        if mark == .settled { return true }
        guard let chainTime else { return false }
        return chainTime.timeIntervalSince1970 > TimeInterval(validTo) + 3_600
    }

    /// O UID da CoW em bytes, so se for um UID de 56 bytes.
    public var cowUIDBytes: [UInt8]? {
        guard cowUID.hasPrefix("0x"), let bytes = Hex.decode(cowUID), bytes.count == CoWProtocol.uidLength else { return nil }
        return bytes
    }
}

/// O que o vigia decide com uma leitura da rede, sem rede: o mesmo para a lista aberta e para a checagem de segundo plano.
/// Ele so le e avisa: nunca envia nem assina nada.
public enum DualLimitTwinWatch {
    /// O que a rede disse agora: `filledAmount(uid)` da CoW (o maximo quando cancelada na rede) e a palavra da faixa da 1inch.
    public struct Reading: Sendable, Equatable {
        public let cowFilledAmount: BigUInt
        public let oneInchSlotWord: BigUInt
        /// Um `OrderFilled` desta ordem foi achado na rede, nas duas fontes: so com ele a palavra 1 conta como executada.
        public let oneInchFillProved: Bool

        public init(cowFilledAmount: BigUInt, oneInchSlotWord: BigUInt, oneInchFillProved: Bool = false) {
            self.cowFilledAmount = cowFilledAmount
            self.oneInchSlotWord = oneInchSlotWord
            self.oneInchFillProved = oneInchFillProved
        }
    }

    /// O registro com a leitura aplicada (o que executou fica executado).
    public static func apply(_ reading: Reading, to twin: DualLimitTwin, now: Date) -> DualLimitTwin {
        var twin = twin
        switch OneInchNonces.state(ofWord: reading.oneInchSlotWord) {
        // A palavra 1 sozinha nao prova execucao (o `cancelOrder` avulso liga o mesmo bit): executada so com o `OrderFilled`
        // achado; sem ele, encerrada na rede, sem dizer como (pentest final de 07/12/2026).
        case .filled:
            if reading.oneInchFillProved {
                twin.oneInchFilled = true
            } else if !twin.oneInchFilled {
                twin.oneInchClosed = true
                twin.oneInchEndedUnknown = true
            }
        // A palavra 3 tambem e "executada e cancelada depois" (a corrida do cancelamento): fechada de qualquer jeito, e a prova
        // de que nao executou vem do bloco do cancelamento (`report`, `OneInchCancelOutcome`). Sem ela, a marca e
        // `oneInchClosedUnproven`, nunca `onlyCoWOpen`.
        case .cancelled: twin.oneInchClosed = true
        case .endedElsewhere:
            twin.oneInchClosed = true
            twin.oneInchEndedElsewhere = true
        case .open: break
        }
        if reading.cowFilledAmount == BigUInt.uint256Max {
            twin.cowCancelledOnChain = true
        } else if reading.cowFilledAmount > twin.cowFilledAmount {
            twin.cowFilledAmount = reading.cowFilledAmount
        }
        if twin.oneInchFilled, twin.cowFilled, twin.bothFilledAt == nil { twin.bothFilledAt = now }
        return twin
    }
}

extension DualLimitTwin {
    /// Duas copias confiaveis do mesmo registro juntas (a dos metadados e a que o motor devolveu da leitura da rede): o que a
    /// rede ja mostrou so cresce.
    public func merging(_ other: DualLimitTwin) -> DualLimitTwin {
        guard other.id == id else { return self }
        var out = self
        out.oneInchFilled = oneInchFilled || other.oneInchFilled
        out.oneInchClosed = oneInchClosed || other.oneInchClosed
        out.cowFilledAmount = max(cowFilledAmount, other.cowFilledAmount)
        out.cowCancelledOnChain = cowCancelledOnChain || other.cowCancelledOnChain
        if out.bothFilledAt == nil { out.bothFilledAt = other.bothFilledAt }
        if out.oneInchCancelTx == nil { out.oneInchCancelTx = other.oneInchCancelTx }
        // A base anda junto com a transacao: so vem da outra copia quando a transacao e a mesma.
        if out.oneInchCancelBase == nil, out.oneInchCancelTx == other.oneInchCancelTx { out.oneInchCancelBase = other.oneInchCancelBase }
        if oneInchCancelProved == true || other.oneInchCancelProved == true { out.oneInchCancelProved = true }
        if oneInchEndedElsewhere == true || other.oneInchEndedElsewhere == true { out.oneInchEndedElsewhere = true }
        if oneInchEndedUnknown == true || other.oneInchEndedUnknown == true { out.oneInchEndedUnknown = true }
        if out.cowCancelTx == nil { out.cowCancelTx = other.cowCancelTx }
        if out.cowCancelBase == nil, out.cowCancelTx == other.cowCancelTx { out.cowCancelBase = other.cowCancelBase }
        if cowCancelProved == true || other.cowCancelProved == true { out.cowCancelProved = true }
        if cowFilledBeforeCancel == true || other.cowFilledBeforeCancel == true { out.cowFilledBeforeCancel = true }
        out.oneInchAttempted = Self.attempted(oneInchAttempted, other.oneInchAttempted)
        return out
    }

    /// A marca de envio da 1inch de duas copias (14/12/2026): "pode ter saido" ganha de "nao saiu" (verdadeiro, depois nil).
    static func attempted(_ a: Bool?, _ b: Bool?) -> Bool? {
        if a == true || b == true { return true }
        if a == nil || b == nil { return nil }
        return false
    }

    /// Guarda o registro das gemeas no lugar do de mesmo id (o `addSigning` do iOS e o `gravarRegistro` do Android). A marca
    /// de que a da 1inch pode ter saido (`oneInchAttempted`) nunca volta a "nao saiu": o "Enviar de novo" grava outra vez
    /// antes do envio (14/12/2026).
    public static func adding(_ twin: DualLimitTwin, to twins: [DualLimitTwin]?) -> [DualLimitTwin] {
        var twin = twin
        let list = twins ?? []
        // Pentest de 15/12/2026, B2: so herda a marca da MESMA ordem da 1inch. O id e o UID da CoW; uma gemea nova da 1inch
        // (outro hash) para a mesma CoW nao herda o "pode ter saido" da antiga, que fazia a nova, que nunca saiu, valer como
        // ordem viva.
        if twin.oneInchAttempted == false, let stored = list.first(where: { $0.id == twin.id }), stored.oneInchAttempted != false,
           stored.oneInchHash.lowercased() == twin.oneInchHash.lowercased() {
            twin.oneInchAttempted = stored.oneInchAttempted
        }
        return list.filter { $0.id != twin.id } + [twin]
    }

    /// Os registros guardados depois de uma leitura (a lista aberta, no iOS e no Android): `read`, os ids que foram ao motor
    /// (so das redes que responderam); `returned`, o que ele devolveu (sem os aposentados). Junta por id, sem trocar a lista
    /// inteira: o lido e devolvido e atualizado (`merging` com o guardado agora); o lido e nao devolvido saiu (aposentado); o
    /// resto fica como esta (uma gemea gravada durante a leitura nao some). O que voltou e ja nao esta guardado (tirado
    /// durante a leitura) nao volta, e nada fica de uma carteira fora de `wallets` (removida durante a leitura). A gemea cuja
    /// ordem da 1inch nunca saiu do aparelho (`OneInchOrderRecords.neverSent`, 14/12/2026) sai tambem.
    public static func afterRead(_ current: [DualLimitTwin], read: Set<String>, returned: [DualLimitTwin],
                                 wallets: Set<UUID>, state: OneInchOrderRecords.SendState = .shared) -> [DualLimitTwin] {
        let fresh = Dictionary(returned.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return current.compactMap { twin in
            guard wallets.contains(twin.walletID), !OneInchOrderRecords.neverSent(twin, state: state) else { return nil }
            // A copia lida de outra ordem da 1inch (o mesmo UID da CoW, outro hash: gravada de novo durante a leitura) nao
            // decide nada desta: fica a guardada (pentest de 15/12/2026, B1/B2).
            if let updated = fresh[twin.id] {
                return updated.oneInchHash.lowercased() == twin.oneInchHash.lowercased() ? updated.merging(twin) : twin
            }
            return read.contains(twin.id) ? nil : twin
        }
    }

    /// A rede do registro, so se for uma rede da lista.
    public var chain: Chain? { Chain.all.first { $0.id == chainID } }

    /// O dono, tirado do UID da CoW (bytes 32 a 52).
    public var owner: EVMAddress? { cowUIDBytes.flatMap { CoWProtocol.owner(ofUID: $0) } }
}

extension DualLimitTwinWatch {
    /// O que o vigia viu numa passada, alem dos registros: o que vira aviso para o dono (`LimitOrderWatch` no iOS,
    /// `VigiaDeOrdens` no Android, so nas carteiras sem passphrase).
    public enum Event: Sendable, Equatable {
        /// A da 1inch executou e a da CoW ainda vale (a CoW a lista aberta): o aviso diz que ela pode ser cancelada pelo app.
        /// O lado da CoW e o aviso de executada de sempre, com o texto da gemea quando a da 1inch segue aberta (`oneInchOpen`).
        case oneInchFilled(cowUID: String)
        /// A faixa da 1inch fechou so com o bit 0 e sem `OrderFilled` achado (a checagem de segundo plano nao guarda o hash
        /// da ordem e nao tem como procurar): executada, ou cancelada fora deste app. A da CoW ainda vale. O aviso diz isso,
        /// sem afirmar que executou.
        case oneInchEnded(cowUID: String)
    }

    public struct Report: Sendable, Equatable {
        public let twins: [DualLimitTwin]
        public let events: [Event]
        /// Os UIDs (minusculos) das gemeas cuja da 1inch a rede mostrou aberta nesta passada: o aviso de executada da CoW diz
        /// que a da 1inch ainda vale.
        public let oneInchOpen: Set<String>
        /// Os UIDs (minusculos) das gemeas cuja da 1inch nao esta provadamente encerrada sem executar (aberta, executada,
        /// fechada sem prova, ou sem resposta da rede): o aviso de executada da CoW diz que a da 1inch pode ter executado
        /// tambem ou ainda valer (revisao de 07/12/2026).
        public let oneInchMayLive: Set<String>
        /// A hora de cada rede lida nesta passada (o id da rede): o prazo das copias do segundo plano sai por ela
        /// (`DualLimitTwinWatchEntry.retired`). Rede sem resposta nao aparece.
        public let chainTimes: [String: Date]

        public init(twins: [DualLimitTwin], events: [Event], oneInchOpen: Set<String>, oneInchMayLive: Set<String> = [],
                    chainTimes: [String: Date] = [:]) {
            self.twins = twins
            self.events = events
            self.oneInchOpen = oneInchOpen
            self.oneInchMayLive = oneInchMayLive
            self.chainTimes = chainTimes
        }
    }

    /// O vigia, o mesmo para o motor (a lista aberta) e para a checagem de segundo plano: para cada registro (so os de `chain`,
    /// se dada), le na rede a CoW e a faixa da 1inch. Nunca envia nem assina nada. As ordens ja estao assinadas: o vigia segue
    /// onde o contrato da 1inch existe (`OneInchProtocol.deployed`), tambem com o interruptor desligado numa versao futura. Sem
    /// resposta da rede, o registro volta como veio. Os que venceram (`retired`) voltam como vieram, para quem chamou tira-los.
    /// `cowOpen`: a CoW lista a ordem como aberta (nil sem resposta, ou quem chamou nao avisa): o aviso da 1inch executada so
    /// sai com ela aberta, e volta na proxima passada se a CoW nao respondeu. `cancelOutcome`: a prova do cancelamento da
    /// 1inch do dono (`oneInchCancelTx` e a base `oneInchCancelBase`) quando a faixa esta fechada sem ser a palavra 1; sem
    /// prova (a rede nao respondeu, o bloco ainda nao e definitivo, ou nao ha cancelamento do dono guardado), a da 1inch fica
    /// fechada sem prova (`oneInchClosedUnproven`). `chainTime`: a hora da rede para o prazo (nil: o prazo nao aposenta).
    public static func report(
        _ twins: [DualLimitTwin], chain only: Chain? = nil, now: Date = Date(), chainTime clock: Date?,
        filled: @Sendable (Chain, [UInt8]) async throws -> BigUInt,
        slotWord: @Sendable (Chain, EVMAddress, UInt64) async throws -> BigUInt,
        cowOpen: @Sendable (Chain, [UInt8]) async -> Bool? = { _, _ in nil },
        cancelOutcome: @Sendable (Chain, EVMAddress, DualLimitTwin) async -> OneInchCancelProof? = { _, _, _ in nil },
        oneInchFill: @Sendable (Chain, EVMAddress, DualLimitTwin) async -> Bool? = { _, _, _ in nil },
        cowCancelOutcome: @Sendable (Chain, EVMAddress, DualLimitTwin) async -> OneInchCancelProof? = { _, _, _ in nil }
    ) async -> Report {
        var out = [DualLimitTwin]()
        var events = [Event]()
        var open = Set<String>()
        var mayLive = Set<String>()
        for twin in twins {
            guard let chain = twin.chain, only.map({ $0.id == chain.id }) ?? true, OneInchProtocol.deployed(chain),
                  let uid = twin.cowUIDBytes, let owner = twin.owner, OneInchNonces.slotRange.contains(twin.oneInchSlot),
                  !twin.retired(now: now, chainTime: clock)
            else {
                out.append(twin)
                continue
            }
            guard let cowFilled = try? await filled(chain, uid), let word = try? await slotWord(chain, owner, twin.oneInchSlot) else {
                if !twin.oneInchClosedProved { mayLive.insert(twin.cowUID.lowercased()) }
                out.append(twin)
                continue
            }
            // A palavra 1 (so o bit 0) e ainda sem prova: a busca do `OrderFilled` desta ordem, nas duas fontes. Achado, executou;
            // sem achar ou sem resposta, encerrada na rede sem dizer como, e a busca volta na proxima passada.
            var fillProved = false
            if OneInchNonces.state(ofWord: word) == .filled, !twin.oneInchFilled {
                fillProved = await oneInchFill(chain, owner, twin) == true
            }
            var updated = apply(.init(cowFilledAmount: cowFilled, oneInchSlotWord: word, oneInchFillProved: fillProved), to: twin, now: now)
            if OneInchNonces.state(ofWord: word) == .open { open.insert(twin.cowUID.lowercased()) }
            // A da CoW cancelada na rede, com o cancelamento do dono e a base guardados: a prova de que nenhum `Trade` dela
            // veio antes. Executou antes, conta como executada; sem resposta, fica cancelada sem prova e tenta na proxima.
            if updated.cowCancelledOnChain, updated.cowCancelProved != true, updated.cowFilledBeforeCancel != true,
               updated.cowCancelTx != nil, updated.cowCancelBase != nil {
                switch await cowCancelOutcome(chain, owner, updated) {
                case .filledFirst?:
                    updated.cowFilledBeforeCancel = true
                    if updated.oneInchFilled, updated.bothFilledAt == nil { updated.bothFilledAt = now }
                case .cancelledFirst?:
                    updated.cowCancelProved = true
                case nil:
                    break
                }
            }
            // A faixa fechada (os bits 0 e 1, ou encerrada por fora) com o cancelamento do dono e a base guardados: a prova de
            // que ele chegou antes de qualquer execucao. Executou antes, conta como executada; sem resposta, fica fechada sem
            // prova e tenta na proxima. Provada uma vez, nao le de novo.
            let state = OneInchNonces.state(ofWord: word)
            if state == .cancelled || state == .endedElsewhere, !updated.oneInchFilled, updated.oneInchCancelProved != true,
               updated.oneInchCancelTx != nil, updated.oneInchCancelBase != nil,
               let hash = Hex.decode(updated.oneInchHash), hash.count == 32 {
                switch await cancelOutcome(chain, owner, updated) {
                case .filledFirst?:
                    updated.oneInchFilled = true
                    if updated.cowFilled, updated.bothFilledAt == nil { updated.bothFilledAt = now }
                case .cancelledFirst?:
                    updated.oneInchCancelProved = true
                case nil:
                    break
                }
            }
            if updated.oneInchFilled, !updated.cowCancelledOnChain, await cowOpen(chain, uid) == true {
                events.append(.oneInchFilled(cowUID: twin.cowUID.lowercased()))
            } else if updated.oneInchEndedUnknown == true, !updated.oneInchFilled, !updated.cowCancelledOnChain,
                      await cowOpen(chain, uid) == true {
                events.append(.oneInchEnded(cowUID: twin.cowUID.lowercased()))
            }
            if !updated.oneInchClosedProved { mayLive.insert(twin.cowUID.lowercased()) }
            out.append(updated)
        }
        return Report(twins: out, events: events, oneInchOpen: open, oneInchMayLive: mayLive)
    }
}

extension DualLimitTwinWatch {
    /// O vigia com o prazo pelo relogio de `now` (so os testes: a lista aberta e a checagem de segundo plano passam a hora
    /// da rede).
    public static func report(
        _ twins: [DualLimitTwin], chain only: Chain? = nil, now: Date = Date(),
        filled: @Sendable (Chain, [UInt8]) async throws -> BigUInt,
        slotWord: @Sendable (Chain, EVMAddress, UInt64) async throws -> BigUInt,
        cowOpen: @Sendable (Chain, [UInt8]) async -> Bool? = { _, _ in nil },
        cancelOutcome: @Sendable (Chain, EVMAddress, DualLimitTwin) async -> OneInchCancelProof? = { _, _, _ in nil },
        oneInchFill: @Sendable (Chain, EVMAddress, DualLimitTwin) async -> Bool? = { _, _, _ in nil },
        cowCancelOutcome: @Sendable (Chain, EVMAddress, DualLimitTwin) async -> OneInchCancelProof? = { _, _, _ in nil }
    ) async -> Report {
        await report(twins, chain: only, now: now, chainTime: now, filled: filled, slotWord: slotWord, cowOpen: cowOpen,
                     cancelOutcome: cancelOutcome, oneInchFill: oneInchFill, cowCancelOutcome: cowCancelOutcome)
    }
}

/// O que a prova do cancelamento da 1inch disse (`TradeStateReader.oneInchCancelOutcome`, aqui sem rede).
public enum OneInchCancelProof: Sendable, Equatable {
    case cancelledFirst
    case filledFirst
}

/// O bloco em que duas fontes leram a faixa da 1inch aberta (o bit 0 desligado), fixado pelo hash, logo antes de montar o
/// cancelamento (`planOneInchCancel`). A prova do cancelamento le so os `OrderFilled` desta ordem do bloco seguinte ate o do
/// cancelamento (`eth_getLogs`), sem pedir estado historico, que os RPCs publicos da Arbitrum e da BNB Chain apagam em
/// segundos (revisao de 07/12/2026).
public struct OneInchCancelBase: Codable, Equatable, Sendable {
    public let number: UInt64
    /// O hash do bloco (hex minusculo com `0x`).
    public let hash: String

    public init(number: UInt64, hash: String) {
        self.number = number
        self.hash = hash.lowercased()
    }
}

/// O bloco em que duas fontes leram o `filledAmount(uid)` da ordem da CoW, igual nas duas e fixado pelo hash, logo antes de
/// montar o `invalidateOrder` (pentest final de 07/12/2026). O cancelamento grava o maximo por cima do que havia: a prova le
/// os `Trade` desta ordem do bloco seguinte ate o do cancelamento, e `filled` diz quanto ja tinha saido ate a base.
public struct CoWCancelBase: Codable, Equatable, Sendable {
    public let number: UInt64
    /// O hash do bloco (hex minusculo com `0x`).
    public let hash: String
    /// O `filledAmount(uid)` na base (o maximo: a ordem ja estava cancelada na rede, e nada se prova).
    public let filled: BigUInt

    public init(number: UInt64, hash: String, filled: BigUInt) {
        self.number = number
        self.hash = hash.lowercased()
        self.filled = filled
    }
}

/// A copia minima de uma gemea para a checagem de segundo plano: so o que o vigia precisa para ler a rede e avisar uma vez.
/// O arquivo dela mora fora dos metadados cifrados, sem integridade, e abre com o aparelho bloqueado: nada de assinatura, hash
/// da 1inch, ativos, valores ou carteira. O dono (para tirar as de uma carteira removida) sai do UID da CoW.
public struct DualLimitTwinWatchEntry: Codable, Equatable, Identifiable, Sendable {
    public let cowUID: String
    public let chainID: String
    public let oneInchSlot: UInt64
    public let validTo: UInt32
    /// O aviso da 1inch executada ja saiu (uma vez so).
    public var fillNotified: Bool?

    public var id: String { cowUID }

    public init(_ twin: DualLimitTwin) {
        cowUID = twin.cowUID
        chainID = twin.chainID
        oneInchSlot = twin.oneInchSlot
        validTo = twin.validTo
        // Ja executada (ou encerrada) quando entrou: a lista ja mostrou, e o aviso nao sai agora.
        fillNotified = twin.oneInchFilled || twin.oneInchEndedUnknown == true ? true : nil
    }

    /// O registro que o vigia le: o que o arquivo guarda, sem os campos que ele nao precisa.
    public var twin: DualLimitTwin {
        DualLimitTwin(walletID: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)), chainID: chainID, cowUID: cowUID,
                      oneInchHash: "", oneInchSlot: oneInchSlot, validTo: validTo, sellAssetID: "", buyAssetID: "",
                      sellAmount: 0, minimumBuy: 0)
    }

    /// O teto de tempo da copia, pelo relogio do aparelho: 30 dias depois do prazo. So para o arquivo nao crescer sem fim;
    /// quem decide antes disso e a leitura da rede.
    public static let clockCeiling: TimeInterval = 30 * 86_400

    /// Pode sair do arquivo: o aviso da 1inch ja saiu, ou a leitura da rede mostrou que nao ha mais o que avisar (o prazo
    /// passado pela hora da rede, `chainTime`; a da 1inch fechada; a da CoW cancelada na rede; as duas executadas). O relogio
    /// do aparelho nao aposenta no prazo (adiantado, tirava do vigia uma ordem viva; pentest final de 07/12/2026): so o teto
    /// largo de 30 dias depois dele.
    public func retired(after twin: DualLimitTwin?, now: Date, chainTime: Date?) -> Bool {
        if now.timeIntervalSince1970 > TimeInterval(validTo) + Self.clockCeiling || fillNotified == true { return true }
        guard let twin else { return false }
        // A da 1inch encerrada sem prova de execucao (`oneInchEndedUnknown`) ainda tem aviso a dar: fica ate ele sair.
        return twin.retired(now: now, chainTime: chainTime) || twin.bothFilledAt != nil
            || (twin.oneInchClosed && twin.oneInchEndedUnknown != true) || twin.cowCancelledOnChain
    }

    /// As copias de antes desta versao (o registro inteiro) passam a minimas. A execucao que ja estava no registro antigo nao
    /// vira aviso agora.
    public static func migrating(_ twins: [DualLimitTwin]?) -> [DualLimitTwinWatchEntry] {
        (twins ?? []).map(DualLimitTwinWatchEntry.init)
    }

    /// As chaves das copias de antes de 07/12/2026 (o cancelamento da CoW assinado e o envio dele). O Codable as ignora na
    /// leitura; o arquivo que ainda as tem e gravado de novo na primeira leitura, sem elas.
    public static let legacyKeys = ["cowCancellation", "cancellationSentAt", "cancellationAccepted", "refusalNotified", "oneInchFilledAt"]

    /// O arquivo do segundo plano ainda traz alguma chave de antes (`legacyKeys`)?
    public static func hasLegacyFields(_ data: Data) -> Bool {
        legacyKeys.contains { data.range(of: Data("\"\($0)\"".utf8)) != nil }
    }

    /// O dono, tirado do UID da CoW.
    public var owner: EVMAddress? { twin.owner }
}
