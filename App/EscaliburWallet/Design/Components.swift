import SwiftUI

// MARK: Banner

/// Aviso que fica na pagina ate ser resolvido. Quatro naturezas, e cada uma tem um
/// fundo so: cautela, risco alto, falha, neutro. O risco alto (a leitura do contrato com
/// veredito `high`) usa o vermelho de queda, como a falha, com o triangulo do aviso.
struct Banner: View {
    enum Kind { case caution, risk, failure, neutral }

    let kind: Kind
    let title: String
    var message: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    /// Sem fundo nem contorno, com o icone no meio da altura do texto: o aviso que so explica a
    /// tela, como a conferencia do endereco em todo envio (pedido do dono, 27/10/2026).
    var plain = false
    /// Sem fundo nem contorno, com o icone no alto, ao lado da primeira linha: os avisos de estado da Carteira (sem internet,
    /// saldo nao lido, precos antigos), que tem titulo, mensagem e acao (pedido do dono, 15/12/2026).
    var flat = false

    /// O mesmo aviso sem fundo nem contorno (`flat`).
    func flatStyle() -> Banner {
        var copy = self
        copy.flat = true
        return copy
    }

    var body: some View {
        HStack(alignment: plain ? .center : .top, spacing: Space.sm) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(title).typeStyle(.row).foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let message {
                    Text(message).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let actionTitle, let action {
                    Button(action: action) {
                        Text(actionTitle).typeStyle(.note).fontWeight(.semibold).foregroundStyle(Palette.ink)
                            .frame(minHeight: 32, alignment: .leading)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(plain || flat ? 0 : Space.md)
        .background {
            if !plain, !flat {
                RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                    .fill(background)
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                            .stroke(kind == .neutral ? Palette.edge : .clear, lineWidth: 1)
                    )
            }
        }
    }

    private var icon: String {
        switch kind {
        case .caution, .risk: return "exclamationmark.triangle.fill"
        case .failure: return "xmark.octagon.fill"
        case .neutral: return "info.circle"
        }
    }

    private var iconColor: Color {
        switch kind {
        case .caution: return Palette.caution
        case .risk, .failure: return Palette.down
        case .neutral: return Palette.inkSoft
        }
    }

    private var background: Color {
        switch kind {
        case .caution: return Palette.cautionTint
        case .risk, .failure: return Palette.downTint
        case .neutral: return Palette.body
        }
    }
}

// MARK: Ponto

/// O ponto das telas de aviso ("Remover carteira", "Remover contrato desta conta"): o icone num circulo, o titulo e o
/// detalhe embaixo. O `Ponto` do Android.
struct InfoPoint: View {
    let icon: String
    let title: String
    var detail: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Palette.ink)
                .frame(width: 40, height: 40)
                .background(Circle().fill(Palette.control))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).typeStyle(.row).foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(verbatim: detail).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: Badge de status

struct StatusBadge: View {
    enum Kind { case pending, open, partial, done, closed, failed }

    let kind: Kind
    let text: String
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 6) {
            if kind == .pending {
                Circle().fill(Palette.inkSoft).frame(width: 6, height: 6)
                    .opacity(pulse ? 1 : 0.45)
                    .onAppear {
                        withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true }
                    }
            }
            Text(text).typeStyle(.label)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, Space.xs)
        .frame(height: Height.badge)
        .background(RoundedRectangle(cornerRadius: Radius.badge, style: .continuous).fill(background))
    }

    private var foreground: Color {
        switch kind {
        case .pending: return Palette.inkSoft
        case .open, .partial: return Palette.ink
        case .done: return Palette.up
        case .closed: return Palette.inkMuted
        case .failed: return Palette.down
        }
    }

    private var background: Color {
        switch kind {
        case .pending, .closed: return Palette.rail
        case .open, .partial: return Palette.control
        case .done: return Palette.upTint
        case .failed: return Palette.downTint
        }
    }
}

// MARK: Selecao

/// A selecao do app em vidro liquido (iOS 26), sem cor: o material da vez, um pouco
/// mais claro que o trilho. Antes do iOS 26, material fino com borda clara.
struct SelectionGlass: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if !active {
            content
        } else if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(Color.white.opacity(0.06)).interactive(), in: Capsule(style: .continuous))
        } else {
            content
                .background(Capsule(style: .continuous).fill(.ultraThinMaterial))
                .overlay(Capsule(style: .continuous).stroke(Color.white.opacity(0.18), lineWidth: 1))
        }
    }
}

