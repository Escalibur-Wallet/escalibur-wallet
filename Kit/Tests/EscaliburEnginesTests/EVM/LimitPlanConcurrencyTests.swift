@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// A montagem da ordem limite com as leituras independentes ao mesmo tempo (pedido do dono, 09/12/2026): para as mesmas
/// respostas gravadas, o estado e o plano saem byte a byte iguais aos da leitura em serie de antes (copiada aqui, em
/// `SerialLimitReads`), em qualquer ordem de chegada; e com qualquer conjunto de leituras falhando, o erro que sai e o
/// mesmo que a leitura em serie dava.
@Suite("Ordem limite: as leituras ao mesmo tempo dao o mesmo plano e o mesmo erro", .oneInchOn)
struct LimitPlanConcurrencyTests {
    typealias F = EVMTradeFixtures

    static let weth = TokenRegistry.find(chainID: "base", contract: "0x4200000000000000000000000000000000000006")!
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let walletID = UUID(uuidString: "00000000-0000-0000-0000-000000000042")!
    static let cowBranches = ["open", "token", "code", "network", "gas", "l1", "arbitrum"]
    static let oneInchBranches = ["token", "code", "network", "gas", "l1", "arbitrum", "slot"]

    static func account() throws -> EVMAccount { try EVMEngineSupport.account(try EVMTestAccounts.testAccount(on: .base), chain: .base) }

    static func intent(native: Bool = false, partiallyFillable: Bool = true) throws -> CoWLimitOrderIntent {
        let sell = try EVMEngineSupport.resolve(native ? .native(.base) : F.usdc, on: .base, allowUnlisted: true).tradeAsset(on: .base)
        let buy = try EVMEngineSupport.resolve(native ? F.usdc : weth, on: .base, allowUnlisted: true).tradeAsset(on: .base)
        return try CoWLimitOrderIntent(owner: try account().address, sell: sell, buy: buy, sellAmount: native ? BigUInt(decimal: "10000000000000000")! : F.amount,
                                       buyAmount: native ? BigUInt(30_000_000) : BigUInt(decimal: "40000000000000000")!, validFor: 7 * 86_400,
                                       partiallyFillable: partiallyFillable)
    }

