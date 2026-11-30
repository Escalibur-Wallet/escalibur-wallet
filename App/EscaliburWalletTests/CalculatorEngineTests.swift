import EscaliburCore
import Foundation
import Testing
@testable import EscaliburWallet

private let calculatorArithmetic: [(String, String, String)] = [
    ("0,1 + 0,2 =", "0 , 1 + 0 , 2 =", "0,3"),
    ("2 + 3 × 4 = (precedência)", "2 + 3 × 4 =", "14"),
    ("2 × 3 + 4 =", "2 × 3 + 4 =", "10"),
    ("10 − 4 − 3 =", "1 0 − 4 − 3 =", "3"),
    ("1 ÷ 3 × 3 =", "1 ÷ 3 × 3 =", "1"),
    ("7 ÷ 0 = (divisão por zero)", "7 ÷ 0 =", "Erro"),
    ("Erro, depois 5 (recomeça)", "7 ÷ 0 = 5", "5"),
    ("200 + 10 % = (% de soma)", "2 0 0 + 1 0 % =", "220"),
    ("50 % % (% encadeado)", "5 0 % %", "0,005"),
    ("200 + 10 % % (% encadeado na soma)", "2 0 0 + 1 0 % %", "40"),
    ("80 × 25 % =", "8 0 × 2 5 % =", "20"),
    ("2 + 3 = = (repete)", "2 + 3 = =", "8"),
    ("2 + 3 = 9 = (número novo esquece a repetição)", "2 + 3 = 9 =", "9"),
    ("2 + = (usa o próprio número)", "2 + =", "4"),
    ("5 + × 2 = (troca o operador)", "5 + × 2 =", "10"),
    ("± no meio: 5 − ± 3 =", "5 − ± 3 =", "8"),
    ("1.234.567 (separador de milhar)", "1 2 3 4 5 6 7", "1.234.567"),
    ("16 noves (cabe sem notação)", CalculatorEngineTests.digits("9999999999999999"), "9.999.999.999.999.999"),
    ("16 noves + 1 (vira científica)", CalculatorEngineTests.digits("9999999999999999") + " + 1 =", "1e16"),
    ("16 noves × 16 noves", CalculatorEngineTests.digits("9999999999999999") + " × " + CalculatorEngineTests.digits("9999999999999999") + " =", "1e32"),
    ("123456789 × 987654321 × 1000000", CalculatorEngineTests.digits("123456789") + " × " + CalculatorEngineTests.digits("987654321") + " × 1 0 0 0 0 0 0 =", "1,219326311e23"),
    ("0,0000001 × 0,0000001", "0 , 0 0 0 0 0 0 1 × 0 , 0 0 0 0 0 0 1 =", "1e-14"),
    ("1 ÷ 7 = (dízima, 16 dígitos)", "1 ÷ 7 =", "0,1428571428571429"),
    ("1,5 + 1,5 em EN", "1 , 5 + 1 , 5 =", "3"),
    ("12,50 sendo digitado", "1 2 , 5 0", "12,50"),
    ("⌫ em 123", "1 2 3 ⌫", "12"),
    ("C mantém a conta: 9 + 4 C 1 =", "9 + 4 C 1 =", "10"),
]

private let calculatorTrigger: [(String, String, Bool)] = [
    ("147258 =", CalculatorEngineTests.digits("147258") + " =", true),
    ("012345 = (começa com 0; visor mostra 12.345)", CalculatorEngineTests.digits("012345") + " =", true),
    ("14725 = (5 dígitos)", CalculatorEngineTests.digits("14725") + " =", false),
    ("1472580 = (7 dígitos)", CalculatorEngineTests.digits("1472580") + " =", false),
    ("5 + 147258 = (conta pendente)", "5 + " + CalculatorEngineTests.digits("147258") + " =", false),
    ("5 + 3 = 147258 = (depois de resultado)", "5 + 3 = " + CalculatorEngineTests.digits("147258") + " =", true),
    ("1472589 ⌫ = (apagar conta como outra tecla)", CalculatorEngineTests.digits("1472589") + " ⌫ =", false),
    ("147258 ± ± = (sinal)", CalculatorEngineTests.digits("147258") + " ± ± =", false),
    ("1 , AC 147258 = (AC zera o buffer)", "1 , AC " + CalculatorEngineTests.digits("147258") + " =", true),
    ("147258 = = (o segundo não é tentativa)", CalculatorEngineTests.digits("147258") + " = =", false),
]

