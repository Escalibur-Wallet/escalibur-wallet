import EscaliburChains
import EscaliburCore
import Foundation

// Os formatos de API que as redes UTXO usam, atras de uma interface so.
//
// - Esplora (mempool.space, blockstream.info, mempool.emzy.de, litecoinspace.org):
//   a API completa, com transacao crua, historico por endereco e transmissao em texto.
// - Blockbook (o indexador da Trezor, na instancia da Atomic Wallet para Litecoin; a da
//   Dogecoin saiu do ar em 10/12/2026): tambem completa. Saldo, contagem e moedas por endereco, a transacao com
//   o hex inteiro, historico com entradas e saidas, taxa do no (`estimatesmartfee`) e
//   transmissao. Valores em texto decimal, em satoshis.
// - Bitcore (api.bitcore.io, da BitPay, Litecoin e Dogecoin): moedas por endereco,
//   saldo, altura, taxa do no e transmissao. Nao entrega a transacao crua: as moedas
//   dela sao conferidas pelo hex de outro provedor, e o historico sai como efeito por
//   endereco, sem data.
// - SoChain v3 (sochain.com, da Block.io, so Dogecoin; sem chave, 2.500 pedidos por dia por
//   IP): resumo do endereco, historico como efeito por endereco, moedas e altura. Nao
//   transmite (o `broadcast_transaction` saiu da v3), nao da taxa que o leitor use e nao
//   entra na transacao crua nem no status: so le enderecos, como o Bitcore. Valores em
//   texto decimal de moeda inteira ("12.50000000"), convertidos sem ponto flutuante.
// - Blockcypher (Dogecoin e Litecoin): referencias por endereco, transacao crua com
//   `includeHex`, taxa em tres niveis por kB. Sem chave: 3 por segundo e 100 por hora.
// - Blockchair (Dogecoin e Litecoin): painel por endereco, transacao crua, taxa sugerida
//   unica. Sem chave o limite por IP e baixo e o bloqueio temporario (HTTP 430) e comum.
//   Blockcypher e Blockchair ficam por ultimo na ordem.
//
// Cada metodo devolve dado bruto do provedor, ja com o formato conferido. Quem decide
// o que vale (txid contra os bytes, script contra a chave derivada) e o UTXOReader.

enum UTXOBackend: Equatable, Sendable {
    /// `blockstream` so muda a fonte de taxa (`/fee-estimates` em vez de `/v1/fees`).
    case esplora(blockstream: Bool)
    case blockbook
    case bitcore
    case sochain
    case blockcypher
    case blockchair

    static func of(_ provider: ProviderPool.Provider) -> UTXOBackend {
        switch provider.name {
        case "blockcypher": return .blockcypher
        case "blockchair": return .blockchair
        case "blockstream": return .esplora(blockstream: true)
        case "atomic": return .blockbook
        case "bitcore": return .bitcore
        case "sochain": return .sochain
        default: return .esplora(blockstream: false)
        }
    }

    /// Entrega a transacao crua inteira, que prova o valor de cada moeda pelo txid. A SoChain
    /// manda o hex junto de cada moeda, mas a transacao por txid nao foi conferida: fica de fora.
    var servesRawTransactions: Bool { self != .bitcore && self != .sochain }

    /// Historico com a transacao inteira (entradas e saidas), nao so o efeito.
    var servesFullHistory: Bool {
        switch self {
        case .esplora, .blockbook: return true
        case .bitcore, .sochain, .blockcypher, .blockchair: return false
        }
    }

    /// Cota folgada sem chave: pode receber parte dos enderecos de cada leitura.
    /// Blockcypher e Blockchair so entram quando os outros falham. A SoChain (2.500 por dia
    /// por IP) reparte a Dogecoin com o Bitcore: cada dono ve so parte dos enderecos.
    var sharesAddressLoad: Bool {
        switch self {
        case .esplora, .blockbook, .bitcore, .sochain: return true
        case .blockcypher, .blockchair: return false
        }
    }

    /// Transmite e da taxa. A SoChain v3 nao transmite mais, e a taxa dela nao e a do no:
    /// fica fora das duas listas (`UTXOReader.feeLevels`, `UTXOReader.broadcast`).
    var servesFeesAndBroadcast: Bool { self != .sochain }
}

/// Uma moeda como o provedor anuncia: so a pista de onde procurar. O valor anunciado
/// serve para comparar com o conferido, nunca para gastar.
struct UTXOUnspentClaim: Sendable, Equatable {
    let outpoint: UTXOOutpoint
    let claimedValue: UInt64
    /// nil: na mempool.
    let height: UInt32?
}

/// Taxa de uma fonte. `levels` nil quando a fonte so da um numero (Blockchair).
struct UTXOFeeQuote: Sendable, Equatable {
    let source: String
    let fastest: UTXOFeeRate
    let levels: (slow: UTXOFeeRate, normal: UTXOFeeRate, fast: UTXOFeeRate)?

    static func == (a: UTXOFeeQuote, b: UTXOFeeQuote) -> Bool {
        a.source == b.source && a.fastest == b.fastest && a.levels?.slow == b.levels?.slow
            && a.levels?.normal == b.levels?.normal && a.levels?.fast == b.levels?.fast
    }
}

/// Uma pagina de historico de um endereco.
enum UTXOHistoryPage: Sendable {
    /// Esplora: a transacao inteira, com o `prevout` de cada entrada.
    case full([EsploraTransaction])
    /// Blockcypher e Blockchair: o efeito da transacao neste endereco.
    case deltas([UTXOAddressDelta])
}

struct UTXOAddressDelta: Sendable, Equatable {
    let txid: String
    let height: UInt32?
    let date: Date?
    let received: UInt64
    let spent: UInt64
}

// MARK: Esplora

/// O caminho de Merkle de uma transacao (`/tx/{txid}/merkle-proof`).
struct EsploraMerkleProof: Decodable, Sendable {
    let blockHeight: UInt32
    let merkle: [String]
    let pos: UInt32

    enum CodingKeys: String, CodingKey {
        case blockHeight = "block_height"
        case merkle, pos
    }
}

struct EsploraStatus: Decodable, Sendable, Equatable {
    let confirmed: Bool
    let blockHeight: UInt32?
    let blockTime: UInt64?

    enum CodingKeys: String, CodingKey {
        case confirmed
        case blockHeight = "block_height"
        case blockTime = "block_time"
    }

    init(confirmed: Bool, blockHeight: UInt32?, blockTime: UInt64?) {
        self.confirmed = confirmed && blockHeight != nil
        self.blockHeight = blockHeight
        self.blockTime = blockTime
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        confirmed = try c.decode(Bool.self, forKey: .confirmed)
        blockHeight = try c.decodeIfPresent(UInt32.self, forKey: .blockHeight)
        blockTime = try c.decodeIfPresent(UInt64.self, forKey: .blockTime)
        // Confirmada sem altura nao e confirmada.
        if confirmed, blockHeight == nil {
            throw DecodingError.keyNotFound(CodingKeys.blockHeight, .init(codingPath: c.codingPath, debugDescription: ""))
        }
    }
}

