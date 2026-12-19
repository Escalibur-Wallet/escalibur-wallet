import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// A revisao das correcoes de troca, ordem limite e ponte (08/12/2026): a folga da troca, a faixa do gas com dois
/// operadores, a recotacao da ponte, os livros de um par e a sonda da taxa na transferencia.
@Suite("Revisao de 08/12: folga da troca, gas com dois operadores, recotacao da ponte, livros do par")
struct ReviewLot0812Tests {
    typealias S = TradeTestSupport
    typealias B = BridgePlannerTests

    // MARK: M5, a folga sobre o minimo mostrado

    static func intent(slippageBps: UInt32, shown: BigUInt?) throws -> TradeIntent {
        var intent = try TradeIntent(owner: S.owner, sell: .native(.base), buy: .token(S.baseUSDC), amountIn: 1_000_000, slippageBps: slippageBps)
        intent.shownMinimumOut = shown
        return intent
    }

    @Test("O piso da folga: o maior entre 5 bps e um quarto da tolerancia do dono")
    func roomFloor() throws {
        #expect(try Self.intent(slippageBps: 10, shown: nil).shownRoomFloorE8 == 50_000)
        #expect(try Self.intent(slippageBps: 20, shown: nil).shownRoomFloorE8 == 50_000)
        #expect(try Self.intent(slippageBps: 50, shown: nil).shownRoomFloorE8 == 125_000)
        #expect(try Self.intent(slippageBps: 115, shown: nil).shownRoomFloorE8 == 287_500)
    }

    @Test("Com o minimo mostrado valendo e a recotacao um fio acima dele, o plano nao sai; com folga, ou com o minimo da tolerancia valendo, sai")
    func roomOverShownMinimum() throws {
        let expected = BigUInt(1_000_000)
        // Tolerancia de 1%: o minimo da tolerancia e 990.000; o piso e 25 bps (2.500).
        #expect(try Self.intent(slippageBps: 100, shown: nil).shownMinimumLeavesRoom(forExpected: expected))
        // Mostrado abaixo do da tolerancia: vale o da tolerancia, folga inteira.
        #expect(try Self.intent(slippageBps: 100, shown: 980_000).shownMinimumLeavesRoom(forExpected: expected))
        // Mostrado valendo, com folga de 30 bps: passa. De exatos 25 bps: passa. De 24,99: nao.
        #expect(try Self.intent(slippageBps: 100, shown: 997_000).shownMinimumLeavesRoom(forExpected: expected))
        #expect(try Self.intent(slippageBps: 100, shown: 997_500).shownMinimumLeavesRoom(forExpected: expected))
        #expect(try !Self.intent(slippageBps: 100, shown: 997_501).shownMinimumLeavesRoom(forExpected: expected))
        // Um fio acima, igual e abaixo do mostrado: nao.
        #expect(try !Self.intent(slippageBps: 100, shown: 999_999).shownMinimumLeavesRoom(forExpected: expected))
        #expect(try !Self.intent(slippageBps: 100, shown: 1_000_000).shownMinimumLeavesRoom(forExpected: expected))
        #expect(try !Self.intent(slippageBps: 100, shown: 1_000_001).shownMinimumLeavesRoom(forExpected: expected))
        // Tolerancia pequena (0,1%): o piso e 5 bps.
        #expect(try Self.intent(slippageBps: 10, shown: 999_500).shownMinimumLeavesRoom(forExpected: expected))
        #expect(try !Self.intent(slippageBps: 10, shown: 999_501).shownMinimumLeavesRoom(forExpected: expected))
    }

    // MARK: S1, o gas com dois operadores

    @Test("Gas da simulacao: com exatamente dois operadores, a maior ate 35% de diferenca; com tres ou mais, os 20% de sempre")
    func gasBand() {
        #expect(TradeGasAgreement.agreed([100_000, 120_000]) == 120_000)
        #expect(TradeGasAgreement.agreed([100_000, 120_001]) == nil)
        #expect(TradeGasAgreement.agreed([100_000, 130_000], operators: 3) == nil)
        #expect(TradeGasAgreement.agreed([100_000, 130_000], operators: 4) == nil)
        #expect(TradeGasAgreement.agreed([100_000, 130_000], operators: 2) == 130_000)
        #expect(TradeGasAgreement.agreed([100_000, 135_000], operators: 2) == 135_000)
        #expect(TradeGasAgreement.agreed([100_000, 135_001], operators: 2) == nil)
        // Quem diz pouco nunca baixa o limite: vale a maior.
        #expect(TradeGasAgreement.agreed([135_000, 100_000], operators: 2) == 135_000)
        #expect(TradeGasAgreement.agreed([100_000], operators: 2) == nil)
        #expect(TradeSimulationCheck.agreedGas([100_000, 130_000]) == nil)
        #expect(TradeSimulationCheck.agreedGas([100_000, 130_000], operators: 2) == 130_000)
    }

