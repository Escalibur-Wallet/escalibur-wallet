import EscaliburCore
import Foundation

// Ordens limite pelo 1inch Limit Order Protocol v4 (decisao do dono, 29/11/2026: a ordem limite
// pode ir na 1inch, na CoW ou nas duas, como duas ordens independentes; se as duas executarem, o dono
// vende o dobro, e a revisao diz isso antes). A 1inch reage no mesmo bloco do pico: qualquer executor
// preenche a ordem assinada assim que o preco passa do alvo.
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
// - OrderMixin.sol confere o predicado da extensao antes de preencher (`PredicateIsNotTrue`). O livro
//   publico recusa toda ordem com predicado (29/11/2026), entao a Escalibur nunca grava um, e a leitura da
//   extensao (`parseFeeExtension`) recusa a que tiver;
// - `eip712Domain()` do AggregationRouterV6 0x111111125421cA6dc452d289314280a0f8842A65,
//   lido em 29/11/2026 na Ethereum, Arbitrum, Base, Polygon, Avalanche, BNB e Linea: nome
//   "1inch Aggregation Router", versao "6", o chainId de cada rede. Na Plasma o endereco nao tem
//   contrato: nada de 1inch la.
// - api.1inch.dev/orderbook/v4.0 responde 401 sem chave (a chave fica fora do app).
// - O livro publico da 1inch so aceita ordem com a extensao FeeTaker (teste ao vivo de 29/11/2026:
//   sem ela, HTTP 400 `INVALID_FEE`). A extensao e montada byte a byte como o SDK oficial
//   (@1inch/limit-order-sdk 5.4.4, `FeeTakerExtension.build` e `buildAmountGetterData`), conferida
//   com o contrato FeeTaker.sol e AmountGetterWithFee.sol (limit-order-protocol, master). O que ela faz
//   com o dinheiro e por que o dono recebe sempre o `takingAmount` inteiro: docs/ordem-dupla.md, "A taxa da 1inch".

public enum OneInchProtocol {
    /// AggregationRouterV6, que contem o Limit Order Protocol v4. Mesmo endereco nas redes abaixo.
    public static let router = TradeAllowlist.address("111111125421ca6dc452d289314280a0f8842a65")
    public static let domainName = "1inch Aggregation Router"
    public static let domainVersion = "6"

    /// Onde o contrato existe e o dominio foi conferido. A ordem nas duas (CoW + 1inch) so nas que as
    /// duas tem: todas estas tem a CoW tambem.
    static let networks: Set<UInt64> = [1, 42161, 8453, 137, 43114, 56, 59144]

    public static let orderEncodedType =
        "Order(uint256 salt,address maker,address receiver,address makerAsset,address takerAsset,uint256 makingAmount,uint256 takingAmount,uint256 makerTraits)"

    // MakerTraitsLib
    static func bit(_ n: Int) -> BigUInt { BigUInt.power(of: 2, n) }
    static let noPartialFillsFlag = bit(255)
    static let postInteractionFlag = bit(251)
    static let hasExtensionFlag = bit(249)
    static let expirationOffset = 80
    static let nonceOrEpochOffset = 120
    static let field40Limit = bit(40)
    /// Os `n` bits de baixo de `value`.
    static func low(_ value: BigUInt, bits: Int) -> BigUInt { value % bit(bits) }
    /// O campo de `width` bits a partir do bit `offset`.
    static func field(_ value: BigUInt, offset: Int, width: Int) -> BigUInt { (value / bit(offset)) % bit(width) }