struct EsploraAddress: Decodable, Sendable {
    struct Stats: Decodable, Sendable {
        let txCount: UInt64
        let fundedTxoSum: UInt64?
        let spentTxoSum: UInt64?
        enum CodingKeys: String, CodingKey {
            case txCount = "tx_count"
            case fundedTxoSum = "funded_txo_sum"
            case spentTxoSum = "spent_txo_sum"
        }
    }

    let address: String
    let chainStats: Stats
    let mempoolStats: Stats

    enum CodingKeys: String, CodingKey {
        case address
        case chainStats = "chain_stats"
        case mempoolStats = "mempool_stats"
    }
}

struct EsploraUnspent: Decodable, Sendable {
    let txid: String
    let vout: UInt32
    let value: UInt64
    let status: EsploraStatus
}

struct EsploraTransaction: Decodable, Sendable {
    struct Output: Decodable, Sendable {
        let scriptpubkey: String
        let scriptpubkeyAddress: String?
        let value: UInt64
        enum CodingKeys: String, CodingKey {
            case scriptpubkey, value
            case scriptpubkeyAddress = "scriptpubkey_address"
        }
    }

    struct Input: Decodable, Sendable {
        let prevout: Output?
        let isCoinbase: Bool
        enum CodingKeys: String, CodingKey {
            case prevout
            case isCoinbase = "is_coinbase"
        }
    }

    let txid: String
    let vin: [Input]
    let vout: [Output]
    let fee: UInt64
    let status: EsploraStatus
}

struct EsploraMempoolFees: Decodable, Sendable {
    let fastestFee: Double
    let halfHourFee: Double
    let hourFee: Double
}

// MARK: Blockcypher

struct BlockcypherRef: Decodable, Sendable {
    let txHash: String
    let blockHeight: Int64
    let txInputN: Int64
    let txOutputN: Int64
    let value: UInt64
    let confirmed: String?
    let received: String?

    enum CodingKeys: String, CodingKey {
        case value, confirmed, received
        case txHash = "tx_hash"
        case blockHeight = "block_height"
        case txInputN = "tx_input_n"
        case txOutputN = "tx_output_n"
    }
}

struct BlockcypherAddress: Decodable, Sendable {
    let address: String
    let finalNTx: UInt64
    let txrefs: [BlockcypherRef]?
    let unconfirmedTxrefs: [BlockcypherRef]?

    enum CodingKeys: String, CodingKey {
        case address, txrefs
        case finalNTx = "final_n_tx"
        case unconfirmedTxrefs = "unconfirmed_txrefs"
    }
}

struct BlockcypherTransaction: Decodable, Sendable {
    let hash: String
    let blockHeight: Int64
    let confirmations: UInt64
    let hex: String?

    enum CodingKeys: String, CodingKey {
        case hash, confirmations, hex
        case blockHeight = "block_height"
    }
}

struct BlockcypherChain: Decodable, Sendable {
    let height: UInt32
    let highFeePerKb: UInt64
    let mediumFeePerKb: UInt64
    let lowFeePerKb: UInt64

    enum CodingKeys: String, CodingKey {
        case height
        case highFeePerKb = "high_fee_per_kb"
        case mediumFeePerKb = "medium_fee_per_kb"
        case lowFeePerKb = "low_fee_per_kb"
    }
}

struct BlockcypherPush: Decodable, Sendable {
    struct Tx: Decodable, Sendable { let hash: String }
    let tx: Tx
}

// MARK: Blockchair

struct BlockchairAddressDashboard: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        struct Summary: Decodable, Sendable {
            let transactionCount: UInt64
            let balance: Int64?
            enum CodingKeys: String, CodingKey {
                case balance
                case transactionCount = "transaction_count"
            }
        }
        struct Transaction: Decodable, Sendable {
            let blockId: Int64
            let hash: String
            let time: String
            let balanceChange: Int64
            enum CodingKeys: String, CodingKey {
                case hash, time
                case blockId = "block_id"
                case balanceChange = "balance_change"
            }
        }
        struct Unspent: Decodable, Sendable {
            let blockId: Int64
            let transactionHash: String
            let index: UInt32
            let value: UInt64
            enum CodingKeys: String, CodingKey {
                case index, value
                case blockId = "block_id"
                case transactionHash = "transaction_hash"
            }
        }

        let address: Summary
        let transactions: [Transaction]
        let utxo: [Unspent]
    }

    let data: [String: Entry]
}

struct BlockchairRaw: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        let rawTransaction: String
        enum CodingKeys: String, CodingKey { case rawTransaction = "raw_transaction" }
    }
    let data: [String: Entry]
}

struct BlockchairTransactionDashboard: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        struct Transaction: Decodable, Sendable {
            let blockId: Int64
            enum CodingKeys: String, CodingKey { case blockId = "block_id" }
        }
        let transaction: Transaction
    }

    /// `nil` quando o provedor responde `"data": []` (transacao desconhecida).
    let data: [String: Entry]?

    enum CodingKeys: String, CodingKey { case data }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let empty = try? c.decode([Int].self, forKey: .data), empty.isEmpty {
            data = nil
        } else {
            data = try c.decode([String: Entry].self, forKey: .data)
        }
    }
}

struct BlockchairStats: Decodable, Sendable {
    struct Data: Decodable, Sendable {
        let bestBlockHeight: UInt32
        let suggestedTransactionFeePerByteSat: UInt64
        enum CodingKeys: String, CodingKey {
            case bestBlockHeight = "best_block_height"
            case suggestedTransactionFeePerByteSat = "suggested_transaction_fee_per_byte_sat"
        }
    }
    let data: Data
}

struct BlockchairPush: Decodable, Sendable {
    struct Data: Decodable, Sendable {
        let transactionHash: String
        enum CodingKeys: String, CodingKey { case transactionHash = "transaction_hash" }
    }
    let data: Data
}

// MARK: Blockbook

struct BlockbookStatus: Decodable, Sendable {
    struct Info: Decodable, Sendable { let bestHeight: UInt32 }
    let blockbook: Info
}

/// `GET /api/v2/address/{a}?details=basic`. `unconfirmedBalance` some quando e zero, e
/// pode ser negativo (gasto na mempool).
struct BlockbookAddress: Decodable, Sendable {
    let address: String
    let balance: String
    let unconfirmedBalance: String?
    let txs: UInt64
    let unconfirmedTxs: UInt64?
}

/// `GET /api/v2/utxo/{a}`: sem `height` quando ainda na mempool.
struct BlockbookUnspent: Decodable, Sendable {
    let txid: String
    let vout: UInt32
    let value: String
    let height: UInt32?
    let confirmations: UInt64
}

struct BlockbookTransaction: Decodable, Sendable {
    struct Input: Decodable, Sendable {
        let addresses: [String]?
        let isAddress: Bool?
        let value: String?
    }
    struct Output: Decodable, Sendable {
        let value: String
        let n: UInt32
        let hex: String?
        let addresses: [String]?
        let isAddress: Bool?
    }
    let txid: String
    let vin: [Input]
    let vout: [Output]
    /// -1 na mempool.
    let blockHeight: Int64
    let confirmations: UInt64
    let blockTime: UInt64?
    let fees: String?
    let hex: String?
}

