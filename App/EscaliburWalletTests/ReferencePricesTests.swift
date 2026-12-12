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
        // usd e eur (as outras) e a do real: tres pedidos, e nao seis.
        #expect(ReferenceStub.count == 3)
        let usd = try #require(portfolio.convert(1, to: .usd, base: .brl))
        #expect(abs(usd - ReferenceStub.prices["usd"]! / ReferenceStub.prices["brl"]!) < 1e-12)
        #expect(portfolio.convert(1, to: .eur, base: .brl) != nil)
        await portfolio.ensureReferencePrices(base: "brl")
        #expect(ReferenceStub.count == 3)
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

/// O CoinGecko do teste: o preco do bitcoin na moeda pedida, ou sem internet.
final class ReferenceStub: URLProtocol, @unchecked Sendable {
    static let prices = ["brl": 274_036.94, "usd": 47_695.45, "eur": 44_238.19]
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests = 0
    nonisolated(unsafe) private static var refusing = false

    static var count: Int { lock.withLock { requests } }
    static var offline: Bool {
        get { lock.withLock { refusing } }
        set { lock.withLock { refusing = newValue } }
    }
    static func reset() { lock.withLock { requests = 0; refusing = false } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let refused = Self.lock.withLock { () -> Bool in
            Self.requests += 1
            return Self.refusing
        }
        guard !refused, let url = request.url, url.host == "api.coingecko.com", url.path.hasSuffix("/simple/price"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.first(where: { $0.name == "ids" })?.value == "bitcoin",
              let currency = items.first(where: { $0.name == "vs_currencies" })?.value,
              let price = Self.prices[currency],
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let body = Data(#"{"bitcoin":{"\#(currency)":\#(price),"\#(currency)_24h_change":1.5}}"#.utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
