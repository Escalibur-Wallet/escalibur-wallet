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
                    Text("Fora da lista verificada. O valor com ≈ é estimativa de uma fonte só e fica fora do saldo total.")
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
                    // C5: o embrulhado de ponte isento de imitacao leva o nome da ponte ao lado da rede ("na Polygon · Wormhole").
                    (Text("na \(token.asset.chain?.name ?? token.asset.chainID)")
                        + Text(verbatim: TokenSafety.bridgeName(token.asset).map { " · " + $0 } ?? ""))
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: Space.sm)
            VStack(alignment: .trailing, spacing: 2) {
                if hidden {
                    Text(Redaction.fiat).typeStyle(.row).foregroundStyle(Palette.ink)
                } else if let value = token.fiatValue {
                    // O que so chegou: estimativa de uma fonte so, fora do total, com "≈" e em tom apagado (C1).
                    Text(verbatim: (token.countsInTotal ? "" : "≈ ") + Fmt.fiat(value, currency)).typeStyle(.row)
                        .foregroundStyle(token.countsInTotal ? Palette.ink : Palette.inkSoft).lineLimit(1).minimumScaleFactor(0.6)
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
    /// A cotacao que a linha da carteira mostra, com a mesma marca de desatualizada (`Portfolio.displayedQuote`; pentest de
    /// 15/12/2026, D11): antes o detalhe lia o mapa direto, sem a hora.
    private var shown: (quote: Quote, staleSince: Date?)? { holding.canBePriced ? portfolio.displayedQuote(asset) : nil }
    private var quote: Quote? { shown?.quote }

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
                        Text(verbatim: asset.name + (TokenSafety.bridgeName(asset).map { " · " + $0 } ?? ""))
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(2)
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
                    PrimaryButton(title: String(localized: "Trocar \(asset.symbol)")) { router.openTrade(asset, sell: true) }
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
        var line = String(localized: "\(Fmt.fiat(value, session.currency)) pelo preço do contrato, \(Fmt.price(quote.price, session.currency)) cada.")
        // O preco e o ultimo conhecido, de mais de 20 minutos: de quando ele e, com o texto do aviso da Carteira.
        if let since = shown?.staleSince { line += " " + String(localized: "Mostrando os preços de \(Fmt.stamp(since)).") }
        // O que so chegou: o preco vem de uma fonte so e nao entra no total (C1).
        return portfolio.countsInTotal(asset) ? line : "≈ " + line + " " + String(localized: "Estimativa de uma fonte só, fora do saldo total.")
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
            // Solto na pagina, como a leitura logo abaixo: sem fundo nem contorno (pedido do dono, 13/12/2026).
            .frame(maxWidth: .infinity, alignment: .leading)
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
    /// O que vai dentro do cartao, no fim (a caixa de aceite da troca).
    @ViewBuilder var footer: (ContractReadingCard) -> Footer
    @State private var card: ContractReadingCard?
    @State private var attempt = 0
    /// O "Ler de novo" tocado e a leitura nova correndo: o cartao do erro fica, com a seta girando no botao desligado, ate a
    /// resposta (pedido do dono, 14/12/2026). Com Reduzir movimento, sem giro: o cartao vai para o "lendo" de sempre.
    @State private var retrying = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if fixed != nil || ContractReading.shows(asset) {
            let shown = fixed ?? card ?? ContractReading.reading(asset)
            ContractReadingCardView(card: shown, retrying: retrying, onRetry: {
                guard !retrying else { return }
                retrying = true
                attempt += 1
            }) { footer(shown) }
                .task(id: "\(asset.id)#\(attempt)") { await load() }
        }
    }

    private func load() async {
        #if DEBUG
        // `-leitura <estado>`: a tela de verdade com um cartao fixo, para a conferencia visual.
        if fixed == nil, let demo = DemoContractReading.override {
            retrying = false
            card = demo
            onCard?(demo)
            return
        }
        #endif
        if let fixed {
            retrying = false
            onCard?(fixed)
            return
        }
        let start = ContractReading.reading(asset)
        // Quem esta em volta (adicionar moeda, revisao da troca) sabe ja que a leitura recomecou; so o desenho do erro fica.
        let keepsFailed = retrying && !reduceMotion && card?.phase == .failed
        if !keepsFailed {
            retrying = false
            card = start
        }
        onCard?(start)
        let read = await ContractReading.read(asset, flaggedBySource: flaggedBySource, purchase: purchase)
        guard !Task.isCancelled else { return }
        retrying = false
        guard let read else {
            // Sem resposta nova: como antes, o "lendo".
            if keepsFailed { card = start }
            return
        }
        card = read
        onCard?(read)
    }
}

