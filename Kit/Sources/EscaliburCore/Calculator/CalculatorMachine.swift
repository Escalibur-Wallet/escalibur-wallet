import Foundation

/// O motor da calculadora do modo calculadora no nucleo, para o Android (o iOS ainda usa a copia
/// dele, `App/EscaliburWallet/Features/Calculator/CalculatorEngine.swift`, com o mesmo codigo):
/// a mesma aritmetica em `Decimal`, os mesmos 37 casos do prototipo aprovado (`teste-calc.js`) nos
/// testes do Kit. Nome proprio para nao colidir com o tipo do app no alvo de testes do iOS, que
/// importa os dois modulos.
///
/// O motor: puro, em `Decimal` (38 digitos; `Double` erra
/// 0,1 + 0,2), sem tela, sem disco e sem estado fora dele. Porte do motor de referencia do
/// prototipo aprovado (`calc.js`, os 37 casos de `teste-calc.js`; ESPECIFICACAO.md, "Aritmetica").
///
/// Regras de calculadora comum de celular:
/// - precedencia: 2 + 3 × 4 = 14;
/// - trocar de operador substitui o pendente (5 + × 2 = 10);
/// - "=" repetido repete a ultima operacao (2 + 3 = = da 8); numero novo depois de um resultado
///   comeca do zero e esquece a repeticao;
/// - "2 + =" usa o proprio numero (da 4);
/// - "a + b %" da a + a·b/100; "b %" sozinho (ou com × e ÷) da b/100;
/// - divisao por zero e estouro: Erro; a proxima tecla recomeca;
/// - ate 16 digitos na entrada; resultado alem de 16 digitos, ou menor que 1e-9, em notacao
///   cientifica com mantissa de ate 10 digitos.
///
/// O gatilho do PIN (projeto, parte B): o veredito do "=" diz se, desde o ultimo AC ou C ou o
/// ultimo resultado, as unicas teclas tocadas foram digitos e o apagar, sobram exatamente N
/// digitos (o apagar tira o ultimo) e nao ha conta pendente. Quem decide se e tentativa e o
/// `CalculatorPINGate`: so o primeiro "=" de cada abertura, com so digitos antes dele (10/12/2026).
/// O motor so conta e diz; os digitos crus moram no `CalculatorPINGate`, num `SecureBytes`, nunca aqui nem no texto
/// do visor.
public struct CalculatorMachine: Equatable, Sendable {
    public enum Operator: String, Equatable, Sendable {
        case add = "+", subtract = "−", multiply = "×", divide = "÷"
        var precedence: Int { self == .add || self == .subtract ? 1 : 2 }
    }

    /// Por que o "=" foi conta e nao tentativa (para os testes; a tela nao mostra nada disso).
    public enum Reason: Equatable, Sendable { case error, otherKey, pending, empty, repeating, length(Int) }

    public enum Verdict: Equatable, Sendable {
        /// Tentativa de PIN com `length` digitos, os que o `CalculatorPINGate` guardou.
        case pin(length: Int)
        case calc(Reason)
    }

    public static let maxDigits = 16
    public static let significant = 38

    private enum Token: Equatable {
        case number(Decimal)
        case op(Operator)
    }

    /// Ja confirmado: [n, op, n, op] (termina em operador) ou vazio.
    private var tokens: [Token] = []
    /// O operando em digitacao, em texto canonico ("12.5", "-0", "0.").
    private var current: String?
    /// O operando calculado (depois de % ou ± sobre um resultado).
    private var currentValue: Decimal?
    /// O operando atual aceita mais digitos.
    private var editable = false
    /// O numero mostrado quando nao ha operando atual.
    private var shown: Decimal = 0
    private var afterEquals = false
    private var last: (op: Operator, operand: Decimal)?
    public private(set) var isError = false
    private var lastExpression: [Token] = []

    /// So digitos desde o ultimo AC, C ou resultado, e quantos.
    public private(set) var pure = true
    public private(set) var keyCount = 0

