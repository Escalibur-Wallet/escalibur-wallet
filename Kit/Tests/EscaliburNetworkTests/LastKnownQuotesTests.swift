import EscaliburChains
import Foundation
import Testing
@testable import EscaliburNetwork

/// Relato do dono de 15/12/2026 (iOS build 25): dois tokens pequenos apareceram "sem preco" e o saldo total caiu. Com o
/// CoinGecko em pausa (429), a reserva (CoinPaprika) responde so as moedas grandes; a carteira trocava as cotacoes que
/// tinha pela resposta inteira, e o que nao veio saia da tela, do total e do cache. `LastKnownQuotes` guarda a ultima de
/// cada ativo com a hora dela.
@Suite("Ultima cotacao conhecida: resposta parcial ou recusada nunca tira um preco")
struct LastKnownQuotesTests {
    typealias Fake = MarketFallbackTests.Fake
    typealias Clock = MarketFallbackTests.Clock

    static let gecko = MarketFallbackTests.gecko
    static let paprika = MarketFallbackTests.paprika
    /// As moedas da lista que a carteira pede, como a leitura da carteira: mais de 3, e a reserva vai pela lista inteira.
    static let ids = ["bitcoin", "ethereum", "binancecoin", "volt-inu-2", "bnb-frog-inu"]

    static func dated(_ price: Double, _ at: Date, change: Double? = nil) -> DatedQuote {
        DatedQuote(quote: Quote(price: price, change24h: change), fetchedAt: at)
    }

    /// O valor da carteira pelas cotacoes que ainda valem: quantidade vezes preco, o que nao tem preco soma zero.
    static func total(_ holdings: [String: Double], _ known: LastKnownQuotes, now: Date) -> Double {
        holdings.reduce(0) { sum, item in sum + item.value * (known.quote(item.key, now: now)?.quote.price ?? 0) }
    }

    static func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    /// A resposta do CoinGecko com as cinco moedas, em dolar.
    static let geckoAll = json([
        "bitcoin": ["usd": 100_000.0, "usd_24h_change": 1.0], "ethereum": ["usd": 4_000.0, "usd_24h_change": 2.0],
        "binancecoin": ["usd": 700.0, "usd_24h_change": 0.5], "volt-inu-2": ["usd": 0.000_000_3, "usd_24h_change": -4.0],
        "bnb-frog-inu": ["usd": 0.000_000_000_000_000_09, "usd_24h_change": 3.0],
    ])

    /// A lista do CoinPaprika so com as grandes: nao tem a VOLT nem a BNBFROG.
    static let paprikaBig = json([
        ["id": "btc-bitcoin", "name": "Bitcoin", "symbol": "BTC", "rank": 1, "quotes": ["USD": ["price": 101_000.0, "percent_change_24h": 1.5]]],
        ["id": "eth-ethereum", "name": "Ethereum", "symbol": "ETH", "rank": 2, "quotes": ["USD": ["price": 4_100.0, "percent_change_24h": 2.5]]],
        ["id": "bnb-binance-coin", "name": "BNB", "symbol": "BNB", "rank": 4, "quotes": ["USD": ["price": 710.0, "percent_change_24h": 0.7]]],
    ])

