import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Troca e ordem limite numa rede EVM.
///
/// - **Cotacao**: rodada completa do `TradeAggregator` (Velora, KyberSwap, LI.FI, De¹),
///   cada calldata validada contra a intencao, ranking pelo liquido do garantido, e
///   proposta de divisao entre provedores quando o impacto passa de ~30 bps. Uma divisao
///   so fica se, recotada perna a perna, ainda ganha da melhor cotacao unica.
/// - **Plano**: cada perna e recotada no provedor escolhido, com o minimo que a tela mostrou gravado na transacao
///   (`TradeIntent.shownMinimumOut`), e validada de novo; o estado
///   (nonce e baseFee de duas fontes, saldo e allowance, codigo e pin do router, e a
///   simulacao `eth_simulateV1` em duas fontes) vem do `TradeStateReader`; o
///   `TradePlanner` monta a autorizacao exata, quando falta, e a troca.
/// - **Envio**: os bytes assinados, conferidos contra o plano, saem em ordem de nonce. Na
///   Ethereum, pelos relays com protecao de MEV; nas outras redes, pela rota publica.
/// - **Ordem limite**: pela CoW, com autorizacao exata ao VaultRelayer e a ordem assinada
///   em EIP-712. A ordem so vai para a CoW depois que a autorizacao confirma.
///
/// Sem taxa da Escalibur: a tabela de taxas compilada e zero em todo provedor e rede, e o
/// validador recusa calldata com qualquer outra taxa de integrador.
public struct EVMTradeEngine: TradeEngine {
    public let chain: Chain
    let services: EVMTradeServices

    /// `nil` onde a troca nao tem as duas fontes de simulacao que a validacao exige
    /// (docs/seguranca.md 4.9) ou nenhum router na allowlist. Hoje: Avalanche (nenhum RPC
    /// publico implementa `eth_simulateV1` la), X Layer e Celo (Endpoints.tradeSimulation
    /// diz por que).
    public init?(chain: Chain) {
        self.init(chain: chain, services: .live)
    }

    init?(chain: Chain, services: EVMTradeServices) {
        guard EVMEngineSupport.isSupported(chain), (Endpoints.tradeSimulation[chain.id]?.count ?? 0) >= 2,
              !TradeAllowlist.routers(on: chain).isEmpty
        else { return nil }
        self.chain = chain
        self.services = services
    }

    /// A CoW atende Ethereum, Arbitrum, Base, Polygon, BNB Chain, Plasma e Linea entre as
    /// redes com troca.
    public var supportsLimitOrders: Bool { CoWProtocol.supports(chain) }

    public var limitCustodyNote: String {
        guard supportsLimitOrders else { return kitText("Ordens limite ainda não estão disponíveis na \(chain.name).") }
        return kitText("O valor fica na sua carteira até a ordem executar.")
    }

    // MARK: Cotacao

    public func quote(_ request: TradeRequest) async throws -> TradeQuote {
        do {
            return try await makeQuote(request)
        } catch {
            throw EVMEngineMessages.userFacing(error, .quote, chain: chain)
        }
    }

    func makeQuote(_ request: TradeRequest) async throws -> TradeQuote {
        var context = try EVMTradeContext(request, chain: chain, quoteAddress: services.quoteAddress)
        // A taxa do token fora da lista corre junto com a leitura do mercado (guardada na sessao, por rede e contrato).
        let probed = context
        async let feeRead = transferFee(probed, fresh: false)
        // O vendido acima do limite por transferencia do token (KISHU), antes de cotar.
        try await checkTransferLimits(context, amountIn: request.amountIn, expectedOut: nil)
        let market = try await EVMTradeMarket.read(context, services: services)
        context.applying(try await feeRead)
        let fee = context.intent.transferFee.flatMap { $0.isZero ? nil : $0 }
        do {
            var quote = try await quoteRound(request, context: context, market: market)
            quote.transferFee = fee
            try await checkTransferLimits(context, amountIn: nil, expectedOut: quote.expectedOut)
            return quote
        } catch EVMEngineFailure.noQuote where fee != nil {
            // Ninguem que executa token com taxa cotou: o motivo real, e nunca "suba a tolerancia". Cotacao recusada pela
            // conferencia (preco longe do mercado, minimo abaixo) fica com a recusa de sempre: o motivo e outro.
            throw EVMEngineFailure.transferFeeNoRoute(bps: fee!.maxBps)
        }
    }

    /// A rodada de cotacao com a intencao pronta (a taxa do token ja aplicada).
    func quoteRound(_ request: TradeRequest, context: EVMTradeContext, market: EVMTradeMarket) async throws -> TradeQuote {
        // A fria e a troca em partes escolhida esperam a CoW (ela pode ser a escolhida); a troca imediata da quente nao.
        let waitsForCoW = request.signsOnColdDevice || request.inParts || services.cowInQuote == .await
        // B5 (revisao final de 08/12/2026): com a taxa do token medida, nada da CoW (nem em partes, nem a ordem imediata da fria):
        // o solver recebe menos que o assinado e a ordem nao executa.
        let feeMeasured = context.intent.transferFee.map { !$0.isZero } == true
        async let cowRound = feeMeasured ? nil : (waitsForCoW ? cowCandidate(context, market: market) : cowInBackground(context, market: market))
        // Aos agregadores vai o endereco sorteado da rodada, nunca o do dono (`quoteIntent`). Com a fria, as fontes que o
        // aparelho le nesta rede (`TradeRequest.coldProviders`); numa rede que o aparelho nao tem, nem cota.
        if request.signsOnColdDevice, chain.evmChainID.map(TradeRequest.coldEVMChainIDs.contains) != true {
            throw EVMEngineFailure.coldNetworkMissing
        }
        // A quente responde no prazo mole com duas fontes ou mais (`quoteFirst`); a fria espera a rodada inteira.
        let providers = request.signsOnColdDevice ? TradeRequest.coldProviders(on: chain) : nil
        let round = request.signsOnColdDevice || services.cowInQuote == .await
            ? await services.aggregator.quote(context.quoteIntent, market: market.reference, costs: market.costs, providers: providers)
            : await services.aggregator.quoteFirst(context.quoteIntent, market: market.reference, costs: market.costs, providers: providers)
        // O router cujo contrato, na cadeia, ja nao e o fixado sai aqui, antes do ranking e da divisao.
        let set = await droppingUnpinned(round)
        let cow = await cowRound

        // Com a fria: a melhor entre a CoW (a ordem imediata, 30 minutos) e a troca pelas fontes da quente.
        if request.signsOnColdDevice { return try await coldQuote(set, cow: cow, context: context, market: market, request: request) }

        // Os agregadores: a melhor cotacao ancorada, ou a divisao entre eles.
        var single: (quote: TradeQuote, net: TradeSignedAmount, ranked: [TradeCandidate])?
        var failure: Error = Self.roundFailure(set.failures)
        if !set.ranked.isEmpty {
            do {
                single = try await aggregatorQuote(set, context: context, market: market, request: request)
            } catch {
                failure = error
            }
        }

        // A troca imediata sai sempre numa transacao dos agregadores: o leilao da CoW leva de
        // segundos a minutos e preenche aos poucos (pedido do dono, 03/11/2026). A CoW fica na
        // ordem limite e na troca em partes, que o dono escolhe; esta continua como opcao quando
        // garante mais que a escolhida.
        let anchoredCoW = cow.flatMap { Self.cowAnchored($0, aggregatorExpected: set.ranked.map(\.quote.expectedOut)) ? $0 : nil }
        guard let single else { throw failure }
        var quote = single.quote.adding(cow: anchoredCoW)
        quote.isPartial = !round.isFinal
        return quote
    }

    /// Tira da rodada a cotacao cujo router aponta, na cadeia, para codigo diferente do fixado (a faceta de um diamond ou a
    /// implementacao de um proxy que o provedor trocou depois desta versao do app). Sem isto ela passava no validador,
    /// ganhava o ranking e so era recusada ao revisar, com "O contrato do provedor nao confere..." no lugar da troca
    /// (pentest final de 07/12/2026). A trava continua no plano (`TradePlanner.planSwap`), que le de novo em duas fontes:
    /// aqui a leitura que falha nao tira ninguem, e nada daqui autoriza assinatura.
    func droppingUnpinned(_ set: TradeQuoteSet) async -> TradeQuoteSet {
        guard let pins = services.chainState as? any EVMRouterPinReading else { return set }
        let chain = self.chain
        let pinned = set.ranked.map(\.quote).filter { $0.router.pin.expected != nil }
        guard !pinned.isEmpty else { return set }
        let changed = await withTaskGroup(of: TradeProvider?.self) { group in
            for quote in pinned {
                group.addTask {
                    guard let expected = quote.router.pin.expected,
                          let matches = try? await pins.quotePinMatches(chain: chain, router: quote.to, query: quote.pinQuery, expected: expected)
                    else { return nil }
                    return matches ? nil : quote.provider
                }
            }
            var found = Set<TradeProvider>()
            for await provider in group {
                if let provider { found.insert(provider) }
            }
            return found
        }
        guard !changed.isEmpty else { return set }
        // Sem contar falha no disjuntor: esta leitura repete a cada cotacao da tela (inclusive a da rodada guardada), e tres
        // seguidas tiravam o provedor de todos os pares por um contrato que so mudou neste router. Sair da rodada basta; a
        // falha conta uma vez, no plano (`EVMRouterPinFailure`).
        return set.excluding(changed) { .refused($0, .routerPinMissing) }
    }

    /// A troca imediata com a Escalibur Cold: a troca pelas fontes da quente (agregadores, routers locais e a divisao entre
    /// eles, cada transacao um pedido) ou a ordem imediata da CoW (assinada em EIP-712, vale 30 minutos, quem recebe e o
    /// dono, venda), a que deixa mais liquido depois dos custos. A CoW so entra ancorada (na referencia do mercado, ou perto
    /// da estimativa de um router), como na quente. Sem nenhuma: o erro da rodada, como na quente.
    func coldQuote(_ set: TradeQuoteSet, cow: EVMCoWCandidate?, context: EVMTradeContext, market: EVMTradeMarket,
                   request: TradeRequest) async throws -> TradeQuote {
        var single: (quote: TradeQuote, net: TradeSignedAmount, ranked: [TradeCandidate])?
        var failure: Error = Self.roundFailure(set.failures)
        if !set.ranked.isEmpty {
            do {
                single = try await aggregatorQuote(set, context: context, market: market, request: request)
            } catch {
                failure = error
            }
        }
        let anchored = cow.flatMap { Self.cowAnchored($0, aggregatorExpected: set.ranked.map(\.quote.expectedOut)) ? $0 : nil }
        guard let anchored else {
            guard let single else { throw failure }
            return single.quote
        }
        if let single, single.net > anchored.net { return single.quote.adding(cow: anchored) }
        return Self.coldCoWQuote(anchored, request: request, routers: single?.quote, unanchored: market.reference.oracleOut == nil)
    }

    /// A ordem imediata da CoW como cotacao (`execution == .order`): o minimo e o que a ordem grava; os routers que cotaram
    /// ficam como alternativas (o dono pode escolher um, `choosing`).
    static func coldCoWQuote(_ cow: EVMCoWCandidate, request: TradeRequest, routers: TradeQuote?, unanchored: Bool) -> TradeQuote {
        var alternatives: [TradeQuote.Alternative] = []
        if let routers {
            // B3 (revisao final de 08/12/2026): cada alternativa leva o desvio DELA contra a referencia (`Alternative.deviationBps`).
            // Antes a cotacao da CoW saia sem desvio, e o router escolhido na rota (`choosing`) tambem: a troca 8% abaixo do
            // mercado ia para a revisao da fria sem o aviso nem o aceite.
            if routers.legs.count == 1 {
                alternatives.append(.init(provider: routers.legs[0].provider, out: routers.minimumOut, deviationBps: routers.marketDeviationBps))
            }
            alternatives += routers.alternatives.filter { alternative in !alternatives.contains { $0.provider == alternative.provider } }
        }
        var quote = TradeQuote(
            sell: request.sell, buy: request.buy, amountIn: request.amountIn, expectedOut: cow.quote.buyAmount, minimumOut: cow.guaranteed,
            priceImpactPercent: nil, networkFees: [], providerFeeNote: nil,
            legs: [.init(provider: coldCoWProvider, fraction: 1, amountIn: request.amountIn, expectedOut: cow.quote.buyAmount)],
            alternatives: alternatives.sorted { $0.out > $1.out }, providersCompared: (routers?.providersCompared ?? 0) + 1,
            needsApproval: cow.needsApproval, expiresAt: Date().addingTimeInterval(ValidatedTradeQuote.lifetime), execution: .order,
            parts: nil, unanchored: unanchored, singleSource: routers == nil
        )
        // O desvio da propria CoW (a cotacao dela contra a referencia; ancorada, fica dentro de `cowAnchorBps`).
        quote.marketDeviationBps = cow.deviationBps
        return quote
    }

    /// O nome da perna da ordem imediata da CoW na cotacao.
    static let coldCoWProvider = "CoW"

    /// A melhor troca pelos agregadores, com o liquido do garantido e o ranking.
    func aggregatorQuote(
        _ set: TradeQuoteSet, context: EVMTradeContext, market: EVMTradeMarket, request: TradeRequest
    ) async throws -> (quote: TradeQuote, net: TradeSignedAmount, ranked: [TradeCandidate]) {
        // O minimo ancorado fora do provedor: preco de referencia, ou duas cotacoes e a maior
        // estimativa entre elas. Sem preco de referencia, a troca segue marcada como sem
        // comparacao e so revisa com o aceite do dono, que ve o minimo que vai receber; a carteira
        // nao recusa por preco nesse caso (pedido do dono, 05/11/2026). Com duas fontes tambem:
        // quem esta no caminho com certificado valido, ou so derruba o oraculo, alinha as cotacoes
        // de todos os agregadores, e a ancora de uma na outra nao percebe (checagem final de
        // 16/11/2026, M3). Todas aparecem como alternativa; so as ancoradas podem ser a escolhida
        // (com uma fonte so e sem referencia, so elas aparecem).
        let quotes = set.ranked.map(\.quote)
        var unanchored = false, singleSource = false
        let anchored: [ValidatedTradeQuote]
        do {
            anchored = try TradeValidator.anchored(quotes, market: market.reference)
            unanchored = market.reference.oracleOut == nil
        } catch TradeRefusal.noPriceAnchor {
            anchored = try TradeValidator.unanchored(quotes, market: market.reference)
            unanchored = true
            singleSource = true
        }
        let eligible = Set(anchored.map(\.provider))

        // A autorizacao que ja existe barateia a troca: le a allowance dos spenders que
        // disputam o topo e ranqueia de novo com ela.
        let allowances = await allowances(for: Array(set.ranked.prefix(TradeSplitOptimizer.maxProviders)), context: context)
        let costs = market.costs.with(allowances: allowances)
        let ranked = TradeRanking.rank(set.ranked.map(\.quote), costs: costs)
        // Com a fria, so a rota cuja calldata o aparelho le inteira (6.144 bytes): a maior cai para a fonte seguinte.
        let fits: (ValidatedTradeQuote) -> Bool = { !request.signsOnColdDevice || $0.data.count <= TradeRequest.coldMaximumCalldata }
        guard let best = ranked.first(where: { eligible.contains($0.quote.provider) && fits($0.quote) }) else {
            if request.signsOnColdDevice, ranked.contains(where: { eligible.contains($0.quote.provider) }) { throw EVMEngineFailure.coldRouteTooLarge }
            throw EVMEngineFailure.noQuote
        }

        var legs = [EVMTradeLeg(quote: best.quote, shareBps: 10_000)]
        // A divisao manda uma perna por fonte; com a fria, cada transacao e um pedido, em sequencia.
        // M2 (fecho de 08/12/2026): com taxa de transferencia medida para o par, nada de divisao. As travas da taxa (o minimo
        // nunca mais frouxo que o recebido simulado, a perda que a sonda nao mediu) valem inteiras na rota unica.
        let feeMeasured = context.intent.transferFee.map { !$0.isZero } == true
        if !feeMeasured, let gain = market.minimumSplitGain, TradeSplitOptimizer.shouldConsider(best) {
            if request.signsOnColdDevice || services.cowInQuote == .await {
                if let split = await services.aggregator.proposeSplit(set, market: market.reference, costs: market.costs, minimumGainAbsolute: gain),
                   let resolved = await resolve(split, against: best, market: market, costs: costs) {
                    legs = resolved
                }
            } else if let cached = await splitInBackground(set, best: best, gain: gain, context: context, market: market, costs: costs) {
                // C10 (08/12/2026): a divisao calculada em segundo plano entra na rodada seguinte, sem segurar a cotacao unica.
                legs = cached
            }
        }
        let quote = EVMTradeQuoteMapping.quote(
            sell: request.sell, buy: request.buy, amountIn: request.amountIn, legs: legs, ranked: ranked, allowances: allowances,
            costs: costs, chain: chain, unanchored: unanchored, alternativesFrom: singleSource ? eligible : nil
        )
        var guaranteed = BigUInt()
        var cost = BigUInt()
        for leg in legs {
            guaranteed = guaranteed + leg.quote.guaranteedOut
            cost = cost + TradeRanking.cost(of: leg.quote, costs: costs).inBuy
        }
        return (quote, .difference(guaranteed, cost), ranked)
    }

    /// A rodada sem cotacao valida. Ate 09/12/2026 a cotacao recusada pelo impacto acima de 15% tinha o motivo proprio aqui;
    /// agora ela nao e recusada (aviso vermelho e aceite, `TradeImpactGap`), e sobra o motivo da rodada vazia.
    static func roundFailure(_ failures: [TradeProvider: TradeProviderError]) -> any Error {
        emptyRound(failures)
    }

    /// Nenhuma cotacao valida: se houve resposta e todas foram recusadas pela validacao, a
    /// tela diz isso; senao, que ninguem cotou.
    static func emptyRound(_ failures: [TradeProvider: TradeProviderError]) -> EVMEngineFailure {
        let answered = failures.values.filter { if case .unsupported = $0 { return false } else { return true } }
        let refused = answered.filter { if case .refused = $0 { return true } else { return false } }
        return !answered.isEmpty && refused.count == answered.count ? .allQuotesRefused : .noQuote
    }

    /// `allowance(dono, spender)` de cada spender, para o ranking e para dizer se falta
    /// autorizar. So exibicao: o plano le de novo, com duas fontes. Leitura que falha conta
    /// como zero, o que so pode fazer a tela pedir uma autorizacao a mais.
    func allowances(for candidates: [TradeCandidate], context: EVMTradeContext) async -> [EVMAddress: BigUInt] {
        guard case .token(let token) = context.sell else { return [:] }
        let spenders = Set(candidates.map(\.quote.spender))
        let chainState = services.chainState
        let chain = self.chain
        let owner = context.account.address
        return await withTaskGroup(of: (EVMAddress, BigUInt?).self) { group in
            for spender in spenders {
                group.addTask {
                    // Guardada um pouco entre as rodadas (`quoteAllowance`): so ranking e exibicao.
                    (spender, try? await chainState.quoteAllowance(chain: chain, token: token.contract, owner: owner, spender: spender))
                }
            }
            var found = [EVMAddress: BigUInt]()
            for await (spender, allowance) in group {
                if let allowance { found[spender] = allowance }
            }
            return found
        }
    }

    /// A divisao entre provedores sem segurar a cotacao (C10, 08/12/2026): a proposta e a recotacao de cada perna levam
    /// ate 4 s mais 10 s. A rodada usa a divisao da rodada anterior do mesmo pedido quando ela ainda vale (cada perna dentro
    /// do prazo da cotacao validada) e ainda ganha da melhor cotacao unica DESTA rodada pelo minimo exigido; e pede outra em
    /// segundo plano. As pernas sao as mesmas cotacoes validadas de antes; o plano recota cada uma com o dono.
    func splitInBackground(_ set: TradeQuoteSet, best: TradeCandidate, gain: BigUInt, context: EVMTradeContext, market: EVMTradeMarket,
                           costs: TradeCostModel) async -> [EVMTradeLeg]? {
        let intent = context.intent
        let key = [chain.id, Hex.encode(intent.owner.bytes), String(describing: intent.sell), String(describing: intent.buy),
                   String(describing: intent.amountIn), String(intent.slippageBps)].joined(separator: "|")
        let cache = services.splits
        let (cached, refresh) = await cache.lookup(key)
        if refresh, await cache.begin(chain: chain.id) {
            let engine = self
            let chainID = chain.id
            let aggregator = services.aggregator
            Task.detached(priority: .utility) {
                var found: SplitCache.Entry?
                if let split = await aggregator.proposeSplit(set, market: market.reference, costs: market.costs, minimumGainAbsolute: gain),
                   let legs = await engine.resolve(split, against: best, market: market, costs: costs) {
                    found = SplitCache.Entry(legs: legs, requiredGain: split.decision.requiredGain)
                }
                await cache.store(key, chain: chainID, found)
            }
        }
        guard let cached, let singleNet = best.netOut.nonNegative else { return nil }
        let now = services.now()
        guard cached.legs.allSatisfy({ now.timeIntervalSince($0.quote.validatedAt) < ValidatedTradeQuote.lifetime - 15 }) else { return nil }
        var guaranteed = BigUInt()
        var cost = BigUInt()
        for leg in cached.legs {
            guaranteed = guaranteed + leg.quote.guaranteedOut
            cost = cost + TradeRanking.cost(of: leg.quote, costs: costs).inBuy
        }
        guard let net = guaranteed.subtractingReportingUnderflow(cost), net >= singleNet + cached.requiredGain else { return nil }
        return cached.legs
    }

    /// Recota cada perna da divisao no valor exato. A divisao so fica se todas as pernas
    /// recotam e o liquido somado ainda ganha da melhor cotacao unica pelo minimo exigido
    /// (max(10 bps, US$ 5)); senao, vale a cotacao unica.
    func resolve(_ split: TradeSplitPlan, against single: TradeCandidate, market: EVMTradeMarket, costs: TradeCostModel) async -> [EVMTradeLeg]? {
        let aggregator = services.aggregator
        let legs = split.decision.legs
        let requoted = await withTaskGroup(of: (Int, ValidatedTradeQuote?).self) { group in
            for index in legs.indices {
                group.addTask {
                    guard let intent = try? split.legIntent(index) else { return (index, nil) }
                    let reference = market.reference.portion(intent.amountIn, of: split.intent.amountIn)
                    let quote = try? await aggregator.requote(legs[index].provider, intent: intent, market: reference, gasPriceWei: market.gasPriceWei)
                    return (index, quote)
                }
            }
            var found = [Int: ValidatedTradeQuote]()
            for await (index, quote) in group {
                if let quote { found[index] = quote }
            }
            return found
        }
        guard requoted.count == legs.count, let singleNet = single.netOut.nonNegative else { return nil }
        var guaranteed = BigUInt()
        var cost = BigUInt()
        var chosen = [EVMTradeLeg]()
        for (index, leg) in legs.enumerated() {
            guard let quote = requoted[index] else { return nil }
            guaranteed = guaranteed + quote.guaranteedOut
            cost = cost + TradeRanking.cost(of: quote, costs: costs).inBuy
            chosen.append(EVMTradeLeg(quote: quote, shareBps: leg.shareBps))
        }
        guard let net = guaranteed.subtractingReportingUnderflow(cost), net >= singleNet + split.decision.requiredGain else { return nil }
        return chosen
    }

    // MARK: Plano

    public func plan(_ request: TradeRequest, quote: TradeQuote) async throws -> SigningPlan {
        do {
            let plan = try await makePlan(request, quote: quote)
            return quote.unanchored ? plan.addingWarnings([.uncomparedPrice]) : plan
        } catch {
            throw EVMEngineMessages.userFacing(error, .tradePlan, chain: chain)
        }
    }

    func makePlan(_ request: TradeRequest, quote: TradeQuote) async throws -> SigningPlan {
        // A cotacao sem comparacao so vira plano com o aceite do dono, na troca imediata e em partes.
        guard !quote.unanchored || request.acceptsUnanchored else { throw EVMEngineFailure.unanchoredNotAccepted }
        // As casas dos tokens fora da lista conferidas em paralelo com o resto (item 7 de 08/12/2026): o plano so sai com elas.
        if request.inParts {
            try await checkUnlistedDecimals([request.sell, request.buy])
            // B5: em partes e so da CoW; com token que cobra taxa, nao sai.
            if quote.transferFee.map({ !$0.isZero }) == true { throw EVMEngineFailure.quoteMismatch }
            return try await makeCoWSwapPlan(request, quote: quote)
        }
        async let decimalsChecked: Void = checkUnlistedDecimals([request.sell, request.buy])
        let plan = try await makeRouterPlan(request, quote: quote)
        try await decimalsChecked
        return plan
    }

