import EscaliburCore
import SwiftUI
import UIKit

/// As defesas que nao sao criptografia, herdadas do Escalibur.
///
/// Uma carteira com a melhor derivacao de chave do mundo e uma frase parada num PNG
/// do seletor de tarefas nao e uma carteira segura. Nenhuma destas e opcional.
final class PlatformGuards: NSObject, UIApplicationDelegate {
    /// Antes de tirar a capa: o travar pelo prazo (`AppSession.lockIfDueOnReturn`). Devolve se travou agora. Travar marca a
    /// varredura (`walletDidLock`), e a capa so sai com a tela limpa.
    @MainActor static var beforeUncover: (() -> Bool)?
    /// A carteira destravada agora (`AppSession.phase == .unlocked`). Destravada e com o app na frente, a capa sai sempre, na
    /// hora: ela nunca fica por cima da carteira em uso (`ShieldLift`).
    @MainActor static var walletOpen: (() -> Bool)?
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
                // O travar pelo prazo antes de tudo. Com uma trava desde a capa (agora, ou ao ir para o fundo), a capa so sai
                // quando nada da carteira estiver mais apresentado, e na volta seguinte do laco, depois de a tela de bloqueio
                // (ou a calculadora) ser desenhada (`PrivacyShield.settle`). Sem trava, sai na hora, como sempre.
                _ = beforeUncover?()
                PrivacyShield.settle()
            }
        }
    }

    /// O app travou (`AppSession.lock`), em qualquer estado: na frente, no fundo, com a capa ou sem ela. O que estava
    /// apresentado por cima da carteira fecha agora, sem animacao: folhas, telas cheias, alertas, menus de confirmacao,
    /// popovers, a folha de compartilhar, a camera, o seletor de fotos, as paginas do Safari, e o teclado (o do iPhone e o
    /// Safe Keyboard). A raiz trocar para a tela de bloqueio nao bastava: a folha mora no `UIHostingController` da janela,
    /// e a troca feita com o app no fundo deixava a folha montada por cima da calculadora na volta (relato do dono,
    /// 10/12/2026). Uma folha ainda abrindo e fechada no fim da transicao; ate la, no modo calculadora, a capa cobre.
    @MainActor
    static func walletDidLock() {
        PrivacyShield.lockedSinceCheck()
    }

    /// O `.active` do SwiftUI (`RootView`): a mesma saida da capa do `didBecomeActive`, de novo. Uma segunda porta, para a
    /// capa nunca depender de um aviso so; repetir nao muda nada.
    @MainActor
    static func sceneBecameActive() {
        guard UIApplication.shared.applicationState == .active else { return }
        PrivacyShield.settle()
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
        PrivacyShield.raise(calculator: CalculatorMode.isOn)
    }
}

/// A capa do seletor de apps e da volta ao app: uma janela propria, acima de tudo o que o app desenha (folhas, alertas,
/// a janela do PIN, a trava de versao, os avisos e o teclado, o do iPhone e o Safe Keyboard), e nao mais uma vista posta
/// dentro de cada janela: a folha que comecasse a subir depois da capa ficava por cima dela, e a capa saia na volta com a
/// folha ainda montada por cima da calculadora (relato do dono, 10/12/2026). Enquanto ela esta na tela, as outras janelas
/// saem da arvore do VoiceOver, e ela segura todo toque.
///
/// Travar desde a ultima conferencia (`lockedSinceCheck`) marca a varredura: a capa so sai quando nenhuma janela da
/// carteira tem mais nada apresentado, varrendo de novo a cada 50 ms (`ShieldLift`). Sem trava (a volta dentro do prazo),
/// ou com a carteira destravada, sai na hora, e a carteira volta como estava. O que nao fechar em 2 s (o UIKit recusando
/// fechar) fica escondido, sem toque, e a capa sai: travado, nada da carteira aparece, e o app nunca fica preso na capa.
@MainActor
enum PrivacyShield {
    /// Acima do teclado do iPhone (a janela dele fica em 10.000.000) e de toda janela do app (`.alert + 2`, a trava).
    static let level = UIWindow.Level(rawValue: 10_000_001)

    private static var windows: [UIWindow] = []
    /// As janelas que a capa tirou do VoiceOver, para devolver ao sair.
    private static var muted: [Weak] = []
    /// Uma trava desde a ultima vez que a tela foi conferida limpa.
    private(set) static var sweepPending = false
    /// Cada capa nova e cada saida cancelam a espera de antes.
    private static var generation = 0
    /// Quando a espera de agora comecou, no relogio monotono.
    private static var waitingSince: TimeInterval = 0

    private struct Weak {
        weak var window: UIWindow?
    }

    static var isUp: Bool { !windows.isEmpty }

