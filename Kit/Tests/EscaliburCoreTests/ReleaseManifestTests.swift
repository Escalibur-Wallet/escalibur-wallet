#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import EscaliburCore

/// A lista assinada de versoes: so vale com assinaturas das chaves compiladas, no limiar, do
/// app certo; texto mexido depois de assinado nao passa.
@Suite("Versao autorizada: lista assinada")
struct ReleaseManifestTests {
    static let app = "app.escalibur.wallet"

    static func manifesto(_ versoes: [String] = ["1.0.0"], app: String = app) -> String {
        let itens = versoes.map { #"{"builds":["7"],"publicada":"2026-10-18","versao":"\#($0)"}"# }.joined(separator: ",")
        return #"{"app":"\#(app)","emitido":"2026-10-18T12:00:00Z","formato":1,"versoes":[\#(itens)]}"#
    }

    /// O arquivo com as assinaturas P-256 de `assinantes` e as ML-DSA-87 de `pq` (por padrao, a chave "p" de teste).
    static func arquivo(_ texto: String, assinantes: [(String, P256.Signing.PrivateKey)],
                        pq: [(String, PQTeste)] = [("p", .a)], contextoPQ: [UInt8] = ReleaseKeys.pqContext) throws -> Data {
        let assinaturas = try assinantes.map { id, chave in
            ["chave": id, "p256": try chave.signature(for: Data(texto.utf8)).rawRepresentation.base64EncodedString()]
        }
        let pqs = pq.map { id, chave in
            ["chave": id, "mldsa87": Data(chave.assinar(Array(texto.utf8), contexto: contextoPQ)).base64EncodedString()]
        }
        return try JSONSerialization.data(withJSONObject: ["manifesto": texto, "assinaturas": assinaturas, "pq": pqs])
    }

    /// A conferencia com a chave ML-DSA-87 "p" de teste confiada, salvo quando o teste diz outra.
    static func verificar(_ dados: Data, app: String, keys: [String: P256.Signing.PublicKey], threshold: Int,
                          pqKeys: [String: [UInt8]] = ["p": PQTeste.a.publica], pqThreshold: Int = 1) throws -> ReleaseManifest {
        try ReleaseManifest.verified(dados, app: app, keys: keys, threshold: threshold, pqKeys: pqKeys, pqThreshold: pqThreshold)
    }

    @Test("Assinada por uma chave confiavel: le as versoes e diz quem assinou")
    func valida() throws {
        let chave = P256.Signing.PrivateKey()
        let dados = try Self.arquivo(Self.manifesto(["1.0.0", "1.0.1"]), assinantes: [("a", chave)])
        let lista = try Self.verificar(dados, app: Self.app, keys: ["a": chave.publicKey], threshold: 1)
        #expect(lista.authorizes(version: "1.0.1") && !lista.authorizes(version: "1.0.2"))
        #expect(lista.signedBy == ["a"])
    }

    @Test("Chave desconhecida, assinatura de outro texto e limiar nao alcancado: recusa")
    func recusas() throws {
        let boa = P256.Signing.PrivateKey(), estranha = P256.Signing.PrivateKey()
        let texto = Self.manifesto()
        // Assinada por quem nao esta na lista.
        #expect(throws: ReleaseManifest.Failure.notEnoughSignatures) {
            try Self.verificar(try Self.arquivo(texto, assinantes: [("a", estranha)]), app: Self.app, keys: ["a": boa.publicKey], threshold: 1)
        }
        // O texto mudou depois da assinatura (uma versao a mais enfiada na lista).
        var mexido = try JSONSerialization.jsonObject(with: try Self.arquivo(texto, assinantes: [("a", boa)])) as! [String: Any]
        mexido["manifesto"] = Self.manifesto(["1.0.0", "6.6.6"])
        #expect(throws: ReleaseManifest.Failure.notEnoughSignatures) {
            try Self.verificar(try JSONSerialization.data(withJSONObject: mexido), app: Self.app, keys: ["a": boa.publicKey], threshold: 1)
        }
        // Duas de duas pedidas, uma so assinou; a mesma chave duas vezes conta uma.
        let segunda = P256.Signing.PrivateKey()
        let chaves = ["a": boa.publicKey, "b": segunda.publicKey]
        #expect(throws: ReleaseManifest.Failure.notEnoughSignatures) {
            try Self.verificar(try Self.arquivo(texto, assinantes: [("a", boa), ("a", boa)]), app: Self.app, keys: chaves, threshold: 2)
        }
        #expect(try Self.verificar(try Self.arquivo(texto, assinantes: [("a", boa), ("b", segunda)]), app: Self.app, keys: chaves, threshold: 2).signedBy == ["a", "b"])
        // Limiar zero nunca aceita.
        #expect(throws: ReleaseManifest.Failure.notEnoughSignatures) {
            try Self.verificar(try Self.arquivo(texto, assinantes: []), app: Self.app, keys: chaves, threshold: 0)
        }
    }

    @Test("Pos-quantica (03/12/2026): sem ML-DSA-87, de chave estranha, de outro texto ou contexto, ou limiar zero: recusa")
    func posQuantica() throws {
        let p256 = P256.Signing.PrivateKey()
        let texto = Self.manifesto()
        let chaves = ["a": p256.publicKey]
        // Com as duas: passa.
        #expect(try Self.verificar(try Self.arquivo(texto, assinantes: [("a", p256)]), app: Self.app, keys: chaves, threshold: 1).signedBy == ["a"])
        // A P-256 certa sem nenhuma ML-DSA-87 (a lista de um build de antes, ou quem quebrou a P-256): nao passa.
        #expect(throws: ReleaseManifest.Failure.notEnoughSignatures) {
            try Self.verificar(try Self.arquivo(texto, assinantes: [("a", p256)], pq: []), app: Self.app, keys: chaves, threshold: 1)
        }
        let semCampo = try JSONSerialization.data(withJSONObject: ["manifesto": texto, "assinaturas": [
            ["chave": "a", "p256": try p256.signature(for: Data(texto.utf8)).rawRepresentation.base64EncodedString()]]])
        #expect(throws: ReleaseManifest.Failure.notEnoughSignatures) {
            try Self.verificar(semCampo, app: Self.app, keys: chaves, threshold: 1)
        }
        // ML-DSA-87 de chave que o app nao conhece, com o nome da confiada.
        #expect(throws: ReleaseManifest.Failure.notEnoughSignatures) {
            try Self.verificar(try Self.arquivo(texto, assinantes: [("a", p256)], pq: [("p", .estranha)]), app: Self.app, keys: chaves, threshold: 1)
        }
        // Com outro contexto (a mesma chave assinando outra coisa nao vale para a lista).
        #expect(throws: ReleaseManifest.Failure.notEnoughSignatures) {
            try Self.verificar(try Self.arquivo(texto, assinantes: [("a", p256)], contextoPQ: Array("outro".utf8)), app: Self.app, keys: chaves, threshold: 1)
        }
        // A ML-DSA-87 de outro texto, com a P-256 do texto certo.
        var trocada = try JSONSerialization.jsonObject(with: try Self.arquivo(texto, assinantes: [("a", p256)])) as! [String: Any]
        let outra = try JSONSerialization.jsonObject(with: try Self.arquivo(Self.manifesto(["6.6.6"]), assinantes: [("a", p256)])) as! [String: Any]
        trocada["pq"] = outra["pq"]
        #expect(throws: ReleaseManifest.Failure.notEnoughSignatures) {
            try Self.verificar(try JSONSerialization.data(withJSONObject: trocada), app: Self.app, keys: chaves, threshold: 1)
        }
        // Duas de duas: a mesma chave com dois nomes conta uma; duas chaves passam.
        let duas = ["p": PQTeste.a.publica, "q": PQTeste.b.publica]
        #expect(throws: ReleaseManifest.Failure.notEnoughSignatures) {
            try Self.verificar(try Self.arquivo(texto, assinantes: [("a", p256)], pq: [("p", .a), ("q", .a)]), app: Self.app, keys: chaves, threshold: 1,
                               pqKeys: ["p": PQTeste.a.publica, "q": PQTeste.a.publica], pqThreshold: 2)
        }
        #expect(try Self.verificar(try Self.arquivo(texto, assinantes: [("a", p256)], pq: [("p", .a), ("q", .b)]), app: Self.app, keys: chaves, threshold: 1,
                                   pqKeys: duas, pqThreshold: 2).signedBy == ["a"])
        // Limiar zero nunca aceita, nem com assinatura boa.
        #expect(throws: ReleaseManifest.Failure.notEnoughSignatures) {
            try Self.verificar(try Self.arquivo(texto, assinantes: [("a", p256)]), app: Self.app, keys: chaves, threshold: 1, pqThreshold: 0)
        }
        // Base64 quebrado ou assinatura cortada: nao conta.
        var cortada = try JSONSerialization.jsonObject(with: try Self.arquivo(texto, assinantes: [("a", p256)])) as! [String: Any]
        let original = (cortada["pq"] as! [[String: String]])[0]["mldsa87"]!
        cortada["pq"] = [["chave": "p", "mldsa87": String(original.dropLast(8))], ["chave": "p", "mldsa87": "@@@"]]
        #expect(throws: ReleaseManifest.Failure.notEnoughSignatures) {
            try Self.verificar(try JSONSerialization.data(withJSONObject: cortada), app: Self.app, keys: chaves, threshold: 1)
        }
    }

    @Test("ML-DSA-87: a assinatura do Secure Enclave do Mac confere pela BoringSSL do app; qualquer mudanca nao")
    func secureEnclave() throws {
        let pasta = try #require(Bundle.module.url(forResource: "mldsa87-secure-enclave", withExtension: nil, subdirectory: "Fixtures"))
        let publica = [UInt8](try Data(contentsOf: pasta.appendingPathComponent("publica.bin")))
        let assinatura = [UInt8](try Data(contentsOf: pasta.appendingPathComponent("assinatura.bin")))
        // Assinada em 03/12/2026 por uma chave descartavel do Secure Enclave (CryptoKit SecureEnclave.MLDSA87), mensagem
        // "teste", contexto "escalibur-versoes-1".
        let mensagem = Array("teste".utf8), contexto = Array("escalibur-versoes-1".utf8)
        #expect(MLDSA87Verifier.isValid(signature: assinatura, message: mensagem, context: contexto, publicKey: publica))
        #expect(!MLDSA87Verifier.isValid(signature: assinatura, message: Array("testf".utf8), context: contexto, publicKey: publica))
        #expect(!MLDSA87Verifier.isValid(signature: assinatura, message: mensagem, context: [], publicKey: publica))
        var mexida = assinatura
        mexida[100] ^= 1
        #expect(!MLDSA87Verifier.isValid(signature: mexida, message: mensagem, context: contexto, publicKey: publica))
        #expect(!MLDSA87Verifier.isValid(signature: Array(assinatura.dropLast()), message: mensagem, context: contexto, publicKey: publica))
        #expect(!MLDSA87Verifier.isValid(signature: assinatura, message: mensagem, context: contexto, publicKey: Array(publica.dropLast())))
        #expect(!MLDSA87Verifier.isValid(signature: assinatura, message: mensagem, context: [UInt8](repeating: 1, count: 256), publicKey: publica))
    }

    @Test("ML-DSA-87: o CryptoKit do Mac assina e a BoringSSL do app confere (o mesmo FIPS 204)")
    func cryptoKitInterop() throws {
        #if canImport(CryptoKit)
        if #available(macOS 26.0, iOS 26.0, *) {
            let chave = try MLDSA87.PrivateKey()
            let texto = Array(Self.manifesto().utf8)
            let assinatura = [UInt8](try chave.signature(for: texto, context: ReleaseKeys.pqContext))
            #expect(MLDSA87Verifier.isValid(signature: assinatura, message: texto, context: ReleaseKeys.pqContext,
                                            publicKey: [UInt8](chave.publicKey.rawRepresentation)))
        }
        #endif
    }

    @Test("As chaves ML-DSA-87 do app: 2592 bytes cada, e o contexto fixo")
    func chavesPQ() {
        #expect(ReleaseKeys.pqTrusted.count == ReleaseKeys.pqPublished.count)
        #expect(ReleaseKeys.pqTrusted.values.allSatisfy { $0.count == MLDSA87Verifier.publicKeyBytes })
        #expect(ReleaseKeys.pqThreshold >= 1)
        #expect(ReleaseKeys.pqContext == Array("app.escalibur.wallet/versoes/1".utf8))
    }

    @Test("Lista de outro app, formato desconhecido ou arquivo ilegivel: recusa")
    func outroApp() throws {
        let chave = P256.Signing.PrivateKey()
        #expect(throws: ReleaseManifest.Failure.wrongApp) {
            try Self.verificar(try Self.arquivo(Self.manifesto(app: "outro.app"), assinantes: [("a", chave)]), app: Self.app, keys: ["a": chave.publicKey], threshold: 1)
        }
        let formato2 = Self.manifesto().replacingOccurrences(of: #""formato":1"#, with: #""formato":2"#)
        #expect(throws: ReleaseManifest.Failure.unknownFormat) {
            try Self.verificar(try Self.arquivo(formato2, assinantes: [("a", chave)]), app: Self.app, keys: ["a": chave.publicKey], threshold: 1)
        }
        #expect(throws: ReleaseManifest.Failure.malformed) {
            try Self.verificar(Data("<html>404</html>".utf8), app: Self.app, keys: ["a": chave.publicKey], threshold: 1)
        }
    }

    @Test("Atualizacao obrigatoria: abaixo da minima ou numa das versoes; sem o campo, nenhuma")
    func obrigatoria() throws {
        let chave = P256.Signing.PrivateKey()
        func lista(_ obrigatoria: String?) throws -> ReleaseManifest {
            var texto = Self.manifesto(["1.0.0", "1.0.1", "1.0.2"])
            if let obrigatoria { texto = texto.replacingOccurrences(of: #""formato":1,"#, with: #""formato":1,"obrigatoria":\#(obrigatoria),"#) }
            return try Self.verificar(try Self.arquivo(texto, assinantes: [("a", chave)]), app: Self.app, keys: ["a": chave.publicKey], threshold: 1)
        }
        #expect(try lista(nil).mandatory == nil)
        let minima = try #require(try lista(#"{"minima":"1.0.2"}"#).mandatory)
        #expect(minima.requires("1.0.0") && minima.requires("1.0.1") && !minima.requires("1.0.2") && !minima.requires("1.0.3"))
        let versoes = try #require(try lista(#"{"versoes":["1.0.0"]}"#).mandatory)
        #expect(versoes.requires("1.0.0") && !versoes.requires("1.0.1"))
        let juntas = try #require(try lista(#"{"minima":"1.0.1","versoes":["1.0.1"]}"#).mandatory)
        #expect(juntas.requires("1.0.0") && juntas.requires("1.0.1") && !juntas.requires("1.0.2"))
        // Minima fora do formato nao obriga ninguem.
        #expect(try #require(try lista(#"{"minima":"1.0.x"}"#).mandatory).requires("1.0.0") == false)
        // De outro tipo: a lista vale, sem obrigacao (nunca a lista mexida do alarme).
        #expect(try lista(#""x""#).mandatory == nil)
        #expect(try lista(#"{"minima":1}"#).mandatory == ReleaseManifest.Mandatory(minimum: nil, versions: []))
        #expect(try lista(#"{"versoes":["1.0.1",null]}"#).mandatory == ReleaseManifest.Mandatory(minimum: nil, versions: []))
    }

    @Test("Liberada: so a versao com o dia da liberacao; de outro tipo, nao liberada")
    func liberada() throws {
        let chave = P256.Signing.PrivateKey()
        let texto = Self.manifesto(["1.0.0", "1.0.1", "1.0.2"])
            .replacingOccurrences(of: #""versao":"1.0.0""#, with: #""liberada":"2026-10-20","versao":"1.0.0""#)
            .replacingOccurrences(of: #""versao":"1.0.1""#, with: #""liberada":true,"versao":"1.0.1""#)
        let lista = try Self.verificar(try Self.arquivo(texto, assinantes: [("a", chave)]), app: Self.app, keys: ["a": chave.publicKey], threshold: 1)
        #expect(lista.released(version: "1.0.0") && !lista.released(version: "1.0.1") && !lista.released(version: "1.0.2"))
        #expect(lista.authorizes(version: "1.0.1") && lista.authorizes(version: "1.0.2"))
    }

    @Test("Android: o build liberado, o dia, o SDK e a regra; de outro tipo, sem liberacao ou sem regra")
    func android() throws {
        let chave = P256.Signing.PrivateKey()
        func lista(_ android: String) throws -> ReleaseManifest {
            let texto = Self.manifesto(["1.0.0"]).replacingOccurrences(of: #"{"app""#, with: #"{"android":\#(android),"app""#)
            return try Self.verificar(try Self.arquivo(texto, assinantes: [("a", chave)]), app: Self.app, keys: ["a": chave.publicKey], threshold: 1)
        }
        #expect(try lista(#"{"build":"1012","liberada":"2026-11-08","minimo":"1011","sdk":30}"#).android
                == ReleaseManifest.Android(build: 1012, released: "2026-11-08", minimumSDK: 30, mandatoryBelow: 1011))
        #expect(try lista(#"{"build":"1012","liberada":"2026-11-08"}"#).android
                == ReleaseManifest.Android(build: 1012, released: "2026-11-08", minimumSDK: nil, mandatoryBelow: nil))
        #expect(try lista(#"{"build":"1012","liberada":"2026-11-08","minimo":1011,"sdk":"30"}"#).android
                == ReleaseManifest.Android(build: 1012, released: "2026-11-08", minimumSDK: nil, mandatoryBelow: nil))
        // Build do iPhone, de outro tipo, sem o dia, ou o campo de outro tipo: a lista vale, sem liberacao do Android.
        for android in [#"{"build":"19","liberada":"2026-11-08"}"#, #"{"build":1012,"liberada":"2026-11-08"}"#, #"{"build":"1012"}"#, #""1012""#, "[]"] {
            let manifesto = try lista(android)
            #expect(manifesto.android == nil && manifesto.authorizes(version: "1.0.0"))
        }
        #expect(try lista("null").version(ofBuild: 7) == "1.0.0")
        #expect(try lista("null").version(ofBuild: 1012) == nil)
    }

    @Test("Versao mais nova, numero a numero")
    func comparacao() {
        #expect(ReleaseManifest.isNewer("1.0.10", than: "1.0.9"))
        #expect(ReleaseManifest.isNewer("1.1", than: "1.0.9"))
        #expect(!ReleaseManifest.isNewer("1.0.0", than: "1.0.0"))
        #expect(!ReleaseManifest.isNewer("1.0", than: "1.0.0"))
        #expect(!ReleaseManifest.isNewer("1.0.0-beta", than: "0.9"))
    }

    @Test("As chaves compiladas: todas leem como P-256, e o limiar cabe nelas")
    func chavesCompiladas() {
        #expect(ReleaseKeys.trusted.count == ReleaseKeys.published.count)
        #expect(ReleaseKeys.threshold >= 1 && ReleaseKeys.threshold <= ReleaseKeys.trusted.count)
        // Nenhuma chave publicada com dois nomes: o limiar conta chaves (auditoria 8, 14/11/2026).
        #expect(Set(ReleaseKeys.trusted.values.map(\.rawRepresentation)).count == ReleaseKeys.trusted.count)
    }

    @Test("Auditoria 8: a mesma chave com dois nomes conta uma vez no limiar")
    func mesmaChaveDoisNomes() throws {
        let chave = P256.Signing.PrivateKey(), outra = P256.Signing.PrivateKey()
        let texto = Self.manifesto()
        let apelidos = ["nome-novo": chave.publicKey, "nome-antigo": chave.publicKey]
        #expect(throws: ReleaseManifest.Failure.notEnoughSignatures) {
            try Self.verificar(try Self.arquivo(texto, assinantes: [("nome-novo", chave), ("nome-antigo", chave)]),
                                         app: Self.app, keys: apelidos, threshold: 2)
        }
        // Duas chaves de verdade fecham o limiar de dois.
        let duas = ["a": chave.publicKey, "b": outra.publicKey]
        #expect(try Self.verificar(try Self.arquivo(texto, assinantes: [("a", chave), ("b", outra)]), app: Self.app, keys: duas,
                                             threshold: 2).signedBy == ["a", "b"])
    }

    /// A lista que o site publica (`site/versoes.json`, assinada no Mac do dono) passa pelo
    /// mesmo codigo que o app usa, com as chaves compiladas, e autoriza a versao do projeto.
    @Test("A lista do site confere com as chaves do app")
    func listaDoSite() throws {
        let raiz = URL(fileURLWithPath: caminhoNoAparelho(#filePath)).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let arquivo = raiz.appendingPathComponent("site/versoes.json")
        guard let data = try? Data(contentsOf: arquivo) else { return }
        let lista = try ReleaseManifest.verified(data, app: Self.app)
        #expect(lista.signedBy.count >= ReleaseKeys.threshold)
        let projeto = try String(contentsOf: raiz.appendingPathComponent("project.yml"), encoding: .utf8)
        let versao = projeto.firstMatch(of: /MARKETING_VERSION: "([0-9.]+)"/).map { String($0.1) }
        let build = projeto.firstMatch(of: /CURRENT_PROJECT_VERSION: "([0-9]+)"/).map { String($0.1) }
        #expect(versao.map(lista.authorizes(version:)) == true, "a versao do project.yml nao esta na lista")
        // O app leva esta lista: um build fora dela sairia trancado. Subir o build pede a
        // assinatura antes (docs/release.md).
        #expect(lista.versions.contains { $0.version == versao && build.map($0.builds.contains) == true },
                "o build do project.yml nao esta na lista assinada: assine antes (tools/versoes/versoes.swift autorizar)")
    }

    /// A lista do app (a que vai no bundle) e a do site conferem so com o nome de hoje da chave
    /// do Mac. O nome antigo saiu das duas em 23/10/2026.
    @Test("Lista do app e do site: so o nome de hoje da chave")
    func listasComONomeNovo() throws {
        let raiz = URL(fileURLWithPath: caminhoNoAparelho(#filePath)).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        // Fora do repositorio (os testes rodando num aparelho Android), nao ha o que conferir.
        guard let doApp = try? Data(contentsOf: raiz.appendingPathComponent("App/EscaliburWallet/Resources/Versoes/versoes.json")),
              let doSite = try? Data(contentsOf: raiz.appendingPathComponent("site/versoes.json")) else { return }
        #expect(try ReleaseManifest.verified(doApp, app: Self.app).signedBy == Set(ReleaseKeys.published.keys))
        let nomes = { (dados: Data) in
            Set(((try? JSONSerialization.jsonObject(with: dados) as? [String: Any])?["assinaturas"] as? [[String: Any]] ?? [])
                .compactMap { $0["chave"] as? String })
        }
        #expect(nomes(doApp) == Set(ReleaseKeys.published.keys), "a lista do app leva um nome de chave a mais")
        #expect(nomes(doSite) == Set(ReleaseKeys.published.keys), "a lista do site leva um nome de chave a mais")
        #expect(try ReleaseManifest.verified(doSite, app: Self.app).signedBy == ["escalibur-mac-1"])
    }
}
