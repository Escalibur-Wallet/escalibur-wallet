import CoreGraphics
import EscaliburCold
import Observation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// "Imagem da tela do aparelho" (DESIGN 5.6, NFC-FORMATO 7.4): o dono escolhe uma foto da galeria (o seletor do sistema,
/// sem pedir acesso a biblioteca), ajusta o recorte na moldura de 380 x 520 com a barra e o Menu do aparelho por cima, e a
/// foto vai por NFC, em partes, para a tela Receber do celular (desde a 2.13.1.3) ou Conectar um celular (antes, e sem
/// versao conhecida; `ColdPictureScreen`). O aparelho confere, mostra a previa e so grava com o
/// Confirmar nele: o app nunca sabe se o dono confirmou. Nada da foto sai do iPhone por outro caminho, nada vai para arquivo
/// (o seletor entrega os bytes na memoria), e o que ficou na memoria sai quando a tela fecha ou o app trava.
@MainActor
@Observable
final class ColdPictureModel {
    enum Screen: Equatable {
        case loading
        case crop
        /// A tela de encostar, antes do toque (ou entre um toque e outro).
        case tap
        /// O toque esta aberto e as partes estao indo.
        case sending
        /// Entregue: falta o dono conferir e confirmar no aparelho.
        case onDevice
        case problem(Problem)
    }

    enum Problem: Equatable {
        /// A foto nao abre (formato, tamanho, ou recusada pela remontagem antes do ImageIO).
        case unreadable
        /// O seletor nao entregou a foto, nem na segunda vez: ela nao baixou do iCloud.
        case notFetched
        /// O toque caiu no meio: o proximo continua do que o aparelho guardou.
        case movedAway
        /// Ninguem respondeu: o aparelho nao estava na tela da foto.
        case noResponse
        /// O aparelho pediu a licenca deste iPhone (a mesma das leituras).
        case allowOnDevice
        /// Receber do celular recusou este iPhone ainda nao permitido: a permissao so se da em Conectar um celular.
        case allowOnConnect
        /// Outra tela de encostar, outro celular ou outra foto no meio, um pedido de assinatura em andamento.
        case busy
        case locked
        case wrongDevice
        /// Firmware de antes da foto: a mensagem e desconhecida.
        case oldFirmware
        /// O aparelho recusou o formato (o app confere antes; nao deveria acontecer).
        case refused
        /// SHA-256 errado ou parte fora de ordem: o aparelho apagou o que tinha.
        case notReceived
        case noWallet
        case tooLarge
        case nfcUnavailable
        case nfcBusy
        case failed
    }

    var screen: Screen
    var crop = ColdPictureCrop.centered
    private(set) var image: CGImage?
    private(set) var prepared: ColdPreparedPicture?
    /// Os bytes que o aparelho ja tem desta foto.
    private(set) var received = 0
    /// O ultimo ponto da entrega: o que o aparelho confirmou e a parte que esta indo.
    private(set) var progress: ColdPictureProgress?
    private(set) var preparing = false
    /// A busca passou de `slowAfter`: a foto esta vindo do iCloud ("Baixando a foto…").
    private(set) var downloading = false
    var reading: Bool { reader.isReading }
    /// Quando a tela de espera passa a dizer que a foto esta baixando.
    var slowAfter: Duration = .milliseconds(1500)
    /// A pausa antes da segunda tentativa da busca (`ColdPictureFetch`).
    var retryPause: Duration = ColdPictureFetch.retryPause

    private let device: [UInt8]
    private let walletID: UUID
    /// A tela do aparelho para onde o dono vai, pela ultima versao que o aparelho informou.
    let deviceScreen: ColdPictureScreen
    private let reader = NFCTapReader()
    /// A conversa da entrega em andamento: o canal THP fica nela entre uma folha e outra, e o proximo toque continua dele.
    private var flow: ColdTapFlow?
    private var task: Task<Void, Never>?
    /// Quanto a folha procura a etiqueta de novo depois de ela parar de responder no meio.
    var searchWindow: Duration = .seconds(10)
    private var loadTask: Task<Void, Never>?
    /// A busca da ultima foto escolhida, para o "Tentar de novo" pedir a mesma.
    private var fetch: (@Sendable () async throws -> Data?)?

