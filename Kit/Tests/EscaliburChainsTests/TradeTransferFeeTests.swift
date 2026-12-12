import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// Token com taxa em cada transferencia na troca imediata (pedido do dono em 08/12/2026, com o KISHU: 2% em cada
/// transferencia). A conta do liquido, a sonda, a regra das duas fontes e a validacao com a taxa.
@Suite("Troca: token com taxa na transferencia")
struct TradeTransferFeeTests {
    typealias S = TradeTestSupport

    static func validate(_ proposal: TradeProposal, _ intent: TradeIntent) throws -> ValidatedTradeQuote {
        try TradeValidator.validate(proposal, intent: intent, now: S.recordedAt)
    }

    @Test("O liquido e a tolerancia composta: 2% de taxa e 1,15% do dono pedem 3,127% a API; sem taxa, a do dono")
    func math() {
        let fee = TradeTransferFee(sellBps: 0, buyBps: 200)
        #expect(fee.delivered(BigUInt(1_000_000)) == BigUInt(980_000))
        #expect(TradeTransferFee(sellBps: 200, buyBps: 200).delivered(BigUInt(1_000_000)) == BigUInt(960_400))
        #expect(fee.apiToleranceE8(base: 1_150_000) == 3_127_000)
        #expect(TradeTransferFee.none.apiToleranceE8(base: 1_150_000) == 1_150_000)
        // O minimo que a API calcula com a composta nunca fica abaixo do liquido exigido.
        let gross = BigUInt(decimal: "566958326189613577911")!
        let apiMinimum = gross * BigUInt(100_000_000 - fee.apiToleranceE8(base: 1_150_000)) / BigUInt(100_000_000)
        let required = fee.delivered(gross) * BigUInt(10_000 - 115) / BigUInt(10_000)
        #expect(apiMinimum >= required)
        #expect(!fee.needsConsent && TradeTransferFee(sellBps: 1_001, buyBps: 0).needsConsent && !TradeTransferFee(sellBps: 1_000, buyBps: 0).needsConsent)
        #expect(TradeText.feePercent(200).hasPrefix("2") && TradeText.feePercent(200).hasSuffix("%"))
    }

    static func word(_ value: BigUInt) -> [UInt8] {
        value.bigEndianBytes(padTo: 32)!
    }

    /// A simulacao da sonda: `amount` sai do par, um oitavo vai a uma conta comum e um oitavo ao par, cada etapa perdendo
    /// `out`, `plain` e `back` bps.
    static func probe(amount: BigUInt, out: UInt32, plain: UInt32, back: UInt32, source: String = "a", blocked: Bool = false) -> TradeSimulation {
        func less(_ value: BigUInt, _ bps: UInt32) -> BigUInt { value * BigUInt(10_000 - bps) / BigUInt(10_000) }
        let part = amount / 8
        let pool = BigUInt.power(of: 10, 30)
        let calls: [TradeSimulatedCall] = [
            .init(success: true, gasUsed: 1, logs: [], returnData: word(0)),
            .init(success: true, gasUsed: 1, logs: [], returnData: word(1)),
            .init(success: true, gasUsed: 1, logs: [], returnData: []),
            .init(success: true, gasUsed: 1, logs: [], returnData: word(less(amount, out))),
            .init(success: true, gasUsed: 1, logs: [], returnData: word(0)),
            .init(success: true, gasUsed: 1, logs: [], returnData: word(1)),
            .init(success: true, gasUsed: 1, logs: [], returnData: word(less(part, plain))),
            .init(success: true, gasUsed: 1, logs: [], returnData: word(pool)),
            .init(success: !blocked, gasUsed: 1, logs: [], error: blocked ? "execution reverted" : nil, returnData: blocked ? [] : word(1)),
            .init(success: true, gasUsed: 1, logs: [], returnData: word(blocked ? pool : pool + less(part, back))),
        ]
        return TradeSimulation(source: source, calls: calls)
    }

    @Test("A sonda: 98% em cada etapa vira 200 bps na compra e na venda; so na saida do par, so na compra; a entrada no par que reverte, venda barrada")
    func probeReading() {
        let amount = BigUInt(8_000_000_000)
        #expect(TransferFeeProbe.fees(Self.probe(amount: amount, out: 200, plain: 200, back: 200), amount: amount) == .measured(buyBps: 200, sellBps: 200))
        #expect(TransferFeeProbe.fees(Self.probe(amount: amount, out: 500, plain: 0, back: 0), amount: amount) == .measured(buyBps: 500, sellBps: 0))
        #expect(TransferFeeProbe.fees(Self.probe(amount: amount, out: 0, plain: 0, back: 700), amount: amount) == .measured(buyBps: 0, sellBps: 700))
        // Abaixo de 0,1%: arredondamento ou o reflexo dos tokens que redistribuem a taxa.
        #expect(TransferFeeProbe.fees(Self.probe(amount: amount, out: 5, plain: 5, back: 5), amount: amount) == .measured(buyBps: 0, sellBps: 0))
        #expect(TransferFeeProbe.fees(Self.probe(amount: amount, out: 0, plain: 0, back: 0, blocked: true), amount: amount) == .saleBlocked)
        // O sync do par vai entre a saida do par e a leitura.
        let calls = TransferFeeProbe.feeCalls(token: S.stranger, pair: S.owner, amount: amount, hop: S.stranger, receiver: S.owner)
        #expect(calls.count == 10 && calls[2].to == S.owner && calls[2].data == [0xff, 0xf6, 0xca, 0xe9])
    }

