#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import EscaliburCore
import Foundation

/// O pacote instalado: o nome, a versao e o build, lidos do sistema pelo JNI (`Cofre.pacote`, o PackageManager) e nao do
/// que a interface diz, uma vez por processo.
///
/// O que a trava garante (docs/seguranca.md, "Aviso de app adulterado no Android"): e um alarme contra o reempacotamento
/// simples e contra um build de numero que a lista assinada nao autoriza. Quem altera o nucleo (o .so) tira esta conferencia
/// junto: nenhuma conferencia de dentro do app resiste a quem reescreve o app.
enum Pacote {
    struct Aviso: Encodable {
        let titulo: String
        let mensagem: String
        let seguroTitulo: String
        let seguroTexto: String
        let passos: [String]
        let nota: String
        let rodape: String
    }

    nonisolated(unsafe) private static var lido = false
    nonisolated(unsafe) private static var marca: String?
    nonisolated(unsafe) private static var idioma = "pt"
    nonisolated(unsafe) private(set) static var versao = "0"
    /// O build instalado (o versionCode), so digitos; "0" sem ele. A varredura do cofre roda uma vez por build (`Sessao`).
    nonisolated(unsafe) private(set) static var build = "0"
    /// O SHA-256 (hex) do certificado que assinou o APK, como o sistema o le; vazio sem ele. Recebido e guardado, e hoje NAO
    /// decide nada: a comparacao espera o digesto do certificado de assinatura da Play, que o dono ainda vai fornecer. Quando
    /// ele chegar, entra no `avaliar` (certificado diferente, marca).
    nonisolated(unsafe) private(set) static var certificado = ""

    struct Identidade {
        var nome = ""
        var versao = "0"
        var build = "0"
        var certificado = ""
        /// O sistema respondeu com as quatro linhas.
        var lida = false
    }

