/// O meio fisico ate a carteira fria: pacotes de tamanho fixo, em ordem, sem garantia de entrega.
///
/// Quem usa o modulo injeta a implementacao: no app, a do NFC por toques (`ColdTapTransport`, pacotes de 244 bytes
/// dentro de APDUs); nos testes do Kit, a do emulador por UDP (64 bytes) e a ponte NFC dele. Este modulo nao abre rede nem radio:
/// tudo que sai e entra do aparelho passa por aqui.
public protocol ColdTransport: Sendable {
    /// Tamanho de cada pacote, em bytes: 64 no USB e no UDP do emulador, 244 no NFC.
    var packetSize: Int { get }

    /// Manda um pacote de exatamente `packetSize` bytes.
    func send(_ packet: [UInt8]) async throws

    /// Espera o proximo pacote ate `timeout`; sem pacote nesse tempo, lanca `ColdTransportError.timeout`.
    func receive(timeout: Duration) async throws -> [UInt8]
}

public enum ColdTransportError: Error, Equatable, Sendable {
    case timeout
    case disconnected
    case wrongPacketSize
}
