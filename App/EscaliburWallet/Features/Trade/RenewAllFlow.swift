import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import SwiftUI

// "Renovar todas" em lote na carteira quente (pedido do dono, 14/12/2026). Uma confirmacao para cancelar (por rede: todas as
// da CoW numa assinatura fora da cadeia, todas as da 1inch numa transacao), a espera das provas, e uma confirmacao para criar
// (ate 20 ordens novas por confirmacao). A Escalibur Cold continua no fluxo de uma ordem por vez (`OpenOrdersView`). Quem
// decide a ordem das coisas e o condutor do Kit (`RenewBatchDriver`); esta tela so mostra cada fase e chama a seguinte.

/// O que a tela mostra, em valores prontos (a demonstracao `-tela renovar-lote` monta os mesmos sem rede).
enum RenewAllScreen: Equatable {
    case loading(String)
    case cancelReview(RenewAllCancelReview)
    case waiting(RenewAllWait)
    case createReview(RenewAllCreateReview)
    case sending(RenewAllSending)
    case summary(RenewAllSummary)
    case failed(String)
}

struct RenewAllLine: Equatable, Identifiable {
    var id: String
    var title: String
    var detail: String
}

struct RenewAllCancelReview: Equatable {
    struct Network: Equatable, Identifiable {
        var id: String
        var name: String
        var cowCancels: Int
        var oneInchCancels: Int
        /// A taxa maxima das transacoes da 1inch, ja formatada; nil sem 1inch.
        var oneInchFee: String?
        var cowCreates: Int
        var oneInchCreates: Int
        var bothCreates: Int
        var twins: Int
        var thirtyDays: Int
        var untouched: Int
    }
    var networks: [Network]
    var skipped: [RenewAllLine]
    var network: String
}

struct RenewAllWait: Equatable {
    struct Network: Equatable, Identifiable {
        var id: String
        var name: String
        var ready: Int
        var waiting: Int
        var gone: Int
    }
    var minutes: Int
    var networks: [Network]
    var notices: [String]
    var cowStillOpen: Int
}

struct RenewAllCreateReview: Equatable {
    struct Order: Equatable, Identifiable {
        var id: String
        var sell: String
        var minimum: String
        var price: String
        var books: String
        var deadline: String
        var needsConsent: Bool
        /// Pentest de 15/12/2026, A4: os avisos do plano desta ordem (`shownInReview`), como na revisao de uma ordem.
        var warnings: [String] = []
    }
    var network: String
    var orders: [Order]
    var excluded: [RenewAllLine]
    /// O texto da marca de preco abaixo de 98% (uma so, listando as ordens); nil sem nenhuma.
    var consentText: String?
    /// O texto da marca "as duas podem executar" (a linha que vai aos dois livros); nil sem nenhuma.
    var doubleText: String?
    var more: Int
}

struct RenewAllSending: Equatable {
    var done: Int
    var total: Int
    var lines: [RenewAllLine]
}

struct RenewAllSummary: Equatable {
    var created: [RenewAllLine]
    var refused: [RenewAllLine]
    var notSent: [RenewAllLine]
    var canRetry: Bool
}

struct RenewAllFlow: View {
    /// Pentest de 15/12/2026, N3: o app travou no meio do envio do lote.
    static let lockedNote = String(localized: "O app travou durante o envio. O que ainda não tinha saído não foi enviado; cada linha diz o que ficou.")
    enum Start: Identifiable {
        case fresh(rows: [OpenOrderRow], books: LimitOrderVenue)
        /// A retomada: as trocas prontas (as antigas, pelo id) abertas pela pergunta "Criar as N ordens novas agora?".
        case resume(oldOrderIDs: [String])

        var id: String {
            switch self {
            case .fresh(let rows, let books): "novo-\(books.rawValue)-\(rows.map(\.id).joined(separator: ","))"
            case .resume(let ids): "retomar-\(ids.joined(separator: ","))"
            }
        }
    }