    func makeRouterPlan(_ request: TradeRequest, quote: TradeQuote) async throws -> SigningPlan {
        // A ordem imediata da CoW: so existe na cotacao da fria.
        if quote.execution == .order {
            guard request.signsOnColdDevice else { throw EVMEngineFailure.quoteMismatch }
            return try await makeCoWSwapPlan(request, quote: quote, instant: true)
        }
        var context = try EVMTradeContext(request, chain: chain)
        let intent = context.intent
        guard quote.sell == request.sell, quote.buy == request.buy, quote.amountIn == request.amountIn else {
            throw EVMEngineFailure.quoteMismatch
        }
        guard quote.expiresAt > services.now() else { throw EVMEngineFailure.quoteExpired }
        // A cotacao abaixo do preco de mercado (acima de 5%) so vira plano com o aceite do dono para aquele desvio; a
        // recotacao e conferida de novo contra o aceite (`planLegs`). Decisao do dono em 08/12/2026.
        guard TradeMarketGap.covers(accepted: request.acceptedBelowMarketBps, current: quote.belowMarketBps) else {
            throw request.acceptedBelowMarketBps == nil ? EVMEngineFailure.belowMarketNotAccepted : EVMEngineFailure.belowMarketChanged
        }
        let legs = try Self.legs(of: quote, total: intent.amountIn)
        // O limite por transferencia do token (KISHU), lido de novo agora: acima dele, nada e montado.
        // B5 (revisao final de 08/12/2026): a taxa do token comprado vem da COTACAO (`quote.transferFee`). O contexto ainda nao
        // tem a taxa aqui (`context.applying` roda adiante), e o bruto que o par manda saia sem ela: a compra perto do limite
        // por transferencia passava nesta conferencia e revertia na rede.
        try await checkTransferLimits(context, amountIn: intent.amountIn, expectedOut: quote.expectedOut, buyFeeBps: quote.transferFee?.buyBps)
        // Com a fria: cada perna por uma fonte que o aparelho le nesta rede (a cotacao ja veio assim; aqui e a segunda trava).
        if request.signsOnColdDevice {
            let allowed = TradeRequest.coldProviders(on: chain)
            guard legs.allSatisfy({ allowed.contains($0.provider) }) else { throw EVMEngineFailure.coldNetworkMissing }
        }

        // Impacto: a partir de 15% (decisao do dono em 09/12/2026) o plano so sai com o aceite do dono para o impacto que a
        // tela mostrou (`TradeImpactGap.covers`); a recotacao e conferida de novo contra o aceite (`planLegs`). Antes, acima
        // desse degrau nao havia plano. No degrau de confirmacao (5%), a tela so chega aqui depois do "sim" do dono para a
        // cotacao que mostrou; se a recotacao passar a exigir confirmacao sem a tela ter mostrado, o plano recusa.
        let level = PriceImpact.level(quote.priceImpactPercent)
        guard TradeImpactGap.covers(accepted: request.acceptedPriceImpactBps, current: TradeImpactGap.bps(percent: quote.priceImpactPercent)) else {
            throw request.acceptedPriceImpactBps == nil ? EVMEngineFailure.priceImpactNotAccepted : EVMEngineFailure.riskIncreased
        }
        let riskConfirmed = level.needsAcceptance

        // A taxa do token (item 7 de 08/12/2026). A recotacao e a leitura de estado comecam ja, com a taxa medida na cotacao
        // (guardada na sessao), enquanto a sonda mede de novo em paralelo. Vale a do plano: igual, o plano montado sai; diferente,
        // ele e descartado e montado de novo com a medida agora. O aceite acima de 10% e sempre conferido contra a do plano.
        // Sem taxa guardada (outra sessao, guarda vencida), espera a medida antes, como antes.
        let probed = context
        async let freshRead = transferFee(probed, mode: .fresh)
        let cached = try await transferFee(probed, mode: .cacheOnly)
        // Recotacao de cada perna no provedor escolhido, validada de novo pelo agregador.
        let market = try await EVMTradeMarket.read(context, services: services)
        if Self.unlistedToken(context.sell, chain: chain) != nil || Self.unlistedToken(context.buy, chain: chain) != nil, let cached {
            var guess = context
            guess.applying(cached)
            let early = guess
            async let earlyPlan: Result<SigningPlan, Error> = {
                do { return .success(try await self.planned(legs, request: request, quote: quote, context: early, market: market,
                                                            riskConfirmed: riskConfirmed)) } catch { return .failure(error) }
            }()
            let fresh = try await freshRead
            if fresh == cached {
                try Self.checkTransferFeeConsent(fresh, accepted: request.acceptedTransferFeeBps)
                return try await earlyPlan.get()
            }
            _ = await earlyPlan
            context.applying(fresh)
        } else {
            context.applying(try await freshRead)
        }
        try Self.checkTransferFeeConsent(context.intent.transferFee, accepted: request.acceptedTransferFeeBps)
        return try await planned(legs, request: request, quote: quote, context: context, market: market, riskConfirmed: riskConfirmed)
    }

    /// O vendido (`amountIn`) e o comprado (`expectedOut`, com a taxa do token somada de volta: o par manda o bruto) contra o
    /// limite por transferencia do contrato, lido agora em duas fontes (`EVMEngineSupport.checkTransferLimit`). So os tokens
    /// da lista com getter conhecido leem a rede; os outros passam direto.
    /// `buyFeeBps`: a taxa do comprado quando o contexto ainda nao a tem (o plano, antes de `context.applying`).
    func checkTransferLimits(_ context: EVMTradeContext, amountIn: BigUInt?, expectedOut: BigUInt?, buyFeeBps: UInt32? = nil) async throws {
        if case .token(let token) = context.sell, let amountIn {
            try await EVMEngineSupport.checkTransferLimit(token, amount: amountIn, reader: services.reader)
        }
        if case .token(let token) = context.buy, let expectedOut {
            let fee = buyFeeBps ?? context.intent.transferFee?.buyBps ?? 0
            let gross = fee > 0 && fee < 10_000 ? expectedOut * BigUInt(10_000) / BigUInt(UInt64(10_000 - fee)) : expectedOut
            try await EVMEngineSupport.checkTransferLimit(token, amount: gross, reader: services.reader)
        }
    }

    /// A1: a calldata frouxa demais para o que a simulacao entrega. Uma nova tentativa com o minimo no alvo; frouxa de novo,
    /// recusa (o preco mudou).
    func planned(_ legs: [(provider: TradeProvider, amountIn: BigUInt, shareBps: Int)], request: TradeRequest, quote: TradeQuote,
                 context: EVMTradeContext, market: EVMTradeMarket, riskConfirmed: Bool) async throws -> SigningPlan {
        do {
            return try await plannedLoosening(legs, request: request, quote: quote, context: context, market: market, riskConfirmed: riskConfirmed)
        } catch let found as EVMUnmeasuredTransferFee {
            // C1 e M1: a perda que duas fontes de simulacao mostraram, guardada na sessao para ESTE par (`simulatedFees`); a
            // tela atualiza a cotacao, diz "Na simulação chegou X% a menos" e pede o aceite. Com os dois tokens passando pela
            // sonda nao da para dizer de qual e: nada e guardado, e a recusa diz so o que a simulacao mostrou.
            guard let token = found.token else { throw EVMEngineFailure.simulationShortfall(bps: found.bps) }
            await services.simulatedFees.store(.measured(buyBps: found.bps, sellBps: found.bps), key: Self.simulatedFeeKey(token, intent: context.intent))
            throw EVMEngineFailure.transferFeeFoundInSimulation(bps: found.bps)
        }
    }

    func plannedLoosening(_ legs: [(provider: TradeProvider, amountIn: BigUInt, shareBps: Int)], request: TradeRequest, quote: TradeQuote,
                          context: EVMTradeContext, market: EVMTradeMarket, riskConfirmed: Bool) async throws -> SigningPlan {
        do {
            return try await plannedOnce(legs, request: request, quote: quote, context: context, market: market, riskConfirmed: riskConfirmed)
        } catch let loose as EVMLooseMinimum where legs.count == 1 {
            let raised = quote.raisingMinimum(to: loose.target)
            // Com taxa do token: o estimado do provedor ja vinha sem ela (ou sem parte dela), e o modelo descontou de novo. A
            // segunda tentativa usa a fracao que a simulacao mediu, para o validador nao recusar o minimo subido por estar
            // acima de um estimado descontado duas vezes (`TradeTransferFee.estimateKeepE8`).
            var measured = context
            if let fee = Self.simulatedKeep(context.intent.transferFee, expected: loose.expected, received: loose.received) {
                measured.applying(fee)
            }
            do {
                return try await plannedOnce(legs, request: request, quote: raised, context: measured, market: market, riskConfirmed: riskConfirmed)
            } catch let error where Self.looseRetryMissed(error) {
                // Frouxa de novo, ou o provedor nao alcanca o minimo subido (baixo 3 do fecho de 08/12/2026): antes de dizer que
                // o preco mudou, as alternativas da rodada, cada uma recotada, validada, simulada, presa ao minimo mostrado e
                // passando pela mesma trava do minimo frouxo.
                let otherwise = quote.unanchored ? EVMEngineFailure.belowAcceptedMinimum : EVMEngineFailure.priceMoved
                return try await rerouted(.looseMinimum(legs[0].provider), excluding: [legs[0].provider], otherwise: otherwise, belowShown: nil,
                                          amountIn: legs[0].amountIn, request: request, quote: quote, context: context, market: market,
                                          riskConfirmed: riskConfirmed)
            }
        }
    }

    /// A taxa do token com a fracao do estimado que a simulacao mostrou chegar, quando ela e MAIOR que a do modelo: o bruto do
    /// provedor e `expected / modelo`, e a fracao medida e `received / bruto`, para baixo e nunca acima de 1. `nil` sem taxa,
    /// ou quando a simulacao nao entregou mais que o modelo previa (nada a corrigir: so sobe).
    static func simulatedKeep(_ fee: TradeTransferFee?, expected: BigUInt, received: BigUInt) -> TradeTransferFee? {
        guard var fee, !fee.isZero, fee.estimateKeepE8 == nil, fee.modelKeepE8 > 0, !expected.isZero else { return nil }
        let whole = BigUInt(100_000_000)
        let gross = expected * whole / BigUInt(fee.modelKeepE8)
        guard !gross.isZero, let keep = (min(received, gross) * whole / gross).uint64, keep > fee.modelKeepE8 else { return nil }
        fee.estimateKeepE8 = min(keep, 100_000_000)
        return fee
    }

    /// A segunda tentativa da trava do minimo frouxo nao saiu por causa do minimo: frouxa de novo, ou abaixo do minimo subido.
    static func looseRetryMissed(_ error: any Error) -> Bool {
        if error is EVMLooseMinimum { return true }
        switch error as? EVMEngineFailure {
        case .priceMoved?, .belowAcceptedMinimum?: return true
        default: return false
        }
    }

    /// As pernas recotadas, validadas e simuladas, com as rotas de reserva quando a escolhida falha (`rerouted`).
    func plannedOnce(_ legs: [(provider: TradeProvider, amountIn: BigUInt, shareBps: Int)], request: TradeRequest, quote: TradeQuote,
                 context: EVMTradeContext, market: EVMTradeMarket, riskConfirmed: Bool) async throws -> SigningPlan {
        var suspectedLoss: EVMUnmeasuredTransferFee?
        let intent = context.intent
        do {
            do {
                return try await planLegs(legs, request: request, quote: quote, context: context, market: market, riskConfirmed: riskConfirmed)
            } catch let shortfall as EVMSimulationShortfall {
                // B2: a rota escolhida falhou na conferencia da simulacao com uma perda que pode ser taxa do token. As
                // alternativas decidem: a mesma perda numa delas, taxa do token; senao, o comportamento de sempre (a
                // alternativa que passa executa, e o provedor e punido).
                suspectedLoss = shortfall.suspected
                throw shortfall.underlying
            }
        } catch is EVMTightMinimumFailure where legs.count == 1 {
            // A simulacao recusou a troca com o minimo mostrado mais apertado que a tolerancia do dono: o preco caiu desde a
            // cotacao e ja nao entrega o que a tela mostrou. Nao e falha do provedor (nao conta no disjuntor nem o tira do
            // par). As alternativas ainda sao tentadas, presas ao mesmo minimo; sem nenhuma, a tela diz que o preco mudou.
            return try await rerouted(.simulationFailed(legs[0].provider), excluding: [legs[0].provider],
                                      otherwise: quote.unanchored ? EVMEngineFailure.belowAcceptedMinimum : EVMEngineFailure.priceMoved,
                                      belowShown: nil, amountIn: legs[0].amountIn, suspected: suspectedLoss,
                                      request: request, quote: quote, context: context, market: market, riskConfirmed: riskConfirmed)
        } catch is EVMTightMinimumFailure {
            // Numa divisao, a perna que ja nao entrega a parte dela do minimo mostrado: o preco mudou.
            throw quote.unanchored ? EVMEngineFailure.belowAcceptedMinimum : EVMEngineFailure.priceMoved
        } catch let refusal as TradeRefusal where legs.count == 1 && Self.failedInSimulation(refusal) {
            // O provedor escolhido montou uma troca que a simulacao recusou (a De¹ na Base, que
            // promete e nao entrega, visto ao vivo em 17/10/2026). Em vez de parar no erro, as
            // alternativas da mesma rodada, na ordem: cada uma recotada, validada, simulada em
            // duas fontes e presa ao minimo que a tela mostrou. A revisao diz qual executa.
            // Sem alternativa que alcance o minimo mostrado, a tela diz o que houve: a rota nao passou na simulacao. Antes
            // dizia que o preco mudou, que nao era a verdade.
            let plan = try await rerouted(.simulationFailed(legs[0].provider), excluding: [legs[0].provider], otherwise: refusal,
                                          belowShown: SendEngineError.message(Self.failedSimulationNow(legs[0].provider)), amountIn: legs[0].amountIn,
                                          commonCause: refusal, suspected: suspectedLoss,
                                          request: request, quote: quote, context: context, market: market, riskConfirmed: riskConfirmed)
            // So aqui o provedor e punido: outra rota passou na simulacao com o mesmo estado, entao a falha era da rota dele.
            // Conta uma falha no disjuntor e fica fora das proximas rodadas deste par por alguns minutos
            // (`TradeAggregator.pairBench`): cotar de novo nao traz a mesma rota que acabou de falhar. Quando nenhuma passa
            // (o token comprado cobra taxa na transferencia, esta pausado, o estado e o do dono), ninguem e punido: antes o
            // provedor saia do par e, em tres vezes, de todos os pares, por um erro que nao era dele.
            await services.aggregator.reportFailure(legs[0].provider)
            await services.aggregator.benchForPair(legs[0].provider, intent: intent)
            return plan
        } catch let failure as EVMRouterPinFailure {
            // O contrato atras do router de uma perna nao e o fixado (o provedor trocou a faceta ou a implementacao depois
            // desta versao). Nada e assinado para ele; a troca inteira vai pela proxima cotacao da rodada, recotada,
            // validada, simulada e presa ao minimo que a tela mostrou, e o provedor conta uma falha. A revisao diz qual
            // executa. Sem alternativa que passe, a recusa de sempre.
            await services.aggregator.reportFailure(failure.provider)
            return try await rerouted(.routerPinFailed(failure.provider), excluding: [failure.provider], otherwise: failure.refusal,
                                      belowShown: EVMEngineFailure.priceMoved, amountIn: intent.amountIn, request: request, quote: quote, context: context, market: market,
                                      riskConfirmed: riskConfirmed)
        } catch let failure as EVMSplitSequenceFailure {
            // A divisao nao se sustenta em sequencia (a segunda perna, depois da primeira,
            // receberia menos que o garantido dela). Vale a troca inteira por um provedor so,
            // na ordem do ranking: recotada, validada, simulada e presa ao minimo que a tela
            // mostrou. A revisao diz qual executa.
            return try await rerouted(.splitInterfered(legs.map(\.provider)), excluding: [], otherwise: failure.refusal,
                                      belowShown: EVMEngineFailure.priceMoved, amountIn: intent.amountIn,
                                      request: request, quote: quote, context: context, market: market, riskConfirmed: riskConfirmed)
        }
    }

    /// A troca inteira pela primeira alternativa da rodada que passa, na ordem: recotada, validada, simulada em duas fontes e
    /// presa ao minimo que a tela mostrou (`planLegs`). A revisao diz qual executa e por que. Sem nenhuma: se alguma so nao
    /// passou por nao alcancar o minimo mostrado, `belowShown` (o que a tela diz nesse caso; `nil`: o mesmo que `refusal`);
    /// senao, `refusal`, a recusa da rota que o dono viu. Na cotacao sem comparacao fica sempre `refusal`: la o minimo e o
    /// que o dono aceitou na caixa, e dizer que ele caiu seria falar do aceite, quando o que falhou foi a rota.
    func rerouted(
        _ reason: TradeReroute, excluding excluded: Set<TradeProvider>, otherwise refusal: any Error, belowShown: (any Error)?, amountIn: BigUInt,
        commonCause: TradeRefusal? = nil, suspected: EVMUnmeasuredTransferFee? = nil,
        request: TradeRequest, quote: TradeQuote, context: EVMTradeContext, market: EVMTradeMarket, riskConfirmed: Bool
    ) async throws -> SigningPlan {
        var belowShownMinimum = false
        // As alternativas que tambem falharam na simulacao, e as que pararam por outro motivo (`commonCause`).
        var simulationRefusals = [TradeRefusal]()
        var otherStops = 0
        for alternative in quote.alternatives {
            guard let provider = EVMTradeQuoteMapping.provider(named: alternative.provider), !excluded.contains(provider),
                  !request.signsOnColdDevice || TradeRequest.coldProviders(on: chain).contains(provider) else { continue }
            do {
                let plan = try await planLegs([(provider, amountIn, 10_000)], request: request, quote: quote, context: context,
                                              market: market, riskConfirmed: riskConfirmed)
                return TradePlanner.rerouted(plan, reason, to: provider)
            } catch let shortfall as EVMSimulationShortfall {
                // B2: a alternativa tambem falhou na conferencia com uma perda suspeita. A mesma perda da rota escolhida
                // (`sameLoss`): e do token, nao de um provedor, e vale a MENOR das duas. Outra perda: conta como a recusa dela.
                if let suspected, let bps = Self.sameLoss(suspected.bps, shortfall.suspected.bps) {
                    throw EVMUnmeasuredTransferFee(token: suspected.token, bps: bps)
                }
                if shortfall.underlying is EVMTightMinimumFailure {
                    if !quote.unanchored { belowShownMinimum = true }
                } else if let refusal = shortfall.underlying as? TradeRefusal {
                    simulationRefusals.append(refusal)
                } else {
                    otherStops += 1
                }
            } catch EVMEngineFailure.priceMoved {
                belowShownMinimum = true
            } catch is EVMTightMinimumFailure {
                // A alternativa alcanca o minimo mostrado na recotacao, mas nao na simulacao: tambem e o minimo.
                if !quote.unanchored { belowShownMinimum = true }
            } catch let refusal as TradeRefusal where Self.failedInSimulation(refusal) {
                simulationRefusals.append(refusal)
            } catch let found as EVMUnmeasuredTransferFee {
                // C1: a taxa achada numa alternativa vale para o token, nao para a rota.
                throw found
            } catch {
                otherStops += 1
            }
        }
        if belowShownMinimum, let belowShown { throw belowShown }
        // A rota escolhida e todas as alternativas falharam na simulacao pelo mesmo motivo: o motivo e do token ou do
        // estado, nao de um provedor, e a tela diz isso.
        if let commonCause, !simulationRefusals.isEmpty, otherStops == 0,
           let text = Self.commonSimulationCause([commonCause] + simulationRefusals) {
            throw SendEngineError.message(text)
        }
        throw refusal
    }

    /// O motivo comum de varias recusas da simulacao, em texto de tela; `nil` quando nao sao do mesmo tipo.
    static func commonSimulationCause(_ refusals: [TradeRefusal]) -> String? {
        guard !refusals.isEmpty else { return nil }
        let tooLittle = refusals.allSatisfy { if case .simulationReceivedTooLittle = $0 { true } else { false } }
        if tooLittle {
            return kitText("Nenhuma rota entregou o prometido na simulação. O token pode cobrar taxa na compra ou na venda. Atualize a cotação: a carteira mede a taxa e mostra o valor que chega.")
        }
        let reverted = refusals.allSatisfy {
            switch $0 {
            case .simulationFailed, .simulationBelowMinimum: true
            default: false
            }
        }
        if reverted {
            return kitText("Esta troca falha na simulação por todas as rotas. O token pode estar pausado ou bloquear a venda. Nada foi assinado.")
        }
        return nil
    }

    /// A rota que a tela mostrou nao passou na simulacao, e nenhuma outra alcanca o minimo mostrado.
    static func failedSimulationNow(_ provider: TradeProvider) -> String {
        kitText("A \(provider.displayName) não passou na simulação agora. Atualize a cotação.")
    }

    /// A simulacao recusou a troca de uma perna cujo minimo mostrado esta mais apertado que a tolerancia do dono
    /// (`ValidatedTradeQuote.shownMinimumBinds`): o preco caiu desde a cotacao, e a troca ja nao entrega o que a tela mostrou.
    /// C1 (M2 ii): a simulacao do dono entregou menos que o esperado da recotacao, alem de max(50 bps, metade da tolerancia), numa
/// rota de quem nao executa token com taxa (`TradeProvider.executesTransferFeeTokens`), com um token que passa pela sonda e
/// sem taxa medida: `bps` e a diferenca medida, `token` o comprado (ou, sem ele, o vendido).
struct EVMUnmeasuredTransferFee: Error {
    /// `nil`: os dois tokens passam pela sonda, e a perda nao e atribuida a nenhum.
    let token: EVMAddress?
    let bps: UInt32
}

/// B2 (revisao final de 08/12/2026): a rota falhou na conferencia da simulacao (`underlying`: a recusa, ou o minimo apertado) e
/// a simulacao mostrou uma perda que pode ser taxa do token (`suspected`). Sozinha nao decide nada: so vira taxa do token
/// quando outra rota mostra a mesma perda (`EVMTradeEngine.rerouted`).
struct EVMSimulationShortfall: Error {
    let underlying: any Error
    let suspected: EVMUnmeasuredTransferFee
}

/// A1: o garantido da calldata ficou mais frouxo que "recebido simulado menos a tolerancia do dono" (`TradeSimulationReceipt`).
struct EVMLooseMinimum: Error {
    let provider: TradeProvider
    let target: BigUInt
    /// O recebido simulado (o maior entre fontes que fecham) e o estimado da recotacao, para medir quanto do estimado do
    /// provedor chega de fato (`simulatedKeep`).
    let received: BigUInt
    let expected: BigUInt
}

struct EVMTightMinimumFailure: Error {
        let provider: TradeProvider
        let refusal: TradeRefusal
    }

    /// A recusa da simulacao que um minimo apertado explica: a troca reverteria, ou entregaria menos que o minimo.
    static func failedForMinimum(_ refusal: TradeRefusal) -> Bool {
        switch refusal {
        case .simulationFailed, .simulationBelowMinimum, .simulationReceivedTooLittle: return true
        default: return false
        }
    }

    /// A divisao que falhou na simulacao em sequencia, com a recusa da perna.
    struct EVMSplitSequenceFailure: Error {
        let refusal: TradeRefusal
    }

    /// A recusa e da simulacao (a troca montada nao faria o que diz), nao da falta dela.
    static func failedInSimulation(_ refusal: TradeRefusal) -> Bool {
        switch refusal {
        case .simulationFailed, .simulationBelowMinimum, .simulationShape, .simulationSpentTooMuch, .simulationReceivedTooLittle,
             .simulationUnexpectedTransfer, .simulationUnexpectedApproval, .simulationLeftAtRouter, .simulationAllowanceLeft:
            return true
        default:
            return false
        }
    }

    /// O router de uma perna sem codigo, ou com faceta ou implementacao diferente da fixada. `provider`: de quem.
    struct EVMRouterPinFailure: Error {
        let provider: TradeProvider
        let refusal: TradeRefusal
    }

    /// A recusa e do contrato atras do router (sem codigo, pin sem leitura ou diferente do fixado): nada e assinado para
    /// ele, e a troca pode ir por outra rota.
    static func failedRouterPin(_ refusal: TradeRefusal) -> Bool {
        switch refusal {
        case .routerHasNoCode, .routerPinMissing, .routerPinMismatch: return true
        default: return false
        }
    }

