import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork
@testable import EscaliburChains
import EscaliburCore

/// A auditoria de seguranca da ponte de 19/12/2026 (depois das correcoes do mesmo dia), no motor: a chegada pelo nonce so com
/// a cunhagem conferida (M1), a prova de que o deposito nao saiu so pelo nonce (L1), o segundo resgate barrado (L2), a
/// transmissao incerta que nao apaga nada (L3), a conferencia antes de transmitir o resgate (L4), o resgate do dono conferido
/// em qualquer estado da Iris (L7) e o deposito sem prova (L8).
@Suite("Ponte: auditoria de 19/12/2026")
struct BridgeAudit1219Tests {
    static let quotedAt = Date(timeIntervalSince1970: 1_791_769_979)
    static let stranger = try! EVMAddress("0x2652742DE21ED9a6c37e73b0E3a51b239A6D1008")
    static let nonce = [UInt8](repeating: 0x42, count: 32)
    static let attestation = [UInt8](repeating: 7, count: 130)
    static func hash(_ byte: String) -> String { "0x" + String(repeating: byte, count: 32) }

    // MARK: A rede de teste

    /// Os RPCs de teste de uma rede: cada um responde o que esta aqui, por metodo e hash.
    final class Script: ReaderTransport, @unchecked Sendable {
        let chainID: String
        private let lock = NSLock()
        private var receipts: [String: String] = [:]
        private var receiptAnswers: [String: Int] = [:]
        private var byHash: [String: String] = [:]
        var mined = "0x0"

        init(chainID: String) { self.chainID = chainID }

        /// `answers`: quantas respostas com o recibo antes de os RPCs passarem a dizer `null`.
        func receipt(_ hash: String, _ json: String, answers: Int? = nil) {
            lock.withLock {
                receipts[hash.lowercased()] = json
                receiptAnswers[hash.lowercased()] = answers
            }
        }

        func transaction(_ hash: String, _ json: String) { lock.withLock { byHash[hash.lowercased()] = json } }

        func send(_ request: ReaderRequest) async throws -> Data {
            guard let body = request.body, let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let method = json["method"] as? String else { throw HTTPClient.Failure.status(404) }
            let first = ((json["params"] as? [Any])?.first as? String ?? "").lowercased()
            let result: String? = lock.withLock {
                switch method {
                case "eth_chainId": return "\"\(chainID)\""
                case "eth_blockNumber": return "\"0x1000\""
                case "eth_getTransactionCount": return "\"\(mined)\""
                case "eth_getTransactionReceipt":
                    if let left = receiptAnswers[first] {
                        if left == 0 { return "null" }
                        receiptAnswers[first] = left - 1
                    }
                    return receipts[first] ?? "null"
                case "eth_getTransactionByHash": return byHash[first] ?? "null"
                default: return nil
                }
            }
            guard let result else { throw HTTPClient.Failure.status(404) }
            return Data(#"{"jsonrpc":"2.0","id":1,"result":\#(result)}"#.utf8)
        }
    }

    static func reader(_ script: Script, chain: Chain) -> EVMReader {
        let list = ["a", "b", "c"].map { ProviderPool.Provider(name: $0, baseURL: URL(string: "https://\($0).test")!) }
        return EVMReader(transport: script, rpc: [chain.id: list], history: [:], privateRelays: [])
    }

    struct Chain2: BridgeChainReading {
        var used = false
        var candidates: [String] = []
        func readMesh(intent: BridgeIntent, minimum: BigUInt?) async throws -> MeshQuote { throw BridgeRefusal.simulationUnavailable }
        func readBridge(for quote: ValidatedBridgeQuote, localNextNonce: UInt64?) async throws -> BridgeChainState { throw BridgeRefusal.simulationUnavailable }
        func cctpNonceUsed(chain: Chain, nonce: [UInt8]) async throws -> Bool { used }
        func cctpReceiveCandidates(chain: Chain, nonce: [UInt8]) async throws -> [String] { candidates }
    }