    static func fee() throws -> OneInchFeeTerms {
        try OneInchClient.feeTerms(Data(#"{"whitelist":{"0x7246999fd1bab15b4ac7d1a23c3abeed63c51b86":"0x9c4dffb4f7e8217a8ac0555d67e125f8769284ba"},"feeBps":30,"whitelistDiscountPercent":0,"protocolFeeReceiver":"0x90cbe4bdd538d6e9b379bff5fe72c3d67a521de5","extensionAddress":"0xc0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e","source":"74f8c15e"}"#.utf8), chain: .base)
    }

    // MARK: O plano byte a byte

    @Test("So na CoW (token e nativo): o mesmo estado e o mesmo plano da leitura em serie, em qualquer ordem de chegada")
    func cowSame() async throws {
        for native in [false, true] {
            let intent = try Self.intent(native: native)
            for _ in 0..<6 {
                let answers = RecordedLimitReads(allowance: native ? 0 : 5)
                let serial = try await SerialLimitReads.cow(intent: intent, openTotal: answers.openTotal, reads: answers.reads())
                answers.shuffleDelays()
                let concurrent = try await LimitStateCompose.cow(intent: intent, openTotal: answers.openTotal, reads: answers.reads())
                #expect(Self.same(serial, concurrent))
                let a = try CoWPlanner.planLimitOrder(walletID: Self.walletID, account: Self.account(), intent: intent, state: serial,
                                                      stackingConfirmed: true, now: Self.now)
                let b = try CoWPlanner.planLimitOrder(walletID: Self.walletID, account: Self.account(), intent: intent, state: concurrent,
                                                      stackingConfirmed: true, now: Self.now)
                #expect(Self.samePlan(a.signingPlan, b.signingPlan))
                #expect(a.uid == b.uid)
            }
        }
    }

    @Test("So na 1inch: o mesmo estado, o mesmo token (sem a segunda leitura) e o mesmo plano da leitura em serie")
    func oneInchSame() async throws {
        let intent = try Self.intent(partiallyFillable: false)
        let fee = try Self.fee()
        for _ in 0..<6 {
            let answers = RecordedLimitReads(allowance: 0)
            let serial = try await SerialLimitReads.oneInch(intent: intent, openSellTotal: 7, fee: fee, excluding: [3], reads: answers.reads())
            let serialToken = try await SerialLimitReads.token(intent: intent, reads: answers.reads())
            answers.shuffleDelays()
            let tokenReadsBefore = answers.count("token")
            let side = try await LimitStateCompose.oneInch(intent: intent, openSellTotal: 7, excludingSlots: [3], account: true, reads: answers.reads())
            #expect(answers.count("token") == tokenReadsBefore + 1)
            let concurrent = try #require(side.state(openSellTotal: 7, fee: fee))
            #expect(concurrent.network == serial.network && concurrent.allowance == serial.allowance && concurrent.slot == serial.slot
                    && concurrent.slotWord == serial.slotWord)
            #expect(side.token == serialToken)
            #expect(answers.lastExcluded == [3])
            let a = try DualLimitPlanner.planSolo(walletID: Self.walletID, account: Self.account(), intent: intent, state: serial,
                                                  sellTokenState: serialToken, now: Self.now)
            let b = try DualLimitPlanner.planSolo(walletID: Self.walletID, account: Self.account(), intent: intent, state: concurrent,
                                                  sellTokenState: try #require(side.token), now: Self.now)
            #expect(Self.samePlan(a.signingPlan, b.signingPlan))
            #expect(a.orderHash == b.orderHash)
        }
    }

    @Test("Nas duas: a conta lida uma vez, o mesmo estado dos dois lados e o mesmo plano da leitura em serie")
    func bothSame() async throws {
        let intent = try Self.intent()
        let fee = try Self.fee()
        for _ in 0..<6 {
            let answers = RecordedLimitReads(allowance: 0)
            let (serialCoW, serialOne) = try await SerialLimitReads.both(intent: intent, cowOpenTotal: answers.openTotal, oneInchOpen: 9, fee: fee,
                                                                         excluding: [], reads: answers.reads())
            answers.shuffleDelays()
            let networkReadsBefore = answers.count("network")
            let (cow, side) = try await LimitStateCompose.dual(intent: intent, cowOpenTotal: answers.openTotal, oneInchOpenSellTotal: 9,
                                                               excludingSlots: [], reads: answers.reads())
            // Antes, uma leitura da conta por lado; agora uma so.
            #expect(answers.count("network") == networkReadsBefore + 1)
            #expect(Self.same(serialCoW, cow))
            let oneState = OneInchChainState(network: cow.network.withGas(side.gasEstimate, l1: side.l1DataFee, hasCode: side.routerHasCode),
                                             allowance: side.allowance, slot: side.slot, slotWord: side.slotWord, openSellTotal: 9, fee: fee)
            let serialOneState = OneInchChainState(network: serialCoW.network.withGas(serialOne.network.gasEstimate, l1: serialOne.network.l1DataFee,
                                                                                    hasCode: serialOne.network.destinationHasCode),
                                                   allowance: serialOne.allowance, slot: serialOne.slot, slotWord: serialOne.slotWord,
                                                   openSellTotal: 9, fee: fee)
            let a = try DualLimitPlanner.plan(walletID: Self.walletID, account: Self.account(), intent: intent, cowState: serialCoW,
                                              oneInchState: serialOneState, now: Self.now)
            let b = try DualLimitPlanner.plan(walletID: Self.walletID, account: Self.account(), intent: intent, cowState: cow,
                                              oneInchState: oneState, now: Self.now)
            #expect(Self.samePlan(a.signingPlan, b.signingPlan))
        }
    }

    // MARK: O mesmo erro

    @Test("So na CoW: com qualquer conjunto de leituras falhando, o erro e o da leitura em serie")
    func cowSameError() async throws {
        for native in [false, true] {
            let intent = try Self.intent(native: native)
            for failing in Self.subsets(Self.cowBranches) {
                let answers = RecordedLimitReads(allowance: 0, failing: failing)
                let serial = await Self.error { try await SerialLimitReads.cow(intent: intent, openTotal: answers.openTotal, reads: answers.reads()) }
                answers.reverseDelays()
                let concurrent = await Self.error { try await LimitStateCompose.cow(intent: intent, openTotal: answers.openTotal, reads: answers.reads()) }
                #expect(serial != nil && serial == concurrent, "falhando \(failing.sorted()): em serie \(String(describing: serial)), junto \(String(describing: concurrent))")
            }
        }
    }

    @Test("So na 1inch: com qualquer conjunto de leituras falhando, o erro e o da leitura em serie")
    func oneInchSameError() async throws {
        let intent = try Self.intent(partiallyFillable: false)
        let fee = try Self.fee()
        for failing in Self.subsets(Self.oneInchBranches) {
            let answers = RecordedLimitReads(allowance: 0, failing: failing)
            let serial = await Self.error {
                _ = try await SerialLimitReads.oneInch(intent: intent, openSellTotal: 0, fee: fee, excluding: [], reads: answers.reads())
                _ = try await SerialLimitReads.token(intent: intent, reads: answers.reads())
            }
            answers.reverseDelays()
            let concurrent = await Self.error {
                _ = try await LimitStateCompose.oneInch(intent: intent, openSellTotal: 0, excludingSlots: [], account: true, reads: answers.reads())
            }
            #expect(serial != nil && serial == concurrent, "falhando \(failing.sorted()): em serie \(String(describing: serial)), junto \(String(describing: concurrent))")
        }
    }

    @Test("Nas duas: com qualquer conjunto de leituras falhando, o erro e o da leitura em serie")
    func bothSameError() async throws {
        let intent = try Self.intent()
        let fee = try Self.fee()
        for failing in Self.subsets(Array(Set(Self.cowBranches + Self.oneInchBranches)).sorted()) {
            let answers = RecordedLimitReads(allowance: 0, failing: failing)
            let serial = await Self.error {
                _ = try await SerialLimitReads.both(intent: intent, cowOpenTotal: answers.openTotal, oneInchOpen: 0, fee: fee, excluding: [],
                                                    reads: answers.reads())
            }
            answers.reverseDelays()
            let concurrent = await Self.error {
                _ = try await LimitStateCompose.dual(intent: intent, cowOpenTotal: answers.openTotal, oneInchOpenSellTotal: 0, excludingSlots: [],
                                                     reads: answers.reads())
            }
            #expect(serial != nil && serial == concurrent, "falhando \(failing.sorted()): em serie \(String(describing: serial)), junto \(String(describing: concurrent))")
        }
    }

    @Test("As faixas da 1inch, 4 de cada vez: os valores na ordem, e o erro da primeira que falha na ordem")
    func orderedReads() async throws {
        let width = Gauge()
        let values = try await OrderedReads.run(count: 10, width: 4) { index -> Int in
            await width.enter()
            try await Task.sleep(for: .milliseconds(UInt64((10 - index) % 4)))
            await width.leave()
            return index * 3
        }
        #expect(values == (0..<10).map { $0 * 3 })
        #expect(await width.peak <= 4)
        // A 2 falha devagar e a 6 depressa: sai a 2, como na leitura em serie.
        await #expect(throws: TaggedReadError(name: "2")) {
            _ = try await OrderedReads.run(count: 10, width: 4) { index -> Int in
                try await Task.sleep(for: .milliseconds(index == 2 ? 20 : 1))
                if index == 2 || index == 6 { throw TaggedReadError(name: "\(index)") }
                return index
            }
        }
        #expect(try await OrderedReads.run(count: 0, width: 4) { $0 }.isEmpty)
    }

    @Test("No motor: a lista da 1inch, as faixas, a taxa e a lista da CoW falhando juntas dao o erro de antes")
    func engineErrorOrder() async throws {
        typealias E = EVMOneInchEngineTests
        let transport = try EVMTradeHarness.baseTransport()
        // A lista da 1inch e a taxa falhando: a da lista, que era lida antes.
        let listAndFee = FakeOneInch()
        await listAndFee.failOpenOrders(URLError(.timedOut))
        await listAndFee.failFee(OneInchClientError.feeTermsRefused("teste"))
        let cow = FakeCoW()
        await cow.failOpenTotal(TaggedReadError(name: "cow"))
        let first = E.engine(cow: cow, oneInch: listAndFee, transport: transport)
        await #expect(throws: TradeRefusedForSure(reason: EVMTradeEngine.oneInchUnavailable)) {
            _ = try await first.makeOneInchOrder(try E.request(.both))
        }
        // Uma faixa sem resposta e a taxa recusada: a faixa, que era lida antes da taxa.
        let listed = FakeOneInch()
        await listed.failFee(OneInchClientError.feeTermsRefused("teste"))
        let chain = FakeOneInchChain()
        let lister = E.engine(oneInch: FakeOneInch(), transport: transport)
        await listed.setListed([try await E.listedSolo(lister)])
        await chain.failSlot(TaggedReadError(name: "slot"))
        let second = E.engine(cow: cow, oneInch: listed, oneInchChain: chain, transport: transport)
        await #expect(throws: TaggedReadError(name: "slot")) { _ = try await second.makeOneInchOrder(try E.request(.both)) }
        // So a taxa recusada (e a lista da CoW sem resposta): a taxa, que era lida antes da CoW.
        let feeOnly = FakeOneInch()
        await feeOnly.failFee(OneInchClientError.feeTermsRefused("teste"))
        let third = E.engine(cow: cow, oneInch: feeOnly, transport: transport)
        await #expect(throws: SendEngineError.message(EVMTradeEngine.oneInchFeeRefused)) { _ = try await third.makeOneInchOrder(try E.request(.both)) }
        // So a lista da CoW: o erro dela, como antes.
        let fourth = E.engine(cow: cow, oneInch: FakeOneInch(), transport: transport)
        await #expect(throws: TaggedReadError(name: "cow")) { _ = try await fourth.makeOneInchOrder(try E.request(.both)) }
        // So na CoW, a lista dela falhando: o mesmo erro, antes de qualquer leitura da rede decidir.
        let fifth = EVMTradeHarness.engine(cow: cow, sources: [], transport: transport)
        await #expect(throws: TaggedReadError(name: "cow")) { _ = try await fifth.makeLimitOrder(try LimitSubmitProgressTests.request()) }
    }

