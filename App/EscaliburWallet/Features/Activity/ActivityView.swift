import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import SwiftUI

/// O historico da carteira escolhida, compartilhado: a leitura comeca logo depois de
/// destravar (`WalletHomeView`), e a aba so mostra o que ja chegou.
///
/// Abre com o ultimo historico guardado (`CachedActivity`) e troca rede por rede conforme
/// cada uma responde. Rede que falhou agora fica com o que estava guardado, com o aviso.
///
/// So pergunta a rede que pode ter mudado (`ActivityFetch`): nunca lida, saldo diferente
/// do da ultima leitura, envio pendente, ou leitura velha (10 minutos; rede vazia, 12
/// horas). As outras ficam com o guardado. No maximo 4 redes por vez, as com saldo
/// primeiro: 26 de uma vez estouravam o limite dos provedores gratis (429 na Solana e no
/// Bitcoin, print do iPhone de 15/10/2026). Puxar para atualizar le todas.
@MainActor
@Observable
final class ActivityFeed {
    static let shared = ActivityFeed()

    private(set) var entries: [ActivityEntry] = []
    /// Redes que falharam agora (rede fora do ar, limite do provedor): vale tentar de novo.
    private(set) var failed: [Chain] = []
    /// Redes cujo historico esta versao nao le, com o motivo dito pelo motor. Tentar de
    /// novo nao muda nada, entao nao ha botao.
    private(set) var unavailable: [(chain: Chain, reason: String)] = []
    private(set) var loading = false
    private(set) var loadedOnce = false
    private(set) var suspiciousCount = 0

    enum Outcome: Sendable {
        case items([ActivityEntry])
        case unavailable(String)
        case failed
    }

    /// Redes que ainda nao responderam nesta leitura.
    private(set) var remaining = 0

    /// Esperas antes de cada nova tentativa das redes que falharam. Na abertura do app o
    /// saldo, os tokens, o mercado e o historico disparam juntos, e os provedores gratis
    /// cortam a rajada por alguns segundos (relatado no iPhone com Base, Polkadot e
    /// Solana). So o que falhar tres vezes fica no aviso.
    static let retryDelays: [Duration] = [.seconds(2), .seconds(5)]

    /// Cada rede entra na tela assim que responde, em vez de todas esperarem a mais
    /// lenta (uma varredura UTXO, um provedor no limite). Na primeira leitura a lista vai
    /// crescendo; ao atualizar uma lista que ja existe, ela so troca no fim, sem piscar.
    func load(
        _ wallet: WalletMeta?, disabled: Set<String>, session: AppSession,
        balances: [String: ChainBalance] = [:], force: Bool = false
    ) async {
        guard let wallet else { return }
        if shownWalletID != wallet.id { showCached(wallet, session: session) }
        // Leitura em andamento da mesma carteira: espera por ela em vez de comecar outra.
        if let current, currentWalletID == wallet.id {
            await current.value
            return
        }
        current?.cancel()
        // Numa tarefa propria, que a troca de aba nao cancela: antes, sair da Atividade
        // no meio cancelava os pedidos que faltavam, e as redes mais lentas (Base e
        // Ethereum pelo Blockscout) viravam "nao foi possivel ler" (print do iPhone).
        generation += 1
        let mine = generation
        let job = Task { await run(wallet, disabled: disabled, balances: balances, force: force, generation: mine, session: session) }
        current = job
        currentWalletID = wallet.id
        await job.value
        if currentWalletID == wallet.id {
            current = nil
            currentWalletID = nil
        }
    }

    /// Ao travar, ao apagar tudo e ao remover a carteira da tela: a leitura em curso para, e nada dela fica na tela nem
    /// volta ao disco (o `esquecer` do Android; revisao da decima terceira passada). `wallet` nil esquece qualquer uma.
    func forget(_ wallet: UUID? = nil) {
        // Os envios feitos aqui saem junto: travar ou apagar nao deixa endereco nenhum na memoria.
        if let wallet { sentHere[wallet] = nil; claimedReads[wallet] = nil; unsure[wallet] = nil } else { sentHere = [:]; claimedReads = [:]; unsure = [:] }
        if let wallet, wallet != shownWalletID, wallet != currentWalletID { return }
        current?.cancel()
        current = nil
        currentWalletID = nil
        generation += 1
        shownWalletID = nil
        byChain = [:]
        entries = []
        failed = []
        unavailable = []
        loading = false
        loadedOnce = false
        suspiciousCount = 0
        remaining = 0
    }

    /// Outra carteira foi escolhida (`AppSession.onWalletChange`, re-auditoria de 17/12/2026, M-B): a leitura em curso para na
    /// hora, e nada mais sai com os enderecos da anterior (as redes que faltam, as novas tentativas). O que ja tinha saido nao
    /// volta; o que a leitura parada achou nao entra na tela nem no disco. A tela fica como estava ate a leitura da nova.
    func cancelRead() {
        // O cancelamento chega ao HTTP na hora; a leitura parada diz `ended` ao sair (`run`), e o `WalletSwitchGap` conta de la
        // (auditoria de 17/12/2026, L1).
        current?.cancel()
        current = nil
        currentWalletID = nil
        generation += 1
        loading = false
        remaining = 0
    }

    private var current: Task<Void, Never>?
    private var currentWalletID: UUID?
    /// A leitura valida: uma de carteira trocada no meio termina sem mexer na tela.
    private var generation = 0
    /// A carteira cujo historico esta na tela, e ele por rede.
    private(set) var shownWalletID: UUID?
    private var byChain: [String: [ActivityEntry]] = [:]

    /// O historico guardado da carteira, na tela antes de qualquer rede responder.
    private func showCached(_ wallet: WalletMeta, session: AppSession) {
        shownWalletID = wallet.id
        let cached = (session.metadata.activityCache?[wallet.id] ?? []).compactMap(\.entry)
        byChain = Dictionary(grouping: cached, by: \.chainID)
        failed = []
        unavailable = []
        loadedOnce = !cached.isEmpty
        unsure[wallet.id] = UnsureSendLedger.entries(session, wallet: wallet.id)
        publish(failures: [], missing: [])
    }

    /// Quantas redes leem ao mesmo tempo.
    static let parallelReads = 4

    private typealias Job = (chain: Chain, account: DerivedAccount, source: any ActivitySource, usage: UTXOUsage?)

