import EscaliburCore
import Foundation

// Ordens limite pelo 1inch Limit Order Protocol v4 (decisao do dono, 29/11/2026: a ordem limite
// pode ir na 1inch, na CoW ou nas duas; "a que executar primeiro, leva"). A 1inch reage no mesmo
// bloco do pico: qualquer executor preenche a ordem assinada assim que o preco passa do alvo.
//
// A ordem nasce aqui, localmente, como a da CoW: os valores vem do preco que o dono digitou,
// nunca da API. A API da 1inch so recebe a ordem assinada para os executores verem.
//
// Fontes, conferidas em 29/11/2026:
// - 1inch/limit-order-protocol (tag 4.3.4), contracts/OrderLib.sol: o tipo `Order(uint256 salt,
//   address maker,address receiver,address makerAsset,address takerAsset,uint256 makingAmount,
//   uint256 takingAmount,uint256 makerTraits)`; com extensao, os 160 bits de baixo do `salt` tem
//   de ser os 160 bits de baixo de keccak(extension) (`isValidExtension`);
// - contracts/libraries/MakerTraitsLib.sol: bit 255 sem preenchimento parcial, 254 varios
//   preenchimentos, 249 tem extensao; `allowedSender` nos 80 bits de baixo, expiracao (40 bits)
//   a partir do bit 80, nonce ou epoca (40 bits) a partir do 120, serie (40 bits) a partir do 160;
// - contracts/libraries/ExtensionLib.sol e OffsetsLib.sol: a extensao comeca com 32 bytes de
//   fins cumulativos (uint32 por campo, o campo i nos bits 32*i), na ordem MakerAssetSuffix,
//   TakerAssetSuffix, MakingAmountData, TakingAmountData, Predicate, MakerPermit,
//   PreInteractionData, PostInteractionData; depois os campos colados;
// - contracts/helpers/PredicateHelper.sol: `eq(uint256 value, bytes data)` e
//   `arbitraryStaticCall(address target, bytes data)`, chamados no proprio contrato;
//   OrderMixin.sol confere o predicado antes de preencher (`PredicateIsNotTrue`);
// - `eip712Domain()` do AggregationRouterV6 0x111111125421cA6dc452d289314280a0f8842A65,
//   lido em 29/11/2026 na Ethereum, Arbitrum, Base, Polygon, Avalanche, BNB e Linea: nome
//   "1inch Aggregation Router", versao "6", o chainId de cada rede. Na Plasma o endereco nao tem
//   contrato: nada de 1inch la.
// - api.1inch.dev/orderbook/v4.0 responde 401 sem chave (a chave fica fora do app).

public enum OneInchProtocol {
    /// AggregationRouterV6, que contem o Limit Order Protocol v4. Mesmo endereco nas redes abaixo.
    public static let router = TradeAllowlist.address("111111125421ca6dc452d289314280a0f8842a65")
    public static let domainName = "1inch Aggregation Router"
    public static let domainVersion = "6"

    /// Onde o contrato existe e o dominio foi conferido. A ordem dupla (CoW + 1inch) so nas que as
    /// duas tem: todas estas tem a CoW tambem.
    static let networks: Set<UInt64> = [1, 42161, 8453, 137, 43114, 56, 59144]

    public static let orderEncodedType =
        "Order(uint256 salt,address maker,address receiver,address makerAsset,address takerAsset,uint256 makingAmount,uint256 takingAmount,uint256 makerTraits)"

    // MakerTraitsLib
    static func bit(_ n: Int) -> BigUInt { BigUInt.power(of: 2, n) }
    static let noPartialFillsFlag = bit(255)
    static let hasExtensionFlag = bit(249)
    static let expirationOffset = 80
    static let nonceOrEpochOffset = 120
    static let field40Limit = bit(40)
    /// Os `n` bits de baixo de `value`.
    static func low(_ value: BigUInt, bits: Int) -> BigUInt { value % bit(bits) }
    /// O campo de `width` bits a partir do bit `offset`.
    static func field(_ value: BigUInt, offset: Int, width: Int) -> BigUInt { (value / bit(offset)) % bit(width) }

    static let eqFunction = try! ABIFunction("eq(uint256,bytes)")
    static let arbitraryStaticCallFunction = try! ABIFunction("arbitraryStaticCall(address,bytes)")
    static let filledAmountFunction = try! ABIFunction("filledAmount(bytes)")

