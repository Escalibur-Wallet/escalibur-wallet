@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
@testable import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburEngines

/// A transacao da Escalibur Cold vencida antes de transmitir (a revisao no aparelho nao tem prazo), a amarra entre o prazo
/// da fria e o registro dos envios sem resposta, e o relogio do aparelho na Stellar (revisao da passphrase, rodada 2,
/// B-B1, B-B2 e B-B3). Tudo contra respostas gravadas, sem rede.
@Suite("Escalibur Cold: prazo pela hora da rede")
struct ColdDeadlineTests {
    typealias R = TronRecorded
    typealias N = XRPLTestNetwork
    typealias S = StellarEngineTests

    // MARK: B-B2, a amarra das constantes

    @Test("B-B2: o pior caso da Tron pela fria (prazo, desvio de relogio e folga de vencida) fica abaixo do prazo do registro")
    func tronColdWindowBelowStale() {
        let worst = TimeInterval(SigningWindow.coldSeconds) + TimeInterval(TronPlanner.maxClockSkewMillis) / 1000 + TronReader.expiryMargin
        #expect(worst < UnsureSends.staleAfter, "subir SigningWindow.coldSeconds solta a conta antes de a transacao vencer")
    }

    // MARK: Tron

    static func tronNetwork(_ solid: TronTransmissionAndActivityTests.SolidClock, offline: Bool = false) throws -> TronRecorded.Transport {
        let empty = try R.data("gettransactioninfobyid-vazio")
        return try R.Transport { host, path, _ in
            if offline { throw HTTPClient.Failure.offline }
            if path.hasSuffix("gettransactioninfobyid") { return empty }
            if path == "/walletsolidity/getnowblock" { return solid.block(host) }
            return nil
        }
    }

    @Test("B-B1 Tron: vencida so quando o bloco solidificado (o menor dos dois) chega a expiracao; sem leitura, nada se conclui")
    func tronExpiry() async throws {
        let (signed, raw) = try TronTransmissionAndActivityTests.recordedSigned()
        let expiration = Date(timeIntervalSince1970: TimeInterval(raw.expiration) / 1000)
        let solid = TronTransmissionAndActivityTests.SolidClock()
        let transport = try Self.tronNetwork(solid)
        // O relogio do aparelho uma hora adiantado nao decide nada.
        let engine = try R.engine(transport, now: expiration.addingTimeInterval(3_600))
        let plan = try Self.anyPlan()
        for host in ["publicnode.test", "trongrid.test"] { solid.set(host, expiration.addingTimeInterval(-1)) }
        #expect(await engine.expiry(of: [signed], plan: plan, chain: .tron) == .valid)
        // Um provedor adiantado sozinho nao faz vencer.
        solid.set("trongrid.test", expiration.addingTimeInterval(600))
        #expect(await engine.expiry(of: [signed], plan: plan, chain: .tron) == .valid)
        solid.set("publicnode.test", expiration)
        #expect(await engine.expiry(of: [signed], plan: plan, chain: .tron) == .expired)
        // Nada foi transmitido para perguntar.
        #expect(transport.paths(containing: "broadcasthex").isEmpty)

        let offline = try R.engine(try Self.tronNetwork(solid, offline: true))
        #expect(await offline.expiry(of: [signed], plan: plan, chain: .tron) == .unknown)
        #expect(await engine.expiry(of: [signed, signed], plan: plan, chain: .tron) == .unknown)
        #expect(await engine.expiry(of: [signed], plan: plan, chain: .xrpl) == .unknown)
        let broken = SignedTransaction(chainID: "tron", raw: Array(signed.raw.dropLast()), encoded: "", id: signed.id)
        #expect(await engine.expiry(of: [broken], plan: plan, chain: .tron) == .unknown)
    }

    /// Um plano qualquer: o da Tron nao le o plano para o prazo, so os bytes assinados.
    static func anyPlan() throws -> SigningPlan {
        let tx = try ColdDeadlineTests.tronTransaction(expiration: 1)
        return SigningPlan(walletID: UUID(), chain: .tron, review: PlanReview(kind: .send, title: "", lines: [], warnings: []),
                           transactions: [tx], createdAt: Date())
    }

