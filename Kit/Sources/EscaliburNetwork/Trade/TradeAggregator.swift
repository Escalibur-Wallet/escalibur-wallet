import EscaliburChains
import EscaliburCore
import Foundation

// O meta-agregador (docs/blockchain.md 3.2).
//
// - Pergunta a todos em paralelo. Prazo mole de 1,5 s: passou dele e ja ha pelo menos
//   uma cotacao valida, devolve o que chegou. Prazo duro de 4 s: devolve de qualquer
//   jeito e cancela o resto.
// - Circuit breaker do `ProviderPool`: 3 falhas seguidas (erro, prazo ou calldata
//   recusada) tiram o provedor por 60 s.
// - Cada resposta passa pela validacao de EscaliburChains/Trade antes de contar.
// - Ranking pelo liquido do garantido decodificado (TradeRanking), com o mesmo preco de
//   gas e a mesma conversao para todos.
// - Cache de 10 s pela intencao exata (a calldata carrega o valor exato, entao nao ha
//   "faixa de valor" reaproveitavel para assinar).

/// O resultado de uma rodada de cotacoes.
public struct TradeQuoteSet: Sendable {
    public let intent: TradeIntent
    /// Validas, do melhor para o pior liquido.
    public let ranked: [TradeCandidate]
    /// Por que cada provedor ficou de fora.
    public let failures: [TradeProvider: TradeProviderError]
    /// Quem nao respondeu ate o prazo (a rodada devolveu antes).
    public let pending: [TradeProvider]
    public let fetchedAt: Date
    /// `false` nas parciais do `updates` (a partir do prazo mole); `true` na ultima.
    public let isFinal: Bool

    public var best: TradeCandidate? { ranked.first }

    /// A mesma rodada sem estes provedores, que passam a constar como falha: o motor viu, na cadeia, que o contrato atras do
    /// router deles nao e o fixado (`EVMTradeEngine.droppingUnpinned`). Saem do ranking, da ancora e da divisao.
    public func excluding(_ providers: Set<TradeProvider>, as failure: (TradeProvider) -> TradeProviderError) -> TradeQuoteSet {
        var failures = failures
        for provider in providers where ranked.contains(where: { $0.quote.provider == provider }) { failures[provider] = failure(provider) }
        return TradeQuoteSet(intent: intent, ranked: ranked.filter { !providers.contains($0.quote.provider) }, failures: failures,
                             pending: pending, fetchedAt: fetchedAt, isFinal: isFinal)
    }
}

