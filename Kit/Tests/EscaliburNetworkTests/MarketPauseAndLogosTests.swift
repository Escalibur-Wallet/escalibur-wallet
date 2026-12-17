import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// O Mercado e as logos (pedido do dono, 14/12/2026: "Nao foi possivel carregar mais dados desta moeda agora", moedas lentas e
/// logos nas letras na busca): a pausa do CoinGecko que so a resposta de um pedido de depois da recusa zera, o grafico pedido
/// uma vez so, o recuo das logos que cresce, a logo da busca guardada so dos hosts de imagem do CoinGecko, e a logo da moeda
/// confirmada pelas duas fontes na busca da troca (a SHIB da BNB Chain).
@Suite("Mercado: pausa do CoinGecko, grafico em dobro e logos")
struct MarketPauseAndLogosTests {
    /// Rede de mentira por host e caminho, com resposta que pode esperar (`Gate`); registra o que saiu.
    final class Transport: ReaderTransport, @unchecked Sendable {
        typealias Handler = @Sendable (URL) async throws -> Data
        private let lock = NSLock()
        private var routes: [String: Handler] = [:]
        private var log: [URL] = []

        func on(_ key: String, _ handler: @escaping Handler) { lock.withLock { routes[key] = handler } }
        func on(_ key: String, status: Int) { on(key) { _ in throw HTTPClient.Failure.status(status) } }
        var requests: [URL] { lock.withLock { log } }
        func count(_ path: String) -> Int { requests.filter { ($0.host ?? "") + $0.path == path }.count }

        func send(_ request: ReaderRequest) async throws -> Data {
            let key = (request.url.host ?? "") + request.url.path
            let handler: Handler? = lock.withLock {
                log.append(request.url)
                return routes[key]
            }
            guard let handler else { throw HTTPClient.Failure.status(404) }
            return try await handler(request.url)
        }
    }

    /// Segura a resposta ate o teste abrir, e avisa quando o pedido chegou.
    actor Gate {
        private var opened = false
        private(set) var arrivals = 0
        private var held: [CheckedContinuation<Void, Never>] = []
        private var watchers: [CheckedContinuation<Void, Never>] = []

        func pass() async {
            arrivals += 1
            watchers.forEach { $0.resume() }
            watchers = []
            if opened { return }
            await withCheckedContinuation { held.append($0) }
        }

        func arrived() async {
            if arrivals > 0 { return }
            await withCheckedContinuation { watchers.append($0) }
        }

        func open() {
            opened = true
            held.forEach { $0.resume() }
            held = []
        }
    }

    static let gecko = "api.coingecko.com/api/v3/"

    /// O teto do pedido que o teste segura no `Gate`. Com o de sempre (10 s de relogio de verdade), a suite inteira com a
    /// maquina carregada passava dos 10 s entre o pedido chegar e o teste abrir: o pedido segurado dava `timeout`, ia para a
    /// reserva do CoinPaprika, que este transporte nao tem, e o teste caia com `.status(404)`.
    static let held: TimeInterval = 3600

    // MARK: A pausa do CoinGecko

