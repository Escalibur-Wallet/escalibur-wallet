#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import EscaliburCore
import Foundation

/// A troca da RK depois da limpeza da passphrase antiga (07/12/2026; docs/seguranca.md §2.14).
///
/// A purga regrava o registro da carteira sem a passphrase, e a varredura apaga o registro orfao. O chaveiro do iPhone e o
/// f2fs do Android podem guardar a versao de antes em pagina ou bloco livre: cifrada sob a RK de hoje. Quem um dia tirasse
/// essa sobra do aparelho e abrisse a RK (o PIN mais o chip) leria a passphrase. A troca da RK torna a sobra ilegivel: depois
/// dela, nenhum slot em vigor abre a RK de antes.
///
/// O diario (`rk.giro`) guarda a RK nova cifrada por uma chave derivada da de antes, e a conferencia da nova (`check`). Enquanto
/// ele existe, todo slot que ainda abre a RK de antes passa pela nova (`RootKeyVault.resolveRootLocked`), e nada fica sem
/// acesso em queda nenhuma: cada registro de carteira e os metadados abrem com uma das duas, e cada slot do PIN, do rosto e do
/// Super Security abre a de antes (que o diario leva a nova) ou a nova. O diario so sai com tudo conferido na nova.
struct RotationJournal: Equatable {
    static let version: UInt8 = 1
    static let length = 1 + 1 + 32 + 12 + 32 + 16 + 16
    static let info = Data("escalibur-wallet/v1/rk.giro".utf8)
    static let checkInfo = Data("escalibur-wallet/v1/rk.giro.confere".utf8)

    /// O que ja esta na RK nova, conferido.
    struct Steps: OptionSet, Equatable {
        let rawValue: UInt8
        /// Os registros das carteiras e os metadados.
        static let data = Steps(rawValue: 1)
        /// O `rk.pin` (e o `.novo`).
        static let pin = Steps(rawValue: 2)
        /// O `rk.bio`.
        static let biometry = Steps(rawValue: 4)
        /// O `rk.and` (Super Security).
        static let hardened = Steps(rawValue: 8)
        /// So no Android: a chave do Keystore que cifra os arquivos do cofre foi trocada.
        static let storage = Steps(rawValue: 16)
        /// Os registros das carteiras comecaram a passar: anotado antes do primeiro (revisao de 07/12/2026). Sem a anotacao, a
        /// volta sabe que nenhum registro saiu da RK de antes, e o diario pode sair mesmo com os metadados ilegiveis.
        static let records = Steps(rawValue: 32)
    }

    var steps: Steps
    let salt: [UInt8]
    let nonce: [UInt8]
    let sealed: [UInt8]
    let check: [UInt8]

    /// A conferencia de uma RK: 16 bytes do HKDF, que nao abrem nada.
    static func check(_ rk: SecureBytes) -> [UInt8] {
        let ikm = rk.withUnsafeBytes { SymmetricKey(data: $0) }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: [UInt8](), info: checkInfo, outputByteCount: 16)
            .withUnsafeBytes { Array($0) }
    }

    private static func key(_ old: SecureBytes, salt: [UInt8]) -> SymmetricKey {
        let ikm = old.withUnsafeBytes { SymmetricKey(data: $0) }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: info, outputByteCount: 32)
    }

    private static func aad(salt: [UInt8], check: [UInt8]) -> Data { Data([version] + salt + check) }

    static func create(old: SecureBytes, new: SecureBytes) throws -> RotationJournal {
        let salt = try SecureBytes.random(count: 32).withUnsafeBytes { Array($0) }
        let check = check(new)
        let box = try new.withUnsafeData {
            try ChaChaPoly.seal($0, using: key(old, salt: salt), nonce: ChaChaPoly.Nonce(), authenticating: aad(salt: salt, check: check))
        }
        return RotationJournal(steps: [], salt: salt, nonce: Array(box.nonce), sealed: Array(box.ciphertext + box.tag), check: check)
    }

    private init(steps: Steps, salt: [UInt8], nonce: [UInt8], sealed: [UInt8], check: [UInt8]) {
        self.steps = steps
        self.salt = salt
        self.nonce = nonce
        self.sealed = sealed
        self.check = check
    }

    init?(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count == Self.length, bytes[0] == Self.version else { return nil }
        steps = Steps(rawValue: bytes[1])
        salt = Array(bytes[2..<34])
        nonce = Array(bytes[34..<46])
        sealed = Array(bytes[46..<94])
        check = Array(bytes[94..<110])
    }

    var encoded: Data { Data([Self.version, steps.rawValue] + salt + nonce + sealed + check) }

    /// `rk` e a RK nova?
    func isNew(_ rk: SecureBytes) -> Bool { Hash.constantTimeEqual(Self.check(rk), check) }

    /// A RK nova, aberta com a de antes; nil se `old` nao e a de antes.
    func open(with old: SecureBytes) -> SecureBytes? {
        guard let nonce = try? ChaChaPoly.Nonce(data: nonce),
              let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: Data(sealed.prefix(32)), tag: Data(sealed.suffix(16))),
              var plain = try? ChaChaPoly.open(box, using: Self.key(old, salt: salt), authenticating: Self.aad(salt: salt, check: check))
        else { return nil }
        let rk = SecureBytes.consuming(&plain)
        guard isNew(rk) else {
            rk.wipe()
            return nil
        }
        return rk
    }
}

