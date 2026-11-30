import EscaliburChains
import EscaliburCold
import CryptoKit
import EscaliburCore
import EscaliburKeys
import EscaliburNetwork
import Foundation
import Observation
import SwiftUI
import UIKit

/// A Escalibur Cold no app, no Debug e no Release (desde a 1.0.1 (22) do TestFlight). So os ganchos de demonstracao do
/// simulador (`ColdDemo`) ficam em `#if DEBUG`. O app so le: chaves publicas, enderecos e saldos. A chave privada,
/// as palavras e a passphrase nunca passam por aqui.
enum ColdServices {
    /// Quem o app diz ser na tela do aparelho ("Nome informado pelo celular"). O iOS so da o nome generico do modelo.
    @MainActor static var host: ColdHostIdentity {
        ColdHostIdentity(hostName: UIDevice.current.model, appName: "Escalibur Wallet")
    }

    /// As credenciais de reconexao, no Keychain deste iPhone (`KeyServices.coldCredentials`).
    static var credentials: any ColdCredentialStore { KeyServices.coldCredentials }

    /// O registro de toques da sessao: so na memoria (decisao do dono, 29/11/2026). Abre ao destravar e some ao travar.
    static let tapLog = ColdTapLogStore()
    /// Os arquivos que a 1.0.1 (22) gravava na pasta dos metadados (o registro de toques e a lista "Para assinar", cifrados):
    /// saem no primeiro destravar depois de atualizar, e a cada destravar se algum voltar.
    static let legacyFiles = [
        MetadataStore.directory.appendingPathComponent("registro-toques.json"),
        MetadataStore.directory.appendingPathComponent("para-assinar.json"),
    ]

    /// A cada travar e destravar, na ordem.
    @MainActor private static var keyEpoch: UInt64 = 0

    /// A chave do indice dos metadados mudou (`AppSession.indexKey`): destravado, a sessao da fria pode abrir (o registro de
    /// toques e a lista "Para assinar" abrem vazios, so na memoria) e os arquivos antigos saem; travado, tudo o que era da
    /// sessao sai da memoria.
    @MainActor static func keyChanged(_ key: SymmetricKey?) {
        keyEpoch &+= 1
        let epoch = keyEpoch
        guard key != nil else {
            ColdToSignStore.shared.lock()
            Task { await tapLog.close(epoch: epoch) }
            return
        }
        eraseLegacyFiles()
        ColdToSignStore.shared.unlock()
        Task { await tapLog.open(epoch: epoch) }
    }

    /// Os arquivos da versao anterior, apagados na hora (sem esperar nenhum ator).
    static func eraseLegacyFiles() {
        for file in legacyFiles { ColdSealedFile.erase(file) }
    }

    /// O Apagar tudo: os arquivos antigos saem na hora, e a memoria da sessao zera.
    @MainActor static func eraseFiles() {
        eraseLegacyFiles()
        ColdToSignStore.shared.erase()
        Task { await tapLog.removeEverything() }
        ColdPairings.shared.forgetAll()
    }

    /// Esquecer o aparelho: a credencial de reconexao deste iPhone e o registro de toques dele. A carteira sai da lista
    /// por `AppSession.remove`. Nada muda na Escalibur Cold.
    static func forget(_ wallet: WalletMeta) async {
        if let device = wallet.coldDeviceKey { try? await credentials.remove(deviceStaticPublicKey: device) }
        try? await tapLog.removeAll(walletID: wallet.id)
        await MainActor.run { ColdToSignStore.shared.removeAll(walletID: wallet.id) }
        await ColdPairings.shared.refresh()
    }
}

/// Se este iPhone tem a credencial de alguma Escalibur Cold (o pareamento, a unica coisa da fria que fica guardada): a
/// linha "Abrir a Escalibur Cold" de Adicionar carteira e o link universal decidem por aqui. Lido do chaveiro ao destravar
/// e depois de parear ou esquecer; nil enquanto o chaveiro nao respondeu.
@MainActor
@Observable
final class ColdPairings {
    static let shared = ColdPairings()

    private(set) var known: Bool?
    private(set) var count = 0
    @ObservationIgnored private var generation = 0

    var hasPairing: Bool { known == true }

    func refresh() async {
        generation += 1
        let made = generation
        let records = try? await ColdServices.credentials.pairingRecords()
        guard made == generation else { return }
        known = records.map { !$0.isEmpty }
        count = records?.count ?? 0
    }

    /// O Apagar tudo levou o chaveiro: nenhum pareamento.
    func forgetAll() {
        generation += 1
        known = false
        count = 0
    }
}

