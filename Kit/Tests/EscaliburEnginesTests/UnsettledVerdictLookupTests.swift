import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// O par sorteado fecha em "venceu" e o terceiro dono fica em silencio (revisao de 08/12/2026). Antes o leitor devolvia
/// "pendente", o registro dos envios sem resposta lia isso como "a rede conhece" e soltava a conta, com a linha pendente
/// por dias, de uma transacao que nunca entrou. Agora e leitura que falhou: "sem resposta", e a conta segue segurada.
@Suite("Veredito negativo sem todos os donos: sem resposta, nunca \"a rede conhece\"")
struct UnsettledVerdictLookupTests {
    /// Um dono em silencio (prazo vencido) na frente de qualquer rede de mentira.
    struct SilentHost: ReaderTransport {
        let base: any ReaderTransport
        let host: String

        func send(_ request: ReaderRequest) async throws -> Data {
            if request.url.host == host { throw HTTPClient.Failure.timeout }
            return try await base.send(request)
        }
    }

    static func unsure(_ chain: Chain, address: String, hash: String) -> UnsureSend {
        UnsureSend(wallet: UUID(), chainID: chain.id, address: address, hash: hash, sentAt: Date(), asset: .native(chain), amount: 1, recipient: nil)
    }

    @Test("XRP Ledger: dois dizem vencida e o terceiro nao responde")
    func xrpl() async throws {
        typealias N = XRPLTestNetwork
        let plan = try await XRPLSendEngine(reader: N.reader(try N.fake())).plan(XRPLEngineTests.request(to: N.plain, tag: "7"))
        let signed = try N.signed(try #require(plan.transactions.first))
        let fake = try N.fake(submit: { _ in N.submitted("tesSUCCESS", hash: signed.id) })
        // A transmissao guarda o LastLedgerSequence; com os dois donos da lista, a vencida fecha.
        let two = XRPLSendEngine(reader: N.reader(fake))
        #expect(try await two.broadcast([signed], chain: .xrpl) == signed.id)
        // c-216/c-217: o "venceu" tambem pede a ponta validada de todos dois ledgers alem do LastLedgerSequence (o terceiro,
        // em silencio abaixo, tambem nao responde a ela).
        let last = try #require((plan.transactions.first as? XRPLTransaction)?.lastLedgerSequence)
        try N.validated(at: last + XRPLSendEngine.proofMargin, on: fake)
        let record = Self.unsure(.xrpl, address: N.owner, hash: signed.id)
        guard case .failed = await two.lookup(record, chain: .xrpl) else { Issue.record("com todos os donos, venceu"); return }
        // Tres donos na lista, o terceiro em silencio: sem resposta, na tela pendente.
        let providers = N.providers + [EngineFixture.provider("terceiro", "https://terceiro.test")]
        let three = XRPLSendEngine(reader: XRPLReader(transport: SilentHost(base: fake, host: "terceiro.test"), providers: providers))
        #expect(await three.lookup(record, chain: .xrpl) == .noAnswer)
        #expect(await three.status(signed.id, chain: .xrpl) == .pending)
        // c-221 (L1): o silencio segura ate uma hora alem do prazo previsto; dentro dela, ainda sem resposta. Depois, a regra de
        // antes: a pergunta sem o prazo ("nao conhece", os 30 minutos), e nunca "venceu" sem a prova inteira.
        let reader3 = XRPLReader(transport: SilentHost(base: fake, host: "terceiro.test"), providers: providers)
        let hour = XRPLSendEngine.silenceAfterDeadline
        let longest = TimeInterval(XRPLPlanner.validityLedgers(.coldDevice, requests: 2) + XRPLSendEngine.proofMargin)
            * XRPLSendEngine.secondsPerLedger + XRPLSendEngine.proofSlack
        let within = XRPLSendEngine(reader: reader3, now: { record.sentAt.addingTimeInterval(longest + hour - 60) })
        #expect(await within.lookup(record, chain: .xrpl) == .noAnswer)
        let after = XRPLSendEngine(reader: reader3, now: { record.sentAt.addingTimeInterval(longest + hour + 60) })
        #expect(await after.lookup(record, chain: .xrpl) == .notFound)
    }

    @Test("Tron: dois sem a transacao depois da expiracao e o terceiro nao responde")
    func tron() async throws {
        typealias R = TronRecorded
        let empty = try R.data("gettransactioninfobyid-vazio")
        let (signed, raw) = try TronTransmissionAndActivityTests.recordedSigned()
        let expiration = Date(timeIntervalSince1970: TimeInterval(raw.expiration) / 1000)
        let accepted = R.encode(["result": true, "txid": signed.id])
        let late = R.encode(["blockID": String(repeating: "0", count: 64),
                             "block_header": ["raw_data": ["number": 1, "timestamp": Int64(expiration.addingTimeInterval(600).timeIntervalSince1970 * 1000)]]])
        let transport = try R.Transport { _, path, _ in
            if path.hasSuffix("gettransactioninfobyid") { return empty }
            if path == "/walletsolidity/getnowblock" { return late }
            return path == "/wallet/broadcasthex" ? accepted : nil
        }
        let deadlines = TronSendEngine.Deadlines()
        let two = TronSendEngine(reader: TronReader(transport: transport, providers: R.providers), deadlines: deadlines, now: { expiration })
        _ = try await two.broadcast([signed], chain: .tron)
        let record = Self.unsure(.tron, address: R.owner, hash: signed.id)
        guard case .failed = await two.lookup(record, chain: .tron) else { Issue.record("com todos os donos, venceu"); return }
        let providers = R.providers + [ProviderPool.Provider(name: "terceiro", baseURL: URL(string: "https://terceiro.test")!)]
        let reader = TronReader(transport: SilentHost(base: transport, host: "terceiro.test"), providers: providers)
        let three = TronSendEngine(reader: reader, deadlines: deadlines, now: { expiration })
        #expect(await three.lookup(record, chain: .tron) == .noAnswer)
        #expect(await three.status(signed.id, chain: .tron) == .pending)
    }

    @Test("Sui: dois sem a transacao depois da epoca de validade e o terceiro nao responde")
    func sui() async throws {
        let digest = "HkPo6rYPyDY53x1MBszvSZVZyixVN7CHvCJGX381czAh"
        let missing = try SuiRecorded.data("BatchGetTransactions-nao-achada.bin")
        let transport = try SuiRecorded.Transport { method in method == "BatchGetTransactions" ? missing : nil }
        let deadlines = SuiSendEngine.Deadlines()
        await deadlines.record(digest, validUntilEpoch: 1_263)
        let record = Self.unsure(.sui, address: SuiRecorded.owner, hash: digest)
        // Os tres donos respondem: venceu.
        guard case .failed = await SuiRecorded.engine(transport, deadlines: deadlines).lookup(record, chain: .sui) else {
            Issue.record("com todos os donos, venceu")
            return
        }
        let providers = ["suifoundation", "suiscan", "nodeinfra"].map { ProviderPool.Provider(name: $0, baseURL: URL(string: "https://\($0).test")!) }
        let reader = SuiReader(transport: SilentHost(base: transport, host: "nodeinfra.test"), providers: providers,
                               graphQL: URL(string: "https://graphql.test/graphql"), pacing: 0)
        let engine = SuiSendEngine(reader: reader, deadlines: deadlines)
        #expect(await engine.lookup(record, chain: .sui) == .noAnswer)
        #expect(await engine.status(digest, chain: .sui) == .pending)
    }

    /// Poe o dono no banco do disjuntor, como depois de um 429 de minutos antes.
    static func bench(_ pool: ProviderPool, _ name: String) async {
        guard let provider = await pool.providers.first(where: { $0.name == name }) else { Issue.record("sem o provedor \(name)"); return }
        await pool.reportFailure(provider, error: HTTPClient.Failure.status(429))
        #expect(await pool.benched(provider) != nil)
    }

    // Limite de 10 minutos, o da suite para travamento (17/12/2026): na suite inteira em paralelo, o tempo do teste conta a fila
    // do pool cooperativo (de 40 a 100 s com a maquina carregada, para menos de 1 s de trabalho), e 1 ou 2 minutos falhavam a toa.
    @Test("B10: o terceiro dono no banco do disjuntor tambem e perguntado, e a vencida fecha (XRP Ledger, Tron e Sui)", .timeLimit(.minutes(10)))
    func benchedOwnerIsAsked() async throws {
        // Tron: tres donos, todos sem a transacao depois da expiracao; o terceiro esta no banco. Antes "todos" nunca fechava.
        typealias R = TronRecorded
        let empty = try R.data("gettransactioninfobyid-vazio")
        let (signed, raw) = try TronTransmissionAndActivityTests.recordedSigned()
        let expiration = Date(timeIntervalSince1970: TimeInterval(raw.expiration) / 1000)
        let accepted = R.encode(["result": true, "txid": signed.id])
        let late = R.encode(["blockID": String(repeating: "0", count: 64),
                             "block_header": ["raw_data": ["number": 1, "timestamp": Int64(expiration.addingTimeInterval(600).timeIntervalSince1970 * 1000)]]])
        let tronTransport = try R.Transport { _, path, _ in
            if path.hasSuffix("gettransactioninfobyid") { return empty }
            if path == "/walletsolidity/getnowblock" { return late }
            return path == "/wallet/broadcasthex" ? accepted : nil
        }
        let tronProviders = R.providers + [ProviderPool.Provider(name: "terceiro", baseURL: URL(string: "https://terceiro.test")!)]
        let tronReader = TronReader(transport: tronTransport, providers: tronProviders)
        let tron = TronSendEngine(reader: tronReader, deadlines: TronSendEngine.Deadlines(), now: { expiration })
        _ = try await tron.broadcast([signed], chain: .tron)
        await Self.bench(tronReader.pool, "terceiro")
        guard case .failed = await tron.lookup(Self.unsure(.tron, address: R.owner, hash: signed.id), chain: .tron) else {
            Issue.record("Tron: com o terceiro no banco respondendo, venceu")
            return
        }

        // XRP Ledger: tres donos, a transmissao guarda o LastLedgerSequence, e o terceiro vai para o banco antes da pergunta.
        typealias N = XRPLTestNetwork
        let plan = try await XRPLSendEngine(reader: N.reader(try N.fake())).plan(XRPLEngineTests.request(to: N.plain, tag: "7"))
        let xrpSigned = try N.signed(try #require(plan.transactions.first))
        let fake = try N.fake(submit: { _ in N.submitted("tesSUCCESS", hash: xrpSigned.id) })
        let xrpReader = XRPLReader(transport: fake, providers: N.providers + [EngineFixture.provider("terceiro", "https://terceiro.test")])
        let xrp = XRPLSendEngine(reader: xrpReader)
        #expect(try await xrp.broadcast([xrpSigned], chain: .xrpl) == xrpSigned.id)
        // c-216/c-217: a ponta validada de todos, tambem a do terceiro no banco, dois ledgers alem do LastLedgerSequence.
        let xrpLast = try #require((plan.transactions.first as? XRPLTransaction)?.lastLedgerSequence)
        try N.validated(at: xrpLast + XRPLSendEngine.proofMargin, on: fake)
        await Self.bench(xrpReader.pool, "terceiro")
        guard case .failed = await xrp.lookup(Self.unsure(.xrpl, address: N.owner, hash: xrpSigned.id), chain: .xrpl) else {
            Issue.record("XRP Ledger: com o terceiro no banco respondendo, venceu")
            return
        }

        // Sui: o mesmo, com o terceiro no banco.
        let digest = "HkPo6rYPyDY53x1MBszvSZVZyixVN7CHvCJGX381czAh"
        let missing = try SuiRecorded.data("BatchGetTransactions-nao-achada.bin")
        let suiTransport = try SuiRecorded.Transport { method in method == "BatchGetTransactions" ? missing : nil }
        let deadlines = SuiSendEngine.Deadlines()
        await deadlines.record(digest, validUntilEpoch: 1_263)
        let suiProviders = ["suifoundation", "suiscan", "nodeinfra"].map { ProviderPool.Provider(name: $0, baseURL: URL(string: "https://\($0).test")!) }
        let suiReader = SuiReader(transport: suiTransport, providers: suiProviders, graphQL: URL(string: "https://graphql.test/graphql"), pacing: 0)
        await Self.bench(suiReader.pool, "nodeinfra")
        guard case .failed = await SuiSendEngine(reader: suiReader, deadlines: deadlines).lookup(Self.unsure(.sui, address: SuiRecorded.owner, hash: digest), chain: .sui) else {
            Issue.record("Sui: com o terceiro no banco respondendo, venceu")
            return
        }
    }
}

/// Um provedor recusou e outro ficou em silencio (`BroadcastUnanswered`): o motivo da recusa aparece, e a frase nunca diz que
/// nada saiu. So a Tron ligava o motivo ao texto; as outras redes que ligam `refusalNeedsEveryAnswer` caiam no texto geral
/// (revisao de 08/12/2026, B8).
@Suite("Transmissao sem resposta: o motivo da recusa na tela")
struct BroadcastUnansweredTextTests {
    static func text(_ error: SendEngineError) -> String { error.errorDescription ?? "" }

    @Test("TON, NEAR, Polkadot, Cardano, Aptos, Sui e Tron: o motivo, e nunca \"nada saiu\"")
    func reasonReachesEveryEngine() {
        for reason in [BroadcastRejection.insufficientFunds, .expired, .invalidSignature, .other] {
            let unanswered = BroadcastUnanswered(reason: reason, code: "x")
            let expected = BroadcastUnansweredText.text(reason)
            let texts = [
                Self.text(TONEngineText.broadcastError(unanswered)), Self.text(NEAREngineText.broadcastError(unanswered)),
                Self.text(PolkadotEngineText.broadcastError(unanswered)), Self.text(CardanoEngineText.broadcastError(unanswered)),
                Self.text(AptosEngineText.broadcastError(unanswered)), Self.text(SuiEngineText.broadcastError(unanswered)),
                Self.text(TronEngineText.broadcastError(unanswered)),
            ]
            for text in texts {
                #expect(text == expected)
                #expect(text.contains("Confira a Atividade antes de enviar de novo") && !text.contains("Nada") && !text.contains("—"))
            }
        }
        #expect(BroadcastUnansweredText.text(.insufficientFunds) != BroadcastUnansweredText.text(.expired))
        // O silencio puro (sem recusa nenhuma) segue no texto geral.
        #expect(Self.text(TONEngineText.broadcastError(HTTPClient.Failure.timeout)) == TONEngineText.broadcastUnconfirmed)
    }
}
