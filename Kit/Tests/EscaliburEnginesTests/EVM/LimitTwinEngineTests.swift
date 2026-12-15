@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// "Criar tambem na 1inch / na CoW" no motor EVM (pedido do dono, 14/12/2026): a ordem que ja esta aberta num livro so e lida
/// de novo (da CoW e da rede, ou do registro local e da faixa na rede) antes de a gemea ser montada no outro livro, com a mesma
/// venda, o mesmo minimo e o mesmo prazo; o envio devolve o registro das gemeas (`DualLimitTwin`) e a lista as junta numa
/// linha. Qualquer diferenca, ou a falta de resposta, e nada e montado. As ordens de sempre nao mudam.
@Suite("Gemea criada depois: motor EVM", .oneInchOn)
struct LimitTwinEngineTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests

    static let wallet = UUID()
    static let weth = try! EVMAddress("0x4200000000000000000000000000000000000006")

    struct Rig {
        let engine: EVMTradeEngine
        let cow: FakeCoW
        let oneInch: FakeOneInch
        let chain: FakeOneInchChain
        let state: FakeTradeChain
        /// A hora do plano (`limitClock`), um segundo inteiro perto do relogio (a hora da rede dos fakes e a do relogio).
        let now: Date
    }

    static var account: DerivedAccount { get throws { try EVMTestAccounts.testAccount(on: .base) } }
    static var owner: EVMAddress { get throws { try EVMAddress(EVMTestAccounts.testAccount(on: .base).address) } }

    static func whole(_ date: Date) -> UInt32 { UInt32(date.timeIntervalSince1970) }

    static func rig(balance: BigUInt = F.amount) async throws -> Rig {
        let cow = FakeCoW()
        let oneInch = FakeOneInch()
        let chain = FakeOneInchChain(ceiling: balance)
        let state = FakeTradeChain(tokenBalance: balance)
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let engine = Self.clocked(E.engine(state: state, cow: cow, oneInch: oneInch, oneInchChain: chain, transport: try H.baseTransport()), now)
        return Rig(engine: engine, cow: cow, oneInch: oneInch, chain: chain, state: state, now: now)
    }

    /// O mesmo motor (os mesmos fakes e os mesmos registros de envio), com outra hora do plano.
    static func clocked(_ engine: EVMTradeEngine, _ now: Date) -> EVMTradeEngine {
        var services = engine.services
        services.limitClock = { now }
        return EVMTradeEngine(chain: .base, services: services)!
    }

    // MARK: Apoio da CoW

    static func uid(validTo: UInt32, owner: EVMAddress? = nil, fill: UInt8 = 0xC0) throws -> [UInt8] {
        [UInt8](repeating: fill, count: 32) + (try owner ?? Self.owner).bytes + withUnsafeBytes(of: validTo.bigEndian, Array.init)
    }

    static func status(uid: [UInt8], validTo: UInt32? = nil, status: CoWOrderStatus.Status = .open, invalidated: Bool = false,
                       receiver: EVMAddress? = nil, sellToken: EVMAddress = F.usdcToken.contract, buyToken: EVMAddress = weth,
                       sell: BigUInt = F.amount, buy: BigUInt = E.minimumOut, executedSell: BigUInt = 0,
                       executedBuy: BigUInt = 0) throws -> CoWOrderStatus {
        let owner = try Self.owner
        return CoWOrderStatus(uid: uid, status: status, invalidated: invalidated, owner: owner, sellToken: sellToken, buyToken: buyToken,
                              receiver: receiver ?? owner, sellAmount: sell, buyAmount: buy,
                              validTo: validTo ?? CoWProtocol.validTo(ofUID: uid)!, executedSellAmount: executedSell, executedBuyAmount: executedBuy)
    }

    /// O pedido da gemea na 1inch de uma ordem da CoW, como `LimitTwinOffer.request` monta.
    static func cowTwinRequest(_ uid: [UInt8], uidText: String? = nil, walletID: UUID = wallet, amount: BigUInt = F.amount,
                               minimum: BigUInt = E.minimumOut, venue: LimitOrderVenue = .oneInch, records: [OneInchOrderRecord] = [],
                               replacing: String? = nil, batch: LimitOrderRequest.LimitOrderBatch? = nil, cold: Bool = false,
                               replacingSlot: UInt64? = nil) throws -> LimitOrderRequest {
        var request = LimitOrderRequest(walletID: walletID, chain: .base, account: try Self.account, sell: F.usdc, buy: E.weth, amountIn: amount,
                                        minimumOut: minimum, validFor: nil, replacing: replacing, batch: batch, signsOnColdDevice: cold,
                                        venue: venue, replacingOneInchSlot: replacingSlot, oneInchRecords: records)
        request.twinOf = .cow(uid: uidText ?? Hex.encode(uid, prefix: true))
        return request
    }

    /// Uma ordem da CoW aberta deste dono, sem nada executado, com o prazo dado (5 dias e uns segundos, por padrao).
    static func openCoW(_ r: Rig, validTo: UInt32? = nil) async throws -> (uid: [UInt8], status: CoWOrderStatus) {
        let uid = try Self.uid(validTo: validTo ?? Self.whole(r.now) + 5 * 86_400 + 17)
        let status = try Self.status(uid: uid)
        await r.cow.setStatus(status)
        await r.cow.setOpen([status])
        return (uid, status)
    }

    // MARK: Apoio da 1inch

    struct PlacedSolo {
        let plan: SigningPlan
        let record: OneInchOrderRecord
        let order: OneInchOrder
    }

    /// Uma ordem so na 1inch desta carteira, planejada, assinada e enviada; o registro e o que o app grava antes do envio.
    static func placeSolo(_ r: Rig, validFor: TimeInterval = 7 * 86_400) async throws -> PlacedSolo {
        let request = LimitOrderRequest(walletID: Self.wallet, chain: .base, account: try Self.account, sell: F.usdc, buy: E.weth,
                                        amountIn: F.amount, minimumOut: E.minimumOut, validFor: validFor, venue: .oneInch)
        let plan = try await r.engine.planLimitOrder(request)
        let entry = try #require(await r.engine.services.pendingOneInch.entry(plan.id))
        let signed = try EVMTestAccounts.sign(plan)
        let signing = try #require(await r.engine.oneInchSigning(plan: plan, signed: signed))
        let result = try await r.engine.submit(signed, plan: plan, beforeOneInch: {})
        #expect(result.twin == nil && signing.twin == nil && signing.record.cowUID == nil)
        return PlacedSolo(plan: plan, record: signing.record, order: entry.oneInch.order)
    }

    /// O pedido da gemea na CoW de uma ordem da 1inch, como `LimitTwinOffer.request` monta.
    static func oneInchTwinRequest(_ record: OneInchOrderRecord, hash: String? = nil, walletID: UUID = wallet, amount: BigUInt = F.amount,
                                   minimum: BigUInt = E.minimumOut, buy: Asset = E.weth, venue: LimitOrderVenue = .cow,
                                   records: [OneInchOrderRecord]? = nil) throws -> LimitOrderRequest {
        var request = LimitOrderRequest(walletID: walletID, chain: .base, account: try Self.account, sell: F.usdc, buy: buy, amountIn: amount,
                                        minimumOut: minimum, validFor: nil, venue: venue, oneInchRecords: records ?? [record])
        request.twinOf = .oneInch(hash: hash ?? record.orderHash)
        return request
    }

    static func refuses(_ engine: EVMTradeEngine, _ request: LimitOrderRequest, _ message: String, _ comment: Comment? = nil,
                        sourceLocation: SourceLocation = #_sourceLocation) async {
        await #expect(throws: SendEngineError.message(message), comment, sourceLocation: sourceLocation) {
            _ = try await engine.planLimitOrder(request)
        }
    }

    // MARK: 7. CoW -> 1inch

    @Test("CoW -> 1inch: o pedido sai da lista, a 1inch com o prazo do UID, o registro e o das gemeas com o UID, e a lista junta as duas")
    func cowToOneInch() async throws {
        let r = try await Self.rig()
        let (uid, status) = try await Self.openCoW(r)
        let validTo = status.validTo
        let uidText = Hex.encode(uid, prefix: true).lowercased()
        let account = try Self.account

        // O pedido sai da linha da lista, como a folha da ordem o monta.
        let listed = try await r.engine.openOrders(account: account, includeOneInch: false, twins: [], oneInchRecords: [])
        let cowRow = try #require(listed.orders.first { $0.venue == .cow })
        #expect(LimitTwinOffer.missingVenue(of: cowRow, canSign: true, cold: false, cowSupport: nil, now: r.now) == .oneInch)
        let request = try #require(LimitTwinOffer.request(for: cowRow, walletID: Self.wallet, account: account, canSign: true, cold: false,
                                                          cowSupport: nil, oneInchRecords: [], backgroundWatch: true, now: r.now))
        #expect(request.twinOf == .cow(uid: cowRow.id) && request.venue == .oneInch && request.validFor == nil)

        let plan = try await r.engine.planLimitOrder(request)
        let entry = try #require(await r.engine.services.pendingOneInch.entry(plan.id))
        #expect(entry.cow == nil && entry.existingCoWUID == uid && entry.oneInch.cowUID == uid)
        let order = entry.oneInch.order
        #expect(OneInchProtocol.expiration(ofTraits: order.makerTraits) == UInt64(validTo))
        #expect(order.makingAmount == F.amount && order.takingAmount == E.minimumOut && order.makerAsset == F.usdcToken.contract && order.takerAsset == Self.weth)
        #expect(plan.review.lines.contains { $0.label == "Junto com a CoW" })
        #expect(plan.review.acknowledgement != nil && plan.review.worstCaseOutgoing?.amount == F.amount * BigUInt(2))

        let signed = try EVMTestAccounts.sign(plan)
        let signing = try #require(await r.engine.oneInchSigning(plan: plan, signed: signed))
        let hash = Hex.encode(entry.oneInch.orderHash, prefix: true).lowercased()
        #expect(signing.record.cowUID == uidText && signing.record.orderHash == hash && signing.record.walletID == Self.wallet)
        let twin = try #require(signing.twin)
        #expect(twin.cowUID == uidText && twin.oneInchHash == hash && twin.oneInchSlot == signing.record.slot && twin.oneInchSlot == 7)
        #expect(twin.validTo == validTo && twin.sellAmount == F.amount && twin.minimumBuy == E.minimumOut)
        #expect(twin.walletID == Self.wallet && twin.chainID == Chain.base.id && twin.sellAssetID == F.usdc.id && twin.buyAssetID == E.weth.id)
        #expect(twin.mark == .bothOpen)

        let result = try await r.engine.submit(signed, plan: plan, beforeOneInch: {})
        #expect(result.ids == [Hex.encode(entry.oneInch.orderHash, prefix: true)] && result.note == nil)
        #expect(result.twin == twin)
        #expect(await r.oneInch.submitted == [entry.oneInch.orderHash])
        // A da CoW ja existia: nada vai a CoW.
        #expect(await r.cow.submitted.isEmpty)

        // A lista: uma linha so, o par, com a CoW na frente.
        let read = try await r.engine.openOrders(account: account, includeOneInch: false, twins: [twin], oneInchRecords: [signing.record])
        let rows = OpenOrderRow.rows(read.orders)
        #expect(rows.count == 1)
        guard case .pair(let cow, let oneInch)? = rows.first else { Issue.record("devia ser o par: \(rows)"); return }
        #expect(cow.id.lowercased() == uidText && oneInch.id.lowercased() == hash)
        #expect(cow.twin == .bothOpen && oneInch.twin == .bothOpen)
        // O mesmo pelo `linkTwins` direto, com as duas linhas soltas.
        let loose = listed.orders + [try #require(read.orders.first { $0.venue == .oneInch }).unlinked]
        #expect(OpenOrderRow.rows(EVMTradeEngine.linkTwins(loose, twins: [twin])).count == 1)
        // Ja com a gemea, o botao some das duas.
        #expect(LimitTwinOffer.missingVenue(of: cow, canSign: true, cold: false, cowSupport: .open, now: r.now) == nil)
        #expect(LimitTwinOffer.missingVenue(of: oneInch, canSign: true, cold: false, cowSupport: .open, now: r.now) == nil)
        // E o Editar (so o "Refazer quando vencer") aparece para o par.
        #expect(LimitRenewOnlyEdit.offersEdit(order: cow, sibling: oneInch, walletID: Self.wallet, account: account, sell: F.usdc, buy: E.weth,
                                              twins: read.twins, oneInchRecords: [signing.record]))
    }

    @Test("CoW -> 1inch recusa: a ordem da CoW mudou (execucao, cancelada, vencida, outros termos, outro destinatario, a rede)")
    func cowToOneInchChanged() async throws {
        let changed = LimitTwinOffer.changed
        let base = Self.whole(Date()) + 5 * 86_400
        let cases: [(String, @Sendable ([UInt8]) throws -> CoWOrderStatus)] = [
            ("execucao parcial (vendido)", { try Self.status(uid: $0, executedSell: 1) }),
            ("execucao parcial (recebido)", { try Self.status(uid: $0, executedBuy: 1) }),
            ("cancelada", { try Self.status(uid: $0, status: .cancelled) }),
            ("invalidada", { try Self.status(uid: $0, invalidated: true) }),
            ("executada", { try Self.status(uid: $0, status: .fulfilled) }),
            ("vencida", { try Self.status(uid: $0, status: .expired) }),
            ("pre-assinatura", { try Self.status(uid: $0, status: .presignaturePending) }),
            ("desconhecida", { try Self.status(uid: $0, status: .unknown) }),
            ("valor maior", { try Self.status(uid: $0, sell: F.amount + 1) }),
            ("valor menor", { try Self.status(uid: $0, sell: F.amount - 1) }),
            ("minimo diferente", { try Self.status(uid: $0, buy: E.minimumOut + 1) }),
            ("outro destinatario", { try Self.status(uid: $0, receiver: EVMTestAccounts.binance8) }),
            ("outro token vendido", { try Self.status(uid: $0, sellToken: try EVMAddress("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48")) }),
            ("outro token comprado", { try Self.status(uid: $0, buyToken: CoWProtocol.buyNativeToken) }),
            ("prazo diferente do UID", { try Self.status(uid: $0, validTo: CoWProtocol.validTo(ofUID: $0)! + 1) }),
            ("outro UID", { try Self.status(uid: try Self.uid(validTo: CoWProtocol.validTo(ofUID: $0)!, fill: 0x01)) }),
        ]
        for (name, make) in cases {
            let r = try await Self.rig()
            let uid = try Self.uid(validTo: base)
            await r.cow.setStatuses([uid: try make(uid)])
            await Self.refuses(r.engine, try Self.cowTwinRequest(uid), changed, "\(name)")
            #expect(await r.oneInch.submitted.isEmpty)
        }
        // O `filledAmount` da rede nao e zero (executou em parte, ou o maximo do cancelamento na rede).
        for filled in [BigUInt(1), .uint256Max] {
            let r = try await Self.rig()
            let (uid, _) = try await Self.openCoW(r)
            await r.state.setFilled("0x" + Hex.encode(uid), filled)
            await Self.refuses(r.engine, try Self.cowTwinRequest(uid), changed, "filledAmount \(filled)")
        }
        // O pedido com outros termos que a ordem da CoW lida agora.
        let r = try await Self.rig(balance: F.amount * 2)
        let (uid, _) = try await Self.openCoW(r)
        await Self.refuses(r.engine, try Self.cowTwinRequest(uid, amount: F.amount + 1), changed, "pedido com outro valor")
        await Self.refuses(r.engine, try Self.cowTwinRequest(uid, minimum: E.minimumOut - 1), changed, "pedido com outro minimo")
        // O UID de outro dono, ou que nao e um UID: nada e lido da CoW.
        let foreign = try Self.uid(validTo: base, owner: EVMTestAccounts.binance8)
        await Self.refuses(r.engine, try Self.cowTwinRequest(foreign), changed, "outro dono")
        await Self.refuses(r.engine, try Self.cowTwinRequest(uid, uidText: Hex.encode(Array(uid.dropLast()), prefix: true)), changed, "UID curto")
        await Self.refuses(r.engine, try Self.cowTwinRequest(uid, uidText: "0xzz"), changed, "UID ilegivel")
        // A mesma ordem com os termos certos: sai.
        _ = try await r.engine.planLimitOrder(try Self.cowTwinRequest(uid))
    }

    @Test("CoW -> 1inch recusa: a CoW ou a rede sem resposta (nao deu para conferir)")
    func cowToOneInchNotChecked() async throws {
        // A CoW nao conhece a ordem (sem resposta).
        let r = try await Self.rig()
        let uid = try Self.uid(validTo: Self.whole(r.now) + 5 * 86_400)
        await Self.refuses(r.engine, try Self.cowTwinRequest(uid), LimitTwinOffer.notChecked, "CoW sem resposta")
        // O `filledAmount` sem resposta.
        let q = try await Self.rig()
        let (other, _) = try await Self.openCoW(q)
        await q.state.failFilledRead(TradeStateError.badResponse("filledAmount"))
        await Self.refuses(q.engine, try Self.cowTwinRequest(other), LimitTwinOffer.notChecked, "filledAmount sem resposta")
        await q.state.failFilledRead(nil)
        _ = try await q.engine.planLimitOrder(try Self.cowTwinRequest(other))
    }

    @Test("CoW -> 1inch recusa: a ordem da CoW ja tem gemea (o registro local com o UID, ou a 1inch aberta com a mesma venda e o mesmo prazo)")
    func cowToOneInchAlreadyTwinned() async throws {
        // O registro local de uma ordem da 1inch com este UID (uma ordem nas duas, ou a gemea criada antes).
        let r = try await Self.rig(balance: F.amount * 3)
        let (uid, _) = try await Self.openCoW(r)
        let earlier = try await Self.placeSolo(r, validFor: 3 * 86_400)
        let linked = OneInchOrderRecord(order: earlier.order, orderHash: try #require(earlier.record.hashBytes), cowUID: uid, walletID: Self.wallet)
        await Self.refuses(r.engine, try Self.cowTwinRequest(uid, records: [linked]), LimitTwinOffer.alreadyTwinned, "registro com o UID")
        // Sem o UID no registro, a mesma ordem nao e gemea (o prazo e outro): sai.
        _ = try await r.engine.planLimitOrder(try Self.cowTwinRequest(uid, records: [earlier.record]))

        // Uma ordem da 1inch aberta deste dono, com a mesma venda, o mesmo minimo e o mesmo prazo, so na lista da 1inch.
        let q = try await Self.rig(balance: F.amount * 3)
        let same = try await Self.placeSolo(q, validFor: 7 * 86_400)
        let validTo = same.record.validTo
        #expect(validTo == Self.whole(q.now) + 7 * 86_400)
        let (twinUID, _) = try await Self.openCoW(q, validTo: validTo)
        await q.oneInch.setListed([OneInchListedOrder(order: same.order, orderHash: try #require(same.record.hashBytes), remainingMakerAmount: nil,
                                                      createdAt: nil)])
        await Self.refuses(q.engine, try Self.cowTwinRequest(twinUID), LimitTwinOffer.alreadyTwinned, "1inch aberta igual (lista)")
        // A mesma, so no registro local (sem a 1inch listar).
        await q.oneInch.setListed([])
        await Self.refuses(q.engine, try Self.cowTwinRequest(twinUID, records: [same.record]), LimitTwinOffer.alreadyTwinned, "1inch aberta igual (registro)")
        // A igual ja fechada na rede (executada ou cancelada): nao e gemea, e a nova sai.
        await q.chain.setWord(same.record.slot, 3)
        _ = try await q.engine.planLimitOrder(try Self.cowTwinRequest(twinUID, records: [same.record]))
    }

    @Test("CoW -> 1inch: o prazo da ordem da CoW com menos de 1 hora nao monta nada")
    func cowToOneInchTooLate() async throws {
        let r = try await Self.rig()
        // O texto e o da gemea ("falta menos de 1 hora"), como no caminho da 1inch para a CoW, antes de qualquer leitura.
        let (uid, _) = try await Self.openCoW(r, validTo: Self.whole(r.now) + 1_800)
        await Self.refuses(r.engine, try Self.cowTwinRequest(uid), LimitTwinOffer.tooLate, "meia hora")
        let (edge, _) = try await Self.openCoW(r, validTo: Self.whole(r.now) + 3_599)
        await Self.refuses(r.engine, try Self.cowTwinRequest(edge), LimitTwinOffer.tooLate, "1 hora menos 1 segundo")
        // Nenhuma pergunta a CoW (nem a ordem, nem o par, nem o livro), nem a 1inch, nem a rede.
        #expect(await r.cow.orderQuestions == 0)
        let pairQuestions = await r.cow.pairQuestions
        // A recusa do prazo vem antes de qualquer pergunta a um livro, inclusive a do par.
        #expect(pairQuestions.isEmpty)
        #expect(await r.cow.absentQuestions == 0)
        #expect(await r.oneInch.openCalls == 0)
        #expect(await r.state.reads.isEmpty)
        #expect(await r.oneInch.submitted.isEmpty)
        // Com 1 hora certa ainda sai (o limite e o do planejador).
        let (hour, _) = try await Self.openCoW(r, validTo: Self.whole(r.now) + 3_600)
        _ = try await r.engine.planLimitOrder(try Self.cowTwinRequest(hour))
        // A tela nem oferece o botao com menos de 1 hora.
        _ = try await Self.openCoW(r, validTo: Self.whole(r.now) + 1_800)
        let read = try await r.engine.openOrders(account: try Self.account, includeOneInch: false, twins: [], oneInchRecords: [])
        let row = try #require(read.orders.first)
        #expect(LimitTwinOffer.missingVenue(of: row, canSign: true, cold: false, cowSupport: nil, now: r.now) == nil)
    }

    @Test("CoW -> 1inch recusa antes de qualquer leitura: livro errado para o alvo, editar, renovar, a lista da fria, a fria")
    func cowToOneInchWrongShape() async throws {
        let uid = try Self.uid(validTo: Self.whole(Date()) + 5 * 86_400)
        let batch = LimitOrderRequest.LimitOrderBatch(othersSelling: 0, allowanceCoveredByEarlier: false, plannedAhead: 0)
        let requests: [(String, LimitOrderRequest)] = [
            ("so CoW", try Self.cowTwinRequest(uid, venue: .cow)),
            ("nas duas", try Self.cowTwinRequest(uid, venue: .both)),
            ("editando", try Self.cowTwinRequest(uid, replacing: "0x01")),
            // 14/12/2026: o lote da quente ("Renovar todas") passou a aceitar a gemea (RenewBatchTests); o da fria, nao.
            ("lista da fria", try Self.cowTwinRequest(uid, batch: batch, cold: true)),
            ("a fria", try Self.cowTwinRequest(uid, cold: true)),
        ]
        for (name, request) in requests {
            let r = try await Self.rig()
            _ = try await Self.openCoW(r, validTo: CoWProtocol.validTo(ofUID: uid))
            await #expect(throws: (any Error).self, "\(name)") { _ = try await r.engine.planLimitOrder(request) }
            // Nem a pergunta do par a CoW: a recusa vem antes de qualquer leitura.
            #expect(await r.cow.pairQuestions.isEmpty, "\(name)")
            #expect(await r.oneInch.openCalls == 0, "\(name)")
            #expect(await r.state.reads.isEmpty, "\(name)")
        }
        // Renovando uma gemea da 1inch (a faixa antiga): tambem recusa.
        let r = try await Self.rig()
        _ = try await Self.openCoW(r, validTo: CoWProtocol.validTo(ofUID: uid))
        await #expect(throws: (any Error).self) { _ = try await r.engine.planLimitOrder(try Self.cowTwinRequest(uid, replacingSlot: 9)) }
        #expect(await r.oneInch.openCalls == 0)
        // O alvo da 1inch com o livro da 1inch (a gemea teria de ir para a CoW).
        let p = try await Self.rig()
        let solo = try await Self.placeSolo(p)
        await #expect(throws: (any Error).self) {
            _ = try await p.engine.planLimitOrder(try Self.oneInchTwinRequest(solo.record, venue: .oneInch))
        }
        await #expect(throws: (any Error).self) {
            _ = try await p.engine.planLimitOrder(try Self.oneInchTwinRequest(solo.record, venue: .both))
        }
    }

    // MARK: 9. 1inch -> CoW

    @Test("1inch -> CoW: o pedido sai da lista, a CoW com o prazo do registro, o envio liga o UID ao hash, a lista junta, e o Editar trata como par")
    func oneInchToCoW() async throws {
        let r = try await Self.rig(balance: F.amount * 2)
        let solo = try await Self.placeSolo(r)
        let record = solo.record
        #expect(record.cowUID == nil)
        let account = try Self.account

        let listed = try await r.engine.openOrders(account: account, includeOneInch: false, twins: [], oneInchRecords: [record])
        let oneRow = try #require(listed.orders.first { $0.venue == .oneInch })
        #expect(LimitTwinOffer.missingVenue(of: oneRow, canSign: true, cold: false, cowSupport: .open, now: r.now) == .cow)
        let request = try #require(LimitTwinOffer.request(for: oneRow, walletID: Self.wallet, account: account, canSign: true, cold: false,
                                                          cowSupport: .open, oneInchRecords: [record], backgroundWatch: true, now: r.now))
        #expect(request.twinOf == .oneInch(hash: record.orderHash) && request.venue == .cow)

        // A CoW ainda sem o UID da nova (a conferencia da gemea ja criada).
        await r.cow.setAbsent([true])
        let plan = try await r.engine.planLimitOrder(request)
        #expect(await r.cow.absentQuestions == 1)
        let entry = try #require(await r.engine.services.pendingOrders.entry(plan.id))
        // O plano guardado e o devolvido (o novo, com a revisao da gemea), com o registro da 1inch.
        #expect(entry.plan.signingPlan.id == plan.id && entry.twinOfOneInch == record)
        #expect(entry.plan.order.validTo == record.validTo && CoWProtocol.validTo(ofUID: entry.plan.uid) == record.validTo)
        #expect(entry.plan.order.sellAmount == F.amount && entry.plan.order.buyAmount == E.minimumOut && entry.plan.order.buyToken == Self.weth)
        #expect(plan.review.lines.contains { $0.label == "Junto com a 1inch" })
        #expect(plan.review.acknowledgement != nil && plan.review.worstCaseOutgoing?.amount == F.amount * BigUInt(2))

        let result = try await r.engine.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {})
        let uidText = Hex.encode(entry.plan.uid, prefix: true)
        #expect(result.ids == [uidText] && result.note == nil)
        #expect(await r.cow.submitted == [entry.plan.uid])
        let twin = try #require(result.twin)
        #expect(twin.cowUID == uidText.lowercased() && twin.oneInchHash == record.orderHash && twin.oneInchSlot == record.slot)
        #expect(twin.validTo == record.validTo && twin.sellAmount == F.amount && twin.minimumBuy == E.minimumOut)
        #expect(twin.walletID == Self.wallet && twin.chainID == Chain.base.id && twin.sellAssetID == F.usdc.id && twin.buyAssetID == E.weth.id)
        // Enviada, a ordem sai do registro do envio.
        #expect(await r.engine.services.pendingOrders.entry(plan.id) == nil)

        // A lista: uma linha, o par.
        let cowStatus = try Self.status(uid: entry.plan.uid)
        await r.cow.setOpen([cowStatus])
        await r.cow.setStatus(cowStatus)
        let read = try await r.engine.openOrders(account: account, includeOneInch: false, twins: [twin], oneInchRecords: [record])
        let rows = OpenOrderRow.rows(read.orders)
        #expect(rows.count == 1)
        guard case .pair(let cow, let oneInch)? = rows.first else { Issue.record("devia ser o par: \(rows)"); return }
        #expect(cow.id.lowercased() == uidText.lowercased() && oneInch.id == record.orderHash)
        #expect(LimitTwinOffer.missingVenue(of: oneInch, canSign: true, cold: false, cowSupport: .open, now: r.now) == nil)

        // O Editar trata como par, com o registro da 1inch sem UID (ligadas so pelo registro das gemeas).
        #expect(LimitRenewOnlyEdit.offersEdit(order: cow, sibling: oneInch, walletID: Self.wallet, account: account, sell: F.usdc, buy: E.weth,
                                              twins: read.twins, oneInchRecords: [record]))
        let edit = LimitOrderRequest(walletID: Self.wallet, chain: .base, account: account, sell: F.usdc, buy: E.weth, amountIn: cow.remainingSell,
                                     minimumOut: cow.minimumBuy, validFor: 7 * 86_400, venue: LimitRenewOnlyEdit.venue(of: cow, sibling: oneInch))
        let change = LimitRenewOnlyEdit.change(order: cow, request: edit, shownValidFor: 7 * 86_400, wasRenewing: false, renew: true,
                                               sibling: oneInch, twins: read.twins, oneInchRecords: [record])
        guard case .turnOn(let renewal)? = change else { Issue.record("devia ligar: \(String(describing: change))"); return }
        #expect(renewal.venue == .both && renewal.orderID == twin.cowUID && renewal.oneInchHash == record.orderHash)
        #expect(renewal.oneInchSlot == record.slot && renewal.expiresAt == Date(timeIntervalSince1970: TimeInterval(record.validTo)))
        // Um registro da 1inch com o UID de OUTRA ordem da CoW nao passa.
        let wrong = OneInchOrderRecord(order: solo.order, orderHash: try #require(record.hashBytes),
                                       cowUID: try Self.uid(validTo: record.validTo, fill: 0x02), walletID: Self.wallet)
        #expect(LimitRenewOnlyEdit.change(order: cow, request: edit, shownValidFor: 7 * 86_400, wasRenewing: false, renew: true,
                                          sibling: oneInch, twins: read.twins, oneInchRecords: [wrong]) == nil)
    }

    @Test("1inch -> CoW recusa: o registro (inexistente, outra carteira, com UID, com cancelamento, outros termos) e a faixa na rede")
    func oneInchToCoWRefusals() async throws {
        let r = try await Self.rig(balance: F.amount * 2)
        let solo = try await Self.placeSolo(r)
        let record = solo.record
        let changed = LimitTwinOffer.changed
        // A CoW sem o UID da nova: o que recusa aqui e o registro ou a faixa.
        await r.cow.setAbsent([true])
        // Sem o registro, ou com um hash que nenhum registro tem.
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(record, records: []), changed, "sem registro")
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(record, hash: "0x" + String(repeating: "ab", count: 32)), changed, "outro hash")
        // O hash em maiusculas acha o mesmo registro.
        _ = try await r.engine.planLimitOrder(try Self.oneInchTwinRequest(record, hash: record.orderHash.uppercased().replacingOccurrences(of: "0X", with: "0x")))
        // De outra carteira.
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(record, walletID: UUID()), changed, "outra carteira")
        // Ja com a gemea na CoW (o UID no registro).
        let withUID = OneInchOrderRecord(order: solo.order, orderHash: try #require(record.hashBytes),
                                         cowUID: try Self.uid(validTo: record.validTo), walletID: Self.wallet)
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(withUID), LimitTwinOffer.alreadyTwinned, "com UID")
        // Com o cancelamento enviado.
        var cancelled = record
        cancelled.cancelTx = "0x" + String(repeating: "ee", count: 32)
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(cancelled), changed, "com cancelamento")
        // O registro adulterado (o hash refeito nao confere): nao vale.
        var json = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(record)) as! [String: Any]
        json["takingAmount"] = "1"
        let forged = try JSONDecoder().decode(OneInchOrderRecord.self, from: try JSONSerialization.data(withJSONObject: json))
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(forged), changed, "adulterado")
        // Outros termos: valor, minimo, token comprado.
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(record, amount: F.amount - 1), changed, "valor")
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(record, minimum: E.minimumOut + 1), changed, "minimo")
        let other = try #require(TokenRegistry.tokens.first { $0.chainID == Chain.base.id && $0.kind != .native && $0.id != F.usdc.id && $0.id != E.weth.id })
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(record, buy: other), changed, "token")
        // A faixa nao aberta na rede (executada, cancelada, encerrada por fora).
        for word in [BigUInt(1), 3, 5] {
            await r.chain.setWord(record.slot, word)
            await Self.refuses(r.engine, try Self.oneInchTwinRequest(record), changed, "faixa \(word)")
        }
        await r.chain.setWord(record.slot, 0)
        // A leitura da faixa sem resposta.
        await r.chain.failSlot(TradeStateError.badResponse("bitInvalidatorForOrder"))
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(record), LimitTwinOffer.notChecked, "faixa sem resposta")
        await r.chain.failSlot(nil)
        // Menos de 1 hora para vencer.
        let late = Self.clocked(r.engine, Date(timeIntervalSince1970: TimeInterval(record.validTo) - 1_800))
        await Self.refuses(late, try Self.oneInchTwinRequest(record), LimitTwinOffer.tooLate, "menos de 1 hora")
        let edge = Self.clocked(r.engine, Date(timeIntervalSince1970: TimeInterval(record.validTo) - 3_600))
        _ = try await edge.planLimitOrder(try Self.oneInchTwinRequest(record))
        // Nada foi enviado a CoW.
        #expect(await r.cow.submitted.isEmpty)
        // Com tudo certo: sai.
        _ = try await r.engine.planLimitOrder(try Self.oneInchTwinRequest(record))
    }

    @Test("1inch -> CoW no envio: a CoW recusando nao devolve o registro das gemeas; o incerto e depois o reenvio aceito devolve")
    func oneInchToCoWSubmit() async throws {
        // A CoW recusa: o erro passa, sem gemea nenhuma.
        let r = try await Self.rig(balance: F.amount * 2)
        let solo = try await Self.placeSolo(r)
        await r.cow.setAbsent([true])
        let plan = try await r.engine.planLimitOrder(try Self.oneInchTwinRequest(solo.record))
        await r.cow.rejectSubmit("InsufficientAllowance")
        await #expect(throws: TradeRefusedForSure.self) {
            _ = try await r.engine.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {})
        }
        #expect(await r.cow.submitted.isEmpty)

        // Sem resposta da CoW: incerto (sem gemea). O "Enviar de novo" aceito devolve o registro das gemeas.
        let q = try await Self.rig(balance: F.amount * 2)
        let other = try await Self.placeSolo(q)
        await q.cow.setAbsent([true])
        let second = try await q.engine.planLimitOrder(try Self.oneInchTwinRequest(other.record))
        let entry = try #require(await q.engine.services.pendingOrders.entry(second.id))
        let signed = try EVMTestAccounts.sign(second)
        await q.cow.failSubmit(HTTPClient.Failure.timeout)
        await #expect(throws: TradeSubmissionUncertain.self) { _ = try await q.engine.submit(signed, plan: second, beforeOneInch: {}) }
        // O registro do envio fica, com o registro da 1inch.
        #expect(await q.engine.services.pendingOrders.entry(second.id)?.twinOfOneInch == other.record)
        await q.cow.failSubmit(nil)
        let result = try await q.engine.submit(signed, plan: second, beforeOneInch: {})
        #expect(result.ids == [Hex.encode(entry.plan.uid, prefix: true)])
        let twin = try #require(result.twin)
        #expect(twin.cowUID == Hex.encode(entry.plan.uid, prefix: true).lowercased() && twin.oneInchHash == other.record.orderHash)
        #expect(twin.validTo == other.record.validTo && twin.oneInchSlot == other.record.slot)
    }

    @Test("1inch -> CoW: com a gemea ja criada, um segundo pedido igual nao monta outra ordem na CoW")
    func oneInchToCoWTwice() async throws {
        let r = try await Self.rig(balance: F.amount * 3)
        let solo = try await Self.placeSolo(r)
        await r.cow.setAbsent([true])
        let plan = try await r.engine.planLimitOrder(try Self.oneInchTwinRequest(solo.record))
        let entry = try #require(await r.engine.services.pendingOrders.entry(plan.id))
        let result = try await r.engine.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {})
        #expect(result.twin != nil)
        // A da CoW criada agora esta aberta na CoW; o registro da 1inch segue sem UID (o app grava so o das gemeas).
        let status = try Self.status(uid: entry.plan.uid)
        await r.cow.setOpen([status])
        await r.cow.setStatus(status)
        await r.cow.setOpenTotal(F.amount)
        // A lista ja nao oferece o botao (o registro das gemeas liga as duas)...
        let read = try await r.engine.openOrders(account: try Self.account, includeOneInch: false, twins: [try #require(result.twin)],
                                                 oneInchRecords: [solo.record])
        #expect(read.orders.allSatisfy { LimitTwinOffer.missingVenue(of: $0, canSign: true, cold: false, cowSupport: .open, now: r.now) == nil })
        // ...e o motor tambem recusa o pedido repetido (a tela velha, dois toques): a CoW ja tem o UID da ordem com estes termos.
        #expect(await r.engine.services.pendingOrders.storedCount == 0)
        await r.cow.setAbsent([false])
        let asked = await r.cow.absentQuestions
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(solo.record), LimitTwinOffer.alreadyTwinned, "a CoW com o UID")
        #expect(await r.cow.absentQuestions == asked + 1)
        #expect(await r.engine.services.pendingOrders.storedCount == 0)
        #expect(await r.cow.submitted == [entry.plan.uid])
    }

    @Test("1inch -> CoW: a CoW sem resposta, ou a rede com algo no UID da nova, nao monta nada nem guarda o plano")
    func oneInchToCoWChecksTheNewUID() async throws {
        let r = try await Self.rig(balance: F.amount * 2)
        let solo = try await Self.placeSolo(r)
        let pending = r.engine.services.pendingOrders
        // A CoW sem resposta (o padrao do fake): nao deu para conferir.
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(solo.record), LimitTwinOffer.notChecked, "orderAbsent nil")
        #expect(await r.cow.absentQuestions == 1)
        #expect(await pending.storedCount == 0)
        // A CoW ja com o UID.
        await r.cow.setAbsent([false])
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(solo.record), LimitTwinOffer.alreadyTwinned, "orderAbsent false")
        #expect(await pending.storedCount == 0)
        // A CoW sem o UID, mas o `filledAmount` da rede sem resposta.
        await r.cow.setAbsent([true])
        await r.state.failFilledRead(TradeStateError.badResponse("filledAmount"))
        await Self.refuses(r.engine, try Self.oneInchTwinRequest(solo.record), LimitTwinOffer.notChecked, "filledAmount sem resposta")
        #expect(await pending.storedCount == 0)
        await r.state.failFilledRead(nil)

        // Com tudo certo sai; o UID e o da ordem com estes termos (o mesmo a cada plano, com a mesma hora).
        let plan = try await r.engine.planLimitOrder(try Self.oneInchTwinRequest(solo.record))
        let uid = try #require(await pending.entry(plan.id)).plan.uid
        #expect(await pending.storedCount == 1)
        await pending.finish(plan.id)
        #expect(await pending.storedCount == 0)
        // A CoW sem o UID, mas a rede com algo executado (1) ou cancelado (o maximo) nele: a gemea ja existiu.
        for filled in [BigUInt(1), .uint256Max] {
            await r.state.setFilled("0x" + Hex.encode(uid), filled)
            await Self.refuses(r.engine, try Self.oneInchTwinRequest(solo.record), LimitTwinOffer.alreadyTwinned, "filledAmount \(filled)")
            #expect(await pending.storedCount == 0, "filledAmount \(filled)")
        }
        // O mesmo UID de volta a zero: sai de novo, com o mesmo UID.
        await r.state.setFilled("0x" + Hex.encode(uid), 0)
        let again = try await r.engine.planLimitOrder(try Self.oneInchTwinRequest(solo.record))
        #expect(try #require(await pending.entry(again.id)).plan.uid == uid)
        // Nada foi a CoW.
        #expect(await r.cow.submitted.isEmpty)
    }

    // MARK: 11. Regressao: as ordens de sempre

    @Test("Regressao: so CoW, so 1inch e nas duas continuam iguais, sem gemea criada depois")
    func plainOrdersUnchanged() async throws {
        // So CoW: sem registro da 1inch no envio, sem gemea.
        let c = try await Self.rig()
        let cowPlan = try await c.engine.planLimitOrder(try E.request(.cow))
        let cowEntry = try #require(await c.engine.services.pendingOrders.entry(cowPlan.id))
        #expect(cowEntry.twinOfOneInch == nil && cowEntry.plan.order.validTo == Self.whole(c.now) + 7 * 86_400)
        #expect(!cowPlan.review.lines.contains { $0.label == "Junto com a 1inch" } && cowPlan.review.acknowledgement == nil)
        let cowResult = try await c.engine.submit(try EVMTestAccounts.sign(cowPlan), plan: cowPlan, beforeOneInch: {})
        #expect(cowResult.ids == [Hex.encode(cowEntry.plan.uid, prefix: true)] && cowResult.twin == nil)

        // So 1inch: sem UID, sem gemea, sem aceite.
        let o = try await Self.rig()
        let onePlan = try await o.engine.planLimitOrder(try E.request(.oneInch))
        let oneEntry = try #require(await o.engine.services.pendingOneInch.entry(onePlan.id))
        #expect(oneEntry.cow == nil && oneEntry.existingCoWUID == nil && oneEntry.oneInch.cowUID == nil)
        #expect(OneInchProtocol.expiration(ofTraits: oneEntry.oneInch.order.makerTraits) == UInt64(Self.whole(o.now) + 7 * 86_400))
        #expect(onePlan.review.acknowledgement == nil && !onePlan.review.lines.contains { $0.label == "Junto com a CoW" })
        let oneSigned = try EVMTestAccounts.sign(onePlan)
        let oneSigning = try #require(await o.engine.oneInchSigning(plan: onePlan, signed: oneSigned))
        #expect(oneSigning.twin == nil && oneSigning.record.cowUID == nil)
        let oneResult = try await o.engine.submit(oneSigned, plan: onePlan, beforeOneInch: {})
        #expect(oneResult.twin == nil && oneResult.ids == [Hex.encode(oneEntry.oneInch.orderHash, prefix: true)])
        #expect(await o.cow.submitted.isEmpty)

        // Nas duas: a gemea do plano, nunca o UID de uma que ja existia.
        let b = try await Self.rig()
        let bothPlan = try await b.engine.planLimitOrder(try E.request(.both))
        let bothEntry = try #require(await b.engine.services.pendingOneInch.entry(bothPlan.id))
        let cow = try #require(bothEntry.cow)
        #expect(bothEntry.existingCoWUID == nil && bothEntry.oneInch.cowUID == cow.uid)
        let bothSigned = try EVMTestAccounts.sign(bothPlan)
        let bothSigning = try #require(await b.engine.oneInchSigning(plan: bothPlan, signed: bothSigned))
        #expect(bothSigning.record.cowUID == Hex.encode(cow.uid, prefix: true).lowercased())
        let bothResult = try await b.engine.submit(bothSigned, plan: bothPlan, beforeOneInch: {})
        #expect(bothResult.twin == bothSigning.twin && bothResult.twin?.cowUID == Hex.encode(cow.uid, prefix: true))
        #expect(bothResult.ids == [Hex.encode(cow.uid, prefix: true), Hex.encode(bothEntry.oneInch.orderHash, prefix: true)])

        // O registro do envio nunca guarda o UID de uma que ja existia junto com a CoW do plano.
        let id = UUID()
        await b.engine.services.pendingOneInch.store(id: id, cow: cow, oneInch: bothEntry.oneInch, existingCoWUID: [1, 2, 3], now: Date())
        #expect(await b.engine.services.pendingOneInch.entry(id)?.existingCoWUID == nil)
        // E a lista guardada da CoW sem a gemea: o de sempre.
        let plainID = cow.signingPlan.id
        await b.engine.services.pendingOrders.store(cow, now: Date())
        #expect(await b.engine.services.pendingOrders.entry(plainID)?.twinOfOneInch == nil)
    }
}

private extension EVMPendingLimitOrders {
    /// Quantos planos o registro do envio guarda agora. O dicionario e privado e nao ha listagem: lido pelo espelho, dentro do
    /// ator. -1 se o campo mudar de nome (o teste falha em vez de passar sem conferir).
    var storedCount: Int {
        Mirror(reflecting: self).children.first { $0.label == "plans" }.flatMap { ($0.value as? [UUID: Entry])?.count } ?? -1
    }
}

private extension OpenOrder {
    /// A mesma linha sem o laco das gemeas, como a lista sai antes do `linkTwins`.
    var unlinked: OpenOrder {
        var order = self
        order.siblingID = nil
        order.twin = nil
        return order
    }
}
