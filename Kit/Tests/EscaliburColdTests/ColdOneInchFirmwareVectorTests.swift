import Foundation
import Testing
@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore

/// A ordem da 1inch na Escalibur Cold 2.13.1.6 (09/12/2026): o registro 13 que `ColdBatch.compactOneInch` monta e o que o
/// firmware le, e a ordem que o app espera de volta (`ColdBatch.rebuild`) tem o mesmo digesto que o aparelho assina.
///
/// Os vetores sao copiados do teste do firmware, sem mudar nenhum byte:
/// `core/tests/test_apps.ethereum.oneinch_order.py` do firmware da Escalibur Cold
/// (KIT_DUAL_RECORD, KIT_TRAITS, KIT_EXTENSION, KIT_SALT, KIT_HASH, KIT_SALT_AVAX, SOLO7_*, BASE_*, SDK_*), conferidos la
/// contra `core/src/apps/ethereum/oneinch_order.py` e `core/src/apps/pedido/lote.py` (`_confere_1inch`, `ordem_1inch`).
@Suite("Fria: a ordem da 1inch igual a do firmware 2.13.1.6, byte a byte", .oneInchOn)
struct ColdOneInchFirmwareVectorTests {
    static func address(_ hex: String) -> EVMAddress { EVMAddress(bytes: Hex.decode(hex)!)! }

    // Do teste do firmware.
    static let weth = address("c02aaa39b223fe8d0a0e5c4f27ead9083c756cc2")
    static let usdc = address("a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48")
    static let owner = address("73d0385f4d8e00c5e6504c6030f47bf6212736a8")
    static let valid: UInt64 = 0x6B36EC80
    static let kitDualRecord = "c02aaa39b223fe8d0a0e5c4f27ead9083c756cc2a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"
        + "00000000000000000000000000000000000000000000000014d1120d7b160000"
        + "000000000000000000000000000000000000000000000000000000010c388d00"
        + "006b36ec8001020304010000" + "012c6401" + "555d67e125f8769284ba"
    static let kitTraits = "8a00000000000000000000000102030400006b36ec8000000000000000000000"
    static let kitExtension = "000000ac0000004a0000004a0000004a0000004a000000250000000000000000"
        + "c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e000000012c6401555d67e125f8769284ba"
        + "c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e000000012c6401555d67e125f8769284ba"
        + "c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e01000000000000000000000000000000000000000090cbe4bdd538d6e9b379bff5fe72c3d67a521de5"
        + "73d0385f4d8e00c5e6504c6030f47bf6212736a8000000012c6401555d67e125f8769284ba"
    static let kitSalt = "50381b872d7a2d0efefefbe86696a9dfc6d8760f15f8e19d3ce88cb110fac87f"
    static let kitHash: [UInt64: String] = [
        1: "b31054060b6ada724aaad9db1741cd25cfeb2d8abd1c57e16f3c35df78531e76",
        42161: "84ac5d0852065921671afdf859f32d2fb83bcb58d76548159a1f2cb22712b9bd",
        43114: "951886137dd701c776b93651af775eb57c536ca6b9f81a8045f18ba10bb7dff2",
        59144: "78e4e537a9154cd3b197ea8ed4111cf827c864702e57a6c6a0886cba4aaada20",
    ]
    static let kitSaltAvax = "50381b872d7a2d0efefefbe8e5256f7247f533ac569bfcaf34c45df07bca96f9"
    static let solo7Traits = "8a00000000000000000000000000000700006b36ec8000000000000000000000"
    static let solo7Salt = "2f8889436734d191c05d27d06696a9dfc6d8760f15f8e19d3ce88cb110fac87f"
    static let solo7Hash = "e3bbacf3bace53f909db04ee5407d0c3513427c6740477c2afd8d35efa004801"
    static let baseHash = "36e57647334e176895daaeac9a6d506db5830d0df5901e20929f3b49cb4ae809"
    static let baseSalt = "d466fac371837f875b88f8c5152384677b74715700b8b7024eb75aebe1fe9882"
    static let sdkOwner = address("70997970c51812dc3a010c7d01b50e0d17dc79c8")
    static let sdkValidTo: UInt64 = 1_767_225_600
    static let sdkWhitelist = ["0b8a49d816cc709b6eadb09498030ae3416b66dc", "f0a12fefa78181a3749474db31d09524fa87b1f7",
                               "beef02961503351625926ea9a11ae13b29f5c555", "ad3b67bca8935cb510c8d18bd45f0b94f54a968f",
                               "f81377c3f03996fde219c90ed87a54c23dc480b3", "00000688768803bbd44095770895ad27ad6b0d95"]
    static let sdkFeeData = "000000012c6406b09498030ae3416b66dc74db31d09524fa87b1f76ea9a11ae13b29f5c555d18bd45f0b94f54a968f"
        + "c90ed87a54c23dc480b395770895ad27ad6b0d95"
    static let sdkExtension = "00000142000000ae000000ae000000ae000000ae000000570000000000000000"
        + "c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e" + sdkFeeData
        + "c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e" + sdkFeeData
        + "c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e01000000000000000000000000000000000000000090cbe4bdd538d6e9b379bff5fe72c3d67a521de5"
        + "70997970c51812dc3a010c7d01b50e0d17dc79c8" + sdkFeeData
    static let sdkSalt = "7318263073979888126285165481864566784036972677971314592683783928688839851938"
    static let sdkTraits = "62419173104490761595518734106251579182112561409001533485514456141485978943488"
    static let sdkHash = "5a81759225001f1e105d8272b0b66747c4ae5458847b14279e5efe3464ff773e"

