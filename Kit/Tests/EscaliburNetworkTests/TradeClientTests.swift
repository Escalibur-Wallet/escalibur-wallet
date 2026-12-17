import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// Os clientes de cotacao lendo as respostas reais gravadas (as mesmas fixtures dos
/// testes de EscaliburChains, lidas pelo caminho do fonte), e o meta-agregador com
/// provedores de mentira para os prazos e o circuit breaker.
enum TradeNetworkSupport {
    static let owner = try! EVMAddress("0x9d8A62f656a8d1615C1294fd71e9CFb3E4855A4F")
    static let baseUSDC = EVMToken(chain: .base, contract: try! EVMAddress("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"), symbol: "USDC", decimals: 6)
    static let arbUSDC = EVMToken(chain: .arbitrum, contract: try! EVMAddress("0xaf88d065e77c8cC2239327C5EDb3A432268e5831"), symbol: "USDC", decimals: 6)
    static let recordedAt = Date(timeIntervalSince1970: 1_790_391_000)

    static func fixture(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: caminhoNoAparelho(#filePath)).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("EscaliburChainsTests/Fixtures/trade/\(name).json")
        return try Data(contentsOf: url)
    }

    static func baseIntent() throws -> TradeIntent {
        try TradeIntent(owner: owner, sell: .token(baseUSDC), buy: .native(.base), amountIn: 100_000_000, slippageBps: 50)
    }

    /// A Uniswap montada pela rota direta USDC/ETH da v4, com a estimativa da KyberSwap.
    static func uniswap() throws -> TradeProposal {
        let intent = try baseIntent()
        let expected = try KyberSwapClient.parse(routes: fixture("kyber-base-usdc-eth-routes"), build: fixture("kyber-base-usdc-eth-build")).expectedOut
        let deployment = UniswapDeployment.on(.base)!
        let built = try UniswapCalldata.encode(
            route: .v4(currencies: [baseUSDC.contract, .zero], tiers: [UniswapV4Tier(fee: 500, tickSpacing: 10)]),
            intent: intent, minimumOut: intent.minimumOut(forExpected: expected),
            deadline: UInt64(Date().addingTimeInterval(600).timeIntervalSince1970), deployment: deployment
        )
        return TradeProposal(provider: .uniswap, chainID: 8453, from: intent.owner, to: deployment.router, value: built.value, data: built.data,
                             expectedOut: expected, spender: EIP712ValidatedMessage.permit2, gasEstimate: 180_000, routeSources: nil,
                             reportedPriceImpactBps: nil)
    }

    /// A PancakeSwap pela v3 USDC/WETH 0,05% na Base, com a estimativa da KyberSwap.
    static func pancake() throws -> TradeProposal {
        let intent = try baseIntent()
        let expected = try KyberSwapClient.parse(routes: fixture("kyber-base-usdc-eth-routes"), build: fixture("kyber-base-usdc-eth-build")).expectedOut
        let deployment = PancakeDeployment.on(.base)!
        let built = try PancakeCalldata.encode(route: .v3(tokens: [baseUSDC.contract, deployment.wrappedNative], fees: [500]), intent: intent,
                                               minimumOut: intent.minimumOut(forExpected: expected),
                                               deadline: UInt64(Date().addingTimeInterval(600).timeIntervalSince1970), deployment: deployment)
        return TradeProposal(provider: .pancakeswap, chainID: 8453, from: intent.owner, to: deployment.router, value: built.value, data: built.data,
                             expectedOut: expected, spender: deployment.router, gasEstimate: 170_000, routeSources: nil, reportedPriceImpactBps: nil)
    }

    static func arbIntent() throws -> TradeIntent {
        try TradeIntent(owner: owner, sell: .native(.arbitrum), buy: .token(arbUSDC), amountIn: BigUInt(decimal: "40000000000000000")!, slippageBps: 50)
    }
}

@Suite("Troca: clientes dos provedores")
struct TradeClientTests {
    typealias S = TradeNetworkSupport

