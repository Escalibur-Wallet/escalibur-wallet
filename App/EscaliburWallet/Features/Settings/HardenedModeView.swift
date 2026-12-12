import EscaliburChains
import EscaliburCore
import EscaliburKeys
import SwiftUI

/// Modo reforcado (docs/seguranca.md §2.6): abrir o app, assinar e ver as palavras pedem o
/// PIN e o Face ID juntos, e o "juntos" e da criptografia. "Quando o Face ID mudar" escolhe o
/// que um rosto novo faz: continuar normal (o padrao), esperar 24 horas ou bloquear as
/// carteiras. O preco do bloqueio so aparece na tela dele, antes de escolher.
struct HardenedModeView: View {
    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    @Environment(ToastCenter.self) private var toasts
    @State private var enabling = false
    @State private var working = false
    @State private var message: String?
    /// O modo visto pelo cofre, relido depois de ligar e de desligar: o cofre nao e
    /// observavel, e a tela ficava com o estado de antes.
    @State private var on = KeyServices.root.securityMode == .hardened
    /// O Face ID visto pela chave, relido depois de cada mudanca. Ligar daqui mesmo
    /// (pedido do dono, 16/10/2026): o modo reforcado nasce dele.
    @State private var biometryOn = KeyServices.root.isBiometryEnabled
    @State private var biometryPIN = false
    @State private var backingUp: WalletMeta?
    /// Ligado, a politica que vale; desligado, a escolhida para ligar (o padrao, continuar
    /// normal). O aceite do bloqueio dado na tela dele vai junto para o fluxo de ligar.
    @State private var faceChange = KeyServices.root.hardenedFaceChange ?? .continue
    @State private var lockAccepted = false

