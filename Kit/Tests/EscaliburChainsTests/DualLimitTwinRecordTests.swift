import EscaliburCore
import Foundation
import Testing
@testable import EscaliburChains

/// O registro das gemeas de uma ordem nas duas, sem rede (revisao de 05/12/2026): a marca quando uma das duas fechou sem
/// executar, quando o registro sai, a juncao por id depois de uma leitura e a copia minima do segundo plano (sem assinatura
/// nenhuma desde a decisao do dono de 07/12/2026, e o arquivo de antes limpo).
@Suite("Registro das gemeas da ordem nas duas")
struct DualLimitTwinRecordTests {
    static let wallet = UUID()

    static func twin(_ n: UInt8 = 1, wallet: UUID = wallet, validTo: UInt32 = 2_000_000_000) -> DualLimitTwin {
        DualLimitTwin(walletID: wallet, chainID: Chain.base.id, cowUID: "0x" + String(repeating: String(format: "%02x", n), count: 56),
                      oneInchHash: "0x" + String(repeating: "cd", count: 32), oneInchSlot: UInt64(n), validTo: validTo,
                      sellAssetID: "base:usdc", buyAssetID: "base:weth", sellAmount: 100, minimumBuy: 1)
    }

    @Test("Uma fechou na rede sem executar: a que sobra e uma ordem simples (so a da CoW ou so a da 1inch)")
    func oneSideClosed() {
        var twin = Self.twin()
        #expect(twin.mark == .bothOpen)
        twin.oneInchClosed = true
        // Fechada sem a prova de que nao executou antes (revisao de 07/12/2026): o par segue ligado.
        #expect(twin.mark == .oneInchClosedUnproven)
        twin.oneInchCancelProved = true
        #expect(twin.mark == .onlyCoWOpen)
        var other = Self.twin()
        other.cowCancelledOnChain = true
        // O `filledAmount` no maximo nao diz que a da CoW nao executou antes (pentest final de 07/12/2026): sem a prova, o
        // par segue ligado; com ela, a da 1inch volta a ser uma ordem simples.
        #expect(other.mark == .cowCancelledUnproven)
        other.cowCancelProved = true
        #expect(other.mark == .onlyOneInchOpen)
        // As duas fechadas: encerrado, e o registro sai ja.
        twin.cowCancelledOnChain = true
        #expect(twin.mark == .settled && twin.retired(now: Date(timeIntervalSince1970: 0)))
        // A da CoW executou em parte e a da 1inch segue: a 1inch ainda vale (nao e uma ordem simples).
        var part = Self.twin()
        part.cowFilledAmount = 40
        #expect(part.mark == .stillValidOnOneInch)
    }

