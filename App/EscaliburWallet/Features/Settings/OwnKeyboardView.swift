import SwiftUI

/// Ajustes, Seguranca, Teclado proprio (pedido do dono, 16/10/2026): opcional, desligado
/// por padrao, e sempre ligado no modo reforcado. No topo, o teclado digitando sozinho
/// mostra o que muda: so as letras da lista acendem, a tecla nao mostra balao, e a
/// palavra entra cifrada.
struct OwnKeyboardView: View {
    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    @State private var error: String?
    /// Um pedido de PIN por vez: dois toques em desligar abriam dois (terceira revisao, 02/12/2026).
    @State private var authorizing = false

    private var on: Bool { session.ownKeyboardOn }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // O titulo e o interruptor em cima, a animacao embaixo, e os idiomas logo abaixo
                // dela (pedido do dono, 16/10/2026).
                Text("Safe Keyboard").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.sm)
                Text("As palavras da carteira digitadas num teclado desenhado pela Escalibur, no lugar do teclado do iPhone.")
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle(isOn: Binding(get: { on }, set: { set($0) })) {
                    Text("Usar o Safe Keyboard").typeStyle(.body).foregroundStyle(Palette.ink)
                }
                .tint(Palette.success)
                .disabled(session.hardenedModeOn)
                .padding(.horizontal, Space.md).frame(minHeight: Height.rowCompact)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                    .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
                .accessibilityIdentifier("teclado-proprio")
                .padding(.top, Space.lg)
                if let note = error ?? (session.hardenedModeOn ? String(localized: "No Super Security, o Safe Keyboard fica sempre ligado.") : nil) {
                    Text(note)
                        .typeStyle(.note).foregroundStyle(error == nil ? Palette.inkMuted : Palette.down)
                        .padding(.top, Space.xs)
                        .fixedSize(horizontal: false, vertical: true)
                }

                KeyboardDemo()
                    .padding(.top, Space.lg)
                Text("Ele escreve as palavras em inglês, português, espanhol, francês, italiano e tcheco. Para japonês, chinês ou coreano, o globo do teclado traz o do iPhone.")
                    .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                    .padding(.top, Space.xs)
                    .fixedSize(horizontal: false, vertical: true)
                // Pedido do dono (16/10/2026): menos itens, e o que tranquiliza, dito sem rodeio.
                VStack(alignment: .leading, spacing: Space.md) {
                    point("eye.slash", String(localized: "O teclado do iPhone não vê as letras"),
                          String(localized: "Sem previsão, ditado nem palavra aprendida no dicionário do aparelho. E as palavras nunca saem do iPhone."))
                    point("wifi.slash", String(localized: "Sem internet"),
                          String(localized: "O teclado não tem conexão nenhuma, e a tela das palavras fica sem internet."))
                }
                .padding(Space.base)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
                .padding(.top, Space.lg)

            }
            .padding(.horizontal, Space.gutter)
            .padding(.bottom, Space.lg)
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Ligar e na hora. Desligar entrega o que se digita ao teclado do iPhone, que pode ser de terceiros: pede o PIN, como o
    /// Android (`gravarSafeKeyboard`) e a conferencia do endereco (revisao de 02/12/2026).
    private func set(_ value: Bool) {
        guard !value else { return save(true) }
        guard !authorizing else { return }
        authorizing = true
        Task {
            defer { authorizing = false }
            guard await Self.authorizeDisable(auth, session: session, onRefusal: { error = $0 }) else { return }
            save(false)
        }
    }

    private func save(_ value: Bool) {
        let previous = session.metadata.settings.ownKeyboard
        session.metadata.settings.ownKeyboard = value
        do {
            try session.persist()
            error = nil
        } catch {
            session.metadata.settings.ownKeyboard = previous
            self.error = String(localized: "Não foi possível salvar. Tente de novo.")
        }
    }

    /// O PIN para desligar o Safe Keyboard, nos Ajustes e na folha. Falso quando o dono desiste, o PIN e recusado (o motivo vai
    /// para `onRefusal`) ou o app travou no meio.
    static func authorizeDisable(_ auth: AuthCoordinator, session: AppSession, onRefusal: (String) -> Void) async -> Bool {
        guard session.phase == .unlocked, !session.hardenedModeOn else { return false }
        do {
            guard try await auth.perform(session, reason: String(localized: "Desativar o Safe Keyboard"), presence: .pin, { _ in () }) != nil else {
                return false
            }
        } catch {
            onRefusal(AuthCoordinator.refusalMessage(error) ?? String(localized: "Não foi possível salvar. Tente de novo."))
            return false
        }
        return session.phase == .unlocked
    }

    private func point(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Palette.inkSoft)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Palette.control))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).typeStyle(.row).foregroundStyle(Palette.ink)
                Text(detail).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// O teclado proprio digitando sozinho, em escala: a tecla escurece sem balao, as letras
