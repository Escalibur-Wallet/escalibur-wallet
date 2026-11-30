import Foundation

/// O registro de toques (pedido do dono, 24/11/2026, e PEDIDO-COMPLETO 7.4): cada vez que o iPhone encosta na
/// Escalibur Cold, o app anota o que foi pedido, quanto tempo levou, quantos bytes e mensagens foram e voltaram,
/// como terminou e se so voltou o que aquele pedido espera. Serve para auditar o NFC sem equipamento. A leitura da
/// assinatura pela camera (os QR cifrados do aparelho) entra tambem, como uma linha sem contadores do canal.
///
/// O que nunca entra: conteudo de mensagem, chave (publica ou privada, inclusive a da volta por QR), endereco, codigo de
/// pareamento, credencial, bytes de quadro. So nomes de mensagem do protocolo, contagens, as pontas do `pedido_id` e o
/// motivo de um codigo que nao abriu. Fica so neste aparelho (fora do backup), por 90 dias.

/// O que o toque foi fazer.
public enum ColdTapPurpose: String, Sendable, Codable, Equatable, CaseIterable {
    /// Parear: o pedido de conexao, o codigo e a gravacao da conexao (3 toques ou mais).
    case pairing
    /// Ler as chaves publicas das contas (2 toques: o pedido e, depois da licenca no aparelho, a busca).
    case readAccounts
    /// Assinar, toque 1: entregar o pedido completo (PEDIDO-COMPLETO 2.1).
    case signDeliver
    /// Assinar, a volta: ler pela camera os QR cifrados com a assinatura (ou a recusa) que o aparelho mostra. Nao e um
    /// toque: o NFC fica desligado. Substitui o antigo toque 2 (`signFetch`, que saiu com a volta por QR em 26/11/2026).
    case signScan
    /// Conferir no aparelho o endereco de recebimento (1 toque; o aparelho mostra o dele, o dono compara).
    case checkAddress
    /// Mandar a foto da tela inicial e do bloqueio (1 toque; outro se o primeiro cair no meio). So o Confirmar no aparelho grava.
    case sendPicture
}

/// Como o toque terminou.
public enum ColdTapOutcome: String, Sendable, Codable, Equatable {
    /// Fez o que tinha de fazer naquele toque (inclusive "agora confirme no aparelho").
    case completed
    /// O iPhone saiu de perto antes do fim (o campo caiu no meio de uma troca).
    case movedAway
    /// Nenhum aparelho respondeu, ou ele respondeu "fora de hora" (sem a tela de conexao aberta).
    case noResponse
    /// Respondeu algo que nao e uma Escalibur Cold, ou outra Escalibur Cold que nao esta pareada com este app.
    case wrongDevice
    /// O iOS encerrou a leitura pelo prazo (cerca de 20 s por toque).
    case timedOut
    /// O dono fechou a folha do NFC.
    case cancelled
    /// O aparelho recusou na tela dele.
    case declined
    /// O aparelho ainda nao deixou este iPhone ler os enderecos: pede a licenca na tela quando o iPhone sai, e o
    /// proximo toque le (NFC-FORMATO 7.2, item 5).
    case needsPermission
    /// Erro do protocolo ou do aparelho.
    case failed
}

/// Uma conferencia automatica do toque.
public struct ColdTapCheck: Sendable, Codable, Equatable {
    public enum Kind: String, Sendable, Codable, Equatable {
        /// Do aparelho so vieram mensagens do conjunto daquele pedido.
        case onlyExpectedMessages
        /// Cada mensagem, e o toque inteiro, dentro do tamanho que aquele pedido espera.
        case sizesWithinBounds
        /// O resultado da assinatura tem o tamanho que o app calculou antes do toque (PEDIDO-COMPLETO 7.4, item 2).
        case resultSizeExpected
    }

    public let kind: Kind
    public let passed: Bool
    /// O que nao bateu, pelo nome do protocolo (nunca o conteudo). Vazio quando passou.
    public let detail: [String]

    public init(kind: Kind, passed: Bool, detail: [String]) {
        self.kind = kind
        self.passed = passed
        self.detail = detail
    }
}

