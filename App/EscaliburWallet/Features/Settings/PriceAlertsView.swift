import EscaliburNetwork
import SwiftUI

/// Ajustes, Alertas de preco: liga, escolhe quando avisar, o que aparece na tela
/// bloqueada e quais moedas. A lista comeca com BTC, ETH e XRP (ligados de fabrica); as moedas da carteira e as
/// favoritas aparecem como sugestao, e o dono marca uma a uma.
struct PriceAlertsView: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    @State private var file = PriceAlertFile()
    @State private var denied = false
    @State private var adding = false
    @State private var market: [MarketCoin] = []

    private var coinCount: String { file.coins.count == 1 ? String(localized: "1 moeda") : String(localized: "\(file.coins.count) moedas") }
    /// Modo calculadora (pedido do dono, 17/12/2026): tudo desligado e travado na tela, com uma nota. O arquivo gravado nao
    /// muda: as escolhas voltam quando o modo sai. O aviso em si ja nao sai (`CalculatorMode.notificationsAllowed`).
    private var silenced: Bool { session.calculatorMode }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header

                SettingsGroup {
                    Toggle(isOn: Binding(get: { file.enabled && !silenced }, set: { if !silenced { setEnabled($0) } })) {
                        rowLabel("bell", String(localized: "Avisar sobre preços"))
                    }
                    .tint(Palette.success)
                    .disabled(silenced)
                    .padding(.horizontal, Space.md).frame(minHeight: Height.rowCompact)
                    .accessibilityIdentifier("alertas-ligar")
                }
                .padding(.top, Space.lg)

                if silenced { CalculatorSilencedNote().padding(.horizontal, Space.gutter).padding(.top, Space.sm) }

                if denied, !silenced {
                    Banner(kind: .caution, title: String(localized: "As notificações da Escalibur estão desligadas no iPhone."),
                           message: String(localized: "Ligue em Ajustes do iPhone, Notificações, Escalibur."),
                           actionTitle: String(localized: "Abrir Ajustes do iPhone")) {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                }

                if file.enabled, !silenced {
                    rules
                    lockScreen
                    coins
                }

                VStack(alignment: .leading, spacing: Space.sm) {
                    note(String(localized: "Sem servidor, quem decide a hora de conferir é o iOS: algumas vezes por hora com o iPhone em uso, menos quando ele está parado ou com pouca bateria. O aviso pode chegar alguns minutos depois do preço passar."))
                    note(String(localized: "Um alerta só sai quando o CoinGecko e o CoinPaprika concordam no preço."))
                    note(String(localized: "A lista de moedas fica neste iPhone fora do cofre, para o alerta funcionar com a tela bloqueada. Nela não entra saldo nem endereço."))
                }
                .padding(.horizontal, Space.gutter).padding(.top, Space.lg)
            }
            .padding(.bottom, Space.xl)
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        // As sugestoes vem do saldo: quem chega direto em Ajustes ainda nao leu a carteira.
        .task(id: session.selectedWallet?.id) { await portfolio.ensureLoaded(session.selectedWallet, session: session) }
        .task {
            file = await PriceAlertCenter.shared.file()
            denied = file.enabled ? await PriceAlertCenter.permissionDenied() : false
            #if DEBUG
            // `-rede-gravada`: a lista das respostas gravadas dos testes de interface, como no Mercado (`DebugDemo.recordedMarket`).
            let service = DebugDemo.recordedMarket ?? MarketService.shared
            #else
            let service = MarketService.shared
            #endif
            if let snapshot = try? await service.marketSnapshot(currency: session.metadata.settings.alertCurrency) {
                market = snapshot.coins
            }
        }
        .sheet(isPresented: $adding) {
            AddAlertCoinSheet(market: market, watched: Set(file.coins.map(\.id)), full: file.coins.count >= PriceAlertFile.maxCoins) { coin in
                toggle(coin)
            }
        }
        .onChange(of: silenced) { if silenced { adding = false } }
    }

    private var header: some View {
        VStack(spacing: Space.xs) {
            Image(systemName: "bell.badge")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(Palette.ink)
                .frame(width: 64, height: 64)
                .background(Circle().fill(Palette.control))
            Text("Alertas de preço").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.xs)
            Text("O próprio iPhone confere os preços e avisa quando uma moeda passa de um número redondo ou se mexe forte em 24 h. Sem servidor da Escalibur no caminho.")
                .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Space.gutter)
        .padding(.top, Space.md)
    }

    private var rules: some View {
        SettingsSection(title: String(localized: "Quando avisar")) {
            Toggle(isOn: Binding(get: { file.roundNumbers }, set: { on in apply { $0.roundNumbers = on } })) {
                rowLabel("bitcoinsign", String(localized: "Números redondos"), String(localized: "Ex.: Bitcoin passou de \(exampleLevel)"))
            }
            .tint(Palette.success)
            .padding(.horizontal, Space.md).frame(minHeight: Height.row)
            Toggle(isOn: Binding(get: { file.moveThreshold != nil }, set: { on in apply { $0.moveThreshold = on ? 10 : nil } })) {
                rowLabel("arrow.up.arrow.down", String(localized: "Alta ou queda forte"), String(localized: "Variação em 24 h acima do limite"))
            }
            .tint(Palette.success)
            .padding(.horizontal, Space.md).frame(minHeight: Height.row)
            if let threshold = file.moveThreshold {
                Segmented(
                    options: PriceAlertFile.thresholds.map { ($0, "\(Int($0))%") },
                    selection: Binding(get: { threshold }, set: { value in apply { $0.moveThreshold = value } })
                )
                .padding(.horizontal, Space.md).padding(.bottom, Space.md)
            }
        }
    }

    private var lockScreen: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Na tela bloqueada").typeStyle(.note).foregroundStyle(Palette.inkSoft)
            Segmented(
                options: [(true, String(localized: "Moeda e preço")), (false, String(localized: "Só o aviso"))],
                selection: Binding(get: { file.showDetails }, set: { value in apply { $0.showDetails = value } })
            )
            Text(file.showDetails
                 ? "Quem pegar o iPhone bloqueado vê a moeda e o preço. Nunca o seu saldo."
                 : "A tela bloqueada mostra só \"Alerta de preço\". Moeda e preço aparecem no app, depois do PIN.")
                .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, Space.gutter)
        .padding(.top, Space.lg)
    }

    private var coins: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(title: file.coins.isEmpty ? String(localized: "Moedas") : String(localized: "Moedas, \(coinCount)")) {
                ForEach(file.coins) { coin in
                    HStack(spacing: Space.sm) {
                        CoinLogo(coingeckoID: coin.id, symbol: coin.symbol, size: 32, remoteURL: image(coin), ringColor: Palette.body)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: coin.name).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                            Text(verbatim: coin.symbol.uppercased()).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        }
                        Spacer()
                        Button { toggle(coin) } label: {
                            Image(systemName: "minus.circle.fill")
                                .font(.system(size: 20, weight: .regular))
                                .foregroundStyle(Palette.inkMuted)
                                .frame(width: Height.touch, height: Height.touch)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Tirar \(coin.name) dos alertas")
                    }
                    .padding(.leading, Space.md).padding(.trailing, Space.xs)
                    .frame(minHeight: Height.row)
                }
                Button { adding = true } label: {
                    SettingsRow(icon: "plus", title: String(localized: "Adicionar moeda"),
                                value: String(localized: "\(file.coins.count) de \(PriceAlertFile.maxCoins)"))
                }
                .disabled(file.coins.count >= PriceAlertFile.maxCoins)
                .accessibilityIdentifier("alertas-adicionar")
            }

            // Com a lista cheia, sem sugestao: nenhuma delas entraria.
            if !suggestions.isEmpty, file.coins.count < PriceAlertFile.maxCoins {
                Text("Da sua carteira e das favoritas").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .padding(.horizontal, Space.gutter).padding(.top, Space.lg)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Space.xs) {
                        ForEach(suggestions) { coin in
                            Button { toggle(coin) } label: {
                                HStack(spacing: 6) {
                                    CoinLogo(coingeckoID: coin.id, symbol: coin.symbol, size: 20, remoteURL: image(coin), ringColor: Palette.body)
                                    Text(verbatim: coin.symbol.uppercased()).typeStyle(.label).foregroundStyle(Palette.ink)
                                    Image(systemName: "plus").font(.system(size: 11, weight: .bold)).foregroundStyle(Palette.inkSoft)
                                }
                                .padding(.leading, 6).padding(.trailing, Space.sm)
                                .frame(height: Height.chip)
                                .background(Capsule(style: .continuous).fill(Palette.body))
                                .overlay(Capsule(style: .continuous).stroke(Palette.edge, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Adicionar \(coin.name) aos alertas")
                        }
                    }
                    .padding(.horizontal, Space.gutter)
                }
                .padding(.top, Space.xs)
            }
        }
    }

    /// As moedas da carteira e as favoritas que ainda nao estao na lista. Montadas na
    /// tela, destravada; nunca gravadas sozinhas.
    private var suggestions: [WatchedCoin] {
        var out: [WatchedCoin] = []
        let watched = Set(file.coins.map(\.id))
        for row in portfolio.rows {
            guard let id = row.coingeckoID, !watched.contains(id), !out.contains(where: { $0.id == id }) else { continue }
            out.append(WatchedCoin(id: id, symbol: row.symbol, name: row.name))
        }
        for id in session.metadata.settings.favoriteCoins ?? [] where !watched.contains(id) && !out.contains(where: { $0.id == id }) {
            if let coin = market.first(where: { $0.id == id }) { out.append(WatchedCoin(id: coin.id, symbol: coin.symbol, name: coin.name, image: coin.imageURL)) }
        }
        return Array(out.prefix(10))
    }

    /// A logo de uma moeda da lista: a gravada com ela ou, nas antigas, a da lista do
    /// Mercado.
    private func image(_ coin: WatchedCoin) -> URL? {
        coin.image ?? market.first { $0.id == coin.id }?.imageURL
    }

    private var exampleLevel: String {
        let currency = Fmt.DisplayUnit(rawValue: session.metadata.settings.alertCurrency) ?? .usd
        let price = market.first { $0.id == "bitcoin" }?.price ?? (currency == .brl ? 600_000 : 110_000)
        return PriceAlertText.level(PriceAlertRules.level(atOrBelow: price), currency)
    }

    private func rowLabel(_ icon: String, _ title: String, _ subtitle: String? = nil) -> some View {
        HStack(spacing: Space.sm) {
            Image(systemName: icon).font(.system(size: 16, weight: .medium)).foregroundStyle(Palette.inkSoft).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).typeStyle(.body).foregroundStyle(Palette.ink)
                if let subtitle { Text(subtitle).typeStyle(.note).foregroundStyle(Palette.inkSoft) }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Mudancas

    /// Muda na tela na hora e grava pelo centro dos alertas, que e quem guarda o arquivo.
    private func apply(_ change: @escaping @Sendable (inout PriceAlertFile) -> Void) {
        change(&file)
        Task { file = await PriceAlertCenter.shared.update(change) }
    }

    private func setEnabled(_ on: Bool) {
        guard on else {
            apply { $0.enabled = false }
            return
        }
        let currency = session.metadata.settings.alertCurrency
        Task {
            guard await PriceAlertCenter.requestPermission() else {
                denied = true
                return
            }
            denied = false
            apply { file in
                file.enabled = true
                // Ligar sem moeda nenhuma ja vem com Bitcoin, Ethereum, XRP e Solana (pedido do
                // dono, 16/10/2026).
                if file.coins.isEmpty { file.coins = PriceAlertCenter.defaultCoins }
                if file.currency != currency {
                    file.currency = currency
                    file.memory = [:]
                }
            }
        }
    }

    private func toggle(_ coin: WatchedCoin) {
        apply { file in
            if let index = file.coins.firstIndex(where: { $0.id == coin.id }) {
                file.coins.remove(at: index)
            } else if file.coins.count < PriceAlertFile.maxCoins {
                file.coins.append(coin)
            }
        }
        // A moeda nova ganha a base de preco agora: o primeiro aviso dela ja compara.
        Task { await PriceAlertCenter.shared.check(force: true) }
    }
}

