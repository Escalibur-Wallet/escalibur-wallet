import CryptoKit
import EscaliburChains
import EscaliburCore
import EscaliburEngines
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
        session.lock()
    }
}

/// Re-auditoria de 17/12/2026: so a carteira aberta e consultada, tambem pelo detalhe de uma linha da Atividade de todas, e a
/// troca de carteira para o historico da anterior como para o saldo.
@MainActor
@Suite(.serialized)
struct AllWalletsReauditTests {
    static func ethAccount() -> DerivedAccount {
        DerivedAccount(chainID: "ethereum", path: DerivationPath(components: []), address: "0x000000000000000000000000000000000000dEaD",
                       publicKey: [], accountXPub: nil)
    }

    static func received() -> ActivityEntry {
        ActivityEntry(id: "received-ethereum-0x01", chainID: "ethereum", direction: .received, asset: .native(.ethereum), amount: BigUInt(1),
                      counterparty: nil, date: .now, status: .confirmed, fee: nil,
                      hash: "0x" + String(repeating: "01", count: 32), suspicious: false)
    }

    @Test("O detalhe de uma linha de outra carteira nao confere o recebimento na rede (M-A)")
    func verifyRunsOnlyForTheOpenWallet() async {
        var other = AllWalletsModeTests.wallet("Outra")
        other.accounts = [Self.ethAccount()]
        let open = UUID()
        var reads = 0
        let skipped = await ActivityDetailView.verification(entry: Self.received(), wallet: other, walletID: other.id, selected: open) { _, _, _ in
            reads += 1
            return .confirmed(confirmations: 3)
        }
        #expect(skipped == .notOpen)
        #expect(reads == 0)
        // A linha da carteira aberta (a de baixo do modo, ou fora do modo sem carteira) confere.
        let checked = await ActivityDetailView.verification(entry: Self.received(), wallet: other, walletID: other.id, selected: other.id) { _, _, _ in
            reads += 1
            return .confirmed(confirmations: 3)
        }
        #expect(checked == .confirmed(3) && reads == 1)
        let screen = await ActivityDetailView.verification(entry: Self.received(), wallet: other, walletID: nil, selected: other.id) { _, _, _ in
            reads += 1
            return .notFound
        }
        #expect(screen == .notFound && reads == 2)
        // A logo pelo contrato segue a mesma regra.
        #expect(ActivityMerge.notOpen(other.id, selected: open))
        #expect(!ActivityMerge.notOpen(other.id, selected: other.id))
        #expect(!ActivityMerge.notOpen(nil, selected: open))
    }

    @Test("Trocar de carteira para a leitura do historico da anterior na hora, sem nova tentativa depois (M-B)")
    func walletChangeStopsTheHistoryRead() async {
        var a = AllWalletsModeTests.wallet("A")
        a.accounts = [Self.ethAccount()]
        let hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        let session = AllWalletsModeTests.session([a, hidden])
        let feed = ActivityFeed()
        // O que a RootView liga em `onWalletChange`.
        session.onWalletChange = { feed.cancelRead() }
        AllWalletsLoader.shared.cancel()
        WalletSwitchGap.shared.reset()
        // Sem rede: cada leitura falha na hora e espera 2 s pela nova tentativa, com o historico ainda lendo.
        HTTPClient.shared.beginQuiet()
        defer { HTTPClient.shared.endQuiet() }
        let job = Task { await feed.load(a, disabled: [], session: session) }
        var waited = 0
        while !feed.loading, waited < 400 {
            try? await Task.sleep(for: .milliseconds(5))
            waited += 1
        }
        #expect(feed.loading)
        // Abrir a silenciosa nao espera: a troca para a leitura da anterior na hora.
        session.select(hidden)
        #expect(session.selectedWallet?.id == hidden.id)
        #expect(!feed.loading && feed.remaining == 0)
        await job.value
        #expect(!feed.loading)
        // A nova tentativa de 2 s nao saiu depois, e a leitura parada nao gravou nada da anterior.
        #expect(session.metadata.activityFetched?[a.id] == nil)
        session.lock()
    }

    @MainActor
    final class FakeClock {
        var now = Date(timeIntervalSince1970: 1_900_000_000)
        var slept: [TimeInterval] = []
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    @Test("De ou para uma silenciosa, o primeiro pedido da nova espera 1,5 s do ultimo da anterior; entre comuns, nada")
    func switchGapWaitsOnlyAroundSilentWallets() async throws {
        let gap = WalletSwitchGap()
        let clock = FakeClock()
        gap.now = { clock.now }
        // Sem dormir de verdade: a espera so anda o relogio de mentira.
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
        }
        let a = AllWalletsModeTests.wallet("A"), b = AllWalletsModeTests.wallet("B")
        let hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        // A primeira leitura do app: nada antes, nenhuma espera.
        let pa = try #require(await gap.clear(for: a))
        gap.ended(pa)
        // Entre duas que nao sao silenciosas: nenhuma espera, como hoje.
        clock.advance(0.2)
        let pb = try #require(await gap.clear(for: b))
        #expect(clock.slept.isEmpty)
        // A leitura de B cancelada na troca; a silenciosa abre 0,1 s depois e espera o resto de 1,5 s.
        gap.ended(pb)
        clock.advance(0.1)
        // A margem e a da resolucao do relogio de mentira (um `Date` perto de 2030 anda em passos de ~1e-7 s), e nao 1e-9.
        #expect(abs(gap.remaining(before: hidden) - 1.4) < 1e-6)
        let ph = try #require(await gap.clear(for: hidden))
        #expect(clock.slept.count == 1 && abs(clock.slept[0] - 1.4) < 1e-6)
        // A mesma carteira de novo (o historico depois do saldo): nenhuma espera. Cada `clear` que deixou sair tem o seu `ended`.
        let again = try #require(await gap.clear(for: hidden))
        #expect(clock.slept.count == 1)
        gap.ended(again)
        // Da silenciosa para uma comum: a comum espera 1,5 s do ultimo pedido da silenciosa.
        gap.ended(ph)
        let pa2 = try #require(await gap.clear(for: a))
        #expect(clock.slept.count == 2 && abs(clock.slept[1] - 1.5) < 1e-9)
        // A anterior parou de pedir ha mais de 1,5 s: nenhuma espera.
        gap.ended(pa2)
        clock.advance(10)
        let ph2 = try #require(await gap.clear(for: hidden))
        #expect(clock.slept.count == 2)
        // A leitura que deixou de valer durante a espera (outra troca, o travar) nao sai, e nao conta como a ultima.
        gap.ended(ph2)
        #expect(await gap.clear(for: b, stillWanted: { false }) == nil)
        #expect(gap.lastWallet?.id == hidden.id)
        // Travou passado o intervalo do ultimo pedido: nada fica, e a proxima nao espera (item 3: dentro dele, fica a hora sem id).
        clock.advance(0.1)
        gap.forget()
        #expect(gap.remaining(before: b) == 0)
    }

    @Test("Auditoria de 17/12/2026, L1: com uma leitura da anterior ainda no ar, a nova espera ela terminar e mais o intervalo")
    func switchGapWaitsForReadsInFlight() async throws {
        let gap = WalletSwitchGap()
        let clock = FakeClock()
        gap.now = { clock.now }
        let a = AllWalletsModeTests.wallet("A")
        let hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        // A leitura de A comecou e a troca nao a cancelou: 5 s depois do comeco dela, ainda no ar.
        let pa = try #require(await gap.clear(for: a))
        #expect(gap.inFlight[a.id] == 1)
        clock.advance(5)
        // Antes o intervalo contava do comeco dela (ja passado): agora a silenciosa espera, de `poll` em `poll`, ate ela
        // terminar (na terceira espera), e mais 1,5 s do fim.
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
            if clock.slept.count == 3 { gap.ended(pa) }
        }
        let ph = try #require(await gap.clear(for: hidden))
        #expect(clock.slept.count == 4)
        #expect(clock.slept.prefix(3).allSatisfy { abs($0 - WalletSwitchGap.poll) < 1e-9 })
        #expect(abs(clock.slept[3] - WalletSwitchGap.interval) < 1e-9)
        #expect(gap.inFlight[a.id] == nil && gap.inFlight[hidden.id] == 1)
        gap.ended(ph)

        // Duas leituras da mesma carteira no ar: a primeira que termina nao solta a troca; e um `ended` a mais nao fica negativo.
        clock.advance(10)
        let first = try #require(await gap.clear(for: a))
        let second = try #require(await gap.clear(for: a))
        gap.ended(first)
        #expect(gap.inFlight[a.id] == 1)
        gap.ended(second)
        gap.ended(second)
        #expect(gap.inFlight[a.id] == nil)

