@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// Apoio dos testes da troca EVM.
///
/// As cotacoes sao as respostas reais dos quatro provedores gravadas em
/// Fixtures/evm/troca (100 USDC -> ETH na Base, dono 0x9d8A...5A4F), lidas pelos clientes
/// reais e entregues ao `TradeAggregator` real, que valida e ranqueia. O estado da cadeia
/// e sintetico e dito aqui: nonce 7, baseFee 0,005 gwei, gorjeta 0,001 gwei, taxa L1 de
/// 20 gwei por transacao, e duas simulacoes honestas de fontes diferentes.
enum EVMTradeFixtures {
    static let amount = BigUInt(100_000_000)
    static let usdc = TokenRegistry.find(chainID: "base", contract: "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913")!
    static let usdcToken = EVMToken(chain: .base, contract: try! EVMAddress("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"), symbol: "USDC", decimals: 6)
    static let l1Fee = BigUInt(20_000_000_000)

    static func proposals() throws -> [TradeProposal] {
        [
            try VeloraClient.parse(EVMFixtures.trade("velora-base-usdc-eth")),
            try KyberSwapClient.parse(routes: EVMFixtures.trade("kyber-base-usdc-eth-routes"), build: EVMFixtures.trade("kyber-base-usdc-eth-build")),
            try LiFiClient.parse(EVMFixtures.trade("lifi-base-usdc-eth")),
            try De1Client.parse(EVMFixtures.trade("de1-base-usdc-eth")),
            try uniswap(),
            try pancake(),
        ]
    }

    /// A PancakeSwap pela v3 USDC/WETH 0,05%, 2% abaixo da menor dos agregadores (por ultimo).
    static func pancake() throws -> TradeProposal {
        let intent = try intent()
        let reference = try uniswap().expectedOut * BigUInt(98) / BigUInt(99)
        let deployment = PancakeDeployment.on(.base)!
        let built = try PancakeCalldata.encode(route: .v3(tokens: [usdcToken.contract, deployment.wrappedNative], fees: [500]), intent: intent,
                                               minimumOut: intent.minimumOut(forExpected: reference),
                                               deadline: UInt64(Date().addingTimeInterval(600).timeIntervalSince1970), deployment: deployment)
        return TradeProposal(provider: .pancakeswap, chainID: 8453, from: intent.owner, to: deployment.router, value: built.value, data: built.data,
                             expectedOut: reference, spender: deployment.router, gasEstimate: 170_000, routeSources: nil, reportedPriceImpactBps: nil)
    }

    /// A Uniswap nao tem resposta gravada: a calldata e montada pela rota direta USDC/ETH da
    /// v4, com a estimativa 1% abaixo da menor dos agregadores (fica por ultimo no ranking,
    /// e os testes do vencedor continuam valendo).
    static func uniswap() throws -> TradeProposal {
        let intent = try intent()
        let lowest = try [
            VeloraClient.parse(EVMFixtures.trade("velora-base-usdc-eth")).expectedOut,
            KyberSwapClient.parse(routes: EVMFixtures.trade("kyber-base-usdc-eth-routes"), build: EVMFixtures.trade("kyber-base-usdc-eth-build")).expectedOut,
            LiFiClient.parse(EVMFixtures.trade("lifi-base-usdc-eth")).expectedOut,
            De1Client.parse(EVMFixtures.trade("de1-base-usdc-eth")).expectedOut,
        ].min()!
        let expected = lowest * BigUInt(99) / BigUInt(100)
        let deployment = UniswapDeployment.on(.base)!
        let built = try UniswapCalldata.encode(
            route: .v4(currencies: [usdcToken.contract, .zero], tiers: [UniswapV4Tier(fee: 500, tickSpacing: 10)]),
            intent: intent, minimumOut: intent.minimumOut(forExpected: expected),
            deadline: UInt64(Date().addingTimeInterval(600).timeIntervalSince1970), deployment: deployment
        )
        return TradeProposal(provider: .uniswap, chainID: 8453, from: intent.owner, to: deployment.router, value: built.value, data: built.data,
                             expectedOut: expected, spender: EIP712ValidatedMessage.permit2, gasEstimate: 180_000, routeSources: nil,
                             reportedPriceImpactBps: nil)
    }

