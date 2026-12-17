@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// As gemeas de uma ordem nas duas no motor (decisao do dono, 29/11/2026): o registro que o envio devolve, o vigia que so le
/// a rede (desde 07/12/2026 nada e enviado nem assinado por ele), a lista com o estado das duas e a outra que ainda vale, as
/// duas executadas e o "sem saldo para executar agora" dos dois livros.
@Suite("Motor EVM: gemeas da ordem nas duas", .oneInchOn)
struct DualLimitTwinTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests

    struct Placed {
        let engine: EVMTradeEngine
        let cow: FakeCoW
        let oneInch: FakeOneInch
        let chain: FakeOneInchChain
        let state: FakeTradeChain
        let twin: DualLimitTwin
        let entry: EVMPendingOneInchOrders.Entry
    }

    /// Uma ordem nas duas planejada, assinada e enviada (as duas criadas).
    static func placed() async throws -> Placed {
        let cow = FakeCoW()
        let oneInch = FakeOneInch()
        let chain = FakeOneInchChain(ceiling: F.amount)
        let state = FakeTradeChain(tokenBalance: F.amount)
        let engine = E.engine(state: state, cow: cow, oneInch: oneInch, oneInchChain: chain, transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(E.request(.both))
        let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
        let result = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {})
        return Placed(engine: engine, cow: cow, oneInch: oneInch, chain: chain, state: state, twin: try #require(result.twin), entry: entry)
    }

    static func cowStatus(_ placed: Placed, executed: BigUInt = 0, status: CoWOrderStatus.Status = .open) throws -> CoWOrderStatus {
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)
        let order = try #require(placed.entry.cow).order
        return CoWOrderStatus(uid: try #require(placed.twin.cowUIDBytes), status: status, invalidated: false, owner: owner,
                              sellToken: order.sellToken, buyToken: order.buyToken, receiver: owner, sellAmount: order.sellAmount,
                              buyAmount: order.buyAmount, validTo: order.validTo, executedSellAmount: executed, executedBuyAmount: 0)
    }

    static func listed(_ placed: Placed) -> OneInchListedOrder {
        OneInchListedOrder(order: placed.entry.oneInch.order, orderHash: placed.entry.oneInch.orderHash, remainingMakerAmount: nil, createdAt: nil)
    }

    @Test("A 1inch executou: o vigia nunca envia nada, e a da CoW diz que a outra executou e esta ainda vale, com o cancelar")
    func nothingSentWhenOneInchFills() async throws {
        let p = try await Self.placed()
        let account = try EVMTestAccounts.testAccount(on: .base)
        // Nada executou: o vigia le e nao envia nada.
        var twins = await p.engine.watchTwins([p.twin])
        #expect(twins == [p.twin])
        // A faixa da 1inch com so o bit 0: preenchida na rede. Nada sai, nem agora nem na proxima leitura.
        await p.chain.setWord(p.twin.oneInchSlot, 1)
        twins = await p.engine.watchTwins(twins)
        twins = await p.engine.watchTwins(twins)
        #expect(twins.first?.oneInchFilled == true && twins.first?.mark == .oneInchFilledCowOpen)
        await p.cow.setOpen([try Self.cowStatus(p)])
        let read = try await p.engine.openOrders(account: account, includeOneInch: true, twins: twins)
        #expect(await p.cow.cancelled.isEmpty)
        let cowOrder = try #require(read.orders.first { $0.venue == .cow })
        #expect(cowOrder.twin == .oneInchFilledCowOpen && cowOrder.siblingID == p.twin.oneInchHash)
        #expect(cowOrder.cancellations.contains(.offchain))
        #expect(DualLimitTexts.note(cowOrder) == "A outra ordem do par executou; esta ainda vale. Se não quiser vender o dobro, cancele esta.")
        #expect(read.twins.count == 1)
    }

    @Test("A CoW executou primeiro: nada e enviado, e a da 1inch diz que a outra executou e esta ainda vale, com o cancelamento na rede")
    func nothingWhenCoWFillsFirst() async throws {
        let p = try await Self.placed()
        let account = try EVMTestAccounts.testAccount(on: .base)
        await p.state.setFilled(p.twin.cowUID, p.twin.sellAmount)
        await p.oneInch.setListed([Self.listed(p)])
        let read = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [p.twin])
        #expect(await p.cow.cancelled.isEmpty)
        let oneInchOrder = try #require(read.orders.first { $0.venue == .oneInch })
        #expect(oneInchOrder.twin == .stillValidOnOneInch && oneInchOrder.siblingID == p.twin.cowUID)
        #expect(oneInchOrder.cancellations == [.onchain])
        #expect(DualLimitTexts.note(oneInchOrder)?.hasPrefix(DualLimitTexts.otherFilledStillValid) == true)
        #expect(read.twins.first?.cowFilledAmount == p.twin.sellAmount && read.twins.first?.oneInchFilled == false)
        // Mesmo depois a 1inch executando tambem: as duas executadas, e nada enviado.
        await p.chain.setWord(p.twin.oneInchSlot, 1)
        let later = await p.engine.watchTwins(read.twins)
        #expect(await p.cow.cancelled.isEmpty)
        #expect(later.first?.mark == .bothFilled)
    }

    @Test("A 1inch desligada numa versao futura: o vigia das ordens ja assinadas continua lendo a rede, e nada envia")
    func watchesWhenSwitchOff() async throws {
        // As ordens ja estao assinadas e valem no contrato: o interruptor nao pode cegar o vigia (revisao de 05/12/2026).
        let p = try await Self.placed()
        await p.chain.setWord(p.twin.oneInchSlot, 1)
        let reads = await p.chain.slotReads
        let twins = await OneInchProtocol.$enabledForTesting.withValue(false) {
            await p.engine.watchTwins([p.twin])
        }
        #expect(await p.chain.slotReads > reads)
        #expect(twins.first?.oneInchFilled == true)
        #expect(await p.cow.cancelled.isEmpty)
    }

    @Test("Uma fechou na rede sem executar: a que sobra vira ordem simples, sem irma e sem a nota do dobro")
    func oneSideClosedIsPlain() async throws {
        let p = try await Self.placed()
        let account = try EVMTestAccounts.testAccount(on: .base)
        // A da 1inch cancelada pelo dono (bits 0 e 1), com a prova lida: a da CoW segue sozinha.
        await p.chain.setWord(p.twin.oneInchSlot, 3)
        await p.cow.setOpen([try Self.cowStatus(p)])
        var proved = p.twin
        proved.oneInchCancelTx = "0x" + String(repeating: "ee", count: 32)
        proved.oneInchCancelBase = OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32))
        await p.chain.setOutcome("0x" + String(repeating: "ee", count: 32), .cancelledFirst)
        let read = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [proved])
        #expect(read.twins.first?.mark == .onlyCoWOpen && read.twins.first?.oneInchCancelProved == true)
        let cowOrder = try #require(read.orders.first { $0.venue == .cow })
        #expect(cowOrder.siblingID == nil && cowOrder.twin == nil && DualLimitTexts.note(cowOrder) == nil)
        #expect(await p.cow.cancelled.isEmpty)

        // A da CoW cancelada na rede: a da 1inch segue sozinha.
        let q = try await Self.placed()
        await q.state.setFilled(q.twin.cowUID, .uint256Max)
        await q.oneInch.setListed([Self.listed(q)])
        // O `filledAmount` no maximo apaga o que foi preenchido: sem a prova de que a da CoW nao executou antes, a da 1inch
        // segue ligada ao par, com a nota (pentest final de 07/12/2026). Sem o cancelamento deste app guardado, nao ha prova.
        let other = try await q.engine.openOrders(account: account, includeOneInch: true, twins: [q.twin])
        #expect(other.twins.first?.mark == .cowCancelledUnproven)
        let unknown = try #require(other.orders.first { $0.venue == .oneInch })
        #expect(unknown.siblingID == q.twin.cowUID && unknown.twin == .cowCancelledUnknown && DualLimitTexts.note(unknown) == DualLimitTexts.cowCancelUnknown)
        // Com o cancelamento do dono e a base guardados: conferindo, e depois da prova a da 1inch segue sozinha.
        var mine = q.twin
        let tx = "0x" + String(repeating: "ee", count: 32)
        mine.note(cowCancel: CoWCancelReference(uid: try #require(q.twin.cowUIDBytes), transaction: tx,
                                                base: CoWCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32), filled: 0)))
        let checking = try await q.engine.openOrders(account: account, includeOneInch: true, twins: [mine])
        #expect(checking.orders.first { $0.venue == .oneInch }?.twin == .cowCancelledChecking)
        await q.state.setCoWOutcome(tx, .cancelledFirst)
        let plain = try await q.engine.openOrders(account: account, includeOneInch: true, twins: [mine])
        #expect(plain.twins.first?.mark == .onlyOneInchOpen && plain.twins.first?.cowCancelProved == true)
        let oneInchOrder = try #require(plain.orders.first { $0.venue == .oneInch })
        #expect(oneInchOrder.siblingID == nil && oneInchOrder.twin == nil && DualLimitTexts.note(oneInchOrder) == nil)
        // Um Trade antes do cancelamento: a da CoW executou, e a da 1inch diz que a outra executou e esta ainda vale.
        await q.state.setCoWOutcome(tx, .filledFirst)
        let raced = try await q.engine.openOrders(account: account, includeOneInch: true, twins: [mine])
        #expect(raced.twins.first?.mark == .stillValidOnOneInch && raced.orders.first { $0.venue == .oneInch }?.twin == .stillValidOnOneInch)
    }

    @Test("A da CoW executou em parte e a da 1inch ainda vale: a da CoW fica marcada e fora da renovacao")
    func partlyFilledCoWNotRenewable() async throws {
        let p = try await Self.placed()
        let account = try EVMTestAccounts.testAccount(on: .base)
        await p.state.setFilled(p.twin.cowUID, 40)
        await p.cow.setOpen([try Self.cowStatus(p, executed: 40)])
        await p.oneInch.setListed([Self.listed(p)])
        let read = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [p.twin])
        let cowOrder = try #require(read.orders.first { $0.venue == .cow })
        #expect(cowOrder.twin == .cowFilledTwinOpen && cowOrder.siblingID == p.twin.oneInchHash)
        // A regra de renovar das duas listas (iOS e Android) so aceita nenhuma marca ou as duas abertas.
        #expect(cowOrder.twin != nil && cowOrder.twin != .bothOpen)
        let oneInchOrder = try #require(read.orders.first { $0.venue == .oneInch })
        #expect(oneInchOrder.twin == .stillValidOnOneInch)
        // Nao formam par: a linha da CoW nao junta com a da 1inch (sem par, cada uma tem o seu cancelar).
        #expect(OpenOrderRow.rows(read.orders).allSatisfy { $0.orders.count == 1 })
    }

    @Test("Renovando as gemeas: a ordem nova so e montada com a da 1inch antiga cancelada na rede")
    func renewalNeedsOldOneInchClosed() async throws {
        let p = try await Self.placed()
        let base = try E.request(.both)
        let tx = "0x" + String(repeating: "ee", count: 32)
        let hash = try #require(Hex.decode(p.twin.oneInchHash))
        let block = OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32))
        func reference(base: OneInchCancelBase? = block, proved: Bool = false) -> OneInchCancelReference {
            OneInchCancelReference(orderHash: hash, transaction: tx, base: base, proved: proved)
        }
        func renew(_ cancel: OneInchCancelReference? = reference()) -> LimitOrderRequest {
            LimitOrderRequest(walletID: base.walletID, chain: base.chain, account: base.account, sell: base.sell, buy: base.buy,
                              amountIn: base.amountIn, minimumOut: base.minimumOut, validFor: base.validFor, venue: .both,
                              replacingOneInchSlot: p.twin.oneInchSlot, replacingOneInchCancel: cancel)
        }
        // Aberta (o cancelamento nao confirmou): nada e montado.
        await #expect(throws: (any Error).self) { _ = try await p.engine.planLimitOrder(renew()) }
        // Executada antes do cancelamento: nada e montado.
        await p.chain.setWord(p.twin.oneInchSlot, 1)
        await #expect(throws: (any Error).self) { _ = try await p.engine.planLimitOrder(renew()) }
        // Os bits 0 e 1 (a palavra 3) sem a transacao do cancelamento: pode ser "executada e cancelada depois". Nada e montado.
        await p.chain.setWord(p.twin.oneInchSlot, 3)
        await #expect(throws: (any Error).self) { _ = try await p.engine.planLimitOrder(renew(nil)) }
        // Com a transacao, mas sem a base (gravada antes desta versao): sem prova, nada e montado.
        await p.chain.setOutcome(tx, .cancelledFirst)
        await #expect(throws: (any Error).self) { _ = try await p.engine.planLimitOrder(renew(reference(base: nil))) }
        // Com a transacao e a base, mas sem prova (a rede nao respondeu): nada e montado.
        await p.chain.setOutcome(tx, nil)
        await #expect(throws: (any Error).self) { _ = try await p.engine.planLimitOrder(renew()) }
        // A corrida: a ordem executou antes do cancelamento. Nada e montado.
        await p.chain.setOutcome(tx, .filledFirst)
        await #expect(throws: (any Error).self) { _ = try await p.engine.planLimitOrder(renew()) }
        // O bloco do cancelamento ainda nao definitivo: a conferencia diz para esperar, e a montagem recusa.
        let account = try EVMTestAccounts.testAccount(on: .base)
        await p.chain.setOutcome(tx, .pendingFinality)
        #expect(try await p.engine.requireOneInchClosed(account: account, slot: p.twin.oneInchSlot, cancel: reference()) == .waitingFinality)
        await #expect(throws: (any Error).self) { _ = try await p.engine.planLimitOrder(renew()) }
        // Cancelada antes de qualquer execucao, provado: segue, e a conferencia diz que a prova foi lida agora.
        await p.chain.setOutcome(tx, .cancelledFirst)
        _ = try await p.engine.planLimitOrder(renew())
        #expect(try await p.engine.requireOneInchClosed(account: account, slot: p.twin.oneInchSlot, cancel: reference()) == .closed(provedNow: true))
        // Pentest de 16/12/2026, F3: provada pela regra nova (o recibo minerado), mas o bloco ainda nao definitivo pela
        // politica de antes: segue, mas a prova NAO e marcada como lida para sempre (`provedNow` falso), e a proxima le de novo.
        await p.chain.setFinalOutcome(tx, .pendingFinality)
        #expect(try await p.engine.requireOneInchClosed(account: account, slot: p.twin.oneInchSlot, cancel: reference()) == .closed(provedNow: false))
        // Re-auditoria N1: a Escalibur Cold espera o bloco definitivo tambem na 1inch.
        #expect(try await p.engine.requireOneInchClosed(account: account, slot: p.twin.oneInchSlot, cancel: reference(),
                                                        options: CancelProofOptions(strictFinality: true)) == .waitingFinality)
        await #expect(throws: (any Error).self) {
            _ = try await CancellationWait.untilOneInchClosed(p.engine, account: account, slot: p.twin.oneInchSlot, cancel: reference(),
                                                              strictFinality: true, attempts: 1, interval: .milliseconds(1))
        }
        // N5: quem nao grava a marca le a prova uma vez so (nenhuma leitura pela politica de antes).
        let finals = await p.chain.finalOutcomeReads
        #expect(try await p.engine.requireOneInchClosed(account: account, slot: p.twin.oneInchSlot, cancel: reference(),
                                                        options: CancelProofOptions(stampProved: false)) == .closed(provedNow: false))
        #expect(await p.chain.finalOutcomeReads == finals)
        await p.chain.setFinalOutcome(tx, nil)
        #expect(try await p.engine.requireOneInchClosed(account: account, slot: p.twin.oneInchSlot, cancel: reference(),
                                                        options: CancelProofOptions(strictFinality: true)) == .closed(provedNow: true))
        #expect(try await p.engine.requireOneInchClosed(account: account, slot: p.twin.oneInchSlot, cancel: reference()) == .closed(provedNow: true))
        // A prova gravada (M3): com a faixa fechada, nada e lido de novo, mesmo com a rede sem resposta.
        await p.chain.setOutcome(tx, nil)
        let reads = await p.chain.outcomeReads
        #expect(try await p.engine.requireOneInchClosed(account: account, slot: p.twin.oneInchSlot, cancel: reference(proved: true)) == .closed(provedNow: false))
        _ = try await p.engine.planLimitOrder(renew(reference(proved: true)))
        #expect(await p.chain.outcomeReads == reads)
        // A prova gravada nao vale com a faixa aberta.
        await p.chain.setWord(p.twin.oneInchSlot, 0)
        await #expect(throws: (any Error).self) {
            try await p.engine.requireOneInchClosed(account: account, slot: p.twin.oneInchSlot, cancel: reference(proved: true))
        }
    }

    @Test("B4: encerrada por fora (outra palavra impar) nunca libera a renovacao sem a prova do cancelamento do dono")
    func endedElsewhereNeedsProof() async throws {
        let p = try await Self.placed()
        let account = try EVMTestAccounts.testAccount(on: .base)
        let tx = "0x" + String(repeating: "ee", count: 32)
        let hash = try #require(Hex.decode(p.twin.oneInchHash))
        await p.chain.setWord(p.twin.oneInchSlot, 5)
        // Sem o cancelamento deste app: recusa, com o texto proprio.
        do {
            try await p.engine.requireOneInchClosed(account: account, slot: p.twin.oneInchSlot, cancel: nil)
            Issue.record("encerrada por fora liberou a renovacao")
        } catch {
            #expect(error.localizedDescription == EVMTradeEngine.oneInchEndedElsewhereUnproven)
        }
        let request = try E.request(.both)
        let renew = LimitOrderRequest(walletID: request.walletID, chain: request.chain, account: request.account, sell: request.sell,
                                      buy: request.buy, amountIn: request.amountIn, minimumOut: request.minimumOut, validFor: request.validFor,
                                      venue: .both, replacingOneInchSlot: p.twin.oneInchSlot, replacingOneInchCancel: nil)
        await #expect(throws: (any Error).self) { _ = try await p.engine.planLimitOrder(renew) }
        // Com o cancelamento do dono e a base, a mesma prova da palavra 3.
        let reference = OneInchCancelReference(orderHash: hash, transaction: tx, base: OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32)))
        await p.chain.setOutcome(tx, .filledFirst)
        await #expect(throws: (any Error).self) {
            try await p.engine.requireOneInchClosed(account: account, slot: p.twin.oneInchSlot, cancel: reference)
        }
        await p.chain.setOutcome(tx, .cancelledFirst)
        #expect(try await p.engine.requireOneInchClosed(account: account, slot: p.twin.oneInchSlot, cancel: reference) == .closed(provedNow: true))
        // No registro das gemeas: encerrada por fora sem prova nao vira ordem simples.
        await p.cow.setOpen([try Self.cowStatus(p)])
        let read = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [p.twin])
        #expect(read.twins.first?.mark == .oneInchClosedUnproven && read.twins.first?.oneInchEndedElsewhere == true)
        #expect(read.orders.first { $0.venue == .cow }?.twin == .oneInchClosedUnprovable)
    }

    @Test("A espera pelo bloco definitivo: espera enquanto o motor diz para esperar, avisa uma vez, e grava a prova na memoria")
    func waitsForFinality() async throws {
        let p = try await Self.placed()
        let account = try EVMTestAccounts.testAccount(on: .base)
        let tx = "0x" + String(repeating: "e1", count: 32)
        let hash = try #require(Hex.decode(p.twin.oneInchHash))
        let reference = OneInchCancelReference(orderHash: hash, transaction: tx, base: OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32)))
        await p.chain.setWord(p.twin.oneInchSlot, 3)
        await p.chain.setOutcome(tx, .pendingFinality)
        let told = Counter()
        // Nunca definitivo: erro com o texto da tela.
        await #expect(throws: (any Error).self) {
            _ = try await CancellationWait.untilOneInchClosed(p.engine, account: account, slot: p.twin.oneInchSlot, cancel: reference,
                                                              attempts: 3, interval: .milliseconds(1), waiting: { await told.bump() })
        }
        #expect(await told.value == 1)
        await p.chain.setOutcome(tx, .cancelledFirst)
        let proved = try await CancellationWait.untilOneInchClosed(p.engine, account: account, slot: p.twin.oneInchSlot, cancel: reference,
                                                                   attempts: 3, interval: .milliseconds(1))
        #expect(proved)
    }

    @Test("O registro guardado: Codable, e as duas copias juntas so crescem")
    func recordRoundTrip() async throws {
        let twin = try await Self.placed().twin
        let decoded = try JSONDecoder().decode(DualLimitTwin.self, from: try JSONEncoder().encode(twin))
        #expect(decoded == twin)
        let seen = DualLimitTwinWatch.apply(.init(cowFilledAmount: 0, oneInchSlotWord: 1, oneInchFillProved: true), to: twin, now: Date())
        #expect(twin.merging(seen).oneInchFilled && seen.merging(twin).oneInchFilled)
        #expect(twin.owner == (try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)) && twin.chain?.id == Chain.base.id)
    }

    @Test("M1: a da 1inch cancelada sem a prova: o par segue ligado, a da CoW nao se edita nem se renova, ate a prova")
    func unprovenCancelKeepsPair() async throws {
        let p = try await Self.placed()
        let account = try EVMTestAccounts.testAccount(on: .base)
        let tx = "0x" + String(repeating: "ee", count: 32)
        await p.chain.setWord(p.twin.oneInchSlot, 3)
        await p.cow.setOpen([try Self.cowStatus(p)])
        // Sem o cancelamento deste app guardado (encerrada por fora): sem prova possivel.
        let outside = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [p.twin])
        #expect(outside.twins.first?.mark == .oneInchClosedUnproven)
        let lone = try #require(outside.orders.first { $0.venue == .cow })
        #expect(lone.siblingID == p.twin.oneInchHash && lone.twin == .oneInchClosedUnprovable)
        #expect(DualLimitTexts.note(lone) == DualLimitTexts.oneInchEndedUnprovable)
        // Com o cancelamento e a base, o bloco ainda nao definitivo: "conferindo", e o par segue ligado.
        var mine = p.twin
        mine.oneInchCancelTx = tx
        mine.oneInchCancelBase = OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32))
        await p.chain.setOutcome(tx, .pendingFinality)
        let checking = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [mine])
        #expect(checking.twins.first?.mark == .oneInchClosedUnproven && checking.twins.first?.oneInchCancelProved == nil)
        let cow = try #require(checking.orders.first { $0.venue == .cow })
        #expect(cow.siblingID == p.twin.oneInchHash && cow.twin == .oneInchClosedChecking)
        #expect(DualLimitTexts.note(cow) == DualLimitTexts.oneInchCancelChecking)
        // A rede sem resposta: o mesmo.
        await p.chain.setOutcome(tx, nil)
        let failed = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [mine])
        #expect(failed.orders.first { $0.venue == .cow }?.twin == .oneInchClosedChecking)
        // A prova: a da CoW vira simples. Gravada (`oneInchCancelProved`), a leitura seguinte nao pergunta de novo.
        await p.chain.setOutcome(tx, .cancelledFirst)
        let done = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [mine])
        let provedTwin = try #require(done.twins.first)
        #expect(provedTwin.mark == .onlyCoWOpen && provedTwin.oneInchCancelProved == true)
        #expect(done.orders.first { $0.venue == .cow }?.siblingID == nil)
        let reads = await p.chain.outcomeReads
        _ = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [provedTwin])
        #expect(await p.chain.outcomeReads == reads)
        // A corrida provada (executou antes): conta como executada.
        await p.chain.setOutcome(tx, .filledFirst)
        let raced = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [mine])
        #expect(raced.twins.first?.oneInchFilled == true)
    }

    @Test("A leitura aplicada: o que executou fica executado, cancelada pelo dono nao e execucao, e quando o registro vence")
    func readingsApplied() async throws {
        let twin = try await Self.placed().twin
        let now = Date()
        let filled = DualLimitTwinWatch.apply(.init(cowFilledAmount: 0, oneInchSlotWord: 1, oneInchFillProved: true), to: twin, now: now)
        #expect(filled.oneInchFilled && filled.mark == .oneInchFilledCowOpen)
        // A CoW cancelada na rede depois: nada mais a fazer.
        #expect(DualLimitTwinWatch.apply(.init(cowFilledAmount: .uint256Max, oneInchSlotWord: 1, oneInchFillProved: true), to: twin, now: now).mark == .settled)
        // Cancelada pelo dono na 1inch (bits 0 e 1): nao e execucao.
        let closed = DualLimitTwinWatch.apply(.init(cowFilledAmount: 0, oneInchSlotWord: 3), to: twin, now: now)
        #expect(closed.oneInchClosed && !closed.oneInchFilled && closed.mark == .oneInchClosedUnproven)
        // O que executou fica executado, mesmo se uma leitura depois disser menos.
        let part = DualLimitTwinWatch.apply(.init(cowFilledAmount: 40, oneInchSlotWord: 0), to: twin, now: now)
        #expect(DualLimitTwinWatch.apply(.init(cowFilledAmount: 0, oneInchSlotWord: 0), to: part, now: now).cowFilledAmount == 40)
        #expect(part.mark == .stillValidOnOneInch)
        // Vence: 1 hora depois do prazo; as duas executadas ficam 7 dias.
        #expect(!twin.retired(now: Date(timeIntervalSince1970: TimeInterval(twin.validTo))))
        #expect(twin.retired(now: Date(timeIntervalSince1970: TimeInterval(twin.validTo) + 3_601)))
        let both = DualLimitTwinWatch.apply(.init(cowFilledAmount: 40, oneInchSlotWord: 1, oneInchFillProved: true), to: twin, now: now)
        #expect(both.mark == .bothFilled && both.bothFilledAt == now)
        #expect(!both.retired(now: now.addingTimeInterval(6 * 86_400)) && both.retired(now: now.addingTimeInterval(8 * 86_400)))
    }

    @Test("As duas executaram: a lista mostra as duas como executadas, marcadas como gemeas, sem nada a cancelar")
    func bothFilledShowsTwoExecuted() async throws {
        let p = try await Self.placed()
        let account = try EVMTestAccounts.testAccount(on: .base)
        await p.state.setFilled(p.twin.cowUID, p.twin.sellAmount)
        await p.chain.setWord(p.twin.oneInchSlot, 1)
        let read = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [p.twin])
        let executed = read.orders.filter { $0.twin == .executedTwin }
        #expect(executed.count == 2)
        #expect(Set(executed.map(\.venue)) == [.cow, .oneInch])
        #expect(executed.allSatisfy { $0.cancellations.isEmpty && $0.totalSell == p.twin.sellAmount && $0.siblingID != nil })
        #expect(executed.contains { $0.id == p.twin.cowUID && $0.siblingID == p.twin.oneInchHash })
        #expect(executed.contains { $0.id == p.twin.oneInchHash && $0.siblingID == p.twin.cowUID })
        #expect(executed.allSatisfy { DualLimitTexts.note($0)?.contains("você vendeu o dobro") == true })
        #expect(executed.allSatisfy { !$0.unfunded })
        #expect(await p.cow.cancelled.isEmpty)
    }

    @Test("Sem saldo para executar agora: nos dois livros, pela autorizacao ou pelo saldo, e volta quando o saldo volta")
    func unfunded() async throws {
        let p = try await Self.placed()
        let account = try EVMTestAccounts.testAccount(on: .base)
        let order = try #require(p.entry.cow).order
        await p.cow.setOpen([try Self.cowStatus(p)])
        await p.oneInch.setListed([Self.listed(p)])
        // Coberta nos dois livros: sem marca.
        await p.chain.setFunding(token: order.sellToken, spender: CoWProtocol.vaultRelayer, balance: F.amount, allowance: F.amount)
        await p.chain.setFunding(token: order.sellToken, spender: OneInchProtocol.router, balance: F.amount, allowance: F.amount)
        var read = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [p.twin])
        #expect(read.orders.count == 2 && read.orders.allSatisfy { !$0.unfunded && $0.twin == .bothOpen })
        // Outra ordem executou e levou quase tudo: a da 1inch (inteira) ja nao executa; a da CoW ainda sai em parte.
        await p.chain.setFunding(token: order.sellToken, spender: CoWProtocol.vaultRelayer, balance: 1, allowance: F.amount)
        await p.chain.setFunding(token: order.sellToken, spender: OneInchProtocol.router, balance: 1, allowance: F.amount)
        read = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [p.twin])
        #expect(read.orders.first { $0.venue == .oneInch }?.unfunded == true)
        #expect(read.orders.first { $0.venue == .cow }?.unfunded == false)
        // Saldo zero, ou a autorizacao da CoW consumida: a da CoW tambem nao executa agora.
        await p.chain.setFunding(token: order.sellToken, spender: CoWProtocol.vaultRelayer, balance: F.amount, allowance: 0)
        read = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [p.twin])
        #expect(read.orders.first { $0.venue == .cow }?.unfunded == true)
        let unfunded = try #require(read.orders.first { $0.unfunded })
        #expect(DualLimitTexts.unfunded == "Sem saldo para executar agora. Volta a valer se o saldo voltar, até vencer.")
        #expect(unfunded.cancellations.contains(.onchain))
        // O saldo voltou: as duas valem de novo.
        await p.chain.setFunding(token: order.sellToken, spender: CoWProtocol.vaultRelayer, balance: F.amount, allowance: F.amount)
        await p.chain.setFunding(token: order.sellToken, spender: OneInchProtocol.router, balance: F.amount, allowance: F.amount)
        read = try await p.engine.openOrders(account: account, includeOneInch: true, twins: [p.twin])
        #expect(read.orders.allSatisfy { !$0.unfunded })
    }

    @Test("A escada: a segunda ordem nas duas soma a primeira nas autorizacoes dos dois livros")
    func ladderAllowances() async throws {
        let p = try await Self.placed()
        let order = try #require(p.entry.cow).order
        // A primeira esta aberta nos dois livros (a 1inch a lista, a faixa vazia; a CoW soma as dela).
        await p.oneInch.setListed([Self.listed(p)])
        await p.cow.setOpenTotal(order.sellAmount)
        await p.state.setTokenBalance(order.sellAmount * 3)
        let second = try await p.engine.planLimitOrder(E.request(.both))
        let entry = try #require(await p.engine.services.pendingOneInch.entry(second.id))
        let cowApprove = try #require(entry.cow?.signingPlan.transactions.first as? EVMTransaction)
        let oneApprove = try #require(entry.oneInch.signingPlan.transactions.first as? EVMTransaction)
        #expect(cowApprove.data == ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: order.sellAmount * 2))
        #expect(oneApprove.data == ERC20.approve(spender: OneInchProtocol.router, amount: order.sellAmount * 2))
        #expect(second.review.acknowledgement != nil)
    }
}

/// Conta chamadas entre tarefas.
actor Counter {
    private(set) var value = 0
    func bump() { value += 1 }
}
