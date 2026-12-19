import EscaliburChains
import EscaliburCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburNetwork

/// Auditoria de 17/12/2026, H1: a lista do dono na CoW vem em paginas (todas as ordens, de qualquer estado, da mais nova para
/// a mais velha). A carteira le ate a pagina menor que o limite; a pagina que falha ou o teto: lista incompleta, nunca metade.
@Suite("Rede: a lista do dono na CoW, pagina a pagina")
struct CoWOwnerPagingTests {
    typealias S = TradeNetworkSupport

    /// A ordem real gravada com outro `sellAmount` e outro estado, com o UID refeito (digesto + dono + validTo).
    static func order(_ index: Int, status: String) throws -> [String: Any] {
        var order = try JSONSerialization.jsonObject(with: try S.fixture("cow-base-order-limit")) as! [String: Any]
        let owner = try EVMAddress(order["owner"] as! String)
        let validTo = UInt32(order["validTo"] as! Int)
        let sell = BigUInt(1_000 + index)
        let digest = try CoWOrder.listedDigest(
            chain: .base, sellToken: try EVMAddress(order["sellToken"] as! String), buyToken: try EVMAddress(order["buyToken"] as! String),
            receiver: try EVMAddress(order["receiver"] as! String), sellAmount: sell,
            buyAmount: BigUInt(decimal: order["buyAmount"] as! String)!, validTo: validTo,
            appData: Hex.decode(String((order["appData"] as! String).dropFirst(2)))!, feeAmount: 0, kind: "sell",
            partiallyFillable: true, sellTokenBalance: "erc20", buyTokenBalance: "erc20")
        let uid = digest + owner.bytes + [UInt8(validTo >> 24), UInt8((validTo >> 16) & 0xff), UInt8((validTo >> 8) & 0xff), UInt8(validTo & 0xff)]
        order["uid"] = Hex.encode(uid, prefix: true)
        order["sellAmount"] = sell.decimalString
        order["status"] = status
        order["executedSellAmount"] = "0"
        return order
    }

    static var owner: EVMAddress { get throws {
        let order = try JSONSerialization.jsonObject(with: try S.fixture("cow-base-order-limit")) as! [String: Any]
        return try EVMAddress(order["owner"] as! String)
    } }

    /// O livro de mentira: `orders` na ordem da API (a mais nova primeiro), servido por `offset` e `limit`.
    final class Book: @unchecked Sendable {
        let lock = NSLock()
        var orders: [[String: Any]]
        var failAtOffset: Int?
        var asked: [(Int, Int)] = []
        /// Entra no topo (a mais nova) logo antes de servir esta pagina.
        var insertBefore: (offset: Int, order: [String: Any])?
        init(_ orders: [[String: Any]]) { self.orders = orders }
        func page(_ offset: Int, _ limit: Int) throws -> Data {
            let slice: [[String: Any]] = try lock.withLock {
                asked.append((offset, limit))
                if let insert = insertBefore, insert.offset == offset { orders.insert(insert.order, at: 0) }
                if failAtOffset == offset { throw HTTPClient.Failure.status(503) }
                return Array(orders.dropFirst(offset).prefix(limit))
            }
            return try JSONSerialization.data(withJSONObject: slice)
        }
    }

    @Test("Duas paginas e meia: as abertas da terceira pagina (as mais velhas) entram; a leitura para na pagina menor")
    func twoAndAHalfPages() async throws {
        // 10 por pagina, 25 ordens: abertas so as pares; as da ultima pagina sao as mais velhas.
        let orders = try (0..<25).map { try Self.order($0, status: $0 % 2 == 0 ? "open" : "fulfilled") }
        let book = Book(orders)
        let open = try await CoWClient.pagedOpenOrders(owner: try Self.owner, chain: .base, limit: 10, cap: 20) { try book.page($0, $1) }
        #expect(open.count == 13)
        #expect(open.map(\.sellAmount).contains(BigUInt(1_024)))
        // A terceira (5 ordens) nao encerra mais: so a pagina vazia (auditoria 3, INFO i).
        #expect(book.asked.map(\.0) == [0, 10, 20, 25])
        // A soma sai da lista inteira: sem as mais velhas faltariam 1020, 1022 e 1024.
        let total = open.reduce(BigUInt()) { $0 + $1.remainingSellAmount }
        #expect(total == (0..<25).filter { $0 % 2 == 0 }.reduce(BigUInt()) { $0 + BigUInt(1_000 + $1) })
        // Exatamente cheia (20 em 10 por pagina): a terceira pagina vem vazia e encerra.
        let full = Book(Array(orders.prefix(20)))
        _ = try await CoWClient.pagedOpenOrders(owner: try Self.owner, chain: .base, limit: 10, cap: 20) { try full.page($0, $1) }
        #expect(full.asked.map(\.0) == [0, 10, 20])
    }

