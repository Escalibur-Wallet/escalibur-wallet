import EscaliburChains
import EscaliburCore
import EscaliburEngines
import SwiftUI

/// As ordens limite abertas desta carteira em todas as redes com ordem limite, lidas da
/// rede, ali mesmo na tela da troca, e o cancelamento (auditoria 2, A3). Nao depende da
/// rede escolhida em cima (pedido do dono, 11/10/2026). O cancelamento passa pela mesma
/// revisao, PIN e assinatura de qualquer plano.
///
/// A lista rele a cada 6 segundos enquanto esta na tela: o anel de cada ordem mostra
/// quanto ja foi preenchido. A ordem que some da lista (executou, venceu ou foi
/// cancelada) fica com o resultado final ate a tela fechar.
/// As ordens abertas da carteira, lidas pela secao de Ordens abertas, para o resto da
/// tela de troca: o disponivel de uma ordem nova desconta o que ainda falta vender nas
/// abertas do mesmo ativo, e a ordem com cancelamento enviado aparece como tal ate a CoW
/// parar de lista-la (a transacao de cancelamento leva alguns blocos para confirmar).
@MainActor
@Observable
final class OpenOrdersBook {
    static let shared = OpenOrdersBook()

    private(set) var orders: [OpenOrder] = []
    /// Cancelamento enviado e ainda listado pela CoW: id da ordem e quando foi enviado.
    private(set) var cancelling: [String: Date] = [:]

    /// A transacao do cancelamento na cadeia de cada ordem marcada, e a rede dela: a lista confere o
    /// resultado (terceira passada da auditoria de 03/11/2026).
    private(set) var cancelTransactions: [String: (transaction: String, chain: Chain)] = [:]

    func update(_ orders: [OpenOrder]) {
        self.orders = orders
        let ids = Set(orders.map(\.id))
        cancelling = cancelling.filter { ids.contains($0.key) }
        cancelTransactions = cancelTransactions.filter { ids.contains($0.key) }
    }

    /// Marcar de novo sem a transacao (a tela que abriu a revisao) nao apaga a que ja estava.
    func markCancelling(_ id: String, transaction: String? = nil, chain: Chain? = nil) {
        cancelling[id] = .now
        if let transaction, let chain { cancelTransactions[id] = (transaction, chain) }
    }

    /// O cancelamento falhou na rede: a ordem continua viva e volta a aparecer.
    func unmarkCancelling(_ id: String) {
        cancelling[id] = nil
        cancelTransactions[id] = nil
    }

    /// Le o resultado dos cancelamentos na cadeia ainda marcados: o que falhou desmarca (a ordem volta, com
    /// os avisos de executada e de vencimento, que so saem com o cancelamento confirmado); o confirmado
    /// tira os avisos. Antes, todo cancelamento escondia a ordem e tirava os avisos ja no envio.
    func settleCancellations() async {
        for (id, sent) in cancelTransactions {
            guard let engine = SendEngines.engine(for: sent.chain) else { continue }
            switch await engine.status(sent.transaction, chain: sent.chain) {
            case .confirmed:
                cancelTransactions[id] = nil
                await LimitOrderWatch.shared.forget(id)
            case .failed:
                unmarkCancelling(id)
            case .pending:
                continue
            }
        }
    }

    /// A ultima leitura na cadeia das ordens assinadas guardadas (`SignedOrders`): no maximo a cada
    /// 30 segundos, e nao a cada 6 da lista.
    private var signedCheckedAt: Date?

    func signedCheckDue() -> Bool {
        guard signedCheckedAt.map({ Date().timeIntervalSince($0) >= 30 }) ?? true else { return false }
        signedCheckedAt = .now
        return true
    }

    /// A descoberta da 1inch da sessao da fria, que nao guarda nada no aparelho: as redes de cada carteira ja perguntadas uma vez
    /// ("carteira|rede"). So na memoria; o id da fria muda a cada sessao, e a descoberta volta com ela.
    private var oneInchDiscovered: Set<String> = []

    func discoveredOneInch(_ wallet: UUID, _ chain: Chain) -> Bool { oneInchDiscovered.contains("\(wallet.uuidString)|\(chain.id)") }

    func noteDiscoveredOneInch(_ wallet: UUID, _ chain: Chain) { oneInchDiscovered.insert("\(wallet.uuidString)|\(chain.id)") }

    /// Cancelamento enviado ha menos de 10 minutos. Se a transacao falhar na rede, a
    /// ordem volta a aparecer depois disso: uma ordem viva nunca fica escondida de vez.
    func isCancelling(_ id: String) -> Bool {
        guard let sent = cancelling[id] else { return false }
        return Date().timeIntervalSince(sent) < 600
    }

