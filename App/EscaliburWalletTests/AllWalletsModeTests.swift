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
        #expect(single.metadata.settings.allWallets == true)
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
}

/// A leitura do puxar para atualizar de "Todas as carteiras" so consulta juntas as carteiras que o aviso de recebimento ja le
/// juntas: nunca a com passphrase (quente ou fria), a fria ou a de so observar.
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
        // O mesmo conjunto que o aviso de recebimento ja le junto (sem a exigencia da copia conferida, que so decide receber).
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
