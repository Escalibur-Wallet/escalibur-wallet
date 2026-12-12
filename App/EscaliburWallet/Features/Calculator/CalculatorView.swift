import EscaliburCore
import EscaliburKeys
import SwiftUI
import UIKit

/// As cores da calculadora (ESPECIFICACAO.md §1, "Cores"). Sempre escura: nao acompanha o tema do
/// iPhone. Nada de lima, de espada nem do nome.
enum CalculatorPalette {
    static let background = Color(hex: 0x0D0D0F)
    static let digit = Color(hex: 0x1E1E22)
    static let digitGlyph = Color(hex: 0xF2F2F2)
    static let function = Color(hex: 0x2C2C31)
    static let functionGlyph = Color(hex: 0xC8C8CE)
    static let op = Color(hex: 0x3A3A41)
    static let opGlyph = Color.white
    static let expression = Color(hex: 0x8A8A92)
    static let number = Color(hex: 0xF2F2F2)

    /// O "=" acompanha o icone escolhido: Laranja, Azul, Grafite (tecla clara, simbolo escuro) e
    /// Claro (azul). Sem icone ainda, o da Laranja, a padrao.
    static func equals(_ icon: CalculatorMode.Icon?) -> (fill: Color, glyph: Color) {
        switch icon ?? .orange {
        case .orange: return (Color(hex: 0xFF7A00), .white)
        case .blue, .light: return (Color(hex: 0x2F7BFF), .white)
        case .graphite: return (Color(hex: 0xF2F2F2), Color(hex: 0x111113))
        }
    }

    /// O operador escolhido, aceso. Com o "=" claro (Grafite), o cinza medio, para so o "=" ter cor.
    static func lit(_ icon: CalculatorMode.Icon?) -> (fill: Color, glyph: Color) {
        icon == .graphite ? (Color(hex: 0x6E6E76), .white) : (Color(hex: 0xF2F2F2), Color(hex: 0x0D0D0F))
    }
}

/// As teclas da calculadora.
enum CalculatorKey: Equatable, Hashable {
    case digit(Int)
    case decimal
    case back
    case clear
    case sign
    case percent
    case op(CalculatorEngine.Operator)
    case equals
}

/// A calculadora: visor e teclado, 4 colunas por 5 linhas (ESPECIFICACAO.md §1). So desenha o
/// `engine` que recebe e devolve as teclas; quem decide o que o "=" faz e o `CalculatorGate`.
struct CalculatorFace: View {
    let engine: CalculatorEngine
    let icon: CalculatorMode.Icon?
    /// Nil: so o desenho (a capa do seletor de apps, a miniatura das telas de explicacao).
    var onKey: ((CalculatorKey) -> Void)?