    let start: Start
    /// So a demonstracao (`-tela renovar-lote`): a tela parada neste estado, sem rede e sem assinar nada.
    var demo: RenewAllScreen?
    let onClose: () -> Void

    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    @Environment(Portfolio.self) private var portfolio
    @State private var screen: RenewAllScreen = .loading(String(localized: "Montando o lote…"))
    @State private var runner: RenewAllRunner?
    @State private var busy = false
    @State private var consent = false
    @State private var doubleAck = false
    @State private var note: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: Space.lg) {
                    content
                    if let note {
                        Text(note).typeStyle(.note).foregroundStyle(Palette.caution)
                            .accessibilityIdentifier("renovar-lote-nota")
                    }
                }
                .padding(.horizontal, Space.gutter)
                .padding(.vertical, Space.base)
            }
            .defaultScrollAnchor(demoAnchor)
            footer
        }
        .background(Palette.void.ignoresSafeArea())
        .task {
            if let demo { screen = demo; return }
            let runner = RenewAllRunner(start: start, session: session, auth: auth, portfolio: portfolio)
            runner.onProgress = { screen = .sending($0) }
            self.runner = runner
            busy = true
            screen = await runner.perform { await $0.begin() }
            busy = false
        }
        .task(id: waitingTick) {
            // A espera: uma passada a cada 15 s enquanto a tela esta na espera (nunca junto de um passo do dono).
            guard demo == nil, case .waiting = screen, let runner else { return }
            try? await Task.sleep(for: RenewBatchDriver.pollInterval)
            guard !Task.isCancelled, case .waiting = screen, !busy else { return }
            busy = true
            let next = await runner.perform { await $0.poll() }
            busy = false
            screen = next
        }
        // Pentest de 15/12/2026, A1: fechar no meio de um passo (a tela some, o app trava) nao solta as trocas ja: o passo em
        // curso termina (o envio nao para no meio), e so entao `RenewAllRunner.close` solta o que o lote tomou.
        .onDisappear { runner?.close() }
        // O app travou: a tela some com a arvore, mas pede ja aqui, sem depender da ordem do `onDisappear` (14/12/2026).
        .onChange(of: session.phase) { _, phase in if phase != .unlocked { runner?.close() } }
        // Arrastar para fechar fica preso enquanto um passo roda, como o X.
        .interactiveDismissDisabled(stepRunning)
    }

    /// A demonstracao com `-rolar-fim` abre rolada ate o fim (as caixas de aceite da criacao, 15/12/2026); fora dela, o alto.
    private var demoAnchor: UnitPoint {
        #if DEBUG
        if demo != nil, DebugDemo.arguments.contains("-rolar-fim") { return .bottom }
        #endif
        return .top
    }

    /// Um passo do lote em curso (montando, cancelando, criando, enviando): o X e o arrastar ficam presos (A1).
    private var stepRunning: Bool {
        if busy { return true }
        switch screen {
        // A demonstracao (`-tela renovar-lote -estado enviando`) mostra o X preso, como o envio de verdade (15/12/2026).
        case .loading, .sending: return true
        default: return false
        }
    }

    /// Muda a cada passada da espera, para a `task` rodar de novo.
    private var waitingTick: String {
        if case .waiting(let wait) = screen { return "espera-\(wait)" }
        return "fora"
    }

    // MARK: Cabecalho e rodape

    private var header: some View {
        HStack {
            Text(title).typeStyle(.heading).foregroundStyle(Palette.ink)
            Spacer()
            Button { close() } label: {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(stepRunning ? Palette.inkMuted : Palette.inkSoft)
                    .frame(width: Height.bar, height: Height.bar)
            }
            .disabled(stepRunning)
            .accessibilityLabel(Text("Fechar"))
            .accessibilityIdentifier("renovar-lote-fechar")
        }
        .padding(.horizontal, Space.gutter)
        .padding(.top, Space.sm)
    }

    private var title: String {
        switch screen {
        case .loading, .failed: String(localized: "Renovar todas")
        case .cancelReview: String(localized: "Cancelar as ordens antigas")
        case .waiting: String(localized: "Aguardando a rede")
        case .createReview: String(localized: "Criar as ordens novas")
        case .sending: String(localized: "Criando as ordens")
        case .summary: String(localized: "Resumo")
        }
    }

    @ViewBuilder
    private var footer: some View {
        ActionFooter {
            switch screen {
            case .cancelReview:
                PrimaryButton(title: String(localized: "Cancelar as ordens"), loading: busy) { act { await $0.confirmCancel() } }
                    .accessibilityIdentifier("renovar-lote-cancelar")
            case .waiting(let wait):
                if wait.cowStillOpen > 0 {
                    SecondaryButton(title: String(localized: "Cancelar na CoW de novo")) { act { await $0.resendCoW() } }
                        .accessibilityIdentifier("renovar-lote-cow-de-novo")
                }
                TertiaryButton(title: String(localized: "Fechar e avisar depois")) { close() }
                    .accessibilityIdentifier("renovar-lote-fechar-espera")
            case .createReview(let review):
                PrimaryButton(title: review.orders.count == 1 ? String(localized: "Criar a ordem nova")
                              : String(localized: "Criar as \(review.orders.count) ordens novas"),
                              enabled: (review.consentText == nil || consent) && (review.doubleText == nil || doubleAck) && !review.orders.isEmpty,
                              loading: busy) {
                    act { await $0.confirmCreate() }
                }
                .accessibilityIdentifier("renovar-lote-criar")
            case .sending:
                PrimaryButton(title: String(localized: "Enviando…"), enabled: false, loading: true) {}
            case .summary(let summary):
                if summary.canRetry {
                    SecondaryButton(title: String(localized: "Tentar de novo")) { act { await $0.retry() } }
                        .accessibilityIdentifier("renovar-lote-tentar-de-novo")
                }
                PrimaryButton(title: String(localized: "Concluir")) { close() }
                    .accessibilityIdentifier("renovar-lote-concluir")
            case .failed:
                PrimaryButton(title: String(localized: "Fechar")) { close() }
            case .loading:
                EmptyView()
            }
        }
    }

    private func act(_ step: @escaping @MainActor (RenewAllRunner) async -> RenewAllScreen) {
        guard let runner, !busy else { return }
        busy = true
        note = nil
        Task {
            let next = await runner.perform(step)
            busy = false
            if case .createReview = next { consent = false; doubleAck = false }
            note = runner.lastNote
            screen = next
        }
    }

    /// Fechar a tela: o passo em curso (se houver) termina antes de as trocas voltarem para a pergunta (`RenewAllRunner.close`).
    private func close() {
        runner?.close()
        onClose()
    }

    // MARK: Conteudo

    @ViewBuilder
    private var content: some View {
        switch screen {
        case .loading(let text):
            HStack(spacing: Space.sm) {
                ProgressView().tint(Palette.inkSoft)
                Text(text).typeStyle(.body).foregroundStyle(Palette.inkSoft)
            }
        case .failed(let text):
            Text(text).typeStyle(.body).foregroundStyle(Palette.ink).accessibilityIdentifier("renovar-lote-erro")
        case .cancelReview(let review): cancelReview(review)
        case .waiting(let wait): waiting(wait)
        case .createReview(let review): createReview(review)
        case .sending(let sending): sendingView(sending)
        case .summary(let summary): summaryView(summary)
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Space.md)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).typeStyle(.body).foregroundStyle(Palette.inkSoft)
            Spacer(minLength: Space.sm)
            Text(value).typeStyle(.body).foregroundStyle(Palette.ink).multilineTextAlignment(.trailing)
        }
    }

    private func lines(_ title: String, _ items: [RenewAllLine], id: String) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(title).typeStyle(.label).foregroundStyle(Palette.inkMuted)
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(item.title).typeStyle(.row).foregroundStyle(Palette.ink)
                    Text(item.detail).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                }
            }
        }
        .accessibilityIdentifier(id)
    }

    @ViewBuilder
    private func cancelReview(_ review: RenewAllCancelReview) -> some View {
        Text("Primeiro, as ordens antigas são canceladas: as da CoW numa assinatura só, sem taxa; as da 1inch numa transação só, com a taxa da rede. Depois de a rede provar que nenhuma executou, as novas são criadas, numa confirmação.")
            .typeStyle(.body).foregroundStyle(Palette.inkSoft)
        ForEach(review.networks) { network in
            card {
                Text(network.name).typeStyle(.heading).foregroundStyle(Palette.ink)
                if network.cowCancels > 0 { row(String(localized: "Cancelar na CoW"), String(localized: "\(network.cowCancels) · sem taxa")) }
                if network.oneInchCancels > 0 {
                    row(String(localized: "Cancelar na 1inch"), String(localized: "\(network.oneInchCancels) · até \(network.oneInchFee ?? "")"))
                }
                if network.cowCreates > 0 { row(String(localized: "Criar na CoW"), "\(network.cowCreates)") }
                if network.oneInchCreates > 0 { row(String(localized: "Criar na 1inch"), "\(network.oneInchCreates)") }
                if network.bothCreates > 0 { row(String(localized: "Criar nas duas"), "\(network.bothCreates)") }
                if network.twins > 0 { row(String(localized: "Com o prazo da que fica"), "\(network.twins)") }
                if network.thirtyDays > 0 { row(String(localized: "Prazo de 30 dias"), "\(network.thirtyDays)") }
                if network.untouched > 0 { row(String(localized: "Não mudam"), "\(network.untouched)") }
            }
            .accessibilityIdentifier("renovar-lote-rede-\(network.id)")
        }
        if !review.skipped.isEmpty {
            lines(String(localized: "Ficam como estão"), review.skipped, id: "renovar-lote-de-fora")
        }
    }

    @ViewBuilder
    private func waiting(_ wait: RenewAllWait) -> some View {
        HStack(alignment: .top, spacing: Space.sm) {
            ProgressView().tint(Palette.inkSoft)
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Conferindo na rede que as ordens foram canceladas e que nenhuma executou.")
                    .typeStyle(.body).foregroundStyle(Palette.ink)
                Text("Leva até uns \(wait.minutes) minutos. Pode fechar: o app pergunta quando der para criar as novas.")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft)
            }
        }
        .accessibilityIdentifier("renovar-lote-aguardando")
        ForEach(wait.networks) { network in
            card {
                Text(network.name).typeStyle(.heading).foregroundStyle(Palette.ink)
                row(String(localized: "Provadas"), "\(network.ready)")
                row(String(localized: "Esperando"), "\(network.waiting)")
                if network.gone > 0 { row(String(localized: "Saíram do lote"), "\(network.gone)") }
            }
        }
        if wait.cowStillOpen > 0 {
            Text("A CoW ainda mostra \(wait.cowStillOpen) ordem(ns) aberta(s). Sem o cancelamento, nada é criado no lugar delas.")
                .typeStyle(.note).foregroundStyle(Palette.caution)
        }
        ForEach(wait.notices, id: \.self) { text in Text(text).typeStyle(.note).foregroundStyle(Palette.caution) }
    }

    @ViewBuilder
    private func createReview(_ review: RenewAllCreateReview) -> some View {
        Text("Os cancelamentos foram provados na \(review.network). Confira as ordens novas: cada uma vende o que restava, pelo mesmo mínimo.")
            .typeStyle(.body).foregroundStyle(Palette.inkSoft)
        ForEach(review.orders) { order in
            card {
                Text(order.sell).typeStyle(.row).foregroundStyle(Palette.ink)
                row(String(localized: "Mínimo"), order.minimum)
                row(String(localized: "Preço"), order.price)
                row(String(localized: "Livro"), order.books)
                row(String(localized: "Prazo"), order.deadline)
                if order.needsConsent {
                    Text("Abaixo do preço de agora").typeStyle(.label).foregroundStyle(Palette.caution)
                }
                ForEach(order.warnings, id: \.self) { text in
                    Text(text).typeStyle(.note).foregroundStyle(Palette.caution)
                }
            }
            .accessibilityIdentifier("renovar-lote-ordem-\(order.id)")
        }
        if review.more > 0 {
            Text("Depois destas, mais \(review.more) na confirmação seguinte.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
        }
        if let text = review.consentText {
            Toggle(isOn: $consent) { Text(text).typeStyle(.note).foregroundStyle(Palette.ink) }
                .tint(Palette.accent)
                .accessibilityIdentifier("renovar-lote-aceite-preco")
        }
        if let text = review.doubleText {
            Toggle(isOn: $doubleAck) { Text(text).typeStyle(.note).foregroundStyle(Palette.ink) }
                .tint(Palette.accent)
                .accessibilityIdentifier("renovar-lote-aceite-duas")
        }
        if !review.excluded.isEmpty {
            lines(String(localized: "Não entram agora"), review.excluded, id: "renovar-lote-excluidas")
        }
    }

    @ViewBuilder
    private func sendingView(_ sending: RenewAllSending) -> some View {
        ProgressView(value: Double(sending.done), total: Double(max(sending.total, 1))).tint(Palette.accent)
            .accessibilityIdentifier("renovar-lote-enviando")
        Text("\(sending.done) de \(sending.total)").typeStyle(.body).foregroundStyle(Palette.inkSoft)
        lines(String(localized: "Ordens"), sending.lines, id: "renovar-lote-enviando-lista")
    }

    @ViewBuilder
    private func summaryView(_ summary: RenewAllSummary) -> some View {
        if !summary.created.isEmpty { lines(String(localized: "Criadas"), summary.created, id: "renovar-lote-criadas") }
        if !summary.refused.isEmpty { lines(String(localized: "Recusadas"), summary.refused, id: "renovar-lote-recusadas") }
        if !summary.notSent.isEmpty { lines(String(localized: "Não enviadas"), summary.notSent, id: "renovar-lote-nao-enviadas") }
        if !summary.refused.isEmpty || !summary.notSent.isEmpty {
            // Correcao I (14/12/2026): as linhas daqui nao tem todas a antiga cancelada (as que sairam do lote, as gemeas sem
            // antiga); cada uma diz o que aconteceu.
            Text("Cada linha diz o que aconteceu com a ordem antiga. Onde ela já foi cancelada, o app pergunta de novo se quer criar a nova; nada é criado sem você.")
                .typeStyle(.note).foregroundStyle(Palette.inkSoft)
        }
    }
}

