@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// A rodada 2 da auditoria de 17/12/2026 no Kit: "100 ordens, um toque" (a taxa da 1inch lida antes do toque), a chave da 1inch
/// dividida por todos os usuarios (o 429 de outros no meio da rodada) e o envio da CoW de 4 em 4.
@Suite("Auditoria 2 de 17/12/2026: um toque para 100 ordens", .oneInchOn)
struct AuditRound2Tests {
    typealias F = EVMTradeFixtures
    typealias E = EVMOneInchEngineTests
    typealias T = LimitTwinEngineTests
    typealias B = OneInchBudgetBatchTests

    /// `count` linhas so da 1inch, todas com valores diferentes (`offset` separa as das duas redes): cada uma e uma pergunta da
    /// taxa diferente, o pior caso.
    static func rows(_ count: Int, offset: Int) throws -> [RenewCreate] {
        let account = try T.account
        return (0..<count).map { index in
            RenewCreate(rowID: "linha-\(offset + index)", chain: .base, account: account, sell: F.usdc, buy: E.weth,
                        amountIn: F.amount + BigUInt(offset + index), minimumOut: E.minimumOut, venue: .oneInch,
                        validFor: RenewBatchPlanner.validFor, twinOf: nil, replacesCoW: nil, replacesOneInch: nil,
                        replacesOneInchSlot: nil, shownSold: 0)
        }
    }

    /// `clock`: the assembly reads the deadline on this clock (`RenewBatchComposer.assemblyClock`, as the driver passes
    /// `deps.now`); nil, the wall clock.
    static func assemble(_ rig: T.Rig, _ creates: [RenewCreate], deadline: Date, clock: RoundClock? = nil) async throws -> RenewCreatePlans {
        let network = RenewBatchNetworkPlan(chain: .base, account: try T.account, cowCancels: [], oneInchCancels: [], creates: creates, records: [])
        let now: @Sendable () -> Date
        if let clock { now = { clock.now } } else { now = { Date() } }
        return await RenewBatchComposer.$assemblyClock.withValue(now) {
            await RenewBatchComposer.$assemblyDeadline.withValue(deadline) {
                await RenewBatchComposer.planCreates(network, engine: rig.engine, walletID: T.wallet, cowCancels: [:], oneInchCancels: [:],
                                                     nonceQueue: nil, oneInchRecords: [])
            }
        }
    }

    /// The test's clock, far from the wall clock: nothing here may depend on how fast the machine runs.
    static func fakeClock() -> RoundClock { RoundClock(Date(timeIntervalSince1970: 1_795_000_000)) }

    // MARK: Item 1