    /// Recota e planeja as pernas: o garantido novo preso ao que a tela mostrou, e uma perna
    /// depois da outra.
    func planLegs(
        _ legs: [(provider: TradeProvider, amountIn: BigUInt, shareBps: Int)], request: TradeRequest, quote: TradeQuote,
        context: EVMTradeContext, market: EVMTradeMarket, riskConfirmed: Bool
    ) async throws -> SigningPlan {
        let intent = context.intent
        // Cada perna leva, como minimo da transacao, o minimo que a tela mostrou (numa divisao, a parte dela), e nao um minimo
        // recalculado da recotacao: o numero que o dono viu ja inclui a tolerancia dele, e o preco oscila para os dois lados
        // entre a cotacao e o plano. Recalculado, o minimo novo caia abaixo do mostrado em perto de metade das trocas, e o
        // motor recusava com "O preco mudou" (visto no aparelho do dono em 07/12/2026, USDC por SHIB na Ethereum). Agora so
        // recusa quando a recotacao nem espera entregar o minimo mostrado, ou quando o provedor nao consegue garanti-lo.
        let shown = Self.shownMinimums(of: quote, legs: legs)
        let requoted: [EVMTradeLeg]
        do {
            requoted = try await requote(legs, shownMinimums: shown, intent: intent, market: market)
        } catch is TradeShownMinimumMiss {
            throw quote.unanchored ? EVMEngineFailure.belowAcceptedMinimum : EVMEngineFailure.priceMoved
        }

        // A folga: com o minimo mostrado valendo e a recotacao esperando so um fio acima dele, a transacao iria com
        // tolerancia perto de zero e reverteria na rede (fora da Ethereum, com a taxa paga). Abaixo do piso
        // (`TradeIntent.shownMinimumLeavesRoom`), o plano nao sai: a tela pede outra cotacao. Vale para os routers locais,
        // que gravam o minimo direto, e para os provedores por API (a segunda trava do `pinTolerance`).
        guard requoted.allSatisfy({ $0.quote.intent.shownMinimumLeavesRoom(forExpected: $0.quote.expectedOut) }) else {
            throw quote.unanchored ? EVMEngineFailure.belowAcceptedMinimum : EVMEngineFailure.priceMoved
        }

        // O desvio da recotacao contra a referencia lida agora: tem de caber no aceite do dono (a mesma faixa, no maximo 1
        // ponto pior). Sem aceite, a recotacao que passou a pedir aviso nao vira plano: a tela recota e mostra o aviso.
        let gap = requoted.compactMap(\.quote.assessment.oracleDeviationBps).max()
        guard TradeMarketGap.covers(accepted: request.acceptedBelowMarketBps, current: gap) else { throw EVMEngineFailure.belowMarketChanged }
        // O impacto da recotacao (o maior entre as pernas, como a cotacao mostra) tambem tem de caber no aceite do dono na faixa
        // vermelha (decisao do dono em 09/12/2026): sem aceite, ou mais de 1 ponto pior que o aceito, nao vira plano.
        let impact = requoted.compactMap(\.quote.assessment.priceImpactBps).max()
        guard TradeImpactGap.covers(accepted: request.acceptedPriceImpactBps, current: impact) else { throw EVMEngineFailure.riskIncreased }

        // A segunda trava: o garantido decodificado, somado, nunca abaixo do minimo que a tela mostrou. E o mesmo numero que
        // a tela confere no plano (`PlanIntentCheck.trade` com `TradeQuote.minimumOut`).
        let guaranteed = requoted.reduce(BigUInt()) { $0 + $1.quote.guaranteedOut }
        let floor = quote.minimumOut
        guard guaranteed >= floor else { throw quote.unanchored ? EVMEngineFailure.belowAcceptedMinimum : EVMEngineFailure.priceMoved }

        // Uma perna depois da outra: nonce, saldo nativo e saldo do token vendido seguem de
        // uma para a proxima, porque todas vao ser assinadas agora e executadas em sequencia.
        // Cada plano leva o instante em que foi montado, depois da recotacao e da leitura:
        // o prazo de 60 s conta dali, e a cotacao recem-validada nunca parece "do futuro".
        // O nonce de cada perna: a fila local do app e, depois da primeira, as transacoes
        // das pernas anteriores, que entram na conta como em transito.
        var plans = [SigningPlan]()
        var nextNonce: UInt64?
        var plannedAhead: UInt64 = 0
        var spentNative = BigUInt()
        var spentSell = BigUInt()
        var simulationLegs = [TradeSimulationLeg]()
        for (index, leg) in requoted.enumerated() {
            let fetched = try await services.chainState.read(for: leg.quote, localNextNonce: nextNonce ?? request.nonceQueue?.nextNonce)
            simulationLegs.append(TradeSimulationLeg(
                quote: leg.quote,
                request: TradePlanner.simulationRequest(for: leg.quote, currentAllowance: fetched.sellToken?.allowance, permit2: fetched.permit2)
            ))
            // C1 (M2 ii): o token cobra uma taxa que a sonda nao mediu (so em outro par, ou sem par de referencia), e a rota e de
            // quem nao executa token com taxa. A diferenca medida vira a taxa da cotacao seguinte (so os que executam disputam).
            // M1: so com duas fontes de simulacao diferentes fechando entre si (`TradeSimulationReceipt.received`), e pelo
            // MAIOR recebido; uma fonte sozinha nao decide nada aqui.
            // B2 (revisao final de 08/12/2026): a perda so vira "taxa do token" DEPOIS de a conferencia da simulacao passar
            // (`planSwap`, abaixo). Antes era lancada aqui, antes dela: o provedor que promete e nao entrega (o recebido abaixo
            // do garantido dele) virava taxa do token por 30 minutos, e ninguem era punido. Agora, com a conferencia
            // recusando, a recusa segue com a perda como suspeita (`EVMSimulationShortfall`): as alternativas sao tentadas, e
            // so quando uma delas mostra a mesma perda ela vale como taxa do token.
            let suspected = requoted.count == 1 ? Self.unmeasuredFee(fetched.simulations, request: simulationLegs[index].request,
                                                                     quote: leg.quote, context: context, chain: chain) : nil
            let read = fetched.replacingNetwork(fetched.network.applying(request.nonceQueue, plannedNext: nextNonce, plannedAhead: plannedAhead))
            let state = Self.remaining(read, spentNative: spentNative, spentSell: spentSell)
            let step = requoted.count > 1 ? TradeSplitStep(index: index, count: requoted.count, shareBps: leg.shareBps) : nil
            let plan: SigningPlan
            do {
                plan = try TradePlanner.planSwap(
                    walletID: request.walletID, account: context.account, quote: leg.quote, state: Self.privateRouteTip(state),
                    riskConfirmed: riskConfirmed, split: step, speed: Self.swapSpeed(chain), now: services.now()
                )
            } catch let refusal as TradeRefusal where Self.failedRouterPin(refusal) {
                throw EVMRouterPinFailure(provider: leg.quote.provider, refusal: refusal)
            } catch let refusal as TradeRefusal where leg.quote.shownMinimumBinds && Self.failedForMinimum(refusal) {
                let tight = EVMTightMinimumFailure(provider: leg.quote.provider, refusal: refusal)
                if let suspected { throw EVMSimulationShortfall(underlying: tight, suspected: suspected) }
                throw tight
            } catch let refusal as TradeRefusal where suspected != nil && Self.failedInSimulation(refusal) {
                throw EVMSimulationShortfall(underlying: refusal, suspected: suspected!)
            }
            // A conferencia passou (o recebido cobre o garantido) e a perda contra o esperado passa do limiar: a taxa do token.
            if let suspected { throw suspected }
            // A1 (revisao final de 08/12/2026): o minimo da calldata nunca mais frouxo que "recebido simulado menos a tolerancia do
            // DONO", seja qual for o modelo da taxa do token do provedor, a taxa medida, ou o router isento. Frouxo: a calldata
            // e pedida de novo com o minimo nesse alvo (`planned`), ou a rota e recusada.
            // M1: o recebido e o MAIOR entre fontes que fecham (10 bps); sem fecharem, nada e decidido e o plano nao sai
            // (recusa por leitura). Na divisao a trava vale sobre a soma, depois da simulacao em sequencia (M2).
            if requoted.count == 1 {
                guard let received = TradeSimulationReceipt.received(fetched.simulations, request: simulationLegs[index].request, quote: leg.quote)
                else { throw TradeRefusal.simulationUnavailable }
                let target = TradeSimulationReceipt.target(received: received, intent: leg.quote.intent)
                if TradeSimulationReceipt.isLoose(guaranteed: leg.quote.guaranteedOut, target: target) {
                    throw EVMLooseMinimum(provider: leg.quote.provider, target: target, received: received, expected: leg.quote.expectedOut)
                }
            }
            let transactions = plan.transactions.compactMap { $0 as? EVMTransaction }
            guard transactions.count == plan.transactions.count, let last = transactions.last else { throw EVMEngineFailure.batchMismatch }
            nextNonce = last.nonce + 1
            plannedAhead += UInt64(transactions.count)
            spentNative = spentNative + Self.maximumNativeCost(transactions, state: state)
            if !intent.sell.isNative { spentSell = spentSell + leg.quote.intent.amountIn }
            plans.append(plan)
        }
        // B6 (revisao final de 08/12/2026): a REVISAO, onde o dono assina (e de onde o plano vai para a Escalibur Cold),
        // repete o aviso de abaixo do preco de mercado, com o desvio medido na recotacao deste plano e, acima de 15%, a perda
        // em unidades do comprado. Antes o aviso ficava so no formulario.
        let warning: [PlanReview.Warning] = (Self.sandwichExposed(chain) ? [.publicMempool] : [])
            + Self.belowMarketWarning(deviationBps: gap, expectedOut: requoted.reduce(BigUInt()) { $0 + $1.quote.expectedOut })
        guard plans.count > 1 else { return plans[0].addingWarnings(warning) }

        // Cada perna passou pela simulacao sozinha; agora todas em sequencia, num bloco so,
        // como vao executar (`TradeSimulationSequence`). Uma perna que nao se sustenta depois
        // das anteriores derruba a divisao.
        do {
            let simulations = try await services.chainState.simulateSequence(simulationLegs)
            try TradeSimulationSequence.verify(simulations, legs: simulationLegs)
            // M2 (fecho de 08/12/2026): a trava do minimo frouxo na divisao, sobre a soma. O recebido de cada perna somado, em
            // fontes que fecham; a soma dos garantidos mais frouxa que "recebido menos a tolerancia do dono" derruba a divisao,
            // e a troca cai na rota unica, que tem a trava inteira. Sem fontes fechando, o mesmo.
            guard let received = TradeSimulationReceipt.receivedInSequence(simulations, legs: simulationLegs),
                  !TradeSimulationReceipt.isLoose(guaranteed: guaranteed, target: TradeSimulationReceipt.target(received: received, intent: intent))
            else { throw EVMSplitSequenceFailure(refusal: .simulationReceivedTooLittle(found: guaranteed, required: floor)) }
        } catch let refusal as TradeRefusal where Self.failedInSimulation(refusal) {
            throw EVMSplitSequenceFailure(refusal: refusal)
        }
        // A revisao da divisao e escrita pelo compositor de EscaliburChains, a partir das
        // pernas e das cotacoes validadas; o motor nao escreve titulo nem linha.
        return try TradePlanner.combineSplit(plans, quotes: requoted.map(\.quote)).addingWarnings(warning)
    }

    /// O aviso da revisao para o plano abaixo do preco de mercado: na faixa do aviso (acima de 5%), a porcentagem; na
    /// vermelha (acima de 15%), tambem a perda contra a referencia, em unidades do token comprado.
    /// O mesmo das outras redes (`TradeMarketGap.reviewWarnings`).
    static func belowMarketWarning(deviationBps: Int?, expectedOut: BigUInt) -> [PlanReview.Warning] {
        TradeMarketGap.reviewWarnings(deviationBps: deviationBps, expectedOut: expectedOut)
    }

    /// Token fora da lista (o que a carteira tem, ou a moeda adicionada): as casas que a
    /// tela usou para o valor tem de ser as da rede agora, em dois provedores. O minimo
    /// garantido e em unidades cruas e nao depende delas; o valor digitado e o que a tela
    /// mostra, sim.
    func checkUnlistedDecimals(_ assets: [Asset]) async throws {
        // Os ativos ao mesmo tempo (09/12/2026), com o erro de antes: o do primeiro na ordem (`OrderedReads`).
        let wanted: [(address: EVMAddress, decimals: Int)] = assets.compactMap { asset in
            guard asset.origin != nil, case .token(let contract) = asset.kind, let address = try? EVMAddress(contract) else { return nil }
            return (address, asset.decimals)
        }
        let reader = services.reader, chain = self.chain
        _ = try await OrderedReads.run(count: wanted.count, width: wanted.count) { index in
            let onChain = try await reader.tokenDecimals(chain: chain, contract: wanted[index].address)
            guard onChain == wanted[index].decimals else { throw EVMEngineFailure.unlistedDecimalsChanged }
        }
    }

    /// As pernas da cotacao mostrada: provedor conhecido, sem repeticao, valores que
    /// somam exatamente o total.
    static func legs(of quote: TradeQuote, total: BigUInt) throws -> [(provider: TradeProvider, amountIn: BigUInt, shareBps: Int)] {
        guard !quote.legs.isEmpty, quote.legs.count <= TradeSplitOptimizer.maxProviders else { throw EVMEngineFailure.quoteMismatch }
        var out = [(provider: TradeProvider, amountIn: BigUInt, shareBps: Int)]()
        var sum = BigUInt()
        for leg in quote.legs {
            guard let provider = EVMTradeQuoteMapping.provider(named: leg.provider), !leg.amountIn.isZero,
                  !out.contains(where: { $0.provider == provider }) else { throw EVMEngineFailure.quoteMismatch }
            sum = sum + leg.amountIn
            let share = (leg.amountIn * BigUInt(10_000) / total).uint64.map(Int.init) ?? 0
            out.append((provider, leg.amountIn, share))
        }
        guard sum == total else { throw EVMEngineFailure.quoteMismatch }
        return out
    }

    /// O minimo mostrado de cada perna: o da cotacao inteiro quando ha uma so; numa divisao, a parte que a cotacao gravou
    /// para cada uma (`TradeQuote.Leg.minimumOut`) ou, sem ela, a proporcao do que a tela esperava de cada perna, com o
    /// resto na ultima. A soma e sempre exatamente o minimo mostrado.
    static func shownMinimums(of quote: TradeQuote, legs: [(provider: TradeProvider, amountIn: BigUInt, shareBps: Int)]) -> [BigUInt] {
        guard legs.count > 1 else { return [quote.minimumOut] }
        let shown = legs.map { leg in
            quote.legs.first { EVMTradeQuoteMapping.provider(named: $0.provider) == leg.provider && $0.amountIn == leg.amountIn }
        }
        // A parte que a cotacao gravou para cada perna (o garantido dela na rodada), quando soma o minimo mostrado.
        let recorded = shown.compactMap { $0?.minimumOut }
        if recorded.count == legs.count, recorded.reduce(BigUInt(), { $0 + $1 }) == quote.minimumOut { return recorded }
        let expected = shown.map { $0?.expectedOut ?? 0 }
        let total = expected.reduce(BigUInt()) { $0 + $1 }
        var out = [BigUInt]()
        var assigned = BigUInt()
        for index in legs.indices {
            // Sem o esperado de cada perna (cotacao de outra forma), a proporcao e a do valor vendido.
            let part = index == legs.count - 1 ? (quote.minimumOut.subtractingReportingUnderflow(assigned) ?? 0)
                : total.isZero ? quote.minimumOut * BigUInt(UInt64(legs[index].shareBps)) / BigUInt(10_000) : quote.minimumOut * expected[index] / total
            assigned = assigned + part
            out.append(part)
        }
        return out
    }

    func requote(
        _ legs: [(provider: TradeProvider, amountIn: BigUInt, shareBps: Int)], shownMinimums: [BigUInt], intent: TradeIntent, market: EVMTradeMarket
    ) async throws -> [EVMTradeLeg] {
        let aggregator = services.aggregator
        guard shownMinimums.count == legs.count else { throw EVMEngineFailure.quoteMismatch }
        return try await withThrowingTaskGroup(of: (Int, ValidatedTradeQuote).self) { group in
            for (index, leg) in legs.enumerated() {
                var legIntent = legs.count == 1 ? intent : try intent.withAmount(leg.amountIn)
                legIntent.shownMinimumOut = shownMinimums[index]
                let pinned = legIntent
                group.addTask {
                    (index, try await aggregator.requote(leg.provider, intent: pinned, market: market.reference.portion(leg.amountIn, of: intent.amountIn),
                                                         gasPriceWei: market.gasPriceWei))
                }
            }
            var found = [Int: ValidatedTradeQuote]()
            for try await (index, quote) in group { found[index] = quote }
            return try legs.indices.map { index in
                guard let quote = found[index] else { throw EVMEngineFailure.quoteMismatch }
                return EVMTradeLeg(quote: quote, shareBps: legs[index].shareBps)
            }
        }
    }

    /// O estado de uma perna com o que as pernas anteriores ja comprometem: o saldo nativo
    /// menos a taxa maxima e o valor delas, e o saldo do token vendido menos o que elas
    /// vendem. O planejador recusa se o que sobra nao cobre esta perna.
    static func remaining(_ state: TradeChainState, spentNative: BigUInt, spentSell: BigUInt) -> TradeChainState {
        guard !spentNative.isZero || !spentSell.isZero else { return state }
        let network = state.network
        let adjusted = EVMNetworkState(
            chain: network.chain, pendingNonces: network.pendingNonces, localNextNonce: network.localNextNonce,
            localPendingCount: network.localPendingCount, baseFeePerGas: network.baseFeePerGas, priorityFees: network.priorityFees, gasEstimate: network.gasEstimate,
            l1DataFee: network.l1DataFee, nativeBalance: network.nativeBalance.subtractingReportingUnderflow(spentNative) ?? 0,
            destinationHasCode: network.destinationHasCode
        )
        let token = state.sellToken.map {
            EVMTokenState(contractHasCode: $0.contractHasCode, balance: $0.balance.subtractingReportingUnderflow(spentSell) ?? 0, allowance: $0.allowance)
        }
        return TradeChainState(
            network: adjusted, sellToken: token, routerHasCode: state.routerHasCode, routerPin: state.routerPin,
            simulations: state.simulations, approveL1DataFee: state.approveL1DataFee, swapL1DataFee: state.swapL1DataFee,
            approveL1Gas: state.approveL1Gas, swapL1Gas: state.swapL1Gas,
            permit2: state.permit2, permit2L1DataFee: state.permit2L1DataFee, permit2L1Gas: state.permit2L1Gas
        )
    }

    /// O maximo que as transacoes de uma perna tiram do saldo nativo: gas maximo, valor e
    /// taxa L1 de cada uma (a autorizacao antes, a troca por ultimo).
    static func maximumNativeCost(_ transactions: [EVMTransaction], state: TradeChainState) -> BigUInt {
        var total = BigUInt()
        for (index, transaction) in transactions.enumerated() {
            let l1 = index == transactions.count - 1 ? state.swapL1DataFee
                : (transaction.to == EIP712ValidatedMessage.permit2 ? state.permit2L1DataFee : state.approveL1DataFee)
            total = total + transaction.maxExecutionCost + transaction.value + (l1 ?? 0)
        }
        return total
    }

    // MARK: Ordem limite

    public func planLimitOrder(_ request: LimitOrderRequest) async throws -> SigningPlan {
        do {
            // A antiga da CoW cancelada fora da cadeia (14/12/2026) continua assinada e valida no contrato ate o prazo: so uma
            // ordem nova que tambem vai a CoW (so CoW, ou nas duas) a substitui, e a autorizacao exata ao VaultRelayer e o teto
            // das duas juntas. Trocada so por uma da 1inch, nada limitaria a antiga: recusa.
            if request.replacingCoWCancel?.isOffchain == true, request.venue == .oneInch || request.signsOnColdDevice {
                throw EVMEngineFailure.batchMismatch
            }
            // Pentest de 15/12/2026, A3: a gemea na CoW de uma ordem da 1inch, no lugar de uma ordem da CoW com o mesmo prazo,
            // teria o mesmo UID da cancelada, e a CoW nunca o aceita de novo. Recusada antes de qualquer leitura (a tela confere
            // o mesmo antes de cancelar, `LimitTwinOffer.reusesCancelledUID`).
            if case .oneInch(let hash)? = request.twinOf, request.replacing != nil {
                let record = request.oneInchRecords.first { $0.orderHash == hash.lowercased() && $0.chainID == chain.id }
                if LimitTwinOffer.reusesCancelledUID(replacing: request.replacing, twinValidTo: record?.validTo) {
                    throw SendEngineError.message(LimitTwinOffer.sameAsCancelled)
                }
            }
            if let slot = request.replacingOneInchSlot {
                // A montagem nao espera: o bloco do cancelamento ainda nao definitivo e o mesmo que sem prova. A tela espera
                // antes (`CancellationWait.untilOneInchClosed`).
                // Re-auditoria de 16/12/2026, N1: a Escalibur Cold (`coldSignsOneInch`) espera o bloco definitivo, como na CoW. N5:
                // a montagem nunca grava a marca `proved`, e nao le a prova uma segunda vez pela politica de antes.
                let options = CancelProofOptions(strictFinality: request.signsOnColdDevice, stampProved: false)
                if try await requireOneInchClosed(slot: slot, account: request.account, cancel: request.replacingOneInchCancel,
                                                  options: options) == .waitingFinality {
                    throw SendEngineError.message(request.signsOnColdDevice ? CancellationWait.oneInchNotFinalStrict : CancellationWait.oneInchNotFinal)
                }
            }
            // Editando ou renovando uma ordem da CoW: a nova so e montada com a prova de que a antiga nao executou alem do que
            // a tela mostrava (pentest final de 07/12/2026). A tela espera antes (`CancellationWait.untilCoWCancelled`).
            if let replacing = request.replacing, replacing.hasPrefix("0x"), let uid = Hex.decode(replacing), uid.count == CoWProtocol.uidLength {
                let cancel = request.replacingCoWCancel.flatMap { $0.uid == uid ? $0 : nil }
                if try await requireCoWCancelled(cancel: cancel, account: request.account, shownSold: request.replacingShownSold,
                                                 options: CancelProofOptions(strictFinality: request.signsOnColdDevice, stampProved: false)) == .waitingFinality {
                    throw SendEngineError.message(request.signsOnColdDevice ? CancellationWait.cowNotFinalStrict : CancellationWait.cowNotFinal)
                }
            }
            // A gemea criada depois (`twinOf`): so uma ordem nova, no outro livro, numa rede com os dois, fora da fria.
            // "Renovar todas" na quente (14/12/2026, pedido do dono) relaxa duas recusas, e so estas:
            // - `batch` (o lote da quente; a fria continua recusada, `signsOnColdDevice`);
            // - a troca da metade do PROPRIO livro novo de um par: a gemea na 1inch de uma ordem da CoW pode substituir a antiga
            //   da 1inch do par (`replacingOneInchSlot`, com a prova lida logo acima), e a gemea na CoW de uma ordem da 1inch pode
            //   substituir a antiga da CoW do par (`replacing`, o UID, com a prova lida logo acima). A metade que FICA (o alvo)
            //   nunca e substituida: a gemea na CoW nunca vem com `replacingOneInchSlot`, e a da 1inch nunca com um UID da CoW em
            //   `replacing` (a antiga da CoW cancelada fora da cadeia so e trocada por uma nova da CoW).
            // Tudo o mais continua recusado: a segunda gemea de uma ordem que ja tem uma viva (o motor confere no livro e na rede,
            // `requireOpenCoWForTwin`, `requireOpenOneInchForTwin`), a fria, a rede sem os dois livros, o livro errado.
            if let target = request.twinOf {
                let venue: LimitOrderVenue
                let replacingAllowed: Bool
                switch target {
                case .cow:
                    venue = .oneInch
                    // A antiga da 1inch do par sai (prova acima, que exige a referencia do cancelamento); nada da CoW e
                    // substituido por esta (`replacing` vazio: o alvo da CoW fica).
                    let oneInchProof = request.replacingOneInchSlot == nil || request.replacingOneInchCancel != nil
                    replacingAllowed = request.replacing == nil && oneInchProof
                case .oneInch(let hash):
                    venue = .cow
                    // A antiga da CoW do par sai (prova acima, com a referencia do cancelamento do MESMO UID); a da 1inch e o
                    // alvo e fica (nenhuma faixa da 1inch e substituida).
                    let uid = request.replacing.flatMap { $0.hasPrefix("0x") ? Hex.decode($0) : nil }
                    let cowProof = request.replacing == nil
                        || (uid?.count == CoWProtocol.uidLength && request.replacingCoWCancel.map { $0.uid == uid } == true)
                    replacingAllowed = request.replacingOneInchSlot == nil && request.replacingOneInchCancel == nil && cowProof
                        && request.replacing?.lowercased() != hash.lowercased()
                }
                guard request.venue == venue, replacingAllowed, !request.signsOnColdDevice, OneInchProtocol.supportsDual(chain)
                else { throw EVMEngineFailure.batchMismatch }
                // A ordem da CoW com menos de 1 hora de prazo: a recusa certa antes de qualquer pergunta a um livro.
                if case .cow(let text) = target, let uid = Hex.decode(text), let validTo = CoWProtocol.validTo(ofUID: uid),
                   !CoWLimitOrderIntent.acceptsExactValidTo(validTo, now: services.limitClock()) {
                    throw SendEngineError.message(LimitTwinOffer.tooLate)
                }
            }
            // Antes de qualquer leitura do dono e de qualquer assinatura: os livros negociam este par? Antes, a recusa da CoW
            // so chegava depois de o dono assinar e pagar as autorizacoes, e nas duas a ordem da 1inch nem saia.
            let support = try await requireLimitSupport(request)
            if request.venue != .cow {
                let cowOffered = LimitOrderVenue.options(chain: chain, sell: request.sell, buy: request.buy, cold: request.coldWithoutOneInch,
                                                         support: support).contains(.cow)
                return try await makeOneInchOrder(request, cowOffered: cowOffered)
            }
            return try await makeLimitOrder(request).signingPlan
        } catch let refusal as TradeRefusedForSure {
            // O motivo da recusa certa chega a tela (15/12/2026), como no envio: antes virava o texto generico da ordem limite.
            throw SendEngineError.message(refusal.reason)
        } catch {
            let shown = EVMEngineMessages.userFacing(error, .limitOrder, chain: chain)
            // Vendendo a nativa sem saldo para a venda e as taxas: os numeros do planejador vao junto, para o "Max" descer.
            if let short = LimitNativeShortfall.from(error, sellsNative: request.sell.kind == .native, amountIn: request.amountIn,
                                                     message: shown.errorDescription ?? "") { throw short }
            throw shown
        }
    }

