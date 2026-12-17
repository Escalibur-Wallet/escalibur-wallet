import Charts
import EscaliburChains
import EscaliburNetwork
import SwiftUI

/// Mercado: as maiores moedas por capitalizacao, com minigrafico de 7 dias.
///
/// Sem "tokens em alta", sem navegador de dApps, sem promocao: so dado publico de
/// mercado, que e igual para todo mundo e nao revela nada da carteira do dono.
///
/// A busca acha qualquer moeda (pedido do dono, 01/12/2026): primeiro as da lista que casam, depois a pesquisa geral de
/// Receber (`CoinSearchResults`), com os mesmos estados, o mesmo teto e a mesma porta para o texto que parece segredo.
struct MarketView: View {
    @Environment(AppSession.self) private var session
    @Environment(Router.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    @State private var coins: [MarketCoin] = []
    @State private var query = ""
    @FocusState private var searching: Bool
    @State private var loading = false
    @State private var failed = false
    @State private var order: Order = .relevance
    /// De onde e de quando e a lista na tela; `isStale` quando as fontes falharam agora
    /// e a lista e a ultima boa.
    @State private var snapshot: MarketSnapshot?
    /// A hora da lista quando ela e a ultima boa (as fontes nao responderam agora), ou nil.
    private var staleSince: Date? {
        #if DEBUG
        // `-mercado-velho` (16/12/2026): a lista como a ultima boa de 2 horas atras, para ver o aviso.
        if DebugDemo.arguments.contains("-mercado-velho"), let snapshot { return snapshot.fetchedAt.addingTimeInterval(-2 * 3_600) }
        #endif
        return snapshot.flatMap { $0.isStale ? $0.fetchedAt : nil }
    }
    /// Achada so pelo CoinPaprika (o CoinGecko em pausa): o id dela nao e do CoinGecko, e a pagina da moeda nao tem de onde
    /// ler. Abre no mesmo destino da busca de Receber.
    @State private var receiving: CoinSearchResult?
    /// O Adicionar moeda aberto por um contrato colado sem moeda do CoinGecko (pedido do dono, 14/12/2026).
    @State private var adding: ContractAddPick?

    /// A ordem da lista. Relevancia e a do CoinGecko (valor de mercado).
    enum Order: String, CaseIterable, Hashable {
        case relevance = "Relevância"
        case gainers = "Maior alta"
        case losers = "Maior queda"
        case priceHigh = "Maior preço"

        /// O nome no idioma do aparelho. O valor bruto fica so de identificador (testes).
        var title: String {
            switch self {
            case .relevance: return String(localized: "Relevância")
            case .gainers: return String(localized: "Maior alta")
            case .losers: return String(localized: "Maior queda")
            case .priceHigh: return String(localized: "Maior preço")
            }
        }

        func sorted(_ coins: [MarketCoin]) -> [MarketCoin] {
            switch self {
            case .relevance: return coins
            // Sem variacao conhecida, a moeda vai para o fim nos dois sentidos.
            case .gainers: return coins.sorted { ($0.change24h ?? -.infinity) > ($1.change24h ?? -.infinity) }
            case .losers: return coins.sorted { ($0.change24h ?? .infinity) < ($1.change24h ?? .infinity) }
            case .priceHigh: return coins.sorted { $0.price > $1.price }
            }
        }
    }

    private var favoriteIDs: [String] { session.metadata.settings.favoriteCoins ?? [] }

    /// As marcadas com coracao, na ordem em que foram marcadas.
    private var favorites: [MarketCoin] {
        let marked = favoriteIDs.compactMap { id in filtered.first { $0.id == id } }
        return order == .relevance ? marked : order.sorted(marked)
    }

    private var others: [MarketCoin] { order.sorted(filtered.filter { !favoriteIDs.contains($0.id) }) }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).typeStyle(.note).foregroundStyle(Palette.inkSoft)
            .padding(.horizontal, Space.gutter).padding(.top, Space.md).padding(.bottom, Space.xxs)
    }

    private var filtered: [MarketCoin] {
        guard !query.isEmpty else { return coins }
        return coins.filter { $0.symbol.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query) }
    }

    /// Da lista, as que a pesquisa geral achou e o filtro por nome e simbolo nao casa (buscar "binancecoin" acha o BNB pelo
    /// id): a linha dela da lista, sem repetir as filtradas. Sem isto, ela sumia das duas partes.
    private var foundInList: [MarketCoin] {
        guard CoinSearchResults.isSearching(query), case .loaded(let results)? = CoinSearchStore.shared.status(query) else { return [] }
        var seen = Set(filtered.map(\.id))
        return results.compactMap { result in
            guard seen.insert(result.id).inserted else { return nil }
            return coins.first { $0.id == result.id }
        }
    }

    /// A moeda achada so pelo CoinPaprika vai ao Receber, e a carteira so de observar nao recebe pelo app (pedido do dono,
    /// 22/10/2026): a linha dela nao abre nada.
    private func opensNothing(_ result: CoinSearchResult) -> Bool {
        session.selectedWallet?.isObserveOnly == true && result.id.hasPrefix(CoinCatalog.paprikaPrefix)
    }

    var body: some View {
        NavigationStack(path: Bindable(router).marketPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    TabTitle(String(localized: "Mercado"))
                    SearchField(prompt: String(localized: "Buscar qualquer moeda"), text: $query, focus: $searching)
                        .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Space.xs) {
                            ForEach(Order.allCases, id: \.self) { option in
                                Chip(title: option.title, selected: order == option) {
                                    withAnimation(Motion.fade) { order = option }
                                }
                                .accessibilityIdentifier("ordem-\(option.rawValue)")
                            }
                        }
                        .padding(.horizontal, Space.gutter)
                    }
                    // Sem lista, nao ha o que ordenar: os filtros apagam e nao respondem.
                    .disabled(coins.isEmpty)
                    .opacity(coins.isEmpty ? 0.35 : 1)
                    .animation(Motion.fade, value: coins.isEmpty)
                    .padding(.top, Space.sm)

                    if coins.isEmpty && loading {
                        ForEach(0..<8, id: \.self) { _ in
                            HStack(spacing: Space.sm) {
                                Circle().fill(Palette.body).frame(width: 40, height: 40)
                                VStack(alignment: .leading, spacing: 8) { SkeletonBar(width: 48); SkeletonBar(width: 88) }
                                Spacer()
                                SkeletonBar(width: 72, height: 16)
                                SkeletonBar(width: 72, height: 28)
                            }
                            .padding(.horizontal, Space.gutter).frame(minHeight: Height.row)
                        }
                        .padding(.top, Space.sm)
                    } else if coins.isEmpty && failed {
                        MarketUnavailableView { Task { await load() } }
                            .padding(.horizontal, Space.gutter).padding(.top, 72)
                    } else if let staleSince {
                        Banner(
                            kind: .neutral, title: String(localized: "Preços de \(Fmt.stamp(staleSince))."),
                            message: String(localized: "A fonte de preços não respondeu agora."), actionTitle: String(localized: "Atualizar")
                        ) {
                            Task { await load() }
                        }
                        .padding(.horizontal, Space.gutter).padding(.top, Space.md)
                    }

                    LazyVStack(alignment: .leading, spacing: 0) {
                        if ContractSearch.isContract(query) {
                            // O contrato colado (pedido do dono, 14/12/2026): a moeda pelo que o aparelho ja sabe, sem rede; com
                            // o id do CoinGecko, a pagina dela; sem, a linha que abre o Adicionar moeda.
                            ContractMatchRows(query: query, chains: ContractSearch.accountChains(session), surface: .void,
                                              ringColor: Palette.void) { openContract($0) }
                        } else {
                            if !favorites.isEmpty {
                                sectionTitle(String(localized: "Favoritas"))
                                ForEach(favorites) { coin in
                                    NavigationLink(value: coin) { MarketRow(coin: coin, currency: session.currency) }
                                        .buttonStyle(RowStyle())
                                }
                                sectionTitle(String(localized: "Todas"))
                            }
                            ForEach(others) { coin in
                                NavigationLink(value: coin) { MarketRow(coin: coin, currency: session.currency) }
                                    .buttonStyle(RowStyle())
                            }
                            let byID = foundInList
                            ForEach(byID) { coin in
                                NavigationLink(value: coin) { MarketRow(coin: coin, currency: session.currency) }
                                    .buttonStyle(RowStyle())
                            }
                            if CoinSearchResults.isSearching(query) {
                                CoinSearchResults(query: query, listedIDs: Set(coins.map(\.id)), nothingListed: filtered.isEmpty && byID.isEmpty,
                                                  verifiedIDs: CoinSearchResults.verifiedIDs, surface: .void, ringColor: Palette.void,
                                                  failureNote: String(localized: "O CoinGecko não respondeu agora. Aparecem só as moedas da lista."),
                                                  inert: { opensNothing($0) }, onSelect: { openSearchResult($0) })
                            }
                        }
                    }
                    .padding(.top, Space.sm)
                    .animation(Motion.fade, value: favoriteIDs)
                    .animation(Motion.fade, value: order)
                    if let snapshot {
                        Text("Dados de mercado: \(snapshot.source.rawValue), às \(Fmt.stamp(snapshot.fetchedAt))")
                            .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                            .frame(maxWidth: .infinity).padding(.top, Space.lg)
                    }
                }
                .padding(.bottom, Space.xl)
            }
            .dismissesKeyboard($searching)
            .coinSearch($query)
            // Lista viva: atualiza a cada 30 s so enquanto ela esta na tela e o app na
            // frente. Abrir uma moeda, trocar de aba ou sair do app para a atualizacao.
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    await load()
                    try? await Task.sleep(for: .seconds(30))
                }
            }
            .refreshable { await load() }
            .background(Palette.void.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .statusBarBackdrop()
            .navigationDestination(for: MarketCoin.self) { coin in
                MarketCoinDetail(coin: coin)
            }
            .navigationDestination(for: CoinSearchResult.self) { result in
                MarketCoinDetail(result: result)
            }
            .sheet(item: $receiving) { result in ReceiveSheet(preselected: nil, initialResult: result) }
            .sheet(item: $adding) { pick in
                NavigationStack { AddCustomTokenView(preset: pick.preset) { adding = nil } }
                    .presentationBackground(Palette.void)
            }
            .onAppear { openPendingCoin() }
            .onChange(of: router.pendingCoinID) { openPendingCoin() }
            .onChange(of: coins.isEmpty) { openPendingCoin() }
        }
    }

    /// Tocou numa moeda da pesquisa geral: a pagina dela no Mercado, pelo id do CoinGecko. A achada so pelo CoinPaprika vai
    /// ao destino da busca de Receber.
    private func openSearchResult(_ result: CoinSearchResult) {
        guard !opensNothing(result) else { return }
        guard !result.id.hasPrefix(CoinCatalog.paprikaPrefix) else {
            receiving = result
            return
        }
        router.marketPath.append(result)
    }

    /// O toque numa linha do contrato colado: com o id do CoinGecko (o da lista verificada, ou o que a lista de dentro do app
    /// confirma no contrato), a pagina da moeda, que le o preco por esse id e nunca pelo contrato; sem id, o Adicionar moeda com
    /// o contrato, que so le a rede ao abrir.
    private func openContract(_ match: ContractLookup.Match) {
        if let id = match.coinID, !match.imitates, let asset = match.asset {
            if let coin = coins.first(where: { $0.id == id }) {
                router.marketPath.append(coin)
            } else {
                router.marketPath.append(CoinSearchResult(id: id, symbol: asset.symbol, name: asset.name, rank: nil, image: nil))
            }
            return
        }
        adding = ContractAddPick(match)
    }

    /// A moeda de um alerta de preco tocado, assim que a lista tiver chegado.
    private func openPendingCoin() {
        guard let id = router.pendingCoinID, let coin = coins.first(where: { $0.id == id }) else { return }
        router.pendingCoinID = nil
        var path = NavigationPath()
        path.append(coin)
        router.marketPath = path
    }

    private func load() async {
        loading = true
        defer { loading = false }
        #if DEBUG
        // `-mercado-falha`: o Mercado sem nenhuma fonte, para ver a tela de erro.
        if DebugDemo.arguments.contains("-mercado-falha") {
            try? await Task.sleep(for: .milliseconds(600))
            failed = true
            return
        }
        // `-rede-gravada`: a lista das respostas gravadas dos testes de interface, pela mesma leitura (`DebugDemo.recordedMarket`).
        let market = DebugDemo.recordedMarket ?? MarketService.shared
        #else
        let market = MarketService.shared
        #endif
        do {
            let fresh = try await market.marketSnapshot(currency: session.metadata.settings.currency)
            snapshot = fresh
            coins = fresh.coins
            failed = false
        } catch {
            failed = true
        }
    }
}

