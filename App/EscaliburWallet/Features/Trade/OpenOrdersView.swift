import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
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

    /// A ultima leitura de cada carteira (14/12/2026): antes era uma lista so, vazia ate a primeira leitura e, depois de
    /// trocar de carteira, com as ordens da outra; o "livre" da troca mostrava o saldo inteiro com tudo em ordens. A fria e a
    /// de sessao entram pelo id delas, so na memoria.
    private var byWallet: [UUID: [OpenOrder]] = [:]
    /// As carteiras com uma leitura em curso (a da secao, ou `readIfNeeded`): a outra nao sai ao mesmo tempo.
    private var reading: Set<UUID> = []
    /// Cancelamento enviado e ainda listado pela CoW: id da ordem e quando foi enviado.
    private(set) var cancelling: [String: Date] = [:]

    /// A transacao do cancelamento na cadeia de cada ordem marcada, a rede dela e a carteira que a enviou: a lista confere o
    /// resultado (terceira passada da auditoria de 03/11/2026). Auditoria de 18/12/2026, F4: so a lista da carteira que enviou
    /// pergunta por ela (`settleCancellations(wallet:)`), como o Android (`Ordens.conferirCancelamentos`). So na memoria: nada
    /// daqui vai ao disco, e nao ha entrada sem carteira de um build anterior.
    private(set) var cancelTransactions: [String: (transaction: String, chain: Chain, wallet: UUID)] = [:]

    /// Pentest de 15/12/2026, D4: a hora da ultima leitura de cada carteira (a que terminou, mesmo com rede faltando), as
    /// redes cuja leitura falhou nela e desde quando falham seguidas. `epoch` muda a cada `forget`: a leitura em curso que
    /// comecou antes nao grava nada depois.
    private var readAt: [UUID: Date] = [:]
    private var unreadSince: [UUID: [String: Date]] = [:]
    /// Pentest de 15/12/2026, L7: as redes em que a lista da 1inch desta carteira ja respondeu alguma vez nesta sessao.
    private var oneInchListed: [UUID: Set<String>] = [:]
    private(set) var epoch = 0
    /// A leitura fica velha depois disto: `readIfNeeded` le de novo (a ponte, a edicao, a troca sem a secao na tela).
    static let rereadAfter: TimeInterval = 120
    /// Uma rede sem resposta: a nova tentativa sai depois disto.
    static let retryUnreadAfter: TimeInterval = 5
    /// Quanto tempo de falhas seguidas na rede da venda segura o botao e o indicador; depois, o botao liga com a nota de que
    /// as ordens abertas nao foram lidas (nunca prende o dono para sempre).
    static let unreadGrace: TimeInterval = 20

    /// As ordens abertas da carteira na ultima leitura; vazia antes da primeira (`loaded(for:)` diz se ja houve).
    func orders(for wallet: UUID?) -> [OpenOrder] {
        wallet.flatMap { byWallet[$0] } ?? []
    }

    /// A primeira leitura das ordens desta carteira ja terminou (mesmo a que falhou de todo): ate la, o "livre" ainda nao
    /// desconta as ordens abertas, e a troca e a ponte nao seguem.
    func loaded(for wallet: UUID?) -> Bool {
        wallet.map { byWallet[$0] != nil } ?? true
    }

    /// O "livre" desta rede ainda pode estar errado (pentest de 15/12/2026, D4): a primeira leitura nao terminou, ou a ultima
    /// leitura desta rede falhou e as falhas comecaram ha menos de `unreadGrace`. Ali o botao espera e a linha do saldo gira,
    /// em vez de tratar o preso como zero.
    func ordersPending(for wallet: UUID?, chainID: String?, now: Date = Date()) -> Bool {
        guard let wallet else { return false }
        guard loaded(for: wallet) else { return true }
        guard let chainID, let since = unreadSince[wallet]?[chainID] else { return false }
        return now.timeIntervalSince(since) < Self.unreadGrace
    }

    /// A leitura das ordens desta rede falha ha `unreadGrace` ou mais: o botao ja liga, e a tela diz que as ordens abertas
    /// nao foram lidas (o "livre" pode nao descontar todas).
    func ordersUnread(for wallet: UUID?, chainID: String?, now: Date = Date()) -> Bool {
        guard let wallet, let chainID, loaded(for: wallet), let since = unreadSince[wallet]?[chainID] else { return false }
        return now.timeIntervalSince(since) >= Self.unreadGrace
    }

    /// L7: a lista da 1inch desta rede nunca respondeu nesta sessao (a falha dela na primeira leitura deixa de fora as ordens
    /// da 1inch assinadas fora deste aparelho: o "livre" nao as desconta). `answered`: as redes em que ela respondeu agora.
    func oneInchNeverListed(_ wallet: UUID, chainID: String, answered: Set<String> = []) -> Bool {
        !(oneInchListed[wallet] ?? []).contains(chainID) && !answered.contains(chainID)
    }

    func noteOneInchListed(_ wallet: UUID, chains: Set<String>, epoch: Int? = nil) {
        if let epoch, epoch != self.epoch { return }
        oneInchListed[wallet, default: []].formUnion(chains)
    }

    /// `unread`: as redes cuja leitura falhou nesta (nelas a lista ficou com a ultima conhecida). `epoch`: a leitura que
    /// comecou antes de um `forget` nao grava (pentest de 15/12/2026, D4).
    func update(_ orders: [OpenOrder], wallet: UUID, unread: Set<String> = [], epoch: Int? = nil, now: Date = Date()) {
        if let epoch, epoch != self.epoch { return }
        byWallet[wallet] = orders
        noteRead(wallet, unread: unread, now: now)
        // As marcas das ordens que ainda estao em alguma lista: a de outra carteira nao perde a dela.
        let ids = Set(byWallet.values.flatMap { $0.map(\.id) })
        cancelling = cancelling.filter { ids.contains($0.key) }
        cancelTransactions = cancelTransactions.filter { ids.contains($0.key) }
    }

    /// A leitura que falhou de todo tambem conta como lida (nunca prende o dono): fica a ultima lista conhecida, ou nenhuma.
    /// `unread`: as redes que ela tentou (todas falharam), para o botao esperar ate `unreadGrace`.
    func markRead(_ wallet: UUID, unread: Set<String> = [], epoch: Int? = nil, now: Date = Date()) {
        if let epoch, epoch != self.epoch { return }
        if byWallet[wallet] == nil { byWallet[wallet] = [] }
        noteRead(wallet, unread: unread, now: now)
    }

    private func noteRead(_ wallet: UUID, unread: Set<String>, now: Date) {
        readAt[wallet] = now
        let before = unreadSince[wallet] ?? [:]
        unreadSince[wallet] = Dictionary(uniqueKeysWithValues: unread.map { ($0, before[$0] ?? now) })
    }

    /// A lista desta carteira terminou uma leitura em `date` ou depois, e a rede `chainID` respondeu nela (M2, 19/12/2026).
    func readSince(_ wallet: UUID, _ date: Date, chainID: String) -> Bool {
        guard let at = readAt[wallet], at >= date else { return false }
        return unreadSince[wallet]?[chainID] == nil
    }

    /// `readIfNeeded` le: sem leitura, com a leitura velha (`rereadAfter`), ou com uma rede sem resposta (a cada
    /// `retryUnreadAfter`).
    func readDue(_ wallet: UUID, now: Date = Date()) -> Bool {
        guard loaded(for: wallet), let at = readAt[wallet] else { return true }
        let age = now.timeIntervalSince(at)
        if age >= Self.rereadAfter || age < 0 { return true }
        return !(unreadSince[wallet] ?? [:]).isEmpty && age >= Self.retryUnreadAfter
    }

    /// Esquece as ordens lidas de uma carteira (pentest de 15/12/2026, D4): ao travar, ao apagar tudo e ao remover a carteira
    /// (`AppSession.forgetMemory`), nada da fria ou da de passphrase fica na memoria depois de o app travar. A leitura em
    /// curso nao grava mais (`epoch`).
    func forget(wallet: UUID) {
        epoch &+= 1
        let ids = Set((byWallet[wallet] ?? []).map(\.id))
        byWallet[wallet] = nil
        readAt[wallet] = nil
        unreadSince[wallet] = nil
        oneInchListed[wallet] = nil
        reading.remove(wallet)
        oneInchDiscovered = oneInchDiscovered.filter { !$0.hasPrefix(wallet.uuidString + "|") }
        let left = Set(byWallet.values.flatMap { $0.map(\.id) })
        cancelling = cancelling.filter { !ids.contains($0.key) || left.contains($0.key) }
        cancelTransactions = cancelTransactions.filter { !ids.contains($0.key) || left.contains($0.key) }
    }

    /// O mesmo, de todas as carteiras.
    func forgetAll() {
        epoch &+= 1
        byWallet = [:]
        readAt = [:]
        unreadSince = [:]
        oneInchListed = [:]
        reading = []
        oneInchDiscovered = []
        cancelling = [:]
        cancelTransactions = [:]
        signedCheckedAt = nil
    }

    func beginReading(_ wallet: UUID) { reading.insert(wallet) }

    func endReading(_ wallet: UUID) { reading.remove(wallet) }

    /// As redes com ordem limite em que a carteira tem conta, ligadas em Ajustes (as da secao de Ordens abertas).
    static func limitChains(_ wallet: WalletMeta?, session: AppSession) -> [Chain] {
        let disabled = session.metadata.settings.disabledChainIDs
        return TradeEngines.chains.filter { chain in
            !disabled.contains(chain.id) && wallet?.account(chain) != nil && TradeEngines.engine(for: chain)?.supportsLimitOrders == true
        }
    }

    /// Onde a secao de Ordens abertas nao esta na tela (a ponte, a edicao de uma ordem): a primeira leitura da carteira sai
    /// daqui, pela mesma leitura do `read`, para o "livre" descontar as ordens (14/12/2026). Com uma leitura ja feita, nada
    /// sai; com a da secao em curso, espera por ela, e le so se ela parou sem terminar (a secao saiu da tela no meio). A
    /// secao que terminar antes fica no lugar.
    ///
    /// Pentest de 15/12/2026, D4: le de novo com a leitura velha (`rereadAfter`) e, enquanto uma rede nao responde, a cada
    /// `retryUnreadAfter` (`readDue`); depois de travar, `forget` ja zerou tudo. A rede que nao respondeu fica com a ultima
    /// lista conhecida dela, como na secao. A leitura da secao que terminar no meio fica no lugar.
    ///
    /// `force` (auditoria de 19/12/2026, M2): le mesmo com uma leitura recente. A conferencia da ordem igual da revisao da ordem
    /// limite so vale com uma lista lida depois do ultimo envio (`readSince`), como o Android.
    func readIfNeeded(wallet: WalletMeta, session: AppSession, force: Bool = false) async {
        #if DEBUG
        if DemoOpenOrders.holdsReading { return }
        #endif
        while reading.contains(wallet.id) {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
        }
        guard force || readDue(wallet.id) else { return }
        let started = Date()
        let epoch = self.epoch
        reading.insert(wallet.id)
        defer { reading.remove(wallet.id) }
        let chains = Self.limitChains(wallet, session: session)
        // De ou para uma silenciosa, o primeiro pedido espera o intervalo da troca (`WalletSwitchGap`); outra carteira escolhida
        // no meio, nada sai.
        guard let pass = await WalletSwitchGap.shared.clear(for: wallet, stillWanted: {
            session.phase == .unlocked && session.selectedWallet?.id == wallet.id && epoch == self.epoch
        }) else { return }
        defer { WalletSwitchGap.shared.ended(pass) }
        let checked = await readChecked(wallet: wallet, chains: chains, session: session)
        guard !Task.isCancelled, epoch == self.epoch, session.phase == .unlocked else { return }
        // A secao (ou outra leitura) terminou depois que esta comecou: a dela fica.
        if let at = readAt[wallet.id], at > started { return }
        let ids = Set(checked.orders.map { $0.id.lowercased() })
        let kept = orders(for: wallet.id).filter { checked.unread.contains($0.chain.id) && !ids.contains($0.id.lowercased()) }
        let marked = await SignedOrders.markingRefused(OpenOrder.newestFirst(checked.orders + kept))
        guard !Task.isCancelled, epoch == self.epoch, session.phase == .unlocked else { return }
        if let at = readAt[wallet.id], at > started { return }
        update(marked, wallet: wallet.id, unread: checked.unread, epoch: epoch)
    }

    /// Marcar de novo sem a transacao (a tela que abriu a revisao) nao apaga a que ja estava. A transacao so fica com a rede e
    /// a carteira que a enviou (F4): sem a carteira, nada e acompanhado (nunca perguntado de dentro de outra carteira).
    func markCancelling(_ id: String, transaction: String? = nil, chain: Chain? = nil, wallet: UUID? = nil) {
        cancelling[id] = .now
        if let transaction, let chain, let wallet { cancelTransactions[id] = (transaction, chain, wallet) }
    }

    /// O cancelamento falhou na rede: a ordem continua viva e volta a aparecer.
    func unmarkCancelling(_ id: String) {
        cancelling[id] = nil
        cancelTransactions[id] = nil
    }

    /// Le o resultado dos cancelamentos na cadeia ainda marcados: o que falhou desmarca (a ordem volta, com
    /// os avisos de executada e de vencimento, que so saem com o cancelamento confirmado); o confirmado
    /// tira os avisos. Antes, todo cancelamento escondia a ordem e tirava os avisos ja no envio.
    ///
    /// F4 (18/12/2026): so as transacoes que `wallet` enviou, e so enquanto ela segue a aberta (`stillCurrent`): antes toda
    /// entrada era perguntada de dentro da carteira aberta, e a de uma carteira com passphrase ou fria saia pela lista de outra.
    func settleCancellations(wallet: UUID, stillCurrent: () -> Bool = { true }) async {
        for (id, sent) in cancelTransactions where sent.wallet == wallet {
            guard stillCurrent() else { return }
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

    /// As ordens abertas de uma carteira nas redes pedidas, lidas agora e so para conferir (os trocados da fria, no
    /// `Portfolio`): nada e gravado, e a lista desta tela nao muda. A rede que nao responde fica com o que a tela de ordens
    /// leu por ultimo. As guardadas (`SignedOrders`) entram junto.
    func read(wallet: WalletMeta, chains: [Chain], session: AppSession) async -> [OpenOrder] {
        let read = await readChecked(wallet: wallet, chains: chains, session: session)
        let ids = Set(read.orders.map { $0.id.lowercased() })
        return read.orders + orders(for: wallet.id).filter { read.unread.contains($0.chain.id) && !ids.contains($0.id.lowercased()) }
    }

    /// A mesma leitura, sem a lista desta tela no lugar da rede que nao respondeu (A2, caca de bugs de 09/12/2026): a lista
    /// desta tela nao era separada por carteira ate 14/12/2026. `unread`: os ids das redes cuja leitura falhou; nelas, so as
    /// guardadas.
    private func readChecked(wallet: WalletMeta, chains: [Chain], session: AppSession) async -> (orders: [OpenOrder], unread: Set<String>) {
        let results = await withTaskGroup(of: (Chain, OpenOrdersRead?).self) { group in
            for chain in chains {
                guard let engine = TradeEngines.engine(for: chain), engine.supportsLimitOrders, let account = wallet.account(chain) else { continue }
                let oneInch = wallet.usesOneInch(on: chain)
                let twins = DualLimitTwinStore.twins(wallet: wallet.id, chain: chain, session: session)
                let records = DualLimitTwinStore.oneInchRecords(wallet: wallet.id, chain: chain, session: session)
                group.addTask {
                    (chain, try? await engine.openOrders(account: account, includeOneInch: oneInch, twins: twins, oneInchRecords: records))
                }
            }
            var out: [(Chain, OpenOrdersRead?)] = []
            for await result in group { out.append(result) }
            return out
        }
        var found = [OpenOrder]()
        var unread = Set<String>()
        let kept = orders(for: wallet.id)
        for (chain, read) in results {
            guard let read else { unread.insert(chain.id); continue }
            found += read.orders
            // Auditoria 3 de 17/12/2026 (M-B): a lista da 1inch que nao veio inteira (`OneInchOwnerListIncomplete`) ou nao veio
            // nunca vale como a lista toda: as da 1inch que a lista desta carteira tinha e nao vieram agora ficam, menos as que a
            // rede deu por encerradas (o mesmo da tela de ordens).
            if read.oneInchListFailed {
                let present = Set(read.orders.map { $0.id.lowercased() })
                let closed = Set(read.oneInchClosed.map { $0.lowercased() })
                found += kept.filter { order in
                    order.chain.id == chain.id && order.venue == .oneInch && !present.contains(order.id.lowercased())
                        && !closed.contains(order.id.lowercased())
                }
            }
        }
        return (SignedOrders.merged(found, records: session.metadata.signedOrders, wallet: wallet.id), unread)
    }

    /// O que ainda falta vender nas ordens abertas que vendem este ativo (as com
    /// cancelamento enviado contam ate a rede confirmar: ate la elas ainda executam).
    /// As da carteira pedida (14/12/2026): a lista de outra carteira nao conta.
    func lockedSell(_ asset: Asset, wallet: UUID?) -> BigUInt {
        // A guardada que o livro recusou de vez nao conta (`SignedOrders.locked`, o mesmo do Android).
        SignedOrders.locked(orders(for: wallet), assetID: asset.id, chainID: asset.chainID)
    }
}

struct OpenOrdersSection: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    @Environment(ToastCenter.self) private var toasts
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
    /// A carteira da lista em `load` (pentest de 15/12/2026, D5): logo depois de trocar de carteira, a lista ainda e da outra
    /// e nao serve de `before` nem de reserva.
    @State private var loadedWallet: UUID?
    /// As que sairam da lista nesta visita, com o andamento final.
    @State private var finished: [FinishedOrder] = []

    struct FinishedOrder: Identifiable {
        let order: OpenOrder
        let progress: OrderProgress
        var id: String { order.id }
    }

    static let pollInterval: Duration = .seconds(6)
    /// A linha a cancelar: uma ordem, ou as gemeas de uma ordem nas duas (o popup pergunta quais).
    @State private var choosing: OpenOrderRow?
    @State private var reviewing: TradeReviewFlow.Item?
    /// A folha com os detalhes da linha tocada (pedido do dono, 17/10/2026).
    @State private var detail: OpenOrderRow?
    /// "Criar também na CoW" da ordem so da 1inch (pedido do dono, 14/12/2026): o que a CoW disse do par, na consulta desta
    /// abertura da folha. nil enquanto pergunta e quando a CoW nao respondeu: sem resposta, sem botao.
    @State private var twinCoWSupport: (orderID: String, support: LimitOrderPairSupport)?
    @Environment(Router.self) private var router
    /// Redes que nao responderam na ultima leitura (as outras continuam na lista).
    @State private var unread: [Chain] = []
    /// Auditoria de 17/12/2026, M3: as redes que a ultima leitura da lista leu de verdade (a rede desligada em Ajustes nao e lida,
    /// e a antiga dela nao conta como fora do livro).
    @State private var readChainIDs: Set<String> = []
    /// M3: as tiradas (pela antiga) cuja faixa da 1inch as duas fontes dizem que nao esta aberta. A lista da 1inch sozinha nao
    /// diz que a antiga da 1inch acabou.
    @State private var oneInchSlotsClosed: Set<String> = []
    /// A lista da 1inch nao respondeu na ultima leitura: as ordens dela assinadas fora deste aparelho podem faltar.
    @State private var oneInchUnread = false
    /// "Renovar todas": a pergunta de onde, e as revisoes que faltam, uma por ordem (nas gemeas, o cancelamento da 1inch
    /// e depois a renovacao da CoW). Cancelar as duas usa a mesma fila.
    @State private var askingRenewAll = false
    /// "Renovar todas" em lote na carteira quente (pedido do dono, 14/12/2026): a tela do lote (`RenewAllFlow`). A fria segue
    /// a fila de revisoes de sempre (`startQueue`).
    @State private var renewingAll: RenewAllFlow.Start?
    @State private var renewQueue: [TradeReviewFlow.Item] = []
    /// A espera da fase B do "Renovar todas" (B4, revisao final de 08/12/2026): para quando a lista de ordens sai da tela.
    @State private var renewalWait: Task<Void, Never>?

    /// As redes com ordem limite em que a carteira tem conta, ligadas em Ajustes.
    private var chains: [Chain] { OpenOrdersBook.limitChains(session.selectedWallet, session: session) }

    /// Cancelar e refazer assinam: a carteira com chave, ou a Escalibur Cold (a ordem da CoW na EVM, a oferta do XRP Ledger e
    /// da Stellar).
    private var canSign: Bool { session.selectedWallet?.signs ?? false }

    /// L7: a lista desta carteira ja foi lida e esta na tela.
    private var listShown: Bool {
        guard case .loaded = load else { return false }
        return loadedWallet != nil && loadedWallet == session.selectedWallet?.id
    }

    private var hasRows: Bool {
        if case .loaded(let orders) = load, !shown(orders).isEmpty { return true }
        return !finished.isEmpty
    }

    /// As ordens que aparecem: a com cancelamento enviado sai da lista na hora (pedido do
    /// dono, 14/10/2026), mas continua contando no que esta preso (`OpenOrdersBook`) ate a
    /// CoW parar de lista-la.
    /// Quantas ordens abertas a lista tem agora (sem as com cancelamento enviado). Sem
    /// nenhuma, o titulo fica sem o "(0)".
    /// As gemeas de uma ordem nas duas contam uma vez: e uma linha so.
    private var count: Int? {
        if case .loaded(let orders) = load, !shown(orders).isEmpty { return rows(orders).count }
        return nil
    }

    private func shown(_ orders: [OpenOrder]) -> [OpenOrder] {
        orders.filter { !OpenOrdersBook.shared.isCancelling($0.id) }
    }

    /// As linhas da lista: as gemeas de uma ordem nas duas numa linha so (pedido do dono, 02/12/2026). Onde cada uma esta
    /// (CoW, 1inch) fica na folha da ordem, em "Onde", e nao mais em etiquetas na linha (pedido do dono, 13/12/2026).
    private func rows(_ orders: [OpenOrder]) -> [OpenOrderRow] {
        OpenOrderRow.rows(shown(orders))
    }

    private func cancelItem(_ order: OpenOrder) -> TradeReviewFlow.Item? {
        Self.safest(order.cancellations).map { TradeReviewFlow.Item(kind: .cancel(order, $0), chain: order.chain, fiat: nil) }
    }

    /// Uma revisao por ordem, uma depois da outra (a mesma fila do "Renovar todas").
    private func startQueue(_ items: [TradeReviewFlow.Item]) {
        var items = items
        guard !items.isEmpty else { return }
        reviewing = items.removeFirst()
        renewQueue = items
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            replacementsCard
            if !hidesWhenEmpty || hasRows {
                // Com quantas estao abertas, entre parenteses (pedido do dono, 18/10/2026).
                HStack(alignment: .firstTextBaseline) {
                    Text(count.map { String(localized: "Ordens abertas (\($0))") } ?? String(localized: "Ordens abertas"))
                        .typeStyle(.heading).foregroundStyle(Palette.ink)
                    Spacer(minLength: Space.sm)
                    if canSign, !renewable.isEmpty {
                        Button {
                            // Auditoria 3 de 17/12/2026 (M-B): nunca da lista pela metade. A rede sem resposta (a lista da CoW que
                            // nao veio inteira, `CoWOwnerListIncomplete`) ou a lista da 1inch incompleta: o motivo, e nada comeca.
                            if let partial = renewPartialReason { toasts.show(partial, kind: .failure) } else { askingRenewAll = true }
                        } label: {
                            Text("Renovar todas").typeStyle(.action).foregroundStyle(Palette.ink)
                        }
                        .accessibilityIdentifier("ordens-renovar-todas")
                    }
                }
                content
            }
        }
        // A lista saiu da tela: a espera do "Renovar todas" para. A abertura seguinte retoma pela pergunta.
        .onDisappear { renewalWait?.cancel() }
        .task(id: "\(session.selectedWallet?.id.uuidString ?? "")-\(refresh)") {
            // O cartao das trocas em curso: conferidas ja, e a cada 20 s enquanto alguma espera.
            LimitRenewalCenter.shared.watchReplacements(session: session)
            // Bug hunt L7 (17/12/2026): a lista ja lida desta carteira rele no lugar (uma revisao concluida sobe `refresh`); o
            // "Lendo as ordens na rede" so na primeira leitura ou depois de trocar de carteira.
            await reload(initial: !listShown)
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard !Task.isCancelled else { return }
                await reload(initial: false)
            }
        }
        // O cancelamento pergunta num popup, no meio da tela (pedido do dono, 17/10/2026).
        .whiteAlert("Cancelar esta ordem?", isPresented: Binding(get: { choosing != nil }, set: { if !$0 { choosing = nil } }),
               presenting: choosing) { row in
            switch row {
            case .single(let order):
                if let item = cancelItem(order) {
                    Button("Cancelar a ordem", role: .destructive) { startQueue([item]) }
                }
            case .pair(let cow, let oneInch):
                // As duas: a da 1inch primeiro, depois a da CoW. Uma revisao para cada, cada uma com a taxa da rede.
                Button(DualLimitTexts.cancelBoth, role: .destructive) { startQueue([cancelItem(oneInch), cancelItem(cow)].compactMap { $0 }) }
                Button(DualLimitTexts.cancelOnlyCoW) { startQueue([cancelItem(cow)].compactMap { $0 }) }
                Button(DualLimitTexts.cancelOnlyOneInch) { startQueue([cancelItem(oneInch)].compactMap { $0 }) }
            }
            Button("Manter a ordem", role: .cancel) {}
        } message: { row in
            // As gemeas: duas revisoes, a da 1inch so na rede e com taxa (o mesmo texto do Android).
            Text(row.orders.count > 1 ? DualLimitTexts.cancelPairExplanation : Self.explanation(Self.safest(row.lead.cancellations)))
        }
        .fullScreenCover(item: $renewingAll) { start in
            RenewAllFlow(start: start) {
                renewingAll = nil
                Task { await reload(initial: false) }
            }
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
                // Fase A acabou (a ultima revisao de cancelamento): UMA espera para todas, e a fase B pela pergunta.
                if item.renewPhaseA, renewQueue.isEmpty {
                    renewalWait?.cancel()
                    renewalWait = Task { await waitRenewals(chain: item.chain) }
                }
            }
        }
        // Onde renovar: um popup no meio da tela, como o do cancelamento (pedido do dono, 02/12/2026).
        .whiteAlert("Renovar todas as ordens", isPresented: $askingRenewAll) {
            if renewVenues {
                Button(DualLimitTexts.onlyCoW) { startRenewAll(.cow) }
                Button(DualLimitTexts.onlyOneInch) { startRenewAll(.oneInch) }
                Button(DualLimitTexts.both) { startRenewAll(.both) }
            } else {
                Button("Renovar na CoW") { startRenewAll(.cow) }
            }
            Button("Agora não", role: .cancel) {}
        } message: {
            // A espera, dita antes de comecar (revisao de 08/12/2026): com os minutos das redes das ordens.
            // Auditoria do iOS de 17/12/2026, L5: na Escalibur Cold, a espera do bloco definitivo (`strict`).
            let wait = CancellationWait.notice(chains: renewable.map(\.lead.chain), strict: session.selectedWallet?.isCold == true)
                .map { "\n\n" + $0 } ?? ""
            if session.selectedWallet?.isCold != true {
                // O lote na quente (14/12/2026): um cancelamento por livro, a espera, e as novas todas de uma vez.
                Text((renewVenues
                      ? String(localized: "Primeiro, um cancelamento por livro: as da CoW numa assinatura só, sem taxa, e as da 1inch numa transação só, com a taxa da rede. Depois de a rede provar que nenhuma executou, as novas são criadas todas de uma vez, com o mesmo preço e prazo novo de 30 dias (ou o prazo da ordem que fica no outro livro). Se escolher Nas duas, cada ordem vira duas ordens separadas, uma na CoW e outra na 1inch, e as duas podem executar: você venderia o dobro.")
                      : String(localized: "Primeiro, as ordens da CoW são canceladas numa assinatura só, sem taxa. Depois de a rede provar que nenhuma executou, as novas são criadas todas de uma vez, com o mesmo preço e prazo novo de 30 dias.")) + wait)
            } else {
            Text((renewVenues
                 ? String(localized: "Cada ordem é cancelada na rede e criada de novo, com o mesmo preço e prazo novo de 30 dias, onde você escolher. Cada cancelamento tem a sua revisão e custa a taxa da rede. Se escolher Nas duas, cada ordem vira duas ordens separadas, uma na CoW e outra na 1inch: se as duas executarem, você vende o dobro.")
                 : String(localized: "Cada ordem é cancelada na rede e criada de novo na CoW, com o mesmo preço e prazo novo de 30 dias. Uma revisão por ordem; o cancelamento na rede custa a taxa da rede.")) + wait)
            }
        }
        .sheet(item: $detail) { row in
            // Na altura do conteudo (`FittedScrollSheet`): no .medium o fim da folha saia cortado (pedido do dono, 13/12/2026).
            detailSheet(row)
                .presentationBackground(Palette.body)
                .presentationCornerRadius(Radius.sheet)
                // Uma consulta por abertura da folha, cancelada quando ela fecha.
                .task(id: row.id) { await askTwinCoWSupport(row) }
        }
    }

    // MARK: As trocas em curso e as tiradas sem a nova (pedido de 16/12/2026)

    /// As trocas em curso da carteira (todas, prontas ou nao), as tiradas sem a nova e os avisos de agora, num cartao que fica
    /// ate cada uma ser criada ou dispensada. "Agora nao" na pergunta nao o esconde.
    @ViewBuilder private var replacementsCard: some View {
        let center = LimitRenewalCenter.shared
        let records = session.selectedWallet.map { LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: $0.id) } ?? []
        let dropped = center.droppedReplacements(session: session)
        // Auditoria 6 de 18/12/2026, I5: as trocas sem resposta da rede sobre a tentativa ha mais de um dia ficam numa parte
        // propria, com "Desistir". Fora do "Criar agora": no lote, a linha sem resposta para a rodada inteira.
        let stuck = records.filter { center.stuckReplacements.contains($0.orderID) }
        let active = records.filter { !center.stuckReplacements.contains($0.orderID) }
        if !records.isEmpty || !dropped.isEmpty || !center.replacementNotices.isEmpty {
            ReplacementsCard(
                waiting: active.compactMap { renewRow($0) },
                ready: active.filter { record in center.readyReplacements.contains { $0.orderID == record.orderID } }.count,
                checking: active.filter { center.checkingReplacements.contains($0.replacement?.oldOrderID.lowercased() ?? "") }.count,
                stuck: stuck.compactMap { renewRow($0) },
                dropped: dropped.compactMap { item -> ReplacementsCard.Dropped? in
                    guard var row = renewRow(item.record) else { return nil }
                    row.id = item.id
                    row.notes = [item.reason]
                    // Bug hunt H3 (17/12/2026): "Criar de novo" so com a antiga sabida fora do livro; senao, o aviso e so "Dispensar".
                    let closed = oldKnownClosed(item)
                    // L4: a linha de uma ordem que venceu (sem troca) nao tem antiga aberta a conferir.
                    // Auditoria do Kit (17/12/2026), L2: a antiga ainda aberta (`.open`, `replacementStillOpen`) ja diz isso no motivo.
                    // Auditoria 8 de 18/12/2026, F2: a do "Desistir" ja diz o que conferir, e nunca tem "Criar de novo" (uma tentativa
                    // anterior pode ter criado a ordem nova).
                    if !item.givenUp, !closed, item.oldOrder != .ended, item.oldOrder != .open, item.record.isReplacement { row.notes.append(String(localized: "Confira em Ordens abertas: a ordem antiga pode continuar aberta.")) }
                    return ReplacementsCard.Dropped(order: row, canRecreate: !item.givenUp && closed && recreation(item, row: row) != nil)
                },
                notices: center.replacementNotices, canSign: canSign,
                onCreateNow: { createNow(active) },
                onGiveUp: { id in
                    guard let old = stuck.first(where: { $0.replacement?.oldOrderID.lowercased() == id })?.replacement?.oldOrderID else { return }
                    if !center.discardStuck(oldOrderID: old, session: session) {
                        center.replacementNotices.append(String(localized: "Não deu para tirar esta troca agora. Ela continua no cartão da lista de ordens."))
                    }
                },
                onDismiss: { center.dismissDropped($0, session: session) },
                onRecreate: { id in
                    guard let item = dropped.first(where: { $0.id == id }), !item.givenUp, oldKnownClosed(item), let row = renewRow(item.record),
                          let prefill = recreation(item, row: row) else { return }
                    router.openLimit(prefill)
                },
                onNoticeSeen: { if !center.replacementNotices.isEmpty { center.replacementNotices.removeFirst() } }
            )
        }
    }

    /// Bug hunt H3 (17/12/2026): a antiga da troca tirada esta sabidamente fora do livro: o veredito disse que acabou (ou que
    /// foi cancelada), ou a leitura de agora da lista, bem-sucedida e desta carteira, com a rede (e a 1inch, se e dela) lida,
    /// nao a tem (nem a irma da 1inch do par). Senao, "Criar de novo" nao aparece: a nova poderia vender o mesmo duas vezes.
    ///
    /// Auditoria de 17/12/2026, M3: `.ended` e executada ou vencida (`oldEnded`, `pairCoWEnded`, `cowExecutedBeforeCancel`,
    /// `oneInchFilledBeforeCancel`): criar de novo venderia uma segunda vez, e o botao nunca aparece (o motivo da linha ja diz
    /// o que houve). So `.cancelled` dispensa a lista. A rede tem de ter sido lida nesta leitura (a desligada em Ajustes nao
    /// e); a gemea que fica (`twinOf`) conta como a antiga; e a parte da 1inch so conta como fora com a faixa dela fechada nas
    /// duas fontes (`oneInchSlotStateStrict`), nunca pela lista da 1inch sozinha.
    private func oldKnownClosed(_ item: DroppedReplacement) -> Bool {
        if item.oldOrder == .cancelled { return true }
        // L2 do Kit: a antiga lida aberta nas duas fontes (`replacementStillOpen`) nunca ganha "Criar de novo".
        if item.oldOrder == .ended || item.oldOrder == .open { return false }
        guard case .loaded(let orders) = load, loadedWallet == session.selectedWallet?.id, item.record.walletID == loadedWallet,
              readChainIDs.contains(item.record.chainID), !unread.contains(where: { $0.id == item.record.chainID }),
              let replacement = item.record.replacement else { return false }
        let ids = Set([replacement.oldOrderID, replacement.oneInchHash, replacement.twinOf].compactMap { $0?.lowercased() })
        if Self.hasOneInchPart(replacement) {
            if oneInchUnread || !oneInchSlotsClosed.contains(item.id) { return false }
        }
        return !orders.contains { ids.contains($0.id.lowercased()) }
    }

    private static func hasOneInchPart(_ replacement: LimitRenewal.Replacement) -> Bool {
        replacement.oldVenue != .cow || replacement.oneInchHash != nil
    }

    /// M3: a faixa da 1inch de cada tirada com parte na 1inch, lida nas duas fontes (estrita). Aberta, sem resposta, ou sem a
    /// faixa gravada: fica de fora (sem "Criar de novo").
    private func readDroppedOneInchSlots(wallet: WalletMeta) async {
        let dropped = LimitRenewalCenter.shared.droppedReplacements(session: session).filter { $0.record.walletID == wallet.id }
        // A faixa fechada nao reabre: so as ainda nao vistas fechadas sao lidas de novo.
        var closed = oneInchSlotsClosed.intersection(dropped.map(\.id))
        for item in dropped where !closed.contains(item.id) {
            guard !item.givenUp, let replacement = item.record.replacement, Self.hasOneInchPart(replacement), item.oldOrder != .ended,
                  let slot = replacement.oneInchSlot, let chain = Chain.all.first(where: { $0.id == item.record.chainID }),
                  let engine = TradeEngines.engine(for: chain), let account = wallet.account(chain) else { continue }
            if let state = try? await engine.oneInchSlotStateStrict(account: account, slot: slot), state != .open { closed.insert(item.id) }
        }
        guard session.selectedWallet?.id == wallet.id else { return }
        oneInchSlotsClosed = closed
    }

    /// "Criar de novo" de uma troca que nao foi renovada: a ordem limite com o par, o valor, o minimo, o prazo, os livros e o
    /// "Refazer quando vencer" do registro gravado. nil: uma das moedas desconhecida, ou nada a vender.
    private func recreation(_ item: DroppedReplacement, row: RenewAllOrder) -> LimitPrefill? {
        let record = item.record
        guard let sell = row.sell, let buy = row.buy, !record.amountIn.isZero, !record.minimumOut.isZero,
              record.walletID == session.selectedWallet?.id else { return nil }
        return LimitPrefill(sell: sell, buy: buy, amountIn: record.amountIn, minimumOut: record.minimumOut,
                            validFor: record.validFor > 0 ? record.validFor : nil, venue: record.book,
                            renew: record.replacement?.renewLimit ?? true, droppedID: item.id)
    }

    /// A linha de uma troca, como a das ordens abertas (as duas moedas, o valor, o minimo, o preco).
    ///
    /// Pedido do dono de 17/12/2026: as moedas pelo mesmo caminho das ordens abertas e do lote (`LimitRenewalCenter.resolved`:
    /// a lista, os tokens adicionados, o que a carteira tem, os ja negociados, onde o registro guarda as moedas ao nascer), com a
    /// logo e o valor. Sem moeda resolvida, o contrato curto (`sellID`, `buyID`) no lugar de "um token fora da lista".
    private func renewRow(_ record: LimitRenewal) -> RenewAllOrder? {
        guard let chain = Chain.all.first(where: { $0.id == record.chainID }) else { return nil }
        let asset = { (id: String) in LimitRenewalCenter.resolved(id, chain: chain, session: session, portfolio: portfolio) }
        return RenewAllOrder(id: record.replacement?.oldOrderID.lowercased() ?? record.orderID, chain: chain, sell: asset(record.sellAssetID),
                             buy: asset(record.buyAssetID), amount: record.amountIn, minimum: record.minimumOut,
                             orders: RenewBatchDriver.oldOrders(record) == 2 ? 2 : 1, sellID: record.sellAssetID, buyID: record.buyAssetID)
    }

    /// "Criar agora": na quente, a tela do lote na criacao (as que ainda confirmam esperam no envio); na fria, a revisao de
    /// uma ordem, a primeira pronta (ou a primeira da lista).
    private func createNow(_ records: [LimitRenewal]) {
        guard canSign, !records.isEmpty else { return }
        let center = LimitRenewalCenter.shared
        if session.selectedWallet?.isCold == true {
            // Auditoria de 18/12/2026, F1: so uma PRONTA (o cancelamento provado e, com tentativas anteriores da etapa 2, a
            // ausencia delas lida em duas leituras pela conferencia das trocas, `LimitReplacements.settle`; a tentativa anotada
            // depois tira a troca das prontas ate a proxima conferencia, L1 da auditoria 6). Antes, sem nenhuma pronta, abria a
            // primeira do cartao: a etapa 2 que ficou incerta na fria era montada e assinada de novo, e a ordem nova podia sair em
            // dobro. A revisao aberta confere as tentativas de novo, em duas leituras, antes de assinar (I3).
            guard let first = Self.coldCreateTarget(records, ready: center.readyReplacements) else {
                center.replacementNotices.append(String(localized: "Não deu para abrir a revisão desta ordem agora. Ela continua no cartão da lista de ordens."))
                return
            }
            // Bug hunt M10 (17/12/2026), a fria: a revisao que nao abre nao deixa o toque sem efeito (o mesmo da pergunta).
            if let item = center.resumeItem(first, session: session, portfolio: portfolio) {
                reviewing = item
            } else {
                center.postponedReplacements.insert(first.orderID)
                center.replacementNotices.append(String(localized: "Não deu para abrir a revisão desta ordem agora. Ela continua no cartão da lista de ordens."))
            }
        } else {
            renewingAll = .resume(oldOrderIDs: records.compactMap { $0.replacement?.oldOrderID })
        }
    }

    /// F1 (18/12/2026): a troca do cartao que o "Criar agora" da fria abre: a primeira das prontas que esta no cartao; nil sem
    /// nenhuma pronta (nunca uma que ainda espera o cancelamento ou a conferencia da tentativa anterior).
    static func coldCreateTarget(_ records: [LimitRenewal], ready: [LimitRenewal]) -> LimitRenewal? {
        ready.first { ready in records.contains { $0.orderID == ready.orderID } }
    }

    // MARK: Renovar todas

    /// As linhas que o "Renovar todas" refaz: as da EVM (CoW e 1inch) da carteira que assina. As gemeas de uma ordem nas duas
    /// sao uma linha so, e a renovacao cancela as duas (antes cancelava so a da CoW, e a da 1inch continuava valendo ao lado
    /// das novas). As que ja executaram, ou cuja gemea ja executou, nao se renovam (so se cancelam).
    ///
    /// Pentest de 15/12/2026 (D5, da revisao do lote): as linhas saem da lista INTEIRA, como no Android, e nao de `shown`, que
    /// esconde a ordem com cancelamento enviado: antes a metade de um par podia virar uma linha simples. O planejador do lote
    /// recusa a linha com uma ordem em cancelamento; a fila da fria a pula, dizendo.
    private var renewable: [OpenOrderRow] {
        guard case .loaded(let all) = load, loadedWallet == session.selectedWallet?.id else { return [] }
        return OpenOrderRow.rows(all).filter { $0.orders.allSatisfy(Self.renewableOrder) }
    }

    static func renewableOrder(_ order: OpenOrder) -> Bool {
        order.chain.family == .evm && (order.twin == nil || order.twin == .bothOpen) && order.sources > 0
            && order.cancellations.contains(.onchain)
    }

    /// Auditoria 3 de 17/12/2026 (M-B): a lista desta leitura nao veio inteira (uma rede sem resposta, ou a da 1inch que falhou
    /// ou passou do teto de paginas). O "Renovar todas" nao comeca dela: o motivo. nil: a lista veio inteira.
    private var renewPartialReason: String? {
        if !unread.isEmpty {
            let names = unread.map(\.name).joined(separator: ", ")
            return String(localized: "Renovar todas espera a lista inteira das ordens. Sem resposta agora: \(names). A lista tenta de novo sozinha.")
        }
        if oneInchUnread {
            return String(localized: "Renovar todas espera a lista inteira das ordens. A lista da 1inch não veio inteira agora. A lista tenta de novo sozinha.")
        }
        return nil
    }

    /// A escolha do livro: nas redes da 1inch (a Cold assina a da 1inch pelo lote).
    private var renewVenues: Bool {
        session.selectedWallet?.isCold != true && renewable.contains { OneInchProtocol.supports($0.lead.chain) }
    }

    private func startRenewAll(_ venue: LimitOrderVenue) {
        guard let wallet = session.selectedWallet else { return }
        // A quente vai ao lote: uma confirmacao para cancelar e uma para criar. A fria segue uma revisao por ordem, como hoje.
        if !wallet.isCold {
            renewingAll = .fresh(rows: renewable, books: venue)
            return
        }
        var items = [TradeReviewFlow.Item]()
        // A ordem que nao da para renovar (o ativo que a carteira nao resolve, nada mais a vender, a gemea sem cancelamento)
        // fica como estava, e a tela diz: antes ela saia da fila calada (pentest final de 07/12/2026, como no Android).
        var skipped = false
        for row in renewable {
            let order = row.lead
            // Com o cancelamento de uma delas ja enviado: fica como esta, e a tela diz (pentest de 15/12/2026, D5).
            guard !row.orders.contains(where: { OpenOrdersBook.shared.isCancelling($0.id) }) else { skipped = true; continue }
            // Pentest de 15/12/2026, N1: numa troca em curso (o registro, de qualquer tela): fica como esta, e a tela diz.
            guard !row.orders.contains(where: { LimitRenewalCenter.shared.blocking($0, session: session) != nil }) else { skipped = true; continue }
            let (sell, buy) = assets(order)
            guard let sell, let buy, let account = wallet.account(order.chain), !order.remainingSell.isZero else { skipped = true; continue }
            // As gemeas: primeiro a revisao que cancela a da 1inch na rede; a da CoW sai na revisao da renovacao, antes da nova.
            if case .pair(_, let oneInch) = row {
                guard let cancel = cancelItem(oneInch) else { skipped = true; continue }
                items.append(cancel)
            }
            let chosen = LimitOrderVenue.effective(venue, chain: order.chain, sell: sell, buy: buy, cold: wallet.coldWithoutOneInch)
            let request = LimitOrderRequest(walletID: wallet.id, chain: order.chain, account: account, sell: sell, buy: buy,
                                            amountIn: order.remainingSell, minimumOut: order.minimumBuy, validFor: 30 * 86_400,
                                            signsOnColdDevice: wallet.isCold, venue: chosen)
            var item = TradeReviewFlow.Item(kind: .limit(request), chain: order.chain, fiat: nil)
            // Escolheu a 1inch (ou as duas) e esta ordem nao cabe nela: a revisao diz que vai so para a CoW (revisao de
            // 07/12/2026), em vez de mudar de livro em silencio.
            if venue != .cow, chosen == .cow { item.venueNote = DualLimitTexts.onlyCoWThisOne }
            item.cancelFirst = TradeReviewFlow.Replacement(order: order, via: .onchain)
            item.renewPhaseA = true
            item.replacesRenewal = order.id
            // A ordem com refazer ligado passa o refazer para a nova, no livro escolhido agora (29/11/2026).
            item.renewLimit = row.orders.contains { LimitRenewalCenter.shared.isRenewing($0.id, session: session) }
            items.append(item)
        }
        if skipped { toasts.show(String(localized: "Esta ordem não pôde ser renovada. As outras continuam como estavam."), kind: .failure) }
        startQueue(items)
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
            let orders = rows(all)
            VStack(spacing: 0) {
                ForEach(orders.prefix(visible)) { row in openRow(row) }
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
        // A 1inch sem responder: as linhas dela sao as dos registros deste aparelho e das gemeas (revisao de seguranca de
        // 07/12/2026), o mesmo texto do Android.
        if oneInchUnread {
            Text(DualLimitTexts.oneInchListFailed)
                .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ordens-1inch-sem-resposta")
        }
    }

    private func assets(_ order: OpenOrder) -> (sell: Asset?, buy: Asset?) {
        (TradedAssets.resolve(order.sellAssetID, listed: order.sell, chain: order.chain, session: session, portfolio: portfolio),
         TradedAssets.resolve(order.buyAssetID, listed: order.buy, chain: order.chain, session: session, portfolio: portfolio))
    }

    /// O Editar so do "Refazer quando vencer" da linha: a da 1inch, ou as gemeas nas duas (a da CoW com a da 1inch), quando o
    /// interruptor pode ser gravado (`LimitRenewOnlyEdit.offersEdit`, as mesmas regras do Android). nil: a linha fica como
    /// sempre (so o cancelar).
    private func renewOnlyEdit(_ row: OpenOrderRow) -> LimitEdit? {
        let order = row.lead
        guard canSign, let wallet = session.selectedWallet, wallet.trades(on: order.chain), let account = wallet.account(order.chain),
              let via = Self.safest(order.cancellations) else { return nil }
        let sibling: OpenOrder?
        switch row {
        case .pair(_, let oneInch): sibling = oneInch
        case .single: sibling = nil
        }
        let (sell, buy) = assets(order)
        guard let sell, let buy,
              LimitRenewOnlyEdit.offersEdit(order: order, sibling: sibling, walletID: wallet.id, account: account, sell: sell, buy: buy,
                                            twins: DualLimitTwinStore.twins(wallet: wallet.id, chain: order.chain, session: session),
                                            oneInchRecords: DualLimitTwinStore.oneInchRecords(wallet: wallet.id, chain: order.chain, session: session))
        else { return nil }
        return LimitEdit(order: order, via: via, sell: sell, buy: buy, sibling: sibling)
    }

    // MARK: Criar tambem no outro livro

    /// A ordem num livro so que pode ganhar a gemea no outro (`LimitTwinOffer.missingVenue`), na carteira que assina e que
    /// oferece o cancelar nesta folha (a mesma condicao do Editar e do Cancelar). So a linha simples: o par ja esta nas duas.
    private func twinVenue(_ row: OpenOrderRow, cancellable: Bool) -> (order: OpenOrder, venue: LimitOrderVenue)? {
        guard case .single(let order) = row, let wallet = session.selectedWallet, wallet.account(order.chain) != nil else { return nil }
        let support = twinCoWSupport?.orderID == order.id ? twinCoWSupport?.support : nil
        return LimitTwinOffer.missingVenue(of: order, canSign: cancellable && wallet.trades(on: order.chain), cold: wallet.isCold,
                                           cowSupport: support)
            .map { (order, $0) }
    }

    /// A ordem so da 1inch: a CoW negocia o par? Pergunta so quando a resposta e a unica coisa que falta para o botao, pela
    /// variante que diz "sem resposta" (`limitOrderSupportIfAnswered`): sem resposta, nil, e o botao nao aparece.
    private func askTwinCoWSupport(_ row: OpenOrderRow) async {
        twinCoWSupport = nil
        guard case .single(let order) = row, order.venue == .oneInch, let wallet = session.selectedWallet,
              wallet.account(order.chain) != nil,
              LimitTwinOffer.missingVenue(of: order, canSign: canSign && wallet.trades(on: order.chain), cold: wallet.isCold,
                                          cowSupport: .open) == .cow,
              let sell = order.sell, let buy = order.buy, let engine = TradeEngines.engine(for: order.chain) else { return }
        #if DEBUG
        // `-tela ordens-gemea`: a CoW "negocia" o par da ordem de exemplo, sem ir a rede.
        if let demo = DemoOpenOrders.cowSupport(order) {
            twinCoWSupport = (order.id, demo)
            return
        }
        #endif
        let answer = await engine.limitOrderSupportIfAnswered(sell: sell, buy: buy)
        guard !Task.isCancelled, detail?.id == row.id, let answer else { return }
        twinCoWSupport = (order.id, answer)
    }

    /// Abre a revisao de sempre da ordem limite para criar a gemea no outro livro: a mesma venda, o mesmo minimo e o mesmo
    /// prazo (`LimitTwinOffer.request`, com `twinOf`). Ordem nova, nao substituicao: sem cancelar antes, sem renovacao
    /// ligada (a ordem que ja existe pode ter a dela). O motor confere tudo de novo ao montar.
    private func startTwin(_ order: OpenOrder, cancellable: Bool) {
        guard let wallet = session.selectedWallet, let account = wallet.account(order.chain) else { return }
        let support = twinCoWSupport?.orderID == order.id ? twinCoWSupport?.support : nil
        // Os mesmos valores que a revisao usa ao montar (`TradeReviewFlow.makePlan`, que os le de novo); a fila de nonces e lida
        // la, na hora de montar, como no "Renovar todas" e no refazer.
        let backgroundOn = UIApplication.shared.backgroundRefreshStatus == .available
        guard let request = LimitTwinOffer.request(
            for: order, walletID: wallet.id, account: account, canSign: cancellable && wallet.trades(on: order.chain), cold: wallet.isCold,
            cowSupport: support, oneInchRecords: DualLimitTwinStore.oneInchRecords(wallet: wallet.id, chain: order.chain, session: session),
            backgroundWatch: !wallet.silentWallet && backgroundOn, nonceQueue: nil
        ) else { return }
        detail = nil
        renewQueue = []
        let item = TradeReviewFlow.Item(kind: .limit(request), chain: order.chain, fiat: nil)
        // Depois que a folha sai: uma revisao por cima da folha que fecha derruba a revisao.
        Task { try? await Task.sleep(for: .milliseconds(700)); reviewing = item }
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
        guard let parts = limitPriceParts(order, sell: sell, buy: buy) else { return nil }
        return String(localized: "Preço: 1 \(parts.base) = \(parts.amount) \(parts.quote)")
    }

    /// B3 (caca de bugs de 09/12/2026): so o valor do preco ("1 ETH = 3.000 USDC"), sem o rotulo, para a linha "Preco" do
    /// detalhe. Antes a tela tirava o prefixo traduzido "Preco: " do texto inteiro, e em frances, japones e chines as duas
    /// traducoes nao casavam (espaco que nao quebra, espaco sobrando): o rotulo aparecia duas vezes.
    static func limitPriceValue(_ order: OpenOrder, sell: Asset?, buy: Asset?) -> String? {
        guard let parts = limitPriceParts(order, sell: sell, buy: buy) else { return nil }
        return "1 \(parts.base) = \(parts.amount) \(parts.quote)"
    }

    /// A moeda de referencia, o valor e a moeda do preco, pelo lado que a tela usa (`LimitPriceSide`).
    private static func limitPriceParts(_ order: OpenOrder, sell: Asset?, buy: Asset?) -> (base: String, amount: String, quote: String)? {
        limitPriceParts(sold: order.remainingSell, minimum: order.minimumBuy, sell: sell, buy: buy)
    }

    /// O preco limite pelo valor vendido e o minimo (as linhas do "Renovar todas", como as das ordens abertas).
    static func limitPrice(sold: BigUInt, minimum: BigUInt, sell: Asset?, buy: Asset?) -> String? {
        guard let parts = limitPriceParts(sold: sold, minimum: minimum, sell: sell, buy: buy) else { return nil }
        return String(localized: "Preço: 1 \(parts.base) = \(parts.amount) \(parts.quote)")
    }

    private static func limitPriceParts(sold remaining: BigUInt, minimum: BigUInt, sell: Asset?, buy: Asset?) -> (base: String, amount: String, quote: String)? {
        guard let sell, let buy, !remaining.isZero else { return nil }
        if LimitPriceSide.of(sell: sell, buy: buy) == .buy {
            guard let text = LimitPriceSide.buyPriceText(amountIn: remaining, minimumOut: minimum, sellDecimals: sell.decimals,
                                                         buyDecimals: buy.decimals, separator: Fmt.decimal) else { return nil }
            return (buy.symbol, Fmt.compactZeros(text) ?? text, sell.symbol)
        }
        let sold = Fmt.double(remaining, decimals: sell.decimals)
        let bought = Fmt.double(minimum, decimals: buy.decimals)
        guard sold > 0, bought > 0 else { return nil }
        let text = TradeView.priceText(bought / sold)
        return (sell.symbol, Fmt.compactZeros(text) ?? text, buy.symbol)
    }

    /// A nota da linha: nas gemeas, so o "sem saldo", se algum livro nao cobre agora. O risco de vender o dobro
    /// (`DualLimitTexts.pairNote`) fica na folha da ordem, abaixo do quadro: na lista o texto era grande demais (pedido do
    /// dono, 13/12/2026).
    static func rowNote(_ row: OpenOrderRow) -> String? {
        guard case .pair(let cow, let oneInch) = row else { return venueNote(row.lead) }
        return cow.unfunded || oneInch.unfunded ? DualLimitTexts.unfunded : nil
    }

    private func openRow(_ row: OpenOrderRow) -> some View {
        let order = row.lead
        let (sell, buy) = assets(order)
        return VStack(alignment: .leading, spacing: 0) {
            Button { detail = row } label: {
                HStack(spacing: Space.sm) {
                    logo(sell, chain: order.chain)
                    VStack(alignment: .leading, spacing: 2) {
                        // c-206 (info): sem nada recebido, o valor e o minimo do mesmo lado (`OpenOrder.headline`, como o alto da
                        // folha); com algo recebido, o total, com o que falta vender embaixo. O mesmo no Android.
                        let received = order.receivedBuy.flatMap { $0.isZero ? nil : $0 }
                        Text("Vende \(Self.amount(received == nil ? order.headline.sell : order.totalSell ?? order.remainingSell, sell)) na \(order.chain.name)").typeStyle(.row).foregroundStyle(Palette.ink)
                        if let received {
                            Text("Recebido \(Self.amount(received, buy)), falta vender \(Self.amount(order.remainingSell, sell))")
                                .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("por no mínimo \(Self.amount(order.headline.minimumBuy, buy))").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        }
                        if let price = Self.limitPrice(order, sell: sell, buy: buy) {
                            Text(price).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1).minimumScaleFactor(0.8)
                        }
                        if order.filledFraction != nil {
                            OrderExpiryText(date: order.expiresAt).typeStyle(.note).foregroundStyle(Palette.inkMuted)
                        }
                        if order.sources == 0 {
                            Text(SignedOrders.keptLabel(order)).typeStyle(.note).foregroundStyle(Palette.caution)
                        }
                        if let note = Self.rowNote(row) {
                            Text(note).typeStyle(.note).foregroundStyle(Self.needsAction(order) ? Palette.caution : Palette.inkMuted)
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
            // Auditoria 2 de 17/12/2026 (decisao do dono): a recusada pela CoW nao oferece mais "Retirar autorização"; a saida
            // dela e o cancelamento na cadeia, na folha da ordem. Nenhuma tela oferece reduzir nem retirar uma autorizacao.
        }
    }

    // MARK: Detalhes

    /// A folha da ordem: o que ela vende e recebe, o preco, o andamento, quando foi criada e
    /// quando vence, onde esta, e os botoes de mudar e de cancelar.
    /// Nas gemeas, a folha mostra a venda uma vez, os dois livros em "Onde", e o cancelar pergunta quais.
    private func detailSheet(_ row: OpenOrderRow) -> some View {
        let order = row.lead
        let isPair = row.orders.count > 1
        let (sell, buy) = assets(order)
        // Pentest de 15/12/2026, N1 c e M1: a ordem (ou a irma) numa troca em curso (o registro gravado, de qualquer tela) ou
        // nas maos do lote aberto: o Editar, o Renovar, o Criar tambem e o Cancelar somem ate a troca terminar. A marca de
        // "cancelando" da lista vence em minutos; o registro, nao.
        let inRenewal = row.orders.contains { LimitRenewalCenter.shared.blocking($0, session: session) != nil }
        let cancellable = canSign && !inRenewal && row.orders.allSatisfy { Self.safest($0.cancellations) != nil }
        // Na da 1inch e nas gemeas: o Editar so do "Refazer quando vencer", quando o interruptor desta ordem pode ser gravado.
        let onlyRenewEdit = cancellable ? renewOnlyEdit(row) : nil
        // A ordem num livro so: "Criar também na 1inch" / "Criar também na CoW" (pedido do dono, 14/12/2026).
        let twin = twinVenue(row, cancellable: cancellable)
        return FittedScrollSheet {
            SheetHeader(title: String(localized: "Ordem limite")) { detail = nil }
        } middle: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.sm) {
                    logo(sell, chain: order.chain)
                    VStack(alignment: .leading, spacing: 2) {
                        // Os dois do mesmo lado (`OpenOrder.headline`): o total com o minimo inteiro, como no Android.
                        Text("Vende \(Self.amount(order.headline.sell, sell))").typeStyle(.row).foregroundStyle(Palette.ink)
                        Text("por no mínimo \(Self.amount(order.headline.minimumBuy, buy))").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    }
                    Spacer(minLength: Space.xs)
                    if let fraction = order.filledFraction { FillRing(fraction: fraction, size: 44) }
                }
                VStack(spacing: 0) {
                    if let price = Self.limitPriceValue(order, sell: sell, buy: buy) { detailRow(String(localized: "Preço"), price) }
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
                                  row.orders.contains { LimitRenewalCenter.shared.isRenewing($0.id, session: session) }
                                      ? String(localized: "Sim, com o mesmo preço") : String(localized: "Não"))
                    }
                    detailRow(String(localized: "Rede"), order.chain.name)
                    venueRow(row)
                    if let note = Self.rowNote(row) { detailRow(String(localized: "Junto"), note) }
                }
                .padding(.horizontal, Space.md)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.rail))
                .padding(.top, Space.md)
                // As gemeas: o risco de vender o dobro, que saiu da linha da lista (pedido do dono, 13/12/2026).
                if isPair {
                    Text(DualLimitTexts.pairNote)
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("ordem-nota-duas")
                }
                if !canSign {
                    Text("Esta carteira só acompanha: para mudar ou cancelar, abra a carteira que assina.")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                        .fixedSize(horizontal: false, vertical: true)
                } else if inRenewal {
                    // Pentest de 15/12/2026, N1 c.
                    Text("Esta ordem está sendo trocada (uma edição ou renovação em curso). Editar, renovar e cancelar voltam quando a troca terminar.")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("ordem-em-troca")
                } else if order.sources == 0 {
                    // O que fazer com ela, numa frase (`SignedOrders.keptNote`, o mesmo do Android).
                    Text(SignedOrders.keptNote(order))
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                        .fixedSize(horizontal: false, vertical: true)
                } else if isPair {
                    // As gemeas: o que o cancelar faz (`DualLimitTexts.cancelPairExplanation`) saiu daqui (pedido do dono,
                    // 13/12/2026) e continua na pergunta do "Cancelar a ordem", antes de qualquer revisao.
                    EmptyView()
                } else if cancellable, !Self.needsAction(order), onlyRenewEdit == nil {
                    Text("Uma ordem assinada não muda. Editar abre esta ordem com os valores dela; na revisão, ela é cancelada e a nova é criada, nesta ordem.")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                        .fixedSize(horizontal: false, vertical: true)
                    // A espera (`CancellationWait.notice`) saiu daqui (pedido do dono, 13/12/2026): a revisao do Editar a diz
                    // antes de o dono assinar o cancelamento.
                } else if onlyRenewEdit != nil {
                    // A da 1inch com o Editar so do interruptor: o que o cancelar faz, como no Android.
                    Text(Self.explanation(Self.safest(order.cancellations)))
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // O Editar da da 1inch e das gemeas muda so o interruptor: a nota diz isso, o mesmo texto do Android.
                if canSign, order.sources > 0, onlyRenewEdit != nil {
                    Text(LimitRenewOnlyEdit.onlyRenewNote)
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("ordem-editar-so-refazer")
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.sm)
        } bottom: {
            if cancellable {
                VStack(spacing: Space.sm) {
                    // A gemea no outro livro: uma ordem nova, pela revisao de sempre, com o aceite das duas ordens.
                    if let twin, let title = LimitTwinOffer.title(for: twin.venue) {
                        SecondaryButton(title: title) { startTwin(twin.order, cancellable: cancellable) }
                            .accessibilityIdentifier("ordem-criar-gemea")
                    }
                    // A guardada so cancela: editar criaria outra ordem pela mesma CoW que nao confirmou esta. A da 1inch
                    // e a dupla tambem so cancelam aqui: editar substitui uma ordem so da CoW.
                    // A vencida pela irma tambem nao: o que ela pede e o cancelamento, que vem como a acao principal.
                    if !isPair, order.sources > 0, order.venue == .cow, order.siblingID == nil, !Self.needsAction(order) {
                        SecondaryButton(title: String(localized: "Editar a ordem")) {
                            detail = nil
                            let (sell, buy) = assets(order)
                            guard let via = Self.safest(order.cancellations), let sell, let buy else { return }
                            router.limitEdit = LimitEdit(order: order, via: via, sell: sell, buy: buy)
                            router.tab = .trade
                        }
                        .accessibilityIdentifier("ordem-editar")
                    }
                    // A da 1inch e as gemeas nas duas: o Editar abre a mesma tela, e so o "Refazer quando vencer" se grava
                    // (`LimitRenewOnlyEdit`, o mesmo do Android). Sem rede, sem taxa e sem assinatura.
                    if let onlyRenewEdit {
                        SecondaryButton(title: String(localized: "Editar a ordem")) {
                            detail = nil
                            router.limitEdit = onlyRenewEdit
                            router.tab = .trade
                        }
                        .accessibilityIdentifier("ordem-editar")
                    }
                    if Self.needsAction(order) {
                        // A gemea executou: cancelar esta e o que evita vender o dobro. Na da 1inch, so na rede (o custo na revisao).
                        PrimaryButton(title: order.venue == .oneInch ? DualLimitTexts.cancelOneInch : String(localized: "Cancelar a ordem")) {
                            detail = nil; choosing = row
                        }
                        .accessibilityIdentifier("ordem-cancelar")
                    } else {
                        Button { detail = nil; choosing = row } label: {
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

    /// "Onde": o livro de cada ordem da linha ("CoW Protocol · 1inch" nas gemeas). As etiquetas sairam da linha da lista para
    /// ca (pedido do dono, 13/12/2026): o livro sem saldo agora fica em cautela, como ficava a etiqueta dele, e o "sem saldo"
    /// em texto continua em "Junto".
    private func venueRow(_ row: OpenOrderRow) -> some View {
        let names = row.orders.map { order in
            Text(verbatim: Self.venue(order)).foregroundStyle(order.unfunded && order.chain.family == .evm ? Palette.caution : Palette.ink)
        }
        let joined = names.dropFirst().reduce(names[0]) { $0 + Text(verbatim: " · ").foregroundStyle(Palette.ink) + $1 }
        return HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
            Text("Onde").typeStyle(.note).foregroundStyle(Palette.inkSoft)
            Spacer(minLength: Space.sm)
            joined.typeStyle(.note).multilineTextAlignment(.trailing)
        }
        .frame(minHeight: 40)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ordem-onde")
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

    /// A ordem nas duas e o "sem saldo": os textos do Kit (`DualLimitTexts`, os mesmos do Android), so com prova na rede.
    static func venueNote(_ order: OpenOrder) -> String? {
        let twin = DualLimitTexts.note(order)
        guard order.unfunded else { return twin }
        return [DualLimitTexts.unfunded, twin].compactMap { $0 }.joined(separator: " ")
    }

    /// A outra do par executou e esta ainda vale: o cancelamento vem como a acao principal (o app nao cancela sozinho).
    static func needsAction(_ order: OpenOrder) -> Bool {
        // A gemea da 1inch encerrada fora deste app, sem prova possivel: cancelar esta e o que evita vender o dobro.
        // A faixa da gemea fechada so com o bit 0, sem prova de execucao: o mesmo (ela pode ter executado).
        order.twin == .stillValidOnOneInch || order.twin == .oneInchFilledCowOpen || order.twin == .oneInchClosedUnprovable
            || order.twin == .oneInchEndedMaybeFilled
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
        #if DEBUG
        // `-tela limite-livre-lendo`: a leitura fica em curso, sem ir a rede e sem terminar (14/12/2026).
        if DemoOpenOrders.holdsReading {
            load = .loading
            return
        }
        // `-tela ordens-gemea`: as ordens de exemplo, sem ler a rede.
        if let demo = DemoOpenOrders.orders(wallet) {
            load = .loaded(demo)
            loadedWallet = wallet.id
            OpenOrdersBook.shared.update(demo, wallet: wallet.id)
            // `-tela ordens-em-troca` (`-livre` sem a marca): a ordem so da CoW nas maos do lote aberto, com a folha dela aberta
            // (15/12/2026). So na memoria da demonstracao; nada e gravado.
            if let id = DemoOpenOrders.openSheetID, detail == nil, let order = demo.first(where: { $0.id == id }) {
                if DemoOpenOrders.marksRenewal { LimitRenewalCenter.shared.markBatchForDemo(id) }
                detail = .single(order)
            }
            return
        }
        #endif
        // A leitura desta carteira em curso: a da ponte (`readIfNeeded`) nao sai junto.
        OpenOrdersBook.shared.beginReading(wallet.id)
        defer { OpenOrdersBook.shared.endReading(wallet.id) }
        // Pentest de 15/12/2026 (D4, D5): a leitura que comecou antes de o app travar (`OpenOrdersBook.forget`) nao grava no
        // livro, e a leitura solta (o `Task` depois de uma revisao ou do lote) que termina com outra carteira na tela nao
        // escreve a lista desta na secao.
        let epoch = OpenOrdersBook.shared.epoch
        let stillCurrent = { session.selectedWallet?.id == wallet.id && session.phase == .unlocked && OpenOrdersBook.shared.epoch == epoch }
        let targets: [(Chain, any TradeEngine, DerivedAccount)] = chains.compactMap { chain in
            guard let engine = TradeEngines.engine(for: chain), let account = wallet.account(chain) else { return nil }
            return (chain, engine, account)
        }
        if initial {
            load = .loading
            finished = []
        }
        // De ou para uma silenciosa, o primeiro pedido da carteira aberta espera o intervalo da troca (`WalletSwitchGap`), com o
        // "Lendo as ordens na rede" na tela; outra troca no meio cancela a leitura (a tarefa da secao e pela carteira).
        guard let pass = await WalletSwitchGap.shared.clear(for: wallet, stillWanted: { stillCurrent() }) else { return }
        defer { WalletSwitchGap.shared.ended(pass) }
        // A epoca dos avisos antes de qualquer leitura: um apagar tudo durante elas nao recria o arquivo das ordens.
        let epocaDosAvisos = await LimitOrderWatch.shared.currentEpoch()
        await OpenOrdersBook.shared.settleCancellations(wallet: wallet.id, stillCurrent: stillCurrent)
        // Os registros que a gravacao recusou no envio: mais uma tentativa, e a leitura usa os da memoria ate dar certo.
        DualLimitTwinStore.saveUnsaved(session: session)
        let before: [OpenOrder]
        if case .loaded(let orders) = load, loadedWallet == wallet.id { before = orders } else { before = [] }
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
        // Com os registros das gemeas das ordens nas duas: o motor liga as duas, le a rede e devolve os registros. O que
        // executou ou fechou vem so da leitura da rede; nada vem da copia do segundo plano, que so recebe o que voltou.
        var twinsByChain = [String: [DualLimitTwin]]()
        var recordsByChain = [String: [OneInchOrderRecord]]()
        for (chain, _, _) in targets {
            twinsByChain[chain.id] = DualLimitTwinStore.twins(wallet: wallet.id, chain: chain, session: session)
            recordsByChain[chain.id] = DualLimitTwinStore.oneInchRecords(wallet: wallet.id, chain: chain, session: session)
        }
        let results = await withTaskGroup(of: (Chain, OpenOrdersRead?).self) { group in
            for (chain, engine, account) in targets {
                let oneInch = marks.usesOneInch(on: chain)
                let twins = twinsByChain[chain.id] ?? []
                let records = recordsByChain[chain.id] ?? []
                group.addTask { (chain, try? await engine.openOrders(account: account, includeOneInch: oneInch, twins: twins, oneInchRecords: records)) }
            }
            var out: [(Chain, OpenOrdersRead?)] = []
            for await result in group { out.append(result) }
            return out
        }
        let reads = results.compactMap { chain, read in read.map { (chain, $0) } }
        // Junta por id: so os registros das redes que responderam contam como lidos; o resto fica como esta.
        let readIDs = Set(reads.flatMap { chain, _ in (twinsByChain[chain.id] ?? []).map(\.id) })
        DualLimitTwinStore.applyRead(read: readIDs, fresh: reads.flatMap(\.1.twins), session: session)
        await LimitOrderWatch.shared.updateTwins(reads.flatMap(\.1.twins))
        // Os registros da 1inch encerrados na rede (ou vencidos) saem; a lista da 1inch que falhou vira a nota da secao.
        DualLimitTwinStore.applyOneInchRead(closed: reads.reduce(into: Set<String>()) { $0.formUnion($1.1.oneInchClosed) }, session: session)
        oneInchUnread = reads.contains { $0.1.oneInchListFailed }
        // A gemea na 1inch nao provadamente encerrada (aberta, executada, ou fechada sem prova), para o aviso de executada da
        // CoW: ele diz que a da 1inch pode ter executado tambem ou ainda valer (revisao de 07/12/2026).
        let oneInchStillOpen = Set(reads.flatMap(\.1.twins).filter { !$0.oneInchClosedProved }.map { $0.cowUID.lowercased() })
        let answered = reads.map { ($0.0, $0.1.orders) }
        let failedChains = results.filter { $0.1 == nil }.map(\.0)
        // A leitura cancelada (troca de modo ou de carteira) nao escreve nada: a seguinte le de novo (14/12/2026).
        guard !Task.isCancelled, stillCurrent() else { return }
        guard !answered.isEmpty || targets.isEmpty else {
            if initial { load = .failed(String(localized: "Não foi possível ler as ordens agora. Tente de novo.")) }
            // Falhou de todo: a carteira conta como lida, com a ultima lista conhecida, e a troca nao fica presa (14/12/2026).
            // As redes que falharam seguram o botao ate `OpenOrdersBook.unreadGrace` (pentest de 15/12/2026, D4).
            OpenOrdersBook.shared.markRead(wallet.id, unread: Set(failedChains.map(\.id)), epoch: epoch)
            return
        }
        let order = Dictionary(Chain.all.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var orders = answered.flatMap(\.1)
        // Uma rede que nao respondeu agora fica com o que mostrava. Na leitura inicial o `before` esta vazio (a secao voltou
        // ao carregando), e a rede que falhou perdia as ordens dela no livro (14/12/2026): fica a ultima lista desta carteira
        // no livro. A secao, logo depois de trocar de carteira, ainda pode ter a lista da outra, e nao serve aqui. O `before`
        // continua so para achar as que terminaram.
        // Sempre a lista DESTA carteira no livro (pentest de 15/12/2026, D5): a da secao podia ser de outra.
        let fallback = OpenOrdersBook.shared.orders(for: wallet.id)
        let failedIDs = Set(failedChains.map(\.id))
        orders += fallback.filter { failedIDs.contains($0.chain.id) }
        // A rede respondeu, mas a lista da 1inch nao: as ordens da 1inch assinadas fora deste aparelho faltam na leitura. As
        // que estavam na lista e nao vieram agora ficam, menos as que a rede deu por encerradas (14/12/2026).
        for (chain, read) in reads where read.oneInchListFailed {
            let present = Set(read.orders.map { $0.id.lowercased() })
            let closed = Set(read.oneInchClosed.map { $0.lowercased() })
            orders += fallback.filter { kept in
                kept.chain.id == chain.id && kept.venue == .oneInch && !present.contains(kept.id.lowercased()) && !closed.contains(kept.id.lowercased())
            }
        }
        // As ordens assinadas que a CoW disse ter recusado, ou sem resposta certa: ate vencer ou a
        // cadeia dizer que terminaram, entram como abertas e contam no que esta preso.
        await refreshSigned(wallet: wallet.id)
        orders = SignedOrders.merged(orders, records: session.metadata.signedOrders, wallet: wallet.id)
        // A guardada que a CoW recusou de vez (nao negocia o token, e nao tem a ordem): fica na lista, sem prender o saldo.
        orders = await SignedOrders.markingRefused(orders)
        orders = OpenOrder.newestFirst(orders)
        guard !Task.isCancelled, stillCurrent() else { return }
        // A que saiu da lista (numa rede que respondeu) terminou: le o andamento final.
        let current = Set(orders.map(\.id))
        let answeredIDs = Set(answered.map(\.0.id))
        for gone in before where answeredIDs.contains(gone.chain.id) && !current.contains(gone.id) && !finished.contains(where: { $0.id == gone.id }) {
            guard let engine = TradeEngines.engine(for: gone.chain), let account = wallet.account(gone.chain) else { continue }
            // A ordem da 1inch que saiu da lista: "Executada" so com o `OrderFilled` dela achado na rede (a faixa fechada
            // sozinha nao diz que executou). Antes ela sumia sem linha: o andamento so aceitava o UID da CoW (pentest final de
            // 07/12/2026, o mesmo do Android). O aviso de executada sai aqui para a ordem so da 1inch, uma vez; a gemea tem o
            // dela.
            if gone.venue == .oneInch {
                guard let slot = DualLimitTwinStore.oneInchSlot(of: gone, session: session),
                      let progress = try? await engine.oneInchProgress(gone, slot: slot, account: account), progress.isFinal else { continue }
                if progress.state != .cancelled, stillCurrent() { finished.append(FinishedOrder(order: gone, progress: progress)) }
                if progress.state == .filled, gone.siblingID == nil, !wallet.silentWallet {
                    await LimitOrderWatch.shared.postOneInchFilled(id: gone.id, epoch: epocaDosAvisos)
                }
                continue
            }
            // Executada ou vencida fica um tempo na lista com o resultado; cancelada sai de vez.
            if let progress = try? await engine.orderProgress(id: gone.id, account: account), progress.isFinal {
                if progress.state != .cancelled, stillCurrent() { finished.append(FinishedOrder(order: gone, progress: progress)) }
                await LimitOrderWatch.shared.settle(gone.id, filled: progress.state == .filled,
                                                    oneInchOpen: oneInchStillOpen.contains(gone.id.lowercased()), epoch: epocaDosAvisos)
            }
        }
        // Ordem da CoW aberta (criada aqui antes destes avisos, ou em outro aparelho):
        // passa a ser acompanhada para o aviso de vencimento e o de executada.
        for open in orders where !wallet.silentWallet && CoWProtocol.supports(open.chain) && !OpenOrdersBook.shared.isCancelling(open.id) {
            guard let expiresAt = open.expiresAt else { continue }
            await LimitOrderWatch.shared.track(id: open.id, chainID: open.chain.id, expiresAt: expiresAt, epoch: epocaDosAvisos)
        }
        // Cancelada no meio das esperas acima: nada de lista pela metade na tela nem no livro (14/12/2026). Nem com outra
        // carteira na tela, nem depois de o app travar (pentest de 15/12/2026, D4 e D5).
        guard !Task.isCancelled, stillCurrent() else { return }
        unread = failedChains.sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
        readChainIDs = Set(answered.map(\.0.id))
        load = .loaded(orders)
        loadedWallet = wallet.id
        // Pentest de 15/12/2026, L7: a rede em que a carteira usa a 1inch e a lista dela nunca respondeu nesta sessao conta como
        // nao lida (o botao espera e a leitura tenta de novo a cada 5 s, como a rede que falhou); depois da primeira resposta,
        // a falha fica com a ultima lista conhecida, como antes.
        let usesOneInch = Set(wallet.oneInchChains ?? [])
        let listed = Set(reads.filter { !$0.1.oneInchListFailed && usesOneInch.contains($0.0.id) }.map(\.0.id))
        let oneInchMissing = Set(reads.filter { chain, read in
            read.oneInchListFailed && usesOneInch.contains(chain.id) && OpenOrdersBook.shared.oneInchNeverListed(wallet.id, chainID: chain.id)
        }.map(\.0.id))
        OpenOrdersBook.shared.noteOneInchListed(wallet.id, chains: listed, epoch: epoch)
        OpenOrdersBook.shared.update(orders, wallet: wallet.id, unread: Set(failedChains.map(\.id)).union(oneInchMissing), epoch: epoch)
        // M4: abrir a lista de ordens tambem confere as trocas em curso (a pergunta vem pelo `LimitRenewalPrompts`). Bug hunt
        // L3: a cada 6 s, so se a ultima leitura delas passou de 20 s (o vigia cuida do resto).
        await LimitRenewalCenter.shared.refreshReplacementsIfStale(session: session)
        await readDroppedOneInchSlots(wallet: wallet)
    }

    /// "Renovar todas" (M4, 08/12/2026): uma espera so para todos os cancelamentos da fase A, a maior da rede
    /// (`OneInchFinality.waitMinutes`), conferindo a cada 15 s. Cada troca provada entra na pergunta "Criar a ordem nova
    /// agora?" (fase B), uma por vez. Se o app morrer aqui, a abertura seguinte retoma pela mesma pergunta.
    private func waitRenewals(chain: Chain) async {
        guard let wallet = session.selectedWallet else { return }
        // B4: a MAIOR espera entre as redes das trocas pendentes (como o Android). Antes valia a da rede da ultima ordem da
        // fila: com a ultima na Base e outra na Arbitrum, a espera acabava antes de a da Arbitrum ficar definitiva.
        let chains = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: wallet.id)
            .compactMap { record in Chain.all.first { $0.id == record.chainID } } + [chain]
        // Auditoria do iOS de 17/12/2026, L5: a Escalibur Cold espera o bloco definitivo (`finalWaitMinutes`).
        let wait = { (chain: Chain) in wallet.isCold ? OneInchFinality.finalWaitMinutes(chain).high : OneInchFinality.waitMinutes(chain).high }
        let minutes = chains.map(wait).max() ?? wait(chain)
        let deadline = Date().addingTimeInterval(TimeInterval(minutes * 60 + 120))
        while Date() < deadline, !Task.isCancelled, session.selectedWallet?.id == wallet.id {
            await LimitRenewalCenter.shared.refreshReplacements(session: session)
            guard !Task.isCancelled else { return }
            let pending = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: wallet.id)
            let ready = Set(LimitRenewalCenter.shared.readyReplacements.map(\.orderID))
            if pending.allSatisfy({ ready.contains($0.orderID) }) { return }
            try? await Task.sleep(for: .seconds(15))
        }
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
    /// `wallet`: quem usou. O token que so a fria usou fica na memoria da sessao, e sai dos metadados gravados
    /// (`AppSession.rememberTraded`, que tambem grava no mapa da carteira).
    static func remember(_ assets: [Asset], session: AppSession, wallet: UUID?) {
        session.rememberTraded(assets, wallet: wallet)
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

/// O cartao da lista de ordens (pedido de 16/12/2026): as ordens canceladas esperando ser recriadas (sempre todas, em
/// ordens), as que ainda estao sendo conferidas, as que nao foram renovadas (cada uma com o motivo, nesta versao so com
/// "Dispensar") e os avisos de agora. Fica ate cada uma ser criada ou dispensada.
struct ReplacementsCard: View {
    struct Dropped: Identifiable {
        /// A linha e o motivo, com "Dispensar" e, quando o app conhece as duas moedas, "Criar de novo" (build 27, 17/12/2026).
        var order: RenewAllOrder
        /// O registro guarda o que a ordem limite precisa (o par, o valor, o minimo, o prazo, os livros) e as duas moedas
        /// sao conhecidas: "Criar de novo" aparece.
        var canRecreate = false
        var id: String { order.id }
    }

    let waiting: [RenewAllOrder]
    /// Bug hunt M7 (17/12/2026): quantas das `waiting` tem o cancelamento provado. So estas sao "canceladas".
    var ready = 0
    let checking: Int
    /// Auditoria 6 de 18/12/2026, I5: as trocas cuja tentativa anterior a rede nao soube dizer ha mais de um dia, com "Desistir".
    var stuck: [RenewAllOrder] = []
    let dropped: [Dropped]
    let notices: [String]
    let canSign: Bool
    let onCreateNow: () -> Void
    /// I5: "Desistir" confirmado: so o registro local sai, nada e enviado.
    var onGiveUp: (String) -> Void = { _ in }
    let onDismiss: (String) -> Void
    /// "Criar de novo": a ordem limite da aba Trocar preenchida com a da linha. Nada e criado sem a revisao de sempre.
    var onRecreate: (String) -> Void = { _ in }
    let onNoticeSeen: () -> Void
    @State private var allDropped = false
    /// I5: a troca do "Desistir" tocado, esperando a confirmacao.
    @State private var givingUp: String?

    /// Em linhas, como a lista de ordens abertas (o par nas duas e uma).
    private var waitingOrders: Int { waiting.count }

    var body: some View {
        // c-222 (pedido do dono): sem fundo nem borda de cartao; o conteudo fica direto no fundo da tela, alinhado com a lista.
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Space.sm) {
                if !waiting.isEmpty {
                    let proved = min(ready, waitingOrders), confirming = waitingOrders - min(ready, waitingOrders)
                    if proved > 0 {
                        Text(proved == 1 ? String(localized: "1 ordem cancelada esperando ser recriada")
                             : String(localized: "\(proved) ordens canceladas esperando ser recriadas"))
                            .typeStyle(.row).foregroundStyle(Palette.ink)
                            .accessibilityIdentifier("ordens-trocas-esperando")
                    }
                    if confirming > 0 {
                        Text(String(localized: "\(confirming) esperando o cancelamento confirmar"))
                            .typeStyle(.row).foregroundStyle(Palette.ink)
                            .accessibilityIdentifier("ordens-trocas-confirmando")
                    }
                    if checking > 0 {
                        Text(String(localized: "Conferindo \(checking) na rede…")).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                            .accessibilityIdentifier("ordens-trocas-conferindo")
                    }
                    RenewOrderList(orders: waiting, id: "ordens-trocas-lista")
                    if canSign {
                        SecondaryButton(title: String(localized: "Criar agora"), surface: .body, action: onCreateNow)
                            .accessibilityIdentifier("ordens-trocas-criar-agora")
                    }
                }
                if !stuck.isEmpty {
                    Text(String(localized: "Sem resposta da rede há mais de um dia"))
                        .typeStyle(.row).foregroundStyle(Palette.ink)
                        .padding(.top, waiting.isEmpty ? 0 : Space.sm)
                        .accessibilityIdentifier("ordens-trocas-sem-resposta")
                    ForEach(stuck) { order in
                        VStack(alignment: .leading, spacing: Space.xs) {
                            RenewOrderRow(order: order)
                            Text(String(localized: "A rede não diz se a tentativa anterior criou a ordem nova."))
                                .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                            // c-222 (pedido do dono): o botao cinza de sempre, como o "Criar agora" acima; a mesma confirmacao.
                            SecondaryButton(title: String(localized: "Desistir"), surface: .body) { givingUp = order.id }
                                .accessibilityIdentifier("ordens-trocas-desistir")
                        }
                        .padding(.vertical, Space.xxs)
                    }
                }
                if !dropped.isEmpty {
                    let count = dropped.count
                    // M4: nem toda tirada teve a antiga cancelada (ainda aberta, executada, sem prova): o titulo nao diz "canceladas".
                    Text(count == 1 ? String(localized: "1 ordem não foi renovada")
                         : String(localized: "\(count) ordens não foram renovadas"))
                        .typeStyle(.row).foregroundStyle(Palette.ink)
                        .padding(.top, waiting.isEmpty ? 0 : Space.sm)
                        .accessibilityIdentifier("ordens-trocas-tiradas")
                    let shown = allDropped ? dropped : Array(dropped.prefix(5))
                    ForEach(shown) { item in
                        VStack(alignment: .leading, spacing: Space.xs) {
                            RenewOrderRow(order: item.order)
                            HStack(spacing: Space.sm) {
                                if canSign, item.canRecreate {
                                    SecondaryButton(title: String(localized: "Criar de novo"), surface: .body) { onRecreate(item.id) }
                                        .accessibilityIdentifier("ordens-trocas-criar-de-novo")
                                }
                                SecondaryButton(title: String(localized: "Dispensar"), surface: .body) { onDismiss(item.id) }
                                    .accessibilityIdentifier("ordens-trocas-dispensar")
                            }
                        }
                        .padding(.vertical, Space.xxs)
                    }
                    if dropped.count > 5 {
                        Button { withAnimation(Motion.fade) { allDropped.toggle() } } label: {
                            Text(allDropped ? String(localized: "Ver menos") : String(localized: "Ver todas (\(dropped.count))"))
                                .typeStyle(.action).foregroundStyle(Palette.ink)
                                .frame(maxWidth: .infinity, minHeight: Height.bar, alignment: .leading)
                        }
                        .accessibilityIdentifier("ordens-trocas-ver-todas")
                    }
                }
                ForEach(Array(notices.enumerated()), id: \.offset) { index, notice in
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text(notice).typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                        if index == 0 {
                            Button(action: onNoticeSeen) {
                                Text("Entendi").typeStyle(.action).foregroundStyle(Palette.ink)
                                    .frame(minHeight: Height.bar, alignment: .leading)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading)
        }
        .padding(.bottom, Space.sm)
        .accessibilityIdentifier("ordens-trocas")
        .alert(String(localized: "Desistir desta troca?"), isPresented: Binding(get: { givingUp != nil }, set: { if !$0 { givingUp = nil } })) {
            Button(String(localized: "Desistir"), role: .destructive) {
                if let id = givingUp { onGiveUp(id) }
                givingUp = nil
            }
            Button(String(localized: "Voltar"), role: .cancel) { givingUp = nil }
        } message: {
            Text(String(localized: "A ordem antiga está cancelada. Uma tentativa anterior pode ter criado a ordem nova: confira em Ordens abertas e na Atividade antes de criar outra à mão. Só o registro desta troca sai deste iPhone; nada é enviado."))
        }
        #if DEBUG
        // `-tela ordens-trocas -estado desistir-confirmar`: a confirmacao aberta ao abrir.
        .task { if DemoContractReading.argument("-estado") == "desistir-confirmar", let first = stuck.first { givingUp = first.id } }
        #endif
    }
}
