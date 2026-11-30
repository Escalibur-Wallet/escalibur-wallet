/// O pedido completo pela conversa da base, num canal so: a abertura e, a cada pergunta do aparelho, a resposta da
/// tabela (`ColdOrderHost`). E o caminho do emulador por UDP e dos testes: prova que a tabela que o app monta e a que o
/// codigo de assinatura da base pede, e que o resultado confere. No aparelho por NFC o mesmo pedido vai inteiro no
/// toque 1 e o resultado volta cifrado pelos QR que o aparelho mostra (`ColdQRReturn`); o conteudo e o mesmo.
extension ColdDevice {
    public func runOrder(_ order: ColdOrder, in session: ColdSession) async throws -> [ColdOrderMessage] {
        try await exclusive {
            guard phase == .ready else { throw ColdError.notConnected }
            var host = ColdOrderHost(order: order)
            try await send(session: session.id, order.opening.wire)
            while true {
                let reply = try await receive(session: session.id, timeout: timing.userResponse)
                switch reply.type {
                case ColdMessageType.buttonRequest.rawValue:
                    let request = try ColdButtonRequest(reply.reader())
                    try await send(session: session.id, ColdRequests.buttonAck)
                    await interaction.deviceIsWaitingForUser(request, channel: channel ?? 0)
                case ColdMessageType.failure.rawValue:
                    throw ColdError.device(try ColdFailure(reply.reader()))
                default:
                    switch try host.handle(ColdOrderMessage(reply)) {
                    case .reply(let answer): try await send(session: session.id, answer.wire)
                    case .finished: return host.result
                    }
                }
            }
        }
    }
}

/// O pedido completo pelo formato (PEDIDO-FORMATO 6), na sessao 0 do canal: o caminho do NFC (um canal por toque, com a
/// credencial do pareamento) e do emulador por UDP.
extension ColdDevice {
    /// Entrega o pacote a partir do que o aparelho ja tem: primeiro pergunta o estado (deslocamento 0, sem dados; numa
    /// retomada o aparelho responde quanto ja recebeu), depois manda as partes de ate 8000 B seguindo o `recebidos`.
    /// `returnKey`: a chave publica X25519 da volta por QR (`chave_volta`, 32 B), que vai na parte do deslocamento 0.
    public func deliver(package: [UInt8], resume: Bool, returnKey: [UInt8]) async throws -> ColdOrderDelivery {
        guard returnKey.count == ColdOrderWire.returnKeySize else { throw ColdError.protocolViolation("chave da volta") }
        let id = ColdOrderWire.orderID(package)
        var offset = 0
        var state: ColdOrderWire.State
        if resume {
            state = try await orderState(id: id, total: package.count, offset: 0, data: [])
            switch state.situation {
            // Nada guardado (o aparelho bloqueou ou o prazo venceu): a entrega recomeca do zero.
            case .empty: offset = 0
            case .receiving: offset = state.received
            default: return Self.delivery(state)
            }
        }
        // Cada parte devolve o estado; o aparelho manda no deslocamento (parte repetida nao muda nada).
        var rounds = 0
        while true {
            let end = min(offset + ColdOrderWire.partSize, package.count)
            state = try await orderState(id: id, total: package.count, offset: offset, data: Array(package[offset..<end]), returnKey: returnKey)
            rounds += 1
            guard state.situation == .receiving else { return Self.delivery(state) }
            guard state.received > offset || rounds < 3, state.received < package.count else {
                throw ColdError.protocolViolation("o aparelho nao avanca no pedido")
            }
            offset = state.received
        }
    }

    /// Desiste do pedido deste celular no aparelho (antes da revisao, ou a resposta ainda guardada).
    public func cancelOrder(orderID: [UInt8]) async throws {
        _ = try await exclusive {
            guard phase == .ready else { throw ColdError.notConnected }
            return try await call(session: 0, ColdOrderWire.cancel(orderID: orderID), expecting: .escaliburPedidoEstado)
        }
    }

    private func orderState(id: [UInt8], total: Int, offset: Int, data: [UInt8], returnKey: [UInt8]? = nil) async throws -> ColdOrderWire.State {
        try await exclusive {
            guard phase == .ready else { throw ColdError.notConnected }
            let reply = try await call(session: 0, ColdOrderWire.deliver(orderID: id, total: total, offset: offset, data: data, returnKey: returnKey),
                                       expecting: .escaliburPedidoEstado)
            return try ColdOrderWire.State(reply, orderID: id)
        }
    }

    static func delivery(_ state: ColdOrderWire.State) -> ColdOrderDelivery {
        switch state.situation {
        case .complete, .inReview: return .complete
        case .receiving: return .missing(received: state.received)
        case .busy: return .busy
        case .tooLarge: return .tooLarge
        default: return .invalid(state.reason)
        }
    }
}
