@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// A terceira rodada da auditoria de 17/12/2026 no Kit (M-A, M-B, L-A, L-B, L-C e os INFO).
@Suite("Auditoria 3 de 17/12/2026: o que saiu, a lista inteira e a espera", .oneInchOn)
struct AuditRound3Tests {
    typealias F = EVMTradeFixtures
    typealias E = EVMOneInchEngineTests
    typealias T = LimitTwinEngineTests
    typealias R = RenewBatchTests
    typealias A1 = AuditRound1712Tests

    static func engine(_ oneInch: FakeOneInch = FakeOneInch(), chain: FakeOneInchChain = FakeOneInchChain(ceiling: F.amount)) throws -> EVMTradeEngine {
        E.engine(state: FakeTradeChain(tokenBalance: F.amount), oneInch: oneInch, oneInchChain: chain,
                 transport: try EVMTradeHarness.baseTransport())
    }

    // MARK: M-A

    @Test("M-A: CoW, nunca enviado e vencido: recusa certa; a ordem enviada e vencida: o erro incerto de sempre")
    func cowSentThenExpired() async throws {
        let engine = try Self.engine()
        let store = engine.services.pendingOrders
        // Nunca enviado, guardado ha 11 minutos: a recusa certa (H2, como antes).
        let never = try await engine.planLimitOrder(try E.request(.cow))
        let neverEntry = try #require(await store.entry(never.id))
        await store.store(neverEntry.plan, now: Date().addingTimeInterval(-11 * 60))
        await #expect(throws: TradeRefusedForSure.self) { _ = try await engine.submit([], plan: never) }

        // A ordem foi a CoW (POST sem resposta) e o plano passou do validTo: a entrada sai, mas a marca de envio fica.
        let sent = try await engine.planLimitOrder(try E.request(.cow))
        let entry = try #require(await store.entry(sent.id))
        let validTo = Date(timeIntervalSince1970: TimeInterval(try #require(CoWProtocol.validTo(ofUID: entry.plan.uid))))
        await store.markOrderSent(sent.id)
        let filler = try await engine.planLimitOrder(try E.request(.cow))
        let fillerEntry = try #require(await store.entry(filler.id))
        // Uma gravacao depois do validTo limpa as vencidas (a do plano enviado sai).
        await store.store(fillerEntry.plan, now: validTo.addingTimeInterval(3_600))
        #expect(await store.entry(sent.id, now: validTo.addingTimeInterval(3_600)) == nil)
        let sentMark = await store.wasSent(sent.id), finished = await store.wasFinished(sent.id)
        #expect(sentMark && !finished)
        await #expect(throws: SendEngineError.self) { _ = try await engine.submit([], plan: sent) }
        // A marca dura ate 24 h depois do validTo.
        #expect(await store.wasSent(sent.id, now: validTo.addingTimeInterval(86_000)))
        #expect(!(await store.wasSent(sent.id, now: validTo.addingTimeInterval(86_401))))
    }

    @Test("M-A: so a autorizacao saiu (a ordem nao) e o plano venceu: o erro incerto, nunca a recusa certa")
    func prerequisitesSentThenExpired() async throws {
        let engine = try Self.engine()
        let store = engine.services.pendingOrders
        let plan = try await engine.planLimitOrder(try E.request(.cow))
        let entry = try #require(await store.entry(plan.id))
        let validTo = Date(timeIntervalSince1970: TimeInterval(try #require(CoWProtocol.validTo(ofUID: entry.plan.uid))))
        await store.markPrerequisitesSent(plan.id)
        let filler = try #require(await store.entry(try await engine.planLimitOrder(try E.request(.cow)).id))
        await store.store(filler.plan, now: validTo.addingTimeInterval(60))
        await #expect(throws: SendEngineError.self) { _ = try await engine.submit([], plan: plan) }
    }

    @Test("M-A: 1inch e nas duas: a transacao de antes, a CoW ou a 1inch enviada e o plano vencido: incerto; nada enviado: recusa certa")
    func oneInchSentThenExpired() async throws {
        let engine = try Self.engine()
        let store = engine.services.pendingOneInch
        // Nunca enviado: recusa certa.
        let never = try await engine.planLimitOrder(try E.request(.oneInch))
        let neverEntry = try #require(await store.entry(never.id))
        await store.store(id: never.id, cow: nil, oneInch: neverEntry.oneInch, now: Date().addingTimeInterval(-11 * 60))
        await #expect(throws: TradeRefusedForSure.self) { _ = try await engine.submit([], plan: never) }

        for mark in 0..<3 {
            let plan = try await engine.planLimitOrder(try E.request(.oneInch))
            let entry = try #require(await store.entry(plan.id))
            let validTo = Date(timeIntervalSince1970: TimeInterval(OneInchProtocol.expiration(ofTraits: entry.oneInch.order.makerTraits)))
            await store.update(plan.id) { entry in
                switch mark {
                case 0: entry.prerequisitesSent = true
                case 1: entry.cowSent = true
                default: entry.oneInchSent = true
                }
            }
            await store.store(id: UUID(), cow: nil, oneInch: entry.oneInch, now: validTo.addingTimeInterval(60))
            #expect(await store.entry(plan.id, now: validTo.addingTimeInterval(60)) == nil)
            await #expect(throws: SendEngineError.self) { _ = try await engine.submit([], plan: plan) }
        }

        // A 1inch que nem saiu do aparelho (`notSent`) sem nada mais enviado: a marca sai.
        let notSent = try await engine.planLimitOrder(try E.request(.oneInch))
        await store.update(notSent.id) { $0.oneInchSent = true }
        #expect(await store.wasSent(notSent.id))
        await store.update(notSent.id) { $0.oneInchSent = false }
        await store.forgetSentIfNothingSent(notSent.id)
        #expect(!(await store.wasSent(notSent.id)))
        // Com a transacao de antes enviada, fica.
        await store.update(notSent.id) { $0.prerequisitesSent = true }
        await store.forgetSentIfNothingSent(notSent.id)
        #expect(await store.wasSent(notSent.id))
    }

    // MARK: M-B

    @Test("M-B: na leitura do bloco, o hash fora da lista e perguntado pelo hash mesmo com a faixa aberta; sem resposta certa, sem resposta")
    func presenceAsksByHashWithSlotOpen() async throws {
        let oneInch = FakeOneInch()
        let engine = try Self.engine(oneInch)
        let account = try R.account
        // A ordem enviada aqui (sem resposta da 1inch): a faixa dela e conhecida e esta aberta na rede.
        let plan = try await engine.planLimitOrder(try E.request(.oneInch))
        let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
        await engine.services.pendingOneInch.update(plan.id) { $0.oneInchSent = true }
        let hash = Hex.encode(entry.oneInch.orderHash, prefix: true)
        let listed = OneInchListedOrder(order: entry.oneInch.order, orderHash: entry.oneInch.orderHash, remainingMakerAmount: nil, createdAt: nil)
        func read() async -> OrderPresence {
            await OrderPresenceRound.$current.withValue(OrderPresenceRound()) {
                await engine.orderPresence(ids: [hash], account: account, oneInchRecords: [])
            }
        }
        // A lista (cortada ou atrasada) sem ela, a consulta pelo hash com ela: existe (antes: "ausente", sem perguntar).
        await oneInch.answerLookup(listed)
        let lookups = await oneInch.lookups
        #expect(await read() == .exists)
        #expect(await oneInch.lookups == lookups + 1)
        // A consulta sem resposta certa (5xx, 429): sem resposta, nunca ausente.
        await oneInch.answerLookup(nil)
        await oneInch.failLookup(HTTPClient.Failure.status(503))
        #expect(await read() == .unknown)
        await oneInch.failLookup(HTTPClient.Failure.status(429))
        #expect(await read() == .unknown)
        // A 1inch diz que nao tem (404, ou nil): ausente.
        await oneInch.failLookup(HTTPClient.Failure.status(404))
        #expect(await read() == .absent)
        await oneInch.failLookup(nil)
        #expect(await read() == .absent)
        // A lista que nao veio inteira: sem resposta (nunca a lista pela metade).
        await oneInch.failList(OneInchOwnerListIncomplete(pagesRead: 20))
        #expect(await read() == .unknown)
    }

    // MARK: L-A

    static func pairRecord(oneInchTx: String, cowTx: String?, savedAt: Date) throws -> LimitRenewal {
        var record = try A1.soloRecord(slot: 9, tx: oneInchTx, savedAt: savedAt)
        var replacement = LimitRenewal.Replacement(
            oldOrderID: "0x" + String(repeating: "aa", count: 56), oldVenue: .both, cowCancelTx: cowTx,
            oneInchHash: R.hash(0x52), oneInchSlot: 9, oneInchCancelTx: oneInchTx,
            oneInchCancelBase: OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32)),
            shownSold: 0, savedAt: savedAt)
        replacement.cancelSavedAt = savedAt
        record.replacement = replacement
        return record
    }

    @Test("L-A: o cancelamento pendente (lento) nunca da 'continua aberta'; so o desconhecido das fontes, com a faixa aberta")
    func pendingCancelKeepsWaiting() async throws {
        let r = try await T.rig()
        let account = try R.account
        let tx = "0x" + String(repeating: "cf", count: 32)
        await r.chain.setWord(9, 0)
        let pending: @Sendable (String) async -> TransferStatus? = { _ in .pending }
        let old = try A1.soloRecord(slot: 9, tx: tx, savedAt: Date().addingTimeInterval(-3 * 3_600))
        // Pendente numa fonte (lenta): espera, ate as 24 h.
        #expect(await CancellationWait.replacementState(old, engine: r.engine, account: account, chain: .base, transactionStatus: pending,
                                                        transactionUnknown: { _ in false }) == .waiting)
        // Desconhecida de todas as fontes: a antiga continua aberta.
        #expect(await CancellationWait.replacementState(old, engine: r.engine, account: account, chain: .base, transactionStatus: pending,
                                                        transactionUnknown: { _ in true }) == .gone(CancellationWait.replacementStillOpen))
        // Sem o leitor dizer (o motor de teste sem resposta): nunca o veredito.
        #expect(await CancellationWait.replacementState(old, engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: pending) == .waiting)
    }

    @Test("L-A: o par com o cancelamento da CoW confirmado (ou fora da cadeia) nunca ouve 'continua aberta'; com os dois desconhecidos, sim")
    func pairWithCoWConfirmedKeepsWaiting() async throws {
        let r = try await T.rig()
        let account = try R.account
        let oneInchTx = "0x" + String(repeating: "d1", count: 32)
        let cowTx = "0x" + String(repeating: "d2", count: 32)
        await r.chain.setWord(9, 0)
        let savedAt = Date().addingTimeInterval(-3_600)
        let status: @Sendable (String) async -> TransferStatus? = { $0 == cowTx ? .confirmed(detail: nil) : .pending }
        let onlyOneInchUnknown: @Sendable (String) async -> Bool = { $0 == oneInchTx }
        let pair = try Self.pairRecord(oneInchTx: oneInchTx, cowTx: cowTx, savedAt: savedAt)
        #expect(await CancellationWait.replacementState(pair, engine: r.engine, account: account, chain: .base, transactionStatus: status,
                                                        transactionUnknown: onlyOneInchUnknown) == .waiting)
        // O da CoW fora da cadeia (sem transacao): a metade da CoW pode estar cancelada; espera.
        let offchain = try Self.pairRecord(oneInchTx: oneInchTx, cowTx: nil, savedAt: savedAt)
        #expect(await CancellationWait.replacementState(offchain, engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: { _ in .pending }, transactionUnknown: onlyOneInchUnknown) == .waiting)
        // Os dois cancelamentos desconhecidos das fontes e a faixa aberta: as duas continuam, e o texto e verdade.
        #expect(await CancellationWait.replacementState(pair, engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: { _ in .pending }, transactionUnknown: { _ in true })
                == .gone(CancellationWait.replacementStillOpen))
    }

    // MARK: L-B, L-C e INFO ii no condutor

    typealias D = RenewBatchDriverTests

    @Test("INFO ii: a que levava a autorizacao foi recusada com a autorizacao ja confirmada na rede: a dependente sai")
    func landedApprovalLetsDependentsGo() async throws {
        let rows = try R.rows()
        let network = try #require(try R.plan([rows.cow, rows.oneInch], .cow).networks.first)
        let carrier = rows.cow.lead.id.lowercased()
        let dependent = try #require(D.extras(network).first)
        let r = try D.rig()
        await r.s.setApprovals(carrier, [CoWProtocol.vaultRelayer])
        await r.s.setAnswer(carrier, .refusedLanded)
        guard case .sent(let report) = await r.driver.executeCreates(try await D.readyToCreate(r, network)) else { Issue.record("criacao"); return }
        #expect(report.refused.map(\.create.rowID) == [carrier])
        #expect(report.created.map(\.create.rowID) == [dependent.rowID])
        // Nada a soltar: a autorizacao confirmou (o nonce foi usado).
        #expect(await r.store.released == 0)
    }

    @Test("L-C: a recusa com nada transmitido (o plano vencido) solta os nonces anotados; a trava antes da transmissao tambem")
    func refusalWithNothingBroadcastReleasesNonces() async throws {
        let rows = try R.rows()
        let network = try #require(try R.plan([rows.cow], .cow).networks.first)
        let carrier = rows.cow.lead.id.lowercased()
        // O plano vencido: recusa certa, os nonces anotados saem da fila.
        let expired = try D.rig()
        await expired.s.setApprovals(carrier, [CoWProtocol.vaultRelayer])
        await expired.s.setAnswer(carrier, .refusedUnsent)
        guard case .sent(let report) = await expired.driver.executeCreates(try await D.readyToCreate(expired, network)) else { Issue.record("criacao"); return }
        #expect(report.refused.map(\.create.rowID) == [carrier])
        let (noted, released) = (await expired.store.nonces, await expired.store.released)
        #expect(noted == 1 && released == 1)
        // L-B: o motor viu a trava antes de transmitir a autorizacao: "o app travou" (nao recusa), e os nonces saem.
        let locked = try D.rig()
        await locked.s.setApprovals(carrier, [CoWProtocol.vaultRelayer])
        await locked.s.setAnswer(carrier, .lockedUnsent)
        guard case .sent(let lockedReport) = await locked.driver.executeCreates(try await D.readyToCreate(locked, network)) else { Issue.record("criacao"); return }
        #expect(lockedReport.locked.map(\.rowID) == [carrier] && lockedReport.refused.isEmpty)
        #expect(await locked.store.released == 1)
        // A recusa de sempre (sem saber o que saiu): nada solto, como antes.
        let plain = try D.rig()
        await plain.s.setApprovals(carrier, [CoWProtocol.vaultRelayer])
        await plain.s.setAnswer(carrier, .refused)
        guard case .sent = await plain.driver.executeCreates(try await D.readyToCreate(plain, network)) else { Issue.record("criacao"); return }
        #expect(await plain.store.released == 0)
    }

    // MARK: L-C no envio

    final class WallClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
    }

    @Test("L-C: a paciencia do 429 e do relogio (com a presenca e a vez): 10 minutos por ordem, nao so as pausas")
    func rateLimitPatienceIsWallClock() async throws {
        let clock = WallClock()
        let start = clock.now
        let sleep: @Sendable (Duration) async -> Void = { clock.advance(TimeInterval($0.components.seconds)) }
        let report = await RenewBatchSender.send(count: 2, sleep: sleep, now: { clock.now }, present: { _ in
            // Cada conferencia de presenca leva 75 s (60 s de espera e 15 s da segunda leitura).
            clock.advance(75)
            return .some(nil)
        }, submit: { _ in
            // Cada envio espera a vez da 1inch por 30 s e leva 429.
            clock.advance(30)
            return .rateLimited
        })
        #expect(report.outcomes == [.notTried, .notTried])
        let elapsed = clock.now.timeIntervalSince(start)
        // Antes: as pausas somavam 600 s e o relogio passava de 25 minutos. Agora para ao passar dos 10 minutos (mais a volta
        // em curso, no maximo uma pausa de 60 s, uma presenca e um envio).
        #expect(elapsed >= RenewBatchSender.rowWallCeiling && elapsed < RenewBatchSender.rowWallCeiling + 60 + 75 + 30 + 1)
    }

    @Test("L-C: passado o teto do bloco, nenhuma ordem comeca; as que faltam ficam nao tentadas (o registro fica)")
    func blockCeilingStopsStarting() async throws {
        let clock = WallClock()
        let deadline = clock.now.addingTimeInterval(RenewBatchSender.blockWallCeiling)
        let report = await RenewBatchSender.send(count: 4, sleep: { _ in }, now: { clock.now }, blockDeadline: deadline,
                                                 present: { _ in .some(nil) }, submit: { index in
            clock.advance(50 * 60)
            return .sent(["id\(index)"])
        })
        #expect(report.outcomes == [.sent(["id0"]), .sent(["id1"]), .notTried, .notTried])
        #expect(RenewBatchSender.blockWallCeiling + RenewBatchSender.rowWallCeiling + 12 * 60 < RenewBatchDriver.pacedKeep)
    }

    // MARK: INFO iii e iv

    @Test("INFO iii: na volta refeita, as ja montadas tambem tem prazo (o prazo da montagem mais a folga); passado, ficam para a seguinte")
    func keptRowsHaveADeadline() async throws {
        let r = try await T.rig(balance: F.amount * 3)
        let validTo = UInt32(R.whole(5 * 86_400).timeIntervalSince1970)
        var rows: [OpenOrderRow] = []
        var cancels: [String: CoWCancelReference] = [:]
        for fill in [UInt8(0xB4), 0xB5, 0xB6] {
            let uid = try T.uid(validTo: validTo, fill: fill)
            await r.cow.setStatus(try T.status(uid: uid, status: .cancelled, invalidated: true))
            rows.append(.single(R.cowOrder(uid)))
            cancels[Hex.encode(uid, prefix: true).lowercased()] = CoWCancelReference(offchainUID: uid, acceptedAt: Date(timeIntervalSince1970: 1_000))
        }
        let network = try #require(try R.plan(rows, .cow).networks.first)
        // O prazo e a folga ja passaram: so a primeira do token (com a autorizacao) fica; as outras, mesmo montadas antes, ficam
        // para a confirmacao seguinte.
        let past = Date().addingTimeInterval(-(RenewBatchComposer.replanGrace + 1))
        let result = await RenewBatchComposer.$assemblyDeadline.withValue(past) {
            await RenewBatchComposer.planCreates(network, engine: r.engine, walletID: R.wallet, cowCancels: cancels, oneInchCancels: [:],
                                                 nonceQueue: nil, oneInchRecords: [])
        }
        #expect(result.planned.count == 1 && result.deferred.count == 2 && result.refused.isEmpty)
    }

    @Test("INFO iv: a linha mostrada pendente entra no bloco so com a extensao (os termos da taxa) que a revisao mostrou")
    func pendingRowExtensionIsCompared() async throws {
        let rig = try await T.rig(balance: F.amount * 3)
        await rig.chain.setFreshSlots(true)
        let plans = try await AuditRound2Tests.assemble(rig, try AuditRound2Tests.rows(2, offset: 0), deadline: .distantFuture)
        try #require(plans.planned.count == 2)
        let combined = try #require(plans.planned.first?.plan)
        let prep = RenewCreatePrep(chainID: Chain.base.id, plans: plans, combined: combined, remaining: [], remainingExtras: [], excluded: [])
        let facts = RenewBatchDriver.reviewFacts(prep)
        let first = plans.planned[0].create.rowID.lowercased(), second = plans.planned[1].create.rowID.lowercased()
        let pending = [second: RenewBatchDriver.identityFact(plans.planned[1].create)]
        // A segunda mostrada pendente; a primeira, montada, com a mesma extensao: entra sem revisao nova.
        var shown = facts
        shown[second] = nil
        #expect(!RenewBatchDriver.reviewDiffers(prep, shown: shown, pendingShown: pending))
        // A revisao mostrou outra extensao (os termos mudaram depois): revisao nova.
        shown[first] = shown[first]?.map { $0.hasPrefix("ext:") ? "ext:" + String(repeating: "0", count: 40) : $0 }
        #expect(RenewBatchDriver.reviewDiffers(prep, shown: shown, pendingShown: pending))
    }
}
