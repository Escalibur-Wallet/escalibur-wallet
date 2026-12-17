@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburEngines

/// Os motores da Stellar contra respostas gravadas da Horizon (Fixtures/stellar), sem rede.
@Suite("Motores Stellar com respostas gravadas")
struct StellarEngineTests {
    static let owner = TestAccounts.stellarAddress
    static let memoRequired = "GDQP2KPQGKIHYJGXNUIYOMHARUARCA7DJT5FO2FFOOKY3B2WSQHG4W37"
    static let plain = "GB3FQB7JYQ37PVYL3DE7ZWYMQCDXZFQBLA23HHJOYA3MIOHCSLT3BCYY"
    static let missing = "GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6"
    static let paid = "GAQZU7Y7GB3E4XOA3ZXEZDOTIEIWQRYOAIVJ6STY2YTUQAGZL3GYJCXG"
    static let usdc = TokenRegistry.tokens.first { $0.chainID == "stellar" && $0.symbol == "USDC" }!
    static let xlm = Asset.native(.stellar)

    static let providers = [
        EngineFixture.provider("sdf", "https://horizon-a.test"),
        EngineFixture.provider("lobstr", "https://horizon-b.test"),
    ]

    /// Horizon de mentira com as gravacoes. `owner` troca a conta do dono (as duas
    /// Horizons), `paths` troca as cotacoes.
    static func network(
        owner: [String: Data]? = nil, operations: Data? = nil, paths: [String: String] = [:], pathsB: [String: String]? = nil,
        submission: @escaping @Sendable (Data) -> Data? = { _ in nil }
    ) throws -> FakeHTTP {
        let fake = FakeHTTP()
        for (host, name) in [("horizon-a.test", "sdf"), ("horizon-b.test", "lobstr")] {
            // `pathsB`: a segunda Horizon cota diferente da primeira.
            let paths = host == "horizon-b.test" ? (pathsB ?? paths) : paths
            fake.on("\(host)/accounts/\(Self.owner)", data: try owner?[name] ?? EngineFixture.data("stellar", "account-dono-\(name).json"))
            fake.on("\(host)/accounts/\(memoRequired)", data: try EngineFixture.data("stellar", "account-memo-\(name).json"))
            fake.on("\(host)/accounts/\(plain)", data: try EngineFixture.data("stellar", "account-comum-\(name).json"))
            fake.on("\(host)/accounts/\(missing)", status: 404)
            fake.on("\(host)/transactions/69178363c4d302d79d513e3bf2e9f19d0464b986514b479fb40babf608e29eb3",
                    data: try EngineFixture.data("stellar", "transaction-\(name).json"))
            fake.on("\(host)/ledgers", data: try EngineFixture.data("stellar", "ledgers.json"))
            fake.on("\(host)/fee_stats", data: try EngineFixture.data("stellar", "fee_stats.json"))
            fake.on("\(host)/accounts/\(Self.owner)/operations", data: try operations ?? EngineFixture.data("stellar", "operations-dono.json"))
            fake.on("\(host)/accounts/\(Self.owner)/trades", data: try EngineFixture.data("stellar", "trades-dono.json"))
            var recorded: [String: Data] = [:]
            for (amount, file) in [
                ("100.0000000", "paths-xlm-usdc.json"), ("0.1000000", "paths-xlm-usdc-referencia.json"),
                ("10.0000000", "paths-usdc-xlm.json"), ("0.0100000", "paths-usdc-xlm-referencia.json"),
            ] {
                recorded[amount] = try EngineFixture.data("stellar", paths[amount] ?? file)
            }
            let byAmount = recorded
            fake.on("\(host)/paths/strict-send") { url, _ in
                let amount = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "source_amount" }?.value
                guard let amount, let data = byAmount[amount] else { throw HTTPClient.Failure.status(404) }
                return data
            }
            fake.on("\(host)/transactions") { _, body in
                guard let body, let answer = submission(body) else { throw HTTPClient.Failure.status(400) }
                return answer
            }
        }
        return fake
    }

    static func reader(_ fake: FakeHTTP) -> StellarReader { StellarReader(transport: fake, providers: providers) }

    static func request(
        to destination: String, amount: BigUInt, asset: Asset = xlm, tag: String? = nil, sendAll: Bool = false
    ) -> SendRequest {
        SendRequest(
            walletID: UUID(), chain: .stellar, asset: asset, account: TestAccounts.stellar, destination: destination, tag: tag,
            amount: amount, sendAll: sendAll, feeLevel: .normal, utxoUsage: nil
        )
    }

    static func operations(_ plan: SigningPlan) throws -> [StellarOperation.Body] {
        try #require(plan.transactions.first as? StellarTransaction).tx.operations.map(\.body)
    }

    // MARK: Destino

    @Test("Destino: memo obrigatorio pelo SEP-29, conta comum, e conta que nao existe com o minimo do planejador")
    func destination() async throws {
        let engine = StellarSendEngine(reader: Self.reader(try Self.network()))
        let memo = try await engine.destination(Self.memoRequired, chain: .stellar)
        #expect(memo.exists && memo.requiresTag && memo.note != nil)
        let plain = try await engine.destination(Self.plain, chain: .stellar)
        #expect(plain.exists && !plain.requiresTag && plain.activationMinimum == nil)
        let missing = try await engine.destination(Self.missing, chain: .stellar)
        #expect(!missing.exists && missing.activationMinimum == 10_000_000)
        #expect(missing.note?.contains("1 XLM") == true)
    }

    // MARK: Maximo e plano

    @Test("Maximo: XLM livre menos a taxa; USDC pelo saldo da linha; a taxa e a mesma do plano")
    func spendable() async throws {
        let fake = try Self.network()
        let engine = StellarSendEngine(reader: Self.reader(fake))
        let native = try await engine.spendable(Self.request(to: Self.plain, amount: 0, sendAll: true))
        let account = try #require(try await Self.reader(fake).ownerAccount(StellarAccountID(address: Self.owner)!))
        let network = try await Self.reader(fake).networkState()
        let fee = try #require(StellarEngineSupport.feePerOperation(network))
        #expect(fee == 9_236)  // p90 cobrado da gravacao
        #expect(native.amount == account.spendable(baseReserve: network.baseReserve) - fee)
        #expect(native.reserveNote?.contains("reservados pela rede") == true)

        // Enviar tudo monta exatamente esse valor, com a taxa por operacao igual a daqui.
        let plan = try await engine.plan(Self.request(to: Self.plain, amount: native.amount, sendAll: true))
        let transaction = try #require(plan.transactions.first as? StellarTransaction)
        #expect(BigUInt(UInt64(transaction.tx.fee)) == fee)
        guard case .payment(_, .native, let amount) = try Self.operations(plan).first else { Issue.record("esperava pagamento"); return }
        #expect(BigUInt(UInt64(amount)) == native.amount)

        let usdc = try await engine.spendable(Self.request(to: Self.plain, amount: 0, asset: Self.usdc, sendAll: true))
        #expect(usdc.amount == 3_185_300_002)
        #expect(usdc.feeShortfall == nil && native.feeShortfall == nil)
    }

    @Test("Sem XLM livre para a taxa: o saldo de USDC e o de XLM continuam a vista, com a falta dita")
    func withoutXLMForTheFee() async throws {
        // A reserva da conta gravada e de 2,5 XLM (2 da conta mais 3 subentradas): sobram 50 stroops livres, menos que a taxa.
        var owner: [String: Data] = [:]
        for name in ["sdf", "lobstr"] {
            let recorded = String(decoding: try EngineFixture.data("stellar", "account-dono-\(name).json"), as: UTF8.self)
            #expect(recorded.contains("726017.9908499"))
            owner[name] = Data(recorded.replacingOccurrences(of: "726017.9908499", with: "2.5000050").utf8)
        }
        let engine = StellarSendEngine(reader: Self.reader(try Self.network(owner: owner)))
        let usdc = try await engine.spendable(Self.request(to: Self.plain, amount: 0, asset: Self.usdc, sendAll: true))
        #expect(usdc.amount == 3_185_300_002)
        #expect(usdc.feeShortfall == FeeShortfall(chain: .stellar, missing: 9_236 - 50, sendsFeeCoin: false))
        #expect(usdc.feeShortfall?.title == "Falta XLM para a taxa")
        let native = try await engine.spendable(Self.request(to: Self.plain, amount: 0, sendAll: true))
        #expect(native.amount == 50)
        #expect(native.feeShortfall == FeeShortfall(chain: .stellar, missing: 9_236 - 50, sendsFeeCoin: true))
        #expect(native.feeShortfall?.message == "O saldo de XLM não cobre a taxa da rede agora. Faltam cerca de 0,00092 XLM.")
    }

    @Test("Plano: destino e memo na revisao; so digitos vira memo ID, o resto memo de texto")
    func memoRules() async throws {
        let engine = StellarSendEngine(reader: Self.reader(try Self.network()))
        let byID = try await engine.plan(Self.request(to: Self.memoRequired, amount: 20_000_000, tag: "12345"))
        #expect(byID.review.recipient == Self.memoRequired && byID.review.recipientTag == "12345")
        #expect(try #require(byID.transactions.first as? StellarTransaction).tx.memo == .id(12_345))

        let byText = try await engine.plan(Self.request(to: Self.memoRequired, amount: 20_000_000, tag: "007"))
        #expect(byText.review.recipientTag == "007")
        #expect(try #require(byText.transactions.first as? StellarTransaction).tx.memo == .text(Array("007".utf8)))

        await #expect(throws: SendEngineError.message(StellarPlanError.memoRequired.reason)) {
            _ = try await engine.plan(Self.request(to: Self.memoRequired, amount: 20_000_000))
        }
        await #expect(throws: SendEngineError.self) {
            _ = try await engine.plan(Self.request(to: Self.plain, amount: 20_000_000, tag: String(repeating: "x", count: 29)))
        }
    }

    @Test("Conta nova: CreateAccount a partir do minimo, com o aviso de ativacao; abaixo dele, recusa")
    func createAccount() async throws {
        let engine = StellarSendEngine(reader: Self.reader(try Self.network()))
        let plan = try await engine.plan(Self.request(to: Self.missing, amount: 10_000_000))
        #expect(plan.review.recipient == Self.missing)
        guard case .createAccount(let created, 10_000_000) = try Self.operations(plan).first else { Issue.record("esperava CreateAccount"); return }
        #expect(created.address == Self.missing)
        #expect(plan.review.warnings.contains { if case .activatesAccount = $0 { return true } else { return false } })
        await #expect(throws: SendEngineError.message(StellarEngineSupport.text(.belowAccountMinimum(minimum: 0)))) {
            _ = try await engine.plan(Self.request(to: Self.missing, amount: 9_999_999))
        }
        await #expect(throws: SendEngineError.message(StellarPlanError.destinationMissing.reason)) {
            _ = try await engine.plan(Self.request(to: Self.missing, amount: 10_000_000, asset: Self.usdc))
        }
    }

    @Test("USDC da lista: pagamento do ativo com codigo e emissor, para destino com a linha aberta")
    func sendAsset() async throws {
        let engine = StellarSendEngine(reader: Self.reader(try Self.network()))
        let plan = try await engine.plan(Self.request(to: Self.memoRequired, amount: 1_000_000, asset: Self.usdc, tag: "99"))
        #expect(plan.review.recipient == Self.memoRequired && plan.review.recipientTag == "99")
        guard case .payment(_, let asset, 1_000_000) = try Self.operations(plan).first else { Issue.record("esperava pagamento"); return }
        #expect(asset.code == "USDC" && asset.issuer?.address == "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN")

        let fake = Asset(chainID: "stellar", kind: .issued(code: "USDC", issuer: Self.plain), symbol: "USDC", name: "USD Coin",
                         decimals: 7, coingeckoID: nil, isStablecoin: true)
        await #expect(throws: SendEngineError.self) {
            _ = try await engine.plan(Self.request(to: Self.memoRequired, amount: 1_000_000, asset: fake, tag: "99"))
        }
    }

    // MARK: Endereco M

    /// O vetor do SEP-23 com id (acima do int64 maximo, 2^63) e a conta base dele.
    static let muxed = "MA7QYNF7SOWQ3GLR2BGMZEHXAVIRZA4KVWLTJJFC7MGXUA74P7UJVAAAAAAAAAAAAAJLK"
    static let muxedBase = "GA7QYNF7SOWQ3GLR2BGMZEHXAVIRZA4KVWLTJJFC7MGXUA74P7UJVSGZ"

    /// As gravacoes de sempre, com a conta base do M existindo nas duas Horizons: a
    /// gravacao da conta comum, com o endereco trocado pelo da base.
    static func muxedNetwork() throws -> FakeHTTP {
        let fake = try network()
        for (host, name) in [("horizon-a.test", "sdf"), ("horizon-b.test", "lobstr")] {
            fake.on("\(host)/accounts/\(muxedBase)",
                    data: try EngineFixture.data("stellar", "account-comum-\(name).json", replacing: [(plain, muxedBase)]))
        }
        return fake
    }

    @Test("Regressao B-10: endereco M ate o XDR, destino KEY_TYPE_MUXED_ED25519 com o id e a chave, memo NONE")
    func muxedDestinationXDR() async throws {
        let engine = StellarSendEngine(reader: Self.reader(try Self.muxedNetwork()))
        let plan = try await engine.plan(Self.request(to: Self.muxed, amount: 20_000_000))
        #expect(plan.review.recipient == Self.muxed && plan.review.recipientTag == nil)
        let tx = try #require(plan.transactions.first as? StellarTransaction).tx
        #expect(tx.memo == .none)

        // O XDR da Transaction, campo a campo: origem G (tipo 0 e 32 bytes), taxa (4),
        // sequence (8), precondicoes, memo, operacoes e ext.
        let xdr = tx.xdr
        let key = try #require(StellarAccountID(address: Self.muxedBase)).publicKey
        var at = 4 + 32 + 4 + 8
        func next(_ count: Int) -> [UInt8] {
            defer { at += count }
            return at + count <= xdr.count ? Array(xdr[at..<(at + count)]) : []
        }
        #expect(next(4) == [0, 0, 0, 1])  // PRECOND_TIME
        _ = next(16)  // minTime e maxTime
        #expect(next(4) == [0, 0, 0, 0])  // MEMO_NONE
        #expect(next(4) == [0, 0, 0, 1])  // uma operacao
        #expect(next(4) == [0, 0, 0, 0])  // sem origem propria
        #expect(next(4) == [0, 0, 0, 1])  // PAYMENT
        #expect(next(4) == [0, 0, 0x01, 0x00])  // KEY_TYPE_MUXED_ED25519
        #expect(next(8) == [0x80, 0, 0, 0, 0, 0, 0, 0])  // o id primeiro...
        #expect(next(32) == key)  // ...e so depois a chave da conta base
        #expect(next(4) == [0, 0, 0, 0])  // XLM nativo
        #expect(next(8) == UInt64(20_000_000).bigEndianByteArray)
        #expect(next(4) == [0, 0, 0, 0])  // ext v0
        #expect(at == xdr.count)
    }

    @Test("Regressao B-10: endereco M com memo ID e recusado, o id do M ja identifica o cliente")
    func muxedRefusesMemoID() async throws {
        let engine = StellarSendEngine(reader: Self.reader(try Self.muxedNetwork()))
        await #expect(throws: SendEngineError.message(StellarPlanError.memoIDWithMuxedDestination.reason)) {
            _ = try await engine.plan(Self.request(to: Self.muxed, amount: 20_000_000, tag: "12345"))
        }
    }

    // MARK: Transmissao e acompanhamento

    /// Um envelope com a transacao do plano e uma assinatura de mentira: a Horizon de
    /// mentira nao confere assinatura, e o motor tambem nao (quem confere e o assinador).
    static func signed(_ plan: SigningPlan) throws -> SignedTransaction {
        let transaction = try #require(plan.transactions.first as? StellarTransaction)
        let envelope = try StellarEnvelope(
            tx: transaction.tx, signatures: [try StellarDecoratedSignature(hint: [0, 0, 0, 0], signature: [UInt8](repeating: 0, count: 64))]
        )
        return SignedTransaction(chainID: "stellar", raw: envelope.xdr, encoded: envelope.base64, id: Hex.encode(envelope.hash))
    }

    @Test("Transmissao: o hash devolvido e o calculado do envelope; a Horizon dizer outro e recusa")
    func broadcast() async throws {
        let plan = try await StellarSendEngine(reader: Self.reader(try Self.network())).plan(Self.request(to: Self.plain, amount: 20_000_000))
        let signed = try Self.signed(plan)
        let honest = try Self.network(submission: { _ in Data("{\"hash\":\"\(signed.id)\",\"ledger\":64624700,\"successful\":true}".utf8) })
        #expect(try await StellarSendEngine(reader: Self.reader(honest)).broadcast([signed], chain: .stellar) == signed.id)

        let liar = try Self.network(submission: { _ in Data("{\"hash\":\"\(String(repeating: "0", count: 64))\",\"ledger\":1,\"successful\":true}".utf8) })
        await #expect(throws: SendEngineError.self) {
            _ = try await StellarSendEngine(reader: Self.reader(liar)).broadcast([signed], chain: .stellar)
        }
        let tampered = SignedTransaction(chainID: "stellar", raw: signed.raw, encoded: signed.encoded, id: String(repeating: "1", count: 64))
        await #expect(throws: SendEngineError.message(NetworkFailureText.inconsistent)) {
            _ = try await StellarSendEngine(reader: Self.reader(honest)).broadcast([tampered], chain: .stellar)
        }
    }

    @Test("Acompanhamento: as duas Horizons dizem incluida, e o ledger fechado ja e final")
    func status() async throws {
        let engine = StellarSendEngine(reader: Self.reader(try Self.network()))
        let status = await engine.status("69178363c4d302d79d513e3bf2e9f19d0464b986514b479fb40babf608e29eb3", chain: .stellar)
        #expect(status == .confirmed(detail: "Incluída no ledger 64.624.666, que já é final."))
        #expect(await engine.status(String(repeating: "a", count: 64), chain: .stellar) == .pending)
    }

    // MARK: Atividade

    @Test("Atividade: poeira de enderecos parecidos com remetentes reais escondida; parecido com destino ja pago tambem")
    func activity() async throws {
        // O remetente real dos 2.000 XLM (5e1e3b50...) e trocado por um texto com o comeco
        // e o fim do destino que a conta ja pagou: o golpe do endereco parecido.
        let lookalike = "GAQZU7Y2KJ3OWEBQ4XY5ZQ6AVRMNB2HTKDLXNSE4KWT7PZQ3VAGYJCXG"
        let operations = try EngineFixture.data(
            "stellar", "operations-dono.json", replacing: [("GBTKIPIUB3XQFFIJQBTGDK7T22CVCLN6EZJINRTT7GWVKAFMYYJRU3CV", lookalike)]
        )
        let source = StellarActivitySource(reader: Self.reader(try Self.network(operations: operations)))
        let entries = try await source.history(chain: .stellar, account: TestAccounts.stellar, usage: nil)
        #expect(entries.count == 30)
        func entry(_ hash: String) throws -> ActivityEntry { try #require(entries.first { $0.hash.hasPrefix(hash) }) }

        // 0,001 XLM de GDRHXK... (parecido com GDRHJE..., que mandou 702.904 XLM): poeira.
        #expect(try entry("5d7b0bb52f").suspicious)
        #expect(try !entry("dd755131eb").suspicious && entry("dd755131eb").amount == 7_029_046_097_624)
        #expect(try entry("4ff972e5aa").suspicious)  // 0,0000001 XLM
        #expect(try entry("5e1e3b504a").suspicious && entry("5e1e3b504a").counterparty == lookalike)
        // USDC recebido e da lista: aparece, com o ativo da lista.
        #expect(try !entry("69178363c4").suspicious && entry("69178363c4").asset == Self.usdc)
        // O que a conta mandou aparece sempre.
        #expect(try entry("f92c60a0e9").direction == .sent && !entry("f92c60a0e9").suspicious)
        #expect(entries.allSatisfy { $0.id.hasPrefix("stellar:") && $0.status == .confirmed })
    }
}

