import EscaliburCore
import SwiftUI
import UIKit

/// As defesas que nao sao criptografia, herdadas do Escalibur.
///
/// Uma carteira com a melhor derivacao de chave do mundo e uma frase parada num PNG
/// do seletor de tarefas nao e uma carteira segura. Nenhuma destas e opcional.
final class PlatformGuards: NSObject, UIApplicationDelegate {
    private static let coverTag = 0xE5C1
    /// Antes de tirar a capa: o travar pelo prazo (`AppSession.lockIfDueOnReturn`). Devolve se travou agora.
    @MainActor static var beforeUncover: (() -> Bool)?
    /// As folhas do sistema que o proprio app abriu (Face ID, codigo do iPhone, NFC): com uma delas aberta, a inatividade
    /// nao cobre a tela de tras (`PrivacyCoverRule`).
    @MainActor private static var coverRule = PrivacyCoverRule()

    /// Instala os observadores de ciclo de vida. Chamado uma vez, na abertura.
    @MainActor
    static func install() {
        NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                // A folha do Face ID ou do NFC que o app abriu deixa o app inativo sem ele sair: a capa por tras dela parecia
                // o app travando (visto no iPhone do dono, 29/11/2026). Qualquer outra inatividade cobre, como antes.
                if coverRule.coversOnResignActive(at: ProcessInfo.processInfo.systemUptime) { cover() }
            }
        }
        // Saiu do app, tambem no meio de uma folha nossa: cobre sempre, antes da foto do seletor de apps.
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { if coverRule.coversOnEnterBackground() { cover() } }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                // Travou agora: a capa sai na volta seguinte do laco, depois de a tela de bloqueio (ou a calculadora) ser desenhada.
                if beforeUncover?() == true {
                    DispatchQueue.main.async { MainActor.assumeIsolated { uncover() } }
                } else {
                    uncover()
                }
            }
        }
    }

    /// Uma folha do sistema que o app abre agora (o Face ID de uma operacao, a folha do NFC): devolve a marca que
    /// `ownSheetEnded` tira. A marca vale no maximo 60 s (`PrivacyCoverRule.ownSheetLimit`), para nunca ficar presa.
    @MainActor
    static func ownSheetWillOpen() -> Int {
        coverRule.sheetWillOpen(at: ProcessInfo.processInfo.systemUptime)
    }

    @MainActor
    static func ownSheetEnded(_ mark: Int) {
        coverRule.sheetEnded(mark)
    }

    /// `body` abre uma folha do sistema (o Face ID dentro do cofre): a marca fica ligada so enquanto ele roda.
    @MainActor
    static func ownSheet<T>(_ body: () async throws -> T) async rethrows -> T {
        let mark = ownSheetWillOpen()
        defer { ownSheetEnded(mark) }
        return try await body()
    }

    /// Bloqueia teclados de terceiros no app inteiro. Um teclado de terceiro e o
    /// jeito mais barato de registrar uma frase de recuperacao enquanto ela e digitada.
    func application(
        _ application: UIApplication,
        shouldAllowExtensionPointIdentifier identifier: UIApplication.ExtensionPointIdentifier
    ) -> Bool {
        identifier != .keyboard
    }

    /// Cobre todas as janelas antes da foto do seletor de tarefas. A foto e tirada
    /// entre `willResignActive` e `didEnterBackground` e vai para o disco fora da
    /// criptografia do app; cobrir so em `didEnterBackground` seria tarde. Com uma folha
    /// nossa aberta (Face ID, NFC) o `willResignActive` nao cobre, e o `didEnterBackground`
    /// cobre de qualquer jeito. Cobertura opaca, nao desfoque: desfoque baixo deixa
    /// palavra em mono legivel.
    @MainActor
    private static func cover() {
        // Modo calculadora: a capa e a calculadora zerada, sempre, mesmo com a carteira ainda aberta
        // dentro do prazo de bloquear: a miniatura nunca mostra a carteira nem a marca.
        let calculator = CalculatorMode.isOn
        for window in allWindows where window.viewWithTag(coverTag) == nil {
            // A tela inteira no lima da marca, com o icone do app no centro (`StandbyCover`).
            let host = UIHostingController(rootView: calculator ? AnyView(CalculatorCover(icon: CalculatorMode.icon)) : AnyView(StandbyCover()))
            let cover = host.view!
            cover.frame = window.bounds
            cover.backgroundColor = calculator ? UIColor(CalculatorPalette.background) : UIColor(Palette.brand)
            cover.tag = coverTag
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            window.addSubview(cover)
        }
    }

    @MainActor
    private static func uncover() {
        for window in allWindows { window.viewWithTag(coverTag)?.removeFromSuperview() }
    }

    @MainActor
    private static var allWindows: [UIWindow] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
    }
}

