import EscaliburChains
import EscaliburCore
import EscaliburKeys
import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburChains
@testable import EscaliburEngines

/// Transmissao, acompanhamento e Atividade da TON contra as respostas gravadas, sem rede.
@Suite("Motor TON: transmissao, acompanhamento e Atividade")
struct TONTransmissionAndActivityTests {
    typealias R = TONRecorded

    /// Uma celula montada no teste com o prefixo de mensagem externa. A transmissao so
    /// confere a forma e o hash; a assinatura e conferida pelo contrato da carteira.
    static func message(prefix: UInt64 = 0b10) throws -> (signed: SignedTransaction, hash: [UInt8]) {
        var builder = TONCellBuilder()
        try builder.storeUInt(prefix, bits: 2)
        try builder.storeUInt(0xE5C0_1A77, bits: 32)
        let cell = builder.build()
        let boc = TONBOC.serialize(cell)
        return (SignedTransaction(chainID: "ton", raw: boc, encoded: Data(boc).base64EncodedString(), id: Hex.encode(cell.hash)), cell.hash)
    }

    static func accepting(_ hash: [UInt8]) throws -> R.Transport {
        let answer = Data("{\"ok\":true,\"result\":{\"hash\":\"\(Data(hash).base64EncodedString())\"}}".utf8)
        return try R.Transport { _, path, method, _ in
            if method == "sendBocReturnHash" { return answer }
            return path.hasSuffix("/blockchain/message") ? Data("{}".utf8) : nil
        }
    }

    // MARK: Transmissao

    @Test("Transmissao: devolve o hash da mensagem calculado dos bytes, o mesmo que o acompanhamento procura")
    func broadcast() async throws {
        let (signed, hash) = try Self.message()
        let deadlines = TONSendEngine.Deadlines()
        let id = try await R.engine(try Self.accepting(hash), deadlines: deadlines).broadcast([signed], chain: .ton)
        #expect(id == Hex.encode(hash))
        // Mensagem sem o corpo de uma carteira: nada fica lembrado, e o acompanhamento nunca a da por vencida.
        #expect(await deadlines.sent(for: id) == nil)
    }

    @Test("Prazo do acompanhamento: a carteira, o seqno e o valid_until do corpo assinado, 2 minutos aqui e 600 s na fria, em V4R2 e V5R1")
    func deadlineByOrigin() throws {
        let key = [UInt8](repeating: 0x21, count: 32)
        let destino = TONAddress(workchain: 0, hash: [UInt8](repeating: 0x55, count: 32))
        for version in [TONWalletVersion.v4r2, .v5r1] {
            let wallet = try TONWallet(publicKey: key, version: version)
            for (seconds, deploy) in [(120.0, false), (600.0, true)] {
                let until = UInt32(R.now.timeIntervalSince1970 + seconds)
                let transfer = try TONTransfer(
                    wallet: wallet, path: DefaultPaths.path(for: .ton), seqno: 77, validUntil: until,
                    messages: [TONOutgoingMessage(destination: destino, amount: 1, bounce: false, body: nil)],
                    mode: TONSendMode.standard | TONSendMode.ignoreErrors, deploy: deploy
                )
                let root = try transfer.externalMessage(body: try transfer.signedBody(signature: [UInt8](repeating: 7, count: 64)))
                #expect(TONSendEngine.validUntil(root) == until, "\(version) \(seconds)")
                #expect(TONSendEngine.sentMessage(root) == TONSentMessage(wallet: wallet.address, seqno: 77, validUntil: until), "\(version) \(seconds)")
            }
        }
    }

    @Test("Transmissao do que nao e mensagem externa, ou com id trocado: recusada sem sair nada")
    func broadcastRefusesForeignBytes() async throws {
        let (signed, hash) = try Self.message()
        let (internalMessage, _) = try Self.message(prefix: 0b00)
        let transport = try Self.accepting(hash)
        let engine = R.engine(transport)
        let wrongID = SignedTransaction(chainID: "ton", raw: signed.raw, encoded: signed.encoded, id: String(repeating: "0", count: 64))
        let wrongEncoding = SignedTransaction(chainID: "ton", raw: signed.raw, encoded: Data(signed.raw.dropLast()).base64EncodedString(), id: signed.id)
        for bad in [[internalMessage], [wrongID], [wrongEncoding], [signed, signed], []] {
            await #expect(throws: SendEngineError.message(TONEngineText.notOurTransaction)) { _ = try await engine.broadcast(bad, chain: .ton) }
        }
        #expect(transport.requests.isEmpty)
    }