public actor TradeAggregator {
    public static let softDeadline: Duration = .milliseconds(1_500)
    public static let hardDeadline: Duration = .seconds(4)
    static let cacheLifetime: TimeInterval = 10

    let sources: [any TradeQuoteSource]
    let pool: ProviderPool
    private var cache: [String: TradeQuoteSet] = [:]
    /// Os provedores fora de um par (rede, vendido, comprado) ate a hora marcada: a rota deles nao passou na simulacao do
    /// plano agora ha pouco (`benchForPair`).
    private var pairBench: [String: Date] = [:]
    /// Quanto tempo o provedor cuja rota falhou na simulacao fica fora das rodadas do mesmo par.
    public static let pairBenchLifetime: TimeInterval = 5 * 60

    public static func defaultSources(client: HTTPClient = .shared) -> [any TradeQuoteSource] {
        [VeloraClient(client: client), KyberSwapClient(client: client), LiFiClient(client: client), De1Client(client: client),
         UniswapClient(reader: TradeStateReader(client: client)), PancakeClient(reader: TradeStateReader(client: client)),
         ShibaSwapClient(reader: TradeStateReader(client: client))]
    }

    /// A hora que marca cada cotacao validada (`ValidatedTradeQuote.validatedAt`, de onde sai a validade de 60 s). No app,
    /// o relogio do sistema; os testes dao o deles, o mesmo do motor.
    let clock: @Sendable () -> Date
    /// The wait behind the round deadlines (soft, hard, and the requote's): in the app, a real pause. Tests give their own, so
    /// a loaded machine never turns a recorded answer into a timeout.
    let deadlineSleep: @Sendable (Duration) async -> Void

    public init(sources: [any TradeQuoteSource] = TradeAggregator.defaultSources(), clock: @escaping @Sendable () -> Date = { Date() },
                deadlineSleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.clock = clock
        self.deadlineSleep = deadlineSleep
        self.sources = sources
        self.pool = ProviderPool(sources.map { Self.poolEntry($0.provider) })
    }

    // MARK: Cotacao

    /// Uma rodada completa: todos os provedores que atendem a rede, em paralelo, ate
    /// todos responderem ou o prazo duro. Para a tela, `updates` entrega parciais a
    /// partir do prazo mole.
    public func quote(
        _ intent: TradeIntent, market: TradeMarketReference = .none, costs: TradeCostModel,
        providers: Set<TradeProvider>? = nil, softDeadline: Duration = TradeAggregator.softDeadline,
        hardDeadline: Duration = TradeAggregator.hardDeadline, useCache: Bool = true
    ) async -> TradeQuoteSet {
        await run(intent, market: market, costs: costs, providers: providers, soft: softDeadline, hard: hardDeadline,
                  useCache: useCache, onSnapshot: nil)
    }

    /// A mesma rodada, em partes: a primeira no prazo mole (se ja ha cotacao valida), uma
    /// a cada resposta que chega depois, e a final (`isFinal`) quando todos responderam
    /// ou o prazo duro passou. Os prazos sao os da tela; os testes injetam outros.
    public nonisolated func updates(
        _ intent: TradeIntent, market: TradeMarketReference = .none, costs: TradeCostModel,
        providers: Set<TradeProvider>? = nil, softDeadline: Duration = TradeAggregator.softDeadline,
        hardDeadline: Duration = TradeAggregator.hardDeadline
    ) -> AsyncStream<TradeQuoteSet> {
        AsyncStream { continuation in
            let task = Task {
                let final = await self.run(intent, market: market, costs: costs, providers: providers, soft: softDeadline,
                                           hard: hardDeadline, useCache: true) { continuation.yield($0) }
                continuation.yield(final)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// A rodada que responde cedo (C5, 08/12/2026): no prazo mole, se ja ha `enough` cotacoes validas de provedores
    /// distintos, devolve o parcial (`isFinal == false`) e deixa a rodada terminar sozinha, ate o prazo duro, guardando o
    /// conjunto completo no cache de 10 s. A tela recota logo em seguida e recebe o completo do cache. Antes a primeira
    /// cotacao so aparecia quando o mais lento respondia (De¹ ate 2,8 s, medido em 08/12/2026). As travas nao mudam: cada
    /// cotacao do parcial passou pela mesma validacao, e o plano recota a escolhida com o dono.
    public func quoteFirst(
        _ intent: TradeIntent, market: TradeMarketReference = .none, costs: TradeCostModel,
        providers: Set<TradeProvider>? = nil, enough: Int = 2, softDeadline: Duration = TradeAggregator.softDeadline,
        hardDeadline: Duration = TradeAggregator.hardDeadline
    ) async -> TradeQuoteSet {
        let gate = FirstAnswer<TradeQuoteSet>()
        return await withCheckedContinuation { continuation in
            Task {
                await gate.arm(continuation)
                let final = await self.run(intent, market: market, costs: costs, providers: providers, soft: softDeadline, hard: hardDeadline,
                                           useCache: true) { snapshot in
                    guard Set(snapshot.ranked.map(\.quote.provider)).count >= enough else { return }
                    Task { await gate.answer(snapshot) }
                }
                await gate.answer(final)
            }
        }
    }

    func run(
        _ intent: TradeIntent, market: TradeMarketReference, costs: TradeCostModel, providers: Set<TradeProvider>?,
        soft: Duration, hard: Duration, useCache: Bool, onSnapshot: (@Sendable (TradeQuoteSet) -> Void)?
    ) async -> TradeQuoteSet {
        let key = Self.cacheKey(intent, providers)
        if useCache, let cached = cache[key], Date().timeIntervalSince(cached.fetchedAt) < Self.cacheLifetime {
            return TradeQuoteSet(intent: intent, ranked: TradeRanking.rank(cached.ranked.map(\.quote), costs: costs),
                                 failures: cached.failures, pending: cached.pending, fetchedAt: cached.fetchedAt, isFinal: true)
        }

        let live = Set(await pool.available().map(\.name))
        var failures = [TradeProvider: TradeProviderError]()
        var active = [any TradeQuoteSource]()
        for source in sources where providers?.contains(source.provider) ?? true {
            guard TradeAllowlist.router(for: source.provider, on: intent.chain) != nil else {
                failures[source.provider] = .unsupported(source.provider)
                continue
            }
            guard live.contains(source.provider.rawValue), !isBenchedForPair(source.provider, intent: intent) else {
                failures[source.provider] = .benched(source.provider)
                continue
            }
            active.append(source)
        }

        let request = TradeQuoteRequest(intent: intent, gasPriceWei: costs.gasPriceWei)
        let activeProviders = active.map(\.provider)
        let initialFailures = failures
        var progress: Progress?
        if let onSnapshot {
            progress = { results in
                onSnapshot(Self.assemble(intent, results, active: activeProviders, failures: initialFailures, costs: costs, isFinal: false))
            }
        }
        let outcomes = await Self.fanOut(active, request: request, market: market, soft: soft, hard: hard, waitForAll: true, onProgress: progress, clock: clock,
                                          sleep: deadlineSleep)
        for (provider, result) in outcomes {
            switch result {
            case .success: await pool.reportSuccess(Self.poolEntry(provider))
            // "Sem rota" e "nao atende" nao sao falha do provedor.
            case .failure(.noRoute), .failure(.unsupported): break
            case .failure: await pool.reportFailure(Self.poolEntry(provider))
            }
        }
        let set = Self.assemble(intent, outcomes, active: activeProviders, failures: failures, costs: costs, isFinal: true)
        for provider in set.pending { await pool.reportFailure(Self.poolEntry(provider)) }
        if !set.ranked.isEmpty { cache[key] = set }
        return set
    }

    static func assemble(
        _ intent: TradeIntent, _ outcomes: [Outcome],
        active: [TradeProvider], failures initial: [TradeProvider: TradeProviderError], costs: TradeCostModel, isFinal: Bool
    ) -> TradeQuoteSet {
        var failures = initial
        var valid = [ValidatedTradeQuote]()
        for (provider, result) in outcomes {
            switch result {
            case .success(let quote): valid.append(quote)
            case .failure(let error): failures[provider] = error
            }
        }
        let answered = Set(outcomes.map(\.0))
        let pending = active.filter { !answered.contains($0) }
        if isFinal { for provider in pending { failures[provider] = .timedOut(provider) } }
        return TradeQuoteSet(intent: intent, ranked: TradeRanking.rank(valid, costs: costs), failures: failures,
                             pending: pending, fetchedAt: Date(), isFinal: isFinal)
    }

    /// Recota um provedor so: a escolhida do dono ou a perna de uma divisao, na hora de
    /// planejar. Aqui nao ha disputa para esperar, entao o prazo e o de uma cotacao
    /// (docs/seguranca.md 5.1), e nao o prazo duro da rodada.
    public static let requoteDeadline: Duration = .seconds(10)

    /// Com o minimo mostrado na intencao (`TradeIntent.shownMinimumOut`, o plano): a calldata tem de garantir pelo menos
    /// esse numero. Os routers locais gravam o minimo direto. Os provedores por API recebem primeiro a tolerancia do dono;
    /// se o minimo da calldata vier abaixo do mostrado e a recotacao ainda esperar entregar o mostrado, o pedido vai de novo
    /// com a tolerancia que leva o minimo ao mostrado (`pinTolerance`), ate `pinAttempts` vezes. O decodificador confere
    /// cada resposta: minimo abaixo do mostrado nunca passa. Sem conseguir, `TradeShownMinimumMiss`.
    public func requote(_ provider: TradeProvider, intent: TradeIntent, market: TradeMarketReference = .none,
                        gasPriceWei: BigUInt, deadline: Duration = TradeAggregator.requoteDeadline) async throws -> ValidatedTradeQuote {
        guard let source = sources.first(where: { $0.provider == provider }) else { throw TradeProviderError.unsupported(provider) }
        var tolerance: UInt64?
        var lastMiss: TradeShownMinimumMiss?
        var attempt = 1
        while true {
            let request = TradeQuoteRequest(intent: intent, gasPriceWei: gasPriceWei, pinnedToleranceE8: tolerance)
            do {
                return try await Self.within(deadline, provider: provider, sleep: deadlineSleep) { [clock] in try await Self.validated(source, request: request, market: market, clock: clock) }
            } catch let miss as TradeShownMinimumMiss {
                // A calldata dos routers locais ja saiu com o minimo mostrado: aqui a recotacao nao o alcanca.
                guard attempt < Self.pinAttempts, !provider.quotedOnChain, let next = Self.pinTolerance(miss, intent: intent, previous: tolerance) else {
                    throw miss
                }
                tolerance = next
                lastMiss = miss
                attempt += 1
            } catch TradeProviderError.unsupported where lastMiss != nil {
                // O provedor nao aceita a tolerancia que fixaria o minimo (a De¹, perto demais): vale a resposta de antes.
                throw lastMiss!
            }
        }
    }

    /// Quantos pedidos, no maximo, para fixar o minimo mostrado num provedor por API: o da tolerancia do dono e dois ajustes.
    static let pinAttempts = 3
    /// A folga, em unidades do token comprado, entre o minimo pedido e o mostrado: o 1 wei que a Augustus desconta e o
    /// arredondamento de cada API.
    static let pinSlack = BigUInt(2)

    /// A tolerancia, em partes por 100 milhoes, que poe o minimo da calldata no minimo mostrado, para uma recotacao que
    /// espera `miss.expected`: `(esperado - mostrado - folga) / esperado`, para baixo. Sempre menor que a do dono (o
    /// minimo dele veio abaixo do mostrado) e que a anterior. `nil` quando a recotacao nao alcanca o mostrado, ou quando
    /// a folga que sobra fica abaixo do piso (`TradeIntent.shownRoomFloorE8`): a troca sairia com tolerancia perto de
    /// zero e reverteria na rede; a tela pede outra cotacao.
    static func pinTolerance(_ miss: TradeShownMinimumMiss, intent: TradeIntent, previous: UInt64?) -> UInt64? {
        let target = miss.shown + pinSlack
        guard miss.canPin, !miss.expected.isZero, let room = miss.expected.subtractingReportingUnderflow(target) else { return nil }
        guard let e8 = (room * BigUInt(100_000_000) / miss.expected).uint64, e8 >= intent.shownRoomFloorE8 else { return nil }
        guard let previous else { return min(e8, UInt64(intent.slippageBps) * TradeQuoteRequest.e8PerBps) }
        // Ja pedida sem tolerancia nenhuma e ainda assim abaixo: nao ha o que apertar.
        guard previous > 0 else { return nil }
        return min(e8, previous - 1)
    }

    /// `work` ate o prazo; depois dele, `timedOut`.
    static func within<T: Sendable>(_ deadline: Duration, provider: TradeProvider,
                                    sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
                                    _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await work() }
            group.addTask { await sleep(deadline); return nil }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let value = first else { throw TradeProviderError.timedOut(provider) }
            return value
        }
    }

    /// O motor viu a troca deste provedor falhar na simulacao: conta como falha no circuit
    /// breaker (tres seguidas tiram o provedor por 60 segundos).
    public func reportFailure(_ provider: TradeProvider) async {
        await pool.reportFailure(Self.poolEntry(provider))
    }

    /// A rota deste provedor para este par nao passou na simulacao do plano: ele sai das rodadas do par por
    /// `pairBenchLifetime`. Sem isto, cotar de novo trazia o mesmo provedor na frente, e a mesma falha, ate o disjuntor
    /// (3 seguidas). A rodada guardada do par sai junto, para a proxima cotacao ja vir sem ele. Os outros pares seguem.
    public func benchForPair(_ provider: TradeProvider, intent: TradeIntent, now: Date = .now) {
        let pair = Self.pairKey(intent)
        pairBench[provider.rawValue + "|" + pair] = now.addingTimeInterval(Self.pairBenchLifetime)
        cache = cache.filter { !$0.key.hasPrefix(pair + "|") }
    }

    func isBenchedForPair(_ provider: TradeProvider, intent: TradeIntent, now: Date = .now) -> Bool {
        let key = provider.rawValue + "|" + Self.pairKey(intent)
        guard let until = pairBench[key] else { return false }
        if until > now { return true }
        pairBench[key] = nil
        return false
    }

    static func pairKey(_ intent: TradeIntent) -> String {
        [intent.chain.id, "\(intent.sell)", "\(intent.buy)"].joined(separator: "|")
    }

    /// A entrada do circuit breaker: o nome e o do provedor, a URL e a de Endpoints.trade.
    /// Todo provedor tem entrada; o teste "cada provedor tem endereco" confere. A Uniswap
    /// cota na cadeia, pelos RPCs da rede: o endereco dela e so o nome, sem host.
    static func poolEntry(_ provider: TradeProvider) -> ProviderPool.Provider {
        if [.uniswap, .pancakeswap, .shibaswap].contains(provider) { return .init(name: provider.rawValue, baseURL: URL(string: "rpc:" + provider.rawValue)!) }
        guard let entry = Endpoints.trade[provider.rawValue] else {
            preconditionFailure("provedor de troca sem entrada em Endpoints.trade: \(provider.rawValue)")
        }
        return entry
    }

    static func cacheKey(_ intent: TradeIntent, _ providers: Set<TradeProvider>?) -> String {
        // Sem o dono: a cotacao vai com um endereco sorteado a cada rodada, e o cache e so da
        // tela; o plano pede de novo, com o dono (`requote`).
        [intent.chain.id, "\(intent.sell)", "\(intent.buy)", intent.amountIn.decimalString, "\(intent.slippageBps)", "\(Int(intent.routerDeadline))",
         providers.map { $0.map(\.rawValue).sorted().joined(separator: ",") } ?? "*"].joined(separator: "|")
    }

    typealias Outcome = (TradeProvider, Result<ValidatedTradeQuote, TradeProviderError>)
    typealias Progress = @Sendable ([Outcome]) -> Void

    private enum Event: Sendable {
        case result(TradeProvider, Result<ValidatedTradeQuote, TradeProviderError>)
        case soft
        case hard
    }

    /// Pergunta e valida em paralelo, respeitando os dois prazos. Com `waitForAll`, so
    /// para quando todos responderam ou no prazo duro, e avisa `onProgress` a partir do
    /// prazo mole; sem, devolve no prazo mole se ja houver cotacao valida.
    static func fanOut(
        _ sources: [any TradeQuoteSource], request: TradeQuoteRequest, market: TradeMarketReference,
        soft: Duration, hard: Duration, waitForAll: Bool,
        onProgress: Progress?, clock: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) async -> [Outcome] {
        guard !sources.isEmpty else { return [] }
        return await withTaskGroup(of: Event.self) { group in
            for source in sources {
                group.addTask { .result(source.provider, await fetch(source, request: request, market: market, clock: clock)) }
            }
            group.addTask { await sleep(soft); return .soft }
            group.addTask { await sleep(hard); return .hard }

            var results = [Outcome]()
            var softPassed = false
            func hasValid() -> Bool {
                results.contains { if case .success = $0.1 { return true } else { return false } }
            }
            for await event in group {
                switch event {
                case .result(let provider, let result):
                    results.append((provider, result))
                    if results.count == sources.count {
                        group.cancelAll()
                        return results
                    }
                    if softPassed, hasValid() {
                        if !waitForAll { group.cancelAll(); return results }
                        onProgress?(results)
                    }
                case .soft:
                    softPassed = true
                    if hasValid() {
                        if !waitForAll { group.cancelAll(); return results }
                        onProgress?(results)
                    }
                case .hard:
                    group.cancelAll()
                    return results
                }
            }
            return results
        }
    }

    static func fetch(_ source: any TradeQuoteSource, request: TradeQuoteRequest, market: TradeMarketReference,
                      clock: @escaping @Sendable () -> Date) async -> Result<ValidatedTradeQuote, TradeProviderError> {
        do {
            return .success(try await validated(source, request: request, market: market, clock: clock))
        } catch let error as TradeProviderError {
            return .failure(error)
        } catch {
            return .failure(.badResponse(source.provider, String(describing: type(of: error))))
        }
    }

    /// Pede e valida. Os erros saem como `TradeProviderError`, menos o do minimo mostrado no plano
    /// (`TradeShownMinimumMiss`), que quem recota trata.
    static func validated(_ source: any TradeQuoteSource, request: TradeQuoteRequest, market: TradeMarketReference,
                          clock: @escaping @Sendable () -> Date) async throws -> ValidatedTradeQuote {
        do {
            // Token com taxa na transferencia: quem nao executa esse token nem e perguntado (nao conta no "o melhor entre").
            if let fee = request.intent.transferFee, !fee.isZero, !source.provider.executesTransferFeeTokens {
                throw TradeProviderError.unsupported(source.provider)
            }
            let proposal = try await source.propose(request)
            guard proposal.provider == source.provider else { throw TradeProviderError.badResponse(source.provider, "provedor") }
            return try TradeValidator.validate(proposal, intent: request.intent, market: market, now: clock())
        } catch let error as TradeProviderError {
            throw error
        } catch let miss as TradeShownMinimumMiss {
            throw miss
        } catch let refusal as TradeRefusal {
            throw TradeProviderError.refused(source.provider, refusal)
        } catch let failure as HTTPClient.Failure {
            throw TradeProviderError.http(source.provider, failure)
        } catch is CancellationError {
            throw TradeProviderError.timedOut(source.provider)
        } catch {
            throw TradeProviderError.badResponse(source.provider, String(describing: type(of: error)))
        }
    }

    // MARK: Divisao

    /// Quando a melhor cotacao unica tem impacto acima de ~30 bps: cota os 3 melhores
    /// provedores de rota conhecida em 25, 50 e 75% (o 100% ja existe), monta as curvas e
    /// roda o DP. `minimumGainAbsolute` e US$ 5 em unidades do token comprado.
    /// Devolve o plano de varias etapas, ou `nil` se dividir nao compensa.
    public func proposeSplit(
        _ set: TradeQuoteSet, market: TradeMarketReference = .none, costs: TradeCostModel,
        minimumGainAbsolute: BigUInt, force: Bool = false
    ) async -> TradeSplitPlan? {
        guard let best = set.best, force || TradeSplitOptimizer.shouldConsider(best) else { return nil }
        // Rota opaca nunca divide, entao nem vale gastar cota com ela.
        let candidates = Array(set.ranked.filter { $0.quote.routeSources != nil }.prefix(TradeSplitOptimizer.maxProviders))
        guard candidates.count >= 2 else { return nil }
        let intent = set.intent
        let shares = TradeSplitOptimizer.sampleShares.filter { $0 < 10_000 }

        var curves = [TradeSplitCurve]()
        await withTaskGroup(of: (TradeProvider, Int, ValidatedTradeQuote?).self) { group in
            for candidate in candidates {
                guard let source = sources.first(where: { $0.provider == candidate.quote.provider }) else { continue }
                for share in shares {
                    guard let partial = try? intent.withAmount(intent.amountIn * BigUInt(share) / BigUInt(10_000)) else { continue }
                    let request = TradeQuoteRequest(intent: partial, gasPriceWei: costs.gasPriceWei)
                    group.addTask { [clock, deadlineSleep] in
                        let outcome = await Self.fanOut([source], request: request, market: .none, soft: Self.hardDeadline,
                                                        hard: Self.hardDeadline, waitForAll: true, onProgress: nil, clock: clock,
                                                        sleep: deadlineSleep)
                        return (source.provider, share, try? outcome.first?.1.get())
                    }
                }
            }
            var points = [TradeProvider: [TradeSplitCurve.Point]]()
            var routeSources = [TradeProvider: Set<String>]()
            for await (provider, share, quote) in group {
                guard let quote else { continue }
                points[provider, default: []].append(.init(shareBps: share, out: quote.guaranteedOut))
                routeSources[provider, default: []].formUnion(quote.routeSources ?? [])
            }
            for candidate in candidates {
                let provider = candidate.quote.provider
                // Curva incompleta (uma fracao falhou) fica de fora: interpolar por cima de
                // um buraco inventaria liquidez.
                guard let measured = points[provider], measured.count == shares.count,
                      let sources = candidate.quote.routeSources
                else { continue }
                curves.append(TradeSplitCurve(
                    provider: provider, points: measured + [.init(shareBps: 10_000, out: candidate.quote.guaranteedOut)],
                    fixedCost: candidate.costInBuy, routeSources: sources.union(routeSources[provider] ?? [])
                ))
            }
        }
        let decision = TradeSplitOptimizer.optimize(curves: curves, amountIn: intent.amountIn, minimumGainAbsolute: minimumGainAbsolute)
        return decision.accepted ? try? TradeSplitPlan(intent: intent, decision: decision) : nil
    }
}

/// A primeira resposta de uma rodada que continua depois dela (`TradeAggregator.quoteFirst`).
actor FirstAnswer<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Never>?
    private var pending: Value?
    private var done = false

    func arm(_ continuation: CheckedContinuation<Value, Never>) {
        if let pending, !done {
            done = true
            continuation.resume(returning: pending)
            return
        }
        self.continuation = continuation
    }

    func answer(_ value: Value) {
        guard !done else { return }
        guard let continuation else {
            pending = pending ?? value
            return
        }
        done = true
        self.continuation = nil
        continuation.resume(returning: value)
    }
}
