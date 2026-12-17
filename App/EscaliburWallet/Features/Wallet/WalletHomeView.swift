import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import SwiftUI

/// P1: quanto eu tenho e em que.
struct WalletHomeView: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    @Environment(Router.self) private var router
    @Environment(ToastCenter.self) private var toasts
    @State private var switching = false
    @State private var addingWallet = false
    @State private var receiving = false
    @State private var backingUp = false
    /// Os ajustes da carteira fria, abertos pelo cartao "Conectada a este iPhone".
    @State private var coldSettings: UUID?
    /// O esqueleto dos ativos apareceu: as linhas que chegam depois dele entram num esmaecer.
    @State private var sawSkeleton = false
    #if DEBUG
    /// Os ganchos de demonstracao da fria (`-tela fria-...`), no simulador sem NFC.
    @State private var coldDemo: ColdDemoRoute?
    #endif

    private var wallet: WalletMeta? { session.selectedWallet }
    private var hide: Bool { session.metadata.settings.hideBalances }

    var body: some View {
        NavigationStack(path: Bindable(router).walletPath) {
            // Numa ZStack, e nao num Group: a raiz da pilha so esmaecia de uma tela para a outra com as duas na mesma camada.
            ZStack {
            // "Todas as carteiras" (17/12/2026): a soma de todas, na mesma pilha. A carteira de baixo continua escolhida, e o
            // detalhe de um ativo, o Receber e o Enviar seguem por ela.
            // Entrar e sair do modo: as duas telas trocam num esmaecer so, sem deslizar nem montar de novo a pilha (pedido do
            // dono, 17/12/2026).
            if session.allWalletsMode {
                AllWalletsHomeView(switching: $switching, receiving: $receiving)
                    .transition(.opacity)
            } else {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id(Self.top)
                    header
                    actions.padding(.top, Space.lg)
                    // Abrir a Escalibur Cold fica so em Adicionar carteira, nunca aqui (pedido do dono, 29/11/2026).
                    if let wallet, wallet.isCold {
                        ColdConnectedCard { coldSettings = wallet.id }
                            .padding(.horizontal, Space.gutter).padding(.top, Space.lg)
                    }
                    // Modo reforcado com "Esperar 24 horas": o Face ID mudou, e so o saldo vale
                    // ate a espera acabar.
                    if session.hardenedHold > 0 {
                        Banner(kind: .caution, title: AuthCoordinator.hardenedHoldMessage(session.hardenedHold))
                            .padding(.horizontal, Space.gutter)
                            .padding(.top, Space.lg)
                            .accessibilityIdentifier("reforcado-espera")
                    }
                    if let wallet, !wallet.hasBackup, !wallet.isWatchOnly {
                        Group {
                            if wallet.wordsConfirmed {
                                Banner(kind: .caution, title: String(localized: "Falta conferir a passphrase"),
                                       message: String(localized: "Digite a passphrase de novo, de onde você anotou, antes de receber."),
                                       actionTitle: String(localized: "Conferir agora")) { backingUp = true }
                            } else {
                                Banner(kind: .caution, title: String(localized: "Falta confirmar que você anotou as palavras"),
                                       message: String(localized: "Grave as \(wordCount(wallet)) palavras antes de receber. Leva 2 minutos."),
                                       actionTitle: String(localized: "Gravar agora")) { backingUp = true }
                            }
                        }
                        .padding(.horizontal, Space.gutter)
                        .padding(.top, Space.lg)
                    }
                    statusBanners
                    if DeviceIntegrity.suspicious {
                        Banner(kind: .caution, title: String(localized: "Este iPhone parece ter jailbreak"),
                               message: String(localized: "Apps de fora da App Store podem ler o que este app guarda. Para valor alto, prefira uma carteira de hardware."))
                            .padding(.horizontal, Space.gutter).padding(.top, Space.lg)
                    }
                    assets.padding(.top, Space.xl)
                    // A distribuicao vem depois da lista: primeiro o que a carteira tem,
                    // depois como isso se divide.
                    if portfolio.rows.count >= 2 {
                        VStack(alignment: .leading, spacing: Space.md) {
                            Text("Distribuição").typeStyle(.heading).foregroundStyle(Palette.ink)
                            AllocationDonut(rows: portfolio.rows.filter { !$0.outsideTotal }, hidden: hide)
                        }
                        .padding(.horizontal, Space.gutter)
                        .padding(.top, Space.xl)
                    }
                }
                .padding(.bottom, Space.xl)
            }
            // A Carteira abre sempre no topo, no nome e no saldo: com muitos "Outros tokens", as
            // listas preguicosas seguravam uma linha no lugar quando as linhas chegavam e
            // trocavam de ordem com os precos, e a tela descia (visto pelo dono, 16/10/2026).
            // As listas sao pilhas comuns; trocar de carteira volta ao topo.
            .defaultScrollAnchor(.top)
            .onChange(of: wallet?.id) { proxy.scrollTo(Self.top, anchor: .top) }
            .refreshable { await portfolio.refresh(wallet, session: session) }
            .background(Palette.void.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .statusBarBackdrop()
            }
            .transition(.opacity)
            }
            }
            .animation(Motion.crossfade, value: session.allWalletsMode)
            .navigationDestination(for: PortfolioRow.self) { row in
                AssetDetailView(row: row)
            }
            .navigationDestination(for: UnlistedHolding.self) { holding in
                OtherTokenDetailView(holding: holding)
            }
            .navigationDestination(for: ManageAssetsRoute.self) { _ in ManageAssetsView() }
        }
        #if DEBUG
        // As telas que nao dependem do saldo abrem logo, depois de a Carteira assentar: a
        // leitura de todas as redes passava dos 20 s, e apresentada cedo demais a folha as
        // vezes nao abria (visto nos testes de interface).
        .task {
            guard DebugDemo.screen != nil else { return }
            await DebugDemo.settle()
            if ["receber", "receber-btc"].contains(DebugDemo.screen) { receiving = true }
            if DebugDemo.screen == "revelar" { backingUp = true }
            if DebugDemo.screen == "adicionar" { addingWallet = true }
            if ["carteiras", "todas-seletor", "carteiras-agrupar", "carteiras-sair"].contains(DebugDemo.screen) { switching = true }
            if DebugDemo.screen == "gerenciar" { router.walletPath.append(ManageAssetsRoute()) }
            if let screen = DebugDemo.screen, screen.hasPrefix("fria-") {
                if screen == "fria-ajustes" { coldSettings = session.metadata.wallets.first(where: \.isCold)?.id }
                else { coldDemo = ColdDemoRoute(id: screen) }
            }
            // `-tela ocultar`: oculta e mostra o saldo sozinho, para conferir a troca em video.
            while DebugDemo.screen == "ocultar", !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2.2))
                withAnimation(.easeInOut(duration: 0.4)) { session.metadata.settings.hideBalances.toggle() }
            }
        }
        #endif
        .task(id: wallet?.id) {
            portfolio.show(wallet, session: session)
            await portfolio.refresh(wallet, session: session, force: false)
            // O historico comeca a ler logo depois do saldo, longe da rajada da abertura:
            // ao abrir a Atividade, ele ja esta na tela.
            let disabled = session.metadata.settings.disabledChainIDs
            let balances = portfolio.balances
            Task { await ActivityFeed.shared.load(wallet, disabled: disabled, session: session, balances: balances) }
            // O aviso de recebimento nao liga sozinho: liga em Ajustes, Aviso de recebimento,
            // onde o preco dele esta dito (auditoria de privacidade, 22/10/2026). Os alertas de
            // preco, que so levam a lista de moedas e nenhum endereco, seguem ligados de fabrica.
            await PriceAlertDefaults.enableByDefault(session)
            #if DEBUG
            // As telas que dependem do saldo esperam a leitura acima.
            if DebugDemo.screen == "detalhe", let first = portfolio.rows.first { router.walletPath.append(first) }
            if DebugDemo.screen == "suspeito", let token = portfolio.suspicious.first { router.walletPath.append(token.holding) }
            if DebugDemo.screen == "outro", let token = portfolio.others.first { router.walletPath.append(token.holding) }
            #endif
        }
        .sheet(isPresented: $switching) {
            WalletSwitcherSheet(onAdd: { switching = false; addingWallet = true })
        }
        .sheet(isPresented: $receiving) { ReceiveSheet(preselected: Self.demoReceiving) }
        #if DEBUG
        .fullScreenCover(item: $coldDemo) { route in ColdDemo.view(route.id, session: session) { coldDemo = nil } }
        #endif
        .sheet(item: Binding(get: { coldSettings.map(ColdSettingsRoute.init) }, set: { coldSettings = $0?.id })) { route in
            NavigationStack { ColdSettingsView(walletID: route.id) }
        }
        #if DEBUG
        .modifier(DemoEnvelopes())
        #endif
        .fullScreenCover(isPresented: $addingWallet) { AddWalletView(isFirst: false) { addingWallet = false } }
        .fullScreenCover(isPresented: $backingUp) {
            if let wallet { BackupNowFlow(wallet: wallet) { backingUp = false } }
        }
    }

    /// `-tela receber-btc` abre Receber ja no bitcoin (captura da loja). Fora do modo
    /// demo, Receber abre na lista.
    private static var demoReceiving: Asset? {
        #if DEBUG
        if DebugDemo.screen == "receber-btc" { return .native(.bitcoin) }
        #endif
        return nil
    }

    // MARK: Unidade do total

    /// A escolhida, se ha cotacao para ela agora; senao a moeda do app.
    private var unit: Fmt.DisplayUnit {
        let saved = session.metadata.settings.totalUnit.flatMap(Fmt.DisplayUnit.init(rawValue:)) ?? Fmt.DisplayUnit(session.currency)
        return availableUnits.contains(saved) ? saved : Fmt.DisplayUnit(session.currency)
    }

    private var availableUnits: [Fmt.DisplayUnit] {
        Fmt.DisplayUnit.allCases.filter { portfolio.convert(1, to: $0, base: session.currency) != nil }
    }

    private var unitBinding: Binding<Fmt.DisplayUnit> {
        Binding(get: { unit }, set: { newValue in
            // A escolha daqui vale para o app todo: precos, graficos, Mercado e alertas.
            let old = session.metadata.settings.currency
            let changed = session.metadata.settings.choose(newValue)
            // As horas das cotacoes vao junto com o cache (pentest de 15/12/2026, D11).
            if changed {
                session.metadata.quoteCache = [:]
                session.metadata.quoteDates = nil
            }
            try? session.persist()
            if changed { portfolio.currencyChanged(session.selectedWallet, session: session, from: old) }
        })
    }

    private var shownTotal: Double { portfolio.convert(portfolio.total, to: unit, base: session.currency) ?? portfolio.total }
    private var shownChange: Double { portfolio.convert(portfolio.change24hFiat, to: unit, base: session.currency) ?? portfolio.change24hFiat }

    static func signed(_ value: Double, _ unit: Fmt.DisplayUnit) -> String {
        let sign = value < 0 ? Fmt.minus : (value > 0 ? "+" : "")
        return String(localized: "\(sign)\(unit.symbol)\u{00A0}\(Fmt.grouped(abs(value), fractionDigits: unit.fractionDigits))")
    }

    private func wordCount(_ wallet: WalletMeta) -> Int {
        if case .phrase(let count) = wallet.kind { return count }
        return 12
    }

    // MARK: Cabecalho

    private static let top = "carteira-topo"

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                // O copiar endereco fica na lista que abre daqui (pedido do dono, 18/10/2026).
                Button { switching = true } label: {
                    HStack(spacing: Space.xs) {
                        // A carteira com passphrase leva o cadeado tambem no nome, no alto.
                        if wallet?.hasPassphrase == true {
                            Image(systemName: "lock.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                                .accessibilityLabel("Carteira com passphrase")
                        }
                        Text(wallet?.name ?? String(localized: "Carteira")).typeStyle(.action).foregroundStyle(Palette.ink).lineLimit(1)
                        if wallet?.isWatchOnly == true {
                            Group { if wallet?.isCold == true { Text("Fria") } else { Text("Só observar") } }
                                .typeStyle(.label).foregroundStyle(Palette.inkSoft)
                                .padding(.horizontal, 6).frame(height: Height.badge)
                                .background(RoundedRectangle(cornerRadius: Radius.badge).fill(Palette.rail))
                        }
                        Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                    }
                    .frame(minHeight: Height.touch)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("carteira-nome")
                Spacer()
                Button {
                    // Ocultar anima (pedido do dono, 22/10/2026), nunca corte seco. A gravacao dos
                    // metadados (cifrar e escrever no disco) espera a animacao: feita no mesmo toque,
                    // ela segurava a tela justo no comeco do desfoque, e no aparelho o saldo sumia
                    // seco (relato do dono, 23/10/2026).
                    withAnimation(.easeInOut(duration: 0.4)) { session.metadata.settings.hideBalances.toggle() }
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(600))
                        try? session.persist()
                    }
                } label: {
                    Image(systemName: hide ? "eye.slash" : "eye")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Palette.inkSoft)
                        .frame(width: Height.touch, height: Height.touch, alignment: .trailing)
                }
                .accessibilityLabel(hide ? "Mostrar valores" : "Ocultar valores")
            }
            .padding(.horizontal, Space.gutter)

            HStack(alignment: .center) {
                Text("Saldo total").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                Spacer()
                UnitPicker(selection: unitBinding, available: availableUnits)
            }
            .padding(.horizontal, Space.gutter).padding(.top, Space.md)

            BalanceFigure(value: shownTotal, symbol: unit.symbol, fractionDigits: unit.fractionDigits, hidden: hide)
                .padding(.horizontal, Space.gutter).padding(.top, Space.xxs)

            changeLine
                .padding(.horizontal, Space.gutter).padding(.top, Space.xxs)
            // Sem a linha "≈ ... em N tokens fora do total" sob o total (decisao do dono, 16/12/2026): o total continua sem eles.
        }
    }

    @ViewBuilder
    private var changeLine: some View {
        if hide || portfolio.total == 0 {
            Text(" ").typeStyle(.row)
        } else {
            let color = portfolio.change24hFiat > 0 ? Palette.up : (portfolio.change24hFiat < 0 ? Palette.down : Palette.inkSoft)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(Self.signed(shownChange, unit)) (\(Fmt.percent(portfolio.change24hPercent)))")
                    .typeStyle(.row).foregroundStyle(color)
                Text(portfolio.failedChains.isEmpty ? "24h" : "24h, sem \(portfolio.failedChains.map(\.name).joined(separator: ", "))")
                    .typeStyle(.note).foregroundStyle(Palette.inkMuted)
            }
            .contentTransition(.numericText())
        }
    }

    private var actions: some View {
        HStack(spacing: 0) {
            // A fria: envia pelos dois toques do PEDIDO-COMPLETO 2.1 (o aparelho assina), le saldos, recebe e troca (a mesma aba
            // da quente; o aparelho assina cada pedido).
            if wallet?.isCold == true {
                QuickAction(title: String(localized: "Enviar"), systemImage: "arrow.up") { router.present(.send(nil)) }
                    .accessibilityIdentifier("acao-enviar-fria")
                QuickAction(title: String(localized: "Receber"), systemImage: "arrow.down") { receiving = true }
                    .accessibilityIdentifier("acao-receber")
                if !TradeEngines.chains.isEmpty {
                    QuickAction(title: String(localized: "Trocar"), systemImage: "arrow.left.arrow.right") { router.tab = .trade }
                        .accessibilityIdentifier("acao-trocar-fria")
                }
            }
            if wallet?.isWatchOnly != true {
                QuickAction(title: String(localized: "Enviar"), systemImage: "arrow.up") { router.present(.send(nil)) }
            }
            // A de so observar nao recebe por aqui (pedido do dono, 22/10/2026): sem a chave, o
            // que chega nao sai pelo app.
            if wallet?.isWatchOnly != true {
                QuickAction(title: String(localized: "Receber"), systemImage: "arrow.down") { receiving = true }
                    .accessibilityIdentifier("acao-receber")
            }
            if wallet?.isWatchOnly != true, !TradeEngines.chains.isEmpty {
                QuickAction(title: String(localized: "Trocar"), systemImage: "arrow.left.arrow.right") { router.tab = .trade }
            }
        }
        .padding(.horizontal, Space.xs)
    }

    @ViewBuilder
    private var statusBanners: some View {
        if portfolio.offline, let updated = portfolio.lastUpdated {
            Banner(kind: .neutral, title: String(localized: "Sem internet. Valores de \(Fmt.relative(updated, inSentence: true))."))
                .flatStyle()
                .padding(.horizontal, Space.gutter).padding(.top, Space.lg)
        } else if portfolio.offline {
            // Sem cache nenhum (primeira abertura, carteira recem importada): sem este
            // aviso a tela mostraria saldo zero, e zero parece frase errada.
            Banner(kind: .neutral, title: String(localized: "Sem internet. Os saldos aparecem quando a conexão voltar."),
                   actionTitle: String(localized: "Tentar de novo")) {
                Task { await portfolio.refresh(wallet, session: session) }
            }
            .flatStyle()
            .padding(.horizontal, Space.gutter).padding(.top, Space.lg)
        } else if let failed = portfolio.unreadChains.first, !portfolio.offline {
            // Tambem a rede que leu, mas nao um token da lista (`ChainBalance.carried`, pentest de 15/12/2026, D12).
            Banner(kind: .neutral, title: Self.unreadTitle(portfolio.unreadChains, first: failed),
                   actionTitle: String(localized: "Tentar de novo")) {
                Task { await portfolio.refresh(wallet, session: session) }
            }
            .flatStyle()
            .padding(.horizontal, Space.gutter).padding(.top, Space.lg)
        }
        // Nenhum aviso sobre precos (decisao do dono, 16/12/2026: "tira isso, sem esse aviso, sem esse relogio e sem esse
        // grayed out"): o ultimo preco conhecido aparece como um preco de agora, na linha e no total.
    }

    /// O aviso das redes nao lidas. Pentest de 15/12/2026, F7: com mais de uma, ate dois nomes e "e mais N", e sem "os outros
    /// estao em dia" (antes so a primeira aparecia, e a frase dizia que as outras, tambem nao lidas, estavam em dia).
    static func unreadTitle(_ chains: [Chain], first: Chain) -> String {
        switch chains.count {
        case ...1:
            return first.id == "xrpl" ? String(localized: "Não foi possível ler o saldo no \(first.name). Os outros estão em dia.")
                : String(localized: "Não foi possível ler o saldo na \(first.name). Os outros estão em dia.")
        case 2:
            return String(localized: "Não foi possível ler o saldo nestas redes: \(chains[0].name) e \(chains[1].name).")
        default:
            return String(localized: "Não foi possível ler o saldo nestas redes: \(chains[0].name), \(chains[1].name) e mais \(chains.count - 2).")
        }
    }

    // MARK: Ativos

    private var assets: some View {
        VStack(alignment: .leading, spacing: 0) {
        HStack {
            Text("Ativos").typeStyle(.heading).foregroundStyle(Palette.ink)
            if portfolio.loading { ProgressView().tint(Palette.inkMuted).scaleEffect(0.7).accessibilityIdentifier("ativos-carregando") }
            Spacer()
            NavigationLink(value: ManageAssetsRoute()) {
                Text("Gerenciar").typeStyle(.body).foregroundStyle(Palette.inkSoft).frame(minHeight: Height.touch)
            }
            .accessibilityIdentifier("gerenciar-ativos")
        }
        .padding(.horizontal, Space.gutter)

        if portfolio.rows.isEmpty {
            if portfolio.loading && portfolio.lastUpdated == nil {
                skeleton.padding(.top, Space.xs)
                    .onAppear { sawSkeleton = true }
            } else if portfolio.lastUpdated == nil, portfolio.offline || !portfolio.failedChains.isEmpty {
                unreadState.padding(.top, Space.md)
            } else {
                emptyState.padding(.top, Space.md)
            }
        } else {
            // Pilha comum, nao preguicosa: a lista e curta, e a preguicosa segurava uma linha
            // no lugar quando a ordem mudava com os precos, e a tela descia.
            VStack(spacing: 0) {
                ForEach(portfolio.rows) { row in
                    NavigationLink(value: row) {
                        AssetRowView(row: row, currency: session.currency, hidden: hide,
                                     unit: unit, rate: portfolio.convert(1, to: unit, base: session.currency),
                                     awaitingPrice: portfolio.awaitingPrice(row),
                                     priceFailed: portfolio.quotesFailed && row.coingeckoID != nil)
                            // So o ultimo saldo conhecido, nao lido agora: apagado, com o aviso da rede em cima (pentest de
                            // 15/12/2026, D12).
                            .opacity(row.allNotReadNow ? 0.45 : 1)
                    }
                    .buttonStyle(RowStyle())
                }
            }
            .padding(.top, Space.xs)
            // Depois do esqueleto, as linhas chegam num esmaecer, sem pular (pedido do dono, 17/12/2026).
            .fadesIn(sawSkeleton)
        }
        if !portfolio.others.isEmpty || !portfolio.suspicious.isEmpty {
            OtherTokensSection().padding(.top, portfolio.rows.isEmpty ? Space.md : Space.lg)
        }
        if portfolio.unknownTokens > 0 {
            NavigationLink(value: ManageAssetsRoute()) {
                HStack(spacing: 4) {
                    Text(portfolio.unknownTokens == 1 ? "1 token sem leitura escondido" : "\(portfolio.unknownTokens) tokens sem leitura escondidos")
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    Image(systemName: "chevron.forward").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                }
                .frame(minHeight: Height.touch)
            }
            .padding(.horizontal, Space.gutter).padding(.top, Space.xs)
        }
        }
    }

    private var skeleton: some View {
        VStack(spacing: 0) {
            ForEach(0..<4, id: \.self) { _ in
                HStack(spacing: Space.sm) {
                    SkeletonCircle(size: 40)
                    VStack(alignment: .leading, spacing: 8) { SkeletonBar(width: 56); SkeletonBar(width: 88) }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 8) { SkeletonBar(width: 72); SkeletonBar(width: 48) }
                }
                .padding(.horizontal, Space.gutter)
                .frame(minHeight: Height.row)
            }
        }
    }

    /// Nenhum saldo lido ainda: nao e carteira vazia, e leitura que nao aconteceu.
    private var unreadState: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Os saldos ainda não foram lidos").typeStyle(.row).foregroundStyle(Palette.ink)
            Text("As redes não responderam agora. Isso não quer dizer que a carteira está vazia: os valores aparecem quando a leitura der certo.")
                .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xxs)
                .fixedSize(horizontal: false, vertical: true)
            SecondaryButton(title: String(localized: "Tentar de novo")) { Task { await portfolio.refresh(wallet, session: session) } }
                .padding(.top, Space.md)
        }
        .padding(Space.md)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
        .padding(.horizontal, Space.gutter)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Um endereço em cada rede").typeStyle(.row).foregroundStyle(Palette.ink)
            Text("Esta carteira já tem endereço em Bitcoin, Ethereum, Base, Solana, XRP Ledger, Stellar e outras. Receba em qualquer um para começar.")
                .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xxs)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: -6) {
                ForEach([Chain.bitcoin, .ethereum, .solana, .xrpl, .stellar, .tron, .base], id: \.id) { chain in
                    NetworkBadge(chain: chain, size: 28, ring: Palette.body)
                }
            }
            .padding(.top, Space.md)
            Text("No XRP Ledger e na Stellar, a conta passa a existir no primeiro recebimento de 1 XRP ou 1 XLM, que ficam reservados pela rede.")
                .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.md)
                .fixedSize(horizontal: false, vertical: true)
            if wallet?.isWatchOnly != true || wallet?.isCold == true {
                SecondaryButton(title: String(localized: "Receber")) { receiving = true }.padding(.top, Space.md)
            }
        }
        .padding(Space.md)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
        .padding(.horizontal, Space.gutter)
    }
}

