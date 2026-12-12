@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// O registro local de cada ordem da 1inch e o que depende dele (revisao de seguranca de 07/12/2026): a lista e o
/// cancelamento na rede sem a API da 1inch, a gemea sem registro cancelada pelos traits refeitos, a faixa lida antes de
/// cancelar, a corrida do cancelamento com a execucao, a taxa da autorizacao na revisao e o sorteio da faixa nova.
@Suite("Motor EVM: registro local das ordens da 1inch", .oneInchOn)
struct OneInchRecordTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests

    struct Placed {
        let engine: EVMTradeEngine
        let cow: FakeCoW
        let oneInch: FakeOneInch
        let chain: FakeOneInchChain
        let state: FakeTradeChain
        let plan: SigningPlan
        let signing: OneInchSigning
        let order: OneInchOrder
        let twin: DualLimitTwin?
    }

    /// Uma ordem planejada e assinada; o registro lido antes do envio (como o app faz), e depois enviada.
    static func placed(_ venue: LimitOrderVenue) async throws -> Placed {
        let cow = FakeCoW()
        let oneInch = FakeOneInch()
        let chain = FakeOneInchChain(ceiling: F.amount)
        let state = FakeTradeChain(tokenBalance: F.amount)
        let engine = E.engine(state: state, cow: cow, oneInch: oneInch, oneInchChain: chain, transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(E.request(venue))
        let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
        let signed = try EVMTestAccounts.sign(plan)
        let signing = try #require(await engine.oneInchSigning(plan: plan, signed: signed))
        let result = try await engine.submit(signed, plan: plan, beforeOneInch: {})
        return Placed(engine: engine, cow: cow, oneInch: oneInch, chain: chain, state: state, plan: plan, signing: signing,
                      order: entry.oneInch.order, twin: result.twin)
    }

    static var account: DerivedAccount { get throws { try EVMTestAccounts.testAccount(on: .base) } }

    @Test("O registro tem a ordem inteira, refaz o mesmo hash e vai e volta pelo Codable; adulterado, nao vale")
    func recordRoundTrip() async throws {
        let p = try await Self.placed(.both)
        let record = p.signing.record
        #expect(record.order == p.order && record.slot == OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: p.order.makerTraits)))
        #expect(record.cowUID == p.twin?.cowUID.lowercased() && record.walletID == p.plan.walletID)
        #expect(p.signing.twin == p.twin)
        let decoded = try JSONDecoder().decode(OneInchOrderRecord.self, from: try JSONEncoder().encode(record))
        #expect(decoded == record && decoded.order == p.order)
        // Um campo trocado nos metadados: o hash refeito nao confere, e o registro nao vira linha nem cancelamento.
        var json = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(record)) as! [String: Any]
        json["takingAmount"] = "1"
        let forged = try JSONDecoder().decode(OneInchOrderRecord.self, from: try JSONSerialization.data(withJSONObject: json))
        #expect(forged.order == nil)
        #expect(EVMTradeEngine.usableRecords([forged], owner: p.order.maker, chain: .base, chainTime: Date()).isEmpty)
    }

    @Test("A 1inch fora do ar: a linha sai do registro e da faixa na rede, e a lista diz que pode faltar ordem")
    func listsFromRecordWithoutAPI() async throws {
        let p = try await Self.placed(.oneInch)
        await p.oneInch.failList(HTTPClient.Failure.status(429))
        let read = try await p.engine.openOrders(account: Self.account, includeOneInch: true, twins: [], oneInchRecords: [p.signing.record])
        let row = try #require(read.orders.first { $0.venue == .oneInch })
        #expect(row.id == p.signing.record.orderHash && row.oneInchOrder == p.order && row.cancellations == [.onchain])
        #expect(read.oneInchListFailed && read.oneInchClosed.isEmpty)
        #expect(DualLimitTexts.oneInchListFailed == "A 1inch não respondeu: ordens da 1inch assinadas fora deste aparelho podem faltar nesta lista.")
        // Sem a marca da 1inch nesta rede, o registro aparece igual, e a 1inch nao e chamada.
        let calls = await p.oneInch.listCalls
        let unmarked = try await p.engine.openOrders(account: Self.account, includeOneInch: false, twins: [], oneInchRecords: [p.signing.record])
        #expect(unmarked.orders.contains { $0.id == p.signing.record.orderHash } && !unmarked.oneInchListFailed)
        #expect(await p.oneInch.listCalls == calls)
        // A 1inch lista a mesma ordem: uma linha so, pelo hash.
        await p.oneInch.failList(nil)
        await p.oneInch.setListed([OneInchListedOrder(order: p.order, orderHash: try p.order.orderHash(), remainingMakerAmount: nil, createdAt: nil)])
        await p.engine.services.oneInchOrders.invalidate(owner: p.order.maker, chain: .base)
        let both = try await p.engine.openOrders(account: Self.account, includeOneInch: true, twins: [], oneInchRecords: [p.signing.record])
        #expect(both.orders.filter { $0.venue == .oneInch }.count == 1 && !both.oneInchListFailed)
    }

    @Test("A faixa fechada na rede (ou o prazo passado): o registro sai e a linha some")
    func closedRecordLeaves() async throws {
        let p = try await Self.placed(.oneInch)
        await p.chain.setWord(p.signing.record.slot, 3)
        let read = try await p.engine.openOrders(account: Self.account, includeOneInch: false, twins: [], oneInchRecords: [p.signing.record])
        #expect(read.oneInchClosed == [p.signing.record.orderHash] && !read.orders.contains { $0.venue == .oneInch })
        #expect(OneInchOrderRecords.afterRead([p.signing.record], closed: read.oneInchClosed, wallets: [p.plan.walletID]).isEmpty)
        // A faixa que as duas fontes nao confirmam (o leitor devolve zero): a linha fica, e o registro tambem.
        await p.chain.setWord(p.signing.record.slot, 0)
        let open = try await p.engine.openOrders(account: Self.account, includeOneInch: false, twins: [], oneInchRecords: [p.signing.record])
        #expect(open.oneInchClosed.isEmpty)
        // Vencido pela hora da rede: sai sem ler a rede.
        let expired = await p.engine.readOneInchOrders(owner: p.order.maker, records: [p.signing.record], askAPI: false,
                                                       chainTime: Date(timeIntervalSince1970: TimeInterval(p.signing.record.validTo) + 3_601))
        #expect(expired.closed == [p.signing.record.orderHash] && expired.entries.isEmpty)
        // Sem a hora da rede, ou dentro da hora de folga, nada sai pelo prazo (o relogio do aparelho nao conta).
        let validTo = TimeInterval(p.signing.record.validTo)
        #expect(!p.signing.record.retired(chainTime: nil) && !p.signing.record.retired(chainTime: Date(timeIntervalSince1970: validTo + 3_600)))
        let unknown = await p.engine.readOneInchOrders(owner: p.order.maker, records: [p.signing.record], askAPI: false, chainTime: nil)
        #expect(unknown.closed.isEmpty && !unknown.entries.isEmpty)
        // Pela lista aberta: a hora vem do ultimo bloco das fontes (aqui, a do relogio falso da rede), nao do aparelho.
        await p.state.setBlockTime(UInt64(validTo) + 7_200)
        let late = try await p.engine.openOrders(account: Self.account, includeOneInch: false, twins: [], oneInchRecords: [p.signing.record])
        #expect(late.oneInchClosed == [p.signing.record.orderHash])
    }

    @Test("M2/C1: o cancelamento da 1inch devolve a transacao e a base; o registro com ele, sem prova, fica ate a prova ou o prazo")
    func cancelKeepsProofRecord() async throws {
        let p = try await Self.placed(.oneInch)
        let read = try await p.engine.openOrders(account: Self.account, includeOneInch: false, twins: [], oneInchRecords: [p.signing.record])
        let row = try #require(read.orders.first { $0.venue == .oneInch })
        let plan = try await p.engine.planCancel(row, walletID: p.plan.walletID, account: Self.account, via: .onchain, nonceQueue: nil)
        // A base foi lida com a faixa da ordem.
        #expect(await p.chain.baseReads == [[p.signing.record.slot]])
        let sent = try await p.engine.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {})
        let reference = try #require(sent.oneInchCancels.first)
        #expect(reference.hashText == p.signing.record.orderHash && reference.transaction == sent.ids.last && reference.base != nil)
        // Guardado na memoria do motor (a gravacao pode ser recusada).
        #expect(p.engine.services.cancelMemory.reference(hash: p.signing.record.orderHash) == reference)
        // O registro com o cancelamento e sem prova: a faixa fechada nao o tira.
        let noted = try #require(OneInchOrderRecords.noting(cancel: reference.transaction, base: reference.base, hash: reference.hashText,
                                                            in: [p.signing.record])?.first)
        #expect(OneInchCancelReference(record: noted) == reference)
        await p.chain.setWord(p.signing.record.slot, 3)
        let closed = try await p.engine.openOrders(account: Self.account, includeOneInch: false, twins: [], oneInchRecords: [noted])
        #expect(closed.oneInchClosed.isEmpty && !closed.orders.contains { $0.venue == .oneInch })
        // Provado: sai.
        var proved = noted
        proved.cancelProved = true
        let after = try await p.engine.openOrders(account: Self.account, includeOneInch: false, twins: [], oneInchRecords: [proved])
        #expect(after.oneInchClosed == [noted.orderHash])
        // A renovacao da ordem so da 1inch passa pela mesma conferencia: sem prova, nada e montado; com ela, segue.
        let base = try E.request(.oneInch)
        func renew(_ cancel: OneInchCancelReference?) -> LimitOrderRequest {
            LimitOrderRequest(walletID: base.walletID, chain: base.chain, account: base.account, sell: base.sell, buy: base.buy,
                              amountIn: base.amountIn, minimumOut: base.minimumOut, validFor: base.validFor, replacing: row.id, venue: .oneInch,
                              replacingOneInchSlot: noted.slot, replacingOneInchCancel: cancel)
        }
        await #expect(throws: (any Error).self) { _ = try await p.engine.planLimitOrder(renew(nil)) }
        await p.chain.setOutcome(reference.transaction, .filledFirst)
        await #expect(throws: (any Error).self) { _ = try await p.engine.planLimitOrder(renew(reference)) }
        await p.chain.setOutcome(reference.transaction, .cancelledFirst)
        _ = try await p.engine.planLimitOrder(renew(reference))
    }

    @Test("B3: o cancelamento da 1inch na Ethereum vai pela rota privada; nas outras, pela publica")
    func cancellationRoute() {
        #expect(EVMTradeEngine.cancellationRoute(.ethereum) == .mevProtected)
        #expect(EVMTradeEngine.cancellationRoute(.base) == .publicMempool)
        #expect(EVMTradeEngine.cancellationRoute(.arbitrum) == .publicMempool)
    }

    @Test("A base do cancelamento: a faixa ja encerrada nas duas fontes recusa o cancelamento; sem base, ele sai do mesmo jeito")
    func cancelNeedsBase() async throws {
        let p = try await Self.placed(.oneInch)
        let read = try await p.engine.openOrders(account: Self.account, includeOneInch: false, twins: [], oneInchRecords: [p.signing.record])
        let row = try #require(read.orders.first { $0.venue == .oneInch })
        await p.chain.setBase(nil, ended: true)
        do {
            _ = try await p.engine.planCancel(row, walletID: p.plan.walletID, account: Self.account, via: .onchain, nonceQueue: nil)
            Issue.record("montou com a faixa encerrada")
        } catch {
            #expect((error as? LocalizedError)?.errorDescription == EVMTradeEngine.oneInchAlreadyEnded)
        }
        // Pentest final de 07/12/2026: a base que nao da para ler nao segura o cancelamento de uma ordem que ja existe. Ele sai
        // sem a base, com a nota na revisao (`PentestFinalLimitTests.oneInchCancelWithoutBase`).
        await p.chain.setBase(nil)
        let plan = try await p.engine.planCancel(row, walletID: p.plan.walletID, account: Self.account, via: .onchain, nonceQueue: nil)
        #expect(plan.review.kind == .cancelOrder && plan.review.lines.contains { $0.value == DualLimitPlanner.cancelUnprovenNote })
    }

    @Test("Cancelar sem a API: do registro local; a gemea sem registro, pelos traits refeitos, a mesma transacao")
    func cancelsWithoutAPI() async throws {
        let p = try await Self.placed(.both)
        let twin = try #require(p.twin)
        await p.oneInch.failList(HTTPClient.Failure.status(503))
        await p.oneInch.failLookup(HTTPClient.Failure.status(503))
        // Do registro local.
        let read = try await p.engine.openOrders(account: Self.account, includeOneInch: true, twins: [twin], oneInchRecords: [p.signing.record])
        let fromRecord = try #require(read.orders.first { $0.venue == .oneInch })
        #expect(fromRecord.oneInchOrder == p.order && fromRecord.twin == .bothOpen)
        let lookups = await p.oneInch.lookups
        let plan = try await p.engine.planCancel(fromRecord, walletID: p.plan.walletID, account: Self.account, via: .onchain, nonceQueue: nil)
        #expect(await p.oneInch.lookups == lookups)
        let expected = try OneInchNonces.cancelCall(orders: [(traits: p.order.makerTraits, hash: try p.order.orderHash())])
        #expect((plan.transactions.first as? EVMTransaction)?.data == expected)

        // Sem o registro (uma gemea de antes desta versao) e sem a 1inch: a linha sai do registro das gemeas.
        let bare = try await p.engine.openOrders(account: Self.account, includeOneInch: true, twins: [twin], oneInchRecords: [])
        let fromTwin = try #require(bare.orders.first { $0.venue == .oneInch })
        #expect(fromTwin.oneInchOrder == nil && fromTwin.oneInchTwinTraits == p.order.makerTraits && fromTwin.siblingID == twin.cowUID)
        let twinPlan = try await p.engine.planCancel(fromTwin, walletID: p.plan.walletID, account: Self.account, via: .onchain, nonceQueue: nil)
        #expect((twinPlan.transactions.first as? EVMTransaction)?.data == expected)
    }

    @Test("Traits que nao sao da forma da Escalibur nunca entram no cancelamento pela gemea")
    func twinTraitsChecked() throws {
        let account = try EVMEngineSupport.account(EVMTestAccounts.testAccount(on: .base), chain: .base)
        let state = F.network(gas: 120_000, l1: F.l1Fee)
        let good = try OneInchProtocol.makerTraits(expiration: 2_000_000_000, nonce: OneInchNonces.nonce(slot: 9))
        let hash = [UInt8](repeating: 0xab, count: 32)
        _ = try DualLimitPlanner.planOneInchCancellation(walletID: UUID(), account: account, chain: .base, orders: [],
                                                         twinOrders: [(good, hash)], state: state)
        // Um bit a mais (varios preenchimentos): recusado.
        let odd = good + BigUInt(1).shiftedLeft(by: 254)
        #expect(throws: (any Error).self) {
            _ = try DualLimitPlanner.planOneInchCancellation(walletID: UUID(), account: account, chain: .base, orders: [],
                                                             twinOrders: [(odd, hash)], state: state)
        }
    }

    @Test("Antes de cancelar, a faixa na rede: com o bit 0 (executada ou encerrada), nada e montado")
    func refusesCancelWhenFilled() async throws {
        let p = try await Self.placed(.oneInch)
        let read = try await p.engine.openOrders(account: Self.account, includeOneInch: false, twins: [], oneInchRecords: [p.signing.record])
        let row = try #require(read.orders.first { $0.venue == .oneInch })
        // A execucao entra entre a leitura da lista e o cancelar.
        await p.chain.setWord(p.signing.record.slot, 1)
        await #expect(throws: (any Error).self) {
            _ = try await p.engine.planCancel(row, walletID: p.plan.walletID, account: Self.account, via: .onchain, nonceQueue: nil)
        }
        do {
            _ = try await p.engine.planCancel(row, walletID: p.plan.walletID, account: Self.account, via: .onchain, nonceQueue: nil)
        } catch {
            #expect((error as? LocalizedError)?.errorDescription == EVMTradeEngine.oneInchAlreadyEnded)
        }
    }

    @Test("A corrida: a palavra 3 com a execucao antes do cancelamento conta como executada; nada e enviado a CoW")
    func raceFilledBeforeCancel() async throws {
        let p = try await Self.placed(.both)
        var twin = try #require(p.twin)
        let tx = "0x" + String(repeating: "aa", count: 32)
        twin.oneInchCancelTx = tx
        twin.oneInchCancelBase = OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32))
        await p.chain.setWord(twin.oneInchSlot, 3)
        // Sem prova ainda (a rede nao respondeu): so fechada, sem contar como executada, e nada enviado.
        var watched = await p.engine.watchTwins([twin])
        #expect(watched.first?.oneInchClosed == true && watched.first?.oneInchFilled == false)
        #expect(await p.cow.cancelled.isEmpty)
        // A prova diz que a ordem executou antes: conta como executada (a lista diz que a da CoW ainda vale). Nada sai.
        await p.chain.setOutcome(tx, .filledFirst)
        watched = await p.engine.watchTwins(watched)
        #expect(watched.first?.oneInchFilled == true && watched.first?.mark == .oneInchFilledCowOpen)
        #expect(await p.cow.cancelled.isEmpty)

        // A prova diz que o cancelamento chegou antes: fica provado, sem execucao.
        let q = try await Self.placed(.both)
        var other = try #require(q.twin)
        other.oneInchCancelTx = tx
        other.oneInchCancelBase = OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32))
        await q.chain.setWord(other.oneInchSlot, 3)
        await q.chain.setOutcome(tx, .cancelledFirst)
        let proved = await q.engine.watchTwins([other])
        #expect(proved.first?.oneInchCancelProved == true && proved.first?.oneInchFilled == false)
        #expect(await q.cow.cancelled.isEmpty)
        // Provado uma vez, nao le de novo.
        let reads = await q.chain.outcomeReads
        _ = await q.engine.watchTwins(proved)
        #expect(await q.chain.outcomeReads == reads)
    }

    @Test("A revisao mostra a taxa da autorizacao da 1inch; nas duas, uma taxa so, a soma de todas as transacoes do plano")
    func networkFeeInReview() async throws {
        let p = try await Self.placed(.oneInch)
        let soloMax = try #require(p.plan.review.lines.first { $0.label == "Taxa da rede (máxima)" })
        #expect(p.plan.review.lines.contains { $0.label == "Taxa da rede (estimada)" })
        let soloTxs = p.plan.transactions.compactMap { $0 as? EVMTransaction }
        #expect(!soloTxs.isEmpty)
        let soloSum = soloTxs.reduce(BigUInt()) { $0 + $1.maxExecutionCost + F.l1Fee }
        #expect(soloMax.value == TradeText.amount(soloSum, TradeAsset.native(.base)))

        let cow = FakeCoW()
        let engine = E.engine(state: FakeTradeChain(tokenBalance: F.amount), cow: cow, oneInch: FakeOneInch(),
                              oneInchChain: FakeOneInchChain(ceiling: F.amount), transport: try H.baseTransport())
        let dual = try await engine.planLimitOrder(E.request(.both))
        let entry = try #require(await engine.services.pendingOneInch.entry(dual.id))
        let quotes = try #require(entry.cow).feeQuotes + entry.oneInch.feeQuotes
        let txs = dual.transactions.compactMap { $0 as? EVMTransaction }
        // Uma taxa por transacao, cada uma a de quem a montou.
        #expect(quotes.count == txs.count && txs.count >= 2)
        let cowTxs = try #require(entry.cow).signingPlan.transactions.compactMap { $0 as? EVMTransaction }
        let oneTxs = entry.oneInch.signingPlan.transactions.compactMap { $0 as? EVMTransaction }
        for (quote, tx) in zip(quotes, cowTxs + oneTxs) {
            #expect(quote.maxCost == tx.maxExecutionCost + quote.l1DataFee)
        }
        let maxLines = dual.review.lines.filter { $0.label.hasSuffix("Taxa da rede (máxima)") }
        #expect(maxLines.count == 1 && maxLines.first?.label == "Taxa da rede (máxima)")
        let total = quotes.reduce(BigUInt()) { $0 + $1.maxCost }
        #expect(maxLines.first?.value == TradeText.amount(total, TradeAsset.native(.base)))
        #expect(dual.review.lines.filter { $0.label.hasSuffix("Taxa da rede (estimada)") }.count == 1)
    }

    @Test("A faixa nova nunca e a de uma ordem que o app conhece: os registros e a lista vao ao sorteio")
    func freshSlotExcludesKnown() async throws {
        let p = try await Self.placed(.oneInch)
        let base = try E.request(.oneInch)
        let request = LimitOrderRequest(walletID: base.walletID, chain: base.chain, account: base.account, sell: base.sell, buy: base.buy,
                                        amountIn: base.amountIn, minimumOut: base.minimumOut, validFor: base.validFor, venue: .oneInch,
                                        oneInchRecords: [p.signing.record])
        await p.chain.setNextSlot(11)
        // A primeira (so no registro: a 1inch nao a lista) conta na soma das abertas: sem saldo para as duas, nada e montado.
        await #expect(throws: (any Error).self) { _ = try await p.engine.planLimitOrder(request) }
        #expect(await p.chain.excludedSlots.contains(p.signing.record.slot))
        await p.state.setTokenBalance(F.amount * 3)
        let second = try await p.engine.planLimitOrder(request)
        #expect(await p.chain.excludedSlots.contains(p.signing.record.slot))
        // A autorizacao exata cobre as duas.
        let approve = try #require(second.transactions.first as? EVMTransaction)
        #expect(approve.data == ERC20.approve(spender: OneInchProtocol.router, amount: F.amount * 2))
    }

    @Test("O envio parou antes da 1inch: o motor diz que a ordem nao saiu; depois de sair, sempre saiu")
    func leftDevice() async throws {
        let cow = FakeCoW()
        let oneInch = FakeOneInch()
        let engine = E.engine(state: FakeTradeChain(tokenBalance: F.amount), cow: cow, oneInch: oneInch,
                              oneInchChain: FakeOneInchChain(ceiling: F.amount), transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(E.request(.both))
        #expect(await engine.oneInchLeftDevice(plan: plan) == false)
        await cow.rejectSubmit("InsufficientAllowance")
        _ = try? await engine.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {})
        #expect(await engine.oneInchLeftDevice(plan: plan) == false)
        await cow.rejectSubmit(nil)
        _ = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {})
        #expect(await engine.oneInchLeftDevice(plan: plan) == true)
    }
}

