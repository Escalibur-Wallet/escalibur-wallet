import EscaliburChains
import EscaliburCore
import Foundation

/// O lote do XRP Ledger e da Stellar (revisoes/ordem-limite-cold/lote-xrp-stellar.md, fechado pelo firmware em 27/11/2026):
/// muitas transacoes da mesma conta num pedido so, uma revisao no aparelho (resumo e uma pagina por item), a passphrase
/// digitada uma vez, e a volta ESCL com uma assinatura por transacao. Tudo ou nada: so com TODAS as assinaturas conferidas
/// contra a chave da conta alguma transacao vai para a rede, e na ordem das sequencias.
///
/// O pacote e o v2 do lote EVM (`ColdBatch`), tipo 03, com a familia 06 (XRP) ou 07 (Stellar): o registro 10 (rede 0, o
/// caminho, o numero de paginas), e por transacao o `RippleSignTx` (31) ou o `StellarSignTx` (41) seguido das operacoes (42,
/// tipo de 2 B + protobuf), as mesmas mensagens do pedido v1 de cada transacao.
public enum ColdLedgerBatch {
    /// Os tetos do aparelho (lote-xrp-stellar.md 1).
    public static let maximumXRPTransactions = 64
    public static let maximumStellarTransactions = 16
    public static let maximumStellarOperations = 100
    /// O conteudo de um registro (lote.md 1).
    static let maximumRecord = 8_192

    /// A mascara de `Features.escalibur_batch_ledgers` (campo 202).
    public static let xrpMask: UInt32 = 1
    public static let stellarMask: UInt32 = 2

    /// O aparelho le o lote desta rede: so com o anuncio dele (`ColdAccounts.ledgerBatches`).
    public static func supported(by mask: UInt32?, chain: Chain) -> Bool {
        guard let mask else { return false }
        switch chain.family {
        case .xrpl: return mask & xrpMask != 0
        case .stellar: return mask & stellarMask != 0
        default: return false
        }
    }

    /// O que vai num lote: as transacoes da mesma conta, na ordem das sequencias, e o pedido v1 de cada uma (montado por
    /// `ColdOrderBuilder` sobre o plano dela, com a carteira do aparelho).
    public struct Plan: Sendable {
        public let chain: Chain
        public let wallet: ColdOrder.Wallet
        public let transactions: [any SignableTransaction]
        public let orders: [ColdOrder]

        public init(chain: Chain, wallet: ColdOrder.Wallet, transactions: [any SignableTransaction], orders: [ColdOrder]) {
            self.chain = chain
            self.wallet = wallet
            self.transactions = transactions
            self.orders = orders
        }

        /// As paginas da revisao: XRP, uma por transacao; Stellar, uma por operacao.
        public var items: Int { orders.reduce(0) { $0 + max(1, $1.answers.count) } }
    }

    /// O pacote do lote. Recusa antes de qualquer toque o que o aparelho recusaria: outra rede, outra conta ou outra
    /// carteira, sequencia que nao segue, um teto passado, um pagamento (o lote e so de ordem, cancelamento, confianca e
    /// troca).
    public static func package(_ plan: Plan) throws -> [UInt8] {
        typealias R = ColdBatch.Refusal
        guard !plan.orders.isEmpty, plan.orders.count == plan.transactions.count else { throw R.empty }
        let family: ColdOrder.Family
        let path: [UInt32]
        switch plan.chain.family {
        case .xrpl:
            family = .xrp
            let txs = try plan.transactions.map { tx -> XRPLTransaction in
                guard let xrp = tx as? XRPLTransaction else { throw R.transactionOutOfShape }
                return xrp
            }
            guard txs.count <= maximumXRPTransactions else { throw R.tooMany }
            path = txs[0].signer.path.components
            for (index, tx) in txs.enumerated() {
                guard tx.signer == txs[0].signer, index == 0 || tx.sequence == txs[index - 1].sequence &+ 1, tx.sequence > 0 else {
                    throw R.transactionOutOfShape
                }
                if case .payment = tx.body { throw R.transactionNotBatchable(index) }
            }
        case .stellar:
            family = .stellar
            let txs = try plan.transactions.map { tx -> StellarTransaction in
                guard let stellar = tx as? StellarTransaction else { throw R.transactionOutOfShape }
                return stellar
            }
            guard txs.count <= maximumStellarTransactions, plan.items <= maximumStellarOperations else { throw R.tooMany }
            path = txs[0].path.components
            for (index, tx) in txs.enumerated() {
                guard tx.signer == txs[0].signer, tx.path.components == txs[0].path.components, index == 0 || tx.tx.sequence == txs[index - 1].tx.sequence + 1 else {
                    throw R.transactionOutOfShape
                }
                if case .send? = ColdStellarOrder.form(tx.tx.operations, owner: tx.signer) { throw R.transactionNotBatchable(index) }
            }
        default:
            throw R.transactionOutOfShape
        }
        for (index, order) in plan.orders.enumerated() {
            guard order.family == family, order.chainID == plan.chain.id, order.wallet == plan.wallet else {
                throw R.transactionNotBatchable(index)
            }
        }

        func record(_ type: UInt8, _ content: [UInt8]) throws -> [UInt8] {
            guard content.count <= maximumRecord else { throw ColdOrderError.tooLarge(bytes: content.count) }
            return [type, UInt8(content.count >> 16 & 0xFF), UInt8(content.count >> 8 & 0xFF), UInt8(content.count & 0xFF)] + content
        }
        var body = try record(0x10, [UInt8](repeating: 0, count: 8) + path.flatMap(\.bigEndianByteArray) + UInt16(plan.items).bigEndianByteArray)
        var records = 1
        for order in plan.orders {
            if family == .xrp {
                body += try record(0x31, order.opening.payload)
                records += 1
            } else {
                body += try record(0x41, order.opening.payload)
                for answer in order.answers { body += try record(0x42, answer.message.type.bigEndianByteArray + answer.message.payload) }
                records += 1 + order.answers.count
            }
        }
        let total = 16 + body.count + 32
        guard total <= ColdOrderWire.maximumPackage else { throw ColdOrderError.tooLarge(bytes: total) }
        let header = ColdOrderWire.magic + [ColdBatch.version, ColdBatch.kind, family.code, plan.wallet.rawValue]
            + UInt32(total).bigEndianByteArray + UInt16(records).bigEndianByteArray + [0, 0]
        let unhashed = header + body
        return unhashed + Hash.sha256(unhashed)
    }