/// Travar o app (ou apagar tudo) encerra toda conversa com a Escalibur Cold em andamento: o leitor de NFC e a camera param,
/// e nada assinado no meio segue para a rede com o app travado. Os modelos se registram ao nascer; `AppSession.lock` e
/// `eraseEverything` chamam `cancelAll`. As telas da fria tambem fecham sozinhas (`coldClosesOnLock`), para a tela de bloqueio
/// ou a calculadora nunca ficar por baixo de uma delas.
@MainActor
enum ColdLockout {
    private final class Entry {
        weak var model: AnyObject?
        let cancel: (AnyObject) -> Void
        init(model: AnyObject, cancel: @escaping (AnyObject) -> Void) {
            self.model = model
            self.cancel = cancel
        }
    }

    private static var entries: [Entry] = []

    /// O modelo fica fraco aqui: so o que ainda existe e cancelado, e os que ja sairam da memoria saem da lista.
    static func register<Model: AnyObject>(_ model: Model, cancel: @escaping (Model) -> Void) {
        entries.removeAll { $0.model == nil }
        entries.append(Entry(model: model) { object in
            if let model = object as? Model { cancel(model) }
        })
    }

    static func cancelAll() {
        let live = entries.compactMap { entry in entry.model.map { (entry, $0) } }
        entries = []
        for (entry, model) in live { entry.cancel(model) }
    }
}

/// A tela da fria fecha quando o app trava ou apaga tudo (`ColdLockout`).
struct ColdClosesOnLock: ViewModifier {
    @Environment(AppSession.self) private var session
    let close: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: session.phase) { _, phase in
            if phase != .unlocked { close() }
        }
    }
}

extension View {
    func coldClosesOnLock(_ close: @escaping () -> Void) -> some View { modifier(ColdClosesOnLock(close: close)) }
}

/// O que barra uma ordem na lista "Para assinar". A lista assina sem a revisao de cada ordem: a ordem que compra um token
/// fora da lista do app (a leitura do contrato, `ContractReading`) vai sozinha, pela revisao dela, e nunca pela lista.
enum ColdToSignRules {
    /// Entrar na lista pela tela de troca, e "Assinar tudo na Cold".
    static func refusal(buy: Asset) -> String? {
        ContractReading.readsOnTrade(buy) ? String(localized: "Esta ordem vai sozinha. Toque em Assinar agora.") : nil
    }

    /// Entrar na lista pela pergunta de refazer a ordem vencida, que tem o "Refazer a ordem" no lugar do "Assinar agora".
    static func renewalRefusal(buy: Asset) -> String? {
        ContractReading.readsOnTrade(buy) ? String(localized: "Esta ordem vai sozinha. Toque em Refazer a ordem.") : nil
    }
}

/// A lista "Para assinar" das carteiras frias: ordens limite montadas e ainda nao assinadas, para "Assinar tudo na Cold".
/// So a intencao de cada uma (`ColdSigningQueue.Entry`, com os dois ativos para montar o pedido de novo); o plano, o
/// nonce e a autorizacao sao montados na hora de assinar. So na memoria da sessao da fria (decisao do dono, 29/11/2026):
/// abre vazia ao destravar e some ao travar, sem arquivo nenhum. A ordem ja enviada vive na CoW, e volta pela leitura das
/// ordens abertas quando a sessao abre de novo.
@MainActor
@Observable
final class ColdToSignStore {
    static let shared = ColdToSignStore()

    struct Item: Codable, Equatable, Identifiable {
        let entry: ColdSigningQueue.Entry
        let sell: Asset
        let buy: Asset
        var id: UUID { entry.id }
    }

    private(set) var items: [Item] = []
    /// Destravado: a lista existe.
    @ObservationIgnored private(set) var isOpen = false

    /// Destravou: a lista abre vazia.
    func unlock() {
        isOpen = true
    }

    /// Travou: nada da lista fica na memoria.
    func lock() {
        isOpen = false
        items = []
    }

    /// O Apagar tudo: a memoria zera.
    func erase() {
        items = []
    }

    func items(walletID: UUID) -> [Item] { items.filter { $0.entry.walletID == walletID } }

    /// Entra com as regras da lista (uma carteira e uma rede por vez, teto do lote): a de outra rede espera a lista esvaziar.
    func add(_ item: Item) throws {
        // Travado nao ha lista.
        guard isOpen else { throw WalletError.locked }
        var queue = ColdSigningQueue(entries: items(walletID: item.entry.walletID).map(\.entry))
        try queue.add(item.entry)
        items.append(item)
    }

