import Foundation
import Testing
@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore

/// O registro 13 do lote (a ordem da 1inch montada pelo aparelho), agora com a extensao FeeTaker: o registro leva os termos da
/// taxa, e o aparelho monta a extensao com a FeeTaker e quem recebe a taxa compilados por rede e o proprio dono como recebedor
/// final. O firmware 2.13.1.6 le exatamente este registro; os vetores dele estao em `ColdOneInchFirmwareVectorTests`.
@Suite("Fria: ordem da 1inch no lote, com a FeeTaker", .oneInchOn)
struct ColdBatchOneInchTests {
    static func address(_ hex: String) -> EVMAddress { EVMAddress(bytes: Hex.decode(hex)!)! }
    static let weth = address("c02aaa39b223fe8d0a0e5c4f27ead9083c756cc2")
    static let usdc = address("a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48")
    static let owner = address("73d0385f4d8e00c5e6504c6030f47bf6212736a8")
    static let fee = try! OneInchFeeTerms(feeBps: 30, whitelistDiscountPercent: 0, whitelist: [address("9c4dffb4f7e8217a8ac0555d67e125f8769284ba")])

    static let cow = CoWOrder(chain: .ethereum, sellToken: weth, buyToken: usdc, receiver: owner,
                              sellAmount: BigUInt(decimal: "1500000000000000000")!, buyAmount: BigUInt(4_500_000_000),
                              validTo: 0x6B36EC80, appData: CoWAppData.limitOrder.hash, partiallyFillable: true)

    static func intent() throws -> CoWLimitOrderIntent {
        try CoWLimitOrderIntent(owner: Self.owner, sell: .token(EVMToken(chain: .ethereum, contract: Self.weth, symbol: "WETH", decimals: 18)),
                                buy: .token(EVMToken(chain: .ethereum, contract: Self.usdc, symbol: "USDC", decimals: 6)),
                                sellAmount: Self.cow.sellAmount, buyAmount: Self.cow.buyAmount, validFor: 30 * 86_400)
    }

    @Test("Gemea de uma ordem nas duas: a ordem so da 1inch de sempre, e o byte da gemea so aponta a CoW para mostrar")
    func dual() throws {
        let order = try OneInchOrder(solo: Self.intent(), sellToken: Self.weth, buyToken: Self.usdc, validTo: Self.cow.validTo,
                                     nonce: OneInchNonces.nonce(slot: 0x01020304), fee: Self.fee)
        try order.checkSolo(owner: Self.owner)
        let record = try ColdBatch.compactOneInch(order, siblingItem: 1)
        // Os 116 bytes de antes, e a taxa: 012c (30 bps em 1e5), 64 (sem desconto), 01 endereco, os 10 bytes de baixo dele.
        #expect(Hex.encode(record) == "c02aaa39b223fe8d0a0e5c4f27ead9083c756cc2a0b86991c6218b36c1d19d4a2e9eb0ce3606eb4800000000000000000000000000000000000000000000000014d1120d7b160000000000000000000000000000000000000000000000000000000000010c388d00006b36ec8001020304010000" + "012c6401" + "555d67e125f8769284ba")
        #expect(record.count == 120 + 10)
        #expect(Hex.encode(order.makerTraits.bigEndianBytes(padTo: 32)!) == "8a00000000000000000000000102030400006b36ec8000000000000000000000")
        #expect(order.receiver == OneInchProtocol.feeTaker && order.payee == Self.owner)
    }

    @Test("O cancelamento fora da cadeia e a ordem da CoW nao pedem lote: vao um a um, sem a mensagem da 1inch")
    func cancelamentoDaCoWForaDoLote() throws {
        let account = try ColdEIP712OrderTests.conta(3)
        let uid = [UInt8](repeating: 7, count: 32) + account.address.bytes + [0x6B, 0x36, 0xEC, 0x80]
        let cancel = try CoWPlanner.planOffchainCancellation(walletID: UUID(), account: account, chain: .base, uids: [uid])
        let message = try #require(cancel.transactions.first as? EIP712ValidatedMessage)
        #expect(message.typedData.primaryType == "OrderCancellations" && CoWOrder(validated: message) == nil)
        #expect(!ColdBatch.isRequired(for: cancel))
        // Pelo lote ele nao passaria (nao e ordem da CoW nem da 1inch): era o que a tela fazia.
        #expect(ColdBatch.Plan(cancel, account: account, wallet: .standard) == nil)
        // Um a um, o pedido de sempre monta.
        #expect(try ColdOrderBuilder.build(cancel, wallet: .standard).count == 1)
    }