/// O saldo grande: "R$" menor e mais claro, o numero em peso, digitos tabulares.
struct BalanceFigure: View {
    let value: Double
    let symbol: String
    var fractionDigits: Int = 2
    var hidden: Bool = false
    /// Quantos pontos ja entraram, ao ocultar.
    @State private var dots = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var symbolText: some View {
        Text(symbol)
            .font(.system(size: 24, weight: .semibold))
            .foregroundStyle(Palette.inkSoft)
            .contentTransition(.opacity)
    }

    /// Ocultar e mostrar em pixels (pedido do dono, 24/10/2026): o numero se cifra numa frente
    /// de pixels e os pontos entram; ao mostrar, os pixels cobrem o lugar e a frente o descobre.
    private var numberTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .modifier(active: PixelVeil(progress: 1, reveal: true), identity: PixelVeil(progress: 0, reveal: true))
                .animation(.linear(duration: PixelVeil.duration)),
            removal: .modifier(active: PixelVeil(progress: 1, reveal: false), identity: PixelVeil(progress: 0, reveal: false))
                .animation(.linear(duration: PixelVeil.duration))
        )
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            // O simbolo do lado em que a regiao escreve dinheiro: "R$ 10" e "10 €".
            if Fmt.symbolFirst { symbolText }
            // Um sobre o outro: na troca, o numero e os pontos dividem o lugar, sem empurrar.
            ZStack(alignment: .leading) {
                if hidden {
                    // Os pontos entram um a um, da esquerda para a direita, quando os pixels se apagam.
                    HStack(spacing: 0) {
                        ForEach(0..<6, id: \.self) { index in
                            Text(verbatim: "•").typeStyle(.display).foregroundStyle(Palette.ink)
                                .scaleEffect(index < dots ? 1 : 0.3)
                                .opacity(index < dots ? 1 : 0)
                                .animation(.spring(response: 0.32, dampingFraction: 0.62), value: dots)
                        }
                    }
                    .transition(.opacity.animation(.easeOut(duration: 0.15)))
                } else {
                    // O inteiro sozinho no tamanho grande; as casas menores e mais claras,
                    // como o simbolo, na mesma linha de base.
                    let text = Fmt.grouped(value, fractionDigits: fractionDigits)
                    let parts = text.components(separatedBy: Fmt.decimal)
                    (Text(verbatim: parts[0]).style(.display).foregroundColor(Palette.ink)
                     + Text(verbatim: Fmt.decimal + (parts.count > 1 ? parts[1] : String(repeating: "0", count: fractionDigits)))
                        .font(.system(size: fractionDigits > 2 ? 22 : 28, weight: .bold).monospacedDigit()).foregroundColor(Palette.inkSoft))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .contentTransition(.numericText(value: value))
                        .animation(Motion.number, value: value)
                        .transition(numberTransition)
                }
            }
            if !Fmt.symbolFirst { symbolText }
        }
        .accessibilityElement(children: .combine)
        .onAppear { dots = hidden ? 6 : 0 }
        .onChange(of: hidden) { _, now in
            dots = 0
            guard now else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(reduceMotion ? 0 : Int(PixelVeil.duration * PixelVeil.coverShare * 1000)))
                for step in 1...6 where hidden {
                    dots = step
                    try? await Task.sleep(for: .milliseconds(45))
                }
            }
        }
    }
}