struct BlockbookAddressTransactions: Decodable, Sendable {
    let address: String
    let transactions: [BlockbookTransaction]?
}

/// `estimatefee` e `sendtx`: um texto em `result`.
struct BlockbookResult: Decodable, Sendable { let result: String }

// MARK: Bitcore

/// Uma moeda no Bitcore: criada em `mintTxid` (altura -1 na mempool) e gasta em
/// `spentTxid` (vazio quando nao gasta; altura -2 nao gasta, -1 gasto na mempool).
struct BitcoreCoin: Decodable, Sendable {
    let mintTxid: String
    let mintIndex: UInt32
    let mintHeight: Int64
    let spentTxid: String
    let spentHeight: Int64
    let address: String
    let value: UInt64
}

struct BitcoreBalance: Decodable, Sendable {
    let confirmed: Int64
    let unconfirmed: Int64
    let balance: Int64
}

struct BitcoreBlock: Decodable, Sendable { let height: UInt64 }

/// Moeda da rede por kB; -1 quando o no nao tem estimativa.
struct BitcoreFee: Decodable, Sendable { let feerate: Double }

struct BitcoreTransaction: Decodable, Sendable {
    let txid: String
    /// -1 na mempool.
    let blockHeight: Int64
}

struct BitcoreSent: Decodable, Sendable { let txid: String }

// MARK: SoChain

/// O envelope da SoChain v3: `{"status":"success","data":{...}}`. Qualquer outro `status`
/// ("fail", com `data.error_message`) e falha, nunca dado: um endereco que a SoChain nao
/// soube ler nao vira "sem uso".
struct SoChainResponse<Payload: Decodable & Sendable>: Decodable, Sendable {
    let data: Payload

    enum CodingKeys: String, CodingKey { case status, data }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(String.self, forKey: .status) == "success" else {
            throw DecodingError.dataCorruptedError(forKey: .status, in: c, debugDescription: "")
        }
        data = try c.decode(Payload.self, forKey: .data)
    }
}

/// `GET address_summary/DOGE/{a}`. Nao ecoa o endereco nem a rede. Valores em moeda inteira,
/// em texto; `unconfirmed_balance` pode ser negativo (gasto na mempool).
struct SoChainAddressSummary: Decodable, Sendable {
    let txsSent: UInt64
    let txsReceived: UInt64
    let txsTotal: UInt64
    let confirmedBalance: String
    let unconfirmedBalance: String

    enum CodingKeys: String, CodingKey {
        case txsSent = "txs_sent"
        case txsReceived = "txs_received"
        case txsTotal = "txs_total"
        case confirmedBalance = "confirmed_balance"
        case unconfirmedBalance = "unconfirmed_balance"
    }
}

/// `GET transactions/DOGE/{a}/{pagina}`: 10 por pagina, da mais nova para a mais velha, sem
/// ecoar o endereco. `block` nulo ou ausente: na mempool (nao visto ao vivo, tratado assim).
struct SoChainTransactionsPage: Decodable, Sendable {
    struct Transaction: Decodable, Sendable {
        let hash: String
        let valueSent: String
        let valueReceived: String
        let balanceChange: String
        let time: UInt64?
        let block: Int64?

        enum CodingKeys: String, CodingKey {
            case hash, time, block
            case valueSent = "value_sent"
            case valueReceived = "value_received"
            case balanceChange = "balance_change"
        }
    }
    let transactions: [Transaction]
}

/// `GET unspent_outputs/DOGE/{a}/{pagina}`: 10 por pagina, cada moeda com o endereco e o
/// script (conferidos contra o pedido) e o hex da transacao (nao usado: a prova do valor vem
/// de outro provedor, pelo txid).
struct SoChainUnspentPage: Decodable, Sendable {
    struct Output: Decodable, Sendable {
        let hash: String
        let index: Int64
        let script: String
        let address: String
        let value: String
        let block: Int64?
    }
    let outputs: [Output]
}

/// `GET network_info/DOGE`: so a altura e lida.
struct SoChainNetworkInfo: Decodable, Sendable {
    let blockCount: UInt64
    enum CodingKeys: String, CodingKey { case blockCount = "block_count" }
}

// MARK: Cliente de um provedor

/// Um provedor UTXO, falando o dialeto dele.
struct UTXOProviderClient: Sendable {
    let provider: ProviderPool.Provider
    let transport: ChainReaderTransport
    /// A rede: o Blockbook da o endereco das entradas, e o script sai dele aqui.
    var chain: Chain = .bitcoin

    var backend: UTXOBackend { UTXOBackend.of(provider) }

    /// O provedor nao serve esta operacao (Bitcore nao entrega transacao crua). Nao e
    /// falha do provedor: quem chama pula para o proximo sem tirar ponto dele.
    struct Unsupported: Error, Equatable {}

    private func url(_ path: String, _ query: [URLQueryItem] = []) throws -> URL {
        try ReaderURL.make(provider.baseURL, path, query: query)
    }

    private func get<T: Decodable>(_ type: T.Type, _ path: String, _ query: [URLQueryItem] = []) async throws -> T {
        try ReaderDecode.json(T.self, from: try await transport.fetch(try url(path, query)))
    }

    /// Valor em satoshis em texto decimal (Blockbook), so digitos.
    static func sats(_ text: String, field: String) throws -> UInt64 {
        try ReaderDecode.unsigned(text, field: field)
    }

    /// Valor com sinal em texto decimal (`unconfirmedBalance` do Blockbook).
    static func signedSats(_ text: String, field: String) throws -> Int64 {
        let negative = text.hasPrefix("-")
        let magnitude = try ReaderDecode.unsigned(negative ? String(text.dropFirst()) : text, field: field)
        guard magnitude <= UInt64(Int64.max) else { throw ChainReaderError.malformedResponse(field: field) }
        return negative ? -Int64(magnitude) : Int64(magnitude)
    }

    /// Moeda inteira em texto ("12.50000000", SoChain) para a menor unidade (8 casas), so
    /// com texto e inteiro: sem sinal, sem expoente, no maximo 8 casas e dentro de 64 bits.
    static func coinUnits(_ text: String, field: String) throws -> UInt64 {
        let value = try DecimalUnits.parse(text, decimals: 8, field: field)
        guard let units = UInt64(value.decimalString) else { throw ChainReaderError.malformedResponse(field: field) }
        return units
    }

    /// O mesmo com sinal (`unconfirmed_balance` e `balance_change` da SoChain).
    static func signedCoinUnits(_ text: String, field: String) throws -> Int64 {
        let negative = text.hasPrefix("-")
        let magnitude = try coinUnits(negative ? String(text.dropFirst()) : text, field: field)
        guard magnitude <= UInt64(Int64.max) else { throw ChainReaderError.malformedResponse(field: field) }
        return negative ? -Int64(magnitude) : Int64(magnitude)
    }

