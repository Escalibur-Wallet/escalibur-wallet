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
private let otherPIN = "715204"
private let wrongPIN = "111111"
private let ownerFace = Data([1, 2, 3])

private func bytes(_ secret: SecureBytes) -> [UInt8] { secret.withUnsafeBytes { Array($0) } }

/// O boot e o tempo desde ele, trocaveis pelo teste.
private final class BootClock: @unchecked Sendable {
    private let lock = NSLock()
    /// Como no iPhone: a identidade tirada do instante do boot (`PINPolicy.boottimeMark`), que so vale junto com o tempo
    /// desde o boot menor que o gravado.
    static func bootIdentity(_ number: Int) -> [UInt8] {
        let micros = UInt64(1_800_000_000_000_000) + UInt64(number) * 3_600_000_000
        return PINPolicy.boottimeMark + (0..<8).map { UInt8(truncatingIfNeeded: micros >> (56 - 8 * $0)) }
    }
    private var boot: [UInt8] = BootClock.bootIdentity(0)
    private var uptime: TimeInterval = 5000
    var now: (boot: [UInt8], uptime: TimeInterval) { lock.lock(); defer { lock.unlock() }; return (boot, uptime) }
    func set(boot: [UInt8], uptime: TimeInterval) { lock.lock(); self.boot = boot; self.uptime = uptime; lock.unlock() }
    func pass(_ seconds: TimeInterval) { lock.lock(); uptime += seconds; lock.unlock() }
}

/// Um iPhone com o iOS 26: o chip grava o formato novo, e o cofre exige o canario entre boots.
private final class Phone {
    let store = MemoryStore()
    let wrapper = SoftwareWrapper()
    let kem = SoftwareKEM()
    let clock = BootClock()
    var system = "Versao 26.1"
    var build = "23"
    private var boots = 0
    private(set) var vault: RootKeyVault

    init(needsProof: Bool = true) {
        wrapper.postQuantum = kem
        wrapper.needsBootProof = needsProof
        vault = RootKeyVault(store: store, wrapper: wrapper, pinParameters: fastKDF)
        restart()
    }

    /// O processo nasce de novo, so com o que esta gravado.
    func restart() {
        let fresh = RootKeyVault(store: store, wrapper: wrapper, pinParameters: fastKDF)
        fresh.biometryAvailability = { .available }
        fresh.hardenedBiometryStatus = { .ready }
        fresh.hardenedDomainState = { ownerFace }
        let clock = clock
        fresh.bootClock = { clock.now }
        fresh.systemVersion = system
        fresh.appBuild = build
        restartHook?(fresh)
        vault = fresh
    }

    /// O que cada cofre que nasce de novo recebe a mais (o hash do cadastro de rostos do Super Security, por exemplo).
    var restartHook: ((RootKeyVault) -> Void)?

    /// O iPhone reinicia: outro boot, o tempo desde ele recomeca, e o processo nasce de novo. O app e aberto um pouco mais
    /// cedo a cada reinicio: o cofre so da o reinicio por certo com o tempo desde o boot menor que o gravado no canario.
    /// Quantos reinicios for (os testes de queda reiniciam centenas de vezes): a identidade nunca repete, e o tempo so cai.
    /// `openAt`: o tempo desde o boot em que o app e aberto depois deste reinicio (para abrir MAIS TARDE que o ultimo carimbo,
    /// o caso em que o reinicio nao prova no iPhone).
    func reboot(openAt uptime: TimeInterval? = nil) {
        boots += 1
        clock.set(boot: BootClock.bootIdentity(boots), uptime: uptime ?? 600 * pow(0.98, Double(boots)))
        restart()
    }

    func unlock() throws -> [UInt8] {
        let rk = try vault.unlock(pin: secure(pin), opensApp: true)
        defer { rk.wipe() }
        return bytes(rk)
    }

    func face() throws -> [UInt8] {
        let rk = try vault.unlockWithBiometry(reason: "abrir")
        defer { rk.wipe() }
        return bytes(rk)
    }

    var pinIsHybrid: Bool { HybridWrap.isHybrid(store.raw("rk.pin") ?? Data()) && vault.slotIsHybrid(suffix: "") }
    var faceIsHybrid: Bool { HybridWrap.isHybrid(store.raw("rk.bio") ?? Data()) }
    func failures(_ kind: String) -> UInt8 { store.raw("pq.falhas." + kind)?.first ?? 0 }

    /// O aparelho em que a criacao de chaves ML-KEM ja esta provada nesta versao do sistema (uma que nasceu nela reabriu num
    /// boot posterior), para os dois tipos.
    func proveCreation() {
        for account in ["pq.criacao", "pq.criacao.bio"] {
            try? store.delete(account)
            try? store.add(Data(system.utf8), account: account, protection: .standard, context: nil)
        }
    }
}

@Suite("Cofre pos-quantico: o canario entre boots antes de qualquer gravacao no formato novo")
struct PostQuantumCanaryTests {
    // MARK: (a) Sem a marca, nada grava hibrido

