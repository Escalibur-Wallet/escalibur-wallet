@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore
import Foundation
import Testing

/// O lote do XRP Ledger e da Stellar (lote-xrp-stellar.md): o pacote v2 tipo 03 das familias 06 e 07, os tetos, a sequencia
/// seguida, e a volta ESCL com uma assinatura por transacao, conferida contra a chave da conta (tudo ou nada).
@Suite("Carteira fria: lote do XRP Ledger e da Stellar")
struct ColdLedgerBatchTests {
    typealias X = ColdXRPTradeTests
    typealias S = ColdStellarTradeTests

    static func xrpPlans(_ sequences: [UInt32]) throws -> [SigningPlan] {
        try sequences.map { sequence in
            try X.xrpOffer(give: .xrp(drops: 5_000_000), receive: .issued(currency: X.rlusd, issuer: X.rlusdIssuer, value: "8"),
                           sequence: sequence, requests: 2)
        }
    }

    static func ledgerPlan(_ plans: [SigningPlan], chain: Chain, wallet: ColdOrder.Wallet = .standard) throws -> ColdLedgerBatch.Plan {
        let orders = try plans.flatMap { try ColdOrderBuilder.build($0, wallet: wallet) }
        return ColdLedgerBatch.Plan(chain: chain, wallet: wallet, transactions: plans.flatMap(\.transactions), orders: orders)
    }

    /// Os registros do pacote, depois do cabecalho e antes do hash.
    static func records(_ package: [UInt8]) -> [(type: UInt8, content: [UInt8])] {
        var out: [(UInt8, [UInt8])] = []
        var i = 16
        while i < package.count - 32 {
            let length = Int(package[i + 1]) << 16 | Int(package[i + 2]) << 8 | Int(package[i + 3])
            out.append((package[i], Array(package[(i + 4)..<(i + 4 + length)])))
            i += 4 + length
        }
        return out
    }

    static func escl(id: [UInt8], items: [(UInt8, [UInt8])], situation: UInt8 = 7) -> [UInt8] {
        let body = Array("ESCL".utf8) + [1, situation] + UInt16(items.count).bigEndianByteArray + id + items.flatMap { [$0.0] + $0.1 }
        return body + Hash.sha256(body)
    }

