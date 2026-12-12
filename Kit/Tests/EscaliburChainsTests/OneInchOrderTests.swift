import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// Ordem limite pela 1inch (Limit Order Protocol v4) com a extensao FeeTaker, que o livro publico exige (teste ao vivo de
/// 29/11/2026: sem ela, `INVALID_FEE`). Os vetores vem do SDK oficial (@1inch/limit-order-sdk 5.4.4): a ordem so da 1inch
/// pelo proprio `Sdk.createOrder` com a resposta do `/fee-info` da Ethereum de 29/11/2026 (6 enderecos na whitelist). A
/// extensao com predicado (a irma antiga da CoW, pela mesma `FeeTakerExtension.build` com o predicado no campo Predicate)
/// fica so para provar que a leitura a recusa: o livro publico recusa predicado, e a gemea de hoje e uma ordem so da 1inch.
/// Script de fora do repositorio (1inch-vec/vectors.cjs); as entradas estao aqui.
@Suite("Troca: ordem limite pela 1inch com a FeeTaker, igual ao SDK oficial", .oneInchOn)
struct OneInchOrderTests {
    typealias T = EVMTestSupport

    static let owner = T.address("0x70997970C51812dc3A010C7d01b50e0d17dc79C8")
    static let other = T.address("0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC")
    static let weth = EVMToken(chain: .ethereum, contract: T.address("0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"), symbol: "WETH", decimals: 18)
    static let usdc = EVMToken(chain: .ethereum, contract: T.address("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"), symbol: "USDC", decimals: 6)
    static let validTo: UInt32 = 1_767_225_600
    static let nonce = OneInchNonces.nonce(slot: 0x01020304)
    static let uid: [UInt8] = [UInt8](repeating: 0x11, count: 32) + owner.bytes + [0x69, 0x55, 0xb9, 0x00]

    /// O `/fee-info` da Ethereum (USDC/WETH), 29/11/2026: os valores do mapa `whitelist`, nesta ordem.
    static let ethereumWhitelist = ["0b8a49d816cc709b6eadb09498030ae3416b66dc", "f0a12fefa78181a3749474db31d09524fa87b1f7",
                                    "beef02961503351625926ea9a11ae13b29f5c555", "ad3b67bca8935cb510c8d18bd45f0b94f54a968f",
                                    "f81377c3f03996fde219c90ed87a54c23dc480b3", "00000688768803bbd44095770895ad27ad6b0d95"]
    static let fee = try! OneInchFeeTerms(feeBps: 30, whitelistDiscountPercent: 0, whitelist: ethereumWhitelist.map { T.address("0x" + $0) })

