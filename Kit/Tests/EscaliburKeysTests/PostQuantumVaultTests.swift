#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
#if canImport(Security)
import Security
#endif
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
private let wrongPIN = "111111"
private let ownerFace = Data([1, 2, 3])

private func bytes(_ secret: SecureBytes) -> [UInt8] { secret.withUnsafeBytes { Array($0) } }

/// Como a versao anterior do app (antes do cofre pos-quantico) le o registro de custo do slot do PIN: so os formatos 1, 2 e 3.
private func previousBuildReadsSlot(_ record: Data?) -> Bool {
    guard let record else { return false }
    let raw = [UInt8](record)
    if raw.count == 25 { return true }
    if raw.count == 26 { return raw.last == 2 }
    return raw.count > 26 && raw.last == 3
}

/// O cabecalho do rk.and na versao anterior: so os formatos 3, 4 e 5.
private func previousBuildReadsHeader(_ record: Data?) -> Bool {
    guard let first = record?.first else { return false }
    return [3, 4, 5].contains(first)
}

/// O bilhete da calculadora na versao anterior: so o formato 1.
private func previousBuildReadsTicket(_ record: Data?) -> Bool { record?.first == 1 }

@Suite("Cofre pos-quantico: o embrulho hibrido, a migracao e a versao anterior")
struct PostQuantumVaultTests {
    /// Cofre no formato de antes (o wrapper sem ML-KEM), com o Face ID ligado.
    func makeClassic(biometry: Bool = true) throws -> (RootKeyVault, MemoryStore, SoftwareWrapper, [UInt8]) {
        let store = MemoryStore()
        let wrapper = SoftwareWrapper()
        let vault = RootKeyVault(store: store, wrapper: wrapper, pinParameters: fastKDF)
        vault.biometryAvailability = { .available }
        vault.hardenedBiometryStatus = { .ready }
        vault.hardenedDomainState = { ownerFace }
        let rk = try vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        if biometry { try vault.enableBiometry(rk: rk, reason: "ligar") }
        return (vault, store, wrapper, bytes(rk))
    }

    // MARK: O formato

    @Test("A camada abre so com a ML-KEM deste aparelho, e qualquer byte trocado recusa")
    func camadaSoComOsDois() throws {
        let kem = SoftwareKEM()
        let other = SoftwareKEM()
        let secret = SecureBytes.from(Array(repeating: 7, count: 61))
        let layer = try PostQuantumLayer.seal(secret, slot: .pin, kem: kem)
        defer { layer.wipe() }
        #expect(bytes(try PostQuantumLayer.open(layer, slot: .pin, kem: kem, context: nil)) == bytes(secret))
        // Quem quebrou a P-256 (o computador quantico) e tem a camada, sem o chip: nada.
        #expect(throws: EnclaveError.self) { try PostQuantumLayer.open(layer, slot: .pin, kem: other, context: nil) }
        // A camada de outro slot (o info entra no HKDF e no AAD) e o acesso trocado.
        #expect(throws: EnclaveError.self) { try PostQuantumLayer.open(layer, slot: .pinPending, kem: kem, context: nil) }
        #expect(throws: EnclaveError.self) { try PostQuantumLayer.open(layer, slot: .biometry, kem: kem, context: nil) }
        // Cada regiao do formato: acesso, tamanho, chave, encapsulado, sal, nonce, cifrado, tag.
        let raw = bytes(layer)
        for index in [0, 1, 2, 10, 3 + 1921 + 5, 3 + 1921 + 1568 + 3, raw.count - 40, raw.count - 20, raw.count - 1] {
            var bad = raw
            bad[index] ^= 0x01
            #expect(throws: EnclaveError.self, "byte \(index)") { try PostQuantumLayer.open(SecureBytes.from(bad), slot: .pin, kem: kem, context: nil) }
        }
        #expect(throws: EnclaveError.self) { try PostQuantumLayer.open(SecureBytes.from(Array(raw.dropLast(1))), slot: .pin, kem: kem, context: nil) }
        // A ML-KEM que falha ao abrir: falha, nunca PIN errado.
        kem.failDecapsulating = true
        #expect(throws: EnclaveError.failed("ml-kem")) { try PostQuantumLayer.open(layer, slot: .pin, kem: kem, context: nil) }
    }

    @Test("O marcador: so a versao 1 e hibrida, e a reservada (ML-KEM com a senha) e de uma versao mais nova")
    func marcador() throws {
        #expect(HybridWrap.isHybrid(Data([0x51, 1, 0])))
        #expect(!HybridWrap.isHybrid(Data([0x04, 1, 0])))
        #expect(!HybridWrap.isHybrid(Data([0x51, HybridWrap.passwordBoundVersion, 0])))
        // A versao mais nova (nada conferido) e diferente do estragado.
        #expect(throws: EnclaveError.newerFormat) { try HybridWrap.split(Data([0x51, HybridWrap.passwordBoundVersion, 0, 0])) }
        #expect(throws: EnclaveError.failed("embrulho estragado")) { try HybridWrap.split(Data([0x51, 0, 0, 0])) }
        #expect(throws: EnclaveError.failed("embrulho estragado")) { try HybridWrap.split(Data([0x51])) }
        #expect(try HybridWrap.split(Data([0x04, 9])).hybrid == false)
    }

    @Test("Um cofre novo num aparelho com a ML-KEM: rk.pin e rk.bio hibridos, no registro 4; o PIN errado conta e abre como antes")
    func cofreNovoHibrido() throws {
        let store = MemoryStore()
        let wrapper = SoftwareWrapper()
        wrapper.postQuantum = SoftwareKEM()
        let vault = RootKeyVault(store: store, wrapper: wrapper, pinParameters: fastKDF)
        vault.biometryAvailability = { .available }
        let rk = try vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try vault.enableBiometry(rk: rk, reason: "ligar")
        #expect(HybridWrap.isHybrid(store.raw("rk.pin") ?? Data()))
        #expect(HybridWrap.isHybrid(store.raw("rk.bio") ?? Data()))
        #expect(store.raw("pin.kdf")?.last == RootKeyVault.SlotFormat.hybridVersion)
        #expect(!previousBuildReadsSlot(store.raw("pin.kdf")))
        #expect(vault.biometrySlotIsUpgraded == true)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.unlock(pin: secure(wrongPIN)) }
        #expect(vault.failureCount() == 1)
        let opened = try vault.unlock(pin: secure(pin))
        defer { opened.wipe() }
        #expect(bytes(opened) == bytes(rk))
        #expect(vault.failureCount() == 0)
        let face = try vault.unlockWithBiometry(reason: "abrir")
        defer { face.wipe() }
        #expect(bytes(face) == bytes(rk))
    }

    // MARK: A migracao do slot do PIN

