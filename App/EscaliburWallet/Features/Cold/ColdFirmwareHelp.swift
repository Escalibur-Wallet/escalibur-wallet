import EscaliburCore
import SwiftUI

/// As versoes do firmware da Escalibur Cold publicadas, com a impressao digital de cada uma: compiladas no app, como a
/// lista de enderecos e de hosts, para nao depender de rede para dizer qual e a impressao certa (decisao 11 do
/// APP-DESIGN: de onde o app tira a impressao publicada).
enum ColdFirmwareCatalog {
    struct Release: Equatable {
        let version: String
        /// A impressao digital da imagem publicada, em hex: o que o modo de instalacao do aparelho mostra ao tocar no i,
        /// antes de instalar.
        let fingerprint: String
        /// O codigo do firmware ja instalado, em hex: o que o aparelho mostra em Aparelho, Sobre, Codigo do firmware.
        var firmwareCode: String? = nil
    }

    /// Da mais antiga para a mais nova: a ultima e a que o app mostra. A 2.13.1.1 (28/11/2026), a 2.13.1.2
    /// (29/11/2026, `ba5edbddf`), a 2.13.1.3 (30/11/2026, `f169dfc14`, com a tela Receber do celular) e a 2.13.1.5
    /// (09/12/2026, `70a9b112e`, as correcoes do pentest final; a 2.13.1.4 nunca foi publicada).
    static let published: [Release] = [
        Release(version: "2.13.1.1",
                fingerprint: "0d3f0d7065259cf01fe05a7fb0ba93c7f36d37c124367dfb87903b616ee0fe75",
                firmwareCode: "53a795b11c9cc61d268a73e47460b74909bdc557789a83a01b9c708add2e3316"),
        Release(version: "2.13.1.2",
                fingerprint: "6cfd3d9fa9bba32010b98fde2615e8f523051308cf263b731b699c1299b1ed97",
                firmwareCode: "3f46ae2acd8b6f7784b48aa6050eb019e768bcbb044b787f002e3a6bd8e8562f"),
        Release(version: "2.13.1.3",
                fingerprint: "b9c3893bcb7e180d4c1d427b7f1ac2090a887870bb4afb67b475a58f449cb1d8",
                firmwareCode: "a99b56fda21a589082dac08997b17727d2ce2ef9dcdceed6065956bb63ab7479"),
        Release(version: "2.13.1.5",
                fingerprint: "1bf7b33abba6eed46fbd317afe94bb151ccd2cc26ece98a7639acc1e27419fac",
                firmwareCode: "dd3e2de28c3f9d734800e3c2140b8c264dd3da2dc08e6448befdcac3d8b3d269"),
    ]

    static var latest: Release? { published.last }

    /// O aparelho informa uma versao mais nova que a ultima deste catalogo (o app ficou para tras): a impressao digital que
    /// o app tem e de uma versao anterior a do aparelho, e nao serve de referencia para ela (pentest final, 07/12/2026).
    /// "Versao antiga" e o que nao e numero de versao nunca contam como mais novos.
    static func deviceIsAhead(reported: String?, latest: Release? = ColdFirmwareCatalog.latest) -> Bool {
        guard let reported, let latest else { return false }
        return ReleaseManifest.isNewer(reported, than: latest.version)
    }
}

extension WalletMeta {
    /// A versao do firmware como o app mostra: a da Escalibur que o aparelho informou (`escalibur_version`). O aparelho
    /// que respondeu sem o campo (firmware de antes de 25/11/2026), e os metadados gravados antes dele, que guardavam o
    /// numero da base (2.13.1), mostram "Versao antiga", sem numero: o app nao sabe qual e, e nao chuta. `nil`: nunca
    /// informada.
    var coldFirmwareShown: String? {
        if coldFirmwareBase != nil { return coldFirmware ?? ColdFirmwareText.older }
        return coldFirmware == nil ? nil : ColdFirmwareText.older
    }
}

enum ColdFirmwareText {
    static var older: String { String(localized: "Versão antiga") }
}

