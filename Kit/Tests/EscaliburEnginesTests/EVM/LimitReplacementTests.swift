import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines

/// A edicao ou renovacao que morre no meio da espera (M4 partes 2 e 3, 08/12/2026): o registro na lista cifrada de sempre,
/// sem formato novo, e a leitura da prova ao abrir o app, que nunca cria nada sozinha.
@Suite("Ordem limite: edicao que morre no meio da espera")
struct LimitReplacementTests {
    typealias H = EVMTradeHarness

    static let uid = "0x" + String(repeating: "ab", count: 32) + String(repeating: "9d", count: 20) + "7fffffff"

    static func record(_ replacement: LimitRenewal.Replacement?) -> LimitRenewal {
        var record = LimitRenewal(orderID: LimitRenewal.replacementPrefix + uid, walletID: UUID(), chainID: Chain.base.id,
                                  sellAssetID: "a", buyAssetID: "b", amountIn: 10, minimumOut: 9, validFor: 3_600,
                                  expiresAt: Date().addingTimeInterval(3_600), venue: .cow)
        record.replacement = replacement
        return record
    }

    @Test("O registro de antes decodifica sem o campo; o novo vai e volta igual; as referencias da prova saem dele")
    func format() throws {
        let old = Self.record(nil)
        var json = try JSONEncoder().encode(old)
        #expect(!(String(data: json, encoding: .utf8) ?? "").contains("replacement"))
        #expect(try JSONDecoder().decode(LimitRenewal.self, from: json) == old && !old.isReplacement)
        let replacement = LimitRenewal.Replacement(oldOrderID: Self.uid, oldVenue: .cow, cowCancelTx: "0x" + String(repeating: "11", count: 32),
                                                   shownSold: 3)
        let new = Self.record(replacement)
        json = try JSONEncoder().encode(new)
        #expect(try JSONDecoder().decode(LimitRenewal.self, from: json) == new && new.isReplacement)
        #expect(replacement.cowCancel?.uid == Hex.decode(Self.uid) && replacement.oneInchCancel == nil)
        let oneInch = LimitRenewal.Replacement(oldOrderID: "0x" + String(repeating: "22", count: 32), oldVenue: .oneInch,
                                               oneInchSlot: 7, oneInchCancelTx: "0x" + String(repeating: "33", count: 32), shownSold: 0)
        #expect(oneInch.oneInchCancel?.orderHash.count == 32 && oneInch.cowCancel == nil)
    }

