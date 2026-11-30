import EscaliburChains
import EscaliburCold
import EscaliburCore
import Foundation
import Observation

/// Assinar com a Escalibur Cold (galeria E e F): o plano que o dono reviu no app vira um pedido por transacao
/// (`ColdOrderBuilder`); cada pedido vai num toque (entrega, com a chave publica da volta), o dono confere e desliza no
/// aparelho, sem prazo, e a assinatura volta pelos QR cifrados que o aparelho mostra, lidos pela camera
/// (`ColdQRReturn`, QR-VOLTA-PROJETO). O que volta e conferido contra a transacao do proprio app (`ColdOrderCheck`) antes
/// de qualquer coisa ir para a rede; quem transmite e o envio normal do app, com os mecanismos dele.
@MainActor
@Observable
final class ColdSignModel {
    enum Screen: Equatable {
        /// Toque de entrega (1 de N).
        case deliver(step: Int, of: Int)
        /// Depois da entrega: o aparelho mostra a revisao; o app so espera.
        case onDevice
        /// A camera le os QR cifrados da assinatura (ou da recusa) na tela do aparelho.
        case scan
        /// Nada foi assinado (a recusa lida pelo QR).
        case declined
        /// Entre os pedidos de uma troca: os passos (permissao, troca).
        case steps
        case problem(Problem)
    }

    enum Problem: Equatable {
        /// O toque da entrega caiu no meio: o proximo continua de onde o aparelho parou.
        case movedAway
        case wrongDevice
        /// O aparelho respondeu bloqueado na entrega.
        case locked
        /// Os QR lidos nao abriram duas vezes (QR-VOLTA B.5): nada foi enviado.
        case codeDidNotOpen
        case tooLarge
        /// O app e o aparelho ainda nao tem o formato do pedido por aproximacao (PEDIDO-FORMATO).
        case formatPending
        /// O que voltou nao confere com o que o dono reviu: nada vai para a rede.
        case signatureMismatch
        /// A assinatura confere, mas o prazo gravado na transacao ja passou pela hora da rede (a revisao no aparelho nao tem
        /// prazo): nada foi anotado nem transmitido, e o dono monta de novo (revisao da passphrase, rodada 2, B-B1).
        case deadlinePassed
        /// O aparelho recusou a carteira do pedido (PEDIDO-FORMATO 7, item 6, `ComPassphrase`): a passphrase foi ligada ou
        /// desligada na Escalibur Cold depois da ultima busca das contas, ou ainda nao terminou de ser ligada nela.
        case passphraseChanged
        /// O aparelho recusou o lote (nao leu o pacote v2, ou derrubou um item): nada foi assinado. Da para assinar uma a uma.
        case batchRefused
        case busy
        case nfcUnavailable
        case nfcBusy
        case failed
    }

    /// O que a espera mostra: o que o aparelho tem de mostrar, ja formatado pelo envio.
    struct Summary: Equatable {
        var title: String
        var amount: String
        var destination: String
        var fee: String
        var network: String
        /// Quantas entradas (partes) o envio junta, para o texto do pedido grande.
        var parts: Int
        var hasPassphrase: Bool
        /// O app mandou com o pedido a marca de lista de golpes do destino (DESIGN 4.23).
        var riskMarked: Bool
        /// "Envio de 0,0025 BTC", para o registro de toques.
        var context: String
    }

    var screen: Screen
    /// Na leitura: quantos quadros chegaram, e de quantos (nil antes do primeiro).
    private(set) var scanReceived = 0
    private(set) var scanTotal: Int?
    /// O aviso da leitura: 20 s sem quadro novo, ou so codigos de outro pedido (QR-VOLTA C.6).
    private(set) var scanHint: ScanHint?

    enum ScanHint: Equatable {
        case notSeeing
        case otherOrder
    }
    /// O X: a pergunta "Cancelar este envio?" por cima da tela de agora.
    var confirmingCancel = false
    let summary: Summary
    let orders: [ColdOrder]
    /// O pedido da vez (na troca, 0 e a permissao e 1 a troca).
    private(set) var current = 0
    /// O que cada pedido ja assinado devolveu, conferido.
    private(set) var results: [[ColdOrderMessage]] = []
    var reading: Bool { reader.isReading }

