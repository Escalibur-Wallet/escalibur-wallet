import Testing
@testable import EscaliburWallet

/// A escala da tolerancia: marcas a distancias iguais, ida e volta sem perder valor.
struct SlippageScaleTests {
    @Test func marksAreEvenlySpaced() {
        #expect(SlippageSlider.position(10) == 0)
        #expect(SlippageSlider.position(50) == 0.25)
        #expect(SlippageSlider.position(100) == 0.5)
        #expect(SlippageSlider.position(300) == 0.75)
        #expect(SlippageSlider.position(1_000) == 1)
    }

    @Test func roundTripOnEveryStep() {
        for bps in stride(from: 10, through: 1_000, by: 10) {
            #expect(SlippageSlider.value(at: Double(SlippageSlider.position(bps))) == bps, "\(bps)")
        }
        #expect(SlippageSlider.value(at: -1) == 10)
        #expect(SlippageSlider.value(at: 2) == 1_000)
    }
}

/// O X da revisao da troca (caca de bugs de 19/12/2026): a troca sem resposta fecha como o "Fechar e acompanhar na Atividade",
/// com o formulario limpo; a ordem limite e o cancelamento sem resposta seguem como antes.
struct TradeReviewCloseTests {
    @Test func unsureSwapClosesAsCompleted() {
        #expect(TradeReviewFlow.closeCompletes(stage: .unsure, swap: true, cancelled: false))
        #expect(TradeReviewFlow.closeCompletes(stage: .done, swap: true, cancelled: false))
        // Antes de assinar, nada saiu: o formulario fica como estava.
        for stage: TradeReviewFlow.Stage in [.planning, .review, .refused] {
            #expect(!TradeReviewFlow.closeCompletes(stage: stage, swap: true, cancelled: false), "\(stage)")
        }
    }

    @Test func limitAndCancelKeepTheirClose() {
        #expect(!TradeReviewFlow.closeCompletes(stage: .unsure, swap: false, cancelled: false))
        #expect(TradeReviewFlow.closeCompletes(stage: .unsure, swap: false, cancelled: true))
        #expect(TradeReviewFlow.closeCompletes(stage: .done, swap: false, cancelled: false))
        #expect(TradeReviewFlow.closeCompletes(stage: .review, swap: false, cancelled: true))
    }
}
