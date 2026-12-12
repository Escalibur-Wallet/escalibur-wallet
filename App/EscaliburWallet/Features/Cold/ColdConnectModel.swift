import EscaliburChains
import EscaliburCold
import Foundation
import Observation

/// O caminho de conectar uma Escalibur Cold: explicar, parear por toques (o codigo de 6 digitos entre o toque 2 e o 3,
/// NFC-FORMATO 7.1) e buscar as chaves publicas (1 toque; 2 se o aparelho ainda pedir a licenca). Quem manda na ordem
/// e a conversa (`ColdTapFlow`); esta classe so traduz cada etapa numa tela e abre a folha do NFC quando o dono toca
/// em Encostar. Desde 29/11/2026 a fria e uma sessao: "Abrir a Escalibur Cold" (`startOpening`) le as contas de um aparelho
/// ja pareado num toque, e a carteira so existe na memoria ate o app travar.
@MainActor
@Observable
final class ColdConnectModel {
    enum Screen: Equatable {
        case intro
        case tap(ColdTapPurpose, step: Int)
        case confirmOnDevice(step: Int)
        case enterCode(step: Int)
        case connected
        case allowOnDevice(step: Int)
        case reading
        case problem(Problem)
    }

    enum Problem: Equatable {
        /// O toque caiu no meio; a conversa continua do mesmo ponto.
        case movedAway(ColdTapPurpose, step: Int)
        case timedOut(ColdTapPurpose, step: Int)
        case noResponse(ColdTapPurpose, step: Int)
        /// O aparelho bloqueou entre um toque e outro e esqueceu o pedido.
        case pinLocked
        /// Passaram mais de 3 minutos sem um toque.
        case expired
        case codeMismatch
        case alreadyConnected(String)
        case declined
        case wrongDevice
        /// O aparelho respondeu que nao conhece mais este iPhone (estado 0 com a credencial guardada, que ja saiu daqui),
        /// ou este iPhone nao tem mais a credencial dele: so um pareamento novo resolve.
        case forgotten
        case nfcUnavailable
        case nfcBusy
        /// O Super Security em "Bloquear as carteiras": nenhuma carteira entra, nem a fria (antes do primeiro toque).
        case lockPolicy
        /// A leitura chegou sem a carteira aberta pela tela de encostar do Menu ("open the connect screen again").
        case openConnectScreen
        /// Abrir a sessao sem nenhuma Escalibur Cold pareada com este iPhone: falta conectar pela primeira vez.
        case notPairedYet
        /// O chaveiro nao respondeu ao procurar a conexao (o iPhone bloqueando no meio): nada foi lido.
        case pairingUnreadable
        case failed

        /// A conversa ainda esta viva: Encostar de novo continua, sem recomecar.
        var resumes: Bool {
            switch self {
            case .movedAway, .timedOut, .noResponse: return true
            default: return false
            }
        }
    }

    var screen: Screen = .intro
    var code = ""
    /// A folha do NFC esta aberta.
    var reading: Bool { reader.isReading }
    private(set) var wallet: WalletMeta?
    /// As redes que o aparelho nao mandou por aproximacao (o firmware ainda nao responde a elas pelo toque).
    private(set) var missingNetworks: [String] = []
    /// O que aconteceu com o ultimo toque quando a tela volta para Encostar (a folha fechou antes de encostar, o Face ID
    /// recusou): a tela nunca volta calada para o mesmo lugar (defeito do iPhone do dono, 29/11/2026).
    private(set) var notice: String?
    /// O erro exato da ultima falha (do aparelho, do NFC do iPhone ou do cofre), so para o build de teste mostrar embaixo
    /// do aviso, como o modo calculadora. No Release nao aparece.
    private(set) var errorDetail: String?