/// Um toque no registro.
public struct ColdTapRecord: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    /// A carteira fria a que o toque pertence. Nil num pareamento que nao chegou ao fim (ainda nao ha carteira).
    public var walletID: UUID?
    public let startedAt: Date
    /// Em segundos, pelo relogio monotono.
    public let duration: Double
    public let purpose: ColdTapPurpose
    /// O numero do toque dentro do pedido (1, 2, 3...).
    public let step: Int
    public let outcome: ColdTapOutcome
    public let counters: ColdTapCounters
    public let checks: [ColdTapCheck]
    /// Do que era o pedido, em poucas palavras ("Envio de 0,0025 BTC"), sem endereco. So nos toques de assinar.
    public var context: String?
    /// As pontas do identificador do pedido (o SHA-256 do pacote, PEDIDO-COMPLETO 3.1), para casar entrega e leitura.
    public var orderID: String?
    /// Na leitura da volta: por que um conjunto de quadros nao abriu ("aead", "conflito", "resposta"), na ordem. Sem bytes.
    public var returnNotes: [String]?

    public init(id: UUID = UUID(), walletID: UUID?, startedAt: Date, duration: Double, purpose: ColdTapPurpose, step: Int,
                outcome: ColdTapOutcome, counters: ColdTapCounters, expectedResultBytes: ClosedRange<Int>? = nil,
                resultBytes: Int? = nil, context: String? = nil, orderID: String? = nil, returnNotes: [String]? = nil) {
        self.id = id
        self.walletID = walletID
        self.startedAt = startedAt
        self.duration = duration
        self.purpose = purpose
        self.step = step
        self.outcome = outcome
        self.counters = counters
        var checks = ColdTapAudit.checks(purpose: purpose, counters: counters)
        if let expectedResultBytes, let resultBytes {
            let fits = expectedResultBytes.contains(resultBytes)
            checks.append(ColdTapCheck(kind: .resultSizeExpected, passed: fits,
                                       detail: fits ? [] : ["\(resultBytes) B, esperado \(expectedResultBytes.lowerBound) a \(expectedResultBytes.upperBound) B"]))
        }
        self.checks = checks
        self.context = context
        self.orderID = orderID
        self.returnNotes = returnNotes
    }

    public var passedAllChecks: Bool { checks.allSatisfy(\.passed) }

    /// O mesmo registro com a conferencia do tamanho do resultado (a leitura da volta de uma assinatura).
    public func addingResultCheck(expected: ClosedRange<Int>, actual: Int) -> ColdTapRecord {
        ColdTapRecord(id: id, walletID: walletID, startedAt: startedAt, duration: duration, purpose: purpose, step: step, outcome: outcome,
                      counters: counters, expectedResultBytes: expected, resultBytes: actual, context: context, orderID: orderID,
                      returnNotes: returnNotes)
    }
}

/// As conferencias: o que cada pedido pode trazer do aparelho e de que tamanho.
public enum ColdTapAudit {
    /// As mensagens do canal THP (sem cifra), pelos nomes com que o `ColdDevice` as anota.
    static let channelFromDevice: Set<String> = ["ChannelAllocationResponse", "HandshakeInitiationResponse", "HandshakeCompletionResponse",
                                                 "TransportError"]

    /// O que o aparelho pode mandar em cada pedido. `Failure` e a recusa na tela, e conta como esperada.
    public static func expectedFromDevice(_ purpose: ColdTapPurpose) -> Set<String> {
        let common: Set<String> = channelFromDevice.union(["buttonRequest", "failure", "thpEndResponse"])
        switch purpose {
        case .pairing:
            return common.union(["thpPairingRequestApproved", "thpCodeEntryCommitment", "thpCodeEntryCpaceTrezor", "thpCodeEntrySecret",
                                 "thpCredentialResponse"])
        case .readAccounts:
            return common.union(["success", "features", "publicKey", "ethereumPublicKey", "address", "ethereumAddress",
                                 "solanaPublicKey", "solanaAddress", "tronAddress", "rippleAddress", "stellarAddress", "cardanoPublicKey",
                                 "nearPublicKey", "nearAddress", "aptosPublicKey", "aptosAddress", "suiPublicKey", "suiAddress",
                                 "tonPublicKey", "tonAddress", "polkadotPublicKey", "polkadotAddress"])
        case .checkAddress:
            return common.union(["success", "address", "ethereumAddress", "solanaAddress", "tronAddress", "rippleAddress", "stellarAddress",
                                 "cardanoAddress"])
        case .signDeliver:
            return common.union(ColdOrderWire.deliveryReplies)
        case .sendPicture:
            return common.union(ColdPictureWire.replies)
        // Pela camera nada passa pelo canal: os contadores ficam vazios.
        case .signScan:
            return common
        }
    }

    /// O teto de cada mensagem do aparelho, em bytes (o protobuf decifrado; nas do canal, os dados do quadro). Folga
    /// larga sobre o tamanho real: a conferencia pega mensagem fora de proporcao, nao a diferenca de um campo.
    public static func maximumBytes(_ name: String) -> Int {
        switch name {
        case "ChannelAllocationResponse", "HandshakeInitiationResponse": return 128
        case "HandshakeCompletionResponse", "TransportError": return 64
        case "buttonRequest", "thpPairingRequestApproved", "thpEndResponse": return 64
        case "thpCodeEntryCommitment", "thpCodeEntryCpaceTrezor", "thpCodeEntrySecret": return 64
        case "success", "address", "ethereumAddress", "solanaAddress", "tronAddress", "rippleAddress", "stellarAddress": return 256
        case "cardanoAddress": return 256
        case "nearPublicKey", "nearAddress", "aptosPublicKey", "aptosAddress", "suiPublicKey", "suiAddress", "tonPublicKey", "tonAddress",
             "polkadotPublicKey", "polkadotAddress":
            return 256
        case "failure", "publicKey", "ethereumPublicKey", "thpCredentialResponse", "solanaPublicKey", "cardanoPublicKey": return 512
        case "features": return 2048
        case "escaliburImagemEstado": return ColdPictureWire.maximumBytes(name)
        default: return ColdOrderWire.maximumBytes(name)
        }
    }

