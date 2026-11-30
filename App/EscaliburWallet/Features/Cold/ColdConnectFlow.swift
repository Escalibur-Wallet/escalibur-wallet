import EscaliburChains
import EscaliburCold
import SwiftUI

/// Conectar uma Escalibur Cold (galeria, grupos B e C): explicacao, os toques do pareamento com o codigo, os erros,
/// buscar as contas e a carteira aparecendo. Uma tela por etapa, com selo e texto centralizados.
struct ColdConnectFlow: View {
    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    @Environment(ToastCenter.self) private var toasts
    @State private var model: ColdConnectModel?
    var start: ColdConnectModel.Screen = .intro
    /// Buscar as contas de uma carteira fria que ja existe (Ajustes da fria), sem parear.
    var readingDevice: [UInt8]?
    /// "Abrir a Escalibur Cold" (a linha de Adicionar carteira e o link universal): a sessao de um aparelho ja pareado, num toque.
    var opening = false
    #if DEBUG
    /// So nos ganchos de demonstracao: a carteira que a tela "Lendo os saldos" mostra, sem fechar sozinha.
    var demoWallet: WalletMeta?
    #endif
    let onFinished: () -> Void

    var body: some View {
        Group {
            if let model {
                ColdConnectScreens(model: model, onBack: onFinished)
            } else {
                Palette.void
            }
        }
        .background(Palette.void.ignoresSafeArea())
        // O app travou: a conversa para e a tela fecha, nunca por cima da tela de bloqueio.
        .coldClosesOnLock { if let model { model.cancel() } else { onFinished() } }
        .onAppear {
            guard model == nil else { return }
            let reason = opening ? String(localized: "Abrir a Escalibur Cold") : String(localized: "Conectar uma Escalibur Cold")
            let made = ColdConnectModel(session: session, start: start, authorize: { [auth, session] in
                // Face ID ou PIN pelo cofre (no Super Security, os dois), como as outras operacoes: antes de parear e de ler.
                // Desistiu: nil, e a tela fica. Recusado (espera do Face ID mudado, Super Security): o erro sobe e a tela diz.
                try await auth.perform(session, reason: reason) { _ in true } == true
            }) { wallet in
                if wallet != nil { toasts.show(String(localized: "Escalibur Cold aberta")) }
                onFinished()
            }
            #if DEBUG
            if let demoWallet { made.showDemo(wallet: demoWallet) }
            let demo = demoWallet != nil
            #else
            let demo = false
            #endif
            if let readingDevice, start == .intro {
                model = made
                made.startReading(device: readingDevice)
            } else if opening, start == .intro, !demo {
                model = made
                made.startOpening()
            } else {
                model = made
            }
        }
    }
}

