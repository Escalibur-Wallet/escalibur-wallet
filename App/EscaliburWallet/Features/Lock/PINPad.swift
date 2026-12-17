import EscaliburCore
import EscaliburKeys
import SwiftUI

/// O PIN em digitacao. Os digitos vao direto para um buffer seguro de capacidade
/// fixa: o PIN nunca vira `String`, nem `@State` de texto, nem passa por teclado do
/// sistema (que aprende o que se digita).
@MainActor
@Observable
final class PINEntry {
    private(set) var count = 0
    /// Os tamanhos que fecham o PIN. Conferir o PIN que existe usa os do cofre, relidos
    /// no primeiro digito de cada PIN (o app pode ter aberto em segundo plano, com o
    /// chaveiro mudo); escolher um PIN novo usa o que o dono escolheu. Com dois tamanhos
    /// (troca interrompida, registro ilegivel), o PIN fecha sozinho no maior e o menor vai
    /// pela tecla OK: o teclado nunca gasta tentativa fechando no tamanho errado.
    private(set) var lengths: Set<Int>
    private var storedLength: Bool
    /// O codigo com letras e numeros no lugar do PIN (pedido do dono, 07/12/2026): a tela mostra o campo de texto, sempre no
    /// Safe Keyboard, e o envio e pelo botao (o tamanho e livre). Conferindo, vem do cofre; escolhendo, do dono.
    private(set) var passcode: Bool
    /// O buffer da digitacao: o teclado de numeros e o campo do codigo escrevem nele, nunca numa `String`.
    private(set) var buffer = SecureBytes(capacity: PINEntry.capacity)
    var error: String?
    var shake = 0

    private static let capacity = max(PINPolicy.lengths.max() ?? PINPolicy.digits, PINPolicy.passcodeBytes.upperBound)

    /// Quantos pontos a tela mostra: o maior tamanho possivel.
    var length: Int { lengths.max() ?? PINPolicy.digits }

    /// Para conferir o PIN gravado no cofre.
    init() {
        storedLength = true
        lengths = KeyServices.pinLengths
        passcode = KeyServices.pinIsPasscode
    }

    /// Para escolher um PIN novo, de `length` digitos.
    init(choosing length: Int) {
        storedLength = false
        lengths = [length]
        passcode = false
    }

    /// Passa a escolher um PIN novo de `length` digitos (4 ou 6). Apaga o que foi digitado.
    func choose(length: Int) {
        guard PINPolicy.lengths.contains(length) else { return }
        reset()
        storedLength = false
        lengths = [length]
        passcode = false
    }

    /// Passa a escolher um codigo com letras e numeros. Apaga o que foi digitado.
    func choosePasscode() {
        reset()
        storedLength = false
        lengths = [PINPolicy.digits]
        passcode = true
    }

    /// Volta a conferir o PIN gravado no cofre.
    func useStoredLength() {
        reset()
        storedLength = true
        lengths = KeyServices.pinLengths
        passcode = KeyServices.pinIsPasscode
    }

    /// Rele os tamanhos do cofre se nada foi digitado (o app voltou para a frente).
    func refreshStoredLength() {
        guard storedLength, count == 0 else { return }
        lengths = KeyServices.pinLengths
        passcode = KeyServices.pinIsPasscode
    }

    /// O campo do codigo escreveu no buffer (`SecureInputField`): so o tamanho, em bytes, chega aqui.
    func typed(_ length: Int) {
        count = length
    }

    /// O codigo pode ir: de 4 caracteres para cima (nunca barra o fraco; o cofre confere a forma).
    var canSubmit: Bool { passcode && count >= PINPolicy.passcodeBytes.lowerBound }

    /// O PIN digitado ja tem um tamanho valido menor que o maior: a tecla OK aparece.
    var acceptsShorter: Bool { lengths.count > 1 && lengths.contains(count) && count < length }

    /// O erro fica na tela enquanto o PIN novo e digitado e sai quando ele fica completo:
    /// os pontos ja apagaram, e a mensagem diz o que aconteceu.
    func append(_ digit: Int) {
        if storedLength, count == 0 {
            lengths = KeyServices.pinLengths
            // O chaveiro mudo na abertura escondia o tipo: com o codigo de letras, a tela troca para o campo, e o toque
            // no numero nao entra.
            passcode = KeyServices.pinIsPasscode
        }
        guard !passcode, count < length else { return }
        buffer.append(UInt8(0x30 + digit))
        count = buffer.count
    }