    @Test("No motor, com o relogio fixo: o plano das duas, so na 1inch e so na CoW sai igual de uma vez para outra")
    func engineDeterministic() async throws {
        typealias E = EVMOneInchEngineTests
        for venue in [LimitOrderVenue.both, .oneInch] {
            var plans = [SigningPlan]()
            let request = try E.request(venue)
            for _ in 0..<3 {
                var engine = E.engine(oneInch: FakeOneInch(), transport: try EVMTradeHarness.baseTransport())
                var services = engine.services
                services.limitClock = { Self.now }
                engine = EVMTradeEngine(chain: .base, services: services)!
                plans.append(try await engine.makeOneInchOrder(request))
            }
            #expect(plans.dropFirst().allSatisfy { Self.samePlan($0, plans[0]) })
        }
        var cowPlans = [SigningPlan]()
        let cowRequest = try LimitSubmitProgressTests.request()
        for _ in 0..<3 {
            var engine = EVMTradeHarness.engine(cow: FakeCoW(), sources: [], transport: try EVMTradeHarness.baseTransport())
            var services = engine.services
            services.limitClock = { Self.now }
            engine = EVMTradeEngine(chain: .base, services: services)!
            cowPlans.append(try await engine.makeLimitOrder(cowRequest).signingPlan)
        }
        #expect(cowPlans.dropFirst().allSatisfy { Self.samePlan($0, cowPlans[0]) })
    }

