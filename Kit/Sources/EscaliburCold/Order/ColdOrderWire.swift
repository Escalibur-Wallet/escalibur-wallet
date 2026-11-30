import EscaliburCore

/// O formato do pedido completo combinado com o firmware (PEDIDO-FORMATO v1, do repositorio da Escalibur Cold): o pacote
/// (cabecalho "ESCP", registros com a abertura e as respostas em ordem de chave, SHA-256 no fim, que e o `pedido_id`), a
/// resposta guardada ("ESCR") e as mensagens novas sobre o THP (20000, 20001 e 20004), na sessao 0 do canal. A resposta
/// guardada volta cifrada pelos QR do aparelho (`ColdQRReturn`), nao mais por um segundo toque (20002 e 20003 sairam). A referencia
/// executavel do outro lado e o tools/pedido_lib.py; os vetores do documento estao nos testes.
public enum ColdOrderWire {
    /// O formato do pacote e das mensagens novas esta no Kit.
    public static let formatAvailable = true

    static let magic: [UInt8] = Array("ESCP".utf8)
    static let resultMagic: [UInt8] = Array("ESCR".utf8)
    static let version: UInt8 = 1
    /// Os tetos do PEDIDO-FORMATO 2.
    public static let maximumPackage = 32768
    static let maximumRecords = 1024
    static let maximumKey = 64
    static let maximumRecord = 8192
    public static let maximumResult = 8192
    /// Dados numa `EscaliburPedidoEntregar`.
    public static let partSize = 8000
    /// A `chave_volta` (campo 5 da primeira parte): a chave publica X25519 do app para a volta por QR.
    public static let returnKeySize = 32

    /// O que o aparelho pode mandar ao receber o pedido (toque 1), pelos nomes do registro de toques.
    static let deliveryReplies: Set<String> = ["escaliburPedidoEstado"]

    /// O teto de cada mensagem nova, para o registro: o estado e pequeno.
    static func maximumBytes(_ name: String) -> Int {
        switch name {
        case "escaliburPedidoEstado": return 128
        default: return 0
        }
    }

    // MARK: Pacote

    /// O pacote do pedido: cabecalho de 16 bytes, a abertura, as respostas em ordem crescente de chave (bytes, como o
    /// `memcmp`), e o SHA-256 de tudo antes dele. Passar de um teto e erro aqui, antes de qualquer toque.
    public static func package(_ order: ColdOrder) throws -> [UInt8] {
        try package(kind: order.kind.rawValue, family: order.family.code, wallet: order.wallet.rawValue, opening: order.opening,
                    answers: order.answers.map { ($0.key.bytes, $0.message) })
    }

    /// O pacote a partir das chaves ja em bytes (as de todas as familias do formato). `wallet`: o byte 7, 00 ou 01.
    static func package(kind: UInt8, family: UInt8, wallet: UInt8 = 0, opening: ColdOrderMessage, answers: [([UInt8], ColdOrderMessage)]) throws -> [UInt8] {
        guard wallet <= 1 else { throw ColdOrderError.malformedResult("carteira") }
        func record(_ type: UInt8, _ content: [UInt8]) throws -> [UInt8] {
            guard content.count <= maximumRecord else { throw ColdOrderError.tooLarge(bytes: content.count) }
            return [type, UInt8(content.count >> 16 & 0xFF), UInt8(content.count >> 8 & 0xFF), UInt8(content.count & 0xFF)] + content
        }
        var body = try record(0x01, opening.type.bigEndianByteArray + opening.payload)
        var seen = Set<[UInt8]>()
        let sorted = answers.sorted { $0.0.lexicographicallyPrecedes($1.0) }
        for (key, message) in sorted {
            guard (1...maximumKey).contains(key.count), seen.insert(key).inserted else { throw ColdOrderError.malformedResult("chave") }
            body += try record(0x02, [UInt8(key.count)] + key + message.type.bigEndianByteArray + message.payload)
        }
        let records = 1 + sorted.count
        guard records <= maximumRecords else { throw ColdOrderError.tooLarge(bytes: records) }
        let total = 16 + body.count + 32
        guard total <= maximumPackage else { throw ColdOrderError.tooLarge(bytes: total) }
        let header = magic + [version, kind, family, wallet] + UInt32(total).bigEndianByteArray + UInt16(records).bigEndianByteArray + [0, 0]
        let unhashed = header + body
        return unhashed + Hash.sha256(unhashed)
    }