    init(wallet: WalletMeta?, start: Screen = .loading) {
        self.device = wallet?.coldDeviceKey ?? []
        self.walletID = wallet?.id ?? UUID()
        self.deviceScreen = ColdPictureScreen.forFirmware(base: wallet?.coldFirmwareBase, build: wallet?.coldFirmwareBuild)
        self.screen = start
        // O app travou: o leitor para e a foto sai da memoria (`ColdLockout`).
        ColdLockout.register(self) { $0.close() }
    }

    // MARK: A foto

    /// A foto escolhida: os bytes so na memoria, remontados e abertos fora da tela principal; depois, so a imagem reduzida.
    /// O `ColdPickedPhoto` pede JPEG, depois PNG, depois qualquer imagem, como o exemplo da Apple para o seletor.
    func load(_ item: PhotosPickerItem) {
        load { try await item.loadTransferable(type: ColdPickedPhoto.self)?.data }
    }

    /// "Tentar de novo" depois de a foto nao baixar: a mesma foto, do comeco.
    func reload() {
        guard let fetch else { return screen = .problem(.unreadable) }
        load(fetch)
    }

    /// A busca (o seletor, ou nos testes uma de mentira), a segunda tentativa e a abertura, cada falha no seu aviso.
    func load(_ fetch: @escaping @Sendable () async throws -> Data?) {
        loadTask?.cancel()
        endConversation()
        reader.fail(ColdTexts.sheetCancelled)
        self.fetch = fetch
        screen = .loading
        downloading = false
        image = nil
        prepared = nil
        received = 0
        progress = nil
        crop = .centered
        let slowAfter = slowAfter, pause = retryPause
        loadTask = Task {
            let slow = Task {
                try await Task.sleep(for: slowAfter)
                guard !Task.isCancelled else { return }
                downloading = true
            }
            defer { slow.cancel() }
            do {
                let data = try await ColdPictureFetch.fetch(pause: pause, fetch)
                slow.cancel()
                downloading = false
                let opened = try await Task.detached(priority: .userInitiated) { ColdPictureImage(image: try ColdPictureSource.open(data)) }.value
                guard !Task.isCancelled else { return }
                image = opened.image
                screen = .crop
            } catch {
                guard !Task.isCancelled, let failure = ColdPictureFetch.failure(for: error) else { return }
                downloading = false
                screen = .problem(failure == .notFetched ? .notFetched : .unreadable)
            }
        }
    }

    /// O recorte mudou: a foto preparada antes deixa de valer (outro `imagem_id`).
    func cropChanged(_ new: ColdPictureCrop) {
        guard let image else { return }
        crop = new.clamped(width: Double(image.width), height: Double(image.height))
        // Outra foto: a conversa da anterior nao serve mais.
        endConversation()
        prepared = nil
        received = 0
        progress = nil
    }

