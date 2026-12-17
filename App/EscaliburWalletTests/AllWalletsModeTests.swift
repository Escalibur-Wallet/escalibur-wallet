import CryptoKit
import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburWallet

/// "Todas as carteiras": uma marca nos ajustes, nao uma carteira. A escolhida continua sendo uma carteira de verdade; so a
/// escolha do Enviar e do Receber do modo a troca sem sair do modo, e toda outra escolha sai.
@MainActor
@Suite(.serialized)
struct AllWalletsModeTests {
    static func wallet(_ name: String, kind: WalletMeta.Kind = .phrase(wordCount: 12), passphrase: Bool = false) -> WalletMeta {
        var wallet = WalletMeta(id: UUID(), name: name, kind: kind, origin: kind == .phrase(wordCount: 12) ? .importedPhrase : .watch,
                                createdAt: .now, accounts: [], fingerprint: nil, hasPassphrase: passphrase, backupConfirmedAt: .now)
        // A conferencia do dia ja feita: escolher a carteira no teste nao agenda consulta nenhuma.
        wallet.foreignControlCheckedAt = .now
        return wallet
    }

    static func session(_ wallets: [WalletMeta]) -> AppSession {
        var metadata = Metadata()
        metadata.wallets = wallets
        metadata.selectedWalletID = wallets.first?.id
        let session = AppSession()
        // Sem o arquivo de outra chave: a gravacao por cima dele recusaria (`IndexCipher.StaleKey`).
        MetadataStore.deleteFile()
        session.openForTesting(key: SymmetricKey(size: .bits256), metadata: metadata)
        return session
    }

    @Test("O modo so vale com duas carteiras ou mais, e grava")
    func needsTwoWallets() {
        let a = Self.wallet("A")
        let single = Self.session([a])
        single.setAllWallets(true)
        // Com uma carteira so, a marca nem fica gravada: ela ligaria o modo sozinha com a proxima (auditoria de 17/12/2026, L3).
        #expect(single.metadata.settings.allWallets == nil)
        #expect(!single.allWalletsMode)
        single.lock()

        let b = Self.wallet("B")
        let session = Self.session([a, b])
        session.setAllWallets(true)
        #expect(session.allWalletsMode)
        #expect(session.selectedWallet?.id == a.id)
        session.setAllWallets(false)
        #expect(!session.allWalletsMode && session.metadata.settings.allWallets == nil)
        session.lock()
    }

    @Test("Cada escolha por outro caminho que o Enviar e o Receber do modo sai do modo")
    func programmaticSelectionLeavesTheMode() throws {
        let a = Self.wallet("A"), b = Self.wallet("B")
        let session = Self.session([a, b])

        // A escolha do Enviar e do Receber do modo: a carteira passa a ser a de baixo, e o modo fica.
        session.setAllWallets(true)
        session.select(b, keepingAllWallets: true)
        #expect(session.allWalletsMode && session.selectedWallet?.id == b.id)

        // Trocar de carteira na lista.
        session.select(a)
        #expect(!session.allWalletsMode && session.selectedWallet?.id == a.id)

        // A carteira de so observar adicionada passa a ser a escolhida.
        session.setAllWallets(true)
        let watched = try session.addWatchWallet(chain: .ethereum, address: "0x000000000000000000000000000000000000dEaD", name: "Observada")
        #expect(!session.allWalletsMode && session.selectedWallet?.id == watched.id)

        // Escolher a mesma carteira de novo tambem sai: o toque numa linha da lista e "esta carteira".
        session.setAllWallets(true)
        session.select(watched)
        #expect(!session.allWalletsMode)
        session.lock()
    }

    @Test("Abaixo de duas carteiras, o modo sai e a marca tambem (L3)")
    func modeLeavesBelowTwoWallets() async throws {
        let a = Self.wallet("A")
        let session = Self.session([a])
        let watched = try session.addWatchWallet(chain: .ethereum, address: "0x000000000000000000000000000000000000dEaD", name: "Observada")
        session.setAllWallets(true)
        #expect(session.allWalletsMode)
        try await session.remove(watched, credential: nil)
        #expect(session.metadata.settings.allWallets == nil)
        #expect(!session.allWalletsMode && session.selectedWallet?.id == a.id)
        session.lock()
    }

