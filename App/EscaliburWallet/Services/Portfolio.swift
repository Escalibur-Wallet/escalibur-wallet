import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import Foundation
import Observation

/// Um ativo na lista da carteira: o mesmo ativo em varias redes vira uma linha so.
struct PortfolioRow: Identifiable, Hashable {
    let id: String
    let symbol: String
    let name: String
    let coingeckoID: String?
    let isStablecoin: Bool
    /// Cada rede onde a carteira tem este ativo, com a quantidade.
    let positions: [Holding]
    let price: Double?
    let change24h: Double?
    /// A cotacao e a ultima conhecida, mais velha que `LastKnownQuotes.staleAfter`: a hora dela. A linha mostra o valor com
    /// a hora no lugar da variacao, e o total avisa (pedido do dono, 15/12/2026). nil: recente.
    var staleSince: Date? = nil
    /// Token fora da lista que o CoinGecko lista com o contrato exato: nome, simbolo e
    /// logo de la, sem o selo de nao verificado. Reconhecido nao e verificado: sem troca.
    var recognized: TokenIdentity? = nil
    /// A lista embarcada confirma o contrato de cada rede da linha reconhecida para o id dela (`CoinList.confirms`).
    var recognizedLogoConfirmed = false
    /// As posicoes da linha que ficam fora do total (os ids dos ativos): o token que chegou sem o dono pedir e ele nunca
    /// trocou pelo app, com preco de uma fonte so (`WalletTotal`, pentest final, C1). Por posicao, e nao pela linha: a moeda
    /// em duas redes, uma que conta e outra que so chegou, soma a que conta (revisao de 08/12/2026; antes a linha inteira saia).
    var uncounted: Set<String> = []
    /// As posicoes (ids dos ativos) com o ultimo saldo conhecido, nao lido agora (`ChainBalance.carried`, pentest de
    /// 15/12/2026, D12): a linha fica apagada, e a tela do ativo nao envia, troca nem leva por ponte a partir delas.
    var notReadNow: Set<String> = []
    /// Pentest de 15/12/2026, L1: as posicoes levadas sem leitura de verdade ha mais de 6 horas, com a hora da ultima leitura:
    /// fora do total (estao tambem em `uncounted`), e a tela do ativo diz "Não lido desde …".
    var notReadSince: [String: Date] = [:]
    /// So nas linhas juntas de "Todas as carteiras" (`WalletsAggregate.merge`): a parte de uma posicao que fica fora do total
    /// porque so chegou na carteira que a tem, quando outra carteira a conta (auditoria de 17/12/2026, info). Cada carteira
    /// conta como a Carteira dela, e a soma junta depois.
    var uncountedAmounts: [String: BigUInt] = [:]
    /// Nenhuma posicao da linha foi lida agora.
    var allNotReadNow: Bool { !notReadNow.isEmpty && positions.allSatisfy { notReadNow.contains($0.asset.id) } }
    /// Nenhuma posicao da linha conta: o valor dela e so estimativa, fora do total e da variacao da carteira.
    var outsideTotal: Bool {
        (!uncounted.isEmpty || !uncountedAmounts.isEmpty) && positions.allSatisfy { countedAmount($0).isZero }
    }

    /// O que a posicao soma no total: nada se ela fica fora, ou o que sobra da parte fora (`uncountedAmounts`).
    func countedAmount(_ position: Holding) -> BigUInt {
        if uncounted.contains(position.asset.id) { return BigUInt() }
        guard let outside = uncountedAmounts[position.asset.id] else { return position.amount }
        return position.amount.subtractingReportingUnderflow(outside) ?? BigUInt()
    }

    /// As casas da linha: as maiores entre as redes (o USDT tem 6 na Ethereum e 18 na BNB).
    var decimals: Int { positions.map(\.asset.decimals).max() ?? 0 }
    var chains: [Chain] { positions.compactMap(\.asset.chain) }

    /// A soma das redes, cada uma levada as casas da linha. Somar as unidades cruas, com
    /// casas diferentes, mostrava 1 USDT da Ethereum mais 1 da BNB como 10^12 USDT
    /// (revisao de seguranca de 15/10/2026, A1).
    var totalAmount: BigUInt {
        let places = decimals
        return positions.reduce(BigUInt()) { $0 + $1.amount * BigUInt.power(of: 10, places - $1.asset.decimals) }
    }

    var fiatValue: Double? {
        guard let price else { return nil }
        return positions.reduce(0) { $0 + Fmt.double($1.amount, decimals: $1.asset.decimals) * price }
    }

    /// O que a linha soma no total: so as posicoes que contam. Nada quando o valor inteiro e estimativa.
    var countedValue: Double? {
        guard let price, !outsideTotal else { return nil }
        return positions.reduce(0) { $0 + Fmt.double(countedAmount($1), decimals: $1.asset.decimals) * price }
    }
    /// O valor das posicoes fora do total, e quantas sao.
    var uncountedValue: Double {
        guard let price else { return 0 }
        return positions.reduce(0) { sum, position in
            let outside = position.amount.subtractingReportingUnderflow(countedAmount(position)) ?? BigUInt()
            return sum + Fmt.double(outside, decimals: position.asset.decimals) * price
        }
    }
    var uncountedPositions: Int {
        price == nil ? 0 : positions.filter { !$0.amount.isZero && countedAmount($0) < $0.amount }.count
    }
    /// A moeda que o dono adicionou imita uma protegida (o nome ou o simbolo de uma stablecoin, de uma nativa ou de um token
    /// da lista nesta rede): o aviso de quando ela foi adicionada continua em toda linha (pentest final, C3).
    var imitatesKnown: Bool { isCustom && positions.contains { TokenSafety.imitates($0.asset) } }

    /// Logo: o da moeda; se o ativo so existe numa rede que nao e a dele, leva selo.
    var logoName: String? { coingeckoID.map { "logo-\($0)" } }

    /// `.custom` numa moeda que o dono adicionou; nil na lista conferida e nas nativas.
    var origin: Asset.Origin? { positions.first?.asset.origin }
    var isCustom: Bool { origin == .custom }
    /// Da lista conferida da Escalibur (ou moeda nativa): so ela tem troca.
    var isCurated: Bool { positions.allSatisfy { $0.asset.isVerified } }
    /// O ativo cuja logo vem pelo contrato: moeda custom ou reconhecida.
    var contractLogoAsset: Asset? { isCustom || recognized != nil ? positions.first?.asset : nil }
    /// A logo embarcada da linha: a da moeda da lista ou, no token reconhecido pelo CoinGecko pelo contrato exato, a
    /// da moeda que ele e. Token sem reconhecimento fica sem (as letras), mesmo com o nome de uma moeda conhecida.
    var logoID: String? { coingeckoID ?? (recognizedLogoConfirmed ? recognized?.coingeckoID : nil) }
}

/// Um token fora da lista e das moedas custom, para "Outros tokens" e "Mostrar
/// suspeitos". O preco so existe se uma fonte confiavel tiver o contrato.
struct OtherToken: Identifiable, Hashable {
    let holding: UnlistedHolding
    let price: Double?
    let change24h: Double?
    /// Ja usado numa troca ou ordem pelo app: entra no total. O que so chegou fica de fora (`WalletTotal`).
    var countsInTotal = false
    /// O preco e o ultimo conhecido, desatualizado desde esta hora (`PortfolioRow.staleSince`).
    var staleSince: Date? = nil

    var id: String { holding.asset.id }
    var asset: Asset { holding.asset }
    var isSuspicious: Bool { holding.isSuspicious }

    /// Sem valor: suspeito, ou com as casas decimais que a rede nao confirmou.
    var fiatValue: Double? {
        guard let price, holding.canBePriced else { return nil }
        return Fmt.double(holding.amount, decimals: holding.asset.decimals) * price
    }

    var countedValue: Double? { countsInTotal ? fiatValue : nil }
}

@MainActor
@Observable
final class Portfolio {
    private(set) var rows: [PortfolioRow] = []
    /// Todas as linhas, inclusive as que o dono escondeu (para Gerenciar ativos).
    private(set) var allRows: [PortfolioRow] = []
    private(set) var total: Double = 0
    private(set) var change24hFiat: Double = 0
    private(set) var loading = false
    /// Os saldos da carteira da tela, as novas tentativas incluidas, ja chegaram nesta leitura: o que falta dela (cotacoes,
    /// preco por contrato, reconhecimento) nao muda o que ha para enviar (09/12/2026).
    private var balancesSettled = false
    /// Algum saldo ainda pode chegar: o Enviar so diz "nada para enviar" sem isto, sem esperar as cotacoes.
    var readingBalances: Bool { loading && !balancesSettled }
    private(set) var failedChains: [Chain] = []
    /// Tokens fora da lista em redes que so dizem quantos sao (Sui), escondidos.
    private(set) var unknownTokens = 0
    /// Tokens fora da lista e das moedas custom, sem suspeita: "Outros tokens".
    private(set) var others: [OtherToken] = []
    /// Todos os outros tokens, inclusive os que o dono escondeu (para Gerenciar ativos).
    private(set) var allOthers: [OtherToken] = []
    /// Os que tem cara de golpe: atras de "Mostrar suspeitos".
    private(set) var suspicious: [OtherToken] = []
    /// Preco por contrato (moeda custom e outros tokens), por `Asset.id`.
    private(set) var tokenQuotes: [String: Quote] = [:]

