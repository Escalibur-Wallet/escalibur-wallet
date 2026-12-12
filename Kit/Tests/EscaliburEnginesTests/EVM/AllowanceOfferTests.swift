@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines

/// A2 e B6 (caca de bugs de 09/12/2026): o que a tela Autorizacoes oferece numa linha, a mesma regra nos dois apps
/// (`SignedOrders.allowanceOffer`), decidida com as ordens lidas agora da carteira em uso.
struct AllowanceOfferTests {
    static let usdc = TradeAllowanceTests.usdc

    static func allowance(_ amount: BigUInt, spender: EVMAddress = CoWProtocol.vaultRelayer) -> TradeAllowance {
        TradeAllowance(asset: usdc, spender: spender, spenderName: "CoW Swap", amount: amount)
    }

    static func order(_ id: String, sell: BigUInt, venue: LimitOrderVenue = .cow) -> OpenOrder {
        OpenOrder(id: id, chain: .base, sellAssetID: usdc.id, buyAssetID: Asset.native(.base).id, remainingSell: sell, minimumBuy: 1,
                  expiresAt: nil, sources: 1, cancellations: [.onchain], venue: venue)
    }

    @Test("Sem a leitura das ordens da rede, a de livro fica sem Reduzir e sem Retirar")
    func unreadOrdersOfferNothing() {
        #expect(SignedOrders.allowanceOffer(Self.allowance(5_000), orders: nil) == .ordersUnread)
        #expect(SignedOrders.allowanceOffer(Self.allowance(5_000, spender: OneInchProtocol.router), orders: nil) == .ordersUnread)
    }

    @Test("Fora dos livros, sempre Retirar, mesmo sem as ordens")
    func otherSpendersRevoke() throws {
        let other = try EVMAddress("0x1111111111111111111111111111111111111111")
        #expect(SignedOrders.allowanceOffer(Self.allowance(5_000, spender: other), orders: nil) == .revoke)
        #expect(SignedOrders.allowanceOffer(Self.allowance(5_000, spender: other), orders: [Self.order("0x1", sell: 1_000)]) == .revoke)
    }

    @Test("De livro: sem ordem, Retirar; acima do que as ordens vendem, Reduzir ate elas; no valor delas, nada")
    func bookSpenderRule() {
        #expect(SignedOrders.allowanceOffer(Self.allowance(5_000), orders: []) == .revoke)
        #expect(SignedOrders.allowanceOffer(Self.allowance(5_000), orders: [Self.order("0x1", sell: 1_000)]) == .reduce(keep: 1_000))
        #expect(SignedOrders.allowanceOffer(Self.allowance(1_000), orders: [Self.order("0x1", sell: 1_000)]) == .nothing)
        #expect(SignedOrders.allowanceOffer(Self.allowance(500), orders: [Self.order("0x1", sell: 1_000)]) == .nothing)
        // A ordem da 1inch nao usa a autorizacao da CoW.
        #expect(SignedOrders.allowanceOffer(Self.allowance(5_000), orders: [Self.order("0x2", sell: 1_000, venue: .oneInch)]) == .revoke)
    }

    @Test("Todas as ordens abertas contam no piso, inclusive a com cancelamento enviado e ainda nao definitivo")
    func everyOpenOrderCounts() {
        // A regra mais conservadora (a do Android): a ordem so sai da soma quando sai da lista lida.
        let orders = [Self.order("0x1", sell: 1_000), Self.order("0x2", sell: 2_000)]
        #expect(SignedOrders.allowanceOffer(Self.allowance(5_000), orders: orders) == .reduce(keep: 3_000))
    }
}
