import Foundation
import Testing
@testable import EscaliburEngines
import EscaliburNetwork

/// A poda da fila de nonces (terceira e quarta passadas da auditoria de 03/11/2026): o app nunca pula um
/// nonce nem reusa o de uma transacao viva.
@Suite("Poda da fila de nonces")
struct NonceQueuePruningTests {
    typealias E = NonceQueuePruning.Entry
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func entry(_ nonce: UInt64, ago: TimeInterval, privateRoute: Bool = false) -> E {
        E(nonce: nonce, hash: "0x\(nonce)", sentAt: now.addingTimeInterval(-ago), privateRoute: privateRoute)
    }

    /// true: dois operadores devolvem a transacao; false: dois sem ela; nil: sem resposta.
    static func prune(_ entries: [E], minedNonce: UInt64? = nil, settled: @escaping @Sendable (E) -> Bool = { _ in false },
                      known: @escaping @Sendable (E) -> Bool?) async -> NonceQueuePruning.Result {
        await NonceQueuePruning.pruned(entries, now: now, minedNonce: minedNonce, settled: { settled($0) }, known: { entry in
            known(entry).map { $0 ? EVMReader.Sighting.seen : .unknown }
        })
    }

    @Test("Recusada ou descartada: sai depois do prazo, com tudo acima; abaixo dela fica e conta como vista")
    func lostTakesEverythingAbove() async {
        let result = await Self.prune([Self.entry(5, ago: 120), Self.entry(6, ago: 60), Self.entry(7, ago: 40)]) { $0.nonce != 6 }
        #expect(result.gone == ["0x6", "0x7"] && result.seen == ["0x5"])
    }

    @Test("Dentro do prazo ou sem resposta: fica, e nao conta como vista (o plano seguinte e recusado, nao pula)")
    func unseenStays() async {
        let young = await Self.prune([Self.entry(5, ago: 10)]) { _ in false }
        #expect(young.gone.isEmpty && young.seen.isEmpty)
        let silent = await Self.prune([Self.entry(5, ago: 120)]) { _ in nil }
        #expect(silent.gone.isEmpty && silent.seen.isEmpty)
    }

    @Test("Publica empilhada sobre uma privada ainda nao minerada: nada sai, porque a de cima nem e perguntada")
    func stackedOnPrivateIsNotLost() async {
        let asked = Asked()
        let result = await NonceQueuePruning.pruned([Self.entry(5, ago: 60, privateRoute: true), Self.entry(6, ago: 40)], now: Self.now,
                                                    settled: { _ in false }, known: { entry in await asked.add(entry.nonce); return .unknown })
        #expect(result.gone.isEmpty && result.seen.isEmpty)
        #expect(await asked.nonces == [5])
    }

    @Test("Rota privada: o prazo e de 10 minutos")
    func privateRouteHasLongerGrace() async {
        let fresh = await Self.prune([Self.entry(5, ago: 300, privateRoute: true)]) { _ in false }
        #expect(fresh.gone.isEmpty)
        let old = await Self.prune([Self.entry(5, ago: 700, privateRoute: true)]) { _ in false }
        #expect(old.gone == ["0x5"])
    }

    @Test("Mais de 30 minutos: a conhecida fica ate sair num bloco; a desconhecida sai com tudo acima")
    func staleOnlyWhenUnknown() async {
        let known = await Self.prune([Self.entry(5, ago: 40 * 60), Self.entry(6, ago: 60)]) { _ in true }
        #expect(known.gone.isEmpty && known.seen == ["0x5", "0x6"])
        let silent = await Self.prune([Self.entry(5, ago: 40 * 60), Self.entry(6, ago: 60)]) { _ in nil }
        #expect(silent.gone == ["0x5", "0x6"])
    }