/// O vigia das gemeas sem o motor (decisao do dono, 07/12/2026): so le e avisa, nunca envia nada.
@Suite("Vigia das gemeas: so avisa")
struct DualLimitTwinReportTests {
    static func twin() -> DualLimitTwin {
        // O dono no UID (bytes 32 a 52) e uma faixa valida.
        let uid = "0x" + String(repeating: "11", count: 32) + String(repeating: "22", count: 20) + "77359400"
        return DualLimitTwin(walletID: UUID(), chainID: Chain.base.id, cowUID: uid, oneInchHash: "0x" + String(repeating: "cd", count: 32),
                             oneInchSlot: 5, validTo: 2_000_000_000, sellAssetID: "base:usdc", buyAssetID: "base:weth", sellAmount: 100,
                             minimumBuy: 1)
    }

    @Test("A 1inch executou com a da CoW aberta: vira aviso; a CoW executou com a da 1inch aberta: o aviso de executada diz que a 1inch ainda vale")
    func noticesOnEitherSide() async throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let twin = Self.twin()
        let uid = twin.cowUID.lowercased()
        // Nada executou: sem aviso, e a da 1inch aberta.
        let open = await DualLimitTwinWatch.report([twin], now: now, filled: { _, _ in 0 }, slotWord: { _, _, _ in 0 }, cowOpen: { _, _ in true })
        #expect(open.events.isEmpty && open.oneInchOpen == [uid])
        // A da 1inch executou e a CoW lista a dela aberta: o aviso de que a outra ainda vale.
        let oneInch = await DualLimitTwinWatch.report([twin], now: now, filled: { _, _ in 0 }, slotWord: { _, _, _ in 1 }, cowOpen: { _, _ in true }, oneInchFill: { _, _, _ in true })
        #expect(oneInch.events == [.oneInchFilled(cowUID: uid)] && oneInch.oneInchOpen.isEmpty)
        #expect(oneInch.twins[0].oneInchFilled && oneInch.twins[0].mark == .oneInchFilledCowOpen)
        // A da CoW ja nao esta aberta (executada, cancelada fora da rede, vencida): nada a avisar. Sem resposta: tenta depois.
        let cowGone = await DualLimitTwinWatch.report([twin], now: now, filled: { _, _ in 0 }, slotWord: { _, _, _ in 1 }, cowOpen: { _, _ in false }, oneInchFill: { _, _, _ in true })
        #expect(cowGone.events.isEmpty)
        let noAnswer = await DualLimitTwinWatch.report([twin], now: now, filled: { _, _ in 0 }, slotWord: { _, _, _ in 1 }, cowOpen: { _, _ in nil }, oneInchFill: { _, _, _ in true })
        #expect(noAnswer.events.isEmpty)
        // A da CoW cancelada na rede: nada a avisar.
        let cowCancelled = await DualLimitTwinWatch.report([twin], now: now, filled: { _, _ in .uint256Max }, slotWord: { _, _, _ in 1 },
                                                           cowOpen: { _, _ in true })
        #expect(cowCancelled.events.isEmpty)
        // A da CoW executou e a da 1inch segue aberta: o lado da CoW e o aviso de executada, com o texto da gemea (`oneInchOpen`).
        let cow = await DualLimitTwinWatch.report([twin], now: now, filled: { _, _ in 100 }, slotWord: { _, _, _ in 0 }, cowOpen: { _, _ in false })
        #expect(cow.events.isEmpty && cow.oneInchOpen == [uid] && cow.twins[0].mark == .stillValidOnOneInch)
        // C4: o aviso de executada da CoW vale para a da 1inch aberta, executada ou fechada sem prova, e sem resposta da rede;
        // so a provadamente cancelada antes fica fora.
        #expect(cow.oneInchMayLive == [uid] && oneInch.oneInchMayLive == [uid])
        let unproven = await DualLimitTwinWatch.report([twin], now: now, filled: { _, _ in 100 }, slotWord: { _, _, _ in 3 }, cowOpen: { _, _ in false })
        #expect(unproven.oneInchMayLive == [uid] && unproven.oneInchOpen.isEmpty)
        let silent = await DualLimitTwinWatch.report([twin], now: now, filled: { _, _ in throw TradeStateError.badResponse("x") },
                                                     slotWord: { _, _, _ in 0 })
        #expect(silent.oneInchMayLive == [uid])
        var mine = twin
        mine.oneInchCancelTx = "0x" + String(repeating: "ee", count: 32)
        mine.oneInchCancelBase = OneInchCancelBase(number: 10, hash: "0x" + String(repeating: "ab", count: 32))
        let proved = await DualLimitTwinWatch.report([mine], now: now, filled: { _, _ in 100 }, slotWord: { _, _, _ in 3 },
                                                     cancelOutcome: { _, _, _ in .cancelledFirst })
        #expect(proved.oneInchMayLive.isEmpty && proved.twins[0].oneInchCancelProved == true)
    }

    @Test("O vigia do segundo plano, pela copia minima: le a rede e avisa uma vez; a copia sai depois do aviso")
    func backgroundEntryNotifiesOnce() async throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        var entry = DualLimitTwinWatchEntry(Self.twin())
        // A copia do segundo plano nao guarda o hash da ordem da 1inch e nao tem como procurar o `OrderFilled`: a palavra 1
        // vira o aviso de "encerrada na rede", que nao afirma que executou (pentest final de 07/12/2026).
        let report = await DualLimitTwinWatch.report([entry.twin], now: now, filled: { _, _ in 0 }, slotWord: { _, _, _ in 1 },
                                                     cowOpen: { _, _ in true })
        #expect(report.events == [.oneInchEnded(cowUID: entry.id.lowercased())])
        #expect(!entry.retired(after: report.twins.first, now: now, chainTime: nil))
        // Com o `OrderFilled` achado (a lista aberta, que tem o hash), o aviso e o de executada.
        let proved = await DualLimitTwinWatch.report([entry.twin], now: now, filled: { _, _ in 0 }, slotWord: { _, _, _ in 1 },
                                                     cowOpen: { _, _ in true }, oneInchFill: { _, _, _ in true })
        #expect(proved.events == [.oneInchFilled(cowUID: entry.id.lowercased())])
        entry.fillNotified = true
        #expect(entry.retired(after: report.twins.first, now: now, chainTime: nil))
    }
}
