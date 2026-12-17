@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// A prova do cancelamento da CoW (pentest final de 07/12/2026): o `invalidateOrder` grava o maximo em `filledAmount` sem olhar
/// o que havia, entao so os eventos `Trade` do UID, da base ate o bloco do cancelamento, dizem se a ordem executou antes.
@Suite("Prova do cancelamento da CoW")
struct CoWCancelProofTests {
    static let owner = try! EVMAddress("0x00000000000000000000000000000000000000aa")
    static let uid = [UInt8](repeating: 0x5a, count: 32) + owner.bytes + [0x70, 0x00, 0x00, 0x00]
    static let otherUID = [UInt8](repeating: 0x11, count: 32) + owner.bytes + [0x70, 0x00, 0x00, 0x00]
    static let tx = "0x" + String(repeating: "ee", count: 32)
    static let baseHash = "0x" + String(repeating: "b0", count: 32)
    static let cancelHash = "0x" + String(repeating: "c1", count: 32)
    static let base = CoWCancelBase(number: 1_000, hash: baseHash, filled: 0)

    /// Um `Trade` do GPv2Settlement como a rede o devolve (o formato lido na Ethereum em 07/12/2026): o dono no topico 1, e
    /// nos dados os dois tokens, os tres valores, o deslocamento do UID (0xc0), o tamanho (56) e o UID.
    static func trade(uid: [UInt8], owner: EVMAddress = owner, removed: Bool = false, sold: UInt64 = 30) -> JSONValue {
        func word(_ value: UInt64) -> String { String(repeating: "0", count: 48) + String(format: "%016llx", value) }
        let token = String(repeating: "0", count: 24) + String(repeating: "ab", count: 20)
        let padded = Hex.encode(uid) + String(repeating: "0", count: 16)
        let data = token + token + word(sold) + word(1) + word(0) + word(0xc0) + word(56) + padded
        return .object(["address": .string("0x" + Hex.encode(CoWProtocol.settlement.bytes)),
                        "topics": .array([.string(TradeStateReader.cowTradeTopic), .string(TradeStateReader.topic(owner))]),
                        "data": .string("0x" + data), "removed": .bool(removed)])
    }

    /// Duas fontes sinteticas. `logs`: por bloco, os UIDs com `Trade`; `disagree`: a segunda fonte nao mostra os logs.
    final class Fake: OneInchProofReading, @unchecked Sendable {
        var receipts = [OneInchCancelReceipt(number: 1_010, blockHash: CoWCancelProofTests.cancelHash),
                        OneInchCancelReceipt(number: 1_010, blockHash: CoWCancelProofTests.cancelHash)]
        var heights: [UInt64] = [2_000, 2_000]
        var hashes: [UInt64: [String]] = [1_000: [CoWCancelProofTests.baseHash, CoWCancelProofTests.baseHash],
                                          1_010: [CoWCancelProofTests.cancelHash, CoWCancelProofTests.cancelHash]]
        var logs: [UInt64: [[UInt8]]] = [:]
        var cancelBlockLogs: [[UInt8]] = []
        var disagree = false
        var removed = false
        var ranges: [(UInt64, UInt64)] = []

        func hash(_ number: UInt64) -> String {
            if number == receipts.first?.number { return receipts.first?.blockHash ?? "" }
            if number == CoWCancelProofTests.base.number { return CoWCancelProofTests.baseHash }
            return "0x" + String(repeating: "0", count: 48) + String(format: "%016llx", number)
        }

        func blockLinks(_ number: UInt64) async throws -> [OneInchBlockLink] {
            let link = OneInchBlockLink(hash: hash(number), parent: hash(number - 1))
            return [link, link]
        }

        func receipts(_ transaction: String, owner: EVMAddress) async throws -> [OneInchCancelReceipt] { receipts }
        func finalHeights(_ policy: OneInchFinality.Policy) async throws -> [UInt64] { heights }
        func blockHashes(_ number: UInt64) async throws -> [String] { hashes[number] ?? [] }

        func orderFilledLogs(from: UInt64, to: UInt64) async throws -> [[JSONValue]] {
            ranges.append((from, to))
            let found = logs.filter { (from...to).contains($0.key) }.flatMap(\.value).map { CoWCancelProofTests.trade(uid: $0, removed: removed) }
            return [found, disagree ? [] : found]
        }

        func orderFilledLogs(blockHash: String) async throws -> [[JSONValue]] {
            if blockHash == receipts.first?.blockHash {
                let found = cancelBlockLogs.map { CoWCancelProofTests.trade(uid: $0) }
                return [found, found]
            }
            guard let number = UInt64(blockHash.dropFirst(2), radix: 16), hash(number) == blockHash else {
                throw TradeStateError.badResponse("bloco desconhecido")
            }
            let found = (logs[number] ?? []).map { CoWCancelProofTests.trade(uid: $0, removed: removed) }
            return [found, disagree ? [] : found]
        }
    }

    static func outcome(_ fake: Fake, base: CoWCancelBase = base) async throws -> OneInchCancelOutcome {
        try await CoWCancelProver.outcome(fake, chain: .base, owner: owner, uid: uid, transaction: tx, base: base)
    }

    @Test("Os topicos fixos sao o keccak256 das assinaturas dos eventos do GPv2Settlement")
    func topics() {
        func topic(_ signature: String) -> String { "0x" + Hex.encode(Hash.keccak256(Array(signature.utf8))) }
        #expect(TradeStateReader.cowTradeTopic == topic("Trade(address,address,address,uint256,uint256,uint256,bytes)"))
        #expect(TradeStateReader.cowInvalidatedTopic == topic("OrderInvalidated(address,bytes)"))
        #expect(TradeStateReader.topic(Self.owner) == "0x" + String(repeating: "0", count: 62) + "aa")
    }