    @Test("Sem o pq.provado nada grava hibrido: o cofre novo, o Face ID, a troca de PIN e o Super Security nascem no formato de antes")
    func semMarcaNadaHibrido() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(!phone.pinIsHybrid && !phone.faceIsHybrid)
        #expect(phone.store.raw("pin.kdf")?.last == RootKeyVault.SlotFormat.version)
        // Os dois canarios nasceram, e a marca nao.
        #expect(phone.store.raw("pq.canario") != nil && phone.store.raw("pq.canario.bio") != nil)
        #expect(phone.store.raw("pq.provado") == nil && phone.store.raw("pq.provado.bio") == nil)
        #expect(!phone.vault.postQuantumProven(.usage) && !phone.vault.postQuantumProven(.biometry))
        // No mesmo boot, quantas vezes for: nada migra, e o processo que nasce de novo tambem nao prova nada.
        for _ in 0..<3 {
            phone.clock.pass(600)
            #expect(try phone.unlock() == bytes(rk))
            #expect(try phone.face() == bytes(rk))
            phone.restart()
        }
        #expect(!phone.pinIsHybrid && !phone.faceIsHybrid)
        #expect(phone.store.raw("rk.bio.novo") == nil)
        #expect(phone.store.raw("pq.provado") == nil && phone.store.raw("pq.exigido") == nil)
        // A troca de PIN funciona e fica no formato de antes.
        try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        #expect(!phone.pinIsHybrid)
        try phone.vault.changePIN(rk: rk, newPIN: secure(pin))
        // O Super Security tambem.
        try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        #expect(try phone.vault.readHardened().header.hybrid == false)
        #expect(phone.store.raw("pq.exigido") == nil)
        #expect(!phone.vault.postQuantumStalled)
    }

    @Test("A hora acertada a mao muda a identidade do boot sem reiniciar: nao prova. Boot desconhecido tambem nao")
    func horaTrocadaNaoProva() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        // A identidade mudou e o tempo desde o boot so andou para a frente: o mesmo boot.
        phone.clock.set(boot: Array(repeating: 0xEE, count: 16), uptime: 9000)
        phone.restart()
        #expect(try phone.unlock() == bytes(rk))
        #expect(!phone.pinIsHybrid && phone.store.raw("pq.provado") == nil)
        // Sem identidade de boot: nada se prova, mesmo com o tempo menor.
        phone.clock.set(boot: PINPolicy.unknownBoot, uptime: 10)
        phone.restart()
        #expect(try phone.unlock() == bytes(rk))
        #expect(!phone.pinIsHybrid && phone.store.raw("pq.provado") == nil)
        // O reinicio de verdade depois disso prova.
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound && phone.vault.postQuantumProven(.usage))
    }

    // MARK: (b) Canario gravado no boot A e aberto no boot B

    @Test("O canario do boot A abre no boot B: a marca e gravada e a migracao do slot do PIN comeca no mesmo destravar, com a guarda do slot de antes; o do rosto, no rosto seguinte, sem pedido a mais")
    func canarioProvaEMigra() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(try phone.unlock() == bytes(rk))
        #expect(!phone.pinIsHybrid)

        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.vault.postQuantumProven(.usage))
        // O hibrido nasce no pendente, e o slot de antes fica: nada desse tipo e hibrido em vigor ainda.
        #expect(phone.slots == firstRound)
        #expect(phone.store.raw("pin.kdf")?.last == RootKeyVault.SlotFormat.version)
        #expect(phone.store.raw("pin.kdf.novo")?.last == RootKeyVault.SlotFormat.hybridVersion)
        #expect(phone.store.raw("pq.canario") == nil)
        #expect(phone.store.raw("pq.exigido") == nil)
        // O PIN errado conta igual, e o certo abre a mesma RK.
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.unlock(pin: secure(wrongPIN)) }
        #expect(try phone.unlock() == bytes(rk))

        // O rosto: o canario dele atravessou o reinicio (anotado pelo PIN), e este rosto o abre na mesma sessao.
        #expect(!phone.faceIsHybrid && !phone.vault.postQuantumProven(.biometry))
        #expect(phone.store.raw("rk.bio.novo") == nil)
        // Muito depois do reinicio (o tempo desde o boot ja passou do gravado): a anotacao do PIN vale.
        phone.clock.pass(100_000)
        let before = phone.wrapper.faces
        #expect(try phone.face() == bytes(rk))
        #expect(phone.wrapper.faces == before + 1)
        #expect(phone.vault.postQuantumProven(.biometry))
        #expect(phone.store.raw("pq.canario.bio") == nil)
        // O rk.bio migra pelo caminho de sempre: o rk.bio.novo sai no PIN e o rosto seguinte o confere, um pedido so.
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.store.raw("rk.bio.novo") != nil)
        #expect(try phone.face() == bytes(rk))
        #expect(phone.wrapper.faces == before + 2)
        #expect(phone.faceIsHybrid)
        #expect(try phone.face() == bytes(rk))
        #expect(!phone.vault.postQuantumStalled)
        // Os dois reinicios seguintes terminam a migracao do slot do PIN (as duas voltas da guarda), e o rosto segue abrindo.
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == secondRound && phone.pinIsHybrid)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == migrated && phone.pinIsHybrid)
        #expect(try phone.face() == bytes(rk))
        #expect(!phone.vault.postQuantumStalled)
    }

    // MARK: (c) O chip que nao reabre a chave guardada

    @Test("O chip recusa a chave guardada no boot B: nada migra, o PIN e o rosto continuam abrindo no formato de antes, e conta no teto")
    func chipQueNaoReabre() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        for round in 1...3 {
            phone.kem.rebootRefusingStoredKeys()
            phone.reboot()
            #expect(try phone.unlock() == bytes(rk), "rodada \(round)")
            #expect(try phone.face() == bytes(rk), "rodada \(round)")
            #expect(!phone.pinIsHybrid && !phone.faceIsHybrid, "rodada \(round)")
            #expect(phone.failures("canario") == UInt8(round), "rodada \(round)")
            #expect(phone.failures("canario.bio") == UInt8(round), "rodada \(round)")
            #expect(phone.vault.postQuantumStalled, "rodada \(round)")
            #expect(phone.store.raw("pq.provado") == nil && phone.store.raw("pq.provado.bio") == nil)
        }
        // No teto: nenhum canario novo, nada mais e tentado, e o cofre segue abrindo. O chip bom nao muda nada nesta versao.
        #expect(phone.vault.postQuantumCapped(.canary) && phone.vault.postQuantumCapped(.canaryBiometry))
        #expect(phone.store.raw("pq.canario") == nil && phone.store.raw("pq.canario.bio") == nil)
        let created = phone.kem.created.count
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.kem.created.count == created)
        #expect(!phone.pinIsHybrid && !phone.faceIsHybrid)
        #expect(phone.store.raw("pq.exigido") == nil)
        // A troca de PIN e o Face ID religado continuam funcionando, no formato de antes.
        try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        try phone.vault.changePIN(rk: rk, newPIN: secure(pin))
        #expect(!phone.pinIsHybrid)
        // Uma versao nova do sistema tenta de novo, e com o chip bom a migracao acontece.
        phone.system = "Versao 26.2"
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(!phone.pinIsHybrid && phone.store.raw("pq.canario") != nil)
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound)
    }

    @Test("Uma falha so do canario: a linha aparece, o canario seguinte prova, e a linha sai")
    func umaFalhaDepoisProva() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        phone.kem.rebootRefusingStoredKeys()
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.vault.postQuantumStalled && !phone.pinIsHybrid)
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound && !phone.vault.postQuantumStalled)
        #expect(phone.failures("canario") == 0)
    }

    // MARK: (d) Quem ja e hibrido

    @Test("Quem ja esta no hibrido (o build de teste de antes do canario): com a criacao provada nesta versao, troca o PIN, religa o Face ID e liga o Super Security sempre hibrido; numa versao sem a prova, a troca de PIN sai no formato de antes e a guarda recomeca")
    func jaHibridoComACriacaoProvada() throws {
        // O build de antes: o formato novo assim que o chip o grava.
        let phone = Phone(needsProof: false)
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(phone.pinIsHybrid && phone.faceIsHybrid)
        // O build com o canario, instalado por cima, com a criacao ja provada nesta versao do sistema.
        phone.wrapper.needsBootProof = true
        phone.proveCreation()
        phone.restart()
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        // Nada a provar: os dois tipos ja sao hibridos, e a marca anota isso.
        #expect(phone.store.raw("pq.canario") == nil && phone.store.raw("pq.canario.bio") == nil)
        #expect(phone.store.raw("pq.provado")?.dropFirst().first == 1 && phone.store.raw("pq.provado.bio")?.dropFirst().first == 1)
        try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        #expect(phone.pinIsHybrid)
        let reopened = try phone.vault.unlock(pin: secure(otherPIN))
        #expect(bytes(reopened) == bytes(rk))
        reopened.wipe()
        // Desligar e religar o Face ID: sem slot do rosto no meio, a marca ainda diz que ele ja foi hibrido.
        try phone.vault.disableBiometry(pin: secure(otherPIN), reason: "desligar")
        #expect(phone.store.raw("rk.bio") == nil)
        try phone.vault.enableBiometry(pin: secure(otherPIN), reason: "ligar")
        #expect(phone.faceIsHybrid)
        // O Super Security ligado e desligado: o miolo e o rk.pin que volta continuam hibridos.
        try phone.vault.enableHardened(pin: secure(otherPIN), reason: "ligar", confirmReason: "conferir", check: { _ in })
        #expect(try phone.vault.readHardened().header.hybrid)
        try phone.vault.disableHardened(pin: secure(otherPIN), reason: "desligar", biometryReason: "religar")
        #expect(phone.pinIsHybrid && phone.faceIsHybrid)
        // Outra versao do sistema, em que a criacao ainda nao provou: a troca de PIN grava o slot novo no formato de antes (nunca
        // um hibrido novo sem volta), o PIN de antes nao abre mais, e a migracao com a guarda recomeca no destravar seguinte.
        phone.system = "Versao 26.2"
        phone.reboot()
        try phone.vault.changePIN(rk: rk, newPIN: secure(pin))
        #expect(phone.slots == onlyBefore)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.unlock(pin: secure(otherPIN)) }
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        #expect(!phone.vault.postQuantumStalled)
    }

    @Test("So o rosto ja hibrido: o slot do PIN, ainda no formato de antes, espera o canario dele")
    func cadaTipoComASuaProva() throws {
        let classic = Phone(needsProof: false)
        classic.wrapper.postQuantum = nil
        let rk = try classic.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try classic.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        // So o rk.bio migrou no build de antes.
        classic.wrapper.postQuantum = classic.kem
        _ = try classic.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar")
        #expect(classic.faceIsHybrid && !classic.pinIsHybrid)
        classic.wrapper.needsBootProof = true
        classic.restart()
        #expect(try classic.unlock() == bytes(rk))
        #expect(!classic.pinIsHybrid && classic.faceIsHybrid)
        // A troca de PIN nao fica impossivel com o pq.exigido: o slot do PIN nunca foi hibrido, e continua no formato de antes.
        #expect(classic.store.raw("pq.exigido") != nil)
        try classic.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        try classic.vault.changePIN(rk: rk, newPIN: secure(pin))
        #expect(!classic.pinIsHybrid)
        classic.reboot()
        #expect(try classic.unlock() == bytes(rk))
        #expect(classic.slots == firstRound)
    }

    // MARK: (e) A queda depois de migrar

    @Test("O processo cai em qualquer gravacao do destravar que prova e comeca a migracao: o PIN sempre abre a mesma RK, o rosto migra e a migracao do PIN chega a guarda")
    func quedaEmCadaPontoDaMigracao() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        phone.reboot()
        var crashes: [(MemoryStore.Snapshot, SoftwareWrapper.Snapshot)] = [(phone.store.snapshot(), phone.wrapper.snapshot())]
        let capture = { crashes.append((phone.store.snapshot(), phone.wrapper.snapshot())) }
        phone.store.onMutation = capture
        phone.wrapper.onMutation = capture
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        phone.store.onMutation = nil
        phone.wrapper.onMutation = nil
        #expect(phone.slots == firstRound && phone.faceIsHybrid)
        #expect(crashes.count > 10)

        for (index, crash) in crashes.enumerated() {
            phone.store.restore(crash.0)
            phone.wrapper.restore(crash.1)
            phone.restart()
            do {
                #expect(try phone.unlock() == bytes(rk), "queda \(index)")
                #expect(try phone.face() == bytes(rk), "queda \(index)")
                #expect(try phone.unlock() == bytes(rk), "queda \(index)")
                #expect(try phone.face() == bytes(rk), "queda \(index)")
                #expect(try phone.unlock() == bytes(rk), "queda \(index)")
            } catch {
                Issue.record("queda \(index): nao abriu (\(error))")
                continue
            }
            // A migracao do PIN chegou a guarda. (As quedas seguintes a primeira ja rodam num boot posterior ao da guarda que
            // restauram, porque o laco reinicia o aparelho: nelas a primeira volta ja termina aqui.)
            #expect([firstRound, secondRound].contains(phone.slots), "queda \(index)")
            #expect(phone.faceIsHybrid, "queda \(index)")
            // O processo novo abre, e os dois reinicios seguintes terminam a migracao do slot do PIN.
            phone.restart()
            #expect(try phone.unlock() == bytes(rk), "queda \(index)")
            #expect(try phone.face() == bytes(rk), "queda \(index)")
            #expect(try phone.rebootAndUnlock() == bytes(rk), "queda \(index)")
            #expect(try phone.rebootAndUnlock() == bytes(rk), "queda \(index)")
            #expect(phone.slots == migrated, "queda \(index)")
            #expect(try phone.face() == bytes(rk), "queda \(index)")
        }
    }

    // MARK: A versao do sistema

    @Test("Quem so reinicia ao atualizar o sistema: o canario plantado na versao A abre em outro boot na versao B, prova a B, e a migracao comeca com a guarda")
    func canarioAtravessaAtualizacaoEProva() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(try phone.unlock() == bytes(rk))
        // A atualizacao do sistema reinicia: o sistema novo abre, depois do reinicio, a chave guardada pelo de antes.
        phone.system = "Versao 26.2"
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.vault.postQuantumProven(.usage))
        // A marca leva a versao que abriu o canario (a nova). O "ja hibrido" so vem quando o slot de antes sair.
        #expect(phone.store.raw("pq.provado") == Data([1, 0]) + Data("Versao 26.2".utf8))
        #expect(phone.slots == firstRound && phone.store.raw("pq.canario") == nil)
        #expect(!phone.vault.postQuantumStalled && phone.failures("canario") == 0)
        // O do rosto tambem: anotado pelo PIN depois do reinicio, aberto pelo rosto seguinte, sem pedido a mais.
        let before = phone.wrapper.faces
        #expect(try phone.face() == bytes(rk))
        #expect(phone.wrapper.faces == before + 1)
        #expect(phone.vault.postQuantumProven(.biometry))
        #expect(phone.store.raw("pq.provado.bio") == Data([1, 0]) + Data("Versao 26.2".utf8))
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.faceIsHybrid)
        // Outro reinicio, outra atualizacao: tudo continua abrindo.
        phone.system = "Versao 26.3"
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        // O hibrido criado na 26.2 reabriu na 26.3: o slot de antes saiu, e a segunda volta comecou.
        #expect(phone.slots == secondRound && phone.faceIsHybrid && !phone.vault.postQuantumStalled)
        #expect(phone.store.raw("pq.provado")?.dropFirst().first == 1)
    }

    @Test("A versao do sistema que muda sem reinicio comprovado nao prova nada: o canario fica, e so o reinicio de verdade prova")
    func atualizacaoSemReinicioComprovadoNaoProva() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        let planted = try #require(phone.store.raw("pq.canario"))
        // Outra versao, o mesmo boot, o tempo desde o boot so para a frente.
        phone.system = "Versao 26.2"
        phone.clock.pass(1000)
        phone.restart()
        #expect(try phone.unlock() == bytes(rk))
        #expect(!phone.pinIsHybrid && phone.store.raw("pq.provado") == nil)
        #expect(phone.failures("canario") == 0 && !phone.vault.postQuantumStalled)
        // O mesmo embrulho, so com o instante de agora.
        let keptRaw = try #require(phone.store.raw("pq.canario"))
        let kept = try #require(RootKeyVault.PostQuantumCanary(keptRaw))
        #expect(kept.blob == RootKeyVault.PostQuantumCanary(planted)?.blob && kept.system == Data("Versao 26.1".utf8))
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound && phone.vault.postQuantumProven(.usage))
    }

    @Test("O canario que o chip, respondendo, nao reabre uma vez depois de atualizar o sistema: conta uma vez, o canario fica, e o reinicio seguinte prova")
    func falhaPassageiraDepoisDeAtualizar() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        phone.system = "Versao 26.2"
        // O chip responde (cria e abre chaves novas) e nao reabre o que guardou: nao da para saber se e de vez.
        phone.kem.rebootRefusingStoredKeys()
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        // Uma falha de cada, no teto comum, e a linha aparece. Nunca a 255 na primeira.
        #expect(phone.failures("canario") == 1 && phone.failures("canario.bio") == 1)
        #expect(phone.store.raw("pq.canario") != nil && phone.store.raw("pq.canario.bio") != nil)
        #expect(phone.vault.postQuantumStalled && !phone.pinIsHybrid)
        // No mesmo boot, PIN e rosto seguidos (a calculadora, um envio logo depois): nenhuma segunda falha.
        for _ in 0..<3 {
            phone.clock.pass(30)
            #expect(try phone.unlock() == bytes(rk))
            #expect(try phone.face() == bytes(rk))
        }
        #expect(phone.failures("canario") == 1 && phone.failures("canario.bio") == 1)
        #expect(phone.store.raw("pq.canario") != nil && phone.store.raw("pq.canario.bio") != nil)
        // O chip volta a reabrir: o reinicio seguinte prova, a migracao comeca e a linha sai.
        phone.kem.acceptStoredKeysAgain()
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.vault.postQuantumProven(.usage) && phone.slots == firstRound)
        #expect(phone.failures("canario") == 0)
        #expect(try phone.face() == bytes(rk))
        #expect(phone.vault.postQuantumProven(.biometry) && phone.failures("canario.bio") == 0)
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.faceIsHybrid && !phone.vault.postQuantumStalled)
    }

    @Test("O canario que nao atravessa a atualizacao do sistema, em dois boots: nada migra, nem na versao seguinte; so um build novo do app tenta de novo")
    func canarioNaoAtravessaAtualizacao() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        phone.kem.rebootRefusingStoredKeys()
        phone.system = "Versao 26.2"
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        // A primeira falha fora da versao: o teto comum, e o canario fica.
        #expect(phone.failures("canario") == 1 && phone.store.raw("pq.canario") != nil)
        #expect(phone.failures("canario.bio") == 1 && phone.store.raw("pq.canario.bio") != nil)
        #expect(phone.vault.postQuantumStalled)
        // A segunda, depois de outro reinicio: a que nao recomeca.
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.failures("canario") == UInt8.max && phone.failures("canario.bio") == UInt8.max)
        #expect(phone.vault.postQuantumStalled && phone.store.raw("pq.canario") == nil && phone.store.raw("pq.canario.bio") == nil)
        for version in ["Versao 26.3", "Versao 26.4"] {
            phone.system = version
            phone.reboot()
            #expect(try phone.unlock() == bytes(rk))
            #expect(try phone.face() == bytes(rk))
            #expect(!phone.pinIsHybrid && !phone.faceIsHybrid && phone.store.raw("pq.canario") == nil)
            #expect(phone.vault.postQuantumStalled)
        }
        phone.build = "24"
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.store.raw("pq.canario") != nil)
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound && !phone.vault.postQuantumStalled)
    }

    @Test("O rk.bio.novo hibrido preparado antes de atualizar o sistema nao e promovido sem prova na versao nova: sai sem contar falha, e o canario prova primeiro")
    func preparoHibridoEsperaAProvaDaVersaoNova() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.vault.postQuantumProven(.biometry))
        // O PIN prepara o rk.bio.novo hibrido, e o sistema e atualizado antes do rosto que o conferiria.
        #expect(try phone.unlock() == bytes(rk))
        #expect(HybridWrap.isHybrid(try #require(phone.store.raw("rk.bio.novo"))))
        phone.system = "Versao 26.2"
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(!phone.vault.postQuantumProven(.biometry))
        let before = phone.wrapper.faces
        #expect(try phone.face() == bytes(rk))
        #expect(phone.wrapper.faces == before + 1)
        #expect(!phone.faceIsHybrid && phone.store.raw("rk.bio.novo") == nil)
        #expect(phone.failures("bio") == 0 && !phone.vault.postQuantumStalled)
        // Sem a prova desta versao, nenhum preparo novo.
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.store.raw("rk.bio.novo") == nil && phone.store.raw("pq.canario.bio") != nil)
        // O canario desta versao prova no reinicio seguinte, e ai o rk.bio migra pelo caminho de sempre.
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.vault.postQuantumProven(.biometry))
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.faceIsHybrid)
    }

    @Test("A marca pq.provado com formato invalido nao proibe mais nada: conta como ausente, sai, e o canario prova de novo; a de quem ja e hibrido e refeita")
    func marcaComFormatoInvalido() throws {
        // O cofre ainda no formato de antes.
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        for account in ["pq.provado", "pq.provado.bio"] {
            try phone.store.add(Data([9, 9, 9]), account: account, protection: .standard, context: nil)
        }
        phone.restart()
        // Trocar o PIN, religar o Face ID e ligar o Super Security funcionam, no formato de antes.
        try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        try phone.vault.changePIN(rk: rk, newPIN: secure(pin))
        try phone.vault.disableBiometry(pin: secure(pin), reason: "desligar")
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(!phone.pinIsHybrid && !phone.faceIsHybrid)
        // O destravar apaga a marca estragada, e o canario prova de novo no reinicio seguinte.
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.store.raw("pq.provado") == nil && phone.store.raw("pq.provado.bio") == nil)
        #expect(phone.store.raw("pq.canario") != nil)
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.vault.postQuantumProven(.usage) && phone.slots == firstRound)

        // Quem ja e hibrido: a marca estragada nunca vira formato de antes, e volta com o "ja hibrido".
        let hybrid = Phone(needsProof: false)
        let other = try hybrid.vault.setUp(pin: secure(pin))
        defer { other.wipe() }
        #expect(hybrid.pinIsHybrid)
        hybrid.wrapper.needsBootProof = true
        hybrid.proveCreation()
        try hybrid.store.add(Data([9, 9, 9]), account: "pq.provado", protection: .standard, context: nil)
        hybrid.restart()
        try hybrid.vault.changePIN(rk: other, newPIN: secure(otherPIN))
        try hybrid.vault.changePIN(rk: other, newPIN: secure(pin))
        #expect(hybrid.pinIsHybrid)
        #expect(try hybrid.unlock() == bytes(other))
        #expect(hybrid.store.raw("pq.provado")?.dropFirst().first == 1)
        // O chaveiro que nao le a marca continua recusando: nada se decide no escuro.
        hybrid.store.unknown = ["pq.provado"]
        #expect(throws: RootKeyVault.Failure.self) { try hybrid.vault.changePIN(rk: other, newPIN: secure(otherPIN)) }
        hybrid.store.unknown = []
        #expect(try hybrid.unlock() == bytes(other))
    }

    // MARK: O Face ID religado, a linha de Seguranca e o formato do registro

    @Test("O Face ID religado troca a chave do rosto: o canario antigo sai com ela e nao conta como falha")
    func faceReligadoTrocaOCanario() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        let first = phone.store.raw("pq.canario.bio")
        try phone.vault.disableBiometry(pin: secure(pin), reason: "desligar")
        #expect(phone.store.raw("pq.canario.bio") == nil)
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(phone.store.raw("pq.canario.bio") != nil && phone.store.raw("pq.canario.bio") != first)
        #expect(try phone.face() == bytes(rk))
        #expect(phone.failures("canario.bio") == 0 && !phone.vault.postQuantumProven(.biometry))
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.vault.postQuantumProven(.biometry))
    }

    @Test("A migracao no teto aparece na linha de Seguranca, e some quando o registro migra")
    func linhaDoTeto() throws {
        let phone = Phone(needsProof: false)
        phone.wrapper.postQuantum = nil
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        phone.wrapper.postQuantum = phone.kem
        #expect(!phone.vault.postQuantumStalled)
        // A chave do slot novo que o chip nao cria: tres falhas, e a migracao para de tentar.
        phone.wrapper.failCreating = .pinPending
        for _ in 0..<3 { #expect(try phone.unlock() == bytes(rk)) }
        #expect(phone.vault.postQuantumCapped(.pin) && phone.vault.postQuantumStalled)
        phone.wrapper.failCreating = nil
        #expect(try phone.unlock() == bytes(rk))
        #expect(!phone.pinIsHybrid && phone.vault.postQuantumStalled)
        // Outra versao do sistema: tenta de novo, migra, e a linha sai.
        phone.system = "Versao 26.2"
        phone.restart()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.pinIsHybrid && !phone.vault.postQuantumStalled)
    }

    @Test("O registro do canario e o da marca: ida e volta, e o estragado nao se le")
    func formatoDosRegistros() throws {
        let canary = RootKeyVault.PostQuantumCanary(crossed: true, boot: Array(repeating: 7, count: 16), uptime: 1234.5,
                                                    digest: Array(repeating: 9, count: 32), system: Data("Versao 26.1".utf8), blob: Data([1, 2, 3]))
        #expect(RootKeyVault.PostQuantumCanary(canary.encoded) == canary)
        // A marca da primeira falha fora da versao vai e volta com a outra; uma marca que nao existe nao se le.
        var faltered = canary
        faltered.faltered = true
        #expect(RootKeyVault.PostQuantumCanary(faltered.encoded) == faltered && faltered.encoded != canary.encoded)
        #expect(RootKeyVault.PostQuantumCanary(Data([1, 4]) + canary.encoded.dropFirst(2)) == nil)
        #expect(RootKeyVault.PostQuantumCanary(canary.encoded.dropLast(3)) == nil)
        #expect(RootKeyVault.PostQuantumCanary(Data([2]) + canary.encoded.dropFirst()) == nil)
        #expect(RootKeyVault.PostQuantumCanary(Data()) == nil)
        let proof = RootKeyVault.PostQuantumProof(committed: true, system: Data("Versao 26.1".utf8))
        #expect(RootKeyVault.PostQuantumProof(proof.encoded) == proof)
        #expect(RootKeyVault.PostQuantumProof(Data([9, 1])) == nil)
        // O mesmo boot, outro boot com o tempo menor, outro boot com o tempo maior (a hora trocada), e o desconhecido.
        // Com a identidade de sessao do sistema (o Mac): outra identidade basta. Com a tirada do instante do boot (o iPhone),
        // so junto com o tempo desde o boot menor que o gravado.
        let other = Array(repeating: UInt8(8), count: 16)
        #expect(!canary.isFromEarlierBoot(than: (canary.boot, 10)))
        #expect(canary.isFromEarlierBoot(than: (other, 10)) && canary.isFromEarlierBoot(than: (other, 5000)))
        #expect(!canary.isFromEarlierBoot(than: (PINPolicy.unknownBoot, 10)))
        var derived = canary
        derived.boot = BootClock.bootIdentity(1)
        #expect(derived.isFromEarlierBoot(than: (BootClock.bootIdentity(2), 10)))
        #expect(!derived.isFromEarlierBoot(than: (BootClock.bootIdentity(2), 5000)))
        #expect(!derived.isFromEarlierBoot(than: (other, 5000)) && !canary.isFromEarlierBoot(than: (BootClock.bootIdentity(2), 5000)))
        #expect(!derived.isFromEarlierBoot(than: (BootClock.bootIdentity(1), 10)))
    }

    @Test("A marca que o chaveiro nao sabe dizer nunca vira formato de antes por cima de um hibrido: recusa")
    func marcaIlegivelRecusa() throws {
        let phone = Phone(needsProof: false)
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        phone.wrapper.needsBootProof = true
        phone.restart()
        #expect(try phone.unlock() == bytes(rk))
        phone.store.unknown = ["pq.provado"]
        #expect(throws: RootKeyVault.Failure.self) { try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN)) }
        phone.store.unknown = []
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.pinIsHybrid)
    }
}

// MARK: - A guarda do slot de antes (segunda revisao de 08/12/2026; docs/cofre-pos-quantico.md §5.8)

private extension Phone {
    /// O principal, o pendente e a guarda: "antes", "hibrido" ou "-" para cada slot, e qual deles a guarda diz que e o novo.
    var slots: String {
        func one(_ suffix: String) -> String {
            guard let blob = store.raw("rk.pin" + suffix) else { return "-" }
            return HybridWrap.isHybrid(blob) ? "hibrido" : "antes"
        }
        let hold: String
        if let read = vault.pinHold {
            hold = read.candidate == .main ? "principal" : "pendente"
        } else {
            hold = store.raw("pq.pin.guarda").map { _ in "?" } ?? "-"
        }
        return "\(one("")) \(one(".novo")) \(hold)"
    }

    /// Reinicia e destrava pelo PIN.
    func rebootAndUnlock() throws -> [UInt8] {
        reboot()
        return try unlock()
    }

    /// Os itens dos dois slots e a guarda, byte a byte.
    var slotItems: [Data?] {
        ["rk.pin", "pin.kdf", "pin.digitos", "rk.pin.novo", "pin.kdf.novo", "pin.digitos.novo", "pq.pin.guarda"].map(store.raw)
    }
}

private let onlyBefore = "antes - -"
private let firstRound = "antes hibrido pendente"
private let secondRound = "hibrido hibrido principal"
private let migrated = "hibrido - -"

