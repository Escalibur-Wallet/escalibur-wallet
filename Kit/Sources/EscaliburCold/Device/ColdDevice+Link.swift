import EscaliburCore

/// A camada 2 do THP: alocacao do canal, envio confiavel pelo protocolo do bit alternado (cada mensagem com
/// bit de sequencia espera o ACK com o mesmo bit, com retransmissao) e recebimento com ACK e descarte de
/// duplicata. Sem "ACK piggybacking": o host manda o HandshakeInitiationRequest com o bit de ACK zerado, e o
/// firmware fica no modo meio-duplex da versao 2.0 (rust/trezor-thp/src/channel/device.rs:367 e
/// channel/mod.rs:330), em que todo ACK e uma mensagem propria.
extension ColdDevice {
    struct LinkTiming: Sendable {
        /// Primeira espera por um ACK; cresce 30% a cada retransmissao, ate `maxAckWait`.
        var firstAckWait: Duration = .milliseconds(500)
        var maxAckWait: Duration = .seconds(2)
        /// O trezorlib tenta 20 vezes (thp/channel.py:51); a especificacao sugere ate 50.
        var maxRetransmissions = 20
        /// Resposta que nao depende do usuario (alocacao, handshake sem PIN).
        var quickResponse: Duration = .seconds(10)
        /// Resposta que pode esperar o usuario na tela do aparelho (confirmar, digitar PIN ou passphrase).
        var userResponse: Duration = .seconds(300)
        /// Por toques: quanto o toque fica aberto depois de um ACK que so chegou num toque seguinte (o aparelho pode ja ter
        /// a resposta na fila). Curto: o aparelho que ainda vai abrir a tela do dono espera o iPhone sair.
        var userStepLinger: Duration = .milliseconds(500)
    }

    // MARK: Pacotes

    func sendFrame(_ frame: THPFrame) async throws {
        for packet in try frame.packets(packetSize: transport.packetSize) {
            note(.packet(.toDevice))
            try await transport.send(packet)
        }
    }

    /// O proximo frame inteiro (de qualquer canal) antes do prazo.
    func receiveFrame(until deadline: ContinuousClock.Instant) async throws -> THPFrame {
        while true {
            let left = deadline - ContinuousClock.now
            guard left > .zero else { throw ColdTransportError.timeout }
            let packet = try await transport.receive(timeout: left)
            guard packet.count == transport.packetSize else { throw ColdTransportError.wrongPacketSize }
            note(.packet(.fromDevice))
            if case .frame(let frame) = reassembler.push(packet) { return frame }
        }
    }

    // MARK: Alocacao

    /// ChannelAllocationRequest com um nonce de 8 bytes no canal de difusao; vale a resposta com o mesmo nonce.
    func allocateChannel() async throws -> (channel: UInt16, properties: [UInt8]) {
        let nonce = try ColdCrypto.randomBytes(8)
        reassembler = THPReassembler()
        note(.message(.toDevice, name: "ChannelAllocationRequest", bytes: nonce.count))
        try await sendFrame(THPFrame(control: THPControl.channelAllocationRequest, channel: THPFrame.broadcastChannel, data: nonce))
        let deadline = ContinuousClock.now + timing.quickResponse
        while true {
            let frame = try await receiveFrame(until: deadline)
            guard frame.channel == THPFrame.broadcastChannel, frame.control == THPControl.channelAllocationResponse,
                  frame.data.count >= 10, Array(frame.data[0..<8]) == nonce else { continue }
            note(.message(.fromDevice, name: "ChannelAllocationResponse", bytes: frame.data.count))
            let channel = UInt16(frame.data[8]) << 8 | UInt16(frame.data[9])
            return (channel, Array(frame.data[10...]))
        }
    }

    // MARK: Envio confiavel

    func sendAck(_ seq: Bool, channel: UInt16) async throws {
        try await sendFrame(THPFrame(control: THPControl.ack(for: seq), channel: channel, data: []))
    }

