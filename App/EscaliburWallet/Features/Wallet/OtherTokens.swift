import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import SwiftUI

/// "Outros tokens" na Carteira: o que a conta tem e nao esta na lista conferida nem nas
/// moedas custom. Aparece, marcado, sem preco inventado; os de cara de golpe ficam atras
/// de "Mostrar suspeitos".
struct OtherTokensSection: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    @State private var showSuspicious = false
    /// "Outros tokens" abre e fecha como os suspeitos; fechado de inicio, com a contagem
    /// (pedido do dono, 16/10/2026).
    @State private var showOthers = false

    private var hide: Bool { session.metadata.settings.hideBalances }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !portfolio.others.isEmpty {
                Button {
                    withAnimation(Motion.select) { showOthers.toggle() }
                } label: {
                    HStack(spacing: Space.xs) {
                        Text("Outros tokens").typeStyle(.heading).foregroundStyle(Palette.ink)
                        Text(verbatim: "\(portfolio.others.count)").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                            .padding(.horizontal, 8).frame(minHeight: 22)
                            .background(Capsule().fill(Palette.control))
                        Spacer()
                        Image(systemName: showOthers ? "chevron.up" : "chevron.down")
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                    }
                    .padding(.horizontal, Space.gutter)
                    .frame(minHeight: Height.touch)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showOthers ? "Esconder outros tokens" : "Mostrar outros tokens, \(portfolio.others.count)")
                .accessibilityIdentifier("mostrar-outros")
                if showOthers {
                    Text("Fora da lista verificada. Sem preço confiável, ficam fora do saldo total.")
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Space.gutter)
                    // Pilha comum, nao preguicosa: a preguicosa levava a Carteira para baixo quando
                    // as linhas chegavam (16/10/2026).
                    VStack(spacing: 0) {
                        ForEach(portfolio.others) { token in
                            NavigationLink(value: token.holding) {
                                OtherTokenRow(token: token, currency: session.currency, hidden: hide)
                            }
                            .buttonStyle(RowStyle())
                        }
                    }
                    .padding(.top, Space.xs)
                }
            }
            if !portfolio.suspicious.isEmpty {
                Button {
                    withAnimation(Motion.select) { showSuspicious.toggle() }
                } label: {
                    HStack(spacing: Space.xs) {
                        Image(systemName: showSuspicious ? "eye.slash" : "exclamationmark.triangle")
                            .font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.ink)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Palette.control))
                        Text(showSuspicious ? "Esconder suspeitos" : "Mostrar suspeitos (\(portfolio.suspicious.count))")
                            .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                        Spacer()
                        Image(systemName: showSuspicious ? "chevron.up" : "chevron.down")
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                    }
                    .padding(.horizontal, Space.gutter)
                    .frame(minHeight: Height.touch)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, portfolio.others.isEmpty ? 0 : Space.sm)
                .accessibilityIdentifier("mostrar-suspeitos")
                if showSuspicious {
                    Text("Chegaram sem você pedir e têm cara de golpe. Não abra os sites dos nomes.")
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Space.gutter).padding(.bottom, Space.xxs)
                    VStack(spacing: 0) {
                        ForEach(portfolio.suspicious) { token in
                            NavigationLink(value: token.holding) {
                                OtherTokenRow(token: token, currency: session.currency, hidden: hide)
                            }
                            .buttonStyle(RowStyle())
                        }
                    }
                }
            }
        }
    }
}

/// Uma linha de token fora da lista: logo neutro, simbolo limpo, selo, rede e valor so
/// com preco por contrato.
struct OtherTokenRow: View {
    let token: OtherToken
    let currency: Fmt.Currency
    var hidden: Bool = false