    /// O teto do toque inteiro, somando o que veio do aparelho.
    public static func maximumTapBytes(_ purpose: ColdTapPurpose) -> Int {
        switch purpose {
        case .pairing: return 4096
        case .readAccounts: return 8192
        case .checkAddress: return 4096
        case .signDeliver: return 4096
        // So estados pequenos voltam: a foto vai, nada dela volta.
        case .sendPicture: return 4096
        // A volta vem pela camera, fora do canal: nada do aparelho pelo NFC.
        case .signScan: return 0
        }
    }

    public static func checks(purpose: ColdTapPurpose, counters: ColdTapCounters) -> [ColdTapCheck] {
        let expected = expectedFromDevice(purpose)
        let unexpected = counters.messagesFromDevice.map(\.name).filter { !expected.contains($0) }
        var oversized = counters.messagesFromDevice.filter { $0.bytes > maximumBytes($0.name) }.map { "\($0.name) \($0.bytes) B" }
        if counters.messageBytesFromDevice > maximumTapBytes(purpose) {
            oversized.append("total \(counters.messageBytesFromDevice) B")
        }
        return [
            ColdTapCheck(kind: .onlyExpectedMessages, passed: unexpected.isEmpty, detail: Array(Set(unexpected)).sorted()),
            ColdTapCheck(kind: .sizesWithinBounds, passed: oversized.isEmpty, detail: oversized),
        ]
    }
}

/// Onde o registro mora: so na memoria da sessao da fria (decisao do dono, 29/11/2026). Nada vai para o disco: o registro
/// abre quando o app destrava (`open`) e some inteiro quando o app trava, vai para o fundo alem do prazo ou fecha (`close`).
/// Fechado, nada e lido nem anotado. Toque com mais de 90 dias ou alem do teto sai na proxima anotacao ou leitura.
public actor ColdTapLogStore {
    public static let retention: TimeInterval = 90 * 86_400
    /// Teto de linhas: um registro que so cresce seria memoria sem fim.
    public static let maximumRecords = 2000

    /// Fechado: o registro nao abre.
    public struct Locked: Error, Equatable {}

    private let now: @Sendable () -> Date
    private var records: [ColdTapRecord]?
    /// A ordem dos travar e destravar que o app manda: um pedido mais velho que chegue depois nao desfaz o mais novo.
    private var epoch: UInt64 = 0

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// Destravou: o registro abre vazio (ou segue o que ja estava aberto nesta sessao).
    public func open(epoch: UInt64? = nil) {
        guard accepts(epoch) else { return }
        if records == nil { records = [] }
    }

    /// Travou: tudo o que estava na memoria sai.
    public func close(epoch: UInt64? = nil) {
        guard accepts(epoch) else { return }
        records = nil
    }

    public var isOpen: Bool { records != nil }

    private func accepts(_ epoch: UInt64?) -> Bool {
        guard let epoch else { return true }
        guard epoch >= self.epoch else { return false }
        self.epoch = epoch
        return true
    }

    /// Os toques, do mais novo para o mais antigo. Com `walletID`, so os daquela carteira.
    public func records(walletID: UUID? = nil) throws -> [ColdTapRecord] {
        let all = try load()
        let filtered = walletID.map { id in all.filter { $0.walletID == id } } ?? all
        return filtered.sorted { $0.startedAt > $1.startedAt }
    }

    public func append(_ record: ColdTapRecord) throws {
        try append(contentsOf: [record])
    }

    /// Fechado, o toque nao e anotado: a sessao ja acabou, e nada fica esperando para depois.
    public func append(contentsOf new: [ColdTapRecord]) throws {
        guard !new.isEmpty else { return }
        var all = try load()
        all.append(contentsOf: new)
        records = pruned(all)
    }

    /// Esquecer o aparelho, ou fechar a sessao dele, apaga o registro dele.
    public func removeAll(walletID: UUID) throws {
        records = pruned(try load().filter { $0.walletID != walletID })
    }

    /// O Apagar tudo: a memoria zera, aberta ou nao.
    public func removeEverything() {
        if records != nil { records = [] }
    }

    private func load() throws -> [ColdTapRecord] {
        guard let records else { throw Locked() }
        return pruned(records)
    }

    private func pruned(_ records: [ColdTapRecord]) -> [ColdTapRecord] {
        let limit = now().addingTimeInterval(-Self.retention)
        let kept = records.filter { $0.startedAt >= limit }
        return Array(kept.sorted { $0.startedAt < $1.startedAt }.suffix(Self.maximumRecords))
    }
}