    // MARK: SoChain

    /// Itens por pagina da SoChain v3 (medido em 11/12/2026: 10 em `transactions` e em
    /// `unspent_outputs`, e a pagina depois da ultima vem vazia).
    static let soChainPageSize = 10
    /// Paginas de moedas por endereco: 200 moedas, o mesmo teto da Blockcypher (`limit=200`).
    /// Um provedor que diz "tem mais" para sempre para aqui, como os outros param no `limit`.
    static let soChainUnspentPages = 20
    /// Paginas de historico por endereco: 50 transacoes, o mesmo da Blockcypher e da Blockchair.
    static let soChainHistoryPages = 5

    /// O codigo da rede no caminho. So a Dogecoin esta conferida; outra rede nao pergunta.
    private func soChainNetwork() throws -> String {
        guard chain == .dogecoin else { throw Unsupported() }
        return "DOGE"
    }

    private func soChain<P: Decodable & Sendable>(_ type: P.Type, _ path: String) async throws -> P {
        try await get(SoChainResponse<P>.self, path).data
    }

    private func soChainSummary(_ address: String) async throws -> SoChainAddressSummary {
        try await soChain(SoChainAddressSummary.self, "address_summary/\(try soChainNetwork())/\(address)")
    }

    /// As moedas, pagina a pagina ate uma incompleta, no maximo `soChainUnspentPages`. Cada uma
    /// tem de ser do endereco pedido, com o script dele (o script so fecha na rede certa).
    private func soChainUnspent(_ address: String) async throws -> [UTXOUnspentClaim] {
        let network = try soChainNetwork()
        let script = Hex.encode(try UTXOScript.scriptPubKey(for: address, chain: chain))
        var claims: [UTXOUnspentClaim] = []
        var seen = Set<UTXOOutpoint>()
        for page in 1...Self.soChainUnspentPages {
            let outputs = try await soChain(SoChainUnspentPage.self, "unspent_outputs/\(network)/\(address)/\(page)").outputs
            for output in outputs {
                guard output.address == address, output.script.lowercased() == script else { throw ChainReaderError.mismatchedResponse }
                guard output.index >= 0, output.index <= Int64(UInt32.max) else {
                    throw ChainReaderError.malformedResponse(field: "outputs.index")
                }
                let outpoint = UTXOOutpoint(txid: try ReaderDecode.txid(output.hash, field: "outputs.hash"), vout: UInt32(output.index))
                let value = try Self.coinUnits(output.value, field: "outputs.value")
                let height = try output.block.flatMap { try Self.height($0) }
                // A mesma moeda em duas paginas (chegou bloco no meio da leitura) conta uma vez.
                guard seen.insert(outpoint).inserted else { continue }
                claims.append(UTXOUnspentClaim(outpoint: outpoint, claimedValue: value, height: height))
            }
            if outputs.count < Self.soChainPageSize { break }
        }
        return claims
    }

    /// O efeito de cada transacao no endereco, pagina a pagina ate uma incompleta, no maximo
    /// `soChainHistoryPages`. `balance_change` tem de ser o recebido menos o enviado.
    private func soChainHistory(_ address: String) async throws -> [UTXOAddressDelta] {
        let network = try soChainNetwork()
        var deltas: [UTXOAddressDelta] = []
        var seen = Set<String>()
        for page in 1...Self.soChainHistoryPages {
            let transactions = try await soChain(SoChainTransactionsPage.self, "transactions/\(network)/\(address)/\(page)").transactions
            for tx in transactions {
                _ = try ReaderDecode.txid(tx.hash, field: "transactions.hash")
                let received = try Self.coinUnits(tx.valueReceived, field: "transactions.value_received")
                let sent = try Self.coinUnits(tx.valueSent, field: "transactions.value_sent")
                let change = try Self.signedCoinUnits(tx.balanceChange, field: "transactions.balance_change")
                guard received <= UInt64(Int64.max), sent <= UInt64(Int64.max),
                      Int64(received) - Int64(sent) == change
                else { throw ChainReaderError.malformedResponse(field: "transactions.balance_change") }
                let height = try tx.block.flatMap { try Self.height($0) }
                guard seen.insert(tx.hash).inserted else { continue }
                deltas.append(UTXOAddressDelta(
                    txid: tx.hash, height: height, date: tx.time.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                    received: received, spent: sent
                ))
            }
            if transactions.count < Self.soChainPageSize { break }
        }
        return deltas
    }

    // MARK: Historico por endereco

    /// Quantas transacoes o endereco tem (confirmadas e na mempool). So o numero:
    /// e o que a varredura por gap limit precisa. No Bitcore e o numero de moedas
    /// (ate 1): basta para dizer se o endereco ja foi usado.
    func transactionCount(_ address: String) async throws -> UInt64 {
        switch backend {
        case .esplora:
            let info = try await get(EsploraAddress.self, "address/\(address)")
            guard info.address == address else { throw ChainReaderError.mismatchedResponse }
            return try Self.sum(info.chainStats.txCount, info.mempoolStats.txCount, field: "tx_count")
        case .blockbook:
            let info = try await blockbookAddress(address)
            return try Self.sum(info.txs, info.unconfirmedTxs ?? 0, field: "txs")
        case .bitcore:
            let coins = try await get([BitcoreCoin].self, "address/\(address)", [URLQueryItem(name: "limit", value: "1")])
            guard coins.allSatisfy({ $0.address == address }) else { throw ChainReaderError.mismatchedResponse }
            return UInt64(coins.count)
        case .sochain:
            // `txs_total` pode nao contar a mempool (nao conferido ao vivo): o recebimento ainda
            // na fila de um endereco novo aparece so no `unconfirmed_balance`, e conta como uso.
            let summary = try await soChainSummary(address)
            let confirmed = try Self.coinUnits(summary.confirmedBalance, field: "confirmed_balance")
            let unconfirmed = try Self.signedCoinUnits(summary.unconfirmedBalance, field: "unconfirmed_balance")
            let count = max(summary.txsTotal, summary.txsSent, summary.txsReceived)
            if count > 0 { return count }
            // Saldo confirmado sem nenhuma transacao nao fecha: resposta malformada, nunca "sem uso".
            guard confirmed == 0 else { throw ChainReaderError.malformedResponse(field: "txs_total") }
            return unconfirmed != 0 ? 1 : 0
        case .blockcypher:
            let info = try await get(BlockcypherAddress.self, "addrs/\(address)", [URLQueryItem(name: "limit", value: "1")])
            guard info.address == address else { throw ChainReaderError.mismatchedResponse }
            return info.finalNTx
        case .blockchair:
            let entry = try await blockchairAddress(address, transactions: 1, unspent: 1)
            return entry.address.transactionCount
        }
    }

    private func blockbookAddress(_ address: String) async throws -> BlockbookAddress {
        let info = try await get(BlockbookAddress.self, "address/\(address)", [URLQueryItem(name: "details", value: "basic")])
        guard info.address == address else { throw ChainReaderError.mismatchedResponse }
        return info
    }

