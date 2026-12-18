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
        // O cancelamento chega ao HTTP na hora (`HTTPClient`: a tarefa cancelada cancela o pedido no ar e nao comeca outro). A
        // leitura parada diz `ended` ao sair (auditoria de 17/12/2026, L1), e o intervalo de `WalletSwitchGap` conta de la.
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
                    guard let pass = await WalletSwitchGap.shared.clear(for: wallet, stillWanted: { self.stillCurrent(generation, session) })
                    else { return }
                    // Em toda saida, a parada no meio tambem (auditoria de 17/12/2026, L1).
                    defer { WalletSwitchGap.shared.ended(pass) }
                    if activity {
                        _ = await ActivityFeed.readStored(wallet, session: session) { self.stillCurrent(generation, session) }
                    } else if await self.read(wallet, session: session, generation: generation) {
                        self.failed.remove(wallet.id)
                    } else if self.stillCurrent(generation, session) {
                        self.failed.insert(wallet.id)
                    }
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
/// a conferencia do recebimento, a leitura de cada carteira do puxar, a logo baixada, a checagem das ordens acompanhadas), e
/// diz `ended` quando termina ou para, em toda saida (`defer`). Durante a espera, a tela mostra o saldo guardado com o
/// carregando de sempre.
///
/// Auditoria de 17/12/2026, L1: o intervalo contava do COMECO de uma leitura da anterior que a troca nao cancelou (o `clear`
/// marcava a hora, e ela seguia pedindo). Agora cada carteira tem a conta das leituras no ar (`clear` soma, `ended` tira), e a
/// nova espera a anterior chegar a zero e mais o intervalo; com um teto (`ceiling`, contado do comeco da espera), para um
/// `ended` que faltasse nunca prender a carteira nova.
@MainActor
final class WalletSwitchGap {
    static let shared = WalletSwitchGap()

    /// A distancia entre o ultimo pedido de uma carteira e o primeiro da seguinte, quando uma delas e silenciosa.
    nonisolated static let interval: TimeInterval = 1.5
    /// O mais que a nova espera uma leitura da anterior ainda no ar (L1).
    nonisolated static let ceiling: TimeInterval = 10
    /// De quanto em quanto a espera olha de novo uma leitura da anterior ainda no ar.
    nonisolated static let poll: TimeInterval = 0.25

    /// O relogio e a espera: trocados no teste, sem dormir de verdade.
    var now: @MainActor () -> Date = { Date() }
    var sleep: @MainActor (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(for: .milliseconds(Int((seconds * 1_000).rounded(.up))))
    }
    /// A carteira aberta (a RootView liga): o `settle` de quem nao sabe a carteira (a logo baixada) espera por ela.
    var selected: @MainActor () -> WalletMeta? = { nil }

    /// A licenca de uma leitura que saiu (`clear`): o `ended` dela leva esta, e nao so a carteira. `generation` e a do `forget` de
    /// quando ela saiu: depois de um travar, de um apagar tudo ou de a carteira sair, o `ended` dela nao vale mais nada (L-6).
    struct Pass: Sendable, Equatable {
        let wallet: UUID
        let generation: Int
        /// Auditoria de 17/12/2026, L1: se a carteira e silenciosa. O `ended` de uma licenca de antes de um `forget` tira da conta
        /// sem id (`anonymousInFlight`), e a hora sem id que ele grava diz se era de uma silenciosa.
        var silent = false
        /// Auditoria de 18/12/2026, F2: o numero desta licenca (sobe a cada `enter`). A dispensa do teto vale so para as licencas
        /// que estavam no ar quando ela foi dada (`waivedThrough`); a que sai depois conta de novo.
        var serial = 0
    }