    #if DEBUG
    /// `-tela token-grafico`: o preco por contrato de um token que a carteira de teste nao tem.
    func debugSetTokenQuote(_ quote: Quote, for id: String) {
        tokenQuotes[id] = quote
        lastKnown.record([Self.contractQuotePrefix + id: DatedQuote(quote: quote, fetchedAt: Date())])
    }
    #endif
    private(set) var lastUpdated: Date?
    private(set) var offline = false
    /// A ultima leitura do saldo da carteira da tela nao trouxe rede nenhuma (as tres tentativas incluidas). Com todas as redes
    /// vazias conhecidas, a Carteira nao avisa (`failedChains` fica vazia); a soma de "Todas as carteiras" diz que ela falta
    /// (re-auditoria de 17/12/2026, L-C). Zera ao trocar de carteira.
    private(set) var balancesReadNothing = false

    /// A ultima cotacao de verdade de cada ativo, com a hora dela (pedido do dono, 15/12/2026): a resposta que falhou ou
    /// veio sem alguns ids (o CoinGecko em pausa e a reserva sem os tokens menores) nunca tira o preco que a carteira ja
    /// tinha, e a linha e o total mostram esse preco marcado com a hora, ate um dia (`LastKnownQuotes`). As chaves sao as do
    /// cache. `quotes` e `tokenQuotes` NAO sao so a resposta de agora: guardam o cache da abertura, o convertido na troca de
    /// moeda e o preco por contrato ate um dia. Quem DECIDE pelo preco (a tolerancia, o "abaixo do mercado", a voz, o valor
    /// digitado em moeda) le `firmQuote` / `firmPrice`, so a resposta de verdade de ate `LastKnownQuotes.staleAfter`
    /// (pentest de 15/12/2026, D6); quem so mostra le os mapas ou `shownQuote`.
    private var lastKnown = LastKnownQuotes()
    /// A marca de desatualizado so aparece depois da espera do preco: na abertura, o cache fica na tela sem a marca ate a
    /// leitura responder ou o prazo passar, como antes.
    var showsStalePrices: Bool { !loading || priceWaitOver }

    /// A linha ainda espera a cotacao: no lugar do valor, a barra que brilha, em vez de
    /// "sem preco" (pedido do dono, 16/10/2026). Moeda da lista sempre tem preco, entao
    /// espera enquanto houver rede; token custom espera so a leitura em curso.
    func awaitingPrice(_ row: PortfolioRow) -> Bool {
        row.price == nil && !priceWaitOver && (loading || (row.coingeckoID != nil && !offline))
    }

    /// A espera do preco acabou: a consulta respondeu (com ou sem o preco da moeda) ou passou o prazo. Dai em diante, a linha
    /// sem preco mostra "sem preco" (ou "nao carregou", com a consulta caida) e fica fora do total, e nunca a barra que brilha
    /// para sempre (relato do dono, 28/11/2026: o BNB Frog, sem preco na reserva com o CoinGecko limitado).
    private(set) var priceWaitOver = false
    /// A ultima consulta dos precos da lista nao respondeu (nenhuma das fontes).
    private(set) var quotesFailed = false
    static let priceWait: Duration = .seconds(10)
    private var priceWaitGeneration = 0

    /// Uma espera nova: o prazo conta daqui.
    private func startPriceWait() {
        priceWaitGeneration &+= 1
        let generation = priceWaitGeneration
        priceWaitOver = false
        Task { [weak self] in
            try? await Task.sleep(for: Self.priceWait)
            guard let self, self.priceWaitGeneration == generation else { return }
            self.priceWaitOver = true
        }
    }
    private(set) var balances: [String: ChainBalance] = [:]
    private(set) var quotes: [String: Quote] = [:]
    /// Preco do bitcoin em cada moeda ("brl", "usd", "eur"): converte o total para as
    /// outras unidades com a mesma cotacao de referencia.
    private(set) var bitcoinPrices: [String: Double] = [:]

    private var walletID: UUID?
    /// A carteira cujos saldos estao em `balances` (a soma de todas as carteiras le a da tela daqui, e as outras do cache).
    var shownWalletID: UUID? { walletID }
    /// Carteiras cujos saldos ja foram lidos da rede nesta sessao.
    private var refreshedIDs: Set<UUID> = []