    /// 30 bps (300 em 1e5), sem desconto (numerador 100), um endereco: o `FEE30` do firmware.
    static let fee30 = try! OneInchFeeTerms(feeBps: 30, whitelistDiscountPercent: 0, whitelist: [address("9c4dffb4f7e8217a8ac0555d67e125f8769284ba")])

    /// A ordem como o aparelho a monta (`oneinch_order.build`): os traits da Escalibur, a extensao FeeTaker com o dono como
    /// recebedor final e o salt da semente. A mesma conta de `ColdBatch.rebuild` e de `OneInchOrder(solo:)`.
    static func order(chain: Chain, owner: EVMAddress = owner, sell: EVMAddress = weth, buy: EVMAddress = usdc,
                      making: BigUInt = BigUInt(decimal: "1500000000000000000")!, taking: BigUInt = 4_500_000_000,
                      expiration: UInt64 = valid, slot: UInt64, fee: OneInchFeeTerms = fee30) throws -> OneInchOrder {
        let traits = try OneInchProtocol.makerTraits(expiration: expiration, nonce: OneInchNonces.nonce(slot: slot))
        let ext = try OneInchProtocol.feeExtension(chain: chain, receiver: owner, terms: fee)
        let seed = OneInchOrder.soloSeed(owner: owner, sellToken: sell, buyToken: buy, making: making, taking: taking, traits: traits)
        return OneInchOrder(chain: chain, salt: OneInchProtocol.salt(extension: ext, seed: seed), maker: owner,
                            receiver: OneInchProtocol.feeTaker, makerAsset: sell, takerAsset: buy, makingAmount: making,
                            takingAmount: taking, makerTraits: traits, extensionData: ext)
    }

    static func hex(_ value: BigUInt) -> String { Hex.encode(value.bigEndianBytes(padTo: 32)!) }

    @Test("Gemea do item 1 na Ethereum: o registro, os traits, a extensao, o salt e o hash do firmware")
    func twinOnEthereum() throws {
        let order = try Self.order(chain: .ethereum, slot: 0x01020304)
        let record = try ColdBatch.compactOneInch(order, siblingItem: 1)
        #expect(Hex.encode(record) == Self.kitDualRecord)
        #expect(record.count == 130)
        #expect(Self.hex(order.makerTraits) == Self.kitTraits)
        #expect(Hex.encode(order.extensionData) == Self.kitExtension)
        #expect(Self.hex(order.salt) == Self.kitSalt)
        #expect(Hex.encode(try order.orderHash()) == Self.kitHash[1])
        // O mesmo pela ordem que o app planeja (`OneInchOrder(solo:)`).
        let intent = try CoWLimitOrderIntent(owner: Self.owner, sell: .token(EVMToken(chain: .ethereum, contract: Self.weth, symbol: "WETH", decimals: 18)),
                                             buy: .token(EVMToken(chain: .ethereum, contract: Self.usdc, symbol: "USDC", decimals: 6)),
                                             sellAmount: BigUInt(decimal: "1500000000000000000")!, buyAmount: 4_500_000_000, validFor: 30 * 86_400)
        let planned = try OneInchOrder(solo: intent, sellToken: Self.weth, buyToken: Self.usdc, validTo: UInt32(Self.valid),
                                       nonce: OneInchNonces.nonce(slot: 0x01020304), fee: Self.fee30)
        #expect(Hex.encode(try planned.orderHash()) == Self.kitHash[1])
        // Sozinha (FF no byte da gemea), a mesma ordem: o byte da gemea nao muda nada assinado.
        let alone = try ColdBatch.compactOneInch(order, siblingItem: nil)
        #expect(Hex.encode(alone) == Self.kitDualRecord.replacingOccurrences(of: "01020304010000", with: "01020304ff0000"))
    }