    @Test("Cada cliente le a resposta gravada e a proposta passa na validacao")
    func parseFixtures() throws {
        let base = try S.baseIntent()
        let arb = try S.arbIntent()
        let cases: [(TradeProposal, TradeIntent)] = [
            (try VeloraClient.parse(S.fixture("velora-base-usdc-eth")), base),
            (try VeloraClient.parse(S.fixture("velora-arbitrum-eth-usdc")), arb),
            (try KyberSwapClient.parse(routes: S.fixture("kyber-base-usdc-eth-routes"), build: S.fixture("kyber-base-usdc-eth-build")), base),
            (try KyberSwapClient.parse(routes: S.fixture("kyber-arbitrum-eth-usdc-routes"), build: S.fixture("kyber-arbitrum-eth-usdc-build")), arb),
            (try LiFiClient.parse(S.fixture("lifi-base-usdc-eth")), base),
            (try LiFiClient.parse(S.fixture("lifi-arbitrum-eth-usdc")), arb),
            (try De1Client.parse(S.fixture("de1-base-usdc-eth")), base),
            (try De1Client.parse(S.fixture("de1-arbitrum-eth-usdc")), arb),
        ]
        for (proposal, intent) in cases {
            let quote = try TradeValidator.validate(proposal, intent: intent, now: S.recordedAt)
            #expect(quote.decoded.recipient == S.owner)
            #expect(quote.guaranteedOut > 0)
        }
        // Velora e Kyber dizem a rota (pools); LI.FI e De¹ nao.
        #expect(cases[0].0.routeSources?.isEmpty == false)
        #expect(cases[2].0.routeSources?.contains { $0.hasPrefix("0x") } == true)
        #expect(cases[4].0.routeSources == nil)
        #expect(cases[6].0.routeSources == nil)
        // Impacto pelos valores em dolar informados.
        #expect(cases[0].0.reportedPriceImpactBps != nil)
        #expect(cases[4].0.spender == TradeAllowlist.router(for: .lifi, on: .base)?.spender)
    }

