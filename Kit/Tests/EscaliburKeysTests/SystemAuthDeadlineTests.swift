#if canImport(LocalAuthentication)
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

/// O servico de autenticacao do sistema que nao responde (08/12/2026): as fontes de producao do estado da biometria tem prazo
/// (`SystemAuthDeadline`), e sem resposta o cofre segue com o "nao se sabe" de cada uma. Aqui a fonte e uma que nunca
/// responde, com a resposta que faria estrago se um dia chegasse (rosto sumido, cadastro trocado).
@Suite("Servico de autenticacao mudo: prazo na consulta de biometria")
struct SystemAuthDeadlineTests {
    func bytes(_ secret: SecureBytes) -> [UInt8] { secret.withUnsafeBytes { Array($0) } }

    /// Uma pergunta que fica presa ate `release`, e conta quantas vezes saiu.
    final class Mute: @unchecked Sendable {
        let deadline = SystemAuthDeadline(seconds: 0.2)
        let release = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var count = 0
        var asked: Int { lock.lock(); defer { lock.unlock() }; return count }

        func read<Value: Sendable>(unknown: Value, late: Value) -> Value {
            deadline.read(unknown: unknown) {
                self.lock.lock(); self.count += 1; self.lock.unlock()
                self.release.wait()
                return late
            }
        }

        /// As quatro fontes do cofre presas, cada uma com o "nao se sabe" de producao.
        func silence(_ vault: RootKeyVault) {
            vault.biometryAvailability = { self.read(unknown: .available, late: .gone) }
            vault.hardenedBiometryStatus = { self.read(unknown: .ready, late: .notEnrolled) }
            vault.hardenedDomainState = { self.read(unknown: Data?.none, late: Data([9, 9, 9])) }
            vault.biometryDomainSource = { self.read(unknown: Data?.none, late: Data([9, 9, 9])) }
            // Como em producao: "o servico nao respondeu" e a marca do proprio prazo.
            vault.authServiceSilent = { self.deadline.isWaitingOnService }
        }

        /// O servico volta: a pergunta presa responde e a marca de mudo sai.
        func wake() {
            for _ in 0..<max(asked, 1) { release.signal() }
            let limit = Date().addingTimeInterval(5)
            while deadline.isWaitingOnService, Date() < limit { usleep(5_000) }
        }
    }

    func makeNormal() throws -> (RootKeyVault, MemoryStore, [UInt8]) {
        let store = MemoryStore()
        let vault = RootKeyVault(store: store, wrapper: SoftwareWrapper(), pinParameters: fastKDF)
        vault.biometryAvailability = { .available }
        vault.hardenedBiometryStatus = { .ready }
        vault.hardenedDomainState = { ownerFace }
        vault.biometryDomainSource = { ownerFace }
        let rk = try vault.setUp(pin: secure(pin))
        try vault.enableBiometry(rk: rk)
        return (vault, store, bytes(rk))
    }

