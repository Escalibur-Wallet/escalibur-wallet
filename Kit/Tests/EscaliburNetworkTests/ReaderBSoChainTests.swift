import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// SoChain v3 (Block.io), o segundo dono da Dogecoin, que reparte os enderecos com a Bitcore desde 11/12/2026.
/// Respostas gravadas em 11/12/2026 (FixturesB/LEIA-ME.txt). Sem rede.
@Suite("ReaderB UTXO: SoChain")
struct ReaderBSoChainTests {
    typealias T = ReaderBTest

    static let sochain = T.provider("sochain", "https://sochain.test/api/v3")
    static let bitcore = T.provider("bitcore", "https://bc.test/api/DOGE/mainnet")
    static let blockcypher = T.provider("blockcypher", "https://cy.test/v1/doge/main")
    static let blockchair = T.provider("blockchair", "https://ch.test/dogecoin")

    /// Endereco publico da lista dos mais ricos da Dogecoin (1.488 transacoes).
    static let rich = "DH5yaieqoZN36fDVciNyRueRGvGLR3mr7L"
    /// O P2PKH de hash160 01 02 ... 14, sem uso em 11/12/2026.
    static let unused = "D5ERdEN1gsouFSs7zsq7VYJxyWP6dP28H1"
    static let firstCoinTxid = "a8c9ad77c122ab7f1af662a585c64d99e1eae42df00b6b135ff5ed85f1ed74a7"
    static let base = "sochain.test/api/v3"

