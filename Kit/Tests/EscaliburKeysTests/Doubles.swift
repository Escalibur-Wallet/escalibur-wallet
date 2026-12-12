#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import EscaliburCore
import Foundation
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
import Testing
@testable import EscaliburKeys

/// As suites que criam um contexto de autenticacao do sistema de verdade (o `SecureEnclaveWrapper` sobre o duble do chaveiro, o
/// Secure Enclave deste Mac, o contexto mudo do chaveiro), uma de cada vez. O servico de autenticacao do Mac as vezes demora ou
/// nao responde, e a chamada e sincrona: com varias em paralelo, as threads do pool cooperativo ficavam todas presas nele e a
/// suite inteira (e os testes async dos outros modulos) parava (08/12/2026). Nenhum outro teste do modulo chama esse servico:
/// o cofre dos testes recebe o estado da biometria de dubles, e o `SoftwareWrapper` usa um contexto falso.
/// Com o servico do Mac travado, `ESCALIBUR_SEM_AUTENTICACAO=1` deixa estas suites de fora (aparecem como puladas).
@Suite("Servico de autenticacao do sistema, uma suite de cada vez", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["ESCALIBUR_SEM_AUTENTICACAO"].map { _ in false } ?? true,
                "ESCALIBUR_SEM_AUTENTICACAO: sem o servico de autenticacao do Mac"))
struct SystemAuthenticationSuites {}

/// A espera bloqueante de um teste (o semaforo, o grupo), numa thread propria: a funcao de teste so suspende, e nenhuma thread
/// do pool cooperativo fica presa esperando.
func waitOffPool(_ semaphore: DispatchSemaphore, timeout: DispatchTime = .distantFuture) async -> DispatchTimeoutResult {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: semaphore.wait(timeout: timeout)) }
    }
}

func waitOffPool(_ group: DispatchGroup, timeout: DispatchTime = .distantFuture) async -> DispatchTimeoutResult {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: group.wait(timeout: timeout)) }
    }
}

#if canImport(LocalAuthentication)
/// O contexto do rosto do `SoftwareWrapper`: um objeto so para ser reconhecido e dizer que vai sem interface. Nunca fala com o
/// servico de autenticacao do sistema (a propriedade de verdade e uma chamada sincrona a ele).
final class FakeFaceContext: LAContext, @unchecked Sendable {
    private var muted = false
    override var interactionNotAllowed: Bool {
        get { muted }
        set { muted = newValue }
    }
}
#endif

/// Armazenamento em memoria. Simula a recusa por senha de aplicativo comparando a
/// credencial, o que o chaveiro real faz por dentro. `enforcesApplicationPassword`
/// desligado simula o pior caso: a senha de aplicativo ser so uma regra de acesso que
/// quem executa codigo no aparelho contorna. `unknown` simula o chaveiro que nao
/// consegue responder.
final class MemoryStore: SecretStore, @unchecked Sendable {
    private var items: [String: (Data, ItemProtection, Data?)] = [:]
    private let lock = NSLock()
    /// Credencial usada pela proxima leitura ou gravacao com senha de aplicativo.
    var pendingCredential: Data?
    var enforcesApplicationPassword = true
    /// A senha de aplicativo errada responde "precisa de interface", como alguns iOS (B7).
    var wrongPasswordAsInteraction = false
    /// O iPhone trava ao ler o item com senha de aplicativo: dali em diante o chaveiro nao le
    /// nem grava, ate `locked` voltar a falso (B7).
    var locksOnApplicationPassword = false
    var locked = false
    var unknown: Set<String> = []
    /// Contas cuja exclusao ou alteracao falha (disco cheio, chaveiro mudo).
    var failDeleting: Set<String> = []
    var failUpdating: Set<String> = []
    /// Contas cuja gravacao de um item novo falha.
    var failAdding: Set<String> = []

    func protection(_ account: String) -> ItemProtection? {
        lock.lock(); defer { lock.unlock() }
        return items[account]?.1
    }