    @Test("Uma ordem nova entre duas paginas empurra a lista: a repetida conta uma vez")
    func shiftedPageCountsOnce() async throws {
        let orders = try (0..<15).map { try Self.order($0, status: "open") }
        let book = Book(orders)
        // Depois da primeira pagina, uma ordem nova entra no topo.
        book.insertBefore = (10, try Self.order(99, status: "open"))
        let open = try await CoWClient.pagedOpenOrders(owner: try Self.owner, chain: .base, limit: 10, cap: 20) { try book.page($0, $1) }
        #expect(open.count == 15)
        #expect(Set(open.map(\.uid)).count == 15)
        #expect(!open.map(\.sellAmount).contains(BigUInt(1_099)))
    }

    @Test("Uma pagina depois da primeira falha: lista incompleta, nunca a parte lida; a primeira que falha devolve o erro dela")
    func failingPage() async throws {
        let orders = try (0..<25).map { try Self.order($0, status: "open") }
        let book = Book(orders)
        book.failAtOffset = 10
        await #expect(throws: CoWOwnerListIncomplete(reason: .pageFailed, pagesRead: 1)) {
            _ = try await CoWClient.pagedOpenOrders(owner: try Self.owner, chain: .base, limit: 10, cap: 20) { try book.page($0, $1) }
        }
        book.failAtOffset = 0
        await #expect(throws: HTTPClient.Failure.status(503)) {
            _ = try await CoWClient.pagedOpenOrders(owner: try Self.owner, chain: .base, limit: 10, cap: 20) { try book.page($0, $1) }
        }
    }

    @Test("O teto de paginas: cheia ate o teto, a lista e dada como incompleta")
    func pageCap() async throws {
        let orders = try (0..<40).map { try Self.order($0, status: "open") }
        let book = Book(orders)
        await #expect(throws: CoWOwnerListIncomplete(reason: .pageCap, pagesRead: 3)) {
            _ = try await CoWClient.pagedOpenOrders(owner: try Self.owner, chain: .base, limit: 10, cap: 3) { try book.page($0, $1) }
        }
        // Tres paginas com ordens e a quarta, que devia vir vazia, ainda com ordens.
        #expect(book.asked.count == 4)
        // Trinta ordens em tres paginas cheias: a quarta vem vazia e a lista esta inteira, no teto.
        let exact = Book(Array(orders.prefix(30)))
        let all = try await CoWClient.pagedOpenOrders(owner: try Self.owner, chain: .base, limit: 10, cap: 3) { try exact.page($0, $1) }
        #expect(all.count == 30 && exact.asked.map(\.0) == [0, 10, 20, 30])
        #expect(CoWClient.ownerPageLimit == 1_000 && CoWClient.ownerPageCap == 20)
    }

    @Test("Auditoria 3, INFO i: um servidor que devolve menos que o limite por pagina nao corta a lista; a vazia encerra")
    func shortPagesDoNotTruncate() async throws {
        // O servidor serve 7 por pagina mesmo com limit 10: antes a primeira pagina (7 < 10) encerrava com 7 de 25.
        final class Short: @unchecked Sendable {
            let book: Book
            init(_ book: Book) { self.book = book }
            func page(_ offset: Int, _ limit: Int) throws -> Data { try book.page(offset, min(limit, 7)) }
        }
        let orders = try (0..<25).map { try Self.order($0, status: "open") }
        let short = Short(Book(orders))
        let open = try await CoWClient.pagedOpenOrders(owner: try Self.owner, chain: .base, limit: 10, cap: 20) { try short.page($0, $1) }
        #expect(open.count == 25)
        #expect(short.book.asked.map(\.0) == [0, 7, 14, 21, 25])
        // A pagina vazia de conferir que falha: incompleta, nunca as 25 como inteiras.
        let failing = Short(Book(orders))
        failing.book.failAtOffset = 25
        await #expect(throws: CoWOwnerListIncomplete(reason: .pageFailed, pagesRead: 4)) {
            _ = try await CoWClient.pagedOpenOrders(owner: try Self.owner, chain: .base, limit: 10, cap: 20) { try failing.page($0, $1) }
        }
    }

    @Test("O pedido pela rede leva offset e limit de 1000")
    func wireQuery() async throws {
        let http = HTTPClient(protocolClasses: [CoWPagingStub.self], allowedHosts: ["api.cow.fi"])
        let client = CoWClient(client: http)
        _ = try await client.openOrders(owner: try Self.owner, chain: .base)
        let query = try #require(CoWPagingStub.lastURL?.query)
        #expect(query.contains("offset=0") && query.contains("limit=1000"))
    }
}

final class CoWPagingStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var lastURL: URL?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lastURL = request.url
        let body = Data("[]".utf8)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                                             headerFields: ["Content-Length": "\(body.count)", "Content-Type": "application/json"])!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