    public static func == (a: CalculatorMachine, b: CalculatorMachine) -> Bool {
        a.tokens == b.tokens && a.current == b.current && a.currentValue == b.currentValue && a.editable == b.editable
            && a.shown == b.shown && a.afterEquals == b.afterEquals && a.last?.op == b.last?.op && a.last?.operand == b.last?.operand
            && a.isError == b.isError && a.lastExpression == b.lastExpression && a.pure == b.pure && a.keyCount == b.keyCount
    }

    // MARK: Teclas

    /// AC: apaga tudo.
    public init() {}

    public mutating func clear() {
        tokens = []
        current = nil
        currentValue = nil
        editable = false
        shown = 0
        afterEquals = false
        last = nil
        isError = false
        lastExpression = []
        resetKeys()
    }

    private mutating func resetKeys() {
        pure = true
        keyCount = 0
    }

    /// Devolve se o digito entrou na contagem do gatilho (o `CalculatorPINGate` guarda o cru so entao).
    /// Enquanto `pure`, `keyCount` e exatamente o numero de teclas de digito da entrada atual.
    @discardableResult
    public mutating func digit(_ d: Int) -> Bool {
        precondition((0...9).contains(d))
        let char = String(d)
        if isError { clear() }
        guard let text = current, editable else {
            startOperand()
            current = char
            currentValue = nil
            editable = true
            if pure { keyCount += 1 }
            return pure
        }
        guard text.filter({ ("0"..."9").contains($0) }).count < Self.maxDigits else {
            // O digito nao entra no visor: nao e PIN, e a contagem nao se descola das teclas.
            pure = false
            return false
        }
        if text == "0" {
            current = char
        } else if text == "-0" {
            current = "-" + char
        } else {
            current = text + char
        }
        if pure { keyCount += 1 }
        return pure
    }

    public mutating func decimalPoint() {
        if isError { clear() }
        pure = false
        guard let text = current, editable else {
            startOperand()
            current = "0."
            currentValue = nil
            editable = true
            return
        }
        if !text.contains(".") { current = text + "." }
    }

    /// Apagar. So com digitos desde o ultimo AC, C ou resultado, tira o ultimo digito do visor e a
    /// ultima tecla da contagem, e o veredito do "=" ainda pode ser `.pin` (o `CalculatorPINGate`
    /// desarma no apagar: no modo calculadora, apagar gasta a chance da abertura). O visor e as teclas andam juntos: com so digitos, o visor e as teclas sem
    /// os zeros da esquerda ("012345" mostra 12345), e tirar a ultima tecla tira o ultimo digito
    /// do visor ("0" e "00" ficam "0"). Nos outros casos, anula a tentativa, como antes.
    public mutating func backspace() {
        if isError {
            clear()
            return
        }
        let keepsTrigger = pure && editable && current != nil && keyCount > 0
        // Sem digito contado (logo depois de um "=", de AC ou de C) o apagar nao tira nada e nao anula a proxima
        // tentativa: antes, um apagar a mais fazia o "PIN =" seguinte nao contar (relato do dono, 08/12/2026).
        if keepsTrigger { keyCount -= 1 } else if !(pure && keyCount == 0) { pure = false }
        guard var text = current, editable else { return }
        text.removeLast()
        if text.isEmpty { text = "0" }
        if text == "-" { text = "-0" }
        current = text
    }

    /// C: apaga so a entrada e mantem a conta pendente.
    public mutating func clearEntry() {
        if isError {
            clear()
            return
        }
        current = "0"
        currentValue = nil
        editable = true
        resetKeys()
    }

    /// "C" quando ha entrada digitada, "AC" quando nao.
    public var showsClearEntry: Bool { current != nil && !(current == "0" && editable) }

    /// A tecla de apagar do topo: C ou AC, conforme o rotulo.
    public mutating func clearKey() {
        if showsClearEntry { clearEntry() } else { clear() }
    }