        // A logo baixada (`settle`) conta como leitura da carteira aberta, e da a licenca para o `ended`.
        gap.selected = { a }
        let pass = await gap.settle()
        #expect(pass.go && pass.pass?.wallet == a.id && gap.inFlight[a.id] == 1)
        gap.ended(pass.pass)
        #expect(gap.inFlight[a.id] == nil)
    }

    @Test("L1: um `ended` que faltasse nunca prende a carteira nova: o teto de 10 s, contado do comeco da espera")
    func switchGapCeiling() async {
        let gap = WalletSwitchGap()
        let clock = FakeClock()
        gap.now = { clock.now }
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
        }
        let a = AllWalletsModeTests.wallet("A")
        let hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        // A leitura de A nunca diz `ended`.
        #expect(await gap.clear(for: a) != nil)
        let start = clock.now
        #expect(await gap.clear(for: hidden) != nil)
        let waited = clock.now.timeIntervalSince(start)
        #expect(waited >= WalletSwitchGap.ceiling - 1e-9 && waited < WalletSwitchGap.ceiling + WalletSwitchGap.poll)
        #expect(gap.lastWallet?.id == hidden.id)
        // A espera que deixou de valer no meio (outra troca) nao sai nem conta.
        gap.forget()
        #expect(await gap.clear(for: a) != nil)
        #expect(await gap.clear(for: hidden, stillWanted: { clock.slept.count < 45 }) == nil)
        #expect(gap.inFlight[hidden.id] == nil && gap.lastWallet?.id == a.id)
    }

    @Test("Auditoria de 17/12/2026, L-6: A (leitura no ar) -> B (comum) -> P (silenciosa): P espera a de A, e nao so a de B")
    func switchGapLooksAtEveryWallet() async throws {
        let gap = WalletSwitchGap()
        let clock = FakeClock()
        gap.now = { clock.now }
        let a = AllWalletsModeTests.wallet("A"), b = AllWalletsModeTests.wallet("B")
        let hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        // A tem uma leitura que a troca nao cancela (os precos, uma logo, a conferencia do detalhe).
        let pa = try #require(await gap.clear(for: a))
        // B abre (comum, sem espera), le e termina; 2 s depois, a silenciosa abre.
        clock.advance(0.5)
        let pb = try #require(await gap.clear(for: b))
        #expect(clock.slept.isEmpty)
        gap.ended(pb)
        clock.advance(2)
        // Antes: so B (a ultima) contava, ja passada, e P saia junto com a leitura de A. Agora P espera A terminar, e o intervalo.
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
            if clock.slept.count == 2 { gap.ended(pa) }
        }
        #expect(gap.remaining(before: hidden) > 0)
        let ph = try #require(await gap.clear(for: hidden))
        #expect(clock.slept.count == 3)
        #expect(clock.slept.prefix(2).allSatisfy { abs($0 - WalletSwitchGap.poll) < 1e-9 })
        #expect(abs(clock.slept[2] - WalletSwitchGap.interval) < 1e-9)

        // Abrindo uma comum, so as silenciosas contam: com P ainda lendo, C espera; com P terminada ha mais de 1,5 s, nada.
        let c = AllWalletsModeTests.wallet("C")
        #expect(gap.remaining(before: c) > 0)
        gap.ended(ph)
        clock.advance(2)
        // A comum B tambem tem trafego recente agora: entre comuns, nenhuma espera.
        let pb2 = try #require(await gap.clear(for: b))
        #expect(gap.remaining(before: c) == 0)
        gap.ended(pb2)
        // Uma silenciosa abrindo conta a comum que acabou de pedir (o trafego de ha menos de 1,5 s, sem leitura no ar).
        #expect(abs(gap.remaining(before: hidden) - WalletSwitchGap.interval) < 1e-9)
    }

    @Test("Auditoria de 17/12/2026, L-6: o `ended` que chega depois de um travar nao regrava a hora nem tira da conta nova")
    func endedAfterForgetIsIgnored() async throws {
        let gap = WalletSwitchGap()
        let clock = FakeClock()
        gap.now = { clock.now }
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
        }
        let a = AllWalletsModeTests.wallet("A")
        let hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        // Uma leitura de A no ar quando o app trava.
        let before = try #require(await gap.clear(for: a))
        gap.forget()
        // O `ended` dela chega depois: nada de A volta a memoria do app travado.
        clock.advance(1)
        #expect(gap.anonymousInFlight == 1)
        gap.ended(before)
        #expect(gap.inFlight.isEmpty && gap.anonymousInFlight == 0)
        // Item 3 e L1 (auditoria de 17/12/2026, rodada 3): a hora sem id e a do fim da leitura de antes (ela seguiu no ar depois
        // do travar): a silenciosa espera o intervalo inteiro dali.
        #expect(abs(gap.remaining(before: hidden) - WalletSwitchGap.interval) < 1e-6)
        // Destravou: uma leitura nova de A no ar. O `ended` atrasado da de antes nao tira desta conta.
        let after = try #require(await gap.clear(for: a))
        gap.ended(before)
        #expect(gap.inFlight[a.id] == 1)
        gap.ended(after)
        #expect(gap.inFlight[a.id] == nil)
        // O `forget` de uma carteira (ela saiu) so derruba as licencas dela: a leitura de outra segue contando.
        let pa = try #require(await gap.clear(for: a))
        let b = AllWalletsModeTests.wallet("B")
        let pb = try #require(await gap.clear(for: b))
        gap.forget(b.id)
        gap.ended(pb)
        #expect(gap.inFlight[b.id] == nil)
        #expect(gap.inFlight[a.id] == 1)
        gap.ended(pa)
        #expect(gap.inFlight[a.id] == nil)
    }

    @Test("Auditoria de 17/12/2026, L1: o envio ainda no ar depois do travar (ou da remocao) segue contando, sem a carteira")
    func forgetKeepsTheInFlightCount() async throws {
        let gap = WalletSwitchGap()
        let clock = FakeClock()
        gap.now = { clock.now }
        let a = AllWalletsModeTests.wallet("A"), b = AllWalletsModeTests.wallet("B")
        let hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        // Um envio de A no ar quando o app trava. Antes, o travar zerava a conta, e a silenciosa aberta logo depois nao o esperava.
        let send = try #require(gap.sending(a))
        gap.forget()
        #expect(gap.inFlight.isEmpty && gap.anonymousInFlight == 1)
        clock.advance(5)
        // Passado o intervalo da hora sem id, a silenciosa ainda espera (de `poll` em `poll`): o envio segue no ar.
        #expect(abs(gap.remaining(before: hidden) - WalletSwitchGap.poll) < 1e-9)
        // Uma comum nao espera por uma comum.
        #expect(gap.remaining(before: b) == 0)
        // O fim do envio tira da conta sem id e grava a hora sem id: o intervalo inteiro, contado do fim.
        gap.ended(send)
        #expect(gap.anonymousInFlight == 0)
        #expect(abs(gap.remaining(before: hidden) - WalletSwitchGap.interval) < 1e-6)
        #expect(gap.remaining(before: b) == 0)
        // Uma silenciosa com leitura no ar e removida: ate a comum espera o fim dela; com o mesmo teto de sempre.
        clock.advance(5)
        let ph = try #require(await gap.clear(for: hidden))
        gap.forget(hidden.id)
        #expect(gap.anonymousInFlight == 1 && abs(gap.remaining(before: b) - WalletSwitchGap.poll) < 1e-9)
        let start = clock.now
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
        }
        #expect(await gap.clear(for: b) != nil)
        let waited = clock.now.timeIntervalSince(start)
        #expect(waited >= WalletSwitchGap.ceiling - 1e-9 && waited < WalletSwitchGap.ceiling + WalletSwitchGap.interval + WalletSwitchGap.poll)
        // O `ended` dela tira da conta, uma vez so.
        gap.ended(ph)
        gap.ended(ph)
        #expect(gap.anonymousInFlight == 0)
    }

    @Test("Auditoria 6 de 18/12/2026, L3: o relogio voltado para tras nao prende a leitura pelo tamanho do salto")
    func clockMovedBackIsBounded() async throws {
        let gap = WalletSwitchGap()
        let clock = FakeClock()
        gap.now = { clock.now }
        let a = AllWalletsModeTests.wallet("A"), b = AllWalletsModeTests.wallet("B")
        let hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
        }
        // Uma leitura de A, terminada; o relogio volta uma hora.
        let pa = try #require(await gap.clear(for: a))
        gap.ended(pa)
        clock.advance(-3_600)
        // A hora de A ficou no futuro: conta como agora (o intervalo inteiro), nunca a hora do salto.
        #expect(abs(gap.remaining(before: hidden) - WalletSwitchGap.interval) < 1e-9)
        // E a espera acaba no intervalo (antes seguia de 1,5 s em 1,5 s ate o relogio alcancar a hora velha: uma hora).
        clock.slept = []
        let ph = try #require(await gap.clear(for: hidden))
        #expect(clock.slept.reduce(0, +) <= WalletSwitchGap.interval + 1e-9)
        gap.ended(ph)
        // A hora sem id no futuro (o travar com trafego recente): o mesmo.
        gap.forget()
        clock.advance(-7_200)
        #expect(gap.remaining(before: b) <= WalletSwitchGap.interval + 1e-9)
        #expect(WalletSwitchGap.intervalLeft(since: clock.now.addingTimeInterval(86_400), now: clock.now) == WalletSwitchGap.interval)
        #expect(WalletSwitchGap.intervalLeft(since: clock.now.addingTimeInterval(-60), now: clock.now) == 0)
        // Uma leitura no ar e o relogio que volta no meio da espera: a espera ainda acaba perto do teto (o comeco reancorado).
        let busy = AllWalletsModeTests.wallet("C")
        _ = try #require(await gap.clear(for: busy))
        clock.slept = []
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
            if clock.slept.count == 1 { clock.advance(-3_600) }
        }
        #expect(await gap.clear(for: hidden) != nil)
        #expect(clock.slept.reduce(0, +) < 2 * WalletSwitchGap.ceiling + WalletSwitchGap.interval + WalletSwitchGap.poll)
    }

    @Test("Auditoria 6 de 18/12/2026, I7: o segundo `ended` de uma licenca de antes do travar nao tira a de outra")
    func anonymousPassEndsOnce() async throws {
        let gap = WalletSwitchGap()
        let clock = FakeClock()
        gap.now = { clock.now }
        let a = AllWalletsModeTests.wallet("A"), b = AllWalletsModeTests.wallet("B")
        let sendA = try #require(gap.sending(a))
        let sendB = try #require(gap.sending(b))
        gap.forget()
        #expect(gap.anonymousInFlight == 2)
        gap.ended(sendA)
        // Antes o contador ia a zero aqui, e o envio de B, ainda no ar, nao era mais esperado.
        gap.ended(sendA)
        #expect(gap.anonymousInFlight == 1)
        gap.ended(sendB)
        #expect(gap.anonymousInFlight == 0)
        gap.ended(sendB)
        #expect(gap.anonymousInFlight == 0)
    }

    @Test("Auditoria de 17/12/2026, L2: a espera que chegou ao teto nao se repete a cada leitura enquanto a conta segue a mesma")
    func ceilingIsPaidOncePerHold() async throws {
        let gap = WalletSwitchGap()
        let clock = FakeClock()
        gap.now = { clock.now }
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
        }
        let a = AllWalletsModeTests.wallet("A")
        let hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        // Um envio de A (o lote, a espera da etapa 2) segura a conta por minutos.
        let send = try #require(gap.sending(a))
        clock.advance(1)
        var start = clock.now
        let first = try #require(await gap.clear(for: hidden))
        #expect(clock.now.timeIntervalSince(start) >= WalletSwitchGap.ceiling - 1e-9)
        #expect(gap.waitedOut.contains(a.id))
        gap.ended(first)
        // A leitura seguinte da silenciosa, com o envio ainda no ar: so o intervalo (o ultimo trafego de A e velho), e nao mais 10 s.
        clock.advance(3)
        start = clock.now
        let second = try #require(await gap.clear(for: hidden))
        #expect(clock.now.timeIntervalSince(start) < 1e-9)
        gap.ended(second)
        // A conta de A chegou a zero: a proxima vez que A segurar, a espera volta a valer.
        gap.ended(send)
        #expect(gap.waitedOut.isEmpty)
        clock.advance(5)
        _ = try #require(gap.sending(a))
        #expect(abs(gap.remaining(before: hidden) - WalletSwitchGap.poll) < 1e-9)
    }

    @Test("Auditoria de 18/12/2026, F2: a dispensa do teto vale so para o que estava no ar; a leitura de W que sai depois e esperada")
    func waiverCoversOnlyWorkInFlightAtTheCeiling() async throws {
        let gap = WalletSwitchGap()
        let clock = FakeClock()
        gap.now = { clock.now }
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
        }
        let w = AllWalletsModeTests.wallet("W")
        let s = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        // W: um trabalho longo (o envio, a espera da etapa 2) segura a conta.
        let job = try #require(gap.sending(w))
        clock.advance(1)
        var start = clock.now
        let first = try #require(await gap.clear(for: s))
        #expect(clock.now.timeIntervalSince(start) >= WalletSwitchGap.ceiling - 1e-9)
        gap.ended(first)
        // O mesmo trabalho ainda no ar: os 10 s nao se repetem.
        clock.advance(3)
        start = clock.now
        let again = try #require(await gap.clear(for: s))
        #expect(clock.now.timeIntervalSince(start) < 1e-9)
        gap.ended(again)
        // De volta a W: uma leitura nova de W no ar, que comecou depois da dispensa.
        clock.advance(3)
        let read = try #require(await gap.clear(for: w))
        clock.advance(1)
        // Abrindo S: espera essa leitura (de `poll` em `poll`, ela termina na terceira) e mais 1,5 s do fim dela.
        clock.slept = []
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
            if clock.slept.count == 3 { gap.ended(read) }
        }
        let second = try #require(await gap.clear(for: s))
        #expect(clock.slept.count == 4)
        #expect(clock.slept.prefix(3).allSatisfy { abs($0 - WalletSwitchGap.poll) < 1e-9 })
        #expect(abs(clock.slept[3] - WalletSwitchGap.interval) < 1e-9)
        gap.ended(second)
        // Outra leitura de W que nunca termina: um segurar novo, com o teto de 10 s de novo (uma vez).
        clock.advance(5)
        _ = try #require(await gap.clear(for: w))
        clock.advance(5)
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
        }
        start = clock.now
        let third = try #require(await gap.clear(for: s))
        let waited = clock.now.timeIntervalSince(start)
        #expect(waited >= WalletSwitchGap.ceiling - 1e-9 && waited < WalletSwitchGap.ceiling + WalletSwitchGap.interval + WalletSwitchGap.poll)
        gap.ended(third)
        clock.advance(3)
        start = clock.now
        let fourth = try #require(await gap.clear(for: s))
        #expect(clock.now.timeIntervalSince(start) < 1e-9)
        gap.ended(fourth)
        gap.ended(job)
    }

    @Test("Auditoria de 17/12/2026, item 3: travar ou remover a carteira deixa uma hora sem id, e a proxima espera o intervalo")
    func forgetKeepsAnAnonymousStamp() async throws {
        let gap = WalletSwitchGap()
        let clock = FakeClock()
        gap.now = { clock.now }
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
        }
        let a = AllWalletsModeTests.wallet("A"), b = AllWalletsModeTests.wallet("B")
        let hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        let other = AllWalletsModeTests.wallet("Outra com passphrase", passphrase: true)
        // A silenciosa leu e terminou; 0,3 s depois o app trava. Antes, destravar depressa em A lia na hora.
        gap.ended(try #require(await gap.clear(for: hidden)))
        clock.advance(0.3)
        gap.forget()
        #expect(gap.inFlight.isEmpty && gap.lastWallet == nil)
        #expect(abs(gap.remaining(before: a) - 1.2) < 1e-6)
        #expect(abs(gap.remaining(before: other) - 1.2) < 1e-6)
        // A espera e a de sempre, e passa: a hora sem id deixa de contar depois do intervalo.
        let pa = try #require(await gap.clear(for: a))
        #expect(abs(clock.slept.reduce(0, +) - 1.2) < 1e-6)
        // A (comum) com leitura no ar e removida: cair numa silenciosa espera o intervalo inteiro, contado da remocao; outra
        // comum, nada.
        clock.advance(0.2)
        gap.forget(a.id)
        #expect(gap.inFlight[a.id] == nil)
        // L1 (rodada 3): a leitura de A ainda no ar segura a silenciosa (de `poll` em `poll`) ate terminar; depois, o intervalo
        // inteiro contado do fim dela.
        #expect(abs(gap.remaining(before: hidden) - WalletSwitchGap.poll) < 1e-6)
        #expect(gap.remaining(before: b) == 0)
        gap.ended(pa)
        #expect(abs(gap.remaining(before: hidden) - WalletSwitchGap.interval) < 1e-6)
        // A silenciosa removida 0,5 s depois do ultimo pedido dela: a comum que abre espera o resto (1 s).
        clock.advance(5)
        gap.ended(try #require(await gap.clear(for: other)))
        clock.advance(0.5)
        gap.forget(other.id)
        #expect(abs(gap.remaining(before: b) - 1.0) < 1e-6)
        // Uma carteira sem trafego no intervalo nao deixa hora nenhuma.
        clock.advance(5)
        gap.ended(try #require(await gap.clear(for: b)))
        clock.advance(2)
        gap.forget(b.id)
        gap.forget()
        #expect(gap.remaining(before: hidden) == 0 && gap.remaining(before: a) == 0)
    }

    @Test("Auditoria de 17/12/2026, item 2: a etapa 2 da edicao so com a carteira da ordem aberta; senao, para onde voltar")
    func editStepTwoNeedsTheOrdersWallet() {
        let a = AllWalletsModeTests.wallet("Principal"), b = AllWalletsModeTests.wallet("B")
        #expect(TradeReviewFlow.editWalletAway(order: a.id, open: a.id, wallets: [a, b]) == nil)
        let away = TradeReviewFlow.editWalletAway(order: a.id, open: b.id, wallets: [a, b])
        #expect(away == String(localized: "Volte para a carteira \("Principal") para criar a ordem nova."))
        // Travado (`open` nil): o mesmo texto, nada sai.
        #expect(TradeReviewFlow.editWalletAway(order: a.id, open: nil, wallets: [a, b]) == away)
        // A carteira da ordem saiu: sem nome.
        #expect(TradeReviewFlow.editWalletAway(order: a.id, open: b.id, wallets: [b])
                == String(localized: "Volte para a carteira desta ordem para criar a ordem nova."))
    }

    @Test("Auditoria de 17/12/2026, M1: a checagem das ordens com o app na frente so roda com uma carteira comum aberta")
    func foregroundOrderCheckOnlyWithPlainWalletOpen() async {
        let cold = AllWalletsModeTests.wallet("Fria", kind: .cold(device: String(repeating: "ab", count: 32)))
        let plain = AllWalletsModeTests.wallet("A")
        let hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        #expect(LimitOrderForegroundCheck.allowed(open: plain))
        #expect(!LimitOrderForegroundCheck.allowed(open: hidden))
        #expect(!LimitOrderForegroundCheck.allowed(open: cold))
        #expect(!LimitOrderForegroundCheck.allowed(open: nil))

        // Com a silenciosa aberta, nada passa pelo intervalo (nenhum pedido sai); com a comum, a checagem passa por ele, como
        // leitura da aberta, e diz `ended` ao terminar.
        let gap = WalletSwitchGap.shared
        gap.reset()
        LimitOrderForegroundCheck.cancel()
        let session = AllWalletsModeTests.session([hidden, plain])
        defer {
            LimitOrderForegroundCheck.cancel()
            gap.reset()
            session.lock()
        }
        LimitOrderForegroundCheck.run(session: session)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(gap.lastWallet == nil && gap.inFlight.isEmpty)
        session.select(plain)
        LimitOrderForegroundCheck.run(session: session)
        var waited = 0
        while gap.lastWallet == nil, waited < 400 {
            try? await Task.sleep(for: .milliseconds(5))
            waited += 1
        }
        #expect(gap.lastWallet?.id == plain.id)
        waited = 0
        while !gap.inFlight.isEmpty, waited < 400 {
            try? await Task.sleep(for: .milliseconds(5))
            waited += 1
        }
        #expect(gap.inFlight.isEmpty)
    }

    @Test("Auditoria de 17/12/2026, M-1: a conferencia do recebimento com o app na frente so roda com uma carteira comum aberta")
    func foregroundReceiptCheckOnlyWithPlainWalletOpen() async {
        let plain = AllWalletsModeTests.wallet("A")
        let hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        let cold = AllWalletsModeTests.wallet("Fria", kind: .cold(device: String(repeating: "ab", count: 32)))
        let gap = WalletSwitchGap.shared
        gap.reset()
        ReceiptForegroundCheck.cancel()
        let session = AllWalletsModeTests.session([hidden, plain, cold])
        // O que a RootView liga em `onWalletChange`.
        session.onWalletChange = { ReceiptForegroundCheck.cancel() }
        let (savedNow, savedSleep) = (gap.now, gap.sleep)
        defer {
            ReceiptForegroundCheck.cancel()
            gap.now = savedNow
            gap.sleep = savedSleep
            gap.reset()
            session.lock()
        }
        // Com a silenciosa (ou a fria) aberta, nada passa pelo intervalo: nenhum pedido sai, nem o do ligar do aviso (`force`).
        ReceiptForegroundCheck.run(session: session)
        ReceiptForegroundCheck.run(session: session, force: true)
        session.select(cold)
        ReceiptForegroundCheck.run(session: session)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(gap.lastWallet == nil && gap.inFlight.isEmpty)
        // Com a comum, a conferencia passa por ele, como leitura da aberta, e diz `ended` ao terminar.
        session.select(plain)
        ReceiptForegroundCheck.run(session: session)
        var waited = 0
        while gap.lastWallet == nil, waited < 400 {
            try? await Task.sleep(for: .milliseconds(5))
            waited += 1
        }
        #expect(gap.lastWallet?.id == plain.id)
        waited = 0
        while !gap.inFlight.isEmpty, waited < 400 {
            try? await Task.sleep(for: .milliseconds(5))
            waited += 1
        }
        #expect(gap.inFlight.isEmpty)
        // A troca para a silenciosa no meio da espera do intervalo: a conferencia para, e nada dela sai.
        gap.reset()
        let clock = FakeClock()
        gap.now = { clock.now }
        let previous = await gap.clear(for: hidden)
        gap.ended(previous)
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
            session.select(hidden)
        }
        ReceiptForegroundCheck.run(session: session)
        waited = 0
        while clock.slept.isEmpty, waited < 400 {
            try? await Task.sleep(for: .milliseconds(5))
            waited += 1
        }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(clock.slept.count == 1)
        #expect(gap.lastWallet?.id == hidden.id && gap.inFlight.isEmpty)
    }

    @Test("Re-auditoria de 17/12/2026: a gravacao do modo que falha devolve a marca de antes")
    func failedPersistRevertsTheMode() {
        let a = AllWalletsModeTests.wallet("A"), b = AllWalletsModeTests.wallet("B")
        let first = AllWalletsModeTests.session([a, b])
        #expect(first.setAllWallets(false))
        // Outra sessao, com outra chave, por cima do arquivo da primeira: a gravacao recusa (`IndexCipher.StaleKey`).
        var metadata = Metadata()
        metadata.wallets = [a, b]
        metadata.selectedWalletID = a.id
        let stale = AppSession()
        stale.openForTesting(key: SymmetricKey(size: .bits256), metadata: metadata)
        defer {
            stale.lock()
            first.lock()
            MetadataStore.deleteFile()
        }
        #expect(!stale.setAllWallets(true))
        #expect(stale.metadata.settings.allWallets == nil && !stale.allWalletsMode)
        // Sem gravar (o seletor, que grava depois): a marca fica na memoria.
        #expect(stale.setAllWallets(true, persist: false))
        #expect(stale.allWalletsMode)
        // Desligar com a gravacao recusada: a marca de antes volta (ligada).
        #expect(!stale.setAllWallets(false))
        #expect(stale.metadata.settings.allWallets == true)
    }

    @Test("As leituras das ordens da carteira aberta (vencidas e trocas) esperam o intervalo; a troca no meio da espera nao deixa nada sair")
    func renewalReadsWaitTheSwitchGap() async {
        let base = DerivedAccount(chainID: Chain.base.id, path: DerivationPath(components: []),
                                  address: "0x000000000000000000000000000000000000dEaD", publicKey: [], accountXPub: nil)
        var a = AllWalletsModeTests.wallet("A")
        a.accounts = [base]
        var hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        hidden.accounts = [base]
        let session = AllWalletsModeTests.session([a, hidden])
        let usdc = TokenRegistry.assets(on: .base).first { $0.symbol == "USDC" }!
        // Uma "refazer quando vencer" vencida e uma troca em curso, as duas da silenciosa.
        let expired = LimitRenewal(orderID: "0x" + String(repeating: "ab", count: 56), walletID: hidden.id, chainID: Chain.base.id,
                                   sellAssetID: Asset.native(.base).id, buyAssetID: usdc.id, amountIn: 5, minimumOut: 7,
                                   validFor: 3600, expiresAt: .now.addingTimeInterval(-60), venue: .cow)
        let old = "0x" + String(repeating: "cd", count: 56)
        var swap = LimitRenewal(orderID: LimitRenewal.replacementPrefix + old, walletID: hidden.id, chainID: Chain.base.id,
                                sellAssetID: Asset.native(.base).id, buyAssetID: usdc.id, amountIn: 5, minimumOut: 7,
                                validFor: 3600, expiresAt: .now.addingTimeInterval(3600), venue: .cow)
        swap.replacement = LimitRenewal.Replacement(oldOrderID: old, oldVenue: .cow, shownSold: 0)
        session.metadata.limitRenewals = [expired, swap]
        let center = LimitRenewalCenter.shared
        // O que a RootView liga em `onWalletChange`.
        session.onWalletChange = { center.cancelReads() }
        // Sem rede: o pedido que passar do intervalo falha na hora.
        HTTPClient.shared.beginQuiet()
        let gap = WalletSwitchGap.shared
        let (savedNow, savedSleep) = (gap.now, gap.sleep)
        defer {
            gap.now = savedNow
            gap.sleep = savedSleep
            gap.reset()
            HTTPClient.shared.endQuiet()
            session.lock()
        }
        let clock = FakeClock()
        gap.reset()
        gap.now = { clock.now }

        // A leitura de A acabou agora; a silenciosa abre, e no meio da espera o dono volta para A.
        let pa = await gap.clear(for: a)
        #expect(pa != nil)
        gap.ended(pa)
        session.select(hidden)
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
            session.select(a)
        }
        await center.refresh(session: session)
        #expect(clock.slept.count == 1 && abs(clock.slept[0] - 1.5) < 1e-9)
        // Nada da silenciosa saiu (nenhum pedido marcado por ela), e nenhuma vencida virou pergunta.
        #expect(gap.lastWallet?.id == a.id)
        #expect(center.pending(for: hidden.id).isEmpty)

        // De novo, sem voltar: a troca em curso da silenciosa so e lida depois de 1,5 s do ultimo pedido de A.
        gap.ended(pa)
        session.select(hidden)
        gap.sleep = { seconds in
            clock.slept.append(seconds)
            clock.advance(seconds)
        }
        await center.refreshReplacements(session: session)
        #expect(clock.slept.count == 2 && abs(clock.slept[1] - 1.5) < 1e-9)
        #expect(gap.lastWallet?.id == hidden.id)
    }

    @Test("Com uma de so observar por baixo do modo, ou com o saldo dela lendo, o puxar nao le carteira nenhuma (L-B)")
    func sweepRefusedWithWatchOnlyUnderlying() async {
        let watched = AllWalletsModeTests.wallet("Observada", kind: .watch(chainID: "ethereum")), plain = AllWalletsModeTests.wallet("Frase")
        #expect(AllWalletsLoader.refusesSweep(underlying: watched))
        #expect(!AllWalletsLoader.refusesSweep(underlying: plain))
        #expect(!AllWalletsLoader.refusesSweep(underlying: nil))
        let session = AllWalletsModeTests.session([watched, plain])
        session.setAllWallets(true)
        #expect(session.allWalletsMode && session.selectedWallet?.id == watched.id)
        let loader = AllWalletsLoader.shared
        loader.cancel()
        #expect(loader.sweep(session: session, portfolio: Portfolio()) == .silentUnderlying)
        #expect(loader.sweep(session: session, portfolio: Portfolio(), activity: true) == .silentUnderlying)
        #expect(!loader.running && loader.reading == nil)
        session.lock()

        // A de baixo assina, mas a leitura do saldo dela ainda corre: o puxar nao comeca.
        let other = AllWalletsModeTests.wallet("Outra")
        let reading = AllWalletsModeTests.session([plain, other])
        reading.setAllWallets(true)
        let portfolio = Portfolio()
        let job = Task { await portfolio.refresh(plain, session: reading) }
        await Task.yield()
        #expect(portfolio.loading)
        #expect(loader.sweep(session: reading, portfolio: portfolio) == .refused)
        #expect(!loader.running)
        portfolio.cancelRead()
        await job.value
        reading.lock()
    }

    @Test("A rede com um token mostrado pelo ultimo saldo conta como nao lida agora (L-C)")
    func carriedChainIsUnread() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let held = Holding(asset: .native(.ethereum), amount: BigUInt(1))
        let carried = ChainBalance(chainID: "ethereum", holdings: [], accountExists: true, unknownTokenCount: 0, fetchedAt: now, carried: [held])
        let read = ChainBalance(chainID: "base", holdings: [held], accountExists: true, unknownTokenCount: 0, fetchedAt: now)
        let empty = ChainBalance(chainID: "litecoin", holdings: [], accountExists: false, unknownTokenCount: 0, fetchedAt: now, unlisted: [])
        let held2 = ChainBalance(chainID: "bitcoin", holdings: [held], accountExists: true, unknownTokenCount: 0, fetchedAt: now)
        // Lida com um token levado: nao lida agora. Lida inteira: lida. Sem resposta: nao lida, fora a vazia conhecida.
        #expect(AllWalletsLoader.unread(targets: ["ethereum", "base", "litecoin", "bitcoin"], fresh: ["ethereum": carried, "base": read],
                                        known: ["litecoin": empty, "bitcoin": held2]) == ["ethereum", "bitcoin"])
        #expect(AllWalletsLoader.unread(targets: ["base"], fresh: ["base": read], known: [:]) == nil)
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
}

