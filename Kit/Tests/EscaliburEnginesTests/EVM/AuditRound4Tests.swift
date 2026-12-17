@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// A quarta rodada da auditoria de 17/12/2026 no Kit (M-1, L-1 a L-4 e os INFO).
@Suite("Auditoria 4 de 17/12/2026: o reenvio, o que saiu, o desconhecido e a parada", .oneInchOn)
struct AuditRound4Tests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests
    typealias L = EVMLimitOrderTests
    typealias A3 = AuditRound3Tests
    typealias A1 = AuditRound1712Tests
    typealias T = LimitTwinEngineTests
    typealias R = RenewBatchTests
    typealias D = RenewBatchDriverTests

    // MARK: M-1

    enum ResendVerdict { case created, refused, uncertain }

    @Test("M-1: a recusa da CoW no 'Enviar de novo' (InsufficientAllowance depois de o primeiro envio entrar e executar) pergunta ao livro")
    func resendRejectionAsksTheBook() async throws {
        // Auditoria 5, L-2: "the book has it" is the signed order read back by UID; not having it is two 404 reads.
        let notFound = HTTPClient.Failure.status(404)
        let cases: [(lookups: [(any Error)?], same: Bool, verdict: ResendVerdict, reads: Int)] = [
            ([nil], true, .created, 1),
            ([notFound, notFound], true, .refused, 2),
            ([notFound, nil], true, .created, 2),
            ([HTTPClient.Failure.status(502)], true, .uncertain, 1),
            ([notFound, HTTPClient.Failure.status(502)], true, .uncertain, 2),
            // A 200 with another order (or a body that does not read) never counts as this one created.
            ([nil], false, .uncertain, 1),
            ([CoWClientError.badResponse("ordem")], true, .uncertain, 1),
        ]
        for item in cases {
            let cow = FakeCoW()
            await cow.failSubmit(HTTPClient.Failure.status(502))
            let engine = H.engine(cow: cow, sources: [], transport: try H.baseTransport())
            let plan = try await engine.planLimitOrder(try L.request())
            let order = try #require(await engine.services.pendingOrders.entry(plan.id)).plan.order
            let signed = try EVMTestAccounts.sign(plan)
            await #expect(throws: TradeSubmissionUncertain.self) { _ = try await engine.submit(signed, plan: plan) }
            // A resposta do primeiro envio se perdeu; a ordem executou e gastou a autorizacao exata.
            await cow.failSubmit(nil)
            await cow.rejectSubmit("InsufficientAllowance")
            let uid = try L.uid(of: plan)
            let owner = try #require(EVMAddress(bytes: Array(uid[32..<52])))
            await cow.setStatus(CoWOrderStatus(uid: uid, status: .fulfilled, invalidated: false, owner: owner, sellToken: order.sellToken,
                                               buyToken: order.buyToken, receiver: order.receiver,
                                               sellAmount: item.same ? order.sellAmount : order.sellAmount + 1, buyAmount: order.buyAmount,
                                               validTo: order.validTo, executedSellAmount: order.sellAmount, executedBuyAmount: order.buyAmount))
            await cow.setLookups(item.lookups)
            do {
                let ids = try await engine.submit(signed, plan: plan)
                #expect(item.verdict == .created && ids == [Hex.encode(uid, prefix: true)], "\(item.lookups) \(item.same)")
            } catch let refusal as TradeRefusedForSure {
                #expect(item.verdict == .refused && refusal.signedOrder != nil, "\(item.lookups) \(item.same)")
            } catch let uncertain as TradeSubmissionUncertain {
                #expect(item.verdict == .uncertain && uncertain.signedOrder.cancellations == [.onchain], "\(item.lookups) \(item.same)")
            }
            let reads = await cow.orderQuestions, absent = await cow.absentQuestions
            #expect(reads == item.reads && absent == 0, "\(item.lookups)")
        }
    }

    // MARK: L-1

    @Test("L-1: unbroadcast so leva as que este motor nunca entregou a uma transmissao; com envio anterior, vazio e com a nota")
    func unbroadcastNeverNamesHandedTransactions() async throws {
        let engine = try A3.engine()
        let handed = "0x" + String(repeating: "a1", count: 32), never = "0x" + String(repeating: "b2", count: 32)
        await engine.services.broadcastLedger.note(handed)
        let approve = try await engine.planLimitOrder(try E.request(.cow)).transactions.compactMap { $0 as? EVMTransaction }
        try #require(!approve.isEmpty)
        let stopped = EVMBroadcastStopped(sent: [], unsent: [handed.uppercased().replacingOccurrences(of: "0X", with: "0x"), never])
        let fresh = await engine.sessionStopped(stopped, prerequisites: approve, earlier: false)
        #expect(fresh.unbroadcast == [never] && fresh.notes.isEmpty && fresh.sessionChanged)
        // A tentativa anterior ja transmitiu (a entrada dizia `prerequisitesSent`): nada a soltar, e a nota do que esta na rede.
        let again = await engine.sessionStopped(stopped, prerequisites: approve, earlier: true)
        #expect(again.unbroadcast.isEmpty && !again.notes.isEmpty)
        // Parado pelo envio em lote: a mesma forma, com a marca dele.
        var bySender = stopped
        bySender.senderStopped = true
        let sender = await engine.sessionStopped(bySender, prerequisites: approve, earlier: false)
        #expect(sender.senderStopped && !sender.sessionChanged && sender.unbroadcast == [never])
    }

    // MARK: L-3

    @Test("L-3: a entrada que venceu e foi podada entre a leitura e a marca volta com a marca (CoW e 1inch); a marca nunca se perde")
    func markSurvivesPrunedEntry() async throws {
        let engine = try A3.engine()
        let cowStore = engine.services.pendingOrders
        let plan = try await engine.planLimitOrder(try E.request(.cow))
        let entry = try #require(await cowStore.entry(plan.id))
        // Outro plano grava 11 minutos depois: a entrada (sem envio) e podada.
        let other = try #require(await cowStore.entry(try await engine.planLimitOrder(try E.request(.cow)).id))
        let later = Date().addingTimeInterval(11 * 60)
        await cowStore.store(other.plan, now: later)
        #expect(await cowStore.entry(plan.id, now: later) == nil)
        await cowStore.markOrderSent(plan.id, restoring: entry, now: later)
        let restored = await cowStore.entry(plan.id, now: later)
        let cowMark = await cowStore.wasSent(plan.id, now: later)
        #expect(restored?.orderSent == true && cowMark)

        let store = engine.services.pendingOneInch
        let oneInch = try await engine.planLimitOrder(try E.request(.oneInch))
        let oneInchEntry = try #require(await store.entry(oneInch.id))
        await store.store(id: UUID(), cow: nil, oneInch: oneInchEntry.oneInch, now: later)
        #expect(await store.entry(oneInch.id, now: later) == nil)
        await store.update(oneInch.id, now: later, restoring: oneInchEntry) { $0.oneInchSent = true }
        let back = await store.entry(oneInch.id, now: later)
        let oneInchMark = await store.wasSent(oneInch.id, now: later)
        #expect(back?.oneInchSent == true && oneInchMark)
    }

    @Test("L-1 e L-3: o plano vencido sem marca nao devolve como 'nunca saiu' as transacoes que este motor ja transmitiu")
    func expiredPlanKeepsHandedTransactions() async throws {
        let engine = try A3.engine()
        let store = engine.services.pendingOrders
        let plan = try await engine.planLimitOrder(try E.request(.cow))
        let signed = try EVMTestAccounts.sign(plan)
        let entry = try #require(await store.entry(plan.id))
        await store.store(entry.plan, now: Date().addingTimeInterval(-11 * 60))
        let transactions = zip(plan.transactions, signed).filter { $0.0 is EVMTransaction }.map(\.1.id)
        try #require(!transactions.isEmpty)
        for id in transactions { await engine.services.broadcastLedger.note(id) }
        do {
            _ = try await engine.submit(signed, plan: plan)
            Issue.record("o plano vencido sem marca e a recusa certa")
        } catch let refusal as TradeRefusedForSure {
            #expect(refusal.unbroadcast.isEmpty)
        }
    }

    // MARK: L-2

    @Test("L-2: a prova sem veredito com a faixa aberta so da 'continua aberta' com o cancelamento desconhecido de todas as fontes")
    func proofFailureNeedsUnknownCancel() async throws {
        let r = try await T.rig()
        let account = try R.account
        let tx = "0x" + String(repeating: "e7", count: 32)
        await r.chain.setWord(9, 0)
        let old = try A1.soloRecord(slot: 9, tx: tx, savedAt: Date().addingTimeInterval(-3 * 3_600))
        let confirmed: @Sendable (String) async -> TransferStatus? = { _ in .confirmed(detail: nil) }
        #expect(await CancellationWait.replacementState(old, engine: r.engine, account: account, chain: .base, transactionStatus: confirmed,
                                                        transactionUnknown: { _ in false }) == .waiting)
        // O padrao (a regra forte do motor): o leitor de teste sem resposta nunca da "desconhecida".
        #expect(await CancellationWait.replacementState(old, engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: confirmed) == .waiting)
        // Na Ethereum o cancelamento vai pela rota privada: sem o nonce, nunca "desconhecida".
        #expect(EVMTradeEngine.cancellationRoute(.ethereum) == .mevProtected)
        let ethereum = try #require(EVMTradeEngine(chain: .ethereum, services: r.engine.services))
        #expect(!(await ethereum.transactionUnknown(tx, from: account.address)))
    }

    // MARK: INFO a

    @Test("INFO a: so o 404 e 'a 1inch nao tem'; 401/403 sao sem resposta; fora da rodada, a consulta sem resposta nao deixa a lista decidir")
    func onlyNotFoundIsAbsent() async throws {
        let oneInch = FakeOneInch()
        let engine = try A3.engine(oneInch)
        let account = try R.account
        let plan = try await engine.planLimitOrder(try E.request(.oneInch))
        let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
        let hash = Hex.encode(entry.oneInch.orderHash, prefix: true)
        func read(round: Bool) async -> OrderPresence {
            guard round else { return await engine.orderPresence(ids: [hash], account: account, oneInchRecords: []) }
            return await OrderPresenceRound.$current.withValue(OrderPresenceRound()) {
                await engine.orderPresence(ids: [hash], account: account, oneInchRecords: [])
            }
        }
        for round in [true, false] {
            for status in [401, 403, 400, 429, 503] {
                await oneInch.failLookup(HTTPClient.Failure.status(status))
                #expect(await read(round: round) == .unknown, "\(status) \(round)")
            }
            await oneInch.failLookup(HTTPClient.Failure.status(404))
            #expect(await read(round: round) == .absent)
        }
    }

    // MARK: INFO b

    @Test("INFO b: o motor viu o envio em lote parado logo antes de transmitir: a ordem fica nao tentada e os nonces saem")
    func senderStoppedRowIsNotTried() async throws {
        let rows = try R.rows()
        let network = try #require(try R.plan([rows.cow], .cow).networks.first)
        let row = rows.cow.lead.id.lowercased()
        let r = try D.rig()
        await r.s.setApprovals(row, [CoWProtocol.vaultRelayer])
        await r.s.setAnswer(row, .senderStoppedUnsent)
        guard case .sent(let report) = await r.driver.executeCreates(try await D.readyToCreate(r, network)) else { Issue.record("criacao"); return }
        #expect(report.notTried.map(\.rowID) == [row] && report.locked.isEmpty && report.refused.isEmpty)
        #expect(await r.store.released == 1)
    }

    @Test("INFO b: a conferencia do motor (RenewSendGate) diz nao depois da parada; fora do lote, sempre sim")
    func gateClosesAfterStop() async throws {
        #expect(await RenewSendGate.open())
        let gates = SenderTrace()
        let report = await RenewBatchSender.send(count: 3, sleep: { _ in }, present: { _ in .some(nil) }, submit: { index in
            let open = await RenewSendGate.open()
            gates.add("\(index) \(open)")
            return index == 0 ? .uncertain("x") : .sent(["id\(index)"])
        })
        #expect(report.outcomes == [.uncertain("x"), .notTried, .notTried] && gates.lines == ["0 true"])
    }

    // MARK: INFO d

    @Test("INFO d: a troca travada tem o texto dela (nada de 'o app pergunta de novo'), sem travessao")
    func swapLockText() {
        #expect(!EVMTradeEngine.lockedSwap.contains("pergunta de novo") && EVMTradeEngine.lockedSwap.contains("troca"))
        #expect(!EVMTradeEngine.lockedSwap.contains("—") && !EVMTradeEngine.lockedSwap.contains("–"))
    }
}