    /// O que os livros dizem do par (`LimitOrderPairSupport`), por leitura publica: uma cotacao a CoW com endereco sorteado
    /// e, so quando ela recusa o token, a sonda da taxa na transferencia (`TransferFeeProbe`), no comprado e no vendido.
    /// A CoW sem resposta, ou a rede sem CoW: `open`, e tudo segue como antes. Na duvida entre "a CoW recusa por outro
    /// motivo" e "taxa na transferencia" (sonda sem resposta), so o que e certo: a CoW recusa.
    /// Desde 15/12/2026: antes de tudo a lista do app (o token dela com taxa decide, sem rede), e o comprado fora da lista
    /// com a sonda sem resposta e `transferFeeUnchecked` (nenhum livro), nunca `cowRefuses` nem `open`. E o comprado fora
    /// da lista passa pela sonda diga a CoW o que disser: com a CoW cotando, a taxa medida (ou a sonda sem resposta) tira so a
    /// 1inch (`transferFeeCoWOnly`, `transferFeeUncheckedCoWOnly`); a sonda que nunca responde (a rede sem a v2 na carteira,
    /// o token sem par) tem o aviso dela, sem tentar de novo (`transferFeeUncheckable...`).
    public func limitOrderSupport(sell: Asset, buy: Asset, amountIn: BigUInt?) async -> LimitOrderPairSupport {
        await limitOrderSupportIfAnswered(sell: sell, buy: buy) ?? .open
    }

    /// O mesmo, com a falta de resposta da CoW dita (`nil`) em vez de virar `open`. E o que o Editar e o Renovar perguntam
    /// antes de cancelar a ordem antiga: sem resposta, a antiga nao e cancelada (a nova podia ser recusada depois, e o
    /// dono ficava sem ordem). A pergunta vai com UMA unidade do vendido, nunca com o valor digitado: a recusa do token
    /// vem antes de qualquer conta de preco, e o valor da ordem do dono nao precisa ir a CoW antes de ele decidir.
    /// A sonda sem resposta no comprado fora da lista nao e `nil` (15/12/2026): e `transferFeeUnchecked`, que nenhum livro
    /// aceita. Com `nil`, o lote ainda renovaria uma ordem so da 1inch (`RenewBatchPlanner`) e o motor a recusaria ao montar,
    /// com a antiga ja cancelada.
    public func limitOrderSupportIfAnswered(sell: Asset, buy: Asset) async -> LimitOrderPairSupport? {
        guard supportsLimitOrders, CoWProtocol.supports(chain),
              let sellAsset = try? EVMEngineSupport.resolve(sell, on: chain, allowUnlisted: true).tradeAsset(on: chain),
              let buyAsset = try? EVMEngineSupport.resolve(buy, on: chain, allowUnlisted: true).tradeAsset(on: chain),
              sellAsset != buyAsset, let sellToken = sellAsset.contract ?? CoWProtocol.wrappedNative(on: chain)?.contract
        else { return .open }
        // A lista do app primeiro, sem rede e igual para todo dono (15/12/2026): o token que ela marca com taxa em cada
        // transferencia (`TokenRegistry.transferFeeContracts`) decide, diga a CoW o que disser. Antes so a sonda decidia,
        // e a sonda sem resposta deixava a ordem de compra sair na 1inch, que nunca a executa.
        // So a taxa em toda transferencia (24/12/2026): a do BNBFROG, so no pool da DEX, nao impede os livros
        // (`TokenRegistry.poolOnlyFeeContracts`), e o par segue a resposta da CoW como os outros da lista.
        if let contract = buyAsset.contract, TokenRegistry.chargesFeeOnEveryTransfer(chainID: chain.id, contract: contract.checksummed) {
            return .transferFee
        }
        if let contract = sellAsset.contract, TokenRegistry.chargesFeeOnEveryTransfer(chainID: chain.id, contract: contract.checksummed) {
            return .transferFeeOnSell
        }
        let buyToken = buyAsset.contract ?? CoWProtocol.buyNativeToken
        let key = [chain.id, Hex.encode(sellToken.bytes), Hex.encode(buyToken.bytes)].joined(separator: "|")
        if let cached = await services.limitSupport.value(key) { return cached }
        let amount = BigUInt.power(of: 10, sellAsset.decimals)
        let answer = await services.cow.pairSupport(sellToken: sellToken, buyToken: buyToken, sellAmount: amount,
                                                    from: EVMTradeContext.randomAddress(), chain: chain)
        // A sonda em tres estados (15/12/2026): perde valor, chega inteiro, ou sem resposta (`nil`, tambem o erro de rede).
        func loses(_ token: EVMAddress?) async -> Bool? {
            guard let token else { return false }
            return await probe(token).loses
        }
        // A mesma sonda com o motivo de nao responder (`TransferFeeProbe.Answer`): a rede sem a sonda na carteira e conferida
        // aqui, sem pergunta a ninguem; o erro de rede e "sem resposta".
        func probe(_ token: EVMAddress) async -> TransferFeeProbe.Answer {
            guard TradeStateReader.transferProbeAvailable(on: chain) else { return .unavailableOnNetwork }
            return (try? await services.chainState.transferProbe(chain: chain, token: token)) ?? .unanswered
        }
        // O comprado fora da lista do app: so ele pede a resposta da sonda. Os da lista foram conferidos sem taxa.
        let unlistedBuy = buyAsset.contract.flatMap { TokenRegistry.find(chainID: chain.id, contract: $0.checksummed) == nil ? $0 : nil }
        // Sem livro nenhum porque a sonda nunca responde para este comprado (rede ou token).
        func uncheckable(_ answer: TransferFeeProbe.Answer) -> LimitOrderPairSupport {
            answer == .unavailableOnNetwork ? .transferFeeUncheckable : .transferFeeUncheckableToken
        }
        let support: LimitOrderPairSupport
        switch answer {
        case .unknown:
            // A CoW sem resposta: o de sempre (`nil`), menos para o comprado fora da lista, que passa pela sonda antes. Antes
            // ele saia "aberto", e a ordem que so a 1inch aceitava nunca executava com a taxa.
            // Pentest de 15/12/2026, L5: nada deste ramo e guardado (`LimitSupportCache`): sem a CoW, a resposta e so da sonda,
            // e guardada valia por dias para um par que a CoW talvez negocie (a pergunta seguinte, com a CoW respondendo, decide).
            guard let unlistedBuy else { return nil }
            let measured = await probe(unlistedBuy)
            switch measured {
            case .loses: return .transferFee
            case .intact: return nil
            case .unanswered: return .transferFeeUnchecked
            case .unavailableOnNetwork, .noPair: return uncheckable(measured)
            }
        case .supported:
            // A CoW cota. O comprado fora da lista passa pela sonda mesmo assim (15/12/2026): a 1inch nunca executa a ordem
            // de compra de um token com taxa, e a CoW sim. Os da lista seguem sem sonda.
            guard let unlistedBuy else { support = .open; break }
            let measured = await probe(unlistedBuy)
            switch measured {
            case .loses: support = .transferFeeCoWOnly
            case .intact: support = .open
            // Sem resposta agora: so a CoW, e nada guardado (a tela pergunta de novo).
            case .unanswered: return .transferFeeUncheckedCoWOnly
            case .unavailableOnNetwork, .noPair: support = .transferFeeUncheckableCoWOnly
            }
        case .unsupported:
            let buyAnswer: TransferFeeProbe.Answer? = if let contract = buyAsset.contract { await probe(contract) } else { nil }
            let buyLoses = buyAsset.contract == nil ? false : buyAnswer?.loses
            if buyLoses == true {
                support = .transferFee
            } else if let buyAnswer, buyAnswer.isPermanent, unlistedBuy != nil {
                // A sonda nunca responde para este comprado e a CoW recusa: nenhum livro, com o motivo (guardado).
                support = uncheckable(buyAnswer)
            } else if buyLoses == nil, unlistedBuy != nil {
                // Sem saber se o comprado cobra taxa: nenhum livro, e nada guardado (a proxima pergunta mede de novo).
                return .transferFeeUnchecked
            } else {
                let sellLoses = await loses(sellAsset.contract)
                if sellLoses == true {
                    support = .transferFeeOnSell
                } else if buyLoses == nil || sellLoses == nil {
                    // Alguma sonda sem resposta: a 1inch vale nos dois casos, mas nada e guardado, para o aviso da taxa no
                    // vendido aparecer na proxima pergunta que medir.
                    return .cowRefuses
                } else {
                    support = .cowRefuses
                }
            }
        }
        await services.limitSupport.store(support, key: key)
        return support
    }

    /// Recusa, antes de montar, a ordem que o livro pedido nao executa: qualquer livro com a CoW quando ela nao negocia o
    /// token, e todos quando o token comprado cobra taxa em cada transferencia. Editar e renovar tambem passam por aqui;
    /// cancelar, nunca.
    /// Devolve o que os livros disseram do par (15/12/2026: a falta de resposta da 1inch so sugere a CoW quando ela e opcao).
    @discardableResult
    func requireLimitSupport(_ request: LimitOrderRequest) async throws -> LimitOrderPairSupport {
        let support = await limitOrderSupport(sell: request.sell, buy: request.buy, amountIn: request.amountIn)
        guard support != .open else { return support }
        let offered = LimitOrderVenue.options(chain: chain, sell: request.sell, buy: request.buy, cold: request.coldWithoutOneInch, support: support)
        guard !offered.contains(request.venue) else { return support }
        throw SendEngineError.message(support.notice(oneInchOffered: offered.contains(.oneInch)) ?? Self.cowDoesNotTrade)
    }

    static let cowDoesNotTrade = kitText("A CoW não negocia este token. Use a troca imediata.")

    /// A ordem guardada (assinada, e a CoW disse que recusou) foi recusada pelo livro? Tres leituras publicas, todas tem de
    /// dizer sim: a CoW recusa o token do par agora (cotacao publica, endereco sorteado), e o livro nao tem a ordem em
    /// duas consultas espacadas (`GET /orders/{uid}` com 404). Qualquer duvida, `false`: ela continua contando como presa.
    ///
    /// As tres vem so da api.cow.fi, e nada aqui e garantia de que a ordem nao executa (M4, 08/12/2026): a assinatura
    /// vale ate o prazo. Por isso so a recusa da lista de bloqueio dela (`UnsupportedToken`) solta o saldo; a origem ou o
    /// destino que ela nao aceita e a transferencia que falha na simulacao dela mudam de uma hora para outra, e a ordem
    /// continua presa. A resposta vale 5 minutos (`SignedOrders.RefusedMemory`) e e perguntada de novo. A pergunta do par
    /// vai com uma unidade do vendido, e nao com o valor da ordem.
    public func bookRefusesForGood(_ order: OpenOrder) async -> Bool {
        guard order.sources == 0, order.chain.id == chain.id, CoWProtocol.supports(chain), order.id.hasPrefix("0x"),
              let uid = Hex.decode(order.id), uid.count == CoWProtocol.uidLength,
              let sell = Self.token(ofAssetID: order.sellAssetID, chain: chain, buying: false),
              let buy = Self.token(ofAssetID: order.buyAssetID, chain: chain, buying: true), !order.remainingSell.isZero
        else { return false }
        guard await services.cow.pairSupport(sellToken: sell, buyToken: buy, sellAmount: Self.probeUnit(ofAssetID: order.sellAssetID, chain: chain),
                                             from: EVMTradeContext.randomAddress(), chain: chain) == .unsupported(Self.denyListed)
        else { return false }
        guard await services.cow.orderAbsent(uid: uid, chain: chain) == true else { return false }
        // The pause is the engine's (`services.pause`: real in the app, none in the tests).
        guard (try? await services.pause(services.absentRecheck)) != nil else { return false }
        return await services.cow.orderAbsent(uid: uid, chain: chain) == true
    }

