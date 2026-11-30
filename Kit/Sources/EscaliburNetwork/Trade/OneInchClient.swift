import EscaliburChains
import EscaliburCore
import Foundation

// O livro de ordens da 1inch (Orderbook API v4.1), direto, com a chave da Escalibur (fora do
// repositorio, `Segredos`). Nada do que a API devolve e aceito sem conferir aqui:
//
// - `POST /{rede}` envia `{orderHash, signature, data}`. O hash e o que o aparelho
//   calculou e a assinatura e conferida (recupera o dono) antes de sair.
// - `GET /{rede}/address/{dono}` lista. Cada ordem listada e refeita dos campos
//   devolvidos, o hash recalculado tem de ser o `orderHash` da resposta, o `maker` e o dono, e
//   a forma tem de ser uma das duas da Escalibur (irma da CoW ou so 1inch). O que nao passa nao
//   aparece como ordem da carteira: conta como "nao reconhecida".
// - `GET /{rede}/order/{hash}` consulta uma, com a mesma conferencia.
//
// O que a API diz de preenchimento ("remainingMakerAmount") so serve para mostrar; quem decide
// que uma ordem executou e o leitor da rede (o bit do invalidador e o filledAmount da CoW).

public enum OneInchClientError: Error, Equatable, Sendable {
    case unsupportedChain
    case malformedSignature
    case badResponse(String)
    case rejected(Int)
    /// Sem a chave da 1inch neste build, ou a 1inch recusou a chave.
    case relayWithoutKey
}

/// Uma ordem da 1inch como a carteira conhece, depois de conferida.
public struct OneInchListedOrder: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// Irma de uma ordem da CoW (o UID dela).
        case sibling(cowUID: [UInt8])
        case solo
    }

    public let order: OneInchOrder
    public let orderHash: [UInt8]
    public let kind: Kind
    /// O que a API diz que falta vender. So para mostrar.
    public let remainingMakerAmount: BigUInt?
    public let createdAt: Date?

    public var nonce: UInt64 { OneInchProtocol.nonce(ofTraits: order.makerTraits) }
    public var expiration: UInt64 { OneInchProtocol.expiration(ofTraits: order.makerTraits) }
}

public struct OneInchOrderList: Sendable, Equatable {
    public let orders: [OneInchListedOrder]
    /// Ordens deste dono que a API listou e nao tem a forma da Escalibur (ou nao conferem).
    public let unrecognized: Int
}

public struct OneInchClient: Sendable {
    let client: HTTPClient
    let base: URL

    let key: String?

    public init(client: HTTPClient = .shared, base: URL = Endpoints.oneInchOrderbook.baseURL, key: String? = Segredos.oneInch) {
        self.client = client
        self.base = base
        self.key = key
    }

    func api(_ chain: Chain) throws -> URL {
        guard OneInchProtocol.supports(chain), let id = chain.evmChainID else { throw OneInchClientError.unsupportedChain }
        return base.appendingPathComponent("\(id)")
    }

    /// A chave vai so no cabecalho, nunca na URL. Sem chave (build sem `Segredos`), a 1inch fica de fora.
    func headers() throws -> [String: String] {
        guard let key, !key.isEmpty else { throw OneInchClientError.relayWithoutKey }
        return ["Authorization": "Bearer \(key)", "Accept": "application/json"]
    }

    static func hex(_ bytes: [UInt8]) -> String { Hex.encode(bytes, prefix: true) }

    // MARK: Envio

    struct Submission: Encodable {
        struct OrderData: Encodable {
            let salt, maker, receiver, makerAsset, takerAsset, makingAmount, takingAmount, makerTraits, `extension`: String
        }
        let orderHash: String
        let signature: String
        let data: OrderData
    }