    func deleteLast() {
        buffer.removeLast(1)
        count = buffer.count
    }

    var isComplete: Bool { count == length }

    /// Entrega o PIN digitado (o chamador zera) e comeca um buffer novo.
    func take() -> SecureBytes {
        let taken = buffer
        buffer = SecureBytes(capacity: Self.capacity)
        count = 0
        error = nil
        return taken
    }

    func fail(_ message: String) {
        error = message
        shake += 1
        buffer.wipe()
        count = 0
    }

    func reset() {
        buffer.wipe()
        count = 0
        error = nil
    }
}

/// Um ponto por digito (4 ou 6). Erro: os pontos apagam, os aros ficam vermelhos ate o
/// primeiro digito novo, e uma sacudida curta.
struct PINDots: View {
    let filled: Int
    var length: Int = PINPolicy.digits
    var failed: Bool = false
    var shake: Int = 0

    var body: some View {
        HStack(spacing: 16) {
            ForEach(0..<length, id: \.self) { index in
                ZStack {
                    Circle().stroke(failed ? Palette.down : Palette.inkMuted, lineWidth: 1.5)
                    // O digito digitado em branco, nao no rosa (pedido do dono, 16/10/2026).
                    Circle()
                        .fill(Palette.ink)
                        .scaleEffect(index < filled ? 1 : 0.6)
                        .opacity(index < filled ? 1 : 0)
                        .animation(.easeOut(duration: 0.12), value: filled)
                }
                .frame(width: 12, height: 12)
            }
        }
        .modifier(Shake(animatableData: CGFloat(shake)))
        .animation(.easeOut(duration: 0.26), value: shake)
        .accessibilityElement()
        .accessibilityLabel("\(filled) de \(length) dígitos")
    }
}

private struct Shake: GeometryEffect {
    var animatableData: CGFloat
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 10 * sin(animatableData * .pi * 6), y: 0))
    }
}

/// O teclado do PIN: plano, sem letras, com a geometria do Escalibur.
struct PINPad: View {
    let entry: PINEntry
    var biometryIcon: String? = nil
    var onBiometry: (() -> Void)? = nil
    var onComplete: () -> Void

    /// A ordem dos numeros, sorteada toda vez que o teclado aparece e a cada PIN errado (pedido
    /// do dono, 24/10/2026): quem olha por cima do ombro, ou a marca do dedo na tela, nao leva o
    /// PIN pela posicao das teclas.
    @State private var digits = PINPad.mixedDigits()

    /// Os dez numeros em ordem sorteada, pelo SecRandomCopyBytes. Se o sorteio falhar, a ordem
    /// de sempre.
    static func mixedDigits() -> [Int] {
        (try? SecureRandom.mixed(Array(0...9))) ?? [1, 2, 3, 4, 5, 6, 7, 8, 9, 0]
    }

    /// Tres fileiras de tres numeros e, embaixo, o decimo entre a tecla da esquerda e o apagar.
    private var rows: [[Int?]] {
        let keys = digits.map { Optional($0) }
        return [Array(keys[0..<3]), Array(keys[3..<6]), Array(keys[6..<9]), [nil, keys[9], -1]]
    }

    var body: some View {
        VStack(spacing: 18) {
            ForEach(0..<rows.count, id: \.self) { row in
                HStack(spacing: 26) {
                    ForEach(0..<3, id: \.self) { column in
                        key(rows[row][column], column: column)
                    }
                }
            }
        }
        .onAppear { digits = Self.mixedDigits() }
        .onChange(of: entry.shake) { digits = Self.mixedDigits() }
    }

