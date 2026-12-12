import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburEngines

/// A regra da busca de movimento na EVM (revisao de blockchain de 26/10/2026): "vazia" so com o que
/// foi lido; o indexador que recusa ou a rede sem historico nunca viram "nunca usada".
@Suite("Busca de movimento: a regra da EVM")
struct UsageCheckTests {
    @Test("Movimento no historico ou no rastro da conta decide")
    func movementWins() async {
        #expect(await UsageCheck.combine(history: .used, footprint: .failed, tokens: { .failed }) == .used)
        #expect(await UsageCheck.combine(history: .failed, footprint: .used, tokens: { .failed }) == .used)
        #expect(await UsageCheck.combine(history: .empty, footprint: .used, tokens: { .empty }) == .used)
    }

    @Test("Sem historico, vazio so com o rastro e os tokens lidos e zerados")
    func withoutHistory() async {
        #expect(await UsageCheck.combine(history: .failed, footprint: .empty, tokens: { .empty }) == .empty)
        #expect(await UsageCheck.combine(history: .failed, footprint: .empty, tokens: { .used }) == .used)
        #expect(await UsageCheck.combine(history: .failed, footprint: .empty, tokens: { .failed }) == .failed)
        #expect(await UsageCheck.combine(history: .failed, footprint: .failed, tokens: { .empty }) == .failed)
    }

    @Test("Historico lido e vazio continua vazio com o rastro zerado ou sem responder")
    func emptyHistory() async {
        #expect(await UsageCheck.combine(history: .empty, footprint: .empty, tokens: { .used }) == .empty)
        #expect(await UsageCheck.combine(history: .empty, footprint: .failed, tokens: { .used }) == .empty)
    }

    // MARK: Saldos de token (a prova do canario, 10/12/2026)

    static func token(_ contract: String, unproven: Bool? = nil) -> UnlistedHolding {
        let asset = Asset(chainID: "bnb", kind: .token(contract: contract), symbol: "T", name: "T", decimals: 18, coingeckoID: nil,
                          isStablecoin: false, origin: .discovered)
        return UnlistedHolding(asset: asset, amount: BigUInt(5_000_000_000_000_000_000), reasons: [], balanceUnproven: unproven)
    }

    static func balance(native: UInt64 = 0, listed: UInt64? = nil, unlisted: [UnlistedHolding]? = nil, unread: [String]? = nil) -> ChainBalance {
        var holdings = [Holding(asset: .native(.bnb), amount: BigUInt(native))]
        if let listed, let usdt = TokenRegistry.assets(on: .bnb).first(where: { $0.symbol == "USDT" }) {
            holdings.append(Holding(asset: usdt, amount: BigUInt(listed)))
        }
        return ChainBalance(chainID: "bnb", holdings: holdings, accountExists: true, unknownTokenCount: 0, fetchedAt: .now,
                            unlisted: unlisted, unread: unread)
    }

    @Test("Tokens: o canario sem resposta nao conta como movimento; com a prova, ou da lista, conta; sem nada, vazia")
    func tokensWithCanary() {
        let posi = "0x5ca42204cdaa70d5c773946e69de942b85ca6706"
        let tangyuan = "0x683e9dcf085e5efcc7925858aace94d4b8882024"
        // O relato: POSI e TANGYUAN deram saldo ao canario e sairam da lista ja no `BalanceService`; nada sobra.
        #expect(UsageCheck.tokensRead(Self.balance(unlisted: [])) == .empty)
        #expect(UsageCheck.tokensRead(Self.balance(unlisted: nil)) == .empty)
        // So tokens sem a prova: nao da para afirmar nada, a rede fica nao lida.
        #expect(UsageCheck.tokensRead(Self.balance(unlisted: [Self.token(posi, unproven: true), Self.token(tangyuan, unproven: true)])) == .failed)
        // Um com a prova basta.
        #expect(UsageCheck.tokensRead(Self.balance(unlisted: [Self.token(posi, unproven: true), Self.token(tangyuan)])) == .used)
        // Da lista com saldo, ou a moeda nativa, conta mesmo com o token sem prova ao lado.
        #expect(TokenRegistry.assets(on: .bnb).contains { $0.symbol == "USDT" })
        #expect(UsageCheck.tokensRead(Self.balance(listed: 1, unlisted: [Self.token(posi, unproven: true)])) == .used)
        #expect(UsageCheck.tokensRead(Self.balance(native: 1)) == .used)
        // Da lista com saldo zero e nada mais: vazia. Da lista sem leitura: nao lida.
        #expect(UsageCheck.tokensRead(Self.balance(listed: 0)) == .empty)
        #expect(UsageCheck.tokensRead(Self.balance(unread: ["bnb:x"])) == .failed)
    }