/// A Atividade de "Todas as carteiras" (pedido do dono, 17/12/2026): junta o que ja esta guardado de cada carteira e a leitura
/// da tela da de baixo, por data, cada linha com a sua carteira; entrar nao le nada, e o puxar segue as regras do saldo.
@MainActor
@Suite(.serialized)
struct AllWalletsActivityTests {
    static let now = Date(timeIntervalSince1970: 1_900_000_000)

    static func entry(_ tag: String, hoursAgo: Double, direction: ActivityEntry.Direction = .received, hash: String? = nil,
                      suspicious: Bool = false, pending: Bool = false) -> ActivityEntry {
        let hash = hash ?? tag
        return ActivityEntry(id: "\(direction.rawValue)-ethereum-\(hash)", chainID: "ethereum", direction: direction, asset: .native(.ethereum),
                             amount: BigUInt(1), counterparty: nil, date: now.addingTimeInterval(-hoursAgo * 3_600),
                             status: pending ? .pending(nil) : .confirmed, fee: nil, hash: hash, suspicious: suspicious)
    }

    @Test("Junta por data, a mais nova primeiro, cada linha com a carteira dela")
    func mergeOrdersByDateWithTheWallet() {
        let a = AllWalletsModeTests.wallet("A"), b = AllWalletsModeTests.wallet("B"), c = AllWalletsModeTests.wallet("C", passphrase: true)
        let result = ActivityMerge.build(
            wallets: [a, b, c], underlying: a.id,
            live: [Self.entry("a1", hoursAgo: 1), Self.entry("a2", hoursAgo: 5)], liveSuspicious: 1,
            cached: [b.id: [Self.entry("b1", hoursAgo: 2), Self.entry("b-isca", hoursAgo: 0.5, suspicious: true)],
                     c.id: [Self.entry("c1", hoursAgo: 3)],
                     // O guardado da de baixo nao entra: a tela ja mostra a leitura dela.
                     a.id: [Self.entry("a-velho", hoursAgo: 0.1)]],
            unsure: [b.id: [Self.entry("b1", hoursAgo: 2, direction: .received), Self.entry("b-pendente", hoursAgo: 0.2, direction: .sent, pending: true)]]
        )
        #expect(result.items.map(\.entry.hash) == ["b-pendente", "a1", "b1", "c1", "a2"])
        #expect(result.items.map(\.wallet) == [b.id, a.id, b.id, c.id, a.id])
        // O suspeito guardado fica escondido e contado, como na Atividade de uma carteira.
        #expect(result.suspicious == 2)
        #expect(Set(result.items.map(\.id)).count == result.items.count)
    }

