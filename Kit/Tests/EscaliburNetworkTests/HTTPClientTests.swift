import EscaliburChains
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburNetwork

/// Um servidor de mentira: responde pelo caminho da URL.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        switch url.path {
        case "/pequeno":
            let body = Data("{\"ok\":true}".utf8)
            client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(body.count)"])!, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: body)
        case "/sem-tamanho":
            // Chunked: sem Content-Length, 5 MB em pedacos.
            client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!, cacheStoragePolicy: .notAllowed)
            let chunk = Data(repeating: 0x61, count: 256 * 1024)
            for _ in 0..<20 { client.urlProtocol(self, didLoad: chunk) }
        case "/anuncia-grande":
            client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(10 * 1024 * 1024)"])!, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: Data(repeating: 0x61, count: 1024))
        case "/erro":
            client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: [:])!, cacheStoragePolicy: .notAllowed)
        default:
            client.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Cliente HTTP: limites")
struct HTTPClientTests {
    let client = HTTPClient(protocolClasses: [StubProtocol.self], allowedHosts: ["stub.example"])

    @Test("Resposta pequena passa")
    func small() async throws {
        let data = try await client.get(URL(string: "https://stub.example/pequeno")!)
        #expect(data == Data("{\"ok\":true}".utf8))
    }

    @Test("Sem Content-Length, o corte acontece no meio do fluxo")
    func chunkedTooLarge() async {
        await #expect(throws: HTTPClient.Failure.tooLarge) {
            try await client.get(URL(string: "https://stub.example/sem-tamanho")!)
        }
    }

    @Test("Content-Length acima do limite e recusado antes do corpo")
    func announcedTooLarge() async {
        await #expect(throws: HTTPClient.Failure.tooLarge) {
            try await client.get(URL(string: "https://stub.example/anuncia-grande")!)
        }
    }

    @Test("Muitas leituras ao mesmo tempo num cliente novo: todas voltam, cada uma com a sua")
    func concurrentFreshClient() async throws {
        let fresh = HTTPClient(protocolClasses: [StubProtocol.self], allowedHosts: ["stub.example"])
        let answers = try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<64 {
                group.addTask { try await fresh.get(URL(string: "https://stub.example/pequeno")!) }
            }
            return try await group.reduce(into: [Data]()) { $0.append($1) }
        }
        #expect(answers.count == 64)
        #expect(answers.allSatisfy { $0 == Data("{\"ok\":true}".utf8) })
    }

    @Test("Status de erro e so HTTPS")
    func statusAndScheme() async {
        await #expect(throws: HTTPClient.Failure.status(503)) {
            try await client.get(URL(string: "https://stub.example/erro")!)
        }
        await #expect(throws: HTTPClient.Failure.hostNotAllowed) {
            try await client.get(URL(string: "http://stub.example/pequeno")!)
        }
    }

    @Test("Host fora da lista nao sai do aparelho")
    func hostNotAllowed() async {
        await #expect(throws: HTTPClient.Failure.hostNotAllowed) {
            try await client.get(URL(string: "https://outro.example/pequeno")!)
        }
        #expect(AllowedHosts.all.contains("mempool.space"))
        #expect(!AllowedHosts.all.contains("stub.example"))
        // Porta fora da 443, e o GitHub fora das logos da Trust Wallet (auditoria 6).
        await #expect(throws: HTTPClient.Failure.hostNotAllowed) {
            try await client.get(URL(string: "https://stub.example:8443/pequeno")!)
        }
        let raw = HTTPClient(protocolClasses: [StubProtocol.self], allowedHosts: ["raw.githubusercontent.com"])
        await #expect(throws: HTTPClient.Failure.hostNotAllowed) {
            try await raw.get(URL(string: "https://raw.githubusercontent.com/outra-conta/outro-repo/main/x.json")!)
        }
        // A 51234 so para os servidores da Ripple, que atendem JSON-RPC nela.
        #expect(HTTPClient.permits(URL(string: "https://s1.ripple.com:51234")!, allowedHosts: AllowedHosts.all))
        #expect(!HTTPClient.permits(URL(string: "https://s1.ripple.com:8443")!, allowedHosts: AllowedHosts.all))
        #expect(!HTTPClient.permits(URL(string: "https://xrplcluster.com:51234")!, allowedHosts: AllowedHosts.all))
        // Da Ankr, que atende dezenas de redes no mesmo host, so o XRP Ledger.
        #expect(Endpoints.xrpl.allSatisfy { HTTPClient.permits($0.baseURL, allowedHosts: AllowedHosts.all) })
        #expect(HTTPClient.permits(URL(string: "https://rpc.ankr.com/xrp_mainnet")!, allowedHosts: AllowedHosts.all))
        #expect(!HTTPClient.permits(URL(string: "https://rpc.ankr.com/eth")!, allowedHosts: AllowedHosts.all))
        #expect(!HTTPClient.permits(URL(string: "https://rpc.ankr.com/solana")!, allowedHosts: AllowedHosts.all))
    }

    /// Usuario ou senha no endereco e escape no caminho de host com prefixo nao passam; o caminho e
    /// conferido cru, como sai no pedido (auditoria de 23/11/2026).
    @Test("Sem usuario no endereco e sem escape no caminho com prefixo")
    func userAndEscapedPath() throws {
        let todos = AllowedHosts.all
        #expect(!HTTPClient.permits(URL(string: "https://eu@mempool.space/api/blocks")!, allowedHosts: todos))
        #expect(!HTTPClient.permits(URL(string: "https://eu:senha@mempool.space/api/blocks")!, allowedHosts: todos))
        #expect(!HTTPClient.permits(URL(string: "https://raw.githubusercontent.com/trustwallet/assets/../../outra-conta/x.json")!, allowedHosts: todos))
        #expect(!HTTPClient.permits(URL(string: "https://raw.githubusercontent.com/trustwallet/assets/%2e%2e/%2e%2e/outra-conta/x.json")!, allowedHosts: todos))
        #expect(!HTTPClient.permits(URL(string: "https://raw.githubusercontent.com/trustwallet/assets/%2E%2E/x")!, allowedHosts: todos))
        // A logo de verdade, como o TokenLogos monta, passa (tambem a do Sui, com `::` no nome da pasta).
        let token = try #require(TokenLogos.url(for: TokenLogosTests.asset(Chain.ethereum, .token(contract: "0xdac17f958d2ee523a2206206994597c13d831ec7"))))
        #expect(HTTPClient.permits(token, allowedHosts: todos))
        let sui = try #require(TokenLogos.url(for: TokenLogosTests.asset(Chain.sui, .token(contract: "0x2::sui::SUI"))))
        #expect(HTTPClient.permits(sui, allowedHosts: todos))
        // O host sem prefixo continua aceitando o escape no caminho (o parametro de consulta e o caminho de cada API).
        #expect(HTTPClient.permits(URL(string: "https://mempool.space/api/address/a%20b")!, allowedHosts: todos))
    }

    /// Todo endereco escrito no codigo do Kit e do app, de host da lista, passa pela regra do
    /// HTTPClient. A trava de porta da auditoria 6 recusou os dois servidores da Ripple na
    /// 51234 e nenhum teste viu: a XRP Ledger ficou com um servidor so no build 9.
    @Test("Todo endereco do codigo passa pela regra do HTTPClient")
    func everyCodedURLIsPermitted() throws {
        let raiz = URL(fileURLWithPath: caminhoNoAparelho(#filePath)).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let padrao = try Regex(#""(https://[A-Za-z0-9.-]+(?::[0-9]+)?[^"\\\s]*)"#)
        var conferidos = 0
        var recusados: [String] = []
        for pasta in ["Kit/Sources", "App/EscaliburWallet"] {
            let lista = FileManager.default.enumerator(at: raiz.appendingPathComponent(pasta), includingPropertiesForKeys: nil)
            while let arquivo = lista?.nextObject() as? URL {
                guard arquivo.pathExtension == "swift", let texto = try? String(contentsOf: arquivo, encoding: .utf8) else { continue }
                for linha in texto.split(separator: "\n") where !linha.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    for achado in linha.matches(of: padrao) {
                        guard let url = URL(string: String(achado.output[1].substring ?? "")), let host = url.host,
                              AllowedHosts.all.contains(host) else { continue }
                        conferidos += 1
                        if !HTTPClient.permits(url, allowedHosts: AllowedHosts.all) { recusados.append("\(arquivo.lastPathComponent): \(url)") }
                    }
                }
            }
        }
        #expect(conferidos > 100, "achou \(conferidos) enderecos")
        #expect(recusados.isEmpty, "recusados: \(recusados)")
    }

    @Test("Com uma tela de segredo aberta, nada sai; fechada, volta")
    func quiet() async throws {
        let quiet = HTTPClient(protocolClasses: [StubProtocol.self], allowedHosts: ["stub.example"])
        quiet.beginQuiet()
        quiet.beginQuiet()
        await #expect(throws: HTTPClient.Failure.offline) {
            try await quiet.get(URL(string: "https://stub.example/pequeno")!)
        }
        quiet.endQuiet()
        // Duas telas abertas, uma fechada: continua em silencio.
        #expect(quiet.isQuiet)
        await #expect(throws: HTTPClient.Failure.offline) {
            try await quiet.get(URL(string: "https://stub.example/pequeno")!)
        }
        quiet.endQuiet()
        #expect(!quiet.isQuiet)
        let data = try await quiet.get(URL(string: "https://stub.example/pequeno")!)
        #expect(data == Data("{\"ok\":true}".utf8))
    }

    final class Finished: @unchecked Sendable {
        private let lock = NSLock()
        private var total = 0, asCancelled = 0
        var count: Int { lock.withLock { total } }
        var cancelled: Int { lock.withLock { asCancelled } }
        func add(cancelled: Bool) { lock.withLock { total += 1; if cancelled { asCancelled += 1 } } }
    }

    /// Conta os pedidos que chegaram a sair.
    final class CountingStub: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) private static var started = 0
        private static let lock = NSLock()
        static var count: Int { lock.withLock { started } }
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.lock.withLock { Self.started += 1 }
            guard let url = request.url, let client else { return }
            client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!,
                               cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: Data("{}".utf8))
            client.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    /// O pedido de uma tarefa ja cancelada (a fonte que a leitura agrupada largou bem quando ia sair, 15/12/2026): o
    /// `onCancel` rodava o `task.cancel()` antes do registro, o URLSession podia entregar o fim antes dele, e quem pediu
    /// esperava para sempre (cerca de 1 em 1.700 na sonda; a suite inteira parou num deles). Agora nem sai, e termina na
    /// hora, com o erro do cancelado de sempre, como no caminho do Android.
    @Test("Pedido de tarefa ja cancelada: termina na hora, como cancelado, e nao sai do aparelho")
    func cancelledBeforeStart() async throws {
        let client = HTTPClient(protocolClasses: [CountingStub.self], allowedHosts: ["stub.example"])
        let url = URL(string: "https://stub.example/x")!
        // Oito de cada vez (assim o pedido preso aparecia na sonda; todos de uma vez, nao), em tarefas soltas e nao num
        // grupo: o pedido preso para sempre nao prende o teste (o grupo esperaria por ele), e o teste falha em vez de parar a
        // suite. O prazo so conta se algum ficar preso; com todos terminando, cada rodada sai assim que o ultimo termina.
        let finished = Finished()
        var launched = 0
        for _ in 0..<2_500 {
            for _ in 0..<8 {
                launched += 1
                Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    var cancelled = false
                    do { _ = try await client.post(url, json: Data("{}".utf8)) } catch { cancelled = error as? HTTPClient.Failure == .invalidResponse }
                    finished.add(cancelled: cancelled)
                }
            }
            let start = ContinuousClock.now
            while finished.count < launched, ContinuousClock.now - start < .seconds(30) { try await Task.sleep(for: .milliseconds(1)) }
            guard finished.count == launched else { break }
        }
        #expect(finished.count == launched, "\(launched - finished.count) pedido(s) preso(s) para sempre")
        #expect(finished.cancelled == finished.count)
        #expect(CountingStub.count == 0)
        // O mesmo cliente, sem cancelamento: sai e volta.
        #expect(try await client.post(url, json: Data("{}".utf8)) == Data("{}".utf8))
        #expect(CountingStub.count == 1)
    }
}
