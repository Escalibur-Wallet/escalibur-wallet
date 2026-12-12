import EscaliburCore
import EscaliburKeys
import SwiftUI
import UIKit

/// Pede presenca do dono para uma operacao: Face ID quando ligado, PIN quando nao,
/// ou quando o Face ID falhar. Uma folha de PIN so, hospedada na raiz do app.
@MainActor
@Observable
final class AuthCoordinator {
    struct PINRequest: Identifiable {
        let id = UUID()
        let reason: String
        /// Aviso acima do teclado (reinicio, Face ID mudou).
        var notice: String? = nil
        /// O erro da tentativa anterior (PIN errado, espera), em vermelho no teclado.
        var error: String? = nil
        let continuation: CheckedContinuation<Credential?, Never>
        /// Os digitos, do pedido e nao da tela: fechar o pedido de fora (o app saiu, travou) os zera na hora.
        let entry: PINEntry
    }

    var pinRequest: PINRequest?

    /// O que uma operacao pede ao dono.
    enum Presence {
        /// Face ID quando ligado, PIN quando nao: envios, trocas, ordens.
        case either
        /// O PIN sempre: o que muda as barreiras (tempo de bloqueio, apagar apos erros, voz).
        case pin
        /// O PIN e, com o Face ID ligado, o rosto tambem (A1): o que entrega ou destroi a
        /// carteira inteira (ver as palavras, lacrar o envelope, remover) e desligar o Face
        /// ID. O rosto pode ser apresentado a forca ou com o dono dormindo; o PIN pode ter
        /// sido visto. Os dois juntos, nao.
        case pinAndBiometry
    }

    /// A credencial para uma operacao. `reason` aparece no Face ID e na folha do PIN
    /// ("Enviar 50 XRP"). Nil quando o dono cancela.
    func credential(reason: String, forcePIN: Bool = false, notice: String? = nil, error: String? = nil, faceFirst: Bool = false) async -> Credential? {
        // O app travou ou saiu enquanto o rosto era pedido: a folha do PIN nao abre (ver `cancelEpoch`).
        let epoch = cancelEpoch
        // Modo reforcado: toda operacao e o PIN e o rosto, pela criptografia. Nas operacoes
        // (`faceFirst`: enviar, trocar, ver as palavras), o rosto vem antes do PIN (pedido do dono,
        // 01/11/2026); o cofre guarda o rosto confirmado para um PIN so. Rosto que nao confirmou: o
        // teclado aparece com o aviso, e depois do PIN o rosto e pedido de novo.
        if KeyServices.root.securityMode == .hardened {
            var pass: RootKeyVault.HardenedFacePass?
            var shownNotice = notice ?? Self.hardenedNotice
            var shownError = error
            if faceFirst {
                do {
                    pass = try await Offload.runWithSystemSheet { try KeyServices.root.hardenedFace(reason: reason) }
                    shownNotice = Self.hardenedFaceDoneNotice
                } catch RootKeyVault.Failure.biometryNotConfirmed(let remaining) {
                    shownError = shownError ?? Self.faceNotConfirmedMessage(remaining)
                } catch {
                    shownError = Self.refusalMessage(error) ?? shownError
                }
            }
            guard epoch == cancelEpoch else {
                if pass != nil { KeyServices.root.discardHardenedFace() }
                return nil
            }
            let pin: Credential? = await withCheckedContinuation { continuation in
                let request = PINRequest(reason: reason, notice: shownNotice, error: shownError, continuation: continuation, entry: PINEntry())
                pinRequest = request
                OverlayWindow.shared.show(PINRequestSheet(request: request, coordinator: self))
            }
            guard case .pin(let digits)? = pin else {
                if pass != nil { KeyServices.root.discardHardenedFace() }
                return nil
            }
            if let pass { return .hardenedFace(digits, face: pass) }
            return .hardened(digits, reason: reason)
        }
        let afterRestart = KeyServices.root.isBiometryEnabled && !KeyServices.root.pinEnteredThisBoot
        if !forcePIN, KeyServices.root.isBiometryEnabled, !afterRestart {
            return .biometry(reason: reason)
        }
        let notice = notice ?? (afterRestart && !forcePIN
            ? String(localized: "O iPhone reiniciou: o PIN é necessário uma vez antes do \(KeyServices.biometryName) voltar a valer.")
            : nil)
        guard epoch == cancelEpoch else { return nil }
        return await withCheckedContinuation { continuation in
            let request = PINRequest(reason: reason, notice: notice, error: error, continuation: continuation, entry: PINEntry())
            pinRequest = request
            OverlayWindow.shared.show(PINRequestSheet(request: request, coordinator: self))
        }
    }

