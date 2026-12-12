@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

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

/// O interruptor desligado (29/11/2026): o motor nunca chama a 1inch (o servico de mentira conta cada chamada), recusa a ordem
/// fora da CoW, e o registro de refazer de um livro da 1inch fica sem quebrar nada.
@Suite("1inch desligada: o motor nunca chama a 1inch", .oneInchOff)
struct EVMOneInchSwitchOffTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests
    typealias R = LimitRenewalOneInchTests

    static func untouched(_ oneInch: FakeOneInch, _ chain: FakeOneInchChain) async {
        #expect(await oneInch.listCalls == 0)
        #expect(await oneInch.openCalls == 0)
        #expect(await oneInch.lookups == 0)
        #expect(await oneInch.submitted.isEmpty)
        #expect(await chain.slotReads == 0)
    }

    @Test("Descoberta da fria, ordem so na 1inch e nas duas: nenhuma chamada a 1inch; a lista da conta com a marca segue")
    func neverCalls() async throws {
        let oneInch = FakeOneInch()
        let chain = FakeOneInchChain()
        let engine = E.engine(oneInch: oneInch, oneInchChain: chain, transport: try H.baseTransport())
        let any: any TradeEngine = engine
        let account = try EVMTestAccounts.testAccount(on: .base)

        #expect(try await any.hasOneInchOrders(account: account) == false)
        for venue in [LimitOrderVenue.oneInch, .both] {
            await #expect(throws: (any Error).self) { _ = try await engine.planLimitOrder(try E.request(venue)) }
        }
        await Self.untouched(oneInch, chain)
        // A conta que ja mandou ordem a 1inch nesta rede: a lista das ordens ja assinadas segue onde o contrato existe, para que
        // desligar numa versao futura nao esconda uma ordem viva (revisao de 05/12/2026). Uma chamada, e o cache de 5 minutos.
        let marked = try await engine.openOrders(account: account, includeOneInch: true)
        #expect(!marked.contains { $0.venue == .oneInch })
        _ = try await any.openOrders(account: account, includeOneInch: true)
        _ = try await engine.oneInchListing(owner: try EVMAddress(account.address))
        #expect(await oneInch.listCalls == 1)
        let (opens, lookups, submitted) = (await oneInch.openCalls, await oneInch.lookups, await oneInch.submitted)
        #expect(opens == 0 && lookups == 0 && submitted.isEmpty)
    }

    @Test("Plano da 1inch feito com ela ligada e enviado com ela desligada: nada vai a rede, nem a autorizacao; cancelar continua")
    func submitRefused() async throws {
        let oneInch = FakeOneInch()
        let chain = FakeOneInchChain()
        let transport = try H.baseTransport()
        let engine = E.engine(oneInch: oneInch, oneInchChain: chain, transport: transport)
        let account = try EVMTestAccounts.testAccount(on: .base)
        let (plan, order) = try await OneInchProtocol.$enabledForTesting.withValue(true) {
            let plan = try await engine.planLimitOrder(try E.request(.oneInch))
            let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
            return (plan, EVMTradeEngine.signedOrder(entry.oneInch, chain: .base))
        }
        let calls = (await oneInch.openCalls, await chain.slotReads)
        await #expect(throws: (any Error).self) { _ = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan) }
        #expect(transport.calls("eth_sendRawTransaction").isEmpty)
        #expect(await oneInch.submitted.isEmpty)
        #expect(await oneInch.listCalls == 0)
        #expect(await oneInch.openCalls == calls.0)
        #expect(await chain.slotReads == calls.1)
        // O cancelamento na rede de uma ordem ja assinada nao depende do interruptor (pentest iOS B6): ele consulta a ordem pelo
        // hash e monta o `cancelOrders`.
        await oneInch.answerLookup(OneInchListedOrder(order: try #require(await engine.services.pendingOneInch.entry(plan.id)).oneInch.order,
                                                      orderHash: try #require(Hex.decode(order.id)), remainingMakerAmount: nil, createdAt: nil))
        let cancel = try await engine.planCancel(order, walletID: plan.walletID, account: account)
        #expect((cancel.transactions.first as? EVMTransaction)?.to == OneInchProtocol.router)
        #expect(await oneInch.lookups == 1)
    }

    @Test("Refazer de um registro so na 1inch ou nas duas: le so a faixa na rede, nunca a 1inch")
    func renewalRecordsStay() async throws {
        let oneInch = FakeOneInch()
        let chain = FakeOneInchChain()
        let engine = E.engine(oneInch: oneInch, oneInchChain: chain, transport: try H.baseTransport())
        let any: any TradeEngine = engine
        let account = try EVMTestAccounts.testAccount(on: .base)
        let solo = R.record(.oneInch, orderID: "0x" + String(repeating: "cd", count: 32))
        let both = R.record(.both, orderID: "0x" + String(repeating: "ab", count: 56), hash: "0x" + String(repeating: "cd", count: 32))
        _ = await any.renewalLeft(solo, account: account)
        _ = await any.renewalLeft(both, account: account)
        #expect(await oneInch.listCalls == 0)
        #expect(await oneInch.openCalls == 0)
        #expect(await oneInch.lookups == 0)
    }
}
