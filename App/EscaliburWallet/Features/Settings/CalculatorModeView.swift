import EscaliburCore
import EscaliburKeys
import SwiftUI

/// A linha "Modo calculadora" em Seguranca: desligado, abre as telas de explicacao e o ligar;
/// ligado, os ajustes do modo e o desligar (projeto, parte B; adendo; ESPECIFICACAO.md §3).
struct CalculatorModeRow: View {
    @Environment(AppSession.self) private var session
    @State private var introOpen = false

    var body: some View {
        Group {
            if session.calculatorMode {
                NavigationLink { CalculatorModeSettingsView() } label: { row }
            } else {
                Button { introOpen = true } label: { row }
            }
        }
        .accessibilityIdentifier("ajustes-calculadora")
        .fullScreenCover(isPresented: $introOpen) { CalculatorIntroFlow(readOnly: false) { introOpen = false } }
    }

    private var row: some View {
        SettingsRow(icon: "plus.forwardslash.minus", title: String(localized: "Modo calculadora"),
                    value: session.calculatorMode ? String(localized: "Ligado")
                        : KeyServices.pinIsPasscode ? String(localized: "Indisponível") : String(localized: "Desligado"))
    }
}

// MARK: Explicacao e ligar

/// As seis etapas antes de ligar ("n de 6"): o modo, o que muda, a escolha do icone, como voltar
/// para a carteira, o que nao fica escondido, e os cuidados com o botao de ligar. `readOnly`:
/// o "Como funciona" do modo ligado, sem a escolha do icone e sem ligar.
struct CalculatorIntroFlow: View {
    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    let readOnly: Bool
    let onDone: () -> Void

    enum Step: Equatable { case mode, changes, icon, getIn, visible, care }

    @State private var step: Step = .mode
    @State private var icon: CalculatorMode.Icon = .orange
    @State private var refusal: Refusal?
    @State private var error: String?
    /// O erro exato do iPhone embaixo da mensagem, so no build de teste (`CalculatorModeError.debugDetail`).
    @State private var errorDetail: String?
    @State private var working = false
    @State private var turnedOn = false

    enum Refusal: Identifiable {
        case notEnrolled, notEnabled
        /// O codigo com letras no lugar do PIN (07/12/2026): a calculadora so digita numeros.
        case passcode
        var id: Self { self }
    }

    private var steps: [Step] { readOnly ? [.mode, .changes, .getIn, .visible, .care] : [.mode, .changes, .icon, .getIn, .visible, .care] }
    private var index: Int { steps.firstIndex(of: step) ?? 0 }

