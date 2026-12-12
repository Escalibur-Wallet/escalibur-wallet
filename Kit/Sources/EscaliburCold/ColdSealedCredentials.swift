import EscaliburCore
import Foundation

/// Onde os itens das credenciais moram, como este modulo ve: no app, o chaveiro do iPhone (item so deste aparelho, sem
/// sincronizar, fora do backup). O modulo nunca toca o chaveiro: o app passa estas cinco funcoes.
public protocol ColdCredentialItems: Sendable {
    /// Os nomes guardados com este prefixo. Falhou: erro, nunca lista vazia.
    func names(prefix: String) throws -> [String]
    /// O conteudo do item, nil se nao existe.
    func read(_ name: String) throws -> Data?
    func add(_ data: Data, name: String) throws
    /// Altera no lugar: o item de antes continua valendo se a gravacao falhar.
    func update(_ data: Data, name: String) throws
    func delete(_ name: String) throws
}

/// O selo das credenciais de reconexao: cifra e abre o conteudo, e da o nome do item a partir da chave do aparelho. O app
/// monta com chaves derivadas da chave do indice dos metadados, que so existe com o app destravado (como o `ColdFileSeal`);
/// este modulo nunca ve chave nenhuma.
public struct ColdCredentialSeal: Sendable {
    public let content: ColdFileSeal
    /// O nome do item de um aparelho: um resumo com chave, que nao revela a chave do aparelho nem se repete entre instalacoes.
    public let name: @Sendable ([UInt8]) -> String

    public init(content: ColdFileSeal, name: @escaping @Sendable ([UInt8]) -> String) {
        self.content = content
        self.name = name
    }
}

/// O app esta travado: sem o selo, nenhuma credencial e lida, gravada nem apagada.
public struct ColdCredentialsLocked: Error, Equatable, Sendable {
    public init() {}
}

/// O item gravado nao voltou igual na leitura de conferencia: a credencial nao conta como guardada.
public struct ColdCredentialNotStored: Error, Equatable, Sendable {
    public init() {}
}

/// As credenciais de reconexao, cifradas pelo selo antes de irem para o armazenamento (pentest final, 07/12/2026): quem le o
/// chaveiro com o iPhone desbloqueado, sem o PIN do app, nao le a chave estatica do app nem a credencial, e o nome do item
/// nao diz de qual aparelho e. Um item por aparelho.
///
/// Os itens da versao anterior (`cold.<chave do aparelho em hex>`, JSON em claro) continuam valendo ate `migrateLegacy`
/// regravar cada um cifrado: o antigo so sai depois de o novo ser lido de volta e conferido.
///
/// Um item cifrado que o selo de agora nao abre (de outra chave) fica onde esta: nada aqui apaga o que nao conseguiu ler.
public struct ColdSealedCredentials: ColdCredentialStore {
    /// O prefixo dos itens cifrados: so separa estes dos outros itens do app.
    public static let prefix = "lk."
    /// O prefixo dos itens da versao anterior, em claro e com a chave do aparelho no nome.
    public static let legacyPrefix = "cold."

    let items: any ColdCredentialItems
    /// O selo de agora; nil com o app travado.
    let seal: @Sendable () -> ColdCredentialSeal?

    public init(items: any ColdCredentialItems, seal: @escaping @Sendable () -> ColdCredentialSeal?) {
        self.items = items
        self.seal = seal
    }

    private struct Item: Codable {
        let device: String
        let host: String
        let credential: String
    }

    static func encode(_ record: ColdPairingRecord) throws -> Data {
        try JSONEncoder().encode(Item(device: Hex.encode(record.deviceStaticPublicKey),
                                      host: record.hostStaticPrivateKey.withUnsafeBytes { Hex.encode(Array($0)) },
                                      credential: Hex.encode(record.credential)))
    }

    static func decode(_ data: Data) -> ColdPairingRecord? {
        guard let item = try? JSONDecoder().decode(Item.self, from: data),
              let device = Hex.decode(item.device), let host = Hex.decode(item.host), let credential = Hex.decode(item.credential),
              device.count == 32, host.count == 32 else { return nil }
        let secret = SecureBytes(capacity: 32)
        secret.replaceAll(with: host)
        return ColdPairingRecord(deviceStaticPublicKey: device, hostStaticPrivateKey: secret, credential: credential)
    }

    static func legacyName(_ device: [UInt8]) -> String { legacyPrefix + Hex.encode(device) }

    private func current() throws -> ColdCredentialSeal {
        guard let seal = seal() else { throw ColdCredentialsLocked() }
        return seal
    }

    /// O item cifrado `name`, aberto e conferido: o nome tem de ser o do aparelho que esta dentro.
    private func sealedRecord(_ name: String, seal: ColdCredentialSeal) throws -> ColdPairingRecord? {
        guard let data = try items.read(name), let plain = try? seal.content.open(data), let record = Self.decode(plain),
              Self.prefix + seal.name(record.deviceStaticPublicKey) == name else { return nil }
        return record
    }

