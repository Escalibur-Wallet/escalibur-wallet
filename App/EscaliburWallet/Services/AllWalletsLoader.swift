import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation
import Observation

/// O puxar para atualizar de "Todas as carteiras": le os saldos de novo, uma carteira de cada vez, com 1,5 s entre uma e
/// outra, e grava so o cache de saldo de cada uma (`Metadata.balanceCache`), com as mesmas guardas da leitura da Carteira
/// (`Portfolio.read`). Entrar no modo nao le nada: so este gesto le.
///
/// So as do dono que assinam e nao sao silenciosas (`sweepSet`). Lidas uma depois da outra, do mesmo IP, elas podem ser
/// ligadas entre si pelo provedor: e o preco deste gesto, dito em docs/seguranca.md, 5.7. (O aviso de recebimento tambem le
/// carteiras juntas, mas so quando o dono liga e so as com copia conferida: este puxar nao depende dele.) A com passphrase, a
/// fria e a de so observar nunca entram: ler uma delas junto com as outras deixaria o provedor ligar uma a outra, pior ainda a
/// de base e a com passphrase dela. Com uma silenciosa ou uma de so observar por baixo do modo, o puxar nao le carteira
/// nenhuma, so os precos (auditoria de 17/12/2026, M1; re-auditoria, L-B): o trafego dela (historico, fila de nonces,
/// conferencia do dia, ordens) sai do mesmo IP. Com a leitura do saldo da carteira de baixo correndo, o puxar nao comeca. A
/// leitura para na hora ao travar, ao sair do modo, a qualquer troca de carteira e antes de a escolha do Enviar e do Receber
/// abrir uma carteira com passphrase; abrir uma silenciosa nunca espera por ela (`WalletSwitchGap`, abaixo). O puxar da Atividade de todas passa por aqui, pelas mesmas regras (`sweep(activity:)`).
@MainActor
@Observable
final class AllWalletsLoader {
    static let shared = AllWalletsLoader()

    /// A leitura esta correndo.
    private(set) var running = false
    /// A carteira sendo lida agora, e quantas desta leitura ja foram (1 e a primeira).
    private(set) var reading: UUID?
    private(set) var position = 0
    private(set) var count = 0
    /// As carteiras cuja ultima leitura daqui nao trouxe rede nenhuma (so nesta abertura do app).
    private(set) var failed: Set<UUID> = []
    /// As redes de cada carteira que a ultima leitura daqui nao leu (fora as vazias conhecidas): a soma diz qual (auditoria de
    /// 17/12/2026, L5). So nesta abertura do app.
    private(set) var unreadChains: [UUID: [String]] = [:]

    /// O que o puxar fez.
    enum SweepOutcome: Equatable {
        /// A leitura comecou.
        case started
        /// Nada a ler (todas lidas ha pouco): so os precos.
        case nothingToRead
        /// A carteira por baixo do modo e silenciosa ou de so observar (fora do `sweepSet`): nenhuma carteira e lida, so os
        /// precos dela (quem chama pede e diz por que).
        case silentUnderlying
        /// Travado, fora do modo, no modo silencioso do app, ja lendo, ou com a leitura do saldo da carteira de baixo correndo.
        case refused
    }

    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    /// A pausa entre uma carteira e a proxima.
    static let pause: Duration = .milliseconds(1_500)
    /// A carteira lida ha menos disto fica de fora (a regra da Carteira, `Portfolio.automaticInterval`).
    nonisolated static let recentInterval: TimeInterval = 60

    /// As carteiras que esta leitura pode consultar juntas. Uma regra so, com teste: as que assinam (frase sem passphrase) e
    /// nao sao silenciosas (`WalletMeta.silentWallet`: com passphrase, quente ou fria, e toda fria). A de so observar nao assina.
    nonisolated static func sweepSet(_ wallets: [WalletMeta]) -> [WalletMeta] {
        wallets.filter { $0.signs && !$0.silentWallet }
    }

    /// A carteira foi lida ha menos de `recentInterval` (a rede lida mais recente do cache dela).
    nonisolated static func readRecently(_ balances: [String: ChainBalance]?, now: Date) -> Bool {
        guard let last = balances?.values.map(\.fetchedAt).max() else { return false }
        return now.timeIntervalSince(last) < recentInterval
    }

