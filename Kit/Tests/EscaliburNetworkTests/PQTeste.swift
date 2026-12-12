import CCryptoBoringSSL
import Foundation

/// (Copia do EscaliburCoreTests: cada alvo de teste tem a sua.) Chaves ML-DSA-87 de teste, de sementes fixas (nunca usadas fora dos testes), e a assinatura delas pela BoringSSL: a
/// segunda assinatura da lista de versoes (03/12/2026). A interoperabilidade com o Secure Enclave do Mac, que assina a
/// lista de verdade, e conferida por uma assinatura dele guardada em Fixtures/mldsa87-secure-enclave.
struct PQTeste {
    let publica: [UInt8]
    private let semente: [UInt8]

    init(_ byte: UInt8) {
        semente = [UInt8](repeating: byte, count: Int(MLDSA_SEED_BYTES))
        var privada = MLDSA87_private_key()
        var publicaBruta = MLDSA87_public_key()
        precondition(semente.withUnsafeBufferPointer { CCryptoBoringSSL_MLDSA87_private_key_from_seed(&privada, $0.baseAddress, $0.count) } == 1)
        precondition(CCryptoBoringSSL_MLDSA87_public_from_private(&publicaBruta, &privada) == 1)
        var cbb = CBB()
        precondition(CCryptoBoringSSL_CBB_init(&cbb, Int(MLDSA87_PUBLIC_KEY_BYTES)) == 1)
        defer { CCryptoBoringSSL_CBB_cleanup(&cbb) }
        precondition(CCryptoBoringSSL_MLDSA87_marshal_public_key(&cbb, &publicaBruta) == 1)
        publica = [UInt8](UnsafeBufferPointer(start: CCryptoBoringSSL_CBB_data(&cbb), count: CCryptoBoringSSL_CBB_len(&cbb)))
    }

    func assinar(_ mensagem: [UInt8], contexto: [UInt8]) -> [UInt8] {
        var privada = MLDSA87_private_key()
        precondition(semente.withUnsafeBufferPointer { CCryptoBoringSSL_MLDSA87_private_key_from_seed(&privada, $0.baseAddress, $0.count) } == 1)
        var saida = [UInt8](repeating: 0, count: Int(MLDSA87_SIGNATURE_BYTES))
        let rc = saida.withUnsafeMutableBufferPointer { s in
            mensagem.withUnsafeBufferPointer { m in
                contexto.withUnsafeBufferPointer { c in
                    CCryptoBoringSSL_MLDSA87_sign(s.baseAddress, &privada, m.baseAddress, m.count, c.baseAddress, c.count)
                }
            }
        }
        precondition(rc == 1)
        return saida
    }

    static let a = PQTeste(0x11)
    static let b = PQTeste(0x22)
    static let estranha = PQTeste(0x33)
}
