#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import EscaliburCore

/// A conversa com uma carteira fria da Escalibur (firmware proprio numa Trezor Safe 7) pelo THP.
///
/// Camadas (docs/cold-protocolo.md): transporte injetado (`ColdTransport`), THP camada 2 (ColdDevice+Link),
/// handshake Noise XX, pareamento por codigo digitado com CPace, credencial de reconexao, sessao e as
/// mensagens protobuf. Uma operacao por vez: chamar de novo antes de a anterior voltar da `ColdError.busy`.
///
/// O que este modulo nunca faz: mandar passphrase (o firmware recusa ate vazia; ela e digitada no aparelho),
/// pedir a frase de recuperacao ou chave privada, abrir rede ou radio, enxergar o cofre da carteira quente.
public actor ColdDevice {
    /// Em que ponto o canal esta, do lado do host.
    public enum Phase: Sendable, Equatable {
        case closed
        /// Handshake feito, aparelho sem credencial valida: falta o pareamento.
        case pairing
        /// Handshake feito com credencial aceita: falta o ThpEndRequest (e a confirmacao na tela).
        case credential
        /// Canal pronto para mensagens de aplicacao.
        case ready
    }

    /// O resultado de `connect`.
    public struct Connection: Sendable, Equatable {
        public let channel: UInt16
        public let properties: ColdDeviceProperties
        /// true quando o canal abriu com uma credencial guardada (sem codigo).
        public let reconnected: Bool
        /// true quando o aparelho aceitou a conexao sem pedir confirmacao na tela: o canal substituiu um canal
        /// ainda vivo do mesmo app (STATE_PAIRED_AUTOCONNECT, "Channel replacement" da especificacao), e as
        /// sessoes abertas nele continuam valendo.
        public let confirmedWithoutUser: Bool
        /// A chave estatica do aparelho, quando conhecida (credencial guardada ou recem-emitida).
        public let deviceStaticPublicKey: [UInt8]?
    }

    let transport: any ColdTransport
    let credentials: any ColdCredentialStore
    let host: ColdHostIdentity
    let interaction: any ColdInteraction
    var timing = LinkTiming()

    // Estado do canal.
    var channel: UInt16?
    var syncSend = false
    var syncReceive = false
    var reassembler = THPReassembler()
    var pendingFrame: THPFrame?
    var cipher: NoiseTransport?
    var handshakeHash: [UInt8] = []
    var phase: Phase = .closed
    var properties: ColdDeviceProperties?
    /// Quem anota o trafego (o registro de toques): nomes e tamanhos, nunca conteudo.
    var observer: (any ColdTrafficObserver)?
    private var sessionCounter: UInt8 = 0
    private var busy = false

    public init(transport: any ColdTransport, credentials: any ColdCredentialStore, host: ColdHostIdentity, interaction: any ColdInteraction) {
        self.transport = transport
        self.credentials = credentials
        self.host = host
        self.interaction = interaction
    }

    public var currentPhase: Phase { phase }

    /// Liga o registro do trafego (`ColdTapMeter`): cada mensagem e cada pacote, pelo nome e pelo tamanho.
    public func observe(_ observer: (any ColdTrafficObserver)?) { self.observer = observer }

    func note(_ event: ColdTrafficEvent) { observer?.coldTraffic(event) }

    /// O nome de uma mensagem de aplicacao no registro: o do protobuf, ou o numero quando o modulo nao a conhece.
    static func messageName(_ rawType: UInt16) -> String {
        ColdMessageType(rawValue: rawType).map { String(describing: $0) } ?? "tipo \(rawType)"
    }

    /// Prazos da camada 2 (os testes encurtam).
    func useTiming(_ t: LinkTiming) { timing = t }

    /// So para os testes da camada 2: um canal ja alocado, sem handshake.
    func assumeChannel(_ id: UInt16) {
        resetChannel()
        channel = id
    }

    /// So para os testes do toque: um canal ja em transporte cifrado (fase de pareamento), sem handshake.
    func assumeEncryptedChannel(_ id: UInt16, sendKey: [UInt8], receiveKey: [UInt8], handshakeHash: [UInt8], properties: ColdDeviceProperties) {
        resetChannel()
        channel = id
        cipher = NoiseTransport(sendKey: sendKey, receiveKey: receiveKey)
        self.handshakeHash = handshakeHash
        self.properties = properties
        phase = .pairing
    }

    /// So para os testes da foto: um canal ja pronto para mensagens (como depois do `ThpEndRequest`), sem handshake.
    func assumeReadyChannel(_ id: UInt16, sendKey: [UInt8], receiveKey: [UInt8], handshakeHash: [UInt8], properties: ColdDeviceProperties) {
        assumeEncryptedChannel(id, sendKey: sendKey, receiveKey: receiveKey, handshakeHash: handshakeHash, properties: properties)
        phase = .ready
    }

    // MARK: Uma operacao por vez

    /// O ator e reentrante em cada `await`: sem esta trava, duas chamadas misturariam os bits de sequencia.
    func exclusive<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        guard !busy else { throw ColdError.busy }
        busy = true
        defer { busy = false }
        return try await body()
    }

    // MARK: Conexao

    /// Aloca um canal, faz o handshake e, se o aparelho nao reconhece este app, o pareamento por codigo
    /// (pedindo o codigo a `interaction`) e a credencial de reconexao, que vai para `credentials`. Com
    /// credencial aceita, o aparelho pede a confirmacao da conexao na tela.
    ///
    /// `allowPairing` falso: um aparelho que nao reconhece este app leva `ColdError.notPaired` em vez do pareamento
    /// (buscar as contas de uma carteira ja conectada nunca vira um pareamento novo). `expectedDevice`: a chave estatica
    /// do aparelho desta carteira; outro aparelho pareado leva `ColdError.wrongDevice` antes da terceira mensagem.
    @discardableResult
    public func connect(tryToUnlock: Bool = true, allowPairing: Bool = true, expectedDevice: [UInt8]? = nil) async throws -> Connection {
        try await exclusive {
            do {
                return try await connectLocked(tryToUnlock: tryToUnlock, allowPairing: allowPairing, expectedDevice: expectedDevice)
            } catch {
                resetChannel()
                throw error
            }
        }
    }

    private func connectLocked(tryToUnlock: Bool, allowPairing: Bool, expectedDevice: [UInt8]?) async throws -> Connection {
        resetChannel()
        let (cid, prologue) = try await allocateChannel()
        let props = try ColdDeviceProperties(encoded: prologue)
        channel = cid
        properties = props

        // Handshake: -> e; <- e, ee, s, es; -> s, se.
        var noise = NoiseXXInitiator(prologue: prologue)
        let first = try noise.writeMessage1(payload: [tryToUnlock ? 1 : 0])
        note(.message(.toDevice, name: "HandshakeInitiationRequest", bytes: first.count))
        try await sendReliable(kind: THPControl.handshakeInitRequest, payload: first)
        let second = try await receiveReliable(timeout: tryToUnlock ? timing.userResponse : timing.quickResponse)
        note(.message(.fromDevice, name: "HandshakeInitiationResponse", bytes: second.data.count))
        guard THPControl.kind(second.control) == THPControl.handshakeInitResponse else {
            throw ColdError.protocolViolation("esperava HandshakeInitiationResponse")
        }
        guard try noise.readMessage2(second.data).isEmpty,
              let masked = noise.remoteStatic, let deviceEphemeral = noise.remoteEphemeral else {
            throw ColdError.protocolViolation("HandshakeInitiationResponse malformado")
        }

        let records = try await credentials.pairingRecords()
        let known = records.first { $0.matches(maskedStaticKey: masked, deviceEphemeralKey: deviceEphemeral) }
        if let expectedDevice {
            // Outro aparelho pareado com este app, ou um que este app nao conhece: nada segue para ele.
            guard let known else { throw Self.unknownDeviceError(allowPairing: allowPairing, expectedDevice: expectedDevice, records: records) }
            guard Hash.constantTimeEqual(known.deviceStaticPublicKey, expectedDevice) else { throw ColdError.wrongDevice }
        }
        let hostStatic = try known?.hostStaticPrivateKey ?? SecureBytes.random(count: 32)
        let staticKey = try ColdCrypto.privateKey(hostStatic)
        let payload = ColdRequests.handshakeCompletionPayload(credential: known?.credential)
        let (third, transportCiphers) = try noise.writeMessage3(staticKey: staticKey, payload: payload)
        note(.message(.toDevice, name: "HandshakeCompletionRequest", bytes: third.count))
        try await sendReliable(kind: THPControl.handshakeCompletionRequest, payload: third)
        handshakeHash = noise.handshakeHash
        cipher = transportCiphers

        let fourth = try await receiveReliable(timeout: timing.quickResponse)
        note(.message(.fromDevice, name: "HandshakeCompletionResponse", bytes: fourth.data.count))
        guard THPControl.kind(fourth.control) == THPControl.handshakeCompletionResponse else {
            throw ColdError.protocolViolation("esperava HandshakeCompletionResponse")
        }
        guard var c = cipher else { throw ColdError.notConnected }
        let state = try c.decrypt(fourth.data)
        cipher = c
        guard state.count == 1, state[0] <= 2 else { throw ColdError.protocolViolation("estado de pareamento invalido") }

        if state[0] == 0 {
            try Self.credentialRejected(allowPairing: allowPairing)
            phase = .pairing
            let record = try await pairByCode(hostStatic: hostStatic, maskedStaticKey: masked, deviceEphemeralKey: deviceEphemeral)
            try await finishCredentialPhase()
            return Connection(channel: cid, properties: props, reconnected: false, confirmedWithoutUser: false,
                              deviceStaticPublicKey: record.deviceStaticPublicKey)
        }
        guard let known else { throw ColdError.protocolViolation("aparelho diz pareado sem credencial") }
        phase = .credential
        try await finishCredentialPhase()
        return Connection(channel: cid, properties: props, reconnected: true, confirmedWithoutUser: state[0] == 2,
                          deviceStaticPublicKey: known.deviceStaticPublicKey)
    }

    /// Nenhuma credencial guardada casou com o aparelho que respondeu a um pedido para `expectedDevice`. Este iPhone tem a
    /// credencial de `expectedDevice`: entao respondeu outro aparelho (`wrongDevice`), e nada muda aqui. Nao tem: este
    /// iPhone nao esta mais conectado a ele (`notPaired`), e so um pareamento novo resolve.
    static func unknownDeviceError(allowPairing: Bool, expectedDevice: [UInt8], records: [ColdPairingRecord]) -> ColdError {
        guard !allowPairing else { return .wrongDevice }
        let hasExpected = records.contains { Hash.constantTimeEqual($0.deviceStaticPublicKey, expectedDevice) }
        return hasExpected ? .wrongDevice : .notPaired
    }

    /// Estado 0: o aparelho nao aceitou a credencial (foi apagado, restaurado ou invalidou as credenciais), este app nao
    /// mandou nenhuma, ou o aparelho teve um erro interno ao conferir (o firmware responde o mesmo estado). Por isso a
    /// credencial guardada NAO sai daqui (pentest final, 07/12/2026): um estado 0 passageiro apagava um pareamento bom. Sem
    /// `allowPairing`, o pedido para em `notPaired` e o item fica; com ele segue o pareamento por codigo, e o `save` do
    /// registro novo grava por cima do mesmo item (a de antes so sai quando a nova existe). Apagar e so por acao do dono:
    /// esquecer a carteira, `ColdPairingRecovery.forgetOrphans` e o "Conectar de novo" da tela.
    static func credentialRejected(allowPairing: Bool) throws {
        guard allowPairing else { throw ColdError.notPaired }
    }

    /// ThpEndRequest: sai da fase de credencial. Com credencial sem `autoconnect` o aparelho mostra
    /// "Conectar {app} em {host}?" e so responde depois da confirmacao.
    private func finishCredentialPhase() async throws {
        _ = try await call(session: 0, ColdRequests.endRequest, expecting: .thpEndResponse)
        phase = .ready
    }

    func resetChannel() {
        channel = nil
        syncSend = false
        syncReceive = false
        reassembler = THPReassembler()
        pendingFrame = nil
        cipher = nil
        handshakeHash = []
        phase = .closed
        sessionCounter = 0
    }

    /// Esquece o canal deste lado (o aparelho libera o canal por conta propria, o mais antigo primeiro).
    public func disconnect() {
        guard !busy else { return }
        resetChannel()
    }

    // MARK: Mensagens cifradas

    @discardableResult
    func send(session: UInt8, _ message: ColdWireMessage, userStep: ColdUserStep? = nil) async throws -> ColdUserStepDelivery {
        guard var c = cipher else { throw ColdError.notConnected }
        note(.message(.toDevice, name: Self.messageName(message.type), bytes: message.payload.count))
        let plaintext = [session, UInt8(message.type >> 8), UInt8(message.type & 0xFF)] + message.payload
        let encrypted = try c.encrypt(plaintext)
        cipher = c
        return try await sendReliable(kind: THPControl.encryptedTransport, payload: encrypted, userStep: userStep)
    }

    func receive(session: UInt8, timeout: Duration) async throws -> ColdWireMessage {
        while true {
            let frame = try await receiveReliable(timeout: timeout)
            guard THPControl.kind(frame.control) == THPControl.encryptedTransport else {
                throw ColdError.protocolViolation("mensagem fora do transporte cifrado")
            }
            guard var c = cipher else { throw ColdError.notConnected }
            let plaintext = try c.decrypt(frame.data)
            cipher = c
            guard plaintext.count >= 3 else { throw ColdError.protocolViolation("mensagem curta demais") }
            note(.message(.fromDevice, name: Self.messageName(UInt16(plaintext[1]) << 8 | UInt16(plaintext[2])), bytes: plaintext.count - 3))
            // Resposta de outra sessao (de uma operacao que ja foi abandonada) e descartada.
            guard plaintext[0] == session else { continue }
            return ColdWireMessage(rawType: UInt16(plaintext[1]) << 8 | UInt16(plaintext[2]), payload: Array(plaintext[3...]))
        }
    }

    /// Manda um pedido e espera a resposta do tipo `expecting`. No meio, cada ButtonRequest leva ButtonAck e
    /// avisa `interaction` (o aparelho espera o usuario); Failure vira `ColdError.device`.
    ///
    /// `userStep`: a resposta depende do dono na tela do aparelho; `interaction` fica sabendo logo depois do envio, uma
    /// vez so. Pelos toques do NFC: se o toque caiu depois de o pedido ter sido aceito inteiro e antes do ACK, o transporte
    /// ja passou o toque ao dono, e o ACK repetido do toque seguinte nao avisa de novo; se o ACK so chegou num toque seguinte,
    /// o aparelho pode ja ter respondido, e o toque so acaba se a resposta nao estiver na fila (`userStepLinger`).
    func call(session: UInt8, _ message: ColdWireMessage, expecting: ColdMessageType, userStep: ColdUserStep? = nil) async throws -> ProtoReader {
        var early: ColdWireMessage?
        if let userStep {
            switch try await send(session: session, message, userStep: userStep) {
            case .acknowledged: await interaction.deviceWillWaitForUser(userStep)
            case .handedOver: break
            case .acknowledgedInLaterTap: early = try await lingerForReply(session: session, userStep: userStep)
            }
        } else {
            try await send(session: session, message)
        }
        while true {
            let reply: ColdWireMessage
            if let first = early {
                reply = first
                early = nil
            } else {
                reply = try await receive(session: session, timeout: timing.userResponse)
            }
            switch reply.type {
            case expecting.rawValue:
                return try reply.reader()
            case ColdMessageType.buttonRequest.rawValue:
                let request = try ColdButtonRequest(reply.reader())
                try await send(session: session, ColdRequests.buttonAck)
                await interaction.deviceIsWaitingForUser(request, channel: channel ?? 0)
            case ColdMessageType.failure.rawValue:
                throw ColdError.device(try ColdFailure(reply.reader()))
            default:
                throw ColdError.protocolViolation("resposta inesperada do tipo \(reply.type)")
            }
        }
    }

    /// O ACK de um pedido do dono chegou num toque seguinte ao do primeiro envio. Se o aparelho ja recebeu o pedido num
    /// toque anterior, o dono pode ja ter confirmado e a resposta esta na fila: ela volta daqui, e o toque segue sem pedir a
    /// confirmacao de novo. Se nao, o toque acaba como no ACK do primeiro toque (o cartao que cala tambem conta).
    private func lingerForReply(session: UInt8, userStep: ColdUserStep) async throws -> ColdWireMessage? {
        guard let taps = transport as? ColdTapTransport else {
            await interaction.deviceWillWaitForUser(userStep)
            return nil
        }
        await taps.userStepLinger(userStep)
        let reply: ColdWireMessage?
        do {
            reply = try await receive(session: session, timeout: timing.userStepLinger)
        } catch ColdTransportError.timeout {
            reply = nil
        } catch {
            _ = await taps.userStepSettle()
            throw error
        }
        let delivery = await taps.userStepSettle()
        if reply == nil && delivery != .handedOver { await interaction.deviceWillWaitForUser(userStep) }
        return reply
    }

    // MARK: Sessao

    /// Abre a carteira numa sessao nova. Sem passphrase do host, nunca: com a protecao ligada, o aparelho pede a
    /// passphrase na tela dele; `passphraseOnDevice` pede o teclado mesmo com a protecao desligada. `deriveCardano`: o
    /// aparelho deriva tambem a mestra Icarus (CIP-3) para as chaves da Cardano.
    public func openSession(passphraseOnDevice: Bool = false, deriveCardano: Bool = false) async throws -> ColdSession {
        try await exclusive {
            guard phase == .ready else { throw ColdError.notConnected }
            sessionCounter = sessionCounter == UInt8.max ? 1 : sessionCounter + 1
            let id = sessionCounter
            _ = try await call(session: id, ColdRequests.createSession(passphraseOnDevice: passphraseOnDevice, deriveCardano: deriveCardano), expecting: .success)
            return ColdSession(id: id)
        }
    }
}

/// Uma carteira aberta no aparelho (uma passphrase, ou nenhuma). So um numero: a passphrase nunca passa pelo app.
public struct ColdSession: Sendable, Equatable {
    public let id: UInt8
}
