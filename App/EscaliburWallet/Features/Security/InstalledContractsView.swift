import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import SwiftUI

/// Ajustes > Seguranca > "Contratos instalados na carteira" (pedido do dono, 08/12/2026): confere, so quando o dono toca
/// em "Conferir", se a conta EVM da carteira em uso tem contrato instalado por delegacao EIP-7702, rede por rede, com
/// dois operadores de acordo em cada uma, e deixa remover uma de cada vez (`RemoveDelegationSheet`).
///
/// Redesenhada a pedido do dono (10/12/2026), no formato das telas de aviso: a cena em pixels no alto (`PixelContractScene`),
/// o titulo e o andamento. As redes so aparecem depois de conferir: primeiro o que tem contrato, em destaque (e o que pede
/// acao); as limpas numa linha so; as que nao responderam com o "Tentar de novo" delas, sem segurar a tela.
struct InstalledContractsView: View {
    enum Row: Equatable {
        case idle, reading
        case result(EVMDelegationRevokeEngine.Reading)
    }

    /// O que a tela mostra agora.
    private enum Phase: Equatable {
        /// Antes de conferir: a explicacao e o botao, nenhuma rede listada.
        case idle
        /// A conferencia de todas as redes: so o andamento.
        case checking(done: Int, total: Int)
        case result
    }

    /// As redes conferidas, separadas pelo que pedem do dono.
    private struct Buckets {
        var installed: [(chain: Chain, account: DerivedAccount, delegate: EVMAddress)] = []
        var otherCode: [Chain] = []
        var unanswered: [Chain] = []
        /// As que nao responderam, sendo conferidas de novo (o resto da lista fica na tela).
        var retrying: [Chain] = []
        var clean: [Chain] = []

        var attention: Int { installed.count + otherCode.count }
        var allClean: Bool { attention == 0 && unanswered.isEmpty && retrying.isEmpty && !clean.isEmpty }
        var allUnanswered: Bool { attention == 0 && clean.isEmpty && retrying.isEmpty && !unanswered.isEmpty }
    }

    @Environment(AppSession.self) private var session
    /// A1 (caca de bugs de 09/12/2026): as linhas sao de uma carteira (`rowsWallet`), como no Android (`lidas`). A pilha de
    /// Ajustes fica viva na troca de carteira; sem a dona, a tela mostrava o resultado da anterior com as redes da nova.
    @State private var rows: [String: Row] = [:]
    /// A rede com contrato em que o saldo da moeda dela nao cobre a taxa da remocao: o texto da revisao, ja na linha.
    @State private var shortfalls: [String: String] = [:]
    @State private var rowsWallet: UUID?
    @State private var checking = false
    /// A conferencia em curso e de todas as redes (so o andamento na tela), e nao so das que nao responderam.
    @State private var checkingAll = false
    /// Cresce a cada conferencia e a cada troca de carteira: o resultado de uma conferencia mais velha nao grava nada.
    @State private var generation = 0
    @State private var checkTask: Task<Void, Never>?
    @State private var removing: RemoveDelegationTarget?

    private var wallet: WalletMeta? { session.selectedWallet }

    /// Quanto o conteudo centrado sobe do meio, em fracao da altura da tela (pedido do dono, 16/12/2026: "era pra subir somente
    /// um pouco"): uns 20 pt no iPhone 17, cada estado a partir da propria posicao centrada.
    private static let lift: CGFloat = 0.023

    /// As linhas so valem para a carteira que as conferiu.
    private func state(_ chainID: String) -> Row { rowsWallet == wallet?.id ? rows[chainID] ?? .idle : .idle }
    private func shortfall(_ chainID: String) -> String? { rowsWallet == wallet?.id ? shortfalls[chainID] : nil }

    /// As contas EVM das redes ligadas, na ordem do app.
    private var accounts: [(chain: Chain, account: DerivedAccount)] {
        guard let wallet else { return [] }
        let off = session.metadata.settings.disabledChainIDs
        return Chain.all.filter { $0.family == .evm && !off.contains($0.id) }.compactMap { chain in
            wallet.account(chain).map { (chain, $0) }
        }
    }

    private var phase: Phase {
        let states = accounts.map { state($0.chain.id) }
        if checking, checkingAll {
            let done = states.filter { if case .result = $0 { return true } else { return false } }.count
            return .checking(done: done, total: states.count)
        }
        return states.allSatisfy { $0 == .idle } ? .idle : .result
    }

    private var buckets: Buckets {
        var buckets = Buckets()
        for item in accounts {
            switch state(item.chain.id) {
            case .result(.delegated(let delegate)): buckets.installed.append((item.chain, item.account, delegate))
            case .result(.otherCode): buckets.otherCode.append(item.chain)
            case .result(.unknown): buckets.unanswered.append(item.chain)
            case .result(.clean): buckets.clean.append(item.chain)
            case .reading: buckets.retrying.append(item.chain)
            case .idle: break
            }
        }
        return buckets
    }

