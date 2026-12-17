import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// FIX 9a (17/12/2026): a leitura do contrato no "Renovar todas". O token comprado fora da lista entra no lote com a MESMA
/// leitura da revisao de uma ordem so (`ContractReading.read`, so quando `ContractReading.readsOnTrade` do comprado), lida uma
/// vez por (rede, token) na montagem, ate 4 ao mesmo tempo, e guardada para a rodada. A linha so fica de fora pelo que a
/// revisao de uma ordem so recusaria: a venda barrada no teste (`refusesTrade`) e o risco alto sem o aceite (`riskConsent`).
/// A leitura que falha e lida de novo uma vez; falhando de novo, so as linhas daquele token ficam de fora, com o motivo
/// "Não deu para ler o contrato agora." (a revisao de uma ordem so deixaria seguir em Atencao; o lote, sem a tela do cartao
/// na frente de cada ordem, nao).
public enum RenewContractScans {
    /// O que tira uma linha do lote pela leitura.
    public enum Block: Sendable, Equatable, Hashable {
        /// A venda barrada no teste: a revisao de uma ordem so nao compra (o texto do cartao).
        case refused
        /// Risco alto e o dono nao marcou o aceite (o texto do aceite do cartao).
        case notAccepted
        /// A leitura nao veio nem na segunda vez.
        case unreadable
    }

    /// Um token lido: a rede, o token, o cartao (nil: nao deu para ler, nem na segunda) e as linhas do lote que o compram.
    public struct Group: Sendable, Equatable, Identifiable {
        public let chain: Chain
        public let asset: Asset
        public let card: ContractReadingCard?
        public let rowIDs: [String]
        public var id: String { RenewContractScans.key(chainID: chain.id, assetID: asset.id) }

        public init(chain: Chain, asset: Asset, card: ContractReadingCard?, rowIDs: [String]) {
            self.chain = chain
            self.asset = asset
            self.card = card
            self.rowIDs = rowIDs
        }

        /// O que tira as linhas deste token, com o aceite dado ou nao. Nil: entram.
        public func block(accepted: Bool) -> Block? { RenewContractScans.block(card, accepted: accepted) }
        /// Pede o aceite (risco alto sem a venda barrada), como a caixa do cartao na revisao de uma ordem so.
        public var asksConsent: Bool { card?.riskConsent != nil }
    }

    /// Um pedido de leitura: o token comprado e a maior compra das linhas dele, na moeda da rede (nil sem preco). A maior: o
    /// cartao diz "maior que o testado" se qualquer linha passar do testado.
    public struct Request: Sendable {
        public let chain: Chain
        public let asset: Asset
        public let purchase: BigUInt?
        public let rowIDs: [String]
        public var id: String { RenewContractScans.key(chainID: chain.id, assetID: asset.id) }

        public init(chain: Chain, asset: Asset, purchase: BigUInt?, rowIDs: [String]) {
            self.chain = chain
            self.asset = asset
            self.purchase = purchase
            self.rowIDs = rowIDs
        }
    }

    public static let width = 4
    public static let retryPause: Duration = .seconds(2)

    public static func key(chainID: String, assetID: String) -> String { "\(chainID)|\(assetID.lowercased())" }

    /// O comprado que a revisao de uma ordem so le (EVM ou Solana, fora da lista).
    public static func needs(_ buy: Asset) -> Bool { ContractReading.readsOnTrade(buy) }

    /// A mesma regra de `TradeContractReading.blocks` da revisao de uma ordem so, mais a leitura que nao veio.
    public static func block(_ card: ContractReadingCard?, accepted: Bool) -> Block? {
        guard let card, card.phase != .failed, card.phase != .reading else { return .unreadable }
        if card.refusesTrade != nil { return .refused }
        if card.riskConsent != nil, !accepted { return .notAccepted }
        return nil
    }

    /// Junta as linhas por (rede, token comprado), so as que pedem a leitura; a compra de cada grupo e a maior das linhas.
    public static func requests(_ rows: [(rowID: String, chain: Chain, buy: Asset, purchase: BigUInt?)]) -> [Request] {
        var order: [String] = []
        var grouped: [String: (chain: Chain, asset: Asset, purchase: BigUInt?, rows: [String])] = [:]
        for row in rows where needs(row.buy) {
            let key = key(chainID: row.chain.id, assetID: row.buy.id)
            if var group = grouped[key] {
                group.rows.append(row.rowID)
                if let purchase = row.purchase { group.purchase = max(group.purchase ?? 0, purchase) }
                grouped[key] = group
            } else {
                order.append(key)
                grouped[key] = (row.chain, row.buy, row.purchase, [row.rowID])
            }
        }
        return order.compactMap { key in
            guard let group = grouped[key] else { return nil }
            return Request(chain: group.chain, asset: group.asset, purchase: group.purchase, rowIDs: group.rows)
        }
    }

    /// Le cada token uma vez, ate `width` ao mesmo tempo; a leitura que falha (ou nao vem) e lida de novo uma vez, depois de
    /// `retryPause`. `read`: o `ContractReading.read` do app (o teste passa outro).
    public static func scan(
        _ requests: [Request], width: Int = width, retryPause: Duration = retryPause,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        read: @escaping @Sendable (Asset, BigUInt?) async -> ContractReadingCard? = { asset, purchase in
            await ContractReading.read(asset, flaggedBySource: false, purchase: purchase)
        }
    ) async -> [Group] {
        let cards = (try? await OrderedReads.run(count: requests.count, width: width) { index -> ContractReadingCard? in
            let request = requests[index]
            if let card = await read(request.asset, request.purchase), card.phase == .done { return card }
            await sleep(retryPause)
            guard let card = await read(request.asset, request.purchase), card.phase == .done else { return nil }
            return card
        }) ?? requests.map { _ in nil }
        return zip(requests, cards).map { Group(chain: $0.chain, asset: $0.asset, card: $1, rowIDs: $0.rowIDs) }
    }
}

/// M6 (bug hunt de 17/12/2026): a pergunta "a CoW negocia este par?" no inicio do lote, uma vez por (rede, vendido, comprado)
/// e ate 4 ao mesmo tempo (antes, linha por linha, uma atras da outra). A que nao respondeu e perguntada de novo uma vez;
/// sem resposta nas duas, a linha fica de fora com `pairSupportUnanswered` (a antiga nao e cancelada).
public enum RenewPairProbes {
    public struct Pair: Hashable, Sendable {
        public let chainID: String
        public let sell: String
        public let buy: String

        public init(chainID: String, sell: String, buy: String) {
            self.chainID = chainID
            self.sell = sell.lowercased()
            self.buy = buy.lowercased()
        }
    }

    public static let width = 4

    /// Pergunta cada par uma vez (os de `known` nao sao perguntados de novo); devolve so os que responderam.
    public static func ask(
        _ pairs: [Pair], known: [Pair: LimitOrderPairSupport] = [:], width: Int = width,
        ask: @escaping @Sendable (Pair) async -> LimitOrderPairSupport?
    ) async -> [Pair: LimitOrderPairSupport] {
        var seen = Set(known.keys)
        let wanted = pairs.filter { seen.insert($0).inserted }
        let answers = (try? await OrderedReads.run(count: wanted.count, width: width) { index -> LimitOrderPairSupport? in
            if let first = await ask(wanted[index]) { return first }
            return await ask(wanted[index])
        }) ?? wanted.map { _ in nil }
        var result = known
        for (pair, answer) in zip(wanted, answers) { if let answer { result[pair] = answer } }
        return result
    }
}
