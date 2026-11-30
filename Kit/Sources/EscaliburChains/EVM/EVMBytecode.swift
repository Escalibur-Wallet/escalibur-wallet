import EscaliburCore

/// O que o codigo de um contrato EVM mostra sem executar nada: as funcoes que o
/// despachante reconhece, as constantes que o codigo empurra, os opcodes que trocam ou
/// apagam o codigo e o alvo de um clone minimo. Puro, sobre os bytes de `eth_getCode`;
/// serve tambem para a Tron, cuja maquina e a mesma.
///
/// Regra de toda a leitura: ler menos nunca pode dar nota melhor, e nada que o autor do
/// contrato escolhe (um rodape que imita metadado, um salto calculado, um trecho "morto")
/// esconde um achado. Por isso:
///
/// - o codigo vivo e o que a EVM pode executar: do comeco ate um terminador, e de novo a
///   partir de todo JUMPDEST valido, apontado ou nao por um PUSH (salto calculado existe).
///   Fora disso nenhum byte roda: o salto so cai em JUMPDEST, e nada passa de um terminador;
/// - DELEGATECALL, SELFDESTRUCT, CALLCODE, as constantes e os slots contam no codigo vivo
///   inteiro, metadado incluido (34 bytes de "hash" escolhidos pelo autor, com um JUMPDEST
///   no meio, rodam). Contar tambem o que nao pode rodar daria SELFDESTRUCT falso em uns 14%
///   dos contratos do solc, so pelo acaso dos bytes do hash do metadado (conta em
///   `EVMContractRiskTests`);
/// - o metadado do compilador so sai da leitura do despachante (as funcoes basicas) quando
///   e CBOR do solc conferido por inteiro (`metadataLength`).
public struct EVMBytecodeScan: Sendable, Equatable {
    /// O formato do codigo.
    public enum Format: Sendable, Equatable {
        /// Conta sem codigo.
        case empty
        /// Codigo comum, lido opcode por opcode.
        case legacy
        /// Delegacao EIP-7702 (`0xef0100` e o endereco): a conta e de uma pessoa, e o
        /// contrato apontado pode mover o que entrar nela.
        case delegation(EVMAddress)
        /// Clone minimo EIP-1167 (ou a variante com PUSH0 do ERC-7511): todo pedido vai
        /// para `implementation`, rodando no armazenamento do clone.
        case minimalClone(implementation: EVMAddress)
        /// Comeca com `0xef` e nao e delegacao (EOF), ou passa de `maxCodeSize`.
        case unsupported
    }

    public let format: Format
    /// Os seletores que o despachante compara com o comeco do calldata (PUSH3 ou PUSH4
    /// seguido de EQ, GT ou LT, com no maximo um DUP ou SWAP no meio). Serve para as
    /// funcoes basicas de um ERC-20 e para saber se o despachante foi achado.
    public let selectors: Set<UInt32>
    /// Toda constante de PUSH1..PUSH32 do codigo vivo cujo valor, sem zeros a esquerda,
    /// cabe em 32 bits. As familias de poder do dono contam aqui, seja qual for o opcode
    /// seguinte: o despachante pode comparar o seletor de muitos jeitos.
    public let constants: Set<UInt32>
    /// As constantes de `EVMProxySlots.all` que aparecem num PUSH32 do codigo.
    public let pushedSlots: Set<[UInt8]>
    public let hasDelegateCall: Bool
    public let hasSelfDestruct: Bool
    public let hasCallCode: Bool
    /// Dados do bloco que servem para reconhecer uma simulacao, no codigo vivo: BASEFEE (0x48),
    /// PREVRANDAO (0x44), COINBASE (0x41), GASLIMIT (0x45), GASPRICE (0x3a), BLOBBASEFEE
    /// (0x4a), ou o endereco do L1Block dos rollups OP (`0x42...0015`) ou do ArbSys da
    /// Arbitrum (`0x...0064`) num PUSH20 (o ArbSys num PUSH1 seria o numero 100, comum demais).
    public let readsBlockEnvironment: Bool
    /// PUSH20 vivo com um endereco de verdade (nem a mascara 0xff..ff, nem zero): o proxy
    /// que empurra um endereco fixo pode delegar para ele, e nao para o slot.
    public let pushesLiteralAddress: Bool
    /// Tamanho do codigo, sem os metadados do compilador.
    public let codeSize: Int

    public var isEmpty: Bool { format == .empty }

    /// O despachante compara este seletor.
    public func has(_ selector: UInt32) -> Bool { selectors.contains(selector) }

    /// O seletor aparece como constante no codigo vivo (no despachante ou fora dele).
    public func mentions(_ selector: UInt32) -> Bool { constants.contains(selector) || selectors.contains(selector) }

    /// Os contratos de sistema que dizem o contexto do L1: o L1Block dos rollups OP e o ArbSys.
    static let environmentContracts: Set<[UInt8]> = [
        [0x42] + [UInt8](repeating: 0, count: 18) + [0x15],
        [UInt8](repeating: 0, count: 19) + [0x64],
    ]

