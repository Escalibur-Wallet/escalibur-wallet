import EscaliburChains
import EscaliburCore
import Foundation

// A API da CoW (`api.cow.fi/{rede}/api/v1`), sem key. Formato conferido no openapi.yml do
// cowprotocol/services e ao vivo em 26/09/2026.
//
// - `POST /quote` cota uma venda (`sellAmountBeforeFee`): a resposta traz o vendido
//   depois da taxa de rede, a taxa e o `buyAmount` ja sem a taxa de rede e sem a taxa
//   da CoW (`protocolFeeBps`). A ordem assina o valor cheio e um minimo tirado desse
//   `buyAmount` (cow-sdk, getQuoteAmountsAndCosts, conferido em 10/10/2026).
// - `PUT /app_data/{hash}` registra o documento do appData (idempotente).
// - `POST /orders` envia a ordem assinada; a resposta e o UID, que tem de ser o que a
//   carteira calculou (o UID carrega o digesto: UID diferente e ordem diferente).
// - `GET /orders/{uid}` consulta; os campos devolvidos sao conferidos contra a ordem
//   assinada antes de mostrar qualquer coisa.
// - `DELETE /orders` cancela fora da cadeia com `OrderCancellations` assinado. Nao e
//   garantido; o cancelamento garantido e `invalidateOrder` na cadeia (CoWPlanner).

public enum CoWClientError: Error, Equatable, Sendable {
    case unsupportedChain
    case malformedSignature
    case uidMismatch
    case orderMismatch
    case badResponse(String)
    /// A CoW recusou a ordem e disse por que (`errorType` da API, so letras e numeros): a ordem
    /// nao foi criada.
    case rejected(String)
}

/// O estado de uma ordem, como a API conta e depois de conferido.
public struct CoWOrderStatus: Sendable, Equatable {
    public enum Status: String, Sendable {
        case open, fulfilled, cancelled, expired, presignaturePending, unknown
    }

    public let uid: [UInt8]
    public let status: Status
    public let invalidated: Bool
    public let owner: EVMAddress
    public let sellToken: EVMAddress
    public let buyToken: EVMAddress
    public let receiver: EVMAddress
    public let sellAmount: BigUInt
    public let buyAmount: BigUInt
    public let validTo: UInt32
    public let executedSellAmount: BigUInt
    public let executedBuyAmount: BigUInt
    /// Quando a CoW recebeu a ordem, se ela disse; so para mostrar.
    public var creationDate: Date? = nil

    /// A API devolveu a mesma ordem que foi assinada?
    public func matches(_ order: CoWOrder) -> Bool {
        sellToken == order.sellToken && buyToken == order.buyToken && receiver == order.receiver
            && sellAmount == order.sellAmount && buyAmount == order.buyAmount && validTo == order.validTo
    }

    /// Quanto ainda falta vender.
    public var remainingSellAmount: BigUInt {
        sellAmount.subtractingReportingUnderflow(executedSellAmount) ?? 0
    }
}

/// Auditoria de 17/12/2026, H1: a lista das ordens do dono na CoW nao veio inteira (uma pagina depois da primeira falhou, ou
/// passou do teto de paginas). Nao e veredito: quem soma ou prova le de novo depois; nada e montado com a lista pela metade.
public struct CoWOwnerListIncomplete: Error, Equatable, Sendable {
    public enum Reason: Sendable, Equatable { case pageFailed, pageCap }
    public let reason: Reason
    /// Quantas paginas inteiras vieram antes de parar.
    public let pagesRead: Int
    public init(reason: Reason, pagesRead: Int) {
        self.reason = reason
        self.pagesRead = pagesRead
    }
}

/// O que a CoW disse de um par (`CoWClient.pairSupport`).
public enum CoWPairSupport: Sendable, Equatable {
    case supported
    /// O `errorType` da recusa (so letras e numeros).
    case unsupported(String)
    /// Sem resposta que sirva: nada e afirmado.
    case unknown
}

/// A cotacao de uma venda pela CoW, conferida contra o pedido.
public struct CoWQuote: Sendable, Equatable {
    /// O que a ordem vende: o valor cheio pedido (a taxa de rede sai do preco).
    public let sellAmount: BigUInt
    /// Quanto a CoW cota pelo valor cheio, ja sem a taxa de rede e sem a taxa da CoW.
    public let buyAmount: BigUInt
    /// A taxa de rede estimada, no token vendido (so para mostrar).
    public let feeAmount: BigUInt
    /// A taxa da CoW sobre o volume, em bps, quando a API informa.
    public let protocolFeeBps: Int?
    /// A CoW simulou a cotacao contra o estado da cadeia.
    public let verified: Bool
}

