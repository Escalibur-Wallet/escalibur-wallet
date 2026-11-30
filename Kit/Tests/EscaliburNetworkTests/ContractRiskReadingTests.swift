import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// A busca da leitura de contrato: `EVMReader.contractEvidence` contra uma rede de mentira
/// que responde por endereco (codigo, armazenamento e `eth_call`), com um provedor podendo
/// divergir do outro; e o mint da Solana em `jsonParsed` das respostas gravadas
/// (FixturesSolana/). Sem rede.
@Suite("Leitura de contrato: busca na EVM e mint da Solana")
struct ContractRiskReadingTests {
    static let token = try! EVMAddress("0x1111111111111111111111111111111111111111")
    static let implementation = try! EVMAddress("0x2222222222222222222222222222222222222222")
    static let admin = try! EVMAddress("0x3333333333333333333333333333333333333333")
    static let owner = try! EVMAddress("0x4444444444444444444444444444444444444444")
    static let second = try! EVMAddress("0x5555555555555555555555555555555555555555")
    static let beacon = try! EVMAddress("0x6666666666666666666666666666666666666666")

    /// Codigo com o despachante reduzido: `DUP1 PUSH4 seletor EQ POP` por funcao e STOP.
    static func dispatcher(_ functions: [EVMKnownFunction]) -> [UInt8] {
        functions.flatMap { function -> [UInt8] in [0x80, 0x63] + EVMKnownFunctions.calldata(function) + [0x14, 0x50] } + [0x00]
    }

    /// Um proxy que le `slot` e delega: PUSH32 slot SLOAD GAS DELEGATECALL STOP.
    static func proxy(_ slot: [UInt8]) -> [UInt8] { [0x7f] + slot + [0x54, 0x5a, 0xf4, 0x00] }

    static func hex(_ bytes: [UInt8]) -> String { Hex.encode(bytes, prefix: true) }
    static func word(_ address: EVMAddress) -> String { hex([UInt8](repeating: 0, count: 12) + address.bytes) }
    static func word(_ value: UInt8) -> String { hex([UInt8](repeating: 0, count: 31) + [value]) }
    static let zeroWord = word(UInt8(0))
    static func key(_ address: EVMAddress) -> String { address.checksummed.lowercased() }
    static func call(_ function: EVMKnownFunction) -> String { hex(EVMKnownFunctions.calldata(function)) }

    static let implementationFunctions = EVMKnownFunctions.tokenBasics + [
        EVMKnownFunctions.approve, EVMKnownFunctions.decimals, EVMKnownFunctions.totalSupply, EVMKnownFunctions.owner,
        EVMKnownFunctions.paused, EVMKnownFunctions.powers[.blocklist]![0],
    ]

    /// Uma rede: codigo por endereco, armazenamento por endereco e slot, e o retorno de
    /// `eth_call` por endereco e calldata (sem entrada: revert). `divergent`: o que o
    /// provedor "b" responde diferente, por metodo e um trecho do pedido.
    struct World {
        var code: [String: [UInt8]] = [:]
        var storage: [String: [String: String]] = [:]
        var calls: [String: [String: String]] = [:]
        var divergent: [(method: String, match: String, answer: Data)] = []
    }

    static func transport(_ world: World) throws -> FixtureTransport {
        let chainID = try ReaderFixtures.data("evm", "eth_chainId-ethereum")
        let head = try ReaderFixtures.data("evm", "eth_blockNumber-ethereum")
        return FixtureTransport([{ request, body in
            let params = FixtureTransport.params(body)
            let method = FixtureTransport.method(body) ?? ""
            if request.url.host == "b.test", let text = request.body.map({ String(decoding: $0, as: UTF8.self) }),
               let special = world.divergent.first(where: { $0.method == method && text.lowercased().contains($0.match.lowercased()) }) {
                return special.answer
            }
            switch method {
            case "eth_chainId": return chainID
            case "eth_blockNumber": return head
            case "eth_getCode":
                guard case .string(let address)? = params.first else { return nil }
                return rpcResult("\"\(hex(world.code[address.lowercased()] ?? []))\"")
            case "eth_getStorageAt":
                guard params.count == 3, case .string(let address) = params[0], case .string(let slot) = params[1] else { return nil }
                return rpcResult("\"\(world.storage[address.lowercased()]?[slot.lowercased()] ?? zeroWord)\"")
            case "eth_call":
                guard case .object(let call)? = params.first, case .string(let to)? = call["to"], case .string(let data)? = call["data"] else { return nil }
                guard let answer = world.calls[to.lowercased()]?[data.lowercased()] else { return rpcError(code: 3, message: "execution reverted") }
                return rpcResult("\"\(answer)\"")
            default:
                return nil
            }
        }])
    }