    static func transport(summary: Data? = nil, utxo: Data? = nil, txs: Data? = nil) throws -> ReaderBFakeTransport {
        let transport = ReaderBFakeTransport()
        let empty = Data(#"{"status":"success","data":{"outputs":[]}}"#.utf8)
        let noTxs = Data(#"{"status":"success","data":{"transactions":[]}}"#.utf8)
        transport.on("\(base)/address_summary/DOGE/\(rich)", data: try summary ?? T.fixture("sochain-doge-summary.json"))
        transport.on("\(base)/address_summary/DOGE/\(unused)", data: try T.fixture("sochain-doge-summary-unused.json"))
        transport.on("\(base)/unspent_outputs/DOGE/\(rich)/1", data: try utxo ?? T.fixture("sochain-doge-utxo.json"))
        transport.on("\(base)/unspent_outputs/DOGE/\(rich)/2", data: empty)
        transport.on("\(base)/transactions/DOGE/\(rich)/1", data: try txs ?? T.fixture("sochain-doge-txs.json"))
        transport.on("\(base)/transactions/DOGE/\(rich)/2", data: noTxs)
        transport.on("\(base)/network_info/DOGE", data: try T.fixture("sochain-doge-network-info.json"))
        return transport
    }

    static func client(_ transport: ChainReaderTransport, chain: Chain = .dogecoin) -> UTXOProviderClient {
        UTXOProviderClient(provider: sochain, transport: transport, chain: chain)
    }

    // MARK: Respostas gravadas

    @Test("Resumo, moedas, historico e altura das respostas gravadas")
    func recorded() async throws {
        let transport = try Self.transport()
        let client = Self.client(transport)
        #expect(try await client.transactionCount(Self.rich) == 1_488)
        #expect(try await client.transactionCount(Self.unused) == 0)
        // 62.235,38467666 DOGE.
        #expect(try await client.balance(Self.rich) == 6_223_538_467_666)
        #expect(try await client.balance(Self.unused) == 0)
        #expect(try await client.tipHeight() == 6_494_121)

        let claims = try await client.unspent(Self.rich)
        #expect(claims.count == 10)
        let first = try #require(claims.first)
        #expect(first.outpoint.txid.hex == Self.firstCoinTxid && first.outpoint.vout == 0)
        #expect(first.claimedValue == 100_000_000 && first.height == 2_605_714)
        #expect(claims.contains { $0.outpoint.vout == 1 && $0.claimedValue == 360_000_000 })
        // A primeira pagina veio cheia (10): a segunda foi pedida, veio vazia, e a leitura parou ali.
        let utxoPages = transport.requests.map(\.url.path).filter { $0.contains("unspent_outputs") }
        #expect(utxoPages == ["/api/v3/unspent_outputs/DOGE/\(Self.rich)/1", "/api/v3/unspent_outputs/DOGE/\(Self.rich)/2"])

        guard case .deltas(let deltas) = try await client.history(Self.rich) else {
            Issue.record("a SoChain da o efeito por endereco")
            return
        }
        #expect(deltas.count == 10)
        let newest = try #require(deltas.first { $0.txid == "ca46963830d638857a50acfaee60191d5ee4dddfd655265d81ee80369c2a2bbd" })
        #expect(newest.received == 2_000_000 && newest.spent == 0 && newest.height == 6_477_647)
        #expect(newest.date == Date(timeIntervalSince1970: 1_795_951_329))
    }

    @Test("A SoChain so le enderecos: sem transacao crua, sem taxa, sem transmissao, sem status")
    func addressOnly() async throws {
        let backend = UTXOBackend.of(Self.sochain)
        #expect(backend == .sochain)
        #expect(backend.sharesAddressLoad && !backend.servesRawTransactions && !backend.servesFullHistory && !backend.servesFeesAndBroadcast)
        let transport = try Self.transport()
        let client = Self.client(transport)
        let txid = try #require(UTXOTxID(hex: Self.firstCoinTxid))
        await #expect(throws: UTXOProviderClient.Unsupported()) { try await client.rawTransaction(txid) }
        await #expect(throws: UTXOProviderClient.Unsupported()) { try await client.fees() }
        await #expect(throws: UTXOProviderClient.Unsupported()) { try await client.broadcast(hex: "00") }
        await #expect(throws: UTXOProviderClient.Unsupported()) { try await client.status(txid, tip: nil) }
        await #expect(throws: UTXOProviderClient.Unsupported()) { try await client.knows(txid, tip: nil) }
        #expect(transport.requests.isEmpty)
    }

    // MARK: Resposta que nao fecha

    /// Toda resposta errada lanca, e nenhuma vira "sem uso": a leitura cai no proximo provedor.
    static func expectFailure(_ transport: ReaderBFakeTransport, _ address: String = rich) async {
        let client = client(transport)
        await #expect(throws: (any Error).self) { try await client.transactionCount(address) }
        await #expect(throws: (any Error).self) { try await client.balance(address) }
    }

    @Test("Resumo: 9 casas, negativo, estouro, status fail, 429, JSON cortado e saldo sem transacao lancam")
    func summaryFailures() async throws {
        let summary = "sochain-doge-summary.json"
        await #expect(throws: ChainReaderError.malformedResponse(field: "confirmed_balance")) {
            try await Self.client(try Self.transport(summary: try T.fixture(summary, replacing: [("62235.38467666", "62235.384676661")])))
                .transactionCount(Self.rich)
        }
        await Self.expectFailure(try Self.transport(summary: try T.fixture(summary, replacing: [("\"62235.38467666", "\"-62235.38467666")])))
        await Self.expectFailure(try Self.transport(summary: try T.fixture(summary, replacing: [("62235.38467666", "999999999999.99999999")])))
        await Self.expectFailure(try Self.transport(summary: Data()))
        await #expect(throws: ChainReaderError.malformedResponse(field: "status")) {
            try await Self.client(try Self.transport(summary: try T.fixture(summary, replacing: [("\"success\"", "\"fail\"")])))
                .transactionCount(Self.rich)
        }
        // O corpo de falha de verdade (404 "Invalid address?"), mesmo vindo com 200.
        await Self.expectFailure(try Self.transport(summary: try T.fixture("sochain-doge-fail-404.json")))
        await Self.expectFailure(try Self.transport(summary: try T.fixture(summary).prefix(120)))

        let limited = try Self.transport()
        limited.on("\(Self.base)/address_summary/DOGE/\(Self.unused)", status: 429)
        await #expect(throws: HTTPClient.Failure.status(429)) { try await Self.client(limited).transactionCount(Self.unused) }

        // O endereco sem uso com a resposta mexida: falha, nunca zero.
        let unusedFile = "sochain-doge-summary-unused.json"
        for pairs in [
            [("\"success\"", "\"fail\"")], [("\"confirmed_balance\": \"0.00000000\"", "\"confirmed_balance\": \"0.000000000\"")],
            [("\"confirmed_balance\": \"0.00000000\"", "\"confirmed_balance\": \"5.00000000\"")],
            [("\"txs_total\": 0", "\"txs_total\": -1")],
        ] {
            let transport = try Self.transport()
            transport.on("\(Self.base)/address_summary/DOGE/\(Self.unused)", data: try T.fixture(unusedFile, replacing: pairs))
            await #expect(throws: (any Error).self) { try await Self.client(transport).transactionCount(Self.unused) }
        }
        // Recebimento ainda na fila de um endereco novo: conta como uso.
        let pending = try Self.transport()
        pending.on(
            "\(Self.base)/address_summary/DOGE/\(Self.unused)",
            data: try T.fixture(unusedFile, replacing: [("\"unconfirmed_balance\": \"0.00000000\"", "\"unconfirmed_balance\": \"3.00000000\"")])
        )
        #expect(try await Self.client(pending).transactionCount(Self.unused) == 1)
        #expect(try await Self.client(pending).balance(Self.unused) == 300_000_000)
    }