/// que nao formam palavra apagam, o campo mostra a palavra cifrada, e no fim a sugestao
/// fecha a palavra. Palavras da lista em ingles, nunca uma frase de verdade.
struct KeyboardDemo: View {
    /// O fundo do cartao: o da tela por baixo pede outro tom (a folha ja e `body`).
    var surface = Palette.body
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Com o globo, como na tela de digitar as palavras.
    @State private var model: WordKeyboardModel = {
        let model = WordKeyboardModel()
        model.offersSystemKeyboard = true
        return model
    }()
    @State private var letters = 0
    @State private var word = 0
    @State private var sealed = false

    private static let words = ["abandon", "zebra", "orbit"]
    private let scale: CGFloat = 0.84

    var body: some View {
        VStack(spacing: Space.sm) {
            HStack(spacing: Space.xs) {
                Text(String(format: "%02d", word + 1))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Palette.inkSoft)
                TimelineView(.periodic(from: .now, by: 1.0 / 12)) { context in
                    let tick = Int(context.date.timeIntervalSinceReferenceDate * 12)
                    Text(verbatim: glyphs(sealed ? 4 : letters, tick: reduceMotion ? 0 : tick))
                        .font(.system(size: 15, weight: .medium, design: .monospaced))
                        .foregroundStyle(Palette.inkSoft)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if !sealed, letters > 0 {
                    Text(Self.words[word]).typeStyle(.label).foregroundStyle(Palette.ink)
                        .padding(.horizontal, Space.sm).frame(height: 28)
                        .background(Capsule().fill(Palette.control))
                        .transition(.opacity)
                }
            }
            // Sem contorno: com ele, o campo da animacao parecia algo para tocar.
            .padding(.horizontal, Space.md)
            .frame(height: 44)

            GeometryReader { geo in
                WordKeyboardView(model: model, demo: true)
                    .frame(width: geo.size.width / scale)
                    .scaleEffect(scale, anchor: .topLeading)
            }
            .frame(height: WordKeyboardView.height * scale)
            .allowsHitTesting(false)
        }
        .padding(.vertical, Space.sm)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(surface))
        .accessibilityElement()
        .accessibilityLabel("Animação: o Safe Keyboard digitando uma palavra da lista")
        .task {
            guard !reduceMotion else {
                model.typed = "aban"
                letters = 4
                return
            }
            while !Task.isCancelled {
                for (index, text) in Self.words.enumerated() {
                    word = index
                    sealed = false
                    letters = 0
                    model.typed = ""
                    try? await Task.sleep(for: .milliseconds(700))
                    // Ate a palavra ser a unica da lista com esse comeco, como quem digita de verdade.
                    let stop = min(text.count, max(4, text.count - 2))
                    for letter in text.prefix(stop) {
                        model.pressed = letter
                        try? await Task.sleep(for: .milliseconds(170))
                        model.pressed = nil
                        model.typed.append(letter)
                        withAnimation(.easeOut(duration: 0.15)) { letters += 1 }
                        try? await Task.sleep(for: .milliseconds(150))
                    }
                    try? await Task.sleep(for: .milliseconds(650))
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { sealed = true }
                    model.typed = ""
                    try? await Task.sleep(for: .milliseconds(1100))
                    if Task.isCancelled { return }
                }
            }
        }
    }

    /// Glifos que trocam a cada tique, como a cifra viva da tela de importar.
    private func glyphs(_ count: Int, tick: Int) -> String {
        // Na lingua do app: o texto fixo aparecia em portugues com o app em ingles (23/10/2026).
        guard count > 0 else { return String(localized: "palavra") }
        let alphabet = Array("0123456789ABCDEF")
        return String((0..<count).map { alphabet[Int(PixelFill.noise($0, word, tick) * 16) % 16] })
    }
}

/// O toque em "Safe Keyboard": o que o teclado e, e o botao de desligar. No Super Security ele
/// nao desliga. Onde a tela exige o teclado mesmo com o ajuste desligado (a primeira carteira, a
/// conferencia da copia), desligar nao mudaria nada: no lugar, o teclado do iPhone so nesta tela.
/// Nada do que foi digitado aparece aqui.
struct KeyboardInfoSheet: View {
    /// Onde o teclado esta. Cada uma diz so o que e verdade nela (pedido do dono, 01/12/2026).
    enum Kind {
        /// A grade da frase (importar, escolher, conferir a copia): cifrada e sem internet.
        case phrase
        /// Uma palavra solta (a conferencia depois de anotar): em texto claro, com a rede ligada.
        case word
        /// Um campo de texto qualquer (`SafeTextKeyboard`).
        case text
    }

