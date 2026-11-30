/// O numero de cada mensagem protobuf no fio (o `MessageType` de common/protob/messages.proto e o
/// `ThpMessageType` de messages-thp.proto do firmware). So as que este modulo manda ou recebe.
enum ColdMessageType: UInt16, Sendable, CaseIterable {
    case success = 2
    case failure = 3
    case getPublicKey = 11
    case publicKey = 12
    case signTx = 15
    case features = 17
    case cancel = 20
    case txRequest = 21
    case txAck = 22
    case buttonRequest = 26
    case buttonAck = 27
    case getAddress = 29
    case address = 30
    case getFeatures = 55
    case ethereumGetAddress = 56
    case ethereumAddress = 57
    case ethereumSignTx = 58
    case ethereumTxRequest = 59
    case ethereumTxAck = 60
    case stellarSignTx = 202
    case stellarTxOpRequest = 203
    case stellarGetAddress = 207
    case stellarAddress = 208
    case stellarCreateAccountOp = 210
    case stellarPaymentOp = 211
    case stellarManageSellOfferOp = 213
    case stellarChangeTrustOp = 216
    case stellarPathPaymentStrictSendOp = 223
    case stellarSignedTx = 230
    case cardanoGetPublicKey = 305
    case cardanoPublicKey = 306
    case cardanoGetAddress = 307
    case cardanoAddress = 308
    case cardanoTxItemAck = 313
    case cardanoTxWitnessRequest = 315
    case cardanoTxWitnessResponse = 316
    case cardanoTxHostAck = 317
    case cardanoTxBodyHash = 318
    case cardanoSignTxFinished = 319
    case cardanoSignTxInit = 320
    case cardanoTxInput = 321
    case cardanoTxOutput = 322
    case rippleGetAddress = 400
    case rippleAddress = 401
    case rippleSignTx = 402
    case rippleSignedTx = 403
    case ethereumGetPublicKey = 450
    case ethereumPublicKey = 451
    case ethereumSignTxEIP1559 = 452
    case ethereumSignTypedData = 464
    case ethereumTypedDataStructRequest = 465
    case ethereumTypedDataStructAck = 466
    case ethereumTypedDataValueRequest = 467
    case ethereumTypedDataValueAck = 468
    case ethereumTypedDataSignature = 469
    case solanaGetPublicKey = 900
    case solanaPublicKey = 901
    case solanaGetAddress = 902
    case solanaAddress = 903
    case solanaSignTx = 904
    case solanaTxSignature = 905
    case thpCreateNewSession = 1000
    case thpPairingRequest = 1008
    case thpPairingRequestApproved = 1009
    case thpSelectMethod = 1010
    case thpPairingPreparationsFinished = 1011
    case thpCredentialRequest = 1016
    case thpCredentialResponse = 1017
    case thpEndRequest = 1018
    case thpEndResponse = 1019
    case thpCodeEntryCommitment = 1024
    case thpCodeEntryChallenge = 1025
    case thpCodeEntryCpaceTrezor = 1026
    case thpCodeEntryCpaceHostTag = 1027
    case thpCodeEntrySecret = 1028
    case tronGetAddress = 2200
    case tronAddress = 2201
    case tronSignTx = 2202
    case tronSignature = 2203
    case tronContractRequest = 2204
    case tronTransferContract = 2205
    case tronTriggerSmartContract = 2206
    case nearGetPublicKey = 20100
    case nearPublicKey = 20101
    case nearGetAddress = 20102
    case nearAddress = 20103
    case nearSignTx = 20104
    case nearTxSignature = 20105
    case aptosGetPublicKey = 20110
    case aptosPublicKey = 20111
    case aptosGetAddress = 20112
    case aptosAddress = 20113
    case aptosSignTx = 20114
    case aptosTxSignature = 20115
    case suiGetPublicKey = 20120
    case suiPublicKey = 20121
    case suiGetAddress = 20122
    case suiAddress = 20123
    case suiSignTx = 20124
    case suiTxSignature = 20125
    case tonGetPublicKey = 20130
    case tonPublicKey = 20131
    case tonGetAddress = 20132
    case tonAddress = 20133
    case tonSignTx = 20134
    case tonTxSignature = 20135
    case polkadotGetPublicKey = 20140
    case polkadotPublicKey = 20141
    case polkadotGetAddress = 20142
    case polkadotAddress = 20143
    case polkadotSignTx = 20144
    case polkadotTxSignature = 20145
    case escaliburPedidoEntregar = 20000
    case escaliburPedidoEstado = 20001
    // 20002 (EscaliburResultadoBuscar) e 20003 (EscaliburResultado) estao reservados: a volta e por QR.
    case escaliburPedidoCancelar = 20004
    /// A foto da tela inicial (NFC-FORMATO 7.4).
    case escaliburImagemEntregar = 20005
    case escaliburImagemEstado = 20006

