import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import Foundation

/// "Todas as carteiras" (pedido do dono, 17/12/2026): a soma das carteiras numa tela so, montada so com o que o app ja tem.
/// Nenhum endereco e consultado para montar a soma (docs/seguranca.md: so a carteira aberta e consultada): a carteira por
/// baixo do modo entra com os saldos da tela (`Portfolio.balances`), as outras com o ultimo saldo lido de cada uma
/// (`Metadata.balanceCache`, cada rede com a hora da leitura). Cada carteira passa pela mesma conta da Carteira dela
/// (`Portfolio.compose`): o subtotal de cada uma e o total da Carteira dela.
///
/// Nunca um total parcial com cara de total: com alguma carteira sem saldo nenhum (nunca lida, ou a leitura falhou), um ativo
/// que conta sem preco ou uma rede que nao respondeu, "Total parcial" e uma linha curta com o que falta (auditoria de
/// 17/12/2026, L5). Uma leitura so velha nao muda o alto da tela: "Saldo total", como a Carteira de uma carteira; a idade de
/// cada leitura fica na escolha da carteira do Enviar e do Receber e na folha de cada ativo (pedido do dono, 17/12/2026).
enum WalletsAggregate {
    /// Lida ha menos disto: conta como lida agora.
    static let freshFor: TimeInterval = 10 * 60
    /// Quantos ativos a previa de cada carteira mostra (a escolha da carteira no Enviar e no Receber).
    static let previewCount = 4

    /// O estado do saldo de uma carteira na soma.
    enum ReadState: Equatable {
        /// Lida ha menos de `freshFor`.
        case current
        /// So o ultimo saldo lido, desta hora.
        case stale(Date)
        /// A primeira leitura ainda corre, sem saldo nenhum guardado.
        case loading
        /// Nunca lida neste aparelho.
        case unread
        /// A leitura falhou, sem saldo nenhum guardado.
        case failed

        /// Tem saldo para somar.
        var hasBalance: Bool {
            switch self {
            case .current, .stale: return true
            case .loading, .unread, .failed: return false
            }
        }
    }

    /// O que a soma recebe de cada carteira.
    struct Input {
        let wallet: WalletMeta
        let balances: [String: ChainBalance]
        var traded: Set<String> = []
        var loading = false
        var failed = false
        /// As redes que a ultima leitura nao leu (ids), fora as vazias conhecidas.
        var unreadChains: [String] = []
    }

    /// Uma carteira na soma: a conta da Carteira dela e o estado do saldo.
    struct Subtotal: Identifiable {
        let wallet: WalletMeta
        let composition: Portfolio.Composition
        let state: ReadState
        var id: UUID { wallet.id }
        /// Entra no total: toda carteira do dono (frase, com ou sem passphrase, e a fria com a sessao aberta). A de so observar
        /// aparece, fora do total (o endereco pode ser de outra pessoa).
        var counts: Bool { wallet.signs }
        var total: Double { composition.total }
        /// Os ativos de maior valor que contam, ate `previewCount`.
        var top: [PortfolioRow] { WalletsAggregate.top(composition.rows) }
    }

    /// A linha de um ativo na soma, por carteira (a folha do ativo: quanto em cada uma).
    struct Share: Identifiable {
        let wallet: WalletMeta
        let row: PortfolioRow
        /// A linha veio de "Outros tokens" desta carteira (o token que o dono ja trocou, que conta no total): abre o detalhe dele.
        var other: UnlistedHolding? = nil
        var id: UUID { wallet.id }
    }

    /// O que o alto da tela diz sobre o numero grande.
    enum Headline: Equatable {
        /// Toda carteira que conta tem saldo, com preco e com as redes lidas (agora ou antes): "Saldo total".
        case complete
        /// Falta algo na soma: "Total parcial", e o que falta.
        case partial(Gaps)
    }

    /// Um ativo sem preco ou uma rede nao lida, e a carteira dele.
    struct Gap: Hashable {
        let wallet: UUID
        let item: String
    }

    /// O que falta num "Total parcial": as carteiras sem saldo nenhum, os ativos que contam e estao sem preco, as redes que a
    /// ultima leitura nao leu. A carteira so com o ultimo saldo nao falta: o saldo dela esta na soma.
    struct Gaps: Equatable {
        var missing: [UUID] = []
        var unpriced: [Gap] = []
        var unread: [Gap] = []

        var isEmpty: Bool { missing.isEmpty && unpriced.isEmpty && unread.isEmpty }
    }

