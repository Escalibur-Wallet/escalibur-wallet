/// A troca do icone do app no modo calculadora, que o iPhone recusa por um instante: com o app ainda
/// inativo (a folha do Face ID acabou de fechar, a capa do seletor ainda na tela) ou com uma
/// apresentacao em transicao, `setAlternateIconName` volta com erro e nada muda (visto no iPhone do
/// dono, 28/11/2026: "O iPhone nao trocou o icone agora" toda vez). Aqui so a regra, sem UIKit, para
/// os testes do Kit: antes de cada tentativa, esperar o app pronto (ou o prazo); ate tres tentativas,
/// com uma pausa entre uma falha e a proxima; e a troca nunca para no meio porque a tela fechou.
public enum IconSwitchAttempts {
    /// Quantas vezes tentar antes de desistir de vez (e o ligar desfazer a marca com o recibo).
    public static let attempts = 3
    /// A pausa entre uma tentativa que falhou e a proxima.
    public static let pause: Duration = .milliseconds(400)
    /// Quanto esperar o app ficar ativo, e sem apresentacao em transicao, antes de cada tentativa.
    public static let readyTimeout: Duration = .seconds(3)

    public enum Outcome: Sendable {
        /// Trocou (ou ja estava com o icone pedido) na tentativa `attempt`, contando de 1.
        case switched(attempt: Int)
        /// Falhou todas as vezes; `last` e o erro da ultima, o que o iPhone respondeu.
        case failed(attempts: Int, last: any Error)
    }

    /// Ate `attempts` tentativas de `change`. Antes de cada uma, `waitReady`; entre uma falha e a
    /// proxima, `pause`; a cada falha, `onFailure` com o numero da tentativa e o erro. Nao olha o
    /// cancelamento da tarefa: uma troca comecada vai ate o fim, trocada ou recusada de vez, para
    /// quem chamou saber se desfaz a marca. Roda no ator de quem chama.
    public static func run(
        attempts: Int = attempts,
        isolation: isolated (any Actor)? = #isolation,
        waitReady: () async -> Void,
        pause: () async -> Void,
        onFailure: (Int, any Error) -> Void = { _, _ in },
        change: () async throws -> Void
    ) async -> Outcome {
        let total = max(attempts, 1)
        var last: any Error = Unanswered()
        for attempt in 1...total {
            await waitReady()
            do {
                try await change()
                return .switched(attempt: attempt)
            } catch {
                last = error
                onFailure(attempt, error)
                if attempt < total { await pause() }
            }
        }
        return .failed(attempts: total, last: last)
    }

    /// Nenhuma tentativa respondeu (nao acontece com `attempts` >= 1; so para `last` ter valor).
    public struct Unanswered: Error {}

    /// A fila das trocas de icone: uma de cada vez, na ordem, cada uma numa tarefa propria. Fechar
    /// a tela, ou cancelar a tarefa de quem pediu, nao corta a troca no meio, e duas trocas ao mesmo
    /// tempo (o desligar e a conferencia da volta ao app) nao disputam o aviso do iPhone.
    @MainActor
    public final class Line {
        private var tail: Task<Void, Never>?

        public init() {}

        /// Roda `body` depois da troca anterior, numa tarefa que o cancelamento de quem chamou nao alcanca.
        public func run<T: Sendable>(_ body: @escaping @MainActor () async -> T) async -> T {
            let previous = tail
            let task = Task { @MainActor in
                await previous?.value
                return await body()
            }
            tail = Task { @MainActor in _ = await task.value }
            return await task.value
        }
    }
}