    /// Executa uma operacao com a chave raiz, caindo para o PIN se o Face ID for
    /// cancelado ou tiver mudado. Devolve nil se o dono desistir.
    func perform<T: Sendable>(
        _ session: AppSession, reason: String, presence: Presence = .either, _ body: @escaping @Sendable (SecureBytes) throws -> T
    ) async throws -> T? {
        try await retrying(reason: reason, presence: presence) { try await session.withRootKey($0, body) }
    }

    /// O laco de `perform` para operacoes que recebem a credencial pronta (guardar uma
    /// carteira): Face ID cancelado, mudado ou pedindo o PIN depois de reiniciar cai
    /// para o PIN; PIN errado ou espera volta ao teclado com o aviso. Antes, guardar uma
    /// carteira com o Face ID ligado nao tinha esse laco, e qualquer falha do rosto
    /// virava "Nao foi possivel importar" (visto no iPhone). Devolve nil se o dono
    /// desistir; o apagamento (`wiped`) e qualquer erro da propria operacao sobem.
    func retrying<T>(reason: String, presence: Presence = .either, _ operation: (Credential) async throws -> T) async throws -> T? {
        // A espera do A1, e o Face ID perdido e nao religado, recusam antes do teclado:
        // digitar o PIN para ouvir "espere" nao ajuda ninguem. No modo reforcado, a espera de
        // "Esperar 24 horas" vale para toda operacao. O cofre confere de novo.
        if KeyServices.root.securityMode == .hardened {
            try KeyServices.root.checkHardenedAllowed()
        } else if presence == .pinAndBiometry {
            try Self.checkPINAndBiometry()
        }
        let both = presence == .pinAndBiometry
        let epoch = cancelEpoch
        guard var attempt = await credential(reason: reason, forcePIN: presence != .either, notice: both ? Self.bothNotice : nil, faceFirst: true) else { return nil }
        while true {
            if both, case .pin(let pin) = attempt { attempt = .pinAndBiometry(pin, reason: reason) }
            // O que pede os dois (ver as palavras, lacrar, remover, desligar o Face ID) so segue com a presenca inteira, conferida
            // aqui, num lugar so, e nao em cada tela: o rosto sozinho nunca chega a operacao (auditoria 8, 14/11/2026).
            if both, !attempt.isFullPresence {
                attempt.wipe()
                throw RootKeyVault.Failure.biometryRequired
            }
            var notice: String?
            var error: String?
            do {
                return try await operation(attempt)
            } catch RootKeyVault.Failure.cancelled {
                notice = both ? Self.bothCancelledNotice : nil
            } catch RootKeyVault.Failure.biometryChanged {
                // Nas operacoes que pedem os dois, o Face ID que caiu agora so volta religado:
                // nada de seguir so com o PIN.
                if both { throw RootKeyVault.Failure.biometryRequired }
                notice = String(localized: "O \(KeyServices.biometryName) deste iPhone mudou desde que foi ligado aqui. Confirme com o PIN; depois você pode religar.")
            } catch RootKeyVault.Failure.pinRequiredAfterRestart {
                notice = String(localized: "O iPhone reiniciou: o PIN é necessário uma vez antes do \(KeyServices.biometryName) voltar a valer.")
            } catch RootKeyVault.Failure.wrongPIN(let remaining) {
                error = Self.wrongPINMessage(remaining)
            } catch RootKeyVault.Failure.throttled(let seconds) {
                error = String(localized: "Tentativas demais. Tente de novo em \(LockView.duration(seconds)).")
            } catch RootKeyVault.Failure.biometryNotConfirmed(let remaining) {
                error = Self.faceNotConfirmedMessage(remaining)
            }
            // O app travou ou saiu durante o rosto: nada de reabrir o PIN.
            guard epoch == cancelEpoch else { return nil }
            guard let next = await credential(reason: reason, forcePIN: true, notice: notice ?? (both ? Self.bothNotice : nil), error: error, faceFirst: true) else { return nil }
            attempt = next
        }
    }