    /// "Enviar para a Escalibur Cold": corta, codifica e confere; depois, a tela de encostar.
    func prepare() {
        guard let image, !preparing else { return }
        if prepared != nil { return screen = .tap }
        preparing = true
        let crop = crop, source = ColdPictureImage(image: image)
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<ColdPreparedPicture, Error> in
                Result { try ColdPicturePreparer.prepare(try ColdPictureSource.render(source.image, crop: crop)) }
            }.value
            preparing = false
            switch result {
            case .success(let picture):
                prepared = picture
                received = 0
                progress = nil
                screen = .tap
            case .failure(let error as ColdPictureError) where error == .doesNotFit:
                screen = .problem(.tooLarge)
            case .failure:
                screen = .problem(.unreadable)
            }
        }
    }

    /// Volta ao recorte (o X da tela de encostar, ou "Voltar ao recorte" depois de uma recusa).
    func backToCrop() {
        endConversation()
        reader.fail(ColdTexts.sheetCancelled)
        screen = image == nil ? .problem(.unreadable) : .crop
    }

    // MARK: O toque

    /// "Encostar": um canal novo com a credencial; o aparelho diz o que ja tem e as partes seguem dali. Com uma entrega
    /// parada no meio (a folha fechou, o prazo do iPhone venceu), "Continuar o envio" abre outra folha na mesma conversa: o
    /// canal THP e o mesmo, sem handshake de novo, e a parte que ficou pela metade sai de novo pela retransmissao do THP.
    func tap() {
        guard NFCTapReader.available else { return screen = .problem(.nfcUnavailable) }
        guard let picture = prepared else { return backToCrop() }
        if let flow, task != nil {
            screen = .sending
            reader.begin(flow.transport, alert: sheetText) { [weak self] error in self?.sheetFailed(error) }
            return
        }
        endConversation()
        let flow = ColdTapFlow(purpose: .sendPicture) { [weak self] stage in
            await MainActor.run { self?.stage(stage) }
        }
        self.flow = flow
        reader.begin(flow.transport, alert: ColdPictureTexts.sheetStart) { [weak self] error in self?.sheetFailed(error) }
        screen = .sending
        let device = device, walletID = walletID
        task = Task {
            do {
                let delivery = try await flow.sendPicture(picture, credentials: ColdServices.credentials, host: ColdServices.host,
                                                          expectedDevice: device) { [weak self] progress in
                    await MainActor.run { self?.progressed(progress) }
                }
                await MainActor.run { self.conversationEnded(flow); self.delivered(delivery) }
            } catch is CancellationError {
                await MainActor.run { self.conversationEnded(flow) }
            } catch {
                await MainActor.run { self.conversationEnded(flow); self.failed(error) }
            }
            let records = await flow.records().map { record -> ColdTapRecord in
                var r = record
                r.walletID = walletID
                r.context = String(localized: "Imagem da tela")
                return r
            }
            try? await ColdServices.tapLog.append(contentsOf: records)
        }
    }

    /// A conversa acabou (entregue, recusada, erro ou cancelada): o proximo Encostar abre um canal novo.
    private func conversationEnded(_ ended: ColdTapFlow) {
        guard flow === ended else { return }
        flow = nil
        task = nil
    }

    /// Desiste da conversa em andamento (outra foto, outro recorte, voltar, fechar).
    private func endConversation() {
        task?.cancel()
        task = nil
        flow = nil
    }

    /// Fecha tudo: o leitor, a conversa, e a foto sai da memoria.
    func close() {
        loadTask?.cancel()
        endConversation()
        reader.fail(ColdTexts.sheetCancelled)
        image = nil
        prepared = nil
        fetch = nil
    }

    var parts: Int { prepared?.parts ?? 1 }

    /// A parte que esta indo agora (1 a `parts`).
    var currentPart: Int { progress?.part ?? min(received / ColdPictureFormat.partSize + 1, parts) }

    /// As partes que o aparelho ja confirmou inteiras.
    var storedParts: Int { min(received / ColdPictureFormat.partSize, parts) }

    /// A ultima parte esta indo, e o aparelho confere a imagem inteira quando ela chega.
    var finalCheck: Bool { progress?.finalCheck ?? false }

    /// O texto da folha para o ponto da entrega.
    private var sheetText: String {
        guard let progress, progress.received > 0 || progress.part > 1 else { return ColdPictureTexts.sheetStart }
        return progress.finalCheck ? ColdPictureTexts.sheetChecking : ColdPictureTexts.sheetProgress(part: progress.part, of: progress.parts)
    }

    private func progressed(_ progress: ColdPictureProgress) {
        received = progress.received
        self.progress = progress
        guard !progress.done else { return }
        reader.update(progress.finalCheck ? ColdPictureTexts.sheetChecking : ColdPictureTexts.sheetProgress(part: progress.part, of: progress.parts))
    }

    private func delivered(_ delivery: ColdPictureDelivery) {
        switch delivery {
        case .complete, .inReview:
            reader.finish(ColdTexts.sheetMoveAway)
            screen = .onDevice
            // Entregue: a foto nao precisa mais ficar aqui.
            image = nil
            prepared = nil
        case .busy: fail(.busy)
        case .tooLarge: fail(.tooLarge)
        case .invalid(.pictureOutOfFormat): fail(.refused)
        case .invalid(.noWallet): fail(.noWallet)
        case .invalid:
            received = 0
            fail(.notReceived)
        }
    }

    private func stage(_ stage: ColdTapStage) {
        guard case .interrupted(let error, _) = stage else { return }
        if error == .movedAway || error == .noResponse, screen == .sending,
           reader.searchAgain(ColdPictureTexts.sheetSearchAgain, within: searchWindow, giveUp: ColdTexts.sheetError(error),
                              onGiveUp: { [weak self] in self?.searchGaveUp(error) }) {
            // A etiqueta parou de responder com a folha aberta: o leitor procura de novo, a conversa espera no mesmo canal.
            return
        }
        reader.fail(ColdTexts.sheetError(error))
        switch error {
        case .cancelled: screen = .tap
        case .wrongDevice: screen = .problem(.wrongDevice)
        case .noResponse: screen = .problem(.noResponse)
        default: screen = .problem(.movedAway)
        }
    }

    /// A folha procurou a etiqueta de novo e ela nao voltou: a conversa continua esperando, e "Continuar o envio" abre outra.
    private func searchGaveUp(_ error: ColdNFCError) {
        guard screen == .sending else { return }
        screen = .problem(received > 0 || error == .movedAway ? .movedAway : .noResponse)
    }

    private func sheetFailed(_ error: ColdNFCError) {
        switch error {
        case .unavailable: screen = .problem(.nfcUnavailable)
        case .readerBusy: screen = .problem(.nfcBusy)
        case .wrongDevice: screen = .problem(.wrongDevice)
        case .noResponse: screen = .problem(.noResponse)
        case .movedAway, .sessionTimedOut: screen = .problem(.movedAway)
        case .cancelled: if screen == .sending { screen = .tap }
        default: break
        }
    }

    private func failed(_ error: Error) {
        switch error {
        case ColdError.device(let failure) where failure.isAllowOnConnectScreen:
            // Receber do celular nao pergunta "Permitir": o dono permite em Conectar um celular.
            reader.fail(ColdPictureTexts.sheetAllowOnConnect)
            screen = .problem(.allowOnConnect)
            return
        case ColdError.device(let failure) where failure.isPermissionPending:
            // O aparelho abre o "Permitir" quando o iPhone sai.
            reader.finish(ColdPictureTexts.sheetAllow)
            screen = .problem(.allowOnDevice)
            return
        default: break
        }
        reader.fail(ColdTexts.sheetFailed)
        switch error {
        case ColdError.device(let failure) where failure.isUnexpectedMessage: screen = .problem(.oldFirmware)
        case ColdError.device(let failure) where failure.isConnectScreenNeeded: screen = .problem(.noResponse)
        case ColdNFCError.unavailable: screen = .problem(.nfcUnavailable)
        case ColdNFCError.readerBusy: screen = .problem(.nfcBusy)
        case ColdNFCError.wrongDevice, ColdError.wrongDevice, ColdError.notPaired: screen = .problem(.wrongDevice)
        case ColdNFCError.noResponse: screen = .problem(.noResponse)
        case ColdNFCError.movedAway, ColdNFCError.sessionTimedOut: screen = .problem(.movedAway)
        case ColdError.transport(.deviceLocked): screen = .problem(.locked)
        default: screen = .problem(.failed)
        }
    }

    private func fail(_ problem: Problem) {
        reader.fail(ColdTexts.sheetFailed)
        screen = .problem(problem)
    }

    #if DEBUG
    /// So nos ganchos de demonstracao (o simulador nao tem NFC nem galeria): uma foto desenhada e o progresso parado.
    func showDemo(image: CGImage?, received: Int) {
        self.image = image
        if let image, let picture = try? ColdPicturePreparer.prepare(try ColdPictureSource.render(image, crop: crop)) {
            prepared = picture
        }
        self.received = received
    }
    #endif
}

