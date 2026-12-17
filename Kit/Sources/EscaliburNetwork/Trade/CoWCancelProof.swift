import EscaliburChains
import EscaliburCore
import Foundation

// A prova do cancelamento da CoW (pentest final de 07/12/2026). O `invalidateOrder(uid)` do GPv2Settlement grava
// `filledAmount[uid] = max` sem olhar o que ja estava la: depois dele, a rede nao diz mais se a ordem executou, nem quanto.
// Quem edita ou renova uma ordem monta a nova com o valor que a tela mostrava; se a antiga executou entre a tela e o
// cancelamento, o dono venderia a antiga e a nova. A prova, com a mesma maquina da 1inch (`OneInchCancelProver`):
// 1. a base B0, lida ao montar o cancelamento: `filledAmount(uid)` num bloco fixado pelo hash (EIP-1898), igual nas duas fontes;
// 2. o recibo do `invalidateOrder` nas duas fontes (sucesso, do dono para o GPv2Settlement, com o `OrderInvalidated` do UID),
//    num bloco N definitivo;
// 3. nenhum evento `Trade` do dono com este UID de B0 + 1 ate N, as duas fontes concordando.
// Um `Trade` depois do `invalidateOrder`, no mesmo bloco, reverte ("GPv2: order filled" ou o estouro da soma): qualquer
// `Trade` do UID em N veio antes dele.

extension TradeStateReader {
    /// `Trade(address indexed owner, address sellToken, address buyToken, uint256 sellAmount, uint256 buyAmount,
    /// uint256 feeAmount, bytes orderUid)` do GPv2Settlement: so o dono e indexado, o UID vai nos dados. Fixo, conferido
    /// contra keccak256 da assinatura em `CoWCancelProofTests` e na rede (Ethereum, 07/12/2026).
    static let cowTradeTopic = "0xa07a543ab8a018198e99ca0184c93fe9050a79400a0a723441f84de1d972cc17"
    /// `OrderInvalidated(address indexed owner, bytes orderUid)` do GPv2Settlement.
    static let cowInvalidatedTopic = "0x875b6cb035bbd4ac6500fabc6d1e4ca5bdc58a3e2b424ccb5c24cdbebeb009a9"

    /// O dono como topico indexado (32 bytes, minusculo).
    static func topic(_ owner: EVMAddress) -> String {
        "0x" + String(repeating: "0", count: 24) + Hex.encode(owner.bytes)
    }

    /// O `filledAmount(uid)` de agora, estrito: as duas fontes iguais; senao, erro.
    public func cowFilledAmountStrict(chain: Chain, uid: [UInt8]) async throws -> BigUInt {
        let values = try await cowFilledAmounts(chain: chain, uid: uid, block: .string("latest"))
        guard values.count >= 2, Set(values).count == 1 else { throw TradeStateError.sourcesDisagree("filledAmount") }
        return values[0]
    }