    /// Modo reforcado: o aviso acima do teclado de toda operacao, logo embaixo do motivo, sem o
    /// "Super Security:" na frente (pedido do dono, 18/10/2026: o motivo, um vao e o nome de
    /// novo liam mal).
    private static var hardenedNotice: String {
        String(localized: "Depois do PIN, o \(KeyServices.biometryName) confirma que é você.")
    }

    /// O rosto ja confirmou, antes do PIN.
    private static var hardenedFaceDoneNotice: String {
        String(localized: "O \(KeyServices.biometryName) confirmou. Agora o PIN.")
    }

    /// O rosto que nao confirmou no modo reforcado: nao conta tentativa nem leva ao apagar
    /// (decisao do dono, 25/10/2026), entao o aviso so diz que nada mudou.
    static func faceNotConfirmedMessage(_ remaining: UInt32?) -> String {
        let base = String(localized: "O \(KeyServices.biometryName) não confirmou. Nada mudou.")
        // O cadastro de rostos parece outro (o hash mudou e a chave continua la): o dono fica
        // sabendo do caminho de volta, sem o app declarar o cofre perdido por um hash. Fora da
        // trava, um rosto novo nao fecha nada, mas uma redefinicao do Face ID pode fechar.
        guard KeyServices.root.hardenedEnrollmentChanged else { return base }
        if KeyServices.root.hardenedFaceChange == .lock {
            return base + " " + String(localized: "Se o cadastro de rostos deste iPhone mudou, só as palavras de cada carteira trazem as carteiras de volta.")
        }
        return base + " " + String(localized: "Se o \(KeyServices.biometryName) deste iPhone foi redefinido, as carteiras daqui podem não abrir mais: só as palavras de cada carteira trazem de volta.")
    }

    /// A espera de "Esperar 24 horas", na faixa da Carteira e de Seguranca e em toda recusa. Nao
    /// manda redefinir o Face ID: a redefinicao pode fechar as carteiras daqui.
    static func hardenedHoldMessage(_ seconds: TimeInterval) -> String {
        KeyServices.usesFingerprint
            ? String(localized: "O Touch ID deste iPhone mudou. Enviar, trocar e ver as palavras voltam em \(LockView.duration(seconds)). São 24 horas com o iPhone ligado; reiniciar ou uma digital nova recomeça a contagem. Se não foi você, troque o código do iPhone.")
            : String(localized: "O \(KeyServices.biometryName) deste iPhone mudou. Enviar, trocar e ver as palavras voltam em \(LockView.duration(seconds)). São 24 horas com o iPhone ligado; reiniciar ou um rosto novo recomeça a contagem. Se não foi você, troque o código do iPhone.")
    }

    /// Com o Face ID ligado, o aviso acima do teclado de uma operacao que pede os dois.
    private static var bothNotice: String? {
        KeyServices.root.isBiometryEnabled ? String(localized: "Depois do PIN, o \(KeyServices.biometryName) confirma que é você.") : nil
    }