    private func run(
        _ wallet: WalletMeta, disabled: Set<String>, balances: [String: ChainBalance], force: Bool,
        generation mine: Int, session: AppSession
    ) async {
        loading = true
        defer { if generation == mine { loading = false; remaining = 0 } }
        // Logo depois de trocar de ou para uma carteira silenciosa, o primeiro pedido espera o intervalo (`WalletSwitchGap`, ate
        // 1,5 s), com a lista guardada e o carregando de sempre na tela. Parada no meio (`cancelRead`): nada sai.
        guard let pass = await WalletSwitchGap.shared.clear(for: wallet, stillWanted: { self.generation == mine }) else { return }
        defer { WalletSwitchGap.shared.ended(pass) }
        // Os envios sem resposta desta carteira perguntam a rede a cada leitura: o que confirmou ou falhou sai de
        // "Pendentes" e libera a conta sem o dono ter de abrir outro envio.
        if session.metadata.unsureSends?.contains(where: { $0.wallet == wallet.id }) == true {
            await UnsureSendLedger.prune(session, wallet: wallet.id)
            guard !Task.isCancelled, generation == mine else { return }
        }
        unsure[wallet.id] = UnsureSendLedger.entries(session, wallet: wallet.id)
        var failures: [Chain] = []
        var missing: [(chain: Chain, reason: String)] = []
        let jobs: [Job] = wallet.accounts.compactMap { account in
            guard let chain = Chain.find(account.chainID), !disabled.contains(chain.id),
                  let source = ActivitySources.source(for: chain) else { return nil }
            return (chain, account, source, wallet.utxoUsage[chain.id])
        }
        // Rede desligada ou sem conta sai da tela.
        let active = Set(jobs.map(\.chain.id))
        byChain = byChain.filter { active.contains($0.key) }
        var records = session.metadata.activityFetched?[wallet.id] ?? [:]
        let toRead = jobs.filter { job in
            force || needsRead(job.chain, record: records[job.chain.id], balance: balances[job.chain.id])
        }
        .sorted { Self.priority($0.chain, balances: balances, cached: byChain) > Self.priority($1.chain, balances: balances, cached: byChain) }
        var pending = toRead
        for attempt in 0...Self.retryDelays.count {
            if attempt > 0 { try? await Task.sleep(for: Self.retryDelays[attempt - 1]) }
            guard !Task.isCancelled, generation == mine, !pending.isEmpty else { break }
            remaining = pending.count
            failures = []
            await withTaskGroup(of: (Chain, Outcome).self) { group in
                var queue = pending[...]
                func next() {
                    // Parada (`cancelRead`, `forget`): nenhuma rede nova sai com os enderecos desta carteira.
                    guard !Task.isCancelled, let (chain, account, source, usage) = queue.popFirst() else { return }
                    group.addTask { (chain, await Self.read(source, chain: chain, account: account, usage: usage)) }
                }
                for _ in 0..<Self.parallelReads { next() }
                for await (chain, outcome) in group {
                    // Leitura trocada ou parada: as redes que faltam nao saem, e nada desta muda a tela.
                    guard generation == mine else { continue }
                    remaining -= 1
                    next()
                    switch outcome {
                    case .items(let items):
                        byChain[chain.id] = items
                        records[chain.id] = ActivityFetch(at: .now, balanceMark: ActivityFetch.mark(balances[chain.id]), empty: items.isEmpty)
                    case .unavailable(let reason):
                        byChain[chain.id] = nil
                        missing.append((chain, reason))
                    // Falhou agora: fica o que estava guardado dessa rede.
                    case .failed: failures.append(chain)
                    }
                    publish(failures: failures, missing: missing)
                }
            }
            pending = toRead.filter { job in failures.contains { $0.id == job.chain.id } }
        }
        guard !Task.isCancelled, generation == mine else { return }
        publish(failures: failures, missing: missing)
        loadedOnce = true
        guard !toRead.isEmpty else { return }
        // So a carteira que ainda existe, com o app destravado: a removida no meio da leitura, ou a de antes de apagar
        // tudo, nao volta a ter historico gravado (revisao da decima terceira passada).
        guard session.phase == .unlocked, session.metadata.wallets.contains(where: { $0.id == wallet.id }) else { return }
        let all = byChain.values.flatMap { $0 }.sorted { $0.date > $1.date }.prefix(CachedActivity.limit)
        var cache = session.metadata.activityCache ?? [:]
        cache[wallet.id] = all.map(CachedActivity.init)
        session.metadata.activityCache = cache
        var fetched = session.metadata.activityFetched ?? [:]
        fetched[wallet.id] = records
        session.metadata.activityFetched = fetched
        try? session.persist()
    }

    /// A rede precisa ser lida agora? Rede sem historico nesta versao (Plasma, X Layer, Sonic) e
    /// sempre lida: o motor responde na hora, sem rede, e o aviso dela depende disso.
    private func needsRead(_ chain: Chain, record: ActivityFetch?, balance: ChainBalance?) -> Bool {
        guard let record else { return true }
        if byChain[chain.id] == nil, !record.empty { return true }
        if ActivitySources.source(for: chain) is EVMUnavailableActivitySource { return true }
        let pending = byChain[chain.id]?.contains { if case .pending = $0.status { return true } else { return false } } ?? false
        return record.isStale(balanceMark: ActivityFetch.mark(balance), hasPending: pending)
    }

    /// Ordem de leitura: a rede com saldo, depois a com historico guardado, depois o resto.
    private static func priority(_ chain: Chain, balances: [String: ChainBalance], cached: [String: [ActivityEntry]]) -> Int {
        if balances[chain.id]?.holdings.isEmpty == false { return 2 }
        if cached[chain.id]?.isEmpty == false { return 1 }
        return 0
    }

    nonisolated private static func read(_ source: any ActivitySource, chain: Chain, account: DerivedAccount, usage: UTXOUsage?) async -> Outcome {
        do {
            return .items(try await source.history(chain: chain, account: account, usage: usage))
        } catch SendEngineError.unavailable(let reason) {
            return .unavailable(reason)
        } catch {
            return .failed
        }
    }

    /// "Todas as carteiras" (pedido do dono, 17/12/2026): o puxar le o historico de uma carteira que nao e a da tela, todas as
    /// redes dela, e grava so o guardado dela (`activityCache` e `activityFetched`, nos metadados cifrados de sempre), sem
    /// mexer na tela da Atividade. So o `AllWalletsLoader` chama, uma carteira de cada vez e so as do `sweepSet`. `current`: a
    /// leitura ainda vale (o modo, o destravado, a rodada). Devolve se leu alguma rede.
    static func readStored(_ wallet: WalletMeta, session: AppSession, current: @escaping @MainActor () -> Bool) async -> Bool {
        let disabled = session.metadata.settings.disabledChainIDs
        let jobs: [Job] = wallet.accounts.compactMap { account in
            guard let chain = Chain.find(account.chainID), !disabled.contains(chain.id),
                  let source = ActivitySources.source(for: chain) else { return nil }
            return (chain, account, source, wallet.utxoUsage[chain.id])
        }
        guard !jobs.isEmpty else { return false }
        var read: [String: [ActivityEntry]] = [:]
        var gone = Set<String>()
        await withTaskGroup(of: (Chain, Outcome).self) { group in
            var queue = jobs[...]
            func next() {
                guard !Task.isCancelled, let (chain, account, source, usage) = queue.popFirst() else { return }
                group.addTask { (chain, await Self.read(source, chain: chain, account: account, usage: usage)) }
            }
            for _ in 0..<Self.parallelReads { next() }
            for await (chain, outcome) in group {
                next()
                switch outcome {
                case .items(let items): read[chain.id] = items
                case .unavailable: gone.insert(chain.id)
                case .failed: break
                }
            }
        }
        // As guardas da leitura da tela ao gravar: a leitura ainda vale, a carteira ainda existe e nao passou a ser a da tela
        // no meio (a da tela grava pela Atividade).
        guard current(), !read.isEmpty || !gone.isEmpty, session.phase == .unlocked,
              session.metadata.wallets.contains(where: { $0.id == wallet.id }), session.selectedWallet?.id != wallet.id
        else { return false }
        // A rede que falhou agora fica com o que estava guardado dela.
        let kept = (session.metadata.activityCache?[wallet.id] ?? []).filter { read[$0.chainID] == nil && !gone.contains($0.chainID) }
        let fresh = read.values.flatMap { $0 }.map(CachedActivity.init)
        var cache = session.metadata.activityCache ?? [:]
        cache[wallet.id] = Array((kept + fresh).sorted { $0.date > $1.date }.prefix(CachedActivity.limit))
        session.metadata.activityCache = cache
        var fetched = session.metadata.activityFetched ?? [:]
        var records = fetched[wallet.id] ?? [:]
        let balances = session.metadata.balanceCache[wallet.id] ?? [:]
        for (chainID, items) in read {
            records[chainID] = ActivityFetch(at: .now, balanceMark: ActivityFetch.mark(balances[chainID]), empty: items.isEmpty)
        }
        fetched[wallet.id] = records
        session.metadata.activityFetched = fetched
        try? session.persist()
        return !read.isEmpty
    }

    /// Os envios feitos agora por este app que a leitura da rede ainda nao trouxe, por carteira: aparecem ja em "Pendentes" e
    /// saem quando a leitura traz o mesmo envio, ou depois de um dia (pedido do dono, 08/11/2026: o envio demorava a aparecer).
    /// Um dia, e nao uma hora: um Bitcoin de taxa baixa espera mais que isso, e sumir de "Pendentes" levava a enviar de novo.
    private var sentHere: [UUID: [ActivityEntry]] = [:]
    /// Na TON e na Aptos, as leituras que nao podem fechar um envio daqui, por carteira: as que ja fecharam um (uma leitura
    /// fecha um envio so, tambem nas chamadas seguintes) e as que ja estavam la quando o envio saiu (um envio igual de antes).
    /// Sai junto com o ultimo envio daqui da carteira (revisao de seguranca, 08/11/2026).
    private var claimedReads: [UUID: Set<String>] = [:]