    static func intent(amount: BigUInt = amount) throws -> TradeIntent {
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)
        return try TradeIntent(owner: owner, sell: .token(usdcToken), buy: .native(.base), amountIn: amount, slippageBps: 50)
    }

    /// `acceptsUnanchored`: sem preco de referencia a troca pede o aceite do dono tambem com duas fontes (checagem
    /// final de 16/11/2026, M3); os testes do plano sem oraculo marcam o aceite, como o dono faria.
    static func request(amount: BigUInt = amount, acceptsUnanchored: Bool = false) throws -> TradeRequest {
        TradeRequest(walletID: UUID(), chain: .base, account: try EVMTestAccounts.testAccount(on: .base), sell: usdc,
                     buy: .native(.base), amountIn: amount, slippageBasisPoints: 50, acceptsUnanchored: acceptsUnanchored)
    }

    /// Os provedores que tem router na Base, onde estao as gravacoes (a ShibaSwap so existe
    /// na Ethereum).
    static var baseProviders: [TradeProvider] { TradeProvider.allCases.filter { TradeAllowlist.router(for: $0, on: .base) != nil } }

    /// A mesma cotacao validada que o agregador produz, para o teste saber o esperado.
    static func validated(_ provider: TradeProvider) throws -> ValidatedTradeQuote {
        let proposal = try #require(try proposals().first { $0.provider == provider })
        return try TradeValidator.validate(proposal, intent: intent())
    }

    static func network(localNextNonce: UInt64? = nil, gas: UInt64 = 21_000, l1: BigUInt? = nil,
                        balance: BigUInt = BigUInt(decimal: "1000000000000000000")!) -> EVMNetworkState {
        EVMNetworkState(
            chain: .base, pendingNonces: [7, 7], localNextNonce: localNextNonce, baseFeePerGas: 5_000_000,
            priorityFees: EVMPriorityFees(slow: 1_000_000, normal: 1_000_000, fast: 2_000_000), gasEstimate: gas,
            l1DataFee: l1, nativeBalance: balance, destinationHasCode: true
        )
    }

    // MARK: Simulacao sintetica

    static let transferTopic = Hash.keccak256(Array("Transfer(address,address,uint256)".utf8))
    static let approvalTopic = Hash.keccak256(Array("Approval(address,address,uint256)".utf8))
    static let nativePseudoToken = EVMAddress(bytes: [UInt8](repeating: 0xEE, count: 20))!
    /// Um pool qualquer, para as simulacoes dos routers locais.
    static let pool = try! EVMAddress("0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640")

    static func topic(_ address: EVMAddress) -> [UInt8] { [UInt8](repeating: 0, count: 12) + address.bytes }
    static func word(_ value: BigUInt) -> [UInt8] { value.bigEndianBytes(padTo: 32)! }

    /// O que um no honesto devolveria: o approve exato e a troca, com o vendido saindo do
    /// dono e o comprado entrando.
    /// `receivedBps`: quanto do estimado chega ao dono nesta fonte (10.000: tudo).
    static func simulation(_ quote: ValidatedTradeQuote, allowance: BigUInt?, source: String, success: Bool = true,
                           receivedBps: UInt64 = 10_000) -> TradeSimulation {
        let intent = quote.intent
        var calls = [TradeSimulatedCall]()
        for value in TradePlanner.approvals(for: quote, currentAllowance: allowance) {
            calls.append(TradeSimulatedCall(success: true, gasUsed: 46_000, logs: [
                TradeSimulatedLog(address: intent.sell.contract!, topics: [approvalTopic, topic(intent.owner), topic(quote.spender)], data: word(value)),
            ]))
        }
        let sell = intent.sell.contract ?? nativePseudoToken
        let buy = intent.buy.contract ?? nativePseudoToken
        // Os routers locais nao guardam nada (`TradeSimulationCheck.refuseRouterLeftover`): o vendido vai do dono ao pool
        // (a moeda nativa, pelo router, inteira) e quem paga o dono e o pool.
        let local = [.uniswap, .pancakeswap].contains(quote.provider)
        let payer = local ? pool : quote.to
        var logs = [TradeSimulatedLog(address: sell, topics: [transferTopic, topic(intent.owner), topic(local && !intent.sell.isNative ? pool : quote.to)],
                                      data: word(intent.amountIn))]
        if local, intent.sell.isNative {
            logs.append(TradeSimulatedLog(address: sell, topics: [transferTopic, topic(quote.to), topic(pool)], data: word(intent.amountIn)))
        }
        logs.append(TradeSimulatedLog(address: buy, topics: [transferTopic, topic(payer), topic(intent.owner)], data: word(quote.expectedOut * BigUInt(receivedBps) / BigUInt(10_000))))
        calls.append(TradeSimulatedCall(success: success, gasUsed: 310_000, logs: logs))
        // A autorizacao que sobra ao spender depois da troca (`TradeSimulationRequest.allowanceProbe`): zero.
        if intent.sell.contract != nil { calls.append(TradeSimulatedCall(success: true, gasUsed: 2_600, logs: [], returnData: [UInt8](repeating: 0, count: 32))) }
        return TradeSimulation(source: source, calls: calls)
    }
}

