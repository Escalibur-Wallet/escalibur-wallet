import EscaliburCore
import EscaliburKeys
import SwiftUI
import UIKit
import UserNotifications
#if DEBUG
import os
#endif

/// O modo calculadora visto pelo app: os quatro icones, o espelho do estado e o que fica calado
/// enquanto ele esta ligado (projeto, parte B; ESPECIFICACAO.md).
///
/// O estado de verdade mora no cofre (`calc.modo`, item comum do chaveiro, fora do backup). O
/// espelho e o icone alternativo, que o sistema guarda e que o app le a qualquer hora, inclusive
/// em segundo plano com o iPhone bloqueado, quando o chaveiro nao responde. Os dois concordam:
/// ligar grava a marca e so entao troca o icone (sem o icone, a marca sai); desligar tira a marca
/// e depois o icone. Se discordarem, vale a calculadora. Nada disso vai para as preferencias do app
/// (`Preferences`), que iriam para o backup em texto claro.
@MainActor
enum CalculatorMode {
    /// Os quatro icones que o dono escolhe. A Laranja e a padrao.
    enum Icon: String, CaseIterable, Identifiable, Sendable {
        case orange = "CalcLaranja"
        case blue = "CalcAzul"
        case graphite = "CalcGrafite"
        case light = "CalcClaro"

        var id: String { rawValue }

        var name: String {
            switch self {
            case .orange: return String(localized: "Laranja")
            case .blue: return String(localized: "Azul")
            case .graphite: return String(localized: "Grafite")
            case .light: return String(localized: "Claro")
            }
        }

        struct Colors {
            let background: Color
            let border: Color
            let key: Color
            let accent: Color
            let glyph: Color
            let onAccent: Color
        }

        /// As cores do icone (ESPECIFICACAO.md §2, "Cores").
        var colors: Colors {
            switch self {
            case .orange:
                return Colors(background: Color(hex: 0x1E1E1E), border: Color(hex: 0x121212), key: Color(hex: 0x404040),
                              accent: Color(hex: 0xFF7A00), glyph: .white, onAccent: .white)
            case .blue:
                return Colors(background: Color(hex: 0x1E1E1E), border: Color(hex: 0x121212), key: Color(hex: 0x404040),
                              accent: Color(hex: 0x2F7BFF), glyph: .white, onAccent: .white)
            case .graphite:
                return Colors(background: Color(hex: 0x1E1E1E), border: Color(hex: 0x121212), key: Color(hex: 0x404040),
                              accent: Color(hex: 0xF2F2F2), glyph: .white, onAccent: Color(hex: 0x1E1E1E))
            case .light:
                return Colors(background: Color(hex: 0xF7F7F8), border: Color(hex: 0xE4E4E8), key: Color(hex: 0xE1E1E6),
                              accent: Color(hex: 0x2F7BFF), glyph: Color(hex: 0x1E1E1E), onAccent: .white)
            }
        }
    }

    /// O icone de agora, se for um dos nossos.
    static var icon: Icon? { UIApplication.shared.alternateIconName.flatMap(Icon.init(rawValue:)) }

    /// A marca do cofre, so com o chaveiro aberto: com o iPhone bloqueado, o chaveiro nao sabe.
    static var marked: ItemState {
        guard UIApplication.shared.isProtectedDataAvailable else { return .unknown }
        return KeyServices.root.calculatorModeState
    }

    /// O modo ligado: a marca do cofre ou o icone. Na duvida entre os dois, a calculadora.
    static var isOn: Bool { icon != nil || marked == .present }

    /// A guarda unica antes de todo aviso local (recebimento, preco, ordem, ponte): com o modo
    /// ligado, nenhum aviso sai.
    static var notificationsAllowed: Bool { !isOn }

    /// A mesma guarda, de qualquer lugar (os centros de aviso sao atores).
    nonisolated static func notificationsAllowedAnywhere() async -> Bool {
        await MainActor.run { notificationsAllowed }
    }

    /// Troca o icone. O sistema mostra o proprio aviso, com o nome do app, sempre.
    ///
    /// O iPhone recusa a troca com o app ainda inativo, e o ligar e o desligar chamam aqui logo depois
    /// do Face ID, cuja folha deixa o app inativo ate fechar (e a capa do seletor na tela): a troca
    /// direta falhava toda vez no iPhone (28/11/2026). Agora, antes de cada tentativa, espera o app
    /// ativo e sem apresentacao em transicao (ate 3 s), e tenta ate 3 vezes, com 400 ms entre elas
    /// (`IconSwitchAttempts`). A troca roda na fila das trocas, numa tarefa propria: fechar a tela no
    /// meio nao a corta, e quem chamou sabe se trocou ou se desfaz a marca. A recusa de vez leva o erro
    /// do iPhone (`IconFailure`), que so o build de teste mostra.
    static func setIcon(_ icon: Icon?) async throws {
        guard UIApplication.shared.supportsAlternateIcons else { throw CalculatorModeError.iconUnsupported }
        let name = icon?.rawValue
        guard UIApplication.shared.alternateIconName != name else { return }
        let outcome = await line.run { @MainActor in
            await IconSwitchAttempts.run(
                waitReady: { await waitUntilReady() },
                pause: { try? await Task.sleep(for: IconSwitchAttempts.pause) },
                onFailure: { attempt, error in
                    #if DEBUG
                    log.error("troca do icone para \(name ?? "primario", privacy: .public), tentativa \(attempt): \(IconFailure(error).line, privacy: .public)")
                    #endif
                },
                change: {
                    // Uma troca anterior da fila (ou a tentativa que "falhou" depois de trocar) ja deixou o icone pedido.
                    guard UIApplication.shared.alternateIconName != name else { return }
                    try await UIApplication.shared.setAlternateIconName(name)
                })
        }
        if case .failed(_, let last) = outcome { throw CalculatorModeError.iconFailed(IconFailure(last)) }
    }