    /// O que o modulo manda ao aparelho, com o nome de mensagens.lock (firmware/../mensagens.lock): o aparelho
    /// da Escalibur so responde ao que esta la, e o teste `mensagensDoLock` confere esta lista contra o arquivo.
    /// `ButtonAck`, `TxAck` e `EthereumTxAck` entram no meio de um fluxo e nao sao pedidos (`inFlowReplies`).
    static let sentToDevice: [ColdMessageType: String] = [
        .getFeatures: "GetFeatures",
        .getAddress: "GetAddress",
        .getPublicKey: "GetPublicKey",
        .ethereumGetAddress: "EthereumGetAddress",
        .ethereumGetPublicKey: "EthereumGetPublicKey",
        .thpCreateNewSession: "ThpCreateNewSession",
        .cancel: "Cancel",
        .buttonAck: "ButtonAck",
        .thpPairingRequest: "ThpPairingRequest",
        .thpSelectMethod: "ThpSelectMethod",
        .thpCodeEntryChallenge: "ThpCodeEntryChallenge",
        .thpCodeEntryCpaceHostTag: "ThpCodeEntryCpaceHostTag",
        .thpCredentialRequest: "ThpCredentialRequest",
        .thpEndRequest: "ThpEndRequest",
        .signTx: "SignTx",
        .txAck: "TxAck",
        .ethereumSignTx: "EthereumSignTx",
        .ethereumSignTxEIP1559: "EthereumSignTxEIP1559",
        .ethereumTxAck: "EthereumTxAck",
        .solanaGetPublicKey: "SolanaGetPublicKey",
        .solanaGetAddress: "SolanaGetAddress",
        .tronGetAddress: "TronGetAddress",
        .rippleGetAddress: "RippleGetAddress",
        .stellarGetAddress: "StellarGetAddress",
        .cardanoGetPublicKey: "CardanoGetPublicKey",
        .cardanoGetAddress: "CardanoGetAddress",
        .escaliburPedidoEntregar: "EscaliburPedidoEntregar",
        .escaliburPedidoCancelar: "EscaliburPedidoCancelar",
        .escaliburImagemEntregar: "EscaliburImagemEntregar",
        .solanaSignTx: "SolanaSignTx",
        .nearGetPublicKey: "NearGetPublicKey",
        .nearGetAddress: "NearGetAddress",
        .aptosGetPublicKey: "AptosGetPublicKey",
        .aptosGetAddress: "AptosGetAddress",
        .suiGetPublicKey: "SuiGetPublicKey",
        .suiGetAddress: "SuiGetAddress",
        .tonGetPublicKey: "TonGetPublicKey",
        .tonGetAddress: "TonGetAddress",
        .polkadotGetPublicKey: "PolkadotGetPublicKey",
        .polkadotGetAddress: "PolkadotGetAddress",
        .nearSignTx: "NearSignTx",
        .aptosSignTx: "AptosSignTx",
        .suiSignTx: "SuiSignTx",
        .tonSignTx: "TonSignTx",
        .polkadotSignTx: "PolkadotSignTx",
        .tronSignTx: "TronSignTx",
        .tronTransferContract: "TronTransferContract",
        .tronTriggerSmartContract: "TronTriggerSmartContract",
        .rippleSignTx: "RippleSignTx",
        .stellarSignTx: "StellarSignTx",
        .stellarPaymentOp: "StellarPaymentOp",
        .stellarCreateAccountOp: "StellarCreateAccountOp",
        .stellarManageSellOfferOp: "StellarManageSellOfferOp",
        .stellarChangeTrustOp: "StellarChangeTrustOp",
        .stellarPathPaymentStrictSendOp: "StellarPathPaymentStrictSendOp",
        .cardanoSignTxInit: "CardanoSignTxInit",
        .cardanoTxInput: "CardanoTxInput",
        .cardanoTxOutput: "CardanoTxOutput",
        .cardanoTxWitnessRequest: "CardanoTxWitnessRequest",
        .cardanoTxHostAck: "CardanoTxHostAck",
        .ethereumSignTypedData: "EthereumSignTypedData",
        .ethereumTypedDataStructAck: "EthereumTypedDataStructAck",
        .ethereumTypedDataValueAck: "EthereumTypedDataValueAck",
    ]

