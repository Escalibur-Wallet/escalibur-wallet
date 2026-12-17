#if os(Android) || DEBUG
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburNetwork

/// O caminho do Android (`HTTPClient.performOnAndroid`): o HTTPClient chama o transporte do sistema direto, sem o
/// URLSession. Os testes rodam no Mac (DEBUG) e no emulador (`tools/android/testar-nucleo.sh EscaliburNetworkTests`),
/// com um transporte de mentira no lugar do Rede.kt.

/// O gerador das rodadas: a mesma semente da a mesma sequencia de tempos e de modos em toda plataforma.
struct AndroidTransportSeed: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Um Rede.kt de mentira. O `perform` prende a thread, como o JNI; o `cancel` acorda o pedido, que lanca o
/// `URLError.cancelled` do `Falha.cancelado`, ou nao (o pedido teimoso, que o Java ainda nao tinha registrado e entrega
/// depois). Um cancelamento que chega antes do `perform` vale quando ele comeca, como o `canceladas` do Kotlin.
///
/// Toda mudanca de estado avisa pela condicao (`state`): o teste espera o sinal do proprio duble (`waitUntil`), nunca
/// um tempo. O prazo da espera so transforma um travamento em falha.
final class AndroidFakeNet: @unchecked Sendable {
    enum Behaviour: Sendable {
        /// Responde depois de `delay`, ou lanca o cancelado assim que `cancel` chega.
        case honors(delay: TimeInterval)
        /// Ignora o cancelamento e so responde quando o teste solta o indice dele (`release(below:)`).
        case stubborn
        /// Responde depois de `delay`, e no instante da entrega chama `hook` (que cancela quem pediu), na mesma thread
        /// ou noutra, ao mesmo tempo.
        case cancelsAtDelivery(delay: TimeInterval, concurrent: Bool)
    }

    /// A trava e o sinal de tudo abaixo.
    private let state = NSCondition()
    private var behaviours: [Int: Behaviour] = [:]
    private var hooks: [Int: @Sendable () -> Void] = [:]
    private var cancelled: Set<Int64> = []
    private var idsByIndex: [Int: Int64] = [:]
    private var requests: [AndroidTransport.Request] = []
    /// Os teimosos com indice abaixo deste respondem.
    private var releasedBelow = Int.min
    private var startedPerforms = 0
    private var finishedPerforms = 0

    var functions: AndroidTransport.Functions {
        AndroidTransport.Functions(perform: { [self] in try perform($0) }, cancel: { [self] in cancel($0) })
    }

    private func locked<T>(_ body: () -> T) -> T {
        state.lock()
        defer { state.unlock() }
        return body()
    }

    private func changed(_ body: () -> Void) {
        state.lock()
        body()
        state.broadcast()
        state.unlock()
    }

    func plan(_ index: Int, _ behaviour: Behaviour, hook: (@Sendable () -> Void)? = nil) {
        changed {
            behaviours[index] = behaviour
            hooks[index] = hook
        }
    }

    func id(of index: Int) -> Int64? { locked { idsByIndex[index] } }
    func wasCancelled(_ id: Int64) -> Bool { locked { cancelled.contains(id) } }
    var cancelCount: Int { locked { cancelled.count } }
    var requestCount: Int { locked { requests.count } }
    var performsInFlight: Int { locked { startedPerforms - finishedPerforms } }
    var lastRequest: AndroidTransport.Request? { locked { requests.last } }

    /// Solta os teimosos com indice abaixo de `bound` (os que ja esperam e os que ainda vao chegar).
    func release(below bound: Int) { changed { releasedBelow = max(releasedBelow, bound) } }

