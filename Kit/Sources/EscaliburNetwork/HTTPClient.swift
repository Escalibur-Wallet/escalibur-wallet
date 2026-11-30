import EscaliburChains
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// O unico ponto do app que fala com a internet.
///
/// Configuracao de docs/seguranca.md §5.1: sessao efemera sem cache, sem cookies e
/// sem credenciais guardadas (nada de `Cache.db` revelando quais tokens o dono olha),
/// sem seguir redirecionamento, resposta limitada a 4 MB, timeouts curtos, e um
/// User-Agent constante que nao entrega versao do app nem do iOS.
public final class HTTPClient: NSObject, @unchecked Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case offline
        case timeout
        case status(Int)
        case tooLarge
        case redirectRefused
        case invalidResponse
        /// Host fora do hosts.lock, ou esquema diferente de https.
        case hostNotAllowed
        case decoding(String)
    }

    /// Uma recusa 4xx com o corpo, para quem precisa do motivo exato: a CoW diz por que nao aceitou
    /// a ordem (`postKeepingRefusal`). O corpo vem limitado a 16 KB.
    public struct Refusal: Error, Equatable, Sendable {
        public let status: Int
        public let body: Data
    }

    static let maxRefusalBytes = 16 * 1024

    public static let shared = HTTPClient()

    static let maxResponseBytes = 4 * 1024 * 1024
    static let resourceTimeout: TimeInterval = 30
    static let userAgent = "EscaliburWallet"

    /// So para os testes: um `URLProtocol` no lugar da rede.
    private let protocolClasses: [AnyClass]?
    /// Os unicos hosts com que o cliente fala: gerados do hosts.lock
    /// (`AllowedHosts.swift`, conferido pelo verificar.sh). Um endereco montado em tempo
    /// de execucao, ou vindo de uma resposta, nao sai do aparelho.
    private let allowedHosts: Set<String>

    /// A rede de verdade (sem o `URLProtocol` dos testes): os leitores sorteiam a ordem dos donos a cada consenso.
    public var drawsProviders: Bool { protocolClasses == nil }

    public override convenience init() { self.init(protocolClasses: nil, allowedHosts: AllowedHosts.all) }

    init(protocolClasses: [AnyClass]?, allowedHosts: Set<String> = AllowedHosts.all) {
        self.protocolClasses = protocolClasses
        self.allowedHosts = allowedHosts
        super.init()
    }

    /// Criada uma vez so, sob a trava: `lazy var` nao e seguro entre threads, e duas
    /// sessoes repetiriam `taskIdentifier`, trocando a leitura de uma pela de outra.
    private var session: URLSession {
        lock.withLock {
            if let existing = sessionStorage { return existing }
            let made = makeSession()
            sessionStorage = made
            return made
        }
    }
    private var sessionStorage: URLSession?

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        #if os(Android)
        // No Android a requisicao sai pelo transporte do sistema, nunca pela libcurl do Swift
        // SDK (AndroidTransport.swift).
        configuration.protocolClasses = protocolClasses ?? [AndroidURLProtocol.self]
        #else
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        #endif
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        #if canImport(Darwin)
        configuration.waitsForConnectivity = false
        #endif
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = Self.resourceTimeout
        #if canImport(Darwin)
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        #endif
        // O URLSession do Android nao tem essas duas opcoes. La o TLS 1.2 minimo e do transporte
        // do sistema (AndroidTransport.swift).
        configuration.httpAdditionalHeaders = ["User-Agent": Self.userAgent, "Accept-Language": "en"]
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    // MARK: Requisicoes

    /// `limit`: o teto de bytes da resposta, conferido enquanto ela chega (o `Content-Length` maior, ou o corpo que passa dele,
    /// cortam a transferencia com `tooLarge`).
    public func get(_ url: URL, headers: [String: String] = [:], timeout: TimeInterval = 10,
                    limit: Int? = nil) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        return try await perform(request, limit: min(limit ?? HTTPClient.maxResponseBytes, HTTPClient.maxResponseBytes))
    }

    public func post(_ url: URL, json body: Data, headers: [String: String] = [:], timeout: TimeInterval = 10) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        return try await perform(request)
    }

    /// O `post`, mas uma recusa 4xx vem como `Refusal`, com o corpo dela: o motivo que o servidor deu
    /// (01/11/2026, a ordem limite que a CoW recusou mostrava so "a transmissao nao foi concluida").
    public func postKeepingRefusal(_ url: URL, json body: Data, headers: [String: String] = [:], timeout: TimeInterval = 10) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        return try await perform(request, keepsRefusal: true)
    }

    /// PUT e DELETE com corpo JSON, pelas mesmas regras de `get`/`post`. A CoW so aceita
    /// cancelamento em `DELETE /api/v1/orders` e registro de appData em `PUT`.
    /// PUT que, numa recusa 4xx, devolve o corpo (ate 16 KB) em `Refusal`, como o `postKeepingRefusal`:
    /// o registro do appData da CoW diz por que recusou (segunda passada da auditoria de 03/11/2026).
    public func putKeepingRefusal(_ url: URL, json body: Data, timeout: TimeInterval = 10) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "PUT"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await perform(request, keepsRefusal: true)
    }

    public func send(_ method: String, _ url: URL, json body: Data?, headers: [String: String] = [:], timeout: TimeInterval = 10) async throws -> Data {
        guard ["PUT", "DELETE"].contains(method) else { throw Failure.invalidResponse }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        return try await perform(request)
    }

    public func getJSON<T: Decodable>(_ type: T.Type, from url: URL, headers: [String: String] = [:]) async throws -> T {
        let data = try await get(url, headers: headers)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw Failure.decoding(String(describing: type))
        }
    }

    /// Hosts que servem muita coisa alem do que o app pede: so este caminho (auditoria 6). O
    /// GitHub serve qualquer repositorio por `raw.githubusercontent.com`, e o app so le as
    /// logos da Trust Wallet. O site da Escalibur (escalibur-wallet.github.io) e da org da
    /// Escalibur inteiro e nao precisa de caminho. A Ankr atende dezenas de redes no mesmo host
    /// (`rpc.ankr.com/eth`, `/solana`): o app so fala com ela no XRP Ledger, e um endereco de outra
    /// rede nao chega la nem por engano.
    static let pathPrefixes: [String: String] = [
        "raw.githubusercontent.com": "/trustwallet/assets/",
        "rpc.ankr.com": "/xrp_mainnet",
    ]

    /// Porta alem da 443, por host. Os servidores publicos da Ripple atendem JSON-RPC na
    /// 51234, a porta da documentacao deles: a trava da auditoria 6 sem esta excecao deixou
    /// a XRP Ledger com um servidor so, e a leitura por dois parou (build 9, 19/10/2026).
    static let extraPorts: [String: Int] = [
        "s1.ripple.com": 51234,
        "s2.ripple.com": 51234,
    ]

    /// A regra de todo endereco: https, sem usuario nem senha, host da lista, a porta 443 (ou a do
    /// host, acima) e, quando o host tem, so o caminho dele. O caminho conferido e o cru, como sai no
    /// pedido: o `url.path` decodificado lia `%2e%2e` como `..` e o escape passava pelo prefixo
    /// (auditoria de 23/11/2026). O unico produtor de endereco com prefixo (TokenLogos) nunca gera `%`
    /// nem `..` (`TokenLogos.isSafe`).
    static func permits(_ url: URL, allowedHosts: Set<String>) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, let host = url.host, allowedHosts.contains(host) else { return false }
        guard url.port == nil || url.port == 443 || url.port == extraPorts[host] else { return false }
        guard let prefix = pathPrefixes[host] else { return true }
        let cru = url.path(percentEncoded: true)
        return cru.hasPrefix(prefix) && !cru.contains("..") && !cru.contains("%")
    }

    /// O corpo e lido em fluxo e cortado ao passar do limite. Resposta sem
    /// Content-Length (chunked) nao chega inteira na memoria antes de ser medida.
    ///
    /// Uma tarefa de dados com o delegado da sessao, e nao `bytes(for:)`: em algumas
    /// versoes do macOS (a do runner do CI) o fluxo de `bytes(for:)` parava de entregar
    /// o corpo, e o delegado classico mede cada pedaco igual em todas.
    private func perform(_ request: URLRequest, limit: Int = HTTPClient.maxResponseBytes, keepsRefusal: Bool = false) async throws -> Data {
        guard let url = request.url, Self.permits(url, allowedHosts: allowedHosts) else { throw Failure.hostNotAllowed }
        guard !isQuiet else { throw Failure.offline }
        let task = session.dataTask(with: request)
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    // A conferencia do silencio e o registro sob a mesma trava: uma tela de
                    // segredo que abre agora cancela esta tarefa, ou ela nem comeca.
                    let paused = lock.withLock { () -> Bool in
                        guard quietHolds == 0 else { return true }
                        transfers[ObjectIdentifier(task)] = Transfer(continuation, task: task, limit: limit, keepsRefusal: keepsRefusal)
                        return false
                    }
                    if paused {
                        continuation.resume(throwing: Failure.offline)
                        return
                    }
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        } catch {
            throw error
        }
    }

    /// Uma leitura em andamento: o corpo que ja chegou, a recusa (se houve) e quem espera.
    private final class Transfer {
        var data = Data()
        var failure: Failure?
        let continuation: CheckedContinuation<Data, Error>
        let task: URLSessionTask
        let limit: Int
        /// Uma recusa 4xx traz o corpo (`postKeepingRefusal`): o status fica aqui, e o corpo e lido.
        let keepsRefusal: Bool
        var refusedStatus: Int?

        init(_ continuation: CheckedContinuation<Data, Error>, task: URLSessionTask, limit: Int, keepsRefusal: Bool = false) {
            self.continuation = continuation
            self.task = task
            self.limit = limit
            self.keepsRefusal = keepsRefusal
        }

        var currentLimit: Int { refusedStatus == nil ? limit : HTTPClient.maxRefusalBytes }
    }

    // MARK: Silencio

    /// Quantas telas de segredo estao abertas agora (`beginQuiet`). Com alguma aberta,
    /// nenhuma requisicao sai do aparelho, e as que estavam no ar sao canceladas: a tela
    /// de digitar as palavras nao divide o momento com conexao nenhuma (pedido do dono,
    /// 16/10/2026). As palavras nunca vao para a rede de qualquer jeito; isto garante que
    /// nem saldo, nem preco, nem logo saem enquanto elas estao na tela.
    private var quietHolds = 0

    public var isQuiet: Bool { lock.withLock { quietHolds > 0 } }

    /// Abre o silencio e cancela o que estava no ar. Cada `beginQuiet` pede um `endQuiet`.
    public func beginQuiet() {
        let live = lock.withLock { () -> [URLSessionTask] in
            quietHolds += 1
            return transfers.values.map(\.task)
        }
        live.forEach { $0.cancel() }
    }

    public func endQuiet() {
        lock.withLock {
            quietHolds = max(0, quietHolds - 1)
            if quietHolds == 0 { audibleSince = ProcessInfo.processInfo.systemUptime }
        }
    }

    /// Quando o ultimo silencio acabou (tempo desde o boot).
    private var audibleSince: TimeInterval = 0

    /// Espera o silencio acabar (a tela de segredo fechou), e mais 2 s, ou o cancelamento. A conferencia que sai com ele ligado
    /// volta sem resposta nenhuma: a das palavras escolhidas, gravada com a tela de digitar ainda montada, nao lia nada (rodada
    /// 7 da auditoria 8). Os 2 s dao a vez a tela seguinte (a previa da importacao pausa as conferencias antes de elas sairem;
    /// rodada 8).
    public func whenAudible() async {
        while !Task.isCancelled {
            let (quiet, since) = lock.withLock { (quietHolds > 0, audibleSince) }
            if !quiet, ProcessInfo.processInfo.systemUptime - since >= 2 { return }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    private let lock = NSLock()
    /// Pela identidade da tarefa, viva ate `didCompleteWithError` tirar a entrada daqui.
    private var transfers: [ObjectIdentifier: Transfer] = [:]

    private func transfer(_ task: URLSessionTask) -> Transfer? {
        lock.withLock { transfers[ObjectIdentifier(task)] }
    }

    static func failure(for error: Error) -> Failure {
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: return .offline
        case .timedOut: return .timeout
        default: return .invalidResponse
        }
    }
}

