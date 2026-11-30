import EscaliburCore
import UIKit

/// O app pronto para pedir algo ao sistema que so funciona com ele na frente e ativo: trocar o icone, abrir a folha do NFC.
/// Logo depois do Face ID (a folha do rosto ainda fechando, o app ainda inativo) ou com uma apresentacao em transicao, o
/// iPhone recusa na hora (o icone do modo calculadora, 28/11/2026) ou encerra a folha do NFC antes de ela aparecer.
@MainActor
enum AppReadiness {
    /// Quanto esperar o app ficar pronto antes de pedir mesmo assim.
    static let timeout: Duration = .seconds(3)

    /// O app ativo e sem apresentacao em transicao, ou o prazo. Acabou de ficar pronto (a folha do Face ID fechou, a capa
    /// do seletor saiu): um respiro de 250 ms antes de pedir. Devolve se esperou.
    @discardableResult
    static func waitUntilReady(timeout: Duration = timeout) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        var waited = false
        while !ready, clock.now < deadline {
            waited = true
            try? await Task.sleep(for: .milliseconds(50))
        }
        if waited { try? await Task.sleep(for: .milliseconds(250)) }
        return waited
    }

    /// Ativo e sem folha ou tela cheia abrindo ou fechando agora.
    static var ready: Bool {
        UIApplication.shared.applicationState == .active && !presentationInFlight
    }

    /// Uma folha ou tela cheia aberta por cima de alguma janela visivel (o PIN, uma conversa com a fria, um envio): o link
    /// universal da fria espera ela fechar, e nunca a interrompe.
    static var modalOpen: Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            .contains { !$0.isHidden && $0.rootViewController?.presentedViewController != nil }
    }

    static var presentationInFlight: Bool {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for window in windows where !window.isHidden {
            var controller = window.rootViewController
            while let current = controller {
                if current.isBeingPresented || current.isBeingDismissed || current.transitionCoordinator != nil { return true }
                controller = current.presentedViewController
            }
        }
        return false
    }

    /// A tela de agora para a espera do comeco (`OnboardingGate`).
    static var screen: OnboardingGate.Screen {
        OnboardingGate.Screen(active: UIApplication.shared.applicationState == .active, modalOpen: modalOpen,
                              presentationInFlight: presentationInFlight)
    }

    /// Fecha, sem animacao, o que ainda esta apresentado nas janelas do proprio app (nivel normal: nunca a janela do PIN
    /// nem um alerta). So para o que sobrou de uma tela que ja saiu da raiz (`OnboardingGate`).
    static func dismissLeftoverModals() {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for window in windows where !window.isHidden && window.windowLevel == .normal {
            guard let root = window.rootViewController, root.presentedViewController != nil else { continue }
            root.dismiss(animated: false)
        }
    }

    /// Espera a tela livre para o comeco depois de apagar tudo: o app ativo, nada apresentado e nada em transicao (ou o
    /// prazo), fechando o que sobrar (`OnboardingGate`).
    @discardableResult
    static func waitForClearScreen() async -> OnboardingGate.Outcome {
        await OnboardingGate.run(
            screen: { screen },
            dismissModals: { dismissLeftoverModals() },
            sleep: { try? await Task.sleep(for: $0) })
    }
}
