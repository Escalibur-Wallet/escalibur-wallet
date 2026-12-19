import EscaliburChains
import EscaliburCore
import Foundation

/// Leitura de estado, cotacao, transmissao e historico da Stellar, pela Horizon.
///
/// Provedores: Horizon da SDF e da LOBSTR (`Endpoints.stellar`), nessa ordem.
///
/// Consenso (docs/seguranca.md §5.5):
/// - `sequence` da propria conta: os dois provedores tem de concordar. Divergindo,
///   vale o registro local de envios; sem ele, recusa;
/// - destino: os dois sao consultados. Existencia tem de concordar, e basta um dizer
///   que o memo e obrigatorio (SEP-29) para ser obrigatorio: um provedor que esconde
///   o `config.memo_required` faria o deposito numa exchange se perder;
/// - cotacao da troca: as duas (`quoteStrictSendOnBoth`), e o minimo ancora na maior;
/// - ofertas abertas: as duas (`offersOnBoth`), juntas;
/// - rede: um provedor. O planejamento poe teto na taxa e confere a reserva numa faixa.
public struct StellarReader: Sendable {
    let pool: ProviderPool
    let transport: ChainReaderTransport

    public init(transport: ChainReaderTransport = HTTPReaderTransport(), providers: [ProviderPool.Provider] = Endpoints.stellar) {
        self.transport = transport
        self.pool = ProviderPool(providers, draws: transport.drawsProviders)
    }

    /// Uma rota tem no maximo 5 ativos intermediarios (limite do protocolo, `path<5>`).
    static let maxPathLength = 5
    /// Ate quantas casas a Horizon escreve valores (stroops).
    static let decimals = 7

    // MARK: HTTP

    private func get<T: Decodable>(_ type: T.Type, _ provider: ProviderPool.Provider, _ path: String, _ query: [URLQueryItem] = []) async throws -> T {
        let url = try ReaderURL.make(provider.baseURL, path, query: query)
        return try ReaderDecode.json(T.self, from: try await transport.fetch(url))
    }

    private func first<T: Sendable>(_ operation: @Sendable (ProviderPool.Provider) async throws -> T) async throws -> T {
        try await pool.first(operation)
    }

    /// Os dois primeiros provedores, cada um com a sua resposta ou o seu erro.
    private func both<T: Sendable>(_ operation: @escaping @Sendable (ProviderPool.Provider) async throws -> T) async throws -> [T] {
        // Dois donos sorteados a cada pergunta na rede de verdade, como no consenso das outras redes (auditoria 8).
        let providers = Array(pool.consensusOrder(pool.providers).prefix(2))
        guard providers.count == 2 else { throw ChainReaderError.notEnoughSources(needed: 2, got: providers.count) }
        let results = try await ReaderConcurrency.map(providers, limit: 2) { provider -> T? in try? await operation(provider) }
        for (provider, result) in zip(providers, results) {
            if result == nil { await pool.reportFailure(provider) } else { await pool.reportSuccess(provider) }
        }
        let answers = results.compactMap { $0 }
        guard answers.count == 2 else { throw ChainReaderError.notEnoughSources(needed: 2, got: answers.count) }
        return answers
    }

    // MARK: Conta

    enum AccountAnswer: Sendable {
        case missing
        case found(StellarAccountState, data: [String: String])
    }

    private func account(_ id: StellarAccountID, at provider: ProviderPool.Provider) async throws -> AccountAnswer {
        let record: HorizonAccount
        do {
            record = try await get(HorizonAccount.self, provider, "accounts/\(id.address)")
        } catch HTTPClient.Failure.status(404) {
            return .missing
        }
        return .found(try Self.state(record, expected: id), data: record.data)
    }