    /// A ordem nova de uma troca em curso existe? (Revisao final de 08/12/2026, M1 das ordens.) Por id:
    /// - UID da CoW (56 bytes, deste dono): `GET /orders/{uid}`. Qualquer resposta com a ordem, existe; 404, ausente;
    /// - hash da 1inch (32 bytes): a faixa da ordem na rede (do registro local) fechada de qualquer jeito, existe (alguem a
    ///   executou ou o dono a cancelou: ela foi usada). Aberta ou sem registro: a ordem pelo hash na API e, sem ela, a
    ///   lista das ordens do dono em todos os estados. Achada, existe; a lista respondida sem ela, ausente.
    /// Um existindo basta; todos ausentes, ausente; o resto, sem resposta. Nada aqui assina nem envia.
    public func orderPresence(ids: [String], account: DerivedAccount, oneInchRecords: [OneInchOrderRecord]) async -> OrderPresence {
        guard let owner = try? EVMEngineSupport.account(account, chain: chain).address, !ids.isEmpty else { return .unknown }
        var answers = [OrderPresence]()
        for id in ids {
            guard id.hasPrefix("0x"), let bytes = Hex.decode(id) else {
                answers.append(.unknown)
                continue
            }
            if bytes.count == CoWProtocol.uidLength {
                guard CoWProtocol.supports(chain), CoWProtocol.owner(ofUID: bytes) == owner else {
                    answers.append(.unknown)
                    continue
                }
                switch await services.cow.orderAbsent(uid: bytes, chain: chain) {
                case false?: return .exists
                case true?: answers.append(.absent)
                case nil: answers.append(.unknown)
                }
            } else if bytes.count == 32, OneInchProtocol.deployed(chain), let round = OrderPresenceRound.current {
                // Auditoria de 17/12/2026, H2: na leitura do bloco, a faixa na rede (do registro, ou da ordem que este processo
                // enviou) e UMA lista da 1inch do dono por rede para todas as ordens do bloco. A consulta pelo hash (uma chamada da
                // 1inch por ordem) so para a ordem fora da lista (auditoria 3, M-B: com a faixa aberta tambem). A lista cortada
                // (`OneInchOwnerListIncomplete`) e leitura sem resposta: `.unknown`.
                let hash = id.lowercased()
                var slot = oneInchRecords.first(where: { $0.orderHash == hash && $0.chainID == chain.id })?.slot
                if slot == nil, let sent = await services.pendingOneInch.sentOrder(hash: bytes, maker: owner) {
                    slot = OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: sent.order.makerTraits))
                }
                if let slot, let state = try? await oneInchSlotStateStrict(account: account, slot: slot), state != .open {
                    return .exists
                }
                let service = services.oneInch, listChain = self.chain
                guard let listed = try? await round.oneInchList(chain: listChain, owner: owner, read: {
                    try await service.orders(owner: owner, chain: listChain, statuses: "1,2,3")
                }) else {
                    answers.append(.unknown)
                    continue
                }
                if listed.orders.contains(where: { $0.orderHash == bytes }) { return .exists }
                // Auditoria 3 de 17/12/2026, M-B: fora da lista, SEMPRE a consulta pelo hash (antes so sem a faixa aberta: a faixa
                // aberta e o estado de uma ordem aceita e ainda viva, e a lista que demora a mostrar a ordem nova ou vem cortada dava
                // "ausente" para uma ordem aceita). Poucas por leitura (so as que faltam na lista). A consulta sem resposta certa
                // (429, sem rede, 5xx) nao e ausencia: fica sem resposta, e o lote espera.
                switch await oneInchLookup(hash: bytes, owner: owner) {
                case true?: return .exists
                case false?: answers.append(.absent)
                case nil: answers.append(.unknown)
                }
            } else if bytes.count == 32, OneInchProtocol.deployed(chain) {
                let hash = id.lowercased()
                if let slot = oneInchRecords.first(where: { $0.orderHash == hash && $0.chainID == chain.id })?.slot,
                   let state = try? await oneInchSlotStateStrict(account: account, slot: slot), state != .open {
                    return .exists
                }
                // Auditoria 4 de 17/12/2026, INFO a: a consulta pelo hash sem resposta certa (429, 5xx, sem rede, 401/403) nao e
                // deixada para a lista decidir sozinha: fica sem resposta.
                switch await oneInchLookup(hash: bytes, owner: owner) {
                case true?: return .exists
                case nil:
                    answers.append(.unknown)
                    continue
                case false?: break
                }
                guard let listed = try? await services.oneInch.orders(owner: owner, chain: chain, statuses: "1,2,3") else {
                    answers.append(.unknown)
                    continue
                }
                if listed.orders.contains(where: { $0.orderHash == bytes }) { return .exists }
                answers.append(.absent)
            } else {
                answers.append(.unknown)
            }
        }
        return answers.allSatisfy { $0 == .absent } ? .absent : .unknown
    }

    /// M-B: a ordem da 1inch pelo hash. true: a 1inch a tem (conferida); false: a 1inch respondeu que nao (nil na resposta, ou
    /// o 404); nil: sem resposta certa (429, 5xx, sem rede, resposta que nao se le). Auditoria 4, INFO a: so o 404 e "nao tem";
    /// os outros 4xx (401/403 da chave, 400) nao dizem nada da ordem.
    func oneInchLookup(hash: [UInt8], owner: EVMAddress) async -> Bool? {
        do {
            return try await services.oneInch.order(hash: hash, owner: owner, chain: chain) != nil
        } catch HTTPClient.Failure.status(404) {
            return false
        } catch let refusal as HTTPClient.Refusal where refusal.status == 404 {
            return false
        } catch {
            return nil
        }
    }

    /// O unico `errorType` da CoW que solta o saldo da guardada: o token esta na lista de bloqueio dela.
    static let denyListed = "UnsupportedToken"

    /// Uma unidade do ativo, para a pergunta do par: pelas casas da lista; fora dela (ou na moeda nativa), 18.
    static func probeUnit(ofAssetID id: String, chain: Chain) -> BigUInt {
        let listed = TokenRegistry.assets(on: chain).first { $0.id.lowercased() == id.lowercased() }
        return BigUInt.power(of: 10, listed?.decimals ?? 18)
    }

    /// O contrato de um ativo pelo id que a lista de ordens usa (`assetID`): o da lista, ou "rede:0xContrato". A moeda
    /// nativa: na compra, o endereco que a CoW usa para ela; na venda, a embrulhada (a ordem vende a embrulhada).
    static func token(ofAssetID id: String, chain: Chain, buying: Bool) -> EVMAddress? {
        if id == Asset.native(chain).id { return buying ? CoWProtocol.buyNativeToken : CoWProtocol.wrappedNative(on: chain)?.contract }
        if let listed = TokenRegistry.assets(on: chain).first(where: { $0.id.lowercased() == id.lowercased() }),
           case .token(let contract) = listed.kind {
            return try? EVMAddress(contract)
        }
        guard let colon = id.lastIndex(of: ":") else { return nil }
        return try? EVMAddress(String(id[id.index(after: colon)...]))
    }

    /// Renovando as gemeas, ou uma ordem so da 1inch: a da 1inch antiga tem de estar encerrada na rede antes de a nova ser
    /// montada. A transacao minerada nao basta: revertida, a antiga continuaria valendo ao lado da nova. Executada, a venda ja
    /// saiu e nada novo e montado. Sem resposta da rede, o erro dela, e nada e montado.
    /// A palavra fechada (3, ou encerrada por fora) tambem e a de uma ordem executada logo antes do cancelamento (a corrida
    /// de quem ve o cancelamento na fila publica): sozinha ela nunca libera a renovacao (revisao de seguranca de 07/12/2026).
    /// Libera so com a prova do cancelamento do dono (`cancel`: a transacao e a base guardadas no registro): nenhum
    /// `OrderFilled` desta ordem da base ate o bloco do cancelamento, com esse bloco definitivo. A prova gravada uma vez
    /// (`cancel.proved`) basta com a faixa fechada. Encerrada por fora sem o cancelamento do dono (sem base): recusa.
    func requireOneInchClosed(slot: UInt64, account: DerivedAccount, cancel: OneInchCancelReference?,
                              options: CancelProofOptions = CancelProofOptions()) async throws -> OneInchCancelCheck {
        guard OneInchProtocol.deployed(chain), OneInchNonces.slotRange.contains(slot) else { throw EVMEngineFailure.invalidOrderReference }
        let owner = try EVMEngineSupport.account(account, chain: chain).address
        // A4: a leitura que falha nao e veredito (a espera le de novo ate o prazo).
        let word: BigUInt
        do {
            word = try await services.oneInchChain.oneInchSlotWord(chain: chain, owner: owner, slot: slot)
        } catch {
            throw CancelProofReadFailure(EVMEngineMessages.userFacing(error, .limitOrder, chain: chain).errorDescription
                                         ?? Self.oneInchCancelUnproven)
        }
        let state = OneInchNonces.state(ofWord: word)
        switch state {
        case .cancelled, .endedElsewhere:
            // A prova ja lida e gravada: o bit 0 ligado impede qualquer execucao depois dela.
            if cancel?.proved == true { return .closed(provedNow: false) }
            guard let cancel, let base = cancel.base else {
                throw SendEngineError.message(state == .endedElsewhere ? Self.oneInchEndedElsewhereUnproven : Self.oneInchCancelUnproven)
            }
            let outcome: OneInchCancelOutcome
            do {
                outcome = try await services.oneInchChain.oneInchCancelOutcome(chain: chain, owner: owner, orderHash: cancel.orderHash,
                                                                              transaction: cancel.transaction, base: base,
                                                                              final: options.strictFinality)
            } catch {
                throw CancelProofReadFailure(Self.oneInchCancelUnproven)
            }
            switch outcome {
            case .cancelledFirst:
                // Pentest de 16/12/2026, F3: provada pela regra nova (o recibo minerado). A marca `proved` (o atalho acima, que
                // vale pelas 24 h do registro) so vem com o bloco definitivo pela politica de antes; ate la, a prova e lida de
                // novo a cada vez. N5: a segunda leitura so para quem grava a marca (`stampProved`); a Cold ja leu a definitiva.
                if options.strictFinality { return .closed(provedNow: true) }
                guard options.stampProved else { return .closed(provedNow: false) }
                let final = try? await services.oneInchChain.oneInchCancelOutcome(chain: chain, owner: owner, orderHash: cancel.orderHash,
                                                                                 transaction: cancel.transaction, base: base, final: true)
                return .closed(provedNow: final == .cancelledFirst)
            case .pendingFinality: return .waitingFinality
            case .filledFirst: throw SendEngineError.message(Self.oneInchFilledBeforeCancel)
            }
        case .open:
            throw SendEngineError.message(kitText("A ordem antiga da 1inch ainda vale na rede: o cancelamento dela não deu certo ou ainda não confirmou. A nova não foi montada. Cancele a da 1inch e tente de novo."))
        case .filled:
            // So o bit 0, sem os bits do cancelamento deste app: executada, ou cancelada por um `cancelOrder` avulso (o site
            // da 1inch). A palavra sozinha nao prova execucao, e o texto nao a afirma (pentest final de 07/12/2026). Nada e
            // montado de qualquer jeito: sem prova de que nao executou, renovar venderia de novo.
            throw SendEngineError.message(Self.oneInchEndedNotByApp)
        }
    }

    static let oneInchEndedNotByApp = kitText("A ordem antiga da 1inch foi encerrada na rede sem o cancelamento deste app: executou, ou foi cancelada por fora. A nova não foi montada. Confira o saldo e, se quiser, crie a ordem de novo.")

    static let oneInchEndedElsewhereUnproven = kitText("A ordem antiga da 1inch foi encerrada fora deste app, e não dá para provar que ela não executou antes. A nova não foi montada. Confira o histórico da carteira e, se quiser, crie a ordem nova sem renovar.")

    @discardableResult
    public func requireOneInchClosed(account: DerivedAccount, slot: UInt64, cancel: OneInchCancelReference?) async throws -> OneInchCancelCheck {
        try await requireOneInchClosed(account: account, slot: slot, cancel: cancel, options: CancelProofOptions())
    }

    @discardableResult
    public func requireOneInchClosed(account: DerivedAccount, slot: UInt64, cancel: OneInchCancelReference?,
                                     options: CancelProofOptions) async throws -> OneInchCancelCheck {
        do {
            return try await requireOneInchClosed(slot: slot, account: account, cancel: cancel, options: options)
        } catch let failure as CancelProofReadFailure {
            throw failure
        } catch {
            throw EVMEngineMessages.userFacing(error, .limitOrder, chain: chain)
        }
    }

    /// Editando ou renovando uma ordem da CoW: a antiga tem de estar cancelada na rede, e sem ter executado alem do que a
    /// tela mostrava quando o dono abriu a edicao (`shownSold`). O `invalidateOrder` grava o maximo em `filledAmount` sem
    /// olhar o que havia: depois dele a rede nao diz mais se a ordem executou. A prova (pentest final de 07/12/2026):
    /// 1. cancelada agora, nas duas fontes (o maximo impede qualquer execucao depois);
    /// 2. a base lida ao montar o cancelamento (`CoWCancelBase`, o `filledAmount` num bloco fixado, igual nas duas fontes)
    ///    nao passa de `shownSold`;
    /// 3. nenhum `Trade` da ordem da base ate o bloco do `invalidateOrder`, com esse bloco definitivo (`cowCancelOutcome`);
    /// 4. a API da CoW tambem nao mostra mais que `shownSold` (a conferencia cruzada).
    /// Executou (inteira ou em parte): recusa, e nada propoe valor sozinho. Sem prova (sem a base, fontes mudas ou
    /// discordando): recusa. O cancelamento em si nunca passa por aqui.
    func requireCoWCancelled(cancel: CoWCancelReference?, account: DerivedAccount, shownSold: BigUInt,
                             options: CancelProofOptions = CancelProofOptions()) async throws -> CoWCancelCheck {
        let strictFinality = options.strictFinality
        guard supportsLimitOrders else { throw EVMEngineFailure.limitOrdersUnavailable }
        let owner = try EVMEngineSupport.account(account, chain: chain).address
        guard let cancel, cancel.uid.count == CoWProtocol.uidLength, CoWProtocol.owner(ofUID: cancel.uid) == owner else {
            throw SendEngineError.message(Self.cowCancelUnproven)
        }
        // 14/12/2026: o cancelamento fora da cadeia ("Renovar todas" na quente) tem a prova dele, e so ela. A daqui (a da
        // `invalidateOrder`) continua como era, e nunca recebe uma referencia sem transacao.
        if cancel.isOffchain { return try await requireCoWCancelledOffchain(cancel: cancel, owner: owner, shownSold: shownSold) }
        let latest: BigUInt
        do {
            latest = try await services.chainState.cowFilledAmountStrict(chain: chain, uid: cancel.uid)
        } catch {
            // A4: um operador sem resposta ou um bloco atras (as duas fontes nao batem) nao e veredito.
            throw CancelProofReadFailure(Self.cowCancelUnproven)
        }
        guard latest == BigUInt.uint256Max else { throw SendEngineError.message(Self.cowStillValid) }
        if cancel.proved { return .proved(provedNow: false) }
        // Sem a base, ou com a ordem ja cancelada na base (o maximo ja tinha apagado o que houve): nada se prova.
        guard let base = cancel.base, base.filled != BigUInt.uint256Max else { throw SendEngineError.message(Self.cowCancelUnproven) }
        guard base.filled <= shownSold else { throw SendEngineError.message(Self.cowExecutedBeforeCancel) }
        let outcome: OneInchCancelOutcome
        do {
            // Pentest de 16/12/2026, F6: a Escalibur Cold (`strictFinality`) continua esperando o bloco definitivo pela politica
            // de antes; a quente, a regra nova.
            outcome = try await services.chainState.cowCancelOutcome(chain: chain, owner: owner, uid: cancel.uid,
                                                                    transaction: cancel.transaction, base: base, final: strictFinality)
        } catch {
            throw CancelProofReadFailure(Self.cowCancelUnproven)
        }
        switch outcome {
        case .filledFirst: throw SendEngineError.message(Self.cowExecutedBeforeCancel)
        case .pendingFinality: return .waitingFinality
        case .cancelledFirst: break
        }
        let status: CoWOrderStatus
        do {
            status = try await services.cow.order(uid: cancel.uid, chain: chain, expected: nil)
        } catch {
            throw CancelProofReadFailure(Self.cowCancelUnproven)
        }
        guard status.owner == owner else { throw SendEngineError.message(Self.cowCancelUnproven) }
        guard status.executedSellAmount <= shownSold else { throw SendEngineError.message(Self.cowExecutedBeforeCancel) }
        // F3: a marca `proved` so com o bloco definitivo pela politica de antes. N5: a segunda leitura so para quem a grava.
        if strictFinality { return .proved(provedNow: true) }
        guard options.stampProved else { return .proved(provedNow: false) }
        let final = try? await services.chainState.cowCancelOutcome(chain: chain, owner: owner, uid: cancel.uid,
                                                                   transaction: cancel.transaction, base: base, final: true)
        return .proved(provedNow: final == .cancelledFirst)
    }

    @discardableResult
    public func requireCoWCancelled(account: DerivedAccount, cancel: CoWCancelReference?, shownSold: BigUInt) async throws -> CoWCancelCheck {
        try await requireCoWCancelled(account: account, cancel: cancel, shownSold: shownSold, strictFinality: false)
    }

    @discardableResult
    public func requireCoWCancelled(account: DerivedAccount, cancel: CoWCancelReference?, shownSold: BigUInt,
                                    strictFinality: Bool) async throws -> CoWCancelCheck {
        try await requireCoWCancelled(account: account, cancel: cancel, shownSold: shownSold, options: CancelProofOptions(strictFinality: strictFinality))
    }

    @discardableResult
    public func requireCoWCancelled(account: DerivedAccount, cancel: CoWCancelReference?, shownSold: BigUInt,
                                    options: CancelProofOptions) async throws -> CoWCancelCheck {
        do {
            return try await requireCoWCancelled(cancel: cancel, account: account, shownSold: shownSold, options: options)
        } catch let failure as CancelProofReadFailure {
            throw failure
        } catch {
            throw EVMEngineMessages.userFacing(error, .limitOrder, chain: chain)
        }
    }

    /// A prova do cancelamento fora da cadeia da ordem antiga da CoW, antes de montar a nova (14/12/2026, pedido do dono; regra
    /// nova de 16/12/2026, "o tempo de confirmar e o tempo de fazer a ordem nova"). O `OrderCancellations` nao muda nada na
    /// rede: a assinatura da antiga continua valendo no contrato ate o prazo. A prova agora:
    /// 1. o aceite da CoW anotado no registro (`offchainAcceptedAt`, gravado so com a hora da rede);
    /// 2. a API da CoW mostra a ordem CANCELADA sem duvida: `status == cancelled` E `invalidated == true` (qualquer outra forma,
    ///    como "open" ainda nao atualizado, e espera), deste dono, e o vendido dela (`executedSellAmount`) nao passa de
    ///    `shownSold`;
    /// 3. o `filledAmount(uid)` de agora, estrito (as duas fontes iguais), nao passa de `shownSold` nem e o maximo (uma
    ///    `invalidateOrder` por fora apaga o que houve, e nada se prova).
    /// Sem a folga de 5 minutos e sem o bloco definitivo de antes: um leilao ja resolvido com a antiga que ainda liquide depois
    /// da nova e o risco que o dono aceitou (ordens limite de precos distantes), coberto pela autorizacao exata ao VaultRelayer
    /// (a antiga so e trocada por uma nova da CoW do mesmo valor, e a soma nunca conta as duas: o que a antiga vendesse a mais
    /// faltaria para a nova, nunca sairia dobrado).
    /// A leitura que falha (API ou rede sem resposta, fontes discordando) e `CancelProofReadFailure`: a espera le de novo, e
    /// nunca vira "nao executou". A ordem que executou alem do mostrado: recusa firme.
    func requireCoWCancelledOffchain(cancel: CoWCancelReference, owner: EVMAddress, shownSold: BigUInt) async throws -> CoWCancelCheck {
        guard let accepted = cancel.offchainAcceptedAt, cancel.transaction.isEmpty, cancel.base == nil,
              accepted.timeIntervalSince1970 > 0 else { throw SendEngineError.message(Self.cowCancelUnproven) }
        let status: CoWOrderStatus
        do {
            status = try await services.cow.order(uid: cancel.uid, chain: chain, expected: nil)
        } catch {
            throw CancelProofReadFailure(Self.cowCancelUnproven)
        }
        guard status.uid == cancel.uid, status.owner == owner else { throw SendEngineError.message(Self.cowCancelUnproven) }
        guard status.executedSellAmount <= shownSold else { throw SendEngineError.message(Self.cowExecutedBeforeCancel) }
        // So o estado sem ambiguidade. A API ainda sem o cancelamento (ou com outro estado) e espera, nunca prova.
        guard status.status == .cancelled, status.invalidated else { throw CancelProofReadFailure(Self.cowCancelUnproven) }
        let latest: BigUInt
        do {
            latest = try await services.chainState.cowFilledAmountStrict(chain: chain, uid: cancel.uid)
        } catch {
            throw CancelProofReadFailure(Self.cowCancelUnproven)
        }
        guard latest != BigUInt.uint256Max else { throw SendEngineError.message(Self.cowCancelUnproven) }
        guard latest <= shownSold else { throw SendEngineError.message(Self.cowExecutedBeforeCancel) }
        return .proved(provedNow: true)
    }

    static let cowExecutedBeforeCancel = kitText("A ordem antiga executou antes do cancelamento. Confira o saldo e crie a ordem de novo, se quiser.")
    static let cowCancelUnproven = kitText("Não deu para conferir se a ordem antiga executou antes do cancelamento. A nova não foi montada. Confira o saldo e crie a ordem de novo, se quiser.")
    static let cowStillValid = kitText("A ordem antiga ainda vale na rede: o cancelamento dela não deu certo ou ainda não confirmou. A nova não foi montada.")

    public func oneInchOrders(plan: SigningPlan) async -> [OneInchOrder] {
        guard plan.chain.id == chain.id, let entry = await services.pendingOneInch.entry(plan.id) else { return [] }
        return [entry.oneInch.order]
    }

    public func oneInchLeftDevice(plan: SigningPlan) async -> Bool {
        guard let entry = await services.pendingOneInch.entry(plan.id) else { return true }
        return entry.oneInchSent
    }

    static let oneInchFilledBeforeCancel = kitText("A ordem antiga da 1inch executou antes do cancelamento. A nova não foi montada.")
    static let oneInchCancelUnproven = kitText("A ordem antiga da 1inch foi encerrada na rede, mas o app não conseguiu confirmar que ela não executou antes do cancelamento. A nova não foi montada. Confira o saldo e tente de novo em alguns minutos.")

    /// O que ainda falta vender da ordem que a edicao substitui, se a CoW ainda a lista como aberta deste dono e deste token.
    /// Sem resposta, nil (nada sai da soma), como antes.
    static func replacedRemaining(_ replacing: String?, cow: any EVMCoWService, chain: Chain, owner: EVMAddress,
                                  sellToken: EVMAddress) async -> BigUInt? {
        guard let replacing, let uid = Hex.decode(replacing), uid.count == CoWProtocol.uidLength,
              let old = try? await cow.order(uid: uid, chain: chain, expected: nil),
              old.owner == owner, old.sellToken == sellToken, old.status == .open, !old.invalidated else { return nil }
        return old.remainingSellAmount
    }

    /// As antigas da CoW canceladas fora da cadeia que esta ordem e o lote substituem ("Renovar todas", 14/12/2026): a do
    /// pedido (`replacingCoWCancel` fora da cadeia) e as das outras linhas (`batch.replacedAlso`), sem repetir.
    static func offchainReplaced(_ request: LimitOrderRequest) -> [[UInt8]] {
        var uids: [[UInt8]] = []
        if let cancel = request.replacingCoWCancel, cancel.isOffchain { uids.append(cancel.uid) }
        for text in request.batch?.replacedAlso ?? [] {
            guard text.hasPrefix("0x"), let uid = Hex.decode(text), uid.count == CoWProtocol.uidLength, !uids.contains(uid) else { continue }
            uids.append(uid)
        }
        return uids
    }

    /// Nenhuma antiga cancelada fora da cadeia pode ainda aparecer aberta na lista da CoW: a soma das abertas (a autorizacao
    /// exata ao VaultRelayer) contaria a antiga E a nova. A lista e a prova discordando, ou a lista sem resposta: o plano para,
    /// e a tela tenta de novo (`CancelProofReadFailure`, a mesma espera da prova).
    /// A soma aberta do token na CoW (`EVMCoWService.openSellTotal`); no lote, uma vez por volta (FIX 9b).
    /// Auditoria de 17/12/2026, H1: a lista do dono que nao veio inteira (`CoWOwnerListIncomplete`) e leitura que falhou, nao
    /// soma: `CancelProofReadFailure` (a espera le de novo), nunca a soma de uma lista pela metade.
    static func openSellTotal(cow: any EVMCoWService, owner: EVMAddress, token: EVMAddress, chain: Chain,
                              shared: OneInchRoundReads?) async throws -> BigUInt {
        do {
            guard let shared else { return try await cow.openSellTotal(owner: owner, sellToken: token, chain: chain) }
            return try await shared.cowOpenSellTotal(owner: owner, token: token, chain: chain) {
                try await cow.openSellTotal(owner: owner, sellToken: token, chain: chain)
            }
        } catch is CoWOwnerListIncomplete {
            throw CancelProofReadFailure(cowListIncomplete)
        }
    }

    /// H1 (17/12/2026): a lista das ordens do dono na CoW nao veio inteira.
    static let cowListIncomplete = kitText("A CoW não entregou a lista inteira das suas ordens agora. Nada foi montado. Tente de novo em alguns minutos.")

    static func requireOffchainUnlisted(_ uids: [[UInt8]], cow: any EVMCoWService, owner: EVMAddress, chain: Chain,
                                        shared: OneInchRoundReads? = nil) async throws {
        guard !uids.isEmpty else { return }
        let listed: [CoWOrderStatus]
        do {
            // FIX 9b: no lote, a lista lida uma vez na volta (`OneInchRoundReads.cowOpenOrders`).
            if let shared {
                listed = try await shared.cowOpenOrders(owner: owner, chain: chain) { try await cow.openOrders(owner: owner, chain: chain) }
            } else {
                listed = try await cow.openOrders(owner: owner, chain: chain)
            }
        } catch { throw CancelProofReadFailure(cowCancelUnproven) }
        let open = Set(listed.map(\.uid))
        guard uids.allSatisfy({ !open.contains($0) }) else { throw CancelProofReadFailure(cowCancelUnproven) }
    }

    func makeLimitOrder(_ request: LimitOrderRequest) async throws -> CoWLimitOrderPlan {
        guard request.chain.id == chain.id else { throw EVMEngineFailure.wrongChain }
        guard supportsLimitOrders else { throw EVMEngineFailure.limitOrdersUnavailable }
        let account = try EVMEngineSupport.account(request.account, chain: chain)
        let sell = try EVMEngineSupport.resolve(request.sell, on: chain, allowUnlisted: true).tradeAsset(on: chain)
        let buy = try EVMEngineSupport.resolve(request.buy, on: chain, allowUnlisted: true).tradeAsset(on: chain)
        try await checkUnlistedDecimals([request.sell, request.buy])
        guard !request.minimumOut.isZero else { throw CoWRefusal.zeroBuyAmount }
        guard !request.amountIn.isZero else { throw TradeRefusal.zeroAmount }

        // O minimo que o dono calculou vai direto na ordem assinada: ela recebe exatamente
        // esse minimo, nem um wei a menos, por menor que seja o preco.
        // Sem prazo pedido ("ate cancelar"): a CoW exige um, e vale o maximo pratico dela.
        var draft = try CoWLimitOrderIntent(owner: account.address, sell: sell, buy: buy, sellAmount: request.amountIn,
                                            buyAmount: request.minimumOut,
                                            validFor: request.validFor(at: services.limitClock()) ?? CoWProtocol.untilCancelledValidity)
        // A gemea criada depois para uma ordem que ja esta so na 1inch (`LimitOrderRequest.twinOf`): o registro dela, conferido
        // agora com a rede, da o prazo exato da ordem nova.
        var twinOfOneInch: (record: OneInchOrderRecord, order: OneInchOrder)?
        if let target = request.twinOf {
            guard case .oneInch(let hash) = target else { throw EVMEngineFailure.batchMismatch }
            let found = try await requireOpenOneInchForTwin(hash: hash, request: request, owner: account.address, intent: draft)
            draft.exactValidTo = found.record.validTo
            twinOfOneInch = found
        }
        let intent = draft
        guard intent.buyAmount == request.minimumOut, let sellToken = intent.orderSellToken else {
            throw EVMEngineFailure.limitPriceNotRepresentable
        }

        // Varias ordens abertas para o mesmo token (pedido do dono, 14/10/2026): a
        // autorizacao ao VaultRelayer fica exatamente na soma delas, a soma tem de caber no
        // saldo, e a revisao diz que ha outras ordens e o total autorizado. Assinar essa
        // revisao e o "sim" do dono (docs/seguranca.md 4.5). A lista vem so da API da CoW
        // (o livro nao esta na cadeia); o teto na cadeia e a autorizacao (auditoria 2, B4).
        // A lista da CoW (e a ordem substituida) e lida ao mesmo tempo que a rede (09/12/2026): o total entra no leitor como
        // uma leitura a mais, esperada antes de todas, e o erro dela sai primeiro, como antes.
        let cow = services.cow, chain = self.chain, owner = account.address, token = sellToken.contract
        let batch = request.batch, sellsNative = intent.sell.isNative
        let offchain = Self.offchainReplaced(request)
        // A antiga cancelada fora da cadeia nunca sai da soma por subtracao (`replacing` nil para `replacedRemaining`): a CoW
        // ja nao a conta, e a prova (`requireCoWCancelledOffchain`) exigiu o estado cancelado. A lista e lida de novo abaixo.
        let replacing = request.replacingCoWCancel?.isOffchain == true ? nil : request.replacing
        // FIX 9b (17/12/2026): no lote, a soma aberta e a lista da CoW vem das leituras da volta (`OneInchRoundReads`).
        let shared = batch?.oneInchReads
        let openTotal: @Sendable () async throws -> BigUInt = {
            // Editando: a ordem substituida ja foi cancelada na cadeia, mas a CoW ainda a conta como aberta
            // ate indexar o cancelamento. Sem tira-la, o plano pedia saldo e autorizacao para as duas
            // (segunda passada da auditoria de 03/11/2026). As duas consultas a CoW ao mesmo tempo; a da substituida nunca falha.
            async let listed = Self.openSellTotal(cow: cow, owner: owner, token: token, chain: chain, shared: shared)
            async let replaced = Self.replacedRemaining(replacing, cow: cow, chain: chain, owner: owner, sellToken: token)
            var open = try await listed
            if let remaining = await replaced { open = open.subtractingReportingUnderflow(remaining) ?? BigUInt() }
            try await Self.requireOffchainUnlisted(offchain, cow: cow, owner: owner, chain: chain, shared: shared)
            // Varias ordens assinadas juntas na fria: as outras da lista contam como abertas, e so o primeiro plano de cada
            // token autoriza a soma. Vender o nativo vai sozinha (o embrulho e por ordem).
            if let batch {
                guard !sellsNative else { throw EVMEngineFailure.quoteMismatch }
                open = open + batch.othersSelling
            }
            return open
        }
        let read = try await services.chainState.readCoW(intent: intent, openTotal: openTotal, localNextNonce: request.nonceQueue?.nextNonce)
        var sellTokenState = read.sellToken
        if request.batch?.allowanceCoveredByEarlier == true {
            sellTokenState = EVMTokenState(contractHasCode: read.sellToken.contractHasCode, balance: read.sellToken.balance,
                                           allowance: read.openOrdersSellTotal + request.amountIn)
        }
        var network = read.network.applying(request.nonceQueue)
        if let ahead = request.batch?.plannedAhead, ahead > 0 {
            // Os nonces seguem as transacoes dos planos anteriores da lista, que ainda nem foram transmitidas.
            let base = try EVMFeeCalculator.nonce(network)
            network = read.network.applying(request.nonceQueue, plannedNext: base + ahead, plannedAhead: ahead)
        }
        let state = CoWChainState(
            network: network, sellToken: sellTokenState,
            wrapGasEstimate: read.wrapGasEstimate, wrapL1DataFee: read.wrapL1DataFee, openOrdersSellTotal: read.openOrdersSellTotal
        )
        // O prazo do plano e o validTo da ordem contam de agora, depois das leituras.
        let now = services.limitClock()
        // A autorizacao e o embrulho com a gorjeta da troca (`swapSpeed`: rapida so na Ethereum, dentro dos mesmos tetos do
        // perfil), para a ordem nao esperar blocos a mais. A lista da fria (`batch`) fica como estava.
        if let twinOfOneInch {
            let plan = try DualLimitPlanner.planCoWTwin(walletID: request.walletID, account: account, intent: intent, state: state,
                                                        oneInch: twinOfOneInch.order, speed: Self.swapSpeed(chain), now: now)
            // A gemea ja existe? A ordem da CoW com estes termos tem sempre o mesmo UID: com a CoW ja tendo esse UID, ou com a
            // rede mostrando algo executado ou cancelado nele, a ordem da 1inch ja ganhou (ou ja teve) a gemea, e nada e
            // montado. O registro da 1inch fica sem o UID da gemea criada depois, entao a conferencia e esta, no livro e na
            // rede. Sem resposta, nada e montado.
            guard let absent = await services.cow.orderAbsent(uid: plan.uid, chain: chain) else {
                throw SendEngineError.message(LimitTwinOffer.notChecked)
            }
            let filled: BigUInt
            do { filled = try await services.chainState.cowFilledAmount(chain: chain, uid: plan.uid) } catch {
                throw SendEngineError.message(LimitTwinOffer.notChecked)
            }
            guard absent, filled.isZero else { throw SendEngineError.message(LimitTwinOffer.alreadyTwinned) }
            await services.pendingOrders.store(plan, twinOfOneInch: twinOfOneInch.record, now: now)
            return plan
        }
        let plan = try CoWPlanner.planLimitOrder(walletID: request.walletID, account: account, intent: intent, state: state,
                                                 stackingConfirmed: true, speed: request.batch == nil ? Self.swapSpeed(chain) : .normal,
                                                 now: now)
        await services.pendingOrders.store(plan, now: now)
        return plan
    }

    /// A gemea criada depois (`LimitOrderRequest.twinOf`): a ordem que ja esta so na 1inch, do registro local deste dono nesta
    /// rede (a ordem refeita confere o hash e a forma da Escalibur, `usableRecords`), sem gemea na CoW, sem cancelamento
    /// enviado, com a venda, o minimo e os tokens do pedido, com tempo de sobra no prazo, e com a faixa aberta na rede agora.
    /// Qualquer diferenca, ou a falta de resposta, e nada e montado.
    func requireOpenOneInchForTwin(hash: String, request: LimitOrderRequest, owner: EVMAddress,
                                   intent: CoWLimitOrderIntent) async throws -> (record: OneInchOrderRecord, order: OneInchOrder) {
        let wanted = hash.lowercased()
        let clock = await chainTime()
        guard let found = Self.usableRecords(request.oneInchRecords, owner: owner, chain: chain, chainTime: clock)
            .first(where: { $0.record.orderHash == wanted }) else { throw SendEngineError.message(LimitTwinOffer.changed) }
        let record = found.record, order = found.order
        // "Renovar todas", so CoW, num par (14/12/2026): o registro da 1inch ainda aponta a antiga da CoW do par. So ela, e so
        // com a prova do cancelamento dela ja lida em `planLimitOrder` (`replacing` com a referencia do mesmo UID), deixa de
        // contar como gemea viva. Qualquer outro UID no registro continua recusando a segunda gemea.
        let replacedCoW = request.replacingCoWCancel.flatMap { cancel in
            request.replacing?.lowercased() == cancel.uidText ? cancel.uidText : nil
        }
        guard record.cowUID == nil || (replacedCoW != nil && record.cowUID?.lowercased() == replacedCoW) else {
            throw SendEngineError.message(LimitTwinOffer.alreadyTwinned)
        }
        guard record.walletID == request.walletID, record.cancelTx == nil, let sellToken = intent.orderSellToken,
              !intent.sell.isNative, let buyToken = intent.buy.contract,
              order.makerAsset == sellToken.contract, order.takerAsset == buyToken, order.makingAmount == request.amountIn,
              order.takingAmount == request.minimumOut, OneInchProtocol.expiration(ofTraits: order.makerTraits) == UInt64(record.validTo),
              OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: order.makerTraits)) == record.slot
        else { throw SendEngineError.message(LimitTwinOffer.changed) }
        guard CoWLimitOrderIntent.acceptsExactValidTo(record.validTo, now: services.limitClock()) else {
            throw SendEngineError.message(LimitTwinOffer.tooLate)
        }
        let word: BigUInt
        do { word = try await services.oneInchChain.oneInchSlotWord(chain: chain, owner: owner, slot: record.slot) } catch {
            throw SendEngineError.message(LimitTwinOffer.notChecked)
        }
        guard OneInchNonces.state(ofWord: word) == .open else { throw SendEngineError.message(LimitTwinOffer.changed) }
        return (record, order)
    }

    // MARK: Envio

    /// Troca: devolve os ids das transacoes, calculados aqui, em ordem de nonce. Ordem
    /// limite: devolve o UID da ordem, conferido contra o calculado no plano.
    public func submit(_ signed: [SignedTransaction], plan: SigningPlan) async throws -> [String] {
        try await submit(signed, plan: plan, beforeOneInch: {}).ids
    }

    /// `beforeOneInch`: logo antes de a ordem sair para a 1inch (`submitOneInchOrder`).
    public func submit(_ signed: [SignedTransaction], plan: SigningPlan,
                       beforeOneInch: @escaping @Sendable () async -> Void) async throws -> TradeSubmission {
        try await submit(signed, plan: plan, beforeOneInch: beforeOneInch, progress: { _ in })
    }

    /// `progress`: em que passo o envio da ordem limite esta (`LimitSubmitProgress`). So avisa: nada no envio muda por ele. A
    /// troca pela CoW (a "em partes") nao avisa, e a tela dela continua com o titulo da troca.
    public func submit(_ signed: [SignedTransaction], plan: SigningPlan, beforeOneInch: @escaping @Sendable () async -> Void,
                       progress: @escaping @Sendable (LimitSubmitProgress) -> Void) async throws -> TradeSubmission {
        try await submit(signed, plan: plan, beforeOneInch: beforeOneInch, progress: progress, stop: nil)
    }

    /// `stop`: o "Cancelar" da tela de envio da ordem limite (`LimitSubmitStop`), conferido num ponto so, logo antes do
    /// primeiro envio a um livro (`submitLimitOrder`, `submitOneInchOrder`). Fora da ordem limite, nao conta.
    public func submit(_ signed: [SignedTransaction], plan: SigningPlan, beforeOneInch: @escaping @Sendable () async -> Void,
                       progress: @escaping @Sendable (LimitSubmitProgress) -> Void, stop: LimitSubmitStop?) async throws -> TradeSubmission {
        try await submit(signed, plan: plan, oneInchGate: { await beforeOneInch(); return true }, progress: progress, stop: stop)
    }

    /// `oneInchGate`: a trava da gravacao antes da 1inch (14/12/2026, `TradeEngine.submit(_:plan:oneInchGate:progress:stop:)`):
    /// falsa no primeiro envio, a ordem nao vai a 1inch (`submitOneInchOrder`).
    public func submit(_ signed: [SignedTransaction], plan: SigningPlan, oneInchGate: @escaping @Sendable () async -> Bool,
                       progress: @escaping @Sendable (LimitSubmitProgress) -> Void, stop: LimitSubmitStop?) async throws -> TradeSubmission {
        try await submit(signed, plan: plan, oneInchGate: oneInchGate, stillSameSession: nil, progress: progress, stop: stop)
    }

    /// Pentest de 15/12/2026, F2: `stillSameSession` vai ate o envio a 1inch (`OneInchClient.submit`), conferido depois de a vez
    /// ser dada e antes do POST.
    public func submit(_ signed: [SignedTransaction], plan: SigningPlan, oneInchGate: @escaping @Sendable () async -> Bool,
                       stillSameSession: (@Sendable () async -> Bool)?,
                       progress: @escaping @Sendable (LimitSubmitProgress) -> Void, stop: LimitSubmitStop?) async throws -> TradeSubmission {
        // O que a cotacao guardou desta conta (a allowance de exibicao) deixa de valer: o que sai agora pode mudar.
        if let owner = (plan.transactions.first as? EVMTransaction)?.account.address ?? (plan.transactions.first as? EIP712ValidatedMessage)?.account.address {
            await services.chainState.forgetQuoteReadings(owner: owner)
        }
        do {
            guard plan.chain.id == chain.id else { throw EVMEngineFailure.wrongChain }
            switch plan.review.kind {
            case .swap:
                // A troca pela CoW e uma ordem assinada: vai como a ordem limite.
                // Auditoria 4 de 17/12/2026, INFO d: a sessao conferida tambem na troca (antes de cada transmissao e do livro), com
                // o motivo verdadeiro dela (`lockedSwap`).
                if plan.transactions.last is EIP712ValidatedMessage {
                    return TradeSubmission(ids: [try await submitLimitOrder(signed, plan: plan, stillSameSession: stillSameSession, swap: true)])
                }
                return TradeSubmission(ids: try await submitSwap(signed, plan: plan, stillSameSession: stillSameSession))
            case .limitOrder:
                if let entry = await services.pendingOneInch.entry(plan.id) {
                    return try await submitOneInchOrder(signed, plan: plan, entry: entry, oneInchGate: oneInchGate,
                                                        stillSameSession: stillSameSession, progress: progress, stop: stop)
                }
                // So na CoW: cada transacao de antes e um passo, a espera da confirmacao outro (so com transacao antes), e o
                // envio a CoW o ultimo.
                let prerequisites = plan.transactions.filter { !($0 is EIP712ValidatedMessage) }.count
                let steps = LimitSubmitSteps(total: LimitSubmitSteps.total(prerequisites: prerequisites, books: 1), report: progress)
                // A gemea criada depois de uma ordem que ja esta so na 1inch: lido antes do envio, que tira a ordem do registro.
                let twinOfOneInch = await services.pendingOrders.entry(plan.id)?.twinOfOneInch
                let uid = try await submitLimitOrder(signed, plan: plan, steps: steps, send: (.sending, steps.total), stop: stop,
                                                     stillSameSession: stillSameSession)
                // A CoW aceitou: o registro das gemeas liga a ordem nova a da 1inch (o app o grava, `TradeSubmission.twin`).
                let twin = twinOfOneInch.flatMap { record in
                    record.order.map { Self.twin(cowUID: uid, oneInch: $0, oneInchHash: record.orderHash, walletID: plan.walletID, chain: chain) }
                }
                return TradeSubmission(ids: [uid], twin: twin)
            case .cancelOrder:
                if (plan.transactions.first as? EVMTransaction)?.to == OneInchProtocol.router {
                    return try await submitOneInchCancellation(signed, plan: plan)
                }
                let ids = try await submitCancellation(signed, plan: plan)
                // O `invalidateOrder` da CoW: a transacao com a base lida ao montar, para a prova de que a ordem nao executou
                // antes (a etapa 2 da edicao e o vigia das gemeas).
                var cowCancels = [CoWCancelReference]()
                if plan.transactions.first is EVMTransaction, let transaction = ids.last,
                   let stored = await services.pendingOneInch.cowCancel(plan.id) {
                    cowCancels = [CoWCancelReference(uid: stored.uid, transaction: transaction, base: stored.base)]
                }
                // O fora da cadeia aceito pela CoW (14/12/2026): uma referencia por UID, com a hora do aceite pela rede, separada
                // de `cowCancels` (quem grava aquela como `invalidateOrder` nunca recebe esta). Sem a hora da rede, nenhuma
                // referencia (correcao E): o relogio do aparelho sozinho nunca vira hora do aceite.
                var offchain = [CoWCancelReference]()
                if plan.transactions.first is EIP712ValidatedMessage, let accepted = await offchainAcceptedAt() {
                    offchain = ids.compactMap { Hex.decode($0) }.filter { $0.count == CoWProtocol.uidLength }
                        .map { CoWCancelReference(offchainUID: $0, acceptedAt: accepted) }
                }
                return TradeSubmission(ids: ids, cowCancels: cowCancels, cowOffchainCancels: offchain)
            default: throw EVMEngineFailure.batchMismatch
            }
        } catch let refusal as TradeRefusedForSure {
            // Ja vem com o que entrou na rede e a ordem assinada (`submitLimitOrder`).
            throw refusal
        } catch let uncertain as TradeSubmissionUncertain {
            throw uncertain
        } catch CoWClientError.rejected(let type) {
            throw TradeRefusedForSure(reason: EVMEngineMessages.cowRejection(type))
        } catch {
            throw EVMEngineMessages.userFacing(error, .submit, chain: chain)
        }
    }

    /// Auditoria 3 de 17/12/2026, L-A: `.notFound` do leitor (todas as testemunhas que responderam nao conhecem o hash); a
    /// pendente, a minerada, a sem resposta: false.
    /// Auditoria 4 de 17/12/2026, L-2: sem recibo (`.notFound`) E todos os operadores respondendo sem a transacao
    /// (`EVMReader.sighting == .unknown`, a mesma regra da fila de nonces). O nonce do cancelamento nao fica guardado no
    /// registro da troca: a pergunta leva um nonce que nenhuma transacao tem, e o operador que a conhece (com qualquer nonce)
    /// responde "nao confere" e fica fora das respostas, o que nunca da `.unknown`. Na Ethereum, o cancelamento vai pela rota
    /// privada (`cancellationRoute`), invisivel as fontes publicas enquanto pendente, e sem o nonce nao ha como saber se ele caiu
    /// (a regra da rota privada pede o nonce minerado da conta): false, e a espera segue ate as 24 h.
    ///
    /// Auditoria 5 de 17/12/2026, L-4: the same on every chain whose pending queue is not public (`privateOrderflowChainIDs`:
    /// Ethereum and the single-sequencer L2s): "no source knows it" says nothing there, and the record waits to the 24 h.
    public func transactionUnknown(_ id: String, from: String) async -> Bool {
        guard Self.cancellationRoute(chain) == .publicMempool else { return false }
        guard let chainID = chain.evmChainID, !Self.privateOrderflowChainIDs.contains(chainID) else { return false }
        guard await transactionUnknown(id) else { return false }
        return (try? await services.reader.sighting(id, chain: chain, from: from, nonce: .max)) == .unknown
    }

    public func transactionUnknown(_ id: String) async -> Bool {
        (try? await services.reader.status(of: id, chain: chain)) == .notFound
    }

    /// Auditoria de 17/12/2026, H2: o envio do lote estende a vida dos planos de ordem limite ainda nao enviados destes ids ate
    /// `until` (as duas listas de planos pendentes: so dado publico, nada de chave nem de assinatura).
    public func keepPendingPlans(_ ids: [UUID], until: Date) async {
        await services.pendingOrders.keep(ids, until: until)
        await services.pendingOneInch.keep(ids, until: until)
    }

    /// Redes onde a troca vai para uma fila que robos leem antes do bloco. Na Ethereum ela
    /// vai direto aos construtores (`mevProtected`); nas L2 de sequenciador unico (Arbitrum,
    /// Base, Optimism, Unichain, Linea, e Celo e X Layer desde que passaram ao OP Stack)
    /// nao ha fila publica para ler. Nas demais, a revisao diz que nao ha protecao
    /// (auditoria 4, M2). A CoW, ordem em leilao, nao passa por aqui.
    static let privateOrderflowChainIDs: Set<UInt64> = [1, 42161, 8453, 10, 130, 59144, 42220, 196]

    static func sandwichExposed(_ chain: Chain) -> Bool {
        guard let id = chain.evmChainID else { return false }
        return !privateOrderflowChainIDs.contains(id)
    }

    /// Auditoria 4 de 17/12/2026, INFO d: o app que travou depois do toque numa troca. Nada mais saiu; o dono confere e
    /// envia de novo (nada e perguntado depois).
    public static let lockedSwap = kitText("O app travou antes do envio desta troca, e ela não foi enviada. Desbloqueie e confira a troca antes de enviar de novo.")

    func submitSwap(_ signed: [SignedTransaction], plan: SigningPlan, stillSameSession: (@Sendable () async -> Bool)? = nil) async throws -> [String] {
        let transactions = plan.transactions.compactMap { $0 as? EVMTransaction }
        guard transactions.count == plan.transactions.count else { throw EVMEngineFailure.batchMismatch }
        let ordered = try EVMEngineSupport.pairs(signed, transactions)
        // Na Ethereum a troca vai direto aos construtores de bloco: no mempool publico um
        // robo veria a ordem e faria sanduiche dentro da tolerancia (docs/seguranca.md 4.3).
        let route: EVMBroadcastRoute = chain.evmChainID == 1 ? .mevProtected : .publicMempool
        // Auditoria 5 de 17/12/2026, INFO 1: an earlier attempt of this same signed swap already handed some of it to a
        // broadcast ("Enviar de novo"): a lock now does not mean the swap was not sent.
        let all = ordered.map(\.1.id)
        let handedBefore = await services.broadcastLedger.neverHanded(all).count < all.count
        do {
            return try await EVMEngineSupport.broadcast(ordered, chain: chain, route: route, reader: services.reader, gate: stillSameSession,
                                                        ledger: services.broadcastLedger)
        } catch let stopped as EVMBroadcastStopped {
            var notes = stopped.sent.isEmpty ? [] : [kitText("A autorização do token entrou na rede antes da recusa e continua valendo.")]
            if handedBefore { notes.append(Self.swapMayHaveGone) }
            throw TradeRefusedForSure(reason: Self.lockedSwap, notes: notes, sessionChanged: true,
                                      unbroadcast: await services.broadcastLedger.neverHanded(stopped.unsent))
        }
    }

    /// INFO 1 (17/12/2026): the note of a swap locked on a resend after an earlier attempt handed transactions to the network.
    public static let swapMayHaveGone = kitText("Uma tentativa anterior já transmitiu transações desta troca, e ela pode ter sido enviada. Confira a Atividade antes de enviar de novo.")

    /// Transmite a autorizacao (e o embrulho do nativo), espera confirmar, registra o
    /// appData e envia a ordem assinada. A CoW recusa ordem sem saldo e allowance.
    ///
    /// `steps` e `send`: o andamento para a tela (o passo do envio a CoW e a posicao dele); sem eles, calado (a troca pela CoW).
    /// `confirmedNow`: nas duas, as transacoes de antes acabaram de confirmar no `submitOneInchOrder` (a nova tentativa da
    /// CoW atrasada, `submitRetryingLag`).
    /// `resend` (auditoria 5, INFO 2): an earlier attempt already sent this order to the CoW (the pair's own mark,
    /// `cowSent`), even if this entry lost the mark.
    /// `stop`: o "Cancelar" da tela (`LimitSubmitStop`), so na ordem so da CoW (nas duas, quem confere e o
    /// `submitOneInchOrder`, antes da CoW). A ordem que ja foi (ou pode ter ido) a CoW nunca para por ele.
    func submitLimitOrder(_ signed: [SignedTransaction], plan: SigningPlan, steps: LimitSubmitSteps = .silent,
                          send: (step: LimitSubmitProgress.Step, index: Int) = (.sending, 1), confirmedNow: Bool = false,
                          stop: LimitSubmitStop? = nil, stillSameSession: (@Sendable () async -> Bool)? = nil,
                          beforeBook: (@Sendable () async -> Void)? = nil, swap: Bool = false, resend: Bool = false) async throws -> String {
        // Auditoria 4, INFO d: o motivo da trava (a troca tem o dela).
        let lockedReason = swap ? Self.lockedSwap : RenewBatchDriver.lockedCreate
        guard let entry = await services.pendingOrders.entry(plan.id) else {
            // Auditoria de 17/12/2026, H2: o plano que venceu sem nada enviado (a entrada so fica viva sem envio, e com qualquer
            // envio ate o validTo) e a recusa certa: nada saiu do aparelho, e o lote segue para as outras. So a entrada tirada por
            // uma resposta certa da CoW (`finish`) continua sendo o erro de sempre.
            // Auditoria 3 de 17/12/2026, M-A: a entrada tambem vence no validTo depois de um envio (a ordem, a transacao de antes,
            // a CoW das duas, a 1inch); a marca de envio (`wasSent`, ate 24 h depois do validTo) faz esse caso continuar incerto,
            // e so o plano sem marca de envio nem de fim e a recusa certa.
            let finishedCoW = await services.pendingOrders.wasFinished(plan.id)
            let finishedOneInch = await services.pendingOneInch.wasFinished(plan.id)
            let sentCoW = await services.pendingOrders.wasSent(plan.id)
            let sentOneInch = await services.pendingOneInch.wasSent(plan.id)
            if finishedCoW || finishedOneInch || sentCoW || sentOneInch { throw EVMEngineFailure.pendingOrderMissing }
            // Auditoria 3, L-C: nada deste plano saiu; as transacoes assinadas dele (as autorizacoes) nunca foram transmitidas.
            // Auditoria 4, L-1 e L-3: so as que este motor nunca entregou a uma transmissao, em tentativa nenhuma (a marca de envio
            // que ja caducou nao faz as transmitidas virarem "nunca saiu").
            let unsent = await services.broadcastLedger.neverHanded(zip(plan.transactions, signed).filter { $0.0 is EVMTransaction }.map(\.1.id))
            throw TradeRefusedForSure(reason: EVMEngineMessages.specific(EVMEngineFailure.pendingOrderMissing, chain: chain)
                                      ?? EVMEngineMessages.fallback(.submit, chain: chain), unbroadcast: unsent)
        }
        // Auditoria 5 de 17/12/2026, INFO 2: the order already went (or may have gone) to the book in an earlier attempt: the
        // entry says so, or the caller does (`resend`: the CoW half of a pair whose own entry was pruned and stored again
        // fresh, without the mark).
        let sentBefore = entry.orderSent || resend
        let stop = sentBefore ? nil : stop
        let order = entry.plan
        guard order.signingPlan.transactions.count == plan.transactions.count, signed.count == plan.transactions.count,
              plan.transactions.last is EIP712ValidatedMessage, let signature = signed.last
        else { throw EVMEngineFailure.batchMismatch }
        let prerequisites = plan.transactions.dropLast().compactMap { $0 as? EVMTransaction }
        guard prerequisites.count == order.prerequisiteCount else { throw EVMEngineFailure.batchMismatch }
        var appDataDone = entry.appDataDone
        var justConfirmed = confirmedNow
        // A espera da confirmacao terminou antes, pelo "Cancelar" aceito: as transacoes de antes nao contam como confirmadas.
        var waitCut = false
        if !prerequisites.isEmpty, !entry.prerequisitesDone {
            // No reenvio, o que ja entrou num bloco nao vai de novo (a rede responderia nonce baixo): o
            // recibo em duas fontes basta (terceira passada da auditoria de 03/11/2026).
            var pending: [(EVMTransaction, SignedTransaction)] = []
            var positions: [Int] = []
            // Auditoria 5, L-3: the confirmed one just before the first that goes again (a landed `approve(spender, 0)` makes
            // the `approve(spender, N)` after it one step with it for the gates).
            var landed: EVMTransaction?
            for (offset, pair) in try EVMEngineSupport.pairs(Array(signed.dropLast()), prerequisites).enumerated() {
                if entry.prerequisitesSent, case .confirmed? = try? await services.reader.status(of: pair.1.id, chain: chain) {
                    if pending.isEmpty { landed = pair.0 }
                    continue
                }
                pending.append(pair)
                positions.append(offset + 1)
            }
            // Auditoria 4, L-1: o que esta entrada ja dizia antes desta tentativa (uma transmissao anterior).
            let earlier = entry.prerequisitesSent
            await services.pendingOrders.markPrerequisitesSent(plan.id, restoring: entry)
            let sending = pending, places = positions, landedBefore = landed
            let ids: [String]
            do {
                // Auditoria 3 de 17/12/2026, L-B: a sessao que assinou e conferida logo antes de CADA transmissao (antes, so o
                // condutor do lote, antes da chamada): travou durante a espera da vez, nada mais sai.
                ids = sending.isEmpty ? [] : try await EVMEngineSupport.broadcast(
                    sending, chain: chain, route: .publicMempool, reader: services.reader,
                    beforeEach: { steps.emit(prerequisiteStep(sending[$0].0), at: places[$0]) }, gate: stillSameSession,
                    mayPost: RenewSendGate.mayPost, ledger: services.broadcastLedger, landed: landedBefore
                )
            } catch let stopped as EVMBroadcastStopped {
                throw await sessionStopped(stopped, prerequisites: prerequisites, earlier: earlier, reason: lockedReason)
            }
            if !ids.isEmpty {
                // A espera e o passo dela, depois das transacoes de antes (14/12/2026; antes ficava no numero da ultima).
                steps.emit(.confirming, at: prerequisites.count + 1)
                // O appData (um documento constante) vai a CoW enquanto a rede confirma. So o registro que deu certo conta;
                // o que falhou e feito de novo abaixo, depois da confirmacao, e a recusa sai como sempre.
                let wait = try await confirmAll(ids, registering: appDataDone ? nil : order.appData, stop: stop)
                if wait.registered {
                    await services.pendingOrders.markAppDataDone(plan.id)
                    appDataDone = true
                }
                waitCut = !wait.confirmed
                justConfirmed = wait.confirmed
            }
            if !waitCut { await services.pendingOrders.markPrerequisitesDone(plan.id) }
        }
        // O ponto da decisao do "Cancelar" (`LimitSubmitStop`): o unico, logo antes de a ordem ir a CoW. Aceito antes daqui, nada
        // vai ao livro e a ordem guardada sai, pelo caminho da recusa certa antes de a ordem sair do aparelho (o appData recusado
        // no primeiro envio). A espera cortada so acontece com o pedido aceito, e nunca segue adiante.
        if let stop, waitCut || !stop.pass() {
            await services.pendingOrders.finish(plan.id)
            throw stoppedBeforeBook(prerequisites)
        }
        steps.emit(send.step, at: send.index)
        // Daqui em diante a autorizacao e o embrulho ja estao na rede: a recusa da CoW diz isso.
        let confirmed = confirmedNotes(prerequisites, plan: order)
        // Toda saida depois que a ordem assinada foi (ou pode ter ido) a CoW leva a ordem, para o app
        // acompanhar e o dono cancelar na cadeia (segunda passada da auditoria de 03/11/2026). A recusa diz
        // que a palavra e da CoW; o incerto, que ninguem disse nada (terceira passada).
        let signedOrder = Self.signedOrder(order, chain: chain)
        let refusedSigned = confirmed + [kitText("A ordem já foi assinada, e quem diz que ela foi recusada é a CoW. Para ter certeza de que ela não executa, cancele na cadeia: custa a taxa da rede e não depende da CoW.")]
        let uncertainSigned = confirmed + [kitText("A ordem já foi assinada e pode estar com a CoW. Para ter certeza de que ela não executa, cancele na cadeia: custa a taxa da rede e não depende da CoW.")]
        if !appDataDone {
            do {
                try await services.cow.registerAppData(order.appData, chain: chain)
            } catch CoWClientError.rejected(let type) {
                // No primeiro envio a ordem nem saiu do aparelho, e nao ha o que cancelar. No reenvio ela ja
                // foi a CoW, e a recusa do appData nao diz nada sobre ela.
                guard sentBefore else {
                    await services.pendingOrders.finish(plan.id)
                    throw TradeRefusedForSure(reason: EVMEngineMessages.cowRejection(type), notes: confirmed,
                                              prerequisitesConfirmed: !prerequisites.isEmpty)
                }
                throw TradeSubmissionUncertain(detail: EVMEngineMessages.cowRejection(type), notes: uncertainSigned, signedOrder: signedOrder)
            }
            await services.pendingOrders.markAppDataDone(plan.id)
        }
        // Auditoria 2 de 17/12/2026, item 3: a ordem so da CoW (sem transacao antes) do lote sai ao mesmo tempo que outras; a
        // sessao que assinou e conferida aqui, logo antes do envio ao livro (como o F2 da 1inch), e nao so antes da chamada:
        // o app que travou enquanto as outras saiam nao envia esta. Nada saiu do aparelho; a entrada fica (o reenvio confere).
        // Auditoria 3 de 17/12/2026, L-B: para TODA ordem (antes, so as sem transacao antes: com a autorizacao, a trava durante a
        // espera da confirmacao, ate 5 min, ainda mandava a ordem depois), e para a metade da CoW das duas (`beforeBook`
        // anota `cowSent` so depois desta conferencia).
        if let stillSameSession, !(await stillSameSession()) {
            // Auditoria 5 de 17/12/2026, INFO 1: on a resend the order already went (or may have gone) to the book: a lock now
            // is not "nothing was sent".
            if sentBefore {
                throw TradeSubmissionUncertain(detail: nil, notes: uncertainSigned, signedOrder: signedOrder)
            }
            throw TradeRefusedForSure(reason: lockedReason,
                                      notes: prerequisites.isEmpty ? [] : stoppedBeforeBook(prerequisites).notes,
                                      sessionChanged: true, prerequisitesConfirmed: !prerequisites.isEmpty)
        }
        // Auditoria 4 de 17/12/2026, INFO b: e o envio em lote ainda corre, conferido por ultimo, logo antes do livro (a ordem
        // pode ter esperado a confirmacao da autorizacao por minutos depois de comecar). Parou: nada vai ao livro.
        if !(await RenewSendGate.open()) {
            throw TradeRefusedForSure(reason: RenewSendGate.stoppedReason,
                                      notes: prerequisites.isEmpty ? [] : stoppedBeforeBook(prerequisites).notes,
                                      prerequisitesConfirmed: !prerequisites.isEmpty, senderStopped: true)
        }
        await beforeBook?()
        // Auditoria 4, L-3: a entrada que venceu no meio volta com a marca (a ordem vai sair).
        await services.pendingOrders.markOrderSent(plan.id, restoring: entry)
        let uid: [UInt8]
        do {
            uid = try await submitRetryingLag(order, signature: signature, retry: justConfirmed)
        } catch CoWClientError.rejected("DuplicatedOrder") {
            // A CoW diz que ja tem uma ordem com este UID. Conta como criada so se a consulta pelo UID
            // devolver esta mesma ordem (dono, tokens, valores, prazo).
            guard (try? await services.cow.order(uid: order.uid, chain: chain, expected: order.order)) != nil else {
                throw TradeSubmissionUncertain(detail: nil, notes: uncertainSigned, signedOrder: signedOrder)
            }
            await services.pendingOrders.finish(plan.id)
            return Hex.encode(order.uid, prefix: true)
        } catch CoWClientError.rejected(let type) {
            // Auditoria 4 de 17/12/2026, M-1: no reenvio ("Enviar de novo"), o primeiro envio pode ter entrado (a resposta se
            // perdeu), executado e gasto a autorizacao exata; a CoW recusa entao o reenvio com `InsufficientAllowance` ou
            // `InsufficientBalance`, e isso nao diz que a ordem nao existe. Como no `DuplicatedOrder` e na 1inch
            // (`oneInchOutcome(resend:)`): a CoW tem o UID, criada; nao tem (404), a recusa certa; sem resposta, incerta.
            // Auditoria 5 de 17/12/2026, L-2: "the book has it" is the order read back by its UID and checked against the signed
            // one (owner, tokens, amounts, deadline), as in `DuplicatedOrder`; any 2xx alone never was. Not having it is two 404
            // reads `absentRecheck` apart (as `bookRefusesForGood`). Anything else (another order, another UID, a body that does
            // not read, no answer) is uncertain.
            if sentBefore {
                switch await bookCopy(of: order) {
                case .present:
                    await services.pendingOrders.finish(plan.id)
                    return Hex.encode(order.uid, prefix: true)
                case .absent:
                    break
                case .unknown:
                    throw TradeSubmissionUncertain(detail: EVMEngineMessages.cowRejection(type), notes: uncertainSigned, signedOrder: signedOrder)
                }
            }
            await services.pendingOrders.finish(plan.id)
            throw TradeRefusedForSure(reason: EVMEngineMessages.cowRejection(type), notes: refusedSigned, signedOrder: signedOrder,
                                      prerequisitesConfirmed: !prerequisites.isEmpty)
        } catch CoWClientError.uidMismatch {
            // A CoW respondeu outro UID: ela nao esta falando desta ordem, nao recusou, e a desta pode estar com ela.
            throw TradeSubmissionUncertain(detail: kitText("A CoW respondeu com outro código para esta ordem, e o app não a dá como criada."),
                                           notes: uncertainSigned, signedOrder: signedOrder)
        } catch {
            throw TradeSubmissionUncertain(detail: (EVMEngineMessages.userFacing(error, .submit, chain: chain) as? LocalizedError)?.errorDescription,
                                           notes: uncertainSigned, signedOrder: signedOrder)
        }
        guard uid == order.uid else {
            throw TradeSubmissionUncertain(detail: kitText("A CoW respondeu com outro código para esta ordem, e o app não a dá como criada."),
                                           notes: uncertainSigned, signedOrder: signedOrder)
        }
        await services.pendingOrders.finish(plan.id)
        return Hex.encode(uid, prefix: true)
    }

    /// Auditoria 5 de 17/12/2026, L-2: what the CoW book says of this signed order, read by its UID.
    enum BookCopy: Equatable { case present, absent, unknown }

    /// `present`: the book returns this very order (`order(uid:expected:)`, the UID and the signed terms checked). `absent`:
    /// 404 on two reads `absentRecheck` apart (a 404 then the order is `present`: the API was behind). Anything else:
    /// `unknown`.
    func bookCopy(of order: CoWLimitOrderPlan) async -> BookCopy {
        for read in 0..<2 {
            if read > 0 {
                do { try await services.pause(services.absentRecheck) } catch { return .unknown }
            }
            do {
                _ = try await services.cow.order(uid: order.uid, chain: chain, expected: order.order)
                return .present
            } catch HTTPClient.Failure.status(404) {
                continue
            } catch {
                return .unknown
            }
        }
        return .absent
    }

    /// O que confirmou antes de a ordem ir a CoW: a autorizacao (sem valor) e o embrulho do nativo
    /// (o deposito no contrato embrulhado, com valor).
    func confirmedNotes(_ prerequisites: [EVMTransaction], plan: CoWLimitOrderPlan) -> [String] {
        var notes: [String] = []
        if prerequisites.contains(where: { $0.value.isZero }) {
            notes.append(kitText("A autorização do token entrou na rede antes da recusa e continua valendo."))
        }
        if let wrapped = CoWProtocol.wrappedNative(on: chain),
           prerequisites.contains(where: { $0.to == wrapped.contract && !$0.value.isZero }) {
            notes.append(kitText("Antes da recusa, o \(Asset.native(chain).symbol) virou \(wrapped.symbol): ele está na carteira."))
        }
        return notes
    }

    /// A ordem assinada que a CoW diz ter recusado, como uma ordem aberta: so o cancelamento na
    /// cadeia, que nao passa por ela.
    static func signedOrder(_ plan: CoWLimitOrderPlan, chain: Chain) -> OpenOrder {
        let order = plan.order
        return OpenOrder(
            id: Hex.encode(plan.uid, prefix: true), chain: chain,
            sellAssetID: assetID(order.sellToken, chain: chain), buyAssetID: assetID(order.buyToken, chain: chain),
            remainingSell: order.sellAmount, minimumBuy: order.buyAmount,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(order.validTo)), sources: 1,
            cancellations: [.onchain], totalSell: order.sellAmount
        )
    }

    /// true: confirmou. false: o "Cancelar" foi aceito (`stop`) e a espera terminou antes, sem dizer nada da transacao (ela
    /// continua na rede, e a fila de nonces continua acompanhando). O pedido e conferido a cada volta, antes de cada leitura.
    /// A espera de uma transacao so (`waitForConfirmations`, a mesma regra e o mesmo prazo).
    @discardableResult
    func waitForConfirmation(_ id: String, stop: LimitSubmitStop? = nil) async throws -> Bool {
        try await waitForConfirmations([id], stop: stop)
    }

    /// As transacoes de antes da ordem (14/12/2026). Elas saem da mesma conta em nonces seguidos (`broadcast`, na ordem do
    /// plano), e a de nonce maior so entra num bloco depois de todas as de antes: a espera pergunta so pela ULTIMA ate ela
    /// confirmar (ou falhar), e entao faz UMA passada pelas outras. Alguma falhou: a mesma falha de sempre. Alguma ainda sem
    /// confirmar (os tres operadores ainda nao combinam, um 429): so essas seguem sendo perguntadas, ate o prazo. Antes todas
    /// eram perguntadas ao mesmo tempo, a cada volta, nos mesmos RPCs publicos: nas duas (duas a quatro transacoes, mais o
    /// appData), cada leitura ficava mais lenta, e a espera de "cinco minutos" chegou a 13 (o relato de um dono no Android).
    /// A regra de cada leitura nao muda (`EVMReader.status`: o recibo em tres operadores e a ponta de dois): nenhuma
    /// transacao e dada como confirmada sem a leitura dela dizer isso. O prazo e o de `EVMConfirmationPolicy`: as
    /// tentativas ou o relogio, o que vier primeiro, e entao `prerequisiteTimedOut`, como antes.
    /// true: todas confirmaram. false: o "Cancelar" foi aceito (`stop`) e a espera terminou antes, sem dizer nada das
    /// transacoes (elas continuam na rede, e a fila de nonces continua acompanhando). O pedido e conferido a cada volta.
    @discardableResult
    func waitForConfirmations(_ ids: [String], stop: LimitSubmitStop? = nil) async throws -> Bool {
        guard let last = ids.last else { return true }
        let policy = services.confirmation
        let start = policy.clock()
        var waiting = [last]
        var earlier = Array(ids.dropLast())
        var attempts = 0
        // A primeira leitura e a passada pelas outras, logo depois de a ultima confirmar, saem sem pausa.
        var pause = false
        while true {
            if stop?.requested == true { return false }
            if pause {
                guard attempts < policy.attempts, policy.clock() - start < policy.deadline else {
                    throw EVMEngineFailure.prerequisiteTimedOut
                }
                try await policy.sleep(policy.interval)
                if stop?.requested == true { return false }
            }
            attempts += 1
            // Uma de cada vez: nunca mais de uma leitura de recibo desta espera no ar.
            var still: [String] = []
            for id in waiting {
                switch try? await services.reader.status(of: id, chain: chain) {
                case .confirmed?: continue
                case .failed?: throw EVMEngineFailure.prerequisiteFailed
                case .pending?, .notFound?, nil: still.append(id)
                }
            }
            waiting = still
            if waiting.isEmpty {
                guard !earlier.isEmpty else { return true }
                waiting = earlier
                earlier = []
                pause = false
            } else {
                pause = true
            }
        }
    }

    /// A espera das transacoes de antes e, ao mesmo tempo, o registro do appData da CoW (`registering`; nil: nada a
    /// registrar). Devolve se o registro deu certo. O erro do registro nao sai daqui: quem chama registra de novo depois da
    /// confirmacao, pelo caminho de sempre, e nenhuma recusa e dita antes de a espera terminar. Se a espera falha, o erro
    /// dela sai, como antes, e o registro em curso e cancelado.
    /// `confirmed`: false so com o "Cancelar" aceito (`stop`), que termina a espera antes.
    func confirmAll(_ ids: [String], registering appData: CoWAppData?,
                    stop: LimitSubmitStop? = nil) async throws -> (registered: Bool, confirmed: Bool) {
        async let registered = registerQuietly(appData)
        let confirmed = try await waitForConfirmations(ids, stop: stop)
        return (await registered, confirmed)
    }

    static let stoppedReason = kitText("A ordem não foi enviada a nenhum livro, e a assinatura dela foi descartada.")

    /// Auditoria 3 de 17/12/2026, L-B: a transmissao parou antes de uma transacao porque a sessao mudou. A recusa certa de "o app
    /// travou" (`sessionChanged`), com o que ja saiu numa nota (fica na rede) e os ids que nunca sairam (`unbroadcast`, o lote
    /// os tira da fila de nonces).
    ///
    /// Auditoria 4 de 17/12/2026, L-1: `earlier`, alguma transacao deste plano ja foi transmitida numa tentativa anterior (a
    /// lista desta tentativa traz de volta as transmitidas ainda sem recibo): `unbroadcast` vazio, e a nota do que ja esta na
    /// rede sempre. Fora isso, so as que este motor nunca entregou a uma transmissao (`EVMBroadcastLedger`). INFO b: parado pelo
    /// envio em lote (`senderStopped`), a mesma forma, com a marca dele em vez da sessao.
    func sessionStopped(_ stopped: EVMBroadcastStopped, prerequisites: [EVMTransaction], earlier: Bool,
                        reason: String = RenewBatchDriver.lockedCreate) async -> TradeRefusedForSure {
        let notes = stopped.sent.isEmpty && !earlier ? [] : stoppedBeforeBook(prerequisites).notes
        let unsent = earlier ? [] : await services.broadcastLedger.neverHanded(stopped.unsent)
        if stopped.senderStopped {
            return TradeRefusedForSure(reason: RenewSendGate.stoppedReason, notes: notes, unbroadcast: unsent, senderStopped: true)
        }
        return TradeRefusedForSure(reason: reason, notes: notes, sessionChanged: true, unbroadcast: unsent)
    }

    /// O "Cancelar" aceito antes do ponto: a recusa certa, com o que ja foi a rede antes (nao e desfeito) numa linha so.
    func stoppedBeforeBook(_ prerequisites: [EVMTransaction]) -> TradeRefusedForSure {
        let approved = prerequisites.contains { $0.value.isZero }
        let wrapped = CoWProtocol.wrappedNative(on: chain).flatMap { token in
            prerequisites.contains { $0.to == token.contract && !$0.value.isZero } ? token : nil
        }
        var notes: [String] = []
        if let wrapped {
            let native = Asset.native(chain).symbol
            notes.append(approved
                ? kitText("O que já foi para a rede fica lá, e a taxa foi paga: o \(native) vira \(wrapped.symbol) e fica na carteira, e a autorização fica no valor exato desta ordem. A próxima ordem deste token ajusta esse valor.")
                : kitText("O que já foi para a rede fica lá, e a taxa foi paga: o \(native) vira \(wrapped.symbol) e fica na carteira."))
        } else if approved {
            notes.append(kitText("A autorização já enviada fica na rede, no valor exato desta ordem, e a taxa dela foi paga. A próxima ordem deste token ajusta esse valor."))
        }
        return TradeRefusedForSure(reason: Self.stoppedReason, notes: notes, stoppedByOwner: true)
    }

    private func registerQuietly(_ appData: CoWAppData?) async -> Bool {
        guard let appData else { return false }
        do {
            try await services.cow.registerAppData(appData, chain: chain)
            return true
        } catch {
            return false
        }
    }

    /// Quantas vezes a mesma ordem assinada vai de novo, e com que intervalo, quando a CoW responde "sem autorizacao" ou
    /// "sem saldo" logo depois de a autorizacao (ou o embrulho) confirmar: o no da CoW pode estar atras dos nossos tres
    /// operadores. Os mesmos bytes, nada assinado de novo; so esses dois motivos.
    static let lagRetries = 2
    static let lagRetryInterval: Duration = .seconds(3)
    static let lagRefusals: Set<String> = ["InsufficientAllowance", "InsufficientBalance"]

    /// O envio da ordem assinada a CoW. `retry`: as transacoes de antes acabaram de confirmar nesta chamada; so entao a recusa
    /// por autorizacao ou saldo e tentada de novo, ate `lagRetries` vezes. Qualquer outra resposta (outra recusa, o
    /// DuplicatedOrder, a falta de resposta) sai na hora, e a ultima recusa sai como a de sempre.
    func submitRetryingLag(_ order: CoWLimitOrderPlan, signature: SignedTransaction, retry: Bool) async throws -> [UInt8] {
        var retries = 0
        while true {
            do {
                return try await services.cow.submit(order, signature: signature)
            } catch CoWClientError.rejected(let type) where retry && retries < Self.lagRetries && Self.lagRefusals.contains(type) {
                retries += 1
                try await services.pause(Self.lagRetryInterval)
            }
        }
    }

    /// O passo do andamento de uma transacao de antes: o embrulho do nativo (deposito com valor no contrato embrulhado, como
    /// `confirmedNotes`) ou a autorizacao.
    func prerequisiteStep(_ transaction: EVMTransaction) -> LimitSubmitProgress.Step {
        if let wrapped = CoWProtocol.wrappedNative(on: chain), transaction.to == wrapped.contract, !transaction.value.isZero {
            return .wrapping(native: Asset.native(chain).symbol, wrapped: wrapped.symbol)
        }
        return .approving
    }

    // MARK: Ordens abertas

    /// As ordens abertas do dono na CoW, a unica fonte do livro de ordens: cada uma com o
    /// UID conferido, o que falta vender e o minimo pelo preco gravado. Cancela pela CoW
    /// (gratis, sem garantia) ou na cadeia (garantido, com taxa). Sem dizer, a 1inch fica de fora (`includeOneInch`).
    public func openOrders(account: DerivedAccount) async throws -> [OpenOrder] {
        try await openOrders(account: account, includeOneInch: false)
    }

    /// `includeOneInch`: junta as da 1inch (`mergeOneInch`). So na conta que ja usou a 1inch nesta rede: a lista rele a cada
    /// 6 segundos, e o endereco de quem nunca usou a 1inch nao vai a ela (pentest de 29/11/2026).
    public func openOrders(account: DerivedAccount, includeOneInch: Bool) async throws -> [OpenOrder] {
        do {
            guard supportsLimitOrders else { throw EVMEngineFailure.limitOrdersUnavailable }
            let owner = try EVMEngineSupport.account(account, chain: chain)
            let orders = try await services.cow.openOrders(owner: owner.address, chain: chain).map(Self.openOrder(chain: chain))
            guard includeOneInch else { return orders }
            return await mergeOneInch(cow: orders, owner: owner.address)
        } catch {
            throw EVMEngineMessages.userFacing(error, .cancellation, chain: chain)
        }
    }

    /// A faixa do invalidador da 1inch desta conta, na rede (as duas fontes do leitor).
    public func oneInchSlotState(account: DerivedAccount, slot: UInt64) async throws -> OneInchNonces.SlotState {
        guard OneInchProtocol.deployed(chain), OneInchNonces.slotRange.contains(slot) else { throw EVMEngineFailure.invalidOrderReference }
        let owner = try EVMEngineSupport.account(account, chain: chain).address
        return OneInchNonces.state(ofWord: try await services.oneInchChain.oneInchSlotWord(chain: chain, owner: owner, slot: slot))
    }

    /// O mesmo, estrito: fontes discordando, erro (o "Refazer quando vencer" nunca le a duvida como "aberta").
    public func oneInchSlotStateStrict(account: DerivedAccount, slot: UInt64) async throws -> OneInchNonces.SlotState {
        guard OneInchProtocol.deployed(chain), OneInchNonces.slotRange.contains(slot) else { throw EVMEngineFailure.invalidOrderReference }
        let owner = try EVMEngineSupport.account(account, chain: chain).address
        return OneInchNonces.state(ofWord: try await services.oneInchChain.oneInchSlotWordStrict(chain: chain, owner: owner, slot: slot))
    }

    public func cowFilledStrict(id: String, account: DerivedAccount) async throws -> BigUInt {
        guard supportsLimitOrders, id.hasPrefix("0x"), let uid = Hex.decode(id), uid.count == CoWProtocol.uidLength,
              CoWProtocol.owner(ofUID: uid) == (try EVMEngineSupport.account(account, chain: chain).address)
        else { throw EVMEngineFailure.invalidOrderReference }
        return try await services.chainState.cowFilledAmountStrict(chain: chain, uid: uid)
    }

    /// A janela da busca do `OrderFilled` sem um ponto de partida (o app acabou de abrir): os ultimos blocos. E quantos
    /// blocos uma passada le, do ponto de partida em diante (a passada seguinte continua).
    static let fillSearchWindow: UInt64 = 5_000
    static let fillSearchPerPass: UInt64 = 10_000

    /// A busca do `OrderFilled` de uma ordem da 1inch cuja faixa fechou so com o bit 0 (a palavra 1 nao prova execucao: o
    /// `cancelOrder` avulso liga o mesmo bit). Do bloco em que este processo a viu aberta pela ultima vez
    /// (`OneInchFillMemory`), ou dos ultimos `fillSearchWindow` blocos, ate o ultimo das duas fontes. true: achado nas duas
    /// fontes, executou. false: nao achado no que foi lido (nada se afirma). nil: sem resposta.
    func searchOneInchFill(owner: EVMAddress, orderHash: [UInt8], slot: UInt64) async -> Bool? {
        guard orderHash.count == 32 else { return nil }
        let memory = services.fillMemory
        if memory.searched(chain: chain, owner: owner, slot: slot) { return false }
        guard let head = try? await services.chainState.latestBlockNumber(chain: chain) else { return nil }
        let window = head > Self.fillSearchWindow ? head - Self.fillSearchWindow : 0
        let oldest = head > OneInchFillMemory.maxSpan ? head - OneInchFillMemory.maxSpan : 0
        let from = max(memory.block(chain: chain, owner: owner, slot: slot).map { $0 + 1 } ?? window, oldest)
        // O ultimo bloco das duas fontes ainda e o da leitura em que a ordem estava aberta (uma fonte atrasada): nada a ler
        // agora, e a busca volta na proxima passada.
        guard from <= head else { return nil }
        let to = min(head, from + Self.fillSearchPerPass - 1)
        do {
            if try await services.oneInchChain.oneInchFilled(chain: chain, orderHash: orderHash, from: from, to: to) { return true }
        } catch {
            return nil
        }
        memory.note(chain: chain, owner: owner, slot: slot, block: to)
        // Lido ate o ultimo bloco sem achar: a busca nao volta neste processo (a faixa ja estava fechada nas duas fontes).
        if to == head { memory.noteSearched(chain: chain, owner: owner, slot: slot) }
        return false
    }

    public func oneInchProgress(_ order: OpenOrder, slot: UInt64, account: DerivedAccount) async throws -> OrderProgress {
        do {
            guard OneInchProtocol.deployed(chain), order.venue == .oneInch, order.chain.id == chain.id, OneInchNonces.slotRange.contains(slot),
                  order.id.hasPrefix("0x"), let hash = Hex.decode(order.id), hash.count == 32
            else { throw EVMEngineFailure.invalidOrderReference }
            let owner = try EVMEngineSupport.account(account, chain: chain).address
            let word = try await services.oneInchChain.oneInchSlotWordStrict(chain: chain, owner: owner, slot: slot)
            let total = order.totalSell ?? order.remainingSell
            func progress(_ state: OrderProgress.State) -> OrderProgress {
                // Inteira, de uma vez: executada, vendeu tudo e recebeu pelo menos o minimo gravado.
                OrderProgress(id: order.id, state: state, totalSell: total, soldSell: state == .filled ? total : 0,
                              receivedBuy: state == .filled ? order.minimumBuy : 0, minimumBuy: order.minimumBuy, expiresAt: order.expiresAt)
            }
            switch OneInchNonces.state(ofWord: word) {
            case .open:
                // O prazo pela hora da rede; sem ela, segue aberta.
                if let expiresAt = order.expiresAt, let clock = await chainTime(),
                   clock.timeIntervalSince1970 > expiresAt.timeIntervalSince1970 + SignedOrders.expiryMargin { return progress(.expired) }
                return progress(.open)
            case .cancelled:
                return progress(.cancelled)
            case .filled, .endedElsewhere:
                // So com o `OrderFilled` achado: a faixa fechada sozinha nao diz que executou.
                guard await searchOneInchFill(owner: owner, orderHash: hash, slot: slot) == true else { throw EVMEngineFailure.invalidOrderReference }
                return progress(.filled)
            }
        } catch {
            throw EVMEngineMessages.userFacing(error, .orderProgress, chain: chain)
        }
    }

    /// A descoberta da sessao da fria: a lista da 1inch deste dono nesta rede (a mesma do cache de 5 minutos, `OneInchOrdersCache`)
    /// tem alguma ordem com a forma da Escalibur. A mesma entrada e a mesma espera depois de uma falha: no maximo uma chamada
    /// por dono e rede a cada janela, e nenhuma enquanto a 1inch esta na espera (a falha guardada volta sem chamar).
    public func hasOneInchOrders(account: DerivedAccount) async throws -> Bool {
        guard OneInchProtocol.supports(chain) else { return false }
        let owner = try EVMEngineSupport.account(account, chain: chain).address
        return !(try await oneInchListing(owner: owner).orders.isEmpty)
    }

    static func openOrder(chain: Chain) -> (CoWOrderStatus) -> OpenOrder {
        { status in
            let remaining = status.remainingSellAmount
            // O minimo pelo que falta: a mesma razao da ordem assinada, para cima.
            let minimum = status.sellAmount.isZero ? BigUInt()
                : (status.buyAmount * remaining + status.sellAmount - BigUInt(1)) / status.sellAmount
            var order = OpenOrder(
                id: Hex.encode(status.uid, prefix: true), chain: chain,
                sellAssetID: assetID(status.sellToken, chain: chain), buyAssetID: assetID(status.buyToken, chain: chain),
                remainingSell: remaining, minimumBuy: minimum,
                expiresAt: Date(timeIntervalSince1970: TimeInterval(status.validTo)), sources: 1,
                cancellations: [.offchain, .onchain], totalSell: status.sellAmount, receivedBuy: status.executedBuyAmount,
                createdAt: status.creationDate
            )
            // O minimo da ordem inteira, o assinado: o alto da folha (`OpenOrder.headline`) o mostra com o total.
            order.totalMinimumBuy = status.buyAmount
            return order
        }
    }

    /// O `Asset.id` de um token da ordem: a sentinela da CoW e o nativo; o resto, o token
    /// da lista (ou rede e contrato, fora dela).
    static func assetID(_ token: EVMAddress, chain: Chain) -> String {
        if token == CoWProtocol.buyNativeToken { return Asset.native(chain).id }
        return TokenRegistry.find(chainID: chain.id, contract: token.checksummed)?.id ?? "\(chain.id):\(token.checksummed)"
    }

    /// Fora da cadeia: o `OrderCancellations` da CoW. Na cadeia: `invalidateOrder(uid)`,
    /// com o gas da chamada exata e o nonce de duas fontes.
    public func planCancel(
        _ order: OpenOrder, walletID: UUID, account: DerivedAccount, via: OpenOrder.Cancellation, nonceQueue: PendingNonceQueue?
    ) async throws -> SigningPlan {
        if order.venue == .oneInch {
            return try await planOneInchCancel([order], walletID: walletID, account: account, nonceQueue: nonceQueue)
        }
        switch via {
        case .offchain:
            return try planLimitOrderCancellation(walletID: walletID, account: account, orderUIDs: [order.id])
        case .onchain:
            do {
                guard supportsLimitOrders, order.chain.id == chain.id else { throw EVMEngineFailure.limitOrdersUnavailable }
                let owner = try EVMEngineSupport.account(account, chain: chain)
                guard order.id.hasPrefix("0x"), let uid = Hex.decode(order.id), uid.count == CoWProtocol.uidLength else {
                    throw EVMEngineFailure.invalidOrderReference
                }
                // A base da prova (pentest final de 07/12/2026): o `filledAmount` num bloco fixado, igual nas duas fontes, logo
                // antes do `invalidateOrder`, que grava o maximo por cima. Sem ela (a rede nao respondeu), o cancelamento sai
                // do mesmo jeito, com a nota na revisao: nada segura o cancelamento de uma ordem que ja existe.
                async let baseRead: CoWCancelBase? = try? await services.chainState.cowCancelBase(chain: chain, uid: uid)
                let state = try await services.chainState.readCancellation(
                    chain: chain, owner: owner.address, uid: uid, localNextNonce: nonceQueue?.nextNonce
                ).applying(nonceQueue)
                let base = await baseRead
                let plan = try CoWPlanner.planOnchainCancellation(walletID: walletID, account: owner, chain: chain, uid: uid, state: state,
                                                                  unproven: base == nil)
                await services.pendingOneInch.storeCoWCancel(id: plan.id, uid: uid, base: base)
                return plan
            } catch {
                throw EVMEngineMessages.userFacing(error, .cancellation, chain: chain)
            }
        }
    }

    public func onChainState(_ order: OpenOrder) async throws -> SignedOrderChainState {
        guard supportsLimitOrders, order.chain.id == chain.id, order.id.hasPrefix("0x"), let uid = Hex.decode(order.id),
              uid.count == CoWProtocol.uidLength else { throw EVMEngineFailure.invalidOrderReference }
        async let filled = services.chainState.cowFilledAmount(chain: chain, uid: uid)
        async let seconds = services.chainState.latestBlockTimestamp(chain: chain)
        return SignedOrderChainState(filled: try await filled, chainTime: Date(timeIntervalSince1970: TimeInterval(try await seconds)))
    }

    /// O cancelamento assinado: o fora da cadeia vai a CoW e devolve os UIDs; o da cadeia
    /// e transmitido pela rota publica e devolve o id da transacao.
    func submitCancellation(_ signed: [SignedTransaction], plan: SigningPlan) async throws -> [String] {
        if plan.transactions.first is EIP712ValidatedMessage {
            try await submitLimitOrderCancellation(signed, plan: plan)
            guard let message = plan.transactions.first as? EIP712ValidatedMessage,
                  case .array(let items)? = message.typedData.message["orderUids"]
            else { throw EVMEngineFailure.batchMismatch }
            return items.compactMap { if case .string(let text) = $0 { return text } else { return nil } }
        }
        let transactions = plan.transactions.compactMap { $0 as? EVMTransaction }
        guard transactions.count == 1, plan.transactions.count == 1, transactions[0].to == CoWProtocol.settlement else {
            throw EVMEngineFailure.batchMismatch
        }
        let ordered = try EVMEngineSupport.pairs(signed, transactions)
        return try await EVMEngineSupport.broadcast(ordered, chain: chain, route: .publicMempool, reader: services.reader)
    }

    // MARK: Cancelamento fora da cadeia

    /// Plano de cancelamento das ordens limite pela API da CoW: `OrderCancellations`
    /// assinado em EIP-712, sem taxa de rede. Nao e garantido: se um solver ja estiver
    /// liquidando, a ordem ainda pode executar (a revisao diz isso). O cancelamento
    /// garantido e `invalidateOrder` na cadeia (`CoWPlanner.planOnchainCancellation`).
    ///
    /// `orderUIDs` sao os UIDs em hex com `0x`, como `submit` devolve.
    public func planLimitOrderCancellation(walletID: UUID, account: DerivedAccount, orderUIDs: [String]) throws -> SigningPlan {
        do {
            guard supportsLimitOrders else { throw EVMEngineFailure.limitOrdersUnavailable }
            let owner = try EVMEngineSupport.account(account, chain: chain)
            let uids = try orderUIDs.map { text -> [UInt8] in
                guard text.hasPrefix("0x"), let bytes = Hex.decode(text), bytes.count == CoWProtocol.uidLength else {
                    throw EVMEngineFailure.invalidOrderReference
                }
                return bytes
            }
            return try CoWPlanner.planOffchainCancellation(walletID: walletID, account: owner, chain: chain, uids: uids)
        } catch {
            throw EVMEngineMessages.userFacing(error, .cancellation, chain: chain)
        }
    }

    /// Envia o cancelamento assinado a CoW. Os UIDs e o dono saem do proprio plano, e o
    /// cliente confere a assinatura contra o digesto recalculado antes de enviar.
    public func submitLimitOrderCancellation(_ signed: [SignedTransaction], plan: SigningPlan) async throws {
        do {
            let (uids, owner) = try offchainCancellationParts(signed, plan: plan)
            try await services.cow.cancel(uids: uids, chain: chain, owner: owner, signature: signed[0])
        } catch {
            throw EVMEngineMessages.userFacing(error, .cancellation, chain: chain)
        }
    }

    /// Os UIDs e o dono do `OrderCancellations` do plano, conferidos (uma mensagem, uma assinatura, so UIDs da CoW).
    func offchainCancellationParts(_ signed: [SignedTransaction], plan: SigningPlan) throws -> ([[UInt8]], EVMAddress) {
        guard plan.chain.id == chain.id, plan.review.kind == .cancelOrder, plan.transactions.count == 1, signed.count == 1,
              let message = plan.transactions.first as? EIP712ValidatedMessage,
              message.typedData.primaryType == "OrderCancellations",
              case .array(let items)? = message.typedData.message["orderUids"]
        else { throw EVMEngineFailure.batchMismatch }
        let uids = try items.map { item -> [UInt8] in
            guard case .string(let text) = item, let bytes = Hex.decode(text), bytes.count == CoWProtocol.uidLength else {
                throw EVMEngineFailure.invalidOrderReference
            }
            return bytes
        }
        return (uids, message.account.address)
    }

    // MARK: Cancelamento fora da cadeia em lote ("Renovar todas", pedido do dono, 14/12/2026)

    /// A hora do aceite do cancelamento fora da cadeia: a maior entre o relogio do aparelho (`limitClock`) e a hora da rede lida
    /// logo depois do aceite (o ultimo bloco, o maior das duas fontes, `newestBlockTimestamp`). A prova conta 300 s DESTA hora contra o tempo de um bloco
    /// definitivo. Correcao E de 14/12/2026: sem a hora da rede, nil, e nada e anotado (antes, o relogio mais 120 s: um relogio
    /// atrasado mais que isso encurtava a folga). O cancelamento ja foi aceito; a hora vem depois, pela espera.
    func offchainAcceptedAt() async -> Date? {
        guard let time = await acceptanceChainTime() else { return nil }
        return CancellationWait.offchainAcceptedAt(device: services.limitClock(), chain: time)
    }

    /// A hora da rede para o aceite (pentest de 15/12/2026, A12): o MAIOR tempo do ultimo bloco das duas fontes que concordam.
    /// O menor (`chainTime`) encurtava a folga de 300 s da prova quando uma fonte estava atrasada.
    public func acceptanceChainTime() async -> Date? {
        guard let seconds = try? await services.chainState.newestBlockTimestamp(chain: chain) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    public func planCoWOffchainCancellation(walletID: UUID, account: DerivedAccount, uids: [String]) async throws -> SigningPlan {
        try planLimitOrderCancellation(walletID: walletID, account: account, orderUIDs: uids)
    }

    /// O envio do `OrderCancellations` do lote, com a resposta separada: aceito (uma referencia por UID, com a hora do aceite),
    /// recusado com certeza (4xx da CoW, ou parado antes de sair: assinatura que nao confere, host fora da lista) ou sem
    /// resposta certa (sem rede, prazo, 5xx, 429). O incerto nunca vira aceito aqui: quem chama confere na API depois.
    public func submitCoWOffchainCancellation(_ signed: [SignedTransaction], plan: SigningPlan) async -> CoWOffchainCancelOutcome {
        let uids: [[UInt8]]
        let owner: EVMAddress
        do { (uids, owner) = try offchainCancellationParts(signed, plan: plan) } catch {
            return .refused(EVMEngineMessages.userFacing(error, .cancellation, chain: chain).localizedDescription)
        }
        do {
            try await services.cow.cancel(uids: uids, chain: chain, owner: owner, signature: signed[0])
        } catch {
            let text = EVMEngineMessages.userFacing(error, .cancellation, chain: chain).localizedDescription
            switch error {
            case CoWClientError.rejected, CoWClientError.malformedSignature, HTTPClient.Failure.hostNotAllowed:
                return .refused(text)
            case HTTPClient.Failure.status(let code) where (400..<500).contains(code) && code != 429:
                return .refused(text)
            default:
                return .uncertain(text)
            }
        }
        guard let accepted = await offchainAcceptedAt() else {
            return .acceptedWithoutTime(uids.map { Hex.encode($0, prefix: true).lowercased() })
        }
        return .accepted(uids.map { CoWCancelReference(offchainUID: $0, acceptedAt: accepted) })
    }
}

