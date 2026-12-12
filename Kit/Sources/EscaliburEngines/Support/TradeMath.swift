import EscaliburChains
import EscaliburCore
import Foundation

/// As contas da cotacao que as DEXs nativas (Stellar e XRP Ledger) fazem igual.
enum TradeMath {
    /// Tolerancia maxima de troca nas DEXs nativas: 10%, o teto do `StellarPlanner` (era 5%;
    /// subiu a pedido do dono, 17/10/2026: token com taxa na transferencia so passa assim).
    static let maxSlippageBasisPoints = 1_000

    /// Por quanto tempo a cotacao vale na tela antes de ser refeita.
    static let quoteLifetime: TimeInterval = 30

    /// O minimo que a transacao garante: a cotacao menos a tolerancia, para baixo. A
    /// mesma conta do `StellarPlanner.planSwap`.
    static func minimumOut(_ expected: BigUInt, slippageBasisPoints: Int) -> BigUInt {
        let bps = BigUInt(UInt64(max(0, min(10_000, slippageBasisPoints))))
        return expected * (BigUInt(10_000) - bps) / BigUInt(10_000)
    }

    /// Quanto o preco medio desta troca fica abaixo do preco de uma troca pequena do
    /// mesmo par, em porcentagem. So para a tela avisar e, acima do teto, bloquear; o
    /// que o dono recebe e garantido pelo minimo da transacao, nao por este numero.
    static func impactPercent(amountIn: BigUInt, out: BigUInt, referenceIn: BigUInt, referenceOut: BigUInt) -> Double? {
        guard let a = double(amountIn), let o = double(out), let ra = double(referenceIn), let ro = double(referenceOut),
              a > 0, ra > 0, ro > 0
        else { return nil }
        let impact = (1 - (o / a) / (ro / ra)) * 100
        return max(0, impact)
    }

    static func requireSlippage(_ basisPoints: Int) throws {
        guard (0...maxSlippageBasisPoints).contains(basisPoints) else {
            throw SendEngineError.message(kitText("A tolerância de preço vai de 0% a 10% nesta rede."))
        }
    }

    /// A cotacao e deste pedido, com a mesma tolerancia, e ainda vale.
    static func requireCurrent(_ quote: TradeQuote, for request: TradeRequest, now: Date = Date()) throws {
        guard quote.sell == request.sell, quote.buy == request.buy, quote.amountIn == request.amountIn,
              minimumOut(quote.expectedOut, slippageBasisPoints: request.slippageBasisPoints) == quote.minimumOut
        else { throw SendEngineError.message(priceMoved) }
        guard quote.expiresAt > now else { throw SendEngineError.message(kitText("A cotação venceu. Atualize para ver o preço de agora.")) }
    }

    static let priceMoved = kitText("O preço mudou desde a cotação. Atualize para ver o preço de agora.")

    // MARK: Os aceites de preco, iguais em todas as redes da troca imediata

    // Decisoes do dono de 08/12/2026 (a cotacao abaixo do preco de mercado) e de 09/12/2026 (o impacto acima de 15%, e o mesmo
    // criterio de abaixo do mercado na Solana, na Stellar e no XRPL): aviso e aceite, sem recusa por preco. O aceite vem no
    // pedido (`TradeRequest.acceptedBelowMarketBps`, `acceptedPriceImpactBps`) e o motor confere no plano, contra a cotacao
    // que a tela mostrou e contra o que ele le de novo: sem aceite que cubra, nada e montado.

    static var priceImpactNotAccepted: String { kitText("O impacto no preço desta troca é alto. Marque que entende para trocar.") }
    /// O mesmo texto do `EVMEngineFailure.riskIncreased`.
    static var priceImpactChanged: String { kitText("O impacto no preço subiu desde a cotação. Atualize a cotação e confirme de novo.") }
    static var belowMarketNotAccepted: String { kitText("Esta cotação está abaixo do preço de mercado. Marque que entende para trocar.") }
    static var belowMarketChanged: String {
        kitText("A diferença para o preço de mercado mudou desde a cotação. Atualize a cotação e confira de novo.")
    }

    /// A cotacao que a tela mostrou pede aceite (abaixo do mercado acima de 5%, impacto a partir de 15%) e o pedido traz o
    /// aceite que a cobre. Senao, recusa com a frase da tela.
    static func requireAccepted(_ quote: TradeQuote, for request: TradeRequest) throws {
        try requireBelowMarket(quote.belowMarketBps, request: request, reread: false)
        try requireImpact(TradeImpactGap.bps(percent: quote.priceImpactPercent), request: request, reread: false)
    }

    /// O desvio contra a referencia cabe no aceite do dono (`TradeMarketGap.covers`). `reread`: o desvio foi medido de novo no
    /// plano; fora do aceite, a frase diz que mudou desde a cotacao.
    static func requireBelowMarket(_ deviationBps: Int?, request: TradeRequest, reread: Bool) throws {
        guard TradeMarketGap.covers(accepted: request.acceptedBelowMarketBps, current: deviationBps) else {
            throw SendEngineError.message(reread || request.acceptedBelowMarketBps != nil ? belowMarketChanged : belowMarketNotAccepted)
        }
    }

    /// O impacto cabe no aceite do dono (`TradeImpactGap.covers`). `reread`: como em `requireBelowMarket`.
    static func requireImpact(_ impactBps: Int?, request: TradeRequest, reread: Bool) throws {
        guard TradeImpactGap.covers(accepted: request.acceptedPriceImpactBps, current: impactBps) else {
            throw SendEngineError.message(reread || request.acceptedPriceImpactBps != nil ? priceImpactChanged : priceImpactNotAccepted)
        }
    }

    private static func double(_ value: BigUInt) -> Double? {
        Double(value.decimalString)
    }
}