    func remove(_ ids: Set<UUID>) {
        items.removeAll { ids.contains($0.id) }
    }

    func removeAll(walletID: UUID) {
        items.removeAll { $0.entry.walletID == walletID }
    }
}

extension AppSession {
    /// A carteira fria entra na sessao com as contas lidas do aparelho: so na memoria, nunca nos metadados gravados
    /// (decisao do dono, 29/11/2026). A mesma Escalibur Cold de novo (mesma chave estatica) so atualiza as contas da que
    /// ja esta aberta. Abrir a sessao de um aparelho ja pareado nao e uma carteira nova: o Super Security em "Bloquear as
    /// carteiras" barra o pareamento (`ColdConnectModel.startPairing`), que e o que fica guardado.
    @discardableResult
    func addColdWallet(device: [UInt8], accounts: ColdAccounts, name: String) throws -> WalletMeta {
        guard sessionOpen else { throw WalletError.locked }
        let hex = Hex.encode(device)
        if let index = metadata.wallets.firstIndex(where: { $0.kind == .cold(device: hex) }) {
            // A TON que a conferencia da versao passou para a W5 (`TONDiscovery`): o aparelho le sempre a V4R2 da mesma chave, e
            // trocar de volta a cada toque mostraria saldo zero onde o dinheiro esta. Com a mesma chave, a guardada fica.
            let previous = metadata.wallets[index].accounts
            metadata.wallets[index].accounts = accounts.accounts.map { account in
                guard account.chainID == Chain.ton.id,
                      let kept = previous.first(where: { $0.chainID == Chain.ton.id && $0.publicKey == account.publicKey && $0.address != account.address })
                else { return account }
                return kept
            }
            // As contas lidas agora sao as da carteira ligada no aparelho agora: com ou sem a passphrase.
            metadata.wallets[index].coldPassphrase = accounts.passphrase
            metadata.wallets[index].coldBatchVersion = accounts.batchVersion
            metadata.wallets[index].coldLedgerBatches = accounts.ledgerBatches
            if accounts.firmwareBase != nil || accounts.firmware != nil {
                metadata.wallets[index].coldFirmware = accounts.firmware
                metadata.wallets[index].coldFirmwareBase = accounts.firmwareBase
                metadata.wallets[index].coldFirmwareBuild = accounts.firmwareBuild
            }
            metadata.selectedWalletID = metadata.wallets[index].id
            startAccountChecks(metadata.wallets[index].id)
            return metadata.wallets[index]
        }
        var wallet = WalletMeta(
            id: UUID(), name: Envelope.sanitize(name, limit: 40), kind: .cold(device: hex), origin: .cold, createdAt: .now,
            accounts: accounts.accounts, fingerprint: accounts.rootFingerprint.map { Hex.encode($0) }, hasPassphrase: false, backupConfirmedAt: nil
        )
        wallet.coldConnectedAt = .now
        wallet.coldPassphrase = accounts.passphrase
        wallet.coldBatchVersion = accounts.batchVersion
        wallet.coldLedgerBatches = accounts.ledgerBatches
        wallet.coldFirmware = accounts.firmware
        wallet.coldFirmwareBase = accounts.firmwareBase
        wallet.coldFirmwareBuild = accounts.firmwareBuild
        // O id entra na lista das frias antes da carteira: nenhuma gravacao a leva para o disco.
        noteColdSession(wallet.id)
        metadata.wallets.append(wallet)
        metadata.selectedWalletID = wallet.id
        startAccountChecks(wallet.id)
        return wallet
    }

    /// As conferencias da conta, como numa carteira importada: outra chave, conta ou contrato no controle em cada rede (e a
    /// Tron), e a versao da TON. O aparelho guarda a chave, mas a conta na rede pode ter sido entregue a outro.
    private func startAccountChecks(_ id: UUID) {
        _ = checkTronControl(id)
        checkForeignControl(id)
        _ = checkTONVersion(id)
    }

    /// A carteira fria deste aparelho, se a sessao dela estiver aberta.
    func coldWallet(device: [UInt8]) -> WalletMeta? {
        let hex = Hex.encode(device)
        return metadata.wallets.first { $0.kind == .cold(device: hex) }
    }
}
extension WalletMeta {
    /// A carteira do aparelho que assina os pedidos desta carteira fria: a com passphrase (01) quando as contas foram
    /// lidas com a passphrase ligada no aparelho; senao, a so das palavras (00).
    var coldOrderWallet: ColdOrder.Wallet { coldPassphrase == true ? .passphrase : .standard }
}
