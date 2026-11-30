import Foundation

/// Quem quer saber o que passou pelo canal com o aparelho, mensagem por mensagem. O `ColdDevice` avisa cada mensagem
/// do THP (alocacao, handshake e as de aplicacao ja decifradas, pelo nome e pelo tamanho); o transporte por toque avisa
/// cada APDU e cada pacote. Nunca recebe o conteudo: so nome, sentido e quantidade de bytes.
public protocol ColdTrafficObserver: AnyObject, Sendable {
    func coldTraffic(_ event: ColdTrafficEvent)
}

/// Um acontecimento no canal, sem conteudo.
public enum ColdTrafficEvent: Sendable, Equatable {
    /// Uma mensagem do THP inteira (as de aplicacao pelo nome do protobuf, as do canal pelo nome do quadro), com o
    /// tamanho do que ela leva (decifrado, nas de aplicacao).
    case message(ColdTrafficDirection, name: String, bytes: Int)
    /// Um pacote THP de `packetSize` bytes (antes de cortar os zeros do fim).
    case packet(ColdTrafficDirection)
    /// Um APDU e a resposta dele, no ar: bytes do comando e da resposta (com SW1 SW2).
    case apdu(commandBytes: Int, responseBytes: Int)
}

public enum ColdTrafficDirection: String, Sendable, Codable, Equatable {
    /// Do iPhone para o aparelho.
    case toDevice
    /// Do aparelho para o iPhone.
    case fromDevice
}

/// As contas de um toque, do comeco ao fim. Sem conteudo: o registro de toques guarda so isto.
public struct ColdTapCounters: Sendable, Codable, Equatable {
    public var apdus = 0
    public var apduBytesToDevice = 0
    public var apduBytesFromDevice = 0
    public var packetsToDevice = 0
    public var packetsFromDevice = 0
    public var messagesToDevice: [ColdTapMessage] = []
    public var messagesFromDevice: [ColdTapMessage] = []

    public init() {}

    public var messageBytesToDevice: Int { messagesToDevice.reduce(0) { $0 + $1.bytes } }
    public var messageBytesFromDevice: Int { messagesFromDevice.reduce(0) { $0 + $1.bytes } }
}

/// Uma mensagem no registro: o nome e o tamanho. Nunca o conteudo.
public struct ColdTapMessage: Sendable, Codable, Equatable {
    public let name: String
    public let bytes: Int

    public init(name: String, bytes: Int) {
        self.name = name
        self.bytes = bytes
    }
}

/// O contador de um toque. O transporte zera no comeco de cada toque e le no fim; o `ColdDevice` e o transporte
/// escrevem de atores diferentes, por isso a trava.
public final class ColdTapMeter: ColdTrafficObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var counters = ColdTapCounters()

    public init() {}

    public func coldTraffic(_ event: ColdTrafficEvent) {
        lock.lock()
        defer { lock.unlock() }
        switch event {
        case .message(.toDevice, let name, let bytes): counters.messagesToDevice.append(ColdTapMessage(name: name, bytes: bytes))
        case .message(.fromDevice, let name, let bytes): counters.messagesFromDevice.append(ColdTapMessage(name: name, bytes: bytes))
        case .packet(.toDevice): counters.packetsToDevice += 1
        case .packet(.fromDevice): counters.packetsFromDevice += 1
        case .apdu(let command, let response):
            counters.apdus += 1
            counters.apduBytesToDevice += command
            counters.apduBytesFromDevice += response
        }
    }

    /// Le e zera: o que passou desde a ultima leitura e um toque.
    public func take() -> ColdTapCounters {
        lock.lock()
        defer { lock.unlock() }
        let taken = counters
        counters = ColdTapCounters()
        return taken
    }

    public var current: ColdTapCounters {
        lock.lock()
        defer { lock.unlock() }
        return counters
    }
}