    /// A 1inch inteira, ligada ou nao, decidida na compilacao. Ligada: as ordens levam a extensao FeeTaker que o livro da
    /// 1inch exige (o teste ao vivo e Kit/Tests/EscaliburNetworkTests/OneInchLiveTests.swift) e a ordem dupla e de duas gemeas
    /// sem predicado (docs/ordem-dupla.md). A Escalibur Cold segue so com a CoW ate o firmware assinar o formato novo.
    /// Desligada, `supports` e `supportsDual` dizem nao em toda rede: a escolha do livro some, "Renovar todas" oferece so a
    /// CoW, o motor recusa a ordem fora da CoW e nenhuma ordem nova sai para api.1inch.com. O caminho de uma ordem ja assinada
    /// usa `deployed`, para que desligar numa versao futura nao esconda nem deixe sem cancelamento uma ordem viva: conferir,
    /// ler a faixa, cancelar na rede, o vigia das ordens duplas, a lista de Ordens abertas (dos registros locais de cada ordem
    /// assinada, `OneInchOrderRecord`, e da lista da 1inch na conta que ja mandou ordem a ela nesta rede). Desligar de novo nao
    /// tira a chave da 1inch do pacote (tools/segredos.py, NO_APP) enquanto houver ordem assinada por uma versao publicada
    /// ainda no prazo (ate 365 dias).
    public static let enabled = true

    /// So para os testes: a logica da 1inch segue testada com o interruptor desligado (`$enabledForTesting.withValue(true)`,
    /// o traco `.oneInchOn` das suites da 1inch). Fora de um teste vale sempre `enabled`.
    @TaskLocal static var enabledForTesting: Bool = enabled

    /// Onde a Escalibur cria ordem nova na 1inch: `deployed` com o interruptor ligado.
    public static func supports(_ chain: Chain) -> Bool {
        enabledForTesting && deployed(chain)
    }

    /// Onde o contrato da 1inch existe e a forma da ordem foi conferida, sem interruptor nenhum: o caminho de
    /// uma ordem ja assinada (conferir, ler na rede, cancelar com `cancelOrders`) usa este, para que nada
    /// bloqueie o cancelamento de uma ordem que ja existe (pentest iOS B6, 29/11/2026).
    public static func deployed(_ chain: Chain) -> Bool {
        guard chain.family == .evm, let id = chain.evmChainID else { return false }
        return networks.contains(id)
    }

    /// As duas juntas: a rede tem a 1inch e a CoW. Desligada (`enabled`), nunca.
    public static func supportsDual(_ chain: Chain) -> Bool {
        supports(chain) && CoWProtocol.supports(chain)
    }

    /// O `salt`: os 96 bits de cima de keccak(semente) e os 160 de baixo de keccak(extensao), como o
    /// contrato exige (`isValidExtension`). Sem sorteio: a semente ja e unica (a faixa sorteada esta nos
    /// traits), e a mesma ordem refeita da o mesmo salt, o que deixa o app conferir o que a API devolve.
    public static func salt(extension ext: [UInt8], seed: [UInt8]) -> BigUInt {
        let lowBits = low(BigUInt(bigEndian: Hash.keccak256(ext)), bits: 160)
        let high = BigUInt(bigEndian: Hash.keccak256(seed).prefix(12))
        return high.shiftedLeft(by: 160) + lowBits
    }

    /// `makerTraits` de uma ordem de um preenchimento so, inteira (sem parcial), com extensao, a
    /// pos-interacao (a da FeeTaker, que repassa a compra ao dono: `LimitOrderWithFee` do SDK liga o
    /// bit 251), prazo e o nonce da invalidacao por bits (sem `allowMultipleFills`, o contrato usa o
    /// invalidador por bits: `bitsInvalidateForOrder` invalida 256 nonces de uma vez, o que serve
    /// ao "Renovar todas"). A mesma para a ordem so da 1inch e para a gemea de uma ordem nas duas.
    public static func makerTraits(expiration: UInt64, nonce: UInt64) throws -> BigUInt {
        guard expiration > 0, BigUInt(expiration) < field40Limit, BigUInt(nonce) < field40Limit else { throw OneInchError.invalidTraits }
        return noPartialFillsFlag + postInteractionFlag + hasExtensionFlag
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
    case invalidExtension
    case invalidTraits
    case receiverNotOwner
    case partialFillsNotAllowed
    case unexpectedTraits
    /// Os termos da taxa fogem do que a Escalibur aceita: taxa acima do teto, desconto fora de 0 a 100%,
    /// whitelist grande demais, ou contrato e recebedor da taxa que nao sao os compilados para a rede.
    case invalidFee
}

/// Uma ordem da 1inch (IOrderMixin.Order), sempre com a extensao FeeTaker e sem predicado: o `receiver` e o
/// contrato FeeTaker, que repassa a compra ao dono no mesmo preenchimento. A gemea de uma ordem nas duas e uma
/// ordem destas como qualquer outra: o laco com a da CoW fica so nos registros do app (`DualLimitTwin`).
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

