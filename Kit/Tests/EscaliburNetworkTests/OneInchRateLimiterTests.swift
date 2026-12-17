import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburChains
@testable import EscaliburNetwork
import EscaliburCore

/// O relogio dos testes do orcamento: so anda quando a espera do limitador dorme (`sleep`), ou quando o teste manda.
final class LimiterClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval = 1_000
    private var slept: [TimeInterval] = []
    var now: TimeInterval { lock.withLock { current } }
    var sleeps: [TimeInterval] { lock.withLock { slept } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
    func sleep(_ seconds: TimeInterval) { lock.withLock { slept.append(seconds); current += seconds } }

    /// Os testes do mecanismo (GCRA, trilhos, teto) rodam a 30 por minuto, o ritmo de antes; o padrao do app e conferido a parte.
    func limiter(perMinute: Double = 30, burst: Int = OneInchRateLimiter.defaultBurst,
                 advancing: Bool = true) -> OneInchRateLimiter {
        OneInchRateLimiter(perMinute: perMinute, burst: burst, clock: { self.now },
                           sleep: { seconds in if advancing { self.sleep(seconds) } })
    }
}

/// O orcamento da chave da 1inch no aparelho (15/12/2026): 30 pedidos por minuto com rajada de 6, a espera com teto (20 s na
/// tela, 5 minutos no lote), e o ritmo pela metade por 3 minutos depois de um 429 da 1inch.
@Suite("Rede: o orcamento da 1inch no aparelho")
struct OneInchRateLimiterTests {
    @Test("Auditoria de 17/12/2026, H2: o padrao e o teto publicado do plano da chave (60 por minuto); o lote anda a 40 (1,5 s)")
    func publishedCeiling() async throws {
        #expect(OneInchRateLimiter.defaultPerMinute == 60)
        let clock = LimiterClock()
        let batch = OneInchRateLimiter(clock: { clock.now }, sleep: { clock.sleep($0) })
        var times: [TimeInterval] = []
        for _ in 0..<100 {
            try await batch.acquire(.patient)
            times.append(clock.now)
        }
        #expect(zip(times.dropFirst(5), times.dropFirst(6)).allSatisfy { abs($1 - $0 - 1.5) < 0.000_1 })
        // 100 vezes no trilho do lote: a rajada de 6 e depois 1,5 s cada (menos de 2,5 minutos).
        #expect(clock.now - 1_000 < 150)
    }

    @Test("Rajada: as 6 primeiras saem sem espera; a 7a espera um intervalo (2 s)")
    func burst() async throws {
        let clock = LimiterClock()
        let limiter = clock.limiter()
        for _ in 0..<6 { try await limiter.acquire(.interactive) }
        #expect(clock.sleeps.isEmpty && clock.now == 1_000)
        try await limiter.acquire(.interactive)
        #expect(clock.sleeps == [2])
    }

    @Test("Ritmo: 100 pedidos seguidos da tela levam (100 - 6) x 2 s; o lote anda a 2/3 (3 s); nenhuma janela de 60 s passa do teto")
    func sustained() async throws {
        let clock = LimiterClock()
        let limiter = clock.limiter()
        var times: [TimeInterval] = []
        for _ in 0..<100 {
            try await limiter.acquire(.interactive)
            times.append(clock.now)
        }
        #expect(clock.now - 1_000 == 188)
        for (index, start) in times.enumerated() {
            let inWindow = times[index...].prefix { $0 < start + 60 }.count
            #expect(inWindow <= 30 + 6)
        }
        // Depois da rajada, nunca dois pedidos a menos de 2 s um do outro.
        #expect(zip(times.dropFirst(6), times.dropFirst(7)).allSatisfy { $1 - $0 >= 2 })
        // Pentest de 15/12/2026, I2: o lote sozinho, a 20 por minuto (3 s), com a rajada do trilho dele (10 s adiantados).
        let batchClock = LimiterClock()
        let batch = batchClock.limiter()
        var batchTimes: [TimeInterval] = []
        for _ in 0..<50 {
            try await batch.acquire(.patient)
            batchTimes.append(batchClock.now)
        }
        #expect(zip(batchTimes.dropFirst(4), batchTimes.dropFirst(5)).allSatisfy { abs($1 - $0 - 3) < 0.000_1 })
        for (index, start) in batchTimes.enumerated() {
            #expect(batchTimes[index...].prefix { $0 < start + 60 }.count <= 20 + 4)
        }
        // Parado um minuto, a rajada volta inteira.
        clock.advance(60)
        let before = clock.sleeps.count
        for _ in 0..<6 { try await limiter.acquire(.interactive) }
        #expect(clock.sleeps.count == before)
    }