public struct CoWClient: Sendable {
    let client: HTTPClient
    let base: URL

    public init(client: HTTPClient = .shared, base: URL = Endpoints.trade["cow"]!.baseURL) {
        self.client = client
        self.base = base
    }

    func api(_ chain: Chain) throws -> URL {
        guard let network = CoWProtocol.apiNetwork(for: chain) else { throw CoWClientError.unsupportedChain }
        return base.appendingPathComponent(network).appendingPathComponent("api/v1")
    }

    static func hex(_ bytes: [UInt8]) -> String { Hex.encode(bytes, prefix: true) }

    // MARK: Cotacao

    struct QuoteRequest: Encodable {
        let sellToken, buyToken, from, receiver: String
        let kind = "sell"
        let sellAmountBeforeFee: String
        let signingScheme = "eip712"
        let priceQuality = "optimal"
        let appData: String
        let appDataHash: String
    }

    struct QuoteResponse: Decodable {
        struct Quote: Decodable {
            let sellToken, buyToken: String
            let receiver: String?
            let sellAmount, buyAmount, feeAmount: String
            let kind: String
        }
        let quote: Quote
        let verified: Bool?
        let protocolFeeBps: String?
    }

    /// `POST /quote` de uma venda de `sellAmount`. Confere que a resposta e a venda pedida
    /// (tokens, destinatario, tipo) e que vendido mais taxa da exatamente o valor cheio.
    public func quote(
        sellToken: EVMAddress, buyToken: EVMAddress, sellAmount: BigUInt, owner: EVMAddress, chain: Chain, appData: CoWAppData
    ) async throws -> CoWQuote {
        let request = QuoteRequest(
            sellToken: TradeWire.lower(sellToken), buyToken: TradeWire.lower(buyToken), from: TradeWire.lower(owner),
            receiver: TradeWire.lower(owner), sellAmountBeforeFee: sellAmount.decimalString, appData: appData.json,
            appDataHash: appData.hashHex
        )
        let data = try await client.post(try api(chain).appendingPathComponent("quote"), json: try JSONEncoder().encode(request), timeout: 8)
        return try Self.quote(data, sellToken: sellToken, buyToken: buyToken, sellAmount: sellAmount, owner: owner)
    }

    static func quote(_ data: Data, sellToken: EVMAddress, buyToken: EVMAddress, sellAmount: BigUInt, owner: EVMAddress) throws -> CoWQuote {
        let response: QuoteResponse
        do { response = try JSONDecoder().decode(QuoteResponse.self, from: data) } catch { throw CoWClientError.badResponse("cotação") }
        let quote = response.quote
        func same(_ text: String?, _ address: EVMAddress) -> Bool {
            guard let text, text.hasPrefix("0x"), let bytes = Hex.decode(String(text.dropFirst(2))) else { return false }
            return EVMAddress(bytes: bytes) == address
        }
        guard same(quote.sellToken, sellToken), same(quote.buyToken, buyToken), same(quote.receiver ?? TradeWire.lower(owner), owner),
              quote.kind == "sell",
              let sold = BigUInt(decimal: quote.sellAmount), let bought = BigUInt(decimal: quote.buyAmount),
              let fee = BigUInt(decimal: quote.feeAmount), sold + fee == sellAmount, !bought.isZero
        else { throw CoWClientError.orderMismatch }
        let protocolFee = response.protocolFeeBps.flatMap { Int($0) }.flatMap { (0...100).contains($0) ? $0 : nil }
        return CoWQuote(sellAmount: sellAmount, buyAmount: bought, feeAmount: fee, protocolFeeBps: protocolFee,
                        verified: response.verified ?? false)
    }

    // MARK: O par e negociado?

    struct SupportRequest: Encodable {
        let sellToken, buyToken, from: String
        let kind = "sell"
        let sellAmountBeforeFee: String
        let signingScheme = "eip712"
        let priceQuality = "fast"
    }

