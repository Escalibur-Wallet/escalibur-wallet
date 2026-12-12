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

    // A migracao para o formato pos-quantico (docs/cofre-pos-quantico.md, 06/12/2026). Quem nao tem formato novo (simulador)
    // fica nas versoes de baixo: nada migra.

    /// Os embrulhos novos deste slot saem no formato pos-quantico deste aparelho: o cofre leva os de antes para ele.
    func upgradesWraps(_ slot: WrapSlot) -> Bool
    /// O embrulho ja esta no formato que este aparelho grava hoje.
    func isUpgraded(_ blob: Data, slot: WrapSlot) -> Bool
    /// Embrulha num slot do rosto com o pedido de biometria na tela: no Android, a chave AES do rosto pede a biometria tambem
    /// para cifrar. No iPhone, o embrulho usa so a chave publica e nao pede nada.
    func wrap(_ secret: SecureBytes, slot: WrapSlot, reason: String) throws -> Data
    /// A chave do formato novo, ao lado da de agora, que continua abrindo o embrulho em vigor (no Android, a AES nova ao lado
    /// da RSA). No iPhone a chave do slot e a mesma, e nada muda.
    func prepareUpgrade(_ slot: WrapSlot) throws
    /// O embrulho novo gravado e conferido: a chave de antes sai.
    func finishUpgrade(_ slot: WrapSlot)
    /// A migracao parou antes do ponto sem volta: a chave nova sai, a de antes fica.
    func abandonUpgrade(_ slot: WrapSlot)
    /// A conferencia do embrulho novo falhou por um erro que nao e o rosto: uma chave nova, so uma vez, num hardware mais comum
    /// (no Android, a AES no TEE quando a do StrongBox falhou). Falso: nao ha outra forma, e a falha conta.
    func fallBackUpgradeKey(_ slot: WrapSlot) -> Bool
    /// Embrulhar no slot do rosto pede a biometria (no Android, a chave AES do rosto). No iPhone, nao: a chave publica basta.
    var biometryWrapAsksFace: Bool { get }
    /// O modo calculadora anda junto com o Super Security neste aparelho (o bilhete `and.calc`). No iPhone, sim. No Android,
    /// nao: o cofre recusa, dentro da trava dele, ligar um com o outro ligado, e nunca grava o bilhete (pentest final,
    /// 07/12/2026: a recusa so existia na ponte, fora da trava).
    var allowsCalculatorTicket: Bool { get }

    // O formato decidido uma vez por operacao (`postQuantum`), e nunca consultado de novo no meio dela: o teste da ML-KEM
    // guardado pode vencer entre a decisao e o embrulho. Verdadeiro sem a ML-KEM agora: `EnclaveError.unavailable`, nunca o
    // formato de antes.

    /// O slot do PIN no formato decidido por quem chama.
    func wrap(_ secret: SecureBytes, slot: WrapSlot, label: Data?, password: Data, postQuantum: Bool) throws -> Data
    /// O slot do rosto no formato decidido por quem chama.
    func wrap(_ secret: SecureBytes, slot: WrapSlot, reason: String, postQuantum: Bool) throws -> Data

    // O canario entre boots (pentest final, 07/12/2026; docs/cofre-pos-quantico.md §5.7). A chave da camada pos-quantica do
    // iPhone nao mora no chaveiro: o Secure Enclave a devolve cifrada (a `dataRepresentation`), e ela fica dentro do embrulho.
    // Abrir na mesma hora o que acabou de fechar nao prova que ela reabre depois de reiniciar. O cofre so grava o formato novo
    // depois de um embrulho de teste, feito num boot, abrir em outro (`RootKeyVault.tendPostQuantumCanaryLocked`).

    /// Os embrulhos do formato novo deste aparelho dependem de uma chave guardada como dado, que so um reinicio prova: o cofre
    /// exige o canario antes da primeira gravacao nele. Falso onde a chave nova e uma chave comum do hardware (a AES do rosto
    /// no Keystore do Android) e nos aparelhos que nao gravam formato novo.
    var postQuantumNeedsBootProof: Bool { get }
    /// O canario dos slots do PIN: so a camada pos-quantica (a chave ML-KEM com o mesmo acesso da dos slots do PIN, so o uso),
    /// sem a P-256 de fora e sem senha. Nao e segredo: embrulha bytes sorteados que nao abrem nada.
    func sealPostQuantumCanary(_ secret: SecureBytes) throws -> Data
    /// Abre o canario dos slots do PIN, sem interface nenhuma.
    func openPostQuantumCanary(_ blob: Data) throws -> SecureBytes
}