    // MARK: Apoio

    static func same(_ a: CoWChainState, _ b: CoWChainState) -> Bool {
        a.network == b.network && a.sellToken == b.sellToken && a.wrapGasEstimate == b.wrapGasEstimate && a.wrapL1DataFee == b.wrapL1DataFee
            && a.openOrdersSellTotal == b.openOrdersSellTotal
    }

    /// O mesmo plano byte a byte: a revisao, cada transacao (todos os campos) e o digest de cada mensagem EIP-712.
    static func samePlan(_ a: SigningPlan, _ b: SigningPlan) -> Bool {
        guard a.review == b.review, a.transactions.count == b.transactions.count, a.createdAt == b.createdAt, a.walletID == b.walletID else { return false }
        return zip(a.transactions, b.transactions).allSatisfy { x, y in
            if let x = x as? EVMTransaction, let y = y as? EVMTransaction { return x == y }
            if let x = x as? EIP712ValidatedMessage, let y = y as? EIP712ValidatedMessage { return x.digest == y.digest }
            return false
        }
    }

    static func error(_ body: () async throws -> Void) async -> String? {
        do {
            try await body()
            return nil
        } catch {
            return String(describing: error)
        }
    }

    static func subsets(_ names: [String]) -> [Set<String>] {
        (1..<(1 << names.count)).map { mask in Set(names.indices.filter { mask & (1 << $0) != 0 }.map { names[$0] }) }
    }
}

