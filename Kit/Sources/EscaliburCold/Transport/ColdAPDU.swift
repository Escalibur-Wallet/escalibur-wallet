/// O enquadramento do THP dentro de APDUs ISO 7816-4, sobre ISO-DEP (NFC-A): o que o iPhone manda e o que a Escalibur
/// Cold, em modo cartao, responde. Puro: sem radio, sem rede. O mesmo codigo serve ao Core NFC do app e a ponte UDP do
/// emulador nos testes, e os vetores do formato conferem os dois.
///
/// Fonte: `escalibur-cold/NFC-FORMATO.md` v1 (o formato combinado com o firmware, secoes 2 a 4 e os vetores da 9).
public enum ColdAPDU {
    /// O AID proprietario da Escalibur Cold: F0 (nao registrado) + "ESCCOLD" + versao 01. O mesmo vai no Info.plist
    /// (`com.apple.developer.nfc.readersession.iso7816.select-identifiers`), sem o qual o iOS nem entrega a etiqueta.
    public static let aid: [UInt8] = [0xF0, 0x45, 0x53, 0x43, 0x43, 0x4F, 0x4C, 0x44, 0x01]

    /// O pacote THP no NFC: 244 bytes, o mesmo do Bluetooth (specification.md do THP).
    public static let packetSize = 244

    /// A versao do formato que este app fala.
    public static let formatVersion: UInt8 = 1

    static let claProprietary: UInt8 = 0x80
    static let insExchange: UInt8 = 0xE0

    // MARK: Comandos

    /// SELECT pelo AID: `00 A4 04 00 09 <AID> 00`.
    public static func select() -> [UInt8] {
        [0x00, 0xA4, 0x04, 0x00, UInt8(aid.count)] + aid + [0x00]
    }

    /// EXCHANGE: `80 E0 00 00 Lc <pacote sem os zeros do fim> 00`, ou so a consulta `80 E0 00 00 00` sem pacote.
    /// O pacote tem de ter exatamente `packetSize` bytes; os zeros do fim sao o enchimento do THP e nao vao pelo ar.
    public static func exchange(_ packet: [UInt8]?) throws -> [UInt8] {
        guard let packet else { return [claProprietary, insExchange, 0x00, 0x00, 0x00] }
        guard packet.count == packetSize else { throw ColdNFCError.malformed }
        var body = trimmed(packet)
        // Pacote todo zero vai como 1 byte 00: o Lc nunca e 0 (NFC-FORMATO 3, regra 1).
        if body.isEmpty { body = [0x00] }
        return [claProprietary, insExchange, 0x00, 0x00, UInt8(body.count)] + body + [0x00]
    }

    // MARK: Enchimento

    /// Tira os zeros do fim. Reversivel porque o pacote tem tamanho fixo e o THP enche com zeros (specification.md).
    public static func trimmed(_ packet: [UInt8]) -> [UInt8] {
        var end = packet.count
        while end > 0 && packet[end - 1] == 0 { end -= 1 }
        return Array(packet[0..<end])
    }

    /// Completa com zeros ate `packetSize`. Mais que isso nao e um pacote do THP.
    public static func padded(_ data: [UInt8]) throws -> [UInt8] {
        guard data.count <= packetSize else { throw ColdNFCError.malformed }
        return data + [UInt8](repeating: 0, count: packetSize - data.count)
    }

    // MARK: Respostas

    /// A palavra de estado (SW1 SW2) e o que ela quer dizer.
    public enum Status: Equatable, Sendable {
        /// `90 00`: certo, e a fila do aparelho esta vazia depois deste pacote.
        case ok
        /// `91 xx`: certo, e ha mais `xx` pacotes na fila (o iPhone consulta de novo sem esperar).
        case more(Int)
        /// `6A 84`: a fila de entrada do aparelho esta cheia; o pacote nao foi aceito e nada saiu da fila. Repetir o
        /// mesmo APDU depois de uns 20 ms.
        case retry
        /// `69 85`: fora de hora (sem SELECT neste campo), ou a tela de encostar esta fechando.
        case notNow
        /// `6A 80`: comando malformado.
        case malformed
        /// `6A 82`: o AID nao existe ali (outro cartao, outro aparelho).
        case notFound
        /// `6F 00`: erro interno do aparelho.
        case internalError
        case other(UInt16)

