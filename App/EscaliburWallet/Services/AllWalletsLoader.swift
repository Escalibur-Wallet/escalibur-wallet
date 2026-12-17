import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation
import Observation

/// O puxar para atualizar de "Todas as carteiras": le os saldos de novo, uma carteira de cada vez, com 1,5 s entre uma e
/// outra, e grava so o cache de saldo de cada uma (`Metadata.balanceCache`), com as mesmas guardas da leitura da Carteira
/// (`Portfolio.read`). Entrar no modo nao le nada: so este gesto le.
///
/// So as carteiras que o aviso de recebimento ja le juntas (`ReceiptAccounts.all`): as do dono que assinam e nao sao
/// silenciosas. A com passphrase, a fria e a de so observar nunca entram aqui: ler uma delas junto com as outras, do mesmo IP,
/// deixaria o provedor ligar uma a outra, pior ainda a de base e a com passphrase dela. Elas sao lidas quando abertas, como
/// sempre. A leitura para ao travar, ao sair do modo, a qualquer troca de carteira e antes de a escolha do Enviar e do Receber
/// abrir uma carteira com passphrase.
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
    /// As carteiras abertas embaixo de "Ativos" (a seta do cabecalho): lembrado so ate travar, nunca gravado.
    var showsWallets = false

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
        showsWallets = false
    }

    /// Comeca a leitura, se ainda nao esta correndo. Volta na hora: o progresso aparece na tela ("Lendo 2 de 4").
    func sweep(session: AppSession, portfolio: Portfolio) {
        guard !running, session.phase == .unlocked, session.allWalletsMode, !HTTPClient.shared.isQuiet else { return }
        let underlying = session.selectedWallet
        // A carteira silenciosa por baixo do modo ainda sendo lida: as outras nao saem logo atras dela, do mesmo IP.
        if let underlying, underlying.silentWallet, portfolio.loading { return }
        let now = Date()
        let candidates = Self.sweepSet(session.metadata.wallets)
        let targets = candidates.filter { wallet in
            if wallet.id == underlying?.id { return true }
            return !Self.readRecently(session.metadata.balanceCache[wallet.id], now: now)
        }
        generation &+= 1
        let generation = generation
        guard !targets.isEmpty else {
            // Nada a ler: so os precos, que nao levam endereco nenhum.
            Task { await portfolio.refreshQuotes(underlying, session: session) }
            return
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
                    // A de baixo do modo e a da tela: a leitura dela e a da Carteira, que grava pelas guardas de sempre.
                    readUnderlying = true
                    await portfolio.refresh(wallet, session: session, force: false)
                } else if await self.read(wallet, session: session, generation: generation) {
                    self.failed.remove(wallet.id)
                } else if self.stillCurrent(generation, session) {
                    self.failed.insert(wallet.id)
                }
            }
            if !readUnderlying, self.stillCurrent(generation, session) {
                await portfolio.refreshQuotes(session.selectedWallet, session: session)
            }
        }
    }

    private func stillCurrent(_ generation: Int, _ session: AppSession) -> Bool {
        !Task.isCancelled && self.generation == generation && session.phase == .unlocked && session.allWalletsMode
            && !HTTPClient.shared.isQuiet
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
        guard !targets.isEmpty else { return true }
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
