@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// O condutor do "Renovar todas" em lote (pedido do dono, 14/12/2026), com uma rede falsa: a ordem das coisas (gravar tudo
/// antes de enviar, nonces, 1inch com recibo, CoW com a hora do aceite), as falhas de cada passo, a espera das provas, a
/// criacao em blocos com as tentativas gravadas antes, o 429, e a retomada depois de o app morrer em cada passo. E os itens
/// da revisao do motor: a hora do aceite pela rede, o 429 da 1inch marcado, e as 6 voltas da montagem.
@Suite("Renovar todas: o condutor do lote", .oneInchOn)
struct RenewBatchDriverTests {
    typealias B = RenewBatchTests
    typealias F = EVMTradeFixtures
    typealias E = EVMOneInchEngineTests
    typealias T = LimitTwinEngineTests
    typealias H = EVMTradeHarness

    // MARK: Os falsos

    struct Dummy: SignableTransaction {
        let chain: Chain = .base
        let signingRequests: [SigningRequest] = []
        func assemble(with signatures: [ProducedSignature]) throws -> SignedTransaction { throw SigningError.wrongSignatureCount }
    }

    /// `sentBoth`: a nas duas chegou aos dois livros (o UID e o hash). `sent` devolve so o UID (na nas duas, so a CoW).
    /// Auditoria 3 de 17/12/2026: `refusedLanded`, a recusa com as autorizacoes ja confirmadas na rede; `refusedUnsent`, a recusa
    /// com nada transmitido (o plano vencido); `lockedUnsent`, a sessao que mudou antes da transmissao.
    enum CreateAnswer: Sendable { case sent, sentBoth, refused, rateLimited(times: Int), uncertain, refusedLanded, refusedUnsent, lockedUnsent, senderStoppedUnsent }

    /// O roteiro da rede falsa e tudo o que ela viu, na ordem.
    actor Script {
        var events: [String] = []
        var oneInchPlans: [UUID: [String]] = [:]
        var cowPlans: [UUID: [String]] = [:]
        var createPlans: [UUID: String] = [:]
        var badReferences = false
        /// Pentest de 15/12/2026, A6: a base da prova que a rede nao deu.
        var unknownBase = false
        /// Build 27: a base que a montagem viu e a referencia assinada perdeu (o recurso de reserva do `sendCancel`).
        var baseLostAfterPrepare = false
        /// Build 27: quantas montagens seguidas saem sem a base antes de uma com ela; e quantas vezes a montagem perguntou.
        var baseMisses = 0
        var baseAsks = 0
        func baseKnown() -> Bool {
            baseAsks += 1
            if unknownBase { return false }
            if baseMisses > 0 {
                baseMisses -= 1
                return false
            }
            return true
        }
        var oneInchReceipt: TransferStatus? = .confirmed(detail: nil)
        var oneInchBroadcastRefused = false
        var cowAnswer: String = "accepted"   // accepted, refused, uncertain
        var acceptedAt = Date(timeIntervalSince1970: 5_000)
        var chainTime: Date?
        var cowStates: [String: OrderProgress.State] = [:]
        var proved: Set<String> = []
        var gone: [String: String] = [:]
        var planRefused: Set<String> = []
        var answers: [String: CreateAnswer] = [:]
        var existing: Set<String> = []
        var presenceUnknown = false
        var presenceAsked: [[String]] = []
        /// Correcao B: as respostas das transmissoes da 1inch, na ordem ("ok", "refused", "uncertain"); vazia, "ok".
        var oneInchBroadcasts: [String] = []
        /// Leituras da API da CoW em sequencia por UID (consumidas antes de `cowStates`).
        var cowStateQueue: [String: [OrderProgress.State?]] = [:]
        /// Leituras da presenca em sequencia (consumidas antes da regra de `existing`).
        var presenceQueue: [OrderPresence] = []
        /// Quando cada leitura da presenca veio (o relogio do teste).
        var presenceTimes: [Date] = []
        var balance: BigUInt? = BigUInt(decimal: "1000000000000000000000000000000")
        /// Pentest de 15/12/2026, F1 e F8: as linhas cuja ordem nova leva a autorizacao (`approve`) a estes spenders.
        var approvalSpenders: [String: [EVMAddress]] = [:]
        func setApprovals(_ row: String, _ spenders: [EVMAddress]) { approvalSpenders[row.lowercased()] = spenders }

        func log(_ event: String) { events.append(event) }
        func set(_ change: @Sendable (Script) async -> Void) async { await change(self) }
        func setProved(_ ids: [String]) { proved.formUnion(ids.map { $0.lowercased() }) }
        func setCowAnswer(_ answer: String) { cowAnswer = answer }
        func setReceipt(_ receipt: TransferStatus?) { oneInchReceipt = receipt }
        func setCowState(_ uid: String, _ state: OrderProgress.State?) { cowStates[uid.lowercased()] = state }
        func setChainTime(_ date: Date?) { chainTime = date }
        func setAnswer(_ row: String, _ answer: CreateAnswer) { answers[row.lowercased()] = answer }
        func setPlanRefused(_ row: String) { planRefused.insert(row.lowercased()) }
        func setExisting(_ ids: [String]) { existing.formUnion(ids) }
        func setPresenceUnknown(_ value: Bool) { presenceUnknown = value }
        func setBadReferences(_ value: Bool) { badReferences = value }
        func setUnknownBase(_ value: Bool) { unknownBase = value }
        func setBaseLostAfterPrepare(_ value: Bool) { baseLostAfterPrepare = value }
        func setBaseMisses(_ value: Int) { baseMisses = value }
        func setGone(_ old: String, _ text: String) { gone[old.lowercased()] = text }
        func noteOneInchPlan(_ id: UUID, _ hashes: [String]) { oneInchPlans[id] = hashes }
        func noteCoWPlan(_ id: UUID, _ uids: [String]) { cowPlans[id] = uids }
        func noteCreate(_ id: UUID, _ row: String) { createPlans[id] = row }
        func nextAnswer(_ row: String) -> CreateAnswer {
            let answer = answers[row] ?? .sent
            if case .rateLimited(let times) = answer {
                answers[row] = times > 1 ? .rateLimited(times: times - 1) : .sent
            }
            return answer
        }
        func asked(_ ids: [String]) { presenceAsked.append(ids) }
        func setBroadcasts(_ answers: [String]) { oneInchBroadcasts = answers }
        func setPresence(_ answers: [OrderPresence]) { presenceQueue = answers }
        func nextBroadcast() -> String { oneInchBroadcasts.isEmpty ? "ok" : oneInchBroadcasts.removeFirst() }
        func setCowStates(_ uid: String, _ states: [OrderProgress.State?]) { cowStateQueue[uid.lowercased()] = states }
        func nextCowState(_ uid: String) -> OrderProgress.State? {
            if var queue = cowStateQueue[uid], !queue.isEmpty {
                let first = queue.removeFirst()
                cowStateQueue[uid] = queue
                return first
            }
            return cowStates[uid]
        }
        func nextPresence() -> OrderPresence? { presenceQueue.isEmpty ? nil : presenceQueue.removeFirst() }
        func notePresenceTime(_ at: Date) { presenceTimes.append(at) }
    }

    struct FakeNetwork: RenewBatchNetwork {
        let s: Script
        let chain: Chain = .base
        let account: DerivedAccount
        let l1PerTransaction: BigUInt = 0
        /// The test's clock: every plan this network builds is stamped with it (the driver reads the same clock through
        /// `deps.now`). Without it, a plan stamped with the wall clock is younger than the test thinks on a slow machine, and a
        /// plan the test aged past its lifetime (or past `refreshAfter`) is still fresh.
        var clock: Clock? = nil
        var stamp: Date { clock?.now ?? .now }

        static func plan(_ kind: PlanReview.Kind, _ count: Int = 1, ack: String? = nil, createdAt: Date = .now) -> SigningPlan {
            SigningPlan(walletID: B.wallet, chain: .base, review: PlanReview(kind: kind, title: "", lines: [], acknowledgement: ack),
                        transactions: (0..<count).map { _ in Dummy() }, createdAt: createdAt)
        }

