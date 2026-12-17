import CryptoKit
import EscaliburChains
import EscaliburCold
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import Foundation
import Security
import Testing
@testable import EscaliburWallet

/// A Escalibur Cold como sessao (decisao do dono, 29/11/2026): so o pareamento fica guardado; a carteira fria, os enderecos,
/// os saldos, a lista "Para assinar" e o registro de toques vivem na memoria e somem quando o app trava.
@MainActor
@Suite("Carteira fria como sessao", .serialized)
struct ColdSessionTests {
    private static let device = [UInt8](repeating: 0x5C, count: 32)
    private static let coldAddress = "0x" + String(repeating: "c0", count: 20)
    private static let hotAddress = "0x" + String(repeating: "a1", count: 20)
    private static let destination = "0x" + String(repeating: "d7", count: 20)
    private static let coldOnlyToken = Asset(chainID: "ethereum", kind: .token(contract: "0x" + String(repeating: "9e", count: 20)),
                                             symbol: "SOFRIA", name: "So da fria", decimals: 18, coingeckoID: nil, isStablecoin: false)

    private static func account(_ address: String) -> DerivedAccount {
        DerivedAccount(chainID: Chain.ethereum.id, path: DerivationPath(components: []), address: address, publicKey: [], accountXPub: nil)
    }

    private static func hot() -> WalletMeta {
        WalletMeta(id: UUID(), name: "Quente", kind: .watch(chainID: Chain.ethereum.id), origin: .watch, createdAt: .now,
                   accounts: [account(hotAddress)], fingerprint: nil, hasPassphrase: false, backupConfirmedAt: nil)
    }

    private static func savedCold() -> WalletMeta {
        var wallet = WalletMeta(id: UUID(), name: "Escalibur Cold", kind: .cold(device: Hex.encode(device)), origin: .cold, createdAt: .now,
                                accounts: [account(coldAddress)], fingerprint: nil, hasPassphrase: false, backupConfirmedAt: nil)
        wallet.coldConnectedAt = .now
        return wallet
    }

    private static func balance(_ assets: [Asset]) -> [String: ChainBalance] {
        [Chain.ethereum.id: ChainBalance(chainID: Chain.ethereum.id, holdings: assets.map { Holding(asset: $0, amount: 1) }, accountExists: true,
                                         unknownTokenCount: 0, fetchedAt: .now)]
    }

    /// Os metadados que a 1.0.1 (22) gravava com uma fria: ela, o saldo dela, uma ordem a refazer e o reconhecimento do token
    /// que so ela tinha.
    private static func legacyMetadata(hot: WalletMeta, cold: WalletMeta) -> Metadata {
        var metadata = Metadata()
        metadata.wallets = [hot, cold]
        metadata.selectedWalletID = cold.id
        metadata.balanceCache = [hot.id: balance([.native(.ethereum)]), cold.id: balance([.native(.ethereum), coldOnlyToken])]
        metadata.activityFetched = [cold.id: [:]]
        metadata.pendingEVM = ["\(cold.id.uuidString)|ethereum|\(coldAddress)": []]
        metadata.limitRenewals = [LimitRenewal(orderID: "0x" + String(repeating: "ab", count: 56), walletID: cold.id, chainID: Chain.ethereum.id,
                                               sellAssetID: Asset.native(.ethereum).id, buyAssetID: coldOnlyToken.id, amountIn: 1, minimumOut: 1,
                                               validFor: 3600, expiresAt: .now.addingTimeInterval(3600))]
        metadata.recognizedTokens = [:]
        metadata.unrecognizedChecks = [coldOnlyToken.id: .now, Asset.native(.ethereum).id: .now]
        return metadata
    }

    /// Tudo que so a fria tem, procurado num texto (o JSON dos metadados, ou um arquivo qualquer do app).
    private static func coldTraces(_ cold: UUID?) -> [String] {
        [Hex.encode(device), coldAddress, coldOnlyToken.id, destination] + (cold.map { [$0.uuidString] } ?? [])
    }

    private static func contains(_ data: Data, any needles: [String]) -> String? {
        needles.first { data.range(of: Data($0.utf8)) != nil || data.range(of: Data($0.lowercased().utf8)) != nil }
    }

    /// Cada arquivo comum embaixo de `roots` que tem algum dos textos (fora do contexto assincrono: o enumerador e sincrono).
    nonisolated private static func scan(_ roots: [URL], for needles: [String]) -> [String] {
        var found: [String] = []
        for root in roots {
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { continue }
            while let file = walker.nextObject() as? URL {
                guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true,
                      (values.fileSize ?? 0) < 20_000_000, let data = try? Data(contentsOf: file) else { continue }
                if let hit = needles.first(where: { data.range(of: Data($0.utf8)) != nil || data.range(of: Data($0.lowercased().utf8)) != nil }) {
                    found.append("\(file.path): \(hit)")
                }
            }
        }
        return found
    }

    private static func savedMetadata(_ key: SymmetricKey) throws -> Data {
        try IndexCipher.open(try Data(contentsOf: MetadataStore.file), key: key)
    }

    /// O build de simulador sem assinatura (o do CI: `CODE_SIGNING_ALLOWED=NO`) nao tem grupo de acesso ao chaveiro, e o
    /// chaveiro recusa toda gravacao com `errSecMissingEntitlement`. So nesse caso o teste da credencial nao roda: o app sem
    /// `_CodeSignature` e a gravacao recusada com esse codigo exato. Assinado, ou com qualquer outra recusa, ele roda e
    /// falha alto.
    nonisolated static func keychainRefusedUnsigned() async -> Bool {
        let signature = Bundle.main.bundleURL.appendingPathComponent("_CodeSignature/CodeResources")
        guard !FileManager.default.fileExists(atPath: signature.path) else { return false }
        let probeDevice = [UInt8](repeating: 0x5D, count: 32)
        guard let host = try? SecureBytes.random(count: 32) else { return false }
        // Com o selo de uma chave so desta sondagem: as credenciais da sessao so abrem com o app destravado.
        let credentials = ColdServices.credentials(indexKey: SymmetricKey(size: .bits256))
        do {
            try await credentials.save(ColdPairingRecord(deviceStaticPublicKey: probeDevice, hostStaticPrivateKey: host, credential: [1]))
            try? await credentials.remove(deviceStaticPublicKey: probeDevice)
            return false
        } catch StoreError.unexpected(errSecMissingEntitlement) {
            return true
        } catch {
            return false
        }
    }

