import StoreKit
import SwiftUI

struct RootView: View {
    @Environment(AppSession.self) private var session
    @Environment(ToastCenter.self) private var toasts
    @Environment(AuthCoordinator.self) private var auth
    @Environment(Router.self) private var router
    @Environment(Portfolio.self) private var portfolio
    @Environment(\.scenePhase) private var scenePhase
    @State private var offeredBiometry = false
    /// A primeira carteira e guardada antes de as palavras aparecerem. Sem esta
    /// marca, a raiz trocava para a tela principal no instante do guardar e derrubava
    /// o fluxo em tela cheia: o dono caia na carteira sem ver as palavras.
    @State private var firstRun = false
    /// A abertura: o cadeado de pixels, animado, ate o app assentar (pedido do dono, 16/10/2026).
    ///
    /// Com o modo calculadora, nada de abertura com o cadeado: a calculadora vem direto. A tela de
    /// abertura do proprio iOS (`UILaunchScreen`) e fixa no Info.plist e aparece antes de o app
    /// rodar, com o modo ligado ou nao: por isso ela e so o fundo quase preto, sem emblema (o
    /// cadeado dela entregava a carteira por tras da calculadora, visto no iPhone em 28/11/2026).
    @State private var launching = true
    private let inbox = NotificationInbox.shared

