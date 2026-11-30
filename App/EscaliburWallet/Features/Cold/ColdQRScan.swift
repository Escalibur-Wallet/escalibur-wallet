import AVFoundation
import SwiftUI

/// A leitura da volta (QR-VOLTA-PROJETO C.6): a camera le os QR cifrados que a Escalibur Cold mostra depois do deslizar, e
/// cada texto vai para o `ColdSignModel`, que junta os quadros. "4 de 7" com a barra; se a camera sai do codigo, o numero
/// fica parado e continua de onde parou. A camera para quando a tela sai (completou, cancelou, refez).
///
/// `AVCaptureSession` com `AVCaptureMetadataOutput` (.qr), e nao o `DataScannerViewController`: este acompanha um "item" e
/// avisa por `didAdd`, o que nao serve para um QR que muda no mesmo lugar. Nenhuma imagem e guardada; so o texto do codigo
/// sai daqui.
struct ColdScanScreen: View {
    @Bindable var model: ColdSignModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var access: Access = .checking
    @State private var camera = ColdQRCamera()

    enum Access { case checking, allowed, denied, unsupported }

    var body: some View {
        Group {
            switch access {
            case .checking: Color.clear
            case .allowed: scanning
            case .denied: denied
            case .unsupported: unsupported
            }
        }
        .task { await check() }
        // Quem volta dos Ajustes com a camera ligada ja encontra o leitor; o app em segundo plano solta a camera.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, access == .denied { Task { await check() } }
            if access == .allowed, !model.isDemo { phase == .active ? camera.start() : camera.stop() }
        }
        .onDisappear { camera.stop() }
    }

    private func check() async {
        #if DEBUG
        if model.isDemo, !ProcessInfo.processInfo.arguments.contains("-camera-negada") { access = .allowed; return }
        if ProcessInfo.processInfo.arguments.contains("-camera-negada") { access = .denied; return }
        #endif
        guard AVCaptureDevice.default(for: .video) != nil else { access = .unsupported; return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: access = .allowed
        case .notDetermined: access = await AVCaptureDevice.requestAccess(for: .video) ? .allowed : .denied
        default: access = .denied
        }
        guard access == .allowed else { return }
        camera.onCode = { [weak model] text in model?.read(text) }
        camera.start()
    }

    // MARK: Lendo

    private var scanning: some View {
        VStack(spacing: 0) {
            viewfinder
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.xs)
            ColdCentered(title: model.scanTotal == nil ? String(localized: "Aponte a câmera para o código") : String(localized: "Lendo o código"),
                         body: String(localized: "Na Escalibur Cold, o código aparece depois que você desliza. Segure o iPhone a um palmo da tela dela. Nenhuma imagem é guardada."))
                .padding(.top, Space.md)
            progress
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.md)
            if let hint = model.scanHint {
                Text(hintText(hint)).typeStyle(.note).foregroundStyle(hint == .otherOrder ? Palette.caution : Palette.inkSoft)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                    .accessibilityIdentifier("fria-ler-aviso")
            }
            Spacer(minLength: Space.sm)
            ActionFooter {
                if model.scanHint == .notSeeing {
                    SecondaryButton(title: String(localized: "Refazer o pedido")) { model.redo() }
                }
                TertiaryButton(title: String(localized: "Cancelar")) { model.confirmingCancel = true }
            }
        }
    }

    private func hintText(_ hint: ColdSignModel.ScanHint) -> String {
        switch hint {
        case .notSeeing: return String(localized: "Não estou vendo o código. Se a Cold mostra Mostrar de novo, toque nele.")
        case .otherOrder: return String(localized: "Este código não é deste pedido.")
        }
    }

    /// A imagem da camera (ou, na demonstracao, a placa vazia) com os quatro cantos da mira.
    private var viewfinder: some View {
        ZStack {
            if model.isDemo {
                Palette.body
            } else {
                ColdCameraPreview(camera: camera)
            }
            ColdViewfinderCorners().stroke(Palette.ink, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .padding(Space.lg)
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(1, contentMode: .fit)
        .frame(maxHeight: 320)
        .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1))
        .accessibilityHidden(true)
    }

    /// "4 de 7" e a barra em lima: so sobe com quadro novo, e fica parada quando a camera sai do codigo.
    private var progress: some View {
        let total = model.scanTotal
        let fraction = total.map { $0 > 0 ? Double(model.scanReceived) / Double($0) : 0 } ?? 0
        return VStack(spacing: Space.xs) {
            Group {
                if let total {
                    Text("\(model.scanReceived) de \(total)")
                } else {
                    Text("Procurando o código")
                }
            }
            .typeStyle(.row).monospacedDigit().foregroundStyle(total == nil ? Palette.inkSoft : Palette.ink)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.rail)
                    Capsule().fill(Palette.lime).frame(width: geometry.size.width * fraction)
                }
            }
            .frame(height: 6)
            .animation(Motion.select, value: model.scanReceived)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(total.map { String(localized: "\(model.scanReceived) de \($0) partes do código lidas") }
            ?? String(localized: "Procurando o código"))
        .accessibilityIdentifier("fria-ler-progresso")
    }

    // MARK: Sem camera

    /// Do iOS 18 em diante, a pagina de cada app fica em Ajustes, Apps.
    private var settingsPath: String {
        if #available(iOS 18, *) { return String(localized: "Em Ajustes, Apps, Escalibur, ligue a Câmera.") }
        return String(localized: "Nos Ajustes da Escalibur, ligue a Câmera.")
    }

    private var denied: some View {
        ColdNoticeScreen(icon: "camera", title: String(localized: "Libere a câmera para ler a assinatura"),
                         body: String(localized: "A assinatura volta da Escalibur Cold por um código na tela dela, e só a câmera do iPhone lê esse código. Nenhuma imagem é guardada."),
                         note: settingsPath, action: String(localized: "Abrir Ajustes"), loading: false,
                         secondary: String(localized: "Cancelar o envio"), secondaryAction: { model.confirmingCancel = true }) {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
        .accessibilityIdentifier("fria-ler-camera-negada")
    }

    private var unsupported: some View {
        ColdNoticeScreen(icon: "camera", title: String(localized: "Este aparelho não tem câmera"),
                         body: String(localized: "Sem câmera, o app não lê a assinatura que a Escalibur Cold mostra. Nada foi enviado."),
                         action: String(localized: "Cancelar o envio"), loading: false) { model.confirmingCancel = true }
    }
}