    @ViewBuilder
    private func key(_ value: Int?, column: Int) -> some View {
        switch value {
        case .some(-1):
            functionKey(systemImage: "delete.left", label: String(localized: "Apagar")) { entry.deleteLast() }
        case .some(let digit):
            Button {
                entry.append(digit)
                if entry.isComplete { onComplete() }
            } label: {
                Text("\(digit)")
                    .typeStyle(.key)
                    .foregroundStyle(Palette.ink)
                    .frame(width: Height.pinKey, height: Height.pinKey)
            }
            .buttonStyle(PINKeyStyle())
            .sensoryFeedback(.impact(weight: .light, intensity: 0.6), trigger: entry.count)
            .accessibilityLabel("\(digit)")
            .accessibilityIdentifier("tecla-\(digit)")
        case .none:
            if entry.acceptsShorter {
                // Dois tamanhos possiveis: o menor so vai quando o dono manda.
                Button(action: onComplete) {
                    Text("OK")
                        .typeStyle(.key)
                        .foregroundStyle(Palette.ink)
                        .frame(width: Height.pinKey, height: Height.pinKey)
                }
                .buttonStyle(PINKeyStyle())
                .accessibilityIdentifier("tecla-ok")
            } else if let biometryIcon, let onBiometry {
                functionKey(systemImage: biometryIcon, label: String(localized: "Usar \(KeyServices.biometryName)"), action: onBiometry)
            } else {
                Color.clear.frame(width: Height.pinKey, height: Height.pinKey)
            }
        }
    }

    private func functionKey(systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(Palette.inkSoft)
                .frame(width: Height.pinKey, height: Height.pinKey)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }
}

/// O numero da tecla nao anima: um PIN errado sorteia as teclas de novo no instante em que a
/// ultima e solta, e o numero trocaria cruzando com o antigo. So o fundo e o tamanho animam.
private struct PINKeyStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentTransition(.identity)
            .transaction { $0.animation = nil }
            .background(Circle().fill(configuration.isPressed ? Palette.edge : Palette.rail))
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(Motion.press, value: configuration.isPressed)
    }
}

/// Tela de PIN completa: titulo, texto, pontos, erro, teclado e rodape.
struct PINScreen<Footer: View>: View {
    let title: String
    let subtitle: String?
    /// O texto mais longo que o subtitulo pode ter nesta sequencia (escolher e repetir):
    /// a altura fica reservada, e o teclado nao muda de lugar quando o texto troca.
    var subtitleSpace: String? = nil
    let entry: PINEntry
    /// O selo so no desbloqueio: nas telas de criar e confirmar ele tira o olhar
    /// dos pontos.
    var showsBadge = false
    var biometryIcon: String? = nil
    var onBiometry: (() -> Void)? = nil
    var working = false
    let onComplete: () -> Void
    @ViewBuilder var footer: Footer

    var body: some View {
        Group {
            if entry.passcode {
                // O codigo com letras sobe o Safe Keyboard, que ocupa quase meia tela: no iPhone pequeno (SE, mini), o rodape e o
                // Continuar ficavam por baixo dele (revisao de 07/12/2026). Rola, com a tela inteira como altura minima: no iPhone
                // grande, nada muda.
                GeometryReader { proxy in
                    ScrollView {
                        screen.frame(minHeight: proxy.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollDismissesKeyboard(.never)
                }
            } else {
                screen
            }
        }
        .background(Palette.void.ignoresSafeArea())
        .sensoryFeedback(.error, trigger: entry.shake)
    }

    private var screen: some View {
        VStack(spacing: 0) {
            // Os respiros de cima cedem primeiro: o texto do rodape cabe inteiro, sem
            // reticencias, mesmo com o subtitulo de quatro digitos (pedido do dono, 19/10/2026).
            Spacer(minLength: Space.xs)
            VStack(spacing: Space.xs) {
                if showsBadge { WalletBadge(size: 44).padding(.bottom, Space.md) }
                Text(title).typeStyle(.title).foregroundStyle(Palette.ink).multilineTextAlignment(.center)
                if let subtitle {
                    ZStack(alignment: .top) {
                        if let subtitleSpace { Text(subtitleSpace).typeStyle(.body).hidden() }
                        Text(subtitle).typeStyle(.body).foregroundStyle(Palette.inkSoft)
                    }
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Space.xl)
                }
            }
            Spacer(minLength: Space.sm)
            ZStack {
                if working {
                    ProgressView().tint(Palette.inkSoft)
                } else if !entry.passcode {
                    PINDots(filled: entry.count, length: entry.length, failed: entry.error != nil && entry.count == 0, shake: entry.shake)
                }
            }
            .frame(height: 24)
            Text(entry.error ?? " ")
                .typeStyle(.note)
                .foregroundStyle(Palette.down)
                .multilineTextAlignment(.center)
                .frame(minHeight: 40)
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.sm)
            Spacer(minLength: Space.md)
            if entry.passcode {
                PasscodeInput(entry: entry, biometryIcon: biometryIcon, onBiometry: onBiometry, onComplete: onComplete)
                    .disabled(working)
            } else {
                PINPad(entry: entry, biometryIcon: biometryIcon, onBiometry: onBiometry, onComplete: onComplete)
                    .disabled(working)
                    // A tecla apertada muda de tom, e a ordem e sorteada: na gravacao ou no espelhamento, o PIN sairia inteiro.
                    .secretKeysProtectedFromCapture()
            }
            footer
                .padding(.top, Space.md)
                .padding(.bottom, Space.xs)
            // O teclado um pouco acima da borda, mais perto do polegar e dos pontos. No
            // iPhone pequeno este respiro some antes dos outros.
            Spacer(minLength: Space.xs).frame(maxHeight: 56)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Ao escolher: trocar o tamanho do PIN novo entre 6 e 4 digitos (seis e o padrao), ou passar ao codigo com letras e
/// numeros, opcional (pedido do dono, 07/12/2026). Com o modo calculadora ligado, o codigo nao entra: a tela pede para
/// desligar o modo antes, e nada e desligado sozinho.
struct PINLengthToggle: View {
    @Environment(AppSession.self) private var session
    let entry: PINEntry

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.md) { buttons }
            VStack(spacing: 0) { buttons }
        }
    }

