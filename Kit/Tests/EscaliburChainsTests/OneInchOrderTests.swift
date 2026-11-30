import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// Ordem limite pela 1inch (Limit Order Protocol v4), sempre irma de uma ordem da CoW. O vetor vem do
/// SDK oficial (@1inch/limit-order-sdk 5.x, ExtensionBuilder().withPredicate e LimitOrder.getOrderHash),
/// gerado em 29/11/2026 com as mesmas entradas: predicado, extensao, salt, makerTraits e hash iguais.
@Suite("Troca: ordem limite pela 1inch, irma da CoW", .oneInchOn)
struct OneInchOrderTests {
    typealias T = EVMTestSupport

    static let owner = T.address("0x70997970C51812dc3A010C7d01b50e0d17dc79C8")
    static let validTo: UInt32 = 1_767_225_600
    static let uid: [UInt8] = [UInt8](repeating: 0x11, count: 32) + owner.bytes + [0x69, 0x55, 0xb9, 0x00]

    static let expectedPredicate = "6fe7b0ba000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000400000000000000000000000000000000000000000000000000000000000000104bf15fcd80000000000000000000000009008d19f58aabd9ed0d60971565aa8510560ab41000000000000000000000000000000000000000000000000000000000000004000000000000000000000000000000000000000000000000000000000000000842479fb6e00000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000000038111111111111111111111111111111111111111111111111111111111111111170997970c51812dc3a010c7d01b50e0d17dc79c86955b90000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"
    static let expectedHeader = "0000018400000184000001840000018400000000000000000000000000000000"
    static let expectedSalt = "63951838767271851789988926178571381138450574465136183838908476056622086802114"
    static let expectedTraits = "58800670315824630488532140824724328206745312364444180429606385461946493173760"
    static let expectedHash = "0d8a21b5c05518615c74af2a61dd4c63fbb48c5bf1b26f8fac5d3b8ae298771a"

    static func cow(partial: Bool = false, receiver: EVMAddress = owner) -> CoWOrder {
        CoWOrder(chain: .ethereum, sellToken: T.address("0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"),
                 buyToken: T.address("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"), receiver: receiver,
                 sellAmount: BigUInt(decimal: "1000000000000000000")!, buyAmount: BigUInt(decimal: "3500000000")!,
                 validTo: validTo, appData: [UInt8](repeating: 0, count: 32), partiallyFillable: partial)
    }

    @Test("Tipo e dominio iguais ao contrato")
    func typeAndDomain() throws {
        #expect(Hash.keccak256(Array(OneInchProtocol.orderEncodedType.utf8)).count == 32)
        #expect(OneInchProtocol.domainName == "1inch Aggregation Router")
        #expect(OneInchProtocol.domainVersion == "6")
        #expect(OneInchProtocol.router.checksummed == "0x111111125421cA6dc452d289314280a0f8842A65")
    }

    @Test("Predicado, extensao, salt, makerTraits e hash iguais aos do SDK oficial")
    func matchesOfficialSDK() throws {
        let predicate = try OneInchProtocol.cowNotFilledPredicate(cowUID: Self.uid)
        #expect(Hex.encode(predicate) == Self.expectedPredicate)
        let ext = try OneInchProtocol.predicateExtension(predicate: predicate)
        #expect(Hex.encode(Array(ext.prefix(32))) == Self.expectedHeader)
        #expect(OneInchProtocol.predicate(ofExtension: ext) == predicate)

        let order = try OneInchOrder(sibling: Self.cow(), cowUID: Self.uid, owner: Self.owner, nonce: 5)
        #expect(order.salt.decimalString == Self.expectedSalt)
        #expect(order.makerTraits.decimalString == Self.expectedTraits)
        #expect(Hex.encode(try order.orderHash()) == Self.expectedHash)
        #expect(OneInchProtocol.expiration(ofTraits: order.makerTraits) == UInt64(Self.validTo))
        #expect(OneInchProtocol.nonce(ofTraits: order.makerTraits) == 5)
        try order.check(owner: Self.owner, cowUID: Self.uid)
    }

    @Test("Recusa: outro recebedor, UID de outro dono, rede sem a 1inch")
    func refusals() throws {
        let other = T.address("0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC")
        #expect(throws: OneInchError.receiverNotOwner) {
            try OneInchOrder(sibling: Self.cow(receiver: other), cowUID: Self.uid, owner: Self.owner, nonce: 0)
        }
        // CoW parcial e aceita: um preenchimento dela, mesmo parcial, invalida a irma pelo predicado.
        _ = try OneInchOrder(sibling: Self.cow(partial: true), cowUID: Self.uid, owner: Self.owner, nonce: 0)
        let foreignUID = [UInt8](repeating: 0x11, count: 32) + other.bytes + [0x69, 0x55, 0xb9, 0x00]
        #expect(throws: OneInchError.receiverNotOwner) {
            try OneInchOrder(sibling: Self.cow(), cowUID: foreignUID, owner: Self.owner, nonce: 0)
        }
        #expect(!OneInchProtocol.supports(.optimism))
        #expect(OneInchProtocol.supportsDual(.ethereum))
    }

    @Test("Conferencia de uma ordem listada: tudo que foge da forma e recusado")
    func checkCatchesTampering() throws {
        let good = try OneInchOrder(sibling: Self.cow(), cowUID: Self.uid, owner: Self.owner, nonce: 5)
        func copy(receiver: EVMAddress? = nil, traits: BigUInt? = nil, ext: [UInt8]? = nil) -> OneInchOrder {
            OneInchOrder(chain: good.chain, salt: good.salt, maker: good.maker, receiver: receiver ?? good.receiver,
                         makerAsset: good.makerAsset, takerAsset: good.takerAsset, makingAmount: good.makingAmount,
                         takingAmount: good.takingAmount, makerTraits: traits ?? good.makerTraits, extensionData: ext ?? good.extensionData)
        }
        let other = T.address("0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC")
        #expect(throws: OneInchError.receiverNotOwner) { try copy(receiver: other).check(owner: Self.owner, cowUID: Self.uid) }
        // parcial permitido (sem o bit 255)
        #expect(throws: OneInchError.unexpectedTraits) {
            try copy(traits: good.makerTraits - OneInchProtocol.bit(255)).check(owner: Self.owner, cowUID: Self.uid)
        }
        // pos-interacao (bit 251): chamada arbitraria no preenchimento
        #expect(throws: OneInchError.unexpectedTraits) {
            try copy(traits: good.makerTraits + OneInchProtocol.bit(251)).check(owner: Self.owner, cowUID: Self.uid)
        }
        // allowedSender preenchido (bits 0-79)
        #expect(throws: OneInchError.unexpectedTraits) {
            try copy(traits: good.makerTraits + BigUInt(1)).check(owner: Self.owner, cowUID: Self.uid)
        }
        // extensao com predicado de outra ordem
        let otherUID = [UInt8](repeating: 0x22, count: 32) + Self.owner.bytes + [0x69, 0x55, 0xb9, 0x00]
        let wrongExt = try OneInchProtocol.predicateExtension(predicate: OneInchProtocol.cowNotFilledPredicate(cowUID: otherUID))
        #expect(throws: OneInchError.invalidExtension) { try copy(ext: wrongExt).check(owner: Self.owner, cowUID: Self.uid) }
    }
}
