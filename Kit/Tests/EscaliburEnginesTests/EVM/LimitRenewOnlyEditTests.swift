@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines

/// Editar uma ordem aberta mudando so o "Refazer quando vencer" (pedido do dono, 09/12/2026): o registro da ordem aberta, sem
/// cancelar nem assinar, so quando tudo o mais e exatamente o da ordem. A mesma regra no iOS e no Android.
@Suite("Editar so o refazer: a ordem continua a mesma")
struct LimitRenewOnlyEditTests {
    typealias F = EVMTradeFixtures

    static let week: TimeInterval = 7 * 86_400
    static let minimum = BigUInt(decimal: "40000000000000000")!
    static let validTo: UInt32 = 2_000_000_000

    static func owner() throws -> EVMAddress { try EVMAddress(EVMTestAccounts.testAccount(on: .base).address) }

    /// Uma ordem so da CoW desta conta, nada vendido ainda.
    static func order(owner: EVMAddress? = nil, total: BigUInt? = F.amount, remaining: BigUInt = F.amount,
                      venue: LimitOrderVenue = .cow, sibling: String? = nil, sources: Int = 1) throws -> OpenOrder {
        let uid = [UInt8](repeating: 0x11, count: 32) + (try owner ?? Self.owner()).bytes + withUnsafeBytes(of: validTo.bigEndian) { Array($0) }
        var order = OpenOrder(id: Hex.encode(uid, prefix: true), chain: .base, sellAssetID: F.usdc.id, buyAssetID: Asset.native(.base).id,
                              remainingSell: remaining, minimumBuy: minimum, expiresAt: Date(timeIntervalSince1970: TimeInterval(validTo)),
                              sources: sources, cancellations: [.offchain, .onchain], totalSell: total, venue: venue)
        order.siblingID = sibling
        return order
    }

    /// O pedido da tela, igual a ordem salvo o que o teste muda.
    static func request(amount: BigUInt = F.amount, minimumOut: BigUInt = minimum, validFor: TimeInterval? = week,
                        venue: LimitOrderVenue = .cow, buy: Asset = .native(.base)) throws -> LimitOrderRequest {
        LimitOrderRequest(walletID: UUID(), chain: .base, account: try EVMTestAccounts.testAccount(on: .base), sell: F.usdc, buy: buy,
                          amountIn: amount, minimumOut: minimumOut, validFor: validFor, venue: venue)
    }

    @Test("Ligar: o registro da ordem aberta, no formato de sempre (o id, o valor, o minimo, o prazo dela e o da tela)")
    func turnOn() throws {
        let order = try Self.order()
        let request = try Self.request()
        let change = try #require(LimitRenewOnlyEdit.change(order: order, request: request, shownValidFor: Self.week, wasRenewing: false, renew: true))
        guard case .turnOn(let record) = change else { Issue.record("devia ligar"); return }
        #expect(record.orderID == order.id)
        #expect(record.walletID == request.walletID && record.chainID == Chain.base.id)
        #expect(record.sellAssetID == F.usdc.id && record.buyAssetID == Asset.native(.base).id)
        #expect(record.amountIn == F.amount && record.minimumOut == Self.minimum)
        #expect(record.validFor == Self.week)
        #expect(record.expiresAt == Date(timeIntervalSince1970: TimeInterval(Self.validTo)))
        #expect(record.book == .cow && record.replacement == nil)
        // O mesmo registro que o envio grava para esta ordem.
        #expect(record == LimitRenewal(plan: nil, ids: [order.id], request: request))
        #expect(LimitRenewOnlyEdit.saved(change).hasPrefix("Salvo."))
    }

    @Test("Desligar: so tira o registro desta ordem")
    func turnOff() throws {
        let order = try Self.order()
        let change = LimitRenewOnlyEdit.change(order: order, request: try Self.request(), shownValidFor: Self.week, wasRenewing: true, renew: false)
        #expect(change == .turnOff(orderID: order.id))
    }

