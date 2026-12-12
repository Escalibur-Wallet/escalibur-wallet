@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines

/// As gemeas de uma ordem nas duas numa linha so, com a CoW e a 1inch como etiquetas (pedido do dono, 02/12/2026). So se
/// juntam com prova de que sao o par e com a mesma venda; depois que uma executa, cada uma volta a ter a sua linha.
struct OpenOrderRowTests {
    static let expiry = Date(timeIntervalSince1970: 1_800_000_000)

    static func order(_ id: String, _ venue: LimitOrderVenue, sibling: String? = nil, twin: OpenOrder.TwinMark? = nil,
                      sell: BigUInt = 1_000, minimum: BigUInt = 500, chain: Chain = .ethereum, expiresAt: Date? = expiry,
                      unfunded: Bool = false) -> OpenOrder {
        var order = OpenOrder(id: id, chain: chain, sellAssetID: "ethereum:0xaaaa", buyAssetID: "ethereum:native", remainingSell: sell,
                              minimumBuy: minimum, expiresAt: expiresAt, sources: 1, cancellations: [.onchain], venue: venue, siblingID: sibling)
        order.twin = twin
        order.unfunded = unfunded
        return order
    }

    @Test func bothOpenTwinsShareOneRowWhereTheFirstAppears() {
        let solo = Self.order("0xsolo", .cow)
        let oneInch = Self.order("0xHASH", .oneInch, sibling: "0xuid", twin: .bothOpen)
        let cow = Self.order("0xUID", .cow, sibling: "0xhash", twin: .bothOpen, expiresAt: Self.expiry.addingTimeInterval(30))
        let rows = OpenOrderRow.rows([oneInch, solo, cow])
        #expect(rows.count == 2)
        #expect(rows[0] == .pair(cow: cow, oneInch: oneInch))
        #expect(rows[0].lead == cow && rows[0].id == cow.id)
        #expect(rows[0].tags.map(\.name) == ["CoW", "1inch"])
        #expect(rows[1] == .single(solo))
        #expect(rows[1].tags.map(\.name) == ["CoW"])
    }

    @Test func anyDifferenceKeepsTwoRows() {
        let cow = Self.order("0xuid", .cow, sibling: "0xhash", twin: .bothOpen)
        // Uma ja executou: cada uma com o aviso e a acao dela.
        #expect(OpenOrderRow.rows([cow, Self.order("0xhash", .oneInch, sibling: "0xuid", twin: .stillValidOnOneInch)]).count == 2)
        // Venda diferente, preco diferente, prazo diferente, rede diferente.
        #expect(OpenOrderRow.rows([cow, Self.order("0xhash", .oneInch, sibling: "0xuid", twin: .bothOpen, sell: 999)]).count == 2)
        #expect(OpenOrderRow.rows([cow, Self.order("0xhash", .oneInch, sibling: "0xuid", twin: .bothOpen, minimum: 501)]).count == 2)
        #expect(OpenOrderRow.rows([cow, Self.order("0xhash", .oneInch, sibling: "0xuid", twin: .bothOpen,
                                                   expiresAt: Self.expiry.addingTimeInterval(3_600))]).count == 2)
        #expect(OpenOrderRow.rows([cow, Self.order("0xhash", .oneInch, sibling: "0xuid", twin: .bothOpen, chain: .base)]).count == 2)
        // O id aponta so num sentido, ou para outra ordem.
        #expect(OpenOrderRow.rows([cow, Self.order("0xhash", .oneInch, sibling: "0xother", twin: .bothOpen)]).count == 2)
        // Duas da CoW nunca formam par.
        #expect(OpenOrderRow.rows([cow, Self.order("0xhash", .cow, sibling: "0xuid", twin: .bothOpen)]).count == 2)
    }

    @Test func unfundedVenueIsMarkedOnItsTag() {
        let cow = Self.order("0xuid", .cow, sibling: "0xhash", twin: .bothOpen)
        let oneInch = Self.order("0xhash", .oneInch, sibling: "0xuid", twin: .bothOpen, unfunded: true)
        let row = OpenOrderRow.rows([cow, oneInch])
        #expect(row.count == 1)
        #expect(row[0].tags.map(\.unfunded) == [false, true])
    }

    @Test func ledgerOrdersHaveNoTags() {
        let offer = OpenOrder(id: "1", chain: .stellar, sellAssetID: "stellar:native", buyAssetID: "stellar:native", remainingSell: 1,
                              minimumBuy: 1, expiresAt: nil, sources: 1, cancellations: [.onchain])
        #expect(OpenOrderRow.rows([offer]).first?.tags.isEmpty == true)
    }
}
