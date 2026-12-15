// No Android, o caminho de toda requisicao do HTTPClient. Nos testes (DEBUG) compila tambem no Mac, para o mesmo caminho
// (`HTTPClient.performOnAndroid`) rodar la com um transporte de mentira; o Release do iOS nem compila isto.
#if os(Android) || DEBUG
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// O transporte do HTTPClient no Android.
///
/// O URLSession do Swift SDK para Android fala pela libcurl dele, que aceitava TLS 1.0 e 1.1 e
/// nao tem opcao de TLS minimo (conferido no emulador contra o badssl.com, 20/10/2026). No
/// Android a requisicao sai pelo HttpsURLConnection do proprio sistema, so com TLS 1.2 e 1.3,
/// que o app instala ao abrir (`install`). Sem transporte instalado nenhuma requisicao sai:
/// nao ha volta para a libcurl.
///
/// O HTTPClient continua decidindo tudo o que decide no iOS: hosts, portas, caminhos, tamanho
/// da resposta, recusa de redirecionamento e silencio. O transporte so leva e traz.
///
/// O HTTPClient chama o transporte direto (`HTTPClient.performOnAndroid`), sem o URLSession do Swift SDK no meio
/// (10/12/2026): o URLProtocol que levava a resposta ao URLSession consultava o registro de tarefas dele fora da fila
/// dele, e uma tarefa cancelada no meio da entrega derrubava o app inteiro ("Trying to access a behaviour for a task
/// that in not in the registry", TaskRegistry.swift:118 do FoundationNetworking).
public enum AndroidTransport {
    public struct Request: Sendable {
        /// Para cancelar no meio (`HTTPClient.beginQuiet` cancela o que estiver no ar).
        public let id: Int64
        public let method: String
        public let url: String
        public let headers: [String: String]
        public let body: Data?
        /// Conexao e cada leitura.
        public let timeout: TimeInterval
        /// A requisicao inteira.
        public let deadline: TimeInterval
        /// O transporte para de ler aqui: um byte alem do limite do HTTPClient, para ele ver
        /// que passou e recusar.
        public let limit: Int
        /// Pentest de 15/12/2026, B5: o HTTPClient quer o corpo de uma recusa 4xx (`keepsRefusal`: o motivo da recusa da CoW e
        /// da 1inch). Sem isso, o transporte devolve so o status de qualquer resposta fora de 2xx, sem ler o corpo.
        public let keepsRefusal: Bool

        public init(id: Int64, method: String, url: String, headers: [String: String], body: Data?, timeout: TimeInterval, deadline: TimeInterval, limit: Int,
                    keepsRefusal: Bool = false) {
            self.keepsRefusal = keepsRefusal
            self.id = id
            self.method = method
            self.url = url
            self.headers = headers
            self.body = body
            self.timeout = timeout
            self.deadline = deadline
            self.limit = limit
        }
    }

    public struct Response: Sendable {
        public let status: Int
        public let headers: [String: String]
        public let body: Data

        public init(status: Int, headers: [String: String], body: Data) {
            self.status = status
            self.headers = headers
            self.body = body
        }
    }

    public struct Functions: Sendable {
        let perform: @Sendable (Request) throws -> Response
        let cancel: @Sendable (Int64) -> Void

        public init(perform: @escaping @Sendable (Request) throws -> Response, cancel: @escaping @Sendable (Int64) -> Void) {
            self.perform = perform
            self.cancel = cancel
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var installed: Functions?
    nonisolated(unsafe) private static var lastID: Int64 = 0

    /// Uma vez, na abertura do app. Uma segunda chamada nao troca o transporte.
    public static func install(_ functions: Functions) {
        lock.withLock { if installed == nil { installed = functions } }
    }

    public static var isInstalled: Bool { lock.withLock { installed != nil } }

    /// A regra do HTTPClient (`HTTPClient.permits`: https, host do hosts.lock, a porta e o caminho
    /// do host), sem usuario nem senha no endereco, para o transporte do app conferir de novo na
    /// saida o que chegar a ele por outro caminho (auditoria de 23/11/2026). So consulta: a lista
    /// continua fechada neste modulo.
    public static func permits(_ address: String) -> Bool {
        guard let url = URL(string: address), url.user == nil, url.password == nil else { return false }
        return HTTPClient.permits(url, allowedHosts: AllowedHosts.all)
    }

    static var current: Functions? { lock.withLock { installed } }

    static func nextID() -> Int64 {
        lock.withLock {
            lastID += 1
            return lastID
        }
    }

    /// O pedido que sai para o transporte, do `URLRequest` que o HTTPClient montou: os cabecalhos dele, mais o
    /// User-Agent e o idioma constantes quando ele nao os tem, o prazo de cada leitura dele, o prazo total do
    /// HTTPClient (`resourceTimeout`) e o teto desta resposta mais um byte (`limit`), para o HTTPClient ver que passou e
    /// recusar. O `id` nasce aqui, antes de o pedido sair: quem cancela ja o tem.
    ///
    /// `@inline(never)`, como `response`: o FoundationNetworking que eles usam fica neste objeto, o do lock por objeto
    /// (simbolos-swift-android.lock); no Release o otimizador os levava para o HTTPClient.o.
    @inline(never)
    static func outgoing(_ request: URLRequest, limit: Int, keepsRefusal: Bool = false) -> Request? {
        guard let url = request.url else { return nil }
        var headers = request.allHTTPHeaderFields ?? [:]
        // O HttpsURLConnection mandaria "Dalvik/... (Linux; Android ...; modelo)": o aparelho
        // fala com os provedores como no iOS, sem entregar versao nem modelo.
        if headers["User-Agent"] == nil { headers["User-Agent"] = HTTPClient.userAgent }
        if headers["Accept-Language"] == nil { headers["Accept-Language"] = "en" }
        return Request(
            id: nextID(), method: request.httpMethod ?? "GET", url: url.absoluteString, headers: headers,
            body: request.httpBody ?? read(request.httpBodyStream),
            timeout: request.timeoutInterval, deadline: HTTPClient.resourceTimeout,
            limit: min(limit, HTTPClient.maxResponseBytes) + 1,
            keepsRefusal: keepsRefusal
        )
    }

    /// A resposta do transporte como o HTTPClient a confere (`HTTPClient.screen`): o status e o tamanho anunciado
    /// (`Content-Length`, em qualquer caixa) pelas mesmas regras do iOS.
    @inline(never)
    static func response(_ reply: Response, for url: URL) -> HTTPURLResponse? {
        HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)
    }

    /// O corpo de um POST, se veio como fluxo.
    private static func read(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

#if os(Android)
/// A trava do URLSession do HTTPClient no Android: nenhuma requisicao sai por ele. A do app vai direto ao transporte
/// (`HTTPClient.performOnAndroid`), e a sessao so existe para os testes com um `URLProtocol` de mentira; um pedido que
/// chegasse aqui sem eles falha na hora, sem nunca cair na libcurl do Swift SDK. Responde dentro do `startLoading`, na
/// fila da propria sessao, como o URLSession espera de quem fala com ele.
final class AndroidURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
#endif
#endif