extension TradeChainState {
    /// O mesmo estado com outro estado de rede (a fila local aplicada).
    func replacingNetwork(_ network: EVMNetworkState) -> TradeChainState {
        TradeChainState(
            network: network, sellToken: sellToken, routerHasCode: routerHasCode, routerPin: routerPin, simulations: simulations,
            approveL1DataFee: approveL1DataFee, swapL1DataFee: swapL1DataFee, approveL1Gas: approveL1Gas, swapL1Gas: swapL1Gas,
            permit2: permit2, permit2L1DataFee: permit2L1DataFee, permit2L1Gas: permit2L1Gas
        )
    }
}

/// A leitura do pin do router ja na cotacao (`EVMTradeEngine.droppingUnpinned`). Fora do `EVMTradeChainReading` de proposito:
/// o leitor que nao a tem (os testes com respostas gravadas) so nao tira ninguem da rodada, e o plano confere do mesmo jeito.
protocol EVMRouterPinReading: Sendable {
    /// O que a cadeia devolve para a consulta de pin e o esperado, em duas fontes concordando.
    func quotePinMatches(chain: Chain, router: EVMAddress, query: TradePinQuery, expected: EVMAddress) async throws -> Bool
}

extension TradeStateReader: EVMRouterPinReading {}

// MARK: Taxa do token na transferencia (pedido do dono, 08/12/2026)