    private let plan: SigningPlan?
    /// Solana pela fria: o envio leva o nonce da Escalibur e continua valendo depois de assinado, ate o proximo envio da conta.
    /// (O "Preparar a Solana" usa blockhash recente e vence em 60 a 90 s: nao conta.)
    var signsWithDurableNonce: Bool { (plan?.transactions.first as? SolanaTransaction)?.lastValidBlockHeight == .max }
    private let device: [UInt8]
    private let walletID: UUID
    private let reader = NFCTapReader()
    private var flow: ColdTapFlow?
    private var task: Task<Void, Never>?
    /// A volta do pedido da vez: o par X25519 (a chave privada so aqui, na memoria) e os quadros lidos. Um par novo por
    /// pedido e a cada "Refazer o pedido"; nunca vai ao Keychain, ao registro nem a log.
    @ObservationIgnored private var qrReturn: ColdQRReturn?
    /// Por que o pacote do pedido da vez nao monta (o toque nem comeca).
    private var packageProblem: Problem?
    /// As pontas do `pedido_id` do pedido da vez, para o registro: o pacote (ate 32 KB e um SHA-256) e montado uma vez por
    /// pedido, nao a cada toque ou leitura.
    private var currentOrderShortID: String?
    @ObservationIgnored private var scanStartedAt: Date?
    @ObservationIgnored private var scanClock: ContinuousClock.Instant?
    @ObservationIgnored private var lastNewFrameAt: ContinuousClock.Instant?
    @ObservationIgnored private var lastOwnFrameAt: ContinuousClock.Instant?
    @ObservationIgnored private var scanNotes: [String] = []
    @ObservationIgnored private var hintTask: Task<Void, Never>?
    /// Quantas vezes a entrega do pedido da vez ja comecou: da segunda em diante, o aparelho diz de onde continuar.
    private var deliveryAttempts = 0
    let onSigned: ([SignedTransaction]) -> Void
    let onClose: () -> Void
    /// Antes de entregar as transacoes ao envio: o prazo delas pela hora da rede (`SendEngine.expiry`). true so quando a
    /// rede prova que venceu; sem leitura, false, e o envio segue como sempre.
    private let expired: (@MainActor ([SignedTransaction]) async -> Bool)?
    /// Enquanto a rede e perguntada pelo prazo, depois da busca.
    private(set) var checkingDeadline = false
    private var deadlineTask: Task<Void, Never>?

    /// Quantos toques a entrega de um pedido leva (faixas do PEDIDO 4.1).
    var deliveryTaps: Int {
        demoTaps ?? ColdOrderLimits.deliveryTaps(bytes: batch?.package.count ?? (orders.indices.contains(current) ? orders[current].contentBytes : 0))
    }
    /// So nos ganchos de demonstracao (o simulador nao tem NFC): os toques da entrega e o pedido da vez na troca.
    private var demoTaps: Int?

    /// Nas demonstracoes a tela abre sem camera.
    private(set) var isDemo = false

    #if DEBUG
    func showDemo(deliveryTaps: Int?, current: Int) {
        demoTaps = deliveryTaps
        self.current = current
    }

    /// A leitura parada num ponto (o simulador nao tem camera): "4 de 7" e o aviso, se houver.
    func showDemoScan(received: Int, total: Int?, hint: ScanHint?) {
        scanReceived = received
        scanTotal = total
        scanHint = hint
    }

    func markDemo() { isDemo = true }
    #endif
    /// O total de toques do pedido da vez: so a entrega (a assinatura volta pela camera).
    var totalTaps: Int { deliveryTaps }

