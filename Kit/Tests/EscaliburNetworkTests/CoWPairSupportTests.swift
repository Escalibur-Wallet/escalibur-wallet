@testable import EscaliburChains
import EscaliburCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburNetwork

/// A resposta da CoW a cotacao publica, por caminho do pedido.
final class CoWSupportStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var answer: (Int, Data)?
    nonisolated(unsafe) private static var bodies: [Data] = []
    private static let lock = NSLock()

    static func set(_ status: Int, _ body: String) { lock.withLock { answer = (status, Data(body.utf8)); bodies = [] } }
    static func fail() { lock.withLock { answer = nil; bodies = [] } }
    static var sent: [Data] { lock.withLock { bodies } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        let answer = Self.lock.withLock { () -> (Int, Data)? in
            Self.bodies.append(body)
            return Self.answer
        }
        guard let answer else {
            client.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: answer.0, httpVersion: "HTTP/1.1", headerFields: [:])!,
                           cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: answer.1)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// A CoW negocia o par? Perguntado por uma cotacao publica antes de qualquer assinatura (pedido do dono em 08/12/2026: a
/// ordem de compra do KISHU so falhava depois de ele assinar e pagar as autorizacoes).
@Suite("CoW: o par e negociado? A recusa do token chega antes de qualquer assinatura", .serialized)
struct CoWPairSupportTests {
    static let usdt = try! EVMAddress("0xdAC17F958D2ee523a2206206994597C13D831ec7")
    static let kishu = try! EVMAddress("0xA2b4C0Af19cC16a6CfAcCe81F192B024d625817D")
    static let shib = try! EVMAddress("0x95aD61b0a150d79219dCF64E1E6Cc01f0B64C4cE")
    static let from = try! EVMAddress("0x1111111111111111111111111111111111111111")

    static var client: CoWClient { CoWClient(client: HTTPClient(protocolClasses: [CoWSupportStub.self], allowedHosts: ["api.cow.fi"])) }

    static func ask() async -> CoWPairSupport {
        await client.pairSupport(sellToken: usdt, buyToken: kishu, sellAmount: 10_000_000, from: from, chain: .ethereum)
    }

    @Test("Cada recusa de token vira \"nao negocia\", com o tipo dela", arguments: [
        "UnsupportedToken", "UnsupportedBuyTokenDestination", "UnsupportedSellTokenSource", "TransferSimulationFailed",
    ])
    func refusals(type: String) async {
        CoWSupportStub.set(400, #"{"errorType":"\#(type)","description":"Token 0xa2b4 is unsupported: token is deny listed"}"#)
        #expect(await Self.ask() == .unsupported(type))
    }

    @Test("Cotou, sem liquidez ou valor menor que a taxa: o token passa. Nada do texto livre do servidor decide")
    func supported() async {
        CoWSupportStub.set(200, #"{"quote":{}}"#)
        #expect(await Self.ask() == .supported)
        for type in ["NoLiquidity", "SellAmountDoesNotCoverFee", "QuoteNotVerified"] {
            CoWSupportStub.set(400, #"{"errorType":"\#(type)","description":"UnsupportedToken"}"#)
            #expect(await Self.ask() == .supported)
        }
    }

    @Test("Sem resposta, erro do servidor ou recusa sem tipo: nada e afirmado, e nada e bloqueado")
    func unknown() async {
        CoWSupportStub.fail()
        #expect(await Self.ask() == .unknown)
        CoWSupportStub.set(503, "")
        #expect(await Self.ask() == .unknown)
        CoWSupportStub.set(400, "<html>")
        #expect(await Self.ask() == .unknown)
        // Rede sem CoW: nem pergunta.
        #expect(await Self.client.pairSupport(sellToken: Self.usdt, buyToken: Self.kishu, sellAmount: 1, from: Self.from, chain: .tron) == .unknown)
    }

    @Test("O pedido leva o endereco dado (o sorteado), o par e o valor, e nenhum outro endereco")
    func requestBody() async throws {
        CoWSupportStub.set(200, "{}")
        _ = await Self.ask()
        let body = try #require(CoWSupportStub.sent.first)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: String])
        #expect(json["from"] == "0x1111111111111111111111111111111111111111")
        #expect(json["sellToken"] == "0xdac17f958d2ee523a2206206994597c13d831ec7")
        #expect(json["buyToken"] == "0xa2b4c0af19cc16a6cfacce81f192b024d625817d")
        #expect(json["sellAmountBeforeFee"] == "10000000" && json["kind"] == "sell")
        #expect(json["receiver"] == nil)
    }

    @Test("Ao vivo, so leitura: a CoW recusa o KISHU e negocia o SHIB; a sonda mede a taxa do KISHU e nenhuma no SHIB",
          .enabled(if: ProcessInfo.processInfo.environment["ESCALIBUR_REDE"] == "1"))
    func live() async throws {
        let cow = CoWClient()
        let kishu = await cow.pairSupport(sellToken: Self.usdt, buyToken: Self.kishu, sellAmount: 10_000_000, from: Self.from, chain: .ethereum)
        #expect(kishu == .unsupported("UnsupportedToken"))
        let sold = await cow.pairSupport(sellToken: Self.kishu, buyToken: Self.usdt, sellAmount: BigUInt.power(of: 10, 18), from: Self.from, chain: .ethereum)
        #expect(sold == .unsupported("UnsupportedToken"))
        let shib = await cow.pairSupport(sellToken: Self.usdt, buyToken: Self.shib, sellAmount: 10_000_000, from: Self.from, chain: .ethereum)
        #expect(shib == .supported)
        let reader = TradeStateReader()
        #expect(try await reader.transferLosesAmount(chain: .ethereum, token: Self.kishu) == true)
        #expect(try await reader.transferLosesAmount(chain: .ethereum, token: Self.shib) == false)
    }
}
