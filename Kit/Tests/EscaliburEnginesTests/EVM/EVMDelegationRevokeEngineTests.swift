@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// O motor da remocao da delegacao EIP-7702 com o `EVMReader` de verdade e um transporte sem rede, que responde por
/// regra (por metodo e, onde o teste quer operadores discordando, por operador).
@Suite("Motor EVM: remover a delegacao EIP-7702")
struct EVMDelegationRevokeEngineTests {
    typealias A = EVMTestAccounts
    typealias R = EVMFixtures

    static let delegate = "63c0c19a282a1b52b07dd5a65b58948a07dae32b"
    static let delegated = "\"0xef0100\(delegate)\""

    /// As respostas de uma conta delegada, com nonce 7 e nada pendente. `change`: o que o teste troca, por metodo e operador.
    static func transport(_ change: @escaping @Sendable (String, String) -> String? = { _, _ in nil }) -> EVMFixtureTransport {
        EVMFixtureTransport([{ call in
            guard let method = call.method else { return nil }
            if let special = change(method, call.host) { return R.result(special) }
            switch method {
            case "eth_chainId": return R.result("\"0x1\"")
            case "eth_blockNumber": return R.result("\"0x1000000\"")
            case "eth_getCode": return R.result(delegated)
            case "eth_getTransactionCount": return R.result("\"0x7\"")
            case "eth_getBalance": return R.result("\"0xde0b6b3a7640000\"")
            case "eth_estimateGas": return R.result("\"0xb52e\"")
            case "eth_feeHistory":
                return R.result("{\"oldestBlock\":\"0x1\",\"baseFeePerGas\":[\"0x42c1d80\",\"0x42c1d80\"],\"gasUsedRatio\":[0.5],\"reward\":[[\"0x989680\",\"0x2faf080\",\"0x77359400\"]]}")
            case "eth_simulateV1": return R.result("[{\"calls\":[{\"status\":\"0x1\",\"gasUsed\":\"0x8fc0\",\"returnData\":\"0x\"}]}]")
            case "eth_sendRawTransaction":
                guard let raw = (call.params.first as? String).flatMap({ [UInt8](hex: String($0.dropFirst(2))) }) else { return nil }
                return R.result("\"\(Hex.encode(Hash.keccak256(raw), prefix: true))\"")
            default: return nil
            }
        }])
    }

    static func engine(_ transport: EVMFixtureTransport) -> EVMDelegationRevokeEngine {
        EVMDelegationRevokeEngine(chain: .ethereum, reader: EVMEthereumFixtures.reader(transport))!
    }

    static func message(_ error: Error) -> String? {
        (error as? SendEngineError).flatMap { if case .message(let text) = $0 { return text } else { return nil } }
    }

    static func planError(_ transport: EVMFixtureTransport, queue: PendingNonceQueue? = nil) async throws -> String? {
        do {
            _ = try await engine(transport).prepare(walletID: UUID(), account: try A.testAccount(on: .ethereum), nonceQueue: queue).plan
            return nil
        } catch {
            return message(error) ?? "\(error)"
        }
    }

    @Test("Plano, assinatura e transmissao: uma transacao tipo 4 pela rota privada da Ethereum, com a tupla simulada antes")
    func planSignBroadcast() async throws {
        let transport = Self.transport()
        let engine = Self.engine(transport)
        let account = try A.testAccount(on: .ethereum)
        let plan = try await engine.prepare(walletID: UUID(), account: account, nonceQueue: nil).plan
        #expect(plan.review.kind == .removeDelegation)
        #expect(plan.review.lines.contains { $0.value.lowercased() == "0x" + Self.delegate && $0.verbatim })
        // A estimativa vai com a autorizacao e com o codigo da conta vazio por state override.
        let estimate = try #require(transport.calls("eth_estimateGas").first)
        #expect((estimate.firstObject?["authorizationList"] as? [Any])?.count == 1)
        #expect(estimate.params.count == 3)
        // Nada foi transmitido ao planejar.
        #expect(transport.calls("eth_sendRawTransaction").isEmpty)

        let signed = try A.sign(plan)
        let sent = try await engine.broadcast(signed, plan: plan)
        #expect(sent.nonce == 7 && sent.privately && sent.simulated)
        #expect(sent.id == signed[1].id)
        let broadcasts = transport.calls("eth_sendRawTransaction")
        // So a etapa 2 sai, e so para os relays privados.
        #expect(!broadcasts.isEmpty && broadcasts.allSatisfy { ($0.params.first as? String) == signed[1].encoded })
        #expect(Set(broadcasts.map(\.host)).isSubset(of: ["relay1.test", "relay2.test"]))
        #expect(signed[1].encoded.hasPrefix("0x04"))
        // A simulacao levou a tupla de verdade: endereco zero, nonce 8.
        let simulated = try #require(transport.calls("eth_simulateV1").first)
        let calls = ((simulated.firstObject?["blockStateCalls"] as? [[String: Any]])?.first?["calls"] as? [[String: Any]])
        let tuple = try #require((calls?.first?["authorizationList"] as? [[String: String]])?.first)
        #expect(tuple["address"] == "0x0000000000000000000000000000000000000000" && tuple["nonce"] == "0x8" && tuple["chainId"] == "0x1")
    }

