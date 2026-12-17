@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// M1 das ordens (revisao final de 08/12/2026): editar ou renovar criava a ordem nova em dobro quando o app fechava (ou a
/// resposta ficava incerta) entre o envio e a anotacao do id. Os ids da nova saem do plano assinado e vao para o registro
/// ANTES do envio; a retomada pergunta a rede por eles, e a lista de ordens que prova "ja criada" e sempre uma leitura de agora.
@Suite("Ordem limite: a nova de uma troca nunca sai em dobro", .oneInchOn)
struct FinalBatchOrderTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests

    static let old = "0x" + String(repeating: "ab", count: 32) + String(repeating: "9d", count: 20) + "7fffffff"

    static func record(old: String = FinalBatchOrderTests.old, chain: Chain = .base, attempted: [String]? = nil, new: [String]? = nil,
                       savedAt: Date = Date().addingTimeInterval(-600)) -> LimitRenewal {
        var record = LimitRenewal(orderID: LimitRenewal.replacementPrefix + old, walletID: UUID(), chainID: chain.id,
                                  sellAssetID: "a", buyAssetID: "b", amountIn: 10, minimumOut: 9, validFor: 3_600,
                                  expiresAt: Date().addingTimeInterval(3_600), venue: .cow)
        record.replacement = LimitRenewal.Replacement(oldOrderID: old, oldVenue: .cow, shownSold: 0, savedAt: savedAt)
        record.replacement?.attemptedOrderIDs = attempted
        record.replacement?.newOrderIDs = new
        return record
    }

    static func equal(_ id: String, chain: Chain = .base) -> OpenOrder {
        OpenOrder(id: id, chain: chain, sellAssetID: "a", buyAssetID: "b", remainingSell: 10, minimumBuy: 9, expiresAt: nil,
                  sources: 2, cancellations: [.onchain], totalSell: 10, createdAt: Date())
    }

    /// As respostas da rede, uma por pergunta (a ultima repete), e quantas vezes foi perguntada.
    actor Answers {
        var presence: [OrderPresence]
        private(set) var asked = 0
        private(set) var listed = 0
        init(_ presence: [OrderPresence]) { self.presence = presence }
        func next() -> OrderPresence {
            asked += 1
            return presence.count > 1 ? presence.removeFirst() : presence[0]
        }
        func noteListed() { listed += 1 }
    }

    @Test("A1: a fila de nonces lida ANTES da espera fica velha quando a poda tira a transacao descartada; lida depois, o plano nao leva o buraco")
    func queueReadAfterTheWait() {
        // Antes da espera: a transacao de nonce 7 ainda na fila, e o planejador receberia o nonce 8.
        let before = PendingNonceQueue.trailingRun([(nonce: 7, hash: "0xdescartada")])
        #expect(before?.nextNonce == 8 && before?.pendingHashes == ["0xdescartada"])
        // Na espera, a poda tira a descartada: a fila de AGORA e vazia, e o plano usa o nonce da rede (7), sem buraco.
        #expect(PendingNonceQueue.trailingRun([]) == nil)
        // Com outra ainda viva abaixo, a fila de agora termina nela.
        #expect(PendingNonceQueue.trailingRun([(nonce: 6, hash: "0xviva")])?.nextNonce == 7)
    }

    @Test("Os ids saem do plano assinado, antes do envio: o UID da CoW e o hash da 1inch, os mesmos que o envio devolve")
    func plannedIDs() async throws {
        let engine = E.engine(state: FakeTradeChain(tokenBalance: F.amount), oneInch: FakeOneInch(),
                              oneInchChain: FakeOneInchChain(ceiling: F.amount), transport: try H.baseTransport())
        let solo = try await engine.planLimitOrder(try E.request(.oneInch))
        let soloEntry = try #require(await engine.services.pendingOneInch.entry(solo.id))
        #expect(LimitRenewal.plannedOrderIDs(solo) == [Hex.encode(soloEntry.oneInch.orderHash, prefix: true).lowercased()])

        let both = try await engine.planLimitOrder(try E.request(.both))
        let bothEntry = try #require(await engine.services.pendingOneInch.entry(both.id))
        let cow = try #require(bothEntry.cow)
        #expect(LimitRenewal.plannedOrderIDs(both) == [Hex.encode(cow.uid, prefix: true).lowercased(),
                                                       Hex.encode(bothEntry.oneInch.orderHash, prefix: true).lowercased()])

        let only = try await engine.planLimitOrder(try E.request(.cow))
        let onlyEntry = try #require(await engine.services.pendingOrders.entry(only.id))
        let ids = LimitRenewal.plannedOrderIDs(only)
        #expect(ids == [Hex.encode(onlyEntry.plan.uid, prefix: true).lowercased()])
        #expect(Hex.decode(ids[0])?.count == CoWProtocol.uidLength)
        // Auditoria de 17/12/2026, item 1: os tres planos EVM com ordem EIP-712 pedem os ids na etapa 2 da edicao.
        #expect([solo, both, only].allSatisfy(LimitRenewal.attemptIDsRequired))
    }

    @Test("O campo novo e opcional: o registro de antes nao o grava; anotado antes do envio, soma tentativas; a recusa firme tira")
    func attemptField() throws {
        let before = Self.record()
        let json = String(data: try JSONEncoder().encode(before), encoding: .utf8) ?? ""
        #expect(!json.contains("attemptedOrderIDs"))
        #expect(try JSONDecoder().decode(LimitRenewal.self, from: Data(json.utf8)) == before)
        let other = Self.record(old: "0xoutra")
        var list = LimitReplacements.notingAttempt(oldOrderID: Self.old, ids: ["0xAA"], in: [before, other])
        #expect(list[0].replacement?.attemptedOrderIDs == ["0xaa"] && list[1] == other)
        #expect(try JSONDecoder().decode([LimitRenewal].self, from: try JSONEncoder().encode(list)) == list)
        // A segunda tentativa (a retomada monta outra ordem) soma: qualquer uma existindo prova que a nova saiu.
        list = LimitReplacements.notingAttempt(oldOrderID: Self.old, ids: ["0xbb", "0xaa"], in: list)
        #expect(list[0].replacement?.attemptedOrderIDs == ["0xaa", "0xbb"])
        // Sem ids, nada muda.
        #expect(LimitReplacements.notingAttempt(oldOrderID: Self.old, ids: [], in: list) == list)
        // A recusa firme tira so os ids recusados; sem nenhum, o campo volta a nil.
        list = LimitReplacements.clearingAttempt(oldOrderID: Self.old, ids: ["0xBB"], in: list)
        #expect(list[0].replacement?.attemptedOrderIDs == ["0xaa"])
        list = LimitReplacements.clearingAttempt(oldOrderID: Self.old, ids: ["0xaa"], in: list)
        #expect(list[0].replacement?.attemptedOrderIDs == nil && list[1] == other)
    }

    /// A retomada com estas respostas da rede; devolve o resultado, quantas vezes a rede foi perguntada e a lista lida.
    /// `now`: the hour of the reading (the test's own, never the wall clock: a slow machine must not move it past a deadline).
    static func run(_ records: [LimitRenewal], _ presence: [OrderPresence], orders: [OpenOrder]? = [],
                    absentSince: [String: Date] = [:], now: Date = .now) async -> (settled: LimitReplacements.Settled, asked: Int, listed: Int) {
        let answers = Answers(presence)
        let settled = await LimitReplacements.settle(records, recheck: .zero, absentSince: absentSince, now: now, presence: { _ in await answers.next() },
                                                     openOrders: { _ in await answers.noteListed(); return orders })
        return (settled, await answers.asked, await answers.listed)
    }

    @Test("Retomada com id tentado: existe em qualquer estado, sai sem pergunta; ausente em duas leituras, pergunta; sem resposta, espera")
    func settleByNetwork() async {
        let record = Self.record(attempted: ["0xaa"])
        // Existe: criada, e a lista de ordens nem e lida.
        var result = await Self.run([record], [.exists])
        #expect(result.settled.created == [Self.old] && result.settled.waiting.isEmpty && result.asked == 1 && result.listed == 0)
        // H6 (17/12/2026): ausente na primeira leitura: em espera, sem parar ali (a ausencia anotada para a leitura seguinte).
        result = await Self.run([record], [.absent])
        #expect(result.settled.waiting == [Self.old] && result.settled.absent == [Self.old] && result.settled.created.isEmpty)
        #expect(result.asked == 1 && result.listed == 0)
        let before = [Self.old: Date().addingTimeInterval(-60)]
        // Ausente uma vez e presente na segunda (a API atrasada): criada.
        result = await Self.run([record], [.exists], absentSince: before)
        #expect(result.settled.created == [Self.old] && result.asked == 1)
        // Ausente nas duas: nem criada nem em espera (segue para a prova do cancelamento e a pergunta).
        result = await Self.run([record], [.absent], absentSince: before)
        #expect(result.settled.created.isEmpty && result.settled.waiting.isEmpty && result.settled.absent == [Self.old])
        #expect(result.asked == 1 && result.listed == 1)
        // Ja vista ausente numa leitura anterior, ha mais que a espera: a consulta desta leitura e a segunda (uma so).
        let answers = Answers([.absent])
        let later = await LimitReplacements.settle([record], recheck: .seconds(15), absentSince: [Self.old: Date().addingTimeInterval(-60)],
                                                   presence: { _ in await answers.next() }, openOrders: { _ in [] })
        #expect(later.absent == [Self.old] && later.created.isEmpty && later.waiting.isEmpty)
        #expect(await answers.asked == 1)
        // Ausente e depois sem resposta: espera.
        result = await Self.run([record], [.absent, .unknown])
        #expect(result.settled.waiting == [Self.old] && result.settled.created.isEmpty)
        // Sem resposta: espera, sem segunda pergunta.
        result = await Self.run([record], [.unknown])
        #expect(result.settled.waiting == [Self.old] && result.asked == 1)
        // O id anotado depois do envio continua valendo sem pergunta nenhuma.
        result = await Self.run([Self.record(new: ["0xnova"])], [.unknown], orders: nil)
        #expect(result.settled.created == [Self.old] && result.asked == 0)
    }

    @Test("Auditoria de 17/12/2026, M1: a ausencia da tentativa 1 nunca conta como segunda leitura da tentativa 2; nada antes do prazo")
    func absenceIsPerAttempt() async {
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        // Tentativa 1 em T1 = agora - 10 min; ausente vista em T1 + 2 min (passado o prazo de 60 s).
        var record = Self.record(attempted: ["0xaa"], savedAt: now.addingTimeInterval(-900))
        record.replacement?.attemptedAt = now.addingTimeInterval(-600)
        let firstKey = LimitReplacements.absenceKey(record.replacement!)
        var result = await Self.run([record], [.absent], now: now)
        #expect(result.settled.absentKeys[Self.old] == firstKey && result.settled.waiting == [Self.old])
        let seenT1 = now.addingTimeInterval(-480)
        // A segunda leitura da tentativa 1: conta (nem criada nem em espera).
        result = await Self.run([record], [.absent], absentSince: [firstKey: seenT1], now: now)
        #expect(result.settled.waiting.isEmpty && result.settled.created.isEmpty)
        // Tentativa 2 agora (outra ordem, a API atrasada): a anotacao da 1 nao conta, nem pela chave nova nem pelo id da antiga.
        let second = LimitReplacements.notingAttempt(oldOrderID: Self.old, ids: ["0xbb"], in: [record], at: now.addingTimeInterval(-5))[0]
        #expect(LimitReplacements.absenceKey(second.replacement!) != firstKey)
        for memory in [[firstKey: seenT1], [Self.old: seenT1]] {
            result = await Self.run([second], [.absent], absentSince: memory, now: now)
            // Antes de `attemptedAt + presenceAfterAttempt`: espera, fora de `absent` (nada anotado).
            #expect(result.settled.waiting == [Self.old] && result.settled.absent.isEmpty)
        }
        // Passado o prazo da tentativa 2, a anotacao velha (de antes do prazo) ainda nao conta: espera, fora de `absent`.
        var late = second
        late.replacement?.attemptedAt = now.addingTimeInterval(-120)
        result = await Self.run([late], [.absent], absentSince: [Self.old: seenT1], now: now)
        #expect(result.settled.waiting == [Self.old] && result.settled.absent.isEmpty)
        // Sem anotacao: a primeira ausencia da tentativa 2, com a chave dela; a seguinte (pela chave) e a segunda leitura.
        result = await Self.run([late], [.absent], now: now)
        let lateKey = LimitReplacements.absenceKey(late.replacement!)
        #expect(result.settled.absentKeys[Self.old] == lateKey && result.settled.waiting == [Self.old])
        result = await Self.run([late], [.absent], absentSince: [lateKey: now.addingTimeInterval(-30)], now: now)
        #expect(result.settled.waiting.isEmpty && result.settled.absent == [Self.old])
    }

    actor Peak {
        var running = 0, peak = 0, asked = 0
        func begin() { asked += 1; running += 1; peak = max(peak, running) }
        func end() { running -= 1 }
    }

    @Test("H6: as presencas de varias trocas tentadas lidas ate 4 ao mesmo tempo, sem espera dentro da leitura")
    func settleParallel() async {
        let records = (0..<8).map { Self.record(old: "0xvelha\($0)", attempted: ["0xa\($0)"]) }
        let peak = Peak()
        let settled = await LimitReplacements.settle(records, recheck: .seconds(15), presence: { _ in
            await peak.begin()
            try? await Task.sleep(for: .milliseconds(30))
            await peak.end()
            return .absent
        }, openOrders: { _ in [] })
        #expect(await peak.asked == 8)
        let most = await peak.peak
        #expect(most > 1 && most <= 4)
        // Ausentes pela primeira vez: em espera, anotadas, sem a segunda leitura (8 perguntas, nao 16) nem os 15 s.
        #expect(settled.waiting.count == 8 && settled.absent.count == 8 && settled.created.isEmpty)
    }

    @Test("Retomada sem id tentado: a ordem igual so prova contra uma leitura de agora; sem a leitura, espera (nunca a lista vazia)")
    func settleByFreshRead() async {
        let record = Self.record()
        // A rede nao respondeu a lista: espera.
        let unread = await Self.run([record], [.unknown], orders: nil)
        #expect(unread.settled.waiting == [Self.old] && unread.settled.created.isEmpty && unread.asked == 0)
        var settled = unread.settled
        // Lida e sem ordem igual: segue para a pergunta.
        settled = await LimitReplacements.settle([record], recheck: .zero, presence: { _ in .unknown }, openOrders: { _ in [] })
        #expect(settled == LimitReplacements.Settled())
        // Lida com a ordem igual criada depois do registro: criada.
        settled = await LimitReplacements.settle([record], recheck: .zero, presence: { _ in .unknown }, openOrders: { _ in [Self.equal("0xnova")] })
        #expect(settled.created == [Self.old])
        // Duas redes: a que respondeu decide a dela; a outra espera.
        let other = Self.record(old: "0xoutra", chain: .ethereum)
        settled = await LimitReplacements.settle([record, other], recheck: .zero, presence: { _ in .unknown },
                                                 openOrders: { $0 == Chain.base.id ? [Self.equal("0xnova")] : nil })
        #expect(settled.created == [Self.old] && settled.waiting == ["0xoutra"])
        // A ordem que OUTRA troca tentou enviar nunca e prova desta: a tentativa da outra existe, e a igual da lista e ela.
        let attempting = Self.record(old: "0xoutra", attempted: ["0xnova"])
        settled = await LimitReplacements.settle([record, attempting], recheck: .zero, presence: { _ in .exists },
                                                 openOrders: { _ in [Self.equal("0xnova")] })
        #expect(settled.created == ["0xoutra"] && settled.waiting.isEmpty)
    }

    @Test("O motor pergunta ao livro pelo id: a CoW pelo UID (404 e ausente, qualquer resposta com a ordem existe, sem resposta nao decide)")
    func cowPresence() async throws {
        let cow = FakeCoW()
        let engine = E.engine(cow: cow, oneInch: FakeOneInch(), transport: try H.baseTransport())
        let account = try EVMTestAccounts.testAccount(on: .base)
        let uid = Hex.encode(try LimitRenewalOneInchTests.cowUID(validTo: 2_000_000_000), prefix: true)
        #expect(await engine.orderPresence(ids: [uid], account: account, oneInchRecords: []) == .unknown)
        await cow.setAbsent([true])
        #expect(await engine.orderPresence(ids: [uid], account: account, oneInchRecords: []) == .absent)
        await cow.setAbsent([false])
        #expect(await engine.orderPresence(ids: [uid], account: account, oneInchRecords: []) == .exists)
        // O UID de outro dono, um id que nao e ordem, ou nenhum id: nunca "ausente".
        let foreign = "0x" + String(repeating: "ab", count: 32) + String(repeating: "11", count: 20) + "7fffffff"
        await cow.setAbsent([true])
        #expect(await engine.orderPresence(ids: [foreign], account: account, oneInchRecords: []) == .unknown)
        #expect(await engine.orderPresence(ids: ["0x1234"], account: account, oneInchRecords: []) == .unknown)
        #expect(await engine.orderPresence(ids: [], account: account, oneInchRecords: []) == .unknown)
    }

    @Test("A 1inch pelo hash: a faixa fechada na rede existe; a ordem na API existe; a lista respondida sem ela, ausente; sem resposta, nao decide")
    func oneInchPresence() async throws {
        let oneInch = FakeOneInch(), chain = FakeOneInchChain(ceiling: F.amount), cow = FakeCoW()
        let engine = E.engine(state: FakeTradeChain(tokenBalance: F.amount), cow: cow, oneInch: oneInch, oneInchChain: chain,
                              transport: try H.baseTransport())
        let account = try EVMTestAccounts.testAccount(on: .base)
        let request = try E.request(.both)
        let plan = try await engine.planLimitOrder(request)
        let entry = try #require(await engine.services.pendingOneInch.entry(plan.id))
        let ids = LimitRenewal.plannedOrderIDs(plan)
        let record = OneInchOrderRecord(order: entry.oneInch.order, orderHash: entry.oneInch.orderHash, cowUID: entry.cow?.uid, walletID: request.walletID)
        let listed = OneInchListedOrder(order: entry.oneInch.order, orderHash: entry.oneInch.orderHash, remainingMakerAmount: nil, createdAt: nil)
        // As duas ausentes: a CoW com 404 e a 1inch com a lista respondida sem a ordem.
        await cow.setAbsent([true])
        #expect(await engine.orderPresence(ids: ids, account: account, oneInchRecords: [record]) == .absent)
        // A CoW sem resposta e a 1inch ausente: nao decide.
        await cow.setAbsent([nil])
        #expect(await engine.orderPresence(ids: ids, account: account, oneInchRecords: [record]) == .unknown)
        // A CoW ausente e a lista da 1inch sem resposta: nao decide.
        await cow.setAbsent([true])
        await oneInch.failList(HTTPClient.Failure.timeout)
        #expect(await engine.orderPresence(ids: ids, account: account, oneInchRecords: [record]) == .unknown)
        // A 1inch lista a ordem (em qualquer estado): existe, mesmo com a CoW ausente.
        await oneInch.failList(nil)
        await oneInch.setListed([listed])
        #expect(await engine.orderPresence(ids: ids, account: account, oneInchRecords: [record]) == .exists)
        // A consulta pelo hash basta.
        await oneInch.setListed([])
        await oneInch.answerLookup(listed)
        #expect(await engine.orderPresence(ids: ids, account: account, oneInchRecords: [record]) == .exists)
        // A faixa da ordem fechada na rede (executada, ou cancelada pelo dono): existe, sem depender da API.
        await oneInch.answerLookup(nil)
        await oneInch.failList(HTTPClient.Failure.timeout)
        await chain.setWord(record.slot, 1)
        #expect(await engine.orderPresence(ids: [ids[1]], account: account, oneInchRecords: [record]) == .exists)
        // Sem o registro local nao ha faixa para ler, e a API sem resposta nao decide.
        #expect(await engine.orderPresence(ids: [ids[1]], account: account, oneInchRecords: []) == .unknown)
    }
}
