@testable import EscaliburChains
import EscaliburCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburNetwork

/// Um no por host para a leitura agrupada (C1): a altura, o saldo nativo, o do token e a allowance que ele responde, o
/// atraso da resposta e se ele responde (HTTP 429 quando `silent`). Responde o `aggregate3` do Multicall3 de verdade, uma
/// resposta por subchamada.
final class GroupedStub: URLProtocol, @unchecked Sendable {
    struct Node {
        var height: UInt64 = 100
        var native: UInt64 = 900
        var token: UInt64 = 500
        var allowance: UInt64 = 40
        var delay: Double = 0
        var silent = false
        /// O que `block.number` diz dentro de um contrato. Na Arbitrum e o bloco da L1; nas outras redes, a propria altura (nil).
        var contractBlock: UInt64? = nil
        /// A allowance que a sonda da retirada le depois do `approve(spender, 0)` simulado.
        var allowanceAfterRevoke: UInt64 = 0
    }

    nonisolated(unsafe) private static var nodes: [String: Node] = [:]
    nonisolated(unsafe) private static var asked: [String: [String]] = [:]
    private static let lock = NSLock()

    nonisolated(unsafe) private static var chainID = "0x2105"
    nonisolated(unsafe) private static var blockTargets: [String] = []

    static func set(_ special: [String: Node], chainID id: String = "0x2105") { lock.withLock { nodes = special; asked = [:]; chainID = id; blockTargets = [] } }
    /// O contrato da primeira subchamada de cada `aggregate3` (quem diz o bloco).
    static var firstTargets: [String] { lock.withLock { blockTargets } }
    static func methods(_ host: String) -> [String] { lock.withLock { asked[host] ?? [] } }
    static var hostsAsked: Set<String> { lock.withLock { Set(asked.filter { $0.value.contains { $0 != "eth_chainId" } }.keys) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    static let blockNumber = Hex.encode(try! ABIFunction("getBlockNumber()").selector)
    static let arbBlockNumber = Hex.encode(try! ABIFunction("arbBlockNumber()").selector)
    static let ethBalance = Hex.encode(try! ABIFunction("getEthBalance(address)").selector)
    static let balanceOf = Hex.encode(Array(ERC20.balanceOf(owner: .zero).prefix(4)))
    static let allowanceOf = Hex.encode(Array(ERC20.allowance(owner: .zero, spender: .zero).prefix(4)))

    override func startLoading() {
        guard let url = request.url, let client else { return }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 8_192)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let method = json?["method"] as? String ?? ""
        let host = url.host ?? ""
        let node = Self.lock.withLock { () -> Node in
            Self.asked[host, default: []].append(method)
            return Self.nodes[host] ?? Node()
        }
        func word(_ value: UInt64) -> [UInt8] { [UInt8](repeating: 0, count: 24) + withUnsafeBytes(of: value.bigEndian) { Array($0) } }
        func hex(_ bytes: [UInt8]) -> String { "0x" + Hex.encode(bytes) }
        var result: Any = hex(word(node.token))
        switch method {
        case "eth_chainId": result = Self.lock.withLock { Self.chainID }
        case "eth_blockNumber": result = "0x" + String(node.height, radix: 16)
        case "eth_getCode": result = "0x6000"
        case "eth_getTransactionCount": result = "0x7"
        case "eth_simulateV1":
            // Uma resposta por chamada pedida; a ultima devolve a allowance que sobrou (a sonda da retirada).
            let payload = (json?["params"] as? [Any])?.first as? [String: Any]
            let calls = ((payload?["blockStateCalls"] as? [[String: Any]])?.first?["calls"] as? [Any]) ?? []
            result = [["calls": calls.indices.map { index -> [String: Any] in
                ["status": "0x1", "gasUsed": "0x6f54", "logs": [Any](),
                 "returnData": index == calls.count - 1 ? hex(word(node.allowanceAfterRevoke)) : "0x"]
            }]]
        case "eth_feeHistory": result = ["baseFeePerGas": ["0x10", "0x10"], "reward": [["0x1", "0x2", "0x3"]]]
        case "eth_call":
            let params = json?["params"] as? [Any]
            let call = params?.first as? [String: Any]
            let data = (call?["data"] as? String).flatMap { Hex.decode(String($0.dropFirst(2))) } ?? []
            if let calls = try? ABI.decode([.array(.tuple([.address, .bool, .bytes]))], from: Array(data.dropFirst(4))).first,
               case .array(let items) = calls {
                if case .tuple(let first)? = items.first, case .address(let target) = first[0] {
                    Self.lock.withLock { Self.blockTargets.append(target.checksummed.lowercased()) }
                }
                let answers: [ABIValue] = items.map { item in
                    guard case .tuple(let fields) = item, case .bytes(let inner) = fields[2] else { return .tuple([.bool(false), .bytes([])]) }
                    let selector = Hex.encode(Array(inner.prefix(4)))
                    let value: [UInt8]
                    switch selector {
                    case Self.blockNumber: value = word(node.contractBlock ?? node.height)
                    case Self.arbBlockNumber: value = word(node.height)
                    case Self.ethBalance: value = word(node.native)
                    case Self.balanceOf: value = word(node.token)
                    case Self.allowanceOf where inner.count == 68: value = word(node.allowance)
                    default: value = word(node.allowance) + word(UInt64(1_900_000_000)) + word(0)
                    }
                    return .tuple([.bool(true), .bytes(value)])
                }
                let encoded = try! ABI.encode([.array(answers)], types: [.array(.tuple([.bool, .bytes]))])
                result = hex(encoded)
            }
        default: break
        }
        let id = json?["id"] ?? 1
        let status = node.silent && method != "eth_chainId" ? 429 : 200
        let answer = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
        let deliver = {
            // A fonte lenta que a leitura ja largou (`stopLoading`) nao entrega mais nada, como o `AndroidURLProtocol`: o
            // URLSession do Android (FoundationNetworking) para o processo inteiro com a entrega de uma tarefa que ele ja fechou
            // ("Trying to access a behaviour for a task that in not in the registry", TaskRegistry.swift:118, no emulador em
            // 10/12/2026, 3 s depois de "Fonte lenta"); o da Apple a ignora.
            guard self.stopLock.withLock({ !self.stopped }) else { return }
            client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!,
                               cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: answer)
            client.urlProtocolDidFinishLoading(self)
        }
        // No Android, o `asyncAfter` pede um bloco Sendable: a entrega vai numa caixa (so o teste a usa, numa fila so).
        struct Delivery: @unchecked Sendable { let run: () -> Void }
        let boxed = Delivery(run: deliver)
        if node.delay > 0 { DispatchQueue.global().asyncAfter(deadline: .now() + node.delay) { boxed.run() } } else { deliver() }
    }