    @Test("A transferencia entre duas carteiras do dono aparece uma vez em cada uma")
    func ownTransferAppearsOncePerWallet() {
        let a = AllWalletsModeTests.wallet("A"), b = AllWalletsModeTests.wallet("B")
        let result = ActivityMerge.build(
            wallets: [a, b], underlying: nil, live: nil,
            cached: [a.id: [Self.entry("sent", hoursAgo: 1, direction: .sent, hash: "0xabc")],
                     b.id: [Self.entry("recv", hoursAgo: 1, direction: .received, hash: "0xabc")]],
            unsure: [:]
        )
        #expect(result.items.count == 2)
        #expect(result.items.map(\.wallet) == [a.id, b.id])
    }

    @Test("A carteira nunca lida fica sem linhas, e e dita uma vez")
    func neverReadWallets() {
        let a = AllWalletsModeTests.wallet("A"), b = AllWalletsModeTests.wallet("B"), c = AllWalletsModeTests.wallet("C")
        let cached: [UUID: [CachedActivity]] = [b.id: []]
        let fetched: [UUID: [String: ActivityFetch]] = [b.id: ["ethereum": ActivityFetch(at: Self.now, balanceMark: nil, empty: true)]]
        // A de baixo (A) e lida pela tela; a B ja foi lida (vazia); so a C nunca.
        #expect(ActivityMerge.neverRead(wallets: [a, b, c], underlying: a.id, cached: cached, fetched: fetched).map(\.name) == ["C"])
    }