        func planOneInchCancel(_ orders: [OpenOrder], walletID: UUID, nonceQueue: PendingNonceQueue?) async throws -> SigningPlan {
            let plan = Self.plan(.cancelOrder, createdAt: stamp)
            await s.noteOneInchPlan(plan.id, orders.map { $0.id.lowercased() })
            return plan
        }
        func oneInchCancelReferences(plan: SigningPlan, signed: [SignedTransaction]) async -> [OneInchCancelReference] {
            guard await !s.badReferences, let hashes = await s.oneInchPlans[plan.id] else { return [] }
            let unknown = await s.unknownBase, lostLater = await s.baseLostAfterPrepare
            let lost = unknown || lostLater
            let base: OneInchCancelBase? = lost ? nil : OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32))
            return hashes.map { OneInchCancelReference(orderHash: Hex.decode($0)!, transaction: "0xtx-" + signed[0].id, base: base) }
        }
        func oneInchCancelBaseKnown(_ plan: SigningPlan) async -> Bool { await s.baseKnown() }
        func planCoWCancel(uids: [String], walletID: UUID) async throws -> SigningPlan {
            let plan = Self.plan(.cancelOrder, createdAt: stamp)
            await s.noteCoWPlan(plan.id, uids)
            return plan
        }
        func submitCoWCancel(_ signed: [SignedTransaction], plan: SigningPlan) async -> CoWOffchainCancelOutcome {
            let uids = await s.cowPlans[plan.id] ?? []
            await s.log("cow:\(uids.count)")
            switch await s.cowAnswer {
            case "refused": return .refused("recusou")
            case "uncertain": return .uncertain("sem resposta")
            case "noTime": return .acceptedWithoutTime(uids)
            default:
                let at = await s.acceptedAt
                return .accepted(uids.map { CoWCancelReference(offchainUID: Hex.decode($0)!, acceptedAt: at) })
            }
        }
        func submit(_ signed: [SignedTransaction], plan: SigningPlan,
                    stillSameSession: @escaping @Sendable () async -> Bool) async throws -> TradeSubmission {
            if let hashes = await s.oneInchPlans[plan.id] {
                await s.log("1inch:\(hashes.count)")
                if await s.oneInchBroadcastRefused { throw TradeRefusedForSure(reason: "nao saiu") }
                switch await s.nextBroadcast() {
                case "refused": throw TradeRefusedForSure(reason: "nao saiu")
                case "uncertain": throw SendEngineError.message("sem resposta do no")
                default: return TradeSubmission(ids: ["0xtx-" + signed[0].id])
                }
            }
            let row = await s.createPlans[plan.id] ?? "?"
            await s.log("create:\(row)")
            switch await s.nextAnswer(row) {
            case .sent: return TradeSubmission(ids: ["0xnew-" + row])
            case .sentBoth: return TradeSubmission(ids: ["0xnew-" + row, "0xone-" + row])
            case .refused: throw TradeRefusedForSure(reason: "o livro recusou")
            case .rateLimited: throw TradeRefusedForSure(reason: "pressa", rateLimited: true)
            case .uncertain: throw TradeSubmissionUncertain(detail: nil, notes: [], signedOrder: B.cowOrder([UInt8](repeating: 1, count: 56)))
            case .refusedLanded: throw TradeRefusedForSure(reason: "o livro recusou", prerequisitesConfirmed: true)
            case .refusedUnsent: throw TradeRefusedForSure(reason: "venceu", unbroadcast: signed.dropLast().map(\.id))
            case .senderStoppedUnsent:
                throw TradeRefusedForSure(reason: RenewSendGate.stoppedReason, unbroadcast: signed.dropLast().map(\.id), senderStopped: true)
            case .lockedUnsent:
                throw TradeRefusedForSure(reason: RenewBatchDriver.lockedCreate, sessionChanged: true, unbroadcast: signed.dropLast().map(\.id))
            }
        }
        func transactionStatus(_ id: String) async -> TransferStatus? { await s.oneInchReceipt }
        func cowOrderState(uid: String) async -> OrderProgress.State? { await s.nextCowState(uid.lowercased()) }
        func chainTime() async -> Date? { await s.chainTime }
        /// A prova como a de verdade a exige: a referencia do cancelamento gravada no registro, e a rede dizendo que fechou.
        func replacementState(_ record: LimitRenewal, now: Date) async -> LimitReplacementState {
            guard let replacement = record.replacement else { return .gone("sem troca") }
            let old = replacement.oldOrderID.lowercased()
            if let text = await s.gone[old] { return .gone(text) }
            if replacement.oldVenue != .oneInch, replacement.cowCancel == nil { return .waiting }
            if (replacement.oldVenue == .oneInch || replacement.oneInchHash != nil), replacement.oneInchCancel == nil { return .waiting }
            return await s.proved.contains(old) ? .ready : .waiting
        }
        func oneInchCancel(for replacement: LimitRenewal.Replacement) async -> OneInchCancelReference? { replacement.oneInchCancel }
        func planCreates(_ network: RenewBatchNetworkPlan, walletID: UUID, cowCancels: [String: CoWCancelReference],
                         oneInchCancels: [String: OneInchCancelReference], nonceQueue: PendingNonceQueue?) async -> RenewCreatePlans {
            var planned: [RenewPlannedCreate] = [], refused: [RenewRefusedCreate] = []
            for create in network.creates {
                let cow = create.replacesCoW.flatMap { cowCancels[$0] }, one = create.replacesOneInch.flatMap { oneInchCancels[$0] }
                guard create.request(walletID: walletID, batch: nil, nonceQueue: nil, cowCancel: cow, oneInchCancel: one, oneInchRecords: [],
                                     backgroundWatch: true) != nil else {
                    refused.append(RenewRefusedCreate(create: create, reason: RenewBatchComposer.missingProof)); continue
                }
                if await s.planRefused.contains(create.rowID) { refused.append(RenewRefusedCreate(create: create, reason: "montagem recusada")); continue }
                await s.log("plan:\(create.rowID)")
                var plan = Self.plan(.limitOrder, ack: create.venue == .both ? "vende o dobro" : nil, createdAt: stamp)
                // F1 e F8: a autorizacao de verdade (`approve(spender, valor)` ao contrato do token vendido) antes da ordem.
                if let spenders = await s.approvalSpenders[create.rowID.lowercased()], case .token(let contract) = create.sell.kind,
                   let token = try? EVMAddress(contract), let evm = try? EVMAccount(path: EVMTestAccounts.path, publicKey: account.publicKey) {
                    var transactions: [any SignableTransaction] = []
                    for (offset, spender) in spenders.enumerated() {
                        if let approve = try? EVMTransaction(chain: .base, account: evm, nonce: UInt64(40 + offset),
                                                             fee: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 10), gasLimit: 100_000,
                                                             to: token, value: 0, data: ERC20.approve(spender: spender, amount: create.amountIn)) {
                            transactions.append(approve)
                        }
                    }
                    plan = SigningPlan(walletID: B.wallet, chain: .base, review: plan.review, transactions: transactions + [Dummy()], createdAt: stamp)
                }
                await s.noteCreate(plan.id, create.rowID)
                planned.append(RenewPlannedCreate(create: create, plan: plan, cowUID: create.venue == .oneInch ? nil : "0xnew-" + create.rowID,
                                                  oneInchHash: create.venue == .cow ? nil : "0xone-" + create.rowID, oneInchSlot: nil))
            }
            return RenewCreatePlans(planned: planned, refused: refused)
        }
        func nativeBalance() async -> BigUInt? { await s.balance }
        func presence(ids: [String]) async -> OrderPresence {
            await s.asked(ids)
            if let next = await s.nextPresence() { return next }
            if await s.presenceUnknown { return .unknown }
            let existing = await s.existing
            return ids.contains(where: existing.contains) ? .exists : .absent
        }
        func asset(id: String) -> Asset? { [F.usdc.id: F.usdc, E.weth.id: E.weth][id] }
    }

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ start: Date) { value = start }
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
    }

    actor Store {
        var list: [LimitRenewal] = []
        var writes = 0
        var failing = false
        var signs = 0
        var cancelSign = false
        var nonces = 0
        var afterCancelled: [RenewCancelSent] = []
        var created: [String] = []
        /// Pentest de 15/12/2026, F1: quantas vezes os nonces anotados de um plano sairam da fila (`releaseNonces`).
        var released = 0
        let s: Script
        init(_ s: Script) { self.s = s }
        func didRelease() { released += 1 }
        func update(_ transform: ([LimitRenewal]) -> [LimitRenewal]) async throws {
            guard !failing else { throw SendEngineError.message("travado") }
            list = transform(list)
            writes += 1
            await s.log("save")
        }
        func setFailing(_ value: Bool) { failing = value }
        func setCancelSign(_ value: Bool) { cancelSign = value }
        func signed(_ plan: SigningPlan) -> RenewSignResult {
            signs += 1
            if cancelSign { return .cancelled }
            return .signed(plan.transactions.indices.map { SignedTransaction(chainID: "base", raw: [UInt8($0)], encoded: "", id: "\(signs)-\($0)") })
        }
        func noted() async { nonces += 1; await s.log("nonces") }
        func cancelled(_ sent: RenewCancelSent) { afterCancelled.append(sent) }
        func didCreate(_ created: RenewCreated) { self.created.append(created.create.rowID) }
        func replace(_ list: [LimitRenewal]) { self.list = list }
    }

    struct Rig {
        let s: Script
        let store: Store
        let clock: Clock
        let driver: RenewBatchDriver
    }

    /// Uma vez so, na primeira espera do condutor: o "outro" (a segunda tela) entra ali.
    actor OnSleep {
        var job: (@Sendable () async -> Void)?
        func set(_ job: @escaping @Sendable () async -> Void) { self.job = job }
        func take() -> (@Sendable () async -> Void)? {
            defer { job = nil }
            return job
        }
    }

    static func driver(_ s: Script, _ store: Store, _ clock: Clock, onSleep: OnSleep? = nil,
                       beforeCreate: (@Sendable (RenewPlannedCreate) async -> Void)? = nil) throws -> RenewBatchDriver {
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
        deps.releaseNonces = { _, _ in await store.didRelease() }
        if let beforeCreate { deps.beforeCreate = { planned, _ in await beforeCreate(planned) } }
        return RenewBatchDriver(walletID: B.wallet, deps: deps, networks: [FakeNetwork(s: s, account: account, clock: clock)])
    }

    static func rig(onSleep: OnSleep? = nil, beforeCreate: (@Sendable (Store, RenewPlannedCreate) async -> Void)? = nil) throws -> Rig {
        let s = Script()
        let store = Store(s)
        let clock = Clock(Date())
        var hook: (@Sendable (RenewPlannedCreate) async -> Void)?
        if let beforeCreate { hook = { @Sendable planned in await beforeCreate(store, planned) } }
        return Rig(s: s, store: store, clock: clock, driver: try driver(s, store, clock, onSleep: onSleep, beforeCreate: hook))
    }

    static func extras(_ network: RenewBatchNetworkPlan) -> [RenewCreate] {
        network.creates.filter { $0.replacesCoW == nil && $0.replacesOneInch == nil }
    }

    static func olds(_ network: RenewBatchNetworkPlan) -> [String] { network.records.compactMap(\.replacement?.oldOrderID) }

    /// O caminho inteiro de uma rede: cancelar, esperar a prova, criar.
    static func runAll(_ r: Rig, _ network: RenewBatchNetworkPlan) async throws -> (RenewCancelReport?, RenewCreateReport) {
        var cancelReport: RenewCancelReport?
        if let prep = try await r.driver.prepareCancel(network) {
            guard case .sent(let report) = await r.driver.executeCancel(prep) else { Issue.record("cancelamento nao saiu"); throw CancellationError() }
            cancelReport = report
        }
        await r.s.setProved(olds(network))
        let status = await r.driver.poll(chainID: Chain.base.id, oldOrderIDs: olds(network))
        #expect(Set(status.ready) == Set(olds(network)))
        let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: status.ready, extras: extras(network))
        guard case .sent(let report) = await r.driver.executeCreates(prep) else { Issue.record("criacao nao saiu"); throw CancellationError() }
        return (cancelReport, report)
    }

    // MARK: Caminho feliz

    @Test("Cada escolha de livros: uma confirmacao para cancelar, tudo gravado antes, 1inch antes da CoW, uma para criar; nada sobra")
    func happyPaths() async throws {
        let rows = try B.rows()
        for books in [LimitOrderVenue.cow, .oneInch, .both] {
            let r = try Self.rig()
            let network = try #require(try B.plan([rows.cow, rows.oneInch, rows.pair], books).networks.first)
            let (cancel, created) = try await Self.runAll(r, network)
            let events = await r.s.events
            // Gravar vem antes de qualquer envio; os nonces antes da 1inch; a 1inch antes da CoW.
            if let firstSend = events.firstIndex(where: { $0.hasPrefix("1inch") || $0.hasPrefix("cow") }) {
                #expect(events.firstIndex(of: "save")! < firstSend, "\(books): \(events)")
            }
            if let one = events.firstIndex(where: { $0.hasPrefix("1inch") }) {
                #expect(events.firstIndex(of: "nonces")! < one)
                if let cow = events.firstIndex(where: { $0.hasPrefix("cow") }) { #expect(one < cow) }
            }
            #expect(cancel?.dropped.isEmpty ?? true)
            #expect(created.created.count == network.creates.count, "\(books): \(created.refused.map(\.reason))")
            #expect(created.refused.isEmpty && created.uncertain.isEmpty && created.notTried.isEmpty)
            // Duas confirmacoes (uma por fase), os registros todos fora, e o app avisado de cada criada.
            #expect(await r.store.signs == (network.cowCancels.isEmpty && network.oneInchCancels.isEmpty ? 1 : 2))
            #expect(await r.store.list.isEmpty)
            #expect(await r.store.created.count == network.creates.count)
            // A CoW numa assinatura so, com todos os UIDs; a 1inch numa transacao so.
            // Com V = as duas, a CoW do par vai numa mensagem propria, depois da 1inch confirmada (correcao A).
            #expect(events.filter { $0.hasPrefix("cow") }.count == (books == .oneInch ? 0 : books == .both ? 2 : 1))
            #expect(events.filter { $0.hasPrefix("1inch") }.count == (books == .cow ? 0 : 1))
            if books != .oneInch {
                #expect(await r.store.afterCancelled.first?.cowOffchain.count == network.cowCancels.flatMap { $0 }.count)
            }
        }
    }

    @Test("Os registros levam a transacao da 1inch das ASSINADAS e a marca do fora da cadeia antes de qualquer envio; o aceite anota a hora")
    func recordsBeforeSend() async throws {
        let rows = try B.rows()
        let r = try Self.rig()
        let network = try #require(try B.plan([rows.cow, rows.pair], .both).networks.first)
        let prep = try #require(try await r.driver.prepareCancel(network))
        // Correcao A: a CoW do par numa mensagem propria, separada da linha so da CoW (as duas na mesma confirmacao).
        #expect(network.cowCancels.map { $0.map(\.id) } == [[rows.cow.lead.id], [rows.pair.lead.id]])
        #expect(prep.cowCount == 2 && prep.oneInchCount == 1 && prep.combined.transactions.count == 3)
        guard case .sent = await r.driver.executeCancel(prep) else { Issue.record("nao saiu"); return }
        let list = await r.store.list
        let pair = try #require(list.first { $0.replacement?.oldOrderID == rows.pair.lead.id })
        #expect(pair.replacement?.oneInchCancelTx?.hasPrefix("0xtx-") == true)
        #expect(pair.replacement?.cowOffchainBatch == true && pair.replacement?.cowCancelOffchainAt == Date(timeIntervalSince1970: 5_000))
        #expect(list.allSatisfy { $0.replacement?.cowCancelOffchainAt != nil })
        // Correcao D: a hora do envio ficou gravada (antes do envio) em cada uma.
        #expect(list.allSatisfy { $0.replacement?.cowCancelSentAt == r.clock.now })
    }

    // MARK: Falhas do cancelamento

    @Test("A gravacao dos registros falhou: nada sai; o dono desistiu na confirmacao: nada gravado; referencias que nao batem: nada sai")
    func persistFailureSendsNothing() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow, rows.oneInch, rows.pair], .both).networks.first)
        let r = try Self.rig()
        await r.store.setFailing(true)
        let prep = try #require(try await r.driver.prepareCancel(network))
        #expect(await r.driver.executeCancel(prep) == .notSaved(LimitReplacements.notSaved))
        let events1 = await r.s.events, nonces1 = await r.store.nonces
        #expect(events1.isEmpty && nonces1 == 0)

        let quit = try Self.rig()
        await quit.store.setCancelSign(true)
        let again = try #require(try await quit.driver.prepareCancel(network))
        #expect(await quit.driver.executeCancel(again) == .notSigned(nil))
        let writes2 = await quit.store.writes, events2 = await quit.s.events
        #expect(writes2 == 0 && events2.isEmpty)

        let bad = try Self.rig()
        await bad.s.setBadReferences(true)
        let third = try #require(try await bad.driver.prepareCancel(network))
        #expect(await bad.driver.executeCancel(third) == .notSaved(RenewBatchDriver.noReferences))
        let writes3 = await bad.store.writes, events3 = await bad.s.events
        #expect(writes3 == 0 && events3.isEmpty)
    }

    @Test("O cancelamento da 1inch falhou na rede: as linhas dele saem (registros fora, antigas ficam); a CoW do par nao sai, a linha so da CoW sai")
    func oneInchCancelFails() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow, rows.oneInch, rows.pair], .both).networks.first)
        let r = try Self.rig()
        await r.s.setReceipt(.failed(reason: "revert"))
        let prep = try #require(try await r.driver.prepareCancel(network))
        guard case .sent(let report) = await r.driver.executeCancel(prep) else { Issue.record("nao saiu"); return }
        #expect(Set(report.dropped.keys) == Set([rows.oneInch.lead.id.lowercased(), rows.pair.lead.id.lowercased()]))
        // Correcao I: o aviso do par diz que as duas continuam (a da CoW nunca saiu).
        #expect(report.dropped[rows.oneInch.lead.id.lowercased()] == RenewBatchDriver.cancelRefused)
        #expect(report.dropped[rows.pair.lead.id.lowercased()] == RenewBatchDriver.pairCancelFailed)
        // Correcao A: a mensagem do par (separada) nao sai; a da linha so da CoW sai na mesma confirmacao.
        #expect(report.cowNotSent.isEmpty)
        #expect(await r.s.events.filter { $0.hasPrefix("cow") } == ["cow:1"])
        let left = await r.store.list.compactMap(\.replacement?.oldOrderID)
        #expect(left == [rows.cow.lead.id])
        #expect(await r.store.list.first?.replacement?.cowCancelOffchainAt != nil)
    }

    @Test("A CoW recusou: as linhas dela saem; sem resposta certa: o registro fica sem hora, e so a API mostrando cancelada anota a hora (a de agora)")
    func cowRefusedOrUncertain() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow], .cow).networks.first)
        let refused = try Self.rig()
        await refused.s.setCowAnswer("refused")
        // Correcao C: a recusa so tira a linha com a API mostrando a antiga aberta (e sem envio anterior).
        await refused.s.setCowState(rows.cow.lead.id, .open)
        guard case .sent(let report) = await refused.driver.executeCancel(try #require(try await refused.driver.prepareCancel(network))) else {
            Issue.record("nao saiu"); return
        }
        let refusedList = await refused.store.list
        #expect(report.dropped[rows.cow.lead.id.lowercased()] == RenewBatchDriver.cowRefused && refusedList.isEmpty)

        let r = try Self.rig()
        await r.s.setCowAnswer("uncertain")
        guard case .sent(let unsure) = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else {
            Issue.record("nao saiu"); return
        }
        #expect(unsure.cowUncertain == [rows.cow.lead.id.lowercased()])
        let record = try #require(await r.store.list.first?.replacement)
        #expect(record.cowOffchainBatch == true && record.cowCancelOffchainAt == nil)
        // Sem resposta da API: espera. A API ainda aberta: espera, e a tela pode oferecer "Cancelar na CoW".
        #expect(await r.driver.poll(chainID: Chain.base.id).waiting == [record.oldOrderID])
        await r.s.setCowState(record.oldOrderID, .open)
        #expect(await r.driver.poll(chainID: Chain.base.id).cowStillOpen == [record.oldOrderID])
        // A API mostra cancelada: a hora e a maior entre o relogio e a rede, nunca antes (e nunca a do envio).
        await r.s.setCowState(record.oldOrderID, .cancelled)
        let chainAhead = r.clock.now.addingTimeInterval(600)
        await r.s.setChainTime(chainAhead)
        await r.s.setProved([record.oldOrderID])
        #expect(await r.driver.poll(chainID: Chain.base.id).ready == [record.oldOrderID])
        #expect(await r.store.list.first?.replacement?.cowCancelOffchainAt == chainAhead)
    }

    @Test("Retomada com a marca sem hora: sem a hora da rede, nada e anotado; com ela, a maior; aberta passada a folga (duas leituras), sai; executada, sai")
    func markerResume() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow], .cow).networks.first)
        // O app morreu depois de gravar e antes (ou durante) o envio a CoW: os registros estao la, sem hora.
        let r = try Self.rig()
        await r.store.replace(network.records)
        let old = try #require(network.records.first?.replacement?.oldOrderID)
        await r.s.setCowState(old, .cancelled)
        // Correcao E: a API diz cancelada e a rede nao da a hora: nada e anotado, a espera tenta depois.
        #expect(await r.driver.poll(chainID: Chain.base.id).waiting == [old])
        #expect(await r.store.list.first?.replacement?.cowCancelOffchainAt == nil)
        let chainBehind = r.clock.now.addingTimeInterval(-900)
        await r.s.setChainTime(chainBehind)
        _ = await r.driver.poll(chainID: Chain.base.id)
        // Pentest de 15/12/2026, I5: o aparelho 15 minutos a frente da rede: a hora da rede mais 2 minutos, nao a do aparelho.
        #expect(await r.store.list.first?.replacement?.cowCancelOffchainAt == chainBehind.addingTimeInterval(120))

        let open = try Self.rig()
        await open.store.replace(network.records)
        await open.s.setCowState(old, .open)
        // Correcao D: a mensagem nunca saiu (sem `cowCancelSentAt`): a folga comeca na primeira leitura aberta.
        #expect(await open.driver.poll(chainID: Chain.base.id).cowStillOpen == [old])
        #expect(await open.store.list.first?.replacement?.cowOpenSeenAt == open.clock.now)
        open.clock.advance(RenewBatchDriver.offchainMarkerGrace + 1)
        let before = open.clock.now
        let status = await open.driver.poll(chainID: Chain.base.id)
        let openList = await open.store.list
        #expect(status.gone[old] == RenewBatchDriver.cowStillOpenNotice && openList.isEmpty)
        // A segunda leitura veio 15 s depois da primeira.
        #expect(open.clock.now.timeIntervalSince(before) >= 15)

        let filled = try Self.rig()
        await filled.store.replace(network.records)
        await filled.s.setCowState(old, .filled)
        #expect(await filled.driver.poll(chainID: Chain.base.id).gone[old] == RenewBatchDriver.oldEnded)
    }

    // MARK: Espera e criacao

    @Test("A prova de uma nunca chega: as outras seguem; nenhuma ordem nova sai de registro sem prova (nem pedindo direto)")
    func proofNeverArrives() async throws {
        let rows = try B.rows()
        let validTo = UInt32(B.whole(5 * 86_400).timeIntervalSince1970)
        let extra = OpenOrderRow.single(B.cowOrder(try T.uid(validTo: validTo, fill: 0xC7), remaining: F.amount + 1))
        let network = try #require(try B.plan([rows.cow, extra], .cow).networks.first)
        let r = try Self.rig()
        guard case .sent = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else { return }
        let stuck = rows.cow.lead.id
        await r.s.setProved([extra.lead.id])
        let status = await r.driver.poll(chainID: Chain.base.id)
        #expect(status.ready == [extra.lead.id] && status.waiting == [stuck])
        // Pedindo as duas: a sem prova espera (H7: nunca sai do lote por uma leitura) e nunca e montada.
        let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: [stuck, extra.lead.id])
        #expect(prep.waiting == [stuck] && prep.excluded.isEmpty)
        #expect(prep.plans.planned.map(\.create.rowID) == [extra.lead.id.lowercased()])
        #expect(await r.s.events.contains("plan:\(stuck.lowercased())") == false)
        guard case .sent(let report) = await r.driver.executeCreates(prep) else { Issue.record("nao saiu"); return }
        #expect(report.created.count == 1)
        // O registro sem prova continua, para a pergunta de sempre.
        #expect(await r.store.list.compactMap(\.replacement?.oldOrderID) == [stuck])
        // So com registros sem prova: nada montado, nada a confirmar.
        let none = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: [stuck])
        #expect(none.combined == nil && none.plans.planned.isEmpty)
    }

    @Test("Regra do fora da cadeia: a antiga da CoW cancelada fora da cadeia nunca vira ordem nova so na 1inch")
    func offchainNeverToOneInch() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow], .cow).networks.first)
        var record = try #require(network.records.first)
        record.venue = .oneInch
        record.replacement?.cowCancelOffchainAt = Date()
        let fake = FakeNetwork(s: Script(), account: try B.account)
        guard case .failure(let text) = RenewBatchDriver.create(from: record, network: fake) else { Issue.record("montou"); return }
        #expect(text.text == RenewBatchDriver.wrongBookAfterOffchain)
        // Pentest de 15/12/2026, A3: o par com um livro so nao entra no lote (a gemea na CoW teria o UID da que sai).
        #expect(try B.plan([rows.pair], .cow).skipped.map(\.reason) == [.pairNeedsBoth])
        #expect(try B.plan([rows.pair], .oneInch).skipped.map(\.reason) == [.pairNeedsBoth])
        // A gemea do lote (a da conversao C: a 1inch refeita como gemea da CoW que fica) volta do registro com o prazo da que
        // fica (`twinOf`), sem os 30 dias.
        let pair = try #require(try B.plan([rows.pair], .both).networks.first)
        let reference = OneInchCancelReference(orderHash: Hex.decode(B.hash(0x12))!, transaction: "0xtx-1", base: nil)
        let saved = LimitReplacements.updatingOneInchCancel(oldOrderID: rows.pair.lead.id, reference: reference, in: pair.records)
        let converted = try #require(LimitReplacements.convertingToOneInchTwin(cowOrderID: rows.pair.lead.id, in: saved)?.first)
        guard case .success(let twin) = RenewBatchDriver.create(from: converted, network: fake) else { Issue.record("nao montou"); return }
        #expect(twin.twinOf == .cow(uid: rows.pair.lead.id) && twin.validFor == nil && twin.venue == .oneInch)
        #expect(twin.replacesOneInch == B.hash(0x12).lowercased() && twin.replacesCoW == nil)
    }

    @Test("Pentest de 15/12/2026, I3: os prazos contam de uma hora so da rodada, gravada no registro; o bloco assinado depois da o mesmo prazo")
    func oneDeadlineBasePerRun() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow], .cow).networks.first)
        let create = try #require(network.creates.first)
        let record = try #require(network.records.first)
        let base = try #require(create.validFrom)
        #expect(base.timeIntervalSince1970 == base.timeIntervalSince1970.rounded(.down))
        #expect(record.replacement?.deadlineBase == base)
        // A retomada (o registro) da a mesma hora de onde contar.
        let fake = FakeNetwork(s: Script(), account: try B.account)
        guard case .success(let resumed) = RenewBatchDriver.create(from: record, network: fake) else { Issue.record("nao montou"); return }
        #expect(resumed.validFrom == base && resumed.validFor == create.validFor)
        // O pedido ao motor: assinado agora ou 10 minutos depois, vence no mesmo segundo.
        let uid = try #require(Hex.decode(rows.cow.lead.id))
        let cancel = CoWCancelReference(offchainUID: uid, acceptedAt: base)
        let request = try #require(create.request(walletID: B.wallet, batch: nil, nonceQueue: nil, cowCancel: cancel, oneInchCancel: nil,
                                                  oneInchRecords: [], backgroundWatch: false))
        let validFor = try #require(create.validFor)
        for later in [TimeInterval(3), 600, 7_200] {
            let now = base.addingTimeInterval(later)
            let left = try #require(request.validFor(at: now))
            #expect((now.timeIntervalSince1970 + left).rounded(.down) == base.timeIntervalSince1970 + validFor)
        }
        // O registro de antes (sem a hora): conta de agora, como sempre.
        var legacy = record
        legacy.replacement?.deadlineBase = nil
        guard case .success(let old) = RenewBatchDriver.create(from: legacy, network: fake) else { Issue.record("nao montou"); return }
        #expect(old.validFrom == nil)
    }

    @Test("Pentest de 15/12/2026, L6: o registro de antes da A3 (gemea na CoW no lugar da CoW do mesmo par) sai separado, com 30 dias")
    func preA3RecordUnpairs() async throws {
        let rows = try B.rows()
        let pair = try #require(try B.plan([rows.pair], .both).networks.first)
        var record = try #require(pair.records.first { $0.replacement?.oldOrderID.lowercased() == rows.pair.lead.id.lowercased() })
        record.venue = .cow
        record.replacement?.twinOf = B.hash(0x12)
        let replacement = try #require(record.replacement)
        #expect(replacement.oldVenue != .oneInch)
        #expect(RenewBatchDriver.unpairs(replacement, venue: .cow))
        let fake = FakeNetwork(s: Script(), account: try B.account)
        guard case .success(let create) = RenewBatchDriver.create(from: record, network: fake) else { Issue.record("nao montou"); return }
        // Sem gemea (o par exige o mesmo prazo, e o mesmo prazo daria o UID da cancelada): 30 dias, UID novo.
        #expect(create.twinOf == nil && create.validFor == RenewBatchPlanner.validFor && create.venue == .cow)
        #expect(create.replacesCoW == rows.pair.lead.id.lowercased())
        // A gemea da 1inch (a conversao C) e a ordem sem gemea seguem como antes.
        var oneInch = record
        oneInch.venue = .oneInch
        oneInch.replacement?.cowCancelOffchainAt = nil
        oneInch.replacement?.cowOffchainBatch = nil
        #expect(!RenewBatchDriver.unpairs(try #require(oneInch.replacement), venue: .oneInch))
        var plain = record
        plain.replacement?.twinOf = nil
        #expect(!RenewBatchDriver.unpairs(try #require(plain.replacement), venue: .cow))
    }

    @Test("Recusa no meio: as outras saem; a recusada perde os ids tentados e fica para a pergunta; o 429 espera, confere e envia")
    func refusedAndRateLimited() async throws {
        let validTo = UInt32(B.whole(5 * 86_400).timeIntervalSince1970)
        let rows = try [0xE1, 0xE2, 0xE3].map { OpenOrderRow.single(B.cowOrder(try T.uid(validTo: validTo, fill: UInt8($0)), remaining: F.amount + BigUInt($0))) }
        let network = try #require(try B.plan(rows, .cow).networks.first)
        let r = try Self.rig()
        guard case .sent = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else { return }
        await r.s.setProved(Self.olds(network))
        let ids = rows.map { $0.lead.id.lowercased() }
        await r.s.setAnswer(ids[1], .refused)
        await r.s.setAnswer(ids[2], .rateLimited(times: 2))
        let start = r.clock.now
        let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: Self.olds(network))
        guard case .sent(let report) = await r.driver.executeCreates(prep) else { Issue.record("nao saiu"); return }
        #expect(report.created.map(\.create.rowID) == [ids[0], ids[2]])
        #expect(report.refused.map(\.create.rowID) == [ids[1]] && report.refused.first?.reason == "o livro recusou")
        let left = try #require(await r.store.list.first)
        #expect(left.replacement?.oldOrderID.lowercased() == ids[1] && left.replacement?.attemptedOrderIDs == nil)
        // O 429: duas esperas (2 s e 4 s), e a presenca conferida antes de cada reenvio.
        #expect(r.clock.now.timeIntervalSince(start) >= 6)
        #expect(await r.s.events.filter { $0 == "create:\(ids[2])" }.count == 3)
        // Correcao G: cada conferencia le duas vezes, 15 s uma da outra, 60 s depois do envio.
        #expect(await r.s.presenceAsked.count == 4)
        #expect(r.clock.now.timeIntervalSince(start) >= 2 * (RenewBatchDriver.presenceAfterAttempt + 15))
    }

    @Test("Sem resposta certa no envio: para ali; as seguintes nao vao; a retomada nao reenvia a que ja esta no livro")
    func uncertainAndResume() async throws {
        let validTo = UInt32(B.whole(5 * 86_400).timeIntervalSince1970)
        let rows = try [0xF1, 0xF2, 0xF3].map { OpenOrderRow.single(B.cowOrder(try T.uid(validTo: validTo, fill: UInt8($0)), remaining: F.amount + BigUInt($0))) }
        let network = try #require(try B.plan(rows, .cow).networks.first)
        let r = try Self.rig()
        guard case .sent = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else { return }
        await r.s.setProved(Self.olds(network))
        let ids = rows.map { $0.lead.id.lowercased() }
        await r.s.setAnswer(ids[1], .uncertain)
        let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: Self.olds(network))
        guard case .sent(let report) = await r.driver.executeCreates(prep) else { Issue.record("nao saiu"); return }
        // Auditoria 2 de 17/12/2026, item 3: as tres sao so da CoW, sem transacao (a autorizacao, se houver, e da primeira):
        // saem no trilho da CoW, ate 4 ao mesmo tempo. A que ja estava saindo quando a incerta respondeu termina; nenhuma COMECA
        // depois da incerta (`RenewBatchSender`, teste `cowLaneStops` da auditoria 2).
        let lane = Set(prep.plans.planned.indices.filter { RenewBatchComposer.evmTransactions(prep.plans.planned[$0].plan).isEmpty })
        if lane.contains(2) {
            // Auditoria 4 de 17/12/2026: no trilho da CoW as outras correm junto com a incerta; cada uma sai so se recebeu a marca
            // de inicio antes de a incerta ser anotada (`SenderState.begin`), e senao fica nao tentada. Qual das duas depende do
            // relogio (com a maquina carregada, a 2 comecava depois e este teste falhava); a garantia e esta particao.
            let created = Set(report.created.map(\.create.rowID)), notTried = Set(report.notTried.map(\.rowID))
            #expect(report.uncertain.map(\.rowID) == [ids[1]])
            #expect(created.isDisjoint(with: notTried) && created.union(notTried) == [ids[0], ids[2]])
        } else {
            #expect(report.created.map(\.create.rowID) == [ids[0]])
            #expect(report.uncertain.map(\.rowID) == [ids[1]] && report.notTried.map(\.rowID) == [ids[2]])
        }
        // As tentativas das tres ficaram gravadas ANTES do primeiro envio; a incerta (enviada) fica com os ids dela.
        let list = await r.store.list
        #expect(list.first { $0.replacement?.oldOrderID.lowercased() == ids[1] }?.replacement?.attemptedOrderIDs?.isEmpty == false)

        // A retomada (o app morreu): a incerta esta no livro, nao vai de novo; a outra (se ficou) nao esta, vai.
        await r.s.setExisting(["0xnew-" + ids[1]])
        await r.s.setAnswer(ids[1], .sent)
        let again = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: list.compactMap(\.replacement?.oldOrderID))
        guard case .sent(let second) = await r.driver.executeCreates(again) else { Issue.record("nao saiu"); return }
        #expect(Set(second.created.map(\.create.rowID)) == Set(list.compactMap { $0.replacement?.oldOrderID.lowercased() }))
        #expect(await r.s.events.filter { $0 == "create:\(ids[1])" }.count == 1)
        #expect(await r.store.list.isEmpty)

        // Sem resposta da presenca na retomada: nada sai.
        let quiet = try Self.rig()
        let accepted = LimitReplacements.updatingCoWOffchainCancel(oldOrderID: rows[0].lead.id, acceptedAt: Date(timeIntervalSince1970: 5_000),
                                                                   in: network.records)
        await quiet.store.replace(LimitReplacements.notingAttempt(oldOrderID: rows[0].lead.id, ids: ["0xvelha"], in: accepted))
        await quiet.s.setProved(Self.olds(network))
        await quiet.s.setPresenceUnknown(true)
        let held = try await quiet.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: [rows[0].lead.id])
        #expect(held.combined != nil)
        guard case .sent(let stopped) = await quiet.driver.executeCreates(held) else { Issue.record("nao saiu"); return }
        #expect(stopped.created.isEmpty && stopped.uncertain.count == 1)
        #expect(await quiet.s.events.contains { $0.hasPrefix("create:") } == false)
        #expect(await quiet.s.presenceAsked.first?.contains("0xvelha") == true)
    }

    @Test("A gravacao das tentativas falhou: nenhuma ordem nova sai; o plano vencido volta para a revisao, sem assinar")
    func createPersistAndExpiry() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow], .cow).networks.first)
        let r = try Self.rig()
        guard case .sent = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else { return }
        await r.s.setProved(Self.olds(network))
        let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: Self.olds(network))
        await r.store.setFailing(true)
        guard case .notSaved = await r.driver.executeCreates(prep) else { Issue.record("saiu"); return }
        #expect(await r.s.events.contains { $0.hasPrefix("create:") } == false)
        await r.store.setFailing(false)
        let signs = await r.store.signs
        r.clock.advance(SigningPlan.lifetime + 30)
        guard case .expired = await r.driver.executeCreates(prep) else { Issue.record("assinou vencido"); return }
        #expect(await r.store.signs == signs)
    }

    @Test("FIX 9b: 25 ordens prontas numa rede saem numa confirmacao so (antes, blocos de 20)")
    func chunks() async throws {
        let validTo = UInt32(B.whole(5 * 86_400).timeIntervalSince1970)
        let rows = try (0..<25).map { OpenOrderRow.single(B.cowOrder(try T.uid(validTo: validTo, fill: UInt8(0x40 + $0)), remaining: F.amount + BigUInt($0))) }
        let network = try #require(try B.plan(rows, .cow).networks.first)
        let r = try Self.rig()
        guard case .sent = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else { return }
        await r.s.setProved(Self.olds(network))
        let first = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: Self.olds(network))
        #expect(first.plans.planned.count == 25 && first.remaining.isEmpty)
        #expect(first.combined?.transactions.count == 25)
        #expect(RenewBatchDriver.chunkSize >= 100)
    }

    // MARK: As correcoes de 14/12/2026 (a suite de modelo, `RenewBatchModelTests`)

    @Test("Correcao A: a CoW do par so sai com a 1inch confirmada; pendente, fica de fora; Cancelar na CoW le o recibo de novo")
    func pairGatedOnOneInch() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow, rows.pair], .both).networks.first)
        let pairUID = rows.pair.lead.id.lowercased(), cowUID = rows.cow.lead.id.lowercased()
        let r = try Self.rig()
        await r.s.setReceipt(.pending)
        guard case .sent(let report) = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else {
            Issue.record("nao saiu"); return
        }
        // A linha so da CoW saiu; a do par ficou (a 1inch dele sem recibo confirmado), sem hora de envio.
        #expect(report.cowNotSent == [pairUID] && report.dropped.isEmpty && report.oneInchPending.count == 1)
        #expect(await r.s.events.filter { $0.hasPrefix("cow") } == ["cow:1"])
        let pairRecord = await r.store.list.first { $0.replacement?.oldOrderID.lowercased() == pairUID }?.replacement
        #expect(pairRecord?.cowCancelSentAt == nil && pairRecord?.cowCancelOffchainAt == nil)
        // "Cancelar na CoW" com a 1inch pendente: recusa com o motivo, nada montado.
        await #expect(throws: SendEngineError.message(RenewBatchDriver.pairWaitsOneInch)) {
            _ = try await r.driver.prepareCoWCancel(chainID: Chain.base.id, uids: [pairUID])
        }
        // A espera nem oferece a CoW do par enquanto a 1inch nao confirma, mesmo com a API mostrando aberta.
        await r.s.setCowState(pairUID, .open)
        let waiting = await r.driver.poll(chainID: Chain.base.id)
        #expect(waiting.cowStillOpen.isEmpty && waiting.waiting.contains(rows.pair.lead.id))
        #expect(await r.store.list.first { $0.replacement?.oldOrderID.lowercased() == pairUID }?.replacement?.cowOpenSeenAt == nil)
        // Confirmada: a espera oferece, e a segunda confirmacao sai. (Os mesmos registros num relogio novo: o recibo pendente
        // andou 5 min no relogio do teste, e o plano falso nasce com a hora de verdade.)
        let c = try Self.rig()
        await c.store.replace(await r.store.list)
        await c.s.setCowState(pairUID, .open)
        #expect(await c.driver.poll(chainID: Chain.base.id).cowStillOpen == [rows.pair.lead.id])
        let resend = try #require(try await c.driver.prepareCoWCancel(chainID: Chain.base.id, uids: [pairUID]))
        #expect(resend.refused.isEmpty && resend.cowCount == 1 && resend.savesRecords == false)
        let resent = await c.driver.executeCancel(resend)
        guard case .sent(let second) = resent else { Issue.record("nao saiu: \(resent)"); return }
        #expect(second.cowNotSent.isEmpty && second.dropped.isEmpty)
        #expect(await c.s.events.filter { $0.hasPrefix("cow") } == ["cow:1"])

        // Os registros sem a transacao da 1inch (o app morreu antes de transmitir): so a linha so da CoW entra.
        let fresh = try Self.rig()
        await fresh.store.replace(network.records)
        let mixed = try #require(try await fresh.driver.prepareCoWCancel(chainID: Chain.base.id, uids: [cowUID, pairUID]))
        #expect(mixed.refused == [pairUID: RenewBatchDriver.pairWaitsOneInch] && mixed.cowCount == 1)
        #expect(mixed.parts.flatMap(\.orders).map { $0.id } == [cowUID])
    }

    @Test("Correcao A: a 1inch do par falhou depois (a marca sem envio): o registro sai, e o aviso diz que as duas continuam")
    func pairOneInchFailsLater() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.pair], .both).networks.first)
        let r = try Self.rig()
        await r.s.setReceipt(.pending)
        guard case .sent = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else { return }
        await r.s.setReceipt(.failed(reason: "revert"))
        let status = await r.driver.poll(chainID: Chain.base.id)
        #expect(status.gone[rows.pair.lead.id] == RenewBatchDriver.pairCancelFailed)
        #expect(await r.store.list.isEmpty)
        #expect(await r.s.events.contains { $0.hasPrefix("cow") } == false)
    }

    @Test("Correcao B: a transmissao da 1inch sem resposta certa para o lote; o bloco seguinte nao sai e as linhas dele saem com o aviso")
    func uncertainOneInchStops() async throws {
        let expires = B.whole(5 * 86_400)
        let rows = try (0..<63).map { OpenOrderRow.single(try B.oneInchOrder(B.hash(UInt8(0x20 + $0)), slot: UInt64(100 + $0), expires: expires)) }
        let network = try #require(try B.plan(rows, .oneInch).networks.first)
        #expect(network.oneInchCancels.map(\.count) == [62, 1])
        let r = try Self.rig()
        await r.s.set { await $0.setBroadcasts(["uncertain"]) }
        guard case .sent(let report) = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else {
            Issue.record("nao saiu"); return
        }
        #expect(await r.s.events.filter { $0.hasPrefix("1inch") } == ["1inch:62"])
        let last = network.oneInchCancels[1][0].id.lowercased()
        #expect(report.dropped == [last: RenewBatchDriver.cancelNotSent])
        #expect(report.oneInchPending.count == 1)
        // As 62 do bloco incerto ficam (a prova decide), com a transacao gravada.
        let list = await r.store.list
        #expect(list.count == 62 && list.allSatisfy { $0.replacement?.oneInchCancelTx != nil })

        // O par no bloco incerto: a CoW dele nao sai sem o recibo confirmado.
        let pairRows = try B.rows()
        let pair = try #require(try B.plan([pairRows.pair], .both).networks.first)
        let p = try Self.rig()
        await p.s.set { await $0.setBroadcasts(["uncertain"]) }
        await p.s.setReceipt(nil)
        guard case .sent(let pairReport) = await p.driver.executeCancel(try #require(try await p.driver.prepareCancel(pair))) else { return }
        #expect(pairReport.cowNotSent == [pairRows.pair.lead.id.lowercased()] && pairReport.dropped.isEmpty)
        #expect(await p.s.events.contains { $0.hasPrefix("cow") } == false)
    }

    @Test("Correcao C: o par com a 1inch cancelada e a CoW que recusa com a API aberta vira a gemea na 1inch; cancelada na API, vale como aceita")
    func pairCoWRefusedConverts() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.pair], .both).networks.first)
        let pairUID = rows.pair.lead.id.lowercased(), hash = B.hash(0x12)
        let r = try Self.rig()
        await r.s.setCowAnswer("refused")
        await r.s.setCowState(pairUID, .open)
        guard case .sent(let report) = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else {
            Issue.record("nao saiu"); return
        }
        #expect(report.converted == [pairUID: hash] && report.dropped.isEmpty)
        let record = try #require(await r.store.list.first)
        #expect(record.orderID == LimitRenewal.replacementPrefix + hash && record.venue == .oneInch)
        let twin = try #require(record.replacement)
        #expect(twin.oldVenue == .oneInch && twin.oldOrderID == hash && twin.twinOf == rows.pair.lead.id)
        #expect(twin.cowOffchainBatch == nil && twin.cowCancelSentAt == nil && twin.oneInchCancelTx?.hasPrefix("0xtx-") == true)
        // A ordem nova: so a 1inch, gemea da CoW que fica (o prazo dela), e a recusa diz que a 1inch nao foi recriada.
        let fake = FakeNetwork(s: r.s, account: try B.account)
        guard case .success(let create) = RenewBatchDriver.create(from: record, network: fake) else { Issue.record("nao montou"); return }
        #expect(create.twinOf == .cow(uid: rows.pair.lead.id) && create.replacesOneInch == hash && create.replacesCoW == nil)
        #expect(create.venue == .oneInch && create.validFor == nil)
        await r.s.setProved([hash])
        await r.s.setAnswer(hash, .refused)
        let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: [hash])
        guard case .sent(let created) = await r.driver.executeCreates(prep) else { Issue.record("nao saiu"); return }
        #expect(created.refused.first?.reason.hasPrefix(RenewBatchDriver.oneInchTwinNotCreated) == true)

        // Recusada, mas a API mostra cancelada (o envio anterior pegou): vale como aceita, com a hora da rede.
        let c = try Self.rig()
        await c.s.setCowAnswer("refused")
        await c.s.setCowState(pairUID, .cancelled)
        await c.s.setChainTime(c.clock.now.addingTimeInterval(30))
        guard case .sent(let accepted) = await c.driver.executeCancel(try #require(try await c.driver.prepareCancel(network))) else { return }
        #expect(accepted.dropped.isEmpty && accepted.converted.isEmpty)
        #expect(await c.store.list.first?.replacement?.cowCancelOffchainAt == c.clock.now.addingTimeInterval(30))

        // Recusada e a API calada: a marca fica (nada de aviso), e a espera decide.
        let q = try Self.rig()
        await q.s.setCowAnswer("refused")
        guard case .sent(let quiet) = await q.driver.executeCancel(try #require(try await q.driver.prepareCancel(network))) else { return }
        #expect(quiet.dropped.isEmpty && quiet.converted.isEmpty && quiet.cowUncertain == [pairUID])
        #expect(await q.store.list.first?.replacement?.cowOffchainBatch == true)
    }

    @Test("Correcao C: o par com a CoW aberta passada a folga (duas leituras) vira a gemea na 1inch na espera")
    func pairStillOpenConverts() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.pair], .both).networks.first)
        let pairUID = rows.pair.lead.id.lowercased()
        let r = try Self.rig()
        await r.s.setCowAnswer("uncertain")
        guard case .sent = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else { return }
        await r.s.setCowState(pairUID, .open)
        #expect(await r.driver.poll(chainID: Chain.base.id).cowStillOpen == [rows.pair.lead.id])
        r.clock.advance(RenewBatchDriver.offchainMarkerGrace + 1)
        let status = await r.driver.poll(chainID: Chain.base.id)
        #expect(status.converted == [rows.pair.lead.id: B.hash(0x12)] && status.waiting == [B.hash(0x12)] && status.gone.isEmpty)
        #expect(await r.store.list.first?.replacement?.twinOf == rows.pair.lead.id)
    }

    @Test("Correcao C: o ajudante da conversao muda a chave junto e so converte o par sem nada da CoW cancelado")
    func convertingHelper() throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.pair], .both).networks.first)
        let hash = B.hash(0x12)
        let reference = OneInchCancelReference(orderHash: Hex.decode(hash)!, transaction: "0xtx-1", base: nil)
        let saved = LimitReplacements.updatingOneInchCancel(oldOrderID: rows.pair.lead.id, reference: reference, in: network.records)
        let converted = try #require(LimitReplacements.convertingToOneInchTwin(cowOrderID: rows.pair.lead.id, in: saved))
        #expect(converted.count == 1 && converted[0].orderID == LimitRenewal.replacementPrefix + hash)
        #expect(converted[0].replacement?.oneInchSlot == 12 && converted[0].replacement?.oneInchCancelTx == "0xtx-1")
        #expect(converted[0].replacement?.savedAt == saved[0].replacement?.savedAt)
        // Sem a transacao da 1inch, com a hora do aceite da CoW, ou de uma linha so da CoW: nada muda.
        #expect(LimitReplacements.convertingToOneInchTwin(cowOrderID: rows.pair.lead.id, in: network.records) == nil)
        let stamped = LimitReplacements.updatingCoWOffchainCancel(oldOrderID: rows.pair.lead.id, acceptedAt: Date(), in: saved)
        #expect(LimitReplacements.convertingToOneInchTwin(cowOrderID: rows.pair.lead.id, in: stamped) == nil)
        let single = try #require(try B.plan([rows.cow], .cow).networks.first)
        #expect(LimitReplacements.convertingToOneInchTwin(cowOrderID: rows.cow.lead.id, in: single.records) == nil)
    }

    @Test("Correcao D: a folga conta do envio, nunca do plano; passada, so sai com duas leituras abertas")
    func graceFromSend() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow], .cow).networks.first)
        let uid = rows.cow.lead.id
        let r = try Self.rig()
        // 11 min na revisao: o plano e de antes, o envio e de agora.
        r.clock.advance(660)
        await r.s.setCowAnswer("uncertain")
        guard case .sent = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else { return }
        #expect(await r.store.list.first?.replacement?.cowCancelSentAt == r.clock.now)
        await r.s.setCowState(uid, .open)
        let first = await r.driver.poll(chainID: Chain.base.id)
        #expect(first.cowStillOpen == [uid] && first.gone.isEmpty)
        // Passada a folga: aberta na primeira leitura, cancelada na segunda (a API atrasada): fica, com a hora da rede.
        r.clock.advance(RenewBatchDriver.offchainMarkerGrace + 1)
        await r.s.setCowStates(uid, [.open, .cancelled])
        await r.s.setChainTime(r.clock.now)
        let second = await r.driver.poll(chainID: Chain.base.id)
        #expect(second.gone.isEmpty)
        #expect(await r.store.list.first?.replacement?.cowCancelOffchainAt != nil)
    }

    @Test("Correcoes E e F: a marca so anota com a hora da rede; sem resposta espera ate as 24 h de vida do registro (depois de 3 h tambem), e entao sai com o aviso de conferir a lista")
    func markerRules() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow], .cow).networks.first)
        let replacement = try #require(network.records.first?.replacement)
        let now = replacement.savedAt.addingTimeInterval(60)
        typealias M = RenewOffchainMarker
        #expect(M.resolve(replacement, state: .cancelled, chainTime: nil, now: now) == .wait)
        // Pentest de 15/12/2026, I5: o aparelho 15 minutos adiantado (mais que `deviceAheadCap`) nao vira a marca: a hora
        // da rede mais 2 minutos.
        #expect(M.resolve(replacement, state: .cancelled, chainTime: now.addingTimeInterval(-900), now: now) == .stamp(now.addingTimeInterval(-780)))
        #expect(M.resolve(replacement, state: .cancelled, chainTime: now.addingTimeInterval(-200), now: now) == .stamp(now))
        #expect(M.resolve(replacement, state: .cancelled, chainTime: now.addingTimeInterval(40), now: now) == .stamp(now.addingTimeInterval(40)))
        #expect(M.resolve(replacement, state: .open, chainTime: nil, now: now) == .noteOpen)
        // Build 27 (17/12/2026): passadas 3 h sem resposta, a marca ainda espera; so as 24 h de vida do registro a tiram.
        let afterThreeHours = replacement.savedAt.addingTimeInterval(3 * 3_600 + 1)
        #expect(M.resolve(replacement, state: nil, chainTime: nil, now: afterThreeHours) == .wait)
        #expect(M.resolve(replacement, state: .cancelled, chainTime: nil, now: afterThreeHours) == .wait)
        let late = replacement.savedAt.addingTimeInterval(CancellationWait.replacementReadyLifetime + 1)
        #expect(M.resolve(replacement, state: nil, chainTime: nil, now: late) == .drop(RenewBatchDriver.markerUnproven))
        #expect(M.resolve(replacement, state: .cancelled, chainTime: nil, now: late) == .drop(RenewBatchDriver.markerUnproven))
        #expect(M.resolve(replacement, state: nil, chainTime: nil, now: now) == .wait)

        // Pela espera: a API calada passadas 3 h, o registro fica; passadas as 24 h, sai com o aviso.
        let r = try Self.rig()
        await r.store.replace(network.records)
        r.clock.advance(3 * 3_600 + 1)
        let waited = await r.driver.poll(chainID: Chain.base.id)
        let stillThere = await r.store.list
        #expect(waited.gone.isEmpty && stillThere.count == network.records.count)
        r.clock.advance(CancellationWait.replacementReadyLifetime)
        let status = await r.driver.poll(chainID: Chain.base.id)
        let emptied = await r.store.list
        #expect(status.gone[rows.cow.lead.id] == RenewBatchDriver.markerUnproven && emptied.isEmpty)

        // Aceito sem a hora da rede: nada anotado, so a hora do envio.
        let n = try Self.rig()
        await n.s.setCowAnswer("noTime")
        guard case .sent(let report) = await n.driver.executeCancel(try #require(try await n.driver.prepareCancel(network))) else { return }
        #expect(report.cowUncertain.isEmpty && report.dropped.isEmpty)
        let kept = try #require(await n.store.list.first?.replacement)
        #expect(kept.cowCancelOffchainAt == nil && kept.cowCancelSentAt != nil)
    }

    @Test("H6: tres ja tentadas: uma espera de 60 s e uma de 15 s para todas, as presencas lidas antes do envio; a que existe nao vai")
    func presenceBatched() async throws {
        let validTo = UInt32(B.whole(5 * 86_400).timeIntervalSince1970)
        let rows = try [0xD1, 0xD2, 0xD3].map { OpenOrderRow.single(B.cowOrder(try T.uid(validTo: validTo, fill: UInt8($0)), remaining: F.amount + BigUInt($0))) }
        let network = try #require(try B.plan(rows, .cow).networks.first)
        let r = try Self.rig()
        var list = network.records
        for (index, row) in rows.enumerated() {
            list = LimitReplacements.updatingCoWOffchainCancel(oldOrderID: row.lead.id, acceptedAt: Date(timeIntervalSince1970: 5_000), in: list)
            list = LimitReplacements.notingAttempt(oldOrderID: row.lead.id, ids: ["0xvelha\(index)"], in: list, at: r.clock.now)
        }
        await r.store.replace(list)
        await r.s.setProved(Self.olds(network))
        // A do meio ja esta no livro; as outras duas, ausentes nas duas leituras.
        await r.s.setExisting(["0xvelha1"])
        let start = r.clock.now
        let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: Self.olds(network))
        guard case .sent(let report) = await r.driver.executeCreates(prep) else { Issue.record("nao saiu"); return }
        #expect(report.created.count == 3 && report.uncertain.isEmpty)
        let ids = rows.map { $0.lead.id.lowercased() }
        let creates = await r.s.events.filter { $0.hasPrefix("create:") }
        #expect(creates.count == 2 && !creates.contains("create:\(ids[1])"))
        // Uma espera de 60 s e uma de 15 s para as tres (antes: 75 s cada, uma atras da outra), mais o espacamento do envio.
        let took = r.clock.now.timeIntervalSince(start)
        #expect(took >= RenewBatchDriver.presenceAfterAttempt + 15 && took < 2 * (RenewBatchDriver.presenceAfterAttempt + 15))
        // Primeira leitura das tres, segunda so das duas ausentes, e a confirmacao um a um dos dois ids da que existe (a tentada
        // antes e o UID desta montagem).
        #expect(await r.s.presenceAsked.count == 3 + 2 + 2)
    }

    @Test("Correcao G: o reenvio de uma ja tentada espera 60 s e le a presenca duas vezes; existe em qualquer uma, conta como enviada")
    func presenceTwice() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow], .cow).networks.first)
        let old = rows.cow.lead.id
        func setup(_ presence: [OrderPresence], existing: [String] = []) async throws -> (Rig, RenewCreateReport, TimeInterval) {
            let r = try Self.rig()
            let accepted = LimitReplacements.updatingCoWOffchainCancel(oldOrderID: old, acceptedAt: Date(timeIntervalSince1970: 5_000), in: network.records)
            await r.store.replace(LimitReplacements.notingAttempt(oldOrderID: old, ids: ["0xvelha"], in: accepted, at: r.clock.now))
            await r.s.setProved([old])
            await r.s.set { await $0.setPresence(presence) }
            await r.s.setExisting(existing)
            let start = r.clock.now
            let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: [old])
            guard case .sent(let report) = await r.driver.executeCreates(prep) else { throw CancellationError() }
            return (r, report, r.clock.now.timeIntervalSince(start))
        }
        // A listagem atrasada: ausente na primeira, presente na segunda. Conta como enviada, nada sai. Pentest de 15/12/2026,
        // A13b: os ids devolvidos sao so os que existem, lidos um a um (a tentada antes, aqui), nunca o UID novo que nao saiu.
        let (lagged, laggedReport, laggedTime) = try await setup([.absent, .exists], existing: ["0xvelha"])
        #expect(laggedReport.created.count == 1 && laggedReport.uncertain.isEmpty)
        #expect(laggedReport.created.first?.ids == ["0xvelha"])
        #expect(await lagged.s.events.contains { $0.hasPrefix("create:") } == false)
        #expect(laggedTime >= RenewBatchDriver.presenceAfterAttempt + 15)
        // Ausente nas duas: vai de novo.
        let (absent, absentReport, _) = try await setup([.absent, .absent])
        #expect(absentReport.created.count == 1)
        #expect(await absent.s.events.filter { $0.hasPrefix("create:") }.count == 1)
        // Sem resposta numa delas: incerta, nada sai.
        let (unknown, unknownReport, _) = try await setup([.absent, .unknown])
        #expect(unknownReport.created.isEmpty && unknownReport.uncertain.count == 1)
        #expect(await unknown.s.events.contains { $0.hasPrefix("create:") } == false)
        #expect(await unknown.store.list.first?.replacement?.attemptedAt != nil)
        // A13b: a lista diz "existe" para o conjunto, mas nenhum id existe sozinho: incerta, nada sai e nada conta como criado.
        let (ghost, ghostReport, _) = try await setup([.exists])
        #expect(ghostReport.created.isEmpty && ghostReport.uncertain.count == 1)
        #expect(await ghost.s.events.contains { $0.hasPrefix("create:") } == false)
    }

    @Test("Correcao G: a ordem de outra troca (o mesmo id) nunca conta como a desta; a nova igual a ela nao sai")
    func otherRowsOrderNeverCounts() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow], .cow).networks.first)
        let old = rows.cow.lead.id, mine = "0xnew-" + old.lowercased()
        let r = try Self.rig()
        var records = LimitReplacements.updatingCoWOffchainCancel(oldOrderID: old, acceptedAt: Date(timeIntervalSince1970: 5_000), in: network.records)
        records = LimitReplacements.notingAttempt(oldOrderID: old, ids: ["0xvelha"], in: records, at: r.clock.now)
        // Outra linha igual ja criou a ordem com o id que esta montaria (o mesmo prazo, o mesmo UID).
        records[0].replacement?.foreignOrderIDs = [mine]
        await r.store.replace(records)
        await r.s.setProved([old])
        await r.s.setExisting([mine])
        let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: [old])
        guard case .sent(let report) = await r.driver.executeCreates(prep) else { Issue.record("nao saiu"); return }
        #expect(report.created.isEmpty && report.refused.first?.reason == RenewBatchDriver.duplicateNotSent)
        #expect(await r.s.events.contains { $0.hasPrefix("create:") } == false)
        #expect(await r.s.presenceAsked.allSatisfy { !$0.contains(mine) })
        // O registro fica para a pergunta de sempre, sem o id recusado entre os tentados.
        let left = try #require(await r.store.list.first?.replacement)
        #expect(left.attemptedOrderIDs == ["0xvelha"])
    }

    @Test("Correcao H: a gemea sem antiga so volta para a montagem quando nada dela saiu")
    func extrasOnlyWhenNothingSent() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow], .oneInch).networks.first)
        let extras = Self.extras(network)
        #expect(extras.count == 1)
        let r = try Self.rig()
        let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: [], extras: extras)
        #expect(prep.plans.planned.count == 1)
        #expect(RenewBatchDriver.extrasToRetry(prep, after: .expired).map(\.rowID) == extras.map(\.rowID))
        #expect(RenewBatchDriver.extrasToRetry(prep, after: .notSigned(nil)).map(\.rowID) == extras.map(\.rowID))
        var report = RenewCreateReport()
        report.uncertain = extras
        #expect(RenewBatchDriver.extrasToRetry(prep, after: .sent(report)).isEmpty)
        #expect(RenewBatchDriver.extraNotice(extras[0], uncertain: true) == RenewBatchDriver.extraNotResent)
        #expect(RenewBatchDriver.extraNotice(extras[0], uncertain: false) == RenewBatchDriver.extraNotSent)
    }

    // MARK: Os itens da revisao do motor

    @Test("Revisao 1: a hora do aceite do fora da cadeia e a da rede quando o relogio do aparelho esta 10 minutos atras")
    func acceptedAtChainTime() async throws {
        let rig = try await T.rig()
        let account = try B.account
        let behind = rig.now.addingTimeInterval(-600)
        let engine = T.clocked(rig.engine, behind)
        await rig.state.setBlockTime(UInt64(rig.now.timeIntervalSince1970))
        let uids = try [0xB1, 0xB2].map { Hex.encode(try T.uid(validTo: UInt32(B.whole(5 * 86_400).timeIntervalSince1970), fill: UInt8($0)), prefix: true) }
        let plan = try await engine.planCoWOffchainCancellation(walletID: B.wallet, account: account, uids: uids)
        let outcome = await engine.submitCoWOffchainCancellation(try EVMTestAccounts.sign(plan), plan: plan)
        guard case .accepted(let references) = outcome else { Issue.record("\(outcome)"); return }
        #expect(references.map(\.uidText) == uids.map { $0.lowercased() })
        #expect(references.allSatisfy { $0.offchainAcceptedAt == rig.now })
        // O relogio na frente da rede: vale o relogio (a maior das duas).
        let ahead = T.clocked(rig.engine, rig.now.addingTimeInterval(120))
        let again = try await ahead.planCoWOffchainCancellation(walletID: B.wallet, account: account, uids: uids)
        guard case .accepted(let later) = await ahead.submitCoWOffchainCancellation(try EVMTestAccounts.sign(again), plan: again) else { return }
        #expect(later.allSatisfy { $0.offchainAcceptedAt == rig.now.addingTimeInterval(120) })
        // A mesma assinatura pelo submit de sempre devolve as referencias separadas de `cowCancels`.
        let submission = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {})
        #expect(submission.cowCancels.isEmpty && submission.cowOffchainCancels.count == 2)
        #expect(submission.cowOffchainCancels.allSatisfy { $0.offchainAcceptedAt == rig.now })
        // Correcao E: o relogio 10 min atras e a rede sem hora: nenhuma hora do aceite (nem o relogio, nem o relogio com folga).
        await rig.state.setBlockTimeFails(true)
        let third = try await engine.planCoWOffchainCancellation(walletID: B.wallet, account: account, uids: uids)
        let silent = await engine.submitCoWOffchainCancellation(try EVMTestAccounts.sign(third), plan: third)
        #expect(silent == .acceptedWithoutTime(uids.map { $0.lowercased() }))
        let quiet = try await engine.submit(try EVMTestAccounts.sign(third), plan: third, beforeOneInch: {})
        #expect(quiet.cowCancels.isEmpty && quiet.cowOffchainCancels.isEmpty)
        await rig.state.setBlockTimeFails(false)
        // A assinatura que nao confere: recusa certa, nada enviado.
        let wrong = [SignedTransaction(chainID: "base", raw: [UInt8](repeating: 1, count: 65), encoded: "", id: "x")]
        guard case .refused = await engine.submitCoWOffchainCancellation(wrong, plan: plan) else { Issue.record("aceitou"); return }
    }

    @Test("G2: o 429 da 1inch e a mesma recusa (mesmo texto) com a marca de pressa; o 400 nao tem a marca")
    func rateLimitMark() async throws {
        for (status, marked) in [(429, true), (400, false)] {
            let oneInch = FakeOneInch()
            await oneInch.failSubmit(OneInchClientError.rejected(status))
            let engine = E.engine(oneInch: oneInch, transport: try H.baseTransport())
            let plan = try await engine.planLimitOrder(try E.request(.oneInch))
            var refusal: TradeRefusedForSure?
            do { _ = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan) } catch let error as TradeRefusedForSure { refusal = error }
            #expect(refusal?.rateLimited == marked)
            #expect(refusal?.reason == EVMTradeEngine.oneInchRefusal(code: nil))
        }
    }

    @Test("Revisao 3: 4 recusas individuais num lote de 10; as outras 6 sao montadas, com a soma sem as recusadas")
    func fourRefusedOfTen() async throws {
        let r = try await T.rig(balance: F.amount * 10)
        let validTo = UInt32(B.whole(5 * 86_400).timeIntervalSince1970)
        var rows: [OpenOrderRow] = []
        var cancels: [String: CoWCancelReference] = [:]
        var uids: [[UInt8]] = []
        for index in 0..<10 {
            let uid = try T.uid(validTo: validTo, fill: UInt8(0x60 + index))
            uids.append(uid)
            rows.append(.single(B.cowOrder(uid)))
            cancels[Hex.encode(uid, prefix: true).lowercased()] = CoWCancelReference(offchainUID: uid, acceptedAt: Date(timeIntervalSince1970: 1_000))
        }
        // As tres primeiras (cada uma a "primeira" do token numa volta) e uma do meio executaram antes do cancelamento.
        var statuses: [[UInt8]: CoWOrderStatus] = [:]
        for (index, uid) in uids.enumerated() {
            statuses[uid] = try T.status(uid: uid, status: .cancelled, invalidated: true, executedSell: [0, 1, 2, 5].contains(index) ? 1 : 0)
        }
        await r.cow.setStatuses(statuses)
        let network = try #require(try B.plan(rows, .cow).networks.first)
        let result = await RenewBatchComposer.planCreates(network, engine: r.engine, walletID: B.wallet, cowCancels: cancels, oneInchCancels: [:],
                                                          nonceQueue: nil, oneInchRecords: [])
        #expect(Set(result.refused.map(\.create.rowID)) == Set([0, 1, 2, 5].map { rows[$0].id }), "\(result.refused.map(\.reason))")
        #expect(result.planned.count == 6)
        let approve = try #require(RenewBatchComposer.evmTransactions(result.planned[0].plan).first)
        #expect(BigUInt(bigEndian: Array(approve.data.suffix(32))) == F.amount * 6)
        #expect(!result.refused.contains { $0.reason == RenewBatchComposer.tooManyRounds })
    }

    @Test("A confirmacao dos cancelamentos junta so cancelamentos da mesma carteira e rede")
    func cancellationBatchComposer() throws {
        let one = FakeNetwork.plan(.cancelOrder), two = FakeNetwork.plan(.cancelOrder)
        let joined = try SigningPlan.cancellationBatch([one, two])
        #expect(joined.review.kind == .cancelOrder && joined.transactions.count == 2)
        #expect(throws: SigningPlan.CompositionError.partsDoNotMatch) { try SigningPlan.cancellationBatch([one, FakeNetwork.plan(.limitOrder)]) }
        #expect(throws: SigningPlan.CompositionError.partsDoNotMatch) { try SigningPlan.cancellationBatch([]) }
    }

    // MARK: Pentest de 15/12/2026

    @Test("A1: outra tela leva a troca enquanto o condutor espera o 429; o condutor confere o registro antes de cada envio e nao manda de novo")
    func secondRunnerInterleaves() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow], .cow).networks.first)
        let old = rows.cow.lead.id.lowercased()
        let onSleep = OnSleep()
        let r = try Self.rig(onSleep: onSleep)
        guard case .sent = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else { Issue.record("cancelamento"); return }
        await r.s.setProved([old])
        await r.s.setAnswer(old, .rateLimited(times: 1))
        // A segunda tela (outro condutor, a mesma lista gravada) roda inteira durante a primeira espera do primeiro.
        let second = try Self.driver(r.s, r.store, r.clock)
        let secondReport = SecondReport()
        await onSleep.set {
            guard let prep = try? await second.prepareCreates(chainID: Chain.base.id, oldOrderIDs: [old]) else { return }
            if case .sent(let report) = await second.executeCreates(prep) { await secondReport.set(report) }
        }
        let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: [old])
        guard case .sent(let first) = await r.driver.executeCreates(prep) else { Issue.record("criacao"); return }
        let other = try #require(await secondReport.value)
        // Uma ordem nova so: a segunda tela a criou; o primeiro condutor diz que outra tela cuidou dela, sem enviar.
        #expect(other.created.map(\.create.rowID) == [old])
        #expect(first.created.isEmpty && first.handled.map(\.create.rowID) == [old])
        #expect(first.handled.first?.reason == RenewBatchDriver.handledGone)
        let posted = await r.s.events.filter { $0 == "create:\(old)" }.count
        #expect(posted == 2)   // o 429 do primeiro e o envio da segunda tela
        #expect(await r.store.created == [old])
        #expect(await r.store.list.isEmpty)
    }

    actor SecondReport {
        var value: RenewCreateReport?
        func set(_ report: RenewCreateReport) { value = report }
    }

    @Test("A1: o registro anotado por outra tela (sem o token desta rodada) no meio: o condutor nao envia")
    func otherScreenNotedAttempt() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow], .cow).networks.first)
        let old = rows.cow.lead.id.lowercased()
        let onSleep = OnSleep()
        let r = try Self.rig(onSleep: onSleep)
        guard case .sent = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else { return }
        await r.s.setProved([old])
        await r.s.setAnswer(old, .rateLimited(times: 1))
        // A tela de uma ordem so anota a tentativa dela (sem token) durante a espera do 429.
        let store = r.store, clock = r.clock
        await onSleep.set {
            let list = await store.list
            await store.replace(LimitReplacements.notingAttempt(oldOrderID: old, ids: ["0xoutra"], in: list, at: clock.now))
        }
        let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: [old])
        guard case .sent(let report) = await r.driver.executeCreates(prep) else { Issue.record("criacao"); return }
        #expect(report.created.isEmpty && report.handled.first?.reason == RenewBatchDriver.handledOther)
        #expect(await r.s.events.filter { $0 == "create:\(old)" }.count == 1)
        // O registro fica com a tentativa da outra tela (a dona dela agora), sem nada desta rodada limpar por cima.
        let kept = try #require(await r.store.list.first?.replacement)
        #expect(kept.attemptedOrderIDs?.contains("0xoutra") == true && kept.attemptedBy == nil)
    }

    @Test("A2c: um registro com a mesma chave ja gravado (outra troca da mesma antiga): nada e gravado por cima, nada e cancelado")
    func recordConflictRefused() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow, rows.oneInch], .both).networks.first)
        let r = try Self.rig()
        let earlier = try #require(network.records.first { $0.replacement?.oldOrderID.lowercased() == rows.cow.lead.id.lowercased() })
        var mine = earlier
        mine.replacement?.renewLimit = true
        await r.store.replace([mine])
        let prep = try #require(try await r.driver.prepareCancel(network))
        #expect(await r.driver.executeCancel(prep) == .notSaved(RenewBatchDriver.recordConflict))
        #expect(await r.store.list == [mine])
        #expect(await r.s.events.allSatisfy { !$0.hasPrefix("cow:") && !$0.hasPrefix("1inch:") })
        #expect(await r.store.nonces == 0)
    }

    @Test("A6, build 27 e L4 (17/12/2026): sem a base da 1inch, so as linhas daquele bloco saem na montagem, com o motivo; a CoW segue; so 1inch: a rede para")
    func unknownBaseRefused() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.oneInch, rows.cow, rows.pair], .both).networks.first)
        let r = try Self.rig()
        await r.s.setUnknownBase(true)
        let prep = try #require(try await r.driver.prepareCancel(network))
        #expect(await r.s.baseAsks == RenewBatchDriver.baseAttempts)
        // As linhas da 1inch e o par (cuja 1inch esta no bloco sem base) saem; a so da CoW fica, com o registro e a criacao dela.
        #expect(prep.oneInchCount == 0 && prep.cowCount == 1)
        #expect(prep.refused == [rows.oneInch.lead.id.lowercased(): RenewBatchDriver.oneInchBaseUnknown,
                                 rows.pair.lead.id.lowercased(): RenewBatchDriver.oneInchBaseUnknown])
        #expect(prep.network.records.compactMap { $0.replacement?.oldOrderID.lowercased() } == [rows.cow.lead.id.lowercased()])
        #expect(prep.network.creates.count == 1)
        #expect(prep.network.cowCancels.flatMap { $0 }.map { $0.id.lowercased() } == [rows.cow.lead.id.lowercased()])
        // So a 1inch na rede: nada a cancelar, a rede para com o motivo, antes da senha.
        let only = try #require(try B.plan([rows.oneInch], .both).networks.first)
        await #expect(throws: SendEngineError.message(RenewBatchDriver.oneInchBaseUnknown)) {
            _ = try await r.driver.prepareCancel(only)
        }
        let writes = await r.store.writes
        #expect(await r.store.list.isEmpty)
        #expect(writes == 0)
        #expect(await r.s.events.allSatisfy { !$0.hasPrefix("cow:") && !$0.hasPrefix("1inch:") })
    }

    @Test("Build 27: a base que falta na primeira montagem e lida de novo; com ela na segunda, a rede segue")
    func baseRetriedAtPrepare() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.oneInch], .both).networks.first)
        let r = try Self.rig()
        await r.s.setBaseMisses(1)
        let prep = try #require(try await r.driver.prepareCancel(network))
        #expect(await r.s.baseAsks == 2)
        #expect(prep.oneInchCount == 1)
        guard case .sent(let report) = await r.driver.executeCancel(prep) else { Issue.record("cancelamento"); return }
        #expect(report.dropped.isEmpty)
        #expect(await r.s.events.contains("1inch:1"))
    }

    @Test("Build 27: o bloco da 1inch que chega sem base a assinatura sai sozinho, com o motivo; as outras linhas seguem")
    func baselessChunkDoesNotBlockOthers() async throws {
        let rows = try B.rows()
        for lead in [rows.oneInch, rows.pair] {
            let network = try #require(try B.plan([lead, rows.cow], .both).networks.first)
            let r = try Self.rig()
            await r.s.setBaseLostAfterPrepare(true)
            let prep = try #require(try await r.driver.prepareCancel(network))
            guard case .sent(let report) = await r.driver.executeCancel(prep) else { Issue.record("cancelamento"); return }
            let old = lead.lead.id.lowercased()
            #expect(report.dropped == [old: RenewBatchDriver.oneInchBaseUnknown])
            let events = await r.s.events
            #expect(!events.contains { $0.hasPrefix("1inch:") })
            #expect(events.contains("cow:1"))
            // So o registro da linha da CoW foi gravado; nada da linha sem base, nem os nonces dela.
            let saved = await r.store.list.compactMap { $0.replacement?.oldOrderID.lowercased() }
            #expect(saved == [rows.cow.lead.id.lowercased()])
            #expect(await r.store.nonces == 0)
        }
    }

    @Test("A7: a nas duas que chegou so a CoW volta como parcial, com o livro alcancado e o aviso; a que chegou aos dois, inteira")
    func dualPartial() async throws {
        let rows = try B.rows()
        for answer in [CreateAnswer.sent, .sentBoth] {
            let network = try #require(try B.plan([rows.cow], .both).networks.first)
            let r = try Self.rig()
            let old = rows.cow.lead.id.lowercased()
            guard case .sent = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else { return }
            await r.s.setProved([old])
            await r.s.setAnswer(old, answer)
            let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: [old])
            guard case .sent(let report) = await r.driver.executeCreates(prep) else { Issue.record("criacao"); return }
            let created = try #require(report.created.first)
            if case .sentBoth = answer {
                #expect(created.reached == .both && created.partialNote == nil)
            } else {
                #expect(created.reached == .cow && created.partialNote == RenewBatchDriver.dualOneInchMissing)
            }
            // O registro sai nos dois casos (a parte da 1inch nunca e tentada de novo pelo lote), e nada sai em dobro.
            #expect(await r.store.list.isEmpty)
            #expect(await r.s.events.filter { $0 == "create:\(old)" }.count == 1)
        }
    }

    @Test("A9: a CoW recusa a mensagem por um UID ja encerrado; o aberto que nunca saiu volta para nova assinatura, o encerrado sai com o aviso")
    func cowRefusedMixed() async throws {
        let validTo = UInt32(B.whole(5 * 86_400).timeIntervalSince1970)
        let open = OpenOrderRow.single(B.cowOrder(try T.uid(validTo: validTo, fill: 0xA1)))
        let ended = OpenOrderRow.single(B.cowOrder(try T.uid(validTo: validTo, fill: 0xA2), remaining: F.amount + 1))
        let network = try #require(try B.plan([open, ended], .cow).networks.first)
        let r = try Self.rig()
        await r.s.setCowAnswer("refused")
        await r.s.setCowState(open.lead.id, .open)
        await r.s.setCowState(ended.lead.id, .filled)
        guard case .sent(let report) = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else {
            Issue.record("cancelamento"); return
        }
        #expect(report.cowNotSent.map { $0.lowercased() } == [open.lead.id.lowercased()])
        #expect(report.dropped[ended.lead.id.lowercased()] == RenewBatchDriver.oldEnded && report.dropped[open.lead.id.lowercased()] == nil)
        // A mensagem so com o aberto: a recusa agora vale para ele (sai com o aviso de conferir a lista).
        let again = try #require(try await r.driver.prepareCoWCancel(chainID: Chain.base.id, uids: report.cowNotSent))
        guard case .sent(let second) = await r.driver.executeCancel(again) else { Issue.record("segunda"); return }
        #expect(second.dropped[open.lead.id.lowercased()] == RenewBatchDriver.cowRefused)
    }

    @Test("A13d: a marca do envio da CoW so toca os registros desta carteira")
    func cowSentMarkByWallet() throws {
        let rows = try B.rows()
        let records = try #require(try B.plan([rows.cow], .cow).networks.first).records
        let record = try #require(records.first)
        var foreign = LimitRenewal(orderID: record.orderID, walletID: UUID(), chainID: record.chainID, sellAssetID: record.sellAssetID,
                                   buyAssetID: record.buyAssetID, amountIn: record.amountIn, minimumOut: record.minimumOut,
                                   validFor: record.validFor, expiresAt: record.expiresAt, venue: record.venue ?? .cow)
        foreign.replacement = record.replacement
        let at = Date(timeIntervalSince1970: 9_000)
        let marked = LimitReplacements.notingCoWCancelSent(uids: [rows.cow.lead.id], at: at, in: [foreign, record], wallet: B.wallet)
        #expect(marked[0].replacement?.cowCancelSentAt == foreign.replacement?.cowCancelSentAt)
        #expect(marked[1].replacement?.cowCancelSentAt == at)
    }

    // MARK: Pentest de 15/12/2026, segunda rodada (F1, F3, F8)

    /// O cancelamento e a prova de uma rede, e o preparo das ordens novas (os registros prontos e as gemeas sem antiga).
    static func readyToCreate(_ r: Rig, _ network: RenewBatchNetworkPlan) async throws -> RenewCreatePrep {
        if let prep = try await r.driver.prepareCancel(network) {
            guard case .sent = await r.driver.executeCancel(prep) else { Issue.record("cancelamento"); throw CancellationError() }
        }
        await r.s.setProved(olds(network))
        return try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: olds(network), extras: extras(network))
    }

    @Test("F1: os nonces anotados de uma ordem com transacao saem da fila nas duas saidas tardias (outra tela levou, a gemea segurada)")
    func lateExitsReleaseNonces() async throws {
        let rows = try B.rows()
        // (a) Outra tela anota a tentativa dela logo depois de os nonces desta serem anotados: `handledOther`.
        let network = try #require(try B.plan([rows.cow], .cow).networks.first)
        let old = rows.cow.lead.id.lowercased()
        let other = try Self.rig { store, _ in
            await store.replace(LimitReplacements.notingAttempt(oldOrderID: old, ids: ["0xoutra"], in: await store.list, at: Date()))
        }
        await other.s.setApprovals(old, [CoWProtocol.vaultRelayer])
        let prep = try await Self.readyToCreate(other, network)
        guard case .sent(let report) = await other.driver.executeCreates(prep) else { Issue.record("criacao"); return }
        #expect(report.handled.map(\.reason) == [RenewBatchDriver.handledOther])
        let (otherNonces, otherReleased) = (await other.store.nonces, await other.store.released)
        #expect(otherNonces == 1 && otherReleased == 1)
        #expect(await other.s.events.allSatisfy { !$0.hasPrefix("create:") })
        // (b) O registro saiu (a troca terminou em outra tela): `handledGone`, os nonces saem tambem.
        let gone = try Self.rig { store, _ in await store.replace([]) }
        await gone.s.setApprovals(old, [CoWProtocol.vaultRelayer])
        guard case .sent(let goneReport) = await gone.driver.executeCreates(try await Self.readyToCreate(gone, network)) else { return }
        #expect(goneReport.handled.map(\.reason) == [RenewBatchDriver.handledGone])
        let (goneNonces, goneReleased) = (await gone.store.nonces, await gone.store.released)
        #expect(goneNonces == 1 && goneReleased == 1)
        // (c) A gemea sem antiga cuja ordem que fica entrou numa troca de outra tela no meio: `extraHeld`, os nonces saem.
        let twin = try #require(try B.plan([rows.cow], .oneInch).networks.first)
        let holder = try #require(network.records.first)
        let held = try Self.rig { store, _ in await store.replace(await store.list + [holder]) }
        let extra = try #require(Self.extras(twin).first)
        await held.s.setApprovals(extra.rowID, [OneInchProtocol.router])
        guard case .sent(let heldReport) = await held.driver.executeCreates(try await Self.readyToCreate(held, twin)) else { return }
        #expect(heldReport.handled.map(\.reason) == [RenewBatchDriver.extraHeld])
        let (heldNonces, heldReleased) = (await held.store.nonces, await held.store.released)
        #expect(heldNonces == 1 && heldReleased == 1)
        #expect(await held.s.events.allSatisfy { !$0.hasPrefix("create:") })
        // Sem transacao, nada a soltar (a saida e a mesma).
        let plain = try Self.rig { store, _ in await store.replace([]) }
        guard case .sent = await plain.driver.executeCreates(try await Self.readyToCreate(plain, network)) else { return }
        let (plainNonces, plainReleased) = (await plain.store.nonces, await plain.store.released)
        #expect(plainNonces == 0 && plainReleased == 0)
    }

    @Test("F8: a ordem que levava a autorizacao do token nao saiu; a seguinte do mesmo token e spender (sem transacao) tambem nao sai, e fica para depois")
    func skippedApprovalStopsDependents() async throws {
        let rows = try B.rows()
        // A linha so da CoW e a gemea na CoW da ordem so da 1inch: as duas vendem USDC na CoW; a primeira leva a autorizacao.
        let network = try #require(try B.plan([rows.cow, rows.oneInch], .cow).networks.first)
        let carrier = rows.cow.lead.id.lowercased()
        let dependent = try #require(Self.extras(network).first)
        #expect(dependent.venue == .cow && dependent.sell.id == F.usdc.id)
        let r = try Self.rig()
        await r.s.setApprovals(carrier, [CoWProtocol.vaultRelayer])
        await r.s.setAnswer(carrier, .refused)
        let prep = try await Self.readyToCreate(r, network)
        #expect(prep.plans.planned.map(\.create.rowID) == [carrier, dependent.rowID])
        guard case .sent(let report) = await r.driver.executeCreates(prep) else { Issue.record("criacao"); return }
        #expect(report.created.isEmpty)
        #expect(report.refused.map(\.create.rowID) == [carrier, dependent.rowID])
        #expect(report.refused.last?.reason == RenewBatchDriver.nonceGap)
        // A dependente nunca foi ao livro; o registro da recusada fica para a pergunta de sempre.
        #expect(await r.s.events.filter { $0.hasPrefix("create:") } == ["create:\(carrier)"])
        #expect(await r.store.list.contains { $0.replacement?.oldOrderID.lowercased() == carrier })
        // A autorizacao de OUTRO spender (a da 1inch) nao segura uma ordem so da CoW: ela sai.
        let other = try Self.rig()
        await other.s.setApprovals(carrier, [OneInchProtocol.router])
        await other.s.setAnswer(carrier, .refused)
        guard case .sent(let otherReport) = await other.driver.executeCreates(try await Self.readyToCreate(other, network)) else { return }
        #expect(otherReport.created.map(\.create.rowID) == [dependent.rowID])
        // A que levava a autorizacao saiu: a seguinte sai.
        let fine = try Self.rig()
        await fine.s.setApprovals(carrier, [CoWProtocol.vaultRelayer])
        guard case .sent(let fineReport) = await fine.driver.executeCreates(try await Self.readyToCreate(fine, network)) else { return }
        #expect(fineReport.created.map(\.create.rowID) == [carrier, dependent.rowID])
    }

    @Test("L5: a ordem que levava a autorizacao ja estava no livro (pela presenca, depois do 429 ou pela conferencia do registro); a seguinte do mesmo token e spender nao sai")
    func presentCarrierStopsDependents() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.cow, rows.oneInch], .cow).networks.first)
        let carrier = rows.cow.lead.id.lowercased()
        let dependent = try #require(Self.extras(network).first)
        // (a) O caminho de `present:`: depois do 429, a presenca acha a ordem no livro; a autorizacao desta montagem nao sai.
        // (b) O caminho da conferencia do registro (`ownership == .check`): depois do 429, o registro ganha um id tentado que
        // esta rodada nao conhecia (com a marca dela); a presenca antes do reenvio nao acha nada nas duas leituras, e a do
        // registro acha esse id no livro. Nos dois, a ordem conta como enviada sem transmitir a autorizacao.
        for checkPath in [false, true] {
            let onSleep = OnSleep()
            let r = try Self.rig(onSleep: onSleep)
            await r.s.setApprovals(carrier, [CoWProtocol.vaultRelayer])
            await r.s.setAnswer(carrier, .rateLimited(times: 1))
            let prep = try await Self.readyToCreate(r, network)
            #expect(prep.plans.planned.map(\.create.rowID) == [carrier, dependent.rowID])
            let (s, store) = (r.s, r.store)
            await onSleep.set {
                if checkPath {
                    await store.replace(await store.list.map { record in
                        guard record.replacement?.oldOrderID.lowercased() == carrier else { return record }
                        var changed = record
                        let earlier = record.replacement?.attemptedOrderIDs ?? []
                        changed.replacement?.attemptedOrderIDs = earlier + ["0xoutra"]
                        return changed
                    })
                    await s.setPresence([.absent, .absent])
                    await s.setExisting(["0xoutra"])
                } else {
                    await s.setExisting(["0xnew-" + carrier])
                }
            }
            guard case .sent(let report) = await r.driver.executeCreates(prep) else { Issue.record("criacao"); return }
            #expect(report.created.map(\.create.rowID) == [carrier], "\(checkPath)")
            #expect(report.refused.map(\.create.rowID) == [dependent.rowID], "\(checkPath)")
            #expect(report.refused.last?.reason == RenewBatchDriver.nonceGap, "\(checkPath)")
            // So o envio do 429 foi ao livro; a dependente nunca.
            #expect(await r.s.events.filter { $0.hasPrefix("create:") } == ["create:\(carrier)"], "\(checkPath)")
        }
    }

    @Test("F3: o registro de antes da A3 mostra o aviso ANTES de assinar e pede a marca de que as duas podem executar")
    func preA3NoticeBeforeSigning() async throws {
        let rows = try B.rows()
        let network = try #require(try B.plan([rows.pair], .both).networks.first)
        let r = try Self.rig()
        guard case .sent = await r.driver.executeCancel(try #require(try await r.driver.prepareCancel(network))) else { Issue.record("cancelamento"); return }
        let old = rows.pair.lead.id.lowercased()
        // O registro como uma versao de antes da A3 gravava: a gemea na CoW da 1inch do mesmo par.
        await r.store.replace(await r.store.list.map { record in
            guard record.replacement?.oldOrderID.lowercased() == old else { return record }
            var legacy = record
            legacy.venue = .cow
            legacy.replacement?.twinOf = B.hash(0x12)
            return legacy
        })
        await r.s.setProved([old])
        let prep = try await r.driver.prepareCreates(chainID: Chain.base.id, oldOrderIDs: [old])
        let planned = try #require(prep.plans.planned.first)
        #expect(planned.create.venue == .cow && planned.create.twinOf == nil)
        #expect(prep.unpaired == [old])
        // A marca e a mesma da ordem nas duas, com o dobro desta venda; a revisao de uma ordem so tambem a pede.
        let text = RenewBatchDriver.unpairedAcknowledgement(planned.create)
        #expect(prep.acknowledgements == [text])
        let double = TradeText.tokenAmount(planned.create.amountIn * BigUInt(2), decimals: F.usdc.decimals, symbol: F.usdc.symbol)
        #expect(text == DualLimitPlanner.dualAcknowledgementText(double: double))
        // A linha comum (sem a gemea de antes da A3) nao pede nada a mais.
        let plain = try #require(try B.plan([rows.cow], .cow).networks.first)
        let q = try Self.rig()
        let plainPrep = try await Self.readyToCreate(q, plain)
        #expect(plainPrep.unpaired.isEmpty && plainPrep.acknowledgements.isEmpty)
    }
}
