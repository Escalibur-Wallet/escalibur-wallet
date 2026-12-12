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
private let ownerFace = Data([1, 2, 3])
private let pin = "482916"
private let code = "Cavalo azul 7!"

private func bytes(_ secret: SecureBytes) -> [UInt8] { secret.withUnsafeBytes { Array($0) } }

@Suite("Codigo com letras e numeros no lugar do PIN")
struct PasscodeTests {
    func make(_ secret: String = code, biometry: Bool = false) throws -> (RootKeyVault, MemoryStore, [UInt8]) {
        let store = MemoryStore()
        let vault = RootKeyVault(store: store, wrapper: SoftwareWrapper(), pinParameters: fastKDF)
        vault.biometryAvailability = { .available }
        vault.hardenedBiometryStatus = { .ready }
        vault.hardenedDomainState = { ownerFace }
        let rk = try vault.setUp(pin: secure(secret))
        defer { rk.wipe() }
        if biometry { try vault.enableBiometry(rk: rk, reason: "ligar") }
        return (vault, store, bytes(rk))
    }

    @Test("A forma: de 4 a 64 bytes visiveis, acentos e simbolos valem, so 4 ou 6 algarismos e PIN; nunca barra o fraco")
    func shape() {
        for good in ["abcd", "1234a", "12345", "1234567", "senha", "Ação ç 9", code, String(repeating: "x", count: 64), "    "] {
            #expect(RootKeyVault.isPasscode(secure(good)), "\(good)")
            #expect(RootKeyVault.isWellFormed(secure(good)))
        }
        for pinLike in ["1234", "482916"] {
            #expect(!RootKeyVault.isPasscode(secure(pinLike)))
            #expect(RootKeyVault.isDigitPIN(secure(pinLike)))
        }
        for bad in ["abc", String(repeating: "x", count: 65), "abc\n", "ab\u{7F}cd", ""] {
            #expect(!RootKeyVault.isWellFormed(secure(bad)), "\(bad.debugDescription)")
        }
        #expect(RootKeyVault.lengthCode(secure(code)) == 0)
        #expect(RootKeyVault.lengthCode(secure("1234")) == 4)
    }

    @Test("Criar com o codigo: a tela sabe que e de letras, e so ele abre")
    func setUpAndUnlock() throws {
        let (vault, store, rk) = try make()
        #expect(vault.pinIsPasscode)
        #expect(store.raw("pin.digitos") == Data([0]))
        #expect(bytes(try vault.unlock(pin: secure(code))) == rk)
        // Um fraco tambem vale (decisao do dono: nunca barrar).
        let (weak, _, weakRK) = try make("abcd")
        #expect(bytes(try weak.unlock(pin: secure("abcd"))) == weakRK)
    }

    @Test("Errado conta como o PIN errado: a mesma escada e o mesmo apagar; so numeros num slot de letras nao gasta tentativa")
    func wrongCountsTheSame() throws {
        let (vault, store, _) = try make()
        try vault.setWipeAfterErrors(5)
        #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: 4)) { _ = try vault.unlock(pin: secure("Cavalo azul 8!")) }
        #expect(AttemptRecord(store.raw("pin.tentativas")!)!.failures == 1)
        // 4 ou 6 algarismos nunca sao este codigo: recusa sem contar.
        #expect(throws: RootKeyVault.Failure.malformedPIN) { _ = try vault.unlock(pin: secure("123456")) }
        #expect(throws: RootKeyVault.Failure.malformedPIN) { _ = try vault.unlock(pin: secure("abc")) }
        #expect(AttemptRecord(store.raw("pin.tentativas")!)!.failures == 1)
        // E o slot de numeros nao gasta tentativa com letras.
        let (digits, digitStore, _) = try make(pin)
        #expect(throws: RootKeyVault.Failure.malformedPIN) { _ = try digits.unlock(pin: secure(code)) }
        #expect(AttemptRecord(digitStore.raw("pin.tentativas")!)!.failures == 0)
    }

