import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

// Os servicos de rede que o motor de troca usa, cada um atras de um protocolo com as
// mesmas assinaturas do tipo real de EscaliburNetwork. Em producao sao os tipos reais;
// nos testes, respostas gravadas. Nenhum deles ve chave, assina ou decide seguranca: o
// que eles devolvem passa pela validacao de EscaliburChains antes de virar plano.

/// O estado da cadeia que a troca e a ordem limite leem (`TradeStateReader`): nonce de
/// duas fontes, baseFee, saldos e allowance (o menor de duas), codigo e pin do router, e
/// a simulacao `eth_simulateV1` em duas fontes.
protocol EVMTradeChainReading: Sendable {
    func network(chain: Chain, owner: EVMAddress, localNextNonce: UInt64?, gasEstimate: UInt64, l1DataFee: BigUInt?,
                 destinationHasCode: Bool) async throws -> EVMNetworkState
    func l1DataFee(chain: Chain, calldataSize: Int) async throws -> BigUInt?
    func token(chain: Chain, token: EVMAddress, owner: EVMAddress, spender: EVMAddress) async throws -> EVMTokenState
    func read(for quote: ValidatedTradeQuote, localNextNonce: UInt64?) async throws -> TradeChainState
    /// As pernas da divisao simuladas em sequencia, num bloco so, em duas fontes.
    func simulateSequence(_ legs: [TradeSimulationLeg]) async throws -> [TradeSimulation]
    func readCoW(intent: CoWLimitOrderIntent, openOrdersSellTotal: BigUInt, localNextNonce: UInt64?) async throws -> CoWChainState
    func readCancellation(chain: Chain, owner: EVMAddress, uid: [UInt8], localNextNonce: UInt64?) async throws -> EVMNetworkState
    /// Quanto da ordem da CoW a cadeia ja liquidou (o maximo depois do cancelamento), o menor de duas fontes.
    func cowFilledAmount(chain: Chain, uid: [UInt8]) async throws -> BigUInt
    /// O tempo do ultimo bloco, o menor de duas fontes.
    func latestBlockTimestamp(chain: Chain) async throws -> UInt64
}

extension TradeStateReader: EVMTradeChainReading {}

/// A API da CoW (`CoWClient`): cotacao da troca imediata, registro do appData, envio da
/// ordem assinada (com o UID conferido), andamento de uma ordem, soma das ordens abertas
/// e cancelamento fora da cadeia.
protocol EVMCoWService: Sendable {
    func quote(sellToken: EVMAddress, buyToken: EVMAddress, sellAmount: BigUInt, owner: EVMAddress, chain: Chain,
               appData: CoWAppData) async throws -> CoWQuote
    func order(uid: [UInt8], chain: Chain, expected: CoWOrder?) async throws -> CoWOrderStatus
    func registerAppData(_ appData: CoWAppData, chain: Chain) async throws
    func submit(_ plan: CoWLimitOrderPlan, signature: SignedTransaction) async throws -> [UInt8]
    func openSellTotal(owner: EVMAddress, sellToken: EVMAddress, chain: Chain) async throws -> BigUInt
    func openOrders(owner: EVMAddress, chain: Chain) async throws -> [CoWOrderStatus]
    func cancel(uids: [[UInt8]], chain: Chain, owner: EVMAddress, signature: SignedTransaction) async throws
}

extension CoWClient: EVMCoWService {}

/// O livro da 1inch pelo relay (`OneInchClient`): envio da ordem assinada e as ordens do dono,
/// cada uma refeita e conferida no aparelho.
protocol EVMOneInchService: Sendable {
    func submit(_ plan: OneInchLimitOrderPlan, signature: SignedTransaction, owner: EVMAddress) async throws
    func openOrders(owner: EVMAddress, chain: Chain) async throws -> OneInchOrderList
    func orders(owner: EVMAddress, chain: Chain, statuses: String) async throws -> OneInchOrderList
    func order(hash: [UInt8], owner: EVMAddress, chain: Chain) async throws -> OneInchListedOrder?
}

extension OneInchClient: EVMOneInchService {}

/// O que o lado da 1inch le da rede (`TradeStateReader`).
protocol EVMOneInchChainReading: Sendable {
    func readOneInch(intent: CoWLimitOrderIntent, openSellTotal: BigUInt, localNextNonce: UInt64?) async throws -> OneInchChainState
    func readOneInchCancellation(chain: Chain, owner: EVMAddress, call: [UInt8], localNextNonce: UInt64?) async throws -> EVMNetworkState
    func oneInchSlotWord(chain: Chain, owner: EVMAddress, slot: UInt64) async throws -> BigUInt
    func tokenBalanceCeiling(chain: Chain, token: EVMAddress, owner: EVMAddress) async throws -> BigUInt
}

