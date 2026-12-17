import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// A leitura da faixa da 1inch (revisao de seguranca de 07/12/2026): o contrato le `_raw[x >> 8]` com o `x` recebido
/// (`BitInvalidatorLib.checkSlot`), entao vai o nonce da ordem (`faixa << 8`), e nao a faixa.
@Suite("Leitura da faixa da 1inch")
struct OneInchSlotReadTests {
    @Test("bitInvalidatorForOrder recebe o nonce da ordem (faixa << 8), no contrato da 1inch e no bloco pedido")
    func callEncodesNonce() throws {
        let owner = try EVMAddress("0x00000000000000000000000000000000000000aa")
        let slot: UInt64 = 0x1234_5678
        let params = try TradeStateReader.bitInvalidatorCall(owner: owner, slot: slot, block: "0x10")
        guard case .object(let call) = params[0], case .string(let data)? = call["data"], case .string(let to)? = call["to"] else {
            Issue.record("chamada sem data")
            return
        }
        #expect(to.lowercased() == "0x" + Hex.encode(OneInchProtocol.router.bytes))
        let bytes = try #require(Hex.decode(String(data.dropFirst(2))))
        // seletor (4) + dono (32) + nonce (32)
        #expect(bytes.count == 68)
        #expect(BigUInt(bigEndian: Array(bytes[36..<68])) == BigUInt(slot << 8))
        #expect(params[1] == .string("0x10"))
    }

    @Test("O evento OrderFilled do limit-order-protocol 4 e o seletor de bitInvalidatorForOrder, fixos e conferidos")
    func orderFilledTopic() throws {
        let topic = TradeStateReader.orderFilledTopic
        #expect(topic == "0xfec331350fce78ba658e082a71da20ac9f8d798a99b3c79681c8440cbfe77e07")
        #expect(topic == Hex.encode(Hash.keccak256(Array("OrderFilled(bytes32,uint256)".utf8)), prefix: true))
        let params = try TradeStateReader.bitInvalidatorCall(owner: try EVMAddress("0x00000000000000000000000000000000000000aa"), slot: 1)
        guard case .object(let call) = params[0], case .string(let data)? = call["data"] else {
            Issue.record("chamada sem data")
            return
        }
        #expect(data.lowercased().hasPrefix("0x143e86a7"))
        #expect(Array(Hash.keccak256(Array("bitInvalidatorForOrder(address,uint256)".utf8)).prefix(4)) == [0x14, 0x3e, 0x86, 0xa7])
    }
}

/// A prova do cancelamento da 1inch sem estado historico (revisao de 07/12/2026): recibo nas duas fontes, bloco definitivo,
/// base e bloco do cancelamento na cadeia que vale, e nenhum `OrderFilled` da ordem desde a base.
@Suite("Prova do cancelamento da 1inch")
struct OneInchCancelProofTests {
    static let owner = try! EVMAddress("0x00000000000000000000000000000000000000aa")
    static let hash = [UInt8](repeating: 0x5a, count: 32)
    static let tx = "0x" + String(repeating: "ee", count: 32)
    static let baseHash = "0x" + String(repeating: "b0", count: 32)
    static let cancelHash = "0x" + String(repeating: "c1", count: 32)
    static let base = OneInchCancelBase(number: 1_000, hash: baseHash)

    /// Duas fontes sinteticas. `logs`: por bloco, os hashes de ordem com `OrderFilled`; `disagree`: a segunda fonte diz outra
    /// coisa nos logs. `rangeLimit`: faixa maior que isto e recusada (o limite dos RPCs publicos).
    final class Fake: OneInchProofReading, @unchecked Sendable {
        var receipts: [OneInchCancelReceipt] = [OneInchCancelReceipt(number: 1_010, blockHash: OneInchCancelProofTests.cancelHash),
                                                OneInchCancelReceipt(number: 1_010, blockHash: OneInchCancelProofTests.cancelHash)]
        var heights: [UInt64] = [2_000, 2_000]
        var hashes: [UInt64: [String]] = [1_000: [OneInchCancelProofTests.baseHash, OneInchCancelProofTests.baseHash],
                                          1_010: [OneInchCancelProofTests.cancelHash, OneInchCancelProofTests.cancelHash]]
        var logs: [UInt64: [[UInt8]]] = [:]
        var disagree = false
        var removed = false
        var rangeLimit: UInt64 = .max
        var ranges: [(UInt64, UInt64)] = []
        var cancelBlockLogs: [[UInt8]] = []

        func receipts(_ transaction: String, owner: EVMAddress) async throws -> [OneInchCancelReceipt] { receipts }
        func finalHeights(_ policy: OneInchFinality.Policy) async throws -> [UInt64] { heights }
        func blockHashes(_ number: UInt64) async throws -> [String] { hashes[number] ?? ["0x" + String(repeating: "00", count: 32), "0x" + String(repeating: "00", count: 32)] }

        func log(_ hash: [UInt8]) -> JSONValue {
            .object(["address": .string("0x" + Hex.encode(OneInchProtocol.router.bytes)),
                     "topics": .array([.string(TradeStateReader.orderFilledTopic)]),
                     "data": .string("0x" + Hex.encode(hash) + String(repeating: "0", count: 64)),
                     "removed": .bool(removed)])
        }

        func orderFilledLogs(from: UInt64, to: UInt64) async throws -> [[JSONValue]] {
            if to - from + 1 > rangeLimit { throw TradeStateError.badResponse("faixa grande") }
            ranges.append((from, to))
            let found = logs.filter { (from...to).contains($0.key) }.flatMap(\.value).map(log)
            return [found, disagree ? [] : found]
        }

