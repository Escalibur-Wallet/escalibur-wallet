import EscaliburCore
import Foundation
import Testing
@testable import EscaliburChains
@testable import EscaliburEngines

@Suite("Motores registrados")
struct RegistryTests {
    @Test("Toda rede com motor de envio tambem tem historico")
    func sendHasActivity() {
        for chain in Chain.all where SendEngines.engine(for: chain) != nil {
            #expect(ActivitySources.source(for: chain) != nil, "\(chain.id)")
        }
    }

    @Test("Impacto no preco em degraus")
    func impact() {
        #expect(PriceImpact.level(nil) == .normal)
        #expect(PriceImpact.level(0.5) == .normal)
        #expect(PriceImpact.level(3) == .visible)
        #expect(PriceImpact.level(10) == .confirm)
        // A partir de 15%: a faixa vermelha, com aviso e aceite (decisao do dono em 09/12/2026; antes, bloqueio).
        #expect(PriceImpact.level(14.99) == .confirm && PriceImpact.level(15) == .severe && PriceImpact.level(20) == .severe)
        #expect(PriceImpact.level(.infinity) == .severe)
        #expect(!PriceImpact.visible.needsAcceptance && PriceImpact.confirm.needsAcceptance && PriceImpact.severe.needsAcceptance)
    }

    @Test("O aceite do impacto, igual no iOS e no Android: o mesmo degrau; na confirmacao, nao maior; na faixa vermelha, 1 ponto de margem")
    func impactAcceptance() {
        // Confirmacao (5% a 15%): como sempre, o impacto de agora nao maior que o aceito.
        #expect(PriceImpact.accepts(accepted: 7, current: 7) && PriceImpact.accepts(accepted: 7, current: 6))
        #expect(!PriceImpact.accepts(accepted: 7, current: 7.5))
        #expect(!PriceImpact.accepts(accepted: nil, current: 7))
        // Faixa vermelha: ate 1 ponto pior cabe; mais, nao; o aceite de outra faixa nao vale nem para baixo.
        #expect(PriceImpact.accepts(accepted: 18, current: 19) && !PriceImpact.accepts(accepted: 18, current: 19.01))
        #expect(!PriceImpact.accepts(accepted: 10, current: 16) && !PriceImpact.accepts(accepted: 16, current: 10))
        // So a faixa vermelha vai no pedido do plano, e so com o aceite cobrindo.
        #expect(PriceImpact.acceptedBps(accepted: 18, current: 18.5) == 1_800)
        #expect(PriceImpact.acceptedBps(accepted: 18, current: 19.5) == nil)
        #expect(PriceImpact.acceptedBps(accepted: 7, current: 7) == nil)
        // A perda da faixa vermelha, em unidades do comprado: 20% de impacto recebendo 80, a troca pequena daria 100.
        let quote = TradeQuote(sell: .native(.base), buy: .native(.base), amountIn: 1, expectedOut: 80, minimumOut: 79, priceImpactPercent: 20,
                               networkFees: [], providerFeeNote: nil, legs: [], alternatives: [], providersCompared: 1, needsApproval: false,
                               expiresAt: .now)
        #expect(quote.severeImpactBps == 2_000 && quote.severeImpactLoss == 20)
        let mild = TradeQuote(sell: .native(.base), buy: .native(.base), amountIn: 1, expectedOut: 80, minimumOut: 79, priceImpactPercent: 14,
                              networkFees: [], providerFeeNote: nil, legs: [], alternatives: [], providersCompared: 1, needsApproval: false,
                              expiresAt: .now)
        #expect(mild.severeImpactBps == nil && mild.severeImpactLoss == nil)
    }
}
