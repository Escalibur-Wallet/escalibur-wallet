import EscaliburChains
import EscaliburCold
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import SwiftUI

/// T3 a T5: revisar o plano da troca ou da ordem limite, assinar e acompanhar.
///
/// Mesma regra do envio: a tela mostra o plano que o motor montou e validou, nunca a
/// intencao, e o plano precisa ser desta carteira e desta rede antes de qualquer
/// assinatura.
struct TradeReviewFlow: View {
    enum Kind: Sendable {
        case swap(TradeRequest, TradeQuote)
        case limit(LimitOrderRequest)
        /// Cancelar uma ordem aberta, pelo jeito escolhido.
        case cancel(OpenOrder, OpenOrder.Cancellation)
    }

    struct Item: Identifiable {
        let id = UUID()
        let kind: Kind
        let chain: Chain
        /// Valor vendido em moeda do dono, para a camada de voz; nil sem cotacao.
        let fiat: Double?
        /// Ordem limite: refazer quando vencer (`LimitRenewalCenter`).
        var renewLimit = false
        /// Refazendo uma ordem vencida: o id dela, que sai da lista quando a nova sai.
        var replacesRenewal: String? = nil
        /// Editando uma ordem aberta (pedido do dono, 17/10/2026): etapa 1, cancelar esta;
        /// etapa 2, a ordem nova de `kind`.
        var cancelFirst: Replacement? = nil
    }

    /// A ordem que a edicao substitui, e o jeito de cancelar.
    struct Replacement: Sendable {
        let order: OpenOrder
        let via: OpenOrder.Cancellation
    }

    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    @Environment(Portfolio.self) private var portfolio
    let item: Item
    let onClose: (_ completed: Bool) -> Void
    /// A troca ou a ordem que nao foi montada: o erro volta para a tela da troca, no lugar
    /// desta tela so com o erro e o tentar de novo (pedido do dono, 17/10/2026).
    var onPlanFailed: ((String) -> Void)? = nil
    #if DEBUG
    /// `-tela carregando` e `-tela enviando`: a tela parada numa etapa, sem rede.
    var debugStage: Stage?
    #endif

    /// `unsure`: assinado e enviado sem resposta certa (auditoria 2, M3).
    /// `waitingCancel`: na edicao, o cancelamento da ordem antiga saiu e a tela espera ele confirmar
    /// antes de montar a nova (segunda passada da auditoria de 03/11/2026).
    enum Stage { case planning, review, sending, waitingCancel, done, unsure, refused }
    @State private var stage: Stage = .planning
    @State private var plan: SigningPlan?
    @State private var error: String?
    @State private var ids: [String] = []
    /// O que foi assinado e enviado sem resposta certa: so isto pode ir de novo.
    @State private var unsureSigned: [SignedTransaction]?
    @State private var unsureDetail: String?
    /// A CoW recusou com certeza e disse por que: nada foi criado (01/11/2026).
    @State private var refusedReason: String?
    /// O que ja tinha entrado na rede antes da recusa, e a ordem assinada que a CoW diz ter recusado:
    /// a palavra e dela, e so o cancelamento na cadeia nao depende dela (auditoria de 03/11/2026).
    @State private var refusedNotes: [String] = []
    @State private var refusedOrder: OpenOrder?
    /// A ordem dupla que ficou so na CoW: o que houve com a da 1inch (`TradeSubmission.note`), na tela de concluida.
    @State private var doneNote: String?
    /// A troca imediata enviada, como a rede responde, todas as transacoes do plano.
    @State private var swapOutcome: TradeOutcome = .pending
    @State private var cancellingRefused: Item?
    /// Edicao: a etapa 1 (cancelar a atual) ja saiu, e a etapa da vez e a ordem nova.
    @State private var cancelled = false
    /// A assinatura pela Escalibur Cold em andamento (carteira fria): os toques e a leitura da volta, por cima da revisao.
    @State private var coldSign: ColdSignModel?
    /// A leitura do contrato do token comprado fora da lista, refeita a cada revisao, e o aceite do risco alto.
    @State private var contractCard: ContractReadingCard?
    @State private var riskAccepted = false

    /// O que esta tela assina agora: na edicao, primeiro o cancelamento, depois a ordem nova.
    private var kind: Kind {
        if let replacing = item.cancelFirst, !cancelled { return .cancel(replacing.order, replacing.via) }
        return item.kind
    }

    /// "Etapa 1 de 2" e "Etapa 2 de 2" na edicao; nil fora dela.
    private var stepLine: String? {
        guard item.cancelFirst != nil else { return nil }
        return cancelled ? String(localized: "Etapa 2 de 2: a ordem nova") : String(localized: "Etapa 1 de 2: cancelar a ordem atual")
    }

    private var engine: (any TradeEngine)? { TradeEngines.engine(for: item.chain) }
    /// A carteira deste plano e uma Escalibur Cold: quem assina e o aparelho, por toque, e a revisao continua la.
    private var signsOnCold: Bool { session.selectedWallet?.isCold == true }

    /// A troca e a ordem limite que compram um token fora da lista leem o contrato dele (`ContractReading`).
    private var readsContract: Bool { !isCancel && assets.buy.map(ContractReading.readsOnTrade) == true }

    /// O que esta compra vale na moeda da rede, para dizer se passa do valor testado na simulacao.
    private var purchase: BigUInt? {
        let sold: (asset: Asset, amount: BigUInt)?
        switch kind {
        case .swap(let request, _): sold = (request.sell, request.amountIn)
        case .limit(let request): sold = (request.sell, request.amountIn)
        case .cancel: sold = nil
        }
        guard let sold else { return nil }
        return ContractReading.nativeEquivalent(amount: sold.amount, sell: sold.asset, chain: item.chain,
                                                sellPrice: portfolio.price(of: sold.asset), nativePrice: portfolio.price(of: .native(item.chain)))
    }
    private var isLimit: Bool { if case .limit = kind { return true }; return false }
    private var isCancel: Bool { if case .cancel = kind { return true }; return false }

    /// Os textos de cada etapa, por tipo: troca, ordem limite ou cancelamento.
    private func text(swap: String, limit: String, cancel: String) -> String {
        switch kind {
        case .swap: return swap
        case .limit: return limit
        case .cancel: return cancel
        }
    }