    func read(_ account: String, context: LAContext?) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        if locked { throw StoreError.interactionNotAllowed }
        if unknown.contains(account) { throw StoreError.unexpected(errSecInteractionNotAllowed) }
        guard let (data, protection, credential) = items[account] else { return nil }
        if protection == .applicationPassword, locksOnApplicationPassword {
            locked = true
            throw StoreError.interactionNotAllowed
        }
        if enforcesApplicationPassword, protection == .applicationPassword, credential != pendingCredential {
            throw wrongPasswordAsInteraction ? StoreError.interactionNotAllowed : StoreError.authenticationFailed
        }
        return data
    }

    func add(_ data: Data, account: String, protection: ItemProtection, context: LAContext?) throws {
        lock.lock()
        if failAdding.contains(account) { lock.unlock(); throw StoreError.unexpected(errSecIO) }
        guard items[account] == nil else { lock.unlock(); throw StoreError.unexpected(errSecDuplicateItem) }
        items[account] = (data, protection, protection == .applicationPassword ? pendingCredential : nil)
        let hook = onMutation
        lock.unlock()
        hook?()
    }

    /// Chamado depois de cada gravacao, alteracao ou exclusao: a queda do processo bem ali (`snapshot`).
    var onMutation: (() -> Void)?

    /// O chaveiro inteiro agora: o que sobra se o processo cair neste instante.
    struct Snapshot { fileprivate let items: [String: (Data, ItemProtection, Data?)]; fileprivate let storageKey: Int }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(items: items, storageKey: storageKeyGeneration)
    }

    func restore(_ snapshot: Snapshot) {
        lock.lock(); defer { lock.unlock() }
        items = snapshot.items
        storageKeyGeneration = snapshot.storageKey
    }

    /// O Android: a chave dos arquivos do cofre, trocavel (`rotateStorageKey`). Desligado, o chaveiro do iPhone.
    var simulatesStorageKey = false
    var failRotatingStorageKey = false
    private(set) var storageKeyGeneration = 0
    var rotatesStorageKey: Bool { simulatesStorageKey }

    /// As contas que a ultima troca recebeu.
    private(set) var rotatedAccounts: [String] = []

    /// Quantas vezes a troca da chave dos arquivos foi tentada.
    private(set) var rotateStorageKeyCalls = 0

    func rotateStorageKey(accounts: [String]) throws {
        lock.lock()
        rotateStorageKeyCalls += 1
        if failRotatingStorageKey { lock.unlock(); throw StoreError.unexpected(errSecIO) }
        storageKeyGeneration += 1
        rotatedAccounts = accounts
        let hook = onMutation
        lock.unlock()
        hook?()
    }

    /// Chamado depois de cada alteracao gravada: o que acontece entre o update e a leitura de
    /// volta.
    var onUpdate: ((String) -> Void)?

    func update(_ data: Data, account: String) throws {
        lock.lock()
        if locked { lock.unlock(); throw StoreError.interactionNotAllowed }
        if failUpdating.contains(account) { lock.unlock(); throw StoreError.unexpected(errSecIO) }
        guard let existing = items[account] else { lock.unlock(); throw StoreError.unexpected(errSecItemNotFound) }
        items[account] = (data, existing.1, existing.2)
        let hook = onUpdate
        let mutation = onMutation
        lock.unlock()
        hook?(account)
        mutation?()
    }

    /// Contas que, depois de apagadas, a sonda passa a responder "nao sei" (o chaveiro que nao conseguiu dizer).
    var unknownAfterDelete: Set<String> = []

    /// Contas cuja exclusao responde sucesso e nao apaga nada: a sonda continua dizendo que existe.
    var keepAfterDelete: Set<String> = []

    func delete(_ account: String) throws {
        lock.lock()
        if failDeleting.contains(account) { lock.unlock(); throw StoreError.unexpected(errSecIO) }
        if keepAfterDelete.contains(account) { lock.unlock(); return }
        let existed = items[account] != nil
        items[account] = nil
        if unknownAfterDelete.contains(account) { unknown.insert(account) }
        let hook = onMutation
        lock.unlock()
        if existed { hook?() }
    }

    func deleteAll() throws {
        lock.lock(); defer { lock.unlock() }
        items.removeAll()
    }

    func exists(_ account: String) -> Bool { probe(account) == .present }

    func probe(_ account: String) -> ItemState {
        lock.lock(); defer { lock.unlock() }
        if unknown.contains(account) { return .unknown }
        return items[account] != nil ? .present : .absent
    }

    func applicationPasswordContext(_ password: SecureBytes) throws -> LAContext? {
        lock.lock(); defer { lock.unlock() }
        pendingCredential = password.withUnsafeBytes { Data($0) }
        return nil
    }

    /// A listagem falha (o chaveiro nao respondeu): erro, nunca lista vazia.
    var failListing = false

    func accounts(prefix: String) throws -> [String] {
        lock.lock(); defer { lock.unlock() }
        if failListing { throw StoreError.interactionNotAllowed }
        return items.keys.filter { $0.hasPrefix(prefix) }.sorted()
    }

    /// O conteudo cru de um item, como o veria quem copiasse o chaveiro.
    func raw(_ account: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return items[account]?.0
    }
}