    func noteSent(_ entry: ActivityEntry, wallet: UUID) {
        if shownWalletID == wallet, let family = entry.chain?.family, family == .ton || family == .aptos {
            claimedReads[wallet, default: []].formUnion((byChain[entry.chainID] ?? []).map(\.id))
        }
        sentHere[wallet, default: []].removeAll { $0.hash.lowercased() == entry.hash.lowercased() }
        sentHere[wallet, default: []].append(entry)
        if shownWalletID == wallet { publish(failures: failed, missing: unavailable) }
    }

    /// A rede respondeu sobre um envio feito aqui: a linha muda de situacao ate a leitura da rede trazer a de verdade.
    func settleSent(hash: String, wallet: UUID, status: ActivityEntry.Status) {
        guard let index = sentHere[wallet]?.firstIndex(where: { $0.hash.lowercased() == hash.lowercased() }),
              let old = sentHere[wallet]?[index] else { return }
        sentHere[wallet]?[index] = ActivityEntry(id: old.id, chainID: old.chainID, direction: old.direction, asset: old.asset, amount: old.amount,
                                                 counterparty: old.counterparty, date: old.date, status: status, fee: old.fee, hash: old.hash,
                                                 suspicious: false, receivedAsset: old.receivedAsset, receivedAmount: old.receivedAmount)
        if shownWalletID == wallet { publish(failures: failed, missing: unavailable) }
    }

    /// Os envios sem resposta gravados, por carteira (`UnsureSendLedger`): a linha segue em "Pendentes" depois de travar ou de o
    /// app fechar, ate a rede dizer se o envio saiu ou o prazo vencer.
    private var unsure: [UUID: [ActivityEntry]] = [:]

    func syncUnsure(_ session: AppSession, wallet: UUID) {
        unsure[wallet] = UnsureSendLedger.entries(session, wallet: wallet)
        if shownWalletID == wallet { publish(failures: failed, missing: unavailable) }
    }

    /// O envio sem resposta que a rede nunca mostrou, vencido o prazo: a linha pendente sai.
    func dropSent(hash: String, wallet: UUID) {
        guard sentHere[wallet]?.contains(where: { $0.hash.lowercased() == hash.lowercased() }) == true else { return }
        sentHere[wallet]?.removeAll { $0.hash.lowercased() == hash.lowercased() }
        if shownWalletID == wallet { publish(failures: failed, missing: unavailable) }
    }

    private func publish(failures: [Chain], missing: [(chain: Chain, reason: String)]) {
        var collected = byChain.values.flatMap { $0 }
        if let wallet = shownWalletID {
            let read = Set(collected.map { $0.hash.lowercased() })
            let day = Date.now.addingTimeInterval(-24 * 3600)
            // Cada movimentacao lida responde por um envio daqui no maximo: dois envios iguais seguidos sao duas linhas.
            var claimed = claimedReads[wallet] ?? []
            sentHere[wallet] = sentHere[wallet]?.filter { local in
                guard !read.contains(local.hash.lowercased()), local.date > day else { return false }
                // So pelo hash: a regra de valor escondia um envio diferente de mesmo valor (dois pagamentos de 100 USDT seguidos).
                // Na TON e na Aptos, o hash que a leitura traz nao e o do envio: o mesmo envio pela rede, ativo, valor, destino e
                // hora, de uma leitura que nao e suspeita (revisao de seguranca, 08/11/2026).
                guard let chain = local.chain, chain.family == .ton || chain.family == .aptos,
                      let to = local.counterparty, let key = Address.canonicalRecipient(to, chain: chain) else { return true }
                let match = collected.first { item in
                    !claimed.contains(item.id) && item.chainID == local.chainID && item.direction == .sent && !item.suspicious
                        && item.asset?.id == local.asset?.id && item.amount == local.amount
                        && item.date >= local.date.addingTimeInterval(-120) && item.date <= local.date.addingTimeInterval(24 * 3600)
                        && item.counterparty.flatMap { Address.canonicalRecipient($0, chain: chain) } == key
                }
                guard let match else { return true }
                claimed.insert(match.id)
                return false
            }
            claimedReads[wallet] = sentHere[wallet]?.isEmpty == false ? claimed : nil
            collected += sentHere[wallet] ?? []
            // A que a memoria ou a leitura da rede ja mostra nao repete.
            let shown = Set(collected.map { $0.hash.lowercased() })
            collected += (unsure[wallet] ?? []).filter { !shown.contains($0.hash.lowercased()) }
        }
        suspiciousCount = collected.filter(\.suspicious).count
        entries = collected.filter { !$0.suspicious }.sorted { $0.date > $1.date }
        failed = failures.sorted { $0.name < $1.name }
        unavailable = missing.sorted { $0.chain.name < $1.chain.name }
    }
}

/// Uma linha da Atividade e a carteira dela. Fora de "Todas as carteiras", sem carteira (a da tela).
struct WalletActivity: Identifiable, Hashable {
    let wallet: UUID?
    let entry: ActivityEntry
    /// A mesma movimentacao em duas carteiras do dono (uma envia, a outra recebe) sao duas linhas.
    var id: String { "\(wallet?.uuidString ?? "")|\(entry.id)" }
}

/// "Todas as carteiras" (pedido do dono, 17/12/2026): a Atividade de todas juntas, montada so do que o app ja tem. A carteira
/// de baixo do modo entra com a leitura da tela (`ActivityFeed`), as outras com o ultimo historico guardado de cada uma
/// (`metadata.activityCache`, nos metadados cifrados) e os envios sem resposta delas (`UnsureSendLedger`). Montar a lista nao
/// consulta endereco nenhum: so o puxar le as outras, pelas regras do saldo (`AllWalletsLoader`, docs/seguranca.md 5.7).
enum ActivityMerge {
    struct Result {
        var items: [WalletActivity] = []
        var suspicious = 0
    }

    /// Junta por data, a mais nova primeiro (empate: a ordem das carteiras). `live`: a leitura da tela da carteira de baixo, ou
    /// nil quando a tela ainda mostra outra (entra o guardado dela). A transferencia entre duas carteiras do dono aparece uma
    /// vez em cada uma, como em cada Atividade.
    static func build(wallets: [WalletMeta], underlying: UUID?, live: [ActivityEntry]?, liveSuspicious: Int = 0,
                      cached: [UUID: [ActivityEntry]], unsure: [UUID: [ActivityEntry]]) -> Result {
        var result = Result()
        var rank: [UUID: Int] = [:]
        for (index, wallet) in wallets.enumerated() {
            rank[wallet.id] = index
            if wallet.id == underlying, let live {
                result.items += live.map { WalletActivity(wallet: wallet.id, entry: $0) }
                result.suspicious += liveSuspicious
                continue
            }
            let stored = cached[wallet.id] ?? []
            result.suspicious += stored.filter(\.suspicious).count
            let shown = stored.filter { !$0.suspicious }
            let hashes = Set(shown.map { $0.hash.lowercased() })
            let open = (unsure[wallet.id] ?? []).filter { !hashes.contains($0.hash.lowercased()) }
            result.items += (shown + open).map { WalletActivity(wallet: wallet.id, entry: $0) }
        }
        result.items.sort { a, b in
            if a.entry.date != b.entry.date { return a.entry.date > b.entry.date }
            let ra = a.wallet.flatMap { rank[$0] } ?? 0, rb = b.wallet.flatMap { rank[$0] } ?? 0
            return ra != rb ? ra < rb : a.entry.id < b.entry.id
        }
        return result
    }

    /// As carteiras nunca lidas neste aparelho (sem historico guardado nem registro de leitura): a lista nao tem linhas delas,
    /// e uma linha no alto diz quais. A de baixo do modo e lida pela tela.
    static func neverRead(wallets: [WalletMeta], underlying: UUID?, cached: [UUID: [CachedActivity]]?,
                          fetched: [UUID: [String: ActivityFetch]]?) -> [WalletMeta] {
        wallets.filter { wallet in
            wallet.id != underlying && cached?[wallet.id] == nil && (fetched?[wallet.id]?.isEmpty ?? true)
        }
    }

    /// A linha e de uma carteira que nao e a aberta (`selectedWallet`, a de baixo do modo): nada dela e consultado na rede, nem a
    /// conferencia do recebimento nem a logo pelo contrato (re-auditoria de 17/12/2026, M-A e L-A). Sem carteira (fora do modo):
    /// a da tela, a aberta.
    nonisolated static func notOpen(_ wallet: UUID?, selected: UUID?) -> Bool {
        guard let wallet else { return false }
        return wallet != selected
    }

