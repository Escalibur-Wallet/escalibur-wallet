#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import EscaliburCore
import Foundation

/// O handshake Noise_XX_25519_AESGCM_SHA256 do lado de quem inicia (o host), como o THP usa
/// (docs/common/thp/specification.md, "Handshake phase"; o trezorlib usa a biblioteca `noise` nesse papel).
///
/// O aparelho manda no lugar da chave estatica dele uma chave mascarada (X25519 da mascara
/// SHA-256(estatica || efemera) com a estatica): para o host isso e um XX comum, e a chave estatica de
/// verdade so serve para achar a credencial de reconexao (`ColdPairingRecord.matches`).
struct NoiseXXInitiator {
    enum Failure: Error, Equatable {
        case malformedMessage
        case outOfOrder
    }

    static let protocolName = Array("Noise_XX_25519_AESGCM_SHA256".utf8)

    private var h: [UInt8]
    private var ck: [UInt8]
    private var k: [UInt8]?
    private var n: UInt64 = 0
    private let ephemeral: Curve25519.KeyAgreement.PrivateKey
    private(set) var remoteEphemeral: [UInt8]?
    /// A chave estatica (mascarada) que o aparelho mandou na segunda mensagem.
    private(set) var remoteStatic: [UInt8]?
    private var step = 0

    /// `prologue` e o ThpDeviceProperties codificado, como veio no ChannelAllocationResponse.
    init(prologue: [UInt8], ephemeral: Curve25519.KeyAgreement.PrivateKey = .init()) {
        var name = Self.protocolName
        name += [UInt8](repeating: 0, count: max(0, 32 - name.count))
        h = name
        ck = name
        self.ephemeral = ephemeral
        mixHash(prologue)
    }

    var handshakeHash: [UInt8] { h }

    // MARK: Mensagens

    /// -> e (e o payload em claro: o byte try_to_unlock).
    mutating func writeMessage1(payload: [UInt8]) throws -> [UInt8] {
        guard step == 0 else { throw Failure.outOfOrder }
        let e = Array(ephemeral.publicKey.rawRepresentation)
        mixHash(e)
        let out = e + (try encryptAndHash(payload))
        step = 1
        return out
    }

    /// <- e, ee, s, es (payload vazio). 32 + 48 + 16 bytes.
    mutating func readMessage2(_ message: [UInt8]) throws -> [UInt8] {
        guard step == 1 else { throw Failure.outOfOrder }
        guard message.count == 32 + 48 + 16 else { throw Failure.malformedMessage }
        let re = Array(message[0..<32])
        mixHash(re)
        remoteEphemeral = re
        mixKey(try ColdCrypto.x25519(ephemeral, point: re))
        let rs = try decryptAndHash(Array(message[32..<80]))
        guard rs.count == 32 else { throw Failure.malformedMessage }
        remoteStatic = rs
        mixKey(try ColdCrypto.x25519(ephemeral, point: rs))
        let payload = try decryptAndHash(Array(message[80...]))
        step = 2
        return payload
    }

    /// -> s, se, e o payload cifrado. Devolve a mensagem e as duas cifras do transporte.
    mutating func writeMessage3(staticKey: Curve25519.KeyAgreement.PrivateKey, payload: [UInt8]) throws -> (message: [UInt8], ciphers: NoiseTransport) {
        guard step == 2, let re = remoteEphemeral else { throw Failure.outOfOrder }
        var out = try encryptAndHash(Array(staticKey.publicKey.rawRepresentation))
        mixKey(try ColdCrypto.x25519(staticKey, point: re))
        out += try encryptAndHash(payload)
        step = 3
        let (k1, k2) = Self.hkdf(chainingKey: ck, input: [])
        return (out, NoiseTransport(sendKey: k1, receiveKey: k2))
    }

    // MARK: Estado simetrico do Noise

    private mutating func mixHash(_ data: [UInt8]) {
        h = ColdCrypto.sha256(h + data)
    }

    private mutating func mixKey(_ input: [UInt8]) {
        let (newCK, tempK) = Self.hkdf(chainingKey: ck, input: input)
        ck = newCK
        k = tempK
        n = 0
    }

    private mutating func encryptAndHash(_ plaintext: [UInt8]) throws -> [UInt8] {
        guard let key = k else {
            mixHash(plaintext)
            return plaintext
        }
        let ciphertext = try ColdCrypto.aesGCMSeal(key: key, nonce: ColdCrypto.noiseNonce(n), ad: h, plaintext: plaintext)
        n += 1
        mixHash(ciphertext)
        return ciphertext
    }

    private mutating func decryptAndHash(_ ciphertext: [UInt8]) throws -> [UInt8] {
        guard let key = k else {
            mixHash(ciphertext)
            return ciphertext
        }
        let plaintext = try ColdCrypto.aesGCMOpen(key: key, nonce: ColdCrypto.noiseNonce(n), ad: h, ciphertextAndTag: ciphertext)
        n += 1
        mixHash(ciphertext)
        return plaintext
    }

    /// O HKDF do Noise (e da especificacao do THP): duas saidas de 32 bytes.
    static func hkdf(chainingKey: [UInt8], input: [UInt8]) -> ([UInt8], [UInt8]) {
        let temp = ColdCrypto.hmacSHA256(key: chainingKey, data: input)
        let out1 = ColdCrypto.hmacSHA256(key: temp, data: [0x01])
        let out2 = ColdCrypto.hmacSHA256(key: temp, data: out1 + [0x02])
        return (out1, out2)
    }
}

/// As duas cifras do canal depois do handshake: o host cifra com a chave de pedido e decifra com a de
/// resposta, cada uma com o seu contador (o primeiro uso da de resposta e o HandshakeCompletionResponse).
struct NoiseTransport {
    enum Failure: Error, Equatable { case nonceExhausted }

    private let sendKey: [UInt8]
    private let receiveKey: [UInt8]
    private(set) var sendNonce: UInt64 = 0
    private(set) var receiveNonce: UInt64 = 0

    init(sendKey: [UInt8], receiveKey: [UInt8]) {
        self.sendKey = sendKey
        self.receiveKey = receiveKey
    }

    mutating func encrypt(_ plaintext: [UInt8]) throws -> [UInt8] {
        guard sendNonce < UInt64.max else { throw Failure.nonceExhausted }
        let out = try ColdCrypto.aesGCMSeal(key: sendKey, nonce: ColdCrypto.noiseNonce(sendNonce), ad: [], plaintext: plaintext)
        sendNonce += 1
        return out
    }

    mutating func decrypt(_ ciphertext: [UInt8]) throws -> [UInt8] {
        guard receiveNonce < UInt64.max else { throw Failure.nonceExhausted }
        let out = try ColdCrypto.aesGCMOpen(key: receiveKey, nonce: ColdCrypto.noiseNonce(receiveNonce), ad: [], ciphertextAndTag: ciphertext)
        receiveNonce += 1
        return out
    }
}