    struct Result {
        var subtotals: [Subtotal] = []
        /// Os ativos das carteiras que contam, juntos pela linha da Carteira (`PortfolioRow.id`).
        var rows: [PortfolioRow] = []
        /// Em quantas carteiras esta cada linha.
        var walletCount: [String: Int] = [:]
        /// Cada linha em cada carteira.
        var shares: [String: [Share]] = [:]
        var total: Double = 0
        var change24hFiat: Double = 0
        var headline: Headline = .complete

        var change24hPercent: Double {
            let before = total - change24hFiat
            return before > 0 ? change24hFiat / before * 100 : 0
        }

        func subtotal(_ id: UUID) -> Subtotal? { subtotals.first { $0.id == id } }
    }

    /// A hora do saldo guardado de uma carteira: a leitura mais velha entre as redes com algo (uma rede vazia conhecida nao
    /// envelhece a soma). So redes vazias: a leitura mais nova. Nada guardado: nil.
    static func readTime(_ balances: [String: ChainBalance]) -> Date? {
        let held = balances.values.filter { !Portfolio.knownEmpty($0) }
        if !held.isEmpty { return held.map(\.fetchedAt).min() }
        return balances.values.map(\.fetchedAt).max()
    }

    static func state(balances: [String: ChainBalance], loading: Bool, failed: Bool, now: Date) -> ReadState {
        guard let read = readTime(balances) else { return loading ? .loading : (failed ? .failed : .unread) }
        return now.timeIntervalSince(read) <= freshFor ? .current : .stale(read)
    }

    /// Os ativos de maior valor que contam no total, ate `previewCount`, do maior para o menor.
    static func top(_ rows: [PortfolioRow]) -> [PortfolioRow] {
        Array(rows.filter { ($0.countedValue ?? 0) > 0 }.sorted { ($0.countedValue ?? 0) > ($1.countedValue ?? 0) }.prefix(previewCount))
    }

    /// A soma. `quote` e `catalog`: os da tela (`Portfolio.rowQuote`, a lista embarcada); `customIDs` e `recognized`: os dos
    /// metadados, que valem para todas as carteiras.
    /// `pricesSettled`: a espera dos precos acabou (`Portfolio.priceWaitOver`); antes dela, o ativo sem preco ainda espera e nao
    /// conta como falta.
    static func build(
        _ inputs: [Input], customIDs: Set<String>, recognized: [String: TokenIdentity], catalog: CoinList?, now: Date,
        pricesSettled: Bool = true, quote: (Asset) -> (quote: Quote, staleSince: Date?)?
    ) -> Result {
        var result = Result()
        result.subtotals = inputs.map { input in
            let composition = Portfolio.compose(
                balances: input.balances, customIDs: customIDs, traded: input.traded, hidden: input.wallet.hiddenAssetIDs,
                recognized: recognized, catalog: catalog, now: now, quote: quote
            )
            return Subtotal(wallet: input.wallet, composition: composition,
                            state: state(balances: input.balances, loading: input.loading, failed: input.failed, now: now))
        }
        let counted = result.subtotals.filter(\.counts)
        result.total = counted.reduce(0) { $0 + $1.composition.total }
        result.change24hFiat = counted.reduce(0) { $0 + $1.composition.change24hFiat }
        var gaps = Gaps()
        // A leitura falhou e nao deixou rede nenhuma para dizer (todas as redes dela eram vazias conhecidas): o saldo guardado e
        // so zeros de antes, e a carteira falta na soma como a que nunca foi lida (re-auditoria de 17/12/2026, L-C).
        let blind = Set(inputs.filter { $0.failed && !$0.loading && $0.unreadChains.isEmpty }.map(\.wallet.id))
        gaps.missing = counted.filter { !$0.state.hasBalance || blind.contains($0.id) }.map(\.id)
        let unreadChains = Dictionary(inputs.map { ($0.wallet.id, $0.unreadChains) }, uniquingKeysWith: { first, _ in first })
        for subtotal in counted where subtotal.state.hasBalance && !blind.contains(subtotal.id) {
            // O ativo que conta no total da carteira e esta sem preco fica fora da soma: a soma diz qual (L5).
            if pricesSettled {
                let rows = subtotal.composition.rows.filter { $0.price == nil && !$0.outsideTotal }.map(\.symbol)
                let others = subtotal.composition.others.filter { $0.countsInTotal && $0.fiatValue == nil }.map(\.asset.symbol)
                gaps.unpriced += (rows + others).map { Gap(wallet: subtotal.id, item: $0) }
            }
            gaps.unread += (unreadChains[subtotal.id] ?? []).map { Gap(wallet: subtotal.id, item: Chain.find($0)?.name ?? $0) }
        }
        result.headline = gaps.isEmpty ? .complete : .partial(gaps)
        // Os outros tokens que contam no total (os que o dono ja trocou) entram na lista como linhas: o total nao soma nada que a
        // lista nao mostre (L5).
        let merged = merge(counted.map { subtotal in
            (subtotal.wallet, subtotal.composition.rows + subtotal.composition.others.filter(\.countsInTotal).map(row(for:)))
        })
        let others = Dictionary(counted.map { subtotal in
            (subtotal.id, Dictionary(subtotal.composition.others.filter(\.countsInTotal).map { ($0.id, $0.holding) },
                                     uniquingKeysWith: { first, _ in first }))
        }, uniquingKeysWith: { first, _ in first })
        result.rows = merged.rows
        result.shares = merged.shares.mapValues { parts in
            parts.map { share in
                var share = share
                share.other = others[share.wallet.id]?[share.row.id]
                return share
            }
        }
        result.walletCount = merged.shares.mapValues(\.count)
        return result
    }

