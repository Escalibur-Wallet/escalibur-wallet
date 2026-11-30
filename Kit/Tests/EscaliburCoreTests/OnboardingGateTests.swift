import Testing
@testable import EscaliburCore

/// O comeco depois de apagar a ultima carteira so aparece com a tela livre (o defeito do iPhone de 29/11/2026: o comeco
/// montado em parte da tela, com a folha das carteiras ainda por cima).
@Suite("Comeco depois de apagar tudo")
@MainActor
struct OnboardingGateTests {
    /// Uma tela de mentira: cada volta le o proximo estado da lista (o ultimo se repete).
    @MainActor
    final class FakeScreen {
        var states: [OnboardingGate.Screen]
        var reads = 0
        var dismissals: [Int] = []
        var sleeps = 0
        /// Fechar a folha a deixa livre a partir da proxima leitura.
        var dismissClears = false
        var cancelAfter: Int?

        init(_ states: [OnboardingGate.Screen]) { self.states = states }

        func read() -> OnboardingGate.Screen {
            defer { reads += 1 }
            return states[min(reads, states.count - 1)]
        }

        func run() async -> OnboardingGate.Outcome {
            await OnboardingGate.run(
                screen: { self.read() },
                dismissModals: {
                    self.dismissals.append(self.reads)
                    if self.dismissClears { self.states = [OnboardingGate.Screen(active: true, modalOpen: false, presentationInFlight: false)]; self.reads = 0 }
                },
                sleep: { _ in self.sleeps += 1 },
                isCancelled: { self.cancelAfter.map { self.sleeps >= $0 } ?? false })
        }
    }

    static let clear = OnboardingGate.Screen(active: true, modalOpen: false, presentationInFlight: false)
    static let sheet = OnboardingGate.Screen(active: true, modalOpen: true, presentationInFlight: false)
    static let closing = OnboardingGate.Screen(active: true, modalOpen: true, presentationInFlight: true)
    static let inactive = OnboardingGate.Screen(active: false, modalOpen: false, presentationInFlight: false)

    @Test("Tela livre: o comeco aparece na hora, sem esperar nem fechar nada")
    func clearAtOnce() async {
        let fake = FakeScreen([Self.clear])
        #expect(await fake.run() == .clear(waited: false))
        #expect(fake.sleeps == 0)
        #expect(fake.dismissals.isEmpty)
    }

    @Test("Folha fechando com o app inativo (o Face ID terminando): espera as duas coisas")
    func waitsForSheetAndActive() async {
        let fake = FakeScreen([Self.closing, Self.closing, Self.inactive, Self.inactive, Self.clear])
        #expect(await fake.run() == .clear(waited: true))
        #expect(fake.sleeps == 4)
        #expect(fake.dismissals.isEmpty)
    }

    @Test("A folha que o SwiftUI nao fecha: fechada uma vez, sem animacao, so depois do respiro e sem nada em transicao")
    func dismissesLeftoverOnce() async {
        let fake = FakeScreen([Self.sheet])
        fake.dismissClears = true
        #expect(await fake.run() == .clear(waited: true))
        let turns = Int(OnboardingGate.dismissAfter / OnboardingGate.poll)
        #expect(fake.dismissals == [turns + 1])
    }

    @Test("Nunca fecha no meio de uma transicao")
    func neverDismissesInFlight() {
        #expect(!OnboardingGate.shouldDismiss(Self.closing, elapsed: .seconds(3), alreadyDismissed: false))
        #expect(!OnboardingGate.shouldDismiss(Self.sheet, elapsed: .milliseconds(100), alreadyDismissed: false))
        #expect(OnboardingGate.shouldDismiss(Self.sheet, elapsed: OnboardingGate.dismissAfter, alreadyDismissed: false))
        #expect(!OnboardingGate.shouldDismiss(Self.sheet, elapsed: .seconds(3), alreadyDismissed: true))
    }

    @Test("Algo que nunca sai: o prazo acaba e o comeco aparece mesmo assim, com uma tentativa so de fechar")
    func timesOut() async {
        let fake = FakeScreen([Self.sheet])
        #expect(await fake.run() == .timedOut)
        #expect(fake.dismissals.count == 1)
        #expect(fake.sleeps == Int(OnboardingGate.timeout / OnboardingGate.poll))
    }

    @Test("Outro apagar comecou: este para e nao libera nada")
    func cancelled() async {
        let fake = FakeScreen([Self.closing])
        fake.cancelAfter = 3
        #expect(await fake.run() == .cancelled)
        #expect(fake.sleeps == 3)
    }

    @Test("O video que parou: refaz uma vez, e de novo so depois de tocar ou de o app voltar")
    func loopRecovery() {
        var recovery = LoopRecovery()
        var answers: [Bool] = []
        func ask() { answers.append(recovery.mayRebuild()) }
        ask(); ask(); ask()
        recovery.played()
        ask(); ask()
        recovery.activated()
        ask()
        #expect(answers == [true, false, false, true, false, true])
        #expect(recovery.rebuilds == 3)
    }
}
