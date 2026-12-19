import EscaliburChains
import EscaliburCold
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import SwiftUI

/// O estado da aba Trocar.
@MainActor
@Observable
final class TradeModel {
    var chain: Chain = .base
    var sell: Asset?
    var buy: Asset?
    var amountText = ""
    var slippageBps = 50
    var automaticSlippage = true
    var quote: TradeQuote?
    /// O dono escolheu a troca em partes (so existe quando a cotacao oferece).
    var inParts = false
    var quoting = false
    /// O pedido mudou (valor, par ou tolerancia) e a cotacao na tela e a do anterior: "Voce
    /// recebe" mostra na hora a estimativa pela cotacao anterior, apagada e pulsando, ate a nova
    /// chegar (pedido do dono, 23/10/2026: antes o numero velho ficava parado e trocava seco).
    var recalculating = false
    /// A estimativa proporcional ao valor novo, pela cotacao anterior do mesmo par.
    var estimate: BigUInt?
    var error: String?
    var nextRefresh = 15
    /// O impacto que o dono aceitou, em %. Vale enquanto a cotacao nao piorar; trocar
    /// par, valor ou rede zera (auditoria 2, B1).
    var acceptedImpactPercent: Double?
    /// O preco limite que o dono confirmou mesmo abaixo do mercado, como digitado.
    var acceptedLimitPrice: String?

    /// O aceite do impacto cobre a cotacao de agora (`PriceImpact.accepts`, igual no Android): o mesmo degrau; na confirmacao,
    /// o impacto nao maior que o aceito; na faixa vermelha (a partir de 15%, decisao do dono em 09/12/2026), no maximo 1 ponto
    /// pior, a regra que o motor confere no plano.
    var acceptedHighImpact: Bool {
        PriceImpact.accepts(accepted: acceptedImpactPercent, current: quote?.priceImpactPercent)
    }

    /// O impacto aceito na faixa vermelha, para o pedido do plano (`TradeRequest.acceptedPriceImpactBps`); `nil` fora dela.
    var acceptedPriceImpactBps: Int? {
        PriceImpact.acceptedBps(accepted: acceptedImpactPercent, current: quote?.priceImpactPercent)
    }
    /// A taxa do token por transferencia que o dono aceitou, acima de 10% (`TradeTransferFee.consentBps`). Como o impacto:
    /// vale enquanto a taxa da cotacao nao subir; trocar par, valor ou rede zera. Igual no Android.
    var acceptedTransferFeeBps: UInt32?
    var acceptsTransferFee: Bool {
        guard let fee = quote?.transferFee, fee.needsConsent else { return true }
        return (acceptedTransferFeeBps ?? 0) >= fee.maxBps
    }
    /// A cotacao sem comparacao que o dono aceitou (`TradeQuote.unanchored`): o par, o valor, a
    /// execucao (de uma vez ou em partes) e o minimo que a tela mostrou. Vale enquanto o pedido e o
    /// mesmo e o minimo nao piora (pedido do dono, 05/11/2026).
    var acceptedUnanchored: (pair: String, amountIn: BigUInt, inParts: Bool, minimum: BigUInt)?

    /// A execucao e o minimo que a caixa do aceite prende, na cotacao sem comparacao.
    var unanchoredTerms: (inParts: Bool, minimum: BigUInt)? {
        guard let quote, quote.unanchored else { return nil }
        let parts = inParts && quote.parts != nil
        return (parts, quote.minimumOut(inParts: parts))
    }

    var acceptsUnanchored: Bool {
        guard let accepted = acceptedUnanchored, let quote, let terms = unanchoredTerms else { return false }
        // Paga o mesmo ou menos e recebe o mesmo ou mais: no "Voce recebe" o valor a pagar muda a cada recotacao.
        return accepted.pair == pairKey && quote.amountIn <= accepted.amountIn && accepted.inParts == terms.inParts
            && terms.minimum >= accepted.minimum
    }

    /// Havia aceite e a cotacao nova do mesmo pedido nao cabe nele: o aceite saiu de vez e a tela diz por que. Ele so
    /// volta com outro toque, mesmo que o minimo volte depois (revisao de 05/11/2026).
    var unanchoredDropNotice = false

    /// Chamar quando entra uma cotacao nova do mesmo pedido.
    func settleUnanchoredAcceptance() {
        settleBelowMarketAcceptance()
        guard acceptedUnanchored != nil, !acceptsUnanchored else { return }
        acceptedUnanchored = nil
        unanchoredDropNotice = quote?.unanchored == true
    }

    /// Pedido novo, rota escolhida, troca concluida, plano que falhou ou desmarcar: o aceite e o aviso saem juntos.
    func clearUnanchoredAcceptance() {
        acceptedUnanchored = nil
        unanchoredDropNotice = false
        clearBelowMarketAcceptance()
    }

    // A cotacao abaixo do preco de mercado (decisao do dono em 08/12/2026): acima de 5% a tela avisa e so revisa com o aceite,
    // no molde da cotacao sem comparacao. O aceite (`TradeBelowMarketAcceptance`, igual no Android) prende a carteira, o par, a
    // execucao, o valor a pagar, o minimo mostrado e o desvio; cai se a cotacao nova muda de faixa ou piora mais de 1 ponto.

    /// A carteira escolhida: entra na chave do aceite, e trocar de carteira o derruba.
    var walletID: UUID? { didSet { if oldValue != walletID { clearBelowMarketAcceptance() } } }
    var acceptedBelowMarket: TradeBelowMarketAcceptance?
    var belowMarketDropNotice = false
    var belowMarketKey: String { "\(walletID?.uuidString ?? "")|\(pairKey)" }

    var acceptsBelowMarket: Bool {
        guard let quote, quote.belowMarketBps(inParts: inParts) != nil else { return true }
        return acceptedBelowMarket?.covers(pair: belowMarketKey, quote: quote, inParts: inParts) ?? false
    }

    /// O desvio aceito, para o pedido do plano (`TradeRequest.acceptedBelowMarketBps`); `nil` sem aceite valendo.
    var acceptedBelowMarketBps: Int? {
        guard quote?.belowMarketBps(inParts: inParts) != nil, acceptsBelowMarket else { return nil }
        return acceptedBelowMarket?.deviationBps
    }

    func settleBelowMarketAcceptance() {
        guard acceptedBelowMarket != nil, !acceptsBelowMarket else { return }
        acceptedBelowMarket = nil
        belowMarketDropNotice = quote?.belowMarketBps(inParts: inParts) != nil
    }

    func clearBelowMarketAcceptance() {
        acceptedBelowMarket = nil
        belowMarketDropNotice = false
    }
    var invertedRate = false
    var showDetails = false

    // Ordem limite
    var targetPriceText = ""
    /// Por quanto tempo a ordem limite vale; nil e "ate cancelar".
    var validFor: TimeInterval? = 30 * 86_400
    /// O preco-alvo que o app preencheu (o de agora). Enquanto o dono nao muda o campo,
    /// trocar o par preenche de novo.
    var autoTarget: String?
    /// Refazer a ordem quando vencer: o app avisa e pergunta (`LimitRenewalCenter`). Ligado de partida na ordem nova (pedido
    /// do dono, 13/12/2026); a edicao poe o da ordem aberta. So vale onde o interruptor aparece (prazo e rede com renovacao).
    var renewOnExpiry = true
    /// Onde o dono quer a ordem limite, nas redes com a 1inch: nas duas (o padrao, pedido do dono de 07/12/2026), so na
    /// 1inch ou so na CoW. O que vale de fato e `LimitOrderVenue.effective` (a fria, a rede, o par e a edicao podem deixar so
    /// a CoW), e e esse que a tela marca.
    var venue: LimitOrderVenue = .preferred
    /// O que os livros disseram do par no modo Limite (`TradeEngine.limitOrderSupport`), com o par a que a resposta se
    /// refere: a CoW que nao negocia o token sai das opcoes, e a tela diz o motivo antes de qualquer assinatura.
    var limitSupport: (pair: String, support: LimitOrderPairSupport)?
    /// Editando uma ordem aberta: a revisao cancela esta antes de criar a nova.
    var editing: LimitEdit?
    /// O prazo que a edicao mostrou ao abrir (o mais perto do que restava): igual a ele, o dono nao mexeu no prazo
    /// (`LimitRenewOnlyEdit`).
    var editValidFor: TimeInterval?
    /// O minimo exato da ordem em edicao, enquanto o par, o valor e o preco forem os que o app preencheu: "mesmo preco" e
    /// o mesmo minimo. Na venda, o preco do campo tem seis algarismos, e o minimo relido dele saia ate 0,0005% abaixo do da
    /// ordem original (pentest final de 07/12/2026). Mexeu no valor ou no preco, vale a conta do que esta digitado.
    var keptMinimum: (pair: String, amountText: String, priceText: String, minimum: BigUInt)?
    /// "Criar de novo" de uma troca que nao foi renovada: o par preenchido e a linha do cartao (`DroppedReplacement.id`).
    /// Com outro par na tela, a ordem ja nao e a da linha, e ela fica.
    var recreating: (pair: String, droppedID: String)?
    /// O provedor que o dono escolheu na rota, para este par (pedido do dono, 17/10/2026): as
    /// recotacoes seguem nele enquanto ele estiver na rodada.
    var chosenProvider: (provider: String, pair: String)?
    /// O plano que nao saiu na revisao: o erro volta para a tela da troca (pedido do dono,
    /// 17/10/2026), no lugar da tela so com o erro e o tentar de novo.
    var planError: String?

    var pairKey: String { "\(chain.id)|\(sell?.id ?? "")|\(buy?.id ?? "")" }

    /// A cotacao nova, pelo provedor que o dono escolheu se ele ainda esta na rodada.
    func applyingChoice(_ fresh: TradeQuote) -> TradeQuote {
        guard let chosen = chosenProvider, chosen.pair == pairKey else {
            chosenProvider = nil
            return fresh
        }
        if fresh.legs.count == 1, fresh.legs[0].provider == chosen.provider { return fresh }
        if let alternative = fresh.alternatives.first(where: { $0.provider == chosen.provider }), let picked = fresh.choosing(alternative) {
            return picked
        }
        chosenProvider = nil
        return fresh
    }

    // Quanto receber (pedido do dono, 14/10/2026)
    /// O dono digitou em "Voce recebe". Na troca imediata o app acha quanto pagar
    /// (`ExactOutSolver`); na ordem limite, o preco ou o valor vendido sai da conta.
    var exactOut = false
    var receiveText = ""
    /// O campo "Voce recebe" esta com o teclado.
    var editingReceive = false
    /// A busca de quanto pagar para o recebido digitado.
    var solving = false
    /// Nem a ultima tentativa chegou ao recebido digitado: o garantido fica abaixo.
    var shortOfTarget = false
    /// O recebido digitado para o qual a cotacao na tela foi buscada: outro texto no campo, e a cotacao e do pedido antigo.
    var solvedFor: String?

    /// A cotacao na tela e a do pedido de agora (troca imediata): o mesmo valor a pagar, sem busca correndo e, com o
    /// recebido digitado, buscada para ele. Enquanto a busca do valor novo corria, "Revisar troca" ficava ligado e a revisao
    /// abria com o pedido antigo (terceira leitura do pentest final, 07/12/2026). O Android exige o mesmo (`cotacaoAtual`).
    var quoteIsCurrent: Bool {
        guard let quote, let amountIn, quote.amountIn == amountIn, !recalculating else { return false }
        if exactOut { return !solving && solvedFor == receiveText }
        return true
    }
    /// Na ordem limite, o que acompanha o recebido digitado.
    var limitDerives: LimitDerived = .price

    enum LimitDerived { case price, amount }

    var wantOut: BigUInt? {
        guard let buy else { return nil }
        return Fmt.parseAmount(receiveText, decimals: buy.decimals)
    }

    /// O "Max" na moeda nativa, a espera da primeira cotacao: ela diz a taxa, e o valor desce para
    /// deixar a taxa maxima de fora (auditoria de 03/11/2026).
    var maxNative = false

    /// O dono digitou em "Voce paga" (ou "Voce vende"): volta a valer o valor de entrada.
    func typePay(_ text: String) {
        amountText = text
        maxNative = false
        clearExactOut()
    }

    func clearExactOut() {
        exactOut = false
        receiveText = ""
        shortOfTarget = false
        solving = false
        solvedFor = nil
    }

    var amountIn: BigUInt? {
        guard let sell else { return nil }
        return Fmt.parseAmount(amountText, decimals: sell.decimals)
    }

    func reset(to chain: Chain) {
        self.chain = chain
        // Prazo que a rede nova nao tem (o "ate cancelar" fora do XRP Ledger) volta aos 30 dias.
        if validFor == nil, chain.family != .xrpl { validFor = 30 * 86_400 }
        sell = .native(chain)
        buy = TokenRegistry.tokens.first { $0.chainID == chain.id && $0.isStablecoin }
        quote = nil
        inParts = false
        error = nil
        amountText = ""
        keptMinimum = nil
        clearExactOut()
    }

    /// O que a tela mostra em "Voce recebe": o minimo garantido da execucao escolhida,
    /// gravado na transacao ou na ordem assinada. Chega ele ou mais.
    var shownMinimum: BigUInt? {
        quote.map { $0.minimumOut(inParts: inParts && $0.parts != nil) }
    }
}