    var body: some View {
        HStack(spacing: Space.sm) {
            CoinLogo(coingeckoID: nil, symbol: token.asset.symbol, size: 40, network: token.asset.chain, unverified: true,
                     logoAsset: token.isSuspicious ? nil : token.asset)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: token.asset.symbol).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                HStack(spacing: 6) {
                    TokenBadge(token.isSuspicious ? .suspicious : .unverified)
                    Text("na \(token.asset.chain?.name ?? token.asset.chainID)").typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: Space.sm)
            VStack(alignment: .trailing, spacing: 2) {
                if hidden {
                    Text(Redaction.fiat).typeStyle(.row).foregroundStyle(Palette.ink)
                } else if let value = token.fiatValue {
                    Text(Fmt.fiat(value, currency)).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1).minimumScaleFactor(0.6)
                } else {
                    Text("sem preço").typeStyle(.note).foregroundStyle(Palette.inkMuted).lineLimit(1)
                }
                Text(hidden ? Redaction.short : Fmt.crypto(token.holding.amount, decimals: token.asset.decimals))
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .lineLimit(1).minimumScaleFactor(0.6)
            }
        }
        .padding(.horizontal, Space.gutter)
        .frame(minHeight: Height.row)
        .contentShape(Rectangle())
    }
}

/// Tocar num token fora da lista: o contrato inteiro e o aviso de que qualquer um cria
/// token com qualquer nome. Sem enviar daqui (o caminho para enviar e adicionar como
/// moeda custom, que le o token de novo na rede). Trocar, sim, nas redes EVM e na
/// Solana, se nao for suspeito: o motor confere as casas e simula antes de assinar.
struct OtherTokenDetailView: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    @Environment(ToastCenter.self) private var toasts
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss
    let holding: UnlistedHolding
    @State private var adding = false
    /// Ja salva como moeda custom, pela sessao (e nao pelo que havia quando a pagina abriu).
    private var saved: Bool { AddCustomTokenView.isSaved(asset, in: session.metadata.customTokens) }
    /// A lista embarcada, para o id da moeda pelo contrato; lida fora da linha principal.
    @State private var catalog: CoinList? = EmbeddedCatalog.loaded

    private var asset: Asset { holding.asset }
    private var chain: Chain? { asset.chain }
    private var quote: Quote? { holding.isSuspicious ? nil : portfolio.tokenQuotes[asset.id] }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.sm) {
                    CoinLogo(coingeckoID: nil, symbol: asset.symbol, size: 48, network: chain, ringColor: Palette.void, unverified: true,
                             logoAsset: holding.isSuspicious ? nil : asset)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: asset.symbol).typeStyle(.title).foregroundStyle(Palette.ink).lineLimit(1)
                            TokenBadge(holding.isSuspicious ? .suspicious : .unverified)
                        }
                        Text(verbatim: asset.name).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(2)
                    }
                }

                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text("Nesta carteira").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    Text(session.metadata.settings.hideBalances ? Redaction.short
                         : Fmt.crypto(holding.amount, decimals: asset.decimals, symbol: asset.symbol, style: .full))
                        .typeStyle(.figure).foregroundStyle(Palette.ink).lineLimit(1).minimumScaleFactor(0.5)
                    Text(priceLine).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, Space.lg)

                // O grafico pelo contrato: CoinGecko, ou a pool de DEX com mais liquidez no
                // GeckoTerminal. Token suspeito nunca ganha grafico: um grafico bonito
                // daria cara de confiavel a um golpe.
                if !holding.isSuspicious {
                    // Com o contrato confirmado pela lista embarcada, o preco e o grafico vem pelo id da moeda (o mesmo caminho das
                    // reconhecidas), sem depender do reconhecimento pela rede; sem ele, pelo contrato.
                    let catalogID = catalog?.coinID(for: asset)
                    MarketChartSection(
                        coingeckoID: catalogID, symbol: asset.symbol, name: asset.name, livePrice: quote?.price, liveChange: quote?.change24h,
                        isStable: false, priceAsFigure: false, contractAsset: catalogID == nil ? asset : nil,
                        dexFallback: catalogID == nil ? nil : asset, walletContext: true
                    )
                    .id(catalogID ?? asset.id)
                    .padding(.horizontal, -Space.gutter)
                    .padding(.top, Space.lg)
                    ContractNoticeBanner(asset: asset).padding(.top, Space.md)
                        .task { if catalog == nil { catalog = await EmbeddedCatalog.load() } }
                }

                Banner(kind: .caution, title: holding.isSuspicious ? String(localized: "Este token tem cara de golpe") : String(localized: "Token não verificado"),
                       message: TokenReasonText.anyoneCanCreate)
                    .padding(.top, Space.lg)

                if holding.isSuspicious {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text("Por que está em suspeitos").typeStyle(.heading).foregroundStyle(Palette.ink)
                        ForEach(holding.reasons, id: \.self) { reason in
                            HStack(alignment: .top, spacing: Space.xs) {
                                Image(systemName: "exclamationmark.triangle").font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Palette.caution).frame(width: 18)
                                Text(TokenReasonText.text(reason)).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.top, Space.lg)
                }

                // Primeiro o contrato, depois o que ele faz, colados.
                ContractPanel(asset: asset).padding(.top, Space.lg)
                ContractReadingSection(asset: asset, flaggedBySource: holding.reasons.contains(.flaggedBySource)).padding(.top, Space.sm)
                    .id("leitura")

                if !holding.isSuspicious, TradeAccess.allows(asset),
                   session.selectedWallet.map({ !$0.isWatchOnly || asset.chain.map($0.trades(on:)) == true }) == true {
                    PrimaryButton(title: String(localized: "Trocar \(asset.symbol)")) {
                        router.tradePreset = (asset, true)
                        router.tab = .trade
                    }
                    .padding(.top, Space.lg)
                }

                if !holding.isSuspicious, !saved, let chain, CustomToken.supports(chain) {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text("Se você conhece este token e confere o contrato com a fonte oficial dele, pode adicioná-lo como moeda custom. A carteira lê o token de novo na rede antes de salvar.")
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                        SecondaryButton(title: String(localized: "Adicionar como moeda custom")) { adding = true }
                    }
                    .padding(.top, Space.lg)
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.sm)
            .padding(.bottom, Space.xl)
        }
        #if DEBUG
        .task { await DebugDemo.scrollToReading(proxy) }
        #endif
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        // Salva, a folha fecha e esta pagina sai junto: a moeda agora mora na Carteira, com o aviso de adicionada.
        // "Nao adicionar", fechar ou um erro ao salvar: a pagina fica.
        .sheet(isPresented: $adding, onDismiss: { if saved { dismiss() } }) {
            NavigationStack {
                AddCustomTokenView(preset: AddCustomTokenView.Preset(chain: chain, kind: asset.kind)) { adding = false }
            }
            .presentationBackground(Palette.void)
        }
    }

    private var priceLine: String {
        if holding.isSuspicious { return String(localized: "Sem preço: token suspeito nunca entra no saldo total.") }
        guard let quote else { return String(localized: "Sem preço confiável por contrato. Fica fora do saldo total.") }
        let value = Fmt.double(holding.amount, decimals: asset.decimals) * quote.price
        return String(localized: "\(Fmt.fiat(value, session.currency)) pelo preço do contrato, \(Fmt.price(quote.price, session.currency)) cada.")
    }
}