    /// Outra chave entre os assinantes da conta do dono, com peso (a frase nao assina sozinha, ou outra assina junto):
    /// dois provedores de acordo; `nil` quando discordam. Conta que ainda nao existe nao tem (auditoria 8, 14/11/2026).
    public func foreignSigners(_ id: StellarAccountID) async throws -> Bool? {
        let answers = try await both { provider -> Bool in
            let record: HorizonAccount
            do {
                record = try await self.get(HorizonAccount.self, provider, "accounts/\(id.address)")
            } catch HTTPClient.Failure.status(404) {
                return false
            }
            guard record.accountId == id.address else { throw ChainReaderError.mismatchedResponse }
            // O Horizon traz os assinantes de toda conta: sem o campo, a resposta nao diz, e nao e "limpa" (rodada 2 da auditoria 8).
            guard record.signers != nil else { throw ChainReaderError.malformedResponse(field: "signers") }
            return Self.hasForeignSigner(record, account: id.address)
        }
        return answers[0] == answers[1] ? answers[0] : nil
    }

    static func hasForeignSigner(_ record: HorizonAccount, account: String) -> Bool {
        (record.signers ?? []).contains { $0.key != account && $0.weight > 0 }
    }

    static func state(_ record: HorizonAccount, expected: StellarAccountID) throws -> StellarAccountState {
        guard record.accountId == expected.address else { throw ChainReaderError.mismatchedResponse }
        guard let sequence = Int64(record.sequence), sequence >= 0, record.sequence.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else {
            throw ChainReaderError.malformedResponse(field: "sequence")
        }
        var native: (balance: BigUInt, selling: BigUInt)?
        var trustlines: [StellarTrustline] = []
        for (index, entry) in record.balances.enumerated() {
            let field = "balances.\(index)"
            switch entry.assetType {
            case "native":
                guard native == nil, let selling = entry.sellingLiabilities, entry.buyingLiabilities != nil else {
                    throw ChainReaderError.malformedResponse(field: field)
                }
                native = (try DecimalUnits.parse(entry.balance, decimals: decimals, field: field),
                          try DecimalUnits.parse(selling, decimals: decimals, field: field))
            case "credit_alphanum4", "credit_alphanum12":
                guard let code = entry.assetCode, let issuer = entry.assetIssuer, let limit = entry.limit,
                      let buying = entry.buyingLiabilities, let selling = entry.sellingLiabilities, let authorized = entry.isAuthorized,
                      let asset = try? StellarAsset(code: code, issuer: issuer),
                      (code.utf8.count <= 4) == (entry.assetType == "credit_alphanum4")
                else { throw ChainReaderError.malformedResponse(field: field) }
                trustlines.append(StellarTrustline(
                    asset: asset,
                    balance: try DecimalUnits.parse(entry.balance, decimals: decimals, field: field),
                    limit: try DecimalUnits.parse(limit, decimals: decimals, field: field),
                    buyingLiabilities: try DecimalUnits.parse(buying, decimals: decimals, field: field),
                    sellingLiabilities: try DecimalUnits.parse(selling, decimals: decimals, field: field),
                    isAuthorized: authorized
                ))
            case "liquidity_pool_shares":
                // Cota de pool: subentrada, mas nao e ativo que a carteira envia.
                continue
            default:
                throw ChainReaderError.malformedResponse(field: field)
            }
        }
        guard let native else { throw ChainReaderError.malformedResponse(field: "balances.native") }
        return StellarAccountState(
            account: expected, sequence: sequence, balance: native.balance, subentryCount: record.subentryCount,
            sellingLiabilities: native.selling, numSponsoring: record.numSponsoring, numSponsored: record.numSponsored,
            trustlines: trustlines
        )
    }