/// A foto como o seletor entrega, so os bytes na memoria: o `DataRepresentation` entrega `Data` e o app nao grava arquivo
/// (o `FileRepresentation` deixaria uma copia para apagar). A ordem e a preferencia: JPEG e PNG sao o que o `StrictImage` le;
/// a ultima, qualquer imagem, e o que o `Data` pegava antes (um HEIC que o seletor nao converteu chega e o
/// `ColdPictureSource.open` recusa, como antes: nada novo passa para o ImageIO).
struct ColdPickedPhoto: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .jpeg) { ColdPickedPhoto(data: $0) }
        DataRepresentation(importedContentType: .png) { ColdPickedPhoto(data: $0) }
        DataRepresentation(importedContentType: .image) { ColdPickedPhoto(data: $0) }
    }
}

/// A foto aberta entre a tela e o trabalho fora dela: a `CGImage` e imutavel e so e lida.
struct ColdPictureImage: @unchecked Sendable {
    let image: CGImage
}

enum ColdPictureTexts {
    static var sheetStart: String { String(localized: "Encoste na Escalibur Cold para enviar a imagem.") }
    static func sheetProgress(part: Int, of total: Int) -> String {
        String(localized: "Enviando a parte \(part) de \(total). Segure parado.")
    }
    /// A ultima parte vai, e o aparelho confere a imagem inteira quando ela chega.
    static var sheetChecking: String { String(localized: "Conferindo no aparelho. Segure parado.") }
    /// A etiqueta parou de responder no meio: a mesma folha procura de novo.
    static var sheetSearchAgain: String { String(localized: "Encoste de novo e segure parado até o fim.") }
    static var sheetAllow: String { String(localized: "Permita este iPhone na Escalibur Cold.") }
    static var sheetAllowOnConnect: String { String(localized: "Permita este iPhone primeiro em Conectar um celular.") }