@Suite("Cofre pos-quantico: a guarda do slot de antes na migracao do slot do PIN")
struct PINHoldTests {
    @Test("As duas voltas: o slot de antes so sai depois de o hibrido abrir num boot posterior, e o pendente so depois de o principal novo abrir em outro")
    func duasVoltas() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(phone.slots == onlyBefore)
        // O canario prova, e a migracao comeca: o hibrido no pendente, o de antes intacto no principal.
        let old = phone.store.raw("rk.pin")
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.vault.postQuantumProven(.usage))
        #expect(phone.slots == firstRound)
        #expect(phone.store.raw("rk.pin") == old)
        #expect(phone.store.raw("pin.kdf.novo")?.last == RootKeyVault.SlotFormat.hybridVersion)
        // Nada desse tipo e hibrido em vigor ainda: sem o pq.exigido, e a marca nao diz "ja hibrido".
        #expect(phone.store.raw("pq.exigido") == nil && phone.store.raw("pq.provado")?.dropFirst().first == 0)
        // No mesmo boot, quantas vezes for (e com o processo nascendo de novo): nada sai, e a guarda so ganha o instante.
        for _ in 0..<3 {
            phone.clock.pass(500)
            phone.restart()
            #expect(try phone.unlock() == bytes(rk))
            #expect(phone.slots == firstRound && phone.store.raw("rk.pin") == old)
        }
        #expect(phone.vault.pinHold?.uptime == phone.clock.now.uptime)
        // A hora acertada a mao (outra identidade, o tempo so para a frente) nao e reinicio.
        phone.clock.set(boot: Array(repeating: 0xEE, count: 16), uptime: phone.clock.now.uptime + 50)
        phone.restart()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        // Sem identidade de boot tambem nao.
        phone.clock.set(boot: PINPolicy.unknownBoot, uptime: 1)
        phone.restart()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound)

        // O reinicio de verdade: o hibrido abriu em outro boot, o de antes sai, e a segunda volta comeca no mesmo destravar.
        let proven = phone.store.raw("rk.pin.novo")
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == secondRound)
        #expect(phone.store.raw("rk.pin.novo") == proven)
        #expect(phone.store.raw("pq.exigido") != nil && phone.store.raw("pq.provado")?.dropFirst().first == 1)
        #expect(phone.failures("pin") == 0)
        phone.clock.pass(100)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == secondRound && phone.store.raw("rk.pin.novo") == proven)

        // Outro reinicio: o principal novo abriu em outro boot, e o pendente sai, com a chave dele.
        let main = phone.store.raw("rk.pin")
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == migrated)
        #expect(phone.store.raw("rk.pin") == main && phone.pinIsHybrid)
        #expect(phone.store.raw("pin.kdf.novo") == nil && phone.store.raw("pin.digitos.novo") == nil)
        #expect(!phone.wrapper.hasKey(.pinPending) && phone.wrapper.hasKey(.pin))
        // Dali em diante, nada mais muda.
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == migrated && phone.store.raw("rk.pin") == main)
        #expect(!phone.vault.postQuantumStalled)
    }

    @Test("A versao do sistema que cria mal: o hibrido criado depois da prova cruzada nao reabre no boot seguinte, o PIN certo abre pelo de antes, a migracao e desfeita e nao tenta de novo")
    func hibridoQueNaoReabreVoltaPeloDeAntes() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        let old = phone.store.raw("rk.pin")
        // O canario da 26.1 abre na 26.2 depois de reiniciar: prova que a 26.2 REABRE, nao que ela CRIA direito.
        phone.system = "Versao 26.2"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.vault.postQuantumProven(.usage) && phone.slots == firstRound)
        // O que a 26.2 criou nao reabre depois de reiniciar. Sem a guarda, o rk.pin de antes ja teria sido apagado.
        phone.kem.rebootRefusingStoredKeys()
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        // A primeira falha nunca e a definitiva: a guarda so anota, e nada sai nem conta.
        #expect(phone.slots == firstRound && phone.vault.pinHold?.faltered == true)
        #expect(phone.failures("pin") == 0 && phone.failures("canario") == 0 && phone.vault.failureCount() == 0)
        #expect(phone.store.raw("pq.provado") != nil && !phone.vault.postQuantumStalled)
        // A segunda, em outro destravar: a migracao e desfeita.
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == onlyBefore)
        #expect(phone.store.raw("rk.pin") == old && phone.store.raw("pin.kdf")?.last == RootKeyVault.SlotFormat.version)
        #expect(phone.store.raw("pin.kdf.novo") == nil && !phone.wrapper.hasKey(.pinPending))
        // A tentativa nao ficou contada, e a falha e a definitiva: a 255 da migracao e a do canario, e a marca sai.
        #expect(phone.vault.failureCount() == 0)
        #expect(phone.failures("pin") == UInt8.max && phone.failures("canario") == UInt8.max)
        #expect(phone.store.raw("pq.provado") == nil && phone.store.raw("pq.exigido") == nil)
        #expect(phone.vault.postQuantumStalled)
        // Nesta versao do sistema e neste build, nada tenta de novo; em outra versao com o mesmo build, tambem nao.
        let created = phone.kem.created.count
        for version in ["Versao 26.2", "Versao 26.2", "Versao 26.3"] {
            phone.system = version
            #expect(try phone.rebootAndUnlock() == bytes(rk))
            #expect(phone.slots == onlyBefore && phone.store.raw("pq.canario") == nil)
        }
        #expect(phone.kem.created.count == created)
        // A troca de PIN continua funcionando, no formato de antes.
        try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        try phone.vault.changePIN(rk: rk, newPIN: secure(pin))
        #expect(phone.slots == onlyBefore)
        // Um build novo do app tenta de novo, do comeco: o canario, e depois a migracao com a guarda.
        phone.build = "24"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == onlyBefore && phone.store.raw("pq.canario") != nil)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
    }

    @Test("Na segunda volta, o principal novo que nao reabre sai, e o cofre fica no pendente que ja provou, sem promover de novo")
    func principalNovoQueNaoReabre() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        // Entre as duas voltas o sistema e atualizado, e a versao nova cria mal: o pendente (da versao de antes) reabre, e o
        // principal novo, criado nela, nao.
        phone.system = "Versao 26.2"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == secondRound)
        let proven = phone.store.raw("rk.pin.novo")
        // So as chaves criadas na segunda volta deixam de reabrir (o pendente nasceu antes).
        phone.kem.refuseKeys(createdFrom: phone.kem.created.count - 1)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == secondRound && phone.vault.pinHold?.faltered == true && phone.failures("pin") == 0)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == "- hibrido -")
        #expect(phone.store.raw("rk.pin.novo") == proven && phone.store.raw("pin.kdf") == nil)
        #expect(phone.failures("pin") == UInt8.max && phone.failures("canario") == UInt8.max)
        // O hibrido em vigor continua valendo: a marca fica, e nada regride.
        #expect(phone.store.raw("pq.exigido") != nil && phone.store.raw("pq.provado")?.dropFirst().first == 1)
        // Nenhuma promocao nova neste build: o pendente segue como o unico slot, e abre.
        for _ in 0..<2 {
            #expect(try phone.rebootAndUnlock() == bytes(rk))
            #expect(phone.slots == "- hibrido -" && phone.store.raw("rk.pin.novo") == proven)
        }
        #expect(phone.vault.failureCount() == 0)
        // O estado aparece na linha de Seguranca. A criacao nesta versao esta desmentida, entao o que regrava o slot sai no
        // formato de antes, que e seguro: nada fica recusado, e quem precisa trocar um PIN visto troca na hora.
        #expect(phone.vault.postQuantumStalled && !phone.vault.postQuantumHeldBack)
        #expect(!phone.vault.postQuantumCreationProven(.usage))
        let created = phone.kem.created.count
        try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        #expect(phone.slots == onlyBefore && phone.kem.created.count == created)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.unlock(pin: secure(pin)) }
        for _ in 0..<2 {
            phone.reboot()
            let opened = try phone.vault.unlock(pin: secure(otherPIN), opensApp: true)
            #expect(bytes(opened) == bytes(rk))
            opened.wipe()
            #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.unlock(pin: secure(pin)) }
        }
        // Nada hibrido novo neste build; um build novo do app tenta de novo, com a guarda.
        #expect(phone.slots == onlyBefore && phone.kem.created.count == created)
        try phone.vault.changePIN(rk: rk, newPIN: secure(pin))
        phone.build = "24"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
    }

    @Test("O PIN errado com os dois slots: conta uma vez por tentativa, nao muda slot nenhum, e nao desfaz nada mesmo com o hibrido sem reabrir")
    func pinErradoNaGuarda() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        var items = phone.slotItems
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.unlock(pin: secure(wrongPIN)) }
        #expect(phone.vault.failureCount() == 1)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.unlock(pin: secure(wrongPIN)) }
        #expect(phone.vault.failureCount() == 2)
        #expect(phone.slotItems == items)
        // O PIN certo zera, como sempre.
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.vault.failureCount() == 0)

        // Em outro boot, com o hibrido que nao reabre: o PIN errado nao aprende nada disso e nada e desfeito por ele.
        phone.kem.rebootRefusingStoredKeys()
        phone.reboot()
        items = phone.slotItems
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.unlock(pin: secure(wrongPIN)) }
        #expect(phone.vault.failureCount() == 1)
        #expect(phone.slotItems == items && phone.failures("pin") == 0 && phone.failures("canario") == 0)
        // Com o apagar depois de erros: o limite e o mesmo, contado uma vez por tentativa.
        let limit = try #require(PINPolicy.wipeOptions.min())
        try phone.vault.setWipeAfterErrors(limit)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: limit - 2)) { try phone.vault.unlock(pin: secure(wrongPIN)) }
        #expect(phone.vault.failureCount() == 2 && phone.slotItems == items)
        // So o PIN certo mexe na guarda: o primeiro anota a falha, o segundo desfaz a migracao pelo de antes.
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound && phone.vault.pinHold?.faltered == true)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: limit - 1)) { try phone.vault.unlock(pin: secure(wrongPIN)) }
        #expect(phone.slots == firstRound && phone.vault.pinHold?.faltered == true && phone.failures("pin") == 0)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == onlyBefore && phone.vault.failureCount() == 0)
    }

    @Test("A queda do processo entre cada par de passos das duas voltas: o PIN sempre abre a mesma RK, nunca fica sem slot, e a migracao termina")
    func quedaEmCadaPasso() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        phone.reboot()
        var crashes: [(MemoryStore.Snapshot, SoftwareWrapper.Snapshot, String)] = []
        var step = "primeira volta"
        let capture = { crashes.append((phone.store.snapshot(), phone.wrapper.snapshot(), step)) }
        phone.store.onMutation = capture
        phone.wrapper.onMutation = capture
        capture()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        step = "o de antes sai e a segunda volta comeca"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == secondRound)
        step = "o pendente sai"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == migrated)
        phone.store.onMutation = nil
        phone.wrapper.onMutation = nil
        #expect(crashes.count > 25)

        for (index, crash) in crashes.enumerated() {
            let name = "queda \(index) (\(crash.2))"
            phone.store.restore(crash.0)
            phone.wrapper.restore(crash.1)
            phone.restart()
            // Em toda queda ha pelo menos um slot gravado, e o PIN abre no mesmo boot e em cada boot seguinte.
            #expect(phone.store.raw("rk.pin") != nil || phone.store.raw("rk.pin.novo") != nil, "\(name)")
            do {
                #expect(try phone.unlock() == bytes(rk), "\(name)")
                for _ in 0..<4 { #expect(try phone.rebootAndUnlock() == bytes(rk), "\(name)") }
            } catch {
                Issue.record("\(name): nao abriu (\(error))")
                continue
            }
            #expect(phone.slots == migrated, "\(name)")
            #expect(phone.vault.failureCount() == 0 && phone.failures("pin") == 0, "\(name)")
            #expect(!phone.wrapper.hasKey(.pinPending), "\(name)")
        }
    }

    @Test("A queda do processo em cada passo de desfazer a migracao: o PIN sempre abre pelo de antes, e a migracao nao recomeca neste build")
    func quedaAoDesfazer() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        phone.kem.rebootRefusingStoredKeys()
        phone.reboot()
        var crashes: [(MemoryStore.Snapshot, SoftwareWrapper.Snapshot)] = [(phone.store.snapshot(), phone.wrapper.snapshot())]
        let capture = { crashes.append((phone.store.snapshot(), phone.wrapper.snapshot())) }
        phone.store.onMutation = capture
        phone.wrapper.onMutation = capture
        // A anotacao da primeira falha, e a segunda, que desfaz.
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.unlock() == bytes(rk))
        phone.store.onMutation = nil
        phone.wrapper.onMutation = nil
        #expect(phone.slots == onlyBefore && crashes.count > 6)

        for (index, crash) in crashes.enumerated() {
            phone.store.restore(crash.0)
            phone.wrapper.restore(crash.1)
            phone.restart()
            do {
                #expect(try phone.unlock() == bytes(rk), "queda \(index)")
                #expect(try phone.unlock() == bytes(rk), "queda \(index)")
                #expect(try phone.unlock() == bytes(rk), "queda \(index)")
                #expect(try phone.rebootAndUnlock() == bytes(rk), "queda \(index)")
            } catch {
                Issue.record("queda \(index): nao abriu (\(error))")
                continue
            }
            #expect(phone.slots == onlyBefore, "queda \(index)")
            #expect(phone.failures("pin") == UInt8.max, "queda \(index)")
        }
    }

    @Test("A camada pos-quantica do slot novo que nao abre com o chip sem responder: pode ser passageiro, nada sai nem conta, e o destravar seguinte confere de novo")
    func falhaPassageiraDoSlotNovo() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        let items = phone.slotItems
        // O chip nao abre nada agora (nem uma chave de teste): o de antes abre, e o novo fica como esta.
        phone.kem.failDecapsulating = true
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slotItems == items)
        #expect(phone.failures("pin") == 0 && phone.failures("canario") == 0 && phone.vault.failureCount() == 0)
        // O chip volta: o novo abre, e este boot ja e posterior ao da guarda (ela nao foi carimbada na falha).
        phone.kem.failDecapsulating = false
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == secondRound)
    }

    @Test("O slot novo que falha por outro motivo (a chave que sumiu): conta no teto, sai so com tres, sem a falha definitiva")
    func slotNovoSemChave() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        phone.wrapper.deleteKey(.pinPending)
        for round in 1...2 {
            #expect(try phone.unlock() == bytes(rk))
            #expect(phone.slots == firstRound && phone.failures("pin") == UInt8(round))
        }
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == onlyBefore && phone.failures("pin") == 3)
        #expect(phone.failures("canario") == 0 && phone.vault.postQuantumProven(.usage))
        // No teto, nao recomeca nesta versao do sistema; na seguinte, sim (o canario dela prova primeiro).
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == onlyBefore)
        phone.system = "Versao 26.2"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == onlyBefore && phone.store.raw("pq.canario") != nil)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
    }

    @Test("Trocar o PIN com a guarda em andamento, nas duas voltas: so o PIN novo abre, nenhum slot com o PIN de antes fica, e a guarda sai")
    func trocaDePINComAGuarda() throws {
        for round in [firstRound, secondRound] {
            let phone = Phone()
            let rk = try phone.vault.setUp(pin: secure(pin))
            defer { rk.wipe() }
            #expect(try phone.rebootAndUnlock() == bytes(rk))
            if round == secondRound { #expect(try phone.rebootAndUnlock() == bytes(rk)) }
            #expect(phone.slots == round)
            try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
            // Um slot so, sem guarda. Na primeira volta ele fica no formato de antes (o hibrido sem prova saiu, e o primeiro
            // hibrido so nasce pela migracao com a guarda); na segunda, hibrido (nada regride).
            #expect(phone.slots == (round == firstRound ? onlyBefore : migrated), "\(round)")
            #expect(phone.store.raw("pin.kdf.novo") == nil && !phone.wrapper.hasKey(.pinPending), "\(round)")
            #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.unlock(pin: secure(pin)) }
            let opened = try phone.vault.unlock(pin: secure(otherPIN))
            #expect(bytes(opened) == bytes(rk), "\(round)")
            opened.wipe()
            // Depois de reiniciar, o mesmo: o PIN de antes nao abre nada.
            for _ in 0..<3 {
                phone.reboot()
                #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.unlock(pin: secure(pin)) }
                let again = try phone.vault.unlock(pin: secure(otherPIN))
                #expect(bytes(again) == bytes(rk), "\(round)")
                again.wipe()
            }
            #expect(phone.slots == migrated, "\(round)")
        }
    }

    @Test("A queda em cada passo da troca de PIN com a guarda: abre o PIN de antes (a troca desfeita) ou o novo (concluida), e depois de o novo abrir o de antes nunca mais abre")
    func quedaNaTrocaDePINComAGuarda() throws {
        for round in [firstRound, secondRound] {
            let phone = Phone()
            let rk = try phone.vault.setUp(pin: secure(pin))
            defer { rk.wipe() }
            #expect(try phone.rebootAndUnlock() == bytes(rk))
            if round == secondRound { #expect(try phone.rebootAndUnlock() == bytes(rk)) }
            #expect(phone.slots == round)
            var crashes: [(MemoryStore.Snapshot, SoftwareWrapper.Snapshot)] = []
            let capture = { crashes.append((phone.store.snapshot(), phone.wrapper.snapshot())) }
            phone.store.onMutation = capture
            phone.wrapper.onMutation = capture
            try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
            phone.store.onMutation = nil
            phone.wrapper.onMutation = nil
            #expect(crashes.count > 6)

            for (index, crash) in crashes.enumerated() {
                let name = "\(round), queda \(index)"
                phone.store.restore(crash.0)
                phone.wrapper.restore(crash.1)
                phone.restart()
                func open(_ code: String) -> [UInt8]? {
                    guard let opened = try? phone.vault.unlock(pin: secure(code)) else { return nil }
                    defer { opened.wipe() }
                    return bytes(opened)
                }
                if let new = open(otherPIN) {
                    // O PIN novo abriu: a troca esta concluida, e o de antes nao abre mais, agora nem depois de reiniciar.
                    #expect(new == bytes(rk), "\(name)")
                    #expect(open(pin) == nil, "\(name)")
                    phone.reboot()
                    #expect(open(otherPIN) == bytes(rk), "\(name)")
                    #expect(open(pin) == nil, "\(name)")
                    phone.reboot()
                    #expect(open(otherPIN) == bytes(rk), "\(name)")
                    #expect(open(pin) == nil, "\(name)")
                } else {
                    // A troca nao chegou ao ponto sem volta: o PIN de antes abre, e o novo nao.
                    #expect(open(pin) == bytes(rk), "\(name)")
                    #expect(open(otherPIN) == nil, "\(name)")
                    #expect(open(pin) == bytes(rk), "\(name)")
                }
                // Nunca sobra guarda com um PIN em cada slot.
                #expect(phone.store.raw("rk.pin") != nil || phone.store.raw("rk.pin.novo") != nil, "\(name)")
            }
        }
    }

    @Test("Ligar o Super Security com a guarda em andamento, nas duas voltas: o PIN do ligar deixa um slot so, o modo liga, e nao sobra slot do PIN nem guarda")
    func superSecurityComAGuarda() throws {
        for round in [firstRound, secondRound] {
            let phone = Phone()
            let rk = try phone.vault.setUp(pin: secure(pin))
            defer { rk.wipe() }
            try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
            #expect(try phone.rebootAndUnlock() == bytes(rk))
            if round == secondRound { #expect(try phone.rebootAndUnlock() == bytes(rk)) }
            #expect(phone.slots == round)
            // O PIN errado no ligar conta e nao desfaz nada.
            let items = phone.slotItems
            #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) {
                try phone.vault.enableHardened(pin: secure(wrongPIN), reason: "ligar", confirmReason: "conferir", check: { _ in })
            }
            #expect(phone.slotItems == items && phone.vault.failureCount() == 1)
            try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
            #expect(phone.vault.securityMode == .hardened, "\(round)")
            #expect(phone.slots == "- - -", "\(round)")
            for account in ["pin.kdf", "pin.digitos", "pin.kdf.novo", "pin.digitos.novo"] { #expect(phone.store.raw(account) == nil, "\(round) \(account)") }
            #expect(!phone.wrapper.hasKey(.pin) && !phone.wrapper.hasKey(.pinPending), "\(round)")
            // Na primeira volta nada do tipo e hibrido em vigor ainda (so a prova do canario): o rk.and nasce no formato de antes,
            // e passa para o novo ao abrir o app, com a guarda dele (o de antes guardado). Na segunda, o hibrido do PIN ja reabriu
            // num boot posterior nesta versao (a criacao esta provada): o rk.and ja nasce hibrido, sem nada a guardar.
            #expect(try phone.vault.readHardened().header.hybrid == (round == secondRound), "\(round)")
            let opened = try phone.vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp, upgradeReason: "reforcar")
            #expect(bytes(opened) == bytes(rk), "\(round)")
            opened.wipe()
            #expect(try phone.vault.readHardened().header.hybrid, "\(round)")
            #expect((phone.store.raw("rk.and.antes") != nil) == (round == firstRound), "\(round)")
            // O PIN so, pelo caminho do modo normal, nao abre mais nada.
            #expect(throws: RootKeyVault.Failure.hardenedModeActive) { try phone.vault.unlock(pin: secure(pin)) }
        }
    }

    @Test("Desligar o Super Security nunca cria o primeiro hibrido do slot do PIN: ele volta no formato do rk.and, e a migracao com a guarda vem depois")
    func desligarOSuperSecurityNaoCriaOPrimeiroHibrido() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        #expect(try phone.vault.readHardened().header.hybrid == false)
        // O canario prova no reinicio (o PIN do Super Security o confere), sem abrir o app: o rk.and ainda no formato de antes.
        phone.reboot()
        let opened = try phone.vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .operation)
        opened.wipe()
        #expect(phone.vault.postQuantumProven(.usage))
        #expect(try phone.vault.readHardened().header.hybrid == false)
        try phone.vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar")
        // Com a prova valendo, o slot do PIN que volta ainda e o de antes: o rk.and que funcionava acabou de sair.
        #expect(phone.slots == onlyBefore)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound)
    }

    @Test("Apagar tudo com a guarda em andamento leva os dois slots e a guarda")
    func apagarTudoComAGuarda() throws {
        for round in [firstRound, secondRound] {
            let phone = Phone()
            let rk = try phone.vault.setUp(pin: secure(pin))
            defer { rk.wipe() }
            #expect(try phone.rebootAndUnlock() == bytes(rk))
            if round == secondRound { #expect(try phone.rebootAndUnlock() == bytes(rk)) }
            #expect(phone.slots == round)
            #expect(phone.vault.wipeAll())
            #expect(phone.slots == "- - -" && !phone.vault.isSetUp && !phone.vault.hasResidue, "\(round)")
            #expect(phone.slotItems.allSatisfy { $0.map { _ in false } ?? true }, "\(round)")
            #expect(throws: RootKeyVault.Failure.notSetUp) { try phone.vault.unlock(pin: secure(pin)) }
        }
    }

    @Test("O modo calculadora com a guarda em andamento: o PIN e o rosto abrem, o PIN errado conta uma vez, e a guarda segue o caminho dela")
    func calculadoraComAGuarda() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        try phone.vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        #expect(phone.slots == firstRound)
        #expect(throws: RootKeyVault.CalculatorRefusal.self) { try phone.vault.unlockFromCalculator(pin: secure(wrongPIN), reason: "=") }
        #expect(phone.vault.failureCount() == 1 && phone.slots == firstRound)
        let opened = try phone.vault.unlockFromCalculator(pin: secure(pin), reason: "=")
        #expect(bytes(opened) == bytes(rk) && phone.vault.failureCount() == 0)
        opened.wipe()
        // Pela calculadora, depois de reiniciar, a primeira volta termina e a segunda comeca.
        phone.reboot()
        let again = try phone.vault.unlockFromCalculator(pin: secure(pin), reason: "=")
        #expect(bytes(again) == bytes(rk))
        again.wipe()
        #expect(phone.slots == secondRound)
        try phone.vault.disableCalculatorMode(pin: secure(pin), reason: "desligar")
        #expect(phone.slots == secondRound)
    }

    @Test("A guarda que o chaveiro nao sabe ler: o PIN abre, nenhum slot sai nem e regravado, e trocar o PIN recusa; a estragada e refeita com o instante de agora")
    func guardaIlegivel() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        let items = phone.slotItems
        phone.reboot()
        phone.store.unknown = ["pq.pin.guarda"]
        #expect(try phone.unlock() == bytes(rk))
        #expect(throws: RootKeyVault.Failure.storage) { try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN)) }
        phone.store.unknown = []
        #expect(phone.slotItems == items)
        // Estragada: refeita dizendo que o novo e o pendente (o principal nao e hibrido), com o instante de agora. Nada se
        // prova neste destravar; o reinicio seguinte prova.
        try phone.store.update(Data([9, 9, 9]), account: "pq.pin.guarda")
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound && phone.vault.pinHold?.uptime == phone.clock.now.uptime)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == secondRound)
        // Na segunda volta, a estragada e refeita dizendo que o novo e o principal.
        try phone.store.update(Data([9, 9, 9]), account: "pq.pin.guarda")
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == secondRound)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == migrated)
    }

    @Test("O build anterior (sem a guarda) aberto no meio: desfaz a migracao como uma troca de PIN interrompida, e o build novo recomeca sem perder nada")
    func guardaSemOsDoisSlots() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        // O pendente saiu por fora (o build anterior, que abre o principal primeiro e apaga o pendente): a guarda ficou sozinha.
        for account in ["rk.pin.novo", "pin.kdf.novo", "pin.digitos.novo"] { try phone.store.delete(account) }
        phone.wrapper.deleteKey(.pinPending)
        #expect(try phone.unlock() == bytes(rk))
        // A guarda sem os dois slots sai, e a migracao recomeca no mesmo destravar.
        #expect(phone.slots == firstRound)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == secondRound)
    }

    @Test("O registro da guarda: ida e volta, o estragado nao se le, e o criterio de outro boot e o do canario")
    func formatoDaGuarda() throws {
        let boot = Array(repeating: UInt8(7), count: 16)
        let hold = RootKeyVault.PINHold(candidate: .main, now: (boot, 1234.5))
        #expect(hold.encoded.count == RootKeyVault.PINHold.length)
        // Com a versao do sistema em que o slot novo nasceu, depois dos 26 bytes.
        let born = RootKeyVault.PINHold(candidate: .pending, now: (boot, 9), born: Data("Versao 26.1".utf8))
        #expect(born.encoded.count == RootKeyVault.PINHold.length + 11 && RootKeyVault.PINHold(born.encoded) == born)
        #expect(RootKeyVault.PINHold(hold.encoded) == hold)
        #expect(RootKeyVault.PINHold(candidate: .pending, now: (boot, 1)).candidate.suffix == ".novo")
        #expect(RootKeyVault.PINHold.Candidate.pending.fallbackSuffix.isEmpty && RootKeyVault.PINHold.Candidate.main.fallbackSuffix == ".novo")
        #expect(RootKeyVault.PINHold(Data([3]) + hold.encoded.dropFirst()) == nil)
        // O formato 2: o mesmo registro com a anotacao da primeira falha.
        var faltered = hold
        faltered.faltered = true
        #expect(faltered.encoded.first == 2 && faltered.encoded.dropFirst() == hold.encoded.dropFirst())
        #expect(RootKeyVault.PINHold(faltered.encoded) == faltered && RootKeyVault.PINHold(hold.encoded)?.faltered == false)
        #expect(RootKeyVault.PINHold(Data([1, 2]) + hold.encoded.dropFirst(2)) == nil)
        #expect(RootKeyVault.PINHold(hold.encoded.dropLast()) == nil && RootKeyVault.PINHold(Data()) == nil)
        let other = Array(repeating: UInt8(8), count: 16)
        #expect(!hold.isFromEarlierBoot(than: (boot, 10)))
        #expect(hold.isFromEarlierBoot(than: (other, 10)) && hold.isFromEarlierBoot(than: (other, 5000)))
        #expect(!hold.isFromEarlierBoot(than: (PINPolicy.unknownBoot, 10)))
        // Como no iPhone (a identidade tirada do instante do boot): so com o tempo desde o boot menor.
        let derived = RootKeyVault.PINHold(candidate: .main, now: (BootClock.bootIdentity(1), 1234.5))
        #expect(derived.isFromEarlierBoot(than: (BootClock.bootIdentity(2), 10)) && !derived.isFromEarlierBoot(than: (BootClock.bootIdentity(2), 5000)))
        // Sem identidade de boot ou com o tempo invalido: o boot desconhecido, que nunca prova.
        #expect(RootKeyVault.PINHold(candidate: .main, now: ([1, 2], 5)).boot == PINPolicy.unknownBoot)
        #expect(RootKeyVault.PINHold(candidate: .main, now: (boot, -.infinity)).boot == PINPolicy.unknownBoot)
        #expect(!RootKeyVault.PINHold(candidate: .main, now: (PINPolicy.unknownBoot, 900)).isFromEarlierBoot(than: (other, 10)))
    }
}