    private let session: AppSession
    private let reader = NFCTapReader()
    private var flow: ColdTapFlow?
    private var task: Task<Void, Never>?
    private var device: [UInt8]?
    private var pendingRecords: [ColdTapRecord] = []
    /// Cada conversa aberta ganha um numero; os toques das conversas ate `discardedThrough` nao vao para o registro (as de
    /// um pareamento sem carteira que o dono mandou recomecar).
    private var generation = 0
    private var discardedThrough = 0
    /// "Conectar de novo" de um aparelho que ja tem carteira (Ajustes da fria): depois do pareamento, buscar as contas
    /// dela de novo, em vez de "Este aparelho ja esta conectado".
    private var repairingWallet = false
    /// O pedido em andamento, para a folha do sistema e o texto da tela.
    private var purpose: ColdTapPurpose = .pairing
    private var step = 1
    let onFinished: (WalletMeta?) -> Void
    /// "Abrir a Escalibur Cold": a tela de encostar e as falhas falam da tela Abrir no app do aparelho.
    private(set) var opening = false
    /// O chaveiro ainda respondendo em `startOpening`: um segundo Encostar nao comeca outra leitura.
    @ObservationIgnored private var startingOpen = false
    /// A presenca do dono (Face ID ou PIN pelo cofre; no Super Security, os dois), que a tela injeta: antes de parear,
    /// de parear de novo e de buscar as contas. Uma vez por conversa: a tela fecha ao travar.
    private let authorize: @MainActor () async throws -> Bool
    private var presenceConfirmed = false

    init(session: AppSession, start: Screen = .intro, authorize: @escaping @MainActor () async throws -> Bool,
         onFinished: @escaping (WalletMeta?) -> Void) {
        self.session = session
        self.screen = start
        self.authorize = authorize
        self.onFinished = onFinished
        ColdLockout.register(self) { $0.cancel() }
    }

    /// Segue so depois da presenca do dono, pedida uma vez por conversa. Desistiu: a tela fica onde estava. Recusado pelo
    /// cofre (espera do Face ID mudado, Super Security): a tela fica e diz por que.
    private func afterPresence(_ next: @escaping @MainActor () -> Void) {
        if presenceConfirmed { return next() }
        // Abrir a sessao logo depois de destravar com o PIN ou o Face ID (o link com o app travado): a presenca e a do destravar.
        if opening, session.unlockedRecently(within: Self.unlockGrace) {
            presenceConfirmed = true
            return next()
        }
        notice = nil
        errorDetail = nil
        Task {
            do {
                guard try await authorize() else { return }
            } catch {
                notice = AuthCoordinator.refusalMessage(error)
                    ?? String(localized: "Não deu para confirmar que é você agora. Nada foi lido. Tente de novo.")
                errorDetail = Self.detail(error)
                return
            }
            presenceConfirmed = true
            next()
        }
    }

    /// Quanto tempo o destravar vale como a presenca para abrir a sessao.
    static let unlockGrace: TimeInterval = 30

    /// Para os ganchos de demonstracao do simulador (sem NFC): uma tela pronta, sem conversa.
    func show(_ screen: Screen) { self.screen = screen }

    /// "Lendo os saldos" fecha sozinha depois de 2 s; na demonstracao fica, para a captura.
    private(set) var closesWhenRead = true

    #if DEBUG
    func showDemo(wallet: WalletMeta) {
        self.wallet = wallet
        closesWhenRead = false
    }
    #endif

    // MARK: Pedidos

    /// "Comecar": a conversa do pareamento, que espera o primeiro toque. Um aparelho ja pareado com este iPhone reconecta
    /// sem codigo (a credencial guardada vale) e segue para "Ler as contas".
    func startPairing() {
        opening = false
        // O Super Security que bloqueia carteiras novas barra antes do primeiro toque: nada e gravado no aparelho.
        guard !session.addingWordsBlocked else { return screen = .problem(.lockPolicy) }
        guard NFCTapReader.available else { return screen = .problem(.nfcUnavailable) }
        afterPresence { [self] in
            // O bloqueio de novo depois do Face ID ou do PIN, que pode ter demorado.
            guard !session.addingWordsBlocked else { return screen = .problem(.lockPolicy) }
            beginPairing()
        }
    }

