#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import EscaliburCore
import Foundation
@testable import EscaliburCold

/// O lado do aparelho da volta por QR, escrito como o firmware vai escrever (QR-VOLTA-PROJETO B.2 e C.3): HKDF da RFC 5869
/// sobre o HMAC-SHA256, o HPKE modo base montado a mao (LabeledExtract e LabeledExpand), o ChaCha20-Poly1305 com o
/// `base_nonce` (seq 0), e o fatiamento em quadros com o cabecalho de 13 bytes em base45. A chave efemera e dada: no aparelho
/// ela sai do RNG forte, aqui de um vetor, para que o outro lado compare byte a byte.
///
/// So para os testes e para os vetores de `tools/cold/vetores-qr/` (formato em docs/cold-protocolo.md, 8.2). O app nunca
/// cifra a volta.
enum GeradorQuadrosQR {
    static let suiteKEM: [UInt8] = Array("KEM".utf8) + [0x00, 0x20]
    static let suite: [UInt8] = Array("HPKE".utf8) + [0x00, 0x20, 0x00, 0x01, 0x00, 0x03]
    static let rotulo: [UInt8] = Array("HPKE-v1".utf8)

    /// As tres faixas do C.3: versao do QR, modulo em pixels, bytes uteis por quadro, teto de quadros.
    static let faixas: [(versao: Int, modulo: Int, util: Int, teto: Int)] = [(5, 7, 68, 6), (7, 6, 105, 24), (10, 5, 194, 45)]

    struct Selagem {
        let enc: [UInt8]
        let sharedSecret: [UInt8]
        let contexto: [UInt8]
        let secret: [UInt8]
        let key: [UInt8]
        let baseNonce: [UInt8]
        /// Cifrado com o tag de 16 bytes no fim.
        let ct: [UInt8]
    }

    struct Saida {
        let pkE: [UInt8]
        let tid: [UInt8]
        let info: [UInt8]
        let aad: [UInt8]
        let blob: [UInt8]
        let versao: Int
        let modulo: Int
        let n: Int
        let c: Int
        let quadros: [String]
    }

    // MARK: HKDF (RFC 5869)

    static func extract(salt: [UInt8], ikm: [UInt8]) -> [UInt8] {
        Hash.hmacSHA256(key: salt.isEmpty ? [UInt8](repeating: 0, count: 32) : salt, data: ikm)
    }

    static func expand(prk: [UInt8], info: [UInt8], length: Int) -> [UInt8] {
        var okm: [UInt8] = []
        var t: [UInt8] = []
        var counter: UInt8 = 1
        while okm.count < length {
            t = Hash.hmacSHA256(key: prk, data: t + info + [counter])
            okm += t
            counter += 1
        }
        return Array(okm.prefix(length))
    }

    static func labeledExtract(_ suite: [UInt8], salt: [UInt8], label: String, ikm: [UInt8]) -> [UInt8] {
        extract(salt: salt, ikm: rotulo + suite + Array(label.utf8) + ikm)
    }

    static func labeledExpand(_ suite: [UInt8], prk: [UInt8], label: String, info: [UInt8], length: Int) -> [UInt8] {
        expand(prk: prk, info: [UInt8(length >> 8), UInt8(length & 0xFF)] + rotulo + suite + Array(label.utf8) + info, length: length)
    }

    // MARK: HPKE modo base, seq 0

    static func selar(skE: [UInt8], pkR: [UInt8], info: [UInt8], aad: [UInt8], pt: [UInt8]) throws -> Selagem {
        let pkE = try ColdCrypto.x25519PublicKey(scalar: skE)
        // ColdCrypto.x25519 recusa o resultado todo zero (RFC 9180 7.1.4), como o aparelho tem de recusar.
        let dh = try ColdCrypto.x25519(scalar: skE, point: pkR)
        let eaePRK = labeledExtract(suiteKEM, salt: [], label: "eae_prk", ikm: dh)
        let shared = labeledExpand(suiteKEM, prk: eaePRK, label: "shared_secret", info: pkE + pkR, length: 32)
        let contexto = [0x00] + labeledExtract(suite, salt: [], label: "psk_id_hash", ikm: [])
            + labeledExtract(suite, salt: [], label: "info_hash", ikm: info)
        let secret = labeledExtract(suite, salt: shared, label: "secret", ikm: [])
        let key = labeledExpand(suite, prk: secret, label: "key", info: contexto, length: 32)
        let baseNonce = labeledExpand(suite, prk: secret, label: "base_nonce", info: contexto, length: 12)
        let box = try ChaChaPoly.seal(pt, using: SymmetricKey(data: key), nonce: try ChaChaPoly.Nonce(data: baseNonce), authenticating: aad)
        return Selagem(enc: pkE, sharedSecret: shared, contexto: contexto, secret: secret, key: key, baseNonce: baseNonce,
                       ct: Array(box.ciphertext) + Array(box.tag))
    }

