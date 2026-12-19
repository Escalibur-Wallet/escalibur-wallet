import CryptoKit
import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburWallet

/// Um arquivo de metadados gravado pela versao 1.0 tem de abrir em toda versao depois
/// dela. O Codable sintetizado ignora valor padrao: um campo novo nao opcional faria o
/// arquivo antigo falhar com `keyNotFound`, e o dono cairia em "Nao foi possivel
/// destravar" sem saida alem de apagar tudo. Campo novo entra como opcional (ou com
/// decodificacao propria), e este teste pega quem esquecer.
@Suite("Metadados da 1.0 abrem nas versoes seguintes")
struct MetadataCompatibilityTests {
    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/metadados-1.0.json")

    @Test("O arquivo da 1.0 decodifica, com os campos que ele tinha")
    func decodesVersionOne() throws {
        let data = try Data(contentsOf: Self.fixture)
        let metadata = try JSONDecoder().decode(Metadata.self, from: data)
        #expect(metadata.wallets.count == 2)
        #expect(metadata.wallets[0].name == "Carteira principal")
        #expect(metadata.wallets[0].accounts.first?.chainID == "ethereum")
        #expect(metadata.wallets[1].isWatchOnly)
        #expect(metadata.contacts.first?.tag == "123")
        #expect(metadata.settings.currency == "usd")
        #expect(metadata.settings.voice.enabled)
        #expect(metadata.sentTo["ethereum"]?.count == 1)
        #expect(metadata.balanceCache.values.first?["ethereum"]?.accountExists == true)
        #expect(metadata.quoteCache["bitcoin"]?.price == 100_000)
        #expect(metadata.pendingEVM?.values.first?.first?.nonce == 7)
        #expect(metadata.responsibilityAccepted == nil)
        #expect(metadata.responsibilityVersion == nil)
    }

    /// c-221 (auditoria, L2): a marca da troca EVM sem prazo tirada da fila e opcional (o arquivo da 1.0 abre sem ela), a do
    /// registro (`noDeadlineSwap`) tambem, e o aviso so sai na conta EVM marcada, ate a janela fechar.
    @Test("A marca da troca presa: opcional, e o aviso so na conta EVM marcada")
    @MainActor func stuckSwapMarker() throws {
        let data = try Data(contentsOf: Self.fixture)
        var metadata = try JSONDecoder().decode(Metadata.self, from: data)
        #expect(metadata.stuckSwaps == nil)
        #expect(metadata.pendingEVM?.values.first?.first?.noDeadlineSwap == nil)
        let wallet = UUID()
        let now = Date()
        metadata.stuckSwaps = [StuckSwap(wallet: wallet, chainID: Chain.ethereum.id, address: "0xabc", hash: "0x01", at: now)]
        let again = try JSONDecoder().decode(Metadata.self, from: JSONEncoder().encode(metadata))
        #expect(again.stuckSwaps == metadata.stuckSwaps)
        let session = AppSession()
        MetadataStore.deleteFile()
        session.openForTesting(key: SymmetricKey(size: .bits256), metadata: again)
        #expect(NonceQueue.stuckSwapWarning(session, wallet: wallet, chain: .ethereum, address: "0xABC", now: now)?.contains("Uma troca antiga desta conta") == true)
        #expect(NonceQueue.stuckSwapWarning(session, wallet: wallet, chain: .base, address: "0xabc", now: now) == nil)
        #expect(NonceQueue.stuckSwapWarning(session, wallet: wallet, chain: .ethereum, address: "0xabc", now: now.addingTimeInterval(StuckSwaps.window + 1)) == nil)
    }