extension TradeStateReader: EVMOneInchChainReading {}

/// As ordens da 1inch e as duplas entre o plano e o envio, como o registro da CoW.
actor EVMPendingOneInchOrders {
    static let shared = EVMPendingOneInchOrders()

    struct Entry {
        /// Nas duas: o plano da CoW e o da 1inch. So na 1inch: so o da 1inch.
        let cow: CoWLimitOrderPlan?
        let oneInch: OneInchLimitOrderPlan
        let storedAt: Date
        var prerequisitesSent = false
        var prerequisitesDone = false
        var cowSent = false
        var cowDone = false
        /// A ordem assinada ja saiu (ou pode ter saido) para a 1inch: fica ate o prazo dela, para o "Enviar de novo" mandar a
        /// mesma ordem e o cancelamento na cadeia nao depender de a 1inch lista-la.
        var oneInchSent = false

        func alive(_ now: Date) -> Bool {
            let validTo = TimeInterval(OneInchProtocol.expiration(ofTraits: oneInch.order.makerTraits))
            if prerequisitesSent || oneInchSent { return now.timeIntervalSince1970 < validTo }
            return now.timeIntervalSince(storedAt) < EVMPendingLimitOrders.lifetime
        }
    }

    private var plans: [UUID: Entry] = [:]

    func store(id: UUID, cow: CoWLimitOrderPlan?, oneInch: OneInchLimitOrderPlan, now: Date = .now) {
        plans = plans.filter { $0.value.alive(now) }
        plans[id] = Entry(cow: cow, oneInch: oneInch, storedAt: now)
    }

    func entry(_ id: UUID, now: Date = .now) -> Entry? {
        guard let entry = plans[id], entry.alive(now) else { return nil }
        return entry
    }

    func update(_ id: UUID, _ change: (inout Entry) -> Void) {
        if var entry = plans[id] { change(&entry); plans[id] = entry }
    }

    func finish(_ id: UUID) { plans[id] = nil }

    /// A ordem da 1inch assinada aqui com este hash e este dono, que ja saiu (ou pode ter saido) sem resposta certa: o
    /// cancelamento na cadeia a monta daqui quando a 1inch nao a lista.
    func sentOrder(hash: [UInt8], maker: EVMAddress, now: Date = .now) -> OneInchLimitOrderPlan? {
        plans.values.first { $0.oneInchSent && $0.alive(now) && $0.oneInch.orderHash == hash && $0.oneInch.order.maker == maker }?.oneInch
    }
}