    private static let rows: [[CalculatorKey]] = [
        [.clear, .sign, .percent, .op(.divide)],
        [.digit(7), .digit(8), .digit(9), .op(.multiply)],
        [.digit(4), .digit(5), .digit(6), .op(.subtract)],
        [.digit(1), .digit(2), .digit(3), .op(.add)],
        [.back, .digit(0), .decimal, .equals],
    ]

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let side = max((width - 40 - 36) / 4, 0)
            VStack(spacing: 0) {
                display
                    .padding(.horizontal, 24)
                    .padding(.bottom, 18)
                VStack(spacing: 12) {
                    ForEach(0..<Self.rows.count, id: \.self) { row in
                        HStack(spacing: 12) {
                            ForEach(Self.rows[row], id: \.self) { key in
                                keyView(key, side: side)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                // O fundo da grade fica 44 acima da borda de baixo da tela.
                .padding(.bottom, 44)
            }
            .frame(width: width, height: proxy.size.height, alignment: .bottom)
        }
        .background(CalculatorPalette.background)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }

    private var style: NumberStyle { NumberStyle.current }

    private var display: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Spacer(minLength: 0)
            Text(engine.expression(style: style))
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(CalculatorPalette.expression)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(height: 26)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityHidden(true)
            Text(engine.display(style: style) ?? String(localized: "Erro"))
                .font(.system(size: 88, weight: .light))
                .monospacedDigit()
                .tracking(-1.76)
                .foregroundStyle(CalculatorPalette.number)
                .lineLimit(1)
                // Encolhe na proporcao da largura que falta; so o extremo (16 digitos com
                // separadores) desce ate 26.
                .minimumScaleFactor(26.0 / 88.0)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityIdentifier("calculadora-visor")
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        // Arrastar o dedo no visor, para um lado ou para o outro, apaga o ultimo digito.
        .gesture(DragGesture(minimumDistance: 20).onEnded { value in
            if abs(value.translation.width) > 36 { onKey?(.back) }
        }, including: onKey == nil ? .none : .all)
    }

    @ViewBuilder
    private func keyView(_ key: CalculatorKey, side: CGFloat) -> some View {
        let look = appearance(key)
        Button {
            onKey?(key)
        } label: {
            label(key)
                .foregroundStyle(look.glyph)
        }
        .buttonStyle(CalculatorKeyStyle(fill: look.fill, radius: side * 0.28))
        .frame(width: side, height: side)
        .accessibilityLabel(accessibility(key))
        .accessibilityIdentifier(identifier(key))
        .disabled(onKey == nil)
    }

    @ViewBuilder
    private func label(_ key: CalculatorKey) -> some View {
        switch key {
        case .digit(let d): Text(String(d)).font(.system(size: 32, weight: .regular))
        case .decimal: Text(style.decimal).font(.system(size: 32, weight: .regular))
        case .back: Image(systemName: "delete.left").font(.system(size: 22, weight: .regular))
        case .clear: Text(engine.showsClearEntry ? "C" : "AC").font(.system(size: 26, weight: .medium))
        case .sign: Text("±").font(.system(size: 26, weight: .medium))
        case .percent: Text("%").font(.system(size: 26, weight: .medium))
        case .op(let op): Text(op.rawValue).font(.system(size: 36, weight: .regular))
        case .equals: Text("=").font(.system(size: 36, weight: .regular))
        }
    }

    private func appearance(_ key: CalculatorKey) -> (fill: Color, glyph: Color) {
        switch key {
        case .digit, .decimal: return (CalculatorPalette.digit, CalculatorPalette.digitGlyph)
        case .back, .clear, .sign, .percent: return (CalculatorPalette.function, CalculatorPalette.functionGlyph)
        case .op(let op):
            return engine.pendingOperator == op ? CalculatorPalette.lit(icon) : (CalculatorPalette.op, CalculatorPalette.opGlyph)
        case .equals: return CalculatorPalette.equals(icon)
        }
    }

    private func accessibility(_ key: CalculatorKey) -> String {
        switch key {
        case .digit(let d): return String(d)
        case .decimal: return String(localized: "Vírgula")
        case .back: return String(localized: "Apagar o último dígito")
        case .clear: return engine.showsClearEntry ? String(localized: "Apagar entrada") : String(localized: "Apagar tudo")
        case .sign: return String(localized: "Trocar sinal")
        case .percent: return String(localized: "Por cento")
        case .op(.add): return String(localized: "Mais")
        case .op(.subtract): return String(localized: "Menos")
        case .op(.multiply): return String(localized: "Multiplicar")
        case .op(.divide): return String(localized: "Dividir")
        case .equals: return String(localized: "Igual")
        }
    }

    private func identifier(_ key: CalculatorKey) -> String {
        switch key {
        case .digit(let d): return "calc-\(d)"
        case .decimal: return "calc-virgula"
        case .back: return "calc-apagar"
        case .clear: return "calc-ac"
        case .sign: return "calc-sinal"
        case .percent: return "calc-porcento"
        case .op(.add): return "calc-mais"
        case .op(.subtract): return "calc-menos"
        case .op(.multiply): return "calc-vezes"
        case .op(.divide): return "calc-dividir"
        case .equals: return "calc-igual"
        }
    }
}

/// O toque: a tecla clareia 8% por 80 ms, igual em todas, inclusive no "=" de uma tentativa de
/// PIN. Sem vibracao, sem som, sem animacao diferente.
struct CalculatorKeyStyle: ButtonStyle {
    let fill: Color
    let radius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        CalculatorKeyBody(configuration: configuration, fill: fill, radius: radius)
    }
}

