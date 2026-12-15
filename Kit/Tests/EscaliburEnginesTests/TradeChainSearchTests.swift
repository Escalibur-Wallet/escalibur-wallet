@testable import EscaliburChains
import EscaliburCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// As respostas do CoinGecko e do CoinPaprika por endereco exato; o resto responde 429, como o limite por IP. Conta os pedidos.
final class TradeChainSearchStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var answers: [String: Data] = [:]
    nonisolated(unsafe) private static var asked: [String] = []
    private static let lock = NSLock()

    static func set(_ values: [String: Data]) { lock.withLock { answers = values; asked = [] } }
    static var requests: [String] { lock.withLock { asked } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        let body = Self.lock.withLock { () -> Data? in
            Self.asked.append(url.absoluteString)
            return Self.answers[url.absoluteString]
        }
        let response = HTTPURLResponse(url: url, statusCode: body == nil ? 429 : 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: body ?? Data())
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// A busca da troca na rede da venda (bug do dono de 10/12/2026: USDT na BEP-20, busca "Shiba", so aparecia a SHIB da
/// Ethereum). As respostas reais gravadas da SHIB nas duas fontes (App/EscaliburWalletUITests/Fixtures/rede-gravada, as
/// mesmas do teste de interface de Receber) e a lista do CoinGecko que vai dentro do app.
@Suite("Troca: a moeda pesquisada na rede da venda", .serialized)
struct TradeChainSearchTests {
    static let ethereum = Chain.find("ethereum")!
    static let bnb = Chain.find("bnb")!
    static let base = Chain.find("base")!
    static let solana = Chain.find("solana")!
    static let one = "0x1111111111111111111111111111111111111111"
    static let two = "0x2222222222222222222222222222222222222222"
    /// A SHIB na BNB Chain (Binance-Peg), como o CoinPaprika lista na propria SHIB e o CoinGecko lista a parte.
    static let pegSHIB = "0x2859e4544c4bb03966803b044a93563bd2d0dd4d"

    static let root = URL(fileURLWithPath: caminhoNoAparelho(#filePath)).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    static func recorded(_ name: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent("App/EscaliburWalletUITests/Fixtures/rede-gravada/\(name)"))
    }

    static func catalog() throws -> CoinList {
        try CoinList(data: Data(contentsOf: root.appendingPathComponent("App/EscaliburWallet/Resources/catalogo-moedas.json")))
    }

    /// Os mesmos enderecos do `RecordedNetwork` do app (DebugDemo.swift).
    static func shibAnswers() throws -> [String: Data] {
        [
            "https://api.coingecko.com/api/v3/coins/shiba-inu?localization=false&tickers=false&market_data=false&community_data=false&developer_data=false&sparkline=false":
                try recorded("coingecko-moeda-shiba-inu.json"),
            "https://api.coinpaprika.com/v1/search/?q=SHIB&c=currencies&limit=20": try recorded("coinpaprika-busca-shib.json"),
            "https://api.coinpaprika.com/v1/coins/shib-shiba-inu": try recorded("coinpaprika-moeda-shib-shiba-inu.json"),
        ]
    }

    static var client: HTTPClient {
        HTTPClient(protocolClasses: [TradeChainSearchStub.self], allowedHosts: ["api.coingecko.com", "api.coinpaprika.com"])
    }

    static func coin(_ id: String, _ networks: [CatalogCoin.Network], symbol: String = "FOO", name: String = "Foo", notice: Bool = false) -> CatalogCoin {
        CatalogCoin(id: id, symbol: symbol, name: name, networks: networks, hasNotice: notice)
    }

    /// (g) Texto sem nada local: a busca de fora sai sozinha, como antes de 10/12/2026, e os resultados dela continuam
    /// oferecendo a moeda na rede da venda pela regra de `onChain` (as duas fontes lidas sem toque, porque nada local segurava).
    @Test("Venda na BNB, busca \"shib\" sem nada local: a busca de fora oferece a SHIB da BNB Chain, pelo caminho da moeda nova")
    func shibOnBNB() async throws {
        let list = try Self.catalog()
        TradeChainSearchStub.set(try Self.shibAnswers())
        // Nada local: a sugestao sem rede nao tem o que sugerir.
        #expect(TradeCatalog.nearby([], query: "shib", chain: Self.bnb, list: list, custom: [], exclude: nil).isEmpty)
        // A busca de sempre, aqui pela lista de dentro do app (as fontes de fora com limite): a SHIB primeiro.
        let results = list.search("shib")
        #expect(results.first?.id == "shiba-inu")
        let finds = await TradeChainSearch().find(results: results, query: "shib", chain: Self.bnb, list: list, custom: [], exclude: nil,
                                                  client: Self.client)
        let find = try #require(finds.first)
        #expect(finds.count == 1 && find.coinID == "shiba-inu")
        let asset = find.option.asset
        #expect(asset.chainID == "bnb" && asset.symbol == "SHIB" && asset.origin == .discovered)
        #expect(CustomToken.reference(asset.kind)?.lowercased() == Self.pegSHIB)
        // Nova: passa antes pelo Adicionar moeda (casas lidas na rede), sem o selo de verificada e sem o preco da SHIB da Ethereum.
        #expect(!find.option.ready && !find.option.verified && asset.decimals == 0 && asset.coingeckoID == nil)
        // So o id da moeda e o simbolo foram as fontes.
        #expect(TradeChainSearchStub.requests.count == 3)
        #expect(TradeChainSearchStub.requests.allSatisfy { !$0.lowercased().contains("0x") })
        // Ja salva pelo Adicionar moeda: vai direto, com as casas lidas.
        let saved = Asset(chainID: "bnb", kind: asset.kind, symbol: "SHIB", name: "SHIBA INU", decimals: 18, coingeckoID: nil,
                          isStablecoin: false, origin: .custom)
        TradeChainSearchStub.set(try Self.shibAnswers())
        let ready = await TradeChainSearch().find(results: results, query: "shib", chain: Self.bnb, list: list, custom: [saved],
                                                  exclude: nil, client: Self.client)
        #expect(ready.first?.option.ready == true && ready.first?.option.asset.decimals == 18)
        // A moeda do outro lado da troca nao volta.
        TradeChainSearchStub.set(try Self.shibAnswers())
        #expect(await TradeChainSearch().find(results: results, query: "shib", chain: Self.bnb, list: list, custom: [saved],
                                              exclude: saved.id, client: Self.client).isEmpty)
    }

    @Test("As redes da SHIB em Receber continuam as mesmas: a da BNB Chain achada pelo CoinPaprika, marcada pelo nome")
    func receiveUnchanged() async throws {
        TradeChainSearchStub.set(try Self.shibAnswers())
        let coin = try await CoinCatalog.coinAllNetworks(id: "shiba-inu", symbol: "SHIB", name: "Shiba Inu", client: Self.client)
        #expect(coin.networks.map(\.chainID) == ["bnb"])
        #expect(coin.networks.first?.byName == true && coin.networks.first?.contract == Self.pegSHIB)
        // E a busca da troca em outra rede continua so com a forma verificada (Ethereum).
        let options = TradeCatalog.options(coinID: "shiba-inu", local: nil, live: coin, chains: [Self.ethereum, Self.bnb], custom: [], exclude: nil)
        #expect(options.map(\.asset.chainID) == ["ethereum"] && options.allSatisfy(\.verified))
    }

    @Test("So uma fonte aponta o contrato: nao entra")
    func oneSourceIsNotEnough() throws {
        let list = try Self.catalog()
        let here = [CatalogCoin.Network(chainID: "bnb", contract: Self.one)]
        // So o CoinPaprika, e o CoinGecko nao lista esse contrato em moeda nenhuma.
        let onlyPaprika = CoinSources(gecko: Self.coin("foo-coin", []), paprika: Self.coin("paprika:foo-foo", here))
        #expect(TradeCatalog.onChain(coinID: "foo-coin", chain: Self.bnb, sources: onlyPaprika, local: nil, list: list, custom: [], exclude: nil) == nil)
        // So o CoinGecko: o CoinPaprika fora do ar, ou sem a rede.
        let onlyGecko = CoinSources(gecko: Self.coin("foo-coin", here), paprika: nil)
        #expect(TradeCatalog.onChain(coinID: "foo-coin", chain: Self.bnb, sources: onlyGecko, local: nil, list: list, custom: [], exclude: nil) == nil)
        let noNetwork = CoinSources(gecko: Self.coin("foo-coin", here), paprika: Self.coin("paprika:foo-foo", []))
        #expect(TradeCatalog.onChain(coinID: "foo-coin", chain: Self.bnb, sources: noNetwork, local: nil, list: list, custom: [], exclude: nil) == nil)
        // O CoinPaprika sozinho com o CoinGecko de agora fora: nada (nem o aviso de golpe veio).
        let geckoDown = CoinSources(gecko: nil, paprika: Self.coin("paprika:foo-foo", here))
        #expect(TradeCatalog.onChain(coinID: "foo-coin", chain: Self.bnb, sources: geckoDown, local: nil, list: list, custom: [], exclude: nil) == nil)
        // As duas, com contratos diferentes: nada.
        let disagree = CoinSources(gecko: Self.coin("foo-coin", here),
                                   paprika: Self.coin("paprika:foo-foo", [CatalogCoin.Network(chainID: "bnb", contract: Self.two)]))
        #expect(TradeCatalog.onChain(coinID: "foo-coin", chain: Self.bnb, sources: disagree, local: nil, list: list, custom: [], exclude: nil) == nil)
        // As duas no mesmo contrato: entra, com o preco pelo id (o proprio CoinGecko lista o contrato na moeda).
        let both = CoinSources(gecko: Self.coin("foo-coin", here), paprika: Self.coin("paprika:foo-foo", here))
        let option = try #require(TradeCatalog.onChain(coinID: "foo-coin", chain: Self.bnb, sources: both, local: nil, list: list, custom: [], exclude: nil))
        #expect(!option.ready && option.asset.coingeckoID == "foo-coin" && option.asset.chainID == "bnb")
        // Com aviso publicado no CoinGecko (ataque, migracao, golpe): fica so na busca de baixo, que mostra o aviso.
        let notice = CoinSources(gecko: Self.coin("foo-coin", here, notice: true), paprika: Self.coin("paprika:foo-foo", here))
        #expect(TradeCatalog.onChain(coinID: "foo-coin", chain: Self.bnb, sources: notice, local: nil, list: list, custom: [], exclude: nil) == nil)
        // A lista de dentro do app tinha outro contrato nesta rede (a moeda mudou), ou tinha a rede e o CoinGecko de agora nao.
        let moved = Self.coin("foo-coin", [CatalogCoin.Network(chainID: "bnb", contract: Self.two)])
        #expect(TradeCatalog.onChain(coinID: "foo-coin", chain: Self.bnb, sources: both, local: moved, list: list, custom: [], exclude: nil) == nil)
        let dropped = CoinSources(gecko: Self.coin("foo-coin", []), paprika: Self.coin("paprika:foo-foo", here))
        let hadIt = Self.coin("foo-coin", here)
        #expect(TradeCatalog.onChain(coinID: "foo-coin", chain: Self.bnb, sources: dropped, local: hadIt, list: list, custom: [], exclude: nil) == nil)
        // A versao de ponte que o CoinGecko lista a parte so vale com o MESMO simbolo: o contrato da Binance-Peg SHIB numa moeda
        // "FOO" nao passa.
        let pegFoo = CoinSources(gecko: Self.coin("foo-coin", []), paprika: Self.coin("paprika:foo-foo", [CatalogCoin.Network(chainID: "bnb", contract: Self.pegSHIB)]))
        #expect(TradeCatalog.onChain(coinID: "foo-coin", chain: Self.bnb, sources: pegFoo, local: nil, list: list, custom: [], exclude: nil) == nil)
        #expect(list.geckoLists(contract: Self.pegSHIB, chain: Self.bnb, symbol: "shib"))
        #expect(!list.geckoLists(contract: Self.pegSHIB, chain: Self.ethereum, symbol: "SHIB"))
    }

    @Test("Fontes fora do ar (429 nas duas): nada de fora, e a busca pela lista local continua")
    func sourcesDown() async throws {
        let list = try Self.catalog()
        TradeChainSearchStub.set([:])
        let results = list.search("shib")
        #expect(!results.isEmpty)
        let finds = await TradeChainSearch().find(results: results, query: "shib", chain: Self.bnb, list: list, custom: [], exclude: nil,
                                                  client: Self.client)
        #expect(finds.isEmpty)
        #expect(!TradeChainSearchStub.requests.isEmpty)
        // A leitura incompleta fica guardada so por um minuto: logo depois, nao pergunta de novo.
        let clock = ChainSearchClock()
        let search = TradeChainSearch(now: { clock.now })
        TradeChainSearchStub.set([:])
        _ = await search.find(results: results, query: "shib", chain: Self.bnb, list: list, custom: [], exclude: nil, client: Self.client)
        let first = TradeChainSearchStub.requests.count
        _ = await search.find(results: results, query: "shib", chain: Self.bnb, list: list, custom: [], exclude: nil, client: Self.client)
        #expect(TradeChainSearchStub.requests.count == first)
        // Passado o minuto, com as fontes de volta: a SHIB da BNB Chain aparece.
        clock.advance(61)
        TradeChainSearchStub.set(try Self.shibAnswers())
        let back = await search.find(results: results, query: "shib", chain: Self.bnb, list: list, custom: [], exclude: nil, client: Self.client)
        #expect(back.first?.option.asset.chainID == "bnb")
        // A leitura completa vale 15 minutos: a mesma busca nao pergunta de novo.
        let asked = TradeChainSearchStub.requests.count
        _ = await search.find(results: results, query: "shib", chain: Self.bnb, list: list, custom: [], exclude: nil, client: Self.client)
        #expect(TradeChainSearchStub.requests.count == asked)
    }

    @Test("Moeda que nao existe na rede da venda: nada nela, e as outras redes continuam, cada uma com a rede")
    func notOnThisChain() throws {
        let list = try Self.catalog()
        let elsewhere = [CatalogCoin.Network(chainID: "ethereum", contract: Self.one), CatalogCoin.Network(chainID: "base", contract: Self.two)]
        let sources = CoinSources(gecko: Self.coin("foo-coin", elsewhere), paprika: Self.coin("paprika:foo-foo", elsewhere))
        #expect(TradeCatalog.onChain(coinID: "foo-coin", chain: Self.bnb, sources: sources, local: nil, list: list, custom: [], exclude: nil) == nil)
        // A busca de baixo (tocar na moeda) segue a regra de sempre: as outras redes, cada opcao com a rede dela.
        let options = TradeCatalog.options(coinID: "foo-coin", local: nil, live: sources.gecko, chains: [Self.ethereum, Self.bnb, Self.base],
                                           custom: [], exclude: nil)
        #expect(options.map(\.asset.chainID) == ["ethereum", "base"])
        #expect(options.compactMap { $0.asset.chain?.name } == ["Ethereum", "Base"])
    }

    @Test("Candidatas: simbolo igual primeiro, sem a nativa, a stablecoin, a so do CoinPaprika e a que a lista ja tem nesta rede")
    func candidates() {
        func result(_ id: String, _ symbol: String, _ name: String = "X") -> CoinSearchResult {
            CoinSearchResult(id: id, symbol: symbol, name: name, rank: nil, image: nil)
        }
        let results = [result("binancecoin", "BNB", "BNB"), result("tether", "USDT", "Tether"), result("paprika:foo-foo", "FOO"),
                       result("foo-coin", "FOO"), result("foo-two", "FOO"), result("foobar", "FOOBAR")]
        #expect(TradeCatalog.candidates(results, query: "foo", chain: Self.bnb).map(\.id) == ["foo-coin", "foo-two"])
        // Nenhuma igual: so a primeira que vale.
        #expect(TradeCatalog.candidates(results, query: "fo", chain: Self.bnb).map(\.id) == ["foo-coin"])
        // A nativa de outra rede (o BNB antigo na Ethereum) e a stablecoin nunca entram por contrato.
        #expect(TradeCatalog.candidates([result("binancecoin", "BNB", "BNB")], query: "bnb", chain: Self.ethereum).isEmpty)
        // A SHIB vendendo na Ethereum: a lista ja tem, nada a perguntar.
        #expect(TradeCatalog.candidates([result("shiba-inu", "SHIB", "Shiba Inu")], query: "shib", chain: Self.ethereum).isEmpty)
        // No maximo tres.
        let many = (1...6).map { result("foo-\($0)", "FOO") }
        #expect(TradeCatalog.candidates(many, query: "FOO", chain: Self.bnb).count == 3)
    }

    @Test("Na Solana a troca nao compra token fora da lista: a busca nao pergunta nada")
    func solanaBuysNothingUnlisted() async throws {
        let list = try Self.catalog()
        TradeChainSearchStub.set(try Self.shibAnswers())
        let finds = await TradeChainSearch().find(results: list.search("shib"), query: "shib", chain: Self.solana, list: list, custom: [],
                                                  exclude: nil, client: Self.client)
        #expect(finds.isEmpty && TradeChainSearchStub.requests.isEmpty)
    }

    // MARK: A moeda da carteira em outra rede, sem rede ate o toque (revisao de privacidade, 10/12/2026)

    static let three = "0x3333333333333333333333333333333333333333"
    /// A SHIB da Wormhole na BNB Chain: a outra SHIB que a lista de dentro do app tem nessa rede.
    static let wormholeSHIB = "0xb1547683da678f2e1f003a780143ec10af8a832b"

    /// Uma lista de dentro do app so com estas moedas: [id, simbolo, nome, contratos por rede].
    static func innerList(_ items: [(String, String, String, [String: String])]) throws -> CoinList {
        let array: [[Any]] = items.map { [$0.0, $0.1, $0.2, NSNull(), $0.3] }
        return try CoinList(data: JSONSerialization.data(withJSONObject: array))
    }

    /// A SHIB que a carteira tem na Ethereum (da lista verificada).
    static var heldSHIB: Asset { TokenRegistry.tokens.first { $0.chainID == "ethereum" && $0.coingeckoID == "shiba-inu" }! }

    /// As respostas gravadas da SHIB com a moeda do CoinPaprika trocada: estes contratos na BNB Chain (`platform`, contrato).
    static func shibAnswers(paprikaBNB: [(String, String)]) throws -> [String: Data] {
        var answers = try shibAnswers()
        let contracts = paprikaBNB.map { "{\"contract\":\"\($0.1)\",\"platform\":\"\($0.0)\",\"type\":\"BEP20\"}" }.joined(separator: ",")
        answers["https://api.coinpaprika.com/v1/coins/shib-shiba-inu"] = Data(
            ("{\"id\":\"shib-shiba-inu\",\"symbol\":\"SHIB\",\"name\":\"Shiba Inu\",\"contracts\":[{\"contract\":"
             + "\"0x95ad61b0a150d79219dcf64e1e6cc01f0b64c4ce\",\"platform\":\"eth-ethereum\",\"type\":\"ERC20\"},\(contracts)]}").utf8)
        return answers
    }

    /// Uma moeda FOO fora da lista que a carteira tem na Ethereum (contrato `three`), e a FOO na BNB Chain pela lista de dentro
    /// (contrato `one`).
    static func fooList() throws -> CoinList {
        try innerList([("foo-coin", "foo", "Foo Coin", ["ethereum": three, "bnb": one])])
    }

    static var heldFOO: Asset {
        Asset(chainID: "ethereum", kind: .token(contract: three), symbol: "FOO", name: "Foo Coin", decimals: 18, coingeckoID: nil,
              isStablecoin: false, origin: .discovered)
    }

    /// As duas fontes para a FOO: o CoinGecko com `gecko` na BNB Chain e o CoinPaprika com `paprika` (nil: busca sem a moeda).
    static func fooAnswers(gecko: String?, paprika: String?, notice: Bool = false) -> [String: Data] {
        let platforms = gecko.map { "{\"binance-smart-chain\":\"\($0)\"}" } ?? "{}"
        let coin = "{\"id\":\"foo-coin\",\"symbol\":\"foo\",\"name\":\"Foo Coin\",\"platforms\":\(platforms),"
            + "\"public_notice\":\(notice ? "\"Migracao\"" : "null"),\"preview_listing\":false}"
        let found = paprika == nil ? "{\"currencies\":[]}"
            : "{\"currencies\":[{\"id\":\"foo-foo-coin\",\"name\":\"Foo Coin\",\"symbol\":\"FOO\",\"is_active\":true}]}"
        var answers = [
            "https://api.coingecko.com/api/v3/coins/foo-coin?localization=false&tickers=false&market_data=false&community_data=false&developer_data=false&sparkline=false":
                Data(coin.utf8),
            "https://api.coinpaprika.com/v1/search/?q=FOO&c=currencies&limit=20": Data(found.utf8),
        ]
        if let paprika {
            answers["https://api.coinpaprika.com/v1/coins/foo-foo-coin"] =
                Data("{\"id\":\"foo-foo-coin\",\"symbol\":\"FOO\",\"name\":\"Foo Coin\",\"contracts\":[{\"contract\":\"\(paprika)\",\"platform\":\"bnb-bnb\"}]}".utf8)
        }
        return answers
    }

    func shibSuggestion(_ list: CoinList, custom: [Asset] = [], exclude: String? = nil) throws -> TradeCatalog.Suggestion {
        try #require(TradeCatalog.nearby([Self.heldSHIB], query: "shib", chain: Self.bnb, list: list, custom: custom, exclude: exclude).first)
    }

    func confirmSHIB(_ answers: [String: Data], list: CoinList) async throws -> TradeChainSearch.Confirmation {
        let found = try shibSuggestion(list)
        TradeChainSearchStub.set(answers)
        return await TradeChainSearch().confirm(found, chain: Self.bnb, list: list, custom: [], exclude: nil, client: Self.client)
    }

    @Test("(a) Carteira com SHIB na Ethereum, venda na BNB, \"shib\", lista de verdade: a linha da BNB Chain aparece sem nenhum pedido")
    func nearbyOffline() throws {
        let list = try Self.catalog()
        TradeChainSearchStub.set(try Self.shibAnswers())
        let found = TradeCatalog.nearby([Self.heldSHIB], query: "shib", chain: Self.bnb, list: list, custom: [], exclude: nil)
        let suggestion = try #require(found.first)
        #expect(found.count == 1 && suggestion.coinID == "shiba-inu")
        // "Shiba Inu · BNB Chain", sem contrato escolhido: a lista de dentro tem duas SHIB nesta rede (Binance-Peg e Wormhole).
        #expect(suggestion.symbol == "SHIB" && suggestion.name == "Shiba Inu" && suggestion.chain?.name == "BNB Chain")
        #expect(suggestion.candidates == [Self.pegSHIB, Self.wormholeSHIB].sorted() && suggestion.contract == nil)
        // Nenhum pedido.
        #expect(TradeChainSearchStub.requests.isEmpty)
        // O ativo do outro lado sai dos candidatos (aqui sobra um, e o contrato fica escolhido).
        let other = try shibSuggestion(list, exclude: "bnb:" + Self.pegSHIB.uppercased().replacingOccurrences(of: "0X", with: "0x"))
        #expect(other.candidates == [Self.wormholeSHIB] && other.contract == Self.wormholeSHIB)
        // Um dos candidatos ja salvo como moeda custom: nenhuma linha (a salva ja aparece na folha e vai direto).
        let saved = Asset(chainID: "bnb", kind: .token(contract: Self.pegSHIB), symbol: "SHIB", name: "SHIBA INU", decimals: 18,
                          coingeckoID: nil, isStablecoin: false, origin: .custom)
        #expect(TradeCatalog.nearby([Self.heldSHIB], query: "shib", chain: Self.bnb, list: list, custom: [saved], exclude: nil).isEmpty)
        // As travas que nao dependem de rede: a nativa, a stablecoin, a que a lista ja tem nesta rede, onde a troca nao compra
        // fora da lista, e sem a lista de dentro (ainda nao lida).
        #expect(TradeCatalog.nearby(coinID: "binancecoin", chain: Self.ethereum, list: list, custom: [], exclude: nil) == nil)
        #expect(TradeCatalog.nearby(coinID: "tether", chain: Self.bnb, list: list, custom: [], exclude: nil) == nil)
        #expect(TradeCatalog.nearby(coinID: "shiba-inu", chain: Self.ethereum, list: list, custom: [], exclude: nil) == nil)
        #expect(TradeCatalog.nearby([Self.heldSHIB], query: "shib", chain: Self.solana, list: list, custom: [], exclude: nil).isEmpty)
        #expect(TradeCatalog.nearby([Self.heldSHIB], query: "shib", chain: Self.bnb, list: nil, custom: [], exclude: nil).isEmpty)
        // A de fora da lista que a carteira tem: so pelo id que a lista de dentro confirma pelo contrato dela.
        let foo = TradeCatalog.nearby([Self.heldFOO], query: "foo", chain: Self.bnb, list: try Self.fooList(), custom: [], exclude: nil)
        #expect(foo.map(\.coinID) == ["foo-coin"] && foo.first?.contract == Self.one)
        let otherContract = Asset(chainID: "ethereum", kind: .token(contract: Self.two), symbol: "FOO", name: "Foo Coin", decimals: 18,
                                  coingeckoID: "foo-coin", isStablecoin: false, origin: .discovered)
        #expect(TradeCatalog.nearby([otherContract], query: "foo", chain: Self.bnb, list: try Self.fooList(), custom: [], exclude: nil).isEmpty)
        #expect(TradeChainSearchStub.requests.isEmpty)
    }

    @Test("(b) O toque le so o id e o simbolo nas duas fontes, e entra a Binance-Peg SHIB que o CoinPaprika gravado lista")
    func tapConfirms() async throws {
        let list = try Self.catalog()
        let answer = try await confirmSHIB(try Self.shibAnswers(), list: list)
        guard case .confirmed(let option) = answer else { Issue.record("deveria confirmar: \(answer)"); return }
        #expect(!option.ready && !option.verified && option.asset.chainID == "bnb" && option.asset.origin == .discovered)
        #expect(CustomToken.reference(option.asset.kind)?.lowercased() == Self.pegSHIB)
        // Exatamente os pedidos do id (CoinGecko) e do simbolo (CoinPaprika), uma vez cada, nenhum com endereco.
        #expect(TradeChainSearchStub.requests.sorted() == Array(try Self.shibAnswers().keys).sorted())
        #expect(TradeChainSearchStub.requests.allSatisfy { !$0.lowercased().contains("0x") })
    }

    @Test("(c) O CoinPaprika apontando um contrato fora dos candidatos da lista de dentro: nao entra, nem com o CoinGecko concordando")
    func tapOutsideCandidates() async throws {
        let list = try Self.catalog()
        #expect(try await confirmSHIB(try Self.shibAnswers(paprikaBNB: [("bnb-bnb", Self.one)]), list: list) == .refused)
        // O caso mais forte: as duas fontes de agora concordam num contrato que nenhuma entrada da lista de dentro tem nesta
        // rede (`onChain` sozinha aceitaria: o CoinGecko de agora lista a moeda aqui). A lista de dentro: a FOO so na Ethereum
        // e duas FOO de mesmo simbolo na BNB Chain.
        let fooTwo = try Self.innerList([("foo-coin", "foo", "Foo Coin", ["ethereum": Self.three]),
                                         ("foo-bridged", "foo", "Bridged FOO", ["bnb": Self.one]),
                                         ("foo-copy", "foo", "Foo Copy", ["bnb": Self.two])])
        let foo = try #require(TradeCatalog.nearby([Self.heldFOO], query: "foo", chain: Self.bnb, list: fooTwo, custom: [], exclude: nil).first)
        #expect(foo.candidates == [Self.one, Self.two] && foo.contract == nil)
        TradeChainSearchStub.set(Self.fooAnswers(gecko: Self.three, paprika: Self.three))
        #expect(await TradeChainSearch().confirm(foo, chain: Self.bnb, list: fooTwo, custom: [], exclude: nil, client: Self.client) == .refused)
        #expect(TradeCatalog.onChain(coinID: "foo-coin", chain: Self.bnb,
                                     sources: CoinSources(gecko: Self.coin("foo-coin", [.init(chainID: "bnb", contract: Self.three)]),
                                                          paprika: Self.coin("paprika:foo-foo-coin", [.init(chainID: "bnb", contract: Self.three)])),
                                     local: fooTwo.coin(id: "foo-coin"), list: fooTwo, custom: [], exclude: nil) != nil)
    }

    @Test("(d) O CoinPaprika apontando a SHIB da Wormhole, o outro candidato: entra essa (comportamento aceito)")
    func tapOtherCandidate() async throws {
        // Aceito pelo dono em 10/12/2026: entre os candidatos da lista de dentro, quem escolhe e o CoinPaprika. As duas SHIB da
        // BNB Chain foram listadas pelo CoinGecko com o mesmo simbolo; a moeda entra nao verificada, pelo Adicionar moeda e,
        // na revisao, pelo cartao do contrato e pela simulacao da venda.
        let answer = try await confirmSHIB(try Self.shibAnswers(paprikaBNB: [("bnb-bnb", Self.wormholeSHIB)]), list: try Self.catalog())
        guard case .confirmed(let option) = answer else { Issue.record("deveria confirmar a da Wormhole: \(answer)"); return }
        #expect(CustomToken.reference(option.asset.kind)?.lowercased() == Self.wormholeSHIB && !option.ready)
    }

    @Test("(e) O CoinPaprika com dois contratos nesta rede: nao entra (o mesmo contrato duas vezes nao conta)")
    func tapPaprikaSeveral() async throws {
        let list = try Self.catalog()
        #expect(try await confirmSHIB(try Self.shibAnswers(paprikaBNB: [("bnb-bnb", Self.pegSHIB), ("bnb-binance-coin", Self.wormholeSHIB)]),
                                  list: list) == .refused)
        #expect(try await confirmSHIB(try Self.shibAnswers(paprikaBNB: [("bnb-bnb", Self.wormholeSHIB), ("bnb-bnb", Self.pegSHIB)]),
                                  list: list) == .refused)
        guard case .confirmed = try await confirmSHIB(try Self.shibAnswers(paprikaBNB: [("bnb-bnb", Self.pegSHIB), ("bnb-binance-coin", Self.pegSHIB)]),
                                                  list: list) else { Issue.record("o mesmo contrato duas vezes deveria passar"); return }
    }

    @Test("(f) Toque com as fontes em 429: \"tente de novo\", e nada fica guardado (o seguinte pergunta de novo)")
    func tapSourcesDown() async throws {
        let list = try Self.catalog()
        let found = try shibSuggestion(list)
        let search = TradeChainSearch()
        TradeChainSearchStub.set([:])
        #expect(await search.confirm(found, chain: Self.bnb, list: list, custom: [], exclude: nil, client: Self.client) == .unavailable)
        #expect(!TradeChainSearchStub.requests.isEmpty)
        // So uma das duas fora: tambem "tente de novo", nunca so pela outra.
        TradeChainSearchStub.set(try Self.shibAnswers().filter { $0.key.contains("coingecko") })
        #expect(await search.confirm(found, chain: Self.bnb, list: list, custom: [], exclude: nil, client: Self.client) == .unavailable)
        TradeChainSearchStub.set(try Self.shibAnswers().filter { $0.key.contains("coinpaprika") })
        #expect(await search.confirm(found, chain: Self.bnb, list: list, custom: [], exclude: nil, client: Self.client) == .unavailable)
        // As fontes de volta: a mesma busca pergunta de novo (a leitura que falhou nao ficou), e agora entra.
        TradeChainSearchStub.set(try Self.shibAnswers())
        let back = await search.confirm(found, chain: Self.bnb, list: list, custom: [], exclude: nil, client: Self.client)
        #expect(TradeChainSearchStub.requests.count == 3)
        guard case .confirmed = back else { Issue.record("deveria confirmar com as fontes de volta: \(back)"); return }
    }

    @Test("Toque com as fontes discordando, aviso publicado ou moeda ausente numa fonte: nao entra (as travas de onChain)")
    func tapRefused() async throws {
        let list = try Self.fooList()
        let found = try #require(TradeCatalog.nearby([Self.heldFOO], query: "foo", chain: Self.bnb, list: list, custom: [], exclude: nil).first)
        #expect(found.contract == Self.one)
        func confirm(_ answers: [String: Data]) async -> TradeChainSearch.Confirmation {
            TradeChainSearchStub.set(answers)
            return await TradeChainSearch().confirm(found, chain: Self.bnb, list: list, custom: [], exclude: nil, client: Self.client)
        }
        // As duas fontes concordam, mas noutro contrato que o da lista de dentro.
        #expect(await confirm(Self.fooAnswers(gecko: Self.two, paprika: Self.two)) == .refused)
        // O CoinGecko de agora lista a moeda nesta rede com outro contrato que o do CoinPaprika.
        #expect(await confirm(Self.fooAnswers(gecko: Self.two, paprika: Self.one)) == .refused)
        // Aviso publicado no CoinGecko.
        #expect(await confirm(Self.fooAnswers(gecko: Self.one, paprika: Self.one, notice: true)) == .refused)
        // O CoinPaprika respondeu, sem a moeda: nao confirma (e nao e "tente de novo").
        #expect(await confirm(Self.fooAnswers(gecko: Self.one, paprika: nil)) == .refused)
        // As duas no contrato da lista de dentro: entra, com o preco pelo id (o proprio CoinGecko lista o contrato nela).
        guard case .confirmed(let option) = await confirm(Self.fooAnswers(gecko: Self.one, paprika: Self.one)) else {
            Issue.record("deveria confirmar"); return
        }
        #expect(!option.ready && option.asset.coingeckoID == "foo-coin" && CustomToken.reference(option.asset.kind)?.lowercased() == Self.one)
    }

    @Test("A trava de 06/11: texto que combina com moeda local nao gera pedido sem toque, letra a letra")
    func noRequestWithoutTap() async throws {
        let list = try Self.catalog()
        TradeChainSearchStub.set(try Self.shibAnswers())
        // O que a folha roda sozinha enquanto o dono digita, com a SHIB da Ethereum combinando com o texto: so a sugestao sem
        // rede (a busca de fora e `find` so rodam com nada local, ou depois do toque em "Buscar ... em todas as moedas").
        for prefix in ["s", "sh", "shi", "shib", "SHIB", "Shiba"] {
            let found = TradeCatalog.nearby([Self.heldSHIB], query: prefix, chain: Self.bnb, list: list, custom: [], exclude: nil)
            #expect(found.count == (prefix.count >= 2 ? 1 : 0), "\(prefix)")
            #expect(TradeChainSearchStub.requests.isEmpty, "\(prefix)")
        }
        // Texto que nao combina com a moeda local: nada sugerido.
        #expect(TradeCatalog.nearby([Self.heldSHIB], query: "doge", chain: Self.bnb, list: list, custom: [], exclude: nil).isEmpty)
        // So o toque na linha pergunta: exatamente as tres leituras.
        _ = await TradeChainSearch().confirm(try shibSuggestion(list), chain: Self.bnb, list: list, custom: [], exclude: nil, client: Self.client)
        #expect(TradeChainSearchStub.requests.count == 3)
    }

    // MARK: A logo da moeda so com o contrato ligado a ela (pentest de 15/12/2026, D1; pontes oficiais em geral, pedido do dono de 15/12/2026)

    static let linea = Chain.find("linea")!
    /// A UNI da Linea pela ponte oficial ("Linea Bridged UNI", id `linea-bridged-uni-linea` na lista embarcada).
    static let lineaUNI = "0x636b22bc471c955a8db60f28d4795066a8201fa3"
    /// A UNI que a carteira tem na Ethereum (da lista verificada).
    static var heldUNI: Asset { TokenRegistry.tokens.first { $0.chainID == "ethereum" && $0.coingeckoID == "uniswap" }! }

    @Test("A Binance-Peg SHIB e a SHIB da Wormhole (pontes oficiais pela regra da lista embarcada) levam a logo da SHIB")
    func logoTiedBridge() async throws {
        let list = try Self.catalog()
        TradeChainSearchStub.set(try Self.shibAnswers())
        let finds = await TradeChainSearch().find(results: list.search("shib"), query: "shib", chain: Self.bnb, list: list, custom: [],
                                                  exclude: nil, client: Self.client)
        let find = try #require(finds.first)
        #expect(CustomToken.reference(find.option.asset.kind)?.lowercased() == Self.pegSHIB)
        #expect(list.ties(contract: Self.pegSHIB, chain: Self.bnb, to: "shiba-inu"))
        #expect(find.logoTrusted && find.logoCoinID == "shiba-inu")
        #expect(TokenLogoPolicy.logoID(for: find.option.asset, catalog: list, memory: ContractReadingMemory(), tiedCoinID: find.logoCoinID)
                == "shiba-inu")
        // O CoinPaprika apontando a SHIB da Wormhole: desde 15/12/2026 ela e ponte oficial pela regra (`CoinList.bridges`, o
        // id `shiba-inu-wormhole` com "Shiba Inu" no nome), e leva a logo da SHIB tambem. A compra segue como antes.
        #expect(list.bridges["shiba-inu-wormhole"] == "shiba-inu")
        let gecko = Self.coin("shiba-inu", [], symbol: "SHIB", name: "Shiba Inu")
        let wormhole = CoinSources(gecko: gecko, paprika: Self.coin("paprika:shib-shiba-inu", [.init(chainID: "bnb", contract: Self.wormholeSHIB)],
                                                                    symbol: "SHIB", name: "Shiba Inu"))
        let other = try #require(TradeCatalog.onChainFind(coinID: "shiba-inu", chain: Self.bnb, sources: wormhole,
                                                          local: list.coin(id: "shiba-inu"), list: list, custom: [], exclude: nil))
        #expect(other.logoTrusted && other.logoCoinID == "shiba-inu")
        #expect(list.ties(contract: Self.wormholeSHIB, chain: Self.bnb, to: "shiba-inu"))
        #expect(TokenLogoPolicy.logoID(for: other.option.asset, catalog: list, memory: ContractReadingMemory(), tiedCoinID: other.logoCoinID)
                == "shiba-inu")
        // A copia de mesmo simbolo na lista de verdade ("SHIBA ON BASE", id sem marca de ponte), apontada pelo CoinPaprika na
        // Base: confirma a compra pelas duas fontes como antes, mas fica com as letras.
        let copyBase = "0xfca95aeb5bf44ae355806a5ad14659c940dc6bf7"
        let base = CoinSources(gecko: gecko, paprika: Self.coin("paprika:shib-shiba-inu", [.init(chainID: "base", contract: copyBase)],
                                                               symbol: "SHIB", name: "Shiba Inu"))
        let copy = try #require(TradeCatalog.onChainFind(coinID: "shiba-inu", chain: Self.base, sources: base,
                                                         local: list.coin(id: "shiba-inu"), list: list, custom: [], exclude: nil))
        #expect(!copy.logoTrusted && copy.logoCoinID == nil)
        #expect(TokenLogoPolicy.logoID(for: copy.option.asset, catalog: list, memory: ContractReadingMemory(), tiedCoinID: copy.logoCoinID) == nil)
    }

    @Test("Pontes em geral: a UNI da Linea (\"Linea Bridged UNI\") leva a logo da Uniswap, na sugestao e na achada")
    func logoGeneralBridge() throws {
        let list = try Self.catalog()
        #expect(TradeCatalog.buysUnlisted(Self.linea))
        #expect(list.bridges["linea-bridged-uni-linea"] == "uniswap")
        #expect(list.ties(contract: Self.lineaUNI, chain: Self.linea, to: "uniswap"))
        // A sugestao sem rede: "Uniswap · Linea", um candidato (a ponte), com a logo da Uniswap.
        let suggestion = try #require(TradeCatalog.nearby([Self.heldUNI], query: "uni", chain: Self.linea, list: list, custom: [], exclude: nil).first)
        #expect(suggestion.coinID == "uniswap" && suggestion.candidates == [Self.lineaUNI])
        #expect(suggestion.logoID(list: list, memory: ContractReadingMemory()) == "uniswap")
        // A achada depois do toque: o CoinGecko de agora sem a UNI na Linea, o CoinPaprika no contrato da ponte, que a lista
        // embarcada tem na ponte oficial da Uniswap: a logo da Uniswap.
        let sources = CoinSources(gecko: Self.coin("uniswap", [], symbol: "UNI", name: "Uniswap"),
                                  paprika: Self.coin("paprika:uni-uniswap", [.init(chainID: "linea", contract: Self.lineaUNI)],
                                                     symbol: "UNI", name: "Uniswap"))
        let find = try #require(TradeCatalog.onChainFind(coinID: "uniswap", chain: Self.linea, sources: sources,
                                                         local: list.coin(id: "uniswap"), list: list, custom: [], exclude: nil))
        #expect(find.logoTrusted && find.logoCoinID == "uniswap")
        #expect(TokenLogoPolicy.logoID(for: find.option.asset, catalog: list, memory: ContractReadingMemory(), tiedCoinID: find.logoCoinID)
                == "uniswap")
        // Nunca baixada: so a do pacote (`TokenLogoPolicy.source`; sem o arquivo, as letras).
        #expect(TokenLogoPolicy.source(for: find.option.asset, catalog: list, memory: ContractReadingMemory(), tiedCoinID: find.logoCoinID) { _ in false }
                == .letters)
    }

    @Test("D1: a copia de mesmo simbolo confirma a compra pelas duas fontes, mas fica com as letras; a ponte oficial e o CoinGecko de agora ligam")
    func logoCopyGetsLetters() throws {
        let list = try Self.innerList([("foo-coin", "foo", "Foo Coin", ["ethereum": Self.three]),
                                       ("foo-copy", "foo", "Foo Copy", ["bnb": Self.one]),
                                       ("binance-peg-foo-coin", "foo", "Binance-Peg Foo Coin", ["bnb": Self.two])])
        let paprika = Self.coin("paprika:foo-foo-coin", [.init(chainID: "bnb", contract: Self.one)])
        // O CoinGecko de agora sem a FOO na BNB Chain: a copia (mesmo simbolo) confirma o contrato para a compra, como antes.
        let copy = try #require(TradeCatalog.onChainFind(coinID: "foo-coin", chain: Self.bnb,
                                                         sources: CoinSources(gecko: Self.coin("foo-coin", []), paprika: paprika),
                                                         local: list.coin(id: "foo-coin"), list: list, custom: [], exclude: nil))
        #expect(!copy.logoTrusted && copy.logoCoinID == nil)
        // Nunca a logo da FOO: a lista embarcada reconhece o contrato como a propria copia, e so a logo dela pode aparecer.
        #expect(TokenLogoPolicy.logoID(for: copy.option.asset, catalog: list, memory: ContractReadingMemory(), tiedCoinID: copy.logoCoinID)
                == "foo-copy")
        #expect(TokenLogoPolicy.logoID(for: copy.option.asset, catalog: list, memory: ContractReadingMemory(), tiedCoinID: "foo-coin")
                == "foo-copy")
        // Mesmo passando o id na mao, a lista embarcada nao reconhece a copia como a FOO.
        #expect(!list.ties(contract: Self.one, chain: Self.bnb, to: "foo-coin"))
        #expect(list.ties(contract: Self.one, chain: Self.bnb, to: "foo-copy"))
        // A ponte oficial pela regra (`binance-peg-` no id, "Foo Coin" no nome, uma FOO so com esse nome): ligada.
        #expect(list.bridges == ["binance-peg-foo-coin": "foo-coin"])
        let pegged = try #require(TradeCatalog.onChainFind(coinID: "foo-coin", chain: Self.bnb,
                                                           sources: CoinSources(gecko: Self.coin("foo-coin", []),
                                                                                paprika: Self.coin("paprika:foo-foo-coin", [.init(chainID: "bnb", contract: Self.two)])),
                                                           local: list.coin(id: "foo-coin"), list: list, custom: [], exclude: nil))
        #expect(pegged.logoTrusted && pegged.logoCoinID == "foo-coin")
        // O CoinGecko de agora listando o contrato na PROPRIA moeda: ligado.
        let live = try #require(TradeCatalog.onChainFind(coinID: "foo-coin", chain: Self.bnb,
                                                         sources: CoinSources(gecko: Self.coin("foo-coin", [.init(chainID: "bnb", contract: Self.one)]),
                                                                              paprika: paprika),
                                                         local: list.coin(id: "foo-coin"), list: list, custom: [], exclude: nil))
        #expect(live.logoTrusted && live.logoCoinID == "foo-coin")
        // `onChain` continua dando a mesma opcao.
        #expect(TradeCatalog.onChain(coinID: "foo-coin", chain: Self.bnb, sources: CoinSources(gecko: Self.coin("foo-coin", []), paprika: paprika),
                                     local: list.coin(id: "foo-coin"), list: list, custom: [], exclude: nil) == copy.option)
    }

    @Test("A sugestao sem rede leva a logo da moeda sugerida com qualquer numero de candidatos, todos ligados a ela pela lista embarcada, com as travas da logo")
    func suggestionLogo() throws {
        // A SHIB na BNB Chain: dois candidatos (Binance-Peg e Wormhole), a logo da SHIB (pedido do dono, 15/12/2026).
        let list = try Self.catalog()
        let shib = try shibSuggestion(list)
        #expect(shib.candidates.count == 2 && shib.logoID(list: list, memory: ContractReadingMemory()) == "shiba-inu")
        // Um candidato, a propria FOO: a logo da FOO.
        let fooList = try Self.fooList()
        let foo = try #require(TradeCatalog.nearby([Self.heldFOO], query: "foo", chain: Self.bnb, list: fooList, custom: [], exclude: nil).first)
        #expect(foo.contract == Self.one && foo.logoID(list: fooList, memory: ContractReadingMemory()) == "foo-coin")
        // Um candidato que e de uma copia de mesmo simbolo: a linha sugere a FOO, mas com as letras, porque a lista embarcada
        // nao liga o contrato da copia a FOO (pentest de fechamento de 15/12/2026, M1).
        let withCopy = try Self.innerList([("foo-coin", "foo", "Foo Coin", ["ethereum": Self.three]),
                                           ("foo-copy", "foo", "Foo Copy", ["bnb": Self.one])])
        let copied = try #require(TradeCatalog.nearby([Self.heldFOO], query: "foo", chain: Self.bnb, list: withCopy, custom: [], exclude: nil).first)
        #expect(copied.contract == Self.one && copied.logoID(list: withCopy, memory: ContractReadingMemory()) == nil)
        // M1, misto: um candidato ligado (a ponte oficial) e um da copia, na mesma rede: as letras.
        let mixed = try Self.innerList([("foo-coin", "foo", "Foo Coin", ["ethereum": Self.three]),
                                        ("foo-copy", "foo", "Foo Copy", ["bnb": Self.one]),
                                        ("binance-peg-foo-coin", "foo", "Binance-Peg Foo Coin", ["bnb": Self.two])])
        #expect(mixed.bridges == ["binance-peg-foo-coin": "foo-coin"])
        let both = try #require(TradeCatalog.nearby([Self.heldFOO], query: "foo", chain: Self.bnb, list: mixed, custom: [], exclude: nil).first)
        #expect(both.candidates == [Self.one, Self.two] && both.logoID(list: mixed, memory: ContractReadingMemory()) == nil)
        // M1 na lista de verdade: a Shiba Inu na Base (o unico candidato e a copia "SHIBA ON BASE", id `shiba-on-base`): as letras.
        let shibBase = try #require(TradeCatalog.nearby(coinID: "shiba-inu", chain: Self.base, list: list, custom: [], exclude: nil))
        #expect(shibBase.candidates == ["0xfca95aeb5bf44ae355806a5ad14659c940dc6bf7"])
        #expect(shibBase.logoID(list: list, memory: ContractReadingMemory()) == nil)
        // A Wrapped BNB na Avalanche: a da Wormhole (ponte oficial) e a da Multichain (`mutlichain-bridged-wbnb-avalanche`, sem
        // lastro), os dois contratos que a lista embarcada tem ali: as letras. (A troca nao compra fora da lista na Avalanche, e
        // `nearby` nem sugere; a linha e montada com os candidatos da lista de verdade.)
        let avalanche = try #require(Chain.find("avalanche"))
        let wormholeWBNB = "0x442f7f22b1ee2c842beaff52880d4573e9201158", multichainWBNB = "0x264c1383ea520f73dd837f915ef3a732e204a493"
        let wbnbContracts = list.contracts(on: avalanche, id: "wbnb", symbol: "wbnb")
        #expect(wbnbContracts == [wormholeWBNB, multichainWBNB])
        let wbnb = TradeCatalog.Suggestion(coinID: "wbnb", symbol: "WBNB", name: "Wrapped BNB", chainID: "avalanche",
                                           candidates: wbnbContracts.sorted())
        #expect(wbnb.logoID(list: list, memory: ContractReadingMemory()) == nil)
        // So a da Wormhole: ligada, a logo da WBNB (e a da Multichain que tira a logo do par).
        let wormholeOnly = TradeCatalog.Suggestion(coinID: "wbnb", symbol: "WBNB", name: "Wrapped BNB", chainID: "avalanche",
                                                   candidates: [wormholeWBNB])
        #expect(wormholeOnly.logoID(list: list, memory: ContractReadingMemory()) == "wbnb")
        // A UNI na Linea (um candidato, a ponte oficial) continua com a logo da Uniswap.
        let uni = try #require(TradeCatalog.nearby([Self.heldUNI], query: "uni", chain: Self.linea, list: list, custom: [], exclude: nil).first)
        #expect(uni.logoID(list: list, memory: ContractReadingMemory()) == "uniswap")
        // Alto risco no leitor de contrato em QUALQUER candidato: as letras.
        let risky = ContractReadingMemory()
        let wormholeAsset = Asset(chainID: "bnb", kind: try CustomToken.kind(chain: Self.bnb, address: Self.wormholeSHIB), symbol: "SHIB",
                                  name: "Shiba Inu", decimals: 0, coingeckoID: nil, isStablecoin: false, origin: .discovered)
        _ = risky.record(wormholeAsset.id, ContractRisk(findings: [.selfDestruct], subject: .token(listed: false)))
        #expect(shib.logoID(list: list, memory: risky) == nil)
        // Imitacao, isca ou moeda que fica em casa (montadas a mao; `nearby` nem as sugere): as letras.
        for (coinID, symbol, name) in [("shiba-inu", "USDT", "Tether USD"), ("shiba-inu", "SHIB", "Shiba Inu airdrop"), ("dogecoin", "DOGE", "Dogecoin")] {
            let made = TradeCatalog.Suggestion(coinID: coinID, symbol: symbol, name: name, chainID: "bnb", candidates: shib.candidates)
            #expect(made.logoID(list: list, memory: ContractReadingMemory()) == nil, "\(symbol) \(name)")
        }
        // Moeda que a lista embarcada nao tem, ou sem a lista: nada.
        let unknown = TradeCatalog.Suggestion(coinID: "moeda-que-nao-existe-na-lista-0", symbol: "SHIB", name: "Shiba Inu", chainID: "bnb",
                                              candidates: shib.candidates)
        #expect(unknown.logoID(list: list, memory: ContractReadingMemory()) == nil)
        #expect(foo.logoID(list: nil) == nil)
    }
}

/// Um relogio que o teste avanca.
final class ChainSearchClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
}