/// A lista da 1inch de cada dono por rede (`statuses` 1,2,3, a das ordens abertas), guardada por 5 minutos: a lista de
/// ordens rele a cada 6 segundos, e a 1inch nao recebe o endereco a cada leitura. A chave e uma so para todos os usuarios, e
/// o plano gratis da 1inch da 60 pedidos por minuto e 100 mil por mes para a conta inteira; acima disso ela responde 429
/// (pentest de 29/11/2026). O que a rede diz de cada ordem guardada (a faixa do invalidador, o filledAmount da CoW, o saldo)
/// continua lido a cada leitura: uma execucao ou um cancelamento aparece na leitura seguinte, sem perguntar a 1inch. A 1inch
/// fora do ar ou com o 429: vale a ultima lista guardada, mesmo vencida, e a 1inch nao e chamada de novo para esse dono nessa
/// rede por 60 s, o dobro a cada falha seguida, ate 5 minutos (sem lista guardada, a mesma falha volta sem chamar). Duas
/// leituras ao mesmo tempo da mesma chave fazem uma chamada so. A descoberta da fria (`hasOneInchOrders`) passa por aqui
/// tambem. Sai (a lista e a espera) quando este motor envia ou cancela uma ordem da 1inch desse dono nessa rede. O plano
/// pergunta de novo, sem o cache.
actor OneInchOrdersCache {
    static let lifetime: TimeInterval = 5 * 60
    static let firstBackoff: TimeInterval = 60
    static let maximumBackoff: TimeInterval = 5 * 60

    private struct Failure {
        let error: any Error
        let until: Date
        let streak: Int
    }

    private let clock: @Sendable () -> Date
    private var entries: [String: (list: OneInchOrderList, at: Date)] = [:]
    /// A ultima falha de cada chave: ate `until`, nenhuma chamada a 1inch.
    private var failures: [String: Failure] = [:]
    /// A chamada em voo de cada chave: quem chega no meio espera a mesma resposta.
    private var inFlight: [String: (token: UUID, generation: Int, task: Task<OneInchOrderList, any Error>)] = [:]
    /// Muda a cada `invalidate`: uma leitura que comecou antes nao grava a lista velha por cima.
    private var generations: [String: Int] = [:]

    init(clock: @escaping @Sendable () -> Date = { Date() }) {
        self.clock = clock
    }

    static func key(_ owner: EVMAddress, _ chain: Chain) -> String { "\(chain.id)|\(Hex.encode(owner.bytes))" }

    /// A espera depois de `streak` falhas seguidas: 60 s, 120 s, 240 s, e dali em diante 5 minutos.
    static func backoff(streak: Int) -> TimeInterval {
        var wait = firstBackoff
        for _ in 1..<max(streak, 1) where wait < maximumBackoff { wait *= 2 }
        return min(wait, maximumBackoff)
    }

    func list(owner: EVMAddress, chain: Chain, read: @escaping @Sendable () async throws -> OneInchOrderList) async throws -> OneInchOrderList {
        let key = Self.key(owner, chain)
        let now = clock()
        if let entry = entries[key], now.timeIntervalSince(entry.at) < Self.lifetime { return entry.list }
        if let failure = failures[key], now < failure.until {
            // Na espera depois de uma falha: a ultima lista, mesmo vencida, ou a mesma falha, sem chamar a 1inch.
            if let stale = entries[key] { return stale.list }
            throw failure.error
        }
        let generation = generations[key, default: 0]
        if let running = inFlight[key], running.generation == generation { return try await running.task.value }
        let token = UUID()
        let task = Task { try await self.fetch(key: key, token: token, generation: generation, read: read) }
        inFlight[key] = (token, generation, task)
        return try await task.value
    }

    /// A chamada de fato, uma por chave de cada vez: grava a lista ou a falha (so se nada invalidou no meio).
    private func fetch(key: String, token: UUID, generation: Int,
                       read: @Sendable () async throws -> OneInchOrderList) async throws -> OneInchOrderList {
        defer { if inFlight[key]?.token == token { inFlight[key] = nil } }
        let list: OneInchOrderList
        do {
            list = try await read()
        } catch {
            guard generations[key, default: 0] == generation else { throw error }
            // Sem resposta, ou o limite da conta (429): a espera cresce, e vale a ultima lista guardada.
            let streak = (failures[key]?.streak ?? 0) + 1
            if failures.count > 64 { failures.removeAll() }
            failures[key] = Failure(error: error, until: clock().addingTimeInterval(Self.backoff(streak: streak)), streak: streak)
            if let stale = entries[key] { return stale.list }
            throw error
        }
        guard generations[key, default: 0] == generation else { return list }
        failures[key] = nil
        if entries.count > 64 { entries.removeAll() }
        entries[key] = (list, clock())
        return list
    }

    func invalidate(owner: EVMAddress, chain: Chain) {
        let key = Self.key(owner, chain)
        entries[key] = nil
        failures[key] = nil
        inFlight[key] = nil
        generations[key, default: 0] += 1
    }
}

/// Precos em dolar, como texto decimal, por id do CoinGecko. Servem para comparar
/// provedores (gas convertido para o token comprado) e para a checagem de sanidade contra
/// o oraculo. Nunca entram no minimo garantido, que e decodificado da calldata. O mesmo
/// oraculo das outras redes (Support/MarketReference.swift).
typealias EVMPriceOracle = TradePriceOracle
typealias EVMMarketPriceOracle = MarketPriceOracle

/// Quanto esperar pela confirmacao da autorizacao antes de enviar a ordem limite a CoW
/// (a CoW recusa ordem sem allowance).
struct EVMConfirmationPolicy: Sendable {
    let interval: Duration
    let attempts: Int

    /// Ate cerca de cinco minutos, perguntando a cada 1,5 segundo: nas redes de bloco
    /// rapido a autorizacao confirma em poucos segundos, e a ordem nao deve esperar mais.
    static let standard = EVMConfirmationPolicy(interval: .milliseconds(1_500), attempts: 200)
}