// MARK: Chip

struct Chip<Leading: View>: View {
    let title: String
    var selected: Bool = false
    /// O que vem antes do texto (as logos dos livros da ordem limite); vazio no resto do app.
    let leading: Leading
    let action: () -> Void

    init(title: String, selected: Bool = false, @ViewBuilder leading: () -> Leading, action: @escaping () -> Void) {
        self.title = title
        self.selected = selected
        self.leading = leading()
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                leading
                Text(title)
                    .typeStyle(.label)
                    .foregroundStyle(selected ? Palette.ink : Palette.inkSoft)
            }
                .padding(.horizontal, Space.sm)
                .frame(height: Height.chip)
                .background {
                    if !selected {
                        Capsule(style: .continuous).stroke(Palette.edge, lineWidth: 1)
                    }
                }
                .modifier(SelectionGlass(active: selected))
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension Chip where Leading == EmptyView {
    init(title: String, selected: Bool = false, action: @escaping () -> Void) {
        self.init(title: title, selected: selected, leading: { EmptyView() }, action: action)
    }
}

// MARK: Aceite

/// A caixa de marcar de um aceite: o dono declara, com um toque, que leu o que esta
/// escrito. O mesmo desenho dos aceites da importacao e do modo reforcado.
struct ConsentCheckbox: View {
    @Binding var checked: Bool
    let text: String
    /// O fundo, o raio e o respiro: `.clear` e respiro 0 deixam so a caixa e o texto na pagina (o aceite do risco alto na troca e o do envio).
    var surface: Color = Palette.body
    var radius: CGFloat = Radius.card
    var inset: CGFloat = Space.md

    var body: some View {
        Button { checked.toggle() } label: {
            HStack(alignment: .top, spacing: Space.sm) {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(checked ? Palette.control : Palette.void)
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(checked ? Palette.inkSoft : Palette.edgeStrong, lineWidth: 1.5))
                    .overlay {
                        if checked {
                            Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(Palette.ink)
                                .transition(.scale(scale: 0.6).combined(with: .opacity))
                        }
                    }
                    .frame(width: 24, height: 24)
                    .padding(.top, 1)
                Text(text)
                    .typeStyle(.note).foregroundStyle(checked ? Palette.ink : Palette.inkSoft)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(inset)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(surface))
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: checked)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: checked)
        .accessibilityValue(checked ? "Marcado" : "Desmarcado")
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}

// MARK: Escolha exclusiva

/// O unico desenho de escolha exclusiva do app ("Imediata | Limite", "12 | 24
/// palavras"): trilho body, segmento de vidro que desliza.
///
/// O segmento e uma capsula so, que vive no trilho e anda ate a opcao escolhida.
/// Antes eram duas capsulas com `matchedGeometryEffect`, uma no fundo de cada botao,
/// inseridas e removidas a cada toque, e o estilo `.plain` apagava o rotulo tocado:
/// com o dedo em cima, o lado tocado apagava e o outro seguia aceso, e na troca a
/// capsula nova nascia no lugar da velha, do outro lado.
struct Segmented<Value: Hashable>: View {
    let options: [(Value, String)]
    @Binding var selection: Value

    private var selectedIndex: Int { options.firstIndex { $0.0 == selection } ?? 0 }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                let (value, title) = options[index]
                Button {
                    withAnimation(Motion.select) { selection = value }
                } label: {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(index == selectedIndex ? Palette.ink : Palette.inkMuted)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SegmentStyle())
                .accessibilityAddTraits(index == selectedIndex ? .isSelected : [])
            }
        }
        .background(alignment: .leading) {
            GeometryReader { proxy in
                let width = proxy.size.width / CGFloat(max(options.count, 1))
                Color.clear
                    .frame(width: width, height: proxy.size.height)
                    .modifier(SelectionGlass(active: true))
                    .offset(x: width * CGFloat(selectedIndex))
            }
            .accessibilityHidden(true)
        }
        .padding(2)
        .background(Capsule(style: .continuous).fill(Palette.body))
        .animation(Motion.select, value: selectedIndex)
        .sensoryFeedback(.selection, trigger: selection)
    }
}

/// Toque sem apagar o rotulo: so um leve encolher, para o lado tocado nunca parecer
/// desmarcado enquanto o dedo esta em cima.
private struct SegmentStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Motion.press, value: configuration.isPressed)
    }
}