// MARK: O condutor da tela

/// Liga a tela ao condutor do Kit (`RenewBatchDriver`): monta as dependencias do app (gravar, assinar, nonces, gemeas, avisos)
/// e traduz cada resultado em `RenewAllScreen`. Rede por rede, na ordem do lote.
@MainActor
final class RenewAllRunner {
    let start: RenewAllFlow.Start
    let session: AppSession
    let auth: AuthCoordinator
    let portfolio: Portfolio
    private(set) var lastNote: String?
    /// O andamento do envio das ordens novas, para a tela (`RenewAllSending`).
    var onProgress: ((RenewAllSending) -> Void)?
    private var sendingLines: [RenewAllLine] = []

    private var driver: RenewBatchDriver?
    private var plan: RenewBatchPlan?
    /// As redes em ordem; `index` e a da vez.
    private var chains: [String] = []
    private var index = 0
    /// Por rede: as antigas deste lote (os registros) e as ordens novas sem antiga.
    private var olds: [String: [String]] = [:]
    private var extras: [String: [RenewCreate]] = [:]
    private var pendingCreate: RenewCreatePrep?
    /// Da montagem de `pendingCreate`: as que ficaram de fora pelo preco e as antigas (ids em minusculas) que pedem a marca de
    /// "criar mesmo abaixo do preco". Guardadas junto (revisao de seguranca, 14/12/2026): a confirmacao recusada ou cancelada
    /// remontava a revisao sem elas, e a ordem abaixo de 98% do preco passava sem a marca na segunda tentativa.
    private var pendingExcluded: [RenewAllLine] = []
    private var pendingConsent: Set<String> = []
    private var pendingCancel: RenewCancelPrep?
    private var gone: [String: String] = [:]
    private var created: [RenewAllLine] = []
    private var refused: [RenewAllLine] = []
    private var notSent: [RenewAllLine] = []
    private var walletID: UUID?

    init(start: RenewAllFlow.Start, session: AppSession, auth: AuthCoordinator, portfolio: Portfolio) {
        self.start = start
        self.session = session
        self.auth = auth
        self.portfolio = portfolio
    }

    private var chainID: String? { chains.indices.contains(index) ? chains[index] : nil }

    /// Toda antiga que este lote ja tomou (ids minusculos), mesmo as que sairam de `olds` no meio (excluida da revisao, sumida,
    /// refeita no "Tentar de novo"). Fechar solta todas (pedido do dono, 14/12/2026, como o `tomadas` do Android): antes so as
    /// de `olds` voltavam, e a que saiu no meio ficava fora da pergunta "Criar a ordem nova agora?" ate o app reabrir.
    private var taken: Set<String> = []

    /// Pentest de 15/12/2026, A13c: as antigas que ESTA rodada do lote tomou (nunca esvaziado). O "Tentar de novo" so pega
    /// registros daqui: as outras trocas pendentes da carteira (de outra tela, de outra rodada) ficam com a pergunta de sempre.
    private var mine: Set<String> = []
    /// Pentest de 15/12/2026, A1: os passos em curso, e o pedido de fechar que chegou no meio de um deles.
    private var running = 0
    private var closing = false

    /// Tira as antigas da pergunta de uma ordem so enquanto o lote cuida delas, e lembra cada uma para soltar ao fechar.
    private func take(_ ids: [String]) {
        let lowered = Set(ids.map { $0.lowercased() }.filter { !$0.isEmpty })
        taken.formUnion(lowered)
        mine.formUnion(lowered)
        LimitRenewalCenter.shared.batchHandled.formUnion(lowered)
    }

    /// Um passo do lote (comecar, uma passada da espera, cancelar, criar, tentar de novo). Pentest de 15/12/2026, A1: fechar
    /// no meio nao solta as trocas enquanto o passo roda (o condutor ainda pode enviar as ordens novas delas, e a pergunta "Criar
    /// a ordem nova agora?" abriria uma segunda tela para as mesmas); solta quando o ultimo passo volta. Depois de fechar, nenhum
    /// passo novo comeca.
    func perform(_ step: @MainActor (RenewAllRunner) async -> RenewAllScreen) async -> RenewAllScreen {
        guard !closing else { return .summary(summary()) }
        running += 1
        defer {
            running -= 1
            if closing, running == 0 { release() }
        }
        return await step(self)
    }

    /// A tela fechou, por qualquer motivo (terminou, o dono fechou, o app travou, a tela sumiu): solta tudo o que o lote tomou,
    /// ja ou quando o passo em curso voltar (A1). Chamar de novo nao faz nada.
    func close() {
        closing = true
        if running == 0 { release() }
    }

    private func release() {
        LimitRenewalCenter.shared.batchHandled.subtract(taken)
        taken = []
    }

    private func asset(_ id: String, chain: Chain) -> Asset? {
        TradedAssets.resolve(id, listed: LimitRenewalCenter.listed(id, chain: chain), chain: chain, session: session, portfolio: portfolio)
    }

    // MARK: Inicio