/// R$, US$, €, ₿: em que unidade o total aparece. Capsulas pequenas, a escolhida
/// preenchida; a troca anima o numero.
struct UnitPicker: View {
    @Binding var selection: Fmt.DisplayUnit
    let available: [Fmt.DisplayUnit]
    @Namespace private var namespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(available, id: \.self) { unit in
                Button {
                    withAnimation(Motion.select) { selection = unit }
                } label: {
                    Text(unit.symbol)
                        .typeStyle(.label)
                        .foregroundStyle(selection == unit ? Palette.ink : Palette.inkMuted)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                        .background {
                            if selection == unit {
                                Capsule(style: .continuous).fill(Palette.control)
                                    .matchedGeometryEffect(id: "unidade", in: namespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(unit.name)
                .accessibilityAddTraits(selection == unit ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule(style: .continuous).fill(Palette.body))
        .sensoryFeedback(.selection, trigger: selection)
    }
}

/// Uma linha de ativo, 64pt, sem filete. Nos tamanhos de texto de acessibilidade, os
/// valores descem para linhas proprias: numero nunca quebra no meio.
struct AssetRowView: View {
    let row: PortfolioRow
    let currency: Fmt.Currency
    var hidden: Bool = false
    /// A unidade escolhida no total (R$, US$, € ou ₿), e quanto vale 1 da moeda do app
    /// nela. Sem a cotacao de referencia, a linha fica na moeda do app.
    var unit: Fmt.DisplayUnit? = nil
    var rate: Double? = nil
    /// A cotacao ainda vem: a barra que brilha no lugar do valor.
    var awaitingPrice = false
    /// A consulta dos precos da lista nao respondeu: "nao carregou", e nao "sem preco" (puxar a lista tenta de novo).
    var priceFailed = false
    /// Uma nota curta ao lado do simbolo ("em 2 carteiras", em Todas as carteiras).
    var note: String? = nil
    /// So a logo embarcada ou guardada (`CoinLogo.storedOnly`): as linhas de "Todas as carteiras".
    var storedLogoOnly = false

    private var shownUnit: Fmt.DisplayUnit { rate != nil ? (unit ?? Fmt.DisplayUnit(currency)) : Fmt.DisplayUnit(currency) }
    private func shown(_ value: Double) -> Double { value * (rate ?? 1) }
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        Group {
            if dynamicType.isAccessibilitySize { stacked } else { inline }
        }
        .padding(.horizontal, Space.gutter)
        .padding(.vertical, dynamicType.isAccessibilitySize ? Space.sm : 0)
        .frame(minHeight: Height.row)
        .contentShape(Rectangle())
    }

    private var inline: some View {
        HStack(spacing: Space.sm) {
            logo
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: row.symbol).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                    if let note { Text(note).typeStyle(.label).foregroundStyle(Palette.inkMuted).lineLimit(1) }
                }
                HStack(spacing: 6) {
                    if row.isCustom { TokenBadge(row.imitatesKnown ? .suspicious : .custom) }
                    priceAndChange
                }
            }
            .layoutPriority(1)
            Spacer(minLength: Space.sm)
            VStack(alignment: .trailing, spacing: 2) {
                fiatValue
                amount
            }
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(spacing: Space.sm) {
                logo
                Text(verbatim: row.symbol).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                if row.isCustom { TokenBadge(row.imitatesKnown ? .suspicious : .custom) }
                if let note { Text(note).typeStyle(.label).foregroundStyle(Palette.inkMuted) }
            }
            fiatValue
            amount
            HStack(spacing: 6) { priceAndChange }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var logo: some View {
        CoinLogo(
            coingeckoID: row.logoID, symbol: row.symbol, size: 40,
            network: row.positions.count == 1 ? row.positions.first?.asset.chain : nil,
            networkCount: row.positions.count, unverified: row.origin != nil,
            logoAsset: row.contractLogoAsset, storedOnly: storedLogoOnly
        )
    }

    @ViewBuilder
    private var priceAndChange: some View {
        if let price = row.price {
            Text(Fmt.price(shown(price), unit: shownUnit)).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                .lineLimit(1).minimumScaleFactor(0.7)
        } else if awaitingPrice {
            ShimmerBar(width: 58, height: 10)
        }
        // O ultimo preco conhecido aparece como um preco de agora, com a variacao de 24 h que ele trouxe (decisao do dono,
        // 16/12/2026: sem relogio e sem tom apagado).
        if let change = row.change24h {
            Text(Fmt.percent(change)).typeStyle(.note)
                .foregroundStyle(change > 0.004 ? Palette.up : (change < -0.004 ? Palette.down : Palette.inkSoft))
                .lineLimit(1).fixedSize()
        }
    }

    @ViewBuilder
    private var fiatValue: some View {
        if !hidden, row.fiatValue == nil, awaitingPrice {
            ShimmerBar(width: 72, height: 14).padding(.vertical, 3)
        } else {
            // Fora do total (token que chegou sozinho, preco de uma fonte so): o valor com "≈", em tom apagado.
            let estimate = row.outsideTotal && !hidden && row.fiatValue != nil
            Text(hidden ? Redaction.fiat : (row.fiatValue.map { (estimate ? "≈ " : "") + Fmt.value(shown($0), unit: shownUnit) }
                 ?? (priceFailed ? String(localized: "não carregou") : String(localized: "sem preço"))))
                .typeStyle(.row).foregroundStyle(estimate ? Palette.inkSoft : Palette.ink)
                .lineLimit(1).minimumScaleFactor(0.6)
        }
    }

    private var amount: some View {
        Text(hidden ? Redaction.short : Fmt.crypto(row.totalAmount, decimals: row.decimals, symbol: row.symbol, style: row.isStablecoin ? .stable : .list))
            .typeStyle(.note).foregroundStyle(Palette.inkSoft)
            .lineLimit(1).minimumScaleFactor(0.6)
    }
}

/// P2: trocar de carteira.
struct WalletSwitcherSheet: View {
    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    @Environment(ToastCenter.self) private var toasts
    @Environment(\.dismiss) private var dismiss
    /// A linha com o apagar a mostra, e a carteira no popup de apagar.
    @State private var swiped: UUID?
    @State private var deleting: WalletMeta?
    let onAdd: () -> Void
    @State private var renaming: WalletMeta?
    @State private var newName = ""
    @State private var reorder = WalletReorder()
    /// Copiar o endereco de uma carteira, numa tela com cada rede e o icone dela (pedido do
    /// dono, 17/10/2026). Antes no alto da Carteira; agora aqui, em cada carteira (pedido do
    /// dono, 18/10/2026).
    @State private var copying: WalletMeta?
    /// "Todas as carteiras" (pedido do dono, 17/12/2026): no modo, as carteiras juntas numa linha so (true) ou abertas embaixo
    /// dela (false). nil: juntas, como a folha abre no modo.
    @State private var collapsedChoice: Bool?
    /// Uma carteira escolhida: a folha fecha com a lista parada como estava (nada se mexe enquanto ela desce).
    @State private var frozen: Layout?
    /// O modo pedido pelo botao, antes de ir para a sessao: a lista se junta na hora, e a Carteira por baixo troca depois de a
    /// mola assentar (trocar as duas no mesmo quadro travava o comeco do juntar). `commits` descarta o pedido que ficou velho.
    @State private var requested: Bool?
    @State private var commits = 0
    /// A altura visivel da lista: as linhas abaixo dela nao voam no juntar, so esmaecem.
    @State private var viewport: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Quantas carteiras aparecem na pilha da linha "Todas as carteiras", e quanto uma fica ao lado da outra.
    private static let stacked = 3
    private static let pileStep: CGFloat = 10
    /// O juntar e o abrir (pedido do dono, 17/12/2026: rapido e liso): uma mola so, de uns 0,32 s, para as linhas, os icones,
    /// os fundos e a altura da lista; cada linha 12 ms depois da de cima, no maximo 36 ms; os textos so esmaecem, no primeiro
    /// terco quando saem e no ultimo quando entram.
    private static let spring = Animation.spring(response: 0.32, dampingFraction: 0.86)
    private static let stagger = 0.012
    private static let staggerCap = 0.036
    private static let textOut = Animation.easeOut(duration: 0.1)
    private static let textIn = Animation.easeIn(duration: 0.11).delay(0.2)
    /// A nota embaixo da lista so volta com a lista ja aberta, parada: antes, ela passava por cima das linhas crescendo.
    private static let noteIn = Animation.easeOut(duration: 0.14).delay(0.38)
    /// Quando o modo vai para a sessao: a mola ja assentou.
    private static let settle = 0.36
    private static let top = "lista-topo"

    private struct Layout: Equatable {
        /// A linha "Todas as carteiras" no alto: no modo.
        let pinned: Bool
        /// As carteiras juntas nela (so no modo).
        let collapsed: Bool
    }
    private var layout: Layout {
        if let frozen { return frozen }
        let pinned = requested ?? session.allWalletsMode
        return Layout(pinned: pinned, collapsed: pinned && (collapsedChoice ?? true))
    }
    private var pinned: Bool { layout.pinned }
    private var collapsed: Bool { layout.collapsed }
    /// A linha da carteira leva o "escolhida": fora do modo.
    private func isChosen(_ wallet: WalletMeta) -> Bool { !pinned && wallet.id == session.selectedWallet?.id }

    var body: some View {
        ScrollViewReader { proxy in
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: String(localized: "Carteiras"), close: { dismiss() }, beside: allWalletsToggle(proxy))
            #if DEBUG
            .task { await demo(proxy) }
            #endif
            ScrollView {
                let wallets = session.metadata.wallets
                VStack(alignment: .leading, spacing: 0) {
                    // As linhas em camadas, cada uma no seu lugar calculado: os fundos por baixo, as linhas por cima (a primeira
                    // carteira na frente da pilha), e a linha "Todas as carteiras" em cima de tudo. Nada entra nem sai da tela
                    // no juntar: as mesmas linhas sobem, sem transicao de entrada ou saida, sem pulo nem piscar.
                    ZStack(alignment: .top) {
                        Palette.rail.frame(height: Height.row)
                            .opacity(pinned ? 1 : 0)
                            .animation(reduceMotion ? Motion.fade : Self.spring, value: layout)
                        ForEach(Array(wallets.enumerated()), id: \.element.id) { index, wallet in
                            rowTile(wallet, index: index, count: wallets.count)
                        }
                        ForEach(Array(wallets.enumerated()), id: \.element.id) { index, wallet in
                            walletRow(wallet, index: index, count: wallets.count)
                        }
                        allWalletsRow(wallets).zIndex(500)
                    }
                    // A altura da lista: no juntar, encolhe na mesma mola das linhas (a rolagem desce junto, sem pulo); no abrir,
                    // cresce na hora, por baixo das linhas que descem, e a nota embaixo ja nasce no lugar dela, sem passar por cima
                    // das linhas.
                    .animation(collapsed && !reduceMotion ? Self.spring : nil) { content in
                        content.frame(height: listHeight(wallets.count), alignment: .top)
                    }
                    if wallets.count > 1 {
                        // Some na hora ao juntar (a lista encolhe por cima dela) e volta no fim do abrir.
                        Text("Segure uma carteira e arraste para mudar a ordem.").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                            .opacity(collapsed ? 0 : 1)
                            .animation(collapsed ? nil : (reduceMotion ? Motion.fade : Self.noteIn), value: layout)
                            .accessibilityHidden(collapsed)
                            .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.top, Space.md)
                .id(Self.top)
            }
            .scrollDisabled(reorder.dragging != nil)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
            PrimaryButton(title: String(localized: "Adicionar carteira"), action: onAdd)
                .padding(.horizontal, Space.gutter).padding(.bottom, Space.xs)
        }
        }
        .presentationDetents([.medium, .large])
        // Na metade da tela, a lista rola; a folha cresce pela alca ou pelo titulo (pedido do dono, 08/11/2026).
        .presentationContentInteraction(.scrolls)
        .fullScreenCover(item: $deleting) { wallet in
            RemoveWalletScreen(wallet: wallet) { confirmed in
                deleting = nil
                guard confirmed else { return }
                Task { _ = await WalletRemoval.remove(wallet, session: session, auth: auth, toasts: toasts) }
            }
        }
        // O fundo da folha de copiar endereco (pedido do dono, 24/10/2026).
        .presentationBackground(Palette.void)
        .presentationCornerRadius(Radius.sheet)
        .sensoryFeedback(.selection, trigger: session.selectedWallet?.id)
        .sheet(item: $copying) { wallet in CopyAddressSheet(wallet: wallet) }
        .whiteAlert("Nome da carteira", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Nome", text: $newName)
            Button("Cancelar", role: .cancel) { renaming = nil }
            Button("Salvar") { saveName() }
        } message: {
            Text("Só aparece neste iPhone.")
        }
    }

    #if DEBUG
    /// `-tela carteiras-agrupar`: o botao e a linha tocados sozinhos, para ver juntar, abrir no modo, juntar, sair, entrar, e o
    /// toque no meio do juntar voltando de onde esta. `-tela carteiras-sair`: no modo, abre a lista e escolhe a segunda carteira.
    private func demo(_ proxy: ScrollViewProxy) async {
        func wait(_ seconds: Double) async { try? await Task.sleep(for: .milliseconds(Int(seconds * 1_000))) }
        switch DebugDemo.screen {
        case "carteiras-agrupar":
            await wait(2); toggleAllWallets(proxy)
            await wait(1.5); toggleAllWallets(proxy)
            await wait(1.5); toggleAllWallets(proxy)
            await wait(1.5); rowTapped()
            await wait(1.5); rowTapped()
            await wait(1.5); toggleAllWallets(proxy)
            await wait(1.5); toggleAllWallets(proxy)
            await wait(0.15); toggleAllWallets(proxy)
            await wait(1.5); toggleAllWallets(proxy)
        case "carteiras-sair":
            await wait(2); rowTapped()
            await wait(1.5)
            if let wallet = session.metadata.wallets.dropFirst().first { choose(wallet) }
        default: break
        }
    }
    #endif

    // MARK: Linhas

    /// Uma carteira da lista. No juntar, a linha inteira sobe ate a de "Todas as carteiras", o icone vai para o lugar dele na
    /// pilha e o texto esmaece; abaixo da parte visivel, so esmaece. Com Reduzir movimento, nada se move: so o esmaecer.
    private func walletRow(_ wallet: WalletMeta, index: Int, count: Int) -> some View {
        let flies = moves(index)
        let text = reduceMotion ? Motion.fade : (collapsed ? Self.textOut : Self.textIn)
        return Button {
            guard !reorder.justDropped, !SwipeToDelete.recentlySwiped else { return }
            // Com uma linha aberta no apagar, tocar noutra so fecha, como no iOS.
            if swiped != nil {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { swiped = nil }
                return
            }
            choose(wallet)
        } label: {
            HStack(spacing: Space.sm) {
                WalletGlyph(id: wallet.id, size: 36, selected: isChosen(wallet) || collapsed, passphrase: wallet.hasPassphrase, cold: wallet.isCold)
                    // Na pilha, um aro da cor da folha separa um icone do outro.
                    .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.void, lineWidth: 2)
                        .opacity(collapsed ? 1 : 0))
                    .opacity(collapsed && (!flies || index >= Self.stacked) ? 0 : 1)
                    .animation(text, value: layout)
                    .offset(x: collapsed && flies ? CGFloat(min(index, Self.stacked - 1)) * Self.pileStep : 0)
                HStack(spacing: Space.sm) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: wallet.name).typeStyle(.row).foregroundStyle(Palette.ink)
                        Text(subtitle(wallet)).typeStyle(.note)
                            .foregroundStyle(!wallet.hasBackup && !wallet.isWatchOnly ? Palette.caution : Palette.inkSoft)
                    }
                    Spacer()
                    if isChosen(wallet) {
                        Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.ink)
                    }
                    // O lugar do copiar, que vai por cima da linha (abaixo).
                    if Self.canCopy(wallet) { Color.clear.frame(width: 36, height: 1) }
                    Button {
                        newName = wallet.name
                        renaming = wallet
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Palette.inkSoft)
                            .frame(width: Height.touch, height: Height.touch)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Editar o nome de \(wallet.name)")
                }
                .opacity(collapsed ? 0 : 1)
                .animation(text, value: layout)
            }
            .padding(.horizontal, Space.gutter)
            .frame(height: Height.row)
            // O fundo de cada linha fica na camada de baixo (`rowTile`); aqui, so o da linha arrastada, que sai do lugar.
            .background(reorder.dragging == wallet.id ? Palette.rail : Color.clear)
        }
        .buttonStyle(RowStyle(surface: .void))
        // Por cima da linha, e nao dentro dela: com o toque e o nome proprios, sem
        // escolher a carteira.
        .overlay(alignment: .trailing) {
            if Self.canCopy(wallet) {
                Button { copying = wallet } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Palette.inkSoft)
                        .frame(width: 36, height: Height.touch)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copiar endereço de \(wallet.name)")
                .accessibilityIdentifier(wallet.id == session.selectedWallet?.id ? "copiar-endereco-carteira" : "copiar-endereco-\(index)")
                .padding(.trailing, Space.gutter + Height.touch)
                .opacity(collapsed ? 0 : 1)
                .animation(text, value: layout)
            }
        }
        .swipeToDelete(id: wallet.id, open: $swiped, surface: .clear) { deleting = wallet }
        .walletReorder(reorder, id: wallet.id, index: index, count: count, rowHeight: Height.row, session: session)
        .allowsHitTesting(!collapsed)
        .accessibilityHidden(collapsed)
        // A linha anda inteira, como uma peca so (os filhos nao animam cada um por si).
        .geometryGroup()
        .offset(y: rowY(index))
        .zIndex(reorder.dragging == wallet.id ? 1_000 : Double(count - index))
        .animation(rowAnimation(index), value: layout)
        .transition(.identity)
    }

    /// O fundo de uma linha, na camada de baixo: no juntar, sobe com a linha e vira o fundo da linha de cima.
    private func rowTile(_ wallet: WalletMeta, index: Int, count: Int) -> some View {
        let shift = reorder.shift(index: index, count: count, rowHeight: Height.row)
        return Rectangle()
            .fill(collapsed || isChosen(wallet) ? Palette.rail : Palette.body)
            .frame(height: Height.row)
            .opacity(reorder.dragging == wallet.id || collapsed && !moves(index) ? 0 : 1)
            // O mesmo abrir espaco das linhas no arrastar (`walletReorder`).
            .offset(y: shift)
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: shift)
            .offset(y: rowY(index))
            .animation(rowAnimation(index), value: layout)
            .transition(.identity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    // MARK: Todas as carteiras

    /// Os icones voam no juntar so nas linhas que se veem; as de baixo so esmaecem. Com Reduzir movimento, nenhuma voa.
    private func moves(_ index: Int) -> Bool {
        !reduceMotion && (viewport <= 0 || CGFloat(index + 1) * Height.row < viewport)
    }

    /// O lugar de cada linha: juntas, todas no lugar da linha de cima; abertas, uma embaixo da outra.
    private func rowY(_ index: Int) -> CGFloat {
        if collapsed && moves(index) { return 0 }
        return CGFloat(index + (pinned ? 1 : 0)) * Height.row
    }

    private func listHeight(_ count: Int) -> CGFloat {
        collapsed ? Height.row : CGFloat(count + (pinned ? 1 : 0)) * Height.row
    }

    /// De cima para baixo, cada linha um pouco depois da de cima, com teto: a ultima nunca fica para tras. Com Reduzir
    /// movimento, o esmaecer.
    private func rowAnimation(_ index: Int) -> Animation {
        reduceMotion ? Motion.fade : Self.spring.delay(min(Double(index) * Self.stagger, Self.staggerCap))
    }

    /// O botao redondo ao lado do titulo, so com duas carteiras ou mais. Liga o modo e junta as carteiras numa linha so; ligado,
    /// sai do modo e as abre de novo. A folha fica aberta: quem fecha e o dono (pedido do dono, 17/12/2026).
    private func allWalletsToggle(_ proxy: ScrollViewProxy) -> SheetHeader.RoundToggle? {
        guard session.metadata.wallets.count >= 2 else { return nil }
        return SheetHeader.RoundToggle(icon: MainTabs.walletSymbol, label: String(localized: "Todas as carteiras"),
                                       identifier: "carteiras-todas", on: pinned) {
            toggleAllWallets(proxy)
        }
    }

    /// O modo muda na hora, por baixo da folha; as linhas se juntam (ou se abrem) por cima. Tocar de novo no meio volta de
    /// onde as linhas estao: as molas seguem do ponto em que estao.
    private func toggleAllWallets(_ proxy: ScrollViewProxy) {
        guard frozen == nil, reorder.dragging == nil else { return }
        if swiped != nil { swiped = nil }
        collapsedChoice = nil
        let on = !pinned
        if on { withAnimation(reduceMotion ? Motion.fade : Self.spring) { proxy.scrollTo(Self.top, anchor: .top) } }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        // A lista, pelas molas dela, agora; a Carteira por baixo, num esmaecer (`WalletHomeView`), depois de a mola assentar.
        requested = on
        commits += 1
        let ticket = commits
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int((reduceMotion ? 0.15 : Self.settle) * 1_000)))
            guard ticket == commits else { return }
            withAnimation(Motion.crossfade) {
                session.setAllWallets(on)
                requested = nil
            }
        }
    }

    /// A linha "Todas as carteiras": abre a lista embaixo dela sem sair do modo, ou junta de novo.
    private func rowTapped() {
        guard frozen == nil, pinned else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        collapsedChoice = !collapsed
    }

    /// Escolher uma carteira e "esta carteira": sai de "Todas as carteiras" (`AppSession.select`) e fecha. A lista fica parada
    /// como estava enquanto a folha desce.
    private func choose(_ wallet: WalletMeta) {
        frozen = layout
        commits += 1
        requested = nil
        session.select(wallet)
        dismiss()
    }

    /// A linha "Todas as carteiras": a pilha das primeiras carteiras, o nome e quantas sao, e o "escolhida". Juntas, os icones
    /// das linhas chegam por baixo da pilha dela. O texto so esmaece: entra no ultimo terco do juntar, sai no primeiro.
    private func allWalletsRow(_ wallets: [WalletMeta]) -> some View {
        let stack = Array(wallets.prefix(Self.stacked))
        return Button { rowTapped() } label: {
            HStack(spacing: Space.sm) {
                ZStack(alignment: .leading) {
                    ForEach(Array(stack.enumerated().reversed()), id: \.element.id) { index, wallet in
                        WalletGlyph(id: wallet.id, size: 36, selected: true, passphrase: wallet.hasPassphrase, cold: wallet.isCold)
                            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.void, lineWidth: 2))
                            .offset(x: CGFloat(index) * Self.pileStep)
                    }
                }
                .frame(width: 36 + CGFloat(Self.stacked - 1) * Self.pileStep, height: 36, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Todas as carteiras").typeStyle(.row).foregroundStyle(Palette.ink)
                    Text(wallets.count == 1 ? String(localized: "1 carteira") : String(localized: "\(wallets.count) carteiras"))
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                }
                Spacer()
                Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.ink)
            }
            .padding(.horizontal, Space.gutter)
            .frame(height: Height.row)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(pinned ? 1 : 0)
        .animation(reduceMotion ? Motion.fade : (pinned ? Self.textIn : Self.textOut), value: layout)
        .allowsHitTesting(pinned)
        .transition(.identity)
        .accessibilityHidden(!pinned)
        .accessibilityElement(children: .combine)
        .accessibilityHint(collapsed ? String(localized: "Toque de novo para ver as carteiras") : "")
        .accessibilityIdentifier("linha-todas-as-carteiras")
        .accessibilityAddTraits(.isSelected)
    }

    /// O nome passa pelo mesmo saneamento dos nomes vindos de envelope: sem controle,
    /// sem caractere invisivel, ate 40 caracteres.
    private func saveName() {
        guard let wallet = renaming else { return }
        let clean = Envelope.sanitize(newName, limit: 40)
        renaming = nil
        guard !clean.isEmpty else { return }
        session.rename(wallet.id, to: clean)
    }

    private func subtitle(_ wallet: WalletMeta) -> String { wallet.summaryLine }

    /// Copiar o endereco so depois da copia conferida, como o Receber (revisao de seguranca de
    /// 24/10/2026): com a passphrase ou as palavras ainda sem conferir, receber num endereco
    /// que talvez nao se reabra perde o saldo. A de so observar copia sempre, com o aviso de golpe na folha e pela copia comum
    /// (revisao de 02/12/2026).
    static func canCopy(_ wallet: WalletMeta) -> Bool {
        !wallet.accounts.isEmpty && (wallet.hasBackup || wallet.isWatchOnly)
    }
}

