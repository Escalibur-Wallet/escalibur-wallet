import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines

/// O percentual do alerta da ordem limite (`LimitResumeCheck.percent`) na conta inteira, sem o `fmod` (11/12/2026): o mesmo
/// texto da conta de antes em todo valor, as bordas inclusive.
@Suite("Ordem limite: percentual do alerta sem fmod")
struct LimitResumePercentTests {
    /// A conta de antes, com o `truncatingRemainder`.
    static func before(_ value: Double) -> String {
        NumberStyle.current.decimal(String(Int(value)), String(format: "%01d", Int((value * 10).truncatingRemainder(dividingBy: 10))))
    }

    @Test("Bordas: 0, 0,05, 0,95, 1, 9,96, e os negativos")
    func edges() {
        let values: [Double] = [0, 0.05, 0.95, 1.0, 9.96, 2.04, 9.99, 10, 49.95, 50, 50.05, 99.94, 99.99, 100,
                                -0.05, -0.95, -1.0, -9.96, -50.05, 0.1, 0.3, 0.7, 2.3, 1e6 + 0.35, 1e15 + 0.5]
        for value in values {
            #expect(LimitResumeCheck.percent(value) == Self.before(value), "valor \(value)")
        }
        #expect(LimitResumeCheck.percent(9.96) == NumberStyle.current.decimal("9", "9"))
        #expect(LimitResumeCheck.percent(0.05) == NumberStyle.current.decimal("0", "0"))
        #expect(LimitResumeCheck.percent(0.95) == NumberStyle.current.decimal("0", "9"))
        #expect(LimitResumeCheck.percent(1.0) == NumberStyle.current.decimal("1", "0"))
    }

    @Test("De -100 a 100, de centesimo em centesimo, e valores sorteados: o mesmo texto")
    func sweep() {
        var mismatches: [Double] = []
        for step in -10_000...10_000 {
            let value = Double(step) / 100
            if LimitResumeCheck.percent(value) != Self.before(value) { mismatches.append(value) }
        }
        // Semente fixa: a mesma sequencia em toda rodada e plataforma.
        var state: UInt64 = 0x11_12_2026
        for _ in 0..<20_000 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let value = Double(Int64(bitPattern: state) % 100_000_000) / 100_000
            if LimitResumeCheck.percent(value) != Self.before(value) { mismatches.append(value) }
        }
        #expect(mismatches.isEmpty, "\(mismatches.prefix(10))")
    }
}
