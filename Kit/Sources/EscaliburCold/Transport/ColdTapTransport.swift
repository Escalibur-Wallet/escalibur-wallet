import Foundation

/// Um APDU e a resposta dele, com SW1 SW2 no fim. No app, a etiqueta ISO 7816 do Core NFC; nos testes, a ponte UDP do
/// emulador. Sem estado: o enquadramento e o THP ficam no `ColdTapTransport`, igual para os dois.
public protocol ColdAPDUChannel: Sendable {
    func transmit(_ command: [UInt8]) async throws -> [UInt8]
}

/// O fim de um toque, para o registro: quando comecou, quanto durou, como acabou e as contas.
public struct ColdTapSummary: Sendable, Equatable {
    public let startedAt: Date
    public let duration: Double
    public let outcome: ColdTapOutcome
    public let counters: ColdTapCounters
    public let select: ColdAPDU.SelectInfo?
}

extension ColdNFCError {
    /// O toque caiu, mas a conversa pode seguir no proximo: o THP descarta o que ficou pela metade e retransmite.
    var resumable: Bool {
        switch self {
        // A folha do NFC fechada pelo dono tambem: a conversa fica onde estava, e o X do app e que desiste.
        case .movedAway, .sessionTimedOut, .noResponse, .cancelled: return true
        default: return false
        }
    }

    /// O cartao parou de responder no meio do toque (etiqueta perdida, APDU sem resposta, ou "fora de hora" porque a tela
    /// de encostar fechou). Prazo do iOS, folha fechada pelo dono e erro do aparelho nao entram.
    var cardWentQuiet: Bool {
        switch self {
        case .movedAway, .noResponse: return true
        default: return false
        }
    }

    var tapOutcome: ColdTapOutcome {
        switch self {
        case .movedAway: return .movedAway
        case .sessionTimedOut: return .timedOut
        case .noResponse: return .noResponse
        case .wrongDevice: return .wrongDevice
        case .cancelled: return .cancelled
        case .unavailable, .readerBusy, .malformed, .deviceError: return .failed
        }
    }
}

/// Como acabou, do lado do toque, um pedido depois do qual o aparelho espera o dono.
enum ColdUserStepDelivery: Sendable, Equatable {
    /// O ACK chegou no toque em que o pedido saiu pela primeira vez: o toque acaba agora, e a tela pede a confirmacao.
    case acknowledged
    /// O ACK chegou num toque seguinte: o pedido pode ter chegado num toque anterior, e o aparelho pode ja ter respondido.
    case acknowledgedInLaterTap
    /// O pedido chegou inteiro e o toque caiu antes do ACK: o toque ja acabou como feito e a tela ja pede a confirmacao;
    /// o ACK veio repetido no toque seguinte.
    case handedOver
}

/// O acompanhamento de um pedido que espera o dono, pacote por pacote.
struct UserStepWatch: Sendable {
    let step: ColdUserStep
    /// O toque em que saiu o primeiro APDU do primeiro envio (com ou sem resposta: sem SW, nao da para saber se chegou).
    var firstTap: Int?
    /// O toque em que os pacotes do envio atual estao sendo aceitos.
    var attemptTap: Int?
    /// Algum pacote do envio atual nao teve SW de sucesso, ou os pacotes ficaram em toques diferentes.
    var attemptBroken = false
    /// Um envio saiu inteiro neste toque, e o ACK ainda nao chegou. Uma retransmissao no mesmo toque nao apaga isso.
    var deliveredTap: Int?
    /// O toque ja foi passado ao dono (acabou como feito, e a tela pede a confirmacao no aparelho).
    var handedOver = false

    init(step: ColdUserStep) { self.step = step }

    mutating func packetWillTransmit(onTap tap: Int) {
        if firstTap == nil { firstTap = tap }
    }

    mutating func packetAccepted(onTap tap: Int) {
        guard !handedOver, deliveredTap != tap else { return }
        if let attemptTap, attemptTap != tap { attemptBroken = true }
        attemptTap = attemptTap ?? tap
    }

    mutating func packetFailed(onTap tap: Int) {
        guard !handedOver, deliveredTap != tap else { return }
        if attemptTap != nil { attemptBroken = true }
    }
}