    /// A lista de agora, do que o app ja tem.
    @MainActor
    static func current(session: AppSession, feed: ActivityFeed) -> Result {
        let underlying = session.selectedWallet?.id
        let wallets = session.metadata.wallets
        let stored = session.metadata.activityCache ?? [:]
        let cached = Dictionary(uniqueKeysWithValues: wallets.map { ($0.id, (stored[$0.id] ?? []).compactMap(\.entry)) })
        let unsure = Dictionary(uniqueKeysWithValues: wallets.map { ($0.id, UnsureSendLedger.entries(session, wallet: $0.id)) })
        let live = feed.shownWalletID == underlying && underlying != nil ? feed.entries : nil
        return build(wallets: wallets, underlying: underlying, live: live, liveSuspicious: feed.suspiciousCount,
                     cached: cached, unsure: unsure)
    }
}

/// H1: Atividade.
struct ActivityView: View {
    @Environment(AppSession.self) private var session
    @Environment(Router.self) private var router
    @Environment(Portfolio.self) private var portfolio
    @Environment(\.openURL) private var openURL
    @Environment(ToastCenter.self) private var toasts
    private var feed: ActivityFeed { .shared }
    private var loader: AllWalletsLoader { .shared }
    @State private var receiving = false
    /// Quantas movimentacoes ja concluidas aparecem: 20 por vez, mais 20 ao chegar no fim.
    @State private var visibleCount = 20

    /// "Todas as carteiras": a Atividade de todas juntas (pedido do dono, 17/12/2026).
    private var merged: Bool { session.allWalletsMode }

    /// As linhas da tela: a carteira da tela, ou todas juntas no modo, cada uma com a carteira dela.
    private var list: ActivityMerge.Result {
        if merged { return ActivityMerge.current(session: session, feed: feed) }
        return ActivityMerge.Result(items: feed.entries.map { WalletActivity(wallet: nil, entry: $0) }, suspicious: feed.suspiciousCount)
    }

    private func pending(_ items: [WalletActivity]) -> [WalletActivity] {
        items.filter { if case .pending = $0.entry.status { return true }; return false }
    }

    private func done(_ items: [WalletActivity]) -> [WalletActivity] {
        items.filter { if case .pending = $0.entry.status { return false }; return true }
    }

    private func grouped(_ items: [WalletActivity]) -> [(String, [WalletActivity])] {
        let calendar = Calendar(identifier: .gregorian)
        let done = self.done(items).prefix(visibleCount)
        var order: [String] = []
        var groups: [String: [WalletActivity]] = [:]
        for item in done {
            let entry = item.entry
            let title: String
            if calendar.isDateInToday(entry.date) { title = String(localized: "Hoje") }
            else if calendar.isDateInYesterday(entry.date) { title = String(localized: "Ontem") }
            // De outro ano, o ano junto: sem ele, 27/10 de dois anos caiam no mesmo grupo (caca de bugs de
            // 27/10/2026).
            else if calendar.isDate(entry.date, equalTo: .now, toGranularity: .year) {
                title = entry.date.formatted(.dateTime.day().month(.wide).locale(Fmt.locale))
            } else {
                title = entry.date.formatted(.dateTime.day().month(.wide).year().locale(Fmt.locale))
            }
            if groups[title] == nil { order.append(title) }
            groups[title, default: []].append(item)
        }
        return order.map { ($0, groups[$0] ?? []) }
    }

    /// Sem nada na lista e lendo pela primeira vez: o carregando no meio da tela.
    private func loadingFirstTime(_ items: [WalletActivity]) -> Bool { items.isEmpty && (feed.loading || !feed.loadedOnce) }