    /// As respostas do host no meio de um fluxo do aparelho: nao abrem fluxo e por isso nao estao em mensagens.lock.
    static let inFlowReplies: Set<ColdMessageType> = [
        .buttonAck, .txAck, .ethereumTxAck, .tronTransferContract, .tronTriggerSmartContract, .stellarPaymentOp, .stellarCreateAccountOp,
        .stellarManageSellOfferOp, .stellarChangeTrustOp, .stellarPathPaymentStrictSendOp, .cardanoTxInput, .cardanoTxOutput, .cardanoTxWitnessRequest, .cardanoTxHostAck,
        .ethereumTypedDataStructAck, .ethereumTypedDataValueAck,
    ]
}

/// Uma mensagem codificada, pronta para o canal: o tipo e o protobuf.
struct ColdWireMessage: Equatable, Sendable {
    let type: UInt16
    let payload: [UInt8]

    init(_ type: ColdMessageType, _ build: (inout ProtoWriter) -> Void = { _ in }) {
        var w = ProtoWriter()
        build(&w)
        self.type = type.rawValue
        self.payload = w.bytes
    }

    init(rawType: UInt16, payload: [UInt8]) {
        self.type = rawType
        self.payload = payload
    }

    func reader() throws -> ProtoReader { try ProtoReader(payload) }
}

// MARK: Pedidos (host -> aparelho)

enum ColdRequests {
    /// O payload cifrado do HandshakeCompletionRequest: a credencial de reconexao, quando houver.
    static func handshakeCompletionPayload(credential: [UInt8]?) -> [UInt8] {
        var w = ProtoWriter()
        w.bytes(1, credential)
        return w.bytes
    }

    static func pairingRequest(hostName: String, appName: String) -> ColdWireMessage {
        ColdWireMessage(.thpPairingRequest) { $0.string(1, hostName); $0.string(2, appName) }
    }

    static func selectMethod(_ method: ColdPairingMethod) -> ColdWireMessage {
        ColdWireMessage(.thpSelectMethod) { $0.uint(1, UInt64(method.rawValue)) }
    }

    static func codeEntryChallenge(_ challenge: [UInt8]) -> ColdWireMessage {
        ColdWireMessage(.thpCodeEntryChallenge) { $0.bytes(1, challenge) }
    }

    static func codeEntryCpaceHostTag(publicKey: [UInt8], tag: [UInt8]) -> ColdWireMessage {
        ColdWireMessage(.thpCodeEntryCpaceHostTag) { $0.bytes(1, publicKey); $0.bytes(2, tag) }
    }

    static func credentialRequest(hostStaticPublicKey: [UInt8], autoconnect: Bool, credential: [UInt8]?) -> ColdWireMessage {
        ColdWireMessage(.thpCredentialRequest) {
            $0.bytes(1, hostStaticPublicKey)
            $0.bool(2, autoconnect)
            $0.bytes(3, credential)
        }
    }

    static let endRequest = ColdWireMessage(.thpEndRequest)
    static let buttonAck = ColdWireMessage(.buttonAck)
    static let cancel = ColdWireMessage(.cancel)
    static let getFeatures = ColdWireMessage(.getFeatures)

    /// Abre a carteira numa sessao. O campo 1 (passphrase) NUNCA sai daqui: o firmware da Escalibur recusa a
    /// passphrase vinda do host, ate vazia, e ela so e digitada no aparelho. `onDevice` pede a carteira com
    /// passphrase mesmo com a protecao desligada (o aparelho mostra o teclado).
    static func createSession(passphraseOnDevice: Bool, deriveCardano: Bool) -> ColdWireMessage {
        ColdWireMessage(.thpCreateNewSession) {
            $0.bool(2, passphraseOnDevice)
            $0.bool(3, deriveCardano)
        }
    }