    var body: some View {
        Group {
            if turnedOn {
                CalculatorModeOnView(icon: icon, onDone: onDone)
            } else {
                VStack(spacing: 0) {
                    header
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            content
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, Space.lg)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    footer
                }
            }
        }
        .background(Palette.void.ignoresSafeArea())
        .sheet(item: $refusal) { which in refusalSheet(which) }
    }

    private var header: some View {
        ZStack {
            Text("\(index + 1) de \(steps.count)").typeStyle(.body).foregroundStyle(Palette.inkMuted)
            HStack {
                Button {
                    if index == 0 { onDone() } else { withAnimation(Motion.select) { step = steps[index - 1] } }
                } label: {
                    Image(systemName: "chevron.backward").font(.system(size: 20, weight: .semibold)).foregroundStyle(Palette.ink)
                        .frame(width: Height.touch, height: Height.touch)
                }
                .accessibilityLabel(String(localized: "Voltar"))
                .accessibilityIdentifier("calculadora-explicacao-voltar")
                Spacer()
            }
            .padding(.horizontal, Space.xs)
        }
        .frame(height: Height.bar)
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .mode:
            illustration { CalculatorMiniature(icon: icon) }
            title(String(localized: "Modo calculadora"))
            paragraph(String(localized: "Quando ligado, a Escalibur abre como uma calculadora que faz contas de verdade. A carteira fica atrás dela, e só você sabe como entrar."))
        case .changes:
            illustration {
                HStack(spacing: Space.sm) {
                    appIcon { WalletBadge(size: 60) }
                    Image(systemName: "arrow.right").font(.system(size: 16, weight: .medium)).foregroundStyle(Palette.inkDead)
                    appIcon { CalculatorIconView(icon: icon, size: 60) }
                }
            }
            title(String(localized: "O que muda"))
            rows([
                ("plus.forwardslash.minus", String(localized: "O ícone do app vira uma calculadora. O iPhone mostra um aviso quando o ícone muda. O nome embaixo do ícone continua Escalibur.")),
                ("bell.slash", String(localized: "As notificações param: nada de aviso de recebimento, alerta de preço ou ordem.")),
                ("lock", String(localized: "Ao sair do app, ele trava e volta como calculadora. Ligar o modo muda o bloqueio para “Assim que sair do app”; depois dá para escolher outro tempo. Com a tela do iPhone bloqueada, ele trava na hora, sempre.")),
            ])
        case .icon:
            title(String(localized: "Escolha o ícone"))
            paragraph(String(localized: "Ele aparece na tela de início no lugar do ícone da Escalibur. Dá para trocar depois, com o modo ligado."))
            CalculatorIconGrid(selection: $icon)
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.base)
        case .getIn:
            illustration {
                HStack(spacing: 10) {
                    stepTile { VStack(spacing: Space.xs) { HStack(spacing: 5) { ForEach(0..<6, id: \.self) { _ in Circle().fill(Palette.ink).frame(width: 8, height: 8) } }; Text("PIN").typeStyle(.label).foregroundStyle(Palette.inkSoft) } }
                    arrow
                    stepTile { Text("=").font(.system(size: 34, weight: .light)).foregroundStyle(Palette.ink) }
                    arrow
                    stepTile {
                        VStack(spacing: Space.xs) {
                            Image(systemName: KeyServices.biometryIcon).font(.system(size: 30, weight: .light)).foregroundStyle(Palette.ink)
                            Text(KeyServices.biometryName).typeStyle(.label).foregroundStyle(Palette.inkSoft)
                        }
                    }
                }
            }
            title(String(localized: "Como voltar para a carteira"))
            paragraph(String(localized: "Abra a calculadora e digite o seu PIN antes de qualquer outra tecla. Toque em =. Depois confirme com o \(KeyServices.biometryName)."))
            paragraph(String(localized: "Se errar um dígito, saia do app e volte: a calculadora só aceita o PIN como a primeira coisa digitada."))
            paragraph(String(localized: "Na calculadora, um PIN errado nunca apaga a carteira e não mostra aviso: ela só mostra o número. Só o primeiro número digitado ao abrir a calculadora pode contar como tentativa. As contas que vêm depois nunca contam como erro. Depois de alguns erros seguidos, a calculadora ignora o PIN por um tempo, também sem aviso: 5 segundos, depois 15, depois 1 minuto, e o tempo cresce a cada erro. Enquanto o modo calculadora estiver ligado, o apagar depois de erros fica pausado. Ele volta a valer quando você desligar o modo."))
            if session.hardenedModeOn {
                paragraph(String(localized: "Com o Super Security, a calculadora confere o PIN primeiro e só então pede o \(KeyServices.biometryName). Enviar e ver as palavras continuam pedindo os dois."))
            }
        case .visible:
            illustration { CalculatorHomeMiniature(icon: icon) }
            title(String(localized: "O que não fica escondido"))
            paragraph(String(localized: "O nome Escalibur continua embaixo do ícone, nos Ajustes do iPhone, na busca, na lista de apps, em Bateria e Armazenamento e na App Store. Quem conhece este truque sabe onde olhar. O modo atrapalha uma olhada rápida. Ele não esconde o app de quem procura de verdade."))
        case .care:
            illustration {
                stepTile(size: 112) {
                    VStack(spacing: Space.xs) {
                        Image(systemName: KeyServices.biometryIcon).font(.system(size: 36, weight: .light)).foregroundStyle(Palette.ink)
                        Text("24 h").typeStyle(.row).foregroundStyle(Palette.inkSoft)
                    }
                }
            }
            title(String(localized: "Cuidados"))
            rows([
                (KeyServices.biometryIcon, String(localized: "Se o \(KeyServices.biometryName) mudar ou for apagado, a carteira só abre pela calculadora 24 horas depois, com o PIN.")),
                ("eye", String(localized: "Quem olha por cima vê os números que você digita.")),
                ("square.text.square", String(localized: "Tire o widget da tela, se usar.")),
                ("arrow.turn.down.right", String(localized: "Para desligar: entre na carteira, Ajustes, Segurança, Modo calculadora.")),
            ])
            if let error {
                Text(error).typeStyle(.note).foregroundStyle(Palette.down)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                CalculatorIconFailureDetail(detail: errorDetail)
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        VStack(spacing: Space.xxs) {
            if step == .care {
                if readOnly {
                    PrimaryButton(title: String(localized: "Concluído"), action: onDone)
                } else {
                    PrimaryButton(title: String(localized: "Ligar o modo calculadora"), loading: working) { Task { await turnOn() } }
                        .accessibilityIdentifier("calculadora-ligar")
                    TertiaryButton(title: String(localized: "Agora não"), action: onDone)
                }
            } else {
                PrimaryButton(title: String(localized: "Continuar")) { withAnimation(Motion.select) { step = steps[index + 1] } }
                    .accessibilityIdentifier("calculadora-continuar")
            }
        }
        .padding(.horizontal, Space.gutter)
        .padding(.top, Space.sm)
        .padding(.bottom, Space.xs)
    }

    // MARK: Ligar

    /// Ligar exige a biometria: aparelho sem rosto cadastrado, ou com o Face ID desligado no app,
    /// nao liga (decisao do dono 7). No Super Security o rosto ja e obrigatorio.
    private func turnOn() async {
        error = nil
        errorDetail = nil
        // Com o codigo de letras, o modo fica indisponivel, com a explicacao; nada muda sozinho.
        guard !KeyServices.pinIsPasscode else {
            refusal = .passcode
            return
        }
        guard KeyServices.biometryAvailable else {
            refusal = .notEnrolled
            return
        }
        guard session.hardenedModeOn || session.biometryEnabled else {
            refusal = .notEnabled
            return
        }
        working = true
        defer { working = false }
        let chosen = icon
        do {
            let done: Bool? = try await auth.retrying(reason: String(localized: "Para ligar o modo calculadora."), presence: .pinAndBiometry) { credential in
                try await session.enableCalculatorMode(credential, icon: chosen)
                return true
            }
            if done == true { withAnimation(Motion.fade) { turnedOn = true } }
        } catch RootKeyVault.Failure.biometryNotEnabled {
            refusal = .notEnabled
        } catch {
            self.error = AuthCoordinator.refusalMessage(error)
                ?? (error as? CalculatorModeError)?.errorDescription
                ?? String(localized: "Não foi possível ligar agora. Nada mudou; tente de novo.")
            errorDetail = (error as? CalculatorModeError)?.debugDetail
        }
    }

    private func refusalSheet(_ which: Refusal) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(which == .passcode
                 ? String(localized: "O modo calculadora precisa do PIN de números")
                 : which == .notEnrolled
                 ? String(localized: "Cadastre o \(KeyServices.biometryName) nos Ajustes do iPhone antes de ligar.")
                 : String(localized: "Ligue o \(KeyServices.biometryName) em Ajustes, Segurança, antes de ligar."))
                .typeStyle(.heading).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(which == .passcode
                 ? String(localized: "A calculadora só digita números, e o seu código não é um PIN de 4 ou 6 números. Para usar o modo, troque antes por um PIN de números em Ajustes, Segurança, Mudar o PIN.")
                 : which == .notEnrolled
                 ? String(localized: "No iPhone: Ajustes, \(KeyServices.biometryName) e Código.")
                 : String(localized: "Na calculadora, o PIN e depois o \(KeyServices.biometryName) abrem a carteira."))
                .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
            if which == .notEnrolled {
                // A pagina do app nos Ajustes do iPhone, pela API publica (`openSettingsURLString`): dali o dono volta um nivel ate
                // o Face ID e Codigo. Nada de `App-Prefs:` (a App Store recusa). A folha fecha antes; o app no fundo trava e cobre a
                // tela pelas regras de sempre.
                PrimaryButton(title: String(localized: "Abrir os Ajustes")) {
                    refusal = nil
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .padding(.top, Space.md)
                SecondaryButton(title: String(localized: "Entendi")) { refusal = nil }
            } else {
                PrimaryButton(title: String(localized: "Entendi")) { refusal = nil }
                    .padding(.top, Space.md)
            }
        }
        .padding(.horizontal, Space.gutter)
        .padding(.top, Space.lg)
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents([.height(which == .notEnrolled ? 360 : 300)])
        .presentationDragIndicator(.visible)
        .presentationBackground(Palette.body)
        .presentationCornerRadius(Radius.sheet)
    }

    // MARK: Pecas

    private func title(_ text: String) -> some View {
        Text(text).typeStyle(.title).foregroundStyle(Palette.ink)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Space.gutter).padding(.bottom, 10)
    }

    private func paragraph(_ text: String) -> some View {
        Text(text).typeStyle(.body).foregroundStyle(Palette.inkSoft)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Space.gutter).padding(.bottom, Space.sm)
    }

    private func illustration<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, minHeight: 200)
            .padding(.top, Space.base).padding(.bottom, Space.lg)
    }

    private func rows(_ items: [(String, String)]) -> some View {
        SettingsGroup {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .top, spacing: Space.sm) {
                    Image(systemName: item.0).font(.system(size: 17, weight: .regular)).foregroundStyle(Palette.inkSoft).frame(width: 28)
                    Text(item.1).typeStyle(.body).foregroundStyle(Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, Space.md).padding(.vertical, 14)
            }
        }
        .padding(.top, Space.xxs)
    }

    private func appIcon<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 6) {
            content()
            Text(verbatim: "Escalibur").font(.system(size: 12)).foregroundStyle(Palette.ink)
        }
    }

    private func stepTile<Content: View>(size: CGFloat = 84, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Palette.body)
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
    }

    private var arrow: some View {
        Image(systemName: "arrow.right").font(.system(size: 14, weight: .medium)).foregroundStyle(Palette.inkDead)
    }
}