    // MARK: Quadros (C.1 e C.3)

    /// Versao, modulo, N e c para um bloco de L bytes.
    static func fatias(_ length: Int) -> (versao: Int, modulo: Int, n: Int, c: Int) {
        var escolha = faixas[faixas.count - 1]
        var n = max(3, (length + escolha.util - 1) / escolha.util)
        for faixa in faixas {
            let candidato = max(3, (length + faixa.util - 1) / faixa.util)
            if candidato <= faixa.teto {
                escolha = faixa
                n = candidato
                break
            }
        }
        return (escolha.versao, escolha.modulo, n, (length + n - 1) / n)
    }

    static func cabecalho(tid: [UInt8], indice: Int, n: Int, length: Int) -> [UInt8] {
        [ColdQRReturn.format] + tid + [UInt8(indice), UInt8(n), UInt8(length >> 8), UInt8(length & 0xFF)]
    }

    /// Os bytes de cada quadro, antes do base45.
    static func quadrosCrus(blob: [UInt8], tid: [UInt8], n: Int) -> [[UInt8]] {
        let c = (blob.count + n - 1) / n
        return (0..<n).map { i in
            cabecalho(tid: tid, indice: i, n: n, length: blob.count) + Array(blob[(i * c)..<min(blob.count, (i + 1) * c)])
        }
    }

    /// Tudo o que o aparelho faz depois do deslizar: cifrar a resposta guardada `escr` uma vez e fatiar.
    static func gerar(pkR: [UInt8], skE: [UInt8], pedidoID: [UInt8], escr: [UInt8]) throws -> Saida {
        let length = escr.count + 48
        let corte = fatias(length)
        let tid = ColdQRReturn.tid(publicKey: pkR)
        let info = ColdQRReturn.info(orderID: pedidoID)
        let aad = [ColdQRReturn.format] + tid + [UInt8(corte.n), UInt8(length >> 8), UInt8(length & 0xFF)]
        let selagem = try selar(skE: skE, pkR: pkR, info: info, aad: aad, pt: escr)
        let blob = selagem.enc + selagem.ct
        precondition(blob.count == length)
        let quadros = quadrosCrus(blob: blob, tid: tid, n: corte.n).map(ColdBase45.encode)
        return Saida(pkE: selagem.enc, tid: tid, info: info, aad: aad, blob: blob, versao: corte.versao, modulo: corte.modulo,
                     n: corte.n, c: corte.c, quadros: quadros)
    }

    // MARK: Vetores (tools/cold/vetores-qr)

    /// Um caso do arquivo de vetores. `skR` e chave de teste (nunca de verdade): o lado que abre precisa dela.
    struct Caso: Codable, Equatable {
        var nome: String
        var skR: String
        var pkR: String
        var skE: String?
        var pkE: String
        var pedido_id: String
        var escr: String
        /// O app grava todos; o vetor do firmware (builds/palavras6/vetores-qr/firmware.json) traz so as chaves, o
        /// pedido, o ESCR, a faixa e os quadros, e o resto se refaz daqui.
        var info: String?
        var tid: String?
        var aad: String?
        var L: Int?
        var N: Int?
        var versao: Int
        var modulo: Int
        var c: Int?
        var blob: String?
        var quadros: [String]
    }

    struct Arquivo: Codable, Equatable {
        var formato: String
        var casos: [Caso]
    }

    static let formato = "Escalibur Cold QR v1: HPKE base X25519/HKDF-SHA256/ChaCha20Poly1305, quadros base45 de 13+c bytes (QR-VOLTA-PROJETO B.2, C.1, C.3)"

    static func semente(_ texto: String) -> [UInt8] { Hash.sha256(Array(texto.utf8)) }