/// T1 e L1: trocar agora ou por ordem limite, dentro de uma rede.
struct TradeView: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    @Environment(Router.self) private var router
    @Environment(ToastCenter.self) private var toasts
    @State private var model = TradeModel()
    /// c-222: a descida automatica do "Max" na ordem limite (`LimitNativeShortfall.autoRefit`) ja aconteceu neste toque do "Revisar
    /// ordem": uma segunda recusa mostra o erro do planejador, sem laco. O toque do dono zera (`startReview`).
    @State private var refittedThisTap = false
    /// c-222: o valor desceu e a revisao abre de novo sozinha assim que a anterior terminar de fechar (`reviewAgainIfRefitted`).
    @State private var reviewAfterRefit = false
    @State private var picking: Side?
    @State private var routeSheet = false
    @State private var reviewing: TradeReviewFlow.Item?
    /// A lista "Para assinar" da carteira fria, por cima.
    @State private var toSignOpen = false
    /// O aviso de "Adicionar a lista": entrou, ou por que nao.
    @State private var toSignNote: String?
    @State private var receivingAsset: Asset?
    /// Sobe quando uma ordem foi criada: as ordens abertas releem.
    @State private var ordersRefresh = 0
    /// Sobe para ler de novo o saldo da rede da troca (depois de uma troca enviada).
    @State private var balanceRound = 0
    /// A ordem aberta em edicao, na tela propria de editar.
    @State private var editingOrder: LimitEdit?
    /// Sobe com o "Criar de novo": a tela volta ao topo, onde a ordem preenchida esta.
    @State private var scrollToTop = 0
    /// Esta tela e a de editar uma ordem (pedido do dono, 17/10/2026): so a ordem limite,
    /// com os valores dela, sem a aba de troca em volta.
    private let fixedEdit: LimitEdit?
    private let onClose: (() -> Void)?

    init(edit: LimitEdit? = nil, onClose: (() -> Void)? = nil) {
        fixedEdit = edit
        self.onClose = onClose
    }

    private var mode: Router.TradeMode { fixedEdit != nil ? .limit : router.tradeMode }

    /// Os prazos da ordem limite que a rede aceita. Na CoW, de 1 a 30 dias: o "ate
    /// cancelar" de lá era um prazo de 364 dias disfarcado e saiu (pedido do dono,
    /// 11/10/2026). No XRP Ledger a oferta pode ir sem prazo de verdade. Na Stellar nao ha
    /// prazo nenhum: a oferta fica ate executar ou o dono cancelar.
    static func validities(_ chain: Chain) -> [(seconds: TimeInterval?, title: String)] {
        let days: [(seconds: TimeInterval?, title: String)] = [(86_400, String(localized: "1 dia")), (604_800, String(localized: "7 dias")), (2_592_000, String(localized: "30 dias"))]
        switch chain.family {
        case .xrpl: return days + [(nil, String(localized: "Até cancelar"))]
        case .stellar: return []
        default: return days
        }
    }

    enum Side: Identifiable { case sell, buy; var id: Self { self } }

    private var engine: (any TradeEngine)? { TradeEngines.engine(for: model.chain) }
    private var tradeChains: [Chain] { TradeEngines.chains }
    @State private var flipTurns = 0
    @State private var bridgeModel = BridgeFormModel()
    @State private var bridgeReviewing: BridgeReviewFlow.Item?

    var body: some View {
        if let fixedEdit { editScreen(fixedEdit) } else { tradeScreen }
    }

    /// A tela de editar: o cabecalho com o fechar, o que muda na revisao e o formulario.
    private func editScreen(_ edit: LimitEdit) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: String(localized: "Editar ordem")) { onClose?() }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text("Ordem de \(Fmt.crypto(edit.order.remainingSell, decimals: edit.sell.decimals, symbol: edit.sell.symbol)) por \(edit.buy.symbol), na \(edit.order.chain.name)")
                            .typeStyle(.row).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
                        // So o "Refazer quando vencer" mudou: nada e cancelado (o "Salvar" so grava), e a nota da revisao sai.
                        // Na da 1inch e nas gemeas, o Editar so grava o interruptor: a nota diz isso (o mesmo texto do Android).
                        if LimitRenewOnlyEdit.onlyRenew(edit.order, sibling: edit.sibling) {
                            Text(LimitRenewOnlyEdit.onlyRenewNote)
                                .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                        } else if renewOnlyChange == nil {
                            Text("Mude o que quiser. Na revisão, a ordem atual é cancelada primeiro e a nova é criada em seguida.")
                                .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("editando-ordem")
                    limitForm.padding(.top, Space.md)
                }
                .padding(.horizontal, Space.gutter)
                .padding(.bottom, Space.xl)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(demoScrollAnchor)
        }
        .safeAreaInset(edge: .bottom) { footer.background(Palette.void.ignoresSafeArea(.container, edges: .bottom)) }
        .background(Palette.void.ignoresSafeArea())
        .onAppear { if model.editing == nil { apply(edit) } }
        .sheet(item: $picking) { side in tokenPicker(side) }
        .sheet(item: $receivingAsset) { asset in ReceiveSheet(preselected: asset) }
        .fullScreenCover(item: $reviewing, onDismiss: reviewAgainIfRefitted) { item in
            TradeReviewFlow(item: item, onClose: { completed in
                reviewing = nil
                if completed { onClose?() }
            }, onPlanFailed: { message in
                reviewing = nil
                model.planError = message
            }, onNativeShortfall: { short in
                reviewing = nil
                fitNativeMax(short)
            })
        }
        .task(id: "\(model.chain.id)|\(model.sell?.id ?? "")|\(model.buy?.id ?? "")|\(firmMarketRate != nil)") { prefillTarget() }
        .task(id: limitPairKey) { await refreshLimitSupport() }
        .task(id: model.planError) { await watchQueueNotice() }
        .task(id: "\(session.selectedWallet?.id.uuidString ?? "")|\(model.chain.id)|\(mode == .now)") { await watchUnsureWarning() }
        .task(id: session.selectedWallet?.id) { await portfolio.ensureLoaded(session.selectedWallet, session: session) }
        .task(id: session.selectedWallet?.id) { await readOrdersIfNeeded() }
        .onChange(of: session.selectedWallet?.id, initial: true) { _, id in model.walletID = id }
    }

    /// As redes onde a moeda escolhida pode levar a troca: no modo limite, so as que tem ordem limite.
    /// Editando uma ordem, nenhuma outra: a ordem nova cancela a antiga na rede dela, e outra rede
    /// deixaria as duas abertas (auditoria de 03/11/2026).
    private var pickerChains: [Chain] {
        if fixedEdit != nil || model.editing != nil { return [] }
        return mode == .limit ? tradeChains.filter { TradeEngines.engine(for: $0)?.supportsLimitOrders == true } : tradeChains
    }

    /// Ordem limite (fora da edicao): a moeda do outro lado aparece na lista, e escolhe-la inverte os lados,
    /// sem botao de inverter (pedido do dono, 04/11/2026).
    private var pickerSwapsSides: Bool { mode == .limit && model.editing == nil && fixedEdit == nil }

    /// Comprando na troca de agora: as redes em que a busca de qualquer moeda, a mesma de Receber, leva a troca (pedido do
    /// dono, 06/11/2026). A ordem limite e a edicao de uma ordem ficam como estao.
    private var catalogChains: [Chain] {
        guard mode == .now, fixedEdit == nil, model.editing == nil else { return [] }
        let accounts = Set(session.selectedWallet?.accounts.map(\.chainID) ?? [])
        return tradeChains.filter { accounts.contains($0.id) }
    }

    /// Abre a lista de moedas de um lado. Editando uma ordem, nao: a edicao muda valor, preco e prazo, nunca o par (como no
    /// Android, que trava par e rede). Com outro par, a "mudanca" cancelaria a ordem antiga e criaria outra coisa.
    private func pick(_ side: Side) {
        guard fixedEdit == nil, model.editing == nil else { return }
        picking = side
    }

    private func tokenPicker(_ side: Side) -> some View {
        let other = side == .sell ? model.buy : model.sell
        return TokenPickerSheet(chain: model.chain, chains: pickerChains, exclude: pickerSwapsSides ? nil : other, selling: side == .sell,
                                catalogChains: side == .buy ? catalogChains : []) { asset in
            // A segunda trava: nenhuma escolha muda o par de uma ordem em edicao.
            guard fixedEdit == nil, model.editing == nil else {
                picking = nil
                return
            }
            if pickerSwapsSides, let other, asset.id == other.id {
                // O valor e o preco eram do sentido anterior: saem, e o preco de agora volta pelo `prefillTarget`.
                let sell = model.sell
                model.sell = model.buy
                model.buy = sell
                model.amountText = ""
                model.quote = nil
                model.clearExactOut()
                model.targetPriceText = ""
                model.autoTarget = nil
                model.acceptedLimitPrice = nil
                picking = nil
                return
            }
            // Uma moeda de outra rede leva a troca para a rede dela (pedido do dono, 02/11/2026): a rede
            // la em cima muda sozinha, e o outro lado volta ao padrao da rede nova.
            if let other = asset.chain, other.id != model.chain.id {
                withAnimation(Motion.fade) { model.reset(to: other) }
                // O padrao da rede nova (nativa por stablecoin) nao pode ficar igual a moeda escolhida.
                let stable = TokenRegistry.tokens.first { $0.chainID == other.id && $0.isStablecoin }
                if side == .sell, model.buy?.id == asset.id { model.buy = asset.id == Asset.native(other).id ? stable : .native(other) }
                if side == .buy, model.sell?.id == asset.id { model.sell = stable }
            }
            if side == .sell { model.sell = asset } else { model.buy = asset }
            model.quote = nil
            // Outra moeda a receber: o recebido digitado era em outra unidade.
            if side == .buy, model.exactOut {
                model.clearExactOut()
                if mode == .now { model.amountText = "" }
            }
            picking = nil
        }
    }

    /// `-tela trocar-sem-comparacao` abre rolada ate o aviso e a caixa do aceite.
    private var demoScrollAnchor: UnitPoint? {
        #if DEBUG
        if DebugDemo.screen == "trocar-sem-comparacao" { return .bottom }
        // `-rolar-fim`: a tela abre rolada ate o fim, para conferir que o fim do formulario sobe todo acima do botao (14/12/2026).
        if DebugDemo.arguments.contains("-rolar-fim") { return .bottom }
        // `-tela ordens-trocas`: rolada ate o cartao das trocas, no alto da lista de ordens (16/12/2026).
        if DebugDemo.screen == "ordens-trocas" { return UnitPoint(x: 0.5, y: 0.6) }
        #endif
        return nil
    }

    private static let topID = "trocar-topo"
    private static let ordersID = "trocar-ordens"
    /// L1: o ultimo pedido de "mostrar a lista de ordens" ja atendido nesta tela.
    @State private var shownOrdersRequest = 0

    private var tradeScreen: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    TabTitle(title: String(localized: "Trocar")) {
                        if !tradeChains.isEmpty, mode != .bridge {
                            NetworkMenu(chains: tradeChains, selected: model.chain) { chain in
                                withAnimation(Motion.fade) { model.reset(to: chain) }
                            }
                        }
                    }
                    .id(Self.topID)
                    if tradeChains.isEmpty {
                        VStack(alignment: .leading, spacing: Space.xs) {
                            Text("Trocas chegam numa atualização").typeStyle(.row).foregroundStyle(Palette.ink)
                            Text("Enviar e receber já funcionam em todas as redes. A troca entra rede por rede, cada uma depois de passar pela validação de segurança.")
                                .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, Space.gutter).padding(.top, Space.lg)
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            Segmented(options: [(Router.TradeMode.now, String(localized: "Imediata")), (.limit, String(localized: "Limite")), (.bridge, String(localized: "Ponte"))],
                                      selection: Bindable(router).tradeMode)
                                .padding(.top, Space.sm)
                            if let wallet = session.selectedWallet, wallet.isCold {
                                // A fria troca e cria ordens limite nas redes EVM, no XRP Ledger e na Stellar, e faz a ponte, pela
                                // Cold; as outras redes ainda nao.
                                if mode != .bridge, !wallet.trades(on: model.chain) {
                                    Banner(kind: .neutral, title: String(localized: "A Escalibur Cold troca e cria ordens limite nas redes EVM, no XRP Ledger e na Stellar. As outras redes ainda não assinam pelo aparelho.")).padding(.top, Space.md)
                                }
                            } else if session.selectedWallet?.isWatchOnly == true {
                                Banner(kind: .neutral, title: String(localized: "Esta carteira só observa. Escolha outra carteira para trocar.")).padding(.top, Space.md)
                            }
                            switch mode {
                            case .now: nowForm.padding(.top, Space.md)
                            case .limit: limitForm.padding(.top, Space.md)
                            case .bridge: BridgeForm(model: bridgeModel).padding(.top, Space.md)
                            }
                        }
                        .padding(.horizontal, Space.gutter)
                    }
                }
                .padding(.bottom, Space.xl)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(demoScrollAnchor)
            .onChange(of: scrollToTop) { _, _ in withAnimation(Motion.fade) { proxy.scrollTo(Self.topID, anchor: .top) } }
            // Bug hunt L1 (17/12/2026): o toque no aviso de ordem rola ate a lista de ordens (o cartao das trocas fica no topo dela).
            .task(id: LimitRenewalCenter.shared.ordersCardRequest) {
                let request = LimitRenewalCenter.shared.ordersCardRequest
                guard request > shownOrdersRequest, fixedEdit == nil else { return }
                shownOrdersRequest = request
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { return }
                withAnimation(Motion.fade) { proxy.scrollTo(Self.ordersID, anchor: .top) }
            }
            }
            // A base do rodape desce ate o fim da tela, por baixo da barra de abas: o toque
            // que cai no vao entre os botoes da barra para nela, e nao numa ordem aberta
            // que esteja rolada por tras (relato do dono, 14/10/2026).
            .safeAreaInset(edge: .bottom) { footer.background(Palette.void.ignoresSafeArea(.container, edges: .bottom)) }
            .background(Palette.void.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .statusBarBackdrop()
        }
        .onAppear {
            if model.sell == nil, let first = tradeChains.first { model.reset(to: first) }
            applyPreset()
            applyEdit()
            applyLimitPrefill()
            #if DEBUG
            // `-tela trocar-grande`: uma venda grande de ETH por USDC na Ethereum, com
            // cotacao ao vivo, para conferir a troca pela CoW e a opcao em partes.
            if DebugDemo.screen == "trocar-grande", model.amountText.isEmpty {
                model.reset(to: .ethereum)
                model.buy = TokenRegistry.tokens.first { $0.chainID == "ethereum" && $0.symbol == "USDC" }
                model.amountText = "8000"
            }
            // `-tela trocar-xrp` e `-tela limite-xrp`: as capturas da loja, com o XRP que a
            // carteira publica de teste tem. Na Solana nao da: a conta dela foi entregue a
            // um programa por quem conhece a frase, e o app recusa montar.
            if DebugDemo.screen == "trocar-xrp", model.amountText.isEmpty {
                model.reset(to: .xrpl)
                model.buy = TokenRegistry.tokens.first { $0.chainID == "xrpl" && $0.symbol == "RLUSD" }
                model.amountText = "500"
            }
            // `-tela trocar-sem-comparacao`: a mesma troca de XRP, com a cotacao ao vivo marcada sem comparacao,
            // para conferir o aviso e a caixa do aceite (05/11/2026).
            if DebugDemo.screen == "trocar-sem-comparacao", model.amountText.isEmpty {
                model.reset(to: .xrpl)
                model.buy = TokenRegistry.tokens.first { $0.chainID == "xrpl" && $0.symbol == "RLUSD" }
                model.amountText = "500"
            }
            // `-tela limite-compra`, `limite-venda`, `limite-bnb` e `limite-compra-bnb`: o preco da ordem limite nos dois
            // sentidos (27/11/2026). Compra de ETH com 1.000 USDT e venda de 0,5 ETH por USDT, na Ethereum; na BNB Chain,
            // 2 BNB por CAKE e 500 USDT por BNB. Precos ao vivo.
            if ["limite-compra", "limite-venda"].contains(DebugDemo.screen), model.amountText.isEmpty {
                model.reset(to: .ethereum)
                let usdt = TokenRegistry.tokens.first { $0.chainID == "ethereum" && $0.symbol == "USDT" }
                if DebugDemo.screen == "limite-compra" {
                    model.sell = usdt
                    model.buy = .native(.ethereum)
                    model.amountText = "1000"
                } else {
                    model.buy = usdt
                    model.amountText = "0,5".replacingOccurrences(of: ",", with: Fmt.decimal)
                }
            }
            if ["limite-bnb", "limite-compra-bnb"].contains(DebugDemo.screen), model.amountText.isEmpty {
                model.reset(to: .bnb)
                if DebugDemo.screen == "limite-bnb" {
                    model.buy = TokenRegistry.tokens.first { $0.chainID == "bnb" && $0.symbol == "CAKE" }
                    model.amountText = "2"
                } else {
                    model.sell = TokenRegistry.tokens.first { $0.chainID == "bnb" && $0.symbol == "USDT" }
                    model.buy = .native(.bnb)
                    model.amountText = "500"
                }
            }
            // `-tela limite-taxa-compra` e `limite-taxa-venda` (15/12/2026): a ordem limite de compra e de venda da KISHU na
            // Ethereum (a lista do app marca a taxa em cada transferencia, sem rede). Na venda, 1.500.000 KISHU de exemplo, so na
            // tela. `-tela limite-sem-sonda`: a compra de um token de exemplo fora da lista na Polygon (a rede sem a sonda da
            // taxa), com a resposta dos livros fixada pela demonstracao (`DebugDemo.limitSupport`).
            if ["limite-taxa-compra", "limite-taxa-venda"].contains(DebugDemo.screen), model.amountText.isEmpty {
                model.reset(to: .ethereum)
                let usdt = TokenRegistry.tokens.first { $0.chainID == "ethereum" && $0.symbol == "USDT" }
                let kishu = TokenRegistry.tokens.first { $0.chainID == "ethereum" && $0.coingeckoID == "kishu-inu" }
                if DebugDemo.screen == "limite-taxa-compra" {
                    model.sell = usdt
                    model.buy = kishu
                    model.amountText = "100"
                } else {
                    model.sell = kishu
                    model.buy = usdt
                    model.amountText = "1000000"
                }
            }
            if DebugDemo.screen == "limite-sem-sonda", model.amountText.isEmpty, let polygon = Chain.all.first(where: { $0.id == "polygon" }) {
                model.reset(to: polygon)
                model.sell = TokenRegistry.tokens.first { $0.chainID == "polygon" && $0.symbol == "USDC" }
                model.buy = DebugDemo.unlistedPolygon
                model.amountText = "100"
            }
            if DebugDemo.screen == "limite-xrp", model.amountText.isEmpty {
                model.reset(to: .xrpl)
                model.buy = TokenRegistry.tokens.first { $0.chainID == "xrpl" && $0.symbol == "RLUSD" }
                model.amountText = "1000"
            }
            // `-tela trocar-shina`: 10 milhoes de SHI (Shina Inu, fora da lista) por USDT na
            // Ethereum, cotados ao vivo: a linha da cotacao de token de preco infimo, o aviso de
            // fora da lista e os provedores (pedido do dono, 23/10/2026).
            if DebugDemo.screen == "trocar-shina", model.amountText.isEmpty {
                model.reset(to: .ethereum)
                model.sell = Asset(chainID: "ethereum", kind: .token(contract: "0x243cacb4d5ff6814ad668c3e225246efa886ad5a"), symbol: "SHI",
                                   name: "Shina Inu", decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)
                model.buy = TokenRegistry.tokens.first { $0.chainID == "ethereum" && $0.symbol == "USDT" }
                model.amountText = "10000000"
            }
            // `-tela trocar-usdt-bnb`: vendendo USDT na BNB Chain, para conferir a busca do que comprar na rede da venda (bug do
            // dono, 10/12/2026: a busca "Shiba" so mostrava a SHIB da Ethereum).
            if DebugDemo.screen == "trocar-usdt-bnb", model.amountText.isEmpty {
                model.reset(to: .bnb)
                model.sell = TokenRegistry.tokens.first { $0.chainID == "bnb" && $0.symbol == "USDT" }
                model.buy = .native(.bnb)
            }
            // `-tela limite-livre` e `-tela limite-livre-lendo`: o Limite vendendo os USDC de exemplo na Base (`DebugDemo.prepare`),
            // para o livre com as ordens abertas de exemplo e a nota de antes da primeira leitura (14/12/2026).
            if ["limite-livre", "limite-livre-lendo"].contains(DebugDemo.screen), model.amountText.isEmpty {
                model.reset(to: .base)
                model.sell = TokenRegistry.tokens.first { $0.chainID == "base" && $0.symbol == "USDC" }
                model.buy = .native(.base)
            }
            // `-tela escolher-token -busca <texto>`: vendendo USDT na BNB Chain, com a lista do que comprar aberta um instante
            // depois, ja com o texto (`TokenPickerSheet`), sem tocar (14/12/2026).
            // Com `-rede <rede>` (15/12/2026), vendendo o USDC (ou o USDT) daquela rede.
            if DebugDemo.screen == "escolher-token", picking == nil, model.amountText.isEmpty {
                let demoChain = DemoContractReading.argument("-rede").flatMap(Chain.find) ?? .bnb
                model.reset(to: demoChain)
                model.sell = demoChain == .bnb ? TokenRegistry.tokens.first { $0.chainID == "bnb" && $0.symbol == "USDT" }
                    : TokenRegistry.tokens.first { $0.chainID == demoChain.id && $0.symbol == "USDC" }
                        ?? TokenRegistry.tokens.first { $0.chainID == demoChain.id && $0.symbol == "USDT" }
                model.buy = .native(demoChain)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1_200))
                    picking = .buy
                }
            }
            // `-tela trocar-recebe` e `-tela limite-recebe`: "Voce recebe" ja digitado (500
            // RLUSD), para conferir a busca do valor a pagar e o preco que sai da conta.
            if ["trocar-recebe", "limite-recebe"].contains(DebugDemo.screen), model.receiveText.isEmpty {
                model.reset(to: .xrpl)
                model.buy = TokenRegistry.tokens.first { $0.chainID == "xrpl" && $0.symbol == "RLUSD" }
                if DebugDemo.screen == "limite-recebe" { model.amountText = "1000" }
                if DebugDemo.screen == "limite-recebe" { typeLimitReceive("1500") } else { model.receiveText = "500"; model.exactOut = true }
            }
            #endif
        }
        .onChange(of: router.tradePreset?.asset.id) { _, _ in applyPreset() }
        .onChange(of: router.limitEdit?.order.id) { _, _ in applyEdit() }
        // "Criar de novo": na volta seguinte, depois do `onChange` do modo desta mesma mudanca (que limpa o preco).
        .onChange(of: router.limitPrefill?.id) { _, id in
            if id != nil { Task { @MainActor in applyLimitPrefill() } }
        }
        // Outro modo: o recebido digitado era do anterior (o valor a pagar fica), e o preco e o aceite da ordem
        // limite tambem saem: o preco de agora volta pelo `prefillTarget` (quinta passada de 03/11/2026). O "Criar de novo"
        // muda o modo junto com a ordem preenchida: nada sai.
        .onChange(of: router.tradeMode) { _, _ in
            guard router.limitPrefill == nil else { return }
            model.clearExactOut()
            model.targetPriceText = ""
            model.autoTarget = nil
            model.acceptedLimitPrice = nil
        }
        .sheet(item: $picking) { side in tokenPicker(side) }
        .sheet(item: $receivingAsset) { asset in ReceiveSheet(preselected: asset) }
        .fullScreenCover(isPresented: $toSignOpen) {
            if let wallet = session.selectedWallet { ColdToSignView(walletID: wallet.id) { toSignOpen = false } }
        }
        .sheet(isPresented: $routeSheet) {
            if let quote = model.quote {
                RouteSheet(quote: quote) { picked in
                    guard let chosen = quote.choosing(picked) else { return }
                    model.chosenProvider = (picked.provider, model.pairKey)
                    model.acceptedImpactPercent = nil
                    model.acceptedTransferFeeBps = nil
                    model.clearUnanchoredAcceptance()
                    model.quote = chosen
                    routeSheet = false
                }
            }
        }
        .fullScreenCover(item: $reviewing, onDismiss: reviewAgainIfRefitted) { item in
            TradeReviewFlow(item: item, onClose: { completed in
                reviewing = nil
                if completed { ordersRefresh += 1 }
                if completed {
                    rereadBalance(after: item.chain)
                    model.amountText = ""
                    model.targetPriceText = ""
                    // O aceite do preco vale por ordem: a proxima, mesmo par e mesmo preco, pede de novo (sexta passada).
                    // O do impacto e o da cotacao sem comparacao tambem, e o recebido digitado sai, como no Android.
                    model.acceptedLimitPrice = nil
                    model.acceptedImpactPercent = nil
                    model.acceptedTransferFeeBps = nil
                    model.clearUnanchoredAcceptance()
                    model.clearExactOut()
                    model.quote = nil
                    model.editing = nil
                }
            }, onPlanFailed: { message in
                reviewing = nil
                model.planError = message
                // O plano nao saiu: o aceite da cotacao sem comparacao vale de novo so com outro toque.
                model.clearUnanchoredAcceptance()
            }, onNativeShortfall: { short in
                reviewing = nil
                model.clearUnanchoredAcceptance()
                fitNativeMax(short)
            })
        }
        .fullScreenCover(item: $editingOrder) { edit in
            TradeView(edit: edit) {
                editingOrder = nil
                ordersRefresh += 1
            }
        }
        .fullScreenCover(item: $bridgeReviewing) { item in
            BridgeReviewFlow(item: item) { completed in
                bridgeReviewing = nil
                if completed {
                    bridgeModel.amountText = ""
                    bridgeModel.changed()
                }
            }
        }
        .task(id: quoteKey) { await refreshQuote() }
        // c-222: o "Max" na nativa feito na troca imediata vale de novo com a conta da ordem limite (a linha sob o valor diz que
        // ele ja esta sem a taxa e a reserva).
        .onChange(of: mode) { _, now in
            if now == .limit, model.maxNative, model.sell?.kind == .native { setFraction(1) }
        }
        // Ordem limite: o preco de agora ja no campo, e de novo ao trocar o par (enquanto o
        // dono nao mudou o campo); quando o preco chega depois, tambem.
        .task(id: "\(model.chain.id)|\(model.sell?.id ?? "")|\(model.buy?.id ?? "")|\(mode == .limit)|\(firmMarketRate != nil)") {
            prefillTarget()
        }
        .task(id: limitPairKey) { await refreshLimitSupport() }
        .task(id: model.planError) { await watchQueueNotice() }
        .task(id: session.selectedWallet?.id) { await portfolio.ensureLoaded(session.selectedWallet, session: session) }
        .task(id: session.selectedWallet?.id) { await readOrdersIfNeeded() }
        .onChange(of: session.selectedWallet?.id, initial: true) { _, id in model.walletID = id }
        // O saldo da rede da troca lido de novo ao abrir, ao trocar de rede e depois de cada troca:
        // o "Max" usa ele, e um saldo velho pedia mais do que a conta tem (visto pelo dono, 03/11/2026).
        .task(id: "\(session.selectedWallet?.id.uuidString ?? "")|\(model.chain.id)|\(balanceRound)") {
            await portfolio.refreshChain(model.chain, wallet: session.selectedWallet, session: session)
        }
    }

    /// Depois de uma troca enviada: le o saldo agora e de novo quando a rede deve ter confirmado.
    private func rereadBalance(after chain: Chain) {
        balanceRound += 1
        Task {
            try? await Task.sleep(for: .seconds(chain.typicalConfirmationSeconds + 10))
            balanceRound += 1
        }
    }

    /// Editar uma ordem abre a tela propria de editar, por cima da troca.
    private func applyEdit() {
        guard let edit = router.limitEdit, let chain = edit.sell.chain, tradeChains.contains(chain) else { return }
        router.limitEdit = nil
        editingOrder = edit
    }

    /// A ordem em edicao: o par, o que falta vender, o preco dela, o prazo mais perto do
    /// que restava e o "refazer quando vencer" (pedido do dono, 17/10/2026).
    private func apply(_ edit: LimitEdit) {
        guard let chain = edit.sell.chain else { return }
        model.reset(to: chain)
        model.sell = edit.sell
        model.buy = edit.buy
        let order = edit.order
        fillLimit(amountIn: order.remainingSell, minimumOut: order.minimumBuy, sell: edit.sell, buy: edit.buy)
        let options = Self.validities(chain)
        if let expires = order.expiresAt {
            let left = expires.timeIntervalSinceNow
            model.validFor = options.compactMap(\.seconds).first { $0 >= left } ?? options.compactMap(\.seconds).last ?? model.validFor
        } else if options.contains(where: { $0.seconds == nil }) {
            model.validFor = nil
        }
        model.editValidFor = model.validFor
        model.renewOnExpiry = LimitRenewalCenter.shared.isRenewing(order.id, session: session)
        model.editing = edit
        keepMinimum(order.minimumBuy)
    }

    /// O valor vendido e o preco de uma ordem que ja existiu, como o dono os digitaria: o da edicao e o do "Criar de novo".
    private func fillLimit(amountIn: BigUInt, minimumOut: BigUInt, sell: Asset, buy: Asset) {
        model.typePay(Fmt.plainDecimal(amountIn, decimals: sell.decimals))
        let sold = Fmt.double(amountIn, decimals: sell.decimals)
        if LimitPriceSide.of(sell: sell, buy: buy) == .buy {
            // Na compra, o preco do comprado, exato: lido de novo, ele da o mesmo minimo da ordem.
            if let text = LimitPriceSide.buyPriceText(amountIn: amountIn, minimumOut: minimumOut, sellDecimals: sell.decimals,
                                                      buyDecimals: buy.decimals, separator: Fmt.decimal) {
                model.targetPriceText = text
                model.autoTarget = nil
            }
        } else if sold > 0 {
            model.targetPriceText = Self.priceText(Fmt.double(minimumOut, decimals: buy.decimals) / sold)
            model.autoTarget = nil
        }
    }

    /// "Mesmo preco" e o mesmo minimo, enquanto o par, o valor e o preco forem os que o app preencheu (`keptMinimum`).
    private func keepMinimum(_ minimum: BigUInt) {
        if minimum.isZero || model.targetPriceText.isEmpty {
            model.keptMinimum = nil
        } else {
            model.keptMinimum = (pair: model.pairKey, amountText: model.amountText, priceText: model.targetPriceText, minimum: minimum)
        }
    }

    /// "Criar de novo" de uma troca que nao foi renovada (build 27, 17/12/2026): a ordem limite com o par, o valor, o preco,
    /// o prazo, os livros e o "Refazer quando vencer" dela, como se o dono os tivesse digitado. Nada e criado: a revisao, as
    /// conferencias do motor (o saldo, a soma das ordens abertas) e a assinatura sao as de sempre. A linha do cartao sai so
    /// quando esta ordem for enviada (`TradeReviewFlow.Item.recreatesDropped`).
    private func applyLimitPrefill() {
        guard let prefill = router.limitPrefill else { return }
        router.limitPrefill = nil
        guard fixedEdit == nil, let chain = prefill.sell.chain, tradeChains.contains(chain) else { return }
        router.tradeMode = .limit
        model.reset(to: chain)
        model.editing = nil
        model.sell = prefill.sell
        model.buy = prefill.buy
        fillLimit(amountIn: prefill.amountIn, minimumOut: prefill.minimumOut, sell: prefill.sell, buy: prefill.buy)
        let options = Self.validities(chain).compactMap(\.seconds)
        if let validFor = prefill.validFor {
            model.validFor = options.first { $0 >= validFor - 1 } ?? options.last ?? model.validFor
        } else if Self.validities(chain).contains(where: { $0.seconds == nil }) {
            model.validFor = nil
        }
        model.venue = prefill.venue
        model.renewOnExpiry = prefill.renew
        keepMinimum(prefill.minimumOut)
        model.recreating = (pair: model.pairKey, droppedID: prefill.droppedID)
        scrollToTop += 1
    }

    private func applyPreset() {
        guard let preset = router.tradePreset else { return }
        router.tradePreset = nil
        // A moeda de uma rede sem troca nao fica esperando: aplicada depois, ela mudaria a tela numa hora qualquer (15/12/2026).
        guard let chain = preset.asset.chain, tradeChains.contains(chain) else { return }
        router.tradeMode = .now
        model.reset(to: chain)
        if preset.sell {
            model.sell = preset.asset
            if model.buy == preset.asset { model.buy = TokenRegistry.tokens.first { $0.chainID == chain.id && $0.isStablecoin && $0 != preset.asset } ?? .native(chain) }
        } else {
            model.buy = preset.asset
            if model.sell == preset.asset { model.sell = TokenRegistry.tokens.first { $0.chainID == chain.id && $0.isStablecoin && $0 != preset.asset } }
        }
    }

    /// Com o recebido digitado, o valor a pagar e do app: a busca so recomeca quando o
    /// recebido, o par, a tolerancia ou a execucao (em partes) mudam.
    private var quoteKey: String {
        let amount = model.exactOut ? "recebe:\(model.receiveText)|\(model.inParts)" : "paga:\(model.amountText)"
        // A carteira tambem: a cotacao e os aceites sao da conta dela (revisao de 05/11/2026).
        return "\(session.selectedWallet?.id.uuidString ?? "")|\(model.chain.id)|\(model.sell?.id ?? "")|\(model.buy?.id ?? "")|\(amount)|\(slippage())|\(mode == .now)"
    }

    /// A tolerancia do pedido: a automatica (o par, o dia e a rede) ou a escolhida no
    /// controle. O impacto que a API do agregador informa nunca entra: uma API
    /// comprometida inflaria o impacto para alargar o proprio teto de perda (auditoria 3,
    /// M1). Ele so aparece como aviso na cotacao.
    private func slippage() -> Int {
        guard model.automaticSlippage, let sell = model.sell, let buy = model.buy else { return model.slippageBps }
        // A variacao do dia so da cotacao firme (pentest de 15/12/2026, D6): a de horas atras e de outro dia, e sem ela a
        // tolerancia automatica segue sem a volatilidade, como sem preco.
        let changes = [sell, buy].compactMap { $0.coingeckoID.flatMap { portfolio.firmQuote(coingeckoID: $0)?.change24h } }.map(abs)
        return AutoSlippage.basisPoints(sell: sell, buy: buy, chainID: model.chain.id, volatilityPercent: changes.max())
    }

    // MARK: Cabecalho

    // MARK: Agora

    private var fractionAction: ((Double) -> Void)? {
        guard hasBalance(model.sell) else { return nil }
        return { fraction in setFraction(fraction) }
    }

    private var nowForm: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 4) {
                AmountBox(title: String(localized: "Você paga"), asset: model.sell, amount: Binding(get: { model.amountText }, set: { model.typePay($0) }),
                          balance: balance(model.sell), balanceUpdating: balanceUpdating(model.sell), fiat: fiat(model.amountIn, model.sell),
                          editable: true, over: over,
                          loading: model.exactOut && model.solving, computed: model.exactOut,
                          onPick: { pick(.sell) }, onFraction: fractionAction)
                AmountBox(title: String(localized: "Você recebe"), asset: model.buy, amount: receiveBinding(computed: receiveText),
                          balance: balance(model.buy),
                          fiat: fiat(model.exactOut ? model.wantOut : (model.recalculating ? model.estimate ?? model.shownMinimum : model.shownMinimum), model.buy),
                          editable: true, over: false,
                          loading: !model.exactOut && model.amountIn != nil
                              && ((model.quoting && model.quote == nil) || (model.recalculating && model.estimate == nil)),
                          computed: !model.exactOut, recalculating: !model.exactOut && model.recalculating,
                          placeholder: receivePlaceholder(receiveText), keyboardDone: false,
                          onFocusChange: receiveFocus, onPick: { pick(.buy) }, onFraction: nil)
                    .overlay(alignment: .top) {
                        Button(action: flip) {
                            Image(systemName: "arrow.up.arrow.down").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.ink)
                                .rotationEffect(.degrees(Double(flipTurns) * 180))
                                .frame(width: 36, height: 36)
                                .background(Circle().fill(Palette.rail))
                                .overlay(Circle().stroke(Palette.void, lineWidth: 4))
                        }
                        .offset(y: -20)
                        .sensoryFeedback(.impact(weight: .light), trigger: flipTurns)
                        .accessibilityLabel("Inverter")
                    }
            }

            if let planError = model.planError {
                Banner(kind: .failure, title: planError).padding(.top, Space.md)
                    .accessibilityIdentifier("troca-erro-plano")
            }
            // c-218, regra do dono de 19/12/2026: a troca ou o envio anterior desta conta sem resposta da rede nao bloqueia a troca;
            // so um aviso em cautela, que nao desliga o "Revisar troca" e some sozinho quando o registro sai (`watchUnsureWarning`).
            if let wallet = session.selectedWallet, let account = wallet.account(model.chain) {
                TimelineView(.periodic(from: .now, by: 20)) { context in
                    if let warning = UnsureSendLedger.warning(session, wallet: wallet.id, chain: model.chain, address: account.address,
                                                              action: .swap, now: context.date) {
                        Banner(kind: .neutral, title: warning).flatStyle().padding(.top, Space.md)
                            .accessibilityIdentifier("troca-aviso-sem-resposta")
                    }
                    // c-220: na EVM, a fila de nonces deste aparelho, em cautela; nunca desliga o "Revisar troca".
                    if let warning = NonceQueue.swapWarning(session, wallet: wallet.id, chain: model.chain, address: account.address, asset: model.sell) {
                        Banner(kind: .neutral, title: warning).flatStyle().padding(.top, Space.md)
                            .accessibilityIdentifier("troca-aviso-fila")
                    }
                    // c-221 (L2): a troca antiga sem prazo que a fila tirou e que ainda pode executar.
                    if let warning = NonceQueue.stuckSwapWarning(session, wallet: wallet.id, chain: model.chain, address: account.address,
                                                                 now: context.date) {
                        Banner(kind: .neutral, title: warning).flatStyle().padding(.top, Space.md)
                            .accessibilityIdentifier("troca-aviso-troca-presa")
                    }
                }
            }
            if let quote = model.quote, let parts = quote.parts, let buy = model.buy {
                // Outra execucao: o aceite da cotacao sem comparacao era da outra, como na rota escolhida.
                ExecutionChoice(quote: quote, parts: parts, buy: buy, inParts: Binding(get: { model.inParts }, set: { value in
                    if value != model.inParts { model.clearUnanchoredAcceptance() }
                    model.inParts = value
                }))
                    .padding(.top, Space.md)
                    .transition(.opacity)
            }
            SlippageSlider(basisPoints: $model.slippageBps, automatic: $model.automaticSlippage, autoValue: slippage())
                .padding(.top, Space.lg)
            quoteLines.padding(.top, Space.lg)
            OpenOrdersSection(refresh: ordersRefresh, hidesWhenEmpty: true).padding(.top, Space.lg)
        }
    }

    private var receiveText: String {
        guard let buy = model.buy else { return "" }
        if model.recalculating, let estimate = model.estimate { return Fmt.plainDecimal(estimate, decimals: buy.decimals) }
        guard let minimum = model.shownMinimum else { return "" }
        return Fmt.plainDecimal(minimum, decimals: buy.decimals)
    }

    /// "Voce recebe" editavel: mostra o calculado ate o dono digitar. Com o teclado nele,
    /// o campo abre vazio, com o calculado de dica, e o que se digita vira o pedido.
    private func receiveBinding(computed: String) -> Binding<String> {
        Binding(
            get: { model.exactOut ? model.receiveText : (model.editingReceive ? "" : computed) },
            set: { text in
                if mode == .limit { typeLimitReceive(text) } else {
                    model.receiveText = text
                    model.exactOut = true
                }
            }
        )
    }

    private func receivePlaceholder(_ computed: String) -> String {
        !model.exactOut && model.editingReceive && !computed.isEmpty ? computed : "0"
    }

    /// Saiu do campo sem digitar nada: volta a valer o valor de entrada. Na troca
    /// imediata, o valor a pagar era do app e sai junto.
    private func receiveFocus(_ focused: Bool) {
        model.editingReceive = focused
        guard !focused, model.exactOut, model.receiveText.isEmpty else { return }
        model.exactOut = false
        if mode == .now { model.amountText = "" }
    }

    private var routeText: String {
        guard let quote = model.quote else { return "" }
        if model.inParts, quote.parts != nil { return String(localized: "Em partes pela CoW, conforme chega liquidez") }
        if quote.execution == .order { return String(localized: "Leilão da CoW, o melhor entre \(quote.providersCompared)") }
        // Sem comparacao, "o melhor entre" sugeriria a comparacao que o aviso nega (revisao de 05/11/2026).
        if quote.unanchored, quote.legs.count == 1, quote.singleSource || quote.providersCompared == 1 { return String(localized: "\(quote.legs[0].provider), sem comparação") }
        if let chosen = model.chosenProvider, chosen.pair == model.pairKey, quote.legs.first?.provider == chosen.provider {
            return String(localized: "\(chosen.provider), escolhido por você")
        }
        return quote.legs.count > 1
            ? String(localized: "Dividida entre \(quote.legs.count) provedores para você receber mais")
            : String(localized: "\(quote.legs.first?.provider ?? ""), o melhor entre \(quote.providersCompared)")
    }

    @ViewBuilder
    private var quoteLines: some View {
        if let quote = model.quote, let sell = model.sell, let buy = model.buy {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.xs) {
                    Button { model.invertedRate.toggle() } label: {
                        Text(rateText(quote, sell: sell, buy: buy)).typeStyle(.note).foregroundStyle(Palette.ink)
                            .lineLimit(1).minimumScaleFactor(0.8)
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                    // A proxima cotacao num relogio redondo, com os segundos no meio (pedido do
                    // dono, 17/10/2026).
                    QuoteTimer(seconds: model.nextRefresh, total: 15, refreshing: model.quoting)
                }
                Button { routeSheet = true } label: {
                    HStack(spacing: 6) {
                        HStack(spacing: -6) {
                            ForEach(Array(quote.legs.prefix(3).enumerated()), id: \.offset) { _, leg in
                                ProviderLogo(name: leg.provider, size: 20)
                                    .overlay(Circle().stroke(Palette.void, lineWidth: 2))
                            }
                        }
                        Text(routeText)
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1)
                        Spacer(minLength: 4)
                        Text("Ver rota").typeStyle(.note).fontWeight(.semibold).foregroundStyle(Palette.ink)
                    }
                }
                .buttonStyle(.plain)
                feeLine(quote)
                transferFeeLine(quote)
                // Os poderes que o dono do contrato do token comprado ainda tem (token da lista): uma frase fixa por poder, no
                // maximo duas. "Verificado" nao quer dizer "sem risco" (pedido do dono, 08/12/2026). Igual no Android.
                ForEach(TokenRegistry.powerNotes(for: buy), id: \.self) { note in
                    Text(note).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                }
                if model.exactOut, model.shortOfTarget {
                    Text("A liquidez de agora não chega a \(model.receiveText) \(buy.symbol). O garantido fica em \(Fmt.crypto(model.shownMinimum ?? quote.minimumOut, decimals: buy.decimals, symbol: buy.symbol, style: .full)).")
                        .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                }
                if let unverified = [sell, buy].first(where: { $0.origin != nil }) {
                    // Em cinza, o texto secundario de sempre, sem cor de alerta (pedido do dono, 23/10/2026).
                    Text("\(unverified.symbol) não está na lista verificada da Escalibur. Qualquer pessoa cria um token com qualquer nome, e alguns deixam comprar mas não deixam vender. Confira o contrato antes.")
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                }
                impactLine(quote)
                if quote.unanchored { unanchoredLine(quote) }
                // B4: em partes (a ordem da CoW) o aviso nao aparece; a ordem fica dentro de 5% da referencia por regra propria.
                if quote.belowMarketBps(inParts: model.inParts) != nil { belowMarketLine(quote) }
                Button { withAnimation(Motion.flip) { model.showDetails.toggle() } } label: {
                    HStack(spacing: 4) {
                        Text("Detalhes").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                            .rotationEffect(.degrees(model.showDetails ? 180 : 0))
                    }
                }
                .buttonStyle(.plain)
                if model.showDetails {
                    let inParts = model.inParts && quote.parts != nil
                    detail(String(localized: "Garantido"), Fmt.crypto(model.shownMinimum ?? quote.minimumOut, decimals: buy.decimals, symbol: buy.symbol, style: .full))
                    detail(String(localized: "Cotação do provedor"), Fmt.crypto(inParts ? quote.parts?.expectedOut ?? quote.expectedOut : quote.expectedOut,
                                                             decimals: buy.decimals, symbol: buy.symbol, style: .full))
                    if quote.execution == .order || inParts {
                        detail(String(localized: "Prazo da ordem"), inParts ? String(localized: "1 hora") : String(localized: "30 minutos"))
                    }
                    if let impact = quote.priceImpactPercent { detail(String(localized: "Impacto no preço"), "\(Fmt.grouped(impact, fractionDigits: 2))%") }
                    if model.chain == .ethereum, session.metadata.settings.mevProtection { detail(String(localized: "Proteção contra robôs"), String(localized: "ligada")) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // A cotacao de um pedido que ja mudou fica apagada ate a nova chegar.
            .opacity(model.recalculating ? 0.45 : 1)
            .animation(Motion.crossfade, value: model.recalculating)
            .transition(.opacity)
        } else if let error = model.error {
            Banner(kind: .neutral, title: error)
        }
    }

    @ViewBuilder
    private func impactLine(_ quote: TradeQuote) -> some View {
        switch PriceImpact.level(quote.priceImpactPercent) {
        case .normal: EmptyView()
        case .visible:
            Text("Impacto no preço \(Fmt.grouped(quote.priceImpactPercent ?? 0, fractionDigits: 2))%").typeStyle(.note).foregroundStyle(Palette.down)
        case .confirm:
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Esta ordem move o preço em \(Fmt.grouped(quote.priceImpactPercent ?? 0, fractionDigits: 1))%. Dividir em ordens menores ajuda.")
                    .typeStyle(.note).foregroundStyle(Palette.down).fixedSize(horizontal: false, vertical: true)
                // O aceite grava o impacto da cotacao desenhada, e so se ela e a do pedido de agora: o toque numa cotacao
                // antiga (a busca do valor novo correndo) nao aceita o impacto de uma que o dono ainda nao viu (pentest
                // final de 07/12/2026), como a caixa da cotacao sem comparacao. Desmarcar vale sempre.
                Toggle(isOn: Binding(get: { model.acceptedHighImpact },
                                     set: { accepted in
                                         guard accepted else { model.acceptedImpactPercent = nil; return }
                                         guard model.quoteIsCurrent, model.quote == quote else { return }
                                         model.acceptedImpactPercent = quote.priceImpactPercent
                                     })) {
                    Text("Entendo e quero trocar assim").typeStyle(.note).foregroundStyle(Palette.ink)
                }
                .tint(Palette.down)
                .disabled(!model.quoteIsCurrent)
            }
        case .severe:
            // A partir de 15% (decisao do dono em 09/12/2026): o aviso vermelho com a porcentagem e a perda, e o mesmo aceite da
            // confirmacao, preso ao impacto desenhado. Antes a troca era recusada aqui ("Impacto no preço alto demais").
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(severeImpactText(quote)).typeStyle(.note).foregroundStyle(Palette.down).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("impacto-vermelho")
                Toggle(isOn: Binding(get: { model.acceptedHighImpact },
                                     set: { accepted in
                                         guard accepted else { model.acceptedImpactPercent = nil; return }
                                         guard model.quoteIsCurrent, model.quote == quote else { return }
                                         model.acceptedImpactPercent = quote.priceImpactPercent
                                     })) {
                    Text("Entendo e quero trocar assim").typeStyle(.note).foregroundStyle(Palette.ink)
                }
                .tint(Palette.down)
                .disabled(!model.quoteIsCurrent)
            }
        }
    }

    /// "Esta troca perde 18% para o impacto no preço. Você recebe cerca de R$ 40,00 a menos.": a perda na moeda do dono, pelo
    /// preco do comprado; sem preco, em unidades do token; sem a conta, so a porcentagem. Igual no Android.
    private func severeImpactText(_ quote: TradeQuote) -> String {
        let percent = TradeText.feePercent(UInt32(clamping: max(0, quote.severeImpactBps ?? 0)))
        guard let loss = quote.severeImpactLoss else { return String(localized: "Esta troca perde \(percent) para o impacto no preço.") }
        let lost: String
        if let price = price(quote.buy) {
            lost = Fmt.fiat(Fmt.double(loss, decimals: quote.buy.decimals) * price, session.currency)
        } else {
            lost = TradeText.tokenAmount(loss, decimals: quote.buy.decimals, symbol: quote.buy.symbol)
        }
        return String(localized: "Esta troca perde \(percent) para o impacto no preço. Você recebe cerca de \(lost) a menos.")
    }

    /// A taxa que o proprio token cobra, numa linha so dela (nunca na tolerancia: o minimo ja vem sem ela). Acima de 10% por
    /// transferencia, o aviso e o aceite, presos a taxa desenhada, como o do impacto. Igual no Android.
    @ViewBuilder
    private func transferFeeLine(_ quote: TradeQuote) -> some View {
        if let fee = quote.transferFee {
            // M1 do fecho de 08/12/2026: a perda que so a simulacao da troca mostrou nao e dita como taxa do token, e pede o
            // aceite em qualquer valor (`TradeTransferFee.fromSimulation`).
            if fee.fromSimulation {
                Text("Na simulação chegou \(TradeText.feePercent(fee.maxBps)) a menos").typeStyle(.note).foregroundStyle(Palette.caution)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                let text = String(localized: "\(TradeText.feePercent(fee.maxBps)) em cada transferência")
                Text("Taxa do token: \(text)").typeStyle(.note).foregroundStyle(fee.needsConsent ? Palette.caution : Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if fee.needsConsent {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(fee.fromSimulation ? String(localized: "A estimativa e o mínimo já descontam essa diferença.")
                         : String(localized: "O que chega à sua carteira já vem sem a taxa. Para vender depois, ela é cobrada de novo."))
                        .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                    Toggle(isOn: Binding(get: { model.acceptsTransferFee && model.acceptedTransferFeeBps != nil },
                                         set: { accepted in
                                             guard accepted else { model.acceptedTransferFeeBps = nil; return }
                                             guard model.quoteIsCurrent, model.quote == quote else { return }
                                             model.acceptedTransferFeeBps = fee.maxBps
                                         })) {
                        Text("Entendo e quero trocar assim").typeStyle(.note).foregroundStyle(Palette.ink)
                    }
                    .tint(Palette.caution)
                    .disabled(!model.quoteIsCurrent)
                }
            }
        }
    }

    /// A cotacao mais de 5% abaixo do preco de mercado (decisao do dono em 08/12/2026): o aviso com a porcentagem e a caixa
    /// do aceite, sem recusa por preco. Acima de 15%, em vermelho (a cor de queda) e com a perda na moeda do dono.
    private func belowMarketLine(_ quote: TradeQuote) -> some View {
        let waiting = model.recalculating || (model.exactOut && model.solving)
        let deviation = quote.belowMarketBps(inParts: model.inParts) ?? 0
        let severe = TradeMarketGap.band(deviation) == .severe
        let percent = TradeText.feePercent(UInt32(max(0, deviation)))
        let text = severe ? String(localized: "Esta cotação está \(percent) abaixo do preço de mercado. Você recebe cerca de \(belowMarketLossText(quote)) a menos.")
            : String(localized: "Esta cotação está \(percent) abaixo do preço de mercado.")
        return VStack(alignment: .leading, spacing: Space.xs) {
            Text(text).typeStyle(.note).foregroundStyle(severe ? Palette.down : Palette.caution).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(severe ? "abaixo-do-mercado-vermelho" : "abaixo-do-mercado")
            // O aceite grava a cotacao desenhada e parada, como o da cotacao sem comparacao. Desmarcar vale sempre.
            ConsentCheckbox(checked: Binding(get: { model.acceptedBelowMarket != nil && model.acceptsBelowMarket },
                                             set: { accepted in
                                                 guard accepted else { model.clearBelowMarketAcceptance(); return }
                                                 guard !(model.recalculating || (model.exactOut && model.solving)), model.quote == quote else { return }
                                                 model.acceptedBelowMarket = TradeBelowMarketAcceptance(pair: model.belowMarketKey, quote: quote,
                                                                                                        inParts: model.inParts)
                                                 model.belowMarketDropNotice = false
                                             }),
                            text: String(localized: "Entendo que vou receber menos que o preço de mercado."))
                .disabled(waiting)
                .accessibilityIdentifier("aceite-abaixo-do-mercado")
            if model.belowMarketDropNotice {
                Text("A cotação mudou. Confira e marque de novo.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
            }
        }
        .onChange(of: model.belowMarketDropNotice, initial: true) { _, dropped in
            if dropped { AccessibilityNotification.Announcement(String(localized: "A cotação mudou. Confira e marque de novo.")).post() }
        }
    }

    /// A perda contra a referencia: na moeda do dono, pelo preco do comprado; sem preco, em unidades do token.
    private func belowMarketLossText(_ quote: TradeQuote) -> String {
        let loss = quote.belowMarketLoss(inParts: model.inParts) ?? 0
        if let price = price(quote.buy) {
            return Fmt.fiat(Fmt.double(loss, decimals: quote.buy.decimals) * price, session.currency)
        }
        return TradeText.tokenAmount(loss, decimals: quote.buy.decimals, symbol: quote.buy.symbol)
    }

    /// So uma fonte de cotacao e sem preco de referencia: o aviso e a caixa do aceite (pedido do dono,
    /// 05/11/2026). A caixa prende a cotacao desenhada; enquanto a do pedido novo nao chega, ela nao muda.
    private func unanchoredLine(_ quote: TradeQuote) -> some View {
        let waiting = model.recalculating || (model.exactOut && model.solving)
        return VStack(alignment: .leading, spacing: Space.xs) {
            Text("Não há preço de referência do mercado para comparar com esta cotação. Um preço manipulado não seria percebido pela carteira.")
                .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
            // O aceite grava a cotacao desenhada: uma recotacao que chegou depois do desenho nao leva o toque.
            ConsentCheckbox(checked: Binding(get: { model.acceptsUnanchored },
                                             set: { accepted in
                                                 // Desmarcar vale sempre; marcar, so na cotacao desenhada e parada.
                                                 guard accepted else { model.clearUnanchoredAcceptance(); return }
                                                 guard !(model.recalculating || (model.exactOut && model.solving)), model.quote == quote,
                                                       let terms = model.unanchoredTerms else { return }
                                                 model.acceptedUnanchored = (model.pairKey, quote.amountIn, terms.inParts, quote.minimumOut(inParts: terms.inParts))
                                                 model.unanchoredDropNotice = false
                                             }),
                            text: String(localized: "Entendo que agora não há preço de referência do mercado e que o preço pode estar manipulado."))
                .disabled(waiting)
                .accessibilityIdentifier("aceite-sem-comparacao")
            if model.unanchoredDropNotice {
                Text("A cotação mudou. Confira e marque de novo.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
            }
        }
        // O botao apaga sozinho quando o aceite cai: quem usa o VoiceOver ouve por que.
        .onChange(of: model.unanchoredDropNotice, initial: true) { _, dropped in
            if dropped { AccessibilityNotification.Announcement(String(localized: "A cotação mudou. Confira e marque de novo.")).post() }
        }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).typeStyle(.note).foregroundStyle(Palette.inkSoft)
            Spacer()
            Text(value).typeStyle(.note).foregroundStyle(Palette.ink)
        }
    }

    /// O preco pelo garantido: o mesmo numero de "Voce recebe".
    private func rateText(_ quote: TradeQuote, sell: Asset, buy: Asset) -> String {
        let inAmount = Fmt.double(quote.amountIn, decimals: sell.decimals)
        let outAmount = Fmt.double(model.shownMinimum ?? quote.minimumOut, decimals: buy.decimals)
        guard inAmount > 0, outAmount > 0 else { return "" }
        if model.invertedRate {
            return Self.rateLine(inAmount / outAmount, base: buy.symbol, quote: sell.symbol, amount: outAmount)
        }
        return Self.rateLine(outAmount / inAmount, base: sell.symbol, quote: buy.symbol, amount: inAmount)
    }

    /// "1 SOL = 180,25 USDC". Com o preco pequeno demais para seis casas (um token de fracao
    /// de centavo), a base e a potencia de dez logo abaixo do valor da troca: com 10 milhoes de
    /// SHI, "10.000.000 SHI = 0,5829 USDT", e nao "1 bi SHI = 58,29 USDT", longe do que o dono
    /// digitou (pedido do dono, 23/10/2026). Sem o valor, a base cresce de mil em mil, como
    /// antes: "1 mi BNBFROG = 12,34 USDT", nunca "= 0" (17/10/2026).
    static func rateLine(_ rate: Double, base: String, quote: String, amount: Double? = nil) -> String {
        guard rate.isFinite, rate > 0, rate < 0.001 else {
            return "1 \(base) = \(Fmt.grouped(rate, fractionDigits: 6, trimZeros: true)) \(quote)"
        }
        if let amount, amount.isFinite, amount >= 10, amount < 1e15 {
            let unit = pow(10, floor(log10(amount)))
            let scaled = rate * unit
            if scaled >= 1e-6 {
                let digits = scaled >= 1 ? 4 : min(12, max(4, 3 - Int(floor(log10(scaled)))))
                return "\(Fmt.grouped(unit, fractionDigits: 0)) \(base) = \(Fmt.grouped(scaled, fractionDigits: digits, trimZeros: true)) \(quote)"
            }
        }
        let units = [String(localized: "1 mil"), String(localized: "1 mi"), String(localized: "1 bi"), String(localized: "1 tri"), String(localized: "1 quatri")]
        var scaled = rate
        var index = -1
        while scaled < 1, index < units.count - 1 {
            scaled *= 1_000
            index += 1
        }
        return "\(units[index]) \(base) = \(Fmt.grouped(scaled, fractionDigits: scaled < 1 ? 6 : 4, trimZeros: true)) \(quote)"
    }

    /// A bomba de combustivel e a taxa da rede na moeda do dono. Sem estimativa ou sem preco,
    /// o aviso de que ela aparece na revisao.
    @ViewBuilder
    private func feeLine(_ quote: TradeQuote) -> some View {
        // A taxa e a estimada pelo provedor da troca, e nao a do plano: por isso o "≈". Em partes, a
        // conta e outra (aprovacao, embrulho e a taxa da CoW no token): fica a da revisao
        // (auditoria de 03/11/2026).
        if !(model.inParts && quote.parts != nil), let fee = quote.networkFeeFiat(price: { price($0) }) {
            let value = Fmt.fiat(fee, session.currency)
            HStack(spacing: 5) {
                Image(systemName: "fuelpump").font(.system(size: 12, weight: .semibold))
                Text("\("≈ " + value) · sem taxa da Escalibur").typeStyle(.note)
            }
            .foregroundStyle(Palette.inkSoft)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(localized: "Taxa da rede \(value), sem taxa da Escalibur"))
        } else {
            Text("Sem taxa da Escalibur. A taxa da rede aparece na revisão.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
        }
    }

    // MARK: Ordem limite

    /// c-222: com o "Max" na nativa escolhido, a linha curta de que ele ja esta sem a taxa (e a reserva) da rede.
    private var limitMaxNote: String? {
        guard model.maxNative, model.sell?.kind == .native, !model.amountText.isEmpty else { return nil }
        return LimitNativeShortfall.maxNote(model.chain)
    }

    private var limitForm: some View {
        VStack(alignment: .leading, spacing: 4) {
            AmountBox(title: String(localized: "Você vende"), asset: model.sell, amount: Binding(get: { model.amountText }, set: { model.typePay($0) }),
                      balance: balance(model.sell), balanceUpdating: balanceUpdating(model.sell), fiat: fiat(model.amountIn, model.sell),
                      editable: true, over: over,
                      computed: model.exactOut && model.limitDerives == .amount,
                      note: limitMaxNote,
                      onPick: { pick(.sell) }, onFraction: setFraction)
            VStack(alignment: .leading, spacing: Space.xs) {
                // Na compra (pagando com stablecoin ou BNB), o preco e o do token comprado, no que se paga.
                Text("Quando 1 \(pricedAsset?.symbol ?? "") valer").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .accessibilityIdentifier("limite-rotulo-preco")
                HStack(alignment: .firstTextBaseline) {
                    // O mesmo campo de numero do valor (`TradeAmountInput`): o milhar da regiao enquanto digita, o separador
                    // tocado vira o decimal da regiao, e o texto que o leitor nao entende fica em erro.
                    let shownPrice = TradeAmountInput.shown(model.targetPriceText)
                    TextField("0", text: Binding(get: { shownPrice }, set: { text in
                        guard text != shownPrice else { return }
                        model.targetPriceText = TradeAmountInput.edited(text, from: model.targetPriceText, grouped: true)
                        limitPriceChanged()
                    }))
                        .font(.system(size: 28, weight: .bold).monospacedDigit()).foregroundStyle(limitPriceUnreadable ? Palette.down : Palette.ink)
                        .keyboardType(.decimalPad)
                        .accessibilityIdentifier("limite-preco")
                    Text(priceUnit?.symbol ?? "").typeStyle(.action).foregroundStyle(Palette.inkSoft)
                }
                if let note = TradeAmountInput.fieldNote(model.targetPriceText, decimals: LimitPriceSide.priceScale) {
                    // O texto que o leitor nao entende: a linha diz o que fazer, em vez do botao morto sem explicacao.
                    Text(note).typeStyle(.note).foregroundStyle(Palette.down).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("limite-preco-erro")
                } else if let compact = Fmt.compactZeros(model.targetPriceText) {
                    // So com o texto que o leitor entende (`compactZeros`): antes o ponto colado aparecia aqui como virgula,
                    // como se tivesse sido entendido.
                    Text("\(compact) \(priceUnit?.symbol ?? "")").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        .accessibilityLabel("\(model.targetPriceText) \(priceUnit?.symbol ?? "")")
                }
                HStack(spacing: Space.xs) {
                    // Na venda, acima do mercado; na compra, o token comprado mais barato.
                    ForEach([0, 5, 10, 20], id: \.self) { percent in
                        Chip(title: percent == 0 ? String(localized: "Atual") : "\(priceSide == .buy ? "-" : "+")\(percent)%") { setTarget(percent) }
                    }
                }
                // L3: sem a cotacao firme, os botoes nao preenchem nada.
                .disabled(marketPriceInField == nil)
                .opacity(marketPriceInField == nil ? 0.45 : 1)
            }
            .padding(Space.md)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
            limitSanityLine
            if let planError = model.planError {
                Banner(kind: .failure, title: planError).padding(.vertical, Space.xs)
                    .accessibilityIdentifier("troca-erro-plano")
            }
            AmountBox(title: String(localized: "Você recebe"), asset: model.buy, amount: receiveBinding(computed: limitReceiveText), balance: balance(model.buy),
                      fiat: nil, editable: true, over: false, computed: !model.exactOut, placeholder: receivePlaceholder(limitReceiveText),
                      keyboardDone: false, onFocusChange: receiveFocus, onPick: { pick(.buy) }, onFraction: nil)
            VStack(alignment: .leading, spacing: Space.xs) {
                let options = Self.validities(model.chain)
                if options.isEmpty {
                    Text("Na \(model.chain.name) a oferta não tem prazo: fica até executar ou você cancelar.")
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Vale por").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Space.xs) {
                            ForEach(options, id: \.title) { option in
                                Chip(title: option.title, selected: model.validFor == option.seconds) { model.validFor = option.seconds }
                            }
                        }
                    }
                }
                // Em qualquer livro: so na CoW, so na 1inch e nas duas (29/11/2026).
                if model.validFor != nil, LimitRenewalCenter.supports(model.chain) {
                    renewToggle.padding(.top, Space.xs)
                        #if DEBUG
                        .background { DemoScrollToRenew() }
                        #endif
                }
            }
            .padding(.top, Space.sm)
            if let notice = limitSupportNotice {
                // O livro que nao negocia este token, dito antes de qualquer assinatura.
                // Em cautela so na taxa do token vendido com a 1inch oferecida (`noticeIsCaution`); os outros, em falha.
                Banner(kind: limitSupport.noticeIsCaution(oneInchOffered: venueOptions.contains(.oneInch)) ? .caution : .failure,
                       title: notice).padding(.top, Space.sm)
                    .accessibilityIdentifier("limite-aviso-livro")
            }
            if venueAvailable, model.editing == nil { venuePicker.padding(.top, Space.sm) }
            // A fria com o firmware de antes de 2.13.1.6: a ordem fica so na CoW, e a tela diz por que (numa linha).
            if model.editing == nil, session.selectedWallet?.coldWithoutOneInch == true, OneInchProtocol.supports(model.chain) {
                Text("Esta Escalibur Cold cria a ordem só na CoW. Para usar a 1inch, atualize o firmware do aparelho.")
                    .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("limite-fria-so-cow")
            }
            if let engine {
                Text(engine.limitCustodyNote).typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                    .fixedSize(horizontal: false, vertical: true)
                if fixedEdit == nil { OpenOrdersSection(refresh: ordersRefresh).padding(.top, Space.lg).id(Self.ordersID) }
            }
        }
    }

    /// Os livros que esta ordem aceita (`LimitOrderVenue.options`, a mesma regra do Android): a Escalibur Cold, a rede sem a
    /// 1inch e a edicao ficam so com a CoW; a compra da moeda nativa nao vai nas duas.
    private var venueOptions: [LimitOrderVenue] {
        LimitOrderVenue.options(chain: model.chain, sell: model.sell, buy: model.buy,
                                cold: session.selectedWallet?.coldWithoutOneInch == true, editing: model.editing != nil, support: limitSupport)
    }

    /// Com o aviso da fila de nonces na tela (a revisao esperou um minuto e a transacao anterior ainda nao confirmou): confere
    /// de novo a cada 10 segundos e apaga o aviso quando a conta solta, como o envio. So apaga o aviso que e o da fila.
    private func watchQueueNotice() async {
        guard let shown = model.planError, let wallet = session.selectedWallet, let account = wallet.account(model.chain) else { return }
        func reason() -> String? {
            NonceQueue.blockedReason(session, wallet: wallet.id, chain: model.chain, address: account.address, asset: model.sell, usesNonce: false)
        }
        guard reason() == shown else { return }
        while !Task.isCancelled, model.planError == shown {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, reviewing == nil else { continue }
            await NonceQueue.prune(session, wallet: wallet.id, chain: model.chain, address: account.address)
            guard !Task.isCancelled else { return }
            if reason() == nil {
                if model.planError == shown { model.planError = nil }
                return
            }
        }
    }

    /// c-218: com o aviso da troca ou do envio sem resposta na tela da troca (em cautela, que nao bloqueia nada), confere de novo
    /// no ritmo da fila (`QueueWatchPace`: 10 s nos dois primeiros minutos, 30 s depois), por ate uma hora, para o aviso sumir
    /// quando o registro sai. So pergunta a rede com o aviso na tela e sem revisao aberta; nunca mexe no botao.
    private func watchUnsureWarning() async {
        guard mode == .now, let wallet = session.selectedWallet, let account = wallet.account(model.chain) else { return }
        let chain = model.chain
        let started = ContinuousClock.now
        while !Task.isCancelled {
            let elapsed = ContinuousClock.now - started
            guard elapsed < .seconds(UnsureBlockText.watchLimit) else { return }
            try? await Task.sleep(for: .seconds(QueueWatchPace.seconds(elapsed: TimeInterval(elapsed.components.seconds))))
            guard !Task.isCancelled, reviewing == nil else { continue }
            // c-220: o aviso da fila de nonces da EVM tambem, podado do mesmo jeito para sumir quando a anterior aparece ou confirma.
            if NonceQueue.stuckSwapWarning(session, wallet: wallet.id, chain: chain, address: account.address) != nil {
                await NonceQueue.settleStuckSwaps(session, wallet: wallet.id, chain: chain, address: account.address)
            }
            if NonceQueue.swapWarning(session, wallet: wallet.id, chain: chain, address: account.address, asset: model.sell) != nil {
                await NonceQueue.prune(session, wallet: wallet.id, chain: chain, address: account.address)
                continue
            }
            guard UnsureSendLedger.warning(session, wallet: wallet.id, chain: chain, address: account.address, action: .swap) != nil else { continue }
            await UnsureSendLedger.prune(session, wallet: wallet.id, chain: chain, address: account.address)
        }
    }

    /// O par do modo Limite; vazio fora dele ou sem par (a consulta dos livros nem sai).
    private var limitPairKey: String {
        guard mode == .limit, let sell = model.sell, let buy = model.buy else { return "" }
        return "\(model.chain.id)|\(sell.id)|\(buy.id)"
    }

    /// O que os livros disseram deste par; sem resposta para ele, nada a dizer.
    private var limitSupport: LimitOrderPairSupport {
        guard let known = model.limitSupport, known.pair == limitPairKey else { return .open }
        return known.support
    }

    /// Pergunta aos livros, ao escolher o par no modo Limite, se negociam o token: leitura publica, com endereco sorteado
    /// (`TradeEngine.limitOrderSupport`). Antes a recusa da CoW so chegava depois de o dono assinar e pagar as autorizacoes.
    private func refreshLimitSupport() async {
        let key = limitPairKey
        guard !key.isEmpty, let engine, engine.supportsLimitOrders, let sell = model.sell, let buy = model.buy else { return }
        #if DEBUG
        // `-tela limite-sem-sonda`: a resposta fixada pela demonstracao, sem rede (15/12/2026).
        if let fixed = DebugDemo.limitSupport {
            model.limitSupport = (key, fixed)
            return
        }
        #endif
        // A sonda da taxa sem resposta (`LimitOrderPairSupport.checksAgain`, 15/12/2026): pergunta de novo a cada 15 s,
        // algumas vezes, enquanto o par for o mesmo; nada disso e guardado no motor. A sonda que nunca responde (a rede ou
        // o token sem a v2, `transferFeeUncheckable...`) nao pergunta de novo.
        for attempt in 0..<8 {
            if attempt > 0 {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, key == limitPairKey else { return }
            }
            let support = await engine.limitOrderSupport(sell: sell, buy: buy, amountIn: model.amountIn)
            guard !Task.isCancelled, key == limitPairKey else { return }
            model.limitSupport = (key, support)
            guard support.checksAgain else { return }
        }
    }

    /// A resposta dos livros para este par ainda nao chegou, e o comprado pede a resposta antes da ordem (fora da lista do
    /// app, ou da lista com taxa, `LimitOrderPairSupport.awaitsAnswer`): o botao espera (15/12/2026). Os pares comuns da
    /// lista seguem sem esperar, como antes.
    private var limitSupportPending: Bool {
        guard !limitPairKey.isEmpty, model.limitSupport?.pair != limitPairKey else { return false }
        return LimitOrderPairSupport.awaitsAnswer(chain: model.chain, buy: model.buy)
    }

    /// O aviso do par que um livro nao negocia, no texto do Kit (o mesmo do Android e da recusa do motor).
    private var limitSupportNotice: String? {
        limitSupport.notice(oneInchOffered: venueOptions.contains(.oneInch))
    }

    /// O livro que a ordem usa de fato, o marcado na tela: nunca "Nas duas" quando ela iria so para a CoW.
    private var effectiveVenue: LimitOrderVenue {
        LimitOrderVenue.effective(model.venue, chain: model.chain, sell: model.sell, buy: model.buy,
                                  cold: session.selectedWallet?.coldWithoutOneInch == true, editing: model.editing != nil, support: limitSupport)
    }

    /// A escolha do livro aparece quando ha mais de um livro para esta ordem, ou quando um livro saiu por nao negociar o
    /// token e sobrou um: o dono ve onde a ordem fica e a nota dele (cancelar na 1inch e sempre na rede).
    private var venueAvailable: Bool { venueOptions.count > 1 || (limitSupport != .open && !venueOptions.isEmpty) }

    private var venuePicker: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Onde a ordem fica").typeStyle(.note).foregroundStyle(Palette.inkSoft)
            HStack(spacing: Space.xs) {
                if venueOptions.contains(.both) {
                    Chip(title: String(localized: "Nas duas"), selected: effectiveVenue == .both) { VenueLogos(venue: .both) } action: { model.venue = .both }
                        .accessibilityIdentifier("ordem-livro-duas")
                }
                if venueOptions.contains(.oneInch) {
                    Chip(title: String(localized: "Só 1inch"), selected: effectiveVenue == .oneInch) { VenueLogos(venue: .oneInch) } action: { model.venue = .oneInch }
                        .accessibilityIdentifier("ordem-livro-1inch")
                }
                if venueOptions.contains(.cow) {
                    Chip(title: String(localized: "Só CoW"), selected: effectiveVenue == .cow) { VenueLogos(venue: .cow) } action: { model.venue = .cow }
                        .accessibilityIdentifier("ordem-livro-cow")
                }
            }
            Group {
                switch effectiveVenue {
                case .both:
                    // Duas ordens independentes (decisao do dono, 29/11/2026): as duas podem executar. O texto e o do Kit; a
                    // revisao repete e pede o aceite.
                    Text(DualLimitPlanner.dualWhereText()).foregroundStyle(Palette.ink)
                case .oneInch:
                    Text("A ordem fica só na 1inch. Cancelar é sempre na rede, pagando a taxa da rede.")
                case .cow:
                    Text("A ordem fica só na CoW, como sempre.")
                }
            }
            .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Refazer quando vencer. Sem servidor e com a chave so no iPhone, nada assina
    /// sozinho: o app avisa e pergunta, e refazer pede o Face ID ou o PIN.
    private var renewToggle: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Toggle(isOn: Binding(get: { model.renewOnExpiry }, set: { on in
                model.renewOnExpiry = on
                if on { Task { _ = await PriceAlertCenter.requestPermission() } }
            })) {
                Text("Refazer quando vencer").typeStyle(.row).foregroundStyle(Palette.ink)
            }
            .tint(Palette.accent)
            .accessibilityIdentifier("refazer-ordem")
            Group {
                // A fria: quem assina a ordem refeita e a Escalibur Cold, e nao o Face ID ou o PIN deste iPhone.
                if session.selectedWallet?.isCold == true {
                    Text("Quando o prazo acabar, com a Escalibur Cold aberta no app, ele pergunta se refaz com o mesmo preço. Você confere e assina na Escalibur Cold.")
                } else {
                    Text("Quando o prazo acabar, o iPhone avisa e o app pergunta se refaz com o mesmo preço. Refazer pede o seu Face ID ou PIN: sem você, ninguém assina uma ordem nova com a sua chave.")
                }
            }
            .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Onde o preco limite fica em relacao ao mercado (auditoria 2, M6). No XRP Ledger
    /// e na Stellar a ordem abaixo do mercado cruza o livro na hora e vai vendendo ate
    /// o preco digitado; um zero a menos vira prejuizo imediato.
    enum LimitSanity: Equatable {
        case fine
        /// Abaixo do mercado, em % (positivo): pede confirmacao.
        case below(Double)
        /// Abaixo demais: quase certamente erro de digitacao, bloqueia.
        case farBelow(Double)
        /// Muitas vezes acima: nao perde nada, mas provavelmente nunca executa.
        case farAbove(Double)
        /// Sem preco de mercado para comparar: pede confirmacao.
        case unknown
    }

    /// O preco de um ativo na moeda do app: o da lista pelo id do CoinGecko, o de fora da
    /// lista pelo contrato. `firm`: so a cotacao que decide (`Portfolio.firmQuote`, pentest de 15/12/2026, D6).
    private func price(_ asset: Asset, firm: Bool = false) -> Double? {
        let value = firm ? portfolio.firmQuote(asset)?.price
            : asset.coingeckoID.flatMap { portfolio.quotes[$0]?.price } ?? portfolio.tokenQuotes[asset.id]?.price
        return value.flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
    }

    /// Quanto do comprado vale 1 do vendido, pelos precos do app: o sentido da ordem gravada. Preenche o campo e mostra;
    /// a conferencia do preco (`limitSanity`) usa `firmMarketRate`.
    private var marketRate: Double? {
        guard let sell = model.sell, let buy = model.buy, let sellPrice = price(sell), let buyPrice = price(buy) else { return nil }
        return sellPrice / buyPrice
    }

    /// O mesmo, so com as cotacoes firmes (pentest de 15/12/2026, D6): o "abaixo do mercado" nunca compara com um preco de
    /// horas atras (o cache da abertura, o convertido na troca de moeda). Sem elas, `.unknown`, que pede o aceite.
    private var firmMarketRate: Double? {
        guard let sell = model.sell, let buy = model.buy, let sellPrice = price(sell, firm: true), let buyPrice = price(buy, firm: true)
        else { return nil }
        return sellPrice / buyPrice
    }

    /// Em que sentido o campo do preco le e mostra (pedido do dono, 27/11/2026): pagando com
    /// stablecoin ou BNB, e uma compra, e o preco e o do token comprado (`LimitPriceSide`).
    private var priceSide: LimitPriceSide {
        guard let sell = model.sell, let buy = model.buy else { return .sell }
        return LimitPriceSide.of(sell: sell, buy: buy)
    }

    /// O token cujo preco o campo mostra ("Quando 1 ETH valer"), e a moeda em que o preco vem.
    private var pricedAsset: Asset? { priceSide == .buy ? model.buy : model.sell }
    private var priceUnit: Asset? { priceSide == .buy ? model.sell : model.buy }

    /// O preco de mercado no sentido do campo. Pentest de 15/12/2026, L3: so a cotacao firme (`firmMarketRate`) preenche o
    /// campo e os botoes de percentual: o preco de horas atras (o cache da abertura, o convertido na troca de moeda) virava o
    /// preco da ordem com um toque. Sem a firme, o campo fica vazio e o dono digita.
    private var marketPriceInField: Double? {
        guard let rate = firmMarketRate, rate > 0 else { return nil }
        return priceSide == .buy ? 1 / rate : rate
    }

    /// O preco no campo: sem separador de milhar, com seis algarismos que contam, por
    /// menor que seja (o de um token de fracao de centavo nao vira zero).
    static func priceText(_ value: Double) -> String {
        guard value.isFinite, value > 0 else { return "" }
        let decimals = max(2, min(30, 5 - Int(floor(log10(value)))))
        var text = String(format: "%.\(decimals)f", value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text.replacingOccurrences(of: ".", with: Fmt.decimal)
    }

    /// O preco de agora no campo, se ele esta vazio ou ainda com o que o app preencheu.
    private func prefillTarget() {
        guard mode == .limit, model.targetPriceText.isEmpty || model.targetPriceText == model.autoTarget else { return }
        // Sem o preco de mercado do par novo, o preco que o app preencheu para o par anterior sai do campo, e
        // volta quando o preco chegar: senao o "Voce recebe" seria a conta na moeda de antes com o nome da nova
        // (um token pequeno por BNB mostrava o valor em USDT, 03/11/2026).
        guard firmMarketRate != nil else {
            if !model.targetPriceText.isEmpty {
                model.targetPriceText = ""
                model.autoTarget = nil
                limitPriceChanged()
            }
            return
        }
        setTarget(0)
    }

    private var limitSanity: LimitSanity {
        // O preco que a ordem leva de fato: o minimo que vai para o motor sobre o valor
        // vendido, e nao uma segunda leitura do texto.
        guard let minimum = limitMinimumOut, let amount = model.amountIn, !amount.isZero,
              let sell = model.sell, let buy = model.buy else { return .fine }
        let target = Fmt.double(minimum, decimals: buy.decimals) / Fmt.double(amount, decimals: sell.decimals)
        guard target > 0 else { return .fine }
        guard let market = firmMarketRate else { return .unknown }
        let ratio = target / market
        if ratio < 0.5 { return .farBelow((1 - ratio) * 100) }
        if ratio < 0.98 { return .below((1 - ratio) * 100) }
        if ratio > 4 { return .farAbove(ratio) }
        return .fine
    }

    /// O aceite do preco vale para este par, neste sentido, com este preco: o mesmo numero no par invertido
    /// nao herda o aceite (quinta passada da auditoria de 03/11/2026).
    private var limitAcceptKey: String { "\(model.sell?.id ?? "")>\(model.buy?.id ?? "")|\(model.targetPriceText)" }

    private var limitPriceConfirmed: Bool {
        switch limitSanity {
        case .fine, .farAbove: return true
        case .farBelow: return false
        case .below, .unknown: return model.acceptedLimitPrice == limitAcceptKey
        }
    }

    @ViewBuilder
    private var limitSanityLine: some View {
        let confirm = Binding(get: { model.acceptedLimitPrice == limitAcceptKey },
                              set: { model.acceptedLimitPrice = $0 ? limitAcceptKey : nil })
        // Na compra, a mesma conferencia lida no sentido do campo: pagar mais caro pelo token comprado
        // e o "pior que o mercado" (`LimitPriceSide.buyAbovePercent`).
        let buying = priceSide == .buy
        switch limitSanity {
        case .fine:
            EmptyView()
        case .below(let percent):
            VStack(alignment: .leading, spacing: Space.xs) {
                Group {
                    if buying {
                        let above = LimitPriceSide.buyAbovePercent(sellPercentBelow: percent)
                        Text("\(Fmt.grouped(above, fractionDigits: above < 10 ? 1 : 0))% acima do preço de mercado. A ordem pode sair na hora, comprando acima do mercado até este preço.")
                    } else {
                        Text("\(Fmt.grouped(percent, fractionDigits: percent < 10 ? 1 : 0))% abaixo do preço de mercado. A ordem pode sair na hora, vendendo abaixo do mercado até este preço.")
                    }
                }
                .typeStyle(.note).foregroundStyle(Palette.down).fixedSize(horizontal: false, vertical: true)
                Toggle(isOn: confirm) {
                    Text("Conferi o preço e quero assim").typeStyle(.note).foregroundStyle(Palette.ink)
                }
                .tint(Palette.down)
            }
            .padding(.vertical, Space.xs)
        case .farBelow(let percent):
            Group {
                if buying {
                    Text("\(Fmt.grouped(LimitPriceSide.buyAbovePercent(sellPercentBelow: percent), fractionDigits: 0))% acima do preço de mercado. Confira o número: a ordem sairia na hora, com prejuízo.")
                } else {
                    Text("\(Fmt.grouped(percent, fractionDigits: 0))% abaixo do preço de mercado. Confira o número: a ordem sairia na hora, com prejuízo.")
                }
            }
            .typeStyle(.note).foregroundStyle(Palette.down).fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, Space.xs)
        case .farAbove(let ratio):
            Group {
                if buying {
                    Text("\(Fmt.grouped(LimitPriceSide.buyBelowPercent(sellRatio: ratio), fractionDigits: 0))% abaixo do preço de mercado: a ordem provavelmente nunca executa.")
                } else {
                    Text("\(Fmt.grouped(ratio, fractionDigits: 0)) vezes o preço de mercado: a ordem provavelmente nunca executa.")
                }
            }
            .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, Space.xs)
        case .unknown:
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Sem preço de mercado agora para comparar. Confira o número antes de seguir.")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                Toggle(isOn: confirm) {
                    Text("Conferi o preço").typeStyle(.note).foregroundStyle(Palette.ink)
                }
                .tint(Palette.purple)
            }
            .padding(.vertical, Space.xs)
        }
    }

    /// O preco digitado, lido pelo leitor unico do app (`Fmt.parseAmount`), com as 36 casas do preco.
    private var limitPrice: BigUInt? {
        guard !model.targetPriceText.isEmpty, let price = Fmt.parseAmount(model.targetPriceText, decimals: LimitPriceSide.priceScale),
              !price.isZero else { return nil }
        return price
    }

    /// Ha texto no campo do preco e o leitor nao o entende ("1.5" colado no Brasil): o campo fica em erro.
    private var limitPriceUnreadable: Bool {
        !model.targetPriceText.isEmpty && Fmt.parseAmount(model.targetPriceText, decimals: LimitPriceSide.priceScale) == nil
    }

    /// "Voce recebe" da ordem limite: o minimo exato que vai na ordem, o mesmo numero do motor. Antes a venda mostrava a
    /// conta de uma segunda leitura do preco (ponto flutuante, com o ponto virando virgula): com o preco "3.000", a tela
    /// mostrava 3 e a ordem levava 3.000 (pentest final de 07/12/2026).
    private var limitReceiveText: String {
        guard limitPrice != nil, let buy = model.buy, let minimum = limitMinimumOut else { return "" }
        return Fmt.grouped(Fmt.double(minimum, decimals: buy.decimals), fractionDigits: min(buy.decimals, 6), trimZeros: true)
    }

    /// O minimo da ordem limite em unidades da rede, calculado do preco digitado sem
    /// passar pelo texto formatado. Na venda, valor vendido vezes preco, arredondado para baixo;
    /// na compra, valor pago dividido pelo preco, arredondado para cima (`LimitPriceSide`).
    private var limitMinimumOut: BigUInt? {
        // Recebido digitado: ele mesmo e o minimo, sem passar pelo preco arredondado.
        if model.exactOut {
            guard let amount = model.amountIn, !amount.isZero, let want = model.wantOut, !want.isZero else { return nil }
            return want
        }
        guard let amount = model.amountIn, !amount.isZero, let sell = model.sell, let buy = model.buy, let price = limitPrice else { return nil }
        // Editando sem mexer no valor nem no preco: o minimo exato da ordem original.
        if let kept = model.keptMinimum, kept.pair == model.pairKey, kept.amountText == model.amountText, kept.priceText == model.targetPriceText {
            return kept.minimum
        }
        return priceSide.minimumOut(amountIn: amount, price: price, sellDecimals: sell.decimals, buyDecimals: buy.decimals)
    }

    static func powerOfTen(_ exponent: Int) -> BigUInt {
        (0..<exponent).reduce(BigUInt(1)) { result, _ in result * BigUInt(10) }
    }

    #if DEBUG
    /// A cotacao como viria sem comparacao (`-tela trocar-sem-comparacao`).
    static func markedUnanchored(_ quote: TradeQuote) -> TradeQuote {
        TradeQuote(sell: quote.sell, buy: quote.buy, amountIn: quote.amountIn, expectedOut: quote.expectedOut, minimumOut: quote.minimumOut,
                   priceImpactPercent: quote.priceImpactPercent, networkFees: quote.networkFees, providerFeeNote: quote.providerFeeNote,
                   legs: quote.legs, alternatives: quote.alternatives, providersCompared: quote.providersCompared,
                   needsApproval: quote.needsApproval, expiresAt: quote.expiresAt, execution: quote.execution, parts: quote.parts,
                   unanchored: true)
    }
    #endif

    /// Congela o pedido e abre a revisao. O motor recota e monta o plano de novo la.
    /// `automatic`: a revisao refeita pela descida do "Max" (`fitNativeMax`); o toque do dono comeca a conta de novo.
    private func startReview(automatic: Bool = false) {
        model.planError = nil
        if !automatic { refittedThisTap = false }
        guard engine != nil, let wallet = session.selectedWallet, wallet.trades(on: model.chain),
              let account = wallet.account(model.chain), let sell = model.sell, let buy = model.buy,
              let amount = model.amountIn, !amount.isZero else { return }
        let price = sell.coingeckoID.flatMap { portfolio.quotes[$0]?.price }
        let fiat = price.map { Fmt.double(amount, decimals: sell.decimals) * $0 }
        switch mode {
        case .now:
            // So a cotacao do pedido de agora abre a revisao (o botao ja fica desligado; esta e a segunda trava).
            guard let quote = model.quote, model.quoteIsCurrent, quote.amountIn == amount else { return }
            var request = TradeRequest(walletID: wallet.id, chain: model.chain, account: account, sell: sell, buy: buy,
                                       amountIn: amount, slippageBasisPoints: slippage(), inParts: model.inParts && quote.parts != nil,
                                       acceptsUnanchored: quote.unanchored && model.acceptsUnanchored, signsOnColdDevice: wallet.isCold)
            request.acceptedTransferFeeBps = model.acceptedTransferFeeBps
            request.acceptedBelowMarketBps = model.acceptedBelowMarketBps
            // O impacto aceito na faixa vermelha (a partir de 15%): o motor confere no plano, contra a cotacao e a recotacao.
            request.acceptedPriceImpactBps = model.acceptedPriceImpactBps
            reviewing = TradeReviewFlow.Item(kind: .swap(request, quote), chain: model.chain, fiat: fiat)
        case .limit:
            // Editando e so o "Refazer quando vencer" mudou: grava ou tira o registro da ordem aberta, e nada e cancelado nem
            // assinado (`LimitRenewOnlyEdit`, o mesmo do Android). Antes das regras do preco e dos livros, que sao da revisao.
            // Qualquer outra diferenca segue como sempre.
            if let change = renewOnlyChange {
                saveRenewOnly(change)
                return
            }
            // A da 1inch e as gemeas: o Editar so grava o interruptor. A revisao de agora cancelaria so uma ordem e criaria
            // outra so na CoW: nunca sai daqui (o botao ja fica apagado; esta e a segunda trava).
            if editOnlyRenews { return }
            // O botao ligado so pelo "Salvar" (que pula as regras do preco) nunca abre uma revisao: as regras de sempre de novo.
            guard primaryEnabled, let minimum = limitMinimumOut, !venueOptions.isEmpty else { return }
            let venue = effectiveVenue
            let request = LimitOrderRequest(walletID: wallet.id, chain: model.chain, account: account, sell: sell, buy: buy,
                                            amountIn: amount, minimumOut: minimum, validFor: model.validFor, signsOnColdDevice: wallet.isCold,
                                            venue: venue)
            var item = TradeReviewFlow.Item(kind: .limit(request), chain: model.chain, fiat: fiat,
                                            renewLimit: model.renewOnExpiry && model.validFor != nil && LimitRenewalCenter.supports(model.chain))
            // Editando: a revisao cancela a ordem atual antes de criar esta. Em outra rede nao
            // haveria o que cancelar e as duas ficariam abertas: nao segue (o seletor ja nao leva
            // a edicao para outra rede).
            if let edit = model.editing {
                guard edit.order.chain.id == model.chain.id else { return }
                // Na EVM, a etapa 2 exige a prova do cancelamento na cadeia: o pedido a CoW fora dela nao tem transacao para
                // provar, e a antiga saia cancelada sem a nova (revisao final de 08/12/2026). Sem cancelamento na cadeia, nao edita.
                guard edit.order.chain.family != .evm || edit.via == .onchain else { return }
                item.cancelFirst = TradeReviewFlow.Replacement(order: edit.order, via: edit.via)
                item.replacesRenewal = edit.order.id
            }
            // "Criar de novo" com o par que o app preencheu: a linha do cartao sai quando esta ordem for enviada.
            if model.editing == nil, let recreating = model.recreating, recreating.pair == model.pairKey {
                item.recreatesDropped = recreating.droppedID
            }
            reviewing = item
        case .bridge:
            return
        }
    }

    /// Editando: a ordem da tela e exatamente a aberta, e so o "Refazer quando vencer" mudou (`LimitRenewOnlyEdit.change`,
    /// a mesma regra do Android, pelos valores em unidades da rede). nil: a edicao segue como sempre.
    private var renewOnlyChange: LimitRenewOnlyEdit.Change? {
        guard mode == .limit, let edit = model.editing, let wallet = session.selectedWallet, wallet.trades(on: model.chain),
              let account = wallet.account(model.chain), let sell = model.sell, let buy = model.buy, let amount = model.amountIn,
              let minimum = limitMinimumOut else { return nil }
        // O livro e o da ordem aberta (a edicao nao mostra o seletor): nas duas com a irma da 1inch, senao o dela. Os registros
        // das gemeas e da ordem da 1inch sao os de agora (a lista os atualiza a cada leitura): o par que deixou de estar aberto
        // nas duas volta para a edicao de sempre.
        let request = LimitOrderRequest(walletID: wallet.id, chain: model.chain, account: account, sell: sell, buy: buy,
                                        amountIn: amount, minimumOut: minimum, validFor: model.validFor, signsOnColdDevice: wallet.isCold,
                                        venue: LimitRenewOnlyEdit.venue(of: edit.order, sibling: edit.sibling))
        return LimitRenewOnlyEdit.change(order: edit.order, request: request, shownValidFor: model.editValidFor,
                                         wasRenewing: LimitRenewalCenter.shared.isRenewing(edit.order.id, session: session),
                                         renew: model.renewOnExpiry && model.validFor != nil && LimitRenewalCenter.supports(model.chain),
                                         sibling: edit.sibling,
                                         twins: DualLimitTwinStore.twins(wallet: wallet.id, chain: model.chain, session: session),
                                         oneInchRecords: DualLimitTwinStore.oneInchRecords(wallet: wallet.id, chain: model.chain, session: session))
    }

    /// Editando a da 1inch ou as gemeas nas duas: so o "Refazer quando vencer" se grava (`LimitRenewOnlyEdit.onlyRenew`). O
    /// botao fica no "Salvar", apagado ate o interruptor mudar, e nunca abre uma revisao.
    private var editOnlyRenews: Bool {
        guard mode == .limit, let edit = model.editing else { return false }
        return LimitRenewOnlyEdit.onlyRenew(edit.order, sibling: edit.sibling)
    }

    /// Grava a mudanca do "Refazer quando vencer" da ordem aberta, avisa e fecha a edicao. Sem rede e sem taxa. A gravacao
    /// recusada fica na tela, e nada muda.
    private func saveRenewOnly(_ change: LimitRenewOnlyEdit.Change) {
        // O aviso do fim do prazo segue a regra do envio: a carteira com passphrase e a fria ficam sem ele.
        let notify = session.selectedWallet?.silentWallet == false
        do {
            try LimitRenewalCenter.shared.applyRenewOnly(change, session: session, notify: notify)
        } catch {
            model.planError = String(localized: "Não foi possível salvar agora. Tente de novo.")
            return
        }
        toasts.show(LimitRenewOnlyEdit.saved(change))
        model.editing = nil
        onClose?()
    }

    /// O preco de agora no campo, mais `percent`: na venda acima do mercado, na compra abaixo (o
    /// token comprado mais barato). Os dois esperam um preco melhor que o de agora.
    private func setTarget(_ percent: Int) {
        guard let market = marketPriceInField else { return }
        let step = Double(percent) / 100
        let text = Self.priceText(market * (priceSide == .buy ? 1 - step : 1 + step))
        model.targetPriceText = text
        model.autoTarget = percent == 0 ? text : nil
        limitPriceChanged()
    }

    /// "Voce recebe" digitado na ordem limite. Com valor vendido, o preco sai da conta
    /// (como na CoW); sem ele, sai o valor vendido, pelo preco do campo.
    private func typeLimitReceive(_ text: String) {
        if !model.exactOut { model.limitDerives = (model.amountIn?.isZero ?? true) ? .amount : .price }
        model.receiveText = text
        model.exactOut = true
        deriveLimit()
    }

    private func deriveLimit() {
        guard model.exactOut, let want = model.wantOut, !want.isZero, let sell = model.sell, let buy = model.buy else { return }
        // Na compra, a conta exata no sentido do campo: o preco por 1 do comprado, para cima; ou o
        // valor a pagar pelo recebido, para baixo. Nenhum dos dois paga mais que o preco do campo.
        if priceSide == .buy {
            switch model.limitDerives {
            case .price:
                guard let amount = model.amountIn, !amount.isZero,
                      let text = LimitPriceSide.buyPriceText(amountIn: amount, minimumOut: want, sellDecimals: sell.decimals,
                                                             buyDecimals: buy.decimals, separator: Fmt.decimal) else { return }
                model.targetPriceText = text
                model.autoTarget = nil
            case .amount:
                guard let price = Fmt.parseAmount(model.targetPriceText, decimals: LimitPriceSide.priceScale),
                      let amount = LimitPriceSide.buyAmountIn(minimumOut: want, price: price, sellDecimals: sell.decimals,
                                                              buyDecimals: buy.decimals) else { return }
                model.amountText = Fmt.plainDecimal(amount, decimals: sell.decimals)
            }
            return
        }
        let wantValue = Fmt.double(want, decimals: buy.decimals)
        switch model.limitDerives {
        case .price:
            guard let amount = model.amountIn, !amount.isZero else { return }
            model.targetPriceText = Self.priceText(wantValue / Fmt.double(amount, decimals: sell.decimals))
            model.autoTarget = nil
        case .amount:
            // A conta inteira, do preco lido pelo leitor do app: quanto vender para o recebido digitado, para cima.
            guard let price = limitPrice,
                  let amount = LimitPriceSide.sellAmountIn(minimumOut: want, price: price, sellDecimals: sell.decimals,
                                                           buyDecimals: buy.decimals) else { return }
            model.amountText = Fmt.plainDecimal(ExactOutSolver.roundUp(amount), decimals: sell.decimals)
        }
    }

    /// O preco mudou (digitado, chip ou o de agora). Se o valor vendido acompanha o
    /// recebido digitado, ele refaz a conta; se era o preco que acompanhava, o recebido
    /// volta a sair do preco.
    private func limitPriceChanged() {
        guard model.exactOut else { return }
        if model.limitDerives == .amount { deriveLimit() } else { model.clearExactOut() }
    }

    /// Um valor decimal em unidades da rede, arredondado para cima.
    static func units(_ value: Double, decimals: Int) -> BigUInt? {
        guard value.isFinite, value > 0 else { return nil }
        // O texto sai da conta do app, sempre com ponto: nao e valor digitado e nao passa pelo leitor da regiao (que, no
        // Brasil, recusa "1.5", e a estimativa de partida da busca do valor a pagar sumia).
        let text = String(format: "%.\(min(decimals, 18))f", value)
        guard let parsed = TradeDecimal(text), parsed.scale <= decimals else { return nil }
        return parsed.mantissa * BigUInt.power(of: 10, decimals - parsed.scale) + BigUInt(1)
    }

    // MARK: Rodape

    private var over: Bool {
        guard let amount = model.amountIn, let sell = model.sell else { return false }
        return amount > free(sell)
    }

    /// O que da para usar do ativo: o saldo menos a reserva da rede (XRP Ledger,
    /// Stellar) e menos o que ainda falta vender nas ordens abertas dele, que a autorizacao
    /// ja cobre. Na troca imediata tambem (pedido do dono, 18/10/2026): gastar o que uma
    /// ordem aberta ainda vai vender faria a ordem falhar quando o preco chegasse.
    private func free(_ asset: Asset?) -> BigUInt {
        guard let asset, let held = holding(asset) else { return 0 }
        let available = portfolio.available(held)
        return available.subtractingReportingUnderflow(locked(asset)) ?? BigUInt()
    }

    /// O que esta preso nas ordens abertas desta carteira (`OpenOrdersBook`). Editando: o que falta vender na ordem editada
    /// volta a ser livre, ela sai antes. O texto do saldo usa esta mesma conta (14/12/2026, como o `travado` do Android): antes
    /// ele dizia "o resto em ordens" com a editada sendo a unica ordem.
    private func locked(_ asset: Asset) -> BigUInt {
        var locked = OpenOrdersBook.shared.lockedSell(asset, wallet: session.selectedWallet?.id)
        if let edit = model.editing, edit.sell.id == asset.id { locked = locked.subtractingReportingUnderflow(edit.order.remainingSell) ?? BigUInt() }
        return locked
    }

    /// As ordens abertas desta carteira ainda nao foram lidas nenhuma vez: o "livre" ainda nao as desconta, e o botao espera
    /// (14/12/2026). Antes o livre mostrava o saldo inteiro com tudo em ordens. Pentest de 15/12/2026, D4: tambem enquanto a
    /// ultima leitura das ordens da rede da venda falhou, ate `OpenOrdersBook.unreadGrace` (antes o preso nela contava zero).
    private var ordersReading: Bool {
        OpenOrdersBook.shared.ordersPending(for: session.selectedWallet?.id, chainID: model.sell?.chainID ?? model.chain.id)
    }

    /// A leitura das ordens da rede da venda falha ha mais que `OpenOrdersBook.unreadGrace`: o botao liga, com a nota de que as
    /// ordens nao foram lidas (nunca prende o dono para sempre).
    private var ordersUnread: Bool {
        OpenOrdersBook.shared.ordersUnread(for: session.selectedWallet?.id, chainID: model.sell?.chainID ?? model.chain.id)
    }

    /// Onde a secao de Ordens abertas nao esta (a ponte, a edicao, a rede sem troca), a primeira leitura das ordens da
    /// carteira sai daqui, um instante depois, para a da secao comecar antes (14/12/2026). Pentest de 15/12/2026, D4: enquanto
    /// a tela esta aberta, le de novo quando a leitura fica velha ou uma rede nao respondeu (`OpenOrdersBook.readDue`).
    private func readOrdersIfNeeded() async {
        try? await Task.sleep(for: .seconds(1))
        while !Task.isCancelled {
            guard let wallet = session.selectedWallet else { return }
            await OpenOrdersBook.shared.readIfNeeded(wallet: wallet, session: session)
            try? await Task.sleep(for: .seconds(OpenOrdersBook.retryUnreadAfter))
        }
    }

    private var footer: some View {
        ActionFooter {
            if mode == .bridge {
                BridgeFooter(model: bridgeModel) { bridgeReviewing = $0 }
            } else if !tradeChains.isEmpty {
            // A de so observar nao recebe por aqui (pedido do dono, 22/10/2026): sem o "Receber", igual ao Android (`!r.observa`).
            // So o "Refazer quando vencer" mudou: o "Salvar" fica, mesmo sem saldo do que se vende (nada sai da carteira).
            if !hasBalance(model.sell), let sell = model.sell, session.selectedWallet?.isObserveOnly != true, renewOnlyChange == nil,
               !editOnlyRenews {
                AccentButton(title: String(localized: "Receber \(sell.symbol)"), systemImage: "arrow.down") { receivingAsset = sell }
            } else {
                // As ordens abertas da rede da venda nao foram lidas: o livre pode nao descontar todas (pentest de 15/12/2026, D4).
                if ordersUnread {
                    Text("Não foi possível ler as ordens agora. Tente de novo.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        .multilineTextAlignment(.center).frame(maxWidth: .infinity).fixedSize(horizontal: false, vertical: true)
                }
                if coldLimit {
                    coldLimitButtons
                } else {
                    PrimaryButton(title: primaryTitle, enabled: primaryEnabled, loading: model.quoting && model.quote == nil && model.amountIn != nil) {
                        startReview()
                    }
                }
            }
            }
        }
        .padding(.bottom, Space.xs)
    }

    /// A ordem limite nova (nao a edicao) numa carteira fria: assinar agora, ou juntar na lista "Para assinar".
    private var coldLimit: Bool {
        mode == .limit && model.editing == nil && session.selectedWallet?.isCold == true
    }

    /// A lista "Para assinar": na EVM (as ordens da CoW), no XRP Ledger e na Stellar (as ofertas, assinadas juntas e
    /// enviadas na ordem das sequencias).
    private var coldListAvailable: Bool { [.evm, .xrpl, .stellar].contains(model.chain.family) }

    @ViewBuilder
    private var coldLimitButtons: some View {
        let count = session.selectedWallet.map { ColdToSignStore.shared.items(walletID: $0.id).count } ?? 0
        if let toSignNote {
            Text(toSignNote).typeStyle(.note).foregroundStyle(Palette.inkSoft).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity).fixedSize(horizontal: false, vertical: true)
        }
        PrimaryButton(title: primaryEnabled ? String(localized: "Assinar agora") : primaryTitle, enabled: primaryEnabled) { startReview() }
        if coldListAvailable {
            SecondaryButton(title: String(localized: "Adicionar à lista")) { addToList() }
                .disabled(!primaryEnabled)
                .opacity(primaryEnabled ? 1 : 0.4)
        }
        if count > 0 {
            TertiaryButton(title: String(localized: "Para assinar · \(count)")) { toSignOpen = true }
                .accessibilityIdentifier("para-assinar")
        }
    }

    /// A ordem como esta na tela entra na lista "Para assinar": sem plano e sem assinatura agora.
    private func addToList() {
        guard primaryEnabled, coldListAvailable, let wallet = session.selectedWallet, wallet.isCold, let sell = model.sell, let buy = model.buy,
              let amount = model.amountIn, !amount.isZero, let minimum = limitMinimumOut else { return }
        // Vender a moeda nativa na EVM embrulha antes, ordem por ordem: vai sozinha. No XRP e na Stellar o nativo entra.
        guard sell.kind != .native || model.chain.family != .evm else {
            toSignNote = String(localized: "A ordem que vende \(sell.symbol) vai sozinha. Toque em Assinar agora.")
            return
        }
        // A lista e so da CoW (o lote de ordens da lista nao monta a 1inch): com a 1inch escolhida, a ordem vai sozinha, em vez de
        // mudar de livro em silencio.
        guard model.chain.family != .evm || effectiveVenue == .cow else {
            toSignNote = String(localized: "A lista Para assinar leva só ordens da CoW. Para a 1inch, toque em Assinar agora.")
            return
        }
        // A compra de um token fora da lista le o contrato na revisao: vai sozinha (`ColdToSignRules`).
        if let refusal = ColdToSignRules.refusal(buy: buy) {
            toSignNote = refusal
            return
        }
        // "Refazer quando vencer" vale tambem para a da lista: depois de enviada, entra na renovacao como a de uma so.
        let entry = ColdSigningQueue.Entry(walletID: wallet.id, chainID: model.chain.id, sellAssetID: sell.id, buyAssetID: buy.id,
                                           amountIn: amount, minimumOut: minimum, validFor: model.validFor,
                                           renewOnExpiry: model.renewOnExpiry && model.validFor != nil && LimitRenewalCenter.supports(model.chain))
        do {
            try ColdToSignStore.shared.add(ColdToSignStore.Item(entry: entry, sell: sell, buy: buy))
            toSignNote = String(localized: "Adicionada à lista Para assinar.")
        } catch ColdSigningQueue.Refusal.otherWalletOrChain {
            toSignNote = String(localized: "A lista é de uma rede por vez. Assine ou tire as ordens que já estão nela antes.")
        } catch ColdSigningQueue.Refusal.duplicate {
            toSignNote = String(localized: "Esta ordem já está na lista.")
        } catch ColdSigningQueue.Refusal.full {
            toSignNote = String(localized: "A lista já tem \(ColdSigningQueue.maximumEntries(chainID: model.chain.id)) ordens, o máximo de um pedido.")
        } catch {
            toSignNote = String(localized: "Esta ordem não entra na lista. Toque em Assinar agora.")
        }
    }

    private var primaryTitle: String {
        guard engine != nil else { return String(localized: "Troca indisponível nesta rede") }
        guard let amount = model.amountIn, !amount.isZero else { return String(localized: "Digite um valor") }
        // So o "Refazer quando vencer" mudou: o botao diz o que faz (grava, sem cancelar nem assinar), antes das regras do preco.
        if mode == .limit, renewOnlyChange != nil || editOnlyRenews { return String(localized: "Salvar") }
        if over { return String(localized: "Saldo de \(model.sell?.symbol ?? "") insuficiente") }
        // Lendo as ordens abertas: o botao fica desligado (`primaryEnabled`) com o titulo de sempre; quem diz que esta lendo e
        // o indicador na linha do saldo (pedido do dono, 14/12/2026).
        if mode == .limit {
            if case .farBelow = limitSanity {
                return priceSide == .buy ? String(localized: "Preço muito acima do mercado") : String(localized: "Preço muito abaixo do mercado")
            }
            return fixedEdit != nil ? String(localized: "Revisar a mudança") : String(localized: "Revisar ordem")
        }
        if model.quoting && model.quote == nil { return String(localized: "Buscando o melhor preço") }
        if model.inParts, model.quote?.parts != nil { return String(localized: "Revisar troca em partes") }
        // A partir de 15% o impacto ja nao bloqueia (decisao do dono em 09/12/2026): o botao segue com o aceite, como a 5%.
        return model.quote?.needsApproval == true ? String(localized: "Autorizar \(model.sell?.symbol ?? "") e trocar") : String(localized: "Revisar troca")
    }

    private var primaryEnabled: Bool {
        // A so de observar nao assina: no Limite com saldo observado o "Revisar ordem" ficava ligado e o toque nao fazia nada
        // (revisao de 02/12/2026). Igual ao Android (`ligado = r.botaoLigado && !r.observa`).
        guard session.selectedWallet?.isObserveOnly != true else { return false }
        // So o "Refazer quando vencer" mudou (`LimitRenewOnlyEdit`): gravar nao assina nada nem vai a rede, e o "Salvar" liga
        // sempre que a mudanca vale, mesmo com o preco longe do mercado de agora (para ligar ou desligar o refazer), o mesmo do
        // Android. As regras do formulario valido ficam no proprio `renewOnlyChange` (valor, minimo, carteira e rede da ordem).
        if mode == .limit, engine != nil, renewOnlyChange != nil { return true }
        // A da 1inch e as gemeas: so o interruptor se grava, e nada mais liga o botao.
        if editOnlyRenews { return false }
        // Antes da primeira leitura das ordens desta carteira o livre ainda nao as desconta (14/12/2026).
        guard !ordersReading else { return false }
        guard engine != nil, let amount = model.amountIn, !amount.isZero, !over else { return false }
        // Sem livro que negocie o par (`limitSupport`), nao ha ordem a revisar: o aviso na tela diz por que.
        // A resposta dos livros ainda a caminho, com o comprado fora da lista ou da lista com taxa: espera (15/12/2026).
        if mode == .limit {
            return engine?.supportsLimitOrders == true && limitMinimumOut != nil && limitPriceConfirmed && !venueOptions.isEmpty
                && !limitSupportPending
        }
        // A cotacao na tela tem de ser a do pedido de agora: com a busca do valor novo correndo, nada de revisar a antiga.
        guard model.quoteIsCurrent else { return false }
        // Sem comparacao, so com o aceite, tambem em partes (pedido do dono, 05/11/2026).
        if model.quote?.unanchored == true, !model.acceptsUnanchored { return false }
        // Abaixo do preco de mercado (acima de 5%): so com o aceite (decisao do dono em 08/12/2026).
        if !model.acceptsBelowMarket { return false }
        // Taxa do token acima de 10%: so com o aceite (como o impacto).
        if !model.acceptsTransferFee { return false }
        // Em partes, cada parte sai por um preco melhor que o da ordem inteira.
        if model.inParts, model.quote?.parts != nil { return true }
        switch PriceImpact.level(model.quote?.priceImpactPercent) {
        case .confirm, .severe: return model.acceptedHighImpact
        default: return model.quote != nil
        }
    }

    // MARK: Acoes

    private func holding(_ asset: Asset?) -> Holding? {
        guard let asset, let chain = asset.chain, let balance = portfolio.balance(chain) else { return nil }
        if let held = balance.holdings.first(where: { $0.asset.id == asset.id }) { return held }
        // A moeda fora da lista que esta na conta (a comprada pela busca ou pelo Mercado): o saldo dela tambem
        // conta, como no Android. Antes a tela mostrava saldo zero depois da compra, e o dono comprava de novo
        // achando que nao tinha saido (03/11/2026).
        return balance.unlisted?.first { $0.asset.id == asset.id }.map { Holding(asset: $0.asset, amount: $0.amount) }
    }

    private func balance(_ asset: Asset?) -> String? {
        guard let asset else { return nil }
        let amount = free(asset)
        let text: String
        if asset.id == model.sell?.id, !locked(asset).isZero {
            text = String(localized: "Livre \(Fmt.crypto(amount, decimals: asset.decimals, symbol: asset.symbol, style: .list)), o resto em ordens")
        } else if let held = holding(asset), held.amount > portfolio.available(held) {
            text = String(localized: "Disponível \(Fmt.crypto(amount, decimals: asset.decimals, symbol: asset.symbol, style: .list))")
        } else {
            text = String(localized: "Saldo \(Fmt.crypto(amount, decimals: asset.decimals, symbol: asset.symbol, style: .list))")
        }
        return text
    }

    /// O que se vende, antes da primeira leitura das ordens: o saldo pode ainda ter parte presa em ordem. A linha do saldo leva
    /// o indicador girando no lugar do texto "lendo ordens abertas" (pedido do dono, 14/12/2026).
    private func balanceUpdating(_ asset: Asset?) -> Bool {
        guard let asset else { return false }
        return asset.id == model.sell?.id && ordersReading
    }

    private func hasBalance(_ asset: Asset?) -> Bool {
        !(holding(asset)?.amount.isZero ?? true)
    }

    private func fiat(_ amount: BigUInt?, _ asset: Asset?) -> String? {
        guard let asset, let price = asset.coingeckoID.flatMap({ portfolio.quotes[$0]?.price }) else { return nil }
        return String(localized: "≈ \(Fmt.fiat(Fmt.double(amount ?? 0, decimals: asset.decimals) * price, session.currency))")
    }

    private func setFraction(_ fraction: Double) {
        guard let sell = model.sell else { return }
        let total = free(sell)
        var part = fraction >= 1 ? total : total * BigUInt(UInt64((fraction * 100).rounded())) / BigUInt(100)
        // Na nativa, tudo nao sobra para a taxa: a Solana ja deixa a reserva antes de cotar, e a cotacao
        // ajusta o resto (ver `maxNative`).
        // Na ordem limite nao ha cotacao: o "Max" ja sai sem o que o planejador vai pedir (c-222: a reserva da oferta, a da linha
        // de confianca quando o comprado ainda nao esta na conta, e a taxa no teto), e o que so o plano sabe (o gas da EVM) desce
        // sozinho na recusa (`fitNativeMax`), como no Android.
        if fraction >= 1, sell.kind == .native, let chain = sell.chain {
            let opens = LimitNativeShortfall.opensTrustline(buy: model.buy, held: holding(model.buy)?.amount)
            let reserve = mode == .limit ? LimitNativeShortfall.reserveBeforePlan(chain, opensTrustline: opens)
                : TradeQuote.nativeReserveBeforeQuote(chain)
            part = part.subtractingReportingUnderflow(reserve) ?? BigUInt()
        }
        model.typePay(Fmt.plainDecimal(part, decimals: sell.decimals))
        model.maxNative = fraction >= 1 && sell.kind == .native
    }

    /// O "Max" na nativa de uma ordem limite que o plano recusou por falta da nativa (caca de bugs de 19/12/2026; c-222, pedido do
    /// dono, como nos apps de troca): o valor desce para o que cabe pelos numeros do planejador (`LimitNativeShortfall.autoRefit`),
    /// nunca sobe, e a revisao abre de novo sozinha com ele, no mesmo toque e uma vez so. A revisao mostra o valor exato que sera
    /// assinado. Fora do "Max" (o valor digitado), na segunda recusa ou sem nada que caiba, a recusa de sempre.
    private func fitNativeMax(_ short: LimitNativeShortfall) {
        guard mode == .limit, let sell = model.sell, sell.kind == .native,
              let fitted = LimitNativeShortfall.autoRefit(short, maxActive: model.maxNative, alreadyRefitted: refittedThisTap,
                                                          fieldAmount: model.amountIn) else {
            model.planError = short.message
            return
        }
        model.typePay(Fmt.plainDecimal(fitted, decimals: sell.decimals))
        // Ainda e o "Max" (a linha sob o valor fica).
        model.maxNative = true
        model.planError = nil
        refittedThisTap = true
        reviewAfterRefit = true
    }

    /// c-222: a revisao fechada pela descida do "Max" abre de novo, com o valor novo, quando terminar de fechar.
    private func reviewAgainIfRefitted() {
        guard reviewAfterRefit else { return }
        reviewAfterRefit = false
        startReview(automatic: true)
    }

    private func flip() {
        withAnimation(Motion.flip) { flipTurns += 1 }
        withAnimation(Motion.flip) {
            let sell = model.sell
            model.sell = model.buy
            model.buy = sell
            model.amountText = ""
            model.quote = nil
            model.clearExactOut()
            // O preco e o aceite eram do sentido anterior, como no seletor (quinta passada de 03/11/2026).
            model.targetPriceText = ""
            model.autoTarget = nil
            model.acceptedLimitPrice = nil
        }
    }

    private func refreshQuote() async {
        model.planError = nil
        guard mode == .now, let engine, let wallet = session.selectedWallet, wallet.trades(on: model.chain),
              let sell = model.sell, let buy = model.buy, let account = wallet.account(model.chain) else {
            model.quote = nil
            model.quoting = false
            model.recalculating = false
            model.solving = false
            return
        }
        if model.exactOut {
            model.recalculating = false
            let chain = model.chain
            let tolerance = slippage()
            await solveLoop(sell: sell, buy: buy) { amount in
                try await engine.quote(TradeRequest(walletID: wallet.id, chain: chain, account: account, sell: sell, buy: buy,
                                                    amountIn: amount, slippageBasisPoints: tolerance, signsOnColdDevice: wallet.isCold))
            }
            return
        }
        guard let amount = model.amountIn, !amount.isZero else {
            model.quote = nil
            model.quoting = false
            model.recalculating = false
            model.solving = false
            return
        }
        // Pedido novo (par, valor, rede ou tolerancia): o aceite do impacto era do outro.
        model.acceptedImpactPercent = nil
        model.acceptedTransferFeeBps = nil
        model.clearUnanchoredAcceptance()
        // Na hora, sem esperar a rede: a cotacao na tela e a do pedido anterior. "Voce recebe"
        // vai para a estimativa proporcional (mesmo par), apagada e pulsando, ate a nova chegar.
        if let previous = model.quote {
            let estimate: BigUInt? = previous.sell.id == sell.id && previous.buy.id == buy.id && !previous.amountIn.isZero
                ? Self.roughly(previous.minimumOut(inParts: model.inParts && previous.parts != nil) * amount / previous.amountIn) : nil
            withAnimation(Motion.number) {
                model.estimate = estimate
                model.recalculating = true
            }
        }
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        while !Task.isCancelled {
            model.quoting = true
            model.error = nil
            // A rodada que respondeu com parte dos provedores (`TradeQuote.isPartial`) e refeita logo: a completa vem do cache.
            var nextIn = 15
            do {
                // "Em partes" escolhido vai no pedido: a cotacao espera a CoW, que e a escolhida (C4, 08/12/2026).
                let request = TradeRequest(walletID: wallet.id, chain: model.chain, account: account, sell: sell, buy: buy,
                                           amountIn: amount, slippageBasisPoints: slippage(), inParts: model.inParts,
                                           signsOnColdDevice: wallet.isCold)
                let quoted = try await engine.quote(request)
                if quoted.isPartial { nextIn = 2 }
                #if DEBUG
                let fresh = DebugDemo.screen == "trocar-sem-comparacao" ? Self.markedUnanchored(quoted) : quoted
                #else
                let fresh = quoted
                #endif
                // A cotacao de um pedido que ja mudou (a tolerancia arrastada, o valor
                // digitado) nao entra, nem o erro dela: o aviso piscava enquanto o dono
                // arrastava a tolerancia (pedido do dono, 17/10/2026).
                guard !Task.isCancelled else { return }
                if fresh.parts == nil { model.inParts = false }
                // A cotacao nova entra rolando os digitos, e a cor volta.
                withAnimation(Motion.number) {
                    model.quote = model.applyingChoice(fresh)
                    model.recalculating = false
                    model.estimate = nil
                }
                model.settleUnanchoredAcceptance()
                // "Max" na moeda nativa: o valor desce para deixar a taxa maxima de fora (o plano
                // recusaria tudo). O valor novo recota sozinho.
                if model.maxNative, let reserve = fresh.nativeReserveForMax() {
                    let fitted = free(sell).subtractingReportingUnderflow(reserve) ?? BigUInt()
                    if fitted < amount {
                        model.typePay(Fmt.plainDecimal(fitted, decimals: sell.decimals))
                        return
                    }
                    model.maxNative = false
                }
            } catch {
                guard !Task.isCancelled else { return }
                model.recalculating = false
                model.estimate = nil
                model.quote = nil
                model.error = (error as? LocalizedError)?.errorDescription
                    ?? (model.chain.id == "xrpl"
                        ? String(localized: "Nenhum provedor troca \(sell.symbol) por \(buy.symbol) no \(model.chain.name) agora. Tente um valor menor ou outro par.")
                        : String(localized: "Nenhum provedor troca \(sell.symbol) por \(buy.symbol) na \(model.chain.name) agora. Tente um valor menor ou outro par."))
            }
            model.quoting = false
            for second in stride(from: nextIn, through: 1, by: -1) {
                model.nextRefresh = second
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
        }
    }

    /// "Voce recebe" digitado: acha quanto pagar e, a cada 15 s, recota mantendo o
    /// recebido. Na revisao o motor recota esse valor e monta o plano como sempre.
    private func solveLoop(sell: Asset, buy: Asset, quote: (BigUInt) async throws -> TradeQuote) async {
        // O texto para o qual esta busca vale: a cotacao que ela traz so e "a de agora" enquanto o campo for este.
        let wanted = model.receiveText
        guard let want = model.wantOut, !want.isZero else {
            model.quote = nil
            model.quoting = false
            model.solving = false
            model.shortOfTarget = false
            model.amountText = ""
            return
        }
        model.acceptedImpactPercent = nil
        model.acceptedTransferFeeBps = nil
        model.clearUnanchoredAcceptance()
        // O valor a pagar some ate a primeira resposta; nas recotacoes, fica o anterior. Ja na espera: a
        // cotacao na tela e do recebido anterior, e a caixa do aceite nao muda nela.
        model.solving = true
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        while !Task.isCancelled {
            model.quoting = true
            model.error = nil
            do {
                let solution = try await ExactOutSolver.solve(
                    want: want, start: sellEstimate(want: want, sell: sell, buy: buy),
                    unit: Self.powerOfTen(sell.decimals), inParts: model.inParts, quote: quote
                )
                guard !Task.isCancelled else { return }
                model.amountText = Fmt.plainDecimal(solution.amountIn, decimals: sell.decimals)
                if solution.quote.parts == nil { model.inParts = false }
                model.quote = solution.quote
                model.solvedFor = wanted
                model.settleUnanchoredAcceptance()
                model.shortOfTarget = !solution.reached
            } catch {
                guard !Task.isCancelled else { return }
                model.quote = nil
                model.amountText = ""
                model.error = (error as? LocalizedError)?.errorDescription
                    ?? (model.chain.id == "xrpl"
                        ? String(localized: "Nenhum provedor troca \(sell.symbol) por \(buy.symbol) no \(model.chain.name) agora. Tente um valor menor ou outro par.")
                        : String(localized: "Nenhum provedor troca \(sell.symbol) por \(buy.symbol) na \(model.chain.name) agora. Tente um valor menor ou outro par."))
            }
            model.quoting = false
            model.solving = false
            for second in stride(from: 15, through: 1, by: -1) {
                model.nextRefresh = second
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
        }
    }

    /// A estimativa com seis algarismos que contam: os ultimos de uma conta proporcional nao
    /// querem dizer nada.
    static func roughly(_ value: BigUInt) -> BigUInt {
        let digits = value.decimalString.count
        guard digits > 6 else { return value }
        let unit = BigUInt.power(of: 10, digits - 6)
        return value / unit * unit
    }

    /// A partida da busca: a cotacao de agora do mesmo par, ou o preco de mercado com a
    /// tolerancia. Sem nenhum dos dois, o `ExactOutSolver` sonda com uma unidade.
    private func sellEstimate(want: BigUInt, sell: Asset, buy: Asset) -> BigUInt? {
        if let quote = model.quote, quote.sell.id == sell.id, quote.buy.id == buy.id {
            let got = quote.minimumOut(inParts: model.inParts && quote.parts != nil)
            if !got.isZero { return ExactOutSolver.ceilDiv(quote.amountIn * want, got) }
        }
        guard let rate = marketRate else { return nil }
        let margin = 1 + Double(slippage()) / 10_000
        return Self.units(Fmt.double(want, decimals: buy.decimals) / rate * margin, decimals: sell.decimals)
    }
}

/// O saldo ainda pode mudar (as ordens abertas desta carteira ainda nao foram lidas): as setas circulares girando depois da
/// linha do saldo, no lugar do texto "lendo ordens abertas" (pedido do dono, 14/12/2026). Na altura das maiusculas da nota, na
/// cor apagada; parado com Reduzir movimento. O leitor de tela diz "Lendo as ordens abertas".
struct BalanceUpdatingMark: View {
    var body: some View {
        SpinningSymbol(systemName: "arrow.triangle.2.circlepath")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Palette.inkMuted)
            .accessibilityLabel(String(localized: "Lendo as ordens abertas"))
            .accessibilityIdentifier("saldo-lendo-ordens")
    }
}