/// A ML-KEM-1024 em software no lugar da do Secure Enclave: cada chave so existe neste objeto, como a do SE so existe no chip
/// deste aparelho. Outro `SoftwareKEM` e outro aparelho: nada do primeiro abre nele. O encapsulado diferente do gravado da um
/// segredo qualquer, como a rejeicao implicita da ML-KEM.
final class SoftwareKEM: PostQuantumKEM, @unchecked Sendable {
    private var keys: [Data: (encapsulated: Data, shared: Data, access: HybridWrap.Access)] = [:]
    private let lock = NSLock()
    /// A ML-KEM que falha ao abrir (o chip que cria a chave e nao a abre).
    var failDecapsulating = false
    /// As chaves que o chip deixou de reabrir (o reinicio que nao devolve a `dataRepresentation` guardada).
    private var refused: Set<Data> = []

    /// As chaves na ordem em que nasceram (o indice e o de `created`).
    private var order: [Data] = []

    /// O reinicio depois do qual o chip recusa toda chave criada ate aqui. As criadas depois abrem.
    func rebootRefusingStoredKeys() {
        lock.lock(); defer { lock.unlock() }
        refused.formUnion(keys.keys)
    }

    /// O chip deixa de reabrir so as chaves criadas a partir da de indice `index` (uma versao do sistema que cria mal).
    func refuseKeys(createdFrom index: Int) {
        lock.lock(); defer { lock.unlock() }
        refused.formUnion(order.dropFirst(max(index, 0)))
    }

    /// A recusa era passageira: o chip volta a reabrir tudo o que guardou.
    func acceptStoredKeysAgain() {
        lock.lock(); defer { lock.unlock() }
        refused.removeAll()
    }
    /// A ML-KEM que falha ao criar.
    var failCreating = false
    /// A ML-KEM que falha ao criar so a chave deste acesso (a do rosto, por exemplo).
    var failCreatingAccess: Set<HybridWrap.Access> = []
    private(set) var decapsulations = 0
    private(set) var created: [HybridWrap.Access] = []
    /// A ML-KEM do rosto que pediria o proprio Face ID (o contexto de fora nao serviria para ela): sem interface, recusa como
    /// o LocalAuthentication.
    var asksOwnFace = false
    /// O contexto que cada abertura da chave do rosto recebeu: qual objeto e se ia sem interface.
    private(set) var faceContexts: [(id: ObjectIdentifier?, muted: Bool)] = []

    private static func random(_ count: Int) throws -> Data { try SecureBytes.random(count: count).withUnsafeBytes { Data($0) } }

    func encapsulateToNewKey(access: HybridWrap.Access) throws -> (keyData: Data, encapsulated: Data, shared: SymmetricKey) {
        lock.lock(); defer { lock.unlock() }
        if failCreating || failCreatingAccess.contains(access) { throw EnclaveError.unavailable }
        let keyData = try Self.random(1921)
        let encapsulated = try Self.random(PostQuantumLayer.encapsulatedLength)
        let shared = try Self.random(32)
        keys[keyData] = (encapsulated, shared, access)
        order.append(keyData)
        created.append(access)
        return (keyData, encapsulated, SymmetricKey(data: shared))
    }