    /// Duas redes (dois motores, cada um com a sua 1inch de mentira), 50 linhas da 1inch em cada, 100 perguntas da taxa
    /// diferentes, cada uma levando 400 ms no relogio do teste (a vez real do lote e 1,5 s), e um prazo de montagem curto (3 s,
    /// o de 25 s encolhido). Fria, a montagem nao cabe no prazo e o bloco se divide; aquecida antes (o que a espera das provas
    /// faz), cada rede monta as 50 num bloco so, sem nenhuma pergunta nova da taxa. 17/12/2026: o tempo e so o do relogio do
    /// teste (a pergunta da taxa o avanca); antes, o prazo era de relogio, e numa maquina carregada as 50 aquecidas passavam dos
    /// 3 s so de CPU e se dividiam.
    @Test("Item 1: 100 linhas da 1inch em duas redes, aquecidas, num bloco so; frias, o bloco se divide e o resto fica para a seguinte")
    func warmAssemblesOneBlock() async throws {
        let budget: TimeInterval = 3
        // Fria.
        var coldDeferred = 0
        for offset in [0, 50] {
            let rig = try await T.rig(balance: F.amount * 200)
            let clock = Self.fakeClock()
            await rig.chain.setFreshSlots(true)
            await rig.oneInch.tickFee { clock.advance(0.4) }
            let list = try Self.rows(50, offset: offset)
            let plans = try await OneInchFeeCache.$current.withValue(OneInchFeeCache()) {
                try await Self.assemble(rig, list, deadline: clock.now.addingTimeInterval(budget), clock: clock)
            }
            #expect(plans.refused.isEmpty, "\(plans.refused.map(\.reason))")
            #expect(!plans.deferred.isEmpty && !plans.planned.isEmpty)
            #expect(plans.planned.count + plans.deferred.count == 50)
            // Slowness only defers: the one approval is the exact sum of the rows that were planned, never of the deferred.
            let approvals = plans.planned.flatMap { RenewBatchDriver.approvals($0.plan) }
            #expect(approvals.count == 1 && approvals.first?.amount == plans.planned.reduce(BigUInt()) { $0 + $1.create.amountIn })
            coldDeferred += plans.deferred.count
        }
        #expect(coldDeferred > 0)

        // Aquecida: o guardado do lote (`RenewBatchDriver.feeCache`) lido antes do toque, nas duas redes ao mesmo tempo.
        let cache = OneInchFeeCache()
        let rigs = [try await T.rig(balance: F.amount * 200), try await T.rig(balance: F.amount * 200)]
        let clock = Self.fakeClock()
        for rig in rigs {
            await rig.chain.setFreshSlots(true)
            await rig.oneInch.tickFee { clock.advance(0.4) }
        }
        let rows = [try Self.rows(50, offset: 0), try Self.rows(50, offset: 50)]
        let warmth = await OneInchFeeCache.$current.withValue(cache) {
            await OneInchRateLimiter.$patience.withValue(.patient) {
                async let first = rigs[0].engine.warmOneInchFees(rows[0])
                async let second = rigs[1].engine.warmOneInchFees(rows[1])
                return await [first, second]
            }
        }
        #expect(warmth.map(\.asked) == [50, 50] && warmth.map(\.kept) == [50, 50] && warmth.allSatisfy { !$0.rateLimited })
        for (rig, list) in zip(rigs, rows) {
            let before = await rig.oneInch.feeCalls
            let plans = try await OneInchFeeCache.$current.withValue(cache) {
                try await Self.assemble(rig, list, deadline: clock.now.addingTimeInterval(budget), clock: clock)
            }
            #expect(plans.refused.isEmpty == true && plans.deferred.count == 0 && plans.planned.count == 50,
                    "planned \(plans.planned.count) deferred \(plans.deferred.count) refused \(plans.refused.map(\.reason))")
            // Nenhuma pergunta nova da taxa no toque: as 50 vieram do guardado.
            #expect(await rig.oneInch.feeCalls == before)
            // Uma autorizacao so (a primeira linha do token), no valor exato da soma das 50.
            let approvals = plans.planned.flatMap { RenewBatchDriver.approvals($0.plan) }
            #expect(approvals.count == 1 && approvals.first?.amount == list.reduce(BigUInt()) { $0 + $1.amountIn })
        }
        // Aquecer de novo nao pergunta nada (idempotente).
        let again = await OneInchFeeCache.$current.withValue(cache) { await rigs[0].engine.warmOneInchFees(rows[0]) }
        #expect(again.kept == 50)
        #expect(await rigs[0].oneInch.feeCalls == 50)
    }

    /// 17/12/2026 (the load runs): a very slow phone or network, on the test's clock. Every `/fee-info` takes 30 s, past the
    /// whole assembly budget (25 s) and its grace (15 s) at once, with the real constants. Slowness only defers: nothing is
    /// refused, no row is lost, the one approval is the exact sum of the rows planned, and the deferred go to the next
    /// confirmation.
    @Test("Montagem muito lenta (cada taxa da 1inch em 30 s no relogio do teste): so adia; nada recusado, nenhuma linha perdida, a autorizacao e a soma das montadas")
    func verySlowAssemblyOnlyDefers() async throws {
        let rig = try await T.rig(balance: F.amount * 20)
        let clock = Self.fakeClock()
        await rig.chain.setFreshSlots(true)
        await rig.oneInch.tickFee { clock.advance(30) }
        let list = try Self.rows(10, offset: 200)
        let plans = try await OneInchFeeCache.$current.withValue(OneInchFeeCache()) {
            try await Self.assemble(rig, list, deadline: clock.now.addingTimeInterval(RenewBatchComposer.assemblyBudget), clock: clock)
        }
        #expect(plans.refused.isEmpty, "\(plans.refused.map(\.reason))")
        #expect(!plans.rateLimited)
        #expect(!plans.planned.isEmpty && !plans.deferred.isEmpty)
        let planned = Set(plans.planned.map(\.create.rowID)), deferred = Set(plans.deferred.map(\.rowID))
        #expect(planned.isDisjoint(with: deferred) && planned.union(deferred) == Set(list.map(\.rowID)))
        let approvals = plans.planned.flatMap { RenewBatchDriver.approvals($0.plan) }
        #expect(approvals.count == 1 && approvals.first?.amount == plans.planned.reduce(BigUInt()) { $0 + $1.create.amountIn })
    }

    @Test("Item 1: a pergunta em curso nao se repete (o aquecimento e a montagem juntos), e o guardado cobre a rodada (30 min)")
    func cacheJoinsRunningAndCoversRound() async throws {
        #expect(OneInchFeeCache.lifetime == 30 * 60)
        let clock = RoundClock(Date())
        let cache = OneInchFeeCache(now: { clock.now })
        let calls = Counter()
        let terms = try OneInchFeeTerms(feeBps: 30, whitelistDiscountPercent: 0, whitelist: [])
        let read: @Sendable () async throws -> OneInchFeeTerms = {
            await calls.bump()
            try await Task.sleep(for: .milliseconds(50))
            return terms
        }
        async let a = cache.value("k", read: read)
        async let b = cache.value("k", read: read)
        _ = try await (a, b)
        #expect(await calls.value == 1)
        clock.advance(29 * 60)
        _ = try await cache.value("k", read: read)
        #expect(await calls.value == 1)
        clock.advance(2 * 60)
        _ = try await cache.value("k", read: read)
        #expect(await calls.value == 2)
    }

    @Test("Item 1: a extensao assinada da 1inch e fato da revisao; termos novos mudam o fato, a linha pendente nao o compara")
    func extensionIsReviewFact() async throws {
        let rig = try await T.rig(balance: F.amount * 2)
        let plans = try await Self.assemble(rig, try Self.rows(1, offset: 0), deadline: .distantFuture)
        let plan = try #require(plans.planned.first?.plan)
        let facts = RenewBatchDriver.extensionFacts(plan)
        #expect(facts.count == 1 && facts[0].hasPrefix("ext:") && facts[0].count == 4 + 40)
        let order = try #require(LimitRenewal.oneInchOrder(plan))
        _ = order
        let prep = RenewCreatePrep(chainID: Chain.base.id, plans: plans, combined: plan, remaining: [], remainingExtras: [], excluded: [])
        let row = plans.planned[0].create.rowID.lowercased()
        #expect(RenewBatchDriver.reviewFacts(prep)[row]?.contains(facts[0]) == true)
        // A mesma linha mostrada pendente (sem plano na revisao) entra sem revisao nova: o "ext:" nao e comparado.
        #expect(!RenewBatchDriver.reviewDiffers(prep, shown: [RenewBatchDriver.reviewCostKey: ["0"]],
                                                pendingShown: [row: RenewBatchDriver.identityFact(plans.planned[0].create)])
                || RenewBatchDriver.reviewFacts(prep)[row]?.contains { $0.hasPrefix("approve:") } == true)
        // Mostrada montada com outra extensao: revisao nova.
        var shown = RenewBatchDriver.reviewFacts(prep)
        shown[row] = shown[row]?.map { $0.hasPrefix("ext:") ? "ext:" + String(repeating: "0", count: 40) : $0 }
        #expect(RenewBatchDriver.reviewDiffers(prep, shown: shown, pendingShown: [String: String]()))
        #expect(!RenewBatchDriver.reviewDiffers(prep, shown: RenewBatchDriver.reviewFacts(prep), pendingShown: [String: String]()))
    }
}