    /// A 1inch inteira, ligada ou nao, decidida na compilacao. Desligada desde 29/11/2026, ate as ordens levarem a extensao
    /// FeeTaker da 1inch, que o livro de ordens exige: sem ela, a API recusa toda ordem que o app monta (HTTP 400 INVALID_FEE;
    /// o teste ao vivo e Kit/Tests/EscaliburNetworkTests/OneInchLiveTests.swift). Desligada, `supports` e `supportsDual` dizem
    /// nao em toda rede: a escolha do livro some, "Renovar todas" oferece so a CoW, o motor recusa a ordem fora da CoW, a fria
    /// nunca monta o registro 13 e nenhum pedido sai para api.1inch.com. O codigo fica, para religar.
    public static let enabled = false

    /// So para os testes: a logica da 1inch segue testada com o interruptor desligado (`$enabledForTesting.withValue(true)`,
    /// o traco `.oneInchOn` das suites da 1inch). Fora de um teste vale sempre `enabled`.
    @TaskLocal static var enabledForTesting: Bool = enabled

    public static func supports(_ chain: Chain) -> Bool {
        guard enabledForTesting else { return false }
        guard chain.family == .evm, let id = chain.evmChainID else { return false }
        return networks.contains(id)
    }

    /// As duas juntas: a rede tem a 1inch e a CoW. Desligada (`enabled`), nunca.
    public static func supportsDual(_ chain: Chain) -> Bool {
        supports(chain) && CoWProtocol.supports(chain)
    }

    /// O predicado que amarra a ordem da 1inch a uma ordem irma da CoW: "so vale enquanto a
    /// CoW nao preencheu nada dessa ordem" (`GPv2Settlement.filledAmount(uid) == 0`, conferido
    /// na rede pelo proprio contrato da 1inch no momento do preenchimento). Se a CoW executar
    /// primeiro, ou se o dono cancelar a da CoW na rede (o cancelamento grava o maximo em
    /// `filledAmount`), a da 1inch deixa de valer sozinha, sem gas e sem o app.
    public static func cowNotFilledPredicate(cowUID uid: [UInt8]) throws -> [UInt8] {
        guard uid.count == CoWProtocol.uidLength else { throw OneInchError.invalidSiblingUID }
        let filled = try filledAmountFunction.encodeCall([.bytes(uid)])
        let staticCall = try arbitraryStaticCallFunction.encodeCall([.address(CoWProtocol.settlement), .bytes(filled)])
        return try eqFunction.encodeCall([.uint(0), .bytes(staticCall)])
    }

    /// A extensao com so o predicado (ExtensionLib): 32 bytes de fins cumulativos, o do campo 4
    /// (Predicate) e os seguintes iguais ao tamanho do predicado, os anteriores zero.
    public static func predicateExtension(predicate: [UInt8]) throws -> [UInt8] {
        guard !predicate.isEmpty, predicate.count <= Int(UInt32.max) else { throw OneInchError.invalidExtension }
        let end = BigUInt(predicate.count)
        var offsets = BigUInt(0)
        for field in 4...7 { offsets = offsets + end.shiftedLeft(by: 32 * field) }
        guard let header = offsets.bigEndianBytes(padTo: 32) else { throw OneInchError.invalidExtension }
        return header + predicate
    }

    /// O predicado de volta a partir da extensao, conferindo que ela so tem o predicado.
    public static func predicate(ofExtension ext: [UInt8]) -> [UInt8]? {
        guard ext.count > 32 else { return nil }
        let offsets = BigUInt(bigEndian: ext.prefix(32))
        func end(_ index: Int) -> BigUInt { field(offsets, offset: 32 * index, width: 32) }
        let length = ext.count - 32
        guard (0...3).allSatisfy({ end($0) == 0 }), (4...7).allSatisfy({ end($0) == BigUInt(length) }) else { return nil }
        return Array(ext.dropFirst(32))
    }

    /// O UID da irma da CoW de volta a partir da extensao: le o UID na posicao do predicado e so o
    /// aceita se o predicado refeito com ele for byte a byte o da extensao.
    public static func cowUID(ofExtension ext: [UInt8]) -> [UInt8]? {
        guard let predicate = predicate(ofExtension: ext), predicate.count >= uidOffset + CoWProtocol.uidLength else { return nil }
        let uid = Array(predicate[uidOffset..<(uidOffset + CoWProtocol.uidLength)])
        guard (try? cowNotFilledPredicate(cowUID: uid)) == predicate else { return nil }
        return uid
    }

