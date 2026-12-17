@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// "Renovar todas" de todas as redes de uma vez (pedido do dono, 16/12/2026): uma confirmacao para cancelar todas as redes,
/// as redes ao mesmo tempo, a prova pela regra nova (sem esperar a finalidade), uma confirmacao para criar todas. Com a rede
/// falsa do condutor (`RenewBatchDriverTests.FakeNetwork`) numa segunda rede de mentira (a Arbitrum).
@Suite("Renovar todas: todas as redes numa confirmacao", .oneInchOn)
struct RenewBatchAllTests {
    typealias D = RenewBatchDriverTests
    typealias B = RenewBatchTests
    typealias T = LimitTwinEngineTests

    /// A rede falsa numa outra rede: tudo como a de sempre (o roteiro proprio), com a rede trocada. `prepareFails`: a montagem
    /// do cancelamento da 1inch falha nesta rede.
    struct OtherNetwork: RenewBatchNetwork {
        let inner: D.FakeNetwork
        let chain: Chain
        var prepareFails = false
        var account: DerivedAccount { inner.account }
        var l1PerTransaction: BigUInt { 0 }
        func planOneInchCancel(_ orders: [OpenOrder], walletID: UUID, nonceQueue: PendingNonceQueue?) async throws -> SigningPlan {
            if prepareFails { throw SendEngineError.message("rede sem resposta") }
            return try await inner.planOneInchCancel(orders, walletID: walletID, nonceQueue: nonceQueue)
        }
        func oneInchCancelReferences(plan: SigningPlan, signed: [SignedTransaction]) async -> [OneInchCancelReference] {
            await inner.oneInchCancelReferences(plan: plan, signed: signed)
        }
        func planCoWCancel(uids: [String], walletID: UUID) async throws -> SigningPlan {
            if prepareFails { throw SendEngineError.message("rede sem resposta") }
            return try await inner.planCoWCancel(uids: uids, walletID: walletID)
        }
        func submitCoWCancel(_ signed: [SignedTransaction], plan: SigningPlan) async -> CoWOffchainCancelOutcome {
            await inner.submitCoWCancel(signed, plan: plan)
        }
        func submit(_ signed: [SignedTransaction], plan: SigningPlan, stillSameSession: @escaping @Sendable () async -> Bool) async throws -> TradeSubmission {
            try await inner.submit(signed, plan: plan, stillSameSession: stillSameSession)
        }
        func transactionStatus(_ id: String) async -> TransferStatus? { await inner.transactionStatus(id) }
        func cowOrderState(uid: String) async -> OrderProgress.State? { await inner.cowOrderState(uid: uid) }
        func chainTime() async -> Date? { await inner.chainTime() }
        func replacementState(_ record: LimitRenewal, now: Date) async -> LimitReplacementState { await inner.replacementState(record, now: now) }
        func oneInchCancel(for replacement: LimitRenewal.Replacement) async -> OneInchCancelReference? { replacement.oneInchCancel }
        func planCreates(_ network: RenewBatchNetworkPlan, walletID: UUID, cowCancels: [String: CoWCancelReference],
                         oneInchCancels: [String: OneInchCancelReference], nonceQueue: PendingNonceQueue?) async -> RenewCreatePlans {
            await inner.planCreates(network, walletID: walletID, cowCancels: cowCancels, oneInchCancels: oneInchCancels, nonceQueue: nonceQueue)
        }
        func nativeBalance() async -> BigUInt? { await inner.nativeBalance() }
        func presence(ids: [String]) async -> OrderPresence { await inner.presence(ids: ids) }
        func asset(id: String) -> Asset? { inner.asset(id: id) }
    }

    /// Contas de quantas confirmacoes o dono viu, e de quantos planos cada uma levou.
    actor Confirmations {
        var batches: [Int] = []
        func note(_ count: Int) { batches.append(count) }
    }

    struct Rig {
        let base: D.Script
        let other: D.Script
        let store: D.Store
        let clock: D.Clock
        let confirmations: Confirmations
        let driver: RenewBatchDriver
    }