    /// Espera, fora do executor do Swift (numa thread propria, como o transporte), ate `predicate` valer sob a trava do
    /// duble, ou `seconds`. Devolve se valeu.
    func waitUntil(seconds: TimeInterval = 120, _ predicate: @escaping @Sendable (AndroidFakeNet.View) -> Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            HTTPClient.launchOnOwnThread {
                let limit = Date(timeIntervalSinceNow: seconds)
                self.state.lock()
                var holds = predicate(View(net: self))
                while !holds, self.state.wait(until: limit) { holds = predicate(View(net: self)) }
                holds = predicate(View(net: self))
                self.state.unlock()
                continuation.resume(returning: holds)
            }
        }
    }

    /// O estado como o predicado de `waitUntil` o le (ja sob a trava).
    struct View {
        fileprivate let net: AndroidFakeNet
        var startedPerforms: Int { net.startedPerforms }
        var performsInFlight: Int { net.startedPerforms - net.finishedPerforms }
        func wasCancelled(_ id: Int64) -> Bool { net.cancelled.contains(id) }
    }

    static func index(of request: AndroidTransport.Request) -> Int {
        URLComponents(string: request.url)?.queryItems?.first { $0.name == "n" }?.value.flatMap(Int.init) ?? -1
    }

    static func body(for index: Int) -> Data { Data("resposta \(index)".utf8) }

    private func perform(_ request: AndroidTransport.Request) throws -> AndroidTransport.Response {
        let index = Self.index(of: request)
        state.lock()
        startedPerforms += 1
        idsByIndex[index] = request.id
        requests.append(request)
        state.broadcast()
        let behaviour = behaviours[index] ?? .honors(delay: 0)
        let hook = hooks[index]
        var cancelledHere = false
        switch behaviour {
        case .honors(let delay):
            let limit = Date(timeIntervalSinceNow: delay)
            while !cancelled.contains(request.id), state.wait(until: limit) {}
            cancelledHere = cancelled.contains(request.id)
        case .stubborn:
            // So o teste solta; o prazo longo so evita uma thread presa para sempre se o teste falhar antes.
            let limit = Date(timeIntervalSinceNow: 120)
            while index >= releasedBelow, state.wait(until: limit) {}
        case .cancelsAtDelivery(let delay, _):
            let limit = Date(timeIntervalSinceNow: delay)
            while !cancelled.contains(request.id), state.wait(until: limit) {}
        }
        finishedPerforms += 1
        state.broadcast()
        state.unlock()
        if cancelledHere { throw URLError(.cancelled) }
        if case .cancelsAtDelivery(_, let concurrent) = behaviour {
            if concurrent { HTTPClient.launchOnOwnThread { hook?() } } else { hook?() }
        }
        let body = Self.body(for: index)
        return AndroidTransport.Response(status: 200, headers: ["Content-Length": "\(body.count)"], body: body)
    }

    private func cancel(_ id: Int64) { changed { _ = cancelled.insert(id) } }
}

/// Conta os pedidos que o HTTPClient pos na thread deles (`HTTPClient.launchOnOwnThread`, o mesmo do app) e avisa quando
/// cada um termina: o teste sabe que nao ha mais nada no ar sem esperar tempo nenhum.
final class AndroidLaunchCounter: @unchecked Sendable {
    private let state = NSCondition()
    private var launched = 0
    private var finished = 0

    var launch: @Sendable (@escaping @Sendable () -> Void) -> Void {
        { [self] work in
            state.lock(); launched += 1; state.unlock()
            HTTPClient.launchOnOwnThread {
                work()
                self.state.lock(); self.finished += 1; self.state.broadcast(); self.state.unlock()
            }
        }
    }

    var counts: (launched: Int, finished: Int) {
        state.lock()
        defer { state.unlock() }
        return (launched, finished)
    }

    /// Espera todos os pedidos postos ate agora terminarem (fora do executor do Swift), ou `seconds`.
    func waitAllFinished(seconds: TimeInterval = 120) async -> Bool {
        await withCheckedContinuation { continuation in
            HTTPClient.launchOnOwnThread {
                let limit = Date(timeIntervalSinceNow: seconds)
                self.state.lock()
                while self.finished < self.launched, self.state.wait(until: limit) {}
                let done = self.finished >= self.launched
                self.state.unlock()
                continuation.resume(returning: done)
            }
        }
    }
}

/// Segura os pedidos antes de sairem, como uma fila sem thread livre: o teste decide quando eles rodam.
final class AndroidHeldLaunch: @unchecked Sendable {
    private let state = NSCondition()
    private var held: [@Sendable () -> Void] = []

    var launch: @Sendable (@escaping @Sendable () -> Void) -> Void {
        { [self] work in state.lock(); held.append(work); state.broadcast(); state.unlock() }
    }

    var count: Int {
        state.lock()
        defer { state.unlock() }
        return held.count
    }