    @Environment(AppSession.self) private var session
    /// O pedido do PIN para "Desativar". Opcional: a folha aberta de um campo de texto (`SafeTextKeyboard`) e hospedada pelo
    /// UIKit, so com a sessao no ambiente; sem ele, "Desativar" nao aparece (nunca desliga sem o PIN).
    @Environment(AuthCoordinator.self) private var auth: AuthCoordinator?
    var kind: Kind = .phrase
    /// O teclado do iPhone so nesta tela. Nil: a acao nao aparece.
    var onSystemKeyboard: (() -> Void)? = nil
    /// A tela exige o teclado mesmo com o ajuste desligado (a primeira carteira, inclusive escolhendo as palavras; a
    /// conferencia da copia): "Desativar" nao mudaria esta tela, entao nao aparece.
    var forced = false
    let onClose: () -> Void
    @State private var error: String?
    /// Um pedido de PIN por vez: dois toques em "Desativar" abriam dois (terceira revisao, 02/12/2026).
    @State private var authorizing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // A explicacao de antes, a do estilo dos Ajustes, com a animacao do teclado em cima, em todo campo (pedido do
                // dono, 13/12/2026): desde 02/12/2026 o campo de texto abria uma versao sem ela. O que cada ponto diz continua
                // o que e verdade em cada campo (`Kind`).
                KeyboardDemo(surface: Palette.void).padding(.top, Space.md)
                Text("Safe Keyboard").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.lg)
                Text(kind == .text ? String(localized: "Desenhado pelo próprio app para os campos de texto, no lugar do teclado do iPhone.")
                     : String(localized: "Feito para a segurança das palavras: desenhado pelo próprio app, no lugar do teclado do iPhone."))
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: Space.md) {
                    switch kind {
                    case .phrase:
                        point("wifi.slash", String(localized: "Sem conexão com a internet"),
                              String(localized: "O teclado não tem conexão nenhuma, e esta tela inteira fica sem internet."))
                        point("eye.slash", String(localized: "O teclado do iPhone não vê as letras"),
                              String(localized: "Nada de previsão, ditado ou palavra aprendida. E as palavras nunca saem do iPhone."))
                        point("lock.fill", String(localized: "Cifrado na tela"),
                              String(localized: "Na tela, cada letra vira um símbolo que muda. Nada é gravado no iPhone."))
                    case .word:
                        point("eye.slash", String(localized: "O teclado do iPhone não vê as letras"),
                              String(localized: "Nada de previsão, ditado ou palavra aprendida. E as palavras nunca saem do iPhone."))
                        point("wifi.slash", String(localized: "Sem conexão com a internet"),
                              String(localized: "O próprio teclado não tem conexão nenhuma. As teclas escrevem direto no campo do app."))
                    case .text:
                        point("eye.slash", String(localized: "O teclado do iPhone não vê as letras"),
                              String(localized: "Sem previsão, ditado nem palavra aprendida no dicionário do aparelho."))
                        point("wifi.slash", String(localized: "Sem conexão com a internet"),
                              String(localized: "O próprio teclado não tem conexão nenhuma. As teclas escrevem direto no campo do app."))
                    }
                    if kind != .text {
                        Text("As sugestões e as teclas acesas mostram a palavra: digite longe de olhos e câmeras.")
                            .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(Space.base)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.rail))
                .padding(.top, Space.lg)
                if let error { Banner(kind: .failure, title: error).padding(.top, Space.md) }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.bottom, Space.md)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: Space.sm) {
                PrimaryButton(title: String(localized: "Continuar digitando")) { onClose() }
                if session.hardenedModeOn {
                    // Com o Super Security ligado, o Safe Keyboard nao desliga, nem nesta tela
                    // (pedido do dono, 18/10/2026).
                    Text("No Super Security, o Safe Keyboard fica sempre ligado.")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                } else if let onSystemKeyboard {
                    // A tela exige o teclado: desligar o ajuste nao o tiraria daqui. O aviso do globo vem junto.
                    SecondaryButton(title: String(localized: "Usar o teclado do iPhone")) {
                        onClose()
                        onSystemKeyboard()
                    }
                    .accessibilityIdentifier("teclado-sistema-folha")
                    Text("Só para frases em japonês, chinês ou coreano, que o Safe Keyboard não escreve. O teclado do iPhone recebe as letras que você digitar.")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                } else if session.ownKeyboardOn, !forced, auth != nil {
                    SecondaryButton(title: String(localized: "Desativar o Safe Keyboard")) { disable() }
                        .accessibilityIdentifier("teclado-desativar")
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.sm)
            .padding(.bottom, Space.xs)
            .background(Palette.body)
        }
        .presentationDetents([.large])
        .presentationBackground(Palette.body)
        .presentationCornerRadius(Radius.sheet)
    }

    private func disable() {
        // Travado no meio (a folha ainda fechando): nada e gravado. Desligar pede o PIN, como nos Ajustes e no Android (revisao
        // de 02/12/2026).
        guard session.phase == .unlocked, let auth, !authorizing else { return }
        authorizing = true
        Task {
            defer { authorizing = false }
            guard await OwnKeyboardView.authorizeDisable(auth, session: session, onRefusal: { error = $0 }) else { return }
            let previous = session.metadata.settings.ownKeyboard
            session.metadata.settings.ownKeyboard = false
            do {
                try session.persist()
                onClose()
            } catch {
                session.metadata.settings.ownKeyboard = previous
                self.error = String(localized: "Não foi possível salvar. Tente de novo.")
            }
        }
    }

    private func point(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Palette.inkSoft)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Palette.control))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).typeStyle(.row).foregroundStyle(Palette.ink)
                Text(detail).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
