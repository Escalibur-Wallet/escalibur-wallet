@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
@testable import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburEngines

/// Auditoria de 19/12/2026, M1: a troca fora da EVM que com certeza nao saiu vem como `TradeRefusedForSure` (o app tira o
/// registro da troca sem resposta na primeira tentativa); o que pode ter saido segue incerto. Estrito: na duvida, incerto.
@Suite("Troca fora da EVM: recusa certa e incerto")
struct SwapRefusedForSureTests {
    typealias N = XRPLTestNetwork
    typealias S = StellarEngineTests

    // MARK: Solana

    @Test("Solana: so a recusa que prova que os bytes nao seguiram e recusa certa")
    func solanaClassification() {
        #expect(SolanaTradeEngine.provenNotSent(.wrongChain))
        #expect(SolanaTradeEngine.provenNotSent(.malformedTransaction))
        #expect(SolanaTradeEngine.provenNotSent(.preflightFailed("Transaction simulation failed: Error processing Instruction 3: custom program error: 0x1771")))
        // O blockhash que o no nao tem: tambem a resposta a quem manda de novo bytes que ja entraram.
        #expect(!SolanaTradeEngine.provenNotSent(.preflightFailed("Transaction simulation failed: Blockhash not found")))
        // Um recusou e outro calou, ou ninguem aceitou sem a simulacao: incerto.
        #expect(!SolanaTradeEngine.provenNotSent(.preflightUnconfirmed("Transaction simulation failed: custom program error: 0x1771")))
        #expect(!SolanaTradeEngine.provenNotSent(.rejected(["a": "timeout", "b": "HTTP 502"])))
    }

    // MARK: XRP Ledger

    private func xrplSwap() async throws -> (SigningPlan, [SignedTransaction]) {
        let engine = try XRPLTradeTests.engine(try N.fake())
        let request = XRPLTradeTests.request()
        let plan = try await engine.plan(request, quote: try await engine.quote(request))
        return (plan, try plan.transactions.map(N.signed))
    }

    @Test("XRP Ledger: antes do primeiro byte (plano, ledger nao lido, prazo vencido) e recusa certa, sem nada transmitido")
    func xrplBeforeFirstByte() async throws {
        let (plan, signed) = try await xrplSwap()
        #expect(signed.count == 2)

        await #expect(throws: TradeRefusedForSure.self) { _ = try await XRPLTradeTests.engine(try N.fake()).submit([], plan: plan) }

        let silent = try N.fake(submit: { _ in N.submitted("tesSUCCESS", hash: signed[0].id) })
        silent.on("server_info") { _, _ in nil }
        await #expect(throws: TradeRefusedForSure.self) { _ = try await XRPLTradeTests.engine(silent).submit(signed, plan: plan) }
        #expect(!silent.calls.contains { $0.method == "submit" })

        let later = try EngineFixture.data("xrpl", "server_info.json", replacing: [("\"seq\":107244179", "\"seq\":107244300")])
        let expired = try N.fake(serverInfo: later, submit: { _ in N.submitted("tesSUCCESS", hash: signed[0].id) })
        await #expect(throws: TradeRefusedForSure.self) { _ = try await XRPLTradeTests.engine(expired).submit(signed, plan: plan) }
        #expect(!expired.calls.contains { $0.method == "submit" })
    }

    @Test("XRP Ledger: o que o servidor responde ao primeiro passo segue incerto (tec so e final validado; tem e tef podem vir depois de outro servidor calado)")
    func xrplFirstStepAnswered() async throws {
        let (plan, signed) = try await xrplSwap()
        for code in ["tecNO_LINE_INSUF_RESERVE", "temBAD_FEE", "tefPAST_SEQ", "tefMAX_LEDGER", "telINSUF_FEE_P", "terPRE_SEQ"] {
            let fake = try N.fake(submit: { _ in N.submitted(code, hash: signed[0].id) })
            await #expect(throws: SendEngineError.self, "\(code)") { _ = try await XRPLTradeTests.engine(fake).submit(signed, plan: plan) }
            #expect(fake.calls.filter { $0.method == "submit" }.count == 1, "\(code)")
        }
    }