    /// "Abrir a Escalibur Cold" (a linha de Adicionar carteira, ou o link universal): as contas de um aparelho ja pareado, num toque,
    /// com a Escalibur Cold na tela Abrir no app. Um aparelho pareado: so ele responde; mais de um: o que encostar. Sem
    /// pareamento, a tela explica como conectar pela primeira vez. O Face ID ou o PIN antes, como em toda leitura.
    func startOpening() {
        opening = true
        notice = nil
        errorDetail = nil
        guard NFCTapReader.available else { return screen = .problem(.nfcUnavailable) }
        // A tela de encostar desde o primeiro quadro, enquanto o chaveiro responde.
        screen = .tap(.readAccounts, step: 1)
        guard !startingOpen else { return }
        startingOpen = true
        Task {
            defer { startingOpen = false }
            let records: [ColdPairingRecord]
            do {
                records = try await ColdServices.credentials.pairingRecords()
            } catch {
                errorDetail = Self.detail(error)
                return screen = .problem(.pairingUnreadable)
            }
            guard !records.isEmpty else { return screen = .problem(.notPairedYet) }
            let expected = records.count == 1 ? records[0].deviceStaticPublicKey : nil
            device = expected
            screen = .tap(.readAccounts, step: 1)
            afterPresence { [self] in
                begin(.readAccounts) { flow in
                    let opened = try await flow.readPairedAccounts(credentials: ColdServices.credentials, host: ColdServices.host,
                                                                   expectedDevice: expected)
                    await MainActor.run { self.read(opened.accounts, device: opened.device) }
                }
                tap()
            }
        }
    }

    /// "Conectar de novo", quando a Escalibur Cold nao reconhece mais este iPhone: a credencial deste aparelho sai aqui, por
    /// escolha do dono (ouvir o estado 0 nao apaga mais nada: o aparelho responde o mesmo num erro interno), e comeca o
    /// pareamento completo, com o PIN e o codigo no aparelho.
    func reconnectFromScratch() {
        // O Super Security que bloqueia carteiras e a presenca do dono antes de apagar a credencial e parear de novo.
        guard !session.addingWordsBlocked else { return screen = .problem(.lockPolicy) }
        guard NFCTapReader.available else { return screen = .problem(.nfcUnavailable) }
        afterPresence { [self] in
            guard !session.addingWordsBlocked else { return screen = .problem(.lockPolicy) }
            let target = device
            repairingWallet = target.map { session.coldWallet(device: $0) != nil } ?? false
            task?.cancel()
            flow = nil
            device = nil
            Task {
                if let target { try? await ColdServices.credentials.remove(deviceStaticPublicKey: target) }
                beginPairing()
            }
        }
    }

    /// O pareamento completo, sem olhar as credenciais guardadas antes.
    private func beginPairing() {
        begin(.pairing) { flow in
            let connection = try await flow.pair(credentials: ColdServices.credentials, host: ColdServices.host)
            await MainActor.run { self.paired(connection) }
        }
    }

    /// "Recomecar" depois de um problema que encerrou a conversa (expirou, bloqueou, recusou, parou). Buscar as contas
    /// recomeca a leitura, num canal novo com a mesma credencial, e nunca vira um pareamento novo; o pareamento recomeca
    /// do primeiro toque (ou de "Buscar as contas", se o aparelho ja ficou pareado).
    func restart() {
        if opening { startOpening() } else if purpose == .readAccounts, device != nil { startReading() } else { startPairing() }
    }

    /// "Buscar as contas": as chaves publicas do aparelho desta carteira (ou do recem-pareado).
    func startReading(device: [UInt8]? = nil) {
        opening = false
        guard let device = device ?? self.device else { return screen = .problem(.failed) }
        self.device = device
        guard NFCTapReader.available else { return screen = .problem(.nfcUnavailable) }
        // As contas lidas viram uma carteira (ou trocam as de uma que ja existe): tambem so com a presenca do dono.
        afterPresence { [self] in
            begin(.readAccounts) { flow in
                let accounts = try await flow.readAccounts(credentials: ColdServices.credentials, host: ColdServices.host, expectedDevice: device)
                await MainActor.run { self.read(accounts, device: device) }
            }
            // O dono ja tocou em Ler as contas: a folha do NFC abre sozinha (quando o app volta a ficar ativo depois do Face
            // ID), em vez de outra tela com o mesmo titulo pedindo Encostar, que parecia o app nao ter feito nada.
            tap()
        }
    }

