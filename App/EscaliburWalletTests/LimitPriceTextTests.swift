import EscaliburChains
import EscaliburCore
import EscaliburEngines
import Foundation
import Testing
@testable import EscaliburWallet

/// O preco-alvo da ordem limite: preenchido com seis algarismos que contam, e os zeros
/// resumidos quando sao muitos.
struct LimitPriceTextTests {
    /// No ator principal: `TradeView.priceText` e de uma View, isolada nele.
    @MainActor
    @Test func priceKeepsSignificantDigits() {
        #expect(TradeView.priceText(2535.0512) == "2535,05")
        #expect(TradeView.priceText(0.000000000123456789) == "0,000000000123457")
        #expect(TradeView.priceText(0) == "")
    }

    @Test func manyZerosAreCompacted() {
        #expect(Fmt.compactZeros("0,00000000001234") == "0,0₁₀1234")
        // O ponto colado no Brasil o leitor nao entende: nada e resumido como se tivesse sido.
        #expect(Fmt.compactZeros("0.0000123") == nil)
        #expect(Fmt.compactZeros("0,0000123") == "0,0₄123")
        #expect(Fmt.compactZeros("0,0000abc") == nil)
        #expect(Fmt.compactZeros("0,001") == nil)
        #expect(Fmt.compactZeros("12,5") == nil)
        #expect(Fmt.compactZeros("0,0000") == nil)
    }

    /// A ordem limite nova: nas duas e com o "Refazer quando vencer" ligado (pedido do dono, 13/12/2026). A edicao poe o
    /// interruptor da ordem aberta por cima.
    @MainActor
    @Test func newLimitOrderDefaults() {
        let model = TradeModel()
        #expect(model.renewOnExpiry)
        #expect(model.venue == .both)
        #expect(model.validFor == TimeInterval(30 * 86_400))
    }
}

/// Auditoria do iOS de 17/12/2026: as regras puras das trocas em curso (H4, H5).
@MainActor
struct LimitReplacementRulesTests {
    static let wallet = UUID()
    static let usdc = TokenRegistry.tokens.first { $0.chainID == "base" && $0.symbol == "USDC" }!
    static let weth = TokenRegistry.tokens.first { $0.chainID == "base" && $0.symbol == "WETH" }!

    static func record(_ index: Int, sell: Asset = usdc, book: LimitOrderVenue = .cow, oldVenue: LimitOrderVenue = .cow,
                       oneInchHash: String? = nil, replacement: Bool = true) -> LimitRenewal {
        let old = "0x" + String(repeating: String(format: "%02x", index), count: 56)
        var item = LimitRenewal(orderID: (replacement ? LimitRenewal.replacementPrefix : "") + old, walletID: wallet, chainID: Chain.base.id,
                                sellAssetID: sell.id, buyAssetID: weth.id, amountIn: BigUInt(UInt64(index) * 1_000_000),
                                minimumOut: 1, validFor: 86_400, expiresAt: Date().addingTimeInterval(86_400), venue: book)
        if replacement {
            item.replacement = LimitRenewal.Replacement(oldOrderID: old, oldVenue: oldVenue, shownSold: 0)
            item.replacement?.oneInchHash = oneInchHash
        }
        return item
    }

    // MARK: H5

    @Test func readyStaysReadyWithoutAVerdict() {
        let a = Self.record(1), b = Self.record(2), c = Self.record(3)
        // a: pronta antes, sem leitura (a rede sem resposta, ou pulada por ja estar pronta); b: pronta antes, "esperando" agora;
        // c: nunca pronta, sem veredito.
        let kept = LimitRenewalCenter.retainingReady(previous: [a, b], pending: [a, b, c], batchHeld: [],
                                                     verdicts: [b.orderID: .undecided, c.orderID: .undecided])
        #expect(kept.map(\.orderID) == [a.orderID, b.orderID])
    }

    @Test func readyLeavesOnlyOnRemovalOrBatch() {
        let a = Self.record(1), b = Self.record(2), c = Self.record(3), d = Self.record(4)
        let kept = LimitRenewalCenter.retainingReady(
            previous: [a, b, c], pending: [a, b, d], batchHeld: [b.replacement!.oldOrderID.lowercased()],
            verdicts: [a.orderID: .removed, d.orderID: .ready])
        // a: tirada; b: nas maos do lote; c: saiu dos registros; d: pronta agora.
        #expect(kept.map(\.orderID) == [d.orderID])
    }

    // MARK: H4

    @Test func screenHoldCountsEachScreen() {
        let center = LimitRenewalCenter.shared
        let old = "0xABCDEF" + UUID().uuidString
        center.holdOnScreen(old)
        center.holdOnScreen(old.lowercased())
        #expect(center.screenHeld.contains(old.lowercased()))
        center.releaseFromScreen(old)
        #expect(center.screenHeld.contains(old.lowercased()))
        center.releaseFromScreen(old)
        #expect(!center.screenHeld.contains(old.lowercased()))
        center.releaseFromScreen(old)
        #expect(!center.screenHeld.contains(old.lowercased()))
    }
}

