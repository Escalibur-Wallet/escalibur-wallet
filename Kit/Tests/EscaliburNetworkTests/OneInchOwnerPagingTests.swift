import EscaliburChains
import EscaliburCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburNetwork

/// Auditoria 3 de 17/12/2026, M-B: a lista do dono na 1inch le ate o teto de paginas, e o cursor que ainda aponta para mais
/// depois do teto e lista incompleta (nunca a parte lida, que dava "ausente" a uma ordem aceita fora do corte).
@Suite("Rede: a lista do dono na 1inch, pagina a pagina", .serialized, .oneInchOn)
struct OneInchOwnerPagingTests {
    typealias C = OneInchClientTests

    static func client() -> OneInchClient {
        let http = HTTPClient(protocolClasses: [OneInchPagingStub.self], allowedHosts: ["api.1inch.com"])
        return OneInchClient(client: http, key: "chave-de-teste", limiter: LimiterClock().limiter(perMinute: 6_000, burst: 100))
    }

    @Test("O cursor que ainda aponta para mais depois de 20 paginas: OneInchOwnerListIncomplete, nunca a lista pela metade")
    func cursorBeyondCapIsIncomplete() async throws {
        OneInchPagingStub.reset(pagesWithMore: .max)
        await #expect(throws: OneInchOwnerListIncomplete(pagesRead: OneInchClient.ownerPageCap)) {
            _ = try await Self.client().orders(owner: C.owner, chain: .ethereum, statuses: "1,2,3")
        }
        #expect(OneInchPagingStub.requests == OneInchClient.ownerPageCap)
        #expect(OneInchClient.ownerPageCap == 20 && OneInchClient.ownerPageSize == 100)
        // A lista das abertas (a soma da autorizacao, as faixas conhecidas) tambem: falha, nunca a soma parcial.
        OneInchPagingStub.reset(pagesWithMore: .max)
        await #expect(throws: OneInchOwnerListIncomplete.self) { _ = try await Self.client().openOrders(owner: C.owner, chain: .ethereum) }
    }

    @Test("Dentro do teto (antes, 5 paginas cortavam calado): a ordem da 7a pagina entra; a ultima pagina sem cursor encerra")
    func pagesPastTheOldCap() async throws {
        OneInchPagingStub.reset(pagesWithMore: 6, lastItem: try C.item(try C.sibling()))
        let list = try await Self.client().orders(owner: C.owner, chain: .ethereum, statuses: "1,2,3")
        #expect(OneInchPagingStub.requests == 7)
        #expect(list.orders.map(\.orderHash) == [try C.sibling().orderHash()])
        #expect(OneInchPagingStub.cursors.dropFirst().allSatisfy { $0 != nil })
        // Exatamente no teto (20 paginas, a ultima sem cursor): inteira.
        OneInchPagingStub.reset(pagesWithMore: OneInchClient.ownerPageCap - 1)
        _ = try await Self.client().orders(owner: C.owner, chain: .ethereum, statuses: "1,2,3")
        #expect(OneInchPagingStub.requests == OneInchClient.ownerPageCap)
    }

    // MARK: Auditoria 4 de 17/12/2026, L-4

    @Test("L-4: 'tem mais' sem cursor, e a lista pura do tamanho de uma pagina: incompleta, nunca a lista inteira")
    func pagingFieldsAreNotTrusted() async throws {
        let item = try C.item(try C.sibling())
        OneInchPagingStub.serve([["items": [item], "meta": ["hasMore": true]] as [String: Any]])
        await #expect(throws: OneInchOwnerListIncomplete(pagesRead: 1)) {
            _ = try await Self.client().orders(owner: C.owner, chain: .ethereum, statuses: "1,2,3")
        }
        OneInchPagingStub.serve([["items": [item], "meta": ["hasMore": true, "nextCursor": ""]] as [String: Any]])
        await #expect(throws: OneInchOwnerListIncomplete(pagesRead: 1)) {
            _ = try await Self.client().orders(owner: C.owner, chain: .ethereum, statuses: "1,2,3")
        }
        OneInchPagingStub.serve([Array(repeating: item, count: OneInchClient.ownerPageSize)])
        await #expect(throws: OneInchOwnerListIncomplete(pagesRead: 1)) {
            _ = try await Self.client().orders(owner: C.owner, chain: .ethereum, statuses: "1,2,3")
        }
        // A lista pura menor que uma pagina continua valendo (e cada ordem conta uma vez).
        OneInchPagingStub.serve([[item, item]])
        let short = try await Self.client().orders(owner: C.owner, chain: .ethereum, statuses: "1,2,3")
        #expect(short.orders.count == 1)
    }

    @Test("L-4: a pagina repetida nao multiplica a soma (cada hash uma vez); o cursor repetido e lista incompleta")
    func repeatedPagesAndCursors() async throws {
        let item = try C.item(try C.sibling())
        OneInchPagingStub.serve([
            ["items": [item], "meta": ["hasMore": true, "nextCursor": "c1"]] as [String: Any],
            ["items": [item], "meta": ["hasMore": true, "nextCursor": "c2"]] as [String: Any],
            ["items": [item], "meta": ["hasMore": false]] as [String: Any],
        ])
        let list = try await Self.client().orders(owner: C.owner, chain: .ethereum, statuses: "1,2,3")
        #expect(list.orders.count == 1 && OneInchPagingStub.requests == 3)
        OneInchPagingStub.serve([["items": [item], "meta": ["hasMore": true, "nextCursor": "mesmo"]] as [String: Any]])
        await #expect(throws: OneInchOwnerListIncomplete(pagesRead: 2)) {
            _ = try await Self.client().orders(owner: C.owner, chain: .ethereum, statuses: "1,2,3")
        }
        #expect(OneInchPagingStub.requests == 2)
    }
}

/// Um api.1inch.com de mentira: as primeiras `pagesWithMore` paginas vem vazias com `hasMore` e um cursor; a seguinte, sem
/// cursor, com `lastItem` (se houver).
final class OneInchPagingStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: [String?] = []
    nonisolated(unsafe) private static var more = 0
    nonisolated(unsafe) private static var last: [String: Any]?
    /// Auditoria 4: as respostas exatas, em ordem (a ultima se repete); nil, as paginas de sempre.
    nonisolated(unsafe) private static var scripted: [Any]?
    static var requests: Int { lock.withLock { seen.count } }
    static var cursors: [String?] { lock.withLock { seen } }

    static func serve(_ pages: [Any]) {
        lock.withLock {
            seen = []
            scripted = pages
        }
    }

    static func reset(pagesWithMore: Int, lastItem: [String: Any]? = nil) {
        lock.withLock {
            scripted = nil
            seen = []
            more = pagesWithMore
            last = lastItem
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        let cursor = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "cursor" }?.value
        let (index, hasMore, item, script): (Int, Bool, [String: Any]?, Any?) = Self.lock.withLock {
            Self.seen.append(cursor)
            let index = Self.seen.count - 1
            return (index, index < Self.more, Self.last, Self.scripted.map { $0[min(index, $0.count - 1)] })
        }
        let object: Any = script ?? (hasMore
            ? ["items": [], "meta": ["hasMore": true, "nextCursor": "c\(index + 1)"]]
            : ["items": item.map { [$0] } ?? [], "meta": ["hasMore": false]])
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                             headerFields: ["Content-Length": "\(body.count)"])!,
                           cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: body)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