private struct CalculatorKeyBody: View {
    let configuration: ButtonStyleConfiguration
    let fill: Color
    let radius: CGFloat
    @State private var lit = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        configuration.label
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(shape.fill(fill))
            .overlay(shape.fill(Color.white.opacity(lit ? 0.08 : 0)).allowsHitTesting(false))
            .contentShape(shape)
            .onChange(of: configuration.isPressed) { _, pressed in
                guard pressed else { return }
                lit = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(80))
                    lit = false
                }
            }
    }
}

/// A capa do seletor de apps no modo calculadora: a calculadora com "0", sempre, mesmo com a
/// carteira aberta por tras (decisao do dono de 26/11/2026).
struct CalculatorCover: View {
    let icon: CalculatorMode.Icon?

    var body: some View {
        CalculatorFace(engine: CalculatorEngine(), icon: icon)
            .accessibilityHidden(true)
    }
}

/// O que o "=" faz com as teclas: o motor conta, e os digitos crus de uma tentativa ficam aqui,
/// num `SecureBytes` de capacidade fixa, nunca no texto do visor. Assim um PIN que comeca com 0
/// funciona (o visor mostra 12.345; o buffer tem 012345). Nada vai para disco.
///
/// Uma chance por abertura (pedido do dono, 10/12/2026), a mesma regra do `CalculatorPINGate` do
/// Kit, que o Android usa: o portao nasce ARMADO (na criacao, quando a tela da calculadora aparece
/// ao travar ou ao abrir o app, e em `reset`, ao voltar do fundo e ao travar). Armado, so digitos
/// entram no buffer, ate o maior tamanho de PIN; o "=" com exatamente N digitos (N um dos tamanhos
/// do PIN) desde a abertura devolve a tentativa, e depois dele, certo ou errado, o portao DESARMA.
/// Qualquer outra tecla tambem desarma na hora: operador, virgula, ±, %, C e AC, o apagar (e o
/// arrastar no visor, que e o apagar), o digito alem do maior PIN e o "=" que nao fecha um PIN.
/// Desarmado, a calculadora e so calculadora: o buffer fica vazio e zerado, nenhum "=" devolve
/// tentativa, nada conta como erro nem alimenta as esperas. O visor e o do motor nos dois estados.
@MainActor
@Observable
final class CalculatorGate {
    private(set) var engine = CalculatorEngine()
    @ObservationIgnored private var keys = SecureBytes(capacity: CalculatorGate.capacity)
    /// A unica chance desta abertura ainda nao foi gasta: so digitos desde o ultimo `reset`, e nenhum "=".
    @ObservationIgnored private(set) var armed = true
    /// Uma conferencia em andamento: um "=" elegivel e ignorado (e, como todo "=", desarma).
    @ObservationIgnored var checking = false

    static let capacity = PINPolicy.lengths.max() ?? PINPolicy.digits

