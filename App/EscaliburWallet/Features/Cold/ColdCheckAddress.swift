import EscaliburChains
import EscaliburCold
import Observation
import SwiftUI

/// Conferir no aparelho o endereco de recebimento (galeria D): um toque; a Escalibur Cold calcula o endereco sozinha e o
/// mostra na tela dela, e o dono compara com o do app. Se o que voltou do aparelho ja for diferente do que o app guardou,
/// nem chega a comparar: "Nao use este endereco".
@MainActor
@Observable
final class ColdCheckModel {
    enum Screen: Equatable {
        case tap
        case compare
        case different
        case problem(Problem)
    }

    enum Problem: Equatable {
        case movedAway
        case wrongDevice
        /// O aparelho ainda nao mostra tela depois de um toque (NFC-FORMATO 7.2, item 4): depende do firmware.
        case deviceCannotShow
        case nfcUnavailable
        case nfcBusy
        case failed
    }

    var screen: Screen
    let chain: Chain
    let address: String
    var reading: Bool { reader.isReading }
    private let device: [UInt8]
    private let walletID: UUID
    private let reader = NFCTapReader()
    private var task: Task<Void, Never>?

    init(chain: Chain, address: String, wallet: WalletMeta?, start: Screen = .tap) {
        self.chain = chain
        self.address = address
        self.device = wallet?.coldDeviceKey ?? []
        self.walletID = wallet?.id ?? UUID()
        self.screen = start
        ColdLockout.register(self) { $0.cancel() }
    }

    func tap() {
        guard NFCTapReader.available else { return screen = .problem(.nfcUnavailable) }
        task?.cancel()
        let flow = ColdTapFlow(purpose: .checkAddress) { [weak self] stage in
            await MainActor.run { self?.stage(stage) }
        }
        reader.begin(flow.transport, alert: String(localized: "Toque 1 de 1. Encoste para o aparelho mostrar o endereço.")) { [weak self] error in
            self?.sheetFailed(error)
        }
        let chain = chain, device = device, walletID = walletID, expected = address
        task = Task {
            do {
                let shown = try await flow.checkAddress(chain, credentials: ColdServices.credentials, host: ColdServices.host, expectedDevice: device)
                await MainActor.run {
                    self.reader.finish(ColdTexts.sheetMoveAway)
                    // O aparelho calculou outro endereco: o do app nao e o dele, e nem se compara.
                    self.screen = shown == expected ? .compare : .different
                }
            } catch is CancellationError {
            } catch {
                await MainActor.run { self.failed(error) }
            }
            let records = await flow.records().map { record -> ColdTapRecord in
                var r = record
                r.walletID = walletID
                r.context = String(localized: "Endereço de \(chain.name)")
                return r
            }
            try? await ColdServices.tapLog.append(contentsOf: records)
        }
    }

    func cancel() {
        task?.cancel()
        reader.fail(ColdTexts.sheetCancelled)
    }

    private func stage(_ stage: ColdTapStage) {
        if case .interrupted(let error, _) = stage {
            reader.fail(ColdTexts.sheetError(error))
            if error != .cancelled { screen = .problem(error == .wrongDevice ? .wrongDevice : .movedAway) }
        }
    }

    private func sheetFailed(_ error: ColdNFCError) {
        switch error {
        case .unavailable: screen = .problem(.nfcUnavailable)
        case .readerBusy: screen = .problem(.nfcBusy)
        case .wrongDevice: screen = .problem(.wrongDevice)
        case .movedAway, .noResponse, .sessionTimedOut: screen = .problem(.movedAway)
        default: break
        }
    }