    /// Os `errorType` com que a CoW diz que nao negocia um token do par: a lista de bloqueio dela (`UnsupportedToken`,
    /// visto ao vivo em 08/12/2026 com o KISHU: "token is deny listed"), a origem ou o destino que ela nao aceita, e a
    /// transferencia que falha na simulacao dela.
    public static let unsupportedPairErrors: Set<String> = [
        "UnsupportedToken", "UnsupportedBuyTokenDestination", "UnsupportedSellTokenSource", "TransferSimulationFailed",
    ]

    /// Pergunta a CoW se ela negocia o par, por uma cotacao publica (`POST /quote`), antes de qualquer assinatura. `from`:
    /// um endereco sorteado, nunca o do dono. A recusa do token vem antes de qualquer conta de preco (com 1 wei tambem), e
    /// qualquer outra resposta (cotou, sem liquidez, valor menor que a taxa) quer dizer que o token passa. Sem resposta, ou
    /// com erro do servidor: `unknown`, e nada e bloqueado por isso.
    public func pairSupport(sellToken: EVMAddress, buyToken: EVMAddress, sellAmount: BigUInt, from: EVMAddress, chain: Chain) async -> CoWPairSupport {
        let request = SupportRequest(sellToken: TradeWire.lower(sellToken), buyToken: TradeWire.lower(buyToken), from: TradeWire.lower(from),
                                     sellAmountBeforeFee: sellAmount.decimalString)
        do {
            guard let url = try? api(chain).appendingPathComponent("quote"), let body = try? JSONEncoder().encode(request) else { return .unknown }
            _ = try await client.postKeepingRefusal(url, json: body, timeout: 8)
            return .supported
        } catch let refusal as HTTPClient.Refusal {
            guard let type = Self.errorType(refusal.body) else { return .unknown }
            return Self.unsupportedPairErrors.contains(type) ? .unsupported(type) : .supported
        } catch {
            return .unknown
        }
    }

    // MARK: appData

    public func registerAppData(_ appData: CoWAppData, chain: Chain) async throws {
        let body = try JSONEncoder().encode(["fullAppData": appData.json])
        do {
            _ = try await client.putKeepingRefusal(try api(chain).appendingPathComponent("app_data/\(appData.hashHex)"), json: body)
        } catch let refusal as HTTPClient.Refusal {
            // A recusa com motivo: o motor diz o que ja tinha entrado na rede (segunda passada da auditoria de 03/11/2026).
            if let type = Self.errorType(refusal.body) { throw CoWClientError.rejected(type) }
            throw HTTPClient.Failure.status(refusal.status)
        }
    }

    // MARK: Envio

    struct Submission: Encodable {
        let sellToken, buyToken, receiver: String
        let sellAmount, buyAmount: String
        let validTo: UInt32
        let feeAmount: String
        let kind: String
        let partiallyFillable: Bool
        let sellTokenBalance, buyTokenBalance: String
        let signingScheme: String
        let signature: String
        let from: String
        let appData: String
        let appDataHash: String
    }

    /// Confere a assinatura (65 bytes, v 27/28, recupera o dono sobre o digesto local)
    /// antes de mandar: assinatura quebrada so seria recusada pela API depois.
    static func checkSignature(_ signature: SignedTransaction, digest: [UInt8], owner: EVMAddress) throws {
        let raw = signature.raw
        guard raw.count == 65, raw[64] == 27 || raw[64] == 28, signature.id == hex(digest),
              let key = try? Secp256k1.recover(digest: digest, compact: Array(raw.prefix(64)), recoveryID: raw[64] - 27, compressed: true),
              (try? EVMAddress(publicKey: key)) == owner
        else { throw CoWClientError.malformedSignature }
    }

    static func submissionBody(_ plan: CoWLimitOrderPlan, signature: SignedTransaction) throws -> Data {
        let order = plan.order
        try checkSignature(signature, digest: Array(plan.uid.prefix(32)), owner: plan.owner)
        let submission = Submission(
            sellToken: TradeWire.lower(order.sellToken), buyToken: TradeWire.lower(order.buyToken),
            receiver: TradeWire.lower(order.receiver), sellAmount: order.sellAmount.decimalString,
            buyAmount: order.buyAmount.decimalString, validTo: order.validTo, feeAmount: "0", kind: order.kind,
            partiallyFillable: order.partiallyFillable, sellTokenBalance: order.sellTokenBalance,
            buyTokenBalance: order.buyTokenBalance, signingScheme: "eip712", signature: hex(signature.raw),
            from: TradeWire.lower(plan.owner), appData: plan.appData.json, appDataHash: plan.appData.hashHex
        )
        return try JSONEncoder().encode(submission)
    }