struct ColdConnectScreens: View {
    @Bindable var model: ColdConnectModel
    let onBack: () -> Void
    @FocusState private var codeFocused: Bool
    @State private var confirmingRestart = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if model.screen == .intro {
                    ColdCornerButton(systemImage: "chevron.backward", label: "Voltar", action: onBack)
                } else {
                    ColdCornerButton(systemImage: "xmark", label: "Fechar") { model.cancel() }
                }
                Spacer()
            }
            .padding(.horizontal, Space.md)
            content
            ColdErrorDetail(detail: model.errorDetail)
        }
        .background(Palette.void.ignoresSafeArea())
        .accessibilityIdentifier("fria-\(Self.identifier(model.screen))")
        .alert(String(localized: "Recomeçar a conexão?"), isPresented: $confirmingRestart) {
            Button(String(localized: "Recomeçar"), role: .destructive) { model.restartConnection() }
            Button(String(localized: "Cancelar"), role: .cancel) {}
        } message: {
            Text("Este iPhone esquece a conexão com a Escalibur Cold. Depois, ela também precisa aceitar de novo: você digita o PIN nela e confere o código, em três toques. Nenhuma carteira é apagada, nem o PIN do app.")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.screen {
        case .intro: intro
        case .tap(let purpose, let step): tapScreen(purpose, step: step)
        case .confirmOnDevice(let step): confirm(step: step)
        case .enterCode: codeEntry
        case .connected: connected
        case .allowOnDevice(let step): allow(step: step)
        case .reading: readingScreen
        case .problem(let problem): problemScreen(problem)
        }
    }

    // MARK: Telas

    private var intro: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    ColdDeviceArt(screen: .connect(step: 1, of: 3), height: 210).padding(.top, Space.md)
                    centered(String(localized: "Conectar uma Escalibur Cold"),
                             String(localized: "Uma carteira fria, self-custody: as chaves nascem e ficam no aparelho. As palavras nunca saem dele, nem para este iPhone."))
                        .padding(.top, Space.lg)
                    steps([
                        String(localized: "Destrave a Escalibur Cold com o PIN."),
                        String(localized: "No aparelho, abra Menu, Aparelho, Celulares conectados, Conectar um celular."),
                        String(localized: "São três toques. Entre eles, o app diz o que fazer no aparelho."),
                    ])
                    .padding(.top, Space.lg)
                }
                .padding(.horizontal, Space.gutter)
            }
            ActionFooter { PrimaryButton(title: String(localized: "Começar")) { model.startPairing() } }
        }
    }

    private func tapScreen(_ purpose: ColdTapPurpose, step: Int) -> some View {
        let total = ColdConnectModel.total(purpose, step: step)
        return VStack(spacing: 0) {
            Spacer(minLength: Space.md)
            ColdDeviceArt(screen: .connect(step: step, of: total), withPhone: true, height: 220)
            if purpose == .pairing {
                centered(String(localized: "Encoste o iPhone no aparelho"), Self.pairingTapBody(step), note: stepNote(step, total))
                    .padding(.top, Space.lg)
            } else if model.opening {
                centered(String(localized: "Encoste para abrir"),
                         String(localized: "Com Abrir no app na tela da Escalibur Cold, encoste o iPhone e segure parado até vibrar. O app só lê os endereços."),
                         note: step > 1 ? stepNote(step, nil) : String(localized: "A carteira fica aberta até o app travar."))
                    .padding(.top, Space.lg)
            } else {
                centered(String(localized: "Ler as contas"),
                         String(localized: "Com a tela Conectar um celular aberta na Escalibur Cold, encoste o iPhone e segure parado até vibrar. O app só lê os endereços."),
                         note: step > 1 ? stepNote(step, nil) : nil)
                    .padding(.top, Space.lg)
            }
            if let notice = model.notice {
                Text(notice).typeStyle(.note).foregroundStyle(Palette.down).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                    .accessibilityIdentifier("fria-aviso-toque")
            }
            Spacer()
            ActionFooter { PrimaryButton(title: String(localized: "Encostar"), loading: model.reading) { model.tap() } }
        }
    }

    private func confirm(step: Int) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: Space.md)
            ColdDeviceArt(screen: .approve, height: 240)
            centered(String(localized: "Confirme na Escalibur Cold"),
                     String(localized: "Digite o PIN no aparelho. Em Conectar ao app?, confira o nome deste iPhone, toque em Conectar e segure o botão por 3 segundos."),
                     note: String(localized: "Depois, quando ela mostrar Encoste de novo, encoste o iPhone. \(stepNote(step, 3))"))
                .padding(.top, Space.lg)
            Spacer()
            ActionFooter {
                PrimaryButton(title: String(localized: "Encostar de novo"), loading: model.reading) { model.tap() }
                TertiaryButton(title: String(localized: "O aparelho não mostrou nada")) {
                    model.show(.problem(.noResponse(.pairing, step: step)))
                }
            }
        }
    }

    private var codeEntry: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Digite o código do aparelho").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
            Text("São 6 números na tela da Escalibur Cold.").typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xxs)
            ZStack {
                TextField("", text: Binding(get: { model.code }, set: { model.code = String($0.filter(\.isNumber).prefix(6)) }))
                    .keyboardType(.numberPad)
                    .focused($codeFocused)
                    .opacity(0.01)
                    .accessibilityLabel("Código de 6 números")
                    .accessibilityIdentifier("fria-codigo-campo")
                codeBoxes.allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onTapGesture { codeFocused = true }
            .padding(.top, Space.lg)
            Text("Depois, toque em Continuar e encoste o iPhone de novo para gravar a conexão. \(stepNote(3, 3))")
                .typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.md).fixedSize(horizontal: false, vertical: true)
            Spacer()
            PrimaryButton(title: String(localized: "Continuar"), enabled: model.code.count == 6, loading: model.reading) { model.submitCode() }
                .padding(.bottom, Space.md)
        }
        .padding(.horizontal, Space.gutter)
        .onAppear { codeFocused = true }
    }

    private var codeBoxes: some View {
        let digits = Array(model.code)
        return HStack(spacing: Space.xs) {
            ForEach(0..<6, id: \.self) { i in
                Text(i < digits.count ? String(digits[i]) : "")
                    .typeStyle(.figure).foregroundStyle(Palette.ink)
                    .frame(maxWidth: .infinity).frame(height: 56)
                    .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.rail))
                    .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                        .stroke(i == digits.count && codeFocused ? Palette.inkSoft : Palette.edge, lineWidth: 1))
                    .padding(.leading, i == 3 ? Space.sm : 0)
            }
        }
        .accessibilityHidden(true)
    }

    private var connected: some View {
        VStack(spacing: 0) {
            Spacer()
            Image(systemName: "checkmark").font(.system(size: 40, weight: .bold)).foregroundStyle(Palette.onAccent)
                .frame(width: 104, height: 104).background(Circle().fill(Palette.accent)).accessibilityHidden(true)
            centered(String(localized: "Conectado. Falta ler as contas."),
                     String(localized: "Na Escalibur Cold, toque em Concluir e depois em Permitir, para este iPhone ler os endereços. Depois abra de novo Menu, Aparelho, Celulares conectados, Conectar um celular, toque em Ler as contas e encoste uma vez."),
                     note: String(localized: "As palavras e as chaves continuam só na Escalibur Cold."))
                .padding(.top, Space.lg)
            if let notice = model.notice {
                Text(notice).typeStyle(.note).foregroundStyle(Palette.down).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                    .accessibilityIdentifier("fria-aviso-presenca")
            }
            Spacer()
            ActionFooter {
                PrimaryButton(title: String(localized: "Ler as contas")) { model.startReading() }
                restartButton
            }
        }
    }

    private func allow(step: Int) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: Space.md)
            ColdDeviceArt(screen: .allow, height: 240)
            centered(String(localized: "Confirme na Escalibur Cold e encoste de novo"),
                     String(localized: "Ela pergunta se este iPhone pode ler os endereços. Toque em Permitir no aparelho. Quando a tela de encostar voltar, encoste o iPhone de novo."),
                     note: stepNote(step, nil))
                .padding(.top, Space.lg)
            Spacer()
            ActionFooter { PrimaryButton(title: String(localized: "Encostar de novo"), loading: model.reading) { model.tap() } }
        }
    }

    private var readingScreen: some View {
        let accounts = model.wallet?.accounts ?? []
        let shown = Array(accounts.prefix(7))
        return VStack(alignment: .leading, spacing: 0) {
            Text("Lendo os saldos").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
            Text("Os endereços chegaram. Pode afastar o iPhone: o resto vem das redes.").typeStyle(.body).foregroundStyle(Palette.inkSoft)
                .padding(.top, Space.xxs).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                ForEach(shown, id: \.chainID) { account in
                    if let chain = Chain.find(account.chainID) {
                        HStack(spacing: Space.sm) {
                            NetworkBadge(chain: chain, size: 32, ring: Palette.void)
                            Text(verbatim: chain.name).typeStyle(.row).foregroundStyle(Palette.ink)
                            Spacer()
                            SkeletonBar(width: 80)
                        }
                        .frame(height: Height.row)
                    }
                }
            }
            .padding(.top, Space.md)
            if accounts.count > shown.count {
                Text("E mais \(accounts.count - shown.count) redes.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
            }
            if !model.missingNetworks.isEmpty {
                Text("A Escalibur Cold ainda não mandou por aproximação: \(model.missingNetworks.joined(separator: ", ")). Essas redes aparecem quando o aparelho mandar.")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(.horizontal, Space.gutter)
        .task {
            guard model.closesWhenRead else { return }
            try? await Task.sleep(for: .seconds(2))
            model.onFinished(model.wallet)
        }
    }

    // MARK: Erros e avisos

    @ViewBuilder
    private func problemScreen(_ problem: ColdConnectModel.Problem) -> some View {
        switch problem {
        case .movedAway(.readAccounts, let step) where model.opening:
            message("wave.3.right", String(localized: "A leitura parou no meio"),
                    String(localized: "Nada foi gravado. Se a Escalibur Cold voltar para a tela inicial, abra de novo Abrir no app. Depois encoste outra vez e segure parado até vibrar."),
                    note: step > 1 ? stepNote(step, nil) : nil,
                    action: String(localized: "Encostar de novo")) { model.tap() }
        case .movedAway(.readAccounts, let step):
            // Com o firmware de hoje, o aparelho fica em Aguarde abrindo a carteira com o iPhone encostado e volta para a
            // tela inicial; com o corrigido, a tela de conexao fica aberta. Nos dois, a conversa espera o proximo toque.
            message("wave.3.right", String(localized: "A leitura parou no meio"),
                    String(localized: "Nada foi gravado. Se a Escalibur Cold mostrar Aguarde, espere terminar. Se ela voltar para a tela inicial, abra de novo Conectar um celular. Depois encoste outra vez e segure parado até vibrar: o app continua do mesmo ponto."),
                    note: step > 1 ? stepNote(step, nil) : nil,
                    action: String(localized: "Encostar de novo")) { model.tap() }
        case .movedAway(let purpose, let step):
            message("wave.3.right", String(localized: "O iPhone saiu antes do fim"),
                    String(localized: "Nada foi gravado. Encoste de novo e segure parado até vibrar. O app continua do mesmo toque."),
                    note: stepNote(step, ColdConnectModel.total(purpose, step: step)),
                    action: String(localized: "Encostar de novo")) { model.tap() }
        case .timedOut(let purpose, let step):
            message("timer", String(localized: "O tempo do toque acabou"),
                    String(localized: "O iPhone encerra cada leitura em cerca de 20 segundos. Encoste de novo: o app continua do mesmo toque."),
                    note: purpose == .readAccounts && step <= 1 ? nil : stepNote(step, ColdConnectModel.total(purpose, step: step)),
                    action: String(localized: "Encostar de novo")) { model.tap() }
        case .noResponse(.readAccounts, let step) where model.opening:
            VStack(spacing: 0) {
                Spacer()
                ColdSeal(systemImage: "candybarphone")
                centered(String(localized: "A Escalibur Cold não respondeu"),
                         String(localized: "O aparelho só escuta destravado e com a tela Abrir no app aberta."),
                         note: step > 1 ? stepNote(step, nil) : nil)
                    .padding(.top, Space.md)
                steps([
                    String(localized: "Destrave o aparelho com o PIN."),
                    String(localized: "Na Escalibur Cold, abra Abrir no app."),
                    String(localized: "Encoste a parte de cima do iPhone no meio da tela do aparelho."),
                ])
                .padding(.top, Space.lg).padding(.horizontal, Space.gutter)
                Spacer()
                ActionFooter {
                    PrimaryButton(title: String(localized: "Tentar de novo"), loading: model.reading) { model.tap() }
                    restartButton
                }
            }
        case .noResponse(let purpose, let step):
            VStack(spacing: 0) {
                Spacer()
                ColdSeal(systemImage: "candybarphone")
                if purpose == .readAccounts {
                    centered(String(localized: "A Escalibur Cold não respondeu"),
                             String(localized: "O aparelho só escuta destravado e com a tela de conexão aberta. Se ele mostrar Aguarde, espere terminar. O app continua do mesmo ponto."),
                             note: step > 1 ? stepNote(step, nil) : nil)
                        .padding(.top, Space.md)
                } else {
                    centered(String(localized: "A Escalibur Cold não respondeu"),
                             String(localized: "O aparelho só escuta destravado e com a tela de conexão aberta."))
                        .padding(.top, Space.md)
                }
                steps([
                    String(localized: "Destrave o aparelho com o PIN."),
                    String(localized: "Abra Menu, Aparelho, Celulares conectados, Conectar um celular. Espere Abrindo a carteira terminar."),
                    String(localized: "Encoste a parte de cima do iPhone no meio da tela do aparelho."),
                ])
                .padding(.top, Space.lg).padding(.horizontal, Space.gutter)
                Spacer()
                ActionFooter {
                    PrimaryButton(title: String(localized: "Tentar de novo"), loading: model.reading) { model.tap() }
                    restartButton
                }
            }
        case .pinLocked:
            message("lock", String(localized: "O aparelho pediu o PIN"),
                    String(localized: "Ele bloqueou entre um toque e outro e, por segurança, esqueceu este pedido de conexão. Destrave com o PIN e comece de novo pelo primeiro toque."),
                    action: String(localized: "Recomeçar")) { model.restart() }
        case .expired:
            message("clock.arrow.circlepath", String(localized: "O pedido de conexão expirou"),
                    String(localized: "Passaram mais de 3 minutos sem um toque. No aparelho, abra Conectar um celular de novo e recomece."),
                    action: String(localized: "Recomeçar")) { model.restart() }
        case .codeMismatch:
            message("xmark", String(localized: "O código não confere"),
                    String(localized: "Nada foi gravado. Se havia outra Escalibur Cold por perto, afaste-a. Recomece e digite o código que aparece neste aparelho."),
                    tint: Palette.down, fill: Palette.downTint,
                    action: String(localized: "Recomeçar")) { model.restart() }
        case .alreadyConnected(let name):
            message("link", String(localized: "Este aparelho já está conectado"),
                    String(localized: "Esta Escalibur Cold já está aberta no app como \(name). Não é preciso conectar de novo."),
                    action: String(localized: "Abrir a carteira"), offersRestart: false) { model.onFinished(model.wallet) }
        case .declined:
            message("xmark", String(localized: "Recusado no aparelho"),
                    String(localized: "A conexão foi recusada na Escalibur Cold. Nada foi gravado, nem aqui, nem lá."),
                    action: String(localized: "Recomeçar"), secondary: String(localized: "Agora não")) { model.restart() }
        case .wrongDevice:
            message("questionmark", String(localized: "Não é esta Escalibur Cold"),
                    String(localized: "Respondeu outro aparelho, ou um que não conhece mais este iPhone. Afaste os outros e encoste a Escalibur Cold desta carteira."),
                    action: String(localized: "Entendi")) { model.onFinished(nil) }
        case .forgotten:
            message("iphone.slash", String(localized: "A Escalibur Cold não reconhece mais este iPhone"),
                    String(localized: "Isso acontece quando ela é apagada ou restaurada, ou quando a conexão foi desfeita nela. Conecte de novo: são três toques, com o PIN e o código no aparelho. Nenhuma carteira é apagada."),
                    action: String(localized: "Conectar de novo"), secondary: String(localized: "Agora não"),
                    offersRestart: false) { model.reconnectFromScratch() }
        case .nfcUnavailable:
            message("iphone", String(localized: "Este aparelho não lê NFC"),
                    String(localized: "A Escalibur Cold conversa com o app por aproximação, e este aparelho não tem leitor de NFC. Use um iPhone para conectar e assinar."),
                    note: String(localized: "Aqui, a carteira fria só mostra saldos e recebe."),
                    action: String(localized: "Entendi"), offersRestart: false) { model.onFinished(nil) }
        case .nfcBusy:
            message("wave.3.right", String(localized: "O NFC do iPhone está ocupado"),
                    String(localized: "Outro app ou a Carteira da Apple está usando o leitor agora. Feche e tente de novo."),
                    action: String(localized: "Tentar de novo")) { model.tap() }
        case .openConnectScreen where model.opening:
            message("candybarphone", String(localized: "Abra de novo Abrir no app"),
                    String(localized: "A Escalibur Cold só entrega as contas com a tela Abrir no app aberta. Abra de novo, espere Abrindo a carteira terminar e encoste outra vez."),
                    action: String(localized: "Encostar de novo")) { model.restart() }
        case .notPairedYet:
            VStack(spacing: 0) {
                Spacer()
                ColdSeal(systemImage: "iphone.radiowaves.left.and.right")
                centered(String(localized: "Conecte a Escalibur Cold primeiro"),
                         String(localized: "Este iPhone ainda não está conectado a uma Escalibur Cold. A primeira vez leva três toques, com o PIN e um código no aparelho."))
                    .padding(.top, Space.md)
                steps([
                    String(localized: "Destrave a Escalibur Cold com o PIN."),
                    String(localized: "No aparelho, abra Menu, Aparelho, Celulares conectados, Conectar um celular."),
                    String(localized: "Toque em Conectar agora e siga os três toques."),
                ])
                .padding(.top, Space.lg).padding(.horizontal, Space.gutter)
                Spacer()
                ActionFooter {
                    PrimaryButton(title: String(localized: "Conectar agora")) { model.show(.intro) }
                    TertiaryButton(title: String(localized: "Agora não")) { model.cancel() }
                }
            }
        case .pairingUnreadable:
            message("lock", String(localized: "Não deu para ler a conexão"),
                    String(localized: "O iPhone não liberou a conexão com a Escalibur Cold agora. Nada foi lido. Destrave o iPhone e tente de novo."),
                    action: String(localized: "Tentar de novo"), secondary: String(localized: "Agora não"), offersRestart: false) { model.startOpening() }
        case .openConnectScreen:
            message("candybarphone", String(localized: "Abra de novo Conectar um celular"),
                    String(localized: "A Escalibur Cold só entrega as contas com a tela de encostar aberta pelo Menu. No aparelho, abra Menu, Aparelho, Celulares conectados, Conectar um celular, espere Abrindo a carteira terminar e encoste de novo."),
                    action: String(localized: "Encostar de novo")) { model.restart() }
        case .lockPolicy:
            message("lock.shield", String(localized: "Super Security"), WalletError.lockPolicyMessage,
                    action: String(localized: "Entendi"), offersRestart: false) { model.onFinished(nil) }
        case .failed:
            message("exclamationmark", String(localized: "Não deu certo"),
                    String(localized: "A conversa com a Escalibur Cold parou no meio. Nada foi gravado. Recomece pelo primeiro toque."),
                    action: String(localized: "Recomeçar")) { model.restart() }
        }
    }

    private func message(_ icon: String, _ title: String, _ body: String, note: String? = nil, tint: Color = Palette.ink,
                         fill: Color = Palette.rail, action: String, secondary: String? = nil, offersRestart: Bool = true,
                         perform: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            Spacer()
            ColdSeal(systemImage: icon, tint: tint, fill: fill)
            centered(title, body, note: note).padding(.top, Space.md)
            Spacer()
            ActionFooter {
                PrimaryButton(title: action, loading: model.reading, action: perform)
                if let secondary { TertiaryButton(title: secondary) { model.cancel() } }
                if offersRestart { restartButton }
            }
        }
    }

    /// "Recomecar a conexao": so quando nenhuma carteira esta em jogo; pergunta antes (`confirmingRestart`).
    @ViewBuilder
    private var restartButton: some View {
        if model.offersRestartConnection {
            TertiaryButton(title: String(localized: "Recomeçar a conexão")) { confirmingRestart = true }
        }
    }

    // MARK: Pecas

    private func centered(_ title: String, _ body: String, note: String? = nil) -> some View {
        VStack(spacing: Space.xs) {
            Text(title).typeStyle(.title).foregroundStyle(Palette.ink)
            Text(body).typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            if let note { Text(note).typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.xxs) }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Space.gutter)
    }

    private func steps(_ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: Space.md) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
                    Text(verbatim: "\(index + 1)").typeStyle(.label).foregroundStyle(Palette.inkSoft)
                        .frame(width: 24, height: 24).background(Circle().fill(Palette.control))
                    Text(item).typeStyle(.body).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Space.md)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
    }

    /// O que fazer em cada toque do pareamento (DESIGN 4.13 e NFC-FORMATO 7.1 da Escalibur Cold): no 1, a tela Conectar um
    /// celular aberta; no 2, depois de segurar Conectar por 3 segundos, quando ela mostra Encoste de novo; no 3, com o
    /// codigo digitado, para gravar a conexao.
    static func pairingTapBody(_ step: Int) -> String {
        switch step {
        case 1: return String(localized: "Com a tela Conectar um celular aberta, a parte de cima do iPhone sobre a tela da Escalibur Cold. Segure parado até vibrar.")
        case 2: return String(localized: "Quando a Escalibur Cold mostrar Encoste de novo, encoste o iPhone e segure parado até vibrar.")
        default: return String(localized: "Com o código digitado, encoste o iPhone de novo para gravar a conexão. Segure parado até vibrar.")
        }
    }

    private func stepNote(_ step: Int, _ total: Int?) -> String {
        if let total { return String(localized: "Toque \(step) de \(total)") }
        return String(localized: "Toque \(step)")
    }

    static func identifier(_ screen: ColdConnectModel.Screen) -> String {
        switch screen {
        case .intro: return "apresentacao"
        case .tap: return "encostar"
        case .confirmOnDevice: return "confirmar"
        case .enterCode: return "codigo"
        case .connected: return "conectada"
        case .allowOnDevice: return "permitir"
        case .reading: return "lendo"
        case .problem: return "aviso"
        }
    }
}

/// O erro exato da ultima falha da conexao (o `Failure` do aparelho, o `NFCReaderError` do iPhone, o do cofre), embaixo da
/// tela, so no build de teste (Debug), como o modo calculadora: texto pequeno, sem traducao, para nos. No Release nada.
struct ColdErrorDetail: View {
    let detail: String?

    var body: some View {
        #if DEBUG
        if let detail {
            Text(verbatim: detail).font(.system(size: 11)).foregroundStyle(Palette.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.horizontal, Space.gutter).padding(.bottom, Space.xxs)
                .accessibilityIdentifier("fria-erro-detalhe")
        }
        #endif
    }
}