/// Caixa de valor do swap: "Voce paga" e "Voce recebe".
struct AmountBox: View {
    let title: String
    let asset: Asset?
    @Binding var amount: String
    let balance: String?
    /// O saldo ainda pode mudar (as ordens abertas desta carteira ainda nao foram lidas): a linha leva o indicador girando.
    var balanceUpdating: Bool = false
    let fiat: String?
    let editable: Bool
    let over: Bool
    var loading: Bool = false
    /// O valor veio do app (cotacao ou conta), nao do dono: aparece com a animacao dos
    /// numeros ate o dono tocar para digitar.
    var computed: Bool = false
    /// O valor e uma estimativa enquanto a cotacao nova nao chega: apagado e pulsando, com o
    /// "Recalculando" embaixo.
    var recalculating: Bool = false
    var placeholder: String = "0"
    /// c-222: uma linha curta embaixo do valor, no mesmo estilo apagado do "≈ R$" (o "Max" da ordem limite ja sem a taxa).
    var note: String? = nil
    /// So uma caixa por tela poe o "Pronto" no teclado: o botao fecha qualquer campo, e
    /// dois apareceriam lado a lado.
    var keyboardDone: Bool = true
    var onFocusChange: ((Bool) -> Void)? = nil
    let onPick: () -> Void
    let onFraction: ((Double) -> Void)?
    @FocusState private var focused: Bool
    /// O controle de porcentagem do saldo, aberto pela setinha (pedido do dono, 17/10/2026).
    @State private var sliderOpen = false
    @State private var percent: Double = 0