    private func failed(_ error: Error) {
        reader.fail(ColdTexts.sheetFailed)
        switch error {
        case ColdError.device(let failure) where failure.isNoScreenDuringTap: screen = .problem(.deviceCannotShow)
        case ColdNFCError.wrongDevice, ColdError.wrongDevice, ColdError.notPaired: screen = .problem(.wrongDevice)
        case ColdNFCError.movedAway, ColdNFCError.sessionTimedOut, ColdNFCError.noResponse: screen = .problem(.movedAway)
        case ColdNFCError.readerBusy: screen = .problem(.nfcBusy)
        default: screen = .problem(.failed)
        }
    }
}

struct ColdCheckAddressFlow: View {
    @State private var model: ColdCheckModel
    @Environment(\.openURL) private var openURL
    let close: () -> Void

    init(model: ColdCheckModel, close: @escaping () -> Void) {
        _model = State(initialValue: model)
        self.close = close
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                ColdCornerButton(systemImage: "xmark", label: "Fechar") {
                    model.cancel()
                    close()
                }
                Spacer()
            }
            .padding(.horizontal, Space.md)
            content
        }
        .background(Palette.void.ignoresSafeArea())
        .coldClosesOnLock {
            model.cancel()
            close()
        }
        .accessibilityIdentifier("fria-conferir-\(Self.identifier(model.screen))")
    }

    @ViewBuilder
    private var content: some View {
        switch model.screen {
        case .tap:
            VStack(spacing: 0) {
                Spacer(minLength: Space.md)
                ColdDeviceArt(screen: .tapToSign(step: 1, of: 1, check: true), withPhone: true, height: 220)
                ColdCentered(title: String(localized: "Conferir no aparelho"),
                             body: String(localized: "Com a tela Encoste o celular aberta no aparelho. Depois do toque, ele mostra o endereço de \(model.chain.name)."),
                             note: ColdCentered.stepNote(1, 1))
                    .padding(.top, Space.lg)
                Spacer()
                ActionFooter { PrimaryButton(title: String(localized: "Encostar"), loading: model.reading) { model.tap() } }
            }
        case .compare:
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 0) {
                        ColdDeviceArt(screen: .compare(network: model.chain.name, address: model.address), height: 220).padding(.top, Space.sm)
                        ColdCentered(title: String(localized: "Compare com o aparelho"),
                                     body: String(localized: "As pontas em amarelo têm de ser iguais nas duas telas. Confira também o meio."))
                            .padding(.top, Space.lg)
                        AddressBlocks(address: model.address).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, Space.lg).padding(.horizontal, Space.gutter)
                    }
                }
                ActionFooter {
                    PrimaryButton(title: String(localized: "São iguais"), action: close)
                    Button { model.screen = .different } label: {
                        Text("São diferentes").typeStyle(.action).foregroundStyle(Palette.down)
                            .frame(maxWidth: .infinity).frame(height: Height.secondary)
                    }
                    .accessibilityIdentifier("fria-conferir-diferentes")
                }
            }
        case .different:
            VStack(spacing: 0) {
                Spacer()
                ColdSeal(systemImage: "xmark.octagon.fill", tint: Palette.down, fill: Palette.downTint)
                VStack(spacing: Space.xs) {
                    Text("Não use este endereço").typeStyle(.title).foregroundStyle(Palette.ink)
                    Text("O endereço do app não é o do aparelho. Não receba nele e não envie nada desta carteira até reinstalar o app pela App Store.")
                        .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                    Text("O que está na Escalibur Cold só sai com a sua confirmação no aparelho.")
                        .typeStyle(.body).foregroundStyle(Palette.ink).padding(.top, Space.sm)
                }
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Space.gutter).padding(.top, Space.md)
                Spacer()
                ActionFooter {
                    PrimaryButton(title: String(localized: "Concluir"), action: close)
                    TertiaryButton(title: String(localized: "Falar com o suporte")) {
                        if let url = URL(string: "mailto:support@escaliburwallet.com") { openURL(url) }
                    }
                }
            }
        case .problem(let problem):
            problemScreen(problem)
        }
    }

    @ViewBuilder
    private func problemScreen(_ problem: ColdCheckModel.Problem) -> some View {
        switch problem {
        case .movedAway:
            ColdNoticeScreen(icon: "wave.3.right", title: String(localized: "O iPhone saiu antes do fim"),
                             body: String(localized: "Encoste de novo e segure parado até vibrar."), note: ColdCentered.stepNote(1, 1),
                             action: String(localized: "Encostar de novo"), loading: model.reading) { model.tap() }
        case .wrongDevice:
            ColdNoticeScreen(icon: "candybarphone", tint: Palette.caution, fill: Palette.cautionTint,
                             title: String(localized: "Este não é o aparelho desta carteira"),
                             body: String(localized: "A Escalibur Cold que você encostou não está conectada a este iPhone. Encoste a Escalibur Cold desta carteira."),
                             action: String(localized: "Encostar de novo"), loading: model.reading) { model.tap() }
        case .deviceCannotShow:
            ColdNoticeScreen(icon: "cpu", title: String(localized: "O aparelho ainda não mostra o endereço por aproximação"),
                             body: String(localized: "Esta versão da Escalibur Cold não abre a tela Confira com o app depois do toque. Nada mudou na carteira."),
                             action: String(localized: "Entendi"), loading: false, perform: close)
        case .nfcUnavailable:
            ColdNoticeScreen(icon: "iphone", title: String(localized: "Este aparelho não lê NFC"),
                             body: String(localized: "Use um iPhone com NFC para conferir o endereço na Escalibur Cold."),
                             action: String(localized: "Entendi"), loading: false, perform: close)
        case .nfcBusy:
            ColdNoticeScreen(icon: "wave.3.right", title: String(localized: "O NFC do iPhone está ocupado"),
                             body: String(localized: "Outro app ou a Carteira da Apple está usando o leitor agora. Feche e tente de novo."),
                             action: String(localized: "Tentar de novo"), loading: model.reading) { model.tap() }
        case .failed:
            ColdNoticeScreen(icon: "exclamationmark", title: String(localized: "Não deu certo"),
                             body: String(localized: "A conversa com a Escalibur Cold parou no meio. Tente de novo."),
                             action: String(localized: "Tentar de novo"), loading: model.reading) { model.tap() }
        }
    }

    static func identifier(_ screen: ColdCheckModel.Screen) -> String {
        switch screen {
        case .tap: return "encostar"
        case .compare: return "comparar"
        case .different: return "diferente"
        case .problem: return "aviso"
        }
    }
}

