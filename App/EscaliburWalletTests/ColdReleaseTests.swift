import EscaliburChains
import EscaliburCold
import EscaliburCore
import EscaliburNetwork
import Foundation
import Testing
import UserNotifications
@testable import EscaliburWallet

/// As regras da Escalibur Cold no app da 1.0.1 (22): a lista "Para assinar", o arquivo dela cifrado e a fria com passphrase.
@MainActor
struct ColdReleaseTests {
    private let usdc = TokenRegistry.tokens.first { $0.chainID == "ethereum" && $0.symbol == "USDC" }!
    /// Um token da Ethereum fora da lista do app: a compra dele le o contrato na revisao.
    private let foraDaLista = Asset(chainID: "ethereum", kind: .token(contract: "0x" + String(repeating: "7", count: 40)), symbol: "NOVO",
                                    name: "Novo", decimals: 18, coingeckoID: nil, isStablecoin: false)

    private func item(buy: Asset) -> ColdToSignStore.Item {
        let entry = ColdSigningQueue.Entry(walletID: UUID(), chainID: "ethereum", sellAssetID: usdc.id, buyAssetID: buy.id,
                                           amountIn: BigUInt(1_000_000), minimumOut: BigUInt(1), validFor: nil, renewOnExpiry: false)
        return ColdToSignStore.Item(entry: entry, sell: usdc, buy: buy)
    }

    /// M1: a compra de um token fora da lista nunca entra na lista (ela assina sem a leitura do contrato de cada ordem).
    @Test func listaRecusaCompraForaDaLista() {
        #expect(ColdToSignRules.refusal(buy: foraDaLista) == String(localized: "Esta ordem vai sozinha. Toque em Assinar agora."))
        #expect(ColdToSignRules.renewalRefusal(buy: foraDaLista) != nil)
        #expect(ColdToSignRules.refusal(buy: usdc) == nil)
        #expect(ColdToSignRules.refusal(buy: .native(.ethereum)) == nil)
    }

    /// A lista "Para assinar" so existe com o app destravado, so na memoria (decisao do dono, 29/11/2026): travar a zera, e o
    /// proximo destravar abre vazia, sem arquivo nenhum.
    @Test func listaSoNaMemoria() throws {
        let loja = ColdToSignStore()
        #expect(loja.items.isEmpty)
        #expect(throws: WalletError.self) { try loja.add(item(buy: .native(.ethereum))) }
        loja.unlock()
        let enviada = item(buy: .native(.ethereum)), fica = item(buy: .native(.ethereum))
        try loja.add(enviada)
        try loja.add(fica)
        loja.remove([enviada.id])
        #expect(loja.items.map(\.id) == [fica.id])
        loja.lock()
        #expect(loja.items.isEmpty)
        #expect(throws: WalletError.self) { try loja.add(item(buy: .native(.ethereum))) }
        loja.unlock()
        #expect(loja.items.isEmpty)
        for antigo in ColdServices.legacyFiles { #expect(!FileManager.default.fileExists(atPath: antigo.path)) }
    }

    /// B2: a fria com a passphrase ligada no aparelho conta como carteira com passphrase, embora `hasPassphrase` seja falso.
    @Test func friaComPassphrase() {
        var wallet = WalletMeta(id: UUID(), name: "Cold", kind: .cold(device: String(repeating: "ab", count: 32)), origin: .cold,
                                createdAt: Date(timeIntervalSince1970: 1_790_000_000), accounts: [], fingerprint: nil,
                                hasPassphrase: false, backupConfirmedAt: nil)
        #expect(!wallet.passphraseWallet)
        wallet.coldPassphrase = true
        #expect(!wallet.hasPassphrase && wallet.passphraseWallet)
    }

    /// A foto vai para Menu, Tela inicial, Receber do celular so com o aparelho na 2.13.1.3 ou depois (`build_version` 3 ou
    /// mais na base 2.13.1); antes, ou sem o numero nos metadados (gravados antes do campo), para Conectar um celular.
    @Test func telaDaFotoPelaVersaoDoFirmware() throws {
        func carteira(base: String?, build: UInt32?) -> WalletMeta {
            var wallet = WalletMeta(id: UUID(), name: "Cold", kind: .cold(device: String(repeating: "ab", count: 32)), origin: .cold,
                                    createdAt: Date(timeIntervalSince1970: 1_790_000_000), accounts: [], fingerprint: nil,
                                    hasPassphrase: false, backupConfirmedAt: nil)
            wallet.coldFirmware = "0.1.0"
            wallet.coldFirmwareBase = base
            wallet.coldFirmwareBuild = build
            return wallet
        }
        func tela(base: String?, build: UInt32?) -> ColdPictureScreen {
            let model = ColdPictureModel(wallet: carteira(base: base, build: build), start: .crop)
            defer { model.close() }
            return model.deviceScreen
        }
        #expect(tela(base: "2.13.1", build: 3) == .receiveFromPhone)
        #expect(tela(base: "2.13.1", build: 4) == .receiveFromPhone)
        #expect(tela(base: "2.13.1", build: 2) == .connectPhone)
        #expect(tela(base: "2.13.1", build: nil) == .connectPhone)
        #expect(tela(base: nil, build: nil) == .connectPhone)
        #expect(ColdPictureModel(wallet: nil, start: .crop).deviceScreen == .connectPhone)

        // Cada tela com o seu caminho no aparelho.
        #expect(ColdPictureTexts.tapBody(.receiveFromPhone) == String(localized: "Na Escalibur Cold, abra Menu, Tela inicial, Receber do celular. Encoste. É a tela em que o aparelho recebe a foto: este iPhone já está conectado e nada é pareado de novo."))
        #expect(ColdPictureTexts.tapBody(.connectPhone) == String(localized: "Na Escalibur Cold, abra Menu, Aparelho, Celulares conectados, Conectar um celular. Encoste. É só a tela em que o aparelho recebe a foto: este iPhone já está conectado e nada é pareado de novo."))
        for screen in [ColdPictureScreen.receiveFromPhone, .connectPhone] {
            #expect(Set([ColdPictureTexts.tapBody(screen), ColdPictureTexts.noResponse(screen), ColdPictureTexts.busy(screen),
                         ColdPictureTexts.locked(screen)]).count == 4)
        }
        #expect(ColdPictureTexts.noResponse(.receiveFromPhone) != ColdPictureTexts.noResponse(.connectPhone))

        // Metadados gravados antes do campo: sem o numero, e a foto continua indo para Conectar um celular.
        let comCampo = try JSONEncoder().encode(carteira(base: "2.13.1", build: 3))
        var json = try #require(try JSONSerialization.jsonObject(with: comCampo) as? [String: Any])
        #expect(json["coldFirmwareBuild"] as? Int == 3)
        json.removeValue(forKey: "coldFirmwareBuild")
        let antiga = try JSONDecoder().decode(WalletMeta.self, from: try JSONSerialization.data(withJSONObject: json))
        #expect(antiga.coldFirmwareBuild == nil && antiga.coldFirmwareBase == "2.13.1")
    }
}