    /// O nome de cada pedido, quando o plano tem varios (a troca e a ordem limite: autorizacao, embrulho, a troca ou a ordem).
    /// Sem nomes, os passos sao os dois da troca com permissao (galeria F).
    let stepTitles: [String]?
    /// O lote v2 num toque so (`ColdBatch`): o pacote pronto, o id dele e o que se confere na volta. nil: um pedido por vez.
    struct Batch {
        let package: [UInt8]
        /// A conferencia da volta ESCL deste lote, contra o id dele: tudo ou nada.
        let check: ([UInt8], [UInt8]) throws -> [SignedTransaction]
        var id: [UInt8] { ColdOrderWire.orderID(package) }

        /// O lote EVM (`ColdBatch`): transacoes e ordens da CoW.
        init(package: [UInt8], plan: ColdBatch.Plan) {
            self.package = package
            check = { try ColdBatch.signed($0, batchID: $1, plan: plan) }
        }

        /// O lote do XRP Ledger ou da Stellar (`ColdLedgerBatch`): uma assinatura por transacao.
        init(package: [UInt8], ledger: ColdLedgerBatch.Plan) {
            self.package = package
            check = { try ColdLedgerBatch.signed($0, batchID: $1, plan: ledger) }
        }
    }
    let batch: Batch?
    /// "Assinar uma a uma" depois que o aparelho recusou o lote.
    var onBatchRefused: (() -> Void)?

    init(plan: SigningPlan?, orders: [ColdOrder], summary: Summary, wallet: WalletMeta, start: Screen? = nil,
         expired: (@MainActor ([SignedTransaction]) async -> Bool)? = nil, stepTitles: [String]? = nil, batch: Batch? = nil,
         onSigned: @escaping ([SignedTransaction]) -> Void, onClose: @escaping () -> Void) {
        self.batch = batch
        self.stepTitles = batch == nil ? stepTitles.flatMap { $0.count == orders.count ? $0 : nil } : nil
        self.plan = plan
        self.expired = expired
        self.orders = orders
        self.summary = summary
        self.device = wallet.coldDeviceKey ?? []
        self.walletID = wallet.id
        self.onSigned = onSigned
        self.onClose = onClose
        self.screen = start ?? (orders.count > 1 && batch == nil ? .steps : .deliver(step: 1, of: 1))
        if start == nil, orders.count == 1 || batch != nil { screen = .deliver(step: 1, of: deliveryTaps) }
        newReturn()
        // O app travou no meio: o leitor e a camera param, e nada assinado segue (`ColdLockout`).
        ColdLockout.register(self) { $0.cancel() }
    }

    /// Um par novo para a volta do pedido da vez: os quadros de um QR anterior deixam de valer (outro tid).
    private func newReturn() {
        qrReturn = nil
        packageProblem = nil
        currentOrderShortID = nil
        if let batch {
            currentOrderShortID = ColdSignTexts.shortID(batch.id)
            qrReturn = ColdQRReturn(orderID: batch.id)
            return
        }
        guard orders.indices.contains(current) else { return }
        do {
            let id = ColdOrderWire.orderID(try ColdOrderWire.package(orders[current]))
            currentOrderShortID = ColdSignTexts.shortID(id)
            qrReturn = ColdQRReturn(orderID: id)
        } catch ColdOrderError.tooLarge {
            packageProblem = .tooLarge
        } catch {
            packageProblem = .failed
        }
    }

    // MARK: Toques