    @Test("XRP Ledger: a ordem limite segue como antes (o prazo vencido nao vira recusa certa)")
    func xrplLimitOrderUnchanged() async throws {
        let plan = try await XRPLTradeTests.engine(try N.fake()).planLimitOrder(LimitOrderRequest(
            walletID: UUID(), chain: .xrpl, account: TestAccounts.xrpl, sell: XRPLTradeTests.xrp, buy: XRPLTradeTests.rlusd,
            amountIn: 5_000_000, minimumOut: 8_000_000, validFor: nil
        ))
        let signed = try plan.transactions.map(N.signed)
        let later = try EngineFixture.data("xrpl", "server_info.json", replacing: [("\"seq\":107244179", "\"seq\":107244300")])
        let expired = try N.fake(serverInfo: later)
        await #expect(throws: SendEngineError.self) { _ = try await XRPLTradeTests.engine(expired).submit(signed, plan: plan) }
    }

    // MARK: Stellar

    @Test("Stellar: os bytes que nao conferem, antes de qualquer envio, sao recusa certa; a Horizon sem resposta segue incerta")
    func stellar() async throws {
        let fake = try S.network(submission: { _ in nil })
        let engine = StellarTradeTests.engine(fake)
        let plan = try await engine.plan(StellarTradeTests.request(), quote: try await engine.quote(StellarTradeTests.request()))
        let good = try S.signed(plan)

        await #expect(throws: TradeRefusedForSure.self) { _ = try await engine.submit([], plan: plan) }
        let tampered = SignedTransaction(chainID: good.chainID, raw: good.raw, encoded: good.encoded, id: String(repeating: "0", count: 64))
        await #expect(throws: TradeRefusedForSure.self) { _ = try await engine.submit([tampered], plan: plan) }
        #expect(!fake.requests.contains { $0.url.path.hasSuffix("/transactions") })

        // Os bytes certos e a Horizon sem resposta: pode ter entrado.
        await #expect(throws: SendEngineError.self) { _ = try await engine.submit([good], plan: plan) }
    }
}