    func decapsulate(_ encapsulated: Data, keyData: Data, access: HybridWrap.Access, context: LAContext?) throws -> SymmetricKey {
        lock.lock(); defer { lock.unlock() }
        decapsulations += 1
        if access == .biometry {
            // Fora da Apple o contexto nao tem `interactionNotAllowed` (`ForaDaApple.LAContext`): conta como mudo.
            #if canImport(LocalAuthentication)
            let muted = context?.interactionNotAllowed ?? true
            #else
            let muted = true
            #endif
            faceContexts.append((context.map(ObjectIdentifier.init), muted))
            // A chave com `.biometryCurrentSet` sem um contexto que ja passou pelo rosto pediria interface.
            if context == nil || asksOwnFace {
                #if canImport(LocalAuthentication)
                throw LAError(.notInteractive)
                #else
                throw EnclaveError.cancelled
                #endif
            }
        }
        if failDecapsulating { throw EnclaveError.failed("ml-kem") }
        if refused.contains(keyData) { throw EnclaveError.failed("a chave guardada nao reabriu") }
        guard let entry = keys[keyData], entry.access == access else { throw EnclaveError.failed("chave ml-kem de outro aparelho") }
        guard entry.encapsulated == encapsulated else { return SymmetricKey(size: .bits256) }
        return SymmetricKey(data: entry.shared)
    }
}

/// Embrulho em software no lugar do Secure Enclave. `refuseBiometry` simula o Face ID
/// recusado (cancelar, rosto nao reconhecido, bloqueio temporario do sistema).
final class SoftwareWrapper: KeyWrapper, @unchecked Sendable {
    private var keys: [WrapSlot: P256.KeyAgreement.PrivateKey] = [:]
    /// A senha de aplicativo de cada chave do PIN, conferida no desembrulho como o SE faz.
    private var passwords: [WrapSlot: Data] = [:]
    private let lock = NSLock()
    var refuseBiometry = false
    /// Recusa o rosto so nestes slots (a segunda confirmacao de uma transicao).
    var refuseSlots: Set<WrapSlot> = []
    /// Quantas vezes cada chave foi usada para abrir: no slot biometrico, quantas vezes
    /// o Face ID apareceu.
    private(set) var unwrapCount: [WrapSlot: Int] = [:]
    var unknownKeys: Set<WrapSlot> = []
    /// Recusa o rosto a partir da enesima abertura deste slot (a confirmacao, nao a
    /// autorizacao).
    var refuseFrom: (slot: WrapSlot, count: Int)?
    /// Quantas vezes o Face ID apareceu, em qualquer chave biometrica. A vigia, aberta na
    /// mesma sessao, nao conta.
    private(set) var faces = 0
    /// Recusa o rosto a partir do enesimo Face ID (contado em `faces`).
    var refuseFaceFrom: Int?
    /// Chamado com o Face ID "na tela", antes de ele responder e fora da trava do embrulho: o teste
    /// segura o rosto ali, como o dono que ainda nao olhou para o celular.
    var duringFace: (@Sendable () -> Void)?
    /// A vigia nao responde na mesma sessao: o contexto que nao serve para a outra chave.
    var watchUnknown = false
    /// Chaves cuja exclusao nao acontece: a queda antes da limpeza.
    var failDeletingKeys: Set<WrapSlot> = []
    /// O SE recusa abrir com estas chaves por um erro que nao vem do Face ID (a chave que
    /// existe e nao serve, como depois de uma redefinicao do Face ID interrompida).
    var failSlots: Set<WrapSlot> = []
    /// A ML-KEM da camada pos-quantica: com ela, os slots de `HybridWrap.slots` embrulham no formato hibrido (o iPhone com
    /// iOS 26). Nil: so o ECIES, como as versoes de antes.
    var postQuantum: (any PostQuantumKEM)?
    /// O embrulho do rosto pede a biometria tambem (o Android, com a chave AES do rosto): conta em `faces` e pode ser recusado.
    var wrapAsksFace = false
    /// O que o cofre pediu da migracao, na ordem (`prepare`, `finish`, `abandon`, `fallback`).
    private(set) var upgradeSteps: [String] = []
    /// Quantas vezes a troca da chave do rosto por uma do TEE (o Android) pode acontecer.
    var fallbacksAvailable = 0
    /// Quantas aberturas pelo rosto de um embrulho no formato novo falham por um erro que nao e o rosto (a AES do StrongBox que
    /// nao abre o que cifrou).
    var failFaceChecks = 0
    /// O contexto do ultimo rosto: o mesmo objeto vai para a ML-KEM do rosto e para a vigia, como no SE.
    private var faceContext: LAContext?
    /// O texto de cada pedido de rosto, na ordem (abrir e, no Android, embrulhar).
    private(set) var faceReasons: [String] = []