    // MARK: M1, a recotacao da ponte

    static func across(output: BigUInt) throws -> ValidatedBridgeQuote {
        let intent = try B.usdcIntent(1_000_000_000, from: .base, to: .bnb)
        return try BridgeValidator.across(intent, quote: B.acrossQuote(intent, output: output), usdPrice: nil, now: B.now)
    }

    /// 1.000 USDC da Base (6 casas) para a BNB (18 casas): o que chega, em unidades de la.
    static func output(_ usdc: String) -> BigUInt { BigUInt(decimal: usdc)! * BigUInt.power(of: 10, 12) }

    @Test("Across: a queda de poeira sai com o valor que a tela mostrou; ate 5 bps, a cotacao nova em destaque; abaixo, \"A cotacao mudou\"")
    func bridgeRequote() throws {
        let shown = Self.output("999000000") + BigUInt(777)
        // Igual ou melhor: vale a recotacao.
        guard case .same(let same) = BridgeRequote.settle(try Self.across(output: shown + 5), shownMinimum: shown) else { Issue.record("igual"); return }
        #expect(same.minimumReceived == shown + 5)
        guard case .same = BridgeRequote.settle(try Self.across(output: shown), shownMinimum: nil) else { Issue.record("sem minimo"); return }

        // Alguns wei abaixo: o deposito sai com exatamente o mostrado, e a taxa do dono cai o mesmo fio.
        let fresh = try Self.across(output: shown - 700)
        guard case .pinned(let pinned) = BridgeRequote.settle(fresh, shownMinimum: shown) else { Issue.record("poeira"); return }
        #expect(pinned.minimumReceived == shown && pinned.expectedReceived == shown)
        guard case .across(let transfer) = pinned.call, case .across(let original) = fresh.call else { Issue.record("rota"); return }
        #expect(transfer.outputAmount == shown && transfer.inputAmount == original.inputAmount)
        #expect(transfer.fillDeadline == original.fillDeadline && transfer.quoteTimestamp == original.quoteTimestamp)
        #expect(transfer.recipient == original.recipient && transfer.exclusiveRelayer == nil)
        #expect(pinned.data == (try AcrossCalldata.encode(transfer)) && pinned.data != fresh.data)
        #expect(pinned.bridgeFee <= fresh.bridgeFee && pinned.to == fresh.to && pinned.spender == fresh.spender)
        #expect(pinned.callMatchesRoute)
        // O limite da poeira: 0,001% do mostrado.
        let dust = shown * BigUInt(BridgeRequote.pinPartsPerMillion) / BigUInt(1_000_000)
        guard case .pinned = BridgeRequote.settle(try Self.across(output: shown - dust), shownMinimum: shown) else { Issue.record("poeira no limite"); return }

        // Acima da poeira e ate 5 bps: a cotacao nova, com o mostrado guardado para o destaque.
        let lowerQuote = try Self.across(output: shown - dust - 1)
        let lower = BridgeRequote.settle(lowerQuote, shownMinimum: shown)
        guard case .lower(let kept, let from) = lower else { Issue.record("faixa"); return }
        #expect(kept.minimumReceived == shown - dust - 1 && from == shown && kept.data == lowerQuote.data)
        #expect(lower.loweredFrom == shown && lower.quote?.minimumReceived == kept.minimumReceived)
        let band = shown * BigUInt(BridgeRequote.bandBps) / BigUInt(10_000)
        guard case .lower = BridgeRequote.settle(try Self.across(output: shown - band), shownMinimum: shown) else { Issue.record("faixa no limite"); return }

        // Fora da faixa: recusa, como antes.
        let changed = BridgeRequote.settle(try Self.across(output: shown - band - 1), shownMinimum: shown)
        guard case .changed = changed else { Issue.record("fora"); return }
        #expect(changed.quote == nil)
    }

    @Test("CCTP: um wei a menos fica na faixa (19/12/2026, a taxa da Circle que sobe um fio); muito a menos recusa")
    func bridgeRequoteCCTP() throws {
        let quote = try B.cctpQuote()
        guard case .same = BridgeRequote.settle(quote, shownMinimum: quote.minimumReceived) else { Issue.record("igual"); return }
        guard case .lower = BridgeRequote.settle(quote, shownMinimum: quote.minimumReceived + 1) else { Issue.record("um wei"); return }
        guard case .changed = BridgeRequote.settle(quote, shownMinimum: quote.intent.amount) else { Issue.record("tudo"); return }
    }