public extension KeyWrapper {
    func upgradesWraps(_ slot: WrapSlot) -> Bool { false }
    func isUpgraded(_ blob: Data, slot: WrapSlot) -> Bool { !HybridWrap.slots.contains(slot) || HybridWrap.isHybrid(blob) }
    func wrap(_ secret: SecureBytes, slot: WrapSlot, reason: String) throws -> Data { try wrap(secret, slot: slot) }
    func prepareUpgrade(_ slot: WrapSlot) throws {}
    func finishUpgrade(_ slot: WrapSlot) {}
    func abandonUpgrade(_ slot: WrapSlot) {}
    func fallBackUpgradeKey(_ slot: WrapSlot) -> Bool { false }
    var biometryWrapAsksFace: Bool { false }
    var allowsCalculatorTicket: Bool { true }
    var postQuantumNeedsBootProof: Bool { false }
    func sealPostQuantumCanary(_ secret: SecureBytes) throws -> Data { throw EnclaveError.unavailable }
    func openPostQuantumCanary(_ blob: Data) throws -> SecureBytes { throw EnclaveError.unavailable }

    func wrap(_ secret: SecureBytes, slot: WrapSlot, label: Data?, password: Data, postQuantum: Bool) throws -> Data {
        try Self.checked(try wrap(secret, slot: slot, label: label, password: password), slot: slot, postQuantum: postQuantum, wrapper: self)
    }

    func wrap(_ secret: SecureBytes, slot: WrapSlot, reason: String, postQuantum: Bool) throws -> Data {
        try Self.checked(try wrap(secret, slot: slot, reason: reason), slot: slot, postQuantum: postQuantum, wrapper: self)
    }

    /// Quem nao escolhe o formato embrulho a embrulho: o que saiu tem de ser o pedido.
    private static func checked(_ blob: Data, slot: WrapSlot, postQuantum: Bool, wrapper: Self) throws -> Data {
        if postQuantum {
            guard wrapper.isUpgraded(blob, slot: slot) else { throw EnclaveError.unavailable }
        } else {
            guard !HybridWrap.isHybrid(blob) else { throw EnclaveError.failed("formato do embrulho") }
        }
        return blob
    }
}

/// O embrulho hibrido pos-quantico (docs/cofre-pos-quantico.md §5, 06/12/2026). O ECIES P-256 de sempre, com a chave do slot no
/// Secure Enclave (a senha do PIN, o Face ID), por fora de uma camada ML-KEM-1024:
///
///     embrulho = 0x51 ‖ versao ‖ ECIES_P256(K_slot, camada)
///     camada   = acesso (1) ‖ tamanho da chave ML-KEM (2) ‖ chave ML-KEM (a `dataRepresentation` do SE, so abre neste chip)
///                ‖ encapsulado (1568) ‖ sal (16) ‖ ChaChaPoly(K_pq, segredo)
///     K_pq     = HKDF-SHA256(segredo da ML-KEM, sal, info), info = "escalibur-wallet/v1/pq\0" ‖ slot ‖ 0x51 ‖ versao ‖ acesso
///
/// Quem copia o armazenamento e tem um computador quantico quebra a P-256 e chega a camada, mas o segredo da ML-KEM so sai do
/// Secure Enclave deste aparelho. Uma chave ML-KEM nova a cada embrulho, guardada dentro dele: nenhum item novo no chaveiro.
/// No aparelho, a senha do PIN continua conferida pela P-256 de fora, um chute de cada vez, como antes.
public enum HybridWrap {
    static let marker: UInt8 = 0x51
    /// 1: a ML-KEM so com o uso da chave privada (o PIN) ou com o rosto (`kbio`).
    static let version: UInt8 = 1
    /// Reservado, nunca gravado nesta versao: a ML-KEM presa a senha do PIN, se o teste no iPhone com iOS 26 mostrar que o SE a
    /// abre (no Mac, com macOS 26.6, nunca abriu; docs/cofre-pos-quantico.md §6). Um embrulho com ela e de uma versao mais nova.
    static let passwordBoundVersion: UInt8 = 2
    static let infoPrefix = "escalibur-wallet/v1/pq\u{0}"
    /// O acesso da chave ML-KEM: so o uso (o PIN fica na P-256 de fora) ou o rosto do cadastro de agora.
    enum Access: UInt8 { case usage = 0, biometry = 1 }

