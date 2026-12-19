@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// The fifth audit round of 17/12/2026 on the Kit (L-3, L-4, INFO 1 and INFO 2; L-2 is in `AuditRound4Tests.resendRejectionAsksTheBook`).
@Suite("Auditoria 5 de 17/12/2026: o par zerar e autorizar, a rede privada e o reenvio", .oneInchOn)
struct AuditRound5Tests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests
    typealias A3 = AuditRound3Tests

    static let token = try! EVMAddress("0xfde4C96c8593536E31F229EA8f37b2ADa2699bb2")

    static func approve(_ spender: EVMAddress, _ amount: BigUInt, nonce: UInt64, token: EVMAddress = token) throws -> EVMTransaction {
        let account = try EVMAccount(path: EVMTestAccounts.path, publicKey: EVMTestAccounts.testAccount(on: .base).publicKey)
        return try EVMTransaction(chain: .base, account: account, nonce: nonce, fee: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 10),
                                  gasLimit: 60_000, to: token, value: 0, data: ERC20.approve(spender: spender, amount: amount))
    }

    static func ordered(_ transactions: [EVMTransaction]) throws -> [(EVMTransaction, SignedTransaction)] {
        let plan = SigningPlan(walletID: UUID(), chain: .base, review: PlanReview(kind: .swap, title: "", lines: []), transactions: transactions)
        return try EVMEngineSupport.pairs(try EVMTestAccounts.sign(plan), transactions)
    }

    /// The Base reader with the recorded chain id; `refuse` is the raw transaction no operator takes: the connection drops
    /// (`offline`, the fate unknown), or, with `definitely`, every operator answers that the account lacks the funds.
    /// `definitely`: every operator refuses `refuse` with `refusal` (by default, a reason that proves the bytes never land on any
    /// node: the signature; re-audit of the bridge of 19/12/2026, `EVMEngineSupport.provedNotSent`).
    static func reader(refusing refuse: SignedTransaction? = nil, definitely: Bool = false,
                       refusal: String = "invalid sender") throws -> EVMReader {
        let transport = try H.baseTransport()
        let refused = refuse.map { Hex.encode($0.raw, prefix: true).lowercased() }
        transport.prepend { call in
            if call.method == "eth_sendRawTransaction", let refused, (call.params.first as? String)?.lowercased() == refused {
                guard definitely else { throw HTTPClient.Failure.offline }
                return Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"\#(refusal)"}}"#.utf8)
            }
            return nil
        }
        return EVMReader(transport: transport, rpc: [Chain.base.id: testProviders("a", "b", "c")], history: [:],
                         privateRelays: testProviders("relay1", "relay2"))
    }

    actor Gate {
        var opened = 0
        let open: Int
        init(open: Int) { self.open = open }
        func pass() -> Bool {
            opened += 1
            return opened <= open
        }
    }

    // MARK: L-3

    @Test("L-3: approve(0) seguido de approve(N) ao mesmo livro, no nonce seguinte, e um passo so; o resto nao")
    func resetPairIsOneStep() throws {
        let relayer = CoWProtocol.vaultRelayer, router = OneInchProtocol.router
        let reset = try Self.approve(relayer, 0, nonce: 5)
        #expect(EVMEngineSupport.completesReset(try Self.approve(relayer, 7, nonce: 6), after: reset))
        #expect(EVMEngineSupport.completesReset(try Self.approve(router, 7, nonce: 6), after: try Self.approve(router, 0, nonce: 5)))
        // Not after nothing, another nonce, another spender, another token, a zero set, or a set that is not after a reset.
        #expect(!EVMEngineSupport.completesReset(try Self.approve(relayer, 7, nonce: 6), after: nil))
        #expect(!EVMEngineSupport.completesReset(try Self.approve(relayer, 7, nonce: 7), after: reset))
        #expect(!EVMEngineSupport.completesReset(try Self.approve(router, 7, nonce: 6), after: reset))
        #expect(!EVMEngineSupport.completesReset(try Self.approve(relayer, 7, nonce: 6, token: F.usdcToken.contract), after: reset))
        #expect(!EVMEngineSupport.completesReset(try Self.approve(relayer, 0, nonce: 6), after: reset))
        #expect(!EVMEngineSupport.completesReset(try Self.approve(relayer, 7, nonce: 6), after: try Self.approve(relayer, 3, nonce: 5)))
        // A swap router left at zero stops no open order: the gates stay as they were there.
        let swapRouter = EVMTestAccounts.binance14
        #expect(!EVMEngineSupport.completesReset(try Self.approve(swapRouter, 7, nonce: 6), after: try Self.approve(swapRouter, 0, nonce: 5)))
    }

    @Test("L-3: a trava entre o zerar e o autorizar nao separa os dois; a transacao seguinte para")
    func gateClosedBetweenResetAndSet() async throws {
        let relayer = CoWProtocol.vaultRelayer
        let ordered = try Self.ordered([try Self.approve(relayer, 0, nonce: 5), try Self.approve(relayer, 7, nonce: 6),
                                        try Self.approve(relayer, 0, nonce: 7)])
        let reader = try Self.reader()
        // The session check: open once (the reset), then locked. The batch check: the same.
        let gate = Gate(open: 1), post = Gate(open: 1)
        do {
            _ = try await EVMEngineSupport.broadcast(ordered, chain: .base, route: .publicMempool, reader: reader,
                                                     gate: { await gate.pass() }, mayPost: { await post.pass() })
            Issue.record("a terceira saiu travada")
        } catch let stopped as EVMBroadcastStopped {
            #expect(stopped.sent.count == 2 && stopped.unsent == [ordered[2].1.id])
        }
        let gates = await gate.opened, posts = await post.opened
        #expect(gates == 2 && posts == 1)

        // The batch check alone closing between the two: the set still goes.
        let alone = Gate(open: 1)
        let ids = try await EVMEngineSupport.broadcast(Array(ordered.prefix(2)), chain: .base, route: .publicMempool, reader: reader,
                                                       mayPost: { await alone.pass() })
        #expect(ids.count == 2)

        // Without the pair (two resets in a row) the lock stops at the second, as before.
        let plain = try Self.ordered([try Self.approve(relayer, 0, nonce: 5), try Self.approve(relayer, 0, nonce: 6)])
        await #expect(throws: EVMBroadcastStopped.self) {
            _ = try await EVMEngineSupport.broadcast(plain, chain: .base, route: .publicMempool, reader: reader, gate: { await Gate(open: 0).pass() })
        }
    }

    @Test("L-3: no reenvio, o zerar que ja confirmou faz o autorizar seguir sem as travas")
    func landedResetCarriesTheSet() async throws {
        let relayer = CoWProtocol.vaultRelayer
        let reset = try Self.approve(relayer, 0, nonce: 5)
        let set = try Self.ordered([try Self.approve(relayer, 7, nonce: 6)])
        let reader = try Self.reader()
        let ids = try await EVMEngineSupport.broadcast(set, chain: .base, route: .publicMempool, reader: reader,
                                                       gate: { false }, mayPost: { false }, landed: reset)
        #expect(ids.count == 1)
        // Without the landed reset: the lock stops it.
        await #expect(throws: EVMBroadcastStopped.self) {
            _ = try await EVMEngineSupport.broadcast(set, chain: .base, route: .publicMempool, reader: reader, gate: { false })
        }
    }

    @Test("A-I1: o zerar que uma tentativa anterior ja entregou leva o par sem as travas; o que nunca saiu para na trava")
    func handedResetSkipsTheGates() async throws {
        let relayer = CoWProtocol.vaultRelayer
        let ordered = try Self.ordered([try Self.approve(relayer, 0, nonce: 5), try Self.approve(relayer, 7, nonce: 6)])
        let reader = try Self.reader()
        let ledger = EVMBroadcastLedger()
        // Nenhuma tentativa antes: a trava segura o zerar.
        await #expect(throws: EVMBroadcastStopped.self) {
            _ = try await EVMEngineSupport.broadcast(ordered, chain: .base, route: .publicMempool, reader: reader,
                                                     gate: { false }, mayPost: { false }, ledger: ledger)
        }
        // A tentativa anterior entregou o zerar: o reenvio do par sai inteiro, mesmo com a trava fechada.
        await ledger.note(ordered[0].1.id)
        let ids = try await EVMEngineSupport.broadcast(ordered, chain: .base, route: .publicMempool, reader: reader,
                                                       gate: { false }, mayPost: { false }, ledger: ledger)
        #expect(ids.count == 2)
        // O zerar entregue antes seguido de uma transacao que nao completa o par (outro token): a trava segura as duas.
        let other = try Self.ordered([try Self.approve(relayer, 0, nonce: 5), try Self.approve(relayer, 7, nonce: 6, token: F.usdcToken.contract)])
        let otherLedger = EVMBroadcastLedger()
        await otherLedger.note(other[0].1.id)
        await #expect(throws: EVMBroadcastStopped.self) {
            _ = try await EVMEngineSupport.broadcast(other, chain: .base, route: .publicMempool, reader: reader,
                                                     gate: { false }, ledger: otherLedger)
        }
    }

    @Test("L-3, A-I2 e F1: o autorizar recusado com prova depois do zerar diz que a autorizacao ficou zerada; sem prova, que pode ter ficado")
    func failedSetSaysAllowanceIsZero() async throws {
        let relayer = CoWProtocol.vaultRelayer
        let ordered = try Self.ordered([try Self.approve(relayer, 0, nonce: 5), try Self.approve(relayer, 7, nonce: 6)])
        // A conexao caiu no autorizar: ele pode ter saido, e a autorizacao pode nao estar zerada. Nunca "ficou zerada", e sim
        // "pode ter ficado zerada" (auditoria final de 19/12/2026, F1).
        let unsure = try Self.reader(refusing: ordered[1].1)
        await #expect(throws: EVMEngineFailure.allowanceResetUnconfirmed) {
            _ = try await EVMEngineSupport.broadcast(ordered, chain: .base, route: .publicMempool, reader: unsure)
        }
        await #expect(throws: EVMEngineFailure.allowanceResetUnconfirmed) {
            _ = try await EVMEngineSupport.broadcast([ordered[1]], chain: .base, route: .publicMempool, reader: unsure, landed: ordered[0].0)
        }
        #expect(!EVMEngineSupport.provedNotSent(ReaderError.broadcastRejected(.underpriced, code: "-32000")))
        #expect(EVMEngineSupport.provedNotSent(ReaderError.broadcastRejected(.invalidSignature, code: "-32000")))
        #expect(EVMEngineSupport.provedNotSent(HTTPClient.Failure.status(429)))
        #expect(!EVMEngineSupport.provedNotSent(HTTPClient.Failure.timeout) && !EVMEngineSupport.provedNotSent(HTTPClient.Failure.offline))
        // Re-auditoria da ponte de 19/12/2026 (pre-existente): todo operador que respondeu deu o erro de um gateway (o autorizar
        // pode ter sido repassado e entrar), ou um motivo que depende do no (sem saldo, taxa baixa): nunca "ficou zerada". F1: e
        // o texto diz que pode ter ficado, com as ordens abertas paradas se ficou.
        for refusal in ["internal error: upstream request timeout", "insufficient funds for gas * price + value", "transaction underpriced"] {
            let gateway = try Self.reader(refusing: ordered[1].1, definitely: true, refusal: refusal)
            await #expect(throws: EVMEngineFailure.allowanceResetUnconfirmed) {
                _ = try await EVMEngineSupport.broadcast(ordered, chain: .base, route: .publicMempool, reader: gateway)
            }
            await #expect(throws: EVMEngineFailure.allowanceResetUnconfirmed) {
                _ = try await EVMEngineSupport.broadcast([ordered[1]], chain: .base, route: .publicMempool, reader: gateway, landed: ordered[0].0)
            }
        }
        // O lote parcial que nao e o zerar de um livro de ordens (outro spender): o texto generico, sem falar da autorizacao.
        let other = try EVMAddress("0x1111111111111111111111111111111111111111")
        let plain = try Self.ordered([try Self.approve(other, 0, nonce: 5), try Self.approve(other, 7, nonce: 6)])
        #expect(!EVMEngineSupport.completesReset(plain[1].0, after: plain[0].0))
        let plainGateway = try Self.reader(refusing: plain[1].1, definitely: true, refusal: "internal error: upstream request timeout")
        await #expect(throws: EVMEngineFailure.partialBroadcast) {
            _ = try await EVMEngineSupport.broadcast(plain, chain: .base, route: .publicMempool, reader: plainGateway)
        }
        // Todos os operadores recusaram o autorizar por um motivo que vale em qualquer no: a autorizacao ficou zerada, com certeza.
        let reader = try Self.reader(refusing: ordered[1].1, definitely: true)
        await #expect(throws: EVMEngineFailure.allowanceResetOnly) {
            _ = try await EVMEngineSupport.broadcast(ordered, chain: .base, route: .publicMempool, reader: reader)
        }
        // The reset landed in an earlier attempt and only the set goes now: the same.
        await #expect(throws: EVMEngineFailure.allowanceResetOnly) {
            _ = try await EVMEngineSupport.broadcast([ordered[1]], chain: .base, route: .publicMempool, reader: reader, landed: ordered[0].0)
        }
        guard case .message(let text) = EVMEngineMessages.userFacing(EVMEngineFailure.allowanceResetOnly, .submit, chain: .base) else {
            Issue.record("sem mensagem")
            return
        }
        #expect(text.contains("zerada") && !text.contains("—") && !text.contains("–") && !text.contains("0x"))
        #expect(text != EVMEngineMessages.specific(EVMEngineFailure.partialBroadcast, chain: .base))
        guard case .message(let maybe) = EVMEngineMessages.userFacing(EVMEngineFailure.allowanceResetUnconfirmed, .submit, chain: .base) else {
            Issue.record("sem mensagem")
            return
        }
        #expect(maybe.contains("pode ter ficado zerada") && maybe.contains("ordens abertas") && maybe.contains("Atividade"))
        #expect(maybe != text && maybe != EVMEngineMessages.specific(EVMEngineFailure.partialBroadcast, chain: .base))
    }

    /// The Base reader where the first operator that gets `refuse` answers that the account lacks the funds and every other
    /// one drops the connection: one refusal, one silence.
    static func halfSilentReader(refusing refuse: SignedTransaction) throws -> EVMReader {
        let transport = try H.baseTransport()
        let refused = Hex.encode(refuse.raw, prefix: true).lowercased()
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var used = false
            func take() -> Bool { lock.withLock { defer { used = true }; return !used } }
        }
        let once = Once()
        transport.prepend { call in
            guard call.method == "eth_sendRawTransaction", (call.params.first as? String)?.lowercased() == refused else { return nil }
            guard once.take() else { throw HTTPClient.Failure.offline }
            return Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"insufficient funds for gas * price + value"}}"#.utf8)
        }
        return EVMReader(transport: transport, rpc: [Chain.base.id: testProviders("a", "b", "c")], history: [:],
                         privateRelays: testProviders("relay1", "relay2"))
    }

    @Test("Auditoria de 17/12/2026, L3: um operador recusou o autorizar e outro ficou em silencio: nunca 'ficou zerada'")
    func refusedWithSilenceIsNotDefinite() async throws {
        let relayer = CoWProtocol.vaultRelayer
        let ordered = try Self.ordered([try Self.approve(relayer, 0, nonce: 5), try Self.approve(relayer, 7, nonce: 6)])
        // The silent operator may have passed the set on: the fate is unknown, and the owner goes to the Activity, told that
        // the allowance may be zero (final audit, F1).
        await #expect(throws: EVMEngineFailure.allowanceResetUnconfirmed) {
            _ = try await EVMEngineSupport.broadcast(ordered, chain: .base, route: .publicMempool,
                                                     reader: try Self.halfSilentReader(refusing: ordered[1].1))
        }
        await #expect(throws: EVMEngineFailure.allowanceResetUnconfirmed) {
            _ = try await EVMEngineSupport.broadcast([ordered[1]], chain: .base, route: .publicMempool,
                                                     reader: try Self.halfSilentReader(refusing: ordered[1].1), landed: ordered[0].0)
        }
        #expect(!EVMEngineSupport.provedNotSent(BroadcastUnanswered(reason: .insufficientFunds, code: "-32000")))
        // Info c (same audit): the first transaction refused with another operator silent stays `BroadcastUnanswered`, and the
        // text never says nothing was debited (before, the refusal itself: "Nada foi debitado" on the unsure screen).
        let single = try Self.ordered([try Self.approve(relayer, 7, nonce: 5)])
        await #expect(throws: BroadcastUnanswered(reason: .insufficientFunds, code: "-32000")) {
            _ = try await EVMEngineSupport.broadcast(single, chain: .base, route: .publicMempool,
                                                     reader: try Self.halfSilentReader(refusing: single[0].1))
        }
        guard case .message(let silentText) = EVMEngineMessages.userFacing(BroadcastUnanswered(reason: .insufficientFunds, code: "-32000"),
                                                                            .submit, chain: .base) else {
            Issue.record("sem mensagem")
            return
        }
        #expect(silentText == BroadcastUnansweredText.text(.insufficientFunds) && !silentText.contains("Nada foi debitado"))
        // Every operator refused: the refusal itself, with its reason, as before.
        await #expect(throws: ReaderError.broadcastRejected(.insufficientFunds, code: "-32000")) {
            _ = try await EVMEngineSupport.broadcast(single, chain: .base, route: .publicMempool,
                                                     reader: try Self.reader(refusing: single[0].1, definitely: true,
                                                                             refusal: "insufficient funds for gas * price + value"))
        }
        // The plain broadcast keeps the refusal too; the silence-aware one says the other operator was silent.
        await #expect(throws: ReaderError.broadcastRejected(.insufficientFunds, code: "-32000")) {
            _ = try await Self.halfSilentReader(refusing: single[0].1).broadcast(single[0].1, chain: .base)
        }
        await #expect(throws: BroadcastUnanswered.self) {
            _ = try await Self.halfSilentReader(refusing: single[0].1).broadcastTellingSilence(single[0].1, chain: .base)
        }
    }

    // MARK: L-4

    @Test("L-4: na rede sem fila publica (Base e as outras de rota privada), nunca 'desconhecida'")
    func privateOrderflowNeverUnknown() async throws {
        // Every operator answers: no receipt, no such transaction. The receipt alone says "unknown"; the chain never does.
        let transport = try H.baseTransport()
        transport.prepend { call in
            ["eth_getTransactionReceipt", "eth_getTransactionByHash"].contains(call.method ?? "") ? EVMFixtures.result("null") : nil
        }
        let engine = E.engine(state: FakeTradeChain(tokenBalance: F.amount), oneInch: FakeOneInch(), transport: transport)
        let tx = "0x" + String(repeating: "e8", count: 32)
        let account = try EVMTestAccounts.testAccount(on: .base)
        #expect(EVMTradeEngine.cancellationRoute(.base) == .publicMempool)
        #expect(await engine.transactionUnknown(tx))
        #expect(!(await engine.transactionUnknown(tx, from: account.address)))
        for chain in Chain.all where chain.evmChainID.map(EVMTradeEngine.privateOrderflowChainIDs.contains) == true {
            guard let other = EVMTradeEngine(chain: chain, services: engine.services) else { continue }
            #expect(!(await other.transactionUnknown(tx, from: account.address)), "\(chain.id)")
        }
    }

    // MARK: INFO 1

    @Test("INFO 1: a troca travada no 'Enviar de novo', com transmissao anterior, diz que pode ter saido")
    func lockedSwapResendMayHaveGone() async throws {
        let engine = try A3.engine()
        let transactions = [try Self.approve(EVMTestAccounts.binance14, 7, nonce: 5), try Self.approve(EVMTestAccounts.binance14, 8, nonce: 6)]
        let plan = SigningPlan(walletID: UUID(), chain: .base, review: PlanReview(kind: .swap, title: "", lines: []), transactions: transactions)
        let signed = try EVMTestAccounts.sign(plan)
        func notes() async throws -> [String] {
            do {
                _ = try await engine.submitSwap(signed, plan: plan, stillSameSession: { false })
                Issue.record("saiu travada")
                return []
            } catch let refused as TradeRefusedForSure {
                #expect(refused.sessionChanged && refused.reason == EVMTradeEngine.lockedSwap)
                return refused.notes
            }
        }
        #expect(!(try await notes()).contains(EVMTradeEngine.swapMayHaveGone))
        await engine.services.broadcastLedger.note(signed[0].id)
        #expect(try await notes().contains(EVMTradeEngine.swapMayHaveGone))
        #expect(!EVMTradeEngine.swapMayHaveGone.contains("—") && !EVMTradeEngine.swapMayHaveGone.contains("–"))
    }

    @Test("INFO 1: a ordem da CoW ja enviada e travada antes do livro no reenvio e incerta, nunca 'nada saiu'")
    func lockedResendBeforeBookIsUncertain() async throws {
        let engine = H.engine(state: FakeTradeChain(allowance: F.amount), sources: [], transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(try EVMLimitOrderTests.request())
        try #require(plan.transactions.count == 1)
        let signed = try EVMTestAccounts.sign(plan)
        func submit() async throws {
            _ = try await engine.submit(signed, plan: plan, oneInchGate: { true }, stillSameSession: { false }, progress: { _ in }, stop: nil)
        }
        await #expect(throws: TradeRefusedForSure.self) { try await submit() }
        await engine.services.pendingOrders.markOrderSent(plan.id)
        do {
            try await submit()
            Issue.record("saiu travada")
        } catch let uncertain as TradeSubmissionUncertain {
            #expect(uncertain.signedOrder != nil)
        }
    }

    // MARK: INFO 2

    @Test("INFO 2: a metade da CoW do par com cowSent e reenvio, mesmo com a entrada dela sem a marca")
    func pairCoWHalfResend() async throws {
        let engine = H.engine(state: FakeTradeChain(allowance: F.amount), sources: [], transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(try EVMLimitOrderTests.request())
        let signed = try EVMTestAccounts.sign(plan)
        // Called the way the pair calls it: the CoW entry has no mark, the pair's own entry does.
        #expect(await engine.services.pendingOrders.entry(plan.id)?.orderSent == false)
        await #expect(throws: TradeRefusedForSure.self) {
            _ = try await engine.submitLimitOrder(signed, plan: plan, stillSameSession: { false }, resend: false)
        }
        await #expect(throws: TradeSubmissionUncertain.self) {
            _ = try await engine.submitLimitOrder(signed, plan: plan, stillSameSession: { false }, resend: true)
        }
    }
}