    func begin() async -> RenewAllScreen {
        guard let wallet = session.selectedWallet, !wallet.isCold else {
            return .failed(String(localized: "O lote é só da carteira quente. Na Escalibur Cold, cada ordem tem a sua revisão."))
        }
        walletID = wallet.id
        switch start {
        case .fresh(let rows, let books):
            var accounts: [String: DerivedAccount] = [:]
            var support: [String: LimitOrderPairSupport] = [:]
            for row in rows {
                let order = row.lead
                guard let account = wallet.account(order.chain) else { continue }
                accounts[order.chain.id] = account
                guard books != .oneInch || row.orders.contains(where: { $0.venue == .oneInch }),
                      let engine = TradeEngines.engine(for: order.chain),
                      let sell = asset(order.sellAssetID, chain: order.chain), let buy = asset(order.buyAssetID, chain: order.chain)
                else { continue }
                // A CoW respondeu se negocia o par? Sem resposta, a linha fica de fora (a antiga nao e cancelada).
                if let answer = await engine.limitOrderSupportIfAnswered(sell: sell, buy: buy) { support[row.id] = answer }
            }
            // O planejador usa os ativos da lista (`OpenOrder.sell`): o token fora da lista fica de fora do lote, com o motivo (a
            // ordem dele pede a leitura do contrato na revisao de uma ordem so).
            let resolved = rows
            // "Refazer quando vencer" ligado em alguma ordem da linha: a nova herda, como no "Renovar" de uma so (14/12/2026).
            let renewing = Set(rows.flatMap(\.orders).map(\.id).filter { LimitRenewalCenter.shared.isRenewing($0, session: session) }
                .map { $0.lowercased() })
            // Pentest de 15/12/2026, A2b: as trocas ja pendentes desta carteira ficam fora do lote (nunca gravadas por cima). F6: e
            // as de outra carteira com a mesma conta na rede (a mesma semente importada duas vezes): a gravacao do lote as recusa.
            let wallets = session.metadata.wallets
            let pending = LimitReplacements.pendingSameAccount(session.metadata.limitRenewals ?? [], wallet: wallet.id) { other, chainID in
                guard let chain = Chain.all.first(where: { $0.id == chainID }), let mine = wallet.account(chain),
                      let theirs = wallets.first(where: { $0.id == other })?.account(chain) else { return false }
                return mine.address.lowercased() == theirs.address.lowercased()
            }
            let plan = RenewBatchPlanner.plan(rows: resolved, books: books, walletID: wallet.id, cold: false, accounts: accounts,
                                              pairSupport: support, renewing: renewing, pending: pending)
            self.plan = plan
            chains = plan.networks.map(\.chain.id)
            for network in plan.networks {
                olds[network.chain.id] = network.records.compactMap(\.replacement?.oldOrderID)
                extras[network.chain.id] = network.creates.filter { $0.replacesCoW == nil && $0.replacesOneInch == nil }
            }
        case .resume(let ids):
            let records = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: wallet.id)
                .filter { ids.map { $0.lowercased() }.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
            for record in records { olds[record.chainID, default: []].append(record.replacement?.oldOrderID ?? "") }
            chains = Array(olds.keys).sorted()
        }
        take(olds.values.flatMap { $0 })
        // Pentest de 15/12/2026, M1 (o lado do iOS do N1 c): a ordem que fica e ganha a gemea sem antiga (e a da linha) tambem
        // fica segura enquanto o lote vive: o Editar, o Renovar e o Cancelar dela somem, e a pergunta de uma ordem so nao a pega.
        take(extras.values.flatMap { $0 }.flatMap(Self.heldIDs))
        driver = makeDriver(wallet: wallet)
        guard !chains.isEmpty else {
            return .failed(String(localized: "Nenhuma ordem pôde entrar no lote. As ordens continuam como estavam."))
        }
        return await nextStep()
    }

    /// A fase seguinte da rede da vez (ou a seguinte rede).
    private func nextStep() async -> RenewAllScreen {
        while let chainID {
            if case .fresh = start, let network = plan?.networks.first(where: { $0.chain.id == chainID }), pendingCancel == nil,
               !cancelDone.contains(chainID) {
                do {
                    if let prep = try await driver?.prepareCancel(network) {
                        pendingCancel = prep
                        return .cancelReview(cancelReview(prep))
                    }
                    cancelDone.insert(chainID)
                } catch {
                    return .failed(error.localizedDescription)
                }
            }
            if !(olds[chainID] ?? []).isEmpty || !(extras[chainID] ?? []).isEmpty {
                let screen = await poll()
                if case .waiting = screen { return screen }
                return screen
            }
            index += 1
        }
        return .summary(summary())
    }

    private var cancelDone = Set<String>()

    // MARK: Cancelar

    func confirmCancel() async -> RenewAllScreen {
        guard let prep = pendingCancel, let driver, let chainID else { return .summary(summary()) }
        switch await driver.executeCancel(prep) {
        case .expired:
            lastNote = String(localized: "Os dados da rede venceram. Confira de novo.")
            pendingCancel = nil
            // Pentest de 15/12/2026, A10 (como no Android): a segunda tentativa so da CoW (os registros ja gravados) monta de
            // novo so ela, com os mesmos UIDs. Montar o lote inteiro aqui cancelaria de novo as da 1inch ja canceladas e gravaria
            // os registros por cima dos de agora.
            let fresh: RenewCancelPrep?
            if prep.savesRecords, let network = plan?.networks.first(where: { $0.chain.id == chainID }) {
                fresh = try? await driver.prepareCancel(network)
            } else if !prep.savesRecords {
                let uids = prep.parts.filter { $0.venue == .cow }.flatMap(\.orders).map { $0.id.lowercased() }
                fresh = try? await driver.prepareCoWCancel(chainID: chainID, uids: uids)
            } else {
                fresh = nil
            }
            if let fresh {
                pendingCancel = fresh
                return .cancelReview(cancelReview(fresh))
            }
            // Na segunda tentativa, nada a montar de novo (a marca ja saiu): a espera decide.
            if !prep.savesRecords { lastNote = nil; return await poll() }
            return .failed(String(localized: "Não foi possível montar agora. Tente de novo."))
        case .notSigned(let text):
            lastNote = text
            return .cancelReview(cancelReview(prep))
        case .notSaved(let text):
            return .failed(text)
        case .sent(let report):
            pendingCancel = nil
            cancelDone.insert(chainID)
            for (old, reason) in report.dropped {
                gone[old] = reason
                olds[chainID]?.removeAll { $0.lowercased() == old }
            }
            convert(report.converted, chainID: chainID)
            // Pentest de 15/12/2026, N3: o app travou depois da assinatura; o resto nao saiu (os avisos de cada linha dizem).
            if report.locked { lastNote = RenewAllFlow.lockedNote }
            // Pentest de 15/12/2026, N4: a retirada que nao gravou: a conferencia das trocas tenta de novo (agora, ou no proximo
            // destravar), pela prova e pela marca de nunca transmitido.
            if !report.dropPending.isEmpty { LimitRenewalCenter.shared.retryDrops(report.dropPending, session: session) }
            // Os UIDs da CoW que nao sairam (`cowNotSent`) voltam pela espera: a API mostrando a antiga aberta, `cowStillOpen`
            // (e o do par so com a 1inch dele confirmada, correcao A de 14/12/2026). Contar os dois mostrava o mesmo UID duas vezes.
            if !report.converted.isEmpty { lastNote = RenewBatchDriver.keptCoW }
            return await poll()
        }
    }

    /// Correcao C (14/12/2026): o par que virou "a CoW fica, a 1inch e refeita como gemea dela": a antiga desta troca passa a
    /// ser a da 1inch (o hash). O lote segue com ela, e solta a da CoW so ao fechar (como as outras tomadas).
    private func convert(_ converted: [String: String], chainID: String) {
        for (uid, hash) in converted {
            olds[chainID] = (olds[chainID] ?? []).map { $0.lowercased() == uid.lowercased() ? hash : $0 }
            take([hash])
        }
    }