    /// Cada teste abre com uma chave sorteada, e os metadados so sao gravados por cima de um arquivo que abre com a chave da
    /// sessao (`MetadataStore.save`, 07/12/2026): o arquivo que outro teste deixou, de outra chave, sai antes.
    private static func startFromNoFile() { MetadataStore.deleteFile() }

    /// Os dois arquivos da versao anterior, como estavam.
    private static func writeLegacyFiles() throws {
        for file in ColdServices.legacyFiles {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("[1]".utf8).write(to: file)
        }
    }

    /// A credencial de reconexao do aparelho fica no chaveiro depois da migracao e do destravar: encostar abre a sessao.
    /// O resto da migracao, que nao toca o chaveiro, esta em `migracao`, que roda sempre.
    @Test("Migracao: a credencial do aparelho fica no chaveiro",
          .disabled("build sem assinatura (CODE_SIGNING_ALLOWED=NO): o chaveiro do simulador recusa com errSecMissingEntitlement") {
              await ColdSessionTests.keychainRefusedUnsigned()
          })
    func migracaoMantemCredencial() async throws {
        let key = SymmetricKey(size: .bits256)
        let hot = Self.hot(), cold = Self.savedCold()
        try Self.writeLegacyFiles()
        let record = ColdPairingRecord(deviceStaticPublicKey: Self.device, hostStaticPrivateKey: try SecureBytes.random(count: 32), credential: [1, 2])
        // Cifrada com a chave desta sessao de teste, como o app grava destravado.
        let sealed = ColdServices.credentials(indexKey: key)
        try await sealed.save(record)

        let session = AppSession()
        Self.startFromNoFile()
        session.openForTesting(key: key, metadata: Self.legacyMetadata(hot: hot, cold: cold))
        session.migrateSavedColdWallets()
        ColdServices.keyChanged(key)
        #expect(session.metadata.wallets.map(\.id) == [hot.id])
        #expect(try await ColdServices.credentials.pairingRecords().contains { $0.deviceStaticPublicKey == Self.device })
        session.lock()
        // Travado, as credenciais da sessao nao abrem; com outra chave do indice, o item nao e lido nem apagado.
        await #expect(throws: ColdCredentialsLocked()) { _ = try await ColdServices.credentials.pairingRecords() }
        #expect(try await ColdServices.credentials(indexKey: SymmetricKey(size: .bits256)).pairingRecords()
            .contains { $0.deviceStaticPublicKey == Self.device } == false)
        #expect(try await sealed.pairingRecords().contains { $0.deviceStaticPublicKey == Self.device })
        try await sealed.remove(deviceStaticPublicKey: Self.device)
        #expect(try await sealed.pairingRecords().contains { $0.deviceStaticPublicKey == Self.device } == false)
    }

    /// A credencial que a versao anterior deixou em claro no chaveiro ("cold." e a chave do aparelho no nome) passa para o
    /// item cifrado no destravar, com outro nome, e a antiga sai (pentest final, 07/12/2026).
    @Test("Migracao: a credencial em claro no chaveiro vira item cifrado de nome opaco",
          .disabled("build sem assinatura (CODE_SIGNING_ALLOWED=NO): o chaveiro do simulador recusa com errSecMissingEntitlement") {
              await ColdSessionTests.keychainRefusedUnsigned()
          })
    func credencialEmClaroViraCifrada() async throws {
        let key = SymmetricKey(size: .bits256)
        let device = [UInt8](repeating: 0x6E, count: 32)
        let host = [UInt8](repeating: 0x21, count: 32)
        let legacy = "cold." + Hex.encode(device)
        let json = #"{"device":"\#(Hex.encode(device))","host":"\#(Hex.encode(host))","credential":"0102"}"#
        try? KeyServices.store.delete(legacy)
        try KeyServices.store.add(Data(json.utf8), account: legacy, protection: .standard, context: nil)
        let sealed = ColdServices.credentials(indexKey: key)
        defer { try? KeyServices.store.delete(legacy) }

        // Antes de migrar, a antiga ja vale.
        #expect(try await sealed.pairingRecords().contains { $0.deviceStaticPublicKey == device })
        let migration = try await sealed.migrateLegacy()
        #expect(migration.moved >= 1)
        #expect(try KeyServices.store.read(legacy, context: nil) == nil)
        let name = ColdSealedCredentials.prefix + ColdCredentialKeys.seal(indexKey: key).name(device)
        let stored = try #require(try KeyServices.store.read(name, context: nil))
        #expect(!name.contains(Hex.encode(device)) && !name.contains("cold"))
        let text = String(decoding: stored, as: UTF8.self)
        #expect(!text.contains(Hex.encode(host)) && !text.contains(Hex.encode(device)))
        let back = try #require(try await sealed.pairingRecords().first { $0.deviceStaticPublicKey == device })
        #expect(back.hostStaticPrivateKey.withUnsafeBytes { Array($0) } == host && back.credential == [1, 2])

        // Gravar de novo o mesmo aparelho altera o item no lugar, e esquecer apaga.
        let again = SecureBytes(capacity: 32)
        again.replaceAll(with: host)
        try await sealed.save(ColdPairingRecord(deviceStaticPublicKey: device, hostStaticPrivateKey: again, credential: [9]))
        #expect(try await sealed.pairingRecords().first { $0.deviceStaticPublicKey == device }?.credential == [9])
        try await sealed.remove(deviceStaticPublicKey: device)
        #expect(try KeyServices.store.read(name, context: nil) == nil)
    }

    @Test("Migracao: a fria gravada sai da lista e do disco com o que era dela; a quente fica; os arquivos saem")
    func migracao() async throws {
        let key = SymmetricKey(size: .bits256)
        let hot = Self.hot(), cold = Self.savedCold()
        try Self.writeLegacyFiles()

        let session = AppSession()
        Self.startFromNoFile()
        session.openForTesting(key: key, metadata: Self.legacyMetadata(hot: hot, cold: cold))
        session.migrateSavedColdWallets()

        #expect(session.metadata.wallets.map(\.id) == [hot.id])
        #expect(session.metadata.selectedWalletID == hot.id)
        #expect(session.metadata.balanceCache[cold.id] == nil && session.metadata.balanceCache[hot.id] != nil)
        #expect(session.metadata.limitRenewals?.isEmpty == true)
        #expect(session.metadata.pendingEVM?.isEmpty == true)
        // O token que so a fria tinha sai; o que a quente tambem tem fica.
        #expect(session.metadata.unrecognizedChecks?.keys.sorted() == [Asset.native(.ethereum).id])
        // No disco, nada da fria.
        let plain = try Self.savedMetadata(key)
        #expect(Self.contains(plain, any: Self.coldTraces(cold.id)) == nil)
        // Os arquivos da fria saem ao destravar (a chave do indice chega).
        ColdServices.keyChanged(key)
        for file in ColdServices.legacyFiles { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        session.lock()
    }

    private func openColdSession(_ session: AppSession) throws -> WalletMeta {
        try session.addColdWallet(device: Self.device, accounts: ColdAccounts(accounts: [Self.account(Self.coldAddress)], rootFingerprint: nil),
                                  name: "Escalibur Cold")
    }

    @Test("A sessao some ao travar, e o disco nunca a viu")
    func someAoTravar() throws {
        let key = SymmetricKey(size: .bits256)
        let hot = Self.hot()
        var metadata = Metadata()
        metadata.wallets = [hot]
        metadata.selectedWalletID = hot.id
        let session = AppSession()
        Self.startFromNoFile()
        session.openForTesting(key: key, metadata: metadata)
        let cold = try openColdSession(session)
        #expect(session.coldSession?.id == cold.id && session.selectedWallet?.id == cold.id)
        try session.persist()
        let saved = try JSONDecoder().decode(Metadata.self, from: try Self.savedMetadata(key))
        #expect(saved.wallets.map(\.id) == [hot.id] && saved.selectedWalletID == hot.id)
        session.lock()
        #expect(session.metadata.wallets.isEmpty && session.coldSession == nil)
        #expect(ColdToSignStore.shared.items.isEmpty)
    }

    @Test("A sessao some ao voltar do fundo depois do prazo de bloquear; dentro do prazo, fica")
    func someNoFundoAlemDoPrazo() throws {
        let key = SymmetricKey(size: .bits256)
        let hot = Self.hot()
        var metadata = Metadata()
        metadata.wallets = [hot]
        metadata.settings.autoLockSeconds = 60
        let session = AppSession()
        Self.startFromNoFile()
        session.openForTesting(key: key, metadata: metadata)
        _ = try openColdSession(session)
        session.backgroundedForTesting(secondsAgo: 10)
        #expect(!session.lockIfDueOnReturn())
        #expect(session.coldSession != nil)
        session.backgroundedForTesting(secondsAgo: 61)
        #expect(session.lockIfDueOnReturn())
        #expect(session.coldSession == nil && session.phase == .locked)
    }

    @Test("Fechar a sessao: a fria sai da memoria, a escolhida volta a ser a quente, e nada dela fica")
    func fecharSessao() throws {
        let key = SymmetricKey(size: .bits256)
        let hot = Self.hot()
        var metadata = Metadata()
        metadata.wallets = [hot]
        metadata.selectedWalletID = hot.id
        let session = AppSession()
        Self.startFromNoFile()
        session.openForTesting(key: key, metadata: metadata)
        let cold = try openColdSession(session)
        session.metadata.balanceCache[cold.id] = Self.balance([Self.coldOnlyToken])
        session.endColdSession()
        #expect(session.coldSession == nil)
        #expect(session.selectedWallet?.id == hot.id)
        #expect(session.metadata.balanceCache[cold.id] == nil)
        session.lock()
    }

    @Test("Trocados por carteira (08/12/2026): a migracao leva a lista de antes a cada carteira; o da quente vai para o disco so dela, o da fria fica so na sessao")
    func trocadosPorCarteira() throws {
        func token(_ byte: String, _ symbol: String) -> Asset {
            Asset(chainID: "ethereum", kind: .token(contract: "0x" + String(repeating: byte, count: 20)), symbol: symbol, name: symbol,
                  decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)
        }
        let legacy = token("7a", "ANTES"), hotToken = token("7b", "QUENTE"), coldToken = token("7c", "FRIA")
        let key = SymmetricKey(size: .bits256)
        let hot = Self.hot(), other = Self.hot()
        var metadata = Metadata()
        metadata.wallets = [hot, other]
        metadata.selectedWalletID = hot.id
        metadata.tradedAssets = [legacy]
        // Os metadados de antes: cada carteira leva a lista de entao inteira, uma vez.
        let migrated = metadata.migrateTradedByWallet()
        #expect(migrated)
        #expect(metadata.tradedIDs(for: hot.id) == [legacy.id] && metadata.tradedIDs(for: other.id) == [legacy.id])
        let again = metadata.migrateTradedByWallet()
        #expect(!again)
        let session = AppSession()
        Self.startFromNoFile()
        session.openForTesting(key: key, metadata: metadata)
        // A troca da quente conta so nela.
        session.rememberTraded([hotToken], wallet: hot.id)
        #expect(session.metadata.tradedIDs(for: hot.id) == [legacy.id, hotToken.id])
        #expect(session.metadata.tradedIDs(for: other.id) == [legacy.id])
        // A fria troca um token so dela e um que a quente ja usou: os dois contam nela, na sessao.
        let cold = try openColdSession(session)
        session.rememberTraded([coldToken, hotToken], wallet: cold.id)
        #expect(session.metadata.tradedIDs(for: cold.id) == [coldToken.id, hotToken.id])
        try session.persist()
        let saved = try JSONDecoder().decode(Metadata.self, from: try Self.savedMetadata(key))
        #expect(saved.tradedByWallet?[cold.id] == nil)
        #expect(saved.tradedByWallet?[hot.id] == [legacy.id, hotToken.id] && saved.tradedByWallet?[other.id] == [legacy.id])
        #expect(saved.tradedAssets?.contains { $0.id == coldToken.id } == false && saved.tradedAssets?.contains { $0.id == hotToken.id } == true)
        // A carteira que sai leva a entrada dela e os tokens que so ela usou.
        var removed = saved
        removed.forgetTraded(of: hot.id)
        #expect(removed.tradedByWallet?[hot.id] == nil && removed.tradedAssets?.contains { $0.id == hotToken.id } == false)
        #expect(removed.tradedIDs(for: other.id) == [legacy.id])
        session.lock()
    }

    @Test("Trocados da fria refeitos na reabertura (08/12/2026): pelas ordens abertas e pelos tokens com saldo ja conhecidos como trocados; nada vai ao disco")
    func trocadosDaFriaRefeitos() throws {
        func token(_ byte: String, _ symbol: String) -> Asset {
            Asset(chainID: "ethereum", kind: .token(contract: "0x" + String(repeating: byte, count: 20)), symbol: symbol, name: symbol,
                  decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)
        }
        let known = token("8a", "CONHECIDO"), ordered = token("8b", "ORDEM"), stranger = token("8c", "ESTRANHO")
        let key = SymmetricKey(size: .bits256)
        let hot = Self.hot()
        var metadata = Metadata()
        metadata.wallets = [hot]
        metadata.selectedWalletID = hot.id
        metadata.tradedAssets = [known]
        let session = AppSession()
        Self.startFromNoFile()
        session.openForTesting(key: key, metadata: metadata)
        let cold = try openColdSession(session)
        // A quente nao refaz nada por aqui.
        #expect(!session.rebuildColdTraded(wallet: hot.id, orderAssets: [ordered], heldUnlisted: [stranger]))
        // Da ordem aberta, o token entra; do saldo, so o que a propria fria trocou nesta sessao (B7): o conhecido de outra
        // carteira nao conta.
        #expect(session.rebuildColdTraded(wallet: cold.id, orderAssets: [ordered], heldUnlisted: [known, stranger]))
        let ids = session.metadata.tradedIDs(for: cold.id)
        #expect(ids.contains(ordered.id) && !ids.contains(known.id) && !ids.contains(stranger.id))
        // Ja contados: nada muda.
        #expect(!session.rebuildColdTraded(wallet: cold.id, orderAssets: [ordered], heldUnlisted: [known, stranger]))
        try session.persist()
        let saved = try JSONDecoder().decode(Metadata.self, from: try Self.savedMetadata(key))
        #expect(saved.tradedByWallet?[cold.id] == nil)
        #expect(saved.tradedAssets?.contains { $0.id == ordered.id } == false)
        session.lock()
    }

    @Test("Depois de uma sessao com envio, ordem, lista, toques e saldo, nenhum arquivo do app tem nada da fria")
    func nadaDaFriaEmDisco() async throws {
        let key = SymmetricKey(size: .bits256)
        let hot = Self.hot()
        var metadata = Metadata()
        metadata.wallets = [hot]
        metadata.selectedWalletID = hot.id
        let session = AppSession()
        Self.startFromNoFile()
        session.openForTesting(key: key, metadata: metadata)
        let cold = try openColdSession(session)
        // Tudo o que uma sessao toca: saldo, historico, transacao em transito, envio, token usado, ordem a refazer, ponte,
        // ordem assinada, a lista "Para assinar" e o registro de toques.
        session.metadata.balanceCache[cold.id] = Self.balance([.native(.ethereum), Self.coldOnlyToken])
        session.metadata.activityFetched = [cold.id: [:]]
        session.metadata.pendingEVM = ["\(cold.id.uuidString)|ethereum|\(Self.coldAddress)": []]
        session.metadata.recognizedTokens = [:]
        session.metadata.unrecognizedChecks = [Self.coldOnlyToken.id: .now]
        session.noteSent(Self.destination, chainID: Chain.ethereum.id, wallet: cold.id)
        TradedAssets.remember([Self.coldOnlyToken], session: session, wallet: cold.id)
        session.metadata.limitRenewals = [LimitRenewal(orderID: "0x" + String(repeating: "cd", count: 56), walletID: cold.id,
                                                       chainID: Chain.ethereum.id, sellAssetID: Asset.native(.ethereum).id,
                                                       buyAssetID: Self.coldOnlyToken.id, amountIn: 1, minimumOut: 1, validFor: 3600,
                                                       expiresAt: .now.addingTimeInterval(3600))]
        let entry = ColdSigningQueue.Entry(walletID: cold.id, chainID: Chain.ethereum.id, sellAssetID: Asset.native(.ethereum).id,
                                           buyAssetID: Self.coldOnlyToken.id, amountIn: 1, minimumOut: 1, validFor: nil, renewOnExpiry: false)
        try ColdToSignStore.shared.add(ColdToSignStore.Item(entry: entry, sell: .native(.ethereum), buy: Self.coldOnlyToken))
        await ColdServices.tapLog.open()
        try await ColdServices.tapLog.append(ColdTapRecord(walletID: cold.id, startedAt: .now, duration: 1, purpose: .readAccounts, step: 1,
                                                           outcome: .completed, counters: ColdTapCounters(), context: Self.coldAddress))
        try session.persist()
        // O que vai para o disco, aberto com a chave: nada da fria.
        #expect(Self.contains(try Self.savedMetadata(key), any: Self.coldTraces(cold.id)) == nil)
        session.lock()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await ColdServices.tapLog.isOpen == false)

        // Varre as pastas do app (Application Support, Caches, Documents, Library, tmp) e a pasta do App Group.
        var roots = [URL(fileURLWithPath: NSHomeDirectory()), FileManager.default.temporaryDirectory]
        if let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.app.escalibur.wallet") { roots.append(group) }
        let found = Self.scan(roots, for: Self.coldTraces(cold.id))
        #expect(found.isEmpty, "\(found)")
    }

    @Test("Destravado agora vale como a presenca para abrir a sessao por 30 s; travado, nao vale")
    func presencaDoDestravar() {
        let session = AppSession()
        session.openForTesting(key: SymmetricKey(size: .bits256), metadata: Metadata())
        #expect(session.unlockedRecently(within: ColdConnectModel.unlockGrace))
        session.lock()
        #expect(!session.unlockedRecently(within: ColdConnectModel.unlockGrace))
    }

    @Test("O link: so o da fria liga o pedido, que espera; repetido, nao abre outro")
    func link() throws {
        let requests = ColdOpenRequests()
        #expect(!requests.receive(try #require(URL(string: "https://escaliburwallet.com/seguranca/"))))
        #expect(requests.pendingSince == nil)
        #expect(requests.receive(ColdOpenLink.url))
        let first = try #require(requests.pendingSince)
        #expect(requests.receive(ColdOpenLink.url))
        #expect(requests.pendingSince == first)
        requests.present(.open)
        #expect(requests.pendingSince == nil && requests.presented == .open)
        // Com a tela aberta, outro toque no link nao enfileira outra.
        #expect(requests.receive(ColdOpenLink.url))
        #expect(requests.pendingSince == nil)
    }

    @Test("O link sem pareamento explica; com pareamento so abre ativo e destravado; travado espera o PIN")
    func linkDecide() {
        func state(unlocked: Bool = true, active: Bool = true, paired: Bool? = true) -> ColdOpenGate.State {
            ColdOpenGate.State(unlocked: unlocked, active: active, busy: false, paired: paired, sessionOpen: false, waited: 1)
        }
        #expect(ColdOpenGate.decide(state(paired: false)) == .explainPairing)
        #expect(ColdOpenGate.decide(state()) == .open)
        #expect(ColdOpenGate.decide(state(active: false)) == .wait)
        #expect(ColdOpenGate.decide(state(unlocked: false)) == .wait)
    }

    // MARK: Trocas tiradas sem a nova (pedido de 16/12/2026)

    private static func replacement(_ old: String, wallet: UUID) -> LimitRenewal {
        var record = LimitRenewal(orderID: LimitRenewal.replacementPrefix + old, walletID: wallet, chainID: Chain.base.id,
                                  sellAssetID: Asset.native(.base).id, buyAssetID: Asset.native(.base).id, amountIn: 5, minimumOut: 7,
                                  validFor: 30 * 86_400, expiresAt: .now.addingTimeInterval(3600), venue: .cow)
        record.replacement = LimitRenewal.Replacement(oldOrderID: old, oldVenue: .cow, shownSold: 0)
        return record
    }

    @Test("A troca tirada pelo lote com motivo vira o aviso persistente NA MESMA gravacao; a que fica nao; travado, nada muda")
    func droppedNoticeSameWrite() throws {
        let key = SymmetricKey(size: .bits256)
        let hot = Self.hot()
        var metadata = Metadata()
        metadata.wallets = [hot]
        metadata.selectedWalletID = hot.id
        let gone = "0x" + String(repeating: "a1", count: 56), kept = "0x" + String(repeating: "b2", count: 56)
        metadata.limitRenewals = [Self.replacement(gone, wallet: hot.id), Self.replacement(kept, wallet: hot.id)]
        let session = AppSession()
        Self.startFromNoFile()
        session.openForTesting(key: key, metadata: metadata)
        // A nota da que fica e ignorada: so a antiga de fato tirada.
        try RenewAllRunner.update({ list in list.filter { $0.replacement?.oldOrderID != gone } }, session: session,
                                  notes: [gone.uppercased(): "Executou antes do cancelamento.", kept: "nao"])
        let dropped = session.metadata.droppedReplacements ?? []
        #expect(dropped.map(\.id) == [gone] && dropped.first?.reason == "Executou antes do cancelamento.")
        #expect(dropped.first?.record.amountIn == 5 && dropped.first?.record.minimumOut == 7)
        // No disco, na mesma gravacao: o registro saiu e o aviso entrou.
        let saved = try JSONDecoder().decode(Metadata.self, from: try Self.savedMetadata(key))
        #expect(saved.limitRenewals?.map(\.orderID) == [LimitRenewal.replacementPrefix + kept])
        #expect(saved.droppedReplacements?.map(\.id) == [gone])
        #expect(LimitRenewalCenter.shared.droppedReplacements(session: session).map(\.id) == [gone])
        // Gravacao sem nota (a nova criada): nenhum aviso a mais.
        try RenewAllRunner.update({ _ in [] }, session: session, notes: [:])
        #expect(session.metadata.droppedReplacements?.count == 1)
        // "Dispensar": sai, gravado.
        LimitRenewalCenter.shared.dismissDropped(gone, session: session)
        #expect(try JSONDecoder().decode(Metadata.self, from: try Self.savedMetadata(key)).droppedReplacements?.isEmpty == true)
        session.lock()
        #expect(throws: (any Error).self) { try RenewAllRunner.update({ $0 }, session: session, notes: [gone: "x"]) }
    }

    @Test("A conferencia das trocas tira com aviso gravado junto; a fria nunca vai ao disco")
    func forgetWithNotice() throws {
        let key = SymmetricKey(size: .bits256)
        let hot = Self.hot(), cold = Self.savedCold()
        var metadata = Metadata()
        metadata.wallets = [hot]
        metadata.selectedWalletID = hot.id
        let old = "0x" + String(repeating: "c3", count: 56)
        metadata.limitRenewals = [Self.replacement(old, wallet: hot.id)]
        let session = AppSession()
        Self.startFromNoFile()
        session.openForTesting(key: key, metadata: metadata)
        #expect(LimitRenewalCenter.shared.forgetReplacement(oldOrderID: old, notice: "A rede nao provou.", session: session))
        let saved = try JSONDecoder().decode(Metadata.self, from: try Self.savedMetadata(key))
        #expect(saved.limitRenewals?.isEmpty == true && saved.droppedReplacements?.first?.reason == "A rede nao provou.")
        // O aviso de uma carteira fria fica so na sessao.
        var withCold = session.metadata
        withCold.wallets.append(cold)
        withCold.droppedReplacements?.append(DroppedReplacement(record: Self.replacement("0xdd", wallet: cold.id), reason: "x", at: .now))
        #expect(withCold.persistable(coldIDs: [cold.id]).droppedReplacements?.map(\.id) == [old])
    }

    @Test("O aviso persistente: a mesma antiga substitui, o registro que ficou nunca entra, e a lista tem teto")
    func droppedNoting() {
        let wallet = UUID()
        let records = (0..<70).map { Self.replacement("0x\($0)", wallet: wallet) }
        let notes = Dictionary(uniqueKeysWithValues: records.map { ($0.replacement!.oldOrderID, "motivo") })
        let all = DroppedReplacement.noting(removedFrom: records, to: [], notes: notes, at: .now, in: nil) ?? []
        #expect(all.count == DroppedReplacement.limit && all.last?.id == "0x69")
        let again = DroppedReplacement.noting(removedFrom: [records[69]], to: [], notes: ["0x69": "outro"], at: .now, in: all) ?? []
        #expect(again.count == DroppedReplacement.limit && again.filter { $0.id == "0x69" }.map(\.reason) == ["outro"])
        #expect(DroppedReplacement.noting(removedFrom: records, to: records, notes: notes, at: .now, in: nil)?.isEmpty == true)
        #expect(DroppedReplacement.noting(removedFrom: records, to: [], notes: [:], at: .now, in: nil) == nil)
        // Auditoria do iOS de 17/12/2026, M4: o estado da antiga vem do veredito do Kit, gravado junto (nenhum veredito de
        // retirada de hoje e "cancelada").
        let verdicts = DroppedReplacement.noting(removedFrom: Array(records.prefix(3)), to: [],
                                                 notes: [records[0].replacement!.oldOrderID: CancellationWait.neverBroadcastNotice,
                                                         records[1].replacement!.oldOrderID: CancellationWait.replacementUnproven,
                                                         records[2].replacement!.oldOrderID: "outro"], at: .now, in: nil) ?? []
        #expect(verdicts.map(\.oldOrder) == [.open, .unknown, .unknown])
    }
}