extension HTTPClient: URLSessionDataDelegate {
    /// Redirecionamento nunca e seguido: um provedor comprometido nao manda o app
    /// buscar dado em outro host.
    public func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    /// Status e tamanho anunciado sao conferidos antes de qualquer byte do corpo.
    public func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let transfer = transfer(dataTask) else { return completionHandler(.cancel) }
        let refusal: Failure?
        if let http = response as? HTTPURLResponse {
            if (300..<400).contains(http.statusCode) { refusal = .redirectRefused }
            else if transfer.keepsRefusal, (400..<500).contains(http.statusCode) {
                // O corpo da recusa e lido, ate 16 KB, para quem pediu o motivo. Anunciado maior,
                // nem chega: fica a recusa sem o motivo (auditoria de 03/11/2026).
                lock.withLock { transfer.refusedStatus = http.statusCode }
                refusal = http.expectedContentLength > Int64(HTTPClient.maxRefusalBytes) ? .status(http.statusCode) : nil
            }
            else if !(200..<300).contains(http.statusCode) { refusal = .status(http.statusCode) }
            else if http.expectedContentLength > Int64(transfer.limit) { refusal = .tooLarge }
            else { refusal = nil }
        } else {
            refusal = .invalidResponse
        }
        lock.withLock {
            transfer.failure = refusal
            // Nunca reserva mais que o teto desta resposta: o tamanho anunciado vem de fora.
            if refusal == nil, response.expectedContentLength > 0 {
                transfer.data.reserveCapacity(min(Int(clamping: response.expectedContentLength), transfer.currentLimit))
            }
        }
        completionHandler(refusal == nil ? .allow : .cancel)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = transfer(dataTask) else { return }
        let over = lock.withLock { () -> Bool in
            guard transfer.failure == nil else { return false }
            transfer.data.append(data)
            guard transfer.data.count > transfer.currentLimit else { return false }
            transfer.failure = .tooLarge
            transfer.data = Data()
            return true
        }
        if over { dataTask.cancel() }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let transfer = lock.withLock({ transfers.removeValue(forKey: ObjectIdentifier(task)) }) else { return }
        #if DEBUG
        NetworkDiagnostics.shared.record(host: task.originalRequest?.url?.host ?? "?", failure: transfer.failure, error: error)
        #endif
        if let failure = transfer.failure {
            transfer.continuation.resume(throwing: failure)
        } else if error == nil, let status = transfer.refusedStatus {
            transfer.continuation.resume(throwing: Refusal(status: status, body: transfer.data))
        } else if let error {
            transfer.continuation.resume(throwing: Self.failure(for: error))
        } else {
            transfer.continuation.resume(returning: transfer.data)
        }
    }
}