    /// O que ainda falta vender nas ordens abertas que vendem este ativo (as com
    /// cancelamento enviado contam ate a rede confirmar: ate la elas ainda executam).
    func lockedSell(_ asset: Asset) -> BigUInt {
        let id = asset.id.lowercased()
        return orders.filter { $0.sellAssetID.lowercased() == id && $0.chain.id == asset.chainID }
            .reduce(BigUInt()) { $0 + $1.remainingSell }
    }
}

struct OpenOrdersSection: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    /// Muda quando uma ordem foi criada ou cancelada fora daqui: a lista rele.
    var refresh: Int = 0
    /// Na troca imediata: a secao so aparece quando ha ordem (a troca pela CoW e uma
    /// ordem que pode levar alguns leiloes).
    var hidesWhenEmpty = false

    enum Load { case loading, loaded([OpenOrder]), failed(String) }
    /// Quantas ordens aparecem; "Carregar mais" soma mais 10 (pedido do dono, 18/10/2026).
    @State private var visible = OpenOrdersSection.page
    static let page = 10
    @State private var load: Load = .loading
    /// As que sairam da lista nesta visita, com o andamento final.
    @State private var finished: [FinishedOrder] = []

    struct FinishedOrder: Identifiable {
        let order: OpenOrder
        let progress: OrderProgress
        var id: String { order.id }
    }

    static let pollInterval: Duration = .seconds(6)
    @State private var choosing: OpenOrder?
    @State private var reviewing: TradeReviewFlow.Item?
    /// A folha com os detalhes da ordem tocada (pedido do dono, 17/10/2026).
    @State private var detail: OpenOrder?
    @Environment(Router.self) private var router
    /// Redes que nao responderam na ultima leitura (as outras continuam na lista).
    @State private var unread: [Chain] = []
    /// "Renovar todas": a pergunta de onde, e as revisoes que faltam, uma por ordem (ou par duplo).
    @State private var askingRenewAll = false
    @State private var renewQueue: [TradeReviewFlow.Item] = []

    /// As redes com ordem limite em que a carteira tem conta, ligadas em Ajustes.
    private var chains: [Chain] {
        let disabled = session.metadata.settings.disabledChainIDs
        return TradeEngines.chains.filter { chain in
            !disabled.contains(chain.id) && session.selectedWallet?.account(chain) != nil
                && TradeEngines.engine(for: chain)?.supportsLimitOrders == true
        }
    }

    /// Cancelar e refazer assinam: a carteira com chave, ou a Escalibur Cold (a ordem da CoW na EVM, a oferta do XRP Ledger e
    /// da Stellar).
    private var canSign: Bool { session.selectedWallet?.signs ?? false }

    private var hasRows: Bool {
        if case .loaded(let orders) = load, !shown(orders).isEmpty { return true }
        return !finished.isEmpty
    }

    /// As ordens que aparecem: a com cancelamento enviado sai da lista na hora (pedido do
    /// dono, 14/10/2026), mas continua contando no que esta preso (`OpenOrdersBook`) ate a
    /// CoW parar de lista-la.
    /// Quantas ordens abertas a lista tem agora (sem as com cancelamento enviado). Sem
    /// nenhuma, o titulo fica sem o "(0)".
    private var count: Int? {
        if case .loaded(let orders) = load, !shown(orders).isEmpty { return shown(orders).count }
        return nil
    }

    private func shown(_ orders: [OpenOrder]) -> [OpenOrder] {
        orders.filter { !OpenOrdersBook.shared.isCancelling($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if !hidesWhenEmpty || hasRows {
                // Com quantas estao abertas, entre parenteses (pedido do dono, 18/10/2026).
                HStack(alignment: .firstTextBaseline) {
                    Text(count.map { String(localized: "Ordens abertas (\($0))") } ?? String(localized: "Ordens abertas"))
                        .typeStyle(.heading).foregroundStyle(Palette.ink)
                    Spacer(minLength: Space.sm)
                    if canSign, !renewable.isEmpty {
                        Button { askingRenewAll = true } label: {
                            Text("Renovar todas").typeStyle(.action).foregroundStyle(Palette.ink)
                        }
                        .accessibilityIdentifier("ordens-renovar-todas")
                    }
                }
                content
            }
        }
        .task(id: "\(session.selectedWallet?.id.uuidString ?? "")-\(refresh)") {
            await reload(initial: true)
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard !Task.isCancelled else { return }
                await reload(initial: false)
            }
        }
        // O cancelamento pergunta num popup, no meio da tela (pedido do dono, 17/10/2026).
        .whiteAlert("Cancelar esta ordem?", isPresented: Binding(get: { choosing != nil }, set: { if !$0 { choosing = nil } }),
               presenting: choosing) { order in
            if let via = Self.safest(order.cancellations) {
                Button("Cancelar a ordem", role: .destructive) {
                    reviewing = TradeReviewFlow.Item(kind: .cancel(order, via), chain: order.chain, fiat: nil)
                }
            }
            Button("Manter a ordem", role: .cancel) {}
        } message: { order in
            Text(Self.explanation(Self.safest(order.cancellations)))
        }
        .fullScreenCover(item: $reviewing) { item in
            TradeReviewFlow(item: item) { completed in
                if completed, case .cancel(let order, _) = item.kind {
                    OpenOrdersBook.shared.markCancelling(order.id)
                }
                reviewing = nil
                if completed { Task { await reload() } }
                // Renovar todas: a proxima revisao depois que esta folha sai (uma por cima da outra que sai
                // derruba a segunda). Fechou sem concluir: as que faltam ficam para depois.
                if completed, !renewQueue.isEmpty {
                    let next = renewQueue.removeFirst()
                    Task { try? await Task.sleep(for: .milliseconds(700)); reviewing = next }
                } else if !completed {
                    renewQueue = []
                }
            }
        }
        .confirmationDialog("Renovar todas as ordens", isPresented: $askingRenewAll, titleVisibility: .visible) {
            if renewVenues {
                Button("Só na 1inch") { startRenewAll(.oneInch) }
                Button("Só na CoW") { startRenewAll(.cow) }
                Button("Nas duas") { startRenewAll(.both) }
            } else {
                Button("Renovar na CoW") { startRenewAll(.cow) }
            }
            Button("Agora não", role: .cancel) {}
        } message: {
            Text(renewVenues
                 ? "Cada ordem é cancelada na rede e criada de novo, com o mesmo preço e prazo novo de 30 dias, onde você escolher. Uma revisão por ordem; o cancelamento na rede custa a taxa da rede. Nas duas, cada ordem precisa vender o saldo inteiro do token."
                 : "Cada ordem é cancelada na rede e criada de novo na CoW, com o mesmo preço e prazo novo de 30 dias. Uma revisão por ordem; o cancelamento na rede custa a taxa da rede.")
        }
        .sheet(item: $detail) { order in
            detailSheet(order)
                .presentationDetents([.medium, .large])
                .presentationBackground(Palette.body)
                .presentationCornerRadius(Radius.sheet)
        }
    }

    // MARK: Renovar todas

    /// As ordens que o "Renovar todas" refaz: as da EVM (CoW e 1inch) da carteira que assina. Um par duplo
    /// conta uma vez, pela da CoW: cancelar a da CoW na rede derruba a da 1inch pela condicao da propria
    /// rede. A vencida pela irma nao se renova (so se cancela).
    private var renewable: [OpenOrder] {
        guard case .loaded(let all) = load else { return [] }
        let orders = shown(all)
        let cowIDs = Set(orders.filter { $0.venue == .cow }.map(\.id))
        return orders.filter { order in
            guard order.chain.family == .evm, !order.lostToSibling, order.sources > 0,
                  order.cancellations.contains(.onchain) else { return false }
            if order.venue == .oneInch, let sibling = order.siblingID, cowIDs.contains(sibling) { return false }
            return true
        }
    }

    /// A escolha do livro: nas redes da 1inch (a Cold assina a da 1inch pelo lote).
    private var renewVenues: Bool {
        renewable.contains { OneInchProtocol.supports($0.chain) }
    }

    private func startRenewAll(_ venue: LimitOrderVenue) {
        guard let wallet = session.selectedWallet else { return }
        var items = [TradeReviewFlow.Item]()
        for order in renewable {
            let (sell, buy) = assets(order)
            guard let sell, let buy, let account = wallet.account(order.chain), !order.remainingSell.isZero else { continue }
            let chosen = OneInchProtocol.supports(order.chain) ? venue : .cow
            let request = LimitOrderRequest(walletID: wallet.id, chain: order.chain, account: account, sell: sell, buy: buy,
                                            amountIn: order.remainingSell, minimumOut: order.minimumBuy, validFor: 30 * 86_400,
                                            signsOnColdDevice: wallet.isCold, venue: chosen)
            var item = TradeReviewFlow.Item(kind: .limit(request), chain: order.chain, fiat: nil)
            item.cancelFirst = TradeReviewFlow.Replacement(order: order, via: .onchain)
            item.replacesRenewal = order.id
            // A ordem com refazer ligado passa o refazer para a nova, no livro escolhido agora (29/11/2026).
            item.renewLimit = LimitRenewalCenter.shared.isRenewing(order.id, session: session)
            items.append(item)
        }
        guard !items.isEmpty else { return }
        reviewing = items.removeFirst()
        renewQueue = items
    }

    @ViewBuilder
    private var content: some View {
        switch load {
        case .loading:
            HStack(spacing: Space.sm) {
                ProgressView().tint(Palette.inkSoft)
                Text("Lendo as ordens na rede.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
            }
            .frame(minHeight: 44)
        case .failed(let message):
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(message).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                TertiaryButton(title: String(localized: "Tentar de novo")) { Task { await reload() } }
            }
        case .loaded(let orders) where shown(orders).isEmpty && finished.isEmpty:
            Text("Nenhuma ordem aberta. A que você criar, em qualquer rede, aparece aqui até executar, vencer ou você cancelar.")
                .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
            unreadNote
        case .loaded(let all):
            let orders = shown(all)
            VStack(spacing: 0) {
                ForEach(orders.prefix(visible)) { order in row(order) }
                ForEach(finished) { item in finishedRow(item) }
            }
            // De 10 em 10 (pedido do dono, 18/10/2026).
            if orders.count > visible {
                SecondaryButton(title: String(localized: "Carregar mais (\(min(Self.page, orders.count - visible)))")) {
                    withAnimation(Motion.fade) { visible += Self.page }
                }
                .padding(.top, Space.xs)
                .accessibilityIdentifier("ordens-carregar-mais")
            }
            unreadNote
            if orders.isEmpty {
                EmptyView()
            } else if !canSign {
                Text("Esta carteira só acompanha: para cancelar, abra a carteira que assina.")
                    .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Toque numa ordem para ver os detalhes, mudar ou cancelar.").typeStyle(.note).foregroundStyle(Palette.inkMuted)
            }
        }
    }

    @ViewBuilder
    private var unreadNote: some View {
        if !unread.isEmpty {
            Text("Sem resposta agora: \(unread.map(\.name).joined(separator: ", ")). A lista tenta de novo sozinha.")
                .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func assets(_ order: OpenOrder) -> (sell: Asset?, buy: Asset?) {
        (TradedAssets.resolve(order.sellAssetID, listed: order.sell, chain: order.chain, session: session, portfolio: portfolio),
         TradedAssets.resolve(order.buyAssetID, listed: order.buy, chain: order.chain, session: session, portfolio: portfolio))
    }

    private func logo(_ asset: Asset?, chain: Chain) -> some View {
        let unverified = asset?.origin != nil
        return CoinLogo(coingeckoID: asset?.coingeckoID, symbol: asset?.symbol ?? "?", size: 36, network: chain,
                        unverified: unverified, logoAsset: unverified ? asset : nil)
    }

    /// O preco limite: quanto do comprado por uma unidade do vendido, pelo minimo
    /// gravado na ordem. Na compra (pagando com stablecoin ou BNB), no sentido do campo:
    /// quanto do pago por uma unidade do comprado, o mesmo numero que o dono digitou.
    static func limitPrice(_ order: OpenOrder, sell: Asset?, buy: Asset?) -> String? {
        guard let sell, let buy, !order.remainingSell.isZero else { return nil }
        if LimitPriceSide.of(sell: sell, buy: buy) == .buy {
            guard let text = LimitPriceSide.buyPriceText(amountIn: order.remainingSell, minimumOut: order.minimumBuy, sellDecimals: sell.decimals,
                                                         buyDecimals: buy.decimals, separator: Fmt.decimal) else { return nil }
            return String(localized: "Preço: 1 \(buy.symbol) = \(Fmt.compactZeros(text) ?? text) \(sell.symbol)")
        }
        let sold = Fmt.double(order.remainingSell, decimals: sell.decimals)
        let bought = Fmt.double(order.minimumBuy, decimals: buy.decimals)
        guard sold > 0, bought > 0 else { return nil }
        let text = TradeView.priceText(bought / sold)
        return String(localized: "Preço: 1 \(sell.symbol) = \(Fmt.compactZeros(text) ?? text) \(buy.symbol)")
    }

    private func row(_ order: OpenOrder) -> some View { openRow(order) }

    private func openRow(_ order: OpenOrder) -> some View {
        let (sell, buy) = assets(order)
        return Button { detail = order } label: {
            HStack(spacing: Space.sm) {
                logo(sell, chain: order.chain)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Vende \(Self.amount(order.totalSell ?? order.remainingSell, sell)) na \(order.chain.name)").typeStyle(.row).foregroundStyle(Palette.ink)
                    if let received = order.receivedBuy, !received.isZero {
                        Text("Recebido \(Self.amount(received, buy)), falta vender \(Self.amount(order.remainingSell, sell))")
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("por no mínimo \(Self.amount(order.minimumBuy, buy))").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    }
                    if let price = Self.limitPrice(order, sell: sell, buy: buy) {
                        Text(price).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    if order.filledFraction != nil {
                        OrderExpiryText(date: order.expiresAt).typeStyle(.note).foregroundStyle(Palette.inkMuted)
                    }
                    if order.sources == 0 {
                        Text("Sem confirmação da CoW").typeStyle(.note).foregroundStyle(Palette.caution)
                    }
                    if let note = Self.venueNote(order) {
                        Text(note).typeStyle(.note).foregroundStyle(order.lostToSibling || order.dualOverBalance ? Palette.caution : Palette.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: Space.sm)
                if let fraction = order.filledFraction {
                    FillRing(fraction: fraction, size: 44)
                } else {
                    OrderExpiryText(date: order.expiresAt).typeStyle(.note).foregroundStyle(Palette.inkSoft).multilineTextAlignment(.trailing)
                }
            }
            .frame(minHeight: Height.row)
            .padding(.vertical, Space.xxs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Ver os detalhes da ordem")
    }

    // MARK: Detalhes

    /// A folha da ordem: o que ela vende e recebe, o preco, o andamento, quando foi criada e
    /// quando vence, onde esta, e os botoes de mudar e de cancelar.
    private func detailSheet(_ order: OpenOrder) -> some View {
        let (sell, buy) = assets(order)
        let cancellable = canSign && Self.safest(order.cancellations) != nil
        return VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: String(localized: "Ordem limite")) { detail = nil }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: Space.sm) {
                        logo(sell, chain: order.chain)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Vende \(Self.amount(order.totalSell ?? order.remainingSell, sell))").typeStyle(.row).foregroundStyle(Palette.ink)
                            Text("por no mínimo \(Self.amount(order.minimumBuy, buy))").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        }
                        Spacer(minLength: Space.xs)
                        if let fraction = order.filledFraction { FillRing(fraction: fraction, size: 44) }
                    }
                    VStack(spacing: 0) {
                        if let price = Self.limitPrice(order, sell: sell, buy: buy) { detailRow(String(localized: "Preço"), price.replacingOccurrences(of: String(localized: "Preço: "), with: "")) }
                        if let received = order.receivedBuy, !received.isZero {
                            detailRow(String(localized: "Já recebido"), Self.amount(received, buy))
                            detailRow(String(localized: "Falta vender"), Self.amount(order.remainingSell, sell))
                        }
                        if let created = order.createdAt {
                            detailRow(String(localized: "Criada em"), created.formatted(.dateTime.day().month(.abbreviated).year().hour().minute().locale(Fmt.locale)))
                        }
                        HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
                            Text("Vence").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                            Spacer(minLength: Space.sm)
                            OrderExpiryText(date: order.expiresAt).typeStyle(.note).foregroundStyle(Palette.ink).multilineTextAlignment(.trailing)
                        }
                        .frame(minHeight: 40)
                        if order.expiresAt != nil, LimitRenewalCenter.supports(order.chain) {
                            detailRow(String(localized: "Refazer quando vencer"),
                                      LimitRenewalCenter.shared.isRenewing(order.id, session: session)
                                          ? String(localized: "Sim, com o mesmo preço") : String(localized: "Não"))
                        }
                        detailRow(String(localized: "Rede"), order.chain.name)
                        detailRow(String(localized: "Onde"), Self.venue(order))
                        if let note = Self.venueNote(order) { detailRow(String(localized: "Junto"), note) }
                    }
                    .padding(.horizontal, Space.md)
                    .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.rail))
                    .padding(.top, Space.md)
                    if !canSign {
                        Text("Esta carteira só acompanha: para mudar ou cancelar, abra a carteira que assina.")
                            .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if order.sources == 0 {
                        Text("A CoW disse que recusou esta ordem, ou não respondeu com certeza. A ordem assinada vale até vencer, e só o cancelamento na cadeia garante que ela não executa.")
                            .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if cancellable, !order.lostToSibling {
                        Text("Uma ordem assinada não muda. Editar abre esta ordem com os valores dela; na revisão, ela é cancelada e a nova é criada, nesta ordem.")
                            .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.sm)
            }
            if cancellable {
                VStack(spacing: Space.sm) {
                    // A guardada so cancela: editar criaria outra ordem pela mesma CoW que nao confirmou esta. A da 1inch
                    // e a dupla tambem so cancelam aqui: editar substitui uma ordem so da CoW.
                    // A vencida pela irma tambem nao: o que ela pede e o cancelamento, que vem como a acao principal.
                    if order.sources > 0, order.venue == .cow, order.siblingID == nil, !order.lostToSibling {
                        SecondaryButton(title: String(localized: "Editar a ordem")) {
                            detail = nil
                            let (sell, buy) = assets(order)
                            guard let via = Self.safest(order.cancellations), let sell, let buy else { return }
                            router.limitEdit = LimitEdit(order: order, via: via, sell: sell, buy: buy)
                            router.tab = .trade
                        }
                        .accessibilityIdentifier("ordem-editar")
                    }
                    if order.lostToSibling {
                        PrimaryButton(title: String(localized: "Cancelar a ordem")) { detail = nil; choosing = order }
                            .accessibilityIdentifier("ordem-cancelar")
                    } else {
                        Button { detail = nil; choosing = order } label: {
                            Text("Cancelar a ordem").typeStyle(.action).foregroundStyle(Palette.down)
                                .frame(maxWidth: .infinity).frame(height: Height.secondary)
                        }
                        .accessibilityIdentifier("ordem-cancelar")
                    }
                }
                .padding(.horizontal, Space.gutter).padding(.bottom, Space.xs).padding(.top, Space.sm)
            }
        }
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
            Text(title).typeStyle(.note).foregroundStyle(Palette.inkSoft)
            Spacer(minLength: Space.sm)
            Text(value).typeStyle(.note).foregroundStyle(Palette.ink).multilineTextAlignment(.trailing)
        }
        .frame(minHeight: 40)
    }

    /// Onde a ordem esta: o da 1inch, o da CoW, ou o livro do proprio ledger.
    static func venue(_ order: OpenOrder) -> String {
        order.venue == .oneInch ? "1inch" : venue(order.chain)
    }

    /// A ordem dupla: com quem ela divide a venda, ou que a irma executou primeiro (so com prova na rede).
    static func venueNote(_ order: OpenOrder) -> String? {
        if order.lostToSibling {
            // A da CoW continua assinada e valendo ate o prazo: se o token voltar para a carteira, ela vende pelo preco antigo
            // (pentest de 29/11/2026).
            return String(localized: "A 1inch executou primeiro. Esta ordem continua assinada: se este token voltar para a carteira, ela ainda pode vender. Cancele agora.")
        }
        guard order.siblingID != nil else { return nil }
        if order.dualOverBalance {
            return String(localized: "O saldo deste token subiu. Com as duas abertas, as duas podem executar: cancele uma delas.")
        }
        return order.venue == .oneInch
            ? String(localized: "Também na CoW. A primeira que executar leva.")
            : String(localized: "Também na 1inch. A primeira que executar leva.")
    }

    /// Onde a ordem esta: o livro da CoW nas redes EVM, o livro do proprio ledger nas outras.
    static func venue(_ chain: Chain) -> String {
        switch chain.family {
        case .evm: return "CoW Protocol"
        case .xrpl: return String(localized: "Livro de ofertas do XRP Ledger")
        case .stellar: return String(localized: "Livro de ofertas da Stellar")
        default: return chain.name
        }
    }

    private func finishedRow(_ item: FinishedOrder) -> some View {
        let progress = item.progress
        let order = item.order
        let (sell, buy) = assets(order)
        let outcome: String
        switch progress.state {
        case .filled: outcome = String(localized: "Executada. Recebido \(Self.amount(progress.receivedBuy, buy))")
        case .expired: outcome = progress.fraction > 0 ? String(localized: "Venceu com \(FillRing.percentText(progress.fraction)) preenchido") : String(localized: "Venceu sem preencher")
        case .cancelled: outcome = progress.fraction > 0 ? String(localized: "Cancelada com \(FillRing.percentText(progress.fraction)) preenchido") : String(localized: "Cancelada")
        case .open: outcome = ""
        }
        return HStack(spacing: Space.sm) {
            logo(sell, chain: order.chain)
            VStack(alignment: .leading, spacing: 2) {
                Text("Vende \(Self.amount(progress.totalSell, sell))").typeStyle(.row).foregroundStyle(Palette.ink)
                Text(outcome).typeStyle(.note).foregroundStyle(progress.state == .filled ? Palette.up : Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Space.sm)
            FillRing(fraction: progress.fraction, size: 44)
        }
        .frame(minHeight: Height.row)
        .padding(.vertical, Space.xxs)
        .accessibilityElement(children: .combine)
    }

    /// `initial`: a primeira leitura mostra o carregando e o erro. As seguintes so
    /// trocam a lista quando a leitura volta; falha no meio mantem a lista que havia.
    private func reload(initial: Bool = true) async {
        guard let wallet = session.selectedWallet else { return }
        let targets: [(Chain, any TradeEngine, DerivedAccount)] = chains.compactMap { chain in
            guard let engine = TradeEngines.engine(for: chain), let account = wallet.account(chain) else { return nil }
            return (chain, engine, account)
        }
        if initial {
            load = .loading
            finished = []
        }
        // A epoca dos avisos antes de qualquer leitura: um apagar tudo durante elas nao recria o arquivo das ordens.
        let epocaDosAvisos = await LimitOrderWatch.shared.currentEpoch()
        await OpenOrdersBook.shared.settleCancellations()
        let before: [OpenOrder]
        if case .loaded(let orders) = load { before = orders } else { before = [] }
        // A 1inch so na conta que ja mandou uma ordem a ela nesta rede (pentest de 29/11/2026). A fria nao guarda nada: na
        // primeira leitura da sessao, uma consulta por rede; dali em diante, so onde ela achou ordem ou onde uma saiu nesta sessao.
        if wallet.isCold {
            let unknown = targets.filter { chain, _, _ in
                OneInchProtocol.supports(chain) && !wallet.usesOneInch(on: chain) && !OpenOrdersBook.shared.discoveredOneInch(wallet.id, chain)
            }
            let found = await withTaskGroup(of: (Chain, Bool?).self) { group in
                for (chain, engine, account) in unknown {
                    group.addTask { (chain, try? await engine.hasOneInchOrders(account: account)) }
                }
                var out: [(Chain, Bool?)] = []
                for await result in group { out.append(result) }
                return out
            }
            // Sem resposta: pergunta de novo na proxima leitura (o cache do Kit so chama a 1inch de novo depois da espera).
            for (chain, answer) in found {
                guard let answer else { continue }
                OpenOrdersBook.shared.noteDiscoveredOneInch(wallet.id, chain)
                if answer { session.noteOneInchUsed(wallet: wallet.id, chain: chain) }
            }
        }
        let marks = session.metadata.wallets.first { $0.id == wallet.id } ?? wallet
        // Todas as redes ao mesmo tempo; a que nao responde nao segura as outras.
        let results = await withTaskGroup(of: (Chain, [OpenOrder]?).self) { group in
            for (chain, engine, account) in targets {
                let oneInch = marks.usesOneInch(on: chain)
                group.addTask { (chain, try? await engine.openOrders(account: account, includeOneInch: oneInch)) }
            }
            var out: [(Chain, [OpenOrder]?)] = []
            for await result in group { out.append(result) }
            return out
        }
        let answered = results.compactMap { chain, orders in orders.map { (chain, $0) } }
        let failedChains = results.filter { $0.1 == nil }.map(\.0)
        guard !answered.isEmpty || targets.isEmpty else {
            if initial { load = .failed(String(localized: "Não foi possível ler as ordens agora. Tente de novo.")) }
            return
        }
        let order = Dictionary(Chain.all.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var orders = answered.flatMap(\.1)
        // Uma rede que nao respondeu agora fica com o que mostrava.
        let failedIDs = Set(failedChains.map(\.id))
        orders += before.filter { failedIDs.contains($0.chain.id) }
        // As ordens assinadas que a CoW disse ter recusado, ou sem resposta certa: ate vencer ou a
        // cadeia dizer que terminaram, entram como abertas e contam no que esta preso.
        await refreshSigned(wallet: wallet.id)
        orders = SignedOrders.merged(orders, records: session.metadata.signedOrders, wallet: wallet.id)
        orders = OpenOrder.newestFirst(orders)
        // A que saiu da lista (numa rede que respondeu) terminou: le o andamento final.
        let current = Set(orders.map(\.id))
        let answeredIDs = Set(answered.map(\.0.id))
        for gone in before where answeredIDs.contains(gone.chain.id) && !current.contains(gone.id) && !finished.contains(where: { $0.id == gone.id }) {
            guard let engine = TradeEngines.engine(for: gone.chain), let account = wallet.account(gone.chain) else { continue }
            // Executada ou vencida fica um tempo na lista com o resultado; cancelada sai de vez.
            if let progress = try? await engine.orderProgress(id: gone.id, account: account), progress.isFinal {
                if progress.state != .cancelled { finished.append(FinishedOrder(order: gone, progress: progress)) }
                await LimitOrderWatch.shared.settle(gone.id, filled: progress.state == .filled, epoch: epocaDosAvisos)
            }
        }
        // Ordem da CoW aberta (criada aqui antes destes avisos, ou em outro aparelho):
        // passa a ser acompanhada para o aviso de vencimento e o de executada.
        for open in orders where !wallet.silentWallet && CoWProtocol.supports(open.chain) && !OpenOrdersBook.shared.isCancelling(open.id) {
            guard let expiresAt = open.expiresAt else { continue }
            await LimitOrderWatch.shared.track(id: open.id, chainID: open.chain.id, expiresAt: expiresAt, epoch: epocaDosAvisos)
        }
        unread = failedChains.sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
        load = .loaded(orders)
        OpenOrdersBook.shared.update(orders)
    }

    /// Le na cadeia o que as ordens assinadas guardadas ja liquidaram, e tira a vencida e a terminada.
    /// So o que foi conferido aqui muda: uma ordem guardada durante a leitura fica.
    private func refreshSigned(wallet: UUID) async {
        // As de carteira que ja nao existe saem antes de qualquer leitura (inclusive as de antes desta regra).
        let live = Set(session.metadata.wallets.map(\.id))
        if session.metadata.signedOrders?.contains(where: { !live.contains($0.walletID) }) == true {
            session.whenUnlocked { session in
                let alive = Set(session.metadata.wallets.map(\.id))
                session.metadata.signedOrders?.removeAll { !alive.contains($0.walletID) }
                if session.metadata.signedOrders?.isEmpty == true { session.metadata.signedOrders = nil }
                try? session.persist()
            }
        }
        guard let records = session.metadata.signedOrders, records.contains(where: { $0.walletID == wallet }),
              OpenOrdersBook.shared.signedCheckDue() else { return }
        let kept = await SignedOrders.refreshed(records, wallet: wallet, existingWallets: Set(session.metadata.wallets.map(\.id)),
                                                skippingChains: session.metadata.settings.disabledChainIDs,
                                                state: SignedOrders.onChainState)
        guard kept != records else { return }
        let checked = Set(records.map(\.id))
        session.whenUnlocked { session in
            // As carteiras de agora, e nao as de antes da leitura: uma removida no meio nao volta (quinta passada de
            // 03/11/2026).
            let alive = Set(session.metadata.wallets.map(\.id))
            let all = ((session.metadata.signedOrders ?? []).filter { !checked.contains($0.id) } + kept).filter { alive.contains($0.walletID) }
            session.metadata.signedOrders = all.isEmpty ? nil : all
            try? session.persist()
        }
    }

    // MARK: Textos

    /// Ativo fora da lista (ordem criada fora da carteira) nao ganha nome nem casas da
    /// rede: aparece como tal, sem numero que poderia estar errado.
    static func amount(_ value: BigUInt, _ asset: Asset?) -> String {
        guard let asset else { return String(localized: "um token fora da lista") }
        return Fmt.crypto(value, decimals: asset.decimals, symbol: asset.symbol)
    }

    /// O tempo que falta de verdade, nas duas maiores unidades: "Vence em 6 d 23 h", "em 3 h
    /// 12 min", "em 4 min 10 s". O "em 7 dias" arredondava (pedido do dono, 17/10/2026).
    static func expiry(_ date: Date?, now: Date = .now) -> String {
        guard let date else { return String(localized: "Até cancelar") }
        let left = date.timeIntervalSince(now)
        guard left >= 1 else { return String(localized: "Vencendo agora") }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        formatter.allowedUnits = left >= 86_400 ? [.day, .hour] : left >= 3_600 ? [.hour, .minute] : [.minute, .second]
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Fmt.locale
        formatter.calendar = calendar
        return String(localized: "Vence em \(formatter.string(from: left.rounded(.down)) ?? "")")
    }

    /// Um jeito so de cancelar, o garantido: a transacao na rede, que invalida a ordem
    /// de vez. O pedido gratis a CoW nao garante (um solver que ja estava executando ainda
    /// conclui), e duas opcoes confundiam (pedido do dono, 11/10/2026).
    static func safest(_ options: [OpenOrder.Cancellation]) -> OpenOrder.Cancellation? {
        options.contains(.onchain) ? .onchain : options.first
    }

    static func explanation(_ via: OpenOrder.Cancellation?) -> String {
        switch via {
        case .onchain?: return String(localized: "A carteira envia uma transação que invalida a ordem de vez, com a taxa da rede. Depois que ela confirmar, a ordem não executa mais, e o que não foi vendido continua na sua carteira.")
        case .offchain?: return String(localized: "A carteira pede à CoW para parar de oferecer a ordem. O que não foi vendido continua na sua carteira.")
        case nil: return String(localized: "Esta ordem não pode ser cancelada pela carteira.")
        }
    }
}

/// Os tokens fora da lista que a carteira conhece, para as ordens abertas mostrarem o
/// nome, as casas e a logo deles: a moeda adicionada, o que esta no saldo e o que ja foi
/// usado numa ordem ou troca.
@MainActor
enum TradedAssets {
    static let limit = 50

    /// `wallet`: quem usou. O token que so a fria usou fica na memoria da sessao, e sai dos metadados gravados.
    static func remember(_ assets: [Asset], session: AppSession, wallet: UUID?) {
        let unlisted = assets.filter { $0.origin != nil }
        guard !unlisted.isEmpty else { return }
        var list = session.metadata.tradedAssets ?? []
        let fresh = unlisted.filter { asset in !list.contains(where: { $0.id == asset.id }) }
        session.noteTraded(wallet.map { session.coldIDsSeen.contains($0) } == true ? fresh.map(\.id) : unlisted.map(\.id), wallet: wallet)
        for asset in fresh { list.insert(asset, at: 0) }
        session.metadata.tradedAssets = Array(list.prefix(limit))
        try? session.persist()
    }

    static func resolve(_ id: String, listed: Asset?, chain: Chain, session: AppSession, portfolio: Portfolio) -> Asset? {
        if let listed { return listed }
        if let custom = session.metadata.customTokens.first(where: { $0.id == id }) { return custom }
        if let held = portfolio.balance(chain)?.unlisted?.first(where: { $0.asset.id == id && !$0.isSuspicious }) { return held.asset }
        return session.metadata.tradedAssets?.first { $0.id == id }
    }
}

/// "Vence em", contando: a cada segundo, o tempo que falta de verdade.
struct OrderExpiryText: View {
    let date: Date?

    var body: some View {
        if date == nil {
            Text(OpenOrdersSection.expiry(nil))
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                Text(OpenOrdersSection.expiry(date, now: timeline.date))
                    .monospacedDigit()
            }
        }
    }
}
