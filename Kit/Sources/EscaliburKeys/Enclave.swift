#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import EscaliburCore
import Foundation
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
#if canImport(Security)
import Security
#endif

/// Chaves de hardware que embrulham a chave raiz (RK).
///
/// Chaves P-256 no Secure Enclave:
/// - `K_pin` (e `K_pin` da troca de PIN em andamento): `.privateKeyUsage` +
///   `.applicationPassword`, com a senha derivada do PIN. O SE so desembrulha com ela:
///   cada chute de PIN passa por este aparelho, um de cada vez (auditoria 3, A1;
///   conferido num iPhone 13 Pro Max em 10/10/2026: a senha errada e recusada pelo
///   proprio SE, 22 ms por tentativa).
/// - `K_dev`: so `.privateKeyUsage`. A chave do PIN das versoes anteriores; e trocada
///   pela `K_pin` no primeiro PIN certo e apagada.
/// - `K_bio`: `.privateKeyUsage` + `.biometryCurrentSet`. Embrulha a RK para o
///   caminho do Face ID. A decisao de liberar e do SEP, nao de um booleano no app, e
///   cadastrar um rosto novo destroi a chave em vez de abri-la.
/// - Modo reforcado: `kand.bio` (`.biometryCurrentSet`), `kand.qualquer`
///   (`.biometryAny`, a unica chave com essa flag, que nunca embrulha a RK, so o miolo
///   que ainda pede o PIN) e `kand.pin.a`/`kand.pin.b` (`.applicationPassword`). As
///   flags de cada uma saem de `SecureEnclaveWrapper.flags(for:)`.
///
/// Nenhum embrulho abre fora deste aparelho: a parte privada nunca sai do SE.
public protocol KeyWrapper: Sendable {
    func createKey(_ slot: WrapSlot) throws
    func hasKey(_ slot: WrapSlot) -> Bool
    func deleteKey(_ slot: WrapSlot)
    /// Embrulha com a chave de um slot sem senha (aparelho e rosto). Nos slots do PIN, use o
    /// de baixo: buscar a chave sem a senha fazia o iOS pedir a senha na tela.
    func wrap(_ secret: SecureBytes, slot: WrapSlot) throws -> Data
    /// Embrulha com a chave de um slot do PIN, buscada com a senha de aplicativo e sem
    /// interface nenhuma (visto no iPhone, 18/10/2026: ao ligar e desligar o Super Security,
    /// o iOS abria "Digite a senha para Escalibur").
    func wrap(_ secret: SecureBytes, slot: WrapSlot, password: Data) throws -> Data
    /// Abre um embrulho. No slot biometrico, o sistema mostra o Face ID com
    /// `reason`; a chamada bloqueia a thread ate a decisao, entao nunca no MainActor.
    func unwrap(_ blob: Data, slot: WrapSlot, reason: String?) throws -> SecureBytes
    /// Cria a chave do slot do PIN com senha de aplicativo. Substitui a que houver no
    /// mesmo slot: o slot do PIN so e gravado quando nao existe.
    func createKey(_ slot: WrapSlot, password: Data) throws
    /// Desembrulha com a senha de aplicativo. Senha errada: `EnclaveError.wrongPassword`.
    func unwrap(_ blob: Data, slot: WrapSlot, password: Data) throws -> SecureBytes
    /// Existe, nao existe, ou o SE e o chaveiro nao conseguiram dizer. "Nao sei" nunca vira
    /// "nao existe": e o que separa "o Face ID mudou" de "o iPhone esta bloqueado".
    func probeKey(_ slot: WrapSlot) -> ItemState
    /// Abre `blob` pelo rosto, com um Face ID so, e na mesma sessao, sem interface nenhuma,
    /// tenta abrir `watch` com a chave `watchSlot` (a vigia do modo reforcado). A recusa do
    /// rosto lanca como `unwrap(_:slot:reason:)`; a vigia nunca lanca: diz o que viu.
    func unwrap(_ blob: Data, slot: WrapSlot, reason: String, watching watch: Data, with watchSlot: WrapSlot) throws -> (SecureBytes, WatchResult)

    // A chave de um slot do PIN achada pelo rotulo (revisoes do cofre de 30/11/2026). O rotulo e o `kSecAttrApplicationLabel`
    // que o iOS da a cada chave (o hash da chave publica): unico, mesmo com outras chaves na mesma etiqueta. Nil: o slot
    // gravado sem rotulo, achado so pela etiqueta, como antes. Quem nao tem rotulo (Android, simulador, os testes em
    // software) usa as versoes de baixo, que nunca devolvem rotulo: nada muda para eles.

    /// Cria a chave de um slot do PIN e nunca recusa por uma chave que sobrou na etiqueta (uma que o iOS nao deixou apagar).
    /// Devolve o rotulo da nova quando a etiqueta ainda tem outra: dai em diante o cofre so a acha por ele. Nil: a nova e a
    /// unica da etiqueta, e o registro de antes basta.
    func createPINKey(_ slot: WrapSlot, password: Data) throws -> Data?
    /// Embrulha com a chave de rotulo `label` do slot do PIN (nil: a unica da etiqueta).
    func wrap(_ secret: SecureBytes, slot: WrapSlot, label: Data?, password: Data) throws -> Data
    /// Desembrulha com a chave de rotulo `label` (nil: pela etiqueta). Devolve tambem o rotulo da chave que abriu e quantas a
    /// etiqueta tinha.
    func unwrapPIN(_ blob: Data, slot: WrapSlot, label: Data?, password: Data) throws -> PINUnwrap
    func probeKey(_ slot: WrapSlot, label: Data?) -> ItemState
    /// A coleta de lixo, que nunca bloqueia nada: as chaves da etiqueta que nao sao `label`. Neste build so confere, nao apaga
    /// (`SecureEnclaveWrapper.deletesByLabel`). Devolve se so a `label` esta na etiqueta.
    @discardableResult
    func discardKeys(_ slot: WrapSlot, keeping label: Data) -> Bool
}

/// O que um desembrulho do slot do PIN abriu, e com que chave.
public struct PINUnwrap: Sendable {
    public let secret: SecureBytes
    /// O rotulo da chave que abriu; nil quem nao tem rotulo.
    public let label: Data?
    /// Quantas chaves a etiqueta tinha (1 quando a busca foi pelo rotulo).
    public let candidates: Int
}

public extension KeyWrapper {
    func createPINKey(_ slot: WrapSlot, password: Data) throws -> Data? {
        try createKey(slot, password: password)
        return nil
    }

    func wrap(_ secret: SecureBytes, slot: WrapSlot, label: Data?, password: Data) throws -> Data {
        guard label == nil else { throw EnclaveError.keyMissing }
        return try wrap(secret, slot: slot, password: password)
    }

    func unwrapPIN(_ blob: Data, slot: WrapSlot, label: Data?, password: Data) throws -> PINUnwrap {
        guard label == nil else { throw EnclaveError.keyMissing }
        return PINUnwrap(secret: try unwrap(blob, slot: slot, password: password), label: nil, candidates: 1)
    }

    /// Sem rotulo, a sonda de sempre; com rotulo, quem nao sabe rotular nao sabe dizer.
    func probeKey(_ slot: WrapSlot, label: Data?) -> ItemState { label == nil ? probeKey(slot) : .unknown }

    @discardableResult
    func discardKeys(_ slot: WrapSlot, keeping label: Data) -> Bool { false }
}

/// O que a vigia viu na sessao do rosto que acabou de abrir a outra camada.
public enum WatchResult: Sendable {
    /// Abriu, sem pedir nada: o conteudo, que quem recebe zera.
    case opened(SecureBytes)
    /// A chave da vigia nao existe mais: o SE a destruiu quando o cadastro mudou.
    case gone
    /// Precisaria de interface, ou um erro que nao se classifica. Quem decide e o hash do
    /// cadastro, e na duvida conta como troca.
    case unknown
}