    var body: some View {
        let list = self.list
        let items = list.items
        let pendingItems = self.pending(items)
        let doneCount = self.done(items).count
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    TabTitle(String(localized: "Atividade"))
                    if merged { mergedHeader }

                    if !feed.failed.isEmpty {
                        RefreshNotice(chains: Self.names(feed.failed), retry: { Task { await reload(force: true) } })
                            .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                    }

                    if items.isEmpty {
                        if loadingFirstTime(items) {
                            // O carregando fica por cima da lista, no meio da tela (abaixo).
                            Color.clear.frame(height: 1)
                        } else {
                            empty
                                .frame(maxWidth: .infinity)
                                .containerRelativeFrame(.vertical, alignment: .center) { length, _ in length * 0.8 }
                        }
                    }

                    if !pendingItems.isEmpty {
                        section(String(localized: "Pendentes"), pendingItems)
                    }
                    if feed.loading, !items.isEmpty, feed.remaining > 0 {
                        HStack(spacing: Space.xs) {
                            ProgressView().controlSize(.small).tint(Palette.inkSoft)
                            Text(feed.remaining == 1 ? "Lendo mais 1 rede" : "Lendo mais \(feed.remaining) redes")
                                .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                        }
                        .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                    }
                    ForEach(grouped(items), id: \.0) { title, rows in
                        section(title, rows)
                    }
                    if doneCount > visibleCount {
                        // Chegar ao fim da lista ja traz as proximas 20; o botao fica para
                        // quem navega pelo VoiceOver.
                        SecondaryButton(title: String(localized: "Mostrar mais")) { visibleCount += 20 }
                            .padding(.horizontal, Space.gutter).padding(.top, Space.md)
                            .onAppear { visibleCount += 20 }
                    }

                    // Redes sem historico publico: uma linha so, e so se esta carteira tem
                    // saldo nelas. Para quem nao usa essas redes, nao ha o que avisar.
                    if !unavailableWithBalance.isEmpty {
                        VStack(alignment: .leading, spacing: Space.sm) {
                            Text("O histórico de \(Self.names(unavailableWithBalance)) não aparece aqui: nenhum serviço gratuito publica o histórico dessas redes sem cadastro. O saldo aparece na Carteira, e o histórico completo, no explorador da rede.")
                                .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                                .fixedSize(horizontal: false, vertical: true)
                            ForEach(unavailableWithBalance, id: \.id) { chain in
                                if let address = session.selectedWallet?.account(chain)?.address, let url = chain.explorerURL(address: address) {
                                    Button { openURL(url) } label: {
                                        HStack(spacing: Space.xs) {
                                            NetworkBadge(chain: chain, size: 20, ring: Palette.body)
                                            Text("Ver o histórico no \(chain.explorerName)").typeStyle(.note).fontWeight(.semibold).foregroundStyle(Palette.ink)
                                            Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                                        }
                                        .padding(.horizontal, Space.sm).frame(height: 36)
                                        .background(Capsule().fill(Palette.rail))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.horizontal, Space.gutter).padding(.top, Space.lg)
                    }

                    if list.suspicious > 0 {
                        Text(list.suspicious == 1
                             ? "1 recebimento suspeito escondido. São envios de valor zero ou de tokens fora da lista, muitas vezes de endereços parecidos com os seus."
                             : "\(list.suspicious) recebimentos suspeitos escondidos. São envios de valor zero ou de tokens fora da lista, muitas vezes de endereços parecidos com os seus.")
                            .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                            .padding(.horizontal, Space.gutter).padding(.top, Space.lg)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.bottom, Space.xl)
            }
            .refreshable { if merged { await pullAll() } else { await reload(force: true) } }
            .overlay {
                if loadingFirstTime(items) {
                    ActivityLoading(chains: session.selectedWallet?.accounts.compactMap { Chain.find($0.chainID) } ?? [])
                        .frame(maxWidth: .infinity)
                        .allowsHitTesting(false)
                }
            }
            .background(Palette.void.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .statusBarBackdrop()
            // O detalhe na carteira da linha (no modo, a de cada movimentacao), e nao na escolhida.
            .navigationDestination(for: WalletActivity.self) { item in ActivityDetailView(entry: item.entry, walletID: item.wallet) }
        }
        .task(id: session.selectedWallet?.id) { visibleCount = 20; await reload() }
        // O aviso das redes sem historico depende do saldo: quem abre direto na
        // Atividade ainda nao carregou a carteira.
        .task(id: session.selectedWallet?.id) { await portfolio.ensureLoaded(session.selectedWallet, session: session) }
        .sheet(isPresented: $receiving) { ReceiveSheet(preselected: nil) }
    }

    /// "Stellar", "Stellar e Dogecoin", "Stellar, Dogecoin e mais 2 redes".
    /// So no build de teste: as ultimas falhas de rede, para o print do iPhone dizer o
    /// motivo (limite do provedor, tempo esgotado). Na distribuicao, nada.
    static var debugDetail: String? {
        #if DEBUG
        // Os indexadores de historico primeiro: sao eles que a Atividade le.
        let history = ["blockscout", "routescan", "explorer", "novasama", "solana", "vibestation", "trongrid", "toncenter", "tonapi", "horizon", "koios", "fastnear", "aptos", "sui", "ripple", "xrpl"]
        let recent = NetworkDiagnostics.shared.recent()
        let sorted = recent.filter { line in history.contains { line.contains($0) } } + recent.filter { line in !history.contains { line.contains($0) } }
        return sorted.isEmpty ? nil : "Teste: " + sorted.prefix(12).joined(separator: "; ")
        #else
        return nil
        #endif
    }

    static func names(_ chains: [Chain]) -> String {
        let names = chains.map(\.name)
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2, 3: return names.formatted(.list(type: .and).locale(Fmt.locale))
        default: return String(localized: "\(names[0]), \(names[1]) e mais \(names.count - 2) redes")
        }
    }

    /// O alto da Atividade de todas: de quem e a lista, o progresso do puxar, e uma linha so com as carteiras nunca lidas.
    @ViewBuilder
    private var mergedHeader: some View {
        let never = ActivityMerge.neverRead(wallets: session.metadata.wallets, underlying: session.selectedWallet?.id,
                                            cached: session.metadata.activityCache, fetched: session.metadata.activityFetched)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Space.xs) {
                Text("Todas as carteiras").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                if loader.running {
                    ProgressView().tint(Palette.inkMuted).scaleEffect(0.7)
                    Text("Lendo \(loader.position) de \(loader.count)").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                }
            }
            if !never.isEmpty {
                Text("Sem \(ListFormatter.localizedString(byJoining: never.map(\.name))): abra a carteira para ler")
                    .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("atividade-nunca-lidas")
            }
        }
        .padding(.horizontal, Space.gutter)
        .accessibilityIdentifier("atividade-todas")
    }

    /// O puxar da Atividade de todas: as mesmas regras do puxar do saldo (`AllWalletsLoader`, so as do `sweepSet`, uma de
    /// cada vez). Com uma silenciosa por baixo do modo, so ela, a da tela, e o motivo.
    private func pullAll() async {
        switch loader.sweep(session: session, portfolio: portfolio, activity: true) {
        case .silentUnderlying:
            toasts.show(String(localized: "Com esta carteira aberta, as outras não são lidas agora."), kind: .info)
            await reload(force: true)
        case .nothingToRead:
            await reload(force: true)
        case .started, .refused:
            break
        }
    }

    /// Ao abrir, so o que pode ter mudado; ao puxar ou tentar de novo, todas as redes.
    private func reload(force: Bool = false) async {
        await feed.load(session.selectedWallet, disabled: session.metadata.settings.disabledChainIDs, session: session,
                        balances: portfolio.balances, force: force)
    }

    private func section(_ title: String, _ items: [WalletActivity]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).typeStyle(.heading).foregroundStyle(Palette.ink)
                .padding(.horizontal, Space.gutter).padding(.top, Space.lg).padding(.bottom, Space.xs)
            ForEach(items) { item in
                NavigationLink(value: item) {
                    ActivityRow(entry: item.entry, currency: session.currency, hidden: session.metadata.settings.hideBalances,
                                wallet: item.wallet.flatMap { id in session.metadata.wallets.first { $0.id == id } },
                                storedLogoOnly: ActivityMerge.notOpen(item.wallet, selected: session.selectedWallet?.id))
                }
                .buttonStyle(RowStyle())
            }
        }
    }

    private var unavailableWithBalance: [Chain] {
        feed.unavailable.map(\.chain).filter { chain in
            portfolio.balance(chain)?.holdings.contains { !$0.amount.isZero } ?? false
        }
    }

    private var empty: some View {
        VStack(spacing: 0) {
            ActivityEmptyArt(height: 230)
            VStack(spacing: Space.sm) {
                Text("Sua atividade aparece aqui").typeStyle(.title).foregroundStyle(Palette.ink)
                Text("Envios, recebimentos, trocas e ordens, cada um com o seu status.")
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)
            .padding(.top, Space.md)
            // No modo, o Receber pede a carteira na Carteira; aqui, nao.
            if session.selectedWallet?.isObserveOnly != true, !merged {
                PrimaryButton(title: String(localized: "Receber")) { receiving = true }.padding(.top, Space.lg)
            }
        }
        .padding(.horizontal, Space.gutter)
    }
}

struct ActivityRow: View {
    let entry: ActivityEntry
    let currency: Fmt.Currency
    var hidden = false
    /// Em "Todas as carteiras", a carteira da movimentacao: o icone pequeno e o nome, embaixo.
    var wallet: WalletMeta? = nil
    /// A linha de uma carteira que nao e a aberta: so a logo embarcada ou guardada (`CoinLogo.storedOnly`, L-A).
    var storedLogoOnly = false

    private var title: String {
        let symbol = entry.asset?.symbol ?? entry.chain?.nativeSymbol ?? ""
        switch entry.direction {
        case .sent: return String(localized: "Enviado · \(symbol)")
        case .received: return String(localized: "Recebido · \(symbol)")
        case .swap: return entry.receivedAsset.map { String(localized: "Troca · \(symbol) por \($0.symbol)") } ?? String(localized: "Troca · \(symbol)")
        case .approval: return String(localized: "Autorização · \(symbol)")
        case .order: return String(localized: "Ordem · \(symbol)")
        case .other: return entry.chain?.name ?? ""
        }
    }

    private var subtitle: String {
        let time = entry.date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).locale(Fmt.locale))
        switch entry.status {
        case .pending(let detail): return detail ?? String(localized: "Aguardando confirmação")
        case .failed: return String(localized: "Falhou")
        case .confirmed:
            // Troca: o que saiu fica embaixo; o que entrou vai a direita.
            if entry.direction == .swap, entry.receivedAsset != nil, let asset = entry.asset, !hidden {
                return "\(Fmt.minus)\(Fmt.crypto(entry.amount, decimals: asset.decimals, symbol: asset.symbol, style: .list)) · \(time)"
            }
            guard let counterparty = entry.counterparty else { return time }
            let preposition = entry.direction == .received ? "De" : String(localized: "Para")
            return "\(preposition) \(Fmt.address(counterparty, chain: entry.chain)) · \(time)"
        }
    }

    var body: some View {
        HStack(spacing: Space.sm) {
            // O logo da moeda com a bolinha da rede; a direcao esta no titulo e no sinal.
            // A logo da rede so quando a entrada e da moeda dela (sem ativo): token sem id (custom) fica com as letras, e
            // nunca com o losango do ETH (revisao de seguranca, 23/11/2026; o mesmo do nucleo do Android).
            CoinLogo(coingeckoID: entry.suspicious ? nil : (entry.asset == nil ? entry.chain?.coingeckoID : entry.asset?.coingeckoID),
                     symbol: entry.asset?.symbol ?? entry.chain?.nativeSymbol ?? "", size: 40, network: entry.chain,
                     unverified: entry.asset?.origin != nil || entry.suspicious,
                     logoAsset: entry.asset?.origin != nil && !entry.suspicious ? entry.asset : nil, suspicious: entry.suspicious,
                     storedOnly: storedLogoOnly)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1).minimumScaleFactor(0.7)
                Text(subtitle).typeStyle(.note).foregroundStyle(isFailed ? Palette.down : Palette.inkSoft).lineLimit(1)
                if let wallet {
                    HStack(spacing: 4) {
                        WalletGlyph(id: wallet.id, size: 16, selected: true, passphrase: wallet.hasPassphrase, cold: wallet.isCold)
                        Text(verbatim: wallet.name).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1)
                    }
                    .padding(.top, 2)
                    .accessibilityIdentifier("atividade-carteira-\(wallet.name)")
                }
            }
            Spacer(minLength: Space.sm)
            if entry.direction == .swap, let received = entry.receivedAsset, let amount = entry.receivedAmount {
                Text(hidden ? Redaction.short : ((isFailed ? "" : "+") + Fmt.crypto(amount, decimals: received.decimals, symbol: received.symbol, style: .list)))
                    .typeStyle(.row)
                    .foregroundStyle(isFailed ? Palette.inkMuted : Palette.up)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .strikethrough(isFailed)
            } else if let fee = entry.onlyFee, let chain = entry.chain {
                Text(hidden ? Redaction.short : (Fmt.minus + Fmt.crypto(fee, decimals: chain.nativeDecimals, symbol: chain.nativeSymbol, style: .list)))
                    .typeStyle(.row)
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            } else if let asset = entry.asset, !entry.amount.isZero {
                Text(hidden ? Redaction.short : (sign + Fmt.crypto(entry.amount, decimals: asset.decimals, symbol: asset.symbol, style: .list)))
                    .typeStyle(.row)
                    .foregroundStyle(isFailed ? Palette.inkMuted : (entry.direction == .received ? Palette.up : Palette.ink))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .strikethrough(isFailed)
            }
        }
        .padding(.horizontal, Space.gutter)
        .padding(.vertical, wallet == nil ? 0 : Space.xs)
        .frame(minHeight: Height.row)
        .contentShape(Rectangle())
    }

    private var isFailed: Bool { if case .failed = entry.status { return true }; return false }
    /// Sem sinal quando nada se moveu: valor zero, ou transacao que falhou.
    private var sign: String {
        guard !entry.amount.isZero, !isFailed else { return "" }
        return entry.direction == .received ? "+" : (entry.direction == .sent ? Fmt.minus : "")
    }
}