    @Test("O PIN certo leva o slot de antes para o hibrido, em silencio, pela troca atomica; o PIN errado conta igual antes e depois")
    func migraPeloPIN() throws {
        let (vault, store, wrapper, rk) = try makeClassic()
        #expect(store.raw("pin.kdf")?.last == RootKeyVault.SlotFormat.version)
        // O aparelho passa a ter a ML-KEM (a atualizacao do app no iOS 26).
        wrapper.postQuantum = SoftwareKEM()
        #expect(vault.pinSlotNeedsUpgrade)
        // PIN errado antes da migracao: conta, e nada muda.
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.unlock(pin: secure(wrongPIN)) }
        #expect(vault.failureCount() == 1)
        #expect(!vault.slotIsHybrid(suffix: ""))
        let facesBefore = wrapper.faces
        let opened = try vault.unlock(pin: secure(pin))
        #expect(bytes(opened) == rk)
        opened.wipe()
        #expect(vault.slotIsHybrid(suffix: ""))
        #expect(HybridWrap.isHybrid(store.raw("rk.pin") ?? Data()))
        #expect(store.raw("rk.pin.novo") == nil && store.raw("pin.kdf.novo") == nil)
        #expect(wrapper.faces == facesBefore, "a migracao do PIN nao pede rosto nenhum")
        #expect(vault.failureCount() == 0)
        // PIN errado depois: conta igual.
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.unlock(pin: secure(wrongPIN)) }
        #expect(vault.failureCount() == 1)
        let again = try vault.unlock(pin: secure(pin))
        defer { again.wipe() }
        #expect(bytes(again) == rk)
        #expect(!vault.pinSlotNeedsUpgrade)
    }

    @Test("Com o apagar depois de erros, o PIN errado no slot hibrido apaga no mesmo limite de antes")
    func apagarNoMesmoLimite() throws {
        let (vault, store, wrapper, _) = try makeClassic(biometry: false)
        wrapper.postQuantum = SoftwareKEM()
        try vault.unlock(pin: secure(pin)).wipe()
        #expect(vault.slotIsHybrid(suffix: ""))
        try vault.setWipeAfterErrors(5)
        // Sem esperar a escada: a tentativa de cada vez, com o contador gravado como se o tempo tivesse passado.
        for attempt in 1...5 {
            try store.update(AttemptRecord(failures: UInt32(attempt - 1), uptimeDeadline: 0, bootSession: PINPolicy.bootSession).encoded,
                             account: "pin.tentativas")
            if attempt < 5 {
                #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: UInt32(5 - attempt))) { try vault.unlock(pin: secure(wrongPIN)) }
            } else {
                #expect(throws: RootKeyVault.Failure.wiped) { try vault.unlock(pin: secure(wrongPIN)) }
            }
        }
        #expect(store.raw("rk.pin") == nil)
    }

    @Test("Queda no meio da migracao do PIN, em cada fase: o dono sempre abre com o PIN, e a proxima abertura termina")
    func quedaNoMeioDoPIN() throws {
        // 1. A chave do pendente nao nasce: nada muda.
        do {
            let (vault, _, wrapper, rk) = try makeClassic(biometry: false)
            wrapper.postQuantum = SoftwareKEM()
            wrapper.failCreating = .pinPending
            try vault.unlock(pin: secure(pin)).wipe()
            #expect(!vault.slotIsHybrid(suffix: ""))
            wrapper.failCreating = nil
            let opened = try vault.unlock(pin: secure(pin))
            defer { opened.wipe() }
            #expect(bytes(opened) == rk && vault.slotIsHybrid(suffix: ""))
        }
        // 2. A ML-KEM cria e nao abre (a conferencia do pendente falha): fica o de antes, e o PIN certo zera o contador.
        do {
            let (vault, store, wrapper, rk) = try makeClassic(biometry: false)
            let kem = SoftwareKEM()
            kem.failDecapsulating = true
            wrapper.postQuantum = kem
            let opened = try vault.unlock(pin: secure(pin))
            #expect(bytes(opened) == rk)
            opened.wipe()
            #expect(!vault.slotIsHybrid(suffix: "") && store.raw("rk.pin.novo") == nil)
            #expect(vault.failureCount() == 0)
            #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.unlock(pin: secure(wrongPIN)) }
            #expect(vault.failureCount() == 1)
        }
        // 3. O antigo nao sai (antes do ponto sem volta): o pendente sai, fica o de antes.
        do {
            let (vault, store, wrapper, rk) = try makeClassic(biometry: false)
            wrapper.postQuantum = SoftwareKEM()
            store.failDeleting = ["rk.pin"]
            try vault.unlock(pin: secure(pin)).wipe()
            #expect(!vault.slotIsHybrid(suffix: "") && store.raw("rk.pin.novo") == nil)
            store.failDeleting = []
            let opened = try vault.unlock(pin: secure(pin))
            defer { opened.wipe() }
            #expect(bytes(opened) == rk && vault.slotIsHybrid(suffix: ""))
        }
        // 4. Depois do ponto sem volta, a promocao cai: so o pendente hibrido; o PIN certo o abre e promove.
        do {
            let (vault, store, wrapper, rk) = try makeClassic(biometry: false)
            wrapper.postQuantum = SoftwareKEM()
            store.failAdding = ["rk.pin"]
            try vault.unlock(pin: secure(pin)).wipe()
            #expect(store.raw("rk.pin") == nil && HybridWrap.isHybrid(store.raw("rk.pin.novo") ?? Data()))
            // PIN errado com so o pendente: conta igual.
            #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.unlock(pin: secure(wrongPIN)) }
            #expect(vault.failureCount() == 1)
            store.failAdding = []
            let opened = try vault.unlock(pin: secure(pin))
            defer { opened.wipe() }
            #expect(bytes(opened) == rk && vault.slotIsHybrid(suffix: "") && store.raw("rk.pin.novo") == nil)
        }
    }

    // MARK: A versao anterior

    @Test("A versao anterior nao le o registro 4 nem o 5, e um registro que a versao nao le devolve a tentativa, com o PIN certo ou errado")
    func versaoAnteriorNaoConta() throws {
        let (vault, store, wrapper, _) = try makeClassic(biometry: false)
        wrapper.postQuantum = SoftwareKEM()
        try vault.unlock(pin: secure(pin)).wipe()
        let hybridRecord = try #require(store.raw("pin.kdf"))
        #expect(!previousBuildReadsSlot(hybridRecord))
        let labeled = try RootKeyVault.SlotRecord.encode(salt: Array(repeating: 1, count: 16), kdf: fastKDF, label: Data([9, 9]), hybrid: true)
        #expect(!previousBuildReadsSlot(labeled))
        #expect(previousBuildReadsSlot(try RootKeyVault.SlotRecord.encode(salt: Array(repeating: 1, count: 16), kdf: fastKDF, label: nil, hybrid: false)))
        // O caminho da versao anterior diante do 4 e o desta diante de um formato que ela nao conhece: o mesmo registro com o
        // ultimo byte de uma versao futura. Nada e conferido, e a tentativa volta, com o PIN certo e com o errado.
        var future = [UInt8](hybridRecord)
        future[future.count - 1] = 9
        try store.update(Data(future), account: "pin.kdf")
        for guess in [pin, wrongPIN, wrongPIN, wrongPIN] {
            #expect(throws: RootKeyVault.Failure.storage) { try vault.unlock(pin: secure(guess)) }
            #expect(vault.failureCount() == 0)
        }
        // O registro que diz "de antes" com o embrulho hibrido (ou o contrario) nao foi gravado por este cofre: recusa, e a
        // tentativa volta (nada foi conferido).
        try store.update(Data(future.dropLast() + [RootKeyVault.SlotFormat.version]), account: "pin.kdf")
        #expect(throws: RootKeyVault.Failure.storage) { try vault.unlock(pin: secure(pin)) }
        #expect(vault.failureCount() == 0)
    }

    // MARK: O rk.bio

    @Test("Ao abrir o app pelo rosto sem rk.bio.novo, o rk.bio de antes vai para o hibrido, conferido na hora com o texto da migracao; uma vez so; nas operacoes, nunca na hora")
    func migraORosto() throws {
        let (vault, store, wrapper, rk) = try makeClassic()
        try vault.unlock(pin: secure(pin)).wipe()
        wrapper.postQuantum = SoftwareKEM()
        #expect(vault.biometrySlotIsUpgraded == false)
        let before = wrapper.faceReasons.count
        let opened = try vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar")
        #expect(bytes(opened) == rk)
        opened.wipe()
        #expect(vault.biometrySlotIsUpgraded == true && store.raw("rk.bio.novo") == nil)
        #expect(wrapper.upgradeSteps == ["prepare", "finish"])
        // O que o duble prova: os pedidos de rosto que o cofre fez (abrir e conferir, com o texto de cada um). Quantos Face ID o
        // iPhone mostra nao se ve aqui: e do teste no aparelho (docs/cofre-pos-quantico.md §6).
        #expect(Array(wrapper.faceReasons.dropFirst(before)) == ["abrir", "reforcar"])
        // Uma vez so: a proxima abertura nao embrulha nem confere; so a limpeza idempotente da chave de antes.
        try vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar").wipe()
        #expect(Array(wrapper.faceReasons.dropFirst(before)) == ["abrir", "reforcar", "abrir"])
        #expect(wrapper.upgradeSteps == ["prepare", "finish", "finish"])
        // Sem o texto da migracao (as operacoes), nada na hora.
        let (other, _, otherWrapper, _) = try makeClassic()
        try other.unlock(pin: secure(pin)).wipe()
        otherWrapper.postQuantum = SoftwareKEM()
        try other.unlockWithBiometry(reason: "assinar").wipe()
        #expect(other.biometrySlotIsUpgraded == false && otherWrapper.upgradeSteps.isEmpty)
    }

    @Test("O rosto da conferencia recusado, o rk.bio que nao atualiza e o preparo que sobrou: o de antes fica e continua abrindo")
    func rostoRecusadoNaoMuda() throws {
        let (vault, store, wrapper, rk) = try makeClassic()
        try vault.unlock(pin: secure(pin)).wipe()
        wrapper.postQuantum = SoftwareKEM()
        let classic = try #require(store.raw("rk.bio"))
        // A conferencia (o segundo pedido) recusada: nao conta para o teto.
        wrapper.refuseFaceFrom = wrapper.faces + 2
        try vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar").wipe()
        #expect(store.raw("rk.bio") == classic && store.raw("rk.bio.novo") == nil)
        #expect(wrapper.upgradeSteps == ["prepare", "abandon"])
        #expect(store.raw("bio.perdido") == nil && store.raw("bio.espera") == nil, "recusar nao e perder o Face ID")
        #expect(store.raw("pq.falhas.bio") == nil)
        wrapper.refuseFaceFrom = nil
        // O update do rk.bio falha (o ponto sem volta nao passa): conta uma.
        store.failUpdating = ["rk.bio"]
        try vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar").wipe()
        #expect(store.raw("rk.bio") == classic && store.raw("rk.bio.novo") == nil)
        #expect(store.raw("pq.falhas.bio")?.first == 1)
        store.failUpdating = []
        // Uma queda deixou um rk.bio.novo estragado: o proprio rosto da abertura o confere, sem pedido a mais; ele nao abre a
        // mesma RK, sai e conta. A abertura seguinte migra.
        try store.add(Data([1, 2, 3]), account: "rk.bio.novo", protection: .standard, context: nil)
        let opened = try vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar")
        #expect(bytes(opened) == rk)
        opened.wipe()
        #expect(store.raw("rk.bio.novo") == nil && vault.biometrySlotIsUpgraded == false)
        #expect(store.raw("pq.falhas.bio")?.first == 2)
        try vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar").wipe()
        #expect(vault.biometrySlotIsUpgraded == true && store.raw("pq.falhas.bio") == nil)
        try vault.unlockWithBiometry(reason: "abrir").wipe()
    }

    @Test("Como no Android (a chave do rosto pede a biometria para cifrar): o PIN nao grava rk.bio.novo; ligar faz dois pedidos, a migracao dois a mais com o texto dela")
    func comoNoAndroid() throws {
        let (vault, store, wrapper, rk) = try makeClassic()
        wrapper.wrapAsksFace = true
        wrapper.postQuantum = SoftwareKEM()
        let before = wrapper.faceReasons.count
        try vault.unlock(pin: secure(pin)).wipe()
        #expect(store.raw("rk.bio.novo") == nil && wrapper.faceReasons.count == before, "no Android o PIN sozinho nao pede biometria")
        try vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar").wipe()
        #expect(Array(wrapper.faceReasons.dropFirst(before)) == ["abrir", "reforcar", "reforcar"])
        #expect(vault.biometrySlotIsUpgraded == true)
        // Religar: o embrulho e a conferencia.
        let fresh = SecureBytes.from(rk)
        defer { fresh.wipe() }
        try vault.disableBiometry(pin: secure(pin), reason: "desligar")
        let beforeEnable = wrapper.faces
        try vault.enableBiometry(rk: fresh, reason: "ligar")
        #expect(wrapper.faces == beforeEnable + 2)
        // O embrulho recusado no ligar: o Face ID nao liga, nada sobra.
        try vault.disableBiometry(pin: secure(pin), reason: "desligar")
        wrapper.refuseBiometry = true
        #expect(throws: RootKeyVault.Failure.cancelled) { try vault.enableBiometry(rk: fresh, reason: "ligar") }
        #expect(!vault.isBiometryEnabled)
    }

    // MARK: O Super Security

    @Test("O rk.and de antes vai para o 6 ao abrir o app, com o rosto a mais; a versao anterior nao le o 6 e nao conta")
    func migraOReforcado() throws {
        let (vault, store, wrapper, rk) = try makeClassic()
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .continue, check: { _ in })
        #expect(store.raw("rk.and")?.first == HardenedHeader.version)
        wrapper.postQuantum = SoftwareKEM()
        // Numa operacao, nunca migra.
        try vault.unlockHardened(pin: secure(pin), reason: "assinar", use: .operation, upgradeReason: "reforcar").wipe()
        #expect(store.raw("rk.and")?.first == HardenedHeader.version)
        let opened = try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp, upgradeReason: "reforcar")
        #expect(bytes(opened) == rk)
        opened.wipe()
        let record = try #require(store.raw("rk.and"))
        #expect(record.first == HardenedHeader.hybridVersion)
        #expect(!previousBuildReadsHeader(record))
        #expect(vault.failureCount() == 0)
        let again = try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp, upgradeReason: "reforcar")
        defer { again.wipe() }
        #expect(bytes(again) == rk)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) {
            try vault.unlockHardened(pin: secure(wrongPIN), reason: "abrir", use: .openApp)
        }
        #expect(vault.failureCount() == 1)
        // Um cabecalho que a versao nao conhece (o 6 para a anterior): armazenamento, antes de contar.
        var future = [UInt8](record)
        future[0] = 9
        try store.update(Data(future), account: "rk.and")
        for guess in [pin, wrongPIN] {
            #expect(throws: RootKeyVault.Failure.storage) { try vault.unlockHardened(pin: secure(guess), reason: "abrir", use: .openApp) }
            #expect(vault.failureCount() == 1)
        }
    }

    @Test("O Super Security ligado num aparelho com a ML-KEM ja nasce no 6, e o bilhete da calculadora no 2")
    func reforcadoNovo() throws {
        let store = MemoryStore()
        let wrapper = SoftwareWrapper()
        wrapper.postQuantum = SoftwareKEM()
        let vault = RootKeyVault(store: store, wrapper: wrapper, pinParameters: fastKDF)
        vault.biometryAvailability = { .available }
        vault.hardenedBiometryStatus = { .ready }
        vault.hardenedDomainState = { ownerFace }
        let rk = try vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try vault.enableBiometry(rk: rk, reason: "ligar")
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .wait, check: { _ in })
        #expect(store.raw("rk.and")?.first == HardenedHeader.hybridVersion)
        let header = try vault.readHardened().header
        try vault.writeCalculatorTicketLocked(header: header, pin: secure(pin))
        let ticket = try #require(store.raw("and.calc"))
        #expect(ticket.first == CalculatorTicket.hybridVersion && !previousBuildReadsTicket(ticket))
        #expect(CalculatorTicket(ticket)?.matches(header) == true)
        // O bilhete que diz 1 com o embrulho hibrido nao e lido.
        var wrong = [UInt8](ticket)
        wrong[0] = CalculatorTicket.version
        #expect(CalculatorTicket(Data(wrong)) == nil)
        let opened = try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp)
        defer { opened.wipe() }
        #expect(bytes(opened) == bytes(rk))
    }
}

