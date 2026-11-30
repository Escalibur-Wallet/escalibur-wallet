import Foundation
import Testing
@testable import EscaliburChains
@testable import EscaliburNetwork
import EscaliburCore

/// O livro da 1inch pelo relay: so entra como ordem da carteira o que confere aqui.
@Suite("Rede: livro de ordens da 1inch", .oneInchOn)
struct OneInchClientTests {
    static func address(_ text: String) -> EVMAddress { EVMAddress(bytes: Hex.decode(String(text.dropFirst(2)))!)! }
    static let owner = address("0x70997970C51812dc3A010C7d01b50e0d17dc79C8")
    static let other = address("0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC")
    static let uid: [UInt8] = [UInt8](repeating: 0x11, count: 32) + owner.bytes + [0x69, 0x55, 0xb9, 0x00]

    static func sibling() throws -> OneInchOrder {
        let cow = CoWOrder(chain: .ethereum, sellToken: address("0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"),
                           buyToken: address("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"), receiver: owner,
                           sellAmount: BigUInt(decimal: "1000000000000000000")!, buyAmount: BigUInt(decimal: "3500000000")!,
                           validTo: 1_767_225_600, appData: [UInt8](repeating: 0, count: 32), partiallyFillable: false)
        return try OneInchOrder(sibling: cow, cowUID: uid, owner: owner, nonce: 5)
    }

    static func item(_ order: OneInchOrder, hash: [UInt8]? = nil, maker: EVMAddress? = nil, making: String? = nil,
                     receiver: String? = nil) throws -> [String: Any] {
        [
            "orderHash": Hex.encode(try hash ?? order.orderHash(), prefix: true),
            "signature": "0x",
            "remainingMakerAmount": order.makingAmount.decimalString,
            "createDateTime": "2026-11-29T10:00:00.000Z",
            "data": [
                "salt": order.salt.decimalString,
                "maker": "0x" + Hex.encode((maker ?? order.maker).bytes),
                "receiver": receiver ?? ("0x" + Hex.encode(order.receiver.bytes)),
                "makerAsset": "0x" + Hex.encode(order.makerAsset.bytes),
                "takerAsset": "0x" + Hex.encode(order.takerAsset.bytes),
                "makingAmount": making ?? order.makingAmount.decimalString,
                "takingAmount": order.takingAmount.decimalString,
                "makerTraits": order.makerTraits.decimalString,
                "extension": Hex.encode(order.extensionData, prefix: true),
            ] as [String: Any],
        ]
    }

    static func page(_ items: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["items": items, "meta": ["hasMore": false]])
    }

    @Test("Irma da CoW listada: hash recalculado, UID tirado do predicado")
    func acceptsSibling() throws {
        let order = try Self.sibling()
        let (list, next) = try OneInchClient.list(try Self.page([try Self.item(order)]), chain: .ethereum, owner: Self.owner)
        #expect(next == nil)
        #expect(list.unrecognized == 0)
        #expect(list.orders.count == 1)
        #expect(list.orders[0].kind == .sibling(cowUID: Self.uid))
        #expect(list.orders[0].nonce == 5)
        #expect(Hex.encode(list.orders[0].orderHash) == "0d8a21b5c05518615c74af2a61dd4c63fbb48c5bf1b26f8fac5d3b8ae298771a")
        #expect(OneInchProtocol.cowUID(ofExtension: order.extensionData) == Self.uid)
    }

    @Test("Recusa: hash que nao bate, outro dono, valor trocado, recebedor zero ou de outro")
    func rejectsTampered() throws {
        let order = try Self.sibling()
        let items = [
            try Self.item(order, hash: [UInt8](repeating: 0xAB, count: 32)),
            try Self.item(order, maker: Self.other),
            try Self.item(order, making: "2000000000000000000"),
            try Self.item(order, receiver: "0x0000000000000000000000000000000000000000"),
            try Self.item(order, receiver: "0x" + Hex.encode(Self.other.bytes)),
        ]
        let (list, _) = try OneInchClient.list(try Self.page(items), chain: .ethereum, owner: Self.owner)
        #expect(list.orders.isEmpty)
        #expect(list.unrecognized == 5)
    }

    @Test("Ordem de terceiro com a mesma conta: hash certo, mas forma que nao e a da Escalibur")
    func rejectsForeignShape() throws {
        let good = try Self.sibling()
        // Parcial permitido, sem extensao: valida na 1inch, mas nao e nossa.
        let foreign = OneInchOrder(chain: .ethereum, salt: 1, maker: Self.owner, receiver: Self.owner, makerAsset: good.makerAsset,
                                   takerAsset: good.takerAsset, makingAmount: good.makingAmount, takingAmount: good.takingAmount,
                                   makerTraits: BigUInt(1_767_225_600).shiftedLeft(by: 80), extensionData: [])
        let (list, _) = try OneInchClient.list(try Self.page([try Self.item(foreign)]), chain: .ethereum, owner: Self.owner)
        #expect(list.orders.isEmpty && list.unrecognized == 1)
    }

    @Test("Envio: corpo com o hash local; assinatura de outra chave e recusada")
    func submissionChecksSignature() throws {
        let order = try Self.sibling()
        let hash = try order.orderHash()
        let plan = OneInchLimitOrderPlan(
            signingPlan: SigningPlan(walletID: UUID(), chain: .ethereum, review: PlanReview(kind: .limitOrder, title: "", lines: []), transactions: []),
            order: order, orderHash: hash, cowUID: Self.uid)
        let bogus = SignedTransaction(chainID: "1", raw: [UInt8](repeating: 1, count: 64) + [27], encoded: "", id: Hex.encode(hash, prefix: true))
        #expect(throws: OneInchClientError.malformedSignature) { try OneInchClient.submissionBody(plan, signature: bogus, owner: Self.owner) }
    }
}
