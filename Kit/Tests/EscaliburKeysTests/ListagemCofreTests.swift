import Foundation
import Testing
@testable import EscaliburCore
@testable import EscaliburChains
@testable import EscaliburKeys
#if canImport(Security)
import Security
#endif

private func secure(_ text: String) -> SecureBytes {
    let bytes = SecureBytes(capacity: max(text.utf8.count, 1))
    bytes.replaceAll(with: Array(text.utf8))
    return bytes
}

private let fastKDF = KDFParameters(memoryKiB: 64 * 1024, passes: 2, lanes: 1)

/// A listagem do cofre sem interface (o alerta "Enter Password for Escalibur", revisao de 26/11/2026): "falhou" nunca
/// vira "vazio".
@Suite("Cofre: listagem sem alerta, falhou nao e vazio")
struct ListagemCofreTests {
    #if canImport(Security)
    @Test("Chaveiro: achou filtra pelo prefixo; nada guardado e vazio; pedir interface manda pular o protegido; o resto e erro")
    func respostasDaListagem() throws {
        let itens: [[String: Any]] = [
            [kSecAttrAccount as String: "seed.A"], [kSecAttrAccount as String: "rk.pin"], [kSecAttrAccount as String: "seed.B"],
            [kSecAttrAccount as String: "cold.x"],
        ]
        #expect(try KeychainStore.listed(status: errSecSuccess, result: itens as AnyObject, prefix: "seed.") == ["seed.A", "seed.B"])
        #expect(try KeychainStore.listed(status: errSecSuccess, result: itens as AnyObject, prefix: "cold.") == ["cold.x"])
        #expect(try KeychainStore.listed(status: errSecItemNotFound, result: nil, prefix: "seed.") == [])
        // O iOS recusou a busca inteira por causa do item com senha de aplicativo: nem lista nem vazio.
        #expect(try KeychainStore.listed(status: errSecInteractionNotAllowed, result: nil, prefix: "seed.") == nil)
        #expect(try KeychainStore.listed(status: errSecAuthFailed, result: nil, prefix: "seed.") == nil)
        // Sucesso com uma resposta que nao e lista, ou qualquer outro codigo: erro.
        #expect(throws: StoreError.unexpected(errSecDecode)) { try KeychainStore.listed(status: errSecSuccess, result: nil, prefix: "seed.") }
        #expect(throws: StoreError.unexpected(errSecNotAvailable)) {
            try KeychainStore.listed(status: errSecNotAvailable, result: nil, prefix: "seed.")
        }
    }

    @Test("Chaveiro: o contexto padrao de leitura sem credencial, de alteracao e de exclusao nunca mostra interface")
    func contextoMudo() {
        let context = KeychainStore.muteContext()
        #expect(context.interactionNotAllowed)
        context.invalidate()
    }
    #endif

    @Test("Cofre da carteira: listagem que falhou e erro, nao lista vazia")
    func falhouNaoEVazio() throws {
        let store = MemoryStore()
        let vault = WalletVault(store: store)
        #expect(try vault.storedWalletIDs() == [])
        store.failListing = true
        #expect(throws: StoreError.interactionNotAllowed) { try vault.storedWalletIDs() }
    }

    @Test("PIN criado e zero carteiras: a listagem acha nada (vazio de verdade) e o rk.pin nunca entra")
    func pinSemCarteira() throws {
        let store = MemoryStore()
        let root = RootKeyVault(store: store, wrapper: SoftwareWrapper(), pinParameters: fastKDF)
        _ = try root.setUp(pin: secure("482916"))
        #expect(store.protection("rk.pin") == .applicationPassword)
        let vault = WalletVault(store: store)
        #expect(try vault.storedWalletIDs() == [])
        #expect(try store.accounts(prefix: "seed.").isEmpty)
        // O PIN continua abrindo depois da listagem: nada foi lido nem gasto.
        _ = try root.unlock(pin: secure("482916"))
    }

    // MARK: Varredura dos registros sem carteira, uma vez por versao

    @Test("Varredura: com a marca desta versao, nada e lido; listagem que falhou nao marca; PIN e zero carteiras marca")
    func marcaDaVarredura() throws {
        let store = MemoryStore()
        let root = RootKeyVault(store: store, wrapper: SoftwareWrapper(), pinParameters: fastKDF)
        let rk = try root.setUp(pin: secure("482916"))
        let vault = WalletVault(store: store)
        // Ja varrida nesta versao: nem a listagem roda (mesmo um chaveiro mudo nao muda nada).
        store.failListing = true
        #expect(vault.sweepOrphans(listed: [], rk: rk, alreadyDone: true) == .skipped)
        // Listagem que falhou: a marca fica desligada, e o proximo destravar tenta de novo.
        #expect(vault.sweepOrphans(listed: [], rk: rk, alreadyDone: false) == .retryLater)
        // PIN criado, zero carteiras: nada para varrer, e isso e "feito", nao "falhou".
        store.failListing = false
        #expect(vault.sweepOrphans(listed: [], rk: rk, alreadyDone: false) == .done)
    }

    @Test("Varredura: o registro sem carteira perde a passphrase antiga; limpeza que falhou nao marca")
    func varreduraLimpa() throws {
        let store = MemoryStore()
        let vault = WalletVault(store: store)
        let rk = try SecureBytes.random(count: 32)
        let orphan = UUID(), listed = UUID()
        let secret = try WalletSecret.from(phrase: BIP39.canonical(WalletVaultTests.phrase), language: .english, passphrase: secure("TREZOR"))
        try store.add(try WalletVaultTests.legacyBlob(secret, walletID: orphan, rk: rk), account: WalletVault.account(orphan),
                      protection: .standard, context: nil)
        try vault.save(try WalletSecret.from(phrase: BIP39.canonical(WalletVaultTests.phrase), language: .english), walletID: listed, rk: rk)
        #expect(try Set(vault.storedWalletIDs()) == [orphan, listed])
        // A limpeza do orfao falha (o chaveiro nao grava): nao marca.
        store.failUpdating = [WalletVault.account(orphan)]
        #expect(vault.sweepOrphans(listed: [listed], rk: rk, alreadyDone: false) == .retryLater)
        #expect(try vault.storedPassphrase(walletID: orphan, rk: rk) != .none)
        store.failUpdating = []
        #expect(vault.sweepOrphans(listed: [listed], rk: rk, alreadyDone: false) == .done)
        #expect(try vault.storedPassphrase(walletID: orphan, rk: rk) == .none)
    }
}