/// A troca e a ordem limite na DEX da Stellar.
@Suite("Troca na Stellar com respostas gravadas")
struct StellarTradeTests {
    typealias S = StellarEngineTests

    /// `acceptsUnanchored`: sem preco de referencia a troca pede o aceite do dono (checagem final de 16/11/2026, M3);
    /// os testes sem oraculo marcam o aceite, como o dono faria, e o teste da caixa desmarca.
    static func request(sell: Asset = S.xlm, buy: Asset = S.usdc, amount: BigUInt = 1_000_000_000, bps: Int = 50,
                        acceptsUnanchored: Bool = true) -> TradeRequest {
        TradeRequest(walletID: UUID(), chain: .stellar, account: TestAccounts.stellar, sell: sell, buy: buy, amountIn: amount, slippageBasisPoints: bps,
                     acceptsUnanchored: acceptsUnanchored)
    }

    @Test("Checagem final M3: sem preco de referencia a cotacao vem sem comparacao, o plano pede o aceite e a revisao avisa")
    func unanchoredWithoutReference() async throws {
        let engine = Self.engine(try S.network())
        let quote = try await engine.quote(Self.request())
        #expect(quote.unanchored)
        await #expect(throws: SendEngineError.message("Não há preço de referência do mercado para comparar. Marque que entende o risco para trocar.")) {
            _ = try await engine.plan(Self.request(acceptsUnanchored: false), quote: quote)
        }
        #expect(try await engine.plan(Self.request(), quote: quote).review.warnings.contains(.uncomparedPrice))
        let fair = Self.engine(try S.network(), prices: FakeOracle(prices: ["stellar": "0.2173087", "usd-coin": "1"]))
        let compared = try await fair.quote(Self.request(acceptsUnanchored: false))
        #expect(!compared.unanchored)
        #expect(!(try await fair.plan(Self.request(acceptsUnanchored: false), quote: compared)).review.warnings.contains(.uncomparedPrice))
    }

    /// Oraculo fora do ar: a troca segue com as duas Horizons, sem a sanidade.
    static let noPrices = FakeOracle(prices: nil)

    static func engine(_ fake: FakeHTTP, prices: FakeOracle = noPrices) -> StellarTradeEngine {
        StellarTradeEngine(reader: S.reader(fake), prices: prices)
    }

    @Test("Regressao A1: as duas Horizons cotam e o minimo ancora na maior; uma fora do ar recusa")
    func anchorsOnHigher() async throws {
        // A segunda Horizon cota 20 USDC: o minimo continua o da maior (21,7308710).
        for (a, b) in [(nil, "paths-xlm-usdc-baixa.json"), ("paths-xlm-usdc-baixa.json", nil)] as [(String?, String?)] {
            let fake = try S.network(paths: a.map { ["100.0000000": $0] } ?? [:], pathsB: b.map { ["100.0000000": $0] } ?? [:])
            let engine = Self.engine(fake)
            let quote = try await engine.quote(Self.request())
            #expect(quote.expectedOut == 217_308_710 && quote.minimumOut == 216_222_166)
            let plan = try await engine.plan(Self.request(), quote: quote)
            #expect(StellarTradeEngine.swap(in: plan)?.destMin == 216_222_166)
            #expect(fake.requests.filter { $0.url.path.hasSuffix("paths/strict-send") && $0.url.host == "horizon-b.test" }.count >= 2)
        }
        // Uma Horizon so nao cota a troca.
        let fake = try S.network()
        fake.on("horizon-b.test/paths/strict-send", status: 503)
        await #expect(throws: SendEngineError.self) { _ = try await Self.engine(fake).quote(Self.request()) }
    }

    @Test("Regressao A1: rota por ativo fora da lista e ignorada, mesmo cotando mais; o planejador tambem recusa")
    func pathOnlyThroughListedAssets() async throws {
        let fake = try S.network(paths: ["100.0000000": "paths-xlm-usdc-intermediario.json"], pathsB: ["100.0000000": "paths-xlm-usdc-baixa.json"])
        let quote = try await Self.engine(fake).quote(Self.request())
        // A de 30 USDC passa por um "USDC" de outro emissor: fica de fora; vale a maior das diretas (20).
        #expect(quote.expectedOut == 200_000_000)
        let plan = try await Self.engine(fake).plan(Self.request(), quote: quote)
        guard case .pathPaymentStrictSend(_, _, _, _, _, let path)? = try S.operations(plan).last else { Issue.record("esperava path payment"); return }
        #expect(path.isEmpty)
    }

    @Test("Referencia de mercado: mais de 5% pior cota com o aviso (09/12/2026; antes recusava); entre 2% e 5% a revisao diz quanto")
    func marketReference() async throws {
        // 100 XLM cotados a 21,7308710 USDC.
        let far = FakeOracle(prices: ["stellar": "0.24", "usd-coin": "1"])
        let farQuote = try await Self.engine(try S.network(), prices: far).quote(Self.request())
        #expect(farQuote.belowMarketBps == 945 && farQuote.minimumOut == 216_222_166)
        let near = FakeOracle(prices: ["stellar": "0.224", "usd-coin": "1"])
        let engine = Self.engine(try S.network(), prices: near)
        let quote = try await engine.quote(Self.request())
        let plan = try await engine.plan(Self.request(), quote: quote)
        #expect(plan.review.lines.contains { $0.label == "Preço de referência" && $0.value == "2,98% pior que o preço médio de mercado" })
        let fair = Self.engine(try S.network(), prices: FakeOracle(prices: ["stellar": "0.2173087", "usd-coin": "1"]))
        let calm = try await fair.plan(Self.request(), quote: try await fair.quote(Self.request()))
        #expect(!calm.review.lines.contains { $0.label == "Preço de referência" })
        #expect(!calm.review.warnings.contains { if case .belowMarket = $0 { true } else { false } })
    }

    static func engine(stellarUSD: String) throws -> StellarTradeEngine {
        Self.engine(try S.network(), prices: FakeOracle(prices: ["stellar": stellarUSD, "usd-coin": "1"]))
    }

    @Test("Abaixo do preco de mercado (09/12/2026, como na EVM): sem aceite recusa; com o aceite do desvio visto sai com o destMin de sempre e o aviso na revisao; o desvio que piora mais de 1 ponto, ou muda de faixa, recusa")
    func belowMarketNeedsAcceptance() async throws {
        var request = Self.request(acceptsUnanchored: false)
        // 9,45% abaixo da referencia: a faixa do aviso.
        let quote = try await Self.engine(stellarUSD: "0.24").quote(request)
        #expect(quote.belowMarketBps == 945 && !quote.unanchored)
        await #expect(throws: SendEngineError.message("Esta cotação está abaixo do preço de mercado. Marque que entende para trocar.")) {
            _ = try await Self.engine(stellarUSD: "0.24").plan(request, quote: quote)
        }
        request.acceptedBelowMarketBps = 945
        let plan = try await Self.engine(stellarUSD: "0.24").plan(request, quote: quote)
        expectIntent(plan, request, quote)
        #expect(plan.review.warnings.contains(.belowMarket(bps: 945, loss: nil)))
        // O destMin e o minimo da cotacao, como sempre.
        #expect(StellarTradeEngine.swap(in: plan)?.destMin == quote.minimumOut)
        // Dentro de 1 ponto (US$ 0,242: 10,2%), sai; o mercado andou mais (US$ 0,25: 13,1%), recusa.
        _ = try await Self.engine(stellarUSD: "0.242").plan(request, quote: quote)
        await #expect(throws: SendEngineError.message("A diferença para o preço de mercado mudou desde a cotação. Atualize a cotação e confira de novo.")) {
            _ = try await Self.engine(stellarUSD: "0.25").plan(request, quote: quote)
        }
        // A cotacao vista sem aviso (US$ 0,2173087) cujo mercado no plano passa a pedir aviso: recusa sem o dono ver.
        let calmRequest = Self.request(acceptsUnanchored: false)
        let calm = try await Self.engine(stellarUSD: "0.2173087").quote(calmRequest)
        #expect(calm.belowMarketBps == nil)
        await #expect(throws: SendEngineError.message("A diferença para o preço de mercado mudou desde a cotação. Atualize a cotação e confira de novo.")) {
            _ = try await Self.engine(stellarUSD: "0.24").plan(calmRequest, quote: calm)
        }
        // A faixa vermelha (US$ 0,27: 19,5%): o aceite da faixa do aviso nao cobre; o da vermelha cobre, com a perda na revisao.
        let red = try await Self.engine(stellarUSD: "0.27").quote(request)
        #expect(TradeMarketGap.band(red.belowMarketBps) == .severe && (red.belowMarketLoss ?? 0) > 0)
        await #expect(throws: SendEngineError.message("A diferença para o preço de mercado mudou desde a cotação. Atualize a cotação e confira de novo.")) {
            _ = try await Self.engine(stellarUSD: "0.27").plan(request, quote: red)
        }
        request.acceptedBelowMarketBps = red.belowMarketBps
        let redPlan = try await Self.engine(stellarUSD: "0.27").plan(request, quote: red)
        #expect(redPlan.review.warnings.contains { if case .belowMarket(_, let loss?) = $0 { loss > 0 } else { false } })
    }

    /// Os avisos de impacto no preco da revisao.
    static func impactWarnings(_ plan: SigningPlan) -> [PlanReview.Warning] {
        plan.review.warnings.filter { if case .highPriceImpact = $0 { true } else { false } }
    }

    @Test("Impacto a partir de 15% (09/12/2026): o plano so sai com o aceite do impacto visto, na faixa vermelha e no maximo 1 ponto melhor")
    func severeImpactNeedsAcceptance() async throws {
        let engine = Self.engine(try S.network())
        let base = try await engine.quote(Self.request())
        func with(impact: Double) -> TradeQuote {
            TradeQuote(sell: base.sell, buy: base.buy, amountIn: base.amountIn, expectedOut: base.expectedOut, minimumOut: base.minimumOut,
                       priceImpactPercent: impact, networkFees: base.networkFees, providerFeeNote: base.providerFeeNote, legs: base.legs,
                       alternatives: [], providersCompared: 1, needsApproval: false, expiresAt: base.expiresAt, unanchored: base.unanchored)
        }
        let severe = with(impact: 25)
        await #expect(throws: SendEngineError.message("O impacto no preço desta troca é alto. Marque que entende para trocar.")) {
            _ = try await engine.plan(Self.request(), quote: severe)
        }
        var request = Self.request()
        request.acceptedPriceImpactBps = 2_500
        let plan = try await engine.plan(request, quote: severe)
        expectIntent(plan, request, severe)
        #expect(StellarTradeEngine.swap(in: plan)?.destMin == severe.minimumOut)
        // A revisao repete o aviso vermelho, com a perda medida no esperado do plano (o `quotedReceive`) pelo impacto conferido.
        let loss = try #require(TradeImpactGap.loss(expectedOut: severe.expectedOut, impactBps: 2_500))
        #expect(loss == TradeMarketGap.loss(expectedOut: severe.expectedOut, deviationBps: 2_500) && loss == severe.severeImpactLoss)
        #expect(Self.impactWarnings(plan) == [.highPriceImpact(percent: 25, loss: loss)])
        // Abaixo de 15%: nada muda, a revisao da Stellar segue sem aviso de impacto.
        #expect(Self.impactWarnings(try await engine.plan(Self.request(), quote: with(impact: 14.99))).isEmpty)
        // 15% em ponto ja e a faixa vermelha.
        var atEdge = Self.request()
        atEdge.acceptedPriceImpactBps = 1_500
        #expect(Self.impactWarnings(try await engine.plan(atEdge, quote: with(impact: 15)))
            == [.highPriceImpact(percent: 15, loss: TradeImpactGap.loss(expectedOut: severe.expectedOut, impactBps: 1_500))])
        request.acceptedPriceImpactBps = 2_350
        await #expect(throws: SendEngineError.message("O impacto no preço subiu desde a cotação. Atualize a cotação e confirme de novo.")) {
            _ = try await engine.plan(request, quote: severe)
        }
        request.acceptedPriceImpactBps = 1_400
        await #expect(throws: SendEngineError.message("O impacto no preço subiu desde a cotação. Atualize a cotação e confirme de novo.")) {
            _ = try await engine.plan(request, quote: severe)
        }
    }

    @Test("Cotacao: a melhor rota da Horizon, o minimo pela tolerancia e o impacto contra uma troca pequena")
    func quote() async throws {
        let engine = Self.engine(try S.network())
        let quote = try await engine.quote(Self.request())
        #expect(quote.expectedOut == 217_308_710)
        #expect(quote.minimumOut == 216_222_166)  // 217.308.710 x 9.950 / 10.000, para baixo
        let impact = try #require(quote.priceImpactPercent)
        #expect(impact > 0.05 && impact < 0.2)
        #expect(!quote.needsApproval && quote.legs.count == 1 && quote.providersCompared == 1)
        #expect(engine.supportsLimitOrders && !engine.limitCustodyNote.contains("—"))
    }

    @Test("Plano: path payment para a propria conta, com destMin igual ao minimo da cotacao")
    func plan() async throws {
        let engine = Self.engine(try S.network())
        let request = Self.request()
        let quote = try await engine.quote(request)
        let plan = try await engine.plan(request, quote: quote)
        expectIntent(plan, request, quote)
        #expect(plan.review.kind == .swap)
        let swap = try #require(StellarTradeEngine.swap(in: plan))
        #expect(swap.destMin == quote.minimumOut && swap.sendAmount == request.amountIn)
        #expect(swap.destination.address == S.owner)
        // A conta ja tem a linha de USDC: uma operacao so.
        #expect(try S.operations(plan).count == 1)

        // Outra tolerancia depois da cotacao: o minimo mudaria, recusa.
        await #expect(throws: SendEngineError.message(TradeMath.priceMoved)) {
            _ = try await engine.plan(Self.request(bps: 100), quote: quote)
        }
    }

    @Test("Conta sem a linha do ativo comprado: ChangeTrust e path payment na mesma transacao")
    func opensTrustline() async throws {
        // A gravacao da conta, sem a linha de USDC (troca feita aqui, nas duas Horizons).
        var owner: [String: Data] = [:]
        for name in ["sdf", "lobstr"] {
            let text = String(decoding: try EngineFixture.data("stellar", "account-dono-\(name).json"), as: UTF8.self)
            var json = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            json["balances"] = (json["balances"] as? [[String: Any]])?.filter { $0["asset_code"] as? String != "USDC" }
            owner[name] = try JSONSerialization.data(withJSONObject: json)
        }
        let engine = Self.engine(try S.network(owner: owner))
        let quote = try await engine.quote(Self.request())
        let plan = try await engine.plan(Self.request(), quote: quote)
        let operations = try S.operations(plan)
        #expect(operations.count == 2)
        guard case .changeTrust(let asset, _) = operations[0] else { Issue.record("esperava ChangeTrust primeiro"); return }
        #expect(asset.code == "USDC")
        #expect(StellarTradeEngine.swap(in: plan)?.destMin == quote.minimumOut)
    }

    @Test("Preco que piorou alem do minimo entre a cotacao e o plano, e cotacao vencida: recusa antes de assinar")
    func stalePrice() async throws {
        let quote = try await Self.engine(try S.network()).quote(Self.request())
        // A rota agora entrega menos que o minimo (troca feita aqui na gravacao).
        let worse = try S.network(paths: ["100.0000000": "paths-xlm-usdc-referencia.json"])
        await #expect(throws: SendEngineError.message(TradeMath.priceMoved)) {
            _ = try await Self.engine(worse).plan(Self.request(), quote: quote)
        }
        let expired = TradeQuote(
            sell: quote.sell, buy: quote.buy, amountIn: quote.amountIn, expectedOut: quote.expectedOut, minimumOut: quote.minimumOut,
            priceImpactPercent: nil, networkFees: [], providerFeeNote: nil, legs: [], alternatives: [], providersCompared: 1,
            needsApproval: false, expiresAt: Date().addingTimeInterval(-1)
        )
        await #expect(throws: SendEngineError.self) {
            _ = try await Self.engine(try S.network()).plan(Self.request(), quote: expired)
        }
        await #expect(throws: SendEngineError.self) {
            _ = try await Self.engine(try S.network()).quote(Self.request(bps: 1_001))
        }
    }

    @Test("Ordem limite: ManageSellOffer com o preco calculado do minimo digitado")
    func limitOrder() async throws {
        let engine = Self.engine(try S.network())
        let plan = try await engine.planLimitOrder(LimitOrderRequest(
            walletID: UUID(), chain: .stellar, account: TestAccounts.stellar, sell: S.usdc, buy: S.xlm,
            amountIn: 100_000_000, minimumOut: 500_000_000, validFor: 86_400
        ))
        #expect(plan.review.kind == .limitOrder)
        guard case .manageSellOffer(let selling, let buying, 100_000_000, let price, 0) = try S.operations(plan).first else {
            Issue.record("esperava ManageSellOffer"); return
        }
        #expect(selling.code == "USDC" && buying.isNative)
        #expect(price.n == 5 && price.d == 1)
        // Auditoria de 17/12/2026, item 1: a ordem da Stellar nao tem id antes do envio; a etapa 2 da edicao nao pede um.
        #expect(LimitRenewal.plannedOrderIDs(plan).isEmpty && !LimitRenewal.attemptIDsRequired(plan))
    }

    @Test("Ordem limite sem prazo pedido: a Stellar nao expira ofertas, e a revisao diz isso")
    func limitOrderWithoutExpiry() async throws {
        let plan = try await Self.engine(try S.network()).planLimitOrder(LimitOrderRequest(
            walletID: UUID(), chain: .stellar, account: TestAccounts.stellar, sell: S.usdc, buy: S.xlm,
            amountIn: 100_000_000, minimumOut: 500_000_000, validFor: nil
        ))
        #expect(plan.review.lines.contains(PlanReview.Line("Validade", "Até você cancelar. A Stellar não expira ofertas.")))
    }

    /// `GET /accounts/{G}/offers`, montado aqui no formato da Horizon.
    static func offers(_ ids: [Int]) -> Data {
        let records = ids.map { id in
            """
            {"id":"\(id)","seller":"\(S.owner)","selling":{"asset_type":"credit_alphanum4","asset_code":"USDC","asset_issuer":"GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN"},"buying":{"asset_type":"native"},"amount":"10.0000000","price_r":{"n":5,"d":1},"price":"5.0000000"}
            """
        }
        return Data((#"{"_embedded":{"records":["# + records.joined(separator: ",") + #"]}}"#).utf8)
    }

    @Test("Ofertas abertas: as duas Horizons juntas, com quantas viram cada uma; cancelar usa os ativos lidos da rede")
    func openOffersAndCancel() async throws {
        let fake = try S.network()
        fake.on("horizon-a.test/accounts/\(S.owner)/offers", data: Self.offers([111, 222]))
        // A segunda Horizon esconde a 222: ela continua na lista, vista por uma so.
        fake.on("horizon-b.test/accounts/\(S.owner)/offers", data: Self.offers([111]))
        let engine = Self.engine(fake)
        let orders = try await engine.openOrders(account: TestAccounts.stellar)
        #expect(orders.map(\.id) == ["111", "222"])
        #expect(orders.map(\.sources) == [2, 1])
        let open = try #require(orders.first)
        #expect(open.sell == S.usdc && open.buy == S.xlm)
        #expect(open.remainingSell == 100_000_000 && open.minimumBuy == 500_000_000)
        #expect(open.expiresAt == nil && open.cancellations == [.onchain])

        // A tela manda a ordem com ativos trocados: o plano usa os da rede.
        let doctored = OpenOrder(id: "111", chain: .stellar, sellAssetID: "stellar:native", buyAssetID: "stellar:native",
                                 remainingSell: 1, minimumBuy: 1, expiresAt: nil, sources: 2, cancellations: [.onchain])
        let plan = try await engine.planCancel(doctored, walletID: UUID(), account: TestAccounts.stellar)
        #expect(plan.review.kind == .cancelOrder)
        guard case .manageSellOffer(let selling, let buying, 0, _, 111) = try S.operations(plan).first else {
            Issue.record("esperava ManageSellOffer de cancelamento"); return
        }
        #expect(selling.code == "USDC" && buying.isNative)

        let gone = OpenOrder(id: "999", chain: .stellar, sellAssetID: open.sellAssetID, buyAssetID: open.buyAssetID,
                             remainingSell: 1, minimumBuy: 1, expiresAt: nil, sources: 1, cancellations: [.onchain])
        await #expect(throws: SendEngineError.message("Esta oferta não está mais aberta: já executou ou foi cancelada.")) {
            _ = try await engine.planCancel(gone, walletID: UUID(), account: TestAccounts.stellar)
        }
    }
}

@Suite("Atividade da Stellar: conta nova")
struct StellarNewAccountActivityTests {
    @Test("Conta que nunca recebeu XLM (Horizon responde 404): historico vazio, nao falha")
    func unfundedAccountHasEmptyHistory() async throws {
        let fake = FakeHTTP()
        for host in ["horizon-a.test", "horizon-b.test"] {
            fake.on("\(host)/accounts/\(TestAccounts.stellarAddress)/operations", status: 404)
            fake.on("\(host)/accounts/\(TestAccounts.stellarAddress)/trades", status: 404)
        }
        let source = StellarActivitySource(reader: StellarEngineTests.reader(fake))
        let entries = try await source.history(chain: .stellar, account: TestAccounts.stellar, usage: nil)
        #expect(entries.isEmpty)
    }
}