    @Test("A resposta boa de um pedido que saiu antes do 429 nao zera a pausa; a de um pedido de depois dela, sim")
    func staleSuccessKeepsPause() async throws {
        let transport = Transport(), clock = MarketFallbackTests.Clock(), gate = Gate()
        let markets = try MarketFallbackTests.fixture("gecko-markets")
        transport.on(Self.gecko + "coins/markets") { _ in
            await gate.pass()
            return markets
        }
        transport.on(Self.gecko + "simple/price", status: 429)
        let service = MarketService(transport: transport, now: { clock.now }, deadline: Self.held)

        // A lista sai e fica esperando a resposta; no meio, a cotacao ganha 429 e poe o CoinGecko de castigo.
        let slow = Task { try await service.marketSnapshot(currency: "brl") }
        await gate.arrived()
        _ = try? await service.quotes(ids: ["bitcoin"], currency: "brl")
        let paused = clock.now.addingTimeInterval(20)
        #expect(await service.geckoPaused() == paused)

        // A lista chega boa depois do 429: vale, mas a pausa continua.
        await gate.open()
        let snapshot = try await slow.value
        #expect(snapshot.source == .coingecko)
        #expect(await service.geckoPaused() == paused)

        // Na pausa, nada vai ao CoinGecko.
        clock.advance(10)
        let before = transport.count("api.coingecko.com/api/v3/coins/markets")
        _ = try? await service.quotes(ids: ["dogecoin"], currency: "brl")
        _ = try? await service.chartSnapshot(id: "foo-coin", currency: "brl", range: .week)
        #expect(transport.count("api.coingecko.com/api/v3/coins/markets") == before)
        #expect(transport.count("api.coingecko.com/api/v3/simple/price") == 1)

        // Passada a pausa (e os 20 s em que a lista espera a pagina que pediu o grafico), a lista pedida de novo sai depois da
        // recusa: a resposta boa zera.
        clock.advance(21)
        let fresh = try await service.marketSnapshot(currency: "brl")
        #expect(fresh.source == .coingecko)
        #expect(await service.geckoPaused() == nil)
    }

    @Test("O detalhe que pede o grafico do dia la dentro: o 429 de dentro fica, mesmo com o detalhe chegando bom")
    func nestedSuccessKeepsPause() async throws {
        let transport = Transport(), clock = MarketFallbackTests.Clock()
        // Sem `current_price` no detalhe: o preco vem do `simple/price`, e a faixa do dia do grafico, que ganha 429.
        let coin = Data(#"{"id":"foo-coin","symbol":"foo","name":"Foo","market_data":{"market_cap":{"brl":1000},"total_volume":{"brl":10}}}"#.utf8)
        let price = Data(#"{"foo-coin":{"brl":2.5,"brl_24h_change":1.0}}"#.utf8)
        transport.on(Self.gecko + "coins/foo-coin") { _ in coin }
        transport.on(Self.gecko + "simple/price") { _ in price }
        transport.on(Self.gecko + "coins/foo-coin/market_chart", status: 429)
        let service = MarketService(transport: transport, now: { clock.now })

        let details = try await service.coinDetails(id: "foo-coin", currency: "brl")
        #expect(details.source == .coingecko && details.price == 2.5 && details.high24h == nil)
        #expect(await service.geckoPaused() == clock.now.addingTimeInterval(20))
    }

    @Test("A pausa vale para quem pede por fora (`throughGecko`): na pausa, 429 sem pedido; um 429 de la poe de castigo")
    func throughGeckoSharesPause() async throws {
        let transport = Transport(), clock = MarketFallbackTests.Clock()
        let service = MarketService(transport: transport, now: { clock.now })
        await #expect(throws: HTTPClient.Failure.self) {
            try await service.throughGecko { () async throws -> Data in throw HTTPClient.Failure.status(429) }
        }
        #expect(await service.geckoPaused() == clock.now.addingTimeInterval(20))
        let ran = Counter()
        await #expect(throws: HTTPClient.Failure.self) {
            try await service.throughGecko { () async throws -> Data in ran.add(); return Data() }
        }
        #expect(ran.value == 0)
        clock.advance(21)
        _ = try await service.throughGecko { () async throws -> Data in ran.add(); return Data() }
        #expect(ran.value == 1)
        #expect(await service.geckoPaused() == nil)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func add() { lock.withLock { count += 1 } }
    }

    // MARK: O grafico em dobro