    /// A ultima carteira que pediu algo a rede, e se e silenciosa.
    private(set) var lastWallet: (id: UUID, silent: Bool)?
    /// O ultimo pedido de cada carteira: comecando (`clear`), terminado ou cancelado (`ended`).
    private var lastTraffic: [UUID: Date] = [:]
    /// Quantas leituras de cada carteira estao no ar: o `clear` que deixou sair soma uma, o `ended` tira uma (L1).
    private(set) var inFlight: [UUID: Int] = [:]
    /// Se cada carteira que pediu algo e silenciosa (L-6: a espera olha todas, e nao so a ultima).
    private var silent: [UUID: Bool] = [:]
    /// Sobe a cada `forget` (L-6): o `ended` de uma leitura de antes nao regrava a hora dela nem tira de uma conta aberta depois.
    private(set) var generation = 0
    /// A geracao do ultimo `forget()` de tudo, e a do ultimo `forget(carteira)` de cada uma: a licenca mais velha que isso nao
    /// vale. O `forget` de uma carteira nao derruba a licenca das outras (a leitura delas segue contando).
    private var forgotAll = 0
    private var forgot: [UUID: Int] = [:]
    /// Auditoria de 17/12/2026, item 3: o que o `forget` sabia, sem a carteira. O travar e o apagar tudo esqueciam tudo, e a
    /// carteira removida, a dela: destravar depressa em outra, ou cair numa silenciosa depois de remover, lia na hora. Agora,
    /// se uma carteira esquecida tinha leitura no ar ou trafego ha menos de `interval`, fica uma hora sem id (a do `forget`,
    /// com leitura no ar; senao, a do ultimo trafego) e se alguma delas era silenciosa. Conta em `remaining` como a de uma
    /// outra carteira: para qualquer silenciosa, e para todas quando a esquecida era silenciosa.
    private(set) var anonymous: (at: Date, silent: Bool)?
    /// Auditoria de 17/12/2026, L1: as leituras e os envios no ar das carteiras esquecidas (o travar, o apagar tudo, a carteira
    /// removida), sem a carteira. Antes o `forget` apagava a conta, e um envio ainda no ar depois do travar nao era mais
    /// esperado. O `ended` de uma licenca de antes tira daqui e grava a hora sem id; acima de zero, conta como leitura no ar
    /// (com o mesmo teto) para qualquer silenciosa, e para todas quando alguma delas era silenciosa (`anonymousBusySilent`).
    ///
    /// Auditoria 6 de 18/12/2026, I7: pelo numero de cada licenca (`Pass.serial`), e nao mais um contador: o segundo `ended` da
    /// mesma licenca de antes de um `forget` nao tira a de outra.
    private var anonymousPasses: Set<Int> = []
    var anonymousInFlight: Int { anonymousPasses.count }
    private var anonymousBusySilent = false
    /// Auditoria de 17/12/2026, L2: as carteiras (e a conta sem id) por quem uma espera ja chegou ao teto. Um envio, o lote ou a
    /// espera da etapa 2 seguram a conta por minutos, e cada leitura de uma silenciosa esperava os 10 s inteiros de novo. Ate a
    /// conta delas chegar a zero, so o intervalo de 1,5 s conta.
    ///
    /// Auditoria de 18/12/2026, F2: a dispensa so vale para o que estava no ar quando a espera chegou ao teto. Antes ficava ate a
    /// conta chegar a zero, e a leitura de W que comecava DEPOIS (de volta a W, com o envio longo ainda no ar) nao era mais
    /// esperada por uma silenciosa. Agora cada carteira guarda o maior numero de licenca dispensado (`waivedThrough`), e so as
    /// licencas no ar com numero maior seguram a espera (com o teto de 10 s de novo).
    private var waivedThrough: [UUID: Int] = [:]
    /// As licencas no ar de cada carteira, pelo numero (`Pass.serial`).
    private var passes: [UUID: Set<Int>] = [:]
    /// O numero da proxima licenca.
    private var nextSerial = 0
    /// As carteiras com alguma dispensa do teto valendo (para os testes e o `forget`).
    var waitedOut: Set<UUID> { Set(waivedThrough.keys) }
    private var anonymousWaitedOut = false

    /// F2: a carteira tem no ar alguma licenca que a dispensa do teto nao cobre (saiu depois dela, ou nao ha dispensa).
    private func heldBeyondWaiver(_ wallet: UUID) -> Bool {
        let held = passes[wallet] ?? []
        guard let waived = waivedThrough[wallet] else { return !held.isEmpty || (inFlight[wallet] ?? 0) > 0 }
        return held.contains { $0 > waived }
    }