    static let soloAmountGetter = "000000012c6406b09498030ae3416b66dc74db31d09524fa87b1f76ea9a11ae13b29f5c555d18bd45f0b94f54a968fc90ed87a54c23dc480b395770895ad27ad6b0d95"
    static let soloInteraction = "01000000000000000000000000000000000000000090cbe4bdd538d6e9b379bff5fe72c3d67a521de570997970c51812dc3a010c7d01b50e0d17dc79c8000000012c6406b09498030ae3416b66dc74db31d09524fa87b1f76ea9a11ae13b29f5c555d18bd45f0b94f54a968fc90ed87a54c23dc480b395770895ad27ad6b0d95"
    static let soloExtension = "00000142000000ae000000ae000000ae000000ae000000570000000000000000c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e000000012c6406b09498030ae3416b66dc74db31d09524fa87b1f76ea9a11ae13b29f5c555d18bd45f0b94f54a968fc90ed87a54c23dc480b395770895ad27ad6b0d95c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e000000012c6406b09498030ae3416b66dc74db31d09524fa87b1f76ea9a11ae13b29f5c555d18bd45f0b94f54a968fc90ed87a54c23dc480b395770895ad27ad6b0d95c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e01000000000000000000000000000000000000000090cbe4bdd538d6e9b379bff5fe72c3d67a521de570997970c51812dc3a010c7d01b50e0d17dc79c8000000012c6406b09498030ae3416b66dc74db31d09524fa87b1f76ea9a11ae13b29f5c555d18bd45f0b94f54a968fc90ed87a54c23dc480b395770895ad27ad6b0d95"
    static let soloSalt = "7318263073979888126285165481864566784036972677971314592683783928688839851938"
    static let traits = "62419173104490761595518734106251579182112561409001533485514456141485978943488"
    static let soloHash = "5a81759225001f1e105d8272b0b66747c4ae5458847b14279e5efe3464ff773e"
    static let siblingExtension = "000002c6000002320000023200000232000000ae000000570000000000000000c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e000000012c6406b09498030ae3416b66dc74db31d09524fa87b1f76ea9a11ae13b29f5c555d18bd45f0b94f54a968fc90ed87a54c23dc480b395770895ad27ad6b0d95c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e000000012c6406b09498030ae3416b66dc74db31d09524fa87b1f76ea9a11ae13b29f5c555d18bd45f0b94f54a968fc90ed87a54c23dc480b395770895ad27ad6b0d956fe7b0ba000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000400000000000000000000000000000000000000000000000000000000000000104bf15fcd80000000000000000000000009008d19f58aabd9ed0d60971565aa8510560ab41000000000000000000000000000000000000000000000000000000000000004000000000000000000000000000000000000000000000000000000000000000842479fb6e00000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000000038111111111111111111111111111111111111111111111111111111111111111170997970c51812dc3a010c7d01b50e0d17dc79c86955b90000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e01000000000000000000000000000000000000000090cbe4bdd538d6e9b379bff5fe72c3d67a521de570997970c51812dc3a010c7d01b50e0d17dc79c8000000012c6406b09498030ae3416b66dc74db31d09524fa87b1f76ea9a11ae13b29f5c555d18bd45f0b94f54a968fc90ed87a54c23dc480b395770895ad27ad6b0d95"
    /// O predicado da forma antiga (`eq(0, arbitraryStaticCall(GPv2Settlement, filledAmount(uid)))`), tirado da extensao do
    /// SDK acima: o livro publico recusa toda ordem com predicado, e a Escalibur tambem.
    static func oldPredicate() throws -> [UInt8] {
        try #require(OneInchProtocol.decodeExtension(Hex.decode(siblingExtension)!))[4]
    }

    static func cow(partial: Bool = false, receiver: EVMAddress = owner) -> CoWOrder {
        CoWOrder(chain: .ethereum, sellToken: weth.contract, buyToken: usdc.contract, receiver: receiver,
                 sellAmount: BigUInt(decimal: "1000000000000000000")!, buyAmount: BigUInt(decimal: "3500000000")!,
                 validTo: validTo, appData: [UInt8](repeating: 0, count: 32), partiallyFillable: partial)
    }

    static func soloIntent() throws -> CoWLimitOrderIntent {
        try CoWLimitOrderIntent(owner: owner, sell: .token(weth), buy: .token(usdc), sellAmount: BigUInt(decimal: "1000000000000000000")!,
                                buyAmount: BigUInt(decimal: "3500000000")!, validFor: 30 * 86_400)
    }

    static func solo() throws -> OneInchOrder {
        try OneInchOrder(solo: soloIntent(), sellToken: weth.contract, buyToken: usdc.contract, validTo: validTo, nonce: nonce, fee: fee)
    }


    @Test("Tipo, dominio e as constantes da FeeTaker")
    func constants() throws {
        #expect(OneInchProtocol.domainName == "1inch Aggregation Router")
        #expect(OneInchProtocol.domainVersion == "6")
        #expect(OneInchProtocol.router.checksummed == "0x111111125421cA6dc452d289314280a0f8842A65")
        #expect(Hex.encode(OneInchProtocol.feeTaker.bytes) == "c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e")
        // Quem recebe a taxa: o mesmo em 5 redes, outro na Avalanche e outro na Linea (/fee-info, 29/11/2026).
        let shared = "90cbe4bdd538d6e9b379bff5fe72c3d67a521de5"
        for chain in [Chain.ethereum, .arbitrum, .base, .polygon, .bnb] {
            #expect(OneInchProtocol.protocolFeeReceiver(chain).map { Hex.encode($0.bytes) } == shared)
        }
        #expect(OneInchProtocol.protocolFeeReceiver(.avalanche).map { Hex.encode($0.bytes) } == "cf6c654cf34ca18302cab5ce4121ffaea04fe92c")
        #expect(OneInchProtocol.protocolFeeReceiver(.linea).map { Hex.encode($0.bytes) } == "831a8b33c53dec177129bf73974c1e85ed8b259e")
        #expect(OneInchProtocol.protocolFeeReceiver(.optimism) == nil)
    }