    @Test("O mesmo grafico pedido duas vezes ao mesmo tempo sai uma vez so")
    func chartRequestedOnce() async throws {
        let transport = Transport(), clock = MarketFallbackTests.Clock(), gate = Gate()
        let start = clock.now.timeIntervalSince1970 * 1000
        let chart = Data(#"{"prices":[[\#(start - 3_600_000),1.0],[\#(start),2.0]]}"#.utf8)
        transport.on(Self.gecko + "coins/bitcoin/market_chart") { _ in
            await gate.pass()
            return chart
        }
        let service = MarketService(transport: transport, now: { clock.now }, deadline: Self.held)
        let first = Task { try await service.chartSnapshot(id: "bitcoin", currency: "brl", range: .day) }
        await gate.arrived()
        let second = Task { try await service.chartSnapshot(id: "bitcoin", currency: "brl", range: .day) }
        try await Task.sleep(for: .milliseconds(200))
        await gate.open()
        let a = try await first.value
        let b = try await second.value
        #expect(a == b && a.points.count == 2 && a.source == .coingecko)
        #expect(transport.count("api.coingecko.com/api/v3/coins/bitcoin/market_chart") == 1)
        #expect(await gate.arrivals == 1)
    }

    // MARK: O recuo das logos

    @Test("Logo que nao respondeu: 20 s, depois 60 s, depois 5 min")
    func logoRetryGrows() {
        #expect(ImageLoader.retryDelay(afterFailures: 1) == 20)
        #expect(ImageLoader.retryDelay(afterFailures: 2) == 60)
        #expect(ImageLoader.retryDelay(afterFailures: 3) == 300)
        #expect(ImageLoader.retryDelay(afterFailures: 9) == 300)
        #expect(ImageLoader.retryDelay(afterFailures: 0) == 20)
    }

    // MARK: A logo da busca

    @Test("A logo da busca: so dos hosts de imagem do CoinGecko, so com o id do CoinGecko, sem trocar a da lista")
    func rememberImage() async throws {
        let transport = Transport(), clock = MarketFallbackTests.Clock()
        let service = MarketService(transport: transport, now: { clock.now })
        let good = URL(string: "https://coin-images.coingecko.com/coins/images/11939/large/shiba.png")!
        await service.rememberImage(id: "shiba-inu", url: good)
        #expect(await service.imageURL(id: "shiba-inu") == good)
        // A segunda resposta nao troca a primeira.
        await service.rememberImage(id: "shiba-inu", url: URL(string: "https://assets.coingecko.com/coins/images/1/large/other.png")!)
        #expect(await service.imageURL(id: "shiba-inu") == good)

        // Outro host (nem a logo da Trust Wallet, que o `ImageLoader` aceita para token por contrato), ou sem HTTPS: fora.
        for bad in ["https://evil.example.com/coins/images/1/large/x.png",
                    "https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/ethereum/assets/0x95aD61b0a150d79219dCF64E1E6Cc01f0B64C4cE/logo.png",
                    "http://coin-images.coingecko.com/coins/images/1/large/x.png"] {
            await service.rememberImage(id: "foo-coin", url: URL(string: bad)!)
            #expect(await service.imageURL(id: "foo-coin") == nil, "\(bad)")
        }
        // Id fora do formato do CoinGecko (o do CoinPaprika, maiuscula, espaco, vazio): fora.
        for id in ["paprika:shib-shiba-inu", "Foo", "foo coin", "", "../foo"] {
            await service.rememberImage(id: id, url: good)
            #expect(await service.imageURL(id: id) == nil, "\(id)")
        }

        // A da lista de mercado nunca e trocada pela da busca.
        transport.on("api.coingecko.com/api/v3/coins/markets") { _ in try MarketFallbackTests.fixture("gecko-markets") }
        let list = try await service.marketSnapshot(currency: "brl")
        let bitcoin = try #require(list.coins.first { $0.id == "bitcoin" }?.imageURL)
        await service.rememberImage(id: "bitcoin", url: URL(string: "https://coin-images.coingecko.com/coins/images/9/large/other.png")!)
        #expect(await service.imageURL(id: "bitcoin") == bitcoin)

        // A busca sem logo (a lista de dentro do app, o CoinPaprika) recebe a conhecida pelo id; a do CoinPaprika, nunca.
        let found = await service.rememberingImages([
            CoinSearchResult(id: "shiba-inu", symbol: "SHIB", name: "Shiba Inu", rank: 20, image: nil),
            CoinSearchResult(id: "paprika:shib-shiba-inu", symbol: "SHIB", name: "Shiba Inu", rank: 20, image: nil),
            CoinSearchResult(id: "bonk", symbol: "BONK", name: "Bonk", rank: 60,
                             image: URL(string: "https://coin-images.coingecko.com/coins/images/28600/large/bonk.jpg")!),
        ])
        #expect(found.map(\.image) == [good, nil, URL(string: "https://coin-images.coingecko.com/coins/images/28600/large/bonk.jpg")!])
        #expect(await service.imageURL(id: "bonk") == found[2].image)
    }

    // MARK: A logo da moeda confirmada pelas duas fontes (a SHIB da BNB Chain)

    static let pegSHIB = "0x2859e4544c4bb03966803b044a93563bd2d0dd4d"

    static func token(_ chainID: String, _ contract: String, _ symbol: String, _ name: String) -> Asset {
        Asset(chainID: chainID, kind: .token(contract: contract), symbol: symbol, name: name, decimals: 0, coingeckoID: nil,
              isStablecoin: false, origin: .discovered)
    }

    @Test("A Binance-Peg SHIB confirmada pelas duas fontes: a logo embarcada da SHIB; sem a confirmacao, as letras, como antes")
    func confirmedParentLogo() throws {
        let list = try TokenOfflineAndPriceTests.catalog()
        let memory = ContractReadingMemory()
        let shib = Self.token("bnb", Self.pegSHIB, "SHIB", "Shiba Inu")
        // O diagnostico: a lista embarcada nao reconhece o contrato (a versao de ponte tem o simbolo protegido de outro id).
        #expect(list.coinID(for: shib) == nil)
        // Sem a moeda confirmada: nada muda.
        #expect(TokenLogoPolicy.logoID(for: shib, catalog: list, memory: memory) == nil)
        #expect(TokenLogoPolicy.source(for: shib, catalog: list, memory: memory) { _ in true } == .letters)
        // Com ela: a logo da SHIB, so a embarcada (sem o arquivo, as letras: a baixada sairia pelo contrato da versao de ponte).
        #expect(TokenLogoPolicy.logoID(for: shib, catalog: list, memory: memory, tiedCoinID: "shiba-inu") == "shiba-inu")
        #expect(TokenLogoPolicy.source(for: shib, catalog: list, memory: memory, tiedCoinID: "shiba-inu") { $0 == "shiba-inu" }
                == .bundled("shiba-inu"))
        #expect(TokenLogoPolicy.source(for: shib, catalog: list, memory: memory, tiedCoinID: "shiba-inu") { _ in false } == .letters)
        // Sem a lista embarcada: nada.
        #expect(TokenLogoPolicy.logoID(for: shib, catalog: nil, memory: memory, tiedCoinID: "shiba-inu") == nil)
    }

