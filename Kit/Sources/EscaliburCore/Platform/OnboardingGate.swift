/// Quando o comeco (as boas-vindas, "So voce pode") pode aparecer depois de apagar tudo. Aqui so a regra, sem UIKit, para os
/// testes do Kit; o app (`AppReadiness`, `AppSession.eraseEverything`) liga o iPhone a ela.
///
/// Apagar a ultima carteira acontece com telas por cima da carteira: a confirmacao em tela cheia ainda fechando, a folha das
/// carteiras na metade da tela, a folha do Face ID terminando com o app inativo. A raiz trocava a carteira pelo comeco na
/// hora, com tudo isso ainda na tela, e o comeco aparecia montado em parte da tela por alguns segundos, ate as folhas sairem
/// (visto no iPhone do dono, 29/11/2026). Agora o comeco espera, atras de um fundo vazio da tela inteira:
/// - o app ativo, nenhuma folha ou tela cheia aberta e nenhuma abrindo ou fechando;
/// - uma folha que continua aberta, sem nada em transicao, depois de `dismissAfter`, e fechada sem animacao, uma vez;
/// - no maximo `timeout`: depois disso o comeco aparece de qualquer jeito, para o app nunca ficar num fundo vazio.
public enum OnboardingGate {
    /// O que a tela tem agora.
    public struct Screen: Sendable, Equatable {
        public var active: Bool
        public var modalOpen: Bool
        public var presentationInFlight: Bool

        public init(active: Bool, modalOpen: Bool, presentationInFlight: Bool) {
            self.active = active
            self.modalOpen = modalOpen
            self.presentationInFlight = presentationInFlight
        }
    }

    public enum Outcome: Sendable, Equatable {
        /// A tela ficou livre; `waited`: esperou pelo menos uma volta.
        case clear(waited: Bool)
        /// O prazo acabou com algo ainda na frente: o comeco aparece mesmo assim.
        case timedOut
        /// Outro apagar comecou e cuida do resto.
        case cancelled
    }

    /// De quanto em quanto tempo olhar a tela.
    public static let poll: Duration = .milliseconds(50)
    /// Quanto deixar o SwiftUI fechar sozinho as folhas da tela que saiu antes de fechar por ele.
    public static let dismissAfter: Duration = .milliseconds(700)
    /// O maximo de espera.
    public static let timeout: Duration = .seconds(4)

    /// A tela livre para o comeco.
    public static func isClear(_ screen: Screen) -> Bool {
        screen.active && !screen.modalOpen && !screen.presentationInFlight
    }

    /// Fechar agora o que sobrou: uma folha aberta, nada em transicao, a espera passou de `dismissAfter`, e ainda nao fechou.
    public static func shouldDismiss(_ screen: Screen, elapsed: Duration, alreadyDismissed: Bool) -> Bool {
        !alreadyDismissed && screen.modalOpen && !screen.presentationInFlight && elapsed >= dismissAfter
    }

    /// Espera a tela livre (ou o prazo). `screen` le a tela; `dismissModals` fecha o que sobrou; `sleep` espera uma volta.
    /// O tempo conta pelas voltas, nao pelo relogio. Roda no ator de quem chama.
    public static func run(
        isolation: isolated (any Actor)? = #isolation,
        screen: () -> Screen,
        dismissModals: () -> Void,
        sleep: (Duration) async -> Void,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) async -> Outcome {
        var elapsed: Duration = .zero
        var dismissed = false
        while elapsed < timeout {
            if isCancelled() { return .cancelled }
            let now = screen()
            if isClear(now) { return .clear(waited: elapsed > .zero) }
            if shouldDismiss(now, elapsed: elapsed, alreadyDismissed: dismissed) {
                dismissModals()
                dismissed = true
            }
            await sleep(poll)
            elapsed += poll
        }
        return isCancelled() ? .cancelled : .timedOut
    }
}

/// Quantas vezes refazer o video em loop que parou (o `AVPlayerLooper` que falhou, o item que nao tocou ate o fim). Uma vez,
/// e de novo so depois de ele voltar a tocar ou de o app voltar a ficar ativo: um arquivo que nunca toca nao vira um laco de
/// refazer. Sem UIKit, para os testes do Kit; o app usa em `WelcomeHero`.
public struct LoopRecovery: Sendable {
    public private(set) var rebuilds = 0
    private var armed = true

    public init() {}

    /// Pode refazer agora? Se sim, conta e desarma.
    public mutating func mayRebuild() -> Bool {
        guard armed else { return false }
        armed = false
        rebuilds += 1
        return true
    }

    /// O video voltou a tocar: a proxima falha pode refazer de novo.
    public mutating func played() { armed = true }

    /// O app voltou a ficar ativo: uma nova chance.
    public mutating func activated() { armed = true }
}
