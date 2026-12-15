@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines

/// Pentest de 15/12/2026, segunda passada: as regras puras de N1, N2, N4 e N5 (o lote contra o mundo modelado fica em
/// `RenewBatchModelTests`).
@Suite("Renovar todas: segunda passada do pentest de 15/12/2026")
struct RenewSecondPassTests {
    static let wallet = UUID()
    static let uid = "0x" + String(repeating: "ab", count: 32) + String(repeating: "9d", count: 20) + "7fffffff"
    static let hash = "0x" + String(repeating: "c1", count: 32)

    /// O registro do lote de um par (a CoW `uid`, a irma `hash`).
    static func batchPair(cancelTx: String? = "0xtx1") -> LimitRenewal {
        var record = LimitRenewal(orderID: LimitRenewal.replacementPrefix + uid, walletID: wallet, chainID: Chain.base.id,
                                  sellAssetID: "a", buyAssetID: "b", amountIn: 10, minimumOut: 9, validFor: 3_600,
                                  expiresAt: Date().addingTimeInterval(3_600), venue: .both)
        var replacement = LimitRenewal.Replacement(oldOrderID: uid, oldVenue: .cow, oneInchHash: hash, oneInchCancelTx: cancelTx, shownSold: 0)
        replacement.batch = true
        replacement.cowOffchainBatch = true
        record.replacement = replacement
        return record
    }

    static func order(_ id: String, venue: LimitOrderVenue, sibling: String? = nil) -> OpenOrder {
        OpenOrder(id: id, chain: .base, sellAssetID: "a", buyAssetID: "b", remainingSell: 10, minimumBuy: 1, expiresAt: nil, sources: 1,
                  cancellations: [.onchain], totalSell: 10, venue: venue, siblingID: sibling)
    }

    static func single(_ old: OpenOrder, now: Date = Date()) -> LimitRenewal {
        LimitReplacements.record(walletID: wallet, chainID: Chain.base.id, sellAssetID: "a", buyAssetID: "b", amountIn: 10, minimumOut: 9,
                                 validFor: nil, venue: old.venue, old: old, cancelTransaction: "0xsingle", oneInchSlot: nil, now: now)
    }