    @Test("Entrar no modo monta a Atividade de todas sem ler nada")
    func enteringReadsNothing() {
        let a = AllWalletsModeTests.wallet("A"), b = AllWalletsModeTests.wallet("B")
        let session = AllWalletsModeTests.session([a, b])
        session.metadata.activityCache = [b.id: [CachedActivity(Self.entry("b1", hoursAgo: 1))]]
        let loader = AllWalletsLoader.shared
        loader.cancel()
        session.setAllWallets(true)
        let feed = ActivityFeed()
        let result = ActivityMerge.current(session: session, feed: feed)
        #expect(result.items.map(\.entry.hash) == ["b1"])
        #expect(result.items.first?.wallet == b.id)
        #expect(!loader.running && loader.reading == nil)
        #expect(!feed.loading && feed.shownWalletID == nil)
        session.lock()
    }

    @Test("O puxar da Atividade le so as do sweepSet, e nenhuma com uma silenciosa por baixo")
    func activityPullFollowsTheBalanceRules() {
        let plain = AllWalletsModeTests.wallet("Frase"), recent = AllWalletsModeTests.wallet("Lida agora")
        let hidden = AllWalletsModeTests.wallet("Com passphrase", passphrase: true)
        let watched = AllWalletsModeTests.wallet("Observada", kind: .watch(chainID: "ethereum"))
        let session = AllWalletsModeTests.session([plain, recent, hidden, watched])
        session.metadata.activityFetched = [recent.id: ["ethereum": ActivityFetch(at: .now, balanceMark: nil, empty: false)]]
        session.setAllWallets(true)
        // A de baixo entra sempre; a lida ha menos de 60 s fica; a com passphrase e a de so observar, nunca.
        #expect(AllWalletsLoader.targets(session: session, activity: true, now: .now).map(\.name) == ["Frase"])
        #expect(AllWalletsLoader.targets(session: session, activity: false, now: .now).map(\.name) == ["Frase", "Lida agora"])

        let silent = AllWalletsModeTests.session([hidden, plain])
        silent.setAllWallets(true)
        let loader = AllWalletsLoader.shared
        loader.cancel()
        #expect(loader.sweep(session: silent, portfolio: Portfolio(), activity: true) == .silentUnderlying)
        #expect(!loader.running && loader.reading == nil)
        silent.lock()
        session.lock()
    }
}

/// Auditoria de 18/12/2026: a etapa 2 de uma troca de ordem que ficou incerta (F1) e o acompanhamento dos cancelamentos pela
/// carteira que os enviou (F4).
@MainActor
@Suite(.serialized)
struct EditStep2AuditTests {
    static let old = "0x" + String(repeating: "ab", count: 56)

    static func replacement(wallet: UUID, old: String = EditStep2AuditTests.old) -> LimitRenewal {
        var record = LimitRenewal(orderID: LimitRenewal.replacementPrefix + old, walletID: wallet, chainID: Chain.base.id,
                                  sellAssetID: "a", buyAssetID: "b", amountIn: BigUInt(10), minimumOut: BigUInt(5),
                                  validFor: 86_400, expiresAt: .now.addingTimeInterval(86_400), venue: .cow)
        record.replacement = LimitRenewal.Replacement(oldOrderID: old, oldVenue: .cow, shownSold: BigUInt())
        return record
    }

    @Test("F1: sem o registro da troca, ou sem ids, a tentativa nao e anotada e o erro sobe (nada e enviado)")
    func noteAttemptThrowsWithoutTheRecord() throws {
        let wallet = AllWalletsModeTests.wallet("A")
        let session = AllWalletsModeTests.session([wallet])
        defer { session.lock() }
        let center = LimitRenewalCenter.shared
        // Lista vazia (nil): antes voltava calado.
        #expect(throws: ReplacementAttemptUnrecorded.self) { try center.noteAttempt(oldOrderID: Self.old, ids: ["0x01"], session: session) }
        // A lista tem outro registro, nao o desta antiga.
        session.metadata.limitRenewals = [Self.replacement(wallet: wallet.id, old: "0x" + String(repeating: "cd", count: 56))]
        #expect(throws: ReplacementAttemptUnrecorded.self) { try center.noteAttempt(oldOrderID: Self.old, ids: ["0x01"], session: session) }
        // Com o registro: sem ids, recusada; com ids, anotada.
        session.metadata.limitRenewals?.append(Self.replacement(wallet: wallet.id))
        #expect(throws: ReplacementAttemptUnrecorded.self) { try center.noteAttempt(oldOrderID: Self.old, ids: [], session: session) }
        try center.noteAttempt(oldOrderID: Self.old, ids: ["0x01"], session: session)
        let stored = session.metadata.limitRenewals?.first { $0.orderID == LimitRenewal.replacementPrefix + Self.old }
        #expect(stored?.replacement?.attemptedOrderIDs == ["0x01"])
        // Travado: a mesma recusa de sempre.
        session.lock()
        #expect(throws: WalletError.self) { try center.noteAttempt(oldOrderID: Self.old, ids: ["0x02"], session: session) }
    }

    @Test("F1: o \"Criar agora\" da fria so abre uma troca pronta; sem nenhuma, nada abre")
    func coldCreateNowOpensOnlyAReadyRecord() {
        let wallet = UUID()
        let a = Self.replacement(wallet: wallet, old: "0x" + String(repeating: "a1", count: 56))
        let b = Self.replacement(wallet: wallet, old: "0x" + String(repeating: "b2", count: 56))
        let elsewhere = Self.replacement(wallet: wallet, old: "0x" + String(repeating: "c3", count: 56))
        // Nenhuma pronta (a etapa 2 incerta, o cancelamento ainda confirmando): antes abria a primeira do cartao.
        #expect(OpenOrdersSection.coldCreateTarget([a, b], ready: []) == nil)
        // Uma pronta que nao esta no cartao nao conta.
        #expect(OpenOrdersSection.coldCreateTarget([a, b], ready: [elsewhere]) == nil)
        // A pronta do cartao, mesmo que nao seja a primeira dele.
        #expect(OpenOrdersSection.coldCreateTarget([a, b], ready: [elsewhere, b]) == b)
    }

    @Test("F1: a retomada com tentativas anteriores so envia com a ausencia provada; existe fecha como criada; sem resposta, nada")
    func resumeSendsOnlyOnProvenAbsence() async {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let late = now.addingTimeInterval(-RenewBatchDriver.presenceAfterAttempt - 1)
        let early = now.addingTimeInterval(-5)
        var asked = 0
        // Sem tentativa anterior: envia, sem perguntar a rede.
        let noSleep: (Duration) async -> Void = { _ in }
        #expect(await LimitRenewalCenter.earlierAttempts(ids: [], attemptedAt: nil, now: now, sleep: noSleep) { asked += 1; return .unknown } == .send)
        #expect(asked == 0)
        #expect(await LimitRenewalCenter.earlierAttempts(ids: ["0x01"], attemptedAt: late, now: now, sleep: noSleep) { .exists } == .created)
        #expect(await LimitRenewalCenter.earlierAttempts(ids: ["0x01"], attemptedAt: early, now: now, sleep: noSleep) { .exists } == .created)
        #expect(await LimitRenewalCenter.earlierAttempts(ids: ["0x01"], attemptedAt: late, now: now, sleep: noSleep) { .unknown } == .unsure)
        // Ausente cedo demais (a API da ordem recem-enviada ainda atrasada): nao vale como prova.
        #expect(await LimitRenewalCenter.earlierAttempts(ids: ["0x01"], attemptedAt: early, now: now, sleep: noSleep) { .absent } == .unsure)
        #expect(await LimitRenewalCenter.earlierAttempts(ids: ["0x01"], attemptedAt: late, now: now, sleep: noSleep) { .absent } == .send)
    }

    /// As respostas de uma rede de mentira, uma por pergunta, e quantas vezes foi perguntada.
    final class Answers: @unchecked Sendable {
        var queue: [OrderPresence]
        var asked = 0
        init(_ queue: [OrderPresence]) { self.queue = queue }
        func next() -> OrderPresence {
            asked += 1
            return queue.isEmpty ? .unknown : queue.removeFirst()
        }
    }

