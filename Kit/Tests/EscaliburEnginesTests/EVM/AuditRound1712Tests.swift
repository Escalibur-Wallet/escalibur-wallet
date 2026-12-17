@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// A rodada da auditoria de 17/12/2026 no Kit (L2, L3 e o resto que nao cabe noutra suite).
@Suite("Auditoria de 17/12/2026: a retomada e o lote", .oneInchOn)
struct AuditRound1712Tests {
    typealias F = EVMTradeFixtures
    typealias E = EVMOneInchEngineTests
    typealias T = LimitTwinEngineTests
    typealias R = RenewBatchTests

    static func soloRecord(slot: UInt64?, tx: String, savedAt: Date) throws -> LimitRenewal {
        let old = try R.oneInchOrder(R.hash(0x51), slot: slot ?? 9, expires: R.whole(5 * 86_400))
        return LimitReplacements.record(walletID: R.wallet, chainID: Chain.base.id, sellAssetID: F.usdc.id, buyAssetID: E.weth.id,
                                        amountIn: F.amount, minimumOut: E.minimumOut, validFor: nil, venue: .oneInch, old: old,
                                        cancelTransaction: tx, oneInchSlot: slot, now: savedAt,
                                        oneInchCancelBase: OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32)))
    }

    @Test("L3: a troca so da 1inch sem a faixa gravada nunca fica pronta sem prova: sai como nao provada")
    func oneInchWithoutSlot() async throws {
        let r = try await T.rig()
        let account = try R.account
        let tx = "0x" + String(repeating: "cd", count: 32)
        var record = try Self.soloRecord(slot: 9, tx: tx, savedAt: Date())
        record.replacement?.oneInchSlot = nil
        let confirmed: @Sendable (String) async -> TransferStatus? = { _ in .confirmed(detail: nil) }
        #expect(await CancellationWait.replacementState(record, engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: confirmed) == .gone(CancellationWait.replacementUnproven))
    }

    @Test("L2: sem recibo do cancelamento e a faixa aberta nas duas fontes depois de 30 min: a antiga continua aberta (sai, nada criado)")
    func stillOpenVerdict() async throws {
        let r = try await T.rig()
        let account = try R.account
        let tx = "0x" + String(repeating: "ce", count: 32)
        await r.chain.setWord(9, 0)
        let pending: @Sendable (String) async -> TransferStatus? = { _ in .pending }
        let unknown: @Sendable (String) async -> TransferStatus? = { _ in nil }
        // Antes de meia hora: espera.
        let fresh = try Self.soloRecord(slot: 9, tx: tx, savedAt: Date().addingTimeInterval(-600))
        #expect(await CancellationWait.replacementState(fresh, engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: pending) == .waiting)
        // Passada meia hora, sem recibo e desconhecida das fontes (auditoria 3, L-A), com a faixa aberta: o veredito novo.
        let old = try Self.soloRecord(slot: 9, tx: tx, savedAt: Date().addingTimeInterval(-31 * 60))
        for status in [pending, unknown] {
            #expect(await CancellationWait.replacementState(old, engine: r.engine, account: account, chain: .base,
                                                            transactionStatus: status, transactionUnknown: { _ in true })
                    == .gone(CancellationWait.replacementStillOpen))
            // L-A: pendente numa fonte (so lenta): espera.
            #expect(await CancellationWait.replacementState(old, engine: r.engine, account: account, chain: .base,
                                                            transactionStatus: status, transactionUnknown: { _ in false }) == .waiting)
        }
        #expect(RenewOldOrderState.of(verdict: CancellationWait.replacementStillOpen) == .open)
        // A faixa ja fechada (o cancelamento minerou, recibo ainda nao lido): espera, nunca "aberta".
        await r.chain.setWord(9, 3)
        #expect(await CancellationWait.replacementState(old, engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: pending, transactionUnknown: { _ in true }) == .waiting)
    }

    // MARK: H2

    @Test("H2.1: o plano que venceu sem nada enviado e a recusa certa; o tirado por uma resposta certa continua o erro de sempre")
    func expiredPlanIsSureRefusal() async throws {
        let engine = E.engine(state: FakeTradeChain(tokenBalance: F.amount), oneInch: FakeOneInch(),
                              oneInchChain: FakeOneInchChain(ceiling: F.amount), transport: try EVMTradeHarness.baseTransport())
        let plan = try await engine.planLimitOrder(try E.request(.cow))
        let entry = try #require(await engine.services.pendingOrders.entry(plan.id))
        // Guardado ha 11 minutos, nada enviado: vencido.
        await engine.services.pendingOrders.store(entry.plan, now: Date().addingTimeInterval(-11 * 60))
        await #expect(throws: TradeRefusedForSure.self) { _ = try await engine.submit([], plan: plan) }
        // Tirado pela resposta certa da CoW: nao e a recusa certa (a ordem pode ter sido criada).
        let other = try await engine.planLimitOrder(try E.request(.cow))
        await engine.services.pendingOrders.finish(other.id)
        await #expect(throws: SendEngineError.self) { _ = try await engine.submit([], plan: other) }
    }

    @Test("H2.3: o envio do lote estende a vida das entradas vivas; a vencida nao volta")
    func keepExtendsLiveEntries() async throws {
        let engine = E.engine(state: FakeTradeChain(tokenBalance: F.amount), oneInch: FakeOneInch(),
                              oneInchChain: FakeOneInchChain(ceiling: F.amount), transport: try EVMTradeHarness.baseTransport())
        let plan = try await engine.planLimitOrder(try E.request(.cow))
        let entry = try #require(await engine.services.pendingOrders.entry(plan.id))
        let now = Date()
        let store = EVMPendingLimitOrders()
        await store.store(entry.plan, now: now.addingTimeInterval(-9 * 60))
        await store.keep([plan.id], until: now.addingTimeInterval(3_600), now: now)
        #expect(await store.entry(plan.id, now: now.addingTimeInterval(5 * 60)) != nil)
        #expect(await store.entry(plan.id, now: now.addingTimeInterval(3_601)) == nil)
        await store.store(entry.plan, now: now.addingTimeInterval(-11 * 60))
        await store.keep([plan.id], until: now.addingTimeInterval(3_600), now: now)
        #expect(await store.entry(plan.id, now: now) == nil)
        // O mesmo na lista da 1inch, pelo motor.
        let one = try await engine.planLimitOrder(try E.request(.oneInch))
        await engine.keepPendingPlans([one.id], until: now.addingTimeInterval(3_600))
        #expect(await engine.services.pendingOneInch.entry(one.id, now: now.addingTimeInterval(20 * 60)) != nil)
        #expect(RenewBatchDriver.pacedSendAllowance(200) == 600 + 4_000 && RenewBatchDriver.pacedSendAllowance(1_000) == 7_200)
    }

    @Test("H2.4: na leitura do bloco, uma lista da 1inch do dono por rede para todas as ordens; fora dela, a de sempre")
    func presenceSharesOneList() async throws {
        let oneInch = FakeOneInch()
        let engine = E.engine(state: FakeTradeChain(tokenBalance: F.amount), oneInch: oneInch,
                              oneInchChain: FakeOneInchChain(ceiling: F.amount), transport: try EVMTradeHarness.baseTransport())
        let account = try R.account
        let hashes = (0..<5).map { R.hash(UInt8(0x60 + $0)) }
        let before = await oneInch.listCalls
        let answers = await OrderPresenceRound.$current.withValue(OrderPresenceRound()) {
            (try? await OrderedReads.run(count: hashes.count, width: 4) { index in
                await engine.orderPresence(ids: [hashes[index]], account: account, oneInchRecords: [])
            }) ?? []
        }
        #expect(answers == Array(repeating: .absent, count: 5))
        #expect(await oneInch.listCalls == before + 1)
        // Fora da leitura do bloco: uma lista por pergunta, como antes.
        for hash in hashes { _ = await engine.orderPresence(ids: [hash], account: account, oneInchRecords: []) }
        #expect(await oneInch.listCalls == before + 6)
    }

    // MARK: L5, M5

    @Test("L5: os nonces das primeiras do bloco sao seguidos, sem buraco nem repeticao")
    func consecutiveNonces() {
        #expect(RenewBatchComposer.consecutive([]) && RenewBatchComposer.consecutive([9]) && RenewBatchComposer.consecutive([9, 10, 11]))
        #expect(!RenewBatchComposer.consecutive([9, 11]) && !RenewBatchComposer.consecutive([9, 9]) && !RenewBatchComposer.consecutive([10, 9]))
    }

    @Test("M5: passado o prazo da montagem, as que nao comecaram ficam para a confirmacao seguinte, e a autorizacao e a soma das que ficaram")
    func assemblyDeadlineDefers() async throws {
        let r = try await T.rig(balance: F.amount * 3)
        let validTo = UInt32(R.whole(5 * 86_400).timeIntervalSince1970)
        var rows: [OpenOrderRow] = []
        var cancels: [String: CoWCancelReference] = [:]
        for fill in [UInt8(0xA4), 0xA5, 0xA6] {
            let uid = try T.uid(validTo: validTo, fill: fill)
            await r.cow.setStatus(try T.status(uid: uid, status: .cancelled, invalidated: true))
            rows.append(.single(R.cowOrder(uid)))
            cancels[Hex.encode(uid, prefix: true).lowercased()] = CoWCancelReference(offchainUID: uid, acceptedAt: Date(timeIntervalSince1970: 1_000))
        }
        let network = try #require(try R.plan(rows, .cow).networks.first)
        let result = await RenewBatchComposer.$assemblyDeadline.withValue(Date.distantPast) {
            await RenewBatchComposer.planCreates(network, engine: r.engine, walletID: R.wallet, cowCancels: cancels, oneInchCancels: [:],
                                                 nonceQueue: nil, oneInchRecords: [])
        }
        #expect(result.refused.isEmpty && result.planned.count == 1 && result.deferred.count == 2)
        let approve = try #require(RenewBatchComposer.evmTransactions(result.planned[0].plan).first)
        // A autorizacao da que ficou e so dela (a volta foi montada de novo sem as outras).
        #expect(BigUInt(bigEndian: Array(approve.data.suffix(32))) == F.amount)
    }

    @Test("M2: as autorizacoes do bloco, cada uma com a linha que a assina")
    func blockApprovalsListed() async throws {
        let r = try await T.rig(balance: F.amount * 2)
        let validTo = UInt32(R.whole(5 * 86_400).timeIntervalSince1970)
        var rows: [OpenOrderRow] = []
        var cancels: [String: CoWCancelReference] = [:]
        for fill in [UInt8(0xA7), 0xA8] {
            let uid = try T.uid(validTo: validTo, fill: fill)
            await r.cow.setStatus(try T.status(uid: uid, status: .cancelled, invalidated: true))
            rows.append(.single(R.cowOrder(uid)))
            cancels[Hex.encode(uid, prefix: true).lowercased()] = CoWCancelReference(offchainUID: uid, acceptedAt: Date(timeIntervalSince1970: 1_000))
        }
        let network = try #require(try R.plan(rows, .cow).networks.first)
        let plans = await RenewBatchComposer.planCreates(network, engine: r.engine, walletID: R.wallet, cowCancels: cancels, oneInchCancels: [:],
                                                         nonceQueue: nil, oneInchRecords: [])
        let prep = RenewCreatePrep(chainID: Chain.base.id, plans: plans, combined: nil, remaining: [], remainingExtras: [], excluded: [])
        let listed = RenewBatchDriver.blockApprovals(prep)
        #expect(listed.count == 1 && listed[0].rowID == plans.planned[0].create.rowID && listed[0].approval.amount == F.amount * 2)
        #expect(listed[0].approval.spender == CoWProtocol.vaultRelayer)
    }
}
