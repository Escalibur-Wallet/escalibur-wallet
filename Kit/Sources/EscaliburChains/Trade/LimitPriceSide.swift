import EscaliburCore
import Foundation

/// Em que sentido a ordem limite mostra e recebe o preco (pedido do dono, 27/11/2026).
///
/// A ordem gravada e sempre a mesma: vende `amountIn` do token de entrada por no minimo
/// `minimumOut` do de saida. O sentido muda so o numero que o dono le e digita:
///
/// - `.sell` (venda, como sempre foi): o preco do token vendido, cotado no comprado. "Quando
///   1 ETH valer 2.950 USDT". O minimo e `floor(amountIn * preco)`.
/// - `.buy` (compra): o preco do token comprado, cotado no que o dono paga. "Quando 1 ETH
///   valer 2.950 USDT", pagando USDT. O minimo e `ceil(amountIn / preco)`: para cima, a ordem
///   nunca paga mais que o preco digitado por unidade comprada.
///
/// A regra, pelo token que o dono paga (o de entrada):
/// - stablecoin na entrada e saida que nao e stablecoin: compra (USDT por ETH, USDT por BNB);
/// - BNB (nativo ou WBNB, na BNB Chain) na entrada e saida que nao e stablecoin nem BNB: compra
///   (BNB por CAKE);
/// - o resto fica como venda: BNB por stablecoin, stablecoin por stablecoin, ETH por USDT e os
///   pares sem stablecoin nem BNB na entrada.
public enum LimitPriceSide: String, Sendable, Equatable, Codable {
    case sell, buy

    /// As casas com que o preco digitado e lido (`Fmt.parseAmount(texto, decimals: 36)`).
    public static let priceScale = 36

    public static func of(sellIsStable: Bool, sellIsBNB: Bool, buyIsStable: Bool, buyIsBNB: Bool) -> LimitPriceSide {
        if sellIsStable, !buyIsStable { return .buy }
        if sellIsBNB, !buyIsStable, !buyIsBNB { return .buy }
        return .sell
    }

    public static func of(sell: Asset, buy: Asset) -> LimitPriceSide {
        of(sellIsStable: sell.isStablecoin, sellIsBNB: isBNB(sell), buyIsStable: buy.isStablecoin, buyIsBNB: isBNB(buy))
    }

    /// O mesmo, pelo que a revisao da CoW tem: a stablecoin pela lista conferida.
    public static func of(sell: TradeAsset, buy: TradeAsset) -> LimitPriceSide {
        of(sellIsStable: isStable(sell), sellIsBNB: isBNB(sell), buyIsStable: isStable(buy), buyIsBNB: isBNB(buy))
    }

    /// A BNB da BNB Chain: a nativa ou a embrulhada (WBNB), que a CoW vende no lugar dela.
    public static func isBNB(_ asset: Asset) -> Bool {
        guard asset.chainID == Chain.bnb.id else { return false }
        switch asset.kind {
        case .native: return true
        case .token(let contract): return contract.lowercased() == wbnb
        case .issued: return false
        }
    }

    static func isBNB(_ asset: TradeAsset) -> Bool {
        guard asset.chain.id == Chain.bnb.id else { return false }
        guard let contract = asset.contract else { return true }
        return contract.checksummed.lowercased() == wbnb
    }

    static func isStable(_ asset: TradeAsset) -> Bool {
        guard let contract = asset.contract else { return false }
        return TokenRegistry.find(chainID: asset.chain.id, contract: contract.checksummed)?.isStablecoin == true
    }

    private static var wbnb: String {
        CoWProtocol.wrappedNative(on: .bnb)?.contract.checksummed.lowercased() ?? "0xbb4cdb9cbd36b01bd1cbaebf2de08d9173bc095c"
    }

    // MARK: A conta, exata