/// O motor da calculadora contra os 37 casos do motor de referencia do prototipo aprovado
/// (`teste-calc.js`: 27 de conta e 10 do gatilho do PIN), o `CalculatorGate` com os digitos crus
/// e o prazo de "Bloquear o app".
struct CalculatorEngineTests {
    static let brazil = NumberStyle.brazil
    static let english = NumberStyle(decimal: ".", groupSeparator: ",", locale: Locale(identifier: "en_US"))

    struct Run {
        var display: String
        var verdict: CalculatorEngine.Verdict?
        var engine: CalculatorEngine
    }

    /// As teclas do teste do prototipo, separadas por espaco.
    static func run(_ sequence: String, style: NumberStyle = brazil, lengths: Set<Int> = [6]) -> Run {
        var engine = CalculatorEngine()
        var verdict: CalculatorEngine.Verdict?
        for key in sequence.split(separator: " ") {
            switch key {
            case "+": engine.apply(.add)
            case "−": engine.apply(.subtract)
            case "×": engine.apply(.multiply)
            case "÷": engine.apply(.divide)
            case "=": verdict = engine.equals(pinLengths: lengths)
            case "%": engine.percent()
            case "±": engine.toggleSign()
            case ",": engine.decimalPoint()
            case "AC": engine.clear()
            case "C": engine.clearEntry()
            case "⌫": engine.backspace()
            default:
                guard let digit = Int(key), (0...9).contains(digit) else {
                    Issue.record("tecla \(key)")
                    continue
                }
                engine.digit(digit)
            }
        }
        return Run(display: engine.display(style: style) ?? "Erro", verdict: verdict, engine: engine)
    }

    static func digits(_ number: String) -> String { number.map(String.init).joined(separator: " ") }

    // MARK: Os 27 casos de conta


    @Test(arguments: calculatorArithmetic)
    func arithmetic(_ testCase: (String, String, String)) {
        #expect(Self.run(testCase.1).display == testCase.2, "\(testCase.0)")
    }

    @Test func englishSeparators() {
        #expect(Self.run("1 2 3 4 , 5", style: Self.english).display == "1,234.5")
        #expect(Self.run("1 , 5 + 1 , 5 =", style: Self.english).display == "3")
        #expect(Self.run("1 ÷ 7 =", style: Self.english).display == "0.1428571428571429")
        #expect(Self.run("5 − 8 =").display == "−3")
    }

    // MARK: Os 10 casos do gatilho