    @Test("Escolher outra carteira para a leitura da anterior (M2), e travado nada muda (L4)")
    func selectStopsThePreviousRead() async {
        let a = Self.wallet("A"), b = Self.wallet("B")
        let session = Self.session([a, b])
        let portfolio = Portfolio()
        var changes = 0
        session.onWalletChange = {
            changes += 1
            portfolio.cancelRead()
        }
        let job = Task { await portfolio.refresh(a, session: session) }
        await Task.yield()
        #expect(portfolio.loading)
        session.select(b)
        #expect(changes == 1)
        #expect(!portfolio.loading)
        await job.value
        #expect(!portfolio.loading)
        // A mesma carteira de novo nao e troca.
        session.select(b)
        #expect(changes == 1)
        session.lock()
        session.select(a)
        #expect(changes == 1)
    }

    @Test("A leitura pedida no meio de outra, para a carteira da tela, nao se perde (L1)")
    func pendingReadForTheShownWallet() {
        let read = UUID(), shown = UUID()
        #expect(Portfolio.followUp(pending: true, read: read, shown: shown) == shown)
        #expect(Portfolio.followUp(pending: true, read: read, shown: read) == nil)
        #expect(Portfolio.followUp(pending: false, read: read, shown: shown) == nil)
        #expect(Portfolio.followUp(pending: true, read: read, shown: nil) == nil)
    }

    @Test("Com uma carteira silenciosa por baixo do modo, o puxar nao le carteira nenhuma (M1)")
    func sweepRefusedWithSilentUnderlying() {
        let hidden = Self.wallet("Com passphrase", passphrase: true), plain = Self.wallet("Frase")
        let session = Self.session([hidden, plain])
        session.setAllWallets(true)
        #expect(session.allWalletsMode && session.selectedWallet?.id == hidden.id)
        let loader = AllWalletsLoader.shared
        loader.cancel()
        #expect(loader.sweep(session: session, portfolio: Portfolio()) == .silentUnderlying)
        #expect(!loader.running && loader.reading == nil)
        #expect(AllWalletsLoader.refusesSweep(underlying: hidden))
        #expect(!AllWalletsLoader.refusesSweep(underlying: plain))
        // A silenciosa por baixo nao espera por ela mesma; sem leitura nenhuma, nenhuma espera.
        #expect(!loader.mustWait(before: hidden, session: session, portfolio: Portfolio()))
        session.lock()
    }
}

/// A leitura do puxar para atualizar de "Todas as carteiras" so consulta juntas as carteiras que assinam e nao sao silenciosas:
/// nunca a com passphrase (quente ou fria), a fria ou a de so observar.
struct AllWalletsSweepSetTests {
    @Test func sweepSetLeavesOutSilentAndObserveOnlyWallets() {
        func wallet(_ name: String, _ kind: WalletMeta.Kind, passphrase: Bool = false, coldPassphrase: Bool? = nil) -> WalletMeta {
            var wallet = WalletMeta(id: UUID(), name: name, kind: kind, origin: .importedPhrase, createdAt: .now, accounts: [],
                                    fingerprint: nil, hasPassphrase: passphrase, backupConfirmedAt: .now)
            wallet.coldPassphrase = coldPassphrase
            return wallet
        }
        let plain = wallet("Frase", .phrase(wordCount: 12))
        let other = wallet("Outra", .phrase(wordCount: 24))
        let hidden = wallet("Com passphrase", .phrase(wordCount: 12), passphrase: true)
        let watched = wallet("Observada", .watch(chainID: "ethereum"))
        let device = String(repeating: "ab", count: 32)
        let cold = wallet("Fria", .cold(device: device))
        let coldHidden = wallet("Fria com passphrase", .cold(device: device), coldPassphrase: true)
        let set = AllWalletsLoader.sweepSet([plain, hidden, watched, cold, other, coldHidden])
        #expect(set.map(\.name) == ["Frase", "Outra"])
        #expect(set.allSatisfy { $0.signs && !$0.silentWallet })
    }

    @Test func recentReadIsSkipped() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        func cache(_ age: TimeInterval) -> [String: ChainBalance] {
            ["ethereum": ChainBalance(chainID: "ethereum", holdings: [], accountExists: true, unknownTokenCount: 0, fetchedAt: now.addingTimeInterval(-age))]
        }
        #expect(AllWalletsLoader.readRecently(cache(30), now: now))
        #expect(!AllWalletsLoader.readRecently(cache(90), now: now))
        #expect(!AllWalletsLoader.readRecently(nil, now: now))
    }

    /// Os cartoes abertos embaixo de "Ativos" valem ate travar: o travar (`forget`) fecha, e nada disso e gravado.
    @MainActor @Test func lockClosesTheWalletCards() {
        let loader = AllWalletsLoader.shared
        loader.showsWallets = true
        loader.cancel()
        #expect(loader.showsWallets)
        loader.forget()
        #expect(!loader.showsWallets)
        #expect(loader.failed.isEmpty)
    }
}