/// Abrir a conferencia de um endereco (do Receber ou dos ajustes da fria).
struct ColdCheckRoute: Identifiable {
    let chain: Chain
    let address: String
    var id: String { chain.id + address }
}

/// O cartao "Conferir no aparelho" do Receber de uma carteira fria (galeria D). Desligado com "Em breve" enquanto o
/// firmware nao mostra o endereco por aproximacao: pelo NFC o aparelho recusa `show_display` com o iPhone encostado
/// (NFC-FORMATO 7.2, item 4), e o formato ainda nao tem o pedido "mostre depois do toque".
struct ColdCheckAddressCard: View {
    /// O aparelho ja mostra o endereco depois de um toque.
    static let available = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.sm) {
                Image(systemName: "candybarphone").font(.system(size: 18, weight: .medium)).foregroundStyle(Palette.ink).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Conferir no aparelho").typeStyle(.row).foregroundStyle(Palette.ink)
                    Text("A Escalibur Cold calcula o endereço sozinha. Se for igual, ninguém trocou no caminho.")
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if Self.available {
                    Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                } else {
                    Text("Em breve").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        .padding(.horizontal, Space.xs).padding(.vertical, 3).background(Capsule().fill(Palette.control))
                }
            }
            .padding(Space.md)
            .background(ColdCard())
        }
        .buttonStyle(.plain)
        .disabled(!Self.available)
        .accessibilityIdentifier("receber-fria-conferir")
    }
}