    @Test("N1: a troca de uma ordem so nunca grava por cima do lote, pela antiga ou pela irma, sem caixa; a propria tela grava de novo")
    func singleRefusedOverBatch() throws {
        let list = [Self.batchPair()]
        // Pela metade da 1inch do par (a chave e outra: so a irma liga as duas), em maiusculas.
        let oneInch = Self.order(Self.hash.uppercased(), venue: .oneInch, sibling: Self.uid.uppercased())
        #expect(throws: SendEngineError.message(LimitReplacements.inProgress)) {
            _ = try LimitReplacements.addingSingle(Self.single(oneInch), old: oneInch, to: list, ownSavedAt: nil) { _ in }
        }
        // Pela da CoW (a mesma chave do lote).
        let cow = Self.order(Self.uid, venue: .cow, sibling: Self.hash)
        #expect(throws: SendEngineError.message(LimitReplacements.inProgress)) {
            _ = try LimitReplacements.addingSingle(Self.single(cow), old: cow, to: list, ownSavedAt: nil) { _ in }
        }
        // Nem a hora do registro do lote o libera: o lote nunca e "a propria tela".
        let batchSaved = try #require(list.first?.replacement?.savedAt)
        #expect(LimitReplacements.blocking([Self.uid], in: list, ownSavedAt: batchSaved) != nil)
        // A ordem livre grava; o "Enviar de novo" da mesma tela (a mesma hora) grava de novo; outra tela, nao.
        let free = Self.order("0x" + String(repeating: "ee", count: 56), venue: .cow)
        let mine = Self.single(free)
        let saved = try LimitReplacements.addingSingle(mine, old: free, to: list, ownSavedAt: nil) { _ in }
        #expect(saved.count == 2)
        let again = try LimitReplacements.addingSingle(Self.single(free), old: free, to: saved, ownSavedAt: mine.replacement?.savedAt) { _ in }
        #expect(again.count == 2)
        #expect(throws: SendEngineError.message(LimitReplacements.inProgress)) {
            _ = try LimitReplacements.addingSingle(Self.single(free), old: free, to: saved, ownSavedAt: Date.distantPast) { _ in }
        }
        // A lista de ordens: a ordem (ou a irma) numa troca em curso tem o Editar, o Renovar e o Cancelar desligados.
        #expect(LimitReplacements.inRenewal(Self.order(Self.hash, venue: .oneInch), list: list))
        #expect(LimitReplacements.inRenewal(Self.order("0xoutra", venue: .cow, sibling: Self.hash.uppercased()), list: list))
        #expect(!LimitReplacements.inRenewal(free, list: list))
    }

    @Test("N2: as trocas em curso de agora, pela antiga e pela irma, sem caixa")
    func busyIDs() {
        let list = [Self.batchPair()]
        let busy = LimitReplacements.busyIDs(list)
        #expect(busy == [Self.uid.lowercased(), Self.hash.lowercased()])
        #expect(LimitReplacements.busyIDs(list, wallet: UUID()).isEmpty)
        #expect(LimitReplacements.busyIDs(list, chainID: Chain.ethereum.id).isEmpty)
    }

    @Test("N4: a marca de transmitido so com todos os registros do bloco e a transacao certa; a retirada so do que ainda nao foi")
    func neverBroadcastMarks() async {
        var record = Self.batchPair()
        record.replacement?.cancelBroadcast = false
        record.replacement?.cancelSavedAt = Date().addingTimeInterval(-CancellationWait.neverBroadcastAfter - 5)
        let list = [record]
        #expect(LimitReplacements.notingCancelBroadcast(hashes: [Self.hash.uppercased()], transactions: ["0xtx2"], wallet: Self.wallet, in: list) == nil)
        #expect(LimitReplacements.notingCancelBroadcast(hashes: [Self.hash, "0xfalta"], transactions: ["0xtx1"], wallet: Self.wallet, in: list) == nil)
        #expect(LimitReplacements.notingCancelBroadcast(hashes: [Self.hash], transactions: ["0xtx1"], wallet: UUID(), in: list) == nil)
        let marked = LimitReplacements.notingCancelBroadcast(hashes: [Self.hash.uppercased()], transactions: ["0xtx1"], wallet: Self.wallet, in: list)
        #expect(marked?.first?.replacement?.cancelBroadcast == true)
        // A retirada atomica: o marcado fica; o que nunca foi sai.
        let (kept, goneMarked) = LimitReplacements.droppingNeverBroadcast(oldOrderIDs: [Self.uid], wallet: Self.wallet, in: marked ?? [])
        #expect(kept.count == 1 && goneMarked.isEmpty)
        let (left, gone) = LimitReplacements.droppingNeverBroadcast(oldOrderIDs: [Self.uid.uppercased()], wallet: Self.wallet, in: list)
        #expect(left.isEmpty && gone == [Self.uid.lowercased()])
        // Desfeita a marca, volta a "nunca transmitido".
        #expect(LimitReplacements.notingCancelNotBroadcast(hashes: [Self.hash], wallet: Self.wallet, in: marked ?? []).first?.replacement?.cancelBroadcast == false)
        // O aviso: so com a marca falsa, a folga passada e a transacao sem recibo.
        let now = Date()
        #expect(await CancellationWait.neverBroadcast(record, now: now, status: { _ in nil }) == CancellationWait.pairNeverBroadcastNotice)
        #expect(await CancellationWait.neverBroadcast(record, now: now, status: { _ in .pending }) == CancellationWait.pairNeverBroadcastNotice)
        #expect(await CancellationWait.neverBroadcast(record, now: now, status: { _ in .confirmed(detail: nil) }) == nil)
        #expect(await CancellationWait.neverBroadcast(record, now: now.addingTimeInterval(-60), status: { _ in nil }) == nil)
        #expect(await CancellationWait.neverBroadcast(marked?.first ?? record, now: now, status: { _ in nil }) == nil)
        var legacy = record
        legacy.replacement?.cancelBroadcast = nil
        #expect(await CancellationWait.neverBroadcast(legacy, now: now, status: { _ in nil }) == nil)
        // O registro de antes deste campo decodifica, e o novo vai e volta.
        #expect((try? JSONDecoder().decode(LimitRenewal.self, from: JSONEncoder().encode(record))) == record)
    }

    @Test("N5: o envio que parou antes de sair do aparelho deixa de contar como tentado; so quem anotou desfaz")
    func sendStateForget() {
        let state = OneInchOrderRecords.SendState()
        #expect(state.idle(Self.hash))
        #expect(state.noteAttempted(Self.hash.uppercased()))
        #expect(!state.noteAttempted(Self.hash))
        #expect(!state.idle(Self.hash))
        state.forgetAttempt(Self.hash)
        #expect(state.idle(Self.hash))
    }

    @Test("I5: o aparelho adiantado mais de 5 minutos nao vira a hora do aceite; ate isso, a maior das duas")
    func deviceAheadCap() {
        let chain = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(CancellationWait.offchainAcceptedAt(device: chain.addingTimeInterval(900), chain: chain) == chain.addingTimeInterval(120))
        #expect(CancellationWait.offchainAcceptedAt(device: chain.addingTimeInterval(299), chain: chain) == chain.addingTimeInterval(299))
        #expect(CancellationWait.offchainAcceptedAt(device: chain.addingTimeInterval(-600), chain: chain) == chain)
    }

    @Test("I3: o prazo de uma base gravada vence no mesmo segundo, nunca passa do pedido; sem base, o de sempre")
    func deadlineFromBase() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let month: TimeInterval = 2_592_000
        let account = DerivedAccount(chainID: "base", path: DerivationPath(components: []), address: "0x" + String(repeating: "9d", count: 20),
                                     publicKey: [], accountXPub: nil)
        let usdc = Asset(chainID: "base", kind: .token(contract: "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"), symbol: "USDC",
                         name: "USD Coin", decimals: 6, coingeckoID: nil, isStablecoin: true)
        var request = LimitOrderRequest(walletID: Self.wallet, chain: .base, account: account, sell: usdc, buy: .native(.base),
                                        amountIn: 1, minimumOut: 1, validFor: month)
        #expect(request.validFor(at: base.addingTimeInterval(37)) == month)
        request.validFrom = base
        for delay in [0.0, 0.2, 0.7, 37.4, 3_600] {
            let now = base.addingTimeInterval(delay)
            let validFor = try? #require(request.validFor(at: now))
            #expect((validFor ?? .infinity) <= month)
            #expect(floor(now.timeIntervalSince1970 + (validFor ?? 0)) == base.timeIntervalSince1970 + month)
        }
    }
}