    private var phraseWallets: [WalletMeta] { session.metadata.wallets.filter { !$0.isWatchOnly } }
    private var missingBackup: WalletMeta? { phraseWallets.first { !$0.hasBackup } }
    private var ready: Bool { biometryOn && missingBackup == nil && !phraseWallets.isEmpty }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HardenedEmblem(joined: on)
                    .frame(maxWidth: .infinity)
                    .padding(.top, Space.xs)
                // O titulo no centro, embaixo do emblema (pedido do dono, 17/10/2026).
                VStack(spacing: Space.xs) {
                    Text("Super Security").typeStyle(.title).foregroundStyle(Palette.ink)
                    // So a etiqueta de ligado: a de "Desligado" saiu (pedido do dono, 18/10/2026).
                    if on { status }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, Space.md)
                Text("O PIN e o \(KeyServices.biometryName) juntos para abrir o app, enviar, trocar e ver as palavras. Nenhum dos dois sozinho abre nada: é a própria cifra das carteiras que pede os dois.")
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.sm)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .fixedSize(horizontal: false, vertical: true)
                if on, session.hardenedHold > 0 {
                    Banner(kind: .caution, title: AuthCoordinator.hardenedHoldMessage(session.hardenedHold))
                        .padding(.top, Space.md)
                        .accessibilityIdentifier("reforcado-espera")
                }

                section(String(localized: "O que muda"))
                VStack(alignment: .leading, spacing: Space.md) {
                    point("person.badge.key", String(localized: "Quem viu só o seu PIN não abre o app nem envia nada sem o seu rosto."))
                    point("keyboard", String(localized: "As palavras passam a ser digitadas no Safe Keyboard: o teclado do iPhone não vê as letras."))
                    point("hand.raised", String(localized: "Um \(KeyServices.biometryName) que não confirma não conta como tentativa: só o PIN errado conta."))
                    point(KeyServices.biometryIcon, faceChange.consequence)
                }
                .padding(Space.base)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))

                // A linha da politica: o valor, e a tela das tres opcoes. Ligado com o cabecalho
                // ilegivel, o cofre nao diz qual vale, e a linha some.
                if !on || session.hardenedFaceChange != nil {
                    NavigationLink {
                        HardenedFaceChangeView(choice: $faceChange, lockAccepted: $lockAccepted, on: on, wallets: phraseWallets)
                    } label: { faceChangeRow }
                    .buttonStyle(.plain)
                    .padding(.top, Space.md)
                    .accessibilityIdentifier("reforcado-politica")
                }

                if on {
                    Label("Ligado neste iPhone", systemImage: "checkmark.circle.fill")
                        .typeStyle(.row).foregroundStyle(Palette.success).padding(.top, Space.lg)
                } else {
                    section(String(localized: "Para ligar"))
                    VStack(spacing: 0) {
                        biometryRow
                        backupRow
                    }
                    .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
                }

                Text("Deixe ligados, nos Ajustes do iPhone, \"Exigir atenção para o \(KeyServices.biometryName)\" e a Proteção de Aparelho Roubado, com o atraso de segurança em Sempre.")
                    .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.md)
                    .fixedSize(horizontal: false, vertical: true)
                if let message { Banner(kind: .failure, title: message).padding(.top, Space.md) }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.vertical, Space.md)
        }
        .safeAreaInset(edge: .bottom) {
            ActionFooter {
                if on {
                    SecondaryButton(title: String(localized: "Desligar o Super Security")) { Task { await disable() } }
                        .accessibilityIdentifier("reforcado-desligar")
                } else {
                    PrimaryButton(title: String(localized: "Ligar o Super Security"), enabled: ready, loading: working) {
                        // A espera do A1 recusa antes do fluxo de ligar.
                        do {
                            try AuthCoordinator.checkPINAndBiometry()
                            // A protecao extra do cofre parou neste aparelho: o cofre recusaria depois das palavras e do
                            // PIN. A frase vem antes.
                            guard !KeyServices.root.postQuantumHeldBack else {
                                message = AuthCoordinator.postQuantumHeldHardenedMessage
                                return
                            }
                            message = nil
                            enabling = true
                        } catch {
                            message = AuthCoordinator.refusalMessage(error) ?? String(localized: "Não foi possível ligar agora.")
                        }
                    }
                        .accessibilityIdentifier("reforcado-ligar")
                }
            }
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .fullScreenCover(isPresented: $enabling) {
            HardenedEnableFlow(wallets: phraseWallets, faceChange: faceChange, lockAccepted: lockAccepted) { done in
                enabling = false
                reload()
                if done { toasts.show(String(localized: "Super Security ligado.")) }
            }
        }
        .fullScreenCover(isPresented: $biometryPIN, onDismiss: { biometryOn = KeyServices.root.isBiometryEnabled }) {
            EnableBiometrySheet { biometryPIN = false }
        }
        .fullScreenCover(item: $backingUp) { wallet in BackupNowFlow(wallet: wallet) { backingUp = nil } }
    }

    /// O modo, o Face ID e a politica como o cofre ve agora: o cofre nao e observavel.
    private func reload() {
        on = KeyServices.root.securityMode == .hardened
        biometryOn = KeyServices.root.isBiometryEnabled
        if on, let current = KeyServices.root.hardenedFaceChange { faceChange = current }
        if on { lockAccepted = false }
        session.refreshHardenedHold()
    }

    /// "Quando o Face ID mudar", com o valor que vale.
    private var faceChangeRow: some View {
        HStack(spacing: Space.sm) {
            requirementIcon(faceChange.icon, met: nil)
            Text("Quando o \(KeyServices.biometryName) mudar").typeStyle(.row).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Space.xs)
            Text(faceChange.title).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                .multilineTextAlignment(.trailing)
            Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
        }
        .padding(.horizontal, Space.md).padding(.vertical, Space.sm)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
        .contentShape(Rectangle())
    }

    private var status: some View {
        HStack(spacing: 6) {
            Circle().fill(on ? Palette.success : Palette.inkMuted).frame(width: 7, height: 7)
            Text(on ? String(localized: "Ligado") : String(localized: "Desligado")).typeStyle(.label)
                .foregroundStyle(on ? Palette.ink : Palette.inkSoft)
        }
        .padding(.horizontal, Space.sm).frame(height: 28)
        .background(Capsule().fill(Palette.control))
    }

    private func section(_ title: String) -> some View {
        Text(title).typeStyle(.row).foregroundStyle(Palette.ink)
            .padding(.top, Space.lg).padding(.bottom, Space.xs)
    }

    /// O Face ID ligado ou desligado daqui mesmo, como em Seguranca: ligar pede o PIN e
    /// confere o rosto; desligar pede o PIN e o rosto (A1).
    private var biometryRow: some View {
        HStack(spacing: Space.sm) {
            requirementIcon(KeyServices.biometryIcon, met: biometryOn)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(KeyServices.biometryName) neste app").typeStyle(.row).foregroundStyle(Palette.ink)
                Text(biometryOn ? String(localized: "Ligado") : (KeyServices.biometryAvailable
                     ? String(localized: "O Super Security nasce dele.")
                     : String(localized: "Cadastre um rosto nos Ajustes do iPhone antes.")))
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Space.xs)
            Toggle("", isOn: Binding(get: { biometryOn }, set: { value in
                if value { biometryPIN = true } else { Task { await turnBiometryOff() } }
            }))
            .labelsHidden()
            .tint(Palette.success)
            .disabled(!KeyServices.biometryAvailable)
            .accessibilityLabel(Text("\(KeyServices.biometryName)"))
            .accessibilityIdentifier("reforcado-face-id")
        }
        .padding(.horizontal, Space.md).padding(.vertical, Space.sm)
    }

    private var backupRow: some View {
        HStack(spacing: Space.sm) {
            requirementIcon("doc.text", met: missingBackup == nil && !phraseWallets.isEmpty)
            VStack(alignment: .leading, spacing: 2) {
                Text(missingBackup.map { String(localized: "Cópia de \($0.name) conferida") } ?? String(localized: "Cópia de todas as carteiras conferida"))
                    .typeStyle(.row).foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(missingBackup == nil ? String(localized: "Pronto") : String(localized: "No Super Security, a cópia é o único caminho de volta."))
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Space.xs)
            if let missingBackup {
                Button { backingUp = missingBackup } label: {
                    Text("Gravar agora").typeStyle(.label).foregroundStyle(Palette.ink)
                        .padding(.horizontal, Space.sm).frame(height: 32)
                        .background(Capsule().fill(Palette.control))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("reforcado-gravar")
            }
        }
        .padding(.horizontal, Space.md).padding(.vertical, Space.sm)
    }

    private func requirementRow(icon: String, met: Bool?, title: String, detail: String) -> some View {
        HStack(spacing: Space.sm) {
            requirementIcon(icon, met: met)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).typeStyle(.row).foregroundStyle(Palette.ink)
                Text(detail).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.md).padding(.vertical, Space.sm)
    }

    /// O icone do requisito, com o selo de pronto no canto quando ele ja vale.
    private func requirementIcon(_ icon: String, met: Bool?) -> some View {
        Image(systemName: icon)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Palette.ink)
            .frame(width: 36, height: 36)
            .background(Circle().fill(Palette.control))
            .overlay(alignment: .bottomTrailing) {
                if met == true {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Palette.success)
                        .background(Circle().fill(Palette.body).padding(1))
                        .offset(x: 3, y: 3)
                }
            }
    }

    /// Desligar pede o PIN e o rosto (A1), como em Seguranca.
    private func turnBiometryOff() async {
        message = nil
        do {
            _ = try await auth.retrying(reason: String(localized: "Desligar o \(KeyServices.biometryName)"), presence: .pinAndBiometry) { credential in
                try await session.disableBiometry(credential)
            }
        } catch {
            message = AuthCoordinator.refusalMessage(error)
        }
        biometryOn = KeyServices.root.isBiometryEnabled
    }

    private func disable() async {
        message = nil
        // Na espera de "Esperar 24 horas", desligar espera: recusa antes do teclado.
        do {
            try KeyServices.root.checkHardenedAllowed()
        } catch {
            message = AuthCoordinator.refusalMessage(error)
            return
        }
        // O Super Security terminando a passagem para o formato novo: desligar espera o reinicio. A frase vem antes do PIN e
        // do rosto.
        if let settling = AuthCoordinator.hardenedSettlingNotice {
            message = settling
            return
        }
        guard case .hardened(let pin, _)? = await auth.credential(reason: String(localized: "Desligar o Super Security")) else { return }
        working = true
        defer { working = false }
        defer { reload() }
        do {
            let calculator = session.calculatorMode
            let restored = try await session.disableHardened(pin: pin)
            // Ligar de novo comeca do padrao.
            faceChange = .continue
            if calculator, !restored, session.calculatorMode {
                // A chave nova do rosto falhou sem o dono recusar nada: o modo calculadora fica (a calculadora mostra a tela
                // que explica antes de abrir so com o PIN), e o erro aparece aqui.
                toasts.show(String(localized: "Super Security desligado. O \(KeyServices.biometryName) não pôde ser religado por um erro deste iPhone, e o modo calculadora continua ligado; ligue de novo em Segurança."))
            } else if calculator, !session.calculatorMode {
                // O modo calculadora promete PIN e rosto: sem o Face ID religado, ele saiu junto (revisao final, P2).
                toasts.show(String(localized: "Super Security desligado. O \(KeyServices.biometryName) ficou desligado, e o modo calculadora foi desligado junto; ligue os dois de novo em Segurança."))
            } else {
                toasts.show(restored ? String(localized: "Super Security desligado. O \(KeyServices.biometryName) continua ligado.")
                            : String(localized: "Super Security desligado. O \(KeyServices.biometryName) ficou desligado; ligue de novo em Segurança."))
            }
        } catch RootKeyVault.Failure.wrongPIN(let remaining) {
            message = AuthCoordinator.wrongPINMessage(remaining)
        } catch RootKeyVault.Failure.biometryNotConfirmed(let remaining) {
            message = AuthCoordinator.faceNotConfirmedMessage(remaining)
        } catch {
            message = AuthCoordinator.refusalMessage(error) ?? String(localized: "Não foi possível desligar agora. O Super Security continua ligado.")
        }
    }

    private func point(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Palette.ink)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Palette.control))
            Text(text).typeStyle(.body).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 5)
        }
    }
}