    func resendCoW() async -> RenewAllScreen {
        guard let driver, let chainID else { return .summary(summary()) }
        let status = await driver.poll(chainID: chainID, oldOrderIDs: olds[chainID])
        absorb(status, chainID: chainID)
        do {
            guard let prep = try await driver.prepareCoWCancel(chainID: chainID, uids: status.cowStillOpen) else { return await poll() }
            // O par cuja 1inch ainda nao confirmou fica de fora desta confirmacao, com o motivo (correcao A).
            if let reason = prep.refused.values.first { lastNote = reason }
            pendingCancel = prep
            return .cancelReview(cancelReview(prep))
        } catch {
            lastNote = error.localizedDescription
            return await poll()
        }
    }

    /// O que uma passada da espera tirou do lote (com o aviso) e o que converteu (correcao C).
    private func absorb(_ status: RenewWaitStatus, chainID: String) {
        for (old, notice) in status.gone {
            gone[old.lowercased()] = notice
            olds[chainID]?.removeAll { $0.lowercased() == old.lowercased() }
        }
        convert(status.converted, chainID: chainID)
    }

    // MARK: Espera

    func poll() async -> RenewAllScreen {
        guard let driver, let chainID else { return .summary(summary()) }
        let ids = olds[chainID] ?? []
        let status = ids.isEmpty ? RenewWaitStatus() : await driver.poll(chainID: chainID, oldOrderIDs: ids)
        absorb(status, chainID: chainID)
        if !status.dropPending.isEmpty { LimitRenewalCenter.shared.retryDrops(status.dropPending, session: session) }
        // Ainda esperando alguma: a espera continua (as prontas esperam junto, para uma confirmacao so).
        if !status.waiting.isEmpty {
            let chain = Chain.all.first { $0.id == chainID }
            let minutes = (chain.map { OneInchFinality.waitMinutes($0).high } ?? 20) + 5
            return .waiting(RenewAllWait(
                minutes: minutes,
                networks: [RenewAllWait.Network(id: chainID, name: chain?.name ?? chainID, ready: status.ready.count,
                                                waiting: status.waiting.count, gone: status.gone.count)],
                notices: Array(status.gone.values) + (status.converted.isEmpty ? [] : [RenewBatchDriver.keptCoW]),
                cowStillOpen: status.cowStillOpen.count))
        }
        return await prepareCreate(ready: status.ready)
    }

    // MARK: Criar