    @Test("Fixar o valor nunca sobe a taxa nem passa do que sai; outra rota nao fixa")
    func bridgePin() throws {
        let fresh = try Self.across(output: Self.output("999000000"))
        #expect(throws: BridgeRefusal.self) { try fresh.pinningAcrossOutput(Self.output("998000000")) }
        #expect(throws: BridgeRefusal.self) { try fresh.pinningAcrossOutput(Self.output("1000000001")) }
        #expect(throws: BridgeRefusal.self) { try B.cctpQuote().pinningAcrossOutput(1) }
        let pinned = try fresh.pinningAcrossOutput(Self.output("999000001"))
        #expect(pinned.bridgeFee == fresh.bridgeFee - 1)
    }

    // MARK: M3, os livros de um par

    static let usdc = LimitOrderVenueDefaultTests.usdc
    static let weth = LimitOrderVenueDefaultTests.weth

    @Test("Os livros de um par: a CoW que nao negocia sai, com \"Nas duas\"; o comprado com taxa na transferencia nao tem livro", .oneInchOn)
    func venueOptions() {
        func options(_ support: LimitOrderPairSupport, cold: Bool = false, editing: Bool = false, buy: Asset = Self.weth) -> [LimitOrderVenue] {
            LimitOrderVenue.options(chain: .base, sell: Self.usdc, buy: buy, cold: cold, editing: editing, support: support)
        }
        #expect(options(.open) == [.both, .oneInch, .cow])
        #expect(options(.cowRefuses) == [.oneInch])
        #expect(options(.transferFeeOnSell) == [.oneInch])
        #expect(options(.transferFee).isEmpty)
        // Onde a 1inch nao entra (a fria, a edicao, a compra da nativa), nao sobra livro.
        #expect(options(.cowRefuses, cold: true).isEmpty)
        #expect(options(.cowRefuses, editing: true).isEmpty)
        #expect(options(.cowRefuses, buy: .native(.base)).isEmpty)
        #expect(options(.open, cold: true) == [.cow])
        // O livro efetivo deixa de ser "Nas duas" e "So CoW" para o par que a CoW nao negocia.
        func effective(_ chosen: LimitOrderVenue, _ support: LimitOrderPairSupport) -> LimitOrderVenue {
            LimitOrderVenue.effective(chosen, chain: .base, sell: Self.usdc, buy: Self.weth, cold: false, support: support)
        }
        #expect(effective(.both, .open) == .both)
        #expect(effective(.both, .cowRefuses) == .oneInch)
        #expect(effective(.cow, .cowRefuses) == .oneInch)
        #expect(effective(.oneInch, .transferFeeOnSell) == .oneInch)
    }

