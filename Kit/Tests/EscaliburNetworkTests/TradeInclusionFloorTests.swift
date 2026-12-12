@testable import EscaliburChains
import EscaliburCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburNetwork

/// Um no por host: a altura dele, e o saldo e a autorizacao que ele responde.
final class FloorStub: URLProtocol, @unchecked Sendable {
    struct Node { var height: UInt64; var balance: UInt64 }
    nonisolated(unsafe) private static var nodes: [String: Node] = [:]
    nonisolated(unsafe) private static var fallback = Node(height: 100, balance: 500)
    nonisolated(unsafe) private static var methods: [String] = []
    nonisolated(unsafe) private static var tags: [String] = []
    private static let lock = NSLock()

    static func set(default node: Node, _ special: [String: Node] = [:]) { lock.withLock { fallback = node; nodes = special; methods = []; tags = [] } }
    static var asked: [String] { lock.withLock { methods } }
    /// O bloco pedido em cada `eth_call` e `eth_getBalance` ("latest" ou o numero em hex).
    static var blockTags: [String] { lock.withLock { tags } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let method = json?["method"] as? String ?? ""
        let node = Self.lock.withLock { () -> Node in
            Self.methods.append(method)
            if ["eth_call", "eth_getBalance"].contains(method), let tag = (json?["params"] as? [Any])?.last as? String { Self.tags.append(tag) }
            return Self.nodes[url.host ?? ""] ?? Self.fallback
        }
        func word(_ value: UInt64) -> String { "0x" + String(repeating: "0", count: 48) + String(format: "%016llx", value) }
        let result: String
        switch method {
        case "eth_chainId": result = "0x2105"
        case "eth_blockNumber": result = "0x" + String(node.height, radix: 16)
        case "eth_getCode": result = "0x6000"
        default: result = word(node.balance)
        }
        let id = json?["id"] ?? 1
        let answer = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
        client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!,
                           cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: answer)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// O piso do bloco da prova (revisao de 08/12/2026): as leituras de saldo e autorizacao do plano da troca e da ponte nao
/// aceitam a fonte que ainda nao chegou ao bloco em que a transacao anterior da conta foi incluida.
@Suite("Troca: o saldo e a autorizacao do plano nunca vem de antes da transacao anterior da conta", .serialized)
struct TradeInclusionFloorTests {
    static let owner = try! EVMAddress("0x9d8A62f656a8d1615C1294fd71e9CFb3E4855A4F")
    static let token = try! EVMAddress("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913")
    static let spender = try! EVMAddress("0xC92E8bdf79f0507f65a392b0ab4667716BFE0110")

    static func reader(floor: BigUInt?) async -> (TradeStateReader, [String]) {
        let probe = TradeStateReader()
        let hosts = await probe.readProviders(.base).compactMap { $0.baseURL.host }
        let reader = TradeStateReader(client: HTTPClient(protocolClasses: [FloorStub.self], allowedHosts: Set(hosts)))
        await reader.setInclusionFloor { _, _ in floor }
        await reader.setFloorPause(.milliseconds(1))
        // Nenhum teste espera relogio de verdade: as repeticoes das fontes que falharam vao em milissegundos.
        await reader.setRetryPauses([.milliseconds(1), .milliseconds(1), .milliseconds(1)])
        return (reader, hosts)
    }

    @Test("Sem prova recente, nada muda: nenhuma fonte e perguntada pela altura")
    func noFloor() async throws {
        let (reader, _) = await Self.reader(floor: nil)
        FloorStub.set(default: .init(height: 100, balance: 500))
        let state = try await reader.token(chain: .base, token: Self.token, owner: Self.owner, spender: Self.spender)
        #expect(state.balance == 500 && state.allowance == 500)
        #expect(!FloorStub.asked.contains("eth_blockNumber"))
        #expect(!FloorStub.blockTags.isEmpty && FloorStub.blockTags.allSatisfy { $0 == "latest" })
    }

    @Test("Com a prova: o saldo e a autorizacao sao lidos no bloco conferido de cada fonte, e nao em latest")
    func readsAtCheckedBlock() async throws {
        let (reader, _) = await Self.reader(floor: 100)
        FloorStub.set(default: .init(height: 103, balance: 500))
        _ = try await reader.token(chain: .base, token: Self.token, owner: Self.owner, spender: Self.spender)
        _ = try await reader.quoteAllowance(chain: .base, token: Self.token, owner: Self.owner, spender: Self.spender)
        // 0x67 = 103, o bloco que o `eth_blockNumber` da propria fonte disse (>= piso).
        #expect(FloorStub.blockTags.count >= 6 && FloorStub.blockTags.allSatisfy { $0 == "0x67" })
        // A lista da tela Autorizacoes tambem (aqui pelo Multicall3, um eth_call por fonte).
        FloorStub.set(default: .init(height: 103, balance: 500))
        _ = try? await reader.allowances(chain: .base, owner: Self.owner, pairs: [(token: Self.token, spender: Self.spender)])
        #expect(!FloorStub.blockTags.isEmpty && FloorStub.blockTags.allSatisfy { $0 == "0x67" })
    }

    @Test("Com a prova: a fonte atrasada nao responde pelo saldo nem pela autorizacao; as que chegaram ao piso respondem")
    func laggingSourceIsNotHeard() async throws {
        let (reader, hosts) = await Self.reader(floor: 100)
        // Uma fonte um bloco atras, com o saldo de antes (menor, para o `min` das fontes denuncia-la se entrasse).
        let lagging = try #require(hosts.first)
        FloorStub.set(default: .init(height: 100, balance: 500), [lagging: .init(height: 99, balance: 7)])
        let state = try await reader.token(chain: .base, token: Self.token, owner: Self.owner, spender: Self.spender)
        #expect(state.balance == 500 && state.allowance == 500)
        #expect(FloorStub.asked.contains("eth_blockNumber"))
    }

    @Test("Com a prova e todas as fontes atras: o plano recusa, em vez de ler o estado de antes")
    func allLagging() async throws {
        let (reader, _) = await Self.reader(floor: 100)
        FloorStub.set(default: .init(height: 99, balance: 500))
        await #expect(throws: TradeStateError.self) {
            _ = try await reader.token(chain: .base, token: Self.token, owner: Self.owner, spender: Self.spender)
        }
    }
}
