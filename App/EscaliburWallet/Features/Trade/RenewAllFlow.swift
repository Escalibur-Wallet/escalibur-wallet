import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import os
import SwiftUI

// "Renovar todas" em lote na carteira quente (pedido do dono, 14/12/2026; refeito em 16/12/2026 depois do teste do build 26).
// Todas as redes de uma vez: uma revisao e UMA confirmacao para cancelar as antigas de todas as redes (as redes enviam ao
// mesmo tempo, cada uma na ordem de sempre), o andamento de cada rede na tela, a prova pela regra nova (o recibo minerado da
// 1inch, o aceite da CoW; segundos, sem esperar a finalidade), e uma revisao e UMA confirmacao para criar as novas de todas as
// redes (ate 20 por rede por confirmacao). A Escalibur Cold continua no fluxo de uma ordem por vez (`OpenOrdersView`). Quem
// decide a ordem das coisas e o condutor do Kit (`RenewBatchDriver`, `RenewBatchAll.swift`); esta tela so mostra cada fase.

/// O que a tela mostra, em valores prontos (a demonstracao `-tela renovar-lote` monta os mesmos sem rede).
enum RenewAllScreen: Equatable {
    case loading(RenewAllLoading)
    case cancelReview(RenewAllCancelReview)
    case progress(RenewAllProgress)
    case createReview(RenewAllCreateReview)
    case summary(RenewAllSummary)
    case failed(String)
}

struct RenewAllLoading: Equatable {
    var text: String
    /// As moedas do lote, para a animacao (vazia: os discos neutros).
    var coins: [Asset]
}

/// Uma ordem do lote, mostrada como a linha da lista de ordens abertas (as logos, "Vende X na rede", o minimo, o preco).
struct RenewAllOrder: Equatable, Identifiable {
    var id: String
    var chain: Chain
    var sell: Asset?
    var buy: Asset?
    var amount: BigUInt
    var minimum: BigUInt
    /// Livros e prazo, ou o estado ("Na fila").
    var detail: String? = nil
    /// O motivo de ter ficado de fora, ou o aviso (em ambar).
    var notes: [String] = []
    /// Quantas ordens esta linha e (o par nas duas: duas).
    var orders: Int = 1
    /// Auditoria de 16/12/2026: o que a ordem assina alem dela, na revisao das novas: cada autorizacao (`approve`) do plano,
    /// com o token, o valor exato e quem pode gastar, como na revisao de uma ordem so.
    var lines: [String] = []
    /// Os ids das duas moedas (`Chain:contrato`), para a linha de uma moeda que o app nao resolve: o contrato curto no lugar
    /// de "um token fora da lista" (pedido do dono, 17/12/2026). nil: so a moeda resolvida conta.
    var sellID: String? = nil
    var buyID: String? = nil

    /// O valor e a moeda da linha: com a moeda resolvida, o valor e o simbolo; sem ela, o contrato curto (sem as casas, nenhum
    /// valor e dito); sem contrato, "um token fora da lista".
    static func amount(_ value: BigUInt, _ asset: Asset?, id: String?, chain: Chain) -> String {
        if asset == nil, let contract = id.flatMap({ contract(of: $0, chain: chain) }) { return Fmt.address(contract, chain: chain) }
        return OpenOrdersSection.amount(value, asset)
    }

    /// O contrato de um id de token desta rede (`base:0x...`); nil na moeda da rede e no ativo emitido (codigo e emissor).
    static func contract(of id: String, chain: Chain) -> String? {
        let prefix = chain.id + ":"
        guard id.hasPrefix(prefix) else { return nil }
        let rest = String(id.dropFirst(prefix.count))
        guard !rest.isEmpty, rest != "native", !rest.contains(":") else { return nil }
        return rest
    }
}

/// Quantas ordens novas de uma rede saem com este prazo (em dias).
struct RenewAllDeadline: Equatable, Identifiable {
    var days: Int
    var count: Int
    var id: Int { days }

    var label: String { days == 1 ? String(localized: "Prazo de 1 dia") : String(localized: "Prazo de \(days) dias") }
}

/// As contas do lote, sempre em ordens (nao em linhas).
struct RenewAllCounts: Equatable {
    var total = 0
    var cancelled = 0
    var recreated = 0
    var left = 0
    /// Build 27 (17/12/2026): as ja canceladas numa rodada anterior que esta rodada adotou (so criar). Ficam fora de "No lote",
    /// "Canceladas" e "Recriadas", com a linha propria; `adoptedRecreated`, quantas delas esta rodada criou.
    var adopted = 0
    var adoptedRecreated = 0
}

/// Um grupo de linhas com um titulo so (o motivo de ficarem como estao, a rede que nao montou).
struct RenewAllGroup: Equatable, Identifiable {
    var id: String
    var title: String
    var orders: [RenewAllOrder]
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
        /// Auditoria de 16/12/2026: o prazo de verdade de cada ordem nova (o `validFor` dela, do registro), contado por prazo,
        /// em dias; nunca um "30 dias" fixo.
        var deadlines: [RenewAllDeadline]
        var orders: [RenewAllOrder]
    }
    var networks: [Network]
    /// Build 27 (17/12/2026): nada foi cancelado (nenhuma rede enviou): o motivo no alto, e o botao e "Tentar de novo".
    var topNote: String?
    var retry = false
    /// As ja canceladas numa rodada anterior (o build 26): entram direto na criacao.
    var adopted: [RenewAllOrder] = []
    /// As redes que nao montaram (o motivo no titulo): nada delas e cancelado.
    var failed: [RenewAllGroup] = []
    var skipped: [RenewAllGroup] = []
    var counts: RenewAllCounts
    /// FIX 9a: a leitura do contrato de cada token fora da lista (uma por rede e token).
    var contracts: [RenewAllContract] = []
}

/// FIX 9a (17/12/2026): a leitura do contrato de um token comprado fora da lista, na revisao do cancelamento.
struct RenewAllContract: Equatable, Identifiable {
    var id: String
    var title: String
    var card: ContractReadingCard
    var accepted: Bool
    var unreadable: Bool
}

/// FIX 9e (17/12/2026): o tempo de cada fase do lote, so no Debug, sem endereco nem valor.
enum RenewAllTiming {
    #if DEBUG
    private static let log = Logger(subsystem: "app.escalibur.wallet", category: "renovar-lote")
    #endif

    static func note(_ phase: StaticString, since start: Date) {
        #if DEBUG
        let seconds = Date().timeIntervalSince(start)
        log.debug("\(String(describing: phase), privacy: .public): \(seconds, format: .fixed(precision: 1), privacy: .public) s")
        #endif
    }
}

struct RenewAllProgress: Equatable {
    enum Phase: Equatable { case cancelling, confirming, creating }
    struct Network: Equatable, Identifiable {
        var id: String
        var name: String
        var text: String
        var done: Bool
        /// Auditoria 2 de 17/12/2026, item 2: por que esta rede espera agora (`RenewWaitReason.text`, a 1inch limitando as
        /// chamadas), numa linha calma embaixo; nil quando ela volta a andar. Nao e erro: as linhas seguem "enviando".
        var note: String? = nil
    }
    var phase: Phase
    var networks: [Network]
    var coins: [Asset]
    var counts: RenewAllCounts
    /// Esperando so a rede (a prova): da para fechar, e o app avisa.
    var canClose: Bool
    /// Auditoria de 16/12/2026: as ordens da CoW cujo cancelamento nao saiu (ou ficou sem resposta) e que a CoW ainda mostra
    /// abertas: o lote pede a confirmacao do cancelamento delas aqui mesmo, no andamento.
    var cowPending: Int = 0
    /// Auditoria do iOS de 17/12/2026: essas ordens da CoW, como linhas (e nao so a conta).
    var cowOrders: [RenewAllOrder] = []
    /// L7: a carteira com aviso do sistema (sem passphrase). Sem ele, a tela nao promete aviso: as que faltam ficam no cartao.
    var notifies: Bool = true
    /// FIX 9c (17/12/2026): a conta de todas as redes juntas ("Cancelando: 37 de 100", "Confirmando: 91 de 100"), no lugar da
    /// frase da fase.
    var line: String? = nil
    /// Auditoria 2 de 17/12/2026, item 2: a espera de todas as redes (a 1inch limitando as chamadas enquanto os termos da
    /// taxa sao lidos, ou antes de montar de novo as que ela adiou), numa linha calma; nil sem espera.
    var waitNote: String? = nil
}

struct RenewAllCreateReview: Equatable {
    struct Network: Equatable, Identifiable {
        var id: String
        var name: String
        var orders: [RenewAllOrder]
        /// Auditoria de 16/12/2026: quantas transacoes na rede o bloco desta rede assina (as autorizacoes), e a taxa maxima
        /// delas como o teto do toque (`RenewBatchDriver.shownFee`); nil sem transacao.
        var transactions: Int = 0
        var fee: String? = nil
        /// Auditoria de 17/12/2026, M2: cada autorizacao que o bloco assina (o token, o valor exato, quem pode gastar com o
        /// endereco), no cartao da rede, sempre a mostra: a lista das ordens recolhe depois de 5 linhas.
        var approvals: [String] = []
    }
    var networks: [Network]
    /// Build 27: as redes que nao cancelaram nesta rodada (o motivo no titulo), no alto da revisao.
    var failed: [RenewAllGroup] = []
    /// Cada revisao montada tem o seu numero: a tela marca o que mostrou (`markReviewShown`) a cada revisao que aparece, mesmo
    /// igual a anterior.
    var generation: Int = 0
    /// As que ainda esperam a confirmacao do cancelamento: entram no envio assim que a rede confirmar (ate uns 3 minutos).
    var waiting: [RenewAllOrder] = []
    var excluded: [RenewAllOrder] = []
    /// O texto da marca de preco abaixo de 98% (uma so, listando as ordens); nil sem nenhuma.
    var consentText: String?
    /// Auditoria de 17/12/2026, L1: a marca das antigas canceladas ha mais de 24 h, com a idade de cada uma; nil sem nenhuma.
    var staleText: String? = nil
    /// O texto da marca "as duas podem executar" (a linha que vai aos dois livros); nil sem nenhuma.
    var doubleText: String?
    var more: Int
    /// Quantas ordens novas a confirmacao cria, em linhas (a nas duas conta uma, como na lista de ordens abertas).
    var newOrders: Int
    var counts: RenewAllCounts
    var cowStillOpen: Int = 0
    /// Auditoria 2 de 17/12/2026, itens 2 e 6: a montagem adiou linhas da 1inch porque ela limitava as chamadas
    /// (`RenewCreatePrep.waitReason`): o motivo, numa linha calma, e as linhas adiadas (as antigas), que entram sozinhas na
    /// confirmacao seguinte. Nao e recusa: nada delas foi assinado.
    var waitNote: String? = nil
    var limited: [RenewAllOrder] = []
}

struct RenewAllSummary: Equatable {
    var created: [RenewAllOrder]
    var notCreated: [RenewAllOrder]
    var waiting: [RenewAllOrder]
    var skipped: [RenewAllGroup]
    var counts: RenewAllCounts
    var canRetry: Bool
    /// Auditoria 2 de 17/12/2026, item 6: as que esperam a 1inch liberar as chamadas (adiadas por ela), com o motivo no titulo;
    /// nunca entre as nao criadas.
    var limited: [RenewAllOrder] = []

    /// As ordens que esta rodada tentou recriar (as criadas, as que nao sairam e as que ainda esperam).
    /// Em linhas, como a lista de ordens abertas (o par nas duas e uma).
    var planned: Int { counts.recreated + counts.adoptedRecreated + notCreated.count + waiting.count + limited.count }
}

/// Re-auditoria do iOS de 17/12/2026: a fila das rodadas da criacao e a conta do resumo, sem rede e sem sessao (testada
/// sozinha, `RenewAllRoundTests`). A unidade e a da lista de ordens abertas: uma linha (o par nas duas e uma linha so), no
/// cabecalho, nos contadores e nas listas.
struct RenewAllRound: Equatable {
    /// Por rede, as antigas alem do bloco mostrado (o `remaining` da montagem). O toque remonta so o bloco; estas entram no
    /// bloco seguinte, e nunca se perdem (M1).
    private(set) var blockRemaining: [String: [String]] = [:]

    /// Auditoria 2 de 17/12/2026, item 6: das antigas na fila, as (minusculas) que a 1inch adiou: a montagem com 429
    /// (`RenewCreatePrep.waitReason`) ou o envio parado por ela alem da paciencia (`RenewCreateReport.waitReason`). Ficam
    /// esperando, com o motivo, e entram sozinhas no bloco seguinte: nunca "nao criadas".
    private(set) var limited: Set<String> = []

    var hasMoreOlds: Bool { blockRemaining.values.contains { !$0.isEmpty } }
    var count: Int { blockRemaining.values.reduce(0) { $0 + $1.count } }
    /// Quantas da fila esperam a 1inch (fora do "mais N na confirmacao seguinte", que conta as outras).
    var limitedCount: Int { blockRemaining.values.reduce(0) { $0 + $1.filter { limited.contains($0.lowercased()) }.count } }

    /// Uma revisao nova: a fila volta a ser so o que esta montagem deixou para depois (e as marcas da 1inch, as dela).
    mutating func reset() {
        blockRemaining = [:]
        limited = []
    }

    /// Mais antigas para depois nesta rede (cada uma uma vez). `limited`: a 1inch as adiou (item 6).
    mutating func carry(_ ids: [String], chainID: String, limited: Bool = false) {
        for id in ids {
            if limited { self.limited.insert(id.lowercased()) }
            guard !(blockRemaining[chainID] ?? []).contains(where: { $0.lowercased() == id.lowercased() }) else { continue }
            blockRemaining[chainID, default: []].append(id)
        }
    }

    /// A rede sai da fila (nao montou): devolve o que ela tinha para depois.
    mutating func drop(_ chainID: String) -> [String] {
        let ids = blockRemaining[chainID] ?? []
        blockRemaining[chainID] = nil
        limited.subtract(ids.map { $0.lowercased() })
        return ids
    }

    /// Item 6: destas antigas, as que esperam a 1inch (na fila, adiadas por ela). O resumo as mostra esperando, com o motivo.
    func waitingForOneInch(_ olds: [String]) -> [String] {
        let queued = Set(blockRemaining.values.flatMap { $0 }.map { $0.lowercased() })
        return olds.filter { limited.contains($0.lowercased()) && queued.contains($0.lowercased()) }
    }

    // MARK: O andamento da criacao

    /// Auditoria 2 de 17/12/2026, item 3: a conta de uma rede ("Criando: X de N").
    struct CreateCount: Equatable {
        var done = 0
        var total = 0
    }

    /// Por rede, a conta do envio em curso. O Kit manda a CONTAGEM de respondidas (nao a posicao da ordem), e com o trilho da
    /// CoW (ate 4 ao mesmo tempo) as chamadas podem chegar fora da ordem em que foram contadas: a conta de cada rede so sobe.
    private(set) var createCounts: [String: CreateCount] = [:]

    /// Um envio novo: as contas comecam do zero.
    mutating func resetCreateCounts() { createCounts = [:] }

    /// Mais uma resposta de uma rede (`createProgress`): a maior contagem vista, nunca acima do total.
    @discardableResult
    mutating func noteCreated(chainID: String, done: Int, total: Int) -> CreateCount {
        var count = createCounts[chainID] ?? CreateCount()
        count.total = max(count.total, total)
        count.done = min(max(count.done, done), count.total)
        createCounts[chainID] = count
        return count
    }

    /// Todas as redes juntas ("Criando: 37 de 100").
    var createdSoFar: CreateCount {
        createCounts.values.reduce(into: CreateCount()) { sum, count in
            sum.done += count.done
            sum.total += count.total
        }
    }

    /// O pedido do bloco seguinte: as de agora (`next`, primeiro) e o resto de cada rede, cada antiga uma vez.
    func next(_ next: [String: [String]]) -> [String: [String]] {
        var ready = next
        for (chainID, ids) in blockRemaining {
            for id in ids where !(ready[chainID] ?? []).contains(where: { $0.lowercased() == id.lowercased() }) {
                ready[chainID, default: []].append(id)
            }
        }
        return ready.filter { !$0.value.isEmpty }
    }

    /// O resumo: as nao criadas uma vez por linha (a primeira com o motivo dela), nunca a que foi criada ou ainda espera; e a
    /// antiga da rodada que nenhuma lista mostra (`line`, com o aviso), que conta como nao criada, nunca como sucesso.
    static func tally(created: [RenewAllOrder], notCreated: [RenewAllOrder], waiting: [RenewAllOrder], elsewhere: [RenewAllOrder],
                      olds: [String], line: (String) -> RenewAllOrder?) -> (notCreated: [RenewAllOrder], leftover: [RenewAllOrder]) {
        var seen = Set((created + waiting).map { $0.id.lowercased() })
        var once: [RenewAllOrder] = []
        for item in notCreated where seen.insert(item.id.lowercased()).inserted { once.append(item) }
        seen.formUnion(elsewhere.map { $0.id.lowercased() })
        var leftover: [RenewAllOrder] = []
        for old in olds where seen.insert(old.lowercased()).inserted {
            if let item = line(old) { leftover.append(item) }
        }
        return (once, leftover)
    }
}

struct RenewAllFlow: View {
    /// Pentest de 15/12/2026, N3: o app travou no meio do envio do lote.
    static let lockedNote = String(localized: "O app travou durante o envio. O que ainda não tinha saído não foi enviado; cada linha diz o que ficou.")
    enum Start: Identifiable {
        case fresh(rows: [OpenOrderRow], books: LimitOrderVenue)
        /// A retomada: as trocas gravadas (as antigas, pelo id), pela pergunta "Criar as N ordens novas agora?" ou pela faixa da
        /// lista de ordens. Abre no andamento (se alguma ainda confirma) e depois na criacao.
        case resume(oldOrderIDs: [String])

        var id: String {
            switch self {
            case .fresh(let rows, let books): "novo-\(books.rawValue)-\(rows.map(\.id).joined(separator: ","))"
            case .resume(let ids): "retomar-\(ids.joined(separator: ","))"
            }
        }
    }

