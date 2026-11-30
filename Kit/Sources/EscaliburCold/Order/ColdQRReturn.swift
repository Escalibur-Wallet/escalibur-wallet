#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import EscaliburCore
import Foundation

/// A volta da assinatura pelos QR cifrados que a Escalibur Cold mostra (QR-VOLTA-PROJETO, secoes B e C): o app manda uma
/// chave publica X25519 nova no toque 1 (`chave_volta`); depois do deslizar, o aparelho cifra a resposta guardada ("ESCR")
/// uma vez so, por HPKE modo base (DHKEM X25519 + HKDF-SHA256 + ChaCha20-Poly1305), e mostra o bloco cifrado fatiado em
/// quadros de QR, em ciclo. Aqui: ler cada quadro (base45), juntar por indice em qualquer ordem, abrir e conferir.
///
/// Logica pura, sem camera: a tela entrega o texto de cada QR lido (`read`) e reage ao que volta. A chave privada vive so
/// neste valor, na memoria de quem o guarda (o `ColdSignModel`): nunca no Keychain, nunca no registro, nunca em log.
public struct ColdQRReturn: Sendable {
    /// O primeiro byte de todo quadro (formato v1).
    public static let format: UInt8 = 0xEC
    public static let headerBytes = 13
    public static let minimumFrames = 3
    public static let maximumFrames = 45
    /// O bloco inteiro (chave efemera 32 + cifrado + tag 16): a menor resposta guardada tem 72 B, a maior 8192.
    public static let minimumBlob = 72 + 48
    public static let maximumBlob = ColdOrderWire.maximumResult + 48
    static let infoPrefix: [UInt8] = Array("Escalibur Cold QR v1".utf8)
    static let tidPrefix: [UInt8] = Array("Escalibur Cold QR tid v1".utf8)

    /// O que um texto lido virou.
    public enum Event: Sendable, Equatable {
        /// Nao e um quadro da Escalibur Cold (outro QR, texto que nao e base45, cabecalho que nao fecha): ignorado.
        case ignored
        /// Um quadro da Escalibur Cold de outro pedido (outro `tid`): ignorado, mas a tela sabe.
        case otherOrder
        /// Um quadro deste pedido. `isNew`: indice que ainda faltava no conjunto (N, L) dele.
        case frame(isNew: Bool)
        /// Um conjunto completou e nao abriu, pela primeira vez: so ele foi descartado, e a leitura segue em silencio (um
        /// ciclo a mais, QR-VOLTA B.5). O motivo vai para o registro.
        case retrying(Failure)
        /// Nao abriram pela segunda vez: a leitura para. Nada vai para a rede.
        case didNotOpen(Failure)
        /// Abriu e a resposta guardada confere (SHA-256 e `pedido_id`): o que o aparelho guardou.
        case finished(ColdOrderReturn)
        /// Abriu, mas a resposta guardada nao confere (malformada, de outro pedido): a leitura para. Nada vai para a rede.
        case invalid(ColdOrderError)
    }

    /// O motivo de um conjunto que nao abriu, para o registro de toques (sem bytes).
    public enum Failure: String, Sendable, Equatable {
        /// So houve um conjunto (N, L) na leitura, e o tag do ChaCha20-Poly1305 (ou a chave efemera) nao conferiu.
        case aead
        /// Houve mais de um conjunto (N, L) com este `tid` na leitura: alguem mostrou quadros que nao sao da Cold.
        case conflict = "conflito"
    }

    /// Um quadro ja lido do base45 e com o cabecalho conferido.
    struct Frame: Equatable {
        let tid: [UInt8]
        let index: Int
        let count: Int
        let length: Int
        let chunk: [UInt8]

        /// Os 12 bytes comuns a todos os quadros do conjunto (o `aad` do HPKE): 0xEC, tid, N, L (sem o indice).
        var common: [UInt8] { [ColdQRReturn.format] + tid + [UInt8(count), UInt8(length >> 8), UInt8(length & 0xFF)] }
    }

    /// Os quadros de um (N, L): no maximo `maximumSets` por leitura.
    private struct FrameSet {
        let count: Int
        let length: Int
        var chunks: [Int: [UInt8]] = [:]
        /// A ordem do ultimo quadro novo (um contador das leituras): o conjunto parado ha mais tempo sai primeiro.
        var lastNew: Int
    }