    private func begin(_ purpose: ColdTapPurpose, _ body: @escaping @Sendable (ColdTapFlow) async throws -> Void) {
        task?.cancel()
        self.purpose = purpose
        step = 1
        code = ""
        generation += 1
        notice = nil
        errorDetail = nil
        let made = generation
        let flow = ColdTapFlow(purpose: purpose) { [weak self] stage in
            await MainActor.run { self?.stage(stage) }
        }
        self.flow = flow
        screen = .tap(purpose, step: 1)
        task = Task {
            do {
                try await body(flow)
            } catch is CancellationError {
            } catch {
                await MainActor.run { self.failed(error) }
            }
            let records = await flow.records()
            await MainActor.run { self.keep(records, generation: made) }
        }
    }

    /// "Recomecar a conexao" cabe aqui: nenhuma carteira desta tela (nem a que ja existe para o aparelho da conversa).
    var offersRestartConnection: Bool {
        guard wallet == nil else { return false }
        // Abrindo a sessao sem saber qual aparelho respondeu (mais de um pareado): recomecar esqueceria todos.
        guard let device else { return !opening }
        return session.coldWallet(device: device) == nil
    }

    /// "Recomecar a conexao", depois da confirmacao: este iPhone esquece a credencial do aparelho sem carteira (o da
    /// conversa; sem ele, todos os que estao sem carteira), os toques deste pareamento saem e a tela volta ao pareamento
    /// completo, com o PIN e o codigo no aparelho. Nenhuma carteira e apagada, nem o PIN do app; na Escalibur Cold nada muda.
    func restartConnection() {
        guard offersRestartConnection else { return }
        let target = device
        let walletDevices = session.metadata.wallets.compactMap(\.coldDeviceKey)
        task?.cancel()
        reader.fail(ColdTexts.sheetCancelled)
        flow = nil
        discardedThrough = generation
        pendingRecords = []
        device = nil
        Task {
            do {
                try await ColdPairingRecovery.forgetOrphans(in: ColdServices.credentials, walletDevices: walletDevices, device: target)
            } catch {
                // Com a credencial ainda guardada, parear de novo so reconectaria: melhor dizer que nao deu.
                return screen = .problem(.failed)
            }
            guard NFCTapReader.available else { return screen = .problem(.nfcUnavailable) }
            beginPairing()
        }
    }

    /// "Encostar": abre a folha do sistema; o toque segue sozinho dali.
    func tap() {
        // Abrindo a sessao sem conversa ainda (o Face ID recusado antes do primeiro toque): Encostar pede de novo.
        guard let flow else { return opening ? startOpening() : () }
        if case .problem(let problem) = screen, !problem.resumes { return }
        notice = nil
        reader.begin(flow.transport, alert: opening && purpose == .readAccounts ? ColdTexts.sheetOpen : ColdTexts.sheet(purpose, step: step)) { [weak self] error in
            self?.sheetFailed(error)
        }
    }

    /// "Continuar" com os 6 digitos: o codigo vai para a conversa, e a folha abre para o toque 3.
    func submitCode() {
        guard code.count == 6, let flow else { return }
        let typed = code
        Task {
            await flow.provideCode(typed)
            await MainActor.run { self.tap() }
        }
    }

    /// O X: desiste do pedido. Nada fica gravado no aparelho antes do toque 3.
    func cancel() {
        task?.cancel()
        reader.fail(ColdTexts.sheetCancelled)
        onFinished(wallet)
    }

    // MARK: Etapas

    private func stage(_ stage: ColdTapStage) {
        switch stage {
        case .tap(let step):
            self.step = step
            if case .enterCode = screen { screen = .tap(purpose, step: step) }
        case .confirmOnDevice(let step, _):
            self.step = step
            reader.finish(ColdTexts.sheetMoveAway)
            screen = .confirmOnDevice(step: step)
        case .enterCode(let step):
            self.step = step
            reader.finish(ColdTexts.sheetMoveAway)
            code = ""
            screen = .enterCode(step: step)
        case .allowOnDevice(let step):
            self.step = step
            reader.finish(ColdTexts.sheetMoveAway)
            screen = .allowOnDevice(step: step)
        case .interrupted(let error, let step):
            self.step = step
            reader.fail(ColdTexts.sheetError(error))
            errorDetail = reader.lastSystemError ?? "ColdNFCError.\(error)"
            switch error {
            case .movedAway: screen = .problem(.movedAway(purpose, step: step))
            case .sessionTimedOut: screen = .problem(.timedOut(purpose, step: step))
            case .cancelled:
                notice = Self.sheetClosedNotice
                screen = .tap(purpose, step: step)
            default: screen = .problem(.noResponse(purpose, step: step))
            }
        }
    }