    static func raise(calculator: Bool) {
        generation &+= 1
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
        where !windows.contains(where: { $0.windowScene === scene }) {
            // A tela inteira no lima da marca, com o icone do app no centro (`StandbyCover`), ou a calculadora zerada.
            let host = UIHostingController(rootView: calculator ? AnyView(CalculatorCover(icon: CalculatorMode.icon)) : AnyView(StandbyCover()))
            host.view.backgroundColor = calculator ? UIColor(CalculatorPalette.background) : UIColor(Palette.brand)
            host.view.accessibilityViewIsModal = true
            let window = ShieldWindow(windowScene: scene)
            window.windowLevel = level
            window.rootViewController = host
            // Visivel sem virar a janela principal: o foco e o teclado ficam onde estavam, para a volta dentro do prazo.
            window.isHidden = false
            // Desenhada agora, antes da foto do seletor.
            window.layoutIfNeeded()
            windows.append(window)
        }
        for window in ScreenSweep.appWindows where !window.accessibilityElementsHidden {
            window.accessibilityElementsHidden = true
            muted.append(Weak(window: window))
        }
    }

    static func lower() {
        generation &+= 1
        for window in windows { window.isHidden = true }
        windows = []
        for entry in muted { entry.window?.accessibilityElementsHidden = false }
        muted = []
    }

    /// `AppSession.lock`: varre ja. Com o app na frente e uma folha ainda em transicao, no modo calculadora a capa sobe ate
    /// a tela ficar limpa; fora dele, a varredura repete no fim da transicao (`ScreenSweep.closeEverything`).
    static func lockedSinceCheck() {
        sweepPending = true
        ScreenSweep.closeEverything()
        guard !isUp, UIApplication.shared.applicationState == .active else { return }
        if ScreenSweep.isClear {
            sweepPending = false
        } else if CalculatorMode.isOn {
            raise(calculator: true)
            lowerWhenClear()
        }
    }

    /// O app voltou a ficar ativo.
    static func settle() {
        // Destravada (o PIN ou o rosto vieram depois da trava): nada a varrer, e a capa sai.
        if PlatformGuards.walletOpen?() == true { sweepPending = false }
        // Sem capa e com sobra de uma trava (a trava com o app inativo por uma folha nossa, o Face ID): no modo calculadora,
        // a capa sobe ate a tela ficar limpa.
        if !isUp, sweepPending, !ScreenSweep.isClear, CalculatorMode.isOn { raise(calculator: true) }
        if isUp {
            lowerWhenClear()
        } else if sweepPending {
            ScreenSweep.closeEverything()
            if ScreenSweep.isClear { sweepPending = false }
        }
    }

    private static func lowerWhenClear() {
        generation &+= 1
        waitingSince = ProcessInfo.processInfo.systemUptime
        step(generation)
    }

    private static func step(_ mine: Int) {
        // Outra capa subiu (o app saiu de novo) ou a capa ja saiu: esta espera acabou. Inativo, espera o proximo `settle`
        // (o `didBecomeActive` e o `.active` do SwiftUI).
        guard mine == generation, isUp, UIApplication.shared.applicationState == .active else { return }
        let open = PlatformGuards.walletOpen?() ?? false
        switch ShieldLift.decide(walletOpen: open, sweepPending: sweepPending, screenClear: ScreenSweep.isClear,
                                 waited: ProcessInfo.processInfo.systemUptime - waitingSince) {
        case .lowerNow:
            // Destravada: a trava de antes ja passou (o PIN ou o rosto vieram depois dela).
            if open { sweepPending = false }
            lower()
        case .hideLeftoversAndLower:
            // O UIKit nao fechou em 2 s: o que sobrou some e para de receber toque, e a varredura segue no fim da transicao.
            ScreenSweep.hideLeftovers()
            sweepPending = false
            DispatchQueue.main.async { MainActor.assumeIsolated { if mine == generation { lower() } } }
        case .lowerNextTurn:
            sweepPending = false
            // A volta seguinte do laco: a tela de bloqueio (ou a calculadora) ja desenhada no lugar da carteira.
            DispatchQueue.main.async { MainActor.assumeIsolated { if mine == generation { lower() } } }
        case .sweepAndWait:
            ScreenSweep.closeEverything()
            DispatchQueue.main.asyncAfter(deadline: .now() + ShieldLift.retry) { MainActor.assumeIsolated { step(mine) } }
        }
    }
}

/// A janela da capa: as outras varreduras a reconhecem e nunca a tocam.
final class ShieldWindow: UIWindow {}

/// A regra da saida da capa, sem UIKit, para os testes.
enum ShieldLift: Equatable {
    /// Nenhuma trava desde a capa, ou a carteira destravada: a carteira volta como estava, ja.
    case lowerNow
    /// Travou e a tela ficou limpa: sai na volta seguinte do laco, com a tela de bloqueio desenhada.
    case lowerNextTurn
    /// Travou e ainda ha algo apresentado: varre de novo e espera, com a capa na tela.
    case sweepAndWait
    /// Travou e o que sobrou nao fechou no prazo: esconde o que sobrou (sem toque) e sai. Nunca com algo visivel por cima.
    case hideLeftoversAndLower