/// Um provedor que devolve a proposta gravada para o valor gravado, e "sem rota" para
/// qualquer outro (as fracoes da divisao).
struct RecordedQuoteSource: TradeQuoteSource {
    let provider: TradeProvider
    let proposal: TradeProposal
    let amountIn: BigUInt
    let counter: EVMCallCounter

    func propose(_ request: TradeQuoteRequest) async throws -> TradeProposal {
        await counter.add(provider.rawValue)
        guard request.intent.amountIn == amountIn else { throw TradeProviderError.noRoute(provider) }
        return proposal
    }
}

actor EVMCallCounter {
    private(set) var counts: [String: Int] = [:]
    func add(_ key: String) { counts[key, default: 0] += 1 }
    func count(_ key: String) -> Int { counts[key] ?? 0 }
}

/// O estado da cadeia para a troca, sintetico e configuravel.
actor FakeTradeChain: EVMTradeChainReading {
    var tokenBalance: BigUInt
    var allowance: BigUInt
    var failingSimulationSource: String?
    /// Os provedores cuja rota reverte na simulacao, nas duas fontes.
    var failingSimulationProviders: Set<TradeProvider> = []
    /// A perna da divisao que reverte quando as pernas rodam em sequencia (pool em comum:
    /// sozinha ela passa).
    var failingSequenceLeg: Int?
    private(set) var sequences: [[TradeProvider]] = []
    private(set) var reads: [(provider: TradeProvider, localNextNonce: UInt64?)] = []

    init(tokenBalance: BigUInt = BigUInt(1_000_000_000), allowance: BigUInt = 0, failingSimulationSource: String? = nil,
         failingSimulationProviders: Set<TradeProvider> = [], failingSequenceLeg: Int? = nil) {
        self.tokenBalance = tokenBalance
        self.allowance = allowance
        self.failingSimulationSource = failingSimulationSource
        self.failingSimulationProviders = failingSimulationProviders
        self.failingSequenceLeg = failingSequenceLeg
    }

    /// O que a sonda da taxa devolve, uma leitura por chamada (a ultima se repete). Vazio: nada medido.
    var feeReadings: [TransferFeeReading?] = []
    private(set) var feeReads = 0
    func setFeeReadings(_ readings: [TransferFeeReading?]) { feeReadings = readings }

    func transferFee(chain: Chain, token: EVMAddress) async throws -> TransferFeeReading? {
        defer { feeReads += 1 }
        guard !feeReadings.isEmpty else { return nil }
        return feeReadings[min(feeReads, feeReadings.count - 1)]
    }

    /// Quanto do estimado chega ao dono na simulacao, por fonte ("publicnode", "drpc") e por provedor (nas duas fontes).
    var sourceReceivedBps: [String: UInt64] = [:]
    var providerReceivedBps: [TradeProvider: UInt64] = [:]
    /// O mesmo, so na simulacao em sequencia da divisao (as duas fontes).
    var sequenceReceivedBps: UInt64?
    func setReceived(source: String, bps: UInt64) { sourceReceivedBps[source] = bps }
    func setReceived(provider: TradeProvider, bps: UInt64) { providerReceivedBps[provider] = bps }
    func setSequenceReceived(bps: UInt64?) { sequenceReceivedBps = bps }
    func receivedBps(_ source: String, _ provider: TradeProvider) -> UInt64 { sourceReceivedBps[source] ?? providerReceivedBps[provider] ?? 10_000 }

    func simulateSequence(_ legs: [TradeSimulationLeg]) async throws -> [TradeSimulation] {
        sequences.append(legs.map(\.quote.provider))
        return ["publicnode", "drpc"].map { source in
            TradeSimulation(source: source, calls: legs.enumerated().flatMap { index, leg in
                EVMTradeFixtures.simulation(leg.quote, allowance: allowance, source: source, success: index != failingSequenceLeg,
                                            receivedBps: sequenceReceivedBps ?? receivedBps(source, leg.quote.provider)).calls
            })
        }
    }

    func network(chain: Chain, owner: EVMAddress, localNextNonce: UInt64?, gasEstimate: UInt64, l1DataFee: BigUInt?,
                 destinationHasCode: Bool) async throws -> EVMNetworkState {
        EVMTradeFixtures.network(localNextNonce: localNextNonce, gas: gasEstimate, l1: l1DataFee)
    }

    func l1DataFee(chain: Chain, calldataSize: Int) async throws -> BigUInt? { EVMTradeFixtures.l1Fee }

    func setTokenBalance(_ balance: BigUInt) { tokenBalance = balance }

    /// Os tokens cuja transferencia comum perde valor (a sonda da taxa na transferencia); os outros, sem resposta.
    var taxedTokens: [EVMAddress: Bool] = [:]
    private(set) var transferProbes: [EVMAddress] = []
    func setTaxed(_ token: EVMAddress, _ loses: Bool?) { taxedTokens[token] = loses }

    /// Os tokens cuja sonda falha com erro de rede (15/12/2026).
    var failingProbes: Set<EVMAddress> = []
    func failProbe(_ token: EVMAddress) { failingProbes.insert(token) }
    func clearFailingProbes() { failingProbes = [] }

    func transferLosesAmount(chain: Chain, token: EVMAddress) async throws -> Bool? {
        transferProbes.append(token)
        if failingProbes.contains(token) { throw TradeStateError.simulationUnavailable }
        return taxedTokens[token]
    }

    /// Os tokens sem par v2 (a sonda nunca mede, `TransferFeeProbe.Answer.noPair`, 15/12/2026).
    var noPairTokens: Set<EVMAddress> = []
    func setNoPair(_ token: EVMAddress) { noPairTokens.insert(token) }

    func transferProbe(chain: Chain, token: EVMAddress) async throws -> TransferFeeProbe.Answer {
        if noPairTokens.contains(token) {
            transferProbes.append(token)
            return .noPair
        }
        return TransferFeeProbe.Answer(try await transferLosesAmount(chain: chain, token: token))
    }

    /// O `filledAmount` de cada UID na cadeia; sem entrada, zero.
    var filled: [String: BigUInt] = [:]
    func setFilled(_ uid: String, _ amount: BigUInt) { filled[uid] = amount }

    /// A leitura de sempre do `filledAmount` falha assim (a rede sem resposta); nil: responde.
    var filledReadFailure: (any Error)?
    func failFilledRead(_ error: (any Error)?) { filledReadFailure = error }

    func cowFilledAmount(chain: Chain, uid: [UInt8]) async throws -> BigUInt {
        if let filledReadFailure { throw filledReadFailure }
        return filled["0x" + Hex.encode(uid)] ?? 0
    }

    // As leituras da prova do cancelamento da CoW e do refazer (pentest final de 07/12/2026).

    /// As duas fontes discordam no `filledAmount` (a leitura estrita falha).
    var filledDisagrees = false
    func setFilledDisagrees(_ value: Bool) { filledDisagrees = value }

    /// As proximas leituras estritas que falham (um operador um bloco atras), uma por chamada (A4).
    var filledFailuresLeft = 0
    private(set) var strictFilledReads = 0
    func failFilled(times: Int) { filledFailuresLeft = times }

    func cowFilledAmountStrict(chain: Chain, uid: [UInt8]) async throws -> BigUInt {
        strictFilledReads += 1
        if filledFailuresLeft > 0 {
            filledFailuresLeft -= 1
            throw TradeStateError.sourcesDisagree("filledAmount")
        }
        if filledDisagrees { throw TradeStateError.sourcesDisagree("filledAmount") }
        return filled["0x" + Hex.encode(uid)] ?? 0
    }

    /// A base que o plano do cancelamento da CoW grava (nil: a leitura falha).
    var cowBase: CoWCancelBase? = CoWCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32), filled: 0)
    private(set) var cowBaseReads = 0
    func setCoWBase(_ base: CoWCancelBase?) { cowBase = base }

    func cowCancelBase(chain: Chain, uid: [UInt8]) async throws -> CoWCancelBase {
        cowBaseReads += 1
        guard let cowBase else { throw TradeStateError.badResponse("base") }
        return cowBase
    }

    /// A prova do cancelamento da CoW por transacao (nil: sem prova, erro, como fontes discordando).
    private var cowOutcomes: [String: OneInchCancelOutcome] = [:]
    private(set) var cowOutcomeReads = 0
    func setCoWOutcome(_ transaction: String, _ outcome: OneInchCancelOutcome?) { cowOutcomes[transaction] = outcome }

    func cowCancelOutcome(chain: Chain, owner: EVMAddress, uid: [UInt8], transaction: String, base: CoWCancelBase) async throws -> OneInchCancelOutcome {
        cowOutcomeReads += 1
        guard let outcome = cowOutcomes[transaction] else { throw TradeStateError.badResponse("execucoes discordam") }
        return outcome
    }

    /// F3/F6 (16/12/2026): a prova pela politica de antes (o bloco definitivo). Sem uma propria, a mesma da prova de sempre.
    private var cowFinalOutcomes: [String: OneInchCancelOutcome] = [:]
    private(set) var cowFinalReads = 0
    func setCoWFinalOutcome(_ transaction: String, _ outcome: OneInchCancelOutcome?) { cowFinalOutcomes[transaction] = outcome }

    func cowCancelOutcome(chain: Chain, owner: EVMAddress, uid: [UInt8], transaction: String, base: CoWCancelBase,
                          final: Bool) async throws -> OneInchCancelOutcome {
        guard final else { return try await cowCancelOutcome(chain: chain, owner: owner, uid: uid, transaction: transaction, base: base) }
        cowFinalReads += 1
        if let outcome = cowFinalOutcomes[transaction] { return outcome }
        return try await cowCancelOutcome(chain: chain, owner: owner, uid: uid, transaction: transaction, base: base)
    }

    /// A prova do cancelamento fora da cadeia (14/12/2026): o `filledAmount` no bloco definitivo, com o tempo dele. nil: a
    /// leitura falha (fontes discordando, sem resposta). O tempo abaixo de `notBefore` devolve nil (o bloco ainda e anterior).
    var finalFill: CoWFinalFill? = CoWFinalFill(filled: 0, block: 900, timestamp: UInt64.max / 2)
    private(set) var finalFillReads: [UInt64] = []
    func setFinalFill(_ fill: CoWFinalFill?) { finalFill = fill }

    func cowFilledAmountFinal(chain: Chain, uid: [UInt8], notBefore: UInt64) async throws -> CoWFinalFill? {
        finalFillReads.append(notBefore)
        guard let finalFill else { throw TradeStateError.sourcesDisagree("bloco definitivo") }
        return finalFill.timestamp >= notBefore ? finalFill : nil
    }

    /// O ultimo bloco (nil: a leitura falha). Cada leitura anda 10 blocos, como a rede.
    var blockNumber: UInt64? = 1_000_000
    func setBlockNumber(_ number: UInt64?) { blockNumber = number }

    func latestBlockNumber(chain: Chain) async throws -> UInt64 {
        guard let now = blockNumber else { throw TradeStateError.badResponse("eth_blockNumber") }
        blockNumber = now + 10
        return now
    }

    /// O tempo do ultimo bloco; sem valor, o do relogio.
    var blockTime: UInt64?
    func setBlockTime(_ seconds: UInt64) { blockTime = seconds }

    /// A leitura do tempo do ultimo bloco falha (correcao E de 14/12/2026: sem a hora da rede, nada vira hora do aceite).
    var blockTimeFails = false
    func setBlockTimeFails(_ value: Bool) { blockTimeFails = value }

    func latestBlockTimestamp(chain: Chain) async throws -> UInt64 {
        if blockTimeFails { throw TradeStateError.badResponse("eth_getBlockByNumber") }
        return blockTime ?? UInt64(Date().timeIntervalSince1970)
    }

    func token(chain: Chain, token: EVMAddress, owner: EVMAddress, spender: EVMAddress) async throws -> EVMTokenState {
        EVMTokenState(contractHasCode: true, balance: tokenBalance, allowance: allowance)
    }

    func read(for quote: ValidatedTradeQuote, localNextNonce: UInt64?) async throws -> TradeChainState {
        reads.append((quote.provider, localNextNonce))
        let simulations = ["publicnode", "drpc"].map {
            EVMTradeFixtures.simulation(quote, allowance: allowance, source: $0,
                                        success: $0 != failingSimulationSource && !failingSimulationProviders.contains(quote.provider),
                                        receivedBps: receivedBps($0, quote.provider))
        }
        return TradeChainState(
            network: EVMTradeFixtures.network(localNextNonce: localNextNonce),
            sellToken: EVMTokenState(contractHasCode: true, balance: tokenBalance, allowance: allowance),
            routerHasCode: true, routerPin: changedPinProviders.contains(quote.provider) ? EVMTradeFixtures.pool : quote.router.pin.expected,
            simulations: simulations, approveL1DataFee: EVMTradeFixtures.l1Fee, swapL1DataFee: EVMTradeFixtures.l1Fee
        )
    }

    // O pin do router (pentest final de 07/12/2026): o provedor trocou a faceta ou a implementacao depois desta versao.

    /// Os provedores cujo router aponta, na cadeia, para codigo diferente do fixado.
    var changedPinProviders: Set<TradeProvider> = []
    /// `false`: a leitura do pin na cotacao falha (o no fora do ar), e so o plano ve a troca do contrato.
    var pinReadableAtQuote = true
    private(set) var quotePinChecks = 0
    func setChangedPins(_ providers: Set<TradeProvider>, readableAtQuote: Bool = true) {
        changedPinProviders = providers
        pinReadableAtQuote = readableAtQuote
    }

    private(set) var cancellationReads: [[UInt8]] = []

    func readCancellation(chain: Chain, owner: EVMAddress, uid: [UInt8], localNextNonce: UInt64?) async throws -> EVMNetworkState {
        cancellationReads.append(uid)
        return EVMTradeFixtures.network(localNextNonce: localNextNonce, gas: 36_000, l1: EVMTradeFixtures.l1Fee)
    }

    func readCoW(intent: CoWLimitOrderIntent, openOrdersSellTotal: BigUInt, localNextNonce: UInt64?) async throws -> CoWChainState {
        CoWChainState(
            network: EVMTradeFixtures.network(localNextNonce: localNextNonce, gas: 60_000, l1: EVMTradeFixtures.l1Fee),
            sellToken: EVMTokenState(contractHasCode: true, balance: tokenBalance, allowance: allowance),
            wrapGasEstimate: intent.sell.isNative ? 30_000 : nil, wrapL1DataFee: intent.sell.isNative ? EVMTradeFixtures.l1Fee : nil,
            openOrdersSellTotal: openOrdersSellTotal
        )
    }
}