    /// O estado da conta da carteira, com a `sequence` confirmada por dois provedores.
    ///
    /// nil quando os dois dizem que a conta nao existe (ainda nao recebeu 1 XLM).
    /// `localSequence`: a sequence da ultima transacao que este aparelho transmitiu.
    /// Se os provedores divergem, vale o que bate com ela; se nenhum bate, recusa.
    public func ownerAccount(_ id: StellarAccountID, localSequence: Int64? = nil) async throws -> StellarAccountState? {
        let answers = try await both { provider in try await self.account(id, at: provider) }
        switch (answers[0], answers[1]) {
        case (.missing, .missing):
            return nil
        case (.found(let a, _), .found(let b, _)):
            if a.sequence == b.sequence { return a }
            if let localSequence {
                if a.sequence == localSequence { return a }
                if b.sequence == localSequence { return b }
            }
            throw ChainReaderError.providersDisagree
        default:
            throw ChainReaderError.providersDisagree
        }
    }

    /// O destino de um envio: existe, que linhas de confianca tem, e se exige memo.
    /// Aceita `G...` e `M...` (a conta base do muxed e a consultada).
    public func destination(_ address: String) async throws -> StellarDestinationState {
        guard let muxed = StellarMuxedAccount(address: address) else { throw ChainReaderError.mismatchedResponse }
        let id = muxed.account
        let answers = try await both { provider in try await self.account(id, at: provider) }
        switch (answers[0], answers[1]) {
        case (.missing, .missing):
            return .missing
        case (.found(let a, let dataA), .found(_, let dataB)):
            let memo = StellarDestinationState.memoRequired(dataEntries: dataA)
                || StellarDestinationState.memoRequired(dataEntries: dataB)
            return StellarDestinationState(exists: true, trustlines: a.trustlines, memoRequired: memo)
        default:
            throw ChainReaderError.providersDisagree
        }
    }

    // MARK: Rede

    /// Reserva e taxa base do ultimo ledger fechado, e o p90 cobrado (`/fee_stats`).
    public func networkState() async throws -> StellarNetworkState {
        let latest = try await latestLedger()
        let stats = try await first { provider in try await self.get(HorizonFeeStats.self, provider, "fee_stats") }
        let p90 = try ReaderDecode.unsigned(stats.feeCharged.p90, field: "fee_charged.p90")
        return StellarNetworkState(
            baseReserve: BigUInt(latest.baseReserveInStroops), baseFee: BigUInt(latest.baseFeeInStroops), feeChargedP90: BigUInt(p90)
        )
    }

    /// A hora em que o ultimo ledger fechou (`closed_at`), a hora da rede: e com ela que a rede decide se o maxTime de uma
    /// transacao ja passou, e a Escalibur Cold confere o relogio do aparelho antes de gravar o maxTime.
    public func ledgerCloseTime() async throws -> Date {
        guard let closed = UTXOProviderClient.isoDate(try await latestLedger().closedAt) else {
            throw ChainReaderError.malformedResponse(field: "closed_at")
        }
        return closed
    }

    private func latestLedger() async throws -> HorizonLedger {
        let ledger = try await first { provider in
            try await self.get(HorizonPage<HorizonLedger>.self, provider, "ledgers", [
                URLQueryItem(name: "order", value: "desc"), URLQueryItem(name: "limit", value: "1"),
            ])
        }
        guard ledger.embedded.records.count == 1, let latest = ledger.embedded.records.first else {
            throw ChainReaderError.malformedResponse(field: "_embedded.records")
        }
        return latest
    }

    // MARK: Ofertas

    /// Ofertas abertas da conta, para mostrar e para `StellarPlanner.planCancelOrder`.
    public func offers(_ id: StellarAccountID) async throws -> [StellarOpenOffer] {
        let page = try await first { provider in
            try await self.get(HorizonPage<HorizonOffer>.self, provider, "accounts/\(id.address)/offers", Self.offersQuery)
        }
        return try Self.offers(page, id: id)
    }

