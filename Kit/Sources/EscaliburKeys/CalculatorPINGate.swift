import EscaliburCore
import Foundation

/// O que o "=" da calculadora faz com as teclas, no nucleo (o `CalculatorGate` do app do iOS espelha esta regra, sem a
/// tela): o motor conta, e os digitos crus de uma tentativa ficam aqui, num `SecureBytes` de capacidade fixa, nunca no
/// texto do visor. Assim um PIN que comeca com 0 funciona (o visor mostra 12.345; o buffer tem 012345).
///
/// Uma chance por abertura (pedido do dono, 10/12/2026): quem pega o celular e usa a calculadora de verdade, por minutos,
/// com muitos "=", nao pode gastar tentativas da carteira. O portao nasce ARMADO (na criacao e em `reset`, que roda quando
/// a calculadora aparece: ao abrir o app, ao voltar do fundo e ao travar). Armado, so digitos entram no buffer, ate o
/// maior tamanho de PIN; o "=" com exatamente N digitos (N um dos tamanhos do PIN) desde a abertura devolve a tentativa.
/// Depois desse "=", certo ou errado, o portao DESARMA. Qualquer outra tecla tambem desarma na hora: operador, virgula, ±,
/// %, C e AC, o apagar (errou um digito, sai do app e volta), o digito alem do maior PIN e o "=" que nao fecha um PIN.
/// Desarmado, a calculadora e so calculadora: o buffer fica vazio e zerado, nenhum "=" devolve tentativa, nada conta como
/// erro nem alimenta as esperas, ate o proximo `reset`. O visor e o do motor nos dois estados: armado ou nao, PIN certo
/// ou errado, a tela e a mesma.
///
/// Nada vai para disco. No Android a tela (Kotlin) so manda a tecla e desenha o que volta: o PIN da calculadora nunca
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
    /// A unica chance desta abertura ainda nao foi gasta: so digitos desde o ultimo `reset`, e nenhum "=".
    public private(set) var armed = true
    /// Uma conferencia em andamento: um "=" elegivel e ignorado (e, como todo "=", desarma).
    public var checking = false

    public static let capacity = PINPolicy.lengths.max() ?? PINPolicy.digits

    public init() {}

    /// Aplica a tecla. Devolve os digitos de uma tentativa de PIN (quem recebe zera), ou nil: a
    /// conta normal ja aconteceu, e o visor e o mesmo nos dois casos.
    public func press(_ key: Key, pinLengths: () -> Set<Int>) -> SecureBytes? {
        switch key {
        case .digit(let d):
            guard (0...9).contains(d) else { return nil }
            let counted = machine.digit(d)
            guard armed else { return nil }
            // O digito alem do maior PIN: nenhum "=" desta abertura pode ser tentativa.
            if counted, keys.count < Self.capacity { keys.append(UInt8(0x30 + d)) } else { disarm() }
            return nil
        case .equals:
            let verdict = machine.equals(pinLengths: pinLengths())
            // O mesmo trabalho com ou sem tentativa: o buffer desta abertura sai inteiro, e um novo, vazio, fica no lugar.
            let held = keys
            keys = SecureBytes(capacity: Self.capacity)
            let wasArmed = armed
            disarm()
            // Sem comparacao de igualdade sobre o buffer (regra do verificador para o modulo de chaves): so a contagem.
            guard wasArmed, !checking, case .pin(let length) = verdict, held.count == length else {
                held.wipe()
                return nil
            }
            return held
        case .decimal: machine.decimalPoint()
        case .back: machine.backspace()
        case .clear: machine.clearKey()
        case .sign: machine.toggleSign()
        case .percent: machine.percent()
        case .op(let op): machine.apply(op)
        }
        // Qualquer tecla que nao seja digito nem "=": a chance desta abertura acabou.
        disarm()
        return nil
    }

    /// Quando a calculadora aparece de novo: ao voltar do fundo, ao travar, e depois da tela que so quem acertou o PIN
    /// ve. A conta e os digitos saem, e o portao arma: a proxima abertura tem a sua chance.
    ///
    /// `pendingDiscarded` (S2, revisao final de 08/12/2026): quem chama acabou de descartar uma tentativa separada pelo "="
    /// que ainda nao tinha ido a conferencia. Sem ninguem para conferi-la, `checking` ficava preso em `true` e todo "="
    /// seguinte era ignorado ate o app fechar. Com a conferencia ja em curso (a tentativa ja foi tomada), nada muda: quem a
    /// roda desmarca ao terminar.
    public func reset(pendingDiscarded: Bool = false) {
        machine.clear()
        keys.wipe()
        armed = true
        if pendingDiscarded { checking = false }
    }

    private func disarm() {
        keys.wipe()
        armed = false
    }

    /// Quantos digitos o buffer guarda agora (so para os testes).
    public var heldDigits: Int { keys.count }
}