    /// O minimo da ordem, em unidades do comprado, pelo preco digitado (`price` com 36 casas). Na
    /// venda, `floor(amountIn * preco)`, como sempre; na compra, `ceil(amountIn / preco)`.
    public func minimumOut(amountIn: BigUInt, price: BigUInt, sellDecimals: Int, buyDecimals: Int) -> BigUInt? {
        guard !amountIn.isZero, !price.isZero else { return nil }
        let scale = BigUInt.power(of: 10, Self.priceScale)
        let out: BigUInt
        switch self {
        case .sell:
            out = amountIn * price * BigUInt.power(of: 10, buyDecimals) / (BigUInt.power(of: 10, sellDecimals) * scale)
        case .buy:
            let numerator = amountIn * BigUInt.power(of: 10, buyDecimals) * scale
            let denominator = price * BigUInt.power(of: 10, sellDecimals)
            out = (numerator + denominator - BigUInt(1)) / denominator
        }
        return out.isZero ? nil : out
    }

    /// Na compra, quanto pagar para receber `minimumOut` ao preco digitado: `floor(minimumOut * preco)`.
    /// Para baixo: o preco de cada unidade comprada fica no digitado ou abaixo.
    public static func buyAmountIn(minimumOut: BigUInt, price: BigUInt, sellDecimals: Int, buyDecimals: Int) -> BigUInt? {
        guard !minimumOut.isZero, !price.isZero else { return nil }
        let amount = minimumOut * price * BigUInt.power(of: 10, sellDecimals)
            / (BigUInt.power(of: 10, buyDecimals) * BigUInt.power(of: 10, priceScale))
        return amount.isZero ? nil : amount
    }

    /// Na venda, quanto vender para receber `minimumOut` ao preco digitado: `ceil(minimumOut / preco)`. Para cima: o
    /// preco de cada unidade vendida fica no digitado ou abaixo dele por menos de uma unidade minima, e o minimo da ordem
    /// (o recebido digitado) nunca pede mais que o preco do campo paga. A conta inteira sai do preco lido pelo leitor do
    /// app (36 casas), sem ponto flutuante: antes o preco "3.000" valia 3 aqui e 3.000 no minimo da ordem.
    public static func sellAmountIn(minimumOut: BigUInt, price: BigUInt, sellDecimals: Int, buyDecimals: Int) -> BigUInt? {
        guard !minimumOut.isZero, !price.isZero else { return nil }
        let numerator = minimumOut * BigUInt.power(of: 10, sellDecimals) * BigUInt.power(of: 10, priceScale)
        let denominator = price * BigUInt.power(of: 10, buyDecimals)
        let amount = (numerator + denominator - BigUInt(1)) / denominator
        return amount.isZero ? nil : amount
    }

    /// O preco da compra que a ordem `amountIn -> minimumOut` leva, no texto do campo (sem
    /// separador de milhar, `separator` na virgula): quanto do pago por 1 do comprado.
    ///
    /// Com seis algarismos que contam, como o campo, arredondado para cima: e o teto que a ordem
    /// paga por unidade. Se com essas casas o minimo nao volta exato, mais casas, ate doze
    /// algarismos: o preco que o dono digitou (com ate doze) volta sempre exato, e ler o texto de
    /// novo da a mesma ordem (a edicao e a renovacao nao mudam o minimo). A ordem que nenhum preco
    /// de doze algarismos descreve (o minimo veio do recebido digitado) mostra o preco de doze
    /// algarismos arredondado para baixo: lido de novo, o minimo so sobe, nunca paga mais.
    public static func buyPriceText(amountIn: BigUInt, minimumOut: BigUInt, sellDecimals: Int, buyDecimals: Int,
                                    separator: String = ".") -> String? {
        buyPrice(amountIn: amountIn, minimumOut: minimumOut, sellDecimals: sellDecimals, buyDecimals: buyDecimals)
            .map { plain($0, scale: priceScale, separator: separator) }
    }

    /// Os algarismos que contam no preco mostrado: seis, e ate doze para voltar exato.
    static let shownDigits = 6
    static let exactDigits = 12