    static func rig(otherFails: Bool = false, withSignAll: Bool = true, onSleep: D.OnSleep? = nil) throws -> Rig {
        let base = D.Script(), other = D.Script()
        let store = D.Store(base)
        let clock = D.Clock(Date())
        let confirmations = Confirmations()
        let account = try B.account
        var deps = RenewBatchDependencies(
            load: { await store.list },
            update: { transform in try await store.update(transform) },
            sign: { await store.signed($0) },
            recordNonces: { _, _ in await store.noted() },
            nonceQueue: { _ in nil },
            afterCancelled: { await store.cancelled($0) },
            afterCreated: { await store.didCreate($0) },
            now: { clock.now },
            sleep: { duration in
                clock.advance(TimeInterval(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
                if let job = await onSleep?.take() { await job() }
            }
        )
        if withSignAll {
            deps.signAll = { plans in
                await confirmations.note(plans.count)
                var map: [UUID: [SignedTransaction]] = [:]
                for plan in plans {
                    guard case .signed(let items) = await store.signed(plan) else { return .cancelled }
                    map[plan.id] = items
                }
                return .signed(map)
            }
        }
        let fake = D.FakeNetwork(s: base, account: account)
        let second = OtherNetwork(inner: D.FakeNetwork(s: other, account: account), chain: .arbitrum, prepareFails: otherFails)
        return Rig(base: base, other: other, store: store, clock: clock, confirmations: confirmations,
                   driver: RenewBatchDriver(walletID: B.wallet, deps: deps, networks: [fake, second]))
    }

    /// O mesmo lote da Base, com outras ordens (outros ids), levado para a Arbitrum: os registros e as ordens novas com a rede
    /// trocada (o registro pelo JSON, como o app grava).
    static func otherNetwork(_ books: LimitOrderVenue) throws -> RenewBatchNetworkPlan {
        let expires = B.whole(5 * 86_400)
        let validTo = UInt32(expires.timeIntervalSince1970)
        let cow = B.cowOrder(try T.uid(validTo: validTo, fill: 0xE1))
        let one = try B.oneInchOrder(B.hash(0x71), slot: 71, expires: expires)
        let pairUID = try T.uid(validTo: validTo, fill: 0xE2)
        let pairHash = B.hash(0x72)
        let pairCoW = B.cowOrder(pairUID, twin: .bothOpen, sibling: pairHash)
        let pairOne = try B.oneInchOrder(pairHash, slot: 72, expires: expires, twin: .bothOpen, sibling: pairCoW.id)
        let plan = try #require(try B.plan([.single(cow), .single(one), .pair(cow: pairCoW, oneInch: pairOne)], books).networks.first)
        let records = try plan.records.map { record -> LimitRenewal in
            var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
            json["chainID"] = Chain.arbitrum.id
            return try JSONDecoder().decode(LimitRenewal.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let creates = plan.creates.map { create in
            RenewCreate(rowID: create.rowID, chain: .arbitrum, account: create.account, sell: create.sell, buy: create.buy,
                        amountIn: create.amountIn, minimumOut: create.minimumOut, venue: create.venue, validFor: create.validFor,
                        twinOf: create.twinOf, replacesCoW: create.replacesCoW, replacesOneInch: create.replacesOneInch,
                        replacesOneInchSlot: create.replacesOneInchSlot, shownSold: create.shownSold, validFrom: create.validFrom)
        }
        return RenewBatchNetworkPlan(chain: .arbitrum, account: plan.account, cowCancels: plan.cowCancels, oneInchCancels: plan.oneInchCancels,
                                     creates: creates, records: records)
    }

    static func plan(_ books: LimitOrderVenue) throws -> RenewBatchPlan {
        let rows = try B.rows()
        let base = try #require(try B.plan([rows.cow, rows.oneInch, rows.pair], books).networks.first)
        return RenewBatchPlan(networks: [base, try otherNetwork(books)], skipped: [])
    }

    static func olds(_ plan: RenewBatchPlan) -> [String: [String]] {
        Dictionary(uniqueKeysWithValues: plan.networks.map { ($0.chain.id, D.olds($0)) })
    }

    // MARK: Caminho feliz

    @Test("Duas redes: uma confirmacao para cancelar as duas, as duas enviam, a prova sai na hora, uma confirmacao para criar todas")
    func allNetworksOneConfirmation() async throws {
        for books in [LimitOrderVenue.cow, .oneInch, .both] {
            let r = try Self.rig()
            let plan = try Self.plan(books)
            let prep = await r.driver.prepareCancelAll(plan)
            #expect(prep.preps.count == 2 && prep.failed.isEmpty, "\(books)")
            guard case .done(let results) = await r.driver.executeCancelAll(prep) else { Issue.record("nao saiu"); continue }
            #expect(results.count == 2)
            for (_, result) in results {
                guard case .sent(let report) = result else { Issue.record("\(books): \(result)"); continue }
                #expect(report.dropped.isEmpty)
            }
            // Uma confirmacao com os dois planos.
            #expect(await r.confirmations.batches == [2])
            // Os registros das duas redes gravados.
            #expect(Set(await r.store.list.map(\.chainID)) == [Chain.base.id, Chain.arbitrum.id])
            // Correcao A em cada rede: a 1inch antes da CoW.
            for events in [await r.base.events, await r.other.events] {
                if let one = events.firstIndex(where: { $0.hasPrefix("1inch") }), let cow = events.lastIndex(where: { $0.hasPrefix("cow") }) {
                    #expect(one < cow, "\(books): \(events)")
                }
            }
            await r.base.setProved(D.olds(plan.networks[0]))
            await r.other.setProved(D.olds(plan.networks[1]))
            let proofs = await r.driver.awaitProofs(Self.olds(plan))
            #expect(proofs.waitingCount == 0 && proofs.readyCount == plan.networks.flatMap(\.records).count)
            let extras = Dictionary(uniqueKeysWithValues: plan.networks.map { ($0.chain.id, D.extras($0)) })
            let creates = await r.driver.prepareCreatesAll(ready: proofs.ready, extras: extras)
            let preps = try creates.values.map { try $0.get() }
            guard case .done(let made) = await r.driver.executeCreatesAll(preps) else { Issue.record("criacao nao saiu"); continue }
            #expect(await r.confirmations.batches == [2, 2])
            var total = 0
            for (_, result) in made {
                guard case .sent(let report) = result else { Issue.record("\(result)"); continue }
                #expect(report.refused.isEmpty && report.uncertain.isEmpty && report.notTried.isEmpty)
                total += report.created.count
            }
            #expect(total == plan.networks.flatMap(\.creates).count)
            #expect(await r.store.list.isEmpty)
        }
    }

    @Test("Sem signAll no app: uma confirmacao por rede, uma depois da outra, e o resto igual")
    func fallbackOnePromptPerNetwork() async throws {
        let r = try Self.rig(withSignAll: false)
        let plan = try Self.plan(.both)
        let prep = await r.driver.prepareCancelAll(plan)
        guard case .done(let results) = await r.driver.executeCancelAll(prep) else { Issue.record("nao saiu"); return }
        let signs = await r.store.signs
        #expect(results.count == 2 && signs == 2)
        // O dono desiste na primeira: nada assinado, nada gravado.
        let q = try Self.rig(withSignAll: false)
        await q.store.setCancelSign(true)
        let again = await q.driver.prepareCancelAll(plan)
        guard case .notSigned(nil) = await q.driver.executeCancelAll(again) else { Issue.record("devia parar"); return }
        #expect(await q.store.list.isEmpty)
    }

    // MARK: Falhas por rede

    @Test("Uma rede que nao monta fica de fora com o motivo; a outra cancela e cria")
    func oneNetworkFailsToPrepare() async throws {
        let r = try Self.rig(otherFails: true)
        let plan = try Self.plan(.both)
        let prep = await r.driver.prepareCancelAll(plan)
        #expect(prep.preps.map(\.network.chain.id) == [Chain.base.id])
        #expect(prep.failed[Chain.arbitrum.id] == "rede sem resposta")
        guard case .done(let results) = await r.driver.executeCancelAll(prep) else { Issue.record("nao saiu"); return }
        #expect(results.keys.sorted() == [Chain.base.id])
        // Nada da Arbitrum foi gravado nem enviado.
        #expect(await r.store.list.allSatisfy { $0.chainID == Chain.base.id })
        #expect(await r.other.events.isEmpty)
    }

    @Test("A 1inch de uma rede falha na rede: as linhas dela saem (nada criado no lugar), a CoW do par nao sai; a outra rede segue")
    func oneNetworkCancelFails() async throws {
        let r = try Self.rig()
        let plan = try Self.plan(.both)
        await r.other.setReceipt(.failed(reason: "revertida"))
        let prep = await r.driver.prepareCancelAll(plan)
        guard case .done(let results) = await r.driver.executeCancelAll(prep) else { Issue.record("nao saiu"); return }
        guard case .sent(let failed)? = results[Chain.arbitrum.id], case .sent(let fine)? = results[Chain.base.id] else {
            Issue.record("\(results)"); return
        }
        #expect(fine.dropped.isEmpty)
        let arbitrum = plan.networks[1]
        let oneInchRows = arbitrum.records.filter { $0.replacement?.oldVenue == .oneInch || $0.replacement?.oneInchHash != nil }
        #expect(Set(failed.dropped.keys) == Set(oneInchRows.compactMap { $0.replacement?.oldOrderID.lowercased() }))
        // A CoW do par da Arbitrum nunca saiu (so a mensagem das linhas so da CoW).
        #expect(await r.other.events.filter { $0.hasPrefix("cow") }.count == 1)
        // A criacao: so os registros que ficaram; nenhum da linha que falhou.
        await r.base.setProved(D.olds(plan.networks[0]))
        await r.other.setProved(D.olds(arbitrum))
        let left = Dictionary(grouping: LimitReplacements.pending(await r.store.list, wallet: B.wallet), by: \.chainID)
            .mapValues { $0.compactMap(\.replacement?.oldOrderID) }
        let proofs = await r.driver.awaitProofs(left)
        let preps = try await r.driver.prepareCreatesAll(ready: proofs.ready, extras: [:]).values.map { try $0.get() }
        guard case .done(let made) = await r.driver.executeCreatesAll(preps) else { Issue.record("criacao nao saiu"); return }
        let created = made.values.flatMap { result -> [String] in
            guard case .sent(let report) = result else { return [] }
            return report.created.map(\.create.rowID)
        }
        for old in failed.dropped.keys { #expect(!created.contains { $0.lowercased() == old }) }
    }

    // MARK: A espera curta

    @Test("A prova que demora: a espera le de 3 em 3 s e segue quando provar; sem prova ate o teto, as prontas seguem e as outras ficam")
    func waitsForPendingThenProceeds() async throws {
        let onSleep = D.OnSleep()
        let r = try Self.rig(onSleep: onSleep)
        let plan = try Self.plan(.cow)
        guard case .done = await r.driver.executeCancelAll(await r.driver.prepareCancelAll(plan)) else { Issue.record("nao saiu"); return }
        await r.base.setProved(D.olds(plan.networks[0]))
        // A Arbitrum prova na segunda passada.
        let other = D.olds(plan.networks[1])
        await onSleep.set { await r.other.setProved(other) }
        let start = r.clock.now
        actor Passes { var value = 0; func add() { value += 1 } }
        let passes = Passes()
        let proofs = await r.driver.awaitProofs(Self.olds(plan)) { _ in await passes.add(); return true }
        #expect(await passes.value == 2 && proofs.waitingCount == 0)
        #expect(r.clock.now.timeIntervalSince(start) < 10)
        // Nunca prova: para no teto, com as da Base prontas e as da Arbitrum esperando.
        let q = try Self.rig()
        guard case .done = await q.driver.executeCancelAll(await q.driver.prepareCancelAll(plan)) else { Issue.record("nao saiu"); return }
        await q.base.setProved(D.olds(plan.networks[0]))
        let begin = q.clock.now
        let stuck = await q.driver.awaitProofs(Self.olds(plan))
        #expect(stuck.readyCount == D.olds(plan.networks[0]).count && stuck.waitingCount == other.count)
        #expect(q.clock.now.timeIntervalSince(begin) >= RenewBatchDriver.proofCeiling)
        #expect(q.clock.now.timeIntervalSince(begin) < RenewBatchDriver.proofCeiling + 10)
        // A tela fechou: a espera para na hora.
        let once = await q.driver.awaitProofs(Self.olds(plan)) { _ in false }
        #expect(once.waitingCount == other.count)
    }

    @Test("A criacao sem prova nao monta: o registro ainda esperando fica de fora com o motivo, e nada e assinado para ele")
    func createBlockedWithoutProof() async throws {
        let r = try Self.rig()
        let plan = try Self.plan(.cow)
        guard case .done = await r.driver.executeCancelAll(await r.driver.prepareCancelAll(plan)) else { Issue.record("nao saiu"); return }
        await r.base.setProved(D.olds(plan.networks[0]))
        let results = await r.driver.prepareCreatesAll(ready: Self.olds(plan), extras: [:])
        let arbitrum = try #require(try results[Chain.arbitrum.id]?.get())
        #expect(arbitrum.combined == nil && arbitrum.excluded.count == D.olds(plan.networks[1]).count)
        #expect(arbitrum.excluded.allSatisfy { $0.reason == RenewBatchDriver.noProofYet })
    }

    // MARK: Nada duas vezes

    @Test("Retomada depois de uma incerta: a mesma ordem nova conferida pela presenca, 'existe' conta como enviada e nada sai de novo")
    func nothingCreatedTwice() async throws {
        let r = try Self.rig()
        let plan = try Self.plan(.cow)
        guard case .done = await r.driver.executeCancelAll(await r.driver.prepareCancelAll(plan)) else { Issue.record("nao saiu"); return }
        await r.base.setProved(D.olds(plan.networks[0]))
        await r.other.setProved(D.olds(plan.networks[1]))
        let row = try #require(plan.networks[1].creates.first?.rowID)
        await r.other.setAnswer(row, .uncertain)
        let proofs = await r.driver.awaitProofs(Self.olds(plan))
        let preps = try await r.driver.prepareCreatesAll(ready: proofs.ready, extras: [:]).values.map { try $0.get() }
        guard case .done = await r.driver.executeCreatesAll(preps) else { Issue.record("nao saiu"); return }
        let sentBefore = await r.other.events.filter { $0 == "create:\(row)" }.count
        #expect(sentBefore == 1)
        // A ordem incerta estava no livro: a retomada le "existe" e nao envia de novo.
        await r.other.setExisting(["0xnew-" + row])
        let left = Dictionary(grouping: LimitReplacements.pending(await r.store.list, wallet: B.wallet), by: \.chainID)
            .mapValues { $0.compactMap(\.replacement?.oldOrderID) }
        #expect(left[Chain.arbitrum.id]?.count == 1)
        let again = try await r.driver.prepareCreatesAll(ready: left, extras: [:]).values.map { try $0.get() }
        guard case .done(let made) = await r.driver.executeCreatesAll(again) else { Issue.record("nao saiu"); return }
        guard case .sent(let report)? = made[Chain.arbitrum.id] else { Issue.record("\(made)"); return }
        #expect(report.created.map(\.create.rowID) == [row])
        #expect(await r.other.events.filter { $0 == "create:\(row)" }.count == 1)
        #expect(LimitReplacements.pending(await r.store.list, wallet: B.wallet).isEmpty)
    }

    // MARK: Remontagem no toque

    @Test("O toque depois de 15 s monta de novo; as mesmas contagens e a taxa dentro da mostrada: segue sem mostrar a revisao de novo")
    func refreshBeforeSigning() async throws {
        let r = try Self.rig()
        let plan = try Self.plan(.both)
        let shown = await r.driver.prepareCancelAll(plan)
        let same = await r.driver.refreshCancelAll(shown, plan: plan)
        #expect(same.unchanged && same.prep.preps.map(\.combined.id) == shown.preps.map(\.combined.id))
        r.clock.advance(RenewBatchDriver.refreshAfter + 1)
        let fresh = await r.driver.refreshCancelAll(shown, plan: plan)
        #expect(fresh.unchanged && Set(fresh.prep.preps.map(\.combined.id)).isDisjoint(with: shown.preps.map(\.combined.id)))
        // A taxa mostrada tem 25% de folga sobre a montada.
        #expect(RenewBatchDriver.shownFee(100) == 125)
        // A revisao das novas: a mesma ordem com os mesmos avisos nao muda; uma linha que esperava a prova so entra sem aviso.
        guard case .done = await r.driver.executeCancelAll(fresh.prep) else { Issue.record("nao saiu"); return }
        await r.base.setProved(D.olds(plan.networks[0]))
        let preps = try await r.driver.prepareCreatesAll(ready: [Chain.base.id: D.olds(plan.networks[0])], extras: [:]).values.map { try $0.get() }
        let prep = try #require(preps.first)
        let facts = RenewBatchDriver.reviewFacts(prep)
        #expect(!RenewBatchDriver.reviewDiffers(prep, shown: facts, pendingShown: []))
        #expect(RenewBatchDriver.reviewDiffers(prep, shown: [:], pendingShown: []))
        // A linha nas duas pede a marca ("vende o dobro"): vinda de "esperando a prova", a revisao volta.
        let pairRow = try #require(prep.plans.planned.first { $0.create.venue == .both }?.create.rowID.lowercased())
        #expect(RenewBatchDriver.reviewDiffers(prep, shown: facts.filter { $0.key != pairRow }, pendingShown: [pairRow]))
    }

    // MARK: O registro do build 26

    @Test("O registro gravado pelo build 26 (cancelado ha horas, a regra antiga esperando o bloco definitivo) fica pronto na regra nova, e a rodada nova o adota")
    func build26RecordReady() async throws {
        let (r, uid, cancel) = try await B.offchainRig()
        let account = try B.account
        let old = B.cowOrder(uid)
        var list = [LimitReplacements.record(walletID: B.wallet, chainID: Chain.base.id, sellAssetID: EVMTradeFixtures.usdc.id,
                                             buyAssetID: EVMOneInchEngineTests.weth.id, amountIn: EVMTradeFixtures.amount,
                                             minimumOut: EVMOneInchEngineTests.minimumOut, validFor: nil, venue: .cow, old: old,
                                             cancelTransaction: nil, oneInchSlot: nil, now: Date().addingTimeInterval(-5 * 3_600))]
        list[0].replacement?.cowOffchainBatch = true
        list[0].replacement?.batch = true
        list = LimitReplacements.updatingCoWOffchainCancel(oldOrderID: old.id, acceptedAt: try #require(cancel.offchainAcceptedAt), in: list)
        // Como o app grava e le (JSON), sem migracao.
        let stored = try JSONDecoder().decode([LimitRenewal].self, from: JSONEncoder().encode(list))
        #expect(stored == list)
        // A regra antiga esperaria o bloco definitivo 5 min depois do aceite; este ainda e anterior.
        await r.state.setFinalFill(CoWFinalFill(filled: 0, block: 500, timestamp: 1_001))
        let never: @Sendable (String) async -> TransferStatus? = { _ in nil }
        #expect(await CancellationWait.replacementState(stored[0], engine: r.engine, account: account, chain: .base, transactionStatus: never) == .ready)
        // A rodada nova adota o registro do lote (e nao o que outra tela cuida).
        #expect(RenewBatchDriver.adoptable(stored, wallet: B.wallet) == [Chain.base.id: [old.id]])
        #expect(RenewBatchDriver.adoptable(stored, wallet: B.wallet, excluding: [old.id.lowercased()]).isEmpty)
        var single = stored
        single[0].replacement?.batch = nil
        #expect(RenewBatchDriver.adoptable(single, wallet: B.wallet).isEmpty)
    }

    // MARK: As linhas de fora e as contas

    @Test("Ficam como estao: agrupadas pelo motivo, o motivo uma vez, na ordem em que aparece; as contas sao de ordens, nao de linhas")
    func groupsAndCounts() throws {
        let groups = RenewBatchDriver.grouped([
            RenewSkip(rowID: "a", reason: .pairRefused), RenewSkip(rowID: "b", reason: .sellsNative),
            RenewSkip(rowID: "c", reason: .pairRefused), RenewSkip(rowID: "d", reason: .pairRefused),
        ])
        #expect(groups == [RenewSkipGroup(reason: .pairRefused, rowIDs: ["a", "c", "d"]), RenewSkipGroup(reason: .sellsNative, rowIDs: ["b"])])
        let plan = try Self.plan(.both)
        let base = plan.networks[0]
        // A linha do par cancela duas ordens; a nas duas cria duas.
        #expect(base.records.map(RenewBatchDriver.oldOrders).reduce(0, +) == 4)
        #expect(base.creates.map(RenewBatchDriver.newOrders).reduce(0, +) == 6)
    }

    // MARK: Os termos da taxa da 1inch guardados

    @Test("Os termos da taxa da 1inch: lidos uma vez entre as voltas e as montagens do lote; vencidos, lidos de novo")
    func feeCache() async throws {
        actor Count { var value = 0; func add() { value += 1 } }
        let count = Count()
        let clock = D.Clock(Date())
        let cache = OneInchFeeCache(now: { clock.now })
        let terms = try OneInchFeeTerms(feeBps: 30, whitelistDiscountPercent: 0, whitelist: [])
        let token = try EVMAddress("0x" + String(repeating: "11", count: 20)), other = try EVMAddress("0x" + String(repeating: "22", count: 20))
        @Sendable func ask() async throws -> OneInchFeeTerms {
            try await OneInchFeeCache.$current.withValue(cache) {
                let reads = OneInchRoundReads()
                return try await reads.feeTerms(chain: .base, makerAsset: token, takerAsset: other, making: 1, taking: 2) {
                    await count.add()
                    return terms
                }
            }
        }
        _ = try await ask()
        _ = try await ask()
        #expect(await count.value == 1)
        clock.advance(OneInchFeeCache.lifetime + 1)
        _ = try await ask()
        #expect(await count.value == 2)
        // Sem o guardado (fora do lote): cada volta le.
        let plain = OneInchRoundReads()
        _ = try await plain.feeTerms(chain: .base, makerAsset: token, takerAsset: other, making: 1, taking: 2) { await count.add(); return terms }
        #expect(await count.value == 3)
    }
}