struct TaggedReadError: Error, Equatable, CustomStringConvertible {
    let name: String
    var description: String { "falhou: \(name)" }
}

/// O maior numero de leituras ao mesmo tempo.
actor Gauge {
    private var now = 0
    private(set) var peak = 0
    func enter() { now += 1; peak = max(peak, now) }
    func leave() { now -= 1 }
}

/// As respostas gravadas de cada leitura, com uma espera por leitura (para mudar a ordem de chegada) e as que falham.
final class RecordedLimitReads: @unchecked Sendable {
    private let lock = NSLock()
    private var delays: [String: Int] = [:]
    private var counts: [String: Int] = [:]
    private var excluded: Set<UInt64> = []
    let allowance: BigUInt
    let failing: Set<String>

    init(allowance: BigUInt, failing: Set<String> = []) {
        self.allowance = allowance
        self.failing = failing
    }

    static let names = ["open", "token", "code", "network", "gas", "l1", "arbitrum", "slot"]

    func shuffleDelays() { lock.withLock { for name in Self.names { delays[name] = Int.random(in: 0...4) } } }
    /// As que a leitura em serie fazia por ultimo chegam primeiro.
    func reverseDelays() { lock.withLock { for (index, name) in Self.names.enumerated() { delays[name] = Self.names.count - index } } }
    func count(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }
    var lastExcluded: Set<UInt64> { lock.withLock { excluded } }

    private func answer<T>(_ name: String, _ value: T) async throws -> T {
        let wait = lock.withLock { () -> Int in
            counts[name, default: 0] += 1
            return delays[name] ?? 0
        }
        if wait > 0 { try await Task.sleep(for: .milliseconds(wait)) }
        if failing.contains(name) { throw TaggedReadError(name: name) }
        return value
    }

    var openTotal: @Sendable () async throws -> BigUInt { { try await self.answer("open", BigUInt(25_000_000)) } }

    func reads() -> LimitReads {
        let allowance = self.allowance
        return LimitReads(
            tokenReadings: { _, _ in try await self.answer("token", (hasCode: true, balances: [BigUInt(1_000_000_000), BigUInt(900_000_000)],
                                                                     allowances: [allowance, allowance])) },
            hasCode: { _ in try await self.answer("code", true) },
            network: { try await self.answer("network", EVMTradeFixtures.network()) },
            gasUsed: { calls in try await self.answer("gas", calls.map { 40_000 + UInt64($0.data.count) * 10 + ($0.value.isZero ? 0 : 7) }) },
            l1DataFee: { size in try await self.answer("l1", BigUInt(1_000 + size)) },
            arbitrumL1Gas: { _, data in try await self.answer("arbitrum", UInt64(data.count)) },
            freshSlot: { excluding in
                self.lock.withLock { self.excluded = excluding }
                return try await self.answer("slot", (slot: UInt64(7), word: BigUInt(0)))
            }
        )
    }
}