    @Test("A pergunta que responde devolve a resposta; a que nao responde, o nao se sabe, no prazo; e as seguintes nem saem")
    func deadline() {
        let mute = Mute()
        #expect(mute.deadline.read(unknown: 0) { 7 } == 7)
        #expect(!mute.deadline.isWaitingOnService)

        let start = Date()
        #expect(mute.read(unknown: "nao sei", late: "tarde") == "nao sei")
        #expect(Date().timeIntervalSince(start) >= 0.2)
        #expect(mute.deadline.isWaitingOnService)
        // Com uma pergunta vencida sem voltar, as seguintes respondem na hora, sem outra thread presa.
        let again = Date()
        for _ in 0..<20 { #expect(mute.read(unknown: "nao sei", late: "tarde") == "nao sei") }
        #expect(mute.deadline.read(unknown: 0) { 7 } == 0)
        #expect(Date().timeIntervalSince(again) < 0.2)
        #expect(mute.asked == 1)

        // O servico voltou: a resposta atrasada nao vai para ninguem, e a proxima pergunta e respondida de verdade.
        mute.wake()
        #expect(!mute.deadline.isWaitingOnService)
        #expect(mute.deadline.read(unknown: 0) { 7 } == 7)
    }

    @Test("Modo normal com as fontes mudas: o PIN abre, o PIN com o rosto abre, e nada e contado, apagado nem derrubado")
    func normalModeKeepsOpening() throws {
        let (vault, store, rk) = try makeNormal()
        let mute = Mute()
        mute.silence(vault)
        defer { mute.wake() }

        let start = Date()
        #expect(bytes(try vault.unlock(pin: secure(pin))) == rk)
        // Sem resposta, "nao se sabe se mudou" e "nao mudou": o Face ID nao cai.
        #expect(!vault.biometryEnrollmentChanged)
        #expect(!vault.hardenedEnrollmentChanged)
        // O rosto continua sendo decidido por quem abre a chave (aqui o duble do SEP), e abre.
        #expect(bytes(try vault.unlockWithPINAndBiometry(pin: secure(pin), reason: "enviar")) == rk)
        #expect(bytes(try vault.unlockWithBiometry(reason: "abrir")) == rk)
        // A thread presa na pergunta nao segura a trava do cofre: outra thread destrava enquanto ela continua la.
        let other = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var opened: [UInt8]?
        Thread.detachNewThread {
            opened = (try? vault.unlock(pin: secure(pin))).map { $0.withUnsafeBytes { Array($0) } }
            other.signal()
        }
        #expect(other.wait(timeout: .now() + 20) == .success)
        #expect(opened == rk)
        #expect(mute.deadline.isWaitingOnService)
        // Uma pergunta so ficou presa, e so a primeira espera pagou o prazo.
        #expect(mute.asked == 1)
        #expect(Date().timeIntervalSince(start) < 20)

        #expect(vault.failureCount() == 0)
        #expect(vault.isBiometryEnabled)
        #expect(vault.securityMode == .normal)
        #expect(store.raw("rk.pin") != nil)
        // PIN errado continua contando como sempre, e so ele.
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.unlock(pin: secure("482917")) }
        #expect(vault.failureCount() == 1)
    }

    @Test("Super Security com as fontes mudas: PIN e rosto abrem, nada e contado, e o modo continua ligado",
          arguments: [Policy.continue, Policy.lock])
    func hardenedKeepsOpening(policy: Policy) throws {
        let (vault, _, rk) = try makeNormal()
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: policy, check: { _ in })
        let mute = Mute()
        mute.silence(vault)
        defer { mute.wake() }

