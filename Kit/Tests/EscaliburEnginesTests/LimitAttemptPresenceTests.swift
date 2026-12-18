@testable import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburEngines

/// Auditoria de 17/12/2026, M2: a edicao no XRP Ledger e na Stellar nao anotava tentativa nenhuma, e a primeira que entrou na
/// rede (a resposta perdida, o app fechado) nunca era vista: "Criar de novo" punha uma segunda oferta (o dobro vendido). Agora a
/// tentativa e o hash da transacao que cria a oferta, com o limite de tempo dela, e cada rede diz se ela entrou, se nao entra
/// mais, ou se ainda nao se sabe.
@Suite("Edicao no XRP Ledger e na Stellar: a tentativa pela transacao")
struct LimitAttemptPresenceTests {
    typealias N = XRPLTestNetwork
    typealias X = XRPLTradeTests
    typealias S = StellarEngineTests
    typealias ST = StellarTradeTests

    static let hashA = String(repeating: "ab", count: 32)

    @Test("O id da tentativa: ida e volta, e nada que nao seja uma tentativa desta rede passa")
    func attemptID() throws {
        let attempt = try #require(LimitAttemptTransaction(chainID: "xrpl", hash: "0x" + Self.hashA.uppercased(), bound: 77))
        #expect(attempt.id == "tx:xrpl:\(Self.hashA):77")
        #expect(LimitAttemptTransaction(id: attempt.id) == attempt)
        #expect(LimitAttemptTransaction(chainID: "xrpl", hash: "abcd", bound: 77) == nil)
        #expect(LimitAttemptTransaction(chainID: "xrpl", hash: Self.hashA, bound: 0) == nil)
        #expect(LimitAttemptTransaction(id: "0x" + Self.hashA) == nil)
        #expect(LimitAttemptTransaction(id: "12345") == nil)
        #expect(LimitAttemptTransaction.all([attempt.id], chainID: "stellar") == nil)
        #expect(LimitAttemptTransaction.all([attempt.id, "12345"], chainID: "xrpl") == nil)
        #expect(LimitAttemptTransaction.all([], chainID: "xrpl") == nil)
        #expect(LimitAttemptTransaction.combine([.absent, .exists]) == .exists)
        #expect(LimitAttemptTransaction.combine([.absent, .unknown]) == .unknown)
        #expect(LimitAttemptTransaction.combine([.absent, .absent]) == .absent)
        // F5: o formato novo (com o `Sequence`) e o de antes (sem ele) sao lidos; o de antes fica igual.
        let withSequence = try #require(LimitAttemptTransaction(chainID: "xrpl", hash: Self.hashA, bound: 77, sequence: 568_912))
        #expect(withSequence.id == "tx:xrpl:\(Self.hashA):77:568912")
        #expect(LimitAttemptTransaction(id: withSequence.id) == withSequence)
        #expect(LimitAttemptTransaction(id: "tx:xrpl:\(Self.hashA):77")?.sequence == nil)
        #expect(LimitAttemptTransaction(id: "tx:xrpl:\(Self.hashA):77:x") == nil)
        #expect(LimitAttemptTransaction(id: "tx:xrpl:\(Self.hashA):77:0") == nil)
        #expect(LimitAttemptTransaction(id: "tx:xrpl:\(Self.hashA):77:1:2") == nil)
    }