    @Test("So um operador conhece: nao conta como vista (a conta fica travada) e, depois de 30 minutos, sai como a desconhecida (quinta passada de 03/11/2026)")
    func oneOperatorIsNotEnough() async {
        let young = await NonceQueuePruning.pruned([Self.entry(5, ago: 120)], now: Self.now, settled: { _ in false }, known: { _ in .partial })
        #expect(young.gone.isEmpty && young.seen.isEmpty)
        let old = await NonceQueuePruning.pruned([Self.entry(5, ago: 40 * 60), Self.entry(6, ago: 60)], now: Self.now,
                                                 settled: { _ in false }, known: { _ in .partial })
        #expect(old.gone == ["0x5", "0x6"])
    }

    @Test("Ja vista por dois operadores e agora so por um: fica ate 3 horas; dois sem ela a tiram com as de cima (sexta passada de 03/11/2026)")
    func seenBeforeStays() async {
        let seen = E(nonce: 5, hash: "0x5", sentAt: Self.now.addingTimeInterval(-40 * 60), privateRoute: false, wasSeen: true)
        let partial = await NonceQueuePruning.pruned([seen, Self.entry(6, ago: 60)], now: Self.now, settled: { _ in false }, known: { _ in .partial })
        #expect(partial.gone.isEmpty && partial.seen.isEmpty)
        let unknown = await NonceQueuePruning.pruned([seen, Self.entry(6, ago: 60)], now: Self.now, settled: { _ in false }, known: { _ in .unknown })
        #expect(unknown.gone == ["0x5", "0x6"])
        let old = E(nonce: 5, hash: "0x5", sentAt: Self.now.addingTimeInterval(-4 * 60 * 60), privateRoute: false, wasSeen: true)
        let stale = await NonceQueuePruning.pruned([old], now: Self.now, settled: { _ in false }, known: { _ in .partial })
        #expect(stale.gone == ["0x5"])
    }

    @Test("A de cima nao sai por tempo antes da de baixo ja vista, que fica ate 3 horas (oitava passada de 03/11/2026)")
    func upperWaitsForLower() async {
        let lower = E(nonce: 5, hash: "0x5", sentAt: Self.now.addingTimeInterval(-50 * 60), privateRoute: false, wasSeen: true)
        let result = await NonceQueuePruning.pruned([lower, Self.entry(6, ago: 40 * 60)], now: Self.now, settled: { _ in false },
                                                    known: { _ in .partial })
        #expect(result.gone.isEmpty && result.seen.isEmpty)
    }

    @Test("A de baixo reenviada depois da de cima: a de cima espera o prazo dela pela hora, e nao pela duracao (nona passada)")
    func upperWaitsForResentLower() async {
        let lower = E(nonce: 5, hash: "0x5", sentAt: Self.now.addingTimeInterval(-160 * 60), privateRoute: false, wasSeen: true)
        let upper = E(nonce: 6, hash: "0x6", sentAt: Self.now.addingTimeInterval(-185 * 60), privateRoute: false)
        let result = await NonceQueuePruning.pruned([lower, upper], now: Self.now, settled: { _ in false }, known: { _ in .partial })
        #expect(result.gone.isEmpty)
    }

    @Test("A de baixo vista agora: a de cima, so de um operador, nao sai por tempo (nona passada)")
    func upperWaitsForSeenLower() async {
        let result = await NonceQueuePruning.pruned([Self.entry(5, ago: 50 * 60), Self.entry(6, ago: 40 * 60)], now: Self.now,
                                                    settled: { _ in false }, known: { $0.nonce == 5 ? .seen : .partial })
        #expect(result.gone.isEmpty && result.seen == ["0x5"])
        let unknown = await NonceQueuePruning.pruned([Self.entry(5, ago: 50 * 60), Self.entry(6, ago: 40 * 60)], now: Self.now,
                                                     settled: { _ in false }, known: { $0.nonce == 5 ? .seen : .unknown })
        #expect(unknown.gone == ["0x6"])
    }

