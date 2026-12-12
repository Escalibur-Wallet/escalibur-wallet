@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// A ponte de USDT para a Tron (Legacy Mesh) pelo motor, da leitura ao plano, sem rede.
///
/// O `replacingNetwork` (a fila local de nonces aplicada ao estado lido) reconstruia o estado sem a leitura do UsdtOFT, e o
/// plano recusava sempre com "o contrato da Tether mudou o caminho para a Tron" (pentest final de 07/12/2026). O estado e a
/// simulacao sao os mesmos sinteticos de `USDT0MeshTests` (EscaliburChainsTests).
@Suite("Ponte: plano da Legacy Mesh pelo motor")
struct BridgeMeshPlanTests {
    typealias F = EVMTradeFixtures

    /// Uma conta Tron qualquer, como a da carteira.
    static let recipient = TronAddress(account20: [UInt8](hex: "03343ee91f76117d4380b71aac0629a39c3f8a0e")!)!
    static let guid = [UInt8](hex: "98a393e6f0e2e9cf0ad5246b4c1f05a3d398afb8242bc23fb170dfaa3c1227b6")!
    static let amount = BigUInt(1_000_000_000)

    static func owner() throws -> EVMAddress { try EVMAddress(EVMTestAccounts.testAccount(on: .ethereum).address) }

    static func intent() throws -> BridgeIntent {
        try BridgeIntent(owner: owner(), asset: .usdt, from: .ethereum, to: .tron, amount: amount, tronRecipient: recipient)
    }

    static func read(_ intent: BridgeIntent) -> MeshQuote {
        MeshQuote(token: intent.from.mesh!.usdt, tronPeer: USDT0Mesh.tronPeerWord, feeBps: 3, maxAmount: BigUInt(20_311_498_460_000),
                  sent: intent.amount, received: intent.amount - intent.amount * 3 / 10_000, nativeFee: BigUInt(4_729_450_000_000_000),
                  lzTokenFee: 0)
    }

    static func quote(now: Date = Date()) throws -> ValidatedBridgeQuote {
        let intent = try intent()
        return try BridgeValidator.mesh(intent, quote: read(intent), nativeUSDPrice: TradeDecimal("2400")!, now: now)
    }

    static func log(_ token: EVMAddress, _ topic0: [UInt8], _ a: EVMAddress, _ b: EVMAddress, _ value: BigUInt) -> TradeSimulatedLog {
        TradeSimulatedLog(address: token, topics: [topic0, F.topic(a), F.topic(b)], data: F.word(value))
    }

    static func simulation(_ quote: ValidatedBridgeQuote, source: String) throws -> TradeSimulation {
        let intent = quote.intent
        guard case .mesh(let transfer) = quote.call else { throw BridgeRefusal.unsupportedRoute }
        let usdt = intent.sell.contract!
        var calls = BridgePlanner.simulationRequest(for: quote, currentAllowance: 0).approvals.map { value in
            TradeSimulatedCall(success: true, gasUsed: 46_000, logs: [log(usdt, TradeSimulationCheck.approvalTopic, intent.owner, quote.spender!, value)])
        }
        calls.append(TradeSimulatedCall(success: true, gasUsed: 210_000, logs: [
            log(TradeConstants.eeeeSentinel, TradeSimulationCheck.transferTopic, intent.owner, quote.to, quote.value),
            log(usdt, TradeSimulationCheck.transferTopic, intent.owner, quote.to, intent.amount),
            TradeSimulatedLog(address: transfer.oft, topics: [USDT0Mesh.oftSentTopic, guid, F.topic(transfer.owner)],
                              data: F.word(BigUInt(USDT0Mesh.tronEID)) + F.word(transfer.amount) + F.word(transfer.minimumReceived)),
        ]))
        return TradeSimulation(source: source, calls: calls)
    }

    static func state(_ quote: ValidatedBridgeQuote) throws -> BridgeChainState {
        BridgeChainState(
            network: EVMNetworkState(
                chain: .ethereum, pendingNonces: [7, 7], baseFeePerGas: 5_000_000,
                priorityFees: EVMPriorityFees(slow: 1_000_000, normal: 1_000_000, fast: 2_000_000), gasEstimate: 21_000,
                l1DataFee: nil, nativeBalance: BigUInt(decimal: "1000000000000000000")!, destinationHasCode: true
            ),
            token: EVMTokenState(contractHasCode: true, balance: quote.intent.amount, allowance: 0),
            implementations: [], destinationDomain: nil, destinationLocalToken: nil, destinationBlacklisted: nil,
            ownerHasCodeAtDestination: false,
            simulations: [try simulation(quote, source: "a"), try simulation(quote, source: "b")],
            approveL1DataFee: 11, depositL1DataFee: 13, approveL1Gas: 17, depositL1Gas: 19,
            mesh: read(quote.intent)
        )
    }

