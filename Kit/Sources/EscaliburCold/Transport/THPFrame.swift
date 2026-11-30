/// O enquadramento da camada de transporte do THP (docs/common/thp/specification.md, "Transport layer"):
/// byte de controle, canal, tamanho, CRC-32 e o corte em pacotes de tamanho fixo.
enum THPControl {
    static let continuation: UInt8 = 0x80
    static let channelAllocationRequest: UInt8 = 0x40
    static let channelAllocationResponse: UInt8 = 0x41
    static let transportError: UInt8 = 0x42
    static let ping: UInt8 = 0x43
    static let pong: UInt8 = 0x44
    static let codecV1: UInt8 = 0x3F

    static let handshakeInitRequest: UInt8 = 0x00
    static let handshakeInitResponse: UInt8 = 0x01
    static let handshakeCompletionRequest: UInt8 = 0x02
    static let handshakeCompletionResponse: UInt8 = 0x03
    static let encryptedTransport: UInt8 = 0x04

    static let dataMask: UInt8 = 0xE7
    static let seqBit: UInt8 = 0x10
    static let ackBit: UInt8 = 0x08
    static let ackMask: UInt8 = 0xF7
    static let ackBase: UInt8 = 0x20

    static func isContinuation(_ c: UInt8) -> Bool { c & 0x80 != 0 }
    static func isAck(_ c: UInt8) -> Bool { c & ackMask == ackBase }
    /// Mensagens que levam bit de sequencia (handshake e transporte cifrado).
    static func isData(_ c: UInt8) -> Bool { c & 0xE0 == 0 && c & dataMask <= encryptedTransport }
    static func kind(_ c: UInt8) -> UInt8 { c & dataMask }
    static func seq(_ c: UInt8) -> Bool { c & seqBit != 0 }
    static func ackSeq(_ c: UInt8) -> Bool { c & ackBit != 0 }
    static func ack(for seq: Bool) -> UInt8 { ackBase | (seq ? ackBit : 0) }
}

/// Os codigos de erro da camada de transporte (byte unico do `transport_error`).
public enum THPTransportErrorCode: UInt8, Sendable {
    case busy = 1
    case unallocatedChannel = 2
    case decryptionFailed = 3
    case deviceLocked = 5
}

/// Uma mensagem da camada de transporte, ja sem pacotes: controle, canal e dados (sem o CRC).
struct THPFrame: Equatable {
    static let broadcastChannel: UInt16 = 0xFFFF
    static let initHeaderLength = 5
    static let continuationHeaderLength = 3
    static let checksumLength = 4

    let control: UInt8
    let channel: UInt16
    let data: [UInt8]

    enum Failure: Error, Equatable {
        case tooLong
        case badChecksum
        case malformed
    }

    /// Cabecalho + dados + CRC, antes do corte em pacotes (o `Message.to_bytes` do trezorlib).
    func serialized() throws -> [UInt8] {
        let length = data.count + Self.checksumLength
        guard length <= Int(UInt16.max) else { throw Failure.tooLong }
        var out: [UInt8] = [control, UInt8(channel >> 8), UInt8(channel & 0xFF), UInt8(length >> 8), UInt8(length & 0xFF)]
        out += data
        let crc = CRC32.checksum(out)
        out += [UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)]
        return out
    }

    /// Os pacotes de `packetSize` bytes: o de inicio com o cabecalho, os de continuacao com 0x80 e o canal,
    /// o ultimo completado com zeros.
    func packets(packetSize: Int) throws -> [[UInt8]] {
        precondition(packetSize > Self.initHeaderLength)
        let bytes = try serialized()
        var packets: [[UInt8]] = []
        var first = Array(bytes.prefix(packetSize))
        first += [UInt8](repeating: 0, count: packetSize - first.count)
        packets.append(first)
        var offset = min(packetSize, bytes.count)
        let room = packetSize - Self.continuationHeaderLength
        while offset < bytes.count {
            let end = min(offset + room, bytes.count)
            var packet: [UInt8] = [THPControl.continuation, UInt8(channel >> 8), UInt8(channel & 0xFF)]
            packet += bytes[offset..<end]
            packet += [UInt8](repeating: 0, count: packetSize - packet.count)
            packets.append(packet)
            offset = end
        }
        return packets
    }
}

/// Remonta uma mensagem a partir dos pacotes, como o `read_and_assemble` do trezorlib: pacote de continuacao
/// sem inicio e descartado; um novo inicio no meio recomeca a remontagem.
struct THPReassembler {
    private var control: UInt8 = 0
    private var channel: UInt16 = 0
    private var expected = 0
    private var buffer: [UInt8] = []
    private var active = false

    enum Outcome: Equatable {
        case needMore
        case frame(THPFrame)
        case discarded
    }

    mutating func push(_ packet: [UInt8]) -> Outcome {
        guard let first = packet.first else { return .discarded }
        if THPControl.isContinuation(first) {
            guard active, packet.count >= THPFrame.continuationHeaderLength else { return .discarded }
            let cid = UInt16(packet[1]) << 8 | UInt16(packet[2])
            guard cid == channel else { return active ? .needMore : .discarded }
            buffer += packet[THPFrame.continuationHeaderLength...]
        } else {
            guard packet.count >= THPFrame.initHeaderLength else { return .discarded }
            control = first
            channel = UInt16(packet[1]) << 8 | UInt16(packet[2])
            expected = Int(packet[3]) << 8 | Int(packet[4])
            buffer = Array(packet[THPFrame.initHeaderLength...])
            active = true
            guard expected >= THPFrame.checksumLength else {
                active = false
                return .discarded
            }
        }
        guard buffer.count >= expected else { return .needMore }
        active = false
        let payload = Array(buffer.prefix(expected))
        let data = Array(payload.prefix(expected - THPFrame.checksumLength))
        let received = payload.suffix(THPFrame.checksumLength).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let header: [UInt8] = [control, UInt8(channel >> 8), UInt8(channel & 0xFF), UInt8(expected >> 8), UInt8(expected & 0xFF)]
        guard CRC32.checksum(header + data) == received else { return .discarded }
        return .frame(THPFrame(control: control, channel: channel, data: data))
    }
}

/// CRC-32-IEEE (polinomio refletido 0xEDB88320), o `zlib.crc32` do trezorlib.
enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
        return c
    }

    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in bytes { crc = table[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}