    var body: some View {
        let phase = phase
        let buckets = buckets
        // Conferindo, a cena e o andamento ficam no meio da tela (pedido do dono, 10/12/2026): nao ha mais nada nela, e
        // colados no alto sobrava a tela inteira embaixo. Antes de conferir tambem (pedido do dono, 14/12/2026): a cena e o
        // texto ficavam no alto, com a tela vazia ate o botao. So o resultado, que e uma lista, comeca no alto. No meio, o
        // respiro de cima e o de baixo sao iguais: com o de baixo maior, o conteudo ficava acima do centro.
        let centered = phase != .result
        GeometryReader { area in
            // O meio e o da TELA, nao o da area entre a barra de cima e o rodape (14/12/2026, conferido na captura): a
            // barra de cima e o rodape (botao e abas) tiram alturas diferentes de cada lado. A diferenca entre o meio da tela
            // e o meio desta area vira respiro so de um lado (o dobro dela, para o meio andar a diferenca). Respiro, e nao
            // `offset`: com texto grande, o conteudo passa da area e rola, e o `offset` deixava o fim dele embaixo do rodape,
            // sem rolar ate la (14/12/2026).
            // A cena tem um vao vazio no alto (o caminho do bloco na remocao, `ContractSceneHeader.headroom`): sem descontar a
            // metade dele, o que se ve (cena e texto) ficava uns 26 pt abaixo do meio (medido na captura, 14/12/2026).
            // Centrado, o conteudo sobe um pouco do meio (`lift`, 16/12/2026): o meio otico fica acima do meio da tela.
            let shift = centered ? UIScreen.main.bounds.midY - area.frame(in: .global).midY - ContractSceneHeader.headroom / 2
                - UIScreen.main.bounds.height * Self.lift : 0
            ScrollView {
                VStack(spacing: 0) {
                    header(phase, buckets).padding(.horizontal, Space.gutter)
                    if phase == .result { results(buckets) }
                }
                .padding(.top, Space.xs + max(0, 2 * shift))
                .padding(.bottom, (centered ? Space.xs : Space.xl) + max(0, -2 * shift))
                .frame(maxWidth: .infinity, minHeight: centered ? area.size.height : nil, alignment: centered ? .center : .top)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .bottom) { footer(phase, buckets) }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .animation(Motion.crossfade, value: phase)
        .fullScreenCover(item: $removing) { target in
            RemoveDelegationSheet(target: target) { removed in
                if removed, rowsWallet == target.walletID {
                    rows[target.chain.id] = .result(.clean)
                    shortfalls[target.chain.id] = nil
                }
            }
        }
        // A carteira mudou: as linhas da anterior saem, e a conferencia dela em curso para e nao grava mais nada.
        .onChange(of: wallet?.id) { _, _ in reset() }
        .task {
            #if DEBUG
            // `-tela contratos` e `-tela contratos-vazio`: a conferencia comeca sozinha, com as leituras de mentira.
            // `-tela contratos-espera` fica parada antes de conferir, para a captura do estado de espera (14/12/2026).
            if DemoContracts.active, !DemoContracts.idle, !checking, rowsWallet == nil { start() }
            #endif
        }
    }

    // MARK: Cabecalho

    @ViewBuilder
    private func header(_ phase: Phase, _ buckets: Buckets) -> some View {
        switch phase {
        case .idle:
            ContractSceneHeader(
                mode: .idle, title: String(localized: "Contratos instalados na carteira"),
                subtitle: accounts.isEmpty ? String(localized: "Nenhuma rede compatível com Ethereum está ligada.")
                    : String(localized: "Um contrato instalado na conta (EIP-7702) pode mover o que entrar nela. Aqui o app pergunta a dois operadores de cada rede se a sua conta tem um.")
            )
            if let wallet, wallet.isCold {
                Text(verbatim: EVMDelegationRevokeText.coldUnsupported)
                    .typeStyle(.note).foregroundStyle(Palette.inkMuted).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Space.sm)
            }
        case .checking(let done, let total):
            ContractSceneHeader(mode: .checking, title: String(localized: "Conferindo a conta"),
                                subtitle: String(localized: "\(done) de \(total) redes conferidas"))
                .accessibilityIdentifier("contratos-conferindo")
        case .result:
            resultHeader(buckets)
        }
    }

    @ViewBuilder
    private func resultHeader(_ buckets: Buckets) -> some View {
        if !buckets.installed.isEmpty {
            let count = buckets.installed.count
            ContractSceneHeader(
                mode: .installed,
                title: count == 1 ? String(localized: "Contrato instalado em uma rede") : String(localized: "Contratos instalados em \(count) redes"),
                subtitle: installedSubtitle(buckets)
            )
        } else if !buckets.otherCode.isEmpty {
            ContractSceneHeader(mode: .installed, title: String(localized: "Código de contrato na conta"))
        } else if buckets.allUnanswered {
            ContractSceneHeader(mode: .idle, title: String(localized: "Não deu para conferir agora"),
                                subtitle: String(localized: "Os operadores das redes não responderam. Confira a conexão e tente de novo."))
        } else if buckets.allClean {
            let count = buckets.clean.count
            ContractSceneHeader(
                mode: .clear, title: String(localized: "Nenhum contrato instalado"),
                subtitle: count == 1 ? String(localized: "A rede \(buckets.clean[0].name) não tem contrato instalado nesta conta.")
                    : String(localized: "Nenhuma das \(count) redes conferidas tem contrato instalado nesta conta.")
            )
            .accessibilityIdentifier("contratos-vazio")
        } else {
            ContractSceneHeader(mode: .clear, title: String(localized: "Nada instalado nas redes que responderam"))
        }
    }

    /// O que fazer com o contrato: tocar para remover; na Cold, por que nao da; na de observacao, so o que ele e.
    private func installedSubtitle(_ buckets: Buckets) -> String {
        guard let wallet else { return String(localized: "Um contrato instalado pode mover o que entrar na conta.") }
        if wallet.isCold { return EVMDelegationRevokeText.coldUnsupported }
        if buckets.installed.contains(where: { InstalledContracts.unavailable(wallet, chain: $0.chain) == nil }) {
            return String(localized: "Um contrato instalado pode mover o que entrar na conta. Toque nele para conferir e remover.")
        }
        return String(localized: "Um contrato instalado pode mover o que entrar na conta.")
    }

    // MARK: Resultado