    @Test("Segurada pela de baixo vista: fica marcada, e o prazo conta dali quando a de baixo confirma (decima passada)")
    func heldRestartsTheClock() async {
        let held = await NonceQueuePruning.pruned([Self.entry(5, ago: 50 * 60), Self.entry(6, ago: 40 * 60)], now: Self.now,
                                                  settled: { _ in false }, known: { $0.nonce == 5 ? .seen : .partial })
        #expect(held.held == ["0x6"])
        let upper = E(nonce: 6, hash: "0x6", sentAt: Self.now.addingTimeInterval(-40 * 60), privateRoute: false, heldAt: Self.now.addingTimeInterval(-60))
        let after = await NonceQueuePruning.pruned([Self.entry(5, ago: 50 * 60), upper], now: Self.now,
                                                   settled: { $0.nonce == 5 }, known: { _ in .partial })
        #expect(after.gone == ["0x5"])
    }

    @Test("Solta horas depois, com o app fechado: o prazo recomeca na poda que a solta, e nao da ultima vez segurada")
    func releasedRestartsTheClock() async {
        // Segurada ha 5 horas; a de baixo confirmou enquanto o app estava fechado, e a de cima so um operador conhece.
        let upper = E(nonce: 6, hash: "0x6", sentAt: Self.now.addingTimeInterval(-6 * 60 * 60), privateRoute: false,
                      heldAt: Self.now.addingTimeInterval(-5 * 60 * 60))
        let first = await NonceQueuePruning.pruned([Self.entry(5, ago: 7 * 60 * 60), upper], now: Self.now,
                                                   settled: { $0.nonce == 5 }, known: { _ in .partial })
        #expect(first.gone == ["0x5"] && first.released == ["0x6"])
        // Na proxima poda, o prazo conta da soltura: 20 minutos depois fica, 40 minutos depois sai.
        let released = E(nonce: 6, hash: "0x6", sentAt: upper.sentAt, privateRoute: false, heldAt: upper.heldAt, releasedAt: Self.now)
        let soon = await NonceQueuePruning.pruned([released], now: Self.now.addingTimeInterval(20 * 60),
                                                  settled: { _ in false }, known: { _ in .partial })
        #expect(soon.gone.isEmpty && soon.released.isEmpty)
        let late = await NonceQueuePruning.pruned([released], now: Self.now.addingTimeInterval(40 * 60),
                                                  settled: { _ in false }, known: { _ in .partial })
        #expect(late.gone == ["0x6"])
        // Desconhecida de todos os operadores, sai na hora, solta ou nao.
        let gone = await NonceQueuePruning.pruned([Self.entry(5, ago: 7 * 60 * 60), upper], now: Self.now,
                                                  settled: { $0.nonce == 5 }, known: { _ in .unknown })
        #expect(gone.gone == ["0x5", "0x6"])
    }

    @Test("Nao perguntada por causa de uma de baixo que ficou: fica segurada, e o prazo recomeca quando a de baixo confirma")
    func unaskedUpperIsHeld() async {
        // A de baixo ja foi vista e agora so um operador a conhece; a de cima, publica, esta ha 2h50 sem ser perguntada.
        let lower = E(nonce: 5, hash: "0x5", sentAt: Self.now.addingTimeInterval(-175 * 60), privateRoute: false, wasSeen: true)
        let upper = Self.entry(6, ago: 170 * 60)
        let first = await NonceQueuePruning.pruned([lower, upper], now: Self.now, settled: { _ in false }, known: { _ in .partial })
        #expect(first.gone.isEmpty && first.held == ["0x6"])
        // A de baixo confirma um minuto depois, e a de cima, perguntada pela primeira vez, ainda propaga: fica.
        let held = E(nonce: 6, hash: "0x6", sentAt: upper.sentAt, privateRoute: false, heldAt: Self.now)
        let later = Self.now.addingTimeInterval(60)
        let second = await NonceQueuePruning.pruned([lower, held], now: later, settled: { $0.nonce == 5 }, known: { _ in .partial })
        #expect(second.gone == ["0x5"] && second.released == ["0x6"])
    }