    @Test("Teto da tela: a espera acima de 20 s falha com o 429 de sempre, sem tomar a vez; o lote espera")
    func boundedInteractive() async throws {
        let clock = LimiterClock()
        // Sem o relogio andar: as reservas se acumulam como pedidos ao mesmo tempo.
        let limiter = clock.limiter(advancing: false)
        var waits: [TimeInterval] = []
        for _ in 0..<16 { waits.append(try #require(await limiter.reserve(.interactive))) }
        #expect(waits == [0, 0, 0, 0, 0, 0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20])
        // A 17a esperaria 22 s: a tela recebe o 429 ("os provedores estao limitando as consultas").
        await #expect(throws: HTTPClient.Failure.status(429)) { try await limiter.acquire(.interactive) }
        #expect(await limiter.reserve(.interactive) == nil)
        // I2: o lote anda no trilho dele: nao espera atras da tela (e a tela nao espera atras dele).
        #expect(await limiter.reserve(.patient) == 0)
    }

    @Test("Paciencia do lote: pelo contexto (`patience`), ate 5 minutos; passado isso, o 429")
    func patientMode() async throws {
        let clock = LimiterClock()
        let limiter = clock.limiter(advancing: false)
        for _ in 0..<16 { _ = await limiter.reserve(.interactive) }
        // Pelo contexto do lote: o trilho do lote, sem falhar.
        try await OneInchRateLimiter.$patience.withValue(.patient) { try await limiter.acquire() }
        // Fora do contexto, a tela de novo.
        await #expect(throws: HTTPClient.Failure.status(429)) { try await limiter.acquire() }
        var last: TimeInterval = 0
        while let wait = await limiter.reserve(.patient) { last = wait }
        #expect(last <= OneInchRateLimiter.patientWait && last > OneInchRateLimiter.patientWait - 3.000_1)
        await #expect(throws: HTTPClient.Failure.status(429)) {
            try await OneInchRateLimiter.$patience.withValue(.patient) { try await limiter.acquire() }
        }
    }

    @Test("Pentest de 15/12/2026, I2: com o lote enfileirado minutos adiante, a tela ainda tem a vez dela (o terco que sobra)")
    func interactiveShareDuringBatch() async throws {
        let clock = LimiterClock()
        let limiter = clock.limiter(advancing: false)
        // O lote de 100 ordens reserva tudo de uma vez (ate 5 minutos adiante).
        var queued = 0
        while await limiter.reserve(.patient) != nil { queued += 1 }
        #expect(queued > 90)
        // A tela, logo depois: o trilho dela, a 6 s (o terco que sobra) com a rajada de 10 s, dentro dos 20 s. Antes, a
        // primeira ja passava dos 20 s (atras de 5 minutos de lote) e falhava com o 429.
        var waits: [TimeInterval] = []
        while let wait = await limiter.reserve(.interactive) { waits.append(wait) }
        #expect(waits == [0, 0, 2, 8, 14, 20])
    }

    @Test("429 da 1inch: o ritmo cai pela metade (4 s), sem rajada, por 3 minutos; depois volta")
    func backoff() async throws {
        let clock = LimiterClock()
        let limiter = clock.limiter()
        try await limiter.acquire(.interactive)
        await limiter.noteRateLimited()
        #expect(await limiter.isSlow())
        let start = clock.sleeps.count
        for _ in 0..<5 { try await limiter.acquire(.interactive) }
        // A primeira espera ate o intervalo lento depois do 429; as outras, 4 s cada (nenhuma rajada).
        #expect(clock.sleeps.dropFirst(start).allSatisfy { $0 >= 4 } && clock.sleeps.count - start == 5)
        clock.advance(OneInchRateLimiter.backoffTime)
        #expect(!(await limiter.isSlow()))
        let back = clock.sleeps.count
        for _ in 0..<6 { try await limiter.acquire(.interactive) }
        #expect(clock.sleeps.count == back)
    }
}

/// Um api.1inch.com de mentira so deste arquivo (o contador do `OneInchCountingStub` e dividido com a suite do interruptor,
/// que roda em paralelo): conta os pedidos e responde uma lista vazia.
final class OneInchBudgetStub: URLProtocol, @unchecked Sendable {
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

/// Um api.1inch.com de mentira que responde 429 a tudo e conta os pedidos.
final class OneInch429Stub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen = 0
    static var requests: Int { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.withLock { Self.seen += 1 }
        guard let url = request.url, let client else { return }
        let body = Data("{\"code\":\"TOO_MANY\"}".utf8)
        client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1",
                                                             headerFields: ["Content-Length": "\(body.count)"])!,
                           cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: body)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Rede: o cliente da 1inch no orcamento", .serialized, .oneInchOn)
struct OneInchClientBudgetTests {
    typealias C = OneInchClientTests

