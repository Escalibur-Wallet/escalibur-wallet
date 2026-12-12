@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// Os baixos da troca na revisao final de 08/12/2026: o recebido simulado pelo par de fontes que fecha (B1), a perda que so
/// vira taxa do token com a mesma perda em outra rota (B2), o desvio de cada alternativa (B3), em partes sem o aviso de abaixo
/// do mercado e com a referencia relida no plano (B4), o limite por transferencia com a taxa da cotacao (B5) e o aviso de
/// abaixo do mercado repetido na revisao (B6).
@Suite("Revisao final da troca: recebido simulado, taxa suspeita, desvio das alternativas e aviso na revisao")
struct FinalBatchTradeTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias C = TradeCloseoutTests

    // MARK: B1

    @Test("B1: com tres fontes, vale o par de fontes diferentes que fecha em 10 bps (o maior dele); sem par, nada; uma fonte sozinha nunca decide")
    func receiptByClosingPair() throws {
        let quote = try F.validated(.velora)
        let request = TradePlanner.simulationRequest(for: quote, currentAllowance: 0)
        func simulations(_ parts: [(String, UInt64)]) -> [TradeSimulation] { C.simulations(quote, parts) }
        func received(_ parts: [(String, UInt64)]) -> BigUInt? {
            TradeSimulationReceipt.received(simulations(parts), request: request, quote: quote)
        }
        // Duas fontes em blocos vizinhos nao fecham (30 bps): antes o plano recusava; a terceira fecha com uma delas.
        let two: [(String, UInt64)] = [("publicnode", 10_000), ("drpc", 9_970)]
        #expect(received(two) == nil)
        #expect(!TradeSimulationReceipt.closes(simulations(two), request: request, quote: quote))
        let three = two + [("tenderly", 9_975)]
        #expect(received(three) == quote.expectedOut * BigUInt(9_975) / BigUInt(10_000))
        #expect(TradeSimulationReceipt.closes(simulations(three), request: request, quote: quote))
        // Dois pares fechando: o maior.
        #expect(received([("publicnode", 10_000), ("drpc", 9_995), ("tenderly", 9_000)]) == quote.expectedOut)
        // A terceira que nao fecha com nenhuma nao muda nada; tres que nao fecham entre si, nada.
        #expect(received([("publicnode", 10_000), ("drpc", 9_000), ("tenderly", 8_000)]) == nil)
        // A mesma fonte duas vezes nao e um par: uma fonte sozinha, mentindo 9,9% para baixo, nao planta taxa.
        #expect(received([("drpc", 9_010), ("drpc", 9_010), ("publicnode", 10_000)]) == nil)
        #expect(received([("drpc", 9_010)]) == nil)
        // A regra do par, crua.
        #expect(TradeSimulationReceipt.agreed([10_000, 9_990]) == 10_000)
        #expect(TradeSimulationReceipt.agreed([10_000, 9_989]) == nil)
        #expect(TradeSimulationReceipt.agreed([10_000]) == nil)
        #expect(TradeSimulationReceipt.agreed([10_000, 9_000, 9_005]) == 9_005)
        #expect(TradeSimulationReceipt.agreed([10_000, 10_000], sources: ["a", "a"]) == nil)
        // A troca que nao executou numa fonte: nao ha o que fechar, e quem recusa e a conferencia.
        let failed = [F.simulation(quote, allowance: 0, source: "publicnode", success: false), F.simulation(quote, allowance: 0, source: "drpc")]
        #expect(TradeSimulationReceipt.closes(failed, request: request, quote: quote))
        #expect(TradeSimulationReceipt.received(failed, request: request, quote: quote) == nil)
    }

    // MARK: B2

    @Test("B2: a perda suspeita so vira taxa do token com a mesma perda em outra rota, e vale a menor das duas")
    func sameLossAcrossRoutes() {
        // Um token com 4% de taxa: as duas rotas perdem perto disso.
        #expect(EVMTradeEngine.sameLoss(400, 410) == 400)
        #expect(EVMTradeEngine.sameLoss(450, 400) == 400)
        // O provedor que promete e nao entrega (9% a menos) contra a alternativa que perde 1%: nao e a mesma perda.
        #expect(EVMTradeEngine.sameLoss(900, 100) == nil)
        #expect(EVMTradeEngine.sameLoss(100, 900) == nil)
        // Perdas pequenas: a folga e de 50 bps.
        #expect(EVMTradeEngine.sameLoss(60, 110) == 60)
        #expect(EVMTradeEngine.sameLoss(60, 111) == nil)
        // Perdas grandes: um quarto da maior.
        #expect(EVMTradeEngine.sameLoss(2_000, 1_500) == 1_500)
        #expect(EVMTradeEngine.sameLoss(2_000, 1_499) == nil)
    }

    // MARK: B3

    @Test("B3: cada alternativa leva o desvio dela, e a escolhida pelo dono sai com ele; a ordem imediata da CoW da fria leva o desvio da CoW")
    func alternativesCarryDeviation() async throws {
        let best = try #require(try EVMTradeEngineTests.expectedRanking().first)
        let engine = H.engine(prices: C.prices(expected: best.quote.expectedOut, belowBps: 800), sources: try H.sources(EVMCallCounter()),
                              transport: try H.baseTransport())
        let request = try F.request()
        let quote = try await engine.quote(request)
        #expect(!quote.alternatives.isEmpty && quote.alternatives.allSatisfy { $0.deviationBps != nil })
        // Quem garante menos fica mais abaixo da referencia; o desvio da escolhida e o medido dela, nao uma estimativa.
        let worst = try #require(quote.alternatives.min { $0.out < $1.out })
        let chosen = try #require(quote.choosing(worst))
        #expect(chosen.marketDeviationBps == worst.deviationBps && (worst.deviationBps ?? 0) >= (quote.marketDeviationBps ?? 0))
        // A que era a melhor vira alternativa com o desvio dela.
        #expect(chosen.alternatives.first { $0.provider == quote.legs[0].provider }?.deviationBps == quote.marketDeviationBps)

        // A fria: a cotacao da CoW saia sem desvio nenhum, e o router escolhido na rota tambem (sem aviso nem aceite).
        let cow = EVMCoWCandidate(quote: CoWQuote(sellAmount: F.amount, buyAmount: quote.expectedOut, feeAmount: 1, protocolFeeBps: 2, verified: true),
                                  guaranteed: quote.minimumOut, cost: 0, needsApproval: true, deviationBps: 120, parts: nil)
        let cold = EVMTradeEngine.coldCoWQuote(cow, request: request, routers: quote, unanchored: false)
        #expect(cold.execution == .order && cold.marketDeviationBps == 120 && cold.belowMarketBps == nil)
        let router = try #require(cold.alternatives.first { $0.provider == quote.legs[0].provider })
        #expect(router.deviationBps == quote.marketDeviationBps)
        let picked = try #require(cold.choosing(router))
        #expect(picked.belowMarketBps == quote.belowMarketBps && picked.belowMarketBps != nil)
        // A alternativa sem desvio medido (cotacao de outra forma) continua com a estimativa de antes.
        let bare = TradeQuote.Alternative(provider: worst.provider, out: worst.out)
        var legacy = TradeQuote(sell: quote.sell, buy: quote.buy, amountIn: quote.amountIn, expectedOut: quote.expectedOut, minimumOut: quote.minimumOut,
                            priceImpactPercent: nil, networkFees: [], providerFeeNote: nil, legs: quote.legs, alternatives: [bare],
                            providersCompared: 2, needsApproval: true, expiresAt: quote.expiresAt)
        legacy.marketDeviationBps = quote.marketDeviationBps
        #expect((try #require(legacy.choosing(bare))).marketDeviationBps != nil)
    }

    // MARK: B4

    @Test("B4: em partes nao ha aviso nem aceite de abaixo do mercado; o plano em partes rele a referencia e recusa acima de 5%")
    func partsWithoutBelowMarketNotice() async throws {
        let (maxExpected, _) = try EVMCoWSwapTests.aggregators()
        func cow() -> FakeCoW {
            FakeCoW(quotes: [F.amount: EVMCoWSwapTests.scaled(maxExpected, 1_001, 1_000), F.amount / 4: EVMCoWSwapTests.scaled(maxExpected, 1_010, 4_000)])
        }
        func engine(referencePermille: Int) throws -> EVMTradeEngine {
            H.engine(state: FakeTradeChain(), cow: cow(), prices: EVMCoWSwapTests.prices(reference: EVMCoWSwapTests.scaled(maxExpected, referencePermille, 1_000)),
                     sources: try H.sources(EVMCallCounter()), transport: try H.baseTransport())
        }
        let quoting = try engine(referencePermille: 1_020)
        var quote = try await quoting.quote(F.request())
        #expect(quote.parts != nil)
        // A rota dos routers 8% abaixo da referencia: de uma vez, aviso e aceite; em partes, nenhum dos dois.
        quote.marketDeviationBps = 800
        #expect(quote.belowMarketBps(inParts: false) == 800 && quote.belowMarketBps(inParts: true) == nil)
        #expect(quote.belowMarketLoss(inParts: false) != nil && quote.belowMarketLoss(inParts: true) == nil)
        #expect(TradeBelowMarketAcceptance(pair: "par", quote: quote, inParts: true) == nil)
        let accepted = try #require(TradeBelowMarketAcceptance(pair: "par", quote: quote, inParts: false))
        #expect(accepted.covers(pair: "outro", quote: quote, inParts: true) && !accepted.covers(pair: "outro", quote: quote, inParts: false))
        // Sem a opcao em partes na cotacao, "em partes" nao esconde nada.
        var single = TradeQuote(sell: quote.sell, buy: quote.buy, amountIn: quote.amountIn, expectedOut: quote.expectedOut, minimumOut: quote.minimumOut,
                            priceImpactPercent: nil, networkFees: [], providerFeeNote: nil, legs: quote.legs, alternatives: [],
                            providersCompared: 1, needsApproval: true, expiresAt: quote.expiresAt)
        single.marketDeviationBps = 800
        #expect(single.belowMarketBps(inParts: true) == 800)

        let request = TradeRequest(walletID: UUID(), chain: .base, account: try EVMTestAccounts.testAccount(on: .base), sell: F.usdc,
                                   buy: .native(.base), amountIn: F.amount, slippageBasisPoints: 50, inParts: true)
        quote.marketDeviationBps = nil
        // A mesma referencia: o plano sai.
        _ = try await quoting.plan(request, quote: quote)
        // A referencia andou 8% para cima desde a cotacao: a ordem ficaria mais de 5% abaixo dela, e nada e montado.
        let moved = try engine(referencePermille: 1_100)
        let expected = (EVMEngineMessages.userFacing(EVMEngineFailure.priceMoved, .tradePlan, chain: .base) as? LocalizedError)?.errorDescription
        do {
            _ = try await moved.plan(request, quote: quote)
            Issue.record("o plano em partes saiu com a referencia 8% acima")
        } catch {
            #expect(expected != nil && (error as? LocalizedError)?.errorDescription == expected)
        }
        // Sem referencia agora (o oraculo fora): nada a conferir aqui, e o plano sai como antes.
        let blind = H.engine(state: FakeTradeChain(), cow: cow(), prices: nil, sources: try H.sources(EVMCallCounter()), transport: try H.baseTransport())
        _ = try await blind.plan(request, quote: quote)
    }

    // MARK: B6

    @Test("B6: a revisao repete o aviso de abaixo do mercado, com o desvio do plano; acima de 15%, com a perda; dentro de 5%, nada")
    func reviewRepeatsBelowMarket() async throws {
        let best = try #require(try EVMTradeEngineTests.expectedRanking().first)
        func plan(belowBps: UInt64) async throws -> SigningPlan {
            let engine = H.engine(prices: C.prices(expected: best.quote.expectedOut, belowBps: belowBps), sources: try H.sources(EVMCallCounter()),
                                  transport: try H.baseTransport())
            var request = try F.request()
            let quote = try await engine.quote(request)
            request.acceptedBelowMarketBps = quote.belowMarketBps
            return try await engine.plan(request, quote: quote)
        }
        func notice(_ plan: SigningPlan) -> (bps: Int, loss: BigUInt?)? {
            for case .belowMarket(let bps, let loss) in plan.review.warnings { return (bps, loss) }
            return nil
        }
        let warned = try #require(notice(try await plan(belowBps: 800)))
        #expect((780...820).contains(warned.bps) && warned.loss == nil)
        let severe = try #require(notice(try await plan(belowBps: 3_000)))
        #expect(TradeMarketGap.band(severe.bps) == .severe && (severe.loss ?? 0) > 0)
        #expect(notice(try await plan(belowBps: 400)) == nil)
        // A regra, crua.
        #expect(EVMTradeEngine.belowMarketWarning(deviationBps: nil, expectedOut: 100).isEmpty)
        #expect(EVMTradeEngine.belowMarketWarning(deviationBps: 500, expectedOut: 100).isEmpty)
        #expect(EVMTradeEngine.belowMarketWarning(deviationBps: 501, expectedOut: 100) == [.belowMarket(bps: 501, loss: nil)])
        #expect(EVMTradeEngine.belowMarketWarning(deviationBps: 2_000, expectedOut: 80) == [.belowMarket(bps: 2_000, loss: 20)])
    }
}