extension AuditRound2Tests {
    // MARK: Item 2

    @Test("Item 2: a taxa com 429 na montagem nao recusa: as linhas da 1inch ficam para a seguinte, com o motivo para a tela")
    func feeRateLimitDefers() async throws {
        let rig = try await T.rig(balance: F.amount * 20)
        await rig.chain.setFreshSlots(true)
        await rig.oneInch.limitFee(1)
        let plans = try await Self.assemble(rig, try Self.rows(6, offset: 0), deadline: .distantFuture)
        #expect(plans.refused.isEmpty, "\(plans.refused.map(\.reason))")
        #expect(plans.rateLimited && !plans.deferred.isEmpty && plans.planned.count + plans.deferred.count == 6)
        let prep = RenewCreatePrep(chainID: Chain.base.id, plans: plans, combined: nil, remaining: [], remainingExtras: [], excluded: [])
        #expect(prep.waitReason == .oneInchRateLimited)
        #expect(RenewWaitReason.oneInchRateLimited.text.contains("A 1inch está limitando as chamadas agora"))
        // A autorizacao das montadas e a soma so delas (as que ficaram nao contam).
        let approvals = plans.planned.flatMap { RenewBatchDriver.approvals($0.plan) }
        #expect(approvals.reduce(BigUInt()) { $0 + $1.amount } == plans.planned.reduce(BigUInt()) { $0 + $1.create.amountIn })
        #expect(RenewWaitReason.isRateLimit(HTTPClient.Failure.status(429)) && RenewWaitReason.isRateLimit(OneInchClientError.rejected(429, code: nil)))
        #expect(!RenewWaitReason.isRateLimit(HTTPClient.Failure.status(500)))
    }

