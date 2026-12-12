import CryptoKit
import EscaliburCore
import EscaliburKeys
import Foundation
import SwiftUI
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
    ("1472589 ⌫ = (o apagar tira o dígito a mais)", CalculatorEngineTests.digits("1472589") + " ⌫ =", true),
    ("147258 ± ± = (sinal)", CalculatorEngineTests.digits("147258") + " ± ± =", false),
    ("1 , AC 147258 = (AC zera o buffer)", "1 , AC " + CalculatorEngineTests.digits("147258") + " =", true),
    ("147258 = = (o segundo não é tentativa)", CalculatorEngineTests.digits("147258") + " = =", false),
]

/// O apagar com so digitos: tira a ultima tecla e a tentativa continua valendo.
private let calculatorBackspaceTrigger: [(String, String, Bool)] = [
    ("147258 9 8 ⌫ ⌫ = (dois a mais)", CalculatorEngineTests.digits("14725898") + " ⌫ ⌫ =", true),
    ("140 ⌫ 7258 = (erro no meio, apaga e redigita)", "1 4 0 ⌫ 7 2 5 8 =", true),
    ("14725 0 ⌫ ⌫ 58 = (apaga dois do fim e redigita)", CalculatorEngineTests.digits("147250") + " ⌫ ⌫ 5 8 =", true),
    ("0123456 ⌫ = (zero à esquerda)", CalculatorEngineTests.digits("0123456") + " ⌫ =", true),
    ("147258 ⌫ = (5 dígitos)", CalculatorEngineTests.digits("147258") + " ⌫ =", false),
    ("147 ⌫ ⌫ ⌫ = (apagou tudo)", "1 4 7 ⌫ ⌫ ⌫ =", false),
    ("147 , ⌫ 258 = (vírgula, mesmo apagada)", "1 4 7 , ⌫ 2 5 8 =", false),
    ("147258 + ⌫ = (operador)", CalculatorEngineTests.digits("147258") + " + ⌫ =", false),
    ("147258 ± ⌫ ⌫ 8 = (sinal)", CalculatorEngineTests.digits("147258") + " ± ⌫ ⌫ 8 =", false),
    ("147258 % ⌫ = (porcentagem)", CalculatorEngineTests.digits("147258") + " % ⌫ =", false),
    ("5 + 147258 9 ⌫ = (conta pendente)", "5 + " + CalculatorEngineTests.digits("1472589") + " ⌫ =", false),
    ("5 + 3 = 1472589 ⌫ = (depois de resultado)", "5 + 3 = " + CalculatorEngineTests.digits("1472589") + " ⌫ =", true),
    ("7 ÷ 0 = ⌫ 147258 = (o apagar no Erro recomeça)", "7 ÷ 0 = ⌫ " + CalculatorEngineTests.digits("147258") + " =", true),
    ("5 + 3 = ⌫ 147258 = (apagar depois do resultado não anula)", "5 + 3 = ⌫ " + CalculatorEngineTests.digits("147258") + " =", true),
    ("147 ⌫ ⌫ ⌫ ⌫ 147258 = (apagar a mais não anula)", "1 4 7 ⌫ ⌫ ⌫ ⌫ " + CalculatorEngineTests.digits("147258") + " =", true),
    ("⌫ 147258 = (apagar com o visor zerado)", "⌫ " + CalculatorEngineTests.digits("147258") + " =", true),
]

