@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// Editar mudando so o "Refazer quando vencer" em todo livro que a renovacao refaz (10/12/2026): so na 1inch e as gemeas nas
/// duas, alem da so da CoW. A ordem e planejada, assinada e enviada pelo motor, os registros sao os que o app grava no envio
/// (`oneInchSigning`, `TradeSubmission.twin`) e a lista e a do motor (`openOrders`): ligar tem de dar exatamente o registro
/// que o envio grava quando a mesma ordem nasce com o interruptor ligado, e qualquer duvida volta para a edicao de sempre.
@Suite("Editar so o refazer: so na 1inch e nas duas", .oneInchOn)
struct LimitRenewOnlyEditVenuesTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests

    static let week: TimeInterval = 7 * 86_400

    struct Placed {
        let engine: EVMTradeEngine
        let cow: FakeCoW
        let chain: FakeOneInchChain
        let state: FakeTradeChain
        let request: LimitOrderRequest
        /// O registro de "Refazer quando vencer" que o envio grava com o interruptor ligado (`LimitRenewal(plan:ids:request:)`).
        let created: LimitRenewal
        /// O que o app guarda antes de a ordem da 1inch sair.
        let record: OneInchOrderRecord
        let twins: [DualLimitTwin]
        /// A lista do motor: a da CoW e a da 1inch nas duas; a da 1inch, so nela.
        let lead: OpenOrder
        let sibling: OpenOrder?
    }

    static func cowStatus(_ cow: CoWLimitOrderPlan, executed: BigUInt = 0) throws -> CoWOrderStatus {
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)
        let order = cow.order
        return CoWOrderStatus(uid: cow.uid, status: .open, invalidated: false, owner: owner, sellToken: order.sellToken,
                              buyToken: order.buyToken, receiver: owner, sellAmount: order.sellAmount, buyAmount: order.buyAmount,
                              validTo: order.validTo, executedSellAmount: executed, executedBuyAmount: 0)
    }

    /// Uma ordem so na 1inch ou nas duas, planejada, assinada e enviada; a lista lida pelo motor com os registros do app.
    static func placed(_ venue: LimitOrderVenue) async throws -> Placed {
        let cow = FakeCoW()
        let chain = FakeOneInchChain(ceiling: F.amount)
        let state = FakeTradeChain(tokenBalance: F.amount)
        let engine = E.engine(state: state, cow: cow, oneInch: FakeOneInch(), oneInchChain: chain, transport: try H.baseTransport())
        let request = try E.request(venue)
        let plan = try await engine.planLimitOrder(request)
        let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
        let signed = try EVMTestAccounts.sign(plan)
        let signing = try #require(await engine.oneInchSigning(plan: plan, signed: signed))
        let result = try await engine.submit(signed, plan: plan, beforeOneInch: {})
        let created = try #require(LimitRenewal(plan: plan, ids: result.ids, request: request))
        if let planned = entry.cow { await cow.setOpen([try cowStatus(planned)]) }
        let twins = [result.twin, signing.twin].compactMap { $0 }
        #expect(twins.count == (venue == .both ? 2 : 0) && (twins.count == 0 || twins[0] == twins[1]))
        let read = try await engine.openOrders(account: try EVMTestAccounts.testAccount(on: .base), includeOneInch: false,
                                               twins: Array(twins.prefix(1)), oneInchRecords: [signing.record])
        let rows = OpenOrderRow.rows(read.orders)
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        let sibling: OpenOrder?
        switch row {
        case .pair(_, let oneInch): sibling = oneInch
        case .single: sibling = nil
        }
        return Placed(engine: engine, cow: cow, chain: chain, state: state, request: request, created: created, record: signing.record,
                      twins: read.twins, lead: row.lead, sibling: sibling)
    }

    /// O pedido da tela de editar: a ordem como o app a preencheu, salvo o que o teste muda.
    static func edit(_ p: Placed, amount: BigUInt? = nil, minimum: BigUInt? = nil, validFor: TimeInterval? = week,
                     venue: LimitOrderVenue? = nil, walletID: UUID? = nil, account: DerivedAccount? = nil,
                     cold: Bool = false) throws -> LimitOrderRequest {
        LimitOrderRequest(walletID: walletID ?? p.request.walletID, chain: .base, account: try account ?? EVMTestAccounts.testAccount(on: .base),
                          sell: p.request.sell, buy: p.request.buy, amountIn: amount ?? p.lead.remainingSell,
                          minimumOut: minimum ?? p.lead.minimumBuy, validFor: validFor, signsOnColdDevice: cold,
                          venue: venue ?? LimitRenewOnlyEdit.venue(of: p.lead, sibling: p.sibling))
    }

    static func change(_ p: Placed, _ request: LimitOrderRequest, lead: OpenOrder? = nil, sibling: OpenOrder?? = nil,
                       twins: [DualLimitTwin]? = nil, records: [OneInchOrderRecord]? = nil, shown: TimeInterval? = week,
                       was: Bool = false, renew: Bool = true) -> LimitRenewOnlyEdit.Change? {
        LimitRenewOnlyEdit.change(order: lead ?? p.lead, request: request, shownValidFor: shown, wasRenewing: was, renew: renew,
                                  sibling: sibling ?? p.sibling, twins: twins ?? p.twins, oneInchRecords: records ?? [p.record])
    }

    // MARK: Nas duas

    @Test("Nas duas: ligar grava exatamente o registro do envio com o interruptor ligado; desligar tira so o do par")
    func bothTurnOnAndOff() async throws {
        let p = try await Self.placed(.both)
        let sibling = try #require(p.sibling)
        #expect(p.lead.venue == .cow && sibling.venue == .oneInch && p.created.book == .both)
        #expect(LimitRenewOnlyEdit.venue(of: p.lead, sibling: p.sibling) == .both)
        #expect(LimitRenewOnlyEdit.onlyRenew(p.lead, sibling: p.sibling))
        let on = Self.change(p, try Self.edit(p))
        #expect(on == .turnOn(p.created))
        guard case .turnOn(let record)? = on else { Issue.record("devia ligar"); return }
        // Campo por campo, o do envio: o UID da CoW, o livro, o hash e a faixa da gemea, o validTo da CoW, os valores e o prazo.
        #expect(record.orderID == p.twins[0].cowUID && record.venue == .both && record.oneInchHash == p.record.orderHash)
        #expect(record.oneInchSlot == p.record.slot && record.expiresAt == p.lead.expiresAt && record.validFor == Self.week)
        #expect(record.replacement == nil && record.walletID == p.request.walletID)
        // A Escalibur Cold: nada e assinado, e o registro e o mesmo.
        #expect(Self.change(p, try Self.edit(p, cold: true)) == .turnOn(p.created))
        // O Editar aparece para o par.
        #expect(LimitRenewOnlyEdit.offersEdit(order: p.lead, sibling: p.sibling, walletID: p.request.walletID,
                                              account: try EVMTestAccounts.testAccount(on: .base), sell: p.request.sell,
                                              buy: p.request.buy, twins: p.twins, oneInchRecords: [p.record]))

        let off = Self.change(p, try Self.edit(p), was: true, renew: false)
        #expect(off == .turnOff(orderID: p.created.orderID))
        let other = LimitRenewal(orderID: "0x" + String(repeating: "77", count: 56), walletID: p.request.walletID, chainID: Chain.base.id,
                                 sellAssetID: F.usdc.id, buyAssetID: E.weth.id, amountIn: 1, minimumOut: 1, validFor: Self.week,
                                 expiresAt: Date())
        #expect(LimitRenewOnlyEdit.applying(try #require(off), to: [other, p.created]) == [other])
        #expect(LimitRenewOnlyEdit.applying(try #require(on), to: [other]) == [other, p.created])
    }

    @Test("Nas duas: o livro, o valor, o minimo e o prazo mudados, outra carteira ou outra conta: a edicao de sempre")
    func bothTermsFallBack() async throws {
        let p = try await Self.placed(.both)
        #expect(Self.change(p, try Self.edit(p, venue: .cow)) == nil)
        #expect(Self.change(p, try Self.edit(p, venue: .oneInch)) == nil)
        #expect(Self.change(p, try Self.edit(p, amount: p.lead.remainingSell - 1)) == nil)
        #expect(Self.change(p, try Self.edit(p, minimum: p.lead.minimumBuy - 1)) == nil)
        #expect(Self.change(p, try Self.edit(p, minimum: p.lead.minimumBuy + 1)) == nil)
        #expect(Self.change(p, try Self.edit(p, validFor: 86_400)) == nil)
        #expect(Self.change(p, try Self.edit(p), shown: 86_400) == nil)
        #expect(Self.change(p, try Self.edit(p, walletID: UUID())) == nil)
        #expect(Self.change(p, try Self.edit(p, account: EVMTestAccounts.binance8(on: .base))) == nil)
        // O interruptor que nao mudou.
        #expect(Self.change(p, try Self.edit(p), was: true, renew: true) == nil)
        // A 1inch desligada: nada (a ordem continua com o cancelar).
        let off = try OneInchProtocol.$enabledForTesting.withValue(false) { Self.change(p, try Self.edit(p)) }
        #expect(off == nil)
        // Sem o registro das gemeas ou sem o da ordem da 1inch: nada a provar, nada gravado.
        #expect(Self.change(p, try Self.edit(p), twins: []) == nil)
        #expect(Self.change(p, try Self.edit(p), records: []) == nil)
        // A irma que nao veio com a linha: a da CoW sozinha nao e "so da CoW".
        #expect(Self.change(p, try Self.edit(p, venue: .cow), sibling: .some(nil)) == nil)
        #expect(Self.change(p, try Self.edit(p), sibling: .some(nil)) == nil)
    }

    @Test("Nas duas: uma gemea executou (inteira ou em parte), foi cancelada, ou o par esta sem prova: a edicao de sempre")
    func bothStateFallsBack() async throws {
        let account = try EVMTestAccounts.testAccount(on: .base)
        // A da 1inch executou: a lista separa as duas, e a da CoW diz que a outra executou e esta ainda vale.
        let filled = try await Self.placed(.both)
        await filled.chain.setWord(filled.record.slot, 1)
        let afterFill = try await filled.engine.openOrders(account: account, includeOneInch: false, twins: filled.twins,
                                                           oneInchRecords: [filled.record])
        let cowAfter = try #require(afterFill.orders.first { $0.venue == .cow })
        #expect(cowAfter.twin == .oneInchFilledCowOpen && DualLimitTexts.note(cowAfter)?.hasPrefix(DualLimitTexts.otherFilledStillValid) == true)
        #expect(Self.change(filled, try Self.edit(filled), lead: cowAfter, twins: afterFill.twins) == nil)
        #expect(Self.change(filled, try Self.edit(filled, venue: .cow), lead: cowAfter, sibling: .some(nil), twins: afterFill.twins) == nil)
        // A linha de antes (a tela aberta antes da leitura) com o registro novo: o registro decide, nada gravado.
        #expect(Self.change(filled, try Self.edit(filled), twins: afterFill.twins) == nil)

        // A da CoW executou em parte: o que falta mudou, e o par nao e mais "as duas abertas".
        let partial = try await Self.placed(.both)
        let half = partial.lead.remainingSell / 2
        await partial.state.setFilled(partial.twins[0].cowUID, half)
        let entry = try #require(await partial.cow.open.first)
        await partial.cow.setOpen([CoWOrderStatus(uid: entry.uid, status: .open, invalidated: false, owner: entry.owner,
                                                  sellToken: entry.sellToken, buyToken: entry.buyToken, receiver: entry.receiver,
                                                  sellAmount: entry.sellAmount, buyAmount: entry.buyAmount, validTo: entry.validTo,
                                                  executedSellAmount: half, executedBuyAmount: 0)])
        let afterPartial = try await partial.engine.openOrders(account: account, includeOneInch: false, twins: partial.twins,
                                                               oneInchRecords: [partial.record])
        let cowPartial = try #require(afterPartial.orders.first { $0.venue == .cow })
        let oneInchPartial = afterPartial.orders.first { $0.venue == .oneInch }
        #expect(cowPartial.twin == .cowFilledTwinOpen)
        #expect(Self.change(partial, try Self.edit(partial, amount: cowPartial.remainingSell), lead: cowPartial, sibling: oneInchPartial,
                            twins: afterPartial.twins) == nil)
        #expect(Self.change(partial, try Self.edit(partial), twins: afterPartial.twins) == nil)

        // A gemea da 1inch cancelada pelo dono, conferindo se executou antes ("conferindo se executou antes"): sem prova, nada.
        let checking = try await Self.placed(.both)
        var sent = checking.twins[0]
        sent.oneInchCancelTx = "0x" + String(repeating: "ee", count: 32)
        sent.oneInchCancelBase = OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32))
        await checking.chain.setWord(checking.record.slot, 3)
        let afterCancel = try await checking.engine.openOrders(account: account, includeOneInch: false, twins: [sent],
                                                               oneInchRecords: [checking.record])
        let cowChecking = try #require(afterCancel.orders.first { $0.venue == .cow })
        #expect(cowChecking.twin == .oneInchClosedChecking)
        #expect(Self.change(checking, try Self.edit(checking), lead: cowChecking, twins: afterCancel.twins) == nil)
        // So o cancelamento enviado, a faixa ainda aberta: a linha ainda e do par, e nada e gravado.
        #expect(Self.change(checking, try Self.edit(checking), twins: [sent]) == nil)
        // O registro da ordem da 1inch com o cancelamento enviado: nada.
        var cancelledRecord = checking.record
        cancelledRecord.cancelTx = sent.oneInchCancelTx
        #expect(Self.change(checking, try Self.edit(checking), records: [cancelledRecord]) == nil)

        // Cada marca do registro das gemeas que nao e "as duas abertas": nada.
        let base = try await Self.placed(.both)
        var marks: [DualLimitTwin] = []
        var twin = base.twins[0]
        twin.oneInchFilled = true; marks.append(twin)
        twin = base.twins[0]; twin.oneInchClosed = true; marks.append(twin)
        twin = base.twins[0]; twin.cowFilledAmount = 1; marks.append(twin)
        twin = base.twins[0]; twin.cowCancelledOnChain = true; marks.append(twin)
        twin = base.twins[0]; twin.oneInchEndedUnknown = true; marks.append(twin)
        twin = base.twins[0]; twin.oneInchEndedElsewhere = true; marks.append(twin)
        twin = base.twins[0]; twin.cowCancelTx = "0x" + String(repeating: "dd", count: 32); marks.append(twin)
        for marked in marks { #expect(Self.change(base, try Self.edit(base), twins: [marked]) == nil) }
        // A linha que nao e mais "as duas abertas" (uma das marcas da lista): nada.
        for mark: OpenOrder.TwinMark in [.oneInchFilledCowOpen, .cowFilledTwinOpen, .oneInchClosedChecking, .oneInchClosedUnprovable,
                                         .oneInchEndedMaybeFilled, .oneInchCancelledNoProof] {
            var lead = base.lead
            lead.twin = mark
            #expect(Self.change(base, try Self.edit(base), lead: lead) == nil)
        }
        for mark: OpenOrder.TwinMark in [.stillValidOnOneInch, .cowCancelledChecking, .cowCancelledUnknown] {
            var sibling = try #require(base.sibling)
            sibling.twin = mark
            #expect(Self.change(base, try Self.edit(base), sibling: .some(sibling)) == nil)
        }
    }

    // MARK: So na 1inch

    @Test("So na 1inch: ligar grava exatamente o registro do envio com o interruptor ligado; desligar tira so o dela")
    func oneInchTurnOnAndOff() async throws {
        let p = try await Self.placed(.oneInch)
        #expect(p.sibling == nil && p.lead.venue == .oneInch && p.created.book == .oneInch)
        #expect(LimitRenewOnlyEdit.venue(of: p.lead, sibling: nil) == .oneInch && LimitRenewOnlyEdit.onlyRenew(p.lead, sibling: nil))
        let on = Self.change(p, try Self.edit(p))
        #expect(on == .turnOn(p.created))
        guard case .turnOn(let record)? = on else { Issue.record("devia ligar"); return }
        #expect(record.orderID == p.record.orderHash && record.venue == .oneInch && record.oneInchHash == nil)
        #expect(record.oneInchSlot == p.record.slot && record.expiresAt == Date(timeIntervalSince1970: TimeInterval(p.record.validTo)))
        #expect(Self.change(p, try Self.edit(p, cold: true)) == .turnOn(p.created))
        #expect(LimitRenewOnlyEdit.offersEdit(order: p.lead, sibling: nil, walletID: p.request.walletID,
                                              account: try EVMTestAccounts.testAccount(on: .base), sell: p.request.sell,
                                              buy: p.request.buy, twins: [], oneInchRecords: [p.record]))

        let off = Self.change(p, try Self.edit(p), was: true, renew: false)
        #expect(off == .turnOff(orderID: p.created.orderID))
        #expect(LimitRenewOnlyEdit.applying(try #require(off), to: [p.created]).isEmpty)
    }

    @Test("So na 1inch: o livro, o valor, o minimo e o prazo mudados, outra carteira, outra conta, sem o registro: a edicao de sempre")
    func oneInchFallsBack() async throws {
        let p = try await Self.placed(.oneInch)
        #expect(Self.change(p, try Self.edit(p, venue: .cow)) == nil)
        #expect(Self.change(p, try Self.edit(p, venue: .both)) == nil)
        #expect(Self.change(p, try Self.edit(p, amount: p.lead.remainingSell - 1)) == nil)
        #expect(Self.change(p, try Self.edit(p, minimum: p.lead.minimumBuy + 1)) == nil)
        #expect(Self.change(p, try Self.edit(p, validFor: 86_400)) == nil)
        #expect(Self.change(p, try Self.edit(p), shown: 86_400) == nil)
        #expect(Self.change(p, try Self.edit(p, walletID: UUID())) == nil)
        #expect(Self.change(p, try Self.edit(p, account: EVMTestAccounts.binance8(on: .base))) == nil)
        #expect(Self.change(p, try Self.edit(p), records: []) == nil)
        let off = try OneInchProtocol.$enabledForTesting.withValue(false) { Self.change(p, try Self.edit(p)) }
        #expect(off == nil)
        // O cancelamento ja enviado pelo dono: nada.
        var cancelled = p.record
        cancelled.cancelTx = "0x" + String(repeating: "ee", count: 32)
        #expect(Self.change(p, try Self.edit(p), records: [cancelled]) == nil)
        // A ordem com marca de gemea, ou com um registro de gemeas para o mesmo hash: e de um par, nada.
        var marked = p.lead
        marked.twin = .stillValidOnOneInch
        #expect(Self.change(p, try Self.edit(p), lead: marked) == nil)
        let stray = DualLimitTwin(walletID: p.request.walletID, chainID: Chain.base.id, cowUID: "0x" + String(repeating: "11", count: 56),
                                  oneInchHash: p.record.orderHash, oneInchSlot: p.record.slot, validTo: p.record.validTo,
                                  sellAssetID: p.lead.sellAssetID, buyAssetID: p.lead.buyAssetID, sellAmount: p.lead.remainingSell,
                                  minimumBuy: p.lead.minimumBuy)
        #expect(Self.change(p, try Self.edit(p), twins: [stray]) == nil)
        // Ja vendeu (a 1inch e inteira: o que a lista mostrasse vendido nao e a ordem de agora).
        let sold = OpenOrder(id: p.lead.id, chain: .base, sellAssetID: p.lead.sellAssetID, buyAssetID: p.lead.buyAssetID,
                             remainingSell: p.lead.remainingSell - 1, minimumBuy: p.lead.minimumBuy, expiresAt: p.lead.expiresAt,
                             sources: 1, cancellations: [.onchain], totalSell: p.lead.remainingSell, venue: .oneInch)
        #expect(Self.change(p, try Self.edit(p, amount: sold.remainingSell), lead: sold) == nil)
        // O prazo da linha que nao e o do registro: nada.
        let later = OpenOrder(id: p.lead.id, chain: .base, sellAssetID: p.lead.sellAssetID, buyAssetID: p.lead.buyAssetID,
                              remainingSell: p.lead.remainingSell, minimumBuy: p.lead.minimumBuy,
                              expiresAt: p.lead.expiresAt?.addingTimeInterval(60), sources: 1, cancellations: [.onchain],
                              totalSell: p.lead.remainingSell, venue: .oneInch)
        #expect(Self.change(p, try Self.edit(p), lead: later) == nil)
        // A faixa da 1inch fechada (executada ou cancelada): a linha sai da lista, e nao ha o que editar.
        await p.chain.setWord(p.record.slot, 1)
        let read = try await p.engine.openOrders(account: try EVMTestAccounts.testAccount(on: .base), includeOneInch: false, twins: [],
                                                 oneInchRecords: [p.record])
        #expect(read.orders.isEmpty)
    }

    @Test("A ordem so da CoW continua no caminho de antes, e o Editar so para o interruptor nao aparece nela")
    func cowOnlyUnchanged() async throws {
        let p = try await Self.placed(.both)
        // A da CoW sem a irma e sem marca: so da CoW, o registro sem plano (o da lista da fria).
        var plain = p.lead
        plain.siblingID = nil
        plain.twin = nil
        #expect(!LimitRenewOnlyEdit.onlyRenew(plain, sibling: nil) && LimitRenewOnlyEdit.venue(of: plain, sibling: nil) == .cow)
        let request = try Self.edit(p, venue: .cow)
        let on = LimitRenewOnlyEdit.change(order: plain, request: request, shownValidFor: Self.week, wasRenewing: false, renew: true)
        #expect(on == .turnOn(try #require(LimitRenewal(plan: nil, ids: [plain.id], request: request))))
        #expect(!LimitRenewOnlyEdit.offersEdit(order: plain, sibling: nil, walletID: p.request.walletID,
                                               account: try EVMTestAccounts.testAccount(on: .base), sell: p.request.sell,
                                               buy: p.request.buy, twins: [], oneInchRecords: []))
        // Desligar tira tambem o registro guardado pelo hash da gemea (nunca o de uma edicao em curso).
        let byHash = LimitRenewal(orderID: "0x" + String(repeating: "99", count: 56), walletID: p.request.walletID, chainID: Chain.base.id,
                                  sellAssetID: F.usdc.id, buyAssetID: E.weth.id, amountIn: 1, minimumOut: 1, validFor: Self.week,
                                  expiresAt: Date(), venue: .both, oneInchHash: p.created.orderID.uppercased().replacingOccurrences(of: "0X", with: "0x"))
        #expect(LimitRenewOnlyEdit.applying(.turnOff(orderID: p.created.orderID), to: [byHash, p.created]).isEmpty)
    }
}