/// Auditoria de 19/12/2026, M2: a ordem aberta igual a uma ordem limite nova, a mesma regra no iOS e no Android. c-206, M1: a
/// igual sem a hora de criacao (o XRP Ledger, a Stellar, a 1inch sem data) conta, com a idade desconhecida.
@Suite("Ordem limite: a ordem aberta igual")
struct LimitEqualOrderTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func order(id: String = "0x01", venue: LimitOrderVenue = .cow, sell: String = "eth", buy: String = "usdc",
                      total: BigUInt? = nil, remaining: BigUInt = 1_000_000, minimum: BigUInt = 3_000, totalMinimum: BigUInt? = nil,
                      minutesAgo: Double? = 5, chain: Chain = .ethereum) -> OpenOrder {
        var order = OpenOrder(id: id, chain: chain, sellAssetID: sell, buyAssetID: buy, remainingSell: remaining, minimumBuy: minimum,
                              expiresAt: nil, sources: 1, cancellations: [], totalSell: total,
                              createdAt: minutesAgo.map { now.addingTimeInterval(-$0 * 60) }, venue: venue)
        order.totalMinimumBuy = totalMinimum
        return order
    }

    static func newest(_ orders: [OpenOrder], venue: LimitOrderVenue = .cow, amount: BigUInt = 1_000_000, minimum: BigUInt = 3_000,
                       chain: Chain = .ethereum, sell: String = "ETH", buy: String = "USDC") -> LimitEqualOrder.Match? {
        LimitEqualOrder.newest(chainID: chain.id, venue: venue, sellID: sell, buyID: buy, amountIn: amount, minimumOut: minimum,
                               in: orders, now: now)
    }

    @Test("A mesma ordem, criada ha pouco, num dos livros pedidos: a mais nova")
    func matches() {
        let older = Self.order(id: "0x01", minutesAgo: 20), newer = Self.order(id: "0x02", minutesAgo: 3)
        #expect(Self.newest([older, newer]) == LimitEqualOrder.Match(createdAt: newer.createdAt))
        #expect(Self.newest([newer])?.minutes(now: Self.now) == 3)
        // 1% de folga para o arredondamento do livro, nos dois sentidos.
        #expect(Self.newest([Self.order(remaining: 1_009_000, minimum: 2_980)]) != nil)
        // Nas duas: a da CoW e a da 1inch contam.
        #expect(Self.newest([Self.order(venue: .oneInch)], venue: .both) != nil)
    }

    @Test("Outra ordem: valor, minimo, par, rede, livro ou idade diferentes")
    func differs() {
        #expect(Self.newest([Self.order(remaining: 1_020_000)]) == nil)
        #expect(Self.newest([Self.order(minimum: 3_100)]) == nil)
        #expect(Self.newest([Self.order(buy: "dai")]) == nil)
        #expect(Self.newest([Self.order(chain: .base)]) == nil)
        #expect(Self.newest([Self.order(venue: .oneInch)]) == nil)
        #expect(Self.newest([Self.order(minutesAgo: 31)]) == nil)
        #expect(Self.newest([Self.order(minutesAgo: -2)]) == nil)
        #expect(Self.newest([]) == nil)
    }

    @Test("c-206, M1: a igual sem hora de criacao (XRP Ledger, Stellar) conta, com a idade desconhecida; outro preco nao")
    func withoutCreationDate() {
        let xrp = Asset.native(.xrpl).id
        let offer = Self.order(id: "568913", venue: .cow, sell: xrp, buy: "rlusd", remaining: 5_000_000, minimum: 8_000_000,
                               minutesAgo: nil, chain: .xrpl)
        let match = Self.newest([offer], amount: 5_000_000, minimum: 8_000_000, chain: .xrpl, sell: xrp, buy: "RLUSD")
        #expect(match == LimitEqualOrder.Match(createdAt: nil) && match?.minutes(now: Self.now) == nil)
        // Outro preco (o minimo 5% acima): outra ordem.
        #expect(Self.newest([offer], amount: 5_000_000, minimum: 8_400_000, chain: .xrpl, sell: xrp, buy: "RLUSD") == nil)
        // Uma igual com data dentro da janela vence a sem data (a revisao diz ha quantos minutos).
        let dated = Self.order(id: "0x02", minutesAgo: 4), undated = Self.order(id: "0x03", minutesAgo: nil)
        #expect(Self.newest([undated, dated]) == LimitEqualOrder.Match(createdAt: dated.createdAt))
        // A com data fora da janela nao conta; a sem data ao lado dela sim.
        #expect(Self.newest([Self.order(minutesAgo: 90), undated]) == LimitEqualOrder.Match(createdAt: nil))
        #expect(Self.newest([Self.order(minutesAgo: 90)]) == nil)
    }

    @Test("Parcialmente executada: compara a ordem como foi criada (o total com o minimo inteiro)")
    func partiallyFilled() {
        let partial = Self.order(total: 1_000_000, remaining: 400_000, minimum: 1_200, totalMinimum: 3_000)
        #expect(Self.newest([partial]) != nil)
        // Sem o minimo inteiro: o que falta com o minimo do que falta, e a ordem nova do valor inteiro nao e igual.
        let unknown = Self.order(total: 1_000_000, remaining: 400_000, minimum: 1_200)
        #expect(Self.newest([unknown]) == nil)
        #expect(Self.newest([unknown], amount: 400_000, minimum: 1_200) != nil)
    }
}