    static func engine(_ script: Script, chain: Chain, state: Chain2 = Chain2(), now: Date = quotedAt,
                       mintSearch: BridgeMintSearch = BridgeMintSearch()) -> BridgeEngine {
        BridgeEngine(iris: CircleIrisClient(), across: AcrossClient(), state: state, reader: reader(script, chain: chain), market: .shared,
                     now: { now }, mintSearch: mintSearch)
    }

    // MARK: A ponte e a mensagem

    static func owner() throws -> EVMAddress { try EVMAddress(try EVMTestAccounts.testAccount(on: .arbitrum).address) }

    static func record(claim: String? = nil, claimedAt: Date? = nil) throws -> BridgeRecord {
        let intent = try BridgeIntent(owner: try owner(), asset: .usdc, from: .base, to: .arbitrum, amount: 100_000_000)
        let fees = CCTPFees(fast: nil, standard: .init(protocolBps: TradeDecimal("0")!, forwardFee: BigUInt(54_386)))
        let quote = try BridgeValidator.cctp(intent, route: .cctpStandard, fees: fees, fastAllowance: nil, now: quotedAt)
        var record = BridgeRecord(quote: quote, walletID: UUID(), depositTxHash: hash("ab"), depositNonce: 9, now: quotedAt)
        record.claimTxHash = claim
        record.claimedAt = claimedAt
        return record
    }

    /// A mensagem do CCTP V2 da queima registrada, com o nonce dado.
    static func messageBytes(_ record: BridgeRecord, nonce: [UInt8] = nonce) throws -> [UInt8] {
        let transfer = try #require(record.cctpTransfer)
        func u32(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }
        func u256(_ value: BigUInt) -> [UInt8] { value.bigEndianBytes(padTo: 32)! }
        let header = u32(1) + u32(transfer.sourceDomain) + u32(transfer.destinationDomain) + nonce
            + CCTPMessage.word(BridgeAllowlist.tokenMessenger) + CCTPMessage.word(BridgeAllowlist.tokenMessenger)
            + [UInt8](repeating: 0, count: 32) + u32(2000) + u32(2000)
        let body = u32(1) + CCTPMessage.word(transfer.usdc) + CCTPMessage.word(transfer.recipient) + u256(transfer.amount)
            + CCTPMessage.word(transfer.owner) + u256(transfer.maxFee) + u256(transfer.maxFee / 2) + u256(0) + CCTPCalldata.forwardHookData
        return header + body
    }

    static let transferTopic = [UInt8](hex: String(EVMReader.transferTopic.dropFirst(2)))!

    static func mintLog(_ message: CCTPMessage, to: EVMAddress) -> TradeSimulatedLog {
        TradeSimulatedLog(address: BridgeAllowlist.arbitrum.usdc,
                          topics: [transferTopic, CCTPMessage.word(.zero), CCTPMessage.word(to)], data: message.mintedAmount.bigEndianBytes(padTo: 32)!)
    }

    static func receivedLog(_ message: CCTPMessage, nonce: [UInt8]? = nil) throws -> TradeSimulatedLog {
        let data = try ABIFunction("e(uint32,bytes32,bytes)").encodeCall([.uint(BigUInt(message.sourceDomain)), .fixedBytes(message.sender), .bytes([1, 2])])
        return TradeSimulatedLog(address: BridgeAllowlist.messageTransmitter,
                                 topics: [BridgeArrival.messageReceivedTopic, CCTPMessage.word(stranger), nonce ?? message.nonce,
                                          BigUInt(2000).bigEndianBytes(padTo: 32)!],
                                 data: Array(data.dropFirst(4)))
    }