    private func blockchairAddress(_ address: String, transactions: Int, unspent: Int) async throws -> BlockchairAddressDashboard.Entry {
        let dashboard = try await get(
            BlockchairAddressDashboard.self, "dashboards/address/\(address)",
            [URLQueryItem(name: "limit", value: "\(transactions),\(unspent)"), URLQueryItem(name: "transaction_details", value: "true")]
        )
        guard dashboard.data.count == 1, let entry = dashboard.data[address] else { throw ChainReaderError.mismatchedResponse }
        return entry
    }

    /// A soma de dois numeros da resposta: estourar e resposta malformada, nunca o app derrubado
    /// (um provedor que mandasse `tx_count` no maximo fechava o app a cada abertura; auditoria de 31/10/2026).
    static func sum<T: FixedWidthInteger>(_ a: T, _ b: T, field: String) throws -> T {
        let (value, overflow) = a.addingReportingOverflow(b)
        guard !overflow else { throw ChainReaderError.malformedResponse(field: field) }
        return value
    }

    // MARK: Saldo

    /// Saldo do endereco em satoshis, confirmado mais mempool. So para exibir: o que um
    /// envio gasta sai das moedas conferidas uma a uma, nunca deste numero.
    func balance(_ address: String) async throws -> UInt64 {
        let total: Int64
        switch backend {
        case .esplora:
            let info = try await get(EsploraAddress.self, "address/\(address)")
            guard info.address == address else { throw ChainReaderError.mismatchedResponse }
            func net(_ stats: EsploraAddress.Stats) throws -> Int64 {
                guard let funded = stats.fundedTxoSum, let spent = stats.spentTxoSum, funded >= spent, funded <= UInt64(Int64.max) else {
                    throw ChainReaderError.malformedResponse(field: "funded_txo_sum")
                }
                return Int64(funded - spent)
            }
            // A mempool pode gastar o que esta confirmado: o liquido dela e negativo.
            let mempoolFunded = Int64(clamping: info.mempoolStats.fundedTxoSum ?? 0)
            let mempoolSpent = Int64(clamping: info.mempoolStats.spentTxoSum ?? 0)
            let (mempool, underflow) = mempoolFunded.subtractingReportingOverflow(mempoolSpent)
            guard !underflow else { throw ChainReaderError.malformedResponse(field: "mempool_stats") }
            total = try Self.sum(try net(info.chainStats), mempool, field: "mempool_stats")
        case .blockbook:
            let info = try await blockbookAddress(address)
            total = try Self.sum(try Self.signedSats(info.balance, field: "balance"),
                                 try info.unconfirmedBalance.map { try Self.signedSats($0, field: "unconfirmedBalance") } ?? 0, field: "unconfirmedBalance")
        case .bitcore:
            total = try await get(BitcoreBalance.self, "address/\(address)/balance").balance
        case .sochain:
            let summary = try await soChainSummary(address)
            let confirmed = try Self.coinUnits(summary.confirmedBalance, field: "confirmed_balance")
            guard confirmed <= UInt64(Int64.max) else { throw ChainReaderError.malformedResponse(field: "confirmed_balance") }
            total = try Self.sum(Int64(confirmed), try Self.signedCoinUnits(summary.unconfirmedBalance, field: "unconfirmed_balance"),
                                 field: "unconfirmed_balance")
        case .blockcypher:
            struct Balance: Decodable { let address: String; let final_balance: Int64 }
            let info = try await get(Balance.self, "addrs/\(address)/balance")
            guard info.address == address else { throw ChainReaderError.mismatchedResponse }
            total = info.final_balance
        case .blockchair:
            let entry = try await blockchairAddress(address, transactions: 1, unspent: 1)
            guard let balance = entry.address.balance else { throw ChainReaderError.malformedResponse(field: "address.balance") }
            total = balance
        }
        guard total >= 0 else { throw ChainReaderError.malformedResponse(field: "balance") }
        return UInt64(total)
    }

    // MARK: Moedas

    func unspent(_ address: String) async throws -> [UTXOUnspentClaim] {
        switch backend {
        case .esplora:
            let list = try await get([EsploraUnspent].self, "address/\(address)/utxo")
            return try list.map { item in
                UTXOUnspentClaim(
                    outpoint: UTXOOutpoint(txid: try ReaderDecode.txid(item.txid, field: "txid"), vout: item.vout),
                    claimedValue: item.value, height: item.status.confirmed ? item.status.blockHeight : nil
                )
            }
        case .blockbook:
            let list = try await get([BlockbookUnspent].self, "utxo/\(address)")
            return try list.map { item in
                UTXOUnspentClaim(
                    outpoint: UTXOOutpoint(txid: try ReaderDecode.txid(item.txid, field: "txid"), vout: item.vout),
                    claimedValue: try Self.sats(item.value, field: "value"),
                    height: item.confirmations > 0 ? item.height : nil
                )
            }
        case .bitcore:
            let coins = try await get(
                [BitcoreCoin].self, "address/\(address)",
                [URLQueryItem(name: "unspent", value: "true"), URLQueryItem(name: "limit", value: "500")]
            )
            return try coins.map { coin in
                guard coin.address == address, coin.spentTxid.isEmpty else { throw ChainReaderError.mismatchedResponse }
                return UTXOUnspentClaim(
                    outpoint: UTXOOutpoint(txid: try ReaderDecode.txid(coin.mintTxid, field: "mintTxid"), vout: coin.mintIndex),
                    claimedValue: coin.value, height: try Self.height(coin.mintHeight)
                )
            }
        case .sochain:
            return try await soChainUnspent(address)
        case .blockcypher:
            let info = try await get(
                BlockcypherAddress.self, "addrs/\(address)",
                [URLQueryItem(name: "unspentOnly", value: "true"), URLQueryItem(name: "limit", value: "200")]
            )
            guard info.address == address else { throw ChainReaderError.mismatchedResponse }
            return try ((info.txrefs ?? []) + (info.unconfirmedTxrefs ?? [])).map { ref in
                guard ref.txOutputN >= 0, ref.txOutputN <= Int64(UInt32.max), ref.txInputN == -1 else {
                    throw ChainReaderError.malformedResponse(field: "txrefs.tx_output_n")
                }
                return UTXOUnspentClaim(
                    outpoint: UTXOOutpoint(txid: try ReaderDecode.txid(ref.txHash, field: "tx_hash"), vout: UInt32(ref.txOutputN)),
                    claimedValue: ref.value, height: try Self.height(ref.blockHeight)
                )
            }
        case .blockchair:
            let entry = try await blockchairAddress(address, transactions: 1, unspent: 500)
            return try entry.utxo.map { item in
                UTXOUnspentClaim(
                    outpoint: UTXOOutpoint(txid: try ReaderDecode.txid(item.transactionHash, field: "transaction_hash"), vout: item.index),
                    claimedValue: item.value, height: try Self.height(item.blockId)
                )
            }
        }
    }

