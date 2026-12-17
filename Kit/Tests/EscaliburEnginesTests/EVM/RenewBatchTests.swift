@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// "Renovar todas" em lote na quente (pedido do dono, 14/12/2026): o bug da troca com parte na 1inch, o lote no motor
/// (1inch e nas duas), a prova do cancelamento fora da cadeia da CoW, a gemea com troca, o planejador puro, a montagem com
/// somas por spender e UIDs unicos, o gas do lote, e o envio com a regra de parada.
@Suite("Renovar todas em lote", .oneInchOn)
struct RenewBatchTests {
    typealias F = EVMTradeFixtures
    typealias E = EVMOneInchEngineTests
    typealias T = LimitTwinEngineTests

    static let wallet = T.wallet
    static var account: DerivedAccount { get throws { try T.account } }

    // MARK: Apoio

    static func whole(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + seconds).rounded(.down)) }

    static func cowOrder(_ uid: [UInt8], remaining: BigUInt = F.amount, total: BigUInt? = nil, twin: OpenOrder.TwinMark? = nil,
                         sibling: String? = nil, sources: Int = 2) -> OpenOrder {
        var order = OpenOrder(id: Hex.encode(uid, prefix: true), chain: .base, sellAssetID: F.usdc.id, buyAssetID: E.weth.id,
                              remainingSell: remaining, minimumBuy: E.minimumOut,
                              expiresAt: Date(timeIntervalSince1970: TimeInterval(CoWProtocol.validTo(ofUID: uid)!)), sources: sources,
                              cancellations: [.offchain, .onchain], totalSell: total ?? remaining, venue: .cow, siblingID: sibling)
        order.twin = twin
        return order
    }

    static func oneInchOrder(_ hash: String, slot: UInt64, expires: Date, remaining: BigUInt = F.amount, twin: OpenOrder.TwinMark? = nil,
                             sibling: String? = nil) throws -> OpenOrder {
        var order = OpenOrder(id: hash, chain: .base, sellAssetID: F.usdc.id, buyAssetID: E.weth.id, remainingSell: remaining,
                              minimumBuy: E.minimumOut, expiresAt: expires, sources: 1, cancellations: [.onchain], totalSell: remaining,
                              venue: .oneInch, siblingID: sibling)
        order.twin = twin
        order.oneInchTwinTraits = try OneInchProtocol.makerTraits(expiration: UInt64(expires.timeIntervalSince1970),
                                                                  nonce: OneInchNonces.nonce(slot: slot))
        return order
    }

    static func hash(_ fill: UInt8) -> String { "0x" + String(repeating: String(format: "%02x", fill), count: 32) }

    /// Uma linha so da CoW, uma so da 1inch, e um par, com 5 dias de prazo.
    static func rows() throws -> (cow: OpenOrderRow, oneInch: OpenOrderRow, pair: OpenOrderRow) {
        let expires = Self.whole(5 * 86_400)
        let validTo = UInt32(expires.timeIntervalSince1970)
        let cow = Self.cowOrder(try T.uid(validTo: validTo, fill: 0xC1))
        let one = try Self.oneInchOrder(Self.hash(0x11), slot: 11, expires: expires)
        let pairCoWUID = try T.uid(validTo: validTo, fill: 0xC2)
        let pairHash = Self.hash(0x12)
        let pairCoW = Self.cowOrder(pairCoWUID, twin: .bothOpen, sibling: pairHash)
        let pairOne = try Self.oneInchOrder(pairHash, slot: 12, expires: expires, twin: .bothOpen, sibling: pairCoW.id)
        return (.single(cow), .single(one), .pair(cow: pairCoW, oneInch: pairOne))
    }

    static func plan(_ rows: [OpenOrderRow], _ books: LimitOrderVenue, cold: Bool = false,
                     support: LimitOrderPairSupport? = .open, pending: [LimitRenewal] = []) throws -> RenewBatchPlan {
        let account = try Self.account
        var answers: [String: LimitOrderPairSupport] = [:]
        if let support { for row in rows { answers[row.id] = support } }
        return RenewBatchPlanner.plan(rows: rows, books: books, walletID: Self.wallet, cold: cold, accounts: [Chain.base.id: account],
                                      pairSupport: answers, pending: pending)
    }

    // MARK: 1. O bug da troca com parte na 1inch (a prova nunca saia)

    @Test("Bug 1: a troca de uma ordem so da 1inch fica pronta com a base no registro (antes ficava esperando ate desistir)")
    func bugOneInchReady() async throws {
        let r = try await T.rig()
        let account = try Self.account
        let hash = Self.hash(0x31), tx = "0x" + String(repeating: "cc", count: 32)
        let old = try Self.oneInchOrder(hash, slot: 9, expires: Self.whole(5 * 86_400))
        await r.chain.setWord(9, 3)
        await r.chain.setOutcome(tx, .cancelledFirst)
        let confirmed: @Sendable (String) async -> TransferStatus? = { _ in .confirmed(detail: nil) }
        // O registro como o app grava hoje: a transacao, sem a base. A prova nunca sai: espera, e passadas 3 h, desiste.
        let record = LimitReplacements.record(walletID: Self.wallet, chainID: Chain.base.id, sellAssetID: F.usdc.id, buyAssetID: E.weth.id,
                                              amountIn: F.amount, minimumOut: E.minimumOut, validFor: nil, venue: .oneInch, old: old,
                                              cancelTransaction: tx, oneInchSlot: 9)
        #expect(record.replacement?.oneInchCancelBase == nil)
        #expect(await CancellationWait.replacementState(record, engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: confirmed) == .waiting)
        // A correcao: a base no registro (o que o app grava junto com o cancelamento).
        let base = OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32))
        let reference = OneInchCancelReference(orderHash: try #require(Hex.decode(hash)), transaction: tx, base: base)
        let fixed = try #require(LimitReplacements.updatingOneInchCancel(oldOrderID: old.id, reference: reference, in: [record]).first)
        #expect(fixed.replacement?.oneInchCancelBase == base && fixed.replacement?.oneInchCancelTx == tx)
        #expect(await CancellationWait.replacementState(fixed, engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: confirmed) == .ready)
        // Ou a base ja gravada no registro da ordem da 1inch (sem tocar no da troca): resolvida pelo hash.
        let solo = try await T.placeSolo(r)
        var stored = solo.record
        stored.cancelTx = tx
        stored.cancelBase = base
        let viaSolo = LimitReplacements.record(walletID: Self.wallet, chainID: Chain.base.id, sellAssetID: F.usdc.id, buyAssetID: E.weth.id,
                                               amountIn: F.amount, minimumOut: E.minimumOut, validFor: nil, venue: .oneInch,
                                               old: try Self.oneInchOrder(stored.orderHash, slot: 9, expires: Self.whole(5 * 86_400)),
                                               cancelTransaction: tx, oneInchSlot: 9)
        #expect(await CancellationWait.replacementState(viaSolo, engine: r.engine, account: account, chain: .base, oneInchRecords: [stored],
                                                        transactionStatus: confirmed) == .ready)
        // A referencia de OUTRA ordem nao entra; uma de outra transacao tambem nao.
        let other = OneInchCancelReference(orderHash: try #require(Hex.decode(Self.hash(0x32))), transaction: tx, base: base)
        #expect(LimitReplacements.updatingOneInchCancel(oldOrderID: old.id, reference: other, in: [record]) == [record])
        var foreign = stored
        foreign.cancelTx = "0x" + String(repeating: "dd", count: 32)
        #expect(CancellationWait.resolvedOneInchCancel(try #require(viaSolo.replacement), records: [foreign], twins: [])?.base == nil)
    }

    @Test("Bug 1: a troca de um par (CoW na rede + 1inch) fica pronta so com a base da 1inch no registro")
    func bugPairReady() async throws {
        let r = try await T.rig()
        let account = try Self.account
        let uid = try T.uid(validTo: UInt32(Self.whole(5 * 86_400).timeIntervalSince1970), fill: 0xC7)
        let hash = Self.hash(0x41)
        let cowTx = "0x" + String(repeating: "c0", count: 32), oneTx = "0x" + String(repeating: "1c", count: 32)
        let old = Self.cowOrder(uid, twin: .bothOpen, sibling: hash)
        await r.cow.setStatus(try T.status(uid: uid, status: .cancelled, invalidated: true))
        await r.state.setFilled("0x" + Hex.encode(uid), .uint256Max)
        await r.state.setCoWOutcome(cowTx, .cancelledFirst)
        await r.chain.setWord(13, 3)
        await r.chain.setOutcome(oneTx, .cancelledFirst)
        let confirmed: @Sendable (String) async -> TransferStatus? = { _ in .confirmed(detail: nil) }
        var list = [LimitReplacements.record(walletID: Self.wallet, chainID: Chain.base.id, sellAssetID: F.usdc.id, buyAssetID: E.weth.id,
                                             amountIn: F.amount, minimumOut: E.minimumOut, validFor: nil, venue: .both, old: old,
                                             cancelTransaction: cowTx, oneInchSlot: 13)]
        list = LimitReplacements.updatingCoWCancel(oldOrderID: old.id, transaction: cowTx,
                                                   base: CoWCancelBase(number: 90, hash: "0x" + String(repeating: "90", count: 32), filled: 0), in: list)
        // Hoje: o par fica sem a transacao e sem a base da 1inch, e a troca espera para sempre.
        #expect(list[0].replacement?.oneInchCancelTx == nil)
        #expect(await CancellationWait.replacementState(list[0], engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: confirmed) == .waiting)
        let reference = OneInchCancelReference(orderHash: try #require(Hex.decode(hash)), transaction: oneTx,
                                               base: OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32)))
        list = LimitReplacements.updatingOneInchCancel(oldOrderID: old.id, reference: reference, in: list)
        #expect(await CancellationWait.replacementState(list[0], engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: confirmed) == .ready)
        // A transacao da 1inch que falhou na rede: sai com o aviso (o status e lido para ela tambem).
        let failedOne: @Sendable (String) async -> TransferStatus? = { $0 == oneTx ? .failed(reason: "x") : .confirmed(detail: nil) }
        #expect(await CancellationWait.replacementState(list[0], engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: failedOne) == .gone(CancellationWait.replacementCancelFailed))
    }

    // MARK: 2. A prova do cancelamento fora da cadeia

    static func offchainRig(shown: BigUInt = 0) async throws -> (T.Rig, [UInt8], CoWCancelReference) {
        let r = try await T.rig()
        let uid = try T.uid(validTo: UInt32(Self.whole(5 * 86_400).timeIntervalSince1970), fill: 0xD1)
        await r.cow.setStatus(try T.status(uid: uid, status: .cancelled, invalidated: true, executedSell: shown))
        await r.state.setFilled("0x" + Hex.encode(uid), shown)
        await r.state.setFinalFill(CoWFinalFill(filled: shown, block: 500, timestamp: 2_000))
        return (r, uid, CoWCancelReference(offchainUID: uid, acceptedAt: Date(timeIntervalSince1970: 1_000)))
    }

    @Test("Fora da cadeia (regra de 16/12/2026): prova com o aceite, a API cancelada e nada alem do mostrado agora; sem folga nem bloco definitivo")
    func offchainProved() async throws {
        let (r, _, cancel) = try await Self.offchainRig(shown: 7)
        let account = try Self.account
        #expect(try await r.engine.requireCoWCancelled(account: account, cancel: cancel, shownSold: 7) == .proved(provedNow: true))
        // Nada de bloco definitivo nem de folga: a leitura de antes nao e mais pedida.
        #expect(await r.state.finalFillReads.isEmpty)
        // Nunca passa pela prova da rede de sempre (`invalidateOrder`).
        let outcomeReads = await r.state.cowOutcomeReads, baseReads = await r.state.cowBaseReads
        #expect(outcomeReads == 0 && baseReads == 0)
    }

    @Test("Fora da cadeia, a matriz: nao cancelada, executou mais, API calada, fontes discordando, bloco nao definitivo, folga nao passou")
    func offchainMatrix() async throws {
        let account = try Self.account
        func waits(_ r: T.Rig, _ cancel: CoWCancelReference, shown: BigUInt = 0, _ comment: Comment) async {
            await #expect(throws: CancelProofReadFailure.self, comment) {
                _ = try await r.engine.requireCoWCancelled(account: account, cancel: cancel, shownSold: shown)
            }
        }
        func refuses(_ r: T.Rig, _ cancel: CoWCancelReference, _ text: String, shown: BigUInt = 0, _ comment: Comment) async {
            await #expect(throws: SendEngineError.message(text), comment) {
                _ = try await r.engine.requireCoWCancelled(account: account, cancel: cancel, shownSold: shown)
            }
        }
        // A API ainda mostra aberta, ou cancelada sem `invalidated`, ou vencida: espera (nunca prova).
        for (status, invalidated) in [(CoWOrderStatus.Status.open, false), (.cancelled, false), (.expired, true), (.open, true)] {
            let (r, uid, cancel) = try await Self.offchainRig()
            await r.cow.setStatus(try T.status(uid: uid, status: status, invalidated: invalidated))
            await waits(r, cancel, "\(status) \(invalidated)")
            #expect(await r.state.finalFillReads.isEmpty)
        }
        // A API calada (a CoW sem a ordem).
        do {
            let (r, _, cancel) = try await Self.offchainRig()
            await r.cow.setStatuses([:])
            await waits(r, cancel, "API calada")
        }
        // A API diz que executou alem do mostrado.
        do {
            let (r, uid, cancel) = try await Self.offchainRig()
            await r.cow.setStatus(try T.status(uid: uid, status: .cancelled, invalidated: true, executedSell: 1))
            await refuses(r, cancel, EVMTradeEngine.cowExecutedBeforeCancel, "API executou")
        }
        // A leitura de agora executou alem do mostrado.
        do {
            let (r, uid, cancel) = try await Self.offchainRig()
            await r.state.setFilled("0x" + Hex.encode(uid), 1)
            await refuses(r, cancel, EVMTradeEngine.cowExecutedBeforeCancel, "agora executou")
        }
        // A leitura de agora no maximo (uma `invalidateOrder` por fora apaga o que houve): nada se prova.
        do {
            let (r, uid, cancel) = try await Self.offchainRig()
            await r.state.setFilled("0x" + Hex.encode(uid), .uint256Max)
            await refuses(r, cancel, EVMTradeEngine.cowCancelUnproven, "maximo")
        }
        // As fontes discordam na leitura de agora: espera.
        do {
            let (q, _, other) = try await Self.offchainRig()
            await q.state.setFilledDisagrees(true)
            await waits(q, other, "fontes discordam (agora)")
        }
        // Regra de 16/12/2026: o bloco definitivo nem e lido; ainda "anterior a folga" (o de antes), a prova sai.
        for timestamp in [UInt64(1_000), 1_299] {
            let (r, _, cancel) = try await Self.offchainRig()
            await r.state.setFinalFill(CoWFinalFill(filled: 0, block: 500, timestamp: timestamp))
            #expect(try await r.engine.requireCoWCancelled(account: account, cancel: cancel, shownSold: 0) == .proved(provedNow: true))
        }
        // A troca: espera enquanto a folga nao passa, e fica pronta depois. Sem transacao: nada de status de transacao.
        do {
            let (r, uid, cancel) = try await Self.offchainRig()
            let old = Self.cowOrder(uid)
            var list = [LimitReplacements.record(walletID: Self.wallet, chainID: Chain.base.id, sellAssetID: F.usdc.id, buyAssetID: E.weth.id,
                                                 amountIn: F.amount, minimumOut: E.minimumOut, validFor: nil, venue: .cow, old: old,
                                                 cancelTransaction: nil, oneInchSlot: nil)]
            list = LimitReplacements.updatingCoWOffchainCancel(oldOrderID: old.id, acceptedAt: try #require(cancel.offchainAcceptedAt), in: list)
            #expect(list[0].replacement?.cowCancel == cancel)
            let never: @Sendable (String) async -> TransferStatus? = { _ in Issue.record("sem transacao"); return nil }
            // Regra de 16/12/2026: pronta logo, sem a folga de 5 minutos.
            await r.state.setFinalFill(CoWFinalFill(filled: 0, block: 500, timestamp: 1_100))
            #expect(await CancellationWait.replacementState(list[0], engine: r.engine, account: account, chain: .base, transactionStatus: never) == .ready)
            // A API ainda sem o cancelamento: espera (e nunca sai por isso, nem passadas as 3 h).
            await r.cow.setStatus(try T.status(uid: uid, status: .open, invalidated: false))
            #expect(await CancellationWait.replacementState(list[0], engine: r.engine, account: account, chain: .base,
                                                            now: Date().addingTimeInterval(4 * 3_600), transactionStatus: never) == .waiting)
            // A hora gravada nunca volta para antes.
            let earlier = LimitReplacements.updatingCoWOffchainCancel(oldOrderID: old.id, acceptedAt: Date(timeIntervalSince1970: 10), in: list)
            #expect(earlier[0].replacement?.cowCancelOffchainAt == Date(timeIntervalSince1970: 1_000))
            // O registro com transacao na rede E hora fora da cadeia nao prova nada.
            var mixed = list[0]
            mixed.replacement?.cowCancelTx = "0xaa"
            #expect(mixed.replacement?.cowCancel == nil)
        }
        // O fora da cadeia nunca entra no registro das gemeas como `invalidateOrder`.
        let (_, uid, cancel) = try await Self.offchainRig()
        var twin = DualLimitTwin(walletID: Self.wallet, chainID: Chain.base.id, cowUID: Hex.encode(uid, prefix: true), oneInchHash: Self.hash(0x51),
                                 oneInchSlot: 9, validTo: CoWProtocol.validTo(ofUID: uid)!, sellAssetID: F.usdc.id, buyAssetID: E.weth.id,
                                 sellAmount: F.amount, minimumBuy: E.minimumOut)
        twin.note(cowCancel: cancel)
        #expect(twin.cowCancelTx == nil && twin.cowCancelBase == nil)
    }

    @Test("Fora da cadeia: a antiga que a CoW ainda lista aberta para a ordem nova (a soma contaria as duas)")
    func offchainStillListed() async throws {
        let (r, uid, cancel) = try await Self.offchainRig()
        let open = try T.status(uid: uid)
        await r.cow.setOpen([open])
        var request = LimitOrderRequest(walletID: Self.wallet, chain: .base, account: try Self.account, sell: F.usdc, buy: E.weth,
                                        amountIn: F.amount, minimumOut: E.minimumOut, validFor: 30 * 86_400,
                                        replacing: Hex.encode(uid, prefix: true), venue: .cow, replacingCoWCancel: cancel)
        await #expect(throws: SendEngineError.message(EVMTradeEngine.cowCancelUnproven)) { _ = try await r.engine.planLimitOrder(request) }
        // Sem ela na lista: monta.
        await r.cow.setOpen([])
        _ = try await r.engine.planLimitOrder(request)
        // A de outra linha do lote (`replacedAlso`) ainda listada: o mesmo.
        let otherUID = try T.uid(validTo: CoWProtocol.validTo(ofUID: uid)!, fill: 0xD2)
        await r.cow.setOpen([try T.status(uid: otherUID)])
        request = LimitOrderRequest(walletID: Self.wallet, chain: .base, account: try Self.account, sell: F.usdc, buy: E.weth,
                                    amountIn: F.amount, minimumOut: E.minimumOut, validFor: 30 * 86_400, replacing: Hex.encode(uid, prefix: true),
                                    batch: .init(othersSelling: 0, allowanceCoveredByEarlier: false, plannedAhead: 0,
                                                 replacedAlso: [Hex.encode(otherUID, prefix: true)]),
                                    venue: .cow, replacingCoWCancel: cancel)
        await #expect(throws: SendEngineError.message(EVMTradeEngine.cowCancelUnproven)) { _ = try await r.engine.planLimitOrder(request) }
        // A antiga cancelada fora da cadeia so e trocada por uma que vai a CoW: so na 1inch, recusa antes de qualquer leitura.
        await r.cow.setOpen([])
        let reads = await r.cow.orderQuestions
        let oneInchOnly = LimitOrderRequest(walletID: Self.wallet, chain: .base, account: try Self.account, sell: F.usdc, buy: E.weth,
                                            amountIn: F.amount, minimumOut: E.minimumOut, validFor: 30 * 86_400,
                                            replacing: Hex.encode(uid, prefix: true), venue: .oneInch, replacingCoWCancel: cancel)
        await #expect(throws: (any Error).self) { _ = try await r.engine.planLimitOrder(oneInchOnly) }
        #expect(await r.cow.orderQuestions == reads)
    }

    // MARK: 3. O lote no motor (1inch) e a gemea com troca

    @Test("Lote na 1inch: as outras do lote na soma, a autorizacao coberta, as faixas do lote evitadas; a fria e o nativo recusados")
    func oneInchBatchFields() async throws {
        let r = try await T.rig(balance: F.amount * 3)
        func request(_ batch: LimitOrderRequest.LimitOrderBatch, cold: Bool = false) throws -> LimitOrderRequest {
            LimitOrderRequest(walletID: Self.wallet, chain: .base, account: try Self.account, sell: F.usdc, buy: E.weth, amountIn: F.amount,
                              minimumOut: E.minimumOut, validFor: 7 * 86_400, batch: batch, signsOnColdDevice: cold, venue: .oneInch)
        }
        // A primeira do token: autoriza a soma (esta mais as outras do lote), com as faixas do lote fora do sorteio.
        let first = try await r.engine.planLimitOrder(try request(.init(othersSelling: 0, allowanceCoveredByEarlier: false, plannedAhead: 0,
                                                                         oneInchOthersSelling: F.amount * 2, oneInchSlotsAhead: [41, 42])))
        let approve = try #require(first.transactions.compactMap { $0 as? EVMTransaction }.first)
        #expect(BigUInt(bigEndian: Array(approve.data.suffix(32))) == F.amount * 3)
        #expect(await r.chain.excludedSlots.isSuperset(of: [41, 42]))
        // As seguintes: sem autorizacao nenhuma (sem transacao).
        let next = try await r.engine.planLimitOrder(try request(.init(othersSelling: 0, allowanceCoveredByEarlier: false, plannedAhead: 1,
                                                                        oneInchOthersSelling: F.amount * 2, oneInchAllowanceCoveredByEarlier: true)))
        #expect(next.transactions.compactMap { $0 as? EVMTransaction }.isEmpty)
        // A soma que nao cabe no saldo: recusa.
        await #expect(throws: (any Error).self) {
            _ = try await r.engine.planLimitOrder(try request(.init(othersSelling: 0, allowanceCoveredByEarlier: false, plannedAhead: 0,
                                                                     oneInchOthersSelling: F.amount * 3)))
        }
        // A fria com lote na 1inch: recusada como antes.
        await #expect(throws: (any Error).self) {
            _ = try await r.engine.planLimitOrder(try request(.init(othersSelling: 0, allowanceCoveredByEarlier: false, plannedAhead: 0), cold: true))
        }
    }

    @Test("Gemea com troca: a 1inch nova de um par (so 1inch) substitui a antiga com a prova; sem a prova, outra gemea viva, a fria ou um UID em `replacing`: recusa")
    func twinReplacing() async throws {
        let r = try await T.rig(balance: F.amount * 3)
        let (uid, _) = try await T.openCoW(r)
        let old = try await T.placeSolo(r)
        // O registro da antiga da 1inch do par aponta a ordem da CoW (a gemea dela).
        let linked = OneInchOrderRecord(order: old.order, orderHash: try #require(old.record.hashBytes), cowUID: uid, walletID: Self.wallet)
        await r.chain.setWord(old.record.slot, 3)
        let tx = "0x" + String(repeating: "1d", count: 32)
        await r.chain.setOutcome(tx, .cancelledFirst)
        await r.chain.setNextSlot(8)
        let cancel = OneInchCancelReference(orderHash: try #require(old.record.hashBytes), transaction: tx,
                                            base: OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32)))
        let create = RenewCreate(rowID: Hex.encode(uid, prefix: true), chain: .base, account: try Self.account, sell: F.usdc, buy: E.weth,
                                 amountIn: F.amount, minimumOut: E.minimumOut, venue: .oneInch, validFor: nil,
                                 twinOf: .cow(uid: Hex.encode(uid, prefix: true)), replacesCoW: nil, replacesOneInch: old.record.orderHash,
                                 replacesOneInchSlot: old.record.slot, shownSold: 0)
        let batch = LimitOrderRequest.LimitOrderBatch(othersSelling: 0, allowanceCoveredByEarlier: false, plannedAhead: 0)
        // Sem a referencia do cancelamento: nem o pedido sai.
        #expect(create.request(walletID: Self.wallet, batch: batch, nonceQueue: nil, cowCancel: nil, oneInchCancel: nil, oneInchRecords: [linked],
                               backgroundWatch: true) == nil)
        let request = try #require(create.request(walletID: Self.wallet, batch: batch, nonceQueue: nil, cowCancel: nil, oneInchCancel: cancel,
                                                  oneInchRecords: [linked], backgroundWatch: true))
        let plan = try await r.engine.planLimitOrder(request)
        let entry = try #require(await r.engine.services.pendingOneInch.entry(plan.id))
        #expect(entry.existingCoWUID == uid && entry.oneInch.cowUID == uid && OneInchProtocol.expiration(ofTraits: entry.oneInch.order.makerTraits)
                == UInt64(CoWProtocol.validTo(ofUID: uid)!))
        // A segunda gemea viva (outro registro com o mesmo UID, numa faixa aberta): continua recusada.
        await r.chain.setNextSlot(9)
        let second = try await T.placeSolo(r)
        let living = OneInchOrderRecord(order: second.order, orderHash: try #require(second.record.hashBytes), cowUID: uid, walletID: Self.wallet)
        await r.chain.setNextSlot(8)
        var twice = LimitOrderRequest(walletID: Self.wallet, chain: .base, account: try Self.account, sell: F.usdc, buy: E.weth, amountIn: F.amount,
                                  minimumOut: E.minimumOut, validFor: nil, batch: batch, venue: .oneInch, replacingOneInchSlot: old.record.slot,
                                  replacingOneInchCancel: cancel, oneInchRecords: [linked, living])
        twice.twinOf = request.twinOf
        await T.refuses(r.engine, twice, LimitTwinOffer.alreadyTwinned, "segunda gemea")
        // A faixa sem a referencia (so `replacingOneInchSlot`), um UID da CoW em `replacing`, a fria: recusa antes de ler.
        var noProof = LimitOrderRequest(walletID: Self.wallet, chain: .base, account: try Self.account, sell: F.usdc, buy: E.weth, amountIn: F.amount,
                                        minimumOut: E.minimumOut, validFor: nil, batch: batch, venue: .oneInch, replacingOneInchSlot: 99,
                                        oneInchRecords: [linked])
        noProof.twinOf = request.twinOf
        await #expect(throws: (any Error).self) { _ = try await r.engine.planLimitOrder(noProof) }
        var withUID = LimitOrderRequest(walletID: Self.wallet, chain: .base, account: try Self.account, sell: F.usdc, buy: E.weth,
                                        amountIn: F.amount, minimumOut: E.minimumOut, validFor: nil, replacing: Hex.encode(uid, prefix: true),
                                        batch: batch, venue: .oneInch, oneInchRecords: [linked])
        withUID.twinOf = request.twinOf
        await #expect(throws: (any Error).self) { _ = try await r.engine.planLimitOrder(withUID) }
        var cold = LimitOrderRequest(walletID: Self.wallet, chain: .base, account: try Self.account, sell: F.usdc, buy: E.weth, amountIn: F.amount,
                                     minimumOut: E.minimumOut, validFor: nil, batch: batch, signsOnColdDevice: true, venue: .oneInch,
                                     replacingOneInchSlot: old.record.slot, replacingOneInchCancel: cancel, oneInchRecords: [linked])
        cold.twinOf = request.twinOf
        await #expect(throws: (any Error).self) { _ = try await r.engine.planLimitOrder(cold) }
        // A gemea da 1inch (CoW nova) com uma faixa da 1inch a substituir: recusa (o alvo da 1inch fica).
        var wrongHalf = LimitOrderRequest(walletID: Self.wallet, chain: .base, account: try Self.account, sell: F.usdc, buy: E.weth,
                                          amountIn: F.amount, minimumOut: E.minimumOut, validFor: nil, venue: .cow,
                                          replacingOneInchSlot: old.record.slot, replacingOneInchCancel: cancel, oneInchRecords: [old.record])
        wrongHalf.twinOf = .oneInch(hash: old.record.orderHash)
        await #expect(throws: (any Error).self) { _ = try await r.engine.planLimitOrder(wrongHalf) }
    }

    @Test("Pentest de 15/12/2026, A3: a gemea na CoW com o UID da antiga da CoW que sai (o mesmo prazo) e recusada pelo motor, por qualquer caminho")
    func twinSameUIDRefused() async throws {
        let r = try await T.rig(balance: F.amount * 3)
        let solo = try await T.placeSolo(r)
        let validTo = solo.record.validTo
        let sameUID = Hex.encode(try T.uid(validTo: validTo, fill: 0xD1), prefix: true)
        var request = LimitOrderRequest(walletID: Self.wallet, chain: .base, account: try Self.account, sell: F.usdc, buy: E.weth, amountIn: F.amount,
                                        minimumOut: E.minimumOut, validFor: nil, replacing: sameUID, venue: .cow, oneInchRecords: [solo.record])
        request.twinOf = .oneInch(hash: solo.record.orderHash)
        await T.refuses(r.engine, request, LimitTwinOffer.sameAsCancelled, "mesmo UID")
        // O ajudante que a tela de uma ordem usa antes de cancelar: o mesmo prazo, ou o prazo que nao se le, recusa.
        #expect(LimitTwinOffer.reusesCancelledUID(replacing: sameUID, twinValidTo: validTo))
        #expect(LimitTwinOffer.reusesCancelledUID(replacing: sameUID, twinValidTo: nil))
        #expect(!LimitTwinOffer.reusesCancelledUID(replacing: sameUID, twinValidTo: validTo + 60))
        #expect(!LimitTwinOffer.reusesCancelledUID(replacing: solo.record.orderHash, twinValidTo: validTo))
        #expect(!LimitTwinOffer.reusesCancelledUID(replacing: nil, twinValidTo: validTo))
    }

    @Test("Pentest de 15/12/2026, A5: a retomada de uma ordem so passa `replacing` so com a antiga da CoW; a do registro da conversao C (1inch) vai sem")
    func resumeReplacingOnlyCoW() throws {
        let (cow, one, pair) = try Self.rows()
        #expect(LimitTwinOffer.replacingID(cow.lead) == cow.lead.id)
        #expect(LimitTwinOffer.replacingID(one.lead) == nil)
        #expect(LimitTwinOffer.replacingID(nil) == nil)
        // O registro da conversao C: a antiga e o hash da 1inch do par, e a nova e a gemea na 1inch da CoW que fica.
        let network = try #require(try Self.plan([pair], .both).networks.first)
        guard case .pair(let pairCoW, let pairOne) = pair else { Issue.record("par"); return }
        let reference = OneInchCancelReference(orderHash: Hex.decode(pairOne.id)!, transaction: "0xtx-1",
                                               base: OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32)))
        let saved = LimitReplacements.updatingOneInchCancel(oldOrderID: pairCoW.id, reference: reference, in: network.records)
        let converted = try #require(LimitReplacements.convertingToOneInchTwin(cowOrderID: pairCoW.id, in: saved)?.first)
        let old = try #require(LimitReplacements.oldOrder(converted, chain: .base))
        #expect(old.venue == .oneInch && LimitTwinOffer.replacingID(old) == nil)
        #expect(converted.replacement?.twinOf?.lowercased() == pairCoW.id.lowercased())
    }

    // MARK: 4. O planejador (puro)

    @Test("Cada linha x cada escolha de livros: o que cancela, o que cria, gemea ou 30 dias, e o registro da troca")
    func matrix() throws {
        let (cow, one, pair) = try Self.rows()
        let cowID = cow.lead.id.lowercased(), oneID = one.lead.id.lowercased()
        guard case .pair(let pairCoW, let pairOne) = pair else { Issue.record("par"); return }
        struct Expected { let cancelsCoW: [String]; let cancelsOne: [String]; let venue: LimitOrderVenue; let twin: LimitTwinTarget?
                          let replacesCoW: String?; let replacesOne: String?; let slot: UInt64? }
        // Pentest de 15/12/2026, A3: o par com um livro so fica fora do lote (nil), antes de qualquer cancelamento.
        let cases: [(OpenOrderRow, LimitOrderVenue, Expected?)] = [
            (cow, .cow, .init(cancelsCoW: [cowID], cancelsOne: [], venue: .cow, twin: nil, replacesCoW: cowID, replacesOne: nil, slot: nil)),
            (cow, .oneInch, .init(cancelsCoW: [], cancelsOne: [], venue: .oneInch, twin: .cow(uid: cow.lead.id), replacesCoW: nil, replacesOne: nil, slot: nil)),
            (cow, .both, .init(cancelsCoW: [cowID], cancelsOne: [], venue: .both, twin: nil, replacesCoW: cowID, replacesOne: nil, slot: nil)),
            (one, .cow, .init(cancelsCoW: [], cancelsOne: [], venue: .cow, twin: .oneInch(hash: one.lead.id), replacesCoW: nil, replacesOne: nil, slot: nil)),
            (one, .oneInch, .init(cancelsCoW: [], cancelsOne: [oneID], venue: .oneInch, twin: nil, replacesCoW: nil, replacesOne: oneID, slot: 11)),
            (one, .both, .init(cancelsCoW: [], cancelsOne: [oneID], venue: .both, twin: nil, replacesCoW: nil, replacesOne: oneID, slot: 11)),
            (pair, .cow, nil),
            (pair, .oneInch, nil),
            (pair, .both, .init(cancelsCoW: [pairCoW.id.lowercased()], cancelsOne: [pairOne.id.lowercased()], venue: .both, twin: nil,
                                replacesCoW: pairCoW.id.lowercased(), replacesOne: pairOne.id.lowercased(), slot: 12)),
        ]
        _ = (pairCoW, pairOne)
        for (row, books, expected) in cases {
            let plan = try Self.plan([row], books)
            let name = "\(row.lead.venue) \(row.orders.count) -> \(books)"
            guard let expected else {
                #expect(plan.skipped == [RenewSkip(rowID: row.id, reason: .pairNeedsBoth)] && plan.networks.isEmpty, "\(name)")
                continue
            }
            #expect(plan.skipped.isEmpty, "\(name)")
            let network = try #require(plan.networks.first, "\(name)")
            #expect(network.cowCancels.flatMap { $0 }.map { $0.id.lowercased() } == expected.cancelsCoW, "\(name)")
            #expect(network.oneInchCancels.flatMap { $0 }.map { $0.id.lowercased() } == expected.cancelsOne, "\(name)")
            let create = try #require(network.creates.first, "\(name)")
            #expect(network.creates.count == 1 && create.venue == expected.venue && create.twinOf == expected.twin, "\(name)")
            #expect(create.replacesCoW == expected.replacesCoW && create.replacesOneInch == expected.replacesOne
                    && create.replacesOneInchSlot == expected.slot, "\(name)")
            #expect(create.validFor == (expected.twin == nil ? RenewBatchPlanner.validFor : nil), "\(name)")
            #expect(create.amountIn == row.lead.remainingSell && create.minimumOut == row.lead.minimumBuy, "\(name)")
            // Um registro da troca por linha com antiga cancelada; a irma que fica nunca entra nele.
            let cancelled = !(expected.cancelsCoW.isEmpty && expected.cancelsOne.isEmpty)
            #expect(network.records.count == (cancelled ? 1 : 0), "\(name)")
            if let replacement = network.records.first?.replacement {
                #expect(replacement.oneInchSlot == expected.slot, "\(name)")
                #expect((replacement.oldVenue == .oneInch ? replacement.oldOrderID : replacement.oneInchHash)?.lowercased() == expected.replacesOne, "\(name)")
                #expect(replacement.cowCancelTx == nil && replacement.oneInchCancelTx == nil, "\(name)")
            }
        }
    }

    @Test("Os exemplos do dono: 10 CoW + so 1inch; 10 CoW e 2 so 1inch + so 1inch; 50 CoW + as duas; mais de 62 e de 128 cancelamentos em blocos")
    func examples() throws {
        let expires = Self.whole(5 * 86_400)
        let cows = try (0..<10).map { index in
            OpenOrderRow.single(Self.cowOrder(try T.uid(validTo: UInt32(expires.timeIntervalSince1970) + UInt32(index), fill: UInt8(0x20 + index))))
        }
        var plan = try Self.plan(cows, .oneInch)
        var network = try #require(plan.networks.first)
        #expect(network.cowCancels.isEmpty && network.oneInchCancels.isEmpty && network.records.isEmpty)
        #expect(network.creates.count == 10 && network.creates.allSatisfy { $0.venue == .oneInch && $0.validFor == nil })
        #expect(network.creates.map(\.twinOf) == cows.map { LimitTwinTarget.cow(uid: $0.lead.id) })

        let ones = try (0..<2).map { OpenOrderRow.single(try Self.oneInchOrder(Self.hash(UInt8(0x60 + $0)), slot: UInt64(60 + $0), expires: expires)) }
        plan = try Self.plan(cows + ones, .oneInch)
        network = try #require(plan.networks.first)
        #expect(network.oneInchCancels.flatMap { $0 }.count == 2 && network.cowCancels.isEmpty && network.records.count == 2)
        #expect(network.creates.filter { $0.twinOf != nil }.count == 10)
        #expect(network.creates.filter { $0.validFor == RenewBatchPlanner.validFor && $0.replacesOneInch != nil }.count == 2)

        // 50 CoW iguais + as duas: um bloco de cancelamento, 50 pares novos com prazos (e UIDs) diferentes.
        let fifty = try (0..<50).map { index in
            OpenOrderRow.single(Self.cowOrder(try T.uid(validTo: UInt32(expires.timeIntervalSince1970), fill: UInt8(index))))
        }
        plan = try Self.plan(fifty, .both)
        network = try #require(plan.networks.first)
        #expect(network.cowCancels.count == 1 && network.cowCancels[0].count == 50 && network.records.count == 50)
        #expect(network.creates.count == 50 && network.creates.allSatisfy { $0.venue == .both })
        #expect(Set(network.creates.compactMap(\.validFor)).count == 50)
        #expect(network.creates.compactMap(\.validFor).min() == RenewBatchPlanner.validFor - 49 * RenewBatchPlanner.duplicateSpacing)

        // 130 so 1inch: tres transacoes (62, 62, 6). 130 so CoW: duas assinaturas (128, 2).
        let many = try (0..<130).map { index in
            OpenOrderRow.single(try Self.oneInchOrder("0x" + String(format: "%064x", 0x1000 + index), slot: UInt64(1000 + index), expires: expires))
        }
        plan = try Self.plan(many, .oneInch)
        #expect(plan.networks.first?.oneInchCancels.map(\.count) == [62, 62, 6])
        let manyCoW = try (0..<130).map { index in
            OpenOrderRow.single(Self.cowOrder(try T.uid(validTo: UInt32(expires.timeIntervalSince1970) + UInt32(index), fill: UInt8(index % 256))))
        }
        plan = try Self.plan(manyCoW, .cow)
        #expect(plan.networks.first?.cowCancels.map(\.count) == [128, 2])
    }

    @Test("Fora do lote, com o motivo: a fria, fora da EVM, sem conta, sem resposta da CoW, CoW recusa, nada a vender, gemea impossivel, repetidas")
    func skips() throws {
        let (cow, one, pair) = try Self.rows()
        // A fria: tudo fica de fora.
        #expect(try Self.plan([cow, one, pair], .both, cold: true).skipped.map(\.reason) == [.coldWallet, .coldWallet, .coldWallet])
        #expect(try Self.plan([cow, one, pair], .both, cold: true).networks.isEmpty)
        // A CoW sem resposta: nenhuma ordem nova na CoW (e nada e cancelado). So 1inch segue sem ela.
        #expect(try Self.plan([one], .cow, support: nil).skipped.map(\.reason) == [.pairSupportUnanswered])
        #expect(try Self.plan([cow], .both, support: nil).skipped.map(\.reason) == [.pairSupportUnanswered])
        #expect(try Self.plan([cow], .oneInch, support: nil).skipped.isEmpty)
        #expect(try Self.plan([cow], .cow, support: .cowRefuses).skipped.map(\.reason) == [.pairRefused])
        // Fora da EVM, sem conta na rede, sem fonte.
        let xrp = OpenOrder(id: "x1", chain: .xrpl, sellAssetID: "a", buyAssetID: "b", remainingSell: 1, minimumBuy: 1, expiresAt: nil, sources: 1,
                            cancellations: [.onchain])
        #expect(try Self.plan([.single(xrp)], .cow).skipped.map(\.reason) == [.notEVM])
        let noAccount = RenewBatchPlanner.plan(rows: [cow], books: .cow, walletID: Self.wallet, cold: false, accounts: [:], pairSupport: [cow.id: .open])
        #expect(noAccount.skipped.map(\.reason) == [.noAccount])
        let unseen = Self.cowOrder(try T.uid(validTo: UInt32(Self.whole(86_400).timeIntervalSince1970), fill: 0x99), sources: 0)
        #expect(try Self.plan([.single(unseen)], .cow).skipped.map(\.reason) == [.notRenewable])
        // A gemea que nao sai: a que fica executou em parte, ou tem menos de 1 hora.
        let partial = Self.cowOrder(try T.uid(validTo: UInt32(Self.whole(86_400).timeIntervalSince1970), fill: 0x98), remaining: F.amount / 2,
                                    total: F.amount)
        #expect(try Self.plan([.single(partial)], .oneInch).skipped.map(\.reason) == [.twinNotPossible])
        let late = Self.cowOrder(try T.uid(validTo: UInt32(Self.whole(1_800).timeIntervalSince1970), fill: 0x97))
        #expect(try Self.plan([.single(late)], .oneInch).skipped.map(\.reason) == [.twinNotPossible])
        // Mas a parcial com as duas: sem gemea, cancela e cria 30 dias com o que falta.
        let both = try Self.plan([.single(partial)], .both)
        #expect(both.skipped.isEmpty && both.networks.first?.creates.first?.amountIn == F.amount / 2
                && both.networks.first?.records.first?.replacement?.shownSold == F.amount / 2)
        // A mesma linha duas vezes; duas so na 1inch iguais com o mesmo prazo, gemeas na CoW (o mesmo UID): a segunda fica.
        #expect(try Self.plan([cow, cow], .cow).skipped.map(\.reason) == [.duplicateOrder])
        let expires = try #require(one.lead.expiresAt)
        let twinA = OpenOrderRow.single(try Self.oneInchOrder(Self.hash(0x71), slot: 71, expires: expires))
        let twinB = OpenOrderRow.single(try Self.oneInchOrder(Self.hash(0x72), slot: 72, expires: expires))
        let doubled = try Self.plan([twinA, twinB], .cow)
        #expect(doubled.skipped.map(\.reason) == [.duplicateOrder] && doubled.networks.first?.creates.count == 1)
    }

    @Test("Pentest de 15/12/2026, A2 e A3: a metade de um par sozinha, a ordem ja numa troca, e o par com um livro so ficam fora, com o motivo")
    func pentestSkips() throws {
        let (cow, one, pair) = try Self.rows()
        guard case .pair(let pairCoW, let pairOne) = pair else { Issue.record("par"); return }
        // A2a: a metade de um par mostrada sozinha (a irma existe, fora da linha): nunca vira uma ordem sem irma.
        for books in [LimitOrderVenue.cow, .oneInch, .both] {
            #expect(try Self.plan([.single(pairCoW), .single(pairOne)], books).skipped.map(\.reason) == [.pairHalfAlone, .pairHalfAlone])
            #expect(try Self.plan([.single(pairCoW)], books).networks.isEmpty)
        }
        var marked = cow.lead
        marked.twin = .bothOpen
        #expect(try Self.plan([.single(marked)], .both).skipped.map(\.reason) == [.pairHalfAlone])
        // A2b: uma troca pendente desta carteira ja tem a ordem (a antiga, ou a irma da 1inch do par): fica de fora, e o registro
        // pendente nunca e gravado por cima.
        let earlier = try Self.plan([pair], .both).networks.flatMap(\.records)
        #expect(earlier.count == 1)
        for books in [LimitOrderVenue.cow, .oneInch, .both] {
            let again = try Self.plan([pair, cow], books == .both ? .both : books, pending: earlier)
            #expect(again.skipped.first == RenewSkip(rowID: pair.id, reason: .renewalInProgress), "\(books)")
            #expect(!again.networks.flatMap(\.records).contains { $0.orderID == earlier[0].orderID }, "\(books)")
        }
        let single = try Self.plan([one], .oneInch).networks.flatMap(\.records)
        #expect(try Self.plan([one], .both, pending: single).skipped.map(\.reason) == [.renewalInProgress])
        // Pentest de 15/12/2026, F6: a troca pendente de OUTRA carteira com a mesma conta (a mesma semente importada duas vezes)
        // tambem segura a linha (a gravacao do lote a recusaria, e o lote inteiro parava). O app so passa as da mesma conta.
        let otherWallet = UUID()
        let foreign = single.map { record -> LimitRenewal in
            var other = LimitRenewal(orderID: record.orderID, walletID: otherWallet, chainID: record.chainID, sellAssetID: record.sellAssetID,
                                     buyAssetID: record.buyAssetID, amountIn: record.amountIn, minimumOut: record.minimumOut,
                                     validFor: record.validFor, expiresAt: record.expiresAt, venue: record.venue ?? .cow)
            other.replacement = record.replacement
            return other
        }
        let same = LimitReplacements.pendingSameAccount(foreign, wallet: Self.wallet) { wallet, chainID in wallet == otherWallet && chainID == Chain.base.id }
        #expect(same.count == foreign.count)
        #expect(try Self.plan([one], .both, pending: same).skipped.map(\.reason) == [.renewalInProgress])
        // A de outra conta: o app nao a passa (`sameAccount` falso), e a linha entra.
        let notSame = LimitReplacements.pendingSameAccount(foreign, wallet: Self.wallet) { _, _ in false }
        #expect(notSame.isEmpty)
        #expect(try Self.plan([one], .both, pending: notSame).skipped.isEmpty)
        // A3: o par ja nos dois livros com um livro so: fora, antes de qualquer cancelamento (a gemea na CoW teria o UID da que
        // sai; a gemea na 1inch so gastaria a taxa). Com as duas, entra.
        for books in [LimitOrderVenue.cow, .oneInch] {
            let plan = try Self.plan([pair], books)
            #expect(plan.skipped == [RenewSkip(rowID: pair.id, reason: .pairNeedsBoth)] && plan.networks.isEmpty, "\(books)")
        }
        #expect(try Self.plan([pair], .both).skipped.isEmpty)
        // O registro do lote leva a marca `batch` (o acerto por ordem igual nunca o tira, A8).
        #expect(earlier.allSatisfy { $0.replacement?.batch == true })
    }

    @Test("Varias redes: um lote por rede, cada um com a conta dele; a retomada monta os mesmos registros (a gravacao substitui, nunca duplica)")
    func networksAndResume() throws {
        let (cow, one, _) = try Self.rows()
        let account = try Self.account
        let other = try EVMTestAccounts.testAccount(on: .ethereum)
        let tokens = TokenRegistry.assets(on: .ethereum).filter { $0.kind != .native }
        let sell = try #require(tokens.first), buy = try #require(tokens.dropFirst().first)
        let expires = Self.whole(5 * 86_400)
        let owner = try EVMAddress(other.address)
        let ethUID = [UInt8](repeating: 0xE1, count: 32) + owner.bytes + withUnsafeBytes(of: UInt32(expires.timeIntervalSince1970).bigEndian, Array.init)
        let ethOrder = OpenOrder(id: Hex.encode(ethUID, prefix: true), chain: .ethereum, sellAssetID: sell.id, buyAssetID: buy.id,
                                 remainingSell: 5, minimumBuy: 7, expiresAt: expires, sources: 2, cancellations: [.offchain, .onchain], totalSell: 5)
        let rows: [OpenOrderRow] = [cow, .single(ethOrder), one]
        let support = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, LimitOrderPairSupport.open) })
        let now = Self.whole(0)
        let plan = RenewBatchPlanner.plan(rows: rows, books: .cow, walletID: Self.wallet, cold: false,
                                          accounts: [Chain.base.id: account, Chain.ethereum.id: other], pairSupport: support, now: now)
        #expect(plan.skipped.isEmpty && plan.networks.map(\.chain.id) == [Chain.base.id, Chain.ethereum.id], "\(plan.skipped)")
        #expect(plan.networks[1].account.address == other.address && plan.networks[1].creates.map(\.rowID) == [ethOrder.id])
        #expect(plan.networks[0].creates.count == 2 && plan.networks[0].cowCancels.flatMap { $0 }.count == 1)
        // A retomada (o app morreu antes de enviar): o mesmo plano, os mesmos registros, e a gravacao substitui.
        let again = RenewBatchPlanner.plan(rows: rows, books: .cow, walletID: Self.wallet, cold: false,
                                           accounts: [Chain.base.id: account, Chain.ethereum.id: other], pairSupport: support, now: now)
        #expect(again.networks.flatMap(\.records) == plan.networks.flatMap(\.records))
        var stored: [LimitRenewal] = []
        for record in plan.networks.flatMap(\.records) + again.networks.flatMap(\.records) {
            stored = try LimitReplacements.adding(record, to: stored) { _ in }
        }
        #expect(stored.count == plan.networks.flatMap(\.records).count)
    }

    // MARK: 5. A montagem (somas por spender, nonces, UIDs unicos) e o gas do lote

    @Test("Montagem: 3 CoW iguais com prova fora da cadeia; a primeira autoriza a soma, as outras sem transacao, UIDs diferentes; sem prova, fica de fora")
    func compose() async throws {
        let r = try await T.rig(balance: F.amount * 3)
        let validTo = UInt32(Self.whole(5 * 86_400).timeIntervalSince1970)
        var rows: [OpenOrderRow] = []
        var cancels: [String: CoWCancelReference] = [:]
        for fill in [UInt8(0xA1), 0xA2, 0xA3] {
            let uid = try T.uid(validTo: validTo, fill: fill)
            await r.cow.setStatus(try T.status(uid: uid, status: .cancelled, invalidated: true))
            rows.append(.single(Self.cowOrder(uid)))
            cancels[Hex.encode(uid, prefix: true).lowercased()] = CoWCancelReference(offchainUID: uid, acceptedAt: Date(timeIntervalSince1970: 1_000))
        }
        let network = try #require(try Self.plan(rows, .cow).networks.first)
        // A rede diz 7; a fila do app (os cancelamentos da 1inch ja transmitidos) segue ate 9.
        let queue = PendingNonceQueue(nextNonce: 9, pendingHashes: ["0x01", "0x02"])
        let result = await RenewBatchComposer.planCreates(network, engine: r.engine, walletID: Self.wallet, cowCancels: cancels, oneInchCancels: [:],
                                                          nonceQueue: queue, oneInchRecords: [])
        #expect(result.refused.isEmpty, "\(result.refused.map(\.reason))")
        #expect(result.planned.count == 3)
        let transactions = result.planned.map { RenewBatchComposer.evmTransactions($0.plan) }
        // So a primeira autoriza, a soma das tres, no nonce seguinte ao da fila.
        #expect(transactions[0].count == 1 && transactions[1].isEmpty && transactions[2].isEmpty)
        #expect(BigUInt(bigEndian: Array(transactions[0][0].data.suffix(32))) == F.amount * 3 && transactions[0][0].nonce == 9)
        #expect(Set(result.planned.compactMap(\.cowUID)).count == 3)
        #expect(Set(result.planned.compactMap(\.cowUID)).isDisjoint(with: cancels.keys))
        // O lote todo numa confirmacao so.
        let combined = try SigningPlan.limitOrderBatch(result.planned.map(\.plan))
        #expect(combined.transactions.count == result.planned.reduce(0) { $0 + $1.plan.transactions.count })
        // O gas: cabe ou nao no saldo nativo, somadas todas as transacoes.
        let needed = transactions.flatMap { $0 }.reduce(BigUInt()) { $0 + $1.maxExecutionCost + $1.value }
        try RenewBatchComposer.requireFees(result.planned.map(\.plan), nativeBalance: needed)
        #expect(throws: SendEngineError.message(RenewBatchComposer.feesExceedBalance)) {
            try RenewBatchComposer.requireFees(result.planned.map(\.plan), nativeBalance: needed - 1)
        }
        #expect(throws: SendEngineError.message(RenewBatchComposer.feesExceedBalance)) {
            try RenewBatchComposer.requireFees(result.planned.map(\.plan), nativeBalance: needed, l1PerTransaction: 1)
        }
        // Sem a prova de uma: ela fica de fora, e as outras sao montadas de novo com a soma sem ela.
        let first = try #require(rows.first?.lead.id.lowercased())
        var partial = cancels
        partial[first] = nil
        let less = await RenewBatchComposer.planCreates(network, engine: r.engine, walletID: Self.wallet, cowCancels: partial, oneInchCancels: [:],
                                                        nonceQueue: queue, oneInchRecords: [])
        #expect(less.refused.map(\.create.rowID) == [rows[0].id] && less.planned.count == 2)
        let approve = try #require(RenewBatchComposer.evmTransactions(less.planned[0].plan).first)
        #expect(BigUInt(bigEndian: Array(approve.data.suffix(32))) == F.amount * 2)
        // Uma das antigas ainda executou: so ela fica de fora (recusa certa), e as somas fecham sem ela.
        await r.cow.setStatus(try T.status(uid: try #require(Hex.decode(rows[1].lead.id)), status: .cancelled, invalidated: true, executedSell: 1))
        let executed = await RenewBatchComposer.planCreates(network, engine: r.engine, walletID: Self.wallet, cowCancels: cancels, oneInchCancels: [:],
                                                            nonceQueue: queue, oneInchRecords: [])
        #expect(executed.refused.map(\.create.rowID) == [rows[1].id] && executed.planned.count == 2)
    }

    @Test("Montagem na 1inch: a faixa repetida no lote nunca sai (a conferencia depois de montar)")
    func composeSlots() async throws {
        let r = try await T.rig(balance: F.amount * 2)
        let expires = Self.whole(5 * 86_400)
        // Duas ordens da CoW, gemeas novas na 1inch: o sorteio do teste devolve sempre a faixa 7.
        var rows: [OpenOrderRow] = []
        for fill in [UInt8(0xB1), 0xB2] {
            let uid = try T.uid(validTo: UInt32(expires.timeIntervalSince1970) + UInt32(fill), fill: fill)
            await r.cow.setStatuses([:])
            rows.append(.single(Self.cowOrder(uid)))
        }
        var statuses: [[UInt8]: CoWOrderStatus] = [:]
        for row in rows { let uid = try #require(Hex.decode(row.lead.id)); statuses[uid] = try T.status(uid: uid) }
        await r.cow.setStatuses(statuses)
        let network = try #require(try Self.plan(rows, .oneInch).networks.first)
        let result = await RenewBatchComposer.planCreates(network, engine: r.engine, walletID: Self.wallet, cowCancels: [:], oneInchCancels: [:],
                                                          nonceQueue: nil, oneInchRecords: [])
        let slots = result.planned.compactMap(\.oneInchSlot)
        #expect(Set(slots).count == slots.count)
        #expect(result.planned.count == 1 && result.refused.count == 1)
        // A faixa de um registro que o app ja tem tambem nunca sai.
        let known = await RenewBatchComposer.planCreates(network, engine: r.engine, walletID: Self.wallet, cowCancels: [:], oneInchCancels: [:],
                                                         nonceQueue: nil, oneInchRecords: [], knownSlots: [7])
        #expect(known.planned.isEmpty)
    }

    // MARK: 6. O envio

    actor Book {
        var submitted: [Int] = []
        var answers: [Int: [RenewSendAttempt]] = [:]
        var present: [Int: [String]??] = [:]
        var waits: [Duration] = []
        func set(_ index: Int, _ list: [RenewSendAttempt]) { answers[index] = list }
        func setPresent(_ index: Int, _ value: [String]??) { present[index] = value }
        func submit(_ index: Int) -> RenewSendAttempt {
            submitted.append(index)
            guard var list = answers[index], !list.isEmpty else { return .sent(["id\(index)"]) }
            let first = list.removeFirst()
            answers[index] = list
            return first
        }
        func isThere(_ index: Int) -> [String]?? { present[index] ?? .some(nil) }
        func slept(_ duration: Duration) { waits.append(duration) }
    }

    static func send(_ book: Book, count: Int, attempted: Set<Int> = []) async -> RenewBatchSendReport {
        await RenewBatchSender.send(count: count, attempted: attempted, sleep: { await book.slept($0) },
                                    present: { await book.isThere($0) }, submit: { await book.submit($0) })
    }

    @Test("Envio: a recusa no meio segue para a seguinte; a incerta para tudo; o 429 espera e confere antes de reenviar")
    func sending() async throws {
        let book = Book()
        await book.set(1, [.refused("saldo")])
        var report = await Self.send(book, count: 4)
        #expect(report.outcomes == [.sent(["id0"]), .refused("saldo"), .sent(["id2"]), .sent(["id3"])])
        // A incerta no meio: as seguintes nao vao (nada sai depois de um buraco).
        let stop = Book()
        await stop.set(1, [.uncertain("sem resposta")])
        report = await Self.send(stop, count: 4)
        #expect(report.outcomes == [.sent(["id0"]), .uncertain("sem resposta"), .notTried, .notTried])
        #expect(await stop.submitted == [0, 1])
        // O 429: espera, confere que nao esta la, e envia de novo; se estiver, conta como enviada sem reenviar.
        let calm = Book()
        await calm.set(0, [.rateLimited, .rateLimited])
        await calm.set(1, [.rateLimited])
        await calm.setPresent(1, .some(["ja-la"]))
        report = await Self.send(calm, count: 2)
        #expect(report.outcomes == [.sent(["id0"]), .sent(["ja-la"])])
        #expect(await calm.submitted == [0, 0, 0, 1])
        let waits = await calm.waits
        #expect(waits.contains(.seconds(2)) && waits.contains(.seconds(4)))
        // O 429 sem fim: espera (auditoria 2 de 17/12/2026, item 2: ate `rateLimitPatience`, esperas que dobram ate 60 s,
        // conferindo a presenca antes de cada reenvio), e so entao para, sem contar como enviada nem como incerta.
        let forever = Book()
        await forever.set(0, Array(repeating: .rateLimited, count: 100))
        report = await Self.send(forever, count: 2)
        let tries = await forever.submitted.count
        let waited = await forever.waits.filter { $0 != RenewBatchSender.spacing }.reduce(Duration.zero, +)
        #expect(report.outcomes == [.notTried, .notTried] && tries == 15)
        #expect(waited >= RenewBatchSender.rateLimitPatience && waited < RenewBatchSender.rateLimitPatience + RenewBatchSender.rateLimitMaxWait)
        #expect(await forever.waits.max() == RenewBatchSender.rateLimitMaxWait)
        let silent = Book()
        await silent.set(0, [.rateLimited])
        await silent.setPresent(0, .none)
        report = await Self.send(silent, count: 1)
        let silentTries = await silent.submitted
        #expect(report.outcomes == [.uncertain(nil)] && silentTries == [0])
    }

    @Test("Retomada depois de o app morrer: a que ja tinha ido nao vai de novo; a que nao esta no livro vai; sem resposta, para")
    func resume() async throws {
        let book = Book()
        await book.set(2, [.uncertain(nil)])
        let first = await Self.send(book, count: 4)
        #expect(first.sent == [0, 1] && first.uncertain == [2] && first.notTried == [3])
        // A retomada: 0 e 1 ja estao no livro; a 2 nao chegou; a 3 nunca foi.
        let again = Book()
        await again.setPresent(0, .some(["id0"]))
        await again.setPresent(1, .some(["id1"]))
        let second = await Self.send(again, count: 4, attempted: [0, 1, 2])
        #expect(second.outcomes == [.sent(["id0"]), .sent(["id1"]), .sent(["id2"]), .sent(["id3"])])
        #expect(await again.submitted == [2, 3])
        // A retomada de novo: tudo ja esta la, nada e enviado.
        let third = Book()
        for index in 0..<4 { await third.setPresent(index, .some(["id\(index)"])) }
        _ = await Self.send(third, count: 4, attempted: [0, 1, 2, 3])
        #expect(await third.submitted.isEmpty)
    }
}