    @ViewBuilder
    private func results(_ buckets: Buckets) -> some View {
        if buckets.attention > 0 {
            SettingsGroup {
                ForEach(Array(buckets.installed.enumerated()), id: \.offset) { index, item in
                    if index > 0 { Divider().overlay(Palette.edge) }
                    installedRow(item.chain, item.account, item.delegate)
                }
                ForEach(Array(buckets.otherCode.enumerated()), id: \.offset) { index, chain in
                    if index > 0 || !buckets.installed.isEmpty { Divider().overlay(Palette.edge) }
                    otherCodeRow(chain)
                }
            }
            .padding(.top, Space.lg)
        }
        VStack(alignment: .leading, spacing: Space.md) {
            if !buckets.clean.isEmpty {
                InfoPoint(icon: "checkmark", title: cleanTitle(buckets), detail: names(buckets.clean))
                    .accessibilityIdentifier("contratos-limpas")
            }
            if !buckets.retrying.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                    ProgressView().controlSize(.small).tint(Palette.inkSoft)
                    Text("Conferindo de novo: \(names(buckets.retrying)).")
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                }
            } else if !buckets.unanswered.isEmpty, !buckets.allUnanswered {
                VStack(alignment: .leading, spacing: Space.sm) {
                    Banner(kind: .caution, title: String(localized: "Não foi possível conferir: \(names(buckets.unanswered))."))
                    SecondaryButton(title: String(localized: "Tentar de novo")) { start(only: buckets.unanswered) }
                        .accessibilityIdentifier("contratos-tentar-de-novo")
                }
                .accessibilityIdentifier("contratos-sem-resposta")
            }
        }
        .padding(.horizontal, Space.gutter)
        .padding(.top, Space.lg)
        if !buckets.allUnanswered, buckets.retrying.isEmpty {
            TertiaryButton(title: String(localized: "Conferir de novo")) { start() }
                .frame(maxWidth: .infinity)
                .padding(.top, Space.md)
                .accessibilityIdentifier("contratos-conferir-de-novo")
        }
    }

    private func cleanTitle(_ buckets: Buckets) -> String {
        guard buckets.attention > 0 else { return String(localized: "Redes conferidas") }
        return buckets.clean.count == 1 ? String(localized: "Nada instalado na outra rede")
            : String(localized: "Nada instalado nas outras \(buckets.clean.count) redes")
    }

    private func names(_ chains: [Chain]) -> String { chains.map(\.name).joined(separator: ", ") }

    /// A rede com contrato: o logo, o nome e o contrato abreviado. Tocar abre a remocao, no formato de aviso, com o endereco
    /// inteiro e a taxa; sem remocao aqui (rede sem tipo 4, Cold, observacao), a linha so mostra.
    @ViewBuilder
    private func installedRow(_ chain: Chain, _ account: DerivedAccount, _ delegate: EVMAddress) -> some View {
        let note = wallet.flatMap { InstalledContracts.unavailable($0, chain: chain) }
        let removable = wallet != nil && note == nil
        let label = VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.sm) {
                NetworkBadge(chain: chain, size: 32, ring: .clear)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: chain.name).typeStyle(.row).foregroundStyle(Palette.ink)
                    Text("Contrato \(Fmt.address(delegate.checksummed))").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                }
                Spacer(minLength: Space.xs)
                if removable {
                    Text("Remover").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                }
            }
            // Falta a moeda da rede para a taxa: dito ja na linha, alem da revisao.
            if removable, let shortfall = shortfall(chain.id) {
                Text(verbatim: shortfall).typeStyle(.note).foregroundStyle(Palette.caution)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 32 + Space.sm)
                    .accessibilityIdentifier("contratos-falta-taxa-\(chain.id)")
            }
            // A rede em que o app nao monta a remocao. Na Cold o porque ja esta no alto, uma vez so.
            if let note, !note.isEmpty, wallet?.isCold != true {
                Text(verbatim: note).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 32 + Space.sm)
            }
        }
        .padding(.horizontal, Space.md).padding(.vertical, Space.sm)
        .frame(maxWidth: .infinity, minHeight: Height.row, alignment: .leading)
        if removable, let wallet {
            Button {
                removing = RemoveDelegationTarget(walletID: wallet.id, chain: chain, account: account)
            } label: { label }
            .accessibilityIdentifier("contratos-remover-\(chain.id)")
        } else {
            label.accessibilityElement(children: .combine).accessibilityIdentifier("contratos-\(chain.id)")
        }
    }

    /// Codigo de contrato que nao e delegacao: o app nao tem como remover, so diz.
    private func otherCodeRow(_ chain: Chain) -> some View {
        HStack(alignment: .top, spacing: Space.sm) {
            NetworkBadge(chain: chain, size: 32, ring: .clear)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: chain.name).typeStyle(.row).foregroundStyle(Palette.ink)
                Text("Esta conta tem código de contrato nesta rede. Não é uma delegação, e o app não tem como remover.")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.md).padding(.vertical, Space.sm)
        .frame(maxWidth: .infinity, minHeight: Height.row, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("contratos-\(chain.id)")
    }

    // MARK: Rodape

    @ViewBuilder
    private func footer(_ phase: Phase, _ buckets: Buckets) -> some View {
        if phase == .idle {
            ActionFooter {
                PrimaryButton(title: String(localized: "Conferir"), enabled: !accounts.isEmpty) { start() }
                    .accessibilityIdentifier("contratos-conferir")
            }
        } else if phase == .result, buckets.allUnanswered {
            ActionFooter {
                PrimaryButton(title: String(localized: "Tentar de novo")) { start() }
                    .accessibilityIdentifier("contratos-conferir")
            }
        }
    }

    // MARK: Conferencia

    private func reset() {
        generation += 1
        checkTask?.cancel()
        checkTask = nil
        checking = false
        checkingAll = false
        rows = [:]
        shortfalls = [:]
        rowsWallet = nil
    }

    /// `only`: so estas redes (o "Tentar de novo" das que nao responderam); as outras linhas ficam como estao.
    private func start(only: [Chain]? = nil) {
        guard !checking else { return }
        checkTask = Task { await check(only: only.map { Set($0.map(\.id)) }) }
    }

    /// As redes, tres por vez (os operadores publicos limitam por IP), cada linha com o proprio estado.
    private func check(only: Set<String>? = nil) async {
        guard !checking, let signer = wallet else { return }
        // So as pedidas vale para a lista desta carteira; sem ela, todas.
        let partial = only != nil && rowsWallet == signer.id
        generation += 1
        let mine = generation
        let owner = signer.id
        checking = true
        checkingAll = !partial
        defer {
            if generation == mine {
                checking = false
                checkingAll = false
            }
        }
        // So a conferencia de agora, da carteira em uso, grava (A1): a troca de carteira no meio descarta o resto.
        func current() -> Bool { generation == mine && session.selectedWallet?.id == owner && !Task.isCancelled }
        let items = accounts.filter { !partial || only?.contains($0.chain.id) == true }
        // Na carteira que assina aqui, a linha com contrato tambem diz se falta a moeda da rede para a taxa.
        func signs(_ chain: Chain) -> Bool { InstalledContracts.unavailable(signer, chain: chain) == nil }
        if !partial {
            rows = [:]
            shortfalls = [:]
        }
        rowsWallet = owner
        for item in items {
            rows[item.chain.id] = .reading
            shortfalls[item.chain.id] = nil
        }
        var index = 0
        while index < items.count, current() {
            let batch = Array(items[index..<min(index + 3, items.count)])
            index += batch.count
            await withTaskGroup(of: (String, EVMDelegationRevokeEngine.Reading, String?).self) { group in
                for item in batch {
                    let reads = signs(item.chain)
                    group.addTask {
                        #if DEBUG
                        if let fake = await DemoContracts.read(item.chain) { return (item.chain.id, fake, nil) }
                        #endif
                        let reading = await EVMDelegationRevokeEngine.read(item.account)
                        guard case .delegated = reading, reads, let engine = EVMDelegationRevokeEngine(chain: item.chain) else {
                            return (item.chain.id, reading, nil)
                        }
                        return (item.chain.id, reading, await engine.feeShortfall(account: item.account))
                    }
                }
                for await (id, reading, shortfall) in group where current() {
                    rows[id] = .result(reading)
                    shortfalls[id] = shortfall
                }
            }
        }
    }
}