/// O emblema do modo reforcado: o PIN e o rosto, dois discos que se encontram e travam
/// com o cadeado no meio. Desligado, eles se aproximam e se afastam devagar; ligado,
/// ficam juntos. Tambem no alto de "Antes de ligar" (pedido do dono, 18/10/2026).
struct HardenedEmblem: View {
    let joined: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var together = false

    var body: some View {
        let close = joined || together
        ZStack {
            disc("circle.grid.3x3.fill").offset(x: close ? -30 : -50)
            disc(KeyServices.biometryIcon).offset(x: close ? 30 : 50)
            Image(systemName: "lock.fill")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(Palette.ink)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Palette.edgeStrong))
                .overlay(Circle().stroke(Palette.void, lineWidth: 3))
                .scaleEffect(close ? 1 : 0.5)
                .opacity(close ? 1 : 0)
        }
        .frame(width: 200, height: 100)
        .accessibilityHidden(true)
        .task(id: joined) {
            guard !joined, !reduceMotion else { together = false; return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(900))
                withAnimation(.spring(response: 0.55, dampingFraction: 0.72)) { together = true }
                try? await Task.sleep(for: .milliseconds(2200))
                withAnimation(.easeInOut(duration: 0.6)) { together = false }
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: together) { _, new in new }
    }

    private func disc(_ icon: String) -> some View { HardenedDisc(icon: icon) }
}

