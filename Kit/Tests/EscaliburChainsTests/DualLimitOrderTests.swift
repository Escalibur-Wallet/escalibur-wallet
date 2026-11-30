import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// Ordem limite nas duas (CoW + 1inch): as regras que impedem vender duas vezes.
@Suite("Troca: ordem limite dupla, CoW e 1inch", .oneInchOn)
struct DualLimitOrderTests {
    typealias S = TradeTestSupport
    typealias T = EVMTestSupport

    static let wallet = UUID()
    static let now = Date(timeIntervalSince1970: 1_790_400_000)
    static let baseWETH = EVMToken(chain: .base, contract: T.address("0x4200000000000000000000000000000000000006"), symbol: "WETH", decimals: 18)

    static func network(_ chain: Chain = .base, native: BigUInt = BigUInt(decimal: "2000000000000000000")!) -> EVMNetworkState {
        EVMNetworkState(chain: chain, pendingNonces: [3, 3], baseFeePerGas: BigUInt(5_000_000),
                        priorityFees: EVMPriorityFees(slow: 1_000_000, normal: 1_000_000, fast: 1_000_000),
                        gasEstimate: 46_000, l1DataFee: BigUInt(1_000_000_000), nativeBalance: native, destinationHasCode: true)
    }

    static func cowState(balance: BigUInt, open: BigUInt = 0, native: BigUInt = BigUInt(decimal: "2000000000000000000")!) -> CoWChainState {
        CoWChainState(network: network(native: native), sellToken: EVMTokenState(contractHasCode: true, balance: balance, allowance: 0),
                      openOrdersSellTotal: open)
    }

    static func oneInchState(allowance: BigUInt = 0, slot: UInt64 = 7, word: BigUInt = 0, open: BigUInt = 0) -> OneInchChainState {
        OneInchChainState(network: network(), allowance: allowance, slot: slot, slotWord: word, openSellTotal: open)
    }

    static func intent(amount: BigUInt = 100_000_000, buy: TradeAsset = .token(baseWETH)) throws -> CoWLimitOrderIntent {
        try CoWLimitOrderIntent(owner: S.owner, sell: .token(S.baseUSDC), buy: buy, sellAmount: amount,
                                price: CoWLimitPrice("0.0004")!, validFor: 3 * 24 * 3600)
    }