/// O que a troca da RK regrava fora dos slots: os registros das carteiras (`WalletVault`) e o arquivo dos metadados, que
/// cada app guarda do seu jeito. Montado por quem cria o cofre (`KeyServices` no iOS, `Chaves` no Android), e chamado pelo
/// cofre sob a trava dele, so ao abrir o app (nenhuma chave de indice em memoria ainda). Nunca chama o cofre.
public struct RootKeyRotationData: Sendable {
    let wallets: WalletVault
    let readIndex: @Sendable () throws -> Data?
    let writeIndex: @Sendable (Data) throws -> Void
    let walletIDs: @Sendable (Data) -> [UUID]?

    /// O que mais e cifrado com a chave do indice, fora do arquivo dos metadados (no iPhone, as credenciais de pareamento da
    /// Escalibur Cold, `ColdServices.resealCredentials`): chamado com a chave do indice de antes e a nova, depois de os
    /// registros e os metadados passarem e antes de o passo `data` ser anotado. Montado por quem cria o cofre; nil onde nao ha
    /// nada disso (o Android). Tem de ser idempotente e deixar cada item abrindo com uma das duas chaves em qualquer ponto.
    /// A falha dele nunca segura a troca nem o destravar: o que nao passou deixa de abrir quando a troca termina (na Cold, o
    /// dono pareia de novo). Roda sob a trava do cofre: nunca chama o cofre.
    public var onIndexKeyRotation: (@Sendable (_ old: SymmetricKey, _ new: SymmetricKey) throws -> Void)?

    /// O gancho, no melhor esforco. Sem gancho, nada.
    func rotateIndexKeyDependents(from old: SecureBytes, to new: SecureBytes) {
        guard let onIndexKeyRotation else { return }
        try? onIndexKeyRotation(IndexCipher.key(from: old), IndexCipher.key(from: new))
    }

    /// Os metadados que nem a RK de antes nem a nova abrem (ou que nao decodificam): nada foi regravado nesta chamada.
    struct IndexUnreadable: Error {}

    /// - `readIndex`: o arquivo cifrado dos metadados, nil sem arquivo.
    /// - `writeIndex`: grava o arquivo, duravel (o `writeRotated` / `gravarGirado` de cada app, sob a trava dos metadados).
    /// - `walletIDs`: as carteiras da lista, a partir dos metadados abertos; nil se nao decodificou.
    public init(wallets: WalletVault, readIndex: @escaping @Sendable () throws -> Data?,
                writeIndex: @escaping @Sendable (Data) throws -> Void, walletIDs: @escaping @Sendable (Data) -> [UUID]?) {
        self.wallets = wallets
        self.readIndex = readIndex
        self.writeIndex = writeIndex
        self.walletIDs = walletIDs
    }

    /// As carteiras da lista, pelos metadados abertos com `rk`; nil sem arquivo. Os metadados que nao abrem ou nao decodificam:
    /// erro.
    private func listedIDs(rk: SecureBytes) throws -> [UUID]? {
        guard let sealed = try readIndex() else { return nil }
        let plain = try IndexCipher.open(sealed, key: IndexCipher.key(from: rk))
        guard let ids = walletIDs(plain) else { throw WalletVault.Failure.corrupted }
        return ids
    }

    /// As contas dos registros das carteiras da lista, pelos metadados abertos com `rk` (a troca da chave dos arquivos do
    /// Android regrava cada item pela conta). Os metadados que nao abrem: erro.
    func walletAccounts(rk: SecureBytes) throws -> [String] {
        (try listedIDs(rk: rk) ?? []).map(WalletVault.account)
    }