    static func submissionBody(_ plan: OneInchLimitOrderPlan, signature: SignedTransaction, owner: EVMAddress) throws -> Data {
        let order = plan.order
        guard order.maker == owner, (try order.orderHash()) == plan.orderHash else { throw OneInchClientError.malformedSignature }
        // A mesma conferencia de antes de assinar, de novo antes de enviar.
        do {
            if let uid = plan.cowUID { try order.check(owner: owner, cowUID: uid) } else { try order.checkSolo(owner: owner) }
        } catch { throw OneInchClientError.malformedSignature }
        let raw = signature.raw
        guard raw.count == 65, raw[64] == 27 || raw[64] == 28, signature.id == hex(plan.orderHash),
              let key = try? Secp256k1.recover(digest: plan.orderHash, compact: Array(raw.prefix(64)), recoveryID: raw[64] - 27, compressed: true),
              (try? EVMAddress(publicKey: key)) == owner
        else { throw OneInchClientError.malformedSignature }
        let body = Submission(
            orderHash: hex(plan.orderHash), signature: hex(raw),
            data: .init(salt: order.salt.decimalString, maker: TradeWire.lower(order.maker), receiver: TradeWire.lower(order.receiver),
                        makerAsset: TradeWire.lower(order.makerAsset), takerAsset: TradeWire.lower(order.takerAsset),
                        makingAmount: order.makingAmount.decimalString, takingAmount: order.takingAmount.decimalString,
                        makerTraits: order.makerTraits.decimalString, extension: hex(order.extensionData))
        )
        return try JSONEncoder().encode(body)
    }

    /// Envia a ordem assinada. So depois que o approve ao contrato da 1inch confirmou.
    public func submit(_ plan: OneInchLimitOrderPlan, signature: SignedTransaction, owner: EVMAddress) async throws {
        // A rede primeiro: com a 1inch desligada (`OneInchProtocol.enabled`), nada sai daqui.
        let url = try api(plan.order.chain)
        let body = try Self.submissionBody(plan, signature: signature, owner: owner)
        do {
            _ = try await client.postKeepingRefusal(url, json: body, headers: try headers(), timeout: 15)
        } catch let refusal as HTTPClient.Refusal {
            throw refusal.status == 401 ? OneInchClientError.relayWithoutKey : OneInchClientError.rejected(refusal.status)
        }
    }

    // MARK: Consulta

    struct ListedResponse: Decodable {
        struct OrderData: Decodable {
            let salt, maker, makerAsset, takerAsset, makingAmount, takingAmount: String
            let receiver: String?
            let makerTraits: String?
            let `extension`: String?
        }
        let orderHash: String
        let data: OrderData
        let remainingMakerAmount: String?
        let createDateTime: String?
    }

    struct Page: Decodable {
        struct Meta: Decodable { let hasMore: Bool?; let nextCursor: String? }
        let items: [ListedResponse]
        let meta: Meta?
    }

    static func address(_ text: String?) -> EVMAddress? {
        guard let text, text.count == 42, text.hasPrefix("0x"), let bytes = Hex.decode(String(text.dropFirst(2))) else { return nil }
        return EVMAddress(bytes: bytes)
    }

    /// Refaz a ordem a partir do que a API devolveu e so a aceita se for da Escalibur e do dono.
    static func verified(_ item: ListedResponse, chain: Chain, owner: EVMAddress) -> OneInchListedOrder? {
        let data = item.data
        guard let maker = address(data.maker), maker == owner,
              let makerAsset = address(data.makerAsset), let takerAsset = address(data.takerAsset),
              let salt = BigUInt(decimal: data.salt), let making = BigUInt(decimal: data.makingAmount),
              let taking = BigUInt(decimal: data.takingAmount), let traits = BigUInt(decimal: data.makerTraits ?? "0"),
              item.orderHash.hasPrefix("0x"), let hash = Hex.decode(String(item.orderHash.dropFirst(2))), hash.count == 32
        else { return nil }
        // A Escalibur grava o dono como recebedor; zero (que o contrato le como o dono) nao e forma nossa.
        guard let receiver = address(data.receiver) else { return nil }
        let extText = data.extension ?? "0x"
        guard extText.hasPrefix("0x"), let ext = Hex.decode(String(extText.dropFirst(2))) else { return nil }
        let order = OneInchOrder(chain: chain, salt: salt, maker: maker, receiver: receiver,
                                 makerAsset: makerAsset, takerAsset: takerAsset, makingAmount: making, takingAmount: taking,
                                 makerTraits: traits, extensionData: ext)
        guard (try? order.orderHash()) == hash else { return nil }
        let kind: OneInchListedOrder.Kind
        if ext.isEmpty {
            guard (try? order.checkSolo(owner: owner)) != nil else { return nil }
            kind = .solo
        } else {
            guard let uid = OneInchProtocol.cowUID(ofExtension: ext), (try? order.check(owner: owner, cowUID: uid)) != nil else { return nil }
            kind = .sibling(cowUID: uid)
        }
        return OneInchListedOrder(order: order, orderHash: hash, kind: kind,
                                  remainingMakerAmount: item.remainingMakerAmount.flatMap { BigUInt(decimal: $0) },
                                  createdAt: CoWClient.date(item.createDateTime))
    }

