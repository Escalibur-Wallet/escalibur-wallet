import EscaliburCore

/// As duas mensagens da foto (NFC-FORMATO 7.4), na sessao 0 do canal, como o pedido completo: `EscaliburImagemEntregar`
/// (20005) leva uma parte de ate 8000 B, e `EscaliburImagemEstado` (20006) diz o que o aparelho tem. A situacao e o motivo
/// sao os do pedido (`EscaliburSituacao`, `EscaliburMotivo`).
public enum ColdPictureWire {
    /// O que o aparelho pode mandar num toque da foto, pelos nomes do registro de toques.
    static let replies: Set<String> = ["escaliburImagemEstado"]

    static func maximumBytes(_ name: String) -> Int {
        name == "escaliburImagemEstado" ? 128 : 0
    }

    /// `dados` vazio e a pergunta de estado (o primeiro passo de todo toque: numa retomada, o aparelho diz de onde seguir).
    static func deliver(pictureID: [UInt8], total: Int, offset: Int, data: [UInt8]) -> ColdWireMessage {
        ColdWireMessage(.escaliburImagemEntregar) {
            $0.bytes(1, pictureID)
            $0.uint(2, UInt64(total))
            $0.uint(3, UInt64(offset))
            $0.bytes(4, data)
        }
    }

    /// `EscaliburImagemEstado`. Um estado com o `imagem_id` de outra foto e erro do aparelho.
    public struct State: Sendable, Equatable {
        public let situation: ColdOrderWire.Situation
        public let received: Int
        public let reason: ColdOrderWire.Reason

        public init(situation: ColdOrderWire.Situation, received: Int = 0, reason: ColdOrderWire.Reason = .none) {
            self.situation = situation
            self.received = received
            self.reason = reason
        }

        init(_ r: ProtoReader, pictureID: [UInt8]) throws {
            if let id = try r.bytes(1), !id.isEmpty, !Hash.constantTimeEqual(id, pictureID) {
                throw ColdError.protocolViolation("estado de outra imagem")
            }
            guard let situation = ColdOrderWire.Situation(rawValue: try r.required(2, r.uint)) else {
                throw ColdError.protocolViolation("situacao da imagem")
            }
            self.situation = situation
            received = Int(try r.uint32(3) ?? 0)
            reason = ColdOrderWire.Reason(rawValue: try r.uint(4) ?? 0) ?? .malformed
        }
    }
}

/// O que o aparelho disse da foto entregue. Nenhum destes quer dizer que ela foi gravada: so o Confirmar no aparelho grava,
/// e o app nunca sabe se o dono confirmou.
public enum ColdPictureDelivery: Sendable, Equatable {
    /// Chegou inteira e passou na conferencia; com o iPhone longe, o aparelho abre a previa.
    case complete
    /// A previa desta foto ja esta na tela do aparelho (o dono decide).
    case inReview
    /// Outro celular, outra foto ou um pedido de assinatura no meio, outra tela de encostar, ou a casca do despista.
    case busy
    /// Maior que os 48 KB do aparelho.
    case tooLarge
    /// Recusada e apagada (`EscaliburMotivo`): fora do formato, SHA-256 errado, parte fora de ordem, sem carteira.
    case invalid(ColdOrderWire.Reason)
}

/// Quem troca as partes com o aparelho: o `ColdDevice` no app; nos testes, um aparelho de mentira.
public protocol ColdPictureLink: Sendable {
    func pictureState(id: [UInt8], total: Int, offset: Int, data: [UInt8]) async throws -> ColdPictureWire.State
}

/// Onde a entrega esta, para a tela. So o que o aparelho confirmou conta como guardado: `received` e o `recebidos` da
/// ultima resposta, nunca o que saiu do iPhone e ainda nao teve resposta.
public struct ColdPictureProgress: Sendable, Equatable {
    /// Os bytes que o aparelho confirmou ter.
    public let received: Int
    public let total: Int
    /// A parte que esta indo agora (1 a `parts`), contada em `ColdPictureFormat.partSize`; com tudo confirmado, a ultima.
    public let part: Int
    public let parts: Int

    public init(received: Int, total: Int) {
        self.received = received
        self.total = total
        parts = ColdPictureFormat.parts(total)
        part = min(received / ColdPictureFormat.partSize + 1, parts)
    }

    /// A ultima parte esta indo: quando ela chega inteira, o aparelho confere a imagem (SHA-256, o formato e o conferidor da
    /// base) antes de responder.
    public var finalCheck: Bool { received < total && part == parts }
    public var done: Bool { received >= total }
}