    private var assets: (sell: Asset?, buy: Asset?) {
        switch kind {
        case .swap(let request, _): return (request.sell, request.buy)
        case .limit(let request): return (request.sell, request.buy)
        case .cancel(let order, _):
            // A ordem pode ser de token fora da lista: o que a carteira conhece dele.
            return (TradedAssets.resolve(order.sellAssetID, listed: order.sell, chain: order.chain, session: session, portfolio: portfolio),
                    TradedAssets.resolve(order.buyAssetID, listed: order.buy, chain: order.chain, session: session, portfolio: portfolio))
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                switch stage {
                case .planning: planning
                case .review: review
                case .sending: sending
                case .waitingCancel: waitingCancel
                case .done: done
                case .unsure: unsure
                case .refused: refused
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, waits ? 0 : Space.md)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            // A animacao de espera fica no meio da tela, nao no meio do espaco abaixo do
            // botao de fechar.
            .ignoresSafeArea(.container, edges: waits ? .vertical : [])
            .background(Palette.void.ignoresSafeArea())
            .toolbar {
                // Transmitindo, ou esperando o cancelamento da edicao confirmar (a ordem antiga ja saiu), nao fecha.
                if stage != .sending && stage != .waitingCancel {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { onClose(stage == .done || cancelled) } label: {
                            Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                        }
                        .accessibilityLabel("Fechar")
                    }
                }
            }
        }
        .interactiveDismissDisabled()
        .fullScreenCover(item: $coldSign) { sign in ColdSignFlow(model: sign) }
        // O cancelamento na cadeia da ordem que a CoW diz ter recusado: a mesma revisao das ordens abertas.
        .fullScreenCover(item: $cancellingRefused) { cancel in
            TradeReviewFlow(item: cancel, onClose: { done in
                cancellingRefused = nil
                if done { onClose(cancelled) }
            })
        }
        .task {
            #if DEBUG
            if let debugStage {
                stage = debugStage
                return
            }
            #endif
            await makePlan()
        }
    }

    // MARK: Etapas

    /// Montando ou enviando: so a animacao e o texto, no centro da tela.
    private var waits: Bool { (stage == .planning && error == nil) || stage == .sending || stage == .waitingCancel }

    private var planning: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            if let error {
                Text(text(swap: String(localized: "A troca não foi montada"), limit: String(localized: "A ordem não foi montada"), cancel: String(localized: "O cancelamento não foi montado")))
                    .typeStyle(.title).foregroundStyle(Palette.ink)
                Banner(kind: .failure, title: error)
                Spacer()
                PrimaryButton(title: String(localized: "Tentar de novo")) { Task { await makePlan() } }
                    .padding(.bottom, Space.xs)
            } else {
                Spacer()
                SwapProcessingIndicator(sell: assets.sell, buy: assets.buy, cancelling: isCancel).frame(maxWidth: .infinity)
                Text(text(swap: String(localized: "Recotando e simulando a troca antes de mostrar."), limit: String(localized: "Montando a ordem e conferindo os dados da rede."),
                          cancel: String(localized: "Montando o cancelamento e conferindo a ordem na rede.")))
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                    .frame(maxWidth: .infinity).multilineTextAlignment(.center)
                    .padding(.top, Space.lg)
                Spacer()
            }
        }
    }

    private var review: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let plan {
                    if let stepLine {
                        Text(stepLine).typeStyle(.note).fontWeight(.semibold).foregroundStyle(Palette.inkSoft)
                            .padding(.bottom, Space.sm)
                            .accessibilityIdentifier("etapa-edicao")
                    }
                    if !isCancel {
                        TradeDirectionHeader(sell: assets.sell, buy: assets.buy, sellAmount: plan.review.outgoing?.amount,
                                             buyMinimum: plan.review.incomingMinimum?.amount)
                            .padding(.bottom, Space.lg)
                    }
                    Text(plan.review.title).typeStyle(.title).foregroundStyle(Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if let fiat {
                        Text("cerca de \(Fmt.fiat(fiat, session.currency))").typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, 2)
                    }
                    PlanVerbatimPlate(review: plan.review, collapsible: true).padding(.top, Space.lg)
                    PlanDetailLines(review: plan.review, extra: [(String(localized: "De"), session.selectedWallet?.name ?? "")]
                        + (item.renewLimit ? [(String(localized: "Quando vencer"), String(localized: "O app avisa e pergunta se refaz, com o mesmo preço"))] : []))
                        .padding(.top, Space.lg)
                    // O veredito sobre o que se compra logo depois das linhas do plano. Os avisos do plano vem depois,
                    // todos, sem mudanca: a leitura so soma.
                    if readsContract, let buy = assets.buy {
                        TradeContractReading(buy: buy, purchase: purchase, card: $contractCard, accepted: $riskAccepted)
                            .padding(.top, Space.lg)
                            .padding(.bottom, Space.md)
                    }
                    // Na ordem limite, o aviso das duas assinaturas sai (pedido do dono, 17/10/2026).
                    if !isLimit, plan.review.transactionCount > 1 {
                        Banner(kind: .neutral, title: String(localized: "Você vai assinar \(plan.review.transactionCount) transações de uma vez"),
                               message: String(localized: "A autorização do token vai antes e a troca logo depois, em transações separadas. Se a troca não sair, a autorização continua valendo, só para este valor e só para o contrato desta troca."))
                            .padding(.top, Space.md)
                    }
                    // Outra chave ou contrato no controle desta conta (auditoria 8, 14/11/2026), com o aviso. A troca e a ordem limite
                    // ficam fechadas: o que for comprado chegaria nesta conta (pedido do dono, 15/11/2026, a forma mais segura).
                    if let mark = session.selectedWallet?.foreignControl(on: plan.chain) {
                        Banner(kind: .failure, title: mark.message).padding(.top, Space.sm)
                    }
                    if let closed = closedReason(plan) {
                        Banner(kind: .failure, title: closed).padding(.top, Space.sm)
                    }
                    ForEach(Array(plan.review.warnings.enumerated()), id: \.offset) { _, warning in
                        Banner(kind: .caution, title: PlanWarningText.text(warning, chain: plan.chain)).padding(.top, Space.sm)
                    }
                }
                if signsOnCold { ColdSignerCard(trade: true).padding(.top, Space.lg) }
                if let error { Banner(kind: .failure, title: error).padding(.top, Space.md) }
            }
            .padding(.bottom, Space.lg)
        }
        .safeAreaInset(edge: .bottom) {
            PrimaryButton(title: signsOnCold ? String(localized: "Continuar na Escalibur Cold")
                            : text(swap: String(localized: "Confirmar troca"), limit: String(localized: "Criar ordem limite"), cancel: String(localized: "Cancelar a ordem")),
                          enabled: (plan.map { closedReason($0) == nil } ?? true) && !contractBlocks,
                          loading: readsContract && TradeContractReading.waits(contractCard),
                          // Risco alto aceito: laca branca, nunca lima (tela com risco alto nao tem lima).
                          light: readsContract && contractCard?.riskConsent != nil) {
                Task { await confirm() }
            }
                .padding(.top, Space.sm)
                .padding(.bottom, Space.xs)
                .background(Palette.void)
        }
    }

    private var sending: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Spacer()
            SwapProcessingIndicator(sell: assets.sell, buy: assets.buy, cancelling: isCancel).frame(maxWidth: .infinity)
            Text(text(swap: String(localized: "Enviando a troca"), limit: String(localized: "Enviando a ordem"), cancel: String(localized: "Enviando o cancelamento"))).typeStyle(.title).foregroundStyle(Palette.ink)
                .frame(maxWidth: .infinity).padding(.top, Space.lg)
            Text(sendingNote).typeStyle(.body).foregroundStyle(Palette.inkSoft)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
            Spacer()
        }
    }

    private var waitingCancel: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Spacer()
            SwapProcessingIndicator(sell: assets.sell, buy: assets.buy, cancelling: true).frame(maxWidth: .infinity)
            Text("Esperando o cancelamento confirmar na rede").typeStyle(.title).foregroundStyle(Palette.ink)
                .multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.top, Space.lg)
            Text("A ordem nova é montada depois que o cancelamento da antiga confirmar.").typeStyle(.body).foregroundStyle(Palette.inkSoft)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
            Spacer()
        }
    }

    /// A troca pela CoW: o id devolvido e o UID da ordem, e a tela acompanha o
    /// preenchimento. A ordem limite nao: ela espera o preco, e o andamento fica em Ordens
    /// abertas (pedido do dono, 11/10/2026).
    private var followedOrder: (id: String, kind: OrderProgressPanel.Kind, account: DerivedAccount)? {
        guard let plan, plan.transactions.last is EIP712ValidatedMessage, let id = ids.first,
              let account = session.selectedWallet?.account(item.chain) else { return nil }
        if case .swap = kind { return (id, .swap, account) }
        return nil
    }

    @ViewBuilder
    private var done: some View {
        if case .swap = kind, followedOrder == nil, let last = ids.last {
            swapResult(last, all: ids)
        } else if let order = followedOrder {
            VStack(spacing: 0) {
                Spacer()
                OrderProgressPanel(kind: order.kind, chain: item.chain, orderID: order.id, account: order.account,
                                   sell: assets.sell, buy: assets.buy)
                Spacer()
                PrimaryButton(title: String(localized: "Concluir")) { onClose(true) }.padding(.top, Space.sm).padding(.bottom, Space.xs)
            }
        } else {
            plainDone
        }
    }

    /// O selo e o texto no meio da tela inteira, nao do espaco entre o fechar e os botoes
    /// (pedido do dono, 17/10/2026); os botoes ficam por cima, embaixo.
    private var plainDone: some View {
        VStack(spacing: 0) {
            Spacer()
            if !isLimit, !isOffchainCancel, let last = ids.last, let url = item.chain.explorerURL(tx: last) {
                Link(destination: url) {
                    Text("Ver no \(item.chain.explorerName)").typeStyle(.action)
                        .frame(maxWidth: .infinity).frame(height: Height.secondary)
                }
                .buttonStyle(SecondaryStyle())
            }
            PrimaryButton(title: String(localized: "Concluir")) { onClose(true) }.padding(.top, Space.sm).padding(.bottom, Space.xs)
        }
        .background {
            VStack(spacing: 0) {
                // A moeda da ordem e o checkmark, girando como uma moeda jogada.
                CoinFlipBadge(asset: assets.sell)
                Text(text(swap: String(localized: "Troca enviada"), limit: String(localized: "Ordem limite criada"), cancel: String(localized: "Ordem cancelada")))
                    .typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.lg)
                    .multilineTextAlignment(.center)
                Text(doneMessage)
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                // A dupla que ficou so na CoW: a 1inch recusou a parte dela, ou nao respondeu com certeza.
                if isLimit, let doneNote {
                    Text(doneNote)
                        .typeStyle(.note).foregroundStyle(Palette.caution).padding(.top, Space.sm)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("nota-da-ordem-dupla")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Um pouco acima do meio: com o botao embaixo, o meio exato parecia baixo
            // (pedido do dono, 18/10/2026).
            .offset(y: -56)
            .ignoresSafeArea()
        }
        .sensoryFeedback(.success, trigger: stage == .done)
    }

    /// A troca imediata depois de enviada: a rede aceitar a transmissao nao quer dizer que a troca saiu. A
    /// tela acompanha a transacao ate a rede responder em duas fontes, e so entao diz concluida (o visto e a
    /// vibracao) ou que falhou, com a taxa da rede cobrada. Antes ela mostrava o visto logo na transmissao, e
    /// uma troca que reverteu no bloco parecia feita (moeda com taxa, 03/11/2026).
    private func swapResult(_ transaction: String, all: [String]) -> some View {
        VStack(spacing: 0) {
            Spacer()
            VStack(spacing: 0) {
                switch swapOutcome {
                case .failed(let reason, let partial):
                    Image(systemName: "xmark.circle").font(.system(size: 44)).foregroundStyle(Palette.down)
                    Text("A troca falhou na rede").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
                    Text(reason).typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs)
                    // So diz que o valor ficou quando nenhuma parte da troca saiu (a troca dividida pode ter saido em parte).
                    Text(partial ? String(localized: "Parte da troca saiu antes da falha. Confira o saldo e a Atividade.")
                                 : String(localized: "Moedas que cobram taxa na compra ou na venda costumam falhar assim. O que você vendia continua na carteira."))
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                case .done(let detail):
                    CoinFlipBadge(asset: assets.sell)
                    Text("Troca concluída").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.lg)
                    Text(detail ?? String(localized: "Confirmado na rede.")).typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs)
                case .pending:
                    SwapProcessingIndicator(sell: assets.sell, buy: assets.buy)
                    Text("Troca enviada").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.lg)
                    Text("Esperando a rede confirmar. Pode fechar: a Atividade mostra o resultado.")
                        .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs)
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            Spacer()
            if let url = item.chain.explorerURL(tx: transaction) {
                Link(destination: url) {
                    Text("Ver no \(item.chain.explorerName)").typeStyle(.action)
                        .frame(maxWidth: .infinity).frame(height: Height.secondary)
                }
                .buttonStyle(SecondaryStyle())
            }
            PrimaryButton(title: String(localized: "Concluir")) { onClose(true) }.padding(.top, Space.sm).padding(.bottom, Space.xs)
        }
        .sensoryFeedback(trigger: swapOutcome) { _, now in
            switch now {
            case .done: return .success
            case .failed: return .error
            case .pending: return nil
            }
        }
        .task(id: all.joined()) { await followSwap(all) }
    }

    /// Pergunta a rede por todas as transacoes do plano a cada 5 segundos, por ate 10 minutos, ate todas
    /// confirmarem ou uma falhar (`TradeOutcome`, a mesma regra do Android).
    private func followSwap(_ transactions: [String]) async {
        guard let engine = SendEngines.engine(for: item.chain) else { return }
        var statuses: [String: TransferStatus] = [:]
        for _ in 0..<120 {
            for id in transactions where statuses[id] == nil {
                let now = await engine.status(id, chain: item.chain)
                if case .pending = now { continue }
                statuses[id] = now
            }
            let outcome = TradeOutcome.of(plan, ids: transactions, statuses: statuses)
            if outcome != .pending {
                swapOutcome = outcome
                portfolio.show(session.selectedWallet, session: session, force: true)
                return
            }
            try? await Task.sleep(for: .seconds(5))
            if Task.isCancelled { return }
        }
    }

    /// Ordem da CoW com autorizacao antes: a CoW so aceita a ordem depois que a
    /// autorizacao confirma na rede, e a espera e essa.
    private var sendingNote: String {
        #if DEBUG
        // `-tela enviando-ethereum`: a nota da autorizacao antes, sem plano montado.
        if DebugDemo.screen == "enviando-ethereum" { return String(localized: "Esta ordem precisa de uma confirmação na Ethereum antes. Leva uns 15 a 30 segundos. Não feche o app até terminar.") }
        #endif
        guard let plan, plan.transactions.last is EIP712ValidatedMessage, plan.transactions.count > 1 else {
            return String(localized: "Não feche o app até terminar.")
        }
        // Na Ethereum, um bloco a cada 12 s: a espera, dita, nao parece travamento (pedido do dono, 06/11/2026).
        if item.chain.evmChainID == 1 { return String(localized: "Esta ordem precisa de uma confirmação na Ethereum antes. Leva uns 15 a 30 segundos. Não feche o app até terminar.") }
        return String(localized: "Esta ordem precisa de uma confirmação na \(item.chain.name) antes. Leva alguns segundos. Não feche o app até terminar.")
    }

    // MARK: Acoes

    private var isOffchainCancel: Bool {
        if case .cancel(_, .offchain) = kind { return true }
        return false
    }

    private var doneMessage: String {
        switch kind {
        case .swap: return String(localized: "O saldo novo aparece quando a rede confirmar.")
        case .limit: return String(localized: "A ordem fica aberta até executar, vencer ou você cancelar.")
        case .cancel(_, .offchain): return String(localized: "A CoW recebeu o pedido. Se um solver já estava executando a ordem, ela ainda pode sair.")
        case .cancel(_, .onchain): return String(localized: "A ordem deixa de valer quando a rede confirmar a transação.")
        }
    }

    /// O plano nao saiu. Na troca e na ordem nova, antes de qualquer etapa assinada, o erro
    /// volta para a tela da troca; no cancelamento (e depois dele, na edicao), fica aqui.
    /// O ativo que esta etapa vende (a troca e a ordem limite); o cancelamento nao vende nada.
    private var soldAsset: Asset? {
        switch kind {
        case .swap(let request, _): return request.sell
        case .limit(let request): return request.sell
        case .cancel: return nil
        }
    }

    private func planFailed(_ message: String) {
        if let onPlanFailed, !isCancel, !cancelled { onPlanFailed(message) } else { error = message }
    }

    private func makePlan() async {
        guard let engine else {
            planFailed(String(localized: "Troca nesta rede ainda não está disponível."))
            return
        }
        error = nil
        stage = .planning
        guard let wallet = session.selectedWallet, let account = wallet.account(item.chain) else {
            planFailed(String(localized: "Esta carteira não tem conta nesta rede."))
            return
        }
        // A rede da conta conferida de novo antes, como o Receber: a compra chegaria nesta conta (15/11/2026).
        if !isCancel { await session.checkBeforeReceiving(wallet.id, on: item.chain) }
        // A fila de nonces EVM desta conta, sem o que a rede ja confirmou, entra no
        // pedido: o planejador sabe o que este aparelho ja transmitiu.
        await NonceQueue.prune(session, wallet: wallet.id, chain: item.chain, address: account.address)
        let queue = NonceQueue.queue(session, wallet: wallet.id, chain: item.chain, address: account.address)
        // Uma transacao anterior desta conta que a rede ainda nao viu, ou que tira o mesmo ativo e ainda nao
        // confirmou: o plano pularia o nonce dela, ou leria o saldo de antes dela (auditoria de 03/11/2026). A
        // transacao nao vista so pesa no plano com transacao na cadeia: conferida de novo depois de montar.
        if let reason = NonceQueue.blockedReason(session, wallet: wallet.id, chain: item.chain, address: account.address, asset: soldAsset,
                                                 usesNonce: false) {
            planFailed(reason)
            return
        }
        do {
            let built: SigningPlan
            switch kind {
            case .swap(let r, let quote):
                let request = TradeRequest(walletID: r.walletID, chain: r.chain, account: r.account, sell: r.sell, buy: r.buy,
                                           amountIn: r.amountIn, slippageBasisPoints: r.slippageBasisPoints, nonceQueue: queue,
                                           inParts: r.inParts, acceptsUnanchored: r.acceptsUnanchored, signsOnColdDevice: wallet.isCold)
                built = try await engine.plan(request, quote: quote)
            case .limit(let r):
                // Editando, depois do cancelamento confirmado: a ordem antiga sai da soma das abertas.
                // Na fria, o XRP Ledger e a Stellar gravam o prazo da fria na transacao (a revisao no aparelho leva minutos).
                let request = LimitOrderRequest(walletID: r.walletID, chain: r.chain, account: r.account, sell: r.sell, buy: r.buy,
                                                amountIn: r.amountIn, minimumOut: r.minimumOut, validFor: r.validFor, nonceQueue: queue,
                                                replacing: cancelled ? item.cancelFirst?.order.id : nil, signsOnColdDevice: wallet.isCold,
                                                venue: r.venue)
                built = try await engine.planLimitOrder(request)
            case .cancel(let order, let via):
                built = try await engine.planCancel(order, walletID: wallet.id, account: account, via: via, nonceQueue: queue,
                                                    signsOnColdDevice: wallet.isCold)
            }
            guard planMatches(built) else {
                planFailed(String(localized: "O plano montado não confere com a troca pedida. Nada foi assinado."))
                return
            }
            if let reason = NonceQueue.blockedReason(session, wallet: wallet.id, chain: item.chain, address: account.address, asset: nil,
                                                     usesNonce: built.transactions.contains { $0 is EVMTransaction }) {
                planFailed(reason)
                return
            }
            plan = built
            stage = .review
        } catch {
            // A fila a frente da rede nao e apagada aqui: a poda de antes do plano ja tira, no prazo dela, a transacao que a rede
            // descartou. Apagar tudo numa leitura so (dois nos atrasados logo depois de uma confirmacao) fazia o plano seguinte reusar
            // o nonce de uma transacao viva, como a troca pela rota privada (auditoria 8, 14/11/2026).
            planFailed((error as? LocalizedError)?.errorDescription ?? String(localized: "Não foi possível montar agora. Tente de novo."))
        }
    }

    /// Desta carteira, desta rede e do tipo pedido; vende o ativo pedido, nunca mais
    /// que o valor; garante pelo menos o minimo mostrado do ativo comprado; e o que
    /// entra vai para a propria conta (auditoria 2, M1). O resto foi validado pelo
    /// planejador da rede (minimo decodificado da transacao, contrato na lista).
    private func planMatches(_ plan: SigningPlan) -> Bool {
        guard let wallet = session.selectedWallet, plan.walletID == wallet.id, plan.chain.id == item.chain.id else { return false }
        do {
            switch kind {
            case .swap(let request, let quote):
                guard plan.review.kind == .swap else { return false }
                try PlanIntentCheck.trade(plan.review, sell: request.sell, amountIn: request.amountIn, buy: request.buy,
                                          minimumOut: quote.minimumOut(inParts: request.inParts), owner: request.account.address,
                                          chain: item.chain)
            case .limit(let request):
                guard plan.review.kind == .limitOrder else { return false }
                try PlanIntentCheck.trade(plan.review, sell: request.sell, amountIn: request.amountIn, buy: request.buy,
                                          minimumOut: request.minimumOut, owner: request.account.address, chain: item.chain)
            case .cancel:
                // Cancelar nao move valor: o plano tem de ser so um cancelamento.
                guard plan.review.kind == .cancelOrder, plan.review.outgoing == nil || plan.review.outgoing?.amount == 0 else { return false }
            }
            return true
        } catch {
            return false
        }
    }

    private var contractBlocks: Bool { readsContract && TradeContractReading.blocks(contractCard, accepted: riskAccepted) }

    /// O valor vendido em moeda do dono, do que o plano move: e o que a voz e o
    /// "cerca de" usam. Sem plano, a estimativa da tela anterior.
    private var fiat: Double? {
        guard let outgoing = plan?.review.outgoing else { return item.fiat }
        guard let sell = assets.sell, let price = sell.coingeckoID.flatMap({ portfolio.quotes[$0]?.price }) else { return nil }
        return Fmt.double(outgoing.amount, decimals: sell.decimals) * price
    }

    /// O mesmo valor para a voz, so do plano e com a cotacao da fonte: a estimativa da tela anterior e o preco convertido
    /// na troca de moeda nao decidem se a voz e pedida (sem valor, ela e pedida).
    private var voiceFiat: Double? {
        guard let outgoing = plan?.review.outgoing, let sell = assets.sell, sell.coingeckoID != nil,
              let price = portfolio.firmPrice(of: sell) else { return nil }
        return Fmt.double(outgoing.amount, decimals: sell.decimals) * price
    }

    /// A troca e a ordem limite numa conta que nao recebe (outra chave no controle, nesta carteira ou no mesmo endereco de outra):
    /// o que for comprado chegaria nela, e quem controla a outra chave leva (pedido do dono, 15/11/2026, a forma mais segura).
    /// Cancelar uma ordem nao recebe nada e segue. Na carteira gravada agora, e nao na de quando a tela abriu.
    /// A rede ainda nao lida para outra chave no controle tambem nao recebe a compra: ela espera a conferencia, como o Receber.
    private func closedReason(_ plan: SigningPlan) -> String? {
        guard !isCancel else { return nil }
        return session.tradeClosedReason(walletID: plan.walletID, chain: plan.chain)
    }

    private func confirm() async {
        guard let plan, let engine else { return }
        guard !plan.isExpired() else {
            await makePlan()
            error = String(localized: "Os dados da rede venceram. Confira de novo.")
            return
        }
        guard planMatches(plan) else { return }
        // A leitura do contrato do token comprado: espera o veredito e, com risco alto, o aceite.
        if readsContract, TradeContractReading.waits(contractCard) || contractBlocks { return }
        // A conta que deixou de receber depois da revisao (a marca que chegou com a tela aberta): nada e assinado.
        if let closed = closedReason(plan) {
            error = closed
            return
        }
        // Ate a assinatura: outra transacao desta conta pode ter saido depois da revisao.
        if let wallet = session.selectedWallet, let account = wallet.account(item.chain),
           let reason = NonceQueue.blockedReason(session, wallet: wallet.id, chain: item.chain, address: account.address, asset: soldAsset,
                                                 usesNonce: plan.transactions.contains { $0 is EVMTransaction }) {
            error = reason
            return
        }
        // A carteira fria: o mesmo plano, as mesmas conferencias de antes, e quem confirma e o dono no aparelho (PIN, revisao,
        // a passphrase so la, e o deslizar). Sem voz, Face ID nem passphrase no app.
        if signsOnCold {
            startCold(plan, engine: engine)
            return
        }
        // Cancelar nao tira valor da carteira: a voz fica para o que tira.
        if !isCancel {
            guard await VoiceGate.shared.confirm(.send(fiat: voiceFiat), session: session) else { return }
        }
        // O autoteste da assinatura antes da passphrase e do PIN, fora da thread principal: com um defeito do aparelho,
        // nada e pedido a toa (o Signer confere de novo antes de abrir o cofre; revisao da decima terceira passada).
        guard (try? await Offload.run({ SigningSelfTest.passed(for: plan) })) == true else {
            error = SigningSelfTest.Failure().errorDescription
            return
        }
        // Carteira com passphrase: a passphrase antes do Face ID ou do PIN, conferida dentro do assinador. Ela nunca fica
        // salva e sai zerada logo depois de assinar (pedido do dono, 05/11/2026; ver `PassphraseGate.sign`). Cancelar uma
        // ordem tambem assina, e sem a passphrase o cofre nao tem como.
        let cancelPrompt: ((WalletMeta) -> String)? = isCancel
            ? { String(localized: "Para cancelar a ordem de \($0.name), digite a passphrase. Depois vem o \(KeyServices.biometryName) ou o PIN, como sempre.") }
            : nil
        let signed: [SignedTransaction]
        switch await PassphraseGate.shared.sign(plan, session: session, auth: auth, reason: plan.review.title, prompt: cancelPrompt) {
        case .signed(let result):
            signed = result
        case .cancelled:
            return
        case .waiting(let wait):
            self.error = wait
            return
        case .failed(let error):
            self.error = (error as? Signer.Failure) == .passphraseMismatch ? PassphraseGate.mismatchMessage
                : AuthCoordinator.refusalMessage(error) ?? (error as? LocalizedError)?.errorDescription
                ?? text(swap: String(localized: "A troca não saiu. Nada foi debitado."), limit: String(localized: "A ordem não saiu. Nada foi debitado."),
                        cancel: String(localized: "O cancelamento não saiu. A ordem continua aberta."))
            stage = .review
            return
        }
        await transmit(signed, plan: plan, engine: engine)
    }

    /// Um pedido por transacao do plano (a autorizacao, o embrulho, a troca ou a ordem EIP-712, o cancelamento), com a carteira
    /// do aparelho de que as contas foram lidas. O que volta e conferido contra o plano (`ColdOrderCheck`), e so depois de
    /// todas as assinaturas conferidas o envio normal da tela transmite: os avisos, a renovacao, a edicao e o acompanhamento
    /// sao os mesmos da quente.
    private func startCold(_ plan: SigningPlan, engine: any TradeEngine) {
        guard let wallet = session.selectedWallet, wallet.id == plan.walletID else { return }
        // A rede que o aparelho nao tem (Unichain, Sonic, X Layer): ele nao mostraria a rede nem os tokens dela.
        guard ColdOrderBuilder.deviceKnows(plan.chain) else {
            self.error = String(localized: "A Escalibur Cold ainda não tem a rede \(plan.chain.name). Troque numa rede que o aparelho conhece. Nada foi assinado.")
            return
        }
        // A ordem da 1inch (so nela ou junto com a CoW): so pelo lote, em que o aparelho monta a ordem inteira sozinho (registro 13).
        if plan.transactions.contains(where: { ($0 as? EIP712ValidatedMessage).map { CoWOrder(validated: $0) == nil } ?? false }) {
            startColdBatch(plan, wallet: wallet, engine: engine)
            return
        }
        let orders: [ColdOrder]
        do {
            orders = try ColdOrderBuilder.build(plan, wallet: wallet.coldOrderWallet)
        } catch ColdOrderError.tooLarge {
            self.error = String(localized: "Esta troca é grande demais para a Escalibur Cold guardar. Nada foi assinado.")
            return
        } catch {
            // XRP Ledger e Stellar: o aparelho so aceita as formas fechadas com o firmware (formato-xrp-stellar.md); o que
            // sair delas para aqui, antes do toque.
            self.error = [.xrpl, .stellar].contains(plan.chain.family)
                ? String(localized: "A Escalibur Cold não assina esta ordem nesta forma. No XRP Ledger e na Stellar o aparelho aceita a troca, a ordem limite, o cancelamento e a linha de confiança antes delas, sem memo, com taxa dentro do limite e ativo de código padrão de um emissor que não seja a própria conta. Nada foi assinado.")
                : String(localized: "A Escalibur Cold ainda não assina esta operação. Nada foi assinado.")
            return
        }
        let summary = ColdTradeSummary.summary(plan: plan, orders: orders, assets: assets, passphrase: wallet.coldOrderWallet == .passphrase)
        // A troca pelos routers leva o prazo deles na calldata (20 minutos desde a cotacao, na fria): passado, a rede
        // reverteria e cobraria a taxa. A ordem da CoW (imediata, em partes ou limite) e o cancelamento nao tem esse prazo.
        // Com a troca dividida entre fontes, vale o mais cedo das pernas; agregador sem prazo na calldata, 19 minutos do plano.
        let swapDeadline: Date? = {
            guard case .swap(let request, let quote) = kind, !request.inParts, quote.execution == .transactions else { return nil }
            // O prazo real gravado na calldata de cada transacao, menos a folga (`TradeRouterDeadline`).
            return plan.transactions.compactMap { $0 as? EVMTransaction }
                .map { TradeRouterDeadline.broadcastCutoff(data: $0.data, planCreatedAt: plan.createdAt) }.min()
        }()
        var expired: (@MainActor ([SignedTransaction]) async -> Bool)?
        if let swapDeadline { expired = { @MainActor _ in Date() > swapDeadline } }
        // XRP Ledger e Stellar: o prazo gravado em cada transacao (LastLedgerSequence, maxTime) pela hora da rede, como no envio
        // pela fria. Vencido, nada e transmitido e o dono monta de novo; sem leitura, segue.
        if [.xrpl, .stellar].contains(plan.chain.family) {
            expired = { @MainActor signed in await engine.expiry(of: signed, plan: plan) == .expired }
        }
        coldSign = ColdSignModel(plan: plan, orders: orders, summary: summary, wallet: wallet, expired: expired,
                                 stepTitles: ColdTradeSummary.stepTitles(plan: plan, assets: assets)) { signed in
            coldSign = nil
            // A conta fechada de novo depois dos toques, como antes de assinar: a marca de outra chave pode ter chegado no meio.
            if let closed = closedReason(plan) {
                error = closed
                return
            }
            Task { await transmit(signed, plan: plan, engine: engine) }
        } onClose: {
            coldSign = nil
        }
    }

    /// O plano inteiro num lote da Escalibur Cold (a ordem da 1inch so vai assim). As assinaturas voltam conferidas
    /// (`ColdBatch.signed`) e postas na ordem do plano antes do envio de sempre.
    private func startColdBatch(_ plan: SigningPlan, wallet: WalletMeta, engine: any TradeEngine) {
        guard ColdBatch.supported(by: wallet.coldBatchVersion),
              let owner = plan.transactions.compactMap({ ($0 as? EIP712ValidatedMessage)?.account }).first,
              let batchPlan = ColdBatch.Plan(plan, account: owner, wallet: wallet.coldOrderWallet),
              let package = try? ColdBatch.package(batchPlan)
        else {
            self.error = String(localized: "Atualize a Escalibur Cold para assinar ordens na 1inch. Nada foi assinado.")
            return
        }
        let summary = ColdTradeSummary.summary(plan: plan, orders: [], assets: assets, passphrase: wallet.coldOrderWallet == .passphrase)
        let model = ColdSignModel(plan: plan, orders: [], summary: summary, wallet: wallet,
                                  batch: ColdSignModel.Batch(package: package, plan: batchPlan)) { signed in
            coldSign = nil
            guard let inOrder = try? ColdBatch.inPlanOrder(signed, plan: plan) else {
                error = String(localized: "As assinaturas não conferem com as ordens revisadas. Nada foi enviado.")
                return
            }
            if let closed = closedReason(plan) {
                error = closed
                return
            }
            Task { await transmit(inOrder, plan: plan, engine: engine) }
        } onClose: {
            coldSign = nil
        }
        // O aparelho recusou o lote (firmware sem o registro 13): nada foi assinado.
        model.onBatchRefused = {
            coldSign = nil
            error = String(localized: "Atualize a Escalibur Cold para assinar ordens na 1inch. Nada foi assinado.")
        }
        coldSign = model
    }

    /// Envia o que foi assinado. Erro aqui nao quer dizer que nada saiu: a resposta pode
    /// ter se perdido depois de a rede (ou a CoW) receber. A tela diz isso e so oferece
    /// enviar de novo os mesmos bytes, que tem o mesmo id e nao pagam duas vezes.
    private func transmit(_ signed: [SignedTransaction], plan: SigningPlan, engine: any TradeEngine) async {
        // A epoca dos avisos antes de tudo: um apagar tudo durante o envio nao acompanha a ordem (decima primeira
        // passada), e a leitura, que espera o ator, fica antes da trava, e nao entre ela e o envio (decima segunda).
        let noticeEpoch = await LimitOrderWatch.shared.currentEpoch()
        // Travou entre assinar e enviar: nada sai (ver o envio). Destravado, o dono envia de novo.
        guard session.phase == .unlocked else {
            error = WalletError.locked.errorDescription
            stage = unsureSigned == nil ? .review : .unsure
            return
        }
        // A carteira com passphrase fica fora dos avisos de ordem, decidido aqui, antes de enviar, pela carteira do
        // plano: travado durante o envio, a carteira escolhida vira nil, e `nil != true` acompanhava a ordem dela
        // (sexta passada da auditoria de 03/11/2026). Sem a carteira, fica de fora.
        // A fria (so na sessao) fica fora dos avisos, como a carteira com passphrase.
        let orderNotices = session.metadata.wallets.first(where: { $0.id == plan.walletID })?.silentWallet == false
        if let wallet = session.selectedWallet, let account = wallet.account(item.chain) {
            // A troca imediata na Ethereum sai pela rota privada (protecao de MEV), e a poda espera mais por ela. A
            // "em partes" e da CoW: a autorizacao e o embrulho dela saem pela publica.
            var swapOnEthereum = false
            if case .swap(let request, _) = kind { swapOnEthereum = item.chain.evmChainID == 1 && !request.inParts }
            NonceQueue.record(session, wallet: wallet.id, chain: item.chain, address: account.address, plan: plan, signed: signed,
                              sells: soldAsset?.id, privately: swapOnEthereum)
        }
        stage = .sending
        do {
            if !isCancel { VoiceGate.shared.noteSendTransmitted(session: session) }
            // A marca de que esta carteira usou a 1inch nesta rede, logo antes de a ordem sair para ela: dali em diante a lista
            // de ordens pergunta a 1inch por esta conta (pentest de 29/11/2026).
            let session = self.session, walletID = plan.walletID, chain = plan.chain
            let submission = try await engine.submit(signed, plan: plan, beforeOneInch: {
                await MainActor.run { session.whenUnlocked { $0.noteOneInchUsed(wallet: walletID, chain: chain) } }
            })
            ids = submission.ids
            doneNote = submission.note
            unsureSigned = nil
            // Saiu: o que fica anotado vale mesmo que o app tenha travado durante o envio.
            switch kind {
            case .swap(let request, _): session.whenUnlocked { TradedAssets.remember([request.sell, request.buy], session: $0, wallet: plan.walletID) }
            case .limit(let request): session.whenUnlocked { TradedAssets.remember([request.sell, request.buy], session: $0, wallet: plan.walletID) }
            // O cancelamento saiu: a ordem sai da lista ate a rede responder. Os avisos de executada e de
            // vencimento so saem com o cancelamento na cadeia confirmado (`settleCancellations`, ou a ordem
            // que some da lista); falhou, a ordem volta.
            case .cancel(let order, let via):
                OpenOrdersBook.shared.markCancelling(order.id, transaction: via == .onchain ? ids.last : nil, chain: order.chain)
            }
            if case .limit(let request) = kind, let orderID = ids.first {
                let old = item.replacesRenewal, renew = item.renewLimit
                let walletID = plan.walletID, sentIDs = ids
                session.whenUnlocked { session in
                    // Depois de um apagar tudo, o destravar seguinte e o de outra carteira: a renovacao da ordem antiga,
                    // cujo UID traz o endereco antigo, nao entra nela (decima segunda passada da auditoria de 03/11/2026).
                    guard session.metadata.wallets.contains(where: { $0.id == walletID }) else { return }
                    if let old { LimitRenewalCenter.shared.forget(old, session: session) }
                    // O livro e o prazo saem da ordem enviada: so na CoW, so na 1inch ou nas duas (29/11/2026).
                    if renew { LimitRenewalCenter.shared.register(ids: sentIDs, plan: plan, request: request, session: session, notify: orderNotices) }
                }
                // Avisos de 24 horas antes de vencer e de executada: pede a permissao de
                // notificacao aqui, com a ordem na tela, se ainda nao pediu. A carteira com
                // passphrase fica de fora: o UID traz o endereco, e o arquivo dos avisos abre
                // com o iPhone bloqueado (revisao da auditoria 4, C7-03).
                if orderNotices, CoWProtocol.supports(request.chain),
                   let uid = Hex.decode(orderID), let validTo = CoWProtocol.validTo(ofUID: uid) {
                    let chainID = request.chain.id
                    Task {
                        _ = await PriceAlertCenter.requestPermission()
                        await LimitOrderWatch.shared.track(id: orderID, chainID: chainID, expiresAt: Date(timeIntervalSince1970: TimeInterval(validTo)),
                                                           epoch: noticeEpoch)
                    }
                }
            }
            // Edicao: o cancelamento saiu; a etapa 2 monta a ordem nova na mesma tela, depois de ele
            // confirmar na rede (o pedido a CoW fora da cadeia nao tem transacao para esperar).
            if item.cancelFirst != nil, !cancelled, case .cancel(let order, let via) = kind {
                OpenOrdersBook.shared.markCancelling(order.id)
                if via == .onchain, let transaction = ids.last {
                    stage = .waitingCancel
                    switch await CancellationWait.untilConfirmed(transaction, chain: item.chain) {
                    case .confirmed: break
                    case .failed(let reason):
                        // A transacao do cancelamento falhou: a ordem antiga continua aberta, e nada novo e montado.
                        OpenOrdersBook.shared.unmarkCancelling(order.id)
                        refusedReason = reason
                        refusedNotes = []
                        refusedOrder = nil
                        stage = .refused
                        return
                    case .timedOut:
                        // Sem confirmar no prazo: o reenvio dos mesmos bytes, como em qualquer envio incerto. A
                        // tela segue acompanhando o cancelamento, e a etapa 2 continua sozinha quando ele
                        // confirmar (terceira passada da auditoria de 03/11/2026).
                        unsureSigned = signed
                        unsureDetail = nil
                        stage = .unsure
                        Task {
                            guard case .confirmed = await CancellationWait.untilConfirmed(transaction, chain: item.chain),
                                  stage == .unsure, !cancelled else { return }
                            await continueEdit(after: order)
                        }
                        return
                    }
                }
                await continueEdit(after: order)
                return
            }
            stage = .done
            portfolio.show(session.selectedWallet, session: session, force: true)
        } catch let refusal as TradeRefusedForSure {
            // A CoW diz que recusou, com o motivo: enviar de novo nao muda nada. O que entrou na rede
            // antes e a ordem assinada ficam na tela, e a ordem continua acompanhada.
            ids = []
            unsureSigned = nil
            refusedReason = refusal.reason
            // So o cancelamento na cadeia foi esperado ate confirmar: o pedido a CoW fora dela nao tem como.
            // O pedido fora dela foi aceito pela CoW, sem confirmacao na cadeia: a nota diz isso, e onde conferir
            // (decima primeira passada).
            refusedNotes = refusal.notes + (!cancelled || item.cancelFirst == nil ? [] : item.cancelFirst?.via == .onchain
                ? [String(localized: "A ordem anterior já tinha sido cancelada.")]
                : [String(localized: "O pedido de cancelamento da ordem anterior foi aceito pela CoW. Confira em Ordens abertas.")])
            refusedOrder = refusal.signedOrder
            if let order = refusal.signedOrder { watchRefused(order, walletID: plan.walletID, notices: orderNotices, epoch: noticeEpoch) }
            // Os ativos ficam lembrados: a ordem guardada mostra nome e casas mesmo depois de sair do saldo.
            if case .limit(let request) = kind { session.whenUnlocked { TradedAssets.remember([request.sell, request.buy], session: $0, wallet: plan.walletID) } }
            stage = .refused
        } catch let uncertain as TradeSubmissionUncertain {
            // A ordem assinada saiu para a CoW sem resposta certa: o mesmo incerto, mais o que ja entrou
            // na rede, o acompanhamento e o cancelamento na cadeia (segunda passada da auditoria de 03/11/2026).
            ids = signed.map(\.id)
            unsureSigned = signed
            unsureDetail = uncertain.detail
            refusedNotes = uncertain.notes
            refusedOrder = uncertain.signedOrder
            watchRefused(uncertain.signedOrder, walletID: plan.walletID, notices: orderNotices, epoch: noticeEpoch)
            if case .limit(let request) = kind { session.whenUnlocked { TradedAssets.remember([request.sell, request.buy], session: $0, wallet: plan.walletID) } }
            stage = .unsure
        } catch {
            ids = signed.map(\.id)
            unsureSigned = signed
            unsureDetail = (error as? LocalizedError)?.errorDescription
            stage = .unsure
        }
    }

    /// Edicao: o cancelamento da ordem antiga confirmou (ou foi o pedido a CoW, que nao tem transacao);
    /// a etapa 2 monta a ordem nova na mesma tela.
    private func continueEdit(after order: OpenOrder) async {
        Task { await LimitOrderWatch.shared.forget(order.id) }
        cancelled = true
        plan = nil
        ids = []
        unsureSigned = nil
        portfolio.show(session.selectedWallet, session: session, force: true)
        await makePlan()
    }

    /// A recusa da CoW: o titulo diz que e a palavra dela, o texto, o motivo exato, e as notas, o que
    /// ja entrou na rede. Com a ordem assinada, o cancelamento na cadeia.
    private var refused: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            Image(systemName: "xmark.circle").font(.system(size: 44)).foregroundStyle(Palette.down)
            Text(text(swap: String(localized: "A CoW diz que recusou a ordem"), limit: String(localized: "A CoW diz que recusou a ordem"),
                      cancel: String(localized: "O cancelamento não saiu. A ordem continua aberta.")))
                .typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
                .fixedSize(horizontal: false, vertical: true)
            if let refusedReason {
                Text(refusedReason).typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(refusedNotes, id: \.self) { note in
                Text(note).typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.sm)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if let refusedOrder {
                SecondaryButton(title: String(localized: "Cancelar ordem limite na cadeia")) {
                    cancellingRefused = Item(kind: .cancel(refusedOrder, .onchain), chain: refusedOrder.chain, fiat: nil)
                }
                .padding(.bottom, Space.sm)
            }
            PrimaryButton(title: String(localized: "Voltar")) { onClose(cancelled) }
                .padding(.bottom, Space.xs)
        }
    }

    /// A ordem assinada que a CoW diz ter recusado segue nos avisos de executada e de vencimento,
    /// como uma ordem criada (fora a carteira com passphrase, como no envio).
    private func watchRefused(_ order: OpenOrder, walletID: UUID, notices: Bool, epoch: Int) {
        // Guardada ate vencer: aparece em Ordens abertas com o cancelamento na cadeia, tambem depois de
        // fechar esta tela, ate a cadeia dizer que terminou (segunda passada da auditoria de 03/11/2026).
        if let record = SignedOrderRecord(order, walletID: walletID) {
            session.whenUnlocked { session in
                // A carteira removida enquanto travado nao ganha a ordem de volta.
                guard session.metadata.wallets.contains(where: { $0.id == walletID }) else { return }
                session.metadata.signedOrders = SignedOrders.adding(record, to: session.metadata.signedOrders)
                try? session.persist()
            }
        }
        guard notices, CoWProtocol.supports(order.chain),
              let uid = Hex.decode(order.id), let validTo = CoWProtocol.validTo(ofUID: uid) else { return }
        let id = order.id, chainID = order.chain.id
        Task {
            _ = await PriceAlertCenter.requestPermission()
            await LimitOrderWatch.shared.track(id: id, chainID: chainID, expiresAt: Date(timeIntervalSince1970: TimeInterval(validTo)), epoch: epoch)
        }
    }

    private var unsure: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            Image(systemName: "questionmark.circle").font(.system(size: 44)).foregroundStyle(Palette.caution)
            Text(text(swap: String(localized: "Não deu para confirmar a troca"), limit: String(localized: "Não deu para confirmar a ordem"),
                      cancel: String(localized: "Não deu para confirmar o cancelamento")))
                .typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
            Text("A resposta não veio com certeza, e o que foi assinado pode já estar a caminho. Não monte de novo: enviar de novo usa os mesmos dados e não paga duas vezes. Confira na Atividade antes de qualquer outra operação.")
                .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs)
                .fixedSize(horizontal: false, vertical: true)
            if let unsureDetail {
                Text(unsureDetail).typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // A ordem que pode estar com a CoW: o que ja entrou na rede e o cancelamento na cadeia.
            if stage == .unsure, refusedOrder != nil {
                ForEach(refusedNotes, id: \.self) { note in
                    Text(note).typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.sm)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if let refusedOrder {
                SecondaryButton(title: String(localized: "Cancelar ordem limite na cadeia")) {
                    cancellingRefused = Item(kind: .cancel(refusedOrder, .onchain), chain: refusedOrder.chain, fiat: nil)
                }
                .padding(.bottom, Space.sm)
            }
            if !isLimit, !isOffchainCancel, let last = ids.last, let url = item.chain.explorerURL(tx: last) {
                Link(destination: url) {
                    Text("Procurar no \(item.chain.explorerName)").typeStyle(.action)
                        .frame(maxWidth: .infinity).frame(height: Height.secondary)
                }
                .buttonStyle(SecondaryStyle())
            }
            PrimaryButton(title: String(localized: "Enviar de novo")) {
                guard let signed = unsureSigned, let plan, let engine else { return }
                Task { await transmit(signed, plan: plan, engine: engine) }
            }
            .padding(.top, Space.sm)
            TertiaryButton(title: String(localized: "Fechar e acompanhar na Atividade")) { onClose(true) }.frame(maxWidth: .infinity)
                .padding(.bottom, Space.xs)
        }
    }
}