        func orderFilledLogs(blockHash: String) async throws -> [[JSONValue]] {
            let found = cancelBlockLogs.map(log)
            return [found, found]
        }
    }

    static func outcome(_ fake: Fake, chain: Chain = .base) async throws -> OneInchCancelOutcome {
        try await OneInchCancelProver.outcome(fake, chain: chain, owner: owner, orderHash: hash, transaction: tx, base: base)
    }

    @Test("Nenhuma execucao da ordem desde a base, com o bloco definitivo: cancelada antes")
    func cancelledFirst() async throws {
        let fake = Fake()
        // Execucoes de outras ordens no meio nao contam.
        fake.logs = [1_005: [[UInt8](repeating: 0x11, count: 32)]]
        #expect(try await Self.outcome(fake) == .cancelledFirst)
        // A faixa lida e B0 + 1 ate N - 1.
        #expect(fake.ranges.first?.0 == 1_001 && fake.ranges.last?.1 == 1_009)
    }

    @Test("A execucao da ordem entre a base e o cancelamento, ou no bloco dele: executou antes")
    func filledFirst() async throws {
        let between = Fake()
        between.logs = [1_004: [Self.hash]]
        #expect(try await Self.outcome(between) == .filledFirst)
        let sameBlock = Fake()
        sameBlock.cancelBlockLogs = [Self.hash]
        #expect(try await Self.outcome(sameBlock) == .filledFirst)
        // O log removido por reorganizacao nao conta.
        let removed = Fake()
        removed.logs = [1_004: [Self.hash]]
        removed.removed = true
        #expect(try await Self.outcome(removed) == .cancelledFirst)
    }

    @Test("B1: o bloco do cancelamento ainda nao definitivo numa das fontes: espera, nada decidido")
    func pendingFinality() async throws {
        let fake = Fake()
        fake.heights = [2_000, 1_009]
        #expect(try await Self.outcome(fake) == .pendingFinality)
        fake.heights = [1_010, 1_010]
        #expect(try await Self.outcome(fake) == .cancelledFirst)
        // Regra de 16/12/2026: o recibo minerado basta. A altura de cada fonte e o ultimo bloco dela, em toda rede.
        for chain in [Chain.ethereum, .base, .arbitrum, .polygon, .bnb, .avalanche, .linea] {
            let policy = OneInchFinality.policy(chain)
            #expect(policy.tag == nil && policy.confirmations == 0)
            #expect(OneInchFinality.height(tagged: nil, latest: 1_000, policy: policy) == 1_000)
        }
        // O bloco do recibo ja nas duas fontes: decide na hora (sem esperar o `safe`).
        fake.heights = [1_010, 1_010]
        #expect(try await Self.outcome(fake) == .cancelledFirst)
    }

    @Test("B1: recibos, blocos e logs das fontes tem de concordar; a base e o cancelamento na cadeia que vale")
    func sourcesMustAgree() async throws {
        // Recibos em blocos diferentes (uma fonte numa cadeia reorganizada).
        let split = Fake()
        split.receipts = [OneInchCancelReceipt(number: 1_010, blockHash: Self.cancelHash),
                          OneInchCancelReceipt(number: 1_010, blockHash: "0x" + String(repeating: "c2", count: 32))]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(split) }
        // Um recibo so: sem prova.
        let lone = Fake()
        lone.receipts = [lone.receipts[0]]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(lone) }
        // O bloco do cancelamento mudou de hash depois do recibo (reorganizacao).
        let reorg = Fake()
        reorg.hashes[1_010] = [Self.cancelHash, "0x" + String(repeating: "c3", count: 32)]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(reorg) }
        // A base saiu da cadeia.
        let baseGone = Fake()
        baseGone.hashes[1_000] = ["0x" + String(repeating: "b1", count: 32), "0x" + String(repeating: "b1", count: 32)]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(baseGone) }
        // As fontes discordam nos logs.
        let logs = Fake()
        logs.logs = [1_004: [Self.hash]]
        logs.disagree = true
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(logs) }
        // O cancelamento antes da base (nao pode ser): sem prova.
        let early = Fake()
        early.receipts = [OneInchCancelReceipt(number: 999, blockHash: Self.cancelHash), OneInchCancelReceipt(number: 999, blockHash: Self.cancelHash)]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(early) }
    }

    @Test("M3: os logs por faixas limitadas; a faixa recusada pelo RPC e dividida; longa demais, sem prova")
    func chunkedLogs() async throws {
        let fake = Fake()
        fake.receipts = [OneInchCancelReceipt(number: 3_500, blockHash: Self.cancelHash), OneInchCancelReceipt(number: 3_500, blockHash: Self.cancelHash)]
        fake.hashes[3_500] = [Self.cancelHash, Self.cancelHash]
        fake.heights = [4_000, 4_000]
        fake.logs = [3_200: [Self.hash]]
        fake.rangeLimit = 500
        #expect(try await Self.outcome(fake) == .filledFirst)
        #expect(fake.ranges.allSatisfy { $0.1 - $0.0 + 1 <= 500 })
        #expect(fake.ranges.first?.0 == 1_001)
        // Mais que o maximo de blocos: sem prova.
        let far = Fake()
        let n = Self.base.number + OneInchCancelProver.maxSpan + 1
        far.receipts = [OneInchCancelReceipt(number: n, blockHash: Self.cancelHash), OneInchCancelReceipt(number: n, blockHash: Self.cancelHash)]
        far.hashes[n] = [Self.cancelHash, Self.cancelHash]
        far.heights = [n, n]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(far) }
    }
}