/// Escolher moedas para os alertas, na lista do Mercado.
private struct AddAlertCoinSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    let market: [MarketCoin]
    @State var watched: Set<String>
    let full: Bool
    let onToggle: (WatchedCoin) -> Void
    @State private var query = ""
    @State private var catalog: CoinList? = EmbeddedCatalog.loaded

    init(market: [MarketCoin], watched: Set<String>, full: Bool, onToggle: @escaping (WatchedCoin) -> Void) {
        self.market = market
        _watched = State(initialValue: watched)
        self.full = full
        self.onToggle = onToggle
    }

    private var filtered: [MarketCoin] {
        guard !query.isEmpty else { return market }
        // O contrato colado (pedido do dono, 14/12/2026): a moeda do Mercado cujo id o aparelho liga a esse contrato, sem rede (a
        // lista verificada, as custom e a lista de dentro do app; nunca a que imita uma protegida). O alerta e so de moeda do
        // Mercado: o contrato sem moeda dele nao abre o Adicionar moeda daqui.
        if ContractSearch.isContract(query) {
            let ids = Set(ContractSearch.matches(query, chains: ContractSearch.accountChains(session), session: session, portfolio: portfolio,
                                                 catalog: catalog).filter { !$0.imitates }.compactMap(\.coinID))
            return market.filter { ids.contains($0.id) }
        }
        return market.filter { $0.symbol.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    SearchField(prompt: String(localized: "Buscar moeda"), text: $query)
                        .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                    // No maximo 7 moedas (pedido do dono, 18/10/2026): quantas ja foram, e o que
                    // fazer quando enche.
                    Text(watched.count >= PriceAlertFile.maxCoins
                         ? String(localized: "Você escolheu \(PriceAlertFile.maxCoins) moedas, o máximo. Tire uma para escolher outra.")
                         : String(localized: "Escolha até \(PriceAlertFile.maxCoins) moedas: \(watched.count) de \(PriceAlertFile.maxCoins)."))
                        .typeStyle(.note).foregroundStyle(watched.count >= PriceAlertFile.maxCoins ? Palette.caution : Palette.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                        .accessibilityIdentifier("alertas-limite")
                    if market.isEmpty {
                        Banner(kind: .neutral, title: String(localized: "Não foi possível carregar a lista de moedas agora."))
                            .padding(.horizontal, Space.gutter).padding(.top, Space.md)
                    }
                    LazyVStack(spacing: 0) {
                        if !market.isEmpty, filtered.isEmpty, ContractSearch.isContract(query) {
                            Text("Nenhuma moeda do Mercado com este contrato.")
                                .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, Space.gutter).padding(.top, Space.md)
                                .accessibilityIdentifier("alertas-contrato-nada")
                        }
                        ForEach(filtered) { coin in
                            let on = watched.contains(coin.id)
                            Button {
                                guard on || watched.count < PriceAlertFile.maxCoins else { return }
                                if on { watched.remove(coin.id) } else { watched.insert(coin.id) }
                                onToggle(WatchedCoin(id: coin.id, symbol: coin.symbol, name: coin.name, image: coin.imageURL))
                            } label: {
                                HStack(spacing: Space.sm) {
                                    CoinLogo(coingeckoID: coin.id, symbol: coin.symbol, size: 36, remoteURL: coin.imageURL)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: coin.name).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                                        Text(verbatim: coin.symbol.uppercased()).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                                    }
                                    Spacer()
                                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 22, weight: .regular))
                                        .foregroundStyle(on ? Palette.success : Palette.edgeStrong)
                                        .contentTransition(.symbolEffect(.replace))
                                }
                                .padding(.horizontal, Space.gutter).frame(minHeight: Height.row)
                                .contentShape(Rectangle())
                                // Cheia, as que nao estao na lista ficam apagadas.
                                .opacity(!on && watched.count >= PriceAlertFile.maxCoins ? 0.4 : 1)
                            }
                            .buttonStyle(RowStyle())
                            .sensoryFeedback(.selection, trigger: on)
                        }
                    }
                    .padding(.top, Space.sm)
                }
                .padding(.bottom, Space.xl)
            }
            .scrollDismissesKeyboard(.interactively)
            .task { if catalog == nil { catalog = await EmbeddedCatalog.load() } }
            .background(Palette.void.ignoresSafeArea())
            .navigationTitle("Adicionar moeda")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("OK") { dismiss() }.fontWeight(.semibold).foregroundStyle(Palette.ink)
                }
            }
        }
        .presentationBackground(Palette.void)
    }
}

