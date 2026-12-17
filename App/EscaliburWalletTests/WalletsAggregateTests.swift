import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburWallet

/// "Todas as carteiras": a soma de cada carteira e a da Carteira dela, o mesmo ativo em varias carteiras vira uma linha, a de
/// so observar fica fora do total, e o alto da tela nunca chama de total uma soma parcial (a so velha e o total).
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

    /// Pedido do dono, 17/12/2026: uma leitura so velha nao muda o alto da tela ("Saldo total", como a Carteira de uma
    /// carteira; a idade fica na escolha da carteira e na folha do ativo). So o que falta de verdade faz o "Total parcial".
    @Test func headlineIsPartialOnlyWhenSomethingIsMissing() {
        let a = Self.wallet("A"), b = Self.wallet("B"), c = Self.wallet("C")
        let old = Self.now.addingTimeInterval(-3 * 3_600)
        let stale = Self.build([.init(wallet: a, balances: ["ethereum": Self.eth(1)]), .init(wallet: b, balances: ["ethereum": Self.eth(1, at: old)])])
        #expect(stale.headline == .complete)
        // A idade continua no estado da carteira (a escolha do Enviar e do Receber e a folha do ativo a mostram).
        #expect(stale.subtotal(b.id)?.state == .stale(old))
        #expect(stale.total == 8_000)
        // Todas velhas, de dias: ainda "Saldo total".
        let days = Self.now.addingTimeInterval(-3 * 86_400)
        let allOld = Self.build([.init(wallet: a, balances: ["ethereum": Self.eth(1, at: days)]), .init(wallet: b, balances: ["bitcoin": Self.btc(1_000, at: days)])])
        #expect(allOld.headline == .complete)

        // Uma carteira sem saldo nenhum: "Total parcial", so com ela (a velha nao entra no que falta).
        let partial = Self.build([
            .init(wallet: a, balances: ["ethereum": Self.eth(1)]),
            .init(wallet: b, balances: ["ethereum": Self.eth(1, at: old)]),
            .init(wallet: c, balances: [:], failed: true),
        ])
        #expect(partial.headline == .partial(.init(missing: [c.id])))
        #expect(partial.subtotal(c.id)?.state == .failed)
        #expect(Self.build([.init(wallet: a, balances: [:])]).subtotal(a.id)?.state == .unread)
        #expect(Self.build([.init(wallet: a, balances: [:], loading: true)]).headline == .partial(.init(missing: [a.id])))
    }

    /// Auditoria de 17/12/2026, L5: um ativo que conta e esta sem preco, ou uma rede que nao respondeu, nunca deixam o numero
    /// se chamar "Saldo total", mesmo com tudo lido agora.
    @Test func headlineNeverCallsASumWithAnUnpricedRowTheTotal() {
        let a = Self.wallet("A"), b = Self.wallet("B")
        let sol = ChainBalance(chainID: "solana", holdings: [Holding(asset: .native(.solana), amount: BigUInt(5) * BigUInt.power(of: 10, 9))],
                               accountExists: true, unknownTokenCount: 0, fetchedAt: Self.now)
        let inputs: [WalletsAggregate.Input] = [.init(wallet: a, balances: ["ethereum": Self.eth(1)]),
                                                .init(wallet: b, balances: ["solana": sol])]
        let result = Self.build(inputs)
        #expect(result.headline == .partial(.init(unpriced: [.init(wallet: b.id, item: "SOL")])))
        #expect(result.total == 4_000)
        // Antes de a espera dos precos acabar, o ativo ainda espera: nao e falta.
        let waiting = WalletsAggregate.build(inputs, customIDs: [], recognized: [:], catalog: nil, now: Self.now, pricesSettled: false) { asset in
            asset.coingeckoID.flatMap { Self.prices[$0] }.map { ($0, nil) }
        }
        #expect(waiting.headline == .complete)
        // A rede que a ultima leitura nao leu, numa carteira lida agora.
        let unread = Self.build([.init(wallet: a, balances: ["ethereum": Self.eth(1)], unreadChains: ["bitcoin"])])
        #expect(unread.headline == .partial(.init(unread: [.init(wallet: a.id, item: "Bitcoin")])))
    }

    /// Re-auditoria de 17/12/2026, L-C: a rede com um token mostrado pelo ultimo saldo (`carried`) e nao lida agora, e a carteira
    /// so com redes vazias conhecidas cuja leitura falhou falta na soma: nunca "Saldo total".
    @Test func headlineIsPartialWithACarriedChainOrABlindFailure() {
        let a = Self.wallet("A"), b = Self.wallet("B")
        // A rede da Ethereum respondeu, mas com um token levado do ultimo saldo: o loader e a Carteira a dizem nao lida.
        let carried = ChainBalance(chainID: "ethereum", holdings: [], accountExists: true, unknownTokenCount: 0, fetchedAt: Self.now,
                                   carried: [Holding(asset: .native(.ethereum), amount: BigUInt.power(of: 10, 18))])
        let unread = AllWalletsLoader.unread(targets: ["ethereum"], fresh: ["ethereum": carried], known: [:]) ?? []
        let partial = Self.build([.init(wallet: a, balances: ["ethereum": carried], unreadChains: unread)])
        #expect(partial.headline == .partial(.init(unread: [.init(wallet: a.id, item: "Ethereum")])))
        // So redes vazias conhecidas, e a leitura falhou: a carteira falta, como a nunca lida.
        let empty = ChainBalance(chainID: "litecoin", holdings: [], accountExists: false, unknownTokenCount: 0,
                                 fetchedAt: Self.now.addingTimeInterval(-3_600), unlisted: [])
        let blind = Self.build([.init(wallet: a, balances: ["ethereum": Self.eth(1)]), .init(wallet: b, balances: ["litecoin": empty], failed: true)])
        #expect(blind.headline == .partial(.init(missing: [b.id])))
        // Lendo ainda, nao falta; e sem falha, a vazia conhecida nao muda o alto.
        #expect(Self.build([.init(wallet: b, balances: ["litecoin": empty], loading: true, failed: true)]).headline == .complete)
        #expect(Self.build([.init(wallet: b, balances: ["litecoin": empty])]).headline == .complete)
    }

    /// Info da auditoria de 17/12/2026: a parte que so chegou numa carteira continua fora do total na linha junta, mesmo com
    /// outra carteira contando o mesmo token.
    @Test func mergedRowCountsEachWalletLikeItsOwnHome() {
        let a = Self.wallet("A"), b = Self.wallet("B")
        let one = BigUInt.power(of: 10, 18)
        func row(_ uncounted: Bool) -> PortfolioRow {
            PortfolioRow(id: "ethereum", symbol: "ETH", name: "Ether", coingeckoID: "ethereum", isStablecoin: false,
                         positions: [Holding(asset: .native(.ethereum), amount: one)], price: 4_000, change24h: nil,
                         uncounted: uncounted ? [Asset.native(.ethereum).id] : [])
        }
        let merged = WalletsAggregate.merge([(a, [row(false)]), (b, [row(true)])]).rows
        #expect(merged.count == 1)
        #expect(merged.first?.fiatValue == 8_000)
        #expect(merged.first?.countedValue == 4_000)
        #expect(merged.first?.uncountedValue == 4_000)
        #expect(merged.first?.outsideTotal == false)
        let both = WalletsAggregate.merge([(a, [row(true)]), (b, [row(true)])]).rows
        #expect(both.first?.outsideTotal == true && both.first?.countedValue == nil)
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

    /// Auditoria de 17/12/2026: no modo as perguntas das ordens limite esperam, e a soma diz, por carteira, quantas esperam o
    /// dono, so do que ja esta gravado (e, na de baixo, do que a ultima leitura achou).
    @Test func ordersWaitingCountsWhatIsStoredPerWallet() {
        let a = Self.wallet("A"), b = Self.wallet("B"), c = Self.wallet("C"), d = Self.wallet("D")
        func record(_ id: String, _ wallet: WalletMeta, expiresIn: TimeInterval) -> LimitRenewal {
            LimitRenewal(orderID: id, walletID: wallet.id, chainID: Chain.base.id, sellAssetID: "a", buyAssetID: "b", amountIn: 1,
                         minimumOut: 1, validFor: 3_600, expiresAt: Self.now.addingTimeInterval(expiresIn))
        }
        // B: uma troca em curso (a antiga cancelada, a nova por criar); o "refazer" da antiga nao conta de novo.
        var swap = record("0xnova", b, expiresIn: 3_600)
        swap.replacement = LimitRenewal.Replacement(oldOrderID: "0xVELHA", oldVenue: .cow, shownSold: 0)
        let old = record("0xvelha", b, expiresIn: -60)
        // C: uma vencida pelo relogio e uma ainda no prazo (esta nao espera ninguem).
        let due = record("0xvencida", c, expiresIn: -60), open = record("0xaberta", c, expiresIn: 3_600)
        // D: uma troca tirada sem a nova ("a ordem nova nao foi criada").
        let dropped = DroppedReplacement(record: record("0xtirada", d, expiresIn: 3_600), reason: "x", at: Self.now)
        let records = [swap, old, due, open]
        let rows = WalletsAggregate.ordersWaiting(wallets: [a, b, c, d], underlying: a.id, records: records, dropped: [dropped], now: Self.now)
        #expect(rows == [.init(wallet: b.id, count: 1), .init(wallet: c.id, count: 1), .init(wallet: d.id, count: 1)])
        // Na de baixo, o que a ultima leitura achou (ids, cada um com a carteira dele); o mesmo id nao conta duas vezes.
        let underlying = WalletsAggregate.ordersWaiting(wallets: [a, b, c, d], underlying: c.id, records: records, dropped: [dropped],
                                                        center: ["0xVENCIDA", "0xoutra"], now: Self.now)
        #expect(underlying.first { $0.wallet == c.id }?.count == 2)
        // Re-auditoria, I-4: os avisos do centro nao levam a carteira e nao entram na conta de carteira nenhuma; a de baixo sem
        // registro nem leitura fica sem linha.
        let quiet = WalletsAggregate.ordersWaiting(wallets: [a, b, c, d], underlying: a.id, records: records, dropped: [dropped], now: Self.now)
        #expect(quiet.first { $0.wallet == a.id } == nil)
        // Nada gravado: nenhuma linha.
        #expect(WalletsAggregate.ordersWaiting(wallets: [a, b], underlying: a.id, records: [], dropped: [], now: Self.now).isEmpty)
    }
}
