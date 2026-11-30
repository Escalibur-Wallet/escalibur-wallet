#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import EscaliburCore
import Foundation

/// As primitivas do THP sobre o CryptoKit (no iPhone) ou a swift-crypto embutida (fora da Apple): X25519,
/// AES-256-GCM, SHA-256 e HMAC-SHA-256. Nenhuma dependencia nova.
enum ColdCrypto {
    enum Failure: Error, Equatable {
        case invalidKey
        case lowOrderPoint
        case authenticationFailed
    }

    /// X25519(escalar, ponto) da RFC 7748, com o clamp do escalar, como `curve25519.multiply` do trezorlib e o
    /// X25519 do firmware. O resultado zero (ponto de ordem baixa) e recusado.
    static func x25519(scalar: [UInt8], point: [UInt8]) throws -> [UInt8] {
        guard scalar.count == 32, point.count == 32 else { throw Failure.invalidKey }
        let privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: scalar)
        return try x25519(privateKey, point: point)
    }

    static func x25519(_ privateKey: Curve25519.KeyAgreement.PrivateKey, point: [UInt8]) throws -> [UInt8] {
        guard point.count == 32 else { throw Failure.invalidKey }
        let publicKey: Curve25519.KeyAgreement.PublicKey
        do { publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: point) } catch { throw Failure.invalidKey }
        let shared: SharedSecret
        do { shared = try privateKey.sharedSecretFromKeyAgreement(with: publicKey) } catch { throw Failure.lowOrderPoint }
        let out = shared.withUnsafeBytes { Array($0) }
        guard out.contains(where: { $0 != 0 }) else { throw Failure.lowOrderPoint }
        return out
    }

    /// Chave publica X25519 de um escalar de 32 bytes.
    static func x25519PublicKey(scalar: [UInt8]) throws -> [UInt8] {
        guard scalar.count == 32 else { throw Failure.invalidKey }
        return Array(try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: scalar).publicKey.rawRepresentation)
    }

    static func x25519PublicKey(scalar: SecureBytes) throws -> [UInt8] {
        guard scalar.count == 32 else { throw Failure.invalidKey }
        let key = try scalar.withUnsafeBytes { try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0) }
        return Array(key.publicKey.rawRepresentation)
    }

    static func privateKey(_ scalar: SecureBytes) throws -> Curve25519.KeyAgreement.PrivateKey {
        guard scalar.count == 32 else { throw Failure.invalidKey }
        return try scalar.withUnsafeBytes { try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0) }
    }

    static func sha256(_ bytes: [UInt8]) -> [UInt8] { Hash.sha256(bytes) }

    static func sha512(_ bytes: [UInt8]) -> [UInt8] { Hash.sha512(bytes) }

    static func hmacSHA256(key: [UInt8], data: [UInt8]) -> [UInt8] { Hash.hmacSHA256(key: key, data: data) }

    /// O nonce AES-GCM do Noise: 4 bytes zero e o contador em 64 bits big-endian.
    static func noiseNonce(_ counter: UInt64) -> [UInt8] {
        [0, 0, 0, 0] + withUnsafeBytes(of: counter.bigEndian) { Array($0) }
    }

    static func aesGCMSeal(key: [UInt8], nonce: [UInt8], ad: [UInt8], plaintext: [UInt8]) throws -> [UInt8] {
        let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: try AES.GCM.Nonce(data: nonce), authenticating: ad)
        return Array(box.ciphertext) + Array(box.tag)
    }

    static func aesGCMOpen(key: [UInt8], nonce: [UInt8], ad: [UInt8], ciphertextAndTag: [UInt8]) throws -> [UInt8] {
        guard ciphertextAndTag.count >= 16 else { throw Failure.authenticationFailed }
        let cut = ciphertextAndTag.count - 16
        do {
            let box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: nonce),
                                            ciphertext: ciphertextAndTag[..<cut], tag: ciphertextAndTag[cut...])
            return Array(try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: ad))
        } catch {
            throw Failure.authenticationFailed
        }
    }

    static func randomBytes(_ count: Int) throws -> [UInt8] { try SecureRandom.bytes(count) }
}