    /// A folha fechou antes de achar a etiqueta (o dono fechou, leitor ocupado, outro cartao, o iPhone encerrou a sessao).
    /// Cada caso diz o que houve: antes, a folha fechada, o prazo e o erro do cartao voltavam calados para Encostar.
    private func sheetFailed(_ error: ColdNFCError) {
        errorDetail = reader.lastSystemError ?? "ColdNFCError.\(error)"
        switch error {
        case .unavailable: screen = .problem(.nfcUnavailable)
        case .readerBusy: screen = .problem(.nfcBusy)
        case .wrongDevice: screen = .problem(.wrongDevice)
        case .noResponse: screen = .problem(.noResponse(purpose, step: step))
        case .movedAway: screen = .problem(.movedAway(purpose, step: step))
        case .sessionTimedOut: screen = .problem(.timedOut(purpose, step: step))
        case .malformed, .deviceError: screen = .problem(.noResponse(purpose, step: step))
        case .cancelled:
            // Fechada pelo dono, ou encerrada pelo iPhone sem a etiqueta: a conversa espera o toque, e a tela diz.
            notice = Self.sheetClosedNotice
            if case .problem(let problem) = screen, !problem.resumes { return }
            screen = .tap(purpose, step: step)
        }
    }

    /// A folha do NFC fechou antes de encostar.
    static var sheetClosedNotice: String {
        String(localized: "A leitura fechou antes de encostar. Toque em Encostar e segure o iPhone parado no aparelho até vibrar.")
    }

    /// O erro por extenso, para o build de teste: o do aparelho com o codigo e a mensagem do firmware.
    static func detail(_ error: Error) -> String {
        switch error {
        case ColdError.device(let failure): return "Failure \(failure.code.map(String.init) ?? "-"): \(failure.message ?? "")"
        default: return String(reflecting: error)
        }
    }

    private func paired(_ connection: ColdDevice.Connection) {
        reader.finish(ColdTexts.sheetConnected)
        // O pareamento e o que fica guardado: a linha "Abrir a Escalibur Cold" aparece em Adicionar carteira.
        Task { await ColdPairings.shared.refresh() }
        guard let key = connection.deviceStaticPublicKey else { return screen = .problem(.failed) }
        device = key
        if let existing = session.coldWallet(device: key), !repairingWallet {
            wallet = existing
            screen = .problem(.alreadyConnected(existing.name))
        } else {
            screen = .connected
        }
        repairingWallet = false
    }

    private func read(_ accounts: ColdAccounts, device: [UInt8]) {
        reader.finish(ColdTexts.sheetRead)
        do {
            let name = session.coldWallet(device: device)?.name ?? "Escalibur Cold"
            wallet = try session.addColdWallet(device: device, accounts: accounts, name: name)
            Task { await ColdPairings.shared.refresh() }
            missingNetworks = accounts.missing.compactMap { Chain.find($0)?.name }
            screen = .reading
        } catch WalletError.lockPolicy {
            screen = .problem(.lockPolicy)
        } catch WalletError.locked {
            // Travou entre o toque e a carteira aparecer: nada fica, e a tela fecha com o travar.
            errorDetail = Self.detail(WalletError.locked)
            screen = .problem(.failed)
        } catch {
            errorDetail = Self.detail(error)
            screen = .problem(.failed)
        }
    }

    private func failed(_ error: Error) {
        errorDetail = Self.detail(error)
        reader.fail(error as? ColdError == .notPaired ? ColdTexts.sheetForgotten : ColdTexts.sheetFailed)
        screen = .problem(Self.problem(for: error))
    }