@Suite("Cofre pos-quantico: a falha passageira do canario nao conta como falha do chip")
struct CanaryTransientFailureTests {
    @Test("O chip que nao responde agora (nem cria e abre uma chave de teste): nada conta no teto, o canario fica sem carimbo; em tres boots a linha de Seguranca acende; quando o chip volta, o mesmo canario prova e a linha sai",
          arguments: ["chip", "travado", "indisponivel", "recusa"])
    func falhaPassageiraNaoConta(failure: String) throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        let planted = phone.store.raw("pq.canario")
        switch failure {
        case "chip": phone.kem.failDecapsulating = true
        case "travado": phone.wrapper.canaryOpenError = .locked
        case "indisponivel": phone.wrapper.canaryOpenError = .unavailable
        default: phone.wrapper.canaryOpenError = .cancelled
        }
        for boot in 1...4 {
            #expect(try phone.rebootAndUnlock() == bytes(rk))
            // No mesmo boot, de novo: nao soma.
            #expect(try phone.unlock() == bytes(rk))
            #expect(phone.failures("canario") == 0 && phone.failures("pin") == 0)
            #expect(phone.store.raw("pq.canario") == planted && phone.store.raw("pq.provado") == nil)
            #expect(phone.slots == onlyBefore)
            #expect(phone.store.raw("pq.passageiro")?.first == UInt8(boot))
            // So a linha de Seguranca, a partir do terceiro boot: sem ela, o chip que nunca responde ficava calado para sempre.
            #expect(phone.vault.postQuantumStalled == (boot >= 3))
        }
        // Passou: o mesmo canario prova, sem outro reinicio (ele nao foi carimbado nas falhas), e a linha sai.
        phone.kem.failDecapsulating = false
        phone.wrapper.canaryOpenError = nil
        phone.clock.pass(40)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.vault.postQuantumProven(.usage) && phone.slots == firstRound)
        #expect(phone.store.raw("pq.passageiro") == nil && !phone.vault.postQuantumStalled)
    }

    @Test("O chip que responde e nao reabre o canario guardado conta, venha o erro com o nome que vier (ate com cara de aparelho bloqueado)",
          arguments: [EnclaveError.locked, .unavailable, .cancelled, .notEvaluated, .failed("desembrulho")])
    func falhaDeVerdadeConta(error: EnclaveError) throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        // So a abertura do canario guardado falha; a chave de teste da sonda nasce e abre.
        phone.wrapper.canaryOpenError = error
        phone.wrapper.canaryOpenErrorBudget = 1
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.failures("canario") == 1 && phone.vault.postQuantumStalled)
        #expect(phone.store.raw("pq.passageiro") == nil && phone.slots == onlyBefore)
    }

    @Test("O chip que recusa o que guardou (sem erro de nome nenhum) continua contando")
    func chaveGuardadaRecusadaConta() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        phone.kem.rebootRefusingStoredKeys()
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.failures("canario") == 1 && phone.vault.postQuantumStalled)
        #expect(phone.slots == onlyBefore)
    }
}

@Suite("Cofre pos-quantico: a terceira revisao da guarda (08/12/2026)")
struct PINHoldReviewTests {
    /// O cofre na segunda volta, ou so no pendente hibrido que provou (o principal apagado a mao, sem guarda).
    private func pendingOnly() throws -> (Phone, SecureBytes) {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == secondRound)
        for account in ["rk.pin", "pin.kdf", "pin.digitos", "pq.pin.guarda"] { try phone.store.delete(account) }
        #expect(phone.slots == "- hibrido -")
        return (phone, rk)
    }

    @Test("A primeira falha do slot novo que depois volta a abrir: a anotacao sai, e a guarda segue sem falha definitiva")
    func umaFalhaSoNaoEDefinitiva() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        phone.kem.rebootRefusingStoredKeys()
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound && phone.vault.pinHold?.faltered == true)
        // Foi passageiro: o chip volta a reabrir o que guardou, o novo abre (num boot posterior ao da guarda) e a guarda anda.
        phone.kem.acceptStoredKeysAgain()
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == secondRound && phone.vault.pinHold?.faltered == false)
        #expect(phone.failures("pin") == 0 && phone.failures("canario") == 0 && !phone.vault.postQuantumStalled)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == migrated)
    }

    @Test("A camada do slot novo que nao abre com o chip sem responder, em tres boots: nada sai nem conta no teto, e so a linha de Seguranca acende")
    func chipCaladoNaGuardaAcendeALinha() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        let items = phone.slotItems
        phone.kem.failDecapsulating = true
        for boot in 1...3 {
            #expect(try phone.rebootAndUnlock() == bytes(rk))
            #expect(try phone.unlock() == bytes(rk))
            #expect(phone.slotItems == items && phone.failures("pin") == 0 && phone.failures("canario") == 0)
            #expect(phone.vault.postQuantumStalled == (boot == 3))
        }
        phone.kem.failDecapsulating = false
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == secondRound && !phone.vault.postQuantumStalled && phone.store.raw("pq.passageiro") == nil)
    }

    @Test("A segunda volta com o chip sem gravar o formato novo naquele minuto: o principal nunca nasce no formato de antes por cima do hibrido que provou; a promocao e a troca de PIN falham e o pendente fica")
    func segundaVoltaSemOFormatoNovo() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        // O teste da ML-KEM falha neste processo (o aparelho bloqueado um minuto antes): abre o que ja e hibrido, nao fecha nada.
        phone.wrapper.sealingBroken = true
        let proven = phone.store.raw("rk.pin.novo")
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        // O de antes saiu (o hibrido provou) e o principal novo nao nasceu: nem hibrido, nem no formato de antes.
        #expect(phone.slots == "- hibrido -" && phone.store.raw("rk.pin.novo") == proven)
        // Sem o `pq.exigido` (apagado a mao): o registro hibrido em vigor basta para recusar o formato de antes.
        try phone.store.delete("pq.exigido")
        #expect(throws: RootKeyVault.Failure.self) { try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN)) }
        #expect(phone.slots == "- hibrido -" && phone.store.raw("rk.pin.novo") == proven)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == "- hibrido -")
        // O chip volta a gravar (uma versao nova do sistema zera o teto das tentativas): a segunda volta comeca, hibrida.
        phone.wrapper.sealingBroken = false
        phone.system = "Versao 26.2"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == secondRound)
        // O mesmo com um slot so, ja migrado: a troca de PIN nunca regrava no formato de antes.
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == migrated)
        phone.wrapper.sealingBroken = true
        try phone.store.delete("pq.exigido")
        phone.restart()
        #expect(throws: RootKeyVault.Failure.self) { try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN)) }
        #expect(phone.slots == migrated)
        #expect(try phone.unlock() == bytes(rk))
    }

    @Test("Ligar o Super Security com a guarda e o slot de antes sem abrir: nada sai, e o ligar recusa")
    func ligarComODeAntesSemAbrir() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        // A chave do principal (o de antes) sumiu: so o novo abre.
        let keys = phone.wrapper.snapshot()
        phone.wrapper.deleteKey(.pin)
        let items = phone.slotItems
        #expect(throws: RootKeyVault.Failure.hardenedBlocked(.changePending)) {
            try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        }
        #expect(phone.slotItems == items && phone.vault.securityMode == .normal)
        phone.wrapper.restore(keys)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound)
    }

    @Test("Ligar o Super Security com o cofre so no pendente: a promocao so roda depois do rosto do ligar; com o rosto recusado, nada foi regravado")
    func promocaoSoDepoisDoRosto() throws {
        let (phone, rk) = try pendingOnly()
        defer { rk.wipe() }
        let proven = phone.store.raw("rk.pin.novo")
        phone.wrapper.refuseBiometry = true
        #expect(throws: RootKeyVault.Failure.self) {
            try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        }
        #expect(phone.slots == "- hibrido -" && phone.store.raw("rk.pin.novo") == proven)
        phone.wrapper.refuseBiometry = false
        try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        #expect(phone.vault.securityMode == .hardened && phone.slots == "- - -")
        #expect(try phone.vault.readHardened().header.hybrid)
    }

    @Test("A promocao direta do pendente hibrido numa versao sem a criacao provada (ligar o Super Security): o principal nasce no formato de antes, nunca um hibrido novo sem volta no lugar do que provou")
    func promocaoDiretaSemACriacaoProvada() throws {
        let (phone, rk) = try pendingOnly()
        defer { rk.wipe() }
        phone.restartHook = { vault in vault.hardenedDomainState = { ownerFace } }
        phone.system = "Versao 26.2"
        phone.restart()
        // O rosto da conferencia do rk.and recusado: o ligar falha DEPOIS da promocao. O que sobra tem de abrir sempre.
        phone.wrapper.refuseFaceFrom = phone.wrapper.faces + 2
        #expect(throws: RootKeyVault.Failure.self) {
            try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        }
        phone.wrapper.refuseFaceFrom = nil
        #expect(phone.vault.securityMode == .normal && phone.slots == onlyBefore)
        // Mesmo se esta versao criasse mal: o slot que ficou nao depende de chave ML-KEM nenhuma.
        phone.kem.rebootRefusingStoredKeys()
        phone.kem.failCreating = true
        phone.reboot()
        #expect(try phone.unlock() == bytes(rk))
        phone.kem.failCreating = false
        try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        #expect(phone.vault.securityMode == .hardened && phone.hardened == "antes")
    }

    @Test("Dois slots sem guarda, o principal sem conferir e o pendente abrindo: nada e promovido nem apagado; com o principal recusando o PIN (a troca de PIN interrompida), a promocao de sempre")
    func doisSlotsSemGuardaNaoPromove() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        try phone.store.delete("pq.pin.guarda")
        let keys = phone.wrapper.snapshot()
        phone.wrapper.deleteKey(.pin)
        let old = phone.store.raw("rk.pin")
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.store.raw("rk.pin") == old && phone.store.raw("rk.pin.novo") != nil)
        phone.wrapper.restore(keys)
        // Com a chave de volta, o principal abre primeiro e o pendente sem guarda sai, como numa troca de PIN desfeita; a
        // migracao recomeca no mesmo destravar.
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound && phone.store.raw("rk.pin") == old)

        // A troca de PIN interrompida de verdade (um PIN em cada slot): o novo conclui, como sempre.
        let classic = Phone(needsProof: false)
        classic.wrapper.postQuantum = nil
        let other = try classic.vault.setUp(pin: secure(pin))
        defer { other.wipe() }
        try classic.vault.writePINSlot(rk: other, pin: secure(otherPIN), kdf: fastKDF, suffix: ".novo")
        let opened = try classic.vault.unlock(pin: secure(otherPIN))
        #expect(bytes(opened) == bytes(other))
        opened.wipe()
        #expect(classic.store.raw("rk.pin.novo") == nil)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try classic.vault.unlock(pin: secure(pin)) }
    }

    @Test("A guarda nao comeca com a troca da RK pedida; e a troca de PIN que recusa nas pre-condicoes deixa a guarda como estava")
    func guardaEsperaATrocaDaRK() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try RootKeyVault.requestKeyRotation(in: phone.store)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.vault.postQuantumProven(.usage) && phone.slots == onlyBefore)
        try phone.store.delete("rk.girar")
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        // O chaveiro que nao sabe dizer de um dos slots: a troca de PIN recusa antes de desfazer a guarda.
        let items = phone.slotItems
        phone.store.unknown = ["rk.pin.novo"]
        #expect(throws: RootKeyVault.Failure.storage) { try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN)) }
        phone.store.unknown = []
        #expect(phone.slotItems == items)
        #expect(throws: RootKeyVault.Failure.malformedPIN) { try phone.vault.changePIN(rk: rk, newPIN: secure("12")) }
        #expect(phone.slotItems == items)
    }
}