/// A leitura em serie de antes de 09/12/2026, copiada do `TradeStateReader.readCoW` e do `readOneInch` (e do motor, que lia
/// o total das abertas antes e, so na 1inch, o token de novo depois), sobre as mesmas leituras. So para comparar.
enum SerialLimitReads {
    static func cow(intent: CoWLimitOrderIntent, openTotal: @Sendable () async throws -> BigUInt, reads: LimitReads) async throws -> CoWChainState {
        let openOrdersSellTotal = try await openTotal()
        guard let sellToken = intent.orderSellToken else { throw TradeStateError.badResponse("rede sem CoW") }
        async let relayerCode = reads.hasCode(CoWProtocol.vaultRelayer)
        let readings = try await reads.tokenReadings(sellToken.contract, CoWProtocol.vaultRelayer)
        let tokenState = EVMTokenState(contractHasCode: readings.hasCode, balance: readings.balances.min() ?? 0,
                                       allowance: try TradeStateReader.agreedAllowance(readings.allowances))
        let total = openOrdersSellTotal + intent.sellAmount
        let approveData = ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: total)
        let wrapValue = intent.sell.isNative ? intent.sellAmount : 0
        var calls = [TradeSimulationRequest.Call]()
        let current = tokenState.allowance ?? 0
        if current != total {
            if EVMPlanner.requiresZeroFirstApproval(sellToken), !current.isZero {
                calls.append(.init(from: intent.owner, to: sellToken.contract, value: 0, data: ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: 0)))
            }
            calls.append(.init(from: intent.owner, to: sellToken.contract, value: 0, data: approveData))
        }
        let depositData = try TradeWire.depositCall()
        if intent.sell.isNative {
            calls.append(.init(from: intent.owner, to: sellToken.contract, value: wrapValue, data: depositData))
        }
        var approveGas: UInt64 = 60_000
        var wrapGas: UInt64?
        if !calls.isEmpty {
            let gas = try await reads.gasUsed(calls)
            let approveCount = calls.count - (intent.sell.isNative ? 1 : 0)
            if approveCount > 0 { approveGas = gas.prefix(approveCount).max() ?? approveGas }
            if intent.sell.isNative { wrapGas = gas.last }
        }
        let approveL1Gas = try await reads.arbitrumL1Gas(sellToken.contract, approveData)
        let l1 = try await reads.l1DataFee(approveData.count)
        let code = try await relayerCode
        let network = LimitStateCompose.filling(try await reads.network(), gas: approveGas + approveL1Gas, l1: l1, hasCode: code)
        var wrapL1: BigUInt?
        if intent.sell.isNative {
            wrapL1 = try await reads.l1DataFee(depositData.count)
            wrapGas = (wrapGas ?? 0) + (try await reads.arbitrumL1Gas(sellToken.contract, depositData))
        }
        return CoWChainState(network: network, sellToken: tokenState, wrapGasEstimate: wrapGas, wrapL1DataFee: wrapL1,
                             openOrdersSellTotal: openOrdersSellTotal)
    }

    static func oneInch(intent: CoWLimitOrderIntent, openSellTotal: BigUInt, fee: OneInchFeeTerms, excluding: Set<UInt64>,
                        reads: LimitReads) async throws -> OneInchChainState {
        guard let sellToken = intent.orderSellToken else { throw TradeStateError.badResponse("rede sem 1inch") }
        async let routerCode = reads.hasCode(OneInchProtocol.router)
        async let slot = reads.freshSlot(excluding)
        let readings = try await reads.tokenReadings(sellToken.contract, OneInchProtocol.router)
        let allowance = try TradeStateReader.agreedAllowance(readings.allowances)
        let total = openSellTotal + intent.sellAmount
        let approveData = ERC20.approve(spender: OneInchProtocol.router, amount: total)
        var approveGas: UInt64 = 60_000
        if allowance != total {
            var calls = [TradeSimulationRequest.Call]()
            if EVMPlanner.requiresZeroFirstApproval(sellToken), !allowance.isZero {
                calls.append(.init(from: intent.owner, to: sellToken.contract, value: 0, data: ERC20.approve(spender: OneInchProtocol.router, amount: 0)))
            }
            calls.append(.init(from: intent.owner, to: sellToken.contract, value: 0, data: approveData))
            approveGas = try await reads.gasUsed(calls).max() ?? approveGas
        }
        let approveL1Gas = try await reads.arbitrumL1Gas(sellToken.contract, approveData)
        let l1 = try await reads.l1DataFee(approveData.count)
        let code = try await routerCode
        let network = LimitStateCompose.filling(try await reads.network(), gas: approveGas + approveL1Gas, l1: l1, hasCode: code)
        let fresh = try await slot
        return OneInchChainState(network: network, allowance: allowance, slot: fresh.slot, slotWord: fresh.word, openSellTotal: openSellTotal, fee: fee)
    }

    /// O token de novo, como o motor lia so na 1inch (`chainState.token`): o menor saldo e a menor allowance.
    static func token(intent: CoWLimitOrderIntent, reads: LimitReads) async throws -> EVMTokenState {
        guard let sellToken = intent.orderSellToken else { throw TradeStateError.badResponse("token") }
        let readings = try await reads.tokenReadings(sellToken.contract, OneInchProtocol.router)
        return EVMTokenState(contractHasCode: readings.hasCode, balance: readings.balances.min() ?? 0, allowance: readings.allowances.min() ?? 0)
    }

    /// Nas duas, como o motor fazia: o lado da 1inch inteiro (com a conta), depois a lista da CoW e a leitura da CoW.
    static func both(intent: CoWLimitOrderIntent, cowOpenTotal: @Sendable () async throws -> BigUInt, oneInchOpen: BigUInt, fee: OneInchFeeTerms,
                     excluding: Set<UInt64>, reads: LimitReads) async throws -> (CoWChainState, OneInchChainState) {
        let one = try await oneInch(intent: intent, openSellTotal: oneInchOpen, fee: fee, excluding: excluding, reads: reads)
        let cowState = try await cow(intent: intent, openTotal: cowOpenTotal, reads: reads)
        return (cowState, one)
    }
}

