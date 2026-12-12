#if canImport(Security) && canImport(LocalAuthentication)
import Foundation
import LocalAuthentication
import Security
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

/// O chaveiro e o SE no lugar do sistema, por baixo do `SecureEnclaveWrapper` de verdade: cada chamada traz o contexto que o
/// iPhone receberia, e o duble confere a regra do alerta "Enter Password for Escalibur" (iPhone do dono, 29/11/2026). Numa
/// chave com `.applicationPassword` nas flags, um contexto que deixa interface (ou contexto nenhum) e falha de teste: no
/// iPhone, era o alerta. Criar uma dessas chaves sem a credencial, tambem.
///
/// O duble nao embute a hipotese que ninguem mediu (revisao 2, B3). O que o iPhone ja mostrou (10/10/2026): a busca da chave do
/// PIN devolve a referencia com ou sem a senha, e o SE confere a senha so ao desembrulhar. O que nao se sabe: se o iOS apaga a
/// chave do PIN com a credencial so de apagar. Por isso dois modos, e cada cenario roda nos dois:
/// - `deletesWithCredential`: apaga com qualquer credencial (a hipotese do commit 4d4dda63);
/// - `refuses`: nunca apaga uma chave com senha de aplicativo, com credencial nenhuma (o pior caso).
/// Duas chaves com a mesma etiqueta sao permitidas, como no chaveiro (o rotulo e diferente), e a busca sem rotulo devolve a
/// mais antiga: a sobra, no pior caso.
final class AuditingEnclaveKeychain: EnclaveKeychain, @unchecked Sendable {
    enum PINKeyDeletion: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case deletesWithCredential, refuses
        var testDescription: String { rawValue }
    }

    struct Call: Equatable {
        let operation: String
        let slot: WrapSlot
        let interactive: Bool
        let credential: Bool
        let byLabel: Bool
    }

    private struct Stored {
        let slot: WrapSlot
        let label: Data
        let key: SecKey
    }

    private static let prefix = "app.escalibur.wallet."
    /// Na ordem de criacao: a primeira e a mais antiga.
    private var keys: [Stored] = []
    private let lock = NSLock()
    private(set) var calls: [Call] = []
    /// O objeto de contexto de cada busca de chave, por slot: para conferir que a ML-KEM do rosto recebe o mesmo do Face ID.
    private(set) var lookupContexts: [(slot: WrapSlot, context: ObjectIdentifier?)] = []
    var pinKeyDeletion: PINKeyDeletion
    /// Estas chaves nao saem em modo nenhum (o pior caso para uma chave do rosto, por exemplo).
    var refuseDeleting: Set<WrapSlot> = []
    /// Chamado em cada exclusao de chave, fora da trava: o teste ve o que ja saiu do chaveiro naquela hora.
    var onDelete: ((WrapSlot) -> Void)?
    /// O chaveiro que recusa a busca de todas as chaves com a referencia e os atributos juntos (a forma que nao foi medida).
    var refusesListingWithReferences = false
    /// O chaveiro em que a busca da referencia filtrada pelo rotulo nao acha nada (a hipotese que o caso i mede).
    var labelLookupsFail = false
    /// O chaveiro em que a busca da referencia filtrada pelo rotulo responde este status (um erro que nao e "nao achou").
    var labelLookupStatus: OSStatus?

    init(_ pinKeyDeletion: PINKeyDeletion = .deletesWithCredential) { self.pinKeyDeletion = pinKeyDeletion }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        calls = []
    }

    func count(_ slot: WrapSlot) -> Int {
        lock.lock(); defer { lock.unlock() }
        return keys.filter { $0.slot == slot }.count
    }

    func labels(_ slot: WrapSlot) -> [Data] {
        lock.lock(); defer { lock.unlock() }
        return keys.filter { $0.slot == slot }.map(\.label)
    }

    /// Tira uma chave do chaveiro, por fora do iOS (a chave que sumiu): para os testes do que acontece sem ela.
    func vanish(_ slot: WrapSlot, label: Data) {
        lock.lock(); defer { lock.unlock() }
        keys.removeAll { $0.slot == slot && $0.label == label }
    }

    /// Uma chave que uma versao antiga deixou na etiqueta (o alerta cancelado): mais antiga que todas, sem registro nenhum.
    func plant(_ slot: WrapSlot) {
        lock.lock(); defer { lock.unlock() }
        let software: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits as String: 256]
        let key = SecKeyCreateRandomKey(software as CFDictionary, nil)!
        keys.insert(Stored(slot: slot, label: SecureEnclaveWrapper.label(of: key)!, key: key), at: 0)
    }

    private func slot(_ tag: Any?) -> WrapSlot? {
        guard let data = tag as? Data, let text = String(data: data, encoding: .utf8), text.hasPrefix(Self.prefix) else { return nil }
        return WrapSlot(rawValue: String(text.dropFirst(Self.prefix.count)))
    }

    /// A regra, conferida em toda chamada.
    private func audit(_ operation: String, _ slot: WrapSlot, _ query: [String: Any], creating: Bool = false) -> Call {
        let context = query[kSecUseAuthenticationContext as String] as? LAContext
        let interactive = context.map { !$0.interactionNotAllowed } ?? true
        let credential = context?.isCredentialSet(.applicationPassword) ?? false
        if SecureEnclaveWrapper.requiresApplicationPassword(slot) {
            if interactive {
                Issue.record("\(operation) na \(slot.rawValue) com um contexto que deixa interface: no iPhone, o alerta \"Enter Password for Escalibur\"")
            }
            if creating, !credential {
                Issue.record("criar a \(slot.rawValue) sem a credencial da senha de aplicativo: o iOS pediria a senha na tela")
            }
        }
        let call = Call(operation: operation, slot: slot, interactive: interactive, credential: credential,
                        byLabel: query[kSecAttrApplicationLabel as String] != nil)
        calls.append(call)
        return call
    }

    private func matching(_ slot: WrapSlot, _ query: [String: Any]) -> [Stored] {
        let label = query[kSecAttrApplicationLabel as String] as? Data
        return keys.filter { $0.slot == slot && (label == nil || $0.label == label) }
    }

    func copyMatching(_ query: [String: Any], _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        lock.lock(); defer { lock.unlock() }
        guard let slot = slot(query[kSecAttrApplicationTag as String]) else {
            Issue.record("busca sem a etiqueta de uma chave do cofre")
            return errSecParam
        }
        let wantsRef = (query[kSecReturnRef as String] as? Bool) == true
        let wantsAttributes = (query[kSecReturnAttributes as String] as? Bool) == true
        let all = (query[kSecMatchLimit as String] as? String) == (kSecMatchLimitAll as String)
        _ = audit(wantsRef ? "buscar" : "sondar", slot, query)
        if wantsRef {
            lookupContexts.append((slot, (query[kSecUseAuthenticationContext as String] as? LAContext).map(ObjectIdentifier.init)))
        }
        if all, wantsRef, wantsAttributes, refusesListingWithReferences { return errSecParam }
        if wantsRef, labelLookupsFail, query[kSecAttrApplicationLabel as String] != nil { return errSecItemNotFound }
        if wantsRef, let labelLookupStatus, query[kSecAttrApplicationLabel as String] != nil { return labelLookupStatus }
        let found = matching(slot, query)
        guard let oldest = found.first else { return errSecItemNotFound }
        func entry(_ stored: Stored) -> Any {
            if wantsRef, !wantsAttributes { return stored.key }
            var item: [String: Any] = [kSecAttrApplicationLabel as String: stored.label]
            if wantsRef { item[kSecValueRef as String] = stored.key }
            return item
        }
        result?.pointee = all ? (found.map(entry) as CFArray) : (entry(oldest) as CFTypeRef)
        return errSecSuccess
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        if let tagged = slot(query[kSecAttrApplicationTag as String]) { onDelete?(tagged) }
        lock.lock(); defer { lock.unlock() }
        guard let slot = slot(query[kSecAttrApplicationTag as String]) else {
            Issue.record("exclusao sem a etiqueta de uma chave do cofre")
            return errSecParam
        }
        let call = audit("apagar", slot, query)
        let found = matching(slot, query)
        guard !found.isEmpty else { return errSecItemNotFound }
        if refuseDeleting.contains(slot) { return errSecInteractionNotAllowed }
        if SecureEnclaveWrapper.requiresApplicationPassword(slot) {
            if !call.credential { return errSecInteractionNotAllowed }
            if pinKeyDeletion == .refuses { return errSecAuthFailed }
        }
        let doomed = Set(found.map(\.label))
        keys.removeAll { $0.slot == slot && doomed.contains($0.label) }
        return errSecSuccess
    }

    func createRandomKey(_ attributes: [String: Any], _ error: UnsafeMutablePointer<Unmanaged<CFError>?>) -> SecKey? {
        lock.lock(); defer { lock.unlock() }
        let privateAttributes = attributes[kSecPrivateKeyAttrs as String] as? [String: Any]
        guard let slot = slot(privateAttributes?[kSecAttrApplicationTag as String]) else {
            Issue.record("criacao sem a etiqueta de uma chave do cofre")
            return nil
        }
        _ = audit("criar", slot, attributes, creating: true)
        // Uma chave P-256 em software, so na memoria: o ECIES e o mesmo do SE.
        let software: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits as String: 256]
        guard let key = SecKeyCreateRandomKey(software as CFDictionary, error), let label = SecureEnclaveWrapper.label(of: key) else { return nil }
        keys.append(Stored(slot: slot, label: label, key: key))
        return key
    }
}