public enum WrapSlot: String, Sendable, CaseIterable {
    case device = "kdev"
    case biometry = "kbio"
    /// A chave do slot principal do PIN, com senha de aplicativo.
    case pin = "kpin"
    /// A do slot da troca de PIN em andamento.
    case pinPending = "kpin.novo"
    /// Modo reforcado: a camada de fora do rk.and que acompanha o cadastro de rostos,
    /// `.biometryCurrentSet`. A unica de fora em "Bloquear as carteiras"; a vigia em
    /// "Esperar 24 horas".
    case hardenedBiometry = "kand.bio"
    /// Modo reforcado: a camada de fora que sobrevive a um rosto novo, `.biometryAny`. Em
    /// "Continuar normal" e "Esperar 24 horas". Nunca embrulha a RK: so o miolo, que ainda
    /// pede o PIN pela `kand.pin`.
    case hardenedBiometryAny = "kand.qualquer"
    /// Modo reforcado: a camada de dentro, `.applicationPassword` derivada do PIN. Duas
    /// geracoes que se alternam na troca de PIN; o cabecalho do rk.and diz qual vale.
    case hardenedPINA = "kand.pin.a"
    case hardenedPINB = "kand.pin.b"

    public var usesBiometry: Bool { [.biometry, .hardenedBiometry, .hardenedBiometryAny].contains(self) }
    /// A chave morre quando o cadastro de rostos muda (`.biometryCurrentSet`).
    public var followsEnrollment: Bool { self == .biometry || self == .hardenedBiometry }
    public var usesPassword: Bool { [.pin, .pinPending, .hardenedPINA, .hardenedPINB].contains(self) }
}

public enum EnclaveError: Error, Equatable, Sendable {
    case unavailable
    case keyMissing
    /// A autenticacao nao liberou a chave desta vez. Se o cadastro de rostos mudou, e
    /// o RootKeyVault que decide, comparando o estado gravado.
    case cancelled
    case failed(String)
    /// O SE recusou a senha de aplicativo: o PIN nao e este.
    case wrongPassword
    /// O aparelho travou antes de o hardware avaliar a senha: nada foi conferido (no Android, o
    /// Keystore com o celular bloqueado; revisao de seguranca do Android de 26/10/2026).
    case locked
    /// O Secure Enclave nem chegou a avaliar a senha: a credencial nao entrou no contexto, ou nenhuma chave da etiqueta podia
    /// responder (mais chaves que o limite, nenhuma recusou). Como `locked`, nada foi conferido (rodada 2, revisao 1, M3).
    case notEvaluated
}

#if canImport(Security)
/// Por onde o `SecureEnclaveWrapper` chama o chaveiro e o SE. Em producao, as funcoes do sistema e nada mais; nos testes,
/// um duble que confere o contexto de cada chamada contra a regra de `SecureEnclaveWrapper.context(for:)`.
protocol EnclaveKeychain: Sendable {
    func copyMatching(_ query: [String: Any], _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
    func createRandomKey(_ attributes: [String: Any], _ error: UnsafeMutablePointer<Unmanaged<CFError>?>) -> SecKey?
}

struct SystemEnclaveKeychain: EnclaveKeychain {
    func copyMatching(_ query: [String: Any], _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        SecItemCopyMatching(query as CFDictionary, result)
    }

    func delete(_ query: [String: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }

    func createRandomKey(_ attributes: [String: Any], _ error: UnsafeMutablePointer<Unmanaged<CFError>?>) -> SecKey? {
        SecKeyCreateRandomKey(attributes as CFDictionary, error)
    }
}

/// O Secure Enclave de verdade.
public final class SecureEnclaveWrapper: KeyWrapper, @unchecked Sendable {
    private static let tagPrefix = "app.escalibur.wallet."
    /// O prefixo das etiquetas: o do cofre, sempre, fora do experimento do aparelho (so DEBUG, etiquetas proprias).
    private let tagPrefix: String
    private static let algorithm = SecKeyAlgorithm.eciesEncryptionCofactorVariableIVX963SHA256AESGCM
    private let keychain: any EnclaveKeychain

    public init() {
        keychain = SystemEnclaveKeychain()
        tagPrefix = Self.tagPrefix
    }

    /// So para os testes: o duble do chaveiro no lugar do sistema.
    init(keychain: any EnclaveKeychain) {
        self.keychain = keychain
        tagPrefix = Self.tagPrefix
    }

    #if DEBUG
    /// So o experimento do aparelho: as mesmas funcoes do cofre, sobre o sistema de verdade, em etiquetas que comecam com o
    /// prefixo do experimento e nunca com a de uma chave do cofre (`app.escalibur.wallet.<slot>`).
    init(experimentPrefix: String) {
        precondition(experimentPrefix.hasPrefix(EnclaveSpike.prefix + "."), "so etiquetas do experimento")
        keychain = SystemEnclaveKeychain()
        tagPrefix = experimentPrefix
    }
    #endif

    public static var isAvailable: Bool { SecureEnclave.isAvailable }

    func tag(_ slot: WrapSlot) -> Data { Data((tagPrefix + slot.rawValue).utf8) }