struct MarketRow: View {
    let coin: MarketCoin
    let currency: Fmt.Currency
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        Group {
            if dynamicType.isAccessibilitySize {
                // Texto grande: nome em cima, preco e variacao embaixo, cada um inteiro.
                VStack(alignment: .leading, spacing: Space.xxs) {
                    HStack(spacing: Space.sm) {
                        CoinLogo(coingeckoID: coin.id, symbol: coin.symbol, size: 40, remoteURL: coin.imageURL)
                        Text(coin.symbol).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                    }
                    price
                    ChangePill(change: coin.change24h, animated: false)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Space.sm)
            } else {
                HStack(spacing: Space.sm) {
                    CoinLogo(coingeckoID: coin.id, symbol: coin.symbol, size: 40, remoteURL: coin.imageURL)
                    // O nome e o simbolo ficam com a largura que sobra (15/12/2026): antes o preco tinha 120 pontos fixos
                    // e o nome longo era cortado com espaco vazio ao lado do preco. O simbolo encolhe um pouco antes de
                    // cortar; cada um numa linha.
                    VStack(alignment: .leading, spacing: 2) {
                        Text(coin.symbol).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1).minimumScaleFactor(0.8)
                        Text(verbatim: coin.name).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // O preco e a variacao na largura deles, sempre inteiros.
                    price.fixedSize().layoutPriority(1)
                    ChangePill(change: coin.change24h, animated: false)
                }
            }
        }
        .padding(.horizontal, Space.gutter)
        .frame(minHeight: Height.row)
        .contentShape(Rectangle())
    }

    /// Na lista, preco e variacao trocam sem animar. A lista atualiza a cada 30 s com a
    /// aba aberta, muitas vezes no meio de uma rolagem, e cem numeros rolando e cem
    /// pilulas mudando de cor juntos piscavam a tela (relatado no iPhone). A pagina da
    /// moeda continua animando o seu numero.
    private var price: some View {
        Text(Fmt.price(coin.price, currency)).typeStyle(.row).foregroundStyle(Palette.ink)
            .lineLimit(1).minimumScaleFactor(0.6)
    }
}