    /// O modo demo (so em DEBUG) importa a carteira de teste sozinho: nao ha primeira
    /// carteira para acompanhar.
    private static var isDemo: Bool {
        #if DEBUG
        return DebugDemo.enabled
        #else
        return false
        #endif
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Palette.void.ignoresSafeArea()
            content
            if launching, !session.calculatorMode {
                LaunchCover().transition(.opacity).allowsHitTesting(false)
            }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(650))
            withAnimation(.easeOut(duration: 0.3)) { launching = false }
        }
        .onChange(of: scenePhase) { _, phase in
            session.scenePhaseChanged(phase)
            switch phase {
            case .active:
                // Depois do travar pelo prazo (`scenePhaseChanged`): a capa sai, ou espera a tela limpa se travou.
                PlatformGuards.sceneBecameActive()
                Task { await PriceAlertCenter.shared.check() }
                // Auditoria de 17/12/2026, M1 e M-1: as duas conferencias de todas as carteiras (as ordens acompanhadas e o aviso
                // de recebimento) so com uma carteira comum aberta, e pelo intervalo da troca (travado, no destravar).
                ReceiptForegroundCheck.run(session: session)
                LimitOrderForegroundCheck.run(session: session)
                Task { await LimitRenewalCenter.shared.refresh(session: session, portfolio: portfolio) }
                Task { await UpdateGuard.shared.check() }
                Task { await StoreSync.shared.run(session: session) }
            case .background: Task { await PriceAlertCenter.shared.reschedule() }
            default: break
            }
        }
        // O toque num alerta espera o app destravar e entao abre a moeda no Mercado.
        .onChange(of: inbox.request) { routeNotification() }
        .onChange(of: session.phase) { routeNotification() }
        // O aviso de recebimento confere as contas de agora (carteira nova, rede ligada ou
        // desligada, endereco UTXO novo).
        .task(id: session.phase == .unlocked ? ReceiptAccounts.signature(session) : nil) {
            guard session.phase == .unlocked else { return }
            await ReceiptWatchCenter.shared.sync(accounts: ReceiptAccounts.all(session))
        }
        // Pontes em curso: ao destravar, confere se chegaram (entrega conferida no destino).
        .task(id: session.phase == .unlocked ? session.selectedWallet?.id : nil) {
            guard session.phase == .unlocked else { return }
            await BridgeCenter.shared.refresh(session: session)
        }
        // Os alertas falam na moeda escolhida em Ativos (com bitcoin, em dolar); trocar
        // a moeda zera a base de cada um.
        .task(id: session.phase == .unlocked ? session.metadata.settings.alertCurrency : nil) {
            guard session.phase == .unlocked else { return }
            await PriceAlertCenter.shared.syncCurrency(session.metadata.settings.alertCurrency)
        }
        // Travar no meio da primeira carteira derruba o fluxo em tela cheia, mas a
        // carteira ja foi guardada antes das palavras. Ao destravar com carteira, a
        // primeira vez acabou: vai para a Carteira, onde o aviso de copia pendente leva a
        // gravar as palavras. Sem isto, a marca ficava ligada e o dono caia de novo na
        // oferta do Face ID e em "Sua primeira carteira" (visto no iPhone).
        .onChange(of: session.phase) { _, phase in
            if phase == .unlocked, !session.metadata.wallets.isEmpty { firstRun = false }
            // A checagem das ordens e a conferencia do recebimento que a volta para a frente pulou por estar travado (M1, M-1):
            // agora, com a carteira aberta.
            if phase == .unlocked, scenePhase == .active {
                ReceiptForegroundCheck.run(session: session)
                LimitOrderForegroundCheck.run(session: session)
            }
        }
        // A sessao da Escalibur Cold aberta pelo link, por cima da lista vazia: a Carteira aparece com ela.
        .onChange(of: session.coldSession?.id) { _, id in
            if id != nil { firstRun = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            session.deviceWillLock()
        }
        .onOpenURL { url in
            // O link universal da Escalibur Cold (`https://escaliburwallet.com/cold/abrir`): so liga o pedido, que espera a vez.
            if ColdOpenRequests.shared.receive(url) { return }
            if url.pathExtension.lowercased() == "esclbr" { router.incomingEnvelope = url }
        }
        .coldOpenLink()
        .onAppear {
            EnvelopeFile.sweepInbox()
            // O Safe Keyboard em todo campo, enquanto ligado (pedido do dono, 17/10/2026).
            let session = session
            SafeKeyboardInstaller.shared.isOn = { session.ownKeyboardOn }
            SafeKeyboardInstaller.shared.isLocked = { session.hardenedModeOn }
            SafeKeyboardInstaller.shared.session = session
            SafeKeyboardInstaller.shared.auth = auth
            PassphraseGate.shared.toasts = toasts
            session.onLock = { [auth, toasts] in
                auth.cancel()
                toasts.clearNow()
            }
            session.onLockCloses = { [router] in router.closeOnLock() }
            // Na volta ao app, o travar pelo prazo e decidido antes de a capa sair: a carteira nunca aparece um instante antes
            // da tela de bloqueio ou da calculadora.
            PlatformGuards.beforeUncover = { [session] in session.lockIfDueOnReturn() }
            PlatformGuards.walletOpen = { [session] in session.phase == .unlocked }
            session.onForget = { [portfolio] wallet in
                portfolio.forget(wallet)
                LimitOrderForegroundCheck.cancel()
                ReceiptForegroundCheck.cancel()
                WalletSwitchGap.shared.forget(wallet)
            }
            // A troca de carteira para as leituras da anterior, na hora: o saldo e o historico (re-auditoria de 17/12/2026, M-B).
            // De ou para uma silenciosa, o primeiro pedido da nova espera o intervalo (`WalletSwitchGap`), contado daqui.
            session.onWalletChange = { [portfolio] in
                portfolio.cancelRead()
                // A checagem das ordens acompanhadas (M1) e a conferencia do recebimento (M-1): ficam para a proxima volta do app
                // com uma comum aberta.
                LimitOrderForegroundCheck.cancel()
                ReceiptForegroundCheck.cancel()
                ActivityFeed.shared.cancelRead()
                // As vencidas, as trocas em curso e o vigia de 20 s da anterior tambem param (`LimitRenewalCenter.cancelReads`).
                LimitRenewalCenter.shared.cancelReads()
            }
            WalletSwitchGap.shared.selected = { [session] in session.phase == .unlocked ? session.selectedWallet : nil }
            SafeKeyboardInstaller.shared.start()
        }
        #if DEBUG
        .task { await DebugDemo.prepare(session: session, router: router, portfolio: portfolio) }
        .overlay(alignment: .top) { KeychainListingProbe() }
        #endif
    }

    private func routeNotification() {
        guard session.phase == .unlocked, let request = inbox.request else { return }
        inbox.request = nil
        if request.receipt {
            router.tab = .activity
            return
        }
        if request.orderID != nil {
            // Em "Todas as carteiras", a aba Trocar fica fechada: o aviso de uma ordem sai do modo e diz isso.
            if session.allWalletsMode {
                session.setAllWallets(false)
                router.tradeLocked = false
                toasts.show(String(localized: "Saiu de Todas as carteiras para mostrar suas ordens."), kind: .info)
            }
            router.tradeMode = .limit
            router.tab = .trade
            // Bug hunt L1 (17/12/2026): o toque leva a lista de ordens (o cartao das trocas), e nao ao formulario da ordem limite;
            // o "Agora nao" das trocas desta carteira deixa de valer (o dono veio por causa delas).
            LimitRenewalCenter.shared.showOrdersCard(session: session)
            Task { await LimitRenewalCenter.shared.refresh(session: session, portfolio: portfolio) }
            return
        }
        router.tab = .market
        router.pendingCoinID = request.coinID
    }

    @ViewBuilder
    private var content: some View {
        switch session.phase {
        case .onboarding:
            // Depois de apagar tudo, o fundo vazio da tela inteira ate as telas de cima sairem (`AppSession.onboardingHeld`).
            if session.onboardingHeld {
                Palette.void.ignoresSafeArea().transition(.opacity)
            } else {
                OnboardingFlow().transition(.opacity)
            }
        case .locked:
            // Modo calculadora: a calculadora no lugar da tela do PIN, sem Face ID automatico.
            if session.calculatorMode {
                CalculatorLockScreen().transition(.opacity)
            } else {
                LockView().transition(.opacity)
            }
        case .unlocked:
            if session.metadata.wallets.isEmpty || firstRun {
                Group {
                    // Com uma Escalibur Cold pareada e nenhuma carteira gravada, a lista vazia e a de toda abertura: a oferta do
                    // Face ID nao volta a cada vez.
                    if !offeredBiometry, !ColdPairings.shared.hasPairing, KeyServices.biometryAvailable, !session.biometryEnabled, !session.hardenedModeOn {
                        BiometryOfferView { offeredBiometry = true }
                    } else {
                        AddWalletView(isFirst: true) { firstRun = false }
                    }
                }
                .onAppear {
                    if session.metadata.wallets.isEmpty, !Self.isDemo {
                        firstRun = true
                        router.restart()
                    }
                }
            } else {
                MainTabs()
                    .fullScreenCover(item: Binding(
                        get: { router.incomingEnvelope.map { IncomingEnvelope(url: $0) } },
                        set: { if $0 == nil { router.incomingEnvelope = nil } }
                    )) { incoming in
                        OpenEnvelopeFlow(initialURL: incoming.url, fromAnotherApp: true) { router.incomingEnvelope = nil }
                    }
            }
        }
    }

    struct IncomingEnvelope: Identifiable {
        let url: URL
        var id: String { url.absoluteString }
    }
}

