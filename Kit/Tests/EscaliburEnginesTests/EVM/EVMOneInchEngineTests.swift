@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// A 1inch no motor EVM, sem rede (pentest de 29/11/2026): a lista so pergunta a 1inch quando o app diz que a conta usou
/// a 1inch nesta rede, a resposta fica 60 s no cache e sai no envio e no cancelamento, a marca do app vem antes do envio,
/// e o envio sem resposta certa sai incerto com a ordem assinada (so o 4xx e recusa certa).
@Suite("Motor EVM: ordens da 1inch", .oneInchOn)
struct EVMOneInchEngineTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness

    static let weth = TokenRegistry.find(chainID: "base", contract: "0x4200000000000000000000000000000000000006")!
    static let minimumOut = BigUInt(decimal: "40000000000000000")!

    static func request(_ venue: LimitOrderVenue) throws -> LimitOrderRequest {
        LimitOrderRequest(walletID: UUID(), chain: .base, account: try EVMTestAccounts.testAccount(on: .base), sell: F.usdc, buy: weth,
                          amountIn: F.amount, minimumOut: minimumOut, validFor: 7 * 86_400, venue: venue)
    }

    static func engine(state: FakeTradeChain = FakeTradeChain(), cow: FakeCoW = FakeCoW(), oneInch: FakeOneInch,
                       oneInchChain: FakeOneInchChain = FakeOneInchChain(), clock: TestClock = TestClock(),
                       transport: EVMFixtureTransport) -> EVMTradeEngine {
        let reader = EVMReader(transport: transport, rpc: [Chain.base.id: testProviders("a", "b", "c")], history: [:],
                               privateRelays: testProviders("relay1", "relay2"))
        var services = EVMTradeServices(
            aggregator: TradeAggregator(sources: []), chainState: state, reader: reader, cow: cow, prices: FakeOracle(prices: nil),
            pendingOrders: EVMPendingLimitOrders(), confirmation: EVMConfirmationPolicy(interval: .milliseconds(1), attempts: 3),
            quoteAddress: { $0 }
        )
        services.oneInch = oneInch
        services.oneInchChain = oneInchChain
        services.pendingOneInch = EVMPendingOneInchOrders()
        services.cancelMemory = OneInchCancelMemory()
        services.fillMemory = OneInchFillMemory()
        services.oneInchOrders = OneInchOrdersCache(clock: { clock.now })
        // A nova tentativa da CoW atrasada (`submitRetryingLag`) sem esperar de verdade.
        services.pause = { _ in }
        return EVMTradeEngine(chain: .base, services: services)!
    }

    /// Uma ordem so da 1inch planejada, como a 1inch a listaria.
    static func listedSolo(_ engine: EVMTradeEngine) async throws -> OneInchListedOrder {
        let plan = try await engine.planLimitOrder(Self.request(.oneInch))
        let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
        return OneInchListedOrder(order: entry.oneInch.order, orderHash: entry.oneInch.orderHash,
                                  remainingMakerAmount: nil, createdAt: nil)
    }

    // MARK: Fix 1: so com a marca, e pelo cache

    @Test("Sem a marca a lista nao pergunta a 1inch; com ela, uma vez a cada 5 minutos, e a rede a cada leitura")
    func listingNeedsTheMark() async throws {
        let oneInch = FakeOneInch()
        let chain = FakeOneInchChain()
        let clock = TestClock()
        let engine = Self.engine(oneInch: oneInch, oneInchChain: chain, clock: clock, transport: try H.baseTransport())
        await oneInch.setListed([try await Self.listedSolo(engine)])
        let account = try EVMTestAccounts.testAccount(on: .base)

        let plain = try await engine.openOrders(account: account)
        let unmarked = try await engine.openOrders(account: account, includeOneInch: false)
        #expect(!plain.contains { $0.venue == .oneInch } && !unmarked.contains { $0.venue == .oneInch })
        // Pelo protocolo, como o app chama.
        let any: any TradeEngine = engine
        _ = try await any.openOrders(account: account)
        #expect(await oneInch.listCalls == 0)
        #expect(await chain.slotReads == 0)

        let marked = try await engine.openOrders(account: account, includeOneInch: true)
        #expect(marked.filter { $0.venue == .oneInch }.count == 1)
        #expect(await oneInch.listCalls == 1)
        // A lista de 6 em 6 s: a 1inch so de novo depois de 5 minutos; a faixa na rede, a cada leitura.
        _ = try await any.openOrders(account: account, includeOneInch: true)
        #expect(await oneInch.listCalls == 1)
        #expect(await chain.slotReads == 2)
        clock.advance(299)
        _ = try await engine.openOrders(account: account, includeOneInch: true)
        #expect(await oneInch.listCalls == 1)
        clock.advance(2)
        _ = try await engine.openOrders(account: account, includeOneInch: true)
        #expect(await oneInch.listCalls == 2)
        #expect(await chain.slotReads == 4)
    }

    @Test("N leituras de 6 s dentro dos 5 minutos: uma consulta a 1inch e N leituras na rede; a execucao aparece na leitura seguinte")
    func pollsInsideTheWindow() async throws {
        let oneInch = FakeOneInch()
        let chain = FakeOneInchChain()
        let clock = TestClock()
        let engine = Self.engine(oneInch: oneInch, oneInchChain: chain, clock: clock, transport: try H.baseTransport())
        let listed = try await Self.listedSolo(engine)
        await oneInch.setListed([listed])
        let account = try EVMTestAccounts.testAccount(on: .base)
        let polls = 49
        for poll in 0..<polls {
            if poll == 30 {
                // A rede diz que a ordem executou (so o bit 0 na faixa): sai da lista nesta leitura, sem a 1inch.
                await chain.setWord(OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: listed.order.makerTraits)), 1)
            }
            let orders = try await engine.openOrders(account: account, includeOneInch: true)
            #expect(orders.contains { $0.venue == .oneInch } == (poll < 30))
            clock.advance(6)
        }
        #expect(await oneInch.listCalls == 1)
        #expect(await chain.slotReads == polls)
    }

    @Test("A 1inch com o 429 ou fora do ar: vale a ultima lista guardada, e a CoW aparece sempre")
    func failureKeepsTheLastList() async throws {
        let cow = FakeCoW()
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)
        let cowUID = [UInt8](repeating: 0xAB, count: 32) + owner.bytes + [0x7F, 0xFF, 0xFF, 0xFF]
        await cow.setOpen([EVMLimitOrderTests.status(uid: cowUID, owner: owner)])
        let oneInch = FakeOneInch()
        let clock = TestClock()
        let engine = Self.engine(cow: cow, oneInch: oneInch, clock: clock, transport: try H.baseTransport())
        await oneInch.setListed([try await Self.listedSolo(engine)])
        let account = try EVMTestAccounts.testAccount(on: .base)
        #expect(try await engine.openOrders(account: account, includeOneInch: true).count == 2)
        clock.advance(301)
        await oneInch.failList(OneInchClientError.rejected(429))
        let kept = try await engine.openOrders(account: account, includeOneInch: true)
        #expect(kept.contains { $0.venue == .oneInch } && kept.contains { $0.venue == .cow })
        #expect(await oneInch.listCalls == 2)

        // Sem lista guardada nenhuma: so a CoW, como sempre.
        let fresh = FakeOneInch()
        await fresh.failList(HTTPClient.Failure.timeout)
        let other = Self.engine(cow: cow, oneInch: fresh, transport: try H.baseTransport())
        let only = try await other.openOrders(account: account, includeOneInch: true)
        #expect(only.map(\.venue) == [.cow])
    }

    @Test("O plano pergunta a 1inch direto, sem o cache")
    func planningIsUncached() async throws {
        let oneInch = FakeOneInch()
        let engine = Self.engine(oneInch: oneInch, transport: try H.baseTransport())
        _ = try await engine.planLimitOrder(Self.request(.oneInch))
        _ = try await engine.planLimitOrder(Self.request(.oneInch))
        #expect(await oneInch.openCalls == 2)
        #expect(await oneInch.listCalls == 0)
    }

    @Test("A marca do app vem antes do envio a 1inch, e o envio e o cancelamento tiram a lista do cache")
    func markBeforeSubmitAndInvalidation() async throws {
        let events = EventLog()
        let oneInch = FakeOneInch(events: events)
        let transport = try H.baseTransport()
        let engine = Self.engine(oneInch: oneInch, transport: transport)
        let account = try EVMTestAccounts.testAccount(on: .base)
        _ = try await engine.openOrders(account: account, includeOneInch: true)
        #expect(await oneInch.listCalls == 1)

        let plan = try await engine.planLimitOrder(Self.request(.oneInch))
        let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
        let any: any TradeEngine = engine
        let result = try await any.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: { await events.add("marca") })
        #expect(await events.events == ["marca", "1inch"])
        #expect(result == TradeSubmission(ids: [Hex.encode(entry.oneInch.orderHash, prefix: true)]))
        #expect(await oneInch.submitted == [entry.oneInch.orderHash])

        // O envio tirou a lista do cache: a leitura seguinte pergunta de novo, e ja ve a ordem.
        let listed = OneInchListedOrder(order: entry.oneInch.order, orderHash: entry.oneInch.orderHash, remainingMakerAmount: nil, createdAt: nil)
        await oneInch.setListed([listed])
        let orders = try await engine.openOrders(account: account, includeOneInch: true)
        #expect(await oneInch.listCalls == 2)
        let open = try #require(orders.first { $0.venue == .oneInch })

        // Pentest de 15/12/2026, B4: a linha da lista ja traz a ordem conferida; o cancelamento nao pede a 1inch de novo.
        #expect(open.oneInchOrder == entry.oneInch.order)
        let lookupsBefore = await oneInch.lookups
        // O cancelamento na rede tambem.
        await oneInch.answerLookup(nil)
        let cancel = try await engine.planCancel(open, walletID: plan.walletID, account: account)
        #expect(await oneInch.lookups == lookupsBefore)
        _ = try await engine.submit(try EVMTestAccounts.sign(cancel), plan: cancel)
        _ = try await engine.openOrders(account: account, includeOneInch: true)
        #expect(await oneInch.listCalls == 3)
    }

    @Test("Sem a 1inch no ar, a lista sai so com a CoW; a descoberta da fria diz se ha ordem, pelo mesmo cache, e falha sem resposta")
    func discovery() async throws {
        let oneInch = FakeOneInch()
        let engine = Self.engine(oneInch: oneInch, transport: try H.baseTransport())
        let account = try EVMTestAccounts.testAccount(on: .base)
        let any: any TradeEngine = engine
        #expect(try await any.hasOneInchOrders(account: account) == false)
        #expect(await oneInch.listCalls == 1)

        let other = Self.engine(oneInch: FakeOneInch(), transport: try H.baseTransport())
        let listed = try await Self.listedSolo(other)
        let withOrders = FakeOneInch()
        await withOrders.setListed([listed])
        let found = Self.engine(oneInch: withOrders, transport: try H.baseTransport())
        #expect(try await found.hasOneInchOrders(account: account))
        // A leitura da lista logo depois usa a mesma resposta: uma consulta so.
        let orders = try await found.openOrders(account: account, includeOneInch: true)
        #expect(orders.contains { $0.venue == .oneInch })
        #expect(await withOrders.listCalls == 1)

        let down = FakeOneInch()
        await down.failList(HTTPClient.Failure.timeout)
        let offline = Self.engine(oneInch: down, transport: try H.baseTransport())
        await #expect(throws: (any Error).self) { _ = try await offline.hasOneInchOrders(account: account) }
        #expect(try await offline.openOrders(account: account, includeOneInch: true).isEmpty)
    }

    @Test("Fora da EVM a 1inch nao existe: o padrao do protocolo nao pergunta nada")
    func defaultsOutsideEVM() async throws {
        let engine = try #require(TradeEngines.engine(for: .xrpl))
        #expect(try await engine.hasOneInchOrders(account: TestAccounts.xrpl) == false)
    }

    // MARK: Fix 3: recusa certa e envio incerto

    @Test("So na 1inch: o 4xx e recusa certa, com o code; a ordem ja assinada sai com o cancelamento na cadeia (pentest B6)")
    func soloRefused() async throws {
        let oneInch = FakeOneInch()
        await oneInch.failSubmit(OneInchClientError.rejected(400, code: "INVALIDFEE"))
        let engine = Self.engine(oneInch: oneInch, transport: try H.baseTransport())
        let account = try EVMTestAccounts.testAccount(on: .base)
        let plan = try await engine.planLimitOrder(Self.request(.oneInch))
        #expect(await oneInch.feeCalls == 1)
        let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
        var refusal: TradeRefusedForSure?
        do { _ = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan) } catch let error as TradeRefusedForSure { refusal = error }
        #expect(refusal?.reason == "A 1inch recusou a ordem (INVALIDFEE). Ela já foi assinada e continua válida no contrato da 1inch até o prazo, mesmo fora do livro. Para garantir que ninguém a execute, cancele na rede: custa a taxa da rede.")
        let order = try #require(refusal?.signedOrder)
        #expect(order.venue == .oneInch && order.id == Hex.encode(entry.oneInch.orderHash, prefix: true) && order.cancellations == [.onchain])
        // O registro fica: a 1inch nao lista a ordem recusada, e o cancelamento na cadeia sai da ordem assinada aqui.
        #expect(await engine.services.pendingOneInch.entry(plan.id)?.oneInchSent == true)
        let cancel = try await engine.planCancel(order, walletID: plan.walletID, account: account)
        let tx = try #require(cancel.transactions.first as? EVMTransaction)
        #expect(tx.to == OneInchProtocol.router)
        #expect(tx.data == (try OneInchNonces.cancelCall(orders: [(traits: entry.oneInch.order.makerTraits, hash: entry.oneInch.orderHash)])))

        // Sem o code, o mesmo texto sem o parentese.
        let quiet = FakeOneInch()
        await quiet.failSubmit(OneInchClientError.rejected(400))
        let other = Self.engine(oneInch: quiet, transport: try H.baseTransport())
        let second = try await other.planLimitOrder(Self.request(.oneInch))
        var quietRefusal: TradeRefusedForSure?
        do { _ = try await other.submit(try EVMTestAccounts.sign(second), plan: second) } catch let error as TradeRefusedForSure { quietRefusal = error }
        #expect(quietRefusal?.reason.hasPrefix("A 1inch recusou a ordem. Ela já foi assinada") == true)
    }

    @Test("fee-info recusado (contrato ou taxa fora do compilado): nada e assinado")
    func feeTermsRefused() async throws {
        let oneInch = FakeOneInch()
        await oneInch.failFee(OneInchClientError.feeTermsRefused("extensionAddress"))
        let engine = Self.engine(oneInch: oneInch, transport: try H.baseTransport())
        await #expect(throws: SendEngineError.message("A 1inch pediu uma taxa fora do que a Escalibur aceita para este par. Nada foi assinado. Crie a ordem só na CoW.")) {
            _ = try await engine.planLimitOrder(Self.request(.oneInch))
        }
        await oneInch.failFee(HTTPClient.Failure.timeout)
        await #expect(throws: (any Error).self) { _ = try await engine.planLimitOrder(Self.request(.both)) }
        #expect(await oneInch.feeCalls == 2)
    }

    @Test("So na 1inch, sem resposta: incerto com a ordem assinada; o cancelamento na rede sai do registro; o reenvio manda a mesma ordem")
    func soloUncertainThenResend() async throws {
        let oneInch = FakeOneInch()
        await oneInch.failSubmit(HTTPClient.Failure.timeout)
        let transport = try H.baseTransport()
        let engine = Self.engine(oneInch: oneInch, transport: transport)
        let account = try EVMTestAccounts.testAccount(on: .base)
        let plan = try await engine.planLimitOrder(Self.request(.oneInch))
        let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
        let signed = try EVMTestAccounts.sign(plan)
        let hash = Hex.encode(entry.oneInch.orderHash, prefix: true)

        var uncertain: TradeSubmissionUncertain?
        do { _ = try await engine.submit(signed, plan: plan) } catch let error as TradeSubmissionUncertain { uncertain = error }
        let order = try #require(uncertain?.signedOrder)
        #expect(order.venue == .oneInch && order.id == hash && order.cancellations == [.onchain])
        #expect(order.remainingSell == F.amount && order.minimumBuy == Self.minimumOut && order.siblingID == nil)
        #expect(uncertain?.notes.last == "A ordem já foi assinada e pode estar com a 1inch. Só o cancelamento na cadeia garante que ela não executa: custa a taxa da rede e não depende da 1inch.")
        // Nao e da CoW: nada de guardar para o acompanhamento em segundo plano (o UID da CoW tem 56 bytes).
        #expect(SignedOrderRecord(order, walletID: plan.walletID) == nil)
        #expect(await engine.services.pendingOneInch.entry(plan.id)?.oneInchSent == true)

        // A 1inch nao lista a ordem: o cancelamento na rede e montado da ordem assinada aqui.
        let cancel = try await engine.planCancel(order, walletID: plan.walletID, account: account)
        #expect((cancel.transactions.first as? EVMTransaction)?.to == OneInchProtocol.router)

        // O reenvio: a mesma ordem, sem a autorizacao de novo.
        let broadcasts = transport.calls("eth_sendRawTransaction").count
        await oneInch.failSubmit(nil)
        let ids = try await engine.submit(signed, plan: plan)
        #expect(ids == [hash])
        #expect(await oneInch.submitted == [entry.oneInch.orderHash])
        #expect(transport.calls("eth_sendRawTransaction").count == broadcasts)
        #expect(await engine.services.pendingOneInch.entry(plan.id) == nil)
    }

    @Test("Reenvio: a 1inch diz que ja tem o hash; criada so se a consulta devolver esta mesma ordem")
    func resendDuplicate() async throws {
        for same in [true, false] {
            let oneInch = FakeOneInch()
            await oneInch.failSubmit(HTTPClient.Failure.offline)
            let engine = Self.engine(oneInch: oneInch, transport: try H.baseTransport())
            let plan = try await engine.planLimitOrder(Self.request(.oneInch))
            let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
            let signed = try EVMTestAccounts.sign(plan)
            await #expect(throws: TradeSubmissionUncertain.self) { _ = try await engine.submit(signed, plan: plan) }
            await oneInch.failSubmit(OneInchClientError.rejected(400))
            if same {
                await oneInch.answerLookup(OneInchListedOrder(order: entry.oneInch.order, orderHash: entry.oneInch.orderHash,
                                                              remainingMakerAmount: nil, createdAt: nil))
                #expect(try await engine.submit(signed, plan: plan) == [Hex.encode(entry.oneInch.orderHash, prefix: true)])
            } else {
                await #expect(throws: TradeRefusedForSure.self) { _ = try await engine.submit(signed, plan: plan) }
            }
            #expect(await oneInch.lookups == 1)
        }
    }

    @Test("Reenvio com o 4xx e a consulta sem resposta: continua incerto")
    func resendLookupDown() async throws {
        let oneInch = FakeOneInch()
        await oneInch.failSubmit(HTTPClient.Failure.timeout)
        let engine = Self.engine(oneInch: oneInch, transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(Self.request(.oneInch))
        let signed = try EVMTestAccounts.sign(plan)
        await #expect(throws: TradeSubmissionUncertain.self) { _ = try await engine.submit(signed, plan: plan) }
        await oneInch.failSubmit(OneInchClientError.rejected(409))
        await oneInch.failLookup(HTTPClient.Failure.timeout)
        await #expect(throws: TradeSubmissionUncertain.self) { _ = try await engine.submit(signed, plan: plan) }
        #expect(await engine.services.pendingOneInch.entry(plan.id) != nil)
    }

    @Test("Nas duas, a CoW criada e a 1inch recusou ou nao respondeu: a da CoW e a criada, e a nota diz o que houve com a 1inch")
    func dualLostTheOneInchLeg() async throws {
        let cases: [(any Error, String)] = [
            (OneInchClientError.rejected(400), "A ordem ficou na CoW: a 1inch recusou a parte dela. Essa parte já foi assinada e continua válida no contrato da 1inch até o prazo, mesmo fora do livro. Para garantir que ela não execute, cancele na rede: custa a taxa da rede."),
            (HTTPClient.Failure.timeout, "A ordem está na CoW e pode estar também na 1inch, que não respondeu com certeza. Confira em Ordens abertas."),
        ]
        for (failure, note) in cases {
            let cow = FakeCoW()
            let oneInch = FakeOneInch()
            await oneInch.failSubmit(failure)
            let engine = Self.engine(state: FakeTradeChain(tokenBalance: F.amount), cow: cow, oneInch: oneInch,
                                     oneInchChain: FakeOneInchChain(ceiling: F.amount), transport: try H.baseTransport())
            let plan = try await engine.planLimitOrder(Self.request(.both))
            let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
            let cowPlan = try #require(entry.cow)
            let result = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {})
            #expect(result.ids == [Hex.encode(cowPlan.uid, prefix: true)] && result.note == note)
            // O registro das gemeas volta mesmo assim: a da 1inch ja foi assinada e vale no contrato ate o prazo.
            #expect(result.twin?.cowUID == Hex.encode(cowPlan.uid, prefix: true))
            // A da CoW foi criada como qualquer ordem da CoW (o UID conferido).
            #expect(await cow.submitted == [cowPlan.uid])
            // A da 1inch assinada volta junto (revisao de 05/12/2026), como na so da 1inch: a tela oferece o cancelamento na rede,
            // e o registro do envio fica ate o prazo, para montar o cancelamento sem a 1inch lista-la.
            let order = try #require(result.signedOrder)
            #expect(order.venue == .oneInch && order.id == Hex.encode(entry.oneInch.orderHash, prefix: true) && order.cancellations == [.onchain])
            #expect(order.siblingID == Hex.encode(cowPlan.uid, prefix: true))
            #expect(await engine.services.pendingOneInch.entry(plan.id)?.oneInchSent == true)
            let cancel = try await engine.planCancel(order, walletID: plan.walletID, account: try EVMTestAccounts.testAccount(on: .base))
            let tx = try #require(cancel.transactions.first as? EVMTransaction)
            #expect(tx.to == OneInchProtocol.router)
            #expect(tx.data == (try OneInchNonces.cancelCall(orders: [(traits: entry.oneInch.order.makerTraits, hash: entry.oneInch.orderHash)])))
        }
    }

    @Test("Nas duas, as duas criadas: os dois ids, sem nota")
    func dualBothCreated() async throws {
        let cow = FakeCoW()
        let oneInch = FakeOneInch()
        let engine = Self.engine(state: FakeTradeChain(tokenBalance: F.amount), cow: cow, oneInch: oneInch,
                                 oneInchChain: FakeOneInchChain(ceiling: F.amount), transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(Self.request(.both))
        let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
        let result = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {})
        let cowUID = Hex.encode(try #require(entry.cow).uid, prefix: true)
        #expect(result.ids == [cowUID, Hex.encode(entry.oneInch.orderHash, prefix: true)] && result.note == nil)
        // O registro das gemeas: so os ids, a faixa, o prazo e os valores (nenhum cancelamento assinado junto).
        let twin = try #require(result.twin)
        #expect(twin.cowUID == cowUID && twin.oneInchHash == Hex.encode(entry.oneInch.orderHash, prefix: true))
        #expect(twin.oneInchSlot == 7 && twin.sellAmount == F.amount)
        #expect(!plan.transactions.contains { ($0 as? EIP712ValidatedMessage)?.typedData.primaryType == "OrderCancellations" })
        #expect(await cow.cancelled.isEmpty)
    }

    // MARK: O cache sozinho

    @Test("Cache: 5 minutos por dono e rede, e o invalidar no meio de uma leitura nao grava a lista velha")
    func cacheRules() async throws {
        let clock = TestClock()
        let cache = OneInchOrdersCache(clock: { clock.now })
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)
        let empty = OneInchOrderList(orders: [], unrecognized: 0)
        let reads = EventLog()
        _ = try await cache.list(owner: owner, chain: .base) { await reads.add("base"); return empty }
        _ = try await cache.list(owner: owner, chain: .base) { await reads.add("base"); return empty }
        _ = try await cache.list(owner: owner, chain: .arbitrum) { await reads.add("arbitrum"); return empty }
        #expect(await reads.events == ["base", "arbitrum"])
        await cache.invalidate(owner: owner, chain: .base)
        _ = try await cache.list(owner: owner, chain: .base) { await reads.add("base"); return empty }
        // Vencida: pergunta de novo. Uma leitura em voo quando o envio invalida: a resposta dela nao fica.
        clock.advance(301)
        _ = try await cache.list(owner: owner, chain: .arbitrum) {
            await cache.invalidate(owner: owner, chain: .arbitrum)
            await reads.add("arbitrum")
            return empty
        }
        _ = try await cache.list(owner: owner, chain: .arbitrum) { await reads.add("arbitrum"); return empty }
        #expect(await reads.events == ["base", "arbitrum", "base", "arbitrum", "arbitrum"])
    }

    // MARK: A espera depois da falha (o 429 da chave compartilhada)

    @Test("Depois de uma falha, N leituras de 6 s dentro da espera fazem uma chamada so, e a mesma falha volta sem chamar")
    func backoffHoldsThePolls() async throws {
        let clock = TestClock()
        let cache = OneInchOrdersCache(clock: { clock.now })
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)
        let reads = ReadCounter()
        let failing: @Sendable () async throws -> OneInchOrderList = { await reads.add(); throw OneInchClientError.rejected(429) }
        for _ in 0..<10 {
            await #expect(throws: OneInchClientError.rejected(429)) { _ = try await cache.list(owner: owner, chain: .base, read: failing) }
            clock.advance(5.9)
        }
        #expect(await reads.count == 1)
        // A outra rede do mesmo dono nao fica presa na espera desta.
        _ = try? await cache.list(owner: owner, chain: .arbitrum, read: failing)
        #expect(await reads.count == 2)
    }

    @Test("A espera dobra a cada falha seguida (60, 120, 240 s) e para em 5 minutos")
    func backoffDoublesAndCaps() async throws {
        #expect([1, 2, 3, 4, 5, 9].map(OneInchOrdersCache.backoff(streak:)) == [60, 120, 240, 300, 300, 300])
        let clock = TestClock()
        let cache = OneInchOrdersCache(clock: { clock.now })
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)
        let reads = ReadCounter()
        let failing: @Sendable () async throws -> OneInchOrderList = { await reads.add(); throw HTTPClient.Failure.timeout }
        _ = try? await cache.list(owner: owner, chain: .base, read: failing)
        var calls = 1
        for wait in [60.0, 120, 240, 300, 300] {
            clock.advance(wait - 1)
            _ = try? await cache.list(owner: owner, chain: .base, read: failing)
            #expect(await reads.count == calls)
            clock.advance(1)
            _ = try? await cache.list(owner: owner, chain: .base, read: failing)
            calls += 1
            #expect(await reads.count == calls)
        }
    }

    @Test("O sucesso zera a espera: a falha seguinte volta a esperar 60 s; o invalidar tambem")
    func successResetsTheBackoff() async throws {
        let clock = TestClock()
        let cache = OneInchOrdersCache(clock: { clock.now })
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)
        let reads = ReadCounter()
        let failing: @Sendable () async throws -> OneInchOrderList = { await reads.add(); throw HTTPClient.Failure.timeout }
        let empty = OneInchOrderList(orders: [], unrecognized: 0)
        let working: @Sendable () async throws -> OneInchOrderList = { await reads.add(); return empty }
        // Tres falhas seguidas: a espera chegou a 240 s.
        _ = try? await cache.list(owner: owner, chain: .base, read: failing)
        clock.advance(60)
        _ = try? await cache.list(owner: owner, chain: .base, read: failing)
        clock.advance(120)
        _ = try? await cache.list(owner: owner, chain: .base, read: failing)
        clock.advance(240)
        _ = try await cache.list(owner: owner, chain: .base, read: working)
        #expect(await reads.count == 4)
        // Venceu a lista, e a 1inch falhou de novo: a espera e de 60 s outra vez, nao de 300.
        clock.advance(301)
        _ = try await cache.list(owner: owner, chain: .base, read: failing)
        clock.advance(60)
        _ = try await cache.list(owner: owner, chain: .base, read: working)
        #expect(await reads.count == 6)

        // O invalidar (envio ou cancelamento) tira a espera: a leitura seguinte chama na hora.
        clock.advance(301)
        _ = try await cache.list(owner: owner, chain: .base, read: failing)
        #expect(await reads.count == 7)
        await cache.invalidate(owner: owner, chain: .base)
        _ = try await cache.list(owner: owner, chain: .base, read: working)
        #expect(await reads.count == 8)
    }

    @Test("Na espera, vale a ultima lista guardada mesmo depois dos 5 minutos, sem chamar a 1inch")
    func staleListDuringBackoff() async throws {
        let clock = TestClock()
        let cache = OneInchOrdersCache(clock: { clock.now })
        let other = Self.engine(oneInch: FakeOneInch(), transport: try H.baseTransport())
        let listed = try await Self.listedSolo(other)
        let owner = listed.order.maker
        let reads = ReadCounter()
        let kept = OneInchOrderList(orders: [listed], unrecognized: 0)
        _ = try await cache.list(owner: owner, chain: .base) { await reads.add(); return kept }
        clock.advance(301)
        let failing: @Sendable () async throws -> OneInchOrderList = { await reads.add(); throw OneInchClientError.rejected(429) }
        for _ in 0..<10 {
            // A lista tem de 301 a 354 s: vencida, e mesmo assim e ela que volta enquanto dura a espera.
            let served = try await cache.list(owner: owner, chain: .base, read: failing)
            #expect(served.orders.map(\.orderHash) == [listed.orderHash])
            clock.advance(5.9)
        }
        #expect(await reads.count == 2)
    }

    @Test("Duas leituras ao mesmo tempo da mesma chave: uma chamada a 1inch, e as duas recebem a mesma resposta")
    func concurrentReadsCoalesce() async throws {
        let clock = TestClock()
        let cache = OneInchOrdersCache(clock: { clock.now })
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)
        let reads = ReadCounter()
        let gate = Gate()
        let slow: @Sendable () async throws -> OneInchOrderList = {
            await reads.add()
            await gate.wait()
            return OneInchOrderList(orders: [], unrecognized: 7)
        }
        let first = Task { try await cache.list(owner: owner, chain: .base, read: slow) }
        while await reads.count == 0 { await Task.yield() }
        let second = Task { try await cache.list(owner: owner, chain: .base, read: slow) }
        // A segunda chegou com a primeira em voo: sem a uniao, ela chamaria a 1inch de novo aqui.
        try await Task.sleep(for: .milliseconds(100))
        #expect(await reads.count == 1)
        await gate.open()
        let answers = try await [first.value, second.value]
        #expect(answers.map(\.unrecognized) == [7, 7])
        #expect(await reads.count == 1)

        // A mesma uniao na falha: uma chamada, as duas recebem o erro, e a espera vale para as duas.
        clock.advance(301)
        let failGate = Gate()
        let slowFailing: @Sendable () async throws -> OneInchOrderList = {
            await reads.add()
            await failGate.wait()
            throw OneInchClientError.rejected(429)
        }
        let third = Task { try await cache.list(owner: owner, chain: .base, read: slowFailing) }
        while await reads.count == 1 { await Task.yield() }
        let fourth = Task { try await cache.list(owner: owner, chain: .base, read: slowFailing) }
        try await Task.sleep(for: .milliseconds(100))
        await failGate.open()
        // A lista de antes continua guardada: as duas recebem ela.
        let stale = try await [third.value, fourth.value]
        #expect(stale.map(\.unrecognized) == [7, 7])
        #expect(await reads.count == 2)
    }

    @Test("A descoberta da fria usa a mesma entrada e a mesma espera: sem resposta, nenhuma chamada a mais ate a espera passar")
    func discoveryRespectsTheBackoff() async throws {
        let oneInch = FakeOneInch()
        let clock = TestClock()
        let engine = Self.engine(oneInch: oneInch, clock: clock, transport: try H.baseTransport())
        let account = try EVMTestAccounts.testAccount(on: .base)
        let any: any TradeEngine = engine
        await oneInch.failList(OneInchClientError.rejected(429))
        await #expect(throws: (any Error).self) { _ = try await any.hasOneInchOrders(account: account) }
        // A descoberta tenta de novo a cada leitura, e a lista junto: nenhuma das duas chama a 1inch na espera.
        for _ in 0..<9 {
            clock.advance(6)
            await #expect(throws: (any Error).self) { _ = try await any.hasOneInchOrders(account: account) }
            #expect(try await engine.openOrders(account: account, includeOneInch: true).isEmpty)
        }
        #expect(await oneInch.listCalls == 1)
        // Passou a espera e a 1inch voltou: uma chamada para a descoberta, e a lista usa a mesma resposta.
        clock.advance(6)
        await oneInch.failList(nil)
        #expect(try await any.hasOneInchOrders(account: account) == false)
        _ = try await engine.openOrders(account: account, includeOneInch: true)
        #expect(try await any.hasOneInchOrders(account: account) == false)
        #expect(await oneInch.listCalls == 2)
    }
}