    private static func same(_ a: ColdPairingRecord, _ b: ColdPairingRecord) -> Bool {
        a.deviceStaticPublicKey == b.deviceStaticPublicKey && a.credential == b.credential
            && a.hostStaticPrivateKey.withUnsafeBytes { Array($0) } == b.hostStaticPrivateKey.withUnsafeBytes { Array($0) }
    }

    public func pairingRecords() async throws -> [ColdPairingRecord] {
        let seal = try current()
        var records = try items.names(prefix: Self.prefix).compactMap { try sealedRecord($0, seal: seal) }
        // Os da versao anterior que a migracao ainda nao levou: valem, menos o de um aparelho que ja tem o item cifrado.
        for name in try items.names(prefix: Self.legacyPrefix) {
            guard let data = try items.read(name), let record = Self.decode(data), Self.legacyName(record.deviceStaticPublicKey) == name,
                  !records.contains(where: { $0.deviceStaticPublicKey == record.deviceStaticPublicKey }) else { continue }
            records.append(record)
        }
        return records
    }

    /// Grava por cima do item do mesmo aparelho, no lugar: a credencial de antes so deixa de valer com a nova gravada. Um
    /// item que nao existia nasce. O gravado e lido de volta e conferido antes de o item da versao anterior sair.
    public func save(_ record: ColdPairingRecord) async throws {
        let seal = try current()
        let name = Self.prefix + seal.name(record.deviceStaticPublicKey)
        let data = try seal.content.seal(try Self.encode(record))
        try write(data, name: name)
        guard let back = try sealedRecord(name, seal: seal), Self.same(back, record) else { throw ColdCredentialNotStored() }
        try? items.delete(Self.legacyName(record.deviceStaticPublicKey))
    }

    /// No lugar quando o item existe (nunca apagar e criar: o criar que falha depois do apagar perdia a credencial).
    private func write(_ data: Data, name: String) throws {
        if try items.read(name) != nil {
            try items.update(data, name: name)
        } else {
            try items.add(data, name: name)
        }
    }

    /// So por acao do dono (esquecer a carteira, recomecar a conexao, conectar de novo): o item cifrado e o da versao anterior.
    public func remove(deviceStaticPublicKey: [UInt8]) async throws {
        let seal = try current()
        try items.delete(Self.prefix + seal.name(deviceStaticPublicKey))
        try items.delete(Self.legacyName(deviceStaticPublicKey))
    }

    /// A chave do selo mudou (no app, a troca da RK muda a chave do indice): cada item que o selo de antes abre e gravado com
    /// o selo de agora, lido de volta e conferido, e so entao o de antes sai. O que ja esta no selo de agora fica. A falha
    /// em qualquer ponto sobe com o item de antes no lugar; chamar de novo termina. Devolve quantos passaram. Sincrona: quem
    /// troca a chave chama sob a propria trava.
    @discardableResult
    public func reseal(from old: ColdCredentialSeal) throws -> Int {
        let seal = try current()
        var moved = 0
        for name in try items.names(prefix: Self.prefix) {
            guard let data = try items.read(name), let plain = try? old.content.open(data), let record = Self.decode(plain),
                  Self.prefix + old.name(record.deviceStaticPublicKey) == name else { continue }
            let target = Self.prefix + seal.name(record.deviceStaticPublicKey)
            guard target != name else { continue }
            if try sealedRecord(target, seal: seal) == nil {
                try write(try seal.content.seal(try Self.encode(record)), name: target)
                guard let back = try sealedRecord(target, seal: seal), Self.same(back, record) else { throw ColdCredentialNotStored() }
            }
            try items.delete(name)
            moved += 1
        }
        return moved
    }

    /// O que a migracao fez.
    public struct Migration: Equatable, Sendable {
        /// Itens da versao anterior regravados cifrados (ou que ja tinham o cifrado) e apagados.
        public var moved = 0
        /// Itens da versao anterior que ficaram como estavam: a gravacao, a conferencia ou o apagar falhou, ou o conteudo nao
        /// e uma credencial. Ficam para o proximo destravar.
        public var left = 0
    }

    /// Ao destravar: cada item da versao anterior e gravado cifrado, lido de volta e conferido, e so entao o antigo sai. A
    /// falha em qualquer ponto deixa o antigo no lugar (e ele continua valendo em `pairingRecords`); chamar de novo termina.
    /// O aparelho que ja tem o item cifrado (um pareamento novo, ou a migracao que parou antes de apagar) fica com ele.
    @discardableResult
    public func migrateLegacy() async throws -> Migration {
        let seal = try current()
        var result = Migration()
        for legacy in try items.names(prefix: Self.legacyPrefix) {
            do {
                guard let data = try items.read(legacy), let record = Self.decode(data),
                      Self.legacyName(record.deviceStaticPublicKey) == legacy else {
                    result.left += 1
                    continue
                }
                let name = Self.prefix + seal.name(record.deviceStaticPublicKey)
                if try sealedRecord(name, seal: seal) == nil {
                    try write(try seal.content.seal(try Self.encode(record)), name: name)
                    guard let back = try sealedRecord(name, seal: seal), Self.same(back, record) else {
                        result.left += 1
                        continue
                    }
                }
                try items.delete(legacy)
                result.moved += 1
            } catch {
                result.left += 1
            }
        }
        return result
    }
}
