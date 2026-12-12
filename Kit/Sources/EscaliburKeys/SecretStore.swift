import EscaliburCore
import Foundation
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
#if canImport(Security)
import Security
#endif

/// Onde os itens da carteira moram. Um protocolo para os testes poderem trocar o
/// chaveiro por memoria; em producao existe uma implementacao so, `KeychainStore`.
public protocol SecretStore: Sendable {
    func read(_ account: String, context: LAContext?) throws -> Data?
    func add(_ data: Data, account: String, protection: ItemProtection, context: LAContext?) throws
    func update(_ data: Data, account: String) throws
    func delete(_ account: String) throws
    func deleteAll() throws
    func exists(_ account: String) -> Bool
    /// Existe, nao existe, ou o chaveiro nao conseguiu dizer. "Nao sei" nunca pode ser
    /// tratado como "nao existe": isso levaria a um cadastro que apaga a chave antiga.
    func probe(_ account: String) -> ItemState
    /// Um contexto que carrega a senha de aplicativo para a proxima operacao, sem
    /// nenhuma interface (`interactionNotAllowed`).
    func applicationPasswordContext(_ password: SecureBytes) throws -> LAContext?
    /// As contas guardadas com este prefixo, sem ler o conteudo e sem nenhuma interface. O chaveiro que
    /// nao conseguiu listar lanca erro: "falhou" nunca vira "vazio". Quem nao sabe listar (o Android,
    /// que nao usa a listagem) devolve nada.
    func accounts(prefix: String) throws -> [String]
    /// O armazenamento cifra os itens com uma chave propria, que a troca da RK tambem troca (no Android, a AES do Keystore dos
    /// arquivos `.item`). No iPhone, o chaveiro: falso.
    var rotatesStorageKey: Bool { get }
    /// Troca a chave do armazenamento: a nova nasce, cada item de `accounts` e recifrado e conferido, e so com todo item do
    /// armazenamento na nova a de antes sai. A queda em qualquer ponto deixa cada item legivel por uma das duas, e chamar de
    /// novo termina.
    func rotateStorageKey(accounts: [String]) throws
}

public extension SecretStore {
    func accounts(prefix: String) throws -> [String] { [] }
    var rotatesStorageKey: Bool { false }
    func rotateStorageKey(accounts: [String]) throws {}
}

public enum ItemState: Sendable, Equatable { case present, absent, unknown }

/// A protecao de cada item. So existem estas duas, e as duas sao
/// `WhenPasscodeSetThisDeviceOnly`: o item some se o dono tirar o codigo do iPhone,
/// nunca sincroniza, nunca vai para backup, e nunca abre em outro aparelho.
///
/// Proibidos no projeto inteiro, por verificar.sh: `.userPresence`, `.devicePasscode`,
/// `.biometryAny`, `AfterFirstUnlock` e `Always`. Quem viu o codigo do iPhone passa
/// por `.userPresence`; com `.biometryAny` o ladrao cadastra o proprio rosto.
public enum ItemProtection: Sendable {
    /// Item comum, legivel com o aparelho desbloqueado.
    case standard
    /// Item que o proprio chaveiro so devolve com a senha de aplicativo certa
    /// (`kSecAccessControlApplicationPassword`). E o que prende o PIN ao aparelho:
    /// nao existe verificador de PIN gravado em lugar nenhum; o chaveiro recusa.
    case applicationPassword
}

public enum StoreError: Error, Equatable, Sendable {
    /// O chaveiro recusou a senha de aplicativo: PIN errado.
    case authenticationFailed
    /// O chaveiro pediria interface. Pode ser a senha de aplicativo recusada (ha iOS que responde
    /// assim) ou o chaveiro trancado com o iPhone travado: quem le decide qual (B7).
    case interactionNotAllowed
    /// O aparelho nao tem codigo configurado.
    case passcodeNotSet
    case unexpected(OSStatus)
}

#if canImport(Security)
/// O chaveiro do iOS, com os atributos exatos de docs/seguranca.md §2.3.
public final class KeychainStore: SecretStore, @unchecked Sendable {
    public static let service = "app.escalibur.wallet"

    /// O servico dos itens: o do cofre, sempre, fora do experimento do aparelho (so DEBUG, servico proprio).
    private let service: String

    public init() { service = Self.service }