/// O endereco da rede ainda nao lida para outra chave no controle (decisao do dono, 29/11/2026, no lugar da de 15/11/2026): a
/// quente mostra mesmo sem internet, depois da espera da conferencia, e a rede ja lida na hora; a fria espera a rede lida; a
/// marca de outra chave fecha sempre.
@MainActor
@Suite("Receber sem a resposta da rede")
struct ReceiveUncheckedTests {
    private static let xrplAddress = "rKCpPhmuz6uqsU93h69oxgpYhH8sjFzF6p"

    private static func wallet(_ kind: WalletMeta.Kind, origin: WalletMeta.Origin, address: String = ReceiveUncheckedTests.xrplAddress) -> WalletMeta {
        let account = DerivedAccount(chainID: Chain.xrpl.id, path: DerivationPath(components: []), address: address, publicKey: [],
                                     accountXPub: nil)
        return WalletMeta(id: UUID(), name: "Carteira", kind: kind, origin: origin, createdAt: .now, accounts: [account], fingerprint: nil,
                          hasPassphrase: false, backupConfirmedAt: nil)
    }

    private static var hot: WalletMeta { wallet(.phrase(wordCount: 12), origin: .importedPhrase) }
    private static var cold: WalletMeta { wallet(.cold(device: String(repeating: "ab", count: 32)), origin: .cold) }

