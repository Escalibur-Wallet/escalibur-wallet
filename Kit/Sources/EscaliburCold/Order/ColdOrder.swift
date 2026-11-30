import EscaliburChains
import EscaliburCore

/// O pedido completo de assinatura (PEDIDO-COMPLETO 2 e 3.1), no que nao depende do formato do pacote: a mensagem
/// de abertura da base (`SignTx`, `EthereumSignTxEIP1559`...) e a tabela de respostas, as mesmas mensagens protobuf
/// que o host da base mandaria, cada uma presa a pergunta que o aparelho vai fazer. O aparelho roda o codigo de
/// assinatura da base sobre um host local que so escolhe bytes desta tabela; nada aqui e montado depois da revisao.
///
/// O empacotamento em bytes (cabecalho, registros em ordem de chave, hash final) e o transporte em toques seguem o
/// PEDIDO-FORMATO v1 (`ColdOrderWire`): este tipo e o conteudo, e o pacote e uma funcao dele.
public struct ColdOrder: Sendable, Equatable {
    /// PEDIDO-COMPLETO 3.1, byte 5 do cabecalho.
    public enum Kind: UInt8, Sendable, Equatable {
        case signTransaction = 1
        case signMessage = 2
        case publicKeys = 3
    }

    /// A familia da abertura (so conferencia: o aparelho decide pela abertura, e as duas tem de bater). O codigo e o do
    /// byte 6 do cabecalho (PEDIDO-FORMATO 4).
    public enum Family: String, Sendable, Equatable, Codable {
        case bitcoin
        case evm
        /// Dados tipados EIP-712 (sempre com o tipo 02, mensagem).
        case eip712
        case solana
        case tron
        case xrp
        case stellar
        case cardano
        /// As redes de envio novas (PEDIDO-FORMATO, redes novas pela fria): abertura sozinha, tabela vazia.
        case near
        case aptos
        case sui
        case ton
        case polkadot

        public var code: UInt8 {
            switch self {
            case .bitcoin: return 0x01
            case .evm: return 0x02
            case .eip712: return 0x03
            case .solana: return 0x04
            case .tron: return 0x05
            case .xrp: return 0x06
            case .stellar: return 0x07
            case .cardano: return 0x08
            case .near: return 0x09
            case .aptos: return 0x0A
            case .sui: return 0x0B
            case .ton: return 0x0C
            case .polkadot: return 0x0D
            }
        }
    }

    public let kind: Kind
    public let family: Family
    /// A rede do plano (Bitcoin, Ethereum, Base...).
    public let chainID: String
    /// A mensagem que abre o fluxo da base no aparelho.
    public let opening: ColdOrderMessage
    /// As respostas, uma por pergunta (no pacote, em ordem crescente de chave).
    public let answers: [ColdOrderAnswer]
    /// O que o aparelho tem de mostrar na revisao. O app mostra o mesmo na espera, para o dono comparar.
    public let display: ColdOrderDisplay
    /// Quantas assinaturas e quantos bytes de resultado o app espera (PEDIDO 7.4, conferencia 2).
    public let expectedResult: ColdOrderExpectedResult
    /// A carteira do aparelho que assina (byte 7 do cabecalho, PEDIDO-FORMATO 7 item 6). Tem de ser a ligada no aparelho:
    /// com a passphrase ligada, so a 01; com ela desligada, so a 00. Senao o aparelho recusa antes de qualquer tela
    /// (`ComPassphrase`). O app nunca leva a passphrase: com a 01, o aparelho pede a passphrase na tela dele, depois da
    /// revisao e antes do deslizar.
    public var wallet: Wallet = .standard

    /// PEDIDO-FORMATO 2, byte 7 do cabecalho.
    public enum Wallet: UInt8, Sendable, Equatable, Codable {
        /// So as palavras (a passphrase desligada no aparelho).
        case standard = 0
        /// A carteira com passphrase, a ligada no aparelho (as chaves publicas guardadas quando ela foi ligada).
        case passphrase = 1
    }