    @Test("Confirmada ou falha num bloco: sai sozinha, sem levar as de cima")
    func settledLeavesAlone() async {
        let result = await Self.prune([Self.entry(5, ago: 60), Self.entry(6, ago: 50)], settled: { $0.nonce == 5 }) { _ in true }
        #expect(result.gone == ["0x5"] && result.seen == ["0x6"])
    }

    @Test("Abaixo do nonce minerado: sai mesmo vista e sem recibo (o indice antigo podado, bug de 14/11/2026); no nonce, fica")
    func belowMinedNonceLeaves() async {
        // Dias depois: a 5 entrou num bloco, mas o recibo sumiu dos provedores e ela segue vista por dois.
        let days = 6 * 24 * 60 * 60.0
        let mined = await Self.prune([Self.entry(5, ago: days), Self.entry(6, ago: 30)], minedNonce: 6) { _ in true }
        #expect(mined.gone == ["0x5"] && mined.seen == ["0x6"])
        let notYet = await Self.prune([Self.entry(5, ago: days)], minedNonce: 5) { _ in true }
        #expect(notYet.gone.isEmpty && notYet.seen == ["0x5"])
        let unread = await Self.prune([Self.entry(5, ago: days)]) { _ in true }
        #expect(unread.gone.isEmpty && unread.seen == ["0x5"])
        // Antes de 30 minutos o nonce minerado nao tira da fila (cobre a reorganizacao e o par que infla o nonce contra um
        // honesto), mas a entrada deixa de segurar a conta e o ativo: prova de inclusao (08/12/2026).
        let young = await Self.prune([Self.entry(5, ago: 60, privateRoute: true)], minedNonce: 6) { _ in true }
        #expect(young.gone.isEmpty && young.included == ["0x5"] && young.minedRead)
        // Nonce gasto por outra transacao (a mesma frase em outro aparelho) e a nossa sumiu da rede: sai so ela, antes dos
        // 30 minutos, e a de cima (privada, ainda viva) fica.
        let spent = await Self.prune([Self.entry(5, ago: 60), Self.entry(6, ago: 30, privateRoute: true)], minedNonce: 6) {
            $0.nonce == 5 ? false : nil
        }
        #expect(spent.gone == ["0x5"])
        // A de baixo sai pelo nonce: a de cima segue a regra de sempre, sem cascata.
        let alone = await Self.prune([Self.entry(5, ago: days), Self.entry(6, ago: 20)], minedNonce: 6) { $0.nonce == 5 ? true : nil }
        #expect(alone.gone == ["0x5"])
    }

    @Test("Prova de inclusao: nonce minerado acima do da entrada solta a conta na hora, sem recibo e sem os 30 minutos (08/12/2026)")
    func includedStopsHolding() async {
        // A troca confirmou ha 3 minutos; o recibo nao fecha (um operador em 429) e so um operador devolve a transacao.
        let swap = await Self.prune([Self.entry(5, ago: 180, privateRoute: true)], minedNonce: 6) { _ in nil }
        #expect(swap.gone.isEmpty && swap.included == ["0x5"] && swap.seen.isEmpty)
        #expect(!NonceQueuePruning.holds(included: true) && NonceQueuePruning.holds(included: nil) && NonceQueuePruning.holds(included: false))
        // Aprovar e trocar (duas transacoes): as duas abaixo do nonce minerado, as duas soltas.
        let pair = await Self.prune([Self.entry(5, ago: 200), Self.entry(6, ago: 180, privateRoute: true)], minedNonce: 7) { _ in nil }
        #expect(pair.included == ["0x5", "0x6"] && pair.gone.isEmpty)
        // Com o recibo, sai na hora.
        let settled = await Self.prune([Self.entry(5, ago: 180)], minedNonce: 6, settled: { _ in true }) { _ in true }
        #expect(settled.gone == ["0x5"] && settled.included.isEmpty)
    }

