import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines

/// O impacto no preco a partir de 15% na troca imediata EVM (decisao do dono em 09/12/2026): a cotacao ja nao e recusada;
/// a tela avisa em vermelho e pede o aceite, e o motor confere o aceite no plano, contra a cotacao e contra a recotacao.
@Suite("EVM: impacto no preco a partir de 15%, aviso e aceite")
struct PriceImpactAcceptanceTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness

    /// As propostas gravadas, com o impacto que o provedor informa trocado por `impactBps`.
    static func proposals(impactBps: Int) throws -> [TradeProposal] {
        try F.proposals().map { p in
            var copy = TradeProposal(provider: p.provider, chainID: p.chainID, from: p.from, to: p.to, value: p.value, data: p.data,
                                     expectedOut: p.expectedOut, spender: p.spender, gasEstimate: p.gasEstimate, routeSources: p.routeSources,
                                     reportedPriceImpactBps: impactBps)
            copy.grossEstimate = p.grossEstimate
            return copy
        }
    }

    /// O motor com o preco de referencia igual ao da melhor cotacao (nada abaixo do mercado) e o impacto informado.
    static func engine(impactBps: Int) throws -> EVMTradeEngine {
        let best = try #require(try EVMTradeEngineTests.expectedRanking().first)
        return H.engine(prices: TradeCloseoutTests.prices(expected: best.quote.expectedOut, belowBps: 0),
                        sources: try H.sources(EVMCallCounter(), proposals: Self.proposals(impactBps: impactBps)), transport: try H.baseTransport())
    }

    static let notAccepted = SendEngineError.message("O impacto no preço desta troca é alto. Marque que entende para trocar.")
    static let changed = SendEngineError.message("O impacto no preço subiu desde a cotação. Atualize a cotação e confirme de novo.")

    @Test("18% cota (antes recusava), com a faixa vermelha e a perda; o plano recusa sem o aceite e sai com ele, preso ao minimo mostrado")
    func severeImpactNeedsAcceptance() async throws {
        let engine = try Self.engine(impactBps: 1_800)
        var request = try F.request()
        let quote = try await engine.quote(request)
        #expect(quote.priceImpactPercent == 18 && PriceImpact.level(quote.priceImpactPercent) == .severe)
        #expect(quote.severeImpactBps == 1_800 && quote.severeImpactLoss == TradeMarketGap.loss(expectedOut: quote.expectedOut, deviationBps: 1_800))
        #expect(quote.belowMarketBps == nil && !quote.unanchored)
        await #expect(throws: Self.notAccepted) { _ = try await engine.plan(request, quote: quote) }

        // O aceite do impacto visto, como a tela manda: o plano sai, preso ao minimo que a tela mostrou.
        request.acceptedPriceImpactBps = PriceImpact.acceptedBps(accepted: quote.priceImpactPercent, current: quote.priceImpactPercent)
        #expect(request.acceptedPriceImpactBps == 1_800)
        let plan = try await engine.plan(request, quote: quote)
        expectIntent(plan, request, quote)
        // A revisao repete o aviso vermelho, com a perda medida pelo motor na rota recotada do plano (09/12/2026).
        #expect(Self.impactWarnings(plan) == [.highPriceImpact(percent: 18, loss: quote.severeImpactLoss)] && quote.severeImpactLoss != nil)
        #expect(plan.review.incomingMinimum?.amount ?? 0 >= quote.minimumOut)

        // O aceite dado na faixa de 5% a 15% nao cobre a faixa vermelha.
        request.acceptedPriceImpactBps = 1_000
        await #expect(throws: Self.changed) { _ = try await engine.plan(request, quote: quote) }
    }

    @Test("A recotacao do plano: dentro de 1 ponto do aceito sai; mais de 1 ponto pior, ou a cotacao vista abaixo de 15% que passa dela, recusa")
    func requoteMustStayCovered() async throws {
        var request = try F.request()
        let quote = try await Self.engine(impactBps: 1_800).quote(request)
        request.acceptedPriceImpactBps = 1_800
        // A recotacao informa 18,9%: dentro da margem. A revisao leva o impacto e a perda da recotacao, nao os da cotacao vista.
        let requoted = try await Self.engine(impactBps: 1_890).plan(request, quote: quote)
        let expected = try #require(TradeImpactGap.loss(expectedOut: quote.expectedOut, impactBps: 1_890))
        #expect(Self.impactWarnings(requoted) == [.highPriceImpact(percent: 18.9, loss: expected)] && expected != quote.severeImpactLoss)
        // 19,5%: mais de 1 ponto pior que o aceito.
        await #expect(throws: Self.changed) { _ = try await Self.engine(impactBps: 1_950).plan(request, quote: quote) }

        // A cotacao vista a 10% (so a confirmacao da tela, sem aceite da faixa vermelha) cuja recotacao passa a 16%: recusa.
        var calmRequest = try F.request()
        let calm = try await Self.engine(impactBps: 1_000).quote(calmRequest)
        #expect(PriceImpact.level(calm.priceImpactPercent) == .confirm && calm.severeImpactBps == nil)
        calmRequest.acceptedPriceImpactBps = PriceImpact.acceptedBps(accepted: calm.priceImpactPercent, current: calm.priceImpactPercent)
        #expect(calmRequest.acceptedPriceImpactBps == nil)
        await #expect(throws: Self.changed) { _ = try await Self.engine(impactBps: 1_600).plan(calmRequest, quote: calm) }
        // A mesma cotacao com a recotacao ainda a 10%: o degrau de 5% continua como estava (a tela pediu o "sim"), e a revisao
        // leva o aviso de sempre, sem a perda.
        let calmPlan = try await Self.engine(impactBps: 1_000).plan(calmRequest, quote: calm)
        #expect(Self.impactWarnings(calmPlan) == [.highPriceImpact(percent: 10, loss: nil)])
    }

    /// Os avisos de impacto no preco da revisao.
    static func impactWarnings(_ plan: SigningPlan) -> [PlanReview.Warning] {
        plan.review.warnings.filter { if case .highPriceImpact = $0 { true } else { false } }
    }
}