/// A CoW sem rede. O envio e o cancelamento passam pelas conferencias reais do
/// `CoWClient` (assinatura recuperando o dono sobre o digesto local) antes de responder.
actor FakeCoW: EVMCoWService {
    var openTotal: BigUInt
    var open: [CoWOrderStatus] = []
    private(set) var registered: [CoWAppData] = []
    private(set) var submitted: [[UInt8]] = []
    private(set) var cancelled: [(uids: [[UInt8]], owner: EVMAddress)] = []

    /// A cotacao da CoW por valor vendido. Sem entrada, a CoW nao cota (o padrao: os
    /// testes da troca pelos agregadores nao a veem).
    var quotes: [BigUInt: BigUInt] = [:]
    private(set) var quoted: [BigUInt] = []
    var statuses: [[UInt8]: CoWOrderStatus] = [:]
    /// A CoW recusa o envio da ordem com este `errorType`.
    private(set) var submitRejection: String?
    /// O envio da ordem falha assim (sem resposta, erro do servidor).
    private(set) var submitFailure: (any Error)?

    init(openTotal: BigUInt = 0, quotes: [BigUInt: BigUInt] = [:]) {
        self.openTotal = openTotal
        self.quotes = quotes
    }

    func quote(sellToken: EVMAddress, buyToken: EVMAddress, sellAmount: BigUInt, owner: EVMAddress, chain: Chain,
               appData: CoWAppData) async throws -> CoWQuote {
        quoted.append(sellAmount)
        guard let bought = quotes[sellAmount] else { throw CoWClientError.badResponse("cotação") }
        return CoWQuote(sellAmount: sellAmount, buyAmount: bought, feeAmount: 1_881, protocolFeeBps: 2, verified: true)
    }

    func setStatus(_ status: CoWOrderStatus) { statuses[status.uid] = status }

    /// O que a CoW diz do par (`pairSupport`); o padrao: sem resposta, como o cliente gravado.
    var pairAnswer: CoWPairSupport = .unknown
    private(set) var pairQuestions: [(sell: EVMAddress, buy: EVMAddress, amount: BigUInt, from: EVMAddress)] = []
    func setPairAnswer(_ answer: CoWPairSupport) { pairAnswer = answer }

    /// O que o livro responde a "tem esta ordem?", uma resposta por consulta (a ultima repete); vazio: sem resposta.
    var absentAnswers: [Bool?] = []
    private(set) var absentQuestions = 0
    func setAbsent(_ answers: [Bool?]) { absentAnswers = answers }

    func orderAbsent(uid: [UInt8], chain: Chain) async -> Bool? {
        absentQuestions += 1
        guard !absentAnswers.isEmpty else { return nil }
        return absentAnswers.count > 1 ? absentAnswers.removeFirst() : absentAnswers[0]
    }

    func pairSupport(sellToken: EVMAddress, buyToken: EVMAddress, sellAmount: BigUInt, from: EVMAddress, chain: Chain) async -> CoWPairSupport {
        pairQuestions.append((sellToken, buyToken, sellAmount, from))
        return pairAnswer
    }

    /// Quantas vezes o motor pediu uma ordem pelo UID.
    private(set) var orderQuestions = 0
    /// Auditoria 5 (17/12/2026): the next answers of `GET /orders/{uid}`, one per read (the last repeats): nil, the stored
    /// status (`statuses`); an error, thrown (404 is `HTTPClient.Failure.status(404)`). Empty: the stored status.
    /// With answers set, the read also checks like the real client (the UID, and the signed terms with `expected`); the older
    /// tests keep the plain stored status.
    private var lookupAnswers: [(any Error)?] = []
    private var checksLikeClient = false
    func setLookups(_ answers: [(any Error)?]) {
        lookupAnswers = answers
        checksLikeClient = true
    }
    func order(uid: [UInt8], chain: Chain, expected: CoWOrder?) async throws -> CoWOrderStatus {
        orderQuestions += 1
        if !lookupAnswers.isEmpty, let failure = lookupAnswers.count > 1 ? lookupAnswers.removeFirst() : lookupAnswers[0] { throw failure }
        guard let status = statuses[uid] else { throw CoWClientError.badResponse("ordem") }
        if checksLikeClient {
            guard status.uid == uid else { throw CoWClientError.uidMismatch }
            if let expected, !status.matches(expected) { throw CoWClientError.orderMismatch }
        }
        return status
    }

    func registerAppData(_ appData: CoWAppData, chain: Chain) async throws {
        registered.append(appData)
    }

    func rejectSubmit(_ type: String?) { submitRejection = type }
    func failSubmit(_ error: (any Error)?) { submitFailure = error }

    /// As proximas respostas do envio, uma por tentativa, antes da de sempre: recusas com estes `errorType` (a CoW atrasada
    /// em relacao a rede, `submitRetryingLag`).
    private var queuedRejections: [String] = []
    func rejectNext(_ types: [String]) { queuedRejections = types }
    /// Quantas vezes a ordem foi enviada (cada tentativa, aceita ou recusada).
    private(set) var submitAttempts = 0

    func submit(_ plan: CoWLimitOrderPlan, signature: SignedTransaction) async throws -> [UInt8] {
        _ = try CoWClient.submissionBody(plan, signature: signature)
        submitAttempts += 1
        if !queuedRejections.isEmpty { throw CoWClientError.rejected(queuedRejections.removeFirst()) }
        if let submitRejection { throw CoWClientError.rejected(submitRejection) }
        if let submitFailure { throw submitFailure }
        submitted.append(plan.uid)
        return answeredUID ?? plan.uid
    }

    /// O UID que a CoW responde no envio; sem valor, o da ordem.
    private(set) var answeredUID: [UInt8]?
    func answerUID(_ uid: [UInt8]?) { answeredUID = uid }

    /// A lista da CoW falha assim (sem resposta da API).
    private(set) var openTotalFailure: (any Error)?
    func failOpenTotal(_ error: (any Error)?) { openTotalFailure = error }

    func openSellTotal(owner: EVMAddress, sellToken: EVMAddress, chain: Chain) async throws -> BigUInt {
        if let openTotalFailure { throw openTotalFailure }
        return openTotal
    }

    func setOpen(_ orders: [CoWOrderStatus]) { open = orders }
    func setStatuses(_ value: [[UInt8]: CoWOrderStatus]) { statuses = value }
    func setOpenTotal(_ total: BigUInt) { openTotal = total }

    func openOrders(owner: EVMAddress, chain: Chain) async throws -> [CoWOrderStatus] { open.filter { $0.owner == owner } }

    func cancel(uids: [[UInt8]], chain: Chain, owner: EVMAddress, signature: SignedTransaction) async throws {
        let typed = try CoWPlanner.cancellationTypedData(chain: chain, uids: uids)
        try CoWClient.checkSignature(signature, digest: try typed.signingDigest(), owner: owner)
        cancelled.append((uids, owner))
    }
}

