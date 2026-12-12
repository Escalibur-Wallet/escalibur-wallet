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
private let wrong = "482917"
private let ownerFace = Data([1, 2, 3])
private let newFace = Data([4, 5, 6])

typealias Refusal = RootKeyVault.CalculatorRefusal

/// O modo calculadora no cofre: o "=" (projeto, parte B), o bilhete do Super Security (adendo,
/// opcao (c)) e os erros que contam e nunca apagam (adendo, politica (ii)).
@Suite("Modo calculadora: o PIN no \"=\" e depois o rosto")
struct CalculatorModeTests {
    func bytes(_ secret: SecureBytes) -> [UInt8] { secret.withUnsafeBytes { Array($0) } }

    func makeNormal(biometry: Bool = true) throws -> (RootKeyVault, MemoryStore, SoftwareWrapper, [UInt8]) {
        let store = MemoryStore()
        let wrapper = SoftwareWrapper()
        let vault = RootKeyVault(store: store, wrapper: wrapper, pinParameters: fastKDF)
        vault.biometryAvailability = { .available }
        vault.hardenedBiometryStatus = { .ready }
        vault.hardenedDomainState = { ownerFace }
        let rk = try vault.setUp(pin: secure(pin))
        if biometry { try vault.enableBiometry(rk: rk) }
        return (vault, store, wrapper, bytes(rk))
    }

    /// Modo normal com o modo calculadora ligado.
    func makeCalculator() throws -> (RootKeyVault, MemoryStore, SoftwareWrapper, [UInt8]) {
        let made = try makeNormal()
        try made.0.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        return made
    }

    /// Super Security e o modo calculadora, nessa ordem.
    func makeHardenedCalculator(_ policy: RootKeyVault.HardenedFaceChange = .continue) throws -> (RootKeyVault, MemoryStore, SoftwareWrapper, [UInt8]) {
        let (vault, store, wrapper, rk) = try makeNormal()
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", faceChange: policy, check: { _ in })
        try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        return (vault, store, wrapper, rk)
    }

    /// O "=" com `digits`: a RK, ou a recusa.
    func equals(_ vault: RootKeyVault, _ digits: String) -> Result<[UInt8], Refusal> {
        do {
            let rk = try vault.unlockFromCalculator(pin: secure(digits), reason: "Confirme que é você")
            defer { rk.wipe() }
            return .success(bytes(rk))
        } catch let refusal as Refusal {
            return .failure(refusal)
        } catch {
            Issue.record("o \"=\" lancou algo que nao e CalculatorRefusal: \(error)")
            return .failure(Refusal(failure: .storage, pinConfirmed: false))
        }
    }

    func refusal(_ result: Result<[UInt8], Refusal>) -> Refusal? {
        if case .failure(let refusal) = result { return refusal }
        return nil
    }

    /// Os erros acumulados, sem espera correndo: o teste chega perto do limiar sem esperar a escada.
    func setFailures(_ store: MemoryStore, _ failures: UInt32) throws {
        try store.update(AttemptRecord(failures: failures, uptimeDeadline: 0, bootSession: PINPolicy.bootSession).encoded, account: "pin.tentativas")
    }

    // MARK: Ligar

    @Test("Ligar pede o PIN e o rosto e grava so a marca no modo normal; o apagar escolhido fica guardado e pausado")
    func enableNormal() throws {
        let (vault, store, wrapper, _) = try makeNormal()
        try vault.setWipeAfterErrors(10)
        let faces = wrapper.faces
        try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        #expect(wrapper.faces == faces + 1)
        #expect(vault.calculatorModeState == .present)
        #expect(store.protection("calc.modo") == .standard)
        #expect(store.raw("and.calc") == nil)
        #expect(vault.wipeThreshold == 10)
        #expect(vault.activeWipeThreshold == nil)
        #expect(vault.wipePausedByCalculator)
    }

    @Test("Sem o Face ID ligado, ou com ele perdido, ligar e recusado antes do PIN e nada conta")
    func enableNeedsBiometry() throws {
        let (vault, _, wrapper, _) = try makeNormal(biometry: false)
        #expect(throws: RootKeyVault.Failure.biometryNotEnabled) { try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar") }
        #expect(vault.failureCount() == 0)
        #expect(vault.calculatorModeState == .absent)

        let (lost, _, lostWrapper, _) = try makeNormal()
        lostWrapper.invalidateBiometry()
        #expect(throws: RootKeyVault.Failure.biometryNotEnabled) { try lost.enableCalculatorMode(pin: secure(pin), reason: "ligar") }
        #expect(lost.calculatorModeState == .absent)
        _ = wrapper
    }

