import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburWallet

/// A conta da Carteira saiu do `Portfolio.recompute` para uma funcao pura (`Portfolio.compose`), que a soma de todas as
/// carteiras roda em cada uma: os totais conhecidos continuam os mesmos.
@MainActor
struct PortfolioComposeTests {
    static let now = Date(timeIntervalSince1970: 1_900_000_000)

    static func units(_ value: Int, _ decimals: Int) -> BigUInt { BigUInt(value) * BigUInt.power(of: 10, decimals) }

    static func balance(_ chain: Chain, _ holdings: [Holding], unlisted: [UnlistedHolding]? = nil, carried: [Holding]? = nil,
                        carriedReadAt: [String: Date]? = nil) -> ChainBalance {
        ChainBalance(chainID: chain.id, holdings: holdings, accountExists: true, unknownTokenCount: 0, fetchedAt: now,
                     unlisted: unlisted, carried: carried, carriedReadAt: carriedReadAt)
    }

    static let prices: [String: Quote] = [
        "bitcoin": Quote(price: 100_000, change24h: 2),
        "ethereum": Quote(price: 4_000, change24h: -1),
        "tether": Quote(price: 1, change24h: 0),
    ]

    /// O preco pela chave do cache, como `Portfolio.rowQuote`, sem a ultima conhecida.
    static func quote(_ extra: [String: Quote] = [:]) -> (Asset) -> (quote: Quote, staleSince: Date?)? {
        { asset in
            let key = asset.coingeckoID ?? Portfolio.contractQuotePrefix + asset.id
            return (prices[key] ?? extra[key]).map { ($0, nil) }
        }
    }

    static let custom = Asset(chainID: "base", kind: .token(contract: "0x00000000000000000000000000000000000000c1"), symbol: "CUS",
                              name: "Custom", decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .custom)
    static let arrived = Asset(chainID: "base", kind: .token(contract: "0x00000000000000000000000000000000000000d1"), symbol: "ARR",
                               name: "Arrived", decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)
    static let traded = Asset(chainID: "base", kind: .token(contract: "0x00000000000000000000000000000000000000d2"), symbol: "TRD",
                              name: "Traded", decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)

    @Test func knownTotalAndChange() throws {
        let usdt = TokenRegistry.tokens.filter { $0.symbol == "USDT" }
        let ethereumUSDT = try #require(usdt.first { $0.chainID == "ethereum" })
        let bnbUSDT = try #require(usdt.first { $0.chainID == "bnb" })
        let balances: [String: ChainBalance] = [
            "bitcoin": Self.balance(.bitcoin, [Holding(asset: .native(.bitcoin), amount: BigUInt(50_000_000))]),
            "ethereum": Self.balance(.ethereum, [Holding(asset: .native(.ethereum), amount: Self.units(2, 18)),
                                                 Holding(asset: ethereumUSDT, amount: Self.units(100, 6))]),
            "bnb": Self.balance(.bnb, [Holding(asset: bnbUSDT, amount: Self.units(50, 18))]),
        ]
        let out = Portfolio.compose(balances: balances, customIDs: [], traded: [], hidden: [], recognized: [:], catalog: nil,
                                    now: Self.now, quote: Self.quote())
        // 0,5 BTC (50.000) + 2 ETH (8.000) + 150 USDT nas duas redes, numa linha so.
        #expect(out.total == 58_150)
        #expect(out.rows.map(\.id) == ["bitcoin", "ethereum", "tether"])
        #expect(out.rows.first { $0.id == "tether" }?.positions.count == 2)
        // A variacao: 50.000 - 50.000 / 1,02 e 8.000 - 8.000 / 0,99.
        let expected = (50_000 - 50_000 / 1.02) + (8_000 - 8_000 / 0.99)
        #expect(abs(out.change24hFiat - expected) < 0.000_001)
        #expect(out.outsideValue == 0 && out.outsideCount == 0)
    }

    @Test func hiddenCustomAndArrivedTokens() {
        let balances: [String: ChainBalance] = [
            "ethereum": Self.balance(.ethereum, [Holding(asset: .native(.ethereum), amount: Self.units(1, 18))]),
            "base": Self.balance(.base, [Holding(asset: Self.custom, amount: Self.units(10, 18))],
                                 unlisted: [UnlistedHolding(asset: Self.arrived, amount: Self.units(5, 18), reasons: []),
                                            UnlistedHolding(asset: Self.traded, amount: Self.units(3, 18), reasons: [])]),
        ]
        let extra = [Portfolio.contractQuotePrefix + Self.custom.id: Quote(price: 2, change24h: nil),
                     Portfolio.contractQuotePrefix + Self.arrived.id: Quote(price: 7, change24h: nil),
                     Portfolio.contractQuotePrefix + Self.traded.id: Quote(price: 11, change24h: nil)]
        // A moeda custom que nao esta mais salva sai; o token que so chegou fica fora do total; o trocado conta.
        let removed = Portfolio.compose(balances: balances, customIDs: [], traded: [Self.traded.id], hidden: [], recognized: [:],
                                        catalog: nil, now: Self.now, quote: Self.quote(extra))
        #expect(removed.rows.map(\.id) == ["ethereum"])
        #expect(removed.others.map(\.id).sorted() == [Self.arrived.id, Self.traded.id].sorted())
        #expect(removed.total == 4_000 + 33)
        #expect(removed.outsideValue == 35 && removed.outsideCount == 1)

        let saved = Portfolio.compose(balances: balances, customIDs: [Self.custom.id], traded: [Self.traded.id], hidden: [],
                                      recognized: [:], catalog: nil, now: Self.now, quote: Self.quote(extra))
        #expect(saved.total == 4_000 + 20 + 33)

        // Escondido em Gerenciar ativos: sai das linhas e do total, e fica em `allRows`.
        let hidden = Portfolio.compose(balances: balances, customIDs: [Self.custom.id], traded: [Self.traded.id],
                                       hidden: ["ethereum", Self.traded.id], recognized: [:], catalog: nil, now: Self.now,
                                       quote: Self.quote(extra))
        #expect(hidden.total == 20)
        #expect(hidden.allRows.count == 2 && hidden.rows.count == 1)
        #expect(hidden.allOthers.count == 2 && hidden.others.count == 1)
    }

    @Test func carriedAndSuspicious() {
        let old = Self.now.addingTimeInterval(-7 * 3_600)
        let balances: [String: ChainBalance] = [
            "ethereum": Self.balance(.ethereum, [], carried: [Holding(asset: .native(.ethereum), amount: Self.units(1, 18))],
                                     carriedReadAt: [Asset.native(.ethereum).id: old]),
            "base": Self.balance(.base, [], unlisted: [UnlistedHolding(asset: Self.arrived, amount: Self.units(1, 18), reasons: [.bait])]),
        ]
        let out = Portfolio.compose(balances: balances, customIDs: [], traded: [], hidden: [], recognized: [:], catalog: nil,
                                    now: Self.now, quote: Self.quote())
        // O levado sem leitura ha mais de 6 horas aparece apagado e fica fora do total.
        #expect(out.rows.first?.allNotReadNow == true)
        #expect(out.rows.first?.outsideTotal == true)
        #expect(out.total == 0)
        #expect(out.suspicious.count == 1 && out.others.isEmpty)
    }
}