    public func createKey(_ slot: WrapSlot) throws {
        // A chave do aparelho nunca e substituida em silencio: ela e o que abre a RK
        // de todas as carteiras. So a da biometria e recriada ao religar. O chaveiro que nao
        // sabe dizer se ela existe tambem recusa: "nao sei" nunca vira "nao existe" (caca de
        // bugs de 25/10/2026).
        if slot == .device, probeKey(.device) != .absent { throw EnclaveError.failed("chave do aparelho ja existe") }
        guard slot == .device || slot.usesBiometry else { throw EnclaveError.failed("o slot do PIN pede senha") }
        deleteKey(slot)
        // A chave do rosto de antes que nao saiu: outra com a mesma etiqueta deixaria a busca escolher entre as duas (revisao
        // 3, BAIXO-2). Recusa com erro: ligar o Face ID falha, e o dono tenta de novo.
        guard probeKey(slot) == .absent else { throw EnclaveError.failed("a chave anterior do slot nao saiu") }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, KeychainStore.accessibility, Self.flags(for: slot), &error) else {
            throw EnclaveError.failed("controle de acesso")
        }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag(slot),
                kSecAttrAccessControl as String: access,
            ],
        ]
        guard keychain.createRandomKey(attributes, &error) != nil else {
            throw EnclaveError.unavailable
        }
    }

    public func hasKey(_ slot: WrapSlot) -> Bool {
        let context = Self.context(for: slot)
        defer { context.invalidate() }
        return (try? privateKey(slot, context: context)) != nil
    }

    public func probeKey(_ slot: WrapSlot) -> ItemState { probeKey(slot, label: nil) }

    /// So atributos, sem interface: nao usa a chave. Com `label`, so a chave daquele rotulo.
    public func probeKey(_ slot: WrapSlot, label: Data?) -> ItemState {
        let context = Self.context(for: slot)
        defer { context.invalidate() }
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag(slot),
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnAttributes as String: true,
            kSecUseAuthenticationContext as String: context,
        ]
        if let label { query[kSecAttrApplicationLabel as String] = label }
        switch keychain.copyMatching(query, nil) {
        case errSecSuccess, errSecInteractionNotAllowed, errSecAuthFailed: return .present
        case errSecItemNotFound: return .absent
        default: return .unknown
        }
    }

    /// Nunca com interface. Antes ia sem contexto nenhum, e apagar uma chave do PIN que existe (`kpin`, `kpin.novo`,
    /// `kand.pin.a/b`) fazia o iOS abrir "Enter Password for Escalibur": ao apagar a ultima carteira, logo depois do Face ID,
    /// e de novo ao criar o PIN seguinte, com a chave antiga ainda la (iPhone do dono, 29/11/2026). O mesmo caminho explica
    /// o alerta de ligar e desligar o Super Security (18/10/2026) e o que a troca de PIN abriria. Agora a chave do PIN vai
    /// com `deletionCredential` e o contexto mudo; as outras, com o contexto mudo. Se o iOS ainda recusar, a chave fica, sem
    /// alerta, e nao atrapalha nada: a criacao seguinte do slot pelo cofre (`createPINKey`) faz outra ao lado e a acha pelo
    /// rotulo. Apaga todas as chaves da etiqueta: so e chamado quando nenhum registro do cofre aponta para elas.
    public func deleteKey(_ slot: WrapSlot) {
        _ = deleteKeyStatus(slot)
    }

    /// O mesmo, com a resposta do chaveiro, para os testes e o experimento no aparelho. Com `label`, so aquela chave; com
    /// `password`, a senha real no lugar da credencial so de apagar.
    @discardableResult
    func deleteKeyStatus(_ slot: WrapSlot, label: Data? = nil, password: Data? = nil) -> OSStatus {
        let withCredential = Self.requiresApplicationPassword(slot) ? (try? Self.context(for: slot, password: password ?? Self.deletionCredential)) : nil
        let context = withCredential ?? Self.context(for: slot)
        defer { Self.release(context) }
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag(slot),
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecUseAuthenticationContext as String: context,
        ]
        if let label { query[kSecAttrApplicationLabel as String] = label }
        return keychain.delete(query)
    }

    /// Os rotulos das chaves da etiqueta, so com atributos e sem interface: nunca usa chave nenhuma. Nil: o chaveiro nao
    /// conseguiu listar ("falhou" nunca vira "vazio").
    func labels(_ slot: WrapSlot) -> [Data]? {
        let context = Self.context(for: slot)
        defer { context.invalidate() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag(slot),
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecUseAuthenticationContext as String: context,
        ]
        var result: CFTypeRef?
        switch keychain.copyMatching(query, &result) {
        case errSecItemNotFound: return []
        case errSecSuccess:
            guard let items = result as? [[String: Any]] else { return nil }
            let found = items.compactMap { $0[kSecAttrApplicationLabel as String] as? Data }
            return found.count == items.count ? found : nil
        default: return nil
        }
    }

    /// Apagar uma chave so pelo rotulo (`kSecAttrApplicationLabel` na consulta do `SecItemDelete`) nunca foi medido num
    /// iPhone. Se o iOS ignorasse o filtro numa exclusao, a coleta levaria junto a chave em uso, e o PIN nao abriria mais
    /// (revisoes da rodada 2, 30/11/2026). Por isso, desligado: a coleta so confere, e as sobras ficam, inertes (o embrulho
    /// delas saiu com o slot, e a senha delas vem de outro PIN). Liga so depois de o caso j do experimento mostrar, num
    /// iPhone de verdade, que a exclusao pelo rotulo deixa exatamente a chave mantida, e que ela ainda abre.
    static let deletesByLabel = false

    /// A coleta: as chaves da etiqueta que nao sao `label` nao abrem nada (nenhum registro aponta para elas). Com
    /// `deletesByLabel` desligado, nada sai: so diz se a etiqueta ja tem so a `label`. A senha real nunca entra aqui: nenhuma
    /// sobra tem a senha do slot de hoje (cada slot sorteia o seu sal), entao ela so autorizaria apagar a chave viva.
    @discardableResult
    public func discardKeys(_ slot: WrapSlot, keeping label: Data) -> Bool {
        guard slot.usesPassword, let all = labels(slot), all.contains(label) else { return false }
        if Self.deletesByLabel {
            for other in all where other != label { deleteKeyStatus(slot, label: other) }
            return labels(slot) == [label]
        }
        return all == [label]
    }

    /// O rotulo que o iOS deu a esta chave (o hash da chave publica).
    static func label(of key: SecKey) -> Data? {
        guard let attributes = SecKeyCopyAttributes(key) as? [String: Any],
              let label = attributes[kSecAttrApplicationLabel as String] as? Data, !label.isEmpty else { return nil }
        return label
    }

    private func privateKey(_ slot: WrapSlot, context: LAContext?) throws -> SecKey {
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag(slot),
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true,
        ]
        if let context { query[kSecUseAuthenticationContext as String] = context }
        var item: CFTypeRef?
        let status = keychain.copyMatching(query, &item)
        guard status == errSecSuccess, let item else { throw EnclaveError.keyMissing }
        return item as! SecKey  // swiftlint:disable:this force_cast
    }

    public func wrap(_ secret: SecureBytes, slot: WrapSlot) throws -> Data {
        // A kand.qualquer so embrulha o miolo, o ECIES da kand.pin, bem maior que a RK: um
        // segredo do tamanho dela nunca passa por aqui.
        if slot == .hardenedBiometryAny, secret.count <= 32 { throw EnclaveError.failed("kand.qualquer so embrulha o miolo") }
        // Nos slots do PIN, so com a senha (o de baixo). Aqui, nenhuma interface do sistema.
        guard !slot.usesPassword else { throw EnclaveError.failed("o slot do PIN embrulha com a senha") }
        let context = Self.context(for: slot)
        defer { context.invalidate() }
        return try encrypt(secret, with: privateKey(slot, context: context))
    }

    public func wrap(_ secret: SecureBytes, slot: WrapSlot, password: Data) throws -> Data {
        try wrap(secret, slot: slot, label: nil, password: password)
    }

    /// Sem rotulo, so com uma chave na etiqueta: com mais de uma nao se sabe qual e a do cofre, e embrulhar para a errada
    /// faria um registro que o PIN certo nao abre.
    public func wrap(_ secret: SecureBytes, slot: WrapSlot, label: Data?, password: Data) throws -> Data {
        guard slot.usesPassword else { throw EnclaveError.failed("senha so nos slots do PIN") }
        guard password != Self.deletionCredential else { throw EnclaveError.failed("credencial") }
        let context = try Self.context(for: slot, password: password)
        defer { Self.release(context) }
        let keys = try pinKeys(slot, label: label, context: context)
        guard keys.count == 1 else { throw EnclaveError.failed("mais de uma chave na etiqueta") }
        return try encrypt(secret, with: keys[0].key)
    }

    /// As chaves do slot do PIN, pelo contexto com a credencial. Nenhuma: `keyMissing`, como a busca de antes.
    /// - Com `label`: a busca de uma so, a de sempre (so a referencia), com o rotulo como filtro.
    /// - Sem `label`: todas as da etiqueta, com a referencia e o rotulo de cada uma. Se o chaveiro recusar essa forma de
    ///   busca (nao foi medida no aparelho): os rotulos so pelos atributos (a forma da sonda) e cada chave pela busca de uma so
    ///   com o rotulo (a forma que o caso i mede). A busca de uma so sem rotulo fica por ultimo: com duas chaves na etiqueta,
    ///   ela pode trazer a sobra, que recusa a senha (rodada 2, revisao 1, M4).
    func pinKeys(_ slot: WrapSlot, label: Data?, context: LAContext) throws -> [(key: SecKey, label: Data?)] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag(slot),
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true,
            kSecUseAuthenticationContext as String: context,
        ]
        if let label {
            query[kSecAttrApplicationLabel as String] = label
            return [(try singleKey(query), label)]
        }
        var all = query
        all[kSecMatchLimit as String] = kSecMatchLimitAll
        all[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = keychain.copyMatching(all, &result)
        if status == errSecItemNotFound { throw EnclaveError.keyMissing }
        let keys: [(key: SecKey, label: Data?)] = ((result as? [[String: Any]]) ?? []).compactMap { item in
            guard let ref = item[kSecValueRef as String], CFGetTypeID(ref as CFTypeRef) == SecKeyGetTypeID() else { return nil }
            return (ref as! SecKey, item[kSecAttrApplicationLabel as String] as? Data)  // swiftlint:disable:this force_cast
        }
        guard status == errSecSuccess, !keys.isEmpty else {
            if let found = labels(slot), !found.isEmpty {
                let byLabel: [(key: SecKey, label: Data?)] = found.prefix(Self.maxCandidates + 1).compactMap { each in
                    var one = query
                    one[kSecAttrApplicationLabel as String] = each
                    return (try? singleKey(one)).map { ($0, each) }
                }
                if !byLabel.isEmpty { return byLabel }
            }
            return [(try singleKey(query), nil)]
        }
        return keys
    }

    /// Achou: a chave. Nao existe (`errSecItemNotFound`): `keyMissing`, que o cofre trata como "nada foi conferido" e devolve a
    /// tentativa. Qualquer outra resposta: `failed`, que conta. Antes, toda resposta virava `keyMissing`: um iOS que conferisse
    /// a senha ja na busca e respondesse com erro faria o PIN errado sair de graca (lote 3, revisao 1).
    private func singleKey(_ query: [String: Any]) throws -> SecKey {
        var item: CFTypeRef?
        let status = keychain.copyMatching(query, &item)
        if status == errSecItemNotFound { throw EnclaveError.keyMissing }
        guard status == errSecSuccess, let item, CFGetTypeID(item) == SecKeyGetTypeID() else { throw EnclaveError.failed("busca") }
        return item as! SecKey  // swiftlint:disable:this force_cast
    }

    private func encrypt(_ secret: SecureBytes, with key: SecKey) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(key) else { throw EnclaveError.keyMissing }
        var error: Unmanaged<CFError>?
        let blob = secret.withUnsafeData { plain in
            SecKeyCreateEncryptedData(publicKey, Self.algorithm, plain as CFData, &error)
        }
        guard let blob else { throw EnclaveError.failed("embrulho") }
        return blob as Data
    }

    public func unwrap(_ blob: Data, slot: WrapSlot, reason: String?) throws -> SecureBytes {
        let context = Self.context(for: slot, reason: reason)
        defer { context.invalidate() }
        return try decrypt(blob, slot: slot, context: context)
    }

    /// Um Face ID, e a vigia no mesmo contexto ja avaliado, agora sem interface: nenhum
    /// segundo rosto. Se o contexto nao servir para a outra chave, ou ela recusar sem dizer
    /// por que, a vigia volta "nao se sabe" e quem decide e o hash do cadastro. So a chave
    /// que o chaveiro diz que nao existe e troca certa (conferir no aparelho, §2.6).
    public func unwrap(_ blob: Data, slot: WrapSlot, reason: String, watching watch: Data, with watchSlot: WrapSlot) throws -> (SecureBytes, WatchResult) {
        let context = Self.context(for: slot, reason: reason)
        defer { context.invalidate() }
        let opened = try decrypt(blob, slot: slot, context: context)
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag(watchSlot),
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true,
            kSecUseAuthenticationContext as String: context,
        ]
        var item: CFTypeRef?
        let status = keychain.copyMatching(query, &item)
        if status == errSecItemNotFound { return (opened, .gone) }
        guard status == errSecSuccess, let item else { return (opened, .unknown) }
        let key = item as! SecKey  // swiftlint:disable:this force_cast
        var error: Unmanaged<CFError>?
        guard let plain = SecKeyCreateDecryptedData(key, Self.algorithm, watch as CFData, &error) else {
            _ = error?.takeRetainedValue()
            return (opened, .unknown)
        }
        return (opened, .opened(SecureBytes.consuming(plain)))
    }

    /// O unico lugar que monta o contexto de uma chamada a uma chave do SE, pela chave e nao por quem chama:
    /// - com `password`, a credencial da senha de aplicativo, conferida (o `setCredential` que recusa lanca), e nenhuma
    ///   interface;
    /// - sem `password`, numa chave com `.applicationPassword` nas flags: nenhuma interface, com ou sem `reason`. O que
    ///   precisaria da senha falha com erro, que o cofre trata como sempre (o PIN pedido na folha do app); o iOS nunca
    ///   abre "Enter Password for Escalibur" (iPhone do dono, 18/10 e 29/11/2026);
    /// - numa chave do rosto com `reason`: o Face ID, sem reuso de autenticacao (cada assinatura pede presenca nova) e sem
    ///   botao de alternativa do sistema (a alternativa e o PIN do app);
    /// - sem `reason`: nenhuma interface.
    static func context(for slot: WrapSlot, reason: String? = nil) -> LAContext {
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        context.localizedFallbackTitle = ""
        if let reason, !requiresApplicationPassword(slot) { context.localizedReason = reason } else { context.interactionNotAllowed = true }
        return context
    }

    static func context(for slot: WrapSlot, password: Data) throws -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        guard context.setCredential(password, type: .applicationPassword) else {
            context.invalidate()
            throw EnclaveError.failed("credencial")
        }
        return context
    }

    #if DEBUG
    /// O LocalAuthentication aceita esta credencial num contexto mudo? Para o diagnostico do experimento: o mesmo
    /// `context(for:password:)` que o cofre usa, solto em seguida.
    static func credentialAccepted(_ password: Data) -> Bool {
        guard let context = try? context(for: .pin, password: password) else { return false }
        release(context)
        return true
    }
    #endif

    /// A chave deste slot pede a senha de aplicativo: sai das flags, a mesma fonte da criacao.
    static func requiresApplicationPassword(_ slot: WrapSlot) -> Bool { flags(for: slot).contains(.applicationPassword) }

    /// A credencial so para apagar uma chave do PIN. Nao e segredo nem a senha de chave nenhuma: o SE confere a senha de
    /// aplicativo quando a chave e usada (a senha errada chega ao desembrulho e e recusada la, visto no iPhone em
    /// 10/10/2026), e o chaveiro so quer uma credencial presente para entregar a chave sem interface. Apagar destroi,
    /// nunca abre nada.
    static let deletionCredential = Data("escalibur-wallet/v1/apagar-chave-do-pin".utf8)

    private func decrypt(_ blob: Data, slot: WrapSlot, context: LAContext) throws -> SecureBytes {
        let key: SecKey
        do {
            key = try privateKey(slot, context: context)
        } catch {
            throw EnclaveError.keyMissing
        }
        var error: Unmanaged<CFError>?
        guard let plain = SecKeyCreateDecryptedData(key, Self.algorithm, blob as CFData, &error) else {
            let nsError = (error?.takeRetainedValue() as Error?).map { $0 as NSError }
            // Qualquer recusa da autenticacao (cancelar, ligacao chegando, bloqueio por
            // tentativas, rosto nao reconhecido) e "nao desta vez", nao "a biometria
            // mudou". Quem decide se o cadastro mudou e o RootKeyVault, pelo estado.
            if nsError?.domain == LAErrorDomain || nsError?.code == Int(errSecUserCanceled) || nsError?.code == Int(errSecAuthFailed) {
                throw EnclaveError.cancelled
            }
            throw EnclaveError.failed("desembrulho")
        }
        return SecureBytes.consuming(plain)
    }
}