    /// -1 e "na mempool" no Blockcypher, no Blockchair, no Blockbook e no Bitcore.
    static func height(_ value: Int64) throws -> UInt32? {
        if value == -1 { return nil }
        guard value >= 0, value < Int64(UTXORules.lockTimeThreshold) else { throw ChainReaderError.malformedResponse(field: "block_height") }
        return UInt32(value)
    }

    /// A transacao crua inteira. O txid dela e conferido por quem chama.
    // MARK: Prova de inclusao (SPV, so Esplora)

    func merkleProof(_ txid: UTXOTxID) async throws -> EsploraMerkleProof {
        guard case .esplora = backend else { throw Unsupported() }
        return try await get(EsploraMerkleProof.self, "tx/\(txid.hex)/merkle-proof")
    }

    /// O hash do bloco da altura, na ordem interna. Esplora e Blockbook (o segundo dono da
    /// Litecoin, onde so ha um Esplora).
    func blockHash(atHeight height: UInt32) async throws -> [UInt8] {
        switch backend {
        case .esplora:
            let text = try ReaderDecode.text(try await transport.fetch(try url("block-height/\(height)")), field: "block-height")
            return try BitcoinSPV.internalHash(hex: text.trimmingCharacters(in: .whitespacesAndNewlines))
        case .blockbook:
            struct Index: Decodable { let blockHash: String }
            return try BitcoinSPV.internalHash(hex: try await get(Index.self, "block-index/\(height)").blockHash)
        default:
            throw Unsupported()
        }
    }

    /// O cabecalho de 80 bytes do bloco (hash na ordem interna).
    func blockHeader(_ hash: [UInt8]) async throws -> BitcoinSPV.Header {
        guard case .esplora = backend else { throw Unsupported() }
        let hex = Hex.encode(Array(hash.reversed()))
        let text = try ReaderDecode.text(try await transport.fetch(try url("block/\(hex)/header")), field: "header")
        let header = try BitcoinSPV.Header(raw: try ReaderDecode.hexBytes(text.trimmingCharacters(in: .whitespacesAndNewlines), field: "header"))
        guard header.hash == hash else { throw BitcoinSPV.Failure.malformed }
        return header
    }

    func rawTransaction(_ txid: UTXOTxID) async throws -> [UInt8] {
        switch backend {
        case .esplora:
            let data = try await transport.fetch(try url("tx/\(txid.hex)/hex"))
            return try ReaderDecode.hexBytes(try ReaderDecode.text(data, field: "hex"), field: "hex")
        case .blockbook:
            let tx = try await get(BlockbookTransaction.self, "tx/\(txid.hex)")
            guard let hex = tx.hex else { throw ChainReaderError.malformedResponse(field: "hex") }
            return try ReaderDecode.hexBytes(hex, field: "hex")
        case .bitcore, .sochain:
            throw Unsupported()
        case .blockcypher:
            let tx = try await get(
                BlockcypherTransaction.self, "txs/\(txid.hex)",
                [URLQueryItem(name: "includeHex", value: "true"), URLQueryItem(name: "limit", value: "1")]
            )
            guard let hex = tx.hex else { throw ChainReaderError.malformedResponse(field: "hex") }
            return try ReaderDecode.hexBytes(hex, field: "hex")
        case .blockchair:
            let raw = try await get(BlockchairRaw.self, "raw/transaction/\(txid.hex)")
            guard raw.data.count == 1, let entry = raw.data[txid.hex] else { throw ChainReaderError.mismatchedResponse }
            return try ReaderDecode.hexBytes(entry.rawTransaction, field: "raw_transaction")
        }
    }

    // MARK: Rede

    func tipHeight() async throws -> UInt32 {
        let height: UInt64
        switch backend {
        case .esplora:
            let data = try await transport.fetch(try url("blocks/tip/height"))
            height = try ReaderDecode.unsigned(try ReaderDecode.text(data, field: "height"), field: "height")
        case .blockbook:
            height = UInt64(try await get(BlockbookStatus.self, "").blockbook.bestHeight)
        case .bitcore:
            height = try await get(BitcoreBlock.self, "block/tip").height
        case .sochain:
            height = try await soChain(SoChainNetworkInfo.self, "network_info/\(try soChainNetwork())").blockCount
        case .blockcypher:
            height = UInt64(try await get(BlockcypherChain.self, "").height)
        case .blockchair:
            height = UInt64(try await get(BlockchairStats.self, "stats").data.bestBlockHeight)
        }
        guard height > 0, height < UInt64(UTXORules.lockTimeThreshold) else { throw ChainReaderError.malformedResponse(field: "height") }
        return UInt32(height)
    }

    /// Alvos em blocos dos tres niveis nas fontes que perguntam ao no
    /// (`estimatesmartfee`): proximos 2 blocos, uma hora (6) e duas horas (12). O alvo
    /// de 1 bloco o Dogecoin Core nao estima.
    static let nodeFeeTargets = (fast: 2, normal: 6, slow: 12)

    func fees() async throws -> UTXOFeeQuote {
        switch backend {
        case .esplora(blockstream: false):
            // `precise` da fracoes de sat/vB; alguns forks so tem `recommended`.
            let fees: EsploraMempoolFees
            if let precise = try? await get(EsploraMempoolFees.self, "v1/fees/precise") {
                fees = precise
            } else {
                fees = try await get(EsploraMempoolFees.self, "v1/fees/recommended")
            }
            let fast = try Self.rate(satPerVByte: fees.fastestFee)
            return UTXOFeeQuote(
                source: provider.name, fastest: fast,
                levels: (try Self.rate(satPerVByte: fees.hourFee), try Self.rate(satPerVByte: fees.halfHourFee), fast)
            )
        case .esplora(blockstream: true):
            // Alvo em blocos para sat/vB. 1 bloco (proximo), 3 (meia hora), 6 (uma hora),
            // os mesmos alvos do mempool.space.
            let targets = try await get([String: Double].self, "fee-estimates")
            func at(_ blocks: Int) throws -> UTXOFeeRate {
                guard let value = targets[String(blocks)] else { throw ChainReaderError.malformedResponse(field: String(blocks)) }
                return try Self.rate(satPerVByte: value)
            }
            let fast = try at(1)
            return UTXOFeeQuote(source: provider.name, fastest: fast, levels: (try at(6), try at(3), fast))
        case .blockbook:
            // Moeda por kvB em texto ("0.00000997"); "-1" quando o no nao estima.
            func at(_ blocks: Int) async throws -> UTXOFeeRate {
                let text = try await get(BlockbookResult.self, "estimatefee/\(blocks)").result
                let perKvB = try DecimalUnits.parse(text, decimals: 8, field: "result")
                guard let value = UInt64(perKvB.decimalString) else { throw ChainReaderError.malformedResponse(field: "result") }
                return try Self.rate(satPerKvB: value)
            }
            let targets = Self.nodeFeeTargets
            let fast = try await at(targets.fast)
            return UTXOFeeQuote(source: provider.name, fastest: fast, levels: (try await at(targets.slow), try await at(targets.normal), fast))
        case .bitcore:
            func at(_ blocks: Int) async throws -> UTXOFeeRate {
                try Self.rate(coinPerKvB: try await get(BitcoreFee.self, "fee/\(blocks)").feerate)
            }
            let targets = Self.nodeFeeTargets
            let fast = try await at(targets.fast)
            return UTXOFeeQuote(source: provider.name, fastest: fast, levels: (try await at(targets.slow), try await at(targets.normal), fast))
        case .sochain:
            // A previsao de blocos da SoChain nao e o `estimatesmartfee` do no: fora do consenso de taxa.
            throw Unsupported()
        case .blockcypher:
            // Por 1000 bytes, nao vbytes. No Dogecoin e o mesmo; no Litecoin segwit
            // superestima um pouco, o que so sobe o teto.
            let chain = try await get(BlockcypherChain.self, "")
            let fast = try Self.rate(satPerKvB: chain.highFeePerKb)
            return UTXOFeeQuote(
                source: provider.name, fastest: fast,
                levels: (try Self.rate(satPerKvB: chain.lowFeePerKb), try Self.rate(satPerKvB: chain.mediumFeePerKb), fast)
            )
        case .blockchair:
            let stats = try await get(BlockchairStats.self, "stats")
            let (perKvB, overflow) = stats.data.suggestedTransactionFeePerByteSat.multipliedReportingOverflow(by: 1000)
            guard !overflow else { throw ChainReaderError.malformedResponse(field: "suggested_transaction_fee_per_byte_sat") }
            return UTXOFeeQuote(source: provider.name, fastest: try Self.rate(satPerKvB: perKvB), levels: nil)
        }
    }