    @Test("A mesma gemea na Arbitrum, na Avalanche e na Linea: o dominio da rede e quem recebe a taxa dela")
    func otherNetworks() throws {
        for (chain, id) in [(Chain.arbitrum, UInt64(42161)), (.avalanche, 43114), (.linea, 59144)] {
            let order = try Self.order(chain: chain, slot: 0x01020304)
            #expect(Hex.encode(try order.orderHash()) == Self.kitHash[id], "\(chain.name)")
            if id == 43114 { #expect(Self.hex(order.salt) == Self.kitSaltAvax) }
        }
    }

    @Test("Sozinha na faixa 7: o registro e a ordem do firmware")
    func soloSlot7() throws {
        let order = try Self.order(chain: .ethereum, slot: 7)
        let record = try ColdBatch.compactOneInch(order, siblingItem: nil)
        #expect(Hex.encode(record).hasSuffix("6b36ec8000000007ff0000" + "012c6401" + "555d67e125f8769284ba"))
        #expect(Self.hex(order.makerTraits) == Self.solo7Traits)
        #expect(Self.hex(order.salt) == Self.solo7Salt)
        #expect(Hex.encode(try order.orderHash()) == Self.solo7Hash)
    }

    @Test("Na Base, o teto de 1% com desconto 50 e sem whitelist: o registro de 120 bytes, o salt e o hash do firmware")
    func baseCeiling() throws {
        let fee = try OneInchFeeTerms(feeBps: 100, whitelistDiscountPercent: 50, whitelist: [])
        let order = try Self.order(chain: .base, sell: Self.usdc, buy: Self.weth, making: 100_000_000,
                                   taking: BigUInt(decimal: "40000000000000000")!, slot: 9, fee: fee)
        let record = try ColdBatch.compactOneInch(order, siblingItem: nil)
        #expect(record.count == 120)
        // O `rec(sell=USDC, buy=WETH, making=10**8, taking=4*10**16, slot=9, irma=0xFF, terms=fee(1000, 50, b""))` do firmware.
        #expect(Hex.encode(record) == "a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48c02aaa39b223fe8d0a0e5c4f27ead9083c756cc2"
            + "0000000000000000000000000000000000000000000000000000000005f5e100"
            + "000000000000000000000000000000000000000000000000008e1bc9bf040000"
            + "006b36ec8000000009ff0000" + "03e83200")
        #expect(Self.hex(order.salt) == Self.baseSalt)
        #expect(Hex.encode(try order.orderHash()) == Self.baseHash)
    }

    @Test("O vetor do SDK oficial que o firmware tambem confere: a extensao, o salt, os traits e o hash")
    func sdkVector() throws {
        let fee = try OneInchFeeTerms(feeBps: 30, whitelistDiscountPercent: 0, whitelist: Self.sdkWhitelist.map(Self.address))
        let order = try Self.order(chain: .ethereum, owner: Self.sdkOwner, making: BigUInt(decimal: "1000000000000000000")!,
                                   taking: 3_500_000_000, expiration: Self.sdkValidTo, slot: 0x01020304, fee: fee)
        #expect(Hex.encode(order.extensionData) == Self.sdkExtension)
        #expect(order.salt.decimalString == Self.sdkSalt)
        #expect(order.makerTraits.decimalString == Self.sdkTraits)
        #expect(Hex.encode(try order.orderHash()) == Self.sdkHash)
    }

    @Test("A volta: a mensagem do plano refeita como o aparelho (`ColdBatch.rebuild`) da o digesto que ele assina")
    func rebuildMatchesFirmwareDigest() throws {
        let account = try ColdEIP712OrderTests.conta(3)
        for (chain, slot) in [(Chain.ethereum, UInt64(0x01020304)), (.base, 9), (.arbitrum, 7)] {
            let order = try Self.order(chain: chain, owner: account.address, slot: slot)
            let message = try EIP712ValidatedMessage(order.typedData(), chain: chain, account: account,
                                                     allowlist: [OneInchProtocol.orderRule(order: order)])
            let rebuilt = try #require(ColdBatch.rebuild(message, owner: account.address, fee: Self.fee30, siblings: []))
            #expect(Hash.constantTimeEqual(try rebuilt.order.orderHash(), message.digest))
            #expect(rebuilt.order == order)
            // O que o registro leva basta ao aparelho para refazer a mesma ordem: os campos lidos de volta do registro.
            let record = try ColdBatch.compactOneInch(rebuilt.order, siblingItem: nil)
            #expect(Array(record[0..<20]) == order.makerAsset.bytes && Array(record[20..<40]) == order.takerAsset.bytes)
            #expect(BigUInt(bigEndian: Array(record[40..<72])) == order.makingAmount && BigUInt(bigEndian: Array(record[72..<104])) == order.takingAmount)
            #expect(record[104..<109].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } == Self.valid)
            #expect(record[109..<113].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } == slot)
        }
    }

    @Test("O aparelho que monta a 1inch: base 2.13.1 com o build 6 ou mais, e o lote v2; o resto fica so com a CoW")
    func firmwareGate() {
        #expect(ColdBatch.signsOneInch(base: "2.13.1", build: 6, batchVersion: 2))
        #expect(ColdBatch.signsOneInch(base: "2.13.1", build: 7, batchVersion: 2))
        #expect(!ColdBatch.signsOneInch(base: "2.13.1", build: 5, batchVersion: 2))
        #expect(!ColdBatch.signsOneInch(base: "2.13.1", build: nil, batchVersion: 2))
        #expect(!ColdBatch.signsOneInch(base: nil, build: 6, batchVersion: 2))
        #expect(!ColdBatch.signsOneInch(base: "2.13.2", build: 6, batchVersion: 2))
        #expect(!ColdBatch.signsOneInch(base: "2.13.1", build: 6, batchVersion: nil))
        #expect(!ColdBatch.signsOneInch(base: "2.13.1", build: 6, batchVersion: 1))
    }
}