    public mutating func toggleSign() {
        if isError { return }
        pure = false
        guard let text = current else {
            if !tokens.isEmpty, !afterEquals {
                current = "-0"
                editable = true
                return
            }
            let value = -shown
            currentValue = value
            current = Self.show(value)
            editable = false
            afterEquals = false
            return
        }
        if editable {
            current = text.hasPrefix("-") ? String(text.dropFirst()) : "-" + text
        } else if let value = currentValue {
            currentValue = -value
            current = Self.show(-value)
        }
    }

    public mutating func percent() {
        if isError { return }
        pure = false
        let x = operand
        let result: Decimal?
        if tokens.count >= 2, case .op(let op) = tokens[tokens.count - 1], op == .add || op == .subtract, case .number(let base) = tokens[tokens.count - 2] {
            result = Self.divide(Self.multiply(base, x), 100)
        } else {
            result = Self.divide(x, 100)
        }
        guard let result else { return }
        currentValue = result
        current = Self.show(result)
        editable = false
        afterEquals = false
    }

    public mutating func apply(_ op: Operator) {
        if isError { return }
        pure = false
        if current == nil {
            if case .op? = tokens.last {
                tokens[tokens.count - 1] = .op(op)
                return
            }
            tokens = [.number(shown)]
        } else {
            tokens.append(.number(operand))
        }
        current = nil
        currentValue = nil
        afterEquals = false
        last = nil
        lastExpression = []
        while tokens.count >= 3, case .op(let pending) = tokens[tokens.count - 2], pending.precedence >= op.precedence,
              case .number(let b) = tokens[tokens.count - 1], case .number(let a) = tokens[tokens.count - 3] {
            tokens.removeLast(3)
            guard let r = Self.apply(a, pending, b) else {
                fail()
                return
            }
            tokens.append(.number(r))
        }
        if case .number(let value)? = tokens.last { shown = value }
        tokens.append(.op(op))
    }

    /// O "=": a conta acontece sempre (o visor mostra o proprio numero num numero sozinho), e o
    /// veredito diz se, alem disso, foi uma tentativa de PIN com um dos tamanhos de `pinLengths`.
    public mutating func equals(pinLengths: Set<Int>) -> Verdict {
        let verdict = self.verdict(pinLengths)
        if isError {
            clear()
            return verdict
        }
        if tokens.isEmpty {
            if current != nil {
                shown = operand
                lastExpression = []
            } else if afterEquals, let last {
                let list: [Token] = [.number(shown), .op(last.op), .number(last.operand)]
                guard let r = Self.apply(shown, last.op, last.operand) else {
                    fail()
                    return verdict
                }
                lastExpression = list
                shown = r
            }
            current = nil
            currentValue = nil
            afterEquals = true
            resetKeys()
            return verdict
        }
        let value = operand
        let list = tokens + [.number(value)]
        if case .op(let op) = list[list.count - 2] { last = (op, value) }
        guard let r = Self.evaluate(list) else {
            fail()
            return verdict
        }
        lastExpression = list
        tokens = []
        current = nil
        currentValue = nil
        shown = r
        afterEquals = true
        resetKeys()
        return verdict
    }

    private func verdict(_ lengths: Set<Int>) -> Verdict {
        if isError { return .calc(.error) }
        if !pure { return .calc(.otherKey) }
        if !tokens.isEmpty { return .calc(.pending) }
        if keyCount == 0 { return .calc(afterEquals ? .repeating : .empty) }
        guard lengths.contains(keyCount) else { return .calc(.length(keyCount)) }
        return .pin(length: keyCount)
    }

    private mutating func fail() {
        isError = true
        tokens = []
        current = nil
        currentValue = nil
        afterEquals = false
        last = nil
        resetKeys()
    }

    private mutating func startOperand() {
        if afterEquals {
            afterEquals = false
            last = nil
            lastExpression = []
        }
    }