    static func getAddress(path: [UInt32], coinName: String, show: Bool, scriptType: ColdScriptType, chunkify: Bool = false) -> ColdWireMessage {
        ColdWireMessage(.getAddress) {
            $0.repeatedUInt32(1, path)
            $0.string(2, coinName)
            $0.bool(3, show)
            $0.uint(5, UInt64(scriptType.rawValue))
            $0.bool(7, chunkify ? true : nil)
        }
    }

    static func getPublicKey(path: [UInt32], coinName: String, show: Bool, scriptType: ColdScriptType) -> ColdWireMessage {
        ColdWireMessage(.getPublicKey) {
            $0.repeatedUInt32(1, path)
            $0.bool(3, show)
            $0.string(4, coinName)
            $0.uint(5, UInt64(scriptType.rawValue))
        }
    }

    static func ethereumGetPublicKey(path: [UInt32], show: Bool) -> ColdWireMessage {
        ColdWireMessage(.ethereumGetPublicKey) {
            $0.repeatedUInt32(1, path)
            $0.bool(2, show)
        }
    }

    /// Solana, Tron, XRP e Stellar: o mesmo desenho (`address_n`, `show_display`).
    static func pathAndShow(_ type: ColdMessageType, path: [UInt32], show: Bool) -> ColdWireMessage {
        ColdWireMessage(type) {
            $0.repeatedUInt32(1, path)
            $0.bool(2, show)
        }
    }

    /// `CardanoGetPublicKey` com a derivacao ICARUS (1), a da CIP-3, a mesma da carteira quente.
    static func cardanoGetPublicKey(path: [UInt32], show: Bool) -> ColdWireMessage {
        ColdWireMessage(.cardanoGetPublicKey) {
            $0.repeatedUInt32(1, path)
            $0.bool(2, show)
            $0.uint(3, 1)
        }
    }

    static func ethereumGetAddress(path: [UInt32], show: Bool, chunkify: Bool = false) -> ColdWireMessage {
        ColdWireMessage(.ethereumGetAddress) {
            $0.repeatedUInt32(1, path)
            $0.bool(2, show)
            $0.bool(4, chunkify ? true : nil)
        }
    }
}

// MARK: Tipos publicos das respostas

/// Os metodos de pareamento do THP (`ThpPairingMethod`). O modulo so implementa o codigo digitado.
public enum ColdPairingMethod: UInt32, Sendable, Equatable {
    case skip = 1
    case codeEntry = 2
    case qrCode = 3
    case nfc = 4
}

/// `InputScriptType` do Bitcoin: so os que o app usa.
public enum ColdScriptType: UInt32, Sendable {
    case p2pkh = 0
    case p2wpkh = 3
    case p2shP2wpkh = 4
    case p2tr = 5
}

/// O que o aparelho anuncia na alocacao do canal (`ThpDeviceProperties`).
public struct ColdDeviceProperties: Sendable, Equatable {
    public let internalModel: String
    public let modelVariant: UInt32
    public let protocolVersion: (major: UInt32, minor: UInt32)
    public let pairingMethods: [ColdPairingMethod]

    public static func == (a: Self, b: Self) -> Bool {
        a.internalModel == b.internalModel && a.modelVariant == b.modelVariant
            && a.protocolVersion == b.protocolVersion && a.pairingMethods == b.pairingMethods
    }

    init(encoded: [UInt8]) throws {
        let r = try ProtoReader(encoded)
        internalModel = try r.required(1, r.string)
        modelVariant = try r.uint32(2) ?? 0
        protocolVersion = (try r.required(3, r.uint32), try r.required(4, r.uint32))
        pairingMethods = try r.repeatedUInt32(5).compactMap(ColdPairingMethod.init(rawValue:))
    }
}