    /// O texto do campo como a tela mostra: com o milhar da regiao.
    private var display: String { TradeAmountInput.shown(amount) }

    /// Ha texto e o leitor do app nao o entende ("1.5" colado no Brasil, ou casas demais para o ativo): o campo fica em
    /// erro e nada e adivinhado.
    private var unreadable: Bool {
        guard editable, !amount.isEmpty, let asset else { return false }
        return Fmt.parseAmount(amount, decimals: asset.decimals) == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack {
                Text(title).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                Spacer()
                if let balance {
                    HStack(spacing: 5) {
                        Text(balance).typeStyle(.note).foregroundStyle(over ? Palette.down : Palette.inkSoft)
                        if balanceUpdating { BalanceUpdatingMark() }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            HStack(alignment: .center, spacing: Space.sm) {
                if editable {
                    // O campo fica sempre ali (o toque cai nele); por cima, enquanto o dono
                    // nao digita, o valor calculado com animacao ou o brilho de carregando.
                    let shimmer = loading && !focused
                    let shown = computed && !focused && !shimmer
                    ZStack(alignment: .leading) {
                        // O milhar da regiao enquanto digita, o separador tocado vira o decimal da regiao, e o colado vai ao
                        // leitor (`TradeAmountInput`, a mesma regra do Android): o que o dono ve e o que o leitor le.
                        TextField(TradeAmountInput.shown(placeholder), text: Binding(get: { display }, set: { text in
                            guard text != display else { return }
                            amount = TradeAmountInput.edited(text, from: amount, grouped: true)
                        }))
                            .font(.system(size: 32, weight: .bold).monospacedDigit())
                            .foregroundStyle(over || unreadable ? Palette.down : Palette.ink)
                            .keyboardType(.decimalPad)
                            .focused($focused)
                            .minimumScaleFactor(0.5)
                            .opacity(shimmer || shown ? 0 : 1)
                            .modifier(KeyboardDone(enabled: keyboardDone) { focused = false })
                        if shimmer {
                            ShimmerBar(width: 150, height: 30).allowsHitTesting(false)
                        } else if shown {
                            Text(amount.isEmpty ? "0" : display)
                                .font(.system(size: 32, weight: .bold).monospacedDigit())
                                .foregroundStyle(amount.isEmpty ? Palette.inkDead : (over ? Palette.down : (recalculating ? Palette.inkSoft : Palette.ink)))
                                .lineLimit(1).minimumScaleFactor(0.5)
                                .contentTransition(.numericText())
                                .animation(Motion.number, value: amount)
                                .modifier(RecalculatingPulse(active: recalculating))
                                .allowsHitTesting(false)
                        }
                    }
                    .onChange(of: focused) { _, value in onFocusChange?(value) }
                } else if loading {
                    ShimmerBar(width: 150, height: 30)
                    Spacer(minLength: 0)
                } else {
                    Text(amount.isEmpty ? "0" : amount)
                        .font(.system(size: 32, weight: .bold).monospacedDigit())
                        .foregroundStyle(amount.isEmpty ? Palette.inkDead : Palette.ink)
                        .lineLimit(1).minimumScaleFactor(0.5)
                        .contentTransition(.numericText())
                        .animation(Motion.number, value: amount)
                    Spacer(minLength: 0)
                }
                Button(action: onPick) {
                    HStack(spacing: 6) {
                        if let asset {
                            CoinLogo(coingeckoID: asset.coingeckoID, symbol: asset.symbol, size: 24, network: asset.chain, ringColor: Palette.rail,
                                     unverified: asset.origin != nil, logoAsset: asset.origin != nil ? asset : nil)
                            Text(asset.symbol).typeStyle(.action).foregroundStyle(Palette.ink)
                        } else {
                            Text("Escolher").typeStyle(.action).foregroundStyle(Palette.ink)
                        }
                        Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                    }
                    .padding(.horizontal, Space.sm)
                    .frame(height: Height.tokenChip)
                    .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.rail))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("escolher-token-" + title)
            }
            HStack {
                if unreadable, !computed || focused, let asset, let note = TradeAmountInput.fieldNote(amount, decimals: asset.decimals) {
                    // O texto que o leitor nao entende: a linha diz o que fazer, em vez do botao morto sem explicacao.
                    Text(note).typeStyle(.note).foregroundStyle(Palette.down).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("valor-erro-" + title)
                } else {
                    Text(fiat ?? " ").typeStyle(.note).foregroundStyle(amount.isEmpty ? Palette.inkMuted : Palette.inkSoft)
                        .contentTransition(.numericText())
                        .animation(Motion.number, value: fiat)
                }
                Spacer()
                if recalculating {
                    Text("Recalculando").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                        .modifier(RecalculatingPulse(active: true))
                        .transition(.opacity)
                }
                if let onFraction {
                    ForEach([(0.25, "25%"), (0.5, "50%"), (1.0, String(localized: "Máx"))], id: \.0) { fraction, label in
                        Button {
                            percent = fraction * 100
                            onFraction(fraction)
                        } label: {
                            Text(label).typeStyle(.label).foregroundStyle(Palette.inkSoft)
                                .padding(.horizontal, Space.xs).frame(height: 28)
                                .background(Capsule(style: .continuous).fill(Palette.rail))
                        }
                        .buttonStyle(.plain)
                    }
                    Button { withAnimation(Motion.fade) { sliderOpen.toggle() } } label: {
                        Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold)).foregroundStyle(Palette.inkSoft)
                            .rotationEffect(.degrees(sliderOpen ? 180 : 0))
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Palette.rail))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(sliderOpen ? "Fechar a porcentagem do saldo" : "Escolher a porcentagem do saldo"))
                    .accessibilityIdentifier("porcentagem-" + title)
                }
            }
            if let note {
                Text(note).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("valor-nota-" + title)
            }
            if let onFraction, sliderOpen {
                HStack(spacing: Space.sm) {
                    Slider(value: $percent, in: 0...100, step: 1) { _ in }
                        .tint(Palette.ink)
                        .onChange(of: percent) { _, value in onFraction(value / 100) }
                        .accessibilityIdentifier("porcentagem-controle")
                    Text(verbatim: "\(Int(percent))%").typeStyle(.label).foregroundStyle(Palette.ink)
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
                .transition(.opacity)
            }
        }
        .padding(Space.md)
        .background(
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(focused ? Palette.edgeStrong : Palette.edge, lineWidth: 1))
        )
    }
}