    static func list(_ data: Data, chain: Chain, owner: EVMAddress) throws -> (OneInchOrderList, next: String?) {
        let page: Page
        if let decoded = try? JSONDecoder().decode(Page.self, from: data) {
            page = decoded
        } else if let items = try? JSONDecoder().decode([ListedResponse].self, from: data) {
            page = Page(items: items, meta: nil)
        } else {
            throw OneInchClientError.badResponse("ordens")
        }
        let orders = page.items.compactMap { verified($0, chain: chain, owner: owner) }
        let next = page.meta?.hasMore == true ? page.meta?.nextCursor : nil
        return (OneInchOrderList(orders: orders, unrecognized: page.items.count - orders.count), next)
    }

    /// As ordens abertas (status 1 e 2: valida, ou sem saldo ou autorizacao no momento) do dono.
    public func openOrders(owner: EVMAddress, chain: Chain) async throws -> OneInchOrderList {
        try await orders(owner: owner, chain: chain, statuses: "1,2")
    }

    /// As ordens do dono nos status pedidos ("1,2" abertas; "1,2,3" com as encerradas, para achar a
    /// irma que executou). Ate 5 paginas de 100; a lista da carteira e pequena.
    public func orders(owner: EVMAddress, chain: Chain, statuses: String) async throws -> OneInchOrderList {
        guard ["1,2", "1,2,3"].contains(statuses) else { throw OneInchClientError.badResponse("status") }
        var orders = [OneInchListedOrder]()
        var unrecognized = 0
        var cursor: String?
        for _ in 0..<5 {
            var components = URLComponents(url: try api(chain).appendingPathComponent("address/\(TradeWire.lower(owner))"), resolvingAgainstBaseURL: false)!
            var query = [URLQueryItem(name: "statuses", value: statuses), URLQueryItem(name: "limit", value: "100")]
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            components.queryItems = query
            guard let url = components.url else { throw OneInchClientError.badResponse("url") }
            let data: Data
            do { data = try await client.get(url, headers: try headers(), timeout: 10) } catch HTTPClient.Failure.status(401) { throw OneInchClientError.relayWithoutKey }
            let (page, next) = try Self.list(data, chain: chain, owner: owner)
            orders += page.orders
            unrecognized += page.unrecognized
            guard let next else { break }
            cursor = next
        }
        return OneInchOrderList(orders: orders, unrecognized: unrecognized)
    }

    /// Uma ordem pelo hash, conferida. Nil se a API nao conhece ou se nao confere.
    public func order(hash: [UInt8], owner: EVMAddress, chain: Chain) async throws -> OneInchListedOrder? {
        let data = try await client.get(try api(chain).appendingPathComponent("order/\(Self.hex(hash))"), headers: try headers(), timeout: 10)
        guard let item = try? JSONDecoder().decode(ListedResponse.self, from: data) else { throw OneInchClientError.badResponse("ordem") }
        guard let listed = Self.verified(item, chain: chain, owner: owner), listed.orderHash == hash else { return nil }
        return listed
    }
}
