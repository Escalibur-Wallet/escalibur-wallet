import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburWallet

/// A cotacao do bitcoin nas moedas (a que deixa tocar no preco e ver na outra moeda) pedida de novo fora da leitura da
/// carteira: sem ela, o toque se perdia ate a proxima atualizacao da Carteira (c-112). Um pedido por vez, nada quando ja
/// esta completa, e de novo depois de uma falha. O Mercado do teste responde por um `URLProtocol`, sem rede.
@MainActor
@Suite(.serialized)
struct ReferencePricesTests {
    func portfolio() -> Portfolio {
        ReferenceStub.reset()
        return Portfolio(referenceMarket: MarketService(client: .debugReplacingTransport(with: ReferenceStub.self)))
    }

    @Test func completeOnlyWithTheThreeCurrencies() {
        #expect(!Portfolio.hasReferencePrices([:], base: "brl"))
        #expect(!Portfolio.hasReferencePrices(["brl": 1, "usd": 1], base: "brl"))
        #expect(!Portfolio.hasReferencePrices(["brl": 1, "usd": 0, "eur": 1], base: "brl"))
        #expect(Portfolio.hasReferencePrices(["brl": 1, "usd": 1, "eur": 1], base: "usd"))
    }

    @Test func oneFetchForConcurrentCallsAndNoneWhenComplete() async throws {
        let portfolio = portfolio()
        #expect(portfolio.convert(1, to: .usd, base: .brl) == nil)
        async let first: Void = portfolio.ensureReferencePrices(base: "brl")
        async let second: Void = portfolio.ensureReferencePrices(base: "brl")
        _ = await (first, second)
        // Desde 17/12/2026 (f5f79a62) o Mercado pede o bitcoin em real, dolar e euro numa chamada so ao CoinGecko e guarda
        // as outras duas no cache: o dolar traz o euro e o real, que nao saem de novo. Um pedido, e nao dois (um por quem
        // chamou). Conta so os do CoinGecko: com a maquina carregada, a reserva (CoinPaprika, que o teste recusa) pode sair
        // pelo prazo de 1,5 s e nao e o assunto aqui.
        #expect(ReferenceStub.geckoCount == 1)
        let usd = try #require(portfolio.convert(1, to: .usd, base: .brl))
        #expect(abs(usd - ReferenceStub.prices["usd"]! / ReferenceStub.prices["brl"]!) < 1e-12)
        let eur = try #require(portfolio.convert(1, to: .eur, base: .brl))
        #expect(abs(eur - ReferenceStub.prices["eur"]! / ReferenceStub.prices["brl"]!) < 1e-12)
        let before = ReferenceStub.count
        await portfolio.ensureReferencePrices(base: "brl")
        #expect(ReferenceStub.count == before)
    }

    @Test func failureLeavesItMissingAndTheNextCallAsksAgain() async {
        let portfolio = portfolio()
        ReferenceStub.offline = true
        await portfolio.ensureReferencePrices(base: "brl")
        #expect(portfolio.convert(1, to: .usd, base: .brl) == nil)
        ReferenceStub.offline = false
        await portfolio.ensureReferencePrices(base: "brl")
        #expect(portfolio.convert(1, to: .usd, base: .brl) != nil)
    }
}

/// O CoinGecko do teste: o preco do bitcoin em cada moeda pedida (`vs_currencies` com uma ou mais, separadas por virgula,
/// como o Mercado pede desde 17/12/2026), ou sem internet. Qualquer outro pedido (a reserva do CoinPaprika) falha.
final class ReferenceStub: URLProtocol, @unchecked Sendable {
    static let prices = ["brl": 274_036.94, "usd": 47_695.45, "eur": 44_238.19]
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests = 0
    nonisolated(unsafe) private static var geckoRequests = 0
    nonisolated(unsafe) private static var refusing = false

    /// Todos os pedidos, de qualquer fonte.
    static var count: Int { lock.withLock { requests } }
    /// So os pedidos ao `simple/price` do CoinGecko.
    static var geckoCount: Int { lock.withLock { geckoRequests } }
    static var offline: Bool {
        get { lock.withLock { refusing } }
        set { lock.withLock { refusing = newValue } }
    }
    static func reset() { lock.withLock { requests = 0; geckoRequests = 0; refusing = false } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url
        let gecko = url?.host == "api.coingecko.com" && url?.path.hasSuffix("/simple/price") == true
        let refused = Self.lock.withLock { () -> Bool in
            Self.requests += 1
            if gecko { Self.geckoRequests += 1 }
            return Self.refusing
        }
        guard !refused, gecko, let url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.first(where: { $0.name == "ids" })?.value == "bitcoin",
              let currencies = items.first(where: { $0.name == "vs_currencies" })?.value?.split(separator: ",").map(String.init),
              !currencies.isEmpty, currencies.allSatisfy({ Self.prices[$0] != nil }),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let fields = currencies.map { #""\#($0)":\#(Self.prices[$0]!),"\#($0)_24h_change":1.5"# }.joined(separator: ",")
        let body = Data(#"{"bitcoin":{\#(fields)}}"#.utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
