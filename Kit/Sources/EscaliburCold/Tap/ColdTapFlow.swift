import EscaliburChains
import EscaliburCore
import Foundation

/// O que a tela mostra entre um toque e outro. Quem decide e a conversa com o aparelho, nao um roteiro fixo: o
/// pareamento leva 3 toques, ou mais quando o aparelho pede o PIN na hora (firmware de 24/11/2026); buscar as contas
/// leva 2, ou 1 quando o aparelho troca o canal sem perguntar.
public enum ColdTapStage: Sendable, Equatable {
    /// Encoste para o toque `step`.
    case tap(step: Int)
    /// O aparelho espera o dono na tela dele (digitar o PIN e confirmar a conexao). Depois, o toque `step`.
    case confirmOnDevice(step: Int, screen: String?)
    /// O aparelho pergunta na tela se este iPhone pode ler os enderecos. Depois, o toque `step`.
    case allowOnDevice(step: Int)
    /// O aparelho mostra o codigo de 6 digitos. Depois de digitado, o toque `step`.
    case enterCode(step: Int)
    /// O toque caiu no meio (saiu de perto, prazo do iOS, aparelho sem a tela aberta). Encoste de novo para o toque `step`.
    case interrupted(ColdNFCError, step: Int)
}

/// Uma conversa por toques: o transporte do NFC, o `ColdInteraction` que fecha o toque quando o aparelho espera o
/// dono, e o registro de cada toque. Um pedido por objeto (parear, ou buscar as contas).
public final class ColdTapFlow: ColdInteraction, Sendable {
    public let purpose: ColdTapPurpose
    public let transport: ColdTapTransport
    private let state: FlowState

    /// `stages`: cada mudanca de etapa, para a tela.
    public init(purpose: ColdTapPurpose, pollInterval: Duration = .milliseconds(15),
                stages: @escaping @Sendable (ColdTapStage) async -> Void) {
        let state = FlowState(purpose: purpose, stages: stages)
        self.purpose = purpose
        self.state = state
        self.transport = ColdTapTransport(pollInterval: pollInterval,
                                          onTapEnded: { await state.tapEnded($0) },
                                          onInterrupted: { await state.interrupted($0) },
                                          onHandedOver: { userStep in await state.publish { ColdTapFlow.waiting(userStep, step: $0) } })
    }

    /// Os toques deste pedido, para o registro (o pareamento ainda sem carteira: `walletID` nil).
    public func records() async -> [ColdTapRecord] { await state.records }

    /// O toque em que a conversa esta.
    public func currentStep() async -> Int { await state.step }

    /// O codigo digitado pelo dono, na etapa `enterCode`.
    public func provideCode(_ code: String) async { await state.provideCode(code) }

    // MARK: ColdInteraction

    public func deviceIsWaitingForUser(_ request: ColdButtonRequest, channel: UInt16) async {
        await transport.endTap(.completed)
        await state.publish { .confirmOnDevice(step: $0, screen: request.name) }
    }

    public func deviceWillWaitForUser(_ step: ColdUserStep) async {
        await transport.endTap(.completed)
        await state.publish { Self.waiting(step, step: $0) }
    }

    /// A etapa da tela enquanto o aparelho espera o dono (`userStep`); depois, o toque `step`.
    static func waiting(_ userStep: ColdUserStep, step: Int) -> ColdTapStage {
        switch userStep {
        case .approvePairing: return .confirmOnDevice(step: step, screen: "pairing")
        }
    }

    public func pairingCode(channel: UInt16) async throws -> String {
        await transport.endTap(.completed)
        return try await state.askCode()
    }

    // MARK: Pedidos

    /// Parear com uma Escalibur Cold que ainda nao conhece este app: o pedido, a confirmacao no aparelho, o codigo
    /// e a gravacao da credencial em `credentials` (no app, o Keychain deste iPhone). Com o aparelho ja pareado, a
    /// credencial guardada vale e nao ha codigo (`Connection.reconnected`).
    public func pair(credentials: any ColdCredentialStore, host: ColdHostIdentity) async throws -> ColdDevice.Connection {
        let device = ColdDevice(transport: transport, credentials: credentials, host: host, interaction: self)
        await device.observe(transport.meter)
        await state.publish { .tap(step: $0) }
        return try await finish(device) { try await device.connect() }
    }

