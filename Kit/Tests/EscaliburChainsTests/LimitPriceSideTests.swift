import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// O sentido do preco da ordem limite (pedido do dono, 27/11/2026): pagando com stablecoin ou BNB, a
/// ordem e uma compra e o campo e o preco do token comprado. A ordem gravada (`amountIn`,
/// `minimumOut`) tem de sair da conta exata, sem `Double`, e nunca pior que o preco digitado.
@Suite("Ordem limite: o sentido do preco")
struct LimitPriceSideTests {
    static func token(_ chain: String, _ symbol: String) throws -> Asset {
        try #require(TokenRegistry.tokens.first { $0.chainID == chain && $0.symbol == symbol })
    }

    static func price(_ text: String) -> BigUInt {
        let value = TradeDecimal(text)!
        return value.mantissa * BigUInt.power(of: 10, LimitPriceSide.priceScale - value.scale)
    }

    static func ten(_ exponent: Int) -> BigUInt { BigUInt.power(of: 10, exponent) }

    /// A ordem `amountIn -> minimumOut` nunca paga mais que `price` por unidade comprada:
    /// `amountIn / minimumOut <= price`, em inteiros.
    static func neverWorse(amountIn: BigUInt, minimumOut: BigUInt, price: BigUInt, sellDecimals: Int, buyDecimals: Int) -> Bool {
        amountIn * ten(buyDecimals) * ten(LimitPriceSide.priceScale) <= price * minimumOut * ten(sellDecimals)
    }

    // MARK: Compra ou venda

    @Test("Stablecoin na entrada e saida que nao e stablecoin: compra; o resto como hoje")
    func classification() throws {
        let usdt = try Self.token("ethereum", "USDT"), usdc = try Self.token("ethereum", "USDC"), dai = try Self.token("ethereum", "DAI")
        let eth = Asset.native(.ethereum)
        let wbtc = try Self.token("ethereum", "WBTC")
        #expect(LimitPriceSide.of(sell: usdt, buy: eth) == .buy)
        #expect(LimitPriceSide.of(sell: usdc, buy: wbtc) == .buy)
        #expect(LimitPriceSide.of(sell: dai, buy: eth) == .buy)
        #expect(LimitPriceSide.of(sell: eth, buy: usdt) == .sell)
        #expect(LimitPriceSide.of(sell: wbtc, buy: usdc) == .sell)
        #expect(LimitPriceSide.of(sell: usdt, buy: usdc) == .sell)
        #expect(LimitPriceSide.of(sell: eth, buy: wbtc) == .sell)
        #expect(LimitPriceSide.of(sell: wbtc, buy: eth) == .sell)
    }

    @Test("BNB e WBNB na entrada: compra do que nao e stablecoin nem BNB; BNB por stablecoin segue venda")
    func bnbClassification() throws {
        let bnb = Asset.native(.bnb)
        let wbnb = try Self.token("bnb", "WBNB"), cake = try Self.token("bnb", "CAKE"), usdt = try Self.token("bnb", "USDT")
        let pegETH = try Self.token("bnb", "ETH")
        #expect(LimitPriceSide.isBNB(bnb) && LimitPriceSide.isBNB(wbnb))
        #expect(!LimitPriceSide.isBNB(cake) && !LimitPriceSide.isBNB(Asset.native(.ethereum)))
        #expect(LimitPriceSide.of(sell: bnb, buy: cake) == .buy)
        #expect(LimitPriceSide.of(sell: wbnb, buy: pegETH) == .buy)
        #expect(LimitPriceSide.of(sell: bnb, buy: usdt) == .sell)
        #expect(LimitPriceSide.of(sell: usdt, buy: bnb) == .buy)
        #expect(LimitPriceSide.of(sell: usdt, buy: wbnb) == .buy)
        #expect(LimitPriceSide.of(sell: bnb, buy: wbnb) == .sell)
        #expect(LimitPriceSide.of(sell: cake, buy: bnb) == .sell)
        #expect(LimitPriceSide.of(sell: pegETH, buy: cake) == .sell)
        // Um token "BNB" de outra rede nao e a BNB da BNB Chain.
        let fake = Asset(chainID: "ethereum", kind: .token(contract: "0xB8c77482e45F1F44dE1745F52C74426C631bDD52"), symbol: "BNB",
                         name: "BNB", decimals: 18, coingeckoID: nil, isStablecoin: false)
        #expect(LimitPriceSide.of(sell: fake, buy: Asset.native(.ethereum)) == .sell)
    }