    static func problem(for error: Error) -> Problem {
        switch error {
        case ColdNFCError.unavailable: return .nfcUnavailable
        case ColdNFCError.readerBusy: return .nfcBusy
        case ColdNFCError.wrongDevice, ColdError.wrongDevice: return .wrongDevice
        case ColdError.notPaired: return .forgotten
        case ColdError.pairingCodeMismatch, ColdError.invalidPairingCode: return .codeMismatch
        case ColdError.device(let failure) where failure.isConnectScreenNeeded: return .openConnectScreen
        case ColdError.device(let failure) where failure.isActionCancelled: return .declined
        case ColdError.transport(.deviceLocked): return .pinLocked
        case ColdError.transport(.unallocatedChannel), ColdError.transport(.decryptionFailed), ColdTransportError.timeout,
             ColdError.noAcknowledgement:
            return .expired
        default: return .failed
        }
    }

    /// Os toques vao para o registro. Os do pareamento ficam esperando a carteira existir (sao dela); sem carteira no
    /// fim, ficam sem dono no registro, para ainda contarem na auditoria.
    private func keep(_ records: [ColdTapRecord], generation made: Int) {
        guard made > discardedThrough else { return }
        pendingRecords += records
        let walletID = wallet?.id ?? device.flatMap { session.coldWallet(device: $0)?.id }
        guard walletID != nil || screen != .connected else { return }
        let toSave = pendingRecords.map { record -> ColdTapRecord in
            var r = record
            r.walletID = walletID
            return r
        }
        pendingRecords = []
        Task { try? await ColdServices.tapLog.append(contentsOf: toSave) }
    }

    /// O total de toques que a tela promete. O pareamento sao 3; buscar as contas, normalmente 1.
    static func total(_ purpose: ColdTapPurpose, step: Int) -> Int? {
        switch purpose {
        case .pairing: return step <= 3 ? 3 : nil
        case .readAccounts, .checkAddress: return nil
        case .signDeliver, .signScan, .sendPicture: return 1
        }
    }
}

/// Os textos da folha do sistema e das telas que se repetem.
enum ColdTexts {
    static func sheet(_ purpose: ColdTapPurpose, step: Int) -> String {
        switch purpose {
        case .pairing:
            return step <= 3 ? String(localized: "Toque \(step) de 3. Encoste o iPhone na Escalibur Cold.")
                : String(localized: "Toque \(step). Encoste o iPhone na Escalibur Cold.")
        case .readAccounts: return String(localized: "Encoste o iPhone na Escalibur Cold para buscar as contas.")
        case .signDeliver: return ColdSignTexts.sheetDeliver(step: step, of: 1)
        // A leitura da volta e pela camera: nao abre a folha do NFC.
        case .signScan: return String(localized: "Aponte a câmera para o código")
        case .checkAddress: return String(localized: "Toque 1 de 1. Encoste para o aparelho mostrar o endereço.")
        case .sendPicture: return ColdPictureTexts.sheetStart
        }
    }

    /// A folha do sistema ao abrir a sessao.
    static var sheetOpen: String { String(localized: "Encoste o iPhone na Escalibur Cold para abrir.") }
    static var sheetMoveAway: String { String(localized: "Pronto. Pode afastar o iPhone.") }
    static var sheetConnected: String { String(localized: "Escalibur Cold conectada.") }
    static var sheetRead: String { String(localized: "Contas recebidas.") }
    static var sheetCancelled: String { String(localized: "Cancelado.") }
    static var sheetFailed: String { String(localized: "Não deu certo. Veja no app.") }
    static var sheetForgotten: String { String(localized: "A Escalibur Cold não reconhece mais este iPhone.") }
    static var sheetOneDevice: String { String(localized: "Há mais de um cartão perto. Afaste os outros e encoste de novo.") }

    static func sheetError(_ error: ColdNFCError) -> String {
        switch error {
        case .movedAway: return String(localized: "O iPhone saiu antes do fim.")
        case .sessionTimedOut: return String(localized: "O tempo do toque acabou.")
        case .wrongDevice: return String(localized: "Isto não é uma Escalibur Cold.")
        case .readerBusy: return String(localized: "O leitor de NFC está ocupado.")
        case .cancelled: return sheetCancelled
        default: return String(localized: "A Escalibur Cold não respondeu.")
        }
    }
}