/// As ordens limite planejadas e ainda nao enviadas, pelo id do `SigningPlan`.
///
/// O contrato do motor devolve so o `SigningPlan`, e o envio a CoW precisa da ordem, do
/// UID e do appData que o planejador calculou junto. Guarda so dado publico, na memoria,
/// e cada entrada sai quando a CoW responde com certeza, ou vence: em 10 minutos se a ordem
/// ainda nao foi a CoW, no validTo dela se ja foi (terceira passada da auditoria de 03/11/2026).
actor EVMPendingLimitOrders {
    static let shared = EVMPendingLimitOrders()
    static let lifetime: TimeInterval = 10 * 60

    struct Entry {
        let plan: CoWLimitOrderPlan
        let storedAt: Date
        /// A autorizacao e o embrulho ja foram transmitidos uma vez: o reenvio confere o recibo antes.
        var prerequisitesSent = false
        /// A autorizacao e o embrulho ja confirmaram: o reenvio nao os manda de novo.
        var prerequisitesDone = false
        /// O appData ja esta registrado: o reenvio nao o registra de novo.
        var appDataDone = false
        /// A ordem assinada ja saiu para a CoW (ou pode ter saido): toda saida dali em diante leva a ordem,
        /// para o dono cancelar na cadeia.
        var orderSent = false

        func alive(_ now: Date) -> Bool {
            if orderSent, let validTo = CoWProtocol.validTo(ofUID: plan.uid) { return now.timeIntervalSince1970 < TimeInterval(validTo) }
            return now.timeIntervalSince(storedAt) < EVMPendingLimitOrders.lifetime
        }
    }

    private var plans: [UUID: Entry] = [:]

    func store(_ plan: CoWLimitOrderPlan, now: Date = .now) {
        plans = plans.filter { $0.value.alive(now) }
        plans[plan.signingPlan.id] = Entry(plan: plan, storedAt: now)
    }

    /// A ordem do plano, que fica no registro ate a CoW responder com certeza: o "Enviar de novo" de um
    /// envio incerto manda a mesma ordem assinada outra vez, e a CoW reconhece o UID (segunda passada da
    /// auditoria de 03/11/2026; antes ela saia no primeiro envio, e o reenvio dizia que a ordem venceu).
    /// `prerequisitesDone`: a autorizacao e o embrulho ja confirmaram, e o reenvio nao os manda de novo.
    func entry(_ id: UUID, now: Date = .now) -> Entry? {
        guard let entry = plans[id], entry.alive(now) else { return nil }
        return entry
    }

    func markPrerequisitesDone(_ id: UUID) {
        plans[id]?.prerequisitesDone = true
    }

    func markPrerequisitesSent(_ id: UUID) {
        plans[id]?.prerequisitesSent = true
    }

    func markAppDataDone(_ id: UUID) {
        plans[id]?.appDataDone = true
    }

    func markOrderSent(_ id: UUID) {
        plans[id]?.orderSent = true
    }

    /// A CoW respondeu com certeza (criou ou recusou): a ordem sai do registro.
    func finish(_ id: UUID) {
        plans[id] = nil
    }
}

/// Tudo o que o motor de troca usa da rede, junto. `live` e compartilhado pelo app
/// inteiro: o agregador guarda o circuit breaker e o cache de 10 s, e os leitores guardam
/// o `eth_chainId` ja conferido de cada provedor.
struct EVMTradeServices: Sendable {
    let aggregator: TradeAggregator
    let chainState: any EVMTradeChainReading
    let reader: EVMReader
    let cow: any EVMCoWService
    let prices: any EVMPriceOracle
    let pendingOrders: EVMPendingLimitOrders
    let confirmation: EVMConfirmationPolicy
    /// O endereco que vai aos agregadores na cotacao, a partir do dono: sorteado a cada rodada
    /// (`EVMTradeContext.quoteIntent`). Os testes com respostas gravadas usam o proprio dono.
    var quoteAddress: @Sendable (EVMAddress) -> EVMAddress = { _ in EVMTradeContext.randomAddress() }
    /// As ordens abertas do dono na CoW, guardadas para a cotacao.
    var openOrders = CoWOpenOrdersCache()
    /// A 1inch (ordem limite so na 1inch ou nas duas).
    var oneInch: any EVMOneInchService = OneInchClient()
    var oneInchChain: any EVMOneInchChainReading = TradeStateReader()
    var pendingOneInch: EVMPendingOneInchOrders = .shared
    /// A lista da 1inch guardada por 5 minutos (`OneInchOrdersCache`).
    var oneInchOrders = OneInchOrdersCache()

    static let live: EVMTradeServices = {
        let chain = TradeStateReader()
        var services = EVMTradeServices(
            aggregator: TradeAggregator(), chainState: chain, reader: .shared, cow: CoWClient(),
            prices: EVMMarketPriceOracle(service: .shared), pendingOrders: .shared, confirmation: .standard
        )
        services.oneInchChain = chain
        return services
    }()
}
