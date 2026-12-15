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
    /// A assinatura desta ordem pode ter saido do aparelho (14/12/2026)? O registro e gravado antes de qualquer envio (a
    /// autorizacao, a espera da confirmacao, a CoW), e o app fechado ou morto no meio deixava uma "ordem da 1inch" que ninguem
    /// recebeu: a faixa segue aberta na rede, e a lista a mostrava viva (o dono achava que estava nos dois livros, e o
    /// cancelamento custava a taxa a toa).
    /// - false: gravado antes do envio, e a assinatura ainda nao foi a 1inch. Vale so enquanto um envio deste processo o tem em
    ///   curso (`OneInchOrderRecords.SendState`); fora disso, a assinatura so existiu na memoria de um processo que acabou, e
    ///   o registro sai (`OneInchOrderRecords.neverSent`).
    /// - true: gravado logo ANTES do POST a 1inch. Pode estar com ela (a resposta incerta e a razao de o registro existir).
    /// - nil: os registros de antes desta versao e os gravados sem a marca (o lote do "Renovar todas"): pode ter saido, como
    ///   sempre.
    /// So passa de "nao saiu" para "pode ter saido", nunca o contrario (`OneInchOrderRecords.adding`).
    public var attempted: Bool?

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
    /// Guarda um registro: o mesmo hash guardado de novo nao duplica. A marca de que a ordem pode ter saido
    /// (`attempted`, verdadeiro ou nil) nunca volta a "nao saiu": o "Enviar de novo" grava o registro outra vez antes do envio,
    /// e a ordem ja pode estar com a 1inch desde a primeira tentativa (14/12/2026). Os registros que nunca sairam
    /// (`neverSent`) saem junto.
    public static func adding(_ record: OneInchOrderRecord, to records: [OneInchOrderRecord]?,
                              state: SendState = .shared) -> [OneInchOrderRecord] {
        var record = record
        let list = records ?? []
        if record.attempted == false, let stored = list.first(where: { $0.orderHash == record.orderHash }), stored.attempted != false {
            record.attempted = stored.attempted
        }
        return list.filter { $0.orderHash != record.orderHash && !neverSent($0, state: state) } + [record]
    }

    /// O registro gravado antes do envio cuja assinatura nunca saiu do aparelho (14/12/2026): marcado como nao enviado
    /// (`attempted` falso), sem envio deste processo em curso com ele e sem tentativa deste processo (`SendState`). A
    /// assinatura so existiu na memoria do processo que montou o envio, e ninguem a recebeu: o registro nao e uma ordem, e
    /// nenhum leitor o trata como uma (a lista, as somas do saldo e da autorizacao, as faixas conhecidas, as gemeas, o
    /// "Renovar todas"). Os de antes desta versao (nil) e os tentados (verdadeiro) nunca entram aqui.
    public static func neverSent(_ record: OneInchOrderRecord, state: SendState = .shared) -> Bool {
        record.attempted == false && state.idle(record.orderHash)
    }

    /// O mesmo para o registro das gemeas, pela marca da ordem da 1inch dele (`DualLimitTwin.oneInchAttempted`).
    public static func neverSent(_ twin: DualLimitTwin, state: SendState = .shared) -> Bool {
        twin.oneInchAttempted == false && state.idle(twin.oneInchHash.lowercased())
    }

    /// Os envios da 1inch deste processo (14/12/2026): os hashes em curso (do comeco do envio ate a resposta) e os ja tentados
    /// (a assinatura foi, ou pode ter ido, a 1inch). Nunca vai a disco: morto o processo, o registro gravado como nao enviado
    /// e que nunca chegou a ser marcado como tentado e o de uma assinatura que ninguem recebeu. O app usa o do processo
    /// (`shared`); os testes, cada motor o seu.
    public final class SendState: @unchecked Sendable {
        public static let shared = SendState()

        private let lock = NSLock()
        private var sending: [String: Int] = [:]
        private var tried: Set<String> = []

        public init() {}

        /// O envio comecou (o motor, antes de qualquer transacao); `end` quando ele termina, de qualquer jeito.
        public func begin(_ hash: String) {
            lock.withLock { sending[hash.lowercased(), default: 0] += 1 }
        }

        public func end(_ hash: String) {
            lock.withLock {
                let key = hash.lowercased()
                guard let count = sending[key] else { return }
                sending[key] = count > 1 ? count - 1 : nil
            }
        }

        /// A assinatura vai a 1inch agora (o motor, logo antes do POST): dali em diante, neste processo, a ordem pode estar
        /// com ela, mesmo que a gravacao da marca no registro seja recusada.
        /// Devolve se esta chamada anotou (o hash ainda nao estava como tentado).
        @discardableResult
        public func noteAttempted(_ hash: String) -> Bool {
            lock.withLock { tried.insert(hash.lowercased()).inserted }
        }

        /// Pentest de 15/12/2026, N5: o envio que anotou o hash parou antes de sair do aparelho (`OneInchClientError.notSent`, no
        /// primeiro envio): a ordem nunca foi tentada, e o hash deixa de contar como tentado neste processo. So quem anotou
        /// (`noteAttempted` devolveu verdadeiro) chama.
        public func forgetAttempt(_ hash: String) {
            _ = lock.withLock { tried.remove(hash.lowercased()) }
        }

        /// Nenhum envio deste processo tem esta ordem em curso, e nenhum a tentou.
        public func idle(_ hash: String) -> Bool {
            lock.withLock {
                let key = hash.lowercased()
                return sending[key] == nil && !tried.contains(key)
            }
        }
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
    /// nao some). Nada fica de uma carteira fora de `wallets`. Os que nunca sairam do aparelho (`neverSent`) saem tambem.
    public static func afterRead(_ current: [OneInchOrderRecord], closed: Set<String>, wallets: Set<UUID>,
                                 state: SendState = .shared) -> [OneInchOrderRecord] {
        current.filter { wallets.contains($0.walletID) && !closed.contains($0.orderHash) && !neverSent($0, state: state) }
    }
}