/// B3: o firmware final da Escalibur Cold no catalogo compilado no app. No ator principal: `ColdFirmwareView.groups` e de
/// uma View, isolada nele, e as closures dela conferem o ator na hora (chamada de fora, o processo do teste para com
/// EXC_BREAKPOINT em `swift_task_checkIsolated`).
@MainActor
struct ColdFirmwareCatalogTests {
    /// Le o catalogo, sem repetir a lista a mao: uma entrada nova nao pede mexer aqui.
    @Test func firmwareFinalPublicado() throws {
        let published = ColdFirmwareCatalog.published
        let latest = try #require(ColdFirmwareCatalog.latest)
        #expect(latest == published.last)
        // Cada entrada com a impressao e o codigo em 64 hexadecimais minusculos, sem repetir entre versoes.
        for release in published {
            #expect(ReleaseManifest.isVersion(release.version))
            for hex in [release.fingerprint, release.firmwareCode ?? ""] {
                #expect(hex.count == 64 && hex.allSatisfy { "0123456789abcdef".contains($0) })
            }
        }
        #expect(Set(published.map(\.fingerprint)).count == published.count)
        #expect(Set(published.compactMap(\.firmwareCode)).count == published.count)
        // Da mais antiga para a mais nova: a ultima e a que o app mostra.
        for (older, newer) in zip(published, published.dropFirst()) {
            #expect(ReleaseManifest.isNewer(newer.version, than: older.version))
        }
        // Em grupos de 8, quatro por linha, como o aparelho mostra.
        let lines = ColdFirmwareView.groups(latest.fingerprint).components(separatedBy: "\n")
        #expect(lines.count == 2)
        for line in lines {
            let groups = line.components(separatedBy: "  ")
            #expect(groups.count == 4 && groups.allSatisfy { $0.count == 8 })
        }
        #expect(lines.joined().replacingOccurrences(of: " ", with: "") == latest.fingerprint)
    }

    /// O aparelho numa versao que o catalogo nao tem: a impressao antiga nao serve de referencia.
    @Test func aparelhoMaisNovoQueOCatalogo() throws {
        let latest = try #require(ColdFirmwareCatalog.latest)
        #expect(!ColdFirmwareCatalog.deviceIsAhead(reported: latest.version))
        #expect(!ColdFirmwareCatalog.deviceIsAhead(reported: nil))
        #expect(!ColdFirmwareCatalog.deviceIsAhead(reported: ColdFirmwareText.older))
        if let first = ColdFirmwareCatalog.published.first, first != latest {
            #expect(!ColdFirmwareCatalog.deviceIsAhead(reported: first.version))
        }
        #expect(ColdFirmwareCatalog.deviceIsAhead(reported: latest.version + ".1"))
        #expect(ColdFirmwareCatalog.deviceIsAhead(reported: "999.0.0"))
        #expect(!ColdFirmwareCatalog.deviceIsAhead(reported: "999.0.0", latest: nil))
    }
}

/// O modo calculadora ligado: o aviso de 24 horas da ordem limite nao entra na agenda.
struct CalculatorOrderWarningTests {
    @Test func avisoDeVinteEQuatroHorasNaoSaiComOModoLigado() async {
        let id = "0x" + String(repeating: "ab", count: 56)
        let now = Date()
        await LimitOrderWatch.scheduleWarning(id: id, expiresAt: now.addingTimeInterval(3 * 86_400), now: now, allowed: { false })
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests().map(\.identifier)
        #expect(!pending.contains(LimitOrderWatch.warningID(id)))
        #expect(!pending.contains { $0.hasPrefix("ordem-limite.") && $0.hasSuffix(LimitRenewalCenter.digest(id)) })
    }
}