/// A rede do `MarketService` nos testes da idade do preco: o CoinGecko responde o texto
/// guardado ou cai (500), e o CoinPaprika esta sempre fora. O relogio anda pelo teste.
final class FakeMarketNetwork: ReaderTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var gecko: Data?
    private var clock = Date(timeIntervalSince1970: 1_791_133_200)

    var now: Date { lock.withLock { clock } }
    func advance(_ seconds: TimeInterval) { lock.withLock { clock = clock.addingTimeInterval(seconds) } }
    /// `nil`: o CoinGecko fora do ar.
    func answer(_ json: String?) { lock.withLock { gecko = json.map { Data($0.utf8) } } }

    func send(_ request: ReaderRequest) async throws -> Data {
        let data = lock.withLock { request.url.host == "api.coingecko.com" ? gecko : nil }
        guard let data else { throw HTTPClient.Failure.status(500) }
        return data
    }
}

struct FakeOracle: EVMPriceOracle {
    let prices: [String: String]?
    /// Demora da resposta, para o caso da rede lenta entre o inicio do plano e a recotacao.
    var delay: Duration = .zero

    func usdPrices(_ ids: [String]) async throws -> [String: String] {
        if delay > .zero { try await Task.sleep(for: delay) }
        guard let prices else { throw HTTPClient.Failure.offline }
        return prices
    }
}