    @Test("So a 1inch: registro com a faixa, sem irma, e os termos da taxa")
    func solo() throws {
        let order = try OneInchOrder(solo: Self.intent(), sellToken: Self.weth, buyToken: Self.usdc, validTo: 0x6B36EC80,
                                     nonce: OneInchNonces.nonce(slot: 7), fee: Self.fee)
        #expect(Hex.encode(try ColdBatch.compactOneInch(order, siblingItem: nil)).hasSuffix("6b36ec8000000007ff0000" + "012c6401" + "555d67e125f8769284ba"))
        try order.checkSolo(owner: Self.owner)
    }

    @Test("Plano nas duas de verdade (sem cancelamento nenhum desde 07/12/2026): vira lote com a gemea certa so com as ordens da 1inch do plano")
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
            oneInchState: OneInchChainState(network: network, allowance: 0, slot: 77, slotWord: 0, openSellTotal: 0, fee: Self.fee),
            now: Date(timeIntervalSince1970: 1_790_400_000))
        #expect(DualLimitOrderPlan.messageCount == 2 && plan.signingPlan.transactions.count == 4)
        // Tem ordem da 1inch: so pelo lote.
        #expect(ColdBatch.isRequired(for: plan.signingPlan))
        // Sem as ordens da 1inch do plano o aparelho nao teria os termos da taxa: nao vira lote.
        #expect(ColdBatch.Plan(plan.signingPlan, account: account, wallet: .standard) == nil)
        let batch = try #require(ColdBatch.Plan(plan.signingPlan, account: account, wallet: .standard, oneInchOrders: [plan.oneInch.order]))
        #expect(batch.transactions.count == 2 && batch.orders.count == 1 && batch.oneInch.count == 1)
        #expect(batch.oneInch[0].sibling == 0)
        #expect(batch.oneInch[0].order == plan.oneInch.order)
        let package = try ColdBatch.package(batch)
        // O registro 13 com a irma no item 3 (2 transacoes antes da CoW): 130 bytes (0x82).
        let record = try ColdBatch.compactOneInch(plan.oneInch.order, siblingItem: 3)
        #expect(Hex.encode(package).contains("13000082" + Hex.encode(record)))
        // Termos de outra taxa (o celular mentindo para o aparelho): o digesto refeito nao bate, nao vira lote.
        let cheaper = try OneInchFeeTerms(feeBps: 10, whitelistDiscountPercent: 0, whitelist: [])
        let message = try #require(plan.signingPlan.transactions.last as? EIP712ValidatedMessage)
        #expect(ColdBatch.rebuild(message, owner: account.address, fee: cheaper, siblings: [plan.cow.order]) == nil)
        // A volta (tx, tx, CoW, 1inch) na ordem do plano, que e a mesma aqui.
        let fake = (0..<4).map { SignedTransaction(chainID: "8453", raw: [UInt8($0)], encoded: "", id: "\($0)") }
        let inOrder = try ColdBatch.inPlanOrder(fake, plan: plan.signingPlan)
        #expect(inOrder.map { $0.id } == ["0", "1", "2", "3"])
    }

    @Test("So a 1inch de verdade: o lote refaz a ordem sem irma, com a extensao e o salt do aparelho")
    func realSoloPlan() throws {
        let account = try ColdEIP712OrderTests.conta(3)
        let usdcBase = EVMToken(chain: .base, contract: Self.address("833589fcd6edb6e08f4c7c32d4f71b54bda02913"), symbol: "USDC", decimals: 6)
        let wethBase = EVMToken(chain: .base, contract: Self.address("4200000000000000000000000000000000000006"), symbol: "WETH", decimals: 18)
        let intent = try CoWLimitOrderIntent(owner: account.address, sell: .token(usdcBase), buy: .token(wethBase), sellAmount: 100_000_000,
                                             price: CoWLimitPrice("0.0004")!, validFor: 3 * 24 * 3600)
        let network = EVMNetworkState(chain: .base, pendingNonces: [3, 3], baseFeePerGas: BigUInt(5_000_000),
                                      priorityFees: EVMPriorityFees(slow: 1_000_000, normal: 1_000_000, fast: 1_000_000),
                                      gasEstimate: 46_000, l1DataFee: BigUInt(1_000_000_000), nativeBalance: BigUInt(decimal: "2000000000000000000")!,
                                      destinationHasCode: true)
        let plan = try DualLimitPlanner.planSolo(walletID: UUID(), account: account, intent: intent,
                                                 state: OneInchChainState(network: network, allowance: 100_000_000, slot: 9, slotWord: 0,
                                                                          openSellTotal: 0, fee: Self.fee),
                                                 sellTokenState: EVMTokenState(contractHasCode: true, balance: 100_000_000, allowance: 100_000_000),
                                                 now: Date(timeIntervalSince1970: 1_790_400_000))
        let batch = try #require(ColdBatch.Plan(plan.signingPlan, account: account, wallet: .standard, oneInchOrders: [plan.order]))
        #expect(batch.oneInch.count == 1 && batch.oneInch[0].sibling == nil && batch.oneInch[0].order == plan.order)
        _ = try ColdBatch.package(batch)
    }
}
