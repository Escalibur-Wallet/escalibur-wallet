import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// A carteira ja teve movimento em alguma rede? Para quem abre uma carteira com passphrase (pedido
/// do dono, 25/10/2026): toda passphrase abre alguma carteira, e a passphrase com uma letra trocada
/// abria uma carteira vazia sem aviso nenhum. Le o historico de cada rede com os mesmos leitores da
/// Atividade, `parallelReads` de cada vez, e para no primeiro movimento.
///
/// "Nunca" so quando toda rede foi lida (revisao de blockchain de 26/10/2026): antes, o indexador que
/// recusava o app (Base, Arbitrum, Polygon) e a rede sem historico (X Layer, Sonic) contavam como
/// vazias, e a tela dizia "nunca usada" para a passphrase certa. Agora:
/// - qualquer item do historico conta, ate o suspeito: endereco nunca usado nao recebe nem poeira;
/// - na EVM vale tambem o nonce e o saldo, de dois provedores (`EVMReader.accountFootprint`), e,
///   sem historico, os saldos de token; nada disso depende de indexador. Token fora da lista so conta
///   com a prova do canario (`BalanceService.canary`, 10/12/2026): ha tokens que dao saldo a qualquer endereco;
/// - no Bitcoin, Litecoin e Dogecoin, a sonda de uso (`UTXOReader.usageProbe`), nao a varredura da Atividade;
/// - rede que nao respondeu, ou nao respondeu dentro de `overallDeadline`, entra na lista de nao lidas,
///   nunca na de vazias.
public enum UsageCheck {
    public enum Outcome: Equatable, Sendable {
        case used
        case never
        /// Nenhum movimento nas redes que responderam; estas (ids) nao responderam, nem na segunda vez, ou nao a tempo.
        case incomplete(failed: [String])
    }

    /// Quantas redes leem ao mesmo tempo: os provedores gratis cortam a rajada. Medido em 10/12/2026 (26 redes, carteira
    /// vazia, provedores sem chave): com 4, o prazo vencia com 7 a 16 redes nao lidas; com 8, so as UTXO lentas ficavam de
    /// fora; com 12, as EVM que dividem os mesmos RPCs gratis (dRPC, PublicNode) comecavam a nao responder a tempo.
    static let parallelReads = 8
    /// As que leem primeiro: as de uso mais provavel (o movimento acha a carteira usada mais cedo) e as de varredura longa
    /// (Dogecoin e Litecoin varrem endereco por endereco; BNB e X Layer, sem historico, leem os saldos de token), que
    /// comecando por ultimo nao terminavam dentro do prazo. As outras seguem a ordem da interface.
    static let firstReads = ["bitcoin", "ethereum", "solana", "tron", "dogecoin", "litecoin", "bnb", "xlayer"]
    static let retryDelay: Duration = .seconds(3)
    /// O prazo da busca inteira, a segunda volta incluida: sem ele, um provedor lento prendia a tela de 30 a 60 s
    /// com "Leva alguns segundos" (09/12/2026). Vencido, o que ainda le e cancelado, e a rede que nao respondeu
    /// a tempo entra na lista de nao lidas, como a que falhou: nunca na de vazias.
    public static let overallDeadline: Duration = .seconds(20)

    enum Read: Sendable, Equatable { case used, empty, failed }

    /// Uma rede a ler: o id dela e a leitura (injetavel nos testes).
    struct Job: Sendable {
        let chainID: String
        let read: @Sendable () async -> Read
    }

    /// O tempo da busca: quando o prazo vence e quanto dura a pausa antes de ler de novo a rede que falhou. No app, segundos de verdade
    /// (`production`: 20 s e 3 s). Nos testes, sinais que o proprio teste da: com segundos de verdade, um prazo de teste de
    /// 2 s vencia antes da segunda volta num Mac carregado (a rodada completa de 09/12/2026, 3013 testes em paralelo).
    struct Timing: Sendable {
        /// Volta quando o prazo da busca inteira vence. Cancelada quando a busca responde antes.
        let deadline: @Sendable () async -> Void
        /// A pausa antes de ler de novo a rede que falhou (uma por rede). Cancelada quando o prazo vence nela.
        let retryPause: @Sendable () async -> Void
        /// Avisada de cada resposta logo depois de anotada: so os testes olham.
        var recorded: @Sendable (_ chainID: String, _ read: Read) -> Void = { _, _ in }