    @Test("Ligar com o PIN errado conta como sempre e nao marca nada; com o rosto recusado tambem nao")
    func enableWrongPresence() throws {
        let (vault, _, wrapper, _) = try makeNormal()
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.enableCalculatorMode(pin: secure(wrong), reason: "ligar") }
        #expect(vault.failureCount() == 1)
        wrapper.refuseBiometry = true
        #expect(throws: RootKeyVault.Failure.cancelled) { try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar") }
        #expect(vault.calculatorModeState == .absent)
    }

    @Test("Com o modo ligado, desligar o Face ID e recusado antes do PIN")
    func biometryStaysOn() throws {
        let (vault, _, _, _) = try makeCalculator()
        #expect(throws: RootKeyVault.Failure.calculatorModeOn) { try vault.disableBiometry(pin: secure(pin), reason: "x") }
        #expect(vault.isBiometryEnabled)
        #expect(vault.failureCount() == 0)
    }

    // MARK: O "=" no modo normal

    @Test("PIN errado: conta, fica mudo (sem o que falta para apagar) e nunca apaga, nem passando do limiar")
    func wrongPINCountsSilently() throws {
        let (vault, store, wrapper, _) = try makeCalculator()
        try vault.setWipeAfterErrors(5)
        let faces = wrapper.faces
        let first = refusal(equals(vault, wrong))
        #expect(first == Refusal(failure: .wrongPIN(remainingBeforeWipe: nil), pinConfirmed: false))
        #expect(vault.failureCount() == 1)
        // O rosto nunca aparece para o PIN errado.
        #expect(wrapper.faces == faces)
        // Muito alem do limiar de 5: continua contando, sem apagar.
        try setFailures(store, 19)
        #expect(refusal(equals(vault, wrong)) == Refusal(failure: .wrongPIN(remainingBeforeWipe: nil), pinConfirmed: false))
        #expect(vault.failureCount() == 20)
        #expect(vault.isSetUp)
        #expect(store.raw("rk.pin") != nil)
        #expect(store.raw("rk.bio") != nil)
    }

    @Test("Na espera da escada, o \"=\" nao avalia nem conta, e a resposta e a mesma de um PIN errado para a tela")
    func throttledIsSilent() throws {
        let (vault, _, wrapper, _) = try makeCalculator()
        _ = equals(vault, wrong)
        _ = equals(vault, wrong)
        _ = equals(vault, wrong)
        #expect(vault.failureCount() == 3)
        #expect(vault.throttleRemaining() > 0)
        let faces = wrapper.faces
        // Na espera nem o PIN certo e avaliado.
        guard case .throttled = refusal(equals(vault, pin))?.failure else {
            Issue.record("esperava a espera")
            return
        }
        #expect(refusal(equals(vault, pin))?.pinConfirmed == false)
        #expect(vault.failureCount() == 3)
        #expect(wrapper.faces == faces)
    }

    @Test("PIN certo: o contador zera, o rosto e pedido uma vez, e a RK e a do PIN")
    func rightPINAsksFace() throws {
        let (vault, store, wrapper, rk) = try makeCalculator()
        try setFailures(store, 7)
        let faces = wrapper.faces
        #expect(try equals(vault, pin).get() == rk)
        #expect(wrapper.faces == faces + 1)
        #expect(vault.failureCount() == 0)
    }

    @Test("PIN certo e rosto recusado: volta em silencio, com o contador ja zerado; tentar de novo pede o PIN de novo")
    func faceRefusedAfterRightPIN() throws {
        let (vault, store, wrapper, rk) = try makeCalculator()
        try setFailures(store, 4)
        wrapper.refuseBiometry = true
        #expect(refusal(equals(vault, pin)) == Refusal(failure: .cancelled, pinConfirmed: true))
        #expect(vault.failureCount() == 0)
        #expect(vault.isBiometryEnabled)
        wrapper.refuseBiometry = false
        #expect(try equals(vault, pin).get() == rk)
    }

    @Test("Rosto perdido (cadastro trocado): so depois do PIN certo, a espera de 24 horas; vencida, o PIN abre sozinho")
    func faceLostGivesHold() throws {
        let (vault, store, wrapper, rk) = try makeCalculator()
        wrapper.invalidateBiometry()
        // PIN errado continua mudo: a troca de rosto nao aparece para quem nao sabe o PIN.
        #expect(refusal(equals(vault, wrong)) == Refusal(failure: .wrongPIN(remainingBeforeWipe: nil), pinConfirmed: false))
        #expect(store.raw("bio.espera") == nil)
        guard case .biometryHold(let seconds)? = refusal(equals(vault, pin))?.failure else {
            Issue.record("esperava a espera do Face ID que mudou")
            return
        }
        #expect(seconds > PINPolicy.biometryLossHold - 60)
        #expect(refusal(equals(vault, pin))?.pinConfirmed == true)
        #expect(store.raw("rk.bio") == nil)
        #expect(store.raw("bio.perdido") != nil)
        // Durante a espera, o PIN certo continua sem abrir.
        guard case .biometryHold? = refusal(equals(vault, pin))?.failure else {
            Issue.record("a espera deveria continuar")
            return
        }
        // Vencida a espera, o PIN abre sozinho (o rosto nao existe mais aqui).
        try store.update(HoldRecord(uptimeDeadline: PINPolicy.uptime - 1, bootSession: PINPolicy.bootSession).encoded, account: "bio.espera")
        #expect(try equals(vault, pin).get() == rk)
    }

    @Test("Face ID bloqueado pelo sistema ou tirado do app: so quem acertou o PIN fica sabendo")
    func systemStatesAfterPIN() throws {
        let (vault, _, wrapper, _) = try makeCalculator()
        vault.hardenedBiometryStatus = { .lockedOut }
        let faces = wrapper.faces
        #expect(refusal(equals(vault, wrong)) == Refusal(failure: .wrongPIN(remainingBeforeWipe: nil), pinConfirmed: false))
        #expect(refusal(equals(vault, pin)) == Refusal(failure: .biometryLockedOut, pinConfirmed: true))
        vault.hardenedBiometryStatus = { .ready }
        vault.biometryAvailability = { .gone }
        #expect(refusal(equals(vault, pin)) == Refusal(failure: .biometryUnavailable, pinConfirmed: true))
        // Nada apagado por isso.
        #expect(vault.isBiometryEnabled)
        #expect(wrapper.faces == faces)
    }

    @Test("PIN fora de forma (tamanho errado) nao conta, e o chaveiro mudo e uma recusa muda")
    func malformedAndStorage() throws {
        let (vault, store, _, _) = try makeCalculator()
        #expect(refusal(equals(vault, "48291"))?.failure == .malformedPIN)
        #expect(vault.failureCount() == 0)
        store.unknown = ["rk.pin"]
        #expect(refusal(equals(vault, pin)) == Refusal(failure: .storage, pinConfirmed: false))
    }

    @Test("O apagar fica pausado no app inteiro com o modo ligado, e volta ao desligar")
    func wipePausedEverywhere() throws {
        let (vault, store, _, _) = try makeCalculator()
        try vault.setWipeAfterErrors(5)
        // Um pedido de PIN de dentro do app, com 4 erros acumulados: o quinto nao apaga.
        try setFailures(store, 4)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.unlock(pin: secure(wrong)) }
        #expect(vault.isSetUp)
        // Desligar exige o PIN certo, que zera o contador: nada acumulado apaga depois.
        try setFailures(store, 9)
        try vault.disableCalculatorMode(pin: secure(pin), reason: "desligar")
        #expect(vault.calculatorModeState == .absent)
        #expect(vault.failureCount() == 0)
        #expect(vault.activeWipeThreshold == 5)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: 4)) { try vault.unlock(pin: secure(wrong)) }
    }

    @Test("A marca que o chaveiro nao sabe dizer pausa o apagar: na duvida, nao apaga")
    func unknownMarkPauses() throws {
        let (vault, store, _, _) = try makeNormal()
        try vault.setWipeAfterErrors(5)
        store.unknown = ["calc.modo"]
        #expect(vault.activeWipeThreshold == nil)
        try setFailures(store, 4)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.unlock(pin: secure(wrong)) }
        #expect(vault.isSetUp)
    }

    @Test("Sem o modo, a calculadora nunca apaga mesmo assim (o caminho e mudo por si)")
    func calculatorPathNeverWipes() throws {
        let (vault, store, _, _) = try makeNormal()
        try vault.setWipeAfterErrors(5)
        try setFailures(store, 4)
        #expect(refusal(equals(vault, wrong)) == Refusal(failure: .wrongPIN(remainingBeforeWipe: nil), pinConfirmed: false))
        #expect(vault.isSetUp)
    }

    // MARK: Super Security

    @Test("Super Security com o bilhete: o PIN errado e conferido sem rosto, conta e nunca apaga", arguments: RootKeyVault.HardenedFaceChange.allCases)
    func hardenedWrongPINNoFace(policy: RootKeyVault.HardenedFaceChange) throws {
        let (vault, store, wrapper, _) = try makeHardenedCalculator(policy)
        #expect(vault.calculatorTicketReady)
        #expect(store.protection("and.calc") == .standard)
        try vault.setWipeAfterErrors(5)
        let faces = wrapper.faces
        #expect(refusal(equals(vault, wrong)) == Refusal(failure: .wrongPIN(remainingBeforeWipe: nil), pinConfirmed: false))
        #expect(wrapper.faces == faces)
        #expect(vault.failureCount() == 1)
        try setFailures(store, 9)
        #expect(refusal(equals(vault, wrong)) == Refusal(failure: .wrongPIN(remainingBeforeWipe: nil), pinConfirmed: false))
        #expect(vault.failureCount() == 10)
        #expect(vault.securityMode == .hardened)
        #expect(store.raw("rk.and") != nil)
    }

    @Test("Super Security com o bilhete: PIN certo zera, pede o rosto uma vez e abre a RK", arguments: RootKeyVault.HardenedFaceChange.allCases)
    func hardenedRightPIN(policy: RootKeyVault.HardenedFaceChange) throws {
        let (vault, store, wrapper, rk) = try makeHardenedCalculator(policy)
        try setFailures(store, 6)
        let faces = wrapper.faces
        #expect(try equals(vault, pin).get() == rk)
        #expect(wrapper.faces == faces + 1)
        #expect(vault.failureCount() == 0)
        // Rosto recusado depois do PIN certo: silencio, sem contar.
        wrapper.refuseBiometry = true
        #expect(refusal(equals(vault, pin)) == Refusal(failure: .cancelled, pinConfirmed: true))
        #expect(vault.failureCount() == 0)
    }

    @Test("Super Security: Face ID bloqueado pelo sistema so aparece depois do PIN certo")
    func hardenedLockedOutAfterPIN() throws {
        let (vault, _, wrapper, _) = try makeHardenedCalculator()
        vault.hardenedBiometryStatus = { .lockedOut }
        let faces = wrapper.faces
        #expect(refusal(equals(vault, wrong)) == Refusal(failure: .wrongPIN(remainingBeforeWipe: nil), pinConfirmed: false))
        #expect(refusal(equals(vault, pin)) == Refusal(failure: .biometryLockedOut, pinConfirmed: true))
        #expect(wrapper.faces == faces)
    }

    @Test("Super Security sem o bilhete: o fluxo de hoje, rosto antes do PIN, sem apagar")
    func hardenedWithoutTicket() throws {
        let (vault, store, wrapper, rk) = try makeHardenedCalculator()
        try store.delete("and.calc")
        #expect(!vault.calculatorTicketReady)
        try vault.setWipeAfterErrors(5)
        try setFailures(store, 4)
        let faces = wrapper.faces
        // O PIN errado aqui pede o rosto antes (o disfarce cai so neste estado de defeito) e nunca apaga.
        #expect(refusal(equals(vault, wrong)) == Refusal(failure: .wrongPIN(remainingBeforeWipe: nil), pinConfirmed: false))
        #expect(wrapper.faces == faces + 1)
        #expect(vault.securityMode == .hardened)
        try setFailures(store, 0)
        #expect(try equals(vault, pin).get() == rk)
    }

    @Test("Super Security com o bilhete de outra geracao ou estragado: nunca le o PIN certo como errado")
    func hardenedStaleTicket() throws {
        let (vault, store, _, rk) = try makeHardenedCalculator()
        let raw = try #require(store.raw("and.calc"))
        // O digesto do cabecalho trocado: o bilhete e de outro rk.and.
        var stale = raw
        stale[2] ^= 0xFF
        try store.update(stale, account: "and.calc")
        #expect(!vault.calculatorTicketReady)
        #expect(try equals(vault, pin).get() == rk)
        // O embrulho estragado com o cabecalho certo: o SE nao abre, nada conta e o fluxo de hoje decide.
        var broken = raw
        broken[broken.count - 1] ^= 0xFF
        try store.update(broken, account: "and.calc")
        #expect(try equals(vault, pin).get() == rk)
        #expect(vault.failureCount() == 0)
    }

    @Test("Ligar o modo no Super Security grava o bilhete; ligar o Super Security com o modo ligado tambem")
    func ticketOnBothOrders() throws {
        let (vault, store, _, rk) = try makeCalculator()
        #expect(store.raw("and.calc") == nil)
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        #expect(vault.calculatorTicketReady)
        #expect(try equals(vault, pin).get() == rk)
    }

    @Test("Trocar o PIN no Super Security refaz o bilhete para o PIN novo, e o antigo nao abre", arguments: RootKeyVault.HardenedFaceChange.allCases)
    func pinChangeRebuildsTicket(policy: RootKeyVault.HardenedFaceChange) throws {
        let (vault, store, wrapper, rk) = try makeHardenedCalculator(policy)
        let before = try #require(store.raw("and.calc"))
        try vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure("1357"), reason: "trocar", confirmReason: "conferir")
        let after = try #require(store.raw("and.calc"))
        #expect(after != before)
        #expect(vault.calculatorTicketReady)
        #expect(vault.pinLengths == [4])
        let faces = wrapper.faces
        #expect(refusal(equals(vault, "1358")) == Refusal(failure: .wrongPIN(remainingBeforeWipe: nil), pinConfirmed: false))
        #expect(wrapper.faces == faces)
        #expect(try equals(vault, "1357").get() == rk)
        // O PIN antigo, de outro tamanho, nem e tentativa.
        #expect(refusal(equals(vault, pin))?.failure == .malformedPIN)
    }

    @Test("Trocar a politica do Super Security tambem refaz o bilhete")
    func policyChangeRebuildsTicket() throws {
        let (vault, store, _, rk) = try makeHardenedCalculator(.continue)
        let before = try #require(store.raw("and.calc"))
        try vault.setHardenedFaceChange(.wait, pin: secure(pin), reason: "mudar", confirmReason: "conferir", check: { _ in })
        #expect(try #require(store.raw("and.calc")) != before)
        #expect(vault.calculatorTicketReady)
        #expect(try equals(vault, pin).get() == rk)
    }

    @Test("Desligar o modo apaga a marca e o bilhete; desligar o Super Security apaga so o bilhete")
    func disableClears() throws {
        let (vault, store, _, _) = try makeHardenedCalculator()
        try vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar")
        #expect(store.raw("and.calc") == nil)
        #expect(vault.calculatorModeState == .present)

        let (other, otherStore, _, _) = try makeHardenedCalculator()
        try other.disableCalculatorMode(pin: secure(pin), reason: "desligar")
        #expect(otherStore.raw("and.calc") == nil)
        #expect(otherStore.raw("calc.modo") == nil)
        #expect(other.calculatorModeState == .absent)
    }

    @Test("Desligar com o PIN errado conta e nao desliga")
    func disableWrongPIN() throws {
        let (vault, _, _, _) = try makeCalculator()
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: nil)) { try vault.disableCalculatorMode(pin: secure(wrong), reason: "desligar") }
        #expect(vault.calculatorModeState == .present)
        #expect(vault.failureCount() == 1)
    }

    @Test("Ligar e desligar no Super Security com o rosto antes do PIN")
    func hardenedFaceFirstEnable() throws {
        let (vault, store, _, _) = try makeNormal()
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        let pass = try vault.hardenedFace(reason: "ligar")
        try vault.enableCalculatorMode(pin: secure(pin), face: pass)
        #expect(vault.calculatorTicketReady)
        let again = try vault.hardenedFace(reason: "desligar")
        try vault.disableCalculatorMode(pin: secure(pin), face: again)
        #expect(store.raw("and.calc") == nil)
        #expect(vault.calculatorModeState == .absent)
    }

    @Test("O bilhete que sobrou sem a marca, ou no modo normal, sai na volta ao app")
    func sweepTicket() throws {
        let (vault, store, _, _) = try makeHardenedCalculator()
        try store.delete("calc.modo")
        vault.rebaseAttempts()
        #expect(store.raw("and.calc") == nil)
    }

    @Test("Apagar tudo leva a marca e o bilhete")
    func wipeClears() throws {
        let (vault, store, _, _) = try makeHardenedCalculator()
        vault.wipeAll()
        #expect(store.raw("calc.modo") == nil)
        #expect(store.raw("and.calc") == nil)
        #expect(vault.calculatorModeState == .absent)
    }

    // MARK: Revisao final (P1, P2)

    @Test("P1: desfazer a marca so com o recibo do ligar, uma vez; sem recibo ou com o de outro ligar, nada muda")
    func revertNeedsReceipt() throws {
        let (vault, store, _, _) = try makeNormal()
        let first = try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        try vault.disableCalculatorMode(pin: secure(pin), reason: "desligar")
        let second = try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        // O recibo de outro ligar (o primeiro, ja vencido pelo desligar) nao desfaz.
        #expect(!vault.revertCalculatorMark(receipt: first))
        #expect(vault.calculatorModeState == .present)
        // Um recibo forjado tambem nao.
        #expect(!vault.revertCalculatorMark(receipt: RootKeyVault.CalculatorEnableReceipt(id: UUID())))
        #expect(vault.calculatorModeState == .present)
        // O certo desfaz, uma vez so.
        #expect(vault.revertCalculatorMark(receipt: second))
        #expect(vault.calculatorModeState == .absent)
        try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        #expect(!vault.revertCalculatorMark(receipt: second))
        #expect(store.raw("calc.modo") != nil)
    }

    @Test("P1: o recibo morre ao apagar tudo e ao desligar")
    func receiptDiesWithWipe() throws {
        let (vault, _, _, _) = try makeNormal()
        let receipt = try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        vault.wipeAll()
        #expect(!vault.revertCalculatorMark(receipt: receipt))
    }

    @Test("P2: Face ID desligado sem queda e o modo ligado: so depois do PIN certo, a tela; o PIN abre so depois de confirmada")
    func biometryOffNeedsNotice() throws {
        let (vault, store, _, rk) = try makeNormal(biometry: false)
        // O estado de defeito: a marca sem o Face ID.
        try store.add(Data([1]), account: "calc.modo", protection: .standard, context: nil)
        #expect(refusal(equals(vault, wrong)) == Refusal(failure: .wrongPIN(remainingBeforeWipe: nil), pinConfirmed: false))
        let shown = try #require(refusal(equals(vault, pin)))
        #expect(shown.failure == .biometryNotEnabled)
        #expect(shown.pinConfirmed)
        let pass = try #require(shown.notice)
        #expect(vault.failureCount() == 0)
        // Sem confirmar a tela, o PIN certo continua sem abrir.
        #expect(refusal(equals(vault, pin))?.failure == .biometryNotEnabled)
        // A tela de antes, confirmada depois de outra aparecer, nao vale.
        vault.acknowledgeCalculatorNotice(pass)
        #expect(refusal(equals(vault, pin))?.failure == .biometryNotEnabled)
        let fresh = try #require(refusal(equals(vault, pin))?.notice)
        vault.acknowledgeCalculatorNotice(fresh)
        // Travar ou ir para o fundo leva a confirmacao.
        vault.discardHardenedFace()
        let again = try #require(refusal(equals(vault, pin))?.notice)
        vault.acknowledgeCalculatorNotice(again)
        // O PIN errado depois da confirmacao continua mudo, e nao gasta a confirmacao.
        #expect(refusal(equals(vault, wrong))?.pinConfirmed == false)
        #expect(try equals(vault, pin).get() == rk)
        // Uma vez so.
        #expect(refusal(equals(vault, pin))?.failure == .biometryNotEnabled)
    }

    @Test("P2: a espera do Face ID que caiu, vencida, continua abrindo so com o PIN (projeto): sem a tela")
    func lostAndExpiredStillOpens() throws {
        let (vault, store, wrapper, rk) = try makeCalculator()
        wrapper.invalidateBiometry()
        _ = equals(vault, pin)
        try store.update(HoldRecord(uptimeDeadline: PINPolicy.uptime - 1, bootSession: PINPolicy.bootSession).encoded, account: "bio.espera")
        #expect(try equals(vault, pin).get() == rk)
    }

    @Test("P2: desligar o Super Security sem o Face ID religado desliga o modo calculadora junto")
    func disableHardenedWithoutFaceTurnsCalculatorOff() throws {
        let (vault, _, wrapper, _) = try makeHardenedCalculator()
        // O segundo rosto, o de religar o Face ID do modo normal, e recusado.
        wrapper.refuseSlots = [.biometry]
        let restored = try vault.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar")
        #expect(!restored)
        #expect(vault.calculatorModeState == .absent)
        #expect(vault.securityMode == .normal)

        let (other, _, _, rk) = try makeHardenedCalculator()
        #expect(try other.disableHardened(pin: secure(pin), reason: "desligar", biometryReason: "religar"))
        #expect(other.calculatorModeState == .present)
        #expect(try equals(other, pin).get() == rk)
    }

    @Test("O bilhete: formato, leitura de volta e o digesto do cabecalho")
    func ticketFormat() throws {
        let (vault, store, _, _) = try makeHardenedCalculator()
        let raw = try #require(store.raw("and.calc"))
        let ticket = try #require(CalculatorTicket(raw))
        #expect(raw[0] == 1)
        #expect(ticket.encoded == raw)
        #expect(ticket.tokenHash.count == 32)
        let record = try vault.readHardened()
        #expect(ticket.matches(record.header))
        #expect(ticket.pinKey == record.header.pinKey)
        // Curto demais, versao ou chave estranha: nao e bilhete.
        #expect(CalculatorTicket(Data(raw.prefix(66))) == nil)
        var badVersion = raw; badVersion[0] = 2
        #expect(CalculatorTicket(badVersion) == nil)
        var badKey = raw; badKey[1] = 2
        #expect(CalculatorTicket(badKey) == nil)
        // A RK nao esta no bilhete.
        _ = newFace
    }

    @Test("Android: o modo e o Super Security nao ligam juntos, recusado dentro do cofre, sem pedido, tentativa nem bilhete")
    func androidNeverTogether() throws {
        // O Super Security ligado: ligar o modo recusa antes do PIN e do rosto.
        let (vault, store, wrapper, _) = try makeNormal()
        wrapper.calculatorTicketAllowed = false
        try vault.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        let faces = wrapper.faces
        let failures = vault.failureCount()
        #expect(throws: RootKeyVault.Failure.hardenedModeActive) { try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar") }
        let face = try vault.hardenedFace(reason: "ligar")
        #expect(throws: RootKeyVault.Failure.hardenedModeActive) { try vault.enableCalculatorMode(pin: secure(pin), face: face) }
        #expect(store.probe("calc.modo") == .absent)
        #expect(store.probe("and.calc") == .absent)
        #expect(vault.failureCount() == failures)
        #expect(wrapper.faces == faces + 1)
        // A marca que apareceu por fora (a corrida que a ponte nao via): a troca de PIN no Super Security nao grava o bilhete.
        try store.add(Data([1]), account: "calc.modo", protection: .standard, context: nil)
        let record = try vault.readHardened()
        #expect(throws: RootKeyVault.Failure.hardenedModeActive) { try vault.writeCalculatorTicketLocked(header: record.header, pin: secure(pin)) }
        #expect(store.probe("and.calc") == .absent)

        // O modo ligado (modo normal): ligar o Super Security recusa antes de tudo, e tambem com a marca que nao se le.
        let (normal, normalStore, normalWrapper, _) = try makeCalculator()
        normalWrapper.calculatorTicketAllowed = false
        let before = normalWrapper.faces
        #expect(throws: RootKeyVault.Failure.calculatorModeOn) {
            try normal.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        }
        #expect(normalWrapper.faces == before)
        #expect(normal.securityMode == .normal)
        #expect(normalStore.probe("rk.and") == .absent)
        try normal.disableCalculatorMode(pin: secure(pin), reason: "desligar")
        normalStore.unknown = ["calc.modo"]
        #expect(throws: RootKeyVault.Failure.calculatorModeOn) {
            try normal.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        }
        normalStore.unknown = []
        // Sem a marca, liga como sempre.
        try normal.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        #expect(normal.securityMode == .hardened)

        // O iPhone continua andando com os dois juntos.
        let (iphone, iphoneStore, _, _) = try makeHardenedCalculator()
        #expect(iphone.securityMode == .hardened)
        #expect(iphoneStore.probe("and.calc") == .present)
    }
}