/// A grade 2 x 2 dos quatro icones (ESPECIFICACAO.md §3): a escolhida com o contorno lima.
struct CalculatorIconGrid: View {
    @Binding var selection: CalculatorMode.Icon

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            ForEach(CalculatorMode.Icon.allCases) { option in
                Button { selection = option } label: {
                    VStack(spacing: 12) {
                        CalculatorIconView(icon: option, size: 84)
                        Text(option.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.ink)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 20).padding(.bottom, 16)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.body))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(selection == option ? Palette.inkMuted : Palette.edge, lineWidth: selection == option ? 2 : 1))
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.name)
                .accessibilityAddTraits(selection == option ? .isSelected : [])
                .accessibilityIdentifier("icone-\(option.rawValue)")
            }
        }
    }
}

/// A calculadora em miniatura, para a primeira tela da explicacao.
struct CalculatorMiniature: View {
    let icon: CalculatorMode.Icon?

    var body: some View {
        CalculatorFace(engine: CalculatorEngine(), icon: icon)
            .frame(width: 390, height: 844)
            .scaleEffect(0.3487)
            .frame(width: 136, height: 294)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Palette.edge, lineWidth: 1))
            .accessibilityHidden(true)
    }
}

/// Um pedaco da tela de inicio: o icone novo com "Escalibur" embaixo, entre icones genericos.
struct CalculatorHomeMiniature: View {
    let icon: CalculatorMode.Icon

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            generic(Color(hex: 0x6E737A))
            VStack(spacing: 6) {
                CalculatorIconView(icon: icon, size: 60)
                Text(verbatim: "Escalibur").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Color(hex: 0xF5F5F6))
            }
            generic(Color(hex: 0x868B92))
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(hex: 0x2F343B)))
        .accessibilityHidden(true)
    }

    private func generic(_ color: Color) -> some View {
        VStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 13.4, style: .continuous).fill(color).frame(width: 60, height: 60)
            Capsule().fill(Color(hex: 0x59606A)).frame(width: 38, height: 7)
        }
    }
}

