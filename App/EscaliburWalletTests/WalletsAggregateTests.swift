import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburWallet

/// "Todas as carteiras": a soma de cada carteira e a da Carteira dela, o mesmo ativo em varias carteiras vira uma linha, a de
/// so observar fica fora do total, e o alto da tela nunca chama de total uma soma parcial ou velha.
@MainActor
struct WalletsAggregateTests {
    static let now = Date(timeIntervalSince1970: 1_900_000_000)

    static func wallet(_ name: String, kind: WalletMeta.Kind = .phrase(wordCount: 12), passphrase: Bool = false) -> WalletMeta {
        let origin: WalletMeta.Origin
        switch kind {
        case .watch: origin = .watch
        case .cold: origin = .cold
        case .phrase: origin = .importedPhrase
        }
        return WalletMeta(id: UUID(), name: name, kind: kind, origin: origin, createdAt: now, accounts: [], fingerprint: nil,
                          hasPassphrase: passphrase, backupConfirmedAt: now)
    }

    static func eth(_ value: Int, at date: Date = now) -> ChainBalance {
        ChainBalance(chainID: "ethereum", holdings: [Holding(asset: .native(.ethereum), amount: BigUInt(value) * BigUInt.power(of: 10, 18))],
                     accountExists: true, unknownTokenCount: 0, fetchedAt: date)
    }

    static func btc(_ sats: Int, at date: Date = now) -> ChainBalance {
        ChainBalance(chainID: "bitcoin", holdings: [Holding(asset: .native(.bitcoin), amount: BigUInt(sats))],
                     accountExists: true, unknownTokenCount: 0, fetchedAt: date)
    }

    static let prices: [String: Quote] = ["bitcoin": Quote(price: 100_000, change24h: 2), "ethereum": Quote(price: 4_000, change24h: -1)]

    static func build(_ inputs: [WalletsAggregate.Input]) -> WalletsAggregate.Result {
        WalletsAggregate.build(inputs, customIDs: [], recognized: [:], catalog: nil, now: now) { asset in
            asset.coingeckoID.flatMap { prices[$0] }.map { ($0, nil) }
        }
    }

    @Test func subtotalsMatchEachWalletAndRowsMerge() {
        let a = Self.wallet("A"), b = Self.wallet("B", passphrase: true)
        let result = Self.build([
            .init(wallet: a, balances: ["ethereum": Self.eth(1), "bitcoin": Self.btc(10_000_000)]),
            .init(wallet: b, balances: ["ethereum": Self.eth(2)]),
        ])
        // Cada subtotal e o total que a Carteira dela mostraria.
        for (input, subtotal) in zip([["ethereum": Self.eth(1), "bitcoin": Self.btc(10_000_000)], ["ethereum": Self.eth(2)]], result.subtotals) {
            let alone = Portfolio.compose(balances: input, customIDs: [], traded: [], hidden: [], recognized: [:], catalog: nil,
                                          now: Self.now) { asset in asset.coingeckoID.flatMap { Self.prices[$0] }.map { ($0, nil) } }
            #expect(subtotal.total == alone.total)
            #expect(subtotal.composition.change24hFiat == alone.change24hFiat)
        }
        #expect(result.total == 4_000 + 10_000 + 8_000)
        // O ETH das duas numa linha so, com um saldo so (o mesmo `Asset.id`).
        let eth = result.rows.first { $0.id == "ethereum" }
        #expect(eth?.positions.count == 1)
        #expect(eth?.fiatValue == 12_000)
        #expect(result.walletCount["ethereum"] == 2 && result.walletCount["bitcoin"] == 1)
        #expect(result.shares["ethereum"]?.map(\.wallet.name) == ["A", "B"])
        #expect(result.rows.map(\.id) == ["ethereum", "bitcoin"])
        #expect(abs(result.change24hFiat - (result.subtotals[0].composition.change24hFiat + result.subtotals[1].composition.change24hFiat)) < 1e-9)
        #expect(result.headline == .complete)
    }

    @Test func observeOnlyIsListedOutsideTheTotal() {
        let mine = Self.wallet("Minha"), watched = Self.wallet("Observada", kind: .watch(chainID: "ethereum"))
        let cold = Self.wallet("Fria", kind: .cold(device: String(repeating: "ab", count: 32)))
        let result = Self.build([
            .init(wallet: mine, balances: ["ethereum": Self.eth(1)]),
            .init(wallet: watched, balances: ["ethereum": Self.eth(100)]),
            .init(wallet: cold, balances: ["bitcoin": Self.btc(100_000_000)]),
        ])
        #expect(result.subtotals.count == 3)
        #expect(result.subtotal(watched.id)?.counts == false)
        #expect(result.subtotal(cold.id)?.counts == true)
        #expect(result.total == 4_000 + 100_000)
        #expect(result.rows.first { $0.id == "ethereum" }?.fiatValue == 4_000)
        // A de so observar sem saldo nao faz o total parcial.
        let unreadWatch = Self.build([.init(wallet: mine, balances: ["ethereum": Self.eth(1)]), .init(wallet: watched, balances: [:])])
        #expect(unreadWatch.headline == .complete)
    }

    @Test func headlineNeverCallsAPartialOrOldSumTheTotal() {
        let a = Self.wallet("A"), b = Self.wallet("B"), c = Self.wallet("C")
        let old = Self.now.addingTimeInterval(-3 * 3_600)
        let stale = Self.build([.init(wallet: a, balances: ["ethereum": Self.eth(1)]), .init(wallet: b, balances: ["ethereum": Self.eth(1, at: old)])])
        #expect(stale.headline == .lastRead(stale: [b.id]))
        #expect(stale.subtotal(b.id)?.state == .stale(old))
        #expect(stale.total == 8_000)

        let partial = Self.build([
            .init(wallet: a, balances: ["ethereum": Self.eth(1)]),
            .init(wallet: b, balances: ["ethereum": Self.eth(1, at: old)]),
            .init(wallet: c, balances: [:], failed: true),
        ])
        #expect(partial.headline == .partial(missing: [c.id]))
        #expect(partial.subtotal(c.id)?.state == .failed)
        #expect(Self.build([.init(wallet: a, balances: [:])]).subtotal(a.id)?.state == .unread)
        #expect(Self.build([.init(wallet: a, balances: [:], loading: true)]).headline == .partial(missing: [a.id]))
    }

    @Test func readTimeIgnoresKnownEmptyChains() {
        let old = Self.now.addingTimeInterval(-86_400)
        let empty = ChainBalance(chainID: "litecoin", holdings: [], accountExists: false, unknownTokenCount: 0, fetchedAt: old, unlisted: [])
        #expect(WalletsAggregate.readTime(["ethereum": Self.eth(1), "litecoin": empty]) == Self.now)
        #expect(WalletsAggregate.readTime(["litecoin": empty]) == old)
        #expect(WalletsAggregate.readTime([:]) == nil)
    }

    @Test func topFourByCountedValue() {
        func row(_ id: String, _ value: Double?) -> PortfolioRow {
            PortfolioRow(id: id, symbol: id, name: id, coingeckoID: id, isStablecoin: false,
                         positions: [Holding(asset: .native(.ethereum), amount: BigUInt.power(of: 10, 18))], price: value, change24h: nil)
        }
        let rows = [row("a", 5), row("b", 50), row("c", nil), row("d", 0), row("e", 20), row("f", 1), row("g", 30)]
        #expect(WalletsAggregate.top(rows).map(\.id) == ["b", "g", "e", "a"])
    }
}