/// O pulso do valor estimado enquanto a cotacao nova nao chega: a opacidade vai e volta,
/// devagar. Com Reduzir Movimento, fica so apagado.
private struct RecalculatingPulse: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        // Sempre a mesma arvore (o relogio so para): trocar de vista no fim do pulso perdia a
        // rolagem dos digitos da cotacao que chegava.
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !active || reduceMotion)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            content.opacity(!active ? 1 : (reduceMotion ? 0.7 : 0.6 + 0.35 * (0.5 + 0.5 * cos(t * 2 * .pi / 1.4))))
        }
    }
}

/// O "Pronto" no teclado numerico, que nao tem tecla de fechar: sem ele, a cotacao e os
/// detalhes ficam escondidos embaixo do teclado. Fecha qualquer campo da tela (o do
/// preco-alvo da ordem limite tambem), nao so o da caixa.
private struct KeyboardDone: ViewModifier {
    let enabled: Bool
    let dismiss: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Pronto") {
                        dismiss()
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                    .fontWeight(.semibold)
                }
            }
        } else {
            content
        }
    }
}

/// T2: escolher token dentro da rede. A lista conferida e, nas redes EVM e na Solana, os
/// tokens fora dela que a carteira tem (sem suspeita) e as moedas que o dono adicionou,
/// mais o caminho para adicionar uma pelo contrato.
struct TokenPickerSheet: View {
    @Environment(Portfolio.self) private var portfolio
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    let chain: Chain
    /// As redes da troca: as moedas que a carteira tem nelas aparecem tambem (pedido do dono,
    /// 02/11/2026), e escolher uma de outra rede leva a troca para la.
    var chains: [Chain] = []
    let exclude: Asset?
    /// "Voce vende": so o que a carteira tem nesta rede (pedido do dono, 17/10/2026).
    var selling = false
    /// Comprando na troca de agora: qualquer moeda pela busca de Receber, levada para a rede dela (pedido do dono,
    /// 06/11/2026). Vazio, so a lista.
    var catalogChains: [Chain] = []
    let onPick: (Asset) -> Void
    @State private var query = ""
    @State private var adding = false
    @State private var looking: CoinSearchResult?
    /// O texto que o dono pediu para buscar em todas as moedas. Com a lista daqui achando algo, a busca fora espera esse
    /// toque: o nome de uma moeda que a carteira ja tem nao sai do aparelho a cada letra (revisao de 06/11/2026).
    @State private var widened: String?
    /// A moeda pesquisada na rede da venda pelas duas fontes (bug do dono, 10/12/2026: USDT na BEP-20, busca "Shiba", so
    /// aparecia a SHIB da Ethereum), do texto e da rede em que foi lida.
    @State private var foundHere: FoundHere?
    /// A moeda achada nesta rede, nova: passa antes pelo Adicionar moeda, como a da busca de baixo.
    @State private var addingFound: TradeCatalog.Option?
    /// A moeda que a carteira tem em outra rede, achada nesta sem rede nenhuma, pela lista de dentro do app (revisao de
    /// privacidade de 10/12/2026), do texto e da rede em que foi achada.
    @State private var nearbyHere: NearbyHere?
    /// A sugestao sendo conferida nas duas fontes, depois do toque nela.
    @State private var checking: String?
    /// A frase de quando a conferencia nao deixou a moeda entrar, na linha dela.
    @State private var checkNote: CheckNote?
    /// O contrato colado na busca, ainda fora da carteira: passa antes pelo Adicionar moeda (pedido do dono, 14/12/2026).
    @State private var addingContract: ContractAddPick?