/// Depois de ligar (e do aviso do iPhone): o resumo, e o atalho para sair e ver a calculadora.
struct CalculatorModeOnView: View {
    @Environment(AppSession.self) private var session
    let icon: CalculatorMode.Icon
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(spacing: 6) {
                        CalculatorIconView(icon: CalculatorMode.icon ?? icon, size: 60)
                        Text(verbatim: "Escalibur").font(.system(size: 12)).foregroundStyle(Palette.ink)
                    }
                    .frame(maxWidth: .infinity, minHeight: 150)
                    Text("Modo calculadora ligado").typeStyle(.title).foregroundStyle(Palette.ink)
                        .padding(.horizontal, Space.gutter).padding(.bottom, 10)
                    Text("Quando você sair do app, ele trava e volta como calculadora.")
                        .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Space.gutter)
                    SettingsGroup {
                        SettingsRow(icon: "circle.grid.3x3", title: String(localized: "Para entrar"), value: String(localized: "PIN e depois ="), chevron: false)
                        SettingsRow(icon: "bell.slash", title: String(localized: "Notificações"), value: String(localized: "Pausadas"), chevron: false)
                        SettingsRow(icon: "lock.rotation", title: String(localized: "Bloquear o app"),
                                    value: AutoLockView.label(session.metadata.settings.autoLockSeconds, calculator: true), chevron: false)
                        HStack(spacing: Space.sm) {
                            CalculatorIconView(icon: CalculatorMode.icon ?? icon, size: 26).frame(width: 28)
                            Text("Ícone").typeStyle(.body).foregroundStyle(Palette.ink)
                            Spacer()
                            Text((CalculatorMode.icon ?? icon).name).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        }
                        .padding(.horizontal, Space.md).frame(minHeight: Height.rowCompact)
                    }
                    .padding(.top, Space.sm)
                }
                .padding(.bottom, Space.lg)
            }
            VStack(spacing: Space.xxs) {
                PrimaryButton(title: String(localized: "Concluído"), action: onDone)
                    .accessibilityIdentifier("calculadora-concluido")
                TertiaryButton(title: String(localized: "Sair e ver a calculadora")) { session.lock() }
                    .accessibilityIdentifier("calculadora-ver")
            }
            .padding(.horizontal, Space.gutter).padding(.bottom, Space.xs)
        }
        .background(Palette.void.ignoresSafeArea())
    }
}