    /// Onde o UID fica no predicado: eq (4 + 3x32), arbitraryStaticCall (4 + 3x32), filledAmount (4 + 2x32).
    static let uidOffset = 4 + 96 + 4 + 96 + 4 + 64

    /// O `salt`: os 160 bits de baixo sao os de keccak(extensao), como o contrato exige; os 96 de
    /// cima vem do UID da ordem irma (sem sorteio: o UID ja e unico, e a mesma ordem refeita da o
    /// mesmo salt, o que deixa o app conferir o que a API devolve).
    public static func salt(extension ext: [UInt8], cowUID uid: [UInt8]) -> BigUInt {
        let lowBits = low(BigUInt(bigEndian: Hash.keccak256(ext)), bits: 160)
        let high = BigUInt(bigEndian: Hash.keccak256(Array("escalibur-1inch-salt".utf8) + uid).prefix(12))
        return high.shiftedLeft(by: 160) + lowBits
    }

    /// `makerTraits` de uma ordem de um preenchimento so, inteira (sem parcial), com extensao,
    /// prazo e o nonce da invalidacao por bits (sem `allowMultipleFills`, o contrato usa o
    /// invalidador por bits: `bitsInvalidateForOrder` invalida 256 nonces de uma vez, o que serve
    /// ao "Renovar todas").
    public static func makerTraits(expiration: UInt64, nonce: UInt64) throws -> BigUInt {
        guard expiration > 0, BigUInt(expiration) < field40Limit, BigUInt(nonce) < field40Limit else { throw OneInchError.invalidTraits }
        return noPartialFillsFlag + hasExtensionFlag
            + BigUInt(expiration).shiftedLeft(by: expirationOffset)
            + BigUInt(nonce).shiftedLeft(by: nonceOrEpochOffset)
    }

    public static func expiration(ofTraits traits: BigUInt) -> UInt64 {
        UInt64(field(traits, offset: expirationOffset, width: 40).decimalString) ?? 0
    }

    public static func nonce(ofTraits traits: BigUInt) -> UInt64 {
        UInt64(field(traits, offset: nonceOrEpochOffset, width: 40).decimalString) ?? 0
    }
}

public enum OneInchError: Error, Equatable, Sendable {
    case unsupportedChain
    case invalidSiblingUID
    case invalidExtension
    case invalidTraits
    case receiverNotOwner
    case partialFillsNotAllowed
    case unexpectedTraits
}

/// Uma ordem da 1inch (IOrderMixin.Order), sempre com a extensao do predicado da ordem irma da CoW.
public struct OneInchOrder: Sendable, Equatable {
    public let chain: Chain
    public let salt: BigUInt
    public let maker: EVMAddress
    public let receiver: EVMAddress
    public let makerAsset: EVMAddress
    public let takerAsset: EVMAddress
    public let makingAmount: BigUInt
    public let takingAmount: BigUInt
    public let makerTraits: BigUInt
    public let extensionData: [UInt8]

    /// A irma da ordem da CoW: mesmos tokens, mesmos valores, mesmo dono, recebe o proprio dono,
    /// vence junto, e so vale enquanto a da CoW nao executou.
    public init(sibling cow: CoWOrder, cowUID: [UInt8], owner: EVMAddress, nonce: UInt64) throws {
        guard OneInchProtocol.supportsDual(cow.chain) else { throw OneInchError.unsupportedChain }
        guard cow.receiver == owner, CoWProtocol.owner(ofUID: cowUID) == owner else { throw OneInchError.receiverNotOwner }
        // A da CoW pode ser parcial: qualquer preenchimento dela, ate parte, ja mata esta pelo
        // predicado, e esta (inteira, de uma vez) leva o saldo todo, sem sobra para a CoW.
        let ext = try OneInchProtocol.predicateExtension(predicate: OneInchProtocol.cowNotFilledPredicate(cowUID: cowUID))
        chain = cow.chain
        salt = OneInchProtocol.salt(extension: ext, cowUID: cowUID)
        maker = owner
        receiver = owner
        makerAsset = cow.sellToken
        takerAsset = cow.buyToken
        makingAmount = cow.sellAmount
        takingAmount = cow.buyAmount
        makerTraits = try OneInchProtocol.makerTraits(expiration: UInt64(cow.validTo), nonce: nonce)
        extensionData = ext
    }

