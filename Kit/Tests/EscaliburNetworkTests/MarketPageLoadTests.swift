import EscaliburChains
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburNetwork

/// A pagina da moeda que nunca carregava (relato do dono, 17/12/2026: "toquei na Volt Inu e o preco e o grafico nao
/// carregaram"). O CoinGecko e a reserva correm juntos (`hedged`), a pausa depois do 429 e curta e segue o `Retry-After`,
/// a pagina guarda o ultimo preco e grafico bons, e a primeira pintura gasta um pedido so ao CoinGecko.
@Suite("Pagina da moeda: reserva junto, pausa curta e primeira pintura")
struct MarketPageLoadTests {
    /// Rede de mentira por host e caminho (sem espera de relogio: quem segura uma resposta e um portao); registra cada pedido.
    final class Net: ReaderTransport, @unchecked Sendable {
        typealias Handler = @Sendable (URL) async throws -> Data
        private let lock = NSLock()
        private var routes: [String: Handler] = [:]
        private var log: [(at: TimeInterval, url: URL)] = []
        private var down = false
        let start = Date()

        func on(_ key: String, _ handler: @escaping Handler) { lock.withLock { routes[key] = handler } }
        func on(_ key: String, status: Int) { on(key) { _ in throw HTTPClient.Failure.status(status) } }
        var offline: Bool {
            get { lock.withLock { down } }
            set { lock.withLock { down = newValue } }
        }
        var trace: [(at: TimeInterval, url: URL)] { lock.withLock { log } }
        func count(_ host: String) -> Int { trace.filter { $0.url.host == host }.count }
        func count(path: String) -> Int { trace.filter { ($0.url.host ?? "") + $0.url.path == path }.count }

        func send(_ request: ReaderRequest) async throws -> Data {
            let key = (request.url.host ?? "") + request.url.path
            let (handler, off) = lock.withLock { () -> (Handler?, Bool) in
                log.append((Date().timeIntervalSince(start), request.url))
                return (routes[key], down)
            }
            if off { throw HTTPClient.Failure.offline }
            guard let handler else { throw HTTPClient.Failure.status(404) }
            return try await handler(request.url)
        }
    }

    static let gecko = "api.coingecko.com/api/v3/"
    static let gt = "api.geckoterminal.com/api/v2/"
    static let paprika = "api.coinpaprika.com/v1/"
    static let voltID = "volt-inu-2"
    static let voltToken = "0x7f792db54b0e580cdc755178443f0430cf799aca"
    static let pool = "0x00000000000000000000000000000000000000bb"

    /// As respostas da Volt Inu: o CoinGecko (grafico, preco e detalhe, com o comportamento pedido), a pool dela na
    /// Ethereum no GeckoTerminal e o USDT no CoinPaprika. Sem espera de relogio: a ordem das respostas sai dos portoes.
    static let weth = "eth_0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2"
    static let voltAsset = Asset(chainID: "ethereum", kind: .token(contract: voltToken), symbol: "VOLT", name: "Volt Inu", decimals: 18,
                                 coingeckoID: voltID, isStablecoin: false)

