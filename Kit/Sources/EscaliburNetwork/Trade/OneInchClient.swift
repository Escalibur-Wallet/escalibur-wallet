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
// - `GET /{rede}/fee-info` da os termos da taxa do par (a extensao FeeTaker que o livro exige). Nao e
//   confiado: o contrato da extensao e quem recebe a taxa tem de ser os compilados da rede, a taxa fica
//   no teto (`OneInchFeeTerms.maxFeeBps`), a de integrador tem de ser zero, e a whitelist so entra como
//   dado (ela so decide quem tem desconto; docs/ordem-dupla.md, "A taxa da 1inch").
//
// O que a API diz de preenchimento ("remainingMakerAmount") so serve para mostrar; quem decide
// que uma ordem executou e o leitor da rede (o bit do invalidador e o filledAmount da CoW).

public enum OneInchClientError: Error, Equatable, Sendable {
    case unsupportedChain
    case malformedSignature
    case badResponse(String)
    /// A 1inch recusou (4xx). `code`: o `code` da resposta (ex.: "INVALIDFEE"), so letras e numeros, ate 40.
    case rejected(Int, code: String? = nil)
    /// Os termos da taxa do `/fee-info` fogem do que a Escalibur aceita (o motivo, curto): nada e montado.
    case feeTermsRefused(String)
    /// Sem a chave da 1inch neste build, ou a 1inch recusou a chave.
    case relayWithoutKey
    /// O envio parou antes de qualquer byte sair do aparelho (pentest de 15/12/2026, B3): a rede fora da lista, a assinatura
    /// que nao confere, o build sem a chave, o host fora da lista, ou a vez da 1inch neste aparelho que passaria do teto
    /// (`OneInchRateLimiter`). A ordem nao chegou a 1inch: nao e recusa dela.
    case notSent
}

/// Uma ordem da 1inch como a carteira conhece, depois de conferida. A gemea de uma ordem nas duas tem a mesma forma de
/// qualquer outra: o laco com a da CoW esta so nos registros do app (`DualLimitTwin`), nunca na API.
public struct OneInchListedOrder: Sendable, Equatable {
    public let order: OneInchOrder
    public let orderHash: [UInt8]
    /// O que a API diz que falta vender. So para mostrar.
    public let remainingMakerAmount: BigUInt?
    public let createdAt: Date?

    public var nonce: UInt64 { OneInchProtocol.nonce(ofTraits: order.makerTraits) }
    public var expiration: UInt64 { OneInchProtocol.expiration(ofTraits: order.makerTraits) }
}

/// Auditoria 3 de 17/12/2026, M-B: a lista do dono na 1inch nao veio inteira (o cursor ainda apontava para mais depois do teto
/// de paginas, `OneInchClient.ownerPageCap`). Nao e veredito: a presenca fica sem resposta, a soma e as faixas conhecidas nao
/// sao montadas com a lista pela metade.
public struct OneInchOwnerListIncomplete: Error, Equatable, Sendable {
    /// Quantas paginas vieram antes de parar.
    public let pagesRead: Int
    public init(pagesRead: Int) { self.pagesRead = pagesRead }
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
    /// O orcamento da chave neste aparelho (`OneInchRateLimiter`, 15/12/2026): todo pedido a 1inch espera a vez aqui. Um so
    /// para o processo (`shared`); os testes dao o deles.
    let limiter: OneInchRateLimiter

    public init(client: HTTPClient = .shared, base: URL = Endpoints.oneInchOrderbook.baseURL, key: String? = Segredos.oneInch,
                limiter: OneInchRateLimiter = .shared) {
        self.client = client
        self.base = base
        self.key = key
        self.limiter = limiter
    }