    func waitHolding(_ count: Int, seconds: TimeInterval = 60) async -> Bool {
        await withCheckedContinuation { continuation in
            HTTPClient.launchOnOwnThread {
                let limit = Date(timeIntervalSinceNow: seconds)
                self.state.lock()
                while self.held.count < count, self.state.wait(until: limit) {}
                let holds = self.held.count >= count
                self.state.unlock()
                continuation.resume(returning: holds)
            }
        }
    }

    /// Roda o que estava seguro, nesta thread.
    func runAll() {
        state.lock()
        let work = held
        held = []
        state.unlock()
        work.forEach { $0() }
    }
}

/// O dono do pedido, para o cancelamento chegar a ele de qualquer lugar (o transporte, no instante da entrega).
final class AndroidCallOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Data, Error>?
    private var asked = false

    func set(_ task: Task<Data, Error>) {
        let cancelNow = lock.withLock { () -> Bool in
            self.task = task
            return asked
        }
        if cancelNow { task.cancel() }
    }

    func cancel() {
        let task = lock.withLock { () -> Task<Data, Error>? in
            asked = true
            return self.task
        }
        task?.cancel()
    }
}

@Suite("Transporte do Android: o HTTPClient direto, sem o URLSession", .serialized)
struct AndroidTransportTests {
    static let host = "stub.example"
    static func url(_ index: Int, path: String = "/r") -> URL { URL(string: "https://\(host)\(path)?n=\(index)")! }

    /// O cancelado responde como no iOS (o `URLError.cancelled` pelo `failure(for:)`).
    static let cancelledFailure = HTTPClient.failure(for: URLError(.cancelled))

    enum Mode: CaseIterable, Sendable {
        /// A tarefa ja esta cancelada quando pede: nem chega ao transporte.
        case before
        /// Cancelada num instante sorteado, com o transporte respondendo num tempo sorteado.
        case racing
        /// O transporte ignora o cancelamento e entrega muito depois: quem pediu nao espera.
        case stubborn
        /// Cancelada exatamente na entrega, na thread do transporte.
        case atDelivery
        /// Cancelada na entrega, noutra thread, ao mesmo tempo.
        case atDeliveryConcurrent
        /// Sem cancelamento.
        case none
        /// Cancelada depois da resposta (nao muda nada).
        case after
    }

    struct Outcome: Sendable {
        let index: Int
        let mode: Mode
        let result: Result<Data, Error>
    }