    @Test("Trocar do PIN para o codigo e de volta, inclusive com a troca interrompida (os dois slots aceitam cada um a sua forma)")
    func changeBothWays() throws {
        let (vault, store, rk) = try make(pin)
        #expect(!vault.pinIsPasscode)
        let opened = try vault.unlock(pin: secure(pin))
        try vault.changePIN(rk: opened, newPIN: secure(code))
        #expect(vault.pinIsPasscode)
        #expect(store.raw("pin.digitos") == Data([0]))
        #expect(throws: RootKeyVault.Failure.malformedPIN) { _ = try vault.unlock(pin: secure(pin)) }
        #expect(bytes(try vault.unlock(pin: secure(code))) == rk)
        try vault.changePIN(rk: opened, newPIN: secure("2580"))
        #expect(!vault.pinIsPasscode)
        #expect(vault.pinLengths == [4])
        #expect(bytes(try vault.unlock(pin: secure("2580"))) == rk)

        // Troca interrompida antes do ponto sem volta: o slot de numeros e o pendente de letras, os dois abrem.
        try vault.writePINSlot(rk: opened, pin: secure(code), kdf: fastKDF, suffix: ".novo")
        #expect(vault.pinIsPasscode)
        #expect(bytes(try vault.unlock(pin: secure(code))) == rk)
        #expect(vault.pinIsPasscode)
        opened.wipe()
    }

    @Test("Modo calculadora: com o codigo de letras, indisponivel; e o codigo nao entra com a calculadora ligada, sem desligar nada")
    func calculator() throws {
        // Ligar a calculadora com o codigo: recusa antes de pedir qualquer coisa.
        let (withCode, _, _) = try make(code, biometry: true)
        #expect(throws: RootKeyVault.Failure.calculatorNeedsDigitPIN) { _ = try withCode.enableCalculatorMode(pin: secure(code), reason: "ligar") }
        #expect(withCode.calculatorModeState == .absent)

        // Com a calculadora ligada, o codigo e recusado e o PIN de numeros continua; a calculadora fica ligada.
        let (vault, store, rk) = try make(pin, biometry: true)
        _ = try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        #expect(vault.calculatorModeState == .present)
        let opened = try vault.unlock(pin: secure(pin))
        let before = store.raw("rk.pin")
        #expect(throws: RootKeyVault.Failure.passcodeNeedsCalculatorOff) { try vault.changePIN(rk: opened, newPIN: secure(code)) }
        #expect(store.raw("rk.pin") == before)
        #expect(vault.calculatorModeState == .present)
        // Outro PIN de numeros passa.
        try vault.changePIN(rk: opened, newPIN: secure("1357"))
        #expect(bytes(try vault.unlock(pin: secure("1357"))) == rk)
        opened.wipe()
    }

    @Test("Super Security com o codigo: o rk.and guarda o tamanho 0, abre so com ele, e troca para PIN de numeros")
    func hardened() throws {
        let (vault, _, rk) = try make(code, biometry: true)
        try vault.enableHardened(pin: secure(code), reason: "ligar", confirmReason: "conferir", check: { _ in })
        #expect(vault.securityMode == .hardened)
        #expect(vault.pinIsPasscode)
        #expect(try vault.readHardened().header.pinLength == 0)
        #expect(bytes(try vault.unlockHardened(pin: secure(code), reason: "abrir", use: .openApp)) == rk)
        #expect(throws: RootKeyVault.Failure.malformedPIN) { _ = try vault.unlockHardened(pin: secure(pin), reason: "abrir") }
        try vault.changeHardenedPIN(currentPIN: secure(code), newPIN: secure(pin), reason: "trocar", confirmReason: "conferir")
        #expect(!vault.pinIsPasscode)
        #expect(bytes(try vault.unlockHardened(pin: secure(pin), reason: "abrir")) == rk)
        // E desligar volta ao modo normal com o slot do tipo certo.
        try vault.changeHardenedPIN(currentPIN: secure(pin), newPIN: secure(code), reason: "trocar", confirmReason: "conferir")
        _ = try vault.disableHardened(pin: secure(code), reason: "desligar", biometryReason: "religar")
        #expect(vault.securityMode == .normal)
        #expect(vault.pinIsPasscode)
        #expect(bytes(try vault.unlock(pin: secure(code))) == rk)
    }

