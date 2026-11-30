/// Protocol Buffers (formato de fio da versao 2), so o que as mensagens usadas aqui precisam: varint, bytes,
/// texto, booleano, enum, uint32 repetido (sem `packed`, como o proto2 e o trezorlib codificam) e mensagem
/// aninhada. Os campos saem em ordem crescente de numero, como o `protobuf.dump_message` do trezorlib.
struct ProtoWriter {
    private(set) var bytes: [UInt8] = []

    private mutating func varint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            bytes.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        bytes.append(UInt8(v))
    }

    private mutating func key(_ field: UInt32, _ wireType: UInt8) {
        varint(UInt64(field) << 3 | UInt64(wireType))
    }

    mutating func uint(_ field: UInt32, _ value: UInt64?) {
        guard let value else { return }
        key(field, 0)
        varint(value)
    }

    mutating func bool(_ field: UInt32, _ value: Bool?) {
        guard let value else { return }
        uint(field, value ? 1 : 0)
    }

    mutating func bytes(_ field: UInt32, _ value: [UInt8]?) {
        guard let value else { return }
        key(field, 2)
        varint(UInt64(value.count))
        bytes += value
    }

    mutating func string(_ field: UInt32, _ value: String?) {
        guard let value else { return }
        bytes(field, Array(value.utf8))
    }

    mutating func repeatedUInt32(_ field: UInt32, _ values: [UInt32]) {
        for v in values { uint(field, UInt64(v)) }
    }
}

/// Le uma mensagem inteira em campos. Recusa o que estiver malformado (varint longo demais, tamanho que
/// passa do fim, tipos de fio de grupo); campos desconhecidos sao lidos e ignorados por quem consulta.
struct ProtoReader {
    enum Failure: Error, Equatable {
        case malformed
        case missingField(UInt32)
        case invalidUTF8(UInt32)
    }

    enum Value: Equatable {
        case varint(UInt64)
        case bytes([UInt8])
        case fixed32(UInt32)
        case fixed64(UInt64)
    }

    private(set) var fields: [UInt32: [Value]] = [:]

    init(_ data: [UInt8]) throws {
        var i = 0
        func readVarint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                guard i < data.count, shift < 64 else { throw Failure.malformed }
                let b = data[i]
                i += 1
                if shift == 63 && b > 1 { throw Failure.malformed }
                result |= UInt64(b & 0x7F) << shift
                if b & 0x80 == 0 { return result }
                shift += 7
            }
        }
        func readFixed(_ n: Int) throws -> UInt64 {
            guard data.count - i >= n else { throw Failure.malformed }
            var v: UInt64 = 0
            for j in 0..<n { v |= UInt64(data[i + j]) << (8 * UInt64(j)) }
            i += n
            return v
        }
        while i < data.count {
            let key = try readVarint()
            let field = key >> 3
            guard field > 0, field <= UInt64(UInt32.max) >> 3 else { throw Failure.malformed }
            let value: Value
            switch key & 7 {
            case 0: value = .varint(try readVarint())
            case 1: value = .fixed64(try readFixed(8))
            case 2:
                let length = try readVarint()
                guard length <= UInt64(data.count - i) else { throw Failure.malformed }
                value = .bytes(Array(data[i..<(i + Int(length))]))
                i += Int(length)
            case 5: value = .fixed32(UInt32(try readFixed(4)))
            default: throw Failure.malformed
            }
            fields[UInt32(field), default: []].append(value)
        }
    }

    // MARK: Leitura por campo (o ultimo valor vence, como no protobuf)

    func uint(_ field: UInt32) throws -> UInt64? {
        guard let last = fields[field]?.last else { return nil }
        guard case .varint(let v) = last else { throw Failure.malformed }
        return v
    }

    func uint32(_ field: UInt32) throws -> UInt32? {
        guard let v = try uint(field) else { return nil }
        guard v <= UInt64(UInt32.max) else { throw Failure.malformed }
        return UInt32(v)
    }

    func bool(_ field: UInt32) throws -> Bool? {
        guard let v = try uint(field) else { return nil }
        return v != 0
    }

    func bytes(_ field: UInt32) throws -> [UInt8]? {
        guard let last = fields[field]?.last else { return nil }
        guard case .bytes(let b) = last else { throw Failure.malformed }
        return b
    }

    func string(_ field: UInt32) throws -> String? {
        guard let b = try bytes(field) else { return nil }
        // Ida e volta: String(decoding:) troca o byte invalido por U+FFFD, e entao o texto nao volta igual.
        let s = String(decoding: b, as: UTF8.self)
        guard Array(s.utf8) == b else { throw Failure.invalidUTF8(field) }
        return s
    }

    func required<T>(_ field: UInt32, _ read: (UInt32) throws -> T?) throws -> T {
        guard let v = try read(field) else { throw Failure.missingField(field) }
        return v
    }

    /// Enum ou uint32 repetido, aceitando as duas codificacoes (um varint por campo, ou `packed`).
    func repeatedUInt32(_ field: UInt32) throws -> [UInt32] {
        var out: [UInt32] = []
        for value in fields[field] ?? [] {
            switch value {
            case .varint(let v):
                guard v <= UInt64(UInt32.max) else { throw Failure.malformed }
                out.append(UInt32(v))
            case .bytes(let packed):
                var j = 0
                while j < packed.count {
                    var result: UInt64 = 0
                    var shift: UInt64 = 0
                    while true {
                        guard j < packed.count, shift < 64 else { throw Failure.malformed }
                        let b = packed[j]
                        j += 1
                        result |= UInt64(b & 0x7F) << shift
                        if b & 0x80 == 0 { break }
                        shift += 7
                    }
                    guard result <= UInt64(UInt32.max) else { throw Failure.malformed }
                    out.append(UInt32(result))
                }
            default: throw Failure.malformed
            }
        }
        return out
    }
}