/// Um conjunto de provedores equivalentes para o mesmo servico, com contingencia.
///
/// Circuit breaker simples: tres falhas seguidas tiram o provedor por 60 segundos.
/// A ordem de preferencia e fixa no codigo (o consenso a sorteia, `consensusOrder`);
/// nenhuma resposta de rede acrescenta provedor.
public actor ProviderPool {
    public struct Provider: Sendable, Hashable {
        public let name: String
        public let baseURL: URL
        /// A empresa que opera o no. Dois enderecos do mesmo dono (os dois servidores da
        /// Ripple) contam como um so no consenso: um dono que mente, mente nos dois.
        public let operatorName: String

        public init(name: String, baseURL: URL) {
            self.init(name: name, baseURL: baseURL, operatorName: name)
        }

        public init(name: String, baseURL: URL, operatorName: String) {
            self.name = name
            self.baseURL = baseURL
            self.operatorName = operatorName
        }
    }

    public let providers: [Provider]
    private var failures: [String: Int] = [:]
    private var benchedUntil: [String: Date] = [:]

    /// Sorteia a ordem dos donos a cada consenso (`consensusOrder`). Os leitores de rede ligam pelo transporte
    /// (`ReaderTransport.drawsProviders`): no app sim, nos testes com transporte de mentira nao.
    public let draws: Bool

    public init(_ providers: [Provider], draws: Bool = false) {
        self.providers = Self.spreadingOperators(providers)
        self.draws = draws
    }

    /// Os provedores disponiveis agora, na ordem de preferencia, com donos diferentes na
    /// frente: quem pega os dois primeiros para um consenso pega dois donos.
    public func available(now: Date = .now) -> [Provider] {
        let live = providers.filter { (benchedUntil[$0.name] ?? .distantPast) <= now }
        return Self.spreadingOperators(live.isEmpty ? providers : live)
    }

    /// A ordem de um consenso (`Quorum.gather`): os donos diferentes na frente, sorteados a cada pergunta pelo gerador do
    /// sistema (o CSPRNG do aparelho), e as repeticoes depois. Na ordem fixa, quem quisesse forjar um recibo, um saldo
    /// ou um nonce sabia de antemao quais duas empresas pressionar: as duas primeiras da lista decidiam sozinhas toda
    /// vez. Sorteado, o par pressionado so responde sozinho uma vez em tres (tres donos) ou em seis (quatro), e no resto
    /// um honesto entra na primeira onda (auditoria 8, 14/11/2026).
    public nonisolated func consensusOrder(_ list: [Provider]) -> [Provider] {
        let spread = Self.spreadingOperators(list)
        guard draws else { return spread }
        var seen = Set<String>()
        let distinct = spread.filter { seen.insert($0.operatorName).inserted }
        var generator = SystemRandomNumberGenerator()
        return distinct.shuffled(using: &generator) + spread.dropFirst(distinct.count)
    }

    /// A mesma ordem, mas cada dono aparece uma vez antes de qualquer repeticao.
    static func spreadingOperators(_ providers: [Provider]) -> [Provider] {
        var seen = Set<String>()
        var first: [Provider] = []
        var repeated: [Provider] = []
        for provider in providers {
            if seen.insert(provider.operatorName).inserted { first.append(provider) } else { repeated.append(provider) }
        }
        return first + repeated
    }

    public func reportSuccess(_ provider: Provider) {
        failures[provider.name] = 0
    }

    public func reportFailure(_ provider: Provider, now: Date = .now) {
        // A consulta cortada por quem pediu (cancelada, ou a tela de segredo que abriu e silenciou a rede) nao e falha do
        // operador: contada, punha no banco quem respondia, e a conferencia seguinte ficava com menos de tres (rodada 4).
        guard !Task.isCancelled, !HTTPClient.shared.isQuiet else { return }
        let count = (failures[provider.name] ?? 0) + 1
        failures[provider.name] = count
        if count >= 3 {
            benchedUntil[provider.name] = now.addingTimeInterval(60)
            failures[provider.name] = 0
        }
    }

    /// A falha com o motivo. Recusa por limite vai direto para o banco, por mais tempo:
    /// insistir num provedor que ja disse "chega" so prolonga o bloqueio do IP (a
    /// Blockchair passa do 429 ao 430, "IP temporary blacklisted"). O resto segue a regra
    /// das tres falhas seguidas.
    public func reportFailure(_ provider: Provider, error: Error, now: Date = .now) {
        guard !Task.isCancelled, !HTTPClient.shared.isQuiet else { return }
        guard let pause = Self.benchTime(for: error) else { return reportFailure(provider, now: now) }
        let until = now.addingTimeInterval(pause)
        benchedUntil[provider.name] = max(benchedUntil[provider.name] ?? until, until)
        failures[provider.name] = 0
    }

    /// Quanto tempo cada recusa deixa o provedor de fora. 429 e o limite por IP; 430
    /// (Blockchair) e 403 (Cloudflare) sao bloqueio do IP, mais demorado; um provedor
    /// fora do ar custa o timeout inteiro a cada pergunta.
    public static func benchTime(for error: Error) -> TimeInterval? {
        switch error as? HTTPClient.Failure {
        case .status(429): return 5 * 60
        case .status(430), .status(403): return 15 * 60
        case .timeout: return 2 * 60
        default: return nil
        }
    }

    /// So para os testes e para a tela: ate quando o provedor esta no banco.
    public func benched(_ provider: Provider) -> Date? { benchedUntil[provider.name] }

    /// Tenta cada provedor em ordem ate um responder.
    public func first<T: Sendable>(_ operation: @Sendable (Provider) async throws -> T) async throws -> T {
        var lastError: Error = HTTPClient.Failure.offline
        for provider in available() {
            do {
                let value = try await operation(provider)
                reportSuccess(provider)
                return value
            } catch {
                reportFailure(provider)
                lastError = error
            }
        }
        throw lastError
    }

    /// Pergunta a provedores distintos e exige que dois concordem. Nonce, sequence e
    /// saldo que vao para uma transacao passam por aqui (docs/seguranca.md §5.5).
    ///
    /// Nunca aceita uma resposta so: com menos de dois provedores respondendo, falha.
    /// Os que estao no banco do circuit breaker entram no fim da fila, porque um
    /// consenso que so tem um provedor vivo nao e consenso. Dois enderecos do mesmo
    /// dono valem uma resposta so.
    public func agreeing<T: Sendable & Equatable>(_ operation: @Sendable (Provider) async throws -> T) async throws -> T {
        let live = available()
        let candidates = Self.spreadingOperators(live + providers.filter { !live.contains($0) })
        var answers: [(operatorName: String, value: T)] = []
        for provider in candidates where !answers.contains(where: { $0.operatorName == provider.operatorName }) {
            do {
                let value = try await operation(provider)
                reportSuccess(provider)
                if answers.contains(where: { $0.value == value }) { return value }
                answers.append((provider.operatorName, value))
            } catch {
                reportFailure(provider)
            }
        }
        throw ConsensusFailure(answers: answers.count)
    }
}

