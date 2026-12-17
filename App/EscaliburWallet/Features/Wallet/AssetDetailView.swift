import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import SwiftUI

/// "De qual rede?": a moeda que a carteira tem em mais de uma rede, antes de enviar, trocar ou receber. Uma linha por rede,
/// com a logo da rede, o nome e o que ha disponivel nela. A escolha fecha a folha, e a acao abre depois (o mesmo desenho do
/// `EscolhaDaRede` do Android).
struct NetworkChoiceSheet: View {
    enum Purpose: String, Identifiable {
        case send, trade, receive
        var id: String { rawValue }
    }

    struct Option: Identifiable {
        let asset: Asset
        /// O disponivel nesta rede; nil sem saldo (so no Receber).
        let amount: BigUInt?
        var id: String { asset.id }
    }

    let purpose: Purpose
    let symbol: String
    let options: [Option]
    var hidden = false
    let onPick: (Asset) -> Void
    @Environment(\.dismiss) private var dismiss

    private var title: String {
        switch purpose {
        case .send: return String(localized: "De qual rede enviar?")
        case .trade: return String(localized: "De qual rede trocar?")
        case .receive: return String(localized: "Em qual rede receber?")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: title) { dismiss() }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(options) { option in
                        if let chain = option.asset.chain {
                            Button {
                                onPick(option.asset)
                                dismiss()
                            } label: {
                                HStack(spacing: Space.sm) {
                                    NetworkBadge(chain: chain, size: 40, ring: .clear)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: chain.name).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                                        if let amount = option.amount {
                                            Text(verbatim: hidden ? Redaction.short : Fmt.crypto(amount, decimals: option.asset.decimals, symbol: option.asset.symbol))
                                                .typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1).minimumScaleFactor(0.6)
                                        }
                                    }
                                    Spacer(minLength: Space.sm)
                                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                                }
                                .padding(.horizontal, Space.gutter)
                                .frame(minHeight: Height.row)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(RowStyle())
                            .accessibilityIdentifier("rede-\(chain.id)")
                        }
                    }
                }
                .padding(.vertical, Space.xs)
            }
        }
        .background(Palette.void.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationBackground(Palette.void)
        .presentationCornerRadius(Radius.sheet)
    }
}

/// P3: detalhe de um ativo da carteira, numa rolagem so. A posicao e o numero
/// grande; o preco, com o grafico, vem logo abaixo.
struct AssetDetailView: View {
    @Environment(AppSession.self) private var session
    @Environment(Router.self) private var router
    @Environment(ToastCenter.self) private var toasts
    @Environment(Portfolio.self) private var portfolio
    @Environment(\.dismiss) private var dismiss
    let row: PortfolioRow

    @State private var removing = false
    /// A moeda esta em mais de uma rede: a pergunta "de qual rede?" antes de enviar, trocar ou receber. Antes os tres iam
    /// sempre para a primeira rede da linha, e o dono nao tinha como enviar o USDC da outra (pedido do dono, 07/12/2026).
    @State private var choosing: NetworkChoiceSheet.Purpose?
    /// A rede escolhida na folha: a acao acontece depois que ela fecha.
    @State private var picked: (purpose: NetworkChoiceSheet.Purpose, asset: Asset)?
    /// O Receber aberto, com a moeda da rede escolhida. A folha nasce do proprio valor (`sheet(item:)`): com um booleano ao
    /// lado, a primeira apresentacao podia ler a moeda de antes e abrir na primeira rede da linha (08/12/2026).
    @State private var receiveTarget: ReceiveTarget?

    private struct ReceiveTarget: Identifiable {
        let id = UUID()
        let asset: Asset?
    }

    /// A linha de agora (o saldo pode ter mudado desde que a tela abriu).
    private var current: PortfolioRow { portfolio.allRows.first { $0.id == row.id } ?? row }
    /// As redes em que a moeda tem saldo.
    /// Sem as posicoes nao lidas agora (pentest de 15/12/2026, D12): o ultimo saldo conhecido so aparece, nao vai para o envio,
    /// a troca nem a ponte.
    private var funded: [Holding] { current.positions.filter { !$0.amount.isZero && !current.notReadNow.contains($0.asset.id) } }
    private var tradable: [Holding] { funded.filter { TradeAccess.allows($0.asset) } }

    /// Todas as redes em que a carteira recebe esta moeda, com saldo ou nao: as da linha primeiro, depois as outras redes da
    /// lista conferida com a mesma moeda. Moeda custom e reconhecida: so as da linha.
    private var receivable: [Asset] {
        var out = current.positions.map(\.asset)
        if let id = current.coingeckoID, let wallet = session.selectedWallet {
            let off = session.metadata.settings.disabledChainIDs
            let listed = Chain.all.filter { $0.coingeckoID == id }.map(Asset.native) + TokenRegistry.tokens.filter { $0.coingeckoID == id }
            for asset in listed where !out.contains(where: { $0.id == asset.id }) {
                guard let chain = asset.chain, wallet.account(chain) != nil, !off.contains(chain.id) else { continue }
                out.append(asset)
            }
        }
        return out
    }

    private func send() {
        if funded.count > 1 { choosing = .send } else { router.present(.send(funded.first?.asset ?? row.positions.first?.asset)) }
    }

    private func trade() {
        if tradable.count > 1 { choosing = .trade } else if let asset = tradable.first?.asset ?? row.positions.first?.asset { openTrade(asset) }
    }