    @Test(arguments: calculatorTrigger)
    func trigger(_ testCase: (String, String, Bool)) {
        let run = Self.run(testCase.1)
        if case .pin? = run.verdict { #expect(testCase.2, "\(testCase.0)") } else { #expect(!testCase.2, "\(testCase.0)") }
    }

    @Test func numberAloneShowsItself() {
        // PIN errado ou certo, o visor mostra o proprio numero, e a linha da conta fica vazia: o PIN
        // nunca aparece nela.
        let run = Self.run(Self.digits("012345") + " =")
        #expect(run.display == "12.345")
        #expect(run.engine.expression(style: Self.brazil) == "")
        #expect(Self.run(Self.digits("147258") + " =").display == "147.258")
        #expect(Self.run("2 + 3 =").engine.expression(style: Self.brazil) == "2 + 3 =")
        #expect(Self.run("1 2 ×").engine.expression(style: Self.brazil) == "12 ×")
    }

    @Test func fourDigitPINAndTwoLengths() {
        if case .pin(let n)? = Self.run("2 0 2 6 =", lengths: [4]).verdict { #expect(n == 4) } else { Issue.record("4 digitos") }
        if case .pin? = Self.run("2 0 2 6 =", lengths: [6]).verdict { Issue.record("4 digitos com PIN de 6") }
        if case .pin(let n)? = Self.run(Self.digits("202611") + " =", lengths: [4, 6]).verdict { #expect(n == 6) } else { Issue.record("dois tamanhos") }
    }

    @Test func errorClearsTheTrigger() {
        if case .pin? = Self.run("7 ÷ 0 = " + Self.digits("14725") + " =").verdict { Issue.record("5 digitos") }
        if case .pin? = Self.run("7 ÷ 0 = " + Self.digits("147258") + " =").verdict {} else { Issue.record("depois do Erro, 6 digitos sao tentativa") }
    }

    // MARK: O buffer cru

    @Test @MainActor func gateKeepsRawDigits() {
        let gate = CalculatorGate()
        for d in [0, 1, 2, 3, 4, 5] { _ = gate.press(.digit(d), pinLengths: { [6] }) }
        #expect(gate.heldDigits == 6)
        let attempt = gate.press(.equals, pinLengths: { [6] })
        let bytes = attempt?.withUnsafeBytes { Array($0) }
        #expect(bytes == Array("012345".utf8))
        #expect(gate.heldDigits == 0)
        #expect(gate.engine.display(style: Self.brazil) == "12.345")
        attempt?.wipe()
    }

    @Test @MainActor func gateWipesOnOtherKeys() {
        let gate = CalculatorGate()
        for d in [1, 4, 7] { _ = gate.press(.digit(d), pinLengths: { [6] }) }
        _ = gate.press(.decimal, pinLengths: { [6] })
        #expect(gate.heldDigits == 0)
        for d in [2, 5, 8] { _ = gate.press(.digit(d), pinLengths: { [6] }) }
        #expect(gate.heldDigits == 0, "depois da virgula, nada mais conta ate AC, C ou resultado")
        #expect(gate.press(.equals, pinLengths: { [6] }) == nil)
        _ = gate.press(.clear, pinLengths: { [6] })
        _ = gate.press(.clear, pinLengths: { [6] })
        for d in [1, 4, 7, 2, 5, 8, 9] { _ = gate.press(.digit(d), pinLengths: { [6] }) }
        #expect(gate.press(.equals, pinLengths: { [6] }) == nil, "7 digitos nunca sao tentativa")
    }

    @Test @MainActor func gateIgnoresSecondAttemptWhileChecking() {
        let gate = CalculatorGate()
        gate.checking = true
        for d in [1, 4, 7, 2, 5, 8] { _ = gate.press(.digit(d), pinLengths: { [6] }) }
        #expect(gate.press(.equals, pinLengths: { [6] }) == nil)
        #expect(gate.heldDigits == 0)
        #expect(gate.engine.display(style: Self.brazil) == "147.258")
        gate.reset()
        #expect(gate.engine.display(style: Self.brazil) == "0")
    }

    // MARK: Bloquear o app

    @Test func autoLockOptions() {
        #expect(AutoLockPolicy.calculatorOptions == [0, 10, 30, 60, 120])
        #expect(AutoLockPolicy.options == [0, 10, 30, 60, 120, 300, 600])
        // As cinco opcoes do modo calculadora: dentro do prazo a carteira continua; fora, tranca.
        for seconds in AutoLockPolicy.calculatorOptions {
            #expect(AutoLockPolicy.effective(seconds, calculator: true) == seconds)
            #expect(AutoLockPolicy.locksOnBackground(seconds, calculator: true) == (seconds == 0))
            #expect(AutoLockPolicy.locksOnReturn(away: Double(seconds), seconds: seconds, calculator: true))
            if seconds > 0 { #expect(!AutoLockPolicy.locksOnReturn(away: Double(seconds) - 0.5, seconds: seconds, calculator: true)) }
        }
        // Quem escolheu 5 ou 10 minutos fora do modo continua com a escolha; com o modo, vale 2 minutos.
        #expect(AutoLockPolicy.effective(600, calculator: false) == 600)
        #expect(AutoLockPolicy.effective(600, calculator: true) == 120)
        #expect(AutoLockPolicy.locksOnReturn(away: 121, seconds: 600, calculator: true))
        #expect(!AutoLockPolicy.locksOnBackground(0, calculator: false), "fora do modo, o prazo conta na volta, como antes")
        // Um valor de versao anterior (15 minutos) vale como o maior.
        #expect(AutoLockPolicy.effective(900, calculator: false) == 600)
        #expect(AutoLockPolicy.label(0) == String(localized: "Assim que sair do app"))
    }
}