extension EVMTradeEngine {
    /// O contrato de um token que passa pela sonda da taxa: fora da lista verificada, ou da lista marcado como token com taxa
    /// (`TokenRegistry.transferFeeContracts`, o KISHU desde 08/12/2026). `nil` para a moeda nativa e os outros da lista: as
    /// trocas de USDC, USDT, WETH e afins nao ganham leitura a mais.
    static func unlistedToken(_ asset: EVMResolvedAsset, chain: Chain) -> EVMAddress? {
        guard case .token(let token) = asset else { return nil }
        let checksummed = token.contract.checksummed
        guard TokenRegistry.find(chainID: chain.id, contract: checksummed) == nil
                || TokenRegistry.chargesTransferFee(chainID: chain.id, contract: checksummed) else { return nil }
        return token.contract
    }

    /// A taxa que o token vendido e o comprado cobram em cada transferencia, quando algum esta fora da lista: a sonda em duas
    /// fontes (`TradeStateReader.transferFee`), guardada na sessao. `fresh` (o plano): mede de novo e guarda.
    ///
    /// As travas da compra: o token que nao pode ser mandado ao pool na sonda (nao se vende) e o que cobra mais de 30% na
    /// compra ou na venda nao sao comprados. Na venda do que o dono ja tem nada e barrado aqui: a simulacao decide. `nil`:
    /// os dois da lista, ou nada medido (sem par, fontes que discordam): segue como antes, e a simulacao em duas fontes
    /// continua sendo a trava.
    enum FeeReadMode: Sendable { case cached, fresh, cacheOnly }