    /// Uma leitura terminou ou foi cancelada agora (o par de um `clear` que deixou sair). A de antes de um `forget` nao conta.
    func ended(_ pass: Pass?) {
        guard let pass else { return }
        guard pass.generation >= max(forgotAll, forgot[pass.wallet] ?? 0) else {
            // L1: a licenca de antes de um `forget` foi para a conta sem id: sai dela, e a hora sem id e a de agora.
            guard anonymousPasses.remove(pass.serial) != nil else { return }
            let current = now()
            let kept = anonymous.map { current.timeIntervalSince($0.at) < Self.interval && $0.silent } ?? false
            anonymous = (current, kept || pass.silent || (anonymousInFlight > 0 && anonymousBusySilent))
            if anonymousInFlight == 0 {
                anonymousBusySilent = false
                anonymousWaitedOut = false
            }
            return
        }
        lastTraffic[pass.wallet] = now()
        // Um `ended` a mais (a mesma licenca duas vezes) nao tira de outra.
        guard passes[pass.wallet]?.remove(pass.serial) != nil else { return }
        if passes[pass.wallet]?.isEmpty == true { passes[pass.wallet] = nil }
        if let count = inFlight[pass.wallet] { inFlight[pass.wallet] = count > 1 ? count - 1 : nil }
        if inFlight[pass.wallet] == nil { waivedThrough[pass.wallet] = nil }
    }

    /// Quanto falta para `wallet` poder pedir. Auditoria de 17/12/2026, L-6: antes so a ULTIMA carteira contava, e uma leitura
    /// de A que a troca nao cancela (os precos, uma logo, a conferencia do detalhe) seguia no ar enquanto B abria sem esperar e
    /// a silenciosa P esperava so por B. Agora: abrindo uma silenciosa, conta TODA outra carteira com leitura no ar ou com
    /// trafego ha menos de `interval`; abrindo uma comum, so as silenciosas. Zero quando nenhuma conta, ou passado o intervalo
    /// do fim da ultima leitura de cada uma. Com uma leitura que conta ainda no ar, a espera segue (de `poll` em `poll`) ate ela
    /// terminar, mas nunca alem de `ceiling` contado de `since` (o comeco da espera).
    func remaining(before wallet: WalletMeta, since start: Date? = nil) -> TimeInterval {
        assess(before: wallet, since: start).wait
    }

    /// `remaining`, e quem segura a espera: as carteiras com leitura no ar (fora as que ja esgotaram o teto, L2), a conta sem
    /// id (L1), e se a espera chegou ao teto agora.
    private func assess(before wallet: WalletMeta, since start: Date?) -> (wait: TimeInterval, busy: Set<UUID>, anonymousBusy: Bool, ceilingHit: Bool) {
        let current = now()
        // Auditoria 6 de 18/12/2026, L3: o relogio do aparelho voltou para tras. As horas gravadas no futuro passam a ser agora (uma
        // vez): antes cada leitura esperava ate o relogio novo alcancar a hora velha, o tamanho do salto.
        for (id, stamp) in lastTraffic where stamp > current { lastTraffic[id] = current }
        if let kept = anonymous, kept.at > current { anonymous = (current, kept.silent) }
        let others = Set(lastTraffic.keys).union(inFlight.keys).filter { other in
            other != wallet.id && (wallet.silentWallet || silent[other] == true)
        }
        var gap: TimeInterval = 0
        var busy = Set<UUID>()
        // Rodada 3 (17/12/2026): `max`, como a das carteiras abaixo. A hora sem id ja passada dava um valor negativo, e
        // `remaining` devolvia menos que zero em vez de zero.
        if let anonymous, wallet.silentWallet || anonymous.silent {
            gap = max(gap, Self.intervalLeft(since: anonymous.at, now: current))
        }
        for other in others {
            if let last = lastTraffic[other] { gap = max(gap, Self.intervalLeft(since: last, now: current)) }
            if (inFlight[other] ?? 0) > 0, heldBeyondWaiver(other) { busy.insert(other) }
        }
        let anonymousBusy = anonymousInFlight > 0 && !anonymousWaitedOut && (wallet.silentWallet || anonymousBusySilent)
        guard !busy.isEmpty || anonymousBusy else { return (gap, [], false, false) }
        // L3: o teto nunca passa de `ceiling`, nem com o relogio voltado no meio da espera (`clear` reancora o comeco).
        let left = min((start ?? current).addingTimeInterval(Self.ceiling).timeIntervalSince(current), Self.ceiling)
        return left > 0 ? (min(Self.poll, left), busy, anonymousBusy, false) : (gap, busy, anonymousBusy, true)
    }