    /// Aplica a tecla. Devolve os digitos de uma tentativa de PIN (quem recebe zera), ou nil: a
    /// conta normal ja aconteceu, e o visor e o mesmo nos dois casos.
    func press(_ key: CalculatorKey, pinLengths: () -> Set<Int>) -> SecureBytes? {
        switch key {
        case .digit(let d):
            guard (0...9).contains(d) else { return nil }
            let counted = engine.digit(d)
            guard armed else { return nil }
            // O digito alem do maior PIN: nenhum "=" desta abertura pode ser tentativa.
            if counted, keys.count < Self.capacity { keys.append(UInt8(0x30 + d)) } else { disarm() }
            return nil
        case .equals:
            let verdict = engine.equals(pinLengths: pinLengths())
            // O mesmo trabalho com ou sem tentativa: o buffer desta abertura sai inteiro, e um novo, vazio, fica no lugar.
            let held = keys
            keys = SecureBytes(capacity: Self.capacity)
            let wasArmed = armed
            disarm()
            guard wasArmed, !checking, case .pin(let length) = verdict, held.count == length else {
                held.wipe()
                return nil
            }
            return held
        case .decimal: engine.decimalPoint()
        case .back: engine.backspace()
        case .clear: engine.clearKey()
        case .sign: engine.toggleSign()
        case .percent: engine.percent()
        case .op(let op): engine.apply(op)
        }
        // Qualquer tecla que nao seja digito nem "=": a chance desta abertura acabou.
        disarm()
        return nil
    }

    /// Quando a calculadora aparece de novo: ao voltar do fundo, ao travar, e depois da tela que so
    /// quem acertou o PIN ve. A conta e os digitos saem, e o portao arma.
    func reset() {
        engine.clear()
        keys.wipe()
        armed = true
    }

    private func disarm() {
        keys.wipe()
        armed = false
    }

    /// Quantos digitos o buffer guarda agora (so para os testes).
    var heldDigits: Int { keys.count }
}

/// O que a calculadora mostra depois do PIN certo, quando a carteira nao abre agora. So quem
/// acertou o PIN chega aqui.
enum CalculatorNotice: Equatable {
    /// O Face ID mudou ou foi apagado: a espera de 24 horas, ate `deadline` (relogio monotono).
    case faceChanged(deadline: TimeInterval)
    /// O texto de uma recusa que ja existe no app (Face ID bloqueado pelo sistema, indisponivel).
    case message(String)
    /// O Face ID desligado sem queda (estado de defeito, revisao final P2): o dono confirma, e o proximo PIN certo abre.
    case biometryOff(RootKeyVault.CalculatorNoticePass)

    @MainActor
    init?(_ refusal: RootKeyVault.CalculatorRefusal) {
        if refusal.failure == .biometryNotEnabled, let pass = refusal.notice {
            self = .biometryOff(pass)
            return
        }
        self.init(refusal.failure)
    }

    @MainActor
    init?(_ failure: RootKeyVault.Failure) {
        switch failure {
        case .biometryHold(let seconds):
            self = .faceChanged(deadline: PINPolicy.uptime + seconds)
        case .biometryLockedOut, .biometryUnavailable, .biometryNotEnrolled, .biometryRequired, .hardenedSlotLost, .hardenedFaceKeyFailed:
            guard let text = AuthCoordinator.refusalMessage(failure) else { return nil }
            self = .message(text)
        default:
            return nil
        }
    }
}

/// O app travado com o modo calculadora: a calculadora, sem Face ID automatico, sem "Esqueci o
/// PIN" e sem nada por cima (projeto, parte B).
struct CalculatorLockScreen: View {
    @Environment(AppSession.self) private var session
    @Environment(\.scenePhase) private var scenePhase
    @State private var gate = CalculatorGate()
    @State private var notice: CalculatorNotice?