    let start: Start
    #if DEBUG
    /// So a demonstracao (`-tela renovar-lote`): a tela parada neste estado, sem rede e sem assinar nada. Fora do build de
    /// teste, nem existe (auditoria do iOS de 17/12/2026).
    var demo: RenewAllScreen?
    #endif
    let onClose: () -> Void

    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    @Environment(Portfolio.self) private var portfolio
    @Environment(\.scenePhase) private var scenePhase
    @State private var screen: RenewAllScreen = .loading(RenewAllLoading(text: String(localized: "Montando o lote…"), coins: []))
    @State private var runner: RenewAllRunner?
    @State private var busy = false
    @State private var consent = false
    @State private var doubleAck = false
    @State private var staleAck = false
    @State private var note: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            if case .loading(let loading) = screen {
                // O carregando no meio da tela (pedido do dono, 16/12/2026: antes, um girador pequeno no canto).
                RenewCoinsLoader(coins: loading.coins, text: loading.text)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, Space.gutter)
                    .accessibilityIdentifier("renovar-lote-carregando")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.lg) {
                        content
                        if let note {
                            Text(note).typeStyle(.note).foregroundStyle(Palette.caution)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("renovar-lote-nota")
                        }
                    }
                    // A margem padrao: sem isto, o conteudo mais estreito que a tela ficava no meio do ScrollView (o resumo
                    // empurrado ~100 pt para a direita no aparelho do dono, 16/12/2026).
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.gutter)
                    .padding(.vertical, Space.base)
                }
                .defaultScrollAnchor(demoAnchor)
            }
            footer
        }
        .background(Palette.void.ignoresSafeArea())
        .task {
            #if DEBUG
            if let demo { screen = demo; return }
            #endif
            let runner = RenewAllRunner(start: start, session: session, auth: auth, portfolio: portfolio)
            runner.onScreen = { screen = $0 }
            self.runner = runner
            busy = true
            let next = await runner.perform { await $0.begin() }
            busy = false
            note = runner.lastNote
            screen = next
        }
        // A tela acesa enquanto um passo trabalha (montando, cancelando, conferindo, enviando), e de volta ao normal em toda saida.
        .onChange(of: keepsAwake, initial: true) { _, awake in UIApplication.shared.isIdleTimerDisabled = awake }
        // Pentest de 15/12/2026, A1: fechar no meio de um passo (a tela some, o app trava) nao solta as trocas ja: o passo em
        // curso termina (o envio nao para no meio; a espera da prova para na passada seguinte), e so entao
        // `RenewAllRunner.close` solta o que o lote tomou.
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            runner?.close()
        }
        // O app travou: a tela some com a arvore, mas pede ja aqui, sem depender da ordem do `onDisappear` (14/12/2026).
        .onChange(of: session.phase) { _, phase in if phase != .unlocked { runner?.close() } }
        // Auditoria do iOS de 17/12/2026, M3: o app so foi para o fundo (o iOS pode encerra-lo la): o aviso "Falta criar a ordem
        // nova" fica agendado se sobrou troca desta rodada; de volta com a tela aberta, sai.
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: runner?.wentToBackground()
            case .active: runner?.cameBack()
            default: break
            }
        }
        // Arrastar para fechar fica preso enquanto um passo roda, como o X.
        .interactiveDismissDisabled(!closable)
    }

    /// A demonstracao com `-rolar-fim` abre rolada ate o fim (as caixas de aceite da criacao, 15/12/2026); fora dela, o alto.
    private var demoAnchor: UnitPoint {
        #if DEBUG
        if demo != nil, DebugDemo.arguments.contains("-rolar-fim") { return .bottom }
        #endif
        return .top
    }

    /// Um passo do lote em curso (montando, cancelando, criando, enviando).
    private var stepRunning: Bool {
        if busy { return true }
        switch screen {
        case .loading: return true
        // O andamento parado no pedido da CoW espera o dono, e nao um passo.
        case .progress(let progress): return progress.cowPending == 0
        default: return false
        }
    }

    private var isDemo: Bool {
        #if DEBUG
        return demo != nil
        #else
        return false
        #endif
    }

    private var keepsAwake: Bool { !isDemo && stepRunning }

    /// O X e o arrastar: presos enquanto um passo assina ou envia (A1); soltos na espera da prova (o app avisa depois).
    private var closable: Bool {
        if case .progress(let progress) = screen { return progress.canClose }
        return !stepRunning
    }

    // MARK: Cabecalho e rodape

    private var header: some View {
        HStack {
            Text(title).typeStyle(.heading).foregroundStyle(Palette.ink)
            Spacer()
            Button { close() } label: {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(closable ? Palette.inkSoft : Palette.inkMuted)
                    .frame(width: Height.bar, height: Height.bar)
            }
            .disabled(!closable)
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
        case .progress(let progress):
            switch progress.phase {
            case .cancelling: String(localized: "Cancelando as ordens")
            case .confirming: String(localized: "Conferindo os cancelamentos")
            case .creating: String(localized: "Criando as ordens")
            }
        case .createReview: String(localized: "Criar as ordens novas")
        case .summary: String(localized: "Resumo")
        }
    }

    @ViewBuilder
    private var footer: some View {
        ActionFooter {
            switch screen {
            case .cancelReview(let review):
                if review.networks.isEmpty {
                    // Build 27: nenhuma rede montou: monta de novo as que falharam.
                    PrimaryButton(title: String(localized: "Tentar de novo"), loading: busy) { act { await $0.retryCancel() } }
                        .accessibilityIdentifier("renovar-lote-tentar-cancelar")
                } else {
                    PrimaryButton(title: review.retry ? String(localized: "Tentar de novo") : String(localized: "Cancelar as ordens"),
                                  loading: busy) { act { await $0.confirmCancel() } }
                        .accessibilityIdentifier("renovar-lote-cancelar")
                }
            case .progress(let progress):
                if progress.cowPending > 0 {
                    PrimaryButton(title: String(localized: "Confirmar o cancelamento na CoW"), loading: busy) { act { await $0.resendCoW() } }
                        .accessibilityIdentifier("renovar-lote-cow-confirmar")
                    // L3: a CoW pendente nao segura as prontas: elas seguem, e a da CoW espera a prova (ou o cartao da lista).
                    SecondaryButton(title: String(localized: "Criar as prontas agora")) { act { await $0.createReadyNow() } }
                        .accessibilityIdentifier("renovar-lote-criar-prontas")
                }
                if progress.canClose {
                    TertiaryButton(title: progress.notifies ? String(localized: "Fechar e avisar depois") : String(localized: "Fechar")) { close() }
                        .accessibilityIdentifier("renovar-lote-fechar-espera")
                } else {
                    PrimaryButton(title: String(localized: "Enviando…"), enabled: false, loading: true) {}
                }
            case .createReview(let review):
                if review.cowStillOpen > 0 {
                    SecondaryButton(title: String(localized: "Cancelar na CoW de novo")) { act { await $0.resendCoW() } }
                        .accessibilityIdentifier("renovar-lote-cow-de-novo")
                }
                // Bug hunt M1: nada pronto ainda: "Conferir de novo" (a espera das provas), nunca "Criar as 0 ordens novas".
                PrimaryButton(title: review.newOrders == 0 ? String(localized: "Conferir de novo")
                              : review.newOrders == 1 ? String(localized: "Criar a ordem nova")
                              : String(localized: "Criar as \(review.newOrders) ordens novas"),
                              enabled: (review.consentText == nil || consent) && (review.doubleText == nil || doubleAck)
                                  && (review.staleText == nil || staleAck)
                                  // Auditoria 4 de 17/12/2026: no teto da montagem sem motivo, as linhas da fila (`more`) tambem.
                                  && (review.newOrders > 0 || !review.waiting.isEmpty || review.waitNote != nil || review.more > 0),
                              loading: busy) {
                    act { await $0.confirmCreate() }
                }
                .accessibilityIdentifier("renovar-lote-criar")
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
        // Build 27: a nota fica na tela enquanto o passo roda (antes sumia no toque, e o motivo do "Tentar de novo" com ela).
        Task {
            let next = await runner.perform(step)
            busy = false
            if case .createReview = next { consent = false; doubleAck = false; staleAck = false }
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
        case .loading:
            EmptyView()
        case .failed(let text):
            Text(text).typeStyle(.body).foregroundStyle(Palette.ink).accessibilityIdentifier("renovar-lote-erro")
        case .cancelReview(let review): cancelReview(review)
        case .progress(let progress): progressView(progress)
        case .createReview(let review):
            // Auditoria final de 16/12/2026: o que a revisao das novas mostra fica guardado (`markShown`) quando ela aparece na
            // tela, e de novo a cada revisao nova (o numero dela), nunca quando o bloco e montado.
            VStack(alignment: .leading, spacing: Space.lg) { createReview(review) }
                .task(id: review.generation) { runner?.markReviewShown() }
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

    private func sectionTitle(_ text: String) -> some View {
        Text(text).typeStyle(.label).foregroundStyle(Palette.inkMuted)
    }

    @ViewBuilder
    private func cancelReview(_ review: RenewAllCancelReview) -> some View {
        if let top = review.topNote {
            Text(top).typeStyle(.body).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("renovar-lote-nada-cancelado")
        }
        RenewCountsView(counts: review.counts)
        Text("As ordens antigas de todas as redes são canceladas numa confirmação só: as da CoW por assinatura, sem taxa; as da 1inch numa transação por rede, com a taxa da rede. Assim que a rede confirmar cada cancelamento, as novas aparecem para você conferir e criar.")
            .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
        // FIX 9a: a leitura do contrato de cada token fora da lista, o mesmo cartao da revisao de uma ordem so; o aceite do
        // risco alto (ou o "Ler de novo") monta o lote de novo, com as linhas dele.
        if !review.contracts.isEmpty, !review.retry {
            VStack(alignment: .leading, spacing: Space.lg) {
                ForEach(review.contracts) { contract in
                    VStack(alignment: .leading, spacing: Space.sm) {
                        Text(contract.title).typeStyle(.label).foregroundStyle(Palette.inkMuted)
                        ContractReadingCardView(card: contract.card, retrying: busy,
                                                onRetry: contract.unreadable ? { act { await $0.rereadContract(contract.id) } } : nil) {
                            if let refusal = contract.card.refusesTrade {
                                Text(refusal).typeStyle(.note).foregroundStyle(Palette.down).fixedSize(horizontal: false, vertical: true)
                                    .padding(.top, Space.base)
                            }
                            if let consent = contract.card.riskConsent {
                                ConsentCheckbox(checked: Binding(get: { contract.accepted }, set: { value in
                                    act { await $0.setContractAccepted(contract.id, value) }
                                }), text: consent, surface: .clear, inset: 0)
                                .padding(.top, Space.base)
                                .accessibilityIdentifier("renovar-lote-aceite-\(contract.id)")
                            }
                        }
                    }
                }
            }
            .accessibilityIdentifier("renovar-lote-leituras")
        }
        ForEach(review.networks) { network in
            VStack(alignment: .leading, spacing: Space.sm) {
                card {
                    Text(network.name).typeStyle(.heading).foregroundStyle(Palette.ink)
                    // L5 (17/12/2026): uma unidade por linha da tabela; a do lote diz as duas quando o par conta duas ordens.
                    row(String(localized: "No lote"), RenewAllTexts.rowsAndOrders(rows: network.orders.count,
                                                                                  orders: network.cowCancels + network.oneInchCancels))
                    if network.cowCancels > 0 {
                        row(String(localized: "Cancelar na CoW"), RenewAllTexts.orders(network.cowCancels) + " · " + String(localized: "sem taxa"))
                    }
                    if network.oneInchCancels > 0 {
                        row(String(localized: "Cancelar na 1inch"), RenewAllTexts.orders(network.oneInchCancels) + " · "
                            + String(localized: "até \(network.oneInchFee ?? "")"))
                    }
                    if network.cowCreates > 0 { row(String(localized: "Criar na CoW"), RenewAllTexts.orders(network.cowCreates)) }
                    if network.oneInchCreates > 0 { row(String(localized: "Criar na 1inch"), RenewAllTexts.orders(network.oneInchCreates)) }
                    if network.bothCreates > 0 {
                        row(String(localized: "Criar nas duas"), RenewAllTexts.rowsAndOrders(rows: network.bothCreates, orders: network.bothCreates * 2))
                    }
                    if network.twins > 0 { row(String(localized: "Com o prazo da que fica"), RenewAllTexts.orders(network.twins)) }
                    ForEach(network.deadlines) { deadline in row(deadline.label, "\(deadline.count)") }
                }
                RenewOrderList(orders: network.orders, id: "renovar-lote-rede-\(network.id)-ordens")
            }
            .accessibilityIdentifier("renovar-lote-rede-\(network.id)")
        }
        if !review.adopted.isEmpty {
            RenewOrderGroup(title: String(localized: "Já canceladas, só falta criar"), orders: review.adopted, id: "renovar-lote-ja-canceladas")
        }
        ForEach(review.failed) { group in RenewOrderGroup(title: group.title, orders: group.orders, id: "renovar-lote-rede-falhou-\(group.id)") }
        if !review.skipped.isEmpty {
            VStack(alignment: .leading, spacing: Space.base) {
                Text("Ficam como estão").typeStyle(.heading).foregroundStyle(Palette.ink)
                ForEach(review.skipped) { group in RenewOrderGroup(title: group.title, orders: group.orders, id: "renovar-lote-de-fora-\(group.id)") }
            }
            .accessibilityIdentifier("renovar-lote-de-fora")
        }
    }

    @ViewBuilder
    private func progressView(_ progress: RenewAllProgress) -> some View {
        RenewCoinsLoader(coins: progress.coins, text: progress.line ?? progressLine(progress))
            .frame(maxWidth: .infinity)
            .padding(.vertical, Space.base)
            .accessibilityIdentifier("renovar-lote-andamento")
        // Auditoria 2 de 17/12/2026, item 2: a espera de todas as redes, calma (nao e erro).
        if let wait = progress.waitNote {
            Text(wait).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("renovar-lote-espera")
        }
        RenewCountsView(counts: progress.counts)
        VStack(spacing: Space.xs) {
            ForEach(progress.networks) { network in
                VStack(alignment: .leading, spacing: Space.xxs) {
                    HStack(spacing: Space.sm) {
                        Text(network.name).typeStyle(.row).foregroundStyle(Palette.ink)
                        Spacer(minLength: Space.sm)
                        Text(network.text).typeStyle(.note).foregroundStyle(network.done ? Palette.ink : Palette.inkSoft)
                            .multilineTextAlignment(.trailing)
                        if network.done {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.up).accessibilityHidden(true)
                        } else {
                            ProgressView().tint(Palette.inkSoft).accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: Height.rowCompact)
                    // Item 2: a rede esperando a 1inch liberar as chamadas; as linhas dela seguem enviando.
                    if let note = network.note {
                        Text(note).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, Space.sm)
                    }
                }
                .padding(.horizontal, Space.md)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("renovar-lote-andamento-\(network.id)")
            }
        }
        if progress.cowPending > 0 {
            Text(RenewAllTexts.cowPending(progress.cowPending))
                .typeStyle(.body).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("renovar-lote-cow-pendente")
            if !progress.cowOrders.isEmpty { RenewOrderList(orders: progress.cowOrders, id: "renovar-lote-cow-pendente-lista") }
        }
        if progress.canClose {
            // L7: a carteira com passphrase nao tem aviso do sistema: a tela nao o promete.
            Text(progress.notifies ? String(localized: "Pode fechar: o app avisa quando der para criar as novas.")
                 : String(localized: "Pode fechar: as que faltam ficam no cartão da lista de ordens, para criar quando você abrir o app."))
                .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func progressLine(_ progress: RenewAllProgress) -> String {
        switch progress.phase {
        case .cancelling: String(localized: "Cancelando as ordens")
        case .confirming: String(localized: "Conferindo os cancelamentos")
        case .creating: String(localized: "Criando as ordens")
        }
    }

    @ViewBuilder
    private func createReview(_ review: RenewAllCreateReview) -> some View {
        if !review.failed.isEmpty {
            VStack(alignment: .leading, spacing: Space.base) {
                Text("Redes que não cancelaram").typeStyle(.heading).foregroundStyle(Palette.caution)
                ForEach(review.failed) { group in RenewOrderGroup(title: group.title, orders: group.orders, id: "renovar-lote-criar-falhou-\(group.id)") }
            }
            .accessibilityIdentifier("renovar-lote-redes-nao-cancelaram")
        }
        RenewCountsView(counts: review.counts)
        // Bug hunt M1 (17/12/2026): sem nenhuma pronta, a revisao nao diz que os cancelamentos confirmaram. Auditoria 2 (item 6):
        // so a espera da 1inch (o teto passou), o motivo dela abaixo basta.
        if !(review.networks.isEmpty && review.waiting.isEmpty && review.waitNote != nil) {
            Text(review.networks.isEmpty
                 ? String(localized: "Ainda confirmando os cancelamentos. As ordens novas aparecem aqui assim que a rede confirmar.")
                 : String(localized: "Os cancelamentos foram confirmados na rede. Confira as ordens novas: cada uma vende o que restava, pelo mesmo mínimo."))
                .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
        }
        ForEach(review.networks) { network in
            VStack(alignment: .leading, spacing: Space.sm) {
                // FIX 9b (17/12/2026): todas as linhas numa revisao so; as primeiras e o "Ver todas", como as outras listas.
                RenewOrderGroup(title: network.name, orders: network.orders, id: "renovar-lote-criar-\(network.id)")
                // Auditoria de 16/12/2026: o que a confirmacao assina na rede, alem das ordens (que sao assinaturas, sem taxa).
                card {
                    row(String(localized: "Transações"), network.transactions == 0 ? String(localized: "Nenhuma") : "\(network.transactions)")
                    if let fee = network.fee { row(String(localized: "Taxa da rede (máxima)"), String(localized: "até \(fee)")) }
                    ForEach(Array(network.approvals.enumerated()), id: \.offset) { _, text in
                        Text(text).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityIdentifier("renovar-lote-criar-\(network.id)-rede")
            }
        }
        if !review.waiting.isEmpty {
            RenewOrderGroup(title: String(localized: "Ainda confirmando o cancelamento"), orders: review.waiting, id: "renovar-lote-confirmando")
        }
        // Auditoria 2 de 17/12/2026, itens 2 e 6: as que a 1inch adiou (o motivo no titulo); entram sozinhas na confirmacao
        // seguinte. Sem linha da fila (so as sem antiga), so o motivo, numa linha calma.
        if let wait = review.waitNote {
            if review.limited.isEmpty {
                Text(wait).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("renovar-lote-espera")
            } else {
                RenewOrderGroup(title: wait, orders: review.limited, id: "renovar-lote-esperando-1inch")
            }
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
        if let text = review.staleText {
            Toggle(isOn: $staleAck) { Text(text).typeStyle(.note).foregroundStyle(Palette.ink) }
                .tint(Palette.accent)
                .accessibilityIdentifier("renovar-lote-aceite-antigas")
        }
        if !review.excluded.isEmpty {
            RenewOrderGroup(title: String(localized: "Não entram agora"), orders: review.excluded, id: "renovar-lote-excluidas")
        }
    }

    @ViewBuilder
    private func summaryView(_ summary: RenewAllSummary) -> some View {
        RenewResultHeader(recreated: summary.counts.recreated + summary.counts.adoptedRecreated, planned: summary.planned)
        RenewCountsView(counts: summary.counts)
        // O que falhou vem antes das criadas: e o que pede atencao (e o "Tentar de novo"), e numa lista longa de criadas ficava
        // abaixo da dobra (16/12/2026).
        if !summary.notCreated.isEmpty {
            RenewOrderGroup(title: String(localized: "Não criadas"), orders: summary.notCreated, id: "renovar-lote-nao-criadas")
        }
        if !summary.waiting.isEmpty {
            RenewOrderGroup(title: String(localized: "Ainda confirmando o cancelamento"), orders: summary.waiting, id: "renovar-lote-ainda-confirmando")
        }
        // Auditoria 2 de 17/12/2026, item 6: as que esperam a 1inch, com o motivo no titulo (nunca entre as nao criadas).
        if !summary.limited.isEmpty {
            RenewOrderGroup(title: RenewWaitReason.oneInchRateLimited.text, orders: summary.limited, id: "renovar-lote-resumo-esperando-1inch")
        }
        if !summary.notCreated.isEmpty || !summary.waiting.isEmpty || !summary.limited.isEmpty {
            // Correcao I (14/12/2026): as linhas daqui nao tem todas a antiga cancelada (as que sairam do lote, as gemeas sem
            // antiga); cada uma diz o que aconteceu.
            Text("Cada linha diz o que aconteceu com a ordem antiga. Onde ela já foi cancelada, o app pergunta de novo se quer criar a nova; nada é criado sem você.")
                .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
        }
        if !summary.created.isEmpty {
            RenewOrderGroup(title: String(localized: "Criadas"), orders: summary.created, id: "renovar-lote-criadas")
        }
        if !summary.skipped.isEmpty {
            VStack(alignment: .leading, spacing: Space.base) {
                Text("Ficam como estão").typeStyle(.heading).foregroundStyle(Palette.ink)
                ForEach(summary.skipped) { group in RenewOrderGroup(title: group.title, orders: group.orders, id: "renovar-lote-resumo-fora-\(group.id)") }
            }
        }
    }
}

// MARK: As pecas da tela

/// A linha de uma ordem no lote: o mesmo desenho da lista de ordens abertas (pedido do dono, 16/12/2026: "pôr a logo igual
/// das ordens abertas"), com as duas moedas (a vendida e a comprada, com a rede) como no swap limite.
struct RenewOrderRow: View {
    let order: RenewAllOrder

    var body: some View {
        HStack(spacing: Space.sm) {
            RenewPairLogos(sell: order.sell, buy: order.buy, chain: order.chain)
            VStack(alignment: .leading, spacing: 2) {
                Text("Vende \(RenewAllOrder.amount(order.amount, order.sell, id: order.sellID, chain: order.chain)) na \(order.chain.name)")
                    .typeStyle(.row).foregroundStyle(Palette.ink)
                Text("por no mínimo \(RenewAllOrder.amount(order.minimum, order.buy, id: order.buyID, chain: order.chain))")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                if let price = OpenOrdersSection.limitPrice(sold: order.amount, minimum: order.minimum, sell: order.sell, buy: order.buy) {
                    Text(price).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1).minimumScaleFactor(0.8)
                }
                if let detail = order.detail {
                    Text(detail).typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(order.lines, id: \.self) { text in
                    Text(text).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(order.notes, id: \.self) { text in
                    Text(text).typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: Height.row)
        .padding(.vertical, Space.xxs)
        .accessibilityElement(children: .combine)
    }
}

/// As duas moedas da ordem, a vendida na frente e a comprada atras com a marca da rede.
struct RenewPairLogos: View {
    let sell: Asset?
    let buy: Asset?
    let chain: Chain
    static let size: CGFloat = 36

    var body: some View {
        ZStack(alignment: .topLeading) {
            logo(buy, network: chain).offset(x: Self.size * 0.6)
            logo(sell, network: nil)
        }
        .frame(width: Self.size * 1.6, height: Self.size, alignment: .leading)
        .accessibilityHidden(true)
    }

    private func logo(_ asset: Asset?, network: Chain?) -> some View {
        // Auditoria de 17/12/2026, L6: a marca de fora da lista pela lista de verdade, e nao pela origem gravada da moeda.
        // A moeda da rede nao e token de lista nenhuma: nunca leva a marca.
        let unverified = asset.map { asset in
            if case .native = asset.kind { return false }
            return !ContractReading.listed(asset)
        } ?? false
        return CoinLogo(coingeckoID: asset?.coingeckoID, symbol: asset?.symbol ?? "?", size: Self.size, network: network,
                        ringColor: Palette.void, unverified: unverified, logoAsset: unverified ? asset : nil)
    }
}

/// Uma lista de ordens com divisorias; acima de `limit`, as primeiras e o "Ver todas".
struct RenewOrderList: View {
    let orders: [RenewAllOrder]
    let id: String
    var limit: Int? = 5
    @State private var expanded = Self.demoExpanded

    /// So a demonstracao (`-tela renovar-lote ... -ver-todas`): as listas abrem com todas as linhas, para a captura.
    private static var demoExpanded: Bool {
        #if DEBUG
        return DebugDemo.enabled && DebugDemo.arguments.contains("-ver-todas")
        #else
        return false
        #endif
    }

    var body: some View {
        let shown = expanded || limit == nil ? orders : Array(orders.prefix(limit ?? orders.count))
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.offset) { index, order in
                if index > 0 { Divider().overlay(Palette.edge) }
                RenewOrderRow(order: order).accessibilityIdentifier("\(id)-\(index)")
            }
            if let limit, orders.count > limit {
                Button { withAnimation(Motion.fade) { expanded.toggle() } } label: {
                    Text(expanded ? String(localized: "Ver menos") : String(localized: "Ver todas (\(orders.count))"))
                        .typeStyle(.action).foregroundStyle(Palette.ink)
                        .frame(maxWidth: .infinity, minHeight: Height.bar, alignment: .leading)
                }
                .accessibilityIdentifier("\(id)-ver-todas")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier(id)
    }
}

/// Um grupo: o titulo (o motivo, uma vez so) com quantas ordens, e as linhas.
struct RenewOrderGroup: View {
    let title: String
    let orders: [RenewAllOrder]
    let id: String
    var limit: Int? = 5

    /// Em linhas, como a lista de ordens abertas (o par nas duas e uma).
    private var count: Int { orders.count }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
                Text(title).typeStyle(.row).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Space.sm)
                Text(RenewAllTexts.orders(count)).typeStyle(.note).foregroundStyle(Palette.inkSoft)
            }
            RenewOrderList(orders: orders, id: "\(id)-lista", limit: limit)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier(id)
    }
}

/// As contas do lote, em ordens: no lote, canceladas, recriadas, ficam como estao.
struct RenewCountsView: View {
    let counts: RenewAllCounts

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: 0) {
                cell(counts.total, String(localized: "No lote"))
                cell(counts.cancelled, String(localized: "Canceladas"))
                cell(counts.recreated, String(localized: "Recriadas"))
                cell(counts.left, String(localized: "Ficam"))
            }
            .padding(.vertical, Space.sm)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("renovar-lote-contas")
            // Build 27: as adotadas (ja canceladas antes) com a linha propria, fora das contas acima.
            if counts.adopted > 0 {
                Text("Fora destas contas: \(counts.adopted) já canceladas antes, só falta criar (\(counts.adoptedRecreated) criadas).")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("renovar-lote-contas-adotadas")
            }
        }
    }

    private func cell(_ value: Int, _ label: String) -> some View {
        VStack(spacing: Space.xxs) {
            Text("\(value)").typeStyle(.heading).foregroundStyle(Palette.ink).monospacedDigit()
            Text(label).typeStyle(.label).foregroundStyle(Palette.inkMuted).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
    }
}

/// O resultado no alto do resumo: o check com "N de M ordens recriadas", ou a variante parcial (ambar) ou sem nenhuma.
struct RenewResultHeader: View {
    let recreated: Int
    let planned: Int

    var body: some View {
        let all = recreated > 0 && recreated >= planned
        VStack(spacing: Space.sm) {
            Image(systemName: all ? "checkmark" : recreated > 0 ? "exclamationmark" : "xmark")
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(all ? Palette.onLime : Palette.void)
                .frame(width: 64, height: 64)
                .background(Circle().fill(all ? Palette.up : recreated > 0 ? Palette.caution : Palette.inkSoft))
                .accessibilityHidden(true)
            Text(recreated > 0 ? String(localized: "\(recreated) de \(planned) ordens recriadas") : String(localized: "Nenhuma ordem foi recriada"))
                .typeStyle(.title).foregroundStyle(Palette.ink).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Space.sm)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("renovar-lote-resultado")
    }
}

/// O carregando do lote: as moedas do lote numa onda suave, no meio, com o texto embaixo. Parado com "reduzir movimento".
struct RenewCoinsLoader: View {
    let coins: [Asset]
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    static let size: CGFloat = 44

    private var shown: [Asset?] {
        let unique = coins.reduce(into: [Asset]()) { list, asset in
            if !list.contains(where: { $0.coingeckoID != nil && $0.coingeckoID == asset.coingeckoID || $0.id == asset.id }) { list.append(asset) }
        }
        return unique.isEmpty ? [nil, nil, nil] : Array(unique.prefix(5)).map { $0 }
    }

    var body: some View {
        VStack(spacing: Space.base) {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
                let time = context.date.timeIntervalSinceReferenceDate
                HStack(spacing: -Space.xs) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { index, asset in
                        coin(asset)
                            .offset(y: reduceMotion ? 0 : -8 * max(0, sin(time * 2.2 - Double(index) * 0.6)))
                            .zIndex(Double(shown.count - index))
                    }
                }
                .frame(height: Self.size + 12, alignment: .bottom)
            }
            .accessibilityHidden(true)
            Text(text).typeStyle(.body).foregroundStyle(Palette.inkSoft).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func coin(_ asset: Asset?) -> some View {
        if let asset {
            CoinLogo(coingeckoID: asset.coingeckoID, symbol: asset.symbol, size: Self.size, ringColor: Palette.void,
                     unverified: asset.origin != nil, logoAsset: asset.origin != nil ? asset : nil)
        } else {
            Circle().fill(Palette.rail).overlay(Circle().stroke(Palette.edgeStrong, lineWidth: 1))
                .frame(width: Self.size, height: Self.size)
        }
    }
}

/// Os textos do lote com plural.
enum RenewAllTexts {
    static func orders(_ count: Int) -> String {
        count == 1 ? String(localized: "1 ordem") : String(localized: "\(count) ordens")
    }

    /// L5: "12 linhas (14 ordens)", ou so as linhas quando cada uma e uma ordem.
    static func rowsAndOrders(rows: Int, orders: Int) -> String {
        let lines = rows == 1 ? String(localized: "1 linha") : String(localized: "\(rows) linhas")
        return orders == rows || orders == 0 ? lines : lines + " (" + Self.orders(orders) + ")"
    }

    static func confirming(_ count: Int) -> String {
        count == 1 ? String(localized: "Confirmando o cancelamento de 1 ordem") : String(localized: "Confirmando o cancelamento de \(count) ordens")
    }

    static let changed = String(localized: "Algo mudou desde a revisão. Confira de novo antes de confirmar.")
    static let expired = String(localized: "Os dados da rede venceram. Confira de novo.")
    static let stillWaiting = String(localized: "O cancelamento ainda não foi confirmado. O app pergunta quando der para criar a nova.")
    /// M1: a antiga cancelada cuja nova nao saiu nesta rodada (o registro fica: o cartao da lista de ordens a mostra).
    static let notSent = String(localized: "A nova não saiu nesta rodada. Ela continua no cartão da lista de ordens, para criar depois.")

    static func cowPending(_ count: Int) -> String {
        count == 1 ? String(localized: "Falta confirmar o cancelamento na CoW de 1 ordem")
            : String(localized: "Falta confirmar o cancelamento na CoW de \(count) ordens")
    }

    /// O prazo de uma ordem nova: o da gemea que fica, ou o `validFor` dela (o do registro), em dias. nil: sem prazo conhecido.
    static func validity(_ create: RenewCreate) -> String? {
        if create.twinOf != nil { return String(localized: "O mesmo da ordem que fica") }
        guard let days = days(create) else { return nil }
        return days == 1 ? String(localized: "1 dia") : String(localized: "\(days) dias")
    }

    static func days(_ create: RenewCreate) -> Int? {
        guard create.twinOf == nil, let validFor = create.validFor, validFor > 0 else { return nil }
        return max(1, Int((validFor / 86_400).rounded()))
    }

    /// As autorizacoes que o plano da ordem assina (`RenewBatchDriver.approvals`), com as palavras da revisao de uma ordem so:
    /// o valor exato e quem pode gastar (o nome e o endereco inteiro). Acima do que a linha vende, o valor e o total do token
    /// naquele livro, e a linha diz isso (`RenewBatchDriver.approvalIsBookTotal`).
    /// Auditoria de 17/12/2026, M2: TODAS as autorizacoes do bloco de uma rede (`RenewBatchDriver.blockApprovals`, cada uma
    /// com a linha que a assina), no cartao da rede, fora da lista que recolhe depois de 5 linhas.
    static func approvalLines(_ prep: RenewCreatePrep) -> [String] {
        let creates = prep.plans.planned.map(\.create)
        return RenewBatchDriver.blockApprovals(prep).flatMap { item -> [String] in
            let approval = item.approval
            let create = creates.first { $0.rowID == item.rowID }
            let amount: String
            if let sell = create?.sell {
                amount = Fmt.crypto(approval.amount, decimals: sell.decimals, symbol: sell.symbol, style: .full)
            } else {
                amount = "\(approval.amount) · \(approval.token.checksummed)"
            }
            let name: String? = approval.spender == CoWProtocol.vaultRelayer ? String(localized: "CoW")
                : approval.spender == OneInchProtocol.router ? String(localized: "1inch") : nil
            let spender = [name, approval.spender.checksummed].compactMap { $0 }.joined(separator: " · ")
            // O total do livro: acima do que a linha que assina vende (a autorizacao e uma por token e livro).
            let label = create.map { RenewBatchDriver.approvalIsBookTotal(approval, row: $0) } == true
                ? RenewBatchDriver.approvalTotalText(amount: amount, symbol: create?.sell.symbol ?? "")
                : String(localized: "Autorização") + ": " + String(localized: "Exata: \(amount), nunca ilimitada")
            return [label, String(localized: "Autorizado a gastar") + ": " + spender]
        }
    }
}

// MARK: O condutor da tela

/// Liga a tela ao condutor do Kit (`RenewBatchDriver`): monta as dependencias do app (gravar, assinar, nonces, gemeas, avisos)
/// e traduz cada resultado em `RenewAllScreen`. Todas as redes de uma vez.
@MainActor
final class RenewAllRunner {
    let start: RenewAllFlow.Start
    let session: AppSession
    let auth: AuthCoordinator
    let portfolio: Portfolio
    private(set) var lastNote: String?
    /// O andamento (cancelando, conferindo, criando), para a tela.
    var onScreen: ((RenewAllScreen) -> Void)?

    /// Auditoria 2 de 17/12/2026, item 1: o MESMO condutor da revisao do cancelamento ate a criacao (os termos da taxa da 1inch
    /// aquecidos e a memoria das provas vivem nele, `feeCache` e `readyMemo`). O aceite de uma leitura e o "Ler de novo" montam a
    /// rodada de novo com ele (`begin`); so outra carteira, ou uma rede que ele nao tem, pede um condutor novo.
    private var driver: RenewBatchDriver?
    private var driverWallet: UUID?
    private var driverChains: Set<String> = []
    /// Item 1: o aquecimento dos termos da taxa da 1inch, desde a revisao do cancelamento (so leitura). Cancelado ao fechar.
    private var warmTask: Task<Void, Never>?
    /// Item 2: por que cada rede espera no envio das novas (`RenewBatchDependencies.waiting`), e a espera das provas ou da
    /// montagem (`RenewProofsReport.waitReason`, a 1inch adiando linhas). Mudados so no ator principal.
    private var waitReasons: [String: RenewWaitReason] = [:]
    private var roundWait: RenewWaitReason?
    /// Item 2: a ultima montagem das novas adiou linhas porque a 1inch limitava (`RenewCreatePrep.waitReason`).
    private var createWait: RenewWaitReason?
    /// Item 7: cada linha da tabela de ordens abertas (pelos ids de cada ordem dela e o da linha, minusculos), para listar a
    /// linha tirada do lote mesmo sem o registro dela.
    private var rowLines: [String: RenewAllOrder] = [:]
    private var plan: RenewBatchPlan?
    private var walletID: UUID?
    /// As redes do lote, na ordem do lote.
    private var chains: [String] = []
    /// Por rede: as antigas deste lote (os registros) e as ordens novas sem antiga.
    private var olds: [String: [String]] = [:]
    private var extras: [String: [RenewCreate]] = [:]
    /// As antigas (minusculas) ja canceladas numa rodada anterior que esta adotou (o build 26).
    private var adopted: Set<String> = []
    /// Cada antiga (minuscula), como linha (do registro), para as listas depois de o registro sair.
    private var oldOrders: [String: RenewAllOrder] = [:]
    private var skippedGroups: [RenewAllGroup] = []
    private var cancelPrep: RenewCancelAllPrep?
    /// As redes que nao montaram ou nao gravaram: o motivo.
    private var failedChains: [String: String] = [:]
    private var failedOrders: [String: [RenewAllOrder]] = [:]

    // A revisao das novas em curso.
    private var createPreps: [RenewCreatePrep] = []
    /// Auditoria final de 16/12/2026: os blocos como a revisao das novas os MOSTROU (`RenewCreatePrep.markShown`, chamado
    /// pela tela quando a revisao aparece). O toque compara so com eles (`changedSinceShown`), nunca com o bloco remontado.
    private var shownPreps: [RenewCreatePrep] = []
    /// As redes do condutor, para montar as linhas que a revisao mostrava esperando a prova (`RenewBatchDriver.create`).
    private var renewNetworks: [String: any RenewBatchNetwork] = [:]
    /// As antigas que a revisao mostrava esperando a prova, por rede.
    private var waitingOlds: [String: [String]] = [:]
    private var reviewExcluded: [RenewAllOrder] = []
    /// As linhas (minusculas) que pedem a marca de "abaixo do preco".
    private var consentRows: Set<String> = []
    /// M9: as linhas de `consentRows` sem preco de mercado (nao "abaixo do preco").
    private var unpricedRows: Set<String> = []
    /// Auditoria de 17/12/2026, L1: as antigas canceladas ha mais de 24 h (a pronta nao vence mais), com os dias: a marca propria.
    private var staleRows: [String: Int] = [:]
    /// FIX 9a e M6 (17/12/2026): o que a rodada ja perguntou (o par a CoW, a leitura do contrato de cada token), guardado ate
    /// ela acabar; o aceite do risco alto de cada token (a chave de `RenewContractScans.key`).
    private var pairAnswers: [RenewPairProbes.Pair: LimitOrderPairSupport] = [:]
    private var contractGroups: [String: RenewContractScans.Group] = [:]
    private var contractOrder: [String] = []
    private var contractAccepted: Set<String> = []
    private var cowStillOpen: [String: [String]] = [:]

    // O resultado.
    private var created: [RenewAllOrder] = []
    private var notCreated: [RenewAllOrder] = []
    private var gone: [String: String] = [:]
    private var counts = RenewAllCounts()
    private var coins: [Asset] = []
    private var phase: RenewAllProgress.Phase = .cancelling
    private var progressTexts: [String: (String, Bool)] = [:]

    init(start: RenewAllFlow.Start, session: AppSession, auth: AuthCoordinator, portfolio: Portfolio) {
        self.start = start
        self.session = session
        self.auth = auth
        self.portfolio = portfolio
    }

    /// Toda antiga que este lote ja tomou (ids minusculos), mesmo as que sairam de `olds` no meio. Fechar solta todas.
    private var taken: Set<String> = []
    /// Pentest de 15/12/2026, A13c: as antigas que ESTA rodada do lote tomou (nunca esvaziado). O "Tentar de novo" so pega
    /// registros daqui.
    private var mine: Set<String> = []
    /// Pentest de 15/12/2026, A1: os passos em curso, e o pedido de fechar que chegou no meio de um deles.
    private var running = 0
    private var closing = false

    /// Auditoria do iOS de 17/12/2026: o dono das antigas que esta rodada toma (`LimitRenewalCenter.claimBatch`): soltar so
    /// solta as proprias.
    private let owner = UUID()

    /// Tira as antigas da pergunta de uma ordem so enquanto o lote cuida delas, e lembra cada uma para soltar ao fechar.
    private func take(_ ids: [String]) {
        let lowered = Set(ids.map { $0.lowercased() }.filter { !$0.isEmpty })
        taken.formUnion(LimitRenewalCenter.shared.claimBatch(lowered, owner: owner))
        mine.formUnion(lowered)
        noteForLock()
    }

    /// Auditoria do iOS de 17/12/2026, M2: a epoca da sessao (`lockEpoch`) quando o passo comecou. Antes de cada envio (e dentro
    /// da assinatura), o passo so segue com a tela aberta, o app destravado e sem ter travado desde entao: travar e destravar
    /// durante a leitura da rede nao deixa um passo de uma tela que ja sumiu assinar nem enviar.
    private var stepEpoch: Int?

    var mayExecute: Bool { !closing && session.phase == .unlocked && stepEpoch != nil && stepEpoch == session.lockEpoch }

    /// Um passo do lote. Pentest de 15/12/2026, A1: fechar no meio nao solta as trocas enquanto o passo roda; solta quando o
    /// ultimo passo volta. Depois de fechar, nenhum passo novo comeca.
    func perform(_ step: @MainActor (RenewAllRunner) async -> RenewAllScreen) async -> RenewAllScreen {
        guard !closing else { return .summary(summary()) }
        stepEpoch = session.phase == .unlocked ? session.lockEpoch : nil
        // Item 4 (auditoria de 17/12/2026): cada passo do lote conta como trafego da carteira dele no intervalo da troca.
        let walletOfBatch = walletID ?? session.selectedWallet?.id
        let pass = WalletSwitchGap.shared.sending(session.metadata.wallets.first { $0.id == walletOfBatch })
        running += 1
        defer {
            WalletSwitchGap.shared.ended(pass)
            running -= 1
            noteForLock()
            if closing, running == 0 { release() }
        }
        return await step(self)
    }

    /// A tela fechou, por qualquer motivo: solta tudo o que o lote tomou, ja ou quando o passo em curso voltar (A1). A espera
    /// da prova para na passada seguinte. Chamar de novo nao faz nada.
    ///
    /// Auditoria de 16/12/2026: o aviso "Falta criar a ordem nova" e agendado AQUI, antes de a tela sumir (e nao so quando o
    /// passo em curso voltar), e os planos montados e nao assinados saem da memoria ja: nada mais e assinado por esta rodada.
    func close() {
        guard !closing else { return }
        closing = true
        // Item 1: as leituras da taxa param (nada delas assina nem envia).
        warmTask?.cancel()
        warmTask = nil
        remindNow()
        // Passada final (L-A): o aviso que esta rodada armou ao ir para o fundo, sem nada dela pendente agora: sai (destravado,
        // so se nenhuma outra troca em curso precisa dele).
        if armedReminder, !leftBeforeLock {
            armedReminder = false
            let others = session.phase == .unlocked
                ? LimitReplacements.pendingAny(session.metadata.limitRenewals ?? []).filter { !mine.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
                : []
            if others.isEmpty { LimitRenewalCenter.cancelEditReminder() }
        }
        cancelPrep = nil
        createPreps = []
        shownPreps = []
        if running == 0 { release() }
    }

    /// Sobrou troca desta rodada sem a nova (pela ultima leitura destravada): o aviso sai em 3 minutos (criada antes, a
    /// lista de ordens o cancela). A mesma identidade do sistema: agendar de novo no `release` so substitui.
    private func remindNow() {
        noteForLock()
        guard leftBeforeLock, notifies else { return }
        scheduleReminder()
    }

    /// L7: a permissao pedida ANTES de agendar (destravado); travado ou no fundo, so agenda (a permissao ja foi pedida).
    private func scheduleReminder() {
        guard session.phase == .unlocked else {
            LimitRenewalCenter.scheduleEditReminder(afterMinutes: 3)
            return
        }
        Task {
            _ = await PriceAlertCenter.requestPermission()
            LimitRenewalCenter.scheduleEditReminder(afterMinutes: 3)
        }
    }

    /// M3: o app foi para o fundo com a tela aberta: sobrou troca desta rodada sem a nova, o aviso fica agendado ja.
    /// Re-auditoria (N1): tambem com um passo desta rodada rodando (o fundo entre o Face ID e a gravacao do registro: o passo
    /// segue enviando).
    func wentToBackground() {
        guard !closing else { return }
        noteForLock()
        // Passada final (L-A): so com um envio desta rodada em curso, ou com uma troca dela pendente (e nao na montagem).
        guard notifies, leftBeforeLock || executing else { return }
        LimitRenewalCenter.scheduleEditReminder(afterMinutes: 3)
        armedReminder = true
    }

    /// M3: de volta com a tela aberta: sai so o aviso que esta rodada armou, e so se nenhuma outra troca em curso (fora desta
    /// rodada) precisa dele (re-auditoria, N4).
    func cameBack() {
        // De volta travado: a marca fica (o fechar decide); so destravado e com a tela aberta o aviso sai.
        guard armedReminder, !closing, session.phase == .unlocked else { return }
        armedReminder = false
        let others = LimitReplacements.pendingAny(session.metadata.limitRenewals ?? [])
            .filter { !mine.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
        if others.isEmpty { LimitRenewalCenter.cancelEditReminder() }
    }

    /// N4: o aviso que esta rodada armou ao ir para o fundo.
    private var armedReminder = false

    /// Solta as trocas e, se alguma ficou sem a nova, oferece de novo (pedido do dono, 16/12/2026: aceitar a pergunta e fechar
    /// sem criar escondia as ordens ate o app reabrir): tira as desta rodada das adiadas, confere ja, segue conferindo enquanto
    /// o app esta aberto, e agenda o aviso "Falta criar a ordem nova".
    ///
    /// Pedido de 16/12/2026 (o app travado com a tela do lote aberta): a pergunta volta ao destravar
    /// (`LimitRenewalCenter.offerAgain`), o cartao da lista de ordens mostra as que faltam, e o aviso "Falta criar a ordem
    /// nova" e agendado tambem com o app travado (a carteira sem passphrase, `silent`, lida quando o lote comecou).
    private func release() {
        let center = LimitRenewalCenter.shared
        center.releaseBatch(taken, owner: owner)
        taken = []
        center.offerAgain(oldOrderIDs: mine, session: session)
        // Auditoria do iOS de 17/12/2026: a rodada fechada nao guarda mais nenhuma ordem nem registro na memoria (travado ou nao).
        defer { forgetRound() }
        guard let walletID else { return }
        guard session.phase == .unlocked else {
            // Travado: a lista de registros nao esta na memoria. Sobrou troca desta rodada sem a nova (sabido antes de travar):
            // o aviso sai em 3 minutos; criada antes disso, a lista de ordens o cancela (`forgetReplacement`).
            if leftBeforeLock, notifies { LimitRenewalCenter.scheduleEditReminder(afterMinutes: 3) }
            return
        }
        let left = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: walletID)
            .filter { mine.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
        guard !left.isEmpty else { return }
        center.watchReplacements(session: session)
        if notifies { scheduleReminder() }
    }

    /// O que a rodada fechada guardava (as antigas, as linhas, os planos): fora da memoria.
    private func forgetRound() {
        olds = [:]
        extras = [:]
        adopted = []
        oldOrders = [:]
        skippedGroups = []
        refusedRows = []
        cancelPrep = nil
        cancelSentAny = false
        createPreps = []
        shownPreps = []
        round = RenewAllRound()
        waitingOlds = [:]
        reviewExcluded = []
        consentRows = []
        unpricedRows = []
        staleRows = [:]
        cowStillOpen = [:]
        resentCoW = []
        created = []
        notCreated = []
        gone = [:]
        failedOrders = [:]
        proven = []
        mine = []
        renewNetworks = [:]
        warmTask?.cancel()
        warmTask = nil
        waitReasons = [:]
        roundWait = nil
        createWait = nil
        rowLines = [:]
        driver = nil
        driverWallet = nil
        driverChains = []
        plan = nil
    }

    /// A carteira do lote avisa pelo sistema (sem passphrase), lido com o app destravado.
    private var notifies = false
    /// M13: a permissao do aviso do sistema, lida no pedido (nil: ainda nao pedida nesta rodada).
    private var notificationsAllowed: Bool?
    /// M12: quando os cancelamentos desta rodada voltaram do envio (a CoW aberta so conta como "nao recebeu" depois de
    /// `cowOpenGrace` disso).
    private var cancelSentAt: Date?
    static let cowOpenGrace: TimeInterval = 20
    /// Alguma troca desta rodada ainda sem a nova, pela ultima leitura com o app destravado.
    private var leftBeforeLock = false

    /// Lido a cada passo com o app destravado, para o fechamento com o app travado (`release`).
    private func noteForLock() {
        guard session.phase == .unlocked, let walletID else { return }
        notifies = session.metadata.wallets.first { $0.id == walletID }?.silentWallet == false
        leftBeforeLock = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: walletID)
            .contains { mine.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
    }

    private func asset(_ id: String, chain: Chain) -> Asset? {
        TradedAssets.resolve(id, listed: LimitRenewalCenter.listed(id, chain: chain), chain: chain, session: session, portfolio: portfolio)
    }

    /// Pedido do dono de 17/12/2026: as moedas fora da lista dos registros que este lote gravou ficam guardadas com eles
    /// (`LimitRenewalCenter.rememberAssets`), para o cartao da lista de ordens e a pergunta mostrarem a logo e o valor depois,
    /// mesmo sem o saldo do token. So as das linhas deste lote (`plan`), e so as dos registros desta carteira.
    private func rememberRecordAssets() {
        guard let walletID else { return }
        let ids = Set((session.metadata.limitRenewals ?? []).filter { $0.walletID == walletID }.flatMap { [$0.sellAssetID, $0.buyAssetID] })
        let assets = (plan?.networks.flatMap(\.creates).flatMap { [$0.sell, $0.buy] } ?? []).filter { ids.contains($0.id) }
        LimitRenewalCenter.shared.rememberAssets(assets, wallet: walletID, session: session)
    }

    // MARK: Linhas

    private func order(_ record: LimitRenewal) -> RenewAllOrder? {
        guard let chain = Chain.all.first(where: { $0.id == record.chainID }) else { return nil }
        return RenewAllOrder(id: record.replacement?.oldOrderID ?? record.orderID, chain: chain, sell: asset(record.sellAssetID, chain: chain),
                             buy: asset(record.buyAssetID, chain: chain), amount: record.amountIn, minimum: record.minimumOut,
                             orders: RenewBatchDriver.oldOrders(record) == 2 ? 2 : 1, sellID: record.sellAssetID, buyID: record.buyAssetID)
    }

    private func order(_ create: RenewCreate, detail: String? = nil, notes: [String] = []) -> RenewAllOrder {
        RenewAllOrder(id: create.rowID, chain: create.chain, sell: create.sell, buy: create.buy, amount: create.amountIn,
                      minimum: create.minimumOut, detail: detail ?? describe(create), notes: notes, orders: RenewBatchDriver.newOrders(create))
    }

    /// Build 27 (17/12/2026): as moedas pelo mesmo caminho da lista de ordens abertas (`TradedAssets.resolve`: a lista, os
    /// tokens adicionados, o que a carteira tem, os ja negociados). Antes vinham so da lista (`OpenOrder.sell`), e a linha de um
    /// token fora dela ("ficam como estao") saia com "?" no lugar da logo e sem o simbolo nem o valor.
    private func order(_ row: OpenOrderRow) -> RenewAllOrder {
        let lead = row.lead
        return RenewAllOrder(id: row.id, chain: lead.chain, sell: lead.sell ?? asset(lead.sellAssetID, chain: lead.chain),
                             buy: lead.buy ?? asset(lead.buyAssetID, chain: lead.chain), amount: lead.remainingSell, minimum: lead.minimumBuy,
                             orders: row.orders.count, sellID: lead.sellAssetID, buyID: lead.buyAssetID)
    }

    /// A antiga como linha (do registro guardado; sem ele, so o id).
    private func oldOrder(_ old: String, notes: [String] = []) -> RenewAllOrder? {
        guard var line = oldOrders[old.lowercased()] else { return nil }
        line.notes = notes
        return line
    }

    /// Os livros e o prazo de verdade da ordem nova (auditoria de 16/12/2026: antes, "30 dias" fixo).
    private func describe(_ create: RenewCreate) -> String {
        [books(create.venue), RenewAllTexts.validity(create)].compactMap { $0 }.joined(separator: " · ")
    }

    private func books(_ venue: LimitOrderVenue) -> String {
        switch venue {
        case .cow: String(localized: "CoW")
        case .oneInch: String(localized: "1inch")
        case .both: String(localized: "CoW e 1inch")
        }
    }

    // MARK: Inicio

    /// Antes de montar a rodada de novo (o aceite de uma leitura): nada desta rodada foi enviado ainda.
    private func resetPlan() {
        plan = nil
        olds = [:]
        extras = [:]
        adopted = []
        oldOrders = [:]
        skippedGroups = []
        refusedRows = []
        cancelPrep = nil
        failedChains = [:]
        failedOrders = [:]
        counts = RenewAllCounts()
    }

    /// FIX 9a: o aceite do risco alto de um token (a caixa da leitura na revisao do cancelamento), ou o "Ler de novo" da
    /// leitura que nao veio: a rodada e montada de novo, com as linhas dele dentro (ou fora). So antes de qualquer envio.
    func setContractAccepted(_ key: String, _ accepted: Bool) async -> RenewAllScreen {
        guard !cancelSentAny, case .fresh = start else { return cancelPrep.map { _ in .cancelReview(cancelReview()) } ?? .summary(summary()) }
        if accepted { contractAccepted.insert(key) } else { contractAccepted.remove(key) }
        return await begin()
    }

    func rereadContract(_ key: String) async -> RenewAllScreen {
        guard !cancelSentAny, case .fresh = start else { return cancelPrep.map { _ in .cancelReview(cancelReview()) } ?? .summary(summary()) }
        contractGroups[key] = nil
        return await begin()
    }

    /// As leituras desta rodada, para a revisao do cancelamento (o cartao de cada token, como na revisao de uma ordem so).
    private func contractsShown() -> [RenewAllContract] {
        contractOrder.compactMap { key -> RenewAllContract? in
            guard let group = contractGroups[key] else { return nil }
            let card = group.card ?? ContractReading.failedCard(worst: nil, listed: false)
            let count = group.rowIDs.count
            let rows = count == 1 ? String(localized: "1 linha") : String(localized: "\(count) linhas")
            return RenewAllContract(id: key, title: "\(group.asset.symbol) · \(group.chain.name) · \(rows)",
                                    card: card, accepted: contractAccepted.contains(key), unreadable: group.card == nil)
        }
    }

    func begin() async -> RenewAllScreen {
        guard let wallet = session.selectedWallet, !wallet.isCold else {
            return .failed(String(localized: "O lote é só da carteira quente. Na Escalibur Cold, cada ordem tem a sua revisão."))
        }
        walletID = wallet.id
        let records = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: wallet.id)
        var order: [String] = []
        // Item 1 (auditoria 2 de 17/12/2026): as redes e as moedas de TODAS as linhas pedidas, para o condutor servir tambem a
        // rodada montada de novo (o aceite de uma leitura traz linhas que a primeira montagem deixou de fora).
        var rowChains = Set<String>()
        var rowAssets: [Asset] = []
        switch start {
        case .fresh(let allRows, let books):
            // FIX 9a: o aceite de uma leitura (ou o "Ler de novo") monta a rodada de novo, antes de qualquer envio.
            resetPlan()
            var accounts: [String: DerivedAccount] = [:]
            var rowPair: [String: RenewPairProbes.Pair] = [:]
            var engines: [RenewPairProbes.Pair: (any TradeEngine, Asset, Asset)] = [:]
            var scanRows: [(rowID: String, chain: Chain, buy: Asset, purchase: BigUInt?)] = []
            rowLines = [:]
            for row in allRows {
                let lead = row.lead
                // Item 7: a linha como a tabela a mostra, por cada id dela.
                let line = self.order(row)
                for id in [row.id] + row.orders.map(\.id) { rowLines[id.lowercased()] = line }
                guard let account = wallet.account(lead.chain) else { continue }
                accounts[lead.chain.id] = account
                rowChains.insert(lead.chain.id)
                guard let sell = asset(lead.sellAssetID, chain: lead.chain), let buy = asset(lead.buyAssetID, chain: lead.chain) else { continue }
                rowAssets += [sell, buy]
                if lead.chain.family == .evm {
                    let purchase = ContractReading.nativeEquivalent(amount: lead.remainingSell, sell: sell, chain: lead.chain,
                                                                    sellPrice: portfolio.firmPrice(of: sell),
                                                                    nativePrice: portfolio.firmPrice(of: .native(lead.chain)))
                    scanRows.append((row.id, lead.chain, buy, purchase))
                }
                guard books != .oneInch || row.orders.contains(where: { $0.venue == .oneInch }),
                      let engine = TradeEngines.engine(for: lead.chain) else { continue }
                let pair = RenewPairProbes.Pair(chainID: lead.chain.id, sell: sell.id, buy: buy.id)
                rowPair[row.id] = pair
                engines[pair] = (engine, sell, buy)
            }
            // M6: a CoW negocia o par? Uma pergunta por par, ate 4 ao mesmo tempo, a calada de novo uma vez; sem resposta, a
            // linha fica de fora (a antiga nao e cancelada). FIX 9a: ao mesmo tempo, a leitura do contrato do comprado fora da
            // lista, uma por token, guardada para a rodada.
            let started = Date()
            let asking = engines
            let known = pairAnswers
            async let answered = RenewPairProbes.ask(Array(rowPair.values), known: known) { pair in
                guard let (engine, sell, buy) = asking[pair] else { return nil }
                return await engine.limitOrderSupportIfAnswered(sell: sell, buy: buy)
            }
            let missing = RenewContractScans.requests(scanRows).filter { contractGroups[$0.id] == nil }
            async let scanned = RenewContractScans.scan(missing)
            pairAnswers = await answered
            for group in await scanned { contractGroups[group.id] = group }
            RenewAllTiming.note("pergunta do par e leitura do contrato", since: started)
            var support: [String: LimitOrderPairSupport] = [:]
            for (rowID, pair) in rowPair { if let answer = pairAnswers[pair] { support[rowID] = answer } }
            // A linha so sai pelo que a revisao de uma ordem so recusaria (`RenewContractScans.block`).
            contractOrder = RenewContractScans.requests(scanRows).map(\.id)
            var blocked: [RenewContractScans.Block: [String]] = [:]
            for key in contractOrder {
                guard let group = contractGroups[key], let block = group.block(accepted: contractAccepted.contains(key)) else { continue }
                blocked[block, default: []] += group.rowIDs
            }
            let blockedRows = Set(blocked.values.flatMap { $0 })
            let rows = allRows.filter { !blockedRows.contains($0.id) }
            // "Refazer quando vencer" ligado em alguma ordem da linha: a nova herda, como no "Renovar" de uma so (14/12/2026).
            let renewing = Set(rows.flatMap(\.orders).map(\.id).filter { LimitRenewalCenter.shared.isRenewing($0, session: session) }
                .map { $0.lowercased() })
            // Pentest de 15/12/2026, A2b e F6: as trocas ja pendentes desta carteira (e as da mesma conta noutra carteira) ficam
            // fora do lote novo (nunca gravadas por cima).
            let wallets = session.metadata.wallets
            let pending = LimitReplacements.pendingSameAccount(session.metadata.limitRenewals ?? [], wallet: wallet.id) { other, chainID in
                guard let chain = Chain.all.first(where: { $0.id == chainID }), let mine = wallet.account(chain),
                      let theirs = wallets.first(where: { $0.id == other })?.account(chain) else { return false }
                return mine.address.lowercased() == theirs.address.lowercased()
            }
            let liveSession = self.session, livePortfolio = self.portfolio
            let plan = RenewBatchPlanner.plan(rows: rows, books: books, walletID: wallet.id, cold: false, accounts: accounts,
                                              pairSupport: support, renewing: renewing, pending: pending,
                                              assets: { id, chain in
                                                  TradedAssets.resolve(id, listed: LimitRenewalCenter.listed(id, chain: chain), chain: chain,
                                                                       session: liveSession, portfolio: livePortfolio)
                                              })
            self.plan = plan
            for network in plan.networks {
                order.append(network.chain.id)
                olds[network.chain.id] = network.records.compactMap(\.replacement?.oldOrderID)
                extras[network.chain.id] = network.creates.filter { $0.replacesCoW == nil && $0.replacesOneInch == nil }
                for record in network.records {
                    if let old = record.replacement?.oldOrderID, let line = self.order(record) { oldOrders[old.lowercased()] = line }
                }
            }
            // O registro do lote de uma rodada anterior (o build 26: as antigas canceladas, as novas ainda nao criadas) entra
            // direto na criacao desta rodada (pedido do dono, 16/12/2026). O planejador ja deixou a linha dele de fora
            // (`renewalInProgress`): nada e cancelado de novo.
            let adoptable = RenewBatchDriver.adoptable(records, wallet: wallet.id, excluding: LimitRenewalCenter.shared.batchHandled)
            for (chainID, ids) in adoptable.sorted(by: { $0.key < $1.key }) {
                for id in ids where !(olds[chainID] ?? []).contains(where: { $0.lowercased() == id.lowercased() }) {
                    olds[chainID, default: []].append(id)
                    adopted.insert(id.lowercased())
                }
                if !order.contains(chainID) { order.append(chainID) }
            }
            let adoptedIDs = adopted
            let rowsByID = Dictionary(allRows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let skipped = plan.skipped.filter { skip in
                // A linha que a rodada adotou nao aparece como "ficam como estao": ela entra na criacao.
                !(rowsByID[skip.rowID]?.orders.contains { adoptedIDs.contains($0.id.lowercased()) } ?? false)
            }
            // FIX 9a: as linhas que a leitura do contrato tirou, com o motivo de cada uma, antes das outras de fora.
            let contractSkipped = [RenewContractScans.Block.refused, .notAccepted, .unreadable].compactMap { block -> RenewAllGroup? in
                guard let ids = blocked[block], !ids.isEmpty else { return nil }
                return RenewAllGroup(id: "contrato-\(block)", title: Self.reason(block), orders: ids.compactMap { rowsByID[$0].map(self.order) })
            }
            skippedGroups = contractSkipped + RenewBatchDriver.grouped(skipped).map { group in
                RenewAllGroup(id: "\(group.reason)", title: Self.reason(group.reason),
                              orders: group.rowIDs.compactMap { rowsByID[$0].map(self.order) })
            }
            // Re-auditoria do iOS: a unidade e a linha da lista de ordens abertas (o par nas duas e uma), em todos os contadores.
            counts.total = allRows.count
            counts.left = skippedGroups.flatMap(\.orders).count
        case .resume(let ids):
            // Auditoria de 16/12/2026: a troca que outra rodada do lote ainda segura (a tela fechada com o passo terminando) fica
            // com ela: duas rodadas nunca conduzem o mesmo registro.
            let held = LimitRenewalCenter.shared.batchHandled
            let wanted = Set(ids.map { $0.lowercased() }).subtracting(held)
            for record in records where wanted.contains(record.replacement?.oldOrderID.lowercased() ?? "") {
                guard let old = record.replacement?.oldOrderID else { continue }
                olds[record.chainID, default: []].append(old)
                adopted.insert(old.lowercased())
                if !order.contains(record.chainID) { order.append(record.chainID) }
            }
        }
        for record in records {
            if let old = record.replacement?.oldOrderID, adopted.contains(old.lowercased()), let line = self.order(record) {
                oldOrders[old.lowercased()] = line
            }
        }
        let adoptedOrders = records.filter { adopted.contains($0.replacement?.oldOrderID.lowercased() ?? "") }.count
        // Build 27 (17/12/2026): na rodada nova, as adotadas ficam fora de "No lote" e de "Canceladas" (nada delas e cancelado
        // agora), com a linha propria (`adopted`). Na retomada, elas sao a rodada inteira.
        if case .resume = start {
            counts.total = adoptedOrders
            counts.cancelled = adoptedOrders
        } else {
            counts.adopted = adoptedOrders
        }
        chains = order
        coins = Array(Set((plan?.networks.flatMap(\.creates).flatMap { [$0.sell, $0.buy] } ?? [])
                          + oldOrders.values.flatMap { [$0.sell, $0.buy].compactMap { $0 } }))
            .sorted { $0.symbol < $1.symbol }
        take(olds.values.flatMap { $0 })
        // Pentest de 15/12/2026, M1: a ordem que fica e ganha a gemea sem antiga tambem fica segura enquanto o lote vive.
        take(extras.values.flatMap { $0 }.flatMap(Self.heldIDs))
        // Item 1: o condutor fica o mesmo na rodada montada de novo (o aceite de uma leitura, o "Ler de novo"), para os termos
        // da taxa ja lidos valerem; outra carteira, ou uma rede que ele nao tem, pede um novo.
        let needed = Set(chains).union(rowChains)
        if driver == nil || driverWallet != wallet.id || !Set(chains).isSubset(of: driverChains) {
            warmTask?.cancel()
            warmTask = nil
            driver = makeDriver(wallet: wallet, chainIDs: needed, rowAssets: rowAssets)
            driverWallet = wallet.id
            driverChains = needed
        }
        guard let driver, !chains.isEmpty else {
            return .failed(String(localized: "Nenhuma ordem pôde entrar no lote. As ordens continuam como estavam."))
        }
        onScreen?(.loading(RenewAllLoading(text: String(localized: "Montando o lote…"), coins: coins)))
        if let plan, plan.networks.contains(where: { !$0.cowCancels.isEmpty || !$0.oneInchCancels.isEmpty }) {
            let started = Date()
            let prep = await driver.prepareCancelAll(plan)
            RenewAllTiming.note("montagem do cancelamento", since: started)
            note(failed: prep.failed)
            cancelPrep = prep
            note(refused: prep)
            // Item 1: a revisao do cancelamento aparece agora: os termos da taxa das novas da 1inch sao lidos enquanto o dono le.
            warm()
            if !prep.preps.isEmpty { return .cancelReview(cancelReview()) }
            // Build 27: nenhuma rede montou o cancelamento: a revisao do cancelamento com o motivo e o "Tentar de novo", nunca
            // a criacao so das adotadas.
            if !prep.failed.isEmpty { return nothingCancelled([:]) }
        }
        guard olds.values.contains(where: { !$0.isEmpty }) || extras.values.contains(where: { !$0.isEmpty }) else {
            return failedChains.isEmpty ? .failed(String(localized: "Nenhuma ordem pôde entrar no lote. As ordens continuam como estavam."))
                : .summary(summary())
        }
        // Item 1: sem cancelamento para revisar (so as adotadas, ou as sem antiga), as leituras comecam ja.
        warm()
        return await confirmProofs()
    }

    /// Auditoria 2 de 17/12/2026, item 1: le e guarda no condutor (`RenewBatchDriver.warmCreates`) os termos da taxa da 1inch de
    /// todas as linhas da 1inch do plano, na vez do lote. So leitura (nada assina nem envia); a montagem das novas e a espera das
    /// provas usam o guardado, e uma pergunta ja em curso nao e repetida. De novo a cada rodada montada de novo (as linhas
    /// mudaram); ao fechar, para.
    private func warm() {
        warmTask?.cancel()
        warmTask = nil
        guard let driver, let plan, plan.networks.contains(where: { $0.creates.contains { $0.venue != .cow } }) else { return }
        warmTask = Task { _ = await driver.warmCreates(plan) }
    }

    /// As redes que nao montaram: nada delas e cancelado nem criado nesta rodada (as ordens ficam como estavam).
    private func note(failed: [String: String]) {
        for (chainID, reason) in failed where failedChains[chainID] == nil {
            failedChains[chainID] = reason
            let rows = plan?.networks.first { $0.chain.id == chainID }
            var lines = (rows?.records ?? []).compactMap { record in record.replacement.flatMap { oldOrder($0.oldOrderID) } }
            lines += (extras[chainID] ?? []).map { order($0) }
            failedOrders[chainID] = lines
            counts.left += lines.count
            olds[chainID] = (olds[chainID] ?? []).filter { adopted.contains($0.lowercased()) }
            extras[chainID] = []
        }
    }

    /// L4 do Kit (17/12/2026): as linhas cujo cancelamento da 1inch nao tem base saem do lote da rede (`RenewCancelPrep.refused`)
    /// e ficam como estao, com o motivo: nada delas e cancelado nem criado, e a prova nunca espera por elas.
    private var refusedRows: [(chain: String, old: String, reason: String, line: RenewAllOrder?)] = []

    private func note(refused all: RenewCancelAllPrep?) {
        for prep in all?.preps ?? [] {
            let chainID = prep.network.chain.id
            for (old, reason) in prep.refused.sorted(by: { $0.key < $1.key }) {
                let key = old.lowercased()
                olds[chainID]?.removeAll { $0.lowercased() == key }
                guard !refusedRows.contains(where: { $0.old == key }) else { continue }
                refusedRows.append((chainID, key, reason, oldOrder(key) ?? rowLines[key]))
                counts.left += 1
            }
        }
    }

    /// As linhas de `refusedRows`, por rede e motivo (o titulo diz os dois). Auditoria 2 de 17/12/2026, item 7 (como o
    /// Android): cada linha contada aparece na lista, na revisao e no resumo; sem o registro, pela linha da tabela.
    private func refusedGroups() -> [RenewAllGroup] {
        Dictionary(grouping: refusedRows, by: { $0.chain + "|" + $0.reason }).sorted { $0.key < $1.key }.map { key, rows in
            let name = Chain.all.first { $0.id == rows[0].chain }?.name ?? rows[0].chain
            let lines = rows.compactMap { row in row.line ?? oldOrder(row.old) ?? rowLines[row.old] }
            return RenewAllGroup(id: "sem-base-\(key)", title: name + ": " + rows[0].reason, orders: lines)
        }
    }

    // MARK: Cancelar

    private func cancelReview() -> RenewAllCancelReview {
        let networks = (cancelPrep?.preps ?? []).map { prep -> RenewAllCancelReview.Network in
            let network = prep.network
            let creates = network.creates
            let shown = cancelPrep?.shownFee(network.chain.id) ?? prep.oneInchFee
            let fee: String? = prep.oneInchCount > 0 ? Fmt.crypto(shown, decimals: network.chain.nativeDecimals, symbol: network.chain.nativeSymbol) : nil
            return RenewAllCancelReview.Network(
                id: network.chain.id, name: network.chain.name, cowCancels: prep.cowCount, oneInchCancels: prep.oneInchCount,
                oneInchFee: fee, cowCreates: creates.filter { $0.venue == .cow }.count,
                oneInchCreates: creates.filter { $0.venue == .oneInch }.count, bothCreates: creates.filter { $0.venue == .both }.count,
                twins: creates.filter { $0.twinOf != nil }.count,
                deadlines: Dictionary(grouping: creates.compactMap(RenewAllTexts.days), by: { $0 })
                    .map { RenewAllDeadline(days: $0.key, count: $0.value.count) }.sorted { $0.days < $1.days },
                orders: creates.map { order($0) })
        }
        let adoptedLines = olds.values.flatMap { $0 }.filter { adopted.contains($0.lowercased()) }.compactMap { oldOrder($0) }
        return RenewAllCancelReview(networks: networks, adopted: adoptedLines, failed: failedGroups(), skipped: skippedGroups + refusedGroups(), counts: counts,
                                    contracts: cancelSentAny ? [] : contractsShown())
    }

    /// As redes que nao montaram ou nao gravaram (o motivo no titulo): nada delas foi cancelado.
    private func failedGroups() -> [RenewAllGroup] {
        chains.compactMap { chainID -> RenewAllGroup? in
            guard let reason = failedChains[chainID] else { return nil }
            let name = Chain.all.first { $0.id == chainID }?.name ?? chainID
            return RenewAllGroup(id: chainID, title: String(localized: "\(name): não foi possível montar. \(reason) Nada desta rede é cancelado."),
                                 orders: failedOrders[chainID] ?? [])
        }
    }

    /// Alguma rede desta rodada enviou cancelamento (alguma antiga nova, nao adotada, seguiu no lote).
    private var cancelSentAny = false

    /// Build 27 (17/12/2026): nada foi cancelado. A revisao do cancelamento volta com o motivo no alto e o "Tentar de novo"
    /// (as redes montadas de novo, ou as que falharam); sem nada a tentar, o resumo. Nunca a criacao so das adotadas.
    private func nothingCancelled(_ reasons: [String: String]) -> RenewAllScreen {
        let retryable = retryableChains
        guard !(cancelPrep?.preps.isEmpty ?? true) || !retryable.isEmpty else { return .summary(summary()) }
        var review = cancelReview()
        review.retry = true
        let lines = chains.compactMap { chainID in
            reasons[chainID].map { "\(Chain.all.first { $0.id == chainID }?.name ?? chainID): \($0)" }
        }
        review.topNote = ([String(localized: "Nada foi cancelado. As ordens continuam como estavam.")] + lines + [lastNote].compactMap { $0 })
            .joined(separator: "\n")
        lastNote = nil
        return .cancelReview(review)
    }

    /// As redes do plano que falharam antes de qualquer envio (a montagem, a gravacao): o "Tentar de novo" monta de novo.
    private var retryableChains: Set<String> {
        guard !cancelSentAny, let plan else { return [] }
        return Set(plan.networks.map(\.chain.id).filter { failedChains[$0] != nil })
    }

    /// A rede que falhou volta ao lote (as antigas e as sem antiga dela, do plano), para montar de novo.
    private func unfail(_ chainIDs: Set<String>) {
        for chainID in chainIDs {
            guard failedChains[chainID] != nil, let network = plan?.networks.first(where: { $0.chain.id == chainID }) else { continue }
            counts.left -= failedOrders[chainID]?.count ?? 0
            failedChains[chainID] = nil
            failedOrders[chainID] = nil
            var list = olds[chainID] ?? []
            for old in network.records.compactMap(\.replacement?.oldOrderID) where !list.contains(where: { $0.lowercased() == old.lowercased() }) {
                list.append(old)
            }
            olds[chainID] = list
            extras[chainID] = network.creates.filter { $0.replacesCoW == nil && $0.replacesOneInch == nil }
        }
    }

    /// "Tentar de novo" sem nenhuma rede montada: monta de novo as que falharam (nada e assinado aqui).
    func retryCancel() async -> RenewAllScreen {
        guard let plan, let driver, !closing else { return .summary(summary()) }
        let chainIDs = retryableChains
        guard !chainIDs.isEmpty else { return .summary(summary()) }
        unfail(chainIDs)
        lastNote = nil
        let prep = await driver.prepareCancelAll(plan, only: chainIDs)
        note(failed: prep.failed)
        cancelPrep = prep
        note(refused: prep)
        return nothingCancelled([:])
    }

    func confirmCancel() async -> RenewAllScreen {
        guard let shown = cancelPrep, let plan, let driver else { return .summary(summary()) }
        lastNote = nil
        let refreshing = Date()
        let (fresh, unchanged) = await driver.refreshCancelAll(shown, plan: plan)
        RenewAllTiming.note("remontagem do cancelamento no toque", since: refreshing)
        cancelPrep = fresh
        note(failed: fresh.failed)
        note(refused: fresh)
        // Nunca assinar o que a revisao nao mostrou: mudou, a revisao volta com o novo.
        guard unchanged else {
            lastNote = RenewAllTexts.changed
            // Build 27: nenhuma rede montou de novo: com algo ja enviado nesta rodada, segue para a prova; sem nada, a revisao
            // do cancelamento com o motivo (nunca a criacao so das adotadas).
            if fresh.preps.isEmpty { return cancelSentAny ? await confirmProofs() : nothingCancelled([:]) }
            return .cancelReview(cancelReview())
        }
        // Re-auditoria: a permissao do aviso pedida no toque, antes do primeiro envio: existe para qualquer saida depois (o
        // fundo, o travar, o fechar).
        // M13 (17/12/2026): o "Fechar e avisar depois" so com o aviso permitido de fato (lido de novo depois do pedido).
        if notifies { notificationsAllowed = await PriceAlertCenter.requestPermission() }
        // M2: a tela ainda aberta, o app destravado e sem ter travado desde o toque.
        guard mayExecute else { return .summary(summary()) }
        phase = .cancelling
        progressTexts = [:]
        for prep in fresh.preps { progressTexts[prep.network.chain.id] = (String(localized: "Esperando a sua confirmação"), false) }
        publish()
        // Em linhas, como o resto da tela; quantas delas estao nos dois livros vai junto no motivo (passada final do iOS).
        signingOrders = fresh.preps.reduce(0) { $0 + ($1.network.records.isEmpty ? $1.cowCount + $1.oneInchCount : $1.network.records.count) }
        signingBoth = fresh.preps.reduce(0) { $0 + $1.network.records.filter { RenewBatchDriver.oldOrders($0) == 2 }.count }
        executing = true
        cancelRows = Dictionary(fresh.preps.map { prep in
            (prep.network.chain.id, prep.network.records.isEmpty ? prep.cowCount + prep.oneInchCount : prep.network.records.count)
        }, uniquingKeysWith: +)
        cancelDone = []
        headline = Self.counter(String(localized: "Cancelando"), 0, of: cancelRows.values.reduce(0, +))
        publish()
        let sending = Date()
        let cancelOutcome = await driver.executeCancelAll(fresh)
        cancelSentAt = Date()
        RenewAllTiming.note("assinatura e envio dos cancelamentos", since: sending)
        headline = nil
        executing = false
        switch cancelOutcome {
        case .expired:
            lastNote = RenewAllTexts.expired
            cancelPrep = await driver.prepareCancelAll(plan, only: Set(fresh.preps.map(\.network.chain.id)))
            note(refused: cancelPrep)
            return .cancelReview(cancelReview())
        case .notSigned(let text):
            lastNote = text
            return .cancelReview(cancelReview())
        case .done(let results):
            var expired: Set<String> = []
            var notSaved: [String: String] = [:]
            for prep in fresh.preps {
                let chainID = prep.network.chain.id
                switch results[chainID] {
                case .sent(let report)?:
                    absorbCancel(report, prep: prep)
                    // Build 27: enviou de verdade so se alguma antiga desta rodada seguiu no lote (nao a que saiu com o motivo).
                    if (olds[chainID] ?? []).contains(where: { !adopted.contains($0.lowercased()) }) { cancelSentAny = true }
                case .expired?, nil:
                    expired.insert(chainID)
                case .notSigned(let text)?:
                    expired.insert(chainID)
                    if let text { lastNote = text }
                case .notSaved(let text)?:
                    notSaved[chainID] = text
                }
            }
            // L4: o motivo na nota e em cada linha da rede (o resumo). Build 27: com alguma rede enviada, a que nao gravou fica no
            // grupo "Redes que nao cancelaram" da criacao; sem nenhuma, ela e montada de novo para o "Tentar de novo".
            if cancelSentAny {
                note(failed: notSaved)
                for text in Set(notSaved.values).sorted() { addNote(text) }
            }
            let again = cancelSentAny ? expired : expired.union(notSaved.keys)
            if !again.isEmpty {
                // O plano desta rede venceu enquanto o dono confirmava (ou nao gravou): nada dela saiu. A revisao volta so com ela.
                if !expired.isEmpty { lastNote = lastNote ?? RenewAllTexts.expired }
                cancelPrep = await driver.prepareCancelAll(plan, only: again)
                note(failed: cancelPrep?.failed ?? [:])
                note(refused: cancelPrep)
                if !cancelSentAny { return nothingCancelled(notSaved) }
                if !(cancelPrep?.preps.isEmpty ?? true) { return .cancelReview(cancelReview()) }
            }
            if !cancelSentAny {
                cancelPrep = nil
                return nothingCancelled(notSaved)
            }
            cancelPrep = nil
            return await confirmProofs()
        }
    }

    private func absorbCancel(_ report: RenewCancelReport, prep: RenewCancelPrep) {
        let chainID = prep.network.chain.id
        // Auditoria de 16/12/2026: "Canceladas" so conta a antiga com o cancelamento provado (a espera, `noteProven`): a CoW
        // nao enviada ou sem resposta (`cowNotSent`, `cowUncertain`) e a 1inch sem recibo (`oneInchPending`) nunca contam antes.
        for (old, reason) in report.dropped {
            gone[old.lowercased()] = reason
            olds[chainID]?.removeAll { $0.lowercased() == old.lowercased() }
        }
        let unsent = report.cowNotSent.count + report.cowUncertain.count
        if unsent > 0 { progressTexts[chainID] = (RenewAllTexts.cowPending(unsent), false) }
        convert(report.converted, chainID: chainID)
        // Pentest de 15/12/2026, N3: o app travou depois da assinatura; o resto nao saiu (os avisos de cada linha dizem).
        if report.locked { lastNote = RenewAllFlow.lockedNote }
        // Pentest de 15/12/2026, N4: a retirada que nao gravou: a conferencia das trocas tenta de novo.
        if !report.dropPending.isEmpty { LimitRenewalCenter.shared.retryDrops(report.dropPending, session: session) }
    }

    /// As antigas provadas canceladas (minusculas), contadas uma vez em "Canceladas" (as adotadas ja entraram no comeco).
    private var proven: Set<String> = []

    private func noteProven(_ ready: [String: [String]]) {
        for id in ready.values.flatMap({ $0 }) {
            let key = id.lowercased()
            guard !adopted.contains(key), proven.insert(key).inserted else { continue }
            counts.cancelled += 1
        }
    }

    /// Mais um aviso na nota da tela (sem repetir).
    private func addNote(_ text: String) {
        guard !(lastNote?.contains(text) ?? false) else { return }
        lastNote = [lastNote, text].compactMap { $0 }.joined(separator: "\n")
    }

    /// Correcao C (14/12/2026): o par que virou "a CoW fica, a 1inch e refeita como gemea dela": a antiga desta troca passa a
    /// ser a da 1inch (o hash). O lote segue com ela, e solta a da CoW so ao fechar (como as outras tomadas).
    private func convert(_ converted: [String: String], chainID: String) {
        for (uid, hash) in converted {
            olds[chainID] = (olds[chainID] ?? []).map { $0.lowercased() == uid.lowercased() ? hash : $0 }
            // A CoW fica aberta: a troca agora e so a da 1inch (uma ordem).
            if var line = oldOrders[uid.lowercased()] { line.orders = 1; oldOrders[hash.lowercased()] = line }
            take([hash])
        }
        if !converted.isEmpty { addNote(RenewBatchDriver.keptCoW) }
    }

    /// "Cancelar na CoW de novo": os UIDs que a API ainda mostra abertos, de todas as redes, numa confirmacao.
    func resendCoW() async -> RenewAllScreen {
        guard let driver, !closing else { return .summary(summary()) }
        var preps: [RenewCancelPrep] = []
        for (chainID, uids) in cowStillOpen where !uids.isEmpty {
            do {
                if let prep = try await driver.prepareCoWCancel(chainID: chainID, uids: uids) {
                    // O par cuja 1inch ainda nao confirmou fica de fora desta confirmacao, com o motivo (correcao A).
                    if let reason = prep.refused.values.first { lastNote = reason }
                    preps.append(prep)
                }
            } catch {
                lastNote = error.localizedDescription
            }
        }
        guard !preps.isEmpty else { return await confirmProofs() }
        // M2: a tela ainda aberta, o app destravado e sem ter travado desde o toque.
        guard mayExecute else { return .summary(summary()) }
        phase = .cancelling
        progressTexts = [:]
        for prep in preps { progressTexts[prep.network.chain.id] = (String(localized: "Esperando a sua confirmação"), false) }
        publish()
        let all = RenewCancelAllPrep(resending: preps, preparedAt: Date())
        signingOrders = preps.reduce(0) { $0 + $1.cowCount }
        signingBoth = 0
        executing = true
        let resendOutcome = await driver.executeCancelAll(all)
        executing = false
        switch resendOutcome {
        case .notSigned(let text):
            // Nada foi assinado: o pedido continua no andamento.
            lastNote = text
            return cowPendingScreen()
        case .expired:
            lastNote = RenewAllTexts.expired
            return cowPendingScreen()
        case .done(let results):
            for prep in preps {
                let chainID = prep.network.chain.id
                switch results[chainID] {
                case .sent(let report)?:
                    absorbCancel(report, prep: prep)
                    // L2: so as UIDs desta rede que sairam de novo (as recusadas do par ficam de fora).
                    // Re-auditoria: as que o relatorio diz nao enviadas ou sem resposta (e as tiradas ou convertidas) nao contam.
                    let skipped = Set((Array(prep.refused.keys) + report.cowNotSent + report.cowUncertain + Array(report.dropped.keys)
                                       + Array(report.converted.keys)).map { $0.lowercased() })
                    resentCoW.formUnion((cowStillOpen[chainID] ?? []).map { $0.lowercased() }.filter { !skipped.contains($0) })
                case .notSaved(let text)?: addNote(text)
                case .notSigned(let text)?: if let text { addNote(text) }
                case .expired?, nil: break
                }
            }
        }
        cowStillOpen = [:]
        return await confirmProofs()
    }

    // MARK: A prova

    /// A espera curta das provas de todas as redes (a regra nova: segundos), com o andamento na tela. Da para fechar: a espera
    /// para na passada seguinte e o app avisa depois.
    private func confirmProofs(ceiling: TimeInterval = RenewBatchDriver.proofCeiling) async -> RenewAllScreen {
        guard let driver, !closing else { return .summary(summary()) }
        let ids = olds.filter { !$0.value.isEmpty }
        guard !ids.isEmpty else { return await prepareCreateReview(ready: [:], waiting: [:]) }
        phase = .confirming
        progressTexts = [:]
        for chainID in ids.keys { progressTexts[chainID] = (RenewAllTexts.confirming(ids[chainID]?.count ?? 0), false) }
        headline = Self.counter(String(localized: "Confirmando"), 0, of: ids.values.reduce(0) { $0 + $1.count })
        publish()
        stopsForCoW = true
        let proving = Date()
        let report = await driver.awaitProofs(ids, ceiling: ceiling) { [weak self] report in
            await MainActor.run { self?.passed(report) ?? false }
        }
        RenewAllTiming.note("prova dos cancelamentos", since: proving)
        headline = nil
        roundWait = nil
        stopsForCoW = false
        absorb(report)
        guard !closing else { return .summary(summary()) }
        // Auditoria de 16/12/2026: a CoW que nao recebeu o cancelamento (nao enviado ou sem resposta) e ainda o mostra aberto:
        // o lote termina o trabalho aqui, pedindo a confirmacao no proprio andamento.
        if stoppedForCoW {
            stoppedForCoW = false
            return cowPendingScreen()
        }
        return await prepareCreateReview(ready: report.ready, waiting: report.waiting)
    }

    /// As UIDs da CoW ja reenviadas nesta rodada: a espera nao para de novo por elas (a regra do marcador decide).
    private var resentCoW: Set<String> = []
    private var stoppedForCoW = false
    /// L3: a parada pela CoW pendente ja aconteceu nesta rodada.
    private var cowStopUsed = false
    /// L1: quantas ordens a confirmacao em curso assina (o motivo do Face ID ou PIN de varias redes).
    private var signingOrders = 0
    /// Passada final do iOS: quantas dessas linhas estao nos dois livros (duas ordens cada), dito no motivo.
    private var signingBoth = 0
    /// FIX 9c: a conta de todas as redes no andamento (`RenewAllProgress.line`), e o que ela soma.
    private var headline: String?
    private var cancelRows: [String: Int] = [:]
    private var cancelDone: Set<String> = []

    /// M9: a marca da revisao das novas, separada: abaixo do preco de agora, e sem preco de mercado para comparar.
    static func consentText(below: [String], unpriced: [String]) -> String? {
        var parts: [String] = []
        if !below.isEmpty { parts.append(String(localized: "Criar mesmo abaixo do preço de agora: \(below.joined(separator: "; ")).")) }
        if !unpriced.isEmpty {
            parts.append(String(localized: "Criar mesmo sem preço de mercado para comparar: \(unpriced.joined(separator: "; "))."))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// "Cancelando: 37 de 100".
    static func counter(_ verb: String, _ done: Int, of total: Int) -> String {
        String(localized: "\(verb): \(done) de \(total)")
    }
    /// Passada final do iOS (L-A): um envio desta rodada em curso (do toque confirmado ate o envio voltar).
    private var executing = false
    /// So a espera depois dos cancelamentos para pela CoW pendente; a do toque em "Criar" segue (o botao da revisao oferece).
    private var stopsForCoW = false

    private var cowPendingCount: Int {
        cowStillOpen.values.flatMap { $0 }.filter { !resentCoW.contains($0.lowercased()) }.count
    }

    /// O andamento parado na CoW pendente, com o pedido de confirmar.
    private func cowPendingScreen() -> RenewAllScreen {
        phase = .confirming
        let pending = cowStillOpen.values.flatMap { $0 }.count
        for (chainID, uids) in cowStillOpen where !uids.isEmpty { progressTexts[chainID] = (RenewAllTexts.cowPending(uids.count), false) }
        var progress = progressValue(cowPending: pending)
        progress.cowOrders = chains.flatMap { cowStillOpen[$0] ?? [] }.compactMap { oldOrder($0) }
        return .progress(progress)
    }

    /// L3: "Criar as prontas agora": a espera segue sem parar pela CoW pendente, e as prontas vao para a revisao das novas.
    func createReadyNow() async -> RenewAllScreen {
        guard !closing else { return .summary(summary()) }
        cowStopUsed = true
        // Re-auditoria (N2): uma passada so; a CoW pendente segue esperando a prova (ou o cartao da lista).
        return await confirmProofs(ceiling: 0)
    }

    /// Uma passada da espera: o andamento de cada rede. Falso: a tela fechou, a espera para.
    private func passed(_ report: RenewProofsReport) -> Bool {
        noteProven(report.ready)
        let readyCount = report.ready.values.reduce(0) { $0 + $1.count }
        // Auditoria 2 de 17/12/2026, item 1: as provas chegaram e os termos da taxa da 1inch ainda estao sendo lidos (a espera
        // segue por eles, para a revisao das novas ser uma confirmacao so). Item 2: a 1inch limitando, a linha calma.
        roundWait = report.waitReason
        headline = report.preparingCreates && report.waitingCount == 0 ? String(localized: "Preparando as ordens novas")
            : Self.counter(String(localized: "Confirmando"), readyCount, of: readyCount + report.waiting.values.reduce(0) { $0 + $1.count })
        for chainID in Set(report.ready.keys).union(report.waiting.keys) {
            let ready = report.ready[chainID]?.count ?? 0, waiting = report.waiting[chainID]?.count ?? 0
            progressTexts[chainID] = waiting == 0 ? (String(localized: "Cancelamentos confirmados"), true)
                : (String(localized: "Confirmando: \(ready) de \(ready + waiting)"), false)
        }
        publish()
        // A CoW pendente que ainda nao foi pedida de novo: a espera para, e o andamento pede a confirmacao.
        let fresh = report.cowStillOpen.values.flatMap { $0 }.filter { !resentCoW.contains($0.lowercased()) }
        // L3: para uma vez por rodada; depois, a CoW pendente espera a prova sem segurar as prontas. M12 (17/12/2026): so com a
        // ordem ainda aberta na CoW `cowOpenGrace` depois do envio (a lista da CoW atrasa); antes disso, a espera segue.
        let late = Date().timeIntervalSince(cancelSentAt ?? .distantPast) >= Self.cowOpenGrace
        if stopsForCoW, !cowStopUsed, !fresh.isEmpty, late {
            cowStillOpen = report.cowStillOpen
            stoppedForCoW = true
            cowStopUsed = true
            return false
        }
        return !closing
    }

    /// O que a espera tirou do lote (com o aviso), converteu (correcao C), e deixou aberto na CoW.
    private func absorb(_ report: RenewProofsReport) {
        noteProven(report.ready)
        for (old, notice) in report.gone {
            gone[old.lowercased()] = notice
            for chainID in olds.keys { olds[chainID]?.removeAll { $0.lowercased() == old.lowercased() } }
        }
        for (chainID, ids) in olds {
            let converted = report.converted.filter { uid, _ in ids.contains { $0.lowercased() == uid } }
            if !converted.isEmpty { convert(converted, chainID: chainID) }
        }
        cowStillOpen = report.cowStillOpen
        if !report.dropPending.isEmpty { LimitRenewalCenter.shared.retryDrops(report.dropPending, session: session) }
    }

    // MARK: Criar

    /// Monta o bloco seguinte de cada rede (ate 20) com as provadas e mostra a revisao de todas as redes. As que ainda esperam
    /// a prova aparecem junto e entram no envio assim que a rede confirmar.
    ///
    /// Auditoria 2 de 17/12/2026, item 6 (re-auditoria): um laco, e nao a chamada dela mesma. O bloco sem nada para assinar
    /// com mais na fila monta o seguinte ja; se foi a 1inch que adiou tudo, antes espera `oneInchPause`, ate `assemblyCeiling`
    /// de relogio. Passado o teto, a revisao fica na espera calma, com as linhas esperando e o "Conferir de novo".
    ///
    /// Auditoria 4 de 17/12/2026: o teto contava so as passadas seguidas da 1inch limitando; a passada que adiava tudo sem
    /// motivo voltava ja, sem pausa e sem teto. Agora toda passada sem tela espera (`passPause`, ou `oneInchPause` com a 1inch
    /// limitando), e um teto so de relogio (`assemblyCeiling`, desde a primeira passada) vale para todas: passado, a revisao
    /// fica na espera calma com o "Conferir de novo", e as linhas continuam esperando na fila.
    private func prepareCreateReview(ready: [String: [String]], waiting: [String: [String]]) async -> RenewAllScreen {
        var ready = ready, waiting = waiting
        let started = Date()
        while true {
            let (screen, limitedChains) = await assembleCreateReview(ready: ready, waiting: waiting)
            if let screen { return screen }
            if Date().timeIntervalSince(started) >= Self.assemblyCeiling { return .createReview(createReview()) }
            if limitedChains.isEmpty {
                // M1: o bloco desta passada nao tinha nada para assinar (todas recusadas, ou adiadas sem motivo), mas sobrou
                // mais: o bloco seguinte, depois da pausa curta.
                guard await pauseBetweenPasses() else { return .summary(summary()) }
            } else {
                // Item 6: a 1inch adiou tudo o que esta passada montaria: espera aqui, com o motivo, e monta de novo sozinha
                // (nada foi assinado; da para fechar). Sem a pausa, a montagem seguinte gastaria de novo a chave que ela limita.
                guard await waitOutOneInch(limitedChains) else { return .summary(summary()) }
            }
            ready = round.next([:])
            waiting = [:]
        }
    }

    /// Auditoria 4 de 17/12/2026: a pausa de toda passada da montagem que nao deu tela (`passPause`). Falso: a tela fechou.
    private func pauseBetweenPasses() async -> Bool {
        let end = Date().addingTimeInterval(Self.passPause)
        while Date() < end, !closing { try? await Task.sleep(for: .seconds(1)) }
        return !closing
    }

    /// Uma passada de `prepareCreateReview`: a tela, ou nil quando o bloco nao tinha nada para assinar e sobrou mais na fila
    /// (com as redes em que a 1inch adiou linhas).
    private func assembleCreateReview(ready: [String: [String]], waiting: [String: [String]]) async -> (RenewAllScreen?, Set<String>) {
        guard let driver, !closing else { return (.summary(summary()), []) }
        onScreen?(.loading(RenewAllLoading(text: String(localized: "Montando as ordens novas…"), coins: coins)))
        let (allowed, allowedExtras) = priceChecked(ready: ready, extras: extras)
        let preparing = Date()
        let results = await driver.prepareCreatesAll(ready: allowed, extras: allowedExtras)
        RenewAllTiming.note("montagem das novas", since: preparing)
        createPreps = []
        round.reset()
        var heldBack: [String: [String]] = [:]
        // Auditoria 2 de 17/12/2026, itens 2 e 6: as redes em que a 1inch adiou linhas (429 na montagem).
        var limitedChains = Set<String>()
        for chainID in chains {
            switch results[chainID] {
            case .success(let prep)?:
                // H7: sem a prova lida agora, a linha espera (nunca sai do lote por uma leitura).
                if !prep.waiting.isEmpty { heldBack[chainID] = prep.waiting }
                extras[chainID] = prep.remainingExtras
                // M1: as antigas alem do bloco ficam guardadas por rede (o toque remonta so o bloco). Item 6: as que a 1inch
                // adiou esperam com o motivo e entram sozinhas no bloco seguinte (nunca "nao criadas").
                if prep.waitReason != nil { limitedChains.insert(chainID) }
                round.carry(prep.remaining, chainID: chainID, limited: prep.waitReason != nil)
                for refusal in prep.excluded + prep.plans.refused {
                    reviewExcluded.append(order(refusal.create, notes: [refusal.reason]))
                }
                if prep.combined != nil { createPreps.append(prep) }
            case .failure(let text)?:
                // O saldo das taxas desta rede: nada dela entra agora; os registros ficam para a retomada.
                for old in allowed[chainID] ?? [] { if let line = oldOrder(old, notes: [text.text]) { reviewExcluded.append(line) } }
                for create in allowedExtras[chainID] ?? [] { reviewExcluded.append(order(create, notes: [text.text])) }
                extras[chainID] = []
            case nil:
                // Nada desta rede montou (as sem antiga barradas pelo preco ja estao nas de fora): a fila dela acaba aqui.
                extras[chainID] = []
            }
        }
        waitingOlds = waiting.filter { !$0.value.isEmpty }
        for (chainID, ids) in heldBack {
            let known = Set((waitingOlds[chainID] ?? []).map { $0.lowercased() })
            waitingOlds[chainID, default: []] += ids.filter { !known.contains($0.lowercased()) }
        }
        createWait = limitedChains.isEmpty ? nil : .oneInchRateLimited
        if createPreps.isEmpty, waitingOlds.isEmpty, hasMore { return (nil, limitedChains) }
        guard !createPreps.isEmpty || !waitingOlds.isEmpty else {
            notCreated += reviewExcluded
            reviewExcluded = []
            return (.summary(summary()), [])
        }
        return (.createReview(createReview()), [])
    }

    /// A revisao das novas apareceu na tela (a tela chama ao mostrar): o que ela mostra fica guardado em cada bloco, com as
    /// linhas esperando a prova (o valor, o minimo, as moedas e os livros de cada uma). So daqui o teto do toque muda.
    func markReviewShown() {
        let records = (session.metadata.limitRenewals ?? []).filter { $0.walletID == walletID }
        createPreps = createPreps.map { prep in
            var prep = prep
            let pending = (waitingOlds[prep.chainID] ?? []).compactMap { old -> RenewCreate? in
                guard let record = records.first(where: { $0.replacement?.oldOrderID.lowercased() == old.lowercased() }),
                      let network = renewNetworks[prep.chainID],
                      case .success(let create) = RenewBatchDriver.create(from: record, network: network) else { return nil }
                return create
            }
            prep.markShown(pending: pending)
            return prep
        }
        shownPreps = createPreps
    }

    /// O degrau de preco de agora: abaixo de metade, fica de fora; abaixo de 98% (ou sem preco), a marca explicita.
    private func priceChecked(ready: [String: [String]], extras: [String: [RenewCreate]]) -> ([String: [String]], [String: [RenewCreate]]) {
        var allowed: [String: [String]] = [:]
        var allowedExtras: [String: [RenewCreate]] = [:]
        let records = (session.metadata.limitRenewals ?? []).filter { $0.walletID == walletID }
        for (chainID, list) in ready {
            for old in list {
                guard let record = records.first(where: { $0.replacement?.oldOrderID.lowercased() == old.lowercased() }) else { continue }
                let check = LimitRenewalCenter.shared.resumeCheck(record, session: session, portfolio: portfolio)
                if let check, check.0.blocks {
                    if let line = oldOrder(old, notes: [check.1]) ?? order(record) { reviewExcluded.append(line) }
                    continue
                }
                // Auditoria de 17/12/2026, L1: sem a conferencia (uma das moedas sem resolver), como sem preco: a marca explicita.
                let state = check?.0 ?? .unknown
                // Pelo id da antiga (o `rowID` da ordem nova que a substitui), e nao pelo texto: duas ordens podem ter o mesmo.
                if state.needsConsent || state == .unknown { consentRows.insert(old.lowercased()) }
                if state == .unknown { unpricedRows.insert(old.lowercased()) }
                // L1: a pronta nao vence mais em 24 h: cancelada ha mais que isso, a idade vai na marca propria.
                if let savedAt = record.replacement?.savedAt, Date().timeIntervalSince(savedAt) > 86_400 {
                    staleRows[old.lowercased()] = max(1, Int(Date().timeIntervalSince(savedAt) / 86_400))
                }
                allowed[chainID, default: []].append(old)
            }
        }
        // Pentest de 15/12/2026, A4: as gemeas sem antiga passam pelo mesmo degrau, pelo id da linha.
        for (chainID, list) in extras {
            for create in list {
                let check = Self.check(create, portfolio: portfolio)
                if check.0.blocks {
                    reviewExcluded.append(order(create, notes: [check.1]))
                    continue
                }
                if check.0.needsConsent { consentRows.insert(create.rowID.lowercased()) }
                if check.0 == .unknown { unpricedRows.insert(create.rowID.lowercased()) }
                allowedExtras[chainID, default: []].append(create)
            }
        }
        return (allowed, allowedExtras)
    }

    private func createReview() -> RenewAllCreateReview {
        let networks = createPreps.map { prep -> RenewAllCreateReview.Network in
            let chain = Chain.all.first { $0.id == prep.chainID }
            let orders = prep.plans.planned.map { item -> RenewAllOrder in
                let create = item.create
                var notes = item.plan.review.warnings.filter(\.shownInReview).map { PlanWarningText.text($0, chain: item.plan.chain) }
                // Pentest de 15/12/2026, F3: a ordem separada da 1inch que fica: o aviso antes de assinar (a marca vai abaixo).
                if prep.unpaired.contains(create.rowID.lowercased()) { notes.append(RenewBatchDriver.unpairsBeforeSigning) }
                // M9 (17/12/2026): sem preco de mercado nao e "abaixo do preco": o rotulo diz o que e.
                if unpricedRows.contains(create.rowID.lowercased()) {
                    notes.insert(String(localized: "Sem preço de mercado para comparar"), at: 0)
                } else if consentRows.contains(create.rowID.lowercased()) {
                    notes.insert(String(localized: "Abaixo do preço de agora"), at: 0)
                }
                if let days = staleRows[create.rowID.lowercased()] { notes.append(Self.staleNote(days)) }
                return order(create, notes: notes)
            }
            // O que a confirmacao assina na rede: as transacoes do bloco (o plano junto) e a taxa maxima delas com a folga do teto.
            let transactions = (prep.combined?.transactions ?? []).compactMap { $0 as? EVMTransaction }
            let cost = transactions.reduce(BigUInt()) { $0 + $1.maxExecutionCost }
            let fee = transactions.isEmpty || chain == nil ? nil
                : Fmt.crypto(RenewBatchDriver.shownFee(cost), decimals: chain!.nativeDecimals, symbol: chain!.nativeSymbol)
            // M2: as autorizacoes do bloco inteiro, do plano que a confirmacao assina, no cartao da rede.
            let approvals = RenewAllTexts.approvalLines(prep)
            return RenewAllCreateReview.Network(id: prep.chainID, name: chain?.name ?? prep.chainID, orders: orders,
                                                transactions: transactions.count, fee: fee, approvals: approvals)
        }
        reviewGeneration += 1
        let planned = createPreps.flatMap(\.plans.planned)
        let consentLabels = planned.filter { consentRows.contains($0.create.rowID.lowercased()) && !unpricedRows.contains($0.create.rowID.lowercased()) }
            .map { Self.label($0.create) }
        let unpricedLabels = planned.filter { unpricedRows.contains($0.create.rowID.lowercased()) }.map { Self.label($0.create) }
        let staleLabels = planned.compactMap { item in
            staleRows[item.create.rowID.lowercased()].map { Self.staleLabel(Self.label(item.create), days: $0) }
        }
        let acknowledgements = createPreps.flatMap(\.acknowledgements).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let waiting = chains.flatMap { waitingOlds[$0] ?? [] }.compactMap { oldOrder($0, notes: []) }
            .map { line -> RenewAllOrder in
                var line = line
                line.detail = String(localized: "Entra assim que a rede confirmar o cancelamento.")
                return line
            }
        // Auditoria 2 de 17/12/2026, item 6: as que a 1inch adiou, listadas com o motivo (e fora do "mais N").
        let limited = round.waitingForOneInch(chains.flatMap { olds[$0] ?? [] }).compactMap { oldOrder($0, notes: []) }
        var review = RenewAllCreateReview(
            networks: networks, failed: failedGroups(), generation: reviewGeneration, waiting: waiting, excluded: reviewExcluded,
            consentText: Self.consentText(below: consentLabels, unpriced: unpricedLabels),
            staleText: staleLabels.isEmpty ? nil
                : String(localized: "Criar mesmo assim as que foram canceladas há mais de 24 horas: \(staleLabels.joined(separator: "; "))."),
            doubleText: acknowledgements.isEmpty ? nil : acknowledgements.joined(separator: "\n"),
            more: max(0, round.count - limited.count) + extras.values.reduce(0) { $0 + $1.count },
            newOrders: planned.count,
            counts: counts, cowStillOpen: cowPendingCount)
        review.waitNote = (createWait ?? (limited.isEmpty ? nil : .oneInchRateLimited))?.text
        review.limited = limited
        return review
    }

    private var reviewGeneration = 0

    /// Auditoria do iOS de 17/12/2026, M1: a fila das rodadas (as antigas alem do bloco mostrado, por rede; `RenewAllRound`).
    private var round = RenewAllRound()

    /// Sobrou algo para um bloco seguinte (antigas alem do bloco, ou ordens novas sem antiga).
    private var hasMore: Bool { round.hasMoreOlds || extras.values.contains { !$0.isEmpty } }

    /// As antigas que o bloco de uma rede substitui.
    private static func plannedOlds(_ prep: RenewCreatePrep) -> [String] {
        prep.plans.planned.compactMap { $0.create.replacesCoW ?? $0.create.replacesOneInch }
    }

    /// As ordens sem antiga de volta na fila da rede (cada linha uma vez, as de agora primeiro).
    private func restoreExtras(_ list: [RenewCreate], chainID: String) {
        var merged: [RenewCreate] = []
        for create in list + (extras[chainID] ?? []) where !merged.contains(where: { $0.rowID.lowercased() == create.rowID.lowercased() }) {
            merged.append(create)
        }
        extras[chainID] = merged
    }

    /// Auditoria 2 de 17/12/2026, item 6: a 1inch adiou tudo o que a montagem faria: o andamento diz por que (calmo, nao e
    /// erro), espera `oneInchPause`, e a montagem segue sozinha. Nada foi assinado: da para fechar (o cartao da lista de ordens e
    /// o aviso ficam). Falso: a tela fechou.
    private func waitOutOneInch(_ chainIDs: Set<String>) async -> Bool {
        phase = .confirming
        progressTexts = [:]
        headline = nil
        for chainID in chainIDs { progressTexts[chainID] = (String(localized: "Esperando"), false) }
        roundWait = .oneInchRateLimited
        publish()
        let end = Date().addingTimeInterval(Self.oneInchPause)
        while Date() < end, !closing { try? await Task.sleep(for: .seconds(1)) }
        roundWait = nil
        return !closing
    }

    /// Quanto a montagem espera a 1inch antes de tentar de novo, quando ela adiou tudo (o `OneInchRateLimiter` desacelera por
    /// 3 minutos depois de um 429; a montagem seguinte ja anda no ritmo dele).
    static let oneInchPause: TimeInterval = 20
    /// Re-auditoria: quanto, de relogio, a montagem segue tentando sozinha sem dar tela (o mesmo teto da paciencia do envio,
    /// `RenewBatchSender.rateLimitPatience`). Auditoria 4 de 17/12/2026: desde a primeira passada, com a 1inch limitando ou nao.
    /// Passado isso, a revisao fica na espera calma com o "Conferir de novo".
    static let assemblyCeiling: TimeInterval = 10 * 60
    /// Auditoria 4 de 17/12/2026: a pausa entre as passadas sem tela que a 1inch nao adiou (todas recusadas, ou adiadas sem
    /// motivo). Antes, nenhuma: a passada que adiava tudo sem motivo voltava ja, sem fim.
    static let passPause: TimeInterval = 3

    /// O bloco seguinte de cada rede (as antigas `next`, as alem do bloco e as sem antiga), ou o resumo sem mais nada.
    private func nextRound(_ next: [String: [String]]) async -> RenewAllScreen {
        let ready = round.next(next)
        guard ready.values.contains(where: { !$0.isEmpty }) || extras.values.contains(where: { !$0.isEmpty }) || !waitingOlds.isEmpty else {
            return .summary(summary())
        }
        // FIX 9d: so falta o que espera a prova: a espera segue sozinha, no andamento, e a revisao das novas volta assim que a
        // rede confirmar (ou no teto, com as que ainda confirmam).
        if !ready.values.contains(where: { !$0.isEmpty }), !extras.values.contains(where: { !$0.isEmpty }), let driver, !closing {
            phase = .confirming
            progressTexts = [:]
            for (chainID, ids) in waitingOlds { progressTexts[chainID] = (RenewAllTexts.confirming(ids.count), false) }
            headline = Self.counter(String(localized: "Confirmando"), 0, of: waitingOlds.values.reduce(0) { $0 + $1.count })
            publish()
            let report = await driver.awaitProofs(waitingOlds) { [weak self] report in
                await MainActor.run { self?.passed(report) ?? false }
            }
            headline = nil
            roundWait = nil
            absorb(report)
            guard !closing else { return .summary(summary()) }
            return await prepareCreateReview(ready: report.ready, waiting: report.waiting)
        }
        return await prepareCreateReview(ready: ready, waiting: waitingOlds)
    }

    func confirmCreate() async -> RenewAllScreen {
        guard let driver else { return .summary(summary()) }
        lastNote = nil
        // As que a revisao mostrava esperando a prova: uma passada so (FIX 9d: o "Criar" cria as provadas na hora; as outras
        // entram quando a rede confirmar, depois deste envio, `nextRound`). Antes, o toque esperava ate 3 minutos por elas.
        var newlyReady: [String: [String]] = [:]
        if !waitingOlds.isEmpty {
            phase = .confirming
            progressTexts = [:]
            for (chainID, ids) in waitingOlds { progressTexts[chainID] = (RenewAllTexts.confirming(ids.count), false) }
            publish()
            let report = await driver.awaitProofs(waitingOlds, ceiling: createPreps.isEmpty ? RenewBatchDriver.proofCeiling : 0) { [weak self] report in
                await MainActor.run { self?.passed(report) ?? false }
            }
            headline = nil
            roundWait = nil
            absorb(report)
            guard !closing else { return .summary(summary()) }
            newlyReady = report.ready.filter { !$0.value.isEmpty }
            waitingOlds = report.waiting.filter { !$0.value.isEmpty }
        }
        // Monta de novo, agora (o plano vence em 60 s contados da montagem): as mesmas linhas, e as que acabaram de provar.
        var ready: [String: [String]] = [:]
        var shownExtras: [String: [RenewCreate]] = [:]
        for prep in createPreps {
            for item in prep.plans.planned {
                if let old = item.create.replacesCoW ?? item.create.replacesOneInch {
                    ready[prep.chainID, default: []].append(old)
                } else {
                    shownExtras[prep.chainID, default: []].append(item.create)
                }
            }
        }
        let consentBefore = consentRows
        let excludedBefore = reviewExcluded.count
        let staleBefore = staleRows
        // Auditoria de 17/12/2026, L1: as linhas que a revisao mostrou passam pelo degrau de preco de novo no toque (o preco
        // mudou desde a revisao): a que agora fica de fora, ou pede a marca, faz a revisao voltar.
        let shownChecked = priceChecked(ready: ready, extras: shownExtras)
        ready = shownChecked.0
        shownExtras = shownChecked.1
        let (newly, _) = priceChecked(ready: newlyReady, extras: [:])
        for (chainID, ids) in newly { ready[chainID, default: []] += ids }
        phase = .creating
        progressTexts = [:]
        onScreen?(.loading(RenewAllLoading(text: String(localized: "Montando as ordens novas…"), coins: coins)))
        // O que a revisao mostrou passa para os blocos remontados (`carryingShown`); a rede sem bloco mostrado volta na revisao.
        let preparing = Date()
        let results = RenewBatchDriver.carryingShown(from: shownPreps, into: await driver.prepareCreatesAll(ready: ready, extras: shownExtras))
        RenewAllTiming.note("remontagem das novas no toque", since: preparing)
        var fresh: [RenewCreatePrep] = []
        var differs = consentRows != consentBefore || reviewExcluded.count != excludedBefore || staleRows != staleBefore
        for chainID in chains {
            switch results[chainID] {
            case .success(let prep)?:
                for refusal in prep.excluded + prep.plans.refused { notCreated.append(order(refusal.create, notes: [refusal.reason])) }
                // H7: a que a remontagem do toque nao leu pronta espera a prova (a revisao volta: a linha saiu do bloco).
                for old in prep.waiting where !(waitingOlds[chainID] ?? []).contains(where: { $0.lowercased() == old.lowercased() }) {
                    waitingOlds[chainID, default: []].append(old)
                }
                // M1: o que a remontagem deixou para depois (as recem-provadas alem de 20) vai junto com o resto da rede. Item 6
                // (auditoria 2 de 17/12/2026): as que a 1inch adiou no toque esperam com o motivo.
                round.carry(prep.remaining, chainID: chainID, limited: prep.waitReason != nil)
                if !prep.remainingExtras.isEmpty { restoreExtras(prep.remainingExtras, chainID: chainID) }
                guard prep.combined != nil else { continue }
                if prep.changedSinceShown { differs = true }
                fresh.append(prep)
            case .failure(let text)?:
                // O saldo das taxas desta rede: nada dela sai nesta rodada, nem o resto da rede (M1), cada linha com o motivo.
                for old in (ready[chainID] ?? []) + round.drop(chainID) {
                    if let line = oldOrder(old, notes: [text.text]) { notCreated.append(line) }
                }
                for create in (shownExtras[chainID] ?? []) + (extras[chainID] ?? []) { notCreated.append(order(create, notes: [text.text])) }
                extras[chainID] = []
            case nil:
                break
            }
        }
        // Algo que a revisao nao mostrou (um aviso novo, a marca de uma recem-provada): a revisao volta antes de assinar.
        guard !differs else {
            createPreps = fresh
            lastNote = RenewAllTexts.changed
            return createPreps.isEmpty ? await nextRound([:]) : .createReview(createReview())
        }
        guard !fresh.isEmpty else { return await nextRound([:]) }
        // M2: a tela ainda aberta, o app destravado e sem ter travado desde o toque.
        guard mayExecute else { return .summary(summary()) }
        for prep in fresh {
            progressTexts[prep.chainID] = (String(localized: "Esperando a sua confirmação"), false)
        }
        publish()
        signingOrders = fresh.flatMap(\.plans.planned).count
        signingBoth = fresh.flatMap(\.plans.planned).filter { $0.create.venue == .both }.count
        executing = true
        // Auditoria 2 de 17/12/2026, item 3: as contas do envio comecam do zero (a contagem de cada rede so sobe).
        round.resetCreateCounts()
        waitReasons = [:]
        let sending = Date()
        let createOutcome = await driver.executeCreatesAll(fresh)
        RenewAllTiming.note("assinatura e envio das novas", since: sending)
        headline = nil
        waitReasons = [:]
        executing = false
        switch createOutcome {
        case .expired:
            // M1: nada saiu: o bloco inteiro (as antigas e as sem antiga) volta na revisao seguinte, com o resto de cada rede.
            lastNote = RenewAllTexts.expired
            var again: [String: [String]] = [:]
            for prep in fresh {
                again[prep.chainID] = Self.plannedOlds(prep)
                restoreExtras(RenewBatchDriver.extrasToRetry(prep, after: .expired), chainID: prep.chainID)
            }
            return await nextRound(again)
        case .notSigned(let text):
            lastNote = text
            createPreps = fresh
            return .createReview(createReview())
        case .done(let results):
            createPreps = []
            var next: [String: [String]] = [:]
            var stop = false
            for prep in fresh {
                switch results[prep.chainID] {
                case .sent(let report)?:
                    stop = absorbCreate(report) || stop
                    // Auditoria 2 de 17/12/2026, item 6: o envio parou pela 1inch (429 alem da paciencia): as antigas que nao foram
                    // tentadas esperam com o motivo e entram sozinhas no bloco seguinte (a montagem confere a presenca antes de
                    // reenviar). Nao sao "nao criadas".
                    if report.waitReason != nil {
                        let waits = report.notTried.compactMap { $0.replacesCoW ?? $0.replacesOneInch }
                        round.carry(waits, chainID: prep.chainID, limited: true)
                    }
                    let handled = Set((report.created.map(\.create.rowID) + report.refused.map(\.create.rowID)
                                       + report.handled.map(\.create.rowID)).map { $0.lowercased() })
                    olds[prep.chainID] = (olds[prep.chainID] ?? []).filter { !handled.contains($0.lowercased()) }
                case .expired?, .notSigned?, nil:
                    // O plano desta rede venceu enquanto o dono confirmava (ou a assinatura dela nao conferiu, com o motivo): nada
                    // dela saiu. Volta na revisao seguinte (as antigas e as sem antiga do bloco, M1).
                    if case .notSigned(let text?)? = results[prep.chainID] { addNote(text) } else { lastNote = lastNote ?? RenewAllTexts.expired }
                    next[prep.chainID] = Self.plannedOlds(prep)
                    restoreExtras(RenewBatchDriver.extrasToRetry(prep, after: .expired), chainID: prep.chainID)
                case .notSaved(let text)?:
                    // Nada desta rede saiu (o registro nao gravou): as do bloco ficam de fora com o motivo; o resto da rede segue.
                    for item in prep.plans.planned { notCreated.append(order(item.create, notes: [text])) }
                    addNote(text)
                }
            }
            // A incerta para tudo: nada mais sai agora (a retomada confere antes de enviar de novo).
            if stop { return .summary(summary()) }
            return await nextRound(next)
        }
    }

    /// O que saiu de uma rede. Verdadeiro: alguma ficou sem resposta certa, e o lote para aqui.
    private func absorbCreate(_ report: RenewCreateReport) -> Bool {
        // Pentest de 15/12/2026, A7: o livro que a ordem alcancou de fato (a nas duas sem a parte da 1inch diz "CoW", com a nota).
        for item in report.created {
            var line = order(item.create, detail: [books(item.reached), RenewAllTexts.validity(item.create)].compactMap { $0 }
                .joined(separator: " · "), notes: item.partialNote.map { [$0] } ?? [])
            line.orders = item.reached == .both ? 2 : 1
            created.append(line)
            if case .fresh = start, let old = item.create.replacesCoW ?? item.create.replacesOneInch, adopted.contains(old.lowercased()) {
                counts.adoptedRecreated += 1
            } else {
                counts.recreated += 1
            }
        }
        for item in report.refused { notCreated.append(order(item.create, notes: [item.reason])) }
        // A1: as que outra tela levou (ou cujo registro saiu) no meio: nada saiu daqui; a linha diz isso, e o "Tentar de novo"
        // nao as pega.
        for item in report.handled {
            notCreated.append(order(item.create, notes: [item.reason]))
            mine.remove(item.create.rowID.lowercased())
        }
        // Correcao H: a gemea sem antiga nunca volta pelo lote; a de um registro: a retomada confere antes de enviar de novo.
        for item in report.uncertain {
            notCreated.append(order(item, notes: [RenewBatchDriver.extraNotice(item, uncertain: true)
                ?? String(localized: "Sem resposta certa do livro. A retomada confere antes de enviar de novo.")]))
        }
        // Auditoria 2 de 17/12/2026, item 6: parado pela 1inch (429 alem da paciencia), a antiga nao tentada espera a 1inch (quem
        // chama a poe na fila com a marca dela) e nunca entra aqui; a sem antiga segue com o aviso dela.
        let limitedStop = report.waitReason != nil
        for item in report.notTried where !(limitedStop && (item.replacesCoW ?? item.replacesOneInch) != nil) {
            notCreated.append(order(item, notes: [RenewBatchDriver.extraNotice(item, uncertain: false)
                ?? String(localized: "O envio parou antes desta ordem. A retomada confere antes de enviar.")]))
        }
        // Pentest de 15/12/2026, N3: o app travou depois da assinatura: estas nao sairam. Auditoria 2 de 17/12/2026, item 5: a
        // trava conferida pelo motor logo antes do livro (`TradeRefusedForSure.sessionChanged`) chega aqui do mesmo jeito (o Kit
        // a le como `.locked`): nada saiu, e a linha diz que o app pergunta de novo, nunca uma recusa de vez.
        for item in report.locked { notCreated.append(order(item, notes: [RenewBatchDriver.lockedCreate])) }
        if !report.locked.isEmpty { addNote(RenewAllFlow.lockedNote) }
        // A incerta e a trava param tudo. O 429 alem da paciencia para so este envio: a fila segue sozinha (item 6).
        return !report.uncertain.isEmpty || !report.locked.isEmpty || (!report.notTried.isEmpty && !limitedStop)
    }

    /// "Tentar de novo": os registros que ficaram desta rodada (a presenca e conferida antes de cada envio).
    func retry() async -> RenewAllScreen {
        notCreated = []
        reviewExcluded = []
        cowStopUsed = false
        // Pentest de 15/12/2026, A13c: so os registros desta rodada (`mine`).
        let left = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: walletID ?? UUID())
            .filter { mine.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
        olds = [:]
        for record in left where chains.contains(record.chainID) {
            olds[record.chainID, default: []].append(record.replacement?.oldOrderID ?? "")
            if let old = record.replacement?.oldOrderID, oldOrders[old.lowercased()] == nil, let line = order(record) {
                oldOrders[old.lowercased()] = line
            }
        }
        take(olds.values.flatMap { $0 })
        return await confirmProofs()
    }

    // MARK: Andamento e resumo

    private func publish() {
        onScreen?(.progress(progressValue(cowPending: 0)))
    }

    private func progressValue(cowPending: Int) -> RenewAllProgress {
        let networks = chains.compactMap { chainID -> RenewAllProgress.Network? in
            guard let (text, done) = progressTexts[chainID] else { return nil }
            // Item 2: no envio, a rede que espera a 1inch diz por que.
            return RenewAllProgress.Network(id: chainID, name: Chain.all.first { $0.id == chainID }?.name ?? chainID, text: text, done: done,
                                            note: phase == .creating ? waitReasons[chainID]?.text : nil)
        }
        return RenewAllProgress(phase: phase, networks: networks, coins: coins, counts: counts, canClose: phase == .confirming,
                                cowPending: cowPending, notifies: notifies && notificationsAllowed != false, line: headline,
                                waitNote: phase == .creating ? nil : roundWait?.text)
    }

    func noteCancel(_ progress: RenewCancelProgress) {
        let text: String
        switch progress.stage {
        case .signing: text = String(localized: "Esperando a sua confirmação")
        case .saving: text = String(localized: "Gravando antes de enviar")
        case .sendingOneInch(let index, let total):
            text = String(localized: "Enviando o cancelamento à 1inch") + (total > 1 ? " · \(index)/\(total)" : "")
        case .waitingReceipt(let index, let total):
            text = String(localized: "Esperando o bloco da rede") + (total > 1 ? " · \(index)/\(total)" : "")
        case .sendingCoW: text = String(localized: "Enviando o cancelamento à CoW")
        case .done: text = String(localized: "Cancelamentos enviados")
        }
        progressTexts[progress.chainID] = (text, progress.stage == .done)
        if progress.stage == .done, cancelRows[progress.chainID] != nil {
            cancelDone.insert(progress.chainID)
            headline = Self.counter(String(localized: "Cancelando"), cancelDone.reduce(0) { $0 + (cancelRows[$1] ?? 0) },
                                    of: cancelRows.values.reduce(0, +))
        }
        if phase == .cancelling { publish() }
    }

    /// Auditoria 2 de 17/12/2026, item 3: `done` e a CONTAGEM de respondidas da rede (nao a posicao de uma ordem), e pode chegar
    /// fora de ordem (o trilho da CoW manda ate 4 ao mesmo tempo): a conta de cada rede so sobe (`RenewAllRound.noteCreated`).
    func noteCreate(_ chainID: String, done: Int, total: Int) {
        let count = round.noteCreated(chainID: chainID, done: done, total: total)
        progressTexts[chainID] = (String(localized: "Criando: \(count.done) de \(count.total)"), count.done >= count.total)
        let all = round.createdSoFar
        headline = Self.counter(String(localized: "Criando"), all.done, of: all.total)
        if phase == .creating { publish() }
    }

    /// Auditoria 2 de 17/12/2026, item 2: a rede espera a 1inch liberar as chamadas (`reason`) ou voltou a andar (nil). So a
    /// tela: as linhas seguem "enviando", e nada sai de novo sem a presenca lida.
    func noteWaiting(_ chainID: String, _ reason: RenewWaitReason?) {
        waitReasons[chainID] = reason
        if phase == .creating { publish() }
    }

    /// Passada final (item 4): "Tentar de novo" so com um registro desta rodada ainda pendente (as tiradas nao voltam).
    private var hasPendingOfRound: Bool {
        guard session.phase == .unlocked, let walletID else { return false }
        return LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: walletID)
            .contains { mine.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
    }

    private func summary() -> RenewAllSummary {
        let goneLines = gone.compactMap { old, reason in oldOrder(old, notes: [reason]) }
        let waiting = chains.flatMap { waitingOlds[$0] ?? [] }.compactMap { oldOrder($0, notes: [RenewAllTexts.stillWaiting]) }
        // L4: o motivo da rede (nao montou, nao gravou) em cada linha dela.
        let failed = chains.flatMap { chainID in
            (failedOrders[chainID] ?? []).map { line -> RenewAllOrder in
                var line = line
                if let reason = failedChains[chainID], !line.notes.contains(reason) { line.notes.append(reason) }
                return line
            }
        }
        // Auditoria 2 de 17/12/2026, item 6: as que a 1inch adiou esperam, com o motivo; nunca entre as nao criadas.
        let allOlds = chains.flatMap { olds[$0] ?? [] }
        let limited = round.waitingForOneInch(allOlds).compactMap { oldOrder($0, notes: []) }
        // M1 e N5: as nao criadas uma vez por linha; a antiga desta rodada que nenhuma lista mostra conta como nao criada.
        let (once, leftover) = RenewAllRound.tally(created: created, notCreated: notCreated + reviewExcluded + goneLines, waiting: waiting + limited,
                                                   elsewhere: failed, olds: allOlds,
                                                   line: { self.oldOrder($0, notes: [RenewAllTexts.notSent]) })
        let notCreatedAll = once + leftover
        return RenewAllSummary(created: created, notCreated: notCreatedAll, waiting: waiting,
                               skipped: skippedGroups + refusedGroups() + (failed.isEmpty ? [] : [RenewAllGroup(id: "redes", title: String(localized: "Redes que não montaram"), orders: failed)]),
                               counts: counts,
                               canRetry: (!notCreatedAll.isEmpty || !limited.isEmpty) && hasPendingOfRound, limited: limited)
    }

    // MARK: Textos

    /// L1: a idade da antiga cancelada, na linha e na marca.
    static func staleNote(_ days: Int) -> String {
        days == 1 ? String(localized: "Cancelada há 1 dia") : String(localized: "Cancelada há \(days) dias")
    }

    static func staleLabel(_ label: String, days: Int) -> String {
        days == 1 ? String(localized: "\(label) (cancelada há 1 dia)") : String(localized: "\(label) (cancelada há \(days) dias)")
    }

    static func label(_ create: RenewCreate) -> String {
        String(localized: "Vender \(Fmt.crypto(create.amountIn, decimals: create.sell.decimals, symbol: create.sell.symbol)) por \(create.buy.symbol)")
    }

    /// FIX 9a: o motivo de quem a leitura do contrato tirou (os textos do cartao da revisao de uma ordem so).
    static func reason(_ block: RenewContractScans.Block) -> String {
        switch block {
        case .refused: String(localized: "No teste da carteira, a venda deste token foi barrada. A troca não compra token que não se consegue vender.")
        case .notAccepted: String(localized: "Risco alto na leitura do contrato. Marque o aceite na leitura, acima, para incluir estas ordens.")
        case .unreadable: String(localized: "Não deu para ler o contrato agora. Toque em Ler de novo na leitura, acima. A ordem não foi cancelada.")
        }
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

    /// `chainIDs`: as redes do lote e as de todas as linhas pedidas; `rowAssets`: as moedas dessas linhas (item 1 da auditoria
    /// 2 de 17/12/2026: o condutor serve tambem a rodada montada de novo, sem ser trocado).
    private func makeDriver(wallet: WalletMeta, chainIDs: Set<String>, rowAssets: [Asset]) -> RenewBatchDriver {
        let session = session, auth = auth, walletID = wallet.id, portfolio = portfolio
        let silent = wallet.silentWallet
        var deps = RenewBatchDependencies(
            load: { await MainActor.run { session.metadata.limitRenewals ?? [] } },
            update: { [weak self] transform in
                try await MainActor.run {
                    try Self.update(transform, session: session)
                    self?.noteForLock()
                    self?.rememberRecordAssets()
                }
            },
            // M2: a assinatura so abre com o passo ainda valendo (a tela aberta, destravado, sem ter travado desde o toque).
            sign: { [weak self] plan in
                guard await MainActor.run(body: { self?.mayExecute ?? false }) else { return .cancelled }
                return await Self.sign(plan, session: session, auth: auth, stillValid: { self?.mayExecute ?? false })
            },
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
                    // Auditoria de 17/12/2026, L8 (a mesma busca): a conta da carteira do lote, e nao a da aberta agora. Com outra
                    // aberta no meio do lote, a poda lia o endereco dela sob o id desta, e a fila voltava vazia (o nonce repetido).
                    guard let chain = Chain.all.first(where: { $0.id == chainID }),
                          let account = session.metadata.wallets.first(where: { $0.id == walletID })?.account(chain) else { return nil }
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
        // 16/12/2026: os planos de todas as redes numa confirmacao so (uma passphrase, um rosto ou PIN, a chave aberta uma vez).
        // M2: a mesma recusa dentro da assinatura; L1: o motivo do Face ID ou PIN com o total de ordens e de redes.
        deps.signAll = { [weak self] plans in
            guard let reason = await MainActor.run(body: { () -> String?? in
                guard let self, self.mayExecute else { return nil }
                return .some(self.batchReason(plans))
            }) else { return .cancelled }
            return await Self.signAll(plans, session: session, auth: auth, reason: reason, stillValid: { self?.mayExecute ?? false })
        }
        deps.cancelProgress = { [weak self] progress in await MainActor.run { self?.noteCancel(progress) } }
        deps.createProgress = { [weak self] chainID, done, total in await MainActor.run { self?.noteCreate(chainID, done: done, total: total) } }
        // Auditoria 2 de 17/12/2026, item 2: a rede esperando a 1inch (429) ou de volta (nil). Item 4: como o andamento, pode vir de
        // varias ordens da mesma rede ao mesmo tempo; cada chamada muda o estado da tela so no ator principal, numa vez.
        deps.waiting = { [weak self] chainID, reason in await MainActor.run { self?.noteWaiting(chainID, reason) } }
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
        let creates = plan?.networks.flatMap(\.creates) ?? []
        let networks: [any RenewBatchNetwork] = chainIDs.sorted().compactMap { chainID -> (any RenewBatchNetwork)? in
            guard let chain = Chain.all.first(where: { $0.id == chainID }), let engine = TradeEngines.engine(for: chain),
                  let account = wallet.account(chain) else { return nil }
            let assets = Dictionary((creates.flatMap { [$0.sell, $0.buy] } + rowAssets).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let resolver: [String: Asset] = assets.merging(
                (session.metadata.limitRenewals ?? []).filter { $0.chainID == chainID }.flatMap { [$0.sellAssetID, $0.buyAssetID] }
                    .reduce(into: [String: Asset]()) { map, id in if let found = asset(id, chain: chain) { map[id] = found } },
                uniquingKeysWith: { first, _ in first })
            return EngineRenewBatchNetwork(
                engine: engine, chain: chain, account: account,
                // Lidos da sessao a cada pedido (revisao de seguranca, 14/12/2026): o segundo bloco precisa do que o primeiro gravou.
                oneInchRecords: { await MainActor.run { DualLimitTwinStore.oneInchRecords(wallet: walletID, chain: chain, session: session) } },
                twins: { await MainActor.run { DualLimitTwinStore.twins(wallet: walletID, chain: chain, session: session) } },
                status: { id in await SendEngines.engine(for: chain)?.status(id, chain: chain) },
                // Pentest de 15/12/2026, A11: o saldo da moeda da rede lido a cada pedido.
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
                        // Pentest de 15/12/2026, N5: a remocao recusada (travado) vai para o proximo destravar.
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
        renewNetworks = Dictionary(networks.map { ($0.chain.id, $0) }, uniquingKeysWith: { first, _ in first })
        return RenewBatchDriver(walletID: walletID, deps: deps, networks: networks)
    }

    /// A gravacao da lista de registros numa vez so: aplicada e gravada, ou nada muda (nem na memoria). Pedido de 16/12/2026:
    /// as trocas que o condutor tira sem criar a nova, com o motivo (`RenewDropNotes.current`, lido aqui, na tarefa do
    /// condutor: `MainActor.run` nao abre outra tarefa), viram o aviso persistente da lista de ordens no MESMO `persist`. So as
    /// antigas que esta gravacao de fato tirou (`DroppedReplacement.noting`).
    static func update(_ transform: ([LimitRenewal]) -> [LimitRenewal], session: AppSession, notes: [String: String] = RenewDropNotes.current,
                       now: Date = Date()) throws {
        guard session.phase == .unlocked else { throw SendEngineError.message(LimitReplacements.notSaved) }
        let before = session.metadata.limitRenewals
        let droppedBefore = session.metadata.droppedReplacements
        let after = transform(before ?? [])
        session.metadata.limitRenewals = after
        session.metadata.droppedReplacements = DroppedReplacement.noting(removedFrom: before ?? [], to: after, notes: notes, at: now,
                                                                         in: droppedBefore)
        do { try session.persist() } catch {
            session.metadata.limitRenewals = before
            session.metadata.droppedReplacements = droppedBefore
            throw error
        }
        // L7: o condutor tirou a ultima troca em curso: o aviso "Falta criar a ordem nova" nao tem mais o que lembrar.
        if !LimitReplacements.pendingAny(before ?? []).isEmpty, LimitReplacements.pendingAny(after).isEmpty {
            LimitRenewalCenter.cancelEditReminder()
        }
    }

    /// As travas de antes de assinar um plano (as do fluxo de uma ordem): a transacao anterior desta conta que a rede ainda nao
    /// mostra (pentest de 15/12/2026, A11), e o auto-teste do assinador. nil: pode assinar.
    private static func blocked(_ plan: SigningPlan, session: AppSession) async -> String? {
        if let wallet = session.selectedWallet, wallet.id == plan.walletID, let account = wallet.account(plan.chain),
           let reason = NonceQueue.blockedReason(session, wallet: wallet.id, chain: plan.chain, address: account.address, asset: nil,
                                                 usesNonce: plan.transactions.contains { $0 is EVMTransaction }) {
            return reason
        }
        guard (try? await Offload.run({ SigningSelfTest.passed(for: plan) })) == true else {
            return SigningSelfTest.Failure().errorDescription ?? ""
        }
        return nil
    }

    private static func prompt(_ kind: PlanReview.Kind) -> ((WalletMeta) -> String)? {
        kind == .cancelOrder
            ? { String(localized: "Para cancelar as ordens de \($0.name), digite a passphrase. Depois vem o \(KeyServices.biometryName) ou o PIN, como sempre.") }
            : nil
    }

    private static func failureText(_ error: any Error) -> String {
        (error as? Signer.Failure) == .passphraseMismatch ? PassphraseGate.mismatchMessage
            : AuthCoordinator.refusalMessage(error) ?? (error as? LocalizedError)?.errorDescription ?? ""
    }

    /// L1: o motivo do Face ID ou PIN de varias redes: o total de ordens e de redes (um plano: o titulo dele). nil: o titulo.
    private func batchReason(_ plans: [SigningPlan]) -> String? {
        guard plans.count > 1, let first = plans.first else { return nil }
        let orders = max(signingOrders, plans.count)
        // Em linhas, como o resto da tela, sem esconder as que vao aos dois livros (duas ordens cada).
        if signingBoth > 0 {
            return first.review.kind == .cancelOrder
                ? String(localized: "Cancelar \(orders) ordens (\(signingBoth) nos dois livros) em \(plans.count) redes")
                : String(localized: "Criar \(orders) ordens novas (\(signingBoth) nos dois livros) em \(plans.count) redes")
        }
        return first.review.kind == .cancelOrder
            ? String(localized: "Cancelar \(orders) ordens em \(plans.count) redes")
            : String(localized: "Criar \(orders) ordens novas em \(plans.count) redes")
    }

    /// A confirmacao do dono (PIN, biometria, e a passphrase quando a carteira tem): uma por plano junto.
    private static func sign(_ plan: SigningPlan, session: AppSession, auth: AuthCoordinator,
                             stillValid: @MainActor () -> Bool) async -> RenewSignResult {
        if let reason = await blocked(plan, session: session) { return .failed(reason) }
        // M2 (re-auditoria): de novo logo antes de a porta abrir (o auto-teste do assinador leva tempo).
        guard stillValid() else { return .cancelled }
        switch await PassphraseGate.shared.sign(plan, session: session, auth: auth, reason: plan.review.title, prompt: prompt(plan.review.kind)) {
        case .signed(let signed): return .signed(signed)
        case .cancelled: return .cancelled
        case .waiting(let text): return .failed(text)
        case .failed(let error): return .failed(failureText(error))
        }
    }

    /// Os planos de todas as redes numa confirmacao so (`PassphraseGate.signAll`). Uma trava de qualquer rede para tudo, com o
    /// motivo: nada e assinado.
    private static func signAll(_ plans: [SigningPlan], session: AppSession, auth: AuthCoordinator, reason: String? = nil,
                                stillValid: @MainActor () -> Bool) async -> RenewSignAllResult {
        guard let first = plans.first else { return .signed([:]) }
        // L1: uma confirmacao so assina planos do mesmo tipo (todos cancelamentos, ou todos ordens novas).
        guard plans.allSatisfy({ $0.review.kind == first.review.kind }) else { return .failed(RenewAllTexts.changed) }
        for plan in plans { if let reason = await blocked(plan, session: session) { return .failed(reason) } }
        // M2 (re-auditoria): de novo logo antes de a porta abrir (o auto-teste do assinador leva tempo).
        guard stillValid() else { return .cancelled }
        switch await PassphraseGate.shared.signAll(plans, session: session, auth: auth, reason: reason ?? first.review.title,
                                                   prompt: prompt(first.review.kind)) {
        case .signed(let map): return .signed(map)
        case .cancelled: return .cancelled
        case .waiting(let text): return .failed(text)
        case .failed(let error): return .failed(failureText(error))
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
                // L7: travado, a lista nao esta na memoria (vazia nao quer dizer sem troca): o aviso fica.
                if session.phase == .unlocked, LimitReplacements.pendingAny(session.metadata.limitRenewals ?? []).isEmpty {
                    LimitRenewalCenter.cancelEditReminder()
                }
            }
            // A gemea nova: o registro dela entra, e o da gemea antiga do mesmo par sai (a nova substitui a antiga cancelada).
            // Pentest de 15/12/2026, N8: so destravada (ou no proximo destravar), e so com a carteira ainda la.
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