/// A identidade e o estado do aparelho (`Features`), so os campos que o app mostra ou confere.
public struct ColdFeatures: Sendable, Equatable {
    public let vendor: String?
    public let version: (major: UInt32, minor: UInt32, patch: UInt32)
    public let deviceID: String?
    public let label: String?
    public let model: String?
    public let internalModel: String?
    public let initialized: Bool
    public let unlocked: Bool?
    public let bootloaderMode: Bool
    public let pinProtection: Bool?
    public let passphraseProtection: Bool?
    public let passphraseAlwaysOnDevice: Bool?
    /// O quarto numero da versao do firmware (`build_version`, campo 61): o contador de imagens publicadas da Escalibur Cold
    /// sobre a base (2.13.1.3 = base 2.13.1 e build 3). Decide para qual tela do aparelho o app manda a foto
    /// (`ColdPictureScreen`). `nil`: o aparelho nao informou.
    public let buildVersion: UInt32?
    /// A versao da Escalibur Cold (`escalibur_version`, campo 200, "0.1.0"): a que o app mostra como versao do firmware.
    /// `version` continua o numero da base (2.13.1), que o cabecalho e o bootloader conferem. Sem o campo, o firmware e
    /// anterior a 25/11/2026 (Versao junta 3): `nil`, e o app diz que a versao e antiga, sem inventar numero.
    public let escaliburVersion: String?
    /// A versao do pedido em lote que o aparelho le (`escalibur_batch`, campo 201, PROPOSTA ao firmware: 2 = o pacote v2 do
    /// lote.md com a volta ESCL). Nenhum firmware anuncia ainda (o `escalibur_version` continua "0.1.0" em todas as
    /// branches): sem o campo, nil, e o app assina uma a uma.
    public let escaliburBatch: UInt32?
    /// O lote do XRP Ledger e da Stellar que o aparelho le (`escalibur_batch_ledgers`, campo 202, lote-xrp-stellar.md 4): uma
    /// mascara, 1 = XRP (familia 06), 2 = Stellar (familia 07). Sem o campo, ou 0: uma a uma.
    public let escaliburBatchLedgers: UInt32?

    public static func == (a: Self, b: Self) -> Bool {
        a.vendor == b.vendor && a.version == b.version && a.deviceID == b.deviceID && a.label == b.label
            && a.model == b.model && a.internalModel == b.internalModel && a.initialized == b.initialized
            && a.unlocked == b.unlocked && a.bootloaderMode == b.bootloaderMode && a.pinProtection == b.pinProtection
            && a.passphraseProtection == b.passphraseProtection && a.passphraseAlwaysOnDevice == b.passphraseAlwaysOnDevice
            && a.escaliburVersion == b.escaliburVersion && a.escaliburBatch == b.escaliburBatch
            && a.escaliburBatchLedgers == b.escaliburBatchLedgers && a.buildVersion == b.buildVersion
    }

    init(_ r: ProtoReader) throws {
        vendor = try r.string(1)
        version = (try r.required(2, r.uint32), try r.required(3, r.uint32), try r.required(4, r.uint32))
        bootloaderMode = try r.bool(5) ?? false
        deviceID = try r.string(6)
        pinProtection = try r.bool(7)
        passphraseProtection = try r.bool(8)
        label = try r.string(10)
        initialized = try r.bool(12) ?? false
        unlocked = try r.bool(16)
        model = try r.string(21)
        passphraseAlwaysOnDevice = try r.bool(36)
        internalModel = try r.string(44)
        buildVersion = try r.uint32(61)
        escaliburVersion = try Self.escaliburVersion(r.string(200))
        escaliburBatch = try r.uint32(201)
        escaliburBatchLedgers = try r.uint32(202)
    }

    /// So o desenho de uma versao ("0.1.0", ate 32 caracteres de digitos e pontos): o texto vem do aparelho e vai para a
    /// tela do app. Fora disso a resposta e recusada (nunca mostrada como se fosse uma versao).
    static func escaliburVersion(_ text: String?) throws -> String? {
        guard let text else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard text.count <= 32, (2...4).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.count <= 6 && $0.allSatisfy { $0.isASCII && $0.isNumber } })
        else { throw ColdError.protocolViolation("versao da Escalibur malformada") }
        return text
    }
}

/// Um no BIP-32 publico (`PublicKey` com o `HDNodeType`): nunca vem chave privada.
public struct ColdPublicKey: Sendable, Equatable {
    public let depth: UInt32
    public let fingerprint: UInt32
    public let childNumber: UInt32
    public let chainCode: [UInt8]
    public let publicKey: [UInt8]
    public let xpub: String
    public let rootFingerprint: UInt32?