    /// As ofertas abertas nas duas Horizons, juntas: uma oferta que so uma mostra entra,
    /// com a conta de quantas viram (`sources`). Uma Horizon que esconde uma oferta nao a
    /// tira da lista de cancelar; a que inventa uma so faz o cancelamento falhar na rede.
    /// As duas tem de responder.
    public func offersOnBoth(_ id: StellarAccountID) async throws -> [(offer: StellarOpenOffer, sources: Int)] {
        let pages = try await both { provider in
            try await self.get(HorizonPage<HorizonOffer>.self, provider, "accounts/\(id.address)/offers", Self.offersQuery)
        }
        var merged: [(offer: StellarOpenOffer, sources: Int)] = []
        for page in pages {
            for offer in try Self.offers(page, id: id) {
                if let index = merged.firstIndex(where: { $0.offer.id == offer.id }) {
                    // A mesma oferta com outros termos nas duas: nao da para dizer qual vale.
                    guard merged[index].offer.selling == offer.selling, merged[index].offer.buying == offer.buying else {
                        throw ChainReaderError.providersDisagree
                    }
                    merged[index].sources += 1
                } else {
                    merged.append((offer, 1))
                }
            }
        }
        return merged
    }

    static let offersQuery = [URLQueryItem(name: "limit", value: "200"), URLQueryItem(name: "order", value: "asc")]

    static func offers(_ page: HorizonPage<HorizonOffer>, id: StellarAccountID) throws -> [StellarOpenOffer] {
        try page.embedded.records.enumerated().map { index, record in
            let field = "offers.\(index)"
            guard record.seller == id.address else { throw ChainReaderError.mismatchedResponse }
            guard let offerID = Int64(record.id), offerID > 0, record.priceR.n > 0, record.priceR.d > 0 else {
                throw ChainReaderError.malformedResponse(field: field)
            }
            return StellarOpenOffer(
                id: offerID, selling: try record.selling.asset(field: field), buying: try record.buying.asset(field: field),
                amount: try DecimalUnits.parse(record.amount, decimals: Self.decimals, field: field),
                priceNumerator: record.priceR.n, priceDenominator: record.priceR.d
            )
        }
    }

    // MARK: Cotacao de troca

    /// Cotacao de path payment strict send: entregando exatamente `amount` de `send`,
    /// quanto de `receive` chega, e por qual rota. A melhor das rotas devolvidas.
    ///
    /// O que protege o dono nao e este numero: `StellarPlanner.planSwap` calcula o
    /// minimo a partir dele e da tolerancia, e a rede garante o minimo. Um provedor
    /// mentindo aqui faz, no pior caso, a troca falhar ou sair pela rota pior dentro
    /// da tolerancia. nil quando nao ha rota.
    public func quoteStrictSend(
        send: StellarAsset, amount: BigUInt, receive: StellarAsset, allowedPath: [StellarAsset]? = nil
    ) async throws -> StellarPathQuote? {
        guard let query = Self.strictSendQuery(send: send, amount: amount, receive: receive) else { return nil }
        let page = try await first { provider in
            try await self.get(HorizonPage<HorizonPath>.self, provider, "paths/strict-send", query)
        }
        return try Self.best(page, send: send, amount: amount, receive: receive, allowedPath: allowedPath)
    }

    /// A mesma cotacao nas duas Horizons, cada uma com a sua melhor rota (nil: aquela
    /// Horizon nao achou rota). As duas tem de responder.
    ///
    /// Com uma Horizon so, ela escolhia a rota e o numero de onde sai o minimo: bastava
    /// cotar baixo para a troca garantir menos (auditoria 2, A1). Com as duas, a troca
    /// ancora o minimo na maior; uma Horizon que infla a cotacao so faz a troca falhar.
    /// `allowedPath`: os unicos ativos por onde a rota pode passar.
    public func quoteStrictSendOnBoth(
        send: StellarAsset, amount: BigUInt, receive: StellarAsset, allowedPath: [StellarAsset]
    ) async throws -> [StellarPathQuote?] {
        guard let query = Self.strictSendQuery(send: send, amount: amount, receive: receive) else { return [nil, nil] }
        let pages = try await both { provider in
            try await self.get(HorizonPage<HorizonPath>.self, provider, "paths/strict-send", query)
        }
        return try pages.map { try Self.best($0, send: send, amount: amount, receive: receive, allowedPath: allowedPath) }
    }

