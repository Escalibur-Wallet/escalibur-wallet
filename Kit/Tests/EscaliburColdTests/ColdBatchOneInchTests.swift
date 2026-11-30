import Foundation
import Testing
@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore

/// O registro 13 do lote (a ordem da 1inch montada pelo aparelho): os bytes e os hashes do app iguais aos vetores do firmware
/// (branch escalibur-1inch, revisoes/ordem-limite-cold/lote.md, "Vetores"), calculados la por uma construcao independente.
@Suite("Fria: ordem da 1inch no lote, igual ao firmware", .oneInchOn)
struct ColdBatchOneInchTests {
    static func address(_ hex: String) -> EVMAddress { EVMAddress(bytes: Hex.decode(hex)!)! }
    static let weth = address("c02aaa39b223fe8d0a0e5c4f27ead9083c756cc2")
    static let usdc = address("a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48")
    static let owner = address("73d0385f4d8e00c5e6504c6030f47bf6212736a8")

    static let cow = CoWOrder(chain: .ethereum, sellToken: weth, buyToken: usdc, receiver: owner,
                              sellAmount: BigUInt(decimal: "1500000000000000000")!, buyAmount: BigUInt(4_500_000_000),
                              validTo: 0x6B36EC80, appData: CoWAppData.limitOrder.hash, partiallyFillable: true)

    @Test("Dupla: registro, traits e hash do vetor do firmware")
    func dual() throws {
        let uid = try Self.cow.uid(owner: Self.owner)
        let order = try OneInchOrder(sibling: Self.cow, cowUID: uid, owner: Self.owner, nonce: OneInchNonces.nonce(slot: 0x01020304))
        #expect(Hex.encode(try ColdBatch.compactOneInch(order, siblingItem: 1)) == "c02aaa39b223fe8d0a0e5c4f27ead9083c756cc2a0b86991c6218b36c1d19d4a2e9eb0ce3606eb4800000000000000000000000000000000000000000000000014d1120d7b160000000000000000000000000000000000000000000000000000000000010c388d00006b36ec8001020304010000")
        #expect(Hex.encode(order.makerTraits.bigEndianBytes(padTo: 32)!) == "8200000000000000000000000102030400006b36ec8000000000000000000000")
        #expect(Hex.encode(try order.orderHash()) == "875560dc1fb1a0dcd0cfd7929c74da1f68422097299a78c1eb45db5c5afabebd")
    }

    @Test("So a 1inch: faixa 7, hash do vetor do firmware")
    func solo() throws {
        let intent = try CoWLimitOrderIntent(owner: Self.owner, sell: .token(EVMToken(chain: .ethereum, contract: Self.weth, symbol: "WETH", decimals: 18)),
                                             buy: .token(EVMToken(chain: .ethereum, contract: Self.usdc, symbol: "USDC", decimals: 6)),
                                             sellAmount: Self.cow.sellAmount, buyAmount: Self.cow.buyAmount, validFor: 30 * 86_400)
        let order = try OneInchOrder(solo: intent, sellToken: Self.weth, buyToken: Self.usdc, validTo: 0x6B36EC80, nonce: OneInchNonces.nonce(slot: 7))
        #expect(Hex.encode(try ColdBatch.compactOneInch(order, siblingItem: nil)).hasSuffix("6b36ec8000000007ff0000"))
        #expect(Hex.encode(try order.orderHash()) == "b5d339af8570c00ade2ba130fece910846f4a7183b997ebc266ae1a525f39006")
    }

    @Test("Plano duplo de verdade: vira lote com a irma certa, pacote com o registro 13, volta na ordem do plano")
    func realDualPlan() throws {
        let account = try ColdEIP712OrderTests.conta(3)
        let usdcBase = EVMToken(chain: .base, contract: Self.address("833589fcd6edb6e08f4c7c32d4f71b54bda02913"), symbol: "USDC", decimals: 6)
        let wethBase = EVMToken(chain: .base, contract: Self.address("4200000000000000000000000000000000000006"), symbol: "WETH", decimals: 18)
        let intent = try CoWLimitOrderIntent(owner: account.address, sell: .token(usdcBase), buy: .token(wethBase), sellAmount: 100_000_000,
                                             price: CoWLimitPrice("0.0004")!, validFor: 3 * 24 * 3600)
        let network = EVMNetworkState(chain: .base, pendingNonces: [3, 3], baseFeePerGas: BigUInt(5_000_000),
                                      priorityFees: EVMPriorityFees(slow: 1_000_000, normal: 1_000_000, fast: 1_000_000),
                                      gasEstimate: 46_000, l1DataFee: BigUInt(1_000_000_000), nativeBalance: BigUInt(decimal: "2000000000000000000")!,
                                      destinationHasCode: true)
        let plan = try DualLimitPlanner.plan(
            walletID: UUID(), account: account, intent: intent,
            cowState: CoWChainState(network: network, sellToken: EVMTokenState(contractHasCode: true, balance: 100_000_000, allowance: 0)),
            oneInchState: OneInchChainState(network: network, allowance: 0, slot: 77, slotWord: 0, openSellTotal: 0),
            now: Date(timeIntervalSince1970: 1_790_400_000))
        let batch = try #require(ColdBatch.Plan(plan.signingPlan, account: account, wallet: .standard))
        #expect(batch.transactions.count == 2 && batch.orders.count == 1 && batch.oneInch.count == 1)
        #expect(batch.oneInch[0].sibling == 0)
        let package = try ColdBatch.package(batch)
        // O registro 13 com a irma no item 3 (2 transacoes antes da CoW).
        let record = try ColdBatch.compactOneInch(plan.oneInch.order, siblingItem: 3)
        #expect(Hex.encode(package).contains("13000074" + Hex.encode(record)))
        // A volta (tx, tx, CoW, 1inch) na ordem do plano, que e a mesma aqui.
        let fake = (0..<4).map { SignedTransaction(chainID: "8453", raw: [UInt8($0)], encoded: "", id: "\($0)") }
        let inOrder = try ColdBatch.inPlanOrder(fake, plan: plan.signingPlan)
        #expect(inOrder.map { $0.id } == ["0", "1", "2", "3"])
    }
}