    @Test("Quente: a rede ainda nao lida aparece depois da espera, e a ja lida na hora; desligada, espera ser ligada")
    func hotRule() {
        var wallet = Self.hot
        #expect(!wallet.controlChecked(on: .xrpl))
        #expect(!wallet.showsReceiveAddress(on: .xrpl, waited: false, chainOff: false))
        #expect(wallet.showsReceiveAddress(on: .xrpl, waited: true, chainOff: false))
        #expect(!wallet.showsReceiveAddress(on: .xrpl, waited: true, chainOff: true))
        wallet.foreignControlRead = [Chain.xrpl.id]
        #expect(wallet.showsReceiveAddress(on: .xrpl, waited: false, chainOff: false))
    }

    @Test("Fria: so a rede lida, e so depois da espera, como antes")
    func coldRule() {
        var wallet = Self.cold
        #expect(!wallet.showsReceiveAddress(on: .xrpl, waited: true, chainOff: false))
        wallet.foreignControlRead = [Chain.xrpl.id]
        #expect(!wallet.showsReceiveAddress(on: .xrpl, waited: false, chainOff: false))
        #expect(wallet.showsReceiveAddress(on: .xrpl, waited: true, chainOff: false))
    }

    @Test("Copiar: a quente sem resposta copia depois da espera; a marca de outra chave nunca; a fria so lida")
    func copy() {
        // Outro endereco: o mesmo, marcado aqui, fecharia tambem a quente (`markedElsewhere`).
        var marked = Self.wallet(.phrase(wordCount: 12), origin: .importedPhrase, address: "rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh")
        marked.foreignControl = [Chain.xrpl.id: ForeignControl(kind: .otherKey)]
        marked.foreignControlRead = [Chain.xrpl.id]
        let hot = Self.hot
        let cold = Self.wallet(.cold(device: String(repeating: "ab", count: 32)), origin: .cold, address: "rPEPPER7kfTD9w2To4CQk6UCfuHM9c6GDY")
        var metadata = Metadata()
        metadata.wallets = [hot, cold, marked]
        metadata.selectedWalletID = hot.id
        let session = AppSession()
        session.openForTesting(key: SymmetricKey(size: .bits256), metadata: metadata)
        defer { session.lock() }
        #expect(session.copyableAddress(hot.id, chains: [.xrpl]) == nil)
        #expect(session.copyableAddress(hot.id, chains: [.xrpl], waited: true) == Self.xrplAddress)
        #expect(session.copyableAddress(cold.id, chains: [.xrpl], waited: true) == nil)
        #expect(session.copyableAddress(marked.id, chains: [.xrpl], waited: true) == nil)
    }
}