    static func tronTransaction(expiration: Int64) throws -> TronTransaction {
        let owner = try TronOwner(path: R.ownerPath, publicKey: R.ownerKey)
        let to = try #require(TronAddress(base58: R.destination))
        let raw = try TronRawTransaction(
            refBlockBytes: [0x12, 0x34], refBlockHash: [1, 2, 3, 4, 5, 6, 7, 8], expiration: expiration,
            contract: .transfer(owner: owner.address, to: to, amount: 1_000_000), timestamp: 1_764_000_000_000
        )
        return try TronTransaction(raw: raw, path: R.ownerPath, publicKey: R.ownerKey)
    }

    @Test("B-B2 Tron: so o envio da fria grava a expiracao no registro; o quente grava o mesmo de antes (nada)")
    func tronContext() async throws {
        let engine = try R.engine(try R.Transport())
        var request = R.request(asset: R.trx, amount: 1_000_000)
        let hot = try await engine.plan(request)
        #expect(engine.unsureContext(for: hot) == nil)
        #expect(engine.unsureContext(for: hot, window: .immediate) == nil)
        request = SendRequest(walletID: request.walletID, chain: .tron, asset: R.trx, account: R.account(), destination: R.destination,
                              tag: nil, amount: 1_000_000, sendAll: false, feeLevel: .normal, utxoUsage: nil, signingWindow: .coldDevice)
        let cold = try await engine.plan(request)
        let tx = try #require(cold.transactions.first as? TronTransaction)
        let context = try #require(engine.unsureContext(for: cold, window: .coldDevice))
        #expect(context == "expiration:\(tx.raw.expiration)")
        #expect(TronSendEngine.expiration(context: context) == Date(timeIntervalSince1970: TimeInterval(tx.raw.expiration) / 1000))
        for bad in [nil, "", "expiration:", "expiration:-5", "expiration:0", "expiration:12a", "7|9", "utxo:ab:0"] {
            #expect(TronSendEngine.expiration(context: bad) == nil, "\(bad ?? "nil")")
        }
    }

    @Test("B-B2 Tron: depois de reabrir o app, o registro da fria solta com prova de vencida; sem a expiracao gravada, nunca vence")
    func tronLookupAfterReopen() async throws {
        let (signed, raw) = try TronTransmissionAndActivityTests.recordedSigned()
        let expiration = Date(timeIntervalSince1970: TimeInterval(raw.expiration) / 1000)
        let solid = TronTransmissionAndActivityTests.SolidClock()
        // App reaberto: nenhuma expiracao na memoria.
        let engine = try R.engine(try Self.tronNetwork(solid), now: expiration.addingTimeInterval(3_600))
        func record(_ context: String?) -> UnsureSend {
            UnsureSend(wallet: UUID(), chainID: "tron", address: R.owner, hash: signed.id, sentAt: expiration.addingTimeInterval(-600),
                       asset: R.trx, amount: 1, recipient: R.destination, context: context)
        }
        let cold = record("expiration:\(raw.expiration)")
        for host in ["publicnode.test", "trongrid.test"] { solid.set(host, expiration.addingTimeInterval(60)) }
        // Dentro da folga de 2 minutos: ainda nao conhece, nada solta.
        #expect(await engine.lookup(cold, chain: .tron) == .notFound)
        for host in ["publicnode.test", "trongrid.test"] { solid.set(host, expiration.addingTimeInterval(300)) }
        #expect(await engine.lookup(cold, chain: .tron) == .failed(reason: TronEngineText.failure("expired")))
        // O registro do envio quente (sem context): igual a antes, "nao conhece", e so o prazo de 30 minutos solta.
        #expect(await engine.lookup(record(nil), chain: .tron) == .notFound)
    }

    // MARK: XRP Ledger