    actor Lanes {
        var submitted: [Int] = []
        var inFlight = 0
        var peak = 0
        var started: [Int: Int] = [:]
        var finished: [Int: Int] = [:]
        var tick = 0
        var answers: [Int: [RenewSendAttempt]] = [:]
        var presence: [Int: [[String]??]] = [:]
        var limited: [(Int, Bool)] = []
        func set(_ index: Int, _ list: [RenewSendAttempt]) { answers[index] = list }
        func setPresence(_ index: Int, _ list: [[String]??]) { presence[index] = list }
        func begin(_ index: Int) -> Int {
            tick += 1
            started[index] = tick
            inFlight += 1
            peak = max(peak, inFlight)
            submitted.append(index)
            guard var list = answers[index], !list.isEmpty else { return tick }
            _ = list
            return tick
        }
        func end(_ index: Int) -> RenewSendAttempt {
            tick += 1
            finished[index] = tick
            inFlight -= 1
            guard var list = answers[index], !list.isEmpty else { return .sent(["id\(index)"]) }
            let first = list.removeFirst()
            answers[index] = list
            return first
        }
        func present(_ index: Int) -> [String]?? {
            guard var list = presence[index], !list.isEmpty else { return .some(nil) }
            let first = list.removeFirst()
            presence[index] = list
            return first
        }
        func note(_ index: Int, _ on: Bool) { limited.append((index, on)) }
    }

    static func lanes(_ book: Lanes, count: Int, parallel: Set<Int>, before: Set<Int>,
                      posted: @escaping @Sendable (Int) -> Void = { _ in }) async -> RenewBatchSendReport {
        await RenewBatchSender.send(count: count, sleep: { _ in await Task.yield() }, parallel: parallel, before: before,
                                    limited: { await book.note($0, $1) },
                                    present: { await book.present($0) },
                                    submit: { index in
            // Auditoria 4, INFO b: o motor de mentira espera (a presenca, a autorizacao, a vez) e confere a parada no ultimo
            // instante antes do livro, como o de verdade (`RenewSendGate`).
            try? await Task.sleep(for: .milliseconds(10))
            guard await RenewSendGate.open() else { return .stopped }
            posted(index)
            _ = await book.begin(index)
            try? await Task.sleep(for: .milliseconds(30))
            return await book.end(index)
        })
    }

    @Test("Item 2: o 429 com a conferencia sem resposta espera (a chave esgotada tambem para leituras) e nunca reenvia sem 'nao esta'")
    func rateLimitedPresenceWaits() async throws {
        let book = Lanes()
        await book.set(0, [.rateLimited, .rateLimited])
        // Depois do primeiro 429: sem resposta duas vezes, depois "nao esta"; depois do segundo, "nao esta".
        await book.setPresence(0, [.none, .none, .some(nil), .some(nil)])
        let report = await Self.lanes(book, count: 2, parallel: [], before: [])
        #expect(report.outcomes == [.sent(["id0"]), .sent(["id1"])])
        // Tres envios da 0 (dois 429 e o que saiu), nenhum sem a presenca "nao esta" antes.
        #expect(await book.submitted == [0, 0, 0, 1])
        let notes = await book.limited
        #expect(notes.first.map { $0.0 == 0 && $0.1 } == true && notes.last.map { $0.0 == 0 && !$0.1 } == true)
        // Sem resposta ate a paciencia: incerta, nada reenviado.
        let silent = Lanes()
        await silent.set(0, [.rateLimited])
        await silent.setPresence(0, Array(repeating: .none, count: 100))
        let stuck = await Self.lanes(silent, count: 2, parallel: [], before: [])
        #expect(stuck.outcomes == [.uncertain(nil), .notTried])
        #expect(await silent.submitted == [0])
    }

    // MARK: Item 3