    private static var bothCancelledNotice: String {
        String(localized: "O \(KeyServices.biometryName) não confirmou. Com ele ligado, isto pede o PIN e o rosto.")
    }

    /// O que pede PIN e rosto pode comecar agora? Para as telas perguntarem antes do PIN e
    /// da frase de voz (`VoiceGate`).
    static func checkPINAndBiometry() throws {
        try KeyServices.root.checkPINAndBiometryAllowed()
    }

    /// O texto de uma recusa que a tela mostra no lugar do erro generico. Nil quando nao e
    /// uma recusa conhecida.
    static func refusalMessage(_ error: Error) -> String? {
        // O aparelho que calcula diferente dos vetores publicos: o dono fica sabendo que o problema e o aparelho, e nao o
        // papel (revisao da decima terceira passada).
        if let failure = error as? DerivationSelfTest.Failure { return failure.errorDescription }
        if let failure = error as? SigningSelfTest.Failure { return failure.errorDescription }
        switch error as? RootKeyVault.Failure {
        case .biometryHold(let seconds):
            if KeyServices.root.securityMode == .hardened { return hardenedHoldMessage(seconds) }
            return String(localized: "O \(KeyServices.biometryName) deste iPhone mudou há pouco. Por segurança, isto volta a funcionar em \(LockView.duration(seconds)).")
        case .biometryNotEnrolled:
            return KeyServices.usesFingerprint
                ? String(localized: "Nenhuma digital cadastrada no Touch ID deste iPhone. Cadastre uma nos Ajustes do iPhone e tente de novo: as carteiras continuam aqui.")
                : String(localized: "Nenhum rosto cadastrado no \(KeyServices.biometryName) deste iPhone. Cadastre um nos Ajustes do iPhone e tente de novo: as carteiras continuam aqui.")
        case .biometryRequired:
            return String(localized: "O \(KeyServices.biometryName) deste iPhone mudou desde que foi ligado aqui. Para isto, ligue o \(KeyServices.biometryName) de novo em Ajustes, Segurança; por segurança, volta a funcionar 24 horas depois.")
        case .biometryUnavailable:
            return biometryUnavailableMessage(otherwise: String(localized: "O \(KeyServices.biometryName) não está disponível agora. Confira se ele está ligado para a Escalibur em Ajustes do iPhone e tente de novo. Pelo Espelhamento do iPhone, isto não funciona."))
        case .hardenedSettling(let soon):
            return hardenedSettlingMessage(openSoonAfterRestart: soon)
        case .biometryLockedOut:
            return String(localized: "O iPhone bloqueou o \(KeyServices.biometryName) depois de tentativas demais. Bloqueie e desbloqueie o iPhone com o código, e tente de novo.")
        case .hardenedSlotLost:
            if KeyServices.root.hardenedFaceChange == .lock {
                return String(localized: "O \(KeyServices.biometryName) deste iPhone mudou desde que o bloqueio foi ligado. As carteiras não abrem mais aqui: só as palavras de cada carteira trazem de volta.")
            }
            return String(localized: "A chave do \(KeyServices.biometryName) das carteiras deste iPhone não existe mais, como depois de redefinir o \(KeyServices.biometryName). As carteiras não abrem mais aqui: só as palavras de cada carteira trazem de volta.")
        case .passcodeNeedsCalculatorOff:
            return String(localized: "Para usar letras e números, desligue antes o modo calculadora em Ajustes, Segurança. A calculadora só digita números.")
        case .calculatorNeedsDigitPIN:
            return String(localized: "A calculadora só digita números, e o seu código não é um PIN de 4 ou 6 números. Para usar o modo, troque antes por um PIN de números em Ajustes, Segurança, Mudar o PIN.")
        case .calculatorModeOn:
            return String(localized: "Desligue o modo calculadora antes de desligar o \(KeyServices.biometryName): com o modo ligado, a carteira abre com o PIN e o \(KeyServices.biometryName).")
        case .biometryKeyFailed:
            return String(localized: "Não foi possível criar a chave do \(KeyServices.biometryName) neste iPhone agora. Nada mudou: tente de novo mais tarde.")
        case .hardenedFaceKeyFailed:
            return String(localized: "O \(KeyServices.biometryName) deste iPhone não conseguiu abrir a chave das carteiras, e isso não contou como tentativa. Tente de novo. Se o \(KeyServices.biometryName) foi redefinido, as carteiras daqui podem não abrir mais: só as palavras de cada carteira trazem de volta.")
        default:
            return nil
        }
    }

