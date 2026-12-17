import EscaliburChains
import Foundation
import Testing
@testable import EscaliburNetwork

/// Mercado sem rede: respostas gravadas em 04/10/2026 (Fixtures/mercado), com o
/// CoinGecko cortado por 429 e o relogio do teste, para a reserva e o cache.
@Suite("Mercado: reserva e cache")
struct MarketFallbackTests {
    /// Rede de mentira por host e caminho; registra o que saiu.
    final class Fake: ReaderTransport, @unchecked Sendable {
        typealias Handler = @Sendable (URL) throws -> Data
        private let lock = NSLock()
        private var routes: [String: Handler] = [:]
        private var log: [URL] = []

        func on(_ key: String, _ handler: @escaping Handler) { lock.withLock { routes[key] = handler } }
        func on(_ key: String, fixture: String) throws {
            let data = try MarketFallbackTests.fixture(fixture)
            on(key) { _ in data }
        }
        func on(_ key: String, status: Int) { on(key) { _ in throw HTTPClient.Failure.status(status) } }
        var requests: [URL] { lock.withLock { log } }
        func count(_ host: String) -> Int { requests.filter { $0.host == host }.count }

        func send(_ request: ReaderRequest) async throws -> Data {
            let key = (request.url.host ?? "") + request.url.path
            let handler: Handler? = lock.withLock {
                log.append(request.url)
                return routes[key]
            }
            guard let handler else { throw HTTPClient.Failure.status(404) }
            return try handler(request.url)
        }
    }