        #expect(bytes(try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp)) == rk)
        #expect(bytes(try vault.unlockHardened(pin: secure(pin), reason: "enviar", use: .operation)) == rk)
        // Em dois passos (o rosto, e depois o PIN), o cofre compara o hash do cadastro nas duas pontas: sem resposta do servico,
        // dois "nao se sabe" nao sao "o mesmo cadastro". Recusa antes do rosto, com "tente de novo", sem contar nada (quarta
        // revisao de 08/12/2026: antes passava com `nil == nil`).
        #expect(throws: RootKeyVault.Failure.biometryUnavailable) { try vault.hardenedFace(reason: "abrir", use: .openApp) }
        #expect(mute.asked == 1)
        #expect(vault.failureCount() == 0)
        #expect(vault.securityMode == .hardened)
        #expect(vault.hardenedFaceChange == policy)
        #expect(!vault.hardenedEnrollmentChanged)
    }

    @Test("As fontes mudas na hora de ligar o Face ID, o Super Security e o modo calculadora: recusa com tente de novo, nada e gravado; com o servico de volta, liga e abre")
    func enablingWithMuteSources() throws {
        let store = MemoryStore()
        let vault = RootKeyVault(store: store, wrapper: SoftwareWrapper(), pinParameters: fastKDF)
        vault.hardenedDomainState = { ownerFace }
        vault.biometryDomainSource = { ownerFace }
        let rk = try vault.setUp(pin: secure(pin))
        let expected = bytes(rk)
        let mute = Mute()
        mute.silence(vault)
        // Ligar o Face ID sem o hash do cadastro deixaria o slot sem o `bio.estado`: recusa, e nada foi gravado.
        #expect(throws: RootKeyVault.Failure.biometryUnavailable) { try vault.enableBiometry(rk: rk) }
        #expect(store.raw("bio.estado") == nil && store.raw("rk.bio") == nil && !vault.isBiometryEnabled)
        // Uma pergunta so saiu para o servico: as seguintes nem saem enquanto ela nao volta.
        #expect(mute.asked == 1)
        mute.wake()
        vault.biometryAvailability = { .available }
        vault.hardenedBiometryStatus = { .ready }
        vault.hardenedDomainState = { ownerFace }
        vault.biometryDomainSource = { ownerFace }
        try vault.enableBiometry(rk: rk)
        #expect(store.raw("bio.estado") == ownerFace)

        // Ligar o modo calculadora e o Super Security com o servico mudo: recusa antes do PIN e do rosto, sem contar.
        let again = Mute()
        again.silence(vault)
        #expect(throws: RootKeyVault.Failure.biometryUnavailable) { try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar") }
        #expect(throws: RootKeyVault.Failure.hardenedBlocked(.biometryUnavailable)) {
            try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .continue, check: { _ in })
        }
        #expect(vault.securityMode == .normal && store.raw("rk.and") == nil && store.raw("calc.modo") == nil)
        #expect(vault.failureCount() == 0)
        #expect(again.asked == 1)
        // O que ja estava ligado continua abrindo com o servico mudo.
        #expect(bytes(try vault.unlockWithBiometry(reason: "abrir")) == expected)
        again.wake()
        vault.biometryAvailability = { .available }
        vault.hardenedBiometryStatus = { .ready }
        vault.hardenedDomainState = { ownerFace }
        vault.biometryDomainSource = { ownerFace }
        vault.authServiceSilent = { false }
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .continue, check: { _ in })
        #expect(vault.securityMode == .hardened)
        #expect(bytes(try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp)) == expected)
        #expect(vault.failureCount() == 0)
    }

    @Test("Esperar 24 horas com o servico mudo: a vigia sem resposta e o hash sem resposta nao comecam a espera; recusa com tente de novo, sem contar; o hash que o servico respondeu diferente comeca")
    func waitPolicyNeverStartsHoldOnTimeout() throws {
        let (vault, store, rk) = try makeNormal()
        let wrapper = try #require(vault.wrapper as? SoftwareWrapper)
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .wait, check: { _ in })
        #expect(bytes(try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp)) == rk)
        // A vigia nao responde na sessao do rosto (o contexto que nao serve para ela), e o servico esta mudo.
        wrapper.watchUnknown = true
        let mute = Mute()
        mute.silence(vault)
        for use in [RootKeyVault.HardenedUse.openApp, .operation, .openApp] {
            #expect(throws: RootKeyVault.Failure.biometryUnavailable) { _ = try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: use) }
            #expect(store.raw("and.espera") == nil)
        }
        #expect(vault.failureCount() == 0 && vault.hardenedHoldRemaining == 0)
        // A chave da vigia que sumiu (prova de troca de cadastro), com o servico mudo: sem saber para que cadastro, tambem nao
        // comeca espera nenhuma.
        wrapper.watchUnknown = false
        let keys = wrapper.snapshot()
        wrapper.deleteKey(.hardenedBiometry)
        #expect(throws: RootKeyVault.Failure.biometryUnavailable) { _ = try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp) }
        #expect(store.raw("and.espera") == nil)
        wrapper.restore(keys)
        // O servico volta e RESPONDE outro cadastro, com a vigia sem resposta: ai sim, a espera comeca.
        mute.wake()
        wrapper.watchUnknown = true
        vault.authServiceSilent = { false }
        vault.hardenedBiometryStatus = { .ready }
        vault.biometryAvailability = { .available }
        vault.hardenedDomainState = { Data([7, 7, 7]) }
        #expect(bytes(try vault.unlockHardened(pin: secure(pin), reason: "abrir", use: .openApp)) == rk)
        #expect(store.raw("and.espera") != nil && vault.hardenedHoldRemaining > 0)
    }

    @Test("Desligar o Super Security em Continuar normal com o servico mudo: recusa antes de gravar qualquer coisa (nem a marca de Face ID perdido, nem a espera de 24 horas); com o servico de volta, desliga e o Face ID volta sem espera")
    func disablingContinueWithMuteService() throws {
        let (vault, store, rk) = try makeNormal()
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .continue, check: { _ in })
        let mute = Mute()
        mute.silence(vault)
        let before = try #require(store.raw("rk.and"))
        #expect(throws: RootKeyVault.Failure.biometryUnavailable) {
            try vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar")
        }
        #expect(vault.securityMode == .hardened && store.raw("rk.and") == before)
        #expect(store.raw("bio.perdido") == nil && store.raw("bio.espera") == nil && store.raw("rk.pin") == nil)
        #expect(vault.failureCount() == 0)
        mute.wake()
        vault.biometryAvailability = { .available }
        vault.hardenedBiometryStatus = { .ready }
        vault.hardenedDomainState = { ownerFace }
        vault.biometryDomainSource = { ownerFace }
        vault.authServiceSilent = { false }
        #expect(try vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar"))
        #expect(vault.securityMode == .normal && vault.isBiometryEnabled && vault.biometryHoldRemaining == 0)
        #expect(store.raw("bio.perdido") == nil)
        #expect(bytes(try vault.unlock(pin: secure(pin))) == rk)
    }

    /// Uma fonte que muda de resposta a cada leitura, sob trava.
    final class Sequence: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
        func next() -> Int { lock.lock(); defer { lock.unlock() }; calls += 1; return calls }
    }

    @Test("Desligar o Super Security em Continuar normal, com o servico mudo so na leitura da abertura: uma leitura so decide; a segunda, que responde o cadastro gravado, nao deixa gravar a queda do Face ID")
    func disablingContinueReadsOnce() throws {
        let (vault, store, rk) = try makeNormal()
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .continue, check: { _ in })
        // A primeira leitura do hash (a da abertura) nao tem resposta; da segunda em diante o servico responde o cadastro de
        // sempre. Antes: a abertura concluia "nao e o mesmo", a segunda leitura respondia, e o desligar gravava o Face ID perdido.
        let readings = Sequence()
        let silent = Sequence()
        vault.hardenedDomainState = { readings.next() == 1 ? nil : ownerFace }
        vault.authServiceSilent = { silent.next() == 1 }
        #expect(try vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar"))
        #expect(vault.securityMode == .normal && vault.isBiometryEnabled)
        #expect(store.raw("bio.perdido") == nil && store.raw("bio.espera") == nil && vault.biometryHoldRemaining == 0)
        #expect(bytes(try vault.unlock(pin: secure(pin))) == rk)

        // O contrario: a abertura ve o cadastro de sempre, e a leitura do desligar responde OUTRO cadastro. Vale a do desligar:
        // a queda e gravada, e religar comeca a espera.
        let (other, otherStore, _) = try makeNormal()
        try other.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: .continue, check: { _ in })
        let later = Sequence()
        other.hardenedDomainState = { later.next() == 1 ? ownerFace : Data([7, 7, 7]) }
        _ = try other.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar")
        #expect(other.securityMode == .normal && otherStore.raw("bio.espera") != nil)
    }
}
#endif