    /// Quantos conjuntos (N, L) diferentes a leitura guarda de uma vez (decisao de 26/11/2026): um quadro forjado com
    /// outro (N, L) nao trava a leitura, porque os quadros da Cold formam o seu proprio conjunto ao lado.
    public static let maximumSets = 4

    /// O primeiro byte do `tid` que faria o primeiro caractere de todo quadro ser espaco (0xEC00 + b = 36 mod 45): um leitor
    /// que corte espaco do comeco perderia o pedido inteiro, entao o app sorteia outro par.
    static let tidFirstBytesToAvoid: Set<UInt8> = [10, 55, 100, 145, 190, 235]

    private let privateKey: Curve25519.KeyAgreement.PrivateKey
    private let orderID: [UInt8]
    /// A chave publica que vai no toque 1 (`chave_volta`, 32 B).
    public let publicKey: [UInt8]
    /// `SHA-256("Escalibur Cold QR tid v1" || chave_volta)[0..<8]`: o que marca os quadros deste pedido.
    public let tid: [UInt8]

    private var sets: [FrameSet] = []
    /// Os L ja vistos com este tid na leitura (o N e o da regra da C.3 para cada L): mais de um e `conflito`.
    private var lengthsSeen: Set<Int> = []
    private var reads = 0
    private var failures = 0
    private var closed = false

    /// Um par novo, do gerador do sistema, para o pedido `orderID` (o `pedido_id`, 32 B). Um par cujo `tid` faria os
    /// quadros comecarem com espaco e trocado por outro.
    public init(orderID: [UInt8]) {
        var key = Curve25519.KeyAgreement.PrivateKey()
        while let first = Self.tid(publicKey: Array(key.publicKey.rawRepresentation)).first, Self.tidFirstBytesToAvoid.contains(first) {
            key = Curve25519.KeyAgreement.PrivateKey()
        }
        self.init(privateKey: key, orderID: orderID)
    }

    /// Com a chave privada dada: so os testes (vetores fixos).
    init(privateKey: Curve25519.KeyAgreement.PrivateKey, orderID: [UInt8]) {
        self.privateKey = privateKey
        self.orderID = orderID
        let pk = Array(privateKey.publicKey.rawRepresentation)
        publicKey = pk
        tid = Self.tid(publicKey: pk)
    }

    static func tid(publicKey: [UInt8]) -> [UInt8] { Array(Hash.sha256(tidPrefix + publicKey).prefix(8)) }

    /// O `info` do HPKE: "Escalibur Cold QR v1" || `pedido_id`.
    static func info(orderID: [UInt8]) -> [UInt8] { infoPrefix + orderID }

    /// O "X de N" do conjunto mais adiantado (nil antes do primeiro quadro deste pedido).
    public var progress: (received: Int, total: Int?) {
        guard let best = sets.max(by: { $0.chunks.count < $1.chunks.count }) else { return (0, nil) }
        return (best.chunks.count, best.count)
    }

    /// Le um texto de QR. Depois de um desfecho (`didNotOpen`, `finished`, `invalid`), tudo e ignorado.
    public mutating func read(_ text: String) -> Event {
        guard !closed else { return .ignored }
        guard let frame = Self.parse(text) else { return .ignored }
        guard Hash.constantTimeEqual(frame.tid, tid) else { return .otherOrder }
        reads += 1
        lengthsSeen.insert(frame.length)
        let position: Int
        if let found = sets.firstIndex(where: { $0.count == frame.count && $0.length == frame.length }) {
            position = found
        } else {
            // Um (N, L) novo: com os conjuntos cheios, sai o que esta ha mais tempo sem quadro novo.
            if sets.count >= Self.maximumSets, let oldest = sets.indices.min(by: { sets[$0].lastNew < sets[$1].lastNew }) {
                sets.remove(at: oldest)
            }
            sets.append(FrameSet(count: frame.count, length: frame.length, lastNew: reads))
            position = sets.count - 1
        }
        var isNew = true
        if let stored = sets[position].chunks[frame.index] {
            if stored == frame.chunk { return .frame(isNew: false) }
            // O mesmo indice com bytes diferentes: fica o mais novo.
            isNew = false
        }
        sets[position].chunks[frame.index] = frame.chunk
        if isNew { sets[position].lastNew = reads }
        guard sets[position].chunks.count == frame.count else { return .frame(isNew: isNew) }
        return open(setAt: position, common: frame.common)
    }