enum EVMTradeHarness {
    /// A Base sem rede: chainId, transmissao que devolve o hash dos bytes recebidos e o
    /// recibo gravado (status 1) para acompanhar a autorizacao da ordem limite.
    static func baseTransport(receiptStatus: String = "0x1") throws -> EVMFixtureTransport {
        let chainID = try EVMFixtures.data("eth_chainId-base")
        let head = try EVMFixtures.data("eth_blockNumber-ethereum")
        let receipt = String(decoding: try EVMFixtures.data("eth_getTransactionReceipt-binance8"), as: UTF8.self)
            .replacingOccurrences(of: "\"status\":\"0x1\"", with: "\"status\":\"\(receiptStatus)\"")
        return EVMFixtureTransport([{ call in
            switch call.method {
            case "eth_chainId": return chainID
            case "eth_blockNumber": return head
            case "eth_getTransactionReceipt": return Data(receipt.utf8)
            case "eth_sendRawTransaction":
                guard let raw = call.params.first as? String, let bytes = Hex.decode(raw) else { return nil }
                return EVMFixtures.result("\"\(Hex.encode(Hash.keccak256(bytes), prefix: true))\"")
            default: return nil
            }
        }])
    }

    static func sources(_ counter: EVMCallCounter, proposals: [TradeProposal]? = nil) throws -> [any TradeQuoteSource] {
        try (proposals ?? EVMTradeFixtures.proposals()).map {
            RecordedQuoteSource(provider: $0.provider, proposal: $0, amountIn: EVMTradeFixtures.amount, counter: counter)
        }
    }