/// A 1inch na Escalibur Cold (09/12/2026): o motor so monta a ordem da 1inch da fria com a marca do firmware que a monta
/// (`LimitOrderRequest.coldSignsOneInch`, `ColdBatch.signsOneInch` no app). Sem ela, a fria fica so na CoW, como antes.
@Suite("Fria: a 1inch so com o firmware que a monta", .oneInchOn)
struct ColdOneInchEngineGateTests {
    typealias E = EVMOneInchEngineTests

    static func request(_ venue: LimitOrderVenue, coldSignsOneInch: Bool) throws -> LimitOrderRequest {
        let plain = try E.request(venue)
        var request = LimitOrderRequest(walletID: plain.walletID, chain: plain.chain, account: plain.account, sell: plain.sell, buy: plain.buy,
                                        amountIn: plain.amountIn, minimumOut: plain.minimumOut, validFor: plain.validFor,
                                        signsOnColdDevice: true, venue: venue)
        request.coldSignsOneInch = coldSignsOneInch
        return request
    }

    @Test("Firmware de antes: a 1inch e recusada por baixo, e a escolha so oferece a CoW")
    func oldFirmware() async throws {
        let engine = E.engine(oneInch: FakeOneInch(), transport: try EVMTradeHarness.baseTransport())
        for venue in [LimitOrderVenue.both, .oneInch] {
            await #expect(throws: (any Error).self) { _ = try await engine.planLimitOrder(try Self.request(venue, coldSignsOneInch: false)) }
        }
        let old = try Self.request(.both, coldSignsOneInch: false)
        #expect(LimitOrderVenue.options(chain: .base, sell: old.sell, buy: old.buy, cold: old.coldWithoutOneInch) == [.cow])
    }

    @Test("Firmware 2.13.1.6: so na 1inch e nas duas montam para a fria, com a ordem que o lote leva")
    func newFirmware() async throws {
        let engine = E.engine(oneInch: FakeOneInch(), transport: try EVMTradeHarness.baseTransport())
        for venue in [LimitOrderVenue.both, .oneInch] {
            let request = try Self.request(venue, coldSignsOneInch: true)
            #expect(!request.coldWithoutOneInch)
            let plan = try await engine.planLimitOrder(request)
            let orders = await engine.oneInchOrders(plan: plan)
            #expect(orders.count == 1)
            #expect(plan.transactions.contains { ($0 as? EIP712ValidatedMessage).map { Hash.constantTimeEqual($0.digest, (try? orders[0].orderHash()) ?? []) } == true })
            #expect(LimitOrderVenue.options(chain: .base, sell: request.sell, buy: request.buy, cold: request.coldWithoutOneInch).contains(venue))
        }
    }
}