/// O THP por toques: o `ColdTransport` que o `ColdDevice` usa no NFC. Cada toque e uma sessao do leitor (no iPhone,
/// uma `NFCTagReaderSession`, que o iOS encerra em cerca de 20 s); o canal THP, as chaves e os bits de sequencia vivem
/// no `ColdDevice`, entre um toque e outro. Sem toque ativo, mandar espera o proximo toque, e receber espera ate o
/// prazo: e assim que o pareamento atravessa os 3 toques sem mudar a camada do THP (PEDIDO-COMPLETO 6.1).
///
/// Meio-duplex por consulta: cada pacote do iPhone vai num EXCHANGE, e a resposta traz zero ou um pacote do aparelho;
/// sem nada a mandar, o iPhone consulta com o EXCHANGE vazio. `91 xx` diz que ha mais na fila: consulta sem esperar.
///
/// Quem usa (o app) chama `attach` quando o leitor acha a etiqueta, `endTap` quando o toque fez o que tinha de fazer
/// (o aparelho espera o dono, ou o pedido acabou), e `sessionEnded` quando o sistema encerra a leitura.
public actor ColdTapTransport: ColdTransport {
    public nonisolated var packetSize: Int { ColdAPDU.packetSize }
    /// As contas do toque. O `ColdDevice` escreve as mensagens nele (`observe`), este transporte os APDUs.
    public nonisolated let meter: ColdTapMeter
    /// Fila cheia seguida por mais de uns 2 s (100 x 20 ms) nao e ritmo, e aparelho travado.
    static let maximumRetries = 100

    private var channel: (any ColdAPDUChannel)?
    private var tapStarted: (wall: Date, clock: ContinuousClock.Instant)?
    private var selectInfo: ColdAPDU.SelectInfo?
    private var inbox: [[UInt8]] = []
    private var morePending = false
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    /// Soma 1 a cada toque que abre (SELECT aceito): diz se os pacotes de um envio sairam todos no mesmo toque.
    private var tapNumber = 0
    /// O pedido em andamento depois do qual o aparelho espera o dono (`ColdUserStep`), quando ha um.
    private var userStep: UserStepWatch?
    private let pollInterval: Duration
    private let onTapEnded: @Sendable (ColdTapSummary) async -> Void
    private let onInterrupted: @Sendable (ColdNFCError) async -> Void
    private let onHandedOver: @Sendable (ColdUserStep) async -> Void

    /// `onTapEnded`: cada toque que acaba, para o registro. `onInterrupted`: o toque caiu no meio (saiu de perto, prazo
    /// do iOS, aparelho sem a tela aberta); a conversa espera o proximo toque, e a tela diz o que houve. `onHandedOver`: o
    /// toque caiu depois de o aparelho aceitar inteiro um pedido que pede o dono na tela dele e antes do ACK; nao e erro, o
    /// toque conta como feito e a tela pede a confirmacao no aparelho (o ACK repetido chega no toque seguinte).
    public init(meter: ColdTapMeter = ColdTapMeter(), pollInterval: Duration = .milliseconds(15),
                onTapEnded: @escaping @Sendable (ColdTapSummary) async -> Void = { _ in },
                onInterrupted: @escaping @Sendable (ColdNFCError) async -> Void = { _ in },
                onHandedOver: @escaping @Sendable (ColdUserStep) async -> Void = { _ in }) {
        self.meter = meter
        self.pollInterval = pollInterval
        self.onTapEnded = onTapEnded
        self.onInterrupted = onInterrupted
        self.onHandedOver = onHandedOver
    }

    public var tapActive: Bool { channel != nil }

    // MARK: Toques

    /// O leitor achou a etiqueta: SELECT do AID, e a conversa que esperava um toque segue. Erro aqui (outro cartao,
    /// aparelho sem a tela de conexao aberta) fecha o toque, que vai para o registro, e volta para o app explicar.
    @discardableResult
    public func attach(_ channel: any ColdAPDUChannel) async throws -> ColdAPDU.SelectInfo {
        if self.channel != nil { await finishTap(.completed) }
        _ = meter.take()
        tapStarted = (Date(), ContinuousClock.now)
        let command = ColdAPDU.select()
        do {
            let raw = try await channel.transmit(command)
            meter.coldTraffic(.apdu(commandBytes: ColdAPDU.commandDataCount(command), responseBytes: max(0, raw.count - 2)))
            let info = try ColdAPDU.parseSelect(raw)
            self.channel = channel
            tapNumber += 1
            selectInfo = info
            morePending = false
            for waiter in waiters.values { waiter.resume() }
            waiters.removeAll()
            return info
        } catch {
            let nfc = error as? ColdNFCError ?? .malformed
            await finishTap(nfc.tapOutcome)
            throw nfc
        }
    }

    /// O toque fez o que tinha de fazer: o aparelho espera o dono, ou o pedido acabou. Devolve as contas do toque.
    @discardableResult
    public func endTap(_ outcome: ColdTapOutcome = .completed) async -> ColdTapSummary? {
        await finishTap(outcome)
    }

    /// O sistema encerrou a leitura (prazo, o dono fechou a folha, etiqueta perdida). Com um toque ativo, ele vai para o
    /// registro e a conversa espera o proximo.
    public func sessionEnded(_ error: ColdNFCError) async {
        await interrupt(error)
    }

    @discardableResult
    private func finishTap(_ outcome: ColdTapOutcome) async -> ColdTapSummary? {
        guard let started = tapStarted else { return nil }
        let elapsed = ContinuousClock.now - started.clock
        let summary = ColdTapSummary(
            startedAt: started.wall,
            duration: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
            outcome: outcome, counters: meter.take(), select: selectInfo)
        channel = nil
        tapStarted = nil
        selectInfo = nil
        morePending = false
        await onTapEnded(summary)
        return summary
    }

    // MARK: ColdTransport

    public func send(_ packet: [UInt8]) async throws {
        guard packet.count == packetSize else { throw ColdTransportError.wrongPacketSize }
        let command = try ColdAPDU.exchange(packet)
        while true {
            try await waitForTap(until: nil)
            userStep?.packetWillTransmit(onTap: tapNumber)
            do {
                try await absorb(try await transmit(command))
                userStep?.packetAccepted(onTap: tapNumber)
                return
            } catch let error as ColdNFCError where error.resumable {
                // Este pacote nao foi aceito: com outro pacote do mesmo envio ja aceito neste toque, o envio fica dividido
                // entre dois toques e nao conta como entregue, nem se o resto passar.
                userStep?.packetFailed(onTap: tapNumber)
                continue
            }
        }
    }

    public func receive(timeout: Duration) async throws -> [UInt8] {
        let deadline = ContinuousClock.now + timeout
        while true {
            if !inbox.isEmpty { return inbox.removeFirst() }
            if channel == nil {
                try await waitForTap(until: deadline)
                continue
            }
            guard ContinuousClock.now < deadline else { throw ColdTransportError.timeout }
            do {
                try await absorb(try await transmit(ColdAPDU.exchange(nil)))
            } catch let error as ColdNFCError where error.resumable {
                continue
            }
            if inbox.isEmpty && !morePending {
                let left = deadline - ContinuousClock.now
                if left > .zero { try await Task.sleep(for: min(pollInterval, left)) }
            }
        }
    }

    // MARK: Por dentro

    /// Um APDU no toque. `6A 84` (fila de entrada cheia no aparelho) repete o mesmo APDU depois de 20 ms: o pacote nao
    /// foi aceito e nada saiu da fila (NFC-FORMATO 3).
    private func transmit(_ command: [UInt8]) async throws -> ColdAPDU.Response {
        guard let channel else { throw ColdNFCError.movedAway }
        do {
            for _ in 0..<Self.maximumRetries {
                let raw = try await channel.transmit(command)
                meter.coldTraffic(.apdu(commandBytes: ColdAPDU.commandDataCount(command), responseBytes: max(0, raw.count - 2)))
                let response = try ColdAPDU.parse(raw)
                guard response.status == .retry else { return response }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw ColdNFCError.deviceError(0x6A84)
        } catch let error as ColdNFCError {
            await interrupt(error)
            throw error
        }
    }

    /// Guarda o pacote que veio e le a palavra de estado.
    private func absorb(_ response: ColdAPDU.Response) async throws {
        switch response.status {
        case .ok, .more:
            if !response.data.isEmpty { inbox.append(try ColdAPDU.padded(response.data)) }
            if case .more(let n) = response.status { morePending = n > 0 } else { morePending = false }
        case .notNow:
            // A tela de encostar fechou no aparelho, ou o pedido chegou fora de hora: o toque acaba aqui.
            await interrupt(.noResponse)
            throw ColdNFCError.noResponse
        case .retry:
            throw ColdNFCError.deviceError(response.sw)
        case .malformed:
            await interrupt(.malformed)
            throw ColdNFCError.malformed
        case .notFound:
            await interrupt(.wrongDevice)
            throw ColdNFCError.wrongDevice
        case .internalError, .other:
            await interrupt(.deviceError(response.sw))
            throw ColdNFCError.deviceError(response.sw)
        }
    }

    private func interrupt(_ error: ColdNFCError) async {
        guard channel != nil else { return }
        if let watch = userStep, watch.deliveredTap == tapNumber, !watch.handedOver, error.cardWentQuiet {
            // O pedido chegou inteiro (SW de sucesso em cada pacote, neste toque) e o cartao calou antes do ACK: o aparelho
            // foi montar a tela do dono (PIN, "Conectar ao app?"). Nao e erro: o toque acabou no ponto certo.
            userStep?.handedOver = true
            await finishTap(.completed)
            await onHandedOver(watch.step)
            return
        }
        await finishTap(error.tapOutcome)
        if error.resumable { await onInterrupted(error) }
    }

    // MARK: Pedido que espera o dono

    /// Um envio (o primeiro ou uma retransmissao) de um pedido depois do qual o aparelho espera o dono na tela dele vai
    /// comecar. Depois de o toque ja ter sido passado ao dono, nada muda ate `userStepSettle`.
    func userStepAttemptWillSend(_ step: ColdUserStep) {
        guard var watch = userStep else {
            userStep = UserStepWatch(step: step)
            return
        }
        guard !watch.handedOver else { return }
        watch.attemptTap = nil
        watch.attemptBroken = false
        // Um envio anterior ja entregue neste mesmo toque continua valendo: o pedido esta no aparelho.
        if watch.deliveredTap != tapNumber || channel == nil { watch.deliveredTap = nil }
        userStep = watch
    }

    /// Todos os pacotes desse envio sairam. Se cada um teve SW de sucesso, todos no toque que ainda esta aberto, o pedido
    /// chegou inteiro: daqui ate o ACK, o toque que cai (`cardWentQuiet`) e passado ao dono em vez de virar erro.
    func userStepAttemptSent() {
        guard var watch = userStep, !watch.handedOver, !watch.attemptBroken, channel != nil,
              let tap = watch.attemptTap, tap == tapNumber else { return }
        watch.deliveredTap = tap
        userStep = watch
    }

    /// Depois do ACK que chegou num toque seguinte ao do primeiro envio: o aparelho pode ja ter respondido (o dono
    /// confirmou antes de encostar de novo) ou estar indo para a tela dele agora. O toque que cai a partir daqui tambem e
    /// passado ao dono.
    func userStepLinger(_ step: ColdUserStep) {
        var watch = UserStepWatch(step: step)
        watch.firstTap = tapNumber
        watch.deliveredTap = channel != nil ? tapNumber : nil
        userStep = watch
    }

    /// O ACK chegou, ou a conversa desistiu: como o pedido acabou do lado do toque. Esquece o pedido.
    func userStepSettle() -> ColdUserStepDelivery {
        defer { userStep = nil }
        guard let watch = userStep else { return .acknowledged }
        if watch.handedOver { return .handedOver }
        if let first = watch.firstTap, first != tapNumber { return .acknowledgedInLaterTap }
        return .acknowledged
    }

    /// Espera o proximo toque. Com prazo, desiste com `ColdTransportError.timeout` (o THP decide o que fazer); sem
    /// prazo, so o cancelamento da tarefa tira daqui.
    private func waitForTap(until deadline: ContinuousClock.Instant?) async throws {
        guard channel == nil else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters[id] = continuation
                if let deadline {
                    Task { [weak self] in
                        try? await Task.sleep(until: deadline, clock: .continuous)
                        await self?.expire(id)
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in await self?.cancelWaiter(id) }
        }
    }

    private func expire(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(throwing: ColdTransportError.timeout)
    }

    private func cancelWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }
}