/// Um disco do emblema: o PIN ou o rosto. A animacao de "Bloquear as carteiras" usa os
/// mesmos, com o contorno de aviso no rosto que nao e o do dono.
struct HardenedDisc: View {
    let icon: String
    var size: CGFloat = 76
    var tint: Color = Palette.ink
    var ring: Color = Palette.void

    var body: some View {
        Circle()
            .fill(Palette.control)
            .frame(width: size, height: size)
            .overlay(Circle().stroke(ring, lineWidth: 3))
            .overlay {
                Image(systemName: icon).font(.system(size: size * 0.34, weight: .medium)).foregroundStyle(tint)
            }
    }
}

/// Ligar: a copia conferida de todas as carteiras (a tela principal confere), a politica de
/// quando o Face ID mudar (o aceite do preco so com o bloqueio), e o PIN e o rosto. Ligar nao
/// pede mais digitar a frase de cada carteira de novo (pedido do dono, 17/10/2026): vale a
/// copia ja conferida, palavra por palavra, quando a carteira foi criada ou gravada. Dentro
/// do cofre, antes do rk.and existir, so a passphrase gravada fora de NFKD por uma versao
/// anterior recusa (segunda revisao, N1).
struct HardenedEnableFlow: View {
    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    let wallets: [WalletMeta]
    let onClose: (Bool) -> Void

    @State private var faceChange: RootKeyVault.HardenedFaceChange
    /// O aceite do bloqueio: so existe com "Bloquear as carteiras".
    @State private var accepted: Bool
    @State private var locking = false
    @State private var working = false
    @State private var message: String?
    /// A folha das tres opcoes, aberta pela linha "Quando o Face ID mudar".
    @State private var choosing = false
    /// A opcao tocada na folha: vale quando ela fecha (o bloqueio abre a tela dele por cima).
    @State private var picked: RootKeyVault.HardenedFaceChange?
    /// Muda quando a ativacao para com aviso: o deslizar volta ao comeco.
    @State private var attempt = 0
    /// Com "Bloquear as carteiras", as palavras de cada carteira, digitadas antes do PIN para o
    /// cofre conferir: o papel passa a ser o unico caminho de volta (auditoria 6, A6-04).
    @State private var phrases: [HardenedPhraseCheck] = []
    @State private var typingWords = false
    /// As palavras vieram todas: ao fechar a tela delas, segue para o PIN.
    @State private var resume = false

    init(wallets: [WalletMeta], faceChange: RootKeyVault.HardenedFaceChange, lockAccepted: Bool, onClose: @escaping (Bool) -> Void) {
        self.wallets = wallets
        self.onClose = onClose
        _faceChange = State(initialValue: faceChange)
        _accepted = State(initialValue: faceChange == .lock && lockAccepted)
    }

