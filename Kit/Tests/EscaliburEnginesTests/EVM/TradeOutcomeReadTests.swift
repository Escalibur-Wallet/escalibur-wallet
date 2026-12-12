@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines

/// C9 e F3b (08/12/2026): o que ler depois de enviar a troca, quando ler, e a autorizacao que ficou valendo.
@Suite("Leitura do resultado da troca e autorizacao que ficou")
struct TradeOutcomeReadTests {
    typealias F = EVMTradeFixtures
    static let spender = try! EVMAddress("0x6a000f20005980200259b80c5102003040001068")

    static func plan(approve amount: BigUInt = F.amount) throws -> SigningPlan {
        let account = try EVMAccount(path: EVMTestAccounts.path, publicKey: EVMTestAccounts.testAccount(on: .base).publicKey)
        let approve = try EVMTransaction(chain: .base, account: account, nonce: 7, fee: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 10),
                                         gasLimit: 60_000, to: F.usdcToken.contract, value: 0,
                                         data: ERC20.approve(spender: spender, amount: amount))
        let swap = try EVMTransaction(chain: .base, account: account, nonce: 8, fee: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 10),
                                      gasLimit: 300_000, to: spender, value: 0, data: [0xe3, 0xea, 0xd5, 0x9e] + [UInt8](repeating: 0, count: 32))
        return SigningPlan(walletID: UUID(), chain: .base, review: PlanReview(kind: .swap, title: "", lines: []), transactions: [approve, swap])
    }

    @Test("C9: a troca e lida primeiro; confirmada, a autorizacao antes dela nem e lida e conta como confirmada")
    func swapFirst() throws {
        let plan = try Self.plan()
        let ids = ["0xapprove", "0xswap"]
        #expect(TradeOutcome.toRead(plan, ids: ids, statuses: [:]) == ["0xswap", "0xapprove"])
        let swapDone: [String: TransferStatus] = ["0xswap": .confirmed(detail: "ok")]
        #expect(TradeOutcome.toRead(plan, ids: ids, statuses: swapDone).isEmpty)
        #expect(TradeOutcome.of(plan, ids: ids, statuses: swapDone) == .done(detail: "ok"))
        // A troca falhou: a autorizacao continua sendo lida (a regra do recibo vale para ela tambem).
        let swapFailed: [String: TransferStatus] = ["0xswap": .failed(reason: "r")]
        #expect(TradeOutcome.toRead(plan, ids: ids, statuses: swapFailed) == ["0xapprove"])
        #expect(TradeOutcome.of(plan, ids: ids, statuses: swapFailed) == .pending)
        // Sem plano (nao se sabe o que e autorizacao), nada e dado como lido.
        #expect(TradeOutcome.toRead(nil, ids: ids, statuses: swapDone) == ["0xapprove"])
    }

    @Test("C9: primeira leitura em 12 s na Ethereum e 2 s nas outras; depois a cada 4 s")
    func readTimes() {
        #expect(TradeOutcome.firstRead(.ethereum) == .seconds(12))
        #expect(TradeOutcome.firstRead(.base) == .seconds(2))
        #expect(TradeOutcome.readEvery == .seconds(4))
    }

    @Test("F3b: troca falhou com a autorizacao confirmada, sobra o approve exato do plano; parcial ou concluida, nada")
    func allowanceLeft() throws {
        let plan = try Self.plan()
        let failed = TradeOutcome.failed(reason: "r", partial: false)
        let left = try #require(TradeOutcome.allowanceLeft(plan, sell: F.usdc, outcome: failed))
        #expect(left.spender == Self.spender && left.amount == F.amount && left.asset == F.usdc)
        #expect(TradeOutcome.allowanceLeft(plan, sell: F.usdc, outcome: .failed(reason: "r", partial: true)) == nil)
        #expect(TradeOutcome.allowanceLeft(plan, sell: F.usdc, outcome: .done(detail: nil)) == nil)
        #expect(TradeOutcome.allowanceLeft(plan, sell: .native(.base), outcome: failed) == nil)
        // O approve(0) do USDT nao e autorizacao que ficou.
        #expect(TradeOutcome.allowanceLeft(try Self.plan(approve: 0), sell: F.usdc, outcome: failed) == nil)
    }
}

/// C9 (08/12/2026): a gorjeta da troca na Ethereum, pela rota privada.
@Suite("Gorjeta da troca na Ethereum")
struct PrivateRouteTipTests {
    static func state(_ chain: Chain, fast: BigUInt) -> TradeChainState {
        let network = EVMNetworkState(chain: chain, pendingNonces: [7, 7], baseFeePerGas: 1_000_000_000,
                                      priorityFees: EVMPriorityFees(slow: 1, normal: 2, fast: fast), gasEstimate: 21_000,
                                      nativeBalance: 1, destinationHasCode: true)
        return TradeChainState(network: network, sellToken: nil, routerHasCode: true, routerPin: nil, simulations: [])
    }

    @Test("Ethereum: percentil 75 com piso de 0,05 gwei; acima do piso fica o da rede; nas outras redes nada muda")
    func tip() {
        #expect(EVMTradeEngine.swapSpeed(.ethereum) == .fast)
        #expect(EVMTradeEngine.swapSpeed(.base) == .normal)
        #expect(EVMTradeEngine.privateRouteTip(Self.state(.ethereum, fast: 3)).network.priorityFees.fast == 50_000_000)
        #expect(EVMTradeEngine.privateRouteTip(Self.state(.ethereum, fast: 3)).network.priorityFees.normal == 2)
        #expect(EVMTradeEngine.privateRouteTip(Self.state(.ethereum, fast: 900_000_000)).network.priorityFees.fast == 900_000_000)
        #expect(EVMTradeEngine.privateRouteTip(Self.state(.base, fast: 3)).network.priorityFees.fast == 3)
    }
}