extension ContractReadingSection where Footer == EmptyView {
    init(asset: Asset, flaggedBySource: Bool = false, purchase: BigUInt? = nil, onCard: ((ContractReadingCard) -> Void)? = nil,
         fixed: ContractReadingCard? = nil) {
        self.init(asset: asset, flaggedBySource: flaggedBySource, purchase: purchase, onCard: onCard, fixed: fixed) { _ in EmptyView() }
    }
}

/// A leitura do contrato, solta na pagina: sem fundo, sem contorno e sem painel dentro (pedido do dono, 13/12/2026, que ja
/// tinha pedido tirar o fundo). O grupo vem do espaco e da letra: o rotulo pequeno, o veredito com a marca do nivel na frente
/// e, pendurados na coluna da marca, a explicacao, os achados e o teste de compra e venda. A cor so na marca, no traco de
/// cada achado e no titulo do risco alto. Um desenho so em todas as telas (detalhe do token, revisao da troca, destino do
/// envio, adicionar moeda).
struct ContractReadingCardView<Footer: View>: View {
    let card: ContractReadingCard
    /// O "Ler de novo" tocado, com a leitura nova correndo: o botao gira e fica desligado.
    var retrying = false
    var onRetry: (() -> Void)? = nil
    @ViewBuilder var footer: Footer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A coluna da marca (20) mais o vao (`Space.xs`): o texto abaixo do veredito comeca aqui.
    static var textInset: CGFloat { LevelMark.width + Space.xs }

    /// O nivel informativo lido ("Para saber", e o neutro sem sinal): sem o "i" na frente, o texto alinhado com o rotulo, sem
    /// o vao da coluna da marca (pedido do dono, 16/12/2026; nesta tela so a previa do adicionar moeda tinha mudado, 17/12/2026).
    /// Atencao, risco alto, o verde, o erro e o lendo seguem com a marca.
    private var bare: Bool { LevelMark.hidden(card) }
    private var inset: CGFloat { bare ? 0 : Self.textInset }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(card.heading).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                    if !bare { LevelMark(card: card) }
                    Text(card.title).typeStyle(.heading).foregroundStyle(card.tone == .high ? Palette.down : Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if card.phase == .reading, !card.spinsInMark {
                        ProgressView().controlSize(.small).tint(Palette.inkSoft).frame(width: 16, height: 16)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            if let message = card.message {
                Text(message).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, inset).padding(.top, Space.xs)
            }
            if let note = card.note {
                Text(note).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, inset).padding(.top, card.message == nil ? Space.xs : Space.xxs)
            }
            if card.showsSkeleton {
                VStack(alignment: .leading, spacing: Space.sm) {
                    SkeletonBar(width: 200, height: 10)
                    SkeletonBar(width: 140, height: 10)
                }
                .padding(.leading, inset).padding(.top, Space.md)
                .accessibilityHidden(true)
            }
            if !card.lines.isEmpty {
                VStack(alignment: .leading, spacing: Space.sm) {
                    ForEach(Array(card.lines.enumerated()), id: \.offset) { _, line in FindingRow(line: line, column: !bare) }
                }
                .padding(.top, Space.md)
            }
            if let test = card.saleTest {
                SaleTestPanel(test: test).padding(.leading, inset).padding(.top, Space.lg)
            }
            if let retry = card.retryTitle, let onRetry {
                ReadAgainButton(title: retry, reading: retrying, action: onRetry)
                    .padding(.leading, inset).padding(.top, Space.sm)
            }
            footer
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? Motion.fade : Motion.crossfade, value: card)
        .accessibilityIdentifier("leitura-contrato")
    }
}

extension ContractReadingCardView where Footer == EmptyView {
    init(card: ContractReadingCard, retrying: Bool = false, onRetry: (() -> Void)? = nil) {
        self.init(card: card, retrying: retrying, onRetry: onRetry) { EmptyView() }
    }
}