    init(depth: UInt32, fingerprint: UInt32, childNumber: UInt32, chainCode: [UInt8], publicKey: [UInt8], xpub: String,
         rootFingerprint: UInt32?) {
        self.depth = depth
        self.fingerprint = fingerprint
        self.childNumber = childNumber
        self.chainCode = chainCode
        self.publicKey = publicKey
        self.xpub = xpub
        self.rootFingerprint = rootFingerprint
    }

    /// `PublicKey` (Bitcoin) e `EthereumPublicKey` tem o no no campo 1 e o xpub no 2; so o primeiro tem o 3.
    init(_ r: ProtoReader) throws {
        let node = try ProtoReader(try r.required(1, r.bytes))
        // O campo 5 do HDNodeType e a chave privada: o aparelho nunca manda, e se mandasse a resposta e recusada.
        guard try node.bytes(5) == nil else { throw ColdError.protocolViolation("chave privada na resposta") }
        depth = try node.required(1, node.uint32)
        fingerprint = try node.required(2, node.uint32)
        childNumber = try node.required(3, node.uint32)
        chainCode = try node.required(4, node.bytes)
        publicKey = try node.required(6, node.bytes)
        xpub = try r.required(2, r.string)
        rootFingerprint = try r.uint32(3)
        guard chainCode.count == 32, publicKey.count == 33 else { throw ColdError.protocolViolation("no BIP-32 malformado") }
    }
}

/// Um pedido de confirmacao na tela do aparelho (`ButtonRequest`).
public struct ColdButtonRequest: Sendable, Equatable {
    public let code: UInt32?
    public let pages: UInt32?
    public let name: String?

    init(_ r: ProtoReader) throws {
        code = try r.uint32(1)
        pages = try r.uint32(2)
        name = try r.string(4)
    }

    /// `ButtonRequest_PassphraseEntry`: o aparelho esta mostrando o teclado da passphrase.
    public var isPassphraseEntry: Bool { code == 19 }
}

/// Uma recusa do aparelho (`Failure`).
public struct ColdFailure: Error, Sendable, Equatable {
    public let code: UInt32?
    public let message: String?

    init(_ r: ProtoReader) throws {
        code = try r.uint32(1)
        message = try r.string(2)
    }

    init(code: UInt32?, message: String?) {
        self.code = code
        self.message = message
    }

    public var isActionCancelled: Bool { code == 4 }
    public var isDataError: Bool { code == 3 }
    /// "Escalibur: allow this phone on the device first" (NFC-FORMATO 7.2, item 5): ainda sem a licenca para ler os
    /// enderecos, que o aparelho pede na tela quando o iPhone sai.
    public var isPermissionPending: Bool { isActionCancelled && (message?.contains("allow this phone") ?? false) }
    /// "Escalibur: allow this phone on Connect a phone first" (NFC-FORMATO 7.4, tela `05`, desde a 2.13.1.3): a recusa da
    /// foto de um celular pareado e ainda nao permitido em Menu, Tela inicial, Receber do celular. Ali o aparelho nao pergunta
    /// "Permitir": a permissao so se da em Conectar um celular. Tambem e `isPermissionPending` (o texto tem "allow this phone").
    public var isAllowOnConnectScreen: Bool { isPermissionPending && (message?.contains("on Connect a phone") ?? false) }
    /// `Failure_UnexpectedMessage`: o aparelho nao responde a esta mensagem por este canal (no NFC, so a lista do
    /// NFC-FORMATO 7.2 responde; o firmware pode ainda nao ter a rede).
    public var isUnexpectedMessage: Bool { code == 1 }
    /// "Escalibur: no screens during a tap" (NFC-FORMATO 7.2, item 4): o aparelho nao mostra tela com o iPhone encostado.
    public var isNoScreenDuringTap: Bool { isDataError && (message?.contains("no screens during a tap") ?? false) }
    /// "Escalibur: open the connect screen again" (NFC-FORMATO 7.2): a leitura chegou sem a carteira aberta pela tela de
    /// encostar do Menu (a tela abriu por outro caminho, ou fechou e voltou). So abrir de novo Conectar um celular resolve.
    public var isConnectScreenNeeded: Bool { isDataError && (message?.contains("open the connect screen") ?? false) }
}