/// O sino no topo da pagina da moeda: liga ou desliga os alertas desta moeda.
struct PriceAlertBell: View {
    @Environment(AppSession.self) private var session
    @Environment(ToastCenter.self) private var toasts
    let coin: MarketCoin
    @State private var watching = false
    @State private var denied = false

    /// Modo calculadora (pedido do dono, 17/12/2026): o sino apagado e desligado; o toque so diz por que, e a lista gravada
    /// nao muda.
    private var silenced: Bool { session.calculatorMode }

    var body: some View {
        let on = watching && !silenced
        Button {
            guard !silenced else {
                toasts.show(String(localized: "Desligado enquanto o modo calculadora está ligado."), kind: .info)
                return
            }
            Task { await toggle() }
        } label: {
            Image(systemName: on ? "bell.fill" : "bell")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(on ? Palette.ink : Palette.inkSoft)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: Height.touch, height: Height.touch)
                .opacity(silenced ? 0.4 : 1)
        }
        .sensoryFeedback(.impact(weight: .light), trigger: watching)
        .accessibilityLabel(silenced ? String(localized: "Desligado enquanto o modo calculadora está ligado.")
                            : (watching ? String(localized: "Desligar alertas desta moeda") : String(localized: "Avisar sobre o preço desta moeda")))
        .task {
            let file = await PriceAlertCenter.shared.file()
            watching = file.enabled && file.watches(coin.id)
        }
        .whiteAlert("Notificações desligadas", isPresented: $denied) {
            Button("Abrir Ajustes do iPhone") {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("Agora não", role: .cancel) {}
        } message: {
            Text("Para receber alertas de preço, ligue as notificações da Escalibur nos Ajustes do iPhone.")
        }
    }