    @Test("Auditoria 6, L1: a ausencia da tentativa anterior so vale em duas leituras, presenceRecheck uma da outra")
    func earlierAttemptsNeedTwoAbsentReads() async {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let late = now.addingTimeInterval(-RenewBatchDriver.presenceAfterAttempt - 1)
        func run(_ reads: [OrderPresence], stillWanted: Bool = true) async -> (LimitRenewalCenter.EarlierAttempts, asked: Int, slept: [Duration]) {
            let answers = Answers(reads)
            var slept: [Duration] = []
            let result = await LimitRenewalCenter.earlierAttempts(ids: ["0x01"], attemptedAt: late, now: now, sleep: { slept.append($0) },
                                                                  stillWanted: { stillWanted }) { answers.next() }
            return (result, answers.asked, slept)
        }
        // Ausente duas vezes, com a espera entre elas: envia. Antes, uma leitura so bastava.
        let twice = await run([.absent, .absent])
        #expect(twice.0 == .send && twice.asked == 2 && twice.slept == [RenewBatchDriver.presenceRecheck])
        // A segunda acha a ordem (a listagem atrasada): criada, nada sai.
        #expect(await run([.absent, .exists]).0 == .created)
        // A segunda sem resposta: incerta.
        #expect(await run([.absent, .unknown]).0 == .unsure)
        // A leitura deixou de valer na espera (a carteira trocada, o app travado): incerta, sem a segunda pergunta.
        let away = await run([.absent, .absent], stillWanted: false)
        #expect(away.0 == .unsure && away.asked == 1)
        // Existe ou sem resposta na primeira: sem espera nem segunda leitura.
        let first = await run([.exists])
        #expect(first.0 == .created && first.asked == 1 && first.slept.isEmpty)
        #expect(await run([.unknown]).asked == 1)
    }

    @Test("Auditoria 6, L1: a tentativa anotada tira a troca das prontas e das perguntaveis; o reenvio da mesma tela segue")
    func noteAttemptClearsReadiness() throws {
        let wallet = AllWalletsModeTests.wallet("A")
        let session = AllWalletsModeTests.session([wallet])
        defer { session.lock() }
        let center = LimitRenewalCenter.shared
        let record = Self.replacement(wallet: wallet.id)
        session.metadata.limitRenewals = [record]
        center.markReadyForTesting([record])
        #expect(center.readyReplacements.count == 1 && center.askableReplacements.count == 1)
        try center.noteAttempt(oldOrderID: Self.old, ids: ["0x01"], session: session)
        // Antes ela seguia pronta, e "Criar a ordem nova agora?" voltava com a resposta da tentativa perdida.
        #expect(center.readyReplacements.isEmpty && center.askableReplacements.isEmpty)
        // O "Enviar de novo" da tela que anotou manda os mesmos bytes: a anotacao de novo nao e recusada (o registro segue).
        try center.noteAttempt(oldOrderID: Self.old, ids: ["0x01"], session: session)
        #expect(session.metadata.limitRenewals?.first?.replacement?.attemptedOrderIDs == ["0x01"])
    }

    @Test("Auditoria 6, I5: o \"Desistir\" so para a troca sem resposta ha mais de um dia, e so tira o registro local")
    func stuckReplacementsAndGiveUp() throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let walletID = UUID()
        let longAgo = now.addingTimeInterval(-LimitRenewalCenter.stuckAfter - 60)
        func record(_ tag: String, attempted: Bool, at: Date?, unknownSince: Date? = longAgo) -> LimitRenewal {
            var item = Self.replacement(wallet: walletID, old: "0x" + String(repeating: tag, count: 56))
            if attempted { item.replacement?.attemptedOrderIDs = ["0x" + String(repeating: "ee", count: 56)] }
            item.replacement?.attemptedAt = at
            item.replacement?.presenceUnknownSince = unknownSince
            return item
        }
        let old = record("a1", attempted: true, at: longAgo)
        let recent = record("b2", attempted: true, at: now.addingTimeInterval(-3_600))
        let noAttempt = record("c3", attempted: false, at: nil)
        let answered = record("d4", attempted: true, at: now.addingTimeInterval(-3 * 86_400))
        // LOW-1 (auditoria 7): a tentativa velha, mas a primeira leitura sem resposta e de agora (o app aberto sem rede um dia
        // depois), ou de hora nenhuma, ou numa leitura so desta abertura: nada de "Desistir".
        let firstSilenceNow = record("e5", attempted: true, at: longAgo, unknownSince: now.addingTimeInterval(-60))
        let neverMarked = record("f6", attempted: true, at: longAgo, unknownSince: nil)
        let onePass = record("a7", attempted: true, at: longAgo)
        let all = [old, recent, noAttempt, answered, firstSilenceNow, neverMarked, onePass]
        func key(_ item: LimitRenewal) -> String { LimitReplacements.absenceKey(item.replacement!) }
        var passes = Dictionary(uniqueKeysWithValues: all.map { (key($0), 2) })
        passes[key(onePass)] = 1
        let unknown = Set(all.filter { $0.orderID != answered.orderID }.map(\.orderID))
        let spanned = Dictionary(uniqueKeysWithValues: all.map { (key($0), now.addingTimeInterval(-LimitRenewalCenter.stuckSpan)) })
        #expect(LimitRenewalCenter.stuck(all, unknown: unknown, unknownPasses: passes, firstUnknown: spanned, now: now) == [old.orderID])