    /// Auditoria 6 de 18/12/2026, L3: o que falta do intervalo contado de `at`, entre 0 e `interval`. O relogio do aparelho voltado
    /// para tras deixava a hora gravada no futuro, e a espera durava o tamanho do salto (horas, com o relogio acertado a mao):
    /// a hora no futuro conta como agora (e `assess` a regrava como agora).
    nonisolated static func intervalLeft(since at: Date, now current: Date) -> TimeInterval {
        min(max(at.addingTimeInterval(interval).timeIntervalSince(current), 0), interval)
    }

    /// L2: a espera chegou ao teto: quem a segurava passa a contar so pelo intervalo, ate a conta dele chegar a zero.
    private func noteWaitedOut(_ reading: (wait: TimeInterval, busy: Set<UUID>, anonymousBusy: Bool, ceilingHit: Bool)) {
        guard reading.ceilingHit else { return }
        // F2: so as licencas no ar agora ficam dispensadas; a que sair depois segura a espera de novo.
        for wallet in reading.busy { waivedThrough[wallet] = passes[wallet]?.max() ?? nextSerial - 1 }
        if reading.anonymousBusy { anonymousWaitedOut = true }
    }

    /// Espera o intervalo, se houver, e marca `wallet` como a que pede agora, com mais uma leitura no ar: quem recebe a licenca
    /// diz `ended` com ela em toda saida. Nil: a tarefa foi cancelada ou a leitura nao vale mais (`stillWanted`) durante a
    /// espera, nada deve sair, e nao ha `ended` a dizer.
    func clear(for wallet: WalletMeta, stillWanted: @MainActor () -> Bool = { true }) async -> Pass? {
        var start = now()
        var reading = assess(before: wallet, since: start)
        noteWaitedOut(reading)
        while reading.wait > 0 {
            await sleep(reading.wait)
            guard !Task.isCancelled, stillWanted() else { return nil }
            // L3: o relogio voltou no meio da espera: o comeco dela passa a ser agora (o teto conta no relogio novo, uma vez).
            if now() < start { start = now() }
            // Uma anterior terminou (ou foi cancelada) no meio da espera: o fim dela mudou, conta de novo.
            reading = assess(before: wallet, since: start)
            noteWaitedOut(reading)
        }
        guard !Task.isCancelled, stillWanted() else { return nil }
        return enter(wallet)
    }

    /// Auditoria de 17/12/2026, item 4: um envio em curso (a troca, a ordem, o cancelamento, o envio, a ponte, a assinatura da
    /// fria, o revogar) e o lote do "Renovar todas" sao a excecao aceita da troca: nao esperam o intervalo nem param quando o
    /// dono troca de carteira. Mas contam como trafego da carteira deles, como uma leitura no ar: a silenciosa aberta no meio
    /// espera o fim (com o teto de sempre) e mais o intervalo. Nil sem carteira (nada a contar); `ended(pass)` em toda saida.
    func sending(_ wallet: WalletMeta?) -> Pass? {
        wallet.map(enter)
    }

    /// A carteira pede agora: mais uma leitura (ou envio) dela no ar, com a hora.
    private func enter(_ wallet: WalletMeta) -> Pass {
        lastWallet = (wallet.id, wallet.silentWallet)
        silent[wallet.id] = wallet.silentWallet
        lastTraffic[wallet.id] = now()
        inFlight[wallet.id, default: 0] += 1
        let serial = nextSerial
        nextSerial += 1
        passes[wallet.id, default: []].insert(serial)
        return Pass(wallet: wallet.id, generation: generation, silent: wallet.silentWallet, serial: serial)
    }

    /// Auditoria de 17/12/2026, M3: se uma leitura ou um envio que acompanha `walletID` (a confirmacao depois do envio, a espera
    /// do cancelamento, o andamento) ainda pode perguntar a rede: so com ela aberta e o app destravado. Senao para, e o registro
    /// retoma quando ela voltar.
    static func isOpen(_ walletID: UUID?, in session: AppSession) -> Bool {
        guard let walletID else { return false }
        return session.phase == .unlocked && session.selectedWallet?.id == walletID
    }

    /// M3: uma pergunta de acompanhamento (a situacao de uma transacao enviada, o andamento de uma ordem) do que `walletID`
    /// enviou. Com ela aberta e o app destravado, `body` roda contado como trafego dela (`sending`/`ended`, sem esperar o
    /// intervalo: e a carteira aberta). Senao nada sai, e devolve nil: quem acompanha pula esta vez (ou para, e o registro
    /// retoma).
    func polling<T>(_ walletID: UUID?, session: AppSession, _ body: () async -> T) async -> T? {
        guard Self.isOpen(walletID, in: session), let wallet = session.selectedWallet else { return nil }
        let pass = enter(wallet)
        defer { ended(pass) }
        return await body()
    }