    /// A volta do lote (`ESCL`): uma assinatura por transacao, na ordem do pacote. XRP (tipo 03): id de recuperacao, r e s;
    /// o app monta a TxnSignature como o DER minimo de (r, s) e o `assemble` confere DER estrito, S baixo e a chave da
    /// conta sobre o digesto do app. Stellar (tipo 04): 00 e a Ed25519 de 64 B sobre o hash do app, conferida com a chave da
    /// conta. Faltou uma, ou uma nao confere: nenhuma sai. A assinatura certa de uma transacao vencida e `expired`.
    public static func signed(_ bytes: [UInt8], batchID: [UInt8], plan: Plan) throws -> [SignedTransaction] {
        typealias R = ColdBatch.Refusal
        guard bytes.count >= 4 + 4 + 32 + 32, Array(bytes.prefix(4)) == Array("ESCL".utf8), bytes[4] == 1,
              Hash.constantTimeEqual(Hash.sha256(Array(bytes.dropLast(32))), Array(bytes.suffix(32)))
        else { throw R.incomplete }
        switch ColdOrderWire.Situation(rawValue: UInt64(bytes[5])) {
        case .signed?: break
        case .declined?: throw R.declined
        default: throw R.failed
        }
        let count = Int(bytes[6]) << 8 | Int(bytes[7])
        guard count == plan.transactions.count, Hash.constantTimeEqual(Array(bytes[8..<40]), batchID),
              bytes.count == 40 + count * 66 + 32
        else { throw R.incomplete }
        var out: [SignedTransaction] = []
        var expired = false
        for index in 0..<count {
            let item = Array(bytes[(40 + index * 66)..<(40 + (index + 1) * 66)])
            let signature = Array(item.dropFirst())
            switch plan.transactions[index] {
            case let tx as XRPLTransaction:
                guard item[0] == 0x03, signature[0] <= 1 else { throw R.incomplete }
                let der = Self.der(r: Array(signature[1..<33]), s: Array(signature[33..<65]))
                do {
                    out.append(try tx.assemble(with: [ProducedSignature(bytes: der)]))
                } catch {
                    throw R.incomplete
                }
            case let tx as StellarTransaction:
                guard item[0] == 0x04, signature[0] == 0 else { throw R.incomplete }
                do {
                    out.append(try tx.assemble(with: [ProducedSignature(bytes: Array(signature[1...]))]))
                } catch SigningError.expired {
                    // A assinatura confere (o `assemble` so olha o prazo depois dela): vencida, nunca o alarme.
                    expired = true
                } catch {
                    throw R.incomplete
                }
            default:
                throw R.incomplete
            }
        }
        if expired { throw ColdOrderError.expired }
        return out
    }

    /// O DER minimo de (r, s): cada inteiro sem zeros a esquerda, com um 00 na frente quando o bit alto esta ligado.
    static func der(r: [UInt8], s: [UInt8]) -> [UInt8] {
        func integer(_ value: [UInt8]) -> [UInt8] {
            var bytes = Array(value.drop { $0 == 0 })
            if bytes.isEmpty { bytes = [0] }
            if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
            return [0x02, UInt8(bytes.count)] + bytes
        }
        let body = integer(r) + integer(s)
        return [0x30, UInt8(body.count)] + body
    }
}
