import EscaliburCold
import EscaliburKeys
import SwiftUI

/// O pedido do link universal `https://escaliburwallet.com/cold/abrir` (decisao do dono, 29/11/2026), esperando a vez. O
/// link nao carrega dado: so liga este pedido. Quem decide quando ele segue e `ColdOpenGate`, com o app destravado, ativo e
/// sem outra tela ou leitura de NFC no meio. Travado ou na calculadora, ele so espera: nada da fria aparece antes do PIN ou
/// do Face ID. Pedido repetido enquanto um espera nao abre outro.
@MainActor
@Observable
final class ColdOpenRequests {
    static let shared = ColdOpenRequests()

    enum Screen: String, Identifiable {
        /// "Encoste para abrir".
        case open
        /// Sem pareamento: como conectar pela primeira vez (a mesma tela de encostar, que explica).
        case explainPairing
        var id: String { rawValue }
    }

    /// Quando o pedido chegou, no relogio monotono. Nil: nenhum esperando.
    private(set) var pendingSince: TimeInterval?
    /// A tela que o pedido abriu.
    var presented: Screen?

    /// O link chegou (`onOpenURL` ou a atividade de navegador). Devolve se era o da fria.
    @discardableResult
    func receive(_ url: URL) -> Bool {
        guard ColdOpenLink.matches(url) else { return false }
        if pendingSince == nil, presented == nil { pendingSince = PINPolicy.uptime }
        return true
    }

    func clear() { pendingSince = nil }

    /// Travou: a tela que o pedido abriu fecha. Ela mora na raiz, que nao sai ao travar, e ficaria por cima da tela de
    /// bloqueio ou da calculadora. Um pedido que ainda espera continua esperando o destravar.
    func closeOnLock() { presented = nil }

    /// O pedido abre a sua tela: sai da espera.
    func present(_ screen: Screen) {
        pendingSince = nil
        presented = screen
    }
}

/// Na raiz do app: recebe o link, espera a vez e abre a tela de encostar por cima de tudo.
struct ColdOpenLinkHandler: ViewModifier {
    @Environment(AppSession.self) private var session
    @Environment(Router.self) private var router
    @Environment(ToastCenter.self) private var toasts
    private let requests = ColdOpenRequests.shared
    private let pairings = ColdPairings.shared

    func body(content: Content) -> some View {
        // O `onOpenURL` da raiz (RootView) tambem passa o link por `ColdOpenRequests.receive`.
        content
            .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                if let url = activity.webpageURL { requests.receive(url) }
            }
            .task(id: requests.pendingSince) { await follow() }
            .onChange(of: session.phase) { _, phase in
                // O pareamento lido de novo a cada destravar: o chaveiro so responde com o iPhone desbloqueado.
                if phase == .unlocked { Task { await pairings.refresh() } }
            }
            .fullScreenCover(item: Bindable(requests).presented) { screen in
                ColdConnectFlow(opening: true) { requests.presented = nil }
                    .environment(session)
                    .id(screen.id)
            }
    }

    /// Repete a pergunta ao `ColdOpenGate` ate o pedido seguir, sair ou ficar velho.
    private func follow() async {
        while let since = requests.pendingSince, !Task.isCancelled {
            if session.phase == .unlocked, pairings.known == nil { await pairings.refresh() }
            let state = ColdOpenGate.State(
                unlocked: session.phase == .unlocked,
                active: UIApplication.shared.applicationState == .active,
                busy: AppReadiness.modalOpen || AppReadiness.presentationInFlight || NFCTapReader.anyReading,
                paired: pairings.known,
                sessionOpen: session.coldSession != nil,
                waited: PINPolicy.uptime - since)
            switch ColdOpenGate.decide(state) {
            case .wait:
                try? await Task.sleep(for: .milliseconds(400))
            case .drop:
                requests.clear()
            case .showSession:
                requests.clear()
                // Nao troca a carteira em uso: um link numa pagina ou mensagem nao escolhe a carteira pelo dono, e o proximo
                // Receber continuaria na que ele deixou (pentest de 29/11/2026, B3). So leva para a aba da carteira e avisa.
                router.tab = .wallet
                toasts.show(String(localized: "A Escalibur Cold já está aberta"))
            case .open:
                requests.present(.open)
            case .explainPairing:
                requests.present(.explainPairing)
            }
        }
    }
}

extension View {
    func coldOpenLink() -> some View { modifier(ColdOpenLinkHandler()) }
}