struct MainTabs: View {
    @Environment(Router.self) private var router
    @Environment(AppSession.self) private var session
    @Environment(ToastCenter.self) private var toasts
    @Environment(\.requestReview) private var requestReview

    /// A aba escolhida, com a Trocar recusada em "Todas as carteiras": a aba fica onde esta e o aviso diz por que. Um item
    /// desligado de verdade (`UITabBarItem.isEnabled`) nao recebe o toque, e o motivo nao apareceria.
    private var tabSelection: Binding<Router.Tab> {
        Binding(get: { router.tab }, set: { tab in
            if tab == .trade, router.tradeLocked {
                toasts.show(Router.tradeLockedReason, kind: .info)
                return
            }
            router.tab = tab
        })
    }

    /// O icone da aba Trocar: apagado em "Todas as carteiras" (ja pintado, para a cor da barra nao valer por cima).
    private var tradeTabIcon: Image {
        let size = UIImage.SymbolConfiguration(textStyle: .body, scale: .large)
        guard router.tradeLocked, let symbol = UIImage(systemName: "arrow.left.arrow.right", withConfiguration: size) else {
            return Image(systemName: "arrow.left.arrow.right")
        }
        return Image(uiImage: symbol.withTintColor(UIColor(Palette.inkDead), renderingMode: .alwaysOriginal))
    }

    /// `wallet.bifold` existe a partir do iOS 18; antes, a prancheta do `wallet.pass`.
    static var walletSymbol: String {
        if #available(iOS 18.0, *) { return "wallet.bifold" }
        return "wallet.pass"
    }

    var body: some View {
        TabView(selection: tabSelection) {
            WalletHomeView()
                .tabItem { Label("Carteira", systemImage: Self.walletSymbol) }
                .tag(Router.Tab.wallet)
            MarketView()
                .tabItem { Label("Mercado", systemImage: "chart.line.uptrend.xyaxis") }
                .tag(Router.Tab.market)
            TradeView()
                .tabItem { Label { Text("Trocar") } icon: { tradeTabIcon } }
                .tag(Router.Tab.trade)
            ActivityView()
                .tabItem { Label("Atividade", systemImage: "clock.arrow.circlepath") }
                .tag(Router.Tab.activity)
            SettingsView()
                .tabItem { Label("Ajustes", systemImage: "gearshape") }
                .tag(Router.Tab.settings)
        }
        .tint(Palette.accent)
        // O toque na aba Trocar recusado antes de a barra trocar de aba: pelo `tabSelection` so, o conteudo piscava preto
        // por um quadro antes de voltar (pedido do dono, 17/12/2026).
        .background(TradeTabGuard(locked: router.tradeLocked) { toasts.show(Router.tradeLockedReason, kind: .info) }
            .allowsHitTesting(false))
        .onChange(of: session.allWalletsMode, initial: true) { _, on in
            // Auditoria de 17/12/2026, L3: o modo que liga com a aba Trocar na tela (uma carteira importada depois, por exemplo)
            // leva para a Carteira: a troca nunca fica aberta com o modo ligado.
            if on, router.tab == .trade { router.tab = .wallet }
            router.tradeLocked = on
        }
        .modifier(LimitRenewalPrompts())
        .fullScreenCover(item: Bindable(router).flow, onDismiss: askForReview) { flow in
            switch flow {
            case .send(let asset): SendFlow(initialAsset: asset)
            }
        }
    }