    /// Onde o dono abre a tela da foto no aparelho, antes do toque.
    static func tapBody(_ screen: ColdPictureScreen) -> String {
        switch screen {
        case .receiveFromPhone:
            String(localized: "Na Escalibur Cold, abra Menu, Tela inicial, Receber do celular. Encoste. É a tela em que o aparelho recebe a foto: este iPhone já está conectado e nada é pareado de novo.")
        case .connectPhone:
            String(localized: "Na Escalibur Cold, abra Menu, Aparelho, Celulares conectados, Conectar um celular. Encoste. É só a tela em que o aparelho recebe a foto: este iPhone já está conectado e nada é pareado de novo.")
        }
    }

    static func noResponse(_ screen: ColdPictureScreen) -> String {
        switch screen {
        case .receiveFromPhone: String(localized: "Na Escalibur Cold, abra Menu, Tela inicial, Receber do celular. Depois, encoste de novo.")
        case .connectPhone: String(localized: "Na Escalibur Cold, abra Menu, Aparelho, Celulares conectados, Conectar um celular. Depois, encoste de novo.")
        }
    }

    static func busy(_ screen: ColdPictureScreen) -> String {
        switch screen {
        case .receiveFromPhone:
            String(localized: "Ela está em outra tela ou recebendo outra coisa. Feche a tela no aparelho, abra Menu, Tela inicial, Receber do celular e encoste de novo.")
        case .connectPhone:
            String(localized: "Ela está em outra tela ou recebendo outra coisa. Feche a tela no aparelho, abra Menu, Aparelho, Celulares conectados, Conectar um celular e encoste de novo.")
        }
    }

    static func locked(_ screen: ColdPictureScreen) -> String {
        switch screen {
        case .receiveFromPhone: String(localized: "Destrave o aparelho, abra Menu, Tela inicial, Receber do celular e encoste de novo.")
        case .connectPhone: String(localized: "Destrave o aparelho, abra Menu, Aparelho, Celulares conectados, Conectar um celular e encoste de novo.")
        }
    }
}

/// A rota da folha: a foto escolhida nos Ajustes da fria.
struct ColdPictureRoute: Identifiable {
    let id = UUID()
    let item: PhotosPickerItem?
}

struct ColdPictureFlow: View {
    @State private var model: ColdPictureModel
    @State private var another: PhotosPickerItem?
    @State private var choosing = false
    let item: PhotosPickerItem?
    let close: () -> Void

