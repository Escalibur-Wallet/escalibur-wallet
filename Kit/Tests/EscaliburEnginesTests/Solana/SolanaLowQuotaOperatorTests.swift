import EscaliburChains
import EscaliburCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// Tres RPCs de mentira da Solana, um deles com cota por minuto (o Tatum sem chave, medido em 08/12/2026: cerca de 5
/// chamadas por minuto, depois 429 por um minuto). O relogio e de mentira: cada consulta da tela avanca 3 s.
final class SolanaQuotaStub: URLProtocol, @unchecked Sendable {
    struct World {
        /// A altura de bloco confirmada e a finalizada que os nos dizem.
        var height: UInt64 = 1_000
        var finalized: UInt64 = 990
        /// O blockhash ainda vale no estado finalizado?
        var blockhashValid = true
        /// O `context.slot` das respostas do `isBlockhashValid`, e o que um host responde de diferente (valor e slot).
        var blockhashSlot: UInt64 = 1_000
        var blockhashAnswer: [String: (valid: Bool, slot: UInt64)] = [:]
        /// O status da assinatura que cada host devolve (JSON do item, ou "null").
        var status: [String: String] = [:]
        /// Chamadas do host de cota baixa no ultimo minuto do relogio de mentira, e ate quando ele recusa.
        var quotaCalls: [Date] = []
        var refusingUntil = Date.distantPast
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var calls: [String: Int] = [:]
    }

    nonisolated(unsafe) private static var world = World()
    private static let lock = NSLock()
    static let quotaHost = "sol-c.test"
    static let quotaPerMinute = 5