    /// Uma ordem lida de volta (da API). Nada garante que seja da Escalibur: passe por `checkSolo` antes de
    /// mostrar ou confiar.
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

    /// Quem recebe a compra no fim: o recebedor que a extensao FeeTaker grava (o dono, nas ordens da
    /// Escalibur). nil se a extensao foge da forma.
    public var payee: EVMAddress? { OneInchProtocol.parseFeeExtension(extensionData, chain: chain)?.receiver }

    /// Os termos da taxa gravados na extensao. nil se a extensao foge da forma.
    public var fee: OneInchFeeTerms? { OneInchProtocol.parseFeeExtension(extensionData, chain: chain)?.terms }

    /// A conferencia que vale antes de assinar e antes de confiar numa ordem listada: o dono assina, a compra vai a
    /// FeeTaker compilada da rede e dela ao dono, um preenchimento so e inteiro, nada de pre-interacao, permit, embrulho
    /// ou predicado, a extensao e a FeeTaker da Escalibur (taxa no teto, sem taxa de integrador, sem chamada extra), e o
    /// `salt` bate com ela. Vale para a ordem so da 1inch e para a gemea de uma ordem nas duas (a mesma forma).
    public func checkSolo(owner: EVMAddress) throws {
        guard OneInchProtocol.deployed(chain) else { throw OneInchError.unsupportedChain }
        guard maker == owner, receiver == OneInchProtocol.feeTaker else { throw OneInchError.receiverNotOwner }
        // Reconstroi os traits so com o que a Escalibur usa: qualquer outro bit (parcial, varios
        // preenchimentos, pre-interacao, permit2, embrulho, epoca, allowedSender) os faz diferentes.
        let expiration = OneInchProtocol.expiration(ofTraits: makerTraits)
        let nonce = OneInchProtocol.nonce(ofTraits: makerTraits)
        guard expiration > 0, (try? OneInchProtocol.makerTraits(expiration: expiration, nonce: nonce)) == makerTraits
        else { throw OneInchError.unexpectedTraits }
        // A ordem da Escalibur usa o bit 0 da faixa (`nonce = faixa << 8`): com outro bit, o preenchimento e o cancelamento
        // ligariam outra posicao da palavra, e a leitura da faixa (palavra 1 = preenchida, 3 = cancelada) mentiria
        // (revisao de 07/12/2026).
        guard nonce & 0xff == 0, OneInchNonces.slotRange.contains(OneInchNonces.slot(ofNonce: nonce))
        else { throw OneInchError.unexpectedTraits }
        // A extensao com predicado (ou qualquer outra coisa fora da forma) nao passa daqui.
        guard let parsed = OneInchProtocol.parseFeeExtension(extensionData, chain: chain) else { throw OneInchError.invalidExtension }
        // A compra sai da FeeTaker para quem a extensao grava: tem de ser o dono.
        guard parsed.receiver == owner else { throw OneInchError.receiverNotOwner }
        guard OneInchProtocol.low(salt, bits: 160) == OneInchProtocol.low(BigUInt(bigEndian: Hash.keccak256(extensionData)), bits: 160)
        else { throw OneInchError.invalidExtension }
    }
}

