// O unico arquivo do app com Core NFC (tools/verificar.sh confere). Sem Bluetooth em lugar nenhum: a Escalibur Cold so
// fala por aproximacao.
import CoreNFC
import EscaliburCold
import Foundation

/// Um toque = uma sessao do leitor do iPhone. Abre a folha do sistema com a nossa mensagem, acha a etiqueta ISO 7816
/// (ISO 14443, so o AID da Escalibur Cold, listado no Info.plist), conecta e entrega o canal ao `ColdTapTransport`, que
/// faz o SELECT e o resto. O iOS encerra cada sessao em cerca de 20 s; quem decide quando o toque acaba e a conversa.
@MainActor
final class NFCTapReader: NSObject {
    /// Este aparelho le etiquetas NFC (iPhone 7 ou mais novo; nunca o iPad nem o simulador).
    static var available: Bool { NFCTagReaderSession.readingAvailable }

    private final class Entry {
        weak var reader: NFCTapReader?
        init(_ reader: NFCTapReader) { self.reader = reader }
    }

    private static var readers: [Entry] = []

    /// Alguma leitura aberta, ou esperando o app ficar ativo para abrir, em qualquer tela: o link universal da fria espera
    /// ela acabar, e nunca interrompe (`ColdOpenRequests`).
    static var anyReading: Bool {
        readers.removeAll { $0.reader == nil }
        return readers.contains { $0.reader?.isReading == true }
    }

    override init() {
        super.init()
        Self.readers.append(Entry(self))
    }

    private var session: NFCTagReaderSession?
    private var transport: ColdTapTransport?
    /// O toque acabou por decisao da conversa: a invalidacao que vem depois nao e erro.
    private var endedByUs = false
    /// Esta leitura entregou um canal ao transporte (a etiqueta respondeu ao SELECT).
    private var attached = false
    private var onFailure: ((ColdNFCError) -> Void)?
    /// A folha vai abrir assim que o app ficar ativo (`AppReadiness`): um segundo toque em Encostar nao abre outra.
    private var opening = false
    /// Sobe a cada `finish` ou `fail`: a folha que ainda esperava o app ficar ativo nao abre depois de o pedido acabar.
    private var openGeneration = 0
    /// A marca de folha nossa (`PlatformGuards.ownSheetWillOpen`): com a folha do NFC aberta, a capa de privacidade nao
    /// troca a tela de tras pela calculadora.
    private var sheetMark: Int?
    /// O erro do sistema da ultima leitura que acabou sem ser por nos (o `NFCReaderError` com o codigo, ou a recusa ao
    /// abrir), para o build de teste mostrar embaixo do aviso. Nunca leva dado do toque.
    private(set) var lastSystemError: String?
    /// Sobe a cada busca de novo (`searchAgain`), a cada etiqueta achada e a cada fim: o prazo de uma busca antiga nunca fecha
    /// a folha depois de a etiqueta ter voltado.
    private var searchGeneration = 0

    /// Abre a leitura. `onFailure`: a sessao acabou antes de entregar um canal (folha fechada, leitor ocupado, outro cartao).
    /// Logo depois do Face ID ou do PIN o app ainda esta inativo, e o iPhone encerra uma sessao do NFC aberta assim antes de
    /// a folha aparecer, como se o dono tivesse cancelado: a folha so abre com o app ativo e sem apresentacao em transicao
    /// (ou depois de 3 s, e o erro, se houver, aparece).
    func begin(_ transport: ColdTapTransport, alert: String, onFailure: @escaping (ColdNFCError) -> Void) {
        guard Self.available else { return onFailure(.unavailable) }
        guard session == nil, !opening else { return }
        opening = true
        let generation = openGeneration
        Task { @MainActor in
            await AppReadiness.waitUntilReady()
            guard generation == openGeneration else { return }
            opening = false
            guard session == nil else { return }
            guard let session = NFCTagReaderSession(pollingOption: .iso14443, delegate: self, queue: .main) else {
                lastSystemError = "NFCTagReaderSession nil"
                return onFailure(.unavailable)
            }
            self.transport = transport
            self.onFailure = onFailure
            endedByUs = false
            attached = false
            lastSystemError = nil
            session.alertMessage = alert
            self.session = session
            sheetMark = PlatformGuards.ownSheetWillOpen()
            session.begin()
        }
    }

    /// A folha que esperava o app ficar ativo nao abre mais (o pedido acabou, o dono fechou a tela).
    private func abandonOpening() {
        openGeneration += 1
        searchGeneration += 1
        opening = false
    }