    /// Os metadados nao existem, ou abrem com `rk` e a lista decodifica: a troca pode comecar com ela (revisao de 07/12/2026).
    /// Os que nao abrem ficam como estao, e a troca nao comeca (a marca fica).
    func indexOpens(rk: SecureBytes) -> Bool {
        do {
            _ = try listedIDs(rk: rk)
            return true
        } catch {
            return false
        }
    }

    /// O arquivo dos metadados existe e abre com `rk`, com a lista decodificada. So le.
    func indexSealed(with rk: SecureBytes) -> Bool {
        do { return try listedIDs(rk: rk) != nil } catch { return false }
    }

    /// Tudo ja esta em `rk`: os metadados (ou nenhum arquivo), o registro de cada carteira deles (ou nenhum) e todo registro
    /// guardado fora da lista (no iPhone, pelo chaveiro). So le.
    /// Para o passo `data` que nao foi anotado depois de os dados passarem (`RootKeyVault.resolveRootLocked`).
    ///
    /// Os guardados fora da lista entram (revisao de 08/12/2026), os mesmos que o `reencrypt` passa: um registro orfao que
    /// voltou a RK de antes numa volta interrompida ficava de fora desta conferencia, o `data` era anotado, a troca terminava e
    /// ele ficava sem chave, para a varredura apagar depois. A listagem que falha vale "nao": nada e anotado no escuro. Um
    /// registro de um cofre anterior (que nenhuma das duas abre) tambem segura esta anotacao, do lado fechado: o caminho de
    /// sempre (o slot que ainda abre a RK de antes passa os dados e anota) nao depende dela.
    ///
    /// `old` (terceira revisao de 08/12/2026): a RK de antes, quando quem chama tem as duas. Um registro FORA da lista que o
    /// AEAD recusa com as duas (do tamanho e da versao certos: e de um cofre anterior, e nada o abre) nao conta. O da lista
    /// conta sempre, e o que nao se le ou tem formato estranho tambem.
    func listedOpen(with rk: SecureBytes, deadWith old: SecureBytes? = nil) -> Bool {
        let listed: Set<UUID>
        do { listed = Set(try listedIDs(rk: rk) ?? []) } catch { return false }
        guard let stored = try? wallets.storedWalletIDs() else { return false }
        return listed.union(stored).allSatisfy { id in
            switch wallets.probe(id) {
            case .absent: return true
            case .unknown: return false
            case .present:
                if wallets.opens(walletID: id, rk: rk) { return true }
                guard let old, !listed.contains(id) else { return false }
                return wallets.refusedByKey(walletID: id, rk: rk) && wallets.refusedByKey(walletID: id, rk: old)
            }
        }
    }

    /// Tudo que abre com `old` passa para `new`; o que ja esta em `new` fica. Primeiro os registros (a lista vem dos metadados,
    /// abertos com qualquer uma das duas, e no iPhone tambem do chaveiro), depois os metadados. Qualquer falha sobe: quem chama
    /// roda o mesmo no sentido contrario. Os metadados que nenhuma das duas abre param tudo antes de qualquer registro
    /// (`IndexUnreadable`: nao da para saber as carteiras). `beforeRecords` roda uma vez, antes do primeiro registro: o diario
    /// anota que eles comecaram a passar; falhou, nada passa.
    func reencrypt(from old: SecureBytes, to new: SecureBytes, beforeRecords: () throws -> Void) throws {
        let newKey = IndexCipher.key(from: new)
        let oldKey = IndexCipher.key(from: old)
        let sealed = try readIndex()
        var plain: Data?
        var onOld = false
        if let sealed {
            if let opened = try? IndexCipher.open(sealed, key: newKey) {
                plain = opened
            } else if let opened = try? IndexCipher.open(sealed, key: oldKey) {
                plain = opened
                onOld = true
            } else {
                throw IndexUnreadable()
            }
        }
        var ids = Set<UUID>()
        if let plain {
            guard let listed = walletIDs(plain) else { throw IndexUnreadable() }
            ids.formUnion(listed)
        }
        // So o chaveiro do iPhone lista; a listagem que falha para tudo (um registro fora da lista que ficasse na RK de antes
        // seria apagado depois pela varredura como de um cofre anterior).
        ids.formUnion(try wallets.storedWalletIDs())
        if !ids.isEmpty { try beforeRecords() }
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
            try wallets.reencrypt(walletID: id, from: old, to: new)
        }
        guard onOld, let plain else { return }
        let resealed = try IndexCipher.seal(plain, key: newKey)
        guard try IndexCipher.open(resealed, key: newKey) == plain else { throw WalletVault.Failure.corrupted }
        try writeIndex(resealed)
        guard let back = try readIndex(), back == resealed else { throw WalletVault.Failure.corrupted }
    }
}