    @Test("A sequencia do dono: o app reabre no meio da pausa do CoinGecko, a reserva nao tem os tokens, e o total fica")
    func ownersSequence() async throws {
        let clock = Clock()
        let opened = clock.now
        // 1. Uma leitura boa, gravada no cache com a hora de cada cotacao.
        let first = Fake()
        first.on(Self.gecko + "simple/price") { _ in Self.geckoAll }
        let before = try await MarketService(transport: first, now: { clock.now }).datedQuotes(ids: Self.ids, currency: "usd")
        var known = LastKnownQuotes()
        known.record(before, now: clock.now)
        let cache = known.quotes, dates = known.dates
        let holdings = ["bitcoin": 0.01, "volt-inu-2": 3_000_000_000.0, "bnb-frog-inu": 10_000_000_000_000_000_000.0]
        let totalBefore = Self.total(holdings, known, now: clock.now)

        // 2. Uma hora depois o app abre de novo (o Mercado novo, sem nada na memoria) e o CoinGecko recusa: a reserva
        // responde so as grandes.
        clock.advance(3_600)
        let second = Fake()
        second.on(Self.gecko + "simple/price", status: 429)
        second.on(Self.paprika + "tickers") { _ in Self.paprikaBig }
        let answer = try await MarketService(transport: second, now: { clock.now }).datedQuotes(ids: Self.ids, currency: "usd")
        #expect(answer["volt-inu-2"] == nil && answer["bnb-frog-inu"] == nil, "a resposta parcial e o que o dono viu")
        #expect(answer["bitcoin"]?.quote.price == 101_000)

        // 3. O cache do disco com as horas, e a resposta por cima: as que nao vieram ficam, com a hora delas.
        var reopened = LastKnownQuotes(cache: cache, dates: dates, fallback: nil, now: clock.now)
        reopened.record(answer, now: clock.now)
        #expect(reopened.quote("volt-inu-2", now: clock.now) == Self.dated(0.000_000_3, opened, change: -4.0))
        #expect(reopened.quote("bnb-frog-inu", now: clock.now)?.fetchedAt == opened)
        #expect(reopened.quote("bitcoin", now: clock.now) == Self.dated(101_000, clock.now, change: 1.5))
        // O total so muda pelo preco novo do bitcoin: a VOLT e a BNBFROG continuam nele, marcadas como de uma hora atras.
        let totalAfter = Self.total(holdings, reopened, now: clock.now)
        #expect(abs(totalAfter - (totalBefore + 0.01 * 1_000)) < 1e-6)
        #expect(reopened.staleSince("volt-inu-2", now: clock.now) == opened)
        #expect(reopened.staleSince("bitcoin", now: clock.now) == nil)
    }

