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
        func oneInchCancelBaseKnown(_ plan: SigningPlan) async -> Bool { await inner.oneInchCancelBaseKnown(plan) }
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
        let fake = D.FakeNetwork(s: base, account: account, clock: clock)
        let second = OtherNetwork(inner: D.FakeNetwork(s: other, account: account, clock: clock), chain: .arbitrum, prepareFails: otherFails)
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

    /// A rede de um plano trocada (os registros pelo JSON, como o app grava; as ordens novas com a rede nova).
    static func moved(_ plan: RenewBatchNetworkPlan, to chain: Chain) throws -> RenewBatchNetworkPlan {
        let records = try plan.records.map { record -> LimitRenewal in
            var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
            json["chainID"] = chain.id
            return try JSONDecoder().decode(LimitRenewal.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let creates = plan.creates.map { create in
            RenewCreate(rowID: create.rowID, chain: chain, account: create.account, sell: create.sell, buy: create.buy,
                        amountIn: create.amountIn, minimumOut: create.minimumOut, venue: create.venue, validFor: create.validFor,
                        twinOf: create.twinOf, replacesCoW: create.replacesCoW, replacesOneInch: create.replacesOneInch,
                        replacesOneInchSlot: create.replacesOneInchSlot, shownSold: create.shownSold, validFrom: create.validFrom)
        }
        return RenewBatchNetworkPlan(chain: chain, account: plan.account, cowCancels: plan.cowCancels, oneInchCancels: plan.oneInchCancels,
                                     creates: creates, records: records)
    }

    @Test("FIX 9b: 100 linhas em duas redes: uma confirmacao para cancelar todas e uma para criar todas, nada fica para outro bloco")
    func hundredRowsTwoNetworksOneConfirmationEach() async throws {
        let validTo = UInt32(B.whole(5 * 86_400).timeIntervalSince1970)
        let baseRows = try (0..<60).map { OpenOrderRow.single(B.cowOrder(try T.uid(validTo: validTo, fill: UInt8(0x10 + $0)), remaining: Self.F.amount + BigUInt($0))) }
        let otherRows = try (0..<40).map { OpenOrderRow.single(B.cowOrder(try T.uid(validTo: validTo, fill: UInt8(0x60 + $0)), remaining: Self.F.amount + BigUInt(100 + $0))) }
        let base = try #require(try B.plan(baseRows, .cow).networks.first)
        let other = try Self.moved(try #require(try B.plan(otherRows, .cow).networks.first), to: .arbitrum)
        let plan = RenewBatchPlan(networks: [base, other], skipped: [])
        let r = try Self.rig()
        let prep = await r.driver.prepareCancelAll(plan)
        #expect(prep.preps.count == 2 && prep.failed.isEmpty)
        guard case .done = await r.driver.executeCancelAll(prep) else { Issue.record("nao saiu"); return }
        #expect(await r.confirmations.batches == [2])
        await r.base.setProved(D.olds(base))
        await r.other.setProved(D.olds(other))
        let proofs = await r.driver.awaitProofs(Self.olds(plan))
        #expect(proofs.readyCount == 100 && proofs.waitingCount == 0)
        let creates = await r.driver.prepareCreatesAll(ready: proofs.ready, extras: [:])
        let preps = try creates.values.map { try $0.get() }
        #expect(preps.map(\.plans.planned.count).sorted() == [40, 60])
        #expect(preps.allSatisfy { $0.remaining.isEmpty && $0.remainingExtras.isEmpty && $0.excluded.isEmpty })
        guard case .done(let made) = await r.driver.executeCreatesAll(preps) else { Issue.record("criacao nao saiu"); return }
        // Uma confirmacao para cancelar as duas redes, uma para criar as 100.
        #expect(await r.confirmations.batches == [2, 2])
        let created = made.values.reduce(0) { total, result in
            if case .sent(let report) = result { return total + report.created.count }
            return total
        }
        #expect(created == 100)
        #expect(await r.store.list.isEmpty)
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
        // F7: as prontas da primeira passada continuam no relatorio (sem serem lidas de novo).
        #expect(proofs.readyCount == Self.olds(plan).values.reduce(0) { $0 + $1.count })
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

    @Test("H7: a criacao sem prova nao monta: o registro ainda esperando volta para a espera, e nada e assinado para ele")
    func createBlockedWithoutProof() async throws {
        let r = try Self.rig()
        let plan = try Self.plan(.cow)
        guard case .done = await r.driver.executeCancelAll(await r.driver.prepareCancelAll(plan)) else { Issue.record("nao saiu"); return }
        await r.base.setProved(D.olds(plan.networks[0]))
        let results = await r.driver.prepareCreatesAll(ready: Self.olds(plan), extras: [:])
        let arbitrum = try #require(try results[Chain.arbitrum.id]?.get())
        #expect(arbitrum.combined == nil && arbitrum.excluded.isEmpty)
        #expect(Set(arbitrum.waiting.map { $0.lowercased() }) == Set(D.olds(plan.networks[1]).map { $0.lowercased() }))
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
        r.clock.advance(RenewBatchDriver.refreshAfter + 20)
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
        // Re-auditoria: a linha nas duas vinda de "esperando a prova" (a revisao ja pedia a marca de toda linha nas duas), com
        // o mesmo valor, minimo e moedas e so as transacoes das duas ordens: nao traz a revisao de volta. Com outro valor, traz.
        let pair = try #require(prep.plans.planned.first { $0.create.venue == .both }?.create)
        let pairRow = pair.rowID.lowercased()
        let pairFacts = facts[pairRow] ?? []
        let pendingOK = pairFacts.contains("tx:\(RenewBatchDriver.newOrders(pair))")
            && !pairFacts.contains { $0.hasPrefix("approve:") || (!$0.hasPrefix("ack:") && !$0.hasPrefix("row:") && !$0.hasPrefix("tx:")) }
        #expect(RenewBatchDriver.reviewDiffers(prep, shown: facts.filter { $0.key != pairRow },
                                               pendingShown: [pairRow: RenewBatchDriver.identityFact(pair)]) == !pendingOK)
        // A nas duas de verdade assina as duas ordens (duas transacoes): pendente, com a marca e nada mais, nao muda a revisao.
        let both = try #require(prep.plans.planned.first { $0.create.venue == .both })
        let twoOrders = SigningPlan(walletID: B.wallet, chain: .base, review: both.plan.review, transactions: [D.Dummy(), D.Dummy()])
        let real = RenewCreatePrep(chainID: Chain.base.id,
                                   plans: RenewCreatePlans(planned: [RenewPlannedCreate(create: pair, plan: twoOrders, cowUID: nil, oneInchHash: nil,
                                                                                        oneInchSlot: nil)], refused: []),
                                   combined: twoOrders, remaining: [], remainingExtras: [], excluded: [])
        let realCost = RenewBatchDriver.reviewFacts(real)[RenewBatchDriver.reviewCostKey] ?? ["0"]
        #expect(!RenewBatchDriver.reviewDiffers(real, shown: [RenewBatchDriver.reviewCostKey: realCost],
                                                pendingShown: [pairRow: RenewBatchDriver.identityFact(pair)]))
        #expect(RenewBatchDriver.reviewDiffers(prep, shown: facts.filter { $0.key != pairRow }, pendingShown: [pairRow: "row:outro"]))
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

    // MARK: Pentest de 16/12/2026 (F1, F4, F5, F7, a assinatura parcial, as gravacoes ao mesmo tempo)

    static let F = EVMTradeFixtures.self

    @Test("F1: a remontagem no toque leva cada linha uma vez (as gemeas sem antiga nao dobram) e nao esquece o resto do bloco")
    func refreshCreatesKeepsEveryRowOnce() async throws {
        // As gemeas sem antiga (`extras`) passadas de novo na remontagem: antes, entravam duas vezes.
        let r = try Self.rig()
        let plan = try Self.plan(.both)
        guard case .done = await r.driver.executeCancelAll(await r.driver.prepareCancelAll(plan)) else { Issue.record("nao saiu"); return }
        await r.base.setProved(D.olds(plan.networks[0]))
        let base = plan.networks[0]
        let extras = [Chain.base.id: D.extras(base)]
        let first = try #require(try await r.driver.prepareCreatesAll(ready: [Chain.base.id: D.olds(base)], extras: extras)[Chain.base.id]?.get())
        let rows = first.plans.planned.map { $0.create.rowID.lowercased() }
        #expect(Set(rows).count == rows.count)
        r.clock.advance(RenewBatchDriver.refreshAfter + 20)
        let again = try #require(try await r.driver.refreshCreatesAll([first], extras: extras)[Chain.base.id]?.get())
        let fresh = again.plans.planned.map { $0.create.rowID.lowercased() }
        #expect(Set(fresh).count == fresh.count, "linha repetida: \(fresh)")
        #expect(Set(fresh) == Set(rows))
        // A montagem tambem recusa a linha repetida venha de onde vier.
        let doubled = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: D.olds(base), extras: D.extras(base) + D.extras(base))
        let doubledRows = doubled.plans.planned.map { $0.create.rowID.lowercased() }
        #expect(Set(doubledRows).count == doubledRows.count && Set(doubledRows) == Set(rows))
        // A repetida nao some calada: fica de fora com o motivo.
        #expect(doubled.excluded.filter { $0.reason == RenewBatchComposer.duplicateUID }.count == D.extras(base).count)

        // As que esperavam a prova (de fora) e as do bloco seguinte voltam na remontagem.
        let validTo = UInt32(B.whole(5 * 86_400).timeIntervalSince1970)
        let many = try (0..<25).map { OpenOrderRow.single(B.cowOrder(try T.uid(validTo: validTo, fill: UInt8(0x40 + $0)), remaining: Self.F.amount + BigUInt($0))) }
        let network = try #require(try B.plan(many, .cow).networks.first)
        let q = try D.rig()
        guard case .sent = await q.driver.executeCancel(try #require(try await q.driver.prepareCancel(network))) else { Issue.record("nao saiu"); return }
        let olds = D.olds(network)
        // So as 10 primeiras provadas: 10 montadas, 15 esperando a prova (H7). FIX 9b: todas no mesmo bloco (antes, 20 e 5).
        await q.s.setProved(Array(olds.prefix(10)))
        let chunk = try await q.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: olds)
        #expect(chunk.plans.planned.count == 10 && chunk.waiting.count == 15 && chunk.excluded.isEmpty && chunk.remaining.isEmpty)
        await q.s.setProved(olds)
        q.clock.advance(RenewBatchDriver.refreshAfter + 20)
        let redone = try #require(try await q.driver.refreshCreatesAll([chunk], extras: [:])[Chain.base.id]?.get())
        #expect(redone.plans.planned.count == 25 && redone.remaining.isEmpty)
        let all = Set(redone.plans.planned.map { $0.create.rowID.lowercased() } + redone.remaining.map { $0.lowercased() })
        #expect(all == Set(olds.map { $0.lowercased() }))
    }

    @Test("FIX 9b: 50 ordens numa rede saem numa confirmacao so, e uma rodada vencida nao perde nenhuma (antes: tres blocos, M1)")
    func fiftyOrdersThreeRounds() async throws {
        let validTo = UInt32(B.whole(5 * 86_400).timeIntervalSince1970)
        let many = try (0..<50).map { OpenOrderRow.single(B.cowOrder(try T.uid(validTo: validTo, fill: UInt8(0x40 + $0)), remaining: Self.F.amount + BigUInt($0))) }
        let network = try #require(try B.plan(many, .cow).networks.first)
        let q = try D.rig()
        guard case .sent = await q.driver.executeCancel(try #require(try await q.driver.prepareCancel(network))) else { Issue.record("nao saiu"); return }
        let olds = D.olds(network)
        #expect(olds.count == 50)
        await q.s.setProved(olds)
        // Uma confirmacao que volta sem nada assinado (o plano venceu no meio): `.expired` do lote inteiro.
        let account = try B.account
        let store = q.store, clock = q.clock
        var deps = RenewBatchDependencies(
            load: { await store.list }, update: { try await store.update($0) }, sign: { await store.signed($0) },
            recordNonces: { _, _ in await store.noted() }, nonceQueue: { _ in nil }, afterCancelled: { await store.cancelled($0) },
            afterCreated: { await store.didCreate($0) }, now: { clock.now }, sleep: { clock.advance(TimeInterval($0.components.seconds)) })
        deps.signAll = { _ in .signed([:]) }
        let expiring = RenewBatchDriver(walletID: B.wallet, deps: deps, networks: [D.FakeNetwork(s: q.s, account: account, clock: clock)])
        // O caminho do app (`RenewAllRunner.confirmCreate` e `nextRound`): o bloco mostrado, a remontagem so das linhas dele no
        // toque, e o resto da rede (`remaining` da montagem) carregado para o bloco seguinte.
        let chain = Chain.base.id
        var next = olds
        var created = 0, rounds = 0, expiredOnce = false
        while !next.isEmpty, rounds < 6 {
            let block = try #require(try await q.driver.prepareCreatesAll(ready: [chain: next], extras: [:])[chain]?.get())
            let carried = block.remaining
            let shown = block.plans.planned.compactMap { $0.create.replacesCoW ?? $0.create.replacesOneInch }
            #expect(shown.count == min(RenewBatchDriver.chunkSize, next.count))
            let rebuilt = try #require(try await q.driver.prepareCreatesAll(ready: [chain: shown], extras: [:])[chain]?.get())
            // A remontagem do toque nao sabe do resto: e por isso que o app o carrega.
            #expect(rebuilt.remaining.isEmpty)
            if !expiredOnce {
                expiredOnce = true
                guard case .expired = await expiring.executeCreatesAll([rebuilt]) else { Issue.record("nao venceu"); return }
                next = shown + carried
                #expect(Set(next.map { $0.lowercased() }) == Set(olds.map { $0.lowercased() }))
                continue
            }
            rounds += 1
            guard case .done(let results) = await q.driver.executeCreatesAll([rebuilt]), case .sent(let report)? = results[chain] else {
                Issue.record("bloco \(rounds) nao saiu"); return
            }
            created += report.created.count
            next = carried
        }
        #expect(rounds == 1 && created == 50)
        #expect(LimitReplacements.pendingAny(await q.store.list).isEmpty)
    }

    @Test("F4: a revisao volta se uma linha some, se muda o numero de transacoes, se aparece uma autorizacao ou se o custo passa do teto")
    func reviewDiffersOnCostRowsAndTransactions() async throws {
        let r = try Self.rig()
        let plan = try Self.plan(.both)
        guard case .done = await r.driver.executeCancelAll(await r.driver.prepareCancelAll(plan)) else { Issue.record("nao saiu"); return }
        await r.base.setProved(D.olds(plan.networks[0]))
        let prep = try #require(try await r.driver.prepareCreatesAll(ready: [Chain.base.id: D.olds(plan.networks[0])], extras: [:])[Chain.base.id]?.get())
        let facts = RenewBatchDriver.reviewFacts(prep)
        let key = RenewBatchDriver.reviewCostKey
        #expect(!RenewBatchDriver.reviewDiffers(prep, shown: facts, pendingShown: []))
        let row = try #require(prep.plans.planned.first?.create.rowID.lowercased())
        #expect(facts[row]?.contains("tx:\(prep.plans.planned[0].plan.transactions.count)") == true)
        // Uma linha que a revisao mostrava e sumiu.
        var gone = facts
        gone["0xsumiu"] = ["tx:1"]
        #expect(RenewBatchDriver.reviewDiffers(prep, shown: gone, pendingShown: []))
        // Outro numero de transacoes (a autorizacao que apareceu).
        var fewer = facts
        fewer[row] = (facts[row] ?? []).filter { !$0.hasPrefix("tx:") && !$0.hasPrefix("approve:") } + ["tx:0"]
        #expect(RenewBatchDriver.reviewDiffers(prep, shown: fewer, pendingShown: []))
        // O custo: dentro de 25% do mostrado segue; acima, a revisao volta.
        let cost = try #require(facts[key]?.first.flatMap { BigUInt(decimal: $0) })
        var cheap = facts
        cheap[key] = ["0"]
        #expect(RenewBatchDriver.reviewDiffers(prep, shown: cheap, pendingShown: []) == (cost > 0))
        if cost > 0 {
            var near = facts
            near[key] = ["\(cost * BigUInt(4) / BigUInt(5) + BigUInt(1))"]
            #expect(!RenewBatchDriver.reviewDiffers(prep, shown: near, pendingShown: []))
        }
        // As autorizacoes vem das transacoes que serao assinadas (o valor exato).
        let approve = ERC20.approve(spender: try EVMAddress("0x" + String(repeating: "33", count: 20)), amount: 777)
        #expect(approve.count == 68)
    }

    @Test("F5: o teto da taxa do cancelamento e o que a revisao mostrou; remontar varias vezes nunca sobe o teto")
    func cancelCeilingDoesNotRatchet() async throws {
        let r = try Self.rig()
        let plan = try Self.plan(.oneInch)
        let shown = await r.driver.prepareCancelAll(plan)
        let chain = try #require(shown.preps.first?.network.chain.id)
        let fee = try #require(shown.preps.first?.oneInchFee)
        #expect(shown.shownFee(chain) == RenewBatchDriver.shownFee(fee))
        r.clock.advance(RenewBatchDriver.refreshAfter + 20)
        let once = await r.driver.refreshCancelAll(shown, plan: plan)
        #expect(once.unchanged && once.prep.shownFees == shown.shownFees)
        r.clock.advance(RenewBatchDriver.refreshAfter + 20)
        let twice = await r.driver.refreshCancelAll(once.prep, plan: plan)
        #expect(twice.unchanged && twice.prep.shownFees == shown.shownFees)
        // A taxa nova acima do teto MOSTRADO (aqui, a revisao mostrou menos que a taxa de agora): a revisao volta.
        var tight = shown
        tight.shownFees[chain] = fee > 0 ? fee - 1 : 0
        r.clock.advance(RenewBatchDriver.refreshAfter + 20)
        let over = await r.driver.refreshCancelAll(tight, plan: plan)
        #expect(over.unchanged == (fee == 0))
    }

    @Test("F7: a espera das provas cancelada para na hora, sem passada nenhuma")
    func awaitProofsStopsWhenCancelled() async throws {
        let r = try Self.rig()
        let plan = try Self.plan(.cow)
        guard case .done = await r.driver.executeCancelAll(await r.driver.prepareCancelAll(plan)) else { Issue.record("nao saiu"); return }
        let start = r.clock.now
        let driver = r.driver
        let olds = Self.olds(plan)
        let task = Task { await driver.awaitProofs(olds) }
        task.cancel()
        let report = await task.value
        #expect(report.readyCount == 0)
        #expect(r.clock.now.timeIntervalSince(start) < RenewBatchDriver.proofCeiling)
    }

    @Test("A confirmacao que devolve so parte dos planos: as redes assinadas saem; as outras voltam como vencidas, sem nada gravado")
    func partialSignAllMap() async throws {
        let base = D.Script(), other = D.Script()
        let store = D.Store(base)
        let clock = D.Clock(Date())
        let account = try B.account
        var deps = RenewBatchDependencies(
            load: { await store.list }, update: { try await store.update($0) }, sign: { await store.signed($0) },
            recordNonces: { _, _ in await store.noted() }, nonceQueue: { _ in nil }, afterCancelled: { await store.cancelled($0) },
            afterCreated: { await store.didCreate($0) }, now: { clock.now }, sleep: { clock.advance(TimeInterval($0.components.seconds)) })
        // So o primeiro plano assinado (o segundo venceu dentro da confirmacao).
        deps.signAll = { plans in
            guard let first = plans.first, case .signed(let items) = await store.signed(first) else { return .cancelled }
            return .signed([first.id: items])
        }
        let driver = RenewBatchDriver(walletID: B.wallet, deps: deps, networks: [
            D.FakeNetwork(s: base, account: account, clock: clock),
            OtherNetwork(inner: D.FakeNetwork(s: other, account: account, clock: clock), chain: .arbitrum),
        ])
        let plan = try Self.plan(.cow)
        let prep = await driver.prepareCancelAll(plan)
        guard case .done(let results) = await driver.executeCancelAll(prep) else { Issue.record("nao saiu"); return }
        let signedChain = try #require(prep.preps.first?.network.chain.id)
        let otherChain = try #require(prep.preps.last?.network.chain.id)
        guard case .sent? = results[signedChain], case .expired? = results[otherChain] else { Issue.record("\(results)"); return }
        // Nada da rede sem assinatura foi gravado nem enviado.
        #expect(await store.list.allSatisfy { $0.chainID == signedChain })
        let events = await (otherChain == Chain.arbitrum.id ? other : base).events
        #expect(events.isEmpty)
        // Auditoria do delta: a rede cuja assinatura voltou com o numero errado diz o motivo (nao "venceu"); a outra sai.
        let fresh = D.Store(D.Script())
        var partial = RenewBatchDependencies(
            load: { await fresh.list }, update: { try await fresh.update($0) }, sign: { await fresh.signed($0) },
            recordNonces: { _, _ in await fresh.noted() }, nonceQueue: { _ in nil }, afterCancelled: { await fresh.cancelled($0) },
            afterCreated: { await fresh.didCreate($0) }, now: { clock.now }, sleep: { clock.advance(TimeInterval($0.components.seconds)) })
        partial.signAll = { plans in
            guard plans.count == 2, case .signed(let first) = await fresh.signed(plans[0]), case .signed(let second) = await fresh.signed(plans[1]),
                  let extra = first.first else { return .cancelled }
            return .signed([plans[0].id: first, plans[1].id: second + [extra]])
        }
        let mixed = RenewBatchDriver(walletID: B.wallet, deps: partial, networks: [
            D.FakeNetwork(s: D.Script(), account: account, clock: clock),
            OtherNetwork(inner: D.FakeNetwork(s: D.Script(), account: account, clock: clock), chain: .arbitrum),
        ])
        let mixedPrep = await mixed.prepareCancelAll(plan)
        let mixedRun = await mixed.executeCancelAll(mixedPrep)
        guard case .done(let mixedResults) = mixedRun,
              let goodChain = mixedPrep.preps.first?.network.chain.id, let badChain = mixedPrep.preps.last?.network.chain.id,
              case .sent? = mixedResults[goodChain], case .notSigned(let reason)? = mixedResults[badChain] else {
            Issue.record("parcial sem o motivo: \(mixedRun)"); return
        }
        #expect(reason == RenewBatchDriver.signaturesMismatch)
        // Uma assinatura com o numero errado de transacoes nao sai.
        var odd = deps
        odd.signAll = { plans in .signed(Dictionary(uniqueKeysWithValues: plans.map { ($0.id, []) })) }
        let strict = RenewBatchDriver(walletID: B.wallet, deps: odd, networks: [D.FakeNetwork(s: D.Script(), account: account, clock: clock)])
        let single = RenewBatchPlan(networks: [plan.networks[0]], skipped: [])
        // Auditoria de 16/12/2026: e com o motivo de verdade, nao "venceu" (a tela voltava a revisao sem fim).
        guard case .notSigned(let text) = await strict.executeCancelAll(await strict.prepareCancelAll(single)),
              text == RenewBatchDriver.signaturesMismatch else { Issue.record("saiu sem assinatura, ou sem o motivo"); return }
        // Nada assinado (todos vencidos antes da chave): continua `expired`.
        var none = deps
        none.signAll = { _ in .signed([:]) }
        let empty = RenewBatchDriver(walletID: B.wallet, deps: none, networks: [D.FakeNetwork(s: D.Script(), account: account, clock: clock)])
        guard case .expired = await empty.executeCancelAll(await empty.prepareCancelAll(single)) else { Issue.record("vazio sem expired"); return }
    }

    /// A gravacao do app com uma pausa entre ler e escrever: duas redes gravando ao mesmo tempo. A dependencia `update` e
    /// atomica (le e escreve na mesma chamada): nenhuma gravacao de uma rede apaga a da outra.
    actor SlowStore {
        var list: [LimitRenewal] = []
        var inFlight = 0
        var maxInFlight = 0
        func update(_ transform: @Sendable ([LimitRenewal]) -> [LimitRenewal]) async {
            inFlight += 1
            maxInFlight = max(maxInFlight, inFlight)
            await Task.yield()
            list = transform(list)
            inFlight -= 1
        }
    }

    @Test("As gravacoes de duas redes ao mesmo tempo: os registros das duas ficam, nenhum se perde")
    func concurrentUpdatesFromTwoNetworks() async throws {
        let base = D.Script(), other = D.Script()
        let store = D.Store(base)
        let slow = SlowStore()
        let clock = D.Clock(Date())
        let account = try B.account
        var deps = RenewBatchDependencies(
            load: { await slow.list }, update: { transform in await slow.update(transform) }, sign: { await store.signed($0) },
            recordNonces: { _, _ in }, nonceQueue: { _ in nil }, afterCancelled: { _ in }, afterCreated: { _ in },
            now: { clock.now }, sleep: { clock.advance(TimeInterval($0.components.seconds)) })
        deps.signAll = { plans in
            var map: [UUID: [SignedTransaction]] = [:]
            for plan in plans { if case .signed(let items) = await store.signed(plan) { map[plan.id] = items } }
            return .signed(map)
        }
        let driver = RenewBatchDriver(walletID: B.wallet, deps: deps, networks: [
            D.FakeNetwork(s: base, account: account, clock: clock),
            OtherNetwork(inner: D.FakeNetwork(s: other, account: account, clock: clock), chain: .arbitrum),
        ])
        let plan = try Self.plan(.both)
        guard case .done(let results) = await driver.executeCancelAll(await driver.prepareCancelAll(plan)) else { Issue.record("nao saiu"); return }
        #expect(results.count == 2)
        let saved = await slow.list
        for network in plan.networks {
            let mine = Set(saved.filter { $0.chainID == network.chain.id }.compactMap { $0.replacement?.oldOrderID.lowercased() })
            let wanted = Set(D.olds(network).map { $0.lowercased() })
            #expect(wanted.isSubset(of: mine), "\(network.chain.id): \(mine)")
        }
        #expect(Set(saved.map(\.chainID)) == [Chain.base.id, Chain.arbitrum.id])
    }

    // MARK: O que o aparelho do dono mostrou no build 26 (16/12/2026)

    @Test("H7: a prova pronta da passada vale a rodada inteira na montagem; passado o prazo, e lida de novo e o veredito tira")
    func readyProofReusedOnce() async throws {
        let r = try Self.rig()
        let plan = try Self.plan(.cow)
        guard case .done = await r.driver.executeCancelAll(await r.driver.prepareCancelAll(plan)) else { Issue.record("nao saiu"); return }
        await r.base.setProved(D.olds(plan.networks[0]))
        let base = [Chain.base.id: D.olds(plan.networks[0])]
        let proofs = await r.driver.awaitProofs(base)
        #expect(proofs.readyCount == D.olds(plan.networks[0]).count)
        // A rede passa a dizer outra coisa: a montagem logo depois usa a leitura da passada (o motor le de novo ao montar).
        let first = try #require(D.olds(plan.networks[0]).first)
        await r.base.setGone(first, "executou antes")
        let soon = try #require(try await r.driver.prepareCreatesAll(ready: proofs.ready, extras: [:])[Chain.base.id]?.get())
        #expect(soon.plans.planned.contains { $0.create.rowID.lowercased() == first.lowercased() })
        // Passado o prazo, a montagem le a prova de novo.
        r.clock.advance(RenewBatchDriver.readyReuse + 1)
        let later = try #require(try await r.driver.prepareCreatesAll(ready: proofs.ready, extras: [:])[Chain.base.id]?.get())
        #expect(!later.plans.planned.contains { $0.create.rowID.lowercased() == first.lowercased() })
        #expect(later.excluded.contains { $0.create.rowID.lowercased() == first.lowercased() })
    }

    @Test("A troca tirada sem criar a nova: o motivo chega a gravacao do app DENTRO da mesma gravacao que tira o registro")
    func dropNoticeInsideTheSameWrite() async throws {
        actor Seen { var notes: [[String: String]] = []; func add(_ value: [String: String]) { notes.append(value) } }
        let seen = Seen()
        let base = D.Script()
        let store = D.Store(base)
        let clock = D.Clock(Date())
        let account = try B.account
        let deps = RenewBatchDependencies(
            load: { await store.list },
            update: { transform in
                await seen.add(RenewDropNotes.current)
                try await store.update(transform)
            },
            sign: { await store.signed($0) }, recordNonces: { _, _ in }, nonceQueue: { _ in nil }, afterCancelled: { _ in },
            afterCreated: { _ in }, now: { clock.now }, sleep: { clock.advance(TimeInterval($0.components.seconds)) })
        let driver = RenewBatchDriver(walletID: B.wallet, deps: deps, networks: [D.FakeNetwork(s: base, account: account, clock: clock)])
        let network = try Self.plan(.cow).networks[0]
        guard case .sent = await driver.executeCancel(try #require(try await driver.prepareCancel(network))) else { Issue.record("nao saiu"); return }
        let old = try #require(D.olds(network).first)
        await base.setGone(old, "A ordem antiga executou antes do cancelamento.")
        let status = await driver.poll(chainID: Chain.base.id)
        #expect(status.gone.keys.map { $0.lowercased() } == [old.lowercased()])
        let notes = await seen.notes
        #expect(notes.contains { $0[old.lowercased()] == "A ordem antiga executou antes do cancelamento." })
        // As outras gravacoes nao levam aviso nenhum.
        #expect(notes.filter { !$0.isEmpty }.count == 1)
    }

    @Test("O registro com a base propria aproveita a marca de prova gravada para a mesma transacao e a mesma base")
    func ownBaseUsesStoredProvedMark() throws {
        let tx = "0x" + String(repeating: "a7", count: 32)
        let base = OneInchCancelBase(number: 4_242, hash: "0x" + String(repeating: "4b", count: 32))
        let hash = B.hash(0x6d)
        let expires = B.whole(5 * 86_400)
        var record = LimitReplacements.record(walletID: B.wallet, chainID: Chain.base.id, sellAssetID: Self.F.usdc.id,
                                              buyAssetID: EVMOneInchEngineTests.weth.id, amountIn: Self.F.amount,
                                              minimumOut: EVMOneInchEngineTests.minimumOut, validFor: nil, venue: .oneInch,
                                              old: try B.oneInchOrder(hash, slot: 61, expires: expires), cancelTransaction: tx, oneInchSlot: 61)
        record.replacement?.oneInchCancelBase = base
        let replacement = try #require(record.replacement)
        #expect(CancellationWait.resolvedOneInchCancel(replacement, records: [], twins: [])?.proved == false)
        OneInchCancelMemory.remember(OneInchCancelReference(orderHash: try #require(Hex.decode(hash)), transaction: tx, base: base, proved: true))
        #expect(CancellationWait.resolvedOneInchCancel(replacement, records: [], twins: [])?.proved == true)
        // Outra base (ou outra transacao): a marca nao vale para este registro.
        var other = replacement
        other.oneInchCancelBase = OneInchCancelBase(number: 4_243, hash: "0x" + String(repeating: "4c", count: 32))
        #expect(CancellationWait.resolvedOneInchCancel(other, records: [], twins: [])?.proved == false)
    }

    // MARK: Re-auditoria de 16/12/2026 (N4)

    @Test("N4: o que a revisao das novas mostrou fica no bloco; remontar varias vezes compara sempre com ele, e o teto nao sobe")
    func createShownCarried() async throws {
        let r = try Self.rig()
        let plan = try Self.plan(.both)
        guard case .done = await r.driver.executeCancelAll(await r.driver.prepareCancelAll(plan)) else { Issue.record("nao saiu"); return }
        await r.base.setProved(D.olds(plan.networks[0]))
        var prep = try #require(try await r.driver.prepareCreatesAll(ready: [Chain.base.id: D.olds(plan.networks[0])], extras: [:])[Chain.base.id]?.get())
        #expect(prep.changedSinceShown)
        prep.markShown()
        #expect(!prep.changedSinceShown)
        r.clock.advance(RenewBatchDriver.refreshAfter + 20)
        let once = try #require(try await r.driver.refreshCreatesAll([prep], extras: [:])[Chain.base.id]?.get())
        #expect(once.shown == prep.shown && !once.changedSinceShown)
        r.clock.advance(RenewBatchDriver.refreshAfter + 20)
        let twice = try #require(try await r.driver.refreshCreatesAll([once], extras: [:])[Chain.base.id]?.get())
        #expect(twice.shown == prep.shown)
        // O custo da revisao era menor que o de agora (aqui, zerado no que foi mostrado): a revisao volta.
        var cheap = prep
        if let shown = prep.shown {
            var facts = shown.facts
            facts[RenewBatchDriver.reviewCostKey] = ["0"]
            cheap.shown = RenewReviewShown(facts: facts, pending: shown.pending)
        }
        let cost = prep.shown?.facts[RenewBatchDriver.reviewCostKey]?.first.flatMap { BigUInt(decimal: $0) } ?? 0
        #expect(cheap.changedSinceShown == (cost > 0))
        // A remontagem pela montagem de novo (o runner) tambem leva o que foi mostrado.
        let again = RenewBatchDriver.carryingShown(from: [prep], into: await r.driver.prepareCreatesAll(ready: [Chain.base.id: D.olds(plan.networks[0])], extras: [:]))
        #expect(try again[Chain.base.id]?.get().shown == prep.shown)
    }

    @Test("Auditoria final: quem recebe e o prazo de cada ordem assinada sao fatos da revisao; a linha pendente so entra com o dono e o prazo dela")
    func orderFactsReceiverAndDeadline() async throws {
        let r = try Self.rig()
        let plan = try Self.plan(.cow)
        guard case .done = await r.driver.executeCancelAll(await r.driver.prepareCancelAll(plan)) else { Issue.record("nao saiu"); return }
        await r.base.setProved(D.olds(plan.networks[0]))
        let prep = try #require(try await r.driver.prepareCreatesAll(ready: [Chain.base.id: D.olds(plan.networks[0])], extras: [:])[Chain.base.id]?.get())
        let item = try #require(prep.plans.planned.first)
        let evm = try EVMEngineSupport.account(item.create.account, chain: .base)
        let now = Date()
        func signed(receiver: EVMAddress, days: Int) throws -> SigningPlan {
            let order = CoWOrder(chain: .base, sellToken: try EVMAddress("0x833589fcd6edb6e08f4c7c32d4f71b54bda02913"),
                                 buyToken: CoWProtocol.buyNativeToken, receiver: receiver, sellAmount: 1, buyAmount: 1,
                                 validTo: UInt32(now.timeIntervalSince1970) + UInt32(days * 86_400),
                                 appData: CoWAppData.limitOrder.hash, partiallyFillable: true)
            let message = try EIP712ValidatedMessage(order.typedData(), chain: .base, account: evm,
                                                     allowlist: [EIP712Rule(chain: .base, verifyingContract: CoWProtocol.settlement, primaryType: "Order",
                                                                            encodedType: CoWProtocol.orderEncodedType, domainName: CoWProtocol.domainName,
                                                                            domainVersion: CoWProtocol.domainVersion, checkMessage: { _, _ in })])
            return SigningPlan(walletID: B.wallet, chain: .base, review: item.plan.review, transactions: [message], createdAt: now)
        }
        let owner = "0x" + Hex.encode(evm.address.bytes)
        let mine = try signed(receiver: evm.address, days: 30)
        #expect(RenewBatchDriver.orderFacts(mine) == ["order:\(owner)|30d"])
        let stranger = try EVMAddress("0x00000000000000000000000000000000000000bb")
        let elsewhere = try signed(receiver: stranger, days: 30)
        #expect(RenewBatchDriver.orderFacts(elsewhere) != RenewBatchDriver.orderFacts(mine))
        #expect(RenewBatchDriver.orderFacts(try signed(receiver: evm.address, days: 7)) == ["order:\(owner)|7d"])
        // A linha pendente: so o dono (ou o FeeTaker da 1inch) e o prazo da linha.
        let fact = try #require(RenewBatchDriver.orderFacts(mine).first)
        let days = item.create.validFor.map { Int(($0 / 86_400).rounded()) }
        #expect(RenewBatchDriver.pendingOrderFactAllowed(fact, create: item.create) == (days == nil || days == 30))
        #expect(!RenewBatchDriver.pendingOrderFactAllowed(try #require(RenewBatchDriver.orderFacts(elsewhere).first), create: item.create))
        #expect(RenewBatchDriver.pendingOrderFactAllowed("order:0x\(Hex.encode(OneInchProtocol.feeTaker.bytes))|\(days ?? 30)d", create: item.create))
    }
}
