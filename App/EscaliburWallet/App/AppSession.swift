import CryptoKit
import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import Observation
import SwiftUI
import UserNotifications

/// Como o dono prova presenca para uma operacao que precisa da chave raiz.
enum Credential: Sendable {
    case pin(SecureBytes)
    case biometry(reason: String)
    /// O PIN e, com o Face ID ligado, o rosto tambem (A1): ver as palavras, lacrar o
    /// envelope, remover carteira, desligar o Face ID.
    case pinAndBiometry(SecureBytes, reason: String)
    /// Modo reforcado: o PIN e o rosto pela criptografia, em tudo (docs/seguranca.md §2.6).
    case hardened(SecureBytes, reason: String)
    /// Modo reforcado com o rosto ja confirmado antes do PIN (pedido do dono, 01/11/2026).
    case hardenedFace(SecureBytes, face: RootKeyVault.HardenedFacePass)

    /// O PIN e o rosto (ou o Super Security, que pede os dois em tudo): a presenca que ver as palavras, lacrar e remover pedem.
    var isFullPresence: Bool {
        switch self {
        case .pinAndBiometry, .hardened, .hardenedFace: return true
        case .pin, .biometry: return false
        }
    }

    /// Zera o PIN quando a operacao para antes de abrir a RK, que o zeraria la dentro (revisao da decima terceira passada).
    func wipe() {
        switch self {
        case .pin(let pin), .pinAndBiometry(let pin, _), .hardened(let pin, _), .hardenedFace(let pin, _): pin.wipe()
        case .biometry: break
        }
    }
}

/// O estado de alto nivel do app.
@MainActor
@Observable
final class AppSession {
    enum Phase: Equatable {
        /// Primeira abertura: boas-vindas e escolha do PIN.
        case onboarding
        case locked
        case unlocked
    }

    private(set) var phase: Phase
    var metadata = Metadata()
    /// A chave dos metadados. Existe so enquanto o app esta destrancado. A sessao da fria (o registro de toques e a lista
    /// "Para assinar", so na memoria) abre e fecha com ela.
    private var indexKey: SymmetricKey? {
        didSet { ColdServices.keyChanged(indexKey) }
    }
    /// Instante da ida para o segundo plano no relogio monotonico, que conta o tempo
    /// dormindo e nao anda com o relogio de parede: atrasar o relogio nao evita o
    /// bloqueio automatico.
    private var backgroundedAt: TimeInterval?
    /// Fecha a folha de PIN aberta por cima ao travar (a do `AuthCoordinator`, que mora na raiz).
    @ObservationIgnored var onLock: (() -> Void)?
    /// So ao travar (e nao a cada ida ao fundo, como `onLock`): o estado que reapresentaria uma tela por cima da carteira
    /// depois do PIN sai (`Router.closeOnLock`). O que estava aberto nao volta (pedido do dono, 10/12/2026).
    @ObservationIgnored var onLockCloses: (() -> Void)?
    /// O modo calculadora: travado, a raiz mostra a calculadora no lugar da tela do PIN. Relido ao
    /// abrir, ao voltar para o app e depois de ligar, desligar ou apagar (o cofre nao e observavel).
    private(set) var calculatorMode = false

