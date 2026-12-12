@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// "Refazer quando vencer" na 1inch e nas duas (29/11/2026): o registro com o livro (os antigos abrem como da CoW), o livro e o
/// prazo tirados da ordem enviada (o hash de 32 bytes nunca lido como UID), e o que sobra decidido pela rede.
@Suite("Refazer quando vencer: so na 1inch e nas duas", .oneInchOn)
struct LimitRenewalOneInchTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests

    static let wallet = UUID()

    static func record(_ venue: LimitOrderVenue?, orderID: String, hash: String? = nil, slot: UInt64? = 7,
                       expiresAt: Date = Date().addingTimeInterval(-3_600)) -> LimitRenewal {
        LimitRenewal(orderID: orderID, walletID: wallet, chainID: Chain.base.id, sellAssetID: F.usdc.id, buyAssetID: E.weth.id,
                     amountIn: F.amount, minimumOut: E.minimumOut, validFor: 7 * 86_400, expiresAt: expiresAt, venue: venue,
                     oneInchHash: hash, oneInchSlot: venue == nil || venue == .cow ? nil : slot)
    }

    /// Um UID da CoW deste dono com o `validTo` dado.
    static func cowUID(validTo: UInt32) throws -> [UInt8] {
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)
        return [UInt8](repeating: 0xAB, count: 32) + owner.bytes + withUnsafeBytes(of: validTo.bigEndian, Array.init)
    }

    static func cowStatus(uid: [UInt8], validTo: UInt32, executed: BigUInt = 0, invalidated: Bool = false,
                          status: CoWOrderStatus.Status = .open) throws -> CoWOrderStatus {
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)
        return CoWOrderStatus(uid: uid, status: status, invalidated: invalidated, owner: owner, sellToken: F.usdcToken.contract,
                              buyToken: CoWProtocol.buyNativeToken, receiver: owner, sellAmount: F.amount, buyAmount: E.minimumOut,
                              validTo: validTo, executedSellAmount: executed, executedBuyAmount: 0)
    }

    // MARK: O registro

    @Test("O registro de antes do livro abre como da CoW; com o livro, volta igual")
    func codable() throws {
        // O registro de antes do campo: sem as chaves do livro (o que o registro sem livro grava).
        let legacy = Self.record(nil, orderID: "0x" + String(repeating: "ab", count: 56))
        let old = try JSONEncoder().encode(legacy)
        let keys = try #require(try JSONSerialization.jsonObject(with: old) as? [String: Any]).keys
        #expect(!keys.contains("venue") && !keys.contains("oneInchHash") && !keys.contains("oneInchSlot") && keys.contains("orderID"))
        let decoder = JSONDecoder()
        let record = try decoder.decode(LimitRenewal.self, from: old)
        #expect(record.venue == nil && record.book == .cow && record.oneInchHash == nil && record.oneInchSlot == nil)
        let both = Self.record(.both, orderID: "0x" + String(repeating: "ab", count: 56), hash: "0x" + String(repeating: "cd", count: 32), slot: 9)
        let again = try decoder.decode(LimitRenewal.self, from: try JSONEncoder().encode(both))
        #expect(again == both && again.book == .both && again.oneInchSlot == 9)
        // O registro antigo, gravado de novo, continua sem o livro (e lido como da CoW).
        let reencoded = try decoder.decode(LimitRenewal.self, from: try JSONEncoder().encode(record))
        #expect(reencoded == record)
    }

    @Test("O livro e o prazo saem da ordem enviada; o hash de 32 bytes nunca e lido como UID")
    func fromSubmission() async throws {
        let engine = E.engine(state: FakeTradeChain(tokenBalance: F.amount), oneInch: FakeOneInch(),
                              oneInchChain: FakeOneInchChain(ceiling: F.amount), transport: try H.baseTransport())
        // So na 1inch: o id e o hash, o prazo e o dos traits, a faixa a do nonce.
        let soloRequest = try E.request(.oneInch)
        let solo = try await engine.planLimitOrder(soloRequest)
        let soloEntry = try #require(await engine.services.pendingOneInch.entry(solo.id))
        let hash = Hex.encode(soloEntry.oneInch.orderHash, prefix: true)
        #expect(LimitRenewal.cowValidTo(hash) == nil)
        let soloRecord = try #require(LimitRenewal(plan: solo, ids: [hash], request: soloRequest))
        #expect(soloRecord.book == .oneInch && soloRecord.orderID == hash && soloRecord.oneInchHash == nil && soloRecord.oneInchSlot == 7)
        let expiration = OneInchProtocol.expiration(ofTraits: soloEntry.oneInch.order.makerTraits)
        #expect(soloRecord.expiresAt == Date(timeIntervalSince1970: TimeInterval(expiration)))
        // Outro id que nao e o desta ordem: nada.
        #expect(LimitRenewal(plan: solo, ids: ["0x" + String(repeating: "11", count: 32)], request: soloRequest) == nil)

        // Nas duas: o id e o UID da CoW, e o hash da irma vai junto.
        let bothRequest = try E.request(.both)
        let both = try await engine.planLimitOrder(bothRequest)
        let bothEntry = try #require(await engine.services.pendingOneInch.entry(both.id))
        let cow = try #require(bothEntry.cow)
        let uid = Hex.encode(cow.uid, prefix: true), sibling = Hex.encode(bothEntry.oneInch.orderHash, prefix: true)
        let bothRecord = try #require(LimitRenewal(plan: both, ids: [uid, sibling], request: bothRequest))
        #expect(bothRecord.book == .both && bothRecord.orderID == uid && bothRecord.oneInchHash == sibling && bothRecord.oneInchSlot == 7)
        #expect(bothRecord.expiresAt == Date(timeIntervalSince1970: TimeInterval(cow.order.validTo)))
        // A dupla cujo envio devolveu so o UID da CoW (a 1inch recusou a parte dela, ou nao respondeu com certeza): continua
        // registrada como nas duas, com o hash e a faixa da 1inch do plano. Ate o pentest final de 07/12/2026 ela virava "so da
        // CoW": a parte da 1inch ja foi assinada e vale no contrato ate o prazo, fora do livro, e o refazer, sem ler a faixa
        // dela, refazia por cima de uma ordem que podia ter executado.
        let cowOnly = try #require(LimitRenewal(plan: both, ids: [uid], request: bothRequest))
        #expect(cowOnly.book == .both && cowOnly.venue == .both && cowOnly.oneInchSlot == 7 && cowOnly.oneInchHash == sibling.lowercased())
        #expect(cowOnly.orderID == uid && cowOnly.expiresAt == bothRecord.expiresAt)
        // Sem plano (a lista da fria), so o UID da CoW serve.
        #expect(LimitRenewal(plan: nil, ids: [uid], request: bothRequest)?.book == .cow)
        #expect(LimitRenewal(plan: nil, ids: [hash], request: soloRequest) == nil)
    }

    // MARK: O que sobra, pela rede

    @Test("So na 1inch: preenchida ou cancelada, nada; aberta depois do prazo, o valor inteiro; sem resposta, fica")
    func oneInchLeft() async throws {
        let chain = FakeOneInchChain()
        let engine = E.engine(oneInch: FakeOneInch(), oneInchChain: chain, transport: try H.baseTransport())
        let any: any TradeEngine = engine
        let account = try EVMTestAccounts.testAccount(on: .base)
        let record = Self.record(.oneInch, orderID: "0x" + String(repeating: "cd", count: 32))
        // A faixa 7: so o bit 0 (preenchida), bits 0 e 1 (cancelada), outros bits (encerrada por fora).
        await chain.setWord(7, 1)
        #expect(await any.renewalLeft(record, account: account) == .done(executed: true))
        await chain.setWord(7, 3)
        #expect(await any.renewalLeft(record, account: account) == .done(executed: false))
        await chain.setWord(7, 5)
        #expect(await any.renewalLeft(record, account: account) == .done(executed: false))
        await chain.setWord(7, 0)
        #expect(await any.renewalLeft(record, account: account) == .redo(remaining: F.amount, filledFraction: 0))
        // Ainda dentro da folga do bloco: espera.
        let justExpired = Self.record(.oneInch, orderID: record.orderID, expiresAt: Date().addingTimeInterval(-10))
        #expect(await any.renewalLeft(justExpired, account: account) == .open)
        await chain.failSlot(HTTPClient.Failure.timeout)
        #expect(await any.renewalLeft(record, account: account) == .unknown)
        // Sem a faixa no registro, nao ha o que ler: fica.
        var noSlot = record
        noSlot.oneInchSlot = nil
        #expect(await any.renewalLeft(noSlot, account: account) == .unknown)
    }

    @Test("Nas duas: a 1inch preenchida ou fechada sem prova, nada; aberta, o que falta da CoW; a CoW cancelada na rede, nada; sem resposta, fica")
    func bothLeft() async throws {
        let past = UInt32(Date().addingTimeInterval(-3_600).timeIntervalSince1970)
        let uid = try Self.cowUID(validTo: past)
        let cow = FakeCoW()
        let chain = FakeOneInchChain()
        let engine = E.engine(cow: cow, oneInch: FakeOneInch(), oneInchChain: chain, transport: try H.baseTransport())
        let any: any TradeEngine = engine
        let account = try EVMTestAccounts.testAccount(on: .base)
        let record = Self.record(.both, orderID: Hex.encode(uid, prefix: true), hash: "0x" + String(repeating: "cd", count: 32))

        // A irma da 1inch preenchida: nada, sem perguntar a CoW.
        await chain.setWord(7, 1)
        #expect(await any.renewalLeft(record, account: account) == .done(executed: true))
        // A 1inch aberta e a CoW vencida com metade vendida: refaz a metade.
        await chain.setWord(7, 0)
        await cow.setStatus(try Self.cowStatus(uid: uid, validTo: past, executed: F.amount / 2))
        #expect(await any.renewalLeft(record, account: account) == .redo(remaining: F.amount / 2, filledFraction: 0.5))
        // A 1inch fechada sem prova (cancelada ou encerrada por fora): pode ter executado antes do cancelamento. Nada a
        // refazer: refazer o que falta da CoW venderia de novo.
        await chain.setWord(7, 3)
        #expect(await any.renewalLeft(record, account: account) == .done(executed: false))
        await chain.setWord(7, 5)
        #expect(await any.renewalLeft(record, account: account) == .done(executed: false))
        await chain.setWord(7, 0)
        // A CoW cancelada na rede: nada.
        await cow.setStatus(try Self.cowStatus(uid: uid, validTo: past, invalidated: true))
        #expect(await any.renewalLeft(record, account: account) == .done(executed: false))
        // A faixa sem resposta: fica.
        await chain.failSlot(HTTPClient.Failure.timeout)
        #expect(await any.renewalLeft(record, account: account) == .unknown)
        // A CoW sem resposta (sem status): fica.
        await chain.failSlot(nil)
        let unknownUID = try Self.cowUID(validTo: past - 1)
        let other = Self.record(.both, orderID: Hex.encode(unknownUID, prefix: true), hash: record.oneInchHash)
        #expect(await any.renewalLeft(other, account: account) == .unknown)
    }

    @Test("So na CoW, como sempre: o registro antigo segue pelo andamento da CoW")
    func cowLeft() async throws {
        let past = UInt32(Date().addingTimeInterval(-3_600).timeIntervalSince1970)
        let uid = try Self.cowUID(validTo: past)
        let cow = FakeCoW()
        let chain = FakeOneInchChain()
        let engine = E.engine(cow: cow, oneInch: FakeOneInch(), oneInchChain: chain, transport: try H.baseTransport())
        let account = try EVMTestAccounts.testAccount(on: .base)
        let record = Self.record(nil, orderID: Hex.encode(uid, prefix: true))
        await cow.setStatus(try Self.cowStatus(uid: uid, validTo: past))
        #expect(await engine.renewalLeft(record, account: account) == .redo(remaining: F.amount, filledFraction: 0))
        await cow.setStatus(try Self.cowStatus(uid: uid, validTo: past, executed: F.amount, status: .fulfilled))
        #expect(await engine.renewalLeft(record, account: account) == .done(executed: true))
        // A faixa da 1inch nunca e lida para a ordem da CoW.
        #expect(await chain.slotReads == 0)
    }

    @Test("Fora da EVM nao ha faixa da 1inch: o padrao do protocolo recusa")
    func slotOutsideEVM() async throws {
        let engine = try #require(TradeEngines.engine(for: .xrpl))
        await #expect(throws: (any Error).self) { _ = try await engine.oneInchSlotState(account: TestAccounts.xrpl, slot: 7) }
    }
}