    @Test("Resposta parcial guarda as que nao vieram; a que veio substitui a de antes")
    func partialKeepsOld() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var known = LastKnownQuotes()
        known.record(["bitcoin": Self.dated(100, start), "volt-inu-2": Self.dated(0.3, start)], now: start)
        let later = start.addingTimeInterval(120)
        known.record(["bitcoin": Self.dated(101, later)], now: later)
        #expect(known.quote("bitcoin", now: later) == Self.dated(101, later))
        #expect(known.quote("volt-inu-2", now: later) == Self.dated(0.3, start))
        // Resposta vazia ou que falhou: nada sai.
        known.record([:], now: later)
        #expect(known.entries.count == 2)
    }

    @Test("Uma resposta mais velha que a guardada nao a substitui")
    func olderAnswerDoesNotReplace() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var known = LastKnownQuotes(["bitcoin": Self.dated(101, start.addingTimeInterval(60))])
        known.record(["bitcoin": Self.dated(100, start)], now: start.addingTimeInterval(60))
        #expect(known.quote("bitcoin", now: start.addingTimeInterval(60))?.quote.price == 101)
    }

    @Test("Token que nunca teve preco neste aparelho: sem preco")
    func neverPriced() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var known = LastKnownQuotes()
        known.record(["bitcoin": Self.dated(100, now)], now: now)
        #expect(known.quote("contrato:bnb:0xabc", now: now) == nil)
        #expect(known.staleSince("contrato:bnb:0xabc", now: now) == nil)
    }

    @Test("Mais de um dia sem resposta nova: a cotacao vence e sai; antes disso, marcada como desatualizada")
    func expiresAfterADay() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        var known = LastKnownQuotes(["volt-inu-2": Self.dated(0.3, at), "bitcoin": Self.dated(100, at.addingTimeInterval(86_000))])
        // Recente: sem marca.
        #expect(known.staleSince("volt-inu-2", now: at.addingTimeInterval(LastKnownQuotes.staleAfter)) == nil)
        // Passou de 20 minutos: marcada com a hora dela.
        #expect(known.staleSince("volt-inu-2", now: at.addingTimeInterval(LastKnownQuotes.staleAfter + 1)) == at)
        // Um segundo antes de um dia ainda vale.
        #expect(known.quote("volt-inu-2", now: at.addingTimeInterval(LastKnownQuotes.maxAge - 1)) != nil)
        // Com um dia, nao vale mais, e `expire` a tira.
        let dayLater = at.addingTimeInterval(LastKnownQuotes.maxAge)
        #expect(known.quote("volt-inu-2", now: dayLater) == nil)
        #expect(known.staleSince("volt-inu-2", now: dayLater) == nil)
        #expect(known.expire(now: dayLater) == ["volt-inu-2"])
        #expect(known.entries.keys.sorted() == ["bitcoin"])
    }

    @Test("D7: cache gravado antes deste campo: a cotacao sem hora entra ja desatualizada, nunca como recente; sem a hora da leitura, nao entra")
    func legacyCache() {
        let read = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = ["bitcoin": Quote(price: 100, change24h: nil), "contrato:bnb:0xabc": Quote(price: 2, change24h: nil)]
        // Aberto logo depois da ultima leitura: a com hora fica com a dela; a sem hora nao leva a da leitura (antes, "recente").
        let withDate = LastKnownQuotes(cache: cache, dates: ["bitcoin": read.addingTimeInterval(-60)], fallback: read, now: read)
        #expect(withDate.quote("bitcoin", now: read)?.fetchedAt == read.addingTimeInterval(-60))
        let legacy = withDate.quote("contrato:bnb:0xabc", now: read)
        #expect(legacy?.fetchedAt == read.addingTimeInterval(-(LastKnownQuotes.staleAfter + 1)))
        #expect(withDate.staleSince("contrato:bnb:0xabc", now: read) != nil)
        #expect(withDate.firm("contrato:bnb:0xabc", now: read) == nil)
        #expect(withDate.firm("bitcoin", now: read)?.quote.price == 100)
        // A ultima leitura de dois dias atras: a sem hora ja venceu.
        let old = LastKnownQuotes(cache: cache, dates: nil, fallback: read.addingTimeInterval(-2 * 86_400), now: read)
        #expect(old.quote("contrato:bnb:0xabc", now: read) == nil)
        #expect(LastKnownQuotes(cache: cache, dates: nil, fallback: nil, now: read).isEmpty)
    }

    @Test("D7: o relogio adiantado nao data uma cotacao no futuro; a guardada no futuro (o relogio voltou) nao segura a nova")
    func clockAhead() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // A fonte (ou o relogio na gravacao) uma hora adiantada: fica com a hora de agora, e 21 minutos depois esta desatualizada.
        var known = LastKnownQuotes()
        known.record(["bitcoin": Self.dated(100, now.addingTimeInterval(3_600))], now: now)
        #expect(known.entries["bitcoin"]?.fetchedAt == now)
        #expect(known.staleSince("bitcoin", now: now.addingTimeInterval(LastKnownQuotes.staleAfter + 60)) == now)
        // O cache do disco com uma hora no futuro (pentest de 15/12/2026, L2): entra ja desatualizado, e nunca decide nada.
        let reopened = LastKnownQuotes(cache: ["bitcoin": Quote(price: 100, change24h: nil)], dates: ["bitcoin": now.addingTimeInterval(86_400)],
                                       fallback: nil, now: now)
        #expect(reopened.entries["bitcoin"]?.fetchedAt == now.addingTimeInterval(-(LastKnownQuotes.staleAfter + 1)))
        #expect(reopened.firm("bitcoin", now: now) == nil)
        #expect(reopened.staleSince("bitcoin", now: now) != nil)
        // A guardada no futuro (gravada antes desta versao, ou o relogio voltou): a resposta nova, mais "velha" que ela, entra.
        var future = LastKnownQuotes(["bitcoin": Self.dated(100, now.addingTimeInterval(86_400))])
        future.record(["bitcoin": Self.dated(90, now.addingTimeInterval(-30))], now: now)
        #expect(future.entries["bitcoin"] == Self.dated(90, now.addingTimeInterval(-30)))
        // A regra de sempre continua: sem hora no futuro, a mais nova fica.
        var normal = LastKnownQuotes(["bitcoin": Self.dated(100, now.addingTimeInterval(-10))])
        normal.record(["bitcoin": Self.dated(90, now.addingTimeInterval(-30))], now: now)
        #expect(normal.entries["bitcoin"]?.quote.price == 100)
    }

    @Test("D6: so a cotacao firme decide: ate 20 minutos, nunca no futuro, nunca sem preco valido")
    func firmQuote() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let known = LastKnownQuotes(["bitcoin": Self.dated(100, at), "zero": Self.dated(0, at),
                                     "future": Self.dated(5, at.addingTimeInterval(120))])
        #expect(known.firm("bitcoin", now: at)?.quote.price == 100)
        #expect(known.firm("bitcoin", now: at.addingTimeInterval(LastKnownQuotes.staleAfter)) != nil)
        #expect(known.firm("bitcoin", now: at.addingTimeInterval(LastKnownQuotes.staleAfter + 1)) == nil)
        // A tela continua com ela, marcada como desatualizada.
        #expect(known.quote("bitcoin", now: at.addingTimeInterval(LastKnownQuotes.staleAfter + 1)) != nil)
        // Um prazo menor vale; um maior que `staleAfter` nao estica a regra.
        #expect(known.firm("bitcoin", now: at.addingTimeInterval(120), maxAge: 60) == nil)
        #expect(known.firm("bitcoin", now: at.addingTimeInterval(LastKnownQuotes.staleAfter + 1), maxAge: 86_400) == nil)
        #expect(known.firm("zero", now: at) == nil)
        #expect(known.firm("future", now: at) == nil)
        #expect(known.firm("nada", now: at) == nil)
    }

    @Test("Preco por contrato pelo id: a resposta parcial devolve o ultimo preco bom com a hora velha, sem guardar 'sem preco'")
    func contractByIDPartial() async throws {
        let fake = Fake(), clock = Clock()
        let frog = Asset(chainID: "bnb", kind: .token(contract: "0x64da67a12a46f1ddf337393e2da12ed0a507ad3d"), symbol: "BNBFROG",
                         name: "BNB Frog Inu", decimals: 9, coingeckoID: nil, isStablecoin: false, origin: .discovered)
        let tiger = Asset(chainID: "bnb", kind: .token(contract: "0x00000000000000000000000000000000000000aa"), symbol: "TIGER",
                          name: "Tiger", decimals: 9, coingeckoID: nil, isStablecoin: false, origin: .discovered)
        let ids = [frog.id: "bnb-frog-inu", tiger.id: "tiger-coin"]
        fake.on(Self.gecko + "simple/price") { _ in
            Self.json(["bnb-frog-inu": ["usd": 0.000_000_000_000_000_09], "tiger-coin": ["usd": 0.000_001]])
        }
        let service = MarketService(transport: fake, now: { clock.now })
        let first = clock.now
        let fresh = await service.datedTokenQuotes([frog, tiger], currency: "usd", knownIDs: ids)
        #expect(fresh[frog.id]?.fetchedAt == first && fresh[tiger.id]?.quote.price == 0.000_001)

        // Passado o prazo do preco por contrato, o CoinGecko responde so a TIGER: a BNBFROG volta com o preco e a hora de antes.
        clock.advance(MarketService.tokenPriceLifetime + 1)
        fake.on(Self.gecko + "simple/price") { _ in Self.json(["tiger-coin": ["usd": 0.000_002]]) }
        let partial = await service.datedTokenQuotes([frog, tiger], currency: "usd", knownIDs: ids)
        #expect(partial[frog.id] == Self.dated(0.000_000_000_000_000_09, first))
        #expect(partial[tiger.id] == Self.dated(0.000_002, clock.now))

        // O CoinGecko em pausa e a reserva sem estes ids: as duas voltam com a hora delas, nenhuma some.
        clock.advance(MarketService.tokenPriceLifetime + 1)
        fake.on(Self.gecko + "simple/price", status: 429)
        let refused = await service.datedTokenQuotes([frog, tiger], currency: "usd", knownIDs: ids)
        #expect(refused[frog.id]?.fetchedAt == first)
        #expect(refused[tiger.id]?.quote.price == 0.000_002)
        // A versao sem hora continua devolvendo os mesmos precos.
        #expect(await service.tokenQuotes([frog, tiger], currency: "usd", knownIDs: ids).count == 2)
    }
}