extension WalletMeta {
    /// A linha de baixo de uma carteira nas listas: o que ela e, ou o que falta conferir.
    var summaryLine: String {
        switch kind {
        case .watch(let chainID): return String(localized: "Só observar · \(Chain.find(chainID)?.name ?? chainID)")
        case .cold: return accounts.count == 1 ? String(localized: "Carteira fria · 1 rede") : String(localized: "Carteira fria · \(accounts.count) redes")
        case .phrase(let count):
            if !wordsConfirmed { return String(localized: "Palavras não confirmadas") }
            if !passphraseConfirmed { return String(localized: "Passphrase não conferida") }
            return accounts.count == 1 ? String(localized: "\(count) palavras · 1 rede")
                : String(localized: "\(count) palavras · \(accounts.count) redes")
        }
    }
}

/// O caminho de "Gerenciar ativos" na pilha da Carteira.
struct ManageAssetsRoute: Hashable {}

/// Reordenar as carteiras: segurar uma linha e arrastar. As outras abrem espaco enquanto
/// ela anda, e soltar grava a ordem nova nos metadados cifrados.
@MainActor
@Observable
final class WalletReorder {
    var dragging: UUID?
    var offset: CGFloat = 0
    var from = 0
    /// Logo depois de arrastar, o toque que solta nao seleciona a carteira.
    var justDropped = false