    /// Buscar as chaves publicas das contas de um aparelho ja pareado (`expectedDevice`, a chave estatica dele). Nunca
    /// vira um pareamento novo: aparelho que esqueceu este app leva `ColdError.notPaired`.
    public func readAccounts(credentials: any ColdCredentialStore, host: ColdHostIdentity, expectedDevice: [UInt8]) async throws -> ColdAccounts {
        try await readPairedAccounts(credentials: credentials, host: host, expectedDevice: expectedDevice).accounts
    }

    /// Abrir a sessao da fria (decisao do dono, 29/11/2026): as contas de um aparelho ja pareado com este iPhone, e a chave
    /// estatica de quem respondeu. Com `expectedDevice`, so aquele aparelho (outro leva `ColdError.wrongDevice`); sem ele,
    /// qualquer um com credencial guardada aqui (o dono com mais de uma Escalibur Cold encosta a que quer abrir). Nunca vira
    /// um pareamento novo: o aparelho que este iPhone nao conhece, ou que esqueceu este iPhone, leva `ColdError.notPaired`.
    public func readPairedAccounts(credentials: any ColdCredentialStore, host: ColdHostIdentity,
                                   expectedDevice: [UInt8]?) async throws -> (device: [UInt8], accounts: ColdAccounts) {
        let device = ColdDevice(transport: transport, credentials: credentials, host: host, interaction: self)
        await device.observe(transport.meter)
        await state.publish { .tap(step: $0) }
        while true {
            do {
                return try await finish(device) {
                    let connection = try await device.connect(allowPairing: false, expectedDevice: expectedDevice)
                    guard let key = connection.deviceStaticPublicKey else { throw ColdError.notPaired }
                    let features = try await device.features()
                    // Cardano so com a mestra Icarus derivada na sessao (NFC-FORMATO 7.2).
                    let session = try await device.openSession(deriveCardano: true)
                    var accounts = try await device.readAccounts(in: session)
                    accounts.firmware = features.escaliburVersion
                    accounts.firmwareBase = "\(features.version.major).\(features.version.minor).\(features.version.patch)"
                    accounts.firmwareBuild = features.buildVersion
                    // A mesma leitura das contas: com a passphrase ligada, elas sao as da carteira com passphrase.
                    accounts.passphrase = features.passphraseProtection
                    accounts.batchVersion = features.escaliburBatch
                    accounts.ledgerBatches = features.escaliburBatchLedgers
                    return (key, accounts)
                }
            } catch ColdError.device(let failure) where failure.isPermissionPending {
                // O aparelho pede a licenca quando o iPhone sai; o proximo toque le, num canal novo.
                await state.publish { .allowOnDevice(step: $0) }
            }
        }
    }

    /// Conferir no aparelho o endereco de recebimento de `chain` (galeria D): um toque, o aparelho calcula o endereco
    /// sozinho e o mostra na tela dele ("Confira com o app"); o app compara tambem o que voltou com o que guardou. Pelo
    /// NFC o aparelho nao mostra tela com o iPhone encostado (NFC-FORMATO 7.2, item 4): ate o firmware mostrar o endereco
    /// depois do toque, o pedido volta `ColdError.device` com `isNoScreenDuringTap`.
    public func checkAddress(_ chain: Chain, credentials: any ColdCredentialStore, host: ColdHostIdentity,
                             expectedDevice: [UInt8]) async throws -> String {
        let device = ColdDevice(transport: transport, credentials: credentials, host: host, interaction: self)
        await device.observe(transport.meter)
        await state.publish { .tap(step: $0) }
        return try await finish(device) {
            try await device.connect(allowPairing: false, expectedDevice: expectedDevice)
            let session = try await device.openSession(deriveCardano: chain.family == .cardano)
            return try await device.address(chain, showOnDevice: true, in: session)
        }
    }