    @Test("Kyber: o routeSummary volta no build byte a byte")
    func kyberRawSummary() throws {
        let routes = try S.fixture("kyber-base-usdc-eth-routes")
        let body = try KyberSwapClient.buildBody(routes: routes, intent: S.baseIntent())
        let summary = try RawJSON.value(routes, path: ["data", "routeSummary"])
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.hasPrefix(#"{"routeSummary":{"#))
        #expect(body.range(of: summary) != nil)
        #expect(text.hasSuffix(#","sender":"0x9d8a62f656a8d1615c1294fd71e9cfb3e4855a4f","recipient":"0x9d8a62f656a8d1615c1294fd71e9cfb3e4855a4f","slippageTolerance":50,"source":"escalibur"}"#))
        // O corpo e JSON valido e o routeSummary relido e o mesmo objeto.
        let parsed = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        let original = try JSONSerialization.jsonObject(with: routes) as! [String: Any]
        #expect(NSDictionary(dictionary: parsed["routeSummary"] as! [String: Any]) == NSDictionary(dictionary: (original["data"] as! [String: Any])["routeSummary"] as! [String: Any]))
    }

    @Test("Recorte de JSON cru: chaves aninhadas, strings com chaves e aspas escapadas")
    func rawJSON() throws {
        let data = Data(#"{"a":1,"b":{"x":"}{\"","y":[1,{"z":2}],"k":{"q":true}},"c":null}"#.utf8)
        #expect(String(decoding: try RawJSON.value(data, path: ["b", "y"]), as: UTF8.self) == #"[1,{"z":2}]"#)
        #expect(String(decoding: try RawJSON.value(data, path: ["b", "x"]), as: UTF8.self) == #""}{\"""#)
        #expect(String(decoding: try RawJSON.value(data, path: ["b", "k"]), as: UTF8.self) == #"{"q":true}"#)
        #expect(String(decoding: try RawJSON.value(data, path: ["c"]), as: UTF8.self) == "null")
        #expect(throws: RawJSON.Failure.self) { try RawJSON.value(data, path: ["nada"]) }
    }

    @Test("Formatos: tolerancia da LI.FI e da De¹, impacto em dolar e em percentual")
    func wireFormats() {
        #expect(LiFiClient.fraction(TradeDecimal(mantissa: 50, scale: 4)) == "0.0050")
        #expect(LiFiClient.fraction(TradeDecimal(mantissa: 40, scale: 2)) == "0.40")
        #expect(LiFiClient.fraction(TradeDecimal(mantissa: 150, scale: 2)) == "1.50")
        #expect(TradeWire.impactBps(inUSD: "100.03", outUSD: "99.73") == 29)
        #expect(TradeWire.impactBps(inUSD: "99.99", outUSD: "100.02") == 0)
        #expect(TradeWire.percentText("0.02%") == 2)
        #expect(TradeWire.percentText("-0.01%") == 0)
        #expect(TradeWire.percentText("12.5%") == 1_250)
    }

    @Test("Resposta com quantia como numero JSON e recusada (sem Double no caminho do dinheiro)")
    func numbersRefused() {
        let bad = Data(#"{"code":200,"data":{"to":"0x6352a56caadC4F1E25CD6c75970Fa768A3304e64","data":"0x90411a32","value":0,"outAmount":"1"}}"#.utf8)
        #expect(throws: TradeProviderError.badResponse(.de1, "json")) { try De1Client.parse(bad) }
        let noRoute = Data(#"{"code":500,"error":"no route"}"#.utf8)
        #expect(throws: TradeProviderError.noRoute(.de1)) { try De1Client.parse(noRoute) }
    }
}

// MARK: Meta-agregador

/// Provedor de mentira: devolve uma proposta gravada depois de um atraso, ou falha.
@Suite("Troca: estado da ordem limite")
struct TradeStateCoWTests {
    @Test("Auditoria 2, B4: a allowance ao VaultRelayer tem de ser a mesma nas duas fontes")
    func agreedAllowance() throws {
        #expect(try TradeStateReader.agreedAllowance([100, 100]) == 100)
        #expect(try TradeStateReader.agreedAllowance([0, 0]) == 0)
        // Uma fonte dizendo "exata" e a outra mostrando sobra: nada e montado.
        #expect(throws: TradeStateError.sourcesDisagree("allowance")) { try TradeStateReader.agreedAllowance([100, 500]) }
        #expect(throws: TradeStateError.sourcesDisagree("allowance")) { try TradeStateReader.agreedAllowance([100]) }
        #expect(throws: TradeStateError.sourcesDisagree("allowance")) { try TradeStateReader.agreedAllowance([]) }
    }

    /// O MEV Blocker simula a troca na Ethereum, mas nao le o nonce, o saldo nem o Permit2 do dono (terceira revisao, 02/12/2026).
    @Test("Leituras do endereco do dono sem o MEV Blocker; ele segue na simulacao")
    func mevBlockerOnlySimulates() async {
        let reader = TradeStateReader()
        let reads = await reader.readProviders(.ethereum)
        #expect(!reads.isEmpty && !reads.contains { $0.name == "mevblocker" || $0.baseURL.host == "rpc.mevblocker.io" })
        #expect(Endpoints.tradeSimulation["ethereum"]?.contains { $0.name == "mevblocker" } == true)
        // O BlockRazor saiu antes de publicar (decisao do dono, 08/12/2026): a simulacao na Ethereum fica com tres donos
        // distintos (PublicNode, MEV Blocker e dRPC), e nenhuma lista o tem.
        #expect(Endpoints.tradeSimulation["ethereum"]?.map(\.name) == ["publicnode", "mevblocker", "drpc"])
        #expect(Set(Endpoints.tradeSimulation["ethereum"]?.map(\.operatorName) ?? []).count == 3)
        #expect(!(Endpoints.tradeSimulation.values.joined().contains { $0.baseURL.host == "eth.blockrazor.xyz" }))
        #expect(!reads.contains { $0.baseURL.host == "eth.blockrazor.xyz" })
        // A Unichain: o RPC oficial ja e fonte de leitura geral da rede, e segue.
        #expect(await reader.readProviders(.unichain).contains { $0.baseURL.host == "mainnet.unichain.org" })
    }
}

struct StubSource: TradeQuoteSource {
    let provider: TradeProvider
    let delay: Duration
    let proposal: TradeProposal?

    func propose(_ request: TradeQuoteRequest) async throws -> TradeProposal {
        try await Task.sleep(for: delay)
        guard let proposal else { throw TradeProviderError.http(provider, .status(500)) }
        return proposal
    }
}

/// Uma porta que o teste abre num evento (a parcial chegou), e nunca pelo relogio. A espera atende ao cancelamento (o prazo
/// duro da rodada, que cancela os provedores, ou o `timeLimit` do teste): uma porta que nunca abre reprova o teste em vez de
/// prender o processo.
final class QuoteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var next = 0

    func open() {
        let ready: [CheckedContinuation<Bool, Never>] = lock.withLock {
            isOpen = true
            defer { waiters = [:] }
            return Array(waiters.values)
        }
        for waiter in ready { waiter.resume(returning: true) }
    }

    /// Verdadeiro quando a porta abriu; falso se a tarefa for cancelada antes.
    func wait() async -> Bool {
        let id: Int = lock.withLock {
            next += 1
            return next
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let now: Bool? = lock.withLock {
                    if isOpen { return true }
                    if Task.isCancelled { return false }
                    waiters[id] = continuation
                    return nil
                }
                if let now { continuation.resume(returning: now) }
            }
        } onCancel: {
            let waiting = lock.withLock { waiters.removeValue(forKey: id) }
            waiting?.resume(returning: false)
        }
    }
}

/// Responde so depois que a porta abre; cancelado antes, nao responde.
struct GatedSource: TradeQuoteSource {
    let provider: TradeProvider
    let gate: QuoteGate
    let proposal: TradeProposal?

    func propose(_ request: TradeQuoteRequest) async throws -> TradeProposal {
        guard await gate.wait() else { throw CancellationError() }
        guard let proposal else { throw TradeProviderError.http(provider, .status(500)) }
        return proposal
    }
}

@Suite("Troca: meta-agregador")
struct TradeAggregatorTests {
    typealias S = TradeNetworkSupport

    static func proposals() throws -> [TradeProvider: TradeProposal] {
        [
            .velora: try VeloraClient.parse(S.fixture("velora-base-usdc-eth")),
            .kyberSwap: try KyberSwapClient.parse(routes: S.fixture("kyber-base-usdc-eth-routes"), build: S.fixture("kyber-base-usdc-eth-build")),
            .lifi: try LiFiClient.parse(S.fixture("lifi-base-usdc-eth")),
            .de1: try De1Client.parse(S.fixture("de1-base-usdc-eth")),
            .uniswap: try S.uniswap(),
            .pancakeswap: try S.pancake(),
        ]
    }

    @Test("C5: no prazo mole com duas validas, a rodada responde o parcial e termina sozinha no cache")
    func quoteFirstAnswersEarly() async throws {
        let p = try Self.proposals()
        let gate = QuoteGate()
        let aggregator = TradeAggregator(sources: [
            StubSource(provider: .velora, delay: .milliseconds(5), proposal: p[.velora]),
            StubSource(provider: .kyberSwap, delay: .milliseconds(5), proposal: p[.kyberSwap]),
            GatedSource(provider: .lifi, gate: gate, proposal: p[.lifi]),
        ])
        let intent = try S.baseIntent()
        let early = await aggregator.quoteFirst(intent, costs: .free, softDeadline: .milliseconds(50), hardDeadline: .seconds(30))
        #expect(!early.isFinal)
        #expect(Set(early.ranked.map(\.quote.provider)) == [.velora, .kyberSwap])
        // A lenta responde depois: a rodada termina e guarda o conjunto completo, que a recotacao seguinte recebe.
        gate.open()
        var full = await aggregator.quote(intent, costs: .free)
        for _ in 0..<200 where full.ranked.count < 3 {
            try await Task.sleep(for: .milliseconds(10))
            full = await aggregator.quote(intent, costs: .free)
        }
        #expect(Set(full.ranked.map(\.quote.provider)) == [.velora, .kyberSwap, .lifi])

        // Uma so valida no prazo mole: espera a rodada (o validador pede duas fontes ou a referencia).
        let lone = TradeAggregator(sources: [
            StubSource(provider: .velora, delay: .milliseconds(5), proposal: p[.velora]),
            StubSource(provider: .kyberSwap, delay: .milliseconds(300), proposal: p[.kyberSwap]),
        ])
        let waited = await lone.quoteFirst(intent, costs: .free, softDeadline: .milliseconds(50), hardDeadline: .seconds(30))
        #expect(waited.ranked.count == 2)
    }

    @Test("Todos respondem: ranking pelo garantido, na ordem")
    func allAnswer() async throws {
        let p = try Self.proposals()
        // As gravacoes sao da Base: a ShibaSwap, so na Ethereum, fica de fora.
        let aggregator = TradeAggregator(sources: TradeProvider.allCases.filter { p[$0] != nil }.map {
            StubSource(provider: $0, delay: .milliseconds(10), proposal: p[$0])
        })
        let set = await aggregator.quote(try S.baseIntent(), costs: .free)
        #expect(set.ranked.count == 6)
        #expect(set.failures.isEmpty && set.pending.isEmpty)
        let guaranteed = set.ranked.map(\.quote.guaranteedOut)
        #expect(guaranteed == guaranteed.sorted(by: >))
    }

    /// Por eventos, e nao pelo relogio de parede: com a maquina carregada, o relogio media a fila do executor (a parcial em
    /// 3,14 s contra o teto de 2,9 s no CI local de 30/11/2026). Os prazos sao injetados. Antes do prazo mole (aqui de 30 s,
    /// que os provedores imediatos nunca alcancam), so a final. Depois dele, o lento so responde quando a parcial ja chegou
    /// (`QuoteGate`): a parcial sai pelo prazo mole, com o que chegou e o lento pendente, e a final espera o lento. Se a
    /// parcial nao saisse no prazo mole, o prazo duro (30 s) fecharia a rodada sem o lento, e o teste reprovaria pelo
    /// resultado; o limite de 10 minutos so pega o que nem o prazo duro cortasse.
    // Limite de 10 minutos, o da suite para travamento (17/12/2026): na suite inteira em paralelo, o tempo do teste conta a fila
    // do pool cooperativo (de 40 a 100 s com a maquina carregada, para menos de 1 s de trabalho), e 1 ou 2 minutos falhavam a toa.
    @Test("Prazo mole: a primeira parcial sai no prazo mole com o que chegou; a final espera o lento", .timeLimit(.minutes(10)))
    func softDeadline() async throws {
        let p = try Self.proposals()
        // Os prazos da tela nao mudaram: as parciais a partir de 1,5 s, a rodada fecha em 4 s.
        #expect(TradeAggregator.softDeadline == .milliseconds(1_500) && TradeAggregator.hardDeadline == .seconds(4))

        let quick = TradeAggregator(sources: [
            StubSource(provider: .velora, delay: .zero, proposal: p[.velora]),
            StubSource(provider: .kyberSwap, delay: .zero, proposal: p[.kyberSwap]),
        ])
        var snapshots = [TradeQuoteSet]()
        for await set in quick.updates(try S.baseIntent(), costs: .free, softDeadline: .seconds(30), hardDeadline: .seconds(40)) {
            snapshots.append(set)
        }
        #expect(snapshots.count == 1)
        #expect(snapshots.last?.isFinal == true)
        #expect(snapshots.last?.ranked.count == 2)

        let gate = QuoteGate()
        let slow = TradeAggregator(sources: [
            StubSource(provider: .velora, delay: .zero, proposal: p[.velora]),
            GatedSource(provider: .kyberSwap, gate: gate, proposal: p[.kyberSwap]),
        ])
        var parts = [TradeQuoteSet]()
        for await set in slow.updates(try S.baseIntent(), costs: .free, softDeadline: .milliseconds(50), hardDeadline: .seconds(30)) {
            parts.append(set)
            if !set.isFinal { gate.open() }
        }
        #expect(parts.count == 2)
        #expect(parts.first?.isFinal == false)
        #expect(parts.first?.ranked.map(\.quote.provider) == [.velora])
        #expect(parts.first?.pending == [.kyberSwap])
        #expect(parts.last?.isFinal == true)
        #expect(parts.last?.ranked.count == 2)
        #expect(parts.last?.pending.isEmpty == true)
    }

    @Test("Cada provedor de troca tem endereco em Endpoints.trade")
    func everyProviderHasEndpoint() {
        // Uniswap, PancakeSwap e ShibaSwap cotam na cadeia, pelos RPCs da rede: no circuit
        // breaker sao so o nome.
        let onChain: Set<TradeProvider> = [.uniswap, .pancakeswap, .shibaswap]
        for provider in TradeProvider.allCases where !onChain.contains(provider) {
            #expect(Endpoints.trade[provider.rawValue] != nil, "\(provider)")
        }
        #expect(Endpoints.trade["uniswap"] == nil)
        for provider in onChain {
            #expect(Endpoints.trade[provider.rawValue] == nil && TradeAggregator.poolEntry(provider).name == provider.rawValue)
        }
    }

    @Test("Prazo duro: quem nao respondeu ate o duro fica de fora, marcado como prazo")
    func hardDeadline() async throws {
        let p = try Self.proposals()
        let aggregator = TradeAggregator(sources: [
            StubSource(provider: .velora, delay: .milliseconds(10), proposal: p[.velora]),
            StubSource(provider: .kyberSwap, delay: .seconds(5), proposal: p[.kyberSwap]),
        ])
        // Sem limite de relogio aqui: com a suite inteira rodando, os testes de Argon2
        // ocupam o pool cooperativo e atrasam qualquer temporizador. O corte e provado
        // pelo resultado: a proposta lenta existe e ficou de fora, marcada como prazo.
        let set = await aggregator.quote(try S.baseIntent(), costs: .free, softDeadline: .milliseconds(100), hardDeadline: .milliseconds(600))
        #expect(set.ranked.map(\.quote.provider) == [.velora])
        #expect(set.pending == [.kyberSwap])
        #expect(set.failures[.kyberSwap] == .timedOut(.kyberSwap))
        #expect(set.isFinal)

        let none = TradeAggregator(sources: [StubSource(provider: .velora, delay: .seconds(5), proposal: nil)])
        let empty = await none.quote(try S.baseIntent(), costs: .free, softDeadline: .milliseconds(100), hardDeadline: .milliseconds(500))
        #expect(empty.ranked.isEmpty)
        #expect(empty.pending == [.velora])
    }

    @Test("Calldata recusada conta como falha; tres falhas tiram o provedor por 60 s")
    func circuitBreaker() async throws {
        let p = try Self.proposals()
        // A Kyber "responde" com a calldata da Velora: router errado para o provedor.
        let hostile = p[.velora]!
        let lying = TradeProposal(provider: .kyberSwap, chainID: nil, from: nil, to: hostile.to, value: hostile.value, data: hostile.data,
                                  expectedOut: hostile.expectedOut, spender: nil, gasEstimate: nil, routeSources: nil, reportedPriceImpactBps: nil)
        let aggregator = TradeAggregator(sources: [
            StubSource(provider: .velora, delay: .milliseconds(5), proposal: p[.velora]),
            StubSource(provider: .kyberSwap, delay: .milliseconds(5), proposal: lying),
        ])
        for _ in 0..<3 {
            let set = await aggregator.quote(try S.baseIntent(), costs: .free, useCache: false)
            #expect(set.failures[.kyberSwap] == .refused(.kyberSwap, .routerNotAllowed(hostile.to)))
        }
        let benched = await aggregator.quote(try S.baseIntent(), costs: .free, useCache: false)
        #expect(benched.failures[.kyberSwap] == .benched(.kyberSwap))
        #expect(benched.ranked.map(\.quote.provider) == [.velora])
    }

    @Test("Provedor fora da rede nem e chamado (De¹ na Avalanche)")
    func unsupportedChain() async throws {
        let avaxUSDC = EVMToken(chain: .avalanche, contract: try EVMAddress("0xB97EF9Ef8734C71904D8002F8b6Bc66Dd9c48a6E"), symbol: "USDC", decimals: 6)
        let intent = try TradeIntent(owner: S.owner, sell: .token(avaxUSDC), buy: .native(.avalanche), amountIn: 1_000_000, slippageBps: 50)
        let aggregator = TradeAggregator(sources: [StubSource(provider: .de1, delay: .milliseconds(1), proposal: nil)])
        let set = await aggregator.quote(intent, costs: .free)
        #expect(set.failures[.de1] == .unsupported(.de1))
    }
}

@Suite("Troca: CoW, corpo das requisicoes")
struct TradeCoWClientTests {
    typealias S = TradeNetworkSupport

    /// Chave de teste da EIP-155 (0x46...46), sem valor.
    static func sign(_ digest: [UInt8]) throws -> ProducedSignature {
        let key = SecureBytes(capacity: 32)
        key.replaceAll(with: [UInt8](repeating: 0x46, count: 32))
        defer { key.wipe() }
        let (compact, recoveryID) = try Secp256k1.signRecoverable(digest: digest, privateKey: key)
        return ProducedSignature(bytes: compact, recoveryID: recoveryID)
    }

    static func account() throws -> EVMAccount {
        let key = SecureBytes(capacity: 32)
        key.replaceAll(with: [UInt8](repeating: 0x46, count: 32))
        defer { key.wipe() }
        return try EVMAccount(path: DerivationPath("m/44'/60'/0'/0/0")!, publicKey: Secp256k1.publicKey(of: key))
    }

    @Test("Envio da ordem: corpo com a ordem local, assinatura r||s||v e appData cheio")
    func submissionBody() throws {
        let account = try Self.account()
        let intent = try CoWLimitOrderIntent(owner: account.address, sell: .token(S.baseUSDC), buy: .native(.base), sellAmount: 100_000_000,
                                             price: CoWLimitPrice("0.0004")!)
        let state = CoWChainState(
            network: EVMNetworkState(chain: .base, pendingNonces: [1, 1], baseFeePerGas: 5_000_000,
                                     priorityFees: EVMPriorityFees(slow: 1, normal: 1, fast: 1), gasEstimate: 46_000,
                                     l1DataFee: 1_000, nativeBalance: BigUInt(decimal: "1000000000000000000")!, destinationHasCode: true),
            sellToken: EVMTokenState(contractHasCode: true, balance: 100_000_000, allowance: 100_000_000)
        )
        let plan = try CoWPlanner.planLimitOrder(walletID: UUID(), account: account, intent: intent, state: state)
        #expect(plan.prerequisiteCount == 0)
        let message = plan.signingPlan.transactions[plan.orderSignatureIndex] as! EIP712ValidatedMessage
        let signed = try message.assemble(with: [Self.sign(message.digest)])
        let body = try CoWClient.submissionBody(plan, signature: signed)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        #expect(json["signingScheme"] as? String == "eip712")
        #expect(json["receiver"] as? String == "0x9d8a62f656a8d1615c1294fd71e9cfb3e4855a4f")
        #expect(json["buyAmount"] as? String == "40000000000000000")
        #expect(json["feeAmount"] as? String == "0")
        #expect(json["appData"] as? String == CoWAppData.limitOrder.json)
        #expect(json["appDataHash"] as? String == CoWAppData.limitOrder.hashHex)
        #expect((json["signature"] as? String)?.count == 132)
        // Assinatura de outro digesto e recusada antes de sair do aparelho.
        let wrong = try message.assemble(with: [Self.sign(message.digest)])
        let forged = SignedTransaction(chainID: wrong.chainID, raw: wrong.raw, encoded: wrong.encoded, id: "0x00")
        #expect(throws: CoWClientError.malformedSignature) { try CoWClient.submissionBody(plan, signature: forged) }
    }

    @Test("Consulta: ordem real da API lida, conferida contra o UID e contra a ordem esperada")
    func orderStatus() throws {
        let data = try S.fixture("cow-base-order-limit")
        let response = try JSONDecoder().decode(CoWClient.OrderResponse.self, from: data)
        let status = try CoWClient.status(response, chain: .base)
        #expect(status.status == .fulfilled)
        #expect(status.executedSellAmount == 48_645_716)
        #expect(status.remainingSellAmount == 0)
        #expect(CoWProtocol.owner(ofUID: status.uid) == status.owner)
    }

    @Test("Ordens abertas: so as do dono, abertas, nao invalidadas, no prazo e com saldo a vender")
    func openOrders() throws {
        // A ordem real gravada, com o estado trocado aqui para cada caso.
        let recorded = try JSONSerialization.jsonObject(with: try S.fixture("cow-base-order-limit")) as! [String: Any]
        let owner = try EVMAddress(recorded["owner"] as! String)
        func order(_ changes: [String: Any]) -> [String: Any] { recorded.merging(changes) { _, new in new } }
        let list: [[String: Any]] = [
            order(["status": "open", "executedSellAmount": "0"]),
            order(["status": "fulfilled"]),
            order(["status": "open", "invalidated": true, "executedSellAmount": "0"]),
            order(["status": "open", "executedSellAmount": recorded["sellAmount"] as! String]),
        ]
        let data = try JSONSerialization.data(withJSONObject: list)
        // O relogio do aparelho nao entra na conta: a ordem que a API diz aberta fica, mesmo depois do validTo
        // no relogio (quarta passada de 03/11/2026).
        let open = try CoWClient.openOrders(data, owner: owner, chain: .base)
        #expect(open.count == 1 && open.first?.status == .open && open.first?.remainingSellAmount == BigUInt(decimal: recorded["sellAmount"] as! String))
        // De outro dono: fora (o UID diz o dono, e a API nao escolhe por ele).
        #expect(try CoWClient.openOrders(data, owner: try EVMAddress("0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"), chain: .base).isEmpty)
    }

    @Test("Ordens listadas: os campos tem de dar o digesto do UID; um valor trocado, um campo que falta ou outra rede recusam a lista (terceira passada de 03/11/2026)")
    func listedOrderMatchesItsUID() throws {
        let recorded = try JSONSerialization.jsonObject(with: try S.fixture("cow-base-order-limit")) as! [String: Any]
        let owner = try EVMAddress(recorded["owner"] as! String)
        func listing(_ changes: [String: Any], removing: String? = nil) throws -> Data {
            var order = recorded.merging(["status": "open", "executedSellAmount": "0"].merging(changes) { _, new in new }) { _, new in new }
            if let removing { order[removing] = nil }
            return try JSONSerialization.data(withJSONObject: [order])
        }
        #expect(try CoWClient.openOrders(try listing([:]), owner: owner, chain: .base).count == 1)
        #expect(throws: CoWClientError.orderMismatch) { try CoWClient.openOrders(try listing(["sellAmount": "1"]), owner: owner, chain: .base) }
        #expect(throws: CoWClientError.orderMismatch) { try CoWClient.openOrders(try listing(["kind": "buy"]), owner: owner, chain: .base) }
        #expect(throws: CoWClientError.orderMismatch) { try CoWClient.openOrders(try listing([:], removing: "appData"), owner: owner, chain: .base) }
        #expect(throws: CoWClientError.orderMismatch) { try CoWClient.openOrders(try listing([:]), owner: owner, chain: .ethereum) }
    }
}

@Suite("Troca: cotacao da CoW")
struct TradeCoWQuoteTests {
    typealias S = TradeNetworkSupport
    static let eth = try! EVMAddress("0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE")

    @Test("Resposta real (100 USDC por ETH na Base): vende o valor cheio, cotado ja sem as taxas")
    func parses() throws {
        let quote = try CoWClient.quote(try S.fixture("cow-quote-base-usdc-eth"), sellToken: S.baseUSDC.contract, buyToken: Self.eth,
                                        sellAmount: 100_000_000, owner: S.owner)
        #expect(quote.sellAmount == 100_000_000)
        #expect(quote.buyAmount == BigUInt(decimal: "39923262629304184"))
        #expect(quote.feeAmount == 1_881)
        #expect(quote.protocolFeeBps == 2)
        #expect(!quote.verified)
    }

    @Test("Outro token, outro valor ou outro destinatario: recusa")
    func mismatches() throws {
        let data = try S.fixture("cow-quote-base-usdc-eth")
        let other = try EVMAddress("0x4200000000000000000000000000000000000006")
        #expect(throws: CoWClientError.orderMismatch) {
            _ = try CoWClient.quote(data, sellToken: S.baseUSDC.contract, buyToken: other, sellAmount: 100_000_000, owner: S.owner)
        }
        #expect(throws: CoWClientError.orderMismatch) {
            _ = try CoWClient.quote(data, sellToken: S.baseUSDC.contract, buyToken: Self.eth, sellAmount: 100_000_001, owner: S.owner)
        }
        #expect(throws: CoWClientError.orderMismatch) {
            _ = try CoWClient.quote(data, sellToken: S.baseUSDC.contract, buyToken: Self.eth, sellAmount: 100_000_000, owner: other)
        }
        let buyKind = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"kind\":\"sell\"", with: "\"kind\":\"buy\"").utf8)
        #expect(throws: CoWClientError.orderMismatch) {
            _ = try CoWClient.quote(buyKind, sellToken: S.baseUSDC.contract, buyToken: Self.eth, sellAmount: 100_000_000, owner: S.owner)
        }
    }
}