    private func prepareCreate(ready: [String]) async -> RenewAllScreen {
        guard let driver, let chainID else { return .summary(summary()) }
        // O preco de agora: abaixo de metade, fica de fora; abaixo de 98%, a marca explicita.
        var allowed: [String] = []
        var excluded: [RenewAllLine] = []
        var consent = Set<String>()
        let records = (session.metadata.limitRenewals ?? []).filter { $0.walletID == walletID }
        for old in ready {
            guard let record = records.first(where: { $0.replacement?.oldOrderID.lowercased() == old.lowercased() }) else { continue }
            let check = LimitRenewalCenter.shared.resumeCheck(record, session: session, portfolio: portfolio)
            if let check, check.0.blocks {
                excluded.append(RenewAllLine(id: old, title: label(record), detail: check.1))
                continue
            }
            // Pelo id da antiga (o `rowID` da ordem nova que a substitui), e nao pelo texto: duas ordens podem ter o mesmo.
            if check?.0.needsConsent == true { consent.insert(old.lowercased()) }
            allowed.append(old)
        }
        // Pentest de 15/12/2026, A4: as gemeas sem antiga cancelada passam pelo mesmo degrau de preco (abaixo de metade, ficam
        // de fora; abaixo de 98%, ou sem preco para comparar, a marca explicita), pelo id da linha.
        var allowedExtras: [RenewCreate] = []
        for create in extras[chainID] ?? [] {
            let check = Self.check(create, portfolio: portfolio)
            if check.0.blocks {
                excluded.append(RenewAllLine(id: create.rowID, title: label(create), detail: check.1))
                continue
            }
            if check.0.needsConsent { consent.insert(create.rowID.lowercased()) }
            allowedExtras.append(create)
        }
        do {
            let prep = try await driver.prepareCreates(chainID: chainID, oldOrderIDs: allowed, extras: allowedExtras)
            pendingCreate = prep
            pendingExcluded = excluded
            pendingConsent = consent
            extras[chainID] = prep.remainingExtras
            if prep.combined == nil {
                for refusal in prep.excluded + prep.plans.refused {
                    refused.append(RenewAllLine(id: refusal.create.rowID, title: label(refusal.create), detail: refusal.reason))
                }
                olds[chainID] = prep.remaining
                if prep.remaining.isEmpty && prep.remainingExtras.isEmpty { index += 1 }
                return await nextStep()
            }
            return .createReview(createReview(prep, excluded: excluded, consent: consent))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    func confirmCreate() async -> RenewAllScreen {
        guard let prep = pendingCreate, let driver, let chainID else { return .summary(summary()) }
        sendingLines = prep.plans.planned.map { RenewAllLine(id: $0.create.rowID, title: label($0.create), detail: String(localized: "Na fila")) }
        let result = await driver.executeCreates(prep)
        switch result {
        case .expired:
            lastNote = String(localized: "Os dados da rede venceram. Confira de novo.")
            // As sem antiga deste bloco voltam para a montagem nova (nada delas saiu; correcao H, `extrasToRetry`).
            extras[chainID] = RenewBatchDriver.extrasToRetry(prep, after: result)
            return await prepareCreate(ready: prep.plans.planned.compactMap { $0.create.replacesCoW ?? $0.create.replacesOneInch } + prep.remaining)
        case .notSigned(let text):
            lastNote = text
            return .createReview(createReview(prep, excluded: pendingExcluded, consent: pendingConsent))
        case .notSaved(let text):
            return .failed(text)
        case .sent(let report):
            pendingCreate = nil
            // Pentest de 15/12/2026, A7: o livro que a ordem alcancou de fato (a nas duas sem a parte da 1inch diz "CoW", com a nota).
            for item in report.created {
                let detail = [books(item.reached), item.partialNote].compactMap { $0 }.joined(separator: ". ")
                created.append(RenewAllLine(id: item.create.rowID, title: label(item.create), detail: detail))
            }
            for item in report.refused { refused.append(RenewAllLine(id: item.create.rowID, title: label(item.create), detail: item.reason)) }
            // A1: as que outra tela levou (ou cujo registro saiu) no meio: nada saiu daqui; a linha diz isso, e o "Tentar de novo"
            // nao as pega.
            for item in report.handled {
                refused.append(RenewAllLine(id: item.create.rowID, title: label(item.create), detail: item.reason))
                mine.remove(item.create.rowID.lowercased())
            }
            // Correcao H: a gemea sem antiga nunca volta pelo lote (nada confere se ela ja saiu); o aviso diz isso. A de um
            // registro: a retomada confere antes de enviar de novo.
            for item in report.uncertain {
                notSent.append(RenewAllLine(id: item.rowID, title: label(item), detail: RenewBatchDriver.extraNotice(item, uncertain: true)
                    ?? String(localized: "Sem resposta certa do livro. A retomada confere antes de enviar de novo.")))
            }
            for item in report.notTried {
                notSent.append(RenewAllLine(id: item.rowID, title: label(item), detail: RenewBatchDriver.extraNotice(item, uncertain: false)
                    ?? String(localized: "O envio parou antes desta ordem. A retomada confere antes de enviar.")))
            }
            // Pentest de 15/12/2026, N3: o app travou depois da assinatura: estas nao sairam.
            for item in report.locked {
                notSent.append(RenewAllLine(id: item.rowID, title: label(item), detail: RenewBatchDriver.lockedCreate))
            }
            let handled = Set((report.created.map(\.create.rowID) + report.refused.map(\.create.rowID)
                               + report.handled.map(\.create.rowID)).map { $0.lowercased() })
            olds[chainID] = (olds[chainID] ?? []).filter { !handled.contains($0.lowercased()) }
            // A incerta para tudo: nada mais sai agora.
            if !report.uncertain.isEmpty || !report.notTried.isEmpty || !report.locked.isEmpty { return .summary(summary()) }
            if !prep.remaining.isEmpty || !prep.remainingExtras.isEmpty { return await prepareCreate(ready: prep.remaining) }
            index += 1
            return await nextStep()
        }
    }

    /// "Tentar de novo": os registros que ficaram (a presenca e conferida antes de cada envio).
    func retry() async -> RenewAllScreen {
        refused = []
        notSent = []
        index = 0
        // Pentest de 15/12/2026, A13c: so os registros desta rodada (`mine`).
        let left = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: walletID ?? UUID())
            .filter { mine.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
        olds = [:]
        for record in left where chains.contains(record.chainID) { olds[record.chainID, default: []].append(record.replacement?.oldOrderID ?? "") }
        take(olds.values.flatMap { $0 })
        return await nextStep()
    }

    // MARK: Textos

    private func label(_ record: LimitRenewal) -> String {
        guard let chain = Chain.all.first(where: { $0.id == record.chainID }),
              let sell = asset(record.sellAssetID, chain: chain), let buy = asset(record.buyAssetID, chain: chain) else {
            return String(localized: "Ordem limite")
        }
        return String(localized: "Vender \(Fmt.crypto(record.amountIn, decimals: sell.decimals, symbol: sell.symbol)) por \(buy.symbol)")
    }

    private func label(_ create: RenewCreate) -> String {
        String(localized: "Vender \(Fmt.crypto(create.amountIn, decimals: create.sell.decimals, symbol: create.sell.symbol)) por \(create.buy.symbol)")
    }

    private func books(_ create: RenewCreate) -> String { books(create.venue) }

    private func books(_ venue: LimitOrderVenue) -> String {
        switch venue {
        case .cow: String(localized: "CoW")
        case .oneInch: String(localized: "1inch")
        case .both: String(localized: "CoW e 1inch")
        }
    }

    private func cancelReview(_ prep: RenewCancelPrep) -> RenewAllCancelReview {
        let network = prep.network
        let creates = network.creates
        let fee: String? = prep.oneInchCount > 0
            ? Fmt.crypto(prep.oneInchFee, decimals: network.chain.nativeDecimals, symbol: network.chain.nativeSymbol) : nil
        let rows = plan?.networks.first { $0.chain.id == network.chain.id }
        let untouched = (rows?.creates ?? []).filter { $0.twinOf != nil }.count
        let skipped = (plan?.skipped ?? []).map { RenewAllLine(id: $0.rowID, title: String(localized: "Ordem fora do lote"), detail: Self.reason($0.reason)) }
        return RenewAllCancelReview(
            networks: [RenewAllCancelReview.Network(
                id: network.chain.id, name: network.chain.name, cowCancels: prep.cowCount, oneInchCancels: prep.oneInchCount,
                oneInchFee: fee, cowCreates: creates.filter { $0.venue == .cow }.count,
                oneInchCreates: creates.filter { $0.venue == .oneInch }.count, bothCreates: creates.filter { $0.venue == .both }.count,
                twins: creates.filter { $0.twinOf != nil }.count, thirtyDays: creates.filter { $0.twinOf == nil }.count, untouched: untouched
            )],
            skipped: skipped, network: network.chain.name
        )
    }

    private func createReview(_ prep: RenewCreatePrep, excluded: [RenewAllLine], consent: Set<String>) -> RenewAllCreateReview {
        let chain = Chain.all.first { $0.id == prep.chainID }
        let orders = prep.plans.planned.map { item -> RenewAllCreateReview.Order in
            let create = item.create
            let price = Fmt.crypto(create.minimumOut, decimals: create.buy.decimals, symbol: create.buy.symbol)
            return RenewAllCreateReview.Order(
                id: create.rowID, sell: label(create),
                minimum: Fmt.crypto(create.minimumOut, decimals: create.buy.decimals, symbol: create.buy.symbol),
                price: String(localized: "\(price) por \(Fmt.crypto(create.amountIn, decimals: create.sell.decimals, symbol: create.sell.symbol))"),
                books: books(create),
                deadline: create.twinOf != nil ? String(localized: "O mesmo da ordem que fica") : String(localized: "30 dias"),
                needsConsent: consent.contains(create.rowID.lowercased()),
                warnings: item.plan.review.warnings.filter(\.shownInReview).map { PlanWarningText.text($0, chain: item.plan.chain) }
                    // Pentest de 15/12/2026, F3: a ordem separada da 1inch que fica: o aviso antes de assinar (a marca vai abaixo).
                    + (prep.unpaired.contains(create.rowID.lowercased()) ? [RenewBatchDriver.unpairsBeforeSigning] : [])
            )
        }
        let consentLabels = prep.plans.planned.filter { consent.contains($0.create.rowID.lowercased()) }.map { label($0.create) }
        let refusedHere = (prep.excluded + prep.plans.refused).map { RenewAllLine(id: $0.create.rowID, title: label($0.create), detail: $0.reason) }
        let consentText = consentLabels.isEmpty ? nil
            : String(localized: "Criar mesmo abaixo do preço de agora: \(consentLabels.joined(separator: "; ")).")
        return RenewAllCreateReview(network: chain?.name ?? prep.chainID, orders: orders, excluded: excluded + refusedHere,
                                    // F3: todas as marcas distintas (a ordem nas duas e a separada da 1inch que fica), numa caixa so.
                                    consentText: consentText,
                                    doubleText: prep.acknowledgements.isEmpty ? nil : prep.acknowledgements.joined(separator: "\n"),
                                    more: prep.remaining.count + prep.remainingExtras.count)
    }

    private func summary() -> RenewAllSummary {
        let goneLines = gone.map { RenewAllLine(id: $0.key, title: String(localized: "Ordem que saiu do lote"), detail: $0.value) }
        return RenewAllSummary(created: created, refused: refused + goneLines, notSent: notSent,
                               canRetry: !notSent.isEmpty || !refused.isEmpty)
    }

    static func reason(_ reason: RenewSkipReason) -> String {
        switch reason {
        case .coldWallet: String(localized: "Na Escalibur Cold, cada ordem tem a sua revisão.")
        case .notEVM: String(localized: "Esta rede não tem o lote.")
        case .notRenewable: String(localized: "Esta ordem não se renova: só se cancela.")
        case .noAccount: String(localized: "A carteira não tem conta nesta rede.")
        case .unlistedAsset: String(localized: "Token fora da lista: renove esta ordem sozinha, com a leitura do contrato.")
        case .nothingLeft: String(localized: "Não sobrou nada a vender.")
        case .sellsNative: String(localized: "Vender a moeda da rede pede o embrulho, ordem por ordem.")
        case .bookNotOffered: String(localized: "O livro escolhido não negocia este par.")
        case .pairSupportUnanswered: String(localized: "A CoW não respondeu se negocia o par. A ordem não foi cancelada.")
        case .pairRefused: String(localized: "A CoW não negocia este par.")
        case .twinNotPossible: String(localized: "A ordem que fica já executou em parte ou vence em menos de 1 hora.")
        case .duplicateOrder: String(localized: "Outra ordem do lote já cria esta mesma ordem.")
        case .pairHalfAlone: String(localized: "Esta ordem tem a gêmea no outro livro, fora desta linha. Renove a linha com as duas.")
        case .renewalInProgress: String(localized: "Esta ordem já tem uma renovação em curso.")
        case .pairNeedsBoth: String(localized: "Esta ordem já está nos dois livros. Para renová-la, escolha Nas duas.")
        }
    }

    /// Pentest de 15/12/2026, A4: o degrau de preco de agora (`LimitResumeCheck`) de uma ordem nova sem antiga.
    static func check(_ create: RenewCreate, portfolio: Portfolio) -> (LimitResumeCheck, String) {
        let price = { (asset: Asset) in asset.coingeckoID.flatMap { portfolio.firmQuote(coingeckoID: $0)?.price } }
        let check = LimitResumeCheck.of(amountIn: create.amountIn, minimumOut: create.minimumOut, sellDecimals: create.sell.decimals,
                                        buyDecimals: create.buy.decimals, sellPrice: price(create.sell), buyPrice: price(create.buy))
        let text = check.text(sell: create.sell.symbol,
                              amount: Fmt.crypto(create.amountIn, decimals: create.sell.decimals, symbol: "", style: .full),
                              buy: create.buy.symbol,
                              minimum: Fmt.crypto(create.minimumOut, decimals: create.buy.decimals, symbol: "", style: .full))
        return (check, text)
    }

    /// Pentest de 15/12/2026, M1: os ids que uma gemea sem antiga segura (a linha e a ordem que fica).
    static func heldIDs(_ create: RenewCreate) -> [String] {
        var ids = [create.rowID]
        switch create.twinOf {
        case .cow(let uid)?: ids.append(uid)
        case .oneInch(let hash)?: ids.append(hash)
        case nil: break
        }
        return ids
    }

    // MARK: As dependencias do app

    private func makeDriver(wallet: WalletMeta) -> RenewBatchDriver {
        let session = session, auth = auth, walletID = wallet.id, portfolio = portfolio
        let silent = wallet.silentWallet
        var deps = RenewBatchDependencies(
            load: { await MainActor.run { session.metadata.limitRenewals ?? [] } },
            update: { transform in try await MainActor.run { try Self.update(transform, session: session) } },
            sign: { plan in await Self.sign(plan, session: session, auth: auth) },
            recordNonces: { plan, signed in
                try await MainActor.run {
                    guard let account = session.selectedWallet?.account(plan.chain), session.selectedWallet?.id == walletID else {
                        throw SendEngineError.message(LimitReplacements.notSaved)
                    }
                    // O cancelamento da 1inch na Ethereum sai pela rota privada, como no fluxo de uma ordem.
                    let privately = plan.review.kind == .cancelOrder && plan.chain.evmChainID == 1
                    guard NonceQueue.record(session, wallet: walletID, chain: plan.chain, address: account.address, plan: plan, signed: signed,
                                            privately: privately) else { throw SendEngineError.message(LimitReplacements.notSaved) }
                }
            },
            // Pentest de 15/12/2026, A11: a fila podada agora (a mesma `queueNow` da montagem de uma ordem, e o `filaAgora` do
            // Android).
            nonceQueue: { chainID in
                guard let (chain, address) = await MainActor.run(body: { () -> (Chain, String)? in
                    guard let chain = Chain.all.first(where: { $0.id == chainID }), let account = session.selectedWallet?.account(chain) else { return nil }
                    return (chain, account.address)
                }) else { return nil }
                await NonceQueue.prune(session, wallet: walletID, chain: chain, address: address)
                return await MainActor.run { NonceQueue.queue(session, wallet: walletID, chain: chain, address: address) }
            },
            afterCancelled: { sent in
                await MainActor.run {
                    for id in sent.orderIDs { OpenOrdersBook.shared.markCancelling(id) }
                    for reference in sent.oneInch { try? DualLimitTwinStore.noteOneInchCancel(reference, session: session) }
                    // O fora da cadeia nunca vira `invalidateOrder` no registro das gemeas (`DualLimitTwin.note` ignora).
                    for reference in sent.cowOffchain { try? DualLimitTwinStore.noteCoWCancel(reference, session: session) }
                }
            },
            // Pentest de 15/12/2026, B8: como no fluxo de uma ordem, o registro da 1inch vai gravado como NAO enviado
            // (`markedUnsent`); passa a enviado so na trava logo antes do POST (`oneInchGate`, abaixo).
            beforeCreate: { planned, signed in
                guard let engine = TradeEngines.engine(for: planned.plan.chain),
                      let signing = await engine.oneInchSigning(plan: planned.plan, signed: signed)?.markedUnsent else { return }
                await MainActor.run {
                    do { try DualLimitTwinStore.addSigning(signing, chain: planned.plan.chain, session: session) } catch {
                        OneInchSigningMemory.shared.remember(signing, chain: planned.plan.chain)
                    }
                }
            },
            afterCreated: { created in await Self.afterCreated(created, session: session, walletID: walletID, notices: !silent) }
        )
        // Pentest de 15/12/2026, N1: as antigas (e as irmas) marcadas "cancelando" na lista logo depois de gravar os registros,
        // antes de qualquer envio; as que sairam do lote sem nada enviado, desmarcadas.
        deps.afterSaved = { _, marked, released in
            await MainActor.run {
                for id in marked { OpenOrdersBook.shared.markCancelling(id) }
                for id in released { OpenOrdersBook.shared.unmarkCancelling(id) }
            }
        }
        // Pentest de 15/12/2026, N3: a epoca da sessao (`lockEpoch`); travada, nil. Mudou desde a assinatura, nada mais sai.
        deps.sessionEpoch = {
            await MainActor.run { session.phase == .unlocked && session.selectedWallet?.id == walletID ? session.lockEpoch : nil }
        }
        // Pentest de 15/12/2026, N4: as transacoes assinadas que nunca foram transmitidas saem da fila de nonces (ja, ou no
        // proximo destravar).
        deps.releaseNonces = { plan, signed in
            await MainActor.run {
                session.whenUnlocked { session in
                    guard let wallet = session.metadata.wallets.first(where: { $0.id == walletID }), let account = wallet.account(plan.chain) else { return }
                    for item in signed { NonceQueue.forget(session, wallet: walletID, chain: plan.chain, address: account.address, hash: item.id) }
                }
            }
        }
        deps.progress = { [weak self] done, total in
            await MainActor.run {
                guard let self else { return }
                let lines = self.sendingLines.enumerated().map { index, line in
                    RenewAllLine(id: line.id, title: line.title,
                                 detail: index < done ? String(localized: "Respondida") : index == done ? String(localized: "Enviando…") : String(localized: "Na fila"))
                }
                self.onProgress?(RenewAllSending(done: done, total: total, lines: lines))
            }
        }
        let networks: [any RenewBatchNetwork] = chains.compactMap { chainID in
            guard let chain = Chain.all.first(where: { $0.id == chainID }), let engine = TradeEngines.engine(for: chain),
                  let account = wallet.account(chain) else { return nil }
            let assets = Dictionary((plan?.networks.flatMap(\.creates).flatMap { [$0.sell, $0.buy] } ?? []).map { ($0.id, $0) },
                                    uniquingKeysWith: { first, _ in first })
            let resolver: [String: Asset] = assets.merging(
                (session.metadata.limitRenewals ?? []).filter { $0.chainID == chainID }.flatMap { [$0.sellAssetID, $0.buyAssetID] }
                    .reduce(into: [String: Asset]()) { map, id in if let found = asset(id, chain: chain) { map[id] = found } },
                uniquingKeysWith: { first, _ in first })
            return EngineRenewBatchNetwork(
                engine: engine, chain: chain, account: account,
                // Lidos da sessao a cada pedido, e nao uma vez ao montar o condutor (revisao de seguranca, 14/12/2026): as
                // somas das ordens abertas (saldo e autorizacao exata), os slots, a presenca e as referencias do cancelamento
                // precisam das ordens da 1inch que o bloco anterior acabou de criar e do que `afterCancelled` e `beforeCreate`
                // gravaram. Com a copia velha, o segundo bloco era montado sem elas.
                oneInchRecords: { await MainActor.run { DualLimitTwinStore.oneInchRecords(wallet: walletID, chain: chain, session: session) } },
                twins: { await MainActor.run { DualLimitTwinStore.twins(wallet: walletID, chain: chain, session: session) } },
                status: { id in await SendEngines.engine(for: chain)?.status(id, chain: chain) },
                // Pentest de 15/12/2026, A11: o saldo da moeda da rede lido a cada pedido, e nao uma vez ao montar o condutor.
                balance: { await MainActor.run { portfolio.balance(chain)?.holdings.first { $0.asset.kind == .native }?.amount } },
                assets: { resolver[$0] },
                beforeOneInch: { await MainActor.run { session.whenUnlocked { $0.noteOneInchUsed(wallet: walletID, chain: chain) } } },
                // B8: a trava do fluxo de uma ordem. A marca de enviado gravada antes do POST; recusada a gravacao, a ordem NAO vai
                // a 1inch. A parte da 1inch que nao saiu do aparelho leva o registro gravado antes como nao enviado.
                oneInchGate: { plan, signed in
                    guard let signing = await engine.oneInchSigning(plan: plan, signed: signed)?.markedAttempted else { return true }
                    return await MainActor.run {
                        do {
                            try DualLimitTwinStore.addSigning(signing, chain: plan.chain, session: session)
                            return true
                        } catch {
                            return false
                        }
                    }
                },
                oneInchNotSent: { plan, signed in
                    guard let signing = await engine.oneInchSigning(plan: plan, signed: signed) else { return }
                    await MainActor.run {
                        OneInchSigningMemory.shared.forget(hash: signing.record.orderHash)
                        // Pentest de 15/12/2026, N5: a remocao recusada (travado) vai para o proximo destravar; o registro gravado
                        // como enviado na trava nao pode ficar mostrando uma ordem que nunca saiu do aparelho.
                        do { try DualLimitTwinStore.removeUnsent(signing, session: session) } catch {
                            session.whenUnlocked { session in
                                guard session.metadata.wallets.contains(where: { $0.id == walletID }) else { return }
                                try? DualLimitTwinStore.removeUnsent(signing, session: session)
                            }
                        }
                    }
                }
            )
        }
        return RenewBatchDriver(walletID: walletID, deps: deps, networks: networks)
    }

    /// A gravacao da lista de registros numa vez so: aplicada e gravada, ou nada muda (nem na memoria).
    private static func update(_ transform: ([LimitRenewal]) -> [LimitRenewal], session: AppSession) throws {
        guard session.phase == .unlocked else { throw SendEngineError.message(LimitReplacements.notSaved) }
        let before = session.metadata.limitRenewals
        session.metadata.limitRenewals = transform(before ?? [])
        do { try session.persist() } catch {
            session.metadata.limitRenewals = before
            throw error
        }
    }

    /// A confirmacao do dono (PIN, biometria, e a passphrase quando a carteira tem): uma por plano junto.
    private static func sign(_ plan: SigningPlan, session: AppSession, auth: AuthCoordinator) async -> RenewSignResult {
        // Pentest de 15/12/2026, A11: a mesma trava do fluxo de uma ordem antes de assinar: a transacao anterior desta conta que a
        // rede ainda nao mostra segura o plano com transacao (o nonce dela ficaria a frente de um buraco).
        if let wallet = session.selectedWallet, wallet.id == plan.walletID, let account = wallet.account(plan.chain),
           let reason = NonceQueue.blockedReason(session, wallet: wallet.id, chain: plan.chain, address: account.address, asset: nil,
                                                 usesNonce: plan.transactions.contains { $0 is EVMTransaction }) {
            return .failed(reason)
        }
        guard (try? await Offload.run({ SigningSelfTest.passed(for: plan) })) == true else {
            return .failed(SigningSelfTest.Failure().errorDescription ?? "")
        }
        let prompt: ((WalletMeta) -> String)? = plan.review.kind == .cancelOrder
            ? { String(localized: "Para cancelar as ordens de \($0.name), digite a passphrase. Depois vem o \(KeyServices.biometryName) ou o PIN, como sempre.") }
            : nil
        switch await PassphraseGate.shared.sign(plan, session: session, auth: auth, reason: plan.review.title, prompt: prompt) {
        case .signed(let signed): return .signed(signed)
        case .cancelled: return .cancelled
        case .waiting(let text): return .failed(text)
        case .failed(let error):
            return .failed((error as? Signer.Failure) == .passphraseMismatch ? PassphraseGate.mismatchMessage
                           : AuthCoordinator.refusalMessage(error) ?? (error as? LocalizedError)?.errorDescription ?? "")
        }
    }

    /// O resto do fluxo de uma ordem, depois de a nova sair (o registro da troca o condutor ja tirou).
    private static func afterCreated(_ created: RenewCreated, session: AppSession, walletID: UUID, notices: Bool) async {
        let epoch = await LimitOrderWatch.shared.currentEpoch()
        await MainActor.run {
            let create = created.create
            if let old = created.record?.replacement?.oldOrderID {
                LimitRenewalCenter.shared.forgetReady(oldOrderID: old)
                session.whenUnlocked { session in
                    guard session.metadata.wallets.contains(where: { $0.id == walletID }) else { return }
                    LimitRenewalCenter.shared.forget(old, session: session)
                    if created.record?.replacement?.renewLimit == true {
                        let request = LimitOrderRequest(walletID: walletID, chain: create.chain, account: create.account, sell: create.sell,
                                                        buy: create.buy, amountIn: create.amountIn, minimumOut: create.minimumOut,
                                                        validFor: create.validFor, signsOnColdDevice: false, venue: create.venue)
                        LimitRenewalCenter.shared.register(ids: created.ids, plan: created.plan, request: request, session: session, notify: notices)
                    }
                }
                if LimitReplacements.pendingAny(session.metadata.limitRenewals ?? []).isEmpty { LimitRenewalCenter.cancelEditReminder() }
            }
            // A gemea nova: o registro dela entra, e o da gemea antiga do mesmo par sai (a nova substitui a antiga cancelada).
            // Pentest de 15/12/2026, N8: so destravada (ou no proximo destravar), e so com a carteira ainda la: travado, os
            // metadados da sessao nao valem e a gravacao misturaria a lista de outra abertura.
            if let twin = created.submission?.twin {
                session.whenUnlocked { session in
                    guard session.metadata.wallets.contains(where: { $0.id == walletID }) else { return }
                    var list = session.metadata.dualTwins ?? []
                    list.removeAll { $0.id == twin.id || $0.oneInchHash.lowercased() == twin.oneInchHash.lowercased() || $0.cowUID.lowercased() == twin.cowUID.lowercased() }
                    list.append(twin)
                    session.metadata.dualTwins = list
                    try? session.persist()
                }
                if notices { Task { await LimitOrderWatch.shared.trackTwin(twin, epoch: epoch) } }
            }
            if notices, let orderID = created.ids.first, CoWProtocol.supports(create.chain),
               let uid = Hex.decode(orderID), let validTo = CoWProtocol.validTo(ofUID: uid) {
                let chainID = create.chain.id
                Task {
                    _ = await PriceAlertCenter.requestPermission()
                    await LimitOrderWatch.shared.track(id: orderID, chainID: chainID, expiresAt: Date(timeIntervalSince1970: TimeInterval(validTo)),
                                                       epoch: epoch)
                }
            }
        }
    }
}