/// A pilula de variacao do dia, em vidro liquido (pedido do dono, 14/10/2026): so a seta
/// tem cor, lima na alta e vermelho na queda; o numero, sem sinal (a seta ja diz a
/// direcao), fica na tinta do app. Variacao abaixo de 0,01% e neutra, sem seta. Antes do
/// iOS 26, material fino com borda clara, como a selecao.
struct ChangePill: View {
    let change: Double?
    /// Fora de lista longa: o numero rola e a seta troca devagar. Na lista do Mercado, nao.
    var animated = true

    var body: some View {
        let value = change ?? 0
        let up = value > 0.004
        let down = value < -0.004
        HStack(spacing: 5) {
            if up || down {
                Image(systemName: up ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(up ? Palette.up : Palette.down)
            }
            Text(Fmt.percent(abs(value)).replacingOccurrences(of: "+", with: ""))
                .typeStyle(.label).monospacedDigit()
                .foregroundStyle(up || down ? Palette.ink : Palette.inkSoft)
                .contentTransition(animated ? .numericText(value: value) : .identity)
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, Space.sm)
        .frame(minWidth: 80, minHeight: 28)
        .modifier(PillGlass())
        .layoutPriority(1)
        .animation(animated ? Motion.fade : nil, value: value)
        .accessibilityLabel(up ? "Subiu \(Fmt.percent(abs(value)))" : (down ? "Caiu \(Fmt.percent(abs(value)))" : "Estável"))
    }
}

/// O fundo da pilula: vidro sem cor e sem toque (ela nao e botao).
private struct PillGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(Color.white.opacity(0.04)), in: Capsule(style: .continuous))
        } else {
            content
                .background(Capsule(style: .continuous).fill(.ultraThinMaterial))
                .overlay(Capsule(style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 1))
        }
    }
}