    @Test("B-B1 XRP: vencida quando o ledger validado chega ao LastLedgerSequence; nada vai ao submit")
    func xrpExpiry() async throws {
        let plan = try await XRPLSendEngine(reader: N.reader(try N.fake())).plan(
            SendRequest(walletID: UUID(), chain: .xrpl, asset: .native(.xrpl), account: TestAccounts.xrpl, destination: N.plain, tag: "7",
                        amount: 1_000_000, sendAll: false, feeLevel: .normal, utxoUsage: nil, signingWindow: .coldDevice)
        )
        let transaction = try #require(plan.transactions.first as? XRPLTransaction)
        #expect(transaction.lastLedgerSequence == N.ledger + XRPLPlanner.coldLedgerWindow)
        let signed = try N.signed(transaction)
        func engine(validated: UInt32) throws -> (XRPLSendEngine, FakeRPC) {
            let info = try EngineFixture.data("xrpl", "server_info.json", replacing: [("\"seq\":107244179", "\"seq\":\(validated)")])
            let fake = try N.fake(serverInfo: info)
            return (XRPLSendEngine(reader: N.reader(fake)), fake)
        }
        func answer(validated: UInt32) async throws -> SignedExpiry {
            let (engine, fake) = try engine(validated: validated)
            let result = await engine.expiry(of: [signed], plan: plan, chain: .xrpl)
            // Nada vai ao submit para perguntar.
            #expect(!fake.calls.contains { $0.method == "submit" })
            return result
        }
        let last = transaction.lastLedgerSequence
        #expect(try await answer(validated: N.ledger) == .valid)
        #expect(try await answer(validated: last - 1) == .valid)
        #expect(try await answer(validated: last) == .expired)
        #expect(try await answer(validated: last + 50) == .expired)
        let (late, _) = try engine(validated: last)

        let offline = XRPLSendEngine(reader: N.reader(FakeRPC()))
        #expect(await offline.expiry(of: [signed], plan: plan, chain: .xrpl) == .unknown)
        #expect(await late.expiry(of: [signed], plan: plan, chain: .stellar) == .unknown)
        #expect(await late.expiry(of: [], plan: plan, chain: .xrpl) == .unknown)
    }

    // MARK: Stellar

    /// O `closed_at` do ledger gravado (Fixtures/stellar/ledgers.json).
    static let ledgerClose = Date(timeIntervalSince1970: 1_790_409_834) // 2026-09-26T08:03:54Z

    static func stellarRequest(window: SigningWindow) -> SendRequest {
        SendRequest(walletID: UUID(), chain: .stellar, asset: .native(.stellar), account: TestAccounts.stellar, destination: S.plain,
                    tag: nil, amount: 10_000_000, sendAll: false, feeLevel: .normal, utxoUsage: nil, signingWindow: window)
    }