    @Test("So a 1inch: dados da taxa, extensao, salt, traits e hash iguais aos do Sdk.createOrder")
    func soloMatchesSDK() throws {
        #expect(Hex.encode(Self.fee.amountGetterData) == Self.soloAmountGetter)
        let order = try Self.solo()
        let fields = try #require(OneInchProtocol.decodeExtension(order.extensionData))
        #expect(Hex.encode(Array(fields[7].dropFirst(20))) == Self.soloInteraction)
        #expect(Hex.encode(order.extensionData) == Self.soloExtension)
        #expect(order.salt.decimalString == Self.soloSalt)
        #expect(order.makerTraits.decimalString == Self.traits)
        #expect(order.receiver == OneInchProtocol.feeTaker)
        #expect(Hex.encode(try order.orderHash()) == Self.soloHash)
        #expect(order.payee == Self.owner && order.fee == Self.fee && order.fee?.feeBps == 30)
        try order.checkSolo(owner: Self.owner)
    }

    @Test("A extensao com predicado (a irma antiga, montada pelo SDK com a FeeTaker): recusada na leitura e na conferencia")
    func predicateRefused() throws {
        let ext = try #require(Hex.decode(Self.siblingExtension))
        #expect(OneInchProtocol.parseFeeExtension(ext, chain: .ethereum) == nil)
        // Com o salt refeito para ela (o contrato aceitaria o par), a conferencia barra do mesmo jeito.
        #expect(throws: OneInchError.invalidExtension) { try Self.soloWith(ext).checkSolo(owner: Self.owner) }
        // Sem o predicado, a mesma extensao e a da ordem so da 1inch.
        var fields = try #require(OneInchProtocol.decodeExtension(ext))
        fields[4] = []
        #expect(try OneInchProtocol.encodeExtension(fields) == (try Self.solo()).extensionData)
    }