    /// O `pedido_id`: os 32 bytes do fim do pacote.
    public static func orderID(_ package: [UInt8]) -> [UInt8] { Array(package.suffix(32)) }

    /// Le um pacote (para os testes e para conferir o que vai): o cabecalho, a abertura e as respostas na ordem do pacote.
    static func read(_ package: [UInt8]) throws -> (kind: UInt8, family: UInt8, opening: ColdOrderMessage, answers: [([UInt8], ColdOrderMessage)]) {
        guard package.count >= 48, Array(package.prefix(4)) == magic, package[4] == version,
              Hash.constantTimeEqual(Hash.sha256(Array(package.dropLast(32))), Array(package.suffix(32)))
        else { throw ColdOrderError.malformedResult("pacote") }
        let count = Int(package[12]) << 8 | Int(package[13])
        var p = 16
        var opening: ColdOrderMessage?
        var answers: [([UInt8], ColdOrderMessage)] = []
        for _ in 0..<count {
            guard p + 4 <= package.count - 32 else { throw ColdOrderError.malformedResult("registro") }
            let type = package[p]
            let length = Int(package[p + 1]) << 16 | Int(package[p + 2]) << 8 | Int(package[p + 3])
            guard p + 4 + length <= package.count - 32 else { throw ColdOrderError.malformedResult("registro") }
            let content = Array(package[(p + 4)..<(p + 4 + length)])
            if type == 0x01 {
                opening = ColdOrderMessage(type: UInt16(content[0]) << 8 | UInt16(content[1]), payload: Array(content.dropFirst(2)))
            } else {
                let keyLength = Int(content[0])
                let key = Array(content[1...keyLength])
                let rest = Array(content.dropFirst(1 + keyLength))
                answers.append((key, ColdOrderMessage(type: UInt16(rest[0]) << 8 | UInt16(rest[1]), payload: Array(rest.dropFirst(2)))))
            }
            p += 4 + length
        }
        guard let opening, p == package.count - 32 else { throw ColdOrderError.malformedResult("pacote") }
        return (package[5], package[6], opening, answers)
    }

    // MARK: Resposta guardada

    /// `EscaliburSituacao`.
    public enum Situation: UInt64, Sendable, Equatable {
        case empty = 0
        case receiving = 1
        case complete = 2
        case inReview = 3
        case busy = 4
        case invalid = 5
        case tooLarge = 6
        case signed = 7
        case declined = 8
        case error = 9
    }

    /// `EscaliburMotivo`.
    public enum Reason: UInt64, Sendable, Equatable {
        case none = 0
        case malformed = 1
        case familyNotSupported = 2
        case doesNotFit = 3
        case withPassphrase = 4
        case wrongHash = 5
        case inconsistentTable = 6
        case invalidOpening = 7
        case noWallet = 8
        case expired = 9
        case outOfOrder = 10
        /// So da foto da tela inicial: nao e o JPEG que o aparelho aceita (NFC-FORMATO 7.4).
        case pictureOutOfFormat = 11
    }