@Suite("Cofre pos-quantico: a guarda do rk.bio de antes")
struct BiometryBeforeTests {
    /// O cofre com o rk.bio hibrido recem-migrado e o de antes guardado. `immediate`: a migracao pelo rosto ao abrir o app (o
    /// pedido a mais); senao, o preparo do PIN conferido pelo rosto seguinte.
    private func migrated(immediate: Bool = false) throws -> (Phone, SecureBytes, Data) {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        let classic = try #require(phone.store.raw("rk.bio"))
        #expect(!HybridWrap.isHybrid(classic))
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.vault.postQuantumProven(.biometry) && !phone.faceIsHybrid && phone.store.raw("rk.bio.antes") == nil)
        if immediate {
            let opened = try phone.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar")
            opened.wipe()
        } else {
            #expect(try phone.unlock() == bytes(rk))
            #expect(try phone.face() == bytes(rk))
        }
        #expect(phone.faceIsHybrid)
        #expect(phone.vault.biometryBefore?.blob == classic)
        return (phone, rk, classic)
    }

    @Test("A migracao do rk.bio guarda o de antes; o Face ID abre por ele, sem pedido a mais, ate o hibrido abrir num boot posterior",
          arguments: [false, true])
    func guardaODeAntes(immediate: Bool) throws {
        let (phone, rk, classic) = try migrated(immediate: immediate)
        defer { rk.wipe() }
        // Com o de antes guardado, o rosto ainda nao conta como hibrido em vigor.
        #expect(phone.store.raw("pq.provado.bio")?.dropFirst().first == 0)
        let hybrid = phone.store.raw("rk.bio")
        // No mesmo boot: um Face ID por abertura, nada sai, e o guardado so ganha o instante.
        for _ in 0..<2 {
            phone.clock.pass(50)
            let faces = phone.wrapper.faces
            #expect(try phone.face() == bytes(rk))
            #expect(phone.wrapper.faces == faces + 1)
            #expect(phone.vault.biometryBefore?.blob == classic && phone.store.raw("rk.bio") == hybrid)
        }
        #expect(phone.vault.biometryBefore?.uptime == phone.clock.now.uptime)
        // Nenhum preparo nem regravacao do rosto enquanto o de antes esta guardado.
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.store.raw("rk.bio.novo") == nil)
        // Outro boot: o hibrido abriu na sessao do rosto, e o de antes sai.
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        let faces = phone.wrapper.faces
        #expect(try phone.face() == bytes(rk))
        #expect(phone.wrapper.faces == faces + 1)
        #expect(phone.store.raw("rk.bio.antes") == nil && phone.store.raw("rk.bio") == hybrid)
        #expect(phone.store.raw("pq.provado.bio")?.dropFirst().first == 1 && phone.failures("bio") == 0)
        #expect(try phone.face() == bytes(rk))
        #expect(!phone.vault.postQuantumStalled)
    }

    @Test("O rk.bio hibrido que nao reabre depois de reiniciar: o Face ID abre pelo de antes, o rk.bio volta ao formato de antes, e o modo calculadora continua abrindo")
    func hibridoDoRostoQueNaoReabre() throws {
        let (phone, rk, classic) = try migrated()
        defer { rk.wipe() }
        try phone.vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        phone.kem.rebootRefusingStoredKeys()
        phone.reboot()
        // A calculadora (PIN e rosto): sem o de antes guardado, o rosto devolvia "cancelado" e o app nao abria.
        let opened = try phone.vault.unlockFromCalculator(pin: secure(pin), reason: "=")
        #expect(bytes(opened) == bytes(rk))
        opened.wipe()
        #expect(phone.store.raw("rk.bio") == classic && phone.store.raw("rk.bio.antes") == nil)
        #expect(phone.failures("bio") == 1)
        #expect(try phone.face() == bytes(rk))
        let again = try phone.vault.unlockFromCalculator(pin: secure(pin), reason: "=")
        #expect(bytes(again) == bytes(rk))
        again.wipe()
        // O que pede PIN e rosto juntos tambem.
        let both = try phone.vault.unlockWithPINAndBiometry(pin: secure(pin), reason: "ver")
        #expect(bytes(both) == bytes(rk))
        both.wipe()
    }

    @Test("A queda em cada gravacao da migracao do rk.bio com a guarda: o rosto e o PIN sempre abrem a mesma RK, e a migracao termina")
    func quedaNaMigracaoDoRosto() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        var crashes: [(MemoryStore.Snapshot, SoftwareWrapper.Snapshot)] = [(phone.store.snapshot(), phone.wrapper.snapshot())]
        let capture = { crashes.append((phone.store.snapshot(), phone.wrapper.snapshot())) }
        phone.store.onMutation = capture
        phone.wrapper.onMutation = capture
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.vault.biometryBefore.map { _ in true } ?? false)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        phone.store.onMutation = nil
        phone.wrapper.onMutation = nil
        #expect(phone.faceIsHybrid && phone.store.raw("rk.bio.antes") == nil && crashes.count > 12)

        for (index, crash) in crashes.enumerated() {
            phone.store.restore(crash.0)
            phone.wrapper.restore(crash.1)
            phone.restart()
            do {
                #expect(try phone.unlock() == bytes(rk), "queda \(index)")
                #expect(try phone.face() == bytes(rk), "queda \(index)")
                #expect(try phone.unlock() == bytes(rk), "queda \(index)")
                #expect(try phone.face() == bytes(rk), "queda \(index)")
                #expect(try phone.rebootAndUnlock() == bytes(rk), "queda \(index)")
                #expect(try phone.face() == bytes(rk), "queda \(index)")
                #expect(try phone.face() == bytes(rk), "queda \(index)")
            } catch {
                Issue.record("queda \(index): nao abriu (\(error))")
                continue
            }
            #expect(phone.faceIsHybrid && phone.store.raw("rk.bio.antes") == nil, "queda \(index)")
            #expect(phone.failures("bio") == 0, "queda \(index)")
        }
    }

    @Test("Desligar e religar o Face ID, ligar o Super Security e apagar tudo levam o rk.bio de antes; um guardado que sobrou sem servir sai sem atrapalhar")
    func operacoesLevamODeAntes() throws {
        // Desligar e religar.
        var (phone, rk, _) = try migrated()
        try phone.vault.disableBiometry(pin: secure(pin), reason: "desligar")
        #expect(phone.store.raw("rk.bio.antes") == nil && phone.store.raw("rk.bio") == nil)
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(phone.store.raw("rk.bio.antes") == nil)
        #expect(try phone.face() == bytes(rk))
        rk.wipe()
        // Religar por cima.
        (phone, rk, _) = try migrated()
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(phone.store.raw("rk.bio.antes") == nil)
        #expect(try phone.face() == bytes(rk))
        rk.wipe()
        // O cadastro de rostos mudou: a chave morre, e o guardado sai com o slot.
        (phone, rk, _) = try migrated()
        phone.wrapper.invalidateBiometry()
        #expect(throws: RootKeyVault.Failure.biometryChanged) { try phone.vault.unlockWithBiometry(reason: "abrir") }
        #expect(phone.store.raw("rk.bio.antes") == nil && phone.store.raw("rk.bio") == nil)
        rk.wipe()
        // Ligar o Super Security.
        (phone, rk, _) = try migrated()
        try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        #expect(phone.vault.securityMode == .hardened && phone.store.raw("rk.bio.antes") == nil)
        rk.wipe()
        // Apagar tudo.
        (phone, rk, _) = try migrated()
        #expect(phone.vault.wipeAll() && phone.store.raw("rk.bio.antes") == nil && !phone.vault.hasResidue)
        rk.wipe()
        // Um guardado estragado, ou ao lado de um rk.bio que ja voltou ao formato de antes: sai, e o rosto abre pelo rk.bio.
        (phone, rk, _) = try migrated()
        try phone.store.update(Data([9, 9, 9]), account: "rk.bio.antes")
        #expect(try phone.face() == bytes(rk))
        #expect(phone.store.raw("rk.bio.antes") == nil && phone.faceIsHybrid)
        rk.wipe()
    }

    @Test("O registro do rk.bio de antes: ida e volta, e o estragado nao se le")
    func formato() throws {
        let boot = Array(repeating: UInt8(4), count: 16)
        let record = RootKeyVault.BiometryBefore(blob: Data([1, 2, 3]), now: (boot, 77.5))
        #expect(RootKeyVault.BiometryBefore(record.encoded) == record)
        #expect(RootKeyVault.BiometryBefore(Data([3]) + record.encoded.dropFirst()) == nil)
        #expect(record.encoded.first == 2)
        // O layout da terceira revisao (versao 1, sem a versao do sistema antes do embrulho): lido, com `born` vazio.
        let legacy = Data([1]) + Data(boot) + Data(TimeInterval(77.5).bitPattern.bigEndianByteArray) + Data([4, 2, 3])
        let read = try #require(RootKeyVault.BiometryBefore(legacy))
        #expect(read.blob == Data([4, 2, 3]) && read.born.isEmpty && read.boot == boot && read.uptime == 77.5)
        #expect(read.encoded.first == 2 && RootKeyVault.BiometryBefore(read.encoded) == read)
        let born = RootKeyVault.BiometryBefore(blob: Data([1, 2, 3]), now: (boot, 77.5), born: Data("Versao 26.1".utf8))
        // Um registro da quarta revisao (o layout com a versao do sistema, ainda com o byte de versao 1): onde o layout antigo
        // teria o comeco do embrulho (0x04) esta o tamanho da versao. Lido como o layout de agora.
        let fourth = Data([1]) + born.encoded.dropFirst()
        #expect(RootKeyVault.BiometryBefore(fourth) == born)
        let ecies = Data([4, 9, 9, 9])
        let third = Data([1]) + Data(boot) + Data(TimeInterval(77.5).bitPattern.bigEndianByteArray) + ecies
        #expect(RootKeyVault.BiometryBefore(third)?.blob == ecies && RootKeyVault.BiometryBefore(third)?.born.isEmpty == true)
        #expect(RootKeyVault.BiometryBefore(record.encoded.prefix(26)) == nil && RootKeyVault.BiometryBefore(Data()) == nil)
        #expect(RootKeyVault.BiometryBefore(born.encoded) == born && born.encoded != record.encoded)
        #expect(record.isFromEarlierBoot(than: (Array(repeating: 5, count: 16), 10)))
        #expect(!record.isFromEarlierBoot(than: (boot, 10)))
        #expect(RootKeyVault.BiometryBefore(blob: Data([1]), now: ([1], 5)).boot == PINPolicy.unknownBoot)
    }
}

// MARK: - A quarta revisao (08/12/2026): a guarda do Super Security, a criacao provada, e a troca de PIN

private extension Phone {
    /// Abre o app no Super Security (PIN e rosto numa chamada), com o texto do pedido a mais da migracao.
    func openHardened(_ code: String = pin, use: RootKeyVault.HardenedUse = .openApp) throws -> [UInt8] {
        let rk = try vault.unlockHardened(pin: secure(code), reason: "abrir", use: use, upgradeReason: use == .openApp ? "reforcar" : nil)
        defer { rk.wipe() }
        return bytes(rk)
    }

    /// O rk.and: "antes" ou "hibrido", e se ha o de antes guardado.
    var hardened: String {
        guard let record = try? vault.readHardened() else { return "-" }
        let before = vault.hardenedBefore.map { $0.faltered ? " +antes(falhou)" : " +antes" } ?? (store.raw("rk.and.antes").map { _ in " +?" } ?? "")
        return (record.header.hybrid ? "hibrido" : "antes") + before
    }

    /// O Super Security ligado num cofre no formato de antes (sem prova nenhuma), na politica `policy`.
    static func inSuperSecurity(_ policy: Policy, calculator: Bool = false) throws -> (Phone, SecureBytes) {
        let phone = Phone()
        phone.restartHook = { vault in vault.hardenedDomainState = { ownerFace } }
        phone.restart()
        let rk = try phone.vault.setUp(pin: secure(pin))
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        if calculator { try phone.vault.enableCalculatorMode(pin: secure(pin), reason: "ligar") }
        try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: policy, check: { _ in })
        #expect(phone.hardened == "antes")
        return (phone, rk)
    }

    /// O mesmo, ja com o rk.and hibrido recem-migrado e o de antes guardado (o reinicio em que o canario prova, e a abertura
    /// do app com o pedido a mais).
    static func guarded(_ policy: Policy, calculator: Bool = false) throws -> (Phone, SecureBytes) {
        let (phone, rk) = try inSuperSecurity(policy, calculator: calculator)
        phone.reboot()
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "hibrido +antes")
        return (phone, rk)
    }
}