        init(_ sw: UInt16) {
            switch sw {
            case 0x9000: self = .ok
            case 0x9100...0x91FF: self = .more(Int(sw & 0xFF))
            case 0x6A84: self = .retry
            case 0x6985: self = .notNow
            case 0x6A80: self = .malformed
            case 0x6A82: self = .notFound
            case 0x6F00: self = .internalError
            default: self = .other(sw)
            }
        }
    }

    public struct Response: Equatable, Sendable {
        public let data: [UInt8]
        public let sw: UInt16
        public var status: Status { Status(sw) }
    }

    /// Separa os dados da palavra de estado.
    public static func parse(_ raw: [UInt8]) throws -> Response {
        guard raw.count >= 2 else { throw ColdNFCError.malformed }
        return Response(data: Array(raw.dropLast(2)), sw: UInt16(raw[raw.count - 2]) << 8 | UInt16(raw[raw.count - 1]))
    }

    /// O que o aparelho responde ao SELECT.
    public struct SelectInfo: Equatable, Sendable {
        public let version: UInt8
        public let packetSize: Int
        /// A tela de encostar que esta aberta (pareamento passo n, espera pedido, espera busca, aviso de recusa).
        public let screen: UInt8
        /// O contador de toques do aparelho desde que ligou, para conferir com o registro dele.
        public let tapCounter: UInt16
    }

    /// A tela de encostar aberta no aparelho (byte 2 da resposta ao SELECT).
    public enum Screen {
        /// "Conectar um celular": pareamento novo (toque 1) ou reconexao com credencial e leitura.
        public static let connect: UInt8 = 0x01
        /// Pareamento, toque 2: buscar a aprovacao, mandar o metodo e o desafio.
        public static let pairingStep2: UInt8 = 0x02
        /// Pareamento, toque 3: o codigo esta na tela; a prova, a credencial e o fim.
        public static let pairingStep3: UInt8 = 0x03
    }

    /// `versao (1) | tamanho do pacote (1, 244) | tela aberta (1) | contador de toques (2)` e `90 00`.
    public static func parseSelect(_ raw: [UInt8]) throws -> SelectInfo {
        let response = try parse(raw)
        switch response.status {
        case .ok: break
        case .notFound: throw ColdNFCError.wrongDevice
        case .notNow: throw ColdNFCError.noResponse
        default: throw ColdNFCError.deviceError(response.sw)
        }
        guard response.data.count == 5 else { throw ColdNFCError.wrongDevice }
        let info = SelectInfo(version: response.data[0], packetSize: Int(response.data[1]), screen: response.data[2],
                              tapCounter: UInt16(response.data[3]) << 8 | UInt16(response.data[4]))
        // Outra versao do formato, ou outro tamanho de pacote: nao e a conversa que este app sabe ter.
        guard info.version == formatVersion, info.packetSize == packetSize else { throw ColdNFCError.wrongDevice }
        return info
    }
}

/// Os erros do toque, do lado do iPhone, em termos que a tela explica.
public enum ColdNFCError: Error, Equatable, Sendable {
    /// Este aparelho nao le NFC (iPad, iPhone antigo, simulador).
    case unavailable
    /// O leitor do iPhone esta ocupado (outro app, a Carteira da Apple).
    case readerBusy
    /// O dono fechou a folha do NFC.
    case cancelled
    /// O iPhone saiu de perto no meio de uma troca.
    case movedAway
    /// O iOS encerrou a leitura pelo prazo de cada sessao (cerca de 20 s).
    case sessionTimedOut
    /// O aparelho nao respondeu, ou respondeu "fora de hora" (sem a tela de conexao aberta).
    case noResponse
    /// Respondeu algo que nao e a Escalibur Cold, ou com outra versao do formato.
    case wrongDevice
    /// Resposta fora do formato.
    case malformed
    /// Palavra de estado de erro do aparelho.
    case deviceError(UInt16)
}

extension ColdAPDU {
    /// Os bytes de dados de um C-APDU curto (so os Lc bytes, sem cabecalho nem Le): o que o aparelho soma em "bytes
    /// recebidos" na tela Radio (NFC-FORMATO 6). O registro de toques conta igual, para os dois numeros baterem.
    public static func commandDataCount(_ command: [UInt8]) -> Int {
        guard command.count > 5 else { return 0 }
        return Int(command[4])
    }
}
