import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburWallet

/// A linha de 7 dias da lista do Mercado vem sempre em dolar (o CoinGecko ignora a moeda
/// pedida nela). O comeco do grafico e ancorado no preco vivo, na moeda do usuario: antes,
/// o XRP em real mostrava maxima e minima de "R$ 0,8" com o preco em R$ 4,56.
@MainActor
struct ChartSeedTests {
    /// A linha gravada do XRP (em dolar) e o preco da mesma resposta, em real.
    static let dollars: [Double] = [0.7837, 0.80, 0.8294, 0.81, 0.8084]
    static let reais = 4.5626

    @Test func anchorScalesToTheLivePrice() throws {
        let points = MarketChartSection.seeded(Self.dollars, range: .day, anchor: Self.reais, currency: "brl")
        #expect(points.count == Self.dollars.count)
        let last = try #require(points.last?.price)
        #expect(abs(last - Self.reais) < 1e-9)
        // O desenho fica: a razao entre os pontos e a mesma da linha em dolar.
        for (point, dollar) in zip(points, Self.dollars) {
            #expect(abs(point.price / last - dollar / 0.8084) < 1e-9)
        }
        let high = try #require(points.map(\.price).max())
        let low = try #require(points.map(\.price).min())
        #expect(high > 4 && high < 5 && low > 4 && low < 5)
    }

    @Test func noAnchorOutsideDollarSeedsNothing() {
        #expect(MarketChartSection.seeded(Self.dollars, range: .day, anchor: nil, currency: "brl").isEmpty)
        #expect(MarketChartSection.seeded(Self.dollars, range: .week, anchor: .nan, currency: "eur").isEmpty)
        #expect(MarketChartSection.seeded(Self.dollars, range: .day, anchor: 0, currency: "brl").isEmpty)
    }

    @Test func dollarWithoutAnchorKeepsTheValues() {
        let points = MarketChartSection.seeded(Self.dollars, range: .week, anchor: nil, currency: "usd")
        #expect(points.map(\.price) == Self.dollars)
    }
}