    func target(count: Int, rowHeight: CGFloat) -> Int {
        max(0, min(count - 1, from + Int((offset / rowHeight).rounded())))
    }

    /// Quanto uma linha que nao esta sendo arrastada desce ou sobe para abrir espaco.
    func shift(index: Int, count: Int, rowHeight: CGFloat) -> CGFloat {
        guard dragging != nil else { return 0 }
        let to = target(count: count, rowHeight: rowHeight)
        if from < to, index > from, index <= to { return -rowHeight }
        if from > to, index >= to, index < from { return rowHeight }
        return 0
    }

    func gesture(id: UUID, index: Int, count: Int, rowHeight: CGFloat, session: AppSession) -> some Gesture {
        LongPressGesture(minimumDuration: 0.35)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onChanged { value in
                guard case .second(true, let drag) = value else { return }
                if self.dragging == nil {
                    self.dragging = id
                    self.from = index
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
                let before = self.target(count: count, rowHeight: rowHeight)
                self.offset = drag?.translation.height ?? 0
                if self.target(count: count, rowHeight: rowHeight) != before { UISelectionFeedbackGenerator().selectionChanged() }
            }
            .onEnded { _ in
                guard self.dragging != nil else { return }
                let to = self.target(count: count, rowHeight: rowHeight)
                if to != self.from {
                    var wallets = session.metadata.wallets
                    let moved = wallets.remove(at: self.from)
                    wallets.insert(moved, at: to)
                    session.metadata.wallets = wallets
                    try? session.persist()
                }
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    self.dragging = nil
                    self.offset = 0
                }
                self.justDropped = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    self.justDropped = false
                }
            }
    }
}