    init(model: ColdPictureModel, item: PhotosPickerItem?, close: @escaping () -> Void) {
        _model = State(initialValue: model)
        self.item = item
        self.close = close
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                ColdCornerButton(systemImage: model.screen == .tap ? "chevron.backward" : "xmark",
                                 label: model.screen == .tap ? "Voltar" : "Fechar") {
                    if model.screen == .tap { model.backToCrop() } else { finish() }
                }
                Spacer()
            }
            .padding(.horizontal, Space.md)
            content
        }
        .background(Palette.void.ignoresSafeArea())
        .photosPicker(isPresented: $choosing, selection: $another, matching: .images, preferredItemEncoding: .compatible)
        .task { if let item, model.screen == .loading { model.load(item) } }
        .onChange(of: another) { _, picked in
            guard let picked else { return }
            another = nil
            model.load(picked)
        }
        .coldClosesOnLock(finish)
        .accessibilityIdentifier("fria-imagem-\(Self.identifier(model.screen))")
    }

    private func finish() {
        model.close()
        close()
    }

    @ViewBuilder
    private var content: some View {
        switch model.screen {
        case .loading:
            VStack {
                Spacer()
                ProgressView().tint(Palette.ink)
                Text(model.downloading ? String(localized: "Baixando a foto…") : String(localized: "Abrindo a foto"))
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.sm)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        case .crop:
            cropScreen
        case .tap, .sending:
            tapScreen
        case .onDevice:
            ColdNoticeScreen(icon: "candybarphone", title: String(localized: "Confirme no aparelho"),
                             body: String(localized: "Confira a imagem na tela do aparelho e confirme nele."),
                             note: String(localized: "O app não fica sabendo se você confirmou. Sem o Confirmar, nada muda na Escalibur Cold."),
                             action: String(localized: "Concluir"), loading: false, perform: finish)
        case .problem(let problem):
            problemScreen(problem)
        }
    }

    // MARK: Recorte

    private var cropScreen: some View {
        VStack(spacing: 0) {
            Text("Ajuste a imagem").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.xs)
            Text("Arraste para mover. Use dois dedos para aproximar.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                .multilineTextAlignment(.center).padding(.top, Space.xxs).padding(.horizontal, Space.gutter)
            GeometryReader { geometry in
                let height = geometry.size.height
                let width = min(geometry.size.width - 2 * Space.gutter, height * 380 / 520)
                if let image = model.image {
                    ColdPictureFrame(image: image, crop: model.crop, width: width, onChange: model.cropChanged)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(.vertical, Space.md)
            Text("No aparelho, a imagem aparece na tela inicial e no bloqueio.").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                .multilineTextAlignment(.center).padding(.horizontal, Space.gutter)
            ActionFooter {
                PrimaryButton(title: String(localized: "Enviar para a Escalibur Cold"), loading: model.preparing) { model.prepare() }
                    .accessibilityIdentifier("fria-imagem-enviar")
                TertiaryButton(title: String(localized: "Escolher outra foto")) { choosing = true }
            }
        }
    }

    // MARK: Encostar

    private var tapScreen: some View {
        VStack(spacing: 0) {
            Spacer(minLength: Space.md)
            ColdDeviceArt(screen: model.deviceScreen == .receiveFromPhone ? .receivePicture : .connect(step: 1, of: 1), withPhone: true, height: 220)
            ColdCentered(title: String(localized: "Enviar para a Escalibur Cold"),
                         body: ColdPictureTexts.tapBody(model.deviceScreen),
                         note: model.received > 0 ? nil : String(localized: "Segure parado até o fim, uns 15 segundos."))
                .padding(.top, Space.lg)
            if model.received > 0 || model.screen == .sending {
                progress.padding(.top, Space.md).padding(.horizontal, Space.gutter)
            }
            Spacer()
            ActionFooter {
                PrimaryButton(title: model.received > 0 ? String(localized: "Continuar o envio") : String(localized: "Encostar"),
                              loading: model.reading) { model.tap() }
                    .accessibilityIdentifier("fria-imagem-encostar")
            }
        }
    }

    private var progress: some View {
        let total = max(model.prepared?.jpeg.count ?? 1, 1)
        return VStack(spacing: Space.xs) {
            ProgressView(value: Double(min(model.received, total)), total: Double(total)).tint(Palette.accent)
            Text("Parte \(model.currentPart) de \(model.parts)").typeStyle(.note).foregroundStyle(Palette.inkSoft)
            if model.finalCheck && model.screen == .sending {
                Text("Conferindo no aparelho…").typeStyle(.note).foregroundStyle(Palette.inkMuted)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Problemas

    @ViewBuilder
    private func problemScreen(_ problem: ColdPictureModel.Problem) -> some View {
        let again = String(localized: "Encostar de novo")
        switch problem {
        case .unreadable:
            VStack(spacing: 0) {
                Spacer()
                ColdSeal(systemImage: "photo")
                ColdCentered(title: String(localized: "Esta foto não abre aqui"),
                             body: String(localized: "Escolha outra foto da galeria.")).padding(.top, Space.md)
                Spacer()
                ActionFooter {
                    PrimaryButton(title: String(localized: "Escolher outra foto")) { choosing = true }
                }
            }
        case .notFetched:
            VStack(spacing: 0) {
                Spacer()
                ColdSeal(systemImage: "icloud.slash")
                ColdCentered(title: String(localized: "Esta foto não baixou do iCloud"),
                             body: String(localized: "Confira a internet e tente de novo, ou abra a foto no app Fotos para baixar e escolha outra vez."))
                    .padding(.top, Space.md)
                Spacer()
                ActionFooter {
                    PrimaryButton(title: String(localized: "Tentar de novo")) { model.reload() }
                        .accessibilityIdentifier("fria-imagem-tentar")
                    TertiaryButton(title: String(localized: "Escolher outra foto")) { choosing = true }
                }
            }
        case .movedAway:
            ColdNoticeScreen(icon: "wave.3.right", title: String(localized: "O iPhone saiu antes do fim"),
                             body: model.received > 0
                                 ? String(localized: "A Escalibur Cold guardou \(model.storedParts) de \(model.parts) partes. Encoste de novo para continuar dali.")
                                 : String(localized: "Encoste de novo e segure parado até o fim."),
                             action: again, loading: model.reading) { model.tap() }
        case .noResponse:
            ColdNoticeScreen(icon: "candybarphone", title: String(localized: "A Escalibur Cold não respondeu"),
                             body: ColdPictureTexts.noResponse(model.deviceScreen),
                             action: again, loading: model.reading) { model.tap() }
        case .allowOnDevice:
            ColdNoticeScreen(icon: "checkmark.shield", title: String(localized: "Permita este iPhone no aparelho"),
                             body: String(localized: "Na Escalibur Cold, toque em Permitir. Depois, abra de novo Menu, Aparelho, Celulares conectados, Conectar um celular e encoste."),
                             action: again, loading: model.reading) { model.tap() }
        case .allowOnConnect:
            ColdNoticeScreen(icon: "checkmark.shield", title: String(localized: "Permita este iPhone primeiro"),
                             body: String(localized: "Na Escalibur Cold, abra Menu, Aparelho, Celulares conectados, Conectar um celular e encoste. Toque em Permitir no aparelho e encoste de novo."),
                             action: again, loading: model.reading) { model.tap() }
        case .busy:
            ColdNoticeScreen(icon: "hourglass", tint: Palette.caution, fill: Palette.cautionTint,
                             title: String(localized: "A Escalibur Cold está ocupada"),
                             body: ColdPictureTexts.busy(model.deviceScreen),
                             action: again, loading: model.reading) { model.tap() }
        case .locked:
            ColdNoticeScreen(icon: "lock", title: String(localized: "A Escalibur Cold está bloqueada"),
                             body: ColdPictureTexts.locked(model.deviceScreen),
                             action: again, loading: model.reading) { model.tap() }
        case .wrongDevice:
            ColdNoticeScreen(icon: "candybarphone", tint: Palette.caution, fill: Palette.cautionTint,
                             title: String(localized: "Este não é o aparelho desta carteira"),
                             body: String(localized: "A Escalibur Cold que você encostou não está conectada a este iPhone. Encoste a Escalibur Cold desta carteira."),
                             action: again, loading: model.reading) { model.tap() }
        case .oldFirmware:
            ColdNoticeScreen(icon: "cpu", title: String(localized: "O firmware ainda não recebe imagens"),
                             body: String(localized: "Atualize a Escalibur Cold para mandar uma foto. Nada mudou no aparelho."),
                             action: String(localized: "Entendi"), loading: false, perform: finish)
        case .refused:
            ColdNoticeScreen(icon: "photo", tint: Palette.caution, fill: Palette.cautionTint,
                             title: String(localized: "O aparelho recusou a imagem"),
                             body: String(localized: "Ela não está no formato que a Escalibur Cold aceita. Nada foi gravado."),
                             action: String(localized: "Voltar ao recorte"), loading: false) { model.backToCrop() }
        case .notReceived:
            ColdNoticeScreen(icon: "exclamationmark", title: String(localized: "A imagem não chegou inteira"),
                             body: String(localized: "O aparelho apagou o que recebeu. Encoste de novo para mandar desde o começo."),
                             action: again, loading: model.reading) { model.tap() }
        case .noWallet:
            ColdNoticeScreen(icon: "candybarphone", title: String(localized: "A Escalibur Cold está sem carteira"),
                             body: String(localized: "Crie ou recupere a carteira no aparelho antes de mandar uma imagem."),
                             action: String(localized: "Entendi"), loading: false, perform: finish)
        case .tooLarge:
            ColdNoticeScreen(icon: "photo", title: String(localized: "A imagem ficou grande demais"),
                             body: String(localized: "Aproxime o recorte ou escolha outra foto."),
                             action: String(localized: "Voltar ao recorte"), loading: false) { model.backToCrop() }
        case .nfcUnavailable:
            ColdNoticeScreen(icon: "iphone", title: String(localized: "Este aparelho não lê NFC"),
                             body: String(localized: "Use um iPhone com NFC para mandar a imagem para a Escalibur Cold."),
                             action: String(localized: "Entendi"), loading: false, perform: finish)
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

    static func identifier(_ screen: ColdPictureModel.Screen) -> String {
        switch screen {
        case .loading: return "abrindo"
        case .crop: return "recorte"
        case .tap: return "encostar"
        case .sending: return "enviando"
        case .onDevice: return "aparelho"
        case .problem: return "aviso"
        }
    }
}

/// A moldura do aparelho (380 x 520, cantos do vidro) com a foto no recorte, a barra de status e a pilula do Menu por cima,
/// do jeito que a tela inicial e o bloqueio desenham (DESIGN 4.3 e 5.1: sem relogio e sem texto sobre a foto). Arrastar move,
/// pinçar aproxima; o recorte que sai daqui e o mesmo que `ColdPictureSource.render` corta.
struct ColdPictureFrame: View {
    let image: CGImage
    let crop: ColdPictureCrop
    let width: CGFloat
    let onChange: (ColdPictureCrop) -> Void
    @State private var dragStart: ColdPictureCrop?
    @State private var zoomStart: Double?

    private var height: CGFloat { width * 520 / 380 }
    /// Pontos da tela por pixel do aparelho.
    private var k: CGFloat { width / 380 }

    var body: some View {
        let imageWidth = Double(image.width), imageHeight = Double(image.height)
        let window = crop.window(width: imageWidth, height: imageHeight)
        let scale = Double(width) / window.width
        ZStack(alignment: .topLeading) {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: imageWidth * scale, height: imageHeight * scale)
                .offset(x: -window.x * scale, y: -window.y * scale)
            overlay
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: 22 * k, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22 * k, style: .continuous).stroke(Palette.edgeStrong, lineWidth: 1))
        .contentShape(Rectangle())
        .gesture(drag(window: window, imageWidth: imageWidth, imageHeight: imageHeight).simultaneously(with: pinch))
        .accessibilityElement()
        .accessibilityLabel(Text("Prévia da tela da Escalibur Cold"))
        .accessibilityHint(Text("Arraste para mover. Use dois dedos para aproximar."))
    }

    /// A bateria (26 x 14 em x 334, y 17, com contorno escuro sobre a imagem) e o Menu (112 x 56 em x 134, y 436).
    private var overlay: some View {
        ZStack(alignment: .topLeading) {
            HStack(spacing: 1 * k) {
                RoundedRectangle(cornerRadius: 4 * k, style: .continuous)
                    .fill(Color(hex: 0x0B0B0C).opacity(0.45))
                    .overlay(RoundedRectangle(cornerRadius: 4 * k, style: .continuous).stroke(Palette.ink, lineWidth: 2 * k))
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5 * k).fill(Palette.ink).frame(width: 16 * k, height: 8 * k).padding(.leading, 3 * k)
                    }
                    .frame(width: 26 * k, height: 14 * k)
                RoundedRectangle(cornerRadius: 1 * k).fill(Palette.ink).frame(width: 2 * k, height: 6 * k)
            }
            .shadow(color: .black.opacity(0.9), radius: 0.5 * k)
            .offset(x: 334 * k, y: 17 * k)
            Capsule(style: .continuous).fill(Palette.rail)
                .overlay(Image(systemName: "line.3.horizontal").font(.system(size: 20 * k, weight: .semibold)).foregroundStyle(Palette.ink))
                .frame(width: 112 * k, height: 56 * k)
                .offset(x: 134 * k, y: 436 * k)
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func drag(window: (x: Double, y: Double, width: Double, height: Double), imageWidth: Double, imageHeight: Double) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                let base = dragStart ?? crop
                if dragStart == nil { dragStart = crop }
                // Pontos da tela para fracao da foto: a janela tem `window.width` pixels da foto em `width` pontos.
                let dx = Double(value.translation.width) / Double(width) * window.width / imageWidth
                let dy = Double(value.translation.height) / Double(height) * window.height / imageHeight
                onChange(ColdPictureCrop(zoom: crop.zoom, centerX: base.centerX - dx, centerY: base.centerY - dy))
            }
            .onEnded { _ in dragStart = nil }
    }

    private var pinch: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let base = zoomStart ?? crop.zoom
                if zoomStart == nil { zoomStart = crop.zoom }
                onChange(ColdPictureCrop(zoom: base * Double(value.magnification), centerX: crop.centerX, centerY: crop.centerY))
            }
            .onEnded { _ in zoomStart = nil }
    }
}