    func cowFilledAmounts(chain: Chain, uid: [UInt8], block: JSONValue) async throws -> [BigUInt] {
        let data = try Self.cowFilledAmountFunction.encodeCall([.bytes(uid)])
        return try await collect(readProviders(chain), count: 2, what: "filledAmount") { provider in
            let text = try await self.rpc(provider, chain: chain, "eth_call",
                                          [.object(["to": Self.address(CoWProtocol.settlement), "data": Self.data(data)]), block],
                                          as: String.self)
            guard let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text), bytes.count == 32 else {
                throw TradeStateError.badResponse("filledAmount")
            }
            return BigUInt(bigEndian: bytes)
        }.map(\.1)
    }

    /// A leitura da prova do cancelamento FORA DA CADEIA ("Renovar todas" na quente, pedido do dono de 14/12/2026). O
    /// `OrderCancellations` aceito pela CoW nao muda nada na rede: a ordem assinada continua valendo no contrato ate o
    /// prazo, e so o `filledAmount(uid)` diz quanto ela vendeu. Esta leitura:
    /// 1. o bloco definitivo de cada fonte (`OneInchFinality`, a mesma politica da prova da 1inch), e o MENOR deles: N,
    ///    definitivo nas duas;
    /// 2. o hash e o tempo de N nas duas fontes, iguais;
    /// 3. o tempo de N anterior a `notBefore` (a hora do aceite mais a folga, decidida pelo motor): nil, ainda nao (nada e
    ///    decidido, a espera le de novo);
    /// 4. o `filledAmount(uid)` fixado pelo hash de N (EIP-1898), igual nas duas fontes.
    /// Fontes discordando ou sem resposta: erro, e quem chama nunca trata a falta de leitura como "nao executou".
    public func cowFilledAmountFinal(chain: Chain, uid: [UInt8], notBefore: UInt64) async throws -> CoWFinalFill? {
        guard CoWProtocol.supports(chain), uid.count == CoWProtocol.uidLength else { throw TradeStateError.badResponse("uid") }
        let heights = try await LiveOneInchProof(reader: self, chain: chain).finalHeights(OneInchFinality.policy(chain))
        guard heights.count >= 2, let number = heights.min(), number > 0 else { throw TradeStateError.badResponse("bloco definitivo") }
        struct Block: Decodable, Sendable { let hash: String; let timestamp: String }
        let tag = "0x" + String(number, radix: 16)
        let headers = try await collect(readProviders(chain), count: 2, what: "eth_getBlockByNumber") { provider in
            let block = try await self.rpc(provider, chain: chain, "eth_getBlockByNumber", [.string(tag), .bool(false)], as: Block.self)
            guard block.hash.hasPrefix("0x"), Hex.decode(String(block.hash.dropFirst(2)))?.count == 32,
                  let time = BigUInt(hex: block.timestamp)?.uint64, time > 0 else { throw TradeStateError.badResponse("bloco definitivo") }
            return "\(block.hash.lowercased())|\(time)"
        }.map(\.1)
        guard headers.count >= 2, Set(headers).count == 1, let parts = headers.first?.split(separator: "|"), parts.count == 2,
              let time = UInt64(parts[1]) else { throw TradeStateError.sourcesDisagree("bloco definitivo") }
        let hash = String(parts[0])
        guard time >= notBefore else { return nil }
        let values = try await cowFilledAmounts(chain: chain, uid: uid, block: .object(["blockHash": .string(hash)]))
        guard values.count >= 2, Set(values).count == 1 else { throw TradeStateError.sourcesDisagree("filledAmount") }
        return CoWFinalFill(filled: values[0], block: number, timestamp: time)
    }

    /// O ultimo bloco, o menor de duas fontes.
    public func latestBlockNumber(chain: Chain) async throws -> UInt64 {
        let latest = try await collect(readProviders(chain), count: 2, what: "eth_blockNumber") { provider in
            try Self.hex(try await self.rpc(provider, chain: chain, "eth_blockNumber", [], as: String.self)).uint64 ?? 0
        }
        guard let head = latest.map(\.1).min(), head > 0 else { throw TradeStateError.badResponse("eth_blockNumber") }
        return head
    }

    /// A base do cancelamento da CoW (`CoWCancelBase`): um bloco um pouco atras do ultimo das duas fontes, com o mesmo hash
    /// nas duas, e o `filledAmount(uid)` nele, igual nas duas (`eth_call` fixado pelo hash, EIP-1898). Fontes discordando,
    /// erro. Ate 3 tentativas, cada uma mais atras.
    public func cowCancelBase(chain: Chain, uid: [UInt8]) async throws -> CoWCancelBase {
        guard CoWProtocol.supports(chain), uid.count == CoWProtocol.uidLength else { throw TradeStateError.badResponse("uid") }
        let head = try await latestBlockNumber(chain: chain)
        guard head > 16 else { throw TradeStateError.badResponse("eth_blockNumber") }
        for back in [UInt64(2), 6, 12] {
            let number = head - back
            let hashes = try await LiveOneInchProof(reader: self, chain: chain).blockHashes(number)
            guard Set(hashes).count == 1, let hash = hashes.first else { continue }
            let values = try await cowFilledAmounts(chain: chain, uid: uid, block: .object(["blockHash": .string(hash)]))
            guard values.count >= 2, Set(values).count == 1 else { throw TradeStateError.sourcesDisagree("filledAmount") }
            return CoWCancelBase(number: number, hash: hash, filled: values[0])
        }
        throw TradeStateError.badResponse("bloco da base")
    }

    /// A prova do cancelamento da CoW pelos RPCs de leitura da rede.
    public func cowCancelOutcome(chain: Chain, owner: EVMAddress, uid: [UInt8], transaction: String,
                                 base: CoWCancelBase) async throws -> OneInchCancelOutcome {
        try await cowCancelOutcome(chain: chain, owner: owner, uid: uid, transaction: transaction, base: base, final: false)
    }

    /// A mesma prova; `final`: com o bloco do `invalidateOrder` definitivo pela politica de antes (`OneInchFinality.finalPolicy`):
    /// a marca `proved`, o vigia das gemeas e a Escalibur Cold (pentest de 16/12/2026, F3 e F6).
    public func cowCancelOutcome(chain: Chain, owner: EVMAddress, uid: [UInt8], transaction: String,
                                 base: CoWCancelBase, final: Bool) async throws -> OneInchCancelOutcome {
        var proof = LiveOneInchProof(reader: self, chain: chain)
        proof.contract = CoWProtocol.settlement
        proof.topics = [.string(Self.cowTradeTopic), .string(Self.topic(owner))]
        proof.receiptCheck = { receipt in CoWCancelProver.invalidates(receipt, owner: owner, uid: uid) }
        return try await CoWCancelProver.outcome(proof, chain: chain, owner: owner, uid: uid, transaction: transaction, base: base,
                                                 policy: final ? OneInchFinality.finalPolicy(chain) : nil)
    }

    /// Algum `OrderFilled` desta ordem da 1inch de `from` ate `to` (inclusive), as duas fontes concordando em cada faixa
    /// (`OneInchCancelProver.filled`): a unica prova de que a ordem executou. A palavra 1 da faixa sozinha nao prova: o
    /// `cancelOrder(makerTraits, hash)` avulso, pelo site da 1inch, liga o mesmo bit sem `OrderFilled`.
    public func oneInchFilled(chain: Chain, orderHash: [UInt8], from: UInt64, to: UInt64) async throws -> Bool {
        guard OneInchProtocol.deployed(chain), orderHash.count == 32, to >= from, to - from <= OneInchCancelProver.maxSpan else {
            throw TradeStateError.badResponse("faixa")
        }
        let proof = LiveOneInchProof(reader: self, chain: chain)
        var start = from
        while start <= to {
            let end = min(start + OneInchCancelProver.logChunk - 1, to)
            if try await OneInchCancelProver.filled(proof, orderHash: orderHash, from: start, to: end, splits: 3) { return true }
            start = end + 1
        }
        return false
    }
}