    /// "Encostar" na entrega. Um toque que caiu no meio continua de onde o aparelho parou (PEDIDO-FORMATO 6.1).
    func deliver() {
        guard NFCTapReader.available else { return screen = .problem(.nfcUnavailable) }
        guard ColdOrderWire.formatAvailable else { return screen = .problem(.formatPending) }
        if let packageProblem { return fail(packageProblem) }
        guard let returnKey = qrReturn?.publicKey else { return fail(.failed) }
        let resume = deliveryAttempts > 0
        deliveryAttempts += 1
        let batchPackage = batch?.package
        let order = batchPackage == nil ? orders[current] : nil
        let device = self.device
        run(.signDeliver, sheet: ColdSignTexts.sheetDeliver(step: deliveryStep, of: totalTaps)) { flow in
            if let batchPackage {
                return try await flow.deliver(package: batchPackage, resume: resume, returnKey: returnKey, credentials: ColdServices.credentials,
                                              host: ColdServices.host, expectedDevice: device)
            }
            return try await flow.deliver(order!, resume: resume, returnKey: returnKey, credentials: ColdServices.credentials, host: ColdServices.host,
                                          expectedDevice: device)
        } done: { (delivery: ColdOrderDelivery) in
            switch delivery {
            case .complete:
                self.reader.finish(ColdTexts.sheetMoveAway)
                self.deliveryAttempts = 0
                self.screen = .onDevice
            case .missing:
                self.reader.finish(ColdTexts.sheetMoveAway)
                self.screen = .deliver(step: min(self.deliveryStep + 1, self.deliveryTaps), of: self.deliveryTaps)
            case .busy: self.fail(.busy)
            case .tooLarge: self.fail(.tooLarge)
            case .invalid(let reason):
                if reason == .withPassphrase { return self.fail(.passphraseChanged) }
                self.fail(self.batch == nil ? .failed : .batchRefused)
            }
        }
    }

    /// "Ja assinei no aparelho" ou "Recusei no aparelho": as duas respostas voltam pelo QR do aparelho (QR-VOLTA D.7).
    func signedOnDevice() { startScan() }

    func declinedOnDevice() { startScan() }

    // MARK: Leitura da volta