    /// Fechado o segundo envio que a rede aceitou, a Apple pede a nota do app, uma vez so:
    /// e a pausa natural depois de a carteira ter servido (pedido do dono, 16/10/2026).
    private func askForReview() {
        // O envio fechado pelo travar nao pede nota: o pedido da Apple, com o nome do app, sairia por cima da tela de
        // bloqueio ou da calculadora.
        guard session.phase == .unlocked else { return }
        let settings = session.metadata.settings
        guard (settings.completedSends ?? 0) >= 2, settings.reviewAsked != true else { return }
        session.metadata.settings.reviewAsked = true
        try? session.persist()
        Task {
            try? await Task.sleep(for: .seconds(0.6))
            guard session.phase == .unlocked, UIApplication.shared.applicationState == .active else { return }
            requestReview()
        }
    }
}

/// A aba Trocar recusada em "Todas as carteiras" antes de a barra mudar de aba (17/12/2026). O `TabView` so avisa a escolha
/// depois de mostrar a aba, e a volta piscava o conteudo; o `UITabBarController` pergunta antes ao delegado dele. Um delegado
/// intermediario responde so essa pergunta, para a aba Trocar com o modo ligado, e repassa todo o resto ao do SwiftUI, como
/// estava (alcance pequeno no UIKit, como o `ContentSwipeBackDisabled`). Com o modo desligado, nada muda.
private struct TradeTabGuard: UIViewRepresentable {
    let locked: Bool
    let refuse: () -> Void
    /// A posicao da aba Trocar no `MainTabs` (Carteira, Mercado, Trocar, Atividade, Ajustes).
    static let tradeIndex = 2

    func makeCoordinator() -> Proxy { Proxy() }

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.proxy = context.coordinator
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        context.coordinator.locked = locked
        context.coordinator.refuse = refuse
        view.install()
        DispatchQueue.main.async { [weak view] in view?.install() }
    }

    final class Probe: UIView {
        weak var proxy: Proxy?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            install()
        }

        /// Poe o intermediario na frente do delegado do SwiftUI, uma vez (e de novo se o SwiftUI trocar o dele).
        func install() {
            guard let proxy, let root = window?.rootViewController, let bar = Self.tabBarController(in: root),
                  bar.delegate !== proxy else { return }
            proxy.original = bar.delegate
            bar.delegate = proxy
        }

        private static func tabBarController(in controller: UIViewController) -> UITabBarController? {
            if let bar = controller as? UITabBarController { return bar }
            for child in controller.children {
                if let bar = tabBarController(in: child) { return bar }
            }
            return nil
        }
    }

    @MainActor
    final class Proxy: NSObject, UITabBarControllerDelegate {
        weak var original: UITabBarControllerDelegate?
        var locked = false
        var refuse: () -> Void = {}

        func tabBarController(_ controller: UITabBarController, shouldSelect viewController: UIViewController) -> Bool {
            if locked, controller.viewControllers?.firstIndex(of: viewController) == TradeTabGuard.tradeIndex {
                refuse()
                return false
            }
            return original?.tabBarController?(controller, shouldSelect: viewController) ?? true
        }

        @available(iOS 18.0, *)
        func tabBarController(_ controller: UITabBarController, shouldSelectTab tab: UITab) -> Bool {
            let index = controller.tabs.firstIndex(of: tab) ?? tab.viewController.flatMap { controller.viewControllers?.firstIndex(of: $0) }
            if locked, index == TradeTabGuard.tradeIndex {
                refuse()
                return false
            }
            return original?.tabBarController?(controller, shouldSelectTab: tab) ?? true
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || (original?.responds(to: selector) ?? false)
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
        }
    }
}

/// A abertura do app, sem o modo calculadora: o cadeado no centro da tela inteira, com os pixels
/// cifrando, como em "Abrindo as palavras". A tela de abertura do iOS e so o fundo (sem emblema): o
/// cadeado surge num esmaecer curto, e nao de um quadro para o outro.
private struct LaunchCover: View {
    @State private var shown = false

    var body: some View {
        ZStack {
            Palette.void
            CipherEmblem(size: 88)
                .opacity(shown ? 1 : 0)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .onAppear { withAnimation(.easeOut(duration: 0.2)) { shown = true } }
    }
}