// MARK: A extensao FeeTaker

/// Os termos da taxa da 1inch de uma ordem, como vao na extensao FeeTaker (AmountGetterWithFee): so a
/// taxa do resolvedor, o desconto de quem esta na whitelist e a whitelist. A taxa de integrador e
/// sempre zero, e o contrato FeeTaker e quem recebe a taxa nao sao termos: sao constantes compiladas
/// por rede (`OneInchProtocol.feeTaker`, `protocolFeeReceiver`).
public struct OneInchFeeTerms: Sendable, Equatable {
    /// A taxa do resolvedor em 1e5 (o contrato: 100% = 100000). 30 bps = 300.
    public let resolverFee: UInt16
    /// O numerador do desconto de quem esta na whitelist, em 1e2 (100 = sem desconto).
    public let whitelistDiscountNumerator: UInt8
    /// Os 10 bytes de baixo de cada endereco da whitelist, na ordem da API.
    public let whitelist: [[UInt8]]

    /// O teto da taxa que a Escalibur aceita assinar (1%). Acima disso, recusa.
    public static let maxFeeBps = 100
    /// A whitelist maior que a Escalibur aceita (a da Ethereum tinha 6 em 29/11/2026). Ela so muda quem
    /// tem desconto e quem pode preencher sem o token de acesso; o teto so limita o tamanho e o gas.
    public static let maxWhitelist = 32

    /// A partir do `/fee-info` da 1inch: `feeBps` (1 a 100), `whitelistDiscountPercent` (0 a 100, inteiro)
    /// e os enderecos da whitelist (os valores do mapa, na ordem em que a API os deu, como o SDK faz).
    public init(feeBps: Int, whitelistDiscountPercent: Int, whitelist: [EVMAddress]) throws {
        guard (1...Self.maxFeeBps).contains(feeBps), (0...100).contains(whitelistDiscountPercent) else { throw OneInchError.invalidFee }
        try self.init(resolverFee: UInt16(feeBps * 10), whitelistDiscountNumerator: UInt8(100 - whitelistDiscountPercent),
                      whitelist: whitelist.map { Array($0.bytes.suffix(10)) })
    }

    init(resolverFee: UInt16, whitelistDiscountNumerator: UInt8, whitelist: [[UInt8]]) throws {
        // `feeBps` inteiro: o SDK grava bps x 10.
        guard resolverFee % 10 == 0, (1...Self.maxFeeBps).contains(Int(resolverFee) / 10),
              whitelistDiscountNumerator <= 100, whitelist.count <= Self.maxWhitelist, whitelist.allSatisfy({ $0.count == 10 })
        else { throw OneInchError.invalidFee }
        self.resolverFee = resolverFee
        self.whitelistDiscountNumerator = whitelistDiscountNumerator
        self.whitelist = whitelist
    }

    public var feeBps: Int { Int(resolverFee) / 10 }

    /// Os dados do AmountGetterWithFee (`buildAmountGetterData` do SDK): taxa de integrador (2 bytes,
    /// zero), parte do integrador (1, zero), taxa do resolvedor (2), numerador do desconto (1),
    /// tamanho da whitelist (1) e os enderecos (10 bytes cada).
    var amountGetterData: [UInt8] {
        [0, 0, 0, UInt8(resolverFee >> 8), UInt8(resolverFee & 0xFF), whitelistDiscountNumerator, UInt8(whitelist.count)]
            + whitelist.flatMap { $0 }
    }

    /// O que quem executa paga a mais sobre o `takingAmount`, sem o desconto (a conta do
    /// AmountGetterWithFee: `ceil(taking x (1e5 + taxa) / 1e5)`).
    public func takerPays(_ taking: BigUInt) -> BigUInt {
        let numerator = taking * BigUInt(100_000 + Int(resolverFee))
        let (quotient, remainder) = numerator.quotientAndRemainder(dividingBy: BigUInt(100_000))
        return remainder.isZero ? quotient : quotient + 1
    }
}