/// O alto das telas de contrato instalado: a cena em pixels, o titulo e a linha de baixo, centrados, como "Remover
/// carteira" (`RemoveWalletScreen`).
private struct ContractSceneHeader: View {
    let mode: PixelContractScene.Mode
    let title: String
    var subtitle: String? = nil

    static let sceneHeight: CGFloat = 156
    /// O alto da cena sem nada desenhado fora da remocao: o que centraliza desconta (14/12/2026).
    static var headroom: CGFloat { PixelContractScene.headroom(height: sceneHeight) }

    var body: some View {
        VStack(spacing: Space.xs) {
            PixelContractScene(mode: mode).frame(width: 150, height: Self.sceneHeight)
            Text(verbatim: title)
                .typeStyle(.title).foregroundStyle(Palette.ink)
                .padding(.top, Space.xs)
            if let subtitle {
                Text(verbatim: subtitle).typeStyle(.body).foregroundStyle(Palette.inkSoft)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// O contrato instalado na conta, em pixels cheios como a lixeira de "Remover carteira" (`PixelTrashScene`): a conta e uma
/// carteira, com o encaixe no alto; o contrato e um bloco com duas linhas de codigo e duas pernas que entram no encaixe.
/// Mesma celula, mesmos cinzas que cifram de leve, mesma cadencia. Com Reduzir Movimento, um quadro parado que conta o mesmo.
struct PixelContractScene: View {
    enum Mode: Equatable {
        /// Antes de conferir, ou sem resposta: o bloco e um vulto que cifra, sem saber se esta ali.
        case idle
        /// Conferindo: o vulto, e uma faixa clara que desce e sobe pela conta.
        case checking
        /// Contrato instalado: o bloco firma no encaixe (sai do vulto) e pulsa, com as pernas acendendo.
        case installed
        /// Nada instalado: o vulto se apaga e o encaixe fica vazio.
        case clear
        /// A remocao: o bloco pulsa, se solta do encaixe, sobe e se desfaz pixel a pixel. Em volta.
        case removing
    }

    let mode: Mode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()

    private static let pitch: CGFloat = 6, cell: CGFloat = 4.9
    private static let period = 4.2
    /// A conta, 17 por 10: a carteira cheia, o fecho do lado com o botao claro, e no alto o encaixe (s).
    private static let wallet = ["#####sssssss#####", "#################", "#################", "###########------", "###########-o----",
                                 "###########------", "#################", "#################", "#################", "#################"]
    /// O contrato, 9 por 6: o bloco com duas linhas de codigo e as duas pernas (p), que caem no encaixe.
    private static let block = [".#######.", "##-----##", "#########", "##---####", ".#######.", "..p...p.."]
    /// Onde o bloco fica na conta: da coluna 4 a 12, com as pernas na linha do encaixe.
    private static let blockColumn = 4

    /// O alto vazio numa cena desta altura: acima do bloco encaixado so passa o bloco subindo na remocao (as mesmas contas de
    /// `draw`: a conta com duas linhas de folga embaixo, o bloco cinco linhas acima dela).
    static func headroom(height: CGFloat) -> CGFloat {
        max(0, height - CGFloat(wallet.count + 2 + 5) * pitch)
    }

    var body: some View {
        // A cada quadro da tela, como a lixeira.
        TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { timeline in
            let t = reduceMotion ? restingTime : timeline.date.timeIntervalSince(start)
            let clock = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in draw(context, size: size, t: t, clock: clock) }
        }
        .onAppear { start = Date() }
        // Outro estado: a historia dele comeca do zero (o bloco sai do vulto, o vulto se apaga).
        .onChange(of: mode) { _, _ in start = Date() }
        .accessibilityHidden(true)
    }

    /// Com Reduzir Movimento: o bloco firme, o vulto apagado, a faixa no meio; na remocao, o bloco ja solto acima do encaixe.
    private var restingTime: Double { mode == .removing ? 1.95 : 4 }

    private func draw(_ context: GraphicsContext, size: CGSize, t: Double, clock: Double) {
        let p = Self.pitch
        let x0 = (size.width - 17 * p) / 2
        // A conta embaixo, com duas linhas de folga; o bloco encaixado acima dela; o resto do alto e o caminho da remocao.
        let walletTop = size.height - CGFloat(Self.wallet.count + 2) * p
        let dockTop = walletTop - 5 * p
        let blockX = x0 + CGFloat(Self.blockColumn) * p

        func bit(_ a: Int, _ b: Int, _ rate: Double = 2.5) -> Double {
            let phase = PixelFill.noise(a, b, 0x7A5)
            let beat = clock * rate * (0.6 + 0.8 * phase) + phase * 8
            let step = beat.rounded(.down)
            let x = PixelFill.noise(a, b, Int(step)), y = PixelFill.noise(a, b, Int(step) + 1)
            return x + (y - x) * Self.smooth(beat - step)
        }
        func square(_ x: CGFloat, _ y: CGFloat, _ tone: Double, _ alpha: Double = 1, scale: CGFloat = 1) {
            guard alpha > 0.01 else { return }
            let side = Self.cell * scale
            let r = CGRect(x: x - side / 2, y: y - side / 2, width: side, height: side)
            context.fill(Path(roundedRect: r, cornerRadius: side * 0.22), with: .color(PixelFill.gray(tone).opacity(min(alpha, 1))))
        }

        // A faixa da conferencia: desce e sobe pelo bloco e pela conta; o que ela cruza clareia.
        let scanning = mode == .checking
        let scanTop = dockTop - p, scanBottom = walletTop + CGFloat(Self.wallet.count) * p
        let sweep = reduceMotion ? 0.5 : (sin(t * 2 * .pi / 2.4 - .pi / 2) + 1) / 2
        let scanY = scanTop + CGFloat(sweep) * (scanBottom - scanTop)
        func lit(_ tone: Double, _ y: CGFloat) -> Double {
            guard scanning else { return tone }
            let glow = exp(-pow(Double((y - scanY) / (1.1 * p)), 2))
            return tone + (0.95 - tone) * 0.45 * glow
        }

        // O pulso do contrato instalado: a cada 2,6 s, o bloco clareia e as pernas acendem no encaixe.
        func pulse(_ since: Double) -> Double {
            guard !reduceMotion, since > 0 else { return 0 }
            let local = since.truncatingRemainder(dividingBy: 2.6)
            return local < 0.6 ? pow(sin(.pi * local / 0.6), 2) : 0
        }

        // A remocao, em volta: nasce encaixado, pulsa, solta (o encaixe pisca), sobe e se desfaz.
        let loop = mode == .removing ? (reduceMotion ? t : t.truncatingRemainder(dividingBy: Self.period)) : 0
        let release = mode == .removing ? Self.bump(loop, from: 1.25, to: 1.6) : 0
        let lift = mode == .removing ? Self.easeOut((loop - 1.55) / 0.8) * 6 * Double(p) + Self.bump(loop, from: 1.3, to: 1.55) * 0.4 * Double(p) : 0

        let glow: Double
        switch mode {
        case .installed: glow = pulse(t - 1.0)
        case .removing: glow = Self.bump(loop, from: 0.5, to: 1.1)
        default: glow = 0
        }
        // O encaixe acende com as pernas dentro; solto, pisca uma vez.
        let socketGlow = mode == .installed || mode == .removing ? 0.3 * glow + 0.35 * release : 0

        // A conta.
        for (row, line) in Self.wallet.enumerated() {
            for (column, mark) in line.enumerated() where mark != "." {
                let y = walletTop + (CGFloat(row) + 0.5) * p
                var tone: Double
                switch mark {
                case "-": tone = 0.3
                case "o": tone = 0.9
                case "s": tone = 0.22 + 0.05 * bit(column, row + 60) + socketGlow
                default: tone = 0.56 + 0.08 * bit(column, row)
                }
                square(x0 + (CGFloat(column) + 0.5) * p, y, lit(tone, y))
            }
        }

        // O bloco: vulto, firme ou indo embora.
        for (row, line) in Self.block.enumerated() {
            for (column, mark) in line.enumerated() where mark != "." {
                let x = blockX + (CGFloat(column) + 0.5) * p
                var y = dockTop + (CGFloat(row) + 0.5) * p
                let ghost = 0.12 + 0.14 * bit(column, row + 80, 4)
                let solid: Double = switch mark {
                case "-": 0.36
                case "p": 0.7 + 0.25 * glow
                default: 0.86 + 0.06 * bit(column, row + 30) + 0.1 * glow
                }
                let seed = PixelFill.noise(column, row, 0x2B7)
                switch mode {
                case .idle, .checking:
                    square(x, y, lit(ghost, y))
                case .clear:
                    // O vulto se apaga, cada pixel no seu instante.
                    let gone = reduceMotion ? 1 : Self.smooth((t - 0.35 * seed) / 0.4)
                    square(x, y, ghost, 1 - gone)
                case .installed:
                    // Sai do vulto e firma, cada pixel no seu instante.
                    let born = reduceMotion ? 1 : Self.smooth((t - 0.45 * seed) / 0.45)
                    square(x, y, ghost + (solid - ghost) * born)
                case .removing:
                    let born = Self.smooth((loop - 0.5 * seed) / 0.4)
                    let gone = Self.clamp((loop - 2.15 - 0.4 * PixelFill.noise(column, row, 0x10C)) / 0.35)
                    y -= CGFloat(lift) + CGFloat(gone) * 8
                    square(x, y, solid, born * (1 - gone), scale: 1 - 0.7 * CGFloat(gone))
                }
            }
        }

        // A faixa clara, por cima de tudo.
        if scanning {
            for column in -1...17 {
                square(x0 + (CGFloat(column) + 0.5) * p, scanY, 0.96, 0.85)
            }
        }
    }

    private static func clamp(_ x: Double) -> Double { min(max(x, 0), 1) }
    private static func smooth(_ x: Double) -> Double { let c = clamp(x); return c * c * (3 - 2 * c) }
    private static func easeOut(_ x: Double) -> Double { let c = 1 - clamp(x); return 1 - c * c * c }
    /// Sobe e desce uma vez entre `from` e `to` (o seno ao quadrado).
    private static func bump(_ t: Double, from: Double, to: Double) -> Double {
        guard t > from, t < to else { return 0 }
        return pow(sin((t - from) / (to - from) * .pi), 2)
    }
}

enum InstalledContracts {
    /// Por que o botao de remover nao aparece: nil quando aparece; vazio na carteira de observacao (sem botao e sem texto).
    static func unavailable(_ wallet: WalletMeta, chain: Chain) -> String? {
        if wallet.isCold { return EVMDelegationRevokeText.coldUnsupported }
        if wallet.isWatchOnly { return "" }
        if !EVMDelegationRevokeEngine.supports(chain) { return EVMDelegationRevokeText.unsupportedChain }
        return nil
    }
}

struct RemoveDelegationTarget: Identifiable {
    let walletID: UUID
    let chain: Chain
    let account: DerivedAccount
    var id: String { "\(walletID.uuidString)|\(chain.id)" }
}

/// A5 (caca de bugs de 09/12/2026): quem apresenta a folha da remocao aberta por um aviso. A folha presa ao botao saia junto
/// com ele: a remocao confirmada tira a marca de delegacao, o aviso (e o botao) some, e a folha fechava sozinha logo depois
/// de "Contrato removido", levando o aviso de senha vazada. Presa a raiz da tela (Receber, Envio, Troca, Ponte), que nao
/// depende da marca, ela fica ate o dono fechar.
struct RemoveDelegationPresenter: Sendable {
    let present: @MainActor @Sendable (RemoveDelegationTarget) -> Void
}

extension EnvironmentValues {
    @Entry var removeDelegationPresenter: RemoveDelegationPresenter?
}

private struct RemoveDelegationHost: ViewModifier {
    @State private var removing: RemoveDelegationTarget?

    func body(content: Content) -> some View {
        let binding = $removing
        content
            .environment(\.removeDelegationPresenter, RemoveDelegationPresenter { binding.wrappedValue = $0 })
            .fullScreenCover(item: $removing) { RemoveDelegationSheet(target: $0) { _ in } }
    }
}

extension View {
    /// A raiz de uma tela que mostra o `RemoveDelegationButton`: a folha da remocao e apresentada daqui (A5).
    func removeDelegationHost() -> some View { modifier(RemoveDelegationHost()) }
}

/// O botao "Remover contrato desta conta" dos avisos de delegacao (Receber e revisao da troca): so aparece na carteira
/// com chave neste app, numa rede com tipo 4 e com a marca de delegacao lida nesta rede.
struct RemoveDelegationButton: View {
    let wallet: WalletMeta
    let chain: Chain
    @Environment(\.removeDelegationPresenter) private var presenter
    /// So sem `removeDelegationHost` acima (nenhuma tela de hoje): a folha presa ao botao.
    @State private var removing: RemoveDelegationTarget?

    static func shows(_ wallet: WalletMeta, chain: Chain) -> Bool {
        wallet.foreignControl?[chain.id]?.kind == .delegation && wallet.foreignControl?[chain.id]?.detail != nil
            && wallet.account(chain) != nil && InstalledContracts.unavailable(wallet, chain: chain) == nil
    }

    var body: some View {
        if Self.shows(wallet, chain: chain), let account = wallet.account(chain) {
            Button {
                let target = RemoveDelegationTarget(walletID: wallet.id, chain: chain, account: account)
                if let presenter { presenter.present(target) } else { removing = target }
            } label: {
                Text(verbatim: EVMDelegationRevokeText.title).typeStyle(.action).frame(maxWidth: .infinity).frame(height: Height.secondary)
            }
            .buttonStyle(AccentStyle())
            .accessibilityIdentifier("remover-contrato")
            .fullScreenCover(item: $removing) { RemoveDelegationSheet(target: $0) { _ in } }
        } else if wallet.isCold, wallet.foreignControl?[chain.id]?.kind == .delegation {
            Text(verbatim: EVMDelegationRevokeText.coldUnsupported).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
        } else if !wallet.isWatchOnly, wallet.foreignControl?[chain.id]?.kind == .delegation, !EVMDelegationRevokeEngine.supports(chain) {
            // M1 (revisao final de 08/12/2026): o contrato visto numa rede em que o app nao remove. Sem botao, mas com o porque.
            Text(verbatim: EVMDelegationRevokeText.unsupportedChain).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("remover-contrato-sem-rede")
        }
    }
}

/// A remocao, no formato das telas de aviso que assinam e custam taxa (redesenhada a pedido do dono, 10/12/2026): a cena do
/// contrato se soltando no alto, o contrato e a conta inteiros na placa, o que acontece ao remover, a taxa da rede e o
/// deslizar de pixels no rodape; depois dele, o PIN ou o rosto de sempre. Por baixo, o mesmo de antes: plano, conferencia
/// dos bytes, credencial, transmissao, recibo e a releitura do codigo da conta.
struct RemoveDelegationSheet: View {
    enum Stage: Equatable {
        case preparing
        case review
        case sending
        case waiting(String)
        case removed
        /// Outro contrato (com o endereco) ou outro codigo, visto em tres leituras seguidas depois do recibo.
        case stillInstalled(String?)
        /// A rede ainda nao confirmou no tempo da tela: segue na Atividade.
        case pending
        /// O recibo confirmou e as leituras se esgotaram sem os operadores mostrarem a conta sem o contrato (B9).
        case notShown
    }

    let target: RemoveDelegationTarget
    let finished: (Bool) -> Void

    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    @Environment(\.dismiss) private var dismiss
    @State private var stage: Stage = .preparing
    @State private var plan: SigningPlan?
    /// O contrato de quando o plano foi montado: o mesmo, depois do recibo, e leitura atrasada (M1).
    @State private var original: EVMAddress?
    @State private var sent: EVMDelegationRevokeEngine.Sent?
    @State private var settling = false
    @State private var error: String?
    @State private var working = false
    /// O deslizar volta ao comeco quando a remocao nao sai desta tela (cancelou o rosto, erro antes de enviar).
    @State private var slideAttempt = 0
    #if DEBUG
    /// `-tela contratos-remover`: a revisao com linhas de exemplo, sem rede e sem plano (o deslizar nao assina nada).
    @State private var demoReview: PlanReview?
    #endif

    private var chain: Chain { target.chain }

    /// O que a revisao mostra: as linhas do plano, nunca a intencao.
    private var review: PlanReview? {
        #if DEBUG
        if let demoReview { return demoReview }
        #endif
        return plan?.review
    }

    /// A linha "O que esta transacao faz" do plano: vai para o ponto "O que a remocao faz", e nao se repete nas linhas.
    private static var doesLabel: String { kitText("O que esta transação faz") }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    ContractSceneHeader(mode: sceneMode, title: headerTitle, subtitle: headerSubtitle)
                    VStack(alignment: .leading, spacing: Space.md) {
                        content
                        if let error {
                            Banner(kind: .failure, title: error).accessibilityIdentifier("remover-erro")
                        }
                    }
                    .padding(.top, Space.lg)
                }
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.xs)
                .padding(.bottom, Space.md)
            }
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaInset(edge: .bottom) { footer }
            .background(Palette.void.ignoresSafeArea())
            .animation(Motion.crossfade, value: stage)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    // B7 (revisao final de 08/12/2026): durante "Enviando", nada fecha a tela.
                    if stage != .sending {
                        Button { dismiss() } label: {
                            Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                        }
                        .accessibilityLabel("Fechar")
                    }
                }
            }
        }
        .interactiveDismissDisabled(stage == .sending)
        .task {
            #if DEBUG
            if let demo = DemoContracts.review(target) {
                demoReview = demo
                stage = .review
                return
            }
            #endif
            await prepare()
        }
    }

    // MARK: Cabecalho

    private var sceneMode: PixelContractScene.Mode {
        switch stage {
        case .preparing, .stillInstalled: return .installed
        case .review, .sending, .waiting: return .removing
        case .removed: return .clear
        case .pending, .notShown: return .checking
        }
    }

    private var headerTitle: String {
        switch stage {
        case .removed: return String(localized: "Contrato removido")
        case .stillInstalled: return String(localized: "O contrato continua na conta")
        case .pending, .notShown: return String(localized: "Remoção enviada")
        case .preparing, .review, .sending, .waiting: return EVMDelegationRevokeText.title
        }
    }

    private var headerSubtitle: String? {
        switch stage {
        // B4: com o erro da preparacao, sem o "lendo" (a leitura acabou).
        case .preparing: return error == nil ? String(localized: "Lendo a conta em dois operadores") : nil
        case .review: return String(localized: "Antes de deslizar, confira o contrato e a taxa.")
        case .sending: return String(localized: "Enviando")
        case .waiting: return settling ? EVMDelegationRevokeText.stillReading : String(localized: "Enviada. Esperando a rede confirmar.")
        case .removed: return String(localized: "Na rede \(chain.name).")
        case .stillInstalled: return nil
        case .pending: return String(localized: "A rede ainda não confirmou. Confira de novo em Contratos instalados na carteira daqui a pouco.")
        case .notShown: return EVMDelegationRevokeText.confirmedNotShown
        }
    }

    // MARK: Conteudo

    @ViewBuilder
    private var content: some View {
        switch stage {
        case .preparing, .sending:
            EmptyView()
        case .review:
            if let review { reviewBody(review) }
        case .waiting:
            sentNotes
        case .removed:
            Banner(kind: .caution, title: EVMDelegationRevokeText.leakWarning)
                .accessibilityIdentifier("remover-feito")
            InfoPoint(icon: "externaldrive", title: String(localized: "O que fica"), detail: EVMDelegationRevokeText.storageNote)
            sentNotes
        case .stillInstalled(let delegate):
            Banner(kind: .failure, title: delegate.map(EVMDelegationRevokeText.reinstalled) ?? EVMDelegationRevokeText.stillInstalled)
        case .pending:
            sentNotes
        case .notShown:
            sentNotes.accessibilityIdentifier("remover-confirmou-sem-mostrar")
        }
    }

    /// O contrato e a conta inteiros na placa clara (conferiveis caractere por caractere), o que a remocao e, faz e deixa,
    /// as demais linhas do plano (a taxa da rede antes de assinar) e o aviso fixo.
    @ViewBuilder
    private func reviewBody(_ review: PlanReview) -> some View {
        PlanVerbatimPlate(review: review)
        VStack(alignment: .leading, spacing: Space.md) {
            InfoPoint(icon: "doc.text", title: String(localized: "O que é"),
                      detail: String(localized: "Um contrato instalado pela EIP-7702. Enquanto estiver na conta, ele pode mover o que entrar nela."))
            if let does = review.lines.first(where: { $0.label == Self.doesLabel }) {
                InfoPoint(icon: "minus.circle.fill", title: String(localized: "O que a remoção faz"), detail: does.value)
            }
            InfoPoint(icon: "externaldrive", title: String(localized: "O que fica"), detail: EVMDelegationRevokeText.storageNote)
        }
        .padding(.vertical, Space.xs)
        // B1: de qual carteira e a conta, antes das linhas do plano (como no Android).
        DetailRows(rows: walletRow + review.lines.filter { !$0.verbatim && $0.label != Self.doesLabel }.map { ($0.label, $0.value) })
        Banner(kind: .risk, title: EVMDelegationRevokeText.leakWarning)
    }

    private var walletRow: [(String, String)] {
        guard let name = session.metadata.wallets.first(where: { $0.id == target.walletID })?.name else { return [] }
        return [(String(localized: "Carteira"), name)]
    }

    /// Por qual rota saiu (a publica, quando a privada da Ethereum recusou) e se houve a simulacao (B2, M3).
    @ViewBuilder
    private var sentNotes: some View {
        if let sent {
            if chain.evmChainID == 1, !sent.privately {
                Text(verbatim: EVMDelegationRevokeText.publicRoute).typeStyle(.note).foregroundStyle(Palette.inkSoft)
            }
            if !sent.simulated {
                Text(verbatim: EVMDelegationRevokeText.notSimulated).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Rodape

    @ViewBuilder
    private var footer: some View {
        switch stage {
        case .review:
            ActionFooter {
                // O deslizar de pixels, como em todo passo que assina: um toque sem querer nao remove.
                SlideToConfirm(title: String(localized: "Deslize para remover"), enabled: review != nil && !working) {
                    Task {
                        await sign()
                        if stage == .review { slideAttempt += 1 }
                    }
                }
                .id(slideAttempt)
                .accessibilityIdentifier("remover-assinar")
            }
        case .preparing:
            // B4: a preparacao falhou: o plano e refeito aqui, sem fechar e abrir a tela.
            if error != nil {
                ActionFooter {
                    PrimaryButton(title: String(localized: "Tentar de novo"), loading: working) {
                        Task {
                            guard !working else { return }
                            working = true
                            defer { working = false }
                            await prepare()
                        }
                    }
                    .accessibilityIdentifier("remover-preparar-de-novo")
                }
            }
        case .sending, .waiting:
            EmptyView()
        case .removed, .stillInstalled, .pending, .notShown:
            ActionFooter {
                PrimaryButton(title: String(localized: "Fechar")) { dismiss() }
            }
        }
    }

    // MARK: Remocao

    private var address: String { target.account.address }

    /// `reason`: por que o plano esta sendo refeito (a transmissao que falhou, B4). Fica na tela junto com o resultado.
    private func prepare(after reason: String? = nil) async {
        guard plan == nil, stage == .preparing else { return }
        error = nil
        func failed(_ text: String) { error = reason.map { "\($0)\n\n\(text)" } ?? text }
        guard let wallet = session.metadata.wallets.first(where: { $0.id == target.walletID }),
              InstalledContracts.unavailable(wallet, chain: chain) == nil, let engine = EVMDelegationRevokeEngine(chain: chain) else {
            failed(EVMDelegationRevokeText.unsupportedChain)
            return
        }
        await NonceQueue.prune(session, wallet: target.walletID, chain: chain, address: address)
        do {
            let prepared = try await engine.prepare(walletID: target.walletID, account: target.account,
                                                    nonceQueue: NonceQueue.queue(session, wallet: target.walletID, chain: chain, address: address))
            let made = prepared.plan
            // Os bytes que serao assinados, decodificados: so a remocao desta conta nesta rede passa para a revisao.
            try EVMDelegationRevokeCheck.plan(made, chain: chain, owner: address)
            plan = made
            original = prepared.delegate
            stage = .review
            error = reason
        } catch {
            failed(Self.text(error) ?? String(localized: "Não foi possível preparar a remoção agora. Nada foi assinado."))
        }
    }

    private func sign() async {
        guard let plan, !working, let engine = EVMDelegationRevokeEngine(chain: chain) else { return }
        // O toque duplo nao assina duas vezes (B3): marcado antes de qualquer espera.
        working = true
        defer { working = false }
        error = nil
        guard !plan.isExpired() else {
            // Nonce e taxa ficaram velhos: o plano e refeito, e a revisao volta com os numeros de agora.
            self.plan = nil
            stage = .preparing
            await prepare()
            return
        }
        // De novo antes do PIN ou do rosto: os bytes do plano tem de ser exatamente a remocao.
        guard (try? EVMDelegationRevokeCheck.plan(plan, chain: chain, owner: address)) != nil, plan.walletID == target.walletID else {
            error = String(localized: "Não foi possível preparar a remoção agora. Nada foi assinado.")
            return
        }
        guard (try? await Offload.run({ SigningSelfTest.passed(for: plan) })) == true else {
            error = SigningSelfTest.Failure().errorDescription
            return
        }
        let signed: [SignedTransaction]
        switch await PassphraseGate.shared.sign(plan, session: session, auth: auth, reason: plan.review.title) {
        case .signed(let result): signed = result
        case .cancelled: return
        case .waiting(let wait):
            error = wait
            return
        case .failed(let failure):
            error = (failure as? Signer.Failure) == .passphraseMismatch ? PassphraseGate.mismatchMessage
                : AuthCoordinator.refusalMessage(failure) ?? (failure as? LocalizedError)?.errorDescription
                ?? String(localized: "A remoção não saiu. Nada foi enviado.")
            return
        }
        // B6 (revisao final de 08/12/2026): travou entre assinar e transmitir (o PIN e o rosto esperam): nada e anotado nem
        // sai, como no envio. Destravado, o dono confirma de novo.
        guard session.phase == .unlocked else {
            error = WalletError.locked.errorDescription
            return
        }
        // Na fila de nonces ANTES de transmitir (B1): a transmissao sem resposta pode ter chegado a rede. A gravacao recusada
        // nao e engolida (B3): sem a anotacao, nada sai.
        let pending = EVMDelegationRevokeEngine.pending(signed, plan: plan)
        guard let pending, NonceQueue.record(session, wallet: target.walletID, chain: chain, address: address, nonce: pending.nonce,
                                             hash: pending.id, privately: chain.evmChainID == 1) else {
            error = String(localized: "A remoção não saiu. Nada foi enviado.")
            return
        }
        stage = .sending
        // Item 4 (auditoria de 17/12/2026): o envio em curso conta como trafego da carteira dele no intervalo da troca.
        let gapPass = WalletSwitchGap.shared.sending(session.metadata.wallets.first { $0.id == target.walletID })
        defer { WalletSwitchGap.shared.ended(gapPass) }
        do {
            let sent = try await engine.broadcast(signed, plan: plan)
            self.sent = sent
            // A mesma entrada, ja gravada antes do envio, agora com a rota por onde saiu de fato: se esta gravacao falhar, a de
            // antes continua valendo (a poda so espera um pouco mais, como na rota privada).
            NonceQueue.record(session, wallet: target.walletID, chain: chain, address: address, nonce: sent.nonce, hash: sent.id, privately: sent.privately)
            // Na Atividade, ja pendente (B7).
            if session.phase == .unlocked { ActivityFeed.shared.noteSent(EVMDelegationRevokeEngine.activityEntry(sent, chain: chain), wallet: target.walletID) }
            stage = .waiting(sent.id)
            await follow(sent.id, engine: engine)
        } catch {
            if let failure = error as? EVMDelegationRevokeEngine.BroadcastFailure, !failure.maybeSent {
                NonceQueue.forget(session, wallet: target.walletID, chain: chain, address: address, hash: pending.id)
            }
            let reason = Self.text(error) ?? String(localized: "A remoção não saiu. Confira a Atividade antes de tentar de novo.")
            // O plano nao serve mais (o nonce pode ter sido gasto): e refeito (B4), com o motivo na tela. O deslizar volta a
            // funcionar com o plano novo; com a transmissao que talvez tenha saido, a fila de nonces ocupada faz o motor
            // recusar o plano novo, e a tela diz por que.
            self.plan = nil
            stage = .preparing
            await prepare(after: reason)
        }
    }

    /// O recibo (a regra de tres operadores do leitor) e, confirmada, o codigo da conta em todos os operadores.
    private func follow(_ id: String, engine: EVMDelegationRevokeEngine) async {
        let deadline = Date().addingTimeInterval(240)
        while Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(4))
            // Auditoria de 17/12/2026, M3: so com a carteira da remocao aberta e o app destravado, contada no intervalo da troca
            // de carteira; com outra aberta, esta volta nao pergunta.
            guard let status = await WalletSwitchGap.shared.polling(target.walletID, session: session, { await engine.status(id) }) else { continue }
            switch status {
            case .pending: continue
            case .failed, .confirmed:
                // A remocao vale mesmo com a execucao falhando: o que decide e o codigo da conta, ate sair do contrato
                // antigo (M1): o mesmo contrato e leitura atrasada; so outro, tres vezes seguidas, e o aviso forte.
                guard let original else {
                    stage = .pending
                    return
                }
                settling = true
                defer { settling = false }
                switch await engine.settle(target.account, original: original) {
                case .removed:
                    stage = .removed
                    finished(true)
                    await NonceQueue.prune(session, wallet: target.walletID, chain: chain, address: address)
                    // A marca sai pela conferencia de sempre (todos os operadores), e a conta volta a receber e trocar.
                    _ = await session.checkForeignControl(target.walletID, chains: [chain.id]).value
                case .reinstalled(let delegate):
                    stage = .stillInstalled(delegate?.checksummed)
                    finished(false)
                case .pending:
                    // B9: o recibo confirmou; o que falta e os operadores mostrarem a conta sem o contrato.
                    stage = .notShown
                }
                return
            }
        }
        stage = .pending
    }

    static func text(_ error: Error) -> String? {
        if let failure = error as? EVMDelegationRevokeEngine.BroadcastFailure, case .message(let text) = failure.error { return text }
        if case SendEngineError.message(let text)? = error as? SendEngineError { return text }
        return nil
    }
}