/// A entrega em partes, com retomada: primeiro pergunta o estado (dados vazios), e segue do `recebidos` que o aparelho
/// devolver. Um toque que cai no meio sai daqui com o erro do NFC; o proximo toque chama de novo com a mesma foto e
/// continua de onde o aparelho parou. O aparelho manda no deslocamento: parte repetida ou adiantada nao muda nada.
public enum ColdPictureSender {
    /// `progress`: antes de cada parte, o que o aparelho ja confirmou e a parte que vai; no fim, tudo confirmado.
    public static func send(_ picture: ColdPreparedPicture, over link: some ColdPictureLink,
                            progress: @Sendable (ColdPictureProgress) async -> Void = { _ in }) async throws -> ColdPictureDelivery {
        let total = picture.jpeg.count
        guard total > 0, total <= ColdPictureFormat.maximumBytes else { return .tooLarge }
        var state = try await link.pictureState(id: picture.id, total: total, offset: 0, data: [])
        var offset: Int
        switch state.situation {
        // Nada guardado deste celular (primeiro toque, ou o aparelho bloqueou, venceu ou ja decidiu): do zero.
        case .empty: offset = 0
        case .receiving:
            guard state.received < total else { throw ColdError.protocolViolation("o aparelho diz ter mais que a imagem") }
            offset = state.received
        default: return try delivery(state)
        }
        var stalled = 0
        while true {
            await progress(ColdPictureProgress(received: offset, total: total))
            let end = min(offset + ColdPictureFormat.partSize, total)
            state = try await link.pictureState(id: picture.id, total: total, offset: offset, data: Array(picture.jpeg[offset..<end]))
            switch state.situation {
            case .receiving:
                guard state.received < total else { throw ColdError.protocolViolation("o aparelho diz ter mais que a imagem") }
                stalled = state.received > offset ? 0 : stalled + 1
                guard stalled < 3 else { throw ColdError.protocolViolation("o aparelho nao avanca na imagem") }
                offset = state.received
            case .complete, .inReview:
                await progress(ColdPictureProgress(received: total, total: total))
                return try delivery(state)
            // Depois de uma parte com dados, o aparelho comeca a guardar ou recusa: vazio aqui e o aparelho fora do formato.
            case .empty:
                throw ColdError.protocolViolation("o aparelho esqueceu a imagem no meio")
            default:
                return try delivery(state)
            }
        }
    }

    static func delivery(_ state: ColdPictureWire.State) throws -> ColdPictureDelivery {
        switch state.situation {
        case .complete: return .complete
        case .inReview: return .inReview
        case .busy: return .busy
        case .tooLarge: return .tooLarge
        case .invalid: return .invalid(state.reason)
        // Assinado, recusado e erro sao do pedido completo, nunca da imagem.
        case .empty, .receiving, .signed, .declined, .error:
            throw ColdError.protocolViolation("situacao \(state.situation.rawValue) na imagem")
        }
    }
}

extension ColdDevice: ColdPictureLink {
    public func pictureState(id: [UInt8], total: Int, offset: Int, data: [UInt8]) async throws -> ColdPictureWire.State {
        try await exclusive {
            guard phase == .ready else { throw ColdError.notConnected }
            let reply = try await call(session: 0, ColdPictureWire.deliver(pictureID: id, total: total, offset: offset, data: data),
                                       expecting: .escaliburImagemEstado)
            return try ColdPictureWire.State(reply, pictureID: id)
        }
    }

    /// Entrega a foto neste canal (ja conectado com a credencial), na sessao 0.
    public func deliverPicture(_ picture: ColdPreparedPicture,
                               progress: @Sendable (ColdPictureProgress) async -> Void = { _ in }) async throws -> ColdPictureDelivery {
        try await ColdPictureSender.send(picture, over: self, progress: progress)
    }
}

/// A tela do aparelho para onde o app manda o dono ao enviar a foto (NFC-FORMATO 7.4, mudanca de 29/11/2026). As duas
/// recebem a foto com a mesma conversa (canal com a credencial, `ThpEndRequest`, `EscaliburImagemEntregar`); so muda o
/// caminho que o dono abre no aparelho.
public enum ColdPictureScreen: Sendable, Equatable {
    /// Menu, Tela inicial, Receber do celular (tela `05`): a tela so da foto, desde a 2.13.1.3.
    case receiveFromPhone
    /// Menu, Aparelho, Celulares conectados, Conectar um celular (tela `01`): a de antes, que continua aceitando a foto.
    case connectPhone

    /// O primeiro `build_version` com a tela Receber do celular sobre a base 2.13.1 (a 2.13.1.3).
    public static let firstReceiveBuild: UInt32 = 3

    /// Pela ultima versao que o aparelho informou (na busca das contas: a tela da foto nao responde `GetFeatures`).
    /// `base` e o `major.minor.patch` ("2.13.1") e `build` o `build_version`. So a base 2.13.1 com build 3 ou mais vai para
    /// Receber do celular; build menor, build ou base ausentes, ou outra base, ficam em Conectar um celular, que recebe a
    /// foto em todas as versoes que a recebem.
    public static func forFirmware(base: String?, build: UInt32?) -> ColdPictureScreen {
        guard base == "2.13.1", let build, build >= firstReceiveBuild else { return .connectPhone }
        return .receiveFromPhone
    }
}