    /// `RootKeyVault.Failure.postQuantumHeld` ao trocar o PIN: a protecao extra do cofre parou neste aparelho e o cofre
    /// recusa regravar o slot do PIN. A mesma frase antes de pedir o PIN (`postQuantumHeldBack`) e na recusa do cofre.
    static var heldBackOnCodeChangeNotice: String {
        String(localized: "Não dá para trocar o PIN agora. A proteção extra do cofre parou neste aparelho. O PIN atual continua valendo. Atualize o app e tente de novo.")
    }

    /// O mesmo, ao ligar o Super Security.
    static var postQuantumHeldHardenedMessage: String {
        String(localized: "Não dá para ligar o Super Security agora. A proteção extra do cofre parou neste aparelho. Nada mudou. Atualize o app e tente de novo.")
    }

    /// `RootKeyVault.Failure.hardenedSettling`: o Super Security acabou de passar para o formato novo e o registro de antes
    /// ainda esta guardado ate o novo abrir depois de reiniciar. Trocar o PIN, trocar "Quando o Face ID mudar" e desligar o
    /// modo esperam esse reinicio. `openSoonAfterRestart`: o iPhone ja reiniciou, mas o app abriu tarde demais para contar.
    static func hardenedSettlingMessage(openSoonAfterRestart: Bool) -> String {
        openSoonAfterRestart
            ? String(localized: "O Super Security ainda está terminando de reforçar a proteção. Reinicie o iPhone e abra o app logo em seguida, antes de fazer outra coisa. Depois tente de novo. Nada mudou.")
            : String(localized: "O Super Security está terminando de reforçar a proteção. Reinicie o iPhone, abra o app e tente de novo. Nada mudou.")
    }

    /// A mesma frase antes de pedir o PIN ou o rosto, pela leitura publica do cofre (`hardenedSettling`). Nil quando a acao
    /// pode seguir. `hardenedSettlingLate` diz se um reinicio ja passou sem contar: ai a frase e a de "abra logo em seguida".
    static var hardenedSettlingNotice: String? {
        let root = KeyServices.root
        return root.hardenedSettling ? hardenedSettlingMessage(openSoonAfterRestart: root.hardenedSettlingLate) : nil
    }

    /// O servico do Face ID nao respondeu no prazo (`SystemAuthDeadline`): o cofre recusou sem contar nada.
    static var biometryNoAnswerMessage: String {
        String(localized: "O \(KeyServices.biometryName) não respondeu agora. Tente de novo em instantes. Nada mudou.")
    }

    /// `biometryUnavailable` (e `hardenedBlocked(.biometryUnavailable)`) tem duas causas: o Face ID fora do app agora, ou,
    /// desde a quarta revisao do cofre (08/12/2026), o servico do Face ID que nao respondeu no prazo (ligar o Face ID, ligar o
    /// modo calculadora, o rosto antes do PIN, abrir em "Esperar 24 horas", desligar em "Continuar normal", ligar o Super
    /// Security). Com o servico ainda mudo, ou com a biometria disponivel para o app, foi ele: "nao respondeu, tente de novo".
    /// Sem a biometria para o app, `otherwise`, o texto que manda conferir os Ajustes do iPhone.
    static func biometryUnavailableMessage(otherwise: @autoclosure () -> String) -> String {
        if SystemAuthDeadline.shared.isWaitingOnService || KeyServices.biometryAvailable { return biometryNoAnswerMessage }
        return otherwise()
    }