    /// Abre a leitura: a camera entrega cada texto de QR em `read`. O progresso que ja havia continua (a camera saiu e voltou).
    func startScan() {
        screen = .scan
        scanHint = nil
        let now = ContinuousClock.now
        if scanStartedAt == nil {
            scanStartedAt = Date()
            scanClock = now
        }
        lastNewFrameAt = now
        updateProgress()
        hintTask?.cancel()
        hintTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.checkHint()
            }
        }
    }

    /// Um texto de QR lido pela camera.
    func read(_ text: String) {
        guard screen == .scan, let event = qrReturn?.read(text) else { return }
        let now = ContinuousClock.now
        switch event {
        case .ignored:
            break
        case .otherOrder:
            if scanHint != .otherOrder, lastOwnFrameAt.map({ now - $0 > .seconds(3) }) ?? true { scanHint = .otherOrder }
        case .frame(let isNew):
            lastOwnFrameAt = now
            if isNew { lastNewFrameAt = now }
            if scanHint == .otherOrder || (isNew && scanHint == .notSeeing) { scanHint = nil }
            guard isNew else { return }
            updateProgress()
        case .retrying(let reason):
            // Primeira falha: descartou e recoleta em silencio; o motivo fica no registro.
            scanNotes.append(reason.rawValue)
            updateProgress()
        case .didNotOpen(let reason):
            scanNotes.append(reason.rawValue)
            finishScan(.failed)
            screen = .problem(.codeDidNotOpen)
        case .finished(.signed(let messages)):
            finishScan(.completed, resultBytes: messages.reduce(0) { $0 + $1.payload.count })
            received(messages)
        case .finished(.declined):
            finishScan(.declined)
            screen = .declined
        case .finished(.failed):
            scanNotes.append("erro")
            finishScan(.failed)
            // O lote: o aparelho derrubou um item (ou nao terminou); nada foi assinado.
            fail(batch == nil ? .failed : .batchRefused)
        case .finished(.batch(let bytes)):
            finishScan(.completed, resultBytes: bytes.count)
            receivedBatch(bytes)
        case .invalid:
            scanNotes.append("resposta")
            finishScan(.failed)
            fail(.signatureMismatch)
        }
    }

    /// "Tentar de novo" depois de um codigo que nao abriu: a mesma chave (o aparelho cifrou para ela), a leitura do zero.
    func rescan() {
        qrReturn?.restart()
        startScan()
    }

    /// So escreve o que mudou: a camera entrega dezenas de leituras por segundo, e cada escrita num valor observado redesenha
    /// a tela.
    private func updateProgress() {
        let progress = qrReturn?.progress ?? (received: 0, total: nil)
        if scanReceived != progress.received { scanReceived = progress.received }
        if scanTotal != progress.total { scanTotal = progress.total }
    }

    private func checkHint() {
        guard screen == .scan, let lastNewFrameAt else { return }
        if ContinuousClock.now - lastNewFrameAt >= .seconds(20), scanHint == nil { scanHint = .notSeeing }
    }

    /// A leitura acabou: o registro ganha uma linha (sem bytes de quadro, sem chave), e o relogio dos avisos para.
    private func finishScan(_ outcome: ColdTapOutcome, resultBytes: Int? = nil) {
        hintTask?.cancel()
        hintTask = nil
        guard let startedAt = scanStartedAt, let clock = scanClock else { return }
        let elapsed = ContinuousClock.now - clock
        var record = ColdTapRecord(walletID: walletID, startedAt: startedAt,
                                   duration: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
                                   purpose: .signScan, step: deliveryTaps + 1, outcome: outcome, counters: ColdTapCounters(),
                                   context: summary.context, orderID: currentOrderShortID, returnNotes: scanNotes.isEmpty ? nil : scanNotes)
        if let resultBytes, orders.indices.contains(current) {
            record = record.addingResultCheck(expected: orders[current].expectedResult.bytes, actual: resultBytes)
        }
        scanStartedAt = nil
        scanClock = nil
        lastOwnFrameAt = nil
        scanNotes = []
        Task { try? await ColdServices.tapLog.append(record) }
    }

    /// O que voltou: conferido contra a transacao do app. So entao a transacao assinada sai daqui, e quem transmite e o envio.
    private func received(_ messages: [ColdOrderMessage]) {
        guard let plan else { return fail(.failed) }
        let index = current
        do {
            _ = try ColdOrderCheck.signedTransaction(plan.transactions[index], order: orders[index], result: messages)
        } catch ColdOrderError.expired {
            return fail(.deadlinePassed)
        } catch {
            return fail(.signatureMismatch)
        }
        results.append(messages)
        if current + 1 < orders.count {
            current += 1
            deliveryAttempts = 0
            newReturn()
            screen = .steps
            return
        }
        let signed: [SignedTransaction]
        do {
            signed = try ColdOrderCheck.signedTransactions(plan: plan, orders: orders, results: results)
        } catch ColdOrderError.expired {
            return fail(.deadlinePassed)
        } catch {
            return fail(.signatureMismatch)
        }
        handOver(signed)
    }

    /// As assinaturas conferidas: antes de entregar ao envio, o prazo delas pela hora da rede, quando quem chamou pediu.
    private func handOver(_ signed: [SignedTransaction]) {
        guard let expired else { return onSigned(signed) }
        // Vencida pela hora da rede: nada e anotado como "envio sem resposta", nada e transmitido, e as transacoes assinadas
        // morrem aqui. Na duvida (sem leitura), segue para o envio, que anota antes de transmitir.
        checkingDeadline = true
        deadlineTask = Task { @MainActor in
            let late = await expired(signed)
            self.checkingDeadline = false
            // Cancelado no X enquanto a rede respondia: nada sai.
            guard !Task.isCancelled else { return }
            if late { self.screen = .problem(.deadlinePassed) } else { self.onSigned(signed) }
        }
    }

    /// A volta do lote: cada assinatura recupera a conta (ou confere com a chave dela) sobre o digesto que o app calculou,
    /// todas ou nenhuma (`ColdBatch.signed`, `ColdLedgerBatch.signed`); so entao saem, na ordem do lote, para quem chamou.
    private func receivedBatch(_ bytes: [UInt8]) {
        guard let batch else { return fail(.failed) }
        do {
            handOver(try batch.check(bytes, batch.id))
        } catch ColdOrderError.expired {
            fail(.deadlinePassed)
        } catch ColdBatch.Refusal.declined {
            screen = .declined
        } catch ColdBatch.Refusal.failed {
            fail(.batchRefused)
        } catch {
            fail(.signatureMismatch)
        }
    }

    /// "Assinar uma a uma" depois da recusa do lote.
    func fallBackToOneByOne() {
        reader.fail(ColdTexts.sheetCancelled)
        onBatchRefused?()
    }

    /// Recomeca do toque em que parou: a entrega continua de onde o aparelho parou (PEDIDO-FORMATO 6.1).
    func retry() { deliver() }

    /// "Refazer o pedido": a assinatura nao chegou (o aparelho apagou, ou o codigo sumiu); o mesmo pedido vai de novo, do
    /// primeiro toque, com um par novo: os quadros do QR anterior deixam de valer.
    func redo() {
        if screen == .scan { finishScan(.cancelled) }
        hintTask?.cancel()
        deliveryAttempts = 0
        newReturn()
        screen = .deliver(step: 1, of: deliveryTaps)
    }

    /// Nos passos da troca: o proximo pedido.
    func continueSteps() { screen = .deliver(step: 1, of: deliveryTaps) }

    func cancel() {
        // "Cancelar" sem ler (QR-VOLTA D.7): fica no registro como cancelado.
        if screen == .scan { finishScan(.cancelled) }
        hintTask?.cancel()
        qrReturn = nil
        task?.cancel()
        deadlineTask?.cancel()
        reader.fail(ColdTexts.sheetCancelled)
        onClose()
    }

    // MARK: Por dentro

    private var deliveryStep: Int {
        if case .deliver(let step, _) = screen { return step }
        return 1
    }

    private func run<T: Sendable>(_ purpose: ColdTapPurpose, sheet: String,
                                  _ body: @escaping @Sendable (ColdTapFlow) async throws -> T,
                                  done: @escaping @MainActor (T) -> Void) {
        task?.cancel()
        let flow = ColdTapFlow(purpose: purpose) { [weak self] stage in
            await MainActor.run { self?.stage(stage) }
        }
        self.flow = flow
        reader.begin(flow.transport, alert: sheet) { [weak self] error in self?.sheetFailed(error) }
        let context = summary.context
        let walletID = walletID
        let orderID = currentOrderShortID
        task = Task {
            do {
                let value = try await body(flow)
                await MainActor.run { done(value) }
            } catch is CancellationError {
            } catch {
                await MainActor.run { self.failed(error) }
            }
            let records = await flow.records().map { record -> ColdTapRecord in
                var r = record
                r.walletID = walletID
                r.context = context
                r.orderID = orderID
                return r
            }
            try? await ColdServices.tapLog.append(contentsOf: records)
        }
    }

    private func stage(_ stage: ColdTapStage) {
        if case .interrupted(let error, _) = stage {
            reader.fail(ColdTexts.sheetError(error))
            if error == .cancelled { return }
            screen = .problem(error == .wrongDevice ? .wrongDevice : .movedAway)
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
        case ColdOrderError.formatPending: screen = .problem(.formatPending)
        case ColdOrderError.tooLarge: screen = .problem(.tooLarge)
        case ColdOrderError.signatureMismatch, ColdOrderError.transactionMismatch, ColdOrderError.malformedResult,
             ColdOrderError.unexpectedResult:
            screen = .problem(.signatureMismatch)
        case ColdNFCError.unavailable: screen = .problem(.nfcUnavailable)
        case ColdNFCError.readerBusy: screen = .problem(.nfcBusy)
        case ColdNFCError.wrongDevice, ColdError.wrongDevice, ColdError.notPaired: screen = .problem(.wrongDevice)
        case ColdNFCError.movedAway, ColdNFCError.sessionTimedOut, ColdNFCError.noResponse: screen = .problem(.movedAway)
        case ColdError.device(let failure) where failure.isActionCancelled: screen = .declined
        case ColdError.transport(.deviceLocked): screen = .problem(.locked)
        default: screen = .problem(.failed)
        }
    }

    private func fail(_ problem: Problem) {
        reader.fail(ColdTexts.sheetFailed)
        screen = .problem(problem)
    }
}

