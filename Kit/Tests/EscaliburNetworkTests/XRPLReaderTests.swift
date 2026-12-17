import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// Leitor do XRP Ledger contra respostas gravadas (Fixtures/leitores/xrpl), sem rede.
/// Gravadas em 25/09/2026 no xrplcluster.com (rippled) e em s1/s2.ripple.com (Clio).
@Suite("Leitor XRP Ledger com respostas gravadas")
struct XRPLReaderTests {
    static let owner = "rEb8TK3gBgk5auZkwc6sHnwrGVJH8DuaLh"
    static let exchange = "rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh"
    static let unfunded = "rrrrrrrrrrrrrrrrrrrrrhoLvTp"
    static let ledger: UInt32 = {
        let json = try! ReaderFixtures.json("xrpl", "ledger-validated")
        return try! json.field("result", "$").field("ledger_index", "$").uint32("$")
    }()

    /// Responde por metodo e por conta; `perHost` troca a resposta de um host; `down` nao responde nada.
    ///
    /// O `close_time` de toda ponta anda junto com o relogio desde a criacao do transporte: a ponta montada "agora" continua
    /// de agora na hora do pedido, e a velha continua velha. Com a suite inteira rodando, o pedido chegava mais de um minuto
    /// depois da montagem, e a ponta "em dia" ja nao provava nada.
    static func transport(accounts: [String: String] = [:], perHost: [String: [String: Data]] = [:], down: Set<String> = []) throws -> FixtureTransport {
        let created = Date()
        let inner = try plainTransport(accounts: accounts, perHost: perHost, down: down)
        return FixtureTransport([{ request, body in
            guard let data = try inner.answer(request, body) else { return nil }
            guard FixtureTransport.method(body) == "ledger" else { return data }
            return try Self.aged(data, by: Date().timeIntervalSince(created))
        }])
    }

    /// A resposta `ledger` com o `close_time` andado `seconds` para a frente (a que nao tem o campo, como veio).
    static func aged(_ data: Data, by seconds: TimeInterval) throws -> Data {
        guard case .object(var root) = try StrictJSON.parse(data), case .object(var result)? = root["result"],
              case .object(var header)? = result["ledger"], let closed = try header["close_time"]?.uint64("close_time") else { return data }
        header["close_time"] = .int(Int(closed) + Int(seconds.rounded()))
        result["ledger"] = .object(header)
        root["result"] = .object(result)
        return StrictJSON.object(root).serialized
    }

    static func plainTransport(accounts: [String: String] = [:], perHost: [String: [String: Data]] = [:], down: Set<String> = []) throws -> FixtureTransport {
        let common: [String: Data] = [
            "server_info": try ReaderFixtures.data("xrpl", "server_info"),
            "fee": try ReaderFixtures.data("xrpl", "fee"),
            // A ponta gravada, fechada agora: com duas pontas so, o par so vale com as duas em dia pelo `close_time`.
            "ledger": try Self.head(closed: Date()),
            "deposit_authorized": try ReaderFixtures.data("xrpl", "deposit_authorized"),
            "tx": try ReaderFixtures.data("xrpl", "tx-validado"),
            "account_tx": try ReaderFixtures.data("xrpl", "account_tx-exchange"),
        ]
        var loaded: [String: Data] = [:]
        for (account, fixture) in accounts { loaded[account] = try ReaderFixtures.data("xrpl", fixture) }
        let byAccount = loaded
        return FixtureTransport([{ request, body in
            guard let method = FixtureTransport.method(body) else { return nil }
            if let host = request.url.host, down.contains(host) { throw HTTPClient.Failure.timeout }
            if let host = request.url.host, let special = perHost[host]?[method] { return special }
            if method == "account_info" {
                let params = FixtureTransport.params(body).first
                guard let account = try? params?.field("account", "p").string("p") else { return nil }
                return byAccount[account]
            }
            return common[method]
        }])
    }

    static func reader(_ transport: FixtureTransport) -> XRPLReader {
        XRPLReader(transport: transport, providers: testProviders("rippled", "clio"))
    }

    @Test("server_info e fee gravados: ledger validado, reservas em drops, taxa do ledger aberto")
    func ledgerState() async throws {
        let state = try await Self.reader(try Self.transport()).ledgerState()
        #expect(state.reserveBase == BigUInt(1_000_000))
        #expect(state.reserveIncrement == BigUInt(200_000))
        #expect(state.openLedgerFee == BigUInt(10))
        #expect(state.validatedLedgerIndex > 107_000_000)
    }