    /// Os slots que embrulham a RK ou o miolo do Super Security sob o PIN ou o rosto. A `kdev` e so das versoes antigas, e as
    /// camadas de fora do Super Security (`kand.bio`, `kand.qualquer`) embrulham o miolo, que ja e hibrido.
    static let slots: Set<WrapSlot> = [.pin, .pinPending, .biometry, .hardenedPINA, .hardenedPINB]

    static func access(for slot: WrapSlot) -> Access { slot == .biometry ? .biometry : .usage }

    /// O embrulho e hibrido, na versao que esta build abre.
    public static func isHybrid(_ blob: Data) -> Bool {
        blob.count > 2 && blob[blob.startIndex] == marker && blob[blob.startIndex + 1] == version
    }

    /// O corpo de fora (o ECIES) e se ha a camada pos-quantica por dentro. Nunca tenta como ECIES puro um embrulho com o
    /// marcador: com uma versao acima da desta build, e de uma build mais nova (`newerFormat`, nada conferido); com a versao 0
    /// ou sem corpo, estragado (`failed`).
    static func split(_ blob: Data) throws -> (body: Data, hybrid: Bool) {
        guard blob.first == marker else { return (blob, false) }
        if isHybrid(blob) { return (Data(blob.dropFirst(2)), true) }
        if blob.count > 2, blob[blob.startIndex + 1] > version { throw EnclaveError.newerFormat }
        throw EnclaveError.failed("embrulho estragado")
    }

    static func framed(_ body: Data) -> Data { Data([marker, version]) + body }
}

/// A ML-KEM-1024 por baixo da camada pos-quantica: a do Secure Enclave no iPhone (`EnclaveMLKEM`), um duble nos testes.
protocol PostQuantumKEM: Sendable {
    /// Uma chave nova, so deste embrulho, e o segredo encapsulado para ela. `keyData` so abre neste aparelho.
    func encapsulateToNewKey(access: HybridWrap.Access) throws -> (keyData: Data, encapsulated: Data, shared: SymmetricKey)
    /// O segredo, pela chave de `keyData`. `context`: o do Face ID que acabou de abrir a camada de fora (a chave do rosto).
    func decapsulate(_ encapsulated: Data, keyData: Data, access: HybridWrap.Access, context: LAContext?) throws -> SymmetricKey
}

/// A camada de dentro do embrulho hibrido (o formato esta em `HybridWrap`).
enum PostQuantumLayer {
    static let encapsulatedLength = 1568
    static let saltLength = 16
    static let maxKeyData = 8192

    static func info(_ slot: WrapSlot, _ access: HybridWrap.Access) -> Data {
        Data((HybridWrap.infoPrefix + slot.rawValue).utf8) + [HybridWrap.marker, HybridWrap.version, access.rawValue]
    }