    init() {
        #if DEBUG
        // Testes de interface comecam do zero, como uma instalacao nova.
        if ProcessInfo.processInfo.arguments.contains("-reset") {
            KeyServices.root.wipeAll()
            MetadataStore.deleteFile()
            PriceAlertStore.erase()
        }
        #if targetEnvironment(simulator)
        // `-rosto-novo`: o simulador nao troca o cadastro de rostos de verdade. A vigia do modo
        // reforcado some como no aparelho, quando um rosto e cadastrado (a chave que segue o
        // cadastro morre; a que nao segue continua).
        if ProcessInfo.processInfo.arguments.contains("-rosto-novo") { KeyServices.wrapper.deleteKey(.hardenedBiometry) }
        #endif
        #endif
        // Os alertas de preco abrem o app em segundo plano, as vezes com o iPhone
        // bloqueado: ai o chaveiro nao responde. `isSetUp` le "nao sei" como configurado,
        // e o app abre travado, nunca na criacao do PIN.
        phase = KeyServices.root.isSetUp ? .locked : .onboarding
        calculatorMode = CalculatorMode.isOn
        launchChecks()
        syncCalculatorHold()
        // Este init roda antes de o iOS terminar de abrir o app, e ai
        // `isProtectedDataAvailable` ainda diz "nao" com o iPhone desbloqueado (visto em
        // 16/10/2026): a limpeza da instalacao nova nunca rodava, e quem reinstalava o app
        // achava o PIN e o cofre da instalacao anterior no chaveiro. As conferencias de
        // abertura rodam de novo quando o app termina de abrir e quando os dados
        // protegidos ficam disponiveis (o app aberto em segundo plano antes do primeiro
        // desbloqueio), uma vez so.
        guard !launchChecked else { return }
        // O modo calculadora e relido tambem aqui, antes da primeira tela, mesmo com o chaveiro mudo: o espelho (o icone) o
        // iPhone responde sempre. Lido cedo demais no init, o modo podia comecar desligado, e a raiz desenhava a abertura com
        // o cadeado e a tela do PIN da Escalibur no lugar da calculadora (28/11/2026).
        launchObservers = [UIApplication.didFinishLaunchingNotification, UIApplication.protectedDataDidBecomeAvailableNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshCalculatorMode()
                    self?.launchChecks()
                }
            }
        }
    }

    /// As conferencias de abertura, que precisam do chaveiro e dos arquivos protegidos:
    /// a limpeza da instalacao nova, o relogio das tentativas e, sem cofre, os arquivos
    /// do segundo plano. So rodam com os dados protegidos disponiveis, e uma vez so.
    @ObservationIgnored private var launchChecked = false
    @ObservationIgnored private var launchObservers: [any NSObjectProtocol] = []

    private func launchChecks() {
        guard !launchChecked, UIApplication.shared.isProtectedDataAvailable else { return }
        launchChecked = true
        launchObservers.forEach(NotificationCenter.default.removeObserver)
        launchObservers = []
        // A limpeza apagou o cofre de uma instalacao anterior: o app abre na criacao do
        // PIN, nunca no PIN que sobrou no chaveiro, e nada da sessao fica de pe, qualquer
        // que seja a fase.
        if KeyServices.firstLaunchCleanup() {
            indexKey = nil
            metadata = Metadata()
            phase = .onboarding
        }
        // A contagem de tentativas que veio de outro boot; com o chaveiro mudo, fica para
        // a volta ao primeiro plano (`scenePhaseChanged`).
        KeyServices.root.rebaseAttempts()
        if phase == .locked, !KeyServices.root.isSetUp { phase = .onboarding }
        // A marca do modo calculadora so se le com o chaveiro aberto.
        refreshCalculatorMode()
        // Sem chaves (o codigo do iPhone foi tirado e o chaveiro apagou o cofre, ou uma
        // instalacao nova): o que o segundo plano guardava fora do cofre nao tem mais dono
        // (pentest de 14/10/2026, B6).
        if phase == .onboarding {
            Self.eraseBackgroundFiles()
            Preferences.receiptWatchChosen = false
            Preferences.receiptOfferSeen = false
            Preferences.priceAlertsChosen = false
        }
    }

    /// O que o segundo plano guarda fora do cofre (enderecos e ultimo saldo do aviso de
    /// recebimento, UIDs das ordens, alertas de preco), apagado na hora, com a agenda e os
    /// avisos pendentes junto. Nada disso espera um `Task`: o app pode fechar antes.
    static func eraseBackgroundFiles() {
        ReceiptWatchStore.erase()
        LimitOrderWatchStore.erase()
        PriceAlertStore.erase()
        NoticeKey.erase()
        WidgetFeed.erase()
        ImageLoader.eraseStored()
        // O registro de toques e a lista "Para assinar" da Escalibur Cold, e a lista da memoria.
        ColdServices.eraseFiles()
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
        BackgroundCheck.reschedule()
    }

    /// Os enderecos EVM da carteira, em hex minusculo sem `0x`: o dono que o UID da CoW traz.
    nonisolated static func evmOwners(_ meta: WalletMeta) -> Set<String> {
        Set(Chain.all.filter { $0.family == .evm }.compactMap { chain in
            meta.account(chain).map { $0.address.lowercased().replacingOccurrences(of: "0x", with: "") }
        })
    }

    var selectedWallet: WalletMeta? { metadata.selectedWallet }
    var currency: Fmt.Currency { Fmt.Currency(rawValue: metadata.settings.currency.uppercased()) ?? .brl }

    // MARK: PIN e desbloqueio

    /// Cadastra o PIN. O Argon2 do PIN roda fora do MainActor.
    func setUpPIN(_ pin: SecureBytes) async throws {
        let key: SymmetricKey = try await Offload.run {
            defer { pin.wipe() }
            let rk = try KeyServices.root.setUp(pin: pin)
            defer { rk.wipe() }
            return IndexCipher.key(from: rk)
        }
        indexKey = key
        metadata = Metadata()
        // Nada de uma instalacao anterior espera o destravar desta (um envio que terminou depois de apagar tudo; revisao, 08/11/2026).
        afterUnlock = []
        // Os metadados comecam do zero, por cima do que sobrou de um cofre anterior (que a RK nova nao abre).
        try persist(replacing: true)
        phase = .unlocked
    }

    /// Um destravar por vez, do cofre aberto ate a fase mudar (revisao de 07/12/2026, como o `travaDoDestravar` do Android). O
    /// Face ID automatico e o PIN digitado podiam correr juntos, ou o destravar chegar com o app ja destravado: a troca da RK
    /// (que roda dentro do cofre ao abrir o app) regravava os metadados enquanto a outra abertura, ou a sessao ja aberta,
    /// gravava com a chave de antes. Tudo no MainActor: a fila e so uma lista.
    @ObservationIgnored private var unlocking = false
    @ObservationIgnored private var unlockWaiters: [CheckedContinuation<Void, Never>] = []

    private func oneUnlockAtATime<T>(_ body: () async throws -> T) async rethrows -> T {
        if unlocking {
            await withCheckedContinuation { unlockWaiters.append($0) }
        } else {
            unlocking = true
        }
        defer {
            if unlockWaiters.isEmpty { unlocking = false } else { unlockWaiters.removeFirst().resume() }
        }
        return try await body()
    }

    /// So a passagem de travado para destravado abre o app no cofre (a troca da RK) e roda a purga, a varredura e as redes novas
    /// (`unlockUpdates`). Ja destravado, o destravar segue como antes, sem elas: ja rodaram na passagem.
    private var unlockOpensApp: Bool { phase != .unlocked }

    func unlock(pin: SecureBytes) async throws {
        try await oneUnlockAtATime {
            let epoch = lockEpoch
            let reason = String(localized: "Destravar a Escalibur")
            let upgrade = Self.upgradeReason
            let opens = unlockOpensApp
            let (key, updates) = try await Offload.runWithSystemSheet {
                defer { pin.wipe() }
                // No modo reforcado, abrir o app tambem pede o rosto depois do PIN. E o unico uso que
                // a espera de "Esperar 24 horas" deixa passar: o saldo aparece, o resto espera.
                let rk = KeyServices.root.securityMode == .hardened
                    ? try KeyServices.root.unlockHardened(pin: pin, reason: reason, use: opens ? .openApp : .operation, upgradeReason: opens ? upgrade : nil)
                    : try KeyServices.root.unlock(pin: pin, opensApp: opens)
                defer { rk.wipe() }
                return (IndexCipher.key(from: rk), opens ? Self.unlockUpdates(rk: rk) : UnlockUpdates())
            }
            try open(with: key, adding: updates, epoch: epoch)
        }
    }

    /// Super Security: o rosto antes do PIN, para abrir o app (pedido do dono, 01/11/2026). O cofre
    /// guarda o rosto confirmado para um PIN so, por 2 minutos.
    func hardenedFace(reason: String) async throws -> RootKeyVault.HardenedFacePass {
        try await Offload.runWithSystemSheet { try KeyServices.root.hardenedFace(reason: reason, use: .openApp) }
    }

    /// Abre o app com o PIN e o rosto ja confirmado em `hardenedFace`.
    func unlock(pin: SecureBytes, face: RootKeyVault.HardenedFacePass) async throws {
        try await oneUnlockAtATime {
            // Ja destravado (outro destravar terminou enquanto este esperava): o rosto confirmado era para abrir o app, e nada
            // mais abre. Sai, sem gastar tentativa (como o `destrancar` do Android).
            guard unlockOpensApp else {
                pin.wipe()
                KeyServices.root.discardHardenedFace()
                return
            }
            let epoch = lockEpoch
            let upgrade = Self.upgradeReason
            let opens = unlockOpensApp
            // Com o sheet do sistema: a migracao do cofre pos-quantico, uma vez so, confere o registro novo com mais um Face ID.
            let (key, updates) = try await Offload.runWithSystemSheet {
                defer { pin.wipe() }
                let rk = try KeyServices.root.unlockHardened(pin: pin, face: face, use: opens ? .openApp : .operation, upgradeReason: opens ? upgrade : nil)
                defer { rk.wipe() }
                return (IndexCipher.key(from: rk), opens ? Self.unlockUpdates(rk: rk) : UnlockUpdates())
            }
            try open(with: key, adding: updates, epoch: epoch)
        }
    }

    func unlockWithBiometry() async throws {
        try await oneUnlockAtATime {
            let epoch = lockEpoch
            let upgrade = Self.upgradeReason
            let opens = unlockOpensApp
            let (key, updates) = try await Offload.runWithSystemSheet {
                let rk = try KeyServices.root.unlockWithBiometry(reason: String(localized: "Destravar a Escalibur"),
                                                                 upgradeReason: opens ? upgrade : nil, opensApp: opens)
                defer { rk.wipe() }
                return (IndexCipher.key(from: rk), opens ? Self.unlockUpdates(rk: rk) : UnlockUpdates())
            }
            try open(with: key, adding: updates, epoch: epoch)
        }
    }

    /// O texto do Face ID a mais, uma vez so, quando o cofre passa para o formato pos-quantico ao abrir o app
    /// (docs/cofre-pos-quantico.md).
    static var upgradeReason: String { String(localized: "Reforçar a proteção da Escalibur") }

    /// O que o destravar acerta nas carteiras, com a RK aberta.
    struct UnlockUpdates: Sendable {
        var accounts: [UUID: [DerivedAccount]] = [:]
    }

    /// Redes que entraram numa versao nova ainda nao tem endereco nas carteiras
    /// antigas. Como a RK ja esta aberta neste desbloqueio, os enderecos que faltam
    /// sao derivados agora, sem pedir o Face ID de novo. Cada registro e zerado ao
    /// fim da derivacao. A carteira com passphrase fica para a proxima assinatura,
    /// quando a passphrase e digitada (`PassphraseGate.sign`): o cofre nao a tem.
    ///
    /// E a passphrase que uma versao anterior gravou sai do cofre, no primeiro destravar
    /// depois de atualizar (pedido do dono, 05/11/2026). A que estava fora de NFKD deixa so a
    /// marca `legacyCardanoPassphrase`, gravada antes de ela sair: sem a marca gravada, ela
    /// espera o proximo destravar. Se o chaveiro recusar, tambem; o registro aberto ja nao a
    /// devolve a ninguem. A carteira conferida sem ela ganha a marca `passphrasePurged`, e o
    /// registro dela nao e mais aberto a cada destravar (auditoria de 06/12/2026).
    nonisolated private static func unlockUpdates(rk: SecureBytes) -> UnlockUpdates {
        let key = IndexCipher.key(from: rk)
        guard var metadata = try? MetadataStore.load(key: key) else { return UnlockUpdates() }
        // Os fatos sobre a antiga (fora de NFKD; nao da a raiz da criacao) viram marcas, gravadas antes de ela sair: sem as
        // marcas gravadas, ela espera o proximo destravar. So a carteira ainda nao conferida e aberta, uma vez.
        let candidates = metadata.wallets.filter { $0.hasPassphrase && !$0.isWatchOnly && $0.passphrasePurged != true }
            .map { PassphrasePurgeCandidate(id: $0.id, fingerprint: $0.fingerprint.flatMap(Hex.decode)) }
        if !candidates.isEmpty {
            let clean = KeyServices.wallets.purgeListed(candidates, rk: rk) { marks in
                for index in metadata.wallets.indices {
                    guard let mark = marks.first(where: { $0.id == metadata.wallets[index].id }) else { continue }
                    if mark.legacy { metadata.wallets[index].legacyCardanoPassphrase = true }
                    if !mark.verified { metadata.wallets[index].passphraseUnverified = true }
                }
                return (try? MetadataStore.save(metadata, key: key)) != nil
            }
            if !clean.isEmpty {
                for index in metadata.wallets.indices where clean.contains(metadata.wallets[index].id) {
                    metadata.wallets[index].passphrasePurged = true
                }
                // Sem gravar, a conferencia so se repete no proximo destravar.
                _ = try? MetadataStore.save(metadata, key: key)
            }
        }
        // E a de um registro sem carteira na lista, que uma versao anterior deixou ao parar no meio de gravar. Uma vez por
        // build instalado, nao a cada destravar (revisao de 26/11/2026): a marca so e gravada quando a listagem e cada
        // limpeza deram certo; se o chaveiro nao respondeu, fica para o proximo destravar.
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        let sweep = KeyServices.wallets.sweepOrphans(listed: Set(metadata.wallets.map(\.id)), rk: rk,
                                                     alreadyDone: Preferences.orphanSweepDone(build: build))
        if sweep == .done { Preferences.markOrphanSweepDone(build: build) }
        var result = UnlockUpdates()
        var updates: [UUID: [DerivedAccount]] = [:]
        // Carteira so de observacao de endereco EVM: o mesmo endereco vale nas redes EVM
        // novas, como em `addWatchWallet`. Nada e derivado; so se repete o endereco.
        for wallet in metadata.wallets where wallet.isWatchOnly {
            guard let evm = wallet.accounts.first(where: { Chain.find($0.chainID)?.family == .evm }) else { continue }
            let have = Set(wallet.accounts.map(\.chainID))
            let missing = Chain.evmChains.filter { !have.contains($0.id) }
            guard !missing.isEmpty else { continue }
            updates[wallet.id] = missing.map {
                DerivedAccount(chainID: $0.id, path: evm.path, address: evm.address, publicKey: evm.publicKey, accountXPub: nil)
            }
        }
        for wallet in metadata.wallets where !wallet.isWatchOnly && !wallet.hasPassphrase {
            let have = Set(wallet.accounts.map(\.chainID))
            let missing = Chain.all.filter { !have.contains($0.id) }
            guard !missing.isEmpty, let secret = try? KeyServices.wallets.open(walletID: wallet.id, rk: rk) else { continue }
            defer { secret.wipe() }
            if let (accounts, _) = try? AccountDeriver.derive(secret, chains: missing), !accounts.isEmpty {
                updates[wallet.id] = accounts
            }
        }
        result.accounts = updates
        return result
    }

    /// As redes que nasceram numa assinatura da carteira com passphrase. So as que ainda faltam.
    func addAccounts(_ accounts: [DerivedAccount], to walletID: UUID) {
        guard phase == .unlocked, let index = metadata.wallets.firstIndex(where: { $0.id == walletID }) else { return }
        let have = Set(metadata.wallets[index].accounts.map(\.chainID))
        let fresh = accounts.filter { !have.contains($0.chainID) }
        guard !fresh.isEmpty else { return }
        metadata.wallets[index].accounts += fresh
        try? persist()
    }

    /// Cada `lock()` soma um. O destravar que comecou antes de um travar (o iPhone bloqueado durante o
    /// Argon2) nao termina abrindo o app: o `open` posterior desfazia o `lock()` do
    /// `protectedDataWillBecomeUnavailable` (revisao de seguranca do iPhone de 27/10/2026).
    private(set) var lockEpoch = 0

    private func open(with key: SymmetricKey, adding unlocked: UnlockUpdates = UnlockUpdates(), epoch: Int) throws {
        guard epoch == lockEpoch else { throw WalletError.locked }
        metadata = try MetadataStore.load(key: key)
        indexKey = key
        persistedSelection = metadata.selectedWalletID
        #if DEBUG
        // `-sem-outra-chave`: a marca de uma sessao de teste anterior, gravada no disco, nao fecha as telas desta.
        demoStoredControl = [:]
        for wallet in metadata.wallets { debugCleanDemoControl(wallet.id) }
        #endif
        // A fria gravada por uma versao anterior sai da lista na primeira abertura depois de atualizar; a credencial fica.
        migrateSavedColdWallets()
        // Os tokens usados numa troca passam a ser por carteira: na primeira abertura depois de atualizar, cada carteira gravada
        // leva a lista de antes inteira (revisao de 08/12/2026).
        if metadata.migrateTradedByWallet() { try? persist() }
        // A moeda dos precos segue a unidade de Ativos. Metadados de antes de 12/10/2026
        // podiam ter as duas diferentes (Ajustes em real, Ativos em dolar).
        if metadata.settings.choose(metadata.settings.displayUnit) {
            // As horas vao junto: sem o cache, a hora de uma cotacao da moeda antiga nao pode datar a da nova (pentest de
            // 15/12/2026, D11).
            metadata.quoteCache = [:]
            metadata.quoteDates = nil
            try? persist()
        }
        if !unlocked.accounts.isEmpty {
            for (id, accounts) in unlocked.accounts {
                guard let index = metadata.wallets.firstIndex(where: { $0.id == id }) else { continue }
                metadata.wallets[index].accounts += accounts
            }
            try? persist()
        }
        refreshHardenedHold()
        withAnimation(Motion.fade) { phase = .unlocked }
        unlockedAt = PINPolicy.uptime
        syncCalculatorHold()
        PassphraseGate.shared.applyPending(self)
        let queued = afterUnlock
        afterUnlock = []
        for change in queued { change(self) }
        // A ultima carteira saiu e o apagar tudo nao tinha confirmado: de novo agora, se a lista continua vazia.
        if eraseOnUnlock {
            eraseOnUnlock = false
            if metadata.wallets.isEmpty {
                if eraseEverything() { return }
                eraseOnUnlock = true
            }
        }
        NoticeMigration.runOnce(self)
        scheduleControlChecks()
        // O cache de saldo e o historico de carteira que nao existe mais saem: uma leitura que terminou depois da remocao
        // os regravava (decima terceira passada da auditoria de 03/11/2026 e a revisao dela).
        let carteiras = Set(metadata.wallets.map(\.id))
        let prefixes = carteiras.map { $0.uuidString + "|" }
        if metadata.balanceCache.keys.contains(where: { !carteiras.contains($0) })
            || (metadata.activityCache ?? [:]).keys.contains(where: { !carteiras.contains($0) })
            || (metadata.activityFetched ?? [:]).keys.contains(where: { !carteiras.contains($0) })
            || (metadata.pendingEVM ?? [:]).keys.contains(where: { key in !prefixes.contains { key.hasPrefix($0) } })
            || (metadata.unsureSends ?? []).contains(where: { !carteiras.contains($0.wallet) }) {
            metadata.balanceCache = metadata.balanceCache.filter { carteiras.contains($0.key) }
            metadata.activityCache = metadata.activityCache?.filter { carteiras.contains($0.key) }
            metadata.activityFetched = metadata.activityFetched?.filter { carteiras.contains($0.key) }
            metadata.pendingEVM = metadata.pendingEVM?.filter { item in prefixes.contains { item.key.hasPrefix($0) } }
            metadata.unsureSends = metadata.unsureSends?.filter { carteiras.contains($0.wallet) }
            try? persist()
        }
        // E os mapas por ativo com o que nenhuma carteira tem mais (o resto de uma leitura que terminou depois de remover).
        var pruned = metadata
        Self.pruneAssetMaps(&pruned)
        if pruned.quoteCache != metadata.quoteCache || pruned.recognizedTokens != metadata.recognizedTokens
            || pruned.unrecognizedChecks != metadata.unrecognizedChecks || pruned.tokenLogos != metadata.tokenLogos {
            metadata = pruned
            try? persist()
        }
    }

    /// O que a tela guarda na memoria de uma carteira (o Portfolio, que e do App, e o historico e as ordens vencidas):
    /// sai ao travar e ao apagar tudo, e ao remover a carteira que esta na tela, e uma leitura em curso dela nao grava
    /// mais nada (revisao da decima terceira passada; o Android ja esquecia ao travar).
    var onForget: ((UUID?) -> Void)?
    /// Outra carteira foi escolhida (`select`): a leitura da anterior para na hora (`Portfolio.cancelRead`, auditoria de
    /// 17/12/2026, M2). O Portfolio e do App: a raiz liga.
    @ObservationIgnored var onWalletChange: (() -> Void)?

    private func forgetMemory(_ wallet: UUID? = nil, erasing: Bool = false) {
        onForget?(wallet)
        // A leitura de "Todas as carteiras" para: nada mais e lido nem gravado por ela depois de travar ou de remover.
        if wallet == nil { AllWalletsLoader.shared.forget() } else { AllWalletsLoader.shared.cancel() }
        ActivityFeed.shared.forget(wallet)
        LimitRenewalCenter.shared.forget(wallet, erasing: erasing)
        // As ordens abertas lidas (pentest de 15/12/2026, D4): nada da fria ou da de passphrase fica na memoria depois de
        // travar, e a leitura em curso nao grava mais.
        if let wallet { OpenOrdersBook.shared.forget(wallet: wallet) } else { OpenOrdersBook.shared.forgetAll() }
    }

    /// Os mapas por ativo (a cotacao por contrato, o reconhecimento de token e as logos) so com o que as carteiras que
    /// ficam tem no cache de saldo: os tokens que so a removida tinha saem com ela (revisao da decima terceira passada).
    /// `keeping`: o que a leitura em curso tem na memoria e o cache de saldo ainda nao tem.
    static func pruneAssetMaps(_ metadata: inout Metadata, keeping extra: Set<String> = []) {
        let held = Set(metadata.balanceCache.values.flatMap(\.values).flatMap { balance in
            balance.holdings.map(\.asset.id) + (balance.carried ?? []).map(\.asset.id) + (balance.unlisted ?? []).map(\.asset.id)
        }).union(extra)
        metadata.recognizedTokens = metadata.recognizedTokens?.filter { held.contains($0.key) }
        metadata.unrecognizedChecks = metadata.unrecognizedChecks?.filter { held.contains($0.key) }
        metadata.tokenLogos = metadata.tokenLogos?.filter { held.contains($0.key) }
        let prefix = Portfolio.contractQuotePrefix
        metadata.quoteCache = metadata.quoteCache.filter { key, _ in !key.hasPrefix(prefix) || held.contains(String(key.dropFirst(prefix.count))) }
        let cache = metadata.quoteCache
        metadata.quoteDates = metadata.quoteDates?.filter { cache[$0.key] != nil }
    }

    /// O que terminou depois de o app travar e precisa ir para os metadados: a ponte ou a ordem
    /// que saiu enquanto o app travava (caca de bugs de 25/10/2026). Travado, os metadados nao estao
    /// na memoria e gravar ali nao fazia nada; a mudanca espera o proximo destravar e vale por cima
    /// dos metadados de verdade. Se o app fechar antes, ela se perde, como antes.
    private var afterUnlock: [(AppSession) -> Void] = []

    func whenUnlocked(_ change: @escaping (AppSession) -> Void) {
        guard phase == .unlocked, indexKey != nil else {
            afterUnlock.append(change)
            return
        }
        change(self)
    }

    /// O app travou ou foi apagado: o que so pode existir destravado sai na hora (as palavras de uma importacao em curso). Ao
    /// contrario do `SecureInputField.wipeAll`, nao sai ao ir para o fundo: a previa manda comparar os enderecos noutro app.
    static let didLock = Notification.Name("escalibur.session.didLock")

    /// `animated: false`: a troca para a tela de bloqueio (ou a calculadora) sem o esmaecer, para a carteira nao aparecer
    /// sumindo na volta ao app. Um `withTransaction` por fora nao bastava: o `withAnimation` daqui de dentro valia por cima.
    func lock(animated: Bool = true) {
        // A folha de PIN, de passphrase ou de voz aberta por cima recebe "fechou": nada digitado
        // nela leva uma operacao adiante com o app travado (auditoria 6, A6-05).
        lockEpoch &+= 1
        onLock?()
        // Toda conversa com a Escalibur Cold para: o NFC, a camera, e nada assinado no meio segue com o app travado.
        ColdLockout.cancelAll()
        PassphraseGate.shared.cancel()
        VoiceGate.shared.cancel()
        PassphraseGate.shared.clearGrace()
        NotificationCenter.default.post(name: SecureInputField.wipeAll, object: nil)
        // Na hora do aviso, e nao quando a tela sair: suspenso, o SwiftUI so tira a tela na volta (revisao de seguranca, 08/11/2026).
        NotificationCenter.default.post(name: Self.didLock, object: nil)
        // Um rosto do Super Security confirmado e ainda sem PIN nao vale depois de travar.
        KeyServices.root.discardHardenedFace()
        // As conferencias das carteiras com passphrase param: a tarefa guardava as contas dela na memoria com o app travado
        // (rodada 3 da auditoria 8). A que nao terminou a primeira e conferida de novo quando escolhida (rodada 4).
        for wallet in metadata.wallets where wallet.hasPassphrase { cancelControlChecks(of: wallet.id) }
        // Travado, a tela da previa sai: a marca dela nao segura a rodada do dia depois de destravar (rodada 6).
        previewOpen = false
        tronReadAt = [:]
        indexKey = nil
        metadata = Metadata()
        // A sessao da fria acaba aqui: a carteira, os saldos e o que ela acrescentou somem com os metadados da memoria.
        coldTrail = ColdSessionTrail()
        unlockedAt = nil
        forgetMemory()
        // Quais moedas o dono abriu (precos, graficos, a memoria da pagina) nao ficam legiveis com o app travado (auditoria
        // de 17/12/2026, B-I1).
        Task { await MarketService.shared.eraseCaches() }
        // O envio e o envelope de outro app (no `Router`) e a tela do link da Escalibur Cold (na raiz, que nao sai ao travar)
        // nao reabrem depois do PIN. O envio em transmissao segue sozinho: a tarefa dele nao e da tela, e a linha sem resposta
        // ja esta anotada antes de os bytes sairem (`UnsureSendLedger`).
        onLockCloses?()
        ColdOpenRequests.shared.closeOnLock()
        if animated {
            withAnimation(Motion.fade) { phase = .locked }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { phase = .locked }
        }
        syncCalculatorHold()
        // Por ultimo, com a fase ja trocada e a trava de versao fora (modo calculadora): tudo o que estava apresentado por
        // cima da carteira fecha agora, sem animacao, e a capa so sai da tela com a tela limpa (`PrivacyShield`).
        PlatformGuards.walletDidLock()
    }

    /// Trava ao voltar do segundo plano depois do tempo escolhido (padrao 1 minuto).
    /// Sair do app ja cobre a tela na hora; isto decide se pede o PIN de novo.
    /// A volta ao app depois do prazo de bloquear: trava sem a animacao da troca de tela, para a carteira nao aparecer nem
    /// um instante (modo calculadora ou nao). Chamado antes de a capa do seletor sair (`PlatformGuards.beforeUncover`) e de
    /// novo no `.active`, o que vier primeiro. Devolve se travou agora.
    @discardableResult
    func lockIfDueOnReturn() -> Bool {
        guard phase == .unlocked, let since = backgroundedAt,
              AutoLockPolicy.locksOnReturn(away: PINPolicy.uptime - since, seconds: metadata.settings.autoLockSeconds, calculator: calculatorMode)
        else { return false }
        lock(animated: false)
        return true
    }

    func scenePhaseChanged(_ scenePhase: ScenePhase) {
        switch scenePhase {
        case .background:
            backgroundedAt = PINPolicy.uptime
            // Modo calculadora com "Assim que sair do app": tranca ja, e nada da carteira fica na
            // memoria do app suspenso. Os outros prazos contam na volta, como sempre.
            if phase == .unlocked, AutoLockPolicy.locksOnBackground(metadata.settings.autoLockSeconds, calculator: calculatorMode) {
                // Sem esmaecer: com o app suspenso, o esmaecer podia ficar para a volta, com a carteira sumindo na tela.
                lock(animated: false)
            }
            // A copia da passphrase da folga nao fica para a volta: sair do app a zera (pedido do dono, 05/11/2026). E a
            // folha da passphrase e a do PIN abertas fecham, com o que estava digitado zerado: suspenso, o app nao recebe o
            // aviso de o iPhone bloquear, e a digitada ficaria na memoria ate a volta.
            PassphraseGate.shared.cancel()
            onLock?()
            PassphraseGate.shared.clearGrace()
            NotificationCenter.default.post(name: SecureInputField.wipeAll, object: nil)
            // Um rosto do Super Security confirmado e ainda sem PIN nao fica para a volta.
            KeyServices.root.discardHardenedFace()
        case .active:
            DeviceIntegrity.recheck()
            // Fora da thread principal: com um PIN sendo cadastrado ou conferido (dois
            // Argon2, segundos), o cofre fica trancado, e esperar por ele aqui congelava
            // a tela inteira (amostra de 15/10/2026: a espada da abertura parada no
            // mutex). O `unlock` refaz esta conta por conta propria, dentro do cofre.
            Task {
                await Offload.compute { KeyServices.root.rebaseAttempts() }
                if phase == .unlocked { refreshHardenedHold() }
            }
            lockIfDueOnReturn()
            backgroundedAt = nil
            refreshCalculatorMode()
            reconcileCalculatorIcon()
        default:
            break
        }
    }

    /// O iPhone foi bloqueado: os dados protegidos vao sumir. Trava na hora.
    func deviceWillLock() {
        if phase == .unlocked { lock() }
    }

    // MARK: Operacoes com a chave raiz

    /// Destranca a RK com presenca nova e executa `body` com ela, de forma
    /// sincrona, fora do MainActor. A RK nao atravessa nenhum `await`: nasce, e usada
    /// e zerada dentro da mesma funcao sincrona (docs/seguranca.md §2.9).
    func withRootKey<T: Sendable>(_ credential: Credential, _ body: @escaping @Sendable (SecureBytes) throws -> T) async throws -> T {
        DeviceIntegrity.recheck()
        do {
            return try await rootKeyTask(credential, body)
        } catch RootKeyVault.Failure.wiped {
            // O decimo erro veio de uma folha de PIN no meio de uma operacao: o cofre
            // ja apagou as chaves, e os metadados vao junto.
            eraseEverything()
            throw RootKeyVault.Failure.wiped
        }
    }

    private func rootKeyTask<T: Sendable>(_ credential: Credential, _ body: @escaping @Sendable (SecureBytes) throws -> T) async throws -> T {
        try await Offload.runWithSystemSheet {
            let rk: SecureBytes
            switch credential {
            case .pin(let pin):
                defer { pin.wipe() }
                rk = try KeyServices.root.unlock(pin: pin)
            case .biometry(let reason):
                rk = try KeyServices.root.unlockWithBiometry(reason: reason)
            case .pinAndBiometry(let pin, let reason):
                defer { pin.wipe() }
                rk = try KeyServices.root.unlockWithPINAndBiometry(pin: pin, reason: reason)
            case .hardened(let pin, let reason):
                defer { pin.wipe() }
                rk = try KeyServices.root.unlockHardened(pin: pin, reason: reason)
            case .hardenedFace(let pin, let face):
                defer { pin.wipe() }
                rk = try KeyServices.root.unlockHardened(pin: pin, face: face, use: .operation)
            }
            defer { rk.wipe() }
            return try body(rk)
        }
    }

    var biometryEnabled: Bool { KeyServices.root.isBiometryEnabled }

    /// Liga o Face ID. O cofre confere na hora que o slot novo abre com o rosto e devolve a
    /// mesma RK, e decide se a espera do A1 comeca (religar depois de uma queda).
    func enableBiometry(pin: SecureBytes) async throws {
        let reason = String(localized: "Confirme o \(KeyServices.biometryName) para ligar")
        do {
            try await Offload.runWithSystemSheet {
                defer { pin.wipe() }
                // O PIN e o ligar numa secao so, sob a trava do cofre (pentest final, 07/12/2026).
                try KeyServices.root.enableBiometry(pin: pin, reason: reason)
            }
        } catch RootKeyVault.Failure.wiped {
            // O PIN errado desta folha foi o que disparou o apagar apos erros: o cofre ja
            // apagou as chaves, e a sessao vai junto (auditoria 4, C7-10).
            eraseEverything()
            throw RootKeyVault.Failure.wiped
        }
        metadata.settings.biometryEnabled = true
        try persist()
    }

    /// Desliga o Face ID com o PIN e o rosto (A1): com ele desligado, ver as palavras passa
    /// a pedir so o PIN. A credencial vem de `AuthCoordinator.retrying(presence:
    /// .pinAndBiometry)`.
    func disableBiometry(_ credential: Credential) async throws {
        guard case .pinAndBiometry(let pin, let reason) = credential else { throw RootKeyVault.Failure.biometryRequired }
        do {
            try await Offload.runWithSystemSheet {
                defer { pin.wipe() }
                try KeyServices.root.disableBiometry(pin: pin, reason: reason)
            }
        } catch RootKeyVault.Failure.wiped {
            eraseEverything()
            throw RootKeyVault.Failure.wiped
        }
        metadata.settings.biometryEnabled = false
        try? persist()
    }

    // MARK: Modo calculadora

    /// O "=" da calculadora com um PIN: o cofre confere, pede o rosto e abre a carteira completa,
    /// como o destravar normal. Toda recusa e `RootKeyVault.CalculatorRefusal`; a tela so explica
    /// as que tem `pinConfirmed`.
    func unlockFromCalculator(pin: SecureBytes) async throws {
        try await oneUnlockAtATime {
            // Ja destravado (outro destravar terminou enquanto este esperava): nada a abrir. O "=" da calculadora sempre abre o
            // app no cofre, e com a sessao aberta isso nao pode rodar.
            guard unlockOpensApp else {
                pin.wipe()
                return
            }
            let epoch = lockEpoch
            // Motivo neutro: nunca o nome da carteira (projeto, parte B).
            let reason = String(localized: "Confirme que é você")
            let (key, updates) = try await Offload.runWithSystemSheet {
                defer { pin.wipe() }
                let rk = try KeyServices.root.unlockFromCalculator(pin: pin, reason: reason)
                defer { rk.wipe() }
                return (IndexCipher.key(from: rk), Self.unlockUpdates(rk: rk))
            }
            try open(with: key, adding: updates, epoch: epoch)
            reconcileCalculatorIcon()
        }
    }

    /// Liga o modo: o cofre com o PIN e o rosto, o icone escolhido (com o aviso do iPhone), o
    /// bloqueio em "Assim que sair do app", e os avisos, o widget e o segundo plano calados. O
    /// icone que nao troca desfaz a marca: o modo nunca fica meio ligado.
    func enableCalculatorMode(_ credential: Credential, icon: CalculatorMode.Icon) async throws {
        let receipt: RootKeyVault.CalculatorEnableReceipt
        do {
            receipt = try await Offload.runWithSystemSheet {
                switch credential {
                case .pinAndBiometry(let pin, let reason), .hardened(let pin, let reason):
                    defer { pin.wipe() }
                    return try KeyServices.root.enableCalculatorMode(pin: pin, reason: reason)
                case .hardenedFace(let pin, let face):
                    defer { pin.wipe() }
                    return try KeyServices.root.enableCalculatorMode(pin: pin, face: face)
                case .pin, .biometry:
                    credential.wipe()
                    throw RootKeyVault.Failure.biometryRequired
                }
            }
        } catch RootKeyVault.Failure.wiped {
            eraseEverything()
            throw RootKeyVault.Failure.wiped
        }
        do {
            // Espera o app voltar a ficar ativo depois do Face ID e tenta ate 3 vezes (`CalculatorMode.setIcon`).
            try await CalculatorMode.setIcon(icon)
        } catch {
            // So o recibo deste ligar desfaz a marca (revisao final, P1).
            KeyServices.root.revertCalculatorMark(receipt: receipt)
            refreshCalculatorMode()
            throw (error as? CalculatorModeError) ?? CalculatorModeError.iconFailed(IconFailure(error))
        }
        calculatorMode = true
        CalculatorMode.silenceOutside()
        metadata.settings.autoLockSeconds = 0
        try? persist()
    }

    /// Desliga com a mesma presenca. O icone da Escalibur volta (com o aviso do iPhone); se o
    /// iPhone nao trocar agora, a proxima abertura tenta de novo. Os avisos voltam como eram: o
    /// segundo plano confere de novo, e os avisos de ordem limite (24 horas antes do fim e o fim
    /// do prazo da renovacao), que saem da agenda ao ligar, sao marcados de novo aqui.
    func disableCalculatorMode(_ credential: Credential) async throws {
        do {
            try await Offload.runWithSystemSheet {
                switch credential {
                case .pinAndBiometry(let pin, let reason), .hardened(let pin, let reason):
                    defer { pin.wipe() }
                    try KeyServices.root.disableCalculatorMode(pin: pin, reason: reason)
                case .hardenedFace(let pin, let face):
                    defer { pin.wipe() }
                    try KeyServices.root.disableCalculatorMode(pin: pin, face: face)
                case .pin, .biometry:
                    credential.wipe()
                    throw RootKeyVault.Failure.biometryRequired
                }
            }
        } catch RootKeyVault.Failure.wiped {
            eraseEverything()
            throw RootKeyVault.Failure.wiped
        }
        try? await CalculatorMode.setIcon(nil)
        refreshCalculatorMode()
        BackgroundCheck.reschedule()
        // Os mesmos avisos que o destravar marca (`NoticeMigration`): so das carteiras sem passphrase, e so os ainda no prazo.
        let now = Date()
        for record in metadata.limitRenewals ?? [] where record.expiresAt > now
            && metadata.wallets.first(where: { $0.id == record.walletID })?.silentWallet == false {
            LimitRenewalCenter.scheduleNotice(record)
        }
        await LimitOrderWatch.shared.rescheduleWarnings()
    }

    /// Troca o icone com o modo ligado, sem desligar: so o desenho muda.
    func changeCalculatorIcon(_ icon: CalculatorMode.Icon) async throws {
        guard calculatorMode else { return }
        do { try await CalculatorMode.setIcon(icon) } catch { throw (error as? CalculatorModeError) ?? CalculatorModeError.iconFailed(IconFailure(error)) }
    }

    func refreshCalculatorMode() {
        let on = CalculatorMode.isOn
        if on != calculatorMode { calculatorMode = on }
        syncCalculatorHold()
    }

    /// O icone de calculadora sem a marca no cofre (desligar com o icone que nao voltou, um backup
    /// restaurado noutro iPhone): com o cofre respondendo "nao ligado" de verdade, o icone volta.
    /// Com o app aberto e destravado, ou na criacao do PIN; nunca travado, onde a calculadora vale.
    func reconcileCalculatorIcon() {
        guard phase != .locked, UIApplication.shared.applicationState == .active,
              CalculatorMode.icon != nil, CalculatorMode.marked == .absent else { return }
        Task {
            try? await CalculatorMode.setIcon(nil)
            refreshCalculatorMode()
        }
    }

    /// Com a calculadora na tela, a atualizacao obrigatoria e o alarme esperam o destravar: nada
    /// aparece por cima dela. Os fundos nao andam sem destravar.
    private func syncCalculatorHold() {
        UpdateGuard.shared.heldByCalculator = calculatorMode && phase != .unlocked
    }

    // MARK: Modo reforcado

    var hardenedModeOn: Bool { KeyServices.root.securityMode == .hardened }
    /// Super Security em "Bloquear as carteiras": nenhuma carteira com palavras entra (pedido do dono, 06/11/2026). As palavras
    /// inteiras de cada carteira sao conferidas ao escolher "Bloquear"; uma adicionada depois ficaria presa a um papel nunca
    /// conferido inteiro. Troca a politica, adiciona, e volta: o app pede as palavras de todas. So observar continua.
    var addingWordsBlocked: Bool { Self.wordsBlocked(KeyServices.root) }

    /// Na duvida, recusa: o chaveiro mudo, ou o cabecalho do Super Security ilegivel, contam como "Bloquear" (revisao de
    /// seguranca de 06/11/2026). Sem trava propria do cofre: vale tambem com a RK aberta, logo antes de gravar.
    nonisolated static func wordsBlocked(_ root: RootKeyVault) -> Bool {
        switch root.securityMode {
        case .normal: return false
        case .unknown: return true
        case .hardened: return root.hardenedFaceChange.map { $0 == .lock } ?? true
        }
    }
    /// As palavras no teclado proprio: escolhido em Seguranca, ou sempre no modo reforcado.
    var ownKeyboardOn: Bool {
        #if DEBUG
        // `-teclado-proprio`: ligado, para ver o teclado sem passar pelos Ajustes.
        if DebugDemo.arguments.contains("-teclado-proprio") { return true }
        #endif
        return metadata.settings.ownKeyboard == true || hardenedModeOn
    }

    /// Todo envio pede os 6 ultimos caracteres do destino: a opcao de Seguranca, ou o Super
    /// Security, que a deixa sempre ligada.
    var confirmEveryAddressOn: Bool {
        metadata.settings.confirmEveryAddress == true || hardenedModeOn
    }

    /// O que o modo reforcado faz quando o Face ID muda. Nil fora dele.
    var hardenedFaceChange: RootKeyVault.HardenedFaceChange? { KeyServices.root.hardenedFaceChange }

    /// O que falta da espera de "Esperar 24 horas", para a faixa da Carteira e de Seguranca.
    /// Relido ao abrir o app, ao voltar para ele e depois de cada mudanca do modo: o cofre nao
    /// e observavel.
    private(set) var hardenedHold: TimeInterval = 0

    func refreshHardenedHold() {
        hardenedHold = KeyServices.root.hardenedHoldRemaining
    }

    /// Liga o modo reforcado. O cofre pede o PIN e o rosto pelo slot de hoje, roda a
    /// conferencia das palavras com a RK aberta (`check`), grava o rk.and com as chaves de
    /// `faceChange`, abre de novo com PIN e rosto, e so entao apaga o slot so-PIN.
    func enableHardened(pin: SecureBytes, faceChange: RootKeyVault.HardenedFaceChange,
                        check: @escaping @Sendable (SecureBytes) throws -> Void) async throws {
        let reason = String(localized: "Ligar o Super Security")
        let confirm = String(localized: "Confirme o \(KeyServices.biometryName) para conferir o Super Security")
        do {
            try await Offload.runWithSystemSheet {
                defer { pin.wipe() }
                try KeyServices.root.enableHardened(pin: pin, reason: reason, confirmReason: confirm, faceChange: faceChange, check: check)
            }
        } catch RootKeyVault.Failure.wiped {
            eraseEverything()
            throw RootKeyVault.Failure.wiped
        }
        metadata.settings.biometryEnabled = false
        try? persist()
    }

    /// Desliga o modo reforcado: o slot do PIN e o Face ID voltam, conferidos. Devolve se o
    /// Face ID voltou (o segundo rosto pode ser recusado; ai fica desligado).
    func disableHardened(pin: SecureBytes) async throws -> Bool {
        let reason = String(localized: "Desligar o Super Security")
        let biometry = String(localized: "Confirme o \(KeyServices.biometryName) para religar")
        let restored: Bool
        do {
            restored = try await Offload.runWithSystemSheet {
                defer { pin.wipe() }
                return try KeyServices.root.disableHardened(pin: pin, reason: reason, biometryReason: biometry)
            }
        } catch RootKeyVault.Failure.wiped {
            eraseEverything()
            throw RootKeyVault.Failure.wiped
        }
        metadata.settings.biometryEnabled = restored
        try? persist()
        // Sem o Face ID religado, o cofre desligou o modo calculadora junto (revisao final, P2): o icone volta.
        if calculatorMode, KeyServices.root.calculatorModeState == .absent {
            try? await CalculatorMode.setIcon(nil)
            refreshCalculatorMode()
            BackgroundCheck.reschedule()
        }
        return restored
    }

    /// Muda o que acontece quando o Face ID muda: PIN e rosto, as palavras de cada carteira
    /// so na ida para "Bloquear as carteiras" (`check`, que o cofre so roda nela), e o rosto de
    /// novo para conferir o registro novo antes de valer.
    func setHardenedFaceChange(_ target: RootKeyVault.HardenedFaceChange, pin: SecureBytes,
                               check: @escaping @Sendable (SecureBytes) throws -> Void) async throws {
        let reason = String(localized: "Mudar o que acontece quando o \(KeyServices.biometryName) mudar")
        let confirm = String(localized: "Confirme o \(KeyServices.biometryName) para conferir o Super Security")
        do {
            try await Offload.runWithSystemSheet {
                defer { pin.wipe() }
                try KeyServices.root.setHardenedFaceChange(target, pin: pin, reason: reason, confirmReason: confirm, check: check)
            }
        } catch RootKeyVault.Failure.wiped {
            eraseEverything()
            throw RootKeyVault.Failure.wiped
        }
    }

    // MARK: Carteiras

    /// Guarda uma carteira nova ou importada. A RK so existe durante esta chamada.
    /// `select` falso guarda sem trocar a carteira em uso (envelope, que pode ter vindo de
    /// outra pessoa). Nome repetido ganha a origem junto: o envelope de terceiro chamado
    /// "Carteira principal" nunca se confunde com a do dono.
    func addWallet(
        secret: WalletSecret, name: String, origin: WalletMeta.Origin, wordCount: Int,
        backupConfirmed: Bool, select: Bool = true, tronForeignControl: Bool = false, foreignControl: [String: ForeignControl]? = nil,
        chosenWords: Bool = false,
        passphraseConfirmed: Bool = false, legacyCardano: Bool = false, expectedFingerprint: String? = nil, credential: Credential
    ) async throws -> WalletMeta {
        guard !addingWordsBlocked else {
            secret.wipe()
            credential.wipe()
            throw WalletError.lockPolicy
        }
        let id = UUID()
        let hasPassphrase = secret.passphrase.count > 0
        // O autoteste antes de abrir a RK, e a derivacao antes de gravar: se ela falha, nada fica no cofre (a frase ficava
        // guardada sem carteira, longe do "Remover"; revisao da decima terceira passada).
        // Fora da thread principal: a primeira conferencia leva dezenas de milissegundos.
        do { try await Offload.run { try DerivationSelfTest.require() } } catch { secret.wipe(); credential.wipe(); throw error }
        // A carteira que ja esta aqui nao e gravada de novo: gravar e depois apagar deixava um registro se o apagar
        // falhasse (revisao da decima terceira passada).
        let known = Set(metadata.wallets.filter { !$0.isWatchOnly }.map(\.fingerprint))
        let (accounts, fingerprint, saved): ([DerivedAccount], [UInt8], Bool) = try await withRootKey(credential) { rk in
            defer { secret.wipe() }
            let derived = try AccountDeriver.derive(secret)
            // A importacao so grava a carteira da digital que o dono conferiu na previa, na mesma derivacao que vai ao cofre
            // (revisao de blockchain de 05/11/2026).
            if let expectedFingerprint, derived.fingerprint.hex.uppercased() != expectedFingerprint.uppercased() {
                throw WalletError.importChanged
            }
            guard !known.contains(derived.fingerprint.hex) else { return (derived.accounts, derived.fingerprint, false) }
            // De novo com o cofre aberto, logo antes de gravar: a politica pode ter mudado no meio.
            guard !Self.wordsBlocked(KeyServices.root) else { throw WalletError.lockPolicy }
            try KeyServices.wallets.save(secret, walletID: id, rk: rk)
            return (derived.accounts, derived.fingerprint, true)
        }
        // Travou enquanto o cofre abria: a frase ja foi guardada, mas a lista nao vai gravar. Ela sai
        // agora, ou ficaria no chaveiro sem carteira nenhuma, longe do "Remover" (caca de bugs de 27/10/2026).
        guard phase == .unlocked, indexKey != nil else {
            if saved { try? KeyServices.wallets.delete(id) }
            throw WalletError.locked
        }
        if let existing = metadata.wallets.first(where: { $0.fingerprint == fingerprint.hex && !$0.isWatchOnly }) {
            if saved { try? KeyServices.wallets.delete(id) }
            // A delegacao que a previa viu vale para a carteira que ja estava, e ela e conferida (rodada 5 da auditoria 8). So se
            // for a mesma conta EVM: a digital tem 4 bytes, e uma frase moida com a digital da vitima marcava a carteira dela.
            let sameEVM = Set(accounts.filter { Chain.find($0.chainID)?.family == .evm }.map { $0.address.lowercased() })
                .isSubset(of: Set(existing.accounts.map { $0.address.lowercased() }))
            // A Tron que a previa viu tambem: a conferencia dela, e a marca so com dois de acordo (rodada 6).
            if sameEVM, tronForeignControl || foreignControl?.isEmpty == false,
               let index = metadata.wallets.firstIndex(where: { $0.id == existing.id }) {
                if let foreignControl, !foreignControl.isEmpty {
                    metadata.wallets[index].foreignControl = ForeignControlCheck.apply(foreignControl.mapValues { .foreign($0) },
                                                                                       to: metadata.wallets[index].foreignControl, startingFrom: nil)
                    try? persist()
                    withdrawBlockedCopy(existing.id)
                }
                _ = checkTronControl(existing.id)
                checkForeignControl(existing.id)
            }
            throw WalletError.alreadyImported(existing.name)
        }
        // Estava aqui quando o cofre abriu e saiu no meio: nada foi gravado, e nada e criado.
        guard saved else { throw WalletError.changedDuringSave }
        var wallet = WalletMeta(
            id: id, name: uniqueName(name, origin: origin), kind: .phrase(wordCount: wordCount), origin: origin, createdAt: .now,
            accounts: accounts, fingerprint: fingerprint.hex, hasPassphrase: hasPassphrase,
            backupConfirmedAt: backupConfirmed ? .now : nil
        )
        if tronForeignControl { wallet.tronForeignControl = true }
        // A delegacao EVM que a previa viu, com dois operadores de acordo, nasce como marca, como a da Tron (rodada 4 da
        // auditoria 8): o envelope que nao fica escolhido so seria conferido quando escolhido.
        if let foreignControl, !foreignControl.isEmpty { wallet.foreignControl = foreignControl }
        if chosenWords { wallet.chosenWords = true }
        // As marcas do envelope de antes nascem com a carteira, e nao numa gravacao depois (revisao de blockchain de 05/11/2026).
        if wallet.hasPassphrase, passphraseConfirmed { wallet.passphraseConfirmedAt = .now }
        if wallet.hasPassphrase, legacyCardano { wallet.legacyCardanoPassphrase = true }
        metadata.wallets.append(wallet)
        // A mesma conta de volta (removida e importada de novo nesta sessao) volta a ter os avisos de ordem.
        let returning = Self.evmOwners(wallet)
        Task { await LimitOrderWatch.shared.remember(owners: returning) }
        if select || metadata.selectedWalletID == nil { metadata.selectedWalletID = id }
        if metadata.selectedWalletID == id { leaveAllWallets() }
        do { try persist() } catch {
            metadata.wallets.removeAll { $0.id == id }
            try? KeyServices.wallets.delete(id)
            throw error
        }
        // A frase importada ou o envelope aberto, conferidos logo depois de gravar, como no Android: sem isso, o Copiar
        // endereco, os Ajustes e as Minhas carteiras ficavam abertos ate o proximo destravar numa conta com varredor, e a W5
        // da TON nao era procurada (rodada 3 da auditoria 8). A carteira criada aqui nao tem o que ler, e a consulta so
        // entregaria os enderecos novos aos operadores; so a escolhida, como na rodada do dia.
        // O envelope tambem quando nao fica escolhido: a previa ja consultou a EVM e a Tron dele, deste IP, segundos antes, e sem
        // isso ele so seria conferido quando escolhido, aberto no Minhas carteiras de quem paga a taxa (rodada 4).
        // A que passa a ser escolhida: o que ainda consultava a de antes para (rodada 4 da auditoria 8). O envelope que nao fica
        // escolhido tambem: conferido agora, ele nao sai junto com a rodada da escolhida.
        if metadata.selectedWalletID == id || origin == .importedEnvelope { pauseControlChecks(keeping: id) }
        if origin != .created || chosenWords, metadata.selectedWalletID == id || origin == .importedEnvelope {
            // So a sem passphrase entra na excecao da pausa: a com passphrase nunca sai junto com outra (rodada 5).
            if !wallet.hasPassphrase { firstChecks.insert(id) }
            _ = checkTronControl(id)
            checkForeignControl(id)
            _ = checkTONVersion(id)
        }
        return wallet
    }

    private func uniqueName(_ name: String, origin: WalletMeta.Origin) -> String {
        let taken = Set(metadata.wallets.map { Self.nameSkeleton($0.name) })
        guard taken.contains(Self.nameSkeleton(name)) else { return name }
        let tag = origin == .importedEnvelope ? String(localized: "envelope") : String(localized: "importada")
        var candidate = "\(name) (\(tag))"
        var number = 2
        while taken.contains(Self.nameSkeleton(candidate)) {
            candidate = "\(name) (\(tag) \(number))"
            number += 1
        }
        return String(candidate.prefix(48))
    }

    /// O nome como o olho le: transliterado para o alfabeto latino, sem acento, em
    /// minusculas e sem espacos nas pontas. "Carteira principаl" com um "а" cirilico e
    /// "Carteira principal" dao o mesmo (revisao da auditoria 4, C7-05).
    static func nameSkeleton(_ name: String) -> String {
        let latin = name.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false) ?? name
        return latin.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// A carteira da 25ª palavra: a frase de `base` com uma palavra a mais, escolhida pelo
    /// dono, abre outra carteira, com outros enderecos (a carteira oculta da Ledger e da
    /// Trezor). A frase nunca sai do cofre: abre, deriva e e gravada dentro da mesma
    /// funcao sincrona, com uma confirmacao so.
    func addPassphraseWallet(base: WalletMeta, passphrase: SecureBytes, name: String, credential: Credential) async throws -> WalletMeta {
        guard case .phrase(let wordCount) = base.kind else { throw WalletError.notPhraseWallet }
        // A base e sempre a carteira sem passphrase: com uma por frase (a importacao recusa a repetida),
        // a conta de tentativas da porta de criar e por frase, e trocar de base nao a zera (revisao de
        // seguranca de 26/10/2026).
        guard !base.hasPassphrase else { throw WalletError.passphraseBase }
        // Passphrase vazia seria a carteira de sempre marcada como "com passphrase": o assinador recusa
        // passphrase vazia, e ela nao enviaria nem deixaria de pedir (revisao de blockchain de 26/10/2026).
        guard passphrase.count > 0 else { throw WalletError.emptyPassphrase }
        guard !addingWordsBlocked else {
            credential.wipe()
            throw WalletError.lockPolicy
        }
        let baseID = base.id
        let id = UUID()
        // Como em `addWallet`: o autoteste antes da RK, a derivacao antes de gravar, e a carteira que ja esta aqui nao e
        // gravada de novo.
        do { try await Offload.run { try DerivationSelfTest.require() } } catch { credential.wipe(); throw error }
        let known = Set(metadata.wallets.filter { !$0.isWatchOnly }.map(\.fingerprint))
        let (accounts, fingerprint, saved): ([DerivedAccount], [UInt8], Bool) = try await withRootKey(credential) { rk in
            let original = try KeyServices.wallets.open(walletID: baseID, rk: rk)
            defer { original.wipe() }
            let entropy = SecureBytes(capacity: original.entropy.count)
            original.entropy.withUnsafeBytes { entropy.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
            // A 25a palavra em NFKD, como a importacao grava. A seed BIP-39 normaliza sozinha,
            // mas a chave da Cardano (Icarus) usa os bytes como estao: com os bytes do teclado
            // (NFC), "ação" aqui dava outra conta da Cardano que a da importacao das mesmas
            // palavras (revisao do modo reforcado, N1).
            // Uma copia propria sempre (o NFKD copia ate no ASCII): o segredo nunca divide o buffer de quem chama.
            let normalized = BIP39.nfkd(passphrase)
            let secret = WalletSecret(entropy: entropy, language: original.language, passphrase: normalized)
            defer { secret.wipe() }
            let derived = try AccountDeriver.derive(secret)
            guard !known.contains(derived.fingerprint.hex) else { return (derived.accounts, derived.fingerprint, false) }
            // De novo com o cofre aberto, logo antes de gravar: a politica pode ter mudado no meio.
            guard !Self.wordsBlocked(KeyServices.root) else { throw WalletError.lockPolicy }
            try KeyServices.wallets.save(secret, walletID: id, rk: rk)
            return (derived.accounts, derived.fingerprint, true)
        }
        // Travou enquanto o cofre abria: a carteira guardada sai, como em `addWallet`.
        guard phase == .unlocked, indexKey != nil else {
            if saved { try? KeyServices.wallets.delete(id) }
            throw WalletError.locked
        }
        // A mesma frase com a mesma passphrase abre a mesma carteira: se ela ja esta aqui,
        // abrir e so passar a usa-la. A digital tem 4 bytes: o endereco da Bitcoin confirma que e a mesma, e uma
        // carteira de outra frase com a mesma digital nunca e escolhida no lugar (revisao de seguranca, 08/11/2026).
        if let existing = metadata.wallets.first(where: { $0.fingerprint == fingerprint.hex && !$0.isWatchOnly }) {
            if saved { try? KeyServices.wallets.delete(id) }
            guard existing.account(.bitcoin)?.address == accounts.first(where: { $0.chainID == Chain.bitcoin.id })?.address else {
                throw WalletError.alreadyImported(existing.name)
            }
            metadata.selectedWalletID = existing.id
            leaveAllWallets()
            try persist()
            // Reaberta, a mesma conferencia da que nasce agora, como no Android (rodada 1 da auditoria 8).
            _ = checkTronControl(existing.id)
            checkForeignControl(existing.id)
            _ = checkTONVersion(existing.id)
            return existing
        }
        guard saved else { throw WalletError.changedDuringSave }
        var wallet = WalletMeta(
            id: id, name: name, kind: .phrase(wordCount: wordCount), origin: base.origin, createdAt: .now,
            accounts: accounts, fingerprint: fingerprint.hex, hasPassphrase: true,
            backupConfirmedAt: base.backupConfirmedAt
        )
        // As palavras escolhidas da base valem para a com passphrase: sem isso, a `.created` contava como conferida em toda
        // rede (rodada 6 da auditoria 8).
        wallet.chosenWords = base.chosenWords
        metadata.wallets.append(wallet)
        // A mesma conta de volta (removida e importada de novo nesta sessao) volta a ter os avisos de ordem.
        let returning = Self.evmOwners(wallet)
        Task { await LimitOrderWatch.shared.remember(owners: returning) }
        metadata.selectedWalletID = id
        leaveAllWallets()
        do { try persist() } catch {
            metadata.wallets.removeAll { $0.id == id }
            try? KeyServices.wallets.delete(id)
            throw error
        }
        freshPassphraseWallets[id] = PINPolicy.uptime
        // A Tron dela ja, logo depois de gravar: travar entre aqui e a tela nao a deixa sem conferencia. E as outras redes.
        _ = checkTronControl(id)
        checkForeignControl(id)
        _ = checkTONVersion(id)
        return wallet
    }

    /// As carteiras com passphrase abertas por este processo, com o instante no relogio monotono:
    /// so elas podem sair sem PIN pela busca de movimento. O id que a tela manda e o `createdAt`
    /// (relogio de parede, que se atrasa a mao) nao bastam (revisao de seguranca de 26/10/2026).
    private var freshPassphraseWallets: [UUID: TimeInterval] = [:]

    func addWatchWallet(chain: Chain, address: String, name: String) throws -> WalletMeta {
        // Endereco EVM vale em todas as redes EVM: observa todas.
        let chains = chain.family == .evm ? Chain.evmChains : [chain]
        let accounts = chains.map {
            DerivedAccount(chainID: $0.id, path: DerivationPath(components: []), address: address, publicKey: [], accountXPub: nil)
        }
        let wallet = WalletMeta(
            id: UUID(), name: name, kind: .watch(chainID: chain.id), origin: .watch, createdAt: .now,
            accounts: accounts, fingerprint: nil, hasPassphrase: false, backupConfirmedAt: nil
        )
        metadata.wallets.append(wallet)
        // A mesma conta de volta (removida e importada de novo nesta sessao) volta a ter os avisos de ordem.
        let returning = Self.evmOwners(wallet)
        Task { await LimitOrderWatch.shared.remember(owners: returning) }
        metadata.selectedWalletID = wallet.id
        leaveAllWallets()
        try persist()
        return wallet
    }

    /// `keepingAllWallets`: so a escolha da carteira no Enviar e no Receber de "Todas as carteiras" (`WalletPickerSheet`). A
    /// carteira escolhida passa a ser a de baixo do modo, e fechar o envio volta para a soma. Toda outra escolha sai do modo.
    func select(_ wallet: WalletMeta, keepingAllWallets: Bool = false) {
        // Auditoria de 17/12/2026, L4: travado (o lock troca os metadados por vazios) ou com a carteira fora da lista, nada muda.
        guard phase == .unlocked, metadata.wallets.contains(where: { $0.id == wallet.id }) else { return }
        if metadata.selectedWalletID != wallet.id {
            // A rodada de outra carteira para: a que passa a ser escolhida nao e consultada junto com ela (rodada 2 da auditoria 8).
            pauseControlChecks(keeping: wallet.id)
            // M2: a leitura da anterior tambem para, e nada dela sai junto com a escolhida (antes ela seguia ate o fim).
            onWalletChange?()
        }
        // A leitura de "Todas as carteiras" para a qualquer escolha: a escolhida e lida pela Carteira, sozinha.
        AllWalletsLoader.shared.cancel()
        metadata.selectedWalletID = wallet.id
        if !keepingAllWallets { leaveAllWallets() }
        try? persist()
        // A conferencia do dia e so da carteira em uso: a que passa a ser escolhida e conferida agora, se ja for a hora dela.
        scheduleControlChecks()
    }

    // MARK: Todas as carteiras

    /// "Todas as carteiras" (pedido do dono, 17/12/2026): a Carteira mostra a soma de todas, montada sem consulta nova
    /// (`WalletsAggregate`). Uma marca nos ajustes cifrados, e nao uma carteira de mentira: a escolhida (`selectedWallet`)
    /// continua sendo uma carteira de verdade, a de baixo do modo, e e ela que o Receber, o Enviar e a Atividade usam. Com
    /// menos de duas carteiras, o modo nao vale.
    var allWalletsMode: Bool { metadata.settings.allWallets == true && metadata.wallets.count >= 2 }

    /// Liga ou desliga o modo, gravado. `persist: false`: so a marca na memoria, e quem chama grava depois (o seletor, depois
    /// do esmaecer). A gravacao que falha devolve a marca de antes (re-auditoria de 17/12/2026): a memoria nunca diz um modo
    /// que o disco nao tem. Devolve se gravou (ou se nao era para gravar).
    @discardableResult
    func setAllWallets(_ on: Bool, persist: Bool = true) -> Bool {
        let before = metadata.settings.allWallets
        // Com menos de duas carteiras o modo nao vale, e a marca nao fica guardada: ela ligaria o modo sozinha com a proxima
        // carteira (auditoria de 17/12/2026, L3).
        if on, metadata.wallets.count >= 2 { metadata.settings.allWallets = true } else { leaveAllWallets() }
        guard persist else { return true }
        do {
            try self.persist()
            return true
        } catch {
            metadata.settings.allWallets = before
            return false
        }
    }

    /// Sai do modo, sem gravar (quem chama grava): uma carteira passou a ser a escolhida por outro caminho que a escolha do
    /// Enviar e do Receber do modo (trocar de carteira, criar, importar, abrir a com passphrase, conectar a fria).
    func leaveAllWallets() {
        AllWalletsLoader.shared.cancel()
        if metadata.settings.allWallets != nil { metadata.settings.allWallets = nil }
    }

    /// So o nome, sobre a carteira como ela esta agora: gravar a copia da tela apagava a marca da Tron que chegou
    /// depois de a tela abrir (revisao de seguranca de 08/11/2026).
    func rename(_ id: UUID, to name: String) {
        // Todo caminho de renomear passa pelo mesmo saneamento: sem controle, sem caractere invisivel ou de direcao, ate 40.
        let clean = Envelope.sanitize(name, limit: 40)
        guard !clean.isEmpty, let index = metadata.wallets.firstIndex(where: { $0.id == id }) else { return }
        metadata.wallets[index].name = clean
        try? persist()
    }

    /// Muda a carteira gravada, lida na hora, e devolve como ficou. A tela que gravava a copia inteira (guardada minutos
    /// antes) apagava o que a conferencia de outra chave gravou no meio: a marca, as redes lidas, a troca da TON para a W5
    /// (rodada 7 da auditoria 8). Como o `atualizar` do Android.
    @discardableResult
    func update(_ id: UUID, _ change: (inout WalletMeta) -> Void) -> WalletMeta? {
        guard let index = metadata.wallets.firstIndex(where: { $0.id == id }) else { return nil }
        change(&metadata.wallets[index])
        try? persist()
        return metadata.wallets[index]
    }

    /// Grava o aceite de responsabilidade: a data e a versao do texto aceito.
    func acceptResponsibility(version: Int) {
        metadata.responsibilityAccepted = .now
        metadata.responsibilityVersion = version
        try? persist()
    }

    /// As palavras de uma carteira, para ver ou lacrar num envelope. A presenca inteira e conferida aqui, na operacao, e nao
    /// na tela que pede: uma tela nova que pedisse so o rosto e lesse as palavras passava (rodada 1 da auditoria 8,
    /// 14/11/2026). Como o `credencialForte` do nucleo do Android. Com passphrase, `check` confere a digitada antes.
    func walletPhrase(_ credential: Credential, walletID: UUID, check: SecureBytes?, fingerprint: [UInt8]?) async throws -> SecureBytes {
        guard credential.isFullPresence else {
            credential.wipe()
            throw RootKeyVault.Failure.biometryRequired
        }
        return try await withRootKey(credential) { rk in
            let secret = try KeyServices.wallets.open(walletID: walletID, rk: rk)
            defer { secret.wipe() }
            if let check, try PassphraseProof.check(secret, typed: check, fingerprint: fingerprint, cardanoPublicKey: nil) == .mismatch {
                throw Signer.Failure.passphraseMismatch
            }
            return try secret.phrase()
        }
    }

    /// Remove uma carteira com as palavras: so com a presenca inteira, e a credencial abrindo a chave raiz antes (rodada 1 da
    /// auditoria 8). A carteira so de olhar sai sem credencial. Quem decide se e so de olhar e a lista, e nao quem chama.
    func remove(_ wallet: WalletMeta, credential: Credential?) async throws {
        guard let stored = metadata.wallets.first(where: { $0.id == wallet.id }) else {
            credential?.wipe()
            throw WalletError.removeFailed
        }
        if !stored.isWatchOnly {
            guard let credential else { throw WalletError.removeFailed }
            guard credential.isFullPresence else {
                credential.wipe()
                throw RootKeyVault.Failure.biometryRequired
            }
            _ = try await withRootKey(credential) { _ in true }
        } else {
            credential?.wipe()
        }
        try removeNow(stored)
    }

    /// A carteira so sai da lista depois de o chaveiro confirmar que a frase saiu. Antes,
    /// uma falha do chaveiro tirava a carteira da lista e deixava a frase la, sem caminho
    /// para apagar (auditoria 4, C7-20).
    private func removeNow(_ wallet: WalletMeta) throws {
        // Quem chama esperou a autorizacao (await): o app pode ter travado nesse meio tempo, e o
        // lock() troca os metadados por vazios. Sem a sessao aberta e a carteira na lista, nada sai.
        // Antes, a lista vazia fazia a remocao de UMA carteira apagar o app inteiro (caca de bugs de
        // 25/10/2026, A1).
        guard phase == .unlocked, indexKey != nil else { throw WalletError.locked }
        guard metadata.wallets.contains(where: { $0.id == wallet.id }) else { throw WalletError.removeFailed }
        if !wallet.isWatchOnly {
            try? KeyServices.wallets.delete(wallet.id)
            guard KeyServices.wallets.probe(wallet.id) == .absent else { throw WalletError.removeFailed }
        }
        // A copia de um endereco da carteira que sai do aparelho sai tambem (rodada 12), ja aqui: com a chave fora, uma gravacao
        // que falhe depois nao a deixa para tras (rodada 13).
        Pasteboard.withdrawReceive(ifAmong: Set(wallet.accounts.map(\.address)))
        // A fria leva junto a credencial de reconexao deste iPhone e o registro de toques dela.
        if wallet.isCold { Task { await ColdServices.forget(wallet) } }
        metadata.wallets.removeAll { $0.id == wallet.id }
        // L3: com menos de duas, o modo sai e a marca tambem (um envelope importado depois o ligaria de novo, sem o dono).
        if metadata.wallets.count < 2 { leaveAllWallets() }
        // Tudo o que leva enderecos ou o rastro desta carteira sai junto (revisao de seguranca de
        // 24/10/2026): o historico, as transacoes em transito, as ordens a refazer e a conta de
        // passphrases erradas dela.
        metadata.balanceCache[wallet.id] = nil
        metadata.activityCache?[wallet.id] = nil
        metadata.activityFetched?[wallet.id] = nil
        let prefix = wallet.id.uuidString + "|"
        metadata.pendingEVM = metadata.pendingEVM?.filter { !$0.key.hasPrefix(prefix) }
        metadata.unsureSends?.removeAll { $0.wallet == wallet.id }
        // Os avisos de refazer quando vencer dela saem da agenda do sistema (quinta passada de 03/11/2026).
        LimitRenewalCenter.forgetNotices((metadata.limitRenewals ?? []).filter { $0.walletID == wallet.id }.map(\.orderID))
        // As notificacoes ja mostradas saem da Central: a de ordem e a de recebimento podem ser desta carteira, e o id
        // de uma versao anterior levava o UID da ordem, com o endereco (sexta passada da auditoria de 03/11/2026).
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        metadata.limitRenewals?.removeAll { $0.walletID == wallet.id }
        metadata.droppedReplacements?.removeAll { $0.record.walletID == wallet.id }
        // As ordens assinadas guardadas e os avisos de ordem limite dela: o UID traz o endereco, e o arquivo dos
        // avisos abre com o iPhone bloqueado (quarta passada da auditoria de 03/11/2026).
        // So os enderecos que nenhuma carteira que fica usa (uma carteira so para ver o mesmo endereco segue com os
        // avisos dela).
        let owners = Self.evmOwners(wallet).subtracting(metadata.wallets.filter { $0.id != wallet.id }.flatMap(Self.evmOwners))
        // As gemeas das ordens nas duas dela tambem: o UID da CoW traz o endereco, e a copia do segundo plano abre bloqueado.
        let stored = Set((metadata.signedOrders ?? []).filter { $0.walletID == wallet.id }.map(\.id))
            .union((metadata.dualTwins ?? []).filter { $0.walletID == wallet.id }.map { $0.cowUID.lowercased() })
        metadata.signedOrders?.removeAll { $0.walletID == wallet.id }
        metadata.dualTwins?.removeAll { $0.walletID == wallet.id }
        if metadata.dualTwins?.isEmpty == true { metadata.dualTwins = nil }
        metadata.oneInchOrders?.removeAll { $0.walletID == wallet.id }
        if metadata.oneInchOrders?.isEmpty == true { metadata.oneInchOrders = nil }
        // Os tokens que ela usou numa ordem ou troca: a entrada dela no mapa, e os que so ela usou (revisao de 08/12/2026).
        metadata.forgetTraded(of: wallet.id)
        Self.pruneAssetMaps(&metadata)
        Task { await LimitOrderWatch.shared.forget(owners: owners, ids: stored) }
        PassphraseGate.shared.forget(self, wallet: wallet.id)
        ImageLoader.eraseStored()
        // As consultas da removida param, e a rodada do dia, se for dela: os lotes seguintes saiam com os enderecos dela (rodada 4
        // da auditoria 8).
        cancelControlChecks(of: wallet.id)
        if sweptWallet == wallet.id {
            controlSweep?.cancel()
            controlSweep = nil
            sweptWallet = nil
        }
        if metadata.selectedWalletID == wallet.id { metadata.selectedWalletID = metadata.wallets.first?.id }
        // O que ainda consultava outra carteira para, mantendo a escolhida, em toda remocao, como no Android (rodadas 4 e 5).
        pauseControlChecks(keeping: metadata.selectedWalletID)
        // A ultima carteira saiu: o app volta a ser como recem-instalado, PIN e ajustes inclusive
        // (pedido do dono, 24/10/2026). Nada da carteira de antes fica para a proxima. So depois de
        // a lista sem ela estar gravada: com a gravacao recusada, nada mais e apagado.
        let lastOne = metadata.wallets.isEmpty
        try persist()
        forgetMemory(wallet.id)
        // A carteira ja saiu, conferida. O resto (cofre, ajustes, arquivos) fica como esta se o cofre nao confirmar o apagar: o
        // app continua aberto, sem carteira, e tenta de novo no proximo destravar.
        if lastOne, !eraseEverything() {
            eraseOnUnlock = true
            throw WalletError.eraseIncomplete
        }
    }

    /// A carteira com passphrase recem-aberta em que a busca nao achou movimento nenhum, quando o
    /// dono prefere tentar outra passphrase (pedido do dono, 25/10/2026): sai sem pedir o PIN de
    /// novo, e a carteira de antes volta a ser a escolhida. Nao ha o que perder: nunca recebeu nada, e
    /// a mesma frase com a mesma passphrase a abre de novo, igual. So vale para uma carteira com
    /// passphrase criada agora, e nunca para a ultima.
    func discardFreshPassphraseWallet(_ id: UUID, restoring previous: UUID?) throws {
        guard phase == .unlocked, indexKey != nil else { throw WalletError.locked }
        // Vinda da importacao, ela pode ser a unica: a primeira carteira do aparelho, com as palavras ainda na tela de importar,
        // que segue aberta (revisao de seguranca, 08/11/2026). Nada mais e apagado.
        guard let openedAt = freshPassphraseWallets[id], PINPolicy.uptime - openedAt < 3600,
              let wallet = metadata.wallets.first(where: { $0.id == id }), wallet.hasPassphrase, !wallet.isWatchOnly,
              metadata.wallets.count > 1 || importedPassphraseWallets.contains(id)
        else { throw WalletError.removeFailed }
        try? KeyServices.wallets.delete(id)
        guard KeyServices.wallets.probe(id) == .absent else { throw WalletError.removeFailed }
        // A copia de um endereco da descartada sai ja, com a chave fora, como no `removeNow` (rodadas 13 e 14).
        Pasteboard.withdrawReceive(ifAmong: Set(wallet.accounts.map(\.address)))
        metadata.wallets.removeAll { $0.id == id }
        metadata.balanceCache[id] = nil
        metadata.activityCache?[id] = nil
        metadata.activityFetched?[id] = nil
        // O que leva o endereco dela: as transacoes em transito e as ordens guardadas (quarta passada de 03/11/2026).
        metadata.pendingEVM = metadata.pendingEVM?.filter { !$0.key.hasPrefix(id.uuidString + "|") }
        metadata.unsureSends?.removeAll { $0.wallet == id }
        metadata.signedOrders?.removeAll { $0.walletID == id }
        metadata.dualTwins?.removeAll { $0.walletID == id }
        if metadata.dualTwins?.isEmpty == true { metadata.dualTwins = nil }
        metadata.oneInchOrders?.removeAll { $0.walletID == id }
        if metadata.oneInchOrders?.isEmpty == true { metadata.oneInchOrders = nil }
        metadata.forgetTraded(of: id)
        Self.pruneAssetMaps(&metadata)
        PassphraseGate.shared.forget(self, wallet: id)
        let back = previous.flatMap { previous in metadata.wallets.contains { $0.id == previous } ? previous : nil }
        metadata.selectedWalletID = back ?? metadata.wallets.first?.id
        leaveAllWallets()
        // As da descartada param antes, ja fora da lista (rodada 5 da auditoria 8).
        cancelControlChecks(of: id)
        // O que ainda consultava a carteira descartada para, antes de a de volta ser consultada (rodada 3 da auditoria 8), e a
        // rodada do dia da de volta e agendada de novo (rodada 4).
        pauseControlChecks(keeping: metadata.selectedWalletID)
        try persist()
        scheduleControlChecks()
        freshPassphraseWallets[id] = nil
        importedPassphraseWallets.remove(id)
        forgetMemory(id)
    }

    /// As carteiras com passphrase gravadas pela importacao neste processo.
    private var importedPassphraseWallets: Set<UUID> = []

    /// O PIN ou o rosto, sem abrir nada: importar com o interruptor da passphrase pede a confirmacao antes da tela da
    /// passphrase (pedido do dono, 08/11/2026), e so a carteira com passphrase e gravada depois, com outra.
    func confirmPresence(_ credential: Credential) async throws {
        _ = try await withRootKey(credential) { _ in true }
    }

    /// Importar com o interruptor da passphrase (08/11/2026): as palavras ficaram so na memoria da tela, e uma gravacao
    /// so guarda a carteira com passphrase, como a importacao fazia antes. Nenhuma carteira sem passphrase destas palavras e
    /// criada: com uma aqui, quem tem o PIN e o rosto veria as palavras sem a passphrase e testaria passphrases fora do
    /// aparelho, e travar no meio deixava as duas (revisao de seguranca, 08/11/2026). Ver as palavras da carteira com
    /// passphrase pede a passphrase. As palavras continuam com a tela, para
    /// tentar outra passphrase; a mesma frase com a mesma passphrase ja aqui so passa a ser a escolhida.
    func addImportedPassphraseWallet(words: WalletSecret, passphrase: SecureBytes, name: String, wordCount: Int,
                                     expectedWordsFingerprint: String, credential: Credential) async throws -> WalletMeta {
        // Passphrase vazia seria a carteira das palavras marcada como "com passphrase" (revisao de blockchain de 26/10/2026).
        guard passphrase.count > 0 else { credential.wipe(); throw WalletError.emptyPassphrase }
        // As palavras zeradas (a tela saiu): nada a gravar.
        guard words.entropy.count > 0 else { credential.wipe(); throw WalletError.importChanged }
        guard !addingWordsBlocked else { credential.wipe(); throw WalletError.lockPolicy }
        func copy(_ bytes: SecureBytes) -> SecureBytes {
            let copy = SecureBytes(capacity: max(bytes.count, 1))
            bytes.withUnsafeBytes { copy.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
            return copy
        }
        // A 25a palavra em NFKD, como `addPassphraseWallet` e a importacao de antes gravavam (revisao do modo reforcado, N1).
        let alone = WalletSecret(entropy: copy(words.entropy), language: words.language, passphrase: SecureBytes(capacity: 1))
        let secret = WalletSecret(entropy: copy(words.entropy), language: words.language, passphrase: BIP39.nfkd(passphrase))
        let fingerprints: (alone: String, hidden: String, bitcoin: String?)
        do {
            fingerprints = try await Offload.run {
                defer { alone.wipe() }
                let hidden = try AccountDeriver.derive(secret, chains: [.bitcoin])
                return (try AccountDeriver.derive(alone, chains: [.bitcoin]).fingerprint.hex.uppercased(),
                        hidden.fingerprint.hex.uppercased(), hidden.accounts.first?.address)
            }
        } catch {
            secret.wipe()
            credential.wipe()
            throw error
        }
        // As palavras na memoria sao as da previa que o dono conferiu.
        guard fingerprints.alone == expectedWordsFingerprint.uppercased() else {
            secret.wipe()
            credential.wipe()
            throw WalletError.importChanged
        }
        // A digital tem 4 bytes: o endereco da Bitcoin confirma que e a mesma carteira. Uma de outra frase com a mesma
        // digital nunca e escolhida no lugar; o `addWallet` abaixo a recusa como ja importada (revisao, 08/11/2026).
        if let existing = metadata.wallets.first(where: {
            $0.fingerprint?.uppercased() == fingerprints.hidden && !$0.isWatchOnly && fingerprints.bitcoin != nil
                && $0.account(.bitcoin)?.address == fingerprints.bitcoin
        }) {
            secret.wipe()
            _ = try await withRootKey(credential) { _ in true }
            metadata.selectedWalletID = existing.id
            leaveAllWallets()
            try persist()
            _ = checkTronControl(existing.id)
            checkForeignControl(existing.id)
            _ = checkTONVersion(existing.id)
            return existing
        }
        let wallet = try await addWallet(secret: secret, name: name, origin: .importedPhrase, wordCount: wordCount, backupConfirmed: true,
                                         expectedFingerprint: fingerprints.hidden, credential: credential)
        // A busca de movimento pode tira-la sem PIN, como a aberta pelos Ajustes, mesmo sendo a unica.
        freshPassphraseWallets[wallet.id] = PINPolicy.uptime
        importedPassphraseWallets.insert(wallet.id)
        _ = checkTronControl(wallet.id)
        checkForeignControl(wallet.id)
        _ = checkTONVersion(wallet.id)
        return wallet
    }

    private var tronChecks: [UUID: Task<Bool?, Never>] = [:]

    /// Quem controla a conta da Tron de uma carteira que acabou de abrir por aqui (o golpe da "frase com saldo",
    /// como a previa da importacao faz): outra chave no controle marca a carteira, e o Receber da Tron fecha. Uma
    /// conferencia por carteira, que segue mesmo se a tela fechar; sem rede, nada a dizer, e o envio confere de novo.
    /// O que volta (o aviso na hora) basta um operador ver; a marca guardada so entra com os dois de acordo, e sai com todos
    /// os operadores que respondem vendo a conta limpa, e pelo menos tres: um operador sozinho fechava o Receber da Tron para
    /// sempre (auditoria 8, 14/11/2026, e rodadas 1 e 2).
    /// Devolve o aviso na hora (outra chave vista), ou nil quando a conferencia foi cancelada: o Receber e a ponte nao a
    /// tomam por feita (rodada 4 da auditoria 8).
    func checkTronControl(_ id: UUID) -> Task<Bool?, Never> {
        #if DEBUG
        // `-sem-outra-chave`: a carteira de teste, lida e limpa, sem perguntar a rede.
        if debugCleanDemoControl(id) { return Task { false } }
        #endif
        if let running = tronChecks[id] { return running }
        // Sem a carteira (o app travou e a lista esta vazia), nada fica guardado: a proxima chamada confere. A Tron desligada
        // nos Ajustes nao e perguntada (rodada 1 da auditoria 8).
        guard !metadata.settings.disabledChainIDs.contains(Chain.tron.id),
              let address = metadata.wallets.first(where: { $0.id == id })?.account(.tron).flatMap({ TronAddress($0.address) }) else {
            return Task { false }
        }
        // Ja marcada, "limpa" so com todos os operadores de acordo (rodada 1 da auditoria 8).
        let marked = metadata.wallets.first(where: { $0.id == id })?.tronForeignControl == true
        let tronText = metadata.wallets.first(where: { $0.id == id })?.account(.tron)?.address ?? ""
        let check = Task { @MainActor [weak self] () -> Bool? in
            // A tela das palavras deixa a rede em silencio: a conferencia espera ela fechar (rodada 7 da auditoria 8).
            await HTTPClient.shared.whenAudible()
            guard !Task.isCancelled else { return nil }
            let reading = try? await TronReader.shared.ownerControlCheck(owner: address, everyone: marked)
            guard let self, !Task.isCancelled else { return nil }
            // Terminada, a proxima chamada pergunta de novo (a do destravar, um dia depois).
            self.tronChecks[id] = nil
            self.checkEnded(id)
            // Sem resposta, nada fica guardado (revisao, 08/11/2026).
            guard let reading else { return false }
            // "Limpa" so tira a marca que ja estava quando a conferencia comecou, e foi lida com todos (rodada 2 da auditoria 8).
            if let agreed = reading.agreed {
                // A copia do endereco da Tron com outra chave sai ja, mesmo travado (rodada 12).
                if agreed.isCompromised { Pasteboard.withdrawReceive(ifAmong: [tronText]) }
                // Lida com dois de acordo: a data do dia da conferencia das outras redes pode contar com ela (rodada 7).
                self.tronReadAt[id] = .now
                // Travado no meio, a marca espera o proximo destravar em vez de se perder.
                self.whenUnlocked { session in
                    guard let index = session.metadata.wallets.firstIndex(where: { $0.id == id }) else { return }
                    var changed = false
                    if agreed.isCompromised || marked {
                        let mark: Bool? = agreed.isCompromised ? true : nil
                        if session.metadata.wallets[index].tronForeignControl != mark {
                            session.metadata.wallets[index].tronForeignControl = mark
                            changed = true
                        }
                    }
                    // Lida de verdade, com dois de acordo: a Tron conta como lida (rodada 6 da auditoria 8).
                    if session.metadata.wallets[index].foreignControlRead?.contains(Chain.tron.id) != true {
                        session.metadata.wallets[index].foreignControlRead = (session.metadata.wallets[index].foreignControlRead ?? []).union([Chain.tron.id])
                        changed = true
                    }
                    if changed { try? session.persist() }
                    session.withdrawBlockedCopy(id)
                }
            }
            return reading.shown.isCompromised
        }
        tronChecks[id] = check
        return check
    }

    private var foreignChecks: [UUID: Task<Bool, Never>] = [:]
    private var controlSweep: Task<Void, Never>?
    /// Quando a Tron de cada carteira foi lida com dois de acordo, so na memoria (rodada 7 da auditoria 8).
    private var tronReadAt: [UUID: Date] = [:]

    /// O endereco que pode ser copiado agora, na carteira gravada: com a copia conferida, sem a marca em nenhuma das redes e o
    /// mesmo em todas (rodada 9 da auditoria 8), como o `carteira.enderecoParaCopiar` do Android. O Copiar endereco e os
    /// Enderecos dos Ajustes conferem aqui, na hora do toque.
    /// Nunca o endereco que outra carteira deste aparelho tem marcado (`markedElsewhere`, 15/11/2026). A rede ainda nao lida
    /// segue `WalletMeta.showsReceiveAddress` (decisao do dono, 29/11/2026): na quente, copia depois da espera da tela
    /// (`waited`), mesmo sem internet; na fria, so lida.
    func copyableAddress(_ walletID: UUID, chains: [Chain], waited: Bool = false) -> String? {
        guard phase == .unlocked, let wallet = metadata.wallets.first(where: { $0.id == walletID }), wallet.hasBackup || wallet.isWatchOnly,
              let first = chains.first, let address = wallet.account(first)?.address else { return nil }
        let off = metadata.settings.disabledChainIDs
        // A fria passa pela conferencia de outra chave no controle como a quente; so a de observar nao.
        guard chains.allSatisfy({ wallet.receives(on: $0) && wallet.showsReceiveAddress(on: $0, waited: waited, chainOff: off.contains($0.id))
                                  && markedElsewhere(wallet, on: $0) == nil && wallet.account($0)?.address == address }) else { return nil }
        return address
    }

    /// As redes ainda nao lidas destas, conferidas agora: a Tron pela dela, as outras juntas. Para o Copiar endereco e os
    /// Enderecos dos Ajustes, que repetem enquanto a tela estiver aberta e a rede nao responder (decisao do dono, 29/11/2026).
    /// Devolve se as conferencias foram ate o fim (respondidas ou nao).
    func checkUnread(_ id: UUID, chains: [Chain]) async -> Bool {
        guard let wallet = metadata.wallets.first(where: { $0.id == id }), wallet.signs else { return true }
        let off = metadata.settings.disabledChainIDs
        let unread = chains.filter { !wallet.controlChecked(on: $0) && !off.contains($0.id) }
        var finished = true
        if unread.contains(where: { $0.family == .tron }) { finished = await checkTronControl(id).value != nil }
        let others = Set(unread.filter { $0.family != .tron }.map(\.id))
        if !others.isEmpty, !Task.isCancelled { finished = await checkForeignControl(id, chains: others).value && finished }
        return finished
    }

    /// De quanto em quanto tempo a tela aberta confere de novo a rede que ainda nao respondeu (decisao do dono, 29/11/2026).
    static let unreadRetry: Duration = .seconds(15)

    /// A rede da conta conferida de novo antes de receber nela pela troca (pedido do dono, 15/11/2026), como o Receber a cada
    /// abertura: a delegacao posta depois da conferencia do dia receberia o que foi comprado (revisao de seguranca). Numa EVM,
    /// tambem as outras EVM marcadas, como o Receber e a ponte. Devolve se a conferencia foi ate o fim.
    @discardableResult
    func checkBeforeReceiving(_ id: UUID, on chain: Chain) async -> Bool {
        guard let wallet = metadata.wallets.first(where: { $0.id == id }), wallet.signs else { return true }
        if chain.family == .tron { return await checkTronControl(id).value != nil }
        let marked = chain.family == .evm ? Set((wallet.foreignControl ?? [:]).keys.filter { Chain.find($0)?.family == .evm }) : []
        return await checkForeignControl(id, chains: marked.union([chain.id])).value
    }

    /// Outra carteira deste aparelho com o mesmo endereco nesta rede, e nele a marca de outra chave no controle: a so de
    /// observacao desse endereco (ou outra carteira com ele) tambem nao recebe por ele (pedido do dono, 15/11/2026, a forma mais
    /// segura).
    func markedElsewhere(_ wallet: WalletMeta, on chain: Chain) -> WalletMeta? {
        guard let address = wallet.account(chain)?.address else { return nil }
        return markedOwner(of: address, on: chain, excluding: wallet.id)
    }

    /// A carteira deste aparelho dona de `address` nesta rede, com a marca de outra chave no controle nela (`receives`): receber
    /// nesse endereco, ou enviar para ele de outra carteira, e depositar numa conta que quem controla a outra chave leva
    /// (15/11/2026). Pela identidade canonica (`Address.canonicalRecipient`): a TON so de observacao fica gravada como foi
    /// digitada (EQ ou crua) e a derivada como UQ. Numa EVM, o endereco de qualquer EVM, como a marca.
    func markedOwner(of address: String, on chain: Chain, excluding: UUID? = nil) -> WalletMeta? {
        guard let target = Address.canonicalRecipient(address, chain: chain) else { return nil }
        let evm = chain.family == .evm
        return metadata.wallets.first { other in
            guard other.id != excluding, !other.receives(on: chain) else { return false }
            if evm {
                return other.accounts.contains { Chain.find($0.chainID)?.family == .evm && $0.address.lowercased() == target }
            }
            return other.account(chain).flatMap { Address.canonicalRecipient($0.address, chain: chain) } == target
        }
    }

    /// A copia de um endereco que deixou de receber (a marca de outra chave, a troca da TON) sai da area de transferencia antes do
    /// prazo (rodada 10 da auditoria 8).
    /// Tambem a mesma conta escrita de outra forma em outra carteira deste aparelho (a TON so de observacao em EQ ou crua; revisao
    /// de seguranca de 15/11/2026): a copia dela sai junto.
    fileprivate func withdrawBlockedCopy(_ walletID: UUID, also extra: Set<String> = []) {
        guard let wallet = metadata.wallets.first(where: { $0.id == walletID }) else { return }
        let blocked = wallet.accounts.reduce(into: Set<String>()) { out, account in
            guard let chain = Chain.find(account.chainID), !wallet.receives(on: chain) else { return }
            out.formUnion(addressForms(account.address, on: chain))
        }
        Pasteboard.withdrawReceive(ifAmong: blocked.union(extra))
    }

    /// Como o endereco esta gravado em cada carteira deste aparelho com a mesma conta (`Address.canonicalRecipient`; numa EVM, em
    /// qualquer EVM), mais ele mesmo.
    func addressForms(_ address: String, on chain: Chain) -> Set<String> {
        guard let target = Address.canonicalRecipient(address, chain: chain) else { return [address] }
        var out: Set<String> = [address]
        for account in metadata.wallets.flatMap(\.accounts) {
            guard let other = Chain.find(account.chainID) else { continue }
            let same = chain.family == .evm
                ? other.family == .evm && account.address.lowercased() == target
                : other.id == chain.id && Address.canonicalRecipient(account.address, chain: chain) == target
            if same { out.insert(account.address) }
        }
        return out
    }

    /// Terminada uma conferencia de outra carteira (a primeira do envelope, a Tron, a TON, a releitura de uma rede), a rodada do
    /// dia da escolhida volta: ela desiste com outra conferencia no ar, e nada mais a armava (rodada 7 da auditoria 8).
    private func checkEnded(_ id: UUID) {
        if metadata.selectedWalletID != id { scheduleControlChecks() }
    }

    /// Outra chave, conta ou contrato no controle das outras contas de uma carteira (`ForeignControlCheck`; auditoria 8,
    /// 14/11/2026): rede por rede, a marca entra com dois operadores de acordo e so sai com todos os que respondem vendo a conta
    /// limpa, e pelo menos tres. A Tron fica com `checkTronControl`. `chains`: so estas redes, como o Receber confere a dele.
    @discardableResult
    /// Devolve se a conferencia foi ate o fim (a cancelada pela pausa nao conta: o Receber e a ponte nao a tomam por feita,
    /// rodada 4 da auditoria 8).
    func checkForeignControl(_ id: UUID, chains: Set<String>? = nil) -> Task<Bool, Never> {
        #if DEBUG
        // `-sem-outra-chave`: a carteira de teste, lida e limpa em todas as redes, sem perguntar a rede.
        if debugCleanDemoControl(id) {
            if chains == nil { firstChecks.remove(id) }
            return Task { true }
        }
        #endif
        if chains == nil, let running = foreignChecks[id] { return running }
        // A fria tambem: o aparelho guarda a chave, mas a conta na rede pode ter outra chave, conta ou contrato no controle.
        guard let wallet = metadata.wallets.first(where: { $0.id == id }), wallet.signs else {
            firstChecks.remove(id)
            return Task { true }
        }
        // So as redes ligadas nos Ajustes: as desligadas nao sao consultadas por nada (rodada 1 da auditoria 8).
        let disabled = metadata.settings.disabledChainIDs
        let accounts = wallet.accounts.filter {
            $0.chainID != Chain.tron.id && !disabled.contains($0.chainID) && (chains?.contains($0.chainID) ?? true)
        }
        // A de algumas redes (o Receber, a ponte) tambem uma por vez: abrir de novo enquanto a primeira nao volta nao pergunta
        // de novo a todos os operadores (rodada 3 da auditoria 8). Com o endereco na chave: a releitura da W5 nao reaproveita a
        // do Receber da TON aberto com a V4R2 (rodada 8).
        let chainKey = chains.map { _ in "\(id.uuidString)|" + accounts.map { "\($0.chainID):\($0.address)" }.sorted().joined(separator: ",") }
        if let chainKey, let running = chainChecks[chainKey] { return running }
        // Sem conta para ler, a completa segue mesmo assim: a data do dia entra com a Tron lida (a carteira so com a Tron, que
        // antes era relida a cada destravar; rodada 8).
        guard !accounts.isEmpty || chains == nil else { return Task { true } }
        let start = wallet.foreignControl
        let marked = Set((start ?? [:]).keys)
        let check = Task { @MainActor [weak self] in
            // A tela das palavras deixa a rede em silencio: a conferencia espera ela fechar (rodada 7 da auditoria 8).
            await HTTPClient.shared.whenAudible()
            guard !Task.isCancelled else { return false }
            let verdicts = await ForeignControlCheck.check(accounts, marked: marked)
            guard let self, !Task.isCancelled else { return false }
            // A copia de um endereco com outra chave sai ja, sem esperar o destravar: o app pode estar travado na frente (rodada
            // 12). Numa EVM o endereco e o mesmo em todas.
            Pasteboard.withdrawReceive(ifAmong: Set(accounts.compactMap { account -> String? in
                if case .foreign = verdicts[account.chainID] { return account.address }
                return nil
            }))
            // A marca e as redes lidas entram ja; so a data do dia espera a Tron, embaixo (rodada 8: a marca achada esperava a
            // Tron lenta, e o Copiar endereco seguia mostrando a rede marcada).
            self.whenUnlocked { session in
                guard let index = session.metadata.wallets.firstIndex(where: { $0.id == id }) else { return }
                let marks = ForeignControlCheck.apply(verdicts, to: session.metadata.wallets[index].foreignControl, startingFrom: start)
                var changed = marks != session.metadata.wallets[index].foreignControl
                session.metadata.wallets[index].foreignControl = marks
                // As redes que responderam de verdade contam como lidas, uma por uma (rodada 6 da auditoria 8), e so pelo endereco
                // que a carteira ainda tem: a TON trocada para a W5 no meio nao conta pela leitura da V4R2 (rodada 7).
                let current = session.metadata.wallets[index]
                let read = Set(verdicts.compactMap { chainID, verdict -> String? in
                    guard verdict != .unknown,
                          accounts.first(where: { $0.chainID == chainID })?.address == current.accounts.first(where: { $0.chainID == chainID })?.address
                    else { return nil }
                    return chainID
                })
                if !read.isSubset(of: session.metadata.wallets[index].foreignControlRead ?? []) {
                    session.metadata.wallets[index].foreignControlRead = (session.metadata.wallets[index].foreignControlRead ?? []).union(read)
                    changed = true
                }
                if changed { try? session.persist() }
                session.withdrawBlockedCopy(id)
            }
            // A data do dia tambem espera a Tron, quando ela tem o que ler: lida com dois de acordo nesta rodada. Sem isso, a
            // carteira so com Bitcoin e Tron ganhava a data com a Tron sem resposta, e ficava 24 h sem reler (rodada 7). A Tron
            // que corre junto (a do `addWallet`) e esperada, com esta ainda na lista: travar, pausar e apagar tudo a cancelam
            // tambem na espera, e as contas da com passphrase nao ficam para depois do destravar (rodada 8).
            if chains == nil, let tron = self.tronChecks[id] { _ = await tron.value }
            guard !Task.isCancelled else { return false }
            if chains == nil {
                self.foreignChecks[id] = nil
                self.firstChecks.remove(id)
            }
            if let chainKey { self.chainChecks[chainKey] = nil }
            // Terminada a primeira (a do envelope, que pausou a escolhida), a rodada do dia da escolhida volta (rodada 5), e
            // tambem depois de qualquer outra de outra carteira (rodada 7).
            self.checkEnded(id)
            let tronOwed = !disabled.contains(Chain.tron.id) && wallet.account(.tron) != nil
            let tronRead = self.tronReadAt[id].map { Date.now.timeIntervalSince($0) < 600 } ?? false
            // Sem resposta nenhuma (sem rede), a conferencia do dia fica para o proximo destravar. Sem conta com leitura (so o
            // Bitcoin, a Sui ou a Cardano ligadas), conta como feita, e a rodada nao volta a cada destravar (rodada 6).
            let answered = (verdicts.values.contains { $0 != .unknown }
                || !accounts.contains { Chain.find($0.chainID).map(ForeignControlCheck.reads) ?? false })
                && (!tronOwed || tronRead)
            if chains == nil, answered {
                // So com as mesmas contas lidas: a TON trocada para a W5 no meio (a da importacao, que corre junto) tirou a data, e
                // esta conferencia leu a V4R2; gravar a data por cima deixava a W5 24 h sem leitura (rodada 9 da auditoria 8).
                let read = Set(accounts.map { "\($0.chainID):\($0.address)" })
                self.whenUnlocked { session in
                    guard let index = session.metadata.wallets.firstIndex(where: { $0.id == id }) else { return }
                    let now = Set(session.metadata.wallets[index].accounts
                        .filter { $0.chainID != Chain.tron.id && !disabled.contains($0.chainID) }
                        .map { "\($0.chainID):\($0.address)" })
                    guard now == read else { return }
                    session.metadata.wallets[index].foreignControlCheckedAt = .now
                    try? session.persist()
                }
            }
            return true
        }
        if chains == nil { foreignChecks[id] = check }
        if let chainKey { chainChecks[chainKey] = check }
        return check
    }

    private var chainChecks: [String: Task<Bool, Never>] = [:]

    /// A carteira TON na W5 (`TONDiscovery`; auditoria 8, 14/11/2026): uma vez por carteira, depois de gravar ou abrir, e no
    /// destravar para a que ja estava aqui. A conta da V4R2 sem movimento troca pela W5 da mesma chave que teve; o saldo
    /// guardado da TON sai, e a leitura seguinte traz o da W5. Sem resposta, a proxima vez pergunta de novo.
    func checkTONVersion(_ id: UUID) -> Task<Void, Never> {
        // Uma por carteira: abrir, gravar e o destravar chamavam juntas, e a TON era perguntada duas ou tres vezes (rodada 2).
        if let running = tonChecks[id] { return running }
        guard let wallet = metadata.wallets.first(where: { $0.id == id }), wallet.signs, wallet.tonVersionChecked != true,
              !metadata.settings.disabledChainIDs.contains(Chain.ton.id), let ton = wallet.account(.ton) else { return Task {} }
        let check = Task { @MainActor [weak self] in
            // A tela das palavras deixa a rede em silencio: a conferencia espera ela fechar (rodada 7 da auditoria 8).
            await HTTPClient.shared.whenAudible()
            guard !Task.isCancelled else { return }
            let answer = await TONDiscovery.check(ton)
            guard let self, !Task.isCancelled else { return }
            self.tonChecks[id] = nil
            self.checkEnded(id)
            guard answer != .unknown else { return }
            // A conta TON que muda de endereco e conferida de novo: a marca era a do endereco da V4R2 (rodada 1 da auditoria 8).
            defer { if case .switchTo = answer { self.checkForeignControl(id, chains: [Chain.ton.id]) } }
            // A copia da V4R2 sai ja, mesmo travado (rodada 12).
            if case .switchTo = answer { Pasteboard.withdrawReceive(ifAmong: [ton.address]) }
            self.whenUnlocked { session in
                guard let index = session.metadata.wallets.firstIndex(where: { $0.id == id }) else { return }
                if case .switchTo(let better) = answer,
                   let account = session.metadata.wallets[index].accounts.firstIndex(where: { $0.chainID == Chain.ton.id && $0.address == ton.address }) {
                    session.metadata.wallets[index].accounts[account] = better
                    session.metadata.balanceCache[id]?[Chain.ton.id] = nil
                    // A W5 ainda nao foi lida: a TON volta a contar so depois da releitura dela (rodada 7 da auditoria 8). E a data
                    // do dia sai: se a releitura nao ler (travada, ou sem resposta), a proxima rodada le tudo (rodada 8).
                    session.metadata.wallets[index].foreignControlRead?.remove(Chain.ton.id)
                    session.metadata.wallets[index].foreignControlCheckedAt = nil
                }
                session.metadata.wallets[index].tonVersionChecked = true
                try? session.persist()
                if case .switchTo = answer { session.withdrawBlockedCopy(id, also: [ton.address]) }
            }
        }
        tonChecks[id] = check
        return check
    }

    private var tonChecks: [UUID: Task<Void, Never>] = [:]

    /// A carteira com passphrase vai abrir: a rodada do dia para, para as duas nao serem consultadas juntas, do mesmo IP (rodada 1
    /// da auditoria 8).
    /// `hidden`: quem abre e uma carteira com passphrase (ou a previa de uma), e entao nada e poupado. Sem dizer, vale a de
    /// `keeping`; sem `keeping`, nada e poupado (rodada 5 da auditoria 8). Auditoria de 17/12/2026, M-1 (varredura): "silenciosa"
    /// e a regra inteira (`silentWallet`: com passphrase, quente ou fria, e toda fria), e nao so a passphrase da quente; antes, a
    /// primeira conferencia de uma recem-importada seguia com a fria aberta, e a de uma fria seguia com uma comum aberta.
    func pauseControlChecks(keeping: UUID? = nil, hidden: Bool? = nil) {
        let hiding = hidden ?? keeping.flatMap { id in metadata.wallets.first { $0.id == id }?.silentWallet } ?? true
        controlSweep?.cancel()
        controlSweep = nil
        sweptWallet = nil
        // E toda consulta de outra carteira no ar, e nao so a da rodada: a importacao, o Receber e a ponte disparam as suas, e
        // seguiam junto com a da carteira que abriu, do mesmo IP (rodadas 2 e 3 da auditoria 8).
        let running = Set(tronChecks.keys).union(foreignChecks.keys).union(tonChecks.keys)
            .union(chainChecks.keys.compactMap { UUID(uuidString: String($0.prefix { $0 != "|" })) })
        for id in running where id != keeping {
            // A primeira conferencia da recem-importada (a disparada ao gravar) segue, salvo quando quem abre tem passphrase:
            // a de base nao sai junto com ela (rodadas 4 e 5 da auditoria 8).
            if !hiding, firstChecks.contains(id), metadata.wallets.first(where: { $0.id == id })?.silentWallet == false { continue }
            cancelControlChecks(of: id)
        }
    }

    /// As carteiras cuja primeira conferencia, disparada ao gravar, ainda esta no ar (so na memoria).
    private var firstChecks: Set<UUID> = []

    /// As consultas de outra chave e da TON de uma carteira, canceladas e fora das listas.
    private func cancelControlChecks(of id: UUID) {
        firstChecks.remove(id)
        tronChecks.removeValue(forKey: id)?.cancel()
        foreignChecks.removeValue(forKey: id)?.cancel()
        tonChecks.removeValue(forKey: id)?.cancel()
        for key in chainChecks.keys where key.hasPrefix(id.uuidString + "|") { chainChecks.removeValue(forKey: key)?.cancel() }
    }

    /// A carteira da rodada do dia em andamento, e a vez dela: so a rodada que ainda e a atual se apaga no fim.
    private var sweptWallet: UUID?
    private var sweepGeneration = 0

    /// Uma vez por dia, ao destravar ou ao escolher a carteira: so a carteira em uso, e so as redes ligadas, como o saldo e a
    /// atividade (docs/seguranca.md: so a carteira aberta e consultada). Antes, todas as carteiras, uma atras da outra, do mesmo
    /// IP: o operador ligava uma a outra numa rodada so (rodada 1 da auditoria 8). Comeca depois de um tempo sorteado, de 30 s a
    /// 5 min, para nao cair junto do destravar. A carteira com passphrase so e conferida quando abre.
    /// A rodada do dia de volta, depois de uma pausa que nao trocou a escolhida (a previa da importacao fechou; rodada 5).
    func resumeControlChecks() {
        previewOpen = false
        scheduleControlChecks()
    }

    /// A rodada do dia de volta depois de uma pausa da tela da passphrase (o PIN cancelado, a recusa), sem soltar a previa: na
    /// importacao com a passphrase depois, quem solta e a tela de importar ao sumir (rodada 9 da auditoria 8).
    func rescheduleControlChecks() {
        scheduleControlChecks()
    }

    /// A previa da importacao abriu: a rodada do dia da escolhida para e nao volta enquanto ela estiver aberta (rodada 6 da
    /// auditoria 8). `hidden`: a previa e de uma carteira com passphrase.
    func beginPreview(hidden: Bool) {
        previewOpen = true
        pauseControlChecks(hidden: hidden)
    }

    /// Uma previa da importacao aberta, consultando a importada: a rodada do dia nao sai junto.
    private var previewOpen = false

    private func scheduleControlChecks() {
        // A com passphrase so quando ainda nao terminou a primeira (travou no meio dela; rodada 4 da auditoria 8).
        guard controlSweep == nil, !previewOpen, let id = metadata.selectedWalletID,
              let wallet = metadata.wallets.first(where: { $0.id == id }), wallet.signs,
              !wallet.passphraseWallet || wallet.foreignControlCheckedAt == nil,
              wallet.foreignControlCheckedAt.map({ Date.now.timeIntervalSince($0) > ForeignControlCheck.interval }) ?? true
        else { return }
        let delay = ForeignControlCheck.checkDelay()
        sweepGeneration &+= 1
        let generation = sweepGeneration
        sweptWallet = id
        controlSweep = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            // A rodada cancelada nao apaga a nova (rodada 2 da auditoria 8).
            defer {
                if self.sweepGeneration == generation {
                    self.controlSweep = nil
                    self.sweptWallet = nil
                }
            }
            // Antes de cada passo: pausada, travada ou com outra carteira escolhida, para. Na saida, tambem com a conferencia de
            // outra carteira no ar (a primeira do envelope, a da previa), e so se ainda for a hora: a conferencia logo depois de
            // gravar ja leu a escolhida (rodada 6 da auditoria 8).
            // Com a rede em silencio (a tela das palavras aberta), a rodada desiste em vez de esperar: a espera saia junto da
            // carteira com passphrase que abre logo depois (rodada 8).
            let current = { !Task.isCancelled && self.phase == .unlocked && self.metadata.selectedWalletID == id && !HTTPClient.shared.isQuiet }
            let due = { self.metadata.wallets.first { $0.id == id }?.foreignControlCheckedAt.map { Date.now.timeIntervalSince($0) > ForeignControlCheck.interval } ?? true }
            guard current(), due(), !self.previewOpen, !self.othersChecking(id) else { return }
            // De ou para uma silenciosa, o primeiro pedido da rodada espera o intervalo da troca (`WalletSwitchGap`); a troca
            // no meio da espera cancela a rodada (`pauseControlChecks`), e nada sai.
            guard let wallet = self.metadata.wallets.first(where: { $0.id == id }),
                  let pass = await WalletSwitchGap.shared.clear(for: wallet, stillWanted: { current() && !self.previewOpen && !self.othersChecking(id) })
            else { return }
            defer { WalletSwitchGap.shared.ended(pass) }
            _ = await self.checkTronControl(id).value
            guard current() else { return }
            _ = await self.checkForeignControl(id).value
            guard current() else { return }
            await self.checkTONVersion(id).value
        }
    }

    /// Alguma conferencia de outra carteira no ar.
    private func othersChecking(_ id: UUID) -> Bool {
        let prefix = id.uuidString + "|"
        return tronChecks.keys.contains { $0 != id } || foreignChecks.keys.contains { $0 != id }
            || tonChecks.keys.contains { $0 != id } || chainChecks.keys.contains { !$0.hasPrefix(prefix) }
    }

    /// A ultima carteira saiu e o cofre nao confirmou o apagar tudo: no proximo destravar, com a lista ainda vazia, o app tenta
    /// de novo. So na memoria, como o `apagarAoDestravar` do Android.
    private var eraseOnUnlock = false

    /// Apaga tudo deste aparelho. O cofre primeiro, conferido (`RootKeyVault.wipeAll`): se ele nao confirmar (um `rk.*` que nao
    /// saiu), a fase, os metadados e as preferencias nao mudam, e quem chama mostra o erro; so os arquivos do segundo plano,
    /// que mostram enderecos e saldos fora do cofre, saem assim mesmo. Antes, o
    /// app ia para o comeco com o cofre ainda la, e o cadastro de PIN recusava para sempre (revisoes da rodada 2, 30/11/2026).
    /// Devolve se apagou.
    @discardableResult
    func eraseEverything() -> Bool {
        // A copia da passphrase da folga e a folha aberta saem antes de tudo, tambem quando o cofre nao confirma o apagar
        // (auditoria da folga, L1). Repetidas abaixo no apagar confirmado, sem efeito a mais.
        PassphraseGate.shared.cancel()
        PassphraseGate.shared.clearGrace()
        // As referencias dos cancelamentos da 1inch so moram na memoria do processo (dado publico, mas da carteira).
        OneInchCancelMemory.forgetAll()
        // Quais moedas o dono abriu nao sobrevivem ao apagar, confirmado ou nao (auditoria de 17/12/2026, B-I1).
        Task { await MarketService.shared.eraseCaches() }
        guard KeyServices.root.wipeAll() else {
            // O dono pediu para apagar: o que vive fora do cofre e mostra enderecos e saldos (os arquivos do segundo plano,
            // o widget, os avisos na tela) sai mesmo sem a confirmacao, e as consultas com o app fechado param (pentest
            // final, 30/11/2026). A fase, os metadados e as preferencias ficam como estavam, para a tentativa seguinte: a
            // escolha de quem desligou os alertas de preco continua valendo, e o padrao nao religa nada sozinho.
            Self.eraseBackgroundFiles()
            Task {
                await ReceiptWatchCenter.shared.disable()
                await LimitOrderWatch.shared.erase()
                await PriceAlertCenter.shared.erase()
                // Uma conferencia em voo pode ter regravado um arquivo antes de o ator dela zerar: de novo, com os atores
                // ja vazios. E o pareamento da Escalibur Cold, que o apagar acima tirou so da memoria, e lido de novo do
                // chaveiro, que continua la.
                Self.eraseBackgroundFiles()
                await ColdPairings.shared.refresh()
            }
            return false
        }
        eraseOnUnlock = false
        lockEpoch &+= 1
        ColdLockout.cancelAll()
        // Nada da carteira de antes fica, nem o endereco copiado (rodada 12 da auditoria 8).
        Pasteboard.withdrawReceive(ifAmong: nil)
        PassphraseGate.shared.cancel()
        PassphraseGate.shared.clearGrace()
        NotificationCenter.default.post(name: Self.didLock, object: nil)
        afterUnlock = []
        // A conferencia da Tron em voo para, e nada dela grava depois (revisao, 08/11/2026); a das outras redes tambem.
        tronChecks.values.forEach { $0.cancel() }
        tronChecks = [:]
        foreignChecks.values.forEach { $0.cancel() }
        foreignChecks = [:]
        tonChecks.values.forEach { $0.cancel() }
        tonChecks = [:]
        chainChecks.values.forEach { $0.cancel() }
        chainChecks = [:]
        controlSweep?.cancel()
        controlSweep = nil
        sweptWallet = nil
        firstChecks = []
        previewOpen = false
        tronReadAt = [:]
        importedPassphraseWallets = []
        MetadataStore.deleteFile()
        Self.eraseBackgroundFiles()
        Preferences.receiptWatchChosen = false
        Preferences.receiptOfferSeen = false
        Preferences.priceAlertsChosen = false
        // Os atores zeram o que tinham em memoria; os arquivos ja sairam acima.
        Task {
            await ReceiptWatchCenter.shared.disable()
            await LimitOrderWatch.shared.erase()
            await PriceAlertCenter.shared.erase()
        }
        indexKey = nil
        metadata = Metadata()
        coldTrail = ColdSessionTrail()
        persistedSelection = nil
        forgetMemory(erasing: true)
        // O comeco espera atras de um fundo vazio ate as telas de cima da carteira sairem (`OnboardingGate`): a confirmacao
        // de remover fechando, a folha das carteiras, a folha do Face ID com o app inativo. Antes, a raiz trocava para o
        // comeco com tudo isso na tela, e ele aparecia montado em parte da tela por alguns segundos (iPhone do dono,
        // 29/11/2026). Na mesma mudanca da fase: a raiz nunca desenha o comeco antes da espera.
        onboardingHeld = true
        phase = .onboarding
        // O modo calculadora sai com tudo (a marca foi no `wipeAll`) e o icone da Escalibur volta. A troca do icone vem
        // depois de o comeco aparecer na tela inteira: o aviso do iPhone deixa o app inativo, e nada fica pela metade por
        // baixo dele.
        calculatorMode = false
        syncCalculatorHold()
        onboardingGate?.cancel()
        onboardingGate = Task { @MainActor [weak self] in
            if await AppReadiness.waitForClearScreen() == .cancelled { return }
            if let self {
                withAnimation(Motion.fade) { self.onboardingHeld = false }
            }
            try? await CalculatorMode.setIcon(nil)
        }
        return true
    }

    /// O comeco que o apagar trouxe, ainda atras do fundo vazio: a raiz so desenha `OnboardingFlow` sem ele.
    private(set) var onboardingHeld = false
    /// A espera da tela livre do ultimo apagar; um apagar novo cancela a de antes e faz a propria.
    @ObservationIgnored private var onboardingGate: Task<Void, Never>?

    func persist(replacing: Bool = false) throws {
        // Travado no meio de uma operacao: gravar nada em silencio fazia ela parecer feita
        // (auditoria 6, A6-05).
        guard let indexKey else { throw WalletError.locked }
        if let selected = metadata.selectedWalletID, !coldIDsSeen.contains(selected) { persistedSelection = selected }
        // A fria da sessao nunca vai para o disco (decisao do dono, 29/11/2026): nem ela, nem nada dela.
        let persistable = metadata.persistable(coldIDs: coldIDsSeen, trail: coldTrail, fallbackSelection: persistedSelection)
        #if DEBUG
        // `-sem-outra-chave`: a carteira de teste limpa so na memoria; no disco, as marcas dela como estavam.
        let stored = debugStoredDemoControl(persistable)
        #else
        let stored = persistable
        #endif
        try MetadataStore.save(stored, key: indexKey, replacing: replacing)
    }

    #if DEBUG
    /// O que `-sem-outra-chave` tirou da carteira de teste so na memoria: as marcas que ela tinha (as do disco, ou uma que entrou
    /// depois nesta sessao) e as redes que ela passou a ter como lidas. O `persist` grava a carteira como ela estaria sem isto.
    private struct DemoStoredControl {
        var tron: Bool?
        var marks: [String: ForeignControl]?
        var addedRead: Set<String> = []
    }

    @ObservationIgnored private var demoStoredControl: [UUID: DemoStoredControl] = [:]

    /// `-sem-outra-chave` (so com `-demo`, `DebugDemo.foreignControlClean`): a carteira de teste fica sem marca e lida em todas as
    /// redes, so na memoria. Devolve se era ela; qualquer outra carteira passa intacta, e as conferencias dela seguem.
    @discardableResult
    private func debugCleanDemoControl(_ id: UUID) -> Bool {
        guard DebugDemo.foreignControlClean, let index = metadata.wallets.firstIndex(where: { $0.id == id }),
              DebugDemo.isDemoWallet(metadata.wallets[index]) else { return false }
        let wallet = metadata.wallets[index]
        var stored = demoStoredControl[id] ?? DemoStoredControl()
        if let tron = wallet.tronForeignControl {
            stored.tron = tron
            metadata.wallets[index].tronForeignControl = nil
        }
        if let marks = wallet.foreignControl {
            stored.marks = marks
            metadata.wallets[index].foreignControl = nil
        }
        let read = wallet.foreignControlRead ?? []
        let missing = Set(wallet.accounts.map(\.chainID)).subtracting(read)
        if !missing.isEmpty {
            stored.addedRead.formUnion(missing)
            metadata.wallets[index].foreignControlRead = read.union(missing)
        }
        demoStoredControl[id] = stored
        return true
    }

    /// Os metadados que vao para o disco com a carteira de teste como ela estaria sem `-sem-outra-chave`.
    private func debugStoredDemoControl(_ metadata: Metadata) -> Metadata {
        var stored = metadata
        for (id, control) in demoStoredControl {
            guard let index = stored.wallets.firstIndex(where: { $0.id == id }) else { continue }
            stored.wallets[index].tronForeignControl = control.tron
            stored.wallets[index].foreignControl = control.marks
            if let read = stored.wallets[index].foreignControlRead, !control.addedRead.isEmpty {
                let rest = read.subtracting(control.addedRead)
                stored.wallets[index].foreignControlRead = rest.isEmpty ? nil : rest
            }
        }
        return stored
    }
    #endif

    // MARK: Sessao da Escalibur Cold

    #if DEBUG
    /// So para os testes do app: destravado com uma chave de teste e estes metadados, sem o cofre.
    func openForTesting(key: SymmetricKey, metadata: Metadata) {
        self.metadata = metadata
        indexKey = key
        persistedSelection = metadata.selectedWalletID
        phase = .unlocked
        unlockedAt = PINPolicy.uptime
    }

    /// So para os testes do app: o app foi para o fundo `seconds` atras, no relogio monotono.
    func backgroundedForTesting(secondsAgo seconds: TimeInterval) {
        backgroundedAt = PINPolicy.uptime - seconds
    }
    #endif

    /// As frias que abriram nesta abertura do app, ainda na lista ou ja fora dela. So na memoria: uma leitura ou um envio
    /// que termina depois de travar grava pelo id da fria, e a gravacao tira o que vier com ele.
    private(set) var coldIDsSeen: Set<UUID> = []
    /// O que a sessao da fria acrescentou aos enderecos de envio e aos tokens usados (`ColdSessionTrail`).
    private var coldTrail = ColdSessionTrail()
    /// A ultima carteira escolhida que vai para o disco: com a fria escolhida, a gravada continua sendo esta.
    private var persistedSelection: UUID?

    /// O ultimo destravar com o PIN ou o Face ID, no relogio monotono. So na memoria; travar zera.
    private var unlockedAt: TimeInterval?

    /// Destravado com o PIN ou o Face ID ha no maximo `seconds`: abrir a sessao da fria logo depois (o link com o app
    /// travado) nao pede a presenca de novo (decisao do dono, 29/11/2026).
    func unlockedRecently(within seconds: TimeInterval) -> Bool {
        guard sessionOpen, let unlockedAt else { return false }
        let elapsed = PINPolicy.uptime - unlockedAt
        return elapsed >= 0 && elapsed <= seconds
    }

    /// Destravado, com a chave dos metadados na memoria.
    var sessionOpen: Bool { phase == .unlocked && indexKey != nil }

    /// A carteira fria da sessao aberta agora (a primeira, se o dono abriu mais de uma).
    var coldSession: WalletMeta? { metadata.wallets.first(where: \.isCold) }

    /// A fria entra na sessao (`addColdWallet`): so na memoria, com um id que nunca vai para o disco.
    func noteColdSession(_ id: UUID) { coldIDsSeen.insert(id) }

    /// Um envio que a rede aceitou: o destino entra nos enderecos de envio (o aviso de primeiro envio e o de endereco
    /// parecido). O da fria fica so na memoria da sessao.
    func noteSent(_ address: String, chainID: String, wallet: UUID) {
        var sent = metadata.sentTo[chainID] ?? []
        let fresh = !sent.contains(address)
        if fresh { sent.append(address) }
        metadata.sentTo[chainID] = sent
        if coldIDsSeen.contains(wallet) {
            if fresh { coldTrail.sentTo[chainID, default: []].insert(address) }
        } else {
            // Uma carteira gravada enviou para o mesmo endereco: ele fica.
            coldTrail.sentTo[chainID]?.remove(address)
        }
    }

    /// Esta carteira mandou (ou vai mandar agora) uma ordem limite a 1inch nesta rede: a lista de ordens passa a perguntar a
    /// ela (`WalletMeta.oneInchChains`). A da fria fica so na memoria: a gravacao tira a carteira fria inteira.
    func noteOneInchUsed(wallet: UUID, chain: Chain) {
        guard let index = metadata.wallets.firstIndex(where: { $0.id == wallet }) else { return }
        var chains = metadata.wallets[index].oneInchChains ?? []
        guard chains.insert(chain.id).inserted else { return }
        metadata.wallets[index].oneInchChains = chains
        try? persist()
    }

    /// Os tokens fora da lista que entraram em `tradedAssets` por uma ordem da fria ficam so na memoria da sessao. E a
    /// carteira que usou leva os ids no mapa por carteira (`TradedByWallet`): so eles contam no total dela (revisao de
    /// 08/12/2026). O da fria fica so na sessao (`Metadata.persistable`).
    func noteTraded(_ ids: [String], wallet: UUID?) {
        if let wallet, metadata.wallets.contains(where: { $0.id == wallet }) {
            _ = metadata.migrateTradedByWallet()
            metadata.tradedByWallet = TradedByWallet.adding(ids, wallet: wallet, to: metadata.tradedByWallet)
        }
        guard let wallet, coldIDsSeen.contains(wallet) else {
            coldTrail.tradedAssetIDs.subtract(ids)
            return
        }
        coldTrail.tradedAssetIDs.formUnion(ids)
    }

    /// Quantos tokens a lista `tradedAssets` guarda, com nome, casas e logo para as ordens abertas. O total nao depende dela
    /// (o mapa por carteira nao tem teto): o corte so tira o nome de um token antigo de uma ordem que ja terminou.
    static let tradedDescriptorLimit = 1_000

    /// A troca ou ordem de `wallet` usou estes ativos: os fora da lista entram na lista com nome, casas e logo, e no mapa da
    /// carteira (`TradedByWallet`), com todos os ids, mesmo os que outra carteira ja tinha usado. O da fria fica so na sessao.
    /// A porta unica para `TradedAssets.remember` (OpenOrdersView) chamar.
    func rememberTraded(_ assets: [Asset], wallet: UUID?) {
        let unlisted = assets.filter { $0.origin != nil }
        guard !unlisted.isEmpty else { return }
        var list = metadata.tradedAssets ?? []
        let fresh = unlisted.filter { asset in !list.contains(where: { $0.id == asset.id }) }
        let cold = wallet.map { coldIDsSeen.contains($0) } == true
        if let wallet, metadata.wallets.contains(where: { $0.id == wallet }) {
            _ = metadata.migrateTradedByWallet()
            metadata.tradedByWallet = TradedByWallet.adding(unlisted.map(\.id), wallet: wallet, to: metadata.tradedByWallet)
        }
        // O rastro da fria: so o que ela trouxe para a lista sai do disco; o que uma carteira gravada usou fica.
        if cold { coldTrail.tradedAssetIDs.formUnion(fresh.map(\.id)) } else { coldTrail.tradedAssetIDs.subtract(unlisted.map(\.id)) }
        for asset in fresh { list.insert(asset, at: 0) }
        metadata.tradedAssets = Array(list.prefix(Self.tradedDescriptorLimit))
        try? persist()
    }

    /// Os tokens trocados pela fria, refeitos so na memoria (08/12/2026). A atividade da fria nunca vai para o disco (decisao
    /// do dono, 29/11/2026), e o que ela trocou sumia do total ao reabrir. Volta pelo que a sessao ja le, sem gravar nada:
    /// - os ativos fora da lista das ordens abertas dela na CoW e na 1inch (`orderAssets`);
    /// - os tokens fora da lista que ela tem com saldo e que a carteira ja conhece como trocados nesta abertura do app (a
    ///   lista de trocados, que a quente grava) (`heldUnlisted`).
    /// O que nao volta: a troca imediata antiga de um token que so a fria usou e que nao tem ordem aberta (nenhuma leitura
    /// sem historico gravado o mostra); esse token aparece fora do total ate a fria trocar de novo. Devolve se mudou.
    @discardableResult
    func rebuildColdTraded(wallet: UUID, orderAssets: [Asset], heldUnlisted: [Asset]) -> Bool {
        guard coldIDsSeen.contains(wallet) || metadata.wallets.first(where: { $0.id == wallet })?.isCold == true else { return false }
        // B7 (revisao final de 08/12/2026): so o que a propria fria trocou nesta sessao (o rastro dela), nunca a lista do app inteiro.
        let known = coldTrail.tradedAssetIDs
        let counted = metadata.tradedIDs(for: wallet)
        var seen = Set<String>()
        let missing = (orderAssets + heldUnlisted.filter { known.contains($0.id) }).filter { asset in
            asset.origin != nil && !counted.contains(asset.id) && seen.insert(asset.id).inserted
        }
        guard !missing.isEmpty else { return false }
        rememberTraded(missing, wallet: wallet)
        return true
    }

    /// "Fechar a sessao" nos ajustes da fria: a carteira fria sai da lista e da memoria, com o que era dela. A credencial
    /// fica: encostar de novo abre outra sessao. Nada muda na Escalibur Cold.
    func endColdSession() {
        let cold = metadata.wallets.filter(\.isCold)
        guard !cold.isEmpty else { return }
        let ids = Set(cold.map(\.id))
        ColdLockout.cancelAll()
        for wallet in cold {
            Pasteboard.withdrawReceive(ifAmong: Set(wallet.accounts.map(\.address)))
            cancelControlChecks(of: wallet.id)
            ColdToSignStore.shared.removeAll(walletID: wallet.id)
            Task { try? await ColdServices.tapLog.removeAll(walletID: wallet.id) }
        }
        if let swept = sweptWallet, ids.contains(swept) {
            controlSweep?.cancel()
            controlSweep = nil
            sweptWallet = nil
        }
        metadata = metadata.persistable(coldIDs: ids, trail: coldTrail, fallbackSelection: persistedSelection)
        // L3: com menos de duas carteiras, o modo sai e a marca tambem.
        if metadata.wallets.count < 2 { leaveAllWallets() }
        coldTrail = ColdSessionTrail()
        for id in ids { forgetMemory(id) }
        pauseControlChecks(keeping: metadata.selectedWalletID)
        try? persist()
        scheduleControlChecks()
    }

    /// A fria que uma versao anterior gravou nos metadados (antes de 29/11/2026) sai da lista na primeira abertura depois de
    /// atualizar, com tudo o que era dela: os saldos, o historico, as ordens, as pontes, os avisos e a copia de um endereco.
    /// A credencial de reconexao fica no chaveiro: encostar abre a sessao. Os arquivos da fria saem em `ColdServices.keyChanged`.
    func migrateSavedColdWallets() {
        let saved = metadata.wallets.filter(\.isCold)
        guard !saved.isEmpty else { return }
        let ids = Set(saved.map(\.id))
        let owners = Set(saved.flatMap(Self.evmOwners)).subtracting(metadata.wallets.filter { !ids.contains($0.id) }.flatMap(Self.evmOwners))
        let orders = Set((metadata.signedOrders ?? []).filter { ids.contains($0.walletID) }.map(\.id))
        let renewals = (metadata.limitRenewals ?? []).filter { ids.contains($0.walletID) }.map(\.orderID)
        for wallet in saved { Pasteboard.withdrawReceive(ifAmong: Set(wallet.accounts.map(\.address))) }
        metadata = metadata.persistable(coldIDs: ids)
        persistedSelection = metadata.selectedWalletID
        try? persist()
        LimitRenewalCenter.forgetNotices(renewals)
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        Task { await LimitOrderWatch.shared.forget(owners: owners, ids: orders) }
    }
}