    @Test("O aviso diz so o que e certo, sem travessao")
    func supportNotice() {
        #expect(LimitOrderPairSupport.open.notice(oneInchOffered: true) == nil)
        #expect(LimitOrderPairSupport.cowRefuses.notice(oneInchOffered: true) == "A CoW não negocia este token. A ordem pode ir só pela 1inch.")
        #expect(LimitOrderPairSupport.cowRefuses.notice(oneInchOffered: false) == "A CoW não negocia este token. Use a troca imediata.")
        #expect(LimitOrderPairSupport.transferFee.notice(oneInchOffered: true)
                == "Este token cobra taxa em cada transferência. A CoW e a 1inch não executam ordem limite de compra dele. Para comprar, use a troca imediata.")
        #expect(LimitOrderPairSupport.transferFee.notice(oneInchOffered: false) == LimitOrderPairSupport.transferFee.notice(oneInchOffered: true))
        #expect(LimitOrderPairSupport.transferFeeOnSell.notice(oneInchOffered: true)
                == "Este token cobra taxa em cada transferência, então a ordem vai só pela 1inch. Ela executa quando o preço passar um pouco do seu, o bastante para cobrir essa taxa.")
        #expect(LimitOrderPairSupport.transferFeeOnSell.notice(oneInchOffered: false)
                == "Este token cobra taxa em cada transferência. A CoW não negocia com ele. Use a troca imediata.")
        for support in [LimitOrderPairSupport.cowRefuses, .transferFee, .transferFeeOnSell] {
            for offered in [true, false] { #expect(support.notice(oneInchOffered: offered)?.contains("\u{2014}") == false) }
        }
    }

    @Test("So o aviso da taxa no token vendido, com a 1inch oferecida, vai em cautela; o resto segue em falha")
    func supportNoticeCaution() {
        #expect(LimitOrderPairSupport.transferFeeOnSell.noticeIsCaution(oneInchOffered: true))
        #expect(!LimitOrderPairSupport.transferFeeOnSell.noticeIsCaution(oneInchOffered: false))
        for support in [LimitOrderPairSupport.open, .cowRefuses, .transferFee] {
            for offered in [true, false] { #expect(!support.noticeIsCaution(oneInchOffered: offered)) }
        }
        // A cautela nao muda o que a ordem aceita: com o token vendido taxado, a 1inch continua a unica opcao.
        #expect(LimitOrderVenue.options(chain: .base, sell: Self.usdc, buy: Self.weth, cold: false, support: .transferFeeOnSell) == [.oneInch])
    }

    // MARK: A sonda da taxa na transferencia

    static func word(_ value: BigUInt) -> [UInt8] { S.word(value) }

    static func probe(arrived: BigUInt, received: BigUInt?, amount: BigUInt = 4_000_000, before: BigUInt = 500, failing: Int? = nil) -> TradeSimulation {
        func call(_ index: Int, _ data: [UInt8] = []) -> TradeSimulatedCall {
            TradeSimulatedCall(success: index != failing && !(index >= 5 && received == nil), gasUsed: 30_000, logs: [], returnData: data)
        }
        return TradeSimulation(source: "a", calls: [
            call(0, word(before)), call(1, word(0)), call(2), call(3), call(4, word(before + arrived)), call(5),
            call(6, word(received ?? 0)),
        ])
    }

    @Test("A sonda: o que chega a FeeTaker e ao dono contra o que foi enviado; chamada que falha, nada e afirmado")
    func transferFeeProbe() {
        let amount = BigUInt(4_000_000)
        // Chega inteiro nos dois saltos.
        #expect(TransferFeeProbe.losesAmount(Self.probe(arrived: 2_000_000, received: 1_000_000), amount: amount) == false)
        // O KISHU: 98% chegam a FeeTaker.
        #expect(TransferFeeProbe.losesAmount(Self.probe(arrived: 1_960_000, received: 980_000), amount: amount) == true)
        // A perda na entrada basta, mesmo com o repasse revertendo.
        #expect(TransferFeeProbe.losesAmount(Self.probe(arrived: 1_960_000, received: nil), amount: amount) == true)
        // Taxa so na saida da FeeTaker: o dono receberia menos.
        #expect(TransferFeeProbe.losesAmount(Self.probe(arrived: 2_000_000, received: 950_000), amount: amount) == true)
        // Um wei de arredondamento nao e taxa.
        #expect(TransferFeeProbe.losesAmount(Self.probe(arrived: 1_999_999, received: 999_999), amount: amount) == false)
        // Chegou inteiro, e o repasse falhou por outro motivo: nada e afirmado.
        #expect(TransferFeeProbe.losesAmount(Self.probe(arrived: 2_000_000, received: nil), amount: amount) == nil)
        // A transferencia do detentor falhou (limite do token, bloqueio): nada e afirmado.
        #expect(TransferFeeProbe.losesAmount(Self.probe(arrived: 2_000_000, received: 1_000_000, failing: 2), amount: amount) == nil)
        #expect(TransferFeeProbe.losesAmount(TradeSimulation(source: "a", calls: []), amount: amount) == nil)
    }

    @Test("As chamadas da sonda: so `balanceOf` e `transfer` do proprio token, com os enderecos dados")
    func transferFeeProbeCalls() {
        let token = S.baseUSDC.contract
        let calls = TransferFeeProbe.calls(token: token, holder: S.owner, amount: 4_000, hop: S.stranger, feeTaker: OneInchProtocol.feeTaker,
                                           receiver: S.owner)
        #expect(calls.count == 7 && calls.allSatisfy { $0.to == token && $0.value.isZero })
        #expect(calls[2].from == S.owner && calls[2].data == ERC20.transfer(to: S.stranger, amount: 4_000))
        #expect(calls[3].from == S.stranger && calls[3].data == ERC20.transfer(to: OneInchProtocol.feeTaker, amount: 2_000))
        #expect(calls[5].from == OneInchProtocol.feeTaker && calls[5].data == ERC20.transfer(to: S.owner, amount: 1_000))
        #expect(calls[4].data == ERC20.balanceOf(owner: OneInchProtocol.feeTaker))
    }
}