/// O contrato inteiro (ou o emissor e o codigo), para o dono conferir com a fonte
/// oficial, com copiar e ver no explorador.
struct ContractPanel: View {
    @Environment(ToastCenter.self) private var toasts
    let asset: Asset

    var body: some View {
        if let chain = asset.chain, let reference = CustomToken.reference(asset.kind) {
            VStack(alignment: .leading, spacing: Space.xs) {
                if case .issued(let code, _) = asset.kind {
                    Text("Código da moeda").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                    // Sem selecionar: o Copiar do sistema iria para o Mac, sem prazo (terceira passada de 03/11/2026).
                    Text(verbatim: code).typeStyle(.monoSmall).foregroundStyle(Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(chain.id == "xrpl" ? "Emissor no \(chain.name)" : "Emissor na \(chain.name)").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                        .padding(.top, Space.xxs)
                } else {
                    Text(chain.id == "xrpl" ? "\(CustomToken.addressLabel(chain)) no \(chain.name)" : "\(CustomToken.addressLabel(chain)) na \(chain.name)")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                }
                if reference.count >= 26, reference.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                    AddressBlocks(address: reference)
                } else {
                    // Conta com nome (NEAR), tipo de moeda da Sui, numero de ativo: inteiro,
                    // sem quebrar em blocos que nao existem nele.
                    Text(verbatim: reference).font(TypeStyle.mono.font).foregroundStyle(Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: Space.sm) {
                    Button {
                        Pasteboard.copyAddress(reference)
                        toasts.show(String(localized: "Copiado. Confira o endereço inteiro com a fonte oficial do token."))
                    } label: {
                        Label("Copiar", systemImage: "doc.on.doc").typeStyle(.note).foregroundStyle(Palette.ink)
                            .frame(minHeight: Height.touch)
                    }
                    if CustomToken.explorerShowsToken(chain), let url = chain.explorerURL(address: reference) {
                        Link(destination: url) {
                            Label("Ver no \(chain.explorerName)", systemImage: "arrow.up.right").typeStyle(.note).foregroundStyle(Palette.ink)
                                .frame(minHeight: Height.touch)
                        }
                    }
                }
            }
            .padding(Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
        }
    }
}

/// A "Leitura do contrato" (`ContractReading`, no Kit, a mesma do Android): o cartao lendo, depois
/// o veredito, os achados do mais grave ao mais leve e o teste de compra e venda. A leitura e
/// cancelada ao sair da tela (o `.task` some com ela) e nunca e guardada; o pior veredito da
/// sessao fica so na memoria. So soma aos avisos que a tela ja tem: nunca tira nem suaviza um deles.
struct ContractReadingSection<Footer: View>: View {
    let asset: Asset
    var flaggedBySource = false
    /// Na revisao da troca: a compra na moeda da rede, para dizer se passa do valor testado.
    var purchase: BigUInt? = nil
    /// Cada cartao novo (lendo, lido, erro), para o adicionar moeda saber se o risco e alto.
    var onCard: ((ContractReadingCard) -> Void)? = nil
    /// So a conferencia visual de depuracao: um cartao fixo, sem ler a rede.
    var fixed: ContractReadingCard? = nil
    /// O desenho do cartao: `.plain` so no adicionar moeda.
    var style: ContractReadingStyle = .standard
    /// O que vai dentro do cartao, no fim (a caixa de aceite da troca).
    @ViewBuilder var footer: (ContractReadingCard) -> Footer
    @State private var card: ContractReadingCard?
    @State private var attempt = 0

    var body: some View {
        if fixed != nil || ContractReading.supports(asset) {
            let shown = fixed ?? card ?? ContractReading.reading(asset)
            ContractReadingCardView(card: shown, onRetry: { attempt += 1 }, style: style) { footer(shown) }
                .task(id: "\(asset.id)#\(attempt)") { await load() }
        }
    }

    private func load() async {
        #if DEBUG
        // `-leitura <estado>`: a tela de verdade com um cartao fixo, para a conferencia visual.
        if fixed == nil, let demo = DemoContractReading.override {
            card = demo
            onCard?(demo)
            return
        }
        #endif
        if let fixed {
            onCard?(fixed)
            return
        }
        let start = ContractReading.reading(asset)
        card = start
        onCard?(start)
        guard let read = await ContractReading.read(asset, flaggedBySource: flaggedBySource, purchase: purchase), !Task.isCancelled else { return }
        card = read
        onCard?(read)
    }
}

extension ContractReadingSection where Footer == EmptyView {
    init(asset: Asset, flaggedBySource: Bool = false, purchase: BigUInt? = nil, onCard: ((ContractReadingCard) -> Void)? = nil,
         fixed: ContractReadingCard? = nil, style: ContractReadingStyle = .standard) {
        self.init(asset: asset, flaggedBySource: flaggedBySource, purchase: purchase, onCard: onCard, fixed: fixed, style: style) { _ in EmptyView() }
    }
}

/// O desenho do cartao da leitura. `.standard`: a marca num quadrado com o fundo do nivel e um ponto
/// em cada achado (detalhe do token, revisao da troca, destino do envio). `.plain`: o glifo solto, sem
/// fundo, e um traco curto desenhado no lugar do ponto (so o adicionar moeda, pedido do dono, 30/11/2026).
/// O mesmo `EstiloDaLeitura` do Android.
enum ContractReadingStyle { case standard, plain }

/// O cartao da leitura do contrato, um objeto so (`Card`), com duas colunas fixas: a coluna A
/// (36 pt) leva a marca do nivel e o ponto de cada achado; a coluna B, todo o texto. A cor fica
/// na marca; o titulo so vai em vermelho no risco alto. O teste e um painel de rotulo e valor,
/// sem cor nem peso, com a ressalva sempre a vista. O mesmo desenho do `CartaoDaLeitura` do Android.
struct ContractReadingCardView<Footer: View>: View {
    let card: ContractReadingCard
    var onRetry: (() -> Void)? = nil
    var style: ContractReadingStyle = .standard
    @ViewBuilder var footer: Footer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A coluna B comeca aqui: a marca (36) mais o vao (`Space.sm`).
    static var textInset: CGFloat { 36 + Space.sm }

    var body: some View {
        Card {
            HStack(alignment: .center, spacing: Space.sm) {
                LevelMark(card: card, style: style)
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.heading).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    Text(card.title).typeStyle(.heading).foregroundStyle(card.tone == .high ? Palette.down : Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if card.phase == .reading, !card.spinsInMark {
                    ProgressView().controlSize(.small).tint(Palette.inkSoft).frame(width: 16, height: 16)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            if let message = card.message {
                Text(message).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, Self.textInset).padding(.top, Space.xs)
            }
            if let note = card.note {
                Text(note).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, Self.textInset).padding(.top, card.message == nil ? Space.xs : Space.xxs)
            }
            if card.showsSkeleton {
                VStack(alignment: .leading, spacing: Space.sm) {
                    SkeletonBar(width: 200, height: 10, fill: Palette.control)
                    SkeletonBar(width: 140, height: 10, fill: Palette.control)
                }
                .padding(.leading, Self.textInset).padding(.top, Space.base)
                .accessibilityHidden(true)
            }
            if !card.lines.isEmpty {
                VStack(alignment: .leading, spacing: Space.xs) {
                    ForEach(Array(card.lines.enumerated()), id: \.offset) { _, line in FindingRow(line: line, style: style) }
                }
                .padding(.top, Space.base)
            }
            if let test = card.saleTest {
                SaleTestPanel(test: test).padding(.top, Space.base)
            }
            if let retry = card.retryTitle, let onRetry {
                SecondaryButton(title: retry, systemImage: "arrow.clockwise", height: Height.touch, surface: .body, action: onRetry)
                    .padding(.top, Space.md)
            }
            footer
        }
        .animation(reduceMotion ? Motion.fade : Motion.crossfade, value: card)
        .accessibilityIdentifier("leitura-contrato")
    }
}

extension ContractReadingCardView where Footer == EmptyView {
    init(card: ContractReadingCard, onRetry: (() -> Void)? = nil, style: ContractReadingStyle = .standard) {
        self.init(card: card, onRetry: onRetry, style: style) { EmptyView() }
    }
}

/// A marca do nivel, 36 x 36: a unica cor do cartao. Risco alto, octogono; atencao, triangulo;
/// neutro, um "i" solto; erro, "?"; lendo, o indicador girando. No `.plain`, o glifo fica sem o fundo,
/// na cor do nivel, e o quadrado de 36 so guarda a coluna A.
struct LevelMark: View {
    let card: ContractReadingCard
    var style: ContractReadingStyle = .standard

    var body: some View {
        RoundedRectangle(cornerRadius: Radius.track, style: .continuous)
            .fill(style == .plain ? Color.clear : card.spinsInMark ? Palette.rail : Self.fill(card.tone))
            .frame(width: 36, height: 36)
            .overlay {
                if card.spinsInMark {
                    ProgressView().controlSize(.small).tint(Palette.inkSoft)
                } else {
                    Image(systemName: glyph).font(.system(size: 16, weight: .semibold)).foregroundStyle(Self.ink(card.tone))
                }
            }
            .accessibilityHidden(true)
    }

    private var glyph: String {
        if card.phase == .failed { return "questionmark" }
        switch card.tone {
        case .high: return "exclamationmark.octagon.fill"
        case .caution: return "exclamationmark.triangle.fill"
        case .neutral: return "info"
        }
    }

    static func fill(_ tone: ContractReadingCard.Tone) -> Color {
        switch tone {
        case .high: return Palette.downTint
        case .caution: return Palette.cautionTint
        case .neutral: return Palette.rail
        }
    }

    static func ink(_ tone: ContractReadingCard.Tone) -> Color {
        switch tone {
        case .high: return Palette.down
        case .caution: return Palette.caution
        case .neutral: return Palette.inkSoft
        }
    }
}

/// Um achado: o ponto de 6 pt no centro da coluna A, na cor do nivel, e o texto na coluna B com
/// o peso e o brilho do nivel (grave em semibold, informacao em cinza). Sem icone. No `.plain`, um
/// traco de 6 x 1,5 pt no lugar do ponto, na mesma altura; desenhado, fora do que o leitor de tela diz.
struct FindingRow: View {
    let line: ContractReadingCard.Line
    var style: ContractReadingStyle = .standard

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Group {
                if style == .plain {
                    Capsule().fill(dot).frame(width: 6, height: 1.5).padding(.top, 9.25)
                } else {
                    Circle().fill(dot).frame(width: 6, height: 6).padding(.top, 7)
                }
            }
            .frame(width: 36)
            Spacer().frame(width: Space.sm)
            Text(line.text).typeStyle(.body)
                .fontWeight(line.tone == .high ? .semibold : .regular)
                .foregroundStyle(line.tone == .neutral ? Palette.inkSoft : Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(line.spoken)
    }

    private var dot: Color {
        switch line.tone {
        case .high: return Palette.down
        case .caution: return Palette.caution
        case .neutral: return Palette.inkMuted
        }
    }
}

/// O teste de compra e venda (ou por que a venda nao foi testada) num painel `rail`: titulo,
/// linhas de rotulo e valor sem cor nem peso (0% igual a 2,5%) e a ressalva, que abre em semibold.
struct SaleTestPanel: View {
    let test: ContractReadingCard.SaleTest

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(test.title).typeStyle(.row).foregroundStyle(Palette.ink)
            if let detail = test.detail {
                Text(detail).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
            if !test.rows.isEmpty {
                DetailRows(rows: test.rows.map { ($0.label, $0.value) }).padding(.top, Space.sm)
            }
            if let lead = test.caveatLead {
                (Text(lead).fontWeight(.semibold) + Text(verbatim: " ") + Text(test.caveat ?? ""))
                    .typeStyle(.note).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Space.sm)
            }
            ForEach(Array(test.lines.enumerated()), id: \.offset) { index, line in
                Text(line).typeStyle(.note).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, index > 0 ? Space.xs : (test.rows.isEmpty && test.caveatLead == nil ? 2 : Space.sm))
            }
        }
        .padding(Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.track, style: .continuous).fill(Palette.rail))
    }
}

/// O destino de um envio que e contrato, na revisao do envio (`ContractReading.readDestination`, igual
/// no Android): o mesmo cartao, com o rotulo "Contrato de destino" e o aviso de contrato como achado,
/// que aparece ja enquanto le e tambem no erro. Lido uma vez por revisao, cancelado ao sair; nunca
/// bloqueia o envio.
struct DestinationContractReading: View {
    let chain: Chain
    let address: String
    /// So a conferencia visual de depuracao: um cartao fixo, sem ler a rede.
    var fixed: ContractReadingCard? = nil
    @State private var card: ContractReadingCard?

    var body: some View {
        ContractReadingCardView(card: fixed ?? card ?? ContractReading.destinationReading)
            .accessibilityIdentifier("leitura-destino")
            .task(id: "\(chain.id)|\(address)") {
                guard fixed == nil else { return }
                card = nil
                guard let read = await ContractReading.readDestination(chain: chain, address: address), !Task.isCancelled else { return }
                card = read
            }
    }
}