enum ColdSignTexts {
    static func sheetDeliver(step: Int, of total: Int) -> String {
        String(localized: "Toque \(step) de \(total). Encoste para entregar o pedido.")
    }


    /// As pontas do `pedido_id`, como o registro mostra ("9f3a…c21e").
    static func shortID(_ id: [UInt8]) -> String {
        let hex = Hex.encode(id)
        return String(hex.prefix(4)) + "…" + String(hex.suffix(4))
    }
}
/// O que a espera da fria mostra numa troca, numa ordem limite e num cancelamento (o mesmo `ColdSignFlow` do envio): o que
/// sai, para onde vai a ultima transacao do plano e a taxa maxima da rede, e o nome de cada pedido quando sao varios
/// (a autorizacao, o embrulho do nativo, a troca ou a ordem).
enum ColdTradeSummary {
    static func summary(plan: SigningPlan, orders: [ColdOrder], assets: (sell: Asset?, buy: Asset?), passphrase: Bool) -> ColdSignModel.Summary {
        let chain = plan.chain
        let sold = plan.review.outgoing?.amount ?? 0
        let amount: String
        if let sell = assets.sell {
            amount = Fmt.crypto(sold, decimals: sell.decimals, symbol: sell.symbol, style: .full)
        } else {
            amount = Fmt.crypto(sold, decimals: chain.nativeDecimals, symbol: chain.nativeSymbol, style: .full)
        }
        // A taxa maxima de todas as transacoes do plano; a ordem e o cancelamento fora da cadeia nao tem. No XRP Ledger e na
        // Stellar, a taxa gravada em cada transacao, a mesma que o aparelho mostra.
        let ledgerFees = orders.filter { $0.family == .xrp || $0.family == .stellar }.compactMap(\.display.fee).reduce(BigUInt(), +)
        let fees = plan.transactions.compactMap { ($0 as? EVMTransaction)?.maxExecutionCost }.reduce(BigUInt(), +) + ledgerFees
        let fee = fees.isZero ? String(localized: "Sem taxa de rede") : Fmt.crypto(fees, decimals: chain.nativeDecimals, symbol: chain.nativeSymbol, style: .full)
        let destination: String
        if let last = plan.transactions.last as? EVMTransaction {
            destination = last.to.checksummed
        } else {
            destination = orders.last?.display.destination ?? ""
        }
        return ColdSignModel.Summary(title: plan.review.title, amount: amount, destination: destination, fee: fee, network: chain.name,
                                     parts: 1, hasPassphrase: passphrase, riskMarked: false, context: plan.review.title)
    }