        let wallet = AllWalletsModeTests.wallet("A")
        let session = AllWalletsModeTests.session([wallet])
        defer { session.lock() }
        let center = LimitRenewalCenter.shared
        var mine = Self.replacement(wallet: wallet.id)
        mine.replacement?.attemptedOrderIDs = ["0xfeed"]
        mine.replacement?.attemptedAt = Date().addingTimeInterval(-LimitRenewalCenter.stuckAfter - 60)
        mine.replacement?.presenceUnknownSince = Date().addingTimeInterval(-LimitRenewalCenter.stuckAfter - 60)
        let other = Self.replacement(wallet: wallet.id, old: "0x" + String(repeating: "cd", count: 56))
        session.metadata.limitRenewals = [mine, other]
        // Sem estar entre as sem resposta: nada sai.
        center.markReadyForTesting([])
        #expect(!center.discardStuck(oldOrderID: Self.old, session: session))
        #expect(session.metadata.limitRenewals?.count == 2)
        // LOW-1: marcada sem resposta, mas so uma leitura sem resposta nesta abertura: o "Desistir" confere de novo e recusa.
        let spanStart = Date().addingTimeInterval(-LimitRenewalCenter.stuckSpan - 60)
        center.markReadyForTesting([], stuck: [mine.orderID], unknownPasses: [key(mine): 1], firstUnknown: [key(mine): spanStart])
        #expect(!center.discardStuck(oldOrderID: Self.old, session: session))
        #expect(session.metadata.limitRenewals?.count == 2)
        // Auditoria 8, F1: duas leituras sem resposta, mas segundos uma da outra: recusa.
        center.markReadyForTesting([], stuck: [mine.orderID], unknownPasses: [key(mine): 2], firstUnknown: [key(mine): Date().addingTimeInterval(-20)])
        #expect(!center.discardStuck(oldOrderID: Self.old, session: session))
        #expect(session.metadata.limitRenewals?.count == 2)
        // Sem resposta: so o registro sai; o id tentado fica na outra troca como ordem que nao e dela.
        let droppedBefore = session.metadata.droppedReplacements ?? []
        center.markReadyForTesting([], stuck: [mine.orderID], unknownPasses: [key(mine): 2], firstUnknown: [key(mine): spanStart])
        #expect(center.discardStuck(oldOrderID: Self.old, session: session))
        #expect(session.metadata.limitRenewals?.map(\.orderID) == [other.orderID])
        #expect(session.metadata.limitRenewals?.first?.replacement?.foreignOrderIDs == ["0xfeed"])
        #expect(center.stuckReplacements.isEmpty)
        // Auditoria 8, F2: a troca fica no cartao das que nao foram renovadas, com o motivo do "Desistir", marcada sem "Criar de novo".
        let dropped = (session.metadata.droppedReplacements ?? []).filter { item in !droppedBefore.contains { $0.id == item.id } }
        #expect(dropped.count == 1)
        #expect(dropped.first?.id == Self.old.lowercased())
        #expect(dropped.first?.reason == LimitRenewalCenter.gaveUpNotice)
        #expect(dropped.first?.givenUp == true)
        #expect(dropped.first?.record.replacement?.attemptedOrderIDs == ["0xfeed"])
        #expect(center.droppedReplacements(session: session).first { $0.id == Self.old.lowercased() }?.givenUp == true)
    }

    @Test("Auditoria 8, F1: o \"Desistir\" exige leituras sem resposta desta abertura cobrindo 30 minutos; travar e a leitura cancelada nao contam")
    func stuckNeedsUnknownPassesSpanningThisRun() async throws {
        let wallet = AllWalletsModeTests.wallet("A")
        let session = AllWalletsModeTests.session([wallet])
        defer { session.lock() }
        let center = LimitRenewalCenter.shared
        center.markReadyForTesting([])
        // A tentativa de dois dias atras, e a primeira leitura sem resposta dela de 25 h atras (o app ficou fechado desde entao).
        let day = Date(timeIntervalSince1970: 1_900_000_000)
        var mine = Self.replacement(wallet: wallet.id)
        mine.replacement?.attemptedOrderIDs = ["0x01"]
        mine.replacement?.attemptedAt = day.addingTimeInterval(-2 * 86_400)
        mine.replacement?.presenceUnknownSince = day.addingTimeInterval(-25 * 3_600)
        session.metadata.limitRenewals = [mine]
        let key = LimitReplacements.absenceKey(mine.replacement!)
        let unknown: [String: LimitRenewalCenter.PresenceRead] = [mine.orderID: .init(key: key, presence: .unknown)]
        func stuck(at now: Date) -> Set<String> {
            LimitRenewalCenter.stuck(session.metadata.limitRenewals ?? [], unknown: [mine.orderID], unknownPasses: center.unknownPassesForTesting,
                                     firstUnknown: center.firstUnknownForTesting, now: now)
        }
        // Aberto sem internet: duas leituras sem resposta, segundos uma da outra. Antes bastava.
        center.notePresence(unknown, session: session, now: day)
        center.notePresence(unknown, session: session, now: day.addingTimeInterval(20))
        #expect(center.unknownPassesForTesting[key] == 2 && center.firstUnknownForTesting[key] == day)
        #expect(stuck(at: day.addingTimeInterval(20)).isEmpty)
        // As leituras desta abertura cobrem 30 minutos, sem resposta no meio: "Desistir".
        center.notePresence(unknown, session: session, now: day.addingTimeInterval(LimitRenewalCenter.stuckSpan))
        #expect(stuck(at: day.addingTimeInterval(LimitRenewalCenter.stuckSpan)) == [mine.orderID])
        // A primeira leitura com hora no futuro (o relogio voltou) conta como agora.
        #expect(LimitRenewalCenter.stuck(session.metadata.limitRenewals ?? [], unknown: [mine.orderID], unknownPasses: [key: 3],
                                         firstUnknown: [key: day.addingTimeInterval(3_600)], now: day.addingTimeInterval(LimitRenewalCenter.stuckSpan)).isEmpty)
        // Uma resposta no meio recomeca a conta (e a marca gravada sai).
        center.notePresence([mine.orderID: .init(key: key, presence: .absent)], session: session, now: day.addingTimeInterval(1_900))
        #expect(center.firstUnknownForTesting[key] == nil && center.unknownPassesForTesting[key] == nil)

        // Travar (`forget(nil)`) apaga as leituras desta abertura.
        center.notePresence(unknown, session: session, now: day)
        center.notePresence(unknown, session: session, now: day.addingTimeInterval(LimitRenewalCenter.stuckSpan))
        #expect(center.unknownPassesForTesting[key] == 2 && center.firstUnknownForTesting[key] == day)
        center.forget()
        #expect(center.unknownPassesForTesting.isEmpty && center.firstUnknownForTesting.isEmpty)

        // A leitura cancelada (`cancelReads`; o pedido cancelado volta `.unknown`) nao conta nem marca.
        session.metadata.limitRenewals = [mine]
        let cancelled = Task { @MainActor in center.finishPresence(unknown, wallet: wallet.id, session: session) }
        cancelled.cancel()
        #expect(await cancelled.value == false)
        #expect(center.unknownPassesForTesting.isEmpty && center.firstUnknownForTesting.isEmpty)
        // A mesma leitura sem cancelar conta.
        #expect(center.finishPresence(unknown, wallet: wallet.id, session: session))
        #expect(center.unknownPassesForTesting[key] == 1 && center.firstUnknownForTesting[key] != nil)
    }

    @Test("Auditoria 8, F3 e F4: a marca da primeira leitura sem resposta nao muda o registro para o resultado guardado; a recusa firme tira o \"Desistir\"")
    func settleCacheIgnoresTheMarkAndClearAttemptDropsStuck() throws {
        var a = Self.replacement(wallet: UUID())
        a.replacement?.attemptedOrderIDs = ["0x01"]
        a.replacement?.attemptedAt = Date(timeIntervalSince1970: 1_900_000_000)
        var marked = a
        marked.replacement?.presenceUnknownSince = Date(timeIntervalSince1970: 1_900_000_100)
        #expect(LimitRenewalCenter.sameRecords([a], [marked]))
        // O resto segue comparado: a tentativa (ids, hora), o pedido, a quantidade.
        var otherIDs = marked
        otherIDs.replacement?.attemptedOrderIDs = ["0x02"]
        #expect(!LimitRenewalCenter.sameRecords([a], [otherIDs]))
        var otherTime = marked
        otherTime.replacement?.attemptedAt = Date(timeIntervalSince1970: 1_900_000_001)
        #expect(!LimitRenewalCenter.sameRecords([a], [otherTime]))
        var otherVenue = marked
        otherVenue.venue = .both
        #expect(!LimitRenewalCenter.sameRecords([a], [otherVenue]))
        var otherOld = Self.replacement(wallet: a.walletID, old: "0x" + String(repeating: "cd", count: 56))
        otherOld.replacement?.attemptedOrderIDs = a.replacement?.attemptedOrderIDs
        otherOld.replacement?.attemptedAt = a.replacement?.attemptedAt
        #expect(!LimitRenewalCenter.sameRecords([a], [otherOld]))
        #expect(!LimitRenewalCenter.sameRecords([a], [a, a]))

        let wallet = AllWalletsModeTests.wallet("A")
        let session = AllWalletsModeTests.session([wallet])
        defer { session.lock() }
        let center = LimitRenewalCenter.shared
        var mine = Self.replacement(wallet: wallet.id)
        mine.replacement?.attemptedOrderIDs = ["0x01"]
        session.metadata.limitRenewals = [mine]
        center.markReadyForTesting([], stuck: [mine.orderID])
        center.clearAttempt(oldOrderID: Self.old, ids: ["0x01"], session: session)
        #expect(center.stuckReplacements.isEmpty)
    }

    @Test("Auditoria 7, LOW-1: a primeira leitura sem resposta da tentativa e gravada uma vez; a resposta a apaga; a chave da tentativa nao muda")
    func presenceUnknownSinceIsNotedOncePerAttempt() throws {
        let wallet = AllWalletsModeTests.wallet("A")
        let session = AllWalletsModeTests.session([wallet])
        defer { session.lock() }
        let center = LimitRenewalCenter.shared
        center.markReadyForTesting([])
        var mine = Self.replacement(wallet: wallet.id)
        let attemptedAt = Date(timeIntervalSince1970: 1_900_000_000)
        mine.replacement?.attemptedOrderIDs = ["0x01"]
        mine.replacement?.attemptedAt = attemptedAt
        session.metadata.limitRenewals = [mine]
        center.markReadyForTesting([mine])
        let key = LimitReplacements.absenceKey(mine.replacement!)
        func stored() -> LimitRenewal.Replacement? { session.metadata.limitRenewals?.first?.replacement }
        let first = Date(timeIntervalSince1970: 1_900_100_000)
        // Primeira sem resposta: a hora entra; a tentativa (ids, hora, chave) e as prontas ficam como estavam.
        center.notePresence([mine.orderID: .init(key: key, presence: .unknown)], session: session, now: first)
        #expect(stored()?.presenceUnknownSince == first && stored()?.attemptedAt == attemptedAt)
        #expect(LimitReplacements.absenceKey(stored()!) == key)
        #expect(center.readyReplacements.map(\.orderID) == [mine.orderID] && center.askableReplacements.count == 1)
        #expect(center.unknownPassesForTesting[key] == 1)
        // Segunda sem resposta: a hora da primeira fica; a contagem sobe.
        center.notePresence([mine.orderID: .init(key: key, presence: .unknown)], session: session, now: first.addingTimeInterval(600))
        #expect(stored()?.presenceUnknownSince == first && center.unknownPassesForTesting[key] == 2)
        // A leitura de outra tentativa (a chave lida nao e a gravada): nada grava.
        let before = session.metadata.limitRenewals
        center.notePresence([mine.orderID: .init(key: key + "x", presence: .absent)], session: session)
        #expect(session.metadata.limitRenewals == before)
        // A rede respondeu (ausente): a marca sai e a contagem zera.
        center.notePresence([mine.orderID: .init(key: key, presence: .absent)], session: session)
        #expect(stored()?.presenceUnknownSince == nil && center.unknownPassesForTesting[key] == nil)
        // Marcada de novo, e uma tentativa nova anotada: a marca sai com ela, e a contagem da tentativa velha tambem.
        center.notePresence([mine.orderID: .init(key: key, presence: .unknown)], session: session, now: first)
        #expect(stored()?.presenceUnknownSince == first)
        try center.noteAttempt(oldOrderID: Self.old, ids: ["0x02"], session: session)
        #expect(stored()?.presenceUnknownSince == nil && center.unknownPassesForTesting.isEmpty)
    }

    @Test("Auditoria 7, LOW-2: pronta na leitura, tentativa anotada antes do fim dela: no fim, a troca nao volta a ficar pronta")
    func readyVerdictRevalidatedAtTheEndOfThePass() throws {
        let wallet = AllWalletsModeTests.wallet("A")
        let session = AllWalletsModeTests.session([wallet])
        defer { session.lock() }
        let center = LimitRenewalCenter.shared
        let record = Self.replacement(wallet: wallet.id)
        let other = Self.replacement(wallet: wallet.id, old: "0x" + String(repeating: "cd", count: 56))
        session.metadata.limitRenewals = [record, other]
        // A leitura achou as duas prontas (o veredito aplicado com a tentativa ainda igual: o L1 de dentro da leitura passa).
        center.markReadyForTesting([record, other])
        let read = [record, other]
        let verdicts: [String: LimitRenewalCenter.ReplacementVerdict] = [record.orderID: .ready, other.orderID: .ready]
        // Ainda esperando uma leitura mais lenta, o dono confirma a etapa 2 desta: a tentativa a tira das prontas.
        try center.noteAttempt(oldOrderID: Self.old, ids: ["0x01"], session: session)
        #expect(!center.readyReplacements.contains { $0.orderID == record.orderID })
        // Fim da leitura: antes, o `.ready` guardado a punha de volta.
        let stored = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: wallet.id)
        let unchecked = LimitRenewalCenter.retainingReady(previous: center.readyReplacements, pending: stored, batchHeld: [], verdicts: verdicts)
        #expect(unchecked.contains { $0.orderID == record.orderID })
        let revalidated = LimitRenewalCenter.revalidatingReady(verdicts, read: read, stored: stored)
        #expect(revalidated[record.orderID] == .undecided && revalidated[other.orderID] == .ready)
        let ready = LimitRenewalCenter.retainingReady(previous: center.readyReplacements, pending: stored, batchHeld: [], verdicts: revalidated)
        #expect(ready.map(\.orderID) == [other.orderID])
    }

    @Test("Auditoria 6, I2: a ordem criada por uma tentativa anterior sai pelo caminho da ordem enviada")
    func closeAsCreatedMatchesTheSentPath() throws {
        let wallet = AllWalletsModeTests.wallet("A")
        let session = AllWalletsModeTests.session([wallet])
        defer { session.lock() }
        let uid = "0x" + String(repeating: "77", count: 56)
        var mine = Self.replacement(wallet: wallet.id)
        mine.replacement?.attemptedOrderIDs = [uid]
        let other = Self.replacement(wallet: wallet.id, old: "0x" + String(repeating: "cd", count: 56))
        session.metadata.limitRenewals = [mine, other]
        LimitRenewalCenter.shared.closeAsCreated(oldOrderID: Self.old, newIDs: [uid], session: session)
        // O registro sai, e o id da nova fica na outra troca como ordem que nao e dela (antes, so saia).
        #expect(session.metadata.limitRenewals?.map(\.orderID) == [other.orderID])
        #expect(session.metadata.limitRenewals?.first?.replacement?.foreignOrderIDs == [uid])
        // O refazer quando vencer da nova: so da CoW, pelo UID; nas duas ou na 1inch sem o plano dela, sem registro.
        let some = LimitRenewalCenter.renewalPlan(ids: [uid], plan: nil, venue: .cow)
        #expect(some != nil && some! == nil)
        #expect(LimitRenewalCenter.renewalPlan(ids: [uid], plan: nil, venue: .both) == nil)
        #expect(LimitRenewalCenter.renewalPlan(ids: ["0x" + String(repeating: "11", count: 32)], plan: nil, venue: .cow) == nil)
        #expect(LimitRenewalCenter.renewalPlan(ids: [], plan: nil, venue: .cow) == nil)
    }

    @Test("F4: o cancelamento na cadeia fica com a carteira que o enviou, e a lista de outra nao pergunta por ele")
    func cancelTransactionsBelongToTheSendingWallet() async {
        let book = OpenOrdersBook()
        let a = UUID(), b = UUID()
        let tx = "0x" + String(repeating: "ee", count: 32)
        // Sem a carteira, nada e acompanhado.
        book.markCancelling("o1", transaction: tx, chain: .base)
        #expect(book.cancelTransactions["o1"] == nil && book.cancelling["o1"] != nil)
        book.markCancelling("o2", transaction: tx, chain: .base, wallet: a)
        #expect(book.cancelTransactions["o2"]?.wallet == a)
        // A lista de B nao pergunta nada sobre a de A (nem a rede): a entrada fica.
        await book.settleCancellations(wallet: b)
        #expect(book.cancelTransactions["o2"]?.transaction == tx)
        // A de A com a carteira ja trocada no meio (`stillCurrent` falso): para antes de perguntar.
        await book.settleCancellations(wallet: a, stillCurrent: { false })
        #expect(book.cancelTransactions["o2"]?.transaction == tx)
    }
}