    var body: some View {
        ZStack {
            if let notice {
                CalculatorNoticeView(notice: notice) {
                    // O dono viu e confirmou: o proximo "=" com o PIN certo abre, uma vez.
                    if case .biometryOff(let pass) = notice { KeyServices.root.acknowledgeCalculatorNotice(pass) }
                    self.notice = nil
                    gate.reset()
                }
                .transition(.opacity)
            } else {
                CalculatorFace(engine: gate.engine, icon: CalculatorMode.icon) { press($0) }
            }
        }
        // Ir para o fundo e travar zeram e armam a unica chance da proxima abertura. O `.inactive`
        // (Central de Controle, o pedido do Face ID, o seletor de apps sem sair) nao arma.
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                gate.reset()
                notice = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AppSession.didLock)) { _ in
            gate.reset()
            notice = nil
        }
        #if DEBUG
        // `-tela calculadora-aviso`: a tela do Face ID que mudou, para conferir o desenho.
        .onAppear { if DebugDemo.screen == "calculadora-aviso" { notice = .faceChanged(deadline: PINPolicy.uptime + 85_920) } }
        #endif
    }

    /// O portao ja desarmou quando a tentativa sai dele: PIN errado, espera da escada, tela gravada
    /// ou rosto cancelado, a proxima chance so vem depois de sair do app e voltar (ou travar). Com o
    /// PIN certo e a tela que explica, o voltar dela arma de novo (`gate.reset()` acima).
    private func press(_ key: CalculatorKey) {
        guard let pin = gate.press(key, pinLengths: { KeyServices.pinLengths }) else { return }
        // Na espera da escada, o "=" nao chama o cofre; com a tela gravada ou espelhada, tambem
        // nao. O visor e o mesmo de um "=" de conta.
        guard KeyServices.root.throttleRemaining() <= 0, !Self.screenCaptured else {
            pin.wipe()
            return
        }
        gate.checking = true
        Task {
            defer { gate.checking = false }
            do {
                try await session.unlockFromCalculator(pin: pin)
            } catch let refusal as RootKeyVault.CalculatorRefusal {
                // PIN errado, espera, rosto cancelado, chaveiro mudo: nada muda na tela.
                guard refusal.pinConfirmed, let shown = CalculatorNotice(refusal) else { return }
                notice = shown
            } catch {
                // O app travou no meio: nada muda na tela.
            }
        }
    }

    /// A tela inteira gravada ou espelhada, ou a cena sendo capturada.
    static var screenCaptured: Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.contains { scene in
            scene.screen.isCaptured || scene.traitCollection.sceneCaptureState == .active
        }
    }
}

/// A explicacao depois do PIN certo, no visual da Escalibur: so quem acertou o PIN ve.
struct CalculatorNoticeView: View {
    let notice: CalculatorNotice
    let onBack: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Image(systemName: KeyServices.biometryIcon)
                        .font(.system(size: 56, weight: .light))
                        .foregroundStyle(Palette.ink)
                        .frame(maxWidth: .infinity, minHeight: 150)
                        .accessibilityHidden(true)
                    switch notice {
                    case .faceChanged(let deadline):
                        Text("O \(KeyServices.biometryName) mudou")
                            .typeStyle(.title).foregroundStyle(Palette.ink)
                            .padding(.horizontal, Space.gutter)
                        Text("O \(KeyServices.biometryName) deste iPhone mudou ou foi apagado depois que o modo foi ligado. Por segurança, a carteira só abre pela calculadora 24 horas depois, com o PIN.")
                            .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, Space.gutter).padding(.top, Space.xs)
                        TimelineView(.periodic(from: .now, by: 30)) { _ in
                            VStack(alignment: .leading, spacing: Space.xs) {
                                Text("Abre com o PIN em").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                                Text(Self.remaining(deadline - PINPolicy.uptime))
                                    .font(.system(size: 32, weight: .bold)).monospacedDigit().foregroundStyle(Palette.ink)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 18).padding(.horizontal, Space.md)
                            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                                .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
                        }
                        .padding(.horizontal, Space.gutter).padding(.top, 18)
                        Text("O iPhone precisa ficar ligado. Lá dentro, dá para ligar o \(KeyServices.biometryName) de novo.")
                            .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                    case .biometryOff:
                        Text("O \(KeyServices.biometryName) está desligado")
                            .typeStyle(.title).foregroundStyle(Palette.ink)
                            .padding(.horizontal, Space.gutter)
                        Text("A calculadora pede o PIN e o \(KeyServices.biometryName), e o \(KeyServices.biometryName) está desligado nesta carteira. Ligue o \(KeyServices.biometryName) de novo em Ajustes, Segurança. Para entrar agora, toque em Continuar e digite o PIN de novo.")
                            .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, Space.gutter).padding(.top, Space.xs)
                    case .message(let text):
                        Text(text)
                            .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, Space.gutter)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 54)
            }
            SecondaryButton(title: { if case .biometryOff = notice { return String(localized: "Continuar") } else { return String(localized: "Voltar para a calculadora") } }(), action: onBack)
                .padding(.horizontal, Space.gutter)
                .padding(.bottom, Space.xs)
                .accessibilityIdentifier("calculadora-voltar")
        }
        .background(Palette.void.ignoresSafeArea())
    }

    /// "23 h 52 min", "45 min".
    static func remaining(_ seconds: TimeInterval) -> String {
        let minutes = max(Int((seconds / 60).rounded(.up)), 0)
        let hours = minutes / 60
        let rest = minutes % 60
        if hours == 0 { return String(localized: "\(rest) min") }
        return String(localized: "\(hours) h \(rest) min")
    }
}

