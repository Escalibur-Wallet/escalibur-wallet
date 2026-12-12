import Foundation
import Testing
@testable import EscaliburWallet

/// O detalhe da pagina da moeda pedido de novo enquanto a pagina fica aberta (B-APP-4): sem as duas fontes na hora em que
/// ela abria, a faixa de 24 horas, a maxima historica, a oferta e o "Sobre" nunca apareciam. Aqui o laco do
/// `MarketFacts.keepLoading`, com a espera de mentira (nada dorme) e a resposta na mao do teste.
@MainActor
struct MarketFactsRetryTests {
    /// O que o laco fez: os pedidos, as esperas e o que foi para a tela.
    @MainActor final class Run {
        var answers: [Int?]
        var fetches = 0
        var pauses: [Double] = []
        var shown: [Int?] = []
        /// A espera de numero tal cancela, como o `.task` ao sair da pagina.
        var cancelAtPause: Int?

        init(_ answers: [Int?], cancelAtPause: Int? = nil) {
            self.answers = answers
            self.cancelAtPause = cancelAtPause
        }

        func go() async {
            await MarketFacts.keepLoading(
                fetch: {
                    fetches += 1
                    return answers.isEmpty ? nil : answers.removeFirst()
                },
                pause: { delay in
                    pauses.append(delay)
                    if pauses.count == cancelAtPause { throw CancellationError() }
                },
                shown: { shown.append($0) }
            )
        }
    }

    @Test func schedule() {
        #expect(MarketFacts.retryDelays == [5, 15, 30, 60])
    }

    @Test func firstAnswerIsShownAndNothingElseIsAsked() async {
        let run = Run([42])
        await run.go()
        #expect(run.fetches == 1)
        #expect(run.pauses.isEmpty)
        #expect(run.shown == [42])
    }

    @Test func failureShowsTheFooterThenTheRetryShowsTheDetails() async {
        let run = Run([nil, nil, 7])
        await run.go()
        #expect(run.fetches == 3)
        #expect(run.pauses == [5, 15])
        // A primeira falha vai para a tela (o rodape "nao foi possivel"); a segunda, nao; a resposta boa, sim.
        #expect(run.shown == [nil, 7])
    }

    @Test func afterTheScheduleEveryMinute() async {
        let run = Run([nil, nil, nil, nil, nil, nil, 1])
        await run.go()
        #expect(run.pauses == [5, 15, 30, 60, 60, 60])
        #expect(run.shown == [nil, 1])
    }

    @Test func leavingThePageStopsAsking() async {
        let run = Run([nil, nil, nil, 9], cancelAtPause: 2)
        await run.go()
        #expect(run.fetches == 2)
        #expect(run.pauses == [5, 15])
        #expect(run.shown == [nil])
    }
}