/// O motor da calculadora contra os 37 casos do motor de referencia do prototipo aprovado
/// (`teste-calc.js`: 27 de conta e 10 do gatilho do PIN; o "1472589 ⌫ =" virou tentativa em
/// 08/12/2026, o apagar so com digitos tira a ultima tecla), o `CalculatorGate` com os digitos
/// crus e uma chance por abertura (10/12/2026, os mesmos casos do `CalculatorPINGate` do Kit), e
/// o prazo de "Bloquear o app".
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

    // MARK: O apagar no gatilho

    @Test(arguments: calculatorBackspaceTrigger)
    func backspaceTrigger(_ testCase: (String, String, Bool)) {
        let run = Self.run(testCase.1)
        if case .pin(let n)? = run.verdict {
            #expect(testCase.2, "\(testCase.0)")
            #expect(n == 6, "\(testCase.0)")
        } else {
            #expect(!testCase.2, "\(testCase.0)")
        }
    }

    @Test func backspaceWithLeadingZeros() {
        // O visor e as teclas sem os zeros da esquerda; apagar tira a ultima tecla e o ultimo digito do visor.
        let cases: [(String, String, Int)] = [
            ("0 ⌫", "0", 0),
            ("0 0 ⌫", "0", 1),
            ("0 1 ⌫", "0", 1),
            ("0 0 1 ⌫", "0", 2),
            ("1 0 ⌫", "1", 1),
            (Self.digits("012345") + " ⌫", "1.234", 5),
            (Self.digits("0123456") + " ⌫", "12.345", 6),
        ]
        for (sequence, display, count) in cases {
            let run = Self.run(sequence)
            #expect(run.display == display, "\(sequence)")
            #expect(run.engine.pure, "\(sequence)")
            #expect(run.engine.keyCount == count, "\(sequence)")
        }
        // "-0" so vem do ±, que ja anulou a tentativa: o apagar nao a ressuscita.
        let negative = Self.run("± ⌫ ⌫")
        #expect(!negative.engine.pure)
        if case .pin? = Self.run("1 ± ⌫ ⌫ " + Self.digits("147258") + " =").verdict { Issue.record("depois do ±") }
        let run = Self.run(Self.digits("0123456") + " ⌫ =")
        #expect(run.display == "12.345")
        #expect(run.engine.expression(style: Self.brazil) == "")
    }

    @Test func digitsBeyondTheDisplay() {
        // O 17o digito nao entra no visor: a tentativa morre e a contagem nao anda.
        let full = Self.run(Self.digits("1234567890123456"))
        #expect(full.engine.pure)
        #expect(full.engine.keyCount == 16)
        let beyond = Self.run(Self.digits("12345678901234567"))
        #expect(beyond.display == "1.234.567.890.123.456")
        #expect(!beyond.engine.pure)
        #expect(beyond.engine.keyCount == 16)
        let back = Self.run(Self.digits("12345678901234567") + String(repeating: " ⌫", count: 11) + " =")
        if case .pin? = back.verdict { Issue.record("17 digitos e 11 apagar") }
        // Zeros a esquerda nao ocupam o visor: todos contam.
        let zeros = Self.run(Array(repeating: "0", count: 20).joined(separator: " "))
        #expect(zeros.display == "0")
        #expect(zeros.engine.pure)
        #expect(zeros.engine.keyCount == 20)
    }

    /// Sequencias de digitos e apagar sorteadas (semente fixa) contra um modelo: enquanto `pure`, a
    /// contagem e as teclas que sobram, e o visor e elas sem os zeros da esquerda.
    @Test func backspaceKeepsCountAndDisplayTogether() {
        var seed: UInt64 = 0x5EED_CA1C
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(bound))
        }
        for _ in 0..<400 {
            var engine = CalculatorEngine()
            var model: [Int] = []
            var modelPure = true
            for _ in 0..<(1 + next(24)) {
                if next(3) == 0 {
                    engine.backspace()
                    if modelPure, !model.isEmpty { model.removeLast() }
                } else {
                    let d = next(10) < 3 ? 0 : next(10)
                    let shown = model.drop { $0 == 0 }.count
                    let counted = engine.digit(d)
                    if modelPure, shown < CalculatorEngine.maxDigits { model.append(d) } else { modelPure = false }
                    #expect(counted == modelPure)
                }
                #expect(engine.pure == modelPure)
                guard modelPure else { continue }
                #expect(engine.keyCount == model.count)
                let text = String(model.drop { $0 == 0 }.map { Character(String($0)) })
                #expect(engine.displayRaw == (text.isEmpty ? "0" : text))
            }
            let verdict = engine.equals(pinLengths: [4, 6])
            if modelPure, [4, 6].contains(model.count) { #expect(verdict == .pin(length: model.count)) } else if case .pin = verdict { Issue.record("tentativa sem o modelo") }
        }
    }

    // MARK: O portao: uma chance por abertura (pedido do dono, 10/12/2026)

    /// A tecla do teste do prototipo.
    static func key(_ token: Substring) -> CalculatorKey {
        switch token {
        case "+": return .op(.add)
        case "−": return .op(.subtract)
        case "×": return .op(.multiply)
        case "÷": return .op(.divide)
        case "=": return .equals
        case "%": return .percent
        case "±": return .sign
        case ",": return .decimal
        case "AC", "C": return .clear
        case "⌫": return .back
        default: return .digit(Int(token) ?? 0)
        }
    }

    /// As teclas da sequencia no portao; devolve, para cada "=", os bytes da tentativa (nil quando foi so conta). A cada
    /// tecla, confere o buffer: desarmado, vazio; armado, exatamente os digitos contados desde a abertura.
    @MainActor
    static func press(_ gate: CalculatorGate, _ sequence: String, lengths: Set<Int> = [6]) -> [[UInt8]?] {
        var attempts: [[UInt8]?] = []
        for token in sequence.split(separator: " ") {
            let attempt = gate.press(Self.key(token), pinLengths: { lengths })
            if token == "=" { attempts.append(attempt?.withUnsafeBytes { Array($0) }) } else { #expect(attempt == nil, "\(sequence)") }
            attempt?.wipe()
            if gate.armed {
                #expect(gate.engine.pure, "\(sequence)")
                #expect(gate.heldDigits == gate.engine.keyCount, "\(sequence)")
            } else {
                #expect(gate.heldDigits == 0, "desarmado, o buffer fica vazio: \(sequence)")
            }
        }
        return attempts
    }

    /// Todas as tentativas de uma sequencia, sem os "=" que foram so conta.
    @MainActor
    static func attempts(_ gate: CalculatorGate, _ sequence: String, lengths: Set<Int> = [6]) -> [[UInt8]] {
        Self.press(gate, sequence, lengths: lengths).compactMap { $0 }
    }

    @Test @MainActor func gateKeepsRawDigits() {
        let gate = CalculatorGate()
        #expect(gate.armed, "o portao nasce armado")
        #expect(Self.press(gate, Self.digits("012345")) == [])
        #expect(gate.heldDigits == 6)
        #expect(Self.press(gate, "=") == [Array("012345".utf8)])
        #expect(gate.heldDigits == 0)
        #expect(!gate.armed, "depois do \"=\" da tentativa, o portao desarma")
        #expect(gate.engine.display(style: Self.brazil) == "12.345")
    }

    /// (e) e (f): todo tamanho de PIN aceito, tambem o que comeca com 0, e os dois tamanhos juntos (troca de PIN
    /// interrompida).
    @Test @MainActor func gateEveryPINLengthAndLeadingZeros() {
        for length in PINPolicy.lengths {
            for pin in [String(repeating: "0", count: length), "0" + String("123456789".prefix(length - 1)), String("147258369".prefix(length))] {
                #expect(Self.attempts(CalculatorGate(), Self.digits(pin) + " =", lengths: [length]) == [Array(pin.utf8)], "\(pin)")
            }
            #expect(Self.attempts(CalculatorGate(), Self.digits(String("1472583690".prefix(length - 1))) + " =", lengths: [length]) == [], "\(length - 1)")
            #expect(Self.attempts(CalculatorGate(), Self.digits(String("1472583690".prefix(length + 1))) + " =", lengths: [length]) == [], "\(length + 1)")
        }
        let both = Set(PINPolicy.lengths)
        #expect(Self.attempts(CalculatorGate(), "0 1 2 3 =", lengths: both) == [Array("0123".utf8)])
        #expect(Self.attempts(CalculatorGate(), Self.digits("012345") + " =", lengths: both) == [Array("012345".utf8)])
        #expect(Self.attempts(CalculatorGate(), Self.digits("01234") + " =", lengths: both) == [])
        // O digito alem do maior PIN desarma na hora, antes do "=".
        let full = CalculatorGate()
        _ = Self.press(full, Self.digits("0123456"), lengths: both)
        #expect(!full.armed)
        #expect(full.heldDigits == 0)
    }

    /// O exemplo do dono: PIN 1234. "8 1 2 3 4 =" gasta a unica chance; depois disso, o PIN certo nao abre, com C ou
    /// sem C. Sair do app e voltar (o `reset`) arma de novo, e ai o PIN abre.
    @Test @MainActor func gateOwnerExample() {
        let gate = CalculatorGate()
        #expect(Self.attempts(gate, "8 1 2 3 4 =", lengths: [4]) == [])
        #expect(gate.engine.display(style: Self.brazil) == "81.234")
        #expect(Self.attempts(gate, "1 2 3 4 =", lengths: [4]) == [])
        #expect(Self.attempts(gate, "C 1 2 3 4 =", lengths: [4]) == [])
        #expect(Self.attempts(gate, "AC AC 1 2 3 4 =", lengths: [4]) == [])
        #expect(Self.attempts(gate, "⌫ ⌫ ⌫ ⌫ ⌫ 1 2 3 4 =", lengths: [4]) == [])
        gate.reset()
        #expect(gate.armed)
        #expect(gate.engine.display(style: Self.brazil) == "0")
        #expect(Self.attempts(gate, "1 2 3 4 =", lengths: [4]) == [Array("1234".utf8)])
        #expect(Self.attempts(gate, "1 2 3 4 =", lengths: [4]) == [], "a chance desta abertura ja foi")
    }

    /// (a) Minutos de conta de verdade, com muitos "=" e numeros do tamanho do PIN: nenhuma tentativa, e o buffer vazio.
    @Test @MainActor func gateLongUseNeverAttempts() {
        var seed: UInt64 = 0xCA1C_D0D0
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(bound))
        }
        let others = ["+", "−", "×", "÷", "%", "±", ",", "C", "AC", "⌫", "="]
        // A primeira coisa que a pessoa faz e uma conta (ou um "=" sozinho, ou um AC); depois, de tudo um pouco.
        for opening in ["1 2 + 3 =", "=", "AC", "5 ⌫", "1 4 7 2 5", "1 4 7 2 5 8 9", "+", ","] {
            let gate = CalculatorGate()
            #expect(Self.attempts(gate, opening, lengths: [4, 6]) == [], "\(opening)")
            #expect(!gate.armed || opening == "1 4 7 2 5", "\(opening)")
            if gate.armed { _ = Self.press(gate, "+", lengths: [4, 6]) }
            var sequence: [String] = []
            for _ in 0..<400 {
                switch next(4) {
                case 0:
                    // Um numero do tamanho de um PIN e o "=", com ou sem C antes: o que mais pareceria tentativa.
                    let length = [4, 6][next(2)]
                    if next(2) == 0 { sequence.append(["C", "AC"][next(2)]) }
                    sequence += (0..<length).map { _ in String(next(10)) }
                    sequence.append("=")
                    if next(3) == 0 { sequence.append("=") }
                case 1:
                    sequence += (0..<(1 + next(8))).map { _ in String(next(10)) }
                default:
                    sequence.append(others[next(others.count)])
                }
            }
            #expect(Self.attempts(gate, sequence.joined(separator: " "), lengths: [4, 6]) == [], "\(opening)")
            #expect(!gate.armed)
            #expect(gate.heldDigits == 0)
        }
    }

    /// (b) Nenhum jeito de tirar mais de uma tentativa de uma abertura, nem de recuperar a chance gasta.
    @Test @MainActor func gateAtMostOneAttemptPerOpening() {
        let pin = Self.digits("147258")
        let cases: [(String, Int)] = [
            (pin + " =", 1),
            (pin + " = =", 1),
            (pin + " = " + pin + " =", 1),
            (pin + " = C " + pin + " =", 1),
            (pin + " = AC AC " + pin + " =", 1),
            (pin + " = ⌫ " + pin + " =", 1),
            (pin + " = + " + pin + " =", 1),
            ("C " + pin + " =", 0),
            ("AC " + pin + " =", 0),
            ("⌫ " + pin + " =", 0),
            ("= " + pin + " =", 0),
            ("+ " + pin + " =", 0),
            (", " + pin + " =", 0),
            ("± " + pin + " =", 0),
            ("% " + pin + " =", 0),
            ("1 4 7 = " + pin + " =", 0),
            ("1 4 7 C " + pin + " =", 0),
            ("1 4 7 2 5 8 9 ⌫ =", 0),
            ("1 4 7 2 5 9 ⌫ 8 =", 0),
            ("1 4 7 ⌫ ⌫ ⌫ " + pin + " =", 0),
            (pin + " + ⌫ =", 0),
            (pin + " , =", 0),
            ("7 ÷ 0 = " + pin + " =", 0),
            ("5 + 3 = " + pin + " =", 0),
            ("1 4 7 2 5 8 0 = " + pin + " =", 0),
        ]
        for (sequence, expected) in cases {
            let gate = CalculatorGate()
            #expect(Self.attempts(gate, sequence).count == expected, "\(sequence)")
            #expect(!gate.armed, "\(sequence)")
            #expect(gate.heldDigits == 0, "\(sequence)")
        }
    }

    /// (b) Uma tecla durante a conferencia: o "=" da tentativa ja desarmou, e o "=" de um portao rearmado no meio de uma
    /// conferencia e ignorado e tambem gasta a chance.
    @Test @MainActor func gateKeysWhileChecking() {
        let gate = CalculatorGate()
        #expect(Self.attempts(gate, Self.digits("147258") + " =").count == 1)
        gate.checking = true
        #expect(Self.attempts(gate, Self.digits("147258") + " = " + Self.digits("147258") + " =") == [])
        gate.reset()
        #expect(gate.armed)
        #expect(Self.attempts(gate, Self.digits("147258") + " =") == [], "conferencia em curso: ignorado")
        #expect(!gate.armed)
        #expect(gate.engine.display(style: Self.brazil) == "147.258")
        gate.checking = false
        #expect(Self.attempts(gate, Self.digits("147258") + " =") == [], "a chance desta abertura ja foi")
    }

    /// (c) So o `reset` arma: nenhuma tecla, nenhuma combinacao, nenhuma quantidade.
    @Test @MainActor func gateOnlyResetRearms() {
        let gate = CalculatorGate()
        _ = Self.press(gate, "AC")
        #expect(!gate.armed)
        let keys = ["0", "1", "9", "+", "−", "×", "÷", "%", "±", ",", "C", "AC", "⌫", "="]
        for first in keys {
            for second in keys {
                _ = Self.press(gate, first + " " + second)
                #expect(!gate.armed, "\(first) \(second)")
                #expect(gate.heldDigits == 0, "\(first) \(second)")
            }
        }
        _ = Self.press(gate, "7 ÷ 0 = AC AC C ⌫ ⌫ = = =")
        #expect(!gate.armed)
        gate.reset()
        #expect(gate.armed)
        #expect(gate.heldDigits == 0)
    }

    /// (d) Toda tecla que desarma zera o buffer na hora, com os digitos que ele guardava.
    @Test @MainActor func gateDisarmWipesTheBuffer() {
        for key in ["+", "−", "×", "÷", "%", "±", ",", "C", "AC", "⌫", "=", "7"] {
            let gate = CalculatorGate()
            _ = Self.press(gate, Self.digits("147258"))
            #expect(gate.heldDigits == 6)
            _ = Self.press(gate, key)
            #expect(!gate.armed, "\(key)")
            #expect(gate.heldDigits == 0, "\(key)")
        }
    }

    /// O visor e o mesmo armado ou desarmado: o mesmo motor, tecla por tecla, e a tentativa nao muda a tela.
    @Test @MainActor func gateDisplayIsTheSameArmedOrNot() {
        for sequence in calculatorArithmetic.map(\.1) + calculatorTrigger.map(\.1) + calculatorBackspaceTrigger.map(\.1) + [Self.digits("147258") + " ="] {
            let armed = CalculatorGate()
            let disarmed = CalculatorGate()
            // O AC num portao novo deixa o motor igual ao de um novo, e gasta a chance.
            _ = Self.press(disarmed, "AC")
            #expect(!disarmed.armed)
            for token in sequence.split(separator: " ") {
                armed.press(Self.key(token), pinLengths: { [6] })?.wipe()
                disarmed.press(Self.key(token), pinLengths: { [6] })?.wipe()
                #expect(armed.engine == disarmed.engine, "\(sequence)")
            }
        }
    }

    @Test @MainActor func gateRefusesDigitOutOfRange() {
        let gate = CalculatorGate()
        #expect(gate.press(.digit(10), pinLengths: { [6] }) == nil)
        #expect(gate.press(.digit(-1), pinLengths: { [6] }) == nil)
        #expect(gate.heldDigits == 0)
        #expect(gate.engine.display(style: Self.brazil) == "0")
    }

    /// Sequencias sorteadas (semente fixa) contra o modelo da regra: tentativa so quando a abertura comeca com N digitos
    /// (N um dos tamanhos) seguidos de "=", e no maximo uma por abertura, com exatamente esses digitos.
    @Test @MainActor func gateMatchesTheModel() {
        var seed: UInt64 = 0xCA1C_0BAC
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(bound))
        }
        let others = ["+", "−", "×", "÷", "%", "±", ",", "C", "AC", "⌫", "="]
        for _ in 0..<600 {
            let gate = CalculatorGate()
            var tokens: [String] = []
            for _ in 0..<(1 + next(20)) {
                tokens.append(next(3) == 0 ? others[next(others.count)] : String(next(10)))
            }
            let prefix = tokens.prefix { $0.count == 1 && $0.first!.isNumber }
            let expected: [[UInt8]]
            if prefix.count < tokens.count, tokens[prefix.count] == "=", [4, 6].contains(prefix.count) {
                expected = [prefix.map { UInt8(0x30 + Int($0)!) }]
            } else {
                expected = []
            }
            #expect(Self.attempts(gate, tokens.joined(separator: " "), lengths: [4, 6]) == expected, "\(tokens)")
        }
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

