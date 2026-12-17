@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// Os livros de um par antes de qualquer assinatura (pedido do dono em 08/12/2026: a ordem de compra do KISHU so falhava
/// depois de ele assinar e pagar as autorizacoes, porque a CoW nao negocia o token e o app so descobria no envio).
@Suite("Ordem limite: a recusa da CoW e a taxa na transferencia chegam antes de qualquer assinatura", .oneInchOn)
struct LimitPairSupportTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests

    static let cowOnly = SendEngineError.message("A CoW não negocia este token. Use a troca imediata.")
    static let oneInchCan = SendEngineError.message("A CoW não negocia este token. A ordem pode ir só pela 1inch.")
    static let transferFee = SendEngineError.message("Este token cobra taxa em cada transferência. A CoW e a 1inch não executam ordem limite de compra dele. Para comprar, use a troca imediata.")

    static func setup(_ answer: CoWPairSupport) async throws -> (EVMTradeEngine, FakeCoW, FakeTradeChain, EVMFixtureTransport) {
        let cow = FakeCoW()
        await cow.setPairAnswer(answer)
        let state = FakeTradeChain()
        let transport = try H.baseTransport()
        return (E.engine(state: state, cow: cow, oneInch: FakeOneInch(), transport: transport), cow, state, transport)
    }

    @Test("A CoW recusa o token: \"So CoW\" e \"Nas duas\" param antes de ler o dono e de assinar; o erro diz o que fazer", arguments: [
        "UnsupportedToken", "UnsupportedBuyTokenDestination", "UnsupportedSellTokenSource", "TransferSimulationFailed",
    ])
    func cowRefuses(type: String) async throws {
        let (engine, cow, state, transport) = try await Self.setup(.unsupported(type))
        // As duas sondas respondem "chega inteiro": a resposta e guardada (a sonda sem resposta nao e, 15/12/2026).
        await state.setTaxed(try EVMAddress("0x4200000000000000000000000000000000000006"), false)
        await state.setTaxed(F.usdcToken.contract, false)
        await #expect(throws: Self.oneInchCan) { _ = try await engine.planLimitOrder(E.request(.cow)) }
        await #expect(throws: Self.oneInchCan) { _ = try await engine.planLimitOrder(E.request(.both)) }
        // Nada do dono foi lido, nada foi enviado, e a CoW so recebeu a pergunta, uma vez (a segunda saiu da memoria).
        #expect(await cow.submitted.isEmpty)
        #expect(await cow.registered.isEmpty)
        #expect(transport.calls("eth_sendRawTransaction").isEmpty)
        #expect(await state.reads.isEmpty)
        let questions = await cow.pairQuestions
        #expect(questions.count == 1)
        // A pergunta vai com um endereco sorteado, nunca com o do dono.
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)
        #expect(questions[0].from != owner && !questions[0].from.isZero)
        // E com UMA unidade do vendido, nunca com o valor digitado (08/12/2026).
        #expect(questions[0].sell == F.usdcToken.contract && questions[0].amount == BigUInt(1_000_000))
        #expect(await engine.limitOrderSupport(sell: F.usdc, buy: E.weth, amountIn: F.amount) == .cowRefuses)
        // So na 1inch, a ordem segue.
        let plan = try await engine.planLimitOrder(E.request(.oneInch))
        #expect(plan.review.kind == .limitOrder)
    }

    @Test("A compra da moeda nativa, onde a 1inch nao entra: o erro nao sugere a 1inch")
    func cowRefusesWithoutOneInch() async throws {
        let (engine, _, _, _) = try await Self.setup(.unsupported("UnsupportedToken"))
        await #expect(throws: Self.cowOnly) { _ = try await engine.planLimitOrder(EVMLimitOrderTests.request()) }
    }

    @Test("A CoW recusa e o token COMPRADO cobra taxa na transferencia: nenhum livro, nem so a 1inch")
    func boughtTokenChargesTransferFee() async throws {
        let (engine, _, state, transport) = try await Self.setup(.unsupported("UnsupportedToken"))
        let weth = try EVMAddress("0x4200000000000000000000000000000000000006")
        await state.setTaxed(weth, true)
        #expect(await engine.limitOrderSupport(sell: F.usdc, buy: E.weth, amountIn: nil) == .transferFee)
        for venue in LimitOrderVenue.allCases {
            await #expect(throws: Self.transferFee) { _ = try await engine.planLimitOrder(E.request(venue)) }
        }
        #expect(transport.calls("eth_sendRawTransaction").isEmpty)
        #expect(LimitOrderVenue.options(chain: .base, sell: F.usdc, buy: E.weth, cold: false, support: .transferFee).isEmpty)
    }

    @Test("A CoW recusa e o token VENDIDO cobra taxa na transferencia: a CoW sai, a 1inch fica, com o aviso de que executa quando o preco cobrir a taxa")
    func soldTokenChargesTransferFee() async throws {
        let (engine, _, state, _) = try await Self.setup(.unsupported("UnsupportedToken"))
        await state.setTaxed(F.usdcToken.contract, true)
        #expect(await engine.limitOrderSupport(sell: F.usdc, buy: E.weth, amountIn: F.amount) == .transferFeeOnSell)
        await #expect(throws: SendEngineError.message("Este token cobra taxa em cada transferência, então a ordem vai só pela 1inch. Ela executa quando o preço passar um pouco do seu, o bastante para cobrir essa taxa.")) {
            _ = try await engine.planLimitOrder(E.request(.both))
        }
        _ = try await engine.planLimitOrder(E.request(.oneInch))
        // O comprado e sondado primeiro; sem taxa nele, o vendido.
        #expect(await state.transferProbes.count == 2)
    }

    @Test("Na duvida (a sonda sem resposta) com o comprado da lista, so o que e certo: a CoW recusa, e \"So 1inch\" continua")
    func probeWithoutAnswer() async throws {
        let (engine, cow, state, _) = try await Self.setup(.unsupported("UnsupportedToken"))
        #expect(await engine.limitOrderSupport(sell: F.usdc, buy: E.weth, amountIn: F.amount) == .cowRefuses)
        #expect(await !state.transferProbes.isEmpty)
        // Sem resposta nao e guardado (15/12/2026): a proxima pergunta vai a CoW e mede de novo.
        let probes = await state.transferProbes.count
        #expect(await engine.limitOrderSupport(sell: F.usdc, buy: E.weth, amountIn: F.amount) == .cowRefuses)
        #expect(await state.transferProbes.count == probes * 2)
        #expect(await cow.pairQuestions.count == 2)
        // A sonda diz que chega inteiro: o mesmo.
        let (other, _, clean, _) = try await Self.setup(.unsupported("TransferSimulationFailed"))
        await clean.setTaxed(try EVMAddress("0x4200000000000000000000000000000000000006"), false)
        #expect(await other.limitOrderSupport(sell: F.usdc, buy: E.weth, amountIn: F.amount) == .cowRefuses)
    }

    @Test("A CoW negocia, ou nao respondeu: nada muda, a sonda nem roda, e a falha de rede nao bloqueia")
    func supportedOrUnknown() async throws {
        for answer in [CoWPairSupport.supported, .unknown] {
            let (engine, cow, state, _) = try await Self.setup(answer)
            #expect(await engine.limitOrderSupport(sell: F.usdc, buy: E.weth, amountIn: F.amount) == .open)
            let plan = try await engine.planLimitOrder(E.request(.both))
            #expect(plan.review.kind == .limitOrder)
            #expect(await state.transferProbes.isEmpty)
            // "Negocia" fica guardado por alguns minutos; "sem resposta" e perguntado de novo.
            #expect(await cow.pairQuestions.count == (answer == .supported ? 1 : 2))
        }
    }

    @Test("Com ou sem valor digitado, a pergunta vai com uma unidade do vendido")
    func screenAsksWithoutAmount() async throws {
        for typed in [nil, F.amount, BigUInt(123_456_789)] {
            let (engine, cow, _, _) = try await Self.setup(.supported)
            _ = await engine.limitOrderSupport(sell: F.usdc, buy: E.weth, amountIn: typed)
            #expect(await cow.pairQuestions.first?.amount == BigUInt(1_000_000))
        }
    }

    @Test("Editar e Renovar, antes de cancelar a antiga: a CoW sem resposta nao vira \"aberto\"; com resposta, o mesmo de sempre")
    func answeredOnlyBeforeCancelling() async throws {
        let (silent, _, _, _) = try await Self.setup(.unknown)
        #expect(await silent.limitOrderSupportIfAnswered(sell: F.usdc, buy: E.weth) == nil)
        // A tela do formulario continua sem bloquear por falta de resposta.
        #expect(await silent.limitOrderSupport(sell: F.usdc, buy: E.weth, amountIn: F.amount) == .open)
        let (open, _, _, _) = try await Self.setup(.supported)
        #expect(await open.limitOrderSupportIfAnswered(sell: F.usdc, buy: E.weth) == .open)
        let (refused, _, _, _) = try await Self.setup(.unsupported("UnsupportedToken"))
        #expect(await refused.limitOrderSupportIfAnswered(sell: F.usdc, buy: E.weth) == .cowRefuses)
        #expect(LimitOrderPairSupport.unanswered == "Não deu para conferir com a CoW agora. Tente de novo.")
    }

    // MARK: A ordem guardada que a CoW recusou de vez

    static func kept(remaining: BigUInt = F.amount) throws -> OpenOrder {
        let uid = try LimitRenewalOneInchTests.cowUID(validTo: UInt32(Date().addingTimeInterval(86_400).timeIntervalSince1970))
        return OpenOrder(id: Hex.encode(uid, prefix: true), chain: .base, sellAssetID: F.usdc.id, buyAssetID: E.weth.id, remainingSell: remaining,
                         minimumBuy: E.minimumOut, expiresAt: Date().addingTimeInterval(86_400), sources: 0, cancellations: [.onchain],
                         totalSell: remaining)
    }

    static func keptEngine(_ pair: CoWPairSupport, absent: [Bool?]) async throws -> (EVMTradeEngine, FakeCoW) {
        let cow = FakeCoW()
        await cow.setPairAnswer(pair)
        await cow.setAbsent(absent)
        let reader = EVMReader(transport: try H.baseTransport(), rpc: [Chain.base.id: testProviders("a", "b", "c")], history: [:],
                               privateRelays: testProviders("relay1", "relay2"))
        var services = EVMTradeServices(
            aggregator: TradeAggregator(sources: []), chainState: FakeTradeChain(), reader: reader, cow: cow, prices: FakeOracle(prices: nil),
            pendingOrders: EVMPendingLimitOrders(), confirmation: EVMConfirmationPolicy(interval: .milliseconds(1), attempts: 3)
        )
        services.absentRecheck = .milliseconds(1)
        return (EVMTradeEngine(chain: .base, services: services)!, cow)
    }

    @Test("Guardada recusada de vez: a CoW nao negocia o token E o livro nao tem a ordem em duas consultas; qualquer duvida, continua presa")
    func keptOrderRefusedForGood() async throws {
        let order = try Self.kept()
        let refused = CoWPairSupport.unsupported("UnsupportedToken")
        let (sure, cow) = try await Self.keptEngine(refused, absent: [true])
        #expect(await sure.bookRefusesForGood(order))
        #expect(await cow.absentQuestions == 2)
        // A pergunta do par vai com endereco sorteado, o par da ordem e uma unidade do vendido (nunca o valor da ordem).
        let question = try #require(await cow.pairQuestions.first)
        #expect(question.sell == F.usdcToken.contract && question.amount == BigUInt(1_000_000))
        #expect(question.from != (try EVMAddress(EVMTestAccounts.testAccount(on: .base).address)))

        // A CoW negocia o token (a recusa foi por outro motivo), ou nao respondeu: continua presa, e o livro nem e consultado.
        // O mesmo com as recusas que nao sao a lista de bloqueio dela (M4, 08/12/2026): elas mudam de uma hora para outra.
        for pair in [CoWPairSupport.supported, .unknown, .unsupported("UnsupportedBuyTokenDestination"),
                     .unsupported("UnsupportedSellTokenSource"), .unsupported("TransferSimulationFailed")] {
            let (engine, other) = try await Self.keptEngine(pair, absent: [true])
            #expect(await !engine.bookRefusesForGood(order))
            #expect(await other.absentQuestions == 0)
        }
        // O livro tem a ordem, nao respondeu, ou so nao tinha na primeira consulta: continua presa.
        for absent in [[false], [nil], [true, false], [true, nil], []] as [[Bool?]] {
            let (engine, _) = try await Self.keptEngine(refused, absent: absent)
            #expect(await !engine.bookRefusesForGood(order), "\(absent)")
        }
        // So a guardada (nenhuma fonte a lista) passa por aqui: a ordem que o livro lista nunca e "recusada".
        let listed = OpenOrder(id: order.id, chain: .base, sellAssetID: order.sellAssetID, buyAssetID: order.buyAssetID, remainingSell: F.amount,
                               minimumBuy: E.minimumOut, expiresAt: order.expiresAt, sources: 1, cancellations: [.onchain], totalSell: F.amount)
        #expect(await !sure.bookRefusesForGood(listed))
    }

    @Test("O preso em ordens: a recusada de vez nao conta; a sem confirmacao e a aberta contam; ela continua na lista com o cancelamento na cadeia")
    func lockedSkipsRefused() throws {
        var refused = try Self.kept(remaining: 60_000_000)
        refused.refusedByBook = true
        let unsure = try Self.kept(remaining: 50_000_000)
        let open = OpenOrder(id: "0x01", chain: .base, sellAssetID: F.usdc.id, buyAssetID: E.weth.id, remainingSell: 7_000_000, minimumBuy: 1,
                             expiresAt: nil, sources: 2, cancellations: [.offchain, .onchain], totalSell: 7_000_000)
        #expect(SignedOrders.locked([refused, unsure, open], assetID: F.usdc.id.uppercased(), chainID: Chain.base.id) == BigUInt(57_000_000))
        #expect(SignedOrders.locked([refused], assetID: F.usdc.id, chainID: Chain.base.id).isZero)
        #expect(SignedOrders.locked([unsure], assetID: F.usdc.id, chainID: Chain.ethereum.id).isZero)
        #expect(refused.cancellations == [.onchain])
        #expect(SignedOrders.keptLabel(refused) == "Recusada pela CoW" && SignedOrders.keptLabel(unsure) == "Sem confirmação da CoW")
        // Sem garantia de que nao executa (M4, 08/12/2026): o que a CoW respondeu, ate quando a assinatura vale, e as duas saidas.
        let note = SignedOrders.keptNote(refused)
        #expect(note.hasPrefix("A CoW respondeu que não aceitou esta ordem. A assinatura vale até "))
        #expect(note.hasSuffix(", e a ordem pode executar pelo preço assinado se a CoW voltar a aceitar. Cancelar na cadeia impede isso. A autorização fica no valor exato e é refeita na próxima ordem deste token."))
        #expect(!note.contains("retirar") && !SignedOrders.refusedNote.contains("retirar"))
        for text in [note, SignedOrders.refusedNote] {
            #expect(!text.contains("não vai executar") && !text.contains("—") && !text.contains("–"))
        }
        #expect(SignedOrders.keptNote(unsure).hasPrefix("A CoW disse que recusou esta ordem, ou não respondeu com certeza."))
    }

    // MARK: M4, a espera dita antes

    @Test("A espera do Editar e do Renovar todas (regra de 16/12/2026): um bloco em qualquer rede, ate uns 2 minutos; fora da EVM, nada")
    func waitNotice() {
        let head = "A ordem antiga é cancelada e a nova só é criada depois de a rede confirmar o cancelamento. "
        let tail = " Nesse tempo não há ordem no mercado. Deixe o app aberto."
        #expect(CancellationWait.notice(chains: [.ethereum]) == head + "Na Ethereum leva até uns 2 minutos." + tail)
        #expect(CancellationWait.notice(chains: [.arbitrum, .arbitrum]) == head + "Na \(Chain.arbitrum.name) leva até uns 2 minutos." + tail)
        #expect(CancellationWait.notice(chains: [.ethereum, .base, .polygon]) == head + "Leva até uns 2 minutos." + tail)
        #expect(CancellationWait.notice(chains: []) == nil)
        #expect(CancellationWait.notice(chains: [.xrpl]) == nil)
        #expect(CancellationWait.waitingText(chain: .ethereum)
                == "Esperando a rede confirmar o cancelamento da ordem antiga. Leva até uns 2 minutos. Deixe o app aberto.")
        for chain in [Chain.ethereum, .arbitrum, .base, .polygon, .bnb, .linea] {
            #expect(OneInchFinality.waitMinutes(chain).low == nil && OneInchFinality.waitMinutes(chain).high == 2)
        }
        // F6: nenhum texto da quente promete mais o cancelamento "definitivo" / "de vez".
        for text in [CancellationWait.cowNotFinal, CancellationWait.cowWaitingFinal, CancellationWait.oneInchNotFinal,
                     CancellationWait.oneInchWaitingFinal, CancellationWait.waitingText(chain: .base),
                     CancellationWait.notice(chains: [.base, .ethereum]) ?? ""] {
            #expect(!text.contains("definitivo") && !text.contains("de vez"))
        }
    }

    @Test("F6: a Escalibur Cold continua com a espera do bloco definitivo (a politica de antes), no texto e na prova")
    func coldKeepsFinality() {
        let strictHead = "A ordem antiga é cancelada e a nova só é criada depois de a rede confirmar o cancelamento de vez. "
        let tail = " Nesse tempo não há ordem no mercado. Deixe o app aberto."
        #expect(CancellationWait.notice(chains: [.ethereum], strict: true) == strictHead + "Na Ethereum leva de 6 a 13 minutos." + tail)
        #expect(CancellationWait.notice(chains: [.base], strict: true) == strictHead + "Na Base leva até uns 20 minutos." + tail)
        #expect(CancellationWait.waitingText(chain: .ethereum, strict: true)
                == "Esperando o cancelamento da ordem antiga ficar definitivo na rede. Leva de 6 a 13 minutos. Deixe o app aberto.")
        #expect(OneInchFinality.finalPolicy(.ethereum).tag == "safe" && OneInchFinality.finalPolicy(.ethereum).confirmations == 64)
        #expect(OneInchFinality.finalPolicy(.base).tag == "safe" && OneInchFinality.finalPolicy(.base).confirmations == 600)
        #expect(OneInchFinality.finalPolicy(.polygon).tag == "finalized" && OneInchFinality.finalPolicy(.polygon).confirmations == 256)
        #expect(OneInchFinality.finalPolicy(.linea).tag == nil && OneInchFinality.finalPolicy(.linea).confirmations == 300)
        #expect(CancellationWait.cowNotFinalStrict.contains("definitivo"))
    }

    // MARK: S2, o registro que a rede nunca responde

    @Test("Refazer quando vencer: o registro que a CoW nunca devolve sai 30 dias depois do prazo, pela hora da rede; antes disso, fica")
    func unanswerableRecordRetires() async throws {
        let expiry = Date().addingTimeInterval(-10 * 86_400)
        let uid = try LimitRenewalOneInchTests.cowUID(validTo: UInt32(expiry.timeIntervalSince1970))
        let record = LimitRenewalOneInchTests.record(nil, orderID: Hex.encode(uid, prefix: true), expiresAt: expiry)
        let state = FakeTradeChain()
        // A CoW de mentira nao conhece a ordem: `order` falha sempre.
        let engine = E.engine(state: state, cow: FakeCoW(), oneInch: FakeOneInch(), transport: try H.baseTransport())
        let account = try EVMTestAccounts.testAccount(on: .base)
        // 10 dias depois do prazo: fica.
        #expect(await engine.renewalLeft(record, account: account) == .unknown)
        // A hora da rede 29 dias depois: fica. 30 dias e um minuto: sai, sem pergunta.
        await state.setBlockTime(UInt64(expiry.addingTimeInterval(29 * 86_400).timeIntervalSince1970))
        #expect(await engine.renewalLeft(record, account: account) == .unknown)
        await state.setBlockTime(UInt64(expiry.addingTimeInterval(LimitRenewal.retirement + 60).timeIntervalSince1970))
        #expect(await engine.renewalLeft(record, account: account) == .done(executed: false))
        // O relogio do aparelho nao decide: so a hora da rede.
        #expect(await engine.renewalLeft(record, account: account, now: expiry.addingTimeInterval(-86_400)) == .done(executed: false))
    }

    @Test("O registro que a rede responde nunca e aposentado pelo tempo: a pergunta de refazer continua")
    func answeredRecordKeepsAsking() async throws {
        let expiry = Date().addingTimeInterval(-40 * 86_400)
        let past = UInt32(expiry.timeIntervalSince1970)
        let uid = try LimitRenewalOneInchTests.cowUID(validTo: past)
        let cow = FakeCoW()
        await cow.setStatus(try LimitRenewalOneInchTests.cowStatus(uid: uid, validTo: past))
        let engine = E.engine(cow: cow, oneInch: FakeOneInch(), transport: try H.baseTransport())
        let record = LimitRenewalOneInchTests.record(nil, orderID: Hex.encode(uid, prefix: true), expiresAt: expiry)
        #expect(await engine.renewalLeft(record, account: try EVMTestAccounts.testAccount(on: .base)) == .redo(remaining: F.amount, filledFraction: 0))
    }
}