    static func receipt(_ logs: [TradeSimulatedLog], status: String = "0x1") -> String {
        let items = logs.map { log in
            let topics = log.topics.map { "\"0x\(Hex.encode($0))\"" }.joined(separator: ",")
            return #"{"address":"\#(log.address.checksummed)","topics":[\#(topics)],"data":"0x\#(Hex.encode(log.data))"}"#
        }
        return #"{"status":"\#(status)","blockNumber":"0x10","blockHash":"0x\#(String(repeating: "cd", count: 32))","logs":[\#(items.joined(separator: ","))]}"#
    }

    // MARK: M1

    @Test("M1: o nonce usado sem a cunhagem achada e conferida nunca vira chegada; a Iris que troca o nonce nao da \"chegou\"")
    func forgedNonce() async throws {
        let record = try Self.record()
        let to = try #require(record.to)
        let owner = try Self.owner()
        let message = try CCTPMessage(try Self.messageBytes(record))
        // Nenhum candidato: o nonce usado so, como a Iris comprometida que troca o nonce por um ja usado.
        let script = Script(chainID: "0xa4b1")
        let bare = try await Self.engine(script, chain: .arbitrum, state: Chain2(used: true)).claimProgress(record, to: to, owner: owner, message: message)
        #expect(bare == .mintedUnverified)
        // O candidato e a cunhagem de outra mensagem com esse nonce, para outra conta: nao confere.
        script.receipt(Self.hash("e1"), Self.receipt([try Self.receivedLog(message), Self.mintLog(message, to: Self.stranger)]))
        // E uma cunhagem para o dono, mas o MessageReceived e de outro nonce.
        script.receipt(Self.hash("e2"), Self.receipt([try Self.receivedLog(message, nonce: [UInt8](repeating: 9, count: 32)), Self.mintLog(message, to: owner)]))
        let other = try await Self.engine(script, chain: .arbitrum, state: Chain2(used: true, candidates: [Self.hash("e1"), Self.hash("e2")]))
            .claimProgress(record, to: to, owner: owner, message: message)
        #expect(other == .mintedUnverified)
        #expect(BridgeEngine.stopsWithConfirmation(.mintedUnverified) && !BridgeEngine.stopsWithConfirmation(.needsClaim))
    }

    @Test("M1: a cunhagem feita por outra transacao (outro aparelho, um relayer) e chegada so com o recibo e o USDC conferidos")
    func mintedByAnother() async throws {
        let record = try Self.record()
        let to = try #require(record.to)
        let owner = try Self.owner()
        let message = try CCTPMessage(try Self.messageBytes(record))
        let script = Script(chainID: "0xa4b1")
        script.receipt(Self.hash("f1"), Self.receipt([try Self.receivedLog(message), Self.mintLog(message, to: owner)]))
        let read = try await Self.engine(script, chain: .arbitrum, state: Chain2(used: true, candidates: [Self.hash("F1")]))
            .claimProgress(record, to: to, owner: owner, message: message)
        #expect(read == .arrived(txHash: Self.hash("f1"), amount: message.mintedAmount))
        // O nonce livre: o resgate, mesmo com o candidato.
        let free = try await Self.engine(script, chain: .arbitrum, state: Chain2(used: false, candidates: [Self.hash("f1")]))
            .claimProgress(record, to: to, owner: owner, message: message)
        #expect(free == .needsClaim)
    }