    /// A resposta de uma pergunta, se a tabela tem. Chave repetida nao existe (o montador confere).
    public func answer(for key: ColdOrderKey) -> ColdOrderMessage? {
        answers.first { $0.key == key }?.message
    }

    /// O tamanho do pacote inteiro (PEDIDO-FORMATO 2): cabecalho, registros e hash.
    public var contentBytes: Int {
        16 + 4 + 2 + opening.payload.count + answers.reduce(0) { $0 + 4 + 1 + $1.key.bytes.count + 2 + $1.message.payload.count } + 32
    }
}

/// Uma mensagem protobuf da base, pronta: o tipo do fio e os bytes.
public struct ColdOrderMessage: Sendable, Equatable {
    public let type: UInt16
    public let payload: [UInt8]

    public init(type: UInt16, payload: [UInt8]) {
        self.type = type
        self.payload = payload
    }

    init(_ message: ColdWireMessage) {
        self.init(type: message.type, payload: message.payload)
    }

    var wire: ColdWireMessage { ColdWireMessage(rawType: type, payload: payload) }
}

/// A pergunta do aparelho que uma resposta atende (PEDIDO-FORMATO 3): o tipo da mensagem da pergunta e os campos que a
/// identificam, nunca o que o aparelho devolve.
public enum ColdOrderKey: Sendable, Hashable {
    /// Bitcoin: `TxRequest(request_type, request_index, tx_hash)`. O hash e o da transacao anterior, na ordem do explorador
    /// (como o `tx_hash` do TxRequest); vazio quando a pergunta e sobre a transacao que se assina.
    case bitcoin(request: ColdBitcoinRequest, txHash: [UInt8], index: UInt32)
    /// EVM: o pedaco dos dados que o `EthereumTxRequest` pede, pelo deslocamento e pelo tamanho.
    case evmData(offset: UInt32, size: UInt16)
    /// Tron, Stellar e Cardano: a n-esima leitura do fluxo (0 a primeira), sem contar as respostas de botao. Tron: o
    /// contrato; Stellar: cada operacao, na ordem; Cardano: cada entrada, cada saida, o pedido de testemunha e os dois
    /// `CardanoTxHostAck`.
    case sequence(UInt16)
    /// EIP-712: o `EthereumTypedDataStructRequest` de um tipo, pelo nome.
    case typedStruct(String)
    /// EIP-712: o `EthereumTypedDataValueRequest` de um `member_path` (`[0, ...]` o dominio, `[1, ...]` a mensagem).
    case typedValue([UInt32])

    /// Os bytes da chave no pacote: `00 15` + request_type (1) + request_index (4) + tx_hash (0 ou 32); `00 3B` +
    /// deslocamento (4) + tamanho (2).
    public var bytes: [UInt8] {
        switch self {
        case .bitcoin(let request, let hash, let index):
            return [0x00, 0x15, UInt8(request.rawValue)] + index.bigEndianByteArray + hash
        case .evmData(let offset, let size):
            return [0x00, 0x3B] + offset.bigEndianByteArray + [UInt8(size >> 8), UInt8(size & 0xFF)]
        case .sequence(let position):
            return [0xFF, 0xFF, UInt8(position >> 8), UInt8(position & 0xFF)]
        case .typedStruct(let name):
            return [0x01, 0xD1] + Array(name.utf8)
        case .typedValue(let path):
            return [0x01, 0xD3] + path.flatMap(\.bigEndianByteArray)
        }
    }
}

/// `TxRequest.RequestType` da base.
public enum ColdBitcoinRequest: UInt32, Sendable, Hashable {
    case input = 0
    case output = 1
    case meta = 2
    case finished = 3
    case extraData = 4
    case originalInput = 5
    case originalOutput = 6
    case paymentRequest = 7
}

public struct ColdOrderAnswer: Sendable, Equatable {
    public let key: ColdOrderKey
    public let message: ColdOrderMessage
}