    /// A identidade pelo JNI. Sem resposta, ou com outra forma: a identidade vazia ("", "0", "0"), que nenhuma lista autoriza.
    static func identidade() -> Identidade {
        guard let dados = Cofre.identidadeDoPacote() else { return Identidade() }
        let linhas = String(decoding: dados, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard linhas.count == 4, !linhas[0].isEmpty else { return Identidade() }
        return Identidade(nome: linhas[0], versao: linhas[1], build: linhas[2], certificado: linhas[3], lida: true)
    }

    /// Quando a identidade foi pedida ao sistema pela ultima vez, no relogio que nao volta atras (segundos desde o boot).
    nonisolated(unsafe) private static var ultimaLeitura: TimeInterval?
    /// Quando a identidade foi pedida pela primeira vez neste processo, no mesmo relogio.
    nonisolated(unsafe) private static var primeiraLeitura: TimeInterval?
    /// O intervalo minimo entre duas leituras de novo (`aviso`), para nao bater no sistema a cada retrato do estado.
    private static let intervaloDeLeitura: TimeInterval = 1
    /// Por quanto tempo, a partir da primeira leitura, a identidade que o sistema ainda nao respondeu trava a carteira SEM o
    /// texto de app adulterado. Passado isso sem resposta, o texto aparece, como antes.
    private static let carenciaDoTexto: TimeInterval = 5
    private static let trava = NSLock()

    /// Na abertura do nucleo (`iniciar`), sempre: o que a interface manda no pedido nao entra. Com a identidade vazia (o sistema
    /// nao respondeu), o Release marca (a carteira trava) e a proxima leitura tenta de novo: uma falha passageira do sistema nao
    /// deixa a marca ate o processo morrer, e a identidade lida uma vez vale pelo processo. A proxima leitura e a do `iniciar`
    /// seguinte ou, antes dele, a do `aviso` (revisao de 08/12/2026).
    static func abrir(_ identidade: Identidade, idioma: String) {
        trava.lock(); defer { trava.unlock() }
        self.idioma = idioma
        ler(identidade)
    }

    /// Sob `trava`. A identidade lida uma vez vale pelo processo.
    private static func ler(_ identidade: Identidade) {
        guard !lido else { return }
        let agora = ProcessInfo.processInfo.systemUptime
        ultimaLeitura = agora
        if primeiraLeitura == nil { primeiraLeitura = agora }
        lido = identidade.lida
        versao = "\(identidade.versao) (\(identidade.build))"
        let soDigitos = !identidade.build.isEmpty && identidade.build.utf8.allSatisfy({ (0x30...0x39).contains($0) })
        build = soDigitos ? identidade.build : "0"
        certificado = identidade.certificado
        #if !DEBUG
        marca = avaliar(nome: identidade.nome, versao: identidade.versao, build: identidade.build)
        #endif
        // O build do app no teto das migracoes do cofre (`RootKeyVault.appBuild`): tambem quando a identidade so chegou
        // numa leitura depois do `iniciar`, que antes deixava o teto sem o build ate o processo morrer.
        if build != "0" { Chaves.root.appBuild = build }
    }

    /// O que o `aviso` precisa, copiado sob a trava: a marca, o idioma, e se a marca ja pode aparecer com o texto.
    private struct Leitura {
        let marca: String?
        let idioma: String
        /// A identidade foi lida, ou a carencia do texto passou sem o sistema responder.
        let comTexto: Bool
    }

    /// A identidade que o sistema ainda nao respondeu neste processo e pedida de novo, no maximo uma vez por
    /// `intervaloDeLeitura`. Antes, uma falha passageira do PackageManager no `iniciar` deixava o aviso de app adulterado na
    /// tela ate o `iniciar` seguinte, e a Activity quase nunca e recriada (revisao de 08/12/2026).
    ///
    /// Devolve a copia lida sob a trava (revisao de 08/12/2026): a leitura de novo grava a marca de outra thread, e o `aviso`
    /// a lia solta, fora da trava.
    private static func lerDeNovoSeFaltou() -> Leitura {
        trava.lock(); defer { trava.unlock() }
        let agora = ProcessInfo.processInfo.systemUptime
        if !lido {
            if let ultimaLeitura, agora - ultimaLeitura < intervaloDeLeitura {
                // Ainda nao e hora de pedir de novo.
            } else {
                ler(identidade())
            }
        }
        let naCarencia = !lido && (primeiraLeitura.map { agora - $0 < carenciaDoTexto } ?? true)
        return Leitura(marca: marca, idioma: idioma, comTexto: !naCarencia)
    }

    /// So o que veio no app: a lista dentro do APK.
    private static func avaliar(nome: String, versao: String, build: String) -> String? {
        let atual = "\(versao) (\(build))"
        guard let pasta = CoreResources.directory,
              let dados = try? Data(contentsOf: URL(fileURLWithPath: pasta).appendingPathComponent(d(o)).appendingPathComponent(d(n) + "." + d(x)))
        else { return atual }
        // As chaves e o limiar da lista de versoes (`ReleaseKeys`), os mesmos da tela de atualizar: antes, uma copia embaralhada
        // da mesma chave (a escalibur-mac-1) com o limiar 1 fixo, que ficaria para tras no dia em que a lista pedir duas.
        let lista = try? ReleaseManifest.verified(dados, app: nome, keys: ReleaseKeys.trusted, threshold: ReleaseKeys.threshold,
                                                pqKeys: ReleaseKeys.pqTrusted, pqThreshold: ReleaseKeys.pqThreshold)
        let certo = lista?.versions.contains { $0.version == versao && $0.builds.contains(build) } ?? false
        return certo ? nil : atual
    }

    /// Destravado com a marca de pe: trava de novo. Vale a cada retrato do estado. Sem a identidade lida, tenta ler antes.
    ///
    /// Com a identidade ainda nao lida (o sistema nao respondeu), a carteira trava do mesmo jeito, mas sem o texto de app
    /// adulterado, durante a carencia (`carenciaDoTexto`): antes, uma falha passageira do sistema na abertura mostrava o aviso
    /// de adulteracao por ate um segundo (revisao de 08/12/2026). Continua fechando na duvida: nada abre sem a identidade
    /// conferida, e se o sistema nao responder ate o fim da carencia, o texto aparece.
    static func aviso() -> Aviso? {
        let leitura = lerDeNovoSeFaltou()
        guard let marca = leitura.marca else { return nil }
        if Sessao.shared.fase == .unlocked { Sessao.shared.travar() }
        guard leitura.comTexto else { return nil }
        let texto = (leitura.idioma.hasPrefix("pt") ? p : e).map(d)
        return Aviso(titulo: texto[0], mensagem: texto[1].replacingOccurrences(of: "%@", with: marca), seguroTitulo: texto[2],
                     seguroTexto: texto[3], passos: [texto[4]], nota: texto[6], rodape: texto[5])
    }

    private static func b(_ bytes: [UInt8]) -> Data {
        Data(bytes.enumerated().map { $1 ^ UInt8(truncatingIfNeeded: $0 &* 167 &+ 89) })
    }

    private static func d(_ bytes: [UInt8]) -> String {
        String(decoding: b(bytes), as: UTF8.self)
    }

    private static let p: [[UInt8]] = [
        [
            29, 101, 211, 43, 150, 232, 34, 135, 254, 75, 255, 243, 64, 181, 91, 86, 172, 30, 99, 223, 17, 101,
            197, 59, 33, 204, 42, 214, 245, 37, 136, 249,
        ],
        [
            28, 115, 211, 47, 213, 234, 38, 152, 226, 251, 124, 233, 13, 176, 20, 2, 168, 0, 103, 146, 69, 109,
            147, 127, 65, 132, 111, 152, 94, 231, 132, 178, 77, 133, 234, 14, 180, 92, 66, 185, 2, 113, 209, 7,
            121, 193, 41, 99, 137, 52, 150, 190, 0, 159, 240, 91, 141, 225, 77, 163, 15, 30, 235, 2, 118, 179,
            20, 103, 195, 57, 111, 199, 52, 150, 235, 35, 205, 245, 87, 133, 252, 243, 126, 19, 5, 184, 22, 116,
            181, 7, 122, 150, 60, 96, 222, 62, 141, 197, 53, 143, 231, 28, 140, 170, 82, 27, 204, 66, 164, 19,
            116, 226, 13, 117, 219, 63, 43, 140, 18, 218, 196, 57, 154, 255, 77, 129, 171, 86, 184, 160, 98, 189,
            22, 125, 175, 3, 115, 205, 45, 38, 200, 39, 143, 97, 232, 208, 254, 80, 147, 233, 64, 174, 232, 79,
            174, 24, 121, 171, 69,
        ],
        [
            10, 101, 210, 61, 213, 250, 54, 132, 245, 87, 172, 166, 78, 187, 21, 86, 160, 30, 98, 223, 8, 44,
            195, 40, 110, 220, 42, 145, 244, 32, 132, 225,
        ],
        [
            24, 115, 135, 62, 148, 240, 34, 156, 227, 89, 172, 166, 73, 181, 91, 65, 168, 2, 99, 219, 12, 126,
            210, 122, 100, 219, 59, 53, 62, 43, 203, 241, 80, 134, 245, 79, 177, 29, 80, 234, 2, 119, 210, 3,
            99, 192, 62, 34, 199, 63, 215, 253, 45, 133, 227, 26, 133, 237, 15, 165, 24, 67, 190, 0, 120, 174,
            164, 169, 212, 124, 103, 207, 34, 140, 250, 102, 142, 241, 87, 151, 229, 81, 165, 80, 5, 130, 22, 105,
            181, 9, 47, 192, 56, 118, 216, 145, 90, 207, 107, 206, 244, 28, 128, 235, 67, 172, 26, 79, 191, 21,
            59, 164, 0, 115, 214, 126, 103, 192, 60, 139, 212, 45, 142, 242, 92, 202,
        ],
        [
            24, 99, 200, 35, 133, 253, 45, 130, 244, 24, 176, 166, 76, 162, 18, 81, 166, 80, 121, 209, 69, 127,
            218, 46, 100, 136, 43, 151, 189, 1, 152, 241, 88, 140, 238, 76, 160, 14, 3, 175, 81, 121, 203, 19,
            108, 216, 50, 120, 204, 112, 152, 190, 36, 156, 227, 26, 145, 233, 93, 183, 93, 69, 235, 4, 124, 178,
            20, 205, 22, 51, 35, 201, 62, 138, 237, 47, 138, 253, 95, 131, 165, 16, 182, 13, 86, 165, 29, 123,
            165, 9, 47, 198, 56, 104, 202, 114, 188, 211, 36, 143, 249, 85, 129, 255, 67, 244, 95, 87, 184, 21,
            117, 166, 6, 48, 210, 50, 100, 140, 32, 155, 200, 58, 193,
        ],
        [
            26, 97, 213, 58, 144, 245, 49, 139, 177, 93, 178, 166, 65, 187, 24, 73, 173, 31, 96, 208,
        ],
        [
            24, 32, 196, 47, 135, 232, 38, 131, 227, 89, 255, 240, 66, 184, 15, 67, 233, 1, 98, 223, 11, 104,
            220, 122, 110, 136, 46, 134, 237, 100, 141, 253, 75, 192, 230, 90, 160, 29, 79, 163, 11, 121, 219, 9,
            45, 196, 58, 112, 200, 112, 130, 243, 36, 204, 229, 95, 147, 251, 236, 117, 18, 4, 170, 1, 106, 169,
            9, 111, 209, 61, 35, 218, 52, 148, 254, 102, 168, 231, 88, 131, 229, 89, 181, 11, 87, 226,
        ],
    ]
    private static let e: [[UInt8]] = [
        [
            14, 101, 135, 42, 144, 232, 38, 137, 229, 93, 187, 166, 76, 244, 19, 67, 170, 27, 126, 208, 2, 44,
            210, 46, 117, 205, 34, 134, 233,
        ],
        [
            13, 104, 206, 61, 213, 234, 38, 152, 226, 81, 176, 232, 13, 187, 29, 2, 189, 24, 114, 158, 4, 124,
            195, 118, 33, 141, 15, 218, 189, 32, 132, 247, 74, 142, 160, 90, 245, 31, 66, 184, 3, 97, 159, 35,
            126, 215, 58, 110, 192, 50, 130, 236, 98, 159, 179, 73, 136, 239, 65, 183, 9, 81, 185, 23, 35, 224,
            20, 97, 216, 57, 108, 196, 52, 216, 239, 41, 158, 231, 82, 128, 229, 73, 247, 10, 87, 165, 22, 126,
            225, 28, 96, 150, 41, 101, 198, 34, 156, 210, 103, 153, 252, 72, 139, 170, 88, 172, 12, 6, 174, 27,
            127, 167, 71, 48, 227, 54, 96, 140, 22, 137, 194, 41, 131, 255, 95, 145, 249, 18, 173, 229, 70, 163,
            85, 117, 176, 74, 120, 214, 41, 99, 222, 32, 146, 197, 40, 132, 254, 80, 130, 162,
        ],
        [
            0, 111, 210, 60, 213, 250, 54, 132, 245, 75, 255, 244, 72, 185, 26, 75, 167, 80, 103, 204, 10, 120,
            214, 57, 117, 205, 43,
        ],
        [
            13, 104, 194, 110, 130, 253, 47, 134, 244, 76, 248, 245, 13, 163, 20, 80, 173, 3, 55, 223, 23, 105,
            147, 63, 111, 203, 61, 143, 237, 48, 142, 246, 25, 143, 233, 66, 172, 92, 74, 164, 81, 108, 215, 15,
            126, 148, 43, 106, 198, 62, 146, 185, 54, 204, 224, 95, 130, 253, 93, 191, 9, 93, 235, 17, 113, 169,
            23, 32, 149, 21, 109, 138, 37, 144, 246, 53, 205, 226, 94, 144, 250, 89, 184, 16, 9, 236, 7, 114,
            164, 72, 120, 215, 49, 104, 206, 38, 217, 211, 51, 143, 236, 79, 195, 230, 94, 187, 20, 67, 169, 90,
        ],
        [
            31, 111, 203, 34, 154, 235, 99, 158, 249, 93, 255, 232, 66, 160, 18, 65, 172, 80, 120, 208, 69, 120,
            219, 63, 33, 237, 60, 149, 252, 40, 130, 240, 76, 146, 167, 89, 176, 30, 80, 163, 5, 125, 159, 7,
            99, 208, 123, 119, 217, 52, 150, 234, 32, 204, 231, 82, 132, 168, 78, 166, 13, 4, 191, 29, 57, 180,
            15, 107, 149, 58, 106, 210, 52, 156, 191, 48, 136, 230, 72, 139, 230, 94, 251, 94, 86, 165, 20, 116,
            164, 12, 47, 212, 36, 36, 238, 33, 154, 193, 43, 135, 247, 73, 145, 166, 17, 175, 23, 67, 163, 84,
            114, 182, 73, 115, 216, 51, 96, 223, 115, 149, 212, 60, 193,
        ],
        [
            14, 97, 203, 34, 144, 232, 99, 131, 255, 24, 179, 233, 78, 191, 31, 77, 190, 30,
        ],
        [
            13, 104, 194, 110, 130, 253, 47, 134, 244, 76, 255, 229, 66, 185, 30, 81, 233, 18, 118, 221, 14, 44,
            196, 50, 100, 198, 111, 130, 245, 33, 203, 243, 73, 144, 167, 71, 166, 92, 86, 186, 21, 121, 203, 3,
            105, 148, 47, 109, 137, 49, 215, 232, 32, 158, 224, 83, 142, 230, 15, 165, 20, 67, 165, 23, 125, 224,
            5, 119, 149, 25, 112, 201, 48, 148, 246, 36, 152, 230, 21,
        ],
    ]
    private static let n: [UInt8] = [
        47, 101, 213, 61, 154, 249, 48,
    ]
    private static let x: [UInt8] = [
        51, 115, 200, 32,
    ]
    private static let o: [UInt8] = [
        15, 101, 213, 61, 154, 249, 48,
    ]
}