    /// O leitor da cadeia que devolve o estado sintetico, como o `TradeStateReader` devolveria.
    struct Chain: BridgeChainReading {
        let state: BridgeChainState
        func readMesh(intent: BridgeIntent, minimum: BigUInt?) async throws -> MeshQuote { BridgeMeshPlanTests.read(intent) }
        func readBridge(for quote: ValidatedBridgeQuote, localNextNonce: UInt64?) async throws -> BridgeChainState { state }
    }

    /// A Tron respondendo `{}` para a conta: ainda nao ativada, que e o caso de quem recebe o primeiro USDT.
    struct UnactivatedTron: ReaderTransport {
        var drawsProviders: Bool { false }
        func send(_ request: ReaderRequest) async throws -> Data { Data("{}".utf8) }
    }

    @Test("A fila local aplicada ao estado nao deixa cair nenhum campo, e a leitura do UsdtOFT vai junto")
    func replacingKeepsEveryField() throws {
        let quote = try Self.quote()
        let state = try Self.state(quote)
        let replaced = state.replacingNetwork(state.network)
        #expect(replaced.mesh == state.mesh)
        #expect(replaced.mesh != nil)
        #expect(replaced.token == state.token)
        #expect(replaced.implementations == state.implementations)
        #expect(replaced.destinationDomain == state.destinationDomain)
        #expect(replaced.destinationLocalToken == state.destinationLocalToken)
        #expect(replaced.destinationBlacklisted == state.destinationBlacklisted)
        #expect(replaced.ownerHasCodeAtDestination == state.ownerHasCodeAtDestination)
        #expect(replaced.simulations.map(\.source) == state.simulations.map(\.source))
        #expect(replaced.approveL1DataFee == 11)
        #expect(replaced.depositL1DataFee == 13)
        #expect(replaced.approveL1Gas == 17)
        #expect(replaced.depositL1Gas == 19)
        // O espelho conta os campos: campo novo no estado sem entrar aqui (e no `replacingNetwork`) quebra o teste.
        #expect(Mirror(reflecting: state).children.count == 13)
    }

    @Test("BridgeEngine.plan de ponta a ponta: USDT da Ethereum para a Tron vira plano com a autorizacao exata e o envio")
    func planEndToEnd() async throws {
        // A hora parada na da cotacao: com a suite inteira em paralelo, o teste pode esperar na fila mais que os 60 s da
        // validade entre a cotacao e o plano. A validade tem os testes dela; aqui se confere o plano.
        let instant = Date()
        let quote = try Self.quote(now: instant)
        let providers = ["publicnode", "trongrid"].map { ProviderPool.Provider(name: $0, baseURL: URL(string: "https://\($0).test")!) }
        let engine = BridgeEngine(
            iris: CircleIrisClient(), across: AcrossClient(), state: Chain(state: try Self.state(quote)), reader: .shared, market: .shared,
            tron: TronReader(transport: UnactivatedTron(), providers: providers), now: { instant }
        )
        let account = try EVMTestAccounts.testAccount(on: .ethereum)
        let destination = DerivedAccount(chainID: "tron", path: DerivationPath("m/44'/195'/0'/0/0")!, address: Self.recipient.base58,
                                         publicKey: [], accountXPub: nil)
        let plan = try await engine.plan(quote, walletID: UUID(), account: account, destination: destination)
        #expect(plan.review.kind == .bridge)
        let transactions = plan.transactions.compactMap { $0 as? EVMTransaction }
        // approve(0) e approve exato (USDT da Ethereum) e o envio ao UsdtOFT.
        #expect(transactions.count == plan.transactions.count)
        #expect(transactions.last?.to == quote.to)
        #expect(transactions.last?.value == quote.value)
        #expect(transactions.last?.data == quote.data)

        // Com a fila local de nonces (uma transacao desta carteira ainda na fila), o plano tambem sai.
        let queued = try await engine.plan(quote, walletID: UUID(), account: account, destination: destination,
                                           nonceQueue: PendingNonceQueue(nextNonce: 8, pendingHashes: ["0x" + String(repeating: "ab", count: 32)]))
        #expect(queued.review.kind == .bridge)
    }
}