extension View {
    /// Uma linha da lista de carteiras que da para arrastar.
    func walletReorder(_ reorder: WalletReorder, id: UUID, index: Int, count: Int, rowHeight: CGFloat, session: AppSession) -> some View {
        let dragging = reorder.dragging == id
        return self
            .offset(y: dragging ? reorder.offset : reorder.shift(index: index, count: count, rowHeight: rowHeight))
            .scaleEffect(dragging ? 1.03 : 1)
            .shadow(color: .black.opacity(dragging ? 0.35 : 0), radius: 16, y: 6)
            .zIndex(dragging ? 1 : 0)
            .animation(dragging ? nil : .spring(response: 0.3, dampingFraction: 0.85), value: reorder.shift(index: index, count: count, rowHeight: rowHeight))
            .simultaneousGesture(reorder.gesture(id: id, index: index, count: count, rowHeight: rowHeight, session: session))
            .accessibilityHint("Segure e arraste para mudar a ordem")
    }
}

/// Copiar o endereco da carteira: as redes EVM numa linha so (o mesmo endereco), e cada
/// rede com endereco proprio, com o icone, o nome e o comeco e o fim do endereco. Copia
/// pela area de transferencia do Receber (local, 2 minutos) e fecha com o aviso.
struct CopyAddressSheet: View {
    @Environment(AppSession.self) private var session
    @Environment(ToastCenter.self) private var toasts
    @Environment(\.dismiss) private var dismiss
    let wallet: WalletMeta
    @State private var copied: String?
    /// A lista das redes EVM aberta.
    @State private var expanded = false
    /// Passou a espera da conferencia ao abrir (ate 3 s): a quente mostra tambem a rede ainda nao lida, com o aviso, e a fria
    /// so a lida (decisao do dono, 29/11/2026).
    @State private var waited = false