/// Travar fecha o que estava por cima da carteira (relato do dono, 10/12/2026): o estado que reapresentaria uma tela depois
/// do PIN sai, e a capa so sai da tela com a tela limpa.
@MainActor
struct LockClosesScreensTests {
    @Test("Travar zera o envio e o envelope do Router e a tela do link da fria; a aba e as pilhas ficam")
    func lockClosesRouterAndColdLink() throws {
        let session = AppSession()
        let router = Router()
        session.onLockCloses = { [router] in router.closeOnLock() }
        session.openForTesting(key: SymmetricKey(size: .bits256), metadata: Metadata())
        router.tab = .market
        router.walletPath.append("detalhe")
        router.present(.send(nil))
        router.incomingEnvelope = URL(fileURLWithPath: "/tmp/carteira.esclbr")
        ColdOpenRequests.shared.present(.open)
        defer { ColdOpenRequests.shared.presented = nil }

        session.lock(animated: false)

        #expect(session.phase == .locked)
        #expect(router.flow == nil, "o envio reabriria depois do PIN")
        #expect(router.incomingEnvelope == nil, "o envelope reabriria depois do PIN")
        #expect(ColdOpenRequests.shared.presented == nil, "a tela do link da fria ficaria por cima da calculadora")
        #expect(router.tab == .market)
        #expect(router.walletPath.count == 1)
    }