    struct FoundHere {
        let key: String
        let chainID: String
        let finds: [TradeCatalog.OnChainFind]
    }

    struct NearbyHere {
        let key: String
        let chainID: String
        let suggestions: [TradeCatalog.Suggestion]
    }

    struct CheckNote {
        let id: String
        let text: String
    }

    private var search: CoinSearchStore { .shared }

    /// A busca na rede da venda vale: comprando na troca de agora, com conta nesta rede, onde a troca compra fora da lista.
    private var searchesHere: Bool { catalogChains.contains { $0.id == chain.id } && TradeCatalog.buysUnlisted(chain) }

    /// Os resultados da busca de sempre para o texto de agora, quando ja chegaram.
    private func loadedResults(_ searching: Bool) -> [CoinSearchResult]? {
        guard searching, case .loaded(let results)? = search.status(query) else { return nil }
        return results
    }

    /// Fora da lista: as moedas adicionadas e os tokens que a carteira tem, sem suspeita.
    private var unlisted: [Asset] {
        guard TradeAccess.supportsUnlisted(chain, buying: !selling) else { return [] }
        let custom = session.metadata.customTokens.filter { $0.chainID == chain.id }
        let held = (portfolio.balance(chain)?.unlisted ?? []).filter { !$0.isSuspicious }.map(\.asset)
        var seen = Set<String>()
        return (custom + held).filter { seen.insert($0.id).inserted }
    }

