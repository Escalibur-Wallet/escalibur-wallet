import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// A 1inch ligada so dentro do teste: com `OneInchProtocol.enabled` desligado nesta versao, as suites que exercitam a logica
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

/// O interruptor desligado (29/11/2026, a 1inch exige a extensao FeeTaker): nenhuma rede tem a 1inch, e nada monta ordem dela.
@Suite("1inch desligada: nenhuma rede, nenhuma ordem")
struct OneInchSwitchOffTests {
    typealias D = DualLimitOrderTests
    typealias S = TradeTestSupport
    typealias T = EVMTestSupport

    @Test("Desligada na compilacao; supports e supportsDual dizem nao em toda rede, e so o interruptor muda isso")
    func noNetwork() {
        #expect(OneInchProtocol.enabled == false)
        #expect(OneInchProtocol.enabledForTesting == false)
        for chain in Chain.all {
            #expect(!OneInchProtocol.supports(chain) && !OneInchProtocol.supportsDual(chain), "\(chain.id)")
        }
        OneInchProtocol.$enabledForTesting.withValue(true) {
            #expect(OneInchProtocol.supports(.ethereum) && OneInchProtocol.supportsDual(.base))
        }
        #expect(!OneInchProtocol.supports(.ethereum))
    }

    @Test("Ordem dupla, so a 1inch, irma e conferencia: todas recusadas")
    func refusesEveryOrder() throws {
        let account = try T.account(T.testKey)
        let intent = try D.intent()
        #expect(throws: DualLimitRefusal.unsupportedChain) {
            _ = try DualLimitPlanner.plan(walletID: D.wallet, account: account, intent: intent,
                                          cowState: D.cowState(balance: 100_000_000), oneInchState: D.oneInchState(), now: D.now)
        }
        #expect(throws: DualLimitRefusal.unsupportedChain) {
            _ = try DualLimitPlanner.planSolo(walletID: D.wallet, account: account, intent: intent, state: D.oneInchState(),
                                              sellTokenState: EVMTokenState(contractHasCode: true, balance: 500_000_000), now: D.now)
        }
        let cow = CoWOrder(chain: .base, sellToken: S.baseUSDC.contract, buyToken: D.baseWETH.contract, receiver: S.owner,
                           sellAmount: 100_000_000, buyAmount: BigUInt(decimal: "40000000000000000")!, validTo: 1_790_659_200,
                           appData: CoWAppData.limitOrder.hash, partiallyFillable: false)
        let uid = try cow.uid(owner: S.owner)
        #expect(throws: OneInchError.unsupportedChain) { _ = try OneInchOrder(sibling: cow, cowUID: uid, owner: S.owner, nonce: 5) }
        #expect(throws: OneInchError.unsupportedChain) {
            _ = try OneInchOrder(solo: intent, sellToken: S.baseUSDC.contract, buyToken: D.baseWETH.contract, validTo: 1_790_659_200, nonce: 5)
        }
        // Uma ordem montada com a 1inch ligada tambem nao passa na conferencia com ela desligada.
        let solo = try OneInchProtocol.$enabledForTesting.withValue(true) {
            try OneInchOrder(solo: intent, sellToken: S.baseUSDC.contract, buyToken: D.baseWETH.contract, validTo: 1_790_659_200, nonce: 5)
        }
        #expect(throws: OneInchError.unsupportedChain) { try solo.checkSolo(owner: S.owner) }
    }
}