    @Test("A revisao da CoW classifica pelo mesmo criterio, com a stablecoin da lista conferida")
    func tradeAssetClassification() throws {
        let usdcBase = try #require(TokenRegistry.find(chainID: "base", contract: "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"))
        #expect(usdcBase.isStablecoin)
        let usdc = TradeAsset.token(EVMToken(chain: .base, contract: try EVMAddress("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"),
                                             symbol: "USDC", decimals: 6))
        #expect(LimitPriceSide.of(sell: usdc, buy: .native(.base)) == .buy)
        #expect(LimitPriceSide.of(sell: .native(.base), buy: usdc) == .sell)
        let cake = TradeAsset.token(EVMToken(chain: .bnb, contract: try EVMAddress("0x0E09FaBB73Bd3Ade0a17ECC321fD13a19e81cE82"),
                                             symbol: "CAKE", decimals: 18))
        let wbnb = try #require(CoWProtocol.wrappedNative(on: .bnb))
        #expect(LimitPriceSide.of(sell: .native(.bnb), buy: cake) == .buy)
        #expect(LimitPriceSide.of(sell: .token(wbnb), buy: cake) == .buy)
        #expect(LimitPriceSide.of(sell: cake, buy: .native(.bnb)) == .sell)
    }

    @Test("A Stellar: USDC da Circle na entrada e compra; XLM por USDC e venda")
    func stellarClassification() throws {
        let usdc = try StellarAsset(code: "USDC", issuer: "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN")
        #expect(StellarPlanner.limitPriceIsBuy(selling: usdc, buying: .native))
        #expect(!StellarPlanner.limitPriceIsBuy(selling: .native, buying: usdc))
        // Mesmo codigo, outro emissor: nao e a stablecoin da lista.
        let fake = try StellarAsset(code: "USDC", issuer: "GDHU6WRG4IEQXM5NZ4BMPKOXHW76MZM4Y2IEMFDVXBSDP6SJY4ITNPP2")
        #expect(!StellarPlanner.limitPriceIsBuy(selling: fake, buying: .native))
    }

    // MARK: A conta

