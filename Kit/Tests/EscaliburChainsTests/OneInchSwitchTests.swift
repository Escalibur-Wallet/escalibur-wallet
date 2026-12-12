import Foundation
import Testing
@testable import EscaliburChains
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

/// O interruptor desligado (29/11/2026, a 1inch exige a extensao FeeTaker): nenhuma rede tem a 1inch, e nada monta ordem dela.
@Suite("1inch desligada: nenhuma rede, nenhuma ordem", .oneInchOff)
struct OneInchSwitchOffTests {
    typealias D = DualLimitOrderTests
    typealias S = TradeTestSupport
    typealias T = EVMTestSupport

    @Test("Desligada pelo interruptor; supports e supportsDual dizem nao em toda rede, e so o interruptor muda isso")
    func noNetwork() {
        #expect(OneInchProtocol.enabledForTesting == false)
        for chain in Chain.all {
            #expect(!OneInchProtocol.supports(chain) && !OneInchProtocol.supportsDual(chain), "\(chain.id)")
        }
        OneInchProtocol.$enabledForTesting.withValue(true) {
            #expect(OneInchProtocol.supports(.ethereum) && OneInchProtocol.supportsDual(.base))
        }
        #expect(!OneInchProtocol.supports(.ethereum))
    }

    @Test("Ordem nas duas e so a 1inch: recusadas; a conferencia de uma ordem ja assinada continua (o cancelamento depende dela)")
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
        #expect(throws: OneInchError.unsupportedChain) {
            _ = try OneInchOrder(solo: intent, sellToken: S.baseUSDC.contract, buyToken: D.baseWETH.contract, validTo: 1_790_659_200,
                                 nonce: OneInchNonces.nonce(slot: 5), fee: D.fee)
        }
        // Uma ordem montada com a 1inch ligada: a conferencia usa `deployed`, para o cancelamento na rede nunca ficar preso ao
        // interruptor (pentest iOS B6, 29/11/2026).
        let solo = try OneInchProtocol.$enabledForTesting.withValue(true) {
            try OneInchOrder(solo: intent, sellToken: S.baseUSDC.contract, buyToken: D.baseWETH.contract, validTo: 1_790_659_200,
                             nonce: OneInchNonces.nonce(slot: 5), fee: D.fee)
        }
        try solo.checkSolo(owner: S.owner)
    }
}