/// "Firmware do aparelho" (galeria G): a versao que o aparelho informou, a mais nova publicada e a impressao digital dela.
/// O app so mostra; a conferencia que vale e a da tela de instalacao, no proprio aparelho.
struct ColdFirmwareView: View {
    let reported: String?
    var latest: ColdFirmwareCatalog.Release? = ColdFirmwareCatalog.latest

    /// O aparelho esta numa versao que este app ainda nao conhece: nenhuma impressao e mostrada.
    private var ahead: Bool { ColdFirmwareCatalog.deviceIsAhead(reported: reported, latest: latest) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(spacing: Space.xs) {
                    fact(String(localized: "Versão informada pelo aparelho"), reported ?? String(localized: "Ainda não informada"))
                    fact(ahead ? String(localized: "Versão mais nova que este app conhece") : String(localized: "Versão mais nova publicada"),
                         latest?.version ?? String(localized: "Nenhuma ainda"))
                }
                .padding(.top, Space.md)

                if ahead {
                    // A impressao que o app tem e de uma versao anterior a do aparelho: nao aparece como referencia.
                    HStack(alignment: .top, spacing: Space.sm) {
                        Image(systemName: "info.circle").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.inkSoft).padding(.top, 2)
                        Text("Seu aparelho informa uma versão mais nova que a que este app conhece. Atualize o app para ver a impressão digital dela.")
                            .typeStyle(.note).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(Space.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ColdCard())
                    .padding(.top, Space.lg)
                    .accessibilityIdentifier("fria-firmware-mais-novo")
                } else if let latest {
                    Text("Impressão digital publicada da \(latest.version)").typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.lg)
                    Text(verbatim: Self.groups(latest.fingerprint))
                        .font(.system(size: 13, weight: .medium, design: .monospaced)).foregroundStyle(Palette.ink)
                        .lineSpacing(4).minimumScaleFactor(0.7).lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Space.md)
                        .background(ColdCard())
                        .padding(.top, Space.xs)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("fria-firmware-impressao")
                    Text("Aparece no modo de instalação, quando você toca no i, antes de instalar.")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.xs).fixedSize(horizontal: false, vertical: true)
                    if let code = latest.firmwareCode {
                        Text("Código do firmware da \(latest.version)").typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.lg)
                        Text(verbatim: Self.groups(code))
                            .font(.system(size: 13, weight: .medium, design: .monospaced)).foregroundStyle(Palette.ink)
                            .lineSpacing(4).minimumScaleFactor(0.7).lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Space.md)
                            .background(ColdCard())
                            .padding(.top, Space.xs)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("fria-firmware-codigo")
                        Text("Depois de instalar, aparece no aparelho em Aparelho, Sobre, Código do firmware.")
                            .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.xs).fixedSize(horizontal: false, vertical: true)
                    }
                }

                if !ahead {
                HStack(alignment: .top, spacing: Space.sm) {
                    Image(systemName: "info.circle").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.inkSoft).padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("A conferência que vale é a da instalação").typeStyle(.row).foregroundStyle(Palette.ink)
                        Text("Esta tela mostra o que o aparelho diz. Ao atualizar, toque no i no modo de instalação antes de instalar e compare a impressão digital com esta, caractere por caractere. Depois, compare o código do firmware em Aparelho, Sobre.")
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(Space.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ColdCard())
                .padding(.top, Space.lg)
                }

                Text("A atualização é feita no aparelho, em Aparelho, Atualizar firmware, com o cabo ligado a um computador.")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.md).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Space.gutter)
            .padding(.bottom, Space.xl)
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle(String(localized: "Firmware do aparelho"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).typeStyle(.note).foregroundStyle(Palette.inkSoft)
            Spacer()
            Text(verbatim: value).typeStyle(.note).foregroundStyle(Palette.ink)
        }
    }

    /// A impressao em grupos de 8, quatro por linha, como a tela de instalacao.
    static func groups(_ hex: String) -> String {
        let chars = Array(hex.lowercased())
        let groups = stride(from: 0, to: chars.count, by: 8).map { String(chars[$0..<min($0 + 8, chars.count)]) }
        return stride(from: 0, to: groups.count, by: 4).map { groups[$0..<min($0 + 4, groups.count)].joined(separator: "  ") }.joined(separator: "\n")
    }
}

