#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import EscaliburCore
@testable import EscaliburKeys

private func secure(_ text: String) -> SecureBytes {
    let bytes = SecureBytes(capacity: max(text.utf8.count, 1))
    bytes.replaceAll(with: Array(text.utf8))
    return bytes
}

private let fastKDF = KDFParameters(memoryKiB: 64 * 1024, passes: 2, lanes: 1)
private let pin = "482916"
private let ownerFace = Data([1, 2, 3])
private let phrase = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

/// O arquivo dos metadados do teste: so a lista das carteiras, em JSON, cifrada com a chave de indice.
private final class IndexFile: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    var failWriting = false
    var onWrite: (() -> Void)?
    var data: Data? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
    func write(_ data: Data) throws {
        lock.lock()
        if failWriting { lock.unlock(); throw CocoaError(.fileWriteUnknown) }
        stored = data
        let hook = onWrite
        lock.unlock()
        hook?()
    }

    /// O gravar dos metadados de cada app (`MetadataStore.save`): sob a mesma trava da troca, so por cima do arquivo que abre
    /// com a chave da sessao.
    func save(_ ids: [UUID], key: SymmetricKey) throws {
        lock.lock(); defer { lock.unlock() }
        stored = try IndexCipher.seal(try JSONEncoder().encode(ids), key: key, over: stored)
    }
}

/// Um aparelho com o cofre, duas carteiras (uma com a passphrase de uma versao anterior) e os metadados.
// `@unchecked Sendable`: o teste de concorrencia o usa de varias filas (o compilador do Android exige a marca).
private final class Device: @unchecked Sendable {
    let store = MemoryStore()
    let wrapper = SoftwareWrapper()
    let file = IndexFile()
    let wallets: WalletVault
    var vault: RootKeyVault
    let ids = [UUID(), UUID()]
    /// A entropia de cada carteira, para conferir byte a byte.
    let entropy: [UInt8]
    /// O registro de antes da purga, com a passphrase: a sobra fisica que a troca torna ilegivel.
    var leftover: Data?

    init(biometry: Bool = true, android: Bool = false, postQuantum: Bool = false) throws {
        wrapper.wrapAsksFace = android
        if postQuantum { wrapper.postQuantum = SoftwareKEM() }
        store.simulatesStorageKey = android
        wallets = WalletVault(store: store)
        vault = Self.makeVault(store: store, wrapper: wrapper, file: file, wallets: wallets)
        let rk = try vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        if biometry { try vault.enableBiometry(rk: rk, reason: "ligar") }
        let legacy = try WalletSecret.from(phrase: BIP39.canonical(phrase), language: .english, passphrase: secure("TREZOR"))
        entropy = legacy.entropy.withUnsafeBytes { Array($0) }
        let blob = try WalletVaultTests.legacyBlob(legacy, walletID: ids[0], rk: rk)
        try store.add(blob, account: WalletVault.account(ids[0]), protection: .standard, context: nil)
        leftover = blob
        try wallets.save(try WalletSecret.from(phrase: BIP39.canonical(phrase), language: .english), walletID: ids[1], rk: rk)
        file.data = try IndexCipher.seal(try JSONEncoder().encode(ids), key: IndexCipher.key(from: rk))
    }

    static func makeVault(store: MemoryStore, wrapper: SoftwareWrapper, file: IndexFile, wallets: WalletVault) -> RootKeyVault {
        let vault = RootKeyVault(store: store, wrapper: wrapper, pinParameters: fastKDF)
        vault.biometryAvailability = { .available }
        vault.hardenedBiometryStatus = { .ready }
        vault.hardenedDomainState = { ownerFace }
        vault.rotationData = RootKeyRotationData(
            wallets: wallets, readIndex: { file.data }, writeIndex: { try file.write($0) },
            walletIDs: { try? JSONDecoder().decode([UUID].self, from: $0) }
        )
        return vault
    }

    /// O processo reinicia: o cofre nasce de novo, so com o que esta gravado.
    func restart() { vault = Self.makeVault(store: store, wrapper: wrapper, file: file, wallets: wallets) }

    /// O destravar que limpa a passphrase antiga (o `unlockUpdates` do app).
    func purge(_ rk: SecureBytes) {
        _ = wallets.purgeListed(ids.map { PassphrasePurgeCandidate(id: $0, fingerprint: nil) }, rk: rk, saveMarks: { _ in true })
    }

    /// Tudo abre com `rk`: as duas carteiras, byte a byte, e os metadados.
    func everythingOpens(with rk: SecureBytes) -> Bool {
        for id in ids {
            guard let secret = try? wallets.open(walletID: id, rk: rk) else { return false }
            defer { secret.wipe() }
            guard secret.entropy.withUnsafeBytes({ Array($0) }) == entropy else { return false }
        }
        guard let sealed = file.data, let plain = try? IndexCipher.open(sealed, key: IndexCipher.key(from: rk)),
              (try? JSONDecoder().decode([UUID].self, from: plain)) == ids else { return false }
        return true
    }

    /// Nada abre com `rk`: nem as carteiras, nem os metadados.
    func nothingOpens(with rk: SecureBytes) -> Bool {
        if ids.contains(where: { wallets.opens(walletID: $0, rk: rk) }) { return false }
        if let sealed = file.data, (try? IndexCipher.open(sealed, key: IndexCipher.key(from: rk))) != nil { return false }
        return true
    }
}

private func bytes(_ secret: SecureBytes) -> [UInt8] { secret.withUnsafeBytes { Array($0) } }

/// O que as threads do teste devolvem, sob trava.
private final class Results: @unchecked Sendable {
    private let lock = NSLock()
    private var opened: [[UInt8]] = []
    func add(_ value: [UInt8]) { lock.lock(); opened.append(value); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return opened.count }
    var all: [[UInt8]] { lock.lock(); defer { lock.unlock() }; return opened }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// A sobra fisica de antes (o registro com a passphrase) abre com esta RK?
private func leftoverOpens(_ device: Device, with rk: SecureBytes) -> Bool {
    guard let leftover = device.leftover else { return false }
    let probe = MemoryStore()
    try? probe.add(leftover, account: WalletVault.account(device.ids[0]), protection: .standard, context: nil)
    return WalletVault(store: probe).opens(walletID: device.ids[0], rk: rk)
}

@Suite("Troca da RK depois da limpeza da passphrase antiga")
struct KeyRotationTests {
    @Test("Sem a marca, nada muda: a mesma RK, os mesmos bytes no chaveiro e nos metadados")
    func noMarkNoRotation() throws {
        let device = try Device()
        // Uma carteira sem passphrase antiga: a purga nao regrava nada, e nao ha marca.
        try device.store.delete(WalletVault.account(device.ids[0]))
        try device.wallets.save(try WalletSecret.from(phrase: BIP39.canonical(phrase), language: .english), walletID: device.ids[0],
                                rk: try device.vault.unlock(pin: secure(pin)))
        let first = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(first)
        #expect(!device.vault.rotationRequested)
        let accounts = try device.store.accounts(prefix: "")
        let before = accounts.map { device.store.raw($0) }
        let file = device.file.data
        let faces = device.wrapper.faces
        let second = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(second) == bytes(first))
        #expect(device.vault.rotationSteps == nil)
        // Nada regravado, alem do contador de tentativas e da ancora do boot.
        let changed = zip(accounts, before).filter { device.store.raw($0.0) != $0.1 }.map(\.0)
        #expect(Set(changed).isSubset(of: ["pin.tentativas", "pin.boot"]))
        #expect(device.file.data == file)
        #expect(device.wrapper.faces == faces)
    }