    /// O outro token que conta no total, como linha de Ativos.
    static func row(for token: OtherToken) -> PortfolioRow {
        PortfolioRow(id: token.id, symbol: token.asset.symbol, name: token.asset.name, coingeckoID: nil, isStablecoin: false,
                     positions: [Holding(asset: token.asset, amount: token.holding.amount)],
                     price: token.holding.canBePriced ? token.price : nil, change24h: token.change24h, staleSince: token.staleSince)
    }

    /// Junta as linhas das carteiras pela linha da Carteira: o mesmo `Asset.id` soma num saldo so, a cotacao e a da tela
    /// (a mesma em todas). Cada carteira conta como a Carteira dela: a parte que fica fora numa carteira (o token que so chegou
    /// ali) continua fora na linha junta, mesmo com outra carteira contando o mesmo token (`uncountedAmounts`).
    static func merge(_ wallets: [(WalletMeta, [PortfolioRow])]) -> (rows: [PortfolioRow], shares: [String: [Share]]) {
        var order: [String] = []
        var shares: [String: [Share]] = [:]
        for (wallet, rows) in wallets {
            for row in rows {
                if shares[row.id] == nil { order.append(row.id) }
                shares[row.id, default: []].append(Share(wallet: wallet, row: row))
            }
        }
        let rows = order.compactMap { id -> PortfolioRow? in
            guard let parts = shares[id], let first = parts.first?.row else { return nil }
            var amounts: [String: BigUInt] = [:]
            var assets: [String: Asset] = [:]
            var assetOrder: [String] = []
            var uncountedIn: [String: Int] = [:]
            var heldIn: [String: Int] = [:]
            var outside: [String: BigUInt] = [:]
            var notReadNow = Set<String>()
            var notReadSince: [String: Date] = [:]
            for part in parts {
                for position in part.row.positions {
                    let key = position.asset.id
                    if assets[key] == nil {
                        assets[key] = position.asset
                        assetOrder.append(key)
                    }
                    amounts[key] = (amounts[key] ?? BigUInt()) + position.amount
                    heldIn[key, default: 0] += 1
                    if part.row.uncounted.contains(key) { uncountedIn[key, default: 0] += 1 }
                    let away = position.amount.subtractingReportingUnderflow(part.row.countedAmount(position)) ?? BigUInt()
                    if !away.isZero { outside[key] = (outside[key] ?? BigUInt()) + away }
                }
                notReadNow.formUnion(part.row.notReadNow)
                notReadSince.merge(part.row.notReadSince) { min($0, $1) }
            }
            let positions = assetOrder.compactMap { key in assets[key].map { Holding(asset: $0, amount: amounts[key] ?? BigUInt()) } }
            let priced = parts.first { $0.row.price != nil }?.row ?? first
            let wholly = Set(uncountedIn.filter { heldIn[$0.key] == $0.value }.keys)
            var row = PortfolioRow(
                id: id, symbol: first.symbol, name: first.name, coingeckoID: first.coingeckoID, isStablecoin: first.isStablecoin,
                positions: positions, price: priced.price, change24h: priced.change24h, staleSince: priced.staleSince,
                recognized: first.recognized, recognizedLogoConfirmed: parts.allSatisfy(\.row.recognizedLogoConfirmed),
                uncounted: wholly,
                notReadNow: notReadNow, notReadSince: notReadSince
            )
            row.uncountedAmounts = outside.filter { !wholly.contains($0.key) }
            return row
        }
        return (rows.sorted { ($0.fiatValue ?? 0) > ($1.fiatValue ?? 0) }, shares)
    }
}