    static let retry: TimeInterval = 0.05
    /// O prazo da espera com a capa: depois dele, o que sobrou e escondido e a capa sai.
    static let limit: TimeInterval = 2

    static func decide(walletOpen: Bool, sweepPending: Bool, screenClear: Bool, waited: TimeInterval) -> ShieldLift {
        if walletOpen || !sweepPending { return .lowerNow }
        if screenClear { return .lowerNextTurn }
        return waited < limit ? .sweepAndWait : .hideLeftoversAndLower
    }
}

/// O que o travar fecha nas janelas do app.
@MainActor
enum ScreenSweep {
    /// As janelas do app, fora a capa.
    static var appWindows: [UIWindow] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).filter { !($0 is ShieldWindow) }
    }

    /// As janelas da carteira: as do nivel normal, onde mora a raiz do SwiftUI e tudo o que ela apresenta. A do PIN
    /// (`OverlayWindow`) fecha pelo `AuthCoordinator.cancel`, a do aviso pelo `ToastCenter.clearNow`, e a trava de versao,
    /// que nao mostra nada da carteira, fica por cima da tela do PIN de proposito (no modo calculadora ela sai ao travar).
    static var walletWindows: [UIWindow] {
        appWindows.filter { $0.windowLevel == .normal && !$0.isHidden }
    }

    /// Nada apresentado nem em transicao nas janelas da carteira.
    static var isClear: Bool {
        walletWindows.allSatisfy { window in
            guard let root = window.rootViewController else { return true }
            return root.presentedViewController == nil && inFlight(root) == nil
        }
    }

    /// O controlador da cadeia de apresentacoes com uma transicao agora (abrindo ou fechando).
    private static func inFlight(_ root: UIViewController) -> UIViewController? {
        var controller: UIViewController? = root
        while let current = controller {
            if current.isBeingPresented || current.isBeingDismissed || current.transitionCoordinator != nil { return current }
            controller = current.presentedViewController
        }
        return nil
    }

    /// O que ainda esta apresentado e nao fechou: some e para de receber toque, ate o `dismiss` que vem no fim da transicao.
    static func hideLeftovers() {
        for window in walletWindows {
            var controller = window.rootViewController?.presentedViewController
            while let current = controller {
                current.presentationController?.containerView?.isHidden = true
                current.view.isHidden = true
                controller = current.presentedViewController
            }
        }
        closeEverything()
    }

    static func closeEverything() {
        // So com a carteira travada: destravada, nada e fechado, nem o teclado de quem esta digitando. A volta de uma
        // transicao que terminou depois do destravar cai aqui e para.
        guard PlatformGuards.walletOpen?() != true else { return }
        // O teclado primeiro (o do iPhone, o Safe Keyboard, que e o `inputView` do campo, e o campo de um alerta).
        UIView.performWithoutAnimation {
            for window in appWindows { window.endEditing(true) }
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        for window in walletWindows {
            guard let root = window.rootViewController, root.presentedViewController != nil || inFlight(root) != nil else { continue }
            if let moving = inFlight(root) {
                // Abrindo ou fechando agora: o UIKit recusa o `dismiss`. Fecha no fim da transicao.
                moving.transitionCoordinator?.animate(alongsideTransition: nil) { _ in
                    MainActor.assumeIsolated {
                        closeEverything()
                        if PrivacyShield.sweepPending, !PrivacyShield.isUp, isClear { PrivacyShield.settle() }
                    }
                }
                continue
            }
            // A pilha inteira de uma vez: a raiz fecha tudo o que esta acima dela.
            root.dismiss(animated: false)
        }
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

    /// As teclas de um segredo (o teclado do PIN, sorteado, e o Safe Keyboard do codigo): na camada que sai em branco na
    /// captura (`protectedFromCapture`), onde a tecla apertada, que muda de tom, diria o digito ou a letra (revisao de
    /// 07/12/2026). Num iOS sem a camada, as teclas somem enquanto a tela e gravada ou espelhada, como na `CaptureGuard`.
    func secretKeysProtectedFromCapture() -> some View {
        Group {
            if SecureCanvas.isAvailable {
                protectedFromCapture()
            } else {
                modifier(CaptureHidesKeys())
            }
        }
    }
}

/// Sem a camada segura: as teclas somem e param enquanto a tela e gravada ou espelhada.
private struct CaptureHidesKeys: ViewModifier {
    @State private var captured = CaptureHidesKeys.anyScreenCaptured

    static var anyScreenCaptured: Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.contains { scene in
            scene.screen.isCaptured || scene.traitCollection.sceneCaptureState == .active
        }
    }

    func body(content: Content) -> some View {
        content
            .opacity(captured ? 0 : 1)
            .disabled(captured)
            .onAppear { captured = Self.anyScreenCaptured }
            .background(SceneCaptureProbe { captured = Self.anyScreenCaptured })
            .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in
                captured = Self.anyScreenCaptured
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                captured = Self.anyScreenCaptured
            }
    }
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