    /// sat/vB fracionario (JSON) para sat/kvB inteiro. Arredonda para cima: abaixo
    /// da estimativa a transacao demora mais que o nivel prometido. O desconto de um
    /// milionesimo tira o ruido do ponto flutuante (3,303 x 1000 = 3303,0000000000005
    /// nao vira 3304).
    static func rate(satPerVByte value: Double) throws -> UTXOFeeRate {
        guard value.isFinite, value > 0, value < 1_000_000 else { throw ChainReaderError.malformedResponse(field: "fee") }
        return UTXOFeeRate(satPerKvB: max(1, UInt64((value * 1000 - 0.000_001).rounded(.up))))
    }

    /// Moeda por kvB (JSON do Bitcore, como o `estimatesmartfee` do no) para sat/kvB.
    static func rate(coinPerKvB value: Double) throws -> UTXOFeeRate {
        guard value.isFinite, value > 0, value < 10 else { throw ChainReaderError.malformedResponse(field: "feerate") }
        return UTXOFeeRate(satPerKvB: max(1, UInt64((value * 100_000_000 - 0.000_001).rounded(.up))))
    }

    static func rate(satPerKvB value: UInt64) throws -> UTXOFeeRate {
        guard value > 0 else { throw ChainReaderError.malformedResponse(field: "fee") }
        return UTXOFeeRate(satPerKvB: value)
    }

    // MARK: Transmissao

    /// Transmite o hex e devolve o txid que o provedor anunciou.
    func broadcast(hex: String) async throws -> String {
        switch backend {
        case .esplora:
            let data = try await transport.send(try url("tx"), body: Data(hex.utf8), contentType: "text/plain", timeout: 15)
            return try ReaderDecode.text(data, field: "txid")
        case .blockbook:
            let data = try await transport.send(try url("sendtx/"), body: Data(hex.utf8), contentType: "text/plain", timeout: 15)
            return try ReaderDecode.json(BlockbookResult.self, from: data).result
        case .bitcore:
            let body = try JSONEncoder().encode(["rawTx": hex])
            let data = try await transport.send(try url("tx/send"), body: body, contentType: "application/json", timeout: 15)
            return try ReaderDecode.json(BitcoreSent.self, from: data).txid
        case .sochain:
            throw Unsupported()
        case .blockcypher:
            let body = try JSONEncoder().encode(["tx": hex])
            let data = try await transport.send(try url("txs/push"), body: body, contentType: "application/json", timeout: 15)
            return try ReaderDecode.json(BlockcypherPush.self, from: data).tx.hash
        case .blockchair:
            let data = try await transport.send(
                try url("push/transaction"), body: ReaderURL.formBody([("data", hex)]),
                contentType: "application/x-www-form-urlencoded", timeout: 15
            )
            return try ReaderDecode.json(BlockchairPush.self, from: data).data.transactionHash
        }
    }

    /// Onde a transacao esta. `tip` conta as confirmacoes quando o provedor so da a altura.
    func status(_ txid: UTXOTxID, tip: UInt32?) async throws -> ChainTransactionStatus {
        func confirmed(_ height: UInt32) -> ChainTransactionStatus {
            let confirmations = tip.flatMap { $0 >= height ? $0 - height + 1 : nil }
            return .confirmed(height: height, confirmations: confirmations)
        }
        do {
            switch backend {
            case .esplora:
                let status = try await get(EsploraStatus.self, "tx/\(txid.hex)/status")
                guard status.confirmed, let height = status.blockHeight else { return .pending }
                return confirmed(height)
            case .blockbook:
                let tx: BlockbookTransaction
                do {
                    tx = try await get(BlockbookTransaction.self, "tx/\(txid.hex)")
                } catch HTTPClient.Failure.status(400) {
                    // O Blockbook responde 400 "Transaction ... not found"; o txid ja foi
                    // conferido aqui (64 hex), entao nao ha outro 400 possivel.
                    return .notFound
                }
                guard tx.txid == txid.hex else { throw ChainReaderError.mismatchedResponse }
                guard tx.confirmations > 0, let height = try Self.height(tx.blockHeight) else { return .pending }
                return confirmed(height)
            case .bitcore:
                let tx = try await get(BitcoreTransaction.self, "tx/\(txid.hex)")
                guard tx.txid == txid.hex else { throw ChainReaderError.mismatchedResponse }
                guard let height = try Self.height(tx.blockHeight) else { return .pending }
                return confirmed(height)
            case .sochain:
                // So enderecos: o status de um envio fica com quem ja respondia (o "nao encontrada"
                // da SoChain nao foi conferido, e ele decide o registro dos envios sem resposta).
                throw Unsupported()
            case .blockcypher:
                let tx = try await get(BlockcypherTransaction.self, "txs/\(txid.hex)", [URLQueryItem(name: "limit", value: "1")])
                guard tx.hash == txid.hex else { throw ChainReaderError.mismatchedResponse }
                guard let height = try Self.height(tx.blockHeight) else { return .pending }
                return confirmed(height)
            case .blockchair:
                let dashboard = try await get(BlockchairTransactionDashboard.self, "dashboards/transaction/\(txid.hex)")
                guard let data = dashboard.data else { return .notFound }
                guard data.count == 1, let entry = data[txid.hex] else { throw ChainReaderError.mismatchedResponse }
                guard let height = try Self.height(entry.transaction.blockId) else { return .pending }
                return confirmed(height)
            }
        } catch HTTPClient.Failure.status(404) {
            return .notFound
        }
    }