    /// A resposta guardada ("ESCR"): situacao, `pedido_id` e as mensagens. Confere o SHA-256 do fim e o `pedido_id` antes
    /// de devolver qualquer coisa (PEDIDO-FORMATO 7, item 5).
    public static func parseResult(_ bytes: [UInt8], orderID: [UInt8]) throws -> (situation: Situation, messages: [ColdOrderMessage]) {
        guard bytes.count >= 72, bytes.count <= maximumResult, Array(bytes.prefix(4)) == resultMagic, bytes[4] == version,
              Hash.constantTimeEqual(Hash.sha256(Array(bytes.dropLast(32))), Array(bytes.suffix(32)))
        else { throw ColdOrderError.malformedResult("resposta guardada") }
        guard Hash.constantTimeEqual(Array(bytes[8..<40]), orderID) else { throw ColdOrderError.malformedResult("resposta de outro pedido") }
        guard let situation = Situation(rawValue: UInt64(bytes[5])), [.signed, .declined, .error].contains(situation) else {
            throw ColdOrderError.malformedResult("situacao \(bytes[5])")
        }
        let count = Int(bytes[6]) << 8 | Int(bytes[7])
        var p = 40
        var messages: [ColdOrderMessage] = []
        for _ in 0..<count {
            guard p + 4 <= bytes.count - 32 else { throw ColdOrderError.malformedResult("mensagem") }
            let type = UInt16(bytes[p]) << 8 | UInt16(bytes[p + 1])
            let length = Int(bytes[p + 2]) << 8 | Int(bytes[p + 3])
            guard p + 4 + length <= bytes.count - 32 else { throw ColdOrderError.malformedResult("mensagem") }
            messages.append(ColdOrderMessage(type: type, payload: Array(bytes[(p + 4)..<(p + 4 + length)])))
            p += 4 + length
        }
        guard p == bytes.count - 32 else { throw ColdOrderError.malformedResult("sobra na resposta") }
        // Recusa e erro trazem um Failure so.
        if situation != .signed {
            guard messages.count == 1, messages[0].type == ColdMessageType.failure.rawValue else { throw ColdOrderError.malformedResult("recusa") }
        }
        return (situation, messages)
    }

    /// Uma resposta guardada montada como o aparelho monta (so para os testes e as demonstracoes).
    static func storedResult(_ situation: Situation, orderID: [UInt8], messages: [ColdOrderMessage]) -> [UInt8] {
        var body = resultMagic + [version, UInt8(situation.rawValue)] + UInt16(messages.count).bigEndianByteArray + orderID
        for message in messages {
            body += message.type.bigEndianByteArray + UInt16(message.payload.count).bigEndianByteArray + message.payload
        }
        return body + Hash.sha256(body)
    }

    // MARK: Mensagens (PEDIDO-FORMATO 6)

    /// `returnKey` (`chave_volta`, campo 5) so na primeira parte: deslocamento 0 e dados nao vazios (QR-VOLTA B.2). Nas
    /// outras partes e na pergunta de estado, ausente.
    static func deliver(orderID: [UInt8], total: Int, offset: Int, data: [UInt8], returnKey: [UInt8]? = nil) -> ColdWireMessage {
        ColdWireMessage(.escaliburPedidoEntregar) {
            $0.bytes(1, orderID)
            $0.uint(2, UInt64(total))
            $0.uint(3, UInt64(offset))
            $0.bytes(4, data)
            if let returnKey, offset == 0, !data.isEmpty { $0.bytes(5, returnKey) }
        }
    }

    static func cancel(orderID: [UInt8]) -> ColdWireMessage {
        ColdWireMessage(.escaliburPedidoCancelar) { $0.bytes(1, orderID) }
    }

    /// `EscaliburPedidoEstado`.
    struct State: Equatable {
        let situation: Situation
        let received: Int
        let reason: Reason

        init(_ r: ProtoReader, orderID: [UInt8]) throws {
            if let id = try r.bytes(1), !id.isEmpty, !Hash.constantTimeEqual(id, orderID) { throw ColdOrderError.malformedResult("estado de outro pedido") }
            guard let situation = Situation(rawValue: try r.required(2, r.uint)) else { throw ColdOrderError.malformedResult("situacao") }
            self.situation = situation
            received = Int(try r.uint32(3) ?? 0)
            reason = Reason(rawValue: try r.uint(4) ?? 0) ?? .malformed
        }
    }
}

/// O que o aparelho diz do pedido entregue (`EscaliburPedidoEstado`).
public enum ColdOrderDelivery: Sendable, Equatable {
    /// Recebido inteiro e conferido: o dono confere no aparelho (ou ja esta conferindo).
    case complete
    /// Faltam partes: o proximo toque continua daqui (PEDIDO-FORMATO 6.1).
    case missing(received: Int)
    /// Ha outro pedido, ou outro celular, no aparelho.
    case busy
    /// O aparelho recusou o pacote antes de qualquer tela (malformado, familia, passphrase...).
    case invalid(ColdOrderWire.Reason)
    /// Maior do que o aparelho guarda.
    case tooLarge
}