extension ActivityEntry {
    /// Chamada sem valor (autorizacao, revogacao, interacao com contrato): da conta so saiu
    /// a taxa da rede, e e ela que a lista e o detalhe mostram no lugar de "0 BNB" (pedido
    /// do dono, 17/10/2026). Nil quando algo se moveu ou quando a taxa nao veio.
    var onlyFee: BigUInt? {
        guard amount.isZero, direction != .swap, direction != .received, let fee, !fee.isZero else { return nil }
        return fee
    }
}

/// A moeda do topo do detalhe gira no eixo vertical como uma moeda jogada, como o selo de
/// ordem criada (pedido do dono, 17/10/2026): duas voltas rapidas ao abrir e, depois, uma
/// volta devagar de tempos em tempos. O verso mostra a mesma moeda, sem o espelho do giro.
/// Com "reduzir movimento", fica parada.
struct CoinSpin: ViewModifier {
    var delay: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var angle: Double = 0

    func body(content: Content) -> some View {
        content
            .modifier(CoinSpinFace(angle: angle))
            .task {
                guard !reduceMotion else { return }
                try? await Task.sleep(for: .seconds(0.15 + delay))
                withAnimation(.timingCurve(0.2, 0.8, 0.25, 1, duration: 1.5)) { angle += 720 }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(4.5))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 1.1)) { angle += 360 }
                }
            }
    }
}

/// O giro quadro a quadro: o verso desfaz o espelho pelo angulo de cada quadro, nao pelo
/// angulo final da animacao.
private struct CoinSpinFace: ViewModifier, @preconcurrency Animatable {
    var angle: Double

    var animatableData: Double {
        get { angle }
        set { angle = newValue }
    }

    func body(content: Content) -> some View {
        let facing = cos(angle * .pi / 180) >= 0
        content
            .scaleEffect(x: facing ? 1 : -1, y: 1)
            .rotation3DEffect(.degrees(angle), axis: (x: 0, y: 1, z: 0), anchor: .center, perspective: 0.45)
    }
}

/// H2: detalhe da transacao.
struct ActivityDetailView: View {
    @Environment(ToastCenter.self) private var toasts
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    let entry: ActivityEntry
    /// A carteira da movimentacao (a Atividade de "Todas as carteiras"); nil: a da tela.
    var walletID: UUID? = nil
    /// Recebimento EVM conferido em dois RPCs (auditoria 3, M2). Nil: ainda nao.
    @State private var check: Check?
    /// "Anular" o envio da Escalibur Cold na Solana que ainda pode entrar.
    @State private var voiding = false
    private var loader: AllWalletsLoader { .shared }

    /// A carteira da movimentacao: a da linha tocada, nunca a escolhida no lugar dela (pedido do dono, 17/12/2026). Removida,
    /// nenhuma: nada se confere nem se assina por ela.
    private var wallet: WalletMeta? {
        guard let walletID else { return session.selectedWallet }
        return session.metadata.wallets.first { $0.id == walletID }
    }

    /// A linha e de outra carteira que nao a aberta (a Atividade de "Todas as carteiras"): o detalhe nao consulta a rede por ela
    /// (re-auditoria de 17/12/2026, M-A e L-A). So a carteira aberta e consultada (docs/seguranca.md, 5.7).
    private var notOpen: Bool { ActivityMerge.notOpen(walletID, selected: session.selectedWallet?.id) }

    /// O envio sem resposta da fria na Solana, com o nonce ainda valido (`SendLookup.stillValid`): a carteira fria dona dele.
    private var voidable: (wallet: WalletMeta, account: DerivedAccount)? {
        guard entry.direction == .sent, case .pending = entry.status, entry.chainID == Chain.solana.id,
              let record = session.metadata.unsureSends?.first(where: {
                  "enviado-\($0.chainID)-\($0.hash)" == entry.id && $0.context?.hasPrefix("nonce:") == true && $0.seen == true
                      && (walletID == nil || $0.wallet == walletID)
              }),
              let wallet = session.metadata.wallets.first(where: { $0.id == record.wallet }), wallet.isCold,
              let account = wallet.account(.solana), account.address == record.address
        else { return nil }
        return (wallet, account)
    }

    /// `notOpen`: a linha e de uma carteira que nao e a aberta, e nada e conferido (M-A).
    enum Check: Equatable { case checking, confirmed(UInt64), notFound, mismatch, unverifiable, failed, notOpen }

    /// O "Para" de um envio pode ser copiado so quando este app mesmo enviou para ele (`sentTo`, gravado no envio que passou
    /// pelas conferencias do destino), confirmado e sem marca de suspeito (pedido do dono, 08/11/2026). Um envio falso do
    /// envenenamento (transferencia de valor zero "da sua carteira" para um parecido) nunca passou por aqui, e nao copia: copiar
    /// do historico e o golpe (secao 4.10). O "De" de quem mandou nunca copia.
    private var copyableRecipient: String? {
        guard entry.direction == .sent, !entry.suspicious, entry.status == .confirmed, let to = entry.counterparty, let chain = entry.chain,
              let sent = session.metadata.sentTo[entry.chainID], let key = Address.canonicalRecipient(to, chain: chain),
              // Nunca o endereco de uma conta deste iPhone com outra chave no controle (revisao de seguranca de 15/11/2026).
              session.markedOwner(of: to, on: chain) == nil else { return nil }
        // A mesma conta pela identidade da rede (caixa, forma crua ou amigavel da TON), e o que vai para a area de transferencia e
        // o endereco que o envio gravou, nao o texto do indexador (revisao de seguranca, 08/11/2026).
        return sent.first { Address.canonicalRecipient($0, chain: chain) == key }
    }

