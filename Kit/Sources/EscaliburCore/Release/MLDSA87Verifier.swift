import CCryptoBoringSSL
import Foundation

/// A conferencia de assinaturas ML-DSA-87 (FIPS 204), a assinatura pos-quantica da lista de versoes (pedido do dono,
/// 03/12/2026; docs/seguranca.md, "Versao autorizada"). Uma implementacao so para os tres lugares: o iPhone desde o iOS 17
/// (o CryptoKit so traz ML-DSA no iOS 26), o Android e os testes no Mac, todos pela BoringSSL que ja vem no projeto
/// (Sources/SwiftCrypto, travada por digesto). Os testes conferem que ela aceita a assinatura do Secure Enclave do Mac,
/// que e quem assina a lista.
///
/// So confere: nenhuma chave privada passa por aqui.
public enum MLDSA87Verifier {
    public static let publicKeyBytes = Int(MLDSA87_PUBLIC_KEY_BYTES)
    public static let signatureBytes = Int(MLDSA87_SIGNATURE_BYTES)
    /// O contexto do FIPS 204 tem no maximo 255 bytes.
    public static let maximumContextBytes = 255

    /// A assinatura `signature` e de `message`, com o contexto `context`, pela chave `publicKey` (os 2592 bytes da chave
    /// publica codificada). Qualquer tamanho fora do padrao, chave que nao le ou assinatura errada: false.
    public static func isValid(signature: [UInt8], message: [UInt8], context: [UInt8], publicKey: [UInt8]) -> Bool {
        guard publicKey.count == publicKeyBytes, signature.count == signatureBytes,
              context.count <= maximumContextBytes else { return false }
        var key = MLDSA87_public_key()
        let parsed: Bool = publicKey.withUnsafeBufferPointer { buffer in
            var cbs = CBS(data: buffer.baseAddress, len: buffer.count)
            // A BoringSSL recusa sobra de bytes depois da chave.
            return CCryptoBoringSSL_MLDSA87_parse_public_key(&key, &cbs) == 1
        }
        guard parsed else { return false }
        let rc: CInt = signature.withUnsafeBufferPointer { sig in
            message.withUnsafeBufferPointer { msg in
                context.withUnsafeBufferPointer { ctx in
                    CCryptoBoringSSL_MLDSA87_verify(&key, sig.baseAddress, sig.count, msg.baseAddress, msg.count,
                                                    ctx.baseAddress, ctx.count)
                }
            }
        }
        return rc == 1
    }
}
