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

    @Test("Varredura: o registro sem carteira que a RK de hoje nao abre sai do chaveiro; o de formato estranho fica e nao marca")
    func orfaoDeOutraRK() throws {
        let store = MemoryStore()
        let vault = WalletVault(store: store)
        let rk = try SecureBytes.random(count: 32), older = try SecureBytes.random(count: 32)
        let foreign = UUID(), odd = UUID(), mine = UUID(), listed = UUID()
        let secret = try WalletSecret.from(phrase: BIP39.canonical(WalletVaultTests.phrase), language: .english, passphrase: secure("TREZOR"))
        // De um cofre anterior (o chaveiro guarda os itens depois de o app sair): a passphrase dentro, embrulhada por outra RK.
        try store.add(try WalletVaultTests.legacyBlob(secret, walletID: foreign, rk: older), account: WalletVault.account(foreign),
                      protection: .standard, context: nil)
        // Tamanho estranho: nao foi o AEAD que recusou, e fica.
        try store.add(Data(repeating: 1, count: 100), account: WalletVault.account(odd), protection: .standard, context: nil)
        // Sem carteira na lista, mas da RK de hoje: a entropia fica (pode ser a unica copia), so a passphrase sai.
        try store.add(try WalletVaultTests.legacyBlob(secret, walletID: mine, rk: rk), account: WalletVault.account(mine),
                      protection: .standard, context: nil)
        // A da lista, que nao abre com esta RK: a varredura nao e dela, e nada acontece com ela.
        try store.add(try WalletVaultTests.legacyBlob(secret, walletID: listed, rk: older), account: WalletVault.account(listed),
                      protection: .standard, context: nil)

        // O de outra RK sai; o da RK de hoje perde so a passphrase; o de formato estranho fica, e nao marca.
        #expect(vault.sweepOrphans(listed: [listed], rk: rk, alreadyDone: false) == .retryLater)
        #expect(store.probe(WalletVault.account(foreign)) == .absent)
        #expect(try vault.storedPassphrase(walletID: mine, rk: rk) == .none)
        #expect(store.probe(WalletVault.account(odd)) == .present)

        // Sem o estranho: feito. O da RK de hoje continua abrindo, e o da lista continua la.
        try store.delete(WalletVault.account(odd))
        #expect(vault.sweepOrphans(listed: [listed], rk: rk, alreadyDone: false) == .done)
        #expect(try vault.open(walletID: mine, rk: rk).entropy.withUnsafeBytes { Array($0) } == [UInt8](repeating: 0, count: 16))
        #expect(store.probe(WalletVault.account(listed)) == .present)
    }

    @Test("Varredura: o apagar do registro de outra RK que falhou nao marca, e o registro continua (sem outro motivo para nao marcar)")
    func apagarQueFalhouNaoMarca() throws {
        let store = MemoryStore()
        let vault = WalletVault(store: store)
        let rk = try SecureBytes.random(count: 32), older = try SecureBytes.random(count: 32)
        let foreign = UUID(), listed = UUID()
        let secret = try WalletSecret.from(phrase: BIP39.canonical(WalletVaultTests.phrase), language: .english, passphrase: secure("TREZOR"))
        try store.add(try WalletVaultTests.legacyBlob(secret, walletID: foreign, rk: older), account: WalletVault.account(foreign),
                      protection: .standard, context: nil)
        try vault.save(try WalletSecret.from(phrase: BIP39.canonical(WalletVaultTests.phrase), language: .english), walletID: listed, rk: rk)
        // Sem o apagar falhando, esta mesma varredura marca (conferido no fim): o .retryLater e so dele.
        store.failDeleting = [WalletVault.account(foreign)]
        #expect(vault.sweepOrphans(listed: [listed], rk: rk, alreadyDone: false) == .retryLater)
        #expect(store.probe(WalletVault.account(foreign)) == .present)
        store.failDeleting = []
        #expect(vault.sweepOrphans(listed: [listed], rk: rk, alreadyDone: false) == .done)
        #expect(store.probe(WalletVault.account(foreign)) == .absent)
        #expect(store.probe(WalletVault.account(listed)) == .present)
    }

    @Test("Varredura: o chaveiro que aceita o apagar e continua respondendo que o registro existe nao marca")
    func apagarQueNaoApagaNaoMarca() throws {
        let store = MemoryStore()
        let vault = WalletVault(store: store)
        let rk = try SecureBytes.random(count: 32), older = try SecureBytes.random(count: 32)
        let foreign = UUID()
        let secret = try WalletSecret.from(phrase: BIP39.canonical(WalletVaultTests.phrase), language: .english, passphrase: secure("TREZOR"))
        try store.add(try WalletVaultTests.legacyBlob(secret, walletID: foreign, rk: older), account: WalletVault.account(foreign),
                      protection: .standard, context: nil)
        store.keepAfterDelete = [WalletVault.account(foreign)]
        #expect(vault.sweepOrphans(listed: [], rk: rk, alreadyDone: false) == .retryLater)
        #expect(store.probe(WalletVault.account(foreign)) == .present)
        // A sonda que nao sabe dizer depois do apagar tambem nao marca.
        store.keepAfterDelete = []
        store.unknownAfterDelete = [WalletVault.account(foreign)]
        #expect(vault.sweepOrphans(listed: [], rk: rk, alreadyDone: false) == .retryLater)
        store.unknown = []
        store.unknownAfterDelete = []
        #expect(vault.sweepOrphans(listed: [], rk: rk, alreadyDone: false) == .done)
    }

    @Test("Varredura: o registro da RK de hoje com a camada de dentro estragada tambem e recusa do AEAD, e sai")
    func orfaoEstragado() throws {
        let store = MemoryStore()
        let vault = WalletVault(store: store)
        let rk = try SecureBytes.random(count: 32)
        let id = UUID()
        let secret = try WalletSecret.from(phrase: BIP39.canonical(WalletVaultTests.phrase), language: .english, passphrase: secure("TREZOR"))
        var blob = try WalletVaultTests.legacyBlob(secret, walletID: id, rk: rk)
        blob[blob.count - 1] ^= 0x01
        try store.add(blob, account: WalletVault.account(id), protection: .standard, context: nil)
        #expect(throws: WalletVault.Failure.corrupted) { try vault.open(walletID: id, rk: rk) }
        #expect(vault.sweepOrphans(listed: [], rk: rk, alreadyDone: false) == .done)
        #expect(store.probe(WalletVault.account(id)) == .absent)
    }

    // MARK: Purga das carteiras da lista, uma vez por carteira

    @Test("Purga da lista: devolve as conferidas sem passphrase; as marcas antes; sem marcas gravadas a marcada espera; a que nao abre fica de fora")
    func purgaDaLista() throws {
        let store = MemoryStore()
        let vault = WalletVault(store: store)
        let rk = try SecureBytes.random(count: 32)
        let old = UUID(), unverified = UUID(), clean = UUID(), missing = UUID(), mute = UUID()
        let secret = try WalletSecret.from(phrase: BIP39.canonical(WalletVaultTests.phrase), language: .english, passphrase: secure("TREZOR"))
        let (_, fingerprint) = try AccountDeriver.derive(secret)
        for id in [old, unverified, mute] {
            try store.add(try WalletVaultTests.legacyBlob(secret, walletID: id, rk: rk), account: WalletVault.account(id),
                          protection: .standard, context: nil)
        }
        // Gravada hoje: a passphrase nunca entrou.
        try vault.save(secret, walletID: clean, rk: rk)
        store.unknown = [WalletVault.account(mute)]
        let candidates = [
            PassphrasePurgeCandidate(id: old, fingerprint: fingerprint),
            PassphrasePurgeCandidate(id: unverified, fingerprint: [0, 0, 0, 0]),
            PassphrasePurgeCandidate(id: clean, fingerprint: fingerprint),
            PassphrasePurgeCandidate(id: missing, fingerprint: fingerprint),
            PassphrasePurgeCandidate(id: mute, fingerprint: fingerprint),
        ]

        // As marcas nao gravaram: a que precisa de marca espera; a que da a raiz sai assim mesmo.
        var seen: [PassphrasePurgeMark] = []
        let first = vault.purgeListed(candidates, rk: rk) { marks in
            seen = marks
            return false
        }
        #expect(seen == [PassphrasePurgeMark(id: unverified, legacy: false, verified: false)])
        #expect(first == [old, clean])
        #expect(try vault.storedPassphrase(walletID: old, rk: rk) == .none)
        #expect(try vault.storedPassphrase(walletID: unverified, rk: rk) != .none)

        // Gravadas: sai tambem, e a ja limpa continua contando como conferida.
        let second = vault.purgeListed(candidates, rk: rk) { marks in
            seen = marks
            return true
        }
        #expect(second == [old, clean, unverified])
        #expect(try vault.storedPassphrase(walletID: unverified, rk: rk) == .none)

        // O chaveiro que nao respondeu deixa a carteira de fora, com a passphrase la, para o proximo destravar.
        store.unknown = []
        #expect(try vault.storedPassphrase(walletID: mute, rk: rk) != .none)
        // A limpeza que nao gravou tambem.
        store.failUpdating = [WalletVault.account(mute)]
        #expect(vault.purgeListed([PassphrasePurgeCandidate(id: mute, fingerprint: fingerprint)], rk: rk) { _ in true }.isEmpty)
        store.failUpdating = []
        #expect(vault.purgeListed([PassphrasePurgeCandidate(id: mute, fingerprint: fingerprint)], rk: rk) { _ in true } == [mute])
        #expect(try vault.storedPassphrase(walletID: mute, rk: rk) == .none)
        // Lista vazia: nada e aberto, e a marca nao e pedida.
        let none = vault.purgeListed([], rk: rk) { _ in
            Issue.record("marca pedida sem nada achado")
            return false
        }
        #expect(none.isEmpty)
    }

    // MARK: Arquivos sem conta no cofre do Android

    @Test("Android: o nome do arquivo e o do Cofre.kt (SHA-256 em hex minusculo e .item), e o registro de carteira tem 479 bytes")
    func nomeDoArquivoAndroid() throws {
        #expect(AndroidVaultFiles.walletRecordFileSize == 479)
        #expect(AndroidVaultFiles.fileName(account: "rk.pin") == "96167791f4c1a9c9bb4beb57e534fa8ddb8618390ee1c726bf98c5975d2cb335.item")
        let id = try #require(UUID(uuidString: "5C7E6B0A-9D2F-4E31-8A4B-2F1D0C9E8B7A"))
        #expect(AndroidVaultFiles.fileName(account: WalletVault.account(id)) == "eccc7a8aa555438a73037f4a8a5e1a2c576d5d481de4f11d118fdd3cdeb1c0e0.item")
        #expect(AndroidVaultFiles.isItemName(AndroidVaultFiles.fileName(account: "rk.pin")))
        let a64 = String(repeating: "a", count: 64)
        for name in [String(repeating: "A", count: 64) + ".item", String(repeating: "a", count: 63) + ".item", a64 + ".itemx",
                     a64 + ".item.novo", "../" + String(repeating: "a", count: 61) + ".item", "vigia.geracao"] {
            #expect(!AndroidVaultFiles.isItemName(name), "\(name)")
        }
        // O tamanho do registro gravado hoje, com o cabecalho, o iv e a tag do Cofre.kt.
        let store = MemoryStore()
        let rk = try SecureBytes.random(count: 32)
        try WalletVault(store: store).save(try WalletSecret.from(phrase: BIP39.canonical(WalletVaultTests.phrase), language: .english),
                                           walletID: id, rk: rk)
        let saved = try #require(store.raw(WalletVault.account(id)))
        #expect(saved.count + 2 + 12 + 16 == AndroidVaultFiles.walletRecordFileSize)
    }

    @Test("Android: sai so o arquivo de item desconhecido com o tamanho de um registro de carteira, e so com os nomes conferidos na listagem")
    func orfaosDoAndroid() {
        func file(_ account: String) -> String { AndroidVaultFiles.fileName(account: account) }
        let size = AndroidVaultFiles.walletRecordFileSize
        let wallet = UUID(), watch = UUID(), orphan = UUID()
        let known = RootKeyVault.storeAccounts + [WalletVault.account(wallet), WalletVault.account(watch)]
        let required = [WalletVault.account(wallet)]
        let roots = RootKeyVault.rootSlotAccounts
        var listing: [String: Int] = [
            file("rk.pin"): 120, file("pin.kdf"): 26, file("pin.tentativas"): 20,
            file(WalletVault.account(wallet)): size,
            file(WalletVault.account(orphan)): size,
            // Desconhecido com outro tamanho: fica.
            String(repeating: "a", count: 64) + ".item": size - 1,
            // Nao e nome de item: fica.
            String(repeating: "B", count: 64) + ".item": size,
            // Conta conhecida com o tamanho de um registro: fica (a da carteira so de observacao, o slot pendente, o bilhete).
            file(WalletVault.account(watch)): size,
            file("rk.pin.novo"): size,
            file("and.calc"): size,
        ]
        #expect(AndroidVaultFiles.orphans(listing: listing, known: known, required: required, anyOf: roots)
            == AndroidVaultFiles.Orphans(records: [file(WalletVault.account(orphan))], temporaries: []))

        // O arquivo de uma carteira da lista nao aparece (o nome saiu de outro jeito, ou a listagem veio pela metade): nada sai.
        listing[file(WalletVault.account(wallet))] = nil
        #expect(AndroidVaultFiles.orphans(listing: listing, known: known, required: required, anyOf: roots) == nil)
        listing[file(WalletVault.account(wallet))] = size

        // Nenhum embrulho da RK na listagem: nada sai. Com o do Super Security, sim.
        listing[file("rk.pin")] = nil
        listing[file("rk.pin.novo")] = nil
        #expect(AndroidVaultFiles.orphans(listing: listing, known: known, required: required, anyOf: roots) == nil)
        listing[file("rk.and")] = 900
        #expect(AndroidVaultFiles.orphans(listing: listing, known: known, required: required, anyOf: roots)
            == AndroidVaultFiles.Orphans(records: [file(WalletVault.account(orphan))], temporaries: []))
        #expect(AndroidVaultFiles.orphans(listing: listing, known: known, required: required, anyOf: []) == nil)

        // Zero carteiras na lista: o registro que sobrou sai do mesmo jeito.
        #expect(AndroidVaultFiles.orphans(listing: listing, known: RootKeyVault.storeAccounts, required: [], anyOf: roots)?.records
            == [file(WalletVault.account(orphan)), file(WalletVault.account(wallet)), file(WalletVault.account(watch))].sorted())
    }

    @Test("Android: a carteira da lista sem registro nao trava a varredura; o cofre que nao sabe dizer para tudo")
    func carteiraSemRegistroNaoTrava() throws {
        func file(_ account: String) -> String { AndroidVaultFiles.fileName(account: account) }
        let size = AndroidVaultFiles.walletRecordFileSize
        let store = MemoryStore()
        let vault = WalletVault(store: store)
        let rk = try SecureBytes.random(count: 32)
        let saved = UUID(), missing = UUID(), mute = UUID(), orphan = UUID()
        try vault.save(try WalletSecret.from(phrase: BIP39.canonical(WalletVaultTests.phrase), language: .english), walletID: saved, rk: rk)

        // So a que existe entra no `required`; a sem registro fica de fora (e continua em `known`).
        let required = try #require(AndroidVaultFiles.presentRecords(wallets: [saved, missing], probe: vault.probe))
        #expect(required == [WalletVault.account(saved)])
        let known = RootKeyVault.storeAccounts + [saved, missing].map(WalletVault.account)
        let listing = [file("rk.pin"): 120, file(WalletVault.account(saved)): size, file(WalletVault.account(orphan)): size]
        #expect(AndroidVaultFiles.orphans(listing: listing, known: known, required: required, anyOf: RootKeyVault.rootSlotAccounts)
            == AndroidVaultFiles.Orphans(records: [file(WalletVault.account(orphan))], temporaries: []))
        // Como era antes (toda carteira da lista no `required`): a sem registro travava a varredura para sempre.
        #expect(AndroidVaultFiles.orphans(listing: listing, known: known, required: [saved, missing].map(WalletVault.account),
                                          anyOf: RootKeyVault.rootSlotAccounts) == nil)

        // O registro que existe e nao veio na listagem continua parando tudo (o nome calculado de outro jeito).
        #expect(AndroidVaultFiles.orphans(listing: [file("rk.pin"): 120, file(WalletVault.account(orphan)): size], known: known,
                                          required: required, anyOf: RootKeyVault.rootSlotAccounts) == nil)

        // "Nao sei" de qualquer uma: nil, e a varredura sai sem apagar nem marcar.
        store.unknown = [WalletVault.account(mute)]
        #expect(AndroidVaultFiles.presentRecords(wallets: [saved, missing, mute], probe: vault.probe) == nil)
        #expect(AndroidVaultFiles.presentRecords(wallets: [], probe: vault.probe) == [])
    }

    @Test("Android: as sobras .item.novo do gravar atomico saem a parte, de qualquer tamanho e de qualquer conta, so com nome exato")
    func sobrasDoGravarAtomico() {
        func file(_ account: String) -> String { AndroidVaultFiles.fileName(account: account) }
        let size = AndroidVaultFiles.walletRecordFileSize
        let wallet = UUID(), orphan = UUID()
        let a64 = String(repeating: "a", count: 64)
        #expect(AndroidVaultFiles.isTemporaryName(a64 + ".item.novo"))
        #expect(AndroidVaultFiles.isTemporaryName(file("rk.pin") + ".novo"))
        for name in [a64 + ".item", a64 + ".novo", String(repeating: "A", count: 64) + ".item.novo", String(repeating: "a", count: 63) + ".item.novo",
                     a64 + ".item.novo.novo", a64 + ".item.nov", "../" + String(repeating: "a", count: 61) + ".item.novo", ".item.novo"] {
            #expect(!AndroidVaultFiles.isTemporaryName(name), "\(name)")
        }
        let known = RootKeyVault.storeAccounts + [WalletVault.account(wallet)]
        let required = [WalletVault.account(wallet)]
        var listing: [String: Int] = [
            file("rk.pin"): 120, file(WalletVault.account(wallet)): size,
            // A sobra de um registro de carteira, a de uma conta conhecida (o contador de tentativas) e uma vazia: saem.
            file(WalletVault.account(wallet)) + ".novo": size,
            file("pin.tentativas") + ".novo": 20,
            file(WalletVault.account(orphan)) + ".novo": 0,
            // Nome que nao e de sobra: fica.
            String(repeating: "B", count: 64) + ".item.novo": size,
        ]
        let found = AndroidVaultFiles.orphans(listing: listing, known: known, required: required, anyOf: RootKeyVault.rootSlotAccounts)
        #expect(found?.records == [])
        #expect(found?.temporaries == [file(WalletVault.account(wallet)) + ".novo", file("pin.tentativas") + ".novo",
                                       file(WalletVault.account(orphan)) + ".novo"].sorted())
        // A sobra nunca conta como o arquivo da conta: sem o `.item` da carteira da lista, nada sai, nem as sobras.
        listing[file(WalletVault.account(wallet))] = nil
        #expect(AndroidVaultFiles.orphans(listing: listing, known: known, required: required, anyOf: RootKeyVault.rootSlotAccounts) == nil)
    }

    @Test("Android: toda conta do RootKeyVault.Account, e toda pendente gravada com o pendingSuffix, esta em storeAccounts")
    func contasDoCofreNaVarredura() throws {
        let source = try String(contentsOfFile: Self.rootKeyVaultSource(), encoding: .utf8)
        // O corpo do `enum Account`: as constantes `static let nome = "conta"` ate o fecha-chaves dele.
        let start = try #require(source.range(of: "    enum Account {\n"))
        let end = try #require(source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex))
        let body = String(source[start.upperBound..<end.lowerBound])
        var accounts: [String: String] = [:]
        let constant = try NSRegularExpression(pattern: #"static let (\w+) = "([^"]*)""#)
        for match in constant.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
            let name = String(body[try #require(Range(match.range(at: 1), in: body))])
            accounts[name] = String(body[try #require(Range(match.range(at: 2), in: body))])
        }
        #expect(accounts["pendingSuffix"] == RootKeyVault.Account.pendingSuffix)
        accounts["pendingSuffix"] = nil
        // `pq.falhas.` e um prefixo: as contas de verdade sao uma por migracao (pin, bio, and).
        #expect(accounts["postQuantumFailures"] == RootKeyVault.Account.postQuantumFailures)
        accounts["postQuantumFailures"] = nil
        for kind in RootKeyVault.PostQuantumMigration.allCases {
            accounts["postQuantumFailures." + kind.rawValue] = RootKeyVault.Account.postQuantumFailures + kind.rawValue
        }
        // A leitura do codigo nao veio vazia (o enum mudou de forma): as que ja existiam estao todas aqui.
        #expect(accounts.count >= 16)
        #expect(accounts["rootByPIN"] == RootKeyVault.Account.rootByPIN && accounts["calculatorTicket"] == RootKeyVault.Account.calculatorTicket)
        let stored = Set(RootKeyVault.storeAccounts)
        for (name, account) in accounts.sorted(by: { $0.key < $1.key }) {
            #expect(stored.contains(account), "Account.\(name) (\(account)) falta em RootKeyVault.storeAccounts")
        }
        // As pendentes: a conta somada ao `pendingSuffix`, direto ou pelo `suffix` dos slots do PIN.
        let pending = try NSRegularExpression(pattern: #"Account\.(\w+) \+ (?:Account\.pendingSuffix|suffix)\b"#)
        var pendingNames: Set<String> = []
        for match in pending.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            pendingNames.insert(String(source[try #require(Range(match.range(at: 1), in: source))]))
        }
        #expect(pendingNames.isSuperset(of: ["pinKDF", "pinLength", "rootByPIN"]))
        for name in pendingNames.sorted() {
            let account = try #require(accounts[name], "Account.\(name) nao achado no enum")
            #expect(stored.contains(account + RootKeyVault.Account.pendingSuffix),
                    "Account.\(name) + pendingSuffix falta em RootKeyVault.storeAccounts")
        }
        // E nada em storeAccounts que nao seja uma conta do enum ou a pendente de uma.
        let derived = Set(accounts.values).union(Set(accounts.values.map { $0 + RootKeyVault.Account.pendingSuffix }))
        #expect(stored.isSubset(of: derived))
        #expect(stored.count == RootKeyVault.storeAccounts.count)
    }

    /// O RootKeyVault.swift do repositorio, a partir deste arquivo. No aparelho Android, a copia do repositorio que o
    /// testar-nucleo.sh leva (`ESCALIBUR_RAIZ`), como o `caminhoNoAparelho` dos outros alvos de teste.
    private static func rootKeyVaultSource(_ file: String = #filePath) -> String {
        var path = file
        let environment = ProcessInfo.processInfo.environment
        if let root = environment["ESCALIBUR_RAIZ"], let mac = environment["ESCALIBUR_RAIZ_MAC"], path.hasPrefix(mac) {
            path = root + path.dropFirst(mac.count)
        }
        return URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/EscaliburKeys/RootKeyVault.swift").path
    }
}

#if canImport(Security)
extension SystemAuthenticationSuites {
    @Suite("Chaveiro: o contexto mudo")
    struct MuteContextTests {
        @Test("Chaveiro: o contexto padrao de leitura sem credencial, de alteracao e de exclusao nunca mostra interface")
        func contextoMudo() {
            let context = KeychainStore.muteContext()
            #expect(context.interactionNotAllowed)
            context.invalidate()
        }
    }
}
#endif