    /// Envia a ordem assinada. So depois que o approve (e o embrulho) confirmaram: a CoW
    /// recusa ordem sem saldo e allowance. Devolve o UID, conferido.
    public func submit(_ plan: CoWLimitOrderPlan, signature: SignedTransaction) async throws -> [UInt8] {
        let body = try Self.submissionBody(plan, signature: signature)
        let data: Data
        do {
            data = try await client.postKeepingRefusal(try api(plan.order.chain).appendingPathComponent("orders"), json: body, timeout: 15)
        } catch let refusal as HTTPClient.Refusal {
            // O motivo da CoW, para a tela dizer exatamente por que a ordem nao foi criada.
            if let type = Self.errorType(refusal.body) { throw CoWClientError.rejected(type) }
            throw HTTPClient.Failure.status(refusal.status)
        }
        guard let text = try? JSONDecoder().decode(String.self, from: data), let uid = Hex.decode(String(text.dropFirst(2))) else {
            throw CoWClientError.badResponse("uid")
        }
        guard uid == plan.uid else { throw CoWClientError.uidMismatch }
        return uid
    }

    /// O `errorType` de uma recusa da CoW (`{"errorType": "TooManyLimitOrders", ...}`), so com letras e
    /// numeros e ate 40: nada do texto livre do servidor chega a tela.
    static func errorType(_ body: Data) -> String? {
        guard let json = try? StrictJSON.parse(body), let type = try? json.field("errorType", "errorType").string("errorType") else { return nil }
        let clean = String(type.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(40))
        return clean.isEmpty ? nil : clean
    }

    // MARK: Consulta

    struct OrderResponse: Decodable {
        let uid: String
        let owner: String
        let status: String
        let invalidated: Bool?
        let sellToken, buyToken, receiver: String
        let sellAmount, buyAmount: String
        let validTo: UInt32
        let executedSellAmount: String?
        let executedBuyAmount: String?
        let creationDate: String?
        /// O resto do que a ordem assinada e: os campos listados tem de dar o digesto do UID.
        let appData: String?
        let feeAmount: String?
        let kind: String?
        let partiallyFillable: Bool?
        let sellTokenBalance: String?
        let buyTokenBalance: String?
    }

    /// "2026-10-17T12:34:56.789Z", com ou sem fracao de segundo.
    static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    static func status(_ response: OrderResponse, chain: Chain) throws -> CoWOrderStatus {
        func address(_ text: String, _ field: String) throws -> EVMAddress {
            guard text.hasPrefix("0x"), let bytes = Hex.decode(String(text.dropFirst(2))), let value = EVMAddress(bytes: bytes) else {
                throw CoWClientError.badResponse(field)
            }
            return value
        }
        func amount(_ text: String?, _ field: String) throws -> BigUInt {
            guard let value = BigUInt(decimal: text ?? "0") else { throw CoWClientError.badResponse(field) }
            return value
        }
        guard let uid = Hex.decode(String(response.uid.dropFirst(2))), uid.count == CoWProtocol.uidLength else {
            throw CoWClientError.badResponse("uid")
        }
        let owner = try address(response.owner, "owner")
        guard CoWProtocol.owner(ofUID: uid) == owner, CoWProtocol.validTo(ofUID: uid) == response.validTo else {
            throw CoWClientError.orderMismatch
        }
        // Os campos listados dao o UID: o digesto EIP-712 deles e o comeco dele. Senao a API mente nos valores
        // de uma ordem viva (a ordem "recusada" listada com 1 wei, para o dono nao cancelar), e a lista inteira
        // desta rede e recusada (terceira passada da auditoria de 03/11/2026).
        guard let appDataText = response.appData, appDataText.hasPrefix("0x"), let appData = Hex.decode(String(appDataText.dropFirst(2))),
              appData.count == 32, let kind = response.kind, let partiallyFillable = response.partiallyFillable,
              let sellTokenBalance = response.sellTokenBalance, let buyTokenBalance = response.buyTokenBalance,
              let digest = try? CoWOrder.listedDigest(
                  chain: chain, sellToken: try address(response.sellToken, "sellToken"), buyToken: try address(response.buyToken, "buyToken"),
                  receiver: try address(response.receiver, "receiver"), sellAmount: try amount(response.sellAmount, "sellAmount"),
                  buyAmount: try amount(response.buyAmount, "buyAmount"), validTo: response.validTo, appData: appData,
                  feeAmount: try amount(response.feeAmount, "feeAmount"), kind: kind, partiallyFillable: partiallyFillable,
                  sellTokenBalance: sellTokenBalance, buyTokenBalance: buyTokenBalance),
              digest == Array(uid.prefix(32))
        else { throw CoWClientError.orderMismatch }
        return CoWOrderStatus(
            uid: uid, status: CoWOrderStatus.Status(rawValue: response.status) ?? .unknown,
            invalidated: response.invalidated ?? false, owner: owner,
            sellToken: try address(response.sellToken, "sellToken"), buyToken: try address(response.buyToken, "buyToken"),
            receiver: try address(response.receiver, "receiver"),
            sellAmount: try amount(response.sellAmount, "sellAmount"), buyAmount: try amount(response.buyAmount, "buyAmount"),
            validTo: response.validTo,
            executedSellAmount: try amount(response.executedSellAmount, "executedSellAmount"),
            executedBuyAmount: try amount(response.executedBuyAmount, "executedBuyAmount"),
            creationDate: date(response.creationDate)
        )
    }