    /// Auditoria do iOS de 17/12/2026: as trocas tiradas sem a nova (`droppedReplacements`) e o estado da antiga (`oldState`).
    /// O arquivo de antes (a 1.0, o build 26 com as trocas e sem a lista) abre; o que o build de agora grava abre no de antes
    /// (o campo novo e ignorado); a entrada gravada sem o estado abre como desconhecida (sem "Criar de novo").
    @Test("As trocas tiradas sem a nova: o arquivo de antes abre, e o de agora abre no build de antes")
    func droppedReplacementsBothWays() throws {
        var record = LimitRenewal(orderID: LimitRenewal.replacementPrefix + "0xaa", walletID: UUID(), chainID: Chain.base.id,
                                  sellAssetID: Asset.native(.base).id, buyAssetID: Asset.native(.base).id, amountIn: 5, minimumOut: 7,
                                  validFor: 7 * 86_400, expiresAt: Date(timeIntervalSince1970: 1_900_000_000), venue: .cow)
        record.replacement = LimitRenewal.Replacement(oldOrderID: "0xaa", oldVenue: .cow, shownSold: 0)
        // O build 26: a troca em curso gravada, sem a lista das tiradas.
        var build26 = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: Self.fixture))
        build26.limitRenewals = [record]
        var json = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(build26)) as? [String: Any] ?? [:]
        json["droppedReplacements"] = nil
        let opened = try JSONDecoder().decode(Metadata.self, from: try JSONSerialization.data(withJSONObject: json))
        #expect(opened.limitRenewals?.first?.replacement?.oldOrderID == "0xaa")
        #expect(opened.droppedReplacements == nil)

        // O build de agora grava o estado; a entrada sem ele (gravada antes) abre como desconhecida.
        var now = opened
        now.droppedReplacements = [
            DroppedReplacement(record: record, reason: "a", at: Date(timeIntervalSince1970: 1_800_000_000), oldState: RenewOldOrderState.cancelled.rawValue),
            DroppedReplacement(record: record, reason: "b", at: Date(timeIntervalSince1970: 1_800_000_000)),
            // Auditoria 8, F2: a do "Desistir" (`gaveUp`); as gravadas antes leem nil (nao).
            DroppedReplacement(record: record, reason: "c", at: Date(timeIntervalSince1970: 1_800_000_000), gaveUp: true),
        ]
        let saved = try JSONEncoder().encode(now)
        let back = try JSONDecoder().decode(Metadata.self, from: saved)
        #expect(back.droppedReplacements?.map(\.oldOrder) == [.cancelled, .unknown, .unknown])
        #expect(back.droppedReplacements?.map(\.givenUp) == [false, false, true])
        // Um estado que um build futuro escrever (desconhecido aqui) nao quebra a abertura: vira desconhecido.
        var future = try JSONSerialization.jsonObject(with: saved) as? [String: Any] ?? [:]
        var entries = future["droppedReplacements"] as? [[String: Any]] ?? []
        entries[0]["oldState"] = "algum-estado-novo"
        future["droppedReplacements"] = entries
        let later = try JSONDecoder().decode(Metadata.self, from: try JSONSerialization.data(withJSONObject: future))
        #expect(later.droppedReplacements?.first?.oldOrder == .unknown)

        // O build de antes (a entrada sem `oldState`) le o que o de agora grava: o campo a mais e ignorado.
        struct BeforeDropped: Decodable { let record: LimitRenewal; let reason: String; let at: Date }
        struct BeforeMetadata: Decodable { let droppedReplacements: [BeforeDropped]? }
        let before = try JSONDecoder().decode(BeforeMetadata.self, from: saved)
        #expect(before.droppedReplacements?.map(\.reason) == ["a", "b", "c"])
    }

    /// No ator principal: `ResponsibilityView.version` e de uma View, isolada nele.
    @MainActor
    @Test("O aceite de responsabilidade grava e volta: data e versao do texto")
    func responsibilityRoundTrip() throws {
        var metadata = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: Self.fixture))
        let when = Date(timeIntervalSince1970: 1_790_000_900)
        metadata.responsibilityAccepted = when
        metadata.responsibilityVersion = ResponsibilityView.version
        let back = try JSONDecoder().decode(Metadata.self, from: JSONEncoder().encode(metadata))
        #expect(back.responsibilityAccepted == when)
        #expect(back.responsibilityVersion == ResponsibilityView.version)
        #expect(back.wallets == metadata.wallets)
    }

    /// "Todas as carteiras" (17/12/2026): o arquivo de antes abre com o modo desligado, e o ligado vai e volta; o build de antes
    /// abre o que o de agora grava (o campo a mais e ignorado).
    @Test("Todas as carteiras: o arquivo de antes abre desligado, e o ligado vai e volta")
    func allWalletsRoundTrip() throws {
        var metadata = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: Self.fixture))
        #expect(metadata.settings.allWallets == nil)
        metadata.settings.allWallets = true
        let saved = try JSONEncoder().encode(metadata)
        let back = try JSONDecoder().decode(Metadata.self, from: saved)
        #expect(back.settings.allWallets == true)
        #expect(back.settings.currency == metadata.settings.currency && back.wallets == metadata.wallets)
        struct BeforeSettings: Decodable { let currency: String; let hideBalances: Bool }
        struct BeforeMetadata: Decodable { let settings: BeforeSettings }
        #expect(try JSONDecoder().decode(BeforeMetadata.self, from: saved).settings.currency == metadata.settings.currency)
    }

    @Test("Moedas custom e outros tokens: o arquivo da 1.0 abre sem eles, e eles vao e voltam")
    func customAssetsRoundTrip() throws {
        var metadata = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: Self.fixture))
        #expect(metadata.customAssets == nil && metadata.customTokens.isEmpty)
        let cached = try #require(metadata.balanceCache.values.first?["ethereum"])
        #expect(cached.unlisted == nil && cached.unknownTokenCount == 2)
        let custom = CustomToken.asset(chain: .base, kind: .token(contract: "0xd77cD3531c306204069684F48Af23F1213FE0165"), symbol: "OpenAI",
                                       name: "OpenAI", decimals: 18)
        metadata.customAssets = [custom]
        let found = UnlistedHolding(
            asset: Asset(chainID: "base", kind: .token(contract: "0x53f2f8629585F397EF0cb8395325C673F86F272b"), symbol: "www.badrp.co",
                         name: "Reward", decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered),
            amount: BigUInt(7), reasons: [.link, .bait]
        )
        let walletID = try #require(metadata.balanceCache.keys.first)
        metadata.balanceCache[walletID]?["base"] = ChainBalance(
            chainID: "base", holdings: [Holding(asset: custom, amount: BigUInt(9))], accountExists: true, unknownTokenCount: 0,
            fetchedAt: Date(timeIntervalSince1970: 1_790_000_000), unlisted: [found]
        )
        let back = try JSONDecoder().decode(Metadata.self, from: JSONEncoder().encode(metadata))
        #expect(back.customAssets == [custom] && back.customTokens.first?.isCustom == true)
        let base = try #require(back.balanceCache[walletID]?["base"])
        #expect(base.unlisted == [found] && base.unknownTokenCount == 1)
        #expect(base.holdings.first?.asset == custom)
    }

    /// A conta da porta de criar com passphrase zera depois de um dia sem tentar, medido no
    /// relogio monotono do mesmo boot (B1, 25/10/2026). A conta gravada antes abre sem os campos novos.
    @Test("A conta de criar com passphrase zera so depois de um dia, no mesmo boot")
    func creationGuardForgetsAfterADay() throws {
        let old = try JSONDecoder().decode(PassphraseGuard.self, from: Data(#"{"failures":3}"#.utf8))
        #expect(old.failures == 3 && old.lastAttemptUptime == nil)
        var state = PassphraseGuard(failures: 10)
        state.markAttempt()
        #expect(!state.idle(for: 24 * 3600))
        state.lastAttemptUptime = PINPolicy.uptime - 25 * 3600
        #expect(state.idle(for: 24 * 3600) == (PINPolicy.bootSession != PINPolicy.unknownBoot))
        // De outro boot nao da para medir: a conta segue.
        state.lastAttemptBoot = Hex.encode([UInt8](repeating: 7, count: 16))
        if PINPolicy.bootSession != PINPolicy.unknownBoot { #expect(!state.idle(for: 24 * 3600)) }
    }

    /// Gera o arquivo uma vez, na versao 1.0: `ESCALIBUR_GRAVAR_METADADOS=1`. Depois
    /// disso o arquivo fica congelado no repositorio e nunca mais e regravado.
    @Test("Gerador do arquivo da 1.0", .enabled(if: ProcessInfo.processInfo.environment["ESCALIBUR_GRAVAR_METADADOS"] == "1"))
    func writeVersionOne() throws {
        let account = DerivedAccount(chainID: "ethereum", path: DefaultPaths.path(for: .ethereum),
                                     address: "0x9858EfFD232B4033E47d90003D41EC34EcaEda94", publicKey: [UInt8](repeating: 2, count: 33), accountXPub: nil)
        var main = WalletMeta(id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!, name: "Carteira principal",
                              kind: .phrase(wordCount: 12), origin: .created, createdAt: Date(timeIntervalSince1970: 1_790_000_000),
                              accounts: [account], fingerprint: "73c5da0a", hasPassphrase: false)
        main.backupConfirmedAt = Date(timeIntervalSince1970: 1_790_000_100)
        main.envelopeSealedAt = Date(timeIntervalSince1970: 1_790_000_200)
        main.hiddenAssetIDs = ["ethereum:0xdead"]
        main.utxoUsage = ["bitcoin": UTXOUsage(receiveUsed: 3, changeUsed: 1)]
        let watch = WalletMeta(id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!, name: "Acompanhar",
                               kind: .watch(chainID: "ethereum"), origin: .watch, createdAt: Date(timeIntervalSince1970: 1_790_000_300),
                               accounts: [account], fingerprint: nil, hasPassphrase: false)
        var metadata = Metadata()
        metadata.wallets = [main, watch]
        metadata.selectedWalletID = main.id
        metadata.contacts = [Contact(id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!, name: "Exchange",
                                     chainID: "xrpl", address: "rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh", tag: "123")]
        metadata.settings.currency = "usd"
        metadata.settings.totalUnit = "btc"
        metadata.settings.favoriteCoins = ["solana"]
        metadata.settings.hideBalances = true
        metadata.settings.autoLockSeconds = 30
        metadata.settings.disabledChainIDs = ["celo"]
        metadata.settings.voice.enabled = true
        metadata.settings.voice.onSendAboveFiat = 1000
        metadata.sentTo = ["ethereum": ["0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"]]
        let balance = try JSONDecoder().decode(ChainBalance.self, from: Data(
            #"{"chainID":"ethereum","holdings":[],"accountExists":true,"unknownTokenCount":2,"fetchedAt":780000000}"#.utf8))
        metadata.balanceCache = [main.id: ["ethereum": balance]]
        metadata.quoteCache = ["bitcoin": try JSONDecoder().decode(Quote.self, from: Data(#"{"price":100000,"change24h":1.5}"#.utf8))]
        metadata.cachedAt = Date(timeIntervalSince1970: 1_790_000_400)
        metadata.pendingEVM = [NonceQueue.key(wallet: main.id, chain: .ethereum, address: account.address):
                                [PendingEVMTransaction(nonce: 7, hash: "0xabc", sentAt: Date(timeIntervalSince1970: 1_790_000_500))]]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(metadata).write(to: Self.fixture)
    }
}