@Suite("Cofre pos-quantico: a guarda do rk.and de antes no Super Security")
struct HardenedGuardTests {
    @Test("A migracao do rk.and guarda o de antes, com a geracao dele da chave do PIN, ate o hibrido abrir num boot posterior; enquanto isso trocar o PIN, a politica e desligar esperam",
          arguments: Policy.allCases)
    func guardaODeAntes(policy: Policy) throws {
        let (phone, rk) = try Phone.inSuperSecurity(policy)
        defer { rk.wipe() }
        let old = try #require(phone.store.raw("rk.and"))
        // No mesmo boot do cadastro nada migra: o canario ainda nao provou.
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "antes")
        // O reinicio: o canario prova, e a abertura do app migra o rk.and, com um pedido de rosto a mais.
        phone.reboot()
        var faces = phone.wrapper.faces
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.wrapper.faces == faces + 2)
        #expect(phone.hardened == "hibrido +antes")
        #expect(phone.vault.hardenedBefore?.record == old)
        #expect(phone.wrapper.hasKey(.hardenedPINA) && phone.wrapper.hasKey(.hardenedPINB))
        // O hibrido ainda nao provou: nao conta como em vigor.
        #expect(phone.store.raw("pq.exigido") == nil && phone.vault.hardenedSettling)
        // No mesmo boot: um rosto por abertura, nada sai.
        phone.clock.pass(60)
        faces = phone.wrapper.faces
        #expect(try phone.openHardened() == bytes(rk))
        #expect(try phone.openHardened(use: .operation) == bytes(rk))
        #expect(phone.wrapper.faces == faces + 2 && phone.hardened == "hibrido +antes")
        // O PIN errado conta uma vez, pede um rosto so, e nunca chega ao de antes.
        faces = phone.wrapper.faces
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.openHardened(wrongPIN) }
        #expect(phone.vault.failureCount() == 1 && phone.wrapper.faces == faces + 1 && phone.hardened == "hibrido +antes")
        #expect(try phone.openHardened() == bytes(rk))
        // Trocar o PIN, trocar a politica e desligar esperam o reinicio, antes de pedir qualquer coisa.
        faces = phone.wrapper.faces
        let record = phone.store.raw("rk.and")
        #expect(throws: RootKeyVault.Failure.hardenedSettling(openSoonAfterRestart: false)) {
            try phone.vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure(otherPIN), reason: "trocar", confirmReason: "conferir")
        }
        #expect(throws: RootKeyVault.Failure.hardenedSettling(openSoonAfterRestart: false)) {
            try phone.vault.setHardenedFaceChange(policy == .lock ? .continue : .lock, pin: secure(pin), reason: "mudar", confirmReason: "conferir", check: { _ in })
        }
        #expect(throws: RootKeyVault.Failure.hardenedSettling(openSoonAfterRestart: false)) {
            try phone.vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar")
        }
        #expect(phone.wrapper.faces == faces && phone.store.raw("rk.and") == record && phone.vault.failureCount() == 0)
        // Outro boot: o hibrido abriu, o de antes sai, e a geracao dele da chave do PIN vai junto.
        phone.reboot()
        faces = phone.wrapper.faces
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.wrapper.faces == faces + 1)
        #expect(phone.hardened == "hibrido" && phone.store.raw("rk.and") == record)
        #expect(phone.wrapper.hasKey(.hardenedPINA) != phone.wrapper.hasKey(.hardenedPINB))
        #expect(phone.store.raw("pq.exigido") != nil && !phone.vault.hardenedSettling && phone.failures("and") == 0)
        #expect(!phone.vault.postQuantumStalled)
        // O hibrido nasceu nesta versao e reabriu nela: a criacao esta provada, e a troca de PIN ja grava hibrido direto.
        #expect(phone.store.raw("pq.criacao") == Data(phone.system.utf8))
        try phone.vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure(otherPIN), reason: "trocar", confirmReason: "conferir")
        #expect(phone.hardened == "hibrido")
        phone.reboot()
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.openHardened(pin) }
        #expect(try phone.openHardened(otherPIN) == bytes(rk))
    }

    @Test("O rk.and hibrido que nao reabre depois de reiniciar: o de antes abre com o mesmo PIN e o rosto de novo; a primeira falha so anota, a segunda desfaz a migracao; nada de novo depois",
          arguments: Policy.allCases)
    func hibridoQueNaoReabre(policy: Policy) throws {
        let (phone, rk) = try Phone.guarded(policy)
        defer { rk.wipe() }
        let old = try #require(phone.vault.hardenedBefore?.record)
        let candidate = phone.store.raw("rk.and")
        phone.kem.rebootRefusingStoredKeys()
        phone.reboot()
        // O PIN errado: uma tentativa, um rosto, e o de antes nem e tocado.
        var faces = phone.wrapper.faces
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.openHardened(wrongPIN) }
        #expect(phone.vault.failureCount() == 1 && phone.wrapper.faces == faces + 1 && phone.hardened == "hibrido +antes")
        // O PIN certo: o novo nao abre por dentro, e o de antes abre, com um pedido de rosto a mais. So a anotacao.
        faces = phone.wrapper.faces
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.wrapper.faces == faces + 2)
        #expect(phone.hardened == "hibrido +antes(falhou)" && phone.store.raw("rk.and") == candidate)
        #expect(phone.failures("and") == 0 && phone.vault.failureCount() == 0)
        // Em dois passos (o rosto, depois o PIN), a segunda falha: a migracao e desfeita.
        let pass = try phone.vault.hardenedFace(reason: "abrir", use: .openApp)
        let opened = try phone.vault.unlockHardened(pin: secure(pin), face: pass, use: .openApp, upgradeReason: "reforcar")
        #expect(bytes(opened) == bytes(rk))
        opened.wipe()
        #expect(phone.hardened == "antes" && phone.store.raw("rk.and") == old)
        #expect(phone.failures("and") == UInt8.max && phone.failures("canario") == UInt8.max)
        #expect(phone.store.raw("pq.exigido") == nil && phone.vault.postQuantumStalled)
        // Dali em diante: um rosto por abertura, a geracao do registro novo sai, e nada migra de novo neste build.
        let created = phone.kem.created.count
        for _ in 0..<2 {
            phone.reboot()
            faces = phone.wrapper.faces
            #expect(try phone.openHardened() == bytes(rk))
            #expect(phone.wrapper.faces == faces + 1 && phone.hardened == "antes" && phone.store.raw("rk.and") == old)
        }
        #expect(phone.kem.created.count == created)
        #expect(phone.wrapper.hasKey(.hardenedPINA) != phone.wrapper.hasKey(.hardenedPINB))
        // Trocar o PIN e a politica continuam funcionando, no formato de antes.
        try phone.vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure(otherPIN), reason: "trocar", confirmReason: "conferir")
        try phone.vault.setHardenedFaceChange(policy == .lock ? .continue : .lock, pin: secure(otherPIN), reason: "mudar", confirmReason: "conferir", check: { _ in })
        #expect(phone.hardened == "antes")
        phone.reboot()
        #expect(try phone.openHardened(otherPIN) == bytes(rk))
        // Um build novo do app tenta de novo, com a guarda.
        phone.build = "24"
        phone.reboot()
        #expect(try phone.openHardened(otherPIN) == bytes(rk))
        phone.reboot()
        #expect(try phone.openHardened(otherPIN) == bytes(rk))
        #expect(phone.hardened == "hibrido +antes")
    }

    @Test("A primeira falha do rk.and novo que depois volta a abrir, e o chip que nao responde: nada e desfeito")
    func falhaQueNaoEDefinitiva() throws {
        let (phone, rk) = try Phone.guarded(.continue)
        defer { rk.wipe() }
        phone.kem.rebootRefusingStoredKeys()
        phone.reboot()
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "hibrido +antes(falhou)")
        // Foi passageiro: o novo volta a abrir, num boot posterior ao da migracao. O de antes sai, sem falha nenhuma.
        phone.kem.acceptStoredKeysAgain()
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "hibrido" && phone.failures("and") == 0 && !phone.vault.postQuantumStalled)

        // O chip que nao abre nada agora: o de antes abre, nada e anotado, e so a contagem das passageiras anda.
        let (other, key) = try Phone.guarded(.lock)
        defer { key.wipe() }
        other.kem.failDecapsulating = true
        for _ in 0..<2 {
            other.reboot()
            #expect(try other.openHardened() == bytes(key))
            #expect(other.hardened == "hibrido +antes" && other.failures("and") == 0)
        }
        #expect(other.store.raw("pq.passageiro")?.first == 2)
        other.kem.failDecapsulating = false
        #expect(try other.openHardened() == bytes(key))
        #expect(other.hardened == "hibrido" && other.store.raw("pq.passageiro") == nil)
    }

    @Test("A queda em cada gravacao da migracao do rk.and e da confirmacao: PIN e rosto sempre abrem a mesma RK, nunca fica sem registro, e a migracao termina",
          arguments: Policy.allCases)
    func quedaEmCadaPasso(policy: Policy) throws {
        let (phone, rk) = try Phone.inSuperSecurity(policy)
        defer { rk.wipe() }
        phone.reboot()
        var crashes: [(MemoryStore.Snapshot, SoftwareWrapper.Snapshot)] = [(phone.store.snapshot(), phone.wrapper.snapshot())]
        let capture = { crashes.append((phone.store.snapshot(), phone.wrapper.snapshot())) }
        phone.store.onMutation = capture
        phone.wrapper.onMutation = capture
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "hibrido +antes")
        phone.reboot()
        #expect(try phone.openHardened() == bytes(rk))
        phone.store.onMutation = nil
        phone.wrapper.onMutation = nil
        #expect(phone.hardened == "hibrido" && crashes.count > 12)

        for (index, crash) in crashes.enumerated() {
            phone.store.restore(crash.0)
            phone.wrapper.restore(crash.1)
            phone.restart()
            #expect(phone.store.raw("rk.and") != nil, "queda \(index)")
            do {
                #expect(try phone.openHardened() == bytes(rk), "queda \(index)")
                #expect(try phone.openHardened() == bytes(rk), "queda \(index)")
                for _ in 0..<2 {
                    phone.reboot()
                    #expect(try phone.openHardened() == bytes(rk), "queda \(index)")
                }
            } catch {
                Issue.record("queda \(index): nao abriu (\(error))")
                continue
            }
            #expect(phone.hardened == "hibrido", "queda \(index)")
            #expect(phone.failures("and") == 0 && phone.vault.failureCount() == 0, "queda \(index)")
            #expect(phone.wrapper.hasKey(.hardenedPINA) != phone.wrapper.hasKey(.hardenedPINB), "queda \(index)")
        }
    }

    @Test("A queda em cada gravacao de desfazer a migracao do rk.and: PIN e rosto sempre abrem, e o cofre termina no registro de antes",
          arguments: Policy.allCases)
    func quedaAoDesfazer(policy: Policy) throws {
        let (phone, rk) = try Phone.guarded(policy)
        defer { rk.wipe() }
        let old = try #require(phone.vault.hardenedBefore?.record)
        phone.kem.rebootRefusingStoredKeys()
        phone.reboot()
        var crashes: [(MemoryStore.Snapshot, SoftwareWrapper.Snapshot)] = [(phone.store.snapshot(), phone.wrapper.snapshot())]
        let capture = { crashes.append((phone.store.snapshot(), phone.wrapper.snapshot())) }
        phone.store.onMutation = capture
        phone.wrapper.onMutation = capture
        #expect(try phone.openHardened() == bytes(rk))
        #expect(try phone.openHardened() == bytes(rk))
        #expect(try phone.openHardened() == bytes(rk))
        phone.store.onMutation = nil
        phone.wrapper.onMutation = nil
        #expect(phone.hardened == "antes" && crashes.count > 6)

        for (index, crash) in crashes.enumerated() {
            phone.store.restore(crash.0)
            phone.wrapper.restore(crash.1)
            phone.restart()
            do {
                for _ in 0..<3 { #expect(try phone.openHardened() == bytes(rk), "queda \(index)") }
                phone.reboot()
                #expect(try phone.openHardened() == bytes(rk), "queda \(index)")
            } catch {
                Issue.record("queda \(index): nao abriu (\(error))")
                continue
            }
            #expect(phone.hardened == "antes" && phone.store.raw("rk.and") == old, "queda \(index)")
            #expect(phone.failures("and") == UInt8.max, "queda \(index)")
        }
    }

    @Test("O modo calculadora no Super Security com a guarda: o = abre com PIN e rosto; com o hibrido sem reabrir, abre pelo de antes, e depois de desfeita a migracao volta ao normal")
    func calculadoraComAGuarda() throws {
        let (phone, rk) = try Phone.guarded(.continue, calculator: true)
        defer { rk.wipe() }
        func equals(_ code: String = pin) throws -> [UInt8] {
            let opened = try phone.vault.unlockFromCalculator(pin: secure(code), reason: "=")
            defer { opened.wipe() }
            return bytes(opened)
        }
        var faces = phone.wrapper.faces
        #expect(try equals() == bytes(rk))
        #expect(phone.wrapper.faces == faces + 1 && phone.hardened == "hibrido +antes")
        phone.kem.rebootRefusingStoredKeys()
        phone.reboot()
        // O PIN errado na calculadora: conta, sem rosto nenhum (o bilhete recusa antes).
        faces = phone.wrapper.faces
        #expect(throws: RootKeyVault.CalculatorRefusal.self) { try equals(wrongPIN) }
        #expect(phone.vault.failureCount() == 1 && phone.wrapper.faces == faces && phone.hardened == "hibrido +antes")
        #expect(try equals() == bytes(rk))
        #expect(phone.hardened == "hibrido +antes(falhou)" && phone.vault.failureCount() == 0)
        #expect(try equals() == bytes(rk))
        #expect(phone.hardened == "antes" && phone.failures("and") == UInt8.max)
        // O bilhete foi refeito para o registro de antes: o = volta a pedir um rosto so.
        faces = phone.wrapper.faces
        #expect(try equals() == bytes(rk))
        #expect(phone.wrapper.faces == faces + 1)
    }

    @Test("Recadastro de rosto com o de antes guardado: na trava o cofre fecha como sempre; em continuar, abre e a guarda segue; em esperar 24 horas, a espera comeca e o app abre")
    func recadastroDeRostoNaGuarda() throws {
        // Continuar normal: a chave de fora sobrevive ao rosto novo, e a guarda termina no reinicio seguinte.
        var (phone, rk) = try Phone.guarded(.continue)
        phone.wrapper.invalidateBiometry()
        phone.reboot()
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "hibrido")
        rk.wipe()
        // Bloquear as carteiras: a chave de fora morre com o cadastro, para os dois registros.
        (phone, rk) = try Phone.guarded(.lock)
        phone.wrapper.invalidateBiometry()
        #expect(throws: RootKeyVault.Failure.hardenedSlotLost) { try phone.openHardened() }
        #expect(phone.vault.failureCount() == 0)
        rk.wipe()
        // Esperar 24 horas: a vigia sumiu, a espera comeca, e o app abre.
        (phone, rk) = try Phone.guarded(.wait)
        phone.wrapper.invalidateBiometry()
        phone.reboot()
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.vault.hardenedHoldRemaining > 0)
        #expect(throws: RootKeyVault.Failure.self) { try phone.openHardened(use: .operation) }
        rk.wipe()
    }

    @Test("Apagar tudo e desligar levam o rk.and de antes; ligar de novo nasce sem guarda velha")
    func apagarTudoEDesligar() throws {
        var (phone, rk) = try Phone.guarded(.continue)
        #expect(phone.vault.wipeAll())
        #expect(phone.store.raw("rk.and.antes") == nil && phone.store.raw("rk.and") == nil && !phone.vault.hasResidue)
        rk.wipe()
        (phone, rk) = try Phone.guarded(.wait)
        phone.reboot()
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "hibrido")
        try phone.vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar")
        #expect(phone.vault.securityMode == .normal && phone.store.raw("rk.and.antes") == nil)
        // A criacao esta provada nesta versao (o rk.and hibrido reabriu nela): o slot do PIN ja volta hibrido.
        #expect(phone.slots == migrated)
        #expect(try phone.unlock() == bytes(rk))
        rk.wipe()
    }

    @Test("O registro do rk.and de antes: ida e volta, e o estragado nao se le")
    func formato() throws {
        let boot = Array(repeating: UInt8(6), count: 16)
        let record = RootKeyVault.HardenedBefore(record: Data([1, 2, 3, 4]), now: (boot, 55), born: Data("Versao 26.1".utf8))
        #expect(RootKeyVault.HardenedBefore(record.encoded) == record)
        var faltered = record
        faltered.faltered = true
        #expect(RootKeyVault.HardenedBefore(faltered.encoded) == faltered && faltered.encoded != record.encoded)
        #expect(RootKeyVault.HardenedBefore(Data([2]) + record.encoded.dropFirst()) == nil)
        #expect(RootKeyVault.HardenedBefore(record.encoded.prefix(27)) == nil && RootKeyVault.HardenedBefore(Data()) == nil)
        #expect(record.isFromEarlierBoot(than: (Array(repeating: 7, count: 16), 10)) && !record.isFromEarlierBoot(than: (boot, 10)))
    }
}

@Suite("Cofre pos-quantico: a criacao provada, a troca de PIN e o Face ID religado de quem ja e hibrido")
struct CreationProofTests {
    /// O cofre no modo normal, com o slot do PIN e o rk.bio hibridos e as guardas terminadas, tudo na mesma versao do sistema.
    private func settled() throws -> (Phone, SecureBytes) {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        for _ in 0..<4 {
            #expect(try phone.rebootAndUnlock() == bytes(rk))
            #expect(try phone.face() == bytes(rk))
            #expect(try phone.unlock() == bytes(rk))
            #expect(try phone.face() == bytes(rk))
        }
        #expect(phone.slots == migrated && phone.faceIsHybrid && phone.store.raw("rk.bio.antes") == nil)
        return (phone, rk)
    }

    @Test("Trocar o PIN de um cofre ja hibrido: com a criacao provada nesta versao, hibrido direto; numa versao sem prova, o slot novo sai no formato de antes, o PIN antigo nunca mais abre, e a guarda leva de volta ao hibrido")
    func trocaDePINDeQuemJaEHibrido() throws {
        let (phone, rk) = try settled()
        defer { rk.wipe() }
        // As guardas terminaram nesta versao: o que nasceu nela reabriu nela.
        #expect(phone.store.raw("pq.criacao") == Data("Versao 26.1".utf8) && phone.store.raw("pq.criacao.bio") == Data("Versao 26.1".utf8))
        try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        #expect(phone.slots == migrated)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.unlock(pin: secure(pin)) }
        try phone.vault.changePIN(rk: rk, newPIN: secure(pin))

        // O iOS e atualizado: nada prova ainda que a versao nova cria direito.
        phone.system = "Versao 26.2"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == migrated)
        try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        // O slot novo no formato de antes (nenhuma chave ML-KEM criada na versao sem prova), e nenhum slot com o PIN antigo.
        #expect(phone.slots == onlyBefore && phone.store.raw("rk.pin.novo") == nil)
        func open(_ code: String) -> [UInt8]? {
            guard let opened = try? phone.vault.unlock(pin: secure(code), opensApp: true) else { return nil }
            defer { opened.wipe() }
            return bytes(opened)
        }
        #expect(open(pin) == nil)
        #expect(open(otherPIN) == bytes(rk))
        #expect(phone.slots == firstRound)
        // Mesmo que esta versao crie mal: o PIN novo continua abrindo depois de reiniciar, e o antigo, nunca.
        let broken = phone.store.snapshot()
        let keys = phone.wrapper.snapshot()
        phone.kem.rebootRefusingStoredKeys()
        for _ in 0..<3 {
            phone.reboot()
            #expect(open(pin) == nil)
            #expect(open(otherPIN) == bytes(rk))
        }
        #expect(phone.slots == onlyBefore && phone.failures("pin") == UInt8.max)
        // E criando direito: as duas voltas terminam, e a criacao fica provada na versao nova.
        phone.store.restore(broken)
        phone.wrapper.restore(keys)
        phone.kem.acceptStoredKeysAgain()
        for _ in 0..<2 {
            phone.reboot()
            #expect(open(pin) == nil)
            #expect(open(otherPIN) == bytes(rk))
        }
        #expect(phone.slots == migrated && phone.store.raw("pq.criacao") == Data("Versao 26.2".utf8))
        try phone.vault.changePIN(rk: rk, newPIN: secure(pin))
        #expect(phone.slots == migrated)
    }

    @Test("Religar o Face ID de quem ja e hibrido no rosto: com a criacao provada, hibrido direto; numa versao sem prova, o slot novo nasce no formato de antes e migra com a guarda, e o rosto e a calculadora abrem mesmo se a versao criar mal")
    func religarOFaceIDDeQuemJaEHibrido() throws {
        let (phone, rk) = try settled()
        defer { rk.wipe() }
        // Desligado pelo dono e ligado de novo (religar por cima conta como queda e comeca a espera de 24 horas, outro assunto).
        try phone.vault.disableBiometry(pin: secure(pin), reason: "desligar")
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(phone.faceIsHybrid && phone.store.raw("rk.bio.antes") == nil)
        #expect(try phone.face() == bytes(rk))

        phone.system = "Versao 26.2"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        // Desligado pelo dono e ligado de novo (religar por cima conta como queda e comeca a espera de 24 horas, outro assunto).
        try phone.vault.disableBiometry(pin: secure(pin), reason: "desligar")
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(!phone.faceIsHybrid && phone.store.raw("rk.bio.antes") == nil)
        // (O PIN e o rosto de ligar a calculadora ja preparam e conferem o rk.bio novo: a migracao pode terminar aqui.)
        let createdBefore = phone.kem.created.count
        try phone.vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        // O rosto abre; a migracao volta pelo caminho de sempre, com o de antes guardado.
        #expect(try phone.face() == bytes(rk))
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.faceIsHybrid && phone.store.raw("rk.bio.antes") != nil)
        // A versao cria mal (so o que nasceu nela deixa de reabrir): depois de reiniciar, a calculadora (PIN e rosto) abre pelo
        // de antes.
        phone.kem.refuseKeys(createdFrom: createdBefore)
        phone.reboot()
        let opened = try phone.vault.unlockFromCalculator(pin: secure(pin), reason: "=")
        #expect(bytes(opened) == bytes(rk))
        opened.wipe()
        #expect(!phone.faceIsHybrid && phone.store.raw("rk.bio.antes") == nil)
        #expect(try phone.face() == bytes(rk))
    }

    @Test("Ligar e desligar o Super Security de quem ja e hibrido numa versao sem a criacao provada: o registro novo nasce no formato de antes, e a guarda de cada um o leva de volta")
    func superSecurityDeQuemJaEHibridoSemProva() throws {
        let (phone, rk) = try settled()
        defer { rk.wipe() }
        phone.restartHook = { vault in vault.hardenedDomainState = { ownerFace } }
        phone.system = "Versao 26.2"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        #expect(phone.hardened == "antes")
        // A abertura do app migra, com a guarda; o reinicio seguinte confirma e prova a criacao nesta versao.
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "hibrido +antes")
        phone.reboot()
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "hibrido" && phone.store.raw("pq.criacao") == Data("Versao 26.2".utf8))
        // Outra atualizacao, e desligar: o slot do PIN volta no formato de antes e passa pela guarda dele.
        phone.system = "Versao 26.3"
        phone.reboot()
        #expect(try phone.openHardened() == bytes(rk))
        try phone.vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar")
        #expect(phone.slots == onlyBefore && !phone.faceIsHybrid)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound)
    }
}