    /// Recebimento numa rede EVM, que o indexador mostrou: confere na rede.
    private var verifiable: Bool {
        entry.direction == .received && entry.chain?.family == .evm && entry.status == .confirmed
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Space.lg) {
                hero
                facts
                if let counterparty = entry.counterparty {
                    // Sem botao de copiar, salvo o "Para" de um envio deste app: endereco do historico pode ser isca (secao 4.10).
                    VStack(alignment: .leading, spacing: Space.xs) {
                        HStack {
                            Text(entry.direction == .received ? "De" : "Para").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                            Spacer()
                            if let recipient = copyableRecipient {
                                Button {
                                    Pasteboard.copyAddress(recipient)
                                    // Nas redes com tag ou memo, ela nao vai junto: o deposito numa corretora sem ela fica sem dono.
                                    toasts.show(entry.chain.map { $0.destinationTag != .none } == true
                                                ? String(localized: "Endereço copiado. A tag ou o memo não vai junto: confira com quem recebe.")
                                                : String(localized: "Endereço copiado"))
                                } label: {
                                    Image(systemName: "doc.on.doc").font(.system(size: 14, weight: .medium)).foregroundStyle(Palette.inkSoft)
                                        .frame(width: Height.touch, height: 28).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Copiar endereço")
                                .accessibilityIdentifier("copiar-para")
                            }
                        }
                        // Com o copiar, a tela mostra o que vai ser copiado: na TON, o indexador traz a forma crua, e o envio, a amigavel.
                        AddressBlocks(address: copyableRecipient ?? counterparty)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Space.base)
                    .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
                }
                identifier
                if voidable != nil {
                    VStack(alignment: .leading, spacing: Space.sm) {
                        Text("Este envio foi assinado na Escalibur Cold e ainda pode entrar na rede. Para anular, faça outro envio desta conta: o app monta um envio mínimo para a própria conta.")
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        SecondaryButton(title: String(localized: "Anular este envio")) { startVoid() }
                            .accessibilityIdentifier("fria-anular-solana")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.sm)
            .padding(.bottom, Space.xl)
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $voiding) {
            if let target = voidable {
                ColdSolanaVoid(wallet: target.wallet, account: target.account) { voiding = false }
            }
        }
    }

    /// O que se moveu: o logo grande (na troca, o que saiu e o que entrou), o tipo, o
    /// valor e a situacao.
    private var hero: some View {
        VStack(spacing: Space.xs) {
            if entry.direction == .swap, let asset = entry.asset, let received = entry.receivedAsset {
                HStack(spacing: Space.sm) {
                    logo(asset, size: 56).modifier(CoinSpin())
                    Image(systemName: "arrow.forward").font(.system(size: 15, weight: .bold)).foregroundStyle(Palette.inkMuted)
                    logo(received, size: 56).modifier(CoinSpin(delay: 0.25))
                }
                .padding(.bottom, Space.xs)
            } else {
                logo(entry.asset, size: 72)
                    .modifier(CoinSpin())
                    .padding(Space.sm)
                    .background(Circle().fill(Palette.body))
                    .padding(.bottom, Space.xxs)
            }
            HStack(spacing: Space.xs) {
                Text(kind).typeStyle(.row).foregroundStyle(Palette.inkSoft)
                if entry.suspicious { TokenBadge(.suspicious) }
            }
            if entry.direction == .swap, let asset = entry.asset, let received = entry.receivedAsset, let amount = entry.receivedAmount {
                Text("+" + Fmt.crypto(amount, decimals: received.decimals, symbol: received.symbol, style: .full))
                    .typeStyle(.figure).foregroundStyle(isFailed ? Palette.inkMuted : Palette.up)
                    .strikethrough(isFailed)
                Text("por \(Fmt.crypto(entry.amount, decimals: asset.decimals, symbol: asset.symbol, style: .full))")
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft)
            } else if let fee = entry.onlyFee, let chain = entry.chain {
                Text(Fmt.minus + Fmt.crypto(fee, decimals: chain.nativeDecimals, symbol: chain.nativeSymbol, style: .full))
                    .typeStyle(.figure).foregroundStyle(Palette.ink)
                Text("Só a taxa da rede: nenhum valor saiu da conta").typeStyle(.body).foregroundStyle(Palette.inkSoft)
            } else if let asset = entry.asset {
                Text(sign + Fmt.crypto(entry.amount, decimals: asset.decimals, symbol: asset.symbol, style: .full))
                    .typeStyle(.figure)
                    .foregroundStyle(isFailed ? Palette.inkMuted : (entry.direction == .received ? Palette.up : Palette.ink))
                    .strikethrough(isFailed)
                if let fiat = todayValue(of: asset, entry.amount) {
                    Text("≈ \(fiat) hoje").typeStyle(.body).foregroundStyle(Palette.inkSoft)
                }
            }
            status
                .task { await verify() }
                .padding(.top, Space.xs)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.top, Space.sm)
    }

    /// Moeda, rede (com o logo de cada uma), data e taxa.
    private var facts: some View {
        VStack(spacing: 0) {
            if entry.direction != .swap, let asset = entry.asset {
                factRow(String(localized: "Moeda")) {
                    logo(asset, size: 22, badge: false)
                    Text(verbatim: asset.name).typeStyle(.row).foregroundStyle(Palette.ink)
                }
            }
            if let chain = entry.chain {
                factRow(String(localized: "Rede")) {
                    NetworkBadge(chain: chain, size: 22, ring: .clear)
                    Text(verbatim: chain.name).typeStyle(.row).foregroundStyle(Palette.ink)
                }
            }
            factRow(String(localized: "Data")) {
                Text(entry.date.formatted(.dateTime.day().month(.abbreviated).year().hour().minute().locale(Fmt.locale)))
                    .typeStyle(.row).foregroundStyle(Palette.ink)
            }
            if let fee = entry.fee, let chain = entry.chain {
                factRow(String(localized: "Taxa da rede")) {
                    Text(Fmt.crypto(fee, decimals: chain.nativeDecimals, symbol: chain.nativeSymbol, style: .full))
                        .typeStyle(.row).foregroundStyle(Palette.ink)
                }
            }
        }
        .padding(.horizontal, Space.base)
        .padding(.vertical, Space.xs)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
    }