    @Test("Moedas: endereco ou script de outro, outra rede, 9 casas, negativo, txid fora do hex e indice negativo lancam")
    func unspentFailures() async throws {
        let file = "sochain-doge-utxo.json"
        let script = "76a914830a7420e63d76244ff7cbd1c248e94c1446325988ac"
        let cases: [[(String, String)]] = [
            [("\"address\": \"\(Self.rich)\"", "\"address\": \"D596YFweJQuHY1BbjazZYmAbt8jJPbKehC\"")],
            // O mesmo hash em P2SH: outro script, como o de outra rede ou outro tipo de endereco.
            [(script, "a914830a7420e63d76244ff7cbd1c248e94c1446325987")],
            [("\"value\": \"1.00000000\"", "\"value\": \"1.000000001\"")],
            [("\"value\": \"1.00000000\"", "\"value\": \"-1.00000000\"")],
            [("\"value\": \"1.00000000\"", "\"value\": 1.0")],
            [("\"hash\": \"a8c9ad77", "\"hash\": \"zzc9ad77")],
            [("\"hash\": \"a8c9ad77c122ab7f1af662a585c64d99e1eae42df00b6b135ff5ed85f1ed74a7\"", "\"hash\": \"a8c9ad77\"")],
            [("\"index\": 1,", "\"index\": -1,")],
            [("\"status\": \"success\"", "\"status\": \"fail\"")],
        ]
        for pairs in cases {
            let client = Self.client(try Self.transport(utxo: try T.fixture(file, replacing: pairs)))
            await #expect(throws: (any Error).self, "\(pairs)") { try await client.unspent(Self.rich) }
        }
        await #expect(throws: ChainReaderError.mismatchedResponse) {
            try await Self.client(try Self.transport(utxo: try T.fixture(file, replacing: [(script, "a914830a7420e63d76244ff7cbd1c248e94c1446325987")])))
                .unspent(Self.rich)
        }
        await #expect(throws: (any Error).self) {
            try await Self.client(try Self.transport(utxo: try T.fixture(file).prefix(300))).unspent(Self.rich)
        }
        let limited = try Self.transport()
        limited.on("\(Self.base)/unspent_outputs/DOGE/\(Self.rich)/1", status: 429)
        await #expect(throws: HTTPClient.Failure.status(429)) { try await Self.client(limited).unspent(Self.rich) }

        // Fora da Dogecoin, a SoChain nao e perguntada.
        let other = try Self.transport()
        await #expect(throws: UTXOProviderClient.Unsupported()) { try await Self.client(other, chain: .litecoin).unspent(Self.rich) }
        await #expect(throws: UTXOProviderClient.Unsupported()) { try await Self.client(other, chain: .litecoin).transactionCount(Self.rich) }
        #expect(other.requests.isEmpty)
    }

    @Test("Historico: balance_change que nao fecha, 9 casas, txid fora do hex e status fail lancam")
    func historyFailures() async throws {
        let file = "sochain-doge-txs.json"
        let cases: [[(String, String)]] = [
            [("\"balance_change\": \"0.02000000\"", "\"balance_change\": \"0.03000000\"")],
            [("\"value_received\": \"0.02000000\"", "\"value_received\": \"0.020000001\"")],
            [("\"value_sent\": \"0.00000000\",\n        \"value_received\": \"0.02000000\"", "\"value_sent\": \"-0.01000000\",\n        \"value_received\": \"0.02000000\"")],
            [("ca46963830d638857a50acfaee60191d5ee4dddfd655265d81ee80369c2a2bbd", "CA46963830D638857A50ACFAEE60191D5EE4DDDFD655265D81EE80369C2A2BBD")],
            [("ca46963830d638857a50acfaee60191d5ee4dddfd655265d81ee80369c2a2bbd", "nothex")],
            [("\"status\": \"success\"", "\"status\": \"fail\"")],
        ]
        for pairs in cases {
            let client = Self.client(try Self.transport(txs: try T.fixture(file, replacing: pairs)))
            await #expect(throws: (any Error).self, "\(pairs)") { try await client.history(Self.rich) }
        }
    }

    @Test("Paginacao com teto: o provedor que sempre diz que tem mais para em 20 paginas de moedas e 5 de historico")
    func boundedPagination() async throws {
        let transport = ReaderBFakeTransport()
        let utxo = try T.fixture("sochain-doge-utxo.json")
        let txs = try T.fixture("sochain-doge-txs.json")
        transport.onPrefix("\(Self.base)/unspent_outputs/DOGE/\(Self.rich)/") { _, _ in utxo }
        transport.onPrefix("\(Self.base)/transactions/DOGE/\(Self.rich)/") { _, _ in txs }
        let client = Self.client(transport)
        // A mesma pagina repetida: as moedas repetidas contam uma vez.
        #expect(try await client.unspent(Self.rich).count == 10)
        #expect(transport.requests.count == UTXOProviderClient.soChainUnspentPages)
        #expect(transport.requests.last?.url.lastPathComponent == "20")
        guard case .deltas(let deltas) = try await client.history(Self.rich) else { throw ChainReaderError.mismatchedResponse }
        #expect(deltas.count == 10)
        #expect(transport.requests.count == UTXOProviderClient.soChainUnspentPages + UTXOProviderClient.soChainHistoryPages)
    }

    @Test("Moeda em texto decimal: inteiro exato, sem ponto flutuante, ate 8 casas e dentro de 64 bits")
    func coinUnits() throws {
        #expect(try UTXOProviderClient.coinUnits("0.00000001", field: "x") == 1)
        #expect(try UTXOProviderClient.coinUnits("1", field: "x") == 100_000_000)
        #expect(try UTXOProviderClient.coinUnits("1.5", field: "x") == 150_000_000)
        #expect(try UTXOProviderClient.coinUnits("62235.38467666", field: "x") == 6_223_538_467_666)
        #expect(try UTXOProviderClient.coinUnits("184467440737.09551615", field: "x") == UInt64.max)
        for bad in ["184467440737.09551616", "1.000000001", "-1", "+1", " 1", "1.", ".5", "1e8", "0x10", "1,5", "", "NaN"] {
            #expect(throws: ChainReaderError.malformedResponse(field: "x"), "\(bad)") { try UTXOProviderClient.coinUnits(bad, field: "x") }
        }
        #expect(try UTXOProviderClient.signedCoinUnits("-0.5", field: "x") == -50_000_000)
        #expect(throws: ChainReaderError.malformedResponse(field: "x")) { try UTXOProviderClient.signedCoinUnits("--1", field: "x") }
        #expect(throws: ChainReaderError.malformedResponse(field: "x")) { try UTXOProviderClient.signedCoinUnits("92233720368.54775808", field: "x") }
    }

    // MARK: No leitor

    @Test("Leitor: a Dogecoin e Bitcore, SoChain, Blockcypher e Blockchair; os dois primeiros repartem os enderecos")
    func readerOrder() async throws {
        #expect(UTXOReader.providers(for: .dogecoin).map(\.name) == ["bitcore", "sochain", "blockcypher", "blockchair"])
        #expect(UTXOReader.providers(for: .dogecoin).map { UTXOBackend.of($0).sharesAddressLoad } == [true, true, false, false])
        #expect(Set(UTXOReader.providers(for: .dogecoin).prefix(2).map(\.operatorName)).count == 2)
        #expect(Endpoints.dogecoin[1].baseURL.absoluteString == "https://sochain.com/api/v3")
        #expect(AllowedHosts.all.contains("sochain.com"))
        #expect(Endpoints.utxoPacing["sochain.com"] != nil)

        // Saldo de dois enderecos: o indice 0 vai a Bitcore e o 1 a SoChain, cada um a um dono.
        let transport = try Self.transport()
        transport.on("bc.test/api/DOGE/mainnet/address/\(Self.unused)/balance", data: Data(#"{"confirmed":0,"unconfirmed":0,"balance":0}"#.utf8))
        let reader = try UTXOReader(
            chain: .dogecoin, transport: transport, providers: [Self.bitcore, Self.sochain, Self.blockcypher, Self.blockchair]
        )
        #expect(try await reader.balance(addresses: [Self.unused, Self.rich]) == 6_223_538_467_666)
        #expect(transport.requests.filter { $0.url.host == "bc.test" }.map(\.url.path) == ["/api/DOGE/mainnet/address/\(Self.unused)/balance"])
        #expect(transport.requests.filter { $0.url.host == "sochain.test" }.map(\.url.path) == ["/api/v3/address_summary/DOGE/\(Self.rich)"])
    }

    @Test("Leitor: a SoChain que falha (status fail ou 429) nunca diz 'sem uso'; o endereco vai ao seguinte ou a leitura lanca")
    func readerNeverUnusedOnFailure() async throws {
        let failing = try Self.transport()
        failing.on("\(Self.base)/address_summary/DOGE/\(Self.unused)", data: try T.fixture("sochain-doge-fail-404.json"))
        let alone = try UTXOReader(chain: .dogecoin, transport: failing, providers: [Self.sochain])
        await #expect(throws: (any Error).self) { try await alone.isUsed(Self.unused) }
        await #expect(throws: (any Error).self) { try await alone.usageProbe(address: Self.unused, hedge: nil) }

        // Com a Bitcore atras, o endereco vai a ela e a resposta e a dela.
        failing.on("bc.test/api/DOGE/mainnet/address/\(Self.unused)", data: Data("[]".utf8))
        let both = try UTXOReader(chain: .dogecoin, transport: failing, providers: [Self.sochain, Self.bitcore])
        #expect(try await both.isUsed(Self.unused) == false)
        #expect(failing.requests.contains { $0.url.host == "bc.test" })
    }

    @Test("Leitor: a SoChain fica fora da taxa e da transmissao, e o status nem a pergunta")
    func readerSkipsFeesBroadcastStatus() async throws {
        let transport = try Self.transport()
        for blocks in [2, 6, 12] {
            transport.on("bc.test/api/DOGE/mainnet/fee/\(blocks)", data: try T.fixture("bitcore-doge-fee-\(blocks).json"))
        }
        transport.on("cy.test/v1/doge/main", data: Data(
            #"{"height":6494121,"high_fee_per_kb":50648143,"medium_fee_per_kb":1002434,"low_fee_per_kb":1002434}"#.utf8
        ))
        let providers = [Self.bitcore, Self.sochain, Self.blockcypher, Self.blockchair]
        let reader = try UTXOReader(chain: .dogecoin, transport: transport, providers: providers)
        let fees = try await reader.feeLevels()
        #expect(fees.sources == ["bitcore", "blockcypher"])
        #expect(!transport.requests.contains { $0.url.host == "sochain.test" || $0.url.host == "ch.test" })

        let hex = try T.text("esplora-tx-hex.txt")
        let signed = SignedTransaction(chainID: Chain.dogecoin.id, raw: try #require(Hex.decode(hex)), encoded: hex, id: T.fundedTxid)
        let sending = ReaderBFakeTransport()
        sending.on("bc.test/api/DOGE/mainnet/tx/send", data: Data("{\"txid\":\"\(T.fundedTxid)\"}".utf8))
        sending.on("cy.test/v1/doge/main/txs/push", data: Data("{\"tx\":{\"hash\":\"\(T.fundedTxid)\"}}".utf8))
        sending.on("ch.test/dogecoin/push/transaction", data: Data("{\"data\":{\"transaction_hash\":\"\(T.fundedTxid)\"}}".utf8))
        let sender = try UTXOReader(chain: .dogecoin, transport: sending, providers: providers)
        let receipt = try await sender.broadcast(signed)
        #expect(Set(receipt.acceptedBy) == ["bitcore", "blockcypher", "blockchair"])
        #expect(receipt.rejectedBy.isEmpty)
        #expect(!sending.requests.contains { $0.url.host == "sochain.test" })

        // Status: a Bitcore e a Blockcypher respondem; a SoChain nao recebe o txid.
        let txid = "4f71c71caa8c51b3cc6cb235d31e3c4266eba87b86db4a12767b8ffe566f0324"
        let watching = try Self.transport()
        watching.on("bc.test/api/DOGE/mainnet/tx/\(txid)", data: try T.fixture("bitcore-doge-tx.json"))
        watching.on("cy.test/v1/doge/main/txs/\(txid)", data: Data(#"{"hash":"\#(txid)","block_height":6401300,"confirmations":141}"#.utf8))
        let watcher = try UTXOReader(chain: .dogecoin, transport: watching, providers: providers)
        guard case .confirmed(let height, _) = try await watcher.status(txid: txid) else {
            Issue.record("Bitcore e Blockcypher confirmam")
            return
        }
        #expect(height == 6_401_300)
        #expect(!watching.requests.contains { $0.url.host == "sochain.test" && !$0.url.path.contains("network_info") })
    }

    @Test("Leitor: a moeda da SoChain e provada pelo hex de outro provedor, conferido pelo txid e pelo script")
    func readerCoinProvedElsewhere() async throws {
        let transport = try Self.transport()
        let page = try JSONSerialization.jsonObject(with: try T.fixture("sochain-doge-utxo.json")) as? [String: Any]
        let outputs = (page?["data"] as? [String: Any])?["outputs"] as? [[String: Any]]
        transport.on("cy.test/v1/doge/main", data: Data(
            #"{"height":6494121,"high_fee_per_kb":50648143,"medium_fee_per_kb":1002434,"low_fee_per_kb":1002434}"#.utf8
        ))
        // A Blockcypher de mentira entrega o hex gravado de cada uma das 10 moedas.
        for output in try #require(outputs) {
            let txid = try #require(output["hash"] as? String), hex = try #require(output["tx_hex"] as? String)
            let height = try #require(output["block"] as? Int)
            transport.on("cy.test/v1/doge/main/txs/\(txid)", data: Data(
                #"{"hash":"\#(txid)","block_height":\#(height),"confirmations":1,"hex":"\#(hex)"}"#.utf8
            ))
        }
        let script = try UTXOScript.scriptPubKey(for: Self.rich, chain: .dogecoin)
        let key = try #require(Hex.decode("03f176840d250f67afc1f9de7c461de2adf681e533cadb26dea58b37939ff5adf0"))
        let h = DerivationPath.hardened
        let owner = UTXODerivedAddress(
            address: Self.rich, path: DerivationPath(components: [h(44), h(3), h(0), 0, 1]), publicKey: key,
            scriptPubKey: script, isChange: false, index: 1
        )
        let reader = try UTXOReader(chain: .dogecoin, transport: transport, providers: [Self.sochain, Self.blockcypher])
        let reading = try await reader.coins(for: [owner])
        #expect(reading.coins.count == 10 && reading.rejected.isEmpty, "\(reading.rejected)")
        let coin = try #require(reading.coins.first { $0.outpoint.txid.hex == Self.firstCoinTxid })
        #expect(reading.values[coin.outpoint] == 100_000_000)
        #expect(coin.confirmations == 6_494_121 - 2_605_714 + 1)
        // 10 + 12,5 + 2 + 3,6 + 200 + 33 + 9 + 20 + 2 + 1 DOGE.
        #expect(reading.values.values.reduce(0, +) == 29_310_000_000)
        // A SoChain nunca e perguntada pela transacao crua.
        #expect(!transport.requests.contains { $0.url.host == "sochain.test" && $0.url.path.contains("/transaction/") })
    }
}