/// c-218, regra do dono de 19/12/2026: a troca nunca e bloqueada por uma troca ou um envio anterior sem resposta da rede. O
/// registro continua (Pendentes, a poda pela prova do prazo); o efeito dele na troca e so o aviso em cautela.
@MainActor
@Suite(.serialized)
struct UnsureSwapWarningTests {
    static func session(_ records: [UnsureSend]) -> (AppSession, WalletMeta) {
        let wallet = AllWalletsModeTests.wallet("Principal")
        let session = AllWalletsModeTests.session([wallet])
        session.metadata.unsureSends = records
        return (session, wallet)
    }

    static func record(_ wallet: UUID, hash: String, swap: Bool, now: Date) -> UnsureSend {
        let xrp = Asset.native(.xrpl)
        return UnsureSend(wallet: wallet, chainID: "xrpl", address: "rDono", hash: hash, sentAt: now, asset: xrp, amount: 1, recipient: nil,
                          bought: swap ? xrp : nil,
                          bound: UnsureBound(kind: .xrplLedger, last: 9, knownSince: now, expectedBy: now.addingTimeInterval(170)))
    }

    @Test("(a) Com uma troca sem resposta, a troca e o envio nao tem motivo de bloqueio; so o aviso")
    func swapRecordBlocksNothing() {
        let now = Date()
        let (session, wallet) = Self.session([])
        session.metadata.unsureSends = [Self.record(wallet.id, hash: "A1", swap: true, now: now)]
        // A montagem e a assinatura da troca nao leem mais o motivo; o do envio nao ve a troca.
        #expect(UnsureSendLedger.blockedReason(session, wallet: wallet.id, chain: .xrpl, address: "rDono") == nil)
        let swapWarning = UnsureSendLedger.warning(session, wallet: wallet.id, chain: .xrpl, address: "rDono", action: .swap, now: now)
        #expect(swapWarning?.hasPrefix("Uma troca anterior desta conta ficou sem resposta da rede e ainda pode entrar por cerca de 3 minutos.") == true)
        #expect(swapWarning?.hasSuffix("Se você trocar de novo agora, as duas podem ser executadas.") == true)
        let sendWarning = UnsureSendLedger.warning(session, wallet: wallet.id, chain: .xrpl, address: "rDono", action: .send, now: now)
        #expect(sendWarning?.hasSuffix("Se você enviar agora, a troca e o envio podem ser executados.") == true)
        // O registro continua em Pendentes.
        #expect(UnsureSendLedger.entries(session, wallet: wallet.id).count == 1)
        // Na EVM nao ha registro, nem aviso.
        #expect(UnsureSendLedger.warning(session, wallet: wallet.id, chain: .ethereum, address: "rDono", action: .swap) == nil)
    }

    @Test("(c) O envio sem resposta segura o envio, e na troca e so aviso")
    func sendRecordHoldsOnlySends() {
        let now = Date()
        let (session, wallet) = Self.session([])
        session.metadata.unsureSends = [Self.record(wallet.id, hash: "B1", swap: false, now: now)]
        #expect(UnsureSendLedger.blockedReason(session, wallet: wallet.id, chain: .xrpl, address: "rDono")?
            .hasPrefix("Um envio anterior desta conta ficou sem resposta da rede.") == true)
        #expect(UnsureSendLedger.warning(session, wallet: wallet.id, chain: .xrpl, address: "rDono", action: .swap, now: now)?
            .hasSuffix("Se você trocar agora, o envio e a troca podem ser executados.") == true)
        // No envio, o envio sem resposta nao vira aviso: ja e o motivo do bloqueio.
        #expect(UnsureSendLedger.warning(session, wallet: wallet.id, chain: .xrpl, address: "rDono", action: .send, now: now) == nil)
    }

    @Test("(d) O aviso aparece e some com o registro, sem nunca virar motivo de bloqueio da troca")
    func warningComesAndGoes() {
        let now = Date()
        let (session, wallet) = Self.session([])
        #expect(UnsureSendLedger.warning(session, wallet: wallet.id, chain: .xrpl, address: "rDono", action: .swap) == nil)
        let record = Self.record(wallet.id, hash: "C1", swap: true, now: now)
        #expect(UnsureSendLedger.record(session, record))
        #expect(UnsureSendLedger.warning(session, wallet: wallet.id, chain: .xrpl, address: "rDono", action: .swap, now: now) != nil)
        #expect(UnsureSendLedger.blockedReason(session, wallet: wallet.id, chain: .xrpl, address: "rDono") == nil)
        UnsureSendLedger.remove(session, hash: record.hash, wallet: wallet.id, chainID: "xrpl")
        #expect(UnsureSendLedger.warning(session, wallet: wallet.id, chain: .xrpl, address: "rDono", action: .swap) == nil)
    }
}

/// c-220, regra do dono de 19/12/2026: a troca a mercado na EVM nunca e bloqueada nem espera pela fila de nonces deste aparelho;
/// o aviso em cautela no lugar. O envio e a ordem limite seguem com o mesmo motivo de bloqueio de antes.
@MainActor
struct EVMSwapQueueWarningTests {
    static let address = "0x00000000000000000000000000000000000000aa"
    static let usdc = Asset(chainID: "ethereum", kind: .token(contract: "0x00000000000000000000000000000000000000c1"), symbol: "USDC",
                            name: "USD Coin", decimals: 6, coingeckoID: nil, isStablecoin: true, origin: .custom)

    static func session(_ entries: [PendingEVMTransaction]) -> (AppSession, WalletMeta) {
        let wallet = AllWalletsModeTests.wallet("Principal")
        let session = AllWalletsModeTests.session([wallet])
        session.metadata.pendingEVM = [NonceQueue.key(wallet: wallet.id, chain: .ethereum, address: address): entries]
        return (session, wallet)
    }

    @Test("Transacao anterior nao vista: a troca so tem o aviso; o envio e a ordem limite seguem bloqueados; o nonce e o seguinte")
    func unseenWarns() throws {
        let (session, wallet) = Self.session([PendingEVMTransaction(nonce: 7, hash: "0xaa", sentAt: Date(), sells: Asset.native(.ethereum).id, seen: false)])
        let warning = NonceQueue.swapWarning(session, wallet: wallet.id, chain: .ethereum, address: Self.address, asset: Self.usdc)
        #expect(warning?.hasPrefix("Uma transação anterior desta conta ainda não apareceu na rede. Se você trocar agora, esta troca fica na fila atrás dela") == true)
        // O plano sem transacao na cadeia (a ordem da CoW sem autorizacao) nao fica na fila: sem aviso.
        #expect(NonceQueue.swapWarning(session, wallet: wallet.id, chain: .ethereum, address: Self.address, asset: Self.usdc, usesNonce: false) == nil)
        // O envio e a ordem limite: o mesmo motivo de bloqueio de antes.
        #expect(NonceQueue.blockedReason(session, wallet: wallet.id, chain: .ethereum, address: Self.address, asset: nil)
            == "Uma transação anterior desta conta ainda não apareceu na rede. O app libera assim que ela aparecer.")
        // O nonce da troca: o seguinte ao da transacao em transito, nunca o dela (a rede ainda diz 7).
        let queue = try #require(NonceQueue.queue(session, wallet: wallet.id, chain: .ethereum, address: Self.address))
        #expect(queue.nextNonce == 8 && queue.pendingHashes == ["0xaa"])
    }

    @Test("Transacao anterior do mesmo ativo sem confirmar: a troca so tem o aviso; na moeda da rede, o texto proprio")
    func inFlightWarns() {
        let (session, wallet) = Self.session([PendingEVMTransaction(nonce: 3, hash: "0xbb", sentAt: Date(), sells: Self.usdc.id, seen: true)])
        #expect(NonceQueue.swapWarning(session, wallet: wallet.id, chain: .ethereum, address: Self.address, asset: Self.usdc)
            == "Uma transação anterior desta conta com USDC ainda não confirmou. Se você trocar agora, esta troca pode falhar na rede e ainda assim cobrar a taxa.")
        let eth = Asset.native(.ethereum)
        #expect(NonceQueue.swapWarning(session, wallet: wallet.id, chain: .ethereum, address: Self.address, asset: eth)?
            .hasPrefix("Uma transação anterior desta conta ainda não confirmou e ainda vai gastar ETH, pelo menos a taxa.") == true)
        // O envio e a ordem limite do mesmo ativo: o mesmo motivo de bloqueio de antes.
        #expect(NonceQueue.blockedReason(session, wallet: wallet.id, chain: .ethereum, address: Self.address, asset: Self.usdc, usesNonce: false)
            == "Uma transação anterior com USDC ainda não confirmou. O app libera assim que ela confirmar.")
        // Ja incluida num bloco, ou fora da EVM: nada.
        let (included, other) = Self.session([PendingEVMTransaction(nonce: 3, hash: "0xbb", sentAt: Date(), sells: Self.usdc.id, seen: true, included: true)])
        #expect(NonceQueue.swapWarning(included, wallet: other.id, chain: .ethereum, address: Self.address, asset: Self.usdc) == nil)
        #expect(NonceQueue.swapWarning(session, wallet: wallet.id, chain: .xrpl, address: Self.address, asset: Self.usdc) == nil)
    }
}