    /// Mostra o cache na hora e atualiza por baixo.
    /// A moeda do app mudou. Os precos na tela viram a moeda nova na hora, pela cotacao do
    /// bitcoin nas duas (a mesma conta do total em outra unidade), e so os precos sao buscados
    /// de novo, por baixo: os saldos das redes ficam. Antes os precos saiam e a carteira
    /// inteira era lida de novo, e o saldo parecia recalcular do zero (pedido do dono,
    /// 18/10/2026). Sem a cotacao do bitcoin nas duas, os precos saem ate os novos chegarem.
    func currencyChanged(_ wallet: WalletMeta?, session: AppSession, from old: String) {
        let new = session.metadata.settings.currency
        // As ultimas conhecidas sao da moeda antiga: as que a resposta de agora nao trazia viram convertidas como as outras
        // (no prazo do convertido), e a memoria recomeca na moeda nova.
        let now = Date()
        for (key, entry) in lastKnown.entries where converted[key] == nil {
            if key.hasPrefix(Self.contractQuotePrefix) {
                let id = String(key.dropFirst(Self.contractQuotePrefix.count))
                if tokenQuotes[id] == nil, lastKnown.quote(key, now: now) != nil { tokenQuotes[id] = entry.quote }
            } else if quotes[key] == nil, lastKnown.quote(key, now: now) != nil {
                quotes[key] = entry.quote
            }
        }
        // Pentest de 15/12/2026, F4: a hora em que cada preco foi buscado de verdade fica com o convertido (a conversao nao
        // renova a idade): o ja convertido guarda a de antes, o resto a da ultima conhecida que ainda vale.
        var origins: [String: Date] = [:]
        for (key, entry) in lastKnown.entries where lastKnown.quote(key, now: now) != nil { origins[key] = entry.fetchedAt }
        for (key, date) in convertedFetchedAt where converted[key] != nil { origins[key] = date }
        lastKnown.removeAll()
        if let from = bitcoinPrices[old], let to = bitcoinPrices[new], from > 0, to > 0 {
            let factor = to / from
            quotes = quotes.mapValues { $0.converted(by: factor) }
            tokenQuotes = tokenQuotes.mapValues { $0.converted(by: factor) }
            // O prazo conta da primeira conversao: trocar de moeda de novo nao renova uma estimativa velha.
            let keys = Array(quotes.keys) + tokenQuotes.keys.map { Self.contractQuotePrefix + $0 }
            converted = Dictionary(uniqueKeysWithValues: keys.map { ($0, converted[$0] ?? now) })
            convertedFetchedAt = origins.filter { converted[$0.key] != nil }
        } else {
            quotes = [:]
            tokenQuotes = [:]
            converted = [:]
            convertedFetchedAt = [:]
        }
        if let wallet { recompute(wallet) }
        Task { await refreshQuotes(wallet, session: session) }
        // No fim do prazo, o convertido sai da tela mesmo sem resposta das fontes: quem le `quotes` direto (a Troca aberta)
        // nao fica com o vencido ate o proximo recalculo.
        if let wallet, !converted.isEmpty {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.convertedHold + 1))
                // A carteira de agora, e nao a da troca: um ativo escondido ou mostrado nesses 10 minutos fica como esta.
                guard let self, let current = session.metadata.wallets.first(where: { $0.id == wallet.id }),
                      self.stillShown(current, session) else { return }
                self.recompute(current)
            }
        }
    }

    /// Os precos convertidos na troca de moeda, e quando: ficam na tela por 10 minutos enquanto o preco na moeda nova nao
    /// chega. A fonte de reserva (o CoinGecko limita logo depois da troca) nao tem os tokens menores, e um token pequeno
    /// ficava carregando (relatado no iPhone). Fora isso, o que a resposta nao traz sai, como antes. O convertido nunca vai para o
    /// cache e nunca decide a voz (`firmPrice`). As chaves: o id do CoinGecko, ou `contractQuotePrefix` + o `Asset.id`.
    private var converted: [String: Date] = [:]
    /// Pentest de 15/12/2026, F4: a hora em que o preco convertido foi buscado na fonte (na moeda antiga). So vale com a
    /// chave em `converted`; o preco convertido mais velho que `LastKnownQuotes.staleAfter` mostra essa hora, como a ultima
    /// conhecida (antes a conversao o mostrava como se fosse de agora).
    private var convertedFetchedAt: [String: Date] = [:]
    static let convertedHold: TimeInterval = 600

    private func held(_ key: String, _ now: Date) -> Bool {
        converted[key].map { now.timeIntervalSince($0) < Self.convertedHold } ?? false
    }

    /// A resposta de agora: entra em `lastKnown`, com a hora de cada cotacao, e o que nao veio fica la (15/12/2026). Em
    /// `quotes`, so a resposta e o convertido no prazo, como antes: quem decide pelo preco nao recebe o de horas atras.
    private func merged(_ fresh: [String: DatedQuote]) -> [String: Quote] {
        let now = Date()
        lastKnown.record(fresh)
        let keep = quotes.filter { key, _ in fresh[key] == nil && held(key, now) }
        converted = converted.filter { key, _ in key.hasPrefix(Self.contractQuotePrefix) || keep[key] != nil }
        return fresh.mapValues(\.quote).merging(keep) { new, _ in new }
    }

    /// Os precos por contrato novos, com os de antes: os de verdade ficam ate vencer (`LastKnownQuotes.maxAge`); os
    /// convertidos, so no prazo.
    private func mergedTokens(_ found: [String: DatedQuote]) -> [String: Quote] {
        let now = Date()
        lastKnown.record(Dictionary(uniqueKeysWithValues: found.map { (Self.contractQuotePrefix + $0.key, $0.value) }))
        let keep = tokenQuotes.filter { id, _ in
            let key = Self.contractQuotePrefix + id
            guard found[id] == nil else { return false }
            if converted[key] != nil { return held(key, now) }
            // Sem hora (nunca deveria faltar): fica, como antes.
            return lastKnown.entries[key] == nil || lastKnown.quote(key, now: now) != nil
        }
        converted = converted.filter { key, _ in
            !key.hasPrefix(Self.contractQuotePrefix) || keep[String(key.dropFirst(Self.contractQuotePrefix.count))] != nil
        }
        return keep.merging(found.mapValues(\.quote)) { $1 }
    }

    /// Tira dos mapas o convertido que passou do prazo: com as fontes fora, ele sumia so do `price(of:)`, e os totais, as
    /// linhas e quem le `quotes` direto ainda o mostravam (revisao de seguranca de 05/11/2026). E a cotacao de verdade que
    /// passou de um dia sem resposta nova (`LastKnownQuotes.maxAge`): o ativo volta a "sem preco" (15/12/2026).
    private func purgeExpiredConverted() {
        let now = Date()
        for key in converted.keys where !held(key, now) {
            converted[key] = nil
            if key.hasPrefix(Self.contractQuotePrefix) {
                tokenQuotes[String(key.dropFirst(Self.contractQuotePrefix.count))] = nil
            } else {
                quotes[key] = nil
            }
        }
        for key in lastKnown.expire(now: now) where converted[key] == nil {
            if key.hasPrefix(Self.contractQuotePrefix) {
                tokenQuotes[String(key.dropFirst(Self.contractQuotePrefix.count))] = nil
            } else {
                quotes[key] = nil
            }
        }
    }

    /// A cotacao que a linha mostra, e desde quando ela esta desatualizada. O convertido na troca de moeda mostra o que esta
    /// em `current`, como antes; o resto, a ultima conhecida que ainda vale (`lastKnown`), com a hora dela.
    private func shownQuote(_ key: String, current: Quote?, now: Date) -> (quote: Quote, staleSince: Date?)? {
        if converted[key] != nil {
            // F4: a idade de verdade do convertido (a hora da busca na moeda antiga), e nao a da conversao.
            let origin = convertedFetchedAt[key].flatMap { LastKnownQuotes.isStale($0, now: now) ? $0 : nil }
            return current.map { ($0, origin) }
        }
        if let entry = lastKnown.quote(key, now: now) {
            return (entry.quote, LastKnownQuotes.isStale(entry.fetchedAt, now: now) ? entry.fetchedAt : nil)
        }
        return current.map { ($0, nil) }
    }

    /// O cache de cotacoes: so o que veio da fonte, na moeda de agora, com a hora de cada uma. A ultima conhecida que a
    /// resposta de agora nao trouxe vai junto: reabrir o app no meio da pausa do CoinGecko nao perde o preco (15/12/2026).
    /// Toda cotacao de verdade passa por `lastKnown` (`merged`, `mergedTokens`, `refreshChain`); a que nao tem hora nao vai
    /// para o disco, para nunca voltar na abertura seguinte como se fosse de agora.
    private var quoteCacheEntries: (quotes: [String: Quote], dates: [String: Date]) {
        let real = lastKnown.entries.filter { converted[$0.key] == nil }
        return (real.mapValues(\.quote), real.mapValues(\.fetchedAt))
    }

    /// Grava o cache de cotacoes e a hora de cada uma.
    private func storeQuoteCache(_ session: AppSession) {
        let entries = quoteCacheEntries
        session.metadata.quoteCache = entries.quotes
        session.metadata.quoteDates = entries.dates
    }

    /// So os precos, na moeda de agora, para os saldos que ja estao na tela.
    func refreshQuotes(_ wallet: WalletMeta?, session: AppSession) async {
        guard let wallet else { return }
        // Os precos por contrato levam os tokens desta carteira: logo depois de uma troca de ou para uma silenciosa, so depois do
        // intervalo (`WalletSwitchGap`).
        guard await WalletSwitchGap.shared.clear(for: wallet, stillWanted: { self.walletID == wallet.id }) else { return }
        defer { WalletSwitchGap.shared.ended(wallet.id) }
        let base = session.metadata.settings.currency
        let ids = Set(Chain.all.map(\.coingeckoID) + TokenRegistry.tokens.compactMap(\.coingeckoID))
        if !loading { startPriceWait() }
        var fresh = try? await MarketService.shared.datedQuotes(ids: Array(ids), currency: base)
        #if DEBUG
        if debugPriceSourceSilent { fresh = nil }
        #endif
        guard walletID == wallet.id, stillIn(base, session) else { return }
        // A consulta terminou: com ou sem o preco de cada moeda, a espera acaba aqui.
        quotesFailed = fresh == nil
        priceWaitOver = true
        if let fresh, !fresh.isEmpty {
            // O convertido na troca de moeda fica ate o preco novo chegar (`merged`).
            quotes = merged(fresh)
            if let btc = fresh["bitcoin"]?.quote.price { bitcoinPrices[base] = btc }
        }
        recompute(wallet)
        let priced = Self.contractPriced(balances)
        if !priced.isEmpty {
            let found = await MarketService.shared.datedTokenQuotes(priced, currency: base, knownIDs: recognizedIDs)
            guard walletID == wallet.id, stillIn(base, session) else { return }
            tokenQuotes = mergedTokens(found)
            recompute(wallet)
        }
        guard stillShown(wallet, session) else { return }
        storeQuoteCache(session)
        prune(session)
        try? session.persist()
    }

    /// Os mapas por ativo so com o que alguma carteira tem, a desta tela inclusive: a carteira removida fora da tela nao
    /// volta pela proxima gravacao desta (revisao da decima terceira passada).
    private func prune(_ session: AppSession) {
        let held = Set(balances.values.flatMap { $0.holdings.map(\.asset.id) + ($0.unlisted ?? []).map(\.asset.id) })
        AppSession.pruneAssetMaps(&session.metadata, keeping: held)
        // O convertido nao esta no cache e fica, no prazo dele (sai na troca de carteira, que zera `converted`).
        tokenQuotes = tokenQuotes.filter { session.metadata.quoteCache[Self.contractQuotePrefix + $0.key] != nil || converted[Self.contractQuotePrefix + $0.key] != nil }
        lastKnown.keep { !$0.hasPrefix(Self.contractQuotePrefix) || session.metadata.quoteCache[$0] != nil }
        recognizedTokens = session.metadata.recognizedTokens ?? [:]
    }

    /// A carteira ainda e a da tela, ainda existe e o app esta destravado: a guarda de todo escritor que grava o que a
    /// leitura dela achou (decima terceira passada e a revisao dela).
    private func stillShown(_ wallet: WalletMeta, _ session: AppSession) -> Bool {
        walletID == wallet.id && session.phase == .unlocked && session.metadata.wallets.contains { $0.id == wallet.id }
    }

    /// Ao travar, ao apagar tudo e ao remover a carteira da tela: nada dela fica na memoria, e uma leitura em curso nao
    /// grava mais nada (o `esquecer` do Android). `wallet` nil esquece qualquer uma.
    func forget(_ wallet: UUID? = nil) {
        if let wallet, wallet != walletID { return }
        // A leitura em curso para tambem: nada desta carteira sai mais depois de travar (auditoria de 17/12/2026, M2).
        cancelRead()
        walletID = nil
        converted = [:]
        rows = []
        allRows = []
        total = 0
        change24hFiat = 0
        failedChains = []
        unknownTokens = 0
        others = []
        allOthers = []
        suspicious = []
        tokenQuotes = [:]
        lastKnown.removeAll()
        quotesFailed = false
        lastUpdated = nil
        offline = false
        balancesReadNothing = false
        balances = [:]
        quotes = [:]
        refreshedIDs = []
        pendingRefresh = false
        recognizedTokens = [:]
    }

    func show(_ wallet: WalletMeta?, session: AppSession, force: Bool = false) {
        guard let wallet else {
            rows = []
            total = 0
            walletID = nil
            return
        }
        sessionCustomIDs = session.metadata.customTokens.map(\.id)
        sessionTradedIDs = Array(session.metadata.tradedIDs(for: wallet.id))
        recognizedTokens = session.metadata.recognizedTokens ?? [:]
        // As logos ja conhecidas entram antes de a tela pedir: aparecem na hora.
        let known = session.metadata.tokenLogos ?? [:]
        let recognizedImages = recognizedTokens.values.compactMap { identity in identity.image.map { (identity.assetID, $0) } }
        let cachedLogos = (session.metadata.balanceCache[wallet.id] ?? [:]).values.flatMap { $0.unlisted ?? [] }
            .compactMap { item in item.logo.map { (item.asset.id, $0) } }
        if EmbeddedCatalog.loaded == nil {
            // A linha reconhecida so ganha a logo com a lista lida: quando ela chega, a carteira se remonta.
            Task {
                _ = await EmbeddedCatalog.load()
                guard self.walletID == wallet.id else { return }
                self.recompute(wallet)
                // Os ids pela lista embarcada so existem agora: o preco dos tokens pelo id vai ja, sem esperar a proxima leitura.
                await self.refreshQuotes(wallet, session: session)
            }
        }
        Task {
            await TokenLogoResolver.shared.seed(known)
            for (id, url) in recognizedImages + cachedLogos { await TokenLogoResolver.shared.remember(url, for: id) }
        }
        if force, walletID == wallet.id {
            recompute(wallet)
            return
        }
        if walletID != wallet.id {
            walletID = wallet.id
            balancesSettled = false
            balancesReadNothing = false
            converted = [:]
            balances = session.metadata.balanceCache[wallet.id] ?? [:]
            // O cache com a hora de cada cotacao; a gravada antes de 15/12/2026 leva a hora da ultima leitura. A que passou de
            // um dia nao volta para a tela.
            lastKnown = LastKnownQuotes(cache: session.metadata.quoteCache, dates: session.metadata.quoteDates,
                                        fallback: session.metadata.cachedAt)
            lastKnown.expire(now: Date())
            let cached = lastKnown.quotes
            quotes = cached.filter { !$0.key.hasPrefix(Self.contractQuotePrefix) }
            tokenQuotes = Dictionary(uniqueKeysWithValues: cached.compactMap { key, quote in
                key.hasPrefix(Self.contractQuotePrefix) ? (String(key.dropFirst(Self.contractQuotePrefix.count)), quote) : nil
            })
            lastUpdated = session.metadata.cachedAt
            recompute(wallet)
        }
    }

    /// Para as telas fora da Carteira (Trocar, Enviar): o saldo nao pode depender de a
    /// aba Carteira ja ter aparecido. Mostra o cache e, se esta carteira ainda nao foi
    /// lida da rede nesta sessao, le. Leitura em andamento nao e repetida.
    func ensureLoaded(_ wallet: WalletMeta?, session: AppSession) async {
        guard let wallet else { return }
        show(wallet, session: session)
        guard !refreshedIDs.contains(wallet.id) else { return }
        await refresh(wallet, session: session, force: false)
    }

    /// A ultima leitura completa de cada carteira nesta sessao.
    private var lastRead: [UUID: Date] = [:]
    /// Voltar para a Carteira le de novo no maximo uma vez por minuto; puxar para
    /// atualizar sempre le.
    static let automaticInterval: TimeInterval = 60
    /// Rede que estava vazia e foi lida ha menos disto fica fora da leitura automatica:
    /// recebimento novo nela aparece em ate 5 minutos, ou na hora ao puxar.
    static let emptyChainInterval: TimeInterval = 300
    /// Quantas redes leem ao mesmo tempo: 26 de uma vez estouravam o limite dos
    /// provedores gratis (429), e as que tem saldo vem primeiro.
    static let parallelReads = 6

    /// `force`: o dono pediu (puxar, tentar de novo, moeda nova) ou o dado mudou. Sem
    /// ele (a aba aparecendo), so le se a ultima leitura tiver mais de 1 minuto, e pula a
    /// rede vazia lida ha pouco.
    func refresh(_ wallet: WalletMeta?, session: AppSession, force: Bool = true) async {
        guard let wallet else { return }
        if !force, refreshedIDs.contains(wallet.id), let last = lastRead[wallet.id],
           Date().timeIntervalSince(last) < Self.automaticInterval {
            return
        }
        // Pedido no meio de uma leitura (moeda custom recem adicionada): roda de novo no
        // fim, com a lista nova, em vez de se perder.
        guard !loading else { pendingRefresh = true; return }
        loading = true
        balancesSettled = false
        startPriceWait()
        readGeneration &+= 1
        let generation = readGeneration
        // A leitura e da carteira, nao da tela que pediu: numa tarefa propria, que a
        // troca de aba nao cancela. Antes, sair da tela no meio cancelava os pedidos que
        // faltavam, e cada rede ainda sem resposta virava "nao foi possivel ler o saldo"
        // (relatado no iPhone com Litecoin, BNB Chain e Ethereum).
        let job = Task {
            // As logos achadas desde a ultima leitura ficam guardadas para a proxima abertura.
            await saveLogos(session: session)
            // Logo depois de trocar de ou para uma carteira silenciosa, o primeiro pedido espera o intervalo (`WalletSwitchGap`,
            // ate 1,5 s); a tela fica com o saldo guardado e o carregando de sempre. Parada no meio (`cancelRead`): nada sai.
            let cleared = await WalletSwitchGap.shared.clear(for: wallet, stillWanted: {
                self.walletID == wallet.id && generation == self.readGeneration
            })
            // Auditoria de 17/12/2026, L1: a leitura que saiu diz `ended` em toda saida, a parada no meio tambem, com a fila de
            // nonces la dentro; o intervalo da troca conta do fim dela.
            defer { if cleared { WalletSwitchGap.shared.ended(wallet.id) } }
            if cleared {
                await read(wallet, session: session, force: force)
                while pendingRefresh, walletID == wallet.id, !Task.isCancelled {
                    pendingRefresh = false
                    await read(wallet, session: session, force: true)
                }
            }
            // Parada por `cancelRead` (outra carteira escolhida): quem parou ja soltou o `loading`, e nada desta carteira sai mais.
            guard !Task.isCancelled, generation == readGeneration else { return }
            let wanted = pendingRefresh
            pendingRefresh = false
            loading = false
            await saveLogos(session: session)
            // A fila de nonces desta carteira: a transacao que confirmou com o app em segundo plano ou em outra tela deixa de
            // segurar a conta na volta, sem o dono abrir um envio (08/12/2026). So com ela ainda na tela: a consulta da fila sai
            // com os enderecos dela, e nunca junto com a carteira que passou a ser a da tela (auditoria de 17/12/2026, M2). A
            // tarefa fica em `readJob` ate aqui: trocar de carteira no meio da fila a cancela tambem.
            if session.phase == .unlocked, walletID == wallet.id, !Task.isCancelled { await NonceQueue.pruneAll(session, wallet: wallet.id) }
            guard !Task.isCancelled, generation == readGeneration else { return }
            readJob = nil
            // Auditoria de 17/12/2026, L1: a leitura pedida no meio desta, para a carteira que passou a ser a da tela, nao se perde.
            if let next = Self.followUp(pending: wanted, read: wallet.id, shown: walletID), session.phase == .unlocked,
               let shown = session.metadata.wallets.first(where: { $0.id == next }) {
                Task { await self.refresh(shown, session: session, force: false) }
            }
        }
        readJob = job
        await job.value
    }

    /// A leitura pedida enquanto outra corria (`pendingRefresh`) e de outra carteira, a que esta na tela agora: ela e lida
    /// logo depois. Antes o pedido se perdia, e o Enviar abria a carteira escolhida com o saldo guardado de outra hora.
    nonisolated static func followUp(pending: Bool, read: UUID, shown: UUID?) -> UUID? {
        guard pending, let shown, shown != read else { return nil }
        return shown
    }

    /// Para a leitura em curso na hora (auditoria de 17/12/2026, M2): outra carteira foi escolhida, e nada da anterior sai mais
    /// do aparelho junto com ela (as redes que faltam, as novas tentativas, o reconhecimento, a fila de nonces). O que ja
    /// tinha saido nao volta; o que a leitura parada achou nao e gravado.
    func cancelRead() {
        guard loading || readJob != nil else { return }
        // O cancelamento chega ao HTTP na hora; a leitura parada diz `ended` ao sair, e o `WalletSwitchGap` conta de la (L1).
        readJob?.cancel()
        readJob = nil
        readGeneration &+= 1
        loading = false
        pendingRefresh = false
        balancesSettled = false
    }

    /// A leitura da carteira em curso (`refresh`), que `cancelRead` para.
    private var readJob: Task<Void, Never>?
    private var readGeneration = 0
    private var pendingRefresh = false
    /// Os reconhecimentos guardados nos metadados, para montar as linhas.
    private var recognizedTokens: [String: TokenIdentity] = [:]

    /// O id do CoinGecko dos tokens ja reconhecidos pelo contrato exato: o preco deles vai num
    /// pedido so, pelo id, e nao um pedido por contrato (auditoria de privacidade, 22/10/2026).
    private var recognizedIDs: [String: String] {
        // So o reconhecimento que ainda vale para o contrato: o que venceu volta ao preco por contrato.
        let items = balances.values.flatMap { $0.unlisted ?? [] }
        var out = Dictionary(items.map(\.asset).compactMap { asset in
            recognizedTokens[asset.id].flatMap { TokenRecognitionRules.isValid($0, for: asset, now: .now) ? (asset.id, $0.coingeckoID) : nil }
        }, uniquingKeysWith: { kept, _ in kept })
        // Sem reconhecimento pela rede (o CoinGecko com aviso no token, limitado ou fora): o id que a lista embarcada confirma
        // pelo contrato (`CoinList.coinID`), sem perguntar nada na hora. O preco vai pelo id, no mesmo pedido dos outros, e um
        // token sem preco na fonte so fica de fora da resposta (relato do dono, 28/11/2026: BNB Frog carregando).
        if let catalog = EmbeddedCatalog.loaded {
            for item in items where out[item.asset.id] == nil && !item.isSuspicious {
                if let id = catalog.coinID(for: item.asset) { out[item.asset.id] = id }
            }
        }
        return out
    }

    /// A ultima leitura boa da rede nao tinha saldo nem token nenhum.
    nonisolated static func knownEmpty(_ balance: ChainBalance?) -> Bool {
        guard let balance else { return false }
        // Com um token nao lido (`carried`) a rede nao e "vazia conhecida": le de novo e avisa (pentest de 15/12/2026, D12).
        return balance.holdings.allSatisfy { $0.amount.isZero } && (balance.unlisted ?? []).isEmpty && (balance.carried ?? []).isEmpty
    }

    /// As redes com algum saldo nao lido agora: as que falharam de todo e as com um token da lista nao lido, mostrado com o
    /// ultimo saldo (`ChainBalance.carried`). O aviso da carteira diz qual (pentest de 15/12/2026, D12).
    var unreadChains: [Chain] {
        let partial = Chain.all.filter { chain in
            !(balances[chain.id]?.carried ?? []).isEmpty && !failedChains.contains { $0.id == chain.id }
        }
        return failedChains + partial.sorted { $0.name < $1.name }
    }

    /// A logo que veio junto com o token na lista do CoinGecko: na fila do resolvedor
    /// antes de a linha aparecer.
    private static func rememberLogos(_ balance: ChainBalance) async {
        for item in balance.unlisted ?? [] {
            if let logo = item.logo { await TokenLogoResolver.shared.remember(logo, for: item.asset.id) }
        }
    }

    /// Guarda as logos achadas dos tokens que a carteira tem, para a proxima abertura.
    private func saveLogos(session: AppSession) async {
        let shown = walletID
        let held = Set(balances.values.flatMap { ($0.unlisted ?? []).map(\.asset.id) + $0.holdings.map(\.asset.id) })
        let known = await TokenLogoResolver.shared.known().filter { held.contains($0.key) }
        guard let shown, walletID == shown, session.phase == .unlocked, session.metadata.wallets.contains(where: { $0.id == shown }) else { return }
        var merged = (session.metadata.tokenLogos ?? [:]).filter { held.contains($0.key) }
        merged.merge(known) { _, new in new }
        guard merged != (session.metadata.tokenLogos ?? [:]) else { return }
        session.metadata.tokenLogos = merged
        try? session.persist()
    }

    private func read(_ wallet: WalletMeta, session: AppSession, force: Bool) async {
        // Parada antes de comecar (`cancelRead`): nada sai.
        guard !Task.isCancelled else { return }
        let disabled = session.metadata.settings.disabledChainIDs
        let now = Date()
        let known = balances
        let targets: [(Chain, [String])] = wallet.accounts.compactMap { account -> (Chain, [String])? in
            guard let chain = Chain.find(account.chainID), !disabled.contains(chain.id) else { return nil }
            // Rede vazia lida ha pouco fica com o zero guardado ate a proxima leitura.
            if !force, Self.knownEmpty(known[chain.id]), let read = known[chain.id]?.fetchedAt,
               now.timeIntervalSince(read) < Self.emptyChainInterval {
                return nil
            }
            return (chain, Self.addresses(for: account, chain: chain, usage: wallet.utxoUsage[chain.id]))
        }
        // As redes com saldo primeiro: sao elas que fazem o total.
        .sorted { (known[$0.0.id]?.holdings.isEmpty == false ? 1 : 0) > (known[$1.0.id]?.holdings.isEmpty == false ? 1 : 0) }
        defer { if !Task.isCancelled { lastRead[wallet.id] = .now } }
        balancesSettled = false

        var fresh: [String: ChainBalance] = [:]
        var failed: [Chain] = []
        let custom = session.metadata.customTokens
        sessionCustomIDs = custom.map(\.id)
        sessionTradedIDs = Array(session.metadata.tradedIDs(for: wallet.id))
        // As cotacoes saem junto com os saldos, nao depois deles.
        let ids = Set(Chain.all.map(\.coingeckoID) + TokenRegistry.tokens.compactMap(\.coingeckoID))
        let base = session.metadata.settings.currency
        async let quoted = try? MarketService.shared.datedQuotes(ids: Array(ids), currency: base)
        let market = referenceMarket
        let referencePrices = Task { await Self.bitcoinPrices(excluding: base, market: market) }
        // A cotacao do bitcoin nas outras moedas entra assim que chega, sem esperar os
        // saldos de todas as redes: tocar no preco para ver em dolar responde na hora,
        // mesmo com uma rede lenta ou repetindo a leitura.
        Task {
            let others = await referencePrices.value
            guard !others.isEmpty,
                  let own = try? await market.quotes(ids: ["bitcoin"], currency: base)["bitcoin"]?.price
            else { return }
            bitcoinPrices.merge(others) { $1 }
            bitcoinPrices[base] = own
        }
        await withTaskGroup(of: (Chain, ChainBalance?).self) { group in
            var queue = targets[...]
            func next() {
                guard !Task.isCancelled, let (chain, addresses) = queue.popFirst() else { return }
                group.addTask {
                    let balance = try? await BalanceService.shared.balance(chain: chain, addresses: addresses, custom: custom)
                    return (chain, balance)
                }
            }
            for _ in 0..<Self.parallelReads { next() }
            // Cada rede aparece quando chega: a rede lenta (muitos tokens para ler) nao
            // segura as outras.
            for await (chain, balance) in group {
                next()
                // O token da lista que nao foi lido agora fica com o ultimo saldo, so na tela (pentest de 15/12/2026, D12).
                if let balance = balance?.carryingUnread(from: fresh[chain.id] ?? known[chain.id]) {
                    await Self.rememberLogos(balance)
                    fresh[chain.id] = balance
                    if walletID == wallet.id {
                        balances[chain.id] = balance
                        recompute(wallet)
                    }
                } else {
                    failed.append(chain)
                }
            }
        }
        // Mais duas tentativas para quem falhou, 2 s e 6 s depois: provedor gratis corta
        // rajada (a Atividade varre dezenas de enderecos UTXO ao mesmo tempo), e uma
        // recusa de passagem virava "Nao foi possivel ler o saldo" (relatado no iPhone com
        // a Litecoin). So o que falhar tres vezes vai para o aviso.
        for delay in [2, 6] where !failed.isEmpty {
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            let retry = targets.filter { target in failed.contains { $0.id == target.0.id } }
            failed = []
            await withTaskGroup(of: (Chain, ChainBalance?).self) { group in
                var queue = retry[...]
                func next() {
                    guard !Task.isCancelled, let (chain, addresses) = queue.popFirst() else { return }
                    group.addTask {
                        let balance = try? await BalanceService.shared.balance(chain: chain, addresses: addresses, custom: custom)
                        return (chain, balance)
                    }
                }
                for _ in 0..<Self.parallelReads { next() }
                for await (chain, balance) in group {
                    next()
                    if let balance = balance?.carryingUnread(from: fresh[chain.id] ?? known[chain.id]) {
                        await Self.rememberLogos(balance)
                        fresh[chain.id] = balance
                        if walletID == wallet.id {
                            balances[chain.id] = balance
                            recompute(wallet)
                        }
                    } else {
                        failed.append(chain)
                    }
                }
            }
        }
        // Parada no meio (`cancelRead`): nada do que faltou sai, e nada desta leitura muda a tela da outra carteira.
        guard !Task.isCancelled else { return }
        // Os saldos desta leitura terminaram, as tres tentativas incluidas: daqui para baixo so precos e reconhecimento.
        if walletID == wallet.id { balancesSettled = true }

        var newQuotes = await quoted
        #if DEBUG
        if debugPriceSourceSilent { newQuotes = nil }
        #endif
        var prices = await referencePrices.value
        if let btc = newQuotes?["bitcoin"]?.quote.price { prices[base] = btc }
        // Junta com o que ja havia: uma moeda que falhou agora (o CoinGecko limita) nao tira a
        // unidade dela do seletor, nem a conversao na troca de moeda.
        bitcoinPrices.merge(prices) { $1 }

        offline = fresh.isEmpty && newQuotes == nil && !targets.isEmpty
        if !fresh.isEmpty { refreshedIDs.insert(wallet.id) }
        guard walletID == wallet.id else { return }
        balancesReadNothing = fresh.isEmpty && !targets.isEmpty
        for (id, balance) in fresh { balances[id] = balance }
        // A moeda mudou durante a leitura (Dolar e de volta para Real): os precos daqui sao
        // da moeda antiga e nao entram, senao o dolar aparecia com R$. A leitura que a troca
        // comecou traz os da moeda nova.
        if let newQuotes, !newQuotes.isEmpty, stillIn(base, session) { quotes = merged(newQuotes) }
        // O resultado desta leitura de precos, como no `refreshQuotes`. Antes so o `refreshQuotes` escrevia `quotesFailed`: uma
        // falha dele (a da abertura, depois da lista embarcada, ou a da troca de moeda) ficava ate o proximo, e a leitura
        // completa que respondia nao a tirava (a linha sem preco dizia "nao carregou") (16/12/2026).
        if stillIn(base, session) { quotesFailed = newQuotes == nil }
        // Rede cuja ultima leitura boa nao tinha nada (o Litecoin de quem nunca teve
        // Litecoin): a falha de agora nao muda o que a tela mostra, e o aviso so
        // assustaria. Fica o zero guardado ate a proxima leitura responder.
        failedChains = failed.filter { !Self.knownEmpty(balances[$0.id]) }.sorted { $0.name < $1.name }
        if !fresh.isEmpty { lastUpdated = .now }
        recompute(wallet)
        // Preco por contrato: moedas custom e outros tokens sem suspeita. Nunca pelo
        // simbolo; o que nao tiver preco fica fora do total. Vem depois do saldo, que ja
        // esta na tela.
        let priced = Self.contractPriced(balances)
        if !priced.isEmpty {
            let found = await MarketService.shared.datedTokenQuotes(priced, currency: base, knownIDs: recognizedIDs)
            guard walletID == wallet.id else { return }
            if stillIn(base, session) { tokenQuotes = mergedTokens(found) }
            recompute(wallet)
        }
        guard !Task.isCancelled else { return }
        await recognize(wallet, session: session)
        guard !Task.isCancelled else { return }
        await rebuildColdTraded(wallet, session: session)

        // A leitura terminou depois das esperas: so grava no cache se a carteira ainda e a da tela e ainda existe. Trocar de
        // carteira no meio gravava os saldos da outra no cache desta, e remover a carteira com a leitura em voo trazia o
        // rastro dela de volta (decima terceira passada da auditoria de 03/11/2026).
        // Parada no meio (re-auditoria de 17/12/2026): nada desta leitura e gravado, mesmo de volta a esta carteira antes de
        // ela sair (a leitura nova grava a dela). O cache, as cotacoes e a poda vao juntos, sem espera no meio, ou nada vai.
        guard !Task.isCancelled, walletID == wallet.id, session.phase == .unlocked,
              session.metadata.wallets.contains(where: { $0.id == wallet.id }) else { return }
        session.metadata.balanceCache[wallet.id] = balances
        if stillIn(base, session) { storeQuoteCache(session) }
        session.metadata.cachedAt = lastUpdated
        prune(session)
        try? session.persist()
    }

    /// A fria: os trocados dela vivem so na memoria e somem ao reabrir (`AppSession.rebuildColdTraded`). A cada leitura, os
    /// tokens com saldo que a carteira ja conhece como trocados; uma vez por sessao da fria, as ordens abertas dela na CoW e
    /// na 1inch (a mesma leitura da tela de ordens, sem gravar). Nada vai para o disco.
    private func rebuildColdTraded(_ wallet: WalletMeta, session: AppSession) async {
        guard wallet.isCold else { return }
        var orderAssets: [Asset] = []
        if coldOrdersRead.insert(wallet.id).inserted {
            let chains = Chain.all.filter { TradeEngines.engine(for: $0)?.supportsLimitOrders == true && wallet.account($0) != nil }
            let orders = await OpenOrdersBook.shared.read(wallet: wallet, chains: chains, session: session)
            orderAssets = orders.flatMap { [$0.sell, $0.buy].compactMap { $0 } }
        }
        guard walletID == wallet.id else { return }
        let held = balances.values.flatMap { ($0.unlisted ?? []).filter { !$0.isSuspicious }.map(\.asset) }
        if session.rebuildColdTraded(wallet: wallet.id, orderAssets: orderAssets, heldUnlisted: held) {
            sessionTradedIDs = Array(session.metadata.tradedIDs(for: wallet.id))
            recompute(wallet)
        }
    }

    /// As frias desta abertura do app cujas ordens ja foram lidas para refazer os trocados.
    @ObservationIgnored private var coldOrdersRead: Set<UUID> = []

    /// No cache de cotacoes, o preco por contrato vai com este prefixo antes do
    /// `Asset.id`, para nunca se confundir com um id do CoinGecko.
    static let contractQuotePrefix = "contrato:"

    /// Os ativos cujo preco se busca por contrato: as moedas custom com saldo e os outros
    /// tokens sem suspeita. Suspeito nunca: preco de golpe nao entra na tela.
    /// A ordem conta: o CoinGecko sem chave responde poucos contratos por vez, e as
    /// moedas custom e as stablecoins oficiais fora da lista vem primeiro.
    static func contractPriced(_ balances: [String: ChainBalance]) -> [Asset] {
        var custom: [Asset] = []
        var official: [Asset] = []
        var others: [Asset] = []
        for chain in Chain.all {
            guard let balance = balances[chain.id] else { continue }
            custom += balance.holdings.filter { $0.asset.isCustom && !$0.amount.isZero }.map(\.asset)
            for holding in balance.unlisted ?? [] where holding.canBePriced {
                if TokenSafety.officialOutsideList.contains(holding.asset.id) { official.append(holding.asset) } else { others.append(holding.asset) }
            }
        }
        return custom + official + others
    }

    /// A moeda do app ainda e a da leitura que terminou agora?
    private func stillIn(_ currency: String, _ session: AppSession) -> Bool {
        session.metadata.settings.currency == currency
    }

    /// O preco de um ativo: pelo id do CoinGecko na lista; por contrato fora dela.
    func price(of asset: Asset) -> Double? {
        let key = asset.coingeckoID ?? Self.contractQuotePrefix + asset.id
        // O convertido vencido nao vale, mesmo com as fontes fora (o `merged` so roda quando uma resposta chega).
        if converted[key] != nil, !held(key, Date()) { return nil }
        if let id = asset.coingeckoID { return quotes[id]?.price }
        return tokenQuotes[asset.id]?.price
    }

    /// O preco que veio da fonte, na moeda de agora: o que decide se a voz e pedida. O convertido na troca de moeda, uma
    /// estimativa pela razao do bitcoin, nao decide (revisao de seguranca de 05/11/2026): sem preco, a voz e pedida. E a
    /// ultima conhecida mais velha que `LastKnownQuotes.staleAfter` tambem nao (pentest de 15/12/2026, D6): `firmQuote`.
    func firmPrice(of asset: Asset) -> Double? {
        firmQuote(asset)?.price
    }

    /// A cotacao que pode DECIDIR algo, ou nil (pentest de 15/12/2026, D6): so a resposta de verdade de uma fonte, na moeda
    /// de agora, com no maximo `maxAge` (ate `LastKnownQuotes.staleAfter`). O convertido na troca de moeda, o cache da
    /// abertura mais velho que isso e a ultima conhecida que a resposta de agora nao trouxe ficam de fora: para quem decide,
    /// "sem preco", que ja pede o aceite ou desliga a conferencia dizendo isso. A tela continua com a ultima conhecida e a
    /// marca de desatualizada. Pelo id do CoinGecko na lista; por contrato fora dela, como `price(of:)`.
    func firmQuote(_ asset: Asset, maxAge: TimeInterval = LastKnownQuotes.staleAfter, now: Date = Date()) -> Quote? {
        firmQuote(key: asset.coingeckoID ?? Self.contractQuotePrefix + asset.id, maxAge: maxAge, now: now)
    }

    /// O mesmo, so pelo id do CoinGecko (quem le `quotes[id]` direto).
    func firmQuote(coingeckoID: String, maxAge: TimeInterval = LastKnownQuotes.staleAfter, now: Date = Date()) -> Quote? {
        firmQuote(key: coingeckoID, maxAge: maxAge, now: now)
    }

    private func firmQuote(key: String, maxAge: TimeInterval, now: Date) -> Quote? {
        guard converted[key] == nil else { return nil }
        return lastKnown.firm(key, now: now, maxAge: maxAge)?.quote
    }

    /// A cotacao que a linha da carteira mostra para este ativo e desde quando ela esta desatualizada (nil: recente), a
    /// mesma regra da linha (`shownQuote`): o detalhe de um token le daqui, e nao do mapa (pentest de 15/12/2026, D11).
    func displayedQuote(_ asset: Asset, now: Date = Date()) -> (quote: Quote, staleSince: Date?)? {
        let key = asset.coingeckoID ?? Self.contractQuotePrefix + asset.id
        let current: Quote?
        if let id = asset.coingeckoID { current = quotes[id] } else { current = tokenQuotes[asset.id] }
        guard let shown = shownQuote(key, current: current, now: now) else { return nil }
        return (shown.quote, showsStalePrices ? shown.staleSince : nil)
    }

    /// O preco do bitcoin nas moedas que nao sao a do app, para as outras unidades do
    /// total. Falha de uma moeda so tira essa unidade da tela.
    nonisolated private static func bitcoinPrices(excluding base: String, market: MarketService) async -> [String: Double] {
        var out: [String: Double] = [:]
        for currency in Self.referenceCurrencies where currency != base {
            if let price = try? await market.quotes(ids: ["bitcoin"], currency: currency)["bitcoin"]?.price {
                out[currency] = price
            }
        }
        return out
    }

    nonisolated static let referenceCurrencies = ["brl", "usd", "eur"]

    /// De onde vem a cotacao do bitcoin nas moedas: o Mercado de sempre, ou o que o teste passou. So em depuracao,
    /// `-rede-gravada` le as respostas gravadas dos testes de interface (o `recordedMarket` do modo demo), como a lista do
    /// Mercado.
    private var referenceMarket: MarketService {
        if let referenceSource { return referenceSource }
        #if DEBUG
        if let recorded = DebugDemo.recordedMarket { return recorded }
        #endif
        return .shared
    }

    /// O Mercado da cotacao do bitcoin passado pelo teste; nil no app.
    private let referenceSource: MarketService?

    init(referenceMarket: MarketService? = nil) {
        referenceSource = referenceMarket
    }

    /// A cotacao do bitcoin na moeda do app e nas outras ja esta aqui: a troca de moeda no preco tem com que converter.
    static func hasReferencePrices(_ prices: [String: Double], base: String) -> Bool {
        (Set(referenceCurrencies).union([base])).allSatisfy { (prices[$0] ?? 0) > 0 }
    }

    /// A busca da cotacao do bitcoin em andamento: a pagina da moeda e o toque no preco esperam a mesma, sem pedir de novo.
    private var referenceFetch: Task<Void, Never>?

    /// A cotacao do bitcoin que falta, pedida de novo fora da leitura da carteira: sem ela, tocar no preco nao troca de
    /// moeda, e a leitura so volta a pedir na proxima atualizacao da Carteira. Com ela completa, volta na hora; com uma
    /// busca em andamento, espera essa. Mesmo caminho e mesma regra da leitura: so entra com a moeda do app e alguma outra.
    func ensureReferencePrices(base: String) async {
        guard !Self.hasReferencePrices(bitcoinPrices, base: base) else { return }
        if let referenceFetch {
            await referenceFetch.value
            return
        }
        let market = referenceMarket
        let fetch = Task {
            let others = await Self.bitcoinPrices(excluding: base, market: market)
            guard !others.isEmpty,
                  let own = try? await market.quotes(ids: ["bitcoin"], currency: base)["bitcoin"]?.price
            else { return }
            bitcoinPrices.merge(others) { $1 }
            bitcoinPrices[base] = own
        }
        referenceFetch = fetch
        await fetch.value
        if referenceFetch == fetch { referenceFetch = nil }
    }

    /// Um valor na moeda do app levado para outra unidade, pela cotacao do bitcoin.
    func convert(_ value: Double, to unit: Fmt.DisplayUnit, base: Fmt.Currency) -> Double? {
        guard let btcInBase = bitcoinPrices[base.coingeckoID], btcInBase > 0 else {
            return unit == Fmt.DisplayUnit(base) ? value : nil
        }
        switch unit {
        case .btc: return value / btcInBase
        default:
            guard let btcInUnit = bitcoinPrices[unit.rawValue] else { return nil }
            return value * btcInUnit / btcInBase
        }
    }

    /// Enderecos a consultar: um por rede, e nas UTXO os de recebimento e troco ja
    /// usados mais o proximo, derivados da xpub (a seed nao e tocada).
    static func addresses(for account: DerivedAccount, chain: Chain, usage: UTXOUsage?) -> [String] {
        guard chain.family == .utxo, let xpub = account.accountXPub else { return [account.address] }
        let usage = usage ?? UTXOUsage()
        var out: [String] = []
        for (branch, used) in [(UInt32(0), usage.receiveUsed), (UInt32(1), usage.changeUsed)] {
            for index in 0...UInt32(max(0, used)) {
                if let key = try? xpub.derive([branch, index]), let address = try? Address.from(publicKey: key.publicKey, chain: chain) {
                    out.append(address)
                }
            }
        }
        return out.isEmpty ? [account.address] : out
    }

    private func recompute(_ wallet: WalletMeta) {
        #if DEBUG
        debugApplyDemo()
        #endif
        purgeExpiredConverted()
        let now = Date()
        let composed = Self.compose(
            balances: balances, customIDs: Set(sessionCustomIDs), traded: Set(sessionTradedIDs), hidden: wallet.hiddenAssetIDs,
            recognized: recognizedTokens, catalog: EmbeddedCatalog.loaded, now: now
        ) { asset in self.rowQuote(for: asset, now: now) }
        allRows = composed.allRows
        rows = composed.rows
        allOthers = composed.allOthers
        others = composed.others
        suspicious = composed.suspicious
        total = composed.total
        outsideValue = composed.outsideValue
        outsideCount = composed.outsideCount
        change24hFiat = composed.change24hFiat
        unknownTokens = composed.unknownTokens
    }

    /// A cotacao que a linha de um ativo mostra (`shownQuote`): a chave do cache dele e o preco de agora nos mapas. Tambem a
    /// da soma de todas as carteiras (`WalletsAggregate`), que monta as outras carteiras com os precos desta tela.
    func rowQuote(for asset: Asset, now: Date = Date()) -> (quote: Quote, staleSince: Date?)? {
        let key = asset.coingeckoID ?? Self.contractQuotePrefix + asset.id
        return shownQuote(key, current: asset.coingeckoID.map { quotes[$0] } ?? tokenQuotes[asset.id], now: now)
    }

    /// O que a Carteira mostra de uma carteira, montado so dos saldos e dos precos (sem estado): as linhas de Ativos, os
    /// outros tokens, os suspeitos, o total e a variacao de 24 h. O `recompute` mostra o resultado; a soma de todas as
    /// carteiras (`WalletsAggregate`) roda a mesma conta em cada carteira, e o subtotal de cada uma e o da Carteira dela.
    struct Composition {
        var allRows: [PortfolioRow] = []
        var rows: [PortfolioRow] = []
        var allOthers: [OtherToken] = []
        var others: [OtherToken] = []
        var suspicious: [OtherToken] = []
        var total: Double = 0
        var change24hFiat: Double = 0
        var outsideValue: Double = 0
        var outsideCount = 0
        var unknownTokens = 0
    }

    /// `quote`: a cotacao mostrada de um ativo, pela chave do cache (`rowQuote`). `catalog`: a lista embarcada, se ja
    /// foi lida (confirma a logo de um token reconhecido).
    nonisolated static func compose(
        balances: [String: ChainBalance], customIDs custom: Set<String>, traded: Set<String>, hidden: Set<String>,
        recognized recognizedTokens: [String: TokenIdentity], catalog: CoinList?, now: Date,
        quote: (Asset) -> (quote: Quote, staleSince: Date?)?
    ) -> Composition {
        var out = Composition()
        var grouped: [String: [Holding]] = [:]
        var order: [String] = []
        var unknown = 0
        var unlisted: [UnlistedHolding] = []
        // Moeda custom removida pelo dono sai da tela na hora, mesmo com o cache antigo (`custom`: as salvas agora).
        var notReadNow = Set<String>()
        var notReadSince: [String: Date] = [:]
        for chain in Chain.all {
            guard let balance = balances[chain.id] else { continue }
            // L1: o levado sem leitura de verdade ha mais de 6 horas sai do total, com a hora da ultima leitura.
            for id in balance.carriedOutsideTotal(now: now) { notReadSince[id] = balance.carriedReadTime(id) }
            if let list = balance.unlisted { unlisted += list } else { unknown += balance.unknownTokenCount }
            // O token da lista nao lido agora entra na linha com o ultimo saldo, apagado (pentest de 15/12/2026, D12). So a
            // tela: enviar, a troca e a ponte leem `balance.holdings`, onde ele nao esta.
            notReadNow.formUnion((balance.carried ?? []).map(\.asset.id))
            for holding in balance.holdings + (balance.carried ?? []) where !holding.amount.isZero {
                if holding.asset.isCustom, !custom.contains(holding.asset.id) { continue }
                // A moeda custom nunca se junta a um ativo da lista pelo simbolo: a chave
                // dela e o proprio id (rede e contrato).
                let key = holding.asset.coingeckoID ?? holding.asset.id
                if grouped[key] == nil { order.append(key) }
                grouped[key, default: []].append(holding)
            }
        }
        // A cotacao de cada linha: a resposta de agora ou, sem ela, a ultima conhecida com a hora (`shownQuote`, 15/12/2026).
        let curatedRows = order.compactMap { key -> PortfolioRow? in
            guard let holdings = grouped[key], let first = holdings.first?.asset else { return nil }
            let shown = quote(first)
            return PortfolioRow(
                id: key, symbol: first.symbol, name: first.name, coingeckoID: first.coingeckoID,
                isStablecoin: first.isStablecoin, positions: holdings, price: shown?.quote.price, change24h: shown?.quote.change24h,
                staleSince: shown?.staleSince,
                uncounted: Set(holdings.map(\.asset.id).filter { notReadSince[$0] != nil }),
                notReadNow: notReadNow.intersection(holdings.map(\.asset.id)),
                notReadSince: notReadSince.filter { id, _ in holdings.contains { $0.asset.id == id } }
            )
        }

        let tokens = unlisted.map { holding in
            let shown = holding.canBePriced ? quote(holding.asset) : nil
            return OtherToken(holding: holding, price: shown?.quote.price, change24h: shown?.quote.change24h,
                              countsInTotal: WalletTotal.counts(holding.asset, traded: traded), staleSince: shown?.staleSince)
        }
        // Reconhecidos pelo CoinGecko pelo contrato exato viram linha de Ativos, juntos so
        // entre si (chave "rec:" e o id), nunca com uma linha da lista conferida. Suspeito
        // continua suspeito, reconhecido ou nao.
        var recognizedGroups: [String: (identity: TokenIdentity, tokens: [OtherToken])] = [:]
        var recognizedOrder: [String] = []
        var plain: [OtherToken] = []
        for token in tokens where !token.isSuspicious && !custom.contains(token.id) {
            if let identity = recognizedTokens[token.id], TokenRecognitionRules.isValid(identity, for: token.asset, now: identity.checkedAt) {
                let key = "rec:" + identity.coingeckoID
                if recognizedGroups[key] == nil {
                    recognizedOrder.append(key)
                    recognizedGroups[key] = (identity, [])
                }
                recognizedGroups[key]?.tokens.append(token)
            } else {
                plain.append(token)
            }
        }
        let recognizedRows = recognizedOrder.compactMap { key -> PortfolioRow? in
            guard let group = recognizedGroups[key] else { return nil }
            let priced = group.tokens.first { $0.price != nil }
            return PortfolioRow(
                id: key, symbol: group.identity.symbol, name: group.identity.name, coingeckoID: nil, isStablecoin: false,
                positions: group.tokens.map { Holding(asset: $0.asset, amount: $0.holding.amount) },
                price: priced?.price, change24h: priced?.change24h, staleSince: priced?.staleSince, recognized: group.identity,
                recognizedLogoConfirmed: catalog.map { list in
                    !group.tokens.isEmpty && group.tokens.allSatisfy { list.confirms(id: group.identity.coingeckoID, asset: $0.asset) }
                } ?? false,
                // Reconhecido pelo contrato continua sendo um token que chegou: so entra no total o que o dono ja trocou.
                uncounted: Set(group.tokens.filter { !$0.countsInTotal }.map(\.id))
            )
        }
        out.allRows = (curatedRows + recognizedRows).sorted { ($0.fiatValue ?? 0) > ($1.fiatValue ?? 0) }
        let rows = out.allRows.filter { !hidden.contains($0.id) }
        out.rows = rows

        out.allOthers = plain
            .sorted { (($0.fiatValue ?? 0), $1.asset.symbol.lowercased()) > (($1.fiatValue ?? 0), $0.asset.symbol.lowercased()) }
        // Escondido em Gerenciar ativos: some da Carteira e do total, como os da lista.
        let others = out.allOthers.filter { !hidden.contains($0.id) }
        out.others = others
        out.suspicious = tokens.filter(\.isSuspicious)

        // O total so soma o que tem preco e o dono pos na carteira: a lista conferida, as moedas custom e os tokens que ele ja
        // trocou pelo app. O token que so chegou tem preco de uma fonte so (pode ser isca) e fica fora da soma e da variacao,
        // com o valor na linha como estimativa (pentest final, C1).
        let priced = rows.compactMap(\.countedValue) + others.compactMap(\.countedValue)
        out.total = priced.reduce(0, +)
        // O que tem valor e ficou de fora: a Carteira diz quanto e em quantos tokens, sob o total (08/12/2026).
        let outside = others.filter { !$0.countsInTotal && ($0.fiatValue ?? 0) > 0 }
        out.outsideValue = rows.reduce(0) { $0 + $1.uncountedValue } + outside.reduce(0) { $0 + ($1.fiatValue ?? 0) }
        out.outsideCount = rows.reduce(0) { $0 + ($1.uncountedValue > 0 ? $1.uncountedPositions : 0) } + outside.count
        // A variacao de 24 h do total e a soma das que as linhas mostram, a do ultimo preco conhecido inclusive (decisao do dono,
        // 16/12/2026): antes ela ficava de fora, e com a fonte toda sem resposta o total dizia "R$ 0,00 (0,00%)" sob linhas com
        // variacao.
        let moves = rows.map { ($0.countedValue, $0.change24h) } + others.map { ($0.countedValue, $0.change24h) }
        out.change24hFiat = moves.reduce(0) { sum, item in
            guard let value = item.0, let change = item.1 else { return sum }
            return sum + value - value / (1 + change / 100)
        }
        out.unknownTokens = unknown
        return out
    }

    /// O valor estimado dos tokens que ficaram fora do total, e quantos sao (so os que estao a mostra na Carteira).
    private(set) var outsideValue: Double = 0
    private(set) var outsideCount = 0

    /// O ativo entra no total da carteira (`WalletTotal`): o detalhe do token diz quando o valor e so estimativa.
    func countsInTotal(_ asset: Asset) -> Bool { WalletTotal.counts(asset, traded: Set(sessionTradedIDs)) }

    /// As moedas custom salvas agora (ids), lidas a cada recalculo.
    private var sessionCustomIDs: [String] = []
    /// Os tokens fora da lista que ESTA carteira ja usou numa troca ou ordem (`Metadata.tradedIDs`, por carteira desde
    /// 08/12/2026), lidos junto com as moedas custom.
    private var sessionTradedIDs: [String] = []

    /// Chamado quando o dono adiciona ou remove uma moeda custom.
    /// Pergunta ao CoinGecko pelos tokens fora da lista, sem suspeita, que ainda nao tem
    /// resposta de menos de 7 dias: no maximo 8 por leitura, um a cada 1,5 s (a cota sem
    /// chave e a mesma do Mercado). "Nao listado" tira o reconhecimento na hora; sem
    /// resposta, fica o que havia, e nada e promovido.
    private func recognize(_ wallet: WalletMeta, session: AppSession) async {
        let now = Date.now
        var known = session.metadata.recognizedTokens ?? [:]
        var misses = session.metadata.unrecognizedChecks ?? [:]
        let custom = Set(session.metadata.customTokens.map(\.id))
        let assets = Chain.all.compactMap { balances[$0.id]?.unlisted }.flatMap { $0 }
            .filter { !$0.isSuspicious && !custom.contains($0.asset.id) }.map(\.asset)
        let pending = assets.filter { asset in
            if let identity = known[asset.id] { return !TokenRecognitionRules.isValid(identity, for: asset, now: now) }
            if let checked = misses[asset.id] { return now.timeIntervalSince(checked) >= TokenRecognitionRules.lifetime }
            return true
        }
        guard !pending.isEmpty else { return }
        var changed = false
        var checked: Set<String> = []
        for (index, asset) in pending.prefix(8).enumerated() {
            if index > 0 { try? await Task.sleep(for: .milliseconds(1500)) }
            do {
                if let identity = try await MarketService.shared.tokenIdentity(asset, now: now) {
                    known[asset.id] = identity
                    misses[asset.id] = nil
                } else {
                    known[asset.id] = nil
                    misses[asset.id] = now
                }
                checked.insert(asset.id)
                changed = true
            } catch {
                continue
            }
        }
        guard changed, stillShown(wallet, session) else { return }
        // So o que esta rodada conferiu, por cima do que esta no disco: a foto do comeco desfazia a poda feita no meio
        // (revisao da decima terceira passada).
        var storedKnown = session.metadata.recognizedTokens ?? [:]
        var storedMisses = session.metadata.unrecognizedChecks ?? [:]
        for id in checked {
            storedKnown[id] = known[id]
            storedMisses[id] = misses[id]
        }
        session.metadata.recognizedTokens = storedKnown
        session.metadata.unrecognizedChecks = storedMisses
        try? session.persist()
        recognizedTokens = storedKnown
        recompute(wallet)
    }

    /// Le uma rede so, agora, fora da leitura geral: a moeda custom recem adicionada
    /// aparece em segundos, sem esperar terminar a leitura de todas as redes que estiver
    /// em andamento (com as novas tentativas, passava de um minuto). Tarefa propria, que
    /// sair da tela nao cancela.
    func refreshChain(_ chain: Chain, wallet: WalletMeta?, session: AppSession) async {
        guard let wallet, let account = wallet.account(chain), !session.metadata.settings.disabledChainIDs.contains(chain.id) else { return }
        let addresses = Self.addresses(for: account, chain: chain, usage: wallet.utxoUsage[chain.id])
        let custom = session.metadata.customTokens
        let currency = session.metadata.settings.currency
        let job = Task {
            guard let read = try? await BalanceService.shared.balance(chain: chain, addresses: addresses, custom: custom),
                  walletID == wallet.id else { return }
            let balance = read.carryingUnread(from: balances[chain.id])
            balances[chain.id] = balance
            failedChains.removeAll { $0.id == chain.id }
            recompute(wallet)
            let priced = Self.contractPriced([chain.id: balance])
            guard !priced.isEmpty else { return }
            let found = await MarketService.shared.datedTokenQuotes(priced, currency: currency, knownIDs: recognizedIDs)
            guard walletID == wallet.id, stillIn(currency, session) else { return }
            tokenQuotes.merge(found.mapValues(\.quote)) { $1 }
            lastKnown.record(Dictionary(uniqueKeysWithValues: found.map { (Self.contractQuotePrefix + $0.key, $0.value) }))
            // O preco que chegou substitui o convertido: o fim do prazo dele nao tira o de verdade.
            for id in found.keys { converted[Self.contractQuotePrefix + id] = nil }
            recompute(wallet)
        }
        await job.value
    }

    func customChanged(_ wallet: WalletMeta?, session: AppSession) {
        sessionCustomIDs = session.metadata.customTokens.map(\.id)
        if let wallet {
            sessionTradedIDs = Array(session.metadata.tradedIDs(for: wallet.id))
            recompute(wallet)
        }
    }

    var change24hPercent: Double {
        let before = total - change24hFiat
        return before > 0 ? change24hFiat / before * 100 : 0
    }

    #if DEBUG
    /// `-tela ponte` com `-saldo-ponte` (so o modo demo de depuracao): um saldo de exemplo na
    /// rede de origem da ponte, para a gravacao do site mostrar o fluxo com saldo. A carteira
    /// publica de teste nao tem USDC nem ETH nas redes da ponte.
    var debugHoldings: [String: [Holding]] = [:]
    /// `-tela carteira-desatualizada` (15/12/2026), so a demonstracao de depuracao e so na tela: saldos de exemplo lidos
    /// (`debugShown`) e levados sem leitura de agora (`debugCarried`) por rede, e a idade forcada da ultima cotacao conhecida
    /// de algumas chaves (`debugQuoteAges`). Aplicados a cada recalculo, por cima do que a rede trouxe.
    var debugShown: [String: [Holding]] = [:]
    var debugCarried: [String: [Holding]] = [:]
    var debugQuoteAges: [String: TimeInterval] = [:]
    /// `-tela carteira-desatualizada -estado precos-sem-fonte` (16/12/2026): a leitura de precos sem resposta de nenhuma fonte
    /// e toda cotacao conhecida com 2 horas (sem aviso nem marca desde 16/12/2026). So a demonstracao de depuracao.
    var debugPriceSourceSilent = false

    private func debugApplyDemo() {
        let now = Date()
        if debugPriceSourceSilent {
            for key in lastKnown.entries.keys where debugQuoteAges[key] == nil { debugQuoteAges[key] = 2 * 3_600 }
        }
        for (key, age) in debugQuoteAges {
            guard let quote = lastKnown.entries[key]?.quote ?? quotes[key] else { continue }
            lastKnown.keep { $0 != key }
            lastKnown.record([key: DatedQuote(quote: quote, fetchedAt: now.addingTimeInterval(-age))], now: now)
            if quotes[key] == nil { quotes[key] = quote }
        }
        for chainID in Set(debugShown.keys).union(debugCarried.keys) {
            let shown = debugShown[chainID] ?? [], carried = debugCarried[chainID] ?? []
            let real = balances[chainID]
            let ids = Set((shown + carried).map(\.asset.id))
            let rest = (real?.holdings ?? []).filter { !ids.contains($0.asset.id) }
            balances[chainID] = ChainBalance(chainID: chainID, holdings: rest + shown, accountExists: true,
                                             unknownTokenCount: real?.unknownTokenCount ?? 0, fetchedAt: real?.fetchedAt ?? now,
                                             unlisted: real?.unlisted, reservedNative: real?.reservedNative, carried: carried,
                                             carriedReadAt: Dictionary(uniqueKeysWithValues: carried.map { ($0.asset.id, now.addingTimeInterval(-1_800)) }))
        }
    }
    #endif

    func balance(_ chain: Chain) -> ChainBalance? {
        #if DEBUG
        if let extra = debugHoldings[chain.id] {
            let real = balances[chain.id]
            let rest = (real?.holdings ?? []).filter { held in !extra.contains { $0.asset.id == held.asset.id } }
            return ChainBalance(chainID: chain.id, holdings: rest + extra, accountExists: true, unknownTokenCount: real?.unknownTokenCount ?? 0,
                                fetchedAt: real?.fetchedAt ?? Date(), unlisted: real?.unlisted, reservedNative: real?.reservedNative,
                                carried: real?.carried, carriedReadAt: real?.carriedReadAt)
        }
        #endif
        return balances[chain.id]
    }

    /// O que da para mover de um ativo: o saldo menos a reserva que a rede prende (XRP
    /// Ledger, Stellar). A reserva continua no saldo, mas nao e "disponivel".
    func available(_ holding: Holding) -> BigUInt {
        guard let chain = holding.asset.chain, let balance = balance(chain) else { return holding.amount }
        return balance.available(holding)
    }
}