    private func amount(_ asset: Asset) -> BigUInt? {
        let network = asset.chain ?? chain
        if let held = portfolio.balance(network)?.holdings.first(where: { $0.asset.id == asset.id })?.amount { return held }
        return portfolio.balance(network)?.unlisted?.first { $0.asset.id == asset.id }?.amount
    }

    /// O que a carteira tem nas outras redes da troca: da lista e, onde a troca aceita, fora dela
    /// (sem suspeita).
    private var heldElsewhere: [Asset] {
        chains.filter { $0.id != chain.id }.flatMap { other -> [Asset] in
            let balance = portfolio.balance(other)
            let listed = (balance?.holdings ?? []).filter { !$0.amount.isZero }.map(\.asset)
            let outside = TradeAccess.supportsUnlisted(other, buying: !selling)
                ? (balance?.unlisted ?? []).filter { !$0.isSuspicious && !$0.amount.isZero }.map(\.asset) : []
            return listed + outside
        }
    }

    // MARK: O contrato colado (pedido do dono, 14/12/2026)

    /// As redes em que o contrato colado e procurado: a desta escolha e as outras da troca (a moeda de la muda a rede, como as
    /// de "Suas moedas em outras redes").
    private var contractChains: [Chain] {
        var seen = Set<String>()
        return ([chain] + chains).filter { seen.insert($0.id).inserted }
    }

    /// Quais linhas do contrato colado ficam, pelas mesmas regras das secoes de sempre: a da lista verificada e a custom e a que
    /// a carteira tem fora da lista (sem suspeita) como nas secoes de cima, onde a troca aceita fora da lista
    /// (`TradeAccess.supportsUnlisted`: EVM; na Solana so vendendo); em outra rede, so com saldo; vendendo, so com saldo. A da
    /// lista de dentro do app, a usada numa troca e a de buscar na rede, so comprando nesta rede e onde a troca compra fora da
    /// lista (`TradeCatalog.buysUnlisted`): vao antes pelo Adicionar moeda.
    private func keepsContract(_ match: ContractLookup.Match) -> Bool {
        if let asset = match.asset, asset.id == exclude?.id { return false }
        switch match.source {
        case .listed, .custom, .held:
            guard let asset = match.asset, let network = asset.chain else { return false }
            if match.source != .listed, !TradeAccess.supportsUnlisted(network, buying: !selling) { return false }
            let held = amount(asset).map { !$0.isZero } ?? false
            if selling || network.id != chain.id { return held }
            return true
        case .traded, .catalog, .unknown:
            return !selling && match.chains.contains { $0.id == chain.id } && TradeAccess.supportsUnlisted(chain, buying: true)
                && TradeCatalog.buysUnlisted(chain)
        }
    }

    /// O toque numa linha do contrato colado: a da lista, a custom e a que a carteira tem vao direto, como nas secoes de cima; as
    /// outras abrem o Adicionar moeda nesta rede, e so a custom salva com o mesmo contrato segue para a troca.
    private func pickContract(_ match: ContractLookup.Match) {
        switch match.source {
        case .listed, .custom, .held:
            if let asset = match.asset { onPick(asset) }
        case .traded, .catalog, .unknown:
            addingContract = ContractAddPick(match, chain: chain)
        }
    }

    /// Salvo o contrato pelo Adicionar moeda: a custom com o mesmo contrato nesta rede, pela mesma busca sem rede (nil: o dono
    /// fechou sem salvar, ou salvou em outra rede).
    private func savedContract(_ pick: ContractAddPick) -> Asset? {
        guard case .token = pick.preset.kind, let reference = CustomToken.reference(pick.preset.kind) else { return nil }
        return ContractLookup.resolveOffline(reference, chains: [chain], custom: session.metadata.customTokens, list: nil)
            .first { $0.source == .custom }?.asset
    }

    private func matches(_ asset: Asset) -> Bool {
        query.isEmpty || asset.symbol.localizedCaseInsensitiveContains(query) || asset.name.localizedCaseInsensitiveContains(query)
    }

    /// Do maior saldo para o menor, nas duas secoes (pedido do dono, 17/10/2026): pelo valor
    /// na moeda local quando ha preco, senao pela quantidade; sem saldo, depois, na ordem da
    /// lista. Vendendo, so o que tem saldo.
    private func ordered(_ assets: [Asset]) -> [Asset] {
        let keyed = assets.enumerated().map { index, asset -> (asset: Asset, index: Int, value: Double, amount: Double) in
            let held = amount(asset).map { Fmt.double($0, decimals: asset.decimals) } ?? 0
            let price = asset.origin == nil ? (portfolio.price(of: asset) ?? 0) : 0
            return (asset, index, held * price, held)
        }
        let shown = selling ? keyed.filter { $0.amount > 0 } : keyed
        return shown.sorted { a, b in
            if (a.amount > 0) != (b.amount > 0) { return a.amount > 0 }
            if a.value != b.value { return a.value > b.value }
            if a.amount > 0, a.amount != b.amount { return a.amount > b.amount }
            return a.index < b.index
        }.map(\.asset)
    }