    #if DEBUG
    /// So o experimento do aparelho: as mesmas funcoes do chaveiro, num servico que nunca e o do cofre.
    init(experimentService: String) {
        precondition(experimentService != Self.service, "nunca o servico do cofre")
        service = experimentService
    }
    #endif

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse!,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue!,
        ]
    }

    /// Sem `context`, a leitura vai com um contexto mudo: um item protegido lido sem a credencial
    /// falha com `interactionNotAllowed`, em vez de o iOS abrir um alerta pedindo senha.
    public func read(_ account: String, context: LAContext?) throws -> Data? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let used = context ?? Self.muteContext()
        query[kSecUseAuthenticationContext as String] = used
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        release(used)
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        case errSecAuthFailed, errSecUserCanceled: throw StoreError.authenticationFailed
        case errSecInteractionNotAllowed: throw StoreError.interactionNotAllowed
        default: throw StoreError.unexpected(status)
        }
    }

    public func add(_ data: Data, account: String, protection: ItemProtection, context: LAContext?) throws {
        var query = baseQuery(account)
        query[kSecValueData as String] = data
        switch protection {
        case .standard:
            query[kSecAttrAccessible as String] = Self.accessibility
        case .applicationPassword:
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(nil, Self.accessibility, [.applicationPassword], &error) else {
                throw StoreError.unexpected(errSecParam)
            }
            query[kSecAttrAccessControl as String] = access
        }
        if let context { query[kSecUseAuthenticationContext as String] = context }
        let status = SecItemAdd(query as CFDictionary, nil)
        release(context)
        switch status {
        case errSecSuccess: return
        case errSecDecode, errSecNotAvailable: throw StoreError.passcodeNotSet
        default: throw StoreError.unexpected(status)
        }
    }

    /// Altera no lugar. O contador de tentativas usa isto e nunca apagar e recriar:
    /// um `SecItemAdd` que falha depois de um `SecItemDelete` (disco cheio) zerava o
    /// atraso no Escalibur. Aqui, se a gravacao falha, a tentativa nao e avaliada.
    /// Com contexto mudo: nenhuma alteracao abre alerta do sistema.
    public func update(_ data: Data, account: String) throws {
        let attributes = [kSecValueData as String: data]
        var query = baseQuery(account)
        let context = Self.muteContext()
        defer { context.invalidate() }
        query[kSecUseAuthenticationContext as String] = context
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        guard status == errSecSuccess else { throw StoreError.unexpected(status) }
    }

    /// Com o contexto de apagar (mudo, com a credencial so de apagar): nenhuma exclusao abre alerta do sistema. E por aqui que
    /// sai o `rk.pin`, com senha de aplicativo (troca de PIN, apagar tudo): sem credencial nenhuma, o iOS certamente pediria a
    /// senha (revisao 3, MEDIO-2); com a credencial so de apagar, talvez apague. Num item comum, ela nao muda nada. Se o iOS
    /// ainda recusar, a exclusao falha com erro e quem chama trata como falha de armazenamento.
    public func delete(_ account: String) throws {
        var query = baseQuery(account)
        let context = Self.deletionContext()
        defer { release(context) }
        query[kSecUseAuthenticationContext as String] = context
        let status = SecItemDelete(query as CFDictionary)
        switch status {
        case errSecSuccess, errSecItemNotFound: return
        case errSecInteractionNotAllowed: throw StoreError.interactionNotAllowed
        default: throw StoreError.unexpected(status)
        }
    }

    /// Um contexto que nunca mostra interface: o que pedir autenticacao falha em vez de abrir alerta.
    static func muteContext() -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }

    /// O de apagar um item: mudo, e com a credencial so de apagar do `SecureEnclaveWrapper` (nao e a senha de item nenhum;
    /// apagar nao abre nada), para o item com senha de aplicativo nao pedir interface. Se o `LAContext` recusar a credencial,
    /// o contexto continua mudo e sem ela: a exclusao de um item com senha falha com erro, nunca com alerta.
    static func deletionContext() -> LAContext {
        let context = muteContext()
        guard context.setCredential(SecureEnclaveWrapper.deletionCredential, type: .applicationPassword) else {
            context.invalidate()
            return muteContext()
        }
        return context
    }

    #if DEBUG
    /// O LocalAuthentication aceita a credencial so de apagar? Para o diagnostico do experimento: a mesma chamada do
    /// `deletionContext`.
    static func deletionCredentialAccepted() -> Bool {
        let context = muteContext()
        defer { context.invalidate() }
        let accepted = context.setCredential(SecureEnclaveWrapper.deletionCredential, type: .applicationPassword)
        context.setCredential(nil, type: .applicationPassword)
        return accepted
    }
    #endif

    /// Pega o servico inteiro. Ia sem contexto nenhum, e um item com senha de aplicativo no meio podia abrir o alerta "Enter
    /// Password for Escalibur". So e chamado sem item com senha no servico: no apagar tudo, depois de o `rk.pin` e o
    /// `rk.pin.novo` sairem um a um e serem conferidos (`RootKeyVault.wipeAllLocked`); no cadastro, onde eles nao existem. Por
    /// isso o contexto mudo e sem credencial (revisao 2, B2): no securityd o lote e uma transacao so, e uma credencial errada
    /// diante de um item com senha podia desfazer o lote inteiro, contador de tentativas inclusive. Sobrou algo que a listagem
    /// ve (o lote falhou, ou nao levou tudo): sai um a um. O que ainda ficar e erro.
    public func deleteAll() throws {
        let context = Self.muteContext()
        defer { context.invalidate() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue!,
            kSecUseAuthenticationContext as String: context,
        ]
        let status = SecItemDelete(query as CFDictionary)
        let batchDone = status == errSecSuccess || status == errSecItemNotFound
        let left: [String]
        do { left = try accounts(prefix: "") } catch {
            // A listagem nao respondeu: vale o lote, como antes.
            if batchDone { return }
            throw StoreError.unexpected(status)
        }
        guard !left.isEmpty else { return }
        for account in left { try? delete(account) }
        guard (try? accounts(prefix: ""))?.isEmpty == true else { throw StoreError.unexpected(batchDone ? errSecIO : status) }
    }

    public func exists(_ account: String) -> Bool { probe(account) == .present }

    /// So os atributos, sem o conteudo e sem nenhuma interface. A listagem pega o servico inteiro, e
    /// nele mora o `rk.pin`, com senha de aplicativo: sem contexto, o iOS podia abrir o alerta "Enter
    /// Password for Escalibur" ao listar (revisao de 26/11/2026). Por isso, contexto mudo, como o
    /// `probe`. Se o iOS recusar a busca inteira por causa do item protegido (em vez de pular so ele),
    /// a segunda tentativa pede ao chaveiro que pule os itens que pediriam autenticacao
    /// (`kSecUseAuthenticationUISkip`): o `rk.pin` nunca tem o prefixo pedido, entao a lista fica a
    /// mesma. Se a segunda tambem falhar, e erro, nunca lista vazia.
    public func accounts(prefix: String) throws -> [String] {
        try listing(prefix: prefix).accounts
    }

    /// Qual caminho da listagem respondeu.
    public enum ListingPath: String, Sendable { case muteContext, skipProtected }

    func listing(prefix: String) throws -> (accounts: [String], path: ListingPath) {
        var query = listQuery()
        let context = LAContext()
        context.interactionNotAllowed = true
        defer { context.invalidate() }
        query[kSecUseAuthenticationContext as String] = context
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if let accounts = try Self.listed(status: status, result: result, prefix: prefix) { return (accounts, .muteContext) }
        // A busca inteira foi recusada pelo item protegido: de novo, pulando os itens que pediriam
        // autenticacao. Nenhuma interface: e o que o "Skip" garante.
        var skipping = listQuery()
        skipping[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUISkip
        var skipped: AnyObject?
        let second = SecItemCopyMatching(skipping as CFDictionary, &skipped)
        guard let accounts = try Self.listed(status: second, result: skipped, prefix: prefix) else {
            throw StoreError.interactionNotAllowed
        }
        return (accounts, .skipProtected)
    }

    private func listQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse!,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue!,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: kCFBooleanTrue!,
        ]
    }

    /// O que uma resposta da listagem quer dizer. Achou: as contas com o prefixo. Nada guardado: lista
    /// vazia, de verdade. Recusada por pedir interface: nil (quem chama tenta pulando o protegido).
    /// Qualquer outra coisa, inclusive sucesso com uma resposta que nao e lista: erro.
    static func listed(status: OSStatus, result: AnyObject?, prefix: String) throws -> [String]? {
        switch status {
        case errSecSuccess:
            guard let items = result as? [[String: Any]] else { throw StoreError.unexpected(errSecDecode) }
            return items.compactMap { $0[kSecAttrAccount as String] as? String }.filter { $0.hasPrefix(prefix) }
        case errSecItemNotFound:
            return []
        case errSecInteractionNotAllowed, errSecAuthFailed:
            return nil
        default:
            throw StoreError.unexpected(status)
        }
    }

    #if DEBUG
    /// O que o teste no aparelho mostra: so contagens e o codigo do chaveiro, nunca nome de conta nem conteudo.
    public struct ListingDiagnosis: Sendable {
        /// Quantos itens o servico devolveu (nil se a listagem falhou).
        public let items: Int?
        /// Quantos sao registros de carteira (`seed.*`): as carteiras guardadas neste cofre.
        public let wallets: Int?
        public let status: OSStatus
        /// Na listagem nova, o caminho que respondeu.
        public let path: ListingPath?
    }

    /// So para o teste no aparelho (`-teste-listagem-cofre`): a listagem como era ate 26/11/2026, sem
    /// contexto mudo, para ver se e ela que abre o alerta "Enter Password for Escalibur".
    public func diagnosticLegacyListing() -> ListingDiagnosis {
        var result: AnyObject?
        let status = SecItemCopyMatching(listQuery() as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            return ListingDiagnosis(items: status == errSecItemNotFound ? 0 : nil, wallets: status == errSecItemNotFound ? 0 : nil,
                                    status: status, path: nil)
        }
        let accounts = items.compactMap { $0[kSecAttrAccount as String] as? String }
        return ListingDiagnosis(items: accounts.count, wallets: accounts.filter { $0.hasPrefix("seed.") }.count, status: status, path: nil)
    }

    /// So para o teste no aparelho (`-teste-listagem-cofre-nova`): a listagem nova, com o caminho que respondeu.
    public func diagnosticListing() -> ListingDiagnosis {
        do {
            let all = try listing(prefix: "")
            return ListingDiagnosis(items: all.accounts.count, wallets: all.accounts.filter { $0.hasPrefix("seed.") }.count,
                                    status: errSecSuccess, path: all.path)
        } catch StoreError.unexpected(let status) {
            return ListingDiagnosis(items: nil, wallets: nil, status: status, path: nil)
        } catch {
            return ListingDiagnosis(items: nil, wallets: nil, status: errSecInteractionNotAllowed, path: nil)
        }
    }
    #endif

    public func probe(_ account: String) -> ItemState {
        var query = baseQuery(account)
        query[kSecReturnAttributes as String] = kCFBooleanTrue
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        context.invalidate()
        switch status {
        case errSecSuccess, errSecInteractionNotAllowed, errSecAuthFailed: return .present
        case errSecItemNotFound: return .absent
        default: return .unknown
        }
    }

    /// O contexto e usado numa chamada so e invalidado logo depois (ver `read` e
    /// `add`), para a senha de aplicativo nao ficar retida num objeto vivo.
    public func applicationPasswordContext(_ password: SecureBytes) throws -> LAContext? {
        let context = LAContext()
        context.interactionNotAllowed = true
        let ok = password.withUnsafeData { context.setCredential($0, type: .applicationPassword) }
        guard ok else {
            #if targetEnvironment(simulator)
            // O simulador recusa a credencial e grava o item sem senha de aplicativo.
            // La, quem recusa o PIN errado e so a camada interna do RootKeyVault.
            context.invalidate()
            return nil
            #else
            context.invalidate()
            throw StoreError.unexpected(errSecParam)
            #endif
        }
        return context
    }

    private func release(_ context: LAContext?) {
        guard let context else { return }
        context.setCredential(nil, type: .applicationPassword)
        context.invalidate()
    }

    /// No aparelho, `WhenPasscodeSetThisDeviceOnly`. O simulador nao tem codigo de
    /// aparelho e recusa essa classe; so nele, e so em compilacao para simulador,
    /// a classe cai para `WhenUnlockedThisDeviceOnly`. verificar.sh confere que esta
    /// e a unica excecao e que ela esta atras de `targetEnvironment(simulator)`.
    static var accessibility: CFString {
        #if targetEnvironment(simulator)
        return kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #else
        return kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        #endif
    }
}
#endif