    static func strictSendQuery(send: StellarAsset, amount: BigUInt, receive: StellarAsset) -> [URLQueryItem]? {
        guard !amount.isZero, send != receive else { return nil }
        let sourceAmount = DecimalUnits.format(amount, decimals: Self.decimals)
        let destination = receive.issuer.map { "\(receive.code):\($0.address)" } ?? "native"
        return Self.assetQuery(send, prefix: "source_") + [
            URLQueryItem(name: "source_amount", value: sourceAmount), URLQueryItem(name: "destination_assets", value: destination),
        ]
    }

    /// A rota que mais entrega, entre as que sao do par e do valor pedidos e so passam
    /// por `allowedPath` (quando dado).
    static func best(
        _ page: HorizonPage<HorizonPath>, send: StellarAsset, amount: BigUInt, receive: StellarAsset, allowedPath: [StellarAsset]?
    ) throws -> StellarPathQuote? {
        var best: StellarPathQuote?
        for (index, record) in page.embedded.records.enumerated() {
            let field = "paths.\(index)"
            let source = try HorizonAssetFields(type: record.sourceAssetType, code: record.sourceAssetCode, issuer: record.sourceAssetIssuer).asset(field: field)
            let destination = try HorizonAssetFields(
                type: record.destinationAssetType, code: record.destinationAssetCode, issuer: record.destinationAssetIssuer
            ).asset(field: field)
            // Rota para outro par, ou outro valor, nao e cotacao do que foi pedido.
            guard source == send, destination == receive,
                  try DecimalUnits.parse(record.sourceAmount, decimals: Self.decimals, field: field) == amount
            else { continue }
            let path = try record.path.map { try $0.asset(field: field) }
            guard path.count <= Self.maxPathLength, !path.contains(send), !path.contains(receive) else { continue }
            if let allowedPath, !path.allSatisfy({ allowedPath.contains($0) }) { continue }
            let received = try DecimalUnits.parse(record.destinationAmount, decimals: Self.decimals, field: field)
            if received > (best?.receiveAmount ?? BigUInt()) {
                best = StellarPathQuote(sendAsset: send, sendAmount: amount, receiveAsset: receive, receiveAmount: received, path: path)
            }
        }
        return best
    }

    static func assetQuery(_ asset: StellarAsset, prefix: String) -> [URLQueryItem] {
        guard let issuer = asset.issuer else { return [URLQueryItem(name: "\(prefix)asset_type", value: "native")] }
        return [
            URLQueryItem(name: "\(prefix)asset_type", value: asset.code.utf8.count <= 4 ? "credit_alphanum4" : "credit_alphanum12"),
            URLQueryItem(name: "\(prefix)asset_code", value: asset.code),
            URLQueryItem(name: "\(prefix)asset_issuer", value: issuer.address),
        ]
    }

    // MARK: Transmissao