    /// `GET /orders/{uid}`. Com `expected`, recusa se a API devolver outra ordem.
    public func order(uid: [UInt8], chain: Chain, expected: CoWOrder? = nil) async throws -> CoWOrderStatus {
        let data = try await client.get(try api(chain).appendingPathComponent("orders/\(Self.hex(uid))"), timeout: 10)
        let response: OrderResponse
        do { response = try JSONDecoder().decode(OrderResponse.self, from: data) } catch { throw CoWClientError.badResponse("ordem") }
        let status = try Self.status(response, chain: chain)
        guard status.uid == uid else { throw CoWClientError.uidMismatch }
        if let expected, !status.matches(expected) { throw CoWClientError.orderMismatch }
        return status
    }

    /// O livro nao tem esta ordem (`GET /orders/{uid}` responde 404)? `true`: nao tem; `false`: tem (qualquer resposta com
    /// a ordem, mesmo que nao confira); `nil`: sem resposta que sirva.
    public func orderAbsent(uid: [UInt8], chain: Chain) async -> Bool? {
        guard let url = try? api(chain).appendingPathComponent("orders/\(Self.hex(uid))") else { return nil }
        do {
            _ = try await client.get(url, timeout: 10)
            return false
        } catch HTTPClient.Failure.status(404) {
            return true
        } catch {
            return nil
        }
    }

    /// Soma do que ainda falta vender nas ordens abertas do dono para um token: a regra
    /// de "uma ordem aberta por token vendido" (docs/seguranca.md 4.5).
    public func openSellTotal(owner: EVMAddress, sellToken: EVMAddress, chain: Chain) async throws -> BigUInt {
        try await openOrders(owner: owner, chain: chain)
            .filter { $0.sellToken == sellToken }
            .reduce(BigUInt()) { $0 + $1.remainingSellAmount }
    }

    /// As ordens abertas do dono (`GET /account/{dono}/orders`): so as do proprio dono,
    /// abertas pela API (que marca a vencida), nao invalidadas na cadeia e com o que vender, cada uma com o UID
    /// conferido (dono e validTo gravados nele). A CoW e a unica fonte do livro de ordens.
    ///
    /// Auditoria de 17/12/2026, H1: a API devolve TODAS as ordens do dono (de qualquer estado), da mais nova para a mais velha,
    /// em paginas de ate 1000 (openapi.yml do cowprotocol/services, `getUserOrdersPaginated`: "start with offset 0 and keep
    /// increasing the offset by the total number of returned results. When a response contains less than limit the last page
    /// has been reached"). Uma pagina so perdia as abertas mais velhas depois de ~1000 ordens no historico: a soma aberta ficava
    /// menor (autorizacao abaixo da soma real) e a prova "fora da lista" passava sem ler. Agora le pagina a pagina ate a que vem
    /// menor que o limite; a pagina que falha (depois da primeira) ou o teto de paginas: `CoWOwnerListIncomplete`, nunca a lista
    /// pela metade. (Auditoria 3: a leitura so termina numa pagina vazia, `pagedOpenOrders`.)
    public func openOrders(owner: EVMAddress, chain: Chain) async throws -> [CoWOrderStatus] {
        let api = try api(chain)
        let path = "account/\(TradeWire.lower(owner))/orders"
        let client = self.client
        return try await Self.pagedOpenOrders(owner: owner, chain: chain) { offset, limit in
            let url = try TradeWire.url(api, path, [("offset", "\(offset)"), ("limit", "\(limit)")])
            return try await client.get(url, timeout: 10)
        }
    }

