import Foundation

/// Como cifrar os arquivos da fria no aparelho (o registro de toques, a lista "Para assinar"). O app passa as duas funcoes
/// com a chave do indice dos metadados (`IndexCipher`), que so existe com o app destravado; este modulo nunca ve chave
/// nenhuma. Travado, nao ha selo: nada e lido nem gravado.
public struct ColdFileSeal: Sendable {
    public let seal: @Sendable (Data) throws -> Data
    public let open: @Sendable (Data) throws -> Data

    public init(seal: @escaping @Sendable (Data) throws -> Data, open: @escaping @Sendable (Data) throws -> Data) {
        self.seal = seal
        self.open = open
    }
}

/// Um arquivo da fria cifrado, so deste aparelho: protecao completa no iOS e fora do backup.
public enum ColdSealedFile {
    /// O que estava no arquivo.
    public enum Contents: Equatable, Sendable {
        /// Nao existe: nada guardado.
        case none
        /// Cifrado e aberto pela chave.
        case sealed(Data)
        /// Em claro, gravado por uma versao anterior (antes da 1.0.1 (22)): quem le grava de novo cifrado, por cima.
        case legacy(Data)
        /// Nem abre com a chave nem e o JSON antigo (outra instalacao, disco corrompido): recomeca vazio.
        case unreadable
    }

    public static func read(_ file: URL, seal: ColdFileSeal) -> Contents {
        guard FileManager.default.fileExists(atPath: file.path), let data = try? Data(contentsOf: file) else { return .none }
        if let plain = try? seal.open(data) { return .sealed(plain) }
        // O arquivo antigo e uma lista JSON em claro. So ela conta como antiga: qualquer outra coisa e ilegivel.
        if (try? JSONSerialization.jsonObject(with: data)) is [Any] { return .legacy(data) }
        return .unreadable
    }

    public static func write(_ plain: Data, to file: URL, seal: ColdFileSeal) throws {
        let sealed = try seal.seal(plain)
        let folder = file.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        #if os(iOS)
        try sealed.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try sealed.write(to: file, options: [.atomic])
        #endif
        var url = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// Apaga o arquivo, sem esperar ninguem (o Apagar tudo).
    public static func erase(_ file: URL) {
        try? FileManager.default.removeItem(at: file)
    }
}