    static func reset(_ change: (inout World) -> Void = { _ in }) { lock.withLock { world = World(); change(&world) } }
    static func change(_ change: (inout World) -> Void) { lock.withLock { change(&world) } }
    static var now: Date { lock.withLock { world.now } }
    static func calls(_ host: String) -> Int { lock.withLock { world.calls[host] ?? 0 } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private static func body(of request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }

    /// O `result` do metodo, ou nil para recusar com 429.
    private static func answer(host: String, method: String) -> String? {
        lock.withLock {
            world.calls[host, default: 0] += 1
            if host == quotaHost {
                if world.now < world.refusingUntil { return nil }
                world.quotaCalls = world.quotaCalls.filter { world.now.timeIntervalSince($0) < 60 }
                guard world.quotaCalls.count < quotaPerMinute else {
                    world.refusingUntil = world.now.addingTimeInterval(60)
                    return nil
                }
                world.quotaCalls.append(world.now)
            }
            switch method {
            case "getSignatureStatuses": return #"{"context":{"slot":1},"value":[\#(world.status[host] ?? "null")]}"#
            case "getEpochInfo":
                // A mesma resposta para confirmado e finalizado nao serve: o corpo diz qual foi pedido, e o teste guarda os dois.
                return nil
            case "isBlockhashValid":
                let own = world.blockhashAnswer[host]
                return #"{"context":{"slot":\#(own?.slot ?? world.blockhashSlot)},"value":\#(own?.valid ?? world.blockhashValid)}"#
            default: return "null"
            }
        }
    }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        let requestBody = Self.body(of: request)
        struct Call: Decodable { let method: String }
        let method = (try? JSONDecoder().decode(Call.self, from: requestBody))?.method ?? ""
        let host = url.host ?? ""
        var result = Self.answer(host: host, method: method)
        if method == "getEpochInfo" {
            // `getEpochInfo` nao e do host de cota baixa neste teste (ele vai por ultimo e os dois primeiros respondem).
            let finalized = String(decoding: requestBody, as: UTF8.self).contains("finalized")
            let height = Self.lock.withLock { finalized ? Self.world.finalized : Self.world.height }
            result = #"{"absoluteSlot":\#(height + 100),"blockHeight":\#(height),"epoch":1,"slotIndex":1,"slotsInEpoch":432000,"transactionCount":1}"#
        }
        let body = result.map { Data(#"{"jsonrpc":"2.0","id":1,"result":\#($0)}"#.utf8) }
        client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: body == nil ? 429 : 200, httpVersion: "HTTP/1.1", headerFields: [:])!,
                           cacheStoragePolicy: .notAllowed)
        if let body { client.urlProtocol(self, didLoad: body) }
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Solana: o operador de cota baixa nao prende o veredito (08/12/2026)", .serialized)
struct SolanaLowQuotaOperatorTests {
    static let hosts = ["sol-a.test", "sol-b.test", SolanaQuotaStub.quotaHost]
    static let signature = "5VERv8NMvzbJMEkV8xnrLkEaWRtSz9CosKDYjCJjBRnbJLgp8uirBgmQpjKhoR4tjF3ZpRzrFmBV6UjKdiSZkQUW"
    static let blockhash = try! SolanaBlockhash(base58: "J7rBdM6AecPDEZp8aPq5iPSNKVkU5Q76F3oAV4eW5wsW")
    static let deadline: UInt64 = 1_100

    /// A ordem da lista de producao antes da correcao: o de cota baixa no meio. Marcado, vai para o fim.
    static var providers: [ProviderPool.Provider] {
        [
            .init(name: "sol-a", baseURL: URL(string: "https://sol-a.test")!),
            .init(name: "sol-c", baseURL: URL(string: "https://sol-c.test")!, lowQuota: true),
            .init(name: "sol-b", baseURL: URL(string: "https://sol-b.test")!),
        ]
    }

    static func network() -> SolanaLiveNetwork {
        let client = HTTPClient(protocolClasses: [SolanaQuotaStub.self], allowedHosts: Set(hosts))
        let gate = SolanaQuotaGate(now: { SolanaQuotaStub.now })
        let reader = SolanaNetworkReader(client: client, providers: providers, gate: gate)
        return SolanaLiveNetwork(reader: reader, broadcaster: SolanaBroadcaster(client: client, providers: providers, reader: reader))
    }

    /// O slot em que o blockhash do plano foi lido.
    static let readSlot: UInt64 = 500

    static var transfer: SolanaTransferBook.Transfer {
        SolanaTransferBook.Transfer(
            signed: SignedTransaction(chainID: Chain.solana.id, raw: [1], encoded: "AQ==", id: signature), blockhash: blockhash,
            lastValidBlockHeight: deadline, readSlot: readSlot, lastSent: SolanaQuotaStub.now
        )
    }

    /// Uma consulta da tela: o relogio anda 3 s.
    static func tick(_ network: SolanaLiveNetwork) async -> SolanaConfirmation? {
        SolanaQuotaStub.change { $0.now += 3 }
        return try? await SolanaTransfers.confirmation(signature, transfer: transfer, network: network)
    }

    @Test("45 consultas antes do prazo e depois a vencida: venceu, e o operador de cota baixa nao e chamado no acompanhamento")
    func expiresAfterLongWatch() async {
        SolanaQuotaStub.reset()
        let network = Self.network()
        for _ in 0..<45 { #expect(await Self.tick(network) == .pending) }
        // O acompanhamento de 135 s nao gastou a cota: o operador de cota baixa nao recebeu nenhuma chamada.
        #expect(SolanaQuotaStub.calls(SolanaQuotaStub.quotaHost) == 0)
        // O prazo passou com folga, o blockhash nao vale mais, e nenhum historico conhece a transacao.
        SolanaQuotaStub.change { $0.height = 1_400; $0.finalized = 1_300; $0.blockhashValid = false }
        #expect(await Self.tick(network) == .expired)
        // Uma pergunta por veredito: o blockhash e o historico.
        #expect(SolanaQuotaStub.calls(SolanaQuotaStub.quotaHost) == 2)
    }

    @Test("O operador de cota baixa em 429 na hora do veredito: pendente, e a consulta seguinte tenta de novo ate vencer")
    func retriesAfterRefusal() async {
        // Outra parte do app gastou a cota: ele recusa por um minuto.
        SolanaQuotaStub.reset { $0.height = 1_400; $0.finalized = 1_300; $0.blockhashValid = false; $0.refusingUntil = $0.now.addingTimeInterval(60) }
        let network = Self.network()
        // Com dois donos so, nunca "venceu".
        #expect(await Self.tick(network) != .expired)
        var verdict: SolanaConfirmation?
        var ticks = 0
        // No maximo 2 minutos e meio de consultas a cada 3 s: o veredito tem de sair, e nao ficar pendente para sempre.
        while verdict != .expired, ticks < 50 {
            verdict = await Self.tick(network)
            ticks += 1
        }
        #expect(verdict == .expired)
        // A cancela espera o minuto do 429 em vez de insistir: poucas chamadas, e nao uma por consulta.
        #expect(SolanaQuotaStub.calls(SolanaQuotaStub.quotaHost) <= 6)
    }

    @Test("M1: o par fixo mente a altura e segura os bytes; o terceiro, honesto, responde `false` cedo (o estado finalizado dele ainda nao chegou no blockhash): pendente, nunca venceu")
    func earlyFalseOfTheHonestThird() async {
        // Os dois do par: a altura ja passou do prazo com folga, e o blockhash "nao vale" num slot bem a frente. O terceiro
        // diz a verdade: no estado finalizado dele (slot 480, antes do slot 500 da leitura) o blockhash ainda nao existe.
        SolanaQuotaStub.reset { world in
            world.height = 1_400
            world.finalized = 1_300
            world.blockhashValid = false
            world.blockhashSlot = 9_999
            world.blockhashAnswer[SolanaQuotaStub.quotaHost] = (false, 480)
        }
        let network = Self.network()
        for _ in 0..<40 { #expect(await Self.tick(network) != .expired) }
        // O `false` cedo nao ficou guardado: o estado finalizado do terceiro chega no blockhash e ele passa a dizer `true`.
        SolanaQuotaStub.change { $0.blockhashAnswer[SolanaQuotaStub.quotaHost] = (true, 540) }
        for _ in 0..<40 { #expect(await Self.tick(network) != .expired) }
        // No mesmo slot da leitura ainda nao prova nada.
        SolanaQuotaStub.change { $0.blockhashAnswer[SolanaQuotaStub.quotaHost] = (false, Self.readSlot) }
        for _ in 0..<40 { #expect(await Self.tick(network) != .expired) }
        // So quando o estado finalizado dele passa do slot da leitura e o blockhash sai de la: venceu.
        SolanaQuotaStub.change { $0.blockhashAnswer[SolanaQuotaStub.quotaHost] = (false, 900) }
        var verdict: SolanaConfirmation?
        var ticks = 0
        while verdict != .expired, ticks < 60 {
            verdict = await Self.tick(network)
            ticks += 1
        }
        #expect(verdict == .expired)
    }

    @Test("M1: o par fixo mente e o terceiro esta sem vez (429 o tempo todo), ou o registro nao tem o slot da leitura: pendente, nunca venceu com dois")
    func pairAloneNeverExpires() async {
        SolanaQuotaStub.reset { world in
            world.height = 1_400
            world.finalized = 1_300
            world.blockhashValid = false
            world.blockhashSlot = 9_999
            world.refusingUntil = .distantFuture
        }
        let network = Self.network()
        for _ in 0..<60 { #expect(await Self.tick(network) != .expired) }
        // Os tres dizendo `false` num slot alto, mas o registro sem o slot da leitura: nenhum `false` conta.
        SolanaQuotaStub.reset { $0.height = 1_400; $0.finalized = 1_300; $0.blockhashValid = false; $0.blockhashSlot = 9_999 }
        let unslotted = SolanaTransferBook.Transfer(
            signed: SignedTransaction(chainID: Chain.solana.id, raw: [1], encoded: "AQ==", id: Self.signature), blockhash: Self.blockhash,
            lastValidBlockHeight: Self.deadline, lastSent: SolanaQuotaStub.now
        )
        let fresh = Self.network()
        for _ in 0..<10 {
            SolanaQuotaStub.change { $0.now += 3 }
            #expect((try? await SolanaTransfers.confirmation(Self.signature, transfer: unslotted, network: fresh)) != .expired)
        }
    }

    @Test("A troca que entrou e falhou: falhou com os tres donos, tambem depois de um acompanhamento longo")
    func failedAfterLongWatch() async {
        SolanaQuotaStub.reset()
        let network = Self.network()
        for _ in 0..<45 { #expect(await Self.tick(network) == .pending) }
        let failed = #"{"slot":5,"confirmations":null,"err":{"InstructionError":[2,{"Custom":6001}]},"confirmationStatus":"finalized"}"#
        SolanaQuotaStub.change { world in for host in Self.hosts { world.status[host] = failed } }
        guard case .failed = await Self.tick(network) else { Issue.record("deveria dizer que falhou"); return }
        // Um dono ainda sem a transacao: pendente, nunca "falhou" com dois.
        SolanaQuotaStub.reset { world in for host in Self.hosts.dropLast() { world.status[host] = failed } }
        #expect(await Self.tick(Self.network()) == .pending)
    }

    @Test("A cancela: duas perguntas seguidas, uma a cada 20 s, nunca mais de 5 por minuto, e um minuto parado depois do 429")
    func gateBudget() async {
        let clock = Clock()
        let gate = SolanaQuotaGate(now: { clock.now })
        let provider = Self.providers[1]
        var granted: [Date] = []
        for _ in 0..<600 {
            if await gate.turn(provider, key: "k") == .go { granted.append(clock.now) }
            clock.advance(1)
        }
        for moment in granted {
            #expect(granted.filter { $0 >= moment && $0.timeIntervalSince(moment) < 60 }.count <= 5)
        }
        #expect(granted.count >= 28)
        await gate.failed(provider, error: HTTPClient.Failure.status(429))
        #expect(await gate.turn(provider, key: "k") == .wait)
        clock.advance(61)
        #expect(await gate.turn(provider, key: "k") == .go)
        // A resposta que nao muda mais sai sem gastar a vez.
        await gate.answered(provider, key: "fixo", data: Data([0]))
        for _ in 0..<10 { #expect(await gate.turn(provider, key: "fixo") == .cached(Data([0]))) }
    }

    @Test("A ordem do conjunto: o operador de cota baixa por ultimo, e a transmissao vai aos outros dois")
    func lowQuotaGoesLast() async {
        let pool = ProviderPool(Self.providers, draws: true)
        #expect(await pool.available().map(\.name) == ["sol-a", "sol-b", "sol-c"])
        for _ in 0..<30 { #expect(pool.consensusOrder(Self.providers).last?.name == "sol-c") }
        #expect(Endpoints.solana.filter(\.lowQuota).map(\.name) == ["tatum"])
        #expect(Endpoints.solana.last?.lowQuota == true)
    }

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
    }
}

/// Conta as chamadas por host e repassa para a rede de verdade (so leitura). So para a medida ao vivo.
final class SolanaCountingRelay: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    nonisolated(unsafe) private static var refusals: [String: Int] = [:]
    private static let lock = NSLock()
    private static let session = URLSession(configuration: .ephemeral)
    private var relay: URLSessionDataTask?

    static func reset() { lock.withLock { counts = [:]; refusals = [:] } }
    static var snapshot: (calls: [String: Int], refused: [String: Int]) { lock.withLock { (counts, refusals) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var forwarded = request
        if forwarded.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                data.append(buffer, count: read)
            }
            stream.close()
            forwarded.httpBody = data
        }
        let host = request.url?.host ?? ""
        Self.lock.withLock { Self.counts[host, default: 0] += 1 }
        // No Android o `URLProtocol` nao e Sendable (corelibs): o `self` fraco vai numa caixa, so para este teste.
        struct Weak: @unchecked Sendable { weak var relay: SolanaCountingRelay? }
        let weak = Weak(relay: self)
        relay = Self.session.dataTask(with: forwarded) { data, response, error in
            guard let self = weak.relay, let client = self.client else { return }
            if let response {
                if (response as? HTTPURLResponse)?.statusCode == 429 { Self.lock.withLock { Self.refusals[host, default: 0] += 1 } }
                client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            if let data { client.urlProtocol(self, didLoad: data) }
            if let error { client.urlProtocol(self, didFailWithError: error) } else { client.urlProtocolDidFinishLoading(self) }
        }
        relay?.resume()
    }

    override func stopLoading() { relay?.cancel() }
}

/// A medida ao vivo do acompanhamento (so leitura, nada e transmitido): uma assinatura que a rede nao conhece e um blockhash
/// antigo, pelo caminho de verdade (`SolanaTransfers.confirmation`), contando as chamadas por operador. So com ESCALIBUR_REDE=1.
@Suite("Solana ao vivo: chamadas por operador no acompanhamento", .enabled(if: ProcessInfo.processInfo.environment["ESCALIBUR_REDE"] == "1"), .serialized)
struct SolanaTrackingLiveMeasure {
    /// 64 bytes que nao sao assinatura de transacao nenhuma (uma transacao descartada): `sha512("escalibur: medida do acompanhamento")`.
    static let signature = Base58.bitcoin.encode(Hash.sha512(Array("escalibur: medida do acompanhamento".utf8)))
    /// Um blockhash de 2026 que ja saiu do estado finalizado ha muito tempo.
    static let blockhash = try! SolanaBlockhash(base58: "J7rBdM6AecPDEZp8aPq5iPSNKVkU5Q76F3oAV4eW5wsW")

    static func transfer(deadline: UInt64) -> SolanaTransferBook.Transfer {
        SolanaTransferBook.Transfer(
            signed: SignedTransaction(chainID: Chain.solana.id, raw: [1], encoded: "AQ==", id: signature), blockhash: blockhash,
            lastValidBlockHeight: deadline, readSlot: 1, lastSent: Date()
        )
    }

    @Test("Um minuto de acompanhamento a cada 3 s antes do prazo, e depois o veredito da vencida")
    func measure() async throws {
        let client = HTTPClient(protocolClasses: [SolanaCountingRelay.self])
        let reader = SolanaNetworkReader(client: client, gate: SolanaQuotaGate())
        let network = SolanaLiveNetwork(reader: reader, broadcaster: SolanaBroadcaster(client: client, reader: reader))
        let height = try await network.blockHeight()
        SolanaCountingRelay.reset()

        // Antes do prazo: 20 consultas, uma a cada 3 s, como a tela do envio.
        let waiting = Self.transfer(deadline: height + 100_000)
        let started = Date()
        var pendings = 0
        for _ in 0..<20 {
            if (try? await SolanaTransfers.confirmation(Self.signature, transfer: waiting, network: network)) == .pending { pendings += 1 }
            try await Task.sleep(nanoseconds: 3_000_000_000)
        }
        let before = SolanaCountingRelay.snapshot
        print("MEDIDA antes do prazo: \(Int(Date().timeIntervalSince(started))) s, pendente em \(pendings)/20, chamadas \(before.calls.sorted { $0.key < $1.key }), 429 \(before.refused)")
        #expect(pendings == 20)
        #expect((before.calls["solana-mainnet.gateway.tatum.io"] ?? 0) == 0)

        // Depois do prazo: o veredito, em quantas consultas, e quantas chamadas cada um recebeu.
        SolanaCountingRelay.reset()
        let expired = Self.transfer(deadline: 1)
        var verdict: SolanaConfirmation?
        var ticks = 0
        let verdictStart = Date()
        while verdict != .expired, ticks < 40 {
            verdict = try? await SolanaTransfers.confirmation(Self.signature, transfer: expired, network: network)
            ticks += 1
            if verdict != .expired { try await Task.sleep(nanoseconds: 3_000_000_000) }
        }
        let after = SolanaCountingRelay.snapshot
        print("MEDIDA vencida: \(String(describing: verdict)) em \(ticks) consulta(s), \(Int(Date().timeIntervalSince(verdictStart))) s, chamadas \(after.calls.sorted { $0.key < $1.key }), 429 \(after.refused)")
        #expect(verdict == .expired)
    }
}