    /// A carteira gravada agora, e nao a de quando a folha abriu: a marca que chega com ela aberta tira o endereco na hora
    /// (rodada 7 da auditoria 8).
    private var current: WalletMeta { session.metadata.wallets.first { $0.id == wallet.id } ?? wallet }

    struct Target: Identifiable {
        let title: String
        let address: String
        let chains: [Chain]
        var id: String { address }
    }

    /// So o que copia agora: a rede que o Receber mostraria (`showsReceiveAddress`, decisao do dono, 29/11/2026), e nenhum
    /// endereco que outra carteira deste aparelho tem marcado (15/11/2026). O toque confere de novo (`copyableAddress`).
    private var targets: [Target] { candidates.filter { ready($0) && clear($0) } }

    /// Falta ler a rede de algum endereco: ele aparece aqui depois da conferencia.
    private var pending: Bool { candidates.contains { clear($0) && !ready($0) } }

    private func ready(_ target: Target) -> Bool {
        let off = session.metadata.settings.disabledChainIDs
        return target.chains.allSatisfy { current.showsReceiveAddress(on: $0, waited: waited, chainOff: off.contains($0.id)) }
    }

    /// Mostrado sem a resposta da rede (a quente sem internet): o aviso fica embaixo da linha.
    private func unchecked(_ target: Target) -> Bool { current.signs && target.chains.contains { !current.controlChecked(on: $0) } }

    private func clear(_ target: Target) -> Bool { target.chains.allSatisfy { session.markedElsewhere(current, on: $0) == nil } }