    @Test("Quando o registro sai: a 1inch executada e a CoW aberta ficam ate a rede encerrar a CoW ou o prazo; as duas executadas, 7 dias")
    func retirement() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        var twin = Self.twin()
        twin.oneInchFilled = true
        // A outra ainda vale: o registro fica (a lista mostra "a outra ordem do par executou; esta ainda vale").
        #expect(twin.mark == .oneInchFilledCowOpen)
        #expect(!twin.retired(now: now.addingTimeInterval(30 * 86_400)))
        // A da CoW cancelada na rede: nada mais a fazer, sai na hora.
        var closed = twin
        closed.cowCancelledOnChain = true
        #expect(closed.mark == .settled && closed.retired(now: now))
        // Ou 1 hora depois do prazo.
        #expect(twin.retired(now: Date(timeIntervalSince1970: TimeInterval(twin.validTo) + 3_601)))
        // As duas executadas: 7 dias na lista.
        var both = twin
        both.cowFilledAmount = 100
        both.bothFilledAt = now
        #expect(both.mark == .bothFilled && !both.retired(now: now.addingTimeInterval(6 * 86_400)))
        #expect(both.retired(now: now.addingTimeInterval(7 * 86_400 + 1)))
    }

    @Test("O prazo pela hora da rede: sem ela nada vence, com uma hora de folga")
    func retirementByChainTime() {
        let twin = Self.twin(validTo: 1_900_000_000)
        let late = Date(timeIntervalSince1970: 1_900_000_000 + 3_601)
        // O relogio do aparelho adiantado nao conta: sem a hora da rede, nada vence.
        #expect(!twin.retired(now: late, chainTime: nil))
        #expect(!twin.retired(now: late, chainTime: Date(timeIntervalSince1970: 1_900_000_000 + 3_600)))
        #expect(twin.retired(now: Date(timeIntervalSince1970: 0), chainTime: late))
    }

    @Test("Os registros gravados antes de 07/12/2026 (com o cancelamento da CoW assinado) abrem, e a proxima gravacao tira a assinatura")
    func legacyRecordDecodes() throws {
        let twin = Self.twin()
        var json = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(twin)) as! [String: Any]
        json["cowCancellation"] = ["chainID": Chain.base.id, "raw": [1, 2, 3], "encoded": "0x010203", "id": "0xab"]
        json["cancellationSentAt"] = 1_000.0
        json["cancellationAccepted"] = true
        json["cancellationRefused"] = false
        json["oneInchFilledAt"] = 900.0
        let old = try JSONSerialization.data(withJSONObject: json)
        let decoded = try JSONDecoder().decode(DualLimitTwin.self, from: old)
        #expect(decoded == twin)
        let rewritten = String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self)
        for key in DualLimitTwinWatchEntry.legacyKeys { #expect(!rewritten.contains(key)) }
    }

    @Test("Depois de uma leitura: junta por id, tira so o lido e aposentado, e nada volta de carteira removida")
    func mergeAfterRead() {
        let a = Self.twin(1)
        let b = Self.twin(2)
        let c = Self.twin(3)
        var aRead = a
        aRead.oneInchFilled = true
        // A leitura levou a e b; voltou a (atualizada); b saiu (aposentada). c foi gravada durante a leitura: fica.
        let after = DualLimitTwin.afterRead([a, b, c], read: [a.id, b.id], returned: [aRead], wallets: [Self.wallet])
        #expect(after.map(\.id) == [a.id, c.id])
        #expect(after.first?.oneInchFilled == true)
        // O que a rede ja mostrou so cresce: o guardado agora ja tinha a CoW executada em parte.
        var aNow = a
        aNow.cowFilledAmount = 40
        let grown = DualLimitTwin.afterRead([aNow], read: [a.id], returned: [aRead], wallets: [Self.wallet])
        #expect(grown.first?.oneInchFilled == true && grown.first?.cowFilledAmount == 40)
        // Tirada durante a leitura (nao esta mais guardada): nao volta.
        #expect(DualLimitTwin.afterRead([c], read: [a.id], returned: [aRead], wallets: [Self.wallet]).map(\.id) == [c.id])
        // A carteira removida durante a leitura: nada dela fica, nem o que voltou.
        let gone = Self.twin(4, wallet: UUID())
        #expect(DualLimitTwin.afterRead([a, gone], read: [a.id, gone.id], returned: [aRead, gone], wallets: [Self.wallet]).map(\.id) == [a.id])
        // Uma rede que nao respondeu nao conta como lida: o registro dela fica.
        #expect(DualLimitTwin.afterRead([a, b], read: [], returned: [], wallets: [Self.wallet]).map(\.id) == [a.id, b.id])
    }

    @Test("A copia minima do segundo plano: so o UID, a rede, a faixa, o prazo e o aviso; nenhuma assinatura, valor ou carteira")
    func minimalEntry() throws {
        var twin = Self.twin()
        twin.oneInchCancelTx = "0x" + String(repeating: "ee", count: 32)
        let entry = DualLimitTwinWatchEntry(twin)
        let json = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(entry)) as! [String: Any]
        #expect(Set(json.keys) == ["cowUID", "chainID", "oneInchSlot", "validTo"])
        #expect(entry.owner == twin.owner && entry.fillNotified == nil)
        // O que o vigia le: o UID, a faixa e o prazo; nada do resto.
        let read = entry.twin
        #expect(read.cowUID == twin.cowUID && read.oneInchSlot == twin.oneInchSlot && read.validTo == twin.validTo)
        #expect(read.oneInchHash.isEmpty && read.sellAmount.isZero && read.sellAssetID.isEmpty)
        // A gemea que ja chegou executada nao vira aviso.
        var filled = twin
        filled.oneInchFilled = true
        #expect(DualLimitTwinWatchEntry(filled).fillNotified == true)
    }

    @Test("A copia sai do arquivo: vencida pela hora da rede, ja avisada, ou sem mais o que avisar; o relogio do aparelho so no teto de 30 dias")
    func entryRetirement() {
        let twin = Self.twin()
        let now = Date(timeIntervalSince1970: TimeInterval(twin.validTo) - 86_400)
        var entry = DualLimitTwinWatchEntry(twin)
        #expect(!entry.retired(after: nil, now: now, chainTime: nil) && !entry.retired(after: twin, now: now, chainTime: now))
        // Pentest final de 07/12/2026: o relogio do aparelho adiantado nao aposenta a copia no prazo, com ou sem leitura. So a
        // hora da rede (com a leitura do registro), ou o teto largo de 30 dias depois do prazo.
        let late = Date(timeIntervalSince1970: TimeInterval(twin.validTo) + 3_601)
        #expect(!entry.retired(after: nil, now: late, chainTime: nil))
        #expect(!entry.retired(after: twin, now: late, chainTime: nil))
        #expect(!entry.retired(after: twin, now: late, chainTime: now))
        #expect(entry.retired(after: twin, now: now, chainTime: late))
        let ceiling = Date(timeIntervalSince1970: TimeInterval(twin.validTo) + DualLimitTwinWatchEntry.clockCeiling + 1)
        #expect(entry.retired(after: nil, now: ceiling, chainTime: nil))
        var closed = twin
        closed.oneInchClosed = true
        #expect(entry.retired(after: closed, now: now, chainTime: nil))
        // A da 1inch encerrada so com o bit 0, sem prova de execucao: ainda ha o aviso a dar, e a copia fica ate ele sair.
        var ended = closed
        ended.oneInchEndedUnknown = true
        #expect(!entry.retired(after: ended, now: now, chainTime: nil))
        var cancelled = twin
        cancelled.cowCancelledOnChain = true
        #expect(entry.retired(after: cancelled, now: now, chainTime: nil))
        // A CoW executou e a 1inch segue aberta: fica, para o aviso de executada dizer que a 1inch ainda vale.
        var cowFilled = twin
        cowFilled.cowFilledAmount = 50
        #expect(!entry.retired(after: cowFilled, now: now, chainTime: nil))
        entry.fillNotified = true
        #expect(entry.retired(after: twin, now: now, chainTime: nil))
    }

    @Test("Pentest final (f): a palavra 1 sem OrderFilled nao marca a da 1inch como executada; com ele, marca")
    func wordOneIsNotProofOfFill() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let twin = Self.twin()
        // O `cancelOrder(makerTraits, hash)` avulso (o site da 1inch) liga so o bit 0, sem `OrderFilled`: a palavra 1.
        let ended = DualLimitTwinWatch.apply(.init(cowFilledAmount: 0, oneInchSlotWord: 1), to: twin, now: now)
        #expect(!ended.oneInchFilled && ended.oneInchClosed && ended.oneInchEndedUnknown == true)
        // Sem prova, o par segue ligado e a da CoW nao vira ordem simples: nada de "executou" nem de "vendeu o dobro".
        #expect(ended.mark == .oneInchClosedUnproven)
        var cowToo = ended
        cowToo.cowFilledAmount = 10
        #expect(DualLimitTwinWatch.apply(.init(cowFilledAmount: 10, oneInchSlotWord: 1), to: cowToo, now: now).mark != .bothFilled)
        // Com o `OrderFilled` achado nas duas fontes, executou; e a prova que chega depois vale por cima do "encerrada".
        let filled = DualLimitTwinWatch.apply(.init(cowFilledAmount: 0, oneInchSlotWord: 1, oneInchFillProved: true), to: twin, now: now)
        #expect(filled.oneInchFilled && filled.mark == .oneInchFilledCowOpen)
        let later = DualLimitTwinWatch.apply(.init(cowFilledAmount: 0, oneInchSlotWord: 1, oneInchFillProved: true), to: ended, now: now)
        #expect(later.oneInchFilled && later.mark == .oneInchFilledCowOpen)
        // O que executou fica executado: a leitura seguinte sem a prova nao desfaz.
        #expect(DualLimitTwinWatch.apply(.init(cowFilledAmount: 0, oneInchSlotWord: 1), to: filled, now: now).oneInchFilled)
        // A copia do segundo plano de uma gemea que ja chegou encerrada nao vira aviso.
        #expect(DualLimitTwinWatchEntry(ended).fillNotified == true)
    }

    @Test("Pentest final, item 1: o filledAmount no maximo e 'cancelada na rede', sem afirmar que nao executou; so a prova separa")
    func cowMaxIsNotProofOfNoFill() async {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let twin = Self.twin()
        let cancelled = DualLimitTwinWatch.apply(.init(cowFilledAmount: BigUInt.uint256Max, oneInchSlotWord: 0), to: twin, now: now)
        #expect(cancelled.cowCancelledOnChain && cancelled.mark == .cowCancelledUnproven)
        var proved = cancelled
        proved.cowCancelProved = true
        #expect(proved.mark == .onlyOneInchOpen)
        // Com o cancelamento do dono e a base guardados, o vigia le a prova: um Trade antes do cancelamento conta como
        // executada (a da 1inch ainda vale); nenhum, cancelada sem executar; sem resposta, segue sem prova.
        var mine = twin
        mine.cowCancelTx = "0x" + String(repeating: "ee", count: 32)
        mine.cowCancelBase = CoWCancelBase(number: 10, hash: "0x" + String(repeating: "ab", count: 32), filled: 0)
        let filledFirst = await DualLimitTwinWatch.report([mine], now: now, chainTime: nil, filled: { _, _ in BigUInt.uint256Max },
                                                          slotWord: { _, _, _ in 0 }, cowCancelOutcome: { _, _, _ in .filledFirst })
        #expect(filledFirst.twins[0].cowFilledBeforeCancel == true && filledFirst.twins[0].cowFilled && filledFirst.twins[0].mark == .stillValidOnOneInch)
        let clean = await DualLimitTwinWatch.report([mine], now: now, chainTime: nil, filled: { _, _ in BigUInt.uint256Max },
                                                    slotWord: { _, _, _ in 0 }, cowCancelOutcome: { _, _, _ in .cancelledFirst })
        #expect(clean.twins[0].cowCancelProved == true && clean.twins[0].mark == .onlyOneInchOpen)
        let silent = await DualLimitTwinWatch.report([mine], now: now, chainTime: nil, filled: { _, _ in BigUInt.uint256Max },
                                                     slotWord: { _, _, _ in 0 })
        #expect(silent.twins[0].mark == .cowCancelledUnproven)
        // Sem o cancelamento guardado, a prova nem e pedida.
        let asked = Counter()
        _ = await DualLimitTwinWatch.report([twin], now: now, chainTime: nil, filled: { _, _ in BigUInt.uint256Max }, slotWord: { _, _, _ in 0 },
                                            cowCancelOutcome: { _, _, _ in asked.add(); return .cancelledFirst })
        #expect(asked.value == 0)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    @Test("O arquivo de antes: as gemeas inteiras e as copias com o cancelamento da CoW assinado sao reconhecidas e gravadas de novo sem ele")
    func legacyFileCleaned() throws {
        let old = """
        {"cowUID":"0x\(String(repeating: "11", count: 56))","chainID":"base","oneInchSlot":5,"validTo":2000000000,"sellAmount":"100",\
        "cowCancellation":{"chainID":"base","raw":[1,2],"encoded":"0x0102","id":"0xab"},"cancellationSentAt":1000,"fillNotified":true}
        """
        let data = Data(old.utf8)
        #expect(DualLimitTwinWatchEntry.hasLegacyFields(data))
        let entry = try JSONDecoder().decode(DualLimitTwinWatchEntry.self, from: data)
        #expect(entry.fillNotified == true && entry.oneInchSlot == 5)
        let clean = try JSONEncoder().encode(entry)
        #expect(!DualLimitTwinWatchEntry.hasLegacyFields(clean))
        #expect(!String(decoding: clean, as: UTF8.self).contains("cowCancellation"))
        // As gemeas inteiras de antes passam a copias minimas; a execucao que ja estava nelas nao vira aviso.
        var filled = Self.twin(1)
        filled.oneInchFilled = true
        let entries = DualLimitTwinWatchEntry.migrating([filled, Self.twin(2)])
        #expect(entries.map(\.id) == [filled.id, Self.twin(2).id])
        #expect(entries[0].fillNotified == true && entries[1].fillNotified == nil)
        #expect(DualLimitTwinWatchEntry.migrating(nil).isEmpty)
    }
}