/// "Ajuda" da fria (galeria G): as duvidas de quem usa o aparelho com o app.
struct ColdHelpView: View {
    struct Topic: Identifiable {
        let id: String
        let icon: String
        let title: String
        let summary: String
        let paragraphs: [String]
    }

    static var topics: [Topic] {
        [
            Topic(id: "encostar", icon: "wave.3.right", title: String(localized: "Onde encostar o iPhone"),
                  summary: String(localized: "A parte de cima dele sobre a tela do aparelho."),
                  paragraphs: [String(localized: "O leitor de NFC do iPhone fica no alto, perto da câmera. Encoste essa parte no meio da tela da Escalibur Cold e segure parado até vibrar."),
                               String(localized: "Capas grossas ou com metal atrapalham. Se não ler, tire a capa e tente de novo.")]),
            Topic(id: "responde", icon: "candybarphone", title: String(localized: "O aparelho não responde"),
                  summary: String(localized: "Destravado e com a tela de encostar aberta."),
                  paragraphs: [String(localized: "A Escalibur Cold só escuta com o PIN digitado e com uma tela de encostar aberta: Conectar um celular, Assinar com o celular ou Encoste de novo."),
                               String(localized: "Fora dessas telas o rádio fica desligado, de propósito. Abra a tela no aparelho e encoste de novo.")]),
            Topic(id: "passphrase", icon: "lock", title: String(localized: "Carteira com passphrase"),
                  summary: String(localized: "Digitada só no aparelho, para assinar."),
                  paragraphs: [String(localized: "A passphrase é digitada só na Escalibur Cold, nunca neste iPhone. O aparelho pede depois de você conferir o envio, antes de deslizar para assinar."),
                               String(localized: "Ela não fica gravada em lugar nenhum. Sem ela, a carteira com passphrase não abre.")]),
            Topic(id: "perder", icon: "info.circle", title: String(localized: "Se perder a Escalibur Cold"),
                  summary: String(localized: "Recupere com as palavras num aparelho novo."),
                  paragraphs: [String(localized: "As chaves nunca estiveram neste iPhone. Com as palavras anotadas, você recupera a carteira num aparelho novo, e o saldo continua o mesmo."),
                               String(localized: "Sem o PIN, quem achar o aparelho não abre a carteira. Depois de recuperar, esqueça o aparelho antigo neste app.")]),
            Topic(id: "firmware", icon: "cpu", title: String(localized: "Atualizar o firmware"),
                  summary: String(localized: "No aparelho, com cabo e computador."),
                  paragraphs: [String(localized: "A atualização é feita no aparelho, em Aparelho, Atualizar firmware, com o cabo ligado a um computador. O app não atualiza o aparelho."),
                               String(localized: "Na instalação, confira a impressão digital na tela do aparelho com a publicada, caractere por caractere.")]),
        ]
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Self.topics) { topic in
                    NavigationLink { detail(topic) } label: { line(topic) }
                        .buttonStyle(RowStyle())
                        .accessibilityIdentifier("fria-ajuda-\(topic.id)")
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.sm)
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle(String(localized: "Ajuda"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func line(_ topic: Topic) -> some View {
        HStack(spacing: Space.sm) {
            Image(systemName: topic.icon).font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.ink)
                .frame(width: 40, height: 40).background(Circle().fill(Palette.rail))
            VStack(alignment: .leading, spacing: 2) {
                Text(topic.title).typeStyle(.row).foregroundStyle(Palette.ink)
                Text(topic.summary).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(2)
            }
            Spacer()
            Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
        }
        .frame(minHeight: Height.row)
    }

    private func detail(_ topic: Topic) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.md) {
                ForEach(topic.paragraphs, id: \.self) { paragraph in
                    Text(paragraph).typeStyle(.body).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle(topic.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