/// Os quatro cantos da mira.
struct ColdViewfinderCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let arm = min(rect.width, rect.height) * 0.14
        var p = Path()
        for (x, y, dx, dy) in [(rect.minX, rect.minY, 1.0, 1.0), (rect.maxX, rect.minY, -1.0, 1.0),
                               (rect.minX, rect.maxY, 1.0, -1.0), (rect.maxX, rect.maxY, -1.0, -1.0)] {
            p.move(to: CGPoint(x: x + dx * arm, y: y))
            p.addLine(to: CGPoint(x: x, y: y))
            p.addLine(to: CGPoint(x: x, y: y + dy * arm))
        }
        return p
    }
}

/// A camera de tras, so com a saida de metadados de QR. A sessao vive numa fila propria (o `startRunning` bloqueia); o
/// texto de cada QR chega na fila principal e vai para `onCode`.
final class ColdQRCamera: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "app.escalibur.fria.camera")
    /// So na fila principal.
    var onCode: (@MainActor (String) -> Void)?
    /// So na fila da camera.
    private var configured = false

    func start() {
        queue.async { [self] in
            configure()
            if !session.isRunning { session.startRunning() }
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    private func configure() {
        guard !configured else { return }
        configured = true
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) ?? AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device)
        else { return }
        session.beginConfiguration()
        session.sessionPreset = .high
        if session.canAddInput(input) { session.addInput(input) }
        let output = AVCaptureMetadataOutput()
        if session.canAddOutput(output) {
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
        }
        session.commitConfiguration()
        // O QR fica a um palmo: foco continuo e restrito ao perto, quando a camera deixa.
        if (try? device.lockForConfiguration()) != nil {
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isAutoFocusRangeRestrictionSupported { device.autoFocusRangeRestriction = .near }
            device.unlockForConfiguration()
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        // Um quadro da volta tem no maximo 311 caracteres; texto maior nao e nosso.
        let codes = metadataObjects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }.filter { $0.utf8.count <= 400 }
        guard !codes.isEmpty else { return }
        MainActor.assumeIsolated {
            for code in codes { onCode?(code) }
        }
    }
}

/// A imagem ao vivo da camera, preenchendo o quadro.
struct ColdCameraPreview: UIViewRepresentable {
    let camera: ColdQRCamera

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer?.session = camera.session
        view.previewLayer?.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer? { layer as? AVCaptureVideoPreviewLayer }
    }
}