    @Test("XRP: duas ofertas em Sequences seguidas num pacote v2 tipo 03 familia 06, um registro 31 por transacao")
    func xrpPacote() throws {
        let plan = try Self.ledgerPlan(try Self.xrpPlans([77, 78]), chain: .xrpl, wallet: .passphrase)
        let package = try ColdLedgerBatch.package(plan)
        #expect(Array(package.prefix(8)) == Array("ESCP".utf8) + [2, 3, 0x06, 0x01])
        #expect(Hash.sha256(Array(package.dropLast(32))) == Array(package.suffix(32)))
        let records = Self.records(package)
        #expect(records.map(\.type) == [0x10, 0x31, 0x31])
        let path = DefaultPaths.path(for: .xrpl).components
        #expect(records[0].content == [UInt8](repeating: 0, count: 8) + path.flatMap(\.bigEndianByteArray) + UInt16(2).bigEndianByteArray)
        #expect(records[1].content == plan.orders[0].opening.payload && records[2].content == plan.orders[1].opening.payload)

        // Sequence que nao segue, um pagamento, ou mais de 64: nao monta.
        #expect(throws: ColdBatch.Refusal.transactionOutOfShape) {
            try ColdLedgerBatch.package(try Self.ledgerPlan(try Self.xrpPlans([77, 79]), chain: .xrpl))
        }
        #expect(throws: ColdBatch.Refusal.tooMany) {
            try ColdLedgerBatch.package(try Self.ledgerPlan(try Self.xrpPlans(Array(100...164)), chain: .xrpl))
        }
        #expect(throws: ColdBatch.Refusal.empty) { try ColdLedgerBatch.package(ColdLedgerBatch.Plan(chain: .xrpl, wallet: .standard, transactions: [], orders: [])) }
    }

    @Test("XRP: a volta ESCL (id de recuperacao, r e s) vira a TxnSignature DER e confere com a chave; uma errada, nenhuma sai")
    func xrpVolta() throws {
        let plan = try Self.ledgerPlan(try Self.xrpPlans([77, 78]), chain: .xrpl)
        let id = ColdOrderWire.orderID(try ColdLedgerBatch.package(plan))
        let txs = plan.transactions.compactMap { $0 as? XRPLTransaction }
        func item(_ tx: XRPLTransaction, key: UInt8 = 1) throws -> (UInt8, [UInt8]) {
            let (compact, recovery) = try Secp256k1.signRecoverable(digest: tx.signingDigest, privateKey: X.chave(key))
            return (0x03, [recovery] + compact)
        }
        let signed = try ColdLedgerBatch.signed(Self.escl(id: id, items: [try item(txs[0]), try item(txs[1])]), batchID: id, plan: plan)
        #expect(signed.count == 2)
        // A mesma transacao que a assinatura avulsa devolveria, com a DER da mesma assinatura.
        let (compact, _) = try Secp256k1.signRecoverable(digest: txs[0].signingDigest, privateKey: X.chave(1))
        let der = ColdLedgerBatch.der(r: Array(compact.prefix(32)), s: Array(compact.suffix(32)))
        #expect(signed[0] == (try txs[0].assemble(with: [ProducedSignature(bytes: der)])))
        #expect(try X.blobComoOAparelho(plan.orders[0], signature: der, publicKey: txs[0].signer.publicKey) == signed[0].raw)

        for errado in [[try item(txs[0]), try item(txs[1], key: 2)], [try item(txs[1]), try item(txs[0])], [try item(txs[0])]] {
            #expect(throws: ColdBatch.Refusal.incomplete) { try ColdLedgerBatch.signed(Self.escl(id: id, items: errado), batchID: id, plan: plan) }
        }
        #expect(throws: ColdBatch.Refusal.incomplete) {
            try ColdLedgerBatch.signed(Self.escl(id: [UInt8](repeating: 9, count: 32), items: [try item(txs[0]), try item(txs[1])]), batchID: id, plan: plan)
        }
        // Tipo da Stellar numa transacao do XRP: recusa.
        let (_, trocado) = try item(txs[1])
        #expect(throws: ColdBatch.Refusal.incomplete) {
            try ColdLedgerBatch.signed(Self.escl(id: id, items: [try item(txs[0]), (0x04, trocado)]), batchID: id, plan: plan)
        }
        #expect(throws: ColdBatch.Refusal.declined) { try ColdLedgerBatch.signed(Self.escl(id: id, items: [], situation: 8), batchID: id, plan: plan) }
    }

    @Test("DER minimo de (r, s): sem zeros a esquerda, com 00 quando o bit alto esta ligado")
    func der() {
        let r = [UInt8](repeating: 0, count: 31) + [0x7F]
        let s = [0x80] + [UInt8](repeating: 1, count: 31)
        #expect(ColdLedgerBatch.der(r: r, s: s) == [0x30, 0x26, 0x02, 0x01, 0x7F, 0x02, 0x21, 0x00, 0x80] + [UInt8](repeating: 1, count: 31))
    }

    static func stellarPlans(_ count: Int) throws -> [SigningPlan] {
        let context = try S.stellarContext()
        return try (0..<count).map { index in
            let account = StellarAccountState(account: context.account.account, sequence: context.account.sequence + Int64(index),
                                              balance: context.account.balance, subentryCount: context.account.subentryCount + UInt32(index),
                                              trustlines: context.account.trustlines)
            let shifted = StellarPlanContext(walletID: context.walletID, source: context.source, account: account, network: context.network,
                                             allowedAssets: context.allowedAssets, now: context.now, window: .coldDevice)
            return try StellarPlanner.planLimitOrder(sell: .native, amount: 100_000_000, buy: S.longo, minimumReceive: 30_000_000 + BigUInt(index),
                                                     context: shifted)
        }
    }

    @Test("Stellar: transacoes seguidas num pacote familia 07, o 41 de cada uma e um 42 (tipo + protobuf) por operacao")
    func stellarPacote() throws {
        let plan = try Self.ledgerPlan(try Self.stellarPlans(2), chain: .stellar)
        #expect(plan.items == 4) // cada ordem abre a linha antes: duas operacoes
        let package = try ColdLedgerBatch.package(plan)
        #expect(Array(package.prefix(8)) == Array("ESCP".utf8) + [2, 3, 0x07, 0x00])
        let records = Self.records(package)
        #expect(records.map(\.type) == [0x10, 0x41, 0x42, 0x42, 0x41, 0x42, 0x42])
        #expect(Array(records[0].content.suffix(2)) == UInt16(4).bigEndianByteArray)
        #expect(records[1].content == plan.orders[0].opening.payload)
        #expect(records[2].content == UInt16(216).bigEndianByteArray + plan.orders[0].answers[0].message.payload)
        #expect(records[3].content == UInt16(213).bigEndianByteArray + plan.orders[0].answers[1].message.payload)
        // Mais de 16 transacoes: nao monta.
        #expect(throws: ColdBatch.Refusal.tooMany) { try ColdLedgerBatch.package(try Self.ledgerPlan(try Self.stellarPlans(17), chain: .stellar)) }
        // Sequencia que nao segue.
        let pulada = try Self.stellarPlans(3)
        #expect(throws: ColdBatch.Refusal.transactionOutOfShape) {
            try ColdLedgerBatch.package(try Self.ledgerPlan([pulada[0], pulada[2]], chain: .stellar))
        }
    }

    @Test("Stellar: a volta ESCL (00 + Ed25519) confere com a chave da conta sobre o hash do app; uma errada, nenhuma sai")
    func stellarVolta() throws {
        let plan = try Self.ledgerPlan(try Self.stellarPlans(2), chain: .stellar)
        let id = ColdOrderWire.orderID(try ColdLedgerBatch.package(plan))
        let txs = plan.transactions.compactMap { $0 as? StellarTransaction }
        func item(_ tx: StellarTransaction, seed: UInt8 = 9) throws -> (UInt8, [UInt8]) { (0x04, [0] + (try Ed25519.sign(tx.hash, seed: S.chave(seed)))) }
        let signed = try ColdLedgerBatch.signed(Self.escl(id: id, items: [try item(txs[0]), try item(txs[1])]), batchID: id, plan: plan)
        #expect(signed.map(\.id) == txs.map { Hex.encode($0.hash) })
        #expect(throws: ColdBatch.Refusal.incomplete) {
            try ColdLedgerBatch.signed(Self.escl(id: id, items: [try item(txs[0]), try item(txs[1], seed: 8)]), batchID: id, plan: plan)
        }
    }

    @Test("O anuncio do aparelho: mascara 1 = XRP, 2 = Stellar; sem ele, uma a uma")
    func anuncio() {
        #expect(ColdLedgerBatch.supported(by: 3, chain: .xrpl) && ColdLedgerBatch.supported(by: 3, chain: .stellar))
        #expect(ColdLedgerBatch.supported(by: 1, chain: .xrpl) && !ColdLedgerBatch.supported(by: 1, chain: .stellar))
        #expect(!ColdLedgerBatch.supported(by: nil, chain: .xrpl) && !ColdLedgerBatch.supported(by: 0, chain: .stellar))
        #expect(!ColdLedgerBatch.supported(by: 3, chain: .ethereum))
        #expect(ColdSigningQueue.maximumEntries(chainID: "stellar") == 16 && ColdSigningQueue.maximumEntries(chainID: "xrpl") == 64)
    }
}
