import EscaliburCore

/// Quem manda num mint da Solana: as autoridades de cunhagem e de congelamento, a de
/// taxa do Token-2022 e as extensoes que mudam uma transferencia. O veredito sai de
/// `ContractRisk.assess(solanaMint:)`.
///
/// Duas origens: os bytes crus da conta do mint (`decode`, layout do programa) e o
/// `jsonParsed` que o leitor de rede ja pede (`SolanaAccountParser.mintControl`).
public struct SolanaMintControl: Sendable, Equatable {
    public let program: SolanaTokenProgram
    /// Quem ainda pode criar token. Nil: ninguem (renunciada).
    public let mintAuthority: SolanaPublicKey?
    /// Quem pode congelar a conta de token de qualquer um. Nil: ninguem.
    public let freezeAuthority: SolanaPublicKey?
    /// Token-2022: quem pode mudar a taxa de transferencia, mesmo que hoje seja zero.
    public let transferFeeAuthority: SolanaPublicKey?
    /// Token-2022: quem pode pausar o token, mesmo que hoje nao esteja pausado.
    public let pauseAuthority: SolanaPublicKey?
    /// Token-2022: quem pode trocar o programa chamado em cada transferencia, mesmo sem
    /// programa hoje.
    public let transferHookAuthority: SolanaPublicKey?
    public let supply: UInt64?
    public let decimals: UInt8
    /// As extensoes que mudam uma transferencia, como o planejador as conhece.
    public let extensions: [SolanaMintExtension]

    public init(
        program: SolanaTokenProgram, mintAuthority: SolanaPublicKey?, freezeAuthority: SolanaPublicKey?,
        transferFeeAuthority: SolanaPublicKey?, pauseAuthority: SolanaPublicKey? = nil, transferHookAuthority: SolanaPublicKey? = nil,
        supply: UInt64?, decimals: UInt8, extensions: [SolanaMintExtension]
    ) {
        self.program = program
        self.mintAuthority = mintAuthority
        self.freezeAuthority = freezeAuthority
        self.transferFeeAuthority = transferFeeAuthority
        self.pauseAuthority = pauseAuthority
        self.transferHookAuthority = transferHookAuthority
        self.supply = supply
        self.decimals = decimals
        self.extensions = extensions
    }

    /// O mesmo, sem o supply: o que dois provedores tem de dar igual (o supply muda de um
    /// bloco para outro).
    public var withoutSupply: SolanaMintControl {
        SolanaMintControl(
            program: program, mintAuthority: mintAuthority, freezeAuthority: freezeAuthority, transferFeeAuthority: transferFeeAuthority,
            pauseAuthority: pauseAuthority, transferHookAuthority: transferHookAuthority, supply: nil, decimals: decimals, extensions: extensions
        )
    }

    public enum DecodeError: Error, Equatable, Sendable {
        case tooShort
        case notInitialized
        /// Token-2022: o byte de tipo depois do preenchimento nao e o de mint.
        case notAMint
        case malformedExtension
    }

    /// O tamanho do mint do Token (spl-token `Mint::LEN`): COption<Pubkey> de 4 + 32
    /// bytes, supply u64, decimals u8, is_initialized u8 e outro COption<Pubkey>.
    static let mintLength = 82
    /// No Token-2022 com extensoes, o mint e preenchido ate o tamanho de uma conta de
    /// token (165 bytes), vem um byte de tipo (1 = mint) e depois os TLVs: tipo u16, tamanho
    /// u16, valor (tudo little-endian).
    static let accountLength = 165

    /// Os tipos de extensao do Token-2022 (`ExtensionType` do spl-token-2022), os que a
    /// leitura usa. O resto e de exibicao ou nao muda uma transferencia, ou e desconhecido.
    enum ExtensionType: UInt16 {
        case transferFeeConfig = 1
        case mintCloseAuthority = 3
        case confidentialTransferMint = 4
        case defaultAccountState = 6
        case nonTransferable = 9
        case interestBearingConfig = 10
        case permanentDelegate = 12
        case transferHook = 14
        case confidentialTransferFeeConfig = 16
        case metadataPointer = 18
        case tokenMetadata = 19
        case groupPointer = 20
        case tokenGroup = 21
        case groupMemberPointer = 22
        case tokenGroupMember = 23
        case scaledUiAmount = 25
        case pausable = 26
    }

    /// Os que nao mudam uma transferencia comum: os mesmos de
    /// `SolanaAccountParser.harmlessExtensions` na leitura em `jsonParsed`.
    static let harmless: Set<ExtensionType> = [
        .mintCloseAuthority, .confidentialTransferMint, .interestBearingConfig, .confidentialTransferFeeConfig,
        .metadataPointer, .tokenMetadata, .groupPointer, .tokenGroup, .groupMemberPointer, .tokenGroupMember, .scaledUiAmount,
    ]