    /// The recorded sources answer at once: the round deadlines (1,5 s soft, 4 s hard, 10 s requote) only end a round that a
    /// test leaves hanging. A real 4 s deadline made a loaded machine drop recorded answers as timeouts (17/12/2026, the cold
    /// and hot rounds choosing different legs).
    static let recordedDeadline: @Sendable (Duration) async -> Void = { _ in try? await Task.sleep(for: .seconds(120)) }

    /// `oracle`: um oraculo de verdade no lugar do `FakeOracle` (o `MarketPriceOracle` sobre
    /// um `MarketService` sem rede, para a idade do preco).
    static func engine(
        chain: Chain = .base, state: FakeTradeChain = FakeTradeChain(), cow: FakeCoW = FakeCoW(), prices: [String: String]? = nil,
        oracleDelay: Duration = .zero, oracle: (any EVMPriceOracle)? = nil, sources: [any TradeQuoteSource], transport: EVMFixtureTransport,
        quoteAddress: @escaping @Sendable (EVMAddress) -> EVMAddress = { $0 },
        // Tres: o "confirmado" da autorizacao pede tres operadores atras do recibo (15/11/2026).
        providers: [ProviderPool.Provider] = testProviders("a", "b", "c"),
        // As respostas gravadas esperam a CoW na mesma rodada; o app a pede em segundo plano (`CoWCandidateCache`).
        cowInQuote: CoWInQuote = .await,
        // A hora do motor e do agregador. Os testes que conferem a validade da cotacao dao uma hora parada.
        clock: @escaping @Sendable () -> Date = { Date() }
    ) -> EVMTradeEngine {
        let reader = EVMReader(transport: transport, rpc: [chain.id: providers], history: [:],
                               privateRelays: testProviders("relay1", "relay2"))
        var services = EVMTradeServices(
            aggregator: TradeAggregator(sources: sources, clock: clock, deadlineSleep: Self.recordedDeadline), chainState: state, reader: reader, cow: cow,
            prices: oracle ?? FakeOracle(prices: prices, delay: oracleDelay),
            pendingOrders: EVMPendingLimitOrders(), confirmation: EVMConfirmationPolicy(interval: .milliseconds(1), attempts: 3),
            // As respostas gravadas foram montadas para o dono: a cotacao usa o proprio dono.
            quoteAddress: quoteAddress
        )
        services.cowInQuote = cowInQuote
        services.now = clock
        // A nova tentativa da CoW atrasada (`submitRetryingLag`) sem esperar de verdade.
        services.pause = { _ in }
        return EVMTradeEngine(chain: chain, services: services)!
    }
}

extension FakeTradeChain: EVMRouterPinReading {
    func quotePinMatches(chain: Chain, router: EVMAddress, query: TradePinQuery, expected: EVMAddress) async throws -> Bool {
        quotePinChecks += 1
        guard pinReadableAtQuote else { throw TradeStateError.notEnoughSources("pin") }
        return !changedPinProviders.contains { TradeAllowlist.router(for: $0, on: chain)?.address == router }
    }
}