    @Test("S1: a simulacao que falha (status 0) COM a tupla processada (os 25000 cobrados: gas de 46000 em diante) segura a transmissao, como recusa firme")
    func simulationRefuses() async throws {
        let transport = Self.transport { method, _ in
            method == "eth_simulateV1" ? "[{\"calls\":[{\"status\":\"0x0\",\"gasUsed\":\"0xea60\",\"returnData\":\"0x\"}]}]" : nil
        }
        let engine = Self.engine(transport)
        let plan = try await engine.prepare(walletID: UUID(), account: try A.testAccount(on: .ethereum), nonceQueue: nil).plan
        let signed = try A.sign(plan)
        do {
            _ = try await engine.broadcast(signed, plan: plan)
            Issue.record("transmitiu")
        } catch let failure as EVMDelegationRevokeEngine.BroadcastFailure {
            #expect(!failure.maybeSent)
        }
        #expect(transport.calls("eth_sendRawTransaction").isEmpty)
    }

    @Test("O no que ignora a lista (21000 e pouco) e o delegado caro (acima de 46000) nao decidem: sai, sem a simulacao")
    func simulationWithoutProof() async throws {
        for gas in ["0x5248", "0xee48"] {
            let transport = Self.transport { method, _ in
                method == "eth_simulateV1" ? "[{\"calls\":[{\"status\":\"0x1\",\"gasUsed\":\"\(gas)\",\"returnData\":\"0x\"}]}]" : nil
            }
            let engine = Self.engine(transport)
            let plan = try await engine.prepare(walletID: UUID(), account: try A.testAccount(on: .ethereum), nonceQueue: nil).plan
            let signed = try A.sign(plan)
            let sent = try await engine.broadcast(signed, plan: plan)
            #expect(!sent.simulated && sent.id == signed[1].id)
        }
    }

    @Test("S1: o operador que ignora a lista roda o contrato instalado e devolve status 0 com pouco gas: nao prova nada, e a remocao valida sai, sem a simulacao")
    func failedSimulationWithoutTheTupleDoesNotRefuse() async throws {
        // 22000 e 36800: abaixo dos 46000 do intrinseco com a tupla, os 25000 dela nao foram cobrados.
        for gas in ["0x55f0", "0x8fc0"] {
            let transport = Self.transport { method, _ in
                method == "eth_simulateV1" ? "[{\"calls\":[{\"status\":\"0x0\",\"gasUsed\":\"\(gas)\",\"returnData\":\"0x\"}]}]" : nil
            }
            let engine = Self.engine(transport)
            let plan = try await engine.prepare(walletID: UUID(), account: try A.testAccount(on: .ethereum), nonceQueue: nil).plan
            let signed = try A.sign(plan)
            let sent = try await engine.broadcast(signed, plan: plan)
            #expect(!sent.simulated && sent.id == signed[1].id)
            #expect(!transport.calls("eth_sendRawTransaction").isEmpty)
        }
    }