/// Como a versao anterior do app (iOS 21) le o registro do slot e o cabecalho do Super Security: so os formatos 1, 2, 3 e 4.
private func previousBuildReadsSlot(_ record: Data?) -> Bool {
    guard let record else { return false }
    return record.count == 25 || (record.count == 26 && record.last == 2)
}

private func previousBuildReadsHeader(_ record: Data?) -> Bool {
    guard let first = record?.first else { return false }
    return first == 3 || first == 4
}

extension SystemAuthenticationSuites {
/// Em serie: cada cenario liga o Face ID, e `enableBiometry` chama o `LAContext` de verdade (o hash do cadastro), de forma
/// sincrona. Com todas as threads do pool cooperativo paradas nessa chamada ao mesmo tempo (os testes em paralelo deste
/// arquivo e os do modo reforcado), o processo de teste travava esperando o LocalAuthentication (visto neste Mac em
/// 30/11/2026, 10 threads em 10 nucleos). Em serie, este arquivo nunca ocupa mais que uma.
@Suite("Cofre: nenhuma chave com senha de aplicativo abre o alerta do iOS, e uma que nao sai nunca bloqueia nada", .serialized)
struct EnclaveContextTests {
    typealias Mode = AuditingEnclaveKeychain.PINKeyDeletion

    func makeVault(_ mode: Mode = .deletesWithCredential, plant: [WrapSlot] = [],
                   configure: (AuditingEnclaveKeychain) -> Void = { _ in }) throws -> (RootKeyVault, MemoryStore, AuditingEnclaveKeychain, SecureBytes) {
        let keychain = AuditingEnclaveKeychain(mode)
        configure(keychain)
        plant.forEach(keychain.plant)
        let store = MemoryStore()
        let vault = RootKeyVault(store: store, wrapper: SecureEnclaveWrapper(keychain: keychain), pinParameters: fastKDF)
        vault.biometryAvailability = { .available }
        vault.hardenedBiometryStatus = { .ready }
        vault.hardenedDomainState = { Data([1, 2, 3]) }
        let rk = try vault.setUp(pin: secure(pin))
        try vault.enableBiometry(rk: rk, reason: "Ligar o Face ID")
        return (vault, store, keychain, rk)
    }

