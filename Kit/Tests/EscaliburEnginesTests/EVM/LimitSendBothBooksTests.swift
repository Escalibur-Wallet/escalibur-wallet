@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

// O envio da ordem limite nas duas lento e fragil (relato de um dono no Android, 14/12/2026): os ultimos passos levavam 13
// minutos. A espera das transacoes de antes pergunta so pela ultima e depois uma vez pelas outras, com prazo pelo relogio; e o
// registro da 1inch gravado antes do envio so vale como ordem se a assinatura pode ter saido do aparelho.

/// O relogio e a pausa da espera, sem esperar: cada pausa e uma volta, e cada pergunta anota a volta em que foi feita.
final class FakeWaitClock: @unchecked Sendable {
    private let lock = NSLock()
    private let start = ContinuousClock.now
    private var elapsed: Duration = .zero
    private var sleeps = 0
    private var asked: [String: Set<Int>] = [:]

    var now: ContinuousClock.Instant { lock.withLock { start + elapsed } }
    var pauses: Int { lock.withLock { sleeps } }
    var waited: Duration { lock.withLock { elapsed } }

    func sleep(_ duration: Duration) { lock.withLock { elapsed += duration; sleeps += 1 } }
    func advance(_ duration: Duration) { lock.withLock { elapsed += duration } }

    /// A pergunta pelo recibo de `hash` agora: devolve a volta.
    func ask(_ hash: String) -> Int { lock.withLock { asked[hash, default: []].insert(sleeps); return sleeps } }
    func rounds(_ hash: String) -> Set<Int> { lock.withLock { asked[hash] ?? [] } }
}

@Suite("Ordem limite: a espera da confirmacao das transacoes de antes")
struct PrerequisiteWaitTests {
    typealias H = EVMTradeHarness

    enum Answer { case confirmed, failed, pending }

    static func hash(_ n: UInt8) -> String { "0x" + String(repeating: String(format: "%02x", n), count: 32) }

    /// Os recibos pela regra do teste (`answer`, pela volta), com o tempo de cada pergunta (`perCall`) no relogio falso.
    static func transport(_ clock: FakeWaitClock, perCall: Duration = .zero,
                          _ answer: @escaping @Sendable (String, Int) -> Answer) throws -> EVMFixtureTransport {
        let transport = try H.baseTransport()
        let ok = String(decoding: try EVMFixtures.data("eth_getTransactionReceipt-binance8"), as: UTF8.self)
        let failed = ok.replacingOccurrences(of: "\"status\":\"0x1\"", with: "\"status\":\"0x0\"")
        transport.prepend { call in
            guard call.method == "eth_getTransactionReceipt", let hash = (call.params.first as? String)?.lowercased() else { return nil }
            clock.advance(perCall)
            switch answer(hash, clock.ask(hash)) {
            case .confirmed: return Data(ok.utf8)
            case .failed: return Data(failed.utf8)
            case .pending: return EVMFixtures.result("null")
            }
        }
        return transport
    }

    static func engine(_ transport: EVMFixtureTransport, _ clock: FakeWaitClock, attempts: Int = 200) -> EVMTradeEngine {
        let reader = EVMReader(transport: transport, rpc: [Chain.base.id: testProviders("a", "b", "c")], history: [:],
                               privateRelays: testProviders("relay1", "relay2"))
        let policy = EVMConfirmationPolicy(interval: .milliseconds(1_500), attempts: attempts, deadline: .seconds(300),
                                           clock: { clock.now }, sleep: { clock.sleep($0) })
        let services = EVMTradeServices(aggregator: TradeAggregator(sources: []), chainState: FakeTradeChain(), reader: reader, cow: FakeCoW(),
                                        prices: FakeOracle(prices: nil), pendingOrders: EVMPendingLimitOrders(), confirmation: policy)
        return EVMTradeEngine(chain: .base, services: services)!
    }