// MARK: Titulo de aba

/// O titulo de cada aba, sempre na mesma altura, para o texto nao pular ao trocar.
struct TabTitle<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center) {
            Text(title).typeStyle(.title).foregroundStyle(Palette.ink)
            Spacer()
            trailing
        }
        .frame(height: Height.bar)
        .padding(.horizontal, Space.gutter)
    }
}

extension TabTitle where Trailing == EmptyView {
    init(_ title: String) {
        self.title = title
        self.trailing = EmptyView()
    }
}

// MARK: Busca

struct SearchField: View {
    let prompt: String
    @Binding var text: String
    var surface: Color = Palette.body
    /// Com uma `KeyboardDismissArea` em volta: o foco do campo e onde ele esta, para o
    /// toque fora dele fechar o teclado.
    var focus: FocusState<Bool>.Binding? = nil

    var body: some View {
        HStack(spacing: Space.xs) {
            Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .medium)).foregroundStyle(Palette.inkMuted)
            field
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 16)).foregroundStyle(Palette.inkMuted)
                        .frame(width: 32, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Limpar busca")
            }
        }
        .padding(.leading, Space.md)
        .padding(.trailing, text.isEmpty ? Space.md : Space.xxs)
        .frame(height: 44)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(surface))
        .background {
            if focus != nil {
                GeometryReader { proxy in
                    Color.clear.preference(key: SearchFieldFrameKey.self, value: proxy.frame(in: .named(KeyboardDismissArea.space)))
                }
            }
        }
    }

    @ViewBuilder
    private var field: some View {
        let base = TextField("", text: $text, prompt: Text(prompt).foregroundColor(Palette.inkMuted))
            .typeStyle(.body).foregroundStyle(Palette.ink)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .submitLabel(.search)
        if let focus {
            base.focused(focus).onSubmit { focus.wrappedValue = false }
        } else {
            base
        }
    }
}

/// Onde esta o campo de busca, no espaco da `KeyboardDismissArea`.
struct SearchFieldFrameKey: PreferenceKey {
    static let defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

/// Tocar em qualquer lugar fora do campo de busca fecha o teclado, e rolar tambem. O
/// toque continua valendo para o que estiver embaixo (abrir uma moeda, trocar a ordem);
/// dentro do campo, mexe no texto como sempre.
struct KeyboardDismissArea: ViewModifier {
    static let space = "area-do-teclado"
    var focus: FocusState<Bool>.Binding
    @State private var field: CGRect = .zero

    func body(content: Content) -> some View {
        content
            .coordinateSpace(name: Self.space)
            .onPreferenceChange(SearchFieldFrameKey.self) { frame in
                Task { @MainActor in field = frame }
            }
            .simultaneousGesture(
                SpatialTapGesture(coordinateSpace: .named(Self.space)).onEnded { tap in
                    if focus.wrappedValue, !field.contains(tap.location) { focus.wrappedValue = false }
                }
            )
            .scrollDismissesKeyboard(.immediately)
    }
}

extension View {
    func dismissesKeyboard(_ focus: FocusState<Bool>.Binding) -> some View {
        modifier(KeyboardDismissArea(focus: focus))
    }
}

// MARK: Card

struct Card<Content: View>: View {
    var surface: Color = Palette.body
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                    .fill(surface)
                    .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1))
            )
    }
}

// MARK: Esqueleto

/// A cor do esqueleto. Era `body`, quase o preto da pagina (`void`): a secao parecia vazia, sem nada carregando, e o
/// conteudo pulava (pedido do dono, 17/12/2026). `edgeStrong` aparece no fundo da pagina e no do cartao.
enum Skeleton {
    static let fill = Palette.edgeStrong
}

/// O pulso do esqueleto, de 100% a 50% e de volta em 1,2 s. A animacao fica presa a opacidade: nada de `withAnimation`
/// para sempre, que arrastaria a posicao junto quando a tela entra. Com Reduzir movimento, parado em 70%.
struct SkeletonPulse: ViewModifier {
    @State private var dim = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(reduceMotion ? 0.7 : (dim ? 0.5 : 1))
            .animation(reduceMotion ? nil : .easeInOut(duration: 1.2).repeatForever(autoreverses: true), value: dim)
            .onAppear { if !reduceMotion { dim = true } }
            .accessibilityHidden(true)
    }
}