    @Test("Recusa: taxa acima do teto, rede sem a 1inch")
    func refusals() throws {
        // O teto: ate 100 bps; zero, 101, desconto fora de 0 a 100 e whitelist grande demais sao recusados.
        _ = try OneInchFeeTerms(feeBps: 100, whitelistDiscountPercent: 100, whitelist: [])
        for (bps, discount, count) in [(0, 0, 1), (101, 0, 1), (30, 101, 1), (30, -1, 1), (30, 0, 33)] {
            #expect(throws: OneInchError.invalidFee) {
                try OneInchFeeTerms(feeBps: bps, whitelistDiscountPercent: discount, whitelist: Array(repeating: Self.other, count: count))
            }
        }
        #expect(!OneInchProtocol.supports(.optimism))
        #expect(OneInchProtocol.supportsDual(.ethereum))
    }

    /// A extensao montada campo a campo, para os testes de adulteracao.
    static func extensionWith(getter: [UInt8]? = nil, takingGetter: [UInt8]? = nil, predicate: [UInt8] = [], permit: [UInt8] = [],
                              pre: [UInt8] = [], post: [UInt8]? = nil, custom: [UInt8] = []) throws -> [UInt8] {
        let data = fee.amountGetterData
        let baseGetter = OneInchProtocol.feeTaker.bytes + data
        let feeReceiver = OneInchProtocol.protocolFeeReceiver(.ethereum)!
        let basePost = OneInchProtocol.feeTaker.bytes + [1] + [UInt8](repeating: 0, count: 20) + feeReceiver.bytes + owner.bytes + data
        return try OneInchProtocol.encodeExtension([[], [], getter ?? baseGetter, takingGetter ?? getter ?? baseGetter, predicate, permit, pre,
                                                    post ?? basePost]) + custom
    }

    /// A ordem so da 1inch com outra extensao e o salt refeito para ela (o contrato aceitaria o par): so a conferencia barra.
    static func soloWith(_ ext: [UInt8]) throws -> OneInchOrder {
        let good = try solo()
        let seed = OneInchOrder.soloSeed(owner: owner, sellToken: weth.contract, buyToken: usdc.contract, making: good.makingAmount,
                                         taking: good.takingAmount, traits: good.makerTraits)
        return OneInchOrder(chain: .ethereum, salt: OneInchProtocol.salt(extension: ext, seed: seed), maker: owner, receiver: good.receiver,
                            makerAsset: good.makerAsset, takerAsset: good.takerAsset, makingAmount: good.makingAmount,
                            takingAmount: good.takingAmount, makerTraits: good.makerTraits, extensionData: ext)
    }

    @Test("Adulteracao da extensao: tudo que mexe no que o dono recebe e recusado")
    func extensionTampering() throws {
        // A montagem campo a campo da a mesma extensao do SDK.
        #expect(try Self.extensionWith() == (try Self.solo()).extensionData)
        try Self.soloWith(try Self.extensionWith()).checkSolo(owner: Self.owner)

        let feeReceiver = OneInchProtocol.protocolFeeReceiver(.ethereum)!
        let data = Self.fee.amountGetterData
        func post(flag: UInt8 = 1, integrator: [UInt8] = [UInt8](repeating: 0, count: 20), feeTo: [UInt8]? = nil,
                  receiver: [UInt8] = Self.owner.bytes, terms: [UInt8]? = nil, tail: [UInt8] = []) -> [UInt8] {
            OneInchProtocol.feeTaker.bytes + [flag] + integrator + (feeTo ?? feeReceiver.bytes) + receiver + (terms ?? data) + tail
        }
        var higherFee = data
        higherFee[4] = higherFee[4] &+ 10
        var otherWhitelist = data
        otherWhitelist[data.count - 1] ^= 0xFF
        var integratorFee = data
        integratorFee[1] = 10
        let stranger = T.address("0x00000000000000000000000000000000000000aa")
        var overCap = data
        overCap[3] = 0x03
        overCap[4] = 0xF2 // 1010 = 101 bps

        // A compra repassada a outro: a extensao e da forma certa, mas o recebedor final nao e o dono.
        #expect(throws: OneInchError.receiverNotOwner) { try Self.soloWith(try Self.extensionWith(post: post(receiver: Self.other.bytes))).checkSolo(owner: Self.owner) }
        let refused: [(String, [UInt8])] = [
            // Sem a bandeira do recebedor proprio: o contrato mandaria ao maker, mas a forma nao e a nossa.
            ("bandeira", try Self.extensionWith(post: post(flag: 0))),
            // Taxa maior na pos-interacao do que no AmountGetter: o dono receberia menos que o takingAmount.
            ("taxa diferente", try Self.extensionWith(post: post(terms: higherFee))),
            // Whitelist diferente entre os dois: quem esta numa e nao na outra pagaria menos e tiraria do dono.
            ("whitelist diferente", try Self.extensionWith(post: post(terms: otherWhitelist))),
            ("getter diferente do taking", try Self.extensionWith(takingGetter: OneInchProtocol.feeTaker.bytes + higherFee)),
            // Chamada extra depois do repasse, e getter externo no fim dos dados do AmountGetter.
            ("chamada extra", try Self.extensionWith(post: post(tail: stranger.bytes + [1, 2]))),
            ("getter externo", try Self.extensionWith(getter: OneInchProtocol.feeTaker.bytes + data + stranger.bytes)),
            // Outro contrato no lugar da FeeTaker, nos getters ou na pos-interacao.
            ("outro contrato", try Self.extensionWith(getter: stranger.bytes + data, post: stranger.bytes + Array(post().dropFirst(20)))),
            ("outra pos-interacao", try Self.extensionWith(post: stranger.bytes + Array(post().dropFirst(20)))),
            // Taxa a outro recebedor, taxa de integrador, taxa acima do teto.
            ("recebedor da taxa", try Self.extensionWith(post: post(feeTo: stranger.bytes))),
            ("integrador", try Self.extensionWith(getter: OneInchProtocol.feeTaker.bytes + integratorFee, post: post(integrator: stranger.bytes, terms: integratorFee))),
            ("acima do teto", try Self.extensionWith(getter: OneInchProtocol.feeTaker.bytes + overCap, post: post(terms: overCap))),
            // Permit, pre-interacao e customData.
            ("permit", try Self.extensionWith(permit: Self.weth.contract.bytes + [1])),
            ("pre-interacao", try Self.extensionWith(pre: stranger.bytes)),
            ("customData", try Self.extensionWith(custom: [0xAA])),
            // Qualquer predicado: o livro publico recusa, e a Escalibur nunca grava um.
            ("predicado", try Self.extensionWith(predicate: try Self.oldPredicate())),
            ("predicado curto", try Self.extensionWith(predicate: [0x01])),
        ]
        for (name, ext) in refused {
            #expect(OneInchProtocol.parseFeeExtension(ext, chain: .ethereum) == nil, "\(name)")
            #expect(throws: OneInchError.invalidExtension, "\(name)") { try Self.soloWith(ext).checkSolo(owner: Self.owner) }
        }
        // O salt sem a extensao certa (os 160 bits de baixo de outra).
        let good = try Self.solo()
        let cheaper = try OneInchProtocol.feeExtension(chain: .ethereum, receiver: Self.owner,
                                                       terms: try OneInchFeeTerms(feeBps: 20, whitelistDiscountPercent: 0, whitelist: []))
        let swapped = OneInchOrder(chain: .ethereum, salt: good.salt, maker: Self.owner, receiver: good.receiver, makerAsset: good.makerAsset,
                                   takerAsset: good.takerAsset, makingAmount: good.makingAmount, takingAmount: good.takingAmount,
                                   makerTraits: good.makerTraits, extensionData: cheaper)
        #expect(throws: OneInchError.invalidExtension) { try swapped.checkSolo(owner: Self.owner) }
    }

    @Test("Conferencia de uma ordem listada: recebedor, traits e predicado fora da forma sao recusados")
    func checkCatchesTampering() throws {
        let good = try Self.solo()
        func copy(receiver: EVMAddress? = nil, traits: BigUInt? = nil, ext: [UInt8]? = nil) -> OneInchOrder {
            OneInchOrder(chain: good.chain, salt: good.salt, maker: good.maker, receiver: receiver ?? good.receiver,
                         makerAsset: good.makerAsset, takerAsset: good.takerAsset, makingAmount: good.makingAmount,
                         takingAmount: good.takingAmount, makerTraits: traits ?? good.makerTraits, extensionData: ext ?? good.extensionData)
        }
        // O recebedor da ordem tem de ser a FeeTaker: nem o dono direto (a forma antiga), nem outro.
        #expect(throws: OneInchError.receiverNotOwner) { try copy(receiver: Self.owner).checkSolo(owner: Self.owner) }
        #expect(throws: OneInchError.receiverNotOwner) { try copy(receiver: Self.other).checkSolo(owner: Self.owner) }
        #expect(throws: OneInchError.unexpectedTraits) { try copy(traits: good.makerTraits - OneInchProtocol.bit(255)).checkSolo(owner: Self.owner) }
        // pre-interacao (bit 252), sem a pos-interacao (bit 251), allowedSender (bits 0-79), desembrulhar (247)
        for traits in [good.makerTraits + OneInchProtocol.bit(252), good.makerTraits - OneInchProtocol.bit(251),
                       good.makerTraits + BigUInt(1), good.makerTraits + OneInchProtocol.bit(247)] {
            #expect(throws: OneInchError.unexpectedTraits) { try copy(traits: traits).checkSolo(owner: Self.owner) }
        }
        // A extensao com predicado no lugar da certa (o salt nao bate) e a do dono de outra ordem.
        #expect(throws: OneInchError.invalidExtension) { try copy(ext: try Self.extensionWith(predicate: try Self.oldPredicate())).checkSolo(owner: Self.owner) }
        #expect(throws: OneInchError.receiverNotOwner) { try good.checkSolo(owner: Self.other) }
    }

    @Test("A regra EIP-712 so deixa assinar a forma nova, com a FeeTaker de recebedor")
    func signingRule() throws {
        let account = try T.account(T.testKey)
        let owner = account.address
        let intent = try CoWLimitOrderIntent(owner: owner, sell: .token(Self.weth), buy: .token(Self.usdc), sellAmount: 1_000_000,
                                             buyAmount: 3_500, validFor: 86_400)
        let order = try OneInchOrder(solo: intent, sellToken: Self.weth.contract, buyToken: Self.usdc.contract, validTo: Self.validTo,
                                     nonce: Self.nonce, fee: Self.fee)
        _ = try EIP712ValidatedMessage(order.typedData(), chain: .ethereum, account: account, allowlist: [OneInchProtocol.orderRule(order: order)])
        // A forma antiga (recebedor = dono, sem extensao) e uma com a compra para outro: a regra recusa as duas.
        let old = OneInchOrder(chain: .ethereum, salt: order.salt, maker: owner, receiver: owner, makerAsset: order.makerAsset,
                               takerAsset: order.takerAsset, makingAmount: order.makingAmount, takingAmount: order.takingAmount,
                               makerTraits: order.makerTraits, extensionData: [])
        #expect(throws: (any Error).self) {
            try EIP712ValidatedMessage(old.typedData(), chain: .ethereum, account: account, allowlist: [OneInchProtocol.orderRule(order: old)])
        }
        let elsewhere = try OneInchProtocol.feeExtension(chain: .ethereum, receiver: Self.other, terms: Self.fee)
        let diverted = OneInchOrder(chain: .ethereum, salt: OneInchProtocol.salt(extension: elsewhere, seed: [1]), maker: owner,
                                    receiver: OneInchProtocol.feeTaker, makerAsset: order.makerAsset, takerAsset: order.takerAsset,
                                    makingAmount: order.makingAmount, takingAmount: order.takingAmount, makerTraits: order.makerTraits,
                                    extensionData: elsewhere)
        #expect(throws: (any Error).self) {
            try EIP712ValidatedMessage(diverted.typedData(), chain: .ethereum, account: account, allowlist: [OneInchProtocol.orderRule(order: diverted)])
        }
    }

    // MARK: A conta do contrato

    /// AmountGetterWithFee e FeeTaker._getFeeAmounts, em BigUInt: o que quem executa paga e o que o dono recebe, para quem esta
    /// ou nao na whitelist (o mesmo numerador nos dois lados, porque a extensao conferida tem os mesmos termos nos dois).
    static func contract(making: BigUInt, taking: BigUInt, resolverFee: Int, numerator: Int, whitelisted: Bool)
        -> (takerPays: BigUInt, makerGets: BigUInt, getMaking: (BigUInt) -> BigUInt) {
        let fee = BigUInt(whitelisted ? resolverFee * numerator / 100 : resolverFee)
        let base = BigUInt(100_000)
        func ceilDiv(_ a: BigUInt, _ b: BigUInt) -> BigUInt { let (q, r) = a.quotientAndRemainder(dividingBy: b); return r.isZero ? q : q + 1 }
        // isMakingAmount (o caminho normal com a ordem inteira): takingAmount = ceil(ceil(T x M / M) x (1e5 + f) / 1e5).
        let takerPays = ceilDiv(ceilDiv(taking * making, making) * (base + fee), base)
        func gets(_ paid: BigUInt) -> BigUInt { paid - paid * fee / (base + fee) }
        // O outro caminho: o executor diz quanto paga; makingAmount = floor(floor(M x t / T) x 1e5 / (1e5 + f)), que tem de dar M.
        let getMaking: (BigUInt) -> BigUInt = { paid in making * paid / taking * base / (base + fee) }
        return (takerPays, gets(takerPays), { getMaking($0) })
    }

    @Test("A conta do contrato: o dono recebe sempre no minimo o takingAmount; a taxa e de quem executa, por cima")
    func makerNeverGetsLess() throws {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<400 {
            let making = BigUInt(UInt64.random(in: 1...UInt64(1) << 60, using: &generator))
            let taking = BigUInt(UInt64.random(in: 1...UInt64(1) << 60, using: &generator))
            let resolverFee = [10, 300, 1000, Int.random(in: 1...65_535, using: &generator)].randomElement(using: &generator)!
            let numerator = Int.random(in: 0...100, using: &generator)
            for whitelisted in [false, true] {
                let math = Self.contract(making: making, taking: taking, resolverFee: resolverFee, numerator: numerator, whitelisted: whitelisted)
                #expect(math.makerGets >= taking)
                #expect(math.takerPays >= taking)
                // Pagando o que o getter pede (ou mais), o dono recebe no minimo o takingAmount; um a menos nao preenche a ordem
                // inteira (o contrato recusa preenchimento parcial).
                for extra in [BigUInt(0), 1, 7] {
                    let paid = math.takerPays + extra
                    if math.getMaking(paid) == making {
                        let fee = BigUInt(whitelisted ? resolverFee * numerator / 100 : resolverFee)
                        #expect(paid - paid * fee / (BigUInt(100_000) + fee) >= taking)
                    }
                }
                if math.takerPays > 1 { #expect(math.getMaking(math.takerPays - 1) < making) }
            }
        }
        // O vetor do SDK: 3500 USDC pedidos, 30 bps: quem executa paga 3510,5 e a taxa e 10,5; o dono recebe os 3500.
        let sdk = Self.contract(making: BigUInt(decimal: "1000000000000000000")!, taking: 3_500_000_000, resolverFee: 300, numerator: 100, whitelisted: false)
        #expect(sdk.takerPays == 3_510_500_000 && sdk.makerGets == 3_500_000_000)
        #expect(Self.fee.takerPays(3_500_000_000) == 3_510_500_000)
    }
}
