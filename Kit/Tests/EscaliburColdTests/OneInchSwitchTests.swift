import Foundation
import Testing
@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore

/// A 1inch ligada so dentro do teste: com `OneInchProtocol.enabled` desligado (ate 07/12/2026), as suites que exercitam a logica
/// real da 1inch a ligam por tarefa (`@TaskLocal`), sem mexer no que as outras suites, em paralelo, veem.
struct OneInchOn: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await OneInchProtocol.$enabledForTesting.withValue(true) { try await function() }
    }
}

extension Trait where Self == OneInchOn {
    static var oneInchOn: Self { OneInchOn() }
}

/// A 1inch desligada so dentro do teste (religada em 07/12/2026): as suites do interruptor desligado seguem conferindo que,
/// se uma versao futura desligar de novo, nada da 1inch sai. Mesmo `@TaskLocal` do `.oneInchOn`.
struct OneInchOff: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await OneInchProtocol.$enabledForTesting.withValue(false) { try await function() }
    }
}

extension Trait where Self == OneInchOff {
    static var oneInchOff: Self { OneInchOff() }
}

/// O interruptor desligado (29/11/2026): o lote da fria nunca leva o registro 13 nem a autorizacao ao contrato da 1inch.
@Suite("Fria: 1inch desligada, nada dela no lote", .oneInchOff)
struct ColdBatchOneInchSwitchOffTests {
    @Test("O contrato da 1inch sai dos autorizados, e o lote montado com ela ligada nao vira pacote")
    func noRecord13() throws {
        for chain in Chain.all where chain.family == .evm {
            #expect(!ColdBatch.batchSpenders(chain).contains(OneInchProtocol.router), "\(chain.id)")
        }
        let account = try ColdEIP712OrderTests.conta(3)
        let usdc = EVMToken(chain: .base, contract: ColdBatchOneInchTests.address("833589fcd6edb6e08f4c7c32d4f71b54bda02913"), symbol: "USDC", decimals: 6)
        let weth = EVMToken(chain: .base, contract: ColdBatchOneInchTests.address("4200000000000000000000000000000000000006"), symbol: "WETH", decimals: 18)
        let intent = try CoWLimitOrderIntent(owner: account.address, sell: .token(usdc), buy: .token(weth), sellAmount: 100_000_000,
                                             price: CoWLimitPrice("0.0004")!, validFor: 3 * 24 * 3600)
        let network = EVMNetworkState(chain: .base, pendingNonces: [3, 3], baseFeePerGas: BigUInt(5_000_000),
                                      priorityFees: EVMPriorityFees(slow: 1_000_000, normal: 1_000_000, fast: 1_000_000),
                                      gasEstimate: 46_000, l1DataFee: BigUInt(1_000_000_000), nativeBalance: BigUInt(decimal: "2000000000000000000")!,
                                      destinationHasCode: true)
        let batch = try OneInchProtocol.$enabledForTesting.withValue(true) {
            let plan = try DualLimitPlanner.plan(
                walletID: UUID(), account: account, intent: intent,
                cowState: CoWChainState(network: network, sellToken: EVMTokenState(contractHasCode: true, balance: 100_000_000, allowance: 0)),
                oneInchState: OneInchChainState(network: network, allowance: 0, slot: 77, slotWord: 0, openSellTotal: 0, fee: ColdBatchOneInchTests.fee),
                now: Date(timeIntervalSince1970: 1_790_400_000))
            return try #require(ColdBatch.Plan(plan.signingPlan, account: account, wallet: .standard, oneInchOrders: [plan.oneInch.order]))
        }
        #expect(batch.oneInch.count == 1)
        #expect(throws: ColdBatch.Refusal.oneInchNotBatchable(0)) { _ = try ColdBatch.package(batch) }
    }
}