extension View {
    func skeletonPulse() -> some View { modifier(SkeletonPulse()) }
}

struct SkeletonBar: View {
    var width: CGFloat
    var height: CGFloat = 12
    var fill: Color = Skeleton.fill

    var body: some View {
        RoundedRectangle(cornerRadius: Radius.badge, style: .continuous)
            .fill(fill)
            .frame(width: width, height: height)
            .skeletonPulse()
    }
}

/// O lugar da logo numa linha que ainda carrega: pulsa junto com as barras.
struct SkeletonCircle: View {
    var size: CGFloat = 40
    var fill: Color = Skeleton.fill

    var body: some View {
        Circle().fill(fill).frame(width: size, height: size).skeletonPulse()
    }
}

/// O conteudo que chega no lugar do esqueleto aparece num esmaecer, sem pular. So a opacidade anima: o tamanho chega na
/// hora, entao nada em volta escorrega. `animated` falso (nao houve esqueleto antes): aparece direto.
struct FadeInOnAppear: ViewModifier {
    @State private var shown: Bool

    init(animated: Bool = true) {
        _shown = State(initialValue: !animated)
    }

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .animation(.easeOut(duration: 0.22), value: shown)
            .onAppear { shown = true }
    }
}

extension View {
    func fadesIn(_ animated: Bool = true) -> some View { modifier(FadeInOnAppear(animated: animated)) }
}

// MARK: Aviso que abre

/// O aviso recolhido numa linha com a setinha; um toque abre o porque. O mesmo desenho do
/// aviso das palavras escolhidas (pedido do dono, 17/10/2026).
struct ExpandableCaution: View {
    let title: String
    let message: String
    var identifier: String? = nil
    @State private var open = false

    var body: some View {
        Button { withAnimation(Motion.fade) { open.toggle() } } label: {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.caution)
                    Text(title)
                        .typeStyle(.note).fontWeight(.semibold).foregroundStyle(Palette.ink)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: Space.xs)
                    Image(systemName: "chevron.down").font(.system(size: 12, weight: .bold)).foregroundStyle(Palette.inkSoft)
                        .rotationEffect(.degrees(open ? 180 : 0))
                }
                if open {
                    Text(message)
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 21)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, Space.sm).padding(.vertical, Space.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.caution.opacity(0.12)))
            // Fechando, o texto nao vaza do card durante a animacao.
            .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(open ? String(localized: "aberto") : String(localized: "fechado"))
        .accessibilityIdentifier(identifier ?? "")
    }
}

// MARK: Folha na altura do conteudo

/// A folha do tamanho do que ela mostra, sem o vao vazio que o `.medium` deixava embaixo
/// (pedido do dono, 17/10/2026). Cresce ate a tela inteira se o texto precisar.
private struct FittedSheet: ViewModifier {
    @State private var height: CGFloat = 320

    func body(content: Content) -> some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .frame(maxHeight: .infinity, alignment: .top)
            .presentationDetents([.height(height)])
    }
}

extension View {
    func fittedSheet() -> some View { modifier(FittedSheet()) }
}

/// A folha na altura do conteudo quando o meio dela rola (a folha da ordem limite: no .medium o fim saia cortado e pedia
/// rolagem, pedido do dono, 13/12/2026). A altura e a da folha menos a janela do meio mais o meio inteiro: o topo e o pe
/// ficam como estao, e o meio aparece todo, sem rolar. Passando da tela (tela pequena, texto grande), o sistema para no
/// .large e o meio rola por dentro.
struct FittedScrollSheet<Top: View, Middle: View, Bottom: View>: View {
    private let top: Top
    private let middle: Middle
    private let bottom: Bottom
    @State private var sheet: CGFloat = 0
    @State private var window: CGFloat = 0
    @State private var inner: CGFloat = 0

    init(@ViewBuilder top: () -> Top, @ViewBuilder middle: () -> Middle, @ViewBuilder bottom: () -> Bottom) {
        self.top = top()
        self.middle = middle()
        self.bottom = bottom()
    }