    /// "Tentar de novo" depois de `didNotOpen`: a mesma chave (o aparelho cifrou para ela), a contagem do zero.
    public mutating func restart() {
        sets = []
        lengthsSeen = []
        failures = 0
        closed = false
    }

    /// Um conjunto que nao abriu sai sozinho; os outros ficam. A primeira falha segue em silencio, a segunda para (B.5).
    private mutating func fail(setAt position: Int) -> Event {
        sets.remove(at: position)
        failures += 1
        let reason: Failure = lengthsSeen.count > 1 ? .conflict : .aead
        if failures < 2 { return .retrying(reason) }
        closed = true
        return .didNotOpen(reason)
    }

    private mutating func open(setAt position: Int, common: [UInt8]) -> Event {
        let set = sets[position]
        var blob: [UInt8] = []
        blob.reserveCapacity(set.length)
        for index in 0..<set.count {
            guard let chunk = set.chunks[index] else { return .frame(isNew: true) }
            blob += chunk
        }
        guard blob.count == set.length,
              let plaintext = Self.open(blob: blob, privateKey: privateKey, info: Self.info(orderID: orderID), aad: common)
        else { return fail(setAt: position) }
        closed = true
        // A volta de um lote ("ESCL", lote.md 3): so a forma e o id aqui; quem confere cada assinatura e `ColdBatch.signed`.
        if Array(plaintext.prefix(4)) == ColdBatch.resultMagic {
            guard plaintext.count >= 72, plaintext[4] == 1, Hash.constantTimeEqual(Hash.sha256(Array(plaintext.dropLast(32))), Array(plaintext.suffix(32))),
                  Hash.constantTimeEqual(Array(plaintext[8..<40]), orderID)
            else { return .invalid(.malformedResult("volta do lote")) }
            switch ColdOrderWire.Situation(rawValue: UInt64(plaintext[5])) {
            case .signed?: return .finished(.batch(plaintext))
            case .declined?: return .finished(.declined)
            default: return .finished(.failed(nil))
            }
        }
        do {
            let stored = try ColdOrderWire.parseResult(plaintext, orderID: orderID)
            switch stored.situation {
            case .signed: return .finished(.signed(stored.messages))
            case .declined: return .finished(.declined)
            default: return .finished(.failed(try? ColdFailure(ProtoReader(stored.messages[0].payload)).message))
            }
        } catch let error as ColdOrderError {
            return .invalid(error)
        } catch {
            return .invalid(.malformedResult("resposta guardada"))
        }
    }

    /// HPKE modo base, `.Curve25519_SHA256_ChachaPoly`: `enc` sao os 32 primeiros bytes do bloco, o resto e o cifrado com o
    /// tag. Qualquer falha (chave efemera invalida, tag) e nil.
    static func open(blob: [UInt8], privateKey: Curve25519.KeyAgreement.PrivateKey, info: [UInt8], aad: [UInt8]) -> [UInt8]? {
        guard blob.count > 32 + 16 else { return nil }
        do {
            var recipient = try HPKE.Recipient(privateKey: privateKey, ciphersuite: .Curve25519_SHA256_ChachaPoly, info: Data(info),
                                               encapsulatedKey: Data(blob[0..<32]))
            return Array(try recipient.open(Data(blob[32...]), authenticating: Data(aad)))
        } catch {
            return nil
        }
    }

    // MARK: Quadros

    /// As faixas da C.3: bytes uteis por quadro e teto de quadros (versoes 5, 7 e 10 do QR).
    static let bands: [(useful: Int, maximum: Int)] = [(68, 6), (105, 24), (194, 45)]

    /// O N que a regra da C.3 da para um bloco de L bytes; nil se nenhuma faixa cabe.
    static func frameCount(length: Int) -> Int? {
        for band in bands {
            let n = max(minimumFrames, (length + band.useful - 1) / band.useful)
            if n <= band.maximum { return n }
        }
        return nil
    }