extension SecureEnclaveWrapper {
    /// As flags do controle de acesso de cada chave. A unica com `.biometryAny` e a
    /// `kand.qualquer`, a camada de fora do modo reforcado que sobrevive a um rosto novo:
    /// sozinha ela nao abre nada (por baixo, a `kand.pin` pede o PIN), e o `verificar.sh`
    /// confere que a excecao nao sai desta linha.
    static func flags(for slot: WrapSlot) -> SecAccessControlCreateFlags {
        switch slot {
        case .device: return [.privateKeyUsage]
        case .biometry, .hardenedBiometry: return [.privateKeyUsage, .biometryCurrentSet]
        case .hardenedBiometryAny: return [.privateKeyUsage, .biometryAny]
        case .pin, .pinPending, .hardenedPINA, .hardenedPINB: return [.privateKeyUsage, .applicationPassword]
        }
    }

    /// O contexto com a senha de aplicativo vale para uma chamada so: na volta, a
    /// credencial e solta e o contexto invalidado, para a senha derivada do PIN nao ficar
    /// retida num objeto vivo (auditoria 4, C7-21). O mesmo que `KeychainStore` faz.
    private static func release(_ context: LAContext) {
        context.setCredential(nil, type: .applicationPassword)
        context.invalidate()
    }

    /// So pela etiqueta, para quem nao grava rotulo: recusa se a chave de antes nao saiu (duas na etiqueta, e a busca podia
    /// trazer a antiga, que recusa a senha nova). O cofre nao usa esta: usa `createPINKey`, que nunca recusa por sobra.
    public func createKey(_ slot: WrapSlot, password: Data) throws {
        guard slot.usesPassword else { throw EnclaveError.failed("senha so nos slots do PIN") }
        guard password != Self.deletionCredential else { throw EnclaveError.failed("credencial") }
        deleteKey(slot)
        guard probeKey(slot) == .absent else { throw EnclaveError.failed("a chave anterior do slot nao saiu") }
        _ = try createPasswordKey(slot, password: password)
    }

    /// A saida para a chave que o iOS nao deixa apagar (revisoes do cofre de 30/11/2026, A1, ALTO-2 e B1). Antes, uma sobra
    /// na etiqueta fazia a criacao recusar para sempre: depois de apagar tudo, de reinstalar ou de N PINs errados, nunca mais
    /// um PIN naquele iPhone. Agora:
    /// 1. As chaves da etiqueta sao apagadas no melhor esforco, e o resultado nao decide nada. Quando o cofre cria a chave de
    ///    um slot, nenhum registro aponta para as que estao la (o slot foi apagado, ou e a geracao do reforcado que nao vale).
    /// 2. A chave nova nasce do mesmo jeito, saia ou nao saia a antiga.
    /// 3. Ficou sozinha: nil, e o registro de antes (sem rotulo) basta; a versao anterior do app continua lendo. Sobrou
    ///    outra, ou nao se sabe: o rotulo da nova, que o cofre grava junto do embrulho e passa a usar em toda busca. A sobra
    ///    fica inerte: o embrulho dela saiu com o slot, e a senha dela vem do PIN antigo.
    public func createPINKey(_ slot: WrapSlot, password: Data) throws -> Data? {
        guard slot.usesPassword else { throw EnclaveError.failed("senha so nos slots do PIN") }
        guard password != Self.deletionCredential else { throw EnclaveError.failed("credencial") }
        deleteKey(slot)
        let alone = probeKey(slot) == .absent
        let key = try createPasswordKey(slot, password: password)
        if alone { return nil }
        // O rotulo da chave devolvida, conferido no chaveiro: a busca por ele tem de achar exatamente esta.
        guard let label = Self.label(of: key), probeKey(slot, label: label) == .present else {
            throw EnclaveError.failed("rotulo da chave nova")
        }
        return label
    }