    /// Respostas montadas no teste: a toncenter devolve outro hash e a tonapi aceita;
    /// depois, as duas APIs falham com erro de rede.
    @Test("Hash trocado num provedor: vale a aceitacao do outro, com o id daqui; falha nas duas: conferir antes de repetir")
    func broadcastFailures() async throws {
        let (signed, hash) = try Self.message()
        let lying = try Self.accepting([UInt8](repeating: 7, count: 32))
        #expect(try await R.engine(lying).broadcast([signed], chain: .ton) == Hex.encode(hash))
        let offline = try R.Transport { _, _, _, _ in throw HTTPClient.Failure.timeout }
        await #expect(throws: SendEngineError.message(TONEngineText.broadcastUnconfirmed)) {
            _ = try await R.engine(offline).broadcast([signed], chain: .ton)
        }
    }

    // MARK: Acompanhamento

    @Test("Transacao achada nas duas APIs: confirmado")
    func statusConfirmed() async throws {
        let status = await R.engine(try R.Transport()).status("732af3f9e362d8b32896464d6589f770a458a52a56eb45454a5f7cff92da407f", chain: .ton)
        #expect(status == .confirmed(detail: TONEngineText.confirmed))
    }

    /// O seqno gravado da carteira do dono (Fixtures/ton: `0xf966`).
    static let recordedSeqno: UInt32 = 0xF966

    /// Uma mensagem de verdade da carteira gravada, com o `seqno` e o `valid_until` pedidos.
    static func walletMessage(seqno: UInt32, validUntil: UInt32) throws -> SignedTransaction {
        let transfer = try TONTransfer(
            wallet: R.wallet, path: R.ownerPath, seqno: seqno, validUntil: validUntil,
            messages: [TONOutgoingMessage(destination: R.activeDestination, amount: 1, bounce: false, body: nil)],
            mode: TONSendMode.standard | TONSendMode.ignoreErrors, deploy: false
        )
        let root = try transfer.externalMessage(body: try transfer.signedBody(signature: [UInt8](repeating: 7, count: 64)))
        let boc = TONBOC.serialize(root)
        return SignedTransaction(chainID: "ton", raw: boc, encoded: Data(boc).base64EncodedString(), id: Hex.encode(root.hash))
    }

    /// Os dois indexadores sem a mensagem (a tonapi responde 404 e a toncenter, lista vazia), a transmissao aceita e a hora
    /// da rede de cada fonte (`gen_utime` do ultimo bloco da masterchain; nil: a fonte nao responde).
    static func emptyIndexers(_ signed: SignedTransaction, tonapiTime: UInt64?, toncenterTime: UInt64?) throws -> R.Transport {
        let empty = try R.data("toncenter-transactionsByMessage-vazio")
        let hash = Hex.decode(signed.id) ?? []
        let answer = Data("{\"ok\":true,\"result\":{\"hash\":\"\(Data(hash).base64EncodedString())\"}}".utf8)
        return try R.Transport { _, path, method, _ in
            if method == "sendBocReturnHash" { return answer }
            if path.hasSuffix("/blockchain/message") { return Data("{}".utf8) }
            if path.hasSuffix("/transaction") { throw HTTPClient.Failure.status(404) }
            if path.hasSuffix("/blockchain/masterchain-head") {
                guard let tonapiTime else { throw HTTPClient.Failure.timeout }
                return Data(#"{"gen_utime":\#(tonapiTime)}"#.utf8)
            }
            if path.hasSuffix("/masterchainInfo") {
                guard let toncenterTime else { throw HTTPClient.Failure.timeout }
                return Data(#"{"last":{"gen_utime":"\#(toncenterTime)"}}"#.utf8)
            }
            return path.hasSuffix("/transactionsByMessage") ? empty : nil
        }
    }

    static func unsure(_ id: String, context: String?) -> UnsureSend {
        UnsureSend(wallet: UUID(), chainID: "ton", address: R.wallet.address.friendly(bounceable: false), hash: id, sentAt: R.now,
                   asset: R.ton, amount: 1, recipient: nil, context: context)
    }

    @Test("A2: nada nas duas APIs so vence com a hora da REDE alem do prazo e o seqno da carteira parado nas duas fontes")
    func statusExpires() async throws {
        let until = UInt32(R.now.timeIntervalSince1970) + 120
        let signed = try Self.walletMessage(seqno: Self.recordedSeqno, validUntil: until)
        let late = R.now.addingTimeInterval(3_600)
        let past = UInt64(until) + 61

        // O relogio do aparelho bem alem do prazo, mas a hora da rede (a menor das duas fontes) ainda nao: pendente. Antes
        // disto, o relogio do aparelho e os dois indexadores vazios bastavam para "nada saiu da conta".
        for (tonapi, toncenter) in [(UInt64(until) - 5, past), (past, UInt64(until) + 60), (past + 500, UInt64(until))] {
            let transport = try Self.emptyIndexers(signed, tonapiTime: tonapi, toncenterTime: toncenter)
            let deadlines = TONSendEngine.Deadlines()
            let id = try await R.engine(transport, deadlines: deadlines).broadcast([signed], chain: .ton)
            #expect(await R.engine(transport, deadlines: deadlines, now: late).status(id, chain: .ton) == .pending)
            #expect(await R.engine(transport, deadlines: deadlines, now: late).lookup(Self.unsure(id, context: nil), chain: .ton) == .noAnswer)
        }
        // Sem a hora da rede de uma das fontes: pendente.
        let blind = try Self.emptyIndexers(signed, tonapiTime: past, toncenterTime: nil)
        let blindDeadlines = TONSendEngine.Deadlines()
        let blindID = try await R.engine(blind, deadlines: blindDeadlines).broadcast([signed], chain: .ton)
        #expect(await R.engine(blind, deadlines: blindDeadlines, now: late).status(blindID, chain: .ton) == .pending)
        #expect(await R.engine(blind, deadlines: blindDeadlines, now: late).lookup(Self.unsure(blindID, context: nil), chain: .ton) == .noAnswer)

        // A hora da rede passou do prazo com folga nas duas fontes e o seqno da carteira ainda e o da mensagem: venceu.
        let transport = try Self.emptyIndexers(signed, tonapiTime: past, toncenterTime: past + 3)
        let deadlines = TONSendEngine.Deadlines()
        let id = try await R.engine(transport, deadlines: deadlines).broadcast([signed], chain: .ton)
        // O relogio do aparelho antes do prazo so poupa a pergunta: pendente.
        #expect(await R.engine(transport, deadlines: deadlines, now: R.now.addingTimeInterval(30)).status(id, chain: .ton) == .pending)
        #expect(await R.engine(transport, deadlines: deadlines, now: late).status(id, chain: .ton)
            == .failed(reason: TONEngineText.failure("expired")))
        #expect(await R.engine(transport, deadlines: deadlines, now: late).lookup(Self.unsure(id, context: nil), chain: .ton)
            == .failed(reason: TONEngineText.failure("expired")))
        // Sem o registro da memoria e sem `context` (o app reabriu, registro antigo): nunca vence.
        #expect(await R.engine(transport, now: late).status(id, chain: .ton) == .pending)
        #expect(await R.engine(transport, now: late).lookup(Self.unsure(id, context: nil), chain: .ton) == .notFound)
    }

    @Test("A2: indexadores vazios, hora da rede alem do prazo e seqno da carteira ja adiante: nunca venceu, o numero foi usado")
    func statusSeqnoUsed() async throws {
        let until = UInt32(R.now.timeIntervalSince1970) + 120
        // A mensagem usou o seqno anterior ao que a carteira tem agora nas duas fontes: ela (ou outro envio) entrou.
        let signed = try Self.walletMessage(seqno: Self.recordedSeqno - 1, validUntil: until)
        let late = R.now.addingTimeInterval(3_600)
        let transport = try Self.emptyIndexers(signed, tonapiTime: UInt64(until) + 600, toncenterTime: UInt64(until) + 600)
        let deadlines = TONSendEngine.Deadlines()
        let id = try await R.engine(transport, deadlines: deadlines).broadcast([signed], chain: .ton)
        #expect(await R.engine(transport, deadlines: deadlines, now: late).status(id, chain: .ton) == .pending)
        #expect(await R.engine(transport, deadlines: deadlines, now: late).lookup(Self.unsure(id, context: nil), chain: .ton)
            == .seenUnclear(note: TONEngineText.seqnoUsed))
        #expect(try await R.reader(transport).status(of: id, sent: TONSentMessage(wallet: R.wallet.address, seqno: Self.recordedSeqno - 1, validUntil: until), now: late)
            == .failed(reason: "seqnoUsed"))
        // Depois de reabrir o app, pelo `context` do registro: a mesma resposta.
        let context = "ton|\(Self.recordedSeqno - 1)|\(until)"
        #expect(await R.engine(transport, now: late).lookup(Self.unsure(id, context: context), chain: .ton) == .seenUnclear(note: TONEngineText.seqnoUsed))
        // E com o seqno parado, pelo `context`: venceu; com o seqno da mensagem a frente do da carteira, nada se conclui.
        #expect(await R.engine(transport, now: late).lookup(Self.unsure(id, context: "ton|\(Self.recordedSeqno)|\(until)"), chain: .ton)
            == .failed(reason: TONEngineText.failure("expired")))
        #expect(await R.engine(transport, now: late).lookup(Self.unsure(id, context: "ton|\(Self.recordedSeqno + 1)|\(until)"), chain: .ton) == .noAnswer)
        // As duas fontes discordando do seqno: sem resposta.
        let split = try R.Transport { host, path, method, _ in
            if path.hasSuffix("/transaction") { throw HTTPClient.Failure.status(404) }
            if path.hasSuffix("/blockchain/masterchain-head") { return Data(#"{"gen_utime":\#(UInt64(until) + 600)}"#.utf8) }
            if path.hasSuffix("/masterchainInfo") { return Data(#"{"last":{"gen_utime":"\#(UInt64(until) + 600)"}}"#.utf8) }
            if path.hasSuffix("/methods/seqno") { return Data(#"{"success":true,"exit_code":0,"stack":[{"type":"num","num":"0xf967"}]}"#.utf8) }
            return path.hasSuffix("/transactionsByMessage") ? try R.data("toncenter-transactionsByMessage-vazio") : nil
        }
        #expect(await R.engine(split, now: late).lookup(Self.unsure(id, context: "ton|\(Self.recordedSeqno)|\(until)"), chain: .ton) == .noAnswer)
    }

    @Test("A2: o plano grava o seqno e o valid_until no registro dos envios sem resposta")
    func unsureContext() async throws {
        let engine = R.engine(try R.Transport())
        let plan = try await engine.plan(R.request(asset: R.ton, amount: 1_000_000))
        let transfer = try #require(plan.transactions.first as? TONTransfer)
        let context = try #require(engine.unsureContext(for: plan))
        #expect(context == "ton|\(transfer.seqno)|\(transfer.validUntil)")
        let parsed = TONSendEngine.sentMessage(Self.unsure("00", context: context))
        #expect(parsed == TONSentMessage(wallet: R.wallet.address, seqno: transfer.seqno, validUntil: transfer.validUntil))
        #expect(TONSendEngine.sentMessage(Self.unsure("00", context: nil)) == nil)
        #expect(TONSendEngine.sentMessage(Self.unsure("00", context: "nonce:abc")) == nil)
    }

    @Test("Falha de leitura no acompanhamento: pendente")
    func statusReadFailure() async throws {
        let transport = try R.Transport { _, _, _, _ in throw HTTPClient.Failure.offline }
        #expect(await R.engine(transport).status("732af3f9e362d8b32896464d6589f770a458a52a56eb45454a5f7cff92da407f", chain: .ton) == .pending)
    }

    // MARK: Atividade

    /// Os 0,0001 TON de enderecos desconhecidos que a tonapi nao marcou como golpe
    /// (Fixtures/ton/LEIA-ME.txt). Os que ela marcou o leitor ja tira.
    static let dustEvents: Set<String> = ["e62194f72e", "e29cde4782", "b2e26dd615", "cfc8b2289d", "9796520396"]

    @Test("Historico envenenado gravado: o po de 0,0001 TON de sosias sai marcado; USDT e envios, nao")
    func poisonedHistoryIsScreened() async throws {
        let source = TONActivitySource(reader: R.reader(try R.Transport()))
        let account = DerivedAccount(chainID: "ton", path: R.ownerPath, address: R.poisoned.friendly(bounceable: false), publicKey: R.ownerKey, accountXPub: nil)
        let entries = try await source.history(chain: .ton, account: account, usage: nil)
        let suspicious = entries.filter(\.suspicious)
        #expect(Set(suspicious.map { String($0.hash.prefix(10)) }) == Self.dustEvents)
        #expect(suspicious.allSatisfy { $0.direction == .received && $0.asset == R.ton && $0.amount == BigUInt(100_000) })
        let usdt = entries.filter { $0.asset == R.usdt }
        #expect(usdt.count == 15)
        #expect(usdt.allSatisfy { !$0.suspicious })
        #expect(usdt.filter { $0.direction == .sent }.count == 4)
    }

    static func received(_ amount: BigUInt, asset: Asset = R.ton, from sender: TONAddress) -> ActivityItem {
        ActivityItem(
            id: "ton:\(UUID().uuidString)", chainID: "ton", direction: .received, asset: asset, amount: amount,
            counterparty: sender.raw, date: Date(timeIntervalSince1970: 1_790_000_000), status: .confirmed, fee: nil,
            hash: String(repeating: "0", count: 64), explorerURL: nil
        )
    }

    /// Gera um sosia da grafia amigavel como o golpista gera: os mesmos primeiros bytes do
    /// hash (o comeco do texto) e um meio variado ate o CRC dar o mesmo fim.
    static func friendlyLookalike(of target: TONAddress) throws -> TONAddress {
        let wanted = String(target.friendly(bounceable: false).suffix(3))
        for counter in 0..<UInt32.max {
            var hash = target.hash
            hash[10] ^= 0xFF
            hash[20] = UInt8(truncatingIfNeeded: counter)
            hash[21] = UInt8(truncatingIfNeeded: counter >> 8)
            hash[22] = UInt8(truncatingIfNeeded: counter >> 16)
            let candidate = TONAddress(workchain: 0, hash: hash)
            if candidate.friendly(bounceable: false).hasSuffix(wanted) { return candidate }
        }
        throw TONRecorded.Missing(name: "sosia")
    }

    /// Itens montados no teste para as regras que o historico gravado nao exercita.
    @Test("Regras: sosia na grafia amigavel e na raw, po no limite, conhecido e token fora da lista")
    func screeningRules() throws {
        let real = R.activeDestination
        let friendly = try Self.friendlyLookalike(of: real)
        #expect(friendly.raw != real.raw)
        var rawHash = real.hash
        rawHash[16] ^= 0xFF
        let rawLookalike = TONAddress(workchain: 0, hash: rawHash)
        let stranger = R.uninitializedDestination
        let fakeJetton = Asset(chainID: "ton", kind: .token(contract: "EQAvlWFDxGF2lXm67y4yzC17wYKD9A0guwPkMs1gOsM__NOT"), symbol: "USDT",
                               name: "Tether", decimals: 6, coingeckoID: nil, isStablecoin: true)
        let sent = ActivityItem(
            id: "ton:envio", chainID: "ton", direction: .sent, asset: R.usdt, amount: 5_000_000, counterparty: real.raw,
            date: Date(timeIntervalSince1970: 1_790_000_000), status: .confirmed, fee: 5_000_000, hash: "envio", explorerURL: nil
        )
        let items = [
            sent,
            Self.received(20_000_000, from: friendly),
            Self.received(20_000_000, from: rawLookalike),
            Self.received(100_000, from: stranger),
            Self.received(100_000, from: real),
            Self.received(100_001, from: stranger),
            Self.received(5_000_000, asset: fakeJetton, from: stranger),
        ]
        let entries = TONActivityScreen.entries(items, owner: R.poisoned)
        #expect(entries.map(\.suspicious) == [false, true, true, true, false, false, true])
    }
}