    private var ready: Bool { faceChange != .lock || accepted }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    consent
                    if let message { Banner(kind: .failure, title: message).padding(.top, Space.md) }
                }
                .padding(.horizontal, Space.gutter)
                .padding(.vertical, Space.md)
            }
            .safeAreaInset(edge: .bottom) {
                ActionFooter {
                    // O deslizar de pixels (pedido do dono, 18/10/2026).
                    SlideToConfirm(title: String(localized: "Ligar o Super Security"), enabled: ready && !working) { Task { await enable() } }
                        .id(attempt)
                        .accessibilityIdentifier("reforcado-confirmar")
                }
            }
            .background(Palette.void.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { onClose(false) } label: {
                        Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                    }
                    .disabled(working)
                    .accessibilityLabel("Fechar")
                }
            }
        }
        .interactiveDismissDisabled()
        .sheet(isPresented: $choosing, onDismiss: {
            if let picked { choose(picked) }
            picked = nil
        }) {
            NavigationStack {
                ScrollView {
                    HardenedFaceChangeOptions(choice: faceChange) { policy in
                        picked = policy
                        choosing = false
                    }
                    .padding(.horizontal, Space.gutter)
                    .padding(.vertical, Space.md)
                }
                .background(Palette.void.ignoresSafeArea())
                .navigationTitle(String(localized: "Quando o \(KeyServices.biometryName) mudar"))
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium, .large])
            .presentationBackground(Palette.void)
        }
        // "Bloquear as carteiras" escolhido aqui: a tela dele, com a animacao e o aceite, que
        // vale como o aceite de ligar.
        .fullScreenCover(isPresented: $locking) {
            HardenedLockFlow(on: false, wallets: wallets) { done in
                locking = false
                if done {
                    faceChange = .lock
                    accepted = true
                }
            }
        }
        .fullScreenCover(isPresented: $typingWords, onDismiss: {
            if resume {
                resume = false
                Task { await enable() }
            } else {
                attempt += 1
            }
        }) {
            HardenedPhraseEntry(wallets: wallets) { checks in
                forget()
                if let checks {
                    phrases = checks
                    resume = checks.count == wallets.count
                }
                typingWords = false
            }
        }
        .onDisappear { forget() }
        // Sair do app ou travar: as frases e passphrases digitadas saem zeradas (05/11/2026). Com o Super Security ligando
        // noutra thread, a conferencia ja tirou as dela da tela e as zera quando termina.
        .onReceive(NotificationCenter.default.publisher(for: SecureInputField.wipeAll)) { _ in forget() }
    }

    static func wordCount(_ wallet: WalletMeta) -> Int {
        if case .phrase(let count) = wallet.kind { return count }
        return 12
    }

    /// O ultimo passo: o resumo do que o Super Security faz e a politica, numa linha que abre as
    /// tres opcoes (pedido do dono, 18/10/2026: antes, as tres opcoes inteiras aqui); so com o
    /// bloqueio, o aceite do preco.
    private var consent: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            // Os dois discos, o PIN e o rosto, se juntando no cadeado (pedido do dono, 18/10/2026).
            HardenedEmblem(joined: false).frame(maxWidth: .infinity)
            Text("Antes de ligar").typeStyle(.title).foregroundStyle(Palette.ink)
                .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: Space.md) {
                summary("lock.shield", String(localized: "Abrir o app, enviar, trocar e ver as palavras pedem o PIN e o \(KeyServices.biometryName). Nenhum dos dois sozinho abre nada."))
                summary("keyboard", String(localized: "As palavras passam a ser digitadas sempre no Safe Keyboard."))
                summary("hand.raised", String(localized: "Um \(KeyServices.biometryName) que não confirma não conta como tentativa: só o PIN errado conta."))
            }
            .padding(Space.base)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
            Button { choosing = true } label: {
                HStack(spacing: Space.sm) {
                    Image(systemName: faceChange.icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(faceChange == .lock || faceChange == .wait ? Color.white : Palette.ink)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(faceChange == .lock ? Palette.down : (faceChange == .wait ? Palette.success : Palette.control)))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Quando o \(KeyServices.biometryName) mudar").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        Text(faceChange.title).typeStyle(.row).foregroundStyle(Palette.ink)
                    }
                    Spacer(minLength: Space.xs)
                    Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                }
                .padding(Space.md)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("reforcado-antes-politica")
            if faceChange == .wait { HardenedWaitNote() }
            if faceChange == .lock {
                ConsentCheckbox(checked: $accepted, text: HardenedLockFlow.consentText)
                    .accessibilityIdentifier("reforcado-aceite")
            }
            Text(faceChange == .lock
                 ? String(localized: "Depois, as palavras de cada carteira, e o PIN e o \(KeyServices.biometryName) duas vezes: uma para abrir, outra para conferir o modo novo antes de valer.")
                 : String(localized: "Depois, o PIN e o \(KeyServices.biometryName) duas vezes: uma para abrir, outra para conferir o modo novo antes de valer."))
                .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func summary(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Palette.inkSoft)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Palette.control))
            Text(text).typeStyle(.note).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
        }
    }

    private func choose(_ policy: RootKeyVault.HardenedFaceChange) {
        guard policy != faceChange else { return }
        message = nil
        if policy == .lock {
            locking = true
            return
        }
        faceChange = policy
        accepted = false
        forget()
    }

    private func forget() {
        phrases.forEach { $0.secret.wipe() }
        phrases = []
        // Sem frases, ligar nao retoma sozinho: a entrada fechada pela saida do app nao reabre na volta.
        resume = false
    }

    private func enable() async {
        message = nil
        defer { if message != nil { attempt += 1 } }
        // O que os metadados ja dizem recusa antes das palavras e do PIN (o cofre recusa de novo la dentro).
        if let refused = HardenedPhraseCheck.refusal(wallets) {
            message = refused
            return
        }
        // Sem carteira com palavras nao ha papel a conferir: a conferencia recusaria depois do PIN, sem dizer por que.
        if faceChange == .lock, wallets.isEmpty {
            message = String(localized: "Não há carteira com palavras neste iPhone para conferir. Adicione a carteira antes de escolher Bloquear as carteiras.")
            return
        }
        if faceChange == .lock, phrases.count < wallets.count {
            typingWords = true
            return
        }
        guard case .pin(let pin)? = await auth.credential(reason: String(localized: "Ligar o Super Security"), forcePIN: true) else {
            // Sem o PIN, as frases nao ficam esperando: ligar de novo pede as palavras de novo (como no Android).
            forget()
            attempt += 1
            return
        }
        // De novo, depois do PIN: sair do app enquanto ele era digitado zera as frases (05/11/2026), e "Bloquear as carteiras"
        // nunca liga sem a de cada carteira conferida.
        if faceChange == .lock, Set(phrases.map(\.id)) != Set(wallets.map(\.id)) {
            pin.wipe()
            forget()
            attempt += 1
            return
        }
        // As frases saem da tela para a conferencia: fechar ou sair do app no meio nao toca no que o cofre le, e elas sao
        // zeradas quando ele termina, deu certo ou nao (tentar de novo pede as palavras de novo).
        let phrases = self.phrases
        self.phrases = []
        defer { phrases.forEach { $0.secret.wipe() } }
        working = true
        defer { working = false }
        // A tela principal so libera com a copia de todas conferida; aqui, de novo, no
        // estado de agora.
        guard wallets.allSatisfy(\.hasBackup) else {
            pin.wipe()
            message = String(localized: "Confira a cópia de todas as carteiras antes de ligar.")
            return
        }
        let withPassphrase = wallets.filter(\.hasPassphrase).map {
            HardenedPhraseCheck.Named(id: $0.id, name: $0.name, legacy: $0.legacyCardanoPassphrase == true, unverified: $0.passphraseUnverified == true)
        }
        let faceChange = self.faceChange
        let expected = wallets.map(\.id)
        do {
            try await session.enableHardened(pin: pin, faceChange: faceChange) { rk in
                if faceChange == .lock {
                    try HardenedPhraseCheck.run(phrases, expected: expected, rk: rk)
                    try HardenedPhraseCheck.legacyOnly(withPassphrase, rk: rk)
                } else {
                    try HardenedPhraseCheck.legacyOnly(withPassphrase, rk: rk)
                }
            }
            onClose(true)
        } catch HardenedCheckError.mismatch(let name) {
            message = String(localized: "O que você digitou de \(name) não confere com esta carteira. Confira no papel e comece de novo.")
        } catch HardenedCheckError.legacyPassphrase(let name) {
            message = Self.legacyPassphraseMessage(name)
        } catch HardenedCheckError.unverified {
            message = PassphraseGate.unverifiedMessage
        } catch RootKeyVault.Failure.wrongPIN(let remaining) {
            message = AuthCoordinator.wrongPINMessage(remaining)
        } catch RootKeyVault.Failure.throttled(let seconds) {
            message = String(localized: "Tentativas demais. Tente de novo em \(LockView.duration(seconds)).")
        } catch RootKeyVault.Failure.cancelled {
            message = String(localized: "O \(KeyServices.biometryName) não confirmou. O Super Security continua desligado.")
        } catch RootKeyVault.Failure.biometryChanged {
            message = String(localized: "O \(KeyServices.biometryName) deste iPhone mudou durante a conferência. O Super Security continua desligado.")
        } catch RootKeyVault.Failure.hardenedBlocked(let blocker) {
            message = Self.blockedMessage(blocker)
        } catch RootKeyVault.Failure.wiped {
            onClose(false)
        } catch RootKeyVault.Failure.hardenedSlotLost {
            message = String(localized: "A conferência do modo novo não abriu. Nada mudou: o modo de antes continua valendo.")
        } catch RootKeyVault.Failure.postQuantumHeld {
            message = AuthCoordinator.postQuantumHeldHardenedMessage
        } catch {
            message = AuthCoordinator.refusalMessage(error) ?? String(localized: "Não foi possível ligar agora. Nada mudou: o modo de antes continua valendo.")
        }
    }

    /// A passphrase que esta versao nao confere (`passphraseUnverified`), com o nome da carteira: a tela do Super Security
    /// trata de todas.
    static func unverifiedPassphraseMessage(_ name: String) -> String {
        String(localized: "A passphrase de \(name) não pode ser conferida por esta versão do app, e no Super Security a cópia é o único caminho de volta: com ela aqui, o Super Security recusa. As palavras com a passphrase continuam abrindo a carteira em qualquer carteira BIP-39.")
    }

    /// A carteira com passphrase acentuada criada por uma versao anterior: a copia nao a
    /// traz de volta inteira.
    static func legacyPassphraseMessage(_ name: String) -> String {
        String(localized: "A passphrase de \(name) foi gravada por uma versão anterior do app, e restaurada pelas palavras a conta da Cardano dela muda. Mova o saldo dela para outra carteira e crie a carteira com passphrase de novo.")
    }

    static func blockedMessage(_ blocker: RootKeyVault.HardenedBlocker) -> String {
        switch blocker {
        case .biometryOff: return String(localized: "Ligue o \(KeyServices.biometryName) neste app antes.")
        case .changePending: return String(localized: "Uma troca de PIN não terminou. Destrave o app com o PIN e tente de novo.")
        case .legacySlot: return String(localized: "Destrave o app com o PIN uma vez e tente de novo.")
        // O servico do Face ID que nao respondeu no prazo tambem recusa assim (quarta revisao do cofre, 08/12/2026).
        case .biometryUnavailable:
            return AuthCoordinator.biometryUnavailableMessage(
                otherwise: String(localized: "O \(KeyServices.biometryName) não está disponível agora. Tente de novo no próprio iPhone."))
        }
    }

}