    @Test("server_info de outra rede e recusado; reserva absurda tambem")
    func ledgerSanity() throws {
        let info = try ReaderFixtures.json("xrpl", "server_info").field("result", "$")
        let fee = try ReaderFixtures.json("xrpl", "fee").field("result", "$")
        func mutate(_ change: (inout [String: StrictJSON]) -> Void) throws -> StrictJSON {
            var root = try info.object("r")
            var inner = try root["info"]!.object("i")
            change(&inner)
            root["info"] = .object(inner)
            return .object(root)
        }
        let testnet = try mutate { $0["network_id"] = .int(1) }
        #expect(throws: ReaderError.wrongNetwork) { _ = try XRPLReader.parseLedgerState(serverInfo: testnet, fee: fee) }
        let hugeReserve = try mutate {
            var validated = try! $0["validated_ledger"]!.object("v")
            validated["reserve_base_xrp"] = .number("1000")
            $0["validated_ledger"] = .object(validated)
        }
        #expect(throws: ReaderError.implausibleValue(field: "server_info.info.validated_ledger.reserve_base_xrp")) {
            _ = try XRPLReader.parseLedgerState(serverInfo: hugeReserve, fee: fee)
        }
        let syncing = try mutate { $0["server_state"] = .string("syncing") }
        #expect(throws: ReaderError.self) { _ = try XRPLReader.parseLedgerState(serverInfo: syncing, fee: fee) }
    }

    @Test("Conta do dono em dois servidores (rippled e Clio), no mesmo ledger, ate o plano")
    func accountState() async throws {
        let transport = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled", Self.exchange: "account_info-destino-tag"])
        let reader = Self.reader(transport)
        let account = try await reader.accountState(address: Self.owner)
        #expect(account.sequenceReadings == [568_912, 568_912])
        #expect(account.balance == BigUInt(99_999_000))
        #expect(account.ownerCount == 0)
        #expect(account.flags == 131_072)
        // As duas leituras de account_info pediram o mesmo ledger, por numero.
        let ledgers = transport.requests.compactMap { request -> String? in
            let body = request.body.flatMap { try? StrictJSON.parse($0) }
            guard FixtureTransport.method(body) == "account_info" else { return nil }
            return (try? FixtureTransport.params(body).first?.field("ledger_index", "p")).map { StrictJSON.serialize($0) }
        }
        #expect(ledgers == [String(Self.ledger), String(Self.ledger)])
        #expect(transport.requests.allSatisfy { $0.method == .post && !$0.url.absoluteString.contains(Self.owner) })

        let ledger = try await reader.ledgerState()
        let destination = try await reader.destinationState(address: Self.exchange, source: Self.owner)
        let signer = try XRPLSigner(path: DerivationPath("m/44'/144'/0'/0/0")!, publicKey: XRPLReaderLiveTests.ownerKey)
        let plan = try XRPLPlanner.planSend(
            XRPLSendIntent(destination: Self.exchange, destinationTag: 7, drops: 1_000, acknowledgesDisallowXRP: true),
            signer: signer, account: account, ledger: ledger, destination: destination, walletID: UUID()
        )
        #expect(plan.transactions.count == 1)
    }

    @Test("Sequence diferente nos dois servidores vai ao plano, que recusa")
    func sequenceMismatch() async throws {
        var data = try ReaderFixtures.json("xrpl", "account_info-dono-rippled")
        guard case .object(var root) = data, case .object(var result)? = root["result"], case .object(var fields)? = result["account_data"] else { return }
        fields["Sequence"] = .int(568_913)
        result["account_data"] = .object(fields)
        root["result"] = .object(result)
        data = .object(root)
        let transport = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"], perHost: ["clio.test": ["account_info": data.serialized]])
        let account = try await Self.reader(transport).accountState(address: Self.owner)
        #expect(Set(account.sequenceReadings) == [568_912, 568_913])
        let signer = try XRPLSigner(path: DerivationPath("m/44'/144'/0'/0/0")!, publicKey: XRPLReaderLiveTests.ownerKey)
        let ledger = try await Self.reader(transport).ledgerState()
        let destination = XRPLDestinationState(address: Self.exchange, readings: [.found(flags: 0), .found(flags: 0)])
        #expect(throws: XRPLPlanError.sequenceMismatch(account.sequenceReadings)) {
            _ = try XRPLPlanner.planSend(XRPLSendIntent(destination: Self.exchange, destinationTag: 1, drops: 1), signer: signer, account: account, ledger: ledger, destination: destination, walletID: UUID())
        }
    }

    @Test("Resposta de outra conta e recusada")
    func accountMismatch() async throws {
        let transport = try Self.transport(accounts: [Self.owner: "account_info-destino-tag"])
        await #expect(throws: ReaderError.self) { _ = try await Self.reader(transport).accountState(address: Self.owner) }
    }

    @Test("Destino inexistente: `actNotFound` do rippled (com ledger) e do Clio (sem ledger)")
    func unfundedDestination() async throws {
        let clio = try ReaderFixtures.data("xrpl", "account_info-inexistente-clio")
        let transport = try Self.transport(accounts: [Self.unfunded: "account_info-inexistente-rippled"], perHost: ["clio.test": ["account_info": clio]])
        let destination = try await Self.reader(transport).destinationState(address: Self.unfunded, source: Self.owner)
        #expect(destination.readings == [.notFound, .notFound])
        #expect(destination.depositPreauthorized == false)
    }

    @Test("Destino com DepositAuth: deposit_authorized perguntado a dois servidores")
    func depositAuth() async throws {
        var data = try ReaderFixtures.json("xrpl", "account_info-destino-tag")
        guard case .object(var root) = data, case .object(var result)? = root["result"], case .object(var account)? = result["account_data"] else { return }
        account["Flags"] = .int(XRPLAccountFlags.depositAuth)
        result["account_data"] = .object(account)
        root["result"] = .object(result)
        data = .object(root)
        let transport = try Self.transport(perHost: ["rippled.test": ["account_info": data.serialized], "clio.test": ["account_info": data.serialized]])
        let destination = try await Self.reader(transport).destinationState(address: Self.exchange, source: Self.owner)
        #expect(destination.depositPreauthorized)
        let asked = transport.requests.filter { FixtureTransport.method($0.body.flatMap { try? StrictJSON.parse($0) }) == "deposit_authorized" }
        #expect(asked.count == 2)
    }

    @Test("submit: aceito, recusado pelo motor, hash trocado")
    func submit() throws {
        let id = String(repeating: "AB", count: 32)
        func result(_ engine: String, hash: String = id) -> StrictJSON {
            .object(["engine_result": .string(engine), "tx_json": .object(["hash": .string(hash)])])
        }
        #expect(try XRPLReader.parseSubmit(result("tesSUCCESS"), expectedID: id) == "tesSUCCESS")
        #expect(try XRPLReader.parseSubmit(result("terQUEUED"), expectedID: id) == "terQUEUED")
        #expect(throws: ReaderError.broadcastRejected(.nonceTooLow, code: "tefPAST_SEQ")) { _ = try XRPLReader.parseSubmit(result("tefPAST_SEQ"), expectedID: id) }
        #expect(throws: ReaderError.broadcastRejected(.expired, code: "tefMAX_LEDGER")) { _ = try XRPLReader.parseSubmit(result("tefMAX_LEDGER"), expectedID: id) }
        #expect(throws: ReaderError.broadcastRejected(.underpriced, code: "telINSUF_FEE_P")) { _ = try XRPLReader.parseSubmit(result("telINSUF_FEE_P"), expectedID: id) }
        #expect(throws: ReaderError.broadcastMismatch) { _ = try XRPLReader.parseSubmit(result("tesSUCCESS", hash: String(repeating: "CD", count: 32)), expectedID: id) }
        let recorded = try ReaderFixtures.json("xrpl", "submit-invalido").field("result", "$")
        #expect(throws: ReaderError.providerError(code: "invalidTransaction")) { _ = try XRPLReader.checked(recorded, "submit") }
    }

    @Test("Transmissao confere o id local antes de mandar")
    func broadcastIntegrity() async throws {
        let blob: [UInt8] = [0x12, 0x00, 0x00]
        let id = Hex.encode(Hash.sha512Half([0x54, 0x58, 0x4E, 0x00] + blob)).uppercased()
        let accepted = Data("{\"result\":{\"engine_result\":\"tesSUCCESS\",\"tx_json\":{\"hash\":\"\(id)\"},\"status\":\"success\"}}".utf8)
        let transport = FixtureTransport([{ _, body in FixtureTransport.method(body) == "submit" ? accepted : nil }])
        let reader = Self.reader(transport)
        let signed = SignedTransaction(chainID: "xrpl", raw: blob, encoded: Hex.encode(blob).uppercased(), id: id)
        let receipt = try await reader.broadcast(signed)
        #expect(receipt.provisionalResult == "tesSUCCESS")
        #expect(receipt.acceptedBy == ["rippled"])
        let wrong = SignedTransaction(chainID: "xrpl", raw: blob, encoded: Hex.encode(blob), id: String(repeating: "00", count: 32))
        await #expect(throws: ReaderError.broadcastMismatch) { _ = try await reader.broadcast(wrong) }
    }

    @Test("tx gravado: validado nos dois servidores; nao achado; vencido")
    func txStatus() async throws {
        let confirmed = try await Self.reader(try Self.transport()).status(of: "AA422A0AF62C58042BE3A243954CC1BD2560E2345F475E577F8E21F4D455BEA5")
        #expect(confirmed == .confirmed(block: 106_836_736, confirmations: nil))
        let missing = try ReaderFixtures.json("xrpl", "tx-nao-achado").field("result", "$")
        #expect(try XRPLReader.parseTxStatus(missing) == .notFound)
        guard case .object(var fields) = missing else { return }
        fields["searched_all"] = .bool(true)
        #expect(try XRPLReader.parseTxStatus(.object(fields)) == .failed(reason: "expired"))
        let notFound = try Self.transport(perHost: ["clio.test": ["tx": try ReaderFixtures.data("xrpl", "tx-nao-achado")]])
        #expect(try await Self.reader(notFound).status(of: "AA422A0AF62C58042BE3A243954CC1BD2560E2345F475E577F8E21F4D455BEA5") == .pending)
    }

    @Test("account_tx gravado: 1 drop de golpe escondido, 1 XRP recebido aparece")
    func history() throws {
        let result = try ReaderFixtures.json("xrpl", "account_tx-exchange").field("result", "$")
        let page = try XRPLReader.parseHistory(result, owner: Self.exchange)
        #expect(page.items.count == 1)
        let item = try #require(page.items.first)
        #expect(item.direction == .received)
        #expect(item.amount == BigUInt(1_000_000))
        #expect(item.counterparty == "r4mRnUYGbq3mYVrT1XFU1ohEZt6s82S1fx")
        #expect(item.fee == nil)
        #expect(item.isPartialPayment == false)
        #expect(page.suspicious.dust == 8)
        #expect(item.explorerURL?.host == "xrpscan.com")
    }

    /// Pagamento parcial montado a partir de um item gravado: `DeliverMax` de 1.000 XRP e
    /// `delivered_amount` de 5 XRP, com tfPartialPayment. A tela mostra 5 e marca.
    @Test("Pagamento parcial: valor sempre pelo delivered_amount, e marcado")
    func partialPayment() throws {
        let result = try ReaderFixtures.json("xrpl", "account_tx-exchange").field("result", "$")
        var root = try result.object("r")
        var entries = try root["transactions"]!.array("t")
        var entry = try entries[5].object("e")
        var tx = try entry["tx_json"]!.object("tx")
        var meta = try entry["meta"]!.object("m")
        tx["DeliverMax"] = .string("1000000000")
        tx["Flags"] = .int(XRPLTransactionFlags.partialPayment)
        meta["delivered_amount"] = .string("5000000")
        entry["tx_json"] = .object(tx)
        entry["meta"] = .object(meta)
        entries = [.object(entry)]
        root["transactions"] = .array(entries)
        let page = try XRPLReader.parseHistory(.object(root), owner: Self.exchange)
        let item = try #require(page.items.first)
        #expect(item.amount == BigUInt(5_000_000))
        #expect(item.isPartialPayment)
    }

    @Test("Outra chave no controle da conta que ainda nao existe: `actNotFound` do rippled e do Clio no mesmo ledger e limpa")
    func unfundedControl() async throws {
        let clio = try ReaderFixtures.data("xrpl", "account_info-inexistente-clio")
        let transport = try Self.transport(accounts: [Self.unfunded: "account_info-inexistente-rippled"], perHost: ["clio.test": ["account_info": clio]])
        #expect(try await Self.reader(transport).foreignControl(address: Self.unfunded) == false)
    }

    /// 29/11/2026: o Clio da Ripple (s1 e s2, o mesmo dono) ficou horas atras do xrplcluster, e a conferencia de outra chave no
    /// controle do XRP Ledger nao decidia para conta nenhuma, existente ou nao: a fria aberta como sessao esperava no Receber.
    /// Com dois donos so, o atrasado nao tem quem o substitua: a leitura nao fixa um ledger de horas atras (rodada 1 da
    /// auditoria 8), e fica sem veredito.
    @Test("Um dono horas atras do outro: sem veredito, e nao limpa num ledger velho")
    func laggingOperator() async throws {
        guard case .object(var root) = try ReaderFixtures.json("xrpl", "ledger-validated"), case .object(var result)? = root["result"] else {
            Issue.record("fixture")
            return
        }
        result["ledger_index"] = .int(Int(Self.ledger) - 4_000)
        root["result"] = .object(result)
        let clio = try ReaderFixtures.data("xrpl", "account_info-inexistente-clio")
        let transport = try Self.transport(accounts: [Self.unfunded: "account_info-inexistente-rippled"],
                                           perHost: ["clio.test": ["account_info": clio, "ledger": StrictJSON.object(root).serialized]])
        await #expect(throws: ReaderError.providersDisagree(field: "ledger")) {
            _ = try await Self.reader(transport).foreignControl(address: Self.unfunded)
        }
    }

    // MARK: Tres donos (29/11/2026)

    static func three() -> [ProviderPool.Provider] { testProviders("rippled", "clio", "ankr") }

    /// O `ledger` gravado, com a ponta `offset` ledgers atras (negativo: a frente), fechada em `closed` (sem ele, a hora
    /// gravada, de 26/09/2026) e, se pedido, o aviso 2002 do Clio ao lado do `result`.
    static func head(behind offset: Int = 0, outdated: Bool = false, closed: Date? = nil) throws -> Data {
        guard case .object(var root) = try ReaderFixtures.json("xrpl", "ledger-validated"), case .object(var result)? = root["result"],
              case .object(var header)? = result["ledger"] else {
            throw ReaderFixtures.FixtureMissing(name: "xrpl/ledger-validated")
        }
        result["ledger_index"] = .int(Int(Self.ledger) - offset)
        if let closed {
            header["close_time"] = .int(Int(closed.timeIntervalSince1970 - XRPLPlanner.rippleEpoch))
            result["ledger"] = .object(header)
        }
        root["result"] = .object(result)
        if outdated {
            root["warnings"] = .array([.object(["id": .int(2002), "message": .string("This server may be out of date")])])
        }
        return StrictJSON.object(root).serialized
    }

    /// Os hosts que receberam `method`, na ordem.
    static func asked(_ transport: FixtureTransport, _ method: String) -> [String] {
        transport.requests.compactMap { request in
            FixtureTransport.method(request.body.flatMap { try? StrictJSON.parse($0) }) == method ? request.url.host : nil
        }
    }

    @Test("Par de donos: o mais perto, ate 20 ledgers, nunca uma ponta so; o aviso de atrasado fica fora")
    func pairRule() throws {
        func pair(_ heads: [UInt32?]) throws -> [Int] {
            let found = try XRPLReader.pair(heads)
            return [found.first, found.second, Int(found.ledger)]
        }
        #expect(try pair([100, 100, 100]) == [0, 1, 100])
        // Duas pontas so, sem relogio que prove o par: nenhuma leitura (revisoes de 30/11/2026, X1).
        #expect(throws: ReaderError.providersDisagree(field: "ledger")) { try XRPLReader.pair([100, nil, 101]) }
        // O par mais perto ganha; no empate, o mais novo.
        #expect(try pair([100, 110, 112]) == [1, 2, 110])
        #expect(try pair([100, 110, 120]) == [1, 2, 110])
        // O mais perto longe da ponta mais nova (100 e 110 contra 125): vale o seguinte (reataque de 30/11/2026, B1).
        #expect(try pair([100, 110, 125]) == [1, 2, 110])
        // Uma ponta muito a frente, sozinha, sem relogio que prove o par: nenhuma leitura.
        #expect(throws: ReaderError.providersDisagree(field: "ledger")) { try XRPLReader.pair([100, 96_000, 100]) }
        #expect(throws: ReaderError.providersDisagree(field: "ledger")) { try XRPLReader.pair([100, 200, 300]) }
        #expect(throws: ReaderError.notEnoughProviders(needed: 2, got: 1)) { try XRPLReader.pair([100, nil, nil]) }
        let warned = try StrictJSON.parse(try Self.head(outdated: true))
        #expect(XRPLReader.warnsOutdated(warned))
        // O 2001 ("This is a clio server") vem em toda resposta do Clio e nao e atraso.
        let clio = StrictJSON.object(["warnings": .array([.object(["id": .int(2001), "message": .string("This is a clio server.")])])])
        #expect(!XRPLReader.warnsOutdated(clio))
        // O `close_time` da ponta, em segundos desde 01/01/2000; sem ele, nil.
        let recorded = try StrictJSON.parse(try ReaderFixtures.data("xrpl", "ledger-validated")).field("result", "$")
        #expect(XRPLReader.closeTime(recorded) == Date(timeIntervalSince1970: XRPLPlanner.rippleEpoch + 843_721_201))
        #expect(XRPLReader.closeTime(.object([:])) == nil)
    }

    /// Reataque de 30/11/2026, B1. Os dois lados da regra: o mentiroso baixo (copia a ponta de um honesto atrasado sem o aviso
    /// 2002) nao fixa o ledger velho, e o mentiroso alto sozinho nao derruba os dois honestos em dia. Pelas pontas, os dois
    /// casos tem a mesma forma (uma ponta alta sozinha e duas juntas mais abaixo); o que os separa e quando o par fechou.
    @Test("Par contra a ponta mais nova: o mentiroso baixo com um atrasado nao fixa ledger velho, o alto sozinho nao derruba o par")
    func pairAgainstNewest() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let h: UInt32 = 100_000_000
        func head(_ ledger: UInt32, _ age: TimeInterval?) -> XRPLReader.Head {
            XRPLReader.Head(ledger: ledger, closed: age.map { now.addingTimeInterval(-$0) })
        }
        func pair(_ heads: [XRPLReader.Head?]) throws -> [Int] {
            let found = try XRPLReader.pair(heads, now: now)
            return [found.first, found.second, Int(found.ledger)]
        }
        // Tres em dia.
        #expect(try pair([head(h, 4), head(h - 1, 8), head(h, 4)]) == [0, 2, Int(h)])
        // Um honesto atrasado (a Ripple horas atras): os outros dois fecham o par, com ou sem relogio.
        #expect(try pair([head(h, 4), head(h - 2_400, 9_000), head(h, 4)]) == [0, 2, Int(h)])
        #expect(try pair([head(h, nil), head(h - 2_400, nil), head(h, nil)]) == [0, 2, Int(h)])
        // Mentiroso baixo: copia a ponta do honesto atrasado, e ate diz que ela fechou agora. O atrasado da o proprio
        // `close_time`, de 2,5 h atras: nenhuma leitura, em toda ordem.
        let low = [head(h, 4), head(h - 2_400, 9_000), head(h - 2_400, 0)]
        for order in [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]] {
            #expect(throws: ReaderError.providersDisagree(field: "ledger")) { try XRPLReader.pair(order.map { low[$0] }, now: now) }
        }
        // O mesmo com um atrasado de 30 ledgers (2 min): o relogio tambem pega.
        #expect(throws: ReaderError.providersDisagree(field: "ledger")) {
            try XRPLReader.pair([head(h, 4), head(h - 30, 120), head(h - 30, 0)], now: now)
        }
        // Mentiroso alto sozinho, perto ou longe, mesmo dizendo que fechou agora: o par honesto em dia fica.
        for ahead: UInt32 in [21, 2_400, 96_000] {
            #expect(try pair([head(h, 4), head(h + ahead, 0), head(h, 6)]) == [0, 2, Int(h)])
        }
        // Dentro de 20 da ponta honesta, ele entra no par, e puxa no maximo 20 para tras, como antes.
        #expect(try pair([head(h, 4), head(h - 20, 0), nil]) == [0, 1, Int(h - 20)])
        // Relogio do aparelho errado (o par parece de 2 h atras ou de daqui a 2 h): o mentiroso alto passa a negar a leitura,
        // e nada velho e aceito; o erro diz para conferir a data e a hora (lote 2, F2). Sem ponta alta, o relogio nao conta.
        #expect(throws: ReaderError.staleLedgerOrClock) { try XRPLReader.pair([head(h, 7_200), head(h + 96_000, 0), head(h, 7_200)], now: now) }
        #expect(throws: ReaderError.staleLedgerOrClock) { try XRPLReader.pair([head(h, -7_200), head(h + 96_000, 0), head(h, -7_200)], now: now) }
        #expect(try pair([head(h, 7_200), head(h - 2_400, 7_200), head(h, 7_200)]) == [0, 2, Int(h)])
        // So dois respondem: o par deles, perto um do outro; longe, nenhuma leitura.
        #expect(try pair([head(h, 4), nil, head(h - 3, 8)]) == [0, 2, Int(h - 3)])
        // Duas pontas so (o terceiro fora do ar, no banco ou com o 2002): o par vale so com as duas em dia pelo relogio, a ate
        // 60 s, para tras ou para a frente (revisoes de 30/11/2026, X1).
        #expect(try pair([head(h, 60), head(h, 4)]) == [0, 1, Int(h)])
        #expect(try pair([head(h, -60), head(h, 4)]) == [0, 1, Int(h)])
        #expect(throws: ReaderError.providersDisagree(field: "ledger")) { try XRPLReader.pair([head(h, 61), head(h, 4)], now: now) }
        #expect(throws: ReaderError.providersDisagree(field: "ledger")) { try XRPLReader.pair([head(h, -61), head(h, 4)], now: now) }
        // As duas longe do relogio: a rede atrasada ou a hora do aparelho errada, e o erro diz isso (lote 2, F2). So uma longe e
        // provedor discordando, sem palpite de relogio.
        #expect(throws: ReaderError.staleLedgerOrClock) { try XRPLReader.pair([head(h, 600), head(h, 600)], now: now) }
        #expect(throws: ReaderError.staleLedgerOrClock) { try XRPLReader.pair([head(h, 61), head(h, -61)], now: now) }
        #expect(throws: ReaderError.providersDisagree(field: "ledger")) { try XRPLReader.pair([head(h, 600), head(h, nil)], now: now) }
        // O mentiroso que copia o honesto atrasado, com o terceiro fora: o atrasado nao prova estar em dia, em toda ordem.
        for heads in [[head(h - 2_400, 9_000), head(h - 2_400, 0), nil], [nil, head(h - 2_400, 0), head(h - 2_400, 9_000)]] {
            #expect(throws: ReaderError.providersDisagree(field: "ledger")) { try XRPLReader.pair(heads, now: now) }
        }
        // Dois donos atrasados juntos ha mais de um minuto, com o terceiro em dia: nenhuma leitura, e o erro diz que a rede parece
        // atrasada.
        #expect(throws: ReaderError.staleLedgerOrClock) {
            try XRPLReader.pair([head(h, 4), head(h - 30, 120), head(h - 30, 125)], now: now)
        }
        #expect(throws: ReaderError.providersDisagree(field: "ledger")) { try XRPLReader.pair([head(h, 4), head(h - 2_400, 9_000)], now: now) }
        // Ponta sem `close_time` nao prova que esta em dia.
        #expect(throws: ReaderError.providersDisagree(field: "ledger")) { try XRPLReader.pair([head(h, nil), head(h + 96_000, 0), head(h, 4)], now: now) }
    }

    @Test("Leitor: o mentiroso alto sozinho nao derruba o par; o baixo com um atrasado nao fixa ledger velho nem recebe o endereco")
    func liarsAgainstNewest() async throws {
        let now = Date()
        // Mentiroso alto (Ankr) sozinho: a leitura sai no ledger dos dois honestos, e ele nao recebe o endereco.
        let high = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"], perHost: [
            "rippled.test": ["ledger": try Self.head(closed: now)], "clio.test": ["ledger": try Self.head(closed: now)],
            "ankr.test": ["ledger": try Self.head(behind: -96_000, closed: now)],
        ])
        let account = try await XRPLReader(transport: high, providers: Self.three()).accountState(address: Self.owner)
        #expect(account.ledgerIndex == Self.ledger)
        #expect(Set(Self.asked(high, "account_info")) == ["rippled.test", "clio.test"])
        // A Ripple (Clio) 2.400 ledgers atras sem o aviso, e a Ankr copiando a ponta dela: nenhuma leitura, e o endereco nao sai.
        // A hora e tirada de novo aqui: num CI lento a primeira leitura passava de um minuto, as pontas "de agora" ja nasciam
        // velhas para este transporte e o erro virava o do relogio (CI do GitHub, 30/11/2026).
        let later = Date()
        let old = later.addingTimeInterval(-9_000)
        let low = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"], perHost: [
            "rippled.test": ["ledger": try Self.head(closed: later)],
            "clio.test": ["ledger": try Self.head(behind: 2_400, closed: old)],
            "ankr.test": ["ledger": try Self.head(behind: 2_400, closed: later)],
        ])
        await #expect(throws: ReaderError.providersDisagree(field: "ledger")) {
            _ = try await XRPLReader(transport: low, providers: Self.three()).accountState(address: Self.owner)
        }
        #expect(Self.asked(low, "account_info").isEmpty)
    }

    // MARK: Hosts pendurados (revisao 3 de 30/11/2026)

    /// O transporte gravado, com hosts que aceitam o pedido e nao respondem: ficam parados ate o cancelamento. Com
    /// `timeoutWhenAllParked`, o timeout de cada um so chega depois que todos os pendurados estao parados (um evento, e nao uma
    /// janela de relogio: com a maquina carregada, 200 ms entre os dois nao bastavam). `delayed`: hosts que respondem normal
    /// depois desse atraso. Os eventos em ordem: "parado", "cancelado" e "timeout", com o host.
    final class Hanging: ReaderTransport, @unchecked Sendable {
        let inner: FixtureTransport
        let hanging: Set<String>
        let delayed: [String: Duration]
        let allParked: QuoteGate?
        private let lock = NSLock()
        private var log: [String] = []

        init(_ inner: FixtureTransport, hanging: Set<String>, timeoutWhenAllParked: Bool = false, delayed: [String: Duration] = [:]) {
            self.inner = inner
            self.hanging = hanging
            self.delayed = delayed
            self.allParked = timeoutWhenAllParked ? QuoteGate() : nil
        }

        var events: [String] { lock.withLock { log } }

        func send(_ request: ReaderRequest) async throws -> Data {
            let host = request.url.host ?? ""
            if let delay = delayed[host] { try await Task.sleep(for: delay) }
            guard hanging.contains(host) else { return try await inner.send(request) }
            let everyone = lock.withLock {
                log.append("parado \(host)")
                return hanging.allSatisfy { log.contains("parado \($0)") }
            }
            if everyone { allParked?.open() }
            let released: Bool
            if let allParked {
                released = await allParked.wait()
            } else {
                released = (try? await Task.sleep(for: .seconds(3_600))) != nil
            }
            guard released, !Task.isCancelled else {
                lock.withLock { log.append("cancelado \(host)") }
                throw CancellationError()
            }
            lock.withLock { log.append("timeout \(host)") }
            throw HTTPClient.Failure.timeout
        }
    }

    /// Os quatro enderecos de verdade: xrplcluster, s2 e s1 da Ripple (um dono so) e Ankr.
    static func real() -> [ProviderPool.Provider] {
        [
            .init(name: "cluster", baseURL: URL(string: "https://cluster.test")!),
            .init(name: "s2", baseURL: URL(string: "https://s2.test")!, operatorName: "ripple"),
            .init(name: "s1", baseURL: URL(string: "https://s1.test")!, operatorName: "ripple"),
            .init(name: "ankr", baseURL: URL(string: "https://ankr.test")!),
        ]
    }

    /// Um endereco da Ripple aceita e nao responde: o outro corre junto, na mesma onda, e a leitura sai assim que os tres donos
    /// responderam, sem esperar o pendurado (que e cancelado). Sem corte por relogio aqui (prazo de uma hora): voltar so
    /// pode ser obra de todo dono ter respondido. Os dois enderecos da Ripple nunca formam o par.
    // Limite de 10 minutos, o da suite para travamento (17/12/2026): na suite inteira em paralelo, o tempo do teste conta a fila
    // do pool cooperativo (de 40 a 100 s com a maquina carregada, para menos de 1 s de trabalho), e 1 ou 2 minutos falhavam a toa.
    @Test("Um endereco da Ripple pendurado: o outro corre junto e a leitura nao espera o pendurado", .timeLimit(.minutes(10)))
    func hungRippleAddress() async throws {
        for hung in ["s2.test", "s1.test"] {
            let fixtures = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"])
            let transport = Hanging(fixtures, hanging: [hung])
            let reader = XRPLReader(transport: transport, providers: Self.real(), headGrace: .seconds(3_600))
            let account = try await reader.accountState(address: Self.owner)
            #expect(account.ledgerIndex == Self.ledger)
            #expect(transport.events == ["parado \(hung)", "cancelado \(hung)"], "\(transport.events)")
            let readers = Self.asked(fixtures, "account_info")
            #expect(readers.count == 2 && !readers.contains(hung))
            #expect(Set(readers) != ["s1.test", "s2.test"])
        }
    }

    /// A Ripple inteira pendurada (s2 e s1). Com as duas outras pontas em dia pelo `close_time`, a leitura sai dos outros
    /// dois donos depois do corte curto (`headGrace`), sem esperar o timeout; os pendurados contam uma falha cada, e na
    /// terceira saem para o banco e nem sao perguntados. Sem o relogio que prove o par, nao ha corte: a espera e um timeout
    /// so, com s2 e s1 em paralelo (os dois parados antes de qualquer timeout), e duas pontas sem prova recusam.
    // Limite de 10 minutos, o da suite para travamento (17/12/2026): na suite inteira em paralelo, o tempo do teste conta a fila
    // do pool cooperativo (de 40 a 100 s com a maquina carregada, para menos de 1 s de trabalho), e 1 ou 2 minutos falhavam a toa.
    @Test("Ripple pendurada: corte curto com o par em dia, banco na terceira; sem relogio, um timeout so e recusa", .timeLimit(.minutes(10)))
    func hungRipple() async throws {
        let fixtures = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"])
        let transport = Hanging(fixtures, hanging: ["s1.test", "s2.test"])
        let reader = XRPLReader(transport: transport, providers: Self.real(), headGrace: .milliseconds(50))
        for _ in 0..<3 {
            let account = try await reader.accountState(address: Self.owner)
            #expect(account.ledgerIndex == Self.ledger)
        }
        #expect(Set(Self.asked(fixtures, "account_info")) == ["cluster.test", "ankr.test"])
        for provider in Self.real() where provider.operatorName == "ripple" {
            #expect(await reader.pool.benched(provider) != nil, "\(provider.name)")
        }
        let before = transport.events.count
        _ = try await reader.accountState(address: Self.owner)
        #expect(transport.events.count == before)

        let stale = try ReaderFixtures.data("xrpl", "ledger-validated")
        let unproven = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"],
                                          perHost: ["cluster.test": ["ledger": stale], "ankr.test": ["ledger": stale]])
        let slow = Hanging(unproven, hanging: ["s1.test", "s2.test"], timeoutWhenAllParked: true)
        await #expect(throws: ReaderError.staleLedgerOrClock) {
            _ = try await XRPLReader(transport: slow, providers: Self.real(), headGrace: .milliseconds(50)).accountState(address: Self.owner)
        }
        let events = slow.events
        let firstTimeout = try #require(events.firstIndex { $0.hasPrefix("timeout") }, "\(events)")
        #expect(events.prefix(firstTimeout).filter { $0.hasPrefix("parado") }.count == 2, "\(events)")
        #expect(Self.asked(unproven, "account_info").isEmpty)
    }

    @Test("Host no banco e duas pontas: em dia leem, sem prova recusam; o do banco nem e perguntado")
    func benchedThenTwo() async throws {
        for fresh in [true, false] {
            let stale = try ReaderFixtures.data("xrpl", "ledger-validated")
            let perHost: [String: [String: Data]] = fresh ? [:] : ["rippled.test": ["ledger": stale], "clio.test": ["ledger": stale]]
            let transport = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"], perHost: perHost)
            let reader = XRPLReader(transport: transport, providers: Self.three())
            let ankr = try #require(Self.three().last)
            for _ in 0..<3 { await reader.pool.reportFailure(ankr) }
            if fresh {
                let account = try await reader.accountState(address: Self.owner)
                #expect(account.ledgerIndex == Self.ledger)
            } else {
                await #expect(throws: ReaderError.staleLedgerOrClock) { _ = try await reader.accountState(address: Self.owner) }
            }
            #expect(!Self.asked(transport, "ledger").contains("ankr.test"))
        }
    }

    /// O mentiroso alto nao e testemunha: quando um do par falha a leitura, a reserva nao e ele (revisao 1, X4).
    @Test("Mentiroso alto fora da reserva: um do par falha e ele nao recebe o endereco")
    func highLiarNotReserve() async throws {
        let now = Date()
        let failing = Data("{\"result\":{\"error\":\"lgrNotFound\",\"status\":\"error\"}}".utf8)
        let transport = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"], perHost: [
            "rippled.test": ["ledger": try Self.head(closed: now)],
            "clio.test": ["ledger": try Self.head(closed: now), "account_info": failing],
            "ankr.test": ["ledger": try Self.head(behind: -96_000, closed: now)],
        ])
        await #expect(throws: ReaderError.self) {
            _ = try await XRPLReader(transport: transport, providers: Self.three()).accountState(address: Self.owner)
        }
        #expect(!Self.asked(transport, "account_info").contains("ankr.test"))
    }

    /// Lote 2, F1: a reserva da leitura sai so de quem deu ponta. Com a Ripple pendurada e um do par falhando a leitura, nada
    /// vai a s2 nem a s1 (antes, os dois em serie, 10 s cada, a cada leitura). Com s2 morto e s1 bom, a reserva e s1, e o s2,
    /// cancelado sem resposta, nunca recebe o endereco.
    // Limite de 10 minutos, o da suite para travamento (17/12/2026): na suite inteira em paralelo, o tempo do teste conta a fila
    // do pool cooperativo (de 40 a 100 s com a maquina carregada, para menos de 1 s de trabalho), e 1 ou 2 minutos falhavam a toa.
    @Test("Reserva so de quem deu ponta: Ripple pendurada nao e reserva; com s2 morto e s1 bom, a reserva e s1", .timeLimit(.minutes(10)))
    func reserveOnlyWitnesses() async throws {
        let failing = Data("{\"result\":{\"error\":\"lgrNotFound\",\"status\":\"error\"}}".utf8)
        let ankrFails = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"], perHost: ["ankr.test": ["account_info": failing]])
        let hung = Hanging(ankrFails, hanging: ["s1.test", "s2.test"])
        await #expect(throws: ReaderError.notEnoughProviders(needed: 2, got: 1)) {
            _ = try await XRPLReader(transport: hung, providers: Self.real(), headGrace: .milliseconds(50)).accountState(address: Self.owner)
        }
        #expect(Set(Self.asked(ankrFails, "account_info")) == ["cluster.test", "ankr.test"])
        #expect(!hung.events.contains { $0.hasPrefix("timeout") }, "\(hung.events)")

        let clusterFails = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"], perHost: ["cluster.test": ["account_info": failing]])
        let dead = Hanging(clusterFails, hanging: ["s2.test"])
        let reader = XRPLReader(transport: dead, providers: Self.real(), headGrace: .seconds(3_600))
        let account = try await reader.accountState(address: Self.owner)
        #expect(account.ledgerIndex == Self.ledger)
        #expect(Set(Self.asked(clusterFails, "account_info")) == ["cluster.test", "ankr.test", "s1.test"])
        #expect(dead.events == ["parado s2.test", "cancelado s2.test"], "\(dead.events)")
    }

    /// Lote 2, F3: o 2002 de um endereco da Ripple que responde primeiro nao fecha a Ripple enquanto o outro endereco dela
    /// ainda pode responder; sem isso, o outro, em dia, era cancelado e a Ripple ficava sem ponta.
    // Limite de 10 minutos, o da suite para travamento (17/12/2026): na suite inteira em paralelo, o tempo do teste conta a fila
    // do pool cooperativo (de 40 a 100 s com a maquina carregada, para menos de 1 s de trabalho), e 1 ou 2 minutos falhavam a toa.
    @Test("2002 de s1 primeiro e s2 bom depois: a Ripple da ponta", .timeLimit(.minutes(10)))
    func outdatedAddressDoesNotCloseOperator() async throws {
        let fixtures = try Self.transport(perHost: ["s1.test": ["ledger": try Self.head(outdated: true)]])
        let transport = Hanging(fixtures, hanging: [], delayed: ["s2.test": .milliseconds(300)])
        let pool = ProviderPool(Self.real())
        let gathered = await XRPLReader.gatherHeads(Self.real(), pool: pool, transport: transport, grace: .seconds(3_600))
        let ripple = try #require(gathered.answers.first { $0.provider.operatorName == "ripple" })
        #expect(ripple.provider.name == "s2" && ripple.value?.ledger == Self.ledger)
        #expect(gathered.answers.count == 3)
        #expect(Set(gathered.witnesses.map(\.provider.name)) == ["cluster", "s2", "ankr"])
    }

    /// Lote 2, F2: a leitura recusada pelo relogio marca o leitor, e o Receber mostra o motivo; a primeira leitura que sai
    /// tira a marca. O texto e o mesmo no envio e na revisao.
    @Test("Recusa pelo relogio marca o leitor ate a proxima leitura que sai")
    func clockDoubtFlag() async throws {
        /// As pontas gravadas (de 26/09/2026, longe do relogio) ate `heal`, e depois as de agora.
        final class Switching: ReaderTransport, @unchecked Sendable {
            let stale: FixtureTransport
            let fresh: FixtureTransport
            private let lock = NSLock()
            private var healed = false
            init(stale: FixtureTransport, fresh: FixtureTransport) {
                self.stale = stale
                self.fresh = fresh
            }
            func heal() { lock.withLock { healed = true } }
            func send(_ request: ReaderRequest) async throws -> Data {
                try await (lock.withLock { healed } ? fresh : stale).send(request)
            }
        }
        let recorded = try ReaderFixtures.data("xrpl", "ledger-validated")
        let transport = Switching(
            stale: try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"],
                                      perHost: ["rippled.test": ["ledger": recorded], "clio.test": ["ledger": recorded]]),
            fresh: try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"])
        )
        let reader = XRPLReader(transport: transport, providers: testProviders("rippled", "clio"))
        #expect(!reader.clockDoubted)
        await #expect(throws: ReaderError.staleLedgerOrClock) { _ = try await reader.accountState(address: Self.owner) }
        #expect(reader.clockDoubted)
        transport.heal()
        _ = try await reader.accountState(address: Self.owner)
        #expect(!reader.clockDoubted)
        #expect(XRPLReader.clockText == "A rede do XRP parece atrasada, ou a data e a hora deste aparelho estão erradas. Confira a data e a hora e tente de novo.")
    }

    @Test("Tres donos de pe: dois fixam o ledger e leem; o terceiro nao recebe o endereco")
    func threeHealthy() async throws {
        let transport = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"])
        let reader = XRPLReader(transport: transport, providers: Self.three())
        let account = try await reader.accountState(address: Self.owner)
        #expect(account.ledgerIndex == Self.ledger)
        // A ponta (sem o endereco) vai aos tres, para o par ser conferido contra a mais nova (reataque de 30/11/2026, B1).
        #expect(Self.asked(transport, "ledger").sorted() == ["ankr.test", "clio.test", "rippled.test"])
        #expect(Self.asked(transport, "account_info").sorted() == ["clio.test", "rippled.test"])
    }

    @Test("Um dono 4.000 ledgers atras: os outros dois fecham o par, e o atrasado nao le nem recebe o endereco")
    func staleThird() async throws {
        let clio = try ReaderFixtures.data("xrpl", "account_info-inexistente-clio")
        let transport = try Self.transport(accounts: [Self.unfunded: "account_info-inexistente-rippled", Self.owner: "account_info-dono-rippled"],
                                           perHost: ["clio.test": ["ledger": try Self.head(behind: 4_000), "account_info": clio]])
        let reader = XRPLReader(transport: transport, providers: Self.three())
        #expect(try await reader.foreignControl(address: Self.unfunded) == false)
        #expect(!Self.asked(transport, "account_info").contains("clio.test"))
        let account = try await reader.accountState(address: Self.owner)
        #expect(account.ledgerIndex == Self.ledger)
        #expect(Set(Self.asked(transport, "account_info")) == ["rippled.test", "ankr.test"])
    }

    @Test("O dono que avisa que pode estar atrasado fica fora do par, mesmo na mesma ponta")
    func outdatedWarning() async throws {
        let transport = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"],
                                           perHost: ["clio.test": ["ledger": try Self.head(outdated: true)]])
        let reader = XRPLReader(transport: transport, providers: Self.three())
        _ = try await reader.accountState(address: Self.owner)
        #expect(Set(Self.asked(transport, "account_info")) == ["rippled.test", "ankr.test"])
    }

    /// Dentro do par, uma resposta diferente recusa a leitura, e o terceiro nao desempata: dois contra um nao decide com
    /// tres donos (`Quorum.decided`), e perguntar ao terceiro mandaria o endereco a todos. Fora do par, o que mente nem e
    /// perguntado.
    @Test("Um dono mentindo sobre a conta, dentro do par: recusada; fora do par: nao e perguntado")
    func liarInsideGap() async throws {
        guard case .object(var root) = try ReaderFixtures.json("xrpl", "account_info-dono-rippled"), case .object(var result)? = root["result"],
              case .object(var data)? = result["account_data"] else {
            Issue.record("fixture")
            return
        }
        data["Balance"] = .string("1")
        result["account_data"] = .object(data)
        root["result"] = .object(result)
        let lie = StrictJSON.object(root).serialized
        let inside = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"], perHost: ["clio.test": ["account_info": lie]])
        await #expect(throws: ReaderError.providersDisagree(field: "account_info")) {
            _ = try await XRPLReader(transport: inside, providers: Self.three()).accountState(address: Self.owner)
        }
        #expect(!Self.asked(inside, "account_info").contains("ankr.test"))
        let outside = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"], perHost: ["ankr.test": ["account_info": lie]])
        let account = try await XRPLReader(transport: outside, providers: Self.three()).accountState(address: Self.owner)
        #expect(account.balance == BigUInt(99_999_000))
        #expect(!Self.asked(outside, "account_info").contains("ankr.test"))
    }

    @Test("Um do par nao responde a leitura: o terceiro entra no lugar, no mesmo ledger")
    func readFallback() async throws {
        let transport = try Self.transport(accounts: [Self.owner: "account_info-dono-rippled"],
                                           perHost: ["clio.test": ["account_info": Data("{\"result\":{\"error\":\"lgrNotFound\",\"status\":\"error\"}}".utf8)]])
        let account = try await XRPLReader(transport: transport, providers: Self.three()).accountState(address: Self.owner)
        #expect(account.sequenceReadings == [568_912, 568_912])
        #expect(Self.asked(transport, "account_info").last == "ankr.test")
    }

    @Test("Dois de tres fora do ar: nenhuma leitura, nem com a ponta que sobrou")
    func twoDown() async throws {
        let transport = try Self.transport(accounts: [Self.unfunded: "account_info-inexistente-rippled"], down: ["clio.test", "ankr.test"])
        let reader = XRPLReader(transport: transport, providers: Self.three())
        await #expect(throws: ReaderError.notEnoughProviders(needed: 2, got: 1)) {
            _ = try await reader.foreignControl(address: Self.unfunded)
        }
        #expect(Self.asked(transport, "account_info").isEmpty)
    }

    @Test("Dois enderecos do mesmo dono nunca fazem par: a Ripple sozinha com o outro dono parado nao le")
    func sameOperatorNeverPairs() async throws {
        let providers: [ProviderPool.Provider] = [
            .init(name: "cluster", baseURL: URL(string: "https://cluster.test")!),
            .init(name: "s2", baseURL: URL(string: "https://s2.test")!, operatorName: "ripple"),
            .init(name: "s1", baseURL: URL(string: "https://s1.test")!, operatorName: "ripple"),
        ]
        let transport = try Self.transport(accounts: [Self.unfunded: "account_info-inexistente-rippled"],
                                           perHost: ["cluster.test": ["ledger": try Self.head(behind: 4_000)]])
        await #expect(throws: ReaderError.providersDisagree(field: "ledger")) {
            _ = try await XRPLReader(transport: transport, providers: providers).foreignControl(address: Self.unfunded)
        }
        #expect(Self.asked(transport, "account_info").isEmpty)
    }

    @Test("Historico so de quem guarda tudo: a Ankr fica fora do account_tx")
    func historySkipsPruned() async throws {
        let transport = try Self.transport(down: ["rippled.test", "clio.test"])
        await #expect(throws: (any Error).self) {
            _ = try await XRPLReader(transport: transport, providers: Self.three()).history(address: Self.exchange)
        }
        #expect(!Self.asked(transport, "account_tx").contains("ankr.test"))
    }
}