    /// Relogio que o teste adianta.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_791_133_200)
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
    }

    static func fixture(_ name: String) throws -> Data {
        guard let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/mercado") else {
            throw HTTPClient.Failure.status(404)
        }
        return try Data(contentsOf: url)
    }

    static let gecko = "api.coingecko.com/api/v3/"
    static let paprika = "api.coinpaprika.com/v1/"

    static func service(_ fake: Fake, _ clock: Clock) -> MarketService {
        MarketService(transport: fake, now: { clock.now })
    }

    // MARK: Lista

    @Test("Lista: com o CoinGecko em 429, a do CoinPaprika; e o CoinGecko fica de fora por um tempo")
    func listFallback() async throws {
        let fake = Fake(), clock = Clock()
        fake.on(Self.gecko + "coins/markets", status: 429)
        try fake.on(Self.paprika + "tickers", fixture: "paprika-tickers")
        let service = Self.service(fake, clock)

        let snapshot = try await service.marketSnapshot(currency: "brl")
        #expect(snapshot.source == .coinpaprika && !snapshot.isStale)
        #expect(snapshot.coins.map(\.id) == ["bitcoin", "ethereum", "tether", "binancecoin", "ripple", "usd-coin"])
        #expect(snapshot.coins.first?.symbol == "BTC" && snapshot.coins.first?.rank == 1)
        #expect(snapshot.coins.allSatisfy { $0.imageURL == nil && $0.marketCap != nil })
        // A primeira pausa e curta (17/12/2026): 20 s, e nao mais 1 minuto.
        #expect(await service.geckoPaused() == clock.now.addingTimeInterval(20))

        // 10 s depois a tela pede de novo: o CoinGecko ainda esta de fora e nem e chamado.
        clock.advance(10)
        let geckoCalls = fake.count("api.coingecko.com")
        _ = try await service.marketSnapshot(currency: "brl")
        #expect(fake.count("api.coingecko.com") == geckoCalls)

        // 30 s depois a pausa acabou: um pedido so (a sonda) vai ao CoinGecko, ganha outro 429 e a pausa dobra; a lista do
        // CoinPaprika (1,4 MB) vale um minuto e nao e pedida de novo.
        clock.advance(20)
        let again = try await service.marketSnapshot(currency: "brl")
        #expect(again.source == .coinpaprika)
        #expect(fake.count("api.coingecko.com") == geckoCalls + 1)
        #expect(fake.count("api.coinpaprika.com") == 1)
        #expect(await service.geckoPaused() == clock.now.addingTimeInterval(40))

        // A lista preenche as cotacoes: o preco do bitcoin sai sem nova chamada.
        let quotes = try await service.quotes(ids: ["bitcoin"], currency: "brl")
        #expect(quotes["bitcoin"]?.price == snapshot.coins.first?.price)
        #expect(fake.requests.count == geckoCalls + 2)
    }

    @Test("Lista de reserva reusa as logos que o CoinGecko ja trouxe (o CDN do CoinPaprika recusa o app)")
    func fallbackKeepsKnownImages() async throws {
        let fake = Fake(), clock = Clock()
        try fake.on(Self.gecko + "coins/markets", fixture: "gecko-markets")
        let service = Self.service(fake, clock)
        let first = try await service.marketSnapshot(currency: "brl")
        let images = Dictionary(first.coins.compactMap { coin in coin.imageURL.map { (coin.id, $0) } }, uniquingKeysWith: { a, _ in a })
        #expect(!images.isEmpty)

        clock.advance(30)
        fake.on(Self.gecko + "coins/markets", status: 429)
        try fake.on(Self.paprika + "tickers", fixture: "paprika-tickers")
        let fallback = try await service.marketSnapshot(currency: "brl")
        #expect(fallback.source == .coinpaprika)
        for coin in fallback.coins { #expect(coin.imageURL == images[coin.id], "\(coin.id)") }
        #expect(fallback.coins.contains { $0.imageURL != nil })
    }

    @Test("Sem as duas fontes, a ultima lista boa volta, com a hora dela")
    func listStale() async throws {
        let fake = Fake(), clock = Clock()
        try fake.on(Self.gecko + "coins/markets", fixture: "gecko-markets")
        let service = Self.service(fake, clock)
        let first = try await service.marketSnapshot(currency: "brl")
        #expect(first.source == .coingecko && first.coins.count == 3 && first.coins.first?.sparkline.isEmpty == false)

        // Dentro da validade (25 s) nao ha chamada nova.
        clock.advance(20)
        _ = try await service.marketSnapshot(currency: "brl")
        #expect(fake.requests.count == 1)

        clock.advance(20)
        fake.on(Self.gecko + "coins/markets", status: 500)
        fake.on(Self.paprika + "tickers", status: 500)
        let stale = try await service.marketSnapshot(currency: "brl")
        #expect(stale.isStale && stale.fetchedAt == first.fetchedAt && stale.coins == first.coins)
        // Outra moeda, sem nada guardado: ai sim, erro.
        await #expect(throws: HTTPClient.Failure.self) { try await service.marketSnapshot(currency: "usd") }
    }

    // MARK: Cotacoes

    @Test("Cotacoes: uma chamada para o que falta, 30 s de validade, ultimo preco bom quando as fontes falham")
    func quotesCache() async throws {
        let fake = Fake(), clock = Clock()
        try fake.on(Self.gecko + "simple/price", fixture: "gecko-price")
        let service = Self.service(fake, clock)
        let ids = ["bitcoin", "dogecoin", "litecoin"]
        let first = try await service.quotes(ids: ids, currency: "brl")
        #expect(first["dogecoin"]?.price == 0.496019 && first.count == 3)
        _ = try await service.quotes(ids: ["dogecoin"], currency: "brl")
        #expect(fake.requests.count == 1)

        // Vencida, com o CoinGecko em 429: o CoinPaprika, uma moeda por chamada.
        clock.advance(31)
        fake.on(Self.gecko + "simple/price", status: 429)
        try fake.on(Self.paprika + "tickers/doge-dogecoin", fixture: "paprika-ticker-doge")
        let fallback = try await service.quotes(ids: ["dogecoin"], currency: "brl")
        #expect(fallback["dogecoin"]?.price == 0.49592777325919163)

        // Tudo fora: cada moeda volta com o ultimo preco bom, nenhuma some.
        clock.advance(31)
        fake.on(Self.paprika + "tickers/doge-dogecoin", status: 500)
        let stale = try await service.quotes(ids: ids, currency: "brl")
        #expect(stale.count == 3 && stale["bitcoin"]?.price == 444_495 && stale["dogecoin"]?.price == 0.49592777325919163)
    }

    @Test("Regressao R7-B2: cotacao com a hora da fonte; o ultimo preco bom vem com a hora velha, e maxAge o tira")
    func datedQuotes() async throws {
        let fake = Fake(), clock = Clock()
        try fake.on(Self.gecko + "simple/price", fixture: "gecko-price")
        let service = Self.service(fake, clock)
        let first = clock.now
        let fresh = try await service.datedQuotes(ids: ["bitcoin", "dogecoin", "litecoin"], currency: "brl", maxAge: 120)
        #expect(fresh.count == 3 && fresh.values.allSatisfy { $0.fetchedAt == first })
        #expect(fresh["bitcoin"]?.quote.price == 444_495)

        // Do cache, a hora continua a da resposta, nao a da leitura.
        clock.advance(20)
        #expect(try await service.datedQuotes(ids: ["bitcoin"], currency: "brl")["bitcoin"]?.fetchedAt == first)

        // As fontes caem: o ultimo preco bom volta com a hora dele, e dentro de 2 minutos
        // ainda passa pelo teto de idade.
        fake.on(Self.gecko + "simple/price", status: 500)
        clock.advance(80)
        #expect(try await service.datedQuotes(ids: ["bitcoin"], currency: "brl", maxAge: 120)["bitcoin"]?.fetchedAt == first)

        // Com 2 minutos: as cotacoes da tela ainda trazem o preco; com o teto, nada, e erro.
        clock.advance(20)
        #expect(try await service.quotes(ids: ["bitcoin", "dogecoin"], currency: "brl").count == 2)
        #expect(try await service.datedQuotes(ids: ["bitcoin"], currency: "brl")["bitcoin"]?.fetchedAt == first)
        await #expect(throws: HTTPClient.Failure.offline) {
            _ = try await service.datedQuotes(ids: ["bitcoin", "dogecoin"], currency: "brl", maxAge: 120)
        }

        // A fonte volta: preco novo, com a hora nova.
        try fake.on(Self.gecko + "simple/price", fixture: "gecko-price")
        let again = try await service.datedQuotes(ids: ["bitcoin"], currency: "brl", maxAge: 120)
        #expect(again["bitcoin"]?.fetchedAt == clock.now)
    }

    // MARK: Detalhe

    @Test("Detalhe pelo CoinGecko: 24 h, maxima historica, oferta, valor diluido e Sobre em ingles")
    func detailsGecko() async throws {
        let fake = Fake(), clock = Clock()
        try fake.on(Self.gecko + "coins/dogecoin", fixture: "gecko-coin-doge")
        let service = Self.service(fake, clock)
        let details = try await service.coinDetails(id: "dogecoin", currency: "brl")
        #expect(details.source == .coingecko)
        #expect(details.high24h == 0.493337 && details.low24h == 0.482258)
        #expect(details.allTimeHigh == 3.83 && details.fromAllTimeHigh == -87.04956)
        #expect(details.allTimeHighDate == ISO8601DateFormatter().date(from: "2021-05-07T21:08:23Z"))
        #expect(details.circulatingSupply == 156_185_966_383.70523 && details.totalSupply == 156_186_716_383.7052)
        #expect(details.maxSupply == nil && details.unlimitedSupply)
        #expect(details.fullyDilutedValuation == 77_462_828_858 && details.rank == 12)
        let about = try #require(details.about)
        #expect(!details.aboutInPortuguese && about.hasPrefix("Dogecoin is an open-source digital currency"))
        #expect(about.count <= 601 && about.hasSuffix("."))

        // Dentro de 5 min, do cache.
        clock.advance(200)
        _ = try await service.coinDetails(id: "dogecoin", currency: "brl")
        #expect(fake.requests.count == 1)
    }

    @Test("Detalhe com descricao em portugues: ela vem primeiro")
    func detailsPortuguese() throws {
        var text = String(decoding: try Self.fixture("gecko-coin-doge"), as: UTF8.self)
        text = text.replacingOccurrences(of: "\"pt\": \"\"", with: "\"pt\": \"<p>O Dogecoin nasceu como piada em 2013.</p>\"")
        let json = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        let details = try MarketService.parseGecko(json, id: "dogecoin", currency: "brl", at: .now)
        #expect(details.aboutInPortuguese && details.about == "O Dogecoin nasceu como piada em 2013.")
    }

    @Test("Detalhe sem CoinGecko: CoinPaprika, com maxima e minima de 24 h tiradas do grafico da OKX")
    func detailsPaprika() async throws {
        let fake = Fake(), clock = Clock()
        fake.on(Self.gecko + "coins/dogecoin", status: 429)
        try fake.on(Self.paprika + "tickers/doge-dogecoin", fixture: "paprika-ticker-doge")
        try fake.on(Self.paprika + "tickers/usdt-tether", fixture: "paprika-ticker-usdt")
        try fake.on(Self.paprika + "coins/doge-dogecoin", fixture: "paprika-coin-doge")
        try fake.on("www.okx.com/api/v5/market/history-candles", fixture: "okx-candles-doge-day")
        let service = Self.service(fake, clock)
        let details = try await service.coinDetails(id: "dogecoin", currency: "brl")
        #expect(details.source == .coinpaprika && details.rank == 12)
        let price = try #require(details.price)
        let high = try #require(details.high24h), low = try #require(details.low24h)
        #expect(low < high && low > price * 0.8 && high < price * 1.2)
        // max_supply 0 no CoinPaprika e "sem dado", nao "sem teto".
        #expect(details.maxSupply == nil && !details.unlimitedSupply)
        #expect(details.totalSupply == 155_723_666_384)
        let circulating = try #require(details.circulatingSupply)
        #expect(abs(circulating * price - (details.marketCap ?? 0)) < 1)
        #expect(details.about?.hasPrefix("Dogecoin (DOGE) is a cryptocurrency") == true && !details.aboutInPortuguese)
        // O CoinGecko foi chamado uma vez so: o 429 o tirou das chamadas seguintes.
        #expect(fake.count("api.coingecko.com") == 1)
    }

    static func paprikaTicker(_ id: String, symbol: String, name: String, price: Double) -> String {
        "{\"id\":\"\(id)\",\"name\":\"\(name)\",\"symbol\":\"\(symbol)\",\"rank\":40,\"quotes\":{\"BRL\":{\"price\":\(price),\"market_cap\":1000000}}}"
    }

    /// Achado A3 (01/12/2026): o palpite pelo nome ("xyz-foo" vira "foo") punha na pagina de uma moeda da busca o preco de
    /// outra. Fora das tabelas fixas, o palpite so vale para um id que o app ja viu (lista conferida, nativa, lista de
    /// mercado) com o mesmo simbolo do ticker.
    @Test("Detalhe pelo CoinPaprika: o palpite pelo nome so vale com o id conhecido e o mesmo simbolo")
    func paprikaGuessNeedsKnownSymbol() async throws {
        let fake = Fake(), clock = Clock()
        let list = Data(("[" + [Self.paprikaTicker("xyz-foo", symbol: "XYZ", name: "Xyz Foo", price: 7),
                                Self.paprikaTicker("pepe-pepe", symbol: "PEPE ", name: "Pepe", price: 0.0001)].joined(separator: ",") + "]").utf8)
        fake.on(Self.paprika + "tickers") { _ in list }
        let xyz = Data(Self.paprikaTicker("xyz-foo", symbol: "XYZ", name: "Xyz Foo", price: 7).utf8)
        fake.on(Self.paprika + "tickers/xyz-foo") { _ in xyz }
        let pepe = Data(Self.paprikaTicker("pepe-pepe", symbol: "PEPE ", name: "Pepe", price: 0.0001).utf8)
        fake.on(Self.paprika + "tickers/pepe-pepe") { _ in pepe }
        fake.on(Self.gecko + "coins/foo", status: 429)
        fake.on(Self.gecko + "coins/pepe", status: 429)
        let service = Self.service(fake, clock)

        // Id que so a busca trouxe: sem preco da reserva, e nem a lista de 1,4 MB e baixada.
        await #expect(throws: (any Error).self) { try await service.coinDetails(id: "foo", currency: "brl") }
        #expect(fake.count("api.coinpaprika.com") == 0)

        // A lista do CoinGecko mostrou "foo" (FOO) e "pepe" (PEPE).
        clock.advance(700)
        let markets = Data(#"[{"id":"foo","symbol":"foo","name":"Foo","current_price":1.5},{"id":"pepe","symbol":"pepe","name":"Pepe","current_price":0.0001}]"#.utf8)
        fake.on(Self.gecko + "coins/markets") { _ in markets }
        _ = try await service.marketSnapshot(currency: "brl")
        // "foo" e conhecida, mas o ticker do palpite e de outra moeda (XYZ): continua sem preco, e o ticker nem e pedido.
        await #expect(throws: (any Error).self) { try await service.coinDetails(id: "foo", currency: "brl") }
        #expect(!fake.requests.contains { $0.path.hasSuffix("tickers/xyz-foo") })
        // "pepe": o mesmo simbolo (sem o espaco do CoinPaprika): a reserva da o preco, como antes.
        let details = try await service.coinDetails(id: "pepe", currency: "brl")
        #expect(details.source == .coinpaprika && details.price == 0.0001)
        #expect(MarketService.symbolKey(" pepe ") == "PEPE")
        // A lista conferida e as nativas entram sem lista de mercado (o Tether Gold depende do palpite "xaut-tether-gold").
        #expect(MarketService.bundledSymbols["tether-gold"]?.contains("XAUT") == true)
        #expect(MarketService.bundledSymbols["cardano"]?.contains("ADA") == true)
    }

    /// Segunda revisao (02/12/2026): a lista de reserva do CoinPaprika anotava o simbolo do proprio ticker do palpite, e
    /// o palpite se confirmava sozinho.
    @Test("Detalhe pelo CoinPaprika: a lista de reserva do CoinPaprika nao confirma o palpite dela")
    func paprikaListDoesNotConfirmItself() async throws {
        let fake = Fake(), clock = Clock()
        fake.on(Self.gecko + "coins/markets", status: 429)
        let list = Data(("[" + Self.paprikaTicker("xyz-foo", symbol: "XYZ", name: "Xyz Foo", price: 7) + "]").utf8)
        fake.on(Self.paprika + "tickers") { _ in list }
        let xyz = Data(Self.paprikaTicker("xyz-foo", symbol: "XYZ", name: "Xyz Foo", price: 7).utf8)
        fake.on(Self.paprika + "tickers/xyz-foo") { _ in xyz }
        fake.on(Self.gecko + "coins/foo", status: 429)
        let service = Self.service(fake, clock)
        // A lista de reserva mostra "foo" (o palpite de "xyz-foo") com o simbolo XYZ.
        let snapshot = try await service.marketSnapshot(currency: "brl")
        #expect(snapshot.source == .coinpaprika && snapshot.coins.map(\.id) == ["foo"])
        // A pagina de "foo" (que no CoinGecko pode ser outra moeda) nao leva o preco do ticker "xyz-foo".
        await #expect(throws: (any Error).self) { try await service.coinDetails(id: "foo", currency: "brl") }
        #expect(!fake.requests.contains { $0.path.hasSuffix("tickers/xyz-foo") })
    }

    @Test("Campo que falta nao quebra o detalhe; resposta de outra moeda e recusada")
    func detailsMissingFields() throws {
        let bare = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"id":"x","market_data":{"current_price":{"brl":null}}}"#.utf8))
        let details = try MarketService.parseGecko(bare, id: "x", currency: "brl", at: .now)
        #expect(details.price == nil && details.high24h == nil && details.about == nil && details.rank == nil && !details.unlimitedSupply)
        #expect(throws: HTTPClient.Failure.self) { try MarketService.parseGecko(bare, id: "y", currency: "brl", at: .now) }
    }

    @Test("Sobre: sem HTML, sem entidades, sem controles, cortado no fim de uma frase")
    func aboutText() throws {
        let raw = "<a href=\"https://x.example\">Bitcoin</a> &amp; a rede\u{202E}.\r\n\n\n\nSegundo   paragrafo."
        #expect(MarketService.about(raw) == "Bitcoin & a rede.\n\nSegundo paragrafo.")
        #expect(MarketService.about("  <p></p> ") == nil)
        let long = String(repeating: "Uma frase curta de exemplo. ", count: 40)
        let cut = try #require(MarketService.about(long))
        #expect(cut.count <= 601 && cut.hasSuffix("exemplo."))
    }

    @Test("Id do CoinPaprika para o do CoinGecko: a tabela a mao, a gerada e o nome depois do simbolo")
    func paprikaToGecko() {
        #expect(MarketService.geckoID(forPaprika: "avax-avalanche") == "avalanche-2")
        #expect(MarketService.geckoID(forPaprika: "aave-new") == "aave")
        #expect(MarketService.geckoID(forPaprika: "cake-pancakeswap") == "pancakeswap-token")
        #expect(MarketService.geckoID(forPaprika: "ada-cardano") == "cardano")
        // O id antigo da TON ("ton-toncoin") responde 404 no CoinPaprika desde outubro de 2026.
        #expect(MarketService.paprikaIDs["the-open-network"] == "toncoin-the-open-network")
        #expect(MarketService.geckoID(forPaprika: "toncoin-the-open-network") == "the-open-network")
        // A gerada nao contradiz a feita a mao, e nao liga duas moedas ao mesmo id.
        for (paprika, gecko) in MarketService.generatedGeckoIDs {
            #expect(MarketService.paprikaIDs[gecko] == nil, "\(paprika) -> \(gecko) ja esta na tabela a mao")
            #expect(gecko.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "-" })
        }
        #expect(Set(MarketService.generatedGeckoIDs.values).count == MarketService.generatedGeckoIDs.count)
    }

    // MARK: Grafico pela pool de DEX

    /// Uma moeda fora da lista conferida (o exemplo era a Volt Inu, que entrou na lista em 08/12/2026).
    static let volt = Asset(chainID: "bnb", kind: .token(contract: "0x00000000000000000000000000000000000000aa"), symbol: "VOLT",
                            name: "Volt Inu", decimals: 9, coingeckoID: nil, isStablecoin: false, origin: .discovered)

    /// A pool da Volt na PancakeSwap e 30 velas de 15 minutos, as ultimas 7 h e meia.
    static func dexRoutes(_ fake: Fake, _ clock: Clock, pools: inout Int) throws {
        let token = "0x00000000000000000000000000000000000000aa"
        let poolList = Data(#"""
        {"data":[{"attributes":{"address":"0x00000000000000000000000000000000000000bb","reserve_in_usd":"84000.5","name":"VOLT / WBNB"},
        "relationships":{"base_token":{"data":{"id":"bsc_0x00000000000000000000000000000000000000aa"}},
        "quote_token":{"data":{"id":"bsc_0xbb4cdb9cbd36b01bd1cbaebf2de08d9173bc095c"}},"dex":{"data":{"id":"pancakeswap_v2"}}}}]}
        """#.utf8)
        let end = clock.now.timeIntervalSince1970
        let rows = (0..<30).map { index in "[\(Int(end) - index * 900),1,1,1,\(0.0000001 + Double(index) * 1e-9),10]" }
        let candles = Data(("{\"data\":{\"attributes\":{\"ohlcv_list\":[" + rows.joined(separator: ",") + "]}}}").utf8)
        fake.on("api.geckoterminal.com/api/v2/networks/bsc/tokens/\(token)/pools") { _ in poolList }
        fake.on("api.geckoterminal.com/api/v2/networks/bsc/pools/0x00000000000000000000000000000000000000bb/ohlcv/minute") { _ in candles }
        pools += 1
    }

    @Test("Grafico de moeda com id: CoinGecko em 429 e sem OKX, vem da pool de DEX do contrato que o reconhecimento confirmou")
    func chartDexReserve() async throws {
        let fake = Fake(), clock = Clock()
        var routes = 0
        try Self.dexRoutes(fake, clock, pools: &routes)
        fake.on(Self.gecko + "coins/moeda-fora-da-lista/market_chart", status: 429)
        let service = Self.service(fake, clock)

        // Sem contrato conhecido para o id: nao ha de onde tirar o grafico, e o erro sobe.
        await #expect(throws: (any Error).self) { try await service.chartSnapshot(id: "moeda-fora-da-lista", currency: "usd", range: .day) }

        // O app passa o reconhecimento (contrato -> id) ao pedir os precos: o contrato fica sabido.
        _ = await service.tokenQuotes([Self.volt], currency: "usd", knownIDs: [Self.volt.id: "moeda-fora-da-lista"])
        #expect(await service.contractAssets(forID: "moeda-fora-da-lista").map(\.id) == [Self.volt.id])
        clock.advance(61)
        let snapshot = try await service.chartSnapshot(id: "moeda-fora-da-lista", currency: "usd", range: .day)
        #expect(snapshot.source == .geckoTerminal && !snapshot.isStale)
        #expect(snapshot.points.count >= 30)
        #expect(snapshot.points.allSatisfy { $0.price > 0 })
        #expect(zip(snapshot.points, snapshot.points.dropFirst()).allSatisfy { $0.time <= $1.time })
        // A OKX nao lista a Volt: nem e perguntada.
        #expect(fake.count("www.okx.com") == 0)
    }

    @Test("Moeda da lista conferida sem OKX: a pool de DEX do contrato da lista, sem reconhecimento nenhum")
    func chartDexReserveRegistry() async throws {
        let listed = TokenRegistry.tokens.filter { token in
            guard let id = token.coingeckoID, MarketService.okxSymbols[id] == nil, MarketService.krakenPairs[id] == nil else { return false }
            return MarketService.geckoTerminalNetworks[token.chainID] != nil
        }
        let token = try #require(listed.first)
        let service = MarketService(transport: Fake())
        #expect(await service.contractAssets(forID: token.coingeckoID!).contains { $0.id == token.id })
    }

    @Test("Tudo: as velas semanais da Kraken viram o historico em ordem; erro da Kraken e resposta vazia sao recusados")
    func krakenHistory() throws {
        let json = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {"error":[],"result":{"XXBTZUSD":[[1381104000,"123.84","130.0","120.0","130.11","125.0","10.0",100],
        [1380499200,"110.0","124.0","109.0","123.84","120.0","8.0",80]],"last":1792200000}}
        """#.utf8))
        let points = try MarketService.parseKraken(json)
        #expect(points.map(\.close) == [123.84, 130.11])
        #expect(points.first?.time == Date(timeIntervalSince1970: 1_380_499_200))
        let refused = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"error":["EQuery:Unknown asset pair"]}"#.utf8))
        #expect(throws: (any Error).self) { try MarketService.parseKraken(refused) }
        let empty = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"error":[],"result":{"XXBTZUSD":[],"last":1}}"#.utf8))
        #expect(throws: (any Error).self) { try MarketService.parseKraken(empty) }
        // As stablecoins tambem tem historia inteira.
        for id in ["bitcoin", "ethereum", "tether", "usd-coin", "dai"] { #expect(MarketService.krakenPairs[id] != nil, "\(id)") }
    }

}