    /// Para o pedido que nao sabe de qual carteira e (a logo baixada): conta como da carteira aberta. `go` falso: nada deve
    /// sair. Senao, `ended(pass)` ao terminar (nil sem carteira aberta, e entao nada a dizer).
    func settle() async -> (go: Bool, pass: Pass?) {
        guard let wallet = selected() else { return (!Task.isCancelled, nil) }
        guard let pass = await clear(for: wallet) else { return (false, nil) }
        return (true, pass)
    }

    /// Travou ou apagou tudo (nil), ou a carteira saiu: nada dela fica na memoria, e o `ended` das leituras de antes nao vale.
    /// Fica so a hora sem id (`anonymous`, item 3), quando uma delas ainda contava para o intervalo.
    func forget(_ wallet: UUID? = nil) {
        let forgotten = wallet.map { [$0] } ?? Set(lastTraffic.keys).union(inFlight.keys)
        keepAnonymous(forgotten)
        // L1: a conta no ar das esquecidas vai para a conta sem id, e o `ended` de cada licenca dela tira de la.
        for other in forgotten {
            let held = passes[other] ?? []
            guard !held.isEmpty else { continue }
            // A conta sem id so fica fora da espera (L2) se tudo o que esta nela ja tinha esgotado o teto.
            let out = !heldBeyondWaiver(other)
            anonymousWaitedOut = anonymousPasses.isEmpty ? out : (anonymousWaitedOut && out)
            // I7: cada licenca pelo numero dela; o `ended` de cada uma tira so a propria, uma vez.
            anonymousPasses.formUnion(held)
            if silent[other] == true { anonymousBusySilent = true }
            waivedThrough[other] = nil
        }
        generation += 1
        guard let wallet else {
            forgotAll = generation
            forgot = [:]
            lastTraffic = [:]
            inFlight = [:]
            passes = [:]
            silent = [:]
            lastWallet = nil
            return
        }
        forgot[wallet] = generation
        lastTraffic[wallet] = nil
        inFlight[wallet] = nil
        passes[wallet] = nil
        silent[wallet] = nil
        if lastWallet?.id == wallet { lastWallet = nil }
    }

    /// So para os testes que usam o `shared`: tudo volta ao comeco, tambem a hora e a conta sem id (o `forget` as guarda, L1).
    /// Sem isso, a conta sem id de um teste anterior, com o relogio de mentira parado, segurava a espera seguinte para sempre.
    func reset() {
        forget()
        anonymous = nil
        anonymousPasses = []
        anonymousBusySilent = false
        anonymousWaitedOut = false
        waivedThrough = [:]
    }

    /// Item 3: a hora sem id das carteiras esquecidas que ainda contam (leitura no ar, ou trafego dentro do intervalo).
    private func keepAnonymous(_ wallets: Set<UUID>) {
        let current = now()
        var at: Date?
        var silentOne = false
        for wallet in wallets {
            let busy = (inFlight[wallet] ?? 0) > 0
            let last = lastTraffic[wallet].flatMap { current.timeIntervalSince($0) < Self.interval ? $0 : nil }
            guard let stamp = busy ? current : last else { continue }
            at = max(at ?? stamp, stamp)
            if silent[wallet] == true { silentOne = true }
        }
        guard let at else { return }
        // A de antes ainda valendo soma a esta: a hora mais nova, e silenciosa se uma das duas era.
        if let kept = anonymous, current.timeIntervalSince(kept.at) < Self.interval {
            anonymous = (max(kept.at, at), kept.silent || silentOne)
        } else {
            anonymous = (at, silentOne)
        }
    }
}