    /// Toque 1 de uma assinatura: entregar o pedido inteiro (PEDIDO-FORMATO 6.1), num canal novo com a credencial, na
    /// sessao 0. `resume`: um toque anterior caiu no meio, e o aparelho diz de onde continuar. `returnKey`: a chave publica
    /// da volta por QR deste pedido (`ColdQRReturn.publicKey`); a assinatura volta pela camera, nao por outro toque.
    public func deliver(_ order: ColdOrder, resume: Bool, returnKey: [UInt8], credentials: any ColdCredentialStore, host: ColdHostIdentity,
                        expectedDevice: [UInt8]) async throws -> ColdOrderDelivery {
        let package = try ColdOrderWire.package(order)
        let device = ColdDevice(transport: transport, credentials: credentials, host: host, interaction: self)
        await device.observe(transport.meter)
        await state.publish { .tap(step: $0) }
        return try await finish(device) {
            try await device.connect(allowPairing: false, expectedDevice: expectedDevice)
            return try await device.deliver(package: package, resume: resume, returnKey: returnKey)
        }
    }

    /// Toque 1 de um lote (`ColdBatch.package`, pacote v2): o mesmo transporte da entrega de um pedido, com o pacote pronto.
    public func deliver(package: [UInt8], resume: Bool, returnKey: [UInt8], credentials: any ColdCredentialStore, host: ColdHostIdentity,
                        expectedDevice: [UInt8]) async throws -> ColdOrderDelivery {
        let device = ColdDevice(transport: transport, credentials: credentials, host: host, interaction: self)
        await device.observe(transport.meter)
        await state.publish { .tap(step: $0) }
        return try await finish(device) {
            try await device.connect(allowPairing: false, expectedDevice: expectedDevice)
            return try await device.deliver(package: package, resume: resume, returnKey: returnKey)
        }
    }

    /// A foto da tela inicial (NFC-FORMATO 7.4): um canal novo com a credencial, na tela Conectar um celular, e as partes
    /// a partir do que o aparelho ja tem. O toque que cai no meio nao derruba a conversa: o canal THP fica, o transporte
    /// espera o proximo toque (`ColdTapTransport.attach`, na mesma folha ou noutra) e a parte segue pela retransmissao do
    /// THP, sem handshake de novo. Se o canal morreu do lado do aparelho (a tela de encostar fechou e abriu, o laco dele
    /// reiniciou), um canal novo com a mesma credencial, ate `pictureReconnects` vezes, e o envio segue do `recebidos`. Sem a
    /// licenca deste iPhone no aparelho, `ColdError.device` com `isPermissionPending`: o aparelho pede a licenca quando o
    /// iPhone sai. `progress`: o que o aparelho ja confirmou e a parte que vai.
    public func sendPicture(_ picture: ColdPreparedPicture, credentials: any ColdCredentialStore, host: ColdHostIdentity,
                            expectedDevice: [UInt8],
                            progress: @escaping @Sendable (ColdPictureProgress) async -> Void) async throws -> ColdPictureDelivery {
        try await sendPicture(picture, device: ColdDevice(transport: transport, credentials: credentials, host: host, interaction: self),
                              connect: { _ = try await $0.connect(allowPairing: false, expectedDevice: expectedDevice) }, progress: progress)
    }

    /// Quantos canais novos a foto abre sozinha quando o do aparelho morre no meio (cada um e um handshake inteiro).
    static let pictureReconnects = 2

    /// `connect`: o canal com a credencial (no app, o handshake de sempre; nos testes, um canal de mentira).
    func sendPicture(_ picture: ColdPreparedPicture, device: ColdDevice, connect: @escaping @Sendable (ColdDevice) async throws -> Void,
                     progress: @escaping @Sendable (ColdPictureProgress) async -> Void) async throws -> ColdPictureDelivery {
        await device.observe(transport.meter)
        await state.publish { .tap(step: $0) }
        return try await finish(device) {
            var reconnects = 0
            while true {
                do {
                    try await connect(device)
                    return try await device.deliverPicture(picture, progress: progress)
                } catch where Self.channelLost(error) && reconnects < Self.pictureReconnects {
                    // A mesma conferencia de antes (credencial guardada, o aparelho desta carteira): so o canal e novo.
                    reconnects += 1
                }
            }
        }
    }