    /// O tamanho da pagina (o maximo documentado) e o teto de paginas da lista do dono: 20 paginas sao 20.000 ordens no
    /// historico; acima disso a lista e dada como incompleta (`CoWOwnerListIncomplete`).
    public static let ownerPageLimit = 1000
    public static let ownerPageCap = 20

    /// A lista do dono lida pagina a pagina (`page(offset, limit)` traz o corpo de uma pagina). Para na primeira pagina VAZIA
    /// (auditoria 3 de 17/12/2026, INFO i: antes parava na primeira menor que `limit`, confiando que o servidor honra o limite;
    /// um servidor que devolve menos por pagina cortava a lista calado). Custa um pedido a mais por leitura. Uma ordem nova
    /// criada entre duas paginas empurra as outras uma posicao para tras: a ultima de uma pagina reaparece na seguinte e conta
    /// uma vez so (pelo UID). A primeira pagina que falha devolve o erro dela (a mesma leitura de antes); uma pagina seguinte
    /// que falha (a vazia de conferir tambem), ou `cap` paginas com ordens e a seguinte ainda com ordens, devolve
    /// `CoWOwnerListIncomplete`. Uma pagina que nao confere (UID, digesto) recusa a lista inteira, como antes.
    static func pagedOpenOrders(owner: EVMAddress, chain: Chain, limit: Int = ownerPageLimit, cap: Int = ownerPageCap,
                                page: @Sendable (_ offset: Int, _ limit: Int) async throws -> Data) async throws -> [CoWOrderStatus] {
        var open: [CoWOrderStatus] = []
        var seen = Set<[UInt8]>()
        var offset = 0
        let cap = max(cap, 1)
        // `cap` paginas com ordens e mais uma, a que confirma o fim vazia.
        for index in 0...cap {
            let data: Data
            do {
                data = try await page(offset, limit)
            } catch {
                if index == 0 || error is CancellationError { throw error }
                throw CoWOwnerListIncomplete(reason: .pageFailed, pagesRead: index)
            }
            let listed = try Self.listedPage(data, owner: owner, chain: chain)
            if listed.count == 0 { return open }
            for order in listed.open where seen.insert(order.uid).inserted { open.append(order) }
            offset += listed.count
        }
        throw CoWOwnerListIncomplete(reason: .pageCap, pagesRead: cap)
    }

    /// So as do dono, abertas, nao invalidadas e com o que vender. O relogio do aparelho nao tira nenhuma: a
    /// API marca a vencida, e o adiantado escondia uma ordem viva de Ordens abertas e da soma presa (quarta
    /// passada da auditoria de 03/11/2026).
    static func openOrders(_ data: Data, owner: EVMAddress, chain: Chain) throws -> [CoWOrderStatus] {
        try listedPage(data, owner: owner, chain: chain).open
    }

    /// Uma pagina da lista: quantas linhas ela trouxe (de qualquer estado, para saber se e a ultima) e as abertas do dono.
    static func listedPage(_ data: Data, owner: EVMAddress, chain: Chain) throws -> (count: Int, open: [CoWOrderStatus]) {
        let responses: [OrderResponse]
        do { responses = try JSONDecoder().decode([OrderResponse].self, from: data) } catch { throw CoWClientError.badResponse("ordens") }
        let open = try responses.map { try Self.status($0, chain: chain) }.filter {
            $0.owner == owner && $0.status == .open && !$0.invalidated && !$0.remainingSellAmount.isZero
        }
        return (responses.count, open)
    }

    // MARK: Cancelamento fora da cadeia

    public func cancel(uids: [[UInt8]], chain: Chain, owner: EVMAddress, signature: SignedTransaction) async throws {
        let typed = try CoWPlanner.cancellationTypedData(chain: chain, uids: uids)
        try Self.checkSignature(signature, digest: try typed.signingDigest(), owner: owner)
        struct Body: Encodable {
            let orderUids: [String]
            let signature: String
            let signingScheme: String
        }
        let body = try JSONEncoder().encode(Body(orderUids: uids.map(Self.hex), signature: Self.hex(signature.raw), signingScheme: "eip712"))
        _ = try await client.send("DELETE", try api(chain).appendingPathComponent("orders"), json: body, timeout: 15)
    }
}