    @Test("Duas fontes: so decidem dizendo o mesmo; uma fonte mentindo sozinha, ou uma so, nao decide")
    func agreement() {
        let fee = TransferFeeReading.measured(buyBps: 200, sellBps: 200)
        #expect(TransferFeeProbe.agreed([fee, fee]) == fee)
        #expect(TransferFeeProbe.agreed([fee, .measured(buyBps: 201, sellBps: 200)]) == .measured(buyBps: 201, sellBps: 200))
        // A fonte que diz zero (ou outra taxa) sozinha nao decide nada: nem esconde a taxa nem inventa uma.
        #expect(TransferFeeProbe.agreed([fee, .measured(buyBps: 0, sellBps: 0)]) == nil)
        #expect(TransferFeeProbe.agreed([fee, .saleBlocked]) == nil)
        #expect(TransferFeeProbe.agreed([fee]) == nil)
        #expect(TransferFeeProbe.agreed([fee, nil]) == nil)
        #expect(TransferFeeProbe.agreed([.saleBlocked, .saleBlocked]) == .saleBlocked)
    }

    @Test("Validacao com a taxa: a KyberSwap passa com o estimado liquido; a LI.FI sai; a calldata com o minimo liquido so passa com a taxa medida")
    func validation() throws {
        var intent = try S.baseIntent()
        let kyber = try S.proposal(.kyberSwap, "kyber-base-usdc-eth-build")
        let plain = try Self.validate(kyber, intent)
        intent.transferFee = TradeTransferFee(sellBps: 0, buyBps: 200)
        let taxed = try Self.validate(kyber, intent)
        #expect(taxed.expectedOut == intent.transferFee!.delivered(plain.expectedOut))
        #expect(taxed.guaranteedOut == plain.guaranteedOut)
        #expect(throws: TradeRefusal.transferFeeUnsupported(.lifi)) { try Self.validate(try S.proposal(.lifi, "lifi-base-usdc-eth"), intent) }
        // O estimado bruto subindo 2,5%: o minimo da calldata fica abaixo do bruto menos a tolerancia (recusado sem taxa), mas
        // acima do liquido menos a tolerancia (passa com a taxa de 2,5% medida).
        let inflated = S.with(kyber, expectedOut: kyber.expectedOut * BigUInt(1_025) / BigUInt(1_000))
        var noFee = intent
        noFee.transferFee = nil
        #expect(throws: TradeRefusal.self) { try Self.validate(inflated, noFee) }
        var fee = intent
        fee.transferFee = TradeTransferFee(sellBps: 0, buyBps: 250)
        #expect(try Self.validate(inflated, fee).guaranteedOut == plain.guaranteedOut)
        // Taxa zero medida: nada muda, todos os provedores seguem.
        var none = intent
        none.transferFee = TradeTransferFee.none
        #expect(try Self.validate(try S.proposal(.lifi, "lifi-base-usdc-eth"), none).provider == .lifi)
        #expect(TradeTransferFee(sellBps: 0, buyBps: 200).delivered(BigUInt(100)) == BigUInt(98))
    }

    @Test("Na revisao, a taxa numa linha propria; com os dois tokens cobrando, uma por token")
    func reviewLines() throws {
        var intent = try S.baseIntent()
        #expect(TradePlanner.transferFeeLines(intent).isEmpty)
        intent.transferFee = TradeTransferFee(sellBps: 0, buyBps: 200)
        let one = TradePlanner.transferFeeLines(intent)
        #expect(one.count == 1 && one[0].label == "Taxa do token" && one[0].value.contains("em cada transferência"))
        intent.transferFee = TradeTransferFee(sellBps: 300, buyBps: 200)
        #expect(TradePlanner.transferFeeLines(intent).count == 2)
    }

    @Test("A1: o minimo da calldata nunca mais frouxo que o recebido simulado menos a tolerancia do dono (folga de 50 bps)")
    func looseMinimum() throws {
        let intent = try S.baseIntent()
        let received = BigUInt(1_000_000)
        let target = TradeSimulationReceipt.target(received: received, intent: intent)
        #expect(target == intent.minimumOut(forExpected: received))
        // Garantido no alvo, ou ate 50 bps abaixo: passa.
        #expect(!TradeSimulationReceipt.isLoose(guaranteed: target, target: target))
        #expect(!TradeSimulationReceipt.isLoose(guaranteed: target * BigUInt(9_960) / BigUInt(10_000), target: target))
        // Tolerancia mais a taxa (2%): frouxo.
        #expect(TradeSimulationReceipt.isLoose(guaranteed: target * BigUInt(9_800) / BigUInt(10_000), target: target))
    }
}