#if canImport(Security) && canImport(LocalAuthentication)
/// O SE deste Mac cria uma chave agora? Com a tela bloqueada ele recusa (AKS -536870174, visto em 06/12/2026): os testes de
/// baixo ficam de fora e aparecem como pulados, nunca como aprovados.
private let enclaveUsable: Bool = {
    guard #available(iOS 26.0, macOS 26.0, *), SecureEnclave.isAvailable else { return false }
    // A chave do rosto tambem: numa maquina sem biometria (a do CI) a de uso nasce e a do rosto da `unavailable`
    // (13/12/2026), e o teste de baixo usa as duas.
    let kem = EnclaveMLKEM()
    return (try? kem.encapsulateToNewKey(access: .usage)) != nil && (try? kem.encapsulateToNewKey(access: .biometry)) != nil
}()

extension SystemAuthenticationSuites {
/// O Secure Enclave deste Mac, quando ha: so chaves temporarias da ML-KEM, que nunca vao para o chaveiro (a
/// `dataRepresentation` fica na memoria do teste). As P-256 do cofre vem do duble do chaveiro (`AuditingEnclaveKeychain`).
@Suite("Cofre pos-quantico no Secure Enclave de verdade", .serialized, .enabled(if: enclaveUsable, "o SE deste Mac nao cria chave agora"))
struct PostQuantumEnclaveTests {
    @Test("A ML-KEM-1024 do SE: abre o que fecha, a representacao adulterada recusa, e a do rosto nao abre sem o rosto")
    func mlkemDoSE() throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        let kem = EnclaveMLKEM()
        let made = try kem.encapsulateToNewKey(access: .usage)
        let back = try kem.decapsulate(made.encapsulated, keyData: made.keyData, access: .usage, context: nil)
        #expect(made.shared.withUnsafeBytes { Array($0) } == back.withUnsafeBytes { Array($0) })
        var tampered = made.keyData
        tampered[tampered.count / 2] ^= 1
        #expect(throws: (any Error).self) { try kem.decapsulate(made.encapsulated, keyData: tampered, access: .usage, context: nil) }
        // A camada inteira com a ML-KEM do SE.
        let secret = SecureBytes.from(Array(repeating: 3, count: 61))
        let layer = try PostQuantumLayer.seal(secret, slot: .pin, kem: kem)
        #expect(try PostQuantumLayer.open(layer, slot: .pin, kem: kem, context: nil).withUnsafeBytes { Array($0) } == Array(repeating: 3, count: 61))
        // A chave do rosto nasce sem pedir nada; abrir com um contexto que nao deixa interface recusa como "nao desta vez".
        let face = try kem.encapsulateToNewKey(access: .biometry)
        let mute = LAContext()
        mute.interactionNotAllowed = true
        defer { mute.invalidate() }
        do {
            _ = try kem.decapsulate(face.encapsulated, keyData: face.keyData, access: .biometry, context: mute)
            Issue.record("a ML-KEM do rosto abriu sem o rosto")
        } catch {
            #expect(PostQuantumLayer.classify(error) == .cancelled)
        }
    }

