@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// A rodada da auditoria de 17/12/2026 no Kit (L2, L3 e o resto que nao cabe noutra suite).
@Suite("Auditoria de 17/12/2026: a retomada e o lote", .oneInchOn)
struct AuditRound1712Tests {
    typealias F = EVMTradeFixtures
    typealias E = EVMOneInchEngineTests
    typealias T = LimitTwinEngineTests
    typealias R = RenewBatchTests

    static func soloRecord(slot: UInt64?, tx: String, savedAt: Date) throws -> LimitRenewal {
        let old = try R.oneInchOrder(R.hash(0x51), slot: slot ?? 9, expires: R.whole(5 * 86_400))
        return LimitReplacements.record(walletID: R.wallet, chainID: Chain.base.id, sellAssetID: F.usdc.id, buyAssetID: E.weth.id,
                                        amountIn: F.amount, minimumOut: E.minimumOut, validFor: nil, venue: .oneInch, old: old,
                                        cancelTransaction: tx, oneInchSlot: slot, now: savedAt,
                                        oneInchCancelBase: OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32)))
    }

    @Test("L3: a troca so da 1inch sem a faixa gravada nunca fica pronta sem prova: sai como nao provada")
    func oneInchWithoutSlot() async throws {
        let r = try await T.rig()
        let account = try R.account
        let tx = "0x" + String(repeating: "cd", count: 32)
        var record = try Self.soloRecord(slot: 9, tx: tx, savedAt: Date())
        record.replacement?.oneInchSlot = nil
        let confirmed: @Sendable (String) async -> TransferStatus? = { _ in .confirmed(detail: nil) }
        #expect(await CancellationWait.replacementState(record, engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: confirmed) == .gone(CancellationWait.replacementUnproven))
    }

    @Test("L2: sem recibo do cancelamento e a faixa aberta nas duas fontes depois de 30 min: a antiga continua aberta (sai, nada criado)")
    func stillOpenVerdict() async throws {
        let r = try await T.rig()
        let account = try R.account
        let tx = "0x" + String(repeating: "ce", count: 32)
        await r.chain.setWord(9, 0)
        let pending: @Sendable (String) async -> TransferStatus? = { _ in .pending }
        let unknown: @Sendable (String) async -> TransferStatus? = { _ in nil }
        // Antes de meia hora: espera.
        let fresh = try Self.soloRecord(slot: 9, tx: tx, savedAt: Date().addingTimeInterval(-600))
        #expect(await CancellationWait.replacementState(fresh, engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: pending) == .waiting)
        // Passada meia hora, pendente ou sem resposta, com a faixa aberta: o veredito novo, com a antiga aberta.
        let old = try Self.soloRecord(slot: 9, tx: tx, savedAt: Date().addingTimeInterval(-31 * 60))
        for status in [pending, unknown] {
            #expect(await CancellationWait.replacementState(old, engine: r.engine, account: account, chain: .base,
                                                            transactionStatus: status) == .gone(CancellationWait.replacementStillOpen))
        }
        #expect(RenewOldOrderState.of(verdict: CancellationWait.replacementStillOpen) == .open)
        // A faixa ja fechada (o cancelamento minerou, recibo ainda nao lido): espera, nunca "aberta".
        await r.chain.setWord(9, 3)
        #expect(await CancellationWait.replacementState(old, engine: r.engine, account: account, chain: .base,
                                                        transactionStatus: pending) == .waiting)
    }
}