/// Relato do dono de 16/12/2026 (iOS build 26): logo depois de atualizar, a Carteira dizia "Sem conexao com os dados de mercado
/// agora. Mostrando os precos de 14:39." as 21:20, com a internet e as fontes respondendo. Um preco desatualizado no total
/// levantava o aviso; agora so a leitura inteira sem resposta, com algum preco do total desatualizado (`PriceNotice`).
@Suite("O aviso dos precos sob o total: so com a leitura inteira sem resposta")
struct PriceNoticeTests {
    typealias Fake = MarketFallbackTests.Fake
    typealias Clock = MarketFallbackTests.Clock
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let hoursAgo = now.addingTimeInterval(-6 * 3_600)

    @Test("Parcial: a fonte respondeu, um token ficou com o preco de horas atras: sem aviso (so a linha leva a hora)")
    func partialNoNotice() {
        let read = ["bitcoin": LastKnownQuotesTests.dated(100_000, Self.now), "volt-inu-2": LastKnownQuotesTests.dated(0.000_000_3, Self.hoursAgo)]
        let answered = PriceNotice.answered(read, now: Self.now)
        #expect(answered)
        #expect(PriceNotice.since(oldestStale: Self.hoursAgo, answered: answered, settled: true) == nil)
    }

    @Test("Total: nenhuma fonte respondeu e algum preco do total esta desatualizado: o aviso, com a hora do mais velho")
    func totalFailureWithStale() {
        #expect(!PriceNotice.answered(nil, now: Self.now))
        #expect(PriceNotice.since(oldestStale: Self.hoursAgo, answered: false, settled: true) == Self.hoursAgo)
        // As duas fontes fora: o `datedQuotes` devolve o ultimo preco bom da memoria, todo velho. Conta como sem resposta.
        let fromMemory = ["bitcoin": LastKnownQuotesTests.dated(100_000, Self.hoursAgo)]
        #expect(!PriceNotice.answered(fromMemory, now: Self.now))
        #expect(!PriceNotice.answered([:], now: Self.now))
    }