    /// O aviso de PIN errado, o mesmo na tela de bloqueio e dentro das operacoes.
    /// O aviso de PIN errado, com a palavra do tipo gravado: o codigo com letras diz "Código" (revisao de 07/12/2026).
    static func wrongPINMessage(_ remaining: UInt32?) -> String {
        let failures = KeyServices.root.failureCount()
        let code = KeyServices.pinIsPasscode
        if let remaining, remaining <= 3 {
            return code
                ? String(localized: "Código incorreto. Depois de mais \(remaining), as carteiras deste iPhone são apagadas.")
                : String(localized: "PIN incorreto. Depois de mais \(remaining), as carteiras deste iPhone são apagadas.")
        }
        if failures >= 2 {
            let wait = LockView.duration(PINPolicy.delay(afterFailures: failures + 1))
            return code
                ? String(localized: "Código incorreto. Mais um erro e o app pede uma espera de \(wait).")
                : String(localized: "PIN incorreto. Mais um erro e o app pede uma espera de \(wait).")
        }
        return code ? String(localized: "Código incorreto.") : String(localized: "PIN incorreto.")
    }

    /// Soma um a cada `cancel` (o app travou ou saiu): a operacao que esperava pelo rosto ou pelo PIN
    /// nao reabre a folha do PIN depois disso, nem em segundo plano (revisao de seguranca de 05/11/2026:
    /// o Face ID cancelado pela saida caia para o PIN, que abria com o app ja no fundo, e a passphrase
    /// em voo ficava na memoria durante a suspensao).
    private(set) var cancelEpoch = 0

    /// O app travou ou saiu: a folha aberta responde "fechou", com os digitos zerados.
    func cancel() {
        cancelEpoch &+= 1
        if let pinRequest { finish(pinRequest, with: nil) }
    }

    fileprivate func finish(_ request: PINRequest, with credential: Credential?) {
        request.entry.reset()
        pinRequest = nil
        OverlayWindow.shared.hide()
        request.continuation.resume(returning: credential)
    }
}

/// A folha do PIN para confirmar uma operacao.
struct PINRequestSheet: View {
    let request: AuthCoordinator.PINRequest
    let coordinator: AuthCoordinator
    private var entry: PINEntry { request.entry }

    var body: some View {
        PINScreen(title: entry.passcode ? String(localized: "Confirme com o código") : String(localized: "Confirme com o PIN"), subtitle: request.notice.map { "\(request.reason)\n\($0)" } ?? request.reason, entry: entry, onComplete: {
            coordinator.finish(request, with: .pin(entry.take()))
        }) {
            TertiaryButton(title: String(localized: "Cancelar")) { coordinator.finish(request, with: nil) }
        }
        .onAppear { if let error = request.error { entry.fail(error) } }
        .interactiveDismissDisabled()
        .presentationBackground(Palette.void)
    }
}

/// Uma janela propria, acima de tudo, para pedir o PIN ou a voz no meio de qualquer
/// fluxo. Folha do SwiftUI nao abre por baixo de uma tela cheia ja apresentada, e o
/// pedido de presenca precisa aparecer de onde quer que a operacao tenha comecado.
@MainActor
final class OverlayWindow {
    static let shared = OverlayWindow()
    private var window: UIWindow?

    func show<Content: View>(_ content: Content) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let host = UIHostingController(rootView: content.preferredColorScheme(.dark))
        host.view.backgroundColor = UIColor(Palette.void)
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.rootViewController = host
        window.overrideUserInterfaceStyle = .dark
        window.makeKeyAndVisible()
        self.window = window
    }

    func hide() {
        window?.isHidden = true
        window = nil
    }
}
