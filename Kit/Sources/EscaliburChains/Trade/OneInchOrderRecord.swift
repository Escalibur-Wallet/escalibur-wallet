import EscaliburCore
import Foundation

// O registro local de cada ordem da 1inch que esta carteira assina, so na 1inch ou gemea de uma da CoW (revisao de seguranca de
// 07/12/2026). A chave da API vai no app e deve ser tratada como publica: qualquer um gasta a cota da conta, e a 1inch para de
// responder. Sem este registro, uma ordem viva (ate 364 dias) sumia da lista e nao tinha como ser cancelada, e o dono podia
// vender de novo. Com ele, a lista e o cancelamento na rede nao dependem da API: a linha sai do registro e da faixa lida na rede,
// e o cancelamento refaz a ordem daqui.
//
// O registro mora nos metadados cifrados (iOS e Android), nunca no arquivo da checagem de segundo plano. Nao e confiavel por si:
// quem o usa refaz o hash e passa pela conferencia de sempre (`OneInchOrder.checkSolo`) antes de mostrar ou cancelar. Sai quando
// a rede mostra a faixa fechada (duas fontes) ou quando a hora da rede passa do prazo com uma hora de folga, nunca pelo relogio
// do aparelho. A fria nunca assina ordem da 1inch e nao tem registro.

public struct OneInchOrderRecord: Codable, Equatable, Identifiable, Sendable {
    public let walletID: UUID
    public let chainID: String
    /// O hash da ordem (hex minusculo com `0x`): o id na lista e na API.
    public let orderHash: String
    public let salt: BigUInt
    public let maker: EVMAddress
    public let receiver: EVMAddress
    public let makerAsset: EVMAddress
    public let takerAsset: EVMAddress
    public let makingAmount: BigUInt
    public let takingAmount: BigUInt
    public let makerTraits: BigUInt
    /// A extensao FeeTaker inteira, em hex com `0x`.
    public let extensionData: String
    /// A faixa do invalidador (o nonce >> 8) e o prazo, os mesmos dos traits.
    public let slot: UInt64
    public let validTo: UInt32
    /// A gemea na CoW (UID hex com `0x`), na ordem nas duas.
    public let cowUID: String?
    public let createdAt: Date
    /// O cancelamento na rede que o dono mandou por este app (`cancelOrders`), a base dele (`OneInchCancelBase`) e se a prova
    /// de que chegou antes de qualquer execucao ja foi lida. Opcionais: os registros de antes nao tem.
    public var cancelTx: String?
    public var cancelBase: OneInchCancelBase?
    public var cancelProved: Bool?

    public var id: String { orderHash }

    public init(order: OneInchOrder, orderHash: [UInt8], cowUID: [UInt8]?, walletID: UUID, now: Date = Date()) {
        self.walletID = walletID
        chainID = order.chain.id
        self.orderHash = Hex.encode(orderHash, prefix: true).lowercased()
        salt = order.salt
        maker = order.maker
        receiver = order.receiver
        makerAsset = order.makerAsset
        takerAsset = order.takerAsset
        makingAmount = order.makingAmount
        takingAmount = order.takingAmount
        makerTraits = order.makerTraits
        extensionData = Hex.encode(order.extensionData, prefix: true)
        slot = OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: order.makerTraits))
        validTo = UInt32(clamping: OneInchProtocol.expiration(ofTraits: order.makerTraits))
        self.cowUID = cowUID.map { Hex.encode($0, prefix: true).lowercased() }
        createdAt = now
    }

    public var chain: Chain? { Chain.all.first { $0.id == chainID } }

    /// A ordem refeita do registro, so se a rede for da lista, a extensao decodificar e o hash refeito for o guardado.
    /// A conferencia de forma (`checkSolo`) fica com quem vai usar, contra o dono da conta.
    public var order: OneInchOrder? {
        guard let chain, let ext = Hex.decode(extensionData) else { return nil }
        let order = OneInchOrder(chain: chain, salt: salt, maker: maker, receiver: receiver, makerAsset: makerAsset, takerAsset: takerAsset,
                                 makingAmount: makingAmount, takingAmount: takingAmount, makerTraits: makerTraits, extensionData: ext)
        guard let hash = try? order.orderHash(), Hex.encode(hash, prefix: true).lowercased() == orderHash,
              OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: makerTraits)) == slot,
              OneInchProtocol.expiration(ofTraits: makerTraits) == UInt64(validTo)
        else { return nil }
        return order
    }

    public var hashBytes: [UInt8]? {
        guard let bytes = Hex.decode(orderHash), bytes.count == 32 else { return nil }
        return bytes
    }

    /// Venceu: o contrato recusa a execucao depois do prazo, pela hora do bloco. Uma hora de folga, como as gemeas.
    /// `chainTime`: a hora da rede (o menor tempo do ultimo bloco de duas fontes, como `SendEngine.expiry`); sem ela, o prazo
    /// nao aposenta nada: o relogio do aparelho adiantado tirava uma ordem viva da lista (revisao de 07/12/2026).
    public func retired(chainTime: Date?) -> Bool {
        guard let chainTime else { return false }
        return chainTime.timeIntervalSince1970 > TimeInterval(validTo) + 3_600
    }
}

/// Os registros das ordens da 1inch, as mesmas regras no iOS e no Android.
public enum OneInchOrderRecords {
    /// Guarda um registro: o mesmo hash guardado de novo nao duplica.
    public static func adding(_ record: OneInchOrderRecord, to records: [OneInchOrderRecord]?) -> [OneInchOrderRecord] {
        (records ?? []).filter { $0.orderHash != record.orderHash } + [record]
    }

    /// O cancelamento na rede do registro com este hash (a transacao e a base); a prova volta a ser lida. Sem o registro, a
    /// lista como esta.
    public static func noting(cancel transaction: String, base: OneInchCancelBase?, hash: String,
                              in records: [OneInchOrderRecord]?) -> [OneInchOrderRecord]? {
        guard var list = records, let index = list.firstIndex(where: { $0.orderHash == hash.lowercased() }) else { return records }
        list[index].cancelTx = transaction
        list[index].cancelBase = base
        list[index].cancelProved = nil
        return list
    }

    /// Os registros depois de uma leitura (a lista aberta): `closed`, os hashes que o motor viu encerrados (a faixa fechada
    /// na rede, as duas fontes, ou o prazo passado). Esses saem; o resto fica como esta (um registro gravado durante a leitura
    /// nao some). Nada fica de uma carteira fora de `wallets`.
    public static func afterRead(_ current: [OneInchOrderRecord], closed: Set<String>, wallets: Set<UUID>) -> [OneInchOrderRecord] {
        current.filter { wallets.contains($0.walletID) && !closed.contains($0.orderHash) }
    }
}