public struct ConsensusFailure: Error, Sendable {
    public let answers: Int
}

/// JSON-RPC 2.0 sobre HTTPS.
public struct JSONRPC: Sendable {
    public struct RPCError: Error, Sendable, Decodable {
        public let code: Int
        public let message: String
    }

    private struct Envelope<T: Decodable>: Decodable {
        let result: T?
        let error: RPCError?
    }

    public static func call<T: Decodable>(_ url: URL, method: String, params: [JSONValue], as type: T.Type, client: HTTPClient = .shared) async throws -> T {
        let body: [String: JSONValue] = [
            "jsonrpc": .string("2.0"), "id": .number(1), "method": .string(method), "params": .array(params),
        ]
        let data = try await client.post(url, json: try JSONEncoder().encode(body))
        let envelope: Envelope<T>
        do { envelope = try JSONDecoder().decode(Envelope<T>.self, from: data) } catch { throw HTTPClient.Failure.decoding(method) }
        if let error = envelope.error { throw error }
        guard let result = envelope.result else { throw HTTPClient.Failure.invalidResponse }
        return result
    }
}

/// Um valor JSON qualquer, para montar parametros sem `[String: Any]`.
public enum JSONValue: Codable, Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value):
            if value == value.rounded(), abs(value) < 1e15 { try container.encode(Int64(value)) } else { try container.encode(value) }
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public var stringValue: String? { if case .string(let v) = self { return v }; return nil }
    public var doubleValue: Double? { if case .number(let v) = self { return v }; return nil }
    public var boolValue: Bool? { if case .bool(let v) = self { return v }; return nil }
    public subscript(key: String) -> JSONValue? { if case .object(let o) = self { return o[key] }; return nil }
    public subscript(index: Int) -> JSONValue? {
        if case .array(let a) = self, a.indices.contains(index) { return a[index] }
        return nil
    }
    public var arrayValue: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
}