    @Test("So a ultima e perguntada ate confirmar; as de antes, uma vez so, logo depois")
    func lastFirst() async throws {
        let (first, second, last) = (Self.hash(1), Self.hash(2), Self.hash(3))
        let clock = FakeWaitClock()
        let transport = try Self.transport(clock) { hash, round in hash == last && round < 2 ? .pending : .confirmed }
        let engine = Self.engine(transport, clock)
        #expect(try await engine.waitForConfirmations([first, second, last]))
        #expect(clock.rounds(last) == [0, 1, 2])
        // As de antes nao foram perguntadas enquanto a ultima esperava: uma passada so, na volta em que ela confirmou.
        #expect(clock.rounds(first) == [2] && clock.rounds(second) == [2])
        #expect(clock.pauses == 2)
    }

    @Test("Uma das de antes falhou na rede: a mesma falha de sempre, na passada depois da ultima")
    func earlierFailed() async throws {
        let (first, second, last) = (Self.hash(1), Self.hash(2), Self.hash(3))
        let clock = FakeWaitClock()
        let transport = try Self.transport(clock) { hash, _ in hash == first ? .failed : .confirmed }
        let engine = Self.engine(transport, clock)
        await #expect(throws: EVMEngineFailure.prerequisiteFailed) { try await engine.waitForConfirmations([first, second, last]) }
        #expect(clock.rounds(first) == [0] && clock.rounds(last) == [0])
        // A ultima que falha tambem para tudo, sem perguntar pelas outras.
        let other = FakeWaitClock()
        let failing = Self.engine(try Self.transport(other) { hash, _ in hash == last ? .failed : .confirmed }, other)
        await #expect(throws: EVMEngineFailure.prerequisiteFailed) { try await failing.waitForConfirmations([first, second, last]) }
        #expect(other.rounds(first).isEmpty && other.rounds(second).isEmpty)
    }

    @Test("Uma das de antes ainda sem confirmar depois da ultima: so ela segue sendo perguntada, ate o prazo")
    func earlierStillPending() async throws {
        let (first, second, last) = (Self.hash(1), Self.hash(2), Self.hash(3))
        let clock = FakeWaitClock()
        let transport = try Self.transport(clock) { hash, _ in hash == first ? .pending : .confirmed }
        let engine = Self.engine(transport, clock, attempts: 5)
        await #expect(throws: EVMEngineFailure.prerequisiteTimedOut) { try await engine.waitForConfirmations([first, second, last]) }
        #expect(clock.rounds(last) == [0] && clock.rounds(second) == [0])
        #expect(clock.rounds(first).count > 1)
        // O limite de tentativas continua valendo.
        #expect(clock.pauses < 5)
    }

    @Test("O prazo pelo relogio: com a leitura lenta (os RPCs publicos com 429), a espera acaba em cinco minutos, nao em 13")
    func deadlineByClock() async throws {
        let only = Self.hash(9)
        let clock = FakeWaitClock()
        // Cada pergunta a um operador leva 0,8 s: cada leitura (tres operadores) leva perto de 2,4 s, o caso do relato.
        let transport = try Self.transport(clock, perCall: .milliseconds(800)) { _, _ in .pending }
        // Tentativas que nunca acabariam antes do prazo: quem para e o relogio.
        let engine = Self.engine(transport, clock, attempts: 10_000)
        await #expect(throws: EVMEngineFailure.prerequisiteTimedOut) { try await engine.waitForConfirmations([only]) }
        #expect(clock.waited >= .seconds(300) && clock.waited < .seconds(320))
        #expect(clock.pauses > 0 && clock.pauses < 200)
        // O prazo do app: cinco minutos, alem das 200 tentativas de 1,5 s.
        #expect(EVMConfirmationPolicy.standard.deadline == .seconds(300) && EVMConfirmationPolicy.standard.attempts == 200)
    }

    @Test("Uma transacao so: a mesma espera; nenhuma, nada a esperar")
    func singleAndEmpty() async throws {
        let only = Self.hash(4)
        let clock = FakeWaitClock()
        let engine = Self.engine(try Self.transport(clock) { _, round in round < 1 ? .pending : .confirmed }, clock)
        #expect(try await engine.waitForConfirmation(only))
        #expect(clock.rounds(only) == [0, 1])
        #expect(try await engine.waitForConfirmations([]))
    }
}