    @Test("Saldo inteiro: as duas ordens, approves exatos, nonces em sequencia, irma amarrada a CoW")
    func plansBoth() throws {
        let account = try T.account(T.testKey)
        let plan = try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                             cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(), now: Self.now)
        let cowTx = plan.cow.signingPlan.transactions
        let oneTx = plan.oneInch.signingPlan.transactions
        #expect(cowTx.count == 2 && oneTx.count == 2)
        let cowApprove = cowTx[0] as! EVMTransaction
        let oneApprove = oneTx[0] as! EVMTransaction
        #expect(cowApprove.nonce == 3 && oneApprove.nonce == 4)
        #expect(oneApprove.to == S.baseUSDC.contract)
        #expect(oneApprove.data == ERC20.approve(spender: OneInchProtocol.router, amount: 100_000_000))
        let order = plan.oneInch.order
        #expect(order.maker == S.owner && order.receiver == S.owner)
        #expect(order.makingAmount == plan.cow.order.sellAmount && order.takingAmount == plan.cow.order.buyAmount)
        #expect(OneInchProtocol.expiration(ofTraits: order.makerTraits) == UInt64(plan.cow.order.validTo))
        #expect(OneInchProtocol.nonce(ofTraits: order.makerTraits) == OneInchNonces.nonce(slot: 7))
        #expect(plan.oneInch.cowUID == plan.cow.uid)
        try order.check(owner: S.owner, cowUID: plan.cow.uid)
        let message = oneTx[1] as! EIP712ValidatedMessage
        #expect(message.digest == plan.oneInch.orderHash)
        #expect(message.digest == (try order.orderHash()))
        // O plano unico: autorizacoes primeiro (nonces 3 e 4), depois a ordem da CoW e a da 1inch.
        let all = plan.signingPlan.transactions
        #expect(all.count == 4 && plan.prerequisiteCount == 2)
        #expect((all[0] as! EVMTransaction).nonce == 3 && (all[1] as! EVMTransaction).nonce == 4)
        #expect((all[plan.cowSignatureIndex] as! EIP712ValidatedMessage).digest == Array(plan.cow.uid.prefix(32)))
        #expect((all[plan.oneInchSignatureIndex] as! EIP712ValidatedMessage).digest == plan.oneInch.orderHash)
        #expect(plan.signingPlan.review.outgoing == plan.cow.signingPlan.review.outgoing)
        #expect(plan.signingPlan.review.transactionCount == 4)
    }

    @Test("Recusa: saldo maior que a ordem (as duas poderiam executar)")
    func refusesWhenBalanceExceeds() throws {
        let account = try T.account(T.testKey)
        #expect(throws: DualLimitRefusal.notWholeBalance(amount: 100_000_000, balance: 100_000_001)) {
            try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                      cowState: Self.cowState(balance: 100_000_001), oneInchState: Self.oneInchState(), now: Self.now)
        }
    }

    @Test("Recusa: uma fonte diz que ha mais saldo que a ordem (vale o maior)")
    func refusesWhenAnySourceSeesMore() throws {
        let account = try T.account(T.testKey)
        #expect(throws: DualLimitRefusal.notWholeBalance(amount: 100_000_000, balance: 100_000_001)) {
            try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                      cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(),
                                      balanceCeiling: 100_000_001, now: Self.now)
        }
    }

    @Test("Recusa: outra ordem aberta no mesmo token, compra de nativo, rede sem as duas")
    func otherRefusals() throws {
        let account = try T.account(T.testKey)
        #expect(throws: DualLimitRefusal.otherOpenOrders) {
            try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                      cowState: Self.cowState(balance: 100_000_000, open: 1), oneInchState: Self.oneInchState(), now: Self.now)
        }
        #expect(throws: DualLimitRefusal.otherOpenOrders) {
            try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                      cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(open: 1), now: Self.now)
        }
        #expect(throws: DualLimitRefusal.nativeBuyNotSupported) {
            try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(buy: .native(.base)),
                                      cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(), now: Self.now)
        }
    }

    @Test("Recusa: taxa das duas nao cabe no saldo nativo")
    func refusesWithoutGas() throws {
        let account = try T.account(T.testKey)
        #expect(throws: (any Error).self) {
            try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                      cowState: Self.cowState(balance: 100_000_000, native: 1), oneInchState: Self.oneInchState(), now: Self.now)
        }
    }

    @Test("Faixas: uma por ordem, bit 0; preenchida e cancelada se distinguem na rede")
    func slots() throws {
        #expect(OneInchNonces.nonce(slot: 7) == 7 << 8)
        #expect(OneInchNonces.state(ofWord: 0) == .open)
        #expect(OneInchNonces.state(ofWord: 2) == .open)
        #expect(OneInchNonces.state(ofWord: 1) == .filled)
        #expect(OneInchNonces.state(ofWord: 3) == .cancelled)
        #expect(OneInchNonces.state(ofWord: 5) == .endedElsewhere)
        for _ in 0..<100 { #expect(OneInchNonces.slotRange.contains(try OneInchNonces.randomSlot())) }
        let account = try T.account(T.testKey)
        #expect(throws: DualLimitRefusal.slotInUse) {
            try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                      cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(word: 2), now: Self.now)
        }
        #expect(throws: DualLimitRefusal.slotInUse) {
            try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                      cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(slot: 0), now: Self.now)
        }
    }

    @Test("Cancelar na 1inch: uma transacao, bits 0 e 1 de cada faixa; ordem de outro dono recusada")
    func cancellation() throws {
        let account = try T.account(T.testKey)
        let one = try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                            cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(slot: 7), now: Self.now)
        let two = try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                            cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(slot: 900), now: Self.now)
        let orders = [(order: one.oneInch.order, hash: one.oneInch.orderHash), (order: two.oneInch.order, hash: two.oneInch.orderHash)]
        let plan = try DualLimitPlanner.planOneInchCancellation(walletID: Self.wallet, account: account, chain: .base, orders: orders,
                                                                state: Self.network(), now: Self.now)
        let tx = plan.transactions.first as! EVMTransaction
        #expect(plan.transactions.count == 1)
        #expect(tx.to == OneInchProtocol.router && tx.value.isZero)
        #expect(Array(tx.data.prefix(4)) == (try ABI.selector("cancelOrders(uint256[],bytes32[])")))
        #expect(tx.data == (try OneInchNonces.cancelCall(orders: orders.map { (traits: $0.order.makerTraits, hash: $0.hash) })))
        #expect(OneInchProtocol.nonce(ofTraits: OneInchNonces.markerTraits(slot: 900)) == 900 << 8 | 1)

        let stranger = try T.account("0101010101010101010101010101010101010101010101010101010101010101")
        #expect(throws: DualLimitRefusal.oneInch(.receiverNotOwner)) {
            try DualLimitPlanner.planOneInchCancellation(walletID: Self.wallet, account: stranger, chain: .base, orders: orders,
                                                         state: Self.network(), now: Self.now)
        }
    }

    @Test("A primeira que executar leva: cada lado so com prova na rede")
    func status() {
        typealias W = DualLimitOrderWatch
        #expect(W.status(cowFilledAmount: 0, oneInchSlotWord: 0, expired: false) == .init(cow: .open, oneInch: .open))
        #expect(W.status(cowFilledAmount: 40, oneInchSlotWord: 0, expired: false) == .init(cow: .filled, oneInch: .lostToOther))
        #expect(W.status(cowFilledAmount: 0, oneInchSlotWord: 1, expired: false) == .init(cow: .lostToOther, oneInch: .filled))
        #expect(W.status(cowFilledAmount: 0, oneInchSlotWord: 3, expired: false) == .init(cow: .open, oneInch: .cancelled))
        #expect(W.status(cowFilledAmount: 0, oneInchSlotWord: 5, expired: false) == .init(cow: .open, oneInch: .endedElsewhere))
        #expect(W.status(cowFilledAmount: .uint256Max, oneInchSlotWord: 0, expired: false) == .init(cow: .cancelled, oneInch: .cancelled))
        #expect(W.status(cowFilledAmount: 0, oneInchSlotWord: 0, expired: true) == .init(cow: .expired, oneInch: .expired))
        #expect(W.status(cowFilledAmount: 0, oneInchSlotWord: 1, expired: false).winner == "1inch")
        #expect(DualLimitOrderWatch.balanceRose(balance: 101, orderAmount: 100))
        #expect(!DualLimitOrderWatch.balanceRose(balance: 100, orderAmount: 100))
    }

    @Test("So a 1inch: sem extensao, conferencia propria, recusa traits alterados")
    func soloOrder() throws {
        let account = try T.account(T.testKey)
        let plan = try DualLimitPlanner.planSolo(walletID: Self.wallet, account: account, intent: try Self.intent(), state: Self.oneInchState(),
                                                 sellTokenState: EVMTokenState(contractHasCode: true, balance: 500_000_000), now: Self.now)
        #expect(plan.cowUID == nil)
        #expect(plan.order.extensionData.isEmpty)
        try plan.order.checkSolo(owner: S.owner)
        let tampered = OneInchOrder(chain: plan.order.chain, salt: plan.order.salt, maker: plan.order.maker, receiver: plan.order.receiver,
                                    makerAsset: plan.order.makerAsset, takerAsset: plan.order.takerAsset, makingAmount: plan.order.makingAmount,
                                    takingAmount: plan.order.takingAmount, makerTraits: plan.order.makerTraits + OneInchProtocol.bit(251), extensionData: [])
        #expect(throws: OneInchError.unexpectedTraits) { try tampered.checkSolo(owner: S.owner) }
    }
}