    @Test("A purga marca; o proximo PIN troca a RK, e a sobra com a passphrase nao abre com nada que o cofre de")
    func purgeThenRotate() throws {
        let device = try Device(biometry: false)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(leftoverOpens(device, with: old))
        device.purge(old)
        #expect(device.vault.rotationRequested)
        // Um uso que nao abre o app nao comeca nada.
        let operation = try device.vault.unlock(pin: secure(pin))
        #expect(bytes(operation) == bytes(old))
        #expect(device.vault.rotationRequested)

        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(new) != bytes(old))
        #expect(device.vault.rotationSteps == nil)
        #expect(!device.vault.rotationRequested)
        #expect(device.everythingOpens(with: new))
        #expect(device.nothingOpens(with: old))
        #expect(!leftoverOpens(device, with: new))
        // A passphrase saiu e nao voltou.
        #expect(try device.wallets.storedPassphrase(walletID: device.ids[0], rk: new) == .none)
        // De novo, pelo PIN: a nova, sempre.
        #expect(bytes(try device.vault.unlock(pin: secure(pin))) == bytes(new))
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new))
    }

    @Test("Face ID (iPhone): o rk.bio.novo da RK nova sai no PIN, e o proximo rosto o confere sem pedido a mais")
    func biometryAfterRotation() throws {
        let device = try Device()
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(new) != bytes(old))
        // Os dados e o PIN ja passaram; falta o rosto.
        #expect(device.vault.rotationSteps == [.data, .pin])
        #expect(device.store.probe("rk.bio.novo") == .present)
        let faces = device.wrapper.faces
        let byFace = try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)
        #expect(bytes(byFace) == bytes(new))
        #expect(device.wrapper.faces == faces + 1)
        #expect(device.vault.rotationSteps == nil)
        #expect(device.store.probe("rk.bio.novo") == .absent)
        #expect(bytes(try device.vault.unlockWithBiometry(reason: "abrir")) == bytes(new))
        #expect(bytes(try device.vault.unlockWithPINAndBiometry(pin: secure(pin), reason: "ver")) == bytes(new))
        #expect(device.nothingOpens(with: old))
    }

    @Test("Cofre pos-quantico: cada slot regravado na RK nova continua hibrido, e o pq.exigido fica")
    func postQuantumKeepsFormat() throws {
        let device = try Device(postQuantum: true)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(device.vault.slotIsHybrid(suffix: ""))
        #expect(device.vault.postQuantumRequired)
        device.purge(old)
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(new) != bytes(old))
        _ = try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)
        #expect(device.vault.rotationSteps == nil)
        #expect(device.vault.slotIsHybrid(suffix: ""))
        #expect(device.vault.biometrySlotIsUpgraded == true)
        #expect(device.vault.postQuantumRequired)
        #expect(device.everythingOpens(with: new))
        // Super Security tambem.
        try device.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        let hardenedRK = try device.vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp, upgradeReason: "reforcar")
        // A passphrase ja saiu: a marca de uma varredura de orfao, direto.
        try RootKeyVault.requestKeyRotation(in: device.store)
        let rotated = try device.vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp, upgradeReason: "reforcar")
        #expect(bytes(rotated) != bytes(hardenedRK))
        #expect(device.vault.rotationSteps == nil)
        #expect(device.everythingOpens(with: rotated))
        #expect(try device.vault.readHardened().header.hybrid)
    }

    @Test("Android: a chave dos arquivos troca no PIN; o rk.bio passa com a digital no proximo uso dela")
    func androidRotation() throws {
        let device = try Device(android: true)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(device.store.storageKeyGeneration == 1)
        // Cada conta do cofre e os registros das carteiras da lista.
        #expect(Set(device.store.rotatedAccounts) == Set(RootKeyVault.storeAccounts + device.ids.map(WalletVault.account)))
        #expect(device.vault.rotationSteps == [.data, .pin, .storage])
        // A digital de antes ainda abre (o diario leva a nova), e no mesmo uso o rk.bio passa, com os pedidos da AES.
        let byFace = try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)
        #expect(bytes(byFace) == bytes(new))
        #expect(device.vault.rotationSteps == nil)
        #expect(bytes(try device.vault.unlockWithBiometry(reason: "abrir")) == bytes(new))
        #expect(device.everythingOpens(with: new))
    }

    @Test("Android: a chave dos arquivos que nao troca deixa a troca aberta, sem tirar acesso; a proxima termina")
    func androidStorageRetry() throws {
        let device = try Device(biometry: false, android: true)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        device.store.failRotatingStorageKey = true
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(device.vault.rotationSteps == [.data, .pin])
        #expect(device.everythingOpens(with: new))
        device.store.failRotatingStorageKey = false
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new))
        #expect(device.vault.rotationSteps == nil)
        #expect(device.store.storageKeyGeneration == 1)
    }

    @Test("Super Security: o rk.and passa para a RK nova ao abrir o app, com o rosto da conferencia, e abre depois")
    func hardenedRotation() throws {
        let device = try Device()
        try device.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        let old = try device.vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp, upgradeReason: "reforcar")
        device.purge(old)
        let new = try device.vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp, upgradeReason: "reforcar")
        #expect(bytes(new) != bytes(old))
        #expect(device.vault.rotationSteps == nil)
        #expect(device.everythingOpens(with: new))
        #expect(device.nothingOpens(with: old))
        #expect(bytes(try device.vault.unlockHardened(pin: secure(pin), reason: "enviar")) == bytes(new))
        // Desligar o Super Security volta ao PIN e ao rosto, na RK nova.
        #expect(try device.vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar"))
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new))
        #expect(bytes(try device.vault.unlockWithBiometry(reason: "abrir")) == bytes(new))
    }

    @Test("PIN errado no meio da troca conta igual: o mesmo contador, a mesma escada, o mesmo apagar")
    func wrongPINCountsTheSame() throws {
        let rotating = try Device()
        let plain = try Device()
        let old = try rotating.vault.unlock(pin: secure(pin), opensApp: true)
        rotating.purge(old)
        // Troca no meio: os dados e o PIN passaram, o rosto nao.
        _ = try rotating.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(rotating.vault.rotationSteps == [.data, .pin])
        try rotating.vault.setWipeAfterErrors(10)
        try plain.vault.setWipeAfterErrors(10)
        for device in [rotating, plain] {
            #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: 9)) {
                _ = try device.vault.unlock(pin: secure("111111"), opensApp: true)
            }
        }
        let counted = [rotating, plain].map { AttemptRecord($0.store.raw("pin.tentativas")!)!.failures }
        #expect(counted == [1, 1])
        // E o PIN certo zera, nos dois.
        _ = try? rotating.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(AttemptRecord(rotating.store.raw("pin.tentativas")!)!.failures == 0)
    }

    @Test("Os dados que nao passam voltam todos para a RK de antes; a troca fica pedida e a proxima termina")
    func dataFailureRollsBack() throws {
        let device = try Device(biometry: false)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        device.file.failWriting = true
        let same = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(same) == bytes(old))
        #expect(device.vault.rotationSteps == nil)
        #expect(device.vault.rotationRequested)
        #expect(device.everythingOpens(with: old))
        device.file.failWriting = false
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(new) != bytes(old))
        #expect(device.everythingOpens(with: new))
        #expect(device.vault.rotationSteps == nil)
    }

    @Test("A volta que tambem falha: recusa sem abrir com dados misturados, e a abertura seguinte termina")
    func rollbackFailureRetries() throws {
        let device = try Device(biometry: false)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        // Depois do primeiro registro regravado, nenhum outro grava: a ida para no segundo, e a volta no primeiro.
        let seeds = Set(device.ids.map(WalletVault.account))
        device.store.onUpdate = { account in if seeds.contains(account) { device.store.failUpdating = seeds } }
        #expect(throws: RootKeyVault.Failure.storage) { _ = try device.vault.unlock(pin: secure(pin), opensApp: true) }
        #expect(device.vault.rotationSteps == [])
        // Fora do abrir do app, recusa sem mexer em nada.
        #expect(throws: RootKeyVault.Failure.storage) { _ = try device.vault.unlock(pin: secure(pin)) }
        device.store.onUpdate = nil
        device.store.failUpdating = []
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(new) != bytes(old))
        #expect(device.everythingOpens(with: new))
        #expect(device.nothingOpens(with: old))
    }

    @Test("A listagem do chaveiro que falha na ida e na volta: o diario sai, a troca fica pedida, e enviar e ver as palavras seguem com a RK de antes")
    func listingFailureDropsJournal() throws {
        let device = try Device(biometry: false)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        // A lista dos registros no chaveiro nao responde: a ida para antes de qualquer registro, e a volta para no mesmo ponto
        // (um erro que nao e o dos metadados ilegiveis).
        device.store.failListing = true
        for _ in 0..<4 {
            let same = try device.vault.unlock(pin: secure(pin), opensApp: true)
            #expect(bytes(same) == bytes(old))
            #expect(device.vault.rotationSteps == nil)
            #expect(device.vault.rotationRequested)
            // Fora do abrir do app (enviar, trocar, ver as palavras, lacrar, remover): a mesma RK, nunca recusado.
            let operation = try device.vault.unlock(pin: secure(pin))
            #expect(bytes(operation) == bytes(old))
        }
        #expect(device.everythingOpens(with: old))
        // No teto a troca para de tentar e a linha aparece; nada ficou recusado.
        #expect(device.vault.keyRotationStalled)
        device.store.failListing = false
        device.vault.systemVersion = "outra versao"
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(new) != bytes(old))
        #expect(device.everythingOpens(with: new))
        #expect(device.vault.rotationSteps == nil)
    }

    @Test("No teto com o diario de pe: sem registro nenhum fora da RK de antes, as operacoes abrem com ela; com o passo records anotado, continuam recusadas")
    func capWithJournalServesOperations() throws {
        // O diario que nao sai (o chaveiro recusa apagar) e a volta que falha: tres vezes, e o teto.
        let device = try Device(biometry: false)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        device.store.failListing = true
        device.store.failDeleting = ["rk.giro"]
        for _ in 0..<3 {
            #expect(throws: RootKeyVault.Failure.storage) { _ = try device.vault.unlock(pin: secure(pin), opensApp: true) }
        }
        #expect(device.vault.keyRotationStalled)
        #expect(device.vault.rotationSteps == [])
        #expect(RotationJournal(try #require(device.store.raw("rk.giro")))?.steps.contains(.records) == false)
        // O app abre com a RK de antes, e as operacoes tambem (antes do conserto: `storage` para sempre).
        let opened = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(opened) == bytes(old))
        let operation = try device.vault.unlock(pin: secure(pin))
        #expect(bytes(operation) == bytes(old))
        #expect(device.everythingOpens(with: old))
        // O Face ID nao e ligado com a RK de antes enquanto o diario existe.
        #expect(throws: RootKeyVault.Failure.storage) { try device.vault.enableBiometry(pin: secure(pin), reason: "ligar") }
        #expect(!device.vault.isBiometryEnabled)

        // O estado misto: um registro ja passou para a RK nova (o passo `records` anotado) e a volta falhou. No teto o app abre,
        // e as operacoes continuam recusadas.
        let mixed = try Device(biometry: false)
        let before = try mixed.vault.unlock(pin: secure(pin), opensApp: true)
        mixed.purge(before)
        let seeds = Set(mixed.ids.map(WalletVault.account))
        mixed.store.onUpdate = { account in if seeds.contains(account) { mixed.store.failUpdating = seeds } }
        for _ in 0..<3 {
            #expect(throws: RootKeyVault.Failure.storage) { _ = try mixed.vault.unlock(pin: secure(pin), opensApp: true) }
        }
        #expect(RotationJournal(try #require(mixed.store.raw("rk.giro")))?.steps.contains(.records) == true)
        _ = try mixed.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(throws: RootKeyVault.Failure.storage) { _ = try mixed.vault.unlock(pin: secure(pin)) }
    }

    /// O que mais e cifrado com a chave do indice (no iPhone, as credenciais da Escalibur Cold): dois itens, cada um regravado
    /// e conferido antes de o de antes sair, como o `ColdSealedCredentials.reseal`.
    private final class IndexKeyItems: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Data]
        private let plain = [Data("credencial um".utf8), Data("credencial dois".utf8)]
        private(set) var calls = 0
        /// Falha antes de qualquer item.
        var fail = false
        /// Para depois de passar tantos itens (a queda no meio).
        var stopAfter: Int?

        init(rk: SecureBytes) throws {
            let key = IndexCipher.key(from: rk)
            items = try plain.map { try IndexCipher.seal($0, key: key) }
        }

        func hook(_ old: SymmetricKey, _ new: SymmetricKey) throws {
            lock.lock(); defer { lock.unlock() }
            calls += 1
            if fail { throw CocoaError(.fileWriteUnknown) }
            var moved = 0
            for index in items.indices {
                if (try? IndexCipher.open(items[index], key: new)) != nil { continue }
                guard let opened = try? IndexCipher.open(items[index], key: old) else { continue }
                if let stopAfter, moved >= stopAfter { throw CocoaError(.fileWriteUnknown) }
                items[index] = try IndexCipher.seal(opened, key: new)
                moved += 1
            }
        }

        /// Quantos itens abrem com a chave do indice de `rk`, com o conteudo certo.
        func open(with rk: SecureBytes) -> Int {
            lock.lock(); defer { lock.unlock() }
            let key = IndexCipher.key(from: rk)
            return zip(items, plain).filter { (try? IndexCipher.open($0.0, key: key)) == $0.1 }.count
        }
    }

    private func attach(_ items: IndexKeyItems, to device: Device) {
        var data = device.vault.rotationData
        data?.onIndexKeyRotation = { old, new in try items.hook(old, new) }
        device.vault.rotationData = data
    }

    @Test("O que depende da chave do indice (as credenciais da Cold) passa para a nova antes do passo data, e a falha disso nunca segura a troca nem o destravar")
    func indexKeyHook() throws {
        // O caminho bom: tudo abre com a chave do indice nova, e nada com a de antes.
        let device = try Device(biometry: false)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        let items = try IndexKeyItems(rk: old)
        attach(items, to: device)
        device.purge(old)
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(new) != bytes(old))
        #expect(items.open(with: new) == 2 && items.open(with: old) == 0)
        #expect(device.vault.rotationSteps == nil)

        // O gancho que falha: a troca termina igual, o PIN abre, as carteiras e os metadados estao na nova. So as credenciais
        // ficaram para tras (o dono pareia a Cold de novo).
        let failing = try Device(biometry: false)
        let before = try failing.vault.unlock(pin: secure(pin), opensApp: true)
        let lost = try IndexKeyItems(rk: before)
        lost.fail = true
        attach(lost, to: failing)
        failing.purge(before)
        let after = try failing.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(after) != bytes(before))
        #expect(failing.everythingOpens(with: after) && failing.nothingOpens(with: before))
        #expect(failing.vault.rotationSteps == nil && !failing.vault.keyRotationStalled)
        #expect(lost.calls >= 1 && lost.open(with: before) == 2 && lost.open(with: after) == 0)
        #expect(bytes(try failing.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(after))
    }

    @Test("A queda no meio do reselo: cada credencial abre com uma das duas chaves em qualquer ponto, e a repeticao termina sem perder nenhuma")
    func indexKeyHookCrash() throws {
        // A queda depois do gancho e antes de o passo `data` chegar ao disco: a abertura seguinte repete tudo, e o gancho de novo.
        let device = try Device(biometry: false)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        let items = try IndexKeyItems(rk: old)
        attach(items, to: device)
        device.purge(old)
        // O passo `records` e anotado; a anotacao seguinte do diario (o passo `data`) nao chega ao disco.
        device.store.onUpdate = { account in if account == "rk.giro" { device.store.failUpdating = ["rk.giro"] } }
        let first = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(first) != bytes(old))
        #expect(items.open(with: first) == 2)
        #expect(device.vault.rotationSteps == [])
        device.store.onUpdate = nil
        device.store.failUpdating = []
        device.restart()
        attach(items, to: device)
        let again = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(again) == bytes(first))
        #expect(items.calls >= 2 && items.open(with: again) == 2)
        #expect(device.vault.rotationSteps == nil)

        // O gancho que para no meio (uma credencial passou, a outra nao): cada uma abre com uma das duas, a troca segue, e o
        // rosto seguinte, que ainda abre a RK de antes, termina o reselo.
        let half = try Device()
        let before = try half.vault.unlock(pin: secure(pin), opensApp: true)
        let pair = try IndexKeyItems(rk: before)
        pair.stopAfter = 1
        attach(pair, to: half)
        half.purge(before)
        let after = try half.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(after) != bytes(before))
        #expect(pair.open(with: after) == 1 && pair.open(with: before) == 1)
        #expect(half.everythingOpens(with: after))
        pair.stopAfter = nil
        let face = try half.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)
        #expect(bytes(face) == bytes(after))
        #expect(pair.open(with: after) == 2 && pair.open(with: before) == 0)
    }

    /// A troca inteira, com a queda do processo depois de cada gravacao (chaveiro, chip e metadados). De cada uma: o PIN abre,
    /// tudo abre com a RK que ele da, byte a byte, e o rosto e o PIN seguintes terminam a troca.
    func crashEverywhere(hardened: Bool, android: Bool) throws {
        let device = try Device(android: android)
        if hardened { try device.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in }) }
        func open(_ vault: RootKeyVault) throws -> SecureBytes {
            hardened
                ? try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp, upgradeReason: "reforcar")
                : try vault.unlock(pin: secure(pin), opensApp: true)
        }
        let old = try open(device.vault)
        device.purge(old)
        let start = (device.store.snapshot(), device.wrapper.snapshot(), device.file.data)
        var crashes: [(MemoryStore.Snapshot, SoftwareWrapper.Snapshot, Data?)] = []
        let capture = { crashes.append((device.store.snapshot(), device.wrapper.snapshot(), device.file.data)) }
        device.store.onMutation = capture
        device.wrapper.onMutation = capture
        device.file.onWrite = capture
        _ = try open(device.vault)
        if !hardened { _ = try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true) }
        device.store.onMutation = nil
        device.wrapper.onMutation = nil
        device.file.onWrite = nil
        #expect(device.vault.rotationSteps == nil)
        #expect(crashes.count > 10)

        for (index, crash) in ([start] + crashes).enumerated() {
            device.store.restore(crash.0)
            device.wrapper.restore(crash.1)
            device.file.data = crash.2
            device.restart()
            let rk: SecureBytes
            do { rk = try open(device.vault) } catch {
                Issue.record("queda \(index): o PIN nao abriu (\(error))")
                continue
            }
            #expect(device.everythingOpens(with: rk), "queda \(index)")
            // Depois da queda, o rosto e o PIN terminam a troca, e todos os caminhos dao a mesma RK.
            if !hardened {
                let face = try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)
                #expect(bytes(face) == bytes(rk), "queda \(index)")
            }
            let again = try open(device.vault)
            if !hardened { _ = try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true) }
            let final = try open(device.vault)
            #expect(device.vault.rotationSteps == nil, "queda \(index)")
            #expect(bytes(final) == bytes(again), "queda \(index)")
            #expect(device.everythingOpens(with: final), "queda \(index)")
            if bytes(final) != bytes(old) { #expect(device.nothingOpens(with: old), "queda \(index)") }
            if !hardened { #expect(bytes(try device.vault.unlockWithBiometry(reason: "abrir")) == bytes(final), "queda \(index)") }
        }
    }

    @Test("Queda em cada ponto da troca, no iPhone: ninguem fica sem acesso, e a troca termina")
    func crashEverywhereIPhone() throws { try crashEverywhere(hardened: false, android: false) }

    @Test("Queda em cada ponto da troca, no Android (a chave dos arquivos e a digital)")
    func crashEverywhereAndroid() throws { try crashEverywhere(hardened: false, android: true) }

    @Test("Queda em cada ponto da troca, no Super Security")
    func crashEverywhereHardened() throws { try crashEverywhere(hardened: true, android: false) }

    @Test("O diario: abre so com a RK de antes, reconhece a nova, e qualquer byte trocado recusa")
    func journalFormat() throws {
        let old = try SecureBytes.random(count: 32)
        let new = try SecureBytes.random(count: 32)
        let journal = try RotationJournal.create(old: old, new: new)
        let parsed = try #require(RotationJournal(journal.encoded))
        #expect(parsed == journal)
        #expect(bytes(try #require(parsed.open(with: old))) == bytes(new))
        #expect(parsed.open(with: new) == nil)
        #expect(parsed.isNew(new) && !parsed.isNew(old))
        let raw = [UInt8](journal.encoded)
        // O byte dos passos fica fora do AEAD (muda a cada passo); todo o resto recusa.
        for index in raw.indices where index != 1 {
            var tampered = raw
            tampered[index] ^= 1
            #expect(RotationJournal(Data(tampered))?.open(with: old) == nil, "byte \(index)")
        }
    }

    @Test("A sessao de antes da troca nunca grava: o registro com a RK de antes e recusado, e os metadados com a chave de antes tambem")
    func staleSessionNeverWrites() throws {
        let device = try Device()
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        // Troca em andamento (falta o rosto): o diario esta la.
        #expect(device.vault.rotationSteps == [.data, .pin])
        let secret = try WalletSecret.from(phrase: BIP39.canonical(phrase), language: .english)
        #expect(throws: WalletVault.Failure.stale) { try device.wallets.save(secret, walletID: device.ids[1], rk: old) }
        #expect(throws: WalletVault.Failure.stale) { try device.wallets.save(secret, walletID: UUID(), rk: old) }
        #expect(throws: IndexCipher.StaleKey()) { try device.file.save(device.ids, key: IndexCipher.key(from: old)) }
        #expect(device.everythingOpens(with: new))
        // A troca termina (o rosto): a RK de antes continua sem gravar por cima de nada.
        _ = try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)
        #expect(device.vault.rotationSteps == nil)
        #expect(throws: WalletVault.Failure.stale) { try device.wallets.save(secret, walletID: device.ids[1], rk: old) }
        #expect(throws: IndexCipher.StaleKey()) { try device.file.save(device.ids, key: IndexCipher.key(from: old)) }
        #expect(device.everythingOpens(with: new))
        // A sessao certa grava.
        try device.wallets.save(secret, walletID: device.ids[1], rk: new)
        try device.file.save(device.ids, key: IndexCipher.key(from: new))
        #expect(device.everythingOpens(with: new))
    }

    @Test("Destravar dois de uma vez durante a troca, com uma sessao de antes gravando junto: nada se perde")
    func concurrentUnlocksDuringRotation() async throws {
        for _ in 0..<3 {
            let device = try Device(biometry: false)
            let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
            device.purge(old)
            let oldKey = IndexCipher.key(from: old)
            let secret = try WalletSecret.from(phrase: BIP39.canonical(phrase), language: .english)
            let results = Results()
            let done = DispatchGroup()
            let stop = Flag()
            DispatchQueue.global().async(group: done) {
                // A sessao de antes: grava sem parar com a RK e a chave de antes ate a troca acabar.
                while !stop.value {
                    try? device.wallets.save(secret, walletID: device.ids[1], rk: old)
                    try? device.file.save(device.ids, key: oldKey)
                    // Um respiro: a trava sem fila nao deixa a troca esperar para sempre por ela. Com 0,2 ms, na maquina de 3
                    // nucleos do CI os dois destravar nunca pegavam a trava e o teste parava no prazo (13/12/2026).
                    Thread.sleep(forTimeInterval: 0.002)
                }
            }
            for _ in 0..<2 {
                DispatchQueue.global().async(group: done) {
                    results.add((try? device.vault.unlock(pin: secure(pin), opensApp: true)).map(bytes) ?? [])
                }
            }
            DispatchQueue.global().async {
                while results.count < 2, !stop.value { Thread.sleep(forTimeInterval: 0.001) }
                stop.value = true
            }
            #expect(await waitOffPool(done, timeout: .now() + 300) == .success)
            // Vencido o prazo, quem ainda roda para aqui: antes a sessao de antes e este vigia ficavam girando ate o fim
            // dos testes e tiravam o processador de todos os outros (o CI de 13/12/2026 parou por isso).
            stop.value = true
            let opened = results.all
            #expect(opened.count == 2)
            #expect(!opened.contains([]))
            #expect(Set(opened).count == 1)
            let rk = try device.vault.unlock(pin: secure(pin), opensApp: true)
            #expect(device.vault.rotationSteps == nil)
            #expect(bytes(rk) != bytes(old))
            #expect(device.everythingOpens(with: rk))
            #expect(device.nothingOpens(with: old))
        }
    }

    @Test("Os metadados que a RK de agora nao abre nunca comecam uma troca: a marca fica e nada muda")
    func unreadableIndexNeverStarts() throws {
        let device = try Device(biometry: false)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        device.file.data = Data(repeating: 7, count: 80)
        let same = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(same) == bytes(old))
        #expect(device.vault.rotationRequested)
        #expect(device.vault.rotationSteps == nil)
        #expect(device.ids.allSatisfy { device.wallets.opens(walletID: $0, rk: old) })
    }

    @Test("A queda com o diario gravado e os metadados ilegiveis pelas duas: o diario sai e o PIN abre como antes da troca")
    func unreadableIndexAfterCrash() throws {
        let device = try Device(biometry: false)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        // A queda logo depois de o diario ser gravado, antes de qualquer registro passar.
        var crash: (MemoryStore.Snapshot, SoftwareWrapper.Snapshot)?
        device.store.onMutation = {
            if crash == nil, device.store.raw("rk.giro") != nil { crash = (device.store.snapshot(), device.wrapper.snapshot()) }
        }
        _ = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.store.onMutation = nil
        let point = try #require(crash)
        device.store.restore(point.0)
        device.wrapper.restore(point.1)
        device.file.data = Data(repeating: 7, count: 80)
        device.restart()
        #expect(device.vault.rotationSteps == [])
        let rk = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(rk) == bytes(old))
        #expect(device.vault.rotationSteps == nil)
        #expect(device.ids.allSatisfy { device.wallets.opens(walletID: $0, rk: old) })
        // E de novo, sem travar: o PIN segue abrindo.
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(old))
        #expect(bytes(try device.vault.unlock(pin: secure(pin))) == bytes(old))
    }

    @Test("O teto para a passagem que falha sempre: o app abre sem gravar nada, a linha aparece, e outra versao do sistema termina")
    func capStopsRetryLoop() throws {
        let device = try Device(biometry: false)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        let seeds = Set(device.ids.map(WalletVault.account))
        device.store.onUpdate = { account in if seeds.contains(account) { device.store.failUpdating = seeds } }
        for _ in 0..<3 {
            #expect(throws: RootKeyVault.Failure.storage) { _ = try device.vault.unlock(pin: secure(pin), opensApp: true) }
        }
        #expect(device.vault.keyRotationStalled)
        // No teto: abre com a RK que abre os metadados (a de antes), e nada e regravado.
        let before = try device.store.accounts(prefix: "seed.").map { device.store.raw($0) }
        let capped = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(capped) == bytes(old))
        #expect(try device.store.accounts(prefix: "seed.").map { device.store.raw($0) } == before)
        #expect(device.vault.rotationSteps == [])
        // Cada registro abre com uma das duas.
        let rawJournal = try #require(device.store.raw("rk.giro"))
        let new = try #require(RotationJournal(rawJournal)?.open(with: old))
        #expect(device.ids.allSatisfy { device.wallets.opens(walletID: $0, rk: old) || device.wallets.opens(walletID: $0, rk: new) })
        // Outra versao do sistema: a passagem tenta de novo e termina.
        device.store.onUpdate = nil
        device.store.failUpdating = []
        device.vault.systemVersion = "outra versao"
        let rotated = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(rotated) == bytes(new))
        #expect(device.vault.rotationSteps == nil)
        #expect(!device.vault.keyRotationStalled)
        #expect(device.everythingOpens(with: rotated))
        #expect(device.nothingOpens(with: old))
    }

    @Test("O passo data que nao foi anotado, com o slot do PIN ja na RK nova: o PIN anota ao abrir o app, e a troca termina")
    func dataStepNotWritten() throws {
        let device = try Device()
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        // O estado da revisao: a anotacao do `data` falhou, e a do `pin` gravou depois. Tirado de uma troca de verdade, no ponto
        // em que o PIN ja passou, com o `data` apagado do diario.
        var crash: (MemoryStore.Snapshot, SoftwareWrapper.Snapshot, Data?)?
        device.store.onMutation = {
            if crash == nil, let raw = device.store.raw("rk.giro"), RotationJournal(raw)?.steps.contains(.pin) == true {
                crash = (device.store.snapshot(), device.wrapper.snapshot(), device.file.data)
            }
        }
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.store.onMutation = nil
        let point = try #require(crash)
        device.store.restore(point.0)
        device.wrapper.restore(point.1)
        device.file.data = point.2
        let rawJournal = try #require(device.store.raw("rk.giro"))
        var journal = try #require(RotationJournal(rawJournal))
        journal.steps = [.pin]
        try device.store.update(journal.encoded, account: "rk.giro")
        device.restart()
        #expect(device.vault.rotationSteps == [.pin])
        // O PIN ja da a nova: com tudo da lista conferido nela, o `data` e anotado, e a troca anda.
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new))
        #expect(device.vault.rotationSteps?.contains(.data) == true)
        _ = try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)
        #expect(device.vault.rotationSteps == nil)
        #expect(device.everythingOpens(with: new))
        #expect(device.nothingOpens(with: old))
    }

    /// Os mesmos metadados do aparelho, com a proxima leitura do arquivo falhando uma vez (o gancho de antes continua).
    private func failNextIndexRead(_ device: Device) {
        let once = Flag()
        once.value = true
        let file = device.file
        var data = RootKeyRotationData(
            wallets: device.wallets,
            readIndex: {
                if once.value {
                    once.value = false
                    throw CocoaError(.fileReadUnknown)
                }
                return file.data
            },
            writeIndex: { try file.write($0) },
            walletIDs: { try? JSONDecoder().decode([UUID].self, from: $0) }
        )
        data.onIndexKeyRotation = device.vault.rotationData?.onIndexKeyRotation
        device.vault.rotationData = data
    }

    @Test("Com um slot ja anotado na RK nova, a ida que falha nunca volta: o diario fica, o PIN segue abrindo tudo, e a abertura seguinte termina a troca")
    func slotOnNewNeverRollsBack() throws {
        // O estado do `dataStepNotWritten`: o rk.pin ja embrulha a RK nova, o diario so com o passo `pin`, o rk.bio na de antes.
        let device = try Device()
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        var crash: (MemoryStore.Snapshot, SoftwareWrapper.Snapshot, Data?)?
        device.store.onMutation = {
            if crash == nil, let raw = device.store.raw("rk.giro"), RotationJournal(raw)?.steps.contains(.pin) == true {
                crash = (device.store.snapshot(), device.wrapper.snapshot(), device.file.data)
            }
        }
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.store.onMutation = nil
        let point = try #require(crash)
        device.store.restore(point.0)
        device.wrapper.restore(point.1)
        device.file.data = point.2
        let rawJournal = try #require(device.store.raw("rk.giro"))
        var journal = try #require(RotationJournal(rawJournal))
        journal.steps = [.pin]
        try device.store.update(journal.encoded, account: "rk.giro")
        device.restart()
        // O rosto abre a RK de antes; a ida falha numa leitura, uma vez so. Antes do conserto: tudo voltava para a RK de antes,
        // o diario saia, e o rk.pin ficava embrulhando uma RK que nao abria mais nada.
        failNextIndexRead(device)
        #expect(throws: RootKeyVault.Failure.storage) { _ = try device.vault.unlockWithBiometry(reason: "abrir", opensApp: true) }
        #expect(RotationJournal(try #require(device.store.raw("rk.giro")))?.steps == [.pin])
        #expect(device.everythingOpens(with: new))
        // O PIN segue abrindo tudo, dentro e fora do abrir do app.
        #expect(bytes(try device.vault.unlock(pin: secure(pin))) == bytes(new))
        #expect(device.everythingOpens(with: new))
        // A abertura seguinte termina a ida, e o rosto fecha a troca.
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new))
        #expect(device.vault.rotationSteps?.contains(.data) == true)
        #expect(bytes(try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)) == bytes(new))
        #expect(device.vault.rotationSteps == nil)
        #expect(device.everythingOpens(with: new))
        #expect(device.nothingOpens(with: old))
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new))
    }

    @Test("O passo data que nao grava: nenhum slot vai para a RK nova enquanto o diario nao souber dos dados, e a volta continua segura")
    func noSlotOnNewBeforeDataStep() throws {
        let device = try Device()
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        // Os dados passam, e a anotacao do passo `data` (a ultima gravacao do diario) falha em silencio.
        device.file.onWrite = { device.store.failUpdating = ["rk.giro"] }
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.file.onWrite = nil
        #expect(bytes(new) != bytes(old))
        #expect(device.everythingOpens(with: new))
        #expect(RotationJournal(try #require(device.store.raw("rk.giro")))?.steps == [.records])
        // Com a RK nova na mao e o diario sem o `data`: trocar o PIN, religar o Face ID e ligar o Super Security recusam, sem
        // mudar nada, e nenhum slot fica na nova.
        #expect(throws: RootKeyVault.Failure.storage) { try device.vault.changePIN(rk: new, newPIN: secure("905128")) }
        #expect(throws: RootKeyVault.Failure.storage) { try device.vault.enableBiometry(rk: new, reason: "ligar") }
        #expect(RotationJournal(try #require(device.store.raw("rk.giro")))?.steps == [.records])
        // O PIN de sempre abre (a de antes, que o diario leva a nova), e o rosto tambem.
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new))
        #expect(bytes(try device.vault.unlockWithBiometry(reason: "abrir", opensApp: true)) == bytes(new))
        // A ida que falha numa leitura agora volta tudo, e a volta e segura: todos os slots ainda embrulham a RK de antes.
        failNextIndexRead(device)
        let back = try device.vault.unlockWithBiometry(reason: "abrir", opensApp: true)
        #expect(bytes(back) == bytes(old))
        #expect(device.store.raw("rk.giro") == nil && device.vault.rotationRequested)
        #expect(device.everythingOpens(with: old))
        #expect(bytes(try device.vault.unlock(pin: secure(pin))) == bytes(old))
        // O chaveiro volta a gravar: a troca recomeca e termina.
        device.store.failUpdating = []
        let again = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(again) != bytes(old))
        _ = try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)
        #expect(device.vault.rotationSteps == nil)
        #expect(device.everythingOpens(with: again))
        #expect(device.nothingOpens(with: old))
    }

    @Test("O passo data que faltou e anotado por quem vai gravar um slot com a RK nova: a troca de PIN anota, confere e so entao regrava")
    func slotWriteAnnotatesDataStepFirst() throws {
        let device = try Device(biometry: false)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        device.file.onWrite = { device.store.failUpdating = ["rk.giro"] }
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.file.onWrite = nil
        device.store.failUpdating = []
        #expect(RotationJournal(try #require(device.store.raw("rk.giro")))?.steps == [.records])
        try device.vault.changePIN(rk: new, newPIN: secure("905128"))
        // O unico slot ja esta na nova e o diario sabia dos dados antes: a troca fecha.
        #expect(device.vault.rotationSteps == nil)
        #expect(bytes(try device.vault.unlock(pin: secure("905128"), opensApp: true)) == bytes(new))
        #expect(device.everythingOpens(with: new))
        #expect(device.nothingOpens(with: old))
    }

    @Test("O gancho da Cold so volta para a chave de antes depois de a volta dos dados dar certo")
    func indexKeyHookRollsBackAfterData() throws {
        let device = try Device(biometry: false)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        let items = try IndexKeyItems(rk: old)
        attach(items, to: device)
        device.purge(old)
        // Os dados e as credenciais passam para a nova, e o passo `data` nao grava.
        device.file.onWrite = { device.store.failUpdating = ["rk.giro"] }
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.file.onWrite = nil
        #expect(items.open(with: new) == 2)
        // A ida falha numa leitura e a volta dos dados falha tambem: as credenciais ficam onde os metadados estao (na nova).
        let seeds = Set(device.ids.map(WalletVault.account))
        device.store.failUpdating = seeds.union(["rk.giro"])
        failNextIndexRead(device)
        #expect(throws: RootKeyVault.Failure.storage) { _ = try device.vault.unlock(pin: secure(pin), opensApp: true) }
        #expect(items.open(with: new) == 2 && items.open(with: old) == 0)
        #expect(device.everythingOpens(with: new))
        // A volta que da certo leva as credenciais junto, logo antes de o diario sair.
        device.store.failUpdating = ["rk.giro"]
        failNextIndexRead(device)
        let back = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(back) == bytes(old))
        #expect(device.store.raw("rk.giro") == nil)
        #expect(items.open(with: old) == 2 && device.everythingOpens(with: old))
        // E a troca seguinte leva tudo para a nova de novo.
        device.store.failUpdating = []
        let again = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(device.vault.rotationSteps == nil)
        #expect(items.open(with: again) == 2 && device.everythingOpens(with: again))
    }

    @Test("No teto sem nada tocado, criar carteira grava com a RK de antes; com registros divididos, fora do teto, em outro processo ou depois de a troca andar, recusa")
    func capAdmitsNewWalletOnOldRoot() throws {
        let device = try Device(biometry: false)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        let secret = try WalletSecret.from(phrase: BIP39.canonical(phrase), language: .english)
        defer { secret.wipe() }
        device.store.failListing = true
        device.store.failDeleting = ["rk.giro"]
        for attempt in 0..<3 {
            #expect(throws: RootKeyVault.Failure.storage) { _ = try device.vault.unlock(pin: secure(pin), opensApp: true) }
            // Antes do teto, com o diario de pe: a RK de antes nao grava.
            if attempt < 2 { #expect(throws: WalletVault.Failure.stale) { try device.wallets.save(secret, walletID: UUID(), rk: old) } }
        }
        #expect(device.vault.keyRotationStalled)
        // O diario de pe e o cofre ainda sem entregar a RK de antes neste processo: recusa.
        #expect(throws: WalletVault.Failure.stale) { try device.wallets.save(secret, walletID: UUID(), rk: old) }
        let opened = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(opened) == bytes(old))
        // Criar ou importar carteira funciona (antes do conserto: `stale`), e os metadados gravam com a chave de antes.
        let created = UUID()
        try device.wallets.save(secret, walletID: created, rk: opened)
        #expect(device.wallets.opens(walletID: created, rk: old))
        try device.file.save(device.ids, key: IndexCipher.key(from: old))
        // So a RK que abre o diario; a limpeza da passphrase e a varredura continuam so com a nova.
        let stranger = try SecureBytes.random(count: 32)
        #expect(throws: WalletVault.Failure.stale) { try device.wallets.save(secret, walletID: UUID(), rk: stranger) }
        #expect(device.wallets.sweepOrphans(listed: Set(device.ids), rk: old, alreadyDone: false) == .retryLater)
        // Outro processo (outro `WalletVault` sobre o mesmo chaveiro) so grava depois de o cofre dele entregar a RK de antes.
        #expect(throws: WalletVault.Failure.stale) { try WalletVault(store: device.store).save(secret, walletID: UUID(), rk: old) }
        // A troca volta a andar (outra versao do sistema): a carteira criada no teto passa junto, e a RK de antes nao grava mais.
        device.store.failListing = false
        device.store.failDeleting = []
        device.vault.systemVersion = "outra versao"
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(new) != bytes(old))
        #expect(device.vault.rotationSteps == nil)
        #expect(device.everythingOpens(with: new) && device.wallets.opens(walletID: created, rk: new))
        #expect(throws: WalletVault.Failure.stale) { try device.wallets.save(secret, walletID: created, rk: old) }

        // Os registros divididos entre as duas (o passo `records` anotado): no teto o app abre, e a RK de antes nao grava.
        let mixed = try Device(biometry: false)
        let before = try mixed.vault.unlock(pin: secure(pin), opensApp: true)
        mixed.purge(before)
        let seeds = Set(mixed.ids.map(WalletVault.account))
        mixed.store.onUpdate = { account in if seeds.contains(account) { mixed.store.failUpdating = seeds } }
        for _ in 0..<3 {
            #expect(throws: RootKeyVault.Failure.storage) { _ = try mixed.vault.unlock(pin: secure(pin), opensApp: true) }
        }
        let capped = try mixed.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(throws: WalletVault.Failure.stale) { try mixed.wallets.save(secret, walletID: UUID(), rk: capped) }
    }

    @Test("A calculadora abre no teto com os registros divididos, como a tela de bloqueio normal")
    func calculatorOpensAtCapWithSplitRecords() throws {
        let device = try Device()
        try device.vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        let seeds = Set(device.ids.map(WalletVault.account))
        device.store.onUpdate = { account in if seeds.contains(account) { device.store.failUpdating = seeds } }
        for _ in 0..<3 {
            #expect(throws: RootKeyVault.Failure.storage) { _ = try device.vault.unlock(pin: secure(pin), opensApp: true) }
        }
        #expect(device.vault.keyRotationStalled)
        #expect(RotationJournal(try #require(device.store.raw("rk.giro")))?.steps.contains(.records) == true)
        // A tela de bloqueio normal abre, pelo PIN e pelo rosto.
        let byPIN = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(try device.vault.unlockWithBiometry(reason: "abrir", opensApp: true)) == bytes(byPIN))
        // A calculadora tambem (antes do conserto: o rosto dela recusava com erro de armazenamento).
        let byCalculator = try device.vault.unlockFromCalculator(pin: secure(pin), reason: "Confirme que e voce")
        #expect(bytes(byCalculator) == bytes(byPIN))
        // Fora do abrir do app, com os registros divididos, continua recusado.
        #expect(throws: RootKeyVault.Failure.storage) { _ = try device.vault.unlock(pin: secure(pin)) }
        #expect(throws: RootKeyVault.Failure.storage) { _ = try device.vault.unlockWithBiometry(reason: "enviar") }
    }

    @Test("Android: um arquivo que o nucleo nao conhece segura a troca da chave dos arquivos; depois do teto ela para e aparece")
    func androidOrphanItemStalls() throws {
        let device = try Device(biometry: false, android: true)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        // O Kotlin recusa a etapa 1 enquanto houver um .item na chave de antes (o arquivo de conta desconhecida).
        device.store.failRotatingStorageKey = true
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        for _ in 0..<4 { #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new)) }
        #expect(device.store.rotateStorageKeyCalls == 3)
        #expect(device.vault.rotationSteps == [.data, .pin])
        #expect(device.vault.keyRotationStalled)
        // Nada se perdeu: tudo abre com a nova, e o PIN a da.
        #expect(device.everythingOpens(with: new))
        #expect(bytes(try device.vault.unlock(pin: secure(pin))) == bytes(new))
        // Outra versao do sistema tenta de novo; sem o arquivo, termina.
        device.store.failRotatingStorageKey = false
        device.vault.systemVersion = "outra versao"
        _ = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(device.vault.rotationSteps == nil)
        #expect(!device.vault.keyRotationStalled)
    }

    @Test("Android: a varredura que apagou o arquivo reabre o teto da chave dos arquivos, e a troca termina na mesma versao")
    func androidSweepReopensCeiling() throws {
        let device = try Device(biometry: false, android: true)
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        device.store.failRotatingStorageKey = true
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        for _ in 0..<4 { _ = try device.vault.unlock(pin: secure(pin), opensApp: true) }
        #expect(device.store.rotateStorageKeyCalls == 3)
        #expect(device.vault.keyRotationStalled)
        // A varredura apagou o orfao: antes, sem versao nova do sistema, a troca nunca mais tentava.
        device.store.failRotatingStorageKey = false
        _ = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(device.store.rotateStorageKeyCalls == 3)
        device.vault.retryStorageRotation()
        #expect(!device.vault.keyRotationStalled)
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new))
        #expect(device.store.rotateStorageKeyCalls == 4)
        #expect(device.vault.rotationSteps == nil)
        #expect(device.everythingOpens(with: new))
    }

    @Test("O teto guarda o build do app: o mesmo build continua parado depois de reiniciar, e um build novo tenta de novo")
    func newBuildReopensCeiling() throws {
        let device = try Device(biometry: false, android: true)
        device.vault.appBuild = "1015"
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        device.store.failRotatingStorageKey = true
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        for _ in 0..<3 { _ = try device.vault.unlock(pin: secure(pin), opensApp: true) }
        #expect(device.store.rotateStorageKeyCalls == 3)
        #expect(device.vault.keyRotationStalled)
        device.store.failRotatingStorageKey = false
        // O mesmo build, depois de reiniciar: continua no teto.
        device.restart()
        device.vault.appBuild = "1015"
        #expect(device.vault.keyRotationStalled)
        _ = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(device.store.rotateStorageKeyCalls == 3)
        // O build novo, na mesma versao do sistema: a conta recomeca, e a troca termina.
        device.restart()
        device.vault.appBuild = "1016"
        #expect(!device.vault.keyRotationStalled)
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new))
        #expect(device.store.rotateStorageKeyCalls == 4)
        #expect(device.vault.rotationSteps == nil)
    }

    @Test("O diario de pe ha mais de 7 dias aparece em Seguranca mesmo sem falha contada; a data sai com ele")
    func oldJournalShowsAsStalled() throws {
        let clock = Clock()
        let device = try Device()
        device.vault.rotationClock = { clock.now }
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        // O PIN troca a RK; o rk.bio espera o proximo rosto, e o diario fica.
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(new) != bytes(old))
        #expect(device.vault.rotationSteps != nil)
        #expect(device.store.probe("rk.giro.desde") == .present)
        #expect(!device.vault.keyRotationStalled)
        clock.now += 6 * 24 * 60 * 60
        #expect(!device.vault.keyRotationStalled)
        clock.now += 2 * 24 * 60 * 60
        #expect(device.vault.keyRotationStalled)
        // O relogio que voltou nunca diz "parada", e o proximo PIN que abre o app regrava a data com a de agora.
        clock.now -= 30 * 24 * 60 * 60
        #expect(!device.vault.keyRotationStalled)
        _ = try device.vault.unlock(pin: secure(pin), opensApp: true)
        clock.now += 6 * 24 * 60 * 60
        #expect(!device.vault.keyRotationStalled)
        clock.now += 2 * 24 * 60 * 60
        #expect(device.vault.keyRotationStalled)
        // A data de outro diario nao vale para este.
        let since = try #require(device.store.raw("rk.giro.desde"))
        try device.store.update(Data(since.prefix(8)) + Data(repeating: 0, count: 16), account: "rk.giro.desde")
        #expect(!device.vault.keyRotationStalled)
        try device.store.update(since, account: "rk.giro.desde")
        #expect(device.vault.keyRotationStalled)
        // O diario que ja existia sem a data (de antes desta versao) ganha a data na primeira abertura, e conta dali.
        try device.store.delete("rk.giro.desde")
        #expect(!device.vault.keyRotationStalled)
        _ = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(device.store.probe("rk.giro.desde") == .present)
        #expect(!device.vault.keyRotationStalled)
        clock.now += 8 * 24 * 60 * 60
        #expect(device.vault.keyRotationStalled)
        // O rosto termina a troca: a linha some e a data sai com o diario.
        _ = try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)
        #expect(device.vault.rotationSteps == nil)
        #expect(!device.vault.keyRotationStalled)
        #expect(device.store.probe("rk.giro.desde") == .absent)
    }
}