    @Test("M1: o resgate confirmado cujo recibo com os logs ainda nao veio fica \"resgatando\", e nao cai no nonce")
    func confirmedClaimWithoutLogs() async throws {
        let claim = Self.hash("c1")
        let record = try Self.record(claim: claim, claimedAt: Self.quotedAt)
        let to = try #require(record.to)
        let owner = try Self.owner()
        let message = try CCTPMessage(try Self.messageBytes(record))
        let script = Script(chainID: "0xa4b1")
        // Tres recibos iguais para o status; depois, os RPCs dizem `null` (o recibo dos logs some).
        script.receipt(claim, Self.receipt([try Self.receivedLog(message), Self.mintLog(message, to: owner)]), answers: 3)
        let read = try await Self.engine(script, chain: .arbitrum, state: Chain2(used: true)).ownClaim(record, to: to, owner: owner, message: message)
        #expect(read == .claiming)
        // Com o recibo inteiro, o resgate do dono e a chegada, com o hash dele (L7: o mesmo caminho em qualquer estado da Iris).
        let full = Script(chainID: "0xa4b1")
        full.receipt(claim, Self.receipt([try Self.receivedLog(message), Self.mintLog(message, to: owner)]))
        let own = try await Self.engine(full, chain: .arbitrum).ownClaim(record, to: to, owner: owner, message: message)
        #expect(own == .arrived(txHash: claim, amount: message.mintedAmount))
        // O resgate do dono que reverteu (alguem cunhou antes): nao decide, e o nonce segue o caminho do M1.
        let reverted = Script(chainID: "0xa4b1")
        reverted.receipt(claim, Self.receipt([], status: "0x0"))
        #expect(try await Self.engine(reverted, chain: .arbitrum).ownClaim(record, to: to, owner: owner, message: message) == nil)
    }

    // MARK: L2