@Suite("Ordem da 1inch: o registro gravado antes do envio so vale como ordem se a assinatura pode ter saido", .oneInchOn)
struct OneInchUnsentRecordTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests

    static var account: DerivedAccount { get throws { try EVMTestAccounts.testAccount(on: .base) } }

    /// O motor com os envios da 1inch deste teste (`SendState` proprio, como um processo so dele).
    static func isolated(_ engine: EVMTradeEngine, _ state: OneInchOrderRecords.SendState) -> EVMTradeEngine {
        var services = engine.services
        services.oneInchSendState = state
        return EVMTradeEngine(chain: engine.chain, services: services)!
    }

    @Test("Parado antes do POST (o mesmo que o app morto na espera): o registro e a gemea saem da leitura; durante o envio valiam")
    func neverAttemptedDropped() async throws {
        let state = OneInchOrderRecords.SendState()
        let memory = OneInchSigningMemory(sendState: state)
        let engine = Self.isolated(E.engine(cow: FakeCoW(), oneInch: FakeOneInch(), transport: try H.baseTransport()), state)
        let plan = try await engine.planLimitOrder(E.request(.both))
        let signed = try EVMTestAccounts.sign(plan)
        let signing = try #require(await engine.oneInchSigning(plan: plan, signed: signed))
        let unsent = signing.markedUnsent
        let twin = try #require(unsent.twin)
        #expect(unsent.record.attempted == false && twin.oneInchAttempted == false)
        let stop = LimitSubmitStop()
        let during = AcceptLog()
        do {
            _ = try await engine.submit(signed, plan: plan, beforeOneInch: {}, progress: {
                guard $0.step == .confirming else { return }
                // No meio do envio, como hoje: o registro e a gemea valem (a lista, as somas).
                during.add(memory.records(adding: [unsent.record]).count == 1 && memory.twins(adding: [twin]).count == 1)
                stop.request()
            }, stop: stop)
            Issue.record("o envio devia parar antes da CoW")
        } catch let refusal as TradeRefusedForSure {
            #expect(refusal.stoppedByOwner)
        }
        #expect(during.all == [true])
        #expect(state.idle(unsent.record.orderHash))
        // Acabado o envio sem o POST: nenhum leitor do app recebe o registro nem a gemea.
        #expect(memory.records(adding: [unsent.record]).isEmpty && memory.twins(adding: [twin]).isEmpty)
        #expect(OneInchOrderRecords.afterRead([unsent.record], closed: [], wallets: [plan.walletID], state: state).isEmpty)
        #expect(DualLimitTwin.afterRead([twin], read: [], returned: [], wallets: [plan.walletID], state: state).isEmpty)
        // O motor, de novo: nao lista, e a gemea nao liga nada. Pentest de 15/12/2026, B1: nada disso vai em `closed`, e a gemea
        // volta como veio; quem tira e o app, pelo guardado na hora de gravar (acima, os dois `afterRead` vazios).
        let owner = unsent.record.maker
        let read = await engine.readOneInchOrders(owner: owner, records: [unsent.record], askAPI: false, chainTime: nil)
        #expect(read.entries.isEmpty && read.closed.isEmpty && read.neverSent == [unsent.record.orderHash])
        let open = try await engine.openOrders(account: Self.account, includeOneInch: false, twins: [twin], oneInchRecords: [unsent.record])
        #expect(!open.orders.contains { $0.venue == .oneInch } && open.twins == [twin] && open.oneInchClosed.isEmpty)
        #expect(open.neverSentTwins == [twin.id] && open.oneInchNeverSent == [unsent.record.orderHash])
        #expect(OneInchOrderRecords.afterRead([unsent.record], closed: open.oneInchClosed, wallets: [plan.walletID], state: state).isEmpty)
        #expect(DualLimitTwin.afterRead([twin], read: [twin.id], returned: open.twins, wallets: [plan.walletID], state: state).isEmpty)
        // O registro de antes desta versao (sem a marca), o mesmo: pode ter saido, e fica como sempre.
        var json = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(unsent.record)) as! [String: Any]
        json["attempted"] = nil
        let old = try JSONDecoder().decode(OneInchOrderRecord.self, from: try JSONSerialization.data(withJSONObject: json))
        #expect(old.attempted == nil && signing.record.attempted == nil)
        #expect(memory.records(adding: [old]).count == 1)
        let oldRead = await engine.readOneInchOrders(owner: owner, records: [old], askAPI: false, chainTime: nil)
        #expect(oldRead.entries.count == 1 && oldRead.closed.isEmpty)
    }

    @Test("Tentado (aceito, ou sem resposta certa da 1inch): o registro fica e e listado, tambem noutro processo")
    func attemptedKept() async throws {
        let state = OneInchOrderRecords.SendState()
        let memory = OneInchSigningMemory(sendState: state)
        let oneInch = FakeOneInch()
        await oneInch.failSubmit(HTTPClient.Failure.timeout)
        let engine = Self.isolated(E.engine(oneInch: oneInch, transport: try H.baseTransport()), state)
        let plan = try await engine.planLimitOrder(E.request(.oneInch))
        let signed = try EVMTestAccounts.sign(plan)
        let unsent = try #require(await engine.oneInchSigning(plan: plan, signed: signed)).markedUnsent
        let atPost = AcceptLog()
        await #expect(throws: TradeSubmissionUncertain.self) {
            _ = try await engine.submit(signed, plan: plan, beforeOneInch: {
                // Logo antes do POST: ja vale como tentado neste processo (o app grava a marca aqui).
                atPost.add(!state.idle(unsent.record.orderHash) && memory.records(adding: [unsent.record]).count == 1)
            })
        }
        #expect(atPost.all == [true])
        // A resposta incerta: neste processo, o registro gravado antes (a gravacao da marca recusada) continua valendo.
        #expect(!state.idle(unsent.record.orderHash) && memory.records(adding: [unsent.record]).count == 1)
        // Noutro processo (sem nada na memoria), o gravado como tentado continua sendo uma ordem.
        let fresh = OneInchOrderRecords.SendState()
        let sent = unsent.markedAttempted.record
        #expect(OneInchSigningMemory(sendState: fresh).records(adding: [sent]).count == 1)
        #expect(OneInchOrderRecords.afterRead([sent], closed: [], wallets: [plan.walletID], state: fresh).count == 1)
        let other = Self.isolated(engine, fresh)
        let read = await other.readOneInchOrders(owner: sent.maker, records: [sent], askAPI: false, chainTime: nil)
        #expect(read.entries.count == 1 && read.closed.isEmpty)
        // E o gravado como nao enviado, nesse outro processo, sai.
        #expect(OneInchSigningMemory(sendState: fresh).records(adding: [unsent.record]).isEmpty)
    }

    @Test("A trava: a gravacao da marca recusada antes do POST, nas duas a ordem fica so na CoW e a da 1inch nao sai")
    func gateRefusedDual() async throws {
        let state = OneInchOrderRecords.SendState()
        let cow = FakeCoW(), oneInch = FakeOneInch()
        let engine = Self.isolated(E.engine(cow: cow, oneInch: oneInch, transport: try H.baseTransport()), state)
        let plan = try await engine.planLimitOrder(E.request(.both))
        let signed = try EVMTestAccounts.sign(plan)
        let unsent = try #require(await engine.oneInchSigning(plan: plan, signed: signed)).markedUnsent
        let asked = AcceptLog()
        let result = try await engine.submit(signed, plan: plan, oneInchGate: { asked.add(true); return false }, progress: { _ in }, stop: nil)
        #expect(asked.all == [true])
        // A da CoW foi aceita: a ordem fica so nela, sem gemea e sem ordem assinada a cancelar (a da 1inch nunca saiu).
        #expect(await cow.submitted.count == 1 && result.ids.count == 1)
        #expect(result.note == EVMTradeEngine.oneInchNotMarkedCoW && result.twin == nil && result.signedOrder == nil)
        #expect(await oneInch.submitted.isEmpty)
        // O app le que a da 1inch nao saiu, e tira o registro gravado antes; nenhum leitor o mostra.
        #expect(await engine.oneInchLeftDevice(plan: plan) == false)
        #expect(OneInchOrderRecords.neverSent(unsent.record, state: state))
        #expect(OneInchSigningMemory(sendState: state).records(adding: [unsent.record]).isEmpty)
    }

    @Test("A trava: so na 1inch, a recusa certa de que nao saiu; no reenvio (a marca ja gravada no primeiro), o envio segue")
    func gateRefusedSoloAndResend() async throws {
        let state = OneInchOrderRecords.SendState()
        let oneInch = FakeOneInch()
        let engine = Self.isolated(E.engine(oneInch: oneInch, transport: try H.baseTransport()), state)
        let plan = try await engine.planLimitOrder(E.request(.oneInch))
        let signed = try EVMTestAccounts.sign(plan)
        do {
            _ = try await engine.submit(signed, plan: plan, oneInchGate: { false }, progress: { _ in }, stop: nil)
            Issue.record("a ordem nao devia sair")
        } catch let refusal as TradeRefusedForSure {
            #expect(refusal.reason == EVMTradeEngine.oneInchNotMarked && !refusal.stoppedByOwner && refusal.signedOrder == nil)
        }
        #expect(await oneInch.submitted.isEmpty)
        #expect(await engine.oneInchLeftDevice(plan: plan) == false)
        // Gravou: a ordem sai. A 1inch sem resposta certa: o registro gravado como tentado fica.
        await oneInch.failSubmit(HTTPClient.Failure.timeout)
        await #expect(throws: TradeSubmissionUncertain.self) {
            _ = try await engine.submit(signed, plan: plan, oneInchGate: { true }, progress: { _ in }, stop: nil)
        }
        // (O falso so anota o envio aceito; o incerto foi tentado: o motor diz que a ordem saiu do aparelho.)
        #expect(await engine.oneInchLeftDevice(plan: plan))
        // O "Enviar de novo" com a gravacao recusada: a marca ja esta gravada desde o primeiro envio, e a ordem pode estar la.
        await oneInch.failSubmit(nil)
        _ = try await engine.submit(signed, plan: plan, oneInchGate: { false }, progress: { _ in }, stop: nil)
        #expect(await oneInch.submitted.count == 1)
    }

    @Test("Pentest de 15/12/2026, B3: o envio que parou antes de sair do aparelho nao e recusa da 1inch; nas duas fica so na CoW, e nada a cancelar")
    func notSentBeforeHTTP() async throws {
        for venue in [LimitOrderVenue.both, .oneInch] {
            let state = OneInchOrderRecords.SendState()
            let cow = FakeCoW(), oneInch = FakeOneInch()
            let engine = Self.isolated(E.engine(cow: cow, oneInch: oneInch, transport: try H.baseTransport()), state)
            let plan = try await engine.planLimitOrder(E.request(venue))
            let signed = try EVMTestAccounts.sign(plan)
            await oneInch.failSubmit(OneInchClientError.notSent)
            if venue == .both {
                let result = try await engine.submit(signed, plan: plan, oneInchGate: { true }, progress: { _ in }, stop: nil)
                #expect(result.ids.count == 1 && result.note == EVMTradeEngine.oneInchNotSentCoW)
                #expect(result.twin == nil && result.signedOrder == nil)
            } else {
                do {
                    _ = try await engine.submit(signed, plan: plan, oneInchGate: { true }, progress: { _ in }, stop: nil)
                    Issue.record("nao devia sair")
                } catch let refusal as TradeRefusedForSure {
                    #expect(refusal.reason == EVMTradeEngine.oneInchNotSent && refusal.signedOrder == nil && !refusal.rateLimited)
                }
            }
            // O app le que a da 1inch nao saiu e tira o registro gravado antes.
            #expect(await engine.oneInchLeftDevice(plan: plan) == false)
        }
    }

    @Test("Pentest de 15/12/2026, F2: a sessao que assinou e conferida logo antes do POST a 1inch; mudou, a parte da 1inch nao sai do aparelho")
    func sessionCheckedBeforeOneInchPost() async throws {
        for venue in [LimitOrderVenue.both, .oneInch] {
            for same in [false, true] {
                let state = OneInchOrderRecords.SendState()
                let cow = FakeCoW(), oneInch = FakeOneInch()
                let engine = Self.isolated(E.engine(cow: cow, oneInch: oneInch, transport: try H.baseTransport()), state)
                let plan = try await engine.planLimitOrder(E.request(venue))
                let signed = try EVMTestAccounts.sign(plan)
                let check: @Sendable () async -> Bool = { same }
                if same {
                    let result = try await engine.submit(signed, plan: plan, oneInchGate: { true }, stillSameSession: check,
                                                         progress: { _ in }, stop: nil)
                    #expect(result.ids.count == (venue == .both ? 2 : 1))
                    #expect(await oneInch.submitted.count == 1)
                    #expect(await engine.oneInchLeftDevice(plan: plan))
                } else {
                    // Auditoria 3 de 17/12/2026, L-B: a sessao e conferida antes de cada transmissao (as autorizacoes) e antes da
                    // CoW: travada desde a assinatura, nada sai, nem a autorizacao, nem a CoW das duas (antes, a CoW saia e a
                    // 1inch nao: o par pela metade).
                    do {
                        _ = try await engine.submit(signed, plan: plan, oneInchGate: { true }, stillSameSession: check, progress: { _ in }, stop: nil)
                        Issue.record("nao devia sair")
                    } catch let refusal as TradeRefusedForSure {
                        #expect(refusal.sessionChanged && refusal.reason == RenewBatchDriver.lockedCreate && refusal.signedOrder == nil)
                        let transactions = zip(plan.transactions, signed).filter { $0.0 is EVMTransaction }.map(\.1.id)
                        #expect(refusal.unbroadcast == transactions && !transactions.isEmpty)
                    }
                    #expect(await cow.submitted.isEmpty)
                }
                #expect(await oneInch.sessionChecks == (same ? 1 : 0))
                if !same {
                    #expect(await oneInch.submitted.isEmpty)
                    #expect(await engine.oneInchLeftDevice(plan: plan) == false)
                }
            }
        }
    }

    @Test("Auditoria 3, L-B: a sessao que muda so logo antes do POST a 1inch: so na 1inch e a recusa de 'o app travou'; nas duas, a CoW ja saiu")
    func sessionChangedRightBeforeOneInchPost() async throws {
        actor Calls {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        for venue in [LimitOrderVenue.both, .oneInch] {
            let state = OneInchOrderRecords.SendState()
            let cow = FakeCoW(), oneInch = FakeOneInch()
            let engine = Self.isolated(E.engine(cow: cow, oneInch: oneInch, transport: try H.baseTransport()), state)
            let plan = try await engine.planLimitOrder(E.request(venue))
            let signed = try EVMTestAccounts.sign(plan)
            // As conferencias antes da 1inch: uma por transacao, e a da CoW nas duas. A seguinte (a da 1inch) diz que travou.
            let before = plan.transactions.filter { $0 is EVMTransaction }.count + (venue == .both ? 1 : 0)
            let calls = Calls()
            let check: @Sendable () async -> Bool = { await calls.next() <= before }
            if venue == .both {
                let result = try await engine.submit(signed, plan: plan, oneInchGate: { true }, stillSameSession: check, progress: { _ in }, stop: nil)
                #expect(result.ids.count == 1 && result.note == EVMTradeEngine.oneInchNotSentCoW)
                #expect(await cow.submitted.count == 1)
            } else {
                do {
                    _ = try await engine.submit(signed, plan: plan, oneInchGate: { true }, stillSameSession: check, progress: { _ in }, stop: nil)
                    Issue.record("nao devia sair")
                } catch let refusal as TradeRefusedForSure {
                    #expect(refusal.reason == EVMTradeEngine.oneInchNotSent && refusal.sessionChanged && refusal.prerequisitesConfirmed)
                    #expect(refusal.unbroadcast.isEmpty)
                }
            }
            #expect(await oneInch.submitted.isEmpty)
        }
    }

    @Test("Pentest de 15/12/2026, B8: o lote usa a mesma trava; recusada a gravacao, a 1inch nao sai e o registro nao enviado sai")
    func batchNetworkGate() async throws {
        for gate in [false, true] {
            let state = OneInchOrderRecords.SendState()
            let cow = FakeCoW(), oneInch = FakeOneInch()
            let engine = Self.isolated(E.engine(cow: cow, oneInch: oneInch, transport: try H.baseTransport()), state)
            let request = try E.request(.both)
            let plan = try await engine.planLimitOrder(request)
            let signed = try EVMTestAccounts.sign(plan)
            let log = AcceptLog()
            let network = EngineRenewBatchNetwork(
                engine: engine, chain: .base, account: request.account, oneInchRecords: { [] }, twins: { [] }, status: { _ in nil },
                balance: { nil }, assets: { _ in nil }, beforeOneInch: { log.add(true) },
                oneInchGate: { _, _ in gate }, oneInchNotSent: { _, _ in log.add(false) })
            let submission = try await network.submit(signed, plan: plan, stillSameSession: { true })
            #expect(await cow.submitted.count == 1)
            let posted = await oneInch.submitted.count
            if gate {
                // Gravou a marca: a 1inch recebe, e o registro fica.
                #expect(log.all == [true] && submission.ids.count == 2 && posted == 1)
            } else {
                // Recusada: so a CoW; o app tira o registro gravado antes como nao enviado (`oneInchNotSent`).
                #expect(log.all == [true, false] && submission.ids.count == 1 && posted == 0)
                #expect(submission.note == EVMTradeEngine.oneInchNotMarkedCoW)
            }
        }
    }

    @Test("Os fluxos de antes (`beforeOneInch`, o lote): a trava e sempre verdadeira, e a ordem sai como sempre")
    func legacyHookPosts() async throws {
        let oneInch = FakeOneInch()
        let engine = Self.isolated(E.engine(oneInch: oneInch, transport: try H.baseTransport()), OneInchOrderRecords.SendState())
        let plan = try await engine.planLimitOrder(E.request(.oneInch))
        let ran = AcceptLog()
        let result = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: { ran.add(true) })
        #expect(ran.all == [true] && result.ids.count == 1)
        #expect(await oneInch.submitted.count == 1)
    }

    @Test("A marca so passa de \"nao saiu\" para \"pode ter saido\": o Enviar de novo grava antes do envio e nao a desfaz")
    func stickyMark() async throws {
        let p = try await OneInchRecordTests.placed(.both)
        let state = OneInchOrderRecords.SendState()
        let unsent = p.signing.markedUnsent, sent = p.signing.markedAttempted
        let twinUnsent = try #require(unsent.twin), twinSent = try #require(sent.twin)
        // O registro: tentado (ou de antes, nil) por cima de "nao saiu" nao volta.
        #expect(OneInchOrderRecords.adding(unsent.record, to: [sent.record], state: state) == [sent.record])
        #expect(OneInchOrderRecords.adding(unsent.record, to: [p.signing.record], state: state).first?.attempted == nil)
        #expect(OneInchOrderRecords.adding(sent.record, to: [unsent.record], state: state) == [sent.record])
        // O que nunca saiu de outro envio, ja acabado, sai junto ao gravar outro.
        var stale = OneInchOrderRecord(order: p.order, orderHash: [UInt8](repeating: 7, count: 32), cowUID: nil, walletID: p.plan.walletID)
        stale.attempted = false
        #expect(OneInchOrderRecords.adding(sent.record, to: [stale], state: state) == [sent.record])
        // A gemea, o mesmo.
        #expect(DualLimitTwin.adding(twinUnsent, to: [twinSent]).first?.oneInchAttempted == true)
        #expect(DualLimitTwin.adding(twinUnsent, to: [try #require(p.signing.twin)]).first?.oneInchAttempted == nil)
        #expect(DualLimitTwin.adding(twinSent, to: [twinUnsent]).first?.oneInchAttempted == true)
        #expect(DualLimitTwin.adding(twinUnsent, to: nil) == [twinUnsent])
        // Duas copias juntas pela leitura: "pode ter saido" ganha.
        #expect(twinUnsent.merging(twinSent).oneInchAttempted == true && twinSent.merging(twinUnsent).oneInchAttempted == true)
        #expect(twinUnsent.merging(twinUnsent).oneInchAttempted == false)
        #expect(twinUnsent.merging(try #require(p.signing.twin)).oneInchAttempted == nil)
    }

    @Test("Pentest de 15/12/2026, B1: a leitura que viu o registro como nunca enviado nao tira o que o Enviar de novo marcou durante ela")
    func staleReadKeepsResent() async throws {
        let state = OneInchOrderRecords.SendState()
        let engine = Self.isolated(E.engine(cow: FakeCoW(), oneInch: FakeOneInch(), transport: try H.baseTransport()), state)
        let plan = try await engine.planLimitOrder(E.request(.both))
        let signed = try EVMTestAccounts.sign(plan)
        let signing = try #require(await engine.oneInchSigning(plan: plan, signed: signed))
        let unsent = signing.markedUnsent, sent = signing.markedAttempted
        let twinUnsent = try #require(unsent.twin), twinSent = try #require(sent.twin)
        // A leitura comeca com o registro e a gemea gravados como nunca enviados (nenhum envio em curso).
        let open = try await engine.openOrders(account: Self.account, includeOneInch: false, twins: [twinUnsent], oneInchRecords: [unsent.record])
        // Durante ela, o "Enviar de novo" grava a marca de tentado e a ordem vai a 1inch (o processo terminou o envio).
        state.noteAttempted(unsent.record.orderHash)
        let records = OneInchOrderRecords.adding(sent.record, to: [unsent.record], state: state)
        let twins = DualLimitTwin.adding(twinSent, to: [twinUnsent])
        // A leitura velha chega depois: o registro e a gemea tentados ficam.
        #expect(OneInchOrderRecords.afterRead(records, closed: open.oneInchClosed, wallets: [plan.walletID], state: state) == [sent.record])
        let after = DualLimitTwin.afterRead(twins, read: [twinUnsent.id], returned: open.twins, wallets: [plan.walletID], state: state)
        #expect(after.count == 1 && after.first?.oneInchAttempted == true)
        // Noutro processo (nada em memoria), o tentado tambem fica; so o que continua nunca enviado sai.
        let fresh = OneInchOrderRecords.SendState()
        #expect(OneInchOrderRecords.afterRead([sent.record], closed: open.oneInchClosed, wallets: [plan.walletID], state: fresh) == [sent.record])
        #expect(DualLimitTwin.afterRead([twinSent], read: [twinSent.id], returned: open.twins, wallets: [plan.walletID], state: fresh).count == 1)
        #expect(DualLimitTwin.afterRead([twinUnsent], read: [twinUnsent.id], returned: open.twins, wallets: [plan.walletID], state: fresh).isEmpty)
    }

    @Test("Pentest de 15/12/2026, B2: a gemea nova (outro hash da 1inch) para a mesma CoW nao herda o \"pode ter saido\" da antiga")
    func twinMarkOnlySameHash() async throws {
        let p = try await OneInchRecordTests.placed(.both)
        let sent = try #require(p.signing.markedAttempted.twin)
        let base = try #require(p.signing.markedUnsent.twin)
        var other = DualLimitTwin(walletID: base.walletID, chainID: base.chainID, cowUID: base.cowUID,
                                  oneInchHash: "0x" + String(repeating: "cd", count: 32), oneInchSlot: base.oneInchSlot, validTo: base.validTo,
                                  sellAssetID: base.sellAssetID, buyAssetID: base.buyAssetID, sellAmount: base.sellAmount, minimumBuy: base.minimumBuy)
        other.oneInchAttempted = false
        #expect(other.id == sent.id)
        let stored = DualLimitTwin.adding(other, to: [sent])
        #expect(stored.count == 1 && stored.first?.oneInchAttempted == false && stored.first?.oneInchHash == other.oneInchHash)
        // A mesma ordem, como antes: herda.
        #expect(DualLimitTwin.adding(try #require(p.signing.markedUnsent.twin), to: [sent]).first?.oneInchAttempted == true)
        // A copia lida da antiga nao passa por cima da nova guardada.
        let after = DualLimitTwin.afterRead(stored, read: [sent.id], returned: [sent], wallets: [p.plan.walletID], state: OneInchOrderRecords.SendState())
        #expect(after.isEmpty || after.first?.oneInchHash == other.oneInchHash)
    }

    @Test("Os envios do processo: em curso ou tentado, o registro vale; os dois acabados sem tentativa, nao")
    func sendState() {
        let state = OneInchOrderRecords.SendState()
        let hash = "0x" + String(repeating: "ab", count: 32)
        #expect(state.idle(hash))
        state.begin(hash)
        state.begin(hash.uppercased().replacingOccurrences(of: "0X", with: "0x"))
        state.end(hash)
        #expect(!state.idle(hash))
        state.end(hash)
        #expect(state.idle(hash))
        state.end(hash)
        #expect(state.idle(hash))
        state.noteAttempted(hash)
        #expect(!state.idle(hash))
    }
}