    /// O aparelho nao conhece mais o canal deste iPhone (`UNALLOCATED_CHANNEL`), perdeu o passo das chaves dele
    /// (`DECRYPTION_FAILED`), ou nunca confirmou a mensagem: so um canal novo segue.
    static func channelLost(_ error: Error) -> Bool {
        switch error {
        case ColdError.transport(let code): return code == .unallocatedChannel || code == .decryptionFailed
        case ColdError.noAcknowledgement: return true
        default: return false
        }
    }

    /// Roda o pedido e fecha o ultimo toque, com o desfecho certo no registro.
    private func finish<T: Sendable>(_ device: ColdDevice, _ body: () async throws -> T) async throws -> T {
        do {
            let result = try await body()
            await transport.endTap(.completed)
            await device.disconnect()
            return result
        } catch {
            await transport.endTap(Self.outcome(for: error))
            await device.disconnect()
            throw error
        }
    }

    static func outcome(for error: Error) -> ColdTapOutcome {
        switch error {
        case let nfc as ColdNFCError: return nfc.tapOutcome
        case ColdError.device(let failure) where failure.isPermissionPending: return .needsPermission
        case ColdError.device(let failure) where failure.isActionCancelled: return .declined
        case ColdError.wrongDevice, ColdError.notPaired: return .wrongDevice
        case ColdError.device(let failure) where failure.isNoScreenDuringTap: return .failed
        case is CancellationError: return .cancelled
        default: return .failed
        }
    }
}

/// O estado da conversa entre os toques.
actor FlowState {
    let purpose: ColdTapPurpose
    let stages: @Sendable (ColdTapStage) async -> Void
    private(set) var step = 1
    private(set) var records: [ColdTapRecord] = []
    private var codeWaiter: CheckedContinuation<String, Error>?
    /// O codigo que chegou enquanto a tela ainda estava sendo avisada (o ator e reentrante no `await stages`).
    private var earlyCode: String?

    init(purpose: ColdTapPurpose, stages: @escaping @Sendable (ColdTapStage) async -> Void) {
        self.purpose = purpose
        self.stages = stages
    }

    func publish(_ make: (Int) -> ColdTapStage) async {
        await stages(make(step))
    }

    /// Cada toque que acaba vai para o registro com o numero dele; o que acabou certo passa a vez ao seguinte.
    func tapEnded(_ summary: ColdTapSummary) {
        records.append(ColdTapRecord(walletID: nil, startedAt: summary.startedAt, duration: summary.duration, purpose: purpose,
                                     step: step, outcome: summary.outcome, counters: summary.counters))
        if summary.outcome == .completed || summary.outcome == .needsPermission { step += 1 }
    }

    func interrupted(_ error: ColdNFCError) async {
        await stages(.interrupted(error, step: step))
    }

    func askCode() async throws -> String {
        earlyCode = nil
        await stages(.enterCode(step: step))
        if let code = earlyCode {
            earlyCode = nil
            return code
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                if Task.isCancelled { return continuation.resume(throwing: CancellationError()) }
                if let code = earlyCode {
                    earlyCode = nil
                    return continuation.resume(returning: code)
                }
                codeWaiter = continuation
            }
        } onCancel: {
            Task { await self.cancelCode() }
        }
    }

    func provideCode(_ code: String) async {
        if let codeWaiter { codeWaiter.resume(returning: code) } else { earlyCode = code }
        codeWaiter = nil
        await stages(.tap(step: step))
    }

    func cancelCode() {
        codeWaiter?.resume(throwing: CancellationError())
        codeWaiter = nil
    }
}