enum HardenedCheckError: Error { case mismatch(String), legacyPassphrase(String), unverified }

/// As palavras de cada carteira, uma depois da outra, ao ligar o Super Security ja em
/// "Bloquear as carteiras". Quem chama fica com as frases e as apaga; fechar no meio apaga as
/// que ja vieram.
struct HardenedPhraseEntry: View {
    let wallets: [WalletMeta]
    let onClose: ([HardenedPhraseCheck]?) -> Void

    @State private var typed: [UUID: WalletSecret] = [:]
    @State private var index = 0

    var body: some View {
        NavigationStack {
            Group {
                if wallets.indices.contains(index) {
                    let wallet = wallets[index]
                    ImportPhraseView(onFinished: cancel, verify: .init(
                        walletName: wallet.name, wordCount: HardenedEnableFlow.wordCount(wallet), hasPassphrase: wallet.hasPassphrase
                    ) { secret in
                        typed[wallet.id]?.wipe()
                        typed[wallet.id] = secret
                        index += 1
                        guard index >= wallets.count else { return }
                        let checks = HardenedPhraseCheck.collect(wallets, typed: typed)
                        typed = [:]
                        onClose(checks)
                    })
                    .id(wallet.id)
                }
            }
            .background(Palette.void.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: cancel) {
                        Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                    }
                    .accessibilityLabel("Fechar")
                }
            }
        }
        .interactiveDismissDisabled()
        .guardedAgainstCapture()
        // Sair do app ou travar: o que ja foi digitado sai zerado, e a entrada fecha (05/11/2026).
        .onReceive(NotificationCenter.default.publisher(for: SecureInputField.wipeAll)) { _ in cancel() }
    }

    private func cancel() {
        typed.values.forEach { $0.wipe() }
        typed = [:]
        onClose(nil)
    }
}