/// Re-auditoria do iOS de 17/12/2026 (N5 e M1): a fila das rodadas do "Renovar todas" e a conta do resumo, como o
/// `RenewAllRunner` as usa (a montagem de um bloco de ate 20 por rede, o toque, o resultado de cada rede).
@Suite("Renovar todas: a fila das rodadas e o resumo")
struct RenewAllRoundTests {
    enum Outcome { case sent, expired, notSaved }

    static func line(_ id: String) -> RenewAllOrder {
        RenewAllOrder(id: id, chain: .base, sell: nil, buy: nil, amount: 1, minimum: 1)
    }

    /// As rodadas de uma rede: monta o bloco (ate 20, o resto fica na fila), aplica o resultado, segue ate nao sobrar nada.
    static func run(_ olds: [String], outcomes: [Outcome], chainID: String = "base")
        -> (created: [RenewAllOrder], notCreated: [RenewAllOrder], rounds: Int, round: RenewAllRound) {
        var round = RenewAllRound()
        var next: [String: [String]] = [chainID: olds]
        var created: [RenewAllOrder] = [], notCreated: [RenewAllOrder] = []
        var rounds = 0
        while let ready = Optional(round.next(next)), !ready.isEmpty, rounds < 20 {
            let all = ready[chainID] ?? []
            let block = Array(all.prefix(20))
            round.reset()
            round.carry(Array(all.dropFirst(20)), chainID: chainID)
            let outcome = rounds < outcomes.count ? outcomes[rounds] : .sent
            rounds += 1
            switch outcome {
            case .sent:
                created += block.map(line)
                next = [:]
            case .expired:
                next = [chainID: block]
            case .notSaved:
                notCreated += block.map(line)
                next = [:]
            }
        }
        return (created, notCreated, rounds, round)
    }