    static func reader(_ transport: FixtureTransport, providers: [String] = ["a", "b"]) -> EVMReader {
        EVMReader(transport: transport, rpc: ["ethereum": providers.map { testProviders($0)[0] }], history: [:], privateRelays: [])
    }

    static func bodies(_ transport: FixtureTransport, _ method: String) -> [StrictJSON] {
        transport.requests.compactMap { $0.body.flatMap { try? StrictJSON.parse($0) } }.filter { FixtureTransport.method($0) == method }
    }

    /// O token de sempre: proxy EIP-1967 para uma implementacao com dono, pausa e bloqueio.
    static func proxiedToken() -> World {
        var world = World()
        world.code[key(token)] = proxy(EVMProxySlots.implementation)
        world.code[key(implementation)] = dispatcher(implementationFunctions)
        world.storage[key(token)] = [hex(EVMProxySlots.implementation): word(implementation), hex(EVMProxySlots.admin): word(admin)]
        world.calls[key(token)] = [
            call(EVMKnownFunctions.owner): word(owner), call(EVMKnownFunctions.paused): word(UInt8(1)),
            call(EVMKnownFunctions.decimals): word(UInt8(6)), call(EVMKnownFunctions.totalSupply): zeroWord,
        ]
        return world
    }

    // MARK: Cadeia de proxy

    @Test("Proxy EIP-1967: slots no bloco fixado, implementacao e sondas, em dois provedores")
    func eip1967Proxy() async throws {
        let transport = try Self.transport(Self.proxiedToken())
        let evidence = try await Self.reader(transport).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(evidence.proxies == [EVMProxyReading(kind: .eip1967, implementation: Self.implementation, admin: Self.admin, confirmed: true)])
        #expect(evidence.chainProblem == nil)
        #expect(evidence.logic?.selectors == Set(Self.implementationFunctions.map(\.selector)))
        #expect(evidence.owner == .active(Self.owner))
        #expect(evidence.paused == true && evidence.decimals == 6 && evidence.totalSupply == BigUInt() && evidence.unreadProbes.isEmpty)
        // Os cinco slots, cada um em dois provedores, no endereco lido e no bloco fixado.
        let storage = Self.bodies(transport, "eth_getStorageAt")
        #expect(storage.count == 10)
        #expect(storage.allSatisfy { FixtureTransport.params($0).last != .string("latest") && FixtureTransport.params($0).first == .string(Self.token.checksummed) })

        let risk = ContractRisk.assess(evm: evidence, subject: .token(listed: false))
        #expect(risk.verdict == .caution)
        #expect(risk.findings.contains(.upgradeableProxy(kind: .eip1967, implementation: Self.implementation, admin: Self.admin)))
        #expect(risk.findings.contains(.ownerPower(.blocklist, signatures: ["blacklist(address)"])))
        #expect(risk.findings.contains(.paused) && risk.findings.contains(.zeroSupply) && risk.findings.contains(.owner(Self.owner)))
    }

