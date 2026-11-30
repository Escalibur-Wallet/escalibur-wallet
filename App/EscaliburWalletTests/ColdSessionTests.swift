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
        do {
            try await ColdServices.credentials.save(ColdPairingRecord(deviceStaticPublicKey: probeDevice, hostStaticPrivateKey: host, credential: [1]))
            try? await ColdServices.credentials.remove(deviceStaticPublicKey: probeDevice)
            return false
        } catch StoreError.unexpected(errSecMissingEntitlement) {
            return true
        } catch {
            return false
        }
    }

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
        try await ColdServices.credentials.save(record)
        defer { Task { try? await ColdServices.credentials.remove(deviceStaticPublicKey: Self.device) } }

        let session = AppSession()
        session.openForTesting(key: key, metadata: Self.legacyMetadata(hot: hot, cold: cold))
        session.migrateSavedColdWallets()
        ColdServices.keyChanged(key)
        #expect(session.metadata.wallets.map(\.id) == [hot.id])
        #expect(try await ColdServices.credentials.pairingRecords().contains { $0.deviceStaticPublicKey == Self.device })
        session.lock()
    }

    @Test("Migracao: a fria gravada sai da lista e do disco com o que era dela; a quente fica; os arquivos saem")
    func migracao() async throws {
        let key = SymmetricKey(size: .bits256)
        let hot = Self.hot(), cold = Self.savedCold()
        try Self.writeLegacyFiles()

        let session = AppSession()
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
        session.openForTesting(key: key, metadata: metadata)
        let cold = try openColdSession(session)
        session.metadata.balanceCache[cold.id] = Self.balance([Self.coldOnlyToken])
        session.endColdSession()
        #expect(session.coldSession == nil)
        #expect(session.selectedWallet?.id == hot.id)
        #expect(session.metadata.balanceCache[cold.id] == nil)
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