    @Test("A moeda confirmada nao passa por cima de nenhuma trava: suspeito, alto risco, imitacao, isca, id ruim")
    func confirmedParentKeepsChecks() throws {
        let list = try TokenOfflineAndPriceTests.catalog()
        let memory = ContractReadingMemory()
        let shib = Self.token("bnb", Self.pegSHIB, "SHIB", "Shiba Inu")
        // Marcado suspeito.
        #expect(TokenLogoPolicy.logoID(for: shib, catalog: list, suspicious: true, memory: memory, tiedCoinID: "shiba-inu") == nil)
        // Alto risco no leitor de contrato.
        let risky = ContractReadingMemory()
        _ = risky.record(shib.id, ContractRisk(findings: [.selfDestruct], subject: .token(listed: false)))
        #expect(TokenLogoPolicy.logoID(for: shib, catalog: list, memory: risky, tiedCoinID: "shiba-inu") == nil)
        #expect(TokenLogoPolicy.source(for: shib, catalog: list, memory: risky, tiedCoinID: "shiba-inu") { _ in true } == .letters)
        // Imitando uma moeda protegida nesta rede (USDT, BNB), mesmo com a "confirmacao".
        for (symbol, name) in [("USDT", "Tether USD"), ("BNB", "BNB"), ("USDC", "Shiba Inu")] {
            let imitation = Self.token("bnb", Self.pegSHIB, symbol, name)
            #expect(TokenLogoPolicy.logoID(for: imitation, catalog: list, memory: memory, tiedCoinID: "shiba-inu") == nil, "\(symbol)")
        }
        // Link ou isca no nome.
        for name in ["Shiba Inu claim at shib.io", "Shiba Inu airdrop"] {
            let bait = Self.token("bnb", Self.pegSHIB, "SHIB", name)
            #expect(TokenLogoPolicy.logoID(for: bait, catalog: list, memory: memory, tiedCoinID: "shiba-inu") == nil, "\(name)")
        }
        // Id fora do formato, ou de moeda que a lista embarcada nao tem.
        for id in ["paprika:shib-shiba-inu", "Shiba-Inu", "", "moeda-que-nao-existe-na-lista-0"] {
            #expect(TokenLogoPolicy.logoID(for: shib, catalog: list, memory: memory, tiedCoinID: id) == nil, "\(id)")
        }
        // A nativa nao e token: nada.
        let native = Asset.native(Chain.find("bnb")!)
        #expect(TokenLogoPolicy.logoID(for: native, catalog: list, memory: memory, tiedCoinID: "binancecoin") == nil)
        // O contrato que a lista embarcada reconhece continua com o id dela, nunca com o confirmado.
        let tiger = Self.token("bnb", "0xf8584516b7d2c156c763c874d6813e06b57e4cb5", "BNBTIGER", "BNB Tiger Inu")
        #expect(TokenLogoPolicy.logoID(for: tiger, catalog: list, memory: memory, tiedCoinID: "shiba-inu") == "bnb-tiger-inu")
    }