    /// A etiqueta parou de responder no meio de uma conversa que sabe continuar (o iPhone mexeu um pouco, o aparelho ficou
    /// ocupado alem do prazo de um APDU): a folha fica aberta, o leitor procura de novo na mesma sessao e, quando a etiqueta
    /// volta, `detected` a entrega ao mesmo transporte, que segue do mesmo canal THP. Sem a etiqueta em `within`, a folha
    /// fecha com `giveUp` e `onGiveUp` avisa a tela. false: nao ha folha aberta (o sistema ja encerrou a sessao).
    @discardableResult
    func searchAgain(_ message: String, within: Duration, giveUp: String, onGiveUp: @escaping () -> Void) -> Bool {
        guard let session else { return false }
        searchGeneration += 1
        let generation = searchGeneration
        session.alertMessage = message
        session.restartPolling()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: within)
            guard let self, generation == self.searchGeneration, self.session === session else { return }
            self.fail(giveUp)
            onGiveUp()
        }
        return true
    }

    /// A folha fechou: a capa de privacidade volta a valer para toda inatividade.
    private func sheetClosed() {
        if let sheetMark { PlatformGuards.ownSheetEnded(sheetMark) }
        sheetMark = nil
    }

    /// O toque fez o que tinha de fazer: a folha fecha com a marca de certo e esta mensagem.
    func finish(_ message: String) {
        abandonOpening()
        guard let session else { return }
        endedByUs = true
        session.alertMessage = message
        session.invalidate()
        self.session = nil
        sheetClosed()
    }

    /// O toque caiu ou deu erro: a folha fecha com a mensagem de erro do sistema.
    func fail(_ message: String) {
        abandonOpening()
        guard let session else { return }
        endedByUs = true
        session.invalidate(errorMessage: message)
        self.session = nil
        sheetClosed()
    }

    var isReading: Bool { session != nil || opening }

    /// Troca a mensagem da folha aberta (o progresso da foto, parte a parte).
    func update(_ message: String) {
        session?.alertMessage = message
    }

    fileprivate func detected(_ found: FoundTag) {
        guard let transport else { return }
        found.session.connect(to: found.tag) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                do {
                    if let error { throw error }
                    try await transport.attach(NFCChannel(tag: found.iso7816))
                    self.attached = true
                    // Achou de novo depois de um `searchAgain`: o prazo daquela busca nao vale mais.
                    self.searchGeneration += 1
                } catch {
                    let nfc = (error as? ColdNFCError) ?? NFCChannel.map(error)
                    self.lastSystemError = NFCChannel.describe(error)
                    self.endedByUs = true
                    self.session = nil
                    self.sheetClosed()
                    found.session.invalidate(errorMessage: ColdTexts.sheetError(nfc))
                    self.onFailure?(nfc)
                }
            }
        }
    }

    fileprivate func invalidated(_ error: Error) {
        let ours = endedByUs
        session = nil
        endedByUs = false
        sheetClosed()
        guard !ours else { return }
        lastSystemError = NFCChannel.describe(error)
        var nfc = NFCChannel.map(error)
        // O prazo acabou sem a etiqueta responder nenhuma vez: o aparelho nao estava com a tela de conexao aberta (por
        // exemplo, voltou para a tela inicial). A tela explica o que abrir, em vez de ficar parada como antes do toque.
        if nfc == .sessionTimedOut && !attached { nfc = .noResponse }
        attached = false
        if let transport {
            Task { await transport.sessionEnded(nfc) }
        }
        onFailure?(nfc)
    }
}

extension NFCTapReader: NFCTagReaderSessionDelegate {
    nonisolated func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

    nonisolated func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        MainActor.assumeIsolated { invalidated(error) }
    }

    nonisolated func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        // Mais de um cartao no campo: nao escolhe ao acaso. Pede para afastar e procura de novo.
        guard tags.count == 1, case .iso7816(let iso) = tags[0] else {
            session.alertMessage = ColdTexts.sheetOneDevice
            session.restartPolling()
            return
        }
        // A fila do delegado e a principal (`queue: .main`): o achado passa ao ator principal sem copiar nada.
        let found = FoundTag(session: session, tag: tags[0], iso7816: iso)
        MainActor.assumeIsolated { detected(found) }
    }
}

/// A etiqueta achada e a sessao dela. As classes do Core NFC nao sao `Sendable`; o delegado roda na fila principal e
/// tudo que as toca fica no ator principal ou na etiqueta, que o proprio Core NFC serializa.
struct FoundTag: @unchecked Sendable {
    let session: NFCTagReaderSession
    let tag: NFCTag
    let iso7816: NFCISO7816Tag
}

/// Um APDU pela etiqueta do Core NFC.
struct NFCChannel: ColdAPDUChannel, @unchecked Sendable {
    let tag: NFCISO7816Tag

    func transmit(_ command: [UInt8]) async throws -> [UInt8] {
        guard let apdu = NFCISO7816APDU(data: Data(command)) else { throw ColdNFCError.malformed }
        do {
            let (data, sw1, sw2) = try await tag.sendCommand(apdu: apdu)
            return [UInt8](data) + [sw1, sw2]
        } catch {
            throw Self.map(error)
        }
    }

    /// O erro do sistema por extenso, para o build de teste: o codigo do `NFCReaderError` (200 cancelado, 201 prazo, 202
    /// ocupado, 203 encerrada sem motivo...) e a descricao do iOS.
    static func describe(_ error: Error) -> String {
        if let reader = error as? NFCReaderError {
            return "NFCReaderError \(reader.code.rawValue): \(reader.localizedDescription)"
        }
        if let nfc = error as? ColdNFCError { return "ColdNFCError.\(nfc)" }
        let ns = error as NSError
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }

    /// Os erros do Core NFC nos termos da tela.
    static func map(_ error: Error) -> ColdNFCError {
        guard let reader = error as? NFCReaderError else { return .noResponse }
        switch reader.code {
        case .readerSessionInvalidationErrorUserCanceled: return .cancelled
        case .readerSessionInvalidationErrorSessionTimeout, .readerSessionInvalidationErrorSessionTerminatedUnexpectedly: return .sessionTimedOut
        case .readerSessionInvalidationErrorSystemIsBusy: return .readerBusy
        case .readerTransceiveErrorTagConnectionLost, .readerTransceiveErrorTagNotConnected: return .movedAway
        case .readerErrorUnsupportedFeature, .readerErrorSecurityViolation, .readerErrorInvalidParameter: return .unavailable
        default: return .noResponse
        }
    }
}