    /// O pedaco de cada quadro (C.1): `blob[i*c : min(L, (i+1)*c)]`, com `c = ceil(L/N)`. Nil quando o cabecalho daria um
    /// pedaco vazio.
    static func chunkRange(index: Int, count: Int, length: Int) -> Range<Int>? {
        guard count > 0 else { return nil }
        let size = (length + count - 1) / count
        let start = index * size
        let end = min(length, start + size)
        guard start < end, (count - 1) * size < length else { return nil }
        return start..<end
    }

    /// Le um texto de QR como quadro (C.5, passos 1 e 3): base45, 0xEC, N igual ao da C.3 para o L, i < N, L entre 120 e
    /// 8240, e o texto com o comprimento exato que (i, N, L) dao. Qualquer outra coisa e nil (ignorado).
    static func parse(_ text: String) -> Frame? {
        let chars = Array(text.utf8)
        // 21 caracteres dao os 14 primeiros bytes: o cabecalho e o primeiro byte do pedaco.
        guard chars.count >= 21, chars.count <= 400, let header = ColdBase45.decode(Array(chars.prefix(21))), header[0] == format else { return nil }
        let tid = Array(header[1..<9])
        let index = Int(header[9]), count = Int(header[10]), length = Int(header[11]) << 8 | Int(header[12])
        guard (minimumBlob...maximumBlob).contains(length), frameCount(length: length) == count, index < count,
              let range = chunkRange(index: index, count: count, length: length)
        else { return nil }
        let bytes = headerBytes + range.count
        guard chars.count == 3 * (bytes / 2) + 2 * (bytes % 2), let decoded = ColdBase45.decode(chars), decoded.count == bytes else { return nil }
        return Frame(tid: tid, index: index, count: count, length: length, chunk: Array(decoded[headerBytes...]))
    }
}

/// O que a resposta guardada traz, lida pelo QR.
public enum ColdOrderReturn: Sendable, Equatable {
    /// Assinado: as mensagens da base com o resultado, na ordem em que o aparelho as escreveu.
    case signed([ColdOrderMessage])
    /// O dono recusou na tela do aparelho: nada foi assinado.
    case declined
    /// O fluxo da base deu erro no aparelho; nada foi assinado. O texto do `Failure` da base.
    case failed(String?)
    /// A volta de um lote assinado ("ESCL"), com a forma e o id conferidos: `ColdBatch.signed` confere cada assinatura.
    case batch([UInt8])
}

/// Base45 (RFC 9285), sobre os bytes do texto: o alfabeto e exatamente o do modo alfanumerico do QR.
enum ColdBase45 {
    static let alphabet: [UInt8] = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:".utf8)
    private static let values: [Int] = {
        var table = [Int](repeating: -1, count: 256)
        for (value, char) in alphabet.enumerated() { table[Int(char)] = value }
        return table
    }()

    static func encode(_ bytes: [UInt8]) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count / 2 * 3 + 2)
        var i = 0
        while i + 1 < bytes.count {
            let n = Int(bytes[i]) << 8 | Int(bytes[i + 1])
            out += [alphabet[n % 45], alphabet[n / 45 % 45], alphabet[n / 2025]]
            i += 2
        }
        if i < bytes.count {
            let n = Int(bytes[i])
            out += [alphabet[n % 45], alphabet[n / 45]]
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func decode(_ text: String) -> [UInt8]? { decode(Array(text.utf8)) }

    /// Nil em caractere fora do alfabeto, comprimento que deixa 1 sobrando, trinca acima de 65535 ou par acima de 255.
    static func decode(_ chars: [UInt8]) -> [UInt8]? {
        guard chars.count % 3 != 1 else { return nil }
        var digits: [Int] = []
        digits.reserveCapacity(chars.count)
        for char in chars {
            let value = values[Int(char)]
            guard value >= 0 else { return nil }
            digits.append(value)
        }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 3 * 2 + 1)
        var i = 0
        while i + 2 < digits.count {
            let n = digits[i] + digits[i + 1] * 45 + digits[i + 2] * 2025
            guard n <= 0xFFFF else { return nil }
            out += [UInt8(n >> 8), UInt8(n & 0xFF)]
            i += 3
        }
        if i < digits.count {
            let n = digits[i] + digits[i + 1] * 45
            guard n <= 0xFF else { return nil }
            out.append(UInt8(n))
        }
        return out
    }
}