    @Test("O SecureEnclaveWrapper com a ML-KEM do SE: o cofre novo nasce no formato de antes, o canario do SE prova depois de reiniciar e o slot migra; PIN errado conta, PIN certo abre, nenhuma chave do PIN com interface")
    func wrapperComOSE() throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        let keychain = AuditingEnclaveKeychain()
        let store = MemoryStore()
        let vault = RootKeyVault(store: store, wrapper: SecureEnclaveWrapper(keychain: keychain, postQuantum: EnclaveMLKEM()), pinParameters: fastKDF)
        vault.biometryAvailability = { .available }
        let rk = try vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        // O canario entre boots (pentest final, 07/12/2026): nada hibrido antes de ele abrir em outro boot.
        #expect(!HybridWrap.isHybrid(store.raw("rk.pin") ?? Data()))
        #expect(store.raw("pq.canario") != nil)
        try vault.unlock(pin: secure(pin)).wipe()
        #expect(!HybridWrap.isHybrid(store.raw("rk.pin") ?? Data()))
        // O reinicio: outro boot, e o tempo desde ele recomeca. O canario foi fechado e e aberto pela ML-KEM do SE deste Mac.
        vault.bootClock = { (Array(repeating: 9, count: 16), 1) }
        try vault.unlock(pin: secure(pin)).wipe()
        #expect(vault.postQuantumProven(.usage))
        // Com a guarda do slot de antes (segunda revisao de 08/12/2026), como em `migrateThroughWrapper`: o hibrido nasce no
        // pendente e o principal de antes fica. Este teste ainda esperava o principal hibrido logo aqui, e so nao acusava porque
        // era pulado enquanto o SE deste Mac nao criava chave.
        #expect(!HybridWrap.isHybrid(store.raw("rk.pin") ?? Data()) && vault.slotIsHybrid(suffix: ".novo"))
        // Mais dois boots: o hibrido reabre e o principal novo nasce; o principal novo reabre e o pendente sai.
        vault.bootClock = { (Array(repeating: 10, count: 16), 0.5) }
        try vault.unlock(pin: secure(pin)).wipe()
        vault.bootClock = { (Array(repeating: 11, count: 16), 0.25) }
        try vault.unlock(pin: secure(pin)).wipe()
        #expect(HybridWrap.isHybrid(store.raw("rk.pin") ?? Data()) && store.raw("rk.pin.novo") == nil)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.unlock(pin: secure(wrongPIN)) }
        #expect(vault.failureCount() == 1)
        let opened = try vault.unlock(pin: secure(pin))
        defer { opened.wipe() }
        #expect(bytes(opened) == bytes(rk))
        #expect(!keychain.calls.contains { SecureEnclaveWrapper.requiresApplicationPassword($0.slot) && $0.interactive })
    }

    @Test("O SecureEnclaveWrapper migra o slot do PIN de antes com a ML-KEM do SE")
    func wrapperMigra() throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        try migrateThroughWrapper(EnclaveMLKEM())
    }
}
}