    @Test("Nenhum Trade do UID desde a base, com o bloco definitivo: a nova pode ser montada")
    func cancelledFirst() async throws {
        let fake = Fake()
        // Execucoes de outras ordens do mesmo dono no meio nao contam.
        fake.logs = [1_005: [Self.otherUID]]
        #expect(try await Self.outcome(fake) == .cancelledFirst)
        // F2: B0 + 1 ate N, perto do cancelamento, vao todos pelo hash; nenhuma faixa numerada.
        #expect(fake.ranges.isEmpty)
    }

    @Test("Um Trade do UID depois da base, ou no bloco do cancelamento: executou antes, e a etapa 2 recusa")
    func filledFirst() async throws {
        let between = Fake()
        between.logs = [1_004: [Self.uid]]
        #expect(try await Self.outcome(between) == .filledFirst)
        let sameBlock = Fake()
        sameBlock.cancelBlockLogs = [Self.uid]
        #expect(try await Self.outcome(sameBlock) == .filledFirst)
        // O log removido por reorganizacao nao conta.
        let removed = Fake()
        removed.logs = [1_004: [Self.uid]]
        removed.removed = true
        #expect(try await Self.outcome(removed) == .cancelledFirst)
    }

    @Test("Fontes discordando, recibos diferentes ou a base fora da cadeia: sem prova (erro); bloco nao definitivo: espera")
    func noProof() async throws {
        let disagree = Fake()
        disagree.logs = [1_004: [Self.uid]]
        disagree.disagree = true
        await #expect(throws: TradeStateError.badResponse("execucoes discordam")) { _ = try await Self.outcome(disagree) }
        let receipts = Fake()
        receipts.receipts[1] = OneInchCancelReceipt(number: 1_011, blockHash: Self.cancelHash)
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(receipts) }
        let reorged = Fake()
        reorged.hashes[1_000] = [Self.baseHash, "0x" + String(repeating: "dd", count: 32)]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(reorged) }
        // O cancelamento num bloco que nao vem depois da base nao prova nada.
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(Fake(), base: CoWCancelBase(number: 1_010, hash: Self.baseHash, filled: 0)) }
        let pending = Fake()
        pending.heights = [2_000, 1_009]
        #expect(try await Self.outcome(pending) == .pendingFinality)
        // O UID de outro dono nunca e provado para este.
        let stranger = try EVMAddress("0x00000000000000000000000000000000000000bb")
        await #expect(throws: (any Error).self) {
            _ = try await CoWCancelProver.outcome(Fake(), chain: .base, owner: stranger, uid: Self.uid, transaction: Self.tx, base: Self.base)
        }
    }

    @Test("O Trade so conta com o contrato, o topico, o dono e o UID certos; os dados curtos ou tortos nao casam")
    func matching() {
        #expect(CoWCancelProver.trades(Self.trade(uid: Self.uid), owner: Self.owner, uid: Self.uid))
        #expect(!CoWCancelProver.trades(Self.trade(uid: Self.otherUID), owner: Self.owner, uid: Self.uid))
        #expect(!CoWCancelProver.trades(Self.trade(uid: Self.uid, removed: true), owner: Self.owner, uid: Self.uid))
        let stranger = try! EVMAddress("0x00000000000000000000000000000000000000bb")
        #expect(!CoWCancelProver.trades(Self.trade(uid: Self.uid, owner: stranger), owner: Self.owner, uid: Self.uid))
        guard case .object(var fields) = Self.trade(uid: Self.uid) else { return }
        fields["address"] = .string("0x" + String(repeating: "12", count: 20))
        #expect(!CoWCancelProver.trades(.object(fields), owner: Self.owner, uid: Self.uid))
        fields = [:]
        if case .object(let original) = Self.trade(uid: Self.uid) { fields = original }
        fields["data"] = .string("0x" + String(repeating: "00", count: 64))
        #expect(!CoWCancelProver.trades(.object(fields), owner: Self.owner, uid: Self.uid))
        // O deslocamento e o tamanho fora dos dados nao estouram nem casam.
        #expect(CoWCancelProver.dynamicBytes([UInt8](repeating: 0xff, count: 64), word: 0) == nil)
        #expect(CoWCancelProver.dynamicBytes([], word: 5) == nil)
    }

    @Test("O recibo do cancelamento tem de trazer o OrderInvalidated deste UID")
    func receiptNamesTheOrder() {
        func receipt(_ uid: [UInt8]) -> JSONValue {
            let word = { (value: UInt64) in String(repeating: "0", count: 48) + String(format: "%016llx", value) }
            let data = word(0x20) + word(56) + Hex.encode(uid) + String(repeating: "0", count: 16)
            return .object(["logs": .array([.object([
                "address": .string("0x" + Hex.encode(CoWProtocol.settlement.bytes)),
                "topics": .array([.string(TradeStateReader.cowInvalidatedTopic), .string(TradeStateReader.topic(Self.owner))]),
                "data": .string("0x" + data),
            ])])])
        }
        #expect(CoWCancelProver.invalidates(receipt(Self.uid), owner: Self.owner, uid: Self.uid))
        // O cancelamento de outra ordem do mesmo dono nao serve de recibo para esta.
        #expect(!CoWCancelProver.invalidates(receipt(Self.otherUID), owner: Self.owner, uid: Self.uid))
        #expect(!CoWCancelProver.invalidates(.object(["logs": .array([])]), owner: Self.owner, uid: Self.uid))
        #expect(!CoWCancelProver.invalidates(.object([:]), owner: Self.owner, uid: Self.uid))
    }
}
