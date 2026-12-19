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
        // Decisao do dono (17/12/2026): nenhuma tela reduz nem retira uma autorizacao; a revisao da retirada saiu (auditoria 3).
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
        /// "Criar de novo" de uma troca que nao foi renovada (build 27, 17/12/2026): a linha do cartao (`DroppedReplacement.id`),
        /// que sai quando esta ordem sai.
        var recreatesDropped: String? = nil
        /// Editando uma ordem aberta (pedido do dono, 17/10/2026): etapa 1, cancelar esta;
        /// etapa 2, a ordem nova de `kind`.
        var cancelFirst: Replacement? = nil
        /// Retomando uma edicao ou renovacao que morreu na espera (M4, 08/12/2026): o registro com o cancelamento ja enviado.
        /// A revisao abre na etapa 2, com as referencias do cancelamento vindas dele, e refaz todas as conferencias.
        var resumeFrom: LimitRenewal? = nil
        /// "Renovar todas", fase A (M4, 08/12/2026): esta revisao so cancela e grava o registro; as novas vem todas depois de
        /// uma espera so, pela pergunta "Criar a ordem nova agora?" (fase B).
        var renewPhaseA = false
        /// "Renovar todas" com a 1inch escolhida e esta ordem fora dela: a revisao diz que vai so para a CoW.
        var venueNote: String? = nil
        /// Pentest de 15/12/2026, F3: a retomada de um registro de antes da A3 (a ordem nova sai na CoW separada da 1inch que fica
        /// aberta, `RenewBatchDriver.unpairs`): o aviso antes de assinar e a marca de "as duas podem executar", obrigatoria.
        var pairNote: String? = nil
        var pairAcknowledgement: String? = nil
    }

    /// A ordem que a edicao substitui, e o jeito de cancelar.
    struct Replacement: Sendable {
        let order: OpenOrder
        let via: OpenOrder.Cancellation
    }

    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    @Environment(Portfolio.self) private var portfolio
    @Environment(\.scenePhase) private var scenePhase
    let item: Item
    let onClose: (_ completed: Bool) -> Void
    /// A troca ou a ordem que nao foi montada: o erro volta para a tela da troca, no lugar
    /// desta tela so com o erro e o tentar de novo (pedido do dono, 17/10/2026).
    var onPlanFailed: ((String) -> Void)? = nil
    /// A ordem limite vendendo a nativa que o plano recusou por falta dela, com os numeros do planejador: a tela da troca desce
    /// o "Max" (`LimitNativeShortfall`). Sem ela, a recusa vai por `onPlanFailed`, como sempre.
    var onNativeShortfall: ((LimitNativeShortfall) -> Void)? = nil
    #if DEBUG
    /// `-tela carregando` e `-tela enviando`: a tela parada numa etapa, sem rede.
    var debugStage: Stage?
    /// `-tela edicao-fria` e `-tela etapa2-conferindo` (auditoria 6 de 18/12/2026): a revisao com um plano de exemplo montado pelo
    /// planejador de verdade, sem rede, na etapa 1 ou 2 da edicao, e com a conferencia das tentativas anteriores rodando.
    struct DebugReview {
        var plan: SigningPlan
        var cancelled = false
        var checking = false
    }
    var debugReview: DebugReview?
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
    /// A3 (caca de bugs de 09/12/2026): o titulo da tela de recusa quando quem parou foi o proprio app, e nao a CoW (a etapa 2
    /// da edicao com o preco abaixo da metade do mercado). nil: o titulo da recusa do livro.
    @State private var refusedTitle: String?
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
    /// Pentest de 15/12/2026, N1: a hora do registro da troca que ESTA tela gravou (o "Enviar de novo" grava de novo o mesmo).
    @State private var savedReplacementAt: Date?
    /// Auditoria de 18/12/2026, F1: esta tela ja anotou uma tentativa da etapa 2 no registro. Dali em diante as tentativas
    /// gravadas incluem a dela, e a defesa da retomada (as tentativas anteriores, `earlierAttempts`) ja foi feita.
    @State private var ownAttemptNoted = false
    /// Auditoria 6 de 18/12/2026, I3: a conferencia das tentativas anteriores rodando (antes de assinar): "conferindo" na tela e o
    /// botao parado.
    @State private var checkingEarlier = false
    /// I3: a tentativa gravada (`LimitReplacements.absenceKey`, "" sem registro) que a conferencia achou ausente nesta tela. O
    /// envio so sai com o registro ainda nela (`transmit`): sem a conferencia feita, ou com outra tentativa anotada depois, nada sai.
    @State private var earlierChecked: String?
    /// A assinatura pela Escalibur Cold em andamento (carteira fria): os toques e a leitura da volta, por cima da revisao.
    @State private var coldSign: ColdSignModel?
    /// A leitura do contrato do token comprado fora da lista, refeita a cada revisao, e o aceite do risco alto.
    @State private var contractCard: ContractReadingCard?
    @State private var riskAccepted = false
    /// O aceite que o plano pede (`PlanReview.acknowledgement`: a ordem nas duas pode vender o dobro). Vale para este plano so.
    @State private var acknowledged = false
    /// Renovando: o cancelamento da 1inch antiga esta num bloco ainda nao definitivo, e a tela espera (revisao de 07/12/2026).
    @State private var waitingFinal = false
    /// O cancelamento da 1inch que esta tela enviou (etapa 1), com a base: a etapa 2 confere a prova por ele mesmo que a
    /// gravacao tenha sido recusada.
    @State private var oneInchCancelSent: [OneInchCancelReference] = []
    /// Editando ou renovando: o cancelamento da CoW que esta tela enviou (etapa 1), com a base: a etapa 2 so monta a ordem
    /// nova com a prova de que a antiga nao executou antes dele (pentest final de 07/12/2026, o mesmo do Android).
    @State private var cowCancelSent: [CoWCancelReference] = []
    /// A etapa 2 espera o bloco do cancelamento da CoW ficar definitivo.
    @State private var waitingCoWFinal = false
    /// Notas da conferencia da 1inch (a prova lida e nao gravada), para a tela de concluida.
    @State private var proofNotes: [String] = []
    /// Editando: o cancelamento da ordem antiga ja saiu deste aparelho. Dali ate a ordem nova sair, a espera nao morre
    /// calada: a tela fica acesa enquanto espera, fechar pede confirmacao, e sair do app ou travar agenda um aviso local.
    @State private var cancelSent = false
    /// A revisao esta conferindo se a transacao anterior da conta ja confirmou (`queueHeld`).
    @State private var checkingQueue = false
    @State private var askingToLeave = false
    /// C2 (M3): a etapa 2 da edicao parada num preco abaixo do mercado de agora (sem ser a metade): o texto com a porcentagem e
    /// a ordem antiga, ate o dono decidir. `belowAccepted`: o "Criar mesmo assim" desta revisao.
    @State private var belowMarket: (text: String, order: OpenOrder)?
    @State private var belowAccepted = false
    /// O passo do envio da ordem limite (`LimitSubmitProgress`, 09/12/2026): o titulo e a contagem da tela de envio.
    @State private var sendProgress: LimitSubmitProgress?
    /// O "Cancelar" da tela de envio da ordem limite (`LimitSubmitStop`, 09/12/2026): o pedido deste envio (nil fora da
    /// ordem limite nova, no reenvio e na etapa 2 da edicao ou renovacao) e se o motor ja aceitou.
    @State private var sendStop: LimitSubmitStop?
    @State private var stopAccepted = false
    /// Item 5 (09/12/2026): a assinatura em curso (a voz, a passphrase, o Face ID): o plano nao e renovado no meio dela.
    @State private var confirming = false
    /// O conteudo da revisao: muda so quando o plano renovado antes de vencer traz outra revisao, e entao a leitura do contrato
    /// comeca de novo, como numa remontagem. O renovado com a mesma revisao nao muda isto, e os aceites ficam.
    @State private var reviewEpoch = 0
    /// Auditoria de 19/12/2026, M2 (como o Android, `ordemIgualAberta`): quando foi criada a ordem aberta igual a esta ordem
    /// limite nova, pela lista lida depois de montar; a marca de que o dono quer outra igual mesmo assim; e a lista que nao
    /// respondeu a tempo (a revisao diz que nao deu para conferir, em vez de calar).
    @State private var equalOpen: LimitEqualOrder.Match?
    @State private var acceptEqual = false
    @State private var equalUnchecked = false
    /// Quanto depois de montado o plano da ordem limite e renovado em silencio (o prazo dele e `SigningPlan.lifetime`, 60 s).
    static let quietRefreshAfter: TimeInterval = SigningPlan.lifetime - 10

    /// A edicao esta no meio: a antiga foi cancelada e a nova ainda nao saiu.
    private var editPending: Bool {
        item.cancelFirst != nil && cancelSent && !(cancelled && [.done, .unsure, .refused].contains(stage))
    }

    /// Esperando a rede (o cancelamento confirmar, ou ficar definitivo): a tela nao apaga sozinha, porque o app suspenso
    /// para de esperar. O bloqueio do app continua o mesmo: so o descanso de tela do iPhone e adiado, e so nesta espera.
    /// O envio tambem (14/12/2026): a espera da confirmacao antes da ordem pode levar minutos, e a tela apagada no meio
    /// deixava o app suspenso com a ordem a meio caminho.
    private var keepsAwake: Bool { stage == .sending || stage == .waitingCancel || waitingFinal || waitingCoWFinal }

    /// A carteira deste plano recebe avisos de ordem (a com passphrase fica de fora, como nos outros avisos).
    private var remindable: Bool { session.selectedWallet?.silentWallet == false }

    /// H4: a antiga desta edicao ou retomada (a que a pergunta da raiz nao oferece enquanto esta tela esta aberta).
    private var heldOldOrderID: String? {
        guard item.cancelFirst != nil || item.resumeFrom != nil else { return nil }
        return item.cancelFirst?.order.id ?? item.resumeFrom?.replacement?.oldOrderID
    }

    /// Bug hunt M8 (17/12/2026): fechar a etapa 2 sem criar. O registro da troca fica (o cartao e a pergunta), `postpone` o adia
    /// nesta abertura, e o aviso "Falta criar a ordem nova" e marcado para quando o cancelamento estiver definitivo, so na
    /// carteira que recebe avisos (o modo calculadora e barrado no proprio aviso).
    private func leaveWithoutNewOrder(postpone: Bool) {
        if postpone, let old = heldOldOrderID?.lowercased(),
           let record = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: session.selectedWallet?.id ?? UUID())
            .first(where: { $0.replacement?.oldOrderID.lowercased() == old }) {
            LimitRenewalCenter.shared.postponedReplacements.insert(record.orderID)
        }
        if cancelSent, remindable {
            let wait = signsOnCold ? OneInchFinality.finalWaitMinutes(item.chain).high : OneInchFinality.waitMinutes(item.chain).high
            LimitRenewalCenter.scheduleEditReminder(afterMinutes: cancelled || stage == .waitingCancel ? wait : 1)
        }
        cancelSent = false
    }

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
                                                sellPrice: portfolio.firmPrice(of: sold.asset), nativePrice: portfolio.firmPrice(of: .native(item.chain)))
    }
    private var isLimit: Bool { if case .limit = kind { return true }; return false }
    /// A troca imediata (nem a ordem limite, nem o cancelamento): a unica que grava o registro dos envios sem resposta fora da
    /// EVM (`UnsureSends.swap`) e espera por ele.
    private var isSwap: Bool { if case .swap = kind { return true }; return false }

    /// O X da barra: fecha como "Concluir" (o formulario volta limpo) depois de algo ter saido. Tudo o que ficou sem resposta
    /// tambem (a troca, a ordem limite, o cancelamento), como o "Fechar e acompanhar na Atividade" e o "Fechar" do Android (caca
    /// de bugs de 19/12/2026; a ordem limite pela auditoria de 19/12/2026, M2): antes o X deixava o valor, a cotacao e os aceites
    /// no formulario, e o dono montava e assinava outra por cima da primeira.
    nonisolated static func closeCompletes(stage: Stage, cancelled: Bool) -> Bool {
        stage == .done || stage == .unsure || cancelled
    }
    /// Cancelar uma ordem: nada e vendido nem recebido.
    private var isCancel: Bool {
        switch kind {
        case .cancel: return true
        case .swap, .limit: return false
        }
    }

    /// Os textos de cada etapa, por tipo: troca, ordem limite ou cancelamento.
    private func text(swap: String, limit: String, cancel: String) -> String {
        switch kind {
        case .swap: return swap
        case .limit: return limit
        case .cancel: return cancel
        }
    }

    /// Os avisos de preco na faixa vermelha: abaixo do preco de mercado acima de 15%, e o impacto no preco a partir de 15%
    /// (09/12/2026).
    private static func isSevereGap(_ warning: PlanReview.Warning) -> Bool {
        switch warning {
        case .belowMarket(let bps, _): return TradeMarketGap.band(bps) == .severe
        case .highPriceImpact(let percent, _): return TradeImpactGap.isSevere(percent: percent)
        default: return false
        }
    }

    /// O texto de cada aviso do plano. O de abaixo do preco de mercado (B6, revisao final de 08/12/2026) e o do impacto a partir
    /// de 15% (09/12/2026) repetem os do formulario: a porcentagem e, na faixa vermelha, a perda na moeda do dono (sem preco, em
    /// unidades do token comprado).
    private func warningText(_ warning: PlanReview.Warning, plan: SigningPlan) -> String {
        if case .belowMarket(let bps, let loss?) = warning, let lost = lossText(loss) {
            let percent = TradeText.feePercent(UInt32(max(0, bps)))
            return String(localized: "Esta cotação está \(percent) abaixo do preço de mercado. Você recebe cerca de \(lost) a menos.")
        }
        if case .highPriceImpact(let percent, let loss?) = warning, TradeImpactGap.isSevere(percent: percent), let lost = lossText(loss) {
            let shown = TradeText.feePercent(UInt32(clamping: max(0, TradeImpactGap.bps(percent: percent) ?? 0)))
            return String(localized: "Esta troca perde \(shown) para o impacto no preço. Você recebe cerca de \(lost) a menos.")
        }
        return PlanWarningText.text(warning, chain: plan.chain)
    }

    /// A perda de um aviso vermelho, na moeda do dono pelo preco do comprado; sem preco, em unidades do token. nil sem o
    /// ativo comprado.
    private func lossText(_ loss: BigUInt) -> String? {
        guard let buy = assets.buy else { return nil }
        if let price = buy.coingeckoID.flatMap({ portfolio.quotes[$0]?.price }) {
            return Fmt.fiat(Fmt.double(loss, decimals: buy.decimals) * price, session.currency)
        }
        return TradeText.tokenAmount(loss, decimals: buy.decimals, symbol: buy.symbol)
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
                // Transmitindo, nao fecha. Bug hunt L6 (17/12/2026): esperando o cancelamento da edicao confirmar (ate 5 min), fecha
                // com a mesma pergunta: a troca fica no cartao da lista de ordens e o aviso fica marcado.
                if stage != .sending {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            // A antiga ja foi cancelada e a nova ainda nao saiu: fechar agora deixa o dono sem ordem no mercado.
                            if editPending, stage == .planning || stage == .review || stage == .waitingCancel { askingToLeave = true } else {
                                onClose(Self.closeCompletes(stage: stage, cancelled: cancelled))
                            }
                        } label: {
                            Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                        }
                        .accessibilityLabel("Fechar")
                    }
                }
            }
        }
        .interactiveDismissDisabled()
        .whiteAlert("A ordem nova ainda não foi criada", isPresented: $askingToLeave) {
            Button("Continuar esperando", role: .cancel) {}
            Button("Fechar mesmo assim", role: .destructive) {
                // Bug hunt M8 (17/12/2026): a troca continua gravada (o cartao da lista de ordens) e a pergunta volta na proxima
                // abertura; o aviso "Falta criar a ordem nova" fica marcado, e nao cancelado, enquanto a nova nao existe. L6: saindo
                // da espera do cancelamento, a pergunta vem quando ele for provado (sem adiar).
                leaveWithoutNewOrder(postpone: stage != .waitingCancel)
                onClose(cancelled)
            }
        } message: {
            Text("O cancelamento da ordem antiga já foi enviado. Se fechar agora, a nova não é criada nesta tela: a ordem fica no cartão da lista de ordens, e o app pergunta de novo.")
        }
        // C2: a ordem nova abaixo do mercado de agora, na etapa 2 da mesma sessao: so com o aceite explicito, como na retomada.
        // "Agora nao" fecha sem criar; o registro fica, e a pergunta volta na proxima abertura (com o mesmo aceite).
        .alert(LimitReplacements.readyQuestion, isPresented: Binding(get: { belowMarket != nil }, set: { _ in })) {
            Button(String(localized: "Criar mesmo assim")) {
                guard let order = belowMarket?.order else { return }
                belowMarket = nil
                belowAccepted = true
                Task { await continueEdit(after: order) }
            }
            Button(String(localized: "Agora não"), role: .cancel) {
                belowMarket = nil
                // M8: o registro fica, adiado nesta abertura, e o aviso fica marcado (a ordem nova ainda falta).
                leaveWithoutNewOrder(postpone: true)
                onClose(true)
            }
        } message: {
            Text(belowMarket?.text ?? "")
        }
        .onChange(of: keepsAwake, initial: true) { _, awake in UIApplication.shared.isIdleTimerDisabled = awake }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        // Auditoria do iOS de 17/12/2026, H4: a etapa 2 desta ordem esta nesta tela; a pergunta da raiz espera ela fechar.
        .onAppear { if let old = heldOldOrderID { LimitRenewalCenter.shared.holdOnScreen(old) } }
        .onDisappear { if let old = heldOldOrderID { LimitRenewalCenter.shared.releaseFromScreen(old) } }
        // Saiu do app no meio da edicao: suspenso, o app para de esperar. Um aviso local chama o dono de volta no tempo
        // que a rede leva; voltou, o aviso sai.
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                if editPending, remindable {
                    // Auditoria do iOS de 17/12/2026, L5: a Escalibur Cold espera o bloco definitivo (`finalWaitMinutes`); o aviso de 2
                    // minutos diria cedo demais que ja da para criar.
                    let wait = signsOnCold ? OneInchFinality.finalWaitMinutes(item.chain).high : OneInchFinality.waitMinutes(item.chain).high
                    LimitRenewalCenter.scheduleEditReminder(afterMinutes: cancelled || stage == .waitingCancel ? wait : 1)
                }
            // Bug hunt M11 (17/12/2026): de volta ao app, o aviso so sai sem nenhuma troca pendente (de qualquer revisao ou do lote).
            case .active:
                if LimitReplacements.pendingAny(session.metadata.limitRenewals ?? []).isEmpty { LimitRenewalCenter.cancelEditReminder() }
            default: break
            }
        }
        // O app travou no meio da edicao: esta tela sai, e a espera com ela. O aviso diz que a ordem nova nao foi criada.
        .onReceive(NotificationCenter.default.publisher(for: AppSession.didLock)) { _ in
            if editPending, remindable { LimitRenewalCenter.scheduleEditReminder(afterMinutes: 0) }
        }
        .fullScreenCover(item: $coldSign) { sign in ColdSignFlow(model: sign) }
        // A folha "Remover contrato desta conta" do aviso de delegacao fica aqui, e nao no botao que some com a marca (A5).
        .removeDelegationHost()
        // O cancelamento na cadeia da ordem que a CoW diz ter recusado: a mesma revisao das ordens abertas.
        .fullScreenCover(item: $cancellingRefused) { cancel in
            TradeReviewFlow(item: cancel, onClose: { done in
                cancellingRefused = nil
                // Da tela de concluida (a ordem nas duas com a parte da 1inch recusada ou incerta), a ordem nova foi criada.
                if done { onClose(stage == .done ? true : cancelled) }
            })
        }
        .task {
            #if DEBUG
            if let debugReview {
                plan = debugReview.plan
                cancelled = debugReview.cancelled
                cancelSent = debugReview.cancelled
                checkingEarlier = debugReview.checking
                stage = .review
                return
            }
            if let debugStage {
                stage = debugStage
                // `-tela enviando-confirmacao`: o passo da espera da confirmacao (2 de 3), com a nota de que pode levar minutos.
                if DebugDemo.screen == "enviando-confirmacao" { sendProgress = LimitSubmitProgress(step: .confirming, index: 2, total: 3) }
                return
            }
            #endif
            if let record = item.resumeFrom, let replacement = record.replacement {
                cancelled = true
                cancelSent = true
                if let reference = replacement.cowCancel { cowCancelSent = [reference] }
                if let reference = replacement.oneInchCancel { oneInchCancelSent = [reference] }
            }
            await countedInGap { await makePlan() }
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
                PrimaryButton(title: String(localized: "Tentar de novo")) { Task { await countedInGap { await makePlan() } } }
                    .padding(.bottom, Space.xs)
            } else {
                Spacer()
                SwapProcessingIndicator(sell: assets.sell, buy: assets.buy, cancelling: isCancel).frame(maxWidth: .infinity)
                // Com os minutos da rede, e o pedido de deixar o app aberto (revisao de 08/12/2026).
                Text(checkingQueue ? String(localized: "Conferindo se a transação anterior já confirmou.")
                     : waitingFinal || waitingCoWFinal ? CancellationWait.waitingText(chain: item.chain, strict: signsOnCold)
                     : text(swap: String(localized: "Recotando e simulando a troca antes de mostrar."), limit: String(localized: "Montando a ordem e conferindo os dados da rede."),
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
                    // Editando ou renovando: a espera dita ANTES de o dono assinar o cancelamento (revisao de 08/12/2026).
                    if item.cancelFirst != nil, !cancelled, let wait = CancellationWait.notice(chains: [item.chain], strict: signsOnCold) {
                        Banner(kind: .caution, title: wait).padding(.top, Space.md)
                            .accessibilityIdentifier("edicao-aviso-espera")
                    }
                    // Auditoria 6 de 18/12/2026, L2: a troca da Escalibur Cold fica so nesta sessao do app (nada dela vai ao disco, por
                    // decisao do dono). Dito ANTES do cancelamento: travado antes da ordem nova, a antiga fica cancelada sem a nova.
                    if item.cancelFirst != nil, !cancelled, signsOnCold {
                        Banner(kind: .caution, title: Self.coldEditLockNote).padding(.top, Space.sm)
                            .accessibilityIdentifier("edicao-aviso-fria-travar")
                    }
                    PlanVerbatimPlate(review: plan.review, collapsible: true).padding(.top, Space.lg)
                    PlanDetailLines(review: plan.review, extra: [(String(localized: "De"), session.selectedWallet?.name ?? "")]
                        + (item.renewLimit ? [(String(localized: "Quando vencer"), String(localized: "O app avisa e pergunta se refaz, com o mesmo preço"))] : []))
                        .padding(.top, Space.lg)
                    // O veredito sobre o que se compra logo depois das linhas do plano. Os avisos do plano vem depois,
                    // todos, sem mudanca: a leitura so soma.
                    if readsContract, let buy = assets.buy {
                        TradeContractReading(buy: buy, purchase: purchase, card: $contractCard, accepted: $riskAccepted)
                            .id(reviewEpoch)
                            .padding(.top, Space.lg)
                            .padding(.bottom, Space.md)
                    }
                    // "Renovar todas" com a 1inch escolhida: esta ordem vai so para a CoW (revisao de 07/12/2026).
                    if isLimit, let venueNote = item.venueNote {
                        Banner(kind: .neutral, title: venueNote).padding(.top, Space.md)
                    }
                    // F3: a ordem nova separada da 1inch que fica aberta: as duas podem executar, dito antes de assinar.
                    if isLimit, cancelled, let pairNote = item.pairNote {
                        Banner(kind: .caution, title: pairNote).padding(.top, Space.md)
                            .accessibilityIdentifier("aviso-ordem-separada")
                    }
                    // A ordem nas duas: as duas podem executar, e o dono vende o dobro. Sem a marca, nada e assinado. F3: a ordem nova
                    // separada da 1inch que fica pede a mesma marca.
                    if let acknowledgement = requiredAcknowledgement {
                        ConsentCheckbox(checked: $acknowledged, text: acknowledgement, surface: Palette.rail, radius: Radius.track, inset: Space.sm)
                            .padding(.top, Space.md)
                            .accessibilityIdentifier("aceite-ordem-nas-duas")
                    }
                    // M2 (19/12/2026), como o Android: a ordem igual a uma aberta criada ha poucos minutos (a tentativa sem resposta
                    // que entrou no livro) e dita antes de assinar, e o dono marca que quer outra para seguir.
                    if isLimit, let equalOpen {
                        Banner(kind: .risk, title: Self.equalOpenText(equalOpen),
                               message: String(localized: "Confira em Ordens abertas. Criar de novo deixa duas ordens iguais, e as duas podem executar."))
                            .padding(.top, Space.md)
                            .accessibilityIdentifier("aviso-ordem-igual")
                        ConsentCheckbox(checked: $acceptEqual, text: String(localized: "Criar outra ordem igual mesmo assim"),
                                        surface: Palette.rail, radius: Radius.track, inset: Space.sm)
                            .padding(.top, Space.sm)
                            .accessibilityIdentifier("aceite-ordem-igual")
                    } else if isLimit, equalUnchecked {
                        Banner(kind: .neutral, title: String(localized: "Não deu para conferir se você já tem uma ordem igual aberta."))
                            .padding(.top, Space.md)
                    }
                    // Na ordem limite, o aviso das duas assinaturas sai (pedido do dono, 17/10/2026). c-219: o texto e o do que a rede
                    // assina (`TradeTransactionsNote`, o mesmo do Android): a autorizacao na EVM, a linha de confianca no XRP Ledger.
                    if !isLimit, plan.review.transactionCount > 1 {
                        Banner(kind: .neutral, title: TradeTransactionsNote.title(count: plan.review.transactionCount),
                               message: TradeTransactionsNote.message(plan.chain.family))
                            // Sem fundo nem contorno, so este cartao (pedido do dono, 19/12/2026): o icone, o titulo e o texto no
                            // fundo da tela, alinhados a coluna.
                            .flatStyle()
                            .padding(.top, Space.md)
                            .accessibilityIdentifier("aviso-varias-transacoes")
                    }
                    // Outra chave ou contrato no controle desta conta (auditoria 8, 14/11/2026), com o aviso. A troca e a ordem limite
                    // ficam fechadas: o que for comprado chegaria nesta conta (pedido do dono, 15/11/2026, a forma mais segura).
                    if let mark = session.selectedWallet?.foreignControl(on: plan.chain) {
                        Banner(kind: .failure, title: mark.message).padding(.top, Space.sm)
                        // Tirar o contrato, na rede em que ele foi visto (pedido do dono, 08/12/2026), como no Receber.
                        if let wallet = session.selectedWallet {
                            RemoveDelegationButton(wallet: wallet, chain: wallet.foreignControlOrigin(on: plan.chain) ?? plan.chain).padding(.top, Space.xs)
                        }
                    }
                    if let closed = closedReason(plan) {
                        Banner(kind: .failure, title: closed).padding(.top, Space.sm)
                    }
                    ForEach(Array(plan.review.warnings.filter(\.shownInReview).enumerated()), id: \.offset) { _, warning in
                        Banner(kind: Self.isSevereGap(warning) ? .failure : .caution, title: warningText(warning, plan: plan)).padding(.top, Space.sm)
                    }
                    // c-218: a troca ou o envio anterior desta conta sem resposta da rede, dito em cautela. Nao e aceite, nao desliga o
                    // botao e fica fora do plano (nao mexe na igualdade da revisao nem nos aceites); some quando o registro sai.
                    if isSwap, let wallet = session.selectedWallet, let account = wallet.account(item.chain) {
                        TimelineView(.periodic(from: .now, by: 20)) { context in
                            if let warning = UnsureSendLedger.warning(session, wallet: wallet.id, chain: item.chain, address: account.address,
                                                                      action: .swap, now: context.date) {
                                Banner(kind: .neutral, title: warning).flatStyle().padding(.top, Space.sm)
                                    .accessibilityIdentifier("troca-aviso-sem-resposta")
                            }
                            // c-220: na EVM, a transacao anterior deste aparelho que a rede ainda nao viu, ou que tira o mesmo ativo.
                            if let warning = NonceQueue.swapWarning(session, wallet: wallet.id, chain: item.chain, address: account.address,
                                                                    asset: soldAsset, usesNonce: plan.transactions.contains { $0 is EVMTransaction }) {
                                Banner(kind: .neutral, title: warning).flatStyle().padding(.top, Space.sm)
                                    .accessibilityIdentifier("troca-aviso-fila")
                            }
                        }
                    }
                }
                if signsOnCold { ColdSignerCard(trade: true).padding(.top, Space.lg) }
                if let error { Banner(kind: .failure, title: error).padding(.top, Space.md) }
            }
            .padding(.bottom, Space.lg)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                // I3 (auditoria 6 de 18/12/2026): a conferencia das tentativas anteriores antes de assinar, com o botao parado.
                if checkingEarlier {
                    Text(String(localized: "Conferindo na rede se uma tentativa anterior já criou a ordem nova."))
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                        .padding(.top, Space.sm)
                        .accessibilityIdentifier("conferindo-tentativa-anterior")
                }
                PrimaryButton(title: signsOnCold ? String(localized: "Continuar na Escalibur Cold")
                                : text(swap: String(localized: "Confirmar troca"), limit: String(localized: "Criar ordem limite"), cancel: String(localized: "Cancelar a ordem")),
                              enabled: (plan.map { closedReason($0) == nil } ?? true) && !contractBlocks && !acknowledgementBlocks && !equalBlocks && !checkingEarlier,
                              loading: (readsContract && TradeContractReading.waits(contractCard)) || checkingEarlier,
                              // Risco alto aceito: laca branca, nunca lima (tela com risco alto nao tem lima).
                              light: readsContract && contractCard?.riskConsent != nil) {
                    // A revisao que a tela mostra neste toque: o plano renovado em silencio com outra revisao nao e assinado.
                    let shown = plan?.review
                    Task { await confirm(shown: shown) }
                }
                    .padding(.top, Space.sm)
                    .padding(.bottom, Space.xs)
            }
            .background(Palette.void)
        }
        // Item 5: a ordem limite renova o plano pouco antes de ele vencer, com a revisao na tela.
        .task(id: plan?.id) { await refreshBeforeExpiry() }
    }

    private var sending: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Spacer()
            // Editando: a etapa da edicao fica em cima, como na revisao (e como no Android); o passo do envio e a contagem dele,
            // embaixo do titulo.
            if let stepLine {
                Text(stepLine).typeStyle(.note).fontWeight(.semibold).foregroundStyle(Palette.inkSoft)
                    .frame(maxWidth: .infinity).multilineTextAlignment(.center)
                    .accessibilityIdentifier("etapa-edicao-envio")
            }
            SwapProcessingIndicator(sell: assets.sell, buy: assets.buy, cancelling: isCancel).frame(maxWidth: .infinity)
            Text(isLimit ? sendProgress?.title ?? String(localized: "Enviando a ordem")
                 : text(swap: String(localized: "Enviando a troca"), limit: String(localized: "Enviando a ordem"), cancel: String(localized: "Enviando o cancelamento"))).typeStyle(.title).foregroundStyle(Palette.ink)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity).padding(.top, Space.lg)
                .accessibilityIdentifier("envio-passo")
            if isLimit, let count = sendProgress?.count {
                Text(count).typeStyle(.note).fontWeight(.semibold).foregroundStyle(Palette.inkSoft)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("envio-contagem")
            }
            // A espera da confirmacao tem a nota dela (`LimitSubmitProgress.note`, 14/12/2026: pode levar minutos).
            Text((isLimit ? sendProgress?.note : nil) ?? sendingNote).typeStyle(.body).foregroundStyle(Palette.inkSoft)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
            Spacer()
            // O "Cancelar": so nos passos de antes de a ordem ir a um livro (a autorizacao, o embrulho, a espera). O motor decide
            // num ponto so; o toque que chega depois dele nao tem efeito, e a tela mostra o resultado de verdade.
            if isLimit, let stop = sendStop, sendProgress?.cancellable == true, !stopAccepted {
                SecondaryButton(title: String(localized: "Cancelar")) {
                    if stop.request() { stopAccepted = true }
                }
                .accessibilityIdentifier("envio-cancelar")
                .padding(.bottom, Space.xs)
            }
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
                                   sell: assets.sell, buy: assets.buy, walletID: plan?.walletID)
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
            // A ordem nas duas cuja parte da 1inch foi recusada ou ficou incerta: ela ja foi assinada e vale no contrato da 1inch
            // ate o prazo. O cancelamento na rede dela, como na ordem so da 1inch recusada (o mesmo botao do Android).
            if isLimit, let refusedOrder {
                SecondaryButton(title: String(localized: "Cancelar ordem limite na cadeia")) {
                    cancellingRefused = Item(kind: .cancel(refusedOrder, .onchain), chain: refusedOrder.chain, fiat: nil)
                }
                .padding(.bottom, Space.sm)
            }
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

    /// Pergunta a rede pelas transacoes do plano ate todas confirmarem ou uma falhar (`TradeOutcome`, a mesma regra do
    /// Android), por ate 10 minutos. C9 (08/12/2026): a primeira leitura depois do primeiro bloco (12 s na Ethereum, 2 s nas
    /// outras), depois a cada 4 s, a troca antes; confirmada a troca, a autorizacao antes dela nem e lida.
    private func followSwap(_ transactions: [String]) async {
        guard let engine = SendEngines.engine(for: item.chain) else { return }
        var statuses: [String: TransferStatus] = [:]
        try? await Task.sleep(for: TradeOutcome.firstRead(item.chain))
        let deadline = ContinuousClock.now + .seconds(600)
        while ContinuousClock.now < deadline {
            if Task.isCancelled { return }
            // A lista do que falta e refeita a cada resposta (`TradeOutcome.readPass`, o mesmo do Android).
            let chain = item.chain
            // Auditoria de 17/12/2026, M3: so com a carteira da troca aberta e o app destravado, contada no intervalo da troca de
            // carteira; com outra aberta, esta passada nao pergunta nada (a tela volta a perguntar quando ela voltar).
            let before = statuses
            guard let read = await WalletSwitchGap.shared.polling(plan?.walletID, session: session, {
                await TradeOutcome.readPass(plan, ids: transactions, statuses: before) { await engine.status($0, chain: chain) }
            }) else {
                try? await Task.sleep(for: TradeOutcome.readEvery)
                continue
            }
            statuses = read
            let outcome = TradeOutcome.of(plan, ids: transactions, statuses: statuses)
            if outcome != .pending {
                swapOutcome = outcome
                portfolio.show(session.selectedWallet, session: session, force: true)
                return
            }
            try? await Task.sleep(for: TradeOutcome.readEvery)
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
        // So com uma transacao na rede antes da ordem (`LimitSendingNote`, o mesmo do Android): a ordem nas duas sem autorizacao
        // tem duas mensagens e nenhuma confirmacao a esperar.
        guard let plan, LimitSendingNote.waitsForConfirmation(plan) else {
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
        if item.renewPhaseA {
            return String(localized: "Cancelamento enviado. As ordens novas vêm depois que todos os cancelamentos confirmarem: a carteira pergunta uma por uma.")
        }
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

    /// A fila de nonces segura esta conta para o ativo vendido? Espera ate um minuto, conferindo a cada 5 segundos, com
    /// "Conferindo se a transação anterior já confirmou." na tela. `nil`: nao segura, ou soltou na espera. Senao, o motivo.
    private func queueHeld(wallet: UUID, address: String) async -> String? {
        func reason() -> String? {
            NonceQueue.blockedReason(session, wallet: wallet, chain: item.chain, address: address, asset: soldAsset, usesNonce: false)
        }
        guard reason() != nil else { return nil }
        checkingQueue = true
        defer { checkingQueue = false }
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            // Auditoria de 18/12/2026, F3: na edicao, a poda (que le a rede pela conta da ordem) para assim que a carteira da ordem
            // deixa de estar aberta (outra escolhida, ou o app travado); quem chama mostra o texto de voltar a ela.
            guard stage == .planning, !Task.isCancelled, editWalletOpen else { break }
            await NonceQueue.prune(session, wallet: wallet, chain: item.chain, address: address)
            if reason() == nil { return nil }
        }
        return reason()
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
        // Plano novo, aceite novo: o do plano e o do risco alto do contrato, com a leitura dele. O aceite do risco so caia
        // se a secao da leitura emitisse "lendo" de novo; aqui ele cai sempre (pentest final de 07/12/2026).
        acknowledged = false
        riskAccepted = false
        contractCard = nil
        equalOpen = nil
        acceptEqual = false
        equalUnchecked = false
        stage = .planning
        // Item 2 (auditoria de 17/12/2026): a etapa 2 da edicao so com a carteira da ordem aberta (tambem no "Tentar de novo").
        if cancelled, item.cancelFirst != nil, stopForEditWallet() { return }
        // Auditoria de 17/12/2026, M1: e conferida de novo depois de CADA espera abaixo (a poda, a fila, as provas do cancelamento,
        // que esperam o bloco definitivo por 13 a 40 minutos, o plano). Antes so aqui, e com a tela fechada e uma carteira com
        // passphrase ou fria aberta no meio, as leituras da carteira da ordem seguiam saindo por minutos.
        let editStep2 = cancelled && item.cancelFirst != nil
        func walletLeft() -> Bool { editStep2 && stopForEditWallet() }
        guard let wallet = session.selectedWallet, let account = wallet.account(item.chain) else {
            planFailed(String(localized: "Esta carteira não tem conta nesta rede."))
            return
        }
        // A rede da conta conferida de novo antes, como o Receber: a compra chegaria nesta conta (15/11/2026). Corre junto
        // com a poda e o plano (C6, 08/12/2026) e e esperada antes de a revisao aparecer: o plano so chega a tela com ela
        // feita, e o Assinar continua preso a `closedReason`.
        let cancelling = isCancel
        let walletID = wallet.id
        let chain = item.chain
        async let receivingChecked: Bool = cancelling ? true : session.checkBeforeReceiving(walletID, on: chain)
        // A fila de nonces EVM desta conta, sem o que a rede ja confirmou, entra no
        // pedido: o planejador sabe o que este aparelho ja transmitiu.
        await NonceQueue.prune(session, wallet: wallet.id, chain: item.chain, address: account.address)
        if walletLeft() { return }
        // A fila e lida DEPOIS de cada espera, na hora de montar (revisao final de 08/12/2026, A1): a copia lida antes da
        // espera automatica saia velha quando a poda tirava, no meio da espera, uma transacao descartada, e o planejador
        // devolvia o nonce seguinte com um buraco (a transacao ficava presa e podia executar tarde). `afterWait`: houve
        // espera longa depois da ultima poda (a prova do cancelamento), e a fila e podada de novo antes de ser lida.
        func queueNow(afterWait: Bool = false) async -> PendingNonceQueue? {
            if afterWait { await NonceQueue.prune(session, wallet: walletID, chain: chain, address: account.address) }
            return NonceQueue.queue(session, wallet: walletID, chain: chain, address: account.address)
        }
        // Uma transacao anterior desta conta que a rede ainda nao viu, ou que tira o mesmo ativo e ainda nao
        // confirmou: o plano pularia o nonce dela, ou leria o saldo de antes dela (auditoria de 03/11/2026). A
        // transacao nao vista so pesa no plano com transacao na cadeia: conferida de novo depois de montar.
        // A fila segurando: a revisao confere sozinha, de 5 em 5 segundos por ate um minuto, e segue quando a conta solta
        // (revisao de 08/12/2026, como o envio). Antes o dono via o texto e tinha de tocar de novo, minutos depois de uma
        // troca ja confirmada. Passado o minuto, o aviso volta para a tela da troca, que continua conferindo.
        // c-220, regra do dono de 19/12/2026: a troca a mercado nunca espera nem e bloqueada pela fila; o aviso em cautela da revisao
        // (`NonceQueue.swapWarning`) diz o que acontece. A fila segue no pedido (`queueNow`): o nonce e o seguinte ao das transacoes
        // deste aparelho, nunca o de uma delas.
        let held = isSwap ? nil : await queueHeld(wallet: wallet.id, address: account.address)
        if walletLeft() { return }
        // F3: a espera da fila parou porque a carteira da ordem saiu na etapa 1 (nada foi cancelado ainda): o texto de mudar a ordem.
        if held != nil, !cancelled, !editWalletOpen {
            planFailed(String(localized: "Esta ordem é de outra carteira. Volte para ela para mudar a ordem."))
            return
        }
        if let reason = held {
            planFailed(reason)
            return
        }
        // Fora da EVM, a troca ou o envio desta conta que ficou sem resposta da rede (`UnsureSendLedger`). c-218, regra do dono de
        // 19/12/2026: a troca nunca e bloqueada por ele. Podado antes, para o aviso da revisao (`unsureWarning`, em cautela, que
        // nao segura nada) dizer o de agora.
        if isSwap, UnsureSends.applies(to: chain) {
            await UnsureSendLedger.prune(session, wallet: walletID, chain: chain, address: account.address)
        }
        do {
            let built: SigningPlan
            switch kind {
            case .swap(let r, let quote):
                var request = TradeRequest(walletID: r.walletID, chain: r.chain, account: r.account, sell: r.sell, buy: r.buy,
                                           amountIn: r.amountIn, slippageBasisPoints: r.slippageBasisPoints, nonceQueue: await queueNow(),
                                           inParts: r.inParts, acceptsUnanchored: r.acceptsUnanchored, signsOnColdDevice: wallet.isCold)
                request.acceptedTransferFeeBps = r.acceptedTransferFeeBps
                request.acceptedBelowMarketBps = r.acceptedBelowMarketBps
                request.acceptedPriceImpactBps = r.acceptedPriceImpactBps
                built = try await engine.plan(request, quote: quote)
            case .limit(let r):
                // M2 (19/12/2026): a ordem limite nova (nem a gemea, nem a edicao ou a renovacao, nem a retomada) confere a ordem
                // aberta igual. A leitura das ordens comeca ja, junto com o plano, e vale so a que terminar depois daqui.
                let equalFrom: Date? = r.twinOf == nil && item.cancelFirst == nil && item.resumeFrom == nil && !cancelled ? Date() : nil
                if equalFrom != nil {
                    let session = self.session
                    Task { await OpenOrdersBook.shared.readIfNeeded(wallet: wallet, session: session, force: true) }
                }
                // Editando, depois do cancelamento confirmado: a ordem antiga sai da soma das abertas.
                // Na fria, o XRP Ledger e a Stellar gravam o prazo da fria na transacao (a revisao no aparelho leva minutos).
                // Renovando as gemeas: a da 1inch antiga tem de estar cancelada na rede antes da nova (o mesmo do Android).
                let old = cancelled ? item.cancelFirst?.order : nil
                let oldTwin = old.flatMap { old -> DualLimitTwin? in
                    guard old.venue == .cow, old.siblingID != nil else { return nil }
                    return DualLimitTwinStore.twin(cowUID: old.id, session: session)
                }
                // A da 1inch antiga (a gemea, ou a ordem so da 1inch renovada): a faixa e o cancelamento enviado, para a mesma
                // conferencia contra a corrida (revisao de 07/12/2026). Antes, a ordem so da 1inch renovava sem ela.
                var oneInchSlot = oldTwin?.oneInchSlot
                var oneInchCancel = oldTwin.flatMap { DualLimitTwinStore.cancelReference(hash: $0.oneInchHash, session: session, sent: oneInchCancelSent) }
                if let old, old.venue == .oneInch {
                    oneInchSlot = DualLimitTwinStore.oneInchSlot(of: old, session: session)
                    oneInchCancel = DualLimitTwinStore.cancelReference(hash: old.id, session: session, sent: oneInchCancelSent)
                    guard oneInchSlot != nil else {
                        planFailed(DualLimitTexts.oldOneInchUnknown)
                        return
                    }
                }
                if let slot = oneInchSlot {
                    if try await checkOneInchClosed(engine, account: account, slot: slot, cancel: oneInchCancel) { oneInchCancel?.proved = true }
                    if walletLeft() { return }
                }
                // A ordem antiga da CoW: a nova so e montada com a prova de que ela nao executou alem do que a lista mostrava
                // quando o dono abriu a edicao (o `invalidateOrder` grava o maximo por cima do que havia). Espera o bloco do
                // cancelamento ficar definitivo. Executou, ou sem prova: o motor recusa com o texto, e nada novo e montado
                // (pentest final de 07/12/2026, o mesmo do Android).
                var cowCancel: CoWCancelReference?
                var shownSold = BigUInt()
                if let old, old.venue == .cow, old.chain.family == .evm, old.id.hasPrefix("0x"),
                   let uid = Hex.decode(old.id), uid.count == CoWProtocol.uidLength {
                    shownSold = (old.totalSell ?? old.remainingSell).subtractingReportingUnderflow(old.remainingSell) ?? BigUInt()
                    cowCancel = cowCancelSent.first { $0.uid == uid }
                        ?? DualLimitTwinStore.twin(cowUID: old.id, session: session).flatMap(CoWCancelReference.init(twin:))
                    if try await checkCoWCancelled(engine, account: account, cancel: cowCancel, shownSold: shownSold) { cowCancel?.proved = true }
                    if walletLeft() { return }
                }
                // A carteira com passphrase (e a fria) fica fora da checagem de segundo plano: a revisao da ordem nas duas diz isso.
                // O iPhone com a atualizacao em segundo plano desligada tambem: a checagem nao roda (revisao de seguranca de
                // 07/12/2026). Os registros da 1inch da carteira entram na soma das abertas e no sorteio da faixa nova.
                let backgroundOn = UIApplication.shared.backgroundRefreshStatus == .available
                let queue = await queueNow(afterWait: old != nil)
                if walletLeft() { return }
                // Pentest de 15/12/2026, A5: `replacing` so leva o UID de uma antiga da CoW. A antiga da 1inch vai pela faixa e
                // pela referencia do cancelamento; o hash dela em `replacing` fazia o motor recusar a gemea na 1inch que a
                // substitui (o registro da conversao C), e a retomada nunca criava a ordem.
                let replacingCoW = LimitTwinOffer.replacingID(old)
                var request = LimitOrderRequest(walletID: r.walletID, chain: r.chain, account: r.account, sell: r.sell, buy: r.buy,
                                                amountIn: r.amountIn, minimumOut: r.minimumOut, validFor: r.validFor, nonceQueue: queue,
                                                replacing: replacingCoW, signsOnColdDevice: wallet.isCold,
                                                venue: r.venue, replacingOneInchSlot: oneInchSlot,
                                                backgroundWatch: !wallet.silentWallet && backgroundOn,
                                                replacingOneInchCancel: oneInchCancel,
                                                oneInchRecords: DualLimitTwinStore.oneInchRecords(wallet: wallet.id, chain: r.chain, session: session),
                                                replacingCoWCancel: cowCancel, replacingShownSold: shownSold)
                // A fria com o firmware que monta a ordem da 1inch (2.13.1.6 com o lote v2): o motor aceita a 1inch para ela.
                request.coldSignsOneInch = wallet.coldSignsOneInch
                // "Criar também na 1inch/CoW" (14/12/2026): a gemea de uma ordem que ja existe vai com o alvo, no livro pedido
                // (`r.venue`, nunca trocado aqui). O motor confere a ordem que ja existe e recusa qualquer substituicao junto.
                request.twinOf = r.twinOf
                #if DEBUG
                // `-tela ordens-gemea`: a revisao da gemea da ordem de exemplo, pelo planejador de verdade, sem rede.
                if let demo = DemoOpenOrders.twinPlan(request) {
                    if let mismatch = planMismatch(demo) { planFailed(mismatch); return }
                    plan = demo
                    stage = .review
                    return
                }
                #endif
                built = try await engine.planLimitOrder(request)
                if walletLeft() { return }
                if let equalFrom { (equalOpen, equalUnchecked) = await equalOpenOrder(r, wallet: wallet.id, readFrom: equalFrom) }
            case .cancel(let order, let via):
                // Antes de cancelar a antiga: os livros negociam o par da ordem nova, no livro pedido? Sem isso, a antiga saia
                // cancelada e a nova era recusada na etapa 2 (a CoW que nao negocia o token), e o dono ficava sem ordem
                // (revisao de 08/12/2026, o mesmo do Android). Cancelar sozinho nunca passa por aqui.
                if item.cancelFirst != nil, !cancelled, case .limit(let next) = item.kind {
                    // Aqui a falta de resposta nao vira "aberto": sem saber se a CoW negocia o par, a antiga nao e cancelada.
                    guard let support = await engine.limitOrderSupportIfAnswered(sell: next.sell, buy: next.buy) else {
                        planFailed(LimitOrderPairSupport.unanswered)
                        return
                    }
                    let offered = LimitOrderVenue.options(chain: next.chain, sell: next.sell, buy: next.buy, cold: wallet.coldWithoutOneInch, support: support)
                    if support != .open, !offered.contains(next.venue) {
                        planFailed(support.notice(oneInchOffered: offered.contains(.oneInch)) ?? String(localized: "Não foi possível montar agora. Tente de novo."))
                        return
                    }
                }
                // Pentest de 15/12/2026, A3: a gemea na CoW de uma ordem da 1inch no lugar desta da CoW teria o mesmo UID da que
                // sai (o mesmo prazo): a CoW nunca o aceitaria. Recusada aqui, antes de cancelar.
                if item.cancelFirst != nil, !cancelled, order.venue == .cow, case .limit(let next) = item.kind,
                   case .oneInch(let hash)? = next.twinOf,
                   LimitTwinOffer.reusesCancelledUID(replacing: order.id,
                                                     twinValidTo: DualLimitTwinStore.oneInchRecord(hash: hash, session: session)?.validTo) {
                    planFailed(LimitTwinOffer.sameAsCancelled)
                    return
                }
                // Editando ou renovando as gemeas: antes de cancelar a da CoW (o primeiro passo), a da 1inch antiga tem de estar
                // encerrada na rede, com a mesma conferencia do segundo passo (revisao de seguranca de 07/12/2026). Senao a da
                // CoW sairia e a nova nao seria montada.
                if item.cancelFirst != nil, !cancelled, order.venue == .cow, order.siblingID != nil,
                   let twin = DualLimitTwinStore.twin(cowUID: order.id, session: session) {
                    // O cancelamento da 1inch que acabou de sair ("Renovar todas" o manda antes): espera ele confirmar. A da
                    // 1inch ainda aberta, executada, ou encerrada sem prova possivel: o erro vem aqui, antes de cancelar a da
                    // CoW. O bloco ainda nao definitivo nao segura mais este passo (pentest final de 07/12/2026, o mesmo do
                    // Android): a da CoW ficava viva de 13 a 40 minutos a espera da prova da 1inch, e podia executar nesse
                    // tempo. As duas provas (a da 1inch e a da CoW) rodam na etapa 2, depois dos dois cancelamentos, antes da
                    // ordem nova.
                    let reference = DualLimitTwinStore.cancelReference(hash: twin.oneInchHash, session: session, sent: oneInchCancelSent)
                    if let transaction = reference?.transaction, reference?.proved != true {
                        // Auditoria de 17/12/2026, M1 (o mesmo na etapa 1): a espera so pergunta com a carteira da ordem aberta.
                        _ = await CancellationWait.untilConfirmed(transaction, chain: item.chain, stillWanted: {
                            await MainActor.run { editWalletOpen }
                        })
                        // Etapa 1: nada foi cancelado ainda, entao o texto e o de mudar a ordem (o mesmo do Android), e nao o da
                        // etapa 2, que fala em criar a ordem nova.
                        if !editWalletOpen {
                            planFailed(String(localized: "Esta ordem é de outra carteira. Volte para ela para mudar a ordem."))
                            return
                        }
                    }
                    // Auditoria do iOS de 17/12/2026: so le (a marca `proved` e de quem grava a prova), e a fria pelo bloco definitivo.
                    _ = try await engine.requireOneInchClosed(account: account, slot: twin.oneInchSlot, cancel: reference,
                                                              options: CancelProofOptions(strictFinality: wallet.isCold, stampProved: false))
                }
                built = try await engine.planCancel(order, walletID: wallet.id, account: account, via: via,
                                                    nonceQueue: await queueNow(afterWait: item.cancelFirst != nil && !cancelled),
                                                    signsOnColdDevice: wallet.isCold)
                // Bug hunt L8 (17/12/2026): a troca de uma ordem da 1inch so cancela com a base da prova lida (`oneInchCancelBase`);
                // sem ela, o registro nunca seria provado e a ordem nova nunca sairia. Recusa aqui, antes de assinar.
                if item.cancelFirst != nil, order.venue == .oneInch, !(await engine.oneInchCancelBaseKnown(plan: built)) {
                    planFailed(String(localized: "Não deu para ler a rede para a conferência do cancelamento. Nada foi cancelado. Tente de novo."))
                    return
                }
            }
            if let mismatch = planMismatch(built) {
                planFailed(mismatch)
                return
            }
            if !isSwap, let reason = NonceQueue.blockedReason(session, wallet: wallet.id, chain: item.chain, address: account.address, asset: nil,
                                                              usesNonce: built.transactions.contains { $0 is EVMTransaction }) {
                planFailed(reason)
                return
            }
            _ = await receivingChecked
            if walletLeft() { return }
            plan = built
            stage = .review
        } catch {
            // M1: a espera da prova parou porque a carteira da ordem deixou de estar aberta (`CancellationError`), ou ela saiu
            // durante outra espera: o texto de voltar a ela, e o registro fica para a pergunta.
            if walletLeft() { return }
            // A fila a frente da rede nao e apagada aqui: a poda de antes do plano ja tira, no prazo dela, a transacao que a rede
            // descartou. Apagar tudo numa leitura so (dois nos atrasados logo depois de uma confirmacao) fazia o plano seguinte reusar
            // o nonce de uma transacao viva, como a troca pela rota privada (auditoria 8, 14/11/2026).
            if isLimit, !cancelled, let short = error as? LimitNativeShortfall, let onNativeShortfall {
                onNativeShortfall(short)
                return
            }
            planFailed((error as? LocalizedError)?.errorDescription ?? String(localized: "Não foi possível montar agora. Tente de novo."))
        }
    }

    /// Desta carteira, desta rede e do tipo pedido; vende o ativo pedido, nunca mais
    /// que o valor; garante pelo menos o minimo mostrado do ativo comprado; e o que
    /// entra vai para a propria conta (auditoria 2, M1). O resto foi validado pelo
    /// planejador da rede (minimo decodificado da transacao, contrato na lista).
    private func planMatches(_ plan: SigningPlan) -> Bool { planMismatch(plan) == nil }

    /// Item 5 (pedido do dono, 09/12/2026): na ordem limite nova, com a revisao na tela, o plano e montado de novo em silencio
    /// pouco antes de vencer (`quietRefreshAfter`). As mesmas leituras e conferencias da montagem (a poda e a fila de nonces, o
    /// `planMismatch`, a conta conferida de novo). A mesma revisao (as linhas, os valores, as taxas, os avisos e o texto do
    /// aceite): troca calada, e os aceites ficam. Diferente: a tela mostra a nova, e o aceite e o do risco caem, como numa
    /// remontagem. Falhou: nada muda, e o confirmar remonta como sempre quando o plano vence. A edicao e a renovacao (a antiga
    /// ja cancelada) e a Escalibur Cold ficam de fora.
    private func refreshBeforeExpiry() async {
        guard isLimit, !signsOnCold, item.cancelFirst == nil, item.resumeFrom == nil, !cancelled, stage == .review, let shown = plan else { return }
        let wait = shown.createdAt.addingTimeInterval(Self.quietRefreshAfter).timeIntervalSinceNow
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        guard !Task.isCancelled, stage == .review, plan?.id == shown.id, !confirming, coldSign == nil,
              let fresh = await quietLimitPlan() else { return }
        guard !Task.isCancelled, stage == .review, plan?.id == shown.id, !confirming, coldSign == nil else { return }
        // So o prazo contado de agora ou uma taxa que nao subiu (`keepsAcknowledgements`, caca de bugs de 19/12/2026): a tela
        // mostra a nova e os aceites ficam. O "Válida até" mudava de minuto, e os aceites caiam quase sempre.
        if !fresh.review.keepsAcknowledgements(of: shown.review) {
            acknowledged = false
            riskAccepted = false
            contractCard = nil
            reviewEpoch += 1
        }
        plan = fresh
    }

    /// O plano da ordem limite nova montado de novo, pelo mesmo pedido e as mesmas conferencias de `makePlan`, sem mudar a tela.
    /// nil quando nao sai (a fila segurando, a rede, o plano que nao confere).
    private func quietLimitPlan() async -> SigningPlan? {
        guard case .limit(let r) = kind, let engine, let wallet = session.selectedWallet, let account = wallet.account(item.chain) else { return nil }
        let walletID = wallet.id, chain = item.chain
        async let receivingChecked: Bool = session.checkBeforeReceiving(walletID, on: chain)
        await NonceQueue.prune(session, wallet: walletID, chain: chain, address: account.address)
        guard NonceQueue.blockedReason(session, wallet: walletID, chain: chain, address: account.address, asset: soldAsset, usesNonce: false) == nil
        else { return nil }
        let backgroundOn = UIApplication.shared.backgroundRefreshStatus == .available
        var request = LimitOrderRequest(walletID: r.walletID, chain: r.chain, account: r.account, sell: r.sell, buy: r.buy,
                                        amountIn: r.amountIn, minimumOut: r.minimumOut, validFor: r.validFor,
                                        nonceQueue: NonceQueue.queue(session, wallet: walletID, chain: chain, address: account.address),
                                        signsOnColdDevice: wallet.isCold, venue: r.venue,
                                        backgroundWatch: !wallet.silentWallet && backgroundOn,
                                        oneInchRecords: DualLimitTwinStore.oneInchRecords(wallet: walletID, chain: r.chain, session: session))
        request.coldSignsOneInch = wallet.coldSignsOneInch
        // A gemea de uma ordem que ja existe: o mesmo alvo da montagem (`makePlan`).
        request.twinOf = r.twinOf
        guard let built = try? await engine.planLimitOrder(request), planMismatch(built) == nil,
              NonceQueue.blockedReason(session, wallet: walletID, chain: chain, address: account.address, asset: nil,
                                       usesNonce: built.transactions.contains { $0 is EVMTransaction }) == nil else { return nil }
        _ = await receivingChecked
        return built
    }

    /// Por que o plano nao e o que a tela pediu, no texto que a tela mostra; `nil` quando confere. A conferencia e a mesma de
    /// sempre e nada dela afrouxou: o minimo e o que a cotacao mostrou (`TradeQuote.minimumOut`), o mesmo numero que o motor
    /// exige da recotacao. So o texto muda quando a troca garante menos que esse minimo: e o preco que andou, e a tela pede
    /// outra cotacao em vez de dizer que o plano nao confere (visto no aparelho do dono em 07/12/2026).
    private func planMismatch(_ plan: SigningPlan) -> String? {
        let mismatch = String(localized: "O plano montado não confere com a troca pedida. Nada foi assinado.")
        guard let wallet = session.selectedWallet, plan.walletID == wallet.id, plan.chain.id == item.chain.id else { return mismatch }
        do {
            switch kind {
            case .swap(let request, let quote):
                guard plan.review.kind == .swap else { return mismatch }
                do {
                    try PlanIntentCheck.trade(plan.review, sell: request.sell, amountIn: request.amountIn, buy: request.buy,
                                              minimumOut: quote.minimumOut(inParts: request.inParts), owner: request.account.address,
                                              chain: item.chain)
                } catch PlanIntentCheck.Mismatch.belowMinimum {
                    return String(localized: "O preço mudou desde a cotação. Atualize para ver o preço de agora.")
                }
            case .limit(let request):
                guard plan.review.kind == .limitOrder else { return mismatch }
                try PlanIntentCheck.trade(plan.review, sell: request.sell, amountIn: request.amountIn, buy: request.buy,
                                          minimumOut: request.minimumOut, owner: request.account.address, chain: item.chain)
            case .cancel:
                // Cancelar nao move valor: o plano tem de ser so um cancelamento.
                guard plan.review.kind == .cancelOrder, plan.review.outgoing == nil || plan.review.outgoing?.amount == 0 else { return mismatch }
            }
            return nil
        } catch {
            return mismatch
        }
    }

    private var contractBlocks: Bool { readsContract && TradeContractReading.blocks(contractCard, accepted: riskAccepted) }
    private var acknowledgementBlocks: Bool { requiredAcknowledgement != nil && !acknowledged }
    private var equalBlocks: Bool { equalOpen != nil && !acceptEqual }

    /// "Você já tem uma ordem igual aberta, criada há N min." (o mesmo texto do Android), N pelo menos 1; sem o "criada há" quando
    /// o livro nao diz a hora (o XRP Ledger, a Stellar, a 1inch sem data; c-206, M1).
    static func equalOpenText(_ match: LimitEqualOrder.Match, now: Date = Date()) -> String {
        guard let minutes = match.minutes(now: now) else { return String(localized: "Você já tem uma ordem igual aberta.") }
        return String(localized: "Você já tem uma ordem igual aberta, criada há \(minutes) min.")
    }

    /// M2 (19/12/2026): espera a leitura das ordens que `makePlan` pediu ao comecar (`readFrom`) ate `LimitEqualOrder.listWait`,
    /// e confere a ordem igual pela regra do Kit, a mesma do Android. Sem a lista desta rede lida depois de `readFrom`, e sem
    /// ordem igual na que havia: "nao deu para conferir".
    private func equalOpenOrder(_ request: LimitOrderRequest, wallet: UUID, readFrom: Date) async -> (match: LimitEqualOrder.Match?, unchecked: Bool) {
        let book = OpenOrdersBook.shared
        let deadline = readFrom.addingTimeInterval(LimitEqualOrder.listWait)
        while Date() < deadline, !book.readSince(wallet, readFrom, chainID: request.chain.id) {
            try? await Task.sleep(for: .milliseconds(200))
        }
        let read = book.readSince(wallet, readFrom, chainID: request.chain.id)
        let at = LimitEqualOrder.newest(request, in: book.orders(for: wallet))
        return (at, at == nil && !read)
    }

    /// A marca que esta revisao pede: a do plano (a ordem nas duas) ou, na etapa da ordem nova, a da ordem separada da 1inch que
    /// fica (pentest de 15/12/2026, F3).
    private var requiredAcknowledgement: String? {
        plan?.review.acknowledgement ?? (isLimit && cancelled ? item.pairAcknowledgement : nil)
    }

    /// O valor vendido em moeda do dono, do que o plano move: e o que a voz e o
    /// "cerca de" usam. Sem plano, a estimativa da tela anterior.
    private var fiat: Double? {
        guard let outgoing = plan?.review.outgoing else { return item.fiat }
        guard let sell = assets.sell, let price = sell.coingeckoID.flatMap({ portfolio.quotes[$0]?.price }) else { return nil }
        return Fmt.double(outgoing.amount, decimals: sell.decimals) * price
    }

    /// O mesmo valor para a voz, so do plano e com a cotacao da fonte: a estimativa da tela anterior e o preco convertido
    /// na troca de moeda nao decidem se a voz e pedida (sem valor, ela e pedida).
    /// Na ordem nas duas, o pior caso (`voiceOutgoing`): as duas executam, e sai o dobro.
    private var voiceFiat: Double? {
        guard let outgoing = plan?.review.voiceOutgoing, let sell = assets.sell, sell.coingeckoID != nil,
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

    /// `shown`: a revisao que a tela mostrava no toque. O plano renovado em silencio com a mesma revisao vale; com outra, nada e
    /// assinado (a tela ja mostra a nova, e o dono confere de novo).
    private func confirm(shown: PlanReview?) async {
        guard let plan, let engine else { return }
        // O toque que chega enquanto a remontagem calada troca o plano: vale para o novo quando ele mantem os aceites (so o prazo
        // ou uma taxa menor mudou); senao, o motivo na tela, como no Android, e nunca um toque que nao faz nada.
        guard let shown, plan.review == shown || plan.review.keepsAcknowledgements(of: shown) else {
            error = String(localized: "Os dados da rede venceram. Confira de novo.")
            return
        }
        confirming = true
        defer { confirming = false }
        guard !plan.isExpired() else {
            await countedInGap { await makePlan() }
            error = String(localized: "Os dados da rede venceram. Confira de novo.")
            return
        }
        guard planMatches(plan) else { return }
        // A leitura do contrato do token comprado: espera o veredito e, com risco alto, o aceite.
        if readsContract, TradeContractReading.waits(contractCard) || contractBlocks { return }
        // O aceite da ordem nas duas (e, F3, o da ordem nova separada da 1inch que fica).
        if requiredAcknowledgement != nil, !acknowledged { return }
        // M2 (19/12/2026), como o Android: a ordem igual a uma aberta so com a marca do dono.
        if isLimit, let equalOpen, !acceptEqual {
            error = Self.equalOpenText(equalOpen)
            return
        }
        // A conta que deixou de receber depois da revisao (a marca que chegou com a tela aberta): nada e assinado.
        if let closed = closedReason(plan) {
            error = closed
            return
        }
        // Ate a assinatura: outra transacao desta conta pode ter saido depois da revisao. c-220: a troca a mercado nao (o aviso).
        if !isSwap, let wallet = session.selectedWallet, let account = wallet.account(item.chain),
           let reason = NonceQueue.blockedReason(session, wallet: wallet.id, chain: item.chain, address: account.address, asset: soldAsset,
                                                 usesNonce: plan.transactions.contains { $0 is EVMTransaction }) {
            error = reason
            return
        }
        // Pentest de 15/12/2026, F2: a epoca do travar deste envio; o POST a 1inch so sai com ela igual (conferida depois da vez,
        // em `transmit`). Pentest de fechamento de 15/12/2026, I1: lida ANTES de assinar (na quente e na fria), e nao depois:
        // travar e destravar durante a assinatura tambem segura a parte da 1inch.
        let sendEpoch = session.lockEpoch
        // Auditoria 6 de 18/12/2026, I3: as tentativas anteriores da etapa 2 conferidas ANTES de assinar (na fria, antes dos toques;
        // na quente, antes da voz e do Face ID), com "conferindo" na tela. Antes a leitura vinha depois da assinatura, com a revisao
        // e o botao vivos. O envio confere de novo, barato, que o registro segue na tentativa conferida (`transmit`).
        guard await checkEarlierAttempts(plan: plan, engine: engine) else { return }
        guard session.lockEpoch == sendEpoch, session.phase == .unlocked, self.plan?.id == plan.id, stage == .review else { return }
        // A conferencia leva pelo menos `presenceRecheck`: o plano pode ter vencido nela. Montado de novo, o dono confere outra vez (a
        // conferencia feita vale para a mesma tentativa gravada).
        guard !plan.isExpired() else {
            await countedInGap { await makePlan() }
            error = String(localized: "Os dados da rede venceram. Confira de novo.")
            return
        }
        // A carteira fria: o mesmo plano, as mesmas conferencias de antes, e quem confirma e o dono no aparelho (PIN, revisao,
        // a passphrase so la, e o deslizar). Sem voz, Face ID nem passphrase no app.
        if signsOnCold {
            await startCold(plan, engine: engine, sendEpoch: sendEpoch)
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
        await transmit(signed, plan: plan, engine: engine, sendEpoch: sendEpoch)
    }

    /// L2 (auditoria 6 de 18/12/2026): a etapa 1 de uma edicao com a Escalibur Cold. O registro da troca da fria fica so na
    /// memoria desta sessao (nada da sessao da fria vai ao disco, por decisao do dono): travado o app antes da ordem nova, ele
    /// some, e a antiga fica cancelada sem a nova. No mesmo tom de `LimitReplacements.coldNote`.
    static var coldEditLockNote: String {
        String(localized: "Com a Escalibur Cold, esta troca fica só nesta sessão do app. Se o app travar antes de a ordem nova ser criada, a ordem atual continua cancelada e a nova precisa ser criada de novo à mão. Deixe o app aberto até a ordem nova ser criada.")
    }

    /// O registro da troca desta antiga, como esta gravado agora.
    private func storedReplacement(_ old: OpenOrder) -> LimitRenewal.Replacement? {
        session.metadata.limitRenewals?.first { $0.orderID == LimitRenewal.replacementPrefix + old.id }?.replacement
    }

    /// Revisao das trocas de 18/12/2026, item 1: a etapa 2 sem o registro da troca (outro caminho o tirou, e pode ter criado a
    /// ordem nova). Nada foi enviado por esta revisao, e o dono confere antes de criar outra a mao. O mesmo texto do Android.
    static var replacementRecordLeft: String {
        String(localized: "Nada foi enviado.") + " " + String(localized: "Confira em Ordens abertas e na Atividade antes de criar outra.")
    }

    /// I3: a tentativa gravada de um registro, para conferir que nada foi anotado entre a conferencia e o envio. "" sem registro
    /// (a anotacao recusa depois: `ReplacementAttemptUnrecorded`).
    static func attemptKey(_ replacement: LimitRenewal.Replacement?) -> String {
        replacement.map(LimitReplacements.absenceKey) ?? ""
    }

    /// Auditoria de 18/12/2026, F1, e auditoria 6, I3 e L1: a etapa 2 de uma troca cujo registro tem tentativas anteriores (que nao
    /// sao desta tela: a etapa 2 que ficou incerta, o app fechado no meio do envio) so segue com a ausencia delas provada na rede, em
    /// duas leituras (`LimitRenewalCenter.earlierAttempts`), ANTES de assinar. Existe: a ordem nova ja saiu, o registro sai como
    /// criado (pelo caminho da ordem enviada, `finishCreated`) e nada e assinado. Sem resposta: nada e assinado, e o dono confere de
    /// novo. A leitura sai pela carteira do plano e conta no intervalo da troca de carteira (`sending`). Devolve se segue.
    private func checkEarlierAttempts(plan: SigningPlan, engine: any TradeEngine) async -> Bool {
        guard case .limit(let request) = kind, cancelled, let old = item.cancelFirst?.order, !ownAttemptNoted else { return true }
        let stored = storedReplacement(old)
        // Revisao das trocas de 18/12/2026, item 1 (como o `conferirTentativasAnteriores` do Android): a etapa 2 sem o registro
        // da troca. Ele e gravado antes de a etapa 1 sair, entao aqui so falta se outro caminho o tirou (a conferencia das trocas
        // que achou a nova criada ou a antiga executada, o lote, o "Desistir"). Antes isso contava como "nenhuma tentativa
        // anterior": o dono assinava, nada saia, e o texto mandava montar a ordem de novo, o que a mao criava uma segunda. Agora
        // para aqui, antes de qualquer assinatura, com o que conferir. Travado, a lista vem vazia e nao quer dizer nada: nada
        // segue (o `confirm` para tambem).
        guard stored != nil else {
            guard session.phase == .unlocked else { return false }
            earlierChecked = nil
            refusedTitle = String(localized: "A ordem nova não foi criada")
            refusedReason = Self.replacementRecordLeft
            refusedNotes = []
            refusedOrder = nil
            stage = .refused
            return false
        }
        let key = Self.attemptKey(stored)
        // A mesma tentativa ja provada ausente nesta tela (o plano vencido e montado de novo, por exemplo): vale.
        if earlierChecked == key { return true }
        let earlier = stored?.attemptedOrderIDs ?? item.resumeFrom?.replacement?.attemptedOrderIDs ?? []
        guard !earlier.isEmpty else {
            earlierChecked = key
            return true
        }
        let unsure = String(localized: "Não deu para confirmar na rede se a tentativa anterior criou a ordem nova. Nada foi enviado; confira de novo daqui a pouco.")
        // Auditoria 7, I-b: o segundo toque com a conferencia ainda no ar nao segue, e nao poe o erro por cima dela.
        guard !checkingEarlier else { return false }
        guard WalletSwitchGap.isOpen(plan.walletID, in: session),
              let wallet = session.metadata.wallets.first(where: { $0.id == plan.walletID }), let account = wallet.account(item.chain) else {
            error = unsure
            return false
        }
        error = nil
        checkingEarlier = true
        defer { checkingEarlier = false }
        let pass = WalletSwitchGap.shared.sending(wallet)
        defer { WalletSwitchGap.shared.ended(pass) }
        let epoch = session.lockEpoch
        let stillHere = { WalletSwitchGap.isOpen(plan.walletID, in: session) && session.lockEpoch == epoch && !Task.isCancelled }
        let records = DualLimitTwinStore.oneInchRecords(wallet: plan.walletID, chain: item.chain, session: session)
        let check = await LimitRenewalCenter.earlierAttempts(ids: earlier, attemptedAt: stored?.attemptedAt ?? item.resumeFrom?.replacement?.attemptedAt,
                                                             now: Date(), stillWanted: stillHere) {
            await engine.orderPresence(ids: earlier, account: account, oneInchRecords: records)
        }
        // L1: depois das leituras (e da espera entre elas), a carteira do plano ainda aberta e o app sem travar.
        guard stillHere() else {
            error = unsure
            return false
        }
        switch check {
        case .send:
            earlierChecked = key
            return true
        case .unsure:
            error = unsure
            return false
        case .created:
            // I2: so os ids que existem, lidos um a um (como o lote): os de outra tentativa ausente nao viram a ordem nova.
            // Auditoria 7, I-a: a cada leitura, e antes de gravar, a carteira do plano ainda aberta e o app sem travar.
            var confirmed: [String] = []
            for id in earlier {
                guard stillHere() else {
                    error = unsure
                    return false
                }
                if await engine.orderPresence(ids: [id], account: account, oneInchRecords: records) == .exists { confirmed.append(id) }
            }
            // I-d: a leitura junta disse que existe, mas nenhum id sozinho confirmou: nada fecha (o registro sairia sem o caminho
            // da ordem criada). Incerta: o dono confere de novo (a proxima conferencia le tudo outra vez).
            guard stillHere(), !confirmed.isEmpty else {
                error = unsure
                return false
            }
            LimitRenewalCenter.shared.closeAsCreated(oldOrderID: old.id, newIDs: earlier, session: session)
            let notices = wallet.silentWallet == false
            finishCreated(ids: confirmed, request: request, renewal: LimitRenewalCenter.renewalPlan(ids: confirmed, plan: nil, venue: request.venue),
                          walletID: plan.walletID, orderNotices: notices, noticeEpoch: await LimitOrderWatch.shared.currentEpoch())
            refusedTitle = String(localized: "A ordem nova já tinha sido criada")
            refusedReason = String(localized: "Uma tentativa anterior criou a ordem nova. Confira em Ordens abertas e na Atividade.")
            refusedNotes = []
            refusedOrder = nil
            stage = .refused
            return false
        }
    }

    /// A ordem nova saiu (por este envio ou, I2 da auditoria 6, por uma tentativa anterior que a conferencia achou na rede): o
    /// registro de refazer da antiga sai, o "Refazer quando vencer" da nova entra (`renewal`: o plano para o registro, `.some(nil)`
    /// so pelo UID da CoW; nil, sem registro seguro), a linha do "Criar de novo" sai, e os avisos de 24 horas e de executada
    /// acompanham a nova. O registro da troca, quem chama ja tirou (`forgetReplacement` com os ids da nova).
    private func finishCreated(ids: [String], request: LimitOrderRequest, renewal: SigningPlan??, walletID: UUID, orderNotices: Bool,
                               noticeEpoch: Int) {
        guard let orderID = ids.first else { return }
        let old = item.replacesRenewal, renew = item.renewLimit, dropped = item.recreatesDropped
        let sentIDs = ids
        session.whenUnlocked { session in
            // Depois de um apagar tudo, o destravar seguinte e o de outra carteira: a renovacao da ordem antiga,
            // cujo UID traz o endereco antigo, nao entra nela (decima segunda passada da auditoria de 03/11/2026).
            guard session.metadata.wallets.contains(where: { $0.id == walletID }) else { return }
            if let old { LimitRenewalCenter.shared.forget(old, session: session) }
            // "Criar de novo": a linha do cartao sai com a ordem enviada, na mesma gravacao do registro de refazer
            // quando ha um (`register` grava), senao numa so dela.
            let droppedBefore = session.metadata.droppedReplacements
            if let dropped, let list = droppedBefore {
                session.metadata.droppedReplacements = list.filter { $0.id != dropped.lowercased() }
            }
            // O livro e o prazo saem da ordem enviada: so na CoW, so na 1inch ou nas duas (29/11/2026).
            if renew, case .some(let plan) = renewal {
                LimitRenewalCenter.shared.register(ids: sentIDs, plan: plan, request: request, session: session, notify: orderNotices)
            }
            if dropped != nil, session.metadata.droppedReplacements != droppedBefore {
                do { try session.persist() } catch { session.metadata.droppedReplacements = droppedBefore }
            }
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

    /// Um pedido por transacao do plano (a autorizacao, o embrulho, a troca ou a ordem EIP-712, o cancelamento), com a carteira
    /// do aparelho de que as contas foram lidas. O que volta e conferido contra o plano (`ColdOrderCheck`), e so depois de
    /// todas as assinaturas conferidas o envio normal da tela transmite: os avisos, a renovacao, a edicao e o acompanhamento
    /// sao os mesmos da quente.
    private func startCold(_ plan: SigningPlan, engine: any TradeEngine, sendEpoch: Int) async {
        guard let wallet = session.selectedWallet, wallet.id == plan.walletID else { return }
        // A rede que o aparelho nao tem (Unichain, Sonic, X Layer): ele nao mostraria a rede nem os tokens dela.
        guard ColdOrderBuilder.deviceKnows(plan.chain) else {
            self.error = String(localized: "A Escalibur Cold ainda não tem a rede \(plan.chain.name). Troque numa rede que o aparelho conhece. Nada foi assinado.")
            return
        }
        // A ordem da 1inch (so nela ou junto com a CoW): so pelo lote, em que o aparelho monta a ordem inteira sozinho (registro 13).
        // O cancelamento fora da cadeia da CoW nao e ordem da 1inch: segue um a um, como a ordem da CoW (`ColdBatch.isRequired`).
        if ColdBatch.isRequired(for: plan) {
            await startColdBatch(plan, wallet: wallet, engine: engine, sendEpoch: sendEpoch)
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
            Task { await transmit(signed, plan: plan, engine: engine, sendEpoch: sendEpoch) }
        } onClose: {
            coldSign = nil
        }
    }

    /// O plano inteiro num lote da Escalibur Cold (a ordem da 1inch so vai assim). As assinaturas voltam conferidas
    /// (`ColdBatch.signed`) e postas na ordem do plano antes do envio de sempre.
    private func startColdBatch(_ plan: SigningPlan, wallet: WalletMeta, engine: any TradeEngine, sendEpoch: Int) async {
        // As ordens da 1inch do plano, como o motor as montou (com os termos da taxa): o lote refaz cada uma como o aparelho
        // (`ColdBatch.rebuild`) e so segue com o digesto igual ao revisado. O aparelho tem de montar a 1inch (2.13.1.6).
        let oneInchOrders = await engine.oneInchOrders(plan: plan)
        guard ColdBatch.supported(by: wallet.coldBatchVersion), wallet.coldSignsOneInch || oneInchOrders.isEmpty,
              let owner = plan.transactions.compactMap({ ($0 as? EIP712ValidatedMessage)?.account }).first,
              let batchPlan = ColdBatch.Plan(plan, account: owner, wallet: wallet.coldOrderWallet, oneInchOrders: oneInchOrders),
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
            Task { await transmit(inOrder, plan: plan, engine: engine, sendEpoch: sendEpoch) }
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
    /// `resending`: o "Enviar de novo" de um envio incerto; a ordem pode ja estar num livro, e o "Cancelar" nao e oferecido.
    /// `sendEpoch`: a epoca do travar lida antes de assinar (o reenvio, que nao assina: a do toque).
    private func transmit(_ signed: [SignedTransaction], plan: SigningPlan, engine: any TradeEngine, sendEpoch: Int,
                          resending: Bool = false) async {
        // Item 4 (auditoria de 17/12/2026): o envio em curso conta como trafego da carteira dele no intervalo da troca.
        let gapPass = WalletSwitchGap.shared.sending(session.metadata.wallets.first { $0.id == plan.walletID })
        defer { WalletSwitchGap.shared.ended(gapPass) }
        // Auditoria de 19/12/2026, M1: a primeira tentativa desta revisao (nem o "Enviar de novo", nem com a tela ja no incerto).
        // So nela a recusa certa do motor tira o registro da troca sem resposta: depois dela, a primeira pode ter entrado, e a
        // recusa pode ser justamente por isso.
        let firstAttempt = !resending && unsureSigned == nil
        // A epoca dos avisos antes de tudo: um apagar tudo durante o envio nao acompanha a ordem (decima primeira
        // passada), e a leitura, que espera o ator, fica antes da trava, e nao entre ela e o envio (decima segunda).
        let noticeEpoch = await LimitOrderWatch.shared.currentEpoch()
        // O que gravar antes de a ordem da 1inch sair, lido antes da trava (a leitura espera o motor).
        let signing = await engine.oneInchSigning(plan: plan, signed: signed)
        // Travou entre assinar e enviar: nada sai (ver o envio). Destravado, o dono envia de novo.
        guard session.phase == .unlocked else {
            error = WalletError.locked.errorDescription
            stage = unsureSigned == nil ? .review : .unsure
            return
        }
        // Pentest de 15/12/2026, F2: o POST a 1inch so sai com a epoca do travar igual a `sendEpoch` (conferida depois da vez,
        // em `sameSession`); I1: ela vem lida de antes da assinatura.
        // Pentest de 15/12/2026, N1: o cancelamento (o Cancelar, ou a etapa 1 do Editar e do Renovar) de uma ordem que ja esta
        // numa troca em curso (o lote, outra tela) nao sai: a troca em curso ainda pode criar a nova no lugar dela. Antes da fila
        // de nonces, para nada ficar anotado.
        if !cancelled, case .cancel(let old, _) = kind,
           let blocked = LimitRenewalCenter.shared.blocking(old, ownSavedAt: savedReplacementAt, session: session) {
            refusedReason = blocked
            refusedNotes = []
            refusedOrder = nil
            stage = .refused
            return
        }
        // Pentest de 15/12/2026, F5: o mesmo na gemea ("Criar tambem na ..."): a ordem que fica entrou numa troca em curso (o
        // lote, outra tela) depois da revisao: a gemea nao sai (seria a gemea de uma ordem que esta sendo cancelada). A gemea da
        // retomada de uma troca (o registro e desta tela) segue a conferencia da propria troca.
        if case .limit(let request) = kind, let target = request.twinOf, item.cancelFirst == nil, item.resumeFrom == nil {
            let kept: String
            switch target {
            case .cow(let uid): kept = uid
            case .oneInch(let hash): kept = hash
            }
            if let blocked = LimitRenewalCenter.shared.blocking(ids: [kept], session: session) {
                refusedReason = blocked
                refusedNotes = []
                refusedOrder = nil
                stage = .refused
                return
            }
        }
        // M1 das ordens (revisao final de 08/12/2026): na etapa 2 de uma edicao ou renovacao, os ids da ordem NOVA (do plano
        // assinado) vao para o registro da troca ANTES do envio. Antes, so depois da resposta: o app fechado no meio (ou a
        // resposta incerta) deixava o registro sem id, e a retomada perguntava "Criar a ordem nova?" com a primeira ja criada.
        //
        // Auditoria 4 de 17/12/2026: esses ids sao a trava contra a ordem em dobro depois de o app reabrir, entao a gravacao
        // recusada segura o envio (antes era engolida e a ordem saia sem a trava gravada). Fica antes da fila de nonces: recusada,
        // nada foi anotado em lugar nenhum e nada sai; a revisao volta e o dono envia de novo. Gravada e a fila recusada logo
        // abaixo, fica o mesmo estado do app fechado antes do envio (a retomada confere a presenca pelos ids antes de perguntar).
        // Auditoria de 17/12/2026, M2: no XRP Ledger e na Stellar o id da tentativa e o hash da transacao que cria a oferta, com o
        // limite de tempo dela (`LimitRenewal.attemptIDs(plan:signed:)`): a retomada pergunta a rede se ela entrou antes de
        // perguntar "Criar a ordem nova?" (antes nada era anotado, e uma primeira que entrou virava uma segunda oferta).
        let attemptedIDs = LimitRenewal.attemptIDs(plan: plan, signed: signed)
        // Auditoria de 17/12/2026, A-I4: um plano de que nao sai nenhum id de ordem nova nao grava trava nenhuma, e a ordem
        // sairia sem ela: e recusado como a gravacao recusada (na EVM com a ordem EIP-712, e no XRP Ledger e na Stellar).
        // Auditoria de 18/12/2026, F1, e auditoria 6, I3: as tentativas anteriores do registro foram conferidas ANTES de assinar
        // (`checkEarlierAttempts`, em `confirm`). Aqui, a conferencia barata: o registro segue na mesma tentativa conferida. Sem a
        // conferencia feita nesta tela, ou com outra tentativa anotada depois dela (outra tela, o lote), nada sai e o dono confere de
        // novo. So na primeira tentativa desta tela: depois dela as gravadas incluem a propria, e o "Enviar de novo" manda os mesmos
        // bytes.
        if case .limit = kind, cancelled, !resending, !ownAttemptNoted, let old = item.cancelFirst?.order {
            guard let checked = earlierChecked, checked == Self.attemptKey(storedReplacement(old)) else {
                earlierChecked = nil
                self.error = String(localized: "Não deu para confirmar na rede se a tentativa anterior criou a ordem nova. Nada foi enviado; confira de novo daqui a pouco.")
                stage = unsureSigned == nil ? .review : .unsure
                return
            }
        }
        if case .limit = kind, cancelled, let old = item.cancelFirst?.order, LimitRenewal.attemptIDsRequired(plan, signed: signed) {
            do {
                guard !attemptedIDs.isEmpty else { throw ReplacementAttemptUnrecorded() }
                try LimitRenewalCenter.shared.noteAttempt(oldOrderID: old.id, ids: attemptedIDs, session: session)
                ownAttemptNoted = true
            } catch {
                if error is ReplacementAttemptUnrecorded {
                    // Sem id da ordem nova (o plano), ou sem o registro da troca desta antiga (F1, 18/12/2026: tirado por outra tela,
                    // pelo "Desistir", ou pela conferencia que achou a nova criada): nada foi anotado e nada sai, como o
                    // `.semRegistro` do Android. No "Enviar de novo" a primeira tentativa pode ter saido: o texto do Android para ele.
                    // Revisao das trocas de 18/12/2026, item 1: com os ids, a recusa so quer dizer que o registro saiu (outro caminho
                    // pode ter criado a ordem nova): nada de "monte a ordem de novo", e sim o que conferir antes de criar outra.
                    self.error = resending || unsureSigned != nil
                        ? String(localized: "O envio parou antes desta ordem. A retomada confere antes de enviar.")
                        : attemptedIDs.isEmpty
                            ? String(localized: "Não foi possível identificar a ordem para registrar a tentativa. Nada foi enviado; monte a ordem de novo.")
                            : Self.replacementRecordLeft
                } else {
                    // No "Enviar de novo" a primeira tentativa pode ter saido: ai nao se diz que nada foi enviado.
                    self.error = ([String(localized: "Não foi possível registrar a tentativa neste iPhone. Libere espaço e tente de novo.")]
                                  + (resending || unsureSigned != nil ? [] : [String(localized: "Nada foi enviado.")])).joined(separator: " ")
                }
                stage = unsureSigned == nil ? .review : .unsure
                return
            }
        }
        // A troca imediata fora da EVM fica anotada antes de os bytes sairem, como o envio (`UnsureSend`, caca de bugs de
        // 19/12/2026): se a resposta nao vier, ou o app morrer no meio, a Atividade mostra a linha em "Pendentes" e a conta nao
        // monta outra troca por cima dela. Sem o registro gravado nada sai. O "Enviar de novo" grava o mesmo (o mesmo id), e o
        // registro de antes segue valendo se a gravacao nova falhar. Na EVM nada e gravado aqui: a fila de nonces, abaixo,
        // segura a conta (e fora da EVM ela nao grava nada, entao as duas nunca se cruzam).
        var unsure: UnsureSend?
        if case .swap(let request, _) = kind, let wallet = session.metadata.wallets.first(where: { $0.id == plan.walletID }),
           let account = wallet.account(item.chain) {
            // c-214: o prazo dos bytes vai junto (Solana, XRP Ledger, Stellar): a conta solta com a prova da rede de que a troca
            // nao entra mais, e nao 30 minutos depois.
            let window: SigningWindow = wallet.isCold ? .coldDevice : .immediate
            let sendEngine = SendEngines.engine(for: item.chain)
            let bound = await sendEngine?.unsureBound(for: plan, signed: signed, window: window)
            unsure = UnsureSends.swap(wallet: wallet.id, chain: item.chain, address: account.address, signed: signed, sold: request.sell,
                                      amount: request.amountIn, bought: request.buy,
                                      context: sendEngine?.unsureContext(for: plan, window: window), bound: bound)
        }
        // Auditoria de 19/12/2026, L1: a troca numa rede que grava o registro, e o registro que nao deu para montar (a carteira ou a
        // conta que sumiu no meio, os bytes sem id): o mesmo que o registro nao gravado, e nada sai.
        let unrecorded = isSwap && UnsureSends.applies(to: item.chain) && unsure == nil
        if unrecorded || unsure.map({ !UnsureSendLedger.record(session, $0) }) == true {
            error = String(localized: "Não foi possível montar agora. Tente de novo.")
            stage = unsureSigned == nil ? .review : .unsure
            return
        }
        // A fila de nonces ANTES de qualquer outra anotacao e de qualquer envio (B3, revisao final de 08/12/2026): a gravacao
        // recusada nao e mais engolida. Sem ela nada sai, e nada mais e gravado (o registro da 1inch, o da troca de ordem).
        // (A unica anotacao antes dela e a da tentativa da etapa 2, acima; fora da EVM, tambem a da troca sem resposta.)
        // Auditoria de 17/12/2026, L8: a carteira do plano assinado, e nao a aberta agora (depois de uma espera, podia ser outra).
        if let wallet = session.metadata.wallets.first(where: { $0.id == plan.walletID }), let account = wallet.account(item.chain) {
            // A troca imediata na Ethereum sai pela rota privada (protecao de MEV), e a poda espera mais por ela. A
            // "em partes" e da CoW: a autorizacao e o embrulho dela saem pela publica.
            var swapOnEthereum = false
            if case .swap(let request, _) = kind { swapOnEthereum = item.chain.evmChainID == 1 && !request.inParts }
            // O cancelamento da 1inch na Ethereum tambem sai pela rota privada (revisao de 07/12/2026).
            if case .cancel(let order, .onchain) = kind, order.venue == .oneInch { swapOnEthereum = item.chain.evmChainID == 1 }
            guard NonceQueue.record(session, wallet: wallet.id, chain: item.chain, address: account.address, plan: plan, signed: signed,
                                    sells: soldAsset?.id, privately: swapOnEthereum) else {
                error = String(localized: "Não foi possível montar agora. Tente de novo.")
                stage = unsureSigned == nil ? .review : .unsure
                return
            }
        }
        // O registro da ordem da 1inch (e, nas duas, o das gemeas), gravado aqui, destravado e antes de qualquer envio: a
        // lista e o cancelamento na rede saem dele sem a API da 1inch, e o app travado no meio do envio nao o deixa so na
        // memoria (revisao de seguranca de 07/12/2026). A gravacao recusada nao segura o envio: a tela de concluida avisa.
        var recordNotSaved = false
        // Gravado como nao enviado (`markedUnsent`, 14/12/2026): vale enquanto este envio esta em curso, e passa a enviado
        // logo antes do POST a 1inch (`beforeOneInch`, abaixo). O app morto antes disso nao deixa uma ordem que ninguem recebeu.
        if let unsent = signing?.markedUnsent {
            do { try DualLimitTwinStore.addSigning(unsent, chain: plan.chain, session: session) } catch {
                recordNotSaved = true
                // Ate gravar, o registro vale da memoria (`OneInchSigningMemory`, o mesmo do Android): sem ele a da CoW
                // apareceria como uma ordem simples, com o Editar, enquanto a da 1inch vive (pentest final de 07/12/2026).
                OneInchSigningMemory.shared.remember(unsent, chain: plan.chain)
            }
        }
        // A carteira com passphrase fica fora dos avisos de ordem, decidido aqui, antes de enviar, pela carteira do
        // plano: travado durante o envio, a carteira escolhida vira nil, e `nil != true` acompanhava a ordem dela
        // (sexta passada da auditoria de 03/11/2026). Sem a carteira, fica de fora.
        // A fria (so na sessao) fica fora dos avisos, como a carteira com passphrase.
        let orderNotices = session.metadata.wallets.first(where: { $0.id == plan.walletID })?.silentWallet == false
        // M4 (08/12/2026): editando ou renovando, o registro da troca vai para a lista cifrada ANTES de o cancelamento sair.
        // Gravacao recusada: o cancelamento nao e enviado, e a ordem antiga continua aberta.
        if item.cancelFirst != nil, !cancelled, case .cancel(let old, let via) = kind, case .limit(let next) = item.kind {
            do {
                savedReplacementAt = try LimitRenewalCenter.shared.saveReplacement(
                    next: next, old: old, cancelTransaction: via == .onchain ? signed.last?.id : nil, renew: item.renewLimit,
                    ownSavedAt: savedReplacementAt, session: session)
            } catch {
                // Pentest de 15/12/2026, N1: a troca em curso de outra tela tem o texto proprio; o resto, o de sempre.
                let text = (error as? LocalizedError)?.errorDescription
                refusedReason = text == LimitReplacements.inProgress ? text : LimitReplacements.notSaved
                refusedNotes = []
                refusedOrder = nil
                stage = .refused
                return
            }
        }
        // O passo do envio da ordem limite (`LimitSubmitProgress`): o motor avisa, na ordem, e a tela de envio mostra.
        sendProgress = nil
        let (progressUpdates, progressSink) = AsyncStream.makeStream(of: LimitSubmitProgress.self)
        Task { for await step in progressUpdates { sendProgress = step } }
        defer { progressSink.finish() }
        // O "Cancelar" so na ordem limite nova (nem no reenvio, nem na etapa 2 da edicao ou da renovacao: a antiga ja foi
        // cancelada, e parar ali deixaria o dono sem a antiga e sem a nova).
        let stop: LimitSubmitStop? = isLimit && !resending && item.cancelFirst == nil && item.resumeFrom == nil && !cancelled ? LimitSubmitStop() : nil
        sendStop = stop
        stopAccepted = false
        defer { sendStop = nil }
        stage = .sending
        do {
            if !isCancel { VoiceGate.shared.noteSendTransmitted(session: session) }
            // A marca de que esta carteira usou a 1inch nesta rede, logo antes de a ordem sair para ela: dali em diante a lista
            // de ordens pergunta a 1inch por esta conta (pentest de 29/11/2026).
            let session = self.session, walletID = plan.walletID, chain = plan.chain
            // F2: travou (ou travou e destravou) enquanto a ordem esperava a vez da 1inch: a parte da 1inch nao sai do aparelho.
            let sameSession: @Sendable () async -> Bool = {
                await MainActor.run { session.phase == .unlocked && session.lockEpoch == sendEpoch }
            }
            // Bug hunt L8 (17/12/2026): a base guardada com o cancelamento da 1inch, lida ANTES do envio (o envio a consome).
            // A referencia de reserva abaixo (a resposta sem `oneInchCancels`) grava esta base, e nao nil: a troca de uma ordem
            // da 1inch so segue com a base da prova.
            var storedCancelBase: OneInchCancelBase?
            if case .cancel(let order, _) = kind, order.venue == .oneInch {
                storedCancelBase = await engine.oneInchCancelBase(plan: plan)
            }
            let submission = try await engine.submit(signed, plan: plan, oneInchGate: {
                await MainActor.run { () -> Bool in
                    session.whenUnlocked { $0.noteOneInchUsed(wallet: walletID, chain: chain) }
                    // A ordem da 1inch vai sair agora: o registro passa a enviado ANTES do POST (14/12/2026). Recusada a
                    // gravacao (travado no meio do envio, disco), a ordem NAO vai a 1inch (revisao de 14/12/2026): nas duas,
                    // fica so na CoW; so na 1inch, a recusa certa de que nao saiu. Nenhuma ordem chega a 1inch sem a marca
                    // gravada.
                    guard let sent = signing?.markedAttempted else { return true }
                    do {
                        try DualLimitTwinStore.addSigning(sent, chain: chain, session: session)
                        return true
                    } catch {
                        return false
                    }
                }
            }, stillSameSession: sameSession, progress: { progressSink.yield($0) }, stop: stop)
            // A rede aceitou: o registro da troca sem resposta sai, e a linha que um envio anterior sem resposta deixou em
            // "Pendentes" perde a nota ate a leitura da rede trazer a de verdade.
            if let unsure {
                UnsureSendLedger.remove(session, hash: unsure.hash, wallet: unsure.wallet, chainID: unsure.chainID)
                ActivityFeed.shared.settleSent(hash: unsure.hash, wallet: unsure.wallet, status: .pending(nil))
            }
            ids = submission.ids
            // A ordem da 1inch (e, nas duas, as gemeas): ja gravada antes do envio; de novo, inteira (o registro da 1inch e o
            // das gemeas), so se aquela gravacao falhou. Recusada de novo, a nota fica (revisao de 07/12/2026).
            // Nas duas com a trava recusada (a parte da 1inch nao saiu do aparelho, `oneInchLeftDevice` falso): o registro
            // gravado antes como nao enviado sai, e nada e gravado como enviado. Pentest de 15/12/2026, N5: a remocao recusada
            // (travado) vai para o proximo destravar (`dropUnsentOneInch`). O registro pode ja estar gravado como tentado (a
            // trava grava a marca antes do POST, e o `notSent` do primeiro envio vem depois dela): ai `neverSent` nao o
            // esconde, e so a remocao tira da lista uma ordem que ninguem recebeu.
            if let signing, !(await engine.oneInchLeftDevice(plan: plan)) {
                _ = await dropUnsentOneInch(signing, plan: plan, engine: engine)
                recordNotSaved = false
            } else if recordNotSaved || (submission.twin != nil && signing?.twin == nil) {
                do {
                    // O envio voltou: a ordem da 1inch ja foi tentada (`markedAttempted`, 14/12/2026).
                    if let signing { try DualLimitTwinStore.addSigning(signing.markedAttempted, chain: plan.chain, session: session) }
                    if let twin = submission.twin, signing?.twin == nil { try DualLimitTwinStore.add(twin, session: session) }
                    recordNotSaved = false
                    if let signing { OneInchSigningMemory.shared.forget(hash: signing.record.orderHash) }
                } catch {
                    recordNotSaved = true
                    // Recusada duas vezes: fica na memoria (a lista e a edicao leem dela) e na fila do proximo destravar; a
                    // lista tenta gravar de novo a cada leitura (`DualLimitTwinStore.saveUnsaved`).
                    if let signing {
                        OneInchSigningMemory.shared.remember(signing.markedAttempted, chain: plan.chain)
                        DualLimitTwinStore.saveUnsaved(session: session)
                    }
                }
            }
            // O cancelamento da 1inch: a transacao e a base no registro, para a prova (a renovacao e o vigia). A gravacao
            // recusada vira nota; a copia na memoria vale ate o app fechar (revisao de 07/12/2026).
            var cancelNotSaved = false
            if case .cancel(let order, _) = kind, order.venue == .oneInch {
                var sent = submission.oneInchCancels
                if sent.isEmpty, let transaction = ids.last, let hash = Hex.decode(order.id), hash.count == 32 {
                    sent = [OneInchCancelReference(orderHash: hash, transaction: transaction, base: storedCancelBase)]
                }
                oneInchCancelSent = sent
                for reference in sent {
                    do { try DualLimitTwinStore.noteOneInchCancel(reference, session: session) } catch { cancelNotSaved = true }
                }
            }
            // O cancelamento da CoW na rede: a transacao e a base, para a prova de que a ordem nao executou antes (a etapa 2
            // da edicao, por esta copia, e o vigia das gemeas, pelo registro), o mesmo do Android.
            if case .cancel(let order, _) = kind, order.venue == .cow, !submission.cowCancels.isEmpty {
                cowCancelSent = submission.cowCancels
                if item.cancelFirst != nil, let reference = submission.cowCancels.first {
                    LimitRenewalCenter.shared.noteReplacementCoWCancel(oldOrderID: order.id, reference: reference, session: session)
                }
                for reference in submission.cowCancels {
                    do { try DualLimitTwinStore.noteCoWCancel(reference, session: session) } catch { cancelNotSaved = true }
                }
            }
            doneNote = ([submission.note, recordNotSaved ? DualLimitTexts.recordNotSaved : nil, cancelNotSaved ? DualLimitTexts.cancelNotSaved : nil]
                        + proofNotes).compactMap { $0 }.joined(separator: "\n\n")
            if doneNote?.isEmpty == true { doneNote = nil }
            refusedOrder = submission.signedOrder
            // A ordem nas duas: o registro das gemeas, para a lista e o aviso do segundo plano.
            if let twin = submission.twin {
                if orderNotices { Task { await LimitOrderWatch.shared.trackTwin(twin, epoch: noticeEpoch) } }
            }
            unsureSigned = nil
            // Saiu: o que fica anotado vale mesmo que o app tenha travado durante o envio.
            switch kind {
            case .swap(let request, _): session.whenUnlocked { TradedAssets.remember([request.sell, request.buy], session: $0, wallet: plan.walletID) }
            case .limit(let request): session.whenUnlocked { TradedAssets.remember([request.sell, request.buy], session: $0, wallet: plan.walletID) }
            // O cancelamento saiu: a ordem sai da lista ate a rede responder. Os avisos de executada e de
            // vencimento so saem com o cancelamento na cadeia confirmado (`settleCancellations`, ou a ordem
            // que some da lista); falhou, a ordem volta.
            case .cancel(let order, let via):
                OpenOrdersBook.shared.markCancelling(order.id, transaction: via == .onchain ? ids.last : nil, chain: order.chain,
                                                     wallet: plan.walletID)
            }
            // A ordem nova saiu: o registro da troca em curso sai junto.
            // M3: os ids da nova vao junto, para ela nunca passar por nova de outra troca (o "Renovar todas" com ordens iguais).
            if case .limit = kind, cancelled, let old = item.cancelFirst?.order {
                LimitRenewalCenter.shared.forgetReplacement(oldOrderID: old.id, newIDs: ids, session: session)
            }
            // O refazer quando vencer, a linha do "Criar de novo" e os avisos: o mesmo caminho da ordem criada por uma tentativa
            // anterior (I2 da auditoria 6, `checkEarlierAttempts`).
            if case .limit(let request) = kind {
                finishCreated(ids: ids, request: request, renewal: plan, walletID: plan.walletID, orderNotices: orderNotices,
                              noticeEpoch: noticeEpoch)
            }
            // Edicao: o cancelamento saiu; a etapa 2 monta a ordem nova na mesma tela, depois de ele
            // confirmar na rede (o pedido a CoW fora da cadeia nao tem transacao para esperar).
            if item.cancelFirst != nil, !cancelled, case .cancel(let order, let via) = kind {
                cancelSent = true
                OpenOrdersBook.shared.markCancelling(order.id)
                if via == .onchain, let transaction = ids.last {
                    stage = .waitingCancel
                    // M3: a espera pergunta so com a carteira da ordem aberta (o envio ja conta no intervalo). Ela saiu: o texto de
                    // voltar a ela, e o registro da troca retoma o cancelamento e a ordem nova la.
                    let orderWallet = plan.walletID
                    let outcome = await CancellationWait.untilConfirmed(transaction, chain: item.chain, stillWanted: {
                        await MainActor.run { WalletSwitchGap.isOpen(orderWallet, in: session) }
                    })
                    if case .timedOut = outcome, stopForEditWallet() { return }
                    switch outcome {
                    case .confirmed: break
                    case .failed(let reason):
                        // A transacao do cancelamento falhou: a ordem antiga continua aberta, e nada novo e montado.
                        OpenOrdersBook.shared.unmarkCancelling(order.id)
                        LimitRenewalCenter.shared.forgetReplacement(oldOrderID: order.id, session: session)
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
                        // M3: a espera solta depois do prazo pergunta so com a carteira da ordem aberta, contada no intervalo da troca
                        // de carteira; ela saiu ou o app travou: para, e o registro da troca retoma na carteira da ordem.
                        Task {
                            let pass = WalletSwitchGap.shared.sending(session.metadata.wallets.first { $0.id == orderWallet })
                            let confirmed = await CancellationWait.untilConfirmed(transaction, chain: item.chain, stillWanted: {
                                await MainActor.run { WalletSwitchGap.isOpen(orderWallet, in: session) }
                            })
                            WalletSwitchGap.shared.ended(pass)
                            guard case .confirmed = confirmed, stage == .unsure, !cancelled else { return }
                            await countedInGap { await afterCancel(order) }
                        }
                        return
                    }
                }
                await afterCancel(order)
                return
            }
            stage = .done
            portfolio.show(session.selectedWallet, session: session, force: true)
        } catch let refusal as TradeRefusedForSure where refusal.sessionChanged {
            // Auditoria 2 de 17/12/2026, item 5: o motor conferiu a sessao logo antes de a ordem so da CoW ir ao livro, e o app
            // tinha travado depois do toque: nada saiu do aparelho. O mesmo fim do travar antes do envio (acima): a revisao volta
            // com o aviso, e o dono envia de novo destravado. Nunca a tela de recusa (nao e recusa de vez). Os ids tentados ficam
            // no registro da troca: a retomada confere a presenca antes de enviar de novo.
            //
            // Auditoria 3 de 17/12/2026 (L-B): o motor confere a sessao antes de CADA transmissao (tambem antes da autorizacao) e
            // de todo envio ao livro. As assinadas que nunca sairam (`unbroadcast`) saem da fila de nonces; o que ja tinha saido
            // (a autorizacao, o embrulho) vem nas notas do motor e e dito junto: nada foi enviado so quando nao ha nota.
            //
            // Auditoria 4 de 17/12/2026, INFO d: a troca (agregador e CoW) tambem recebe a conferencia da sessao, e a trava vem
            // com o texto do Kit para a troca (`EVMTradeEngine.lockedSwap`): o mesmo fim (a revisao volta), com o texto dela.
            releaseUnbroadcast(refusal.unbroadcast, plan: plan)
            _ = await dropUnsentOneInch(signing, plan: plan, engine: engine)
            // L2 (auditoria de 19/12/2026): nada saiu nesta tentativa; na primeira, o registro da troca sem resposta sai junto.
            if firstAttempt, let unsure { dropUnsure(unsure) }
            //
            // Auditoria 4 de 17/12/2026: no "Enviar de novo" (ou com a tela ja no incerto), a primeira tentativa pode ter sido
            // aceita: o aviso nunca diz que nada foi enviado (nem o da troca, que diz que ela nao foi), so o do meio do envio.
            let mayHaveLeftBefore = resending || unsureSigned != nil
            if mayHaveLeftBefore {
                error = ([String(localized: "O app travou no meio do envio. O que não tinha saído não foi enviado; destrave e tente de novo.")]
                         + refusal.notes).joined(separator: " ")
            } else if case .swap = kind {
                error = ([refusal.reason] + refusal.notes).joined(separator: " ")
            } else {
                error = ([refusal.notes.isEmpty
                          ? String(localized: "O app travou antes do envio. Nada foi enviado; destrave e tente de novo.")
                          : String(localized: "O app travou no meio do envio. O que não tinha saído não foi enviado; destrave e tente de novo.")]
                         + refusal.notes).joined(separator: " ")
            }
            stage = unsureSigned == nil ? .review : .unsure
        } catch let refusal as TradeRefusedForSure where unsure != nil {
            // Auditoria de 19/12/2026, M1 e L2: a troca fora da EVM que o motor prova que nao saiu (os bytes que nao conferem, a
            // simulacao recusada por todos os provedores da Solana, o XRP Ledger antes do primeiro byte ou com o primeiro passo
            // recusado de vez). Na primeira tentativa, o registro da troca sem resposta sai (antes a conta ficava presa 30 minutos
            // ou mais por uma troca que nunca saiu) e a tela volta a revisao com o motivo. No "Enviar de novo", ou com a tela ja
            // no incerto, a primeira pode ter entrado (a simulacao recusa justamente por isso): o registro fica, e a tela segue no
            // incerto, sem dizer que nada foi enviado.
            if firstAttempt, let unsure {
                dropUnsure(unsure)
                ids = []
                unsureSigned = nil
                unsureDetail = nil
                error = ([refusal.reason] + refusal.notes).joined(separator: " ")
                stage = .review
            } else {
                ids = signed.map(\.id)
                unsureSigned = signed
                unsureDetail = String(localized: "Não foi possível confirmar a transmissão. Confira a Atividade antes de enviar de novo.")
                stage = .unsure
                noteUnsure(unsure)
            }
        } catch let refusal as TradeRefusedForSure {
            // Auditoria 3 (L-B): as assinadas que o motor nunca transmitiu saem da fila de nonces.
            releaseUnbroadcast(refusal.unbroadcast, plan: plan)
            // O cancelamento da etapa 1 recusado: a ordem antiga continua, e o registro da troca sai.
            if item.cancelFirst != nil, !cancelled, case .cancel(let old, _) = kind {
                LimitRenewalCenter.shared.forgetReplacement(oldOrderID: old.id, session: session)
            }
            // A ordem nova recusada de vez: os ids tentados saem do registro da troca, e a retomada volta a perguntar.
            if case .limit = kind, cancelled, let old = item.cancelFirst?.order {
                LimitRenewalCenter.shared.clearAttempt(oldOrderID: old.id, ids: attemptedIDs, session: session)
            }
            let dropNotes = await dropUnsentOneInch(signing, plan: plan, engine: engine)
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
                : [String(localized: "O pedido de cancelamento da ordem anterior foi aceito pela CoW. Confira em Ordens abertas.")]) + dropNotes
            refusedOrder = refusal.signedOrder
            // O dono cancelou antes de a ordem ir a um livro: o mesmo fim da recusa certa, com o titulo dele.
            refusedTitle = refusal.stoppedByOwner ? String(localized: "Envio cancelado") : nil
            if let order = refusal.signedOrder { watchRefused(order, walletID: plan.walletID, notices: orderNotices, epoch: noticeEpoch) }
            // Os ativos ficam lembrados: a ordem guardada mostra nome e casas mesmo depois de sair do saldo.
            if case .limit(let request) = kind { session.whenUnlocked { TradedAssets.remember([request.sell, request.buy], session: $0, wallet: plan.walletID) } }
            stage = .refused
        } catch let uncertain as TradeSubmissionUncertain {
            let dropNotes = await dropUnsentOneInch(signing, plan: plan, engine: engine)
            // A ordem assinada saiu para a CoW sem resposta certa: o mesmo incerto, mais o que ja entrou
            // na rede, o acompanhamento e o cancelamento na cadeia (segunda passada da auditoria de 03/11/2026).
            ids = signed.map(\.id)
            unsureSigned = signed
            unsureDetail = uncertain.detail
            refusedNotes = uncertain.notes + dropNotes
            refusedOrder = uncertain.signedOrder
            watchRefused(uncertain.signedOrder, walletID: plan.walletID, notices: orderNotices, epoch: noticeEpoch)
            if case .limit(let request) = kind { session.whenUnlocked { TradedAssets.remember([request.sell, request.buy], session: $0, wallet: plan.walletID) } }
            stage = .unsure
            noteUnsure(unsure)
        } catch {
            refusedNotes = await dropUnsentOneInch(signing, plan: plan, engine: engine)
            ids = signed.map(\.id)
            unsureSigned = signed
            unsureDetail = (error as? LocalizedError)?.errorDescription
            stage = .unsure
            noteUnsure(unsure)
        }
    }

    /// A troca fora da EVM que com certeza nao saiu (auditoria de 19/12/2026, M1 e L2): o registro gravado antes do envio sai, e a
    /// linha que ele punha em "Pendentes" tambem. Travado no meio, `remove` deixa para o destravar.
    private func dropUnsure(_ unsure: UnsureSend) {
        UnsureSendLedger.remove(session, hash: unsure.hash, wallet: unsure.wallet, chainID: unsure.chainID)
        ActivityFeed.shared.dropSent(hash: unsure.hash, wallet: unsure.wallet)
    }

    /// A troca sem resposta ja aparece em "Pendentes", como o envio: o registro gravado antes do envio fica, e a tela oferece
    /// fechar e acompanhar na Atividade.
    private func noteUnsure(_ unsure: UnsureSend?) {
        guard let unsure, session.phase == .unlocked else { return }
        ActivityFeed.shared.noteSent(unsure.entry(unanswered: UnsureSendLedger.note), wallet: unsure.wallet)
    }

    /// Auditoria 3 de 17/12/2026 (L-B): as transacoes assinadas que o motor nunca transmitiu (`TradeRefusedForSure.unbroadcast`)
    /// saem da fila de nonces, ja ou no proximo destravar (o mesmo do lote, `RenewBatchDependencies.releaseNonces`).
    private func releaseUnbroadcast(_ ids: [String], plan: SigningPlan) {
        guard !ids.isEmpty else { return }
        let walletID = plan.walletID, chain = item.chain
        session.whenUnlocked { session in
            guard let wallet = session.metadata.wallets.first(where: { $0.id == walletID }), let account = wallet.account(chain) else { return }
            for id in ids { NonceQueue.forget(session, wallet: walletID, chain: chain, address: account.address, hash: id) }
        }
    }

    /// A da 1inch antiga encerrada na rede com a prova (`CancellationWait.untilOneInchClosed`): espera o bloco do cancelamento
    /// ficar definitivo, com o texto da espera na tela. A prova lida agora vai ao registro; a gravacao recusada vira nota (a
    /// copia na memoria vale ate o app fechar). Devolve se a prova esta lida.
    private func checkOneInchClosed(_ engine: any TradeEngine, account: DerivedAccount, slot: UInt64,
                                    cancel: OneInchCancelReference?) async throws -> Bool {
        defer { waitingFinal = false }
        // Re-auditoria de 16/12/2026, N1 e N2: a Escalibur Cold espera o bloco definitivo (a politica de antes), com o texto dela.
        let provedNow = try await CancellationWait.untilOneInchClosed(engine, account: account, slot: slot, cancel: cancel,
                                                                      strictFinality: signsOnCold, waiting: {
            await MainActor.run { waitingFinal = true }
        }, stillWanted: { await MainActor.run { editWalletOpen } })
        if provedNow, let cancel {
            do { try DualLimitTwinStore.noteOneInchProved(hash: cancel.hashText, session: session) } catch {
                if !proofNotes.contains(DualLimitTexts.proofNotSaved) { proofNotes.append(DualLimitTexts.proofNotSaved) }
            }
        }
        return provedNow || cancel?.proved == true
    }

    /// A ordem antiga da CoW cancelada na rede com a prova de que nao executou antes (`CancellationWait.untilCoWCancelled`):
    /// espera o bloco do cancelamento ficar definitivo, com o texto da espera na tela. A prova lida vai ao registro das
    /// gemeas, se a ordem tem um. Devolve se a prova esta lida.
    private func checkCoWCancelled(_ engine: any TradeEngine, account: DerivedAccount, cancel: CoWCancelReference?,
                                   shownSold: BigUInt) async throws -> Bool {
        defer { waitingCoWFinal = false }
        let provedNow = try await CancellationWait.untilCoWCancelled(engine, account: account, cancel: cancel, shownSold: shownSold,
                                                                     strictFinality: signsOnCold, waiting: {
            await MainActor.run { waitingCoWFinal = true }
        }, stillWanted: { await MainActor.run { editWalletOpen } })
        if provedNow, let cancel { DualLimitTwinStore.noteCoWProved(uid: cancel.uidText, session: session) }
        return provedNow || cancel?.proved == true
    }

    /// O envio parou antes de a ordem da 1inch sair do aparelho (a autorizacao falhou, a CoW recusou a dela): o registro
    /// gravado antes do envio sai, para a lista nao mostrar uma ordem que ninguem recebeu. O "Enviar de novo" grava outra vez.
    /// Sem saber se saiu, fica.
    /// A remocao recusada (travado, gravacao falhou) volta como nota para a tela (revisao de 07/12/2026).
    private func dropUnsentOneInch(_ signing: OneInchSigning?, plan: SigningPlan, engine: any TradeEngine) async -> [String] {
        guard let signing, !(await engine.oneInchLeftDevice(plan: plan)) else { return [] }
        do {
            try DualLimitTwinStore.removeUnsent(signing, session: session)
            return []
        } catch {
            // Pentest de 15/12/2026, N5: a remocao fica na fila do proximo destravar (a da carteira do plano).
            let walletID = plan.walletID
            session.whenUnlocked { session in
                guard session.metadata.wallets.contains(where: { $0.id == walletID }) else { return }
                try? DualLimitTwinStore.removeUnsent(signing, session: session)
            }
            return [DualLimitTexts.unsentRecordNotRemoved]
        }
    }

    /// Edicao: o cancelamento da ordem antiga confirmou (ou foi o pedido a CoW, que nao tem transacao);
    /// a etapa 2 monta a ordem nova na mesma tela.
    /// Depois do cancelamento: na edicao, a etapa 2 na mesma tela; na fase A do "Renovar todas", para aqui.
    private func afterCancel(_ order: OpenOrder) async {
        if item.renewPhaseA {
            stage = .done
            return
        }
        await continueEdit(after: order)
    }

    private func continueEdit(after order: OpenOrder) async {
        // Auditoria de 17/12/2026, item 2: a etapa 2 continua sozinha depois de o cancelamento confirmar, tambem com a tela ja
        // fechada (o travar fecha o fluxo; o "Fechar mesmo assim" tambem). Se nesse meio o dono trocou de carteira ou travou, a
        // nova nao e montada com a carteira aberta: nada sai, e o registro fica para a pergunta na volta a carteira da ordem.
        if stopForEditWallet() { return }
        // M3 (revisao final de 08/12/2026): a etapa 2 da mesma sessao compara o preco da ordem nova com o de agora. Abaixo de
        // metade do mercado, para aqui (o registro fica para a pergunta, que manda criar de novo pela troca).
        if case .limit(let next) = item.kind {
            let price = { (asset: Asset) in asset.coingeckoID.flatMap { portfolio.firmQuote(coingeckoID: $0)?.price } }
            let check = LimitResumeCheck.of(amountIn: next.amountIn, minimumOut: next.minimumOut, sellDecimals: next.sell.decimals,
                                            buyDecimals: next.buy.decimals, sellPrice: price(next.sell), buyPrice: price(next.buy))
            let text = check.text(sell: next.sell.symbol, amount: Fmt.crypto(next.amountIn, decimals: next.sell.decimals, symbol: "", style: .full),
                                  buy: next.buy.symbol, minimum: Fmt.crypto(next.minimumOut, decimals: next.buy.decimals, symbol: "", style: .full))
            if check.blocks {
                // A3: a CoW nao foi consultada; quem parou foi o app. E a antiga JA foi cancelada: o "Voltar" avisa quem abriu.
                refusedTitle = String(localized: "A ordem nova não foi criada")
                refusedReason = text
                refusedNotes = []
                refusedOrder = nil
                cancelled = true
                stage = .refused
                return
            }
            // C2: abaixo do mercado de agora, sem ser a metade: o mesmo aviso com a porcentagem e o aceite explicito que a retomada
            // tem ("Criar mesmo assim"). Sem ele, a ordem nova nao e montada.
            // Baixo 6 do fecho de 08/12/2026: sem preco de mercado agora (`.unknown`), o mesmo aceite, como na retomada.
            if check.needsConsent, !belowAccepted {
                belowMarket = (text, order)
                return
            }
        }
        Task { await LimitOrderWatch.shared.forget(order.id) }
        cancelled = true
        plan = nil
        ids = []
        unsureSigned = nil
        portfolio.show(session.selectedWallet, session: session, force: true)
        await makePlan()
    }

    /// Auditoria de 17/12/2026, item 2: a carteira da etapa 2 e a do pedido da ordem nova (a da ordem editada), nunca a que
    /// esta aberta agora. Outra aberta, ou o app travado: nada e lido nem enviado (nem a conferencia de controle, nem a poda dos
    /// nonces, nem as provas do cancelamento de outra carteira ao lado dos dados da ordem), a tela diz para onde voltar, e o
    /// registro da troca fica para a pergunta "Criar a ordem nova?" na carteira da ordem. `true`: parou.
    private func stopForEditWallet() -> Bool {
        guard case .limit(let next) = item.kind,
              let away = Self.editWalletAway(order: next.walletID, open: session.phase == .unlocked ? session.selectedWallet?.id : nil,
                                             wallets: session.metadata.wallets) else { return false }
        refusedTitle = String(localized: "A ordem nova não foi criada")
        refusedReason = away
        refusedNotes = []
        refusedOrder = nil
        cancelled = true
        plan = nil
        stage = .refused
        return true
    }

    /// M1: a carteira da ordem nova ainda aberta, com o app destravado (sem mudar a tela). Fora da edicao, sempre.
    private var editWalletOpen: Bool {
        guard case .limit(let next) = item.kind, item.cancelFirst != nil else { return true }
        return WalletSwitchGap.isOpen(next.walletID, in: session)
    }

    /// M1: a montagem que nao vem do envio (a primeira, o "Tentar de novo", a do plano vencido, a etapa 2 que continua depois
    /// de o envio terminar) conta como trafego da carteira aberta, e espera o intervalo depois de outra (`WalletSwitchGap.clear`).
    private func countedInGap(_ body: () async -> Void) async {
        guard session.phase == .unlocked, let wallet = session.selectedWallet else {
            await body()
            return
        }
        guard let pass = await WalletSwitchGap.shared.clear(for: wallet) else { return }
        defer { WalletSwitchGap.shared.ended(pass) }
        await body()
    }

    /// O texto do item 2, ou nil com a carteira da ordem aberta (`open`: a selecionada com o app destravado).
    static func editWalletAway(order wallet: UUID, open: UUID?, wallets: [WalletMeta]) -> String? {
        guard open != wallet else { return nil }
        if let name = wallets.first(where: { $0.id == wallet })?.name {
            return String(localized: "Volte para a carteira \(name) para criar a ordem nova.")
        }
        return String(localized: "Volte para a carteira desta ordem para criar a ordem nova.")
    }

    /// A recusa da CoW: o titulo diz que e a palavra dela, o texto, o motivo exato, e as notas, o que
    /// ja entrou na rede. Com a ordem assinada, o cancelamento na cadeia.
    private var refused: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            Image(systemName: "xmark.circle").font(.system(size: 44)).foregroundStyle(Palette.down)
            // A recusa da 1inch nao e a da CoW: o titulo diz quem recusou (a ordem so da 1inch, ja assinada, pentest B6).
            Text(refusedTitle ?? (refusedOrder?.venue == .oneInch ? String(localized: "A 1inch recusou a ordem")
                 : text(swap: String(localized: "A CoW diz que recusou a ordem"), limit: String(localized: "A CoW diz que recusou a ordem"),
                        cancel: String(localized: "O cancelamento não saiu. A ordem continua aberta."))))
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
                let sendEpoch = session.lockEpoch
                Task { await transmit(signed, plan: plan, engine: engine, sendEpoch: sendEpoch, resending: true) }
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
            // A venda barrada no teste: a troca nao compra, sem caixa de aceite (pedido do dono em 08/12/2026, igual no Android).
            if let refusal = shown.refusesTrade {
                Text(refusal).typeStyle(.note).foregroundStyle(Palette.down).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Space.base)
            }
            if let consent = shown.riskConsent {
                // Sem painel, como a leitura em volta e o aceite da revisao do envio (pedido do dono, 13/12/2026).
                ConsentCheckbox(checked: $accepted, text: consent, surface: .clear, inset: 0)
                    .padding(.top, Space.base)
                    .accessibilityIdentifier("aceite-risco-alto")
            }
        }
    }

    /// A confirmacao espera a leitura (o prazo dela e de 20 s).
    static func waits(_ card: ContractReadingCard?) -> Bool { card == nil || card?.phase == .reading }
    /// Com risco alto, a confirmacao so com o aceite marcado.
    static func blocks(_ card: ContractReadingCard?, accepted: Bool) -> Bool {
        card?.refusesTrade != nil || (card?.riskConsent != nil && !accepted)
    }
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

extension WalletMeta {
    /// A Escalibur Cold desta carteira monta a ordem da 1inch com a FeeTaker (so nela ou nas duas): o firmware 2.13.1.6 ou
    /// mais novo com o lote v2, pelo que o aparelho informou na ultima busca das contas (`ColdBatch.signsOneInch`).
    var coldSignsOneInch: Bool {
        isCold && ColdBatch.signsOneInch(base: coldFirmwareBase, build: coldFirmwareBuild, batchVersion: coldBatchVersion)
    }

    /// A fria que ainda nao monta a 1inch: a ordem limite fica so na CoW (`LimitOrderVenue.options` com `cold`).
    var coldWithoutOneInch: Bool { isCold && !coldSignsOneInch }
}
