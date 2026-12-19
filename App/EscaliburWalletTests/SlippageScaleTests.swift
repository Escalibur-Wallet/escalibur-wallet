import EscaliburEngines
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

/// O X da revisao da troca (caca de bugs de 19/12/2026; a ordem limite e o cancelamento pela auditoria de 19/12/2026, M2): tudo o
/// que ficou sem resposta fecha como o "Fechar e acompanhar na Atividade", com o formulario limpo; antes de algo sair, nada muda.
struct TradeReviewCloseTests {
    @Test func unsureClosesAsCompleted() {
        #expect(TradeReviewFlow.closeCompletes(stage: .unsure, cancelled: false))
        #expect(TradeReviewFlow.closeCompletes(stage: .done, cancelled: false))
        // Antes de assinar, ou recusada de vez, nada saiu: o formulario fica como estava.
        for stage: TradeReviewFlow.Stage in [.planning, .review, .refused] {
            #expect(!TradeReviewFlow.closeCompletes(stage: stage, cancelled: false), "\(stage)")
        }
    }

    @Test func editStepTwoClosesAsCompleted() {
        // A etapa 1 da edicao saiu (a antiga foi cancelada): fechar em qualquer etapa conclui.
        for stage: TradeReviewFlow.Stage in [.planning, .review, .refused, .unsure, .done] {
            #expect(TradeReviewFlow.closeCompletes(stage: stage, cancelled: true), "\(stage)")
        }
    }
}