    @Test("Total com todos os precos recentes (menos de 20 minutos): sem aviso")
    func totalFailureAllFresh() {
        let recent = Self.now.addingTimeInterval(-(LastKnownQuotes.staleAfter - 60))
        // A memoria de 19 minutos atras ainda e recente: conta como resposta, e nada do total esta desatualizado.
        #expect(PriceNotice.answered(["bitcoin": LastKnownQuotesTests.dated(100_000, recent)], now: Self.now))
        #expect(PriceNotice.since(oldestStale: nil, answered: false, settled: true) == nil)
    }

    @Test("Na espera do preco (sem a marca de desatualizado) e com os saldos ainda chegando: sem aviso")
    func waitingNoNotice() {
        // Na espera do preco, quem chama passa `oldestStale` nil (a marca so vem depois da espera).
        #expect(PriceNotice.since(oldestStale: nil, answered: false, settled: true) == nil)
        // Os saldos desta leitura ainda chegando: "os saldos estao atualizados" ainda nao e verdade.
        #expect(PriceNotice.since(oldestStale: Self.hoursAgo, answered: false, settled: false) == nil)
    }

    @Test("Pelo Mercado de verdade: o CoinGecko responde sem a VOLT e a reserva a tem velha: resposta; as duas fora: sem resposta")
    func throughMarketService() async throws {
        let clock = Clock(), fake = Fake()
        fake.on(LastKnownQuotesTests.gecko + "simple/price") { _ in LastKnownQuotesTests.geckoAll }
        let service = MarketService(transport: fake, now: { clock.now })
        _ = try await service.datedQuotes(ids: LastKnownQuotesTests.ids, currency: "usd")
        // Passada mais de uma hora, as duas fontes fora: o ultimo preco bom da memoria, com a hora dele.
        clock.advance(3_600)
        fake.on(LastKnownQuotesTests.gecko + "simple/price", status: 503)
        fake.on(LastKnownQuotesTests.paprika + "tickers", status: 503)
        let silent = try await service.datedQuotes(ids: LastKnownQuotesTests.ids, currency: "usd")
        #expect(!silent.isEmpty)
        #expect(!PriceNotice.answered(silent, now: clock.now))
        // O CoinGecko volta, sem a VOLT: resposta (a VOLT fica com a hora dela so na linha).
        fake.on(LastKnownQuotesTests.gecko + "simple/price") { _ in
            LastKnownQuotesTests.json(["bitcoin": ["usd": 101_000.0], "ethereum": ["usd": 4_100.0]])
        }
        let partial = try await service.datedQuotes(ids: LastKnownQuotesTests.ids, currency: "usd")
        #expect(PriceNotice.answered(partial, now: clock.now))
    }
}