    @Test("Item 3: as da CoW saem de 4 em 4, so depois das com transacao; a 1inch segue uma a uma no trilho dela")
    func cowLaneWidth() async throws {
        let book = Lanes()
        // 0 e 1 levam as autorizacoes; 2 e 7 sao da 1inch; 3...6 e 8...11 so da CoW.
        let cow: Set<Int> = [3, 4, 5, 6, 8, 9, 10, 11]
        let report = await Self.lanes(book, count: 12, parallel: cow, before: [0, 1])
        #expect(report.sent.count == 12)
        let peak = await book.peak
        #expect(peak <= 1 + RenewBatchSender.cowWidth && peak >= 3)
        let started = await book.started, finished = await book.finished
        // Nenhuma da CoW comecou antes de as duas com transacao terminarem.
        let gate = max(finished[0]!, finished[1]!)
        #expect(cow.allSatisfy { started[$0]! > gate })
        // O trilho de uma em uma: 0, 1, 2, 7 na ordem, cada uma depois da anterior terminar.
        #expect(started[1]! > finished[0]! && started[2]! > finished[1]! && started[7]! > finished[2]!)
    }

    @Test("Item 3: a incerta no trilho da CoW para os dois trilhos: a que ja saia termina, nenhuma comeca depois")
    func cowLaneStops() async throws {
        // Auditoria 3 (17/12/2026): este teste comparava o inicio de cada envio com o FIM do envio da 4 no livro de mentira, e
        // falhava 1 vez em 6. A traca das decisoes mostrou dois casos. (1) Erro do envio: o trilho decidia comecar a 8 antes da
        // parada ser anotada, e a tarefa filha so enviava depois dela ("mayStart cow 8 -> true | record 4 goes=false | begin 8").
        // Corrigido: cada envio pede a marca de inicio ao ator logo antes de sair (`SenderState.begin`). (2) Teste mais estrito
        // que a garantia: a parada e decidida quando o ator anota a incerta da 4 (`record`), um passo depois do fim do envio dela.
        //
        // Auditoria 4 (17/12/2026), INFO b: entre a marca de inicio e o envio de verdade o motor ainda espera (a presenca, a
        // autorizacao e a confirmacao, a vez da 1inch: minutos). Agora o motor confere a parada de novo no ultimo instante antes de
        // cada transmissao e de cada envio a um livro (`RenewSendGate`, aqui o envio de mentira, depois da sua espera). A
        // garantia, na ordem do proprio ator: nenhum envio ao livro sem a conferencia "ainda corre" logo antes, nenhuma
        // conferencia (nem marca, nem decisao de comecar) que diga sim depois da parada, salvo os pedidos ja em curso; e as que
        // nao enviaram ficam nao tentadas.
        let book = Lanes()
        await book.set(4, [.uncertain("sem resposta")])
        let log = SenderTrace()
        let cow = Set(0..<12)
        let report = await RenewBatchSender.$trace.withValue({ log.add($0) }) {
            await Self.lanes(book, count: 12, parallel: cow, before: [], posted: { RenewBatchSender.trace?("post \($0)") })
        }
        let lines = log.lines
        let stop = try #require(lines.firstIndex(of: "record 4 goes=false"))
        #expect(report.outcomes[4] == .uncertain("sem resposta"))
        // Nenhuma decisao, marca ou conferencia diz sim depois da parada.
        #expect(lines[stop...].allSatisfy { line in
            !(line.hasPrefix("start ") || line.hasPrefix("mayStart ") || line.hasPrefix("gate ")) || line.hasSuffix("false")
        }, "\(lines)")
        // Cada envio ao livro tem, antes dele, a marca de inicio e a conferencia do ultimo instante (as duas antes da parada).
        for (position, line) in lines.enumerated() where line.hasPrefix("post ") {
            let index = line.dropFirst("post ".count)
            #expect(lines[..<position].contains("start \(index) -> true") && lines[..<position].contains("gate \(index) -> true"), "\(lines)")
        }
        let posted = Set(lines.compactMap { line -> Int? in line.hasPrefix("post ") ? Int(line.dropFirst("post ".count)) : nil })
        for index in 0..<12 where index != 4 {
            #expect(report.outcomes[index] == (posted.contains(index) ? .sent(["id\(index)"]) : .notTried), "\(lines)")
        }
        let submitted = await book.submitted
        // Cada envio de verdade, uma vez so (nada reenviado). Quantas ficam nao tentadas depende do relogio (nao e a garantia).
        #expect(submitted.count == posted.count && Set(submitted) == posted)
    }
}

/// A traca das decisoes do envio (`RenewBatchSender.trace`), na ordem em que o ator as tomou.
final class SenderTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    func add(_ line: String) { lock.withLock { all.append(line) } }
    var lines: [String] { lock.withLock { all } }
}

final class RoundClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ start: Date) { value = start }
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
}