    /// O mesmo preco de `buyPriceText`, com 36 casas (`priceScale`).
    public static func buyPrice(amountIn: BigUInt, minimumOut: BigUInt, sellDecimals: Int, buyDecimals: Int) -> BigUInt? {
        guard !amountIn.isZero, !minimumOut.isZero else { return nil }
        let numerator = amountIn * BigUInt.power(of: 10, buyDecimals)
        let denominator = minimumOut * BigUInt.power(of: 10, sellDecimals)
        let magnitude = floorLog10(numerator, denominator)
        // As casas de `shownDigits` algarismos, como o `priceText` do campo (de 2 a 30 casas).
        let first = max(2, min(30, shownDigits - 1 - magnitude))
        let last = min(priceScale, first + exactDigits - shownDigits)
        func scaled(_ places: Int, up: Bool) -> BigUInt {
            let top = numerator * BigUInt.power(of: 10, places)
            let value = up ? (top + denominator - BigUInt(1)) / denominator : top / denominator
            return value * BigUInt.power(of: 10, priceScale - places)
        }
        for places in first...last {
            let candidate = scaled(places, up: true)
            if LimitPriceSide.buy.minimumOut(amountIn: amountIn, price: candidate, sellDecimals: sellDecimals,
                                              buyDecimals: buyDecimals) == minimumOut {
                return candidate
            }
        }
        // Nenhum preco curto volta exato: para baixo, o minimo lido de novo so sobe.
        let down = scaled(last, up: false)
        return down.isZero ? scaled(last, up: true) : down
    }

    /// O preco `price` (36 casas) da exatamente a ordem `amountIn -> minimumOut`, sem arredondar.
    public static func isExactBuyPrice(_ price: BigUInt, amountIn: BigUInt, minimumOut: BigUInt, sellDecimals: Int, buyDecimals: Int) -> Bool {
        price * minimumOut * BigUInt.power(of: 10, sellDecimals)
            == amountIn * BigUInt.power(of: 10, buyDecimals) * BigUInt.power(of: 10, priceScale)
    }

    /// `floor(log10(numerator / denominator))`, sem `Double`.
    static func floorLog10(_ numerator: BigUInt, _ denominator: BigUInt) -> Int {
        guard !numerator.isZero, !denominator.isZero else { return 0 }
        if numerator >= denominator {
            return (numerator / denominator).decimalString.count - 1
        }
        var shifted = numerator
        var exponent = 0
        while shifted < denominator {
            shifted = shifted * BigUInt(10)
            exponent -= 1
        }
        return exponent
    }

    /// `value / 10^scale` em texto, sem zeros no fim.
    static func plain(_ value: BigUInt, scale: Int, separator: String) -> String {
        var digits = value.decimalString
        if digits.count <= scale { digits = String(repeating: "0", count: scale - digits.count + 1) + digits }
        let integer = digits.dropLast(scale)
        var fraction = Substring(digits.suffix(scale))
        while fraction.last == "0" { fraction = fraction.dropLast() }
        return fraction.isEmpty ? String(integer) : "\(integer)\(separator)\(fraction)"
    }
}

// MARK: A conferencia com o mercado, no sentido da compra

public extension LimitPriceSide {
    /// A conferencia com o mercado e a mesma nos dois sentidos, pela razao `r` entre o que a ordem
    /// recebe por unidade vendida e o que o mercado da (`r < 0,98` pede o aceite, `r < 0,5`
    /// bloqueia, `r > 4` avisa que quase nunca executa). Na venda ela se le "x% abaixo do mercado";
    /// na compra, o preco do campo e `1/r` vezes o de mercado: "x% acima", com `x = (1/r - 1) * 100`.
    static func buyAbovePercent(sellPercentBelow percent: Double) -> Double {
        let ratio = 1 - percent / 100
        guard ratio > 0 else { return .infinity }
        return (1 / ratio - 1) * 100
    }

    /// Na compra, quanto o preco do campo fica abaixo do de mercado quando a ordem pede `ratio`
    /// vezes o mercado: `(1 - 1/r) * 100`.
    static func buyBelowPercent(sellRatio ratio: Double) -> Double {
        guard ratio > 0 else { return 0 }
        return (1 - 1 / ratio) * 100
    }
}