    @Test("Clone e contrato comum: os slots sao lidos sempre; o comum sem achado")
    func cloneAndPlain() async throws {
        var world = Self.proxiedToken()
        world.code[Self.key(Self.token)] = [UInt8](hex: "363d3d373d3d3d363d73")! + Self.implementation.bytes + [UInt8](hex: "5af43d82803e903d91602b57fd5bf3")!
        world.storage = [:]
        let evidence = try await Self.reader(try Self.transport(world)).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(evidence.proxies == [EVMProxyReading(kind: .minimalClone, implementation: Self.implementation, admin: nil)])
        #expect(evidence.logic?.has(EVMKnownFunctions.transfer.selector) == true)
        #expect(evidence.owner == .active(Self.owner))

        var plain = World()
        plain.code[Self.key(Self.token)] = Self.dispatcher(EVMKnownFunctions.tokenBasics + [EVMKnownFunctions.approve])
        let transport = try Self.transport(plain)
        let read = try await Self.reader(transport).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(read.proxies.isEmpty && read.owner == .notExposed && read.paused == nil)
        #expect(Self.bodies(transport, "eth_getStorageAt").count == 10)
        var sold = read
        sold.sale = .sold(EVMSaleTest(buyTaxBps: 0, routerSellTaxBps: 0, block: 1))
        // Vendeu com 0%: continua cautela, com a taxa medida como dado. Nunca "nada encontrado".
        #expect(ContractRisk.assess(evm: sold, subject: .token(listed: false)).items
                == [ContractRisk.Item(finding: .transferTax(buyBps: 0, sellBps: 0, roundTripBps: 0), level: .caution)])
        // Sem a venda simulada, nunca "nada encontrado".
        #expect(ContractRisk.assess(evm: read, subject: .token(listed: false)).items
                == [ContractRisk.Item(finding: .saleNotSimulated(.notRun), level: .caution)])
    }

    @Test("Clone para proxy: o slot e o do clone; proxy para proxy; UUPS que aponta para si mesmo e logica")
    func chains() async throws {
        // Clone -> proxy 1967: a implementacao sai do armazenamento do clone.
        var world = Self.proxiedToken()
        world.code[Self.key(Self.token)] = [UInt8](hex: "363d3d373d3d3d363d73")! + Self.second.bytes + [UInt8](hex: "5af43d82803e903d91602b57fd5bf3")!
        world.code[Self.key(Self.second)] = Self.proxy(EVMProxySlots.implementation)
        var transport = try Self.transport(world)
        var evidence = try await Self.reader(transport).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(evidence.proxies.map(\.kind) == [.minimalClone, .eip1967])
        #expect(evidence.proxies.last?.implementation == Self.implementation && evidence.chainProblem == nil)
        #expect(Self.bodies(transport, "eth_getStorageAt").allSatisfy { FixtureTransport.params($0).first == .string(Self.token.checksummed) })
        var risk = ContractRisk.assess(evm: evidence, subject: .token(listed: false))
        #expect(risk.findings.contains(.minimalClone(implementation: Self.second, fixed: false)))

        // Proxy 1967 -> proxy ZeppelinOS -> implementacao.
        world = Self.proxiedToken()
        world.code[Self.key(Self.token)] = Self.proxy(EVMProxySlots.implementation)
        world.storage[Self.key(Self.token)] = [
            Self.hex(EVMProxySlots.implementation): Self.word(Self.second), Self.hex(EVMProxySlots.zeppelinImplementation): Self.word(Self.implementation),
        ]
        world.code[Self.key(Self.second)] = Self.proxy(EVMProxySlots.zeppelinImplementation)
        evidence = try await Self.reader(try Self.transport(world)).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(evidence.proxies.map(\.kind) == [.eip1967, .zeppelinOS])
        #expect(evidence.proxies.map(\.implementation) == [Self.second, Self.implementation])
        #expect(evidence.logic?.has(EVMKnownFunctions.transfer.selector) == true)

        // UUPS: a implementacao empurra o slot 1967 e tem DELEGATECALL, e o slot aponta para ela.
        world = Self.proxiedToken()
        world.code[Self.key(Self.implementation)] = Self.dispatcher(Self.implementationFunctions + [EVMKnownFunctions.powers[.upgrade]![1]])
            + [0x5b, 0x7f] + EVMProxySlots.implementation + [0x50, 0x5a, 0xf4, 0x00]
        transport = try Self.transport(world)
        evidence = try await Self.reader(transport).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(evidence.proxies.count == 1 && evidence.chainProblem == nil && evidence.logic?.hasDelegateCall == true)
        risk = ContractRisk.assess(evm: evidence, subject: .token(listed: false))
        #expect(risk.findings.contains(.delegateCall) && !risk.findings.contains { $0.tag == .implementationMissing })
    }

    @Test("Implementacao com delegacao 7702, laco e cadeia longa param a leitura em cautela")
    func brokenChains() async throws {
        var world = Self.proxiedToken()
        world.code[Self.key(Self.implementation)] = [0xef, 0x01, 0x00] + Self.owner.bytes
        var evidence = try await Self.reader(try Self.transport(world)).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(evidence.chainProblem == .notLegacy(Self.implementation))
        #expect(ContractRisk.assess(evm: evidence, subject: .token(listed: false)).items
                .contains(ContractRisk.Item(finding: .implementationMissing(Self.implementation), level: .caution)))

        // Clone -> clone -> de volta ao primeiro: laco.
        func clone(_ target: EVMAddress) -> [UInt8] {
            [UInt8](hex: "363d3d373d3d3d363d73")! + target.bytes + [UInt8](hex: "5af43d82803e903d91602b57fd5bf3")!
        }
        world = World()
        world.code[Self.key(Self.token)] = clone(Self.second)
        world.code[Self.key(Self.second)] = clone(Self.token)
        evidence = try await Self.reader(try Self.transport(world)).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(evidence.chainProblem == .loop(Self.token))

        // Quatro clones seguidos: passa do teto de tres saltos.
        let hops = [Self.second, Self.implementation, Self.admin, Self.owner, Self.beacon]
        world = World()
        world.code[Self.key(Self.token)] = clone(hops[0])
        for index in 0..<(hops.count - 1) { world.code[Self.key(hops[index])] = clone(hops[index + 1]) }
        evidence = try await Self.reader(try Self.transport(world)).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(evidence.chainProblem == .tooDeep && evidence.proxies.count == 3)
        #expect(ContractRisk.assess(evm: evidence, subject: .token(listed: false)).verdict == .caution)
    }

    @Test("Beacon: implementation() chamado com from = o proxy, e o owner() do beacon como admin")
    func beaconProxy() async throws {
        var world = World()
        world.code[Self.key(Self.token)] = Self.proxy(EVMProxySlots.beacon)
        world.code[Self.key(Self.implementation)] = Self.dispatcher(EVMKnownFunctions.tokenBasics + [EVMKnownFunctions.approve])
        world.storage[Self.key(Self.token)] = [Self.hex(EVMProxySlots.beacon): Self.word(Self.beacon)]
        world.calls[Self.key(Self.beacon)] = [
            Self.call(EVMKnownFunctions.implementation): Self.word(Self.implementation), Self.call(EVMKnownFunctions.owner): Self.word(Self.admin),
        ]
        let transport = try Self.transport(world)
        let evidence = try await Self.reader(transport).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(evidence.proxies == [EVMProxyReading(kind: .eip1967Beacon, implementation: Self.implementation, admin: Self.admin, beacon: Self.beacon, confirmed: true)])
        let beaconCalls = Self.bodies(transport, "eth_call").filter {
            guard case .object(let call)? = FixtureTransport.params($0).first else { return false }
            return call["to"] == .string(Self.beacon.checksummed) && call["data"] == .string(Self.call(EVMKnownFunctions.implementation))
        }
        #expect(!beaconCalls.isEmpty)
        #expect(beaconCalls.allSatisfy {
            guard case .object(let call)? = FixtureTransport.params($0).first else { return false }
            return call["from"] == .string(Self.token.checksummed)
        })
        let risk = ContractRisk.assess(evm: evidence, subject: .token(listed: false))
        #expect(risk.items.contains { $0.finding.tag == .proxyWithAdmin && $0.level == .caution })
    }

    // MARK: Falhas

    @Test("Codigo ou slot com provedores divergindo, e provedor sozinho, derrubam a leitura")
    func failures() async throws {
        var world = Self.proxiedToken()
        world.divergent = [("eth_getCode", Self.token.checksummed, rpcResult("\"0x00\""))]
        await #expect(throws: ReaderError.self) {
            try await Self.reader(try Self.transport(world)).contractEvidence(chain: .ethereum, address: Self.token)
        }
        world = Self.proxiedToken()
        world.divergent = [("eth_getStorageAt", Self.hex(EVMProxySlots.implementation), rpcResult("\"\(Self.word(Self.second))\""))]
        await #expect(throws: ReaderError.self) {
            try await Self.reader(try Self.transport(world)).contractEvidence(chain: .ethereum, address: Self.token)
        }
        await #expect(throws: (any Error).self) {
            try await Self.reader(try Self.transport(Self.proxiedToken()), providers: ["a"]).contractEvidence(chain: .ethereum, address: Self.token)
        }
    }

    @Test("Sonda: divergencia vira probeUnread; revert so fica sem valor")
    func probeFailures() async throws {
        var world = Self.proxiedToken()
        world.divergent = [("eth_call", Self.call(EVMKnownFunctions.paused), rpcResult("\"\(Self.zeroWord)\""))]
        let evidence = try await Self.reader(try Self.transport(world)).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(evidence.paused == nil && evidence.unreadProbes == ["paused()"])
        #expect(ContractRisk.assess(evm: evidence, subject: .token(listed: false)).items
                .contains(ContractRisk.Item(finding: .probeUnread(signature: "paused()"), level: .caution)))

        world = Self.proxiedToken()
        world.calls[Self.key(Self.token)]?[Self.call(EVMKnownFunctions.owner)] = nil
        let reverted = try await Self.reader(try Self.transport(world)).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(reverted.owner == .notExposed && reverted.unreadProbes.isEmpty)

        // paused() que esta no codigo e reverte: nao da para saber se esta pausado.
        world = Self.proxiedToken()
        world.calls[Self.key(Self.token)]?[Self.call(EVMKnownFunctions.paused)] = nil
        let pausedReverts = try await Self.reader(try Self.transport(world)).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(pausedReverts.paused == nil && pausedReverts.unreadProbes == ["paused()"])

        // Falsa renuncia: owner() zero com burn(address,uint256) na implementacao continua alto.
        world = Self.proxiedToken()
        world.code[Self.key(Self.implementation)] = Self.dispatcher(Self.implementationFunctions + [EVMKnownFunctions.powers[.burnOthers]![0]])
        world.calls[Self.key(Self.token)]?[Self.call(EVMKnownFunctions.owner)] = Self.zeroWord
        let renounced = try await Self.reader(try Self.transport(world)).contractEvidence(chain: .ethereum, address: Self.token)
        #expect(renounced.owner == .renounced)
        #expect(ContractRisk.assess(evm: renounced, subject: .token(listed: false)).verdict == .high)
    }

    // MARK: Solana

    static let paxos = try! SolanaPublicKey(base58: "2apBGMsS6ti9RyF5TwQTDswXBWskiJP2LD4cUEDqYJjk")

    @Test("Mint da Solana em jsonParsed: autoridades do USDC e do PYUSD, taxa e gancho ajustaveis do PYUSD")
    func solanaMintControl() throws {
        let usdc = try SolanaAccountParser.mintControl(fromResponse: try SolanaNetFixtures.data("account-mint-usdc"), address: SolanaNetFixtures.usdc)
        #expect(usdc.program == .token && usdc.decimals == 6 && usdc.extensions.isEmpty)
        #expect(usdc.mintAuthority == (try SolanaPublicKey(base58: "BJE5MMbqXjVwjAF7oxwPYXnTXDyspzZyt4vwenNw5ruG")))
        #expect(usdc.freezeAuthority == (try SolanaPublicKey(base58: "7dGbd2QZcCKcTndnHcTL8q7SMVXAkp688NTQYwrRCrar")))
        #expect(usdc.supply == 8_317_724_757_725_965)
        let listed = TokenRegistry.listed(chainID: "solana", kind: .token(contract: SolanaNetFixtures.usdc.base58)) != nil
        #expect(listed)
        #expect(ContractRisk.assess(solanaMint: usdc, listed: listed).verdict == .info)

        let pyusd = try SolanaAccountParser.mintControl(fromResponse: try SolanaNetFixtures.data("account-mint-pyusd"), address: SolanaNetFixtures.pyusd)
        #expect(pyusd.program == .token2022)
        #expect(pyusd.mintAuthority == (try SolanaPublicKey(base58: "8Jornc27vtAYPkwDzsZVgLQchAYyC8nD7aCNPCDV8Qk2")))
        #expect(pyusd.freezeAuthority == Self.paxos && pyusd.transferFeeAuthority == Self.paxos && pyusd.transferHookAuthority == Self.paxos)
        #expect(pyusd.pauseAuthority == nil && pyusd.extensions == [.permanentDelegate])
        let risk = ContractRisk.assess(solanaMint: pyusd, listed: false)
        #expect(risk.verdict == .high)
        #expect(risk.items.first?.finding == .token2022(.permanentDelegate) && risk.items.first?.level == .high)
        #expect(risk.findings.contains(.transferHookAuthority(Self.paxos)))
    }

    @Test("A mesma conta (PYUSD) pelo decodificador cru e pelo jsonParsed da o mesmo resultado")
    func rawMatchesParsed() throws {
        let parsed = try SolanaAccountParser.mintControl(fromResponse: try SolanaNetFixtures.data("account-mint-pyusd"), address: SolanaNetFixtures.pyusd)
        let mintAuthority = try SolanaPublicKey(base58: "8Jornc27vtAYPkwDzsZVgLQchAYyC8nD7aCNPCDV8Qk2")
        let metadata = try SolanaPublicKey(base58: "2b1kV6DkPAnxd5ixfnxCpjxmKwqjjaYmCZfHsFu24GXo")
        func le64(_ value: UInt64) -> [UInt8] { (0..<8).map { UInt8(value >> (8 * $0) & 0xff) } }
        func tlv(_ type: UInt16, _ value: [UInt8]) -> [UInt8] {
            [UInt8(type & 0xff), UInt8(type >> 8), UInt8(value.count & 0xff), UInt8(value.count >> 8)] + value
        }
        let zero = [UInt8](repeating: 0, count: 32)
        // Os campos do jsonParsed gravado, no layout do programa, na ordem das extensoes.
        var raw = [1, 0, 0, 0] + mintAuthority.bytes + le64(777_688_667_122_847) + [6, 1] + [1, 0, 0, 0] + Self.paxos.bytes
        raw += [UInt8](repeating: 0, count: 165 - raw.count) + [1]
        raw += tlv(3, Self.paxos.bytes)
        raw += tlv(12, Self.paxos.bytes)
        raw += tlv(1, Self.paxos.bytes + Self.paxos.bytes + le64(0) + le64(605) + le64(0) + [0, 0] + le64(605) + le64(0) + [0, 0])
        raw += tlv(4, Self.paxos.bytes + [0] + zero)
        raw += tlv(16, Self.paxos.bytes + [UInt8](repeating: 7, count: 32) + [1] + [UInt8](repeating: 0, count: 64))
        raw += tlv(14, Self.paxos.bytes + zero)
        raw += tlv(18, Self.paxos.bytes + metadata.bytes)
        raw += tlv(19, [UInt8](repeating: 0x41, count: 120))
        let decoded = try SolanaMintControl.decode(raw, program: .token2022)
        #expect(decoded == parsed)
    }

    @Test("TokenInspector: o mint em dois provedores; autoridade diferente derruba; nao mint; Tron ainda nao")
    func inspectorSolana() async throws {
        let pyusd = try SolanaNetFixtures.data("account-mint-pyusd")
        func inspector(_ transport: FixtureTransport) -> TokenInspector {
            TokenInspector(transport: transport, evm: EVMReader(transport: transport, rpc: [:], history: [:], privateRelays: []), solana: testProviders("s1", "s2"))
        }
        let transport = FixtureTransport([{ _, body in FixtureTransport.method(body) == "getAccountInfo" ? pyusd : nil }])
        let risk = try await inspector(transport).contractRisk(chain: .solana, kind: .token(contract: SolanaNetFixtures.pyusd.base58))
        #expect(risk.verdict == .high)
        #expect(transport.requests.count == 2)

        let text = String(decoding: pyusd, as: UTF8.self)
        let changed = Data(text.replacingOccurrences(
            of: "\"freezeAuthority\": \"2apBGMsS6ti9RyF5TwQTDswXBWskiJP2LD4cUEDqYJjk\"",
            with: "\"freezeAuthority\": \"8Jornc27vtAYPkwDzsZVgLQchAYyC8nD7aCNPCDV8Qk2\""
        ).utf8)
        #expect(changed != pyusd)
        let split = FixtureTransport([{ request, body in
            guard FixtureTransport.method(body) == "getAccountInfo" else { return nil }
            return request.url.host == "s2.test" ? changed : pyusd
        }])
        await #expect(throws: ReaderError.providersDisagree(field: "mint")) {
            try await inspector(split).contractRisk(chain: .solana, kind: .token(contract: SolanaNetFixtures.pyusd.base58))
        }

        let account = try SolanaNetFixtures.data("account-token")
        let notMint = FixtureTransport([{ _, body in FixtureTransport.method(body) == "getAccountInfo" ? account : nil }])
        await #expect(throws: ReaderError.unsupported("nao e mint")) {
            try await inspector(notMint).contractRisk(chain: .solana, kind: .token(contract: SolanaNetFixtures.tolyUSDC.base58))
        }
        await #expect(throws: TokenInspectionError.unsupported) {
            try await inspector(transport).contractRisk(chain: .tron, kind: .token(contract: "TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t"))
        }
    }
}