#if DEBUG
/// So no build de teste: as ultimas falhas de rede (host e motivo), para a tela dizer
/// por que uma leitura falhou no iPhone de quem testa. Fica so na memoria, sem endereco
/// nem corpo de resposta, e o build de distribuicao nem compila isto.
public final class NetworkDiagnostics: @unchecked Sendable {
    public static let shared = NetworkDiagnostics()

    private let lock = NSLock()
    private var entries: [(host: String, reason: String, at: Date)] = []

    /// A recusa do app (status, tamanho, redirecionamento) ou o codigo do URLError. Pedido
    /// cancelado (a tela saiu, a leitura foi trocada) nao e falha de rede e nao entra.
    func record(host: String, failure: HTTPClient.Failure?, error: Error?) {
        let reason: String
        if let failure {
            reason = String(describing: failure)
        } else if let error = error as? URLError {
            guard error.code != .cancelled else { return }
            reason = "URLError \(error.code.rawValue)"
        } else if let error {
            reason = String(describing: type(of: error))
        } else {
            return
        }
        lock.withLock {
            entries.append((host, reason, .now))
            if entries.count > 80 { entries.removeFirst(entries.count - 80) }
        }
    }

    /// "host: motivo (n)" de cada falha dos ultimos `seconds` segundos.
    public func recent(seconds: TimeInterval = 180) -> [String] {
        let since = Date.now.addingTimeInterval(-seconds)
        let recent = lock.withLock { entries.filter { $0.at >= since } }
        var counts: [String: Int] = [:]
        var order: [String] = []
        for entry in recent {
            let key = "\(entry.host): \(entry.reason)"
            if counts[key] == nil { order.append(key) }
            counts[key, default: 0] += 1
        }
        return order.map { "\($0) (\(counts[$0] ?? 0))" }
    }
}
#endif