    @Test("D9: a linha do contrato colado so leva a logo pela regra inteira de TokenLogoPolicy (alto risco e isca: as letras)")
    func contractRowLogo() throws {
        let list = try TokenOfflineAndPriceTests.catalog()
        let memory = ContractReadingMemory()
        let tiger = Self.token("bnb", "0xf8584516b7d2c156c763c874d6813e06b57e4cb5", "BNBTIGER", "BNB Tiger Inu")
        func match(_ asset: Asset, _ source: ContractLookup.Match.Source = .held, coinID: String? = "bnb-tiger-inu",
                   imitates: Bool = false) -> ContractLookup.Match {
            ContractLookup.Match(source: source, asset: asset, chains: [asset.chain!], kind: asset.kind, coinID: coinID, imitates: imitates)
        }
        // A lista embarcada reconhece o contrato, nada de risco: a logo da moeda.
        #expect(match(tiger).logoID(list: list, memory: memory) == "bnb-tiger-inu")
        #expect(match(tiger, .catalog).logoID(list: list, memory: memory) == "bnb-tiger-inu")
        // Alto risco ja visto no leitor de contrato: as letras (antes a linha mostrava a logo).
        let risky = ContractReadingMemory()
        _ = risky.record(tiger.id, ContractRisk(findings: [.selfDestruct], subject: .token(listed: false)))
        #expect(match(tiger).logoID(list: list, memory: risky) == nil)
        // Isca ou link no nome (`TokenSafety.reasons`), sem ser imitacao: as letras.
        let bait = Self.token("bnb", "0xf8584516b7d2c156c763c874d6813e06b57e4cb5", "BNBTIGER", "BNB Tiger airdrop")
        #expect(match(bait).logoID(list: list, memory: memory) == nil)
        // Imitacao, id que a lista nao confirma neste contrato, sem lista, e a da lista verificada (que tem a propria logo): nil.
        #expect(match(tiger, imitates: true).logoID(list: list, memory: memory) == nil)
        #expect(match(tiger, coinID: "bnbtiger").logoID(list: list, memory: memory) == nil)
        #expect(match(tiger).logoID(list: nil, memory: memory) == nil)
        #expect(match(tiger, .listed).logoID(list: list, memory: memory) == nil)
    }
}