    private let stopLock = NSLock()
    private var stopped = false

    override func stopLoading() { stopLock.withLock { stopped = true } }
}

/// C1 e C2 (08/12/2026): a leitura do plano agrupada num `eth_call` ao Multicall3 por fonte, duas fontes sorteadas e uma
/// terceira so quando uma falha ou demora. As travas sao as de antes: duas fontes de operadores distintos, o menor saldo e
/// a menor allowance, o piso da prova de inclusao; e agora as duas fontes a no maximo um minuto de cadeia uma da outra.
@Suite("Troca: leitura agrupada e fontes sorteadas sem afrouxar as duas fontes", .serialized)
struct TradeGroupedReadTests {
    static let owner = try! EVMAddress("0x9d8A62f656a8d1615C1294fd71e9CFb3E4855A4F")
    static let token = try! EVMAddress("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913")
    static let spender = try! EVMAddress("0xC92E8bdf79f0507f65a392b0ab4667716BFE0110")

    static func reader(floor: BigUInt? = nil, chain: Chain = .base) async -> (TradeStateReader, [String]) {
        let probe = TradeStateReader()
        let hosts = await probe.readProviders(chain).compactMap { $0.baseURL.host }
        let reader = TradeStateReader(client: HTTPClient(protocolClasses: [GroupedStub.self], allowedHosts: Set(hosts)))
        await reader.setInclusionFloor { _, _ in floor }
        await reader.setFloorPause(.milliseconds(1))
        await reader.setHedgeDelay(.milliseconds(50))
        // Nenhum teste espera relogio de verdade: as repeticoes das fontes que falharam vao em milissegundos.
        await reader.setRetryPauses([.milliseconds(1), .milliseconds(1), .milliseconds(1)])
        return (reader, hosts)
    }