    typealias Gate = UsageCheckDeadlineTests.Gate
    typealias Reads = UsageCheckDeadlineTests.Reads

    /// A leitura da EVM com o historico e o rastro ao mesmo tempo (10/12/2026): para cada combinacao das tres respostas, e
    /// em cada ordem de chegada do historico e do rastro, o resultado e o de `combine`, e os tokens so sao lidos com o
    /// historico falho.
    @Test("Historico e rastro ao mesmo tempo: a mesma regra de combine, em toda combinacao e toda ordem de chegada",
          arguments: [true, false])
    func parallelKeepsCombineRule(historyFirst: Bool) async {
        let all: [UsageCheck.Read] = [.used, .empty, .failed]
        for history in all {
            for footprint in all {
                for tokens in all {
                    let expected = await UsageCheck.combine(history: history, footprint: footprint, tokens: { tokens })
                    // O segundo a responder espera o primeiro: a ordem de chegada e a do argumento.
                    let firstDone = Gate()
                    let reads = Reads()
                    let result = await UsageCheck.evmRead(
                        history: {
                            if !historyFirst { await firstDone.wait() }
                            defer { if historyFirst { firstDone.signal() } }
                            return history
                        },
                        footprint: {
                            if historyFirst { await firstDone.wait() }
                            defer { if !historyFirst { firstDone.signal() } }
                            return footprint
                        },
                        tokens: {
                            reads.next("tokens")
                            return tokens
                        })
                    #expect(result == expected, "historico \(history), rastro \(footprint), tokens \(tokens)")
                    if history != .failed {
                        #expect(reads.count("tokens") == 0, "tokens lidos com o historico \(history)")
                    }
                    if history == .failed, footprint == .empty {
                        #expect(reads.count("tokens") == 1, "tokens nao lidos com o historico falho e o rastro vazio")
                    }
                }
            }
        }
    }

    @Test("Historico e rastro comecam juntos", .timeLimit(.minutes(10)))
    func startTogether() async {
        // Cada um so responde depois de o outro comecar: um depois do outro, o teste nao terminava.
        let historyStarted = Gate()
        let footprintStarted = Gate()
        let result = await UsageCheck.evmRead(
            history: { historyStarted.signal(); await footprintStarted.wait(); return .empty },
            footprint: { footprintStarted.signal(); await historyStarted.wait(); return .empty },
            tokens: { .used })
        #expect(result == .empty)
    }

    @Test("Movimento de um lado responde sem esperar o outro, que e cancelado", .timeLimit(.minutes(10)),
          arguments: [true, false])
    func usedDoesNotWait(historyUsed: Bool) async {
        // O lado lento so volta quando cancelado (o `Gate.wait` atende o cancelamento) e nunca abre: se a leitura o
        // esperasse terminar sem cancelar, o teste nao terminava.
        let slowReturned = Gate()
        let slow: @Sendable () async -> UsageCheck.Read = {
            await Gate().wait()
            slowReturned.signal()
            return .empty
        }
        let used: @Sendable () async -> UsageCheck.Read = { .used }
        let result = await UsageCheck.evmRead(history: historyUsed ? used : slow, footprint: historyUsed ? slow : used,
                                              tokens: { .empty })
        #expect(result == .used)
        #expect(slowReturned.isOpen, "o lado lento foi cancelado")
    }

    @Test("Historico falho: os tokens leem enquanto o rastro ainda le", .timeLimit(.minutes(10)))
    func tokensOverlapFootprint() async {
        // O rastro so responde depois de os tokens comecarem: com os tokens so depois do rastro, o teste nao terminava.
        let tokensStarted = Gate()
        let result = await UsageCheck.evmRead(
            history: { .failed },
            footprint: { await tokensStarted.wait(); return .empty },
            tokens: { tokensStarted.signal(); return .empty })
        #expect(result == .empty)
    }
}