    static func signedPlan() throws -> (OneInchLimitOrderPlan, SignedTransaction) {
        let order = try C.sibling()
        let hash = try order.orderHash()
        let plan = OneInchLimitOrderPlan(
            signingPlan: SigningPlan(walletID: UUID(), chain: .ethereum, review: PlanReview(kind: .limitOrder, title: "", lines: []), transactions: []),
            order: order, orderHash: hash, cowUID: nil)
        let raw = try #require(Hex.decode(String(try C.signature(hash).dropFirst(2))))
        return (plan, SignedTransaction(chainID: "1", raw: raw, encoded: "", id: Hex.encode(hash, prefix: true)))
    }

    @Test("Cada pedido espera a vez; passado o teto, nada sai do aparelho: a leitura falha com o 429, o envio e a recusa certa")
    func refusedBeforeTheNetwork() async throws {
        let clock = LimiterClock()
        // Uma vez por minuto, sem rajada, e o relogio parado: a segunda leitura esperaria 60 s.
        let limiter = clock.limiter(perMinute: 1, burst: 1, advancing: false)
        let http = HTTPClient(protocolClasses: [OneInchBudgetStub.self], allowedHosts: ["api.1inch.com"])
        let client = OneInchClient(client: http, key: "chave-de-teste", limiter: limiter)
        let before = OneInchBudgetStub.requests
        _ = try await client.openOrders(owner: C.owner, chain: .ethereum)
        #expect(OneInchBudgetStub.requests == before + 1)
        await #expect(throws: HTTPClient.Failure.status(429)) { _ = try await client.openOrders(owner: C.owner, chain: .ethereum) }
        await #expect(throws: HTTPClient.Failure.status(429)) {
            _ = try await client.feeTerms(chain: .ethereum, makerAsset: C.weth.contract, takerAsset: C.usdc.contract, makingAmount: 1, takingAmount: 1)
        }
        await #expect(throws: HTTPClient.Failure.status(429)) { _ = try await client.order(hash: [UInt8](repeating: 7, count: 32), owner: C.owner, chain: .ethereum) }
        #expect(OneInchBudgetStub.requests == before + 1)
        // O envio espera como o lote (ate 5 minutos): o que passa disso nao sai do aparelho, e o erro diz isso (`notSent`, pentest
        // de 15/12/2026, B3), nunca a recusa da 1inch.
        let slow = clock.limiter(perMinute: 0.1, burst: 1, advancing: false)
        let sender = OneInchClient(client: http, key: "chave-de-teste", limiter: slow)
        _ = await slow.reserve(.patient)
        let (plan, signature) = try Self.signedPlan()
        await #expect(throws: OneInchClientError.notSent) { try await sender.submit(plan, signature: signature, owner: C.owner) }
        #expect(OneInchBudgetStub.requests == before + 1)
        // Sem a chave, a assinatura que nao confere e o host fora da lista: tambem `notSent`, sem pedido nenhum.
        let keylessSender = OneInchClient(client: http, key: nil, limiter: clock.limiter())
        await #expect(throws: OneInchClientError.notSent) { try await keylessSender.submit(plan, signature: signature, owner: C.owner) }
        let badSignature = SignedTransaction(chainID: "1", raw: [UInt8](repeating: 1, count: 65), encoded: "", id: signature.id)
        await #expect(throws: OneInchClientError.notSent) {
            try await OneInchClient(client: http, key: "chave-de-teste", limiter: clock.limiter()).submit(plan, signature: badSignature, owner: C.owner)
        }
        let closed = HTTPClient(protocolClasses: [OneInchBudgetStub.self], allowedHosts: ["outro.exemplo"])
        await #expect(throws: OneInchClientError.notSent) {
            try await OneInchClient(client: closed, key: "chave-de-teste", limiter: clock.limiter()).submit(plan, signature: signature, owner: C.owner)
        }
        #expect(OneInchBudgetStub.requests == before + 1)
        // Sem a chave, nada espera a vez (a recusa vem antes).
        let keyless = OneInchClient(client: http, key: nil, limiter: limiter)
        await #expect(throws: OneInchClientError.relayWithoutKey) { _ = try await keyless.openOrders(owner: C.owner, chain: .ethereum) }
    }

    @Test("Pentest de 15/12/2026, F2: a ordem so espera a vez no maximo 30 s (o lote, ate 5 min); a sessao e conferida depois da vez, antes do POST")
    func singleSubmitBoundAndSessionCheck() async throws {
        let http = HTTPClient(protocolClasses: [OneInchBudgetStub.self], allowedHosts: ["api.1inch.com"])
        let (plan, signature) = try Self.signedPlan()
        // Uma vez por minuto, sem rajada, o relogio parado: depois de uma reserva do trilho do lote, a seguinte espera 90 s.
        let clock = LimiterClock()
        let single = clock.limiter(perMinute: 1, burst: 1, advancing: false)
        _ = await single.reserve(.patient)
        let before = OneInchBudgetStub.requests
        let sender = OneInchClient(client: http, key: "chave-de-teste", limiter: single)
        // Fora do lote: 90 s passa dos 30 s de uma ordem so. Nada sai, e a vez nao e tomada.
        await #expect(throws: OneInchClientError.notSent) { try await sender.submit(plan, signature: signature, owner: C.owner) }
        #expect(OneInchBudgetStub.requests == before)
        #expect(await single.reserve(.patient, maxWait: OneInchClient.singleSubmitWait) == nil)
        // No lote (o contexto paciente), a mesma espera cabe nos 5 minutos: sai.
        try await OneInchRateLimiter.$patience.withValue(.patient) {
            try await sender.submit(plan, signature: signature, owner: C.owner, stillSameSession: { true })
        }
        #expect(OneInchBudgetStub.requests == before + 1)
        // A sessao mudou durante a espera da vez: a conferencia vem DEPOIS da espera, e nada sai.
        let waiting = LimiterClock()
        let slow = waiting.limiter(perMinute: 1, burst: 1)
        _ = await slow.reserve(.patient)
        let seen = SleepsSeen()
        let late = OneInchClient(client: http, key: "chave-de-teste", limiter: slow)
        await #expect(throws: OneInchClientError.notSent) {
            try await OneInchRateLimiter.$patience.withValue(.patient) {
                try await late.submit(plan, signature: signature, owner: C.owner, stillSameSession: {
                    seen.set(waiting.sleeps)
                    return false
                })
            }
        }
        #expect(seen.value == [90])
        #expect(OneInchBudgetStub.requests == before + 1)
    }

    @Test("O 429 da 1inch corta o ritmo do aparelho pela metade; o envio recusado com 429 segue a recusa certa de sempre")
    func serverRateLimit() async throws {
        let clock = LimiterClock()
        let limiter = clock.limiter()
        let http = HTTPClient(protocolClasses: [OneInch429Stub.self], allowedHosts: ["api.1inch.com"])
        let client = OneInchClient(client: http, key: "chave-de-teste", limiter: limiter)
        await #expect(throws: HTTPClient.Failure.status(429)) { _ = try await client.openOrders(owner: C.owner, chain: .ethereum) }
        #expect(await limiter.isSlow())
        let other = clock.limiter()
        let sender = OneInchClient(client: http, key: "chave-de-teste", limiter: other)
        let (plan, signature) = try Self.signedPlan()
        await #expect(throws: OneInchClientError.rejected(429, code: "TOOMANY")) { try await sender.submit(plan, signature: signature, owner: C.owner) }
        #expect(await other.isSlow())
    }
}

/// O que a conferencia da sessao viu do relogio quando rodou (F2).
final class SleepsSeen: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [TimeInterval]?
    var value: [TimeInterval]? { lock.withLock { seen } }
    func set(_ sleeps: [TimeInterval]) { lock.withLock { seen = sleeps } }
}