    @Test("L2: o resgate anterior pendente, ou recente e ainda desconhecido, barra o segundo antes de qualquer leitura da Iris")
    func secondClaimRefused() async throws {
        let claim = Self.hash("c2")
        let account = try EVMTestAccounts.testAccount(on: .arbitrum)
        let refusal = BridgeEngineMessages.text(for: .claimInFlight, chain: .arbitrum)
        // Pendente: a transacao sem bloco.
        let pending = Script(chainID: "0xa4b1")
        pending.transaction(claim, #"{"hash":"\#(claim)"}"#)
        let record = try Self.record(claim: claim, claimedAt: Self.quotedAt.addingTimeInterval(-7_200))
        do {
            _ = try await Self.engine(pending, chain: .arbitrum).planClaim(record, walletID: record.walletID, account: account)
            Issue.record("o segundo resgate saiu")
        } catch {
            #expect((error as? LocalizedError)?.errorDescription == refusal)
        }
        // Desconhecido da rede, dentro dos 30 minutos.
        let unknown = Script(chainID: "0xa4b1")
        let recent = try Self.record(claim: claim, claimedAt: Self.quotedAt.addingTimeInterval(-600))
        do {
            _ = try await Self.engine(unknown, chain: .arbitrum).planClaim(recent, walletID: recent.walletID, account: account)
            Issue.record("o segundo resgate saiu")
        } catch {
            #expect((error as? LocalizedError)?.errorDescription == refusal)
        }
    }

    // MARK: L3

    @Test("L3: so a recusa que prova que os bytes nao entram apaga o registro; o erro de gateway e o que depende do no ficam incertos")
    func provedNotSent() {
        for reason in [BroadcastRejection.nonceTooLow, .invalidSignature, .wrongNetwork] {
            #expect(EVMEngineSupport.provedNotSent(ReaderError.broadcastRejected(reason, code: "-32000")))
        }
        for reason in [BroadcastRejection.other, .underpriced, .insufficientFunds, .nonceTooHigh, .expired] {
            #expect(!EVMEngineSupport.provedNotSent(ReaderError.broadcastRejected(reason, code: "-32000")))
        }
        #expect(EVMEngineSupport.provedNotSent(HTTPClient.Failure.status(429)) && EVMEngineSupport.provedNotSent(HTTPClient.Failure.status(403)))
        #expect(!EVMEngineSupport.provedNotSent(HTTPClient.Failure.status(502)))
        #expect(!EVMEngineSupport.provedNotSent(BroadcastUnanswered(reason: .nonceTooLow, code: "-32000")))
        #expect(!EVMEngineSupport.provedNotSent(URLError(.timedOut)))
        // Re-auditoria, info iv: com motivos diferentes, TODOS tem de provar.
        #expect(EVMEngineSupport.provedNotSent(BroadcastSplitRefusal(reasons: [.nonceTooLow, .invalidSignature], code: "-32000")))
        #expect(!EVMEngineSupport.provedNotSent(BroadcastSplitRefusal(reasons: [.nonceTooLow, .other], code: "-32000")))
        #expect(!EVMEngineSupport.provedNotSent(BroadcastSplitRefusal(reasons: [], code: "-32000")))
    }

    @Test("Info iv: os operadores que recusam por motivos diferentes chegam com o motivo de cada um; para o resto, o primeiro, como antes")
    func splitRefusal() throws {
        var split = BroadcastTally()
        split.rejections = [(.nonceTooLow, "-32000"), (.other, "-32603")]
        #expect(throws: BroadcastSplitRefusal(reasons: [.nonceTooLow, .other], code: "-32000")) {
            try split.receipt(chainID: "eip155:8453", id: Self.hash("ab"), refusalNeedsEveryAnswer: true, everyReason: true)
        }
        // Sem `everyReason` (as outras redes, a EVM de sempre): o primeiro motivo, como antes.
        #expect(throws: ReaderError.broadcastRejected(.nonceTooLow, code: "-32000")) {
            try split.receipt(chainID: "eip155:8453", id: Self.hash("ab"), refusalNeedsEveryAnswer: true)
        }
        // O mesmo motivo de todos: a recusa de sempre.
        var same = BroadcastTally()
        same.rejections = [(.nonceTooLow, "-32000"), (.nonceTooLow, "-32000")]
        #expect(throws: ReaderError.broadcastRejected(.nonceTooLow, code: "-32000")) {
            try same.receipt(chainID: "eip155:8453", id: Self.hash("ab"), refusalNeedsEveryAnswer: true, everyReason: true)
        }
        // O que os motores leem continua o primeiro motivo.
        let mapped = EVMEngineSupport.refusal(BroadcastSplitRefusal(reasons: [.nonceTooLow, .other], code: "-32000"))
        #expect((mapped as? ReaderError) == .broadcastRejected(.nonceTooLow, code: "-32000"))
    }

    // MARK: L4

    static func claim(_ record: BridgeRecord, now: Date) throws -> BridgeClaim {
        let bytes = try messageBytes(record)
        let message = try CCTPMessage(bytes)
        let owner = try Self.owner()
        let logs = [mintLog(message, to: owner), try receivedLog(message)]
        let simulations = ["a", "b"].map { TradeSimulation(source: $0, calls: [TradeSimulatedCall(success: true, gasUsed: 150_000, logs: logs)]) }
        let network = EVMNetworkState(
            chain: .arbitrum, pendingNonces: [7, 7], baseFeePerGas: 10_000_000,
            priorityFees: EVMPriorityFees(slow: 1, normal: 1, fast: 2), gasEstimate: 21_000,
            nativeBalance: BigUInt(decimal: "1000000000000000000")!, destinationHasCode: true
        )
        let state = CCTPClaimState(network: network, transmitterImplementation: BridgeAllowlist.arbitrum.cctp!.transmitterImplementation,
                                   messengerImplementation: BridgeAllowlist.arbitrum.cctp!.messengerImplementation, nonceUsed: false, ownerHasCode: false, simulations: simulations)
        let account = try EVMAccount(path: EVMTestAccounts.path, publicKey: try EVMTestAccounts.testAccount(on: .arbitrum).publicKey)
        let plan = try CCTPClaimPlanner.plan(walletID: record.walletID, account: account, record: record, messageBytes: bytes,
                                             attestation: attestation, state: state, now: now)
        return BridgeClaim(recordID: record.id, plan: plan, messageBytes: bytes, attestation: attestation)
    }

    @Test("L4 e N1: antes de transmitir o resgate, o plano velho alem da folga e o nonce ja usado recusam, como nada enviado")
    func claimCheckedBeforeBroadcast() async throws {
        let record = try Self.record()
        let claim = try Self.claim(record, now: Self.quotedAt)
        let signed = try EVMTestAccounts.sign(claim.plan)
        let script = Script(chainID: "0xa4b1")
        // N1: assinado 65 s depois do plano (a passphrase e o PIN levaram tempo): o prazo nao recusa; quem decide e o nonce,
        // lido de novo (aqui ja usado, para a transmissao nao sair no teste).
        do {
            _ = try await Self.engine(script, chain: .arbitrum, state: Chain2(used: true), now: Self.quotedAt.addingTimeInterval(65))
                .submitClaim(signed, claim: claim, record: record)
            Issue.record("o resgate de um nonce usado saiu")
        } catch let nothing as BridgeNothingSent {
            #expect(nothing.message == BridgeEngineMessages.text(for: .alreadyClaimed, chain: .arbitrum))
        }
        #expect(BridgeEngine.claimSigningAllowance == 180)
        // Alem do prazo e da folga (60 + 180 s): vencido.
        do {
            _ = try await Self.engine(script, chain: .arbitrum, now: Self.quotedAt.addingTimeInterval(241)).submitClaim(signed, claim: claim, record: record)
            Issue.record("o resgate vencido saiu")
        } catch let nothing as BridgeNothingSent {
            #expect(nothing.message == "Os dados da rede venceram. Confira de novo.")
        }
        // O nonce usado entre o plano e a transmissao.
        do {
            _ = try await Self.engine(script, chain: .arbitrum, state: Chain2(used: true), now: Self.quotedAt.addingTimeInterval(10))
                .submitClaim(signed, claim: claim, record: record)
            Issue.record("o resgate de um nonce usado saiu")
        } catch let nothing as BridgeNothingSent {
            #expect(nothing.message == BridgeEngineMessages.text(for: .alreadyClaimed, chain: .arbitrum))
            #expect(nothing.message.hasSuffix("Nada foi enviado."))
            #expect(!nothing.message.contains("já foi cunhado na sua conta"))
        }
        // Sem a leitura do nonce: tambem nada sai.
        do {
            _ = try await BridgeEngine(iris: CircleIrisClient(), across: AcrossClient(), state: BridgeEngineFixes1219Tests.NoChain(),
                                       reader: Self.reader(script, chain: .arbitrum), market: .shared, now: { Self.quotedAt })
                .submitClaim(signed, claim: claim, record: record)
            Issue.record("o resgate saiu sem a leitura do nonce")
        } catch let nothing as BridgeNothingSent {
            #expect(nothing.message == "O resgate não saiu. Nada foi enviado.")
        }
    }

    // MARK: L1 e L8

    static func acrossRecord(nonce: UInt64?) throws -> BridgeRecord {
        let owner = try Self.owner()
        let intent = try BridgeIntent(owner: owner, asset: .eth, from: .base, to: .optimism, amount: BigUInt.power(of: 10, 17))
        let stamp = UInt32(quotedAt.timeIntervalSince1970)
        let quote = AcrossQuote(
            inputAmount: intent.amount, outputAmount: intent.amount - BigUInt.power(of: 10, 14), quoteTimestamp: stamp, fillDeadline: stamp + 7_200,
            exclusiveRelayer: nil, exclusivityDeadline: 0, estimatedFillSeconds: 300, maxDeposit: BigUInt.power(of: 10, 24),
            maxDepositInstant: BigUInt.power(of: 10, 24), minDeposit: 1, spokePool: intent.from.across!.spokePool,
            destinationSpokePool: intent.to.across!.spokePool
        )
        let validated = try BridgeValidator.across(intent, quote: quote, usdPrice: TradeDecimal("3000"), now: quotedAt)
        return BridgeRecord(quote: validated, walletID: UUID(), depositTxHash: hash("ab"), depositNonce: nonce, approval: true, now: quotedAt)
    }

    @Test("L1: o prazo do Across nao prova nada; so o nonce da conta passado e todo operador sem o hash")
    func neverLeftOnlyByNonce() async throws {
        let owner = try Self.owner()
        let later = Self.quotedAt.addingTimeInterval(4 * 3_600)
        // Sem o nonce do deposito, nem com o prazo vencido ha muito.
        let old = try Self.acrossRecord(nonce: nil)
        let from = try #require(old.from)
        let script = Script(chainID: "0x2105")
        script.mined = "0x10"
        #expect(await !Self.engine(script, chain: .base, now: later).depositNeverLeft(old, from: from, owner: owner))
        // Com o nonce: o numero da conta passou dele e ninguem conhece o hash.
        let record = try Self.acrossRecord(nonce: 9)
        #expect(await Self.engine(script, chain: .base, now: later).depositNeverLeft(record, from: from, owner: owner))
        // O numero ainda livre: o deposito assinado ainda pode entrar.
        let free = Script(chainID: "0x2105")
        free.mined = "0x9"
        #expect(await !Self.engine(free, chain: .base, now: later).depositNeverLeft(record, from: from, owner: owner))
        // Um operador conhece o hash: nao prova.
        let seen = Script(chainID: "0x2105")
        seen.mined = "0x10"
        seen.transaction(Self.hash("ab"), #"{"hash":"\#(Self.hash("ab"))","from":"\#(owner.checksummed)","nonce":"0x9"}"#)
        #expect(await !Self.engine(seen, chain: .base, now: later).depositNeverLeft(record, from: from, owner: owner))
        #expect(record.approvalSent == true && old.approvalSent == true)
    }

    @Test("L8: o deposito que a rede nao conhece, sem prova, sai de \"Confirmando\" para \"sem confirmacao\" depois de 30 minutos")
    func depositUnknown() async throws {
        let record = try Self.acrossRecord(nonce: nil)
        let script = Script(chainID: "0x2105")
        #expect(try await Self.engine(script, chain: .base, now: Self.quotedAt.addingTimeInterval(600)).progress(record) == .depositPending)
        let unknown = try await Self.engine(script, chain: .base, now: Self.quotedAt.addingTimeInterval(2 * 3_600)).progress(record)
        #expect(unknown == .depositUnknown)
        #expect(BridgeEngine.stopsWithConfirmation(unknown))
        // Mais de um dia depois, tambem: nunca "nao saiu" sem prova.
        #expect(try await Self.engine(script, chain: .base, now: Self.quotedAt.addingTimeInterval(3 * 86_400)).progress(record) == .depositUnknown)
    }

    /// Um RPC que nao responde: o operador dele fica sem resposta.
    final class Silent: ReaderTransport, @unchecked Sendable {
        let base: Script
        let silent: String
        init(_ base: Script, silent: String) {
            self.base = base
            self.silent = silent
        }

        func send(_ request: ReaderRequest) async throws -> Data {
            if request.url.host == "\(silent).test",
               let body = request.body, let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
               json["method"] as? String == "eth_getTransactionByHash" {
                throw HTTPClient.Failure.timeout
            }
            return try await base.send(request)
        }
    }

    @Test("N2c: \"sem confirmacao\" so com todo operador respondendo sem o hash; um que viu, ou um calado, segue \"Confirmando\"")
    func depositUnknownNeedsEveryOperator() async throws {
        let owner = try Self.owner()
        let record = try Self.acrossRecord(nonce: 9)
        let later = Self.quotedAt.addingTimeInterval(2 * 3_600)
        // Um operador conhece o hash (com a conta e o numero do deposito).
        let seen = Script(chainID: "0x2105")
        seen.transaction(Self.hash("ab"), #"{"hash":"\#(Self.hash("ab"))","from":"\#(owner.checksummed)","nonce":"0x9"}"#)
        #expect(try await Self.engine(seen, chain: .base, now: later).progress(record) == .depositPending)
        // Um operador calado: nao e "todo operador".
        let base = Script(chainID: "0x2105")
        let list = ["a", "b", "c"].map { ProviderPool.Provider(name: $0, baseURL: URL(string: "https://\($0).test")!) }
        let quiet = EVMReader(transport: Silent(base, silent: "c"), rpc: [Chain.base.id: list], history: [:], privateRelays: [])
        let engine = BridgeEngine(iris: CircleIrisClient(), across: AcrossClient(), state: Chain2(), reader: quiet, market: .shared, now: { later })
        #expect(try await engine.progress(record) == .depositPending)
        // Todos respondendo sem ele: "sem confirmacao" (o numero da conta ainda livre, sem prova de que nao entra).
        #expect(try await Self.engine(Script(chainID: "0x2105"), chain: .base, now: later).progress(record) == .depositUnknown)
    }

    // MARK: N4 e informativos

    /// Conta os `eth_getTransactionReceipt` (cada conferencia de candidato le recibos).
    final class Counting: ReaderTransport, @unchecked Sendable {
        let base: Script
        private let lock = NSLock()
        private var receipts = 0
        init(_ base: Script) { self.base = base }
        var count: Int { lock.withLock { receipts } }

        func send(_ request: ReaderRequest) async throws -> Data {
            if let body = request.body, let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
               json["method"] as? String == "eth_getTransactionReceipt" {
                lock.withLock { receipts += 1 }
            }
            return try await base.send(request)
        }
    }

    @Test("N4: a busca da cunhagem roda ja, depois so de 60 e de 120 em 120 segundos; no meio, \"sem conferir\"; a tela aberta pede ja")
    func mintSearchIsSpaced() async throws {
        let record = try Self.record()
        let to = try #require(record.to)
        let owner = try Self.owner()
        let message = try CCTPMessage(try Self.messageBytes(record))
        let script = Script(chainID: "0xa4b1")
        // O candidato que nao confere: cada busca le o recibo dele.
        script.receipt(Self.hash("e1"), Self.receipt([try Self.receivedLog(message), Self.mintLog(message, to: Self.stranger)]))
        let counting = Counting(script)
        let list = ["a", "b", "c"].map { ProviderPool.Provider(name: $0, baseURL: URL(string: "https://\($0).test")!) }
        let reader = EVMReader(transport: counting, rpc: [Chain.arbitrum.id: list], history: [:], privateRelays: [])
        let memo = BridgeMintSearch()
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Date
            init(_ value: Date) { self.value = value }
            var now: Date { lock.withLock { value } }
            func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
        }
        let clock = Clock(Self.quotedAt)
        let engine = BridgeEngine(iris: CircleIrisClient(), across: AcrossClient(), state: Chain2(used: true, candidates: [Self.hash("e1")]),
                                  reader: reader, market: .shared, now: { clock.now }, mintSearch: memo)
        func read() async throws -> BridgeEngine.Progress { try await engine.claimProgress(record, to: to, owner: owner, message: message) }

        #expect(try await read() == .mintedUnverified)
        let first = counting.count
        #expect(first > 0)
        // 6 s depois (a proxima leitura do painel): o resultado guardado, sem rede.
        clock.advance(6)
        #expect(try await read() == .mintedUnverified)
        #expect(counting.count == first)
        // 60 s depois da primeira: busca de novo.
        clock.advance(54)
        #expect(try await read() == .mintedUnverified)
        let second = counting.count
        #expect(second > first)
        // Depois da segunda, o intervalo e de 120 s.
        clock.advance(61)
        #expect(try await read() == .mintedUnverified)
        #expect(counting.count == second)
        clock.advance(60)
        #expect(try await read() == .mintedUnverified)
        let third = counting.count
        #expect(third > second)
        // A tela do andamento aberta: a proxima leitura busca ja.
        clock.advance(1)
        engine.searchMintSoon(record.id)
        #expect(try await read() == .mintedUnverified)
        #expect(counting.count > third)
        #expect(BridgeMintSearch.interval(afterRuns: 1) == 60 && BridgeMintSearch.interval(afterRuns: 5) == 120)
    }

}