    @Test("Ir para o fundo sem travar (dentro do prazo) nao fecha nada: a carteira volta como estava")
    func backgroundWithoutLockKeepsScreens() {
        let session = AppSession()
        let router = Router()
        session.onLockCloses = { [router] in router.closeOnLock() }
        session.openForTesting(key: SymmetricKey(size: .bits256), metadata: Metadata())
        session.metadata.settings.autoLockSeconds = 60
        router.present(.send(nil))
        session.scenePhaseChanged(.background)
        #expect(session.phase == .unlocked)
        #expect(router.flow != nil)
    }

    @Test("A capa: sem trava ou destravada sai ja; travada, so com a tela limpa, e nunca fica presa")
    func shieldLift() {
        // Sem trava desde a capa (a volta dentro do prazo): sai ja, com o que estiver aberto.
        #expect(ShieldLift.decide(walletOpen: true, sweepPending: false, screenClear: false, waited: 0) == .lowerNow)
        #expect(ShieldLift.decide(walletOpen: false, sweepPending: false, screenClear: false, waited: 0) == .lowerNow)
        // Destravada e na frente: sai sempre, na hora, qualquer que seja o resto (nunca cobre a carteira em uso).
        for pending in [false, true] {
            for clear in [false, true] {
                for waited in [0.0, 1.0, 5.0, 60.0] {
                    #expect(ShieldLift.decide(walletOpen: true, sweepPending: pending, screenClear: clear, waited: waited) == .lowerNow)
                }
            }
        }
        // Travada: com a tela limpa, na volta seguinte do laco; com algo por cima, varre e espera ate o prazo.
        #expect(ShieldLift.decide(walletOpen: false, sweepPending: true, screenClear: true, waited: 0) == .lowerNextTurn)
        #expect(ShieldLift.decide(walletOpen: false, sweepPending: true, screenClear: false, waited: 0) == .sweepAndWait)
        #expect(ShieldLift.decide(walletOpen: false, sweepPending: true, screenClear: false, waited: 1.9) == .sweepAndWait)
        // Depois do prazo, nunca presa: esconde o que sobrou e sai.
        #expect(ShieldLift.decide(walletOpen: false, sweepPending: true, screenClear: false, waited: ShieldLift.limit) == .hideLeftoversAndLower)
        #expect(ShieldLift.decide(walletOpen: false, sweepPending: true, screenClear: false, waited: 600) == .hideLeftoversAndLower)
    }

    @Test("A capa fica acima do teclado do iPhone, da trava de versao e da janela do PIN")
    func shieldLevel() {
        #expect(PrivacyShield.level.rawValue > 10_000_000)
        #expect(PrivacyShield.level.rawValue > (UIWindow.Level.alert + 2).rawValue)
    }
}
