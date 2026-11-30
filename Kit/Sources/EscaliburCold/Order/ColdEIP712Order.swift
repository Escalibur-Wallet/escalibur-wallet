import EscaliburChains
import EscaliburCore

/// O montador do pedido EIP-712 (PEDIDO-FORMATO 4.3, familia 03, tipo 02): a porta do `ethereum.sign_typed_data` do
/// trezorlib sobre os dados tipados que o app ja validou (`EIP712ValidatedMessage`, que so existe depois da allowlist: a
/// ordem e o cancelamento da CoW). Nada de atalho: vai o EIP-712 padrao completo, o dominio e cada tipo declarado, e o
/// aparelho refaz o digesto sozinho a partir dos campos, mostra e assina.
///
/// A tabela leva uma `EthereumTypedDataStructAck` por tipo (chave `01 D1` + nome), com os membros na ordem declarada e o
/// `EthereumFieldType` do `get_field_type` do trezorlib, e uma `EthereumTypedDataValueAck` por folha e por tamanho de lista
/// dinamica (chave `01 D3` + cada indice do `member_path`), com os bytes do `encode_data` do trezorlib. O valor de cada
/// folha sai do mesmo numero, texto ou endereco que entrou no digesto do app: se o aparelho refizer outro digesto, a
/// assinatura nao confere com a chave da conta e nada e enviado (`ColdOrderCheck`).
public enum ColdEIP712Order {
    /// `EthereumDataType` da base.
    enum DataType: UInt64 {
        case uint = 1, int, bytes, string, bool, address, array, structure
    }

    /// Chave de tipo: o nome cabe em 62 bytes; caminho de valor: ate 15 niveis (PEDIDO-FORMATO 4.3).
    static let maximumTypeName = 62
    static let maximumPathDepth = 15

    /// A mensagem validada, pela conta dela.
    public static func build(_ message: EIP712ValidatedMessage, display: ColdOrderDisplay) throws -> ColdOrder {
        try build(path: message.account.path.components, typedData: message.typedData, chain: message.chain.id, display: display)
    }

    /// O pedido a partir dos dados tipados, como o `montar_eip712` da referencia (tools/pedido_lib.py).
    static func build(path: [UInt32], typedData: EIP712TypedData, chain: String, display: ColdOrderDisplay) throws -> ColdOrder {
        let types = typedData.types
        guard types[EIP712TypedData.domainTypeName] != nil else { throw ColdOrderError.unsupported("EIP-712 sem dominio") }
        var answers: [ColdOrderAnswer] = []
        for name in types.keys.sorted() {
            guard let fields = types[name] else { continue }
            guard name.utf8.count <= maximumTypeName else { throw ColdOrderError.tooLarge(bytes: name.utf8.count) }
            // Um nome de tipo que comeca como tipo atomico seria lido como atomico pelo trezorlib e pela base.
            if name != EIP712TypedData.domainTypeName, ["uint", "int", "bytes"].contains(where: name.hasPrefix) || ["string", "bool", "address"].contains(name) {
                throw ColdOrderError.unsupported("EIP-712 tipo \(name)")
            }
            let members = try fields.map { field -> [UInt8] in
                let type = try fieldType(field.type, types: types)
                return nested { m in
                    m.bytes(1, type)
                    m.string(2, field.name)
                }
            }
            let ack = ColdWireMessage(.ethereumTypedDataStructAck) { w in
                for member in members { w.bytes(1, member) }
            }
            answers.append(ColdOrderAnswer(key: .typedStruct(name), message: ColdOrderMessage(ack)))
        }

        var leaves: [([UInt32], [UInt8])] = []
        try walk(types: types, type: EIP712TypedData.domainTypeName, value: .object(typedData.domain), path: [0], into: &leaves)
        try walk(types: types, type: typedData.primaryType, value: .object(typedData.message), path: [1], into: &leaves)
        for (valuePath, bytes) in leaves {
            guard valuePath.count <= maximumPathDepth else { throw ColdOrderError.tooLarge(bytes: valuePath.count) }
            answers.append(ColdOrderAnswer(key: .typedValue(valuePath),
                                           message: ColdOrderMessage(ColdWireMessage(.ethereumTypedDataValueAck) { $0.bytes(1, bytes) })))
        }

        let opening = ColdWireMessage(.ethereumSignTypedData) { w in
            w.repeatedUInt32(1, path)
            w.string(2, typedData.primaryType)
            // metamask_v4_compat: o padrao que o trezorlib escreve (e o `eth_signTypedData_v4` que o app calcula).
            w.bool(3, true)
        }
        // O resultado e um EthereumTypedDataSignature: a assinatura de 65 bytes e o endereco (uns 111 bytes).
        let order = ColdOrder(kind: .signMessage, family: .eip712, chainID: chain, opening: ColdOrderMessage(opening), answers: answers,
                              display: display, expectedResult: ColdOrderExpectedResult(signatures: 1, bytes: 100...120))
        guard order.contentBytes <= ColdOrderLimits.maximumBytes else { throw ColdOrderError.tooLarge(bytes: order.contentBytes) }
        return order
    }