/// A frase digitada de uma carteira, para a conferencia dentro do cofre ao ir para
/// "Bloquear as carteiras".
struct HardenedPhraseCheck: Sendable {
    let id: UUID
    let name: String
    let secret: WalletSecret
    let passphrase: Bool
    /// O fingerprint da raiz e a chave da conta Cardano gravados na criacao: a passphrase digitada
    /// confere por eles, porque o cofre nao a tem (05/11/2026).
    let fingerprint: [UInt8]?
    let cardanoPublicKey: [UInt8]?
    let legacy: Bool
    let unverified: Bool

    static func collect(_ wallets: [WalletMeta], typed: [UUID: WalletSecret]) -> [HardenedPhraseCheck] {
        wallets.compactMap { wallet in
            typed[wallet.id].map {
                HardenedPhraseCheck(id: wallet.id, name: wallet.name, secret: $0, passphrase: wallet.hasPassphrase,
                                    fingerprint: wallet.fingerprint.flatMap(Hex.decode),
                                    cardanoPublicKey: wallet.accounts.first { $0.chainID == Chain.cardano.id }?.publicKey,
                                    legacy: wallet.legacyCardanoPassphrase == true, unverified: wallet.passphraseUnverified == true)
            }
        }
    }

    /// A recusa que os metadados ja dizem, antes das palavras e do PIN: a passphrase que esta versao nao confere, ou a gravada
    /// fora de NFKD por uma versao anterior. O cofre recusa de novo dentro dele.
    @MainActor static func refusal(_ wallets: [WalletMeta]) -> String? {
        if let unverified = wallets.first(where: { $0.hasPassphrase && $0.passphraseUnverified == true }) {
            return HardenedEnableFlow.unverifiedPassphraseMessage(unverified.name)
        }
        if let legacy = wallets.first(where: { $0.hasPassphrase && $0.legacyCardanoPassphrase == true }) {
            return HardenedEnableFlow.legacyPassphraseMessage(legacy.name)
        }
        return nil
    }