    static let fifty = (0..<50).map { "0x\(String($0, radix: 16))" }

    @Test("50 ordens numa rede: tres blocos (20, 20, 10), todas criadas, e o resumo diz 50 de 50")
    func fiftyOneNetwork() {
        let result = Self.run(Self.fifty, outcomes: [])
        #expect(result.rounds == 3 && result.created.count == 50 && !result.round.hasMoreOlds)
        let (notCreated, leftover) = RenewAllRound.tally(created: result.created, notCreated: [], waiting: [], elsewhere: [],
                                                         olds: Self.fifty, line: Self.line)
        #expect(notCreated.isEmpty && leftover.isEmpty)
        let summary = RenewAllSummary(created: result.created, notCreated: notCreated + leftover, waiting: [], skipped: [],
                                      counts: RenewAllCounts(total: 50, cancelled: 50, recreated: result.created.count, left: 0), canRetry: false)
        #expect(summary.counts.recreated == 50 && summary.planned == 50)
    }

    @Test("A rodada vencida nao perde nenhuma: o bloco volta, com o resto da rede atras")
    func expiredRoundLosesNothing() {
        let result = Self.run(Self.fifty, outcomes: [.expired, .sent, .expired])
        #expect(result.rounds == 5 && Set(result.created.map(\.id)) == Set(Self.fifty) && result.created.count == 50)
    }