/// O prazo da busca inteira (09/12/2026): o provedor lento nao prende a tela, e a rede que nao respondeu a tempo
/// conta como nao lida, igual a que falhou, nunca como vazia.
///
/// Sem segundos de verdade: o prazo e a pausa entre as voltas sao sinais que o teste da (`UsageCheck.Timing`). Com prazos
/// de 300 ms e 2 s, a rodada completa (3013 testes em paralelo) deixava o prazo vencer antes da segunda volta, e o teste
/// levou 168 s. Aqui, nada depende de quanto o Mac demora para atender as tarefas.
@Suite("Busca de movimento: o prazo")
struct UsageCheckDeadlineTests {
    /// Um sinal que abre depois de `count` avisos. `wait` volta quando abre ou quando a tarefa e cancelada, como o
    /// `Task.sleep`; `waitIgnoringCancellation` so quando abre: o leitor que nao atende o cancelamento.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

        init(after count: Int = 1) { remaining = count }

        var isOpen: Bool { lock.withLock { remaining <= 0 } }

        func signal() {
            let opened: [CheckedContinuation<Void, Never>] = lock.withLock {
                remaining -= 1
                guard remaining <= 0 else { return [] }
                defer { waiters = [:] }
                return Array(waiters.values)
            }
            opened.forEach { $0.resume() }
        }