    /// `pools`: a lista de pools do GeckoTerminal (por padrao, a VOLT / WETH de 350 mil dolares).
    static func volt(_ net: Net, pools poolList: [String]? = nil,
                     gecko: @escaping @Sendable (URL) async throws -> Void = { _ in }) {
        let nowMs = Date().timeIntervalSince1970 * 1000
        let chart = Data(("{\"prices\":[" + (0..<288).map { "[\(nowMs - Double(287 - $0) * 300_000),\(0.0000012 + Double($0) * 1e-10)]" }
            .joined(separator: ",") + "]}").utf8)
        let price = Data(#"{"volt-inu-2":{"brl":0.0000013,"brl_24h_change":1.5,"usd":0.00000024,"usd_24h_change":1.5},"tether":{"brl":5.4,"brl_24h_change":0.01,"usd":1,"usd_24h_change":0.01}}"#.utf8)
        let details = Data(#"{"id":"volt-inu-2","market_data":{"current_price":{"brl":0.0000013},"market_cap":{"brl":70000000},"high_24h":{"brl":0.0000014},"low_24h":{"brl":0.0000012}}}"#.utf8)
        net.on(Self.gecko + "coins/\(voltID)/market_chart") { url in try await gecko(url); return chart }
        net.on(Self.gecko + "simple/price") { url in try await gecko(url); return price }
        net.on(Self.gecko + "coins/\(voltID)") { url in try await gecko(url); return details }
        let pools = Data(("{\"data\":[" + (poolList ?? [Self.poolJSON()]).joined(separator: ",") + "]}").utf8)
        net.on(gt + "networks/eth/tokens/\(voltToken)/pools") { _ in pools }
        let end = Date().timeIntervalSince1970
        let rows = (0..<96).map { "[\(Int(end) - $0 * 900),1,1,1,\(0.00000024 + Double($0) * 1e-10),10]" }
        let candles = Data(("{\"data\":{\"attributes\":{\"ohlcv_list\":[" + rows.joined(separator: ",") + "]}}}").utf8)
        net.on(gt + "networks/eth/pools/\(Self.pool)/ohlcv/minute") { _ in candles }
        let tether = Data(#"{"id":"usdt-tether","name":"Tether","symbol":"USDT","rank":3,"quotes":{"BRL":{"price":5.4,"percent_change_24h":0.01}}}"#.utf8)
        net.on(paprika + "tickers/usdt-tether") { _ in tether }
        net.on(paprika + "tickers") { _ in Data("[]".utf8) }
    }

    /// Uma pool da Volt no GeckoTerminal: o endereco, a liquidez informada, o preco da Volt em dolar e a outra ponta.
    static func poolJSON(address: String = pool, reserve: String = "350000", usd: String = "0.00000024", counter: String = weth) -> String {
        """
        {"attributes":{"address":"\(address)","reserve_in_usd":"\(reserve)","name":"VOLT / X",
        "base_token_price_usd":"\(usd)","quote_token_price_usd":"3000","price_change_percentage":{"h24":"-2.5"}},
        "relationships":{"base_token":{"data":{"id":"eth_\(voltToken)"}},
        "quote_token":{"data":{"id":"\(counter)"}},"dex":{"data":{"id":"uniswap_v2"}}}}
        """
    }

    /// A espera da reserva: a longa por padrao (a reserva so sai na falha ou na pausa), curta so no teste da corrida. O relogio
    /// do servico e sempre o de mentira, parado se o teste nao o avanca: com os tres alvos do Kit no mesmo processo, um teste
    /// levou 80 s de relogio de verdade, e a pausa de 20 s do CoinGecko acabava no meio dele (17/12/2026).
    /// O prazo de cada pedido, por padrao uma hora: o de 10 s, de relogio de verdade, vencia o CoinGecko preso no portao com a
    /// maquina carregada, e a reserva respondia no lugar dele (17/12/2026).
    static func service(_ net: Net, clock: MarketFallbackTests.Clock? = nil, hedge: TimeInterval = MarketService.unhurriedHedge,
                        deadline: TimeInterval? = 3600,
                        retryAfter: @escaping @Sendable (String) -> TimeInterval? = { _ in nil }) -> MarketService {
        let clock = clock ?? MarketFallbackTests.Clock()
        return MarketService(transport: net, now: { clock.now }, deadline: deadline, hedgeDelay: hedge, retryAfter: retryAfter)
    }

    /// O CoinGecko recusa um pedido qualquer com 429: a pausa comeca.
    static func refuse(_ service: MarketService) async {
        _ = try? await service.throughGecko { () async throws -> Data in throw HTTPClient.Failure.status(429) }
    }

    // MARK: A reserva junto

    @Test("CoinGecko lento: a reserva sai em 1,5 s (aqui 0,2) e ganha; o grafico e o preco da Volt chegam pela pool de DEX")
    func slowGeckoReserveWins() async throws {
        let net = Net(), held = MarketPauseAndLogosTests.Gate()
        // O CoinGecko nao responde ate o fim do teste (e o prazo aqui e de 5 minutos).
        Self.volt(net) { _ in await held.pass() }
        let service = Self.service(net, hedge: 0.2, deadline: 300)
        async let chart = service.chartSnapshot(id: Self.voltID, currency: "brl", range: .day)
        async let quote = service.pageQuote(id: Self.voltID, currency: "brl")
        // So a reserva que sai junto explica a resposta com o CoinGecko parado (o portao so abre no fim, e o prazo e de 5 min).
        let (snapshot, price) = try await (chart, quote)
        #expect(snapshot.source == .geckoTerminal && !snapshot.isStale && snapshot.points.count >= 96)
        // 0,00000024 dolar a 5,4 reais o USDT, e a variacao da pool (o token e a base dela).
        #expect(abs(price.quote.price - 0.00000024 * 5.4) < 1e-15)
        #expect(price.quote.change24h == -2.5)
        // O grafico e o preco pedem a mesma lista de pools: sai uma vez so.
        #expect(net.count(path: Self.gt + "networks/eth/tokens/\(Self.voltToken)/pools") == 1)
        await held.open()
    }

    @Test("CoinGecko de castigo: a reserva sai na hora, sem nenhum pedido ao CoinGecko")
    func pausedGeckoReserveAtOnce() async throws {
        let net = Net()
        Self.volt(net)
        let service = Self.service(net, hedge: 3600, deadline: 3600)
        await Self.refuse(service)
        let start = Date()
        let snapshot = try await service.chartSnapshot(id: Self.voltID, currency: "brl", range: .day)
        let price = try await service.pageQuote(id: Self.voltID, currency: "brl")
        // Com a espera da reserva em uma hora, so a saida na hora explica a resposta antes de 10 minutos (folga para a maquina
        // carregada: com os tres alvos do Kit e outro build juntos, um teste levou 71 s).
        #expect(Date().timeIntervalSince(start) < 600)
        #expect(snapshot.source == .geckoTerminal && price.quote.price > 0)
        #expect(net.count("api.coingecko.com") == 0)
    }

    @Test("O CoinGecko que responde rapido ganha, e a reserva nem sai")
    func fastGeckoNoReserve() async throws {
        let net = Net()
        Self.volt(net)
        let service = Self.service(net)
        let snapshot = try await service.chartSnapshot(id: Self.voltID, currency: "brl", range: .day)
        let price = try await service.pageQuote(id: Self.voltID, currency: "brl")
        #expect(snapshot.source == .coingecko && price.quote.price == 0.0000013)
        #expect(net.count("api.geckoterminal.com") == 0 && net.count("api.coinpaprika.com") == 0)
    }

    @Test("A reserva ganhou: a resposta do CoinGecko que chega depois fica no cache, e a proxima leitura e dele")
    func lateGeckoKeptAsCache() async throws {
        let net = Net(), gate = MarketPauseAndLogosTests.Gate(), later = MarketPauseAndLogosTests.Gate()
        // O primeiro grafico do CoinGecko espera o portao; os depois dele nao respondem ate o fim do teste: um grafico do
        // CoinGecko na segunda leitura so pode ser o primeiro, guardado.
        Self.volt(net) { url in
            guard url.path.hasSuffix("market_chart") else { return }
            if await gate.arrivals > 0 { await later.pass() } else { await gate.pass() }
        }
        let service = Self.service(net, hedge: 0.1)
        let first = try await service.chartSnapshot(id: Self.voltID, currency: "brl", range: .day)
        #expect(first.source == .geckoTerminal)
        await gate.open()
        var second = first
        for _ in 0..<1200 where second.source != .coingecko {
            try await Task.sleep(for: .milliseconds(100))
            second = try await service.chartSnapshot(id: Self.voltID, currency: "brl", range: .day)
        }
        #expect(second.source == .coingecko && !second.isStale)
        await later.open()
    }

    @Test("As duas falham: erro (a tela tenta de novo em 2, 5, 15 e dai a cada 30 s); a rede voltando, a proxima leitura chega")
    func bothFailThenRetry() async throws {
        let net = Net()
        Self.volt(net)
        net.offline = true
        let service = Self.service(net)
        await #expect(throws: (any Error).self) { try await service.chartSnapshot(id: Self.voltID, currency: "brl", range: .day) }
        await #expect(throws: (any Error).self) { try await service.pageQuote(id: Self.voltID, currency: "brl") }
        #expect(MarketService.pageRetryDelays == [2, 5, 15, 30])
        #expect((1...6).map { MarketService.pageRetryDelay(afterFailures: $0) } == [2, 5, 15, 30, 30, 30])
        #expect(MarketService.pageRetryDelay(afterFailures: 0) == 2)
        #expect(MarketService.pagePatience == 15)
        net.offline = false
        let snapshot = try await service.chartSnapshot(id: Self.voltID, currency: "brl", range: .day)
        #expect(snapshot.source == .coingecko && !snapshot.isStale)
    }

    @Test("Moeda sem reserva nenhuma (sem CoinPaprika e sem contrato): o CoinGecko sozinho, e o 429 sobe")
    func noReserveSurfacesError() async throws {
        let net = Net()
        net.on(Self.gecko + "simple/price", status: 429)
        let service = Self.service(net)
        await #expect(throws: HTTPClient.Failure.status(429)) { try await service.pageQuote(id: "moeda-sem-reserva", currency: "usd") }
        #expect(net.count("api.geckoterminal.com") == 0 && net.count("api.coinpaprika.com") == 0)
    }

    @Test("O preco da pool so serve a pagina: nunca entra nas cotacoes da carteira")
    func dexPriceStaysOnPage() async throws {
        let net = Net()
        Self.volt(net)
        let service = Self.service(net)
        await Self.refuse(service)
        let page = try await service.pageQuote(id: Self.voltID, currency: "brl")
        #expect(page.quote.price > 0)
        await #expect(throws: (any Error).self) { try await service.quotes(ids: [Self.voltID], currency: "brl") }
    }

    @Test("O preco da pool nunca chega as cotacoes da carteira: nem na pausa, nem como ultimo preco bom depois dela")
    func poolPriceNeverInWalletQuotes() async throws {
        let net = Net(), clock = MarketFallbackTests.Clock()
        Self.volt(net)
        let service = Self.service(net, clock: clock)
        await Self.refuse(service)
        // A pagina tem preco, e ele veio da pool (o CoinGecko de castigo nao recebeu nada).
        let page = try await service.pageQuote(id: Self.voltID, currency: "brl")
        #expect(abs(page.quote.price - 0.00000024 * 5.4) < 1e-15 && net.count("api.coingecko.com") == 0)
        // Na pausa, as cotacoes da carteira nao tem o que mostrar: a pool nao conta.
        await #expect(throws: (any Error).self) { try await service.datedQuotes(ids: [Self.voltID], currency: "brl") }
        await #expect(throws: (any Error).self) { try await service.quotes(ids: [Self.voltID], currency: "brl") }
        // Acabada a pausa, com o CoinGecko e o CoinPaprika fora: nem o "ultimo preco bom" e o da pool.
        clock.advance(21)
        net.on(Self.gecko + "simple/price", status: 500)
        net.on(Self.paprika + "tickers", status: 500)
        await #expect(throws: (any Error).self) { try await service.datedQuotes(ids: [Self.voltID], currency: "brl") }
        // Nem a memoria da pagina: o preco da pool nunca volta como "ultimo bom" na proxima abertura (B-L1).
        #expect(page.fromPool)
        #expect(await service.lastKnown(id: Self.voltID, currency: "brl") == nil)
    }

    // MARK: A pool de DEX confiavel (auditoria de 17/12/2026, B-L1, B-I2, B-I3)

    @Test("Pool com um token que alguem cunhou nao vale, por maior que seja a liquidez informada; a com WETH, menor, vale")
    func fakeCounterPoolRejected() async throws {
        let net = Net(), clock = MarketFallbackTests.Clock()
        let fake = "eth_0x00000000000000000000000000000000000bad01"
        Self.volt(net, pools: [
            Self.poolJSON(address: "0x00000000000000000000000000000000000000cc", reserve: "90000000", usd: "0.5", counter: fake),
            Self.poolJSON(reserve: "350000"),
        ])
        let service = Self.service(net, clock: clock)
        await Self.refuse(service)
        let page = try await service.pageQuote(id: Self.voltID, currency: "brl")
        #expect(page.fromPool && abs(page.quote.price - 0.00000024 * 5.4) < 1e-15)
        let chart = try await service.chartSnapshot(id: Self.voltID, currency: "brl", range: .day)
        #expect(chart.source == .geckoTerminal && net.count(path: Self.gt + "networks/eth/pools/0x00000000000000000000000000000000000000cc/ohlcv/minute") == 0)
        // So a pool falsa: nenhuma pool, nenhum preco, nenhum grafico.
        let alone = Net()
        Self.volt(alone, pools: [Self.poolJSON(reserve: "90000000", usd: "0.5", counter: fake)])
        let lonely = Self.service(alone, clock: MarketFallbackTests.Clock())
        await Self.refuse(lonely)
        await #expect(throws: (any Error).self) { try await lonely.pageQuote(id: Self.voltID, currency: "brl") }
        await #expect(throws: (any Error).self) { try await lonely.chartSnapshot(id: Self.voltID, currency: "brl", range: .day) }
        // A ponta que nao e da rede, ou a pool do token com ele mesmo, tambem nao.
        #expect(!MarketService.isTrustedCounter("bsc_0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2", network: "eth"))
        #expect(!MarketService.isTrustedCounter(nil, network: "eth"))
        #expect(MarketService.isTrustedCounter(Self.weth, network: "eth"))
        #expect(MarketService.isTrustedCounter("solana_so11111111111111111111111111111111111111112", network: "solana"))
    }

    @Test("A pool que se afasta mais de 20% do ultimo preco do CoinGecko nao vira o preco da moeda; sem referencia, vale")
    func poolFarFromReferenceRejected() async throws {
        let net = Net(), clock = MarketFallbackTests.Clock()
        // A pool diz 0,0000012 dolar: 6,48e-6 reais, cinco vezes o 1,3e-6 do CoinGecko.
        Self.volt(net, pools: [Self.poolJSON(usd: "0.0000012")])
        let service = Self.service(net, clock: clock)
        _ = try await service.quotes(ids: [Self.voltID], currency: "brl")
        clock.advance(31)
        await Self.refuse(service)
        await #expect(throws: (any Error).self) { try await service.pageQuote(id: Self.voltID, currency: "brl") }
        // Sem nenhum preco do CoinGecko ou do CoinPaprika guardado: a pool passa, com a fonte dita na tela.
        let fresh = Net()
        Self.volt(fresh, pools: [Self.poolJSON(usd: "0.0000012")])
        let other = Self.service(fresh, clock: MarketFallbackTests.Clock())
        await Self.refuse(other)
        let page = try await other.pageQuote(id: Self.voltID, currency: "brl")
        #expect(page.fromPool && abs(page.quote.price - 0.0000012 * 5.4) < 1e-13)
    }

    @Test("Preco da pool que nao e numero, zero ou absurdo nao chega a pagina")
    func poolPriceMustBeSane() async throws {
        for usd in ["NaN", "0", "1e300", "inf"] {
            let net = Net()
            Self.volt(net, pools: [Self.poolJSON(usd: usd)])
            let service = Self.service(net, clock: MarketFallbackTests.Clock())
            await Self.refuse(service)
            await #expect(throws: (any Error).self, "\(usd)") { try await service.pageQuote(id: Self.voltID, currency: "brl") }
        }
        // 1e300 dolar passa pela pool (finito) e estoura na conversao: o teto barra.
        let net = Net()
        Self.volt(net, pools: [Self.poolJSON(usd: "1e300")])
        let service = Self.service(net, clock: MarketFallbackTests.Clock())
        await #expect(throws: HTTPClient.Failure.invalidResponse) {
            try await service.dexQuote(Self.voltAsset, currency: "brl")
        }
    }

    @Test("A corrida: o prazo posto depois do fim sai cancelado, e so quem soltou a reserva diz que soltou (o CoinGecko lento)")
    func hedgeTimerAndReserveOnce() async throws {
        // O CoinGecko falhou cedo: a reserva saiu pela falha; o prazo que vence depois nao a solta de novo, e nao marca lento.
        let failed = HedgeRace<Int>(reserve: { 7 })
        let value = try await withCheckedThrowingContinuation { continuation in
            failed.install(continuation)
            failed.primaryFailed(HTTPClient.Failure.status(500))
        }
        #expect(value == 7 && !failed.startReserve())
        // O CoinGecko respondeu antes do prazo: o prazo posto depois do fim sai cancelado na hora, e a reserva nunca sai.
        let won = HedgeRace<Int>(reserve: { Issue.record("a reserva saiu"); return 0 })
        let first = try await withCheckedThrowingContinuation { continuation in
            won.install(continuation)
            won.win(3, fromPrimary: true)
        }
        let timer = Task<Void, Never> { try? await Task.sleep(for: .seconds(600)) }
        won.timer = timer
        #expect(first == 3 && timer.isCancelled && !won.startReserve())
        // O prazo de uma corrida em curso para com `stopTimer` (a saida do `hedged`, qualquer que seja).
        let running = HedgeRace<Int>(reserve: { 0 })
        let pending = Task<Void, Never> { try? await Task.sleep(for: .seconds(600)) }
        running.timer = pending
        #expect(!pending.isCancelled)
        running.stopTimer()
        #expect(pending.isCancelled)
        running.abandon()
    }

    @Test("O Retry-After e de cada cliente: o 429 de um nao pausa o Mercado de outro, e a lista de hosts tem teto")
    func retryAfterPerClient() throws {
        let one = HTTPClient(protocolClasses: nil), other = HTTPClient(protocolClasses: nil)
        let now = Date()
        let url = URL(string: "https://api.coingecko.com/api/v3/simple/price")!
        one.rateLimitHints.note(try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "60"])), now: now)
        #expect(other.rateLimitHints.retryAfter(host: "api.coingecko.com", now: now) == nil)
        #expect(one.rateLimitHints.retryAfter(host: "api.geckoterminal.com", now: now) == nil)
        #expect(one.rateLimitHints.retryAfter(host: "api.coingecko.com", now: now) == 60)
        // Um cabecalho de um dia vale 5 minutos; mais hosts que o teto, sai o que vence primeiro.
        let hints = RateLimitHints()
        hints.note(try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "86400"])), now: now)
        for index in 0..<RateLimitHints.capacity {
            let host = URL(string: "https://h\(index).example/x")!
            hints.note(try #require(HTTPURLResponse(url: host, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "\(10 + index)"])), now: now)
        }
        #expect(hints.retryAfter(host: "h0.example", now: now) == nil)
        #expect(hints.retryAfter(host: "api.coingecko.com", now: now) == RateLimitHints.ceiling)
        #expect(hints.retryAfter(host: "h\(RateLimitHints.capacity - 1).example", now: now) == TimeInterval(10 + RateLimitHints.capacity - 1))
    }

    // MARK: A pausa

    @Test("A pausa: 20 s, dobrando ate 2 minutos; a resposta boa zera")
    func boundedPause() async throws {
        let net = Net(), clock = MarketFallbackTests.Clock()
        let service = Self.service(net, clock: clock)
        var seen: [TimeInterval] = []
        for _ in 0..<6 {
            await Self.refuse(service)
            let until = try #require(await service.geckoPaused())
            seen.append(until.timeIntervalSince(clock.now))
            clock.advance(until.timeIntervalSince(clock.now) + 1)
        }
        #expect(seen == [20, 40, 80, 120, 120, 120])
        _ = try await service.throughGecko { () async throws -> Data in Data() }
        #expect(await service.geckoPaused() == nil)
        await Self.refuse(service)
        #expect(await service.geckoPaused() == clock.now.addingTimeInterval(20))
    }

    @Test("Com Retry-After vale o que o CoinGecko pediu, ate 5 minutos")
    func retryAfterHonoured() async throws {
        let told = Told()
        let net = Net(), clock = MarketFallbackTests.Clock()
        let service = Self.service(net, clock: clock) { host in host == "api.coingecko.com" ? told.value : nil }
        told.value = 45
        await Self.refuse(service)
        #expect(await service.geckoPaused() == clock.now.addingTimeInterval(45))
        clock.advance(46)
        told.value = 9999
        await Self.refuse(service)
        #expect(await service.geckoPaused() == clock.now.addingTimeInterval(300))
        clock.advance(301)
        told.value = nil
        await Self.refuse(service)
        // Sem o cabecalho, a conta de sempre (a terceira recusa seguida).
        #expect(await service.geckoPaused() == clock.now.addingTimeInterval(80))
    }

    final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: TimeInterval?
        var value: TimeInterval? {
            get { lock.withLock { seconds } }
            set { lock.withLock { seconds = newValue } }
        }
    }

    @Test("Retry-After: segundos ou data HTTP, lido uma vez, so de um 429")
    func retryAfterHeader() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(RateLimitHints.seconds("120", now: now) == 120)
        #expect(RateLimitHints.seconds(" 7 ", now: now) == 7)
        #expect(RateLimitHints.seconds("-3", now: now) == nil)
        #expect(RateLimitHints.seconds("amanha", now: now) == nil)
        let date = Date(timeIntervalSince1970: 1_800_000_090)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        #expect(RateLimitHints.seconds(formatter.string(from: date), now: now) == 90)

        let hints = RateLimitHints()
        let url = URL(string: "https://api.coingecko.com/api/v3/simple/price")!
        hints.note(try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Retry-After": "60"])), now: now)
        #expect(hints.retryAfter(host: "api.coingecko.com", now: now) == nil)
        hints.note(try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["retry-after": "60"])), now: now)
        #expect(hints.retryAfter(host: "api.coingecko.com", now: now.addingTimeInterval(10)) == 50)
        #expect(hints.retryAfter(host: "api.coingecko.com", now: now) == nil)
    }

    @Test("Acabada a pausa, um pedido so (a sonda) vai ao CoinGecko; os outros vao a reserva ate a resposta dela")
    func singleProbeAfterPause() async throws {
        let net = Net(), clock = MarketFallbackTests.Clock(), gate = MarketPauseAndLogosTests.Gate()
        Self.volt(net) { _ in await gate.pass() }
        let service = Self.service(net, clock: clock)
        await Self.refuse(service)
        clock.advance(21)
        // A sonda (o grafico) fica no ar ate o portao abrir; o preco pedido nesse meio vai a reserva, sem tocar no CoinGecko.
        let probe = Task { try await service.chartSnapshot(id: Self.voltID, currency: "brl", range: .day) }
        await gate.arrived()
        let quote = try await service.pageQuote(id: Self.voltID, currency: "brl")
        #expect(quote.quote.change24h == -2.5)
        #expect(net.count("api.coingecko.com") == 1)
        await gate.open()
        let chart = try await probe.value
        #expect(chart.source == .coingecko)
        #expect(await service.geckoPaused() == nil)
    }

    // MARK: A primeira pintura e a memoria

    @Test("Primeira pintura: um pedido so ao CoinGecko (o grafico do dia); o detalhe sai depois dele, e o preco da lista nao pede nada")
    func firstPaintRequestCount() async throws {
        let net = Net(), gate = MarketPauseAndLogosTests.Gate()
        Self.volt(net) { url in if url.path.hasSuffix("market_chart") { await gate.pass() } }
        let service = Self.service(net)
        // A tela abre o grafico e o detalhe juntos; o preco espera a primeira leitura do grafico (`MarketChartSection.live`).
        let chart = Task { try await service.chartSnapshot(id: Self.voltID, currency: "brl", range: .day) }
        await gate.arrived()
        let facts = Task { try await service.coinDetails(id: Self.voltID, currency: "brl") }
        try await Task.sleep(for: .milliseconds(200))
        // O grafico no ar: o detalhe espera por ele.
        #expect(net.trace.filter { $0.url.host == "api.coingecko.com" }.map(\.url.path) == ["/api/v3/coins/\(Self.voltID)/market_chart"])
        await gate.open()
        #expect(try await chart.value.source == .coingecko)
        _ = try await service.pageQuote(id: Self.voltID, currency: "brl")
        _ = try await facts.value
        let gecko = net.trace.filter { $0.url.host == "api.coingecko.com" }.map(\.url.path)
        #expect(gecko.sorted() == ["/api/v3/coins/\(Self.voltID)", "/api/v3/coins/\(Self.voltID)/market_chart", "/api/v3/simple/price"])
        #expect(net.count("api.geckoterminal.com") == 0)
    }

    @Test("Moeda da lista do Mercado: o preco da pagina vem da lista, sem pedido; e a lista espera a pagina aberta")
    func listedCoinNoQuoteCallAndListYields() async throws {
        let fake = MarketFallbackTests.Fake(), clock = MarketFallbackTests.Clock()
        try fake.on(Self.gecko + "coins/markets", fixture: "gecko-markets")
        let service = MarketService(transport: fake, now: { clock.now })
        let list = try await service.marketSnapshot(currency: "brl")
        let coin = try #require(list.coins.first)
        let before = fake.requests.count
        let quote = try await service.pageQuote(id: coin.id, currency: "brl")
        #expect(quote.quote.price == coin.price && fake.requests.count == before)
        // A lista venceu (30 s), mas a pagina pediu ha pouco: a lista fica com a que tem, sem gastar a cota da pagina.
        clock.advance(10)
        _ = try? await service.pageQuote(id: coin.id, currency: "brl")
        let afterPage = fake.requests.count
        clock.advance(19)
        let held = try await service.marketSnapshot(currency: "brl")
        #expect(held.fetchedAt == list.fetchedAt && fake.requests.count == afterPage)
        // A pagina fechou (20 s sem pedir nada): a lista volta a pedir.
        clock.advance(21)
        _ = try await service.marketSnapshot(currency: "brl")
        #expect(fake.count("api.coingecko.com") > 0 && fake.requests.count == afterPage + 1)
    }

    @Test("O bitcoin nas tres moedas do app sai num pedido so")
    func companionCurrencies() async throws {
        let net = Net()
        net.on(Self.gecko + "simple/price") { _ in
            Data(#"{"bitcoin":{"brl":540000,"brl_24h_change":1,"usd":100000,"usd_24h_change":1,"eur":92000,"eur_24h_change":1}}"#.utf8)
        }
        let service = Self.service(net)
        #expect(try await service.quotes(ids: ["bitcoin"], currency: "usd")["bitcoin"]?.price == 100000)
        #expect(try await service.quotes(ids: ["bitcoin"], currency: "eur")["bitcoin"]?.price == 92000)
        #expect(try await service.quotes(ids: ["bitcoin"], currency: "brl")["bitcoin"]?.price == 540000)
        #expect(net.count("api.coingecko.com") == 1)
        let query = try #require(net.trace.first.flatMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems })
        #expect(query.first { $0.name == "vs_currencies" }?.value == "usd,brl,eur")
    }

    @Test("A memoria da pagina: o ultimo preco e grafico bons voltam na hora, mesmo com as fontes fora")
    func lastKnownPaints() async throws {
        let net = Net(), clock = MarketFallbackTests.Clock()
        Self.volt(net)
        let service = Self.service(net, clock: clock)
        #expect(await service.lastKnown(id: Self.voltID, currency: "brl") == nil)
        _ = try await service.chartSnapshot(id: Self.voltID, currency: "brl", range: .day)
        _ = try await service.pageQuote(id: Self.voltID, currency: "brl")
        net.offline = true
        clock.advance(3600)
        let memory = try #require(await service.lastKnown(id: Self.voltID, currency: "brl"))
        #expect(memory.quote?.price == 0.0000013)
        #expect(memory.day.count == MarketPageMemory.maxPoints && memory.day.last?.price == 0.0000012 + 287 * 1e-10)
        // Outra moeda da tela (o dolar), nada; um dia depois, nada (o numero velho engana mais do que ajuda).
        #expect(await service.lastKnown(id: Self.voltID, currency: "usd") == nil)
        clock.advance(LastKnownQuotes.maxAge)
        #expect(await service.lastKnown(id: Self.voltID, currency: "brl") == nil)
    }

    @Test("A memoria tem teto: 40 moedas, sai a usada ha mais tempo; ida e volta pelo arquivo cifrado da carteira")
    func memoryBounded() throws {
        var memory = MarketPageMemory()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<45 {
            memory.record(quote: DatedQuote(quote: Quote(price: Double(index + 1), change24h: nil), fetchedAt: start),
                          key: "moeda-\(index):brl", now: start.addingTimeInterval(Double(index)))
        }
        #expect(memory.entries.count == MarketPageMemory.capacity)
        #expect(memory.entries["moeda-0:brl"] == nil && memory.entries["moeda-4:brl"] == nil && memory.entries["moeda-5:brl"] != nil)
        // Preco invalido nao entra; o mais velho nao passa por cima do mais novo.
        memory.record(quote: DatedQuote(quote: Quote(price: .nan, change24h: nil), fetchedAt: start), key: "x:brl", now: start)
        #expect(memory.entries["x:brl"] == nil)
        memory.record(quote: DatedQuote(quote: Quote(price: 99, change24h: nil), fetchedAt: start.addingTimeInterval(-60)),
                      key: "moeda-44:brl", now: start.addingTimeInterval(50))
        #expect(memory.entries["moeda-44:brl"]?.quote?.price == 45)

        let points = (0..<500).map { PricePoint(time: start.addingTimeInterval(Double($0) * 60), price: Double($0 + 1)) }
        memory.record(day: points, at: start, key: "moeda-44:brl", now: start.addingTimeInterval(60))
        let day = try #require(memory.entries["moeda-44:brl"]?.day)
        #expect(day.count == MarketPageMemory.maxPoints && day.first == points.first && day.last == points.last)

        let data = try JSONEncoder().encode(memory)
        let back = try JSONDecoder().decode(MarketPageMemory.self, from: data)
        var restored = MarketPageMemory()
        restored.merge(back, now: start)
        #expect(restored == memory)
    }

    @Test("Grafico pelo contrato vindo da pool de DEX: nunca volta da memoria da pagina (B-L1)")
    func contractPoolDayNotRemembered() async throws {
        let fake = MarketFallbackTests.Fake(), clock = MarketFallbackTests.Clock()
        var routes = 0
        try MarketFallbackTests.dexRoutes(fake, clock, pools: &routes)
        let service = MarketService(transport: fake, now: { clock.now })
        let chart = try await service.tokenChart(MarketFallbackTests.volt, currency: "usd", range: .day)
        #expect(chart.pool != nil)
        #expect(await service.lastKnown(contract: MarketFallbackTests.volt, currency: "usd") == nil)
    }
}