    /// O mint a partir dos bytes crus da conta (`getAccountInfo` com `base64`). `program`
    /// e o dono da conta, que o leitor ja conferiu.
    public static func decode(_ data: [UInt8], program: SolanaTokenProgram) throws -> SolanaMintControl {
        guard data.count >= mintLength else { throw DecodeError.tooShort }
        guard data[45] == 1 else { throw DecodeError.notInitialized }
        let mintAuthority = try optionalKey(data, at: 0)
        let supply = littleEndian(data[36..<44])
        let decimals = data[44]
        let freezeAuthority = try optionalKey(data, at: 46)
        var extensions: [SolanaMintExtension] = []
        var feeAuthority: SolanaPublicKey?, pauseAuthority: SolanaPublicKey?, hookAuthority: SolanaPublicKey?
        if program == .token2022, data.count > accountLength {
            guard data[accountLength] == 1 else { throw DecodeError.notAMint }
            var offset = accountLength + 1
            while offset + 4 <= data.count {
                let type = UInt16(littleEndian(data[offset..<offset + 2]))
                let length = Int(littleEndian(data[offset + 2..<offset + 4]))
                offset += 4
                // Tipo zero: o resto da conta e preenchimento.
                if type == 0 { break }
                guard offset + length <= data.count else { throw DecodeError.malformedExtension }
                let value = Array(data[offset..<offset + length])
                offset += length
                guard let known = ExtensionType(rawValue: type) else {
                    extensions.append(.unknown("type \(type)"))
                    continue
                }
                if harmless.contains(known) { continue }
                switch known {
                case .transferFeeConfig:
                    // Autoridade de config, de saque, valor retido, e as duas taxas (antiga e
                    // nova: epoca u64, maximo u64, pontos-base u16). Sem saber a epoca, vale a
                    // pior das duas, como na leitura em `jsonParsed`.
                    guard value.count == 108 else { throw DecodeError.malformedExtension }
                    feeAuthority = try nonZeroKey(Array(value[0..<32]))
                    let older = (maximum: littleEndian(value[80..<88]), points: UInt16(littleEndian(value[88..<90])))
                    let newer = (maximum: littleEndian(value[98..<106]), points: UInt16(littleEndian(value[106..<108])))
                    let points = max(older.points, newer.points)
                    if points > 0 {
                        extensions.append(.transferFee(basisPoints: points, maximumFee: BigUInt(max(older.maximum, newer.maximum))))
                    }
                case .permanentDelegate:
                    guard value.count == 32 else { throw DecodeError.malformedExtension }
                    if try nonZeroKey(value) != nil { extensions.append(.permanentDelegate) }
                case .transferHook:
                    guard value.count == 64 else { throw DecodeError.malformedExtension }
                    hookAuthority = try nonZeroKey(Array(value[0..<32]))
                    if try nonZeroKey(Array(value[32..<64])) != nil { extensions.append(.transferHook) }
                case .nonTransferable:
                    extensions.append(.nonTransferable)
                case .defaultAccountState:
                    guard value.count == 1 else { throw DecodeError.malformedExtension }
                    if value[0] == 2 { extensions.append(.defaultAccountStateFrozen) }
                case .pausable:
                    guard value.count == 33 else { throw DecodeError.malformedExtension }
                    pauseAuthority = try nonZeroKey(Array(value[0..<32]))
                    if value[32] != 0 { extensions.append(.paused) }
                default:
                    break
                }
            }
        }
        return SolanaMintControl(
            program: program, mintAuthority: mintAuthority, freezeAuthority: freezeAuthority, transferFeeAuthority: feeAuthority,
            pauseAuthority: pauseAuthority, transferHookAuthority: hookAuthority, supply: supply, decimals: decimals, extensions: extensions
        )
    }

    /// COption<Pubkey>: u32 de etiqueta (0 nenhum, 1 algum) e os 32 bytes.
    static func optionalKey(_ data: [UInt8], at offset: Int) throws -> SolanaPublicKey? {
        switch littleEndian(data[offset..<offset + 4]) {
        case 0: return nil
        case 1: return try SolanaPublicKey(bytes: Array(data[offset + 4..<offset + 36]))
        default: throw DecodeError.malformedExtension
        }
    }

    /// OptionalNonZeroPubkey do Token-2022: 32 zeros e nenhum.
    static func nonZeroKey(_ bytes: [UInt8]) throws -> SolanaPublicKey? {
        guard bytes.contains(where: { $0 != 0 }) else { return nil }
        return try SolanaPublicKey(bytes: bytes)
    }

    static func littleEndian(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        bytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }
}