    private var operand: Decimal {
        guard let text = current else { return shown }
        return editable ? Self.parse(text) : (currentValue ?? 0)
    }

    // MARK: O que a tela mostra

    /// O numero do visor em texto canonico (ponto decimal, sem separador), ou nil no Erro.
    public var displayRaw: String? {
        if isError { return nil }
        if let current { return current }
        return Self.show(shown)
    }

    /// O operador da conta pendente, aceso na tecla.
    public var pendingOperator: Operator? {
        guard current == nil, case .op(let op)? = tokens.last else { return nil }
        return op
    }

    /// A linha fina acima do visor: so a conta pendente ("12 ×") ou a que acabou de dar
    /// resultado ("12 × 3 ="). Um numero sozinho seguido de "=" nunca aparece ali, para o PIN
    /// nao aparecer nela.
    public func expression(style: NumberStyle) -> String {
        if isError { return "" }
        if afterEquals { return lastExpression.isEmpty ? "" : Self.render(lastExpression, style) + " =" }
        guard !tokens.isEmpty else { return "" }
        var text = Self.render(tokens, style)
        if let current { text += " " + Self.localize(current, style) }
        return text
    }

    /// O visor na regiao: "1.234.567" no Brasil, "1,234,567" nos EUA. Nil no Erro: a tela escreve
    /// "Erro" na lingua do app.
    public func display(style: NumberStyle) -> String? {
        displayRaw.map { Self.localize($0, style) }
    }

    private static func render(_ list: [Token], _ style: NumberStyle) -> String {
        list.map { token in
            switch token {
            case .op(let op): return op.rawValue
            case .number(let value): return localize(show(value), style)
            }
        }.joined(separator: " ")
    }

    /// Texto canonico na regiao: separador de milhar (fora da notacao cientifica), a virgula ou o
    /// ponto da regiao e o sinal de menos tipografico.
    static func localize(_ raw: String, _ style: NumberStyle) -> String {
        var text = raw
        let negative = text.hasPrefix("-")
        if negative { text.removeFirst() }
        var exponent = ""
        if let e = text.firstIndex(of: "e") {
            exponent = String(text[e...])
            text = String(text[..<e])
        }
        let parts = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        var integer = String(parts[0])
        let fraction = parts.count > 1 ? String(parts[1]) : nil
        if exponent.isEmpty { integer = style.group(integer) }
        return (negative ? "−" : "") + integer + (fraction.map { style.decimal + $0 } ?? "") + exponent
    }

    // MARK: Aritmetica

    private static let posix = Locale(identifier: "en_US_POSIX")

    static func parse(_ text: String) -> Decimal {
        var body = text
        let negative = body.hasPrefix("-")
        if negative { body.removeFirst() }
        if body.hasSuffix(".") { body.removeLast() }
        if body.isEmpty { body = "0" }
        let value = Decimal(string: body, locale: posix) ?? 0
        return negative ? -value : value
    }

    static func apply(_ a: Decimal, _ op: Operator, _ b: Decimal) -> Decimal? {
        let result: Decimal?
        switch op {
        case .add: result = checked(a + b)
        case .subtract: result = checked(a - b)
        case .multiply: result = multiply(a, b)
        case .divide: result = divide(a, b)
        }
        guard let result, !tooBig(result) else { return nil }
        return result
    }

    static func multiply(_ a: Decimal, _ b: Decimal) -> Decimal? { checked(a * b) }

    static func divide(_ a: Decimal?, _ b: Decimal) -> Decimal? {
        guard let a, !b.isZero else { return nil }
        return checked(a / b)
    }

    /// O `Decimal` sinaliza estouro com NaN.
    private static func checked(_ value: Decimal) -> Decimal? { value.isNaN ? nil : value }