    @ViewBuilder
    private var buttons: some View {
        if entry.passcode {
            TertiaryButton(title: String(localized: "Usar PIN de números")) { entry.choose(length: PINPolicy.digits) }
                .accessibilityIdentifier("pin-numeros")
        } else {
            TertiaryButton(title: entry.length == 4 ? String(localized: "Usar PIN de 6 dígitos") : String(localized: "Usar PIN de 4 dígitos")) {
                entry.choose(length: entry.length == 4 ? 6 : 4)
            }
            .accessibilityIdentifier("pin-tamanho")
            TertiaryButton(title: String(localized: "Usar letras e números")) {
                guard !session.calculatorMode else {
                    entry.error = String(localized: "Para usar letras e números, desligue antes o modo calculadora em Ajustes, Segurança. A calculadora só digita números.")
                    return
                }
                entry.choosePasscode()
            }
            .accessibilityIdentifier("pin-letras")
        }
    }
}

/// O codigo com letras e numeros, no lugar dos pontos e do teclado de numeros: o campo de senha que escreve no buffer
/// seguro, sempre no Safe Keyboard (sem o globo, com o ajuste ligado ou nao), e o botao de continuar.
private struct PasscodeInput: View {
    let entry: PINEntry
    var biometryIcon: String?
    var onBiometry: (() -> Void)?
    let onComplete: () -> Void

    var body: some View {
        VStack(spacing: Space.sm) {
            PasswordBox(buffer: entry.buffer, length: Binding(get: { entry.count }, set: { entry.typed($0) }),
                        placeholder: String(localized: "Letras e números"), focusOnAppear: true,
                        onSubmit: { if entry.canSubmit { onComplete() } }, wipesOnLeave: true, forcesSafeKeyboard: true)
                .modifier(Shake(animatableData: CGFloat(entry.shake)))
                .animation(.easeOut(duration: 0.26), value: entry.shake)
                .accessibilityIdentifier("pin-codigo")
            PrimaryButton(title: String(localized: "Continuar"), enabled: entry.canSubmit, action: onComplete)
                .accessibilityIdentifier("pin-codigo-continuar")
            if let biometryIcon, let onBiometry {
                Button(action: onBiometry) {
                    Label(String(localized: "Usar \(KeyServices.biometryName)"), systemImage: biometryIcon)
                        .typeStyle(.body)
                        .frame(minHeight: Height.touch)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.inkSoft)
            }
        }
        .padding(.horizontal, Space.gutter)
    }
}