    @Test("Sem a prova, segura: nonce minerado no da entrada (ainda no ar, ou dois operadores que nao fecham) ou leitura que falhou")
    func withoutProofStillHolds() async {
        // Rota privada ainda nao incluida: o nonce minerado e o dela.
        let flying = await Self.prune([Self.entry(5, ago: 60, privateRoute: true)], minedNonce: 5) { _ in nil }
        #expect(flying.included.isEmpty && flying.gone.isEmpty && flying.minedRead)
        // Um operador diz 6 e outro 5: o leitor nao fecha e nao ha nonce minerado (nil).
        let unread = await Self.prune([Self.entry(5, ago: 60)]) { _ in true }
        #expect(unread.included.isEmpty && !unread.minedRead && unread.seen == ["0x5"])
        // A de cima de uma incluida segue a regra dela: ainda no ar e vista, fica e segura.
        let upper = await Self.prune([Self.entry(5, ago: 90), Self.entry(6, ago: 30)], minedNonce: 6) { $0.nonce == 6 ? true : nil }
        #expect(upper.included == ["0x5"] && upper.seen == ["0x6"] && upper.gone.isEmpty)
        // A de cima de uma incluida e perguntada (a de baixo nao conta como "esperando"): desconhecida depois do prazo, sai.
        let lost = await Self.prune([Self.entry(5, ago: 90), Self.entry(6, ago: 60)], minedNonce: 6) { $0.nonce == 6 ? false : nil }
        #expect(lost.included == ["0x5"] && lost.gone == ["0x6"])
    }

    /// Como `prune`, com a resposta inteira do leitor (`partial`: um so a conhece, ou faltou a resposta de algum operador).
    static func pruneSighted(_ entries: [E], minedNonce: UInt64?, settled: @escaping @Sendable (E) -> Bool = { _ in false },
                             known: @escaping @Sendable (E) -> EVMReader.Sighting?) async -> NonceQueuePruning.Result {
        await NonceQueuePruning.pruned(entries, now: now, minedNonce: minedNonce, settled: { settled($0) }, known: { known($0) })
    }

    @Test("B1: substituida so com o nonce minerado acima, sem recibo e TODOS os operadores sem o hash; resposta parcial nunca")
    func replacedNeedsEveryone() async {
        // Outra carteira com a mesma frase cancelou: o nonce 5 foi gasto por outra, e ninguem conhece o nosso hash.
        let replaced = await Self.pruneSighted([Self.entry(5, ago: 60)], minedNonce: 6) { _ in .unknown }
        #expect(replaced.gone == ["0x5"] && replaced.replaced == ["0x5"])
        // Faltou a resposta de um operador (429, banco), ou so um a conhece: nada de veredito, a linha segue como estava.
        let partial = await Self.pruneSighted([Self.entry(5, ago: 60)], minedNonce: 6) { _ in .partial }
        #expect(partial.replaced.isEmpty && partial.gone.isEmpty && partial.included == ["0x5"])
        let silent = await Self.pruneSighted([Self.entry(5, ago: 60)], minedNonce: 6) { _ in nil }
        #expect(silent.replaced.isEmpty && silent.gone.isEmpty)
        let seen = await Self.pruneSighted([Self.entry(5, ago: 60)], minedNonce: 6) { _ in .seen }
        #expect(seen.replaced.isEmpty && seen.gone.isEmpty)
        // Com recibo (confirmou ou falhou num bloco), sai sem "substituida": o rotulo e o do recibo.
        let settled = await Self.pruneSighted([Self.entry(5, ago: 60)], minedNonce: 6, settled: { _ in true }) { _ in .unknown }
        #expect(settled.gone == ["0x5"] && settled.replaced.isEmpty)
        // Sem o nonce minerado lido, ou com ele ainda no nonce dela: a desconhecida sai pela regra de sempre, sem o veredito
        // (o numero nao foi gasto: ela foi descartada, e nao substituida).
        let unread = await Self.pruneSighted([Self.entry(5, ago: 60)], minedNonce: nil) { _ in .unknown }
        #expect(unread.gone == ["0x5"] && unread.replaced.isEmpty)
        let notSpent = await Self.pruneSighted([Self.entry(5, ago: 60)], minedNonce: 5) { _ in .unknown }
        #expect(notSpent.gone == ["0x5"] && notSpent.replaced.isEmpty)
        // So a de baixo foi substituida: a de cima, levada junto pela cascata de outra regra, nao ganha o veredito.
        let upper = await Self.pruneSighted([Self.entry(5, ago: 60), Self.entry(6, ago: 50)], minedNonce: 6) { _ in .unknown }
        #expect(upper.replaced == ["0x5"] && upper.gone == ["0x5", "0x6"])
    }