struct Sparkline: View {
    let values: [Double]
    let up: Bool

    var body: some View {
        GeometryReader { geometry in
            let low = values.min() ?? 0
            let high = values.max() ?? 1
            let span = max(high - low, .ulpOfOne)
            Path { path in
                for (index, value) in values.enumerated() {
                    let x = geometry.size.width * CGFloat(index) / CGFloat(max(values.count - 1, 1))
                    let y = geometry.size.height * (1 - CGFloat((value - low) / span))
                    index == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
                }
            }
            .stroke(up ? Palette.up : Palette.down, style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}

struct MarketCoinDetail: View {
    @Environment(AppSession.self) private var session
    @Environment(Router.self) private var router
    @Environment(Portfolio.self) private var portfolio
    let coin: MarketCoin
    /// Achada na pesquisa geral, fora da lista das maiores: sem preco nem linha de 7 dias na mao (a pagina le tudo pelo id do
    /// CoinGecko), sem coracao e sem sino (o Mercado e os alertas so mostram as da lista).
    var searchResult: CoinSearchResult? = nil
    /// Moeda da busca fora da lista verificada que a carteira nao tem: o Receber da busca (as redes, o contrato e o Adicionar).
    @State private var receiving: CoinSearchResult?

    private var tradable: Asset? { CoinTrade.asset(for: coin.id) }

    /// A moeda da busca fora da lista verificada: a pagina diz isso embaixo do titulo, e a logo dela nao fica no disco.
    private var unverified: Bool {
        searchResult.map { !CoinSearchResults.verifiedIDs.contains($0.id) } ?? false
    }

    /// So a moeda da busca fora da lista verificada: a verificada recebe pelo Receber de sempre.
    private var receivable: CoinSearchResult? { unverified ? searchResult : nil }

    /// O que a carteira tem desta moeda, na rede onde ha mais: e o que Vender oferece.
    private var held: Asset? {
        Chain.all.compactMap { portfolio.balance($0) }.flatMap(\.holdings)
            .filter { $0.asset.coingeckoID == coin.id && !$0.amount.isZero }
            .max { Fmt.double($0.amount, decimals: $0.asset.decimals) < Fmt.double($1.amount, decimals: $1.asset.decimals) }?
            .asset
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if unverified {
                    Text("Fora da lista verificada").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        .padding(.horizontal, Space.gutter).padding(.bottom, Space.sm)
                        .accessibilityIdentifier("mercado-fora-da-lista")
                }
                MarketChartSection(coingeckoID: coin.id, symbol: coin.symbol, name: coin.name,
                                   livePrice: searchResult == nil ? coin.price : nil, liveChange: searchResult == nil ? coin.change24h : nil,
                                   isStable: ["tether", "usd-coin", "dai"].contains(coin.id), seed: coin.sparkline)
                MarketFacts(coin: coin)
                    .padding(.horizontal, Space.gutter)
                    .padding(.top, Space.xl)
            }
            .padding(.bottom, Space.xl)
        }
        .background(Palette.void.ignoresSafeArea())
        // Vender depende do saldo, e tocar no preco, da cotacao em outras moedas: quem
        // abre direto no Mercado ainda nao carregou a carteira.
        .task(id: session.selectedWallet?.id) { await portfolio.ensureLoaded(session.selectedWallet, session: session) }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 6) {
                    // Fora da lista verificada, as letras: a logo que o CoinGecko serve para ela nao vai para o disco.
                    CoinLogo(coingeckoID: coin.id, symbol: coin.symbol, size: 20, remoteURL: coin.imageURL, unverified: unverified)
                    Text(verbatim: coin.name).typeStyle(.action).foregroundStyle(Palette.ink)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if searchResult == nil {
                    HStack(spacing: 0) {
                        PriceAlertBell(coin: coin)
                        FavoriteButton(coingeckoID: coin.id)
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if session.selectedWallet?.isObserveOnly != true, tradable != nil || held != nil || receivable != nil {
                ActionFooter {
                    HStack(spacing: Space.sm) {
                        if let held {
                            SecondaryButton(title: String(localized: "Vender"), height: Height.primary) { router.openTrade(held, sell: true) }
                        }
                        if let tradable {
                            PrimaryButton(title: String(localized: "Comprar \(coin.symbol.uppercased())")) { router.openTrade(tradable, sell: false) }
                        } else if held == nil, let receivable {
                            SecondaryButton(title: String(localized: "Receber \(coin.symbol.uppercased())"), height: Height.primary) {
                                receiving = receivable
                            }
                        }
                    }
                }
            }
        }
        .sheet(item: $receiving) { result in ReceiveSheet(preselected: nil, initialResult: result) }
        #if DEBUG
        // `-tela moeda-comprar` e `-tela moeda-vender`: o Comprar ou o Vender desta pagina, uma vez, pela mesma acao do botao,
        // sem tocar (15/12/2026).
        .task(id: "\(tradable?.id ?? "")|\(held?.id ?? "")") {
            guard let action = DebugDemo.pendingCoinAction else { return }
            try? await Task.sleep(for: .seconds(2))
            if action == .sell, let held {
                DebugDemo.pendingCoinAction = nil
                router.openTrade(held, sell: true)
            } else if action == .buy, let tradable {
                DebugDemo.pendingCoinAction = nil
                router.openTrade(tradable, sell: false)
            }
        }
        #endif
    }
}

extension MarketCoinDetail {
    /// A pagina da moeda achada na pesquisa geral: so id, simbolo, nome, logo e posicao, o resto chega pelo id.
    init(result: CoinSearchResult) {
        self.init(coin: MarketCoin(id: result.id, symbol: result.symbol, name: result.name, imageURL: result.image, price: 0,
                                   change24h: nil, marketCap: nil, volume24h: nil, rank: result.rank, sparkline: []),
                  searchResult: result)
    }
}

/// O Mercado sem nenhuma fonte de preco: a linha do grafico carregando (a mesma da
/// pagina da moeda), o que aconteceu, de onde os precos vem e o tentar de novo. Centrado e
/// sem cartao: e a tela inteira.
private struct MarketUnavailableView: View {
    let retry: () -> Void

    var body: some View {
        VStack(spacing: Space.sm) {
            ChartLoading(labelRoom: 10)
                .frame(maxWidth: 280)
                .frame(height: 104)
                .padding(.bottom, Space.sm)
            Text("Não foi possível carregar o mercado agora")
                .typeStyle(.title).foregroundStyle(Palette.ink)
            Text("Os preços vêm do CoinGecko e, quando ele não responde, do CoinPaprika. Nenhum dos dois respondeu. Confira a internet e tente de novo.")
                .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
            SecondaryButton(title: String(localized: "Tentar de novo"), action: retry)
                .frame(maxWidth: 220)
                .padding(.top, Space.md)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }
}