    @Test("Estresse: milhares de pedidos cancelados em instantes sorteados, nenhum pendurado, nenhum trocado", .timeLimit(.minutes(5)))
    func cancellationStress() async throws {
        let net = AndroidFakeNet()
        let launches = AndroidLaunchCounter()
        let client = HTTPClient(androidTransport: net.functions, allowedHosts: [Self.host], launch: launches.launch)
        var seed = AndroidTransportSeed(state: 0x5EED_2026_1210)
        let total = 3_500
        let wave = 40
        var outcomes: [Outcome] = []

        for start in stride(from: 0, to: total, by: wave) {
            await withTaskGroup(of: Outcome.self) { group in
                for index in start..<min(start + wave, total) {
                    let mode = Mode.allCases.randomElement(using: &seed)!
                    let delay = TimeInterval(Int.random(in: 0...4_000, using: &seed)) / 1_000_000
                    let cancelAfter = UInt64.random(in: 0...4_000_000, using: &seed)
                    let owner = AndroidCallOwner()
                    switch mode {
                    case .stubborn: net.plan(index, .stubborn)
                    case .atDelivery: net.plan(index, .cancelsAtDelivery(delay: delay, concurrent: false)) { owner.cancel() }
                    case .atDeliveryConcurrent: net.plan(index, .cancelsAtDelivery(delay: delay, concurrent: true)) { owner.cancel() }
                    default: net.plan(index, .honors(delay: delay))
                    }
                    let url = Self.url(index)
                    let task = Task { () throws -> Data in
                        if mode == .before { withUnsafeCurrentTask { $0?.cancel() } }
                        return try await client.get(url)
                    }
                    owner.set(task)
                    group.addTask {
                        switch mode {
                        case .racing, .stubborn:
                            // O instante sorteado num relogio fora do pool cooperativo (17/12/2026): com a suite inteira em
                            // paralelo, o `Task.sleep` acordava depois de toda resposta de mentira (0 a 4 ms, numa thread
                            // propria), e nenhum cancelamento caia no meio de um pedido.
                            DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(cancelAfter))) { owner.cancel() }
                        default: break
                        }
                        let result = await task.result
                        if mode == .after { owner.cancel() }
                        return Outcome(index: index, mode: mode, result: result)
                    }
                }
                for await outcome in group { outcomes.append(outcome) }
            }
            // Cada dono ja voltou: nenhuma continuacao fica no HTTPClient (quem tira a entrada e quem responde).
            #expect(client.pendingAndroidCalls == 0, "continuacao pendurada no HTTPClient na onda \(start)")
            // Os teimosos desta onda so entregam agora, com quem pediu ja embora: a resposta e largada. Quem esperasse o
            // transporte travava a onda ate aqui, e o teimoso responderia (o "respondeu apesar do cancelamento" abaixo).
            net.release(below: start + wave)
        }

        // Todo pedido que saiu terminou (o sinal de cada um, pelo `AndroidLaunchCounter`).
        let allFinished = await launches.waitAllFinished()
        #expect(allFinished, "pedidos ainda no ar: \(launches.counts)")
        #expect(net.performsInFlight == 0, "pedidos ainda no transporte")
        #expect(client.pendingAndroidCalls == 0, "continuacao pendurada no HTTPClient")

        let all = outcomes
        #expect(all.count == total)
        var problems: [String] = []
        var cancelledCount: [Mode: Int] = [:]
        var answeredCount: [Mode: Int] = [:]
        var mustBeCancelledInTransport: [Int64] = []
        for outcome in all {
            switch outcome.result {
            case .success(let data):
                answeredCount[outcome.mode, default: 0] += 1
                if data != AndroidFakeNet.body(for: outcome.index) { problems.append("\(outcome.index): resposta de outro pedido") }
                if outcome.mode == .before || outcome.mode == .stubborn { problems.append("\(outcome.index) \(outcome.mode): respondeu apesar do cancelamento") }
            case .failure(let error):
                cancelledCount[outcome.mode, default: 0] += 1
                if (error as? HTTPClient.Failure) != Self.cancelledFailure { problems.append("\(outcome.index) \(outcome.mode): \(error) no lugar do cancelado") }
                if outcome.mode == .none || outcome.mode == .after { problems.append("\(outcome.index) \(outcome.mode): falhou sem cancelamento") }
                // Saiu e foi cancelado no ar: a conexao do Java tem de fechar pelo id dele.
                if let id = net.id(of: outcome.index) { mustBeCancelledInTransport.append(id) }
            }
            if outcome.mode == .before, net.id(of: outcome.index) != nil { problems.append("\(outcome.index): a tarefa ja cancelada chegou ao transporte") }
        }
        // O cancelamento vai numa thread propria: espera o sinal do duble para cada um.
        let closing = mustBeCancelledInTransport
        let allClosed = await net.waitUntil { view in closing.allSatisfy(view.wasCancelled) }
        let unclosed = closing.filter { !net.wasCancelled($0) }
        #expect(allClosed && unclosed.isEmpty, "pedidos cancelados sem o cancel do transporte: \(unclosed.prefix(10))")
        #expect(problems.isEmpty, "\(problems.count) problemas: \(problems.prefix(10))")
        #expect((cancelledCount[.racing] ?? 0) > 0 && (cancelledCount[.stubborn] ?? 0) > 0 && (cancelledCount[.before] ?? 0) > 0)
        #expect((answeredCount[.none] ?? 0) > 0 && (answeredCount[.after] ?? 0) > 0)
        print("estresse do transporte do Android: respondidos \(answeredCount), cancelados \(cancelledCount), \(net.requestCount) pedidos sairam")
    }

    @Test("O silencio cancela o que esta no ar na hora, fecha cada conexao, e nada sai ate fechar")
    func quietAbandonsInFlight() async throws {
        let net = AndroidFakeNet()
        let launches = AndroidLaunchCounter()
        let client = HTTPClient(androidTransport: net.functions, allowedHosts: [Self.host], launch: launches.launch)
        let count = 24
        for index in 0..<count { net.plan(index, .stubborn) }
        let tasks = (0..<count).map { index in Task { try await client.get(Self.url(index)) } }
        // Os 24 ja estao no Java (o sinal do duble), presos.
        let allSent = await net.waitUntil { $0.startedPerforms == count }
        try #require(allSent, "so \(net.requestCount) de \(count) chegaram ao transporte")
        #expect(client.pendingAndroidCalls == count)

        client.beginQuiet()
        for task in tasks {
            await #expect(throws: Self.cancelledFailure) { try await task.value }
        }
        #expect(client.pendingAndroidCalls == 0)
        await #expect(throws: HTTPClient.Failure.offline) { try await client.get(Self.url(999)) }
        // Cada conexao que estava no ar recebe o cancel pelo id dele, mesmo com o transporte ainda preso.
        let ids = try (0..<count).map { try #require(net.id(of: $0)) }
        let allClosed = await net.waitUntil { view in ids.allSatisfy(view.wasCancelled) }
        #expect(allClosed, "sem o cancel: \(ids.filter { !net.wasCancelled($0) })")
        net.release(below: Int.max)
        let allFinished = await launches.waitAllFinished()
        #expect(allFinished)
        #expect(net.id(of: 999) == nil, "pedido saiu com o silencio aberto")
        #expect(net.requestCount == count)

        client.endQuiet()
        net.plan(1_000, .honors(delay: 0))
        #expect(try await client.get(Self.url(1_000)) == AndroidFakeNet.body(for: 1_000))
    }

    @Test("O pedido que esperava a vez (sem thread livre) nao sai depois do silencio nem do cancelamento, e nao pede cancel ao Java")
    func heldRequestsNeverLeave() async throws {
        let net = AndroidFakeNet()
        let held = AndroidHeldLaunch()
        let client = HTTPClient(androidTransport: net.functions, allowedHosts: [Self.host], launch: held.launch)
        let count = 10
        for index in 0..<count { net.plan(index, .honors(delay: 0)) }
        let tasks = (0..<count).map { index in Task { try await client.get(Self.url(index)) } }
        let allHeld = await held.waitHolding(count)
        try #require(allHeld)
        #expect(client.pendingAndroidCalls == count)

        // Um cancelado pelo dono, o resto pelo silencio, todos antes de terem a vez.
        tasks[0].cancel()
        await #expect(throws: Self.cancelledFailure) { try await tasks[0].value }
        client.beginQuiet()
        for task in tasks.dropFirst() {
            await #expect(throws: Self.cancelledFailure) { try await task.value }
        }
        #expect(client.pendingAndroidCalls == 0)
        // A vez chega: nenhum sai, e nenhum cancel vai ao Java (o `canceladas` do Kotlin nao guarda id que nunca chega).
        held.runAll()
        #expect(net.requestCount == 0, "pedido saiu depois do silencio ou do cancelamento")
        #expect(net.cancelCount == 0)
        client.endQuiet()

        net.plan(50, .honors(delay: 0))
        let after = Task { try await client.get(Self.url(50)) }
        let launched = await held.waitHolding(1)
        try #require(launched)
        held.runAll()
        #expect(try await after.value == AndroidFakeNet.body(for: 50))
    }

    @Test("O pedido que sai: cabecalhos, metodo, corpo, prazos e teto, como o URLProtocol mandava")
    func outgoingRequest() async throws {
        let net = AndroidFakeNet()
        let client = HTTPClient(androidTransport: net.functions, allowedHosts: [Self.host])
        net.plan(1, .honors(delay: 0))
        _ = try await client.get(Self.url(1), headers: ["X-Teste": "sim"], timeout: 7, limit: 1_000)
        let get = try #require(net.lastRequest)
        #expect(get.method == "GET")
        #expect(get.url == Self.url(1).absoluteString)
        #expect(get.headers["User-Agent"] == HTTPClient.userAgent)
        #expect(get.headers["Accept-Language"] == "en")
        #expect(get.headers["X-Teste"] == "sim")
        #expect(get.body == nil)
        #expect(get.timeout == 7)
        #expect(get.deadline == HTTPClient.resourceTimeout)
        #expect(get.limit == 1_001)

        net.plan(2, .honors(delay: 0))
        let body = Data("{\"a\":1}".utf8)
        _ = try await client.post(Self.url(2), json: body)
        let post = try #require(net.lastRequest)
        #expect(post.method == "POST")
        #expect(post.body == body)
        #expect(post.headers["Content-Type"] == "application/json")
        #expect(post.limit == HTTPClient.maxResponseBytes + 1)
        #expect(post.timeout == 10)

        // Host fora da lista e silencio: nem chegam ao transporte.
        let before = net.requestCount
        await #expect(throws: HTTPClient.Failure.hostNotAllowed) { try await client.get(URL(string: "https://fora.example/x?n=3")!) }
        await #expect(throws: HTTPClient.Failure.hostNotAllowed) { try await client.get(URL(string: "http://\(Self.host)/x?n=3")!) }
        #expect(net.requestCount == before)
    }

    /// Um transporte que devolve sempre a mesma resposta (ou falha), para as regras de status e tamanho.
    static func answering(_ reply: Result<AndroidTransport.Response, URLError>) -> HTTPClient {
        HTTPClient(androidTransport: .init(perform: { _ in try reply.get() }, cancel: { _ in }), allowedHosts: [host])
    }

    static func reply(_ status: Int, _ headers: [String: String] = [:], body: Data = Data()) -> Result<AndroidTransport.Response, URLError> {
        .success(AndroidTransport.Response(status: status, headers: headers, body: body))
    }

    @Test("Status, redirecionamento, tamanho e falhas: as regras do iOS")
    func responseRules() async throws {
        let small = Data("{\"ok\":true}".utf8)
        #expect(try await Self.answering(Self.reply(200, ["Content-Length": "\(small.count)"], body: small)).get(Self.url(0)) == small)
        #expect(try await Self.answering(Self.reply(204)).get(Self.url(0)) == Data())
        await #expect(throws: HTTPClient.Failure.redirectRefused) {
            try await Self.answering(Self.reply(302, ["Location": "https://outro.example/"])).get(Self.url(0))
        }
        await #expect(throws: HTTPClient.Failure.status(503)) { try await Self.answering(Self.reply(503)).get(Self.url(0)) }
        await #expect(throws: HTTPClient.Failure.status(404)) { try await Self.answering(Self.reply(404)).get(Self.url(0)) }
        // O tamanho anunciado, em qualquer caixa (o HTTP/2 do Android manda em minusculas), e o corpo que passa do teto.
        await #expect(throws: HTTPClient.Failure.tooLarge) {
            try await Self.answering(Self.reply(200, ["content-length": "\(10 * 1024 * 1024)"], body: Data(count: 10))).get(Self.url(0))
        }
        await #expect(throws: HTTPClient.Failure.tooLarge) {
            try await Self.answering(Self.reply(200, body: Data(count: 2_001))).get(Self.url(0), limit: 2_000)
        }
        await #expect(throws: HTTPClient.Failure.tooLarge) {
            try await Self.answering(Self.reply(200, body: Data(count: HTTPClient.maxResponseBytes + 1))).get(Self.url(0))
        }
        #expect(try await Self.answering(Self.reply(200, body: Data(count: 2_000))).get(Self.url(0), limit: 2_000).count == 2_000)
        // A recusa 4xx com o motivo (ate 16 KB), e sem ele quando o anunciado passa disso.
        let reason = Data("{\"errorType\":\"InsufficientFee\"}".utf8)
        await #expect(throws: HTTPClient.Refusal(status: 400, body: reason)) {
            try await Self.answering(Self.reply(400, body: reason)).postKeepingRefusal(Self.url(0), json: Data("{}".utf8))
        }
        await #expect(throws: HTTPClient.Failure.status(400)) {
            try await Self.answering(Self.reply(400, ["Content-Length": "\(64 * 1024)"])).postKeepingRefusal(Self.url(0), json: Data("{}".utf8))
        }
        await #expect(throws: HTTPClient.Failure.tooLarge) {
            try await Self.answering(Self.reply(400, body: Data(count: HTTPClient.maxRefusalBytes + 1))).postKeepingRefusal(Self.url(0), json: Data("{}".utf8))
        }
        await #expect(throws: HTTPClient.Failure.status(500)) {
            try await Self.answering(Self.reply(500, body: reason)).postKeepingRefusal(Self.url(0), json: Data("{}".utf8))
        }
        // As falhas do transporte (os codigos do Rede.swift).
        await #expect(throws: HTTPClient.Failure.offline) { try await Self.answering(.failure(URLError(.notConnectedToInternet))).get(Self.url(0)) }
        await #expect(throws: HTTPClient.Failure.timeout) { try await Self.answering(.failure(URLError(.timedOut))).get(Self.url(0)) }
        await #expect(throws: HTTPClient.Failure.invalidResponse) { try await Self.answering(.failure(URLError(.secureConnectionFailed))).get(Self.url(0)) }
    }
}
#endif