    @Test("B-B3 Stellar: pela fria, o relogio do aparelho e conferido contra o fechamento do ultimo ledger; o quente nao muda")
    func stellarColdClock() async throws {
        #expect(ISO8601DateFormatter().date(from: "2026-09-26T08:03:54Z") == Self.ledgerClose)
        func plan(_ window: SigningWindow, offset: TimeInterval) async throws -> (SigningPlan, Int) {
            let fake = try S.network()
            let engine = StellarSendEngine(reader: S.reader(fake), now: { Self.ledgerClose.addingTimeInterval(offset) })
            let plan = try await engine.plan(Self.stellarRequest(window: window))
            return (plan, fake.requests.filter { $0.url.path.hasSuffix("/ledgers") }.count)
        }
        func maxTime(_ plan: SigningPlan) throws -> UInt64 {
            let tx = try #require(plan.transactions.first as? StellarTransaction)
            return try #require(tx.tx.timeBounds).maxTime
        }
        let close = UInt64(Self.ledgerClose.timeIntervalSince1970)
        let (cold, coldReads) = try await plan(.coldDevice, offset: 30)
        #expect(try maxTime(cold) == close + 30 + UInt64(SigningWindow.coldSeconds))
        #expect(coldReads == 2)
        _ = try await plan(.coldDevice, offset: -StellarPlanner.maxClockSkew)
        _ = try await plan(.coldDevice, offset: StellarPlanner.maxClockSkew)
        for offset in [StellarPlanner.maxClockSkew + 1, -StellarPlanner.maxClockSkew - 1, 3_600, -3_600] {
            await #expect(throws: SendEngineError.message(StellarPlanError.deviceClockSkew.reason), "\(offset)") {
                _ = try await plan(.coldDevice, offset: offset)
            }
        }
        // O envio quente: nenhuma leitura a mais e nenhuma recusa nova, mesmo com o relogio uma hora longe.
        let (hot, hotReads) = try await plan(.immediate, offset: 3_600)
        #expect(try maxTime(hot) == close + 3_600 + StellarLimits.validitySeconds)
        #expect(hotReads == 1)
    }

    @Test("Checagem do relogio da Stellar: dentro de 2 minutos para os dois lados passa, fora recusa")
    func stellarCheckClock() throws {
        let network = Self.ledgerClose
        try StellarPlanner.checkClock(networkTime: network, now: network)
        try StellarPlanner.checkClock(networkTime: network, now: network.addingTimeInterval(120))
        try StellarPlanner.checkClock(networkTime: network, now: network.addingTimeInterval(-120))
        #expect(throws: StellarPlanError.deviceClockSkew) { try StellarPlanner.checkClock(networkTime: network, now: network.addingTimeInterval(121)) }
        #expect(throws: StellarPlanError.deviceClockSkew) { try StellarPlanner.checkClock(networkTime: network, now: network.addingTimeInterval(-121)) }
    }

    @Test("B-B1 Stellar: vencida quando o ultimo ledger fechou no maxTime ou depois; id de outra transacao ou sem leitura, nada se conclui")
    func stellarExpiry() async throws {
        func planned(maxTimeOffset: TimeInterval) async throws -> (SigningPlan, SignedTransaction) {
            // A transacao quente vale 180 s: montada 180 s antes do maxTime pedido.
            let now = Self.ledgerClose.addingTimeInterval(maxTimeOffset - TimeInterval(StellarLimits.validitySeconds))
            let plan = try await StellarSendEngine(reader: S.reader(try S.network()), now: { now }).plan(Self.stellarRequest(window: .immediate))
            let tx = try #require(plan.transactions.first as? StellarTransaction)
            return (plan, SignedTransaction(chainID: "stellar", raw: [], encoded: "", id: Hex.encode(tx.hash)))
        }
        let fake = try S.network()
        let engine = StellarSendEngine(reader: S.reader(fake))
        let (valid, validSigned) = try await planned(maxTimeOffset: 1)
        #expect(await engine.expiry(of: [validSigned], plan: valid, chain: .stellar) == .valid)
        let (edge, edgeSigned) = try await planned(maxTimeOffset: 0)
        #expect(await engine.expiry(of: [edgeSigned], plan: edge, chain: .stellar) == .expired)
        let (late, lateSigned) = try await planned(maxTimeOffset: -300)
        #expect(await engine.expiry(of: [lateSigned], plan: late, chain: .stellar) == .expired)
        #expect(!fake.requests.contains { $0.url.path.hasSuffix("/transactions") })

        // O id assinado tem de ser o hash da transacao do plano.
        #expect(await engine.expiry(of: [validSigned], plan: late, chain: .stellar) == .unknown)
        let offline = StellarSendEngine(reader: S.reader(FakeHTTP()))
        #expect(await offline.expiry(of: [lateSigned], plan: late, chain: .stellar) == .unknown)
        #expect(await engine.expiry(of: [lateSigned], plan: late, chain: .tron) == .unknown)
    }

    // MARK: Os outros motores

    @Test("Motores sem prazo conferido: a resposta e sempre 'nada se conclui', e o context do quente nao muda")
    func defaults() async throws {
        let (signed, _) = try TronTransmissionAndActivityTests.recordedSigned()
        let plan = try Self.anyPlan()
        for chain in [Chain.bitcoin, .ethereum, .solana, .polkadot] {
            let engine = try #require(SendEngines.engine(for: chain))
            #expect(await engine.expiry(of: [signed], plan: plan, chain: chain) == .unknown, "\(chain.id)")
            #expect(engine.unsureContext(for: plan, window: .coldDevice) == engine.unsureContext(for: plan), "\(chain.id)")
        }
    }
}