    @Test("Qualquer outra diferenca, ou nada mudado: a edicao segue como sempre (cancelar e criar)")
    func anythingElseKeepsTheEdit() throws {
        let order = try Self.order()
        func change(_ request: LimitOrderRequest, order: OpenOrder = order, shown: TimeInterval? = Self.week, was: Bool = false,
                    renew: Bool = true) -> LimitRenewOnlyEdit.Change? {
            LimitRenewOnlyEdit.change(order: order, request: request, shownValidFor: shown, wasRenewing: was, renew: renew)
        }
        // O interruptor nao mudou.
        #expect(change(try Self.request(), was: true, renew: true) == nil)
        #expect(change(try Self.request(), was: false, renew: false) == nil)
        // O valor, o minimo (uma unidade), o prazo, o livro e o par.
        #expect(change(try Self.request(amount: F.amount - 1)) == nil)
        #expect(change(try Self.request(minimumOut: Self.minimum - 1)) == nil)
        #expect(change(try Self.request(minimumOut: Self.minimum + 1)) == nil)
        #expect(change(try Self.request(validFor: 86_400)) == nil)
        #expect(change(try Self.request(), shown: 86_400) == nil)
        #expect(change(try Self.request(venue: .both)) == nil)
        #expect(change(try Self.request(buy: F.usdc)) == nil)
        // A ordem: ja vendeu uma parte, sem o total, nas duas (irma na 1inch), so na 1inch, guardada sem o livro, ou de outra conta.
        #expect(change(try Self.request(amount: F.amount - 10), order: try Self.order(remaining: F.amount - 10)) == nil)
        #expect(change(try Self.request(), order: try Self.order(total: nil)) == nil)
        #expect(change(try Self.request(), order: try Self.order(sibling: "0x" + String(repeating: "cd", count: 32))) == nil)
        #expect(change(try Self.request(), order: try Self.order(venue: .oneInch)) == nil)
        #expect(change(try Self.request(), order: try Self.order(sources: 0)) == nil)
        let stranger = try #require(EVMAddress(bytes: [UInt8](repeating: 0x22, count: 20)))
        #expect(change(try Self.request(), order: try Self.order(owner: stranger)) == nil)
        // Ligar sem prazo (a ordem "ate cancelar" nao vence): nada.
        #expect(change(try Self.request(validFor: nil), shown: nil) == nil)
    }

    @Test("A lista: ligar troca o registro desta ordem; desligar tira o de refazer dela e deixa o da edicao em curso")
    func applying() throws {
        let order = try Self.order()
        guard case .turnOn(let record)? = LimitRenewOnlyEdit.change(order: order, request: try Self.request(), shownValidFor: Self.week,
                                                                     wasRenewing: false, renew: true) else {
            Issue.record("devia ligar")
            return
        }
        let other = LimitRenewal(orderID: "0xoutra", walletID: UUID(), chainID: Chain.base.id, sellAssetID: F.usdc.id,
                                 buyAssetID: Asset.native(.base).id, amountIn: 1, minimumOut: 1, validFor: Self.week, expiresAt: Date())
        let old = LimitRenewal(orderID: order.id.uppercased().replacingOccurrences(of: "0X", with: "0x"), walletID: UUID(),
                               chainID: Chain.base.id, sellAssetID: F.usdc.id, buyAssetID: Asset.native(.base).id, amountIn: 1,
                               minimumOut: 1, validFor: 86_400, expiresAt: Date())
        let on = LimitRenewOnlyEdit.applying(.turnOn(record), to: [other, old])
        #expect(on == [other, record])

        let replacement = LimitReplacements.record(walletID: UUID(), chainID: Chain.base.id, sellAssetID: F.usdc.id,
                                                   buyAssetID: Asset.native(.base).id, amountIn: 1, minimumOut: 1, validFor: Self.week,
                                                   venue: .cow, old: order, cancelTransaction: nil, oneInchSlot: nil)
        #expect(replacement.isReplacement)
        let off = LimitRenewOnlyEdit.applying(.turnOff(orderID: order.id), to: [other, record, replacement])
        #expect(off == [other, replacement])
    }
}
