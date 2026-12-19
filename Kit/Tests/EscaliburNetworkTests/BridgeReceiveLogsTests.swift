import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// A busca da cunhagem do CCTP pelo nonce (auditoria de 19/12/2026, M1): as faixas, o filtro e os hashes candidatos.
@Suite("Ponte: busca do MessageReceived pelo nonce")
struct BridgeReceiveLogsTests {
    @Test("Cinco faixas de 100 blocos da ponta para tras, nunca abaixo do bloco 0")
    func ranges() {
        let ranges = TradeStateReader.receiveLogRanges(head: 1_000)
        #expect(ranges.map(\.to) == [1_000, 900, 800, 700, 600] && ranges.map(\.from) == [901, 801, 701, 601, 501])
        #expect(ranges.allSatisfy { $0.to - $0.from + 1 == TradeStateReader.receiveLogChunk })
        let short = TradeStateReader.receiveLogRanges(head: 150)
        #expect(short.map(\.from) == [51, 0] && short.map(\.to) == [150, 50])
        #expect(TradeStateReader.receiveLogRanges(head: 40).map(\.from) == [0])
    }

    @Test("O filtro e o MessageReceived do MessageTransmitterV2 compilado com o nonce no terceiro topico")
    func filter() {
        let nonce = [UInt8](repeating: 0x42, count: 32)
        let filter = TradeStateReader.receiveLogFilter(nonce: nonce, from: 901, to: 1_000)
        #expect(filter["fromBlock"]?.stringValue == "0x385" && filter["toBlock"]?.stringValue == "0x3e8")
        #expect(filter["address"]?.stringValue == "0x" + Hex.encode(BridgeAllowlist.messageTransmitter.bytes))
        guard case .array(let topics)? = filter["topics"] else { Issue.record("sem topicos"); return }
        #expect(topics.count == 3 && topics[1] == .null)
        #expect(topics[0].stringValue == "0x" + Hex.encode(BridgeArrival.messageReceivedTopic))
        #expect(topics[2].stringValue == "0x" + Hex.encode(nonce))
    }

    @Test("Os hashes candidatos: de 32 bytes, sem repetir, em minusculas")
    func hashes() {
        let good = "0x" + String(repeating: "AB", count: 32)
        let logs: [JSONValue] = [
            .object(["transactionHash": .string(good)]), .object(["transactionHash": .string(good.lowercased())]),
            .object(["transactionHash": .string("0x1234")]), .object(["transactionHash": .null]), .object([:]),
        ]
        #expect(TradeStateReader.receiveHashes(logs) == [good.lowercased()])
    }
}