    /// Um pedido a 1inch na vez dele (`OneInchRateLimiter`), depois de a rede e a chave passarem (o que nem sai do aparelho
    /// nao gasta a vez). O 429 de verdade da 1inch corta o ritmo do aparelho pela metade por uns minutos
    /// (`noteRateLimited`) e segue como antes para quem chamou. `patience`: sem valor, o do contexto (o lote diz que pode
    /// esperar, `OneInchRateLimiter.patience`).
    func paced<T: Sendable>(_ patience: OneInchRateLimiter.Patience? = nil, _ request: () async throws -> T) async throws -> T {
        try await limiter.acquire(patience)
        do {
            return try await request()
        } catch HTTPClient.Failure.status(429) {
            await limiter.noteRateLimited()
            throw HTTPClient.Failure.status(429)
        } catch let refusal as HTTPClient.Refusal where refusal.status == 429 {
            await limiter.noteRateLimited()
            throw refusal
        }
    }

    /// O endereco do livro na rede. Envio, lista e taxa: so com a 1inch ligada (`OneInchProtocol.supports`, o interruptor).
    /// `existingOrder`: a consulta de uma ordem ja assinada pelo hash (para cancelar na rede) usa `deployed`, e nao depende do
    /// interruptor (pentest iOS B6, 29/11/2026).
    func api(_ chain: Chain, existingOrder: Bool = false) throws -> URL {
        let allowed = existingOrder ? OneInchProtocol.deployed(chain) : OneInchProtocol.supports(chain)
        guard allowed, let id = chain.evmChainID else { throw OneInchClientError.unsupportedChain }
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
            try order.checkSolo(owner: owner)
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

    /// Pentest de 15/12/2026, F2: o teto da espera da vez no envio de uma ordem so (fora do lote, `OneInchRateLimiter.patience`
    /// da tela): uma ordem so nunca espera minutos para sair. Passado, `notSent`, como o teto do lote.
    public static let singleSubmitWait: TimeInterval = 30

    /// Envia a ordem assinada. So depois que o approve ao contrato da 1inch confirmou.
    /// O que para antes do POST (a rede, a conferencia do corpo, a chave, a vez do aparelho, o host) lanca `notSent`: nada
    /// saiu do aparelho (pentest de 15/12/2026, B3). Daqui em diante, so a resposta da 1inch (ou a falta dela).
    /// `stillSameSession` (pentest de 15/12/2026, F2): a sessao que assinou ainda e a de agora (destravada, sem travar e destravar
    /// no meio), conferida logo DEPOIS de a vez ser dada e antes de o pedido sair. Falso: `notSent`, nada saiu do aparelho.
    public func submit(_ plan: OneInchLimitOrderPlan, signature: SignedTransaction, owner: EVMAddress,
                       stillSameSession: (@Sendable () async -> Bool)? = nil) async throws {
        // A rede primeiro: com a 1inch desligada (`OneInchProtocol.enabled`), nada sai daqui.
        let url: URL
        let body: Data
        let headers: [String: String]
        do {
            url = try api(plan.order.chain)
            body = try Self.submissionBody(plan, signature: signature, owner: owner)
            headers = try self.headers()
        } catch {
            throw OneInchClientError.notSent
        }
        // O envio sempre espera a vez com a paciencia do lote (15/12/2026): a ordem ja foi assinada e as autorizacoes ja foram a
        // rede, e a recusa por pressa aqui diria "a 1inch recusou" de uma ordem que nem saiu. Passado o teto (so com o
        // aparelho inteiro acima do orcamento), ou cancelada a espera: `notSent`, sem sair do aparelho.
        // Pentest de 15/12/2026, F2: fora do lote (o contexto e o da tela), o teto e curto (`singleSubmitWait`): o POST de uma
        // ordem so nunca sai minutos depois do envio, com o app ja travado.
        let batch = OneInchRateLimiter.patience == .patient
        do {
            try await limiter.acquire(.patient, maxWait: batch ? nil : Self.singleSubmitWait)
        } catch {
            throw OneInchClientError.notSent
        }
        // F2: a vez saiu; a sessao que assinou ainda e a de agora? Travou (ou travou e destravou) durante a espera: nada sai.
        if let stillSameSession, !(await stillSameSession()) { throw OneInchClientError.notSent }
        do {
            _ = try await client.postKeepingRefusal(url, json: body, headers: headers, timeout: 15)
        } catch let refusal as HTTPClient.Refusal {
            if refusal.status == 429 { await limiter.noteRateLimited() }
            throw refusal.status == 401 ? OneInchClientError.relayWithoutKey : OneInchClientError.rejected(refusal.status, code: Self.errorCode(refusal.body))
        } catch HTTPClient.Failure.status(429) {
            await limiter.noteRateLimited()
            throw OneInchClientError.rejected(429, code: nil)
        } catch HTTPClient.Failure.hostNotAllowed {
            // O host fora da lista: barrado antes de abrir a conexao.
            throw OneInchClientError.notSent
        }
    }

    /// O `code` da recusa da 1inch (`{"code":"INVALID_FEE",...}`), so letras e numeros, ate 40: nada do
    /// texto livre da API chega a tela.
    static func errorCode(_ body: Data) -> String? {
        guard let json = try? StrictJSON.parse(body), case .string(let code)? = json.optionalField("code") else { return nil }
        let clean = String(code.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(40))
        return clean.isEmpty ? nil : clean
    }

    // MARK: Taxa

    /// Os termos da taxa da 1inch para o par, do `/fee-info`, conferidos (`feeTerms(_:chain:)`).
    public func feeTerms(chain: Chain, makerAsset: EVMAddress, takerAsset: EVMAddress, makingAmount: BigUInt,
                         takingAmount: BigUInt) async throws -> OneInchFeeTerms {
        var components = URLComponents(url: try api(chain).appendingPathComponent("fee-info"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "makerAsset", value: TradeWire.lower(makerAsset)),
            URLQueryItem(name: "takerAsset", value: TradeWire.lower(takerAsset)),
            URLQueryItem(name: "makerAmount", value: makingAmount.decimalString),
            URLQueryItem(name: "takerAmount", value: takingAmount.decimalString),
        ]
        guard let url = components.url else { throw OneInchClientError.badResponse("url") }
        let headers = try headers()
        let data: Data
        do { data = try await paced { try await client.get(url, headers: headers, timeout: 10) } } catch HTTPClient.Failure.status(401) { throw OneInchClientError.relayWithoutKey }
        return try Self.feeTerms(data, chain: chain)
    }

    /// Le a resposta do `/fee-info` sem confiar nela: `extensionAddress` tem de ser a FeeTaker compilada,
    /// `protocolFeeReceiver` o compilado da rede, `feeBps` de 1 ao teto, `whitelistDiscountPercent`
    /// inteiro de 0 a 100, nenhuma taxa de integrador, e a whitelist um mapa de enderecos (os valores, na
    /// ordem da resposta, como `Object.values` do SDK).
    static func feeTerms(_ data: Data, chain: Chain) throws -> OneInchFeeTerms {
        guard let json = try? StrictJSON.parse(data), case .object(let fields) = json else { throw OneInchClientError.badResponse("fee-info") }
        func text(_ key: String) -> String? {
            if case .string(let value)? = fields[key] { return value }
            return nil
        }
        func number(_ key: String) -> Int? {
            guard case .number(let value)? = fields[key], value.utf8.count <= 6 else { return nil }
            return Int(value)
        }
        guard let extensionAddress = address(text("extensionAddress")?.lowercased()), extensionAddress == OneInchProtocol.feeTaker else {
            throw OneInchClientError.feeTermsRefused("extensionAddress")
        }
        guard let feeReceiver = address(text("protocolFeeReceiver")?.lowercased()), feeReceiver == OneInchProtocol.protocolFeeReceiver(chain) else {
            throw OneInchClientError.feeTermsRefused("protocolFeeReceiver")
        }
        guard let feeBps = number("feeBps"), let discount = number("whitelistDiscountPercent") else { throw OneInchClientError.badResponse("fee-info") }
        // A Escalibur nunca grava taxa de integrador: se a 1inch pedir uma, nada e montado.
        if let integrator = fields["integratorFeeBps"], integrator != .null, integrator != .number("0") {
            throw OneInchClientError.feeTermsRefused("integratorFeeBps")
        }
        guard case .object(let map)? = fields["whitelist"], let ordered = orderedWhitelist(data), ordered.count == map.count,
              ordered.allSatisfy({ map[$0.key] == .string($0.value) })
        else { throw OneInchClientError.badResponse("whitelist") }
        var whitelist = [EVMAddress]()
        for pair in ordered {
            guard address(pair.key.lowercased()) != nil, let value = address(pair.value.lowercased()) else { throw OneInchClientError.badResponse("whitelist") }
            whitelist.append(value)
        }
        do {
            return try OneInchFeeTerms(feeBps: feeBps, whitelistDiscountPercent: discount, whitelist: whitelist)
        } catch {
            throw OneInchClientError.feeTermsRefused("feeBps")
        }
    }

    /// Os pares do mapa `whitelist` na ordem do texto (o `StrictJSON` guarda o mapa sem ordem). So
    /// enderecos `0x` + 40 hex dos dois lados; o resultado e conferido contra o mapa lido pelo `StrictJSON`.
    static func orderedWhitelist(_ data: Data) -> [(key: String, value: String)]? {
        let bytes = [UInt8](data)
        let marker = Array("\"whitelist\"".utf8)
        guard let start = (0...(max(0, bytes.count - marker.count))).first(where: { Array(bytes[$0..<min(bytes.count, $0 + marker.count)]) == marker })
        else { return nil }
        var index = start + marker.count
        func skip() { while index < bytes.count, [0x20, 0x09, 0x0a, 0x0d].contains(bytes[index]) { index += 1 } }
        func expect(_ byte: UInt8) -> Bool {
            skip()
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }
        func string() -> String? {
            skip()
            guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { return nil }
            let open = index + 1
            guard let close = bytes[open...].firstIndex(of: UInt8(ascii: "\"")), close - open == 42 else { return nil }
            let text = String(decoding: bytes[open..<close], as: UTF8.self)
            guard text.hasPrefix("0x"), text.dropFirst(2).allSatisfy(\.isHexDigit) else { return nil }
            index = close + 1
            return text
        }
        guard expect(UInt8(ascii: ":")), expect(UInt8(ascii: "{")) else { return nil }
        var pairs = [(key: String, value: String)]()
        skip()
        if index < bytes.count, bytes[index] == UInt8(ascii: "}") { return pairs }
        while pairs.count <= OneInchFeeTerms.maxWhitelist {
            guard let key = string(), expect(UInt8(ascii: ":")), let value = string() else { return nil }
            pairs.append((key, value))
            if expect(UInt8(ascii: "}")) { return pairs }
            guard expect(UInt8(ascii: ",")) else { return nil }
        }
        return nil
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
        /// A assinatura do dono sobre o hash (65 bytes r, s, v; ou 64, a compacta do EIP-2098).
        let signature: String?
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
        // A Escalibur grava a FeeTaker compilada como recebedor (ela repassa ao dono, gravado na extensao).
        guard let receiver = address(data.receiver), receiver == OneInchProtocol.feeTaker else { return nil }
        let extText = data.extension ?? "0x"
        guard extText.hasPrefix("0x"), let ext = Hex.decode(String(extText.dropFirst(2))) else { return nil }
        let order = OneInchOrder(chain: chain, salt: salt, maker: maker, receiver: receiver,
                                 makerAsset: makerAsset, takerAsset: takerAsset, makingAmount: making, takingAmount: taking,
                                 makerTraits: traits, extensionData: ext)
        guard (try? order.orderHash()) == hash else { return nil }
        // A extensao lida e refeita byte a byte dos proprios campos (`parseFeeExtension`): a FeeTaker e o
        // recebedor da taxa compilados, o dono como recebedor final, a taxa no teto, sem integrador e sem predicado.
        guard (try? order.checkSolo(owner: owner)) != nil else { return nil }
        return OneInchListedOrder(order: order, orderHash: hash,
                                  remainingMakerAmount: item.remainingMakerAmount.flatMap { BigUInt(decimal: $0) },
                                  createdAt: CoWClient.date(item.createDateTime))
    }

    /// A assinatura listada recupera o dono sobre o digesto (o hash da ordem, o mesmo que ele assina): 65 bytes (r, s, v com v
    /// 27, 28, 0 ou 1) ou 64 bytes (EIP-2098, o bit de cima de s e a paridade). Qualquer outra coisa nao e do dono.
    static func signedByOwner(_ text: String?, digest: [UInt8], owner: EVMAddress) -> Bool {
        guard let text, text.hasPrefix("0x"), let raw = Hex.decode(String(text.dropFirst(2))), digest.count == 32 else { return false }
        let compact: [UInt8]
        let recoveryID: UInt8
        switch raw.count {
        case 65:
            guard [0, 1, 27, 28].contains(raw[64]) else { return false }
            compact = Array(raw.prefix(64))
            recoveryID = raw[64] >= 27 ? raw[64] - 27 : raw[64]
        case 64:
            var s = Array(raw[32..<64])
            recoveryID = s[0] >> 7
            s[0] &= 0x7f
            compact = Array(raw.prefix(32)) + s
        default:
            return false
        }
        guard let key = try? Secp256k1.recover(digest: digest, compact: compact, recoveryID: recoveryID, compressed: true) else { return false }
        return (try? EVMAddress(publicKey: key)) == owner
    }

    static func list(_ data: Data, chain: Chain, owner: EVMAddress) throws -> (OneInchOrderList, next: String?) {
        let page: Page
        if let decoded = try? JSONDecoder().decode(Page.self, from: data) {
            page = decoded
            // Auditoria 4 de 17/12/2026, L-4: "tem mais" sem o cursor para pedir o resto nao e o fim da lista.
            if decoded.meta?.hasMore == true, (decoded.meta?.nextCursor ?? "").isEmpty { throw OneInchOwnerListIncomplete(pagesRead: 1) }
        } else if let items = try? JSONDecoder().decode([ListedResponse].self, from: data) {
            // L-4: a resposta sem paginas (a lista pura) so vale como a lista inteira se couber numa pagina.
            guard items.count < ownerPageSize else { throw OneInchOwnerListIncomplete(pagesRead: 1) }
            page = Page(items: items, meta: nil)
        } else {
            throw OneInchClientError.badResponse("ordens")
        }
        // Na lista, a ordem so conta se a assinatura for do dono sobre o hash recalculado: uma API hostil que inventasse ordens
        // com a forma da Escalibur inflava a soma das abertas na 1inch (e a autorizacao exata ao contrato dela).
        let orders = page.items.compactMap { item -> OneInchListedOrder? in
            guard let listed = verified(item, chain: chain, owner: owner), signedByOwner(item.signature, digest: listed.orderHash, owner: owner)
            else { return nil }
            return listed
        }
        let next = page.meta?.hasMore == true ? page.meta?.nextCursor : nil
        return (OneInchOrderList(orders: orders, unrecognized: page.items.count - orders.count), next)
    }

    /// As ordens abertas (status 1 e 2: valida, ou sem saldo ou autorizacao no momento) do dono.
    public func openOrders(owner: EVMAddress, chain: Chain) async throws -> OneInchOrderList {
        try await orders(owner: owner, chain: chain, statuses: "1,2")
    }

    /// O teto de paginas da lista do dono (100 por pagina): 2.000 ordens. Acima disso, `OneInchOwnerListIncomplete`.
    public static let ownerPageCap = 20
    public static let ownerPageSize = 100

    /// As ordens do dono nos status pedidos ("1,2" abertas; "1,2,3" com as encerradas, para achar a
    /// irma que executou). A "1,2,3" e a lista das ordens ja assinadas
    /// (a de Ordens abertas): segue onde o contrato existe (`deployed`), fora do interruptor, para nao esconder uma ordem viva.
    /// A "1,2" (a soma das abertas para uma ordem nova) segue no interruptor.
    ///
    /// Auditoria 3 de 17/12/2026, M-B: a lista NAO e pequena (a "1,2,3" traz o historico encerrado, e um lote renova centenas
    /// de ordens). Antes eram 5 paginas de 100 e o que passava disso sumia calado: a presenca dava "ausente" para uma ordem
    /// aceita que so estava depois do corte. Agora le ate `ownerPageCap` paginas; com o cursor ainda apontando para mais depois
    /// do teto, `OneInchOwnerListIncomplete` (nunca a lista pela metade). A ordem da resposta: a documentacao publica do
    /// Orderbook da 1inch (portal.1inch.dev) nao diz a ordem padrao, e o SDK oficial (github.com/1inch/limit-order-sdk,
    /// src/api/api.ts, `getOrdersByMaker`) nao manda `sortBy` (valores 'createDateTime' | 'takerRate' | 'makerRate' |
    /// 'makerAmount' | 'takerAmount', types.ts `SortKey`), com paginas por cursor (`meta.hasMore`, `meta.nextCursor`,
    /// limit padrao 100, pager.ts). Lido em 17/12/2026. Por isso nada aqui supoe ordem: a lista so vale inteira, e quem
    /// procura um hash que nao esta nela pergunta pelo hash (`EVMTradeEngine.orderPresence`).
    public func orders(owner: EVMAddress, chain: Chain, statuses: String) async throws -> OneInchOrderList {
        guard ["1,2", "1,2,3"].contains(statuses) else { throw OneInchClientError.badResponse("status") }
        var orders = [OneInchListedOrder]()
        var unrecognized = 0
        var cursor: String?
        // Auditoria 4 de 17/12/2026, L-4: cada ordem conta uma vez (um servidor que repete uma pagina multiplicava a soma das
        // abertas e a autorizacao "exata"), e o cursor repetido e lista incompleta (nunca a lista dada por inteira).
        var hashes = Set<[UInt8]>()
        var cursors = Set<String>()
        for index in 0..<Self.ownerPageCap {
            var components = URLComponents(url: try api(chain, existingOrder: statuses == "1,2,3").appendingPathComponent("address/\(TradeWire.lower(owner))"), resolvingAgainstBaseURL: false)!
            var query = [URLQueryItem(name: "statuses", value: statuses), URLQueryItem(name: "limit", value: "\(Self.ownerPageSize)")]
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            components.queryItems = query
            guard let url = components.url else { throw OneInchClientError.badResponse("url") }
            let headers = try headers()
            let data: Data
            // Cada pagina e um pedido, e espera a vez dele.
            do { data = try await paced { try await client.get(url, headers: headers, timeout: 10) } } catch HTTPClient.Failure.status(401) { throw OneInchClientError.relayWithoutKey }
            let (page, next): (OneInchOrderList, String?)
            do { (page, next) = try Self.list(data, chain: chain, owner: owner) } catch is OneInchOwnerListIncomplete {
                throw OneInchOwnerListIncomplete(pagesRead: index + 1)
            }
            for order in page.orders where hashes.insert(order.orderHash).inserted { orders.append(order) }
            unrecognized += page.unrecognized
            guard let next else { return OneInchOrderList(orders: orders, unrecognized: unrecognized) }
            guard cursors.insert(next).inserted else { throw OneInchOwnerListIncomplete(pagesRead: index + 1) }
            // M-B: o cursor ainda aponta para mais depois da ultima pagina permitida: a lista nao veio inteira.
            guard index + 1 < Self.ownerPageCap else { throw OneInchOwnerListIncomplete(pagesRead: index + 1) }
            cursor = next
        }
        throw OneInchOwnerListIncomplete(pagesRead: Self.ownerPageCap)
    }

    /// Uma ordem pelo hash, conferida. Nil se a API nao conhece ou se nao confere.
    public func order(hash: [UInt8], owner: EVMAddress, chain: Chain) async throws -> OneInchListedOrder? {
        let url = try api(chain, existingOrder: true).appendingPathComponent("order/\(Self.hex(hash))")
        let headers = try headers()
        let data = try await paced { try await client.get(url, headers: headers, timeout: 10) }
        guard let item = try? JSONDecoder().decode(ListedResponse.self, from: data) else { throw OneInchClientError.badResponse("ordem") }
        guard let listed = Self.verified(item, chain: chain, owner: owner), listed.orderHash == hash else { return nil }
        return listed
    }
}