    private static func evaluate(_ list: [Token]) -> Decimal? {
        guard case .number(let first)? = list.first else { return nil }
        var numbers = [first]
        var ops: [Operator] = []
        var index = 1
        while index + 1 < list.count {
            guard case .op(let op) = list[index], case .number(let n) = list[index + 1] else { return nil }
            if op.precedence == 2 {
                guard let r = apply(numbers.removeLast(), op, n) else { return nil }
                numbers.append(r)
            } else {
                ops.append(op)
                numbers.append(n)
            }
            index += 2
        }
        var acc = numbers[0]
        for (i, op) in ops.enumerated() {
            guard let r = apply(acc, op, numbers[i + 1]) else { return nil }
            acc = r
        }
        return acc
    }

    /// Os algarismos significativos e o expoente: valor = digitos × 10^expoente, sem zeros no fim.
    static func digits(_ value: Decimal) -> (negative: Bool, digits: String, exponent: Int) {
        if value.isZero { return (false, "0", 0) }
        // A descricao do `Decimal` e sempre por extenso, sem notacao cientifica.
        var text = value.description
        let negative = text.hasPrefix("-")
        if negative { text.removeFirst() }
        let parts = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let integer = String(parts[0])
        let fraction = parts.count > 1 ? String(parts[1]) : ""
        var digits = String((integer + fraction).drop { $0 == "0" })
        var exponent = -fraction.count
        while digits.count > 1, digits.hasSuffix("0") {
            digits.removeLast()
            exponent += 1
        }
        if digits.isEmpty { return (false, "0", 0) }
        return (negative, digits, exponent)
    }

    /// Expoente do primeiro digito (1234 → 3; 0,05 → −2).
    static func adjustedExponent(_ value: Decimal) -> Int {
        let parts = digits(value)
        return parts.digits.count - 1 + parts.exponent
    }

    static func tooBig(_ value: Decimal) -> Bool { !value.isZero && adjustedExponent(value) >= 160 }

    /// Soma 1 ao ultimo digito de `digits` (so algarismos), com o vai-um.
    private static func increment(_ digits: String) -> String {
        var chars = Array(digits)
        var i = chars.count - 1
        while i >= 0 {
            if chars[i] == "9" {
                chars[i] = "0"
                i -= 1
            } else {
                chars[i] = Character(String(chars[i].wholeNumberValue! + 1))
                return String(chars)
            }
        }
        return "1" + String(chars)
    }

    /// Texto canonico para o visor (ponto decimal, sem separador), com no maximo 16 digitos
    /// significativos; alem disso, notacao cientifica com mantissa de ate 10.
    static func show(_ value: Decimal) -> String {
        let parts = digits(value)
        if parts.digits == "0" { return "0" }
        var s = parts.digits
        var e = parts.exponent
        if s.count > maxDigits {
            let cut = s.count - maxDigits
            let next = Array(s)[maxDigits]
            s = String(s.prefix(maxDigits))
            if next.wholeNumberValue! >= 5 { s = increment(s) }
            e += cut
            while s.count > 1, s.hasSuffix("0") {
                s.removeLast()
                e += 1
            }
        }
        var ax = s.count - 1 + e
        let out: String
        if ax >= maxDigits || ax < -9 {
            var mantissa = String(s.prefix(10))
            if s.count > 10, Array(s)[10].wholeNumberValue! >= 5 {
                var bumped = increment(mantissa)
                if bumped.count > mantissa.count {
                    ax += 1
                    bumped.removeLast()
                }
                mantissa = bumped
            }
            while mantissa.count > 1, mantissa.hasSuffix("0") { mantissa.removeLast() }
            let head = String(mantissa.prefix(1))
            let tail = mantissa.dropFirst()
            out = head + (tail.isEmpty ? "" : "." + tail) + "e" + String(ax)
        } else if e >= 0 {
            out = s + String(repeating: "0", count: e)
        } else {
            let point = s.count + e
            if point > 0 {
                out = String(s.prefix(point)) + "." + String(s.dropFirst(point))
            } else {
                out = "0." + String(repeating: "0", count: -point) + s
            }
        }
        return (parts.negative ? "-" : "") + out
    }
}