// MARK: - A quinta revisao (08/12/2026)

@Suite("Cofre pos-quantico: a quinta revisao (o reinicio com o app aberto tarde, a criacao desmentida, o preparo de outra versao, o canario da criacao)")
struct FifthReviewTests {
    @Test("O reinicio em que o app e aberto mais tarde que o ultimo carimbo nao prova (no iPhone a identidade do boot vem do instante do boot); o carimbo anda, e o reinicio seguinte prova: a guarda do PIN")
    func reinicioTardeNaGuardaDoPIN() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        // A guarda nasce um minuto depois do boot.
        phone.reboot(openAt: 60)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound && phone.vault.pinHold?.uptime == 60)
        // Reiniciou, e o app so foi aberto aos dois minutos: nao prova. O carimbo passa a ser o de agora.
        phone.reboot(openAt: 120)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound && phone.vault.pinHold?.uptime == 120)
        // O uso normal do dia leva o carimbo adiante.
        phone.clock.pass(20_000)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == firstRound && phone.vault.pinHold?.uptime == 20_120)
        // O reinicio seguinte prova, mesmo com o app aberto aos cinco minutos.
        phone.reboot(openAt: 300)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == secondRound)
        // A segunda volta, do mesmo jeito: tarde nao prova, e o seguinte prova.
        phone.reboot(openAt: 900)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == secondRound)
        phone.clock.pass(3_000)
        #expect(try phone.unlock() == bytes(rk))
        phone.reboot(openAt: 1_000)
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.slots == migrated && phone.failures("pin") == 0)
    }

    @Test("O mesmo na guarda do rk.bio: o rosto continua abrindo, o reinicio tarde nao prova, e o seguinte tira o de antes")
    func reinicioTardeNaGuardaDoRosto() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        phone.reboot(openAt: 60)
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.faceIsHybrid && phone.vault.biometryBefore?.uptime == 60)
        phone.reboot(openAt: 500)
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.vault.biometryBefore?.uptime == 500)
        phone.clock.pass(9_000)
        #expect(try phone.face() == bytes(rk))
        phone.reboot(openAt: 700)
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.store.raw("rk.bio.antes") == nil && phone.faceIsHybrid && phone.failures("bio") == 0)
    }

    @Test("O mesmo na guarda do rk.and, nas tres politicas; depois do reinicio tarde, a recusa de trocar o PIN diz para abrir o app logo depois de reiniciar",
          arguments: Policy.allCases)
    func reinicioTardeNaGuardaDoSuperSecurity(policy: Policy) throws {
        let (phone, rk) = try Phone.inSuperSecurity(policy)
        defer { rk.wipe() }
        phone.reboot(openAt: 60)
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "hibrido +antes" && phone.vault.hardenedBefore?.late == false)
        #expect(phone.vault.hardenedSettling && !phone.vault.hardenedSettlingLate)
        #expect(throws: RootKeyVault.Failure.hardenedSettling(openSoonAfterRestart: false)) {
            try phone.vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure(otherPIN), reason: "trocar", confirmReason: "conferir")
        }
        phone.reboot(openAt: 300)
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "hibrido +antes" && phone.vault.hardenedBefore?.late == true)
        #expect(phone.vault.hardenedSettling && phone.vault.hardenedSettlingLate)
        #expect(throws: RootKeyVault.Failure.hardenedSettling(openSoonAfterRestart: true)) {
            try phone.vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure(otherPIN), reason: "trocar", confirmReason: "conferir")
        }
        phone.clock.pass(40_000)
        #expect(try phone.openHardened() == bytes(rk))
        phone.reboot(openAt: 200)
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "hibrido" && phone.failures("and") == 0)
        #expect(!phone.vault.hardenedSettling && !phone.vault.hardenedSettlingLate)
        try phone.vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure(otherPIN), reason: "trocar", confirmReason: "conferir")
        #expect(try phone.openHardened(otherPIN) == bytes(rk))
    }

    @Test("A marca da criacao que nao sai quando a guarda do rk.and e desfeita: um valor invalido vai por cima, e mesmo com a marca de volta a falha definitiva neste build segura; nada hibrido novo nasce")
    func criacaoDesmentidaComOApagarFalhando() throws {
        let (phone, rk) = try Phone.inSuperSecurity(.continue)
        defer { rk.wipe() }
        phone.reboot()
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "hibrido +antes")
        // A criacao "provada" nesta versao (por outro registro), e o chaveiro que nao deixa apagar a marca.
        phone.proveCreation()
        #expect(phone.vault.postQuantumCreationProven(.usage))
        phone.store.failDeleting = ["pq.criacao"]
        phone.kem.rebootRefusingStoredKeys()
        phone.reboot()
        #expect(try phone.openHardened() == bytes(rk))
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "antes" && phone.failures("and") == UInt8.max)
        #expect(phone.store.raw("pq.criacao") == Data([0]) && !phone.vault.postQuantumCreationProven(.usage))
        // A segunda barreira: a marca valida de volta (como se nem o valor invalido tivesse sido gravado) nao vale neste build.
        phone.store.failDeleting = []
        try phone.store.update(Data(phone.system.utf8), account: "pq.criacao")
        #expect(!phone.vault.postQuantumCreationProven(.usage))
        let created = phone.kem.created.count
        try phone.vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure(otherPIN), reason: "trocar", confirmReason: "conferir")
        try phone.vault.setHardenedFaceChange(.wait, pin: secure(otherPIN), reason: "mudar", confirmReason: "conferir", check: { _ in })
        #expect(phone.hardened == "antes" && phone.kem.created.count == created)
        phone.reboot()
        #expect(try phone.openHardened(otherPIN) == bytes(rk))
        #expect(phone.hardened == "antes" && phone.kem.created.count == created)
    }

    @Test("O rk.bio.novo preparado numa versao do sistema nao e promovido na seguinte: sai sem contar falha, o proximo PIN prepara outro, e a criacao so fica provada para a versao em que a chave nasceu")
    func preparoDeOutraVersaoNaoEPromovido() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        // O rosto ja foi hibrido neste aparelho (a marca diz), e o rk.bio de agora esta no formato de antes: o formato novo esta
        // liberado em qualquer versao, e o PIN prepara o rk.bio.novo.
        try phone.store.add(Data([1, 1]), account: "pq.provado.bio", protection: .standard, context: nil)
        phone.proveCreation()
        try phone.store.delete("pq.criacao.bio")
        phone.restart()
        #expect(try phone.unlock() == bytes(rk))
        let staged = try #require(phone.store.raw("rk.bio.novo"))
        #expect(HybridWrap.isHybrid(staged) && phone.store.raw("rk.bio.novo.versao") == Data("Versao 26.1".utf8))
        // O iOS e atualizado antes do rosto que conferiria o preparo.
        phone.system = "Versao 26.2"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.store.raw("rk.bio.novo") == staged)
        #expect(try phone.face() == bytes(rk))
        #expect(!phone.faceIsHybrid && phone.store.raw("rk.bio.novo") == nil && phone.store.raw("rk.bio.antes") == nil)
        #expect(phone.failures("bio") == 0)
        // O PIN seguinte prepara outro, nascido na 26.2; o rosto o promove com o de antes guardado; o reinicio seguinte prova a
        // criacao NA 26.2.
        #expect(try phone.unlock() == bytes(rk))
        #expect(phone.store.raw("rk.bio.novo") != staged && phone.store.raw("rk.bio.novo.versao") == Data("Versao 26.2".utf8))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.faceIsHybrid && phone.vault.biometryBefore?.born == Data("Versao 26.2".utf8))
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.store.raw("rk.bio.antes") == nil && phone.store.raw("pq.criacao.bio") == Data("Versao 26.2".utf8))
    }

    @Test("O rk.bio de antes gravado no layout da terceira revisao (versao 1): o rosto abre por ele, o carimbo o regrava no layout novo, e o reinicio seguinte o tira")
    func rostoDeAntesNoLayoutAntigo() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        let before = try #require(phone.vault.biometryBefore)
        let legacy = Data([1]) + Data(before.boot) + Data(before.uptime.bitPattern.bigEndianByteArray) + before.blob
        try phone.store.update(legacy, account: "rk.bio.antes")
        #expect(phone.vault.biometryBefore?.blob == before.blob && phone.vault.biometryBefore?.born.isEmpty == true)
        #expect(try phone.face() == bytes(rk))
        #expect(phone.store.raw("rk.bio.antes")?.first == 2)
        try phone.store.update(legacy, account: "rk.bio.antes")
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.store.raw("rk.bio.antes") == nil && phone.faceIsHybrid && phone.failures("bio") == 0)
    }

    @Test("Depois de atualizar o iOS, o canario prova a criacao na versao nova sem regredir nada: plantado no primeiro destravar, aberto no reinicio seguinte, e a troca de PIN volta a sair hibrida direto")
    func canarioProvaACriacaoDepoisDeAtualizar() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        for _ in 0..<3 { #expect(try phone.rebootAndUnlock() == bytes(rk)) }
        #expect(phone.slots == migrated && phone.vault.postQuantumCreationProven(.usage) && phone.store.raw("pq.canario") == nil)
        phone.system = "Versao 26.2"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        // Nada regride; a criacao na 26.2 ainda nao tem prova, e o canario dela nasceu.
        #expect(phone.slots == migrated && !phone.vault.postQuantumCreationProven(.usage) && phone.store.raw("pq.canario") != nil)
        #expect(!phone.vault.postQuantumStalled)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.vault.postQuantumCreationProven(.usage) && phone.store.raw("pq.canario") == nil)
        #expect(phone.store.raw("pq.criacao") == Data("Versao 26.2".utf8) && phone.slots == migrated)
        try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        #expect(phone.slots == migrated)
        // O canario da versao nova que o chip, respondendo, nao reabre: a criacao nao e provada, e nada do que abre e tocado.
        phone.system = "Versao 26.3"
        let opened = try phone.vault.unlock(pin: secure(otherPIN), opensApp: true)
        opened.wipe()
        phone.reboot()
        let planted = try phone.vault.unlock(pin: secure(otherPIN), opensApp: true)
        planted.wipe()
        #expect(phone.store.raw("pq.canario") != nil)
        phone.kem.refuseKeys(createdFrom: phone.kem.created.count - 1)
        phone.reboot()
        let again = try phone.vault.unlock(pin: secure(otherPIN), opensApp: true)
        #expect(bytes(again) == bytes(rk))
        again.wipe()
        #expect(!phone.vault.postQuantumCreationProven(.usage) && phone.slots == migrated && phone.failures("canario") == 1)
    }

    @Test("A guarda do rk.and pelo rosto antes do PIN e pela calculadora: queda em cada gravacao da migracao, da confirmacao e de desfazer, e os dois caminhos sempre abrem a mesma RK",
          arguments: [false, true])
    func quedasDoRkAndPelosOutrosCaminhos(broken: Bool) throws {
        let (phone, rk) = try Phone.inSuperSecurity(.wait, calculator: true)
        defer { rk.wipe() }
        func twoSteps() throws -> [UInt8] {
            let pass = try phone.vault.hardenedFace(reason: "abrir", use: .openApp)
            let opened = try phone.vault.unlockHardened(pin: secure(pin), face: pass, use: .openApp, upgradeReason: "reforcar")
            defer { opened.wipe() }
            return bytes(opened)
        }
        func equals() throws -> [UInt8] {
            let opened = try phone.vault.unlockFromCalculator(pin: secure(pin), reason: "=")
            defer { opened.wipe() }
            return bytes(opened)
        }
        phone.reboot()
        var crashes: [(MemoryStore.Snapshot, SoftwareWrapper.Snapshot)] = [(phone.store.snapshot(), phone.wrapper.snapshot())]
        let capture = { crashes.append((phone.store.snapshot(), phone.wrapper.snapshot())) }
        phone.store.onMutation = capture
        phone.wrapper.onMutation = capture
        #expect(try twoSteps() == bytes(rk))
        #expect(phone.hardened == "hibrido +antes")
        if broken { phone.kem.rebootRefusingStoredKeys() }
        phone.reboot()
        #expect(try equals() == bytes(rk))
        #expect(try twoSteps() == bytes(rk))
        #expect(try equals() == bytes(rk))
        phone.store.onMutation = nil
        phone.wrapper.onMutation = nil
        #expect(phone.hardened == (broken ? "antes" : "hibrido") && crashes.count > 12)

        for (index, crash) in crashes.enumerated() {
            phone.store.restore(crash.0)
            phone.wrapper.restore(crash.1)
            phone.restart()
            do {
                #expect(try twoSteps() == bytes(rk), "queda \(index)")
                #expect(try equals() == bytes(rk), "queda \(index)")
                #expect(try twoSteps() == bytes(rk), "queda \(index)")
                phone.reboot()
                #expect(try equals() == bytes(rk), "queda \(index)")
                #expect(try twoSteps() == bytes(rk), "queda \(index)")
                // (Nas quedas de antes de o canario provar, a migracao so comeca no reinicio acima: mais um a termina.)
                phone.reboot()
                #expect(try twoSteps() == bytes(rk), "queda \(index)")
                #expect(try equals() == bytes(rk), "queda \(index)")
            } catch {
                Issue.record("queda \(index): nao abriu (\(error))")
                continue
            }
            #expect(phone.store.raw("rk.and.antes") == nil, "queda \(index)")
            #expect(phone.vault.failureCount() == 0, "queda \(index)")
        }
    }
}

@Suite("Cofre pos-quantico: o interruptor da migracao")
struct MigrationSwitchTests {
    /// Um iPhone com o iOS 26 e o interruptor desligado.
    private func off() -> Phone {
        let phone = Phone()
        phone.restartHook = { vault in
            vault.hardenedDomainState = { ownerFace }
            vault.postQuantumMigrationEnabled = false
        }
        phone.restart()
        return phone
    }

    @Test("O interruptor ligado por padrao")
    func padrao() {
        #expect(RootKeyVault.PostQuantumMigration.enabled)
        #expect(Phone().vault.postQuantumMigrationEnabled)
    }

    @Test("Com o interruptor desligado, um cofre no formato de antes atravessa abrir, reiniciar, trocar o PIN, o Face ID, o modo calculadora e o Super Security (nas tres politicas) sem criar nada pos-quantico: zero chaves ML-KEM, zero aberturas, nenhum item novo")
    func desligadoNaoCriaNada() throws {
        let phone = off()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        for _ in 0..<3 {
            #expect(try phone.rebootAndUnlock() == bytes(rk))
            #expect(try phone.face() == bytes(rk))
            let both = try phone.vault.unlockWithPINAndBiometry(pin: secure(pin), reason: "ver")
            both.wipe()
            #expect(try phone.unlock() == bytes(rk))
            let upgraded = try phone.vault.unlockWithBiometry(reason: "abrir", upgradeReason: "reforcar", opensApp: true)
            upgraded.wipe()
        }
        try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        try phone.vault.changePIN(rk: rk, newPIN: secure(pin))
        try phone.vault.disableBiometry(pin: secure(pin), reason: "desligar")
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        try phone.vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        let calc = try phone.vault.unlockFromCalculator(pin: secure(pin), reason: "=")
        calc.wipe()
        try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .continue, check: { _ in })
        for policy in [Policy.wait, .lock, .continue] {
            phone.reboot()
            #expect(try phone.openHardened() == bytes(rk))
            let pass = try phone.vault.hardenedFace(reason: "abrir", use: .openApp)
            let two = try phone.vault.unlockHardened(pin: secure(pin), face: pass, use: .openApp, upgradeReason: "reforcar")
            two.wipe()
            let equals = try phone.vault.unlockFromCalculator(pin: secure(pin), reason: "=")
            equals.wipe()
            try phone.vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure(otherPIN), reason: "trocar", confirmReason: "conferir")
            try phone.vault.changeHardenedPIN(currentPIN: secure(otherPIN), newPIN: secure(pin), reason: "trocar", confirmReason: "conferir")
            try phone.vault.setHardenedFaceChange(policy, pin: secure(pin), reason: "mudar", confirmReason: "conferir", check: { _ in })
        }
        #expect(try phone.vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar"))
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        // Nada pos-quantico: nenhuma chave ML-KEM criada, nenhuma aberta, nenhum item `pq.*`, nenhum registro guardado.
        #expect(phone.kem.created.isEmpty && phone.kem.decapsulations == 0)
        #expect(try phone.store.accounts(prefix: "pq.") == [])
        for account in ["rk.pin.novo", "rk.bio.novo", "rk.bio.novo.versao", "rk.bio.antes", "rk.and.antes", "rk.and"] { #expect(phone.store.raw(account) == nil, "\(account)") }
        #expect(phone.slots == onlyBefore && !phone.faceIsHybrid && !phone.vault.postQuantumStalled)
        #expect(phone.store.raw("pin.kdf")?.last == RootKeyVault.SlotFormat.version)
    }

    @Test("Com o interruptor desligado, o cofre que JA e hibrido continua abrindo (PIN, rosto, Super Security), e o que e regravado sai no formato de antes, sem chave nova")
    func desligadoAbreOQueJaEHibrido() throws {
        let phone = Phone()
        phone.restartHook = { vault in vault.hardenedDomainState = { ownerFace } }
        phone.restart()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        for _ in 0..<4 {
            #expect(try phone.rebootAndUnlock() == bytes(rk))
            #expect(try phone.face() == bytes(rk))
            #expect(try phone.unlock() == bytes(rk))
            #expect(try phone.face() == bytes(rk))
        }
        #expect(phone.slots == migrated && phone.faceIsHybrid)
        // O build com o interruptor desligado, instalado por cima.
        phone.restartHook = { vault in
            vault.hardenedDomainState = { ownerFace }
            vault.postQuantumMigrationEnabled = false
        }
        let created = phone.kem.created.count
        for _ in 0..<2 {
            #expect(try phone.rebootAndUnlock() == bytes(rk))
            #expect(try phone.face() == bytes(rk))
        }
        #expect(phone.slots == migrated && phone.faceIsHybrid && phone.kem.created.count == created)
        try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        #expect(phone.hardened == "antes")
        phone.reboot()
        #expect(try phone.openHardened() == bytes(rk))
        #expect(try phone.vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar"))
        try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        #expect(phone.slots == onlyBefore && !phone.faceIsHybrid && phone.kem.created.count == created)
        phone.reboot()
        let opened = try phone.vault.unlock(pin: secure(otherPIN), opensApp: true)
        #expect(bytes(opened) == bytes(rk))
        opened.wipe()
        #expect(phone.slots == onlyBefore && phone.kem.created.count == created)
    }

    @Test("O interruptor desligado com uma guarda ja de pe (o build de teste com a migracao ligada, e o seguinte sem): a guarda termina sem criar nada, e o PIN e o Super Security seguem abrindo")
    func desligadoComGuardaDePe() throws {
        // A guarda do PIN na primeira volta.
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound)
        phone.restartHook = { vault in vault.postQuantumMigrationEnabled = false }
        let created = phone.kem.created.count
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        // O hibrido provou e o de antes saiu; o principal novo NAO nasce (seria uma chave nova).
        #expect(phone.slots == "- hibrido -" && phone.kem.created.count == created)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == "- hibrido -" && phone.kem.created.count == created)

        // A guarda do rk.and.
        let (other, key) = try Phone.guarded(.continue)
        defer { key.wipe() }
        other.restartHook = { vault in
            vault.hardenedDomainState = { ownerFace }
            vault.postQuantumMigrationEnabled = false
        }
        let before = other.kem.created.count
        other.reboot()
        #expect(try other.openHardened() == bytes(key))
        #expect(other.hardened == "hibrido" && other.kem.created.count == before)
        try other.vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure(otherPIN), reason: "trocar", confirmReason: "conferir")
        #expect(other.hardened == "antes" && other.kem.created.count == before)
        other.reboot()
        #expect(try other.openHardened(otherPIN) == bytes(key))
    }
}