/// A checagem das ordens acompanhadas com o app na frente (auditoria de 17/12/2026, M1). Ela pede a CoW o andamento de cada
/// ordem acompanhada (o UID traz o dono) e roda o vigia das gemeas (a CoW e as RPCs de sempre), de TODAS as carteiras sem
/// passphrase com ordens no arquivo, e nao so da aberta. Com uma silenciosa aberta (com passphrase ou fria), esses pedidos e
/// a leitura dela sairiam juntos do mesmo IP: entao ela nao roda, e fica para a proxima vez que o app vier para a frente (ou
/// destravar) com uma carteira que nao e silenciosa aberta. Com uma comum aberta, ela passa pelo intervalo da troca como as
/// outras leituras (`WalletSwitchGap.clear` e `ended`, contada como da aberta), e a troca de carteira a cancela.
///
/// As ordens das silenciosas nunca entram no arquivo (`orderNotices`/`notices` so fora delas, e `NoticeMigration` tira as que
/// uma versao anterior deixou). A checagem do segundo plano (`BackgroundCheck`) fica como estava: roda com o app fora da tela,
/// sem leitura de carteira nenhuma ao mesmo tempo (docs/seguranca.md, 5.7).
@MainActor
enum LimitOrderForegroundCheck {
    private static var job: (id: UUID, task: Task<Void, Never>)?

    /// A checagem com o app na frente so roda com uma carteira aberta, e nao silenciosa.
    nonisolated static func allowed(open: WalletMeta?) -> Bool {
        guard let open else { return false }
        return !open.silentWallet
    }

    /// Na volta do app para a frente e no destravar. Ja rodando, nada.
    static func run(session: AppSession) {
        guard job == nil, session.phase == .unlocked, let wallet = session.selectedWallet, allowed(open: wallet) else { return }
        let id = UUID()
        let task = Task { @MainActor in
            defer { if job?.id == id { job = nil } }
            guard let pass = await WalletSwitchGap.shared.clear(for: wallet, stillWanted: {
                session.phase == .unlocked && session.selectedWallet?.id == wallet.id
            }) else { return }
            defer { WalletSwitchGap.shared.ended(pass) }
            await LimitOrderWatch.shared.check()
        }
        job = (id, task)
    }

    /// Outra carteira escolhida, o travar ou o apagar tudo: a checagem em curso para antes do proximo pedido.
    static func cancel() {
        job?.task.cancel()
        job = nil
    }
}

/// A conferencia do aviso de recebimento com o app na frente (auditoria de 17/12/2026, M-1). Ela manda aos provedores de saldo
/// de cada rede ligada o endereco de TODAS as carteiras do aviso (as que assinam, sem passphrase e com a copia conferida), e nao
/// so o da aberta. Antes rodava a cada volta do app, olhando so o arquivo do aviso: com uma silenciosa aberta (com passphrase ou
/// fria), esses pedidos e a leitura dela saiam juntos do mesmo IP. Agora, como a checagem das ordens (`LimitOrderForegroundCheck`):
/// so com o app destravado e uma carteira comum aberta, pelo intervalo da troca (contada como leitura da aberta), e a troca de
/// carteira, o travar e o apagar tudo a cancelam. Com uma silenciosa aberta fica para a proxima volta (ou o destravar) com uma
/// comum. O ligar do aviso em Ajustes passa por aqui tambem (`force`: a primeira leitura, a que marca o saldo de partida).
///
/// A conferencia do segundo plano (`ReceiptWatchCenter.backgroundRun`) fica como estava: roda com o app fora da tela, sem leitura
/// de carteira nenhuma ao mesmo tempo (docs/seguranca.md, 5.7).
@MainActor
enum ReceiptForegroundCheck {
    private static var job: (id: UUID, task: Task<Void, Never>)?

    /// Na volta do app para a frente, no destravar e no ligar do aviso. Ja rodando, nada; o ligar (`force`) toma o lugar da que
    /// estava esperando a vez.
    static func run(session: AppSession, force: Bool = false) {
        guard session.phase == .unlocked, let wallet = session.selectedWallet, LimitOrderForegroundCheck.allowed(open: wallet) else { return }
        if job != nil {
            guard force else { return }
            cancel()
        }
        let id = UUID()
        let task = Task { @MainActor in
            defer { if job?.id == id { job = nil } }
            guard let pass = await WalletSwitchGap.shared.clear(for: wallet, stillWanted: {
                session.phase == .unlocked && session.selectedWallet?.id == wallet.id
            }) else { return }
            defer { WalletSwitchGap.shared.ended(pass) }
            await ReceiptWatchCenter.shared.check(force: force)
        }
        job = (id, task)
    }

    /// Outra carteira escolhida, o travar ou o apagar tudo: a conferencia em curso para antes do proximo pedido.
    static func cancel() {
        job?.task.cancel()
        job = nil
    }
}