    func createPasswordKey(_ slot: WrapSlot, password: Data) throws -> SecKey {
        // A credencial so de apagar e publica: nunca vira a senha de uma chave, de um embrulho ou de uma abertura (revisao 1,
        // B1). A senha do PIN (32 bytes do HKDF) nunca coincide com ela (39 bytes), e isto garante.
        guard password != Self.deletionCredential else { throw EnclaveError.failed("credencial") }
        // Com a credencial conferida e nenhuma interface: antes, este contexto deixava a interface livre.
        let context = try Self.context(for: slot, password: password)
        defer { Self.release(context) }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, KeychainStore.accessibility, Self.flags(for: slot), &error) else {
            throw EnclaveError.failed("controle de acesso")
        }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecUseAuthenticationContext as String: context,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag(slot),
                kSecAttrAccessControl as String: access,
            ],
        ]
        guard let key = keychain.createRandomKey(attributes, &error) else { throw EnclaveError.unavailable }
        return key
    }

    public func unwrap(_ blob: Data, slot: WrapSlot, password: Data) throws -> SecureBytes {
        try unwrapPIN(blob, slot: slot, label: nil, password: password).secret
    }

    /// Ate quantas chaves de uma etiqueta sem rotulo a mesma chamada prova (revisao 2, M1).
    static let maxCandidates = 8

    /// Com rotulo, so a chave dele. Sem rotulo, cada chave da etiqueta, na mesma chamada: o build 21 deixava uma segunda chave
    /// depois de um alerta cancelado, a busca devolve uma delas sem ordem documentada, e a antiga recusa a senha nova (o PIN
    /// certo lido como errado, e com o apagar apos N, as carteiras apagadas). Provar as outras nao da chute a mais: o PIN e o
    /// mesmo, a tentativa ja foi contada antes desta chamada, o Argon2 ja foi pago, e um embrulho so abre com a chave que o
    /// fez (o ECIES confere). A primeira que abre vence; o cofre recebe o rotulo dela e quantas havia.
    /// Erros, os de antes: senha recusada por alguma chave, `wrongPassword`; nenhuma recusou a senha, `failed`. Mais chaves
    /// que o limite e nenhuma abriu: `failed`, nunca PIN errado (a do cofre pode estar entre as que ficaram de fora).
    public func unwrapPIN(_ blob: Data, slot: WrapSlot, label: Data?, password: Data) throws -> PINUnwrap {
        guard password != Self.deletionCredential else { throw EnclaveError.failed("credencial") }
        let context: LAContext
        do { context = try Self.context(for: slot, password: password) } catch { throw EnclaveError.notEvaluated }
        defer { Self.release(context) }
        let keys = try pinKeys(slot, label: label, context: context)
        var outcomes: [CandidateOutcome] = []
        for candidate in keys.prefix(Self.maxCandidates) {
            do {
                return PINUnwrap(secret: try Self.decryptPIN(blob, with: candidate.key), label: candidate.label, candidates: keys.count)
            } catch EnclaveError.wrongPassword {
                outcomes.append(.refused)
            } catch {
                outcomes.append(.failed)
            }
        }
        throw Self.verdict(outcomes, total: keys.count)
    }

    /// O que uma candidata que nao abriu respondeu: recusou a senha (o SE a avaliou), ou falhou por outro motivo.
    enum CandidateOutcome: Equatable { case refused, failed }

    /// O erro quando nenhuma candidata abriu:
    /// - mais chaves que o limite e nenhuma recusou: `notEvaluated` (a do cofre pode estar entre as que ficaram de fora, e nada
    ///   foi conferido; o cofre devolve a tentativa);
    /// - alguma recusou a senha e outra falhou por outro motivo: `failed`. Com a sobra recusando, a que falhou pode ser a do
    ///   cofre, com o PIN certo e um erro passageiro: nao se conclui PIN errado, e o apagar apos N nunca dispara por isso. A
    ///   tentativa conta (lado fechado): uma candidata avaliou a senha, e devolver daria ao ladrao chutes de graca com uma
    ///   sobra plantada ao lado de uma chave que falha (rodada 2, revisao 1, B6; revisao 3, BAIXO-3);
    /// - so recusas: `wrongPassword` (conta, e e o PIN errado de sempre);
    /// - o resto: `failed` (conta, nunca e PIN errado).
    static func verdict(_ outcomes: [CandidateOutcome], total: Int) -> EnclaveError {
        let refused = outcomes.contains(.refused)
        if total > maxCandidates, !refused { return .notEvaluated }
        if total > maxCandidates { return .failed("chaves demais na etiqueta") }
        if refused, outcomes.contains(.failed) { return .failed("desembrulho") }
        if refused { return .wrongPassword }
        return .failed("desembrulho")
    }

    static func decryptPIN(_ blob: Data, with key: SecKey) throws -> SecureBytes {
        var error: Unmanaged<CFError>?
        guard let plain = SecKeyCreateDecryptedData(key, .eciesEncryptionCofactorVariableIVX963SHA256AESGCM, blob as CFData, &error) else {
            let nsError = (error?.takeRetainedValue() as Error?).map { $0 as NSError }
            // A senha errada volta do proprio SE como erro do CryptoTokenKit (no iPhone,
            // "dado corrompido": a senha entra na chave) ou como falha de autenticacao.
            if nsError?.domain == "CryptoTokenKit" || nsError?.code == Int(errSecAuthFailed) || nsError?.domain == LAErrorDomain {
                throw EnclaveError.wrongPassword
            }
            throw EnclaveError.failed("desembrulho")
        }
        return SecureBytes.consuming(plain)
    }
}

extension SecureBytes {
    /// Copia de um `CFData` que acabou de sair de uma API do sistema para o buffer
    /// seguro, e apaga a origem. O `CFData` e imutavel pela API, mas a memoria e do
    /// processo: zerar e o que encurta a janela do segredo em claro.
    static func consuming(_ data: CFData) -> SecureBytes {
        let length = CFDataGetLength(data)
        let out = SecureBytes(capacity: max(length, 1))
        if let pointer = CFDataGetBytePtr(data), length > 0 {
            out.append(contentsOf: UnsafeBufferPointer(start: pointer, count: length))
            memset_s(UnsafeMutableRawPointer(mutating: pointer), length, 0, length)
        }
        return out
    }
}

#if DEBUG
/// So no build de teste: o experimento do Secure Enclave e do chaveiro no aparelho (revisoes do cofre de 30/11/2026, rodadas 1
/// e 2). Cada caso tem a sua chave ou o seu item, novos, em etiquetas e num servico deste experimento e desta rodada: nada aqui
/// toca as etiquetas do cofre (`app.escalibur.wallet.<slot>`) nem o servico dele, e o `SecureEnclaveWrapper(experimentPrefix:)` e
/// o `KeychainStore(experimentService:)` recusam qualquer outro. Onde da, mede as funcoes que vao para a loja (as mesmas
/// consultas, criacoes, embrulhos e exclusoes do cofre), e nao copias. Todo contexto e mudo (`interactionNotAllowed`): nenhuma
/// chamada daqui pode abrir o alerta do iOS. Cada linha diz o caso, o OSStatus com o nome, a sonda depois e, onde ha credencial,
/// se o LocalAuthentication a aceitou. No fim, o que foi criado sai com a senha certa de cada um.
public enum EnclaveSpike {
    static let prefix = "app.escalibur.wallet.experimento"
    static let service = "app.escalibur.wallet.experimento"
    static let algorithm = SecKeyAlgorithm.eciesEncryptionCofactorVariableIVX963SHA256AESGCM
    static let password = Data("senha-certa-do-experimento".utf8)
    static let otherPassword = Data("outra-senha-do-experimento".utf8)
    static let content = Data("segredo do experimento".utf8)