// MARK: Apoio

actor ReadCounter {
    private(set) var count = 0
    func add() { count += 1 }
}

/// Segura a leitura ate o teste abrir.
actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

actor EventLog {
    private(set) var events: [String] = []
    func add(_ event: String) { events.append(event) }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_795_000_000)
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// A 1inch sem rede. O envio passa pela conferencia real do `OneInchClient` (o hash, a forma da Escalibur e a assinatura
/// recuperando o dono) antes de responder.
actor FakeOneInch: EVMOneInchService {
    private(set) var listed: [OneInchListedOrder] = []
    private(set) var listCalls = 0
    private(set) var openCalls = 0
    private(set) var lookups = 0
    private(set) var submitted: [[UInt8]] = []
    private var submitFailure: (any Error)?
    private var listFailure: (any Error)?
    private var lookupAnswer: OneInchListedOrder?
    private var lookupFailure: (any Error)?
    private let events: EventLog?

    init(events: EventLog? = nil) { self.events = events }

    func setListed(_ orders: [OneInchListedOrder]) { listed = orders }
    func failSubmit(_ error: (any Error)?) { submitFailure = error }
    func failList(_ error: (any Error)?) { listFailure = error }
    func answerLookup(_ order: OneInchListedOrder?) { lookupAnswer = order }
    func failLookup(_ error: (any Error)?) { lookupFailure = error }
    private(set) var feeCalls = 0
    private var feeFailure: (any Error)?
    func failFee(_ error: (any Error)?) { feeFailure = error }
    /// Auditoria 2 (17/12/2026): o tempo de cada `/fee-info` (a vez do lote na chave real e 1,5 s).
    private var feeDelay: Duration?
    func delayFee(_ delay: Duration?) { feeDelay = delay }
    /// The time of each `/fee-info` on the test's clock (in place of a real pause): `tick` runs on every call.
    private var feeTick: (@Sendable () -> Void)?
    func tickFee(_ tick: (@Sendable () -> Void)?) { feeTick = tick }
    /// As primeiras `count` chamadas da taxa falham com 429 (a chave esgotada por outros).
    private var feeLimitedLeft = 0
    func limitFee(_ count: Int) { feeLimitedLeft = count }

    /// O /fee-info da Base de 29/11/2026, pela mesma leitura do cliente (a conferencia contra as constantes compiladas).
    func feeTerms(chain: Chain, makerAsset: EVMAddress, takerAsset: EVMAddress, makingAmount: BigUInt, takingAmount: BigUInt) async throws -> OneInchFeeTerms {
        feeCalls += 1
        if let feeDelay { try await Task.sleep(for: feeDelay) }
        feeTick?()
        if let feeFailure { throw feeFailure }
        if feeLimitedLeft > 0 {
            feeLimitedLeft -= 1
            throw HTTPClient.Failure.status(429)
        }
        return try OneInchClient.feeTerms(Data(#"{"whitelist":{"0x7246999fd1bab15b4ac7d1a23c3abeed63c51b86":"0x9c4dffb4f7e8217a8ac0555d67e125f8769284ba"},"feeBps":30,"whitelistDiscountPercent":0,"protocolFeeReceiver":"0x90cbe4bdd538d6e9b379bff5fe72c3d67a521de5","extensionAddress":"0xc0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e","source":"74f8c15e"}"#.utf8), chain: chain)
    }

    /// Pentest de 15/12/2026, F2: como o cliente de verdade, a sessao e conferida antes do POST (a vez aqui e sempre dada).
    private(set) var sessionChecks = 0
    func submit(_ plan: OneInchLimitOrderPlan, signature: SignedTransaction, owner: EVMAddress,
                stillSameSession: (@Sendable () async -> Bool)?) async throws {
        _ = try OneInchClient.submissionBody(plan, signature: signature, owner: owner)
        if let stillSameSession {
            sessionChecks += 1
            guard await stillSameSession() else { throw OneInchClientError.notSent }
        }
        await events?.add("1inch")
        if let submitFailure { throw submitFailure }
        submitted.append(plan.orderHash)
    }

    /// A lista do plano (`openOrders`) falha assim.
    private var openFailure: (any Error)?
    func failOpenOrders(_ error: (any Error)?) { openFailure = error }

    func openOrders(owner: EVMAddress, chain: Chain) async throws -> OneInchOrderList {
        openCalls += 1
        if let openFailure { throw openFailure }
        return OneInchOrderList(orders: listed.filter { $0.order.maker == owner }, unrecognized: 0)
    }

    func orders(owner: EVMAddress, chain: Chain, statuses: String) async throws -> OneInchOrderList {
        listCalls += 1
        if let listFailure { throw listFailure }
        return OneInchOrderList(orders: listed.filter { $0.order.maker == owner }, unrecognized: 0)
    }

    func order(hash: [UInt8], owner: EVMAddress, chain: Chain) async throws -> OneInchListedOrder? {
        lookups += 1
        if let lookupFailure { throw lookupFailure }
        return lookupAnswer
    }
}

/// O que o lado da 1inch le da rede, sintetico: a faixa 7 livre, nenhuma autorizacao, o saldo pelo maior das fontes.
actor FakeOneInchChain: EVMOneInchChainReading {
    private(set) var slotReads = 0
    private var words: [UInt64: BigUInt] = [:]
    let ceiling: BigUInt

    init(ceiling: BigUInt = BigUInt(1_000_000_000)) { self.ceiling = ceiling }

    func setWord(_ slot: UInt64, _ word: BigUInt) { words[slot] = word }
    /// O saldo da moeda da rede que o lado da 1inch le (1 ETH, salvo outro; 15/12/2026).
    private var nativeBalance = BigUInt(decimal: "1000000000000000000")!
    func setNativeBalance(_ balance: BigUInt) { nativeBalance = balance }
    /// A leitura da faixa falha assim (sem resposta da rede).
    private var slotFailure: (any Error)?
    func failSlot(_ error: (any Error)?) { slotFailure = error }

    /// As faixas que o plano pediu para evitar no sorteio (registros locais e lista da 1inch).
    private(set) var excludedSlots: Set<UInt64> = []
    /// A faixa que o "sorteio" devolve (7, salvo outra).
    private var nextSlot: UInt64 = 7
    func setNextSlot(_ slot: UInt64) { nextSlot = slot }
    /// O sorteio de verdade (uma faixa ao acaso, fora das pedidas para evitar): o lote grande monta cada ordem numa faixa
    /// (15/12/2026). Desligado, a faixa e sempre `nextSlot`.
    private var freshSlots = false
    func setFreshSlots(_ value: Bool) { freshSlots = value }

    func readOneInch(intent: CoWLimitOrderIntent, openSellTotal: BigUInt, fee: OneInchFeeTerms, localNextNonce: UInt64?,
                     excludingSlots: Set<UInt64>) async throws -> OneInchChainState {
        excludedSlots = excludingSlots
        var slot = nextSlot
        while freshSlots, slot == nextSlot || excludingSlots.contains(slot) { slot = UInt64.random(in: 1_000...OneInchNonces.slotRange.upperBound) }
        return OneInchChainState(network: EVMTradeFixtures.network(localNextNonce: localNextNonce, gas: 60_000, l1: EVMTradeFixtures.l1Fee,
                                                                   balance: nativeBalance),
                                 allowance: 0, slot: slot, slotWord: 0, openSellTotal: openSellTotal, fee: fee)
    }

    /// A prova do cancelamento por transacao (nil: sem prova, erro).
    private var outcomes: [String: OneInchCancelOutcome] = [:]
    private(set) var outcomeReads = 0
    func setOutcome(_ transaction: String, _ outcome: OneInchCancelOutcome?) { outcomes[transaction] = outcome }

    func oneInchCancelOutcome(chain: Chain, owner: EVMAddress, orderHash: [UInt8], transaction: String,
                              base: OneInchCancelBase) async throws -> OneInchCancelOutcome {
        outcomeReads += 1
        guard let outcome = outcomes[transaction] else { throw TradeStateError.badResponse("prova") }
        return outcome
    }

    /// F3 (16/12/2026): a prova pela politica de antes (o bloco definitivo). Sem uma propria, a mesma da prova de sempre.
    private var finalOutcomes: [String: OneInchCancelOutcome] = [:]
    private(set) var finalOutcomeReads = 0
    func setFinalOutcome(_ transaction: String, _ outcome: OneInchCancelOutcome?) { finalOutcomes[transaction] = outcome }

    func oneInchCancelOutcome(chain: Chain, owner: EVMAddress, orderHash: [UInt8], transaction: String,
                              base: OneInchCancelBase, final: Bool) async throws -> OneInchCancelOutcome {
        guard final else { return try await oneInchCancelOutcome(chain: chain, owner: owner, orderHash: orderHash, transaction: transaction, base: base) }
        finalOutcomeReads += 1
        if let outcome = finalOutcomes[transaction] { return outcome }
        return try await oneInchCancelOutcome(chain: chain, owner: owner, orderHash: orderHash, transaction: transaction, base: base)
    }

    /// A base que o plano do cancelamento grava (nil: a leitura falha; `ended`: a faixa ja acabou).
    private(set) var baseReads: [[UInt64]] = []
    var base: OneInchCancelBase? = OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32))
    var baseEnded = false
    func setBase(_ base: OneInchCancelBase?, ended: Bool = false) { self.base = base; baseEnded = ended }

    func oneInchCancelBase(chain: Chain, owner: EVMAddress, slots: [UInt64]) async throws -> OneInchCancelBase {
        baseReads.append(slots)
        if baseEnded { throw OneInchSlotEnded() }
        guard let base else { throw TradeStateError.badResponse("base") }
        return base
    }

    func readOneInchCancellation(chain: Chain, owner: EVMAddress, call: [UInt8], localNextNonce: UInt64?) async throws -> EVMNetworkState {
        EVMTradeFixtures.network(localNextNonce: localNextNonce, gas: 120_000, l1: EVMTradeFixtures.l1Fee)
    }

    /// As proximas leituras da faixa que falham, uma por chamada, antes de responder (A4).
    private var slotFailuresLeft = 0
    func failSlot(times: Int) { slotFailuresLeft = times }

    func oneInchSlotWord(chain: Chain, owner: EVMAddress, slot: UInt64) async throws -> BigUInt {
        slotReads += 1
        if let slotFailure { throw slotFailure }
        if slotFailuresLeft > 0 {
            slotFailuresLeft -= 1
            throw TradeStateError.badResponse("bitInvalidatorForOrder")
        }
        return words[slot] ?? 0
    }

    /// As duas fontes discordam na faixa: a leitura de sempre diz "aberta" (zero), a estrita falha.
    private var slotDisagrees = false
    func setSlotDisagrees(_ value: Bool) { slotDisagrees = value }

    func oneInchSlotWordStrict(chain: Chain, owner: EVMAddress, slot: UInt64) async throws -> BigUInt {
        slotReads += 1
        if let slotFailure { throw slotFailure }
        if slotDisagrees { throw TradeStateError.sourcesDisagree("bitInvalidatorForOrder") }
        return words[slot] ?? 0
    }

    /// A busca do `OrderFilled`: achado (o padrao, a ordem que fechou executou), nao achado, ou sem resposta (nil).
    private var fillFound: Bool? = true
    private(set) var fillSearches: [(from: UInt64, to: UInt64)] = []
    func setFillFound(_ value: Bool?) { fillFound = value }

    func oneInchFilled(chain: Chain, orderHash: [UInt8], from: UInt64, to: UInt64) async throws -> Bool {
        fillSearches.append((from, to))
        guard let fillFound else { throw TradeStateError.badResponse("execucoes") }
        return fillFound
    }

    /// O saldo e a autorizacao que a lista ve (o "sem saldo"); sem valor, o teto e uma autorizacao que cobre tudo.
    private var funding: [String: (balance: BigUInt, allowance: BigUInt)] = [:]
    private(set) var fundingReads = 0
    func setFunding(token: EVMAddress, spender: EVMAddress, balance: BigUInt, allowance: BigUInt) {
        funding[Hex.encode(token.bytes) + Hex.encode(spender.bytes)] = (balance, allowance)
    }

    func tokenFunding(chain: Chain, token: EVMAddress, owner: EVMAddress, spender: EVMAddress) async throws -> (balance: BigUInt, allowance: BigUInt) {
        fundingReads += 1
        return funding[Hex.encode(token.bytes) + Hex.encode(spender.bytes)] ?? (ceiling, BigUInt.uint256Max)
    }
}