enum WalletError: LocalizedError {
    case alreadyImported(String)
    case notPhraseWallet
    case removeFailed
    /// A ultima carteira saiu, e o cofre nao confirmou o apagar tudo: o resto fica, e o app tenta de novo.
    case eraseIncomplete
    case locked
    case emptyPassphrase
    case passphraseBase
    /// A carteira que ja estava aqui quando o cofre abriu saiu no meio: nada foi gravado.
    case changedDuringSave
    /// A carteira que ia ser gravada nao e a da previa que o dono conferiu: nada foi gravado.
    case importChanged
    /// Super Security em "Bloquear as carteiras": nenhuma carteira com palavras entra.
    case lockPolicy

    static var lockPolicyMessage: String {
        String(localized: "Com Bloquear as carteiras ligado, carteira nova não entra. Troque essa opção do Super Security, adicione a carteira e volte para Bloquear as carteiras digitando as palavras de todas, inclusive a nova.")
    }

    var errorDescription: String? {
        switch self {
        case .alreadyImported(let name): return String(localized: "Esta carteira já está aqui, como \(name).")
        case .notPhraseWallet: return String(localized: "Esta carteira só acompanha um endereço. A passphrase precisa da senha de 12 ou 24 palavras.")
        case .removeFailed: return String(localized: "Não foi possível apagar a carteira deste iPhone agora. Ela continua aqui; tente de novo.")
        case .eraseIncomplete: return String(localized: "Não foi possível apagar tudo deste iPhone agora. Tente de novo.")
        case .locked: return String(localized: "O app travou antes de terminar. Destrave e tente de novo.")
        case .emptyPassphrase: return String(localized: "Digite a passphrase")
        case .passphraseBase: return String(localized: "Abra a carteira com passphrase a partir da carteira de sempre, a que não tem passphrase.")
        case .changedDuringSave: return String(localized: "As carteiras mudaram enquanto o cofre abria. Nada foi guardado; tente de novo.")
        case .importChanged: return String(localized: "A carteira mudou desde a conferência dos endereços. Nada foi guardado: comece de novo.")
        case .lockPolicy: return Self.lockPolicyMessage
        }
    }
}