    /// F5: a rede de mentira com o dono de historico podado: o `tx` do clio diz "nao achada, busca completa", o do rippled
    /// (podado) so "nao achada", para sempre. `landed`: o hash que o clio mostra validado. `clioSequence`: o `Sequence` que o
    /// clio da para a conta (nil: o gravado, igual ao do rippled).
    static func pruned(landed: String? = nil, clioSequence: UInt32? = nil) throws -> FakeRPC {
        let fake = try N.fake()
        let expired = try EngineFixture.data("xrpl", "tx-nao-achado.json")
        let validated = try EngineFixture.data("xrpl", "tx-validado.json")
        fake.on("tx") { host, params in
            if host.hasPrefix("clio") {
                return params["transaction"] as? String == landed ? validated : expired
            }
            return Data(#"{"result":{"error":"txnNotFound","status":"error"}}"#.utf8)
        }
        if let clioSequence {
            let rippled = try EngineFixture.data("xrpl", "account_info-dono-rippled.json")
            let clio = String(decoding: try EngineFixture.data("xrpl", "account_info-dono-clio.json"), as: UTF8.self)
                .replacingOccurrences(of: "\"Sequence\":\(N.ownerSequence)", with: "\"Sequence\":\(clioSequence)")
            fake.on("account_info") { host, params in
                guard params["account"] as? String == N.owner else { return nil }
                return host.hasPrefix("clio") ? Data(clio.utf8) : rippled
            }
        }
        return fake
    }

    @Test("F5: XRP Ledger com um dono de historico podado: a conta num ledger validado depois do LastLedgerSequence prova a ausencia")
    func xrplAbsenceBySequence() async throws {
        let account = TestAccounts.xrpl
        #expect(account.address == N.owner)
        let before = N.ledger - 10
        // Nunca entrou, com o dono podado: o `Sequence` da conta (568912) ainda nao passou do da transacao. Nao existe.
        let neverLanded = try #require(LimitAttemptTransaction(chainID: "xrpl", hash: Self.hashA, bound: UInt64(before), sequence: N.ownerSequence))
        let engine = try X.engine(try Self.pruned())
        #expect(await engine.orderPresence(ids: [neverLanded.id], account: account, oneInchRecords: []) == .absent)
        // O mesmo, com o `Sequence` da transacao acima do da conta (o numero nunca foi usado): nao existe.
        let ahead = try #require(LimitAttemptTransaction(chainID: "xrpl", hash: Self.hashA, bound: UInt64(before), sequence: N.ownerSequence + 3))
        #expect(await engine.orderPresence(ids: [ahead.id], account: account, oneInchRecords: []) == .absent)
        // O id de antes (sem o `Sequence`), na mesma rede: como antes, nao se sabe.
        let old = try #require(LimitAttemptTransaction(chainID: "xrpl", hash: Self.hashA, bound: UInt64(before)))
        #expect(await engine.orderPresence(ids: [old.id], account: account, oneInchRecords: []) == .unknown)
        // Entrou: o dono com historico a mostra validada (o podado nao), e a resposta e "existe", nunca a ausencia.
        let landed = try #require(LimitAttemptTransaction(chainID: "xrpl", hash: N.validatedTx, bound: UInt64(N.ledger), sequence: N.ownerSequence - 1))
        let landedEngine = try X.engine(try Self.pruned(landed: N.validatedTx))
        #expect(await landedEngine.orderPresence(ids: [landed.id], account: account, oneInchRecords: []) != .absent)
        let fullHistory = try X.engine(try N.fake())
        #expect(await fullHistory.orderPresence(ids: [landed.id], account: account, oneInchRecords: []) == .exists)
        // O `Sequence` da transacao ja foi consumido (por esta ou por outra) e nenhum historico responde: nada se conclui.
        let consumed = try #require(LimitAttemptTransaction(chainID: "xrpl", hash: Self.hashA, bound: UInt64(before), sequence: N.ownerSequence - 1))
        #expect(await engine.orderPresence(ids: [consumed.id], account: account, oneInchRecords: []) == .unknown)
        // O ledger validado ainda nao passou do LastLedgerSequence: a transacao ainda pode entrar.
        let open = try #require(LimitAttemptTransaction(chainID: "xrpl", hash: Self.hashA, bound: UInt64(N.ledger), sequence: N.ownerSequence))
        #expect(await engine.orderPresence(ids: [open.id], account: account, oneInchRecords: []) == .unknown)
        let later = try #require(LimitAttemptTransaction(chainID: "xrpl", hash: Self.hashA, bound: UInt64(N.ledger + 5), sequence: N.ownerSequence))
        #expect(await engine.orderPresence(ids: [later.id], account: account, oneInchRecords: []) == .unknown)
        // Os dois donos discordam do `Sequence` no mesmo ledger: nada se conclui.
        let split = try X.engine(try Self.pruned(clioSequence: N.ownerSequence + 1))
        #expect(await split.orderPresence(ids: [neverLanded.id], account: account, oneInchRecords: []) == .unknown)
        // A conta sem leitura (nenhum dono responde `account_info`): nada se conclui.
        let silent = try Self.pruned()
        silent.on("account_info") { _, _ in nil }
        let unread = try X.engine(silent)
        #expect(await unread.orderPresence(ids: [neverLanded.id], account: account, oneInchRecords: []) == .unknown)
    }

    @Test("Auditoria 6, I8: a prova pelo Sequence so com o ledger_index e o validated dos dois donos; sem eles, nao se sabe")
    func sequenceProofNeedsLedgerAndValidated() async throws {
        let account = TestAccounts.xrpl
        let neverLanded = try #require(LimitAttemptTransaction(chainID: "xrpl", hash: Self.hashA, bound: UInt64(N.ledger - 10), sequence: N.ownerSequence))
        /// Um dos donos (o clio) responde o `account_info` mexido; o outro, o gravado.
        func engine(_ edit: @escaping @Sendable (String) -> String) throws -> XRPLTradeEngine {
            let fake = try Self.pruned()
            let rippled = try EngineFixture.data("xrpl", "account_info-dono-rippled.json")
            let clio = edit(String(decoding: try EngineFixture.data("xrpl", "account_info-dono-clio.json"), as: UTF8.self))
            #expect(clio != String(decoding: try EngineFixture.data("xrpl", "account_info-dono-clio.json"), as: UTF8.self))
            fake.on("account_info") { host, params in
                guard params["account"] as? String == N.owner else { return nil }
                return host.hasPrefix("clio") ? Data(clio.utf8) : rippled
            }
            return try X.engine(fake)
        }
        // A referencia: com os dois completos, a ausencia se prova.
        let complete = try X.engine(try Self.pruned())
        #expect(await complete.orderPresence(ids: [neverLanded.id], account: account, oneInchRecords: []) == .absent)
        // O clio sem o `ledger_index`: a resposta dele nao conta, e com um dono so nada se conclui. Antes: `.absent`.
        let noIndex = try engine { $0.replacingOccurrences(of: "\"ledger_index\":\(N.ledger),", with: "") }
        #expect(await noIndex.orderPresence(ids: [neverLanded.id], account: account, oneInchRecords: []) == .unknown)
        // As outras leituras da conta seguem como eram: o `ledger_index` ausente e aceito (so o informado tem de ser o pedido).
        #expect(try await noIndex.reader.accountState(address: account.address).sequenceReadings == [N.ownerSequence, N.ownerSequence])
        await #expect(throws: (any Error).self) { try await noIndex.reader.accountState(address: account.address, strictLedger: true) }
        // O clio sem `validated: true` (ausente ou falso): nao conta, nas duas leituras.
        let notValidated = try engine { $0.replacingOccurrences(of: "\"validated\":true", with: "\"validated\":false") }
        #expect(await notValidated.orderPresence(ids: [neverLanded.id], account: account, oneInchRecords: []) == .unknown)
        let noValidated = try engine { $0.replacingOccurrences(of: ",\"validated\":true", with: "") }
        #expect(await noValidated.orderPresence(ids: [neverLanded.id], account: account, oneInchRecords: []) == .unknown)
    }

    @Test("F5: a prova pelo Sequence so com ledger validado depois do limite, os dois donos iguais e a conta sem ter passado do numero")
    func sequenceProofRules() {
        func state(_ readings: [UInt32], ledger: UInt32?) -> XRPLAccountState {
            XRPLAccountState(address: N.owner, sequenceReadings: readings, balance: 1, ownerCount: 0, ledgerIndex: ledger)
        }
        typealias E = XRPLTradeEngine
        #expect(E.sequenceProof(transactionSequence: 10, lastLedgerSequence: 100, account: state([10, 10], ledger: 101)) == .absent)
        #expect(E.sequenceProof(transactionSequence: 10, lastLedgerSequence: 100, account: state([9, 9], ledger: 101)) == .absent)
        #expect(E.sequenceProof(transactionSequence: 10, lastLedgerSequence: 100, account: state([11, 11], ledger: 101)) == .unknown)
        #expect(E.sequenceProof(transactionSequence: 10, lastLedgerSequence: 100, account: state([10, 10], ledger: 100)) == .unknown)
        #expect(E.sequenceProof(transactionSequence: 10, lastLedgerSequence: 100, account: state([10, 10], ledger: nil)) == .unknown)
        #expect(E.sequenceProof(transactionSequence: 10, lastLedgerSequence: 100, account: state([10], ledger: 101)) == .unknown)
        #expect(E.sequenceProof(transactionSequence: 10, lastLedgerSequence: 100, account: state([10, 11], ledger: 101)) == .unknown)
        #expect(E.sequenceProof(transactionSequence: 10, lastLedgerSequence: 100, account: nil) == .unknown)
    }

    @Test("XRP Ledger: a tentativa e o hash do OfferCreate assinado (depois da linha de confianca), com o LastLedgerSequence dele")
    func xrplAttemptFromPlan() async throws {
        let plan = try await X.engine(try N.fake()).planLimitOrder(LimitOrderRequest(
            walletID: UUID(), chain: .xrpl, account: TestAccounts.xrpl, sell: X.xrp, buy: X.rlusd,
            amountIn: 5_000_000, minimumOut: 8_000_000, validFor: 86_400
        ))
        let signed = try plan.transactions.map(N.signed)
        #expect(signed.count == 2)
        let ids = LimitRenewal.attemptIDs(plan: plan, signed: signed)
        let offer = try #require(plan.transactions.last as? XRPLTransaction)
        // F5 (18/12/2026): o formato novo leva o `Sequence` da conta na transacao.
        #expect(ids == ["tx:xrpl:\(signed[1].id.lowercased()):\(offer.lastLedgerSequence):\(offer.sequence)"])
        #expect(LimitAttemptTransaction(id: ids[0])?.sequence == offer.sequence)
        #expect(LimitRenewal.attemptIDsRequired(plan, signed: signed))
        // As assinadas que nao conferem com o plano: nada (e quem chama nao envia).
        #expect(LimitRenewal.attemptIDs(plan: plan, signed: [signed[1]]).isEmpty)
    }

    @Test("Stellar: a tentativa e o hash da transacao do plano, com o maxTime dela")
    func stellarAttemptFromPlan() async throws {
        let plan = try await ST.engine(try S.network()).planLimitOrder(LimitOrderRequest(
            walletID: UUID(), chain: .stellar, account: TestAccounts.stellar, sell: S.usdc, buy: S.xlm,
            amountIn: 100_000_000, minimumOut: 500_000_000, validFor: 86_400
        ))
        let planned = try #require(plan.transactions.first as? StellarTransaction)
        let maxTime = try #require(planned.tx.timeBounds?.maxTime)
        let hash = Hex.encode(planned.hash).lowercased()
        let ids = LimitRenewal.attemptIDs(plan: plan, signed: [])
        #expect(ids == ["tx:stellar:\(hash):\(maxTime)"])
        #expect(LimitRenewal.attemptIDsRequired(plan, signed: []))
        let other = SignedTransaction(chainID: "stellar", raw: [1], encoded: "AQ==", id: Self.hashA)
        #expect(LimitRenewal.attemptIDs(plan: plan, signed: [other]).isEmpty)
    }

    @Test("XRP Ledger: validada com sucesso existe; nao achada com a busca completa ate o LastLedgerSequence nao existe; o resto nao se sabe")
    func xrplPresence() async throws {
        let engine = try X.engine(try N.fake())
        let account = TestAccounts.xrpl
        let found = try #require(LimitAttemptTransaction(chainID: "xrpl", hash: N.validatedTx, bound: UInt64(N.ledger)))
        #expect(await engine.orderPresence(ids: [found.id], account: account, oneInchRecords: []) == .exists)
        let gone = try #require(LimitAttemptTransaction(chainID: "xrpl", hash: Self.hashA, bound: UInt64(N.ledger)))
        #expect(await engine.orderPresence(ids: [gone.id], account: account, oneInchRecords: []) == .absent)
        // Duas tentativas: uma que entrou basta.
        #expect(await engine.orderPresence(ids: [gone.id, found.id], account: account, oneInchRecords: []) == .exists)
        // Ainda nao achada, sem a busca completa (o LastLedgerSequence nao passou): nao se sabe.
        let pending = try N.fake()
        pending.on("tx") { _, _ in Data(#"{"result":{"error":"txnNotFound","searched_all":false,"status":"error"}}"#.utf8) }
        let pendingEngine = try X.engine(pending)
        #expect(await pendingEngine.orderPresence(ids: [gone.id], account: account, oneInchRecords: []) == .unknown)
        // Um servidor so diz que nao entra mais: nao basta.
        let split = try N.fake()
        let notFound = try EngineFixture.data("xrpl", "tx-nao-achado.json")
        split.on("tx") { host, _ in
            host.hasPrefix("clio") ? notFound : Data(#"{"result":{"error":"txnNotFound","searched_all":false,"status":"error"}}"#.utf8)
        }
        let splitEngine = try X.engine(split)
        #expect(await splitEngine.orderPresence(ids: [gone.id], account: account, oneInchRecords: []) == .unknown)
        // Ids que nao sao tentativas desta rede: nada a provar.
        #expect(await engine.orderPresence(ids: ["12345"], account: account, oneInchRecords: []) == .unknown)
        let stellar = try #require(LimitAttemptTransaction(chainID: "stellar", hash: Self.hashA, bound: 9))
        #expect(await engine.orderPresence(ids: [stellar.id], account: account, oneInchRecords: []) == .unknown)
    }

    static let ledgerClosed = UInt64(ISO8601DateFormatter().date(from: "2026-09-26T08:03:54Z")!.timeIntervalSince1970)
    static let knownStellarTx = "69178363c4d302d79d513e3bf2e9f19d0464b986514b479fb40babf608e29eb3"

    @Test("Stellar: no ledger existe; nao achada nas duas Horizons com o ledger fechado passado do maxTime nao existe; antes disso, nao se sabe")
    func stellarPresence() async throws {
        let fake = try S.network()
        for host in ["horizon-a.test", "horizon-b.test"] { fake.on("\(host)/transactions/\(Self.hashA)", status: 404) }
        let engine = ST.engine(fake)
        let account = TestAccounts.stellar
        let found = try #require(LimitAttemptTransaction(chainID: "stellar", hash: Self.knownStellarTx, bound: Self.ledgerClosed + 10_000))
        #expect(await engine.orderPresence(ids: [found.id], account: account, oneInchRecords: []) == .exists)
        // O maxTime passou ha muito (mais que a folga): nao entra mais.
        let gone = try #require(LimitAttemptTransaction(chainID: "stellar", hash: Self.hashA,
                                                         bound: Self.ledgerClosed - StellarTradeEngine.absentAfterMaxTime - 1))
        #expect(await engine.orderPresence(ids: [gone.id], account: account, oneInchRecords: []) == .absent)
        // Dentro da folga, ou antes do maxTime: ainda pode entrar.
        let recent = try #require(LimitAttemptTransaction(chainID: "stellar", hash: Self.hashA, bound: Self.ledgerClosed - 10))
        #expect(await engine.orderPresence(ids: [recent.id], account: account, oneInchRecords: []) == .unknown)
        let valid = try #require(LimitAttemptTransaction(chainID: "stellar", hash: Self.hashA, bound: Self.ledgerClosed + 600))
        #expect(await engine.orderPresence(ids: [valid.id], account: account, oneInchRecords: []) == .unknown)
        // Uma Horizon fora do ar: nao se sabe.
        let down = try S.network()
        down.on("horizon-a.test/transactions/\(Self.hashA)", status: 404)
        down.on("horizon-b.test/transactions/\(Self.hashA)", status: 503)
        #expect(await ST.engine(down).orderPresence(ids: [gone.id], account: account, oneInchRecords: []) == .unknown)
        // Sem a hora do ledger: nao se sabe.
        let noClock = try S.network()
        for host in ["horizon-a.test", "horizon-b.test"] {
            noClock.on("\(host)/transactions/\(Self.hashA)", status: 404)
            noClock.on("\(host)/ledgers", status: 503)
        }
        #expect(await ST.engine(noClock).orderPresence(ids: [gone.id], account: account, oneInchRecords: []) == .unknown)
    }

    @Test("A retomada com a tentativa do XRP Ledger: existe, a troca sai como criada; nao existe duas vezes, segue; sem resposta, espera")
    func settleWithTransactionAttempts() async throws {
        var record = FinalBatchOrderTests.record(chain: .xrpl)
        let attempt = try #require(LimitAttemptTransaction(chainID: "xrpl", hash: Self.hashA, bound: 9))
        record.replacement?.attemptedOrderIDs = [attempt.id]
        let old = try #require(record.replacement?.oldOrderID)
        let created = await LimitReplacements.settle([record], presence: { _ in .exists }, openOrders: { _ in [] })
        #expect(created.created == [old])
        let unknown = await LimitReplacements.settle([record], presence: { _ in .unknown }, openOrders: { _ in [] })
        #expect(unknown.waiting == [old] && unknown.created.isEmpty)
        let first = await LimitReplacements.settle([record], presence: { _ in .absent }, openOrders: { _ in [] })
        #expect(first.waiting == [old] && first.absent == [old])
        let key = try #require(first.absentKeys[old])
        let second = await LimitReplacements.settle([record], absentSince: [key: Date().addingTimeInterval(-60)],
                                                    presence: { _ in .absent }, openOrders: { _ in [] })
        #expect(second.created.isEmpty && second.waiting.isEmpty)
    }
}