    /// O identificador da transacao, para copiar ou abrir no explorador da rede.
    private var identifier: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Identificador").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                .padding(.top, Space.base)
            Text(verbatim: entry.hash).typeStyle(.monoSmall).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, Space.xxs)
                .padding(.bottom, Space.xs)
            Button {
                Pasteboard.copyAddress(entry.hash)
                toasts.show(String(localized: "Identificador copiado."))
            } label: {
                actionRow(String(localized: "Copiar"), systemImage: "doc.on.doc")
            }
            .buttonStyle(.plain)
            if let chain = entry.chain, let url = chain.explorerURL(tx: entry.hash) {
                Link(destination: url) {
                    actionRow(String(localized: "Ver no \(chain.explorerName)"), systemImage: "arrow.up.right")
                }
            }
        }
        .padding(.horizontal, Space.base)
        .padding(.bottom, Space.xxs)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
    }

    private var kind: String {
        switch entry.direction {
        case .sent: return String(localized: "Enviado")
        case .received: return String(localized: "Recebido")
        case .swap: return String(localized: "Troca")
        case .approval: return String(localized: "Autorização")
        case .order: return String(localized: "Ordem")
        case .other: return String(localized: "Transação")
        }
    }

    private var isFailed: Bool { if case .failed = entry.status { return true }; return false }
    private var sign: String {
        guard !entry.amount.isZero, !isFailed else { return "" }
        return entry.direction == .received ? "+" : (entry.direction == .sent ? Fmt.minus : "")
    }

    /// Quanto vale hoje, so para moeda da lista: token de fora pode ter preco de isca.
    private func todayValue(of asset: Asset, _ amount: BigUInt) -> String? {
        guard asset.origin == nil, !entry.suspicious, !amount.isZero, !isFailed, let price = portfolio.price(of: asset) else { return nil }
        return Fmt.fiat(Fmt.double(amount, decimals: asset.decimals) * price, session.currency)
    }

    @ViewBuilder
    private func logo(_ asset: Asset?, size: CGFloat, badge: Bool = true) -> some View {
        let unverified = asset?.origin != nil || entry.suspicious
        CoinLogo(coingeckoID: entry.suspicious ? nil : (asset == nil ? entry.chain?.coingeckoID : asset?.coingeckoID), symbol: asset?.symbol ?? entry.chain?.nativeSymbol ?? "",
                 size: size, network: badge ? entry.chain : nil, ringColor: Palette.body, unverified: unverified,
                 logoAsset: unverified && !entry.suspicious ? asset : nil, storedOnly: notOpen)
            .overlay(alignment: .bottomTrailing) {
                if badge, let chain = entry.chain, isETHAwayFromHome(asset) {
                    NetworkBadge(chain: chain, size: size * 0.4, ring: Palette.body)
                        .offset(x: size * 0.08, y: size * 0.08)
                }
            }
    }

    /// O CoinLogo trata ETH na Base ou na Arbitrum como moeda nativa, sem selo; no
    /// detalhe a rede aparece sempre, menos na Ethereum.
    private func isETHAwayFromHome(_ asset: Asset?) -> Bool {
        guard let chain = entry.chain, asset == nil || asset?.coingeckoID == chain.coingeckoID else { return false }
        return chain.coingeckoID == Chain.ethereum.coingeckoID && chain.id != Chain.ethereum.id
    }

    private func factRow<Content: View>(_ label: String, @ViewBuilder value: () -> Content) -> some View {
        HStack(spacing: Space.xs) {
            Text(label).typeStyle(.body).foregroundStyle(Palette.inkSoft)
            Spacer(minLength: Space.sm)
            value()
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .frame(minHeight: Height.rowCompact)
    }

    private func actionRow(_ title: String, systemImage: String) -> some View {
        HStack(spacing: Space.sm) {
            Text(title).typeStyle(.row).foregroundStyle(Palette.ink)
            Spacer(minLength: Space.sm)
            Image(systemName: systemImage).font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.inkSoft)
        }
        .frame(minHeight: Height.rowCompact)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var status: some View {
        if verifiable {
            // O indexador e um so: "Confirmada" so depois de dois RPCs mostrarem o valor
            // chegando a esta conta.
            switch check {
            case .confirmed(let confirmations):
                // Sem o fundo do selo, em cinza (pedido do dono, 18/10/2026).
                Label(confirmations > 1 ? String(localized: "Conferida na rede, \(Fmt.grouped(Double(confirmations), fractionDigits: 0)) confirmações") : String(localized: "Conferida na rede"),
                      systemImage: "checkmark")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .labelStyle(.titleAndIcon)
            case .notFound:
                StatusBadge(kind: .pending, text: String(localized: "Segundo o indexador. A rede ainda não mostra esta transação"))
            case .mismatch:
                StatusBadge(kind: .failed, text: String(localized: "A rede não confirma este recebimento"))
            case .unverifiable:
                StatusBadge(kind: .pending, text: String(localized: "Segundo o indexador. Chegou por transação interna, que o recibo não mostra"))
            case .failed:
                StatusBadge(kind: .pending, text: String(localized: "Segundo o indexador. Não deu para conferir na rede agora"))
            case .notOpen:
                StatusBadge(kind: .pending, text: String(localized: "Segundo o indexador. Abra a carteira para conferir na rede."))
            case .checking, nil:
                StatusBadge(kind: .pending, text: String(localized: "Segundo o indexador. Conferindo na rede"))
            }
        } else {
            switch entry.status {
            case .pending(let detail): StatusBadge(kind: .pending, text: detail ?? String(localized: "Pendente"))
            case .confirmed:
                // Recebimento fora da EVM: o "confirmada" vem de um indexador so, e a tela diz isso
                // (o golpe do "ja te paguei" com um indexador comprometido; auditoria de 31/10/2026).
                StatusBadge(kind: .done, text: entry.direction == .received
                            ? String(localized: "Confirmada, segundo o indexador") : String(localized: "Confirmada"))
            case .failed(let reason): StatusBadge(kind: .failed, text: reason ?? String(localized: "Falhou"))
            }
        }
    }

    private func verify() async {
        guard verifiable, check == nil else { return }
        let entry = entry
        let result = await Self.verification(entry: entry, wallet: wallet, walletID: walletID, selected: session.selectedWallet?.id,
                                             started: { check = .checking }) { chain, owner, contract in
            // Logo depois de uma troca de ou para uma silenciosa, so depois do intervalo (`WalletSwitchGap`).
            guard let open = wallet, let pass = await WalletSwitchGap.shared.clear(for: open) else { return nil }
            defer { WalletSwitchGap.shared.ended(pass) }
            return await Task {
                try? await EVMReader.shared.verifyIncoming(chain: chain, hash: entry.hash, owner: owner, contract: contract, amount: entry.amount)
            }.value
        }
        if let result { check = result }
    }

    /// "Anular este envio" (re-auditoria de 17/12/2026, L-D): o anular le a rede e assina pela fria dona do envio. Quando ela
    /// nao e a aberta (a Atividade de "Todas as carteiras"), passa a ser antes, com as guardas da linha das ordens da soma
    /// (travado, removida), e o modo sai; so entao a tela do anular abre. A troca para as leituras em curso, e a primeira da
    /// fria espera o intervalo (`WalletSwitchGap`): nada a esperar aqui.
    private func startVoid() {
        guard let target = voidable else { return }
        if target.wallet.id != session.selectedWallet?.id {
            guard session.phase == .unlocked, session.metadata.wallets.contains(where: { $0.id == target.wallet.id }) else { return }
            if target.wallet.silentWallet { loader.cancel() }
            session.select(target.wallet)
            guard session.selectedWallet?.id == target.wallet.id, !session.allWalletsMode else { return }
            portfolio.show(session.selectedWallet, session: session)
        }
        voiding = true
    }

    /// A conferencia do recebimento EVM na rede (auditoria 3, M2), so para a carteira aberta (re-auditoria de 17/12/2026, M-A): a
    /// linha de outra carteira da Atividade de "Todas as carteiras" nao manda o hash dela a RPC nenhum, e diz `notOpen`. `read`
    /// e a consulta (`EVMReader.verifyIncoming`); nil: nada a conferir (sem conta EVM nesta carteira).
    static func verification(
        entry: ActivityEntry, wallet: WalletMeta?, walletID: UUID?, selected: UUID?, started: () -> Void = {},
        read: (Chain, EVMAddress, EVMAddress?) async -> EVMReader.IncomingCheck?
    ) async -> Check? {
        if ActivityMerge.notOpen(walletID, selected: selected) { return .notOpen }
        guard let chain = entry.chain, let text = wallet?.account(chain)?.address, let owner = try? EVMAddress(text) else { return nil }
        started()
        var contract: EVMAddress?
        if case .token(let address) = entry.asset?.kind { contract = try? EVMAddress(address.lowercased()) }
        if entry.asset?.kind != .native, contract == nil { return .unverifiable }
        switch await read(chain, owner, contract) {
        case .confirmed(let confirmations): return .confirmed(confirmations)
        case .notFound: return .notFound
        case .mismatch: return .mismatch
        case .unverifiable: return .unverifiable
        case nil: return .failed
        }
    }

}

/// Enquanto o historico chega: as redes da carteira acendendo uma de cada vez, no meio
/// da tela. Com Reduzir Movimento, parado.
struct ActivityLoading: View {
    let chains: [Chain]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shown: [Chain] { Array(chains.prefix(7)) }

    var body: some View {
        VStack(spacing: Space.md) {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { timeline in
                let phase = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate / 1.6
                HStack(spacing: -8) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, chain in
                        let wave = (sin((phase - Double(index) / Double(max(shown.count, 1))) * 2 * .pi) + 1) / 2
                        NetworkBadge(chain: chain, size: 36, ring: Palette.void)
                            .scaleEffect(reduceMotion ? 1 : 0.9 + 0.12 * wave)
                            .opacity(reduceMotion ? 1 : 0.45 + 0.55 * wave)
                            .zIndex(wave)
                    }
                }
            }
            VStack(spacing: Space.xxs) {
                Text("Lendo o histórico").typeStyle(.row).foregroundStyle(Palette.ink)
                Text(chains.count > 1 ? String(localized: "\(chains.count) redes, cada uma direto dos provedores públicos.") : String(localized: "Direto dos provedores públicos da rede."))
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, Space.gutter)
        .accessibilityElement(children: .combine)
    }
}

/// Rede que nao respondeu agora: uma linha, sem cartao. O que estava guardado dela
/// continua na lista. No build de teste, o motivo tecnico fica atras de um toque.
private struct RefreshNotice: View {
    let chains: String
    let retry: () -> Void
    @State private var details = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                Text("\(chains) não atualizou agora. Mostrando o que já estava salvo.")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Space.xs)
                Button(action: retry) {
                    Text("Tentar de novo").typeStyle(.note).fontWeight(.semibold).foregroundStyle(Palette.ink)
                }
                .buttonStyle(.plain)
            }
            #if DEBUG
            if let detail = ActivityView.debugDetail {
                Button { details.toggle() } label: {
                    Text(details ? detail : "Ver detalhe técnico").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                        .multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain)
            }
            #endif
        }
    }
}