/// O icone de calculadora desenhado em vetor, para as telas da carteira (a escolha e a linha
/// "Icone"): a mesma composicao dos PNGs (tools/icones-calculadora/gerar.swift).
struct CalculatorIconView: View {
    let icon: CalculatorMode.Icon
    var size: CGFloat = 60

    var body: some View {
        Canvas { context, canvasSize in
            let s = canvasSize.width / 1024
            let c = icon.colors
            context.fill(Path(CGRect(origin: .zero, size: canvasSize)), with: .color(c.background))
            let border = Path(roundedRect: CGRect(x: 6 * s, y: 6 * s, width: 1012 * s, height: 1012 * s), cornerRadius: 223 * s, style: .continuous)
            context.stroke(border, with: .color(c.border), lineWidth: 12 * s)
            let p0: CGFloat = 60, p1: CGFloat = 60 + 430 + 44, k: CGFloat = 430
            for (x, y, accent) in [(p0, p0, false), (p1, p0, false), (p0, p1, false), (p1, p1, true)] {
                context.fill(Self.squircle(CGRect(x: x * s, y: y * s, width: k * s, height: k * s)), with: .color(accent ? c.accent : c.key))
            }
            func bar(_ cx: CGFloat, _ cy: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: Color) {
                context.fill(Path(CGRect(x: (cx - w / 2) * s, y: (cy - h / 2) * s, width: w * s, height: h * s)), with: .color(color))
            }
            let a = p0 + k / 2, b = p1 + k / 2
            bar(a, a, 190, 36, c.glyph)
            bar(a, a, 36, 190, c.glyph)
            bar(b, a, 190, 36, c.glyph)
            let xl = 160 * 2.squareRoot() - 36
            var times = context
            times.translateBy(x: a * s, y: b * s)
            times.rotate(by: .degrees(45))
            times.fill(Path(CGRect(x: -xl / 2 * s, y: -18 * s, width: xl * s, height: 36 * s)), with: .color(c.glyph))
            times.fill(Path(CGRect(x: -18 * s, y: -xl / 2 * s, width: 36 * s, height: xl * s)), with: .color(c.glyph))
            bar(b, b - 39, 190, 32, c.onAccent)
            bar(b, b + 39, 190, 32, c.onAccent)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous))
        .accessibilityHidden(true)
    }

    /// Superelipse com expoente 3,8, como a tecla do icone.
    static func squircle(_ rect: CGRect) -> Path {
        var path = Path()
        let n: CGFloat = 3.8
        let cx = rect.midX, cy = rect.midY, a = rect.width / 2, b = rect.height / 2
        for i in 0..<128 {
            let t = CGFloat(i) / 128 * .pi * 2
            let c = cos(t), sn = sin(t)
            let point = CGPoint(x: cx + a * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n), y: cy + b * (sn < 0 ? -1 : 1) * pow(abs(sn), 2 / n))
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }
}