extension OneInchProtocol {
    /// O contrato FeeTaker da 1inch, o mesmo endereco nas 7 redes. Conferido em 29/11/2026: o
    /// `extensionAddress` do `/fee-info` nas 7, e o codigo na rede (sem proxy, sem DELEGATECALL nem
    /// SELFDESTRUCT; imutaveis: o Limit Order Protocol = `router`, o embrulhado da rede, o token de
    /// acesso 0xacce5500000f71a32b5e5514d1577e14b7aacc4a; funcoes: postInteraction, getMakingAmount,
    /// getTakingAmount, rescueFunds, owner, renounceOwnership, transferOwnership).
    public static let feeTaker = TradeAllowlist.address("c0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e")

    /// Quem recebe a taxa em cada rede (`protocolFeeReceiver` do `/fee-info`, 29/11/2026). Nao mexe no
    /// que o dono recebe; fica compilado para a taxa ir so a 1inch.
    static let protocolFeeReceivers: [UInt64: EVMAddress] = [
        1: TradeAllowlist.address("90cbe4bdd538d6e9b379bff5fe72c3d67a521de5"),
        42161: TradeAllowlist.address("90cbe4bdd538d6e9b379bff5fe72c3d67a521de5"),
        8453: TradeAllowlist.address("90cbe4bdd538d6e9b379bff5fe72c3d67a521de5"),
        137: TradeAllowlist.address("90cbe4bdd538d6e9b379bff5fe72c3d67a521de5"),
        56: TradeAllowlist.address("90cbe4bdd538d6e9b379bff5fe72c3d67a521de5"),
        43114: TradeAllowlist.address("cf6c654cf34ca18302cab5ce4121ffaea04fe92c"),
        59144: TradeAllowlist.address("831a8b33c53dec177129bf73974c1e85ed8b259e"),
    ]

    public static func protocolFeeReceiver(_ chain: Chain) -> EVMAddress? {
        guard deployed(chain), let id = chain.evmChainID else { return nil }
        return protocolFeeReceivers[id]
    }

    /// `_CUSTOM_RECEIVER_FLAG` da FeeTaker: a compra vai ao recebedor gravado na extensao (o dono).
    static let customReceiverFlag: UInt8 = 0x01

    /// A extensao inteira (ExtensionLib): 32 bytes de fins cumulativos dos 8 campos, depois os campos
    /// colados, sem `customData`.
    static func encodeExtension(_ fields: [[UInt8]]) throws -> [UInt8] {
        guard fields.count == 8 else { throw OneInchError.invalidExtension }
        var offsets = BigUInt(0)
        var end = 0
        for (index, field) in fields.enumerated() {
            end += field.count
            guard end <= Int(UInt32.max) else { throw OneInchError.invalidExtension }
            offsets = offsets + BigUInt(end).shiftedLeft(by: 32 * index)
        }
        guard end > 0, let header = offsets.bigEndianBytes(padTo: 32) else { throw OneInchError.invalidExtension }
        return header + fields.flatMap { $0 }
    }

    /// Os 8 campos de volta, so se os fins forem crescentes e o ultimo fechar a extensao (sem `customData`).
    static func decodeExtension(_ ext: [UInt8]) -> [[UInt8]]? {
        guard ext.count > 32 else { return nil }
        let offsets = BigUInt(bigEndian: ext.prefix(32))
        let body = Array(ext.dropFirst(32))
        var fields = [[UInt8]]()
        var start = 0
        for index in 0..<8 {
            guard let end = Int(field(offsets, offset: 32 * index, width: 32).decimalString), end >= start, end <= body.count else { return nil }
            fields.append(Array(body[start..<end]))
            start = end
        }
        guard start == body.count else { return nil }
        return fields
    }