    static func caso(nome: String, pedidoID: [UInt8], escr: [UInt8]) throws -> Caso {
        // Como o app: um par cujo tid faria o quadro comecar com espaco e trocado (outra semente).
        var skR = semente("Escalibur Cold QR vetor skR " + nome)
        var k = 0
        while ColdQRReturn.tidFirstBytesToAvoid.contains(ColdQRReturn.tid(publicKey: try ColdCrypto.x25519PublicKey(scalar: skR))[0]) {
            k += 1
            skR = semente("Escalibur Cold QR vetor skR " + nome + " \(k)")
        }
        let skE = semente("Escalibur Cold QR vetor skE " + nome)
        let pkR = try ColdCrypto.x25519PublicKey(scalar: skR)
        let saida = try gerar(pkR: pkR, skE: skE, pedidoID: pedidoID, escr: escr)
        return Caso(nome: nome, skR: Hex.encode(skR), pkR: Hex.encode(pkR), skE: Hex.encode(skE), pkE: Hex.encode(saida.pkE),
                    pedido_id: Hex.encode(pedidoID), escr: Hex.encode(escr), info: Hex.encode(saida.info), tid: Hex.encode(saida.tid),
                    aad: Hex.encode(saida.aad), L: saida.blob.count, N: saida.n, versao: saida.versao, modulo: saida.modulo, c: saida.c,
                    blob: Hex.encode(saida.blob), quadros: saida.quadros)
    }

    /// As respostas guardadas dos vetores, montadas como o aparelho monta (`ColdOrderWire.storedResult`).
    static func respostas() -> [(nome: String, pedidoID: [UInt8], escr: [UInt8])] {
        let id = semente("Escalibur Cold QR vetor pedido")
        // EVM: um EthereumTxRequest com v, r e s.
        let evm = ColdOrderMessage(type: ColdMessageType.ethereumTxRequest.rawValue, payload: {
            var w = ProtoWriter()
            w.uint(2, 1)
            w.bytes(3, semente("r"))
            w.bytes(4, semente("s"))
            return w.bytes
        }())
        let recusa = ColdOrderMessage(type: ColdMessageType.failure.rawValue, payload: {
            var w = ProtoWriter()
            w.uint(1, 4)
            w.string(2, "Cancelled")
            return w.bytes
        }())
        // Bitcoin com muitas entradas: um TxRequest por pedaco, perto de 2,1 KB.
        let pedacos = (0..<20).map { i -> ColdOrderMessage in
            var w = ProtoWriter()
            w.uint(1, 1)
            w.bytes(2, Array((semente("tx \(i)") + semente("sig \(i)") + semente("mais \(i)")).prefix(90)))
            return ColdOrderMessage(type: ColdMessageType.txRequest.rawValue, payload: w.bytes)
        }
        // O teto: a resposta de 8192 B (L = 8240, versao 10, 43 quadros).
        var teto: [ColdOrderMessage] = []
        var restante = ColdOrderWire.maximumResult - 72
        var k = 0
        while restante > 0 {
            let corpo = min(restante - 4, 1000)
            teto.append(ColdOrderMessage(type: ColdMessageType.txRequest.rawValue,
                                         payload: (0..<corpo).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ k) }))
            restante -= 4 + corpo
            k += 1
        }
        return [
            ("evm_assinado", id, ColdOrderWire.storedResult(.signed, orderID: id, messages: [evm])),
            ("recusa", id, ColdOrderWire.storedResult(.declined, orderID: id, messages: [recusa])),
            ("bitcoin_grande", id, ColdOrderWire.storedResult(.signed, orderID: id, messages: pedacos)),
            ("teto", id, ColdOrderWire.storedResult(.signed, orderID: id, messages: teto)),
        ]
    }

    static func arquivoDoApp() throws -> Arquivo {
        Arquivo(formato: formato, casos: try respostas().map { try caso(nome: $0.nome, pedidoID: $0.pedidoID, escr: $0.escr) })
    }

    /// A pasta dos vetores no repositorio: tools/cold/vetores-qr, a partir deste arquivo.
    static var pasta: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("tools/cold/vetores-qr")
    }

    static func json(_ arquivo: Arquivo) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(arquivo) + Data("\n".utf8)
    }
}