    @Test("Uma rede com `.notSaved`: o bloco fica de fora com o motivo, o resto da rede segue; criadas + nao criadas = o lote")
    func notSavedKeepsTheRest() {
        let result = Self.run(Self.fifty, outcomes: [.sent, .notSaved])
        #expect(result.created.count == 30 && result.notCreated.count == 20)
        let (notCreated, leftover) = RenewAllRound.tally(created: result.created, notCreated: result.notCreated, waiting: [],
                                                         elsewhere: [], olds: Self.fifty, line: Self.line)
        #expect(result.created.count + notCreated.count + leftover.count == Self.fifty.count)
    }

    @Test("O par nas duas e uma linha, como na lista de ordens abertas; a mesma linha recusada duas vezes conta uma")
    func bothBooksRowsAndDedupe() {
        var pair = Self.line("0xpar")
        pair.orders = 2
        let created = [pair, Self.line("0x1")]
        // A recusada na remontagem e de novo num toque seguinte: uma linha so, com o primeiro motivo.
        var refused = Self.line("0x2")
        refused.notes = ["primeiro"]
        var again = refused
        again.notes = ["segundo"]
        // A que foi criada depois de uma recusa nao conta como nao criada.
        let (notCreated, leftover) = RenewAllRound.tally(created: created, notCreated: [refused, again, Self.line("0x1")], waiting: [],
                                                         elsewhere: [], olds: ["0xpar", "0x1", "0x2", "0x3"], line: Self.line)
        #expect(notCreated.map(\.id) == ["0x2"] && notCreated.first?.notes == ["primeiro"])
        #expect(leftover.map(\.id) == ["0x3"])
        let summary = RenewAllSummary(created: created, notCreated: notCreated + leftover, waiting: [], skipped: [],
                                      counts: RenewAllCounts(total: 4, cancelled: 4, recreated: created.count, left: 0), canRetry: true)
        // 4 linhas no lote (o par conta uma): 2 criadas + 2 nao criadas.
        #expect(summary.planned == 4 && summary.counts.recreated == 2)
    }