    /// O que cada rodada criou, para a limpeza do fim.
    private final class Made {
        var wrappers: [SecureEnclaveWrapper] = []
        var items: [(account: String, password: Data?)] = []
    }

    /// O unico app em que o experimento roda: o de teste, com chaveiro proprio, que nunca alcanca o cofre de verdade.
    static let testBundle = "app.escalibur.wallet.calcdev"

    public static func run() -> [String] {
        // No app de verdade, nada: nem criar, nem apagar, nem listar (lote 3, revisoes 1 e 2).
        guard Bundle.main.bundleIdentifier == testBundle else { return ["recusado: só roda no app de teste"] }
        var log: [String] = ["Secure Enclave disponivel: \(SecureEnclave.isAvailable)"]
        log += countVaultKeys()
        log.append(sweepPreviousRuns())
        log.append("credencial so de apagar aceita pelo LocalAuthentication: \(yes(SecureEnclaveWrapper.credentialAccepted(SecureEnclaveWrapper.deletionCredential)))")
        log.append("senha do experimento aceita pelo LocalAuthentication: \(yes(SecureEnclaveWrapper.credentialAccepted(password)))")
        let run = (try? SecureBytes.random(count: 4))?.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() } ?? "0"
        let made = Made()
        cases(run, made, &log)
        log.append(cleanUp(made))
        return log
    }

    /// So leitura, para o iPhone do dono: quantas chaves cada etiqueta do cofre tem, pela mesma listagem que o cofre usa
    /// (`SecureEnclaveWrapper.labels`, so atributos, contexto mudo). Nunca usa, cria nem apaga chave nenhuma.
    public static func countVaultKeys() -> [String] {
        let vault = SecureEnclaveWrapper()
        return WrapSlot.allCases.map { slot in
            guard let labels = vault.labels(slot) else { return "etiqueta \(slot.rawValue): nao listou" }
            return "etiqueta \(slot.rawValue): \(labels.count) chave(s)"
        }
    }

    private static func cases(_ run: String, _ made: Made, _ log: inout [String]) {
        func wrapper(_ name: String) -> SecureEnclaveWrapper {
            let made1 = SecureEnclaveWrapper(experimentPrefix: "\(prefix).\(run).\(name).")
            made.wrappers.append(made1)
            return made1
        }

        // g) A criacao da chave do PIN, pelo `createPINKey` do cofre (contexto mudo com a senha), o embrulho pelo `wrap` e a
        // abertura pelo `unwrapPIN`.
        let g = wrapper("g")
        do {
            let label = try g.createPINKey(.pin, password: password)
            log.append("g) createPINKey: ok (\(label == nil ? "sozinha na etiqueta" : "com rotulo"))")
        } catch {
            log.append("g) createPINKey: recusado (\(error))")
            return
        }
        let secret = SecureBytes(capacity: content.count)
        secret.replaceAll(with: Array(content))
        guard let blob = try? g.wrap(secret, slot: .pin, label: nil, password: password) else {
            log.append("g) wrap: falhou")
            return
        }
        log.append("g) unwrapPIN com a senha certa: \(open(g, blob, label: nil, password: password))")
        // O tipo exato do erro do cofre (tem de ser `wrongPassword`) e o erro do SE por baixo, com o codigo.
        log.append("g) unwrapPIN com a senha errada: \(open(g, blob, label: nil, password: Data("senha-errada".utf8))); erro do SE: \(rawDecryptError(g, blob, password: Data("senha-errada".utf8)))")
        log.append("g) usar sem senha (contexto mudo, sem credencial): \(useWithoutCredential(g.tag(.pin), blob: blob))")
        log.append("g) probeKey sem senha (so atributos): \(g.probeKey(.pin))")

        // a) a d): uma chave nova para cada exclusao. b) e c) pela exclusao do cofre (`deleteKeyStatus`).
        let a = wrapper("a")
        if create(a, password: password, made: made) {
            let (status, _) = rawDeleteKey(a.tag(.pin), credential: nil, withToken: true)
            log.append("a) chave: apagar mudo, sem credencial: \(name(status)); depois: \(a.probeKey(.pin))")
        }
        let b = wrapper("b")
        if create(b, password: password, made: made) {
            let accepted = SecureEnclaveWrapper.credentialAccepted(SecureEnclaveWrapper.deletionCredential)
            log.append("b) chave: deleteKeyStatus do cofre (credencial so de apagar): \(name(b.deleteKeyStatus(.pin))) (credencial aceita: \(yes(accepted))); depois: \(b.probeKey(.pin))")
        }
        let c = wrapper("c")
        if create(c, password: password, made: made) {
            let accepted = SecureEnclaveWrapper.credentialAccepted(password)
            log.append("c) chave: deleteKeyStatus com a senha certa: \(name(c.deleteKeyStatus(.pin, password: password))) (credencial aceita: \(yes(accepted))); depois: \(c.probeKey(.pin))")
        }
        let d = wrapper("d")
        if create(d, password: password, made: made) {
            let (status, accepted) = rawDeleteKey(d.tag(.pin), credential: SecureEnclaveWrapper.deletionCredential, withToken: false)
            log.append("d) chave: apagar com a credencial so de apagar, sem kSecAttrTokenID: \(name(status)) (credencial aceita: \(yes(accepted))); depois: \(d.probeKey(.pin))")
        }

        // e) O papel do rk.pin, e k) um item comum, pelo `KeychainStore` do cofre num servico do experimento.
        let store = KeychainStore(experimentService: service)
        let itemCases: [(String, Data?, Bool)] = [
            ("e-a) item com senha: apagar mudo, sem credencial", nil, false),
            ("e-b) item com senha: KeychainStore.delete do cofre (credencial so de apagar)", SecureEnclaveWrapper.deletionCredential, true),
            ("e-c) item com senha: apagar mudo, com a senha certa", password, false),
        ]
        for (index, (label, credential, viaStore)) in itemCases.enumerated() {
            let account = "\(run).item\(index)"
            guard add(store, account, protected: true, made: made) else {
                log.append("\(label): o item nao gravou")
                continue
            }
            if viaStore {
                let accepted = KeychainStore.deletionCredentialAccepted()
                log.append("\(label): \(describe { try store.delete(account) }) (credencial aceita: \(yes(accepted))); depois: \(store.probe(account))")
            } else {
                let (status, accepted) = rawDeleteItem(account, credential: credential)
                log.append("\(label): \(name(status)) (credencial: \(credential == nil ? "nenhuma" : yes(accepted))); depois: \(store.probe(account))")
            }
        }
        let plainAccount = "\(run).comum"
        if add(store, plainAccount, protected: false, made: made) {
            let accepted = KeychainStore.deletionCredentialAccepted()
            log.append("k) item comum sozinho: KeychainStore.delete do cofre (credencial so de apagar): \(describe { try store.delete(plainAccount) }) (credencial aceita: \(yes(accepted))); depois: \(store.probe(plainAccount))")
        }

        // f), i) e j): duas chaves na mesma etiqueta (o que o build 21 deixava depois de um alerta cancelado), criadas pela
        // criacao do cofre sem o apagar antes (`createPasswordKey`): a mais antiga com outra senha, a mais nova com a certa.
        let f = wrapper("f")
        guard let older = try? f.createPasswordKey(.pin, password: otherPassword), let newer = try? f.createPasswordKey(.pin, password: password) else {
            log.append("f) duas chaves: a criacao falhou")
            return
        }
        let olderLabel = SecureEnclaveWrapper.label(of: older)
        let newerLabel = SecureEnclaveWrapper.label(of: newer)
        log.append("f) rotulo lido da chave criada: \(olderLabel.map { "\($0.count) bytes" } ?? "nenhum")")
        log.append("f) duas chaves, labels() do cofre (contexto mudo): \(f.labels(.pin).map { "\($0.count) chave(s)" } ?? "nao listou")")
        log.append("f) duas chaves, contagem com a senha: \(countKeys(f.tag(.pin), credential: password))")
        let returned = singleLookupLabel(f.tag(.pin))
        log.append("f) a busca de uma so devolveu: \(returned == olderLabel ? "a mais antiga" : returned == newerLabel ? "a mais nova" : "outra coisa")")
        guard let olderLabel, let newerLabel, let newerBlob = encryptTo(newer) else {
            log.append("f) sem rotulo ou sem embrulho: i e j ficam de fora")
            return
        }
        log.append("i) unwrapPIN do cofre sem rotulo (todas as chaves, cada uma na mesma chamada): \(open(f, newerBlob, label: nil, password: password, expected: newerLabel))")
        log.append("i) unwrapPIN do cofre pelo rotulo da mais nova: \(open(f, newerBlob, label: newerLabel, password: password, expected: newerLabel))")
        // A mesma busca pelo rotulo com a senha errada: o caminho do formato 3 e 5. O tipo exato do erro do cofre (tem de ser
        // `wrongPassword`, ou o apagar apos N nao dispara nesses formatos) e o erro do SE por baixo, como na linha g.
        let wrong = Data("senha-errada".utf8)
        log.append("i) unwrapPIN do cofre pelo rotulo da mais nova com a senha errada: \(open(f, newerBlob, label: newerLabel, password: wrong)); erro do SE: \(rawDecryptError(f, newerBlob, password: wrong, label: newerLabel))")
        // i) com a ordem forcada: no mesmo contexto com a senha, primeiro a mais antiga (tem de recusar), depois a mais nova.
        log.append(forcedOrder(f, blob: newerBlob, first: olderLabel, then: newerLabel))
        // j) apagar uma so pelo rotulo, com a exclusao do cofre.
        let accepted = SecureEnclaveWrapper.credentialAccepted(SecureEnclaveWrapper.deletionCredential)
        let status = f.deleteKeyStatus(.pin, label: olderLabel)
        log.append("j) deleteKeyStatus do cofre pelo rotulo da mais antiga: \(name(status)) (credencial aceita: \(yes(accepted))); \(remaining(f, older: olderLabel, newer: newerLabel)); a mais nova: \(open(f, newerBlob, label: newerLabel, password: password, expected: newerLabel))")
        // j2) o mesmo par, de novo, apagando pela referencia persistente (kSecValuePersistentRef) da mais antiga.
        let j2 = wrapper("j2")
        if let older2 = try? j2.createPasswordKey(.pin, password: otherPassword), let newer2 = try? j2.createPasswordKey(.pin, password: password),
           let older2Label = SecureEnclaveWrapper.label(of: older2), let newer2Label = SecureEnclaveWrapper.label(of: newer2), let blob2 = encryptTo(newer2) {
            let (status2, accepted2) = deleteByPersistentRef(j2.tag(.pin), label: older2Label)
            log.append("j2) apagar pela referencia persistente da mais antiga: \(status2) (credencial aceita: \(yes(accepted2))); \(remaining(j2, older: older2Label, newer: newer2Label)); a mais nova: \(open(j2, blob2, label: newer2Label, password: password, expected: newer2Label))")
        } else {
            log.append("j2) o segundo par nao nasceu")
        }
        // f) por fim, a exclusao do cofre pela etiqueta inteira.
        log.append("f) deleteKeyStatus do cofre pela etiqueta: \(name(f.deleteKeyStatus(.pin))); depois: \(f.labels(.pin).map { "\($0.count) chave(s)" } ?? "nao listou")")

        // h) O lote do servico do experimento, com um item comum e um com senha juntos: pelo `deleteAll` do cofre (mudo, sem
        // credencial, com a reserva item a item), e por um lote com a credencial so de apagar.
        let plain = "\(run).lote.comum"
        let guarded = "\(run).lote.senha"
        if add(store, plain, protected: false, made: made), add(store, guarded, protected: true, made: made) {
            log.append("h) KeychainStore.deleteAll do cofre com um item com senha junto: \(describe { try store.deleteAll() }); depois: comum \(store.probe(plain)), com senha \(store.probe(guarded))")
        }
        let plain2 = "\(run).lote2.comum"
        let guarded2 = "\(run).lote2.senha"
        if add(store, plain2, protected: false, made: made), add(store, guarded2, protected: true, made: made) {
            let (status, accepted) = rawDeleteService(credential: SecureEnclaveWrapper.deletionCredential)
            log.append("h2) lote com a credencial so de apagar: \(name(status)) (credencial aceita: \(yes(accepted))); depois: comum \(store.probe(plain2)), com senha \(store.probe(guarded2))")
        }
    }

    // MARK: As chamadas que nao existem no cofre (sem credencial, sem kSecAttrTokenID, referencia persistente), todas mudas

    static func yes(_ value: Bool) -> String { value ? "sim" : "nao" }

    /// O contexto mudo e se a credencial pedida entrou nele. Recusada, o contexto fica mudo e sem ela, e quem chama diz.
    static func mute(_ credential: Data?) -> (context: LAContext, accepted: Bool) {
        let context = LAContext()
        context.interactionNotAllowed = true
        guard let credential else { return (context, false) }
        return (context, context.setCredential(credential, type: .applicationPassword))
    }

    static func release(_ context: LAContext) {
        context.setCredential(nil, type: .applicationPassword)
        context.invalidate()
    }

    private static func create(_ wrapper: SecureEnclaveWrapper, password: Data, made: Made) -> Bool {
        (try? wrapper.createPasswordKey(.pin, password: password)) != nil
    }

    private static func open(_ wrapper: SecureEnclaveWrapper, _ blob: Data, label: Data?, password: Data, expected: Data? = nil) -> String {
        do {
            let opened = try wrapper.unwrapPIN(blob, slot: .pin, label: label, password: password)
            let right = opened.secret.withUnsafeBytes { Data($0) } == content
            opened.secret.wipe()
            let which = expected.map { opened.label == $0 ? ", pela chave certa" : ", por outra chave" } ?? ""
            return "\(right ? "abriu" : "abriu com conteudo errado")\(which), \(opened.candidates) candidata(s)"
        } catch {
            return "recusou (\(error))"
        }
    }

    private static func encryptTo(_ key: SecKey) -> Data? {
        guard let publicKey = SecKeyCopyPublicKey(key) else { return nil }
        return SecKeyCreateEncryptedData(publicKey, algorithm, content as CFData, nil) as Data?
    }

    /// O caminho da producao: as referencias de todas as chaves numa busca so (`pinKeys` sem rotulo, `kSecMatchLimitAll`), antes
    /// de desembrulhar; depois, no mesmo contexto, a mais antiga e a mais nova, nessa ordem. Diz tambem a ordem em que o iOS
    /// devolveu as chaves.
    private static func forcedOrder(_ wrapper: SecureEnclaveWrapper, blob: Data, first: Data, then: Data) -> String {
        guard let context = try? SecureEnclaveWrapper.context(for: .pin, password: password) else { return "i) ordem forcada: a credencial foi recusada" }
        defer { release(context) }
        let keys: [(key: SecKey, label: Data?)]
        do { keys = try wrapper.pinKeys(.pin, label: nil, context: context) } catch { return "i) ordem forcada: a busca de todas falhou (\(error))" }
        let order = keys.map { $0.label == first ? "a mais antiga" : $0.label == then ? "a mais nova" : "outra" }.joined(separator: ", ")
        func attempt(_ label: Data) -> String {
            guard let key = keys.first(where: { $0.label == label })?.key else { return "nao veio na busca" }
            do {
                let plain = try SecureEnclaveWrapper.decryptPIN(blob, with: key)
                plain.wipe()
                return "abriu"
            } catch EnclaveError.wrongPassword {
                return "recusou a senha"
            } catch {
                return "falhou (\(error))"
            }
        }
        let firstResult = attempt(first)
        let thenResult = attempt(then)
        return "i) ordem forcada, referencias de uma busca so e um contexto so com a senha: o iOS devolveu \(order); a mais antiga \(firstResult), depois a mais nova \(thenResult)"
    }

    /// O erro do SE ao desembrulhar com esta senha, pela primeira chave da busca do cofre: o dominio e o codigo (no
    /// NSOSStatusErrorDomain, o OSStatus).
    private static func rawDecryptError(_ wrapper: SecureEnclaveWrapper, _ blob: Data, password: Data, label: Data? = nil) -> String {
        guard let context = try? SecureEnclaveWrapper.context(for: .pin, password: password) else { return "a credencial foi recusada" }
        defer { release(context) }
        guard let key = try? wrapper.pinKeys(.pin, label: label, context: context).first?.key else { return "a busca nao achou a chave" }
        var failure: Unmanaged<CFError>?
        if SecKeyCreateDecryptedData(key, algorithm, blob as CFData, &failure) != nil { return "abriu" }
        return describe(failure)
    }

    private static func remaining(_ wrapper: SecureEnclaveWrapper, older: Data, newer: Data) -> String {
        guard let labels = wrapper.labels(.pin) else { return "a listagem falhou" }
        let names = labels.map { $0 == older ? "a mais antiga" : $0 == newer ? "a mais nova" : "outra" }
        return "sobrou: \(names.isEmpty ? "nenhuma" : names.joined(separator: " e "))"
    }

    private static func useWithoutCredential(_ tag: Data, blob: Data) -> String {
        let (context, _) = mute(nil)
        defer { release(context) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true,
            kSecUseAuthenticationContext as String: context,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let item, CFGetTypeID(item) == SecKeyGetTypeID() else { return "chave nao encontrada (\(name(status)))" }
        let key = item as! SecKey  // swiftlint:disable:this force_cast
        var failure: Unmanaged<CFError>?
        if SecKeyCreateDecryptedData(key, algorithm, blob as CFData, &failure) != nil { return "abriu" }
        return "recusou (\(describe(failure)))"
    }

    static func rawDeleteKey(_ tag: Data, credential: Data?, withToken: Bool) -> (OSStatus, Bool) {
        let (context, accepted) = mute(credential)
        defer { release(context) }
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecUseAuthenticationContext as String: context,
        ]
        if withToken { query[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave }
        return (SecItemDelete(query as CFDictionary), accepted)
    }

    /// Lista a etiqueta com a referencia persistente e apaga so a do rotulo pedido por ela (kSecValuePersistentRef).
    private static func deleteByPersistentRef(_ tag: Data, label: Data) -> (String, Bool) {
        let (listing, _) = mute(nil)
        defer { release(listing) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecReturnPersistentRef as String: true,
            kSecUseAuthenticationContext as String: listing,
        ]
        var result: CFTypeRef?
        let listed = SecItemCopyMatching(query as CFDictionary, &result)
        guard listed == errSecSuccess, let items = result as? [[String: Any]],
              let ref = items.first(where: { ($0[kSecAttrApplicationLabel as String] as? Data) == label })?[kSecValuePersistentRef as String] as? Data
        else { return ("a listagem com a referencia persistente falhou (\(name(listed)))", false) }
        let (context, accepted) = mute(SecureEnclaveWrapper.deletionCredential)
        defer { release(context) }
        // A referencia e, junto, a etiqueta do experimento e o token do SE: se o iOS ignorasse a referencia, a exclusao ficaria
        // nas chaves desta etiqueta.
        let delete: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecValuePersistentRef as String: ref,
            kSecAttrApplicationTag as String: tag,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecUseAuthenticationContext as String: context,
        ]
        return (name(SecItemDelete(delete as CFDictionary)), accepted)
    }

    /// Quantas chaves a etiqueta tem, so com atributos, com a credencial. Erro: o nome do OSStatus.
    static func countKeys(_ tag: Data, credential: Data?) -> String {
        let (context, accepted) = mute(credential)
        defer { release(context) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecUseAuthenticationContext as String: context,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        let suffix = credential == nil ? "" : " (credencial aceita: \(yes(accepted)))"
        switch status {
        case errSecSuccess: return "\((result as? [Any])?.count ?? -1) chave(s)\(suffix)"
        case errSecItemNotFound: return "0 chaves\(suffix)"
        default: return "nao listou (\(name(status)))\(suffix)"
        }
    }

    /// O rotulo da chave que a busca de uma so devolve (so atributos).
    static func singleLookupLabel(_ tag: Data) -> Data? {
        let (context, _) = mute(nil)
        defer { release(context) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnAttributes as String: true,
            kSecUseAuthenticationContext as String: context,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return (result as? [String: Any])?[kSecAttrApplicationLabel as String] as? Data
    }

    private static func itemQuery(_ account: String, _ context: LAContext) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse!,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue!,
            kSecUseAuthenticationContext as String: context,
        ]
    }

    /// Grava pelo `KeychainStore.add` do cofre: o item com senha com a credencial do `applicationPasswordContext`.
    private static func add(_ store: KeychainStore, _ account: String, protected: Bool, made: Made) -> Bool {
        let data = Data("conteudo do experimento".utf8)
        do {
            if protected {
                let secret = SecureBytes(capacity: password.count)
                secret.replaceAll(with: Array(password))
                defer { secret.wipe() }
                try store.add(data, account: account, protection: .applicationPassword, context: store.applicationPasswordContext(secret))
            } else {
                try store.add(data, account: account, protection: .standard, context: nil)
            }
        } catch {
            return false
        }
        made.items.append((account, protected ? password : nil))
        return true
    }

    static func rawDeleteItem(_ account: String, credential: Data?) -> (OSStatus, Bool) {
        let (context, accepted) = mute(credential)
        defer { release(context) }
        return (SecItemDelete(itemQuery(account, context) as CFDictionary), accepted)
    }

    /// O lote, so no servico do experimento (o servico do cofre nunca entra aqui).
    private static func rawDeleteService(credential: Data?) -> (OSStatus, Bool) {
        let (context, accepted) = mute(credential)
        defer { release(context) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue!,
            kSecUseAuthenticationContext as String: context,
        ]
        return (SecItemDelete(query as CFDictionary), accepted)
    }

    /// As chaves e os itens das rodadas de antes (so os deste experimento, pelo prefixo e pelo servico), apagados no melhor
    /// esforco com a credencial so de apagar e com as senhas que o experimento sempre usa.
    private static func sweepPreviousRuns() -> String {
        let (context, _) = mute(nil)
        defer { release(context) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecUseAuthenticationContext as String: context,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        let tags = Set(((result as? [[String: Any]]) ?? []).compactMap { $0[kSecAttrApplicationTag as String] as? Data }
            .filter { String(data: $0, encoding: .utf8)?.hasPrefix(prefix + ".") == true })
        var left = 0
        for tag in tags {
            for credential in [password, otherPassword, SecureEnclaveWrapper.deletionCredential] { _ = rawDeleteKey(tag, credential: credential, withToken: true) }
            if countKeys(tag, credential: nil) != "0 chaves" { left += 1 }
        }
        for credential in [password, SecureEnclaveWrapper.deletionCredential] { _ = rawDeleteService(credential: credential) }
        return "restos de rodadas anteriores: \(tags.count) etiqueta(s) (listagem: \(name(status))), sobraram \(left)"
    }

    /// No fim: cada etiqueta e item desta rodada, com a senha certa de cada um e com a credencial so de apagar, e a contagem do
    /// que sobrou.
    private static func cleanUp(_ made: Made) -> String {
        var left = 0
        for wrapper in made.wrappers {
            for credential in [password, otherPassword, SecureEnclaveWrapper.deletionCredential] {
                _ = rawDeleteKey(wrapper.tag(.pin), credential: credential, withToken: true)
            }
            if (wrapper.labels(.pin) ?? [Data()]).isEmpty == false { left += 1 }
        }
        let store = KeychainStore(experimentService: service)
        for (account, itemPassword) in made.items where store.probe(account) != .absent {
            _ = rawDeleteItem(account, credential: itemPassword ?? SecureEnclaveWrapper.deletionCredential)
            if store.probe(account) != .absent { left += 1 }
        }
        return "limpeza do fim: \(left) sobra(s)"
    }

    private static func describe(_ body: () throws -> Void) -> String {
        do {
            try body()
            return "ok"
        } catch StoreError.unexpected(let status) {
            return "recusou \(name(status))"
        } catch {
            return "recusou (\(error))"
        }
    }

    /// O OSStatus com o nome.
    static func name(_ status: OSStatus) -> String {
        let known: [OSStatus: String] = [
            errSecSuccess: "errSecSuccess", errSecItemNotFound: "errSecItemNotFound", errSecInteractionNotAllowed: "errSecInteractionNotAllowed",
            errSecAuthFailed: "errSecAuthFailed", errSecUserCanceled: "errSecUserCanceled", errSecDuplicateItem: "errSecDuplicateItem",
            errSecParam: "errSecParam", errSecMissingEntitlement: "errSecMissingEntitlement", errSecNotAvailable: "errSecNotAvailable",
            errSecDecode: "errSecDecode",
        ]
        return "\(status) \(known[status] ?? "?")"
    }

    static func describe(_ error: Unmanaged<CFError>?) -> String {
        guard let error = error?.takeRetainedValue() else { return "sem erro" }
        let ns = error as Error as NSError
        return "\(ns.domain) \(ns.code)"
    }
}
#endif
#endif