    /// Para a leitura em curso: nada mais e lido nem gravado por ela.
    func cancel() {
        // O cancelamento chega ao HTTP na hora (`HTTPClient`: a tarefa cancelada cancela o pedido no ar e nao comeca outro): o
        // ultimo pedido da carteira sendo lida e agora, e o intervalo de `WalletSwitchGap` conta daqui.
        if running { WalletSwitchGap.shared.ended(reading) }
        generation &+= 1
        job?.cancel()
        job = nil
        running = false
        reading = nil
        position = 0
        count = 0
    }

    /// Travou ou apagou tudo: alem de parar, esquece o que soube nesta abertura.
    func forget() {
        cancel()
        failed = []
        unreadChains = [:]
    }

    /// O puxar nao le carteira nenhuma quando a de baixo do modo nao entra na leitura conjunta (`sweepSet`): a silenciosa
    /// (auditoria de 17/12/2026, M1) e a de so observar (re-auditoria, L-B), cujo trafego sai do mesmo IP que as outras.
    nonisolated static func refusesSweep(underlying: WalletMeta?) -> Bool {
        underlying.map { $0.silentWallet || !$0.signs } ?? false
    }

    /// O historico de uma carteira foi lido ha menos de `recentInterval` (a rede lida mais recente dela).
    nonisolated static func activityReadRecently(_ records: [String: ActivityFetch]?, now: Date) -> Bool {
        guard let last = records?.values.map(\.at).max() else { return false }
        return now.timeIntervalSince(last) < recentInterval
    }

    /// As carteiras que o puxar le agora: as do `sweepSet`, fora as lidas ha pouco (a de baixo do modo entra sempre). Uma regra
    /// so para o saldo e para a Atividade.
    @MainActor
    static func targets(session: AppSession, activity: Bool, now: Date) -> [WalletMeta] {
        let underlying = session.selectedWallet?.id
        return sweepSet(session.metadata.wallets).filter { wallet in
            if wallet.id == underlying { return true }
            return activity ? !activityReadRecently(session.metadata.activityFetched?[wallet.id], now: now)
                : !readRecently(session.metadata.balanceCache[wallet.id], now: now)
        }
    }