/// O `SecureEnclaveWrapper` de verdade com o duble do chaveiro: a mesma conta do SE, antes sem e depois com a ML-KEM.
private func migrateThroughWrapper(_ kem: any PostQuantumKEM, mode: AuditingEnclaveKeychain.PINKeyDeletion = .deletesWithCredential) throws {
    let keychain = AuditingEnclaveKeychain(mode)
    let store = MemoryStore()
    let classic = RootKeyVault(store: store, wrapper: SecureEnclaveWrapper(keychain: keychain), pinParameters: fastKDF)
    let rk = try classic.setUp(pin: secure(pin))
    defer { rk.wipe() }
    #expect(!HybridWrap.isHybrid(store.raw("rk.pin") ?? Data()))
    // A mesma chave do SE (o mesmo chaveiro), agora com a ML-KEM: a atualizacao.
    let vault = RootKeyVault(store: store, wrapper: SecureEnclaveWrapper(keychain: keychain, postQuantum: kem), pinParameters: fastKDF)
    // O primeiro PIN so planta o canario; depois de reiniciar, ele prova e a migracao comeca (pentest final, 07/12/2026), com a
    // guarda do slot de antes (segunda revisao de 08/12/2026): o hibrido no pendente, e o de antes intacto.
    try vault.unlock(pin: secure(pin)).wipe()
    #expect(!vault.slotIsHybrid(suffix: "") && store.raw("pq.canario") != nil)
    let old = store.raw("rk.pin")
    vault.bootClock = { (Array(repeating: 9, count: 16), 1) }
    try vault.unlock(pin: secure(pin)).wipe()
    #expect(!vault.slotIsHybrid(suffix: "") && vault.slotIsHybrid(suffix: ".novo") && store.raw("rk.pin") == old)
    #expect(vault.pinHold?.candidate == .pending)
    // Outro boot: o hibrido reabriu, o de antes sai e o principal novo nasce ao lado do pendente. Com a chave de antes que o
    // chaveiro nao deixa apagar, a nova e achada pelo rotulo, como na troca de PIN.
    vault.bootClock = { (Array(repeating: 10, count: 16), 0.5) }
    try vault.unlock(pin: secure(pin)).wipe()
    #expect(vault.slotIsHybrid(suffix: "") && vault.slotIsHybrid(suffix: ".novo") && vault.pinHold?.candidate == .main)
    // Outro boot: o principal novo reabriu, e o pendente sai.
    vault.bootClock = { (Array(repeating: 11, count: 16), 0.25) }
    try vault.unlock(pin: secure(pin)).wipe()
    #expect(vault.slotIsHybrid(suffix: "") && store.raw("rk.pin.novo") == nil && vault.pinHold.map { _ in false } ?? true)
    #expect(store.raw("pq.pin.guarda").map { _ in false } ?? true)
    let opened = try vault.unlock(pin: secure(pin))
    defer { opened.wipe() }
    #expect(bytes(opened) == bytes(rk))
    #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.unlock(pin: secure(wrongPIN)) }
    #expect(vault.failureCount() == 1)
    #expect(!keychain.calls.contains { SecureEnclaveWrapper.requiresApplicationPassword($0.slot) && $0.interactive })
}

extension SystemAuthenticationSuites {
@Suite("Cofre pos-quantico no SecureEnclaveWrapper, com o duble da ML-KEM")
struct PostQuantumWrapperTests {
    @Test("O SecureEnclaveWrapper migra o slot do PIN de antes com o duble da ML-KEM, sem nenhuma chave do PIN com interface",
          arguments: AuditingEnclaveKeychain.PINKeyDeletion.allCases)
    func wrapperMigraComDuble(mode: AuditingEnclaveKeychain.PINKeyDeletion) throws { try migrateThroughWrapper(SoftwareKEM(), mode: mode) }

    @Test("O rosto pelo SecureEnclaveWrapper: a ML-KEM da kbio recebe o mesmo LAContext da busca da chave do rosto, ja sem interface; se ela pedisse outro rosto, falha limpa, nunca como rosto recusado; a vigia hibrida abre no mesmo contexto")
    func rostoPeloWrapper() throws {
        let keychain = AuditingEnclaveKeychain()
        let kem = SoftwareKEM()
        let wrapper = SecureEnclaveWrapper(keychain: keychain, postQuantum: kem)
        try wrapper.createKey(.biometry)
        let rk = SecureBytes.from(Array(repeating: 5, count: 32))
        let blob = try wrapper.wrap(rk, slot: .biometry, reason: "ligar")
        #expect(HybridWrap.isHybrid(blob) && wrapper.isUpgraded(blob, slot: .biometry))
        #expect(kem.created == [.biometry])
        let opened = try wrapper.unwrap(blob, slot: .biometry, reason: "abrir")
        #expect(bytes(opened) == bytes(rk))
        // O contexto: o objeto que buscou a chave do rosto (o do Face ID) e o que chegou a ML-KEM, ja sem interface.
        let faceLookup = keychain.lookupContexts.last { $0.slot == .biometry }?.context
        let seen = try #require(kem.faceContexts.last)
        #expect(seen.id != nil && seen.id == faceLookup && seen.muted)
        // A ML-KEM que pedisse o proprio rosto: falha limpa (`failed`), que a migracao conta, e nunca um segundo pedido.
        kem.asksOwnFace = true
        #expect(throws: EnclaveError.failed("camada pos-quantica")) { try wrapper.unwrap(blob, slot: .biometry, reason: "abrir") }
        kem.asksOwnFace = false
        // O rk.bio de antes aberto pelo rosto e o rk.bio.novo hibrido na mesma sessao: a vigia.
        let classic = try SecureEnclaveWrapper(keychain: keychain).wrap(rk, slot: .biometry)
        #expect(!HybridWrap.isHybrid(classic))
        let (first, watch) = try wrapper.unwrap(classic, slot: .biometry, reason: "abrir", watching: blob, with: .biometry)
        #expect(bytes(first) == bytes(rk))
        guard case .opened(let staged) = watch else {
            Issue.record("a vigia hibrida nao abriu no mesmo contexto")
            return
        }
        #expect(bytes(staged) == bytes(rk))
        let watchFace = keychain.lookupContexts.last { $0.slot == .biometry }?.context
        #expect(kem.faceContexts.last?.id == watchFace && kem.faceContexts.last?.muted == true)
        // A kand.bio e a kand.qualquer ficam no ECIES: embrulham o miolo, que ja e hibrido.
        try wrapper.createKey(.hardenedBiometry)
        let middle = SecureBytes.from(Array(repeating: 6, count: 100))
        #expect(!HybridWrap.isHybrid(try wrapper.wrap(middle, slot: .hardenedBiometry)))
        #expect(!wrapper.upgradesWraps(.hardenedBiometry) && !wrapper.upgradesWraps(.device))
    }
}
}
#endif