/// A leitura do contrato do token comprado fora da lista, na revisao da troca: o mesmo cartao do detalhe
/// do token (`ContractReading`, igual no Android), lido de novo a cada revisao. Com risco alto, a caixa
/// de aceite entra no proprio cartao, presa ao veredito que ela aceita; cautela nao pede nada; erro de
/// leitura nao bloqueia.
struct TradeContractReading: View {
    let buy: Asset
    let purchase: BigUInt?
    @Binding var card: ContractReadingCard?
    @Binding var accepted: Bool
    /// So a conferencia visual de depuracao: um cartao fixo, sem ler a rede.
    var fixed: ContractReadingCard? = nil

    var body: some View {
        ContractReadingSection(asset: buy, purchase: purchase, onCard: { new in
            // Leitura nova ou sem risco alto: o aceite de antes nao vale para ela.
            if new.phase == .reading || new.riskConsent == nil { accepted = false }
            card = new
        }, fixed: fixed) { shown in
            if let consent = shown.riskConsent {
                ConsentCheckbox(checked: $accepted, text: consent, surface: Palette.rail, radius: Radius.track, inset: Space.sm)
                    .padding(.top, Space.base)
                    .accessibilityIdentifier("aceite-risco-alto")
            }
        }
    }

    /// A confirmacao espera a leitura (o prazo dela e de 20 s).
    static func waits(_ card: ContractReadingCard?) -> Bool { card == nil || card?.phase == .reading }
    /// Com risco alto, a confirmacao so com o aceite marcado.
    static func blocks(_ card: ContractReadingCard?, accepted: Bool) -> Bool { card?.riskConsent != nil && !accepted }
}

extension AppSession {
    /// A troca e a ordem limite fechadas numa conta que nao recebe a compra (outra chave no controle, nesta carteira ou no
    /// mesmo endereco de outra) ou ainda sem a conferencia nesta rede. Na carteira gravada agora. A revisao
    /// (`TradeReviewFlow.closedReason`) e o "Assinar tudo na Cold" (`ColdToSignRun`) usam a mesma regra.
    func tradeClosedReason(walletID: UUID, chain: Chain) -> String? {
        guard let wallet = metadata.wallets.first(where: { $0.id == walletID }) else { return nil }
        if !wallet.receives(on: chain) || markedElsewhere(wallet, on: chain) != nil {
            return String(localized: "A troca fica fechada nesta conta: o que você comprar chegaria nela, e quem controla a outra chave leva.")
        }
        return wallet.controlChecked(on: chain) ? nil : String(localized: "Esta conta ainda não foi conferida nesta rede. Tente de novo em instantes.")
    }
}