    // MARK: Tipos (get_field_type do trezorlib)

    static func fieldType(_ name: String, types: [String: [EIP712TypedData.Field]]) throws -> [UInt8] {
        var w = ProtoWriter()
        if name.hasSuffix("]"), let open = name.lastIndex(of: "[") {
            let inner = String(name[..<open])
            let digits = name[name.index(after: open)..<name.index(before: name.endIndex)]
            // Lista de listas: a base nao le (PEDIDO-FORMATO 4.3).
            guard !inner.hasSuffix("]") else { throw ColdOrderError.unsupported("EIP-712 lista de listas") }
            w.uint(1, DataType.array.rawValue)
            if !digits.isEmpty {
                guard let size = UInt64(digits) else { throw ColdOrderError.unsupported("EIP-712 \(name)") }
                w.uint(2, size)
            }
            w.bytes(3, try fieldType(inner, types: types))
        } else if name.hasPrefix("uint") || name.hasPrefix("int") {
            guard let bits = Int(name.drop { !$0.isNumber }), bits % 8 == 0, (8...256).contains(bits) else {
                throw ColdOrderError.unsupported("EIP-712 \(name)")
            }
            w.uint(1, (name.hasPrefix("uint") ? DataType.uint : DataType.int).rawValue)
            w.uint(2, UInt64(bits / 8))
        } else if name.hasPrefix("bytes") {
            w.uint(1, DataType.bytes.rawValue)
            if name != "bytes" {
                guard let size = Int(name.dropFirst(5)), (1...32).contains(size) else { throw ColdOrderError.unsupported("EIP-712 \(name)") }
                w.uint(2, UInt64(size))
            }
        } else if name == "string" {
            w.uint(1, DataType.string.rawValue)
        } else if name == "bool" {
            w.uint(1, DataType.bool.rawValue)
        } else if name == "address" {
            w.uint(1, DataType.address.rawValue)
        } else if let fields = types[name] {
            w.uint(1, DataType.structure.rawValue)
            w.uint(2, UInt64(fields.count))
            w.string(4, name)
        } else {
            throw ColdOrderError.unsupported("EIP-712 \(name)")
        }
        return w.bytes
    }

    // MARK: Valores (o laco do sign_typed_data e o encode_data do trezorlib)

    /// Cada pergunta de valor que o aparelho faz, na ordem dos campos: as folhas, e o tamanho de cada lista dinamica antes
    /// dos itens dela (o `_eip712_caminhos` da referencia).
    static func walk(types: [String: [EIP712TypedData.Field]], type: String, value: EIP712Value, path: [UInt32],
                     into leaves: inout [([UInt32], [UInt8])]) throws {
        if type.hasSuffix("]"), let open = type.lastIndex(of: "[") {
            guard case .array(let items) = value else { throw ColdOrderError.unsupported("EIP-712 valor de \(type)") }
            let inner = String(type[..<open])
            let fixed = type[type.index(after: open)..<type.index(before: type.endIndex)]
            if fixed.isEmpty {
                guard items.count <= Int(UInt16.max) else { throw ColdOrderError.tooLarge(bytes: items.count) }
                leaves.append((path, UInt16(items.count).bigEndianByteArray))
            }
            for (index, item) in items.enumerated() {
                try walk(types: types, type: inner, value: item, path: path + [UInt32(index)], into: &leaves)
            }
        } else if let fields = types[type] {
            guard case .object(let members) = value else { throw ColdOrderError.unsupported("EIP-712 valor de \(type)") }
            for (index, field) in fields.enumerated() {
                guard let member = members[field.name] else { throw ColdOrderError.unsupported("EIP-712 falta \(field.name)") }
                try walk(types: types, type: field.type, value: member, path: path + [UInt32(index)], into: &leaves)
            }
        } else {
            leaves.append((path, try encode(value, as: type)))
        }
    }

    static func encode(_ value: EIP712Value, as type: String) throws -> [UInt8] {
        do {
            return try EIP712TypedData.leafBytes(value, type: type)
        } catch {
            throw ColdOrderError.unsupported("EIP-712 valor de \(type)")
        }
    }
}
