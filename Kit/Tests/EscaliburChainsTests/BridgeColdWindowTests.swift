import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// O prazo da ponte assinada na Escalibur Cold, conferido antes de transmitir (`BridgeColdWindow`).
@Suite("Ponte pela Escalibur Cold: prazo antes de transmitir")
struct BridgeColdWindowTests {
    typealias B = BridgePlannerTests

    static func across() throws -> ValidatedBridgeQuote {
        let intent = try BridgeIntent(owner: B.owner, asset: .eth, from: .base, to: .arbitrum, amount: 1_000_000_000_000_000_000)
        return try BridgeValidator.across(intent, quote: B.acrossQuote(intent, output: 999_000_000_000_000_000), usdPrice: nil, now: B.now)
    }

    @Test("Across: com o fillDeadline de 2 h da carteira e 90 min de folga, a fria transmite ate 30 minutos depois da cotacao")
    func acrossWindow() throws {
        let quote = try Self.across()
        guard case .across(let transfer) = quote.call else { Issue.record("esperava Across"); return }
        let quoted = Date(timeIntervalSince1970: TimeInterval(transfer.quoteTimestamp))
        #expect(!BridgeColdWindow.expired(quote, fresh: nil, now: quoted.addingTimeInterval(20 * 60)))
        #expect(!BridgeColdWindow.expired(quote, fresh: nil, now: quoted.addingTimeInterval(29 * 60)))
        // O fillDeadline da carteira e de 2 h: com 90 min de folga, o corte do prazo de entrega fica em 30 min, antes dos 40.
        #expect(TimeInterval(transfer.fillDeadline - transfer.quoteTimestamp) - BridgeColdWindow.acrossFillMargin < BridgeColdWindow.acrossQuoteAge)
        #expect(BridgeColdWindow.expired(quote, fresh: nil, now: quoted.addingTimeInterval(31 * 60)))
    }

    @Test("CCTP: ate 30 minutos, e so com a taxa maxima de agora cabendo na gravada")
    func cctpWindow() throws {
        let quote = try B.cctpQuote()
        #expect(!BridgeColdWindow.expired(quote, fresh: nil, now: B.now.addingTimeInterval(10 * 60)))
        #expect(BridgeColdWindow.expired(quote, fresh: nil, now: B.now.addingTimeInterval(BridgeColdWindow.feeQuoteAge + 1)))
        // A mesma taxa agora: passa; a taxa subiu (encaminhamento mais caro): vencida.
        #expect(!BridgeColdWindow.expired(quote, fresh: [quote], now: B.now.addingTimeInterval(60)))
        let pricier = CCTPFees(fast: .init(protocolBps: TradeDecimal("1")!, forwardFee: BigUInt(90_000)),
                               standard: .init(protocolBps: TradeDecimal("0")!, forwardFee: BigUInt(90_000)))
        let fresh = try BridgeValidator.cctp(try B.usdcIntent(), route: .cctpFast, fees: pricier, fastAllowance: BigUInt(50_000_000_000_000), now: B.now)
        #expect(BridgeColdWindow.expired(quote, fresh: [fresh], now: B.now.addingTimeInterval(60)))
    }
}