        func wait() async {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let now: Bool = lock.withLock {
                        // O cancelamento marca a tarefa antes de chamar o onCancel: se ele ja passou, nao ha quem acorde.
                        if remaining <= 0 || Task.isCancelled { return true }
                        waiters[id] = continuation
                        return false
                    }
                    if now { continuation.resume() }
                }
            } onCancel: {
                lock.withLock { waiters.removeValue(forKey: id) }?.resume()
            }
        }

        func waitIgnoringCancellation() async {
            await withCheckedContinuation { continuation in
                let now: Bool = lock.withLock {
                    if remaining <= 0 { return true }
                    waiters[UUID()] = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        }
    }

    /// Quantas vezes cada rede foi lida.
    final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        @discardableResult func next(_ id: String) -> Int { lock.withLock { counts[id, default: 0] += 1; return counts[id]! } }
        func count(_ id: String) -> Int { lock.withLock { counts[id, default: 0] } }
    }

    /// O prazo que nunca vence (a busca responde antes) e a pausa que nao espera.
    private static let never: @Sendable () async -> Void = { await Gate().wait() }
    private static let noPause: @Sendable () async -> Void = {}

    private static func job(_ id: String, _ read: UsageCheck.Read, reads: Reads? = nil) -> UsageCheck.Job {
        UsageCheck.Job(chainID: id) {
            reads?.next(id)
            return read
        }
    }

    /// Uma rede que so responde quando o portao abrir (ou quando cancelada), com `.empty`: se contasse depois do prazo,
    /// apareceria como lida e vazia.
    private static func slow(_ id: String, until gate: Gate, started: Gate? = nil) -> UsageCheck.Job {
        UsageCheck.Job(chainID: id) {
            started?.signal()
            await gate.wait()
            return .empty
        }
    }

    @Test("O prazo vence: as redes lentas entram como nao lidas, as lidas vazias nao")
    func slowNetworkIsUnread() async {
        let fastOnesRecorded = Gate(after: 2)
        let outcome = await UsageCheck.run([
            Self.job("bitcoin", .empty),
            Self.slow("ethereum", until: Gate()),
            Self.job("solana", .empty),
        ], timing: .init(deadline: { await fastOnesRecorded.wait() }, retryPause: Self.never, recorded: { id, _ in
            if id != "ethereum" { fastOnesRecorded.signal() }
        }))
        #expect(outcome == .incomplete(failed: ["ethereum"]))
    }

    @Test("Uma leitura que nao atende o cancelamento nao segura a resposta", .timeLimit(.minutes(10)))
    func stuckReaderDoesNotHold() async {
        // A tron so volta quando o teste soltar, depois da resposta: se a busca esperasse por ela, o teste nao terminava
        // (o limite de tempo acima e so a rede de seguranca contra essa regressao, nao a conferencia).
        let release = Gate()
        let tronReturned = Gate()
        let tron = UsageCheck.Job(chainID: "tron") {
            await release.waitIgnoringCancellation()
            tronReturned.signal()
            return .used
        }
        let bitcoinRecorded = Gate()
        let outcome = await UsageCheck.run([tron, Self.job("bitcoin", .empty)],
                                           timing: .init(deadline: { await bitcoinRecorded.wait() }, retryPause: Self.never,
                                                         recorded: { id, _ in if id == "bitcoin" { bitcoinRecorded.signal() } }))
        #expect(outcome == .incomplete(failed: ["tron"]))
        #expect(!tronReturned.isOpen, "a resposta saiu so depois da leitura presa voltar")
        release.signal()
    }

    @Test("Rede que falhou e rede que nao respondeu a tempo contam igual, e as que ficaram na fila tambem")
    func failedAndTimedOutTogether() async {
        // `parallelReads` + 2 redes: a que falhou libera a vez para a seguinte, lenta, e a ultima nem comeca. O prazo vence
        // quando a lenta da vez liberada comeca, e ela so comeca depois de a que falhou ser anotada.
        let never = Gate()
        let polygonStarted = Gate()
        let reads = Reads()
        let busy = (1..<UsageCheck.parallelReads).map { "lenta-\($0)" }
        let outcome = await UsageCheck.run(
            [Self.job("bitcoin", .failed)] + busy.map { Self.slow($0, until: never) } + [
                Self.slow("polygon", until: never, started: polygonStarted),
                Self.job("solana", .empty, reads: reads),
            ], timing: .init(deadline: { await polygonStarted.wait() }, retryPause: Self.never))
        #expect(outcome == .incomplete(failed: ["bitcoin"] + busy + ["polygon", "solana"]))
        #expect(reads.count("solana") == 0)
    }

    @Test("A rede que falhou le de novo logo depois da pausa dela, sem esperar a rede lenta acabar", .timeLimit(.minutes(10)))
    func retryDoesNotWaitForSlowNetwork() async {
        // O Bitcoin so responde quando a Tron ler pela segunda vez; a Tron falha na primeira e responde vazia na segunda.
        // Se a segunda leitura esperasse o Bitcoin acabar (a segunda volta de antes), o teste nao terminava.
        let release = Gate()
        let reads = Reads()
        let tron = UsageCheck.Job(chainID: "tron") {
            let attempt = reads.next("tron")
            if attempt == 2 { release.signal() }
            return attempt == 1 ? .failed : .empty
        }
        let bitcoin = UsageCheck.Job(chainID: "bitcoin") {
            await release.wait()
            return .empty
        }
        let outcome = await UsageCheck.run([bitcoin, tron], timing: .init(deadline: Self.never, retryPause: Self.noPause))
        #expect(outcome == .never)
        #expect(reads.count("tron") == 2)
    }

    @Test("A pausa antes de ler de novo nao ocupa a vaga de leitura")
    func retryPauseDoesNotHoldSlot() async {
        // Uma rede que falha e fica na pausa ate o prazo, e outras `parallelReads` atras dela: todas leem antes do prazo, que
        // vence quando a ultima e anotada. A que ficou na pausa sai como nao lida.
        let reads = Reads()
        let others = (0..<UsageCheck.parallelReads).map { "rede-\($0)" }
        let othersRecorded = Gate(after: others.count)
        let outcome = await UsageCheck.run(
            [Self.job("tron", .failed, reads: reads)] + others.map { Self.job($0, .empty, reads: reads) },
            timing: .init(deadline: { await othersRecorded.wait() }, retryPause: Self.never, recorded: { id, _ in
                if id != "tron" { othersRecorded.signal() }
            }))
        #expect(outcome == .incomplete(failed: ["tron"]))
        #expect(reads.count("tron") == 1)
        #expect(others.allSatisfy { reads.count($0) == 1 })
    }

    @Test("A ordem: as de uso mais provavel e as de varredura longa primeiro, o resto na ordem de entrada, nenhuma de fora")
    func ordering() {
        let ids = ["aptos", "xrpl", "dogecoin", "base", "bitcoin", "stellar", "ethereum"]
        let ordered = UsageCheck.ordered(ids.map { Self.job($0, .empty) }).map(\.chainID)
        #expect(ordered == ["bitcoin", "ethereum", "dogecoin", "aptos", "xrpl", "base", "stellar"])
    }

    @Test("O prazo que vence na pausa entre as voltas: a rede que falhou sai como nao lida, nunca como vazia")
    func deadlineDuringRetryPause() async {
        let pauseStarted = Gate()
        let reads = Reads()
        let outcome = await UsageCheck.run([Self.job("tron", .failed, reads: reads), Self.job("bitcoin", .empty)],
                                           timing: .init(deadline: { await pauseStarted.wait() }, retryPause: {
            pauseStarted.signal()
            await Gate().wait()
        }))
        #expect(outcome == .incomplete(failed: ["tron"]))
        #expect(reads.count("tron") == 1)
    }

    @Test("Movimento antes do prazo vence, mesmo com rede lenta")
    func usedBeforeDeadline() async {
        let outcome = await UsageCheck.run([
            Self.slow("ethereum", until: Gate()),
            Self.job("bitcoin", .used),
        ], timing: .init(deadline: Self.never, retryPause: Self.never))
        #expect(outcome == .used)
    }

    @Test("Movimento responde na hora, sem esperar a leitura que nao atende o cancelamento (10/12/2026)", .timeLimit(.minutes(10)))
    func usedDoesNotWaitForStuckReader() async {
        // O Bitcoin so volta quando o teste soltar, depois da resposta, e o prazo nunca vence: se o movimento da BNB esperasse
        // o grupo de leitura terminar, o teste nao terminava.
        let release = Gate()
        let bitcoinReturned = Gate()
        let bitcoin = UsageCheck.Job(chainID: "bitcoin") {
            await release.waitIgnoringCancellation()
            bitcoinReturned.signal()
            return .empty
        }
        let outcome = await UsageCheck.run([bitcoin, Self.job("bnb", .used)], timing: .init(deadline: Self.never, retryPause: Self.never))
        #expect(outcome == .used)
        #expect(!bitcoinReturned.isOpen, "a resposta saiu so depois da leitura presa voltar")
        release.signal()
    }

    @Test("Toda rede lida e vazia dentro do prazo: nunca usada")
    func allEmptyInTime() async {
        let outcome = await UsageCheck.run([Self.job("bitcoin", .empty), Self.job("ethereum", .empty)],
                                           timing: .init(deadline: Self.never, retryPause: Self.noPause))
        #expect(outcome == .never)
    }

    @Test("A segunda volta le de novo so a que falhou, e a que respondeu vazia na segunda sai da lista")
    func retryStillWorks() async {
        let reads = Reads()
        let pauses = Reads()
        let flaky = UsageCheck.Job(chainID: "tron") { reads.next("tron") == 1 ? .failed : .empty }
        let outcome = await UsageCheck.run([flaky, Self.job("bitcoin", .empty, reads: reads)],
                                           timing: .init(deadline: Self.never, retryPause: { pauses.next("pausa") }))
        #expect(outcome == .never)
        #expect(reads.count("tron") == 2)
        #expect(reads.count("bitcoin") == 1)
        #expect(pauses.count("pausa") == 1)
    }

    @Test("Falha nas duas voltas continua incompleta")
    func failsTwice() async {
        let reads = Reads()
        let outcome = await UsageCheck.run([Self.job("tron", .failed, reads: reads), Self.job("bitcoin", .empty)],
                                           timing: .init(deadline: Self.never, retryPause: Self.noPause))
        #expect(outcome == .incomplete(failed: ["tron"]))
        #expect(reads.count("tron") == 2)
    }

    @Test("Quem chama cancelado recebe a resposta na hora, com as redes sem resposta como nao lidas")
    func callerCancelled() async {
        let bothStarted = Gate(after: 2)
        let search = Task {
            await UsageCheck.run([Self.slow("bitcoin", until: Gate(), started: bothStarted),
                                  Self.slow("ethereum", until: Gate(), started: bothStarted)],
                                 timing: .init(deadline: Self.never, retryPause: Self.never))
        }
        await bothStarted.wait()
        search.cancel()
        #expect(await search.value == .incomplete(failed: ["bitcoin", "ethereum"]))
    }

    @Test("No app, o prazo da busca e de 20 s e a pausa entre as voltas, de 3 s")
    func productionValues() {
        #expect(UsageCheck.overallDeadline == .seconds(20))
        #expect(UsageCheck.retryDelay == .seconds(3))
    }
}