        static let production = Timing(deadline: { try? await Task.sleep(for: UsageCheck.overallDeadline) },
                                       retryPause: { try? await Task.sleep(for: UsageCheck.retryDelay) })
    }

    public static func run(_ accounts: [DerivedAccount]) async -> Outcome {
        let jobs: [Job] = accounts.compactMap { account in
            guard let chain = Chain.find(account.chainID) else { return nil }
            return Job(chainID: chain.id) { await read(chain, account: account) }
        }
        return await run(ordered(jobs), timing: .production)
    }

    /// `firstReads` na frente, o resto na ordem em que veio. So muda a ordem: toda rede continua sendo lida.
    static func ordered(_ jobs: [Job]) -> [Job] {
        let rank = { (job: Job) in firstReads.firstIndex(of: job.chainID) ?? firstReads.count }
        return jobs.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    /// A busca com prazo. A leitura corre numa tarefa a parte, e o prazo nao espera ela terminar: um leitor que
    /// demora a atender o cancelamento nao segura a resposta. Quem chama cancelado tambem responde na hora.
    ///
    /// O prazo conta tambem a pausa entre as voltas e o tempo que o aparelho leva para atender as tarefas: e o tempo que a
    /// tela espera. Vencido na pausa, a rede que falhou na primeira volta sai como nao lida, nunca como vazia.
    static func run(_ jobs: [Job], timing: Timing) async -> Outcome {
        let tally = Tally(count: jobs.count)
        let answer = Answer()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer.wait(continuation)
                let search = Task {
                    // O movimento responde na hora: o grupo de leitura so termina quando toda leitura cancelada volta, e uma
                    // que demora a atender o cancelamento segurava o "ja usada" ate o prazo (10/12/2026: BNB usada aos 11 s,
                    // resposta aos 20 s, com a varredura do Bitcoin ainda no ar).
                    await searchAll(jobs, timing: timing, tally: tally, onUsed: { answer.give(.used) })
                    answer.give(tally.outcome(jobs))
                }
                let timer = Task {
                    await timing.deadline()
                    answer.give(tally.outcome(jobs))
                }
                answer.whenGiven {
                    search.cancel()
                    timer.cancel()
                }
            }
        } onCancel: {
            answer.give(tally.outcome(jobs))
        }
    }

    /// Ate duas leituras por rede, `parallelReads` de cada vez; para no primeiro movimento. Cada resposta fica no `tally`.
    ///
    /// A rede que falha volta para a fila depois da pausa dela, sem esperar as outras (10/12/2026: a segunda volta so
    /// comecava quando a primeira inteira acabava, e a Tron que falhou aos 3 s esperava a varredura do Bitcoin, de 14 a
    /// mais de 20 s, e saia como nao lida). A pausa nao ocupa vaga de leitura; a leitura de novo entra na frente da fila.
    private static func searchAll(_ jobs: [Job], timing: Timing, tally: Tally, onUsed: @Sendable () -> Void) async {
        enum Event: Sendable { case read(Int, Read), paused(Int) }
        await withTaskGroup(of: Event.self) { group in
            var queue = Array(jobs.indices)
            var reading = 0
            var retried = Set<Int>()
            func fill() {
                while reading < parallelReads, !queue.isEmpty {
                    let index = queue.removeFirst()
                    let job = jobs[index]
                    reading += 1
                    group.addTask { .read(index, await job.read()) }
                }
            }
            fill()
            for await event in group {
                // Depois do prazo, a leitura que chega nao conta: a resposta ja saiu.
                guard !Task.isCancelled else { break }
                switch event {
                case .paused(let index):
                    queue.insert(index, at: 0)
                case .read(let index, let result):
                    reading -= 1
                    tally.record(index, result)
                    timing.recorded(jobs[index].chainID, result)
                    if result == .used {
                        onUsed()
                        group.cancelAll()
                        return
                    }
                    if result == .failed, retried.insert(index).inserted {
                        group.addTask {
                            await timing.retryPause()
                            return .paused(index)
                        }
                    }
                }
                fill()
            }
            group.cancelAll()
        }
    }

    /// O que cada rede respondeu ate agora. Sem resposta conta como nao lida.
    final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var results: [Read?]

        init(count: Int) { results = Array(repeating: nil, count: count) }

        func record(_ index: Int, _ read: Read) {
            lock.lock(); defer { lock.unlock() }
            results[index] = read
        }

        func result(at index: Int) -> Read? {
            lock.lock(); defer { lock.unlock() }
            return results[index]
        }

        /// Movimento em qualquer rede vence; "nunca" so com toda rede lida e vazia; o resto e incompleto, com as redes
        /// que falharam ou nao responderam no prazo, sem repetir.
        func outcome(_ jobs: [Job]) -> Outcome {
            lock.lock(); defer { lock.unlock() }
            if results.contains(.used) { return .used }
            var failed: [String] = []
            for (index, read) in results.enumerated() where read != .empty && !failed.contains(jobs[index].chainID) {
                failed.append(jobs[index].chainID)
            }
            return failed.isEmpty ? .never : .incomplete(failed: failed)
        }
    }

    /// A primeira resposta, dada uma vez so: a busca, o prazo ou o cancelamento de quem chama.
    final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome, Never>?
        private var given: Outcome?
        private var cleanup: (@Sendable () -> Void)?

        /// Quem resume e o primeiro a ver as duas pontas: a espera ja posta e a resposta dada.
        func wait(_ continuation: CheckedContinuation<Outcome, Never>) {
            lock.lock()
            if let given {
                lock.unlock()
                continuation.resume(returning: given)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func give(_ outcome: Outcome) {
            lock.lock()
            guard given == nil else { lock.unlock(); return }
            given = outcome
            let continuation = self.continuation
            self.continuation = nil
            let cleanup = self.cleanup
            self.cleanup = nil
            lock.unlock()
            continuation?.resume(returning: outcome)
            cleanup?()
        }

        func whenGiven(_ action: @escaping @Sendable () -> Void) {
            lock.lock()
            guard given == nil else { lock.unlock(); action(); return }
            cleanup = action
            lock.unlock()
        }
    }

    /// Uma rede: o historico e, na EVM, o rastro da conta.
    static func read(_ chain: Chain, account: DerivedAccount) async -> Read {
        if chain.family == .utxo { return await utxoRead(chain, account: account) }
        let source = ActivitySources.source(for: chain)
        let history: @Sendable () async -> Read = {
            guard let source else { return .failed }
            return await readHistory(source, chain: chain, account: account)
        }
        guard chain.family == .evm else { return await history() }
        return await evmRead(history: history, footprint: { await evmFootprint(chain, account: account) },
                             tokens: { await evmTokens(chain, account: account) })
    }

    /// Na EVM, o historico e o rastro ao mesmo tempo (10/12/2026: um depois do outro, cada rede EVM somava os dois tempos,
    /// e a busca levava perto de 1 minuto). A regra e a de `combine`, aplicada a cada resposta que chega: movimento em
    /// qualquer um decide na hora e cancela o resto; os saldos de token so quando o historico falhou, ja lidos enquanto o
    /// rastro le.
    static func evmRead(history: @escaping @Sendable () async -> Read, footprint: @escaping @Sendable () async -> Read,
                        tokens: @escaping @Sendable () async -> Read) async -> Read {
        enum Part { case history, footprint, tokens }
        return await withTaskGroup(of: (Part, Read).self) { group -> Read in
            group.addTask { (.history, await history()) }
            group.addTask { (.footprint, await footprint()) }
            var answers: (history: Read?, footprint: Read?, tokens: Read?) = (nil, nil, nil)
            for await (part, read) in group {
                switch part {
                case .history:
                    answers.history = read
                    // Os tokens so servem com o rastro vazio: com ele ja falho, `decide` responde sem eles.
                    if read == .failed, answers.footprint == nil || answers.footprint == .empty {
                        group.addTask { (.tokens, await tokens()) }
                    }
                case .footprint: answers.footprint = read
                case .tokens: answers.tokens = read
                }
                if let decided = decide(history: answers.history, footprint: answers.footprint, tokens: answers.tokens) {
                    group.cancelAll()
                    return decided
                }
            }
            // Nao chega aqui: com o historico e o rastro respondidos, e os tokens quando pedidos, `decide` responde.
            return .failed
        }
    }

    /// Na EVM: movimento no historico ou no rastro decide; sem historico, vazio so com o rastro e os
    /// saldos de token lidos e zerados. Historico lido e vazio com o rastro sem responder fica vazio,
    /// como antes desta conferencia.
    static func combine(history: Read, footprint: Read, tokens: () async -> Read) async -> Read {
        if let decided = decide(history: history, footprint: footprint, tokens: nil) { return decided }
        return await tokens()
    }

    /// A regra de `combine` com o que ja respondeu (`nil`: ainda nao). Devolve `nil` enquanto falta resposta que muda o
    /// resultado.
    static func decide(history: Read?, footprint: Read?, tokens: Read?) -> Read? {
        if history == .used || footprint == .used { return .used }
        guard let history, let footprint else { return nil }
        if history == .empty { return .empty }
        guard footprint == .empty else { return .failed }
        return tokens
    }

    private static func readHistory(_ source: any ActivitySource, chain: Chain, account: DerivedAccount) async -> Read {
        do {
            let items = try await source.history(chain: chain, account: account, usage: nil)
            return items.isEmpty ? .empty : .used
        } catch {
            // Indexador que recusa, rede sem historico nesta versao ou falha de rede: nao foi lida.
            return .failed
        }
    }

    /// Bitcoin, Litecoin e Dogecoin pela sonda de uso (`UTXOReader.usageProbe`, 10/12/2026), e nao pela varredura inteira
    /// da Atividade: a sonda para no primeiro endereco com historico e le mais enderecos por vez. Vazia so com todos os
    /// enderecos da prova lidos; um que falhou deixa a rede nao lida.
    private static func utxoRead(_ chain: Chain, account: DerivedAccount) async -> Read {
        guard let reader = try? UTXOReader(chain: chain) else { return .failed }
        do {
            let used: Bool
            if account.isAddressOnly {
                guard account.chainID == chain.id else { return .failed }
                used = try await reader.usageProbe(address: account.address)
            } else {
                used = try await reader.usageProbe(try UTXOEngineSupport.account(account, chain: chain), gapLimit: UTXOEngineSupport.gapLimit)
            }
            return used ? .used : .empty
        } catch {
            return .failed
        }
    }

    private static func evmFootprint(_ chain: Chain, account: DerivedAccount) async -> Read {
        guard let address = try? EVMEngineSupport.account(account, chain: chain).address,
              let footprint = try? await EVMReader.shared.accountFootprint(chain: chain, address: address)
        else { return .failed }
        return footprint.nonce > 0 || footprint.nativeBalance > 0 ? .used : .empty
    }

    private static func evmTokens(_ chain: Chain, account: DerivedAccount) async -> Read {
        guard let balance = try? await BalanceService.shared.balance(chain: chain, addresses: [account.address]) else { return .failed }
        return tokensRead(balance)
    }

    /// Os saldos de token de uma rede EVM, para a busca de uso (10/12/2026). Token da lista (ou a moeda nativa) com saldo
    /// e token fora da lista com a prova do canario (`BalanceService.canary`) sao movimento. O token fora da lista sem a
    /// prova (o canario nao respondeu) aparece na carteira, mas sozinho nao diz nada: a rede sai nao lida, nunca usada nem
    /// vazia. O token que da saldo ao canario ja nem chega aqui. Token da lista que nao foi lido (`unread`) tambem deixa a
    /// rede nao lida: vazia so com tudo lido.
    static func tokensRead(_ balance: ChainBalance) -> Read {
        let unlisted = balance.unlisted ?? []
        if balance.holdings.contains(where: { $0.amount > 0 }) || unlisted.contains(where: { $0.balanceUnproven != true }) { return .used }
        return unlisted.isEmpty && (balance.unread ?? []).isEmpty ? .empty : .failed
    }
}