    func same(_ a: SecureBytes, _ b: SecureBytes) -> Bool { Hash.constantTimeEqual(a, b) }

    func noInteractivePINKeyCall(_ keychain: AuditingEnclaveKeychain) -> Bool {
        !keychain.calls.contains { SecureEnclaveWrapper.requiresApplicationPassword($0.slot) && $0.interactive }
    }

    @Test("A regra: chave com senha de aplicativo nunca com interface; com a senha, credencial e sem interface; o rosto com motivo")
    func regraDoContexto() throws {
        for slot in WrapSlot.allCases {
            #expect(SecureEnclaveWrapper.requiresApplicationPassword(slot) == slot.usesPassword)
            let withReason = SecureEnclaveWrapper.context(for: slot, reason: "Remover a carteira")
            #expect(withReason.interactionNotAllowed == SecureEnclaveWrapper.requiresApplicationPassword(slot), "\(slot.rawValue)")
            withReason.invalidate()
            let mute = SecureEnclaveWrapper.context(for: slot)
            #expect(mute.interactionNotAllowed)
            mute.invalidate()
            let credentialed = try SecureEnclaveWrapper.context(for: slot, password: Data("senha".utf8))
            #expect(credentialed.interactionNotAllowed)
            #expect(credentialed.isCredentialSet(.applicationPassword))
            credentialed.invalidate()
        }
        // O de apagar (o rk.pin, item a item): mudo e com a credencial so de apagar.
        let deletion = KeychainStore.deletionContext()
        #expect(deletion.interactionNotAllowed)
        #expect(deletion.isCredentialSet(.applicationPassword))
        deletion.invalidate()
    }

    @Test("Remover uma carteira depois do Face ID: o PIN e o rosto, e nenhuma chave do PIN com interface", arguments: Mode.allCases)
    func removerDepoisDoRosto(mode: Mode) throws {
        let (vault, _, keychain, rk) = try makeVault(mode)
        defer { rk.wipe() }
        keychain.reset()
        let opened = try vault.unlockWithPINAndBiometry(pin: secure(pin), reason: "Remover Carteira deste iPhone")
        defer { opened.wipe() }
        #expect(same(opened, rk))
        // O rosto passou com interface, so na chave do rosto; a do PIN, com a credencial e sem interface.
        #expect(keychain.calls.contains { $0.slot == .biometry && $0.interactive })
        #expect(keychain.calls.contains { $0.slot == .pin && $0.credential && !$0.interactive })
        #expect(noInteractivePINKeyCall(keychain))
    }

    @Test("A ultima carteira: apagar tudo depois do Face ID e criar o PIN de novo, com ou sem a chave antiga saindo", arguments: Mode.allCases)
    func ultimaCarteiraEPINNovo(mode: Mode) throws {
        let (vault, store, keychain, rk) = try makeVault(mode)
        rk.wipe()
        try vault.unlockWithPINAndBiometry(pin: secure(pin), reason: "Remover Carteira deste iPhone").wipe()
        #expect(keychain.count(.pin) == 1)
        vault.wipeAll()
        // A chave do PIN com a credencial de apagar e sem interface; o iOS que recusa deixa a chave, inerte: o rk.pin saiu.
        #expect(keychain.count(.pin) == (mode == .refuses ? 1 : 0))
        #expect(keychain.calls.contains { $0.operation == "apagar" && $0.slot == .pin && $0.credential && !$0.interactive })
        #expect(!vault.isSetUp)
        #expect(store.probe("rk.pin") == .absent)
        // O comeco: o PIN novo passa nos dois casos. Com a sobra, a chave nova vai ao lado, e o registro guarda o rotulo dela.
        try vault.setUp(pin: secure("135790")).wipe()
        #expect(keychain.count(.pin) == (mode == .refuses ? 2 : 1))
        #expect((vault.slotLabel(suffix: "") != nil) == (mode == .refuses))
        try vault.unlock(pin: secure("135790")).wipe()
        #expect(throws: RootKeyVault.Failure.self) { try vault.unlock(pin: secure(pin)) }
        #expect(noInteractivePINKeyCall(keychain))
    }

    @Test("O iPhone do dono: uma kpin antiga (o alerta cancelado) e nenhum cofre; o PIN novo passa", arguments: Mode.allCases)
    func iPhoneDoDono(mode: Mode) throws {
        // Duas sobras, a pior hipotese do relato de 29/11 (dois alertas cancelados), mais antigas que tudo.
        let (vault, store, keychain, rk) = try makeVault(mode, plant: [.pin, .pin])
        defer { rk.wipe() }
        if mode == .refuses {
            // As duas ficaram: a chave do cofre nasceu ao lado e e achada so pelo rotulo, nunca pela etiqueta.
            #expect(keychain.count(.pin) == 3)
            let label = try #require(vault.slotLabel(suffix: ""))
            #expect(keychain.labels(.pin).last == label)
            // A versao anterior do app nao le este registro: recusa antes de qualquer chamada ao SE, sem PIN errado.
            #expect(!previousBuildReadsSlot(store.raw("pin.kdf")))
        } else {
            #expect(keychain.count(.pin) == 1)
            #expect(vault.slotLabel(suffix: "") == nil)
            #expect(previousBuildReadsSlot(store.raw("pin.kdf")))
        }
        let opened = try vault.unlock(pin: secure(pin))
        #expect(same(opened, rk))
        opened.wipe()
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.unlock(pin: secure("000000")) }
        #expect(noInteractivePINKeyCall(keychain))
    }