    /// O nome de cada pedido, na ordem do plano.
    static func stepTitles(plan: SigningPlan, assets: (sell: Asset?, buy: Asset?)) -> [String] {
        plan.transactions.map { transaction in
            switch transaction {
            case let evm as EVMTransaction:
                let selector = Array(evm.data.prefix(4))
                if selector == [0x09, 0x5E, 0xA7, 0xB3] {
                    return String(localized: "Autorização de \(assets.sell?.symbol ?? String(localized: "token"))")
                }
                if selector == [0xD0, 0xE3, 0x0D, 0xB0], evm.data.count == 4 {
                    return String(localized: "Embrulhar \(plan.chain.nativeSymbol)")
                }
                if selector == [0x15, 0x33, 0x7B, 0xC0] { return String(localized: "Cancelar a ordem na cadeia") }
                if selector == [0x87, 0x51, 0x7C, 0x45] { return String(localized: "Permissão do Permit2 ao router") }
                return plan.review.title
            case let message as EIP712ValidatedMessage:
                return message.typedData.primaryType == "OrderCancellations" ? String(localized: "Cancelar a ordem na CoW")
                    : String(localized: "Assinar a ordem na CoW")
            case let xrp as XRPLTransaction:
                // A linha de confianca antes da oferta que compra o token: o primeiro dos dois pedidos.
                if case .trustSet(let trust) = xrp.body {
                    return String(localized: "Aceitar \(assets.buy?.symbol ?? trust.limit.currency.displayCode)")
                }
                return plan.review.title
            default:
                return plan.review.title
            }
        }
    }
}
