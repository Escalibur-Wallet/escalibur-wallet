import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburChains
@testable import EscaliburNetwork
import EscaliburCore

/// A 1inch ligada so dentro do teste: com `OneInchProtocol.enabled` desligado nesta versao, as suites que exercitam a logica
/// real da 1inch a ligam por tarefa (`@TaskLocal`), sem mexer no que as outras suites, em paralelo, veem.
struct OneInchOn: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await OneInchProtocol.$enabledForTesting.withValue(true) { try await function() }
    }
}

extension Trait where Self == OneInchOn {
    static var oneInchOn: Self { OneInchOn() }
}

/// Um api.1inch.com de mentira que conta os pedidos que chegam e responde uma lista vazia.
final class OneInchCountingStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen = 0
    static var requests: Int { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.withLock { Self.seen += 1 }
        guard let url = request.url, let client else { return }
        let body = Data("{\"items\":[],\"meta\":{\"hasMore\":false}}".utf8)
        client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                             headerFields: ["Content-Length": "\(body.count)"])!,
                           cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: body)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// O interruptor desligado (29/11/2026): nenhum pedido sai do cliente da 1inch, nem com chave, rede da 1inch e dono certos.
@Suite("1inch desligada: nenhum pedido a api.1inch.com", .serialized)
struct OneInchClientSwitchOffTests {
    @Test("Lista, consulta e envio recusados antes da rede; ligada, o mesmo cliente chega ao servidor")
    func noRequestLeaves() async throws {
        let http = HTTPClient(protocolClasses: [OneInchCountingStub.self], allowedHosts: ["api.1inch.com"])
        let client = OneInchClient(client: http, key: "chave-de-teste")
        let owner = OneInchClientTests.owner
        let before = OneInchCountingStub.requests

        for chain in [Chain.ethereum, .base, .arbitrum] {
            await #expect(throws: OneInchClientError.unsupportedChain) { _ = try await client.openOrders(owner: owner, chain: chain) }
            await #expect(throws: OneInchClientError.unsupportedChain) { _ = try await client.orders(owner: owner, chain: chain, statuses: "1,2,3") }
            await #expect(throws: OneInchClientError.unsupportedChain) {
                _ = try await client.order(hash: [UInt8](repeating: 7, count: 32), owner: owner, chain: chain)
            }
        }
        // O envio: a ordem montada com a 1inch ligada, enviada com ela desligada. A rede e a primeira conferencia.
        let order = try await OneInchProtocol.$enabledForTesting.withValue(true) { try OneInchClientTests.sibling() }
        let hash = try order.orderHash()
        let plan = OneInchLimitOrderPlan(
            signingPlan: SigningPlan(walletID: UUID(), chain: .ethereum, review: PlanReview(kind: .limitOrder, title: "", lines: []), transactions: []),
            order: order, orderHash: hash, cowUID: OneInchClientTests.uid)
        let signature = SignedTransaction(chainID: "1", raw: [UInt8](repeating: 1, count: 64) + [27], encoded: "", id: Hex.encode(hash, prefix: true))
        await #expect(throws: OneInchClientError.unsupportedChain) { try await client.submit(plan, signature: signature, owner: owner) }
        #expect(OneInchCountingStub.requests == before)

        // O controle: ligada, o mesmo cliente faz o pedido (o contador conta de verdade).
        let listed = try await OneInchProtocol.$enabledForTesting.withValue(true) {
            try await client.openOrders(owner: owner, chain: .ethereum)
        }
        #expect(listed.orders.isEmpty)
        #expect(OneInchCountingStub.requests == before + 1)
    }
}