    var biometryWrapAsksFace: Bool { wrapAsksFace }

    func fallBackUpgradeKey(_ slot: WrapSlot) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard slot == .biometry, fallbacksAvailable > 0 else { return false }
        fallbacksAvailable -= 1
        upgradeSteps.append("fallback")
        return true
    }

    /// O formato escolhido por quem chama: hibrido sem a ML-KEM agora e `unavailable`, como no SE.
    func wrap(_ secret: SecureBytes, slot: WrapSlot, label: Data?, password: Data, postQuantum: Bool) throws -> Data {
        lock.lock()
        guard slot.usesPassword, passwords[slot] == password else {
            lock.unlock()
            Issue.record("embrulho do slot do PIN sem a senha dele")
            throw EnclaveError.wrongPassword
        }
        lock.unlock()
        return try wrapAny(secret, slot: slot, plan: postQuantum)
    }

    func wrap(_ secret: SecureBytes, slot: WrapSlot, reason: String, postQuantum: Bool) throws -> Data {
        if wrapAsksFace { lock.lock(); noteReason(reason, slot); lock.unlock() }
        try askFaceToWrap(slot)
        return try wrapAny(secret, slot: slot, plan: postQuantum)
    }

    private func askFaceToWrap(_ slot: WrapSlot) throws {
        guard wrapAsksFace, slot.usesBiometry else { return }
        duringFace?()
        lock.lock()
        faces += 1
        let refused = refuseBiometry || refuseSlots.contains(slot) || (refuseFaceFrom.map { faces >= $0 } ?? false)
        lock.unlock()
        if refused { throw EnclaveError.cancelled }
    }

    private func noteReason(_ reason: String?, _ slot: WrapSlot) {
        if slot.usesBiometry, let reason { faceReasons.append(reason) }
    }

    /// O teste da ML-KEM que falha (o aparelho bloqueado, por exemplo): abre o que ja e hibrido, e nao fecha nada novo nele.
    var sealingBroken = false

    func upgradesWraps(_ slot: WrapSlot) -> Bool { postQuantum != nil && !sealingBroken && HybridWrap.slots.contains(slot) }

    /// O iPhone: o formato novo so depois do canario entre boots. Falso (o padrao dos testes de antes do canario): o formato
    /// novo vale assim que o aparelho o grava, como no Android.
    var needsBootProof = false
    var postQuantumNeedsBootProof: Bool { needsBootProof }

    func sealPostQuantumCanary(_ secret: SecureBytes) throws -> Data {
        guard !sealingBroken, let postQuantum else { throw EnclaveError.unavailable }
        let layer = try PostQuantumLayer.seal(secret, slot: .pin, kem: postQuantum)
        defer { layer.wipe() }
        return layer.withUnsafeBytes { Data($0) }
    }

    /// O erro com que abrir o canario dos slots do PIN falha (o aparelho que travou no meio, a ML-KEM indisponivel).
    var canaryOpenError: EnclaveError?
    /// Quantas aberturas ainda falham com `canaryOpenError`; nil, todas. Com 1, so a do canario guardado falha, e a da chave
    /// de teste que o cofre cria logo depois (a sonda) abre: o chip que responde.
    var canaryOpenErrorBudget: Int?

    func openPostQuantumCanary(_ blob: Data) throws -> SecureBytes {
        if let canaryOpenError {
            lock.lock()
            let fails = canaryOpenErrorBudget.map { $0 > 0 } ?? true
            if let left = canaryOpenErrorBudget, left > 0 { canaryOpenErrorBudget = left - 1 }
            lock.unlock()
            if fails { throw canaryOpenError }
        }
        guard let postQuantum else { throw EnclaveError.unavailable }
        return try PostQuantumLayer.open(SecureBytes.from(Array(blob)), slot: .pin, kem: postQuantum, context: nil)
    }

    func prepareUpgrade(_ slot: WrapSlot) throws {
        lock.lock(); defer { lock.unlock() }
        upgradeSteps.append("prepare")
    }

    func finishUpgrade(_ slot: WrapSlot) {
        lock.lock(); defer { lock.unlock() }
        upgradeSteps.append("finish")
    }

    func abandonUpgrade(_ slot: WrapSlot) {
        lock.lock(); defer { lock.unlock() }
        upgradeSteps.append("abandon")
    }

    func wrap(_ secret: SecureBytes, slot: WrapSlot, reason: String) throws -> Data {
        try askFaceToWrap(slot)
        return try wrap(secret, slot: slot)
    }

    /// O que o SEP faz quando o cadastro de rostos muda: as chaves `.biometryCurrentSet`
    /// deixam de existir. A `.biometryAny` (`kand.qualquer`) continua.
    func invalidateBiometry() {
        lock.lock(); defer { lock.unlock() }
        for slot in WrapSlot.allCases where slot.followsEnrollment { keys[slot] = nil }
    }

    func unwrap(_ blob: Data, slot: WrapSlot, reason: String, watching watch: Data, with watchSlot: WrapSlot) throws -> (SecureBytes, WatchResult) {
        let opened = try unwrap(blob, slot: slot, reason: reason)
        lock.lock(); defer { lock.unlock() }
        if watchUnknown { return (opened, .unknown) }
        guard let key = keys[watchSlot] else { return (opened, .gone) }
        unwrapCount[watchSlot, default: 0] += 1
        // A chave existe mas nao abre esta camada (outra geracao): o SE devolveria um erro
        // que nao se classifica.
        guard let parts = try? HybridWrap.split(watch), let plain = try? Self.open(parts.body, key: key) else { return (opened, .unknown) }
        guard parts.hybrid else { return (opened, .opened(plain)) }
        defer { plain.wipe() }
        // A vigia hibrida (o rk.bio.novo): a camada de dentro no mesmo contexto do rosto, mudo.
        guard HybridWrap.slots.contains(watchSlot), let postQuantum,
              let inner = try? PostQuantumLayer.open(plain, slot: watchSlot, kem: postQuantum, context: faceContext) else { return (opened, .unknown) }
        return (opened, .opened(inner))
    }

    func probeKey(_ slot: WrapSlot) -> ItemState {
        lock.lock(); defer { lock.unlock() }
        if unknownKeys.contains(slot) { return .unknown }
        return keys[slot] != nil ? .present : .absent
    }
    /// Faz a criacao da chave deste slot falhar (para o teste da migracao interrompida).
    var failCreating: WrapSlot?

    func createKey(_ slot: WrapSlot, password: Data) throws {
        lock.lock()
        if slot == failCreating { lock.unlock(); throw EnclaveError.unavailable }
        keys[slot] = P256.KeyAgreement.PrivateKey()
        passwords[slot] = password
        let hook = onMutation
        lock.unlock()
        hook?()
    }

    /// Chamado depois de cada chave criada ou apagada: a queda do processo bem ali.
    var onMutation: (() -> Void)?

    /// As chaves do chip agora.
    struct Snapshot { fileprivate let keys: [WrapSlot: P256.KeyAgreement.PrivateKey]; fileprivate let passwords: [WrapSlot: Data] }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(keys: keys, passwords: passwords)
    }

    func restore(_ snapshot: Snapshot) {
        lock.lock(); defer { lock.unlock() }
        keys = snapshot.keys
        passwords = snapshot.passwords
    }

    /// O Keystore do Android com o celular bloqueado: a chave do PIN nao avalia a senha.
    var lockedPasswordKeys = false
    /// O Keystore do Android que falha antes de devolver a semente do PIN (o `NAO_AVALIADO` do `Cofre.semente`, que o
    /// `KeystoreWrapper` leva a `notEvaluated`): o erro de comunicacao do chip, com o PIN certo ou errado.
    var unevaluatedPasswordKeys = false
    /// O Android: o modo calculadora nao anda junto com o Super Security (`KeystoreWrapper.allowsCalculatorTicket`).
    var calculatorTicketAllowed = true
    var allowsCalculatorTicket: Bool { calculatorTicketAllowed }

    func unwrap(_ blob: Data, slot: WrapSlot, password: Data) throws -> SecureBytes {
        lock.lock()
        if lockedPasswordKeys { lock.unlock(); throw EnclaveError.locked }
        if unevaluatedPasswordKeys { lock.unlock(); throw EnclaveError.notEvaluated }
        guard keys[slot] != nil else { lock.unlock(); throw EnclaveError.keyMissing }
        guard passwords[slot] == password else { lock.unlock(); throw EnclaveError.wrongPassword }
        lock.unlock()
        return try unwrapAny(blob, slot: slot, reason: nil, passwordAccepted: true)
    }

    func password(_ slot: WrapSlot) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return passwords[slot]
    }

    func createKey(_ slot: WrapSlot) throws {
        lock.lock()
        if slot == .device, keys[.device] != nil { lock.unlock(); throw EnclaveError.failed("chave do aparelho ja existe") }
        keys[slot] = P256.KeyAgreement.PrivateKey()
        let hook = onMutation
        lock.unlock()
        hook?()
    }

    /// Como o do SE: quem nao sabe dizer responde que nao tem.
    func hasKey(_ slot: WrapSlot) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !unknownKeys.contains(slot) && keys[slot] != nil
    }

    func deleteKey(_ slot: WrapSlot) {
        lock.lock()
        if failDeletingKeys.contains(slot) { lock.unlock(); return }
        let existed = keys[slot] != nil
        keys[slot] = nil
        passwords[slot] = nil
        let hook = onMutation
        lock.unlock()
        if existed { hook?() }
    }

    /// O do chip pede a senha para buscar a chave do PIN: aqui, sem ela, e falha de teste.
    func wrap(_ secret: SecureBytes, slot: WrapSlot, password: Data) throws -> Data {
        lock.lock()
        guard slot.usesPassword, passwords[slot] == password else {
            lock.unlock()
            Issue.record("embrulho do slot do PIN sem a senha dele")
            throw EnclaveError.wrongPassword
        }
        lock.unlock()
        return try wrapAny(secret, slot: slot)
    }

    func wrap(_ secret: SecureBytes, slot: WrapSlot) throws -> Data {
        if slot.usesPassword {
            Issue.record("o slot do PIN embrulhado sem a senha: no iPhone, o iOS pedia a senha na tela")
            throw EnclaveError.failed("o slot do PIN embrulha com a senha")
        }
        return try wrapAny(secret, slot: slot)
    }

    private func wrapAny(_ secret: SecureBytes, slot: WrapSlot, plan: Bool? = nil) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard let key = keys[slot] else { throw EnclaveError.keyMissing }
        // A invariante da kand.qualquer, vigiada em todo teste: ela so embrulha o miolo, o ECIES
        // de uma kand.pin, nunca a RK nem outra coisa (o verificar.sh so ve o literal).
        if slot == .hardenedBiometryAny {
            let isMiddle = [WrapSlot.hardenedPINA, .hardenedPINB].contains { pinSlot in
                guard let pinKey = keys[pinSlot] else { return false }
                return secret.withUnsafeData { (try? Self.openOuter($0, key: pinKey)) != nil }
            }
            guard secret.count > 32, isMiddle else {
                Issue.record("a kand.qualquer embrulhou algo que nao e o miolo da kand.pin (\(secret.count) bytes)")
                throw EnclaveError.failed("kand.qualquer so embrulha o miolo")
            }
        }
        let kem: (any PostQuantumKEM)?
        switch plan {
        case nil: kem = HybridWrap.slots.contains(slot) && !sealingBroken ? postQuantum : nil
        case true?:
            guard HybridWrap.slots.contains(slot), !sealingBroken, let postQuantum else { throw EnclaveError.unavailable }
            kem = postQuantum
        case false?: kem = nil
        }
        if let kem {
            let layer = try PostQuantumLayer.seal(secret, slot: slot, kem: kem)
            defer { layer.wipe() }
            return HybridWrap.framed(try Self.seal(layer, key: key))
        }
        return try Self.seal(secret, key: key)
    }

    private static func seal(_ secret: SecureBytes, key: P256.KeyAgreement.PrivateKey) throws -> Data {
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: key.publicKey)
        let symmetric = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("wrap".utf8), outputByteCount: 32)
        let sealed = try secret.withUnsafeData { try ChaChaPoly.seal($0, using: symmetric) }
        return ephemeral.publicKey.x963Representation + sealed.combined
    }

    func unwrap(_ blob: Data, slot: WrapSlot, reason: String?) throws -> SecureBytes {
        try unwrapAny(blob, slot: slot, reason: reason, passwordAccepted: false)
    }

    private func unwrapAny(_ blob: Data, slot: WrapSlot, reason: String?, passwordAccepted: Bool) throws -> SecureBytes {
        if slot.usesBiometry, reason != nil { duringFace?() }
        lock.lock(); defer { lock.unlock() }
        guard let key = keys[slot] else { throw EnclaveError.keyMissing }
        unwrapCount[slot, default: 0] += 1
        if slot.usesBiometry, reason != nil { faces += 1 }
        noteReason(reason, slot)
        if failSlots.contains(slot) { throw EnclaveError.failed("desembrulho") }
        if slot.usesBiometry, refuseBiometry || refuseSlots.contains(slot) { throw EnclaveError.cancelled }
        if slot.usesBiometry, let refuseFaceFrom, faces >= refuseFaceFrom { throw EnclaveError.cancelled }
        if let refuseFrom, refuseFrom.slot == slot, unwrapCount[slot, default: 0] >= refuseFrom.count { throw EnclaveError.cancelled }
        if slot == .biometry, reason != nil, failFaceChecks > 0, HybridWrap.isHybrid(blob) {
            failFaceChecks -= 1
            throw EnclaveError.failed("a AES do rosto nao abriu")
        }
        let (body, hybrid) = try HybridWrap.split(blob)
        let outer = try Self.open(body, key: key)
        // O rosto que acabou de passar: o contexto da sessao, mudo depois dele, como o `SecureEnclaveWrapper.decrypt`.
        var context: LAContext?
        #if canImport(LocalAuthentication)
        if slot.usesBiometry, reason != nil {
            let fresh = FakeFaceContext()
            fresh.interactionNotAllowed = true
            context = fresh
            faceContext = fresh
        }
        #endif
        guard hybrid else { return outer }
        defer { outer.wipe() }
        guard HybridWrap.slots.contains(slot), let postQuantum else {
            throw passwordAccepted ? EnclaveError.pinProven : EnclaveError.failed("camada pos-quantica")
        }
        do {
            return try PostQuantumLayer.open(outer, slot: slot, kem: postQuantum, context: context)
        } catch {
            // Como no SE: depois de a senha passar pela P-256, o PIN esta provado; depois do rosto, nunca "rosto recusado".
            throw passwordAccepted ? EnclaveError.pinProven : EnclaveError.failed("camada pos-quantica")
        }
    }

    /// O ECIES de fora, com ou sem o marcador do hibrido (a vigia e a conferencia da kand.qualquer so olham a camada de fora).
    private static func openOuter(_ blob: Data, key: P256.KeyAgreement.PrivateKey) throws -> SecureBytes {
        try open(try HybridWrap.split(blob).body, key: key)
    }

    private static func open(_ blob: Data, key: P256.KeyAgreement.PrivateKey) throws -> SecureBytes {
        guard blob.count > 65 else { throw EnclaveError.failed("embrulho curto") }
        let ephemeral = try P256.KeyAgreement.PublicKey(x963Representation: blob.prefix(65))
        let shared = try key.sharedSecretFromKeyAgreement(with: ephemeral)
        let symmetric = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("wrap".utf8), outputByteCount: 32)
        let plain = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: blob.dropFirst(65)), using: symmetric)
        #if canImport(Security)
        return SecureBytes.consuming(plain as CFData)
        #else
        var copy = plain
        return SecureBytes.consuming(&copy)
        #endif
    }
}