    var body: some View {
        let verified = ordered(TokenRegistry.assets(on: chain).filter { $0.id != exclude?.id && matches($0) })
        let others = ordered(unlisted.filter { $0.id != exclude?.id && matches($0) })
        let elsewhere = ordered(heldElsewhere.filter { $0.id != exclude?.id && matches($0) })
        // Comprando na troca de agora: a busca de todas as moedas sai sozinha quando nada daqui combina, e com o toque
        // quando combina.
        let key = CoinSearchStore.key(query)
        let nothingLocal = verified.isEmpty && others.isEmpty && elsewhere.isEmpty
        // O contrato colado: so as linhas dele, sem a busca por nome e sem a busca de fora (pedido do dono, 14/12/2026).
        let contract = ContractSearch.isContract(query)
        let searching = !contract && !catalogChains.isEmpty && key.count >= 2 && (nothingLocal || widened == key)
        let loaded = loadedResults(searching)
        // A mesma moeda nesta rede, pelas duas fontes: logo abaixo do que a carteira ja tem aqui, antes das outras redes. So
        // com a busca de fora (nada local, ou o toque em "Buscar ... em todas as moedas").
        let shownHere = Set((verified + others).map(\.id))
        let found = searchesHere && foundHere?.key == key && foundHere?.chainID == chain.id
            ? (foundHere?.finds ?? []).map(\.option).filter { $0.id != exclude?.id && !shownHere.contains($0.id) } : []
        // A moeda que a carteira tem em outra rede, achada nesta sem rede (revisao de privacidade de 10/12/2026: o bug da SHIB
        // da BNB Chain sem afrouxar a trava de cima). A conferencia nas duas fontes so sai no toque na linha.
        let foundCoins = Set(found.isEmpty ? [] : (foundHere?.finds ?? []).filter { find in found.contains { $0.id == find.id } }.map(\.coinID))
        let suggested = searchesHere && nearbyHere?.key == key && nearbyHere?.chainID == chain.id
            ? (nearbyHere?.suggestions ?? []).filter { !foundCoins.contains($0.coinID) } : []
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: String(localized: "Escolher token")) { dismiss() }
            TextField("", text: $query, prompt: (catalogChains.isEmpty ? Text("Buscar por nome") : Text("Buscar qualquer moeda")).foregroundColor(Palette.inkDead))
                // Um teto acima de qualquer chave: a conferencia do segredo roda no desenho da tela, e a busca para em 60.
                .onChange(of: query) { _, new in if new.count > 128 { query = String(new.prefix(128)) } }
                .typeStyle(.body).foregroundStyle(Palette.ink)
                .padding(.horizontal, Space.md).frame(height: 44)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.rail))
                .padding(.horizontal, Space.gutter).padding(.top, Space.md)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if contract {
                        ContractMatchRows(query: query, chains: contractChains, keep: keepsContract,
                                          trailing: { asset in amount(asset).flatMap { $0.isZero ? nil : Fmt.crypto($0, decimals: asset.decimals) } },
                                          onSelect: pickContract)
                    } else {
                        // As verificadas primeiro; as de fora da lista, embaixo delas (pedido do dono,
                        // 17/10/2026).
                        if !others.isEmpty || !found.isEmpty || !suggested.isEmpty || !elsewhere.isEmpty, !verified.isEmpty {
                            section(String(localized: "Verificadas"))
                        }
                        ForEach(verified) { row($0) }
                        if !others.isEmpty || !found.isEmpty || !suggested.isEmpty {
                            section(String(localized: "Fora da lista verificada"))
                            ForEach(others) { row($0) }
                            // A pesquisada nesta rede, com a rede escrita na linha: a da lista ja salva vai direto, a nova passa
                            // pelo Adicionar moeda (nome, simbolo e casas lidos na rede); na revisao, o cartao do contrato.
                            ForEach(found) { option in
                                // A logo da moeda que as duas fontes confirmaram neste contrato (a SHIB na Binance-Peg da BNB Chain;
                                // 14/12/2026), pela regra de `TokenLogoPolicy`: so a embarcada, nunca com alto risco, suspeita ou imitacao,
                                // e so com o contrato ligado a moeda por um fato mais forte (`logoCoinID`; pentest de 15/12/2026, D1):
                                // a propria moeda, ou uma ponte oficial dela pela regra da lista embarcada (`CoinList.bridges`, 15/12/2026).
                                row(option.asset, showsNetwork: true, tiedCoinID: foundHere?.finds.first { $0.id == option.id }?.logoCoinID) {
                                    if option.ready { onPick(option.asset) } else { addingFound = option }
                                }
                                .accessibilityIdentifier("troca-na-rede-\(option.asset.symbol)")
                            }
                            // A achada sem rede: nada entra antes da conferencia nas duas fontes, que so sai neste toque.
                            ForEach(suggested) { suggestion in
                                suggestionRow(suggestion,
                                              status: checking == suggestion.id ? String(localized: "Conferindo o contrato…")
                                                  : checkNote?.id == suggestion.id ? checkNote?.text : nil)
                                .accessibilityIdentifier("troca-sugerida-\(suggestion.symbol)")
                            }
                        }
                        // As moedas que a carteira tem nas outras redes, com a rede na linha: escolher uma muda a rede la em cima.
                        if !elsewhere.isEmpty {
                            section(String(localized: "Suas moedas em outras redes"))
                            ForEach(elsewhere) { row($0, showsNetwork: true) }
                        }
                        // Qualquer moeda, como em Receber (pedido do dono, 06/11/2026): a rede dela e escolhida depois, e a
                        // moeda nova passa antes pelo Adicionar moeda.
                        if searching {
                            catalogSection(listedIDs: Set((verified + others + elsewhere).compactMap(\.coingeckoID)), nothingListed: nothingLocal && found.isEmpty)
                        } else if !catalogChains.isEmpty, key.count >= 2 {
                            Button { widened = key } label: {
                                HStack(spacing: Space.sm) {
                                    Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.ink)
                                        .frame(width: 36, height: 36).background(Circle().fill(Palette.control))
                                    Text("Buscar “\(query.trimmingCharacters(in: .whitespaces))” em todas as moedas")
                                        .typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(2)
                                    Spacer()
                                }
                                .padding(.horizontal, Space.gutter).frame(minHeight: Height.row)
                            }
                            .buttonStyle(RowStyle(surface: .body))
                            .accessibilityIdentifier("troca-buscar-todas")
                        }
                        if selling, verified.isEmpty, others.isEmpty, elsewhere.isEmpty {
                            Text(query.isEmpty ? String(localized: "Nada para vender na \(chain.name) ainda. Receba ou troque em outra rede primeiro.")
                                               : String(localized: "Nada com este nome entre o que você tem na \(chain.name)."))
                                .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, Space.gutter).padding(.top, Space.md)
                        }
                        if TradeAccess.supportsUnlisted(chain, buying: !selling) {
                            Button { adding = true } label: {
                                HStack(spacing: Space.sm) {
                                    Image(systemName: "plus").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.ink)
                                        .frame(width: 36, height: 36).background(Circle().fill(Palette.control))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Adicionar moeda pelo contrato").typeStyle(.row).foregroundStyle(Palette.ink)
                                        Text("Qualquer token que os provedores trocam na \(chain.name)").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, Space.gutter).frame(minHeight: Height.row)
                            }
                            .buttonStyle(RowStyle(surface: .body))
                            .accessibilityIdentifier("troca-adicionar-moeda")
                        }
                    }
                }
                .padding(.top, Space.xs)
                .padding(.bottom, Space.lg)
            }
        }
        .presentationDetents([.large])
        .presentationBackground(Palette.body)
        .presentationCornerRadius(Radius.sheet)
        .sheet(isPresented: $adding) {
            NavigationStack {
                AddCustomTokenView(preset: AddCustomTokenView.Preset(chain: chain, kind: .native)) { adding = false }
            }
            .presentationBackground(Palette.void)
        }
        .sheet(item: $looking) { result in
            NavigationStack {
                TradeCatalogLookup(result: result, chains: catalogChains, exclude: exclude?.id) { asset in
                    looking = nil
                    onPick(asset)
                }
            }
            .presentationBackground(Palette.body)
        }
        .sheet(item: $addingContract) { pick in
            NavigationStack {
                // Salvo pelo Adicionar moeda (o contrato nesta rede, lido e conferido na previa), a moeda segue para a troca.
                AddCustomTokenView(preset: pick.preset) {
                    let saved = savedContract(pick)
                    addingContract = nil
                    if let saved { onPick(saved) }
                }
            }
            .presentationBackground(Palette.void)
        }
        .sheet(item: $addingFound) { option in
            NavigationStack {
                // Salva pelo Adicionar moeda (o mesmo contrato na mesma rede), a moeda segue para a troca.
                AddCustomTokenView(preset: AddCustomTokenView.Preset(chain: option.asset.chain, kind: option.asset.kind)) {
                    let saved = TradeCatalog.saved(option.asset, custom: session.metadata.customTokens)
                    addingFound = nil
                    if let saved { onPick(saved) }
                }
            }
            .presentationBackground(Palette.void)
        }
        .task(id: searching ? key : "") {
            guard searching else { return }
            await search.search(query)
        }
        #if DEBUG
        // `-tela escolher-token -busca <texto>`: a busca ja digitada, para a captura (14/12/2026).
        .task {
            if DebugDemo.screen == "escolher-token", query.isEmpty, let text = DemoContractReading.argument("-busca") {
                query = text
                // `-todas` (15/12/2026): o mesmo do toque em "Buscar ... em todas as moedas" (a busca de verdade, na rede).
                if DebugDemo.arguments.contains("-todas") { widened = CoinSearchStore.key(text) }
            }
        }
        #endif
        // Chegados os resultados da busca (ja com a espera da digitacao), a leitura nas duas fontes; o texto novo cancela a de
        // antes. Fontes fora: nada aparece aqui, e a lista local segue na tela.
        .task(id: searchesHere && loaded != nil ? "\(key)|\(chain.id)|\(exclude?.id ?? "")|\(session.metadata.customTokens.count)|"
                  + (loaded ?? []).map(\.id).joined(separator: ",") : "") {
            guard searchesHere, let loaded, !loaded.isEmpty else { return }
            let list = await EmbeddedCatalog.load()
            let finds = await TradeChainSearch.shared.find(results: loaded, query: query, chain: chain, list: list,
                                                           custom: session.metadata.customTokens, exclude: exclude?.id,
                                                           client: CoinSearchStore.coinClient)
            guard !Task.isCancelled else { return }
            foundHere = FoundHere(key: key, chainID: chain.id, finds: finds)
        }
        // A moeda que a carteira tem em outra rede, procurada nesta pela lista de dentro do app: sem rede nenhuma, a cada texto.
        .task(id: searchesHere && key.count >= 2 && !elsewhere.isEmpty
                  ? "\(key)|\(chain.id)|\(exclude?.id ?? "")|\(session.metadata.customTokens.count)|" + elsewhere.map(\.id).joined(separator: ",")
                  : "") {
            guard searchesHere, key.count >= 2, !elsewhere.isEmpty else { return }
            let list = await EmbeddedCatalog.load()
            let text = query, sale = chain, custom = session.metadata.customTokens, excluded = exclude?.id
            let suggestions = await Task.detached(priority: .userInitiated) {
                TradeCatalog.nearby(elsewhere, query: text, chain: sale, list: list, custom: custom, exclude: excluded)
            }.value
            guard !Task.isCancelled else { return }
            nearbyHere = NearbyHere(key: key, chainID: chain.id, suggestions: suggestions)
        }
    }

    /// O toque na moeda achada sem rede: a conferencia nas duas fontes (so o id e o simbolo saem), e so com as duas
    /// concordando no contrato da lista de dentro a moeda segue (a salva vai direto; a nova abre o Adicionar moeda).
    private func confirm(_ suggestion: TradeCatalog.Suggestion) {
        guard checking == nil else { return }
        checking = suggestion.id
        checkNote = nil
        Task {
            let list = await EmbeddedCatalog.load()
            let answer = await TradeChainSearch.shared.confirm(suggestion, chain: chain, list: list, custom: session.metadata.customTokens,
                                                               exclude: exclude?.id, client: CoinSearchStore.coinClient)
            checking = nil
            switch answer {
            case .confirmed(let option):
                if option.ready { onPick(option.asset) } else { addingFound = option }
            case .refused:
                checkNote = CheckNote(id: suggestion.id,
                                      text: String(localized: "As fontes não confirmaram este contrato na \(chain.name). A moeda não foi adicionada."))
            case .unavailable:
                checkNote = CheckNote(id: suggestion.id, text: String(localized: "Não deu para conferir o contrato agora. Tente de novo."))
            }
        }
    }

    private func section(_ title: String) -> some View {
        Text(title).typeStyle(.note).foregroundStyle(Palette.inkSoft)
            .padding(.horizontal, Space.gutter).padding(.top, Space.md).padding(.bottom, Space.xxs)
    }

    /// Os achados da busca fora do que a folha ja mostra, como em Receber.
    @ViewBuilder
    private func catalogSection(listedIDs: Set<String>, nothingListed: Bool) -> some View {
        switch search.status(query) {
        case .loaded(let results)?:
            let shown = results.filter { !listedIDs.contains($0.id) }
            if !shown.isEmpty {
                section(String(localized: "Mais moedas, fora da lista verificada"))
                ForEach(shown) { resultRow($0) }
            } else if nothingListed {
                searchNote(String(localized: "Nenhuma moeda com esse nome ou símbolo."))
            }
        case .failed?:
            VStack(alignment: .leading, spacing: Space.xs) {
                searchNote(String(localized: "O CoinGecko não respondeu agora. Aparecem só as moedas verificadas."))
                TertiaryButton(title: String(localized: "Buscar de novo")) {
                    search.retry(query)
                    Task { await search.search(query) }
                }
                .padding(.horizontal, Space.gutter)
            }
        case .phrase?:
            searchNote(String(localized: "Isto parece o começo das palavras de uma carteira, e a busca não saiu do iPhone. As palavras só se digitam ao importar uma carteira."))
        case .privateKey?:
            searchNote(String(localized: "Isto parece uma chave privada, e a busca não saiu do iPhone. Não mostre essa chave a ninguém."))
        case .loading?, .retrying?, nil:
            section(String(localized: "Mais moedas, fora da lista verificada"))
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: Space.sm) {
                    ShimmerBar(width: 36, height: 36)
                    VStack(alignment: .leading, spacing: 6) {
                        ShimmerBar(width: 72, height: 14)
                        ShimmerBar(width: 140, height: 12)
                    }
                    Spacer()
                }
                .padding(.horizontal, Space.gutter).frame(minHeight: Height.row)
                .accessibilityHidden(true)
            }
        }
    }

    private func searchNote(_ text: String) -> some View {
        Text(text).typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Space.gutter).padding(.top, Space.md)
    }

    private func resultRow(_ result: CoinSearchResult) -> some View {
        Button { looking = result } label: {
            HStack(spacing: Space.sm) {
                CoinLogo(coingeckoID: result.id, symbol: result.symbol, size: 36, remoteURL: result.image, ringColor: Palette.body)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: result.symbol).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                    Text(verbatim: result.name).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1)
                }
                Spacer()
                // A posicao no mercado separa a moeda de uma copia com o mesmo simbolo.
                Text(result.rank.map { String(localized: "Nº \($0) no mercado") } ?? String(localized: "Sem posição no mercado"))
                    .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
            }
            .padding(.horizontal, Space.gutter).frame(minHeight: Height.row)
        }
        .buttonStyle(RowStyle(surface: .body))
    }

    /// A moeda achada sem rede (`TradeCatalog.Suggestion`): so a moeda e a rede ("Shiba Inu · BNB Chain"), com o selo de nao
    /// verificada; o contrato, quando ha mais de um candidato, so sai da conferencia. `status`: a frase da conferencia embaixo
    /// do nome.
    ///
    /// A logo: so a que vai dentro do app, a da moeda sugerida (`Suggestion.logoID`), com qualquer numero de contratos
    /// candidatos (pedido do dono de 15/12/2026: a da SHIB na BNB Chain tinha voltado para as letras). A linha sugere a moeda,
    /// e nome e logo vem os dois da lista confiavel de dentro do app; nenhum contrato foi escolhido nem aparece ainda. Sem o
    /// arquivo no pacote, ou com alto risco ou imitacao num candidato, as letras. Nada e baixado por ela antes do toque
    /// (nenhum pedido sai, nada fica guardado: `coingeckoID` so com o arquivo no pacote, e sem `remoteURL` nem `logoAsset`),
    /// e o selo de nao verificada e o caminho do toque (as duas fontes, o Adicionar moeda, o cartao do contrato) sao os mesmos.
    private func suggestionRow(_ suggestion: TradeCatalog.Suggestion, status: String?) -> some View {
        let busy = checking == suggestion.id
        let bundledID = suggestion.logoID(list: EmbeddedCatalog.loaded).flatMap { UIImage(named: "logo-\($0)") != nil ? $0 : nil }
        return Button { confirm(suggestion) } label: {
            HStack(spacing: Space.sm) {
                CoinLogo(coingeckoID: bundledID, symbol: suggestion.symbol, size: 36, network: suggestion.chain, ringColor: Palette.body,
                         unverified: bundledID == nil, logoAsset: nil)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: suggestion.symbol).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                        TokenBadge(.unverified)
                    }
                    HStack(spacing: 0) {
                        Text(verbatim: suggestion.name).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1)
                        Text(verbatim: " · " + (suggestion.chain?.name ?? suggestion.chainID))
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1).fixedSize().layoutPriority(1)
                    }
                    if let status {
                        Text(status).typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                if busy { ProgressView().tint(Palette.inkSoft) }
            }
            .padding(.horizontal, Space.gutter).frame(minHeight: Height.row)
        }
        .buttonStyle(RowStyle(surface: .body))
    }

    /// `showsNetwork`: o nome da rede na linha, inteiro, depois do nome da moeda (as moedas de outras redes e a achada pela busca
    /// nesta rede: "Shiba Inu · Ethereum"). `action`: no lugar de escolher a moeda direto.
    /// `tiedCoinID`: a moeda que a busca nesta rede confirmou pelas duas fontes no contrato, com o contrato ligado a ela por um
    /// fato mais forte (`TradeCatalog.OnChainFind.logoCoinID`).
    private func row(_ asset: Asset, showsNetwork: Bool = false, tiedCoinID: String? = nil, action: (() -> Void)? = nil) -> some View {
        let unverified = asset.origin != nil
        return Button { if let action { action() } else { onPick(asset) } } label: {
            HStack(spacing: Space.sm) {
                CoinLogo(coingeckoID: asset.coingeckoID, symbol: asset.symbol, size: 36, network: asset.chain, ringColor: Palette.body,
                         unverified: unverified, logoAsset: unverified ? asset : nil, tiedCoinID: unverified ? tiedCoinID : nil)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: asset.symbol).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                        if unverified { TokenBadge(asset.isCustom ? .custom : .unverified) }
                    }
                    HStack(spacing: 0) {
                        // C5: o embrulhado de ponte isento de imitacao leva o nome da ponte ("USD Coin · Wormhole").
                        Text(verbatim: asset.name + (TokenSafety.bridgeName(asset).map { " · " + $0 } ?? ""))
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1)
                        // O nome da moeda encolhe antes; a rede fica inteira.
                        if showsNetwork, let network = asset.chain {
                            Text(verbatim: " · " + network.name)
                                .typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1).fixedSize().layoutPriority(1)
                        }
                    }
                }
                Spacer()
                if let amount = amount(asset), !amount.isZero {
                    Text(Fmt.crypto(amount, decimals: asset.decimals)).typeStyle(.note).foregroundStyle(Palette.ink)
                }
            }
            .padding(.horizontal, Space.gutter).frame(minHeight: Height.row)
        }
        .buttonStyle(RowStyle(surface: .body))
    }
}

/// Tocou numa moeda da busca, comprando (pedido do dono, 06/11/2026): as opcoes de compra pela regra de `TradeCatalog`, a
/// mesma do `RedesDaTroca` do Android. A lista embarcada e a leitura de agora inteira: as linhas so aparecem com o aviso do
/// CoinGecko e o contrato atual ja lidos. A da lista verificada e a ja adicionada vao direto; a nova passa antes pelo
/// Adicionar moeda, que le nome, simbolo e casas na propria rede e mostra o contrato inteiro com o aviso de nao verificado.
struct TradeCatalogLookup: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    let result: CoinSearchResult
    /// As redes da troca com conta nesta carteira.
    let chains: [Chain]
    /// O ativo do outro lado da troca: nao volta como opcao.
    let exclude: String?
    let onPick: (Asset) -> Void
    @State private var adding: TradeCatalog.Option?
    @State private var read: Read?
    @State private var round = 0

    /// A lista embarcada e a leitura de agora (nil: nao respondeu).
    struct Read {
        let local: CatalogCoin?
        let live: CatalogCoin?
    }

    var body: some View {
        Group {
            if let read {
                content(read)
            } else {
                VStack(spacing: Space.md) {
                    Spacer()
                    ProgressView().tint(Palette.inkSoft)
                    Text("Buscando as redes de \(result.symbol)")
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).multilineTextAlignment(.center)
                        .padding(.horizontal, Space.gutter)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
        }
        .background(Palette.body.ignoresSafeArea())
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                }
                .accessibilityLabel("Fechar")
            }
        }
        // Salva pelo Adicionar moeda (o mesmo contrato na mesma rede), a moeda segue para a troca.
        .navigationDestination(item: $adding) { option in
            AddCustomTokenView(preset: AddCustomTokenView.Preset(chain: option.asset.chain, kind: option.asset.kind)) {
                if let saved = TradeCatalog.saved(option.asset, custom: session.metadata.customTokens) { onPick(saved) } else { adding = nil }
            }
        }
        .task(id: round) {
            read = nil
            // Moeda da lista verificada: so as formas verificadas, sem perguntar nada na rede.
            if TradeCatalog.isListed(result.id) {
                read = Read(local: nil, live: nil)
                return
            }
            let local = await CoinSearchStore.shared.localCoin(result.id)
            let live = try? await CoinCatalog.coinAllNetworks(id: result.id, symbol: result.symbol, name: result.name)
            guard !Task.isCancelled else { return }
            read = Read(local: local, live: live)
        }
    }

    private func content(_ read: Read) -> some View {
        let options = TradeCatalog.options(coinID: result.id, local: read.local, live: read.live, chains: chains,
                                           custom: session.metadata.customTokens, exclude: exclude)
        let symbol = read.live?.symbol ?? read.local?.symbol ?? result.symbol
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.sm) {
                    CoinLogo(coingeckoID: result.id, symbol: symbol, size: 32, remoteURL: result.image, ringColor: Palette.body)
                    Text("Comprar \(symbol)").typeStyle(.title).foregroundStyle(Palette.ink)
                }
                if read.live?.hasNotice == true {
                    // O texto do aviso e de quem escreveu, com link: a tela so diz que existe.
                    Text("O CoinGecko publicou um aviso sobre \(symbol) (ataque, migração ou golpe). Confira as notícias da moeda antes de comprar.")
                        .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Space.sm)
                }
                if result.id.hasPrefix(CoinCatalog.paprikaPrefix) {
                    // Achada so no CoinPaprika: tentar de novo nao muda nada.
                    Text("Esta moeda não está no CoinGecko. Fora da lista verificada, a troca só compra o contrato que o CoinGecko confirma.")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Space.sm)
                } else if !TradeCatalog.isListed(result.id), !TradeCatalog.confirmed(coinID: result.id, live: read.live) {
                    // Sem a leitura de agora confirmada pelo CoinGecko, nada de fora da lista: o contrato espera por ela.
                    Text("O CoinGecko não respondeu agora. Aparecem só as moedas verificadas.")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Space.sm)
                    TertiaryButton(title: String(localized: "Tentar de novo")) { round += 1 }
                        .padding(.top, Space.xxs)
                } else if options.isEmpty {
                    Text("A troca ainda não compra \(symbol) nas redes desta carteira.")
                        .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Space.sm)
                }
                if !options.isEmpty {
                    if options.contains(where: { !$0.ready }) {
                        Text("Escolha a rede. Fora da lista verificada, a moeda entra pelo contrato que o CoinGecko ou o CoinPaprika listam: antes da troca, a carteira lê nome, símbolo e casas na própria rede e mostra o contrato inteiro.")
                            .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                            .padding(.top, Space.sm)
                    }
                    VStack(spacing: 0) {
                        ForEach(options) { networkRow($0) }
                    }
                    .padding(.top, Space.md)
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.xs)
        }
    }

    private func networkRow(_ option: TradeCatalog.Option) -> some View {
        let standard = option.asset.kind == .native ? option.asset.symbol : (option.asset.chain.map(ReceiveCoin.standard) ?? "")
        return Button {
            if option.ready { onPick(option.asset) } else { adding = option }
        } label: {
            HStack(spacing: Space.sm) {
                if let chain = option.asset.chain { NetworkBadge(chain: chain, size: 32, ring: Palette.body) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: option.asset.chain?.name ?? "").typeStyle(.row).foregroundStyle(Palette.ink)
                    Text(verbatim: option.verified ? standard : String(localized: "\(standard) · não verificado"))
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                }
                Spacer()
                Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
            }
            .frame(minHeight: Height.row)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("troca-busca-rede-\(option.asset.chainID)")
    }
}

/// T4: tolerancia de preco.
/// T3: a rota, com a divisao entre provedores como ganho medido.
struct RouteSheet: View {
    let quote: TradeQuote
    /// Escolher outra cotacao da rodada (pedido do dono, 17/10/2026). Nil: so mostra.
    var onChoose: ((TradeQuote.Alternative) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    private var explanation: String {
        if quote.execution == .order {
            return String(localized: "Uma ordem assinada no leilão da CoW: os solvers disputam com a liquidez das corretoras descentralizadas e dos formadores de mercado. Se não couber de uma vez, ela é preenchida em partes, cada uma pelo mínimo garantido ou mais. O que não sair em 30 minutos continua na sua carteira, sem custo.")
        }
        return quote.legs.count > 1
            ? String(localized: "São \(quote.legs.count) transações, uma por provedor, confirmadas com um único \(KeyServices.biometryName). Cada parte é independente: se uma não passar, você fica com o que foi trocado, e o saldo daquela parte continua na sua carteira.")
            : String(localized: "Tudo acontece numa transação só. Ou executa inteira, ou nada sai da sua carteira.")
    }

    private func amount(_ value: BigUInt) -> String {
        Fmt.crypto(value, decimals: quote.buy.decimals, symbol: quote.buy.symbol)
    }

    /// Quanto a alternativa garante a menos (ou a mais) que a rota de agora.
    private func difference(_ out: BigUInt) -> String? {
        let current = Fmt.double(quote.minimumOut, decimals: quote.buy.decimals)
        let other = Fmt.double(out, decimals: quote.buy.decimals)
        guard current > 0 else { return nil }
        let percent = (other / current - 1) * 100
        guard abs(percent) >= 0.01 else { return String(localized: "o mesmo") }
        return (percent > 0 ? "+" : "−") + "\(Fmt.grouped(abs(percent), fractionDigits: 2))%"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: quote.legs.count > 1 ? String(localized: "Como a sua ordem foi dividida") : String(localized: "Rota da troca")) { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: Space.sm) {
                    ForEach(Array(quote.legs.enumerated()), id: \.offset) { _, leg in
                        HStack(spacing: Space.sm) {
                            ProviderLogo(name: leg.provider, size: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(leg.provider).typeStyle(.row).foregroundStyle(Palette.ink)
                                Text(quote.legs.count > 1 ? String(localized: "\(Int((leg.fraction * 100).rounded()))% do valor") : String(localized: "Rota de agora"))
                                    .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                            }
                            Spacer()
                            Text(amount(leg.expectedOut)).typeStyle(.note).foregroundStyle(Palette.ink)
                        }
                        .frame(minHeight: 44)
                    }
                    Text(explanation)
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true).padding(.top, Space.xs)
                    if !quote.alternatives.isEmpty {
                        Text("Outras cotações").typeStyle(.heading).foregroundStyle(Palette.ink).padding(.top, Space.md)
                        Text("O mínimo garantido de cada provedor, pelo valor inteiro. Escolha outro se preferir: na revisão ele é cotado, conferido e simulado de novo.")
                            .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
                        ForEach(Array(quote.alternatives.enumerated()), id: \.offset) { _, alternative in
                            alternativeRow(alternative)
                        }
                    }
                }
                .padding(.horizontal, Space.gutter).padding(.top, Space.md).padding(.bottom, Space.lg)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Palette.body)
        .presentationCornerRadius(Radius.sheet)
    }

    private func alternativeRow(_ alternative: TradeQuote.Alternative) -> some View {
        let choosable = onChoose != nil && quote.choosing(alternative) != nil
        return HStack(spacing: Space.sm) {
            ProviderLogo(name: alternative.provider, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(alternative.provider).typeStyle(.row).foregroundStyle(Palette.ink)
                HStack(spacing: 6) {
                    Text(amount(alternative.out)).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    if let difference = difference(alternative.out) {
                        Text(difference).typeStyle(.note).foregroundStyle(difference.hasPrefix("+") ? Palette.up : Palette.inkMuted)
                    }
                }
            }
            Spacer(minLength: Space.xs)
            if choosable {
                Button { onChoose?(alternative) } label: {
                    Text("Usar").typeStyle(.label).foregroundStyle(Palette.ink)
                        .padding(.horizontal, Space.sm).frame(height: 32)
                        .background(Capsule(style: .continuous).fill(Palette.control))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Usar \(alternative.provider)"))
                .accessibilityIdentifier("rota-usar-\(alternative.provider)")
            }
        }
        .frame(minHeight: 48)
    }
}

/// A proxima cotacao: um anel amarelo que esvazia, com os segundos no meio. Cada segundo
/// mostrado esvazia ate o seguinte, e o ultimo chega a zero bem quando a busca comeca. Buscando,
/// o anel fica vazio, com o trilho respirando, e a cotacao nova o enche de volta (pedido do
/// dono, 23/10/2026: no fim ele voltava um quarto de volta e ficava girando).
struct QuoteTimer: View {
    let seconds: Int
    let total: Int
    var refreshing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shown = refreshing ? 0 : max(0, min(seconds, total))
        let remaining = CGFloat(max(shown - 1, 0)) / CGFloat(max(total, 1))
        // Recomecou (cotacao nova): enche rapido; contando: esvazia no ritmo do segundo.
        let refill = !refreshing && seconds >= total
        ZStack {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !refreshing || reduceMotion)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let breath = refreshing && !reduceMotion ? 0.22 + 0.3 * (0.5 + 0.5 * sin(t * 2 * .pi / 1.2)) : 0.22
                Circle().stroke(Palette.caution.opacity(breath), lineWidth: 2.5)
            }
            Circle()
                .trim(from: 0, to: remaining)
                .stroke(Palette.caution, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : (refill ? .easeOut(duration: 0.45) : .linear(duration: 1)), value: remaining)
            Text(verbatim: "\(shown)")
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(Palette.caution)
                .contentTransition(.numericText(countsDown: !refill))
                .animation(.easeOut(duration: 0.2), value: shown)
        }
        .frame(width: 24, height: 24)
        .accessibilityElement()
        .accessibilityLabel(Text("Nova cotação em \(refreshing ? 0 : seconds) s"))
        .accessibilityIdentifier("troca-proxima-cotacao")
    }
}
