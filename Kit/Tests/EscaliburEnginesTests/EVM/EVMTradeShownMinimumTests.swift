@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// O minimo que a tela mostrou e o minimo do plano: o mesmo numero no motor e na conferencia da tela.
///
/// O defeito, visto no aparelho do dono em 07/12/2026 (USDC por SHIB na Ethereum, KyberSwap, autorizar e trocar): "O plano
/// montado nao confere com a troca pedida. Nada foi assinado." Com preco de referencia, o motor aceitava a recotacao ate a
/// tolerancia do dono ABAIXO do minimo mostrado, e a tela conferia o plano contra o minimo mostrado, exato
/// (`PlanIntentCheck.trade`): bastava a recotacao da hora do plano (do proprio provedor escolhido, ou da rota alternativa
/// depois de uma simulacao que falha) vir um pouco abaixo para o motor entregar um plano que a tela recusava. Aqui a
/// conferencia da tela e a mesma chamada que os dois apps fazem.
@Suite("Motor EVM: o minimo mostrado vale no plano")
struct EVMTradeShownMinimumTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness

    static let priceMoved = SendEngineError.message("O preço mudou desde a cotação. Atualize para ver o preço de agora.")

    /// A conferencia da tela, como em `TradeReviewFlow.planMismatch` (iOS) e `Troca.naoConfere` (Android).
    static func screenCheck(_ plan: SigningPlan, _ request: TradeRequest, _ quote: TradeQuote) throws {
        #expect(plan.review.kind == .swap)
        try PlanIntentCheck.trade(plan.review, sell: request.sell, amountIn: request.amountIn, buy: request.buy,
                                  minimumOut: quote.minimumOut(inParts: request.inParts), owner: request.account.address, chain: request.chain)
    }

    /// Preco de referencia igual ao da cotacao `expectedOut` por 100 USDC: e com ele que o motor aceitava o minimo menor.
    static func prices(expectedOut: BigUInt) -> [String: String] {
        let text = (BigUInt(100) * BigUInt.power(of: 10, 24) / expectedOut).decimalString
        return ["usd-coin": "1", "ethereum": String(text.dropLast(6)) + "." + String(text.suffix(6))]
    }

    /// Um provedor cuja cotacao cai a cada pedido: a da tela, e depois a da hora do plano.
    actor Sliding {
        var answers: [TradeProposal]
        init(_ answers: [TradeProposal]) { self.answers = answers }
        func next() -> TradeProposal { answers.count > 1 ? answers.removeFirst() : answers[0] }
    }

    struct SlidingSource: TradeQuoteSource {
        let provider: TradeProvider
        let sliding: Sliding
        func propose(_ request: TradeQuoteRequest) async throws -> TradeProposal { await sliding.next() }
    }

    @Test("Autorizar e trocar: o plano com a autorizacao exata e a troca passa na conferencia da tela, com o valor da troca saindo")
    func approveAndSwapMatchesScreen() async throws {
        let state = FakeTradeChain(allowance: 0)
        let engine = H.engine(state: state, sources: try H.sources(EVMCallCounter()), transport: try H.baseTransport())
        let request = try F.request(acceptsUnanchored: true)
        let quote = try await engine.quote(request)
        #expect(quote.needsApproval)
        let plan = try await engine.plan(request, quote: quote)
        #expect(plan.transactions.count >= 2)
        #expect(plan.review.outgoing?.amount == request.amountIn)
        #expect(plan.review.incomingMinimum.map { $0.amount >= quote.minimumOut } == true)
        try Self.screenCheck(plan, request, quote)
    }

    @Test("Um provedor que nao grava o minimo mostrado na calldata (minimo recalculado, abaixo do mostrado) nunca vira plano: o motor diz que o preco mudou")
    func calldataBelowShownMinimumNeverPlans() async throws {
        // A calldata gravada sai com o minimo recalculado de uma recotacao 0,2% menor (a tolerancia do dono e 0,5%): abaixo
        // do mostrado. O cliente real grava o mostrado (`pinnedAtShownMinimum`); este, nao, e o decodificador recusa.
        let shown = try F.uniswap().expectedOut
        let later = shown * BigUInt(998) / BigUInt(1_000)
        let sliding = Sliding([try EVMTradeEngineTests.pancake(amount: F.amount, expectedOut: shown),
                               try EVMTradeEngineTests.pancake(amount: F.amount, expectedOut: later)])
        let engine = H.engine(prices: Self.prices(expectedOut: shown), sources: [SlidingSource(provider: .pancakeswap, sliding: sliding)],
                              transport: try H.baseTransport())
        let request = try F.request()
        let quote = try await engine.quote(request)
        #expect(!quote.unanchored && quote.legs.map(\.provider) == ["PancakeSwap"])
        let intent = try F.intent()
        #expect(quote.minimumOut == intent.minimumOut(forExpected: shown))
        let requoted = intent.minimumOut(forExpected: later)
        #expect(requoted < quote.minimumOut && requoted >= intent.minimumOut(forExpected: quote.minimumOut))
        await #expect(throws: Self.priceMoved) { _ = try await engine.plan(request, quote: quote) }
    }

    // MARK: O plano garante o minimo mostrado (07/12/2026)

    /// O que cada pedido espera entregar: o da tela, e depois os da hora do plano.
    actor Expectations {
        var values: [BigUInt]
        private(set) var tolerances: [UInt64?] = []
        init(_ values: [BigUInt]) { self.values = values }
        func next(_ tolerance: UInt64?) -> BigUInt {
            tolerances.append(tolerance)
            return values.count > 1 ? values.removeFirst() : values[0]
        }
    }

    /// A PancakeSwap como o cliente real: a calldata sai da intencao do pedido, com o minimo do plano.
    struct PancakeLikeClient: TradeQuoteSource {
        let provider = TradeProvider.pancakeswap
        let expectations: Expectations

        func propose(_ request: TradeQuoteRequest) async throws -> TradeProposal {
            let intent = request.intent
            let expected = await expectations.next(request.pinnedToleranceE8)
            let deployment = PancakeDeployment.on(.base)!
            let built = try PancakeCalldata.encode(route: .v3(tokens: [F.usdcToken.contract, deployment.wrappedNative], fees: [500]), intent: intent,
                                                   minimumOut: intent.plannedMinimumOut(forExpected: expected),
                                                   deadline: UInt64(Date().addingTimeInterval(600).timeIntervalSince1970), deployment: deployment)
            return TradeProposal(provider: .pancakeswap, chainID: 8453, from: intent.owner, to: deployment.router, value: built.value, data: built.data,
                                 expectedOut: expected, spender: deployment.router, gasEstimate: 170_000, routeSources: nil, reportedPriceImpactBps: nil)
        }
    }

    /// A KyberSwap como a API real: a calldata gravada com o `minReturnAmount` trocado pelo da tolerancia pedida sobre o que
    /// este pedido espera entregar. `honorsTolerance == false`: uma API que ignora a tolerancia fixada e usa a do dono.
    struct KyberLikeAPI: TradeQuoteSource {
        let provider = TradeProvider.kyberSwap
        let recorded: TradeProposal
        let recordedMinimum: BigUInt
        let expectations: Expectations
        var honorsTolerance = true
        var onlyAmount: BigUInt?

        func propose(_ request: TradeQuoteRequest) async throws -> TradeProposal {
            if let onlyAmount, request.intent.amountIn != onlyAmount { throw TradeProviderError.noRoute(provider) }
            let expected = await expectations.next(request.pinnedToleranceE8)
            let owner = UInt64(request.intent.slippageBps) * 10_000
            let tolerance = honorsTolerance ? (request.pinnedToleranceE8 ?? owner) : owner
            let minimum = expected * BigUInt(100_000_000 - tolerance) / BigUInt(100_000_000)
            let old = F.word(recordedMinimum), new = F.word(minimum)
            var data = recorded.data
            var index = 4
            var replaced = 0
            while index + 32 <= data.count {
                if Array(data[index..<index + 32]) == old {
                    data.replaceSubrange(index..<index + 32, with: new)
                    replaced += 1
                }
                index += 32
            }
            guard replaced >= 1 else { throw TradeProviderError.badResponse(provider, "minReturn") }
            return TradeProposal(provider: provider, chainID: recorded.chainID, from: recorded.from, to: recorded.to, value: recorded.value, data: data,
                                 expectedOut: expected, spender: recorded.spender, gasEstimate: recorded.gasEstimate, routeSources: recorded.routeSources,
                                 reportedPriceImpactBps: recorded.reportedPriceImpactBps)
        }
    }

    static func kyberLike(_ expectations: Expectations, honorsTolerance: Bool = true) throws -> KyberLikeAPI {
        let recorded = try #require(try F.proposals().first { $0.provider == .kyberSwap })
        return KyberLikeAPI(recorded: recorded, recordedMinimum: try F.validated(.kyberSwap).decoded.minOutField, expectations: expectations,
                            honorsTolerance: honorsTolerance)
    }

    @Test("Router local: a recotacao 0,2% abaixo da esperada da tela, acima do minimo mostrado, vira plano com exatamente o minimo mostrado")
    func localRouterPinsShownMinimum() async throws {
        let shown = try F.uniswap().expectedOut
        let later = shown * BigUInt(998) / BigUInt(1_000)
        let expectations = Expectations([shown, later])
        let state = FakeTradeChain(allowance: 0)
        let engine = H.engine(state: state, prices: Self.prices(expectedOut: shown), sources: [PancakeLikeClient(expectations: expectations)],
                              transport: try H.baseTransport())
        let request = try F.request()
        let quote = try await engine.quote(request)
        let intent = try F.intent()
        #expect(quote.minimumOut == intent.minimumOut(forExpected: shown) && later > quote.minimumOut)
        // O minimo recalculado da recotacao ficaria abaixo do mostrado: era o "O preco mudou" de perto de metade das trocas.
        #expect(intent.minimumOut(forExpected: later) < quote.minimumOut)

        let plan = try await engine.plan(request, quote: quote)
        #expect(plan.review.incomingMinimum?.amount == quote.minimumOut)
        #expect(plan.review.lines.contains { $0.label == "Entra, no mínimo" && $0.value == TradeText.amount(quote.minimumOut, intent.buy) })
        try Self.screenCheck(plan, request, quote)
    }

    @Test("M5: a recotacao que espera so um fio acima do minimo mostrado nao vira plano (a troca sairia com tolerancia perto de zero e reverteria na rede); com folga acima do piso, vira")
    func tightRoomOverShownMinimum() async throws {
        let shown = try F.uniswap().expectedOut
        let request = try F.request()
        // Tolerancia de 0,5%: o minimo mostrado e 99,5% da esperada da tela, e o piso da folga e 12,5 bps.
        // A recotacao 0,4% abaixo: sobra 0,1% sobre o mostrado, abaixo do piso.
        for (permille, plans) in [(BigUInt(9_960), false), (BigUInt(9_955), false), (BigUInt(9_965), true)] {
            let later = shown * permille / BigUInt(10_000)
            let engine = H.engine(state: FakeTradeChain(allowance: 0), prices: Self.prices(expectedOut: shown),
                                  sources: [PancakeLikeClient(expectations: Expectations([shown, later]))], transport: try H.baseTransport())
            let quote = try await engine.quote(request)
            #expect(later > quote.minimumOut)
            if plans {
                let plan = try await engine.plan(request, quote: quote)
                #expect(plan.review.incomingMinimum?.amount == quote.minimumOut)
            } else {
                await #expect(throws: Self.priceMoved) { _ = try await engine.plan(request, quote: quote) }
                // E o preco que andou, nao o provedor: ele nao sai do par.
                #expect(await !engine.services.aggregator.isBenchedForPair(.pancakeswap, intent: try F.intent()))
            }
        }
    }

    @Test("M5, provedor por API: a tolerancia que fixaria o minimo mostrado abaixo do piso nao e pedida")
    func pinToleranceFloor() throws {
        let intent = try F.intent()   // tolerancia de 0,5%: piso de 12,5 bps = 125.000 em partes por 100 milhoes
        #expect(intent.shownRoomFloorE8 == 125_000)
        let expected = BigUInt(1_000_000_000)
        func tolerance(room: UInt64) -> UInt64? {
            let shown = expected - BigUInt(room) - TradeAggregator.pinSlack
            return TradeAggregator.pinTolerance(TradeShownMinimumMiss(expected: expected, guaranteed: shown - 1, shown: shown), intent: intent, previous: nil)
        }
        // Folga de 20 bps: pedida. De 12,5 bps exatos: pedida. De 12 bps, de 1 bp e de zero: nao.
        #expect(tolerance(room: 2_000_000) == 200_000)
        #expect(tolerance(room: 1_250_000) == 125_000)
        #expect(tolerance(room: 1_200_000) == nil)
        #expect(tolerance(room: 100_000) == nil)
        #expect(tolerance(room: 0) == nil)
    }

    @Test("Router local: a recotacao acima da cotacao da tela leva o minimo da tolerancia do dono sobre ela, maior que o mostrado")
    func localRouterAboveShown() async throws {
        let shown = try F.uniswap().expectedOut
        let later = shown * BigUInt(1_003) / BigUInt(1_000)
        let engine = H.engine(prices: Self.prices(expectedOut: shown), sources: [PancakeLikeClient(expectations: Expectations([shown, later]))],
                              transport: try H.baseTransport())
        let request = try F.request()
        let quote = try await engine.quote(request)
        let plan = try await engine.plan(request, quote: quote)
        let intent = try F.intent()
        #expect(plan.review.incomingMinimum?.amount == intent.minimumOut(forExpected: later))
        #expect(intent.minimumOut(forExpected: later) > quote.minimumOut)
        try Self.screenCheck(plan, request, quote)
    }

    @Test("A recotacao cuja esperada fica abaixo do minimo mostrado nao vira plano: o preco mudou", arguments: [true, false])
    func expectedBelowShownMinimum(local: Bool) async throws {
        let shown = local ? try F.uniswap().expectedOut : try F.validated(.kyberSwap).expectedOut
        // 0,6% abaixo: nem a esperada alcanca o minimo mostrado (tolerancia de 0,5%).
        let later = shown * BigUInt(994) / BigUInt(1_000)
        let expectations = Expectations([shown, later])
        let sources: [any TradeQuoteSource] = local ? [PancakeLikeClient(expectations: expectations)] : [try Self.kyberLike(expectations)]
        let engine = H.engine(prices: Self.prices(expectedOut: shown), sources: sources, transport: try H.baseTransport())
        let request = try F.request()
        let quote = try await engine.quote(request)
        #expect(later < quote.minimumOut)
        await #expect(throws: Self.priceMoved) { _ = try await engine.plan(request, quote: quote) }
        // A API nao recebe segundo pedido: nao ha tolerancia que alcance o mostrado.
        #expect(await expectations.tolerances == [nil, nil])
    }

    @Test("Provedor por API: a recotacao 0,2% abaixo vira plano; o segundo pedido leva a tolerancia que fixa o minimo mostrado, e a calldata nunca fica abaixo dele")
    func apiProviderPinsShownMinimum() async throws {
        let shown = try F.validated(.kyberSwap).expectedOut
        let later = shown * BigUInt(998) / BigUInt(1_000)
        let expectations = Expectations([shown, later])
        let engine = H.engine(state: FakeTradeChain(allowance: 0), prices: Self.prices(expectedOut: shown), sources: [try Self.kyberLike(expectations)],
                              transport: try H.baseTransport())
        let request = try F.request()
        let quote = try await engine.quote(request)
        #expect(quote.legs.map(\.provider) == ["KyberSwap"])
        let intent = try F.intent()
        #expect(intent.minimumOut(forExpected: later) < quote.minimumOut && later > quote.minimumOut)

        let plan = try await engine.plan(request, quote: quote)
        let minimum = try #require(plan.review.incomingMinimum).amount
        // Nunca abaixo do mostrado; acima, so o arredondamento da tolerancia (1 parte em 100 milhoes) e a folga de 2 unidades.
        #expect(minimum >= quote.minimumOut)
        #expect(minimum - quote.minimumOut <= later / BigUInt(100_000_000) + BigUInt(3))
        try Self.screenCheck(plan, request, quote)
        // Tres pedidos: a cotacao, a recotacao com a tolerancia do dono e a que fixa o minimo, menor que a do dono (50 bps).
        let tolerances = await expectations.tolerances
        #expect(tolerances.count == 3 && tolerances[0] == nil && tolerances[1] == nil)
        let pinned = try #require(tolerances[2])
        #expect(pinned > 0 && pinned < 50 * 10_000)
    }

    @Test("Provedor por API que ignora a tolerancia pedida e devolve minimo menor que o mostrado: recusado, como antes")
    func apiProviderIgnoringToleranceIsRefused() async throws {
        let shown = try F.validated(.kyberSwap).expectedOut
        let later = shown * BigUInt(998) / BigUInt(1_000)
        let expectations = Expectations([shown, later])
        let engine = H.engine(prices: Self.prices(expectedOut: shown), sources: [try Self.kyberLike(expectations, honorsTolerance: false)],
                              transport: try H.baseTransport())
        let request = try F.request()
        let quote = try await engine.quote(request)
        await #expect(throws: Self.priceMoved) { _ = try await engine.plan(request, quote: quote) }
        // A cotacao e as tres tentativas do plano, cada ajuste mais apertado que o anterior.
        let tolerances = await expectations.tolerances
        #expect(tolerances.count == 1 + TradeAggregator.pinAttempts)
        #expect(tolerances[2].flatMap { a in tolerances[3].map { $0 < a } } == true)
    }

    @Test("Provedor por API com minimo MAIOR que o mostrado (a recotacao subiu): aceito, sem segundo pedido")
    func apiProviderAboveShownAccepted() async throws {
        let shown = try F.validated(.kyberSwap).expectedOut
        let expectations = Expectations([shown, shown * BigUInt(1_004) / BigUInt(1_000)])
        let engine = H.engine(prices: Self.prices(expectedOut: shown), sources: [try Self.kyberLike(expectations)], transport: try H.baseTransport())
        let request = try F.request()
        let quote = try await engine.quote(request)
        let plan = try await engine.plan(request, quote: quote)
        #expect(plan.review.incomingMinimum.map { $0.amount > quote.minimumOut } == true)
        #expect(await expectations.tolerances == [nil, nil])
        try Self.screenCheck(plan, request, quote)
    }

    @Test("Divisao em duas pernas: cada perna leva a parte dela do minimo mostrado, e a soma e o minimo mostrado")
    func splitPinsEachLeg() async throws {
        // A hora parada na da cotacao: com a suite inteira em paralelo, o teste pode esperar mais que os 60 s da validade
        // entre a cotacao e o plano, e o que se confere aqui e o minimo de cada perna, nao o relogio.
        let instant = Date()
        // A cotacao da tela: 100 USDC pela KyberSwap (API) e 100 pela PancakeSwap (router local).
        let kyberShown = try F.validated(.kyberSwap)
        let intent = try F.intent()
        let pancakeExpected = kyberShown.expectedOut * BigUInt(999) / BigUInt(1_000)
        let pancakeMinimum = intent.minimumOut(forExpected: pancakeExpected)
        let quote = TradeQuote(
            sell: F.usdc, buy: .native(.base), amountIn: F.amount * BigUInt(2), expectedOut: kyberShown.expectedOut + pancakeExpected,
            minimumOut: kyberShown.guaranteedOut + pancakeMinimum, priceImpactPercent: nil, networkFees: [], providerFeeNote: nil,
            legs: [
                .init(provider: "KyberSwap", fraction: 0.5, amountIn: F.amount, expectedOut: kyberShown.expectedOut, minimumOut: kyberShown.guaranteedOut),
                .init(provider: "PancakeSwap", fraction: 0.5, amountIn: F.amount, expectedOut: pancakeExpected, minimumOut: pancakeMinimum),
            ],
            alternatives: [], providersCompared: 2, needsApproval: true, expiresAt: instant.addingTimeInterval(60)
        )
        #expect(EVMTradeEngine.shownMinimums(of: quote, legs: try EVMTradeEngine.legs(of: quote, total: quote.amountIn)) == [kyberShown.guaranteedOut, pancakeMinimum])

        // Na hora do plano as duas recotam 0,2% abaixo.
        let kyber = Expectations([kyberShown.expectedOut * BigUInt(998) / BigUInt(1_000)])
        let pancake = Expectations([pancakeExpected * BigUInt(998) / BigUInt(1_000)])
        let state = FakeTradeChain(tokenBalance: BigUInt(250_000_000))
        let prices = Self.prices(expectedOut: kyberShown.expectedOut)
        let engine = H.engine(state: state, prices: prices, sources: [try Self.kyberLike(kyber), PancakeLikeClient(expectations: pancake)],
                              transport: try H.baseTransport(), clock: { instant })
        let request = try F.request(amount: F.amount * BigUInt(2))
        let plan = try await engine.plan(request, quote: quote)
        let minimum = try #require(plan.review.incomingMinimum).amount
        #expect(minimum >= quote.minimumOut && minimum - quote.minimumOut <= kyberShown.expectedOut / BigUInt(100_000_000) + BigUInt(3))
        #expect(await state.sequences == [[.kyberSwap, .pancakeswap]])
        try Self.screenCheck(plan, request, quote)

        // Uma perna cuja recotacao nem espera a parte dela: a divisao nao sai, o preco mudou.
        let low = Expectations([pancakeExpected * BigUInt(990) / BigUInt(1_000)])
        let other = H.engine(state: FakeTradeChain(tokenBalance: BigUInt(250_000_000)), prices: prices,
                             sources: [try Self.kyberLike(Expectations([kyberShown.expectedOut])), PancakeLikeClient(expectations: low)],
                             transport: try H.baseTransport(), clock: { instant })
        await #expect(throws: Self.priceMoved) { _ = try await other.plan(request, quote: quote) }
    }

    @Test("Divisao sem a parte de cada perna gravada: a parte sai na proporcao do esperado, e a soma continua o minimo mostrado")
    func splitShareFallback() throws {
        let quote = TradeQuote(
            sell: F.usdc, buy: .native(.base), amountIn: 300, expectedOut: 3_001, minimumOut: 2_987, priceImpactPercent: nil, networkFees: [],
            providerFeeNote: nil,
            legs: [.init(provider: "Velora", fraction: 0.34, amountIn: 100, expectedOut: 1_001), .init(provider: "KyberSwap", fraction: 0.66, amountIn: 200, expectedOut: 2_000)],
            alternatives: [], providersCompared: 2, needsApproval: false, expiresAt: .now.addingTimeInterval(60)
        )
        let parts = EVMTradeEngine.shownMinimums(of: quote, legs: try EVMTradeEngine.legs(of: quote, total: 300))
        #expect(parts == [BigUInt(2_987 * 1_001 / 3_001), BigUInt(2_987 - 2_987 * 1_001 / 3_001)])
        #expect(parts.reduce(BigUInt()) { $0 + $1 } == quote.minimumOut)
    }

    @Test("A tolerancia que fixa o minimo: para baixo, com a folga, nunca acima da do dono; e o texto que cada API recebe")
    func pinToleranceMath() throws {
        let intent = try F.intent()
        let miss = TradeShownMinimumMiss(expected: 1_000_000_000, guaranteed: 995_000_000, shown: 997_000_000)
        // (1.000.000.000 - 997.000.002) / 1.000.000.000 = 0,2999998%: 299.999 partes em 100 milhoes.
        #expect(TradeAggregator.pinTolerance(miss, intent: intent, previous: nil) == 299_999)
        #expect(TradeAggregator.pinTolerance(miss, intent: intent, previous: 299_999) == 299_998)
        #expect(TradeAggregator.pinTolerance(miss, intent: intent, previous: 0) == nil)
        let below = TradeShownMinimumMiss(expected: 996_000_000, guaranteed: 991_000_000, shown: 997_000_000)
        #expect(!below.canPin && TradeAggregator.pinTolerance(below, intent: intent, previous: nil) == nil)
        // Encostada no mostrado: sem espaco para a folga.
        #expect(TradeAggregator.pinTolerance(TradeShownMinimumMiss(expected: 997_000_001, guaranteed: 1, shown: 997_000_000), intent: intent, previous: nil) == nil)

        let owner = TradeQuoteRequest(intent: intent, gasPriceWei: 1)
        #expect(owner.toleranceBpsText == "50" && owner.toleranceFractionText == "0.0050" && owner.toleranceWholeBps == 50)
        let pinned = TradeQuoteRequest(intent: intent, gasPriceWei: 1, pinnedToleranceE8: 299_999)
        #expect(pinned.toleranceBpsText == "29.9999" && pinned.toleranceFractionText == "0.00299999" && pinned.toleranceWholeBps == 29)
        let none = TradeQuoteRequest(intent: intent, gasPriceWei: 1, pinnedToleranceE8: 0)
        #expect(none.toleranceBpsText == "0.0000" && none.toleranceFractionText == "0.00000000" && none.toleranceWholeBps == 0)
        let body = String(decoding: try KyberSwapClient.buildBody(routes: EVMFixtures.trade("kyber-base-usdc-eth-routes"), intent: intent,
                                                                  tolerance: pinned.toleranceBpsText), as: UTF8.self)
        #expect(body.contains(#""slippageTolerance":29.9999,"#))
    }

    @Test("A recotacao igual ou melhor que a mostrada vira plano, e o plano passa na conferencia da tela")
    func requoteAtOrAboveShownMinimum() async throws {
        let shown = try F.uniswap().expectedOut
        for later in [shown, shown * BigUInt(1_002) / BigUInt(1_000)] {
            let sliding = Sliding([try EVMTradeEngineTests.pancake(amount: F.amount, expectedOut: shown),
                                   try EVMTradeEngineTests.pancake(amount: F.amount, expectedOut: later)])
            let engine = H.engine(prices: Self.prices(expectedOut: shown), sources: [SlidingSource(provider: .pancakeswap, sliding: sliding)],
                                  transport: try H.baseTransport())
            let request = try F.request()
            let quote = try await engine.quote(request)
            let plan = try await engine.plan(request, quote: quote)
            try Self.screenCheck(plan, request, quote)
        }
    }

    /// A KyberSwap gravada e a PancakeSwap com o estimado dado, e a cotacao da tela pela KyberSwap (a melhor, ou a que o
    /// dono escolheu na rota).
    static func kyberRound(pancakeExpected: BigUInt, state: FakeTradeChain) async throws -> (EVMTradeEngine, TradeRequest, TradeQuote) {
        let kyber = try #require(try F.proposals().first { $0.provider == .kyberSwap })
        let counter = EVMCallCounter()
        let sources: [any TradeQuoteSource] = try H.sources(counter, proposals: [kyber])
            + [RecordedQuoteSource(provider: .pancakeswap, proposal: try EVMTradeEngineTests.pancake(amount: F.amount, expectedOut: pancakeExpected),
                                   amountIn: F.amount, counter: counter)]
        let engine = H.engine(state: state, prices: Self.prices(expectedOut: kyber.expectedOut), sources: sources, transport: try H.baseTransport())
        let request = try F.request()
        var quote = try await engine.quote(request)
        if quote.legs.map(\.provider) != ["KyberSwap"] {
            let alternative = try #require(quote.alternatives.first { $0.provider == "KyberSwap" })
            quote = try #require(quote.choosing(alternative))
        }
        #expect(quote.legs.map(\.provider) == ["KyberSwap"] && quote.alternatives.contains { $0.provider == "PancakeSwap" })
        return (engine, request, quote)
    }

    @Test("KyberSwap na tela, simulacao da KyberSwap falhando: a alternativa que garante o minimo mostrado vira plano, a revisao diz qual executa, e a tela aceita")
    func rerouteHoldsShownMinimum() async throws {
        let kyber = try F.validated(.kyberSwap)
        // A PancakeSwap garante um pouco mais que o minimo que a tela mostrou pela KyberSwap.
        let expected = kyber.guaranteedOut * BigUInt(10_000) / BigUInt(9_950) + BigUInt(1_000)
        let state = FakeTradeChain(allowance: 0, failingSimulationProviders: [.kyberSwap])
        let (engine, request, quote) = try await Self.kyberRound(pancakeExpected: expected, state: state)
        #expect(quote.minimumOut == kyber.guaranteedOut && quote.needsApproval)

        let plan = try await engine.plan(request, quote: quote)
        #expect(await state.reads.map(\.provider) == [.kyberSwap, .pancakeswap])
        #expect(plan.review.lines.contains { $0.label == "Provedor" && $0.value == "PancakeSwap" })
        #expect(plan.review.lines.contains {
            $0.label == "Rota escolhida" && $0.value.hasPrefix("A cotação da KyberSwap falharia na rede agora. Escolhemos a próxima melhor, a da PancakeSwap")
        })
        // Autorizar e trocar, pela alternativa: o valor da troca sai, o minimo mostrado continua valendo.
        #expect(plan.transactions.count == 2 && plan.review.outgoing?.amount == request.amountIn)
        #expect(plan.review.incomingMinimum.map { $0.amount >= quote.minimumOut } == true)
        try Self.screenCheck(plan, request, quote)
        // Outra rota passou na simulacao com o mesmo estado: a falha era da KyberSwap, e so ela sai das rodadas do par.
        #expect(await engine.services.aggregator.isBenchedForPair(.kyberSwap, intent: try F.intent()))
        #expect(await !engine.services.aggregator.isBenchedForPair(.pancakeswap, intent: try F.intent()))
    }

    static let kyberFailedSimulation = SendEngineError.message("A KyberSwap não passou na simulação agora. Atualize a cotação.")

    @Test("KyberSwap na tela, simulacao falhando, e a alternativa nao alcanca o minimo mostrado: a tela diz que a KyberSwap nao passou na simulacao (e nao que o preco mudou), e ninguem e punido, porque nenhuma rota passou")
    func rerouteBelowShownMinimum() async throws {
        let kyber = try F.validated(.kyberSwap)
        // A esperada da PancakeSwap 0,2% abaixo do minimo mostrado: nem ela o alcanca.
        let expected = kyber.guaranteedOut * BigUInt(998) / BigUInt(1_000)
        let state = FakeTradeChain(allowance: 0, failingSimulationProviders: [.kyberSwap])
        let (engine, request, quote) = try await Self.kyberRound(pancakeExpected: expected, state: state)
        await #expect(throws: Self.kyberFailedSimulation) { _ = try await engine.plan(request, quote: quote) }
        #expect(await state.reads.map(\.provider) == [.kyberSwap])

        // Nenhuma alternativa passou na simulacao com o mesmo estado: a falha pode nao ser do provedor (revisao de
        // 08/12/2026), e ele nao sai do par nem conta no disjuntor.
        let aggregator = engine.services.aggregator
        let intent = try F.intent()
        #expect(await !aggregator.isBenchedForPair(.kyberSwap, intent: intent))
        #expect(await !aggregator.isBenchedForPair(.pancakeswap, intent: intent))

        // Todas as rotas falham na simulacao pelo mesmo motivo (o token pausado, o estado do dono): a tela diz o motivo
        // comum, e ninguem e punido.
        let none = FakeTradeChain(allowance: 0, failingSimulationProviders: [.kyberSwap, .pancakeswap])
        let high = kyber.guaranteedOut * BigUInt(10_000) / BigUInt(9_950) + BigUInt(1_000)
        let (other, request2, shown) = try await Self.kyberRound(pancakeExpected: high, state: none)
        await #expect(throws: SendEngineError.message("Esta troca falha na simulação por todas as rotas. O token pode estar pausado ou bloquear a venda. Nada foi assinado.")) {
            _ = try await other.plan(request2, quote: shown)
        }
        #expect(await none.reads.map(\.provider) == [.kyberSwap, .pancakeswap])
        #expect(await !other.services.aggregator.isBenchedForPair(.kyberSwap, intent: intent))
        #expect(await !other.services.aggregator.isBenchedForPair(.pancakeswap, intent: intent))
    }

    @Test("O motivo comum das recusas da simulacao: o mesmo tipo em todas as rotas vira texto; tipos diferentes, nada")
    func commonSimulationCause() throws {
        #expect(EVMTradeEngine.commonSimulationCause([.simulationFailed(call: 1), .simulationBelowMinimum(call: 1)]) != nil)
        #expect(EVMTradeEngine.commonSimulationCause([.simulationReceivedTooLittle(found: 1, required: 2), .simulationReceivedTooLittle(found: 3, required: 4)])
                == "Nenhuma rota entregou o prometido na simulação. O token pode cobrar taxa na compra ou na venda. Atualize a cotação: a carteira mede a taxa e mostra o valor que chega.")
        // Motivos diferentes: nada e dito em comum.
        #expect(EVMTradeEngine.commonSimulationCause([.simulationFailed(call: 1), .simulationReceivedTooLittle(found: 1, required: 2)]) == nil)
        #expect(EVMTradeEngine.commonSimulationCause([.simulationFailed(call: 1), .simulationShape]) == nil)
        #expect(EVMTradeEngine.commonSimulationCause([]) == nil)
    }

    @Test("A simulacao falha com o minimo mostrado mais apertado que a tolerancia (o preco caiu desde a cotacao): e o preco que mudou, e o provedor nao sai do par")
    func tightMinimumSimulationFailureIsPriceMove() async throws {
        let shown = try F.uniswap().expectedOut
        let later = shown * BigUInt(998) / BigUInt(1_000)
        let state = FakeTradeChain(allowance: 0, failingSimulationProviders: [.pancakeswap])
        let engine = H.engine(state: state, prices: Self.prices(expectedOut: shown), sources: [PancakeLikeClient(expectations: Expectations([shown, later]))],
                              transport: try H.baseTransport())
        let request = try F.request()
        let quote = try await engine.quote(request)
        await #expect(throws: Self.priceMoved) { _ = try await engine.plan(request, quote: quote) }
        #expect(await !engine.services.aggregator.isBenchedForPair(.pancakeswap, intent: try F.intent()))

        // Com a recotacao igual a da tela (o minimo e o da tolerancia), a mesma falha e da rota.
        let honest = FakeTradeChain(allowance: 0, failingSimulationProviders: [.pancakeswap])
        let same = H.engine(state: honest, prices: Self.prices(expectedOut: shown), sources: [PancakeLikeClient(expectations: Expectations([shown]))],
                            transport: try H.baseTransport())
        let shownQuote = try await same.quote(request)
        await #expect(throws: SendEngineError.message("A simulação mostra que esta troca falharia agora. Nada foi assinado.")) {
            _ = try await same.plan(request, quote: shownQuote)
        }
        // Sem outra rota que passe com o mesmo estado, nao ha como saber de quem e a falha: ninguem e punido.
        #expect(await !same.services.aggregator.isBenchedForPair(.pancakeswap, intent: try F.intent()))
    }

    @Test("A conferencia da tela diz por que nao confere: minimo abaixo do mostrado e uma coisa, outro ativo ou outro dono e outra")
    func screenMismatchReasons() async throws {
        let engine = H.engine(sources: try H.sources(EVMCallCounter()), transport: try H.baseTransport())
        let request = try F.request(acceptsUnanchored: true)
        let quote = try await engine.quote(request)
        let plan = try await engine.plan(request, quote: quote)
        let minimum = try #require(plan.review.incomingMinimum).amount
        #expect(throws: PlanIntentCheck.Mismatch.belowMinimum) {
            try PlanIntentCheck.trade(plan.review, sell: request.sell, amountIn: request.amountIn, buy: request.buy, minimumOut: minimum + 1,
                                      owner: request.account.address, chain: request.chain)
        }
        #expect(throws: PlanIntentCheck.Mismatch.wrongAmount) {
            try PlanIntentCheck.trade(plan.review, sell: request.sell, amountIn: request.amountIn - 1, buy: request.buy, minimumOut: minimum,
                                      owner: request.account.address, chain: request.chain)
        }
        #expect(throws: PlanIntentCheck.Mismatch.wrongBeneficiary) {
            try PlanIntentCheck.trade(plan.review, sell: request.sell, amountIn: request.amountIn, buy: request.buy, minimumOut: minimum,
                                      owner: F.pool.checksummed, chain: request.chain)
        }
    }
}