    @Test("Venda: o minimo e exatamente o de antes, floor(amountIn * preco)")
    func sellUnchanged() {
        var generator = LimitSplitMix(seed: 7)
        for _ in 0..<400 {
            let sellDecimals = [6, 8, 18].randomElement(using: &generator)!
            let buyDecimals = [6, 8, 18].randomElement(using: &generator)!
            let amount = BigUInt(UInt64.random(in: 1...UInt64(1) << 60, using: &generator))
            let price = BigUInt(UInt64.random(in: 1...UInt64(1) << 62, using: &generator)) * Self.ten(Int.random(in: 0...20, using: &generator))
            let old = amount * price * Self.ten(buyDecimals) / (Self.ten(sellDecimals) * Self.ten(36))
            #expect(LimitPriceSide.sell.minimumOut(amountIn: amount, price: price, sellDecimals: sellDecimals, buyDecimals: buyDecimals)
                    == (old.isZero ? nil : old))
        }
    }

    @Test("Compra de ETH com 1.000 USDT a 2.950: o minimo arredonda para cima e o preco volta igual")
    func buyETHWithUSDT() {
        let amount = BigUInt(1_000_000_000) // 1.000 USDT, 6 casas
        let price = Self.price("2950")
        let minimum = LimitPriceSide.buy.minimumOut(amountIn: amount, price: price, sellDecimals: 6, buyDecimals: 18)
        // 1.000 / 2.950 = 0,338983050847457627118...: para cima, 0,338983050847457628 ETH.
        #expect(minimum == BigUInt(decimal: "338983050847457628"))
        #expect(Self.neverWorse(amountIn: amount, minimumOut: minimum!, price: price, sellDecimals: 6, buyDecimals: 18))
        let text = LimitPriceSide.buyPriceText(amountIn: amount, minimumOut: minimum!, sellDecimals: 6, buyDecimals: 18, separator: ",")
        #expect(text == "2950")
        #expect(LimitPriceSide.buy.minimumOut(amountIn: amount, price: Self.price(text!), sellDecimals: 6, buyDecimals: 18) == minimum)
        // Exato: 0,338983050847457628 ETH sai a 2.949,99999999999999764... por ETH, nao exatamente 2.950.
        #expect(!LimitPriceSide.isExactBuyPrice(Self.price("2950"), amountIn: amount, minimumOut: minimum!, sellDecimals: 6, buyDecimals: 18))
        #expect(LimitPriceSide.isExactBuyPrice(Self.price("2500"), amountIn: amount, minimumOut: BigUInt(decimal: "400000000000000000")!,
                                               sellDecimals: 6, buyDecimals: 18))
    }

    @Test("Compra com 18 casas dos dois lados (USDT da BNB Chain por BNB) e com 8 (WBTC)")
    func buyOtherDecimals() {
        let amount = BigUInt(500) * Self.ten(18)
        let price = Self.price("612.37")
        let minimum = LimitPriceSide.buy.minimumOut(amountIn: amount, price: price, sellDecimals: 18, buyDecimals: 18)!
        // 500 / 612,37 = 0,816499828535036007...: para cima na 18a casa.
        #expect(minimum == BigUInt(decimal: "816499828535036008"))
        #expect(LimitPriceSide.buyPriceText(amountIn: amount, minimumOut: minimum, sellDecimals: 18, buyDecimals: 18) == "612.37")

        let usdc = BigUInt(95_000_000) // 95 USDC
        let btc = Self.price("95000.37")
        let sats = LimitPriceSide.buy.minimumOut(amountIn: usdc, price: btc, sellDecimals: 6, buyDecimals: 8)!
        #expect(sats == BigUInt(100_000)) // 99.999,61 satoshis para cima
        #expect(Self.neverWorse(amountIn: usdc, minimumOut: sats, price: btc, sellDecimals: 6, buyDecimals: 8))
        // O satoshi nao representa 95.000,37: o campo mostra o preco que a ordem leva, e lido de novo da o mesmo minimo.
        let text = LimitPriceSide.buyPriceText(amountIn: usdc, minimumOut: sats, sellDecimals: 6, buyDecimals: 8)!
        #expect(text == "95000")
        #expect(LimitPriceSide.buy.minimumOut(amountIn: usdc, price: Self.price(text), sellDecimals: 6, buyDecimals: 8) == sats)
    }

    @Test("Ida e volta sem perda: o preco mostrado da sempre o mesmo minimo, e nenhum paga mais que o digitado")
    func roundTrip() async throws {
        // Segundos de conta: fora do pool cooperativo (`foraDoPool`), e o `#expect` aqui fora (cada falha vira uma linha).
        let problems = try await foraDoPool { () -> [String] in
            var problems: [String] = []
            var generator = LimitSplitMix(seed: 2026_11_27)
            for round in 0..<600 {
                let sellDecimals = [6, 8, 18].randomElement(using: &generator)!
                let buyDecimals = [6, 8, 9, 18].randomElement(using: &generator)!
                let amount = BigUInt(UInt64.random(in: 1...UInt64(1) << 63, using: &generator)) * Self.ten(Int.random(in: 0...12, using: &generator))
                // Precos de 0,000000000001 a 10^12, com ate 9 algarismos.
                let mantissa = BigUInt(UInt64.random(in: 1...999_999_999, using: &generator))
                let price = mantissa * Self.ten(Int.random(in: 12...44, using: &generator))
                let label = "rodada \(round): \(amount) a \(price), casas \(sellDecimals) e \(buyDecimals)"
                guard let minimum = LimitPriceSide.buy.minimumOut(amountIn: amount, price: price, sellDecimals: sellDecimals, buyDecimals: buyDecimals)
                else { problems.append("\(label): sem minimo"); continue }
                if !Self.neverWorse(amountIn: amount, minimumOut: minimum, price: price, sellDecimals: sellDecimals, buyDecimals: buyDecimals) {
                    problems.append("\(label): o minimo paga mais que o digitado")
                }
                // Um a mais no minimo ja passaria do digitado? Nao: o minimo e o menor que respeita o preco.
                if minimum > BigUInt(1), Self.neverWorse(amountIn: amount, minimumOut: minimum - BigUInt(1), price: price,
                                                         sellDecimals: sellDecimals, buyDecimals: buyDecimals) {
                    problems.append("\(label): um a menos no minimo tambem respeita o preco")
                }
                let shown = LimitPriceSide.buyPrice(amountIn: amount, minimumOut: minimum, sellDecimals: sellDecimals, buyDecimals: buyDecimals)!
                if LimitPriceSide.buy.minimumOut(amountIn: amount, price: shown, sellDecimals: sellDecimals, buyDecimals: buyDecimals) != minimum {
                    problems.append("\(label): o preco mostrado da outro minimo")
                }
                // O texto le de volta o mesmo numero.
                let text = LimitPriceSide.buyPriceText(amountIn: amount, minimumOut: minimum, sellDecimals: sellDecimals, buyDecimals: buyDecimals)!
                if Self.price(text) != shown { problems.append("\(label): o texto \(text) le outro numero") }
                // Um minimo qualquer (do recebido digitado): o preco mostrado, lido de novo, nunca da um minimo menor.
                let other = minimum + BigUInt(UInt64.random(in: 1...1_000_000, using: &generator))
                let otherShown = LimitPriceSide.buyPrice(amountIn: amount, minimumOut: other, sellDecimals: sellDecimals, buyDecimals: buyDecimals)!
                let back = LimitPriceSide.buy.minimumOut(amountIn: amount, price: otherShown, sellDecimals: sellDecimals, buyDecimals: buyDecimals)!
                if back < other { problems.append("\(label): o preco de um minimo maior volta menor") }
            }
            return problems
        }
        #expect(problems.isEmpty, "\(problems.count): \(problems.prefix(5))")
    }

    @Test("Valores extremos: um unidade, um trilhao, preco infimo e preco enorme; zero nao vira ordem")
    func extremes() {
        // 1 unidade de USDT por um token de 18 casas a 0,000000001234 USDT.
        let tiny = Self.price("0.000000001234")
        let one = LimitPriceSide.buy.minimumOut(amountIn: BigUInt(1), price: tiny, sellDecimals: 6, buyDecimals: 18)!
        #expect(Self.neverWorse(amountIn: BigUInt(1), minimumOut: one, price: tiny, sellDecimals: 6, buyDecimals: 18))
        #expect(one == BigUInt(decimal: "810372771474878444085")) // 10^-6 / 1,234e-9 = 810,37... tokens, em 10^-18
        let shownTiny = LimitPriceSide.buyPriceText(amountIn: BigUInt(1), minimumOut: one, sellDecimals: 6, buyDecimals: 18)!
        #expect(shownTiny == "0.000000001234")
        #expect(LimitPriceSide.buy.minimumOut(amountIn: BigUInt(1), price: Self.price(shownTiny), sellDecimals: 6, buyDecimals: 18) == one)

        // Um trilhao de USDT por um token de 6 casas a 10^12.
        let huge = Self.price("1000000000000")
        let trillion = BigUInt(1_000_000_000_000) * Self.ten(6)
        #expect(LimitPriceSide.buy.minimumOut(amountIn: trillion, price: huge, sellDecimals: 6, buyDecimals: 6) == BigUInt(1_000_000))
        #expect(LimitPriceSide.buyPriceText(amountIn: trillion, minimumOut: BigUInt(1_000_000), sellDecimals: 6, buyDecimals: 6) == "1000000000000")

        // Preco tao alto que o valor nao compra nem uma unidade: o minimo arredonda para 1, e a tela mostra o preco real.
        let little = LimitPriceSide.buy.minimumOut(amountIn: BigUInt(5), price: Self.price("95000"), sellDecimals: 6, buyDecimals: 8)!
        #expect(little == BigUInt(1))
        #expect(LimitPriceSide.buyPriceText(amountIn: BigUInt(5), minimumOut: little, sellDecimals: 6, buyDecimals: 8) == "500")

        #expect(LimitPriceSide.buy.minimumOut(amountIn: BigUInt(0), price: tiny, sellDecimals: 6, buyDecimals: 18) == nil)
        #expect(LimitPriceSide.buy.minimumOut(amountIn: BigUInt(1), price: BigUInt(0), sellDecimals: 6, buyDecimals: 18) == nil)
        #expect(LimitPriceSide.sell.minimumOut(amountIn: BigUInt(1), price: Self.price("0.000001"), sellDecimals: 18, buyDecimals: 6) == nil)
        #expect(LimitPriceSide.buyPriceText(amountIn: BigUInt(0), minimumOut: BigUInt(1), sellDecimals: 6, buyDecimals: 6) == nil)
    }

    @Test("O valor a pagar pelo recebido digitado, na compra: para baixo, nunca acima do preco")
    func buyAmountIn() {
        let want = BigUInt(decimal: "500000000000000000")! // 0,5 ETH
        let price = Self.price("2950.123457")
        let amount = LimitPriceSide.buyAmountIn(minimumOut: want, price: price, sellDecimals: 6, buyDecimals: 18)!
        #expect(amount == BigUInt(1_475_061_728)) // 1.475,0617285 USDT para baixo
        #expect(Self.neverWorse(amountIn: amount, minimumOut: want, price: price, sellDecimals: 6, buyDecimals: 18))
        #expect(!Self.neverWorse(amountIn: amount + BigUInt(1), minimumOut: want, price: price, sellDecimals: 6, buyDecimals: 18))
        #expect(LimitPriceSide.buyAmountIn(minimumOut: BigUInt(1), price: Self.price("0.000001"), sellDecimals: 6, buyDecimals: 18) == nil)
    }

    @Test("O texto do preco: seis algarismos que contam, para cima, sem zeros no fim; ate doze, e entao para baixo")
    func priceTextShape() {
        // 1.000 USDT por 0,4 ETH: 2500 exato.
        #expect(LimitPriceSide.buyPriceText(amountIn: BigUInt(1_000_000_000), minimumOut: BigUInt(4) * Self.ten(17),
                                            sellDecimals: 6, buyDecimals: 18, separator: ",") == "2500")
        // 1.000 USDT por 0,3 ETH (o minimo veio do recebido digitado) = 3.333,333...: nenhum preco de ate doze
        // algarismos da exatamente 0,3 ETH. O de doze, para baixo: lido de novo, o minimo sobe, nunca desce.
        let minimum = BigUInt(3) * Self.ten(17)
        let text = LimitPriceSide.buyPriceText(amountIn: BigUInt(1_000_000_000), minimumOut: minimum, sellDecimals: 6, buyDecimals: 18)!
        #expect(text == "3333.33333333")
        let again = LimitPriceSide.buy.minimumOut(amountIn: BigUInt(1_000_000_000), price: Self.price(text), sellDecimals: 6, buyDecimals: 18)!
        #expect(again >= minimum && again - minimum < Self.ten(8))
        #expect(LimitPriceSide.floorLog10(BigUInt(2950), BigUInt(1)) == 3)
        #expect(LimitPriceSide.floorLog10(BigUInt(1), BigUInt(1000)) == -3)
        #expect(LimitPriceSide.floorLog10(BigUInt(999), BigUInt(1000)) == -1)
        #expect(LimitPriceSide.plain(BigUInt(5), scale: 3, separator: ",") == "0,005")
        #expect(LimitPriceSide.plain(BigUInt(5000), scale: 3, separator: ",") == "5")
    }

    @Test("A conferencia com o mercado lida na compra: acima e abaixo do preco de mercado")
    func sanityPercents() {
        // Na venda, 20% abaixo (r = 0,8): na compra, paga 25% acima.
        #expect(abs(LimitPriceSide.buyAbovePercent(sellPercentBelow: 20) - 25) < 1e-9)
        // O limite do aceite (r = 0,98): 2,04% acima.
        #expect(abs(LimitPriceSide.buyAbovePercent(sellPercentBelow: 2) - 2.0408163265) < 1e-6)
        // O bloqueio (r = 0,5): 100% acima.
        #expect(abs(LimitPriceSide.buyAbovePercent(sellPercentBelow: 50) - 100) < 1e-9)
        // Quatro vezes o mercado na venda: na compra, 75% abaixo.
        #expect(abs(LimitPriceSide.buyBelowPercent(sellRatio: 4) - 75) < 1e-9)
    }

    @Test("A revisao da CoW: na compra o preco do comprado no que se paga; na venda, como sempre")
    func cowReviewLine() throws {
        let usdc = TradeAsset.token(EVMToken(chain: .base, contract: try EVMAddress("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"),
                                             symbol: "USDC", decimals: 6))
        let amount = BigUInt(1_000_000_000)
        let minimum = LimitPriceSide.buy.minimumOut(amountIn: amount, price: Self.price("2950"), sellDecimals: 6, buyDecimals: 18)!
        #expect(TradeText.limitPrice(sellAmount: amount, buyAmount: minimum, sell: usdc, buy: .native(.base))
                == "1\u{00A0}ETH ≈ 2.950\u{00A0}USDC")
        #expect(TradeText.limitPrice(sellAmount: amount, buyAmount: BigUInt(4) * Self.ten(17), sell: usdc, buy: .native(.base))
                == "1\u{00A0}ETH = 2.500\u{00A0}USDC")
        // Venda de 0,5 ETH por no minimo 1.475 USDC: igual a antes.
        let half = BigUInt(5) * Self.ten(17)
        #expect(TradeText.limitPrice(sellAmount: half, buyAmount: BigUInt(1_475_000_000), sell: .native(.base), buy: usdc)
                == TradeText.price(amountIn: BigUInt(1_475_000_000), out: half, sell: usdc, buy: .native(.base)))
        #expect(TradeText.limitPrice(sellAmount: half, buyAmount: BigUInt(1_475_000_000), sell: .native(.base), buy: usdc)
                == "1\u{00A0}ETH = 2.950\u{00A0}USDC")
    }
}

/// Sorteio repetivel para os testes de propriedade.
struct LimitSplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