    /// A fila unica das trocas de icone do app.
    private static let line = IconSwitchAttempts.Line()

    #if DEBUG
    private static let log = Logger(subsystem: "app.escalibur.wallet", category: "calculadora")
    #endif

    /// O app ativo e sem apresentacao em transicao, ou o prazo (`AppReadiness`, o mesmo da folha do NFC). O iPhone so
    /// troca o icone com o app ativo, e mostra o aviso dele por cima do que estiver na tela.
    private static func waitUntilReady() async {
        await AppReadiness.waitUntilReady(timeout: IconSwitchAttempts.readyTimeout)
    }

    /// Ligado agora: os avisos pendentes e entregues saem, o widget fica vazio, e o segundo plano
    /// deixa de conferir precos, recebimentos e ordens.
    static func silenceOutside() {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
        WidgetFeed.erase()
        PriceAlertCenter.cancelSchedule()
    }
}

enum CalculatorModeError: LocalizedError {
    case iconUnsupported
    case iconFailed(IconFailure?)

    var errorDescription: String? {
        String(localized: "O iPhone não trocou o ícone agora. Nada mudou; tente de novo.")
    }

    /// O motivo exato, so no build de teste (Debug): o erro do iPhone, sem traducao, para nos. No
    /// Release, nil: a tela mostra so a mensagem de sempre.
    var debugDetail: String? {
        #if DEBUG
        switch self {
        case .iconUnsupported: return "supportsAlternateIcons = false"
        case .iconFailed(let failure): return failure?.line
        }
        #else
        return nil
        #endif
    }
}

/// O erro que o iPhone deu na ultima tentativa de trocar o icone: dominio, codigo e descricao.
struct IconFailure: Sendable {
    let domain: String
    let code: Int
    let description: String

    init(_ error: any Error) {
        let ns = error as NSError
        domain = ns.domain
        code = ns.code
        description = ns.localizedDescription
    }

    var line: String { "\(domain) \(code): \(description)" }
}

/// O prazo de "Bloquear o app" (decisao do dono de 26/11/2026). Um ajuste so, com o modo
/// calculadora ou sem ele: "Assim que sair do app", 10 e 30 segundos, 1 e 2 minutos, e os 5 e 10
/// minutos de quem ja escolheu antes. Com o modo calculadora, so os cinco primeiros: um prazo
/// gravado maior vale como 2 minutos. A tela do iPhone bloqueada tranca na hora, sempre
/// (`AppSession.deviceWillLock`), e o processo encerrado abre trancado (`AppSession.init`).
enum AutoLockPolicy {
    static let options = [0, 10, 30, 60, 120, 300, 600]
    static let calculatorOptions = [0, 10, 30, 60, 120]

    static func offered(calculator: Bool) -> [Int] { calculator ? calculatorOptions : options }

    /// O prazo que vale: o gravado, dentro do que o modo oferece. Um valor de uma versao anterior
    /// (15 minutos) vale como o maior.
    static func effective(_ seconds: Int, calculator: Bool) -> Int {
        let list = offered(calculator: calculator)
        return min(max(seconds, 0), list.last ?? 600)
    }

    /// Tranca ja ao ir para o segundo plano: so com "Assim que sair do app" no modo calculadora,
    /// para nada da carteira ficar na memoria do app suspenso.
    static func locksOnBackground(_ seconds: Int, calculator: Bool) -> Bool {
        calculator && effective(seconds, calculator: calculator) == 0
    }

    /// Na volta ao primeiro plano: o tempo fora, no relogio monotono, chegou ao prazo.
    static func locksOnReturn(away: TimeInterval, seconds: Int, calculator: Bool) -> Bool {
        away >= Double(effective(seconds, calculator: calculator))
    }

    static func label(_ seconds: Int) -> String {
        switch seconds {
        case ...0: return String(localized: "Assim que sair do app")
        case 10: return String(localized: "Depois de 10 segundos")
        case 30: return String(localized: "Depois de 30 segundos")
        case 60: return String(localized: "Depois de 1 minuto")
        case 120: return String(localized: "Depois de 2 minutos")
        case 300: return String(localized: "Depois de 5 minutos")
        default: return String(localized: "Depois de 10 minutos")
        }
    }

    /// O motivo que o pedido de PIN mostra ao alongar o prazo.
    static func reason(_ seconds: Int) -> String {
        switch seconds {
        case ...0: return String(localized: "Bloquear o app ao sair dele")
        case 10: return String(localized: "Bloquear o app depois de 10 segundos")
        case 30: return String(localized: "Bloquear o app depois de 30 segundos")
        case 60: return String(localized: "Bloquear o app depois de 1 minuto")
        case 120: return String(localized: "Bloquear o app depois de 2 minutos")
        case 300: return String(localized: "Bloquear o app depois de 5 minutos")
        default: return String(localized: "Bloquear o app depois de 10 minutos")
        }
    }
}
