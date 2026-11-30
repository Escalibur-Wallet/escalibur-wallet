import Foundation

/// O prazo de "Bloquear o app", em numeros, para o nucleo do Android (o `AutoLockPolicy` do app do
/// iOS, sem os textos; decisao do dono de 26/11/2026). Um ajuste so, com o modo calculadora ou sem
/// ele: "Assim que sair do app", 10 e 30 segundos, 1 e 2 minutos, e os 5 e 10 minutos de quem ja
/// escolheu antes. Com o modo calculadora, so os cinco primeiros: um prazo gravado maior vale como
/// 2 minutos. A tela do celular bloqueada tranca na hora, sempre.
public enum AutoLockRule {
    public static let options = [0, 10, 30, 60, 120, 300, 600]
    public static let calculatorOptions = [0, 10, 30, 60, 120]

    public static func offered(calculator: Bool) -> [Int] { calculator ? calculatorOptions : options }

    /// O prazo que vale: o gravado, dentro do que o modo oferece. Um valor de uma versao anterior
    /// (15 minutos) vale como o maior.
    public static func effective(_ seconds: Int, calculator: Bool) -> Int {
        let list = offered(calculator: calculator)
        return min(max(seconds, 0), list.last ?? 600)
    }

    /// Tranca ja ao ir para o segundo plano: so com "Assim que sair do app" no modo calculadora,
    /// para nada da carteira ficar na memoria do app no fundo.
    public static func locksOnBackground(_ seconds: Int, calculator: Bool) -> Bool {
        calculator && effective(seconds, calculator: calculator) == 0
    }

    /// Na volta ao primeiro plano: o tempo fora, no relogio monotono, chegou ao prazo.
    public static func locksOnReturn(away: TimeInterval, seconds: Int, calculator: Bool) -> Bool {
        away >= Double(effective(seconds, calculator: calculator))
    }
}