    /// Comeca a leitura, se ainda nao esta correndo. Volta na hora: o progresso aparece na tela ("Lendo 2 de 4"). `activity`:
    /// o puxar da Atividade de todas (pedido do dono, 17/12/2026), pelas mesmas regras: le o historico, e nao o saldo, de cada
    /// carteira e grava so o guardado dela (`ActivityFeed.readStored`).
    @discardableResult
    func sweep(session: AppSession, portfolio: Portfolio, activity: Bool = false) -> SweepOutcome {
        guard !running, session.phase == .unlocked, session.allWalletsMode, !HTTPClient.shared.isQuiet else { return .refused }
        let underlying = session.selectedWallet
        // Auditoria de 17/12/2026, M1: com a silenciosa por baixo do modo, nenhuma outra carteira e lida, em momento nenhum (o
        // trafego dela, e nao so a leitura do saldo, sai do mesmo IP). Antes so a leitura dela em curso segurava o puxar.
        if Self.refusesSweep(underlying: underlying) { return .silentUnderlying }
        // A leitura do saldo da carteira de baixo ainda corre (re-auditoria de 17/12/2026, L-B): o puxar nao comeca por cima
        // dela; o progresso dela ja esta na tela.
        if portfolio.loading { return .refused }
        let targets = Self.targets(session: session, activity: activity, now: Date())
        generation &+= 1
        let generation = generation
        guard !targets.isEmpty else {
            // Nada a ler: so os precos, que nao levam endereco nenhum.
            if !activity { Task { await portfolio.refreshQuotes(underlying, session: session) } }
            return .nothingToRead
        }
        running = true
        count = targets.count
        position = 0
        job = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == generation {
                    self.running = false
                    self.reading = nil
                    self.job = nil
                }
            }
            var readUnderlying = false
            for (index, wallet) in targets.enumerated() {
                guard self.stillCurrent(generation, session) else { return }
                if index > 0 {
                    try? await Task.sleep(for: Self.pause)
                    guard self.stillCurrent(generation, session) else { return }
                }
                self.position = index + 1
                self.reading = wallet.id
                if wallet.id == session.selectedWallet?.id {
                    // A de baixo do modo e a da tela: a leitura dela e a da Carteira (ou a da Atividade), que grava pelas guardas
                    // de sempre.
                    readUnderlying = true
                    if activity {
                        await ActivityFeed.shared.load(wallet, disabled: session.metadata.settings.disabledChainIDs, session: session,
                                                       balances: portfolio.balances, force: true)
                    } else {
                        await portfolio.refresh(wallet, session: session, force: false)
                    }
                } else {
                    // Logo depois de uma silenciosa, o intervalo de `WalletSwitchGap` antes do primeiro pedido desta.
                    guard await WalletSwitchGap.shared.clear(for: wallet, stillWanted: { self.stillCurrent(generation, session) })
                    else { return }
                    if activity {
                        _ = await ActivityFeed.readStored(wallet, session: session) { self.stillCurrent(generation, session) }
                    } else if await self.read(wallet, session: session, generation: generation) {
                        self.failed.remove(wallet.id)
                    } else if self.stillCurrent(generation, session) {
                        self.failed.insert(wallet.id)
                    }
                    WalletSwitchGap.shared.ended(wallet.id)
                }
            }
            if !activity, !readUnderlying, self.stillCurrent(generation, session) {
                await portfolio.refreshQuotes(session.selectedWallet, session: session)
            }
        }
        return .started
    }

    private func stillCurrent(_ generation: Int, _ session: AppSession) -> Bool {
        !Task.isCancelled && self.generation == generation && session.phase == .unlocked && session.allWalletsMode
            && !HTTPClient.shared.isQuiet
    }

    /// As redes desta leitura que nao foram lidas agora, e que a soma diz (auditoria de 17/12/2026, L5): as que nao responderam
    /// (fora a vazia conhecida, como na Carteira) e as que responderam com um token da lista nao lido, mostrado com o ultimo
    /// saldo (`ChainBalance.carried`, re-auditoria, L-C; a `Portfolio.unreadChains` da Carteira). nil: nenhuma.
    nonisolated static func unread(targets: [String], fresh: [String: ChainBalance], known: [String: ChainBalance]) -> [String]? {
        let list = targets.filter { id in
            guard let balance = fresh[id] else { return !Portfolio.knownEmpty(known[id]) }
            return !(balance.carried ?? []).isEmpty
        }
        return list.isEmpty ? nil : list
    }

    /// Le uma carteira que nao e a da tela, rede por rede, como a Carteira (as redes ligadas, a vazia lida ha menos de 5
    /// minutos fica com o zero guardado), e grava so o cache dela. Devolve se leu alguma rede.
    private func read(_ wallet: WalletMeta, session: AppSession, generation: Int) async -> Bool {
        let disabled = session.metadata.settings.disabledChainIDs
        let known = session.metadata.balanceCache[wallet.id] ?? [:]
        let now = Date()
        let targets: [(Chain, [String])] = wallet.accounts.compactMap { account in
            guard let chain = Chain.find(account.chainID), !disabled.contains(chain.id) else { return nil }
            if Portfolio.knownEmpty(known[chain.id]), let read = known[chain.id]?.fetchedAt,
               now.timeIntervalSince(read) < Portfolio.emptyChainInterval {
                return nil
            }
            return (chain, Portfolio.addresses(for: account, chain: chain, usage: wallet.utxoUsage[chain.id]))
        }
        guard !targets.isEmpty else {
            unreadChains[wallet.id] = nil
            return true
        }
        let custom = session.metadata.customTokens
        var fresh: [String: ChainBalance] = [:]
        await withTaskGroup(of: (Chain, ChainBalance?).self) { group in
            var queue = targets[...]
            func next() {
                guard !Task.isCancelled, let (chain, addresses) = queue.popFirst() else { return }
                group.addTask {
                    let balance = try? await BalanceService.shared.balance(chain: chain, addresses: addresses, custom: custom)
                    return (chain, balance)
                }
            }
            for _ in 0..<Portfolio.parallelReads { next() }
            for await (chain, balance) in group {
                next()
                if let balance = balance?.carryingUnread(from: known[chain.id]) { fresh[chain.id] = balance }
            }
        }
        if stillCurrent(generation, session) {
            unreadChains[wallet.id] = Self.unread(targets: targets.map(\.0.id), fresh: fresh, known: known)
        }
        // As guardas da Carteira ao gravar (`Portfolio.read`): a leitura ainda e a de agora, o app esta destravado, a carteira
        // ainda existe, e nao passou a ser a da tela no meio (a leitura da tela grava a dela).
        guard stillCurrent(generation, session), !fresh.isEmpty,
              session.metadata.wallets.contains(where: { $0.id == wallet.id }), session.selectedWallet?.id != wallet.id
        else { return false }
        var merged = session.metadata.balanceCache[wallet.id] ?? [:]
        for (id, balance) in fresh { merged[id] = balance }
        session.metadata.balanceCache[wallet.id] = merged
        try? session.persist()
        return true
    }
}