    /// Uma ordem lida de volta (da API). Nada garante que seja da Escalibur: passe por `check` ou
    /// `checkSolo` antes de mostrar ou confiar.
    public init(chain: Chain, salt: BigUInt, maker: EVMAddress, receiver: EVMAddress, makerAsset: EVMAddress, takerAsset: EVMAddress,
         makingAmount: BigUInt, takingAmount: BigUInt, makerTraits: BigUInt, extensionData: [UInt8]) {
        self.chain = chain
        self.salt = salt
        self.maker = maker
        self.receiver = receiver
        self.makerAsset = makerAsset
        self.takerAsset = takerAsset
        self.makingAmount = makingAmount
        self.takingAmount = takingAmount
        self.makerTraits = makerTraits
        self.extensionData = extensionData
    }

    static let orderFields: [EIP712TypedData.Field] = [
        .init(name: "salt", type: "uint256"),
        .init(name: "maker", type: "address"),
        .init(name: "receiver", type: "address"),
        .init(name: "makerAsset", type: "address"),
        .init(name: "takerAsset", type: "address"),
        .init(name: "makingAmount", type: "uint256"),
        .init(name: "takingAmount", type: "uint256"),
        .init(name: "makerTraits", type: "uint256"),
    ]

    static func domain(_ chain: Chain) -> [String: EIP712Value] {
        [
            "name": .string(OneInchProtocol.domainName),
            "version": .string(OneInchProtocol.domainVersion),
            "chainId": .number(String(chain.evmChainID ?? 0)),
            "verifyingContract": .string(OneInchProtocol.router.checksummed),
        ]
    }

    public func typedData() throws -> EIP712TypedData {
        try EIP712TypedData(
            types: ["Order": Self.orderFields], primaryType: "Order", domain: Self.domain(chain),
            message: [
                "salt": .string(salt.decimalString),
                "maker": .string(maker.checksummed),
                "receiver": .string(receiver.checksummed),
                "makerAsset": .string(makerAsset.checksummed),
                "takerAsset": .string(takerAsset.checksummed),
                "makingAmount": .string(makingAmount.decimalString),
                "takingAmount": .string(takingAmount.decimalString),
                "makerTraits": .string(makerTraits.decimalString),
            ]
        )
    }

    /// O hash da ordem (OrderLib.hash): o digesto EIP-712 que o dono assina e que a API usa como id.
    public func orderHash() throws -> [UInt8] {
        try typedData().signingDigest()
    }

    /// A conferencia que vale antes de assinar e antes de confiar numa ordem listada: recebe o
    /// dono, um preenchimento so e inteiro, nada de interacao, permit ou embrulho, a extensao e
    /// so o predicado da CoW do proprio dono, e o `salt` bate com ela.
    public func check(owner: EVMAddress, cowUID: [UInt8]) throws {
        guard OneInchProtocol.supportsDual(chain) else { throw OneInchError.unsupportedChain }
        guard maker == owner, receiver == owner, CoWProtocol.owner(ofUID: cowUID) == owner else { throw OneInchError.receiverNotOwner }
        // Reconstroi os traits so com o que a Escalibur usa: qualquer outro bit (parcial, varios
        // preenchimentos, interacoes, permit2, embrulho, epoca, allowedSender) os faz diferentes.
        let expiration = OneInchProtocol.expiration(ofTraits: makerTraits)
        let nonce = OneInchProtocol.nonce(ofTraits: makerTraits)
        guard expiration > 0, (try? OneInchProtocol.makerTraits(expiration: expiration, nonce: nonce)) == makerTraits
        else { throw OneInchError.unexpectedTraits }
        guard let predicate = OneInchProtocol.predicate(ofExtension: extensionData),
              predicate == (try OneInchProtocol.cowNotFilledPredicate(cowUID: cowUID)),
              OneInchProtocol.low(salt, bits: 160) == OneInchProtocol.low(BigUInt(bigEndian: Hash.keccak256(extensionData)), bits: 160)
        else { throw OneInchError.invalidExtension }
    }
}