    func transferFee(_ context: EVMTradeContext, fresh: Bool) async throws -> TradeTransferFee? {
        try await transferFee(context, mode: fresh ? .fresh : .cached)
    }

    /// `cacheOnly`: so o que a sessao guardou, sem ler a rede; algum token fora da lista sem leitura guardada, `nil`.
    func transferFee(_ context: EVMTradeContext, mode: FeeReadMode) async throws -> TradeTransferFee? {
        let sellToken = Self.unlistedToken(context.sell, chain: chain)
        let buyToken = Self.unlistedToken(context.buy, chain: chain)
        guard sellToken != nil || buyToken != nil else { return nil }
        let intent = context.intent
        async let soldRead = feeReading(sellToken, intent: intent, mode: mode)
        async let boughtRead = feeReading(buyToken, intent: intent, mode: mode)
        let (sold, bought) = await (soldRead, boughtRead)
        if mode == .cacheOnly, (sellToken != nil && sold == nil) || (buyToken != nil && bought == nil) { return nil }
        var buyBps: UInt32 = 0
        switch bought?.reading {
        case .saleBlocked?: throw EVMEngineFailure.transferFeeSaleBlocked
        case .measured(let buy, let sell)?:
            let worst = max(buy, sell)
            if worst > TradeTransferFee.refuseBps { throw EVMEngineFailure.transferFeeTooHigh(bps: worst) }
            buyBps = buy
        case nil: break
        }
        var sellBps: UInt32 = 0
        if case .measured(_, let sell)? = sold?.reading { sellBps = sell }
        guard sold?.reading.fee != nil || bought?.reading.fee != nil else { return nil }
        var fee = TradeTransferFee(sellBps: sellBps, buyBps: buyBps)
        // M1: a origem. O lado cujo numero veio da simulacao do dono, e nao da sonda em duas fontes.
        fee.fromSimulation = (sold?.simulated == true && sellBps > 0) || (bought?.simulated == true && buyBps > 0)
        return fee
    }

    /// C1: a taxa que a sonda nao mediu, pela simulacao do dono (`EVMUnmeasuredTransferFee`). `nil`: a taxa ja e conhecida, o
    /// provedor executa token com taxa, nenhum token passa pela sonda, a simulacao nao entregou (a recusa de sempre), as
    /// fontes nao sao duas diferentes fechando entre si (M1), ou a diferenca cabe em max(50 bps, metade da tolerancia).
    /// A perda e medida pelo MAIOR recebido (a menor perda). Com os dois tokens passando pela sonda, `token` e `nil`.
    static func unmeasuredFee(_ simulations: [TradeSimulation], request: TradeSimulationRequest, quote: ValidatedTradeQuote,
                              context: EVMTradeContext, chain: Chain) -> EVMUnmeasuredTransferFee? {
        let bought = unlistedToken(context.buy, chain: chain), sold = unlistedToken(context.sell, chain: chain)
        guard context.intent.transferFee.map({ $0.isZero }) ?? true, !quote.provider.executesTransferFeeTokens,
              bought != nil || sold != nil,
              let received = TradeSimulationReceipt.received(simulations, request: request, quote: quote),
              let bps = unmeasuredLossBps(expected: quote.expectedOut, received: received, slippageBps: quote.intent.slippageBps)
        else { return nil }
        return EVMUnmeasuredTransferFee(token: bought != nil && sold != nil ? nil : (bought ?? sold), bps: bps)
    }

    /// Duas rotas mostraram a mesma perda (B2)? A diferenca cabe em max(50 bps, um quarto da maior). Devolve a MENOR das duas
    /// (a menor perda, como o maior recebido entre fontes); `nil` quando nao sao a mesma.
    static func sameLoss(_ a: UInt32, _ b: UInt32) -> UInt32? {
        let high = max(a, b), low = min(a, b)
        return high - low <= max(unmeasuredFeeFloorBps, high / 4) ? low : nil
    }

    /// A perda do recebido simulado contra o esperado, em bps (para cima nunca: corta), quando passa de max(50 bps, metade
    /// da tolerancia do dono); `nil` abaixo disso.
    static func unmeasuredLossBps(expected: BigUInt, received: BigUInt, slippageBps: UInt32) -> UInt32? {
        guard !expected.isZero, received < expected, let lost = ((expected - received) * BigUInt(10_000) / expected).uint64 else { return nil }
        let threshold = max(UInt64(unmeasuredFeeFloorBps), UInt64(slippageBps / 2))
        guard lost > threshold else { return nil }
        return UInt32(min(lost, 10_000))
    }

    static let unmeasuredFeeFloorBps: UInt32 = 50

    /// Acima de 10% por transferencia, o plano so sai com o aceite do dono para esta taxa ou uma maior (a medida no plano).
    /// M1: a perda que veio da simulacao (`TradeTransferFee.fromSimulation`) pede o aceite em qualquer valor.
    static func checkTransferFeeConsent(_ fee: TradeTransferFee?, accepted: UInt32?) throws {
        guard let fee, fee.needsConsent, (accepted ?? 0) < fee.maxBps else { return }
        throw fee.fromSimulation ? EVMEngineFailure.simulatedLossNotAccepted(bps: fee.maxBps) : EVMEngineFailure.transferFeeNotAccepted(bps: fee.maxBps)
    }

    /// A chave da sonda: rede e contrato.
    static func probeKey(_ token: EVMAddress, chain: Chain) -> String { chain.id + "|" + Hex.encode(token.bytes) }

    /// A chave da perda achada na simulacao: rede, contrato e PAR (vendido e comprado). O que a simulacao de um par mostrou
    /// nao vale para os outros pares do token.
    static func simulatedFeeKey(_ token: EVMAddress, intent: TradeIntent) -> String {
        [probeKey(token, chain: intent.chain), Hex.encode(intent.sell.contract?.bytes ?? []), Hex.encode(intent.buy.contract?.bytes ?? [])]
            .joined(separator: "|")
    }

    /// A leitura da taxa de um token e se o numero veio da simulacao (`simulatedFees`) e nao da sonda.
    func feeReading(_ token: EVMAddress?, intent: TradeIntent, mode: FeeReadMode) async -> (reading: TransferFeeReading, simulated: Bool)? {
        guard let token else { return nil }
        let key = Self.probeKey(token, chain: chain)
        let simulatedKey = Self.simulatedFeeKey(token, intent: intent)
        let cache = services.transferFees
        let simulated = await services.simulatedFees.value(simulatedKey)
        if mode != .fresh, let cached = await cache.value(key) { return Self.worse(cached, simulated) }
        if mode == .cacheOnly { return simulated.map { ($0, true) } }
        guard let read = try? await services.chainState.transferFee(chain: chain, token: token) else { return simulated.map { ($0, true) } }
        await cache.store(read, key: key)
        // Uma sonda nova, em duas fontes, que mede zero apaga o que a simulacao tinha deixado (fecho de 08/12/2026).
        if read == .measured(buyBps: 0, sellBps: 0), simulated != nil {
            await services.simulatedFees.remove(simulatedKey)
            return (read, false)
        }
        return Self.worse(read, simulated)
    }

    /// C1: a perda que a simulacao do dono achou (`simulatedFees`) vale sobre a sonda que mediu menos, e o resultado leva a
    /// marca da origem quando e ela que sobe o numero.
    static func worse(_ probed: TransferFeeReading, _ simulated: TransferFeeReading?) -> (reading: TransferFeeReading, simulated: Bool) {
        guard let simulated, case .measured(let buy, let sell) = probed, case .measured(let simBuy, let simSell) = simulated else { return (probed, false) }
        return (.measured(buyBps: max(buy, simBuy), sellBps: max(sell, simSell)), simBuy > buy || simSell > sell)
    }
}

// MARK: Gorjeta da rota privada (C9, 08/12/2026)

extension EVMTradeEngine {
    /// Na Ethereum a troca vai pelos relays privados, e quem decide se ela entra no bloco seguinte e a gorjeta. A mediana do
    /// percentil 50 dos ultimos 10 blocos (~0,01 gwei, medido em 08/12/2026) deixava a troca e a autorizacao para depois.
    /// Agora: o percentil 75, com piso de 0,05 gwei, dentro do teto que ja existia (`EVMFeeProfile`: 10 gwei de gorjeta e
    /// 500 gwei no total, que o planejamento continua aplicando). Custa centavos (0,05 gwei em 300 mil de gas: 0,000015 ETH).
    /// Nas outras redes nada muda.
    static let privateRouteTipFloor = BigUInt(50_000_000)

    static func swapSpeed(_ chain: Chain) -> EVMFeeSpeed { chain.evmChainID == 1 ? .fast : .normal }

    /// A gorjeta que o plano da troca usa nesta rede, antes dos limites do perfil: a da velocidade do plano (`swapSpeed`)
    /// e, na Ethereum, nunca abaixo do piso da rota privada. A cotacao usa a mesma (`EVMTradeMarket.gasPriceWei`).
    static func planTip(_ tips: EVMPriorityFees, chain: Chain) -> BigUInt {
        switch swapSpeed(chain) {
        case .fast: return chain.evmChainID == 1 ? max(tips.fast, privateRouteTipFloor) : tips.fast
        case .normal: return tips.normal
        case .slow: return tips.slow
        }
    }

    static func privateRouteTip(_ state: TradeChainState) -> TradeChainState {
        let network = state.network
        let tip = planTip(network.priorityFees, chain: network.chain)
        guard network.chain.evmChainID == 1, network.priorityFees.fast != tip else { return state }
        let fees = EVMPriorityFees(slow: network.priorityFees.slow, normal: network.priorityFees.normal, fast: tip)
        return state.replacingNetwork(EVMNetworkState(
            chain: network.chain, pendingNonces: network.pendingNonces, localNextNonce: network.localNextNonce,
            localPendingCount: network.localPendingCount, baseFeePerGas: network.baseFeePerGas, priorityFees: fees,
            gasEstimate: network.gasEstimate, l1DataFee: network.l1DataFee, nativeBalance: network.nativeBalance,
            destinationHasCode: network.destinationHasCode
        ))
    }
}

/// O andamento de um envio de ordem limite (`LimitSubmitProgress`): quantos passos ela tem e para onde o aviso vai. So avisa.
struct LimitSubmitSteps: Sendable {
    let total: Int
    let report: @Sendable (LimitSubmitProgress) -> Void

    func emit(_ step: LimitSubmitProgress.Step, at index: Int) {
        report(LimitSubmitProgress(step: step, index: index, total: total))
    }

    /// A troca pela CoW e quem nao pediu o andamento.
    static let silent = LimitSubmitSteps(total: 1, report: { _ in })

    /// Quantos passos (14/12/2026): cada transacao de antes, a espera da confirmacao delas (um passo so, o `prerequisites + 1`,
    /// so quando ha transacao antes) e cada livro. Antes a espera ficava no numero da ultima transacao, e o "2 de 4" parado
    /// por minutos parecia a segunda autorizacao travada.
    static func total(prerequisites: Int, books: Int) -> Int {
        prerequisites + (prerequisites > 0 ? 1 : 0) + books
    }
}