    /// O teto de tamanho lido: o limite de codigo da Ethereum e 24 KB (EIP-170), e algumas
    /// redes aceitam mais. Acima disto, `unsupported`.
    public static let maxCodeSize = 64 * 1024

    init(
        format: Format, selectors: Set<UInt32> = [], constants: Set<UInt32> = [], pushedSlots: Set<[UInt8]> = [],
        hasDelegateCall: Bool = false, hasSelfDestruct: Bool = false, hasCallCode: Bool = false, readsBlockEnvironment: Bool = false,
        pushesLiteralAddress: Bool = false, codeSize: Int
    ) {
        self.format = format
        self.selectors = selectors
        self.constants = constants
        self.pushedSlots = pushedSlots
        self.hasDelegateCall = hasDelegateCall
        self.hasSelfDestruct = hasSelfDestruct
        self.hasCallCode = hasCallCode
        self.readsBlockEnvironment = readsBlockEnvironment
        self.pushesLiteralAddress = pushesLiteralAddress
        self.codeSize = codeSize
    }

    // MARK: Leitura

    public static func scan(_ code: [UInt8]) -> EVMBytecodeScan {
        if code.isEmpty { return EVMBytecodeScan(format: .empty, codeSize: 0) }
        if code.count > maxCodeSize { return EVMBytecodeScan(format: .unsupported, codeSize: code.count) }
        if code[0] == 0xef {
            if code.count == 23, code.starts(with: [0xef, 0x01, 0x00]), let target = EVMAddress(bytes: Array(code[3...])) {
                return EVMBytecodeScan(format: .delegation(target), codeSize: code.count)
            }
            return EVMBytecodeScan(format: .unsupported, codeSize: code.count)
        }
        if let target = minimalCloneTarget(code) {
            return EVMBytecodeScan(format: .minimalClone(implementation: target), hasDelegateCall: true, codeSize: code.count)
        }

        // Opcodes, constantes e slots: o codigo vivo inteiro, metadado incluido. O despachante:
        // so fora do metadado conferido.
        let bodyEnd = code.count - metadataLength(code)
        let live = liveOffsets(code)
        let slotSet = Set(EVMProxySlots.all)
        var delegate = false, destruct = false, callcode = false, environment = false, literal = false
        var slots = Set<[UInt8]>(), selectors = Set<UInt32>(), constants = Set<UInt32>()
        var pc = 0
        while pc < code.count {
            let op = code[pc]
            let width = pushWidth(op)
            if live[pc] {
                switch op {
                case 0xf4: delegate = true
                case 0xff: destruct = true
                case 0xf2: callcode = true
                case 0x41, 0x44, 0x45, 0x48, 0x3a, 0x4a: environment = true
                default: break
                }
                if width > 0 {
                    let data = code[(pc + 1)..<min(pc + 1 + width, code.count)]
                    let significant = data.drop { $0 == 0 }
                    if significant.count <= 4 {
                        constants.insert(significant.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
                    }
                    // Seletor alinhado a esquerda (PUSH5..PUSH32 com o seletor nos 4 primeiros
                    // bytes e zeros depois): o jeito do solc empurrar `bytes4` para comparar.
                    if width >= 5, data.count == width, data.dropFirst(4).allSatisfy({ $0 == 0 }), data.prefix(4).contains(where: { $0 != 0 }) {
                        constants.insert(data.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
                    }
                    if width == 20, data.count == 20, !data.allSatisfy({ $0 == 0xff }), data.contains(where: { $0 != 0 }) {
                        literal = true
                        if Self.environmentContracts.contains(Array(data)) { environment = true }
                    }
                    if width == 32, data.count == 32, slotSet.contains(Array(data)) { slots.insert(Array(data)) }
                    if op == 0x62 || op == 0x63, pc < bodyEnd,
                       let selector = dispatcherSelector(code, limit: bodyEnd, at: pc, width: width) {
                        selectors.insert(selector)
                    }
                }
            }
            pc += 1 + width
        }
        let body = code[..<bodyEnd]
        return EVMBytecodeScan(
            format: .legacy, selectors: selectors, constants: constants, pushedSlots: slots, hasDelegateCall: delegate,
            hasSelfDestruct: destruct, hasCallCode: callcode, readsBlockEnvironment: environment, pushesLiteralAddress: literal,
            codeSize: body.count
        )
    }

    /// Bytes de dado que o opcode carrega: 1 a 32 nos PUSH1..PUSH32, zero nos outros.
    static func pushWidth(_ op: UInt8) -> Int {
        (0x60...0x7f).contains(op) ? Int(op) - 0x5f : 0
    }

    /// PUSH3 ou PUSH4 seguido de EQ, GT ou LT (com um DUP ou SWAP no meio, no maximo): o
    /// despachante do solc compara o seletor assim, e empurra com PUSH3 o seletor que
    /// comeca com zero.
    /// `limit`: onde o codigo acaba para o despachante (antes do metadado conferido).
    static func dispatcherSelector(_ code: [UInt8], limit: Int, at pc: Int, width: Int) -> UInt32? {
        let end = pc + 1 + width
        guard end <= limit else { return nil }
        var next = end
        if next < limit, (0x80...0x9f).contains(code[next]) { next += 1 }
        guard next < limit, [0x14, 0x11, 0x10].contains(code[next]) else { return nil }
        var value: UInt32 = 0
        for byte in code[(pc + 1)..<end] { value = value << 8 | UInt32(byte) }
        return value
    }

    /// Terminadores: depois deles, o codigo so volta a rodar num JUMPDEST.
    static let terminators: Set<UInt8> = [0x00, 0x56, 0xf3, 0xfd, 0xfe, 0xff]

    /// Que bytes do codigo sao opcode vivo: do comeco ate um terminador, e de novo a partir
    /// de cada JUMPDEST valido (na fronteira de instrucao). Sem olhar quem aponta para ele:
    /// o destino de um salto pode ser calculado (PUSH a PUSH b ADD JUMP).
    static func liveOffsets(_ code: [UInt8]) -> [Bool] {
        var live = [Bool](repeating: false, count: code.count)
        var alive = true
        var pc = 0
        while pc < code.count {
            let op = code[pc]
            if op == 0x5b { alive = true }
            live[pc] = alive
            if terminators.contains(op) { alive = false }
            pc += 1 + pushWidth(op)
        }
        return live
    }

    /// O metadado CBOR que o solc poe no fim, conferido por inteiro: os dois ultimos bytes
    /// dao o tamanho (no maximo 0x60), o trecho e um mapa CBOR decodificado ate o ultimo
    /// byte, so com as chaves do solc (`ipfs`, `bzzr0`, `bzzr1`, `solc`, `experimental`),
    /// cada uma uma vez, e com o tipo de valor de cada uma. Qualquer outra coisa: zero, e o
    /// trecho e lido como codigo. O do Vyper (uma lista CBOR) tambem cai em zero.
    static func metadataLength(_ code: [UInt8]) -> Int {
        guard code.count >= 4 else { return 0 }
        let length = Int(code[code.count - 2]) << 8 | Int(code[code.count - 1])
        guard length >= 2, length <= 0x60, length + 2 <= code.count else { return 0 }
        let cbor = Array(code[(code.count - 2 - length)..<(code.count - 2)])
        return isSolcMetadata(cbor) ? length + 2 : 0
    }

    static func isSolcMetadata(_ cbor: [UInt8]) -> Bool {
        guard let head = cbor.first, (0xa1...0xa5).contains(head) else { return false }
        var index = 1
        /// Um item de bytes (major 2) ou texto (major 3) com tamanho curto ou de um byte.
        func string(major: UInt8) -> [UInt8]? {
            guard index < cbor.count, cbor[index] >> 5 == major else { return nil }
            var length = Int(cbor[index] & 0x1f)
            index += 1
            if length == 24 {
                guard index < cbor.count else { return nil }
                length = Int(cbor[index])
                index += 1
            } else if length > 24 {
                return nil
            }
            guard index + length <= cbor.count else { return nil }
            let value = Array(cbor[index..<(index + length)])
            index += length
            return value
        }
        var seen = Set<String>()
        for _ in 0..<Int(head & 0x1f) {
            guard let keyBytes = string(major: 3) else { return false }
            let key = String(decoding: keyBytes, as: UTF8.self)
            guard seen.insert(key).inserted else { return false }
            switch key {
            case "ipfs":
                guard string(major: 2)?.count == 34 else { return false }
            case "bzzr0", "bzzr1":
                guard string(major: 2)?.count == 32 else { return false }
            case "solc":
                // Versao de lancamento: 3 bytes. Nightly: texto.
                if index < cbor.count, cbor[index] >> 5 == 3 {
                    guard let text = string(major: 3), !text.isEmpty else { return false }
                } else {
                    guard string(major: 2)?.count == 3 else { return false }
                }
            case "experimental":
                guard index < cbor.count, cbor[index] == 0xf4 || cbor[index] == 0xf5 else { return false }
                index += 1
            default:
                return false
            }
        }
        return index == cbor.count
    }

    /// EIP-1167: `363d3d373d3d3d363d73` + endereco + `5af43d82803e903d91602b57fd5bf3`.
    /// ERC-7511 (com PUSH0): `365f5f375f5f365f73` + endereco + `5af43d5f5f3e5f3d91602a57fd5bf3`.
    static func minimalCloneTarget(_ code: [UInt8]) -> EVMAddress? {
        let shapes: [(prefix: [UInt8], suffix: [UInt8])] = [
            ([0x36, 0x3d, 0x3d, 0x37, 0x3d, 0x3d, 0x3d, 0x36, 0x3d, 0x73],
             [0x5a, 0xf4, 0x3d, 0x82, 0x80, 0x3e, 0x90, 0x3d, 0x91, 0x60, 0x2b, 0x57, 0xfd, 0x5b, 0xf3]),
            ([0x36, 0x5f, 0x5f, 0x37, 0x5f, 0x5f, 0x36, 0x5f, 0x73],
             [0x5a, 0xf4, 0x3d, 0x5f, 0x5f, 0x3e, 0x5f, 0x3d, 0x91, 0x60, 0x2a, 0x57, 0xfd, 0x5b, 0xf3]),
        ]
        for shape in shapes where code.count == shape.prefix.count + 20 + shape.suffix.count {
            guard code.starts(with: shape.prefix), Array(code.suffix(shape.suffix.count)) == shape.suffix else { continue }
            return EVMAddress(bytes: Array(code[shape.prefix.count..<(shape.prefix.count + 20)]))
        }
        return nil
    }
}

// MARK: Funcoes conhecidas

/// Uma assinatura de funcao e o seletor dela, lado a lado. O teste confere que os 4
/// primeiros bytes do keccak do texto sao o seletor (`EVMContractRiskTests`).
public struct EVMKnownFunction: Sendable, Hashable {
    public let selector: UInt32
    public let signature: String

    init(_ selector: UInt32, _ signature: String) {
        self.selector = selector
        self.signature = signature
    }
}

/// Os poderes que o dono (ou quem tem o papel) de um token costuma ter, pela familia de
/// funcao que aparece no codigo. So o nome padrao: funcao com outro nome nao entra.
public enum EVMOwnerPower: String, Sendable, Codable, CaseIterable, Hashable {
    /// Bloquear um endereco: quem esta na lista nao envia nem recebe.
    case blocklist
    /// Pausar o token inteiro, ou congelar uma conta.
    case freeze
    /// Mudar a taxa cobrada na compra, na venda ou em toda transferencia.
    case adjustableFee
    /// Limitar quanto se vende ou se guarda por vez, ou de quanto em quanto tempo.
    case sellLimit
    /// Ligar e desligar a negociacao.
    case tradingSwitch
    /// Criar token novo.
    case mint
    /// Queimar, zerar ou mover o saldo de outra conta, sem a assinatura dela.
    case burnOthers
    /// Trocar o codigo (UUPS, beacon e proxies que expoem a troca).
    case upgrade
    /// Pegar ou passar o controle por outro caminho: o `lock`/`unlock` dos clones da
    /// SafeMoon, o dono pendente do Ownable2Step, `setOwner`.
    case reclaimOwnership
}

public enum EVMKnownFunctions {
    // As basicas de um ERC-20.
    public static let transfer = EVMKnownFunction(0xa905_9cbb, "transfer(address,uint256)")
    public static let balanceOf = EVMKnownFunction(0x70a0_8231, "balanceOf(address)")
    public static let transferFrom = EVMKnownFunction(0x23b8_72dd, "transferFrom(address,address,uint256)")
    public static let approve = EVMKnownFunction(0x095e_a7b3, "approve(address,uint256)")
    public static let totalSupply = EVMKnownFunction(0x1816_0ddd, "totalSupply()")
    public static let decimals = EVMKnownFunction(0x313c_e567, "decimals()")

    /// Sem uma destas tres, o contrato nao e um ERC-20, diga o nome o que disser.
    public static let tokenBasics = [transfer, balanceOf, transferFrom]

    // Dono.
    public static let owner = EVMKnownFunction(0x8da5_cb5b, "owner()")
    public static let getOwner = EVMKnownFunction(0x893d_20e8, "getOwner()")
    public static let paused = EVMKnownFunction(0x5c97_5abb, "paused()")
    public static let transferOwnership = EVMKnownFunction(0xf2fd_e38b, "transferOwnership(address)")
    public static let renounceOwnership = EVMKnownFunction(0x7150_18a6, "renounceOwnership()")

    // Proxy (a funcao que o proprio proxy ou o beacon expoe).
    public static let implementation = EVMKnownFunction(0x5c60_da1b, "implementation()")

    /// As familias de funcao perigosa, com o seletor e o texto de cada uma.
    public static let powers: [EVMOwnerPower: [EVMKnownFunction]] = [
        .blocklist: [
            EVMKnownFunction(0xf9f9_2be4, "blacklist(address)"),
            EVMKnownFunction(0x1a89_5266, "unBlacklist(address)"),
            EVMKnownFunction(0xfe57_5a87, "isBlacklisted(address)"),
            EVMKnownFunction(0x0ecb_93c0, "addBlackList(address)"),
            EVMKnownFunction(0xe499_7dc5, "removeBlackList(address)"),
            EVMKnownFunction(0xe47d_6060, "isBlackListed(address)"),
            EVMKnownFunction(0x59bf_1abe, "getBlackListStatus(address)"),
            EVMKnownFunction(0x153b_0d1e, "setBlacklist(address,bool)"),
            EVMKnownFunction(0x6809_2bd9, "setBlackList(address,bool)"),
            EVMKnownFunction(0xe5c7_160b, "blocklist(address)"),
            EVMKnownFunction(0xc83f_ae91, "addToBlocklist(address)"),
            EVMKnownFunction(0x4433_7ea1, "addToBlacklist(address)"),
            EVMKnownFunction(0x455a_4396, "blacklistAddress(address,bool)"),
            EVMKnownFunction(0x404e_5129, "blacklist(address,bool)"),
            EVMKnownFunction(0xd01d_d6d2, "setBlacklisted(address,bool)"),
            EVMKnownFunction(0xa0e3_8492, "setIsBlacklisted(address,bool)"),
            EVMKnownFunction(0xfb2f_3492, "manageBlacklist(address[],bool)"),
            EVMKnownFunction(0x97c3_ccd8, "ban(address)"),
            EVMKnownFunction(0xb515_566a, "setBots(address[])"),
            EVMKnownFunction(0x9c0d_b5f3, "setBots(address[],bool)"),
            EVMKnownFunction(0x342a_a8b5, "setBot(address,bool)"),
            EVMKnownFunction(0xd346_28cc, "addBots(address[])"),
            EVMKnownFunction(0x2731_23b7, "delBot(address)"),
        ],
        .freeze: [
            EVMKnownFunction(0x8456_cb59, "pause()"),
            EVMKnownFunction(0x3f4b_a83a, "unpause()"),
            EVMKnownFunction(0x16c3_8b3c, "setPaused(bool)"),
            EVMKnownFunction(0x8d1f_df2f, "freeze(address)"),
            EVMKnownFunction(0x45c8_b1a6, "unfreeze(address)"),
            EVMKnownFunction(0xe724_529c, "freezeAccount(address,bool)"),
            EVMKnownFunction(0xf26c_159f, "freezeAccount(address)"),
        ],
        .adjustableFee: [
            EVMKnownFunction(0x69fe_0e2d, "setFee(uint256)"),
            EVMKnownFunction(0x52f7_c988, "setFee(uint256,uint256)"),
            EVMKnownFunction(0x0b78_f9c0, "setFees(uint256,uint256)"),
            EVMKnownFunction(0x7ce3_489b, "setFeePercent(uint256)"),
            EVMKnownFunction(0xec1f_3f63, "reduceFee(uint256)"),
            EVMKnownFunction(0x6db7_9437, "updateFees(uint256,uint256)"),
            EVMKnownFunction(0x2e5b_b6ff, "setTax(uint256)"),
            EVMKnownFunction(0xc647_b20e, "setTaxes(uint256,uint256)"),
            EVMKnownFunction(0xc408_1a4c, "setTaxFee(uint256)"),
            EVMKnownFunction(0x0cc8_35a3, "setBuyFee(uint256)"),
            EVMKnownFunction(0x8b4c_ee08, "setSellFee(uint256)"),
            EVMKnownFunction(0xb2d8_f208, "setBuyFees(uint256,uint256)"),
            EVMKnownFunction(0x9fd8_234e, "setSellFees(uint256,uint256)"),
            EVMKnownFunction(0xdc10_52e2, "setBuyTax(uint256)"),
            EVMKnownFunction(0x8cd0_9d50, "setSellTax(uint256)"),
            EVMKnownFunction(0x061c_82d0, "setTaxFeePercent(uint256)"),
            EVMKnownFunction(0x8ee8_8c53, "setLiquidityFeePercent(uint256)"),
            EVMKnownFunction(0x8095_d564, "updateBuyFees(uint256,uint256,uint256)"),
            EVMKnownFunction(0xc17b_5b8c, "updateSellFees(uint256,uint256,uint256)"),
            // A taxa do USDT (basisPointsRate e maximumFee).
            EVMKnownFunction(0xc032_4c77, "setParams(uint256,uint256)"),
        ],
        .sellLimit: [
            EVMKnownFunction(0xbc33_7182, "setMaxTx(uint256)"),
            EVMKnownFunction(0xec28_438a, "setMaxTxAmount(uint256)"),
            EVMKnownFunction(0xd543_dbeb, "setMaxTxPercent(uint256)"),
            EVMKnownFunction(0x5d00_44ca, "setMaxWallet(uint256)"),
            EVMKnownFunction(0xea16_44d5, "setMaxWalletSize(uint256)"),
            EVMKnownFunction(0x82bf_293c, "setMaxWalletPercent(uint256)"),
            EVMKnownFunction(0x203e_727e, "updateMaxTxnAmount(uint256)"),
            EVMKnownFunction(0xc18b_c195, "updateMaxWalletAmount(uint256)"),
            EVMKnownFunction(0x5932_ead1, "setCooldownEnabled(bool)"),
        ],
        .tradingSwitch: [
            EVMKnownFunction(0x8a8c_523c, "enableTrading()"),
            EVMKnownFunction(0xf275_f64b, "enableTrading(bool)"),
            EVMKnownFunction(0xc956_7bf9, "openTrading()"),
            EVMKnownFunction(0x8f70_ccf7, "setTrading(bool)"),
            EVMKnownFunction(0xc2e5_ec04, "setTradingEnabled(bool)"),
            EVMKnownFunction(0x379b_a1d9, "setTradingStatus(bool)"),
            EVMKnownFunction(0x2932_30b8, "startTrading()"),
        ],
        .mint: [
            EVMKnownFunction(0x40c1_0f19, "mint(address,uint256)"),
            EVMKnownFunction(0xa071_2d68, "mint(uint256)"),
            EVMKnownFunction(0x449a_52f8, "mintTo(address,uint256)"),
            // USDT (issue) e USDC (configureMinter).
            EVMKnownFunction(0xcc87_2b66, "issue(uint256)"),
            EVMKnownFunction(0x4e44_d956, "configureMinter(address,uint256)"),
        ],
        // burnFrom(address,uint256) fica de fora: o ERC20Burnable gasta a allowance que o
        // proprio dono do saldo deu.
        .burnOthers: [
            EVMKnownFunction(0x9dc2_9fac, "burn(address,uint256)"),
            EVMKnownFunction(0xf3bd_c228, "destroyBlackFunds(address)"),
            EVMKnownFunction(0xe2f7_2f03, "wipeFrozenAddress(address)"),
            EVMKnownFunction(0x33be_bb77, "forceTransfer(address,address,uint256)"),
            // ERC-1644 (controlador de token de valor mobiliario).
            EVMKnownFunction(0xf282_527a, "controllerTransfer(address,address,uint256,bytes,bytes)"),
            EVMKnownFunction(0x2bc6_acc3, "controllerRedeem(address,uint256,bytes,bytes)"),
        ],
        .upgrade: [
            EVMKnownFunction(0x3659_cfe6, "upgradeTo(address)"),
            EVMKnownFunction(0x4f1e_f286, "upgradeToAndCall(address,bytes)"),
            EVMKnownFunction(0x8f28_3970, "changeAdmin(address)"),
            EVMKnownFunction(0xd784_d426, "setImplementation(address)"),
            EVMKnownFunction(0x5aab_cad5, "upgradeBeaconToAndCall(address,bytes,bool)"),
        ],
        .reclaimOwnership: [
            EVMKnownFunction(0xdd46_7064, "lock(uint256)"),
            EVMKnownFunction(0xa69d_f4b5, "unlock()"),
            EVMKnownFunction(0x79ba_5097, "acceptOwnership()"),
            EVMKnownFunction(0xe30c_3978, "pendingOwner()"),
            EVMKnownFunction(0x4e71_e0c8, "claimOwnership()"),
            EVMKnownFunction(0x13af_4035, "setOwner(address)"),
        ],
    ]

    /// Todas as assinaturas do arquivo, para o teste do keccak.
    public static var all: [EVMKnownFunction] {
        tokenBasics + [approve, totalSupply, decimals, owner, getOwner, paused, transferOwnership, renounceOwnership, implementation]
            + EVMOwnerPower.allCases.flatMap { powers[$0] ?? [] }
    }

    /// Os 4 bytes do seletor, para o calldata de um `eth_call` sem argumento.
    public static func calldata(_ function: EVMKnownFunction) -> [UInt8] {
        let s = function.selector
        return [UInt8(s >> 24 & 0xff), UInt8(s >> 16 & 0xff), UInt8(s >> 8 & 0xff), UInt8(s & 0xff)]
    }
}

// MARK: Proxy

/// Os slots de armazenamento onde os proxies padrao guardam a implementacao e o admin.
public enum EVMProxySlots {
    /// EIP-1967: keccak256("eip1967.proxy.implementation") - 1.
    public static let implementation = [UInt8](hex: "360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc")!
    /// EIP-1967: keccak256("eip1967.proxy.admin") - 1.
    public static let admin = [UInt8](hex: "b53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103")!
    /// EIP-1967: keccak256("eip1967.proxy.beacon") - 1. A implementacao vem de
    /// `implementation()` no beacon.
    public static let beacon = [UInt8](hex: "a3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50")!
    /// O proxy antigo do OpenZeppelin (ZeppelinOS, o do USDC): keccak256("org.zeppelinos.proxy.implementation").
    public static let zeppelinImplementation = [UInt8](hex: "7050c9e0f4ca769c69bd3a8ef740bc37934f8e2c036e5a723fd8ee048ed3f8c3")!
    /// keccak256("org.zeppelinos.proxy.admin").
    public static let zeppelinAdmin = [UInt8](hex: "10d6a54a4754c8869d6886b5f5d7fbfa5b4522237ea5c60d11bc4e7a1ff9390b")!

    /// Os cinco, na ordem em que o leitor de rede pede.
    public static let all = [implementation, admin, beacon, zeppelinImplementation, zeppelinAdmin]

    /// O endereco numa palavra de 32 bytes de `eth_getStorageAt` ou `eth_call`: os 20
    /// bytes baixos, se os 12 altos forem zero. Zero e palavra de outro formato: nil.
    public static func address(inWord word: [UInt8]) -> EVMAddress? {
        guard word.count == 32, word[..<12].allSatisfy({ $0 == 0 }), let address = EVMAddress(bytes: Array(word[12...])),
              !address.isZero
        else { return nil }
        return address
    }
}

/// O tipo de proxy que o leitor reconheceu.
public enum EVMProxyKind: String, Sendable, Codable, Hashable {
    /// Clone minimo EIP-1167: aponta para uma implementacao fixa (o que ela faz pode nao ser).
    case minimalClone
    /// EIP-1967 com a implementacao no slot padrao.
    case eip1967
    /// EIP-1967 com beacon: a implementacao vem do beacon, cujo dono troca a de todos.
    case eip1967Beacon
    /// O proxy antigo do OpenZeppelin (ZeppelinOS).
    case zeppelinOS
    /// Slots vazios, e o proprio contrato diz a implementacao por `implementation()`.
    case implementationGetter

    /// So o clone minimo tem o endereco da implementacao fixo no codigo.
    public var isUpgradeable: Bool { self != .minimalClone }
}

/// Um salto de proxy, ja resolvido. Puro: o leitor de rede le as palavras e chama.
public struct EVMProxyReading: Sendable, Equatable {
    public let kind: EVMProxyKind
    /// A implementacao. Nil quando o beacon nao respondeu.
    public let implementation: EVMAddress?
    /// Quem pode trocar o codigo pelo proxy (no beacon, o `owner()` do beacon). Nil: o
    /// slot nao diz (no UUPS a troca e uma funcao da implementacao).
    public let admin: EVMAddress?
    /// O beacon, no EIP-1967 com beacon.
    public let beacon: EVMAddress?
    /// O codigo do proxy empurra a constante do slot de onde a implementacao saiu. Falso:
    /// o slot pode ser isca, e o DELEGATECALL ir para outro lugar.
    public let confirmed: Bool

    public init(kind: EVMProxyKind, implementation: EVMAddress?, admin: EVMAddress?, beacon: EVMAddress? = nil, confirmed: Bool = true) {
        self.kind = kind
        self.implementation = implementation
        self.admin = admin
        self.beacon = beacon
        self.confirmed = confirmed
    }

    /// As cinco palavras de `EVMProxySlots.all`, na mesma ordem, e o codigo que vai rodar.
    /// Vence o slot que o codigo empurra; sem nenhum empurrado, o primeiro preenchido
    /// (EIP-1967, beacon, ZeppelinOS), sem confirmacao. `requirePushedSlot`: so os slots
    /// que o codigo empurra (para o codigo de uma implementacao, que roda no armazenamento
    /// do primeiro endereco). Nenhum slot preenchido: nil.
    public static func resolve(words: [[UInt8]], code: EVMBytecodeScan, requirePushedSlot: Bool = false) -> EVMProxyReading? {
        guard words.count == EVMProxySlots.all.count else { return nil }
        let values = words.map(EVMProxySlots.address(inWord:))
        let candidates: [(index: Int, kind: EVMProxyKind, admin: EVMAddress?)] = [
            (0, .eip1967, values[1]), (2, .eip1967Beacon, values[1]), (3, .zeppelinOS, values[4]),
        ]
        for confirmedPass in [true, false] {
            if !confirmedPass, requirePushedSlot { break }
            for candidate in candidates {
                guard let value = values[candidate.index] else { continue }
                let pushed = code.pushedSlots.contains(EVMProxySlots.all[candidate.index])
                guard pushed == confirmedPass else { continue }
                // Slot empurrado, mas com um endereco fixo vivo no codigo: o DELEGATECALL pode
                // ir para ele. A implementacao do slot fica sem confirmacao.
                let confirmed = pushed && !code.pushesLiteralAddress
                if candidate.kind == .eip1967Beacon {
                    return EVMProxyReading(kind: .eip1967Beacon, implementation: nil, admin: candidate.admin, beacon: value, confirmed: confirmed)
                }
                return EVMProxyReading(kind: candidate.kind, implementation: value, admin: candidate.admin, confirmed: confirmed)
            }
        }
        return nil
    }

    /// Os slots com palavra nao nula que nao e endereco (bytes altos sujos): proxy fora do
    /// formato, ou isca. Indices em `EVMProxySlots.all`.
    public static func malformedSlots(words: [[UInt8]]) -> [Int] {
        words.indices.filter { words[$0].contains { $0 != 0 } && EVMProxySlots.address(inWord: words[$0]) == nil }
    }
}

/// Por que a cadeia de proxy nao chegou num codigo que se le.
public enum EVMProxyChainProblem: Sendable, Equatable {
    /// O salto nao diz a implementacao (beacon mudo).
    case unknownImplementation
    /// A implementacao nao tem codigo.
    case noCode(EVMAddress)
    /// A implementacao e delegacao EIP-7702, EOF ou grande demais.
    case notLegacy(EVMAddress)
    /// A cadeia volta para um endereco ja visto.
    case loop(EVMAddress)
    /// Mais saltos que `EVMContractEvidence.maxProxyHops`.
    case tooDeep
}

/// O dono do contrato, pelo `owner()` e pelo `getOwner()`.
public enum EVMOwnerReading: Sendable, Equatable {
    /// O contrato nao tem `owner()` nem `getOwner()`, ou as duas revertem.
    case notExposed
    /// A resposta nao e um endereco.
    case unread
    /// Zero ou `0x...dEaD`. Nao quer dizer que ninguem manda: o poder pode estar em
    /// outra variavel, num papel ou num dono pendente.
    case renounced
    case active(EVMAddress)

    /// 0x000000000000000000000000000000000000dEaD, o endereco de queima de costume.
    public static let dead = EVMAddress(uncheckedBytes: [UInt8](repeating: 0, count: 18) + [0xde, 0xad])

    /// A palavra de 32 bytes que `owner()` devolveu.
    public static func from(word: [UInt8]) -> EVMOwnerReading {
        guard word.count == 32, word[..<12].allSatisfy({ $0 == 0 }), let address = EVMAddress(bytes: Array(word[12...])) else { return .unread }
        if address.isZero || address == dead { return .renounced }
        return .active(address)
    }

    /// As leituras de `owner()` e `getOwner()` juntas: um dono ativo em qualquer uma vence.
    public static func combined(_ readings: [EVMOwnerReading]) -> EVMOwnerReading {
        if let active = readings.first(where: { if case .active = $0 { return true } else { return false } }) { return active }
        if readings.contains(.unread) { return .unread }
        if readings.contains(.renounced) { return .renounced }
        return .notExposed
    }
}

/// Tudo que a leitura de um contrato EVM juntou: o codigo, a cadeia de proxy e as sondas
/// baratas por `eth_call`. O veredito (`ContractRisk.assess`) e puro sobre isto.
public struct EVMContractEvidence: Sendable, Equatable {
    public let code: EVMBytecodeScan
    /// Os saltos de proxy, do endereco lido para dentro.
    public var proxies: [EVMProxyReading]
    /// O codigo de cada implementacao lida, na ordem dos saltos. O ultimo, com a cadeia
    /// inteira, e a logica que roda.
    public var implementationCodes: [EVMBytecodeScan]
    /// A cadeia parou antes de um codigo que se le.
    public var chainProblem: EVMProxyChainProblem?
    /// Slots de proxy com palavra fora do formato (indices em `EVMProxySlots.all`).
    public var malformedSlots: [Int]
    /// Slot de proxy preenchido num codigo sem DELEGATECALL: o slot nao manda em nada, e
    /// e estranho que exista.
    public var idleProxySlot: EVMAddress?
    /// Conta com delegacao EIP-7702: o codigo do contrato apontado.
    public var delegationCode: EVMBytecodeScan?
    public var owner: EVMOwnerReading
    /// `paused()`, quando o contrato tem.
    public var paused: Bool?
    public var decimals: Int?
    public var totalSupply: BigUInt?
    /// As sondas que existem no codigo e nao deram resposta (fontes sem acordo, rede, palavra
    /// fora do formato). Revert nao entra: a funcao so nao esta disponivel.
    public var unreadProbes: [String]
    /// A simulacao de compra e venda (`EVMSellSimulation`), para token fora da lista. Nil:
    /// nao rodou, e num token fora da lista isso e achado (`saleNotSimulated(.notRun)`).
    public var sale: EVMSellOutcome?

    /// Quantos saltos de proxy a leitura segue.
    public static let maxProxyHops = 3

    public init(
        code: EVMBytecodeScan, proxies: [EVMProxyReading] = [], implementationCodes: [EVMBytecodeScan] = [],
        chainProblem: EVMProxyChainProblem? = nil, malformedSlots: [Int] = [], idleProxySlot: EVMAddress? = nil,
        delegationCode: EVMBytecodeScan? = nil, owner: EVMOwnerReading = .notExposed, paused: Bool? = nil, decimals: Int? = nil,
        totalSupply: BigUInt? = nil, unreadProbes: [String] = [], sale: EVMSellOutcome? = nil
    ) {
        self.code = code
        self.proxies = proxies
        self.implementationCodes = implementationCodes
        self.chainProblem = chainProblem
        self.malformedSlots = malformedSlots
        self.idleProxySlot = idleProxySlot
        self.delegationCode = delegationCode
        self.owner = owner
        self.paused = paused
        self.decimals = decimals
        self.totalSupply = totalSupply
        self.unreadProbes = unreadProbes
        self.sale = sale
    }

    /// Todo codigo lido: o do endereco, o de cada implementacao e o da delegacao.
    public var scans: [EVMBytecodeScan] {
        [code] + implementationCodes + [delegationCode].compactMap { $0 }
    }

    /// As constantes de todo codigo lido juntas: as funcoes de admin ficam no proxy, as do
    /// token na implementacao.
    public var constants: Set<UInt32> {
        scans.reduce(into: Set<UInt32>()) { $0.formUnion($1.constants.union($1.selectors)) }
    }

    /// O codigo que roda de verdade, quando a leitura chegou nele: o do endereco, sem proxy;
    /// o da ultima implementacao, com a cadeia inteira. Nil: a cadeia parou antes.
    public var logic: EVMBytecodeScan? {
        if case .minimalClone = code.format, proxies.isEmpty { return nil }
        if proxies.isEmpty { return code }
        guard chainProblem == nil, implementationCodes.count == proxies.count else { return nil }
        return implementationCodes.last
    }

    /// As sondas por `eth_call` que valem para este codigo: so as funcoes que aparecem nele.
    /// `owner()` e `getOwner()` as duas, quando as duas existem.
    public static func probes(_ constants: Set<UInt32>) -> [EVMKnownFunction] {
        [EVMKnownFunctions.owner, EVMKnownFunctions.getOwner, EVMKnownFunctions.paused, EVMKnownFunctions.decimals, EVMKnownFunctions.totalSupply]
            .filter { constants.contains($0.selector) }
    }
}