/// O relogio de parede do teste.
private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: TimeInterval = 1_800_000_000
    var now: TimeInterval {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

// MARK: - As revisoes de 08/12/2026: o passo `data` com os registros fora da lista, a troca de PIN com a RK de antes, e a
// guarda do slot do PIN (docs/cofre-pos-quantico.md §5.8) diante da troca da RK

/// Um iPhone com o iOS 26 sobre um cofre criado no formato de antes: o chip grava o formato novo, e o cofre exige a prova entre
/// boots. O boot e trocavel (um Mac nao reinicia no meio do teste).
private final class ProofDevice {
    let device: Device
    let kem = SoftwareKEM()
    private var boots = 0

    init(biometry: Bool = false) throws {
        device = try Device(biometry: biometry)
        device.wrapper.postQuantum = kem
        device.wrapper.needsBootProof = true
        reboot()
    }

    /// O processo nasce de novo, no mesmo boot.
    func restart() {
        device.restart()
        let boots = boots
        device.vault.bootClock = { ([UInt8(boots >> 8), UInt8(boots & 0xff)] + Array(repeating: 0x33, count: 14), 900 * pow(0.98, Double(boots))) }
    }

    /// O iPhone reinicia: outro boot, aberto um pouco mais cedo que o anterior.
    func reboot() {
        boots += 1
        restart()
    }

    func open() throws -> SecureBytes { try device.vault.unlock(pin: secure(pin), opensApp: true) }

    /// O principal, o pendente e a guarda (como em `PINHoldTests`).
    var slots: String {
        func one(_ suffix: String) -> String {
            guard let blob = device.store.raw("rk.pin" + suffix) else { return "-" }
            return HybridWrap.isHybrid(blob) ? "hibrido" : "antes"
        }
        let hold = device.vault.pinHold.map { $0.candidate == .main ? "principal" : "pendente" } ?? "-"
        return "\(one("")) \(one(".novo")) \(hold)"
    }

    /// O cofre na primeira volta da guarda (o hibrido no pendente) ou na segunda (o principal novo ao lado do pendente).
    static func inRound(_ round: String, biometry: Bool = false) throws -> (ProofDevice, SecureBytes) {
        let phone = try ProofDevice(biometry: biometry)
        _ = try phone.open()
        phone.reboot()
        var rk = try phone.open()
        if round == "hibrido hibrido principal" {
            phone.reboot()
            rk = try phone.open()
        }
        #expect(phone.slots == round)
        return (phone, rk)
    }
}

@Suite("Troca da RK: as revisoes de 08/12/2026")
struct KeyRotationReviewTests {
    @Test("A troca da RK com a guarda do slot do PIN em andamento, nas duas voltas: a guarda e desfeita, sobra um slot so, na RK nova, e nenhum slot devolve a RK de antes",
          arguments: ["antes hibrido pendente", "hibrido hibrido principal"])
    func trocaDaRKComAGuarda(round: String) throws {
        let (phone, old) = try ProofDevice.inRound(round)
        let device = phone.device
        device.purge(old)
        #expect(device.vault.rotationRequested)
        let new = try phone.open()
        #expect(bytes(new) != bytes(old))
        #expect(device.vault.rotationSteps == nil && !device.vault.rotationRequested)
        // Um slot so, sem guarda. Na primeira volta, no formato de antes (o hibrido sem prova saiu); na segunda, hibrido.
        #expect(phone.slots == (round == "antes hibrido pendente" ? "antes - -" : "hibrido - -"))
        #expect(device.store.raw("pq.pin.guarda") == nil && device.store.raw("pin.kdf.novo") == nil && !device.wrapper.hasKey(.pinPending))
        #expect(device.everythingOpens(with: new) && device.nothingOpens(with: old))
        // Em cada reinicio seguinte o PIN da a RK nova, e a migracao recomeca e termina com ela.
        for _ in 0..<3 {
            phone.reboot()
            let again = try phone.open()
            #expect(bytes(again) == bytes(new))
            #expect(device.everythingOpens(with: again))
        }
        #expect(phone.slots == "hibrido - -")
    }

    @Test("A queda em cada gravacao da troca da RK com a guarda em andamento: todo destravar da uma RK que abre tudo, agora e depois de cada reinicio, e a troca termina",
          arguments: ["antes hibrido pendente", "hibrido hibrido principal"])
    func quedaNaTrocaDaRKComAGuarda(round: String) throws {
        let (phone, old) = try ProofDevice.inRound(round)
        let device = phone.device
        device.purge(old)
        var crashes: [(MemoryStore.Snapshot, SoftwareWrapper.Snapshot, Data?)] = [(device.store.snapshot(), device.wrapper.snapshot(), device.file.data)]
        let capture = { crashes.append((device.store.snapshot(), device.wrapper.snapshot(), device.file.data)) }
        device.store.onMutation = capture
        device.wrapper.onMutation = capture
        device.file.onWrite = capture
        _ = try phone.open()
        device.store.onMutation = nil
        device.wrapper.onMutation = nil
        device.file.onWrite = nil
        #expect(device.vault.rotationSteps == nil && crashes.count > 10)

        for (index, crash) in crashes.enumerated() {
            let name = "\(round), queda \(index)"
            device.store.restore(crash.0)
            device.wrapper.restore(crash.1)
            device.file.data = crash.2
            phone.restart()
            do {
                // No mesmo boot, tres vezes, e depois em quatro reinicios: sempre uma RK que abre tudo.
                for _ in 0..<3 { #expect(device.everythingOpens(with: try phone.open()), "\(name)") }
                #expect(device.vault.rotationSteps == nil, "\(name)")
                let settled = try phone.open()
                if bytes(settled) != bytes(old) { #expect(device.nothingOpens(with: old), "\(name)") }
                for _ in 0..<4 {
                    phone.reboot()
                    let again = try phone.open()
                    #expect(bytes(again) == bytes(settled), "\(name)")
                    #expect(device.everythingOpens(with: again), "\(name)")
                }
            } catch {
                Issue.record("\(name): o PIN nao abriu (\(error))")
                continue
            }
            // A guarda terminou: um slot so.
            #expect(device.store.raw("pq.pin.guarda") == nil && device.store.raw("rk.pin.novo") == nil, "\(name)")
        }
    }

    @Test("Trocar o PIN com a RK de antes, com a troca da RK em andamento e os dados ja na nova: recusa sem mudar nada; com a nova, troca")
    func trocaDePINComARKDeAntes() throws {
        // Com o Face ID ligado, o diario fica de pe ate o rosto: os dados e o slot do PIN ja na RK nova.
        let device = try Device()
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.purge(old)
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        #expect(bytes(new) != bytes(old))
        #expect(device.vault.rotationSteps?.contains(.data) == true)
        let before = ["rk.pin", "pin.kdf", "rk.giro"].map(device.store.raw)
        // A sessao de antes da troca (a RK de antes na mao) pede a troca de PIN.
        #expect(throws: RootKeyVault.Failure.storage) { try device.vault.changePIN(rk: old, newPIN: secure("905128")) }
        #expect(["rk.pin", "pin.kdf", "rk.giro"].map(device.store.raw) == before)
        #expect(device.store.raw("rk.pin.novo") == nil)
        #expect(bytes(try device.vault.unlock(pin: secure(pin))) == bytes(new))
        // O diario que o chaveiro nao le: recusa tambem, com qualquer RK.
        device.store.unknown = ["rk.giro"]
        #expect(throws: RootKeyVault.Failure.storage) { try device.vault.changePIN(rk: new, newPIN: secure("905128")) }
        device.store.unknown = []
        #expect(["rk.pin", "pin.kdf", "rk.giro"].map(device.store.raw) == before)
        // Com a RK nova, a troca de PIN acontece, e o PIN de antes nao abre mais.
        try device.vault.changePIN(rk: new, newPIN: secure("905128"))
        #expect(bytes(try device.vault.unlock(pin: secure("905128"))) == bytes(new))
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try device.vault.unlock(pin: secure(pin)) }
    }

    /// O estado do `dataStepNotWritten`: o rk.pin ja na RK nova, o diario so com o passo `pin`, o rk.bio na de antes. Com um
    /// registro fora da lista de volta na RK de antes (a volta interrompida).
    private func orphanBackOnOld() throws -> (device: Device, old: SecureBytes, new: SecureBytes, orphan: UUID) {
        let device = try Device()
        let old = try device.vault.unlock(pin: secure(pin), opensApp: true)
        let orphan = UUID()
        try device.wallets.save(try WalletSecret.from(phrase: BIP39.canonical(phrase), language: .english), walletID: orphan, rk: old)
        let onOld = try #require(device.store.raw(WalletVault.account(orphan)))
        device.purge(old)
        var crash: (MemoryStore.Snapshot, SoftwareWrapper.Snapshot, Data?)?
        device.store.onMutation = {
            if crash == nil, let raw = device.store.raw("rk.giro"), RotationJournal(raw)?.steps.contains(.pin) == true {
                crash = (device.store.snapshot(), device.wrapper.snapshot(), device.file.data)
            }
        }
        let new = try device.vault.unlock(pin: secure(pin), opensApp: true)
        device.store.onMutation = nil
        let point = try #require(crash)
        device.store.restore(point.0)
        device.wrapper.restore(point.1)
        device.file.data = point.2
        let rawJournal = try #require(device.store.raw("rk.giro"))
        var journal = try #require(RotationJournal(rawJournal))
        journal.steps = [.pin]
        try device.store.update(journal.encoded, account: "rk.giro")
        try device.store.update(onOld, account: WalletVault.account(orphan))
        device.restart()
        #expect(device.wallets.opens(walletID: orphan, rk: old) && !device.wallets.opens(walletID: orphan, rk: new))
        return (device, old, new, orphan)
    }

    @Test("O passo data nao e anotado com um registro fora da lista ainda na RK de antes: ele espera a passagem, a varredura nao o apaga, e no fim abre com a RK nova")
    func registroForaDaListaSeguraOPassoData() throws {
        let (device, old, new, orphan) = try orphanBackOnOld()
        let data = try #require(device.vault.rotationData)
        #expect(!data.listedOpen(with: new))
        // O PIN ja da a nova, mas o `data` nao e anotado: antes era, a troca terminava, e o registro ficava sem chave.
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new))
        #expect(device.vault.rotationSteps == [.pin])
        #expect(device.wallets.opens(walletID: orphan, rk: old))
        // A varredura dos orfaos, com a RK nova e o diario de pe, nao apaga o que a RK nova nao abre.
        #expect(device.wallets.sweepOrphans(listed: Set(device.ids), rk: new, alreadyDone: false) == .retryLater)
        #expect(device.wallets.opens(walletID: orphan, rk: old))
        // O rosto, ainda na RK de antes, passa os dados pelo caminho da queda: o registro vai junto, e a troca termina.
        _ = try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)
        #expect(device.wallets.opens(walletID: orphan, rk: new))
        #expect(data.listedOpen(with: new))
        _ = try device.vault.unlock(pin: secure(pin), opensApp: true)
        _ = try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)
        #expect(device.vault.rotationSteps == nil)
        #expect(device.everythingOpens(with: new) && device.wallets.opens(walletID: orphan, rk: new))
        // Com a troca terminada, a varredura volta a rodar, e o registro (que a RK de hoje abre) fica.
        #expect(device.wallets.sweepOrphans(listed: Set(device.ids), rk: new, alreadyDone: false) == .done)
        #expect(device.wallets.opens(walletID: orphan, rk: new))
    }

    @Test("A listagem do chaveiro que falha vale 'nao' na conferencia do passo data: nada e anotado no escuro")
    func listagemQueFalhaNaoAnota() throws {
        let (device, _, new, orphan) = try orphanBackOnOld()
        // O registro fora da lista ja na nova: so a listagem decide.
        try device.store.delete(WalletVault.account(orphan))
        let data = try #require(device.vault.rotationData)
        #expect(data.listedOpen(with: new))
        device.store.failListing = true
        #expect(!data.listedOpen(with: new))
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new))
        #expect(device.vault.rotationSteps == [.pin])
        device.store.failListing = false
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new))
        #expect(device.vault.rotationSteps?.contains(.data) == true)
    }

    @Test("A guarda parada na segunda volta (pela falha definitiva, ou so pelo teto comum), e depois a troca da RK: o passo pin anda, o slot e regravado no formato de antes, nada hibrido novo nasce, e a troca termina",
          arguments: [true, false])
    func trocaDaRKComAGuardaParada(definitive: Bool) throws {
        let (phone, old) = try ProofDevice.inRound("hibrido hibrido principal")
        let device = phone.device
        if definitive {
            // O principal novo (a ultima chave criada) nao reabre: duas falhas, e o cofre fica so no pendente que provou.
            phone.kem.refuseKeys(createdFrom: phone.kem.created.count - 1)
            phone.reboot()
            _ = try phone.open()
            _ = try phone.open()
        } else {
            // A chave do principal novo sumiu: tres falhas no teto comum, sem a 255.
            device.wrapper.deleteKey(.pin)
            for _ in 0..<3 { _ = try phone.open() }
            #expect(device.store.raw("pq.falhas.pin")?.first == 3)
        }
        #expect(phone.slots == "- hibrido -" && device.vault.postQuantumStalled && !device.vault.postQuantumHeldBack)
        let created = phone.kem.created.count
        device.purge(old)
        let new = try phone.open()
        #expect(bytes(new) != bytes(old))
        #expect(device.vault.rotationSteps == nil && !device.vault.keyRotationStalled)
        #expect(phone.slots == "antes - -" && phone.kem.created.count == created)
        #expect(device.everythingOpens(with: new) && device.nothingOpens(with: old))
        for _ in 0..<2 {
            phone.reboot()
            let again = try phone.open()
            #expect(bytes(again) == bytes(new) && device.everythingOpens(with: again))
        }
        #expect(phone.slots == "antes - -" && phone.kem.created.count == created)
    }

    @Test("A troca da RK com o rk.bio de antes guardado: o rosto nao e regravado ate o hibrido provar, os dois abrem a RK nova pelo diario, e no fim nenhum slot do rosto devolve a RK de antes")
    func trocaDaRKComORostoDeAntesGuardado() throws {
        let phone = try ProofDevice(biometry: true)
        let device = phone.device
        func face() throws -> SecureBytes { try device.vault.unlockWithBiometry(reason: "abrir", opensApp: true) }
        _ = try phone.open()
        _ = try face()
        phone.reboot()
        _ = try phone.open()
        _ = try face()
        let old = try phone.open()
        #expect(bytes(try face()) == bytes(old))
        #expect(HybridWrap.isHybrid(try #require(device.store.raw("rk.bio"))) && device.store.raw("rk.bio.antes") != nil)
        device.purge(old)
        let new = try phone.open()
        #expect(bytes(new) != bytes(old) && device.vault.rotationSteps?.contains(.data) == true)
        // No mesmo boot: o rosto abre (pelo de antes, que o diario leva a RK nova), e nada do rosto e regravado.
        let hybrid = device.store.raw("rk.bio")
        #expect(bytes(try face()) == bytes(new))
        _ = try phone.open()
        #expect(device.store.raw("rk.bio") == hybrid && device.store.raw("rk.bio.novo") == nil && device.store.raw("rk.bio.antes") != nil)
        #expect(device.vault.rotationSteps?.contains(.biometry) == false)
        // Outro boot: o hibrido prova e o de antes sai; o PIN seguinte prepara o rk.bio da RK nova, e o rosto o confere.
        phone.reboot()
        #expect(bytes(try phone.open()) == bytes(new))
        #expect(bytes(try face()) == bytes(new))
        #expect(device.store.raw("rk.bio.antes") == nil)
        for _ in 0..<2 {
            #expect(bytes(try phone.open()) == bytes(new))
            #expect(bytes(try face()) == bytes(new))
        }
        #expect(device.vault.rotationSteps == nil)
        #expect(device.everythingOpens(with: new) && device.nothingOpens(with: old))
        phone.reboot()
        #expect(bytes(try phone.open()) == bytes(new))
        #expect(bytes(try face()) == bytes(new))
    }

    @Test("No teto, com os metadados ja na RK nova: o registro fora da lista que NENHUMA das duas RKs abre nao segura o passo data; o que ainda abre com a de antes segura")
    func registroDeCofreAnteriorNaoSeguraNoTeto() throws {
        // O registro fora da lista na RK de antes: no teto, o rosto (com as duas RKs na mao) nao anota.
        let (alive, _, aliveNew, aliveOrphan) = try orphanBackOnOld()
        for _ in 0..<3 { alive.vault.countPostQuantumFailure(.rotation) }
        #expect(bytes(try alive.vault.unlockWithBiometry(reason: "abrir", opensApp: true)) == bytes(aliveNew))
        #expect(alive.vault.rotationSteps == [.pin])
        #expect(alive.store.raw(WalletVault.account(aliveOrphan)) != nil)

        // O registro de um cofre anterior (outra RK, que nao existe mais): nenhuma das duas abre.
        let (device, old, new, orphan) = try orphanBackOnOld()
        let stranger = try SecureBytes.random(count: 32)
        let other = MemoryStore()
        try WalletVault(store: other).save(try WalletSecret.from(phrase: BIP39.canonical(phrase), language: .english), walletID: orphan, rk: stranger)
        try device.store.update(try #require(other.raw(WalletVault.account(orphan))), account: WalletVault.account(orphan))
        #expect(!device.wallets.opens(walletID: orphan, rk: old) && !device.wallets.opens(walletID: orphan, rk: new))
        for _ in 0..<3 { device.vault.countPostQuantumFailure(.rotation) }
        // So com a RK nova (o PIN, que ja a da), nao da para saber: segue sem anotar.
        #expect(bytes(try device.vault.unlock(pin: secure(pin), opensApp: true)) == bytes(new))
        #expect(device.vault.rotationSteps == [.pin])
        #expect(throws: RootKeyVault.Failure.storage) { try device.vault.changePIN(rk: new, newPIN: secure("905128")) }
        // O rosto ainda abre a de antes: com as duas, o registro morto nao conta, e o `data` e anotado.
        #expect(bytes(try device.vault.unlockWithBiometry(reason: "abrir", opensApp: true)) == bytes(new))
        #expect(device.vault.rotationSteps?.contains(.data) == true)
        try device.vault.changePIN(rk: new, newPIN: secure("905128"))
        #expect(bytes(try device.vault.unlock(pin: secure("905128"))) == bytes(new))
        // O registro morto continua la: quem o tira e a varredura, depois de a troca terminar.
        #expect(device.store.raw(WalletVault.account(orphan)) != nil)
    }

    @Test("A troca da RK com o rk.and de antes guardado (Super Security): o rk.and nao e regravado ate o hibrido provar, os dois registros abrem a RK nova pelo diario, e no fim nenhum registro devolve a RK de antes")
    func trocaDaRKComOSuperSecurityNaGuarda() throws {
        let phone = try ProofDevice(biometry: true)
        let device = phone.device
        func open() throws -> SecureBytes {
            try device.vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp, upgradeReason: "reforcar")
        }
        try device.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        _ = try open()
        phone.reboot()
        let old = try open()
        let guarded = try #require(device.store.raw("rk.and"))
        #expect(try device.vault.readHardened().header.hybrid && device.store.raw("rk.and.antes") != nil)
        device.purge(old)
        let new = try open()
        #expect(bytes(new) != bytes(old))
        // Os dados passaram; o rk.and e o de antes guardado ficam como estavam, na RK de antes, que o diario leva a nova.
        #expect(device.vault.rotationSteps == [.data])
        #expect(device.store.raw("rk.and") == guarded && device.store.raw("rk.and.antes") != nil)
        #expect(device.everythingOpens(with: new))
        #expect(bytes(try open()) == bytes(new))
        #expect(device.vault.rotationSteps == [.data])
        // Outro boot: o hibrido prova, o de antes sai, e so entao a troca da RK regrava o rk.and e termina.
        phone.reboot()
        #expect(bytes(try open()) == bytes(new))
        #expect(device.store.raw("rk.and.antes") == nil)
        #expect(bytes(try open()) == bytes(new))
        #expect(device.vault.rotationSteps == nil)
        #expect(device.everythingOpens(with: new) && device.nothingOpens(with: old))
        phone.reboot()
        #expect(bytes(try open()) == bytes(new))
        #expect(device.everythingOpens(with: new))
    }

    @Test("A troca da RK com a guarda do Super Security: queda em cada gravacao, com o hibrido reabrindo ou nao no meio; todo destravar da uma RK que abre tudo, e a troca termina",
          arguments: [false, true])
    func quedaNaTrocaDaRKComAGuardaDoSuperSecurity(broken: Bool) throws {
        let phone = try ProofDevice(biometry: true)
        let device = phone.device
        func open() throws -> SecureBytes {
            try device.vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp, upgradeReason: "reforcar")
        }
        try device.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        _ = try open()
        phone.reboot()
        let old = try open()
        #expect(device.store.raw("rk.and.antes") != nil)
        device.purge(old)
        var crashes: [(MemoryStore.Snapshot, SoftwareWrapper.Snapshot, Data?)] = [(device.store.snapshot(), device.wrapper.snapshot(), device.file.data)]
        let capture = { crashes.append((device.store.snapshot(), device.wrapper.snapshot(), device.file.data)) }
        device.store.onMutation = capture
        device.wrapper.onMutation = capture
        device.file.onWrite = capture
        let new = try open()
        if broken { phone.kem.rebootRefusingStoredKeys() }
        phone.reboot()
        for _ in 0..<4 { #expect(bytes(try open()) == bytes(new)) }
        device.store.onMutation = nil
        device.wrapper.onMutation = nil
        device.file.onWrite = nil
        #expect(device.vault.rotationSteps == nil && device.store.raw("rk.and.antes") == nil && crashes.count > 15)
        #expect(try device.vault.readHardened().header.hybrid == !broken)
        #expect(device.everythingOpens(with: new) && device.nothingOpens(with: old))

        for (index, crash) in crashes.enumerated() {
            let name = "\(broken ? "sem reabrir" : "reabrindo"), queda \(index)"
            device.store.restore(crash.0)
            device.wrapper.restore(crash.1)
            device.file.data = crash.2
            phone.restart()
            do {
                for _ in 0..<3 { #expect(device.everythingOpens(with: try open()), "\(name)") }
                phone.reboot()
                for _ in 0..<3 { #expect(device.everythingOpens(with: try open()), "\(name)") }
                phone.reboot()
                let settled = try open()
                #expect(device.everythingOpens(with: settled), "\(name)")
                #expect(device.vault.rotationSteps == nil, "\(name)")
                if bytes(settled) != bytes(old) { #expect(device.nothingOpens(with: old), "\(name)") }
            } catch {
                Issue.record("\(name): nao abriu (\(error))")
                continue
            }
            #expect(device.store.raw("rk.and.antes") == nil, "\(name)")
        }
    }

    @Test("Com o interruptor da migracao desligado, a troca da RK num iPhone com o iOS 26 nao cria nada pos-quantico")
    func trocaDaRKComOInterruptorDesligado() throws {
        let phone = try ProofDevice(biometry: true)
        let device = phone.device
        func open() throws -> SecureBytes {
            device.vault.postQuantumMigrationEnabled = false
            return try device.vault.unlock(pin: secure(pin), opensApp: true)
        }
        func face() throws -> SecureBytes {
            device.vault.postQuantumMigrationEnabled = false
            return try device.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)
        }
        let old = try open()
        _ = try face()
        phone.reboot()
        _ = try open()
        device.purge(old)
        let new = try open()
        #expect(bytes(new) != bytes(old))
        #expect(bytes(try face()) == bytes(new))
        #expect(bytes(try open()) == bytes(new))
        #expect(bytes(try face()) == bytes(new))
        #expect(device.vault.rotationSteps == nil)
        #expect(device.everythingOpens(with: new) && device.nothingOpens(with: old))
        #expect(phone.kem.created.isEmpty && phone.kem.decapsulations == 0)
        #expect(try device.store.accounts(prefix: "pq.") == [])
    }
}