/// O que a tela do aparelho tem de mostrar, em unidades da rede: o app formata e mostra na espera (galeria E,
/// "O aparelho tem de mostrar").
public struct ColdOrderDisplay: Sendable, Equatable {
    /// O valor que sai para o destino (no ERC-20, em unidades do token).
    public let amount: BigUInt
    /// O ativo do valor (`Asset.id` da lista do app), para o app achar simbolo e casas.
    public let assetID: String
    /// O destino como o aparelho mostra (no ERC-20, quem recebe o token, e nao o contrato).
    public let destination: String
    /// A taxa: no Bitcoin, a exata; na EVM, o maximo (gas x preco maximo); no XRP, a da transacao; no token TRC-20, o
    /// `fee_limit`. `nil` quando a taxa nao vai nos bytes do pedido e o aparelho nao a mostra (TRX: a rede queima banda).
    public let fee: BigUInt?

    public init(amount: BigUInt, assetID: String, destination: String, fee: BigUInt?) {
        self.amount = amount
        self.assetID = assetID
        self.destination = destination
        self.fee = fee
    }
}

/// O resultado esperado, para conferir o tamanho do que volta antes de qualquer outra coisa.
public struct ColdOrderExpectedResult: Sendable, Equatable {
    /// Quantas assinaturas (uma por entrada no Bitcoin; uma na EVM).
    public let signatures: Int
    /// A faixa do tamanho do resultado inteiro, em bytes de protobuf (as mensagens da base que levam resultado).
    public let bytes: ClosedRange<Int>
}

/// Por que um pedido nao pode ser montado, ou por que o resultado foi recusado.
public enum ColdOrderError: Error, Sendable, Equatable {
    /// A rede ou o tipo de transacao ainda nao tem montador para a carteira fria.
    case unsupported(String)
    /// Falta a transacao anterior de uma entrada, ou ela nao fecha com o outpoint, ou o valor nao e o da entrada.
    case previousTransaction(UTXOOutpoint)
    /// Uma saida nao tem endereco que o aparelho entenda.
    case outputWithoutAddress(Int)
    /// O pedido passa do teto do aparelho (PEDIDO-COMPLETO 4.1 e 4.2).
    case tooLarge(bytes: Int)
    /// O aparelho mandou no resultado uma mensagem que nao e de resultado.
    case unexpectedResult(String)
    /// O resultado nao tem a forma esperada (assinatura faltando, repetida, fora do tamanho).
    case malformedResult(String)
    /// A assinatura nao confere com a chave publica guardada e com a transacao que o app montou: nada e transmitido.
    case signatureMismatch
    /// A transacao que o aparelho devolveu nao e, byte a byte, a que o app montou e o dono reviu: nada e transmitido.
    case transactionMismatch
    /// O formato do pacote (PEDIDO-FORMATO) ainda nao esta no Kit: o pedido nao pode ir por toque.
    case formatPending
    /// O valor, o destino ou a taxa que o app mostraria na espera nao sao os dos campos que vao ao aparelho: nada e
    /// entregue (o dono compararia uma coisa e o aparelho mostraria outra).
    case displayMismatch
    /// A assinatura confere, mas o prazo gravado na transacao ja passou (a revisao no aparelho nao tem prazo): a rede nao a
    /// aceita mais, nada e transmitido, e o dono monta de novo. Nunca vira `signatureMismatch`, que e o alarme de aparelho
    /// que assinou outra coisa.
    case expired
}

/// O teto do pedido: o buffer de 32 KB do aparelho (PEDIDO-COMPLETO 4.2, suposicao S5), menos o envelope.
public enum ColdOrderLimits {
    public static let maximumBytes = 32 * 1024
    /// Ate aqui, um toque curto; ate `longTapBytes`, um toque com "Mantenha encostado"; acima, mais toques (PEDIDO 4.1).
    public static let shortTapBytes = 6 * 1024
    public static let longTapBytes = 24 * 1024

    /// Quantos toques a entrega leva (as faixas do PEDIDO 4.1: ate 24 KB, um; acima, um a mais a cada 24 KB).
    public static func deliveryTaps(bytes: Int) -> Int {
        bytes <= longTapBytes ? 1 : (bytes + longTapBytes - 1) / longTapBytes
    }
}
