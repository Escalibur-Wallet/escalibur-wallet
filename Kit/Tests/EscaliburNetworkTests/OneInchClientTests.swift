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
    static let fee = try! OneInchFeeTerms(feeBps: 30, whitelistDiscountPercent: 0, whitelist: [address("0x9c4dffb4f7e8217a8ac0555d67e125f8769284ba")])

    static let weth = EVMToken(chain: .ethereum, contract: address("0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"), symbol: "WETH", decimals: 18)
    static let usdc = EVMToken(chain: .ethereum, contract: address("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"), symbol: "USDC", decimals: 6)

    /// A ordem da 1inch da Escalibur (so nela, ou gemea de uma da CoW: a mesma forma).
    static func sibling() throws -> OneInchOrder {
        let intent = try CoWLimitOrderIntent(owner: owner, sell: .token(weth), buy: .token(usdc), sellAmount: BigUInt(decimal: "1000000000000000000")!,
                                             buyAmount: BigUInt(decimal: "3500000000")!, validFor: 30 * 86_400)
        return try OneInchOrder(solo: intent, sellToken: weth.contract, buyToken: usdc.contract, validTo: 1_767_225_600, nonce: OneInchNonces.nonce(slot: 5), fee: fee)
    }

    /// A mesma ordem com `ext` e o salt refeito para ela (o contrato aceitaria o par): so a conferencia barra.
    static func with(_ ext: [UInt8]) throws -> OneInchOrder {
        let good = try sibling()
        let seed = OneInchOrder.soloSeed(owner: owner, sellToken: good.makerAsset, buyToken: good.takerAsset, making: good.makingAmount,
                                         taking: good.takingAmount, traits: good.makerTraits)
        return OneInchOrder(chain: .ethereum, salt: OneInchProtocol.salt(extension: ext, seed: seed), maker: owner,
                            receiver: OneInchProtocol.feeTaker, makerAsset: good.makerAsset, takerAsset: good.takerAsset,
                            makingAmount: good.makingAmount, takingAmount: good.takingAmount, makerTraits: good.makerTraits, extensionData: ext)
    }

    /// A chave de `owner` (a conta 1 do Hardhat, publica): a lista so aceita a ordem com a assinatura do dono sobre o hash.
    static func ownerKey() -> SecureBytes {
        let key = SecureBytes(capacity: 32)
        key.replaceAll(with: Hex.decode("59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d")!)
        return key
    }

    /// r, s, v (27 ou 28) sobre `digest`, com a chave de `owner`; `compact`: os 64 bytes do EIP-2098.
    static func signature(_ digest: [UInt8], key: SecureBytes = ownerKey(), compact: Bool = false) throws -> String {
        let (rs, recovery) = try Secp256k1.signRecoverable(digest: digest, privateKey: key)
        if compact {
            var s = Array(rs[32..<64])
            s[0] |= recovery << 7
            return Hex.encode(Array(rs.prefix(32)) + s, prefix: true)
        }
        return Hex.encode(rs + [recovery + 27], prefix: true)
    }

    static func item(_ order: OneInchOrder, hash: [UInt8]? = nil, maker: EVMAddress? = nil, making: String? = nil,
                     receiver: String? = nil, signature: String? = nil) throws -> [String: Any] {
        [
            "orderHash": Hex.encode(try hash ?? order.orderHash(), prefix: true),
            "signature": try signature ?? Self.signature(try hash ?? order.orderHash()),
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

    @Test("Lista: so a ordem assinada pelo dono sobre o hash conta; sem assinatura, de outro ou de outro hash, fica de fora")
    func listChecksSignature() throws {
        let order = try Self.sibling()
        let hash = try order.orderHash()
        // A chave do teste e a do dono.
        #expect((try? EVMAddress(publicKey: try Secp256k1.publicKey(of: Self.ownerKey()))) == Self.owner)
        let other = SecureBytes(capacity: 32)
        other.replaceAll(with: [UInt8](repeating: 0, count: 31) + [7])
        var otherHash = hash
        otherHash[0] ^= 1
        let cases: [(String?, Bool)] = [
            (try Self.signature(hash), true),
            (try Self.signature(hash, compact: true), true),
            (nil, false),
            ("0x", false),
            (try Self.signature(hash, key: other), false),
            (try Self.signature(otherHash), false),
            (Hex.encode([UInt8](repeating: 1, count: 65), prefix: true), false),
        ]
        for (signature, accepted) in cases {
            var item = try Self.item(order)
            item["signature"] = signature ?? NSNull()
            if signature == nil { item.removeValue(forKey: "signature") }
            let (list, _) = try OneInchClient.list(try Self.page([item]), chain: .ethereum, owner: Self.owner)
            #expect(list.orders.count == (accepted ? 1 : 0))
            #expect(list.unrecognized == (accepted ? 0 : 1))
        }
    }

    @Test("Ordem da Escalibur listada: hash recalculado e a forma conferida; com predicado, nao e nossa")
    func acceptsSibling() throws {
        let order = try Self.sibling()
        let (list, next) = try OneInchClient.list(try Self.page([try Self.item(order)]), chain: .ethereum, owner: Self.owner)
        #expect(next == nil)
        #expect(list.unrecognized == 0)
        #expect(list.orders.count == 1)
        #expect(list.orders[0].nonce == OneInchNonces.nonce(slot: 5))
        #expect(list.orders[0].orderHash == (try order.orderHash()))
        #expect(list.orders[0].order == order)
        // A mesma extensao com um predicado (a irma antiga): o hash confere, a forma nao.
        let fields = try #require(OneInchProtocol.decodeExtension(order.extensionData))
        let withPredicate = try OneInchProtocol.encodeExtension(Array(fields[0..<4]) + [[0x01, 0x02, 0x03]] + Array(fields[5...]))
        let (refused, _) = try OneInchClient.list(try Self.page([try Self.item(try Self.with(withPredicate))]), chain: .ethereum, owner: Self.owner)
        #expect(refused.orders.isEmpty && refused.unrecognized == 1)
    }

    @Test("B2: a ordem com outro bit da faixa (nonce com o byte de baixo diferente de zero) nao e da forma da Escalibur")
    func refusesOtherSlotBit() throws {
        let intent = try CoWLimitOrderIntent(owner: Self.owner, sell: .token(Self.weth), buy: .token(Self.usdc),
                                             sellAmount: BigUInt(decimal: "1000000000000000000")!, buyAmount: BigUInt(decimal: "3500000000")!,
                                             validFor: 30 * 86_400)
        for nonce in [OneInchNonces.nonce(slot: 5) | 1, OneInchNonces.nonce(slot: 5) | 0x80, 5] {
            let odd = try OneInchOrder(solo: intent, sellToken: Self.weth.contract, buyToken: Self.usdc.contract, validTo: 1_767_225_600,
                                       nonce: nonce, fee: Self.fee)
            #expect(throws: OneInchError.unexpectedTraits) { try odd.checkSolo(owner: Self.owner) }
        }
        try Self.sibling().checkSolo(owner: Self.owner)
    }

    @Test("Recusa: hash que nao bate, outro dono, valor trocado, recebedor zero, o dono direto ou outro")
    func rejectsTampered() throws {
        let order = try Self.sibling()
        let items = [
            try Self.item(order, hash: [UInt8](repeating: 0xAB, count: 32)),
            try Self.item(order, maker: Self.other),
            try Self.item(order, making: "2000000000000000000"),
            try Self.item(order, receiver: "0x0000000000000000000000000000000000000000"),
            try Self.item(order, receiver: "0x" + Hex.encode(Self.owner.bytes)),
            try Self.item(order, receiver: "0x" + Hex.encode(Self.other.bytes)),
        ]
        let (list, _) = try OneInchClient.list(try Self.page(items), chain: .ethereum, owner: Self.owner)
        #expect(list.orders.isEmpty)
        #expect(list.unrecognized == 6)
    }

    @Test("Recusa: hash certo, mas a compra repassada a outro ou a taxa acima do teto")
    func rejectsDivertedOrExpensive() throws {
        func with(_ ext: [UInt8]) throws -> OneInchOrder { try Self.with(ext) }
        let diverted = try OneInchProtocol.feeExtension(chain: .ethereum, receiver: Self.other, terms: Self.fee)
        var expensive = try OneInchProtocol.feeExtension(chain: .ethereum, receiver: Self.owner, terms: Self.fee)
        // 300 (30 bps) vira 0x0bb8 (300 bps) nos dois lugares da taxa: acima do teto.
        for index in expensive.indices.dropLast(1) where expensive[index] == 0x01 && expensive[index + 1] == 0x2c
            && index >= 4 && expensive[index - 3..<index] == [0, 0, 0] { expensive[index] = 0x0b; expensive[index + 1] = 0xb8 }
        #expect(OneInchProtocol.parseFeeExtension(expensive, chain: .ethereum) == nil)
        let (list, _) = try OneInchClient.list(try Self.page([try Self.item(try with(diverted)), try Self.item(try with(expensive))]),
                                               chain: .ethereum, owner: Self.owner)
        #expect(list.orders.isEmpty && list.unrecognized == 2)
    }

    @Test("fee-info: termos aceitos so com a FeeTaker e o recebedor compilados, taxa no teto, sem integrador")
    func feeInfo() throws {
        func body(_ extra: String = "", ext: String = "0xc0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e",
                  receiver: String = "0x90cbe4bdd538d6e9b379bff5fe72c3d67a521de5", bps: String = "30", discount: String = "0",
                  whitelist: String = #"{"0xa260f8b7c8f37c2f1bc11b04c19902829de6ac8a":"0x0b8a49d816cc709b6eadb09498030ae3416b66dc","0xd7f6f541d4210550ca56f7b4c4a549efd4cafb49":"0x00000688768803bbd44095770895ad27ad6b0d95"}"#) -> Data {
            Data(#"{"whitelist":\#(whitelist),"feeBps":\#(bps),"whitelistDiscountPercent":\#(discount),"protocolFeeReceiver":"\#(receiver)","extensionAddress":"\#(ext)","source":"74f8c15e"\#(extra)}"#.utf8)
        }
        let terms = try OneInchClient.feeTerms(body(), chain: .ethereum)
        #expect(terms.feeBps == 30 && terms.resolverFee == 300 && terms.whitelistDiscountNumerator == 100)
        // A ordem dos valores e a da resposta (como Object.values do SDK), os 10 bytes de baixo de cada um.
        #expect(terms.whitelist.map { Hex.encode($0) } == ["b09498030ae3416b66dc", "95770895ad27ad6b0d95"])
        #expect(try OneInchClient.feeTerms(body(whitelist: "{}"), chain: .ethereum).whitelist.isEmpty)
        #expect(try OneInchClient.feeTerms(body(receiver: "0xcf6c654cf34ca18302cab5ce4121ffaea04fe92c"), chain: .avalanche).feeBps == 30)
        #expect(try OneInchClient.feeTerms(body(discount: "50"), chain: .ethereum).whitelistDiscountNumerator == 50)

        #expect(throws: OneInchClientError.feeTermsRefused("extensionAddress")) {
            try OneInchClient.feeTerms(body(ext: "0x00000000000000000000000000000000000000aa"), chain: .ethereum)
        }
        #expect(throws: OneInchClientError.feeTermsRefused("protocolFeeReceiver")) {
            try OneInchClient.feeTerms(body(receiver: "0x00000000000000000000000000000000000000aa"), chain: .ethereum)
        }
        // O recebedor da Ethereum nao vale na Linea.
        #expect(throws: OneInchClientError.feeTermsRefused("protocolFeeReceiver")) { try OneInchClient.feeTerms(body(), chain: .linea) }
        #expect(throws: OneInchClientError.feeTermsRefused("feeBps")) { try OneInchClient.feeTerms(body(bps: "101"), chain: .ethereum) }
        #expect(throws: OneInchClientError.feeTermsRefused("feeBps")) { try OneInchClient.feeTerms(body(bps: "0"), chain: .ethereum) }
        #expect(throws: OneInchClientError.feeTermsRefused("feeBps")) { try OneInchClient.feeTerms(body(discount: "101"), chain: .ethereum) }
        #expect(throws: OneInchClientError.feeTermsRefused("integratorFeeBps")) {
            try OneInchClient.feeTerms(body(#","integratorFeeBps":10,"integratorFeeReceiver":"0x00000000000000000000000000000000000000aa""#), chain: .ethereum)
        }
        #expect(try OneInchClient.feeTerms(body(#","integratorFeeBps":0"#), chain: .ethereum).feeBps == 30)
        #expect(throws: OneInchClientError.badResponse("whitelist")) {
            try OneInchClient.feeTerms(body(whitelist: #"{"0xa260f8b7c8f37c2f1bc11b04c19902829de6ac8a":"nao e endereco"}"#), chain: .ethereum)
        }
        #expect(throws: OneInchClientError.badResponse("fee-info")) { try OneInchClient.feeTerms(Data("[]".utf8), chain: .ethereum) }
    }

    @Test("Recusa da 1inch: o code passa, so letras e numeros, ate 40")
    func refusalCode() {
        #expect(OneInchClient.errorCode(Data(#"{"error":"Bad Request","code":"INVALID_FEE","description":"Invalid fee"}"#.utf8)) == "INVALIDFEE")
        #expect(OneInchClient.errorCode(Data(#"{"code":"<script>alert(1)</script>"}"#.utf8)) == "scriptalert1script")
        #expect(OneInchClient.errorCode(Data(#"{"code":"\#(String(repeating: "A", count: 80))"}"#.utf8))?.count == 40)
        #expect(OneInchClient.errorCode(Data(#"{"code":12}"#.utf8)) == nil)
        #expect(OneInchClient.errorCode(Data("nao e json".utf8)) == nil)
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
            order: order, orderHash: hash, cowUID: nil)
        let bogus = SignedTransaction(chainID: "1", raw: [UInt8](repeating: 1, count: 64) + [27], encoded: "", id: Hex.encode(hash, prefix: true))
        #expect(throws: OneInchClientError.malformedSignature) { try OneInchClient.submissionBody(plan, signature: bogus, owner: Self.owner) }
    }
}