    struct Named: Sendable {
        let id: UUID
        let name: String
        let legacy: Bool
        let unverified: Bool
    }

    /// Ligar o modo, sem frase digitada: so a passphrase gravada fora de NFKD por uma versao
    /// anterior recusa. Restaurada pelas palavras, a conta da Cardano dela muda, e no modo
    /// reforcado o papel e o unico caminho de volta (segunda revisao, N1). A passphrase sai do
    /// cofre (05/11/2026): vale a marca deixada ao tira-la (ou pela conferencia da copia), e a que
    /// ainda esta no cofre, com a marca que nao chegou a ser gravada. Roda sob a trava do cofre,
    /// com a RK aberta.
    static func legacyOnly(_ wallets: [Named], rk: SecureBytes) throws {
        for wallet in wallets {
            // A que esta versao nao confere nao vale como copia (`passphraseUnverified`).
            if wallet.unverified { throw HardenedCheckError.unverified }
            if wallet.legacy { throw HardenedCheckError.legacyPassphrase(wallet.name) }
            if case .present(legacy: true, _) = try KeyServices.wallets.storedPassphrase(walletID: wallet.id, rk: rk) {
                throw HardenedCheckError.legacyPassphrase(wallet.name)
            }
        }
    }

    /// Roda sob a trava do cofre, com a RK aberta: so o `WalletVault`, nunca o `RootKeyVault`.
    /// `expected`: as carteiras que tem de estar todas conferidas. Uma lista que nao bate (frases zeradas no meio) recusa,
    /// em vez de passar sem conferir nada (revisao de seguranca de 05/11/2026).
    static func run(_ checks: [HardenedPhraseCheck], expected: [UUID], rk: SecureBytes) throws {
        guard Set(checks.map(\.id)) == Set(expected), !expected.isEmpty else { throw HardenedCheckError.mismatch(String(localized: "uma carteira")) }
        for check in checks {
            let stored = try KeyServices.wallets.open(walletID: check.id, rk: rk)
            defer { stored.wipe() }
            // A entropia, nao as palavras: nenhuma frase vira String, e o idioma vem junto.
            guard stored.language == check.secret.language, Hash.constantTimeEqual(stored.entropy, check.secret.entropy) else {
                throw HardenedCheckError.mismatch(check.name)
            }
            if check.passphrase {
                if check.unverified { throw HardenedCheckError.unverified }
                // A digitada da a raiz da criacao? E a conta da Cardano dela e a do NFKD? A certa com
                // outra conta da Cardano foi gravada fora de NFKD por uma versao anterior: restaurada
                // pelas palavras, ela muda. Nao vale como copia (segunda revisao, N1).
                switch try PassphraseProof.check(stored, typed: check.secret.passphrase, fingerprint: check.fingerprint,
                                                 cardanoPublicKey: check.cardanoPublicKey) {
                case .mismatch: throw HardenedCheckError.mismatch(check.name)
                case .legacy: throw HardenedCheckError.legacyPassphrase(check.name)
                case .match: if check.legacy { throw HardenedCheckError.legacyPassphrase(check.name) }
                }
            }
        }
    }
}