// MARK: - A sexta revisao (08/12/2026)

@Suite("Cofre pos-quantico: a sexta revisao (a guarda parada nunca prende a troca de PIN, o chip calado para sempre no Super Security, a chave do registro novo que some)")
struct SixthReviewTests {
    /// O cofre so no pendente hibrido que provou, com a guarda parada: pelo teto comum (tres falhas sem a 255: a chave do
    /// principal novo que sumiu) ou pela falha definitiva (a 255: o principal novo que nao reabre).
    private func stopped(definitive: Bool) throws -> (Phone, SecureBytes) {
        let phone = Phone()
        phone.restartHook = { vault in vault.hardenedDomainState = { ownerFace } }
        phone.restart()
        let rk = try phone.vault.setUp(pin: secure(pin))
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == secondRound)
        if definitive {
            phone.kem.refuseKeys(createdFrom: phone.kem.created.count - 1)
            phone.reboot()
            #expect(try phone.unlock() == bytes(rk))
            #expect(try phone.unlock() == bytes(rk))
            #expect(phone.failures("pin") == UInt8.max)
        } else {
            phone.wrapper.deleteKey(.pin)
            for _ in 0..<3 { #expect(try phone.unlock() == bytes(rk)) }
            #expect(phone.failures("pin") == 3 && phone.failures("canario") == 0)
        }
        #expect(phone.slots == "- hibrido -")
        return (phone, rk)
    }

    @Test("Com a guarda parada (pela 255 ou so pelo teto comum), trocar o PIN nunca e recusado: sai no formato de antes, sem chave nova, e o PIN antigo nao abre mais",
          arguments: [true, false])
    func guardaParadaNaoPrendeATrocaDePIN(definitive: Bool) throws {
        let (phone, rk) = try stopped(definitive: definitive)
        defer { rk.wipe() }
        #expect(phone.vault.postQuantumStalled && !phone.vault.postQuantumHeldBack && !phone.vault.postQuantumCreationProven(.usage))
        let created = phone.kem.created.count
        try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        #expect(phone.slots == onlyBefore && phone.kem.created.count == created)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.unlock(pin: secure(pin)) }
        phone.reboot()
        let opened = try phone.vault.unlock(pin: secure(otherPIN), opensApp: true)
        #expect(bytes(opened) == bytes(rk))
        opened.wipe()
        #expect(phone.slots == onlyBefore && phone.kem.created.count == created)
    }

    @Test("Com a guarda parada, ligar o Super Security tambem nao e recusado, nesta versao do sistema e na seguinte com o mesmo build: o rk.and nasce no formato de antes",
          arguments: [true, false])
    func guardaParadaNaoPrendeOSuperSecurity(definitive: Bool) throws {
        let (phone, rk) = try stopped(definitive: definitive)
        defer { rk.wipe() }
        // Uma versao nova do sistema com o mesmo build do app: o teto comum recomeca (a promocao tenta de novo, com a guarda);
        // a falha definitiva continua segurando.
        phone.system = "Versao 26.3"
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == (definitive ? "- hibrido -" : secondRound))
        #expect(!phone.vault.postQuantumHeldBack)
        // (A classe do rosto e outra: o Face ID desta abertura pode plantar o canario dela. Da classe do PIN e do rk.and, nada.)
        let created = phone.kem.created.filter { $0 != .biometry }.count
        try phone.vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        #expect(phone.vault.securityMode == .hardened && phone.hardened == "antes")
        #expect(phone.kem.created.filter { $0 != .biometry }.count == created)
        phone.reboot()
        #expect(try phone.openHardened(use: .operation) == bytes(rk))
    }

    @Test("Super Security com o de antes guardado e a ML-KEM sem responder para sempre: nos dois primeiros boots abre pelo de antes sem mudar nada; no terceiro, volta ao de antes, e trocar o PIN, a politica e desligar deixam de estar recusados",
          arguments: Policy.allCases)
    func chipCaladoParaSempreNoSuperSecurity(policy: Policy) throws {
        let (phone, rk) = try Phone.guarded(policy)
        defer { rk.wipe() }
        let old = try #require(phone.vault.hardenedBefore?.record)
        phone.kem.failDecapsulating = true
        for boot in 1...2 {
            phone.reboot()
            let faces = phone.wrapper.faces
            #expect(try phone.openHardened() == bytes(rk))
            #expect(phone.wrapper.faces == faces + 2 && phone.hardened == "hibrido +antes")
            #expect(phone.store.raw("pq.passageiro")?.first == UInt8(boot) && phone.failures("and") == 0)
            #expect(throws: RootKeyVault.Failure.self) {
                try phone.vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure(otherPIN), reason: "trocar", confirmReason: "conferir")
            }
        }
        phone.reboot()
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "antes" && phone.store.raw("rk.and") == old && phone.failures("and") == UInt8.max)
        #expect(!phone.vault.hardenedSettling)
        let faces = phone.wrapper.faces
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.wrapper.faces == faces + 1)
        try phone.vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure(otherPIN), reason: "trocar", confirmReason: "conferir")
        #expect(phone.hardened == "antes")
        phone.reboot()
        #expect(try phone.openHardened(otherPIN) == bytes(rk))
    }

    @Test("A queda em cada gravacao da volta ao de antes, com o chip calado no terceiro boot e com o interruptor desligado: PIN e rosto sempre abrem, e o cofre termina no registro de antes",
          arguments: [false, true])
    func quedaNaVoltaSemSonda(switchedOff: Bool) throws {
        let (phone, rk) = try Phone.guarded(.wait)
        defer { rk.wipe() }
        let old = try #require(phone.vault.hardenedBefore?.record)
        let created = phone.kem.created.count
        if switchedOff {
            phone.restartHook = { vault in
                vault.hardenedDomainState = { ownerFace }
                vault.postQuantumMigrationEnabled = false
            }
            phone.kem.rebootRefusingStoredKeys()
        } else {
            phone.kem.failDecapsulating = true
            for _ in 0..<2 {
                phone.reboot()
                #expect(try phone.openHardened() == bytes(rk))
            }
        }
        phone.reboot()
        var crashes: [(MemoryStore.Snapshot, SoftwareWrapper.Snapshot)] = [(phone.store.snapshot(), phone.wrapper.snapshot())]
        let capture = { crashes.append((phone.store.snapshot(), phone.wrapper.snapshot())) }
        phone.store.onMutation = capture
        phone.wrapper.onMutation = capture
        // A volta e na primeira abertura em que o de antes abre.
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.hardened == "antes" && phone.store.raw("rk.and") == old)
        #expect(try phone.openHardened() == bytes(rk))
        phone.store.onMutation = nil
        phone.wrapper.onMutation = nil
        #expect(crashes.count > 5)
        // Com o interruptor desligado, nenhuma chave nova (nem a da sonda).
        if switchedOff { #expect(phone.kem.created.count == created) }

        for (index, crash) in crashes.enumerated() {
            phone.store.restore(crash.0)
            phone.wrapper.restore(crash.1)
            phone.restart()
            do {
                for _ in 0..<2 { #expect(try phone.openHardened() == bytes(rk), "queda \(index)") }
                phone.reboot()
                #expect(try phone.openHardened() == bytes(rk), "queda \(index)")
            } catch {
                Issue.record("queda \(index): nao abriu (\(error))")
                continue
            }
            #expect(phone.hardened == "antes" && phone.store.raw("rk.and") == old, "queda \(index)")
            #expect(phone.wrapper.hasKey(.hardenedPINA) != phone.wrapper.hasKey(.hardenedPINB), "queda \(index)")
        }
        if switchedOff { #expect(phone.kem.created.count == created) }
    }

    @Test("A chave do PIN do registro novo que some, com o de antes inteiro: a abertura segue pelo de antes e volta a ele, sem cofre perdido nem oferta de apagar; com as duas chaves fora, perdido",
          arguments: Policy.allCases)
    func chaveDoRegistroNovoSumida(policy: Policy) throws {
        let (phone, rk) = try Phone.guarded(policy)
        defer { rk.wipe() }
        let old = try #require(phone.vault.hardenedBefore?.record)
        let candidateKey = try phone.vault.readHardened().header.pinKey
        phone.wrapper.deleteKey(candidateKey)
        #expect(!phone.vault.hardenedVaultLost)
        // O PIN errado conta uma vez e nada muda.
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.openHardened(wrongPIN) }
        #expect(phone.vault.failureCount() == 1 && phone.hardened == "hibrido +antes")
        let faces = phone.wrapper.faces
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.wrapper.faces == faces + 1)
        #expect(phone.hardened == "antes" && phone.store.raw("rk.and") == old && phone.failures("and") == UInt8.max)
        phone.reboot()
        #expect(try phone.openHardened() == bytes(rk))
        // O rosto antes do PIN, pelo mesmo caminho.
        let (other, key) = try Phone.guarded(policy)
        defer { key.wipe() }
        other.wrapper.deleteKey(try other.vault.readHardened().header.pinKey)
        let pass = try other.vault.hardenedFace(reason: "abrir", use: .openApp)
        let opened = try other.vault.unlockHardened(pin: secure(pin), face: pass, use: .openApp, upgradeReason: "reforcar")
        #expect(bytes(opened) == bytes(key) && other.hardened == "antes")
        opened.wipe()
        // As duas geracoes da chave fora: ai sim, perdido.
        let (lost, gone) = try Phone.guarded(policy)
        defer { gone.wipe() }
        lost.wrapper.deleteKey(.hardenedPINA)
        lost.wrapper.deleteKey(.hardenedPINB)
        #expect(lost.vault.hardenedVaultLost)
        #expect(throws: RootKeyVault.Failure.hardenedSlotLost) { try lost.openHardened() }
    }

    @Test("As marcas gravadas com o texto da versao do sistema (builds de antes) valem como de outra versao: nao provam nada, a guarda de pe termina do mesmo jeito, e o canario prova de novo, em numeros")
    func marcasEmTextoSaoDeOutraVersao() throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == firstRound && phone.store.raw("pq.provado") == Data([1, 0]) + Data("Versao 26.1".utf8))
        // O build seguinte le a versao em numeros.
        phone.restartHook = { vault in vault.numericVersionOverride = "26.1 23B85" }
        phone.restart()
        #expect(!phone.vault.postQuantumProven(.usage))
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        // A guarda nao depende de versao: o hibrido reabriu, e a segunda volta comecou. A marca da criacao em texto continua
        // gravada e nao vale (nao prova), e o canario desta versao nasce para prova-la.
        #expect(phone.slots == secondRound && phone.store.raw("pq.criacao") == Data("Versao 26.1".utf8))
        #expect(!phone.vault.postQuantumCreationProven(.usage) && phone.store.raw("pq.canario") != nil)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == migrated && phone.store.raw("pq.criacao") == Data("26.1 23B85".utf8))
        #expect(phone.store.raw("pq.provado")?.dropFirst(2) == Data("26.1 23B85".utf8) && !phone.vault.postQuantumStalled)
    }
}

@Suite("Cofre pos-quantico: o interruptor desligado com as guardas de pe")
struct MigrationSwitchGuardTests {
    private func switchOff(_ phone: Phone) {
        phone.restartHook = { vault in
            vault.hardenedDomainState = { ownerFace }
            vault.postQuantumMigrationEnabled = false
        }
    }

    @Test("Com o rk.bio de antes guardado: o hibrido que reabre fica e o de antes sai; o que nao reabre volta ao de antes; em nenhum caso nasce chave nova",
          arguments: [false, true])
    func comORostoDeAntesGuardado(broken: Bool) throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        let classic = phone.store.raw("rk.bio")
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.faceIsHybrid && phone.store.raw("rk.bio.antes") != nil)
        switchOff(phone)
        let created = phone.kem.created.count
        if broken { phone.kem.rebootRefusingStoredKeys() }
        phone.reboot()
        // (Com as chaves recusadas, o slot novo do PIN tambem nao abre: o PIN abre pelo de antes, e a guarda dele se desfaz.)
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.store.raw("rk.bio.antes") == nil && phone.faceIsHybrid == !broken)
        if broken { #expect(phone.store.raw("rk.bio") == classic && phone.slots == onlyBefore) }
        #expect(try phone.unlock() == bytes(rk))
        #expect(try phone.face() == bytes(rk))
        #expect(phone.store.raw("rk.bio.novo") == nil && phone.kem.created.count == created)
    }

    @Test("Com a segunda volta do PIN de pe: o principal novo que reabre fica e o pendente sai; o que nao reabre sai na primeira abertura, sem sonda e sem esperar a segunda falha; nenhuma chave nova",
          arguments: [false, true])
    func comASegundaVoltaDoPIN(broken: Bool) throws {
        let phone = Phone()
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == secondRound)
        switchOff(phone)
        let created = phone.kem.created.count
        if broken { phone.kem.refuseKeys(createdFrom: created - 1) }
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == (broken ? "- hibrido -" : migrated))
        #expect(phone.vault.failureCount() == 0 && phone.kem.created.count == created)
        // O PIN errado conta uma vez, como sempre.
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.unlock(pin: secure(wrongPIN)) }
        #expect(phone.vault.failureCount() == 1)
        #expect(try phone.rebootAndUnlock() == bytes(rk))
        #expect(phone.slots == (broken ? "- hibrido -" : migrated) && phone.kem.created.count == created)
        // Trocar o PIN: no formato de antes, sem chave nova, e o antigo nao abre.
        try phone.vault.changePIN(rk: rk, newPIN: secure(otherPIN))
        #expect(phone.slots == onlyBefore && phone.kem.created.count == created)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.unlock(pin: secure(pin)) }
    }

    @Test("Com a guarda do rk.and de pe e o registro novo sem reabrir: volta ao de antes na primeira abertura em que o de antes abre, nas tres politicas, sem chave nova",
          arguments: Policy.allCases)
    func comAGuardaDoSuperSecurityQueFalha(policy: Policy) throws {
        let (phone, rk) = try Phone.guarded(policy)
        defer { rk.wipe() }
        let old = try #require(phone.vault.hardenedBefore?.record)
        switchOff(phone)
        let created = phone.kem.created.count
        phone.kem.rebootRefusingStoredKeys()
        phone.reboot()
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.openHardened(wrongPIN) }
        #expect(phone.hardened == "hibrido +antes" && phone.vault.failureCount() == 1)
        let faces = phone.wrapper.faces
        #expect(try phone.openHardened() == bytes(rk))
        #expect(phone.wrapper.faces == faces + 2)
        #expect(phone.hardened == "antes" && phone.store.raw("rk.and") == old && phone.kem.created.count == created)
        try phone.vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure(otherPIN), reason: "trocar", confirmReason: "conferir")
        phone.reboot()
        #expect(try phone.openHardened(otherPIN) == bytes(rk))
        #expect(phone.hardened == "antes" && phone.kem.created.count == created)
    }
}

@Suite("Face ID e apagar depois de erros: uma secao so, sob a trava do cofre")
struct BiometryUnderLockTests {
    @Test("Ligar o Face ID pelo PIN: o PIN errado conta e nada liga; o certo liga e confere")
    func ligarPeloPIN() throws {
        let phone = Phone(needsProof: false)
        phone.wrapper.postQuantum = nil
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try phone.vault.enableBiometry(pin: secure(wrongPIN), reason: "ligar") }
        #expect(phone.vault.failureCount() == 1 && !phone.vault.isBiometryEnabled)
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        #expect(phone.vault.failureCount() == 0 && phone.vault.isBiometryEnabled)
        #expect(try phone.face() == bytes(rk))
        // O rosto recusado na conferencia: nada fica ligado.
        try phone.vault.disableBiometry(pin: secure(pin), reason: "desligar")
        phone.wrapper.refuseBiometry = true
        #expect(throws: RootKeyVault.Failure.cancelled) { try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar") }
        #expect(!phone.vault.isBiometryEnabled)
    }

    @Test("Com o Face ID na tela, mudar o apagar depois de erros e desligar o Face ID esperam a trava do cofre")
    func esperamATrava() async throws {
        let phone = Phone(needsProof: false)
        phone.wrapper.postQuantum = nil
        let rk = try phone.vault.setUp(pin: secure(pin))
        defer { rk.wipe() }
        try phone.vault.enableBiometry(pin: secure(pin), reason: "ligar")
        let vault = phone.vault
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        phone.wrapper.duringFace = {
            entered.signal()
            release.wait()
        }
        let opened = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = try? vault.unlockWithBiometry(reason: "abrir")
            opened.signal()
        }
        _ = await waitOffPool(entered)
        // O cofre esta no meio de uma abertura (o rosto na tela): a troca do limite fica esperando.
        let changed = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? vault.setWipeAfterErrors(10)
            changed.signal()
        }
        #expect(await waitOffPool(changed, timeout: .now() + 0.3) == .timedOut)
        #expect(vault.wipeThreshold == nil)
        phone.wrapper.duringFace = nil
        release.signal()
        _ = await waitOffPool(opened)
        _ = await waitOffPool(changed)
        #expect(vault.wipeThreshold == 10)
    }
}
