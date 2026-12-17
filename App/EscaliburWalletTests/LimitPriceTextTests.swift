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

/// Auditoria do iOS de 17/12/2026: as regras puras das trocas em curso (H4, H5) e da linha das autorizacoes acima das ordens
/// (FIX 7).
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

    static func allowance(_ spender: EVMAddress, asset: Asset = usdc) -> TradeAllowance {
        TradeAllowance(asset: asset, spender: spender, spenderName: "", amount: BigUInt(5_000_000_000), keep: BigUInt(1_000_000))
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

    // MARK: FIX 7

    @Test func noOfferWhileAReplacementUsesTheTokenAndBook() {
        let cow = Self.allowance(CoWProtocol.vaultRelayer), oneInch = Self.allowance(OneInchProtocol.router)
        // Troca da CoW para as duas: os dois livros ocupados.
        let both = LeftoverAllowances.busy(replacements: [Self.record(1, book: .both)], due: [], dropped: [])
        #expect(!LeftoverAllowances.offerAllowed(cow, busy: both, batchOpen: false))
        #expect(!LeftoverAllowances.offerAllowed(oneInch, busy: both, batchOpen: false))
        // Da 1inch para a CoW: os dois (o livro novo e o da antiga).
        let moved = LeftoverAllowances.busy(replacements: [Self.record(2, book: .cow, oldVenue: .oneInch)], due: [], dropped: [])
        #expect(!LeftoverAllowances.offerAllowed(oneInch, busy: moved, batchOpen: false))
        #expect(!LeftoverAllowances.offerAllowed(cow, busy: moved, batchOpen: false))
        // O par (a irma na 1inch): a 1inch tambem.
        let pair = LeftoverAllowances.busy(replacements: [Self.record(3, book: .cow, oneInchHash: "0x" + String(repeating: "44", count: 32))],
                                           due: [], dropped: [])
        #expect(!LeftoverAllowances.offerAllowed(oneInch, busy: pair, batchOpen: false))
        // So a CoW, sem irma: a 1inch fica livre.
        let cowOnly = LeftoverAllowances.busy(replacements: [Self.record(4)], due: [], dropped: [])
        #expect(LeftoverAllowances.offerAllowed(oneInch, busy: cowOnly, batchOpen: false))
        #expect(!LeftoverAllowances.offerAllowed(cow, busy: cowOnly, batchOpen: false))
        // Outro token: livre.
        #expect(LeftoverAllowances.offerAllowed(Self.allowance(CoWProtocol.vaultRelayer, asset: Self.weth), busy: both, batchOpen: false))
    }

    @Test func noOfferForDueRenewalsDroppedRowsOrAnOpenBatch() {
        let cow = Self.allowance(CoWProtocol.vaultRelayer), oneInch = Self.allowance(OneInchProtocol.router)
        let due = LeftoverAllowances.busy(replacements: [], due: [Self.record(5, book: .oneInch, replacement: false)], dropped: [])
        #expect(!LeftoverAllowances.offerAllowed(oneInch, busy: due, batchOpen: false))
        #expect(LeftoverAllowances.offerAllowed(cow, busy: due, batchOpen: false))
        let dropped = LeftoverAllowances.busy(replacements: [], due: [], dropped: [Self.record(6)])
        #expect(!LeftoverAllowances.offerAllowed(cow, busy: dropped, batchOpen: false))
        #expect(!LeftoverAllowances.offerAllowed(cow, busy: [], batchOpen: true))
        #expect(LeftoverAllowances.offerAllowed(cow, busy: [], batchOpen: false))
    }

    @Test func pendingNewOrdersCountAsUse() {
        let key = LeftoverAllowances.Key(chainID: Chain.base.id, assetID: Self.usdc.id, book: .cow)
        let used = LeftoverAllowances.pendingUse(key, replacements: [Self.record(1, book: .both), Self.record(2, book: .oneInch),
                                                                    Self.record(3, sell: Self.weth), Self.record(4)])
        #expect(used == BigUInt(5_000_000))
    }

    @Test func rowNamesEachTokenWithItsBooks() {
        let text = LeftoverAllowances.summary([Self.allowance(CoWProtocol.vaultRelayer), Self.allowance(OneInchProtocol.router),
                                               Self.allowance(CoWProtocol.vaultRelayer, asset: Self.weth)])
        #expect(text == "USDC (1inch, CoW), WETH (CoW)")
    }
}