    /// Manda uma mensagem de dados (`kind` e um dos cinco tipos com sequencia) e so volta com o ACK dela.
    ///
    /// `userStep`: depois desta mensagem o aparelho espera o dono na tela dele. Pelos toques do NFC, o transporte acompanha
    /// cada envio, e o toque que cai depois de o aparelho aceitar todos os pacotes e antes do ACK ja e passado ao dono
    /// (`ColdUserStepDelivery.handedOver`); a espera pelo ACK segue, e a retransmissao do toque seguinte o recupera.
    @discardableResult
    func sendReliable(kind: UInt8, payload: [UInt8], userStep: ColdUserStep? = nil) async throws -> ColdUserStepDelivery {
        guard let channel else { throw ColdError.notConnected }
        let seq = syncSend
        let frame = THPFrame(control: kind | (seq ? THPControl.seqBit : 0), channel: channel, data: payload)
        let taps = userStep == nil ? nil : transport as? ColdTapTransport
        var wait = timing.firstAckWait
        do {
            for _ in 0...timing.maxRetransmissions {
                if let taps, let userStep { await taps.userStepAttemptWillSend(userStep) }
                try await sendFrame(frame)
                await taps?.userStepAttemptSent()
                if try await waitForAck(seq: seq, channel: channel, wait: wait) {
                    syncSend.toggle()
                    return await taps?.userStepSettle() ?? .acknowledged
                }
                wait = min(wait * 1.3, timing.maxAckWait)
            }
        } catch {
            _ = await taps?.userStepSettle()
            throw error
        }
        _ = await taps?.userStepSettle()
        throw ColdError.noAcknowledgement
    }

    /// true quando chegou o ACK do `seq`. Uma mensagem nova do aparelho (bit de sequencia esperado) tambem
    /// prova o recebimento: o aparelho so responde depois de receber; ela fica guardada para o proximo
    /// `receiveReliable`, e o ACK dela sai na hora.
    private func waitForAck(seq: Bool, channel: UInt16, wait: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + wait
        while true {
            let frame: THPFrame
            do { frame = try await receiveFrame(until: deadline) } catch ColdTransportError.timeout { return false }
            guard frame.channel == channel else { continue }
            if THPControl.isAck(frame.control) {
                if frame.data.isEmpty, THPControl.ackSeq(frame.control) == seq { return true }
                continue
            }
            if frame.control == THPControl.transportError {
                let code = try transportErrorCode(frame)
                if code == .busy {
                    try await Task.sleep(for: .milliseconds(try SecureRandom.index(below: 501)))
                    return false
                }
                throw ColdError.transport(code)
            }
            if THPControl.isData(frame.control) {
                let theirSeq = THPControl.seq(frame.control)
                if theirSeq != syncReceive {
                    try await sendAck(theirSeq, channel: channel)  // repetida: o nosso ACK anterior se perdeu
                } else if pendingFrame == nil {
                    try await sendAck(theirSeq, channel: channel)
                    syncReceive.toggle()
                    pendingFrame = frame
                    return true
                }
                // Nova, mas ja ha uma guardada: sem ACK, o aparelho manda de novo depois.
            }
        }
    }

    // MARK: Recebimento

    /// A proxima mensagem de dados do aparelho neste canal, ja com o ACK mandado. Duplicata (bit de sequencia
    /// repetido, porque o nosso ACK se perdeu) leva o ACK de novo e e descartada.
    func receiveReliable(timeout: Duration) async throws -> THPFrame {
        if let frame = pendingFrame {
            pendingFrame = nil
            return frame
        }
        guard let channel else { throw ColdError.notConnected }
        let deadline = ContinuousClock.now + timeout
        while true {
            let frame = try await receiveFrame(until: deadline)
            guard frame.channel == channel else { continue }
            if THPControl.isAck(frame.control) { continue }
            if frame.control == THPControl.transportError { throw ColdError.transport(try transportErrorCode(frame)) }
            guard THPControl.isData(frame.control) else { continue }
            let theirSeq = THPControl.seq(frame.control)
            try await sendAck(theirSeq, channel: channel)
            guard theirSeq == syncReceive else { continue }
            syncReceive.toggle()
            return frame
        }
    }

    private func transportErrorCode(_ frame: THPFrame) throws -> THPTransportErrorCode {
        note(.message(.fromDevice, name: "TransportError", bytes: frame.data.count))
        guard let byte = frame.data.first, let code = THPTransportErrorCode(rawValue: byte) else {
            throw ColdError.protocolViolation("erro de transporte desconhecido")
        }
        return code
    }
}