/// map_to_curve_elligator2_curve25519 da RFC 9380 (secao G.2.1), so a coordenada u: o mesmo calculo de
/// `curve25519.elligator2` do trezorlib e do firmware (`trezor/crypto/curve25519`).
enum Elligator2 {
    private static let j = Field25519(small: 486662)
    private static let sqrtMinusOne = Field25519(bytes: Field25519.hex32("b0a00e4a271beec478e42fad0618432fa7d7fb3d99004d2b0bdfc14f8024832b"))
    private static let c4 = Field25519.hex32("0ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffd")

    static func map(_ input: [UInt8]) -> [UInt8] {
        let u = Field25519(bytes: input)
        var tv1 = u.squared
        tv1 = tv1 + tv1
        let xd = tv1 + .one
        let x1n = -j
        var tv2 = xd.squared
        let gxd = tv2 * xd
        var gx1 = j * tv1
        gx1 = gx1 * x1n
        gx1 = gx1 + tv2
        gx1 = gx1 * x1n
        var tv3 = gxd.squared
        tv2 = tv3.squared
        tv3 = tv3 * gxd
        tv3 = tv3 * gx1
        tv2 = tv2 * tv3
        var y11 = tv2.power(c4)
        y11 = y11 * tv3
        let y12 = y11 * sqrtMinusOne
        tv2 = y11.squared
        tv2 = tv2 * gxd
        let e1 = Field25519.equal(tv2, gx1)
        let y1 = Field25519.select(y12, y11, e1)
        let x2n = x1n * tv1
        tv2 = y1.squared
        tv2 = tv2 * gxd
        let e3 = Field25519.equal(tv2, gx1)
        let xn = Field25519.select(x2n, x1n, e3)
        return (xn * xd.inverted).bytes
    }
}

/// CPace255 (draft-irtf-cfrg-cpace, CPACE-X25519-SHA512) no modo simetrico do THP: PRS e o codigo de 6
/// digitos, CI e o hash do handshake, sid e AD vazios (docs/common/thp/specification.md, "Notes").
enum CPace {
    struct Result {
        let publicKey: [UInt8]
        let sharedSecret: [UInt8]
    }

    /// prefix || code || padding || handshake_hash || 0x00 da especificacao (o lv_cat do trezorlib).
    static func generatorString(code: [UInt8], handshakeHash: [UInt8]) -> [UInt8] {
        let dsi = Array("CPace255".utf8)
        precondition(code.count < 0x80 && handshakeHash.count < 0x80)
        let zeroPad = max(0, 128 - (1 + dsi.count + 1 + code.count + 1))
        var out = [UInt8(dsi.count)] + dsi
        out += [UInt8(code.count)] + code
        out += [UInt8(zeroPad)] + [UInt8](repeating: 0, count: zeroPad)
        out += [UInt8(handshakeHash.count)] + handshakeHash
        out += [0x00]
        return out
    }

    static func generator(code: [UInt8], handshakeHash: [UInt8]) -> [UInt8] {
        Elligator2.map(Array(ColdCrypto.sha512(generatorString(code: code, handshakeHash: handshakeHash)).prefix(32)))
    }

    /// O lado do host: chave publica efemera sobre o gerador do codigo e o segredo com a chave do aparelho.
    static func run(code: [UInt8], handshakeHash: [UInt8], devicePublicKey: [UInt8], privateScalar: [UInt8]? = nil) throws -> Result {
        let scalar = try privateScalar ?? ColdCrypto.randomBytes(32)
        let gen = generator(code: code, handshakeHash: handshakeHash)
        let publicKey = try ColdCrypto.x25519(scalar: scalar, point: gen)
        let shared = try ColdCrypto.x25519(scalar: scalar, point: devicePublicKey)
        return Result(publicKey: publicKey, sharedSecret: shared)
    }
}