    @Test("B1: na rota privada, nunca antes dos 10 minutos; depois de 30 minutos, so com a prova e com menos de um dia")
    func replacedDeadlines() async {
        // Rota privada com 5 minutos: os relays ainda podem estar com ela. Nem pergunta.
        let asked = Asked()
        let early = await NonceQueuePruning.pruned([Self.entry(5, ago: 300, privateRoute: true)], now: Self.now, minedNonce: 6, settled: { _ in false }) { entry in
            await asked.add(entry.nonce)
            return .unknown
        }
        #expect(early.replaced.isEmpty && early.gone.isEmpty && early.included == ["0x5"])
        #expect(await asked.nonces.isEmpty)
        let late = await Self.pruneSighted([Self.entry(5, ago: 660, privateRoute: true)], minedNonce: 6) { _ in .unknown }
        #expect(late.replaced == ["0x5"] && late.gone == ["0x5"])
        // Depois dos 30 minutos ela sai da fila de qualquer jeito; a linha so vira "substituida" com a prova inteira.
        let hours = await Self.pruneSighted([Self.entry(5, ago: 3 * 3600)], minedNonce: 6) { _ in .unknown }
        #expect(hours.gone == ["0x5"] && hours.replaced == ["0x5"])
        let hoursPartial = await Self.pruneSighted([Self.entry(5, ago: 3 * 3600)], minedNonce: 6) { _ in .partial }
        #expect(hoursPartial.gone == ["0x5"] && hoursPartial.replaced.isEmpty)
        let hoursSettled = await Self.pruneSighted([Self.entry(5, ago: 3 * 3600)], minedNonce: 6, settled: { _ in true }) { _ in .unknown }
        #expect(hoursSettled.gone == ["0x5"] && hoursSettled.replaced.isEmpty)
        // De dias atras: os nos podem ter podado o indice dela. Sai calada, como antes.
        let days = await Self.pruneSighted([Self.entry(5, ago: 6 * 24 * 3600)], minedNonce: 6) { _ in .unknown }
        #expect(days.gone == ["0x5"] && days.replaced.isEmpty)
        #expect(!NonceQueuePruning.replacedText.contains("—"))
    }