    @Test("A rota privada que recusa o tipo 4 cai para a rota publica, com os mesmos bytes")
    func privateRouteFallback() async throws {
        let base = Self.transport()
        base.prepend { call in
            guard call.method == "eth_sendRawTransaction", call.host.hasPrefix("relay") else { return nil }
            return Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"transaction type not supported\"}}".utf8)
        }
        let engine = Self.engine(base)
        let plan = try await engine.prepare(walletID: UUID(), account: try A.testAccount(on: .ethereum), nonceQueue: nil).plan
        let signed = try A.sign(plan)
        let sent = try await engine.broadcast(signed, plan: plan)
        #expect(!sent.privately && sent.id == signed[1].id)
        #expect(base.calls("eth_sendRawTransaction").contains { $0.host == "a.test" || $0.host == "b.test" })
    }

    @Test("O plano recusa conta sem delegacao, fila ocupada, transacao pendente na rede e operadores discordando")
    func planRefusals() async throws {
        let none = try await Self.planError(Self.transport { method, _ in method == "eth_getCode" ? "\"0x\"" : nil })
        #expect(none?.contains("não tem contrato instalado") == true)
        let busy = try await Self.planError(Self.transport(), queue: PendingNonceQueue(nextNonce: 8, pendingHashes: ["0x01"]))
        #expect(busy?.contains("em andamento") == true)
        // Pendente (8) acima do minerado no bloco fixado (7): ha transacao da conta na fila da rede.
        let pending = try await Self.planError(Self.transport { method, _ in nil }.pendingAhead())
        #expect(pending?.contains("em andamento") == true)
        // Um operador ve a delegacao, o outro ve a conta limpa: nada e montado.
        let split = Self.transport { method, host in method == "eth_getCode" && host == "b.test" ? "\"0x\"" : nil }
        #expect(try await Self.planError(split) != nil)
        #expect(split.calls("eth_estimateGas").isEmpty)
        // Carteira de observacao: sem chave, sem plano.
        let watched = DerivedAccount(chainID: "ethereum", path: DerivationPath(components: []), address: try A.testAccount(on: .ethereum).address,
                                     publicKey: [], accountXPub: nil)
        await #expect(throws: SendEngineError.self) {
            _ = try await Self.engine(Self.transport()).prepare(walletID: UUID(), account: watched, nonceQueue: nil).plan
        }
        // Rede sem tipo 4: nao ha motor.
        #expect(EVMDelegationRevokeEngine(chain: .avalanche) == nil)
        #expect(EVMDelegationRevokeEngine(chain: .tron) == nil)
    }

    @Test("Sem dois operadores estimando o tipo 4, o gas vem da regra e a revisao diz")
    func formulaGas() async throws {
        // Os dois ignoram a autorizacao (21000): abaixo do intrinseco, nao conta.
        let transport = Self.transport { method, _ in method == "eth_estimateGas" ? "\"0x5208\"" : nil }
        let plan = try await Self.engine(transport).prepare(walletID: UUID(), account: try A.testAccount(on: .ethereum), nonceQueue: nil).plan
        let step = try #require(plan.transactions[1] as? EVMRevokeTransactionStep)
        // 46000 * 1,2.
        #expect(step.revoke.gasLimit == 55_200)
        #expect(plan.review.lines.contains { $0.label == "Gás" })
    }

    @Test("Leitura da tela e resultado: limpa, delegada, sem acordo")
    func readingAndOutcome() async throws {
        let account = try A.testAccount(on: .ethereum)
        let delegated = EVMEthereumFixtures.reader(Self.transport())
        #expect(await EVMDelegationRevokeEngine.read(account, reader: delegated) == .delegated(try EVMAddress("0x" + Self.delegate)))
        let clean = Self.transport { method, _ in method == "eth_getCode" ? "\"0x\"" : nil }
        #expect(await EVMDelegationRevokeEngine.read(account, reader: EVMEthereumFixtures.reader(clean)) == .clean)
        let split = Self.transport { method, host in method == "eth_getCode" && host == "b.test" ? "\"0x\"" : nil }
        #expect(await EVMDelegationRevokeEngine.read(account, reader: EVMEthereumFixtures.reader(split)) == .unknown)
        // So um operador responde: nunca "sem contrato" com uma fonte so.
        let alone = Self.transport { method, _ in method == "eth_getCode" ? "\"0x\"" : nil }
        alone.prepend { call in call.host == "b.test" ? Data("{}".utf8) : nil }
        #expect(await EVMDelegationRevokeEngine.read(account, reader: EVMEthereumFixtures.reader(alone)) == .unknown)

        let original = try EVMAddress("0x" + Self.delegate)
        let other = try EVMAddress("0x7702cb554e6bFb442cb743A7dF23154544a7176C")
        #expect(await Self.engine(clean).outcome(account, original: original) == .removed)
        // O mesmo contrato de antes, logo depois do recibo: leitura atrasada, e nao "continua instalado".
        #expect(await Self.engine(Self.transport()).outcome(account, original: original) == .stale)
        #expect(await Self.engine(Self.transport()).outcome(account, original: other) == .reinstalled(original))
        #expect(await Self.engine(split).outcome(account, original: original) == .unknown)
    }
}

private extension EVMFixtureTransport {
    /// O nonce pendente a frente do minerado: `pending` responde 8, o bloco fixado responde 7.
    func pendingAhead() -> EVMFixtureTransport {
        prepend { call in
            guard call.method == "eth_getTransactionCount", (call.params.last as? String) == "pending" else { return nil }
            return EVMFixtures.result("\"0x8\"")
        }
        return self
    }
}