    var body: some View {
        VStack(spacing: 0) {
            top
            ScrollView {
                middle.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { inner = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { window = $0 }
            bottom
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sheet = $0 }
        .presentationDetents([detent])
    }

    /// Antes da primeira medida, o .medium de antes; depois, a altura do que a folha mostra.
    private var detent: PresentationDetent {
        guard sheet > 0, inner > 0 else { return .medium }
        return .height((sheet - window + inner).rounded(.up))
    }
}

// MARK: Cabecalho de folha

struct SheetHeader: View {
    let title: String
    var close: (() -> Void)? = nil
    /// Um botao a mais, antes do fechar, no mesmo desenho (o "+" do Receber).
    var extra: (icon: String, label: String, identifier: String, action: () -> Void)? = nil
    /// Um botao redondo logo depois do titulo, que liga e desliga (o "Todas as carteiras" da lista de carteiras, 17/12/2026):
    /// o mesmo cinza dos controles nos dois estados; ligado, o icone na tinta cheia e um aro fino, sem cor (pedido do dono).
    var beside: RoundToggle? = nil
    /// Antes do titulo, a marca do que a folha mostra (a logo da moeda, em "Todas as carteiras").
    var icon: AnyView? = nil

    struct RoundToggle {
        let icon: String
        let label: String
        let identifier: String
        let on: Bool
        let action: () -> Void
    }

    var body: some View {
        HStack(alignment: .center) {
            if let icon { icon.padding(.trailing, Space.xxs) }
            Text(title).typeStyle(.title).foregroundStyle(Palette.ink)
            if let beside {
                Button(action: beside.action) {
                    Image(systemName: beside.icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(beside.on ? Palette.ink : Palette.inkSoft)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Palette.control))
                        .overlay(Circle().strokeBorder(beside.on ? Palette.edgeStrong : Color.clear, lineWidth: 1))
                        .frame(width: Height.touch, height: Height.touch)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // O aro na mesma mola da pilha de carteiras (pedido do dono, 17/12/2026).
                .animation(.spring(duration: 0.42, bounce: 0.12), value: beside.on)
                .accessibilityLabel(beside.label)
                .accessibilityIdentifier(beside.identifier)
                .accessibilityAddTraits(beside.on ? .isSelected : [])
            }
            Spacer()
            if let extra {
                Button(action: extra.action) {
                    Image(systemName: extra.icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Palette.control))
                        .frame(width: Height.touch, height: Height.touch)
                }
                .accessibilityLabel(extra.label)
                .accessibilityIdentifier(extra.identifier)
            }
            if let close {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.inkSoft)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Palette.control))
                        .frame(width: Height.touch, height: Height.touch)
                }
                .accessibilityLabel("Fechar")
            }
        }
        .padding(.horizontal, Space.gutter)
        .padding(.top, Space.lg)
    }
}

// MARK: Toast

@MainActor
@Observable
final class ToastCenter {
    struct Toast: Equatable, Identifiable {
        enum Kind { case success, failure, info }
        let id = UUID()
        let kind: Kind
        let text: String
    }

    var current: Toast?
    /// A janela propria do aviso, acima de tudo, inclusive de folhas e telas cheias:
    /// desenhado na raiz, o aviso ficava atras da folha de Receber e ninguem via o
    /// "Endereco copiado".
    private var window: UIWindow?

    /// Onde o aviso esta agora, na tela: so ali a janela do aviso recebe toque.
    var toastFrame: CGRect = .zero

    /// O app travou (ou saiu): o aviso sai na hora, sem animacao. A janela dele fica acima da tela de bloqueio e da
    /// calculadora, e o texto ("Endereco copiado", "Escalibur Cold adicionada") nao pode aparecer por cima delas.
    func clearNow() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { current = nil }
    }

    /// Arrastado para cima: sai na hora.
    func dismiss(_ id: UUID) {
        guard current?.id == id else { return }
        withAnimation(.easeIn(duration: 0.18)) { current = nil }
    }

    func show(_ text: String, kind: Toast.Kind = .success) {
        attachWindow()
        let toast = Toast(kind: kind, text: text)
        withAnimation(Motion.toastIn) { current = toast }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            if current?.id == toast.id {
                withAnimation(.easeIn(duration: 0.2)) { current = nil }
            }
        }
    }
}

extension ToastCenter {
    fileprivate func attachWindow() {
        guard window == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let host = UIHostingController(rootView: ToastLayer(center: self))
        host.view.backgroundColor = .clear
        let overlay = PassthroughWindow(windowScene: scene)
        overlay.toasts = self
        overlay.windowLevel = .normal + 1
        overlay.rootViewController = host
        overlay.overrideUserInterfaceStyle = .dark
        overlay.isHidden = false
        window = overlay
    }
}

