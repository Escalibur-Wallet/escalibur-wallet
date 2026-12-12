@testable import EscaliburCore
import Foundation
import Testing

/// B2 (caca de bugs de 09/12/2026): o `KitText` do Android monta a chave do catalogo com o mesmo marcador que a Apple poe para
/// cada tipo interpolado. Antes, `UInt32` e `UInt64` viravam `%@`, a chave nao existia no catalogo, e tres textos do nucleo
/// saiam em portugues em todos os idiomas.
@Suite("Texto do Kit: a chave do Android e a do catalogo")
struct KitTextKeyTests {
    /// A chave do catalogo de um texto, montada como o `KitText` do Android monta (o mesmo `KitTextFormat.specifier`). Aqui, e
    /// nao no EscaliburCore: no binario do Mac, que nao tem `KitText`, ela trazia simbolos de fora novos so para os testes.
    struct CatalogKey: ExpressibleByStringInterpolation {
        let key: String
        init(stringLiteral value: String) { key = value }
        init(stringInterpolation: Interpolation) { key = stringInterpolation.key }
        struct Interpolation: StringInterpolationProtocol {
            var key = ""
            init(literalCapacity: Int, interpolationCount: Int) {}
            mutating func appendLiteral(_ literal: String) { key += literal.replacingOccurrences(of: "%", with: "%%") }
            mutating func appendInterpolation<T>(_ value: T) { key += NumberStyle.KitTextFormat.specifier(T.self) }
        }
    }

    static func catalogKeys() throws -> Set<String> {
        let path = caminhoNoAparelho(URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../App/EscaliburWallet/Resources/Localizable.xcstrings").standardized.path)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any]
        return Set((json?["strings"] as? [String: Any] ?? [:]).keys)
    }

    @Test("Cada tipo com o marcador que o compilador da Apple gera (swiftc -emit-localized-strings)")
    func specifiers() {
        #expect(NumberStyle.KitTextFormat.specifier(Int.self) == "%lld")
        #expect(NumberStyle.KitTextFormat.specifier(Int8.self) == "%d")
        #expect(NumberStyle.KitTextFormat.specifier(Int16.self) == "%d")
        #expect(NumberStyle.KitTextFormat.specifier(Int32.self) == "%d")
        #expect(NumberStyle.KitTextFormat.specifier(Int64.self) == "%lld")
        #expect(NumberStyle.KitTextFormat.specifier(UInt.self) == "%llu")
        #expect(NumberStyle.KitTextFormat.specifier(UInt8.self) == "%u")
        #expect(NumberStyle.KitTextFormat.specifier(UInt16.self) == "%u")
        #expect(NumberStyle.KitTextFormat.specifier(UInt32.self) == "%u")
        #expect(NumberStyle.KitTextFormat.specifier(UInt64.self) == "%llu")
        #expect(NumberStyle.KitTextFormat.specifier(Double.self) == "%lf")
        #expect(NumberStyle.KitTextFormat.specifier(Float.self) == "%f")
        #expect(NumberStyle.KitTextFormat.specifier(String.self) == "%@")
        #expect(NumberStyle.KitTextFormat.specifier(Int?.self) == "%@")
    }

    @Test("As tres chaves do relato existem no catalogo, com os tipos de verdade dos valores")
    func reportedKeysExist() throws {
        let catalog = try Self.catalogKeys()
        // XRPLSendEngine: `ownerCount` e UInt32 no leitor do XRP Ledger.
        let ownerCount: UInt32 = 3
        let xrpl = CatalogKey("Inclui \(ownerCount) objetos da conta, como linha de confiança ou oferta aberta.").key
        // EVMSendEngine: as confirmacoes do `TransactionStatus` sao UInt64.
        let confirmations: UInt64 = 12
        let evm = CatalogKey("Confirmado na rede, com \(confirmations) confirmações.").key
        // BridgeReview: as horas do prazo do Across sao UInt32, e o nome da rede, texto.
        let hours: UInt32 = 2
        let name = "Arbitrum"
        let bridge = CatalogKey("Sem entrega em \(hours) horas, o depósito volta para esta conta na \(name), algumas horas depois do prazo").key
        #expect(xrpl == "Inclui %u objetos da conta, como linha de confiança ou oferta aberta.")
        #expect(evm == "Confirmado na rede, com %llu confirmações.")
        #expect(bridge == "Sem entrega em %u horas, o depósito volta para esta conta na %@, algumas horas depois do prazo")
        for key in [xrpl, evm, bridge] { #expect(catalog.contains(key), "\(key)") }
    }

    #if !canImport(Darwin)
    @Test("No Android, o KitText monta a mesma chave e preenche os valores")
    func androidKitText() {
        let ownerCount: UInt32 = 3
        let text: KitText = "Inclui \(ownerCount) objetos da conta, como linha de confiança ou oferta aberta."
        #expect(text.key == "Inclui %u objetos da conta, como linha de confiança ou oferta aberta.")
        #expect(text.arguments == ["3"])
        let confirmations: UInt64 = 12
        let evm: KitText = "Confirmado na rede, com \(confirmations) confirmações."
        #expect(evm.key == "Confirmado na rede, com %llu confirmações.")
        #expect(KitText.fill(evm.key, evm.arguments) == "Confirmado na rede, com 12 confirmações.")
    }
    #endif
}