    @Test("Uma leitura por fonte traz bloco, saldo, token e allowance; so duas fontes sao perguntadas quando respondem")
    func groupedTwoSources() async throws {
        let (reader, hosts) = await Self.reader()
        #expect(hosts.count >= 3)
        GroupedStub.set([:])
        let readings = try await reader.accountReadings(chain: .base, owner: Self.owner, token: Self.token, spender: Self.spender, permit2Spender: nil)
        #expect(readings.count == 2)
        #expect(readings.allSatisfy { $0.block == 100 && $0.native == 900 && $0.token == 500 && $0.allowance == 40 })
        #expect(GroupedStub.hostsAsked.count == 2)
        for host in GroupedStub.hostsAsked { #expect(GroupedStub.methods(host).filter { $0 != "eth_chainId" } == ["eth_call"]) }
    }

    @Test("Fonte que mente para cima no saldo e na allowance: vale o menor das duas, como antes")
    func lyingSourceTakesMinimum() async throws {
        let (reader, hosts) = await Self.reader()
        let liar = try #require(hosts.first)
        GroupedStub.set([liar: .init(native: 9_000_000, token: 9_000_000, allowance: 9_000_000)])
        let readings = try await reader.accountReadings(chain: .base, owner: Self.owner, token: Self.token, spender: Self.spender, permit2Spender: nil)
        #expect(readings.count == 2)
        #expect(readings.compactMap(\.token).min() == 500 && readings.compactMap(\.allowance).min() == 40)
        #expect(readings.map(\.native).min() == 900)
    }

    @Test("Fonte muda (429): outra e perguntada e a leitura fecha com duas; sem duas fontes, falha")
    func silentSource() async throws {
        let (reader, hosts) = await Self.reader()
        let silent = try #require(hosts.first)
        GroupedStub.set([silent: .init(silent: true)])
        let readings = try await reader.accountReadings(chain: .base, owner: Self.owner, token: Self.token, spender: nil, permit2Spender: nil)
        #expect(readings.count == 2)

        let (alone, _) = await Self.reader()
        GroupedStub.set(Dictionary(uniqueKeysWithValues: hosts.dropFirst().map { ($0, GroupedStub.Node(silent: true)) }))
        await #expect(throws: TradeStateError.self) {
            _ = try await alone.accountReadings(chain: .base, owner: Self.owner, token: Self.token, spender: nil, permit2Spender: nil)
        }
    }

    @Test("Fonte lenta: depois do prazo curto entra outra, sem esperar a lenta")
    func slowSourceIsHedged() async throws {
        let (reader, hosts) = await Self.reader()
        let slow = try #require(hosts.first)
        GroupedStub.set([slow: .init(delay: 3)])
        let start = Date()
        let readings = try await reader.accountReadings(chain: .base, owner: Self.owner, token: nil, spender: nil, permit2Spender: nil)
        #expect(readings.count == 2)
        #expect(Date().timeIntervalSince(start) < 2)
    }