    /// Transmite o envelope assinado (`POST /transactions`, formulario `tx=<base64>`).
    ///
    /// Antes, confere que o envelope decodifica, que o base64 e o dos bytes, e que o
    /// hash calculado localmente (com a passphrase compilada) e o `id`. Tenta os
    /// provedores em ordem, sempre com os mesmos bytes, ate um aceitar; a resposta tem
    /// de trazer esse mesmo hash e `successful`.
    public func broadcast(_ signed: SignedTransaction) async throws -> StellarSubmission {
        guard signed.chainID == Chain.stellar.id, Data(signed.raw).base64EncodedString() == signed.encoded,
              let envelope = try? StellarEnvelope.decode(signed.raw), envelope.xdr == signed.raw,
              Hex.encode(envelope.hash) == signed.id
        else { throw ChainReaderError.signedTransactionInconsistent }
        let body = ReaderURL.formBody([("tx", signed.encoded)])
        let id = signed.id
        var lastError: Error = ChainReaderError.broadcastRejected
        for provider in pool.providers {
            do {
                let url = try ReaderURL.make(provider.baseURL, "transactions")
                let data = try await transport.send(url, body: body, contentType: "application/x-www-form-urlencoded", timeout: 30)
                let result = try ReaderDecode.json(HorizonTransaction.self, from: data)
                guard result.hash.lowercased() == id, result.successful else { throw ChainReaderError.mismatchedResponse }
                await pool.reportSuccess(provider)
                return StellarSubmission(hash: id, ledger: result.ledger, provider: provider.name)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// Onde a transacao esta, na opiniao dos dois provedores (`ChainTransactionStatus.combine`).
    public func status(hash: String) async throws -> ChainTransactionStatus {
        let hash = hash.lowercased()
        guard hash.count == 64, Hex.decode(hash) != nil else { throw ChainReaderError.signedTransactionInconsistent }
        let answers = try await both { provider -> ChainTransactionStatus in
            do {
                let tx = try await self.get(HorizonTransaction.self, provider, "transactions/\(hash)")
                guard tx.hash.lowercased() == hash else { throw ChainReaderError.mismatchedResponse }
                return tx.successful ? .confirmed(height: tx.ledger, confirmations: nil) : .failed(height: tx.ledger)
            } catch HTTPClient.Failure.status(404) {
                return .notFound
            }
        }
        return try ChainTransactionStatus.combine(answers[0], answers[1])
    }

    /// A transacao e a hora em que fechou o ultimo ledger que a MESMA Horizon ja ingeriu, lida ANTES da transacao, nas duas de
    /// sempre (c-214, a prova de que a transacao do registro sem resposta nao entra mais). A Horizon ingere os ledgers em
    /// ordem: a que ja ingeriu um ledger fechado depois do `maxTime` tem todos os que podiam levar a transacao. A hora devolvida
    /// e a menor das duas, e o estado e o de `status(hash:)`.
    public func statusAfterClose(hash: String) async throws -> (status: ChainTransactionStatus, closedAt: Date) {
        struct Reading: Sendable {
            let status: ChainTransactionStatus
            let closedAt: Date
        }
        let hash = hash.lowercased()
        guard hash.count == 64, Hex.decode(hash) != nil else { throw ChainReaderError.signedTransactionInconsistent }
        let answers = try await both { provider -> Reading in
            let page = try await self.get(HorizonPage<HorizonLedger>.self, provider, "ledgers", [
                URLQueryItem(name: "order", value: "desc"), URLQueryItem(name: "limit", value: "1"),
            ])
            guard page.embedded.records.count == 1, let latest = page.embedded.records.first,
                  let closed = UTXOProviderClient.isoDate(latest.closedAt)
            else { throw ChainReaderError.malformedResponse(field: "closed_at") }
            do {
                let tx = try await self.get(HorizonTransaction.self, provider, "transactions/\(hash)")
                guard tx.hash.lowercased() == hash else { throw ChainReaderError.mismatchedResponse }
                return Reading(status: tx.successful ? .confirmed(height: tx.ledger, confirmations: nil) : .failed(height: tx.ledger), closedAt: closed)
            } catch HTTPClient.Failure.status(404) {
                return Reading(status: .notFound, closedAt: closed)
            }
        }
        return (try ChainTransactionStatus.combine(answers[0].status, answers[1].status), min(answers[0].closedAt, answers[1].closedAt))
    }

    // MARK: Historico

    /// As ultimas operacoes da conta e os trades das ofertas dela.
    ///
    /// `/accounts/{G}/operations` ja inclui tudo o que `/payments` traz (payment, path
    /// payments, create_account, account_merge) e mais ofertas, linhas de confianca e
    /// saldos reivindicaveis; consultar os dois duplicaria cada pagamento. Os trades
    /// (`/accounts/{G}/trades`) cobrem as ofertas executadas na transacao de outros.
    ///
    /// Marcados como suspeitos: ativo fora de `listedAssets`, valor de ate 0,01 unidade
    /// vindo de quem a conta nunca pagou, e saldo reivindicavel de desconhecido.
    public func history(
        _ id: StellarAccountID, limit: Int = 30, listedAssets: [StellarAsset] = [], knownCounterparties: Set<String> = []
    ) async throws -> [ChainActivity] {
        let count = String(min(max(limit, 1), 200))
        let operations: HorizonPage<HorizonOperation>
        do {
            operations = try await first { provider in
                try await self.get(HorizonPage<HorizonOperation>.self, provider, "accounts/\(id.address)/operations", [
                    URLQueryItem(name: "order", value: "desc"), URLQueryItem(name: "limit", value: count),
                    URLQueryItem(name: "include_failed", value: "false"),
                ])
            }
        } catch HTTPClient.Failure.status(404) {
            // A conta ainda nao existe na rede (nunca recebeu os XLM minimos): sem historico, e
            // nao "a Stellar nao atualizou" (visto no iPhone do dono, 01/11/2026).
            return []
        }
        let trades = try await first { provider in
            try await self.get(HorizonPage<HorizonTrade>.self, provider, "accounts/\(id.address)/trades", [
                URLQueryItem(name: "order", value: "desc"), URLQueryItem(name: "limit", value: count),
            ])
        }
        return try StellarHistory.activities(
            account: id, operations: operations.embedded.records, trades: trades.embedded.records,
            limit: limit, listedAssets: listedAssets, knownCounterparties: knownCounterparties
        )
    }
}

// MARK: Tipos publicos

/// Uma oferta aberta da conta no livro da DEX.
public struct StellarOpenOffer: Sendable, Equatable {
    public let id: Int64
    public let selling: StellarAsset
    public let buying: StellarAsset
    /// Quanto de `selling` ainda esta a venda, em stroops.
    public let amount: BigUInt
    /// Preco `n/d` de `buying` por unidade de `selling`, como gravado no ledger.
    public let priceNumerator: Int32
    public let priceDenominator: Int32
}

/// Uma cotacao de path payment strict send.
public struct StellarPathQuote: Sendable, Equatable {
    public let sendAsset: StellarAsset
    public let sendAmount: BigUInt
    public let receiveAsset: StellarAsset
    /// Quanto chegaria agora pela rota. Entra em `planSwap` como `quotedReceive`.
    public let receiveAmount: BigUInt
    /// Ativos intermediarios, na ordem. Entra em `planSwap` como `path`.
    public let path: [StellarAsset]
}

/// Transacao aceita e incluida num ledger.
public struct StellarSubmission: Sendable, Equatable {
    public let hash: String
    public let ledger: UInt32
    public let provider: String
}

// MARK: Formato da Horizon

struct HorizonPage<Record: Decodable & Sendable>: Decodable, Sendable {
    struct Embedded: Decodable, Sendable { let records: [Record] }
    let embedded: Embedded
    enum CodingKeys: String, CodingKey { case embedded = "_embedded" }
}

struct HorizonAccount: Decodable, Sendable {
    struct Balance: Decodable, Sendable {
        let assetType: String
        let assetCode: String?
        let assetIssuer: String?
        let balance: String
        let limit: String?
        let buyingLiabilities: String?
        let sellingLiabilities: String?
        let isAuthorized: Bool?

        enum CodingKeys: String, CodingKey {
            case balance, limit
            case assetType = "asset_type"
            case assetCode = "asset_code"
            case assetIssuer = "asset_issuer"
            case buyingLiabilities = "buying_liabilities"
            case sellingLiabilities = "selling_liabilities"
            case isAuthorized = "is_authorized"
        }
    }

    let accountId: String
    let sequence: String
    let subentryCount: UInt32
    let numSponsoring: UInt32
    let numSponsored: UInt32
    let balances: [Balance]
    let data: [String: String]
    /// Quem assina pela conta: a propria chave e as que o dono (ou quem tinha a frase) acrescentou.
    let signers: [Signer]?

    struct Signer: Decodable, Sendable {
        let key: String
        let weight: UInt32
    }

    enum CodingKeys: String, CodingKey {
        case sequence, balances, data, signers
        case accountId = "account_id"
        case subentryCount = "subentry_count"
        case numSponsoring = "num_sponsoring"
        case numSponsored = "num_sponsored"
    }
}

struct HorizonLedger: Decodable, Sendable {
    let sequence: UInt32
    let baseFeeInStroops: UInt64
    let baseReserveInStroops: UInt64
    /// Opcional: um ledger sem ele continua servindo a reserva e a taxa, como antes.
    let closedAt: String?

    enum CodingKeys: String, CodingKey {
        case sequence
        case baseFeeInStroops = "base_fee_in_stroops"
        case baseReserveInStroops = "base_reserve_in_stroops"
        case closedAt = "closed_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sequence = try c.decode(UInt32.self, forKey: .sequence)
        baseFeeInStroops = try c.decode(UInt64.self, forKey: .baseFeeInStroops)
        baseReserveInStroops = try c.decode(UInt64.self, forKey: .baseReserveInStroops)
        // Um `closed_at` fora do formato nao derruba a leitura da reserva e da taxa: so a fria precisa dele, e la a falta recusa.
        closedAt = try? c.decodeIfPresent(String.self, forKey: .closedAt)
    }
}

struct HorizonFeeStats: Decodable, Sendable {
    struct Charged: Decodable, Sendable { let p90: String }
    let feeCharged: Charged
    enum CodingKeys: String, CodingKey { case feeCharged = "fee_charged" }
}

/// Os tres campos com que a Horizon descreve um ativo.
struct HorizonAssetFields: Decodable, Sendable {
    let type: String
    let code: String?
    let issuer: String?

    init(type: String, code: String?, issuer: String?) {
        self.type = type
        self.code = code
        self.issuer = issuer
    }

    enum CodingKeys: String, CodingKey {
        case type = "asset_type"
        case code = "asset_code"
        case issuer = "asset_issuer"
    }

    func asset(field: String) throws -> StellarAsset {
        switch type {
        case "native":
            guard code == nil, issuer == nil else { throw ChainReaderError.malformedResponse(field: field) }
            return .native
        case "credit_alphanum4", "credit_alphanum12":
            guard let code, let issuer, (code.utf8.count <= 4) == (type == "credit_alphanum4"),
                  let asset = try? StellarAsset(code: code, issuer: issuer)
            else { throw ChainReaderError.malformedResponse(field: field) }
            return asset
        default:
            throw ChainReaderError.malformedResponse(field: field)
        }
    }
}

struct HorizonOffer: Decodable, Sendable {
    struct Price: Decodable, Sendable {
        let n: Int32
        let d: Int32
    }
    let id: String
    let seller: String
    let selling: HorizonAssetFields
    let buying: HorizonAssetFields
    let amount: String
    let priceR: Price

    enum CodingKeys: String, CodingKey {
        case id, seller, selling, buying, amount
        case priceR = "price_r"
    }
}

struct HorizonPath: Decodable, Sendable {
    let sourceAssetType: String
    let sourceAssetCode: String?
    let sourceAssetIssuer: String?
    let sourceAmount: String
    let destinationAssetType: String
    let destinationAssetCode: String?
    let destinationAssetIssuer: String?
    let destinationAmount: String
    let path: [HorizonAssetFields]

    enum CodingKeys: String, CodingKey {
        case path
        case sourceAssetType = "source_asset_type"
        case sourceAssetCode = "source_asset_code"
        case sourceAssetIssuer = "source_asset_issuer"
        case sourceAmount = "source_amount"
        case destinationAssetType = "destination_asset_type"
        case destinationAssetCode = "destination_asset_code"
        case destinationAssetIssuer = "destination_asset_issuer"
        case destinationAmount = "destination_amount"
    }
}

struct HorizonTransaction: Decodable, Sendable {
    let hash: String
    let ledger: UInt32
    let successful: Bool
}
