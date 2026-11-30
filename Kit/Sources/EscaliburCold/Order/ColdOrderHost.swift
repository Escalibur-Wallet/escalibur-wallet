import EscaliburCore

/// O host local do PEDIDO-COMPLETO 2.2, do lado do app: dado o que o aparelho escreveu, escolhe na tabela do pedido a
/// resposta que ele espera, e junta o que e resultado. E a mesma regra que o `LocalHostContext` do firmware segue (a
/// chave da pergunta, nunca conteudo montado na hora), escrita aqui para duas coisas:
///
/// - provar o pedido contra o emulador pela conversa da base (`ColdDevice.runOrder`): se a tabela estiver incompleta ou
///   errada, o aparelho recusa ou assina outra coisa, e o teste pega;
/// - conferir o resultado do toque 2, que e a lista dessas mesmas mensagens.
///
/// As unicas mensagens que este host fabrica sao constantes (`ButtonAck`, no `ColdDevice`).
public struct ColdOrderHost: Sendable {
    public enum Step: Sendable, Equatable {
        /// Mandar esta resposta ao aparelho.
        case reply(ColdOrderMessage)
        /// O fluxo acabou: o resultado esta completo.
        case finished
    }

    public let order: ColdOrder
    /// As mensagens do aparelho que levam resultado, na ordem.
    public private(set) var result: [ColdOrderMessage] = []
    /// Onde estao os dados EVM ja entregues: comeca no tamanho do primeiro pedaco, que foi na abertura.
    private var dataOffset: Int
    /// Tron e Stellar: quantas leituras da sequencia o aparelho ja fez.
    private var position: UInt16 = 0

    public init(order: ColdOrder) {
        self.order = order
        let opening = try? ProtoReader(order.opening.payload)
        let field: UInt32 = order.opening.type == ColdMessageType.ethereumSignTxEIP1559.rawValue ? 8 : 7
        dataOffset = (try? opening?.bytes(field))??.count ?? 0
    }

    /// O proximo passo depois de uma mensagem do aparelho. Pergunta sem resposta na tabela e `ColdOrderError`:
    /// o aparelho recebe a recusa e nada e assinado ("Pedido incompleto").
    public mutating func handle(_ message: ColdOrderMessage) throws -> Step {
        switch (order.family, message.type) {
        case (.bitcoin, ColdMessageType.txRequest.rawValue):
            return try handleBitcoin(message)
        case (.evm, ColdMessageType.ethereumTxRequest.rawValue):
            return try handleEVM(message)
        case (.solana, ColdMessageType.solanaTxSignature.rawValue), (.tron, ColdMessageType.tronSignature.rawValue),
             (.xrp, ColdMessageType.rippleSignedTx.rawValue), (.stellar, ColdMessageType.stellarSignedTx.rawValue):
            // A assinatura e o resultado.
            result.append(message)
            return .finished
        case (.eip712, ColdMessageType.ethereumTypedDataSignature.rawValue):
            result.append(message)
            return .finished
        case (let family, let type) where ColdNewNetworkOrder.resultType(family) == type:
            // As redes novas: a abertura sozinha, e a assinatura e o resultado.
            result.append(message)
            return .finished
        case (.eip712, ColdMessageType.ethereumTypedDataStructRequest.rawValue):
            guard let name = try ProtoReader(message.payload).string(1), let answer = order.answer(for: .typedStruct(name)) else {
                throw ColdOrderError.malformedResult("pedido incompleto")
            }
            return .reply(answer)
        case (.eip712, ColdMessageType.ethereumTypedDataValueRequest.rawValue):
            let path = try ProtoReader(message.payload).repeatedUInt32(1)
            guard let answer = order.answer(for: .typedValue(path)) else { throw ColdOrderError.malformedResult("pedido incompleto") }
            return .reply(answer)
        case (.cardano, ColdMessageType.cardanoSignTxFinished.rawValue):
            result.append(message)
            return .finished
        case (.cardano, ColdMessageType.cardanoTxWitnessResponse.rawValue), (.cardano, ColdMessageType.cardanoTxBodyHash.rawValue),
             (.cardano, ColdMessageType.cardanoTxItemAck.rawValue):
            // A testemunha e o hash do corpo sao resultado; cada um (e cada recibo de item) pede a proxima leitura.
            if message.type != ColdMessageType.cardanoTxItemAck.rawValue { result.append(message) }
            guard let answer = order.answer(for: .sequence(position)) else { throw ColdOrderError.malformedResult("pedido incompleto") }
            position += 1
            return .reply(answer)
        case (.tron, ColdMessageType.tronContractRequest.rawValue), (.stellar, ColdMessageType.stellarTxOpRequest.rawValue):
            // A proxima leitura da sequencia (PEDIDO-FORMATO 4.5): a n-esima resposta da tabela, pela posicao.
            guard let answer = order.answer(for: .sequence(position)) else { throw ColdOrderError.malformedResult("pedido incompleto") }
            position += 1
            return .reply(answer)
        default:
            throw ColdOrderError.unexpectedResult(ColdDevice.messageName(message.type))
        }
    }

    private mutating func handleBitcoin(_ message: ColdOrderMessage) throws -> Step {
        let r = try ProtoReader(message.payload)
        let type = try r.uint32(1) ?? 0
        guard let request = ColdBitcoinRequest(rawValue: type) else { throw ColdOrderError.malformedResult("pedido \(type)") }
        // O resultado e cada TxRequest com `serialized` (assinatura ou pedaco da transacao), e o final (PEDIDO-FORMATO 4).
        if request == .finished {
            result.append(message)
            return .finished
        }
        if let serialized = try r.bytes(3) {
            let s = try ProtoReader(serialized)
            if try s.bytes(2) != nil || s.bytes(3) != nil { result.append(message) }
        }
        let details = try r.bytes(2).map(ProtoReader.init)
        let hash = try details?.bytes(2) ?? []
        let index = try details?.uint32(1) ?? 0
        let key = ColdOrderKey.bitcoin(request: request, txHash: hash, index: index)
        guard let answer = order.answer(for: key) else { throw ColdOrderError.malformedResult("pedido incompleto") }
        return .reply(answer)
    }

    private mutating func handleEVM(_ message: ColdOrderMessage) throws -> Step {
        let r = try ProtoReader(message.payload)
        if try r.bytes(3) != nil || r.bytes(4) != nil || r.uint32(2) != nil {
            result.append(message)
            return .finished
        }
        guard let length = try r.uint32(1), length > 0, length <= 1024 else { throw ColdOrderError.malformedResult("pedido de dados") }
        guard let answer = order.answer(for: .evmData(offset: UInt32(dataOffset), size: UInt16(length))) else {
            throw ColdOrderError.malformedResult("pedido incompleto")
        }
        dataOffset += Int(length)
        return .reply(answer)
    }
}