    @Test("Fontes longe uma da outra: a atrasada nao responde; com so ela e a adiantada, a leitura falha")
    func distantBlocks() async throws {
        let (reader, hosts) = await Self.reader()
        let behind = try #require(hosts.first)
        // A fonte atrasada, 10 minutos de cadeia atras na Base, com o saldo de antes (menor, para o `min` denuncia-la).
        var far = [String: GroupedStub.Node]()
        for host in hosts.dropFirst() { far[host] = .init(height: 400) }
        far[behind] = .init(height: 100, native: 7, token: 7)
        GroupedStub.set(far)
        let readings = try await reader.accountReadings(chain: .base, owner: Self.owner, token: Self.token, spender: Self.spender, permit2Spender: nil)
        #expect(readings.count == 2 && readings.allSatisfy { $0.block == 400 && $0.native == 900 })

        // Tres fontes cada uma num trecho da cadeia: nao ha duas no mesmo trecho, e a leitura falha.
        let (strict, _) = await Self.reader()
        var nodes = [String: GroupedStub.Node]()
        for (index, host) in hosts.enumerated() { nodes[host] = .init(height: 100 + UInt64(index) * 300) }
        GroupedStub.set(nodes)
        await #expect(throws: TradeStateError.self) {
            _ = try await strict.accountReadings(chain: .base, owner: Self.owner, token: Self.token, spender: Self.spender, permit2Spender: nil)
        }
    }

    @Test("B1: uma fonte dizendo um bloco gigante nao derruba a leitura; valem as duas que estao perto uma da outra")
    func giantBlockFromOneSource() async throws {
        let (reader, hosts) = await Self.reader(floor: 100)
        #expect(hosts.count >= 3)
        var nodes = [String: GroupedStub.Node]()
        for host in hosts { nodes[host] = .init(height: 105) }
        // A que mente a altura mente tambem o saldo, para cima e para baixo: nenhum dos dois entra.
        nodes[hosts[0]] = .init(height: 9_000_000_000_000, native: 1, token: 9_000_000, allowance: 9_000_000)
        GroupedStub.set(nodes)
        for _ in 0..<6 {
            let readings = try await reader.accountReadings(chain: .base, owner: Self.owner, token: Self.token, spender: Self.spender, permit2Spender: nil)
            #expect(readings.count == 2 && readings.allSatisfy { $0.block == 105 && $0.native == 900 && $0.token == 500 && $0.allowance == 40 })
        }
        #expect(TradeStateReader.closePair([], spread: 30) == nil)
    }

    // MARK: A1, o bloco da rede na Arbitrum

    @Test("A1: a subchamada do bloco e o arbBlockNumber do ArbSys na Arbitrum e o getBlockNumber do Multicall3 nas outras")
    func blockNumberCallPerChain() throws {
        let arbitrum = Multicall3.blockNumberCall(on: .arbitrum)
        #expect(arbitrum.target == (try EVMAddress("0x0000000000000000000000000000000000000064")))
        #expect(arbitrum.data == [0xa3, 0xb1, 0xb3, 0x1d])
        for chain in Chain.all where Multicall3.isDeployed(on: chain) && chain.evmChainID != 42161 {
            let call = Multicall3.blockNumberCall(on: chain)
            #expect(call.target == Multicall3.address && call.data == [0x42, 0xcb, 0xb1, 0x5c], "\(chain.id)")
        }
    }

    @Test("A1: na Arbitrum, piso da L2 (eth_blockNumber) com block.number da L1 no contrato: a leitura fecha, e o bloco e o da L2")
    func arbitrumFloorIsL2() async throws {
        // Os numeros medidos em 08/12/2026: eth_blockNumber ~531 milhoes, block.number no contrato ~26,6 milhoes.
        let (reader, hosts) = await Self.reader(floor: 531_342_900, chain: .arbitrum)
        var nodes = [String: GroupedStub.Node]()
        for host in hosts { nodes[host] = .init(height: 531_342_973, contractBlock: 26_583_792) }
        GroupedStub.set(nodes, chainID: "0xa4b1")
        let readings = try await reader.accountReadings(chain: .arbitrum, owner: Self.owner, token: Self.token, spender: Self.spender, permit2Spender: nil)
        #expect(readings.count == 2 && readings.allSatisfy { $0.block == 531_342_973 && $0.native == 900 })
        #expect(GroupedStub.firstTargets.allSatisfy { $0 == "0x0000000000000000000000000000000000000064" } && !GroupedStub.firstTargets.isEmpty)
        // O `network()` e o que as outras leituras da conta usam (retirada, ordem limite, cancelamento).
        #expect(try await reader.network(chain: .arbitrum, owner: Self.owner).nativeBalance == 900)

        // A distancia entre as fontes tambem conta em blocos da L2: 240 por minuto, e nao os 5 da L1.
        #expect(TradeStateReader.maxBlockSpread(.arbitrum) == 240)
        nodes[hosts[0]] = .init(height: 531_342_973 - 200, contractBlock: 26_583_792)
        GroupedStub.set(nodes, chainID: "0xa4b1")
        let (near, _) = await Self.reader(chain: .arbitrum)
        #expect(try await near.accountReadings(chain: .arbitrum, owner: Self.owner, token: nil, spender: nil, permit2Spender: nil).count == 2)
    }

    // MARK: B5, a retirada simulada zera a autorizacao

    @Test("B5: a simulacao da retirada le a allowance depois do approve(0) e exige zero")
    func revokeProbe() async throws {
        let (reader, hosts) = await Self.reader()
        let data = ERC20.approve(spender: Self.spender, amount: 0)
        GroupedStub.set([:])
        #expect(try await reader.revokeGas(chain: .base, owner: Self.owner, token: Self.token, spender: Self.spender, data: data) == 0x6f54)
        // O token cujo approve "da certo" sem zerar: a retirada nao e montada.
        var nodes = [String: GroupedStub.Node]()
        for host in hosts { nodes[host] = .init(allowanceAfterRevoke: 40) }
        GroupedStub.set(nodes)
        await #expect(throws: TradeStateError.badResponse("a retirada nao deixa a autorizacao no valor pedido")) {
            _ = try await reader.revokeGas(chain: .base, owner: Self.owner, token: Self.token, spender: Self.spender, data: data)
        }
    }

    // MARK: A espera do `collect`

    @Test("Sem fonte que falhou para repetir, a leitura que nao fecha falha na hora, sem as pausas de 0,5, 1,5 e 3 s")
    func noRetryPauseWithoutFailedSources() async throws {
        let reader = TradeStateReader(client: HTTPClient(protocolClasses: [GroupedStub.self], allowedHosts: ["a.test", "b.test"]))
        GroupedStub.set([:])
        // Dois enderecos do mesmo dono: respondem os dois, e nao ha segundo dono.
        let providers = ["a", "b"].map { ProviderPool.Provider(name: $0, baseURL: URL(string: "https://\($0).test")!, operatorName: "um") }
        let start = ContinuousClock.now
        await #expect(throws: TradeStateError.self) {
            _ = try await reader.collect(providers, count: 2, what: "teste") { provider in
                try await reader.rpc(provider, chain: .base, "eth_blockNumber", [], as: String.self)
            }
        }
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test("Piso da prova de inclusao na leitura agrupada: o bloco que vem junto decide, sem eth_blockNumber")
    func floorFromSameCall() async throws {
        let (reader, hosts) = await Self.reader(floor: 100)
        let lagging = try #require(hosts.first)
        GroupedStub.set([lagging: .init(height: 99, native: 7)])
        let readings = try await reader.accountReadings(chain: .base, owner: Self.owner, token: nil, spender: nil, permit2Spender: nil)
        #expect(readings.count == 2 && readings.allSatisfy { $0.block >= 100 && $0.native == 900 })
        for host in hosts { #expect(!GroupedStub.methods(host).contains("eth_blockNumber")) }
    }

    @Test("Autorizacoes: um eth_call por fonte com todos os pares; vale o maior das duas, e uma fonte que diz zero nao esconde")
    func allowanceList() async throws {
        let (reader, hosts) = await Self.reader()
        GroupedStub.set([:])
        let pairs = [(token: Self.token, spender: Self.spender), (token: Self.token, spender: Self.owner)]
        #expect(try await reader.allowances(chain: .base, owner: Self.owner, pairs: pairs) == [40, 40])
        #expect(GroupedStub.hostsAsked.count == 2)
        for host in GroupedStub.hostsAsked { #expect(GroupedStub.methods(host).filter { $0 != "eth_chainId" } == ["eth_call"]) }
        let liar = try #require(hosts.first)
        GroupedStub.set([liar: .init(allowance: 0)])
        #expect(try await reader.allowances(chain: .base, owner: Self.owner, pairs: pairs) == [40, 40])
    }

    @Test("network(): nonce, taxas e saldo com a leitura agrupada")
    func networkState() async throws {
        let (reader, _) = await Self.reader()
        GroupedStub.set([:])
        let state = try await reader.network(chain: .base, owner: Self.owner)
        #expect(state.nativeBalance == 900 && state.pendingNonces == [7, 7])
    }
}