extension WalletsAggregate {
    /// A soma de agora: a carteira da tela com os saldos dela na memoria (`Portfolio.balances`), as outras com o cache, e os
    /// precos da tela para todas.
    @MainActor
    static func current(session: AppSession, portfolio: Portfolio, loader: AllWalletsLoader, now: Date = Date()) -> Result {
        let shown = portfolio.shownWalletID
        let inputs = session.metadata.wallets.map { wallet -> Input in
            let traded = session.metadata.tradedIDs(for: wallet.id)
            if wallet.id == shown {
                // As redes nao lidas agora: as que falharam e as com um token da lista mostrado com o ultimo saldo (`carried`),
                // como o aviso da Carteira (re-auditoria de 17/12/2026, L-C).
                return Input(wallet: wallet, balances: portfolio.balances, traded: traded, loading: portfolio.readingBalances,
                             failed: portfolio.balancesReadNothing || !portfolio.failedChains.isEmpty,
                             unreadChains: portfolio.readingBalances ? [] : portfolio.unreadChains.map(\.id))
            }
            let cached = session.metadata.balanceCache[wallet.id] ?? [:]
            return Input(wallet: wallet, balances: cached, traded: traded, loading: loader.reading == wallet.id,
                         failed: loader.failed.contains(wallet.id), unreadChains: loader.unreadChains[wallet.id] ?? [])
        }
        return build(inputs, customIDs: Set(session.metadata.customTokens.map(\.id)), recognized: session.metadata.recognizedTokens ?? [:],
                     catalog: EmbeddedCatalog.loaded, now: now, pricesSettled: portfolio.priceWaitOver) { portfolio.rowQuote(for: $0, now: now) }
    }

    /// A idade do ultimo saldo lido de uma carteira: "lida agora", "lida há 12 min", "lida há 3 h", "lida há 2 dias".
    static func age(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return String(localized: "lida agora") }
        if seconds < 3_600 { return String(localized: "lida há \(Int(seconds / 60)) min") }
        if seconds < 48 * 3_600 { return String(localized: "lida há \(Int(seconds / 3_600)) h") }
        return String(localized: "lida há \(Int(seconds / 86_400)) dias")
    }
}

extension WalletsAggregate {
    /// Uma carteira com ordens limite esperando o dono, e quantas.
    struct OrdersWaiting: Equatable {
        let wallet: UUID
        let count: Int
    }

    /// "Carteira X: N ordens limite esperando você" (auditoria de 17/12/2026): no modo, as perguntas das ordens limite esperam
    /// (`LimitRenewalPrompts`) e o modo fica gravado, e quem vive na soma nunca saberia que uma troca esta pronta ou que uma
    /// ordem nova nao foi criada. So do que o app ja tem, sem rede: dos registros cifrados de cada carteira (as trocas em curso,
    /// as de "refazer quando vencer" com o prazo vencido pelo relogio e fora de uma troca, e as trocas tiradas sem a nova,
    /// `droppedReplacements`) e, na de baixo do modo, do que a ultima leitura achou (`center`: as trocas prontas e as vencidas
    /// lidas, ids, cada uma com a carteira dela). Na ordem das carteiras; so as com alguma coisa.
    /// Os avisos do `LimitRenewalCenter` (`replacementNotices`) ficam fora (re-auditoria de 17/12/2026, I-4): nao levam a
    /// carteira, ficam na memoria depois de trocar de carteira, e contados na de baixo seriam de outra.
    static func ordersWaiting(wallets: [WalletMeta], underlying: UUID?, records: [LimitRenewal], dropped: [DroppedReplacement],
                              center: Set<String> = [], now: Date) -> [OrdersWaiting] {
        wallets.compactMap { wallet in
            var ids = Set(records.filter { record in
                record.walletID == wallet.id
                    && (record.isReplacement || record.expiresAt <= now && !LimitReplacements.inReplacement(record.orderID, list: records))
            }.map { $0.orderID.lowercased() })
            var count = dropped.filter { $0.record.walletID == wallet.id }.count
            if wallet.id == underlying { ids.formUnion(center.map { $0.lowercased() }) }
            count += ids.count
            return count > 0 ? OrdersWaiting(wallet: wallet.id, count: count) : nil
        }
    }

    /// As de agora: os registros dos metadados e, na de baixo do modo, o `LimitRenewalCenter`, so lido.
    @MainActor
    static func ordersWaiting(session: AppSession, now: Date = Date()) -> [OrdersWaiting] {
        let center = LimitRenewalCenter.shared
        let underlying = session.selectedWallet?.id
        let ids = Set(center.askableReplacements.filter { $0.walletID == underlying }.map(\.orderID) + center.pending(for: underlying).map(\.id))
        return ordersWaiting(wallets: session.metadata.wallets, underlying: underlying, records: session.metadata.limitRenewals ?? [],
                             dropped: session.metadata.droppedReplacements ?? [], center: ids, now: now)
    }
}