    static func seal(_ secret: SecureBytes, slot: WrapSlot, kem: any PostQuantumKEM) throws -> SecureBytes {
        let access = HybridWrap.access(for: slot)
        let made = try kem.encapsulateToNewKey(access: access)
        guard made.encapsulated.count == encapsulatedLength, (1...maxKeyData).contains(made.keyData.count) else {
            throw EnclaveError.failed("camada pos-quantica")
        }
        let salt = try SecureBytes.random(count: saltLength)
        defer { salt.wipe() }
        let info = info(slot, access)
        let layerKey = salt.withUnsafeBytes { HKDF<SHA256>.deriveKey(inputKeyMaterial: made.shared, salt: $0, info: info, outputByteCount: 32) }
        let box = try secret.withUnsafeData { try ChaChaPoly.seal($0, using: layerKey, authenticating: info) }
        let size = UInt16(made.keyData.count)
        let out = SecureBytes(capacity: 3 + made.keyData.count + encapsulatedLength + saltLength + box.combined.count)
        out.append(access.rawValue)
        out.append(UInt8(size >> 8))
        out.append(UInt8(size & 0xff))
        for part in [made.keyData, made.encapsulated] {
            part.withUnsafeBytes { out.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
        }
        salt.withUnsafeBytes { out.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
        box.combined.withUnsafeBytes { out.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
        return out
    }

    /// Abre a camada. O acesso gravado tem de ser o do slot. Erro da ML-KEM ou da tag: `failed`; a recusa do rosto da chave
    /// ML-KEM (o segundo pedido, se o contexto nao servir para ela): `cancelled`.
    static func open(_ layer: SecureBytes, slot: WrapSlot, kem: any PostQuantumKEM, context: LAContext?) throws -> SecureBytes {
        let access = HybridWrap.access(for: slot)
        let parts: (keyData: Data, encapsulated: Data, salt: Data, box: ChaChaPoly.SealedBox)? = layer.withUnsafeBytes { raw in
            guard raw.count > 3, raw[0] == access.rawValue else { return nil }
            let size = Int(raw[1]) << 8 | Int(raw[2])
            let start = 3 + size
            guard (1...maxKeyData).contains(size), raw.count >= start + encapsulatedLength + saltLength + 12 + 16,
                  let box = try? ChaChaPoly.SealedBox(combined: Data(raw[(start + encapsulatedLength + saltLength)...]))
            else { return nil }
            return (Data(raw[3..<start]), Data(raw[start..<start + encapsulatedLength]),
                    Data(raw[(start + encapsulatedLength)..<(start + encapsulatedLength + saltLength)]), box)
        }
        guard let parts else { throw EnclaveError.failed("camada pos-quantica") }
        let shared: SymmetricKey
        do {
            shared = try kem.decapsulate(parts.encapsulated, keyData: parts.keyData, access: access, context: context)
        } catch let error as EnclaveError {
            throw error
        } catch {
            throw PostQuantumLayer.classify(error)
        }
        let info = info(slot, access)
        let layerKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: shared, salt: parts.salt, info: info, outputByteCount: 32)
        guard var plain = try? ChaChaPoly.open(parts.box, using: layerKey, authenticating: info) else {
            throw EnclaveError.failed("camada pos-quantica")
        }
        return SecureBytes.consuming(&plain)
    }

    /// A recusa de autenticacao (o rosto cancelado ou nao reconhecido) e "nao desta vez", como no ECIES; o resto e falha.
    static func classify(_ error: Error) -> EnclaveError {
        let nsError = error as NSError
        #if canImport(Security) && canImport(LocalAuthentication)
        if nsError.domain == LAErrorDomain || nsError.code == Int(errSecUserCanceled) || nsError.code == Int(errSecAuthFailed) {
            return .cancelled
        }
        #endif
        return .failed("camada pos-quantica")
    }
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
    /// A P-256 do slot do PIN aceitou a senha e a camada pos-quantica por dentro nao abriu: o PIN esta certo. Nunca conta
    /// tentativa nem apaga (revisoes do cofre pos-quantico de 06/12/2026).
    case pinProven
    /// O embrulho e de uma versao mais nova do app (o marcador do hibrido com uma versao que esta nao conhece). Nada foi
    /// conferido: a tentativa volta. Diferente de um embrulho estragado (`failed`).
    case newerFormat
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
    /// A ML-KEM da camada pos-quantica (docs/cofre-pos-quantico.md): a do SE deste aparelho, so com o iOS 26 e se ela abrir o
    /// que fecha (`systemPostQuantum`). Nil: os embrulhos saem so em ECIES, como antes, e nada migra.
    private let injectedPostQuantum: (any PostQuantumKEM)?
    private let usesSystemPostQuantum: Bool

    public init() {
        keychain = SystemEnclaveKeychain()
        tagPrefix = Self.tagPrefix
        injectedPostQuantum = nil
        usesSystemPostQuantum = true
    }

    /// So para os testes: o duble do chaveiro no lugar do sistema e, se quiser, uma ML-KEM (o duble em software ou a do SE).
    init(keychain: any EnclaveKeychain, postQuantum: (any PostQuantumKEM)? = nil) {
        self.keychain = keychain
        tagPrefix = Self.tagPrefix
        injectedPostQuantum = postQuantum
        usesSystemPostQuantum = false
    }

    /// A ML-KEM que abre: a do SE sempre que o aparelho a tem. Nunca depende do teste de `sealingPostQuantum`: um processo
    /// que acordou com o iPhone bloqueado (o SE nao cria chave nenhuma, visto neste Mac em 06/12/2026, AKS -536870174) ainda
    /// abre o que ja e hibrido quando o dono desbloquear.
    var postQuantum: (any PostQuantumKEM)? { usesSystemPostQuantum ? Self.systemPostQuantum : injectedPostQuantum }
    /// A ML-KEM que fecha: a do SE so depois de ela devolver o segredo que encapsulou (`systemPostQuantumPassed`).
    var sealingPostQuantum: (any PostQuantumKEM)? { usesSystemPostQuantum ? Self.systemPostQuantumPassed : injectedPostQuantum }

    static let systemPostQuantum: (any PostQuantumKEM)? = {
        guard #available(iOS 26.0, macOS 26.0, *), SecureEnclave.isAvailable else { return nil }
        return EnclaveMLKEM()
    }()

    private static let selfTestLock = NSLock()
    nonisolated(unsafe) private static var selfTestPassed = false
    nonisolated(unsafe) private static var selfTestFailedAt: TimeInterval?

    /// A ML-KEM do SE, se ela abriu o que fechou numa chave temporaria (so na memoria). O sucesso fica guardado; a falha (o
    /// aparelho bloqueado, por exemplo), so por um minuto, e e tentada de novo depois: dentro de uma mesma operacao do cofre a
    /// resposta nao muda (o cabecalho do Super Security diz o formato antes do embrulho). Sem o teste, nada vai para o formato
    /// novo: um chip que criasse a chave e nao a abrisse travaria cada migracao na conferencia, a cada desbloqueio.
    static var systemPostQuantumPassed: (any PostQuantumKEM)? {
        guard let kem = systemPostQuantum else { return nil }
        selfTestLock.lock(); defer { selfTestLock.unlock() }
        if selfTestPassed { return kem }
        let now = ProcessInfo.processInfo.systemUptime
        if let failed = selfTestFailedAt, now - failed < 60 { return nil }
        guard let made = try? kem.encapsulateToNewKey(access: .usage),
              let back = try? kem.decapsulate(made.encapsulated, keyData: made.keyData, access: .usage, context: nil),
              Self.sameKey(made.shared, back)
        else {
            selfTestFailedAt = now
            return nil
        }
        selfTestPassed = true
        return kem
    }

    /// Os dois segredos, em tempo constante e sem copia: nenhum `Array` solto com o segredo na memoria.
    static func sameKey(_ a: SymmetricKey, _ b: SymmetricKey) -> Bool {
        a.withUnsafeBytes { x in
            b.withUnsafeBytes { y in
                guard x.count == y.count else { return false }
                var diff: UInt8 = 0
                for i in 0..<x.count { diff |= x[i] ^ y[i] }
                return diff == 0
            }
        }
    }

    public func upgradesWraps(_ slot: WrapSlot) -> Bool { HybridWrap.slots.contains(slot) && sealingPostQuantum != nil }

    /// A chave ML-KEM de cada embrulho e a `dataRepresentation` do Secure Enclave, guardada dentro dele: o teste de
    /// `systemPostQuantumPassed` abre na mesma chamada o que fechou, e nao diz se ela reabre depois de reiniciar.
    public var postQuantumNeedsBootProof: Bool { true }

    /// So a camada de dentro, com a mesma ML-KEM e o mesmo acesso (`.usage`) dos slots do PIN e do miolo do Super Security.
    public func sealPostQuantumCanary(_ secret: SecureBytes) throws -> Data {
        guard let kem = sealingPostQuantum else { throw EnclaveError.unavailable }
        let layer = try PostQuantumLayer.seal(secret, slot: Self.canarySlot, kem: kem)
        defer { layer.wipe() }
        return layer.withUnsafeBytes { Data($0) }
    }

    /// Pelo mesmo caminho do slot do PIN depois da P-256 (`decryptPIN` -> `openLayer`, sem contexto): nenhuma interface.
    public func openPostQuantumCanary(_ blob: Data) throws -> SecureBytes {
        guard let kem = postQuantum else { throw EnclaveError.unavailable }
        let layer = SecureBytes(capacity: max(blob.count, 1))
        blob.withUnsafeBytes { layer.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
        defer { layer.wipe() }
        return try PostQuantumLayer.open(layer, slot: Self.canarySlot, kem: kem, context: nil)
    }

    /// O slot que da o acesso e o rotulo da camada do canario: o do PIN (`HybridWrap.access(for:)` = `.usage`).
    static let canarySlot = WrapSlot.pin

    /// O embrulho de um slot. `postQuantum` nil: hibrido nos slots de `HybridWrap.slots` quando ha a ML-KEM, ECIES puro no
    /// resto. Verdadeiro: hibrido, e sem a ML-KEM agora, `unavailable` (nunca cai para o ECIES). Falso: o ECIES de antes.
    private func seal(_ secret: SecureBytes, slot: WrapSlot, with key: SecKey, postQuantum: Bool? = nil) throws -> Data {
        guard HybridWrap.slots.contains(slot) else {
            if postQuantum == true { throw EnclaveError.unavailable }
            return try encrypt(secret, with: key)
        }
        let kem: (any PostQuantumKEM)?
        switch postQuantum {
        case nil: kem = sealingPostQuantum
        case true?:
            guard let ready = sealingPostQuantum else { throw EnclaveError.unavailable }
            kem = ready
        case false?: kem = nil
        }
        guard let kem else { return try encrypt(secret, with: key) }
        let layer = try PostQuantumLayer.seal(secret, slot: slot, kem: kem)
        defer { layer.wipe() }
        return HybridWrap.framed(try encrypt(layer, with: key))
    }

    /// A camada de dentro, ja fora do ECIES. Sem a ML-KEM aqui, o embrulho nao abre (nunca vira outro erro).
    private func openLayer(_ layer: SecureBytes, slot: WrapSlot, context: LAContext?) throws -> SecureBytes {
        guard HybridWrap.slots.contains(slot), let kem = postQuantum else { throw EnclaveError.failed("camada pos-quantica") }
        return try PostQuantumLayer.open(layer, slot: slot, kem: kem, context: context)
    }

    #if DEBUG
    /// So o experimento do aparelho: as mesmas funcoes do cofre, sobre o sistema de verdade, em etiquetas que comecam com o
    /// prefixo do experimento e nunca com a de uma chave do cofre (`app.escalibur.wallet.<slot>`).
    init(experimentPrefix: String) {
        precondition(experimentPrefix.hasPrefix(EnclaveSpike.prefix + "."), "so etiquetas do experimento")
        keychain = SystemEnclaveKeychain()
        tagPrefix = experimentPrefix
        injectedPostQuantum = nil
        usesSystemPostQuantum = false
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
        try wrap(secret, slot: slot, plan: nil)
    }

    public func wrap(_ secret: SecureBytes, slot: WrapSlot, reason: String, postQuantum: Bool) throws -> Data {
        try wrap(secret, slot: slot, plan: postQuantum)
    }

    private func wrap(_ secret: SecureBytes, slot: WrapSlot, plan: Bool?) throws -> Data {
        // A kand.qualquer so embrulha o miolo, o ECIES da kand.pin, bem maior que a RK: um
        // segredo do tamanho dela nunca passa por aqui.
        if slot == .hardenedBiometryAny, secret.count <= 32 { throw EnclaveError.failed("kand.qualquer so embrulha o miolo") }
        // Nos slots do PIN, so com a senha (o de baixo). Aqui, nenhuma interface do sistema.
        guard !slot.usesPassword else { throw EnclaveError.failed("o slot do PIN embrulha com a senha") }
        let context = Self.context(for: slot)
        defer { context.invalidate() }
        return try seal(secret, slot: slot, with: privateKey(slot, context: context), postQuantum: plan)
    }

    public func wrap(_ secret: SecureBytes, slot: WrapSlot, password: Data) throws -> Data {
        try wrap(secret, slot: slot, label: nil, password: password)
    }

    /// Sem rotulo, so com uma chave na etiqueta: com mais de uma nao se sabe qual e a do cofre, e embrulhar para a errada
    /// faria um registro que o PIN certo nao abre.
    public func wrap(_ secret: SecureBytes, slot: WrapSlot, label: Data?, password: Data) throws -> Data {
        try wrap(secret, slot: slot, label: label, password: password, plan: nil)
    }

    public func wrap(_ secret: SecureBytes, slot: WrapSlot, label: Data?, password: Data, postQuantum: Bool) throws -> Data {
        try wrap(secret, slot: slot, label: label, password: password, plan: postQuantum)
    }

    private func wrap(_ secret: SecureBytes, slot: WrapSlot, label: Data?, password: Data, plan: Bool?) throws -> Data {
        guard slot.usesPassword else { throw EnclaveError.failed("senha so nos slots do PIN") }
        guard password != Self.deletionCredential else { throw EnclaveError.failed("credencial") }
        let context = try Self.context(for: slot, password: password)
        defer { Self.release(context) }
        let keys = try pinKeys(slot, label: label, context: context)
        guard keys.count == 1 else { throw EnclaveError.failed("mais de uma chave na etiqueta") }
        return try seal(secret, slot: slot, with: keys[0].key, postQuantum: plan)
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
        // A vigia pode ser hibrida (o rk.bio.novo conferido no proximo rosto): a camada de dentro no mesmo contexto, mudo.
        guard let parts = try? HybridWrap.split(watch) else { return (opened, .unknown) }
        var error: Unmanaged<CFError>?
        guard let plain = SecKeyCreateDecryptedData(key, Self.algorithm, parts.body as CFData, &error) else {
            _ = error?.takeRetainedValue()
            return (opened, .unknown)
        }
        let outer = SecureBytes.consuming(plain)
        guard parts.hybrid else { return (opened, .opened(outer)) }
        defer { outer.wipe() }
        guard let inner = try? openLayer(outer, slot: watchSlot, context: context) else { return (opened, .unknown) }
        return (opened, .opened(inner))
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
        let (body, hybrid) = try HybridWrap.split(blob)
        let key: SecKey
        do {
            key = try privateKey(slot, context: context)
        } catch {
            throw EnclaveError.keyMissing
        }
        var error: Unmanaged<CFError>?
        guard let plain = SecKeyCreateDecryptedData(key, Self.algorithm, body as CFData, &error) else {
            let nsError = (error?.takeRetainedValue() as Error?).map { $0 as NSError }
            // Qualquer recusa da autenticacao (cancelar, ligacao chegando, bloqueio por
            // tentativas, rosto nao reconhecido) e "nao desta vez", nao "a biometria
            // mudou". Quem decide se o cadastro mudou e o RootKeyVault, pelo estado.
            if nsError?.domain == LAErrorDomain || nsError?.code == Int(errSecUserCanceled) || nsError?.code == Int(errSecAuthFailed) {
                throw EnclaveError.cancelled
            }
            throw EnclaveError.failed("desembrulho")
        }
        let outer = SecureBytes.consuming(plain)
        guard hybrid else { return outer }
        defer { outer.wipe() }
        // A chave do rosto: o contexto que acabou de passar pelo Face ID abre tambem a ML-KEM (`.biometryCurrentSet`), sem
        // interface. Se ela pedisse outro rosto, falha aqui, limpa: nunca dois Face ID numa abertura. O rosto ja foi aceito pela
        // P-256: a falha da camada de dentro nunca e "rosto recusado" (que a migracao nao conta), e sim `failed`.
        context.interactionNotAllowed = true
        do {
            return try openLayer(outer, slot: slot, context: context)
        } catch {
            throw EnclaveError.failed("camada pos-quantica")
        }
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

    /// As flags da chave ML-KEM de cada embrulho hibrido. Nunca `.applicationPassword` (a do SE nao abre com ela, medido no Mac
    /// em 06/12/2026): a senha do PIN fica na P-256 de fora. A do rosto segue o cadastro, como a `kbio`.
    static func postQuantumFlags(_ access: HybridWrap.Access) -> SecAccessControlCreateFlags {
        switch access {
        case .usage: return [.privateKeyUsage]
        case .biometry: return [.privateKeyUsage, .biometryCurrentSet]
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
                return PINUnwrap(secret: try decryptPIN(blob, slot: slot, with: candidate.key), label: candidate.label, candidates: keys.count)
            } catch EnclaveError.wrongPassword {
                outcomes.append(.refused)
            } catch EnclaveError.pinProven {
                // Esta chave aceitou a senha e o ECIES dela abriu: e a do embrulho, e nenhuma outra abriria. Decide.
                outcomes.append(.proven)
                break
            } catch EnclaveError.newerFormat {
                // O embrulho e de uma versao mais nova: nenhuma candidata o le.
                throw EnclaveError.newerFormat
            } catch {
                outcomes.append(.failed)
            }
        }
        throw Self.verdict(outcomes, total: keys.count)
    }

    /// O que uma candidata que nao abriu respondeu: recusou a senha (o SE a avaliou), aceitou a senha e a camada de dentro
    /// nao abriu, ou falhou por outro motivo.
    enum CandidateOutcome: Equatable { case refused, proven, failed }

    /// O erro quando nenhuma candidata abriu:
    /// - mais chaves que o limite e nenhuma recusou: `notEvaluated` (a do cofre pode estar entre as que ficaram de fora, e nada
    ///   foi conferido; o cofre devolve a tentativa);
    /// - alguma recusou a senha e outra falhou por outro motivo: `failed`. Com a sobra recusando, a que falhou pode ser a do
    ///   cofre, com o PIN certo e um erro passageiro: nao se conclui PIN errado, e o apagar apos N nunca dispara por isso. A
    ///   tentativa conta (lado fechado): uma candidata avaliou a senha, e devolver daria ao ladrao chutes de graca com uma
    ///   sobra plantada ao lado de uma chave que falha (rodada 2, revisao 1, B6; revisao 3, BAIXO-3);
    /// - so recusas: `wrongPassword` (conta, e e o PIN errado de sempre);
    /// - o resto: `failed` (conta, nunca e PIN errado).
    /// - antes de tudo, uma candidata que aceitou a senha: `pinProven` (o PIN esta certo; nunca conta).
    static func verdict(_ outcomes: [CandidateOutcome], total: Int) -> EnclaveError {
        if outcomes.contains(.proven) { return .pinProven }
        let refused = outcomes.contains(.refused)
        if total > maxCandidates, !refused { return .notEvaluated }
        if total > maxCandidates { return .failed("chaves demais na etiqueta") }
        if refused, outcomes.contains(.failed) { return .failed("desembrulho") }
        if refused { return .wrongPassword }
        return .failed("desembrulho")
    }

    /// O desembrulho de um slot do PIN, nos dois formatos. A camada pos-quantica so e aberta depois de a P-256 de fora aceitar a
    /// senha: dali em diante, nenhum erro e PIN errado. `pinProven`: o PIN esta certo, e o cofre devolve a tentativa.
    func decryptPIN(_ blob: Data, slot: WrapSlot, with key: SecKey) throws -> SecureBytes {
        let (body, hybrid) = try HybridWrap.split(blob)
        let outer = try Self.decryptPIN(body, with: key)
        guard hybrid else { return outer }
        defer { outer.wipe() }
        do {
            return try openLayer(outer, slot: slot, context: nil)
        } catch {
            throw EnclaveError.pinProven
        }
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

/// A ML-KEM-1024 do Secure Enclave (iOS 26). A chave nasce para um embrulho so e nunca vai para o chaveiro: a
/// `dataRepresentation` (a chave cifrada pelo SE deste aparelho) fica dentro do proprio embrulho. Medido no Mac em 06/12/2026:
/// criar, 30 ms; carregar e abrir, 5 ms; `dataRepresentation` de 1921 bytes; a representacao adulterada e recusada pelo SE.
@available(iOS 26.0, macOS 26.0, *)
struct EnclaveMLKEM: PostQuantumKEM {
    func encapsulateToNewKey(access: HybridWrap.Access) throws -> (keyData: Data, encapsulated: Data, shared: SymmetricKey) {
        var error: Unmanaged<CFError>?
        guard let control = SecAccessControlCreateWithFlags(nil, KeychainStore.accessibility, SecureEnclaveWrapper.postQuantumFlags(access), &error) else {
            _ = error?.takeRetainedValue()
            throw EnclaveError.failed("controle de acesso")
        }
        do {
            let key = try SecureEnclave.MLKEM1024.PrivateKey(accessControl: control)
            let result = try key.publicKey.encapsulate()
            return (key.dataRepresentation, result.encapsulated, result.sharedSecret)
        } catch {
            throw EnclaveError.unavailable
        }
    }

    func decapsulate(_ encapsulated: Data, keyData: Data, access: HybridWrap.Access, context: LAContext?) throws -> SymmetricKey {
        let key = try SecureEnclave.MLKEM1024.PrivateKey(dataRepresentation: keyData, authenticationContext: context)
        return try key.decapsulate(encapsulated)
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