// MARK: As correcoes das tres revisoes (06/12)

private func vaultWith(_ kem: SoftwareKEM?, biometry: Bool = true, wrapAsksFace: Bool = false) throws -> (RootKeyVault, MemoryStore, SoftwareWrapper, [UInt8]) {
    let store = MemoryStore()
    let wrapper = SoftwareWrapper()
    wrapper.wrapAsksFace = wrapAsksFace
    wrapper.postQuantum = kem
    let vault = RootKeyVault(store: store, wrapper: wrapper, pinParameters: fastKDF)
    vault.biometryAvailability = { .available }
    vault.hardenedBiometryStatus = { .ready }
    vault.hardenedDomainState = { ownerFace }
    let rk = try vault.setUp(pin: secure(pin))
    defer { rk.wipe() }
    if biometry { try vault.enableBiometry(rk: rk, reason: "ligar") }
    return (vault, store, wrapper, bytes(rk))
}

@Suite("Cofre pos-quantico: as correcoes das tres revisoes")
struct PostQuantumReviewTests {
    // MARK: 1. O PIN provado nunca conta

    @Test("PIN certo com a ML-KEM que nao abre: a P-256 aceitou, a tentativa volta e nada apaga; o PIN errado continua contando")
    func pinProvadoNaoConta() throws {
        let kem = SoftwareKEM()
        let (vault, store, _, rk) = try vaultWith(kem, biometry: false)
        try vault.setWipeAfterErrors(5)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: 4)) { try vault.unlock(pin: secure(wrongPIN)) }
        #expect(vault.failureCount() == 1)
        kem.failDecapsulating = true
        for _ in 0..<6 {
            try store.update(AttemptRecord(failures: 1, uptimeDeadline: 0, bootSession: PINPolicy.bootSession).encoded, account: "pin.tentativas")
            #expect(throws: RootKeyVault.Failure.storage) { try vault.unlock(pin: secure(pin)) }
            #expect(vault.failureCount() == 1)
        }
        #expect(store.raw("rk.pin") != nil, "o PIN certo nunca apaga")
        try store.update(AttemptRecord(failures: 1, uptimeDeadline: 0, bootSession: PINPolicy.bootSession).encoded, account: "pin.tentativas")
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: 3)) { try vault.unlock(pin: secure(wrongPIN)) }
        #expect(vault.failureCount() == 2)
        kem.failDecapsulating = false
        try store.update(AttemptRecord(failures: 2, uptimeDeadline: 0, bootSession: PINPolicy.bootSession).encoded, account: "pin.tentativas")
        let opened = try vault.unlock(pin: secure(pin))
        defer { opened.wipe() }
        #expect(bytes(opened) == rk && vault.failureCount() == 0)
    }

    @Test("Registro 4 com um embrulho da versao 2 (de uma versao mais nova): a tentativa volta, com o PIN certo; sem a senha de aplicativo valendo (o Android), tambem com o errado")
    func versaoMaisNovaDevolve() throws {
        let (vault, store, _, _) = try vaultWith(SoftwareKEM(), biometry: false)
        #expect(store.raw("pin.kdf")?.last == RootKeyVault.SlotFormat.hybridVersion)
        var blob = [UInt8](try #require(store.raw("rk.pin")))
        blob[1] = HybridWrap.passwordBoundVersion
        try store.update(Data(blob), account: "rk.pin")
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.unlock(pin: secure(wrongPIN)) }
        #expect(vault.failureCount() == 1, "no iPhone o chaveiro recusou o PIN errado antes do formato")
        for _ in 0..<3 {
            #expect(throws: RootKeyVault.Failure.storage) { try vault.unlock(pin: secure(pin)) }
            #expect(vault.failureCount() == 1)
        }
        store.enforcesApplicationPassword = false
        for guess in [pin, wrongPIN, wrongPIN] {
            #expect(throws: RootKeyVault.Failure.storage) { try vault.unlock(pin: secure(guess)) }
            #expect(vault.failureCount() == 1)
        }
    }

    @Test("Super Security: PIN certo com a ML-KEM que nao abre devolve a tentativa; o errado conta")
    func pinProvadoNoReforcado() throws {
        let kem = SoftwareKEM()
        let (vault, store, _, rk) = try vaultWith(kem)
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .continue, check: { _ in })
        #expect(store.raw("rk.and")?.first == HardenedHeader.hybridVersion)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) {
            try vault.unlockHardened(pin: secure(wrongPIN), reason: "abrir", use: .openApp)
        }
        #expect(vault.failureCount() == 1)
        kem.failDecapsulating = true
        for _ in 0..<3 {
            try store.update(AttemptRecord(failures: 1, uptimeDeadline: 0, bootSession: PINPolicy.bootSession).encoded, account: "pin.tentativas")
            #expect(throws: RootKeyVault.Failure.storage) { try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp) }
            #expect(vault.failureCount() == 1)
        }
        kem.failDecapsulating = false
        try store.update(AttemptRecord(failures: 1, uptimeDeadline: 0, bootSession: PINPolicy.bootSession).encoded, account: "pin.tentativas")
        let opened = try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp)
        defer { opened.wipe() }
        #expect(bytes(opened) == rk && vault.failureCount() == 0)
    }

    // MARK: 2. A calculadora migra

    @Test("Calculadora no modo normal (iPhone): o PIN grava o rk.bio.novo, o rosto da calculadora o confere, sem pedido a mais")
    func calculadoraNormal() throws {
        let (vault, store, wrapper, rk) = try vaultWith(nil)
        try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        wrapper.postQuantum = SoftwareKEM()
        let before = wrapper.faceReasons.count
        let opened = try vault.unlockFromCalculator(pin: secure(pin), reason: "Confirme que é você")
        #expect(bytes(opened) == rk)
        opened.wipe()
        #expect(vault.slotIsHybrid(suffix: "") && vault.biometrySlotIsUpgraded == true && store.raw("rk.bio.novo") == nil)
        #expect(Array(wrapper.faceReasons.dropFirst(before)) == ["Confirme que é você"])
        #expect(!wrapper.faceReasons.contains("Reforçar a proteção da Escalibur"))
    }

    @Test("Calculadora no modo normal (Android): a AES nova com o texto neutro da calculadora")
    func calculadoraNormalAndroid() throws {
        let (vault, _, wrapper, _) = try vaultWith(nil, wrapAsksFace: true)
        try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        wrapper.postQuantum = SoftwareKEM()
        let before = wrapper.faceReasons.count
        try vault.unlockFromCalculator(pin: secure(pin), reason: "Confirme que é você").wipe()
        #expect(vault.biometrySlotIsUpgraded == true)
        #expect(Array(wrapper.faceReasons.dropFirst(before)) == Array(repeating: "Confirme que é você", count: 3))
    }

    @Test("Calculadora com o Super Security: o rk.and vai para o 6 e o and.calc e regravado no 2, e o seguinte abre")
    func calculadoraReforcada() throws {
        let (vault, store, wrapper, rk) = try vaultWith(nil)
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .continue, check: { _ in })
        try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        #expect(store.raw("rk.and")?.first == HardenedHeader.version && store.raw("and.calc")?.first == CalculatorTicket.version)
        wrapper.postQuantum = SoftwareKEM()
        let opened = try vault.unlockFromCalculator(pin: secure(pin), reason: "Confirme que é você")
        #expect(bytes(opened) == rk)
        opened.wipe()
        #expect(store.raw("rk.and")?.first == HardenedHeader.hybridVersion)
        let ticket = try #require(store.raw("and.calc"))
        #expect(ticket.first == CalculatorTicket.hybridVersion)
        #expect(CalculatorTicket(ticket)?.matches(try vault.readHardened().header) == true)
        #expect(!wrapper.faceReasons.contains("Reforçar a proteção da Escalibur"))
        let again = try vault.unlockFromCalculator(pin: secure(pin), reason: "Confirme que é você")
        defer { again.wipe() }
        #expect(bytes(again) == rk && vault.failureCount() == 0)
    }

    // MARK: 3. O PIN tambem leva o rk.bio

    @Test("iPhone: o PIN certo grava o rk.bio.novo sem pedir rosto; o proximo rosto, mesmo numa operacao, o confere na mesma sessao")
    func pinPreparaORosto() throws {
        let (vault, store, wrapper, rk) = try vaultWith(nil)
        wrapper.postQuantum = SoftwareKEM()
        let before = wrapper.faceReasons.count
        try vault.unlock(pin: secure(pin)).wipe()
        #expect(HybridWrap.isHybrid(store.raw("rk.bio.novo") ?? Data()) && wrapper.faceReasons.count == before)
        #expect(vault.biometrySlotIsUpgraded == false)
        let opened = try vault.unlockWithBiometry(reason: "assinar")
        #expect(bytes(opened) == rk)
        opened.wipe()
        #expect(vault.biometrySlotIsUpgraded == true && store.raw("rk.bio.novo") == nil)
        #expect(Array(wrapper.faceReasons.dropFirst(before)) == ["assinar"])
        #expect(wrapper.upgradeSteps == ["finish"])
        try vault.unlockWithBiometry(reason: "abrir").wipe()
    }

    @Test("PIN e rosto juntos: no iPhone o PIN grava o rk.bio.novo e o rosto do mesmo fluxo o confere, sem pedido a mais; no Android, que ja pediu a digital, migra ali")
    func pinERosto() throws {
        do {
            let (vault, store, wrapper, rk) = try vaultWith(nil)
            wrapper.postQuantum = SoftwareKEM()
            let before = wrapper.faceReasons.count
            let opened = try vault.unlockWithPINAndBiometry(pin: secure(pin), reason: "confirmar")
            #expect(bytes(opened) == rk)
            opened.wipe()
            #expect(Array(wrapper.faceReasons.dropFirst(before)) == ["confirmar"])
            #expect(vault.biometrySlotIsUpgraded == true && store.raw("rk.bio.novo") == nil)
            try vault.unlockWithBiometry(reason: "abrir").wipe()
        }
        do {
            let (vault, store, wrapper, _) = try vaultWith(nil, wrapAsksFace: true)
            wrapper.postQuantum = SoftwareKEM()
            try vault.unlockWithPINAndBiometry(pin: secure(pin), reason: "confirmar").wipe()
            #expect(vault.biometrySlotIsUpgraded == true && store.raw("rk.bio.novo") == nil)
        }
    }

    // MARK: 4. O teto e o segundo rosto

    @Test("Teto: 3 falhas que nao sao o rosto recusado na mesma versao do sistema param de tentar sem pedir nada; outra versao tenta de novo")
    func teto() throws {
        let (vault, store, wrapper, rk) = try vaultWith(nil)
        let kem = SoftwareKEM()
        wrapper.postQuantum = kem
        try store.delete("rk.bio.novo")
        vault.systemVersion = "Version 26.1"
        kem.asksOwnFace = true
        for round in 1...3 {
            let before = wrapper.faceReasons.count
            try vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar").wipe()
            #expect(Array(wrapper.faceReasons.dropFirst(before)) == ["abrir", "reforcar"])
            #expect(store.raw("pq.falhas.bio")?.first == UInt8(round) && vault.biometrySlotIsUpgraded == false)
        }
        let capped = wrapper.faceReasons.count
        let steps = wrapper.upgradeSteps.count
        let opened = try vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar")
        #expect(bytes(opened) == rk)
        opened.wipe()
        #expect(Array(wrapper.faceReasons.dropFirst(capped)) == ["abrir"], "no teto, nenhum pedido a mais")
        #expect(wrapper.upgradeSteps.count == steps)
        // O PIN tambem nao prepara.
        try vault.unlock(pin: secure(pin)).wipe()
        #expect(store.raw("rk.bio.novo") == nil)
        // Sistema novo: tenta de novo, e o sucesso zera.
        kem.asksOwnFace = false
        vault.systemVersion = "Version 26.2"
        try vault.unlock(pin: secure(pin)).wipe()
        try vault.unlockWithBiometry(reason: "abrir").wipe()
        #expect(vault.biometrySlotIsUpgraded == true && store.raw("pq.falhas.bio") == nil)
    }

    @Test("Teto do slot do PIN: a ML-KEM que nao abre conta 3 vezes e para; outra versao do sistema tenta de novo")
    func tetoDoPIN() throws {
        let (vault, store, wrapper, rk) = try vaultWith(nil, biometry: false)
        let kem = SoftwareKEM()
        kem.failDecapsulating = true
        wrapper.postQuantum = kem
        vault.systemVersion = "Version 26.1"
        for round in 1...3 {
            try vault.unlock(pin: secure(pin)).wipe()
            #expect(store.raw("pq.falhas.pin")?.first == UInt8(round) && !vault.slotIsHybrid(suffix: ""))
        }
        let created = kem.created.count
        try vault.unlock(pin: secure(pin)).wipe()
        #expect(kem.created.count == created, "no teto, nem a chave nova nasce")
        kem.failDecapsulating = false
        vault.systemVersion = "Version 26.2"
        let opened = try vault.unlock(pin: secure(pin))
        defer { opened.wipe() }
        #expect(bytes(opened) == rk && vault.slotIsHybrid(suffix: "") && store.raw("pq.falhas.pin") == nil)
    }

    @Test("Android: a AES do StrongBox que cifra e nao abre ganha uma chance no TEE antes de contar; sem ela, conta")
    func strongBoxParaTEE() throws {
        do {
            let (vault, store, wrapper, _) = try vaultWith(nil, wrapAsksFace: true)
            wrapper.postQuantum = SoftwareKEM()
            wrapper.failFaceChecks = 1
            wrapper.fallbacksAvailable = 1
            try vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar").wipe()
            #expect(vault.biometrySlotIsUpgraded == true && store.raw("pq.falhas.bio") == nil)
            #expect(wrapper.upgradeSteps == ["prepare", "fallback", "finish"])
        }
        do {
            let (vault, store, wrapper, _) = try vaultWith(nil, wrapAsksFace: true)
            wrapper.postQuantum = SoftwareKEM()
            wrapper.failFaceChecks = 1
            try vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar").wipe()
            #expect(vault.biometrySlotIsUpgraded == false && store.raw("pq.falhas.bio")?.first == 1)
            #expect(wrapper.upgradeSteps == ["prepare", "abandon"])
        }
    }

    @Test("Teto do rk.and: a migracao que falha conta 3 vezes e para sem pedir o rosto a mais")
    func tetoDoReforcado() throws {
        let (vault, store, wrapper, _) = try vaultWith(nil)
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .continue, check: { _ in })
        let kem = SoftwareKEM()
        wrapper.postQuantum = kem
        vault.systemVersion = "Version 26.1"
        store.failUpdating = ["rk.and"]
        for round in 1...3 {
            try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp, upgradeReason: "reforcar").wipe()
            #expect(store.raw("pq.falhas.and")?.first == UInt8(round))
        }
        let before = wrapper.faceReasons.count
        try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp, upgradeReason: "reforcar").wipe()
        #expect(!wrapper.faceReasons.dropFirst(before).contains("reforcar"))
        #expect(store.raw("rk.and")?.first == HardenedHeader.version)
    }

    // MARK: 5. Nunca de volta ao formato de antes

    @Test("Com o pq.exigido, a troca do PIN com a ML-KEM quebrada recusa e nao rebaixa; apagar tudo leva a marca")
    func marcaNaoRebaixa() throws {
        let (vault, store, wrapper, rk) = try vaultWith(SoftwareKEM())
        #expect(store.raw("pq.exigido") != nil)
        let pinBlob = store.raw("rk.pin")
        wrapper.sealingBroken = true
        let key = SecureBytes.from(rk)
        defer { key.wipe() }
        #expect(throws: (any Error).self) { try vault.changePIN(rk: key, newPIN: secure("135790")) }
        #expect(store.raw("rk.pin") == pinBlob && store.raw("pin.kdf")?.last == RootKeyVault.SlotFormat.hybridVersion)
        // Religar o Face ID tambem recusa em vez de gravar so ECIES.
        try vault.disableBiometry(pin: secure(pin), reason: "desligar")
        #expect(throws: RootKeyVault.Failure.biometryKeyFailed) { try vault.enableBiometry(rk: key, reason: "ligar") }
        #expect(!vault.isBiometryEnabled)
        let opened = try vault.unlock(pin: secure(pin))
        defer { opened.wipe() }
        #expect(bytes(opened) == rk)
        #expect(vault.wipeAll())
        #expect(store.raw("pq.exigido") == nil)
    }

    @Test("Sem a ML-KEM nunca vista, sem marca: o cofre de antes continua trocando o PIN no formato de antes")
    func semMarcaFormatoDeAntes() throws {
        let (vault, store, _, rk) = try vaultWith(nil)
        #expect(store.raw("pq.exigido") == nil)
        let key = SecureBytes.from(rk)
        defer { key.wipe() }
        try vault.changePIN(rk: key, newPIN: secure("135790"))
        #expect(!vault.slotIsHybrid(suffix: "") && store.raw("pq.exigido") == nil)
    }

    // MARK: 6. Desligar o Super Security

    @Test("Desligar o Super Security com a chave do rosto que nao nasce: o erro proprio, e o modo calculadora fica; o rosto recusado ainda leva o modo")
    func desligarReforcadoMantemCalculadora() throws {
        do {
            let kem = SoftwareKEM()
            let (vault, store, _, _) = try vaultWith(kem)
            try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .continue, check: { _ in })
            try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
            kem.failCreatingAccess = [.biometry]
            let restored = try vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar")
            #expect(!restored && !vault.isBiometryEnabled)
            #expect(store.raw("calc.modo") != nil, "a calculadora nao cai sem o dono pedir")
            // A calculadora com o PIN: a tela que explica, nunca aberta direto.
            do {
                _ = try vault.unlockFromCalculator(pin: secure(pin), reason: "Confirme que é você")
                Issue.record("a calculadora abriu so com o PIN sem a tela")
            } catch let refusal as RootKeyVault.CalculatorRefusal {
                #expect(refusal.failure == .biometryNotEnabled && refusal.pinConfirmed)
            }
        }
        do {
            let (vault, store, wrapper, _) = try vaultWith(SoftwareKEM())
            try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .continue, check: { _ in })
            try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
            wrapper.refuseSlots = [.biometry]
            let restored = try vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar")
            #expect(!restored && store.raw("calc.modo") == nil)
        }
    }

    @Test("Ligar o Face ID com a ML-KEM do rosto que nao nasce: biometryKeyFailed, nunca cancelado")
    func chaveDoRostoNaoECancelar() throws {
        let kem = SoftwareKEM()
        let (vault, _, _, rk) = try vaultWith(kem, biometry: false)
        kem.failCreatingAccess = [.biometry]
        let key = SecureBytes.from(rk)
        defer { key.wipe() }
        #expect(throws: RootKeyVault.Failure.biometryKeyFailed) { try vault.enableBiometry(rk: key, reason: "ligar") }
        #expect(!vault.isBiometryEnabled)
    }

    // MARK: 8 e 9

    @Test("Ligar o Super Security com a troca do PIN pendente recusa, sem ficar meio ligado")
    func reforcadoComPendente() throws {
        let (vault, store, wrapper, _) = try vaultWith(nil)
        wrapper.postQuantum = SoftwareKEM()
        store.failAdding = ["rk.pin"]
        try vault.unlock(pin: secure(pin)).wipe()
        #expect(store.raw("rk.pin") == nil && store.raw("rk.pin.novo") != nil)
        #expect(throws: RootKeyVault.Failure.hardenedBlocked(.changePending)) {
            try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .continue, check: { _ in })
        }
        #expect(store.raw("rk.and") == nil)
    }

    @Test("A chave do aparelho de antes sai tambem quando a migracao do PIN falha")
    func chaveAntigaSaiNaFalha() throws {
        let (vault, _, wrapper, _) = try vaultWith(nil, biometry: false)
        try wrapper.createKey(.device)
        let kem = SoftwareKEM()
        kem.failDecapsulating = true
        wrapper.postQuantum = kem
        try vault.unlock(pin: secure(pin)).wipe()
        #expect(!vault.slotIsHybrid(suffix: ""))
        #expect(!wrapper.hasKey(.device))
    }
}