    /// Se o provedor conhece a transacao, na fila ou num bloco: o registro dos envios sem resposta (`UTXOReader.knowledge`).
    /// O `/status` do Esplora responde `{"confirmed":false}` tambem para um id que ele nunca viu (conferido ao vivo em
    /// 18/11/2026, na Blockstream e na mempool.space), e o envio que nunca saiu contava como visto: a linha ficava pendente
    /// por 14 dias, como se o dinheiro tivesse saido. A transacao inteira (`tx/<id>`) da 404 nesse caso. Nos outros, o
    /// `status` ja separa "nao encontrada".
    func knows(_ txid: UTXOTxID, tip: UInt32?) async throws -> Bool {
        guard case .esplora = backend else { return try await status(txid, tip: tip) != .notFound }
        do {
            let tx = try await get(EsploraTransaction.self, "tx/\(txid.hex)")
            guard tx.txid == txid.hex else { throw ChainReaderError.mismatchedResponse }
            return true
        } catch HTTPClient.Failure.status(404) {
            return false
        }
    }

    // MARK: Historico

    func history(_ address: String) async throws -> UTXOHistoryPage {
        switch backend {
        case .esplora:
            // Mempool e as ultimas confirmadas (25 no Esplora da Blockstream, 50 no
            // mempool.space): o bastante para as ~30 da tela.
            return .full(try await get([EsploraTransaction].self, "address/\(address)/txs"))
        case .blockbook:
            let page = try await get(
                BlockbookAddressTransactions.self, "address/\(address)",
                [URLQueryItem(name: "details", value: "txs"), URLQueryItem(name: "pageSize", value: "50")]
            )
            guard page.address == address else { throw ChainReaderError.mismatchedResponse }
            return .full(try (page.transactions ?? []).map { try Self.esplora($0, chain: chain) })
        case .bitcore:
            let coins = try await get([BitcoreCoin].self, "address/\(address)/txs", [URLQueryItem(name: "limit", value: "100")])
            var byTx: [String: (height: UInt32?, received: UInt64, spent: UInt64)] = [:]
            for coin in coins {
                guard coin.address == address else { throw ChainReaderError.mismatchedResponse }
                _ = try ReaderDecode.txid(coin.mintTxid, field: "mintTxid")
                var minted = try byTx[coin.mintTxid] ?? (Self.height(coin.mintHeight), 0, 0)
                minted.received &+= coin.value
                byTx[coin.mintTxid] = minted
                guard !coin.spentTxid.isEmpty else { continue }
                _ = try ReaderDecode.txid(coin.spentTxid, field: "spentTxid")
                var spent = try byTx[coin.spentTxid] ?? (Self.height(coin.spentHeight), 0, 0)
                spent.spent &+= coin.value
                byTx[coin.spentTxid] = spent
            }
            return .deltas(byTx.map { UTXOAddressDelta(txid: $0.key, height: $0.value.height, date: nil, received: $0.value.received, spent: $0.value.spent) })
        case .sochain:
            return .deltas(try await soChainHistory(address))
        case .blockcypher:
            let info = try await get(BlockcypherAddress.self, "addrs/\(address)", [URLQueryItem(name: "limit", value: "50")])
            guard info.address == address else { throw ChainReaderError.mismatchedResponse }
            var byTx: [String: (height: UInt32?, date: Date?, received: UInt64, spent: UInt64)] = [:]
            for ref in (info.unconfirmedTxrefs ?? []) + (info.txrefs ?? []) {
                _ = try ReaderDecode.txid(ref.txHash, field: "tx_hash")
                let isOutput = ref.txOutputN >= 0 && ref.txInputN == -1
                let isInput = ref.txInputN >= 0 && ref.txOutputN == -1
                guard isOutput || isInput else { throw ChainReaderError.malformedResponse(field: "txrefs") }
                let height = try Self.height(ref.blockHeight)
                var entry = byTx[ref.txHash] ?? (height, Self.isoDate(ref.confirmed ?? ref.received), 0, 0)
                if isOutput { entry.received &+= ref.value } else { entry.spent &+= ref.value }
                byTx[ref.txHash] = entry
            }
            return .deltas(byTx.map { UTXOAddressDelta(txid: $0.key, height: $0.value.height, date: $0.value.date, received: $0.value.received, spent: $0.value.spent) })
        case .blockchair:
            let entry = try await blockchairAddress(address, transactions: 50, unspent: 1)
            return .deltas(try entry.transactions.map { tx in
                _ = try ReaderDecode.txid(tx.hash, field: "hash")
                let change = tx.balanceChange
                return UTXOAddressDelta(
                    txid: tx.hash, height: try Self.height(tx.blockId), date: Self.blockchairDate(tx.time),
                    received: change > 0 ? UInt64(change) : 0, spent: change < 0 ? change.magnitude : 0
                )
            })
        }
    }

    /// Uma transacao do Blockbook no formato do Esplora, para o historico ter o mesmo
    /// calculo nas duas fontes. A saida traz o script (`hex`); a entrada so o endereco,
    /// e o script sai dele aqui (`UTXOScript.scriptPubKey`). Entrada sem endereco
    /// (coinbase, script fora do padrao) fica sem `prevout`, e a taxa deixa de ser "nossa".
    static func esplora(_ tx: BlockbookTransaction, chain: Chain) throws -> EsploraTransaction {
        let inputs = try tx.vin.map { input -> EsploraTransaction.Input in
            guard input.isAddress != false, let address = input.addresses?.first, input.addresses?.count == 1,
                  let value = input.value, let script = try? UTXOScript.scriptPubKey(for: address, chain: chain)
            else { return EsploraTransaction.Input(prevout: nil, isCoinbase: false) }
            return EsploraTransaction.Input(
                prevout: EsploraTransaction.Output(
                    scriptpubkey: Hex.encode(script), scriptpubkeyAddress: address, value: try sats(value, field: "vin.value")
                ),
                isCoinbase: false
            )
        }
        let outputs = try tx.vout.map { output -> EsploraTransaction.Output in
            let address = output.isAddress == false ? nil : output.addresses?.first
            let script = output.hex ?? address.flatMap { try? UTXOScript.scriptPubKey(for: $0, chain: chain) }.map { Hex.encode($0) } ?? ""
            return EsploraTransaction.Output(scriptpubkey: script, scriptpubkeyAddress: address, value: try sats(output.value, field: "vout.value"))
        }
        let height = tx.confirmations > 0 ? try Self.height(tx.blockHeight) : nil
        return EsploraTransaction(
            txid: tx.txid, vin: inputs, vout: outputs, fee: try tx.fees.map { try sats($0, field: "fees") } ?? 0,
            status: EsploraStatus(confirmed: height != nil, blockHeight: height, blockTime: tx.blockTime)
        )
    }

    static func isoDate(_ text: String?) -> Date? {
        guard let text else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    /// "2026-03-09 19:54:16", em UTC.
    static func blockchairDate(_ text: String) -> Date? {
        isoDate(text.replacingOccurrences(of: " ", with: "T") + "Z")
    }
}