    private func toggle() async {
        let watched = WatchedCoin(id: coin.id, symbol: coin.symbol, name: coin.name, image: coin.imageURL)
        if watching {
            await PriceAlertCenter.shared.update { $0.coins.removeAll { $0.id == watched.id } }
            watching = false
            toasts.show(String(localized: "Alertas de \(coin.symbol.uppercased()) desligados"), kind: .info)
            return
        }
        guard await PriceAlertCenter.requestPermission() else {
            denied = true
            return
        }
        let currency = session.metadata.settings.alertCurrency
        let file = await PriceAlertCenter.shared.update { file in
            file.enabled = true
            if file.currency != currency {
                file.currency = currency
                file.memory = [:]
            }
            if !file.watches(watched.id), file.coins.count < PriceAlertFile.maxCoins { file.coins.append(watched) }
        }
        guard file.watches(watched.id) else {
            toasts.show(String(localized: "A lista de alertas já tem \(PriceAlertFile.maxCoins) moedas"), kind: .failure)
            return
        }
        watching = true
        toasts.show(String(localized: "Alertas de \(coin.symbol.uppercased()) ligados"))
        await PriceAlertCenter.shared.check(force: true)
    }
}

/// Ligado por padrao com BTC, ETH e XRP (pedido do dono, 15/10/2026), como o aviso de
/// recebimento: na primeira vez que a carteira abre sem o dono ter escolhido, pede a
/// permissao de notificacao (a mesma do aviso) e liga. As tres moedas sao fixas, nao saem
/// do saldo: o arquivo fora do cofre continua sem dizer o que a carteira tem. Desligar em
/// Ajustes vale para sempre; sem permissao, fica desligado.
enum PriceAlertDefaults {
    @MainActor
    static func enableByDefault(_ session: AppSession) async {
        guard !Preferences.priceAlertsChosen, session.phase == .unlocked, !session.metadata.wallets.isEmpty else { return }
        #if DEBUG
        if DebugDemo.enabled { return }
        #endif
        Preferences.priceAlertsChosen = true
        guard await PriceAlertCenter.requestPermission() else { return }
        let currency = session.metadata.settings.currency
        _ = await PriceAlertCenter.shared.update { file in
            file.enabled = true
            file.currency = currency
            if file.coins.isEmpty { file.coins = PriceAlertCenter.defaultCoins }
        }
        await PriceAlertCenter.shared.reschedule()
    }
}

/// A nota cinza dos avisos calados pelo modo calculadora, em Alertas de preco e em Aviso de recebimento (pedido do dono,
/// 17/12/2026).
struct CalculatorSilencedNote: View {
    var body: some View {
        Text("Desligado enquanto o modo calculadora está ligado.")
            .typeStyle(.note).foregroundStyle(Palette.inkMuted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("avisos-calculadora")
    }
}