/// O intervalo na troca de carteira (pedido do dono, 17/12/2026, depois da re-auditoria): abrir uma carteira silenciosa (com
/// passphrase ou fria) nunca espera a leitura da anterior terminar. A troca cancela as leituras da anterior (o saldo, o
/// historico e o puxar: `onWalletChange`, `AllWalletsLoader.cancel`), e o cancelamento chega ao HTTP na hora. Para o trafego
/// das duas nao sair colado do mesmo IP, o primeiro pedido da carteira nova espera `interval` (1,5 s, a pausa do puxar entre
/// uma carteira e outra) contados do ultimo pedido da anterior, terminado ou cancelado. Vale na troca para uma silenciosa e na
/// troca a partir de uma; entre duas que nao sao silenciosas, nenhuma espera. Os pedidos ja entregues nao voltam.
///
/// Cada leitura da carteira aberta passa por `clear` antes do primeiro pedido (o saldo, os precos por contrato, o historico,
/// a conferencia do recebimento, a leitura de cada carteira do puxar, a logo baixada), e diz `ended` quando termina ou para.
/// Durante a espera, a tela mostra o saldo guardado com o carregando de sempre.
@MainActor
final class WalletSwitchGap {
    static let shared = WalletSwitchGap()

    /// A distancia entre o ultimo pedido de uma carteira e o primeiro da seguinte, quando uma delas e silenciosa.
    nonisolated static let interval: TimeInterval = 1.5

    /// O relogio e a espera: trocados no teste, sem dormir de verdade.
    var now: @MainActor () -> Date = { Date() }
    var sleep: @MainActor (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(for: .milliseconds(Int((seconds * 1_000).rounded(.up))))
    }
    /// A carteira aberta (a RootView liga): o `settle` de quem nao sabe a carteira (a logo baixada) espera por ela.
    var selected: @MainActor () -> WalletMeta? = { nil }

    /// A ultima carteira que pediu algo a rede, e se e silenciosa.
    private(set) var lastWallet: (id: UUID, silent: Bool)?
    /// O ultimo pedido de cada carteira: comecando (`clear`), terminado ou cancelado (`ended`).
    private var lastTraffic: [UUID: Date] = [:]

    /// A leitura desta carteira terminou ou foi cancelada agora.
    func ended(_ wallet: UUID?) {
        guard let wallet else { return }
        lastTraffic[wallet] = now()
    }

    /// Quanto falta para `wallet` poder pedir: zero na mesma carteira, entre duas nao silenciosas, ou passado o intervalo.
    func remaining(before wallet: WalletMeta) -> TimeInterval {
        guard let last = lastWallet, last.id != wallet.id, last.silent || wallet.silentWallet,
              let end = lastTraffic[last.id] else { return 0 }
        return max(0, end.addingTimeInterval(Self.interval).timeIntervalSince(now()))
    }

    /// Espera o intervalo, se houver, e marca `wallet` como a que pede agora. Falso: a tarefa foi cancelada ou a leitura nao
    /// vale mais (`stillWanted`) durante a espera, e nada deve sair.
    func clear(for wallet: WalletMeta, stillWanted: @MainActor () -> Bool = { true }) async -> Bool {
        var wait = remaining(before: wallet)
        while wait > 0 {
            await sleep(wait)
            guard !Task.isCancelled, stillWanted() else { return false }
            // Um cancelamento da anterior no meio da espera move o fim dela: conta de novo.
            wait = remaining(before: wallet)
        }
        guard !Task.isCancelled, stillWanted() else { return false }
        lastWallet = (wallet.id, wallet.silentWallet)
        lastTraffic[wallet.id] = now()
        return true
    }

    /// Para o pedido que nao sabe de qual carteira e (a logo baixada): conta como da carteira aberta.
    func settle() async -> Bool {
        guard let wallet = selected() else { return !Task.isCancelled }
        return await clear(for: wallet)
    }

    /// Travou ou apagou tudo (nil), ou a carteira saiu: nada dela fica na memoria.
    func forget(_ wallet: UUID? = nil) {
        guard let wallet else {
            lastTraffic = [:]
            lastWallet = nil
            return
        }
        lastTraffic[wallet] = nil
        if lastWallet?.id == wallet { lastWallet = nil }
    }
}