// MARK: Com o modo ligado

/// O modo ligado: o icone, o tempo de bloquear (o mesmo ajuste de "Bloquear o app"), como
/// funciona e o desligar (adendo, 3).
struct CalculatorModeSettingsView: View {
    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    @Environment(\.dismiss) private var dismiss
    @State private var howItWorks = false
    @State private var confirmOff = false
    @State private var lockError: String?
    @State private var error: String?
    @State private var working = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsGroup {
                        SettingsRow(icon: "plus.forwardslash.minus", title: String(localized: "Modo calculadora"), value: String(localized: "Ligado"), chevron: false)
                        NavigationLink { CalculatorIconChangeView() } label: {
                            HStack(spacing: Space.sm) {
                                CalculatorIconView(icon: CalculatorMode.icon ?? .orange, size: 26).frame(width: 28)
                                Text("Ícone").typeStyle(.body).foregroundStyle(Palette.ink)
                                Spacer()
                                Text((CalculatorMode.icon ?? .orange).name).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                                Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                            }
                            .padding(.horizontal, Space.md).frame(minHeight: Height.rowCompact)
                            .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("calculadora-icone")
                    }
                    .padding(.top, Space.md)
                    Text("A Escalibur abre como calculadora. Para entrar, digite o PIN, toque em = e confirme com o \(KeyServices.biometryName).")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Space.gutter).padding(.top, 10)

                    Text("Bloquear o app").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        .padding(.horizontal, Space.gutter).padding(.top, Space.lg).padding(.bottom, Space.xs)
                    AutoLockChoices(error: $lockError)