    private func receive() {
        let assets = receivable
        if assets.count > 1 { choosing = .receive } else { openReceive(assets.first ?? row.positions.first?.asset) }
    }

    private func openTrade(_ asset: Asset) {
        router.openTrade(asset, sell: true)
    }

    private func openReceive(_ asset: Asset?) {
        receiveTarget = ReceiveTarget(asset: asset)
    }

    private func options(_ purpose: NetworkChoiceSheet.Purpose) -> [NetworkChoiceSheet.Option] {
        switch purpose {
        case .send: return funded.map { .init(asset: $0.asset, amount: portfolio.available($0)) }
        case .trade: return tradable.map { .init(asset: $0.asset, amount: portfolio.available($0)) }
        case .receive:
            return receivable.map { asset in .init(asset: asset, amount: funded.first { $0.asset.id == asset.id }.map(portfolio.available)) }
        }
    }

    private func act() {
        guard let picked else { return }
        self.picked = nil
        switch picked.purpose {
        case .send: router.present(.send(picked.asset))
        case .trade: openTrade(picked.asset)
        case .receive: openReceive(picked.asset)
        }
    }

    private var primaryChain: Chain? { row.positions.first?.asset.chain }
    /// Moeda custom nao entra na troca: a lista de pares e a sanidade de preco sao da
    /// lista conferida.
    private var canTrade: Bool { !row.positions.isEmpty && row.positions.allSatisfy { TradeAccess.allows($0.asset) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                position.padding(.horizontal, Space.gutter)
                if row.isCustom, let asset = row.positions.first?.asset {
                    // Moeda custom: o dono conferiu e adicionou o contrato; o grafico vem dele
                    // (CoinGecko ou, sem listagem, a pool de DEX).
                    MarketChartSection(
                        coingeckoID: nil, symbol: row.symbol, name: row.name, livePrice: row.price, liveChange: row.change24h,
                        isStable: false, priceAsFigure: false, contractAsset: asset, walletContext: true
                    )
                    .padding(.top, Space.lg)
                    customDetails(asset).padding(.horizontal, Space.gutter).padding(.top, Space.lg)
                } else if let identity = row.recognized {
                    // Reconhecida pelo CoinGecko: o grafico de la, o aviso de que nao e da
                    // lista conferida e o contrato inteiro de cada rede.
                    MarketChartSection(
                        coingeckoID: identity.coingeckoID, symbol: row.symbol, name: row.name,
                        livePrice: row.price, liveChange: row.change24h, isStable: false, priceAsFigure: false, walletContext: true
                    )
                    .padding(.top, Space.lg)
                    recognizedDetails.padding(.horizontal, Space.gutter).padding(.top, Space.lg)
                } else {
                    // Fora da lista e sem reconhecimento (um token com aviso do CoinGecko,
                    // por exemplo): o grafico vem pelo contrato, so se ele ja tem preco.
                    // Token suspeito nunca tem preco, entao nunca ganha grafico.
                    let byContract = row.coingeckoID == nil && row.price != nil ? row.positions.first?.asset : nil
                    MarketChartSection(
                        coingeckoID: row.coingeckoID, symbol: row.symbol, name: row.name,
                        livePrice: row.price, liveChange: row.change24h, isStable: row.isStablecoin, priceAsFigure: false,
                        contractAsset: byContract,
                        dexFallback: row.coingeckoID != nil ? row.positions.first(where: { if case .token = $0.asset.kind { return true }; return false })?.asset : nil,
                        walletContext: true
                    )
                    .padding(.top, Space.lg)
                    if let byContract { ContractNoticeBanner(asset: byContract).padding(.horizontal, Space.gutter).padding(.top, Space.lg) }
                    if row.positions.count > 1 { networks.padding(.top, Space.xl) }
                    contract.padding(.top, Space.lg)
                    // A leitura do contrato que a linha acima mostra (o da primeira rede).
                    if let asset = row.positions.first?.asset {
                        ContractReadingSection(asset: asset).padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                    }
                }
                AssetActivitySection(row: row).padding(.top, Space.xl)
            }
            .padding(.top, Space.sm)
            .padding(.bottom, Space.xl)
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 6) {
                    CoinLogo(coingeckoID: row.logoID, symbol: row.symbol, size: 20, unverified: row.origin != nil,
                             logoAsset: row.contractLogoAsset)
                    Text(verbatim: row.name).typeStyle(.action).foregroundStyle(Palette.ink)
                    if row.isCustom { TokenBadge(.custom) }
                    if row.imitatesKnown { TokenBadge(.suspicious) }
                }
            }
            ToolbarItem(placement: .topBarTrailing) { FavoriteButton(coingeckoID: row.coingeckoID) }
        }
        .safeAreaInset(edge: .bottom) {
            // A fria envia e recebe como a quente (o aparelho assina); so a de observar nao.
            if session.selectedWallet?.isObserveOnly != true {
                ActionFooter {
                    HStack(spacing: Space.sm) {
                        SecondaryButton(title: String(localized: "Enviar"), height: Height.primary) { send() }
                        SecondaryButton(title: String(localized: "Receber"), height: Height.primary) { receive() }
                        if canTrade {
                            PrimaryButton(title: String(localized: "Trocar")) { trade() }
                        }
                    }
                }
            }
        }
        .sheet(item: $receiveTarget) { target in ReceiveSheet(preselected: target.asset ?? row.positions.first?.asset) }
        .sheet(item: $choosing, onDismiss: act) { purpose in
            NetworkChoiceSheet(purpose: purpose, symbol: row.symbol, options: options(purpose), hidden: session.metadata.settings.hideBalances) { asset in
                picked = (purpose, asset)
            }
        }
        .whiteAlert("Remover \(row.symbol)?", isPresented: $removing) {
            Button("Cancelar", role: .cancel) {}
            Button("Remover", role: .destructive) { removeCustom() }
        } message: {
            Text("A moeda some da Carteira, de Receber e de Enviar. O saldo continua na rede, e você pode adicionar de novo.")
        }
    }

    /// Moeda custom: preco so por contrato, o contrato inteiro, o aviso e remover.
    private func customDetails(_ asset: Asset) -> some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Text(customPriceLine(asset)).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            // Recolhido numa linha; o porque abre num toque (pedido do dono, 17/10/2026).
            ExpandableCaution(title: String(localized: "Moeda custom, não verificada"), message: TokenReasonText.anyoneCanCreate,
                              identifier: "aviso-moeda-custom")
            // O aviso de quando ela foi adicionada, que nao some depois de salva (C3).
            if TokenSafety.imitates(asset) {
                Banner(kind: .caution, title: String(localized: "Suspeito"), message: TokenReasonText.text(.imitation))
            }
            // Primeiro o contrato, depois o que ele faz, colados.
            VStack(alignment: .leading, spacing: Space.sm) {
                ContractPanel(asset: asset)
                ContractReadingSection(asset: asset)
            }
            if let chain = asset.chain, let reason = CustomToken.sendUnavailableReason(chain) {
                Banner(kind: .neutral, title: String(localized: "Envio indisponível nesta rede"), message: reason)
            }
            TertiaryButton(title: String(localized: "Remover moeda custom")) { removing = true }
                .accessibilityIdentifier("remover-moeda-custom")
        }
    }

    /// Moeda reconhecida: listada no CoinGecko com o contrato exato, fora da lista
    /// conferida. Mostra de onde vem o nome e o contrato inteiro de cada rede.
    private var recognizedDetails: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Banner(kind: .neutral, title: String(localized: "Listada no CoinGecko, não conferida pela Escalibur"),
                   message: String(localized: "O nome, o símbolo e a logo vêm do CoinGecko, que lista este contrato. A troca fica só para as moedas da lista conferida. Ao enviar, confira o contrato inteiro."))
            ForEach(row.positions, id: \.asset.id) { holding in
                VStack(alignment: .leading, spacing: Space.sm) {
                    ContractPanel(asset: holding.asset)
                    ContractReadingSection(asset: holding.asset)
                }
            }
        }
    }

    private func customPriceLine(_ asset: Asset) -> String {
        guard let price = row.price else { return String(localized: "Sem preço confiável por contrato. Fica fora do saldo total.") }
        return String(localized: "Preço por contrato: \(Fmt.price(price, session.currency)) cada.")
    }

    private func removeCustom() {
        let ids = Set(row.positions.map(\.asset.id))
        session.metadata.customAssets = session.metadata.customTokens.filter { !ids.contains($0.id) }
        try? session.persist()
        portfolio.customChanged(session.selectedWallet, session: session)
        Task { await portfolio.refresh(session.selectedWallet, session: session) }
        dismiss()
    }

    private var position: some View {
        let hidden = session.metadata.settings.hideBalances
        // A linha de quando a tela abriu nao muda: o valor vem da carteira de agora, para a
        // cotacao que chega depois aparecer aqui tambem.
        let row = portfolio.allRows.first { $0.id == self.row.id } ?? self.row
        return VStack(alignment: .leading, spacing: Space.xxs) {
            Text("Sua posição").typeStyle(.note).foregroundStyle(Palette.inkSoft)
            if !hidden, row.fiatValue == nil, portfolio.awaitingPrice(row) {
                ShimmerBar(width: 150, height: 26).padding(.vertical, 4)
            } else {
                let estimate = row.outsideTotal && !hidden && row.fiatValue != nil
                Text(hidden ? Redaction.fiat : (row.fiatValue.map { (estimate ? "≈ " : "") + Fmt.fiat($0, session.currency) } ?? String(localized: "sem preço")))
                    .typeStyle(.figure).foregroundStyle(estimate ? Palette.inkSoft : Palette.ink)
                    .contentTransition(.numericText())
            }
            Text(hidden ? Redaction.short : Fmt.crypto(row.totalAmount, decimals: row.decimals, symbol: row.symbol, style: .full))
                .typeStyle(.note).foregroundStyle(Palette.inkSoft)
            // Token que chegou sozinho: o preco vem de uma fonte so e o valor nao entra no total (C1).
            if row.outsideTotal, row.fiatValue != nil, row.notReadSince.isEmpty {
                Text("Estimativa de uma fonte só, fora do saldo total.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // O saldo de uma rede nao foi lido agora: o valor e o da ultima leitura (pentest de 15/12/2026, D12).
            ForEach(row.positions.filter { row.notReadNow.contains($0.asset.id) }.compactMap(\.asset.chain), id: \.id) { chain in
                Text(chain.id == "xrpl" ? String(localized: "Não foi possível ler o saldo no \(chain.name). Os outros estão em dia.")
                     : String(localized: "Não foi possível ler o saldo na \(chain.name). Os outros estão em dia."))
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
            // Pentest de 15/12/2026, L1: sem leitura de verdade ha mais de 6 horas, o saldo sai do total e diz de quando e.
            ForEach(row.positions.filter { row.notReadSince[$0.asset.id] != nil }, id: \.asset.id) { holding in
                let since = (row.notReadSince[holding.asset.id] ?? Date()).formatted(date: .abbreviated, time: .shortened)
                Text("Não lido desde \(since). Fora do saldo total até a próxima leitura.")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var networks: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Por rede").typeStyle(.heading).foregroundStyle(Palette.ink)
            ForEach(row.positions, id: \.asset.id) { holding in
                HStack(spacing: Space.xs) {
                    if let chain = holding.asset.chain { NetworkBadge(chain: chain, size: 20, ring: Palette.void) }
                    Text(holding.asset.chain?.name ?? "").typeStyle(.body).foregroundStyle(Palette.ink)
                    Spacer()
                    Text(Fmt.crypto(holding.amount, decimals: holding.asset.decimals, symbol: holding.asset.symbol, style: .full))
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                }
                .frame(height: 36)
                // Nao lido agora: apagado (pentest de 15/12/2026, D12).
                .opacity(row.notReadNow.contains(holding.asset.id) ? 0.45 : 1)
            }
        }
        .padding(.horizontal, Space.gutter)
    }

    @ViewBuilder
    private var contract: some View {
        if let asset = row.positions.first?.asset, case .token(let address) = asset.kind, let chain = asset.chain {
            HStack(spacing: Space.xs) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(chain.id == "xrpl" ? "Contrato no \(chain.name)" : "Contrato na \(chain.name)").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                    Text(verbatim: Fmt.address(address, chain: chain)).typeStyle(.monoSmall).foregroundStyle(Palette.inkSoft)
                }
                Spacer()
                Button {
                    Pasteboard.copyAddress(address)
                    toasts.show(String(localized: "Contrato copiado."))
                } label: {
                    Image(systemName: "doc.on.doc").font(.system(size: 15)).foregroundStyle(Palette.inkSoft)
                        .frame(width: Height.touch, height: Height.touch)
                }
                .accessibilityLabel("Copiar contrato")
                if let url = chain.explorerURL(address: address) {
                    Link(destination: url) {
                        Image(systemName: "arrow.up.right").font(.system(size: 15)).foregroundStyle(Palette.inkSoft)
                            .frame(width: Height.touch, height: Height.touch)
                    }
                    .accessibilityLabel("Ver no \(chain.explorerName)")
                }
            }
            .padding(.horizontal, Space.gutter)
        }
    }
}

/// Preco com grafico e periodos. Usado no detalhe do ativo e no Mercado. O preco
/// atualiza sozinho a cada 15 segundos e pisca verde ou vermelho quando muda; o
/// dedo no grafico troca o preco pelo do ponto tocado.
struct MarketChartSection: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    let coingeckoID: String?
    let symbol: String
    let name: String
    let livePrice: Double?
    let liveChange: Double?
    var isStable = false
    var priceAsFigure = true
    /// A linha de 7 dias, hora a hora, que a lista do Mercado ja trouxe: desenha o
    /// grafico na hora, enquanto o detalhado chega.
    var seed: [Double] = []
    /// Sem id: o grafico pelo contrato deste token (`MarketService.contractChartSnapshot`).
    var contractAsset: Asset? = nil
    /// Token da lista com id: se o CoinGecko e a OKX nao responderem, o grafico vem da pool
    /// de DEX do contrato. Sem isso, o BNB Frog ficava "sem historico" sempre que o
    /// CoinGecko sem chave recusava (visto no app de verdade, 17/10/2026).
    var dexFallback: Asset? = nil
    /// Aberto pelo saldo de uma carteira (e nao pelo Mercado): com a fria escolhida, a moeda nao vira a dos widgets, que
    /// ficam fora da sessao dela (decisao do dono, 29/11/2026).
    var walletContext = false
    /// Tocar no preco mostra a outra moeda (real e dolar), com o grafico junto.
    @State private var alternate = false
    /// Tocou no preco antes de chegar a cotacao do bitcoin nas duas moedas: a troca fica pedida, o preco fica apagado, e
    /// ela acontece quando a cotacao chegar. Outro toque desiste. Antes o toque se perdia sem sinal nenhum (c-112).
    @State private var wantsAlternate = false

    @State private var range: ChartRange = .day
    @State private var points: [PricePoint] = []
    @State private var loading = false
    /// A ultima resposta veio sem historico: trocando de periodo, a tela fica no "sem
    /// historico" e so mostra o carregando se a resposta demorar. Antes o carregando
    /// piscava meio segundo a cada toque (visto pelo dono, 16/10/2026).
    @State private var emptyAnswer = false
    @State private var selection: PricePoint?
    @State private var failed = false
    /// Pelo contrato: de onde veio o grafico (CoinGecko, ou a pool de DEX), ou que nenhuma
    /// das duas fontes tem o token.
    @State private var tokenSource: TokenChartSource?

    enum TokenChartSource: Equatable {
        case coingecko
        case dex(DexPool)
        case none
    }
    @State private var price: Double?
    @State private var change: Double?
    @State private var tick: Color = Palette.ink
    /// O preco nao chegou em `MarketService.pagePatience`: no lugar da barra que brilha, "Sem preco" ou "Nao deu para
    /// carregar" com Tentar de novo. A barra nunca fica para sempre (relato do dono, 28/11/2026: BNB Frog carregando por mais
    /// de um minuto).
    @State private var priceGaveUp = false
    /// Tentar de novo: a leitura recomeca do zero.
    @State private var reloads = 0
    /// Chegou grafico de agora para o periodo escolhido (e nao so o da memoria, a linha da lista ou o ultimo bom).
    @State private var chartFresh = false
    /// Chegou preco de agora desde que a pagina abriu.
    @State private var priceFresh = false
    /// A primeira leitura do grafico terminou (boa ou nao): o preco pede depois dela, e a primeira pintura gasta um pedido
    /// so ao CoinGecko (17/12/2026).
    @State private var chartSettled = false
    /// Passou `MarketService.pagePatience` sem grafico ou preco de agora.
    @State private var patienceOver = false
    /// O preco mostrado veio da pool de DEX (GeckoTerminal), e nao do CoinGecko ou do CoinPaprika.
    @State private var priceFromPool = false
    /// O grafico mostrado veio da pool de DEX.
    @State private var chartFromPool = false
    static let priceWait: Duration = .seconds(MarketService.pagePatience)

    /// O que esta na tela nao e de agora e nada novo chegou a tempo: o grafico (ou o preco) da memoria, a linha da lista ou
    /// o ultimo bom.
    private var waitingForFresh: Bool {
        guard patienceOver, points.count >= 2 || shownPrice != nil else { return false }
        return !chartFresh || (coingeckoID != nil && !priceFresh)
    }

    private var shownPrice: Double? { selection?.price ?? price ?? livePrice ?? points.last?.price }

    private var shownChange: Double? {
        guard let first = displayPoints.first?.price, first > 0 else { return change ?? liveChange }
        if let selection { return (selection.price - first) / first * 100 }
        if range == .day, let current = change ?? liveChange { return current }
        guard let last = displayPoints.last?.price else { return change ?? liveChange }
        return (last - first) / first * 100
    }

    /// A unidade mostrada: a escolhida em Ativos (real, dolar, euro ou bitcoin), ou, ao
    /// tocar no preco, a outra (o dolar, ou o real para quem nao usa real).
    private var displayUnit: Fmt.DisplayUnit {
        alternate ? alternateUnit : session.metadata.settings.displayUnit
    }

    private var alternateUnit: Fmt.DisplayUnit { session.metadata.settings.displayUnit == .brl ? .usd : .brl }

    /// Ha a cotacao do bitcoin para mostrar o preco na outra moeda.
    private var canSwitch: Bool { portfolio.convert(1, to: alternateUnit, base: session.currency) != nil }

    /// Quanto vale 1 da moeda dos precos na unidade mostrada, pela cotacao do bitcoin. Sem
    /// cotacao, nao ha troca.
    private var factor: Double? {
        let unit = displayUnit
        if unit == Fmt.DisplayUnit(session.currency) { return 1 }
        return portfolio.convert(1, to: unit, base: session.currency)
    }

    private var displayPoints: [PricePoint] {
        guard let factor, factor != 1 else { return points }
        return points.map { PricePoint(time: $0.time, price: $0.price * factor) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                // O ponto escolhido no grafico ja vem na moeda mostrada; o preco vivo, nao.
                let live = (price ?? livePrice ?? points.last?.price).flatMap { value in factor.map { value * $0 } }
                let shown = selection?.price ?? live
                if priceAsFigure {
                    Text(shown.map { Fmt.price($0, unit: displayUnit) } ?? " ")
                        .typeStyle(.figure)
                } else {
                    Text(shown.map { Fmt.price($0, unit: displayUnit) } ?? " ")
                        .typeStyle(.row)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if wantsAlternate {
                    withAnimation(Motion.number) { wantsAlternate = false }
                    return
                }
                let next = !alternate
                guard !next || canSwitch else {
                    // Sem a cotacao ainda: a troca fica pedida, e a cotacao e pedida agora.
                    withAnimation(Motion.number) { wantsAlternate = true }
                    Task { await portfolio.ensureReferencePrices(base: session.metadata.settings.currency) }
                    return
                }
                withAnimation(Motion.number) { alternate = next }
            }
            .onChange(of: canSwitch) { _, ready in
                guard ready, wantsAlternate else { return }
                withAnimation(Motion.number) {
                    wantsAlternate = false
                    alternate = true
                }
            }
            .opacity(wantsAlternate ? 0.45 : 1)
            .sensoryFeedback(.selection, trigger: alternate)
            .accessibilityHint(alternateUnit == .brl ? "Toque para ver em reais" : "Toque para ver em dólar")
            .foregroundStyle(selection == nil ? tick : Palette.ink)
            .contentTransition(.numericText(value: shownPrice ?? 0))
            .animation(Motion.number, value: shownPrice)
            .padding(.horizontal, Space.gutter)
            .overlay(alignment: .leading) {
                if shownPrice == nil {
                    if priceGaveUp {
                        priceUnavailable.padding(.leading, Space.gutter)
                    } else {
                        SkeletonBar(width: priceAsFigure ? 160 : 90, height: priceAsFigure ? 32 : 16).padding(.leading, Space.gutter)
                    }
                }
            }

            HStack(spacing: 6) {
                if let change = shownChange {
                    Text(Fmt.percent(change)).typeStyle(.note)
                        .foregroundStyle(change > 0.004 ? Palette.up : (change < -0.004 ? Palette.down : Palette.inkSoft))
                }
                Text(selection.map { Fmt.relative($0.time) } ?? periodLabel)
                    .typeStyle(.note).foregroundStyle(Palette.inkMuted)
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.xxs)
            // A fonte, e nao a idade: o preco ou o grafico na tela vieram de uma pool de DEX (auditoria de 17/12/2026, B-L1).
            if priceFromPool || chartFromPool {
                Text("Preço de pool de DEX").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .padding(.horizontal, Space.gutter)
                    .padding(.top, Space.xxs)
                    .accessibilityIdentifier("preco-de-pool")
            }

            // Sem nada para mostrar, a linha fantasma pulsa enquanto o app tenta (nunca "sem historico" por uma falha).
            PriceChart(points: displayPoints, loading: loading && points.count < 2, isStable: isStable, selection: $selection, unit: displayUnit)
                .padding(.top, Space.sm)
            if tokenSource == TokenChartSource.none {
                Text("Sem gráfico: o CoinGecko não lista este contrato e o GeckoTerminal não tem pool com liquidez para ele.")
                    .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Space.gutter)
            } else if patienceOver && points.count < 2 && !chartFresh {
                // 15 s sem nada: uma linha calma e o Tentar de novo; o app continua tentando sozinho a cada 30 s.
                HStack(spacing: Space.sm) {
                    Text("Não foi possível carregar o gráfico agora.").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(String(localized: "Tentar de novo")) { reloads += 1 }
                        .typeStyle(.action).foregroundStyle(Palette.ink)
                        .accessibilityIdentifier("grafico-tentar-de-novo")
                }
                .padding(.horizontal, Space.gutter)
                .fadesIn()
            } else if waitingForFresh {
                // O ultimo bom continua na tela, sem a idade (o dono tirou as idades dos precos), mas nunca passa por de agora.
                Text("Sem atualização agora. Tentando de novo.").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                    .padding(.horizontal, Space.gutter)
                    .accessibilityIdentifier("grafico-sem-atualizacao")
                    .fadesIn()
            }
            PeriodPicker(range: $range)
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.sm)
            if let note = sourceNote {
                Text(note).typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Space.gutter)
                    .padding(.top, Space.sm)
            }
        }
        // A rede que volta entra na proxima tentativa do recuo (2, 5, 15 s, depois a cada 30 s): o app nao observa a rede
        // por conta propria (tools/verificar.sh, "conexao propria").
        .task(id: "\(range)-\(reloads)") { await load() }
        .task(id: "\(range)-\(reloads)") {
            priceGaveUp = false
            patienceOver = false
            try? await Task.sleep(for: Self.priceWait)
            guard !Task.isCancelled else { return }
            if shownPrice == nil { priceGaveUp = true }
            withAnimation(Motion.fade) { patienceOver = true }
        }
        .task(id: reloads) { await live() }
        .task { await referencePrices() }
    }

    /// Sem a cotacao do bitcoin nas duas moedas, a troca no preco nao tem com que converter, e a leitura da carteira so
    /// pede de novo na proxima atualizacao dela. Com a tela aberta, ela e pedida de novo aqui, espacada (o CoinGecko sem
    /// chave limita por IP): na hora, depois de 5, 15, 30 e 60 s, e dai a cada 60 s, ate chegar.
    private func referencePrices() async {
        var attempt = 0
        while !Task.isCancelled, !canSwitch {
            let delay = Self.referenceRetryDelays[min(attempt, Self.referenceRetryDelays.count - 1)]
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, !canSwitch else { return }
            }
            await portfolio.ensureReferencePrices(base: session.metadata.settings.currency)
            attempt += 1
        }
    }

    /// A primeira depois de 2 s: o preco e o grafico da pagina saem antes (17/12/2026).
    static let referenceRetryDelays: [Double] = [2, 5, 15, 30, 60]

    /// O preco que nao veio, em tempo limitado: a fonte respondeu sem preco, ou nao respondeu.
    @ViewBuilder
    private var priceUnavailable: some View {
        if failed {
            HStack(spacing: Space.sm) {
                Text("Não deu para carregar").typeStyle(.row).foregroundStyle(Palette.inkSoft)
                Button(String(localized: "Tentar de novo")) { reloads += 1 }
                    .typeStyle(.action).foregroundStyle(Palette.ink)
                    .accessibilityIdentifier("preco-tentar-de-novo")
            }
        } else {
            Text("Sem preço").typeStyle(.row).foregroundStyle(Palette.inkSoft)
        }
    }

    private var periodLabel: String {
        switch range {
        case .day: return String(localized: "em 24h")
        case .week: return String(localized: "em 7 dias")
        case .month: return String(localized: "em 30 dias")
        case .year: return String(localized: "em 1 ano")
        // A fonte gratis pode nao ter a historia inteira (o CoinGecko sem chave para em um
        // ano): o rotulo diz desde quando o grafico comeca (17/10/2026).
        case .all:
            guard let first = points.first?.time else { return String(localized: "desde o início") }
            return String(localized: "desde \(first.formatted(.dateTime.month(.abbreviated).year().locale(Fmt.locale)))")
        }
    }

    /// De onde vem o grafico de um token fora da lista, dito embaixo dele.
    private var sourceNote: String? {
        switch tokenSource {
        case .coingecko?:
            return String(localized: "Gráfico do CoinGecko, pelo contrato. O token não está na lista conferida da Escalibur.")
        case .dex(let pool)?:
            let liquidity = "US$\(Fmt.nbsp)\(Fmt.compact(pool.reserveUSD))"
            return String(localized: "Preço da pool \(pool.name) na \(pool.dex), com \(liquidity) de liquidez, pelo GeckoTerminal. É preço de DEX: qualquer um cria uma pool, e por isso ele não entra no saldo total.")
        default:
            return nil
        }
    }

    /// O resultado de uma leitura do grafico.
    private enum ChartOutcome {
        /// O de agora chegou (ou a fonte disse que o periodo nao tem historico).
        case fresh
        /// Nenhuma fonte tem grafico para este token: para de tentar.
        case absent
        /// So o ultimo bom, ou nada: tenta de novo.
        case retry
    }

    /// O grafico do periodo, ate chegar o de agora (17/12/2026, a Volt Inu que nunca carregava). Primeiro pinta o que ja
    /// tem (a linha da lista, ou o ultimo grafico e o ultimo preco desta moeda na memoria do Mercado), sem a idade; depois
    /// pede, e o `MarketService` corre o CoinGecko e a reserva juntos. Sem o de agora, tenta de novo em 2 s, 5 s, 15 s e
    /// dai a cada 30 s enquanto a pagina esta na tela (antes parava depois de 90 s e o grafico ficava vazio).
    private func load() async {
        guard coingeckoID != nil || contractAsset != nil else { return }
        let currency = session.metadata.settings.currency
        chartFresh = false
        await paintLastKnown(currency: currency)
        if points.count < 2 {
            let seeded = Self.seeded(seed, range: range, anchor: price ?? livePrice, currency: currency)
            if seeded.count >= 2 { points = seeded }
        }
        // A ultima resposta veio sem historico e o periodo mudou: o carregando so aparece se a resposta demorar.
        let quiet = emptyAnswer && points.count < 2
        let slow: Task<Void, Never>? = quiet ? Task {
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { loading = true }
        } : nil
        if !quiet { loading = true }
        defer {
            slow?.cancel()
            loading = false
            chartSettled = true
        }
        var failures = 0
        while !Task.isCancelled {
            let outcome: ChartOutcome
            if let coingeckoID { outcome = await loadListed(coingeckoID, currency: currency) } else { outcome = await loadContract(currency: currency) }
            chartSettled = true
            switch outcome {
            case .fresh, .absent:
                emptyAnswer = points.count < 2
                return
            case .retry:
                failures += 1
                try? await Task.sleep(for: .seconds(MarketService.pageRetryDelay(afterFailures: failures)))
            }
        }
    }

    /// O que a memoria do Mercado tem desta moeda: o grafico do dia e o preco, se a tela ainda nao tem nada melhor.
    private func paintLastKnown(currency: String) async {
        let memory: MarketPageMemory.Entry?
        if let coingeckoID {
            memory = await MarketService.shared.lastKnown(id: coingeckoID, currency: currency)
        } else if let contractAsset {
            memory = await MarketService.shared.lastKnown(contract: contractAsset, currency: currency)
        } else {
            memory = nil
        }
        guard let memory else { return }
        if range == .day, points.count < 2, memory.day.count >= 2 { points = memory.day }
        if coingeckoID != nil, price == nil, livePrice == nil, let quote = memory.quote {
            price = quote.price
            change = quote.change24h
        }
    }

    /// Uma leitura do grafico pelo contrato: CoinGecko e GeckoTerminal ao mesmo tempo (`tokenChart`); "nao listado em
    /// nenhum" e resposta, e para.
    private func loadContract(currency: String) async -> ChartOutcome {
        guard let asset = contractAsset else { return .absent }
        do {
            let chart = try await MarketService.shared.tokenChart(asset, currency: currency, range: range)
            guard !Task.isCancelled else { return .retry }
            tokenSource = chart.pool.map { .dex($0) } ?? .coingecko
            chartFromPool = chart.pool != nil
            failed = false
            if chart.snapshot.isStale {
                if !chartFresh { points = chart.snapshot.points }
                return .retry
            }
            points = chart.snapshot.points
            chartFresh = true
            return .fresh
        } catch HTTPClient.Failure.status(404) {
            tokenSource = TokenChartSource.none
            points = []
            chartFresh = true
            return .absent
        } catch {
            failed = true
            return .retry
        }
    }

    /// Uma leitura da moeda com id: o CoinGecko e a reserva (OKX ou a pool de DEX) pelo `MarketService`, e a pool de DEX do
    /// ativo da carteira quando o que voltou e o grafico antigo ou nada.
    private func loadListed(_ coingeckoID: String, currency: String) async -> ChartOutcome {
        do {
            let snapshot = try await MarketService.shared.chartSnapshot(id: coingeckoID, currency: currency, range: range)
            guard !Task.isCancelled else { return .retry }
            failed = false
            if snapshot.isStale {
                if let dexFallback,
                   let chart = try? await MarketService.shared.dexChart(dexFallback, currency: currency, range: range),
                   chart.snapshot.points.count >= 2 {
                    points = chart.snapshot.points
                    chartFromPool = true
                    chartFresh = true
                    return .fresh
                }
                // O ultimo bom fica na tela, sem a idade, e a pagina tenta de novo.
                if !chartFresh, snapshot.points.count >= 2 {
                    points = snapshot.points
                    chartFromPool = snapshot.source == .geckoTerminal
                }
                return .retry
            }
            points = snapshot.points
            chartFromPool = snapshot.source == .geckoTerminal
            chartFresh = true
            // "Tudo" de token: o CoinGecko sem chave so da 365 dias, e o "Tudo" saia igual
            // a "1 ano" (visto no BNB Frog, 17/10/2026). A pool de DEX tem a historia mais
            // longa; se ela comeca antes, vale ela.
            if range == .all, let dexFallback, let first = points.first?.time,
               Date().timeIntervalSince(first) < 380 * 86_400,
               let chart = try? await MarketService.shared.dexChart(dexFallback, currency: currency, range: .all),
               let older = chart.snapshot.points.first?.time, older < first, chart.snapshot.points.count >= 2 {
                points = chart.snapshot.points
                chartFromPool = true
            }
            // A ultima moeda aberta vira a dos widgets, com a linha que acabou de chegar: so a do CoinGecko (a da pool de DEX
            // ou da OKX nao vira o preco do widget, auditoria de 17/12/2026, B-L1).
            if range == .day, snapshot.source == .coingecko, !(walletContext && session.selectedWallet?.isCold == true),
               let fiat = Fmt.Currency(rawValue: currency.uppercased()) {
                WidgetFeed.shared.viewed(coinID: coingeckoID, symbol: symbol, name: name, points: snapshot.points,
                                         price: livePrice, change: liveChange, currency: fiat)
            }
            return .fresh
        } catch {
            if let dexFallback, let chart = try? await MarketService.shared.dexChart(dexFallback, currency: currency, range: range),
               chart.snapshot.points.count >= 2 {
                points = chart.snapshot.points
                chartFromPool = true
                chartFresh = true
                failed = false
                return .fresh
            }
            failed = true
            return .retry
        }
    }

    static let contractRetryDelays: [Double] = [0, 6, 15, 30, 60]

    /// O comeco do grafico com a linha de 7 dias da lista: as ultimas 24 horas para 24h,
    /// a linha toda para 7 dias. Os pontos sao horarios e terminam agora.
    /// A linha do CoinGecko vem sempre em dolar, qualquer que seja a moeda pedida: ela e
    /// ancorada no preco vivo (`anchor`, na moeda do usuario), com a ultima hora igual a ele
    /// e o desenho mantido. E uma conversao por taxa fixa, so pelos segundos ate o grafico de
    /// verdade chegar. Sem ancora, so serve para quem ve em dolar; nos outros, nada, e a tela
    /// fica no carregando.
    static func seeded(_ hourly: [Double], range: ChartRange, anchor: Double?, currency: String) -> [PricePoint] {
        let values: [Double]
        switch range {
        case .day: values = Array(hourly.suffix(25))
        case .week: values = hourly
        default: return []
        }
        let scaled: [Double]
        if let anchor, anchor.isFinite, anchor > 0, let last = values.last, last > 0 {
            let rate = anchor / last
            scaled = values.map { $0 * rate }
        } else if currency.lowercased() == "usd" {
            scaled = values
        } else {
            return []
        }
        let now = Date()
        return scaled.enumerated().map { index, price in
            PricePoint(time: now.addingTimeInterval(-Double(scaled.count - 1 - index) * 3600), price: price)
        }
    }

    /// Preco vivo: a cada 15 s, e pisca a cor da mudanca por 600 ms. O primeiro pedido espera a primeira leitura do grafico
    /// (ate 1,5 s): o grafico do dia ja traz o preco, e a pagina abre com um pedido so ao CoinGecko. Falhou: de novo em 2 s,
    /// 5 s, 15 s e dai a cada 30 s. O preco vem do CoinGecko ou da reserva (o CoinPaprika, ou a pool de DEX para a moeda que
    /// ele nao lista), so para esta tela (`MarketService.pageQuote`).
    private func live() async {
        guard let coingeckoID else { return }
        let started = Date()
        while !chartSettled, Date().timeIntervalSince(started) < MarketService.hedgeDelay, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
        var failures = 0
        while !Task.isCancelled {
            do {
                let page = try await MarketService.shared.pageQuote(id: coingeckoID, currency: session.metadata.settings.currency)
                let quote = page.quote
                guard !Task.isCancelled else { return }
                priceFromPool = page.fromPool
                if let old = price ?? livePrice, quote.price != old {
                    tick = quote.price > old ? Palette.up : Palette.down
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(600))
                        withAnimation(.easeOut(duration: 0.6)) { tick = Palette.ink }
                    }
                }
                price = quote.price
                change = quote.change24h
                priceFresh = true
                failures = 0
                try? await Task.sleep(for: .seconds(15))
            } catch {
                failures += 1
                try? await Task.sleep(for: .seconds(MarketService.pageRetryDelay(afterFailures: failures)))
            }
        }
    }
}

/// O aviso que o CoinGecko poe no token (dono do contrato pode bloquear venda, mudar taxa,
/// cunhar), para o token sem reconhecimento que mostra grafico pelo contrato. O texto vem
/// em ingles, como o CoinGecko publica; o app nao traduz o que nao escreveu.
struct ContractNoticeBanner: View {
    let asset: Asset
    @State private var notice: String?

    var body: some View {
        Group {
            if let notice {
                Banner(kind: .caution, title: String(localized: "O CoinGecko marca este token com um aviso"),
                       message: String(localized: "O aviso, como o CoinGecko publica: \u{201C}\(notice)\u{201D}"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: asset.id) {
            for delay in MarketChartSection.contractRetryDelays {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard !Task.isCancelled else { return }
                // Sem erro, a resposta vale, com ou sem aviso; com erro (limite), de novo.
                if let read = try? await MarketService.shared.contractNotice(asset) {
                    notice = read
                    return
                }
            }
        }
    }
}