    @Test("Sem prova: calado ate as 24 h de vida do registro, mesmo depois de 3 h; passadas, sai vencida; veredito sai na hora; sem registro de troca, sai")
    func states() async throws {
        let engine = H.engine(state: FakeTradeChain(), sources: [], transport: try H.baseTransport())
        let account = try EVMTestAccounts.testAccount(on: .base)
        // A CoW sem a transacao do cancelamento: nada se prova.
        let unproven = Self.record(LimitRenewal.Replacement(oldOrderID: Self.uid, oldVenue: .cow, shownSold: 0))
        #expect(await CancellationWait.replacementState(unproven, engine: engine, account: account, chain: .base) == .waiting)
        // Build 27 (17/12/2026): a recusa sem veredito depois de 3 h espera; antes, saia "sem prova".
        let afterThreeHours = Date().addingTimeInterval(3 * 3_600 + 60)
        #expect(await CancellationWait.replacementState(unproven, engine: engine, account: account, chain: .base, now: afterThreeHours)
                == .waiting)
        let afterLifetime = Date().addingTimeInterval(CancellationWait.replacementReadyLifetime + 60)
        #expect(await CancellationWait.replacementState(unproven, engine: engine, account: account, chain: .base, now: afterLifetime)
                == .gone(CancellationWait.replacementExpired))
        // O cancelamento na rede sem recibo (pendente ou sem resposta) depois de 3 h: espera. Falhou na rede: veredito, sai.
        let sent = Self.record(LimitRenewal.Replacement(oldOrderID: Self.uid, oldVenue: .cow, cowCancelTx: "0x" + String(repeating: "11", count: 32),
                                                        shownSold: 0))
        #expect(await CancellationWait.replacementState(sent, engine: engine, account: account, chain: .base, now: afterThreeHours,
                                                        transactionStatus: { _ in .pending }) == .waiting)
        #expect(await CancellationWait.replacementState(sent, engine: engine, account: account, chain: .base, now: afterThreeHours,
                                                        transactionStatus: { _ in nil }) == .waiting)
        // Bug hunt H3: o veredito passadas as 24 h continua veredito (o estado e lido antes da idade).
        #expect(await CancellationWait.replacementState(sent, engine: engine, account: account, chain: .base, now: afterLifetime,
                                                        transactionStatus: { _ in .failed(reason: "x") }) == .gone(CancellationWait.replacementCancelFailed))
        #expect(await CancellationWait.replacementState(sent, engine: engine, account: account, chain: .base, now: afterThreeHours,
                                                        transactionStatus: { _ in .failed(reason: "revert") })
                == .gone(CancellationWait.replacementCancelFailed))
        #expect(await CancellationWait.replacementState(sent, engine: engine, account: account, chain: .base, now: afterLifetime,
                                                        transactionStatus: { _ in .pending }) == .gone(CancellationWait.replacementExpired))
        #expect(await CancellationWait.replacementState(Self.record(nil), engine: engine, account: account, chain: .base)
                == .gone(CancellationWait.replacementUnproven))
    }

    struct Refused: Error {}

    @Test("Transicoes: grava antes do cancelamento (recusada, a lista nao muda e o erro sobe), completa a base da CoW, sai quando a nova sai; a antiga refeita para a etapa 2")
    func transitions() throws {
        let wallet = UUID()
        let old = OpenOrder(id: Self.uid, chain: .base, sellAssetID: "a", buyAssetID: "b", remainingSell: 60, minimumBuy: 1, expiresAt: nil,
                            sources: 2, cancellations: [.onchain], totalSell: 100, venue: .cow)
        let record = LimitReplacements.record(walletID: wallet, chainID: Chain.base.id, sellAssetID: "a", buyAssetID: "b", amountIn: 60,
                                              minimumOut: 5, validFor: nil, venue: .cow, old: old, cancelTransaction: "0xaa", oneInchSlot: nil)
        #expect(record.replacement?.shownSold == 40 && record.replacement?.cowCancelTx == "0xaa" && record.isReplacement)
        #expect(record.replacement?.renewLimit == nil)
        let renewing = LimitReplacements.record(walletID: wallet, chainID: Chain.base.id, sellAssetID: "a", buyAssetID: "b", amountIn: 60,
                                                minimumOut: 5, validFor: nil, venue: .cow, old: old, cancelTransaction: "0xaa", oneInchSlot: nil,
                                                renewLimit: true)
        #expect(renewing.replacement?.renewLimit == true)
        #expect(try JSONDecoder().decode(LimitRenewal.self, from: try JSONEncoder().encode(renewing)) == renewing)
        let unrelated = LimitRenewal(orderID: "0x" + String(repeating: "cd", count: 56), walletID: wallet, chainID: Chain.base.id,
                                     sellAssetID: "a", buyAssetID: "b", amountIn: 1, minimumOut: 1, validFor: 60, expiresAt: Date())
        // Gravacao recusada: o erro sobe e quem chama nao recebe lista nova (nao cancela).
        #expect(throws: Refused.self) { _ = try LimitReplacements.adding(record, to: [unrelated]) { _ in throw Refused() } }
        var saved: [LimitRenewal] = []
        let list = try LimitReplacements.adding(record, to: [unrelated]) { saved = $0 }
        #expect(list == saved && list.count == 2 && LimitReplacements.pending(list, wallet: wallet) == [record])
        // A mesma ordem antiga de novo substitui, nunca duplica.
        #expect(try LimitReplacements.adding(record, to: list) { _ in }.count == 2)
        let base = CoWCancelBase(number: 7, hash: "0x" + String(repeating: "07", count: 32), filled: 40)
        let updated = LimitReplacements.updatingCoWCancel(oldOrderID: Self.uid, transaction: "0xbb", base: base, in: list)
        #expect(updated.first { $0.isReplacement }?.replacement?.cowCancelTx == "0xbb"
                && updated.first { $0.isReplacement }?.replacement?.cowCancelBase == base)
        let rebuilt = try #require(LimitReplacements.oldOrder(record, chain: .base))
        #expect(rebuilt.id == Self.uid && rebuilt.venue == .cow
                && (rebuilt.totalSell ?? 0).subtractingReportingUnderflow(rebuilt.remainingSell) == 40)
        let done = LimitReplacements.removing(oldOrderID: Self.uid, from: updated)
        #expect(done == [unrelated] && LimitReplacements.pending(done, wallet: wallet).isEmpty)
    }

    @Test("M3: a retomada contra o preco de agora; vencida em 24 h; B4: ordem ja criada e refazer da ordem em troca")
    func resumeChecks() async throws {
        // Vender 1 (6 casas) por 3.000 (6 casas) com o mercado a 3.500: 14% abaixo, pede aceite; a 7.000, bloqueia.
        #expect(LimitResumeCheck.of(amountIn: 1_000_000, minimumOut: 3_000_000_000, sellDecimals: 6, buyDecimals: 6, sellPrice: 3_500, buyPrice: 1).needsConsent)
        #expect(LimitResumeCheck.of(amountIn: 1_000_000, minimumOut: 3_000_000_000, sellDecimals: 6, buyDecimals: 6, sellPrice: 7_000, buyPrice: 1).blocks)
        #expect(LimitResumeCheck.of(amountIn: 1_000_000, minimumOut: 3_000_000_000, sellDecimals: 6, buyDecimals: 6, sellPrice: 2_900, buyPrice: 1) == .fine)
        #expect(LimitResumeCheck.of(amountIn: 1, minimumOut: 1, sellDecimals: 6, buyDecimals: 6, sellPrice: nil, buyPrice: 1).needsConsent)
        // Pronto ha mais de 24 h: sai com aviso.
        let engine = H.engine(state: FakeTradeChain(), sources: [], transport: try H.baseTransport())
        let record = Self.record(LimitRenewal.Replacement(oldOrderID: Self.uid, oldVenue: .cow, shownSold: 0, savedAt: Date().addingTimeInterval(-90_000)))
        #expect(await CancellationWait.replacementState(record, engine: engine, account: try EVMTestAccounts.testAccount(on: .base), chain: .base)
                == .gone(CancellationWait.replacementExpired))
        // B4: o refazer da ordem em troca nao pergunta; a ordem igual criada depois do registro conta como ja criada.
        #expect(LimitReplacements.inReplacement(Self.uid.uppercased(), list: [record]))
        let made = OpenOrder(id: "0xnova", chain: .base, sellAssetID: "a", buyAssetID: "b", remainingSell: 10, minimumBuy: 9, expiresAt: nil,
                             sources: 2, cancellations: [.onchain], totalSell: 10, createdAt: Date())
        #expect(LimitReplacements.alreadyCreated(record, open: [made]))
        let older = OpenOrder(id: "0xvelha", chain: .base, sellAssetID: "a", buyAssetID: "b", remainingSell: 10, minimumBuy: 9, expiresAt: nil,
                              sources: 2, cancellations: [.onchain], totalSell: 10, createdAt: Date().addingTimeInterval(-200_000))
        #expect(!LimitReplacements.alreadyCreated(record, open: [older]))
    }

    @Test("LOW-1: presenceUnknownSince decodifica ausente no registro antigo, vai e volta, e sai a cada tentativa nova")
    func presenceUnknownSince() throws {
        // O registro gravado antes do campo (o JSON sem ele) decodifica com nil.
        var replacement = LimitRenewal.Replacement(oldOrderID: Self.uid, oldVenue: .cow, shownSold: 0)
        replacement.attemptedOrderIDs = ["0x01"]
        let old = Self.record(replacement)
        let json = try JSONEncoder().encode(old)
        #expect(!(String(data: json, encoding: .utf8) ?? "").contains("presenceUnknownSince"))
        #expect(try JSONDecoder().decode(LimitRenewal.self, from: json).replacement?.presenceUnknownSince == nil)
        // Com o campo: vai e volta igual, e entra na igualdade.
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        var marked = old
        marked.replacement?.presenceUnknownSince = since
        #expect(marked != old)
        #expect(try JSONDecoder().decode(LimitRenewal.self, from: JSONEncoder().encode(marked)) == marked)
        // Tentativa nova (mesmo com o id ja anotado): sai.
        let noted = LimitReplacements.notingAttempt(oldOrderID: Self.uid, ids: ["0x02"], in: [marked], at: Date())
        #expect(noted.first?.replacement?.presenceUnknownSince == nil && noted.first?.replacement?.attemptedOrderIDs == ["0x01", "0x02"])
        let renoted = LimitReplacements.notingAttempt(oldOrderID: Self.uid, ids: ["0x01"], in: [marked])
        #expect(renoted.first?.replacement?.presenceUnknownSince == nil)
        // Sem ids, ou de outra antiga: nada muda.
        #expect(LimitReplacements.notingAttempt(oldOrderID: Self.uid, ids: [], in: [marked]) == [marked])
        #expect(LimitReplacements.notingAttempt(oldOrderID: "0xoutra", ids: ["0x02"], in: [marked]) == [marked])
        // Recusa firme de um id da tentativa: sai; de um id que nao estava: fica.
        var two = marked
        two.replacement?.attemptedOrderIDs = ["0x01", "0x02"]
        #expect(LimitReplacements.clearingAttempt(oldOrderID: Self.uid, ids: ["0x02"], in: [two]).first?.replacement?.presenceUnknownSince == nil)
        #expect(LimitReplacements.clearingAttempt(oldOrderID: Self.uid, ids: ["0x01", "0x02"], in: [two]).first?.replacement?.presenceUnknownSince == nil)
        #expect(LimitReplacements.clearingAttempt(oldOrderID: Self.uid, ids: ["0x09"], in: [two]).first?.replacement?.presenceUnknownSince == since)
    }

    @Test("LOW-1: presenceUnknown(longerThan:now:) conta da primeira leitura sem resposta; hora no futuro conta como agora")
    func presenceUnknownHelper() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var replacement = LimitRenewal.Replacement(oldOrderID: Self.uid, oldVenue: .cow, shownSold: 0)
        #expect(!replacement.presenceUnknown(longerThan: 86_400, now: now))
        replacement.presenceUnknownSince = now.addingTimeInterval(-86_400)
        #expect(!replacement.presenceUnknown(longerThan: 86_400, now: now))
        replacement.presenceUnknownSince = now.addingTimeInterval(-86_401)
        #expect(replacement.presenceUnknown(longerThan: 86_400, now: now))
        #expect(replacement.presenceUnknown(longerThan: 0, now: now))
        replacement.presenceUnknownSince = now.addingTimeInterval(10 * 86_400)
        #expect(!replacement.presenceUnknown(longerThan: 86_400, now: now))
        #expect(!replacement.presenceUnknown(longerThan: 0, now: now))
    }
}