    @Test("A escada de espera e o apagar apos erros valem igual para o codigo")
    func ladderAndWipe() throws {
        let (vault, _, _) = try make()
        try vault.setWipeAfterErrors(5)
        for attempt in 1...3 {
            #expect(throws: RootKeyVault.Failure.wrongPIN(remainingBeforeWipe: UInt32(5 - attempt))) {
                _ = try vault.unlock(pin: secure("errado \(attempt)"))
            }
        }
        // Depois do terceiro erro, a espera da escada (5 s), sem contar.
        var waited = false
        do { _ = try vault.unlock(pin: secure(code)) } catch RootKeyVault.Failure.throttled(let seconds) { waited = seconds > 0 && seconds <= 5 }
        #expect(waited)
    }

    @Test("Modo calculadora falha fechado: so com o PIN de numeros digitado e o tipo gravado lido sem duvida")
    func calculatorFailsClosed() throws {
        // O que foi digitado nao e PIN de numeros: recusa antes de qualquer pedido, mesmo com o slot de numeros.
        let (vault, store, _) = try make(pin, biometry: true)
        #expect(throws: RootKeyVault.Failure.calculatorNeedsDigitPIN) { _ = try vault.enableCalculatorMode(pin: secure(code), reason: "ligar") }
        // O chaveiro que nao sabe dizer o tamanho do slot: recusa (antes, a sonda que falhava dizia "nao e codigo").
        store.unknown = ["pin.digitos"]
        #expect(throws: RootKeyVault.Failure.storage) { _ = try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar") }
        store.unknown = ["rk.pin"]
        #expect(throws: RootKeyVault.Failure.storage) { _ = try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar") }
        store.unknown = []
        #expect(vault.calculatorModeState == .absent)
        // O tamanho gravado ilegivel tambem.
        let saved = try #require(store.raw("pin.digitos"))
        try store.update(Data([9]), account: "pin.digitos")
        #expect(throws: RootKeyVault.Failure.storage) { _ = try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar") }
        try store.update(saved, account: "pin.digitos")
        _ = try vault.enableCalculatorMode(pin: secure(pin), reason: "ligar")
        #expect(vault.calculatorModeState == .present)

        // Super Security: o rk.and que nao se le recusa.
        let (hardened, hardenedStore, _) = try make(pin, biometry: true)
        try hardened.enableHardened(pin: secure(pin), reason: "ligar", confirmReason: "conferir", check: { _ in })
        let record = try #require(hardenedStore.raw("rk.and"))
        try hardenedStore.update(Data([1, 2, 3]), account: "rk.and")
        #expect(throws: RootKeyVault.Failure.storage) { _ = try hardened.enableCalculatorMode(pin: secure(pin), reason: "ligar") }
        try hardenedStore.update(record, account: "rk.and")
        #expect(hardened.calculatorModeState == .absent)
    }

    @Test("O codigo em NFC: o acento composto ou decomposto da o mesmo codigo, na criacao e na entrada; 64 bytes depois do NFC")
    func unicodeNormalization() throws {
        let composed = "Ação é 7"
        let decomposed = composed.decomposedStringWithCanonicalMapping
        #expect(Array(composed.utf8) != Array(decomposed.utf8))
        let (vault, _, rk) = try make(decomposed)
        #expect(bytes(try vault.unlock(pin: secure(composed))) == rk)
        #expect(bytes(try vault.unlock(pin: secure(decomposed))) == rk)
        let (other, _, otherRK) = try make(composed)
        #expect(bytes(try other.unlock(pin: secure(decomposed))) == otherRK)
        // 32 "é" decompostos sao 96 bytes, e 64 em NFC: valem. 33 compostos sao 66: nao.
        let long = String(repeating: "e\u{301}", count: 32)
        #expect(long.utf8.count == 96)
        #expect(RootKeyVault.isPasscode(secure(long)))
        #expect(!RootKeyVault.isPasscode(secure(String(repeating: "é", count: 33))))
        let normalized = RootKeyVault.normalizedPIN(secure(decomposed))
        #expect(bytes(normalized) == Array(composed.utf8))
        // O PIN de numeros sai como entrou.
        #expect(bytes(RootKeyVault.normalizedPIN(secure(pin))) == Array(pin.utf8))
    }

    @Test("A forma contada e a que o Argon2 recebe (NFKC): \"①②\" nao passa no minimo, e o que vira 4 ou 6 algarismos nao e codigo")
    func countedBytesAreTheArgon2Input() throws {
        // 6 bytes em NFC, "12" em NFKC: antes passava no minimo de 4 e a chave saia de "12".
        #expect("①②".utf8.count == 6)
        #expect(!RootKeyVault.isPasscode(secure("①②")))
        #expect(!RootKeyVault.isWellFormed(secure("①②")))
        // Algarismos de largura inteira viram o PIN de numeros: nem codigo, nem PIN (o teclado de numeros nao os digita).
        #expect(!RootKeyVault.isWellFormed(secure("１２３４")))
        #expect(!RootKeyVault.isWellFormed(secure("４８２９１６")))
        // O que a NFKC estica alem dos 64 bytes tambem nao passa: 22 "ﬃ" sao 66 bytes em NFC e 66 em NFKC ("ffi").
        #expect(RootKeyVault.isPasscode(secure(String(repeating: "ﬃ", count: 21))))
        #expect(!RootKeyVault.isPasscode(secure(String(repeating: "ﬃ", count: 22))))
        // Composto e decomposto: os mesmos bytes.
        let composed = "Ação é ⑦"
        let decomposed = composed.decomposedStringWithCanonicalMapping
        #expect(Array(composed.utf8) != Array(decomposed.utf8))
        let fromComposed = RootKeyVault.normalizedPIN(secure(composed))
        let fromDecomposed = RootKeyVault.normalizedPIN(secure(decomposed))
        #expect(bytes(fromComposed) == bytes(fromDecomposed))
        #expect(bytes(fromComposed) == Array("Ação é 7".utf8))
        // A entrada do Argon2 (`KeyDerivation.normalized`, dentro do `deriveMasterKey`) e a contada, byte a byte, e normalizar
        // de novo nao muda nada.
        for text in [composed, decomposed, "①②③④⑤", "ﬃ é", "Cavalo azul 7!", pin] {
            let counted = RootKeyVault.normalizedPIN(secure(text))
            let argon = KeyDerivation.normalized(secure(text))
            #expect(bytes(counted) == bytes(argon), "\(text)")
            #expect(bytes(KeyDerivation.normalized(counted)) == bytes(counted), "\(text)")
        }
        // Sempre uma copia: zerar a devolvida nao toca o PIN de quem entregou (o ASCII volta o proprio objeto no Core).
        let original = secure(pin)
        let copy = RootKeyVault.normalizedPIN(original)
        #expect(copy !== original)
        copy.wipe()
        #expect(bytes(original) == Array(pin.utf8))
        // Nenhuma chave mudou: o AP do codigo decomposto e o do composto, e o da NFC de antes.
        let salt = [UInt8](repeating: 7, count: VaultFormat.saltLength)
        let viaVault = try RootKeyVault.pinKey(secure(decomposed), salt: salt, parameters: fastKDF)
        let direct = try KeyDerivation.deriveMasterKey(password: secure(composed.precomposedStringWithCanonicalMapping), salt: salt, parameters: fastKDF)
        #expect(bytes(viaVault) == bytes(direct))
        // E o cofre abre com as duas formas do codigo com caractere de compatibilidade.
        let (vault, _, rk) = try make(decomposed)
        #expect(bytes(try vault.unlock(pin: secure(composed))) == rk)
        #expect(bytes(try vault.unlock(pin: secure("Ação é 7"))) == rk)
    }

    @Test("O piso do Android sem StrongBox: so algarismos com menos de 6 (PIN de 4 ou codigo); letra ou simbolo nunca e barrado")
    func digitFloor() throws {
        for short in ["1234", "12345", "0000", "00000"] { #expect(RootKeyVault.isDigitsBelow(6, secure(short)), "\(short)") }
        // Os que a NFKC leva a algarismos contam pelo que o Argon2 recebe.
        #expect(RootKeyVault.isDigitsBelow(6, secure("①②③④⑤")))
        for free in ["482916", "1234567", "1234a", "abcd", "12 34", "123-4", "12345!", code, "١٢٣٤٥"] {
            #expect(!RootKeyVault.isDigitsBelow(6, secure(free)), "\(free)")
        }
        // So o cadastro e a troca perguntam: o cofre criado com o codigo curto continua abrindo.
        let (vault, _, rk) = try make("12345")
        #expect(bytes(try vault.unlock(pin: secure("12345"))) == rk)
    }
}