/// A capa do seletor de apps: o lima da marca e o icone do app no centro, com a borda
/// do icone, sem sombra. So a espada, solta no lima, terminava num corte seco onde o
/// icone acaba (relatado no iPhone); com o contorno do icone, o corte e a borda dele.
struct StandbyCover: View {
    var body: some View {
        ZStack {
            Palette.brand.ignoresSafeArea()
            WalletBadge(size: 120)
                .overlay(
                    RoundedRectangle(cornerRadius: 120 * 0.2237, style: .continuous)
                        .stroke(Palette.onBrand.opacity(0.22), lineWidth: 1)
                )
        }
        .accessibilityHidden(true)
    }
}

/// Esconde o conteudo sensivel durante gravacao ou espelhamento de tela, e avisa
/// depois de uma captura. Nao e blindagem: a captura so notifica depois do fato. A
/// defesa real e a tela da frase comecar oculta e mostrar poucas palavras por vez.
struct CaptureGuard: ViewModifier {
    /// Ja nasce sabendo: comecar em "nao capturado" mostrava o primeiro quadro numa tela
    /// que ja estava sendo gravada (auditoria 4, C7-11).
    @State private var captured = Self.anyScreenCaptured
    @State private var screenshotWarning = false

    /// Tela inteira gravada ou espelhada (`isCaptured`), ou a propria cena sendo
    /// capturada (`sceneCaptureState`, iOS 17: captura de uma janela so, que
    /// `isCaptured` nao ve).
    private static var anyScreenCaptured: Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.contains { scene in
            scene.screen.isCaptured || scene.traitCollection.sceneCaptureState == .active
        }
    }

    func body(content: Content) -> some View {
        ZStack {
            // Escondido e desligado: com a captura ja ativa ao abrir, o foco automatico
            // de um campo subia o teclado mesmo assim (revisao dos baixos, B4).
            content.opacity(captured ? 0 : 1).disabled(captured)
            if captured {
                VStack(alignment: .leading, spacing: Space.sm) {
                    Text("A tela está sendo gravada ou espelhada")
                        .typeStyle(.row).foregroundStyle(Palette.ink)
                    Text("As palavras voltam quando isso parar.")
                        .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                }
                .padding(Space.lg)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .background(Palette.void)
            }
        }
        .onAppear { captured = Self.anyScreenCaptured }
        // Captura comecando: o teclado fecha, e o que estava sendo digitado (uma palavra, a
        // passphrase) deixa de aparecer no campo e nas sugestoes.
        .onChange(of: captured) { _, isCaptured in
            if isCaptured { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
        }
        // A captura so da cena (iOS 17) muda um trait, sem notificacao: o sensor avisa na
        // hora (auditoria 3, B6).
        .background(SceneCaptureProbe { captured = Self.anyScreenCaptured })
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in
            captured = Self.anyScreenCaptured
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            captured = Self.anyScreenCaptured
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
            screenshotWarning = true
        }
        .whiteAlert("Você fez uma captura de tela", isPresented: $screenshotWarning) {
            Button("Entendi", role: .cancel) {}
        } message: {
            Text("A captura está na Fototeca e pode já ter subido para o iCloud. Se ela mostra as palavras da carteira, apague agora.")
        }
    }
}

extension View {
    /// Aplicar em toda tela que possa mostrar palavras da frase ou segredo.
    func guardedAgainstCapture() -> some View { modifier(CaptureGuard()) }
}

/// Uma vista invisivel que avisa quando a captura da cena comeca ou para.
private struct SceneCaptureProbe: UIViewRepresentable {
    let onChange: @MainActor () -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onChange = onChange
    }

    final class ProbeView: UIView {
        var onChange: (@MainActor () -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            registerForTraitChanges([UITraitSceneCaptureState.self]) { (view: ProbeView, _: UITraitCollection) in
                view.onChange?()
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onChange?()
        }
    }
}