/// O "Ler de novo" do cartao que nao leu (pedido do dono, 14/12/2026): uma acao pequena do proprio cartao, nao um botao de
/// pagina. Capsula do tamanho do texto (36 pt, 14 pt dos lados), na coluna do texto do veredito, com o fundo `rail` e sem
/// contorno, a seta circular na frente do rotulo em `note` semibold, na cor da tinta. Lendo de novo: a seta gira (parada
/// com Reduzir movimento) e o botao fica desligado. O toque vale 44 pt de altura, mais que o desenho.
struct ReadAgainButton: View {
    let title: String
    var reading = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                SpinningSymbol(systemName: "arrow.clockwise", spinning: reading)
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 14, height: 14)
                Text(title).typeStyle(.note).fontWeight(.semibold)
            }
            .foregroundStyle(reading ? Palette.inkSoft : Palette.ink)
            .padding(.horizontal, 14)
            .frame(height: 36)
        }
        .buttonStyle(ReadAgainStyle())
        .disabled(reading)
        .frame(minHeight: Height.touch)
        .contentShape(Rectangle())
        .accessibilityValue(reading ? String(localized: "Lendo o contrato") : "")
        .accessibilityIdentifier("ler-de-novo")
    }
}

private struct ReadAgainStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Capsule(style: .continuous).fill(configuration.isPressed ? Palette.control : Palette.rail))
            .animation(Motion.press, value: configuration.isPressed)
    }
}

/// A marca do nivel, na frente do veredito e na linha dele: risco alto, octogono; atencao, triangulo; neutro lido, nenhuma
/// (`hidden`, pedido do dono, 16/12/2026: o "i" saiu); nenhum sinal de risco com a venda testada (`clear`, pedido do dono, 14/12/2026), o check verde; erro, "?"; lendo,
/// o indicador girando. O glifo solto, sem fundo, na cor do nivel; a coluna de 20 pt e a mesma do traco de cada achado.
struct LevelMark: View {
    let card: ContractReadingCard
    static let width: CGFloat = 20

    /// O cartao neutro ja lido vai sem marca: so o texto, alinhado com o rotulo.
    static func hidden(_ card: ContractReadingCard) -> Bool { card.phase == .done && card.tone == .neutral }

    var body: some View {
        Group {
            if card.spinsInMark {
                ProgressView().controlSize(.mini).tint(Palette.inkSoft)
            } else {
                Image(systemName: glyph).font(.system(size: 17, weight: .semibold)).foregroundStyle(Self.ink(card.tone))
            }
        }
        .frame(width: Self.width, height: Self.width)
        // O meio da marca na altura do meio das maiusculas do veredito (20 pt).
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 7 }
        .accessibilityHidden(true)
    }

    private var glyph: String {
        if card.phase == .failed { return "questionmark" }
        switch card.tone {
        case .high: return "exclamationmark.octagon.fill"
        case .caution: return "exclamationmark.triangle.fill"
        // Neutro so aparece lendo (o indicador) ou no erro ("?"): o lido vai sem marca (`hidden`).
        case .neutral: return "circle.dotted"
        case .clear: return "checkmark.circle.fill"
        }
    }

    static func ink(_ tone: ContractReadingCard.Tone) -> Color {
        switch tone {
        case .high: return Palette.down
        case .caution: return Palette.caution
        case .neutral: return Palette.inkSoft
        case .clear: return Palette.success
        }
    }
}

/// Um achado: um traco curto de 6 x 1,5 pt na coluna da marca, na cor do nivel, na altura do meio das minusculas da
/// primeira linha, e o texto alinhado com o veredito, com o peso e o brilho do nivel (grave em semibold, informacao em
/// cinza). Sem icone. O traco e desenhado, fora do que o leitor de tela diz.
struct FindingRow: View {
    let line: ContractReadingCard.Line
    /// O traco na coluna da marca. No cartao neutro, sem marca, o achado fica alinhado com o rotulo, sem a coluna.
    var column = true

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
            if column {
                Capsule().fill(dash).frame(width: 6, height: 1.5)
                    .frame(width: LevelMark.width)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
            }
            Text(line.text).typeStyle(.body)
                .fontWeight(line.tone == .high ? .semibold : .regular)
                .foregroundStyle(line.tone == .neutral || line.tone == .clear ? Palette.inkSoft : Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(line.spoken)
    }

    private var dash: Color {
        switch line.tone {
        case .high: return Palette.down
        case .caution: return Palette.caution
        // `clear` e so do cartao, nunca de um achado; aqui, como o neutro.
        case .neutral, .clear: return Palette.inkMuted
        }
    }
}

/// O teste de compra e venda que rodou (venda nao testada nao aparece, pedido do dono de 14/12/2026), sem painel: o titulo
/// em peso de linha, as linhas de rotulo e valor sem cor nem peso (0% igual a 2,5%) e a ressalva, que abre em semibold.
/// Alinhado com o texto do veredito.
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
        .frame(maxWidth: .infinity, alignment: .leading)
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