/// Janela do aviso: so o proprio aviso recebe toque (para arrastar e tirar); fora dele,
/// tudo segue para o app embaixo.
private final class PassthroughWindow: UIWindow {
    weak var toasts: ToastCenter?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let toasts, toasts.current != nil, toasts.toastFrame.contains(point) else { return nil }
        return super.hitTest(point, with: event)
    }
}

private struct ToastLayer: View {
    let center: ToastCenter

    var body: some View {
        // No alto da tela: por cima de folhas, o rodape e onde ficam os botoes de acao.
        ZStack(alignment: .top) {
            Color.clear
            if let toast = center.current {
                ToastView(toast: toast) { center.dismiss(toast.id) }
                    .padding(.top, Space.xs)
                    .background {
                        GeometryReader { proxy in
                            Color.clear
                                .onAppear { center.toastFrame = proxy.frame(in: .global) }
                                .onChange(of: proxy.frame(in: .global)) { _, frame in center.toastFrame = frame }
                        }
                    }
            }
        }
        .ignoresSafeArea(.keyboard)
    }
}

struct ToastView: View {
    let toast: ToastCenter.Toast
    var onDismiss: (() -> Void)? = nil
    @State private var drag: CGFloat = 0

    var body: some View {
        HStack(spacing: Space.sm) {
            Image(systemName: icon).font(.system(size: 17, weight: .semibold)).foregroundStyle(color)
            Text(toast.text).typeStyle(.body).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
        .frame(minHeight: 48)
        .background(
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .fill(Palette.rail)
                .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1))
                .shadow(color: .black.opacity(0.5), radius: 24, y: 8)
        )
        .padding(.horizontal, Space.gutter)
        // Segue o dedo para cima; para baixo, so cede um pouco. Solto alto o bastante (ou
        // jogado para cima), sai.
        .offset(y: drag)
        .gesture(
            DragGesture(minimumDistance: 4)
                .onChanged { value in
                    let dy = value.translation.height
                    drag = dy < 0 ? dy : dy / 5
                }
                .onEnded { value in
                    if value.translation.height < -24 || value.predictedEndTranslation.height < -60 {
                        onDismiss?()
                    } else {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { drag = 0 }
                    }
                }
        )
        .accessibilityAction(named: "Fechar aviso") { onDismiss?() }
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var icon: String {
        switch toast.kind {
        case .success: return "checkmark.circle.fill"
        case .failure: return "xmark.circle.fill"
        case .info: return "info.circle"
        }
    }

    private var color: Color {
        switch toast.kind {
        case .success: return Palette.up
        case .failure: return Palette.down
        case .info: return Palette.inkSoft
        }
    }
}

// MARK: Pontos de sigilo

/// O que aparece no lugar de um valor quando os saldos estao ocultos.
enum Redaction {
    static let fiat = "R$ ••••••"
    static let short = "••••"
}

// MARK: Faixa da barra de status

extension View {
    /// Nas abas sem barra de navegacao, o conteudo rolado passaria por baixo do
    /// relogio e da bateria. A faixa da barra de status leva o fundo da tela, chapado,
    /// e o conteudo some por baixo dela como numa barra de verdade.
    func statusBarBackdrop() -> some View {
        safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: 0).background(Palette.void.ignoresSafeArea(edges: .top))
        }
    }
}

// MARK: Alertas

extension View {
    /// O alerta com os botoes em branco (pedido do dono, 22/10/2026): o alerta pega a cor de
    /// destaque de onde e aberto, e a tela continua com o lima por dentro.
    func whiteAlert<Actions: View, Message: View>(_ title: LocalizedStringKey, isPresented: Binding<Bool>,
                                                  @ViewBuilder actions: () -> Actions, @ViewBuilder message: () -> Message) -> some View {
        tint(Palette.accent)
            .alert(title, isPresented: isPresented, actions: actions, message: message)
            .tint(Palette.ink)
    }

    func whiteAlert<T, Actions: View, Message: View>(_ title: LocalizedStringKey, isPresented: Binding<Bool>, presenting data: T?,
                                                     @ViewBuilder actions: (T) -> Actions, @ViewBuilder message: (T) -> Message) -> some View {
        tint(Palette.accent)
            .alert(title, isPresented: isPresented, presenting: data, actions: actions, message: message)
            .tint(Palette.ink)
    }
}
