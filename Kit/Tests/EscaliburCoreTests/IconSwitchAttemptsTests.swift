import Testing
@testable import EscaliburCore

/// A troca do icone do modo calculadora: esperar o app pronto, tentar de novo, desistir de vez, e nao
/// parar no meio quando a tela fecha (o defeito do iPhone de 28/11/2026).
@Suite("Troca do icone do modo calculadora")
@MainActor
struct IconSwitchAttemptsTests {
    /// Um trocador de icone de mentira: recusa as `failures` primeiras vezes e depois troca.
    @MainActor
    final class FakeSwitcher {
        struct Refused: Error, Equatable { let attempt: Int }
        var failures: Int
        var calls = 0
        var waits = 0
        var pauses = 0
        var failed: [Int] = []
        var log: [String] = []

        init(failures: Int) { self.failures = failures }

        func change() throws {
            calls += 1
            log.append("troca \(calls)")
            if calls <= failures { throw Refused(attempt: calls) }
        }

        func run() async -> IconSwitchAttempts.Outcome {
            await IconSwitchAttempts.run(
                waitReady: { self.waits += 1; self.log.append("espera") },
                pause: { self.pauses += 1; self.log.append("pausa") },
                onFailure: { attempt, _ in self.failed.append(attempt) },
                change: { try self.change() })
        }
    }

    @Test("Falha duas vezes e troca na terceira, esperando o app pronto antes de cada uma")
    func thirdTime() async {
        let fake = FakeSwitcher(failures: 2)
        let outcome = await fake.run()
        guard case .switched(let attempt) = outcome else { Issue.record("nao trocou: \(outcome)"); return }
        #expect(attempt == 3)
        #expect(fake.calls == 3)
        #expect(fake.waits == 3)
        #expect(fake.pauses == 2)
        #expect(fake.failed == [1, 2])
        #expect(fake.log == ["espera", "troca 1", "pausa", "espera", "troca 2", "pausa", "espera", "troca 3"])
    }

    @Test("Troca de primeira: sem pausa")
    func firstTime() async {
        let fake = FakeSwitcher(failures: 0)
        guard case .switched(1) = await fake.run() else { Issue.record("nao trocou de primeira"); return }
        #expect(fake.calls == 1)
        #expect(fake.pauses == 0)
    }

    @Test("Falha sempre: tres tentativas, e o erro da ultima volta para quem desfaz a marca")
    func alwaysFails() async {
        let fake = FakeSwitcher(failures: .max)
        let outcome = await fake.run()
        guard case .failed(let attempts, let last) = outcome else { Issue.record("trocou: \(outcome)"); return }
        #expect(attempts == IconSwitchAttempts.attempts)
        #expect(fake.calls == 3)
        #expect(fake.pauses == 2)
        #expect(last as? FakeSwitcher.Refused == FakeSwitcher.Refused(attempt: 3))
    }

    @Test("Os prazos combinados: 3 tentativas, 400 ms entre elas, ate 3 s esperando o app ativo")
    func timings() {
        #expect(IconSwitchAttempts.attempts == 3)
        #expect(IconSwitchAttempts.pause == .milliseconds(400))
        #expect(IconSwitchAttempts.readyTimeout == .seconds(3))
    }

    @Test("Tarefa cancelada: as tentativas vao ate o fim, trocado ou recusado de vez")
    func cancelledCaller() async {
        let fake = FakeSwitcher(failures: 2)
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await fake.run()
        }
        guard case .switched(3) = await task.value else { Issue.record("parou no meio"); return }
        #expect(fake.calls == 3)

        let always = FakeSwitcher(failures: .max)
        let refused = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await always.run()
        }
        guard case .failed(3, _) = await refused.value else { Issue.record("parou no meio"); return }
        #expect(always.calls == 3)
    }

    @Test("A fila: fechar a tela (cancelar quem pediu) nao cancela a troca")
    func lineShieldsFromCancellation() async {
        let line = IconSwitchAttempts.Line()
        let caller = Task { @MainActor () -> (Bool, Bool) in
            withUnsafeCurrentTask { $0?.cancel() }
            let callerCancelled = Task.isCancelled
            let insideCancelled = await line.run { @MainActor in
                // A espera de verdade do app (Task.sleep) voltaria na hora se a troca herdasse o cancelamento.
                try? await Task.sleep(for: .milliseconds(20))
                return Task.isCancelled
            }
            return (callerCancelled, insideCancelled)
        }
        let (callerCancelled, insideCancelled) = await caller.value
        #expect(callerCancelled)
        #expect(!insideCancelled)
    }

    @Test("A fila: uma troca de cada vez, na ordem pedida")
    func lineSerializes() async {
        let line = IconSwitchAttempts.Line()
        let box = OrderBox()
        let first = Task { @MainActor in
            await line.run { @MainActor in
                box.order.append("liga comeca")
                try? await Task.sleep(for: .milliseconds(40))
                box.order.append("liga termina")
            }
        }
        let second = Task { @MainActor in
            await line.run { @MainActor in box.order.append("confere") }
        }
        _ = await (first.value, second.value)
        #expect(box.order == ["liga comeca", "liga termina", "confere"])
    }

    @MainActor
    final class OrderBox {
        var order: [String] = []
    }
}
