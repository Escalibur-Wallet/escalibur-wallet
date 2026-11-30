import EscaliburCore
import Foundation

/// O que o "=" da calculadora faz com as teclas, no nucleo (o `CalculatorGate` do app do iOS, sem a
/// tela): o motor conta, e os digitos crus de uma tentativa ficam aqui, num `SecureBytes` de
/// capacidade fixa, nunca no texto do visor. Assim um PIN que comeca com 0 funciona (o visor mostra
/// 12.345; o buffer tem 012345). Nada vai para disco: o buffer e zerado em todo "=", em AC e C, em
/// qualquer outra tecla que nao seja digito, ao ir para o fundo e ao travar.
///
/// No Android a tela (Kotlin) so manda a tecla e desenha o que volta: o PIN da calculadora nunca
/// passa pelo Java. Nao e seguro entre threads: quem chama guarda numa trava.
public final class CalculatorPINGate: @unchecked Sendable {
    /// As teclas da calculadora.
    public enum Key: Equatable, Hashable, Sendable {
        case digit(Int)
        case decimal
        case back
        case clear
        case sign
        case percent
        case op(CalculatorMachine.Operator)
        case equals
    }

    public private(set) var machine = CalculatorMachine()
    private var keys = SecureBytes(capacity: CalculatorPINGate.capacity)
    /// Mais digitos que cabem no maior PIN: o "=" nunca e tentativa.
    private var overflow = false
    /// Uma conferencia em andamento: um segundo "=" elegivel e ignorado.
    public var checking = false

    public static let capacity = PINPolicy.lengths.max() ?? PINPolicy.digits

    public init() {}

    /// Aplica a tecla. Devolve os digitos de uma tentativa de PIN (quem recebe zera), ou nil: a
    /// conta normal ja aconteceu, e o visor e o mesmo nos dois casos.
    public func press(_ key: Key, pinLengths: () -> Set<Int>) -> SecureBytes? {
        switch key {
        case .digit(let d):
            guard (0...9).contains(d) else { return nil }
            if machine.digit(d) {
                if keys.count < Self.capacity { keys.append(UInt8(0x30 + d)) } else { overflow = true }
            }
        case .decimal: machine.decimalPoint()
        case .back: machine.backspace()
        case .clear: machine.clearKey()
        case .sign: machine.toggleSign()
        case .percent: machine.percent()
        case .op(let op): machine.apply(op)
        case .equals:
            let verdict = machine.equals(pinLengths: pinLengths())
            guard case .pin(let length) = verdict, !overflow, keys.count == length, !checking else {
                resetKeys()
                return nil
            }
            let attempt = keys
            keys = SecureBytes(capacity: Self.capacity)
            overflow = false
            return attempt
        }
        // Fora do gatilho (outra tecla, ou nenhum digito contado desde o ultimo AC, C ou resultado): o buffer zera. A contagem
        // nao e segredo; o que importa e os digitos crus nao ficarem.
        if !machine.pure || machine.keyCount <= 0 { resetKeys() }
        return nil
    }

    /// Ao ir para o fundo e ao travar: a conta e os digitos saem.
    public func reset() {
        machine.clear()
        resetKeys()
    }

    private func resetKeys() {
        keys.wipe()
        overflow = false
    }

    /// Quantos digitos o buffer guarda agora (so para os testes).
    public var heldDigits: Int { keys.count }
}