    @Test("Chave do PIN aberta sem a senha, mesmo com motivo de Face ID: erro sem interface, nunca o alerta")
    func semCredencialEErro() throws {
        let (vault, _, keychain, rk) = try makeVault()
        rk.wipe()
        _ = vault
        keychain.reset()
        let wrapper = SecureEnclaveWrapper(keychain: keychain)
        #expect(throws: EnclaveError.self) { try wrapper.unwrap(Data(repeating: 1, count: 120), slot: .pin, reason: "Remover Carteira deste iPhone") }
        #expect(keychain.calls.allSatisfy { !$0.interactive })
    }

    @Test("Sem a credencial, o PIN e pedido na folha do app: o chaveiro mudo vira PIN errado, nunca o alerta")
    func semCredencialPedeOPINDoApp() throws {
        let (vault, store, _, rk) = try makeVault()
        rk.wipe()
        // O chaveiro responde ao rk.pin como a um contexto mudo sem a senha certa: "precisaria de interface".
        store.wrongPasswordAsInteraction = true
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) {
            try vault.unlockWithPINAndBiometry(pin: secure("111111"), reason: "Remover Carteira deste iPhone")
        }
    }

    @Test("Trocar o PIN duas vezes, modo calculadora, apagar apos erros e o PIN de novo: nada fica preso", arguments: Mode.allCases)
    func outrosCaminhosDoModoNormal(mode: Mode) throws {
        let (vault, store, keychain, rk) = try makeVault(mode)
        // Trocar o PIN: a chave pendente nasce, a principal nasce de novo, a pendente sai (ou fica inerte, no iOS que recusa).
        try vault.changePIN(rk: rk, newPIN: secure("135790"))
        try vault.unlock(pin: secure("135790")).wipe()
        #expect(store.probe("rk.pin.novo") == .absent)
        // A segunda troca passa: a promocao terminou e nenhuma sobra bloqueia.
        try vault.changePIN(rk: rk, newPIN: secure("2468"))
        rk.wipe()
        try vault.unlock(pin: secure("2468")).wipe()
        #expect(throws: RootKeyVault.Failure.self) { try vault.unlock(pin: secure("135790")) }
        if mode == .deletesWithCredential { #expect(keychain.count(.pin) == 1 && keychain.count(.pinPending) == 0) }
        try vault.enableCalculatorMode(pin: secure("2468"), reason: "Ligar")
        try vault.unlockFromCalculator(pin: secure("2468"), reason: "Confirme que e voce").wipe()
        try vault.disableCalculatorMode(pin: secure("2468"), reason: "Desligar")
        // Apagar apos erros: o decimo PIN errado apaga tudo, sem alerta.
        try vault.setWipeAfterErrors(10)
        try store.update(AttemptRecord(failures: 9, uptimeDeadline: 0, bootSession: PINPolicy.bootSession).encoded, account: "pin.tentativas")
        #expect(throws: RootKeyVault.Failure.wiped) { try vault.unlock(pin: secure("0000")) }
        #expect(!vault.isSetUp)
        if mode == .deletesWithCredential { #expect(keychain.count(.pin) == 0) }
        // E o cofre novo passa, com o que tiver sobrado.
        try vault.setUp(pin: secure("975310")).wipe()
        try vault.unlock(pin: secure("975310")).wipe()
        #expect(noInteractivePINKeyCall(keychain))
    }

    @Test("A promocao que nao terminou depois do ponto sem volta: trocar o PIN e ligar o Super Security continuam", arguments: Mode.allCases)
    func promocaoQueNaoTerminou(mode: Mode) throws {
        // O principal nao grava na promocao (a falha que sobra, sem sobra de chave nenhuma): o pendente fica em vigor.
        let (vault, store, keychain, rk) = try makeVault(mode)
        defer { rk.wipe() }
        store.failAdding = ["rk.pin"]
        try vault.changePIN(rk: rk, newPIN: secure("135790"))
        #expect(store.probe("rk.pin") == .absent && store.probe("rk.pin.novo") == .present)
        // Enquanto a gravacao falhar, nada muda: o PIN novo abre pelo pendente, e trocar de novo falha sem perder nada.
        #expect(throws: (any Error).self) { try vault.changePIN(rk: rk, newPIN: secure("2468")) }
        #expect(throws: RootKeyVault.Failure.hardenedBlocked(.changePending)) {
            try vault.enableHardened(pin: secure("135790"), reason: "Ligar", confirmReason: "Conferir", faceChange: .continue, check: { _ in })
        }
        try vault.unlock(pin: secure("135790")).wipe()
        // A gravacao volta: a troca seguinte vai direto para o principal e apaga o pendente.
        store.failAdding = []
        try vault.changePIN(rk: rk, newPIN: secure("2468"))
        #expect(store.probe("rk.pin") == .present && store.probe("rk.pin.novo") == .absent)
        try vault.unlock(pin: secure("2468")).wipe()
        #expect(throws: RootKeyVault.Failure.self) { try vault.unlock(pin: secure("135790")) }

        // O mesmo estado, e o Super Security: o PIN certo promove, e ligar passa.
        let (other, otherStore, _, otherRK) = try makeVault(mode)
        defer { otherRK.wipe() }
        otherStore.failAdding = ["rk.pin"]
        try other.changePIN(rk: otherRK, newPIN: secure("135790"))
        otherStore.failAdding = []
        try other.enableHardened(pin: secure("135790"), reason: "Ligar", confirmReason: "Conferir", faceChange: .continue, check: { _ in })
        #expect(other.securityMode == .hardened)
        #expect(noInteractivePINKeyCall(keychain))
    }

    @Test("Super Security: ligar, trocar o PIN duas vezes, calculadora, desligar e apagar tudo, sem alerta e sem bloqueio", arguments: Mode.allCases)
    func superSecurity(mode: Mode) throws {
        let (vault, store, keychain, rk) = try makeVault(mode)
        defer { rk.wipe() }
        try vault.enableHardened(pin: secure(pin), reason: "Ligar", confirmReason: "Conferir", faceChange: .continue, check: { _ in })
        #expect(keychain.count(.hardenedPINA) == 1)
        #expect(keychain.count(.pin) == (mode == .refuses ? 1 : 0))
        // Remover uma carteira no Super Security: o rosto antes, depois o PIN.
        let face = try vault.hardenedFace(reason: "Remover Carteira deste iPhone")
        let opened = try vault.unlockHardened(pin: secure(pin), face: face, use: .operation)
        #expect(same(opened, rk))
        opened.wipe()
        // Trocar o PIN: a outra geracao (b) nasce, a antiga (a) sai ou fica inerte.
        try vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure("135790"), reason: "Trocar", confirmReason: "Conferir")
        #expect(keychain.count(.hardenedPINB) == 1)
        // A segunda troca volta para a geracao a, onde a de antes pode ter ficado: nunca recusa por ela.
        try vault.changeHardenedPIN(currentPIN: secure("135790"), newPIN: secure("2468"), reason: "Trocar", confirmReason: "Conferir")
        let header = try vault.readHardened().header
        #expect(header.pinKey == .hardenedPINA)
        #expect((header.label != nil) == (mode == .refuses))
        #expect(previousBuildReadsHeader(store.raw("rk.and")) == (mode == .deletesWithCredential))
        try vault.unlockHardened(pin: secure("2468"), reason: "Abrir").wipe()
        #expect(throws: RootKeyVault.Failure.self) { try vault.unlockHardened(pin: secure("135790"), reason: "Abrir") }
        // A calculadora usa a chave do cabecalho, pelo rotulo dele: o bilhete abre.
        try vault.enableCalculatorMode(pin: secure("2468"), reason: "Ligar")
        #expect(vault.calculatorTicketReady)
        try vault.unlockFromCalculator(pin: secure("2468"), reason: "Confirme que e voce").wipe()
        try vault.disableCalculatorMode(pin: secure("2468"), reason: "Desligar")
        // Desligar: a chave do PIN do modo normal nasce de novo, mesmo com a de antes de ligar ainda la.
        _ = try vault.disableHardened(pin: secure("2468"), reason: "Desligar", biometryReason: "Religar")
        #expect(vault.securityMode == .normal)
        try vault.unlock(pin: secure("2468")).wipe()
        vault.wipeAll()
        #expect(!vault.isSetUp)
        if mode == .deletesWithCredential {
            for slot in WrapSlot.allCases { #expect(keychain.count(slot) == 0, "\(slot.rawValue)") }
        }
        try vault.setUp(pin: secure("975310")).wipe()
        try vault.unlock(pin: secure("975310")).wipe()
        #expect(noInteractivePINKeyCall(keychain))
    }

    @Test("Com sobra na etiqueta, toda busca do cofre vai pelo rotulo; a sobra nunca e tentada", arguments: Mode.allCases)
    func buscaPeloRotulo(mode: Mode) throws {
        let (vault, _, keychain, rk) = try makeVault(.refuses, plant: [.pin])
        rk.wipe()
        keychain.pinKeyDeletion = mode
        keychain.reset()
        try vault.unlock(pin: secure(pin)).wipe()
        let usesOfPIN = keychain.calls.filter { $0.slot == .pin && $0.operation == "buscar" }
        #expect(!usesOfPIN.isEmpty && usesOfPIN.allSatisfy(\.byLabel))
        // A coleta depois do PIN certo nao apaga nada neste build (o apagar pelo rotulo nao foi medido): a sobra fica, inerte,
        // nos dois modos, e nada muda.
        #expect(keychain.count(.pin) == 2)
        #expect(!keychain.calls.contains { $0.operation == "apagar" && $0.byLabel })
        try vault.unlock(pin: secure(pin)).wipe()
    }

    @Test("Duas chaves na etiqueta de um slot antigo (build 21): o PIN certo abre na mesma tentativa, e o slot fica com uma", arguments: Mode.allCases)
    func duplicatasHerdadas(mode: Mode) throws {
        // O cofre gravado sem rotulo, e depois a sobra que o build 21 deixava: mais antiga, a que a busca de uma so devolve.
        let (vault, store, keychain, rk) = try makeVault(.deletesWithCredential)
        defer { rk.wipe() }
        #expect(vault.slotLabel(suffix: "") == nil)
        let real = keychain.labels(.pin)
        keychain.plant(.pin)
        keychain.pinKeyDeletion = mode
        // Com o apagar apos 10 e 9 erros ja contados: se o PIN certo fosse lido como errado, isto apagaria tudo.
        try vault.setWipeAfterErrors(10)
        try store.update(AttemptRecord(failures: 9, uptimeDeadline: 0, bootSession: PINPolicy.bootSession).encoded, account: "pin.tentativas")
        let opened = try vault.unlock(pin: secure(pin))
        #expect(same(opened, rk))
        opened.wipe()
        #expect(vault.failureCount() == 0)
        // A sobra fica nos dois modos (a coleta nao apaga pelo rotulo neste build), e o registro passou a guardar o rotulo da
        // chave que abriu, depois de provar que a busca por ele abre: dali em diante, so a busca pelo rotulo.
        #expect(keychain.count(.pin) == 2)
        #expect(!keychain.calls.contains { $0.operation == "apagar" && $0.byLabel })
        #expect(vault.slotLabel(suffix: "") == real.first)
        keychain.reset()
        try vault.unlock(pin: secure(pin)).wipe()
        let byLabel = keychain.calls.filter { $0.slot == .pin && $0.operation == "buscar" }.allSatisfy { $0.byLabel }
        #expect(byLabel)
        // O PIN errado conta uma vez so.
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: 9)) { try vault.unlock(pin: secure("000000")) }
        #expect(vault.failureCount() == 1)
    }

    @Test("Super Security com duas chaves na etiqueta em vigor: abre, a sobra fica inerte, e a troca de PIN segue", arguments: Mode.allCases)
    func duplicatasNoSuperSecurity(mode: Mode) throws {
        let (vault, _, keychain, rk) = try makeVault(.deletesWithCredential)
        defer { rk.wipe() }
        try vault.enableHardened(pin: secure(pin), reason: "Ligar", confirmReason: "Conferir", faceChange: .continue, check: { _ in })
        #expect(try vault.readHardened().header.label == nil)
        keychain.plant(.hardenedPINA)
        keychain.pinKeyDeletion = mode
        let opened = try vault.unlockHardened(pin: secure(pin), reason: "Abrir")
        #expect(same(opened, rk))
        opened.wipe()
        #expect(vault.failureCount() == 0)
        #expect(keychain.count(.hardenedPINA) == 2)
        #expect(!keychain.calls.contains { $0.operation == "apagar" && $0.byLabel })
        try vault.unlockHardened(pin: secure(pin), reason: "Abrir").wipe()
        try vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure("135790"), reason: "Trocar", confirmReason: "Conferir")
        try vault.unlockHardened(pin: secure("135790"), reason: "Abrir").wipe()
    }

    @Test("Mais chaves que o limite e nenhuma abriu nem recusou: erro de armazenamento, a tentativa volta, nunca o apagar")
    func chavesDemais() throws {
        let (vault, store, keychain, rk) = try makeVault(.deletesWithCredential)
        rk.wipe()
        for _ in 0..<SecureEnclaveWrapper.maxCandidates { keychain.plant(.pin) }
        try vault.setWipeAfterErrors(10)
        try store.update(AttemptRecord(failures: 9, uptimeDeadline: 0, bootSession: PINPolicy.bootSession).encoded, account: "pin.tentativas")
        #expect(throws: RootKeyVault.Failure.storage) { try vault.unlock(pin: secure(pin)) }
        #expect(vault.failureCount() == 9)
        #expect(vault.isSetUp)
    }

    @Test("O veredito das candidatas: recusou conta como PIN errado; chaves demais sem recusa nao avaliou; o resto e falha")
    func vereditoDasCandidatas() {
        let max = SecureEnclaveWrapper.maxCandidates
        #expect(SecureEnclaveWrapper.verdict([.refused], total: 1) == .wrongPassword)
        #expect(SecureEnclaveWrapper.verdict([.failed], total: 1) == .failed("desembrulho"))
        #expect(SecureEnclaveWrapper.verdict([.refused, .refused], total: 2) == .wrongPassword)
        // A sobra recusa e a do cofre falha por outro motivo: nunca PIN errado.
        #expect(SecureEnclaveWrapper.verdict([.refused, .failed], total: 2) == .failed("desembrulho"))
        #expect(SecureEnclaveWrapper.verdict([.failed, .refused], total: 2) == .failed("desembrulho"))
        #expect(SecureEnclaveWrapper.verdict(Array(repeating: .failed, count: max), total: max + 1) == .notEvaluated)
        #expect(SecureEnclaveWrapper.verdict([.refused] + Array(repeating: .failed, count: max - 1), total: max + 1) == .failed("chaves demais na etiqueta"))
    }

    @Test("Registro do slot ilegivel (estragado, ou de uma versao mais nova): erro de armazenamento, e a tentativa volta")
    func registroIlegivelDevolve() throws {
        let (vault, store, _, rk) = try makeVault()
        rk.wipe()
        try store.update(Data(repeating: 7, count: 40), account: "pin.kdf")
        for _ in 0..<3 { #expect(throws: RootKeyVault.Failure.storage) { try vault.unlock(pin: secure(pin)) } }
        #expect(vault.failureCount() == 0)
    }

    @Test("A chave do rotulo que sumiu: erro de armazenamento, e a tentativa volta", arguments: Mode.allCases)
    func chaveDoRotuloSumiuDevolve(mode: Mode) throws {
        let (vault, _, keychain, rk) = try makeVault(.refuses, plant: [.pin])
        rk.wipe()
        keychain.pinKeyDeletion = mode
        let label = try #require(vault.slotLabel(suffix: ""))
        keychain.vanish(.pin, label: label)
        #expect(throws: RootKeyVault.Failure.storage) { try vault.unlock(pin: secure(pin)) }
        #expect(vault.failureCount() == 0)
        // O PIN errado continua contando: o chaveiro recusa o rk.pin antes do SE.
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.unlock(pin: secure("000000")) }
        #expect(vault.failureCount() == 1)
    }

    @Test("Apagar tudo: os rk.* antes das chaves, e so com eles fora o resto sai", arguments: Mode.allCases)
    func apagarTudoNaOrdem(mode: Mode) throws {
        let (vault, store, keychain, rk) = try makeVault(mode)
        rk.wipe()
        var wrapsLeftAtFirstKey: [String]?
        keychain.onDelete = { _ in
            if wrapsLeftAtFirstKey == nil { wrapsLeftAtFirstKey = RootKeyVault.rootAccounts.filter { store.probe($0) != .absent } }
        }
        #expect(vault.wipeAll())
        #expect(wrapsLeftAtFirstKey == [])
        #expect(store.probe("pin.tentativas") == .absent)
        #expect(!vault.isSetUp)
    }

    @Test("Apagar apos erros com um rk.* que nao sai: nunca \"apagado\" com o cofre inteiro, e o contador fica", arguments: Mode.allCases)
    func apagarAposErrosQueNaoApaga(mode: Mode) throws {
        let (vault, store, _, rk) = try makeVault(mode)
        rk.wipe()
        try vault.setWipeAfterErrors(10)
        try store.update(AttemptRecord(failures: 9, uptimeDeadline: 0, bootSession: PINPolicy.bootSession).encoded, account: "pin.tentativas")
        store.failDeleting = ["rk.pin"]
        #expect(throws: RootKeyVault.Failure.storage) { try vault.unlock(pin: secure("000000")) }
        // O contador nao renasceu zerado, nada alem dos slots e das chaves saiu, e o cofre ainda diz que existe.
        #expect(vault.failureCount() == 10)
        #expect(store.probe("pin.tentativas") == .present)
        #expect(vault.isSetUp)
        #expect(!vault.wipeAll())
        #expect(vault.failureCount() == 10)
        // O rk.pin volta a sair: o proximo PIN errado apaga de verdade.
        store.failDeleting = []
        try store.update(AttemptRecord(failures: 10, uptimeDeadline: 0, bootSession: PINPolicy.bootSession).encoded, account: "pin.tentativas")
        #expect(throws: RootKeyVault.Failure.wiped) { try vault.unlock(pin: secure("000000")) }
        #expect(!vault.isSetUp)
        #expect(store.probe("pin.tentativas") == .absent)
        try vault.setUp(pin: secure("975310")).wipe()
    }

    @Test("Super Security: apagar apos erros com o rk.and que nao sai devolve erro, e depois apaga", arguments: Mode.allCases)
    func apagarAposErrosNoSuperSecurity(mode: Mode) throws {
        let (vault, store, _, rk) = try makeVault(mode)
        defer { rk.wipe() }
        try vault.enableHardened(pin: secure(pin), reason: "Ligar", confirmReason: "Conferir", faceChange: .continue, check: { _ in })
        try vault.setWipeAfterErrors(10)
        try store.update(AttemptRecord(failures: 9, uptimeDeadline: 0, bootSession: PINPolicy.bootSession).encoded, account: "pin.tentativas")
        store.failDeleting = ["rk.and"]
        #expect(throws: RootKeyVault.Failure.storage) { try vault.unlockHardened(pin: secure("000000"), reason: "Abrir") }
        #expect(vault.failureCount() == 10)
        #expect(vault.isSetUp)
        // As chaves de fora ja sairam na primeira tentativa: o cofre nao abre mais com PIN nenhum. O caminho de sempre do cofre
        // perdido (apagar pela tela de bloqueio, sem a espera) leva o resto quando o rk.and puder sair.
        #expect(vault.hardenedVaultLost)
        store.failDeleting = []
        #expect(vault.wipeAll())
        #expect(!vault.isSetUp)
    }

    @Test("Reinstalacao: a chave do PIN que nao sai, sem rk.*, nao e sobra, e a limpeza nao repete", arguments: Mode.allCases)
    func chaveInerteNaoESobra(mode: Mode) throws {
        let (vault, _, keychain, rk) = try makeVault(mode)
        rk.wipe()
        #expect(vault.hasResidue)
        #expect(vault.wipeAll())
        #expect(keychain.count(.pin) == (mode == .refuses ? 1 : 0))
        #expect(!vault.hasResidue)
    }

    @Test("A chave do rosto que nao sai: ligar o Face ID recusa, e nunca nasce a segunda")
    func chaveDoRostoQueNaoSai() throws {
        let (vault, _, keychain, rk) = try makeVault()
        defer { rk.wipe() }
        #expect(keychain.count(.biometry) == 1)
        keychain.refuseDeleting = [.biometry]
        #expect(throws: (any Error).self) { try vault.enableBiometry(rk: rk, reason: "Ligar o Face ID") }
        #expect(keychain.count(.biometry) == 1)
        keychain.refuseDeleting = []
        try vault.enableBiometry(rk: rk, reason: "Ligar o Face ID")
        #expect(keychain.count(.biometry) == 1)
    }

    @Test("A credencial so de apagar nunca cria, embrulha nem abre")
    func credencialDeApagarSoApaga() throws {
        let keychain = AuditingEnclaveKeychain()
        let wrapper = SecureEnclaveWrapper(keychain: keychain)
        let fixed = SecureEnclaveWrapper.deletionCredential
        #expect(throws: EnclaveError.self) { _ = try wrapper.createPINKey(.pin, password: fixed) }
        #expect(throws: EnclaveError.self) { try wrapper.createKey(.pinPending, password: fixed) }
        #expect(keychain.count(.pin) == 0 && keychain.count(.pinPending) == 0)
        _ = try wrapper.createPINKey(.pin, password: Data(repeating: 7, count: 32))
        #expect(throws: EnclaveError.self) { _ = try wrapper.wrap(secure("segredo"), slot: .pin, label: nil, password: fixed) }
        #expect(throws: EnclaveError.self) { _ = try wrapper.unwrapPIN(Data(repeating: 1, count: 120), slot: .pin, label: nil, password: fixed) }
    }

    @Test("O chaveiro que recusa a busca de todas com a referencia: o cofre abre pela busca de sempre", arguments: Mode.allCases)
    func buscaDeSempreComoReserva(mode: Mode) throws {
        let (vault, _, _, rk) = try makeVault(mode, configure: { $0.refusesListingWithReferences = true })
        defer { rk.wipe() }
        try vault.unlock(pin: secure(pin)).wipe()
        try vault.changePIN(rk: rk, newPIN: secure("135790"))
        try vault.unlock(pin: secure("135790")).wipe()
        #expect(throws: RootKeyVault.Failure.self) { try vault.unlock(pin: secure(pin)) }
        // Com sobra na etiqueta, a chave do cofre e achada pelo rotulo, pela busca de sempre: a forma recusada nem entra.
        let (other, _, _, otherRK) = try makeVault(.refuses, plant: [.pin], configure: { $0.refusesListingWithReferences = true })
        defer { otherRK.wipe() }
        #expect(other.slotLabel(suffix: "") != nil)
        try other.unlock(pin: secure(pin)).wipe()
    }

    @Test("Duas chaves herdadas e a busca pelo rotulo que falha neste iPhone: o registro fica sem rotulo, e o PIN segue abrindo")
    func rotuloSoComProva() throws {
        let (vault, _, keychain, rk) = try makeVault(.deletesWithCredential)
        defer { rk.wipe() }
        keychain.plant(.pin)
        keychain.labelLookupsFail = true
        try vault.unlock(pin: secure(pin)).wipe()
        // A prova pelo rotulo nao abriu: o formato 2 fica, e a busca pela etiqueta continua achando a chave certa.
        #expect(vault.slotLabel(suffix: "") == nil)
        try vault.unlock(pin: secure(pin)).wipe()
        #expect(keychain.count(.pin) == 2)
    }

    @Test("A busca de todas recusada com duas chaves herdadas: a reserva pelos rotulos acha a do cofre, e o PIN certo abre")
    func reservaPelosRotulos() throws {
        let (vault, _, keychain, rk) = try makeVault(.deletesWithCredential, configure: { $0.refusesListingWithReferences = true })
        defer { rk.wipe() }
        keychain.plant(.pin)
        let opened = try vault.unlock(pin: secure(pin))
        #expect(same(opened, rk))
        opened.wipe()
        #expect(vault.failureCount() == 0)
        // As buscas da reserva foram uma por rotulo, e nenhuma de uma so sem rotulo trouxe a sobra.
        let lookups = keychain.calls.filter { $0.slot == .pin && $0.operation == "buscar" }
        #expect(lookups.contains { $0.byLabel })
    }

    /// Super Security com o cabecalho no formato 5: ligado, e duas trocas de PIN de volta a geracao a, onde a chave de quando
    /// ligou ficou (o iOS que recusa apagar).
    func labeledHardened() throws -> (RootKeyVault, MemoryStore, AuditingEnclaveKeychain, SecureBytes) {
        let (vault, store, keychain, rk) = try makeVault(.refuses)
        try vault.enableHardened(pin: secure(pin), reason: "Ligar", confirmReason: "Conferir", faceChange: .continue, check: { _ in })
        try vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure("135790"), reason: "Trocar", confirmReason: "Conferir")
        try vault.changeHardenedPIN(currentPIN: secure("135790"), newPIN: secure("2468"), reason: "Trocar", confirmReason: "Conferir")
        return (vault, store, keychain, rk)
    }

    @Test("Super Security: o rotulo do cabecalho que nao acha, com sobra na etiqueta, e erro e nao cofre perdido")
    func rotuloQueNaoAchaNaoEPerdido() throws {
        let (vault, _, keychain, rk) = try labeledHardened()
        defer { rk.wipe() }
        let header = try vault.readHardened().header
        let label = try #require(header.label)
        keychain.vanish(.hardenedPINA, label: label)
        #expect(keychain.count(.hardenedPINA) == 1)
        // Nada de apagar sem as 24 horas, e nada contado: a recusa vem antes do rosto e do PIN.
        #expect(!vault.hardenedVaultLost)
        #expect(throws: RootKeyVault.Failure.storage) { try vault.unlockHardened(pin: secure("2468"), reason: "Abrir") }
        #expect(vault.failureCount() == 0)
        // Com a etiqueta inteira vazia, a chave sumiu de verdade: o cofre perdido de sempre.
        for other in keychain.labels(.hardenedPINA) { keychain.vanish(.hardenedPINA, label: other) }
        #expect(vault.hardenedVaultLost)
    }

    @Test("Super Security: a chave nova que some depois do commit e vista pelo rotulo, e o registro antigo volta")
    func chaveNovaSumidaPeloRotulo() throws {
        let (vault, store, keychain, rk) = try makeVault(.refuses)
        defer { rk.wipe() }
        try vault.enableHardened(pin: secure(pin), reason: "Ligar", confirmReason: "Conferir", faceChange: .continue, check: { _ in })
        try vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure("135790"), reason: "Trocar", confirmReason: "Conferir")
        // A proxima troca volta a geracao a, onde a chave de quando ligou ficou. Logo depois do commit, a chave nova some.
        let before = Set(keychain.labels(.hardenedPINA))
        store.onUpdate = { account in
            guard account == "rk.and" else { return }
            for label in keychain.labels(.hardenedPINA) where !before.contains(label) { keychain.vanish(.hardenedPINA, label: label) }
        }
        #expect(throws: RootKeyVault.Failure.storage) {
            try vault.changeHardenedPIN(currentPIN: secure("135790"), newPIN: secure("2468"), reason: "Trocar", confirmReason: "Conferir")
        }
        store.onUpdate = nil
        // O registro de antes voltou, conferido: o PIN de antes abre, pela geracao b.
        #expect(try vault.readHardened().header.pinKey == .hardenedPINB)
        try vault.unlockHardened(pin: secure("135790"), reason: "Abrir").wipe()
    }

    @Test("A busca da chave que responde um erro que nao e \"nao achou\": conta, e nunca devolve a tentativa")
    func buscaComErroConta() throws {
        let (vault, _, keychain, rk) = try makeVault(.refuses, plant: [.pin])
        rk.wipe()
        #expect(vault.slotLabel(suffix: "") != nil)
        keychain.labelLookupStatus = errSecInteractionNotAllowed
        #expect(throws: EnclaveError.failed("busca")) { try vault.unlock(pin: secure(pin)) }
        #expect(vault.failureCount() == 1)
        // "Nao achou" continua sendo "nada foi conferido": a tentativa volta.
        keychain.labelLookupStatus = errSecItemNotFound
        #expect(throws: RootKeyVault.Failure.storage) { try vault.unlock(pin: secure(pin)) }
        #expect(vault.failureCount() == 1)
    }
}
}
#endif
