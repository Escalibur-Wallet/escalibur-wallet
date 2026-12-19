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

/// c-213: o aviso do "Max" que desceu o valor da ordem limite fica na busca da cotacao que o proprio valor novo dispara, e sai
/// quando o pedido muda; qualquer outro erro do plano sai na busca, como antes.
struct TradeRefreshPlanErrorTests {
    let request = "carteira|stellar|xlm|usdc|95,9999875|0,3|false"

    /// c-221: o aviso tem estado proprio (o tipo), e o texto leva o valor: a decisao e pelo pedido, nunca pelo texto.
    @Test func fittedNoticeSurvivesItsOwnRefresh() {
        #expect(TradeView.refreshKeepsFitNotice(request: request, fittedFor: request))
    }

    @Test func fittedNoticeLeavesWhenTheRequestChanges() {
        let edited = "carteira|stellar|xlm|usdc|90|0,3|false"
        #expect(!TradeView.refreshKeepsFitNotice(request: edited, fittedFor: request))
        #expect(!TradeView.refreshKeepsFitNotice(request: request, fittedFor: nil))
    }

    @Test func noticeTextByFamily() {
        let stellar = LimitNativeShortfall.fittedNotice(.stellar, amount: "94,999975 XLM")
        #expect(stellar == "Baixamos o valor para 94,999975 XLM. A rede cobra a taxa e prende uma reserva enquanto a ordem fica aberta, e isso precisa sobrar na conta. Confira e toque em Revisar ordem.")
        #expect(LimitNativeShortfall.fittedNotice(.xrpl, amount: "9 XRP").contains("prende uma reserva"))
        #expect(LimitNativeShortfall.fittedNotice(.ethereum, amount: "0,5 ETH") == "Baixamos o valor para 0,5 ETH, para sobrar a taxa da rede. Confira e toque em Revisar ordem.")
    }
}