    @Test("Passada final: nesta versao nenhuma troca tirada oferece Criar de novo (a vencida de 24 h e desconhecida)")
    func noRecreateThisRelease() {
        var record = LimitRenewal(orderID: LimitRenewal.replacementPrefix + "0xaa", walletID: UUID(), chainID: Chain.base.id,
                                  sellAssetID: Asset.native(.base).id, buyAssetID: Asset.native(.base).id, amountIn: 5, minimumOut: 7,
                                  validFor: 7 * 86_400, expiresAt: .now, venue: .cow)
        record.replacement = LimitRenewal.Replacement(oldOrderID: "0xaa", oldVenue: .cow, shownSold: 0)
        let dropped = DroppedReplacement.noting(removedFrom: [record], to: [], notes: ["0xaa": CancellationWait.replacementExpired],
                                                at: .now, in: nil) ?? []
        #expect(dropped.first?.oldOrder == .unknown)
    }

    @Test("A fila: cada antiga uma vez, a rede que nao montou sai com o que tinha, e o pedido seguinte poe as de agora primeiro")
    func queueBasics() {
        var round = RenewAllRound()
        round.carry(["0xA", "0xb"], chainID: "base")
        round.carry(["0xa", "0xc"], chainID: "base")
        round.carry(["0xd"], chainID: "arbitrum")
        #expect(round.count == 4)
        #expect(round.next(["base": ["0xz"]])["base"] == ["0xz", "0xA", "0xb", "0xc"])
        #expect(round.drop("arbitrum") == ["0xd"] && round.next([:])["arbitrum"] == nil)
        round.reset()
        #expect(!round.hasMoreOlds && round.next([:]).isEmpty)
    }

    @Test("Auditoria 2 (item 3): o andamento conta as respondidas e so sobe, mesmo com as contagens chegando fora de ordem")
    func outOfOrderCreateCounts() {
        var round = RenewAllRound()
        // O trilho da CoW (4 ao mesmo tempo): a 3 chega antes da 1 e da 2.
        #expect(round.noteCreated(chainID: "base", done: 3, total: 8) == .init(done: 3, total: 8))
        #expect(round.noteCreated(chainID: "base", done: 1, total: 8) == .init(done: 3, total: 8))
        #expect(round.noteCreated(chainID: "base", done: 2, total: 8) == .init(done: 3, total: 8))
        #expect(round.noteCreated(chainID: "arbitrum", done: 1, total: 2) == .init(done: 1, total: 2))
        #expect(round.createdSoFar == .init(done: 4, total: 10))
        #expect(round.noteCreated(chainID: "base", done: 5, total: 8).done == 5)
        // Nunca acima do total, e a rede termina com a ultima resposta, chegue ela quando chegar.
        #expect(round.noteCreated(chainID: "base", done: 9, total: 8) == .init(done: 8, total: 8))
        #expect(round.noteCreated(chainID: "base", done: 7, total: 8) == .init(done: 8, total: 8))
        #expect(round.noteCreated(chainID: "arbitrum", done: 2, total: 2) == .init(done: 2, total: 2))
        #expect(round.createdSoFar == .init(done: 10, total: 10))
        // A fila das antigas nao mexe nas contas, e um envio novo comeca do zero.
        round.reset()
        #expect(round.createdSoFar == .init(done: 10, total: 10))
        round.resetCreateCounts()
        #expect(round.createdSoFar == .init() && round.createCounts.isEmpty)
    }

    @Test("Auditoria 2 (item 6): a linha que a 1inch adiou espera com o motivo, entra sozinha no bloco seguinte e nunca e nao criada")
    func rateLimitedDeferralStaysWaiting() {
        let olds = ["0x0", "0xA", "0xb", "0xc"]
        var round = RenewAllRound()
        // A montagem: 0x0 no bloco; 0xA e 0xb adiadas pela 1inch (429); 0xc alem do bloco (o prazo da montagem).
        round.reset()
        round.carry(["0xA", "0xb"], chainID: "base", limited: true)
        round.carry(["0xc"], chainID: "base")
        #expect(round.count == 3 && round.limitedCount == 2)
        #expect(round.waitingForOneInch(olds) == ["0xA", "0xb"])
        #expect(round.waitingForOneInch(["0xa"]) == ["0xa"])
        // O resumo (o lote parou antes): as adiadas esperam, fora das nao criadas e da conta "nao saiu nesta rodada".
        let created = [Self.line("0x0")]
        let limited = round.waitingForOneInch(olds).map(Self.line)
        let (notCreated, leftover) = RenewAllRound.tally(created: created, notCreated: [Self.line("0xb")], waiting: limited, elsewhere: [],
                                                         olds: olds, line: Self.line)
        #expect(notCreated.isEmpty && leftover.map(\.id) == ["0xc"])
        let summary = RenewAllSummary(created: created, notCreated: notCreated + leftover, waiting: [], skipped: [],
                                      counts: RenewAllCounts(total: 4, cancelled: 4, recreated: 1, left: 0), canRetry: true, limited: limited)
        #expect(summary.planned == 4 && summary.limited.count == 2)
        // Segue sozinha: o pedido seguinte as leva, e a montagem nova (que as montou) tira a marca.
        #expect(round.next([:])["base"] == ["0xA", "0xb", "0xc"])
        round.reset()
        #expect(round.waitingForOneInch(olds).isEmpty && round.limitedCount == 0)
        // O envio parado pela 1inch alem da paciencia: as nao tentadas voltam para a fila com a marca, sem repetir.
        round.carry(["0xA"], chainID: "base", limited: true)
        round.carry(["0xa", "0xb"], chainID: "base", limited: true)
        #expect(round.next([:])["base"] == ["0xA", "0xb"] && round.limitedCount == 2)
        // A rede que nao montou sai da fila com elas, e a marca vai junto.
        #expect(round.drop("base") == ["0xA", "0xb"] && round.waitingForOneInch(olds).isEmpty)
    }
}