/// O `filledAmount(uid)` num bloco definitivo nas duas fontes (`TradeStateReader.cowFilledAmountFinal`): o valor, o bloco e
/// o tempo dele.
public struct CoWFinalFill: Sendable, Equatable {
    public let filled: BigUInt
    public let block: UInt64
    public let timestamp: UInt64

    public init(filled: BigUInt, block: UInt64, timestamp: UInt64) {
        self.filled = filled
        self.block = block
        self.timestamp = timestamp
    }
}

/// A prova do cancelamento da CoW, sem rede (os testes a leem com fontes sinteticas).
enum CoWCancelProver {
    static func outcome(_ reading: some OneInchProofReading, chain: Chain, owner: EVMAddress, uid: [UInt8], transaction: String,
                        base: CoWCancelBase, policy: OneInchFinality.Policy? = nil) async throws -> OneInchCancelOutcome {
        guard CoWProtocol.supports(chain), uid.count == CoWProtocol.uidLength, CoWProtocol.owner(ofUID: uid) == owner else {
            throw TradeStateError.badResponse("cancelamento da CoW")
        }
        return try await OneInchCancelProver.outcome(reading, chain: chain, owner: owner, transaction: transaction,
                                                     baseNumber: base.number, baseHash: base.hash, policy: policy) {
            trades($0, owner: owner, uid: uid)
        }
    }

    /// O log e um `Trade` do GPv2Settlement, deste dono, com este UID nos dados, e nao removido por reorganizacao.
    static func trades(_ log: JSONValue, owner: EVMAddress, uid: [UInt8]) -> Bool {
        guard log["removed"]?.boolValue != true,
              let address = log["address"]?.stringValue?.lowercased(), address == "0x" + Hex.encode(CoWProtocol.settlement.bytes),
              let first = log["topics"]?[0]?.stringValue?.lowercased(), first == TradeStateReader.cowTradeTopic,
              let second = log["topics"]?[1]?.stringValue?.lowercased(), second == TradeStateReader.topic(owner),
              let data = log["data"]?.stringValue,
              let bytes = Hex.decode(data.hasPrefix("0x") ? String(data.dropFirst(2)) : data)
        else { return false }
        return dynamicBytes(bytes, word: 5) == uid
    }

    /// O recibo traz o `OrderInvalidated` deste dono com este UID, do GPv2Settlement: a transacao e o cancelamento desta
    /// ordem, e nao outra chamada do dono ao mesmo contrato.
    static func invalidates(_ receipt: JSONValue, owner: EVMAddress, uid: [UInt8]) -> Bool {
        guard case .array(let logs)? = receipt["logs"] else { return false }
        return logs.contains { log in
            guard log["removed"]?.boolValue != true,
                  let address = log["address"]?.stringValue?.lowercased(), address == "0x" + Hex.encode(CoWProtocol.settlement.bytes),
                  let first = log["topics"]?[0]?.stringValue?.lowercased(), first == TradeStateReader.cowInvalidatedTopic,
                  let second = log["topics"]?[1]?.stringValue?.lowercased(), second == TradeStateReader.topic(owner),
                  let data = log["data"]?.stringValue,
                  let bytes = Hex.decode(data.hasPrefix("0x") ? String(data.dropFirst(2)) : data)
            else { return false }
            return dynamicBytes(bytes, word: 0) == uid
        }
    }

    /// O campo `bytes` cujo deslocamento esta na palavra `word` dos dados ABI: o tamanho e os bytes, com os limites
    /// conferidos. nil se algo nao fecha.
    static func dynamicBytes(_ data: [UInt8], word: Int) -> [UInt8]? {
        let at = word * 32
        guard data.count >= at + 32, let offset = BigUInt(bigEndian: Array(data[at..<at + 32])).uint64, offset <= 4_096 else { return nil }
        let start = Int(offset)
        guard data.count >= start + 32, let length = BigUInt(bigEndian: Array(data[start..<start + 32])).uint64, length <= 1_024,
              data.count >= start + 32 + Int(length)
        else { return nil }
        return Array(data[(start + 32)..<(start + 32 + Int(length))])
    }
}