    @Test("B2: sem o nonce minerado lido, a marca gravada so segue com a prova viva em memoria; B3: o menor nonce da fila")
    func includedMarkNeedsLiveProof() {
        var read = NonceQueuePruning.Result(gone: [], seen: [])
        read.minedRead = true
        read.included = ["0x5"]
        // Lido agora: vale o de agora, com ou sem marca antes.
        #expect(NonceQueuePruning.includedMark(before: nil, hash: "0x5", result: read, proven: true) == true)
        #expect(NonceQueuePruning.includedMark(before: true, hash: "0x6", result: read, proven: true) == nil)
        // Nao lido (dois operadores que nao fecham, sem rede): a marca de antes fica so enquanto o piso existe.
        let unread = NonceQueuePruning.Result(gone: [], seen: [])
        #expect(NonceQueuePruning.includedMark(before: true, hash: "0x5", result: unread, proven: true) == true)
        #expect(NonceQueuePruning.includedMark(before: true, hash: "0x5", result: unread, proven: false) == nil)
        #expect(NonceQueuePruning.includedMark(before: nil, hash: "0x5", result: unread, proven: true) == nil)
        #expect(NonceQueuePruning.lowestNonce([7, 5, 6]) == 5 && NonceQueuePruning.lowestNonce([]) == nil)
    }

    @Test("B9 e B12: o ritmo da conferencia da fila e o pedido guardado antes da espera")
    func queueWatchAndRequest() {
        #expect(QueueWatchPace.seconds(elapsed: 0) == 10 && QueueWatchPace.seconds(elapsed: 119) == 10)
        #expect(QueueWatchPace.seconds(elapsed: 120) == 30 && QueueWatchPace.seconds(elapsed: 3_600) == 30)
        let asked = SendReviewRequest(destination: "0xabc", assetID: "eth", chainID: "ethereum", amountText: "1,5", sendAll: false)
        #expect(asked == SendReviewRequest(destination: "0xabc", assetID: "eth", chainID: "ethereum", amountText: "1,5", sendAll: false))
        // Qualquer um dos cinco mudando durante a espera, a revisao para.
        #expect(asked != SendReviewRequest(destination: "0xabd", assetID: "eth", chainID: "ethereum", amountText: "1,5", sendAll: false))
        #expect(asked != SendReviewRequest(destination: "0xabc", assetID: "usdt", chainID: "ethereum", amountText: "1,5", sendAll: false))
        #expect(asked != SendReviewRequest(destination: "0xabc", assetID: "eth", chainID: "base", amountText: "1,5", sendAll: false))
        #expect(asked != SendReviewRequest(destination: "0xabc", assetID: "eth", chainID: "ethereum", amountText: "15", sendAll: false))
        #expect(asked != SendReviewRequest(destination: "0xabc", assetID: "eth", chainID: "ethereum", amountText: "1,5", sendAll: true))
    }

    actor Asked {
        private(set) var nonces: [UInt64] = []
        func add(_ nonce: UInt64) { nonces.append(nonce) }
    }
}

/// O resultado de uma troca enviada com varias transacoes (quarta passada de 03/11/2026).
@Suite("Resultado da troca enviada")
struct TradeOutcomeTests {
    @Test("Concluida so com todas confirmadas; uma falha aparece mesmo com a ultima confirmada")
    func allTransactionsCount() {
        let ids = ["0xa", "0xb"]
        #expect(TradeOutcome.of(nil, ids: ids, statuses: ["0xa": .pending, "0xb": .confirmed(detail: "ok")]) == .pending)
        #expect(TradeOutcome.of(nil, ids: ids, statuses: ["0xa": .confirmed(detail: nil), "0xb": .confirmed(detail: "ok")]) == .done(detail: "ok"))
        #expect(TradeOutcome.of(nil, ids: ids, statuses: ["0xa": .failed(reason: "r"), "0xb": .confirmed(detail: nil)])
                == .failed(reason: "r", partial: true))
        #expect(TradeOutcome.of(nil, ids: ids, statuses: ["0xa": .failed(reason: "r"), "0xb": .failed(reason: "s")])
                == .failed(reason: "r", partial: false))
        #expect(TradeOutcome.of(nil, ids: [], statuses: [:]) == .pending)
        // Uma perna falhou e a outra ainda nao respondeu: espera, porque ela ainda pode sair.
        #expect(TradeOutcome.of(nil, ids: ids, statuses: ["0xa": .failed(reason: "r")]) == .pending)
    }
}