    /// A extensao FeeTaker como o SDK a monta (`FeeTakerExtension.build`, com `customReceiver`), sem predicado:
    ///   MakingAmountData = TakingAmountData = FeeTaker (20) + dados do AmountGetterWithFee;
    ///   PostInteractionData = FeeTaker (20) + bandeira 01 (recebedor proprio) + integrador (20, zero)
    ///     + quem recebe a taxa (20, compilado) + o recebedor (20, o dono) + os mesmos dados do AmountGetterWithFee.
    /// Os outros campos vazios: sem predicado, sem permit, sem pre-interacao, sem sufixo, sem chamada extra depois.
    public static func feeExtension(chain: Chain, receiver owner: EVMAddress, terms: OneInchFeeTerms) throws -> [UInt8] {
        guard let feeReceiver = protocolFeeReceiver(chain) else { throw OneInchError.unsupportedChain }
        let getter = feeTaker.bytes + terms.amountGetterData
        let post = feeTaker.bytes + [customReceiverFlag] + [UInt8](repeating: 0, count: 20) + feeReceiver.bytes + owner.bytes + terms.amountGetterData
        return try encodeExtension([[], [], getter, getter, [], [], [], post])
    }

    public struct ParsedFeeExtension: Sendable, Equatable {
        /// O recebedor gravado na pos-interacao: quem recebe a compra da FeeTaker.
        public let receiver: EVMAddress
        public let terms: OneInchFeeTerms
    }

    /// Le a extensao e so a aceita se for exatamente a FeeTaker da Escalibur nesta rede: os dois
    /// AmountGetter iguais, na FeeTaker compilada, sem taxa de integrador; a pos-interacao na mesma
    /// FeeTaker, com a bandeira do recebedor proprio, integrador zero, o recebedor da taxa compilado e os
    /// mesmos termos dos AmountGetter; nada de predicado, permit, pre-interacao, sufixo ou chamada extra; os
    /// termos no teto. No fim, a extensao refeita com o que foi lido tem de ser byte a byte a recebida. O
    /// predicado e recusado de proposito: o livro publico recusa ordem com ele, e uma ordem que o traga nao foi
    /// montada pela Escalibur.
    public static func parseFeeExtension(_ ext: [UInt8], chain: Chain) -> ParsedFeeExtension? {
        guard let feeReceiver = protocolFeeReceiver(chain), let fields = decodeExtension(ext),
              fields[0].isEmpty, fields[1].isEmpty, fields[4].isEmpty, fields[5].isEmpty, fields[6].isEmpty, fields[2] == fields[3]
        else { return nil }
        let getter = fields[2]
        guard getter.count >= 27, Array(getter.prefix(20)) == feeTaker.bytes else { return nil }
        let data = Array(getter.dropFirst(20))
        guard data[0] == 0, data[1] == 0, data[2] == 0 else { return nil }
        let count = Int(data[6])
        guard data.count == 7 + 10 * count else { return nil }
        let whitelist = (0..<count).map { Array(data[(7 + 10 * $0)..<(17 + 10 * $0)]) }
        guard let terms = try? OneInchFeeTerms(resolverFee: UInt16(data[3]) << 8 | UInt16(data[4]), whitelistDiscountNumerator: data[5],
                                               whitelist: whitelist),
              terms.amountGetterData == data
        else { return nil }
        let post = fields[7]
        guard post.count == 81 + data.count, Array(post.prefix(20)) == feeTaker.bytes, post[20] == customReceiverFlag,
              post[21..<41].allSatisfy({ $0 == 0 }), Array(post[41..<61]) == feeReceiver.bytes, Array(post[81...]) == data,
              let receiver = EVMAddress(bytes: Array(post[61..<81]))
        else { return nil }
        guard (try? feeExtension(chain: chain, receiver: receiver, terms: terms)) == ext else { return nil }
        return ParsedFeeExtension(receiver: receiver, terms: terms)
    }
}