                    SettingsGroup {
                        Button { howItWorks = true } label: {
                            SettingsRow(icon: "text.alignleft", title: String(localized: "Como funciona"))
                        }
                    }
                    .padding(.top, Space.lg)
                    if let error {
                        Text(error).typeStyle(.note).foregroundStyle(Palette.down)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                    }
                }
                .padding(.bottom, Space.lg)
            }
            SecondaryButton(title: String(localized: "Desligar o modo calculadora")) { confirmOff = true }
                .padding(.horizontal, Space.gutter).padding(.bottom, Space.xs)
                .accessibilityIdentifier("calculadora-desligar")
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle("Modo calculadora")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $howItWorks) { CalculatorIntroFlow(readOnly: true) { howItWorks = false } }
        .sheet(isPresented: $confirmOff) { confirmSheet }
    }

    private var confirmSheet: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Desligar o modo calculadora?").typeStyle(.heading).foregroundStyle(Palette.ink)
            Text("A Escalibur volta a abrir com a tela de PIN, o ícone volta ao normal e o iPhone mostra um aviso da troca de ícone. Os avisos de preço, recebimento e ordem voltam como estavam antes de ligar o modo. O apagar depois de erros volta a valer, se estava ligado.")
                .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: Space.xxs) {
                PrimaryButton(title: String(localized: "Desligar"), loading: working) { Task { await turnOff() } }
                    .accessibilityIdentifier("calculadora-desligar-confirmar")
                TertiaryButton(title: String(localized: "Cancelar")) { confirmOff = false }
            }
            .padding(.top, Space.md)
        }
        .padding(.horizontal, Space.gutter)
        .padding(.top, Space.lg)
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents([.height(440)])
        .presentationDragIndicator(.visible)
        .presentationBackground(Palette.body)
        .presentationCornerRadius(Radius.sheet)
    }

    private func turnOff() async {
        confirmOff = false
        error = nil
        working = true
        defer { working = false }
        do {
            let done: Bool? = try await auth.retrying(reason: String(localized: "Confirme com o PIN e o \(KeyServices.biometryName) para desligar."), presence: .pinAndBiometry) { credential in
                try await session.disableCalculatorMode(credential)
                return true
            }
            if done == true { dismiss() }
        } catch {
            self.error = AuthCoordinator.refusalMessage(error) ?? String(localized: "Não foi possível desligar agora. O modo continua ligado.")
        }
    }
}

/// Trocar o icone com o modo ligado, sem desligar. Trocar mostra de novo o aviso do iPhone.
struct CalculatorIconChangeView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var selection: CalculatorMode.Icon = .orange
    @State private var error: String?
    @State private var errorDetail: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Escolha o ícone").typeStyle(.title).foregroundStyle(Palette.ink)
                        .padding(.horizontal, Space.gutter).padding(.top, Space.xs)
                    CalculatorIconGrid(selection: $selection)
                        .padding(.horizontal, Space.gutter).padding(.top, 18)
                    if let error {
                        Text(error).typeStyle(.note).foregroundStyle(Palette.down)
                            .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                        CalculatorIconFailureDetail(detail: errorDetail)
                    }
                }
            }
            PrimaryButton(title: String(localized: "Usar este ícone")) {
                Task {
                    error = nil
                    errorDetail = nil
                    do {
                        try await session.changeCalculatorIcon(selection)
                        dismiss()
                    } catch {
                        self.error = CalculatorModeError.iconFailed(nil).errorDescription
                        errorDetail = (error as? CalculatorModeError)?.debugDetail
                    }
                }
            }
            .padding(.horizontal, Space.gutter).padding(.bottom, Space.xs)
            .accessibilityIdentifier("calculadora-usar-icone")
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle("Ícone")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { selection = CalculatorMode.icon ?? .orange }
    }
}

/// O erro exato do iPhone ao trocar o icone, embaixo da mensagem de falha, so no build de teste (Debug):
/// texto pequeno, sem traducao, para nos. No Release nao aparece nada.
struct CalculatorIconFailureDetail: View {
    let detail: String?

    var body: some View {
        #if DEBUG
        if let detail {
            Text(verbatim: detail).font(.system(size: 11)).foregroundStyle(Palette.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.horizontal, Space.gutter).padding(.top, Space.xxs)
                .accessibilityIdentifier("calculadora-erro-detalhe")
        }
        #endif
    }
}