    private var candidates: [Target] {
        let wallet = current
        var out = [Target]()
        var seen = Set<String>()
        // So as redes ligadas: a desligada nao e conferida, e seguraria para sempre a linha das EVM (revisao de seguranca de
        // 15/11/2026).
        let off = session.metadata.settings.disabledChainIDs
        let evm = Chain.all.filter { $0.family == .evm && wallet.account($0) != nil && !off.contains($0.id) }
        // O endereco EVM e o mesmo em todas as redes EVM: com outra chave ou contrato no controle em qualquer uma, o atalho de
        // "todas as redes EVM" sai, e o Receber de cada rede diz qual recebe (auditoria 8, 14/11/2026).
        if let first = evm.first, let account = wallet.account(first), evm.allSatisfy({ wallet.receives(on: $0) }) {
            out.append(Target(title: String(localized: "Ethereum e redes EVM"), address: account.address, chains: evm))
            evm.compactMap { wallet.account($0)?.address }.forEach { seen.insert($0) }
        }
        // A conta da Tron com outra chave no controle fica de fora (auditoria de 31/10/2026).
        for chain in Chain.all where chain.family != .evm && wallet.receives(on: chain) && !off.contains(chain.id) {
            guard let account = wallet.account(chain), seen.insert(account.address).inserted else { continue }
            out.append(Target(title: chain.name, address: account.address, chains: [chain]))
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: String(localized: "Copiar endereço")) { dismiss() }
            Text("Escolha a rede. Depois de colar, confira o endereço inteiro, inclusive o meio.")
                .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Space.gutter).padding(.top, Space.xs)
            if current.isObserveOnly {
                // O endereco observado nao e do dono: o aviso da recusa do Receber antes de qualquer copia (revisao de 02/12/2026).
                Banner(kind: .caution, title: ObserveOnlyText.title, message: ObserveOnlyText.scam)
                    .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                    .accessibilityIdentifier("copiar-so-observar")
            }
            ScrollView {
                VStack(spacing: Space.xs) {
                    ForEach(targets) { target in
                        row(target)
                        if unchecked(target) {
                            Text(ReceiveText.unchecked)
                                .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if pending {
                        Text("As redes que o app ainda não conferiu aparecem aqui depois da conferência.")
                            .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, Space.xs)
                    }
                }
                .padding(.horizontal, Space.gutter).padding(.vertical, Space.md)
            }
        }
        .background(Palette.void.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationBackground(Palette.void)
        .presentationCornerRadius(Radius.sheet)
        // As redes ainda nao lidas, conferidas ao abrir; a quente mostra o endereco depois de ate 3 s mesmo sem resposta, e a
        // conferencia repete enquanto a folha estiver aberta: a marca que chegar tira a linha (decisao do dono, 29/11/2026). So a
        // carteira em uso e consultada (docs/seguranca.md): a de outra linha mostra so as redes ja lidas, como antes.
        .task {
            guard current.signs, session.metadata.selectedWalletID == wallet.id else { return }
            let release = Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                waited = true
            }
            let finished = await withTaskCancellationHandler {
                await session.checkUnread(wallet.id, chains: candidates.flatMap(\.chains))
            } onCancel: { release.cancel() }
            guard !Task.isCancelled else {
                release.cancel()
                return
            }
            if finished {
                release.cancel()
                waited = true
            } else {
                await withTaskCancellationHandler { await release.value } onCancel: { release.cancel() }
            }
            // So o que ainda pode ser lido, como os Enderecos dos Ajustes: a rede desligada ou marcada nao e consultada, e
            // seguraria o laco aberto sem pedido nenhum (reataque de 29/11/2026, R1).
            while !Task.isCancelled, candidates.flatMap(\.chains).contains(where: { chain in
                !current.controlChecked(on: chain) && !session.metadata.settings.disabledChainIDs.contains(chain.id) && current.receives(on: chain)
            }) {
                try? await Task.sleep(for: AppSession.unreadRetry)
                guard !Task.isCancelled else { return }
                _ = await session.checkUnread(wallet.id, chains: candidates.flatMap(\.chains))
            }
        }
    }

    private func copy(_ target: Target) {
        // Conferido na carteira gravada, na hora do toque (rodada 9 da auditoria 8).
        guard session.copyableAddress(wallet.id, chains: target.chains, waited: waited) == target.address else { return }
        // A so de observar: a copia comum (so no iPhone, 2 minutos) e o toast comum, nunca os do Receber, que tratam o endereco
        // como do dono (revisao de 02/12/2026).
        let observed = current.isObserveOnly
        if observed {
            Pasteboard.copyAddress(target.address)
        } else {
            Pasteboard.copyReceiveAddress(target.address, hasPassphrase: wallet.silentWallet, session: session)
        }
        withAnimation(Motion.fade) { copied = target.id }
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            dismiss()
            try? await Task.sleep(for: .milliseconds(250))
            toasts.show(observed ? String(localized: "Endereço copiado")
                        : String(localized: "Endereço \(target.title) copiado. Depois de colar, confira o endereço inteiro, inclusive o meio."))
        }
    }

    private func copyMark(_ target: Target) -> some View {
        Image(systemName: copied == target.id ? "checkmark" : "doc.on.doc")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(copied == target.id ? Palette.up : Palette.inkSoft)
            .contentTransition(.symbolEffect(.replace))
    }

    /// Uma rede so: a linha inteira copia. As EVM (pedido do dono, 17/10/2026): tocar na
    /// linha abre as redes que usam este endereco; copiar fica no botao da direita.
    @ViewBuilder
    private func row(_ target: Target) -> some View {
        if target.chains.count > 1 {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.xs) {
                    Button { withAnimation(Motion.fade) { expanded.toggle() } } label: {
                        HStack(spacing: Space.sm) {
                            icon(target)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(target.title).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                                HStack(spacing: 4) {
                                    Text(Self.names(target.chains)).typeStyle(.note).foregroundStyle(Palette.inkMuted).lineLimit(1)
                                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).foregroundStyle(Palette.inkMuted)
                                        .rotationEffect(.degrees(expanded ? 180 : 0))
                                }
                                Text(verbatim: Fmt.address(target.address, chain: target.chains.first)).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 64)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(target.title), \(Fmt.address(target.address, chain: target.chains.first))")
                    .accessibilityHint(expanded ? String(localized: "Esconde as redes") : String(localized: "Mostra as redes"))
                    .accessibilityIdentifier("redes-evm")
                    Button { copy(target) } label: {
                        copyMark(target).frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Copiar endereço \(target.title)"))
                    .accessibilityIdentifier("copiar-\(target.chains.first?.id ?? "")")
                }
                if expanded {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: Space.xs), GridItem(.flexible(), spacing: Space.xs)],
                              alignment: .leading, spacing: Space.xs) {
                        ForEach(Self.featured(target.chains), id: \.id) { chain in
                            HStack(spacing: 6) {
                                NetworkBadge(chain: chain, size: 18, ring: Palette.body)
                                Text(chain.name).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("rede-evm-\(chain.id)")
                        }
                    }
                    .padding(.top, Space.xs).padding(.bottom, Space.md)
                    .transition(.opacity)
                }
            }
            .padding(.leading, Space.md).padding(.trailing, Space.xs)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
            .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        } else {
            Button { copy(target) } label: {
                HStack(spacing: Space.sm) {
                    icon(target)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(target.title).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                        Text(verbatim: Fmt.address(target.address, chain: target.chains.first)).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                            .lineLimit(1)
                    }
                    Spacer(minLength: Space.xs)
                    copyMark(target)
                }
                .padding(.horizontal, Space.md).frame(minHeight: 64)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(target.title), \(Fmt.address(target.address, chain: target.chains.first))")
            .accessibilityIdentifier("copiar-\(target.chains.first?.id ?? "")")
        }
    }

    /// O icone da rede; nas EVM, tres redes sobrepostas.
    @ViewBuilder
    private func icon(_ target: Target) -> some View {
        if target.chains.count > 1 {
            ZStack(alignment: .leading) {
                // Lidas da direita para a esquerda: a BNB Chain na ponta, por cima, depois
                // Ethereum e Base.
                ForEach(Array(Self.featured(target.chains).prefix(3).reversed().enumerated()), id: \.offset) { index, chain in
                    NetworkBadge(chain: chain, size: 24, ring: Palette.body).offset(x: CGFloat(index) * 12)
                }
            }
            .frame(width: 48, height: 36, alignment: .leading)
        } else if let chain = target.chains.first {
            NetworkBadge(chain: chain, size: 36, ring: Palette.body).frame(width: 48, height: 36, alignment: .leading)
        }
    }

    /// As redes EVM em destaque na linha das EVM, nesta ordem: BNB Chain, Ethereum e Base
    /// (pedido do dono, 17/10/2026). As outras seguem na ordem de sempre.
    static let featuredEVM = ["bnb", "ethereum", "base"]

    static func featured(_ chains: [Chain]) -> [Chain] {
        let first = featuredEVM.compactMap { id in chains.first { $0.id == id } }
        return first + chains.filter { !featuredEVM.contains($0.id) }
    }

    static func names(_ chains: [Chain]) -> String {
        // Duas no texto (pedido do dono, 17/10/2026): com a terceira, a linha quebrava.
        let shown = featured(chains).prefix(2).map(\.name)
        let rest = chains.count - shown.count
        return rest > 0 ? String(localized: "\(shown.joined(separator: ", ")) e mais \(rest)") : shown.joined(separator: ", ")
    }
}

