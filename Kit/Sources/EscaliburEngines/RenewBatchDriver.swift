import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

// O condutor do "Renovar todas" em lote na carteira quente (pedido do dono, 14/12/2026), o mesmo no iOS e no Android. Nao
// tem tela: a tela mostra cada fase e chama o passo seguinte. O estado mora nos registros da troca (`LimitRenewal`), gravados
// pelo app (`RenewBatchDependencies.update`); o condutor nao guarda nada que a retomada precise. A ordem, por rede:
//
// 1. `RenewBatchPlanner.plan` (puro).
// 2. `prepareCancel` monta os cancelamentos (as transacoes `cancelOrders` da 1inch, nonces seguidos, e as mensagens
//    `OrderCancellations` da CoW) e junta tudo numa confirmacao so (`SigningPlan.cancellationBatch`).
// 3. `executeCancel`: assina; grava TODOS os registros da troca numa gravacao so, ja com a transacao e a base de cada
//    cancelamento da 1inch tiradas das ASSINADAS e com a marca do fora da cadeia da CoW (a gravacao falhou: nada sai); anota os
//    nonces; transmite as da 1inch na ordem dos nonces e espera o recibo; envia a da CoW e anota a hora do aceite.
// 4. `poll`: a prova de cada registro (`CancellationWait.replacementState`), de 15 em 15 segundos, pela tela.
// 5. `prepareCreates` / `executeCreates`: ate `chunkSize` ordens novas por confirmacao, so de registros provados AGORA; as
//    tentativas vao ao registro numa gravacao so ANTES de qualquer envio; o envio segue `RenewBatchSender`.
//
// Nenhuma ordem nova sai sem a prova da antiga: `prepareCreates` le a prova de novo, `RenewCreate.request` exige a referencia
// do cancelamento, e o motor le a prova outra vez ao montar.
//
// As correcoes de 14/12/2026 (a suite de modelo, `RenewBatchModelTests`), cada uma uma regra daqui:
// A. Linha nas duas (o par): a mensagem da CoW dela so sai com a transacao `cancelOrders` que cobre a ordem da 1inch dela
//    CONFIRMADA (`.confirmed`; nunca pendente, incerta ou passada do prazo do recibo). As mensagens desses pares vao em blocos
//    proprios (`RenewBatchPlanner`); o bloco sem a 1inch confirmada nao sai (os UIDs vao a `cowNotSent`), e `prepareCoWCancel`
//    le o recibo de novo antes de aceitar o UID de um par. A 1inch do par que falhou (ou nem saiu): o registro sai, e nada da
//    linha foi cancelado.
// B. Transmissao da 1inch sem resposta certa: os blocos seguintes NAO sao transmitidos (o nonce deles ficaria a frente de um
//    possivel buraco). As linhas deles saem (registro fora, antigas intocadas, "nao enviado"); as do bloco incerto ficam (a
//    prova decide), e pela regra A a CoW delas espera.
// C. Par com a 1inch ja cancelada e a CoW que recusa (ou que a API mostra aberta passada a folga): a API e lida; cancelada, vale
//    como aceita; aberta de verdade, o registro vira o de "a CoW fica, a 1inch e refeita como gemea dela"
//    (`LimitReplacements.convertingToOneInchTwin`), e o aviso diz isso.
// D. A folga de "a CoW ainda mostra aberta" conta do envio (`cowCancelSentAt`, gravado antes de cada envio), ou da primeira
//    leitura aberta (`cowOpenSeenAt`) de quem nunca enviou; e so sai com duas leituras abertas, 15 s uma da outra, as duas
//    passada a folga.
// E. A hora do aceite so com a hora da rede (a maior entre ela e o relogio); sem ela, nada e anotado e a espera tenta depois.
// F. A marca sem hora segue a mesma idade do registro (`replacementReadyLifetime`, 24 h): passada, sai com o aviso de que nao
//    deu para provar (confira a lista de ordens abertas). Sem resposta antes disso, espera (build 27, 17/12/2026: a
//    desistencia de 3 h saiu).
// G. O reenvio de uma ordem nova ja tentada (incerta, 429, ou de outra rodada) so com a presenca "nao existe" em duas leituras
//    espacadas de 15 s, e 60 s depois da tentativa gravada (`attemptedAt`); "existe" conta como enviada, sem resposta para.
// H. A gemea sem antiga (`extras`: o livro que a linha nao tinha) nao tem registro nem tentativa gravada: o lote NUNCA a
//    manda de novo depois de assinada. A incerta (ou a que nao foi tentada depois de uma incerta) vai ao resumo com o aviso
//    (`extraNotResent`); so volta para a montagem a que nada saiu (o plano venceu antes de assinar, o dono desistiu na
//    confirmacao), `extrasToRetry`. O dono pode criar essa gemea depois pelo detalhe da ordem ("Criar tambem na ..."), cuja
//    conferencia do motor le os dois livros.
// I. Cada aviso diz o que aconteceu de verdade: "continua como estava" so quando nada da linha foi cancelado.

/// O que o app fez com a confirmacao (PIN, biometria, frase): o assinado, ou nada.
public enum RenewSignResult: Sendable {
    case signed([SignedTransaction])
    /// O dono desistiu na confirmacao: nada foi assinado.
    case cancelled
    case failed(String)
}

/// O que o condutor pede ao app. Iguais no iOS e no Android.
public struct RenewBatchDependencies: Sendable {
    /// Le a lista INTEIRA dos registros (`limitRenewals` da carteira aberta), como esta gravada agora.
    public var load: @Sendable () async -> [LimitRenewal]
    /// Grava numa gravacao so: le a lista atual, aplica `transform` e grava o resultado inteiro, atomico. Lanca quando nao
    /// gravou (aparelho travado, disco), e entao NADA mudou, nem na memoria. Os registros que o `transform` tira com motivo
    /// estao em `RenewDropNotes.current`, lido nesta mesma tarefa (sem `Task.detached` nem fila de despacho antes da leitura);
    /// o app grava o aviso persistente de cada antiga de fato tirada no MESMO `persist`.
    public var update: @Sendable (_ transform: @Sendable ([LimitRenewal]) -> [LimitRenewal]) async throws -> Void
    /// Pede a confirmacao do dono e assina o plano inteiro (no iOS, `PassphraseGate.sign`). Um plano, uma confirmacao.
    public var sign: @Sendable (SigningPlan) async -> RenewSignResult
    /// Anota na fila local de nonces da conta as transacoes deste plano assinado, ANTES de transmitir (no iOS,
    /// `NonceQueue.record`). Lanca: nada e transmitido.
    public var recordNonces: @Sendable (SigningPlan, [SignedTransaction]) async throws -> Void
    /// A fila local de nonces da conta nesta rede agora (`PendingNonceQueue`), ou nil.
    public var nonceQueue: @Sendable (_ chainID: String) async -> PendingNonceQueue?
    /// Os cancelamentos que sairam (por rede), para o que o fluxo de uma ordem ja faz: `OpenOrdersBook.markCancelling` de cada
    /// antiga, `DualLimitTwinStore.noteOneInchCancel` de cada referencia da 1inch e `noteCoWCancel` de cada aceite da CoW.
    public var afterCancelled: @Sendable (RenewCancelSent) async -> Void
    /// Logo antes de enviar uma ordem nova ja assinada (no iOS, `DualLimitTwinStore.addSigning` com `oneInchSigning`). Nunca
    /// impede o envio: a gravacao recusada fica na memoria do app, como no fluxo de uma ordem. Pentest de 15/12/2026, B8: grava
    /// `OneInchSigning.markedUnsent`; a marca de enviado vem da trava da rede (`EngineRenewBatchNetwork.oneInchGate`).
    public var beforeCreate: @Sendable (RenewPlannedCreate, [SignedTransaction]) async -> Void
    /// Uma ordem nova saiu, e o registro dela ja saiu da lista (`LimitReplacements.finishing`, feito pelo condutor): o app faz o
    /// resto do fluxo de uma ordem (registrar "refazer quando vencer" se a antiga tinha, esquecer a renovacao da antiga,
    /// acompanhar as gemeas e o vigia `LimitOrderWatch`, tirar o lembrete "Falta criar a ordem nova" se nao sobrou troca).
    public var afterCreated: @Sendable (RenewCreated) async -> Void
    public var now: @Sendable () -> Date
    public var sleep: @Sendable (Duration) async -> Void
    /// O envio das ordens novas andou: quantas ja tiveram resposta (enviada ou recusada), de quantas. So para a tela.
    public var progress: @Sendable (_ done: Int, _ total: Int) async -> Void = { _, _ in }
    /// Pentest de 15/12/2026, N1: os registros das antigas acabaram de ser gravados (antes de qualquer envio): a lista de ordens
    /// marca cada antiga (e a irma) como "cancelando" JA, e o Editar, o Renovar e o Cancelar delas somem (no iOS,
    /// `OpenOrdersBook.markCancelling`). `released`: as antigas cujo registro saiu sem nada cancelado (a marca sai).
    public var afterSaved: @Sendable (_ chainID: String, _ marked: [String], _ released: [String]) async -> Void = { _, _, _ in }
    /// Pentest de 15/12/2026, N3: a epoca da sessao destravada (no iOS, `AppSession.lockEpoch`; no Android, `Sessao.epocaAtual`),
    /// ou nil travada. Lida ao assinar e de novo antes de cada envio: mudou (o app travou e destravou no meio), o que sobra
    /// assinado nao sai.
    public var sessionEpoch: @Sendable () async -> Int? = { 0 }
    /// Pentest de 15/12/2026, N4: as transacoes deste plano assinado que NUNCA foram transmitidas saem da fila local de nonces
    /// (no iOS, `NonceQueue.forget`; no Android, `FilaDeNonces.esquecer`), para o nonce delas nao segurar a fila.
    public var releaseNonces: @Sendable (SigningPlan, [SignedTransaction]) async -> Void = { _, _ in }
    /// 16/12/2026 (o lote de todas as redes): assina VARIOS planos (um por rede, ou um bloco de ordens novas por rede) numa
    /// confirmacao so: uma passphrase e um rosto ou PIN, a chave aberta uma vez, e cada plano assinado pelo assinador de sempre
    /// (`Signer.sign`, a conferencia da passphrase e o vencimento de cada um). O plano ja vencido quando a chave abre nao e
    /// assinado (fica fora do resultado). nil: o app nao tem isto, e o condutor pede uma confirmacao por plano (`sign`).
    public var signAll: (@Sendable ([SigningPlan]) async -> RenewSignAllResult)? = nil
    /// 16/12/2026: o andamento do cancelamento de cada rede, so para a tela (assinando, gravando, a transacao da 1inch k de n,
    /// esperando o bloco, a mensagem da CoW, pronto).
    public var cancelProgress: @Sendable (RenewCancelProgress) async -> Void = { _ in }
    /// 16/12/2026: o mesmo `progress` das ordens novas, com a rede (o envio de varias redes corre ao mesmo tempo).
    public var createProgress: @Sendable (_ chainID: String, _ done: Int, _ total: Int) async -> Void = { _, _, _ in }
    /// Auditoria 2 de 17/12/2026, item 2: a rede esta esperando (`.oneInchRateLimited`: a 1inch respondeu 429, a chave esgotada
    /// por outros usuarios; as linhas ficam "enviando", nada sai de novo sem a presenca lida) ou voltou a andar (nil). So para a
    /// tela: "A 1inch está limitando as chamadas agora..." (`RenewWaitReason.text`).
    public var waiting: @Sendable (_ chainID: String, _ reason: RenewWaitReason?) async -> Void = { _, _ in }

    public init(load: @escaping @Sendable () async -> [LimitRenewal],
                update: @escaping @Sendable (@Sendable ([LimitRenewal]) -> [LimitRenewal]) async throws -> Void,
                sign: @escaping @Sendable (SigningPlan) async -> RenewSignResult,
                recordNonces: @escaping @Sendable (SigningPlan, [SignedTransaction]) async throws -> Void,
                nonceQueue: @escaping @Sendable (String) async -> PendingNonceQueue?,
                afterCancelled: @escaping @Sendable (RenewCancelSent) async -> Void = { _ in },
                beforeCreate: @escaping @Sendable (RenewPlannedCreate, [SignedTransaction]) async -> Void = { _, _ in },
                afterCreated: @escaping @Sendable (RenewCreated) async -> Void = { _ in },
                now: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.load = load
        self.update = update
        self.sign = sign
        self.recordNonces = recordNonces
        self.nonceQueue = nonceQueue
        self.afterCancelled = afterCancelled
        self.beforeCreate = beforeCreate
        self.afterCreated = afterCreated
        self.now = now
        self.sleep = sleep
    }
}

/// Uma rede do lote, como o condutor a ve: so leitura e envio, nada de tela. `EngineRenewBatchNetwork` e a de verdade (o motor
/// da rede); os testes usam uma falsa.
public protocol RenewBatchNetwork: Sendable {
    var chain: Chain { get }
    var account: DerivedAccount { get }
    func planOneInchCancel(_ orders: [OpenOrder], walletID: UUID, nonceQueue: PendingNonceQueue?) async throws -> SigningPlan
    /// A transacao e a base de cada ordem do cancelamento da 1inch ja assinado (`TradeEngine.oneInchCancelReferences`).
    func oneInchCancelReferences(plan: SigningPlan, signed: [SignedTransaction]) async -> [OneInchCancelReference]
    /// Build 27 (17/12/2026): o cancelamento da 1inch montado (`planOneInchCancel`) tem a base da prova? Lido antes de
    /// qualquer assinatura (`TradeEngine.oneInchCancelBaseKnown`).
    func oneInchCancelBaseKnown(_ plan: SigningPlan) async -> Bool
    func planCoWCancel(uids: [String], walletID: UUID) async throws -> SigningPlan
    func submitCoWCancel(_ signed: [SignedTransaction], plan: SigningPlan) async -> CoWOffchainCancelOutcome
    /// Transmite um plano assinado (o cancelamento da 1inch, ou uma ordem nova): `TradeEngine.submit`. Pentest de 15/12/2026,
    /// F2: `stillSameSession` (a sessao da assinatura) vai ate o envio a 1inch, conferido depois da vez dela e antes do POST.
    func submit(_ signed: [SignedTransaction], plan: SigningPlan, stillSameSession: @escaping @Sendable () async -> Bool) async throws -> TradeSubmission
    /// O recibo de uma transacao; nil sem resposta.
    func transactionStatus(_ id: String) async -> TransferStatus?
    /// O estado da ordem da CoW pela API (`orderProgress`); nil sem resposta.
    func cowOrderState(uid: String) async -> OrderProgress.State?
    /// A hora da rede para anotar o aceite do cancelamento fora da cadeia (`TradeEngine.acceptanceChainTime`, o maior das duas
    /// fontes que concordam, pentest de 15/12/2026, A12); nil sem resposta.
    func chainTime() async -> Date?
    /// A prova do cancelamento da antiga deste registro (`CancellationWait.replacementState`, com os registros da 1inch e das
    /// gemeas desta rede).
    func replacementState(_ record: LimitRenewal, now: Date) async -> LimitReplacementState
    /// A referencia do cancelamento da 1inch da antiga (`CancellationWait.resolvedOneInchCancel`).
    func oneInchCancel(for replacement: LimitRenewal.Replacement) async -> OneInchCancelReference?
    func planCreates(_ network: RenewBatchNetworkPlan, walletID: UUID, cowCancels: [String: CoWCancelReference],
                     oneInchCancels: [String: OneInchCancelReference], nonceQueue: PendingNonceQueue?) async -> RenewCreatePlans
    /// O saldo nativo da conta; nil sem resposta (e nada e montado).
    func nativeBalance() async -> BigUInt?
    /// A taxa L1 maxima por transacao nas redes OP; zero nas outras.
    var l1PerTransaction: BigUInt { get }
    func presence(ids: [String]) async -> OrderPresence
    /// O ativo pelo id (`Asset.id`), dos que a carteira resolve; nil: a ordem nova nao e montada.
    func asset(id: String) -> Asset?
    /// Auditoria de 17/12/2026, H2: estende a vida dos planos montados do bloco ate `until` (o envio em ritmo pode passar dos
    /// 10 minutos da montagem). Padrao: nada.
    func keepPending(_ plans: [SigningPlan], until: Date) async
    /// Auditoria 2 de 17/12/2026, item 1: le e guarda antes do toque os termos da taxa da 1inch destas linhas (no guardado da
    /// tarefa, `OneInchFeeCache.current`). So leitura. Padrao: nada.
    func warmOneInchFees(_ creates: [RenewCreate]) async -> RenewFeeWarmth
}

extension RenewBatchNetwork {
    public func keepPending(_ plans: [SigningPlan], until: Date) async {}
    public func warmOneInchFees(_ creates: [RenewCreate]) async -> RenewFeeWarmth { RenewFeeWarmth() }
}

/// A rede de verdade: o motor de troca dela. Os registros da 1inch e das gemeas, o recibo e o saldo vem do app.
public struct EngineRenewBatchNetwork: RenewBatchNetwork {
    public let engine: any TradeEngine
    public let chain: Chain
    public let account: DerivedAccount
    public let l1PerTransaction: BigUInt
    let oneInchRecords: @Sendable () async -> [OneInchOrderRecord]
    let twins: @Sendable () async -> [DualLimitTwin]
    let status: @Sendable (String) async -> TransferStatus?
    let balance: @Sendable () async -> BigUInt?
    let assets: @Sendable (String) -> Asset?
    let backgroundWatch: Bool
    let beforeOneInch: @Sendable () async -> Void
    let oneInchGate: @Sendable (SigningPlan, [SignedTransaction]) async -> Bool
    let oneInchNotSent: @Sendable (SigningPlan, [SignedTransaction]) async -> Void

    /// Pentest de 15/12/2026, B8: `oneInchGate` e a trava do fluxo de uma ordem (`TradeEngine.submit(_:plan:oneInchGate:...)`):
    /// o app grava o registro da 1inch como enviado logo antes do POST e devolve se gravou; falso, a ordem NAO vai a 1inch.
    /// `oneInchNotSent` roda quando a parte da 1inch nao saiu do aparelho (`oneInchLeftDevice` falso): o app tira o registro
    /// gravado antes como nao enviado (`beforeCreate` grava `OneInchSigning.markedUnsent`).
    public init(engine: any TradeEngine, chain: Chain, account: DerivedAccount, l1PerTransaction: BigUInt = 0,
                oneInchRecords: @escaping @Sendable () async -> [OneInchOrderRecord],
                twins: @escaping @Sendable () async -> [DualLimitTwin],
                status: @escaping @Sendable (String) async -> TransferStatus?,
                balance: @escaping @Sendable () async -> BigUInt?,
                assets: @escaping @Sendable (String) -> Asset?, backgroundWatch: Bool = true,
                beforeOneInch: @escaping @Sendable () async -> Void = {},
                oneInchGate: @escaping @Sendable (SigningPlan, [SignedTransaction]) async -> Bool = { _, _ in true },
                oneInchNotSent: @escaping @Sendable (SigningPlan, [SignedTransaction]) async -> Void = { _, _ in }) {
        self.beforeOneInch = beforeOneInch
        self.oneInchGate = oneInchGate
        self.oneInchNotSent = oneInchNotSent
        self.engine = engine
        self.chain = chain
        self.account = account
        self.l1PerTransaction = l1PerTransaction
        self.oneInchRecords = oneInchRecords
        self.twins = twins
        self.status = status
        self.balance = balance
        self.assets = assets
        self.backgroundWatch = backgroundWatch
    }

    public func planOneInchCancel(_ orders: [OpenOrder], walletID: UUID, nonceQueue: PendingNonceQueue?) async throws -> SigningPlan {
        try await engine.planOneInchCancellation(orders, walletID: walletID, account: account, nonceQueue: nonceQueue)
    }
    public func oneInchCancelReferences(plan: SigningPlan, signed: [SignedTransaction]) async -> [OneInchCancelReference] {
        await engine.oneInchCancelReferences(plan: plan, signed: signed)
    }
    public func oneInchCancelBaseKnown(_ plan: SigningPlan) async -> Bool {
        await engine.oneInchCancelBaseKnown(plan: plan)
    }
    public func planCoWCancel(uids: [String], walletID: UUID) async throws -> SigningPlan {
        try await engine.planCoWOffchainCancellation(walletID: walletID, account: account, uids: uids)
    }
    public func submitCoWCancel(_ signed: [SignedTransaction], plan: SigningPlan) async -> CoWOffchainCancelOutcome {
        await engine.submitCoWOffchainCancellation(signed, plan: plan)
    }
    public func submit(_ signed: [SignedTransaction], plan: SigningPlan,
                       stillSameSession: @escaping @Sendable () async -> Bool) async throws -> TradeSubmission {
        let beforeOneInch = beforeOneInch, gate = oneInchGate
        do {
            let submission = try await engine.submit(signed, plan: plan, oneInchGate: {
                await beforeOneInch()
                return await gate(plan, signed)
            }, stillSameSession: stillSameSession, progress: { _ in }, stop: nil)
            if !(await engine.oneInchLeftDevice(plan: plan)) { await oneInchNotSent(plan, signed) }
            return submission
        } catch {
            if !(await engine.oneInchLeftDevice(plan: plan)) { await oneInchNotSent(plan, signed) }
            throw error
        }
    }
    public func transactionStatus(_ id: String) async -> TransferStatus? { await status(id) }
    public func cowOrderState(uid: String) async -> OrderProgress.State? {
        try? await engine.orderProgress(id: uid, account: account).state
    }
    public func chainTime() async -> Date? { await engine.acceptanceChainTime() }
    public func replacementState(_ record: LimitRenewal, now: Date) async -> LimitReplacementState {
        await CancellationWait.replacementState(record, engine: engine, account: account, chain: chain, now: now,
                                                oneInchRecords: await oneInchRecords(), twins: await twins(), transactionStatus: status)
    }
    public func oneInchCancel(for replacement: LimitRenewal.Replacement) async -> OneInchCancelReference? {
        CancellationWait.resolvedOneInchCancel(replacement, records: await oneInchRecords(), twins: await twins())
    }
    public func planCreates(_ network: RenewBatchNetworkPlan, walletID: UUID, cowCancels: [String: CoWCancelReference],
                            oneInchCancels: [String: OneInchCancelReference], nonceQueue: PendingNonceQueue?) async -> RenewCreatePlans {
        await RenewBatchComposer.planCreates(network, engine: engine, walletID: walletID, cowCancels: cowCancels,
                                             oneInchCancels: oneInchCancels, nonceQueue: nonceQueue,
                                             oneInchRecords: await oneInchRecords(), backgroundWatch: backgroundWatch)
    }
    public func nativeBalance() async -> BigUInt? { await balance() }
    public func presence(ids: [String]) async -> OrderPresence {
        await engine.orderPresence(ids: ids, account: account, oneInchRecords: await oneInchRecords())
    }
    public func keepPending(_ plans: [SigningPlan], until: Date) async {
        await engine.keepPendingPlans(plans.map(\.id), until: until)
    }
    public func warmOneInchFees(_ creates: [RenewCreate]) async -> RenewFeeWarmth {
        await engine.warmOneInchFees(creates)
    }
    public func asset(id: String) -> Asset? { assets(id) }
}

// MARK: Fase do cancelamento

/// Um cancelamento dentro da confirmacao da rede: um `cancelOrders` da 1inch ou um `OrderCancellations` da CoW.
public struct RenewCancelPart: Sendable {
    public let venue: LimitOrderVenue
    public let orders: [OpenOrder]
    public let plan: SigningPlan
}

/// Os cancelamentos de uma rede, montados e prontos para a confirmacao.
public struct RenewCancelPrep: Sendable {
    public let network: RenewBatchNetworkPlan
    /// Na ordem de envio: os da 1inch (nonces seguidos), depois os da CoW.
    public let parts: [RenewCancelPart]
    /// O plano que o dono confirma (uma confirmacao so): `parts` juntos.
    public let combined: SigningPlan
    /// Gravar os registros da troca (`network.records`) antes de enviar. false: a segunda tentativa so da CoW, com os registros
    /// ja gravados.
    public let savesRecords: Bool
    /// Na segunda tentativa so da CoW: os UIDs pedidos que ficaram de fora, com o motivo (a linha nas duas cuja 1inch ainda nao
    /// confirmou na rede, correcao A).
    public var refused: [String: String] = [:]

    public var oneInchCount: Int { parts.filter { $0.venue == .oneInch }.reduce(0) { $0 + $1.orders.count } }
    public var cowCount: Int { parts.filter { $0.venue == .cow }.reduce(0) { $0 + $1.orders.count } }
    /// A taxa maxima das transacoes da 1inch (a da CoW nao custa nada).
    public var oneInchFee: BigUInt {
        parts.flatMap { $0.plan.transactions.compactMap { $0 as? EVMTransaction } }.reduce(BigUInt()) { $0 + $1.maxExecutionCost }
    }
}

/// O que saiu no cancelamento de uma rede (para `RenewBatchDependencies.afterCancelled`).
public struct RenewCancelSent: Sendable, Equatable {
    public let chainID: String
    /// As antigas canceladas (ou cujo cancelamento saiu), para `markCancelling`.
    public var orderIDs: [String] = []
    public var oneInch: [OneInchCancelReference] = []
    public var cowOffchain: [CoWCancelReference] = []
}

public enum RenewCancelResult: Sendable, Equatable {
    /// O plano venceu (60 s) antes da confirmacao: a tela monta de novo e mostra a revisao outra vez. Nada saiu.
    case expired
    /// O dono desistiu na confirmacao (nil), ou a assinatura falhou. Nada saiu e nada foi gravado.
    case notSigned(String?)
    /// A gravacao dos registros (ou da fila de nonces) falhou: nada saiu.
    case notSaved(String)
    case sent(RenewCancelReport)
}

public struct RenewCancelReport: Sendable, Equatable {
    /// As linhas que sairam do lote (o id da antiga do registro, minusculo -> o aviso): o registro saiu, e o aviso diz o que
    /// aconteceu com as antigas (nada cancelado e "continua como estava"; ou a da CoW executou ou venceu).
    public var dropped: [String: String] = [:]
    /// Os UIDs da CoW cujo envio nao teve resposta certa: o registro fica, e so a API dizendo "cancelada" anota a hora.
    public var cowUncertain: [String] = []
    /// Os UIDs da CoW que nao foram enviados (a linha nas duas com a 1inch ainda sem recibo confirmado; ou um UID do mesmo
    /// bloco saiu do lote depois de a mensagem ser assinada, e a mensagem nao pode perder UIDs; ou a gravacao da hora do envio
    /// falhou): precisam de outra confirmacao (`prepareCoWCancel`), ou a espera decide.
    public var cowNotSent: [String] = []
    /// As transacoes da 1inch ainda sem recibo no prazo, ou cuja transmissao ficou sem resposta certa: a prova decide.
    public var oneInchPending: [String] = []
    /// Correcao C: as linhas nas duas cuja 1inch foi cancelada e cuja CoW continua aberta (a CoW recusou): o registro virou o
    /// da gemea na 1inch (o UID da CoW -> a antiga nova do registro, o hash da 1inch). O aviso e `RenewBatchDriver.keptCoW`.
    public var converted: [String: String] = [:]
    /// Pentest de 15/12/2026, N4: as antigas cujo registro devia sair (as de `dropped`) e cuja retirada NAO foi gravada (o app
    /// travou, o disco recusou). A tela pede a conferencia das trocas de novo (`refreshReplacements`, `atualizarTrocas`), que
    /// decide pela prova e pela marca de nunca transmitido (`Replacement.cancelBroadcast`).
    public var dropPending: [String] = []
    /// Pentest de 15/12/2026, N3: o app travou depois da assinatura, e o que sobrava assinado nao saiu (o aviso de cada linha
    /// esta em `dropped`, ou os UIDs da CoW em `cowNotSent`).
    public var locked = false
}

// MARK: Fase da espera

public struct RenewWaitStatus: Sendable, Equatable {
    public var ready: [String] = []
    public var waiting: [String] = []
    /// O registro saiu, com o aviso (a antiga executou antes, o cancelamento falhou, a prova nunca saiu, a CoW nao cancelou).
    public var gone: [String: String] = [:]
    /// Os UIDs da CoW marcados para o fora da cadeia que a API ainda mostra abertos (nao enviados, ou a resposta nao veio):
    /// a tela pode oferecer "Cancelar na CoW" de novo; passado `offchainMarkerGrace` (duas leituras), o registro sai, ou o do
    /// par vira o da gemea na 1inch. O UID de um par so entra aqui com a 1inch dele confirmada (correcao A).
    public var cowStillOpen: [String] = []
    /// Correcao C: as linhas nas duas que viraram "a CoW fica, a 1inch e refeita como gemea dela" nesta passada (o UID da CoW
    /// -> a antiga nova do registro, o hash da 1inch, que ja esta em `waiting`). A tela troca o id e mostra `keptCoW`.
    public var converted: [String: String] = [:]
    /// Pentest de 15/12/2026, N4: as de `gone` cuja retirada nao foi gravada (a conferencia seguinte tenta de novo).
    public var dropPending: [String] = []
    public init() {}
}

// MARK: Fase da criacao

public struct RenewCreatePrep: Sendable {
    public let chainID: String
    /// As ordens novas montadas desta vez (ate `RenewBatchDriver.chunkSize`).
    public let plans: RenewCreatePlans
    /// O que o dono confirma: os planos juntos (`SigningPlan.limitOrderBatch`). nil: nada montado.
    public let combined: SigningPlan?
    /// O que fica para a proxima confirmacao (os registros, pelo id da antiga, e as ordens sem antiga).
    public let remaining: [String]
    public let remainingExtras: [RenewCreate]
    /// As que nao entraram (prova ausente agora, ou recusa antes de montar), com o motivo.
    public let excluded: [RenewRefusedCreate]
    /// Pentest de 15/12/2026, F3: as ordens novas (o `rowID`, minusculo) de um registro de antes da A3 que saem na CoW separadas
    /// da 1inch que fica aberta (`RenewBatchDriver.unpairs`): a revisao mostra `unpairsBeforeSigning` nelas e pede a marca de
    /// "as duas podem executar" antes de assinar.
    public var unpaired: Set<String> = []
    /// Bug hunt H7 (17/12/2026): os registros (pelo id da antiga) cuja prova a montagem nao leu pronta AGORA (a rede atrasou,
    /// nao respondeu, ou o cancelamento ainda nao e definitivo). Nao sao recusa: voltam para a espera das provas e entram assim
    /// que a rede confirmar (antes iam para `excluded` com `noProofYet`, e a ordem ja provada saia do lote por uma leitura).
    public var waiting: [String] = []
    /// Auditoria 2 de 17/12/2026, item 2: por que linhas desta rede ficaram para a confirmacao seguinte (`remaining` /
    /// `remainingExtras`) sem recusa. `.oneInchRateLimited`: "A 1inch está limitando as chamadas agora..." (`text`). nil: nada.
    public var waitReason: RenewWaitReason? { plans.rateLimited ? .oneInchRateLimited : nil }
    /// Re-auditoria de 16/12/2026, N4: o que a revisao MOSTROU deste bloco (`markShown`), guardado no proprio bloco e levado
    /// pelas remontagens (`refreshCreatesAll`, `carryingShown`). A comparacao (`changedSinceShown`) e sempre contra ele, e ele
    /// so muda quando a revisao e mostrada de novo: o teto de 25% do custo nunca sobe a cada toque.
    public internal(set) var shown: RenewReviewShown?

    /// A revisao mostrou este bloco agora. `pending`: as linhas que ela mostrava esperando a prova (sem plano ainda).
    public mutating func markShown(pending: [RenewCreate] = []) {
        shown = RenewReviewShown(facts: RenewBatchDriver.reviewFacts(self),
                                 pending: Dictionary(pending.map { ($0.rowID.lowercased(), RenewBatchDriver.identityFact($0)) },
                                                     uniquingKeysWith: { first, _ in first }))
    }

    /// O bloco remontado difere do que a revisao mostrou (ou ela nunca o mostrou): a tela mostra a revisao de novo.
    public var changedSinceShown: Bool {
        guard let shown else { return true }
        return RenewBatchDriver.reviewDiffers(self, shown: shown.facts, pendingShown: shown.pending)
    }
    /// O que o dono marca antes de assinar (a ordem nas duas: as duas podem executar; F3: e a ordem nova separada da 1inch que
    /// fica). A tela pede a marca.
    public var acknowledgements: [String] {
        var seen: [String] = []
        for text in plans.planned.compactMap(\.plan.review.acknowledgement) where !seen.contains(text) { seen.append(text) }
        for item in plans.planned where unpaired.contains(item.create.rowID.lowercased()) {
            let text = RenewBatchDriver.unpairedAcknowledgement(item.create)
            if !seen.contains(text) { seen.append(text) }
        }
        return seen
    }
}

public struct RenewCreated: Sendable {
    public let create: RenewCreate
    /// O plano que saiu (para o "refazer quando vencer" da nova, `LimitRenewalCenter.register`).
    public let plan: SigningPlan
    public let submission: TradeSubmission?
    public let ids: [String]
    /// O registro da troca que saiu (nil: ordem sem antiga). `renewLimit` diz se a nova herda "refazer quando vencer".
    public let record: LimitRenewal?
    /// Pentest de 15/12/2026, A7: a ordem nas duas que so chegou a CoW (sem o hash da 1inch nos ids): o aviso (o do motor,
    /// ou `RenewBatchDriver.dualOneInchMissing`). nil: chegou a todos os livros pedidos.
    public var partialNote: String? = nil
    /// Os livros a que a ordem chegou: a nas duas sem a parte da 1inch (`partialNote`) chegou so a CoW (o motor manda a CoW
    /// primeiro; recusada, nada sai).
    public var reached: LimitOrderVenue { create.venue == .both && partialNote != nil ? .cow : create.venue }
}

public enum RenewCreateResult: Sendable {
    case expired
    case notSigned(String?)
    case notSaved(String)
    case sent(RenewCreateReport)
}

public struct RenewCreateReport: Sendable {
    public var created: [RenewCreated] = []
    public var refused: [RenewRefusedCreate] = []
    /// Sem resposta certa: o envio parou aqui. A de um registro: a retomada confere pelo id antes de enviar de novo (correcao
    /// G). A gemea sem antiga (sem registro): nunca vai de novo pelo lote (correcao H, `RenewBatchDriver.extraNotResent`).
    public var uncertain: [RenewCreate] = []
    /// Assinadas e nao enviadas (o envio parou antes delas), ou recusadas por pressa vezes demais. As sem antiga tambem nunca
    /// voltam pelo lote (correcao H).
    public var notTried: [RenewCreate] = []
    /// Pentest de 15/12/2026, A1: nao enviadas daqui porque, logo antes do envio, o registro ja tinha saido ou era de outra
    /// tela. O registro fica como esta (nada e anotado por cima).
    public var handled: [RenewRefusedCreate] = []
    /// Pentest de 15/12/2026, N3: o app travou depois da assinatura; estas nao foram enviadas (a que estava na vez e as
    /// seguintes), e os ids tentados por esta rodada sairam do registro. O aviso e `RenewBatchDriver.lockedCreate`.
    public var locked: [RenewCreate] = []
    /// Auditoria 2 de 17/12/2026, item 2: o envio parou numa ordem por 429 da 1inch alem da paciencia
    /// (`RenewBatchSender.rateLimitPatience`): ela e as seguintes estao em `notTried` (o registro fica, a retomada confere a
    /// presenca antes de reenviar). A tela diz `RenewWaitReason.oneInchRateLimited`.
    public var waitReason: RenewWaitReason? = nil
}

// MARK: O condutor

/// As provas ja lidas como prontas nesta rodada (a passada da espera), pela antiga minuscula: a montagem logo depois nao le de
/// novo o que acabou de ler (a retomada de 7 registros levava mais de 30 s lendo cada prova duas vezes, 16/12/2026). O motor
/// continua lendo a prova ao montar cada ordem nova (`replacingCoWCancel` / `replacingOneInchCancel`).
public actor RenewReadyMemo {
    private var seen: [String: Date] = [:]
    public init() {}
    func note(_ olds: [String], at: Date) { for old in olds { seen[old.lowercased()] = at } }
    func fresh(_ old: String, now: Date, within: TimeInterval) -> Bool {
        guard let at = seen[old.lowercased()] else { return false }
        return now.timeIntervalSince(at) <= within && now >= at
    }
}

/// As razoes das trocas que o condutor tira sem criar a ordem nova (pela antiga minuscula), visiveis a gravacao do app DENTRO
/// da mesma gravacao que tira o registro (`deps.update`): o app grava o aviso persistente junto, no mesmo `persist`, e nada se
/// perde se o app fechar logo depois (pedido de 16/12/2026). Tambem a retirada do cancelamento nunca transmitido. Vazio:
/// gravacao sem retirada com aviso (a ordem nova criada, o registro novo).
///
/// O app le `current` NA tarefa que chamou `update` (o valor e local da tarefa: um `Task.detached`, uma fila de despacho ou
/// um `Task {}` de outro ator antes da leitura perdem o valor), e usa so as antigas que a gravacao de fato tirou (presentes
/// na lista antes do `transform`, ausentes depois): a nota de uma antiga que ficou na lista e ignorada.
public enum RenewDropNotes {
    @TaskLocal public static var current: [String: String] = [:]
}

/// Auditoria do iOS (17/12/2026), M4: o que se sabe da ordem ANTIGA de uma troca tirada sem a nova, pelo veredito do Kit
/// que a tirou. So `cancelled` (provada cancelada e nao executada) deixa o app oferecer "Criar de novo"; as outras mostram o
/// motivo e "Dispensar". O app grava o valor cru junto do aviso (no momento da retirada) e nunca o deduz do texto gravado.
public enum RenewOldOrderState: String, Codable, Sendable, CaseIterable {
    case cancelled, open, ended, unknown

    /// Cada veredito de retirada do Kit, pelo nome da constante (o teste confere que todo `.gone`/`.drop`/retirada do Kit
    /// esta aqui) e o estado da antiga. Passada final do iOS (17/12/2026): nenhum veredito e `cancelled` nesta versao (nao ha
    /// "Criar de novo"); a vencida de 24 h e desconhecida.
    public static let verdicts: [(name: String, text: String, state: RenewOldOrderState)] = [
        ("neverBroadcastNotice", CancellationWait.neverBroadcastNotice, .open),
        ("pairNeverBroadcastNotice", CancellationWait.pairNeverBroadcastNotice, .open),
        ("replacementCancelFailed", CancellationWait.replacementCancelFailed, .open),
        // Auditoria de 17/12/2026, L2: sem recibo do cancelamento e a faixa aberta nas duas fontes depois de meia hora.
        ("replacementStillOpen", CancellationWait.replacementStillOpen, .open),
        ("cowRefused", RenewBatchDriver.cowRefused, .open),
        ("cancelRefused", RenewBatchDriver.cancelRefused, .open),
        ("pairCancelFailed", RenewBatchDriver.pairCancelFailed, .open),
        ("cancelNotSent", RenewBatchDriver.cancelNotSent, .open),
        ("pairCancelNotSent", RenewBatchDriver.pairCancelNotSent, .open),
        ("lockedNotSent", RenewBatchDriver.lockedNotSent, .open),
        ("pairLockedNotSent", RenewBatchDriver.pairLockedNotSent, .open),
        // Build 27: o bloco da 1inch sem a base na assinatura nao saiu (nada da linha foi gravado nem enviado).
        ("oneInchBaseUnknown", RenewBatchDriver.oneInchBaseUnknown, .open),
        ("cowStillOpenNotice", RenewBatchDriver.cowStillOpenNotice, .open),
        ("oldEnded", RenewBatchDriver.oldEnded, .ended),
        ("pairCoWEnded", RenewBatchDriver.pairCoWEnded, .ended),
        ("cowExecutedBeforeCancel", EVMTradeEngine.cowExecutedBeforeCancel, .ended),
        ("oneInchFilledBeforeCancel", EVMTradeEngine.oneInchFilledBeforeCancel, .ended),
        // Encerrada na rede sem o cancelamento do app: executou ou foi cancelada por fora; nao se sabe qual.
        ("oneInchEndedNotByApp", EVMTradeEngine.oneInchEndedNotByApp, .unknown),
        ("markerUnproven", RenewBatchDriver.markerUnproven, .unknown),
        ("replacementUnproven", CancellationWait.replacementUnproven, .unknown),
        ("replacementExpired", CancellationWait.replacementExpired, .unknown),
    ]

    /// O estado de cada veredito de retirada do Kit (os avisos sao as constantes do proprio Kit, comparadas por igualdade no
    /// mesmo processo, na hora da retirada). Aviso que nao e um veredito do Kit: `unknown`.
    public static func of(verdict notice: String) -> RenewOldOrderState {
        verdicts.first { $0.text == notice }?.state ?? .unknown
    }
}

public struct RenewBatchDriver: Sendable {
    /// Quanto vale a prova pronta da passada para a montagem seguinte (`RenewReadyMemo`). Bug hunt H7 (17/12/2026): a rodada
    /// inteira (o condutor e de uma rodada so; eram 20 s, e uma leitura atrasada na montagem tirava a ordem ja provada). O
    /// motor le a prova de novo ao montar cada ordem (`requireCoWCancelled`, `requireOneInchClosed`): isto so poupa a leitura
    /// do condutor, nunca a do motor.
    public static let readyReuse: TimeInterval = 30 * 60
    /// Ordens novas por confirmacao. O `SigningPlan` vence em 60 s, e a chave nunca fica aberta enquanto o lote seguinte e
    /// montado na rede (docs/seguranca.md 2.9). FIX 9b (17/12/2026, pedido do dono: "100 ordens, uma confirmacao"): eram 20 por
    /// rede, e 100 ordens pediam 5 passphrases. O que segurava o bloco era o tempo da montagem no toque (60 s do plano), e nao a
    /// assinatura: a montagem agora le uma vez por volta o que e igual para todas as ordens dela (a lista da CoW do dono, as
    /// somas por token, `OneInchRoundReads`), as primeiras de cada token sao montadas ao mesmo tempo (`RenewBatchComposer`), e a
    /// prova pronta da rodada nao e lida de novo pelo condutor (o motor le ao montar). O teto e o de uma tela de revisao e de uma
    /// assinatura so (`SigningPlan.limitOrderBatch`), muito acima de qualquer lote real; o que passar dele vai a confirmacao
    /// seguinte, que a tela abre sozinha.
    public static let chunkSize = 200
    /// A cadencia da espera das provas (a mesma da lista, `waitRenewals`).
    public static let pollInterval: Duration = .seconds(15)
    /// O recibo do cancelamento da 1inch: de 2 em 2 s (so leitura), ate 5 minutos. Sem recibo no prazo, a prova decide.
    public static let receiptPoll: Duration = .seconds(2)
    public static let receiptDeadline: TimeInterval = 300
    /// Quanto o registro marcado para o fora da cadeia espera a API mostrar a antiga cancelada antes de sair (a antiga fica),
    /// contado do ultimo envio (`cowCancelSentAt`) ou da primeira leitura aberta de quem nunca enviou (`cowOpenSeenAt`).
    public static let offchainMarkerGrace: TimeInterval = 600
    /// Correcao D: passada a folga, a segunda leitura "aberta" que confirma a primeira vem pelo menos isto depois.
    public static let openRecheck: Duration = .seconds(15)
    /// Correcao G: o reenvio de uma ordem nova ja tentada espera isto desde a tentativa gravada (`attemptedAt`), e le a
    /// presenca duas vezes, `presenceRecheck` uma da outra (a listagem do livro atrasa).
    public static let presenceAfterAttempt: TimeInterval = 60
    public static let presenceRecheck: Duration = .seconds(15)
    /// H6: a ausencia lida antes do envio vale ate isto; mais velha, uma leitura nova antes de mandar de novo.
    public static let presenceReuse: TimeInterval = 20

    // Os avisos (correcao I): "continua como estava" so quando nada da linha foi cancelado.
    static let cancelRefused = kitText("O cancelamento desta ordem falhou na rede. Ela continua como estava, e nada foi criado no lugar.")
    // Pentest de 15/12/2026, A13: a mensagem da CoW pode ter saido (antes, ou nesta vez); "continua como estava" nao e certo.
    // O aviso manda conferir a lista.
    static let cowRefused = kitText("A CoW não aceitou o cancelamento desta ordem, e nada foi criado no lugar. Confira na lista de ordens abertas se ela ainda está lá.")
    static let cowStillOpenNotice = kitText("A CoW não mostrou o cancelamento desta ordem, e nada foi criado no lugar. Confira na lista de ordens abertas se ela ainda está lá.")
    /// Pentest de 15/12/2026, A6: a base da prova do cancelamento da 1inch nao foi lida. O lote nao cancela sem ela.
    /// Build 27: as montagens do cancelamento da 1inch ate ter a base da prova, e a pausa entre elas.
    static let baseAttempts = 3
    static let baseRetryPause: Duration = .seconds(2)
    static let oneInchBaseUnknown = kitText("Não deu para ler a rede para a conferência do cancelamento. Nada foi cancelado. Tente de novo.")
    /// Pentest de 15/12/2026, A2: uma linha do lote ganhou um registro de troca enquanto o lote era montado.
    static let recordConflict = kitText("A renovação de uma destas ordens começou em outra tela enquanto o lote era montado. Nada foi cancelado. Monte o lote de novo.")
    /// Pentest de 15/12/2026, A1: logo antes do envio, a troca desta ordem ja tinha terminado, ou outra tela a estava criando.
    public static let handledGone = kitText("A troca desta ordem já foi concluída em outra tela. Nada foi enviado de novo.")
    public static let handledOther = kitText("Outra tela está criando esta ordem. Ela não foi enviada daqui; confira a lista de ordens abertas.")
    /// Pentest de 15/12/2026, A7: a ordem nas duas que so chegou a CoW (a 1inch recusou, pediu calma ou nao respondeu). O lote
    /// nao tenta a da 1inch de novo.
    public static let dualOneInchMissing = kitText("A parte da 1inch não foi confirmada, e o lote não a envia de novo. Confira a lista de ordens abertas; para tê-la também na 1inch, use Criar também na 1inch no detalhe da ordem.")
    static let oldEnded = kitText("A ordem antiga já executou ou venceu antes do cancelamento. Nada foi criado no lugar.")
    /// A linha nas duas cuja 1inch falhou na rede: a mensagem da CoW dela nunca sai sem a 1inch confirmada (correcao A).
    static let pairCancelFailed = kitText("O cancelamento da 1inch falhou na rede, e o da CoW não foi enviado. As duas ordens continuam como estavam, e nada foi criado no lugar.")
    /// Correcao B: o bloco da 1inch que nao foi transmitido (um anterior ficou sem resposta certa, falhou ou foi recusado).
    static let cancelNotSent = kitText("Uma transação anterior do lote falhou ou ficou sem resposta, e o cancelamento desta ordem não foi enviado. Ela continua como estava, e nada foi criado no lugar.")
    static let pairCancelNotSent = kitText("Uma transação anterior do lote falhou ou ficou sem resposta, e o cancelamento destas ordens não foi enviado. As duas continuam como estavam, e nada foi criado no lugar.")
    /// Correcao C: o par cuja 1inch foi cancelada e cuja CoW continua aberta.
    public static let keptCoW = kitText("A ordem da 1inch foi cancelada; a da CoW continua. A da 1inch será recriada como gêmea dela.")
    /// Correcao C: a gemea na 1inch de uma CoW que fica nao saiu (o motivo do livro ou do motor vem depois deste texto).
    public static let oneInchTwinNotCreated = kitText("A ordem da 1inch foi cancelada e não foi recriada; a da CoW continua.")
    /// O par cuja CoW executou ou venceu, com a 1inch ja cancelada.
    static let pairCoWEnded = kitText("A ordem da CoW já executou ou venceu antes do cancelamento, e a da 1inch foi cancelada. Nada foi criado no lugar.")
    /// Correcao F: a marca do fora da cadeia que nunca se provou (a API calada, ou sem a hora da rede) ate a desistencia. O
    /// estado da antiga nao e conhecido: o aviso manda conferir, nunca diz que ela continua.
    public static let markerUnproven = kitText("Não deu para provar o cancelamento desta ordem na CoW. A ordem nova não foi criada. Confira na lista de ordens abertas se a antiga ainda está lá e crie de novo, se quiser.")
    /// Correcao A: "Cancelar na CoW" de um par com a 1inch ainda sem recibo confirmado.
    static let pairWaitsOneInch = kitText("A ordem da CoW desta linha só é cancelada depois de o cancelamento da 1inch confirmar na rede. Tente de novo em instantes.")
    /// Correcao H: a gemea sem antiga que nao foi enviada (o envio parou antes dela: uma anterior sem resposta certa, ou o
    /// livro pediu calma vezes demais), e a que ficou sem resposta certa.
    /// A ordem nova que ficaria igual (o mesmo id) a de outra troca: nao saiu, e a montagem seguinte tem outro prazo.
    static let duplicateNotSent = kitText("Esta ordem ficaria igual a outra do lote e não foi enviada. O app pergunta de novo, com outro prazo.")
    public static let extraNotSent = kitText("O envio parou antes desta gêmea, e o lote não a envia de novo. Confira a lista de ordens abertas; se ela não estiver lá, crie pelo detalhe da ordem, no botão Criar também.")
    public static let extraNotResent = kitText("Esta gêmea não teve resposta certa do livro, e o lote não a envia de novo. Confira a lista de ordens abertas; se ela não estiver lá, crie pelo detalhe da ordem, no botão Criar também.")
    static let noProofYet = kitText("O cancelamento desta ordem ainda não tem a prova da rede. Ela fica para depois.")
    static let assetMissing = kitText("A carteira não reconhece um dos tokens desta ordem. A nova não foi montada.")
    static let wrongBookAfterOffchain = kitText("A ordem antiga foi cancelada na CoW fora da rede: a nova só sai na CoW. Ela não foi montada.")
    static let balanceUnknown = kitText("Não foi possível ler o saldo para as taxas de rede. Tente de novo em instantes.")
    static let noReferences = kitText("O cancelamento assinado não confere com o montado. Nada foi enviado.")
    static let nonceGap = kitText("Uma transação anterior do lote não saiu. Esta ordem fica para depois.")
    /// Pentest de 15/12/2026, N3: o app travou depois da assinatura, e o cancelamento desta linha nao saiu.
    static let lockedNotSent = kitText("O app travou antes do envio do cancelamento desta ordem. Ela continua como estava, e nada foi criado no lugar.")
    static let pairLockedNotSent = kitText("O app travou antes do envio do cancelamento destas ordens. As duas continuam como estavam, e nada foi criado no lugar.")
    /// Pentest de 15/12/2026, N3: o app travou depois da assinatura das ordens novas; esta nao saiu.
    /// Pentest de 15/12/2026, M1 e N1: a gemea sem antiga cuja ordem que fica (ou a da propria linha) entrou numa troca de outra
    /// tela depois da montagem: nao sai (seria a gemea de uma ordem que esta sendo cancelada).
    public static let extraHeld = kitText("A ordem desta gêmea começou a ser trocada em outra tela. A gêmea não foi enviada; confira a lista de ordens abertas.")
    public static let lockedCreate = kitText("O app travou antes do envio desta ordem. Ela não foi enviada; o app pergunta de novo depois.")

    public let walletID: UUID
    public let deps: RenewBatchDependencies
    public let networks: [String: any RenewBatchNetwork]
    /// 16/12/2026: os termos da taxa da 1inch guardados entre as montagens deste lote (`OneInchFeeCache`).
    public let feeCache = OneInchFeeCache()

    let readyMemo = RenewReadyMemo()

    public init(walletID: UUID, deps: RenewBatchDependencies, networks: [any RenewBatchNetwork]) {
        self.walletID = walletID
        self.deps = deps
        var map: [String: any RenewBatchNetwork] = [:]
        for network in networks { map[network.chain.id] = network }
        self.networks = map
    }

    /// Pentest de 15/12/2026, N3: a sessao ainda e a da assinatura (destravada, e sem travar e destravar no meio).
    func sameSession(_ epoch: Int?) async -> Bool {
        guard let epoch else { return false }
        return await deps.sessionEpoch() == epoch
    }

    // MARK: Cancelamento

    /// Monta os cancelamentos da rede (nada e assinado nem gravado). nil: nada a cancelar (a tela vai direto a criacao). Erro:
    /// o texto para a tela, nada saiu.
    public func prepareCancel(_ plan: RenewBatchNetworkPlan) async throws -> RenewCancelPrep? {
        try await prepareCancel(plan, savesRecords: true)
    }

    /// A segunda tentativa so da CoW (os registros ja gravados): os UIDs que `RenewCancelReport.cowNotSent` ou
    /// `RenewWaitStatus.cowStillOpen` deram. So os de registros marcados sem a hora do aceite. Correcao A: o UID de uma linha
    /// nas duas so entra com o recibo da transacao da 1inch dela CONFIRMADO agora (lido de novo na rede); pendente, sem resposta
    /// ou falho, fica de fora com o motivo (`RenewCancelPrep.refused`). Todos de fora por isso: o erro com o motivo.
    public func prepareCoWCancel(chainID: String, uids: [String]) async throws -> RenewCancelPrep? {
        guard let network = networks[chainID], !uids.isEmpty else { return nil }
        let records = await deps.load()
        var marked: [String: LimitRenewal.Replacement] = [:]
        for record in records where record.walletID == walletID && record.chainID == chainID {
            guard let replacement = record.replacement, RenewOffchainMarker.isMarker(replacement) else { continue }
            marked[replacement.oldOrderID.lowercased()] = replacement
        }
        var single: [String] = [], pairs: [String] = []
        var refused: [String: String] = [:]
        var seen = Set<String>()
        for uid in uids.map({ $0.lowercased() }) where seen.insert(uid).inserted {
            guard let replacement = marked[uid] else { continue }
            guard RenewOffchainMarker.isPair(replacement) else { single.append(uid); continue }
            guard await oneInchConfirmed(replacement, network: network) else {
                refused[uid] = Self.pairWaitsOneInch
                continue
            }
            pairs.append(uid)
        }
        guard !single.isEmpty || !pairs.isEmpty else {
            if !refused.isEmpty { throw SendEngineError.message(Self.pairWaitsOneInch) }
            return nil
        }
        // So o UID vai a mensagem (`OrderCancellations`); o resto da ordem nao entra no plano. Os pares em blocos proprios.
        func orders(_ ids: [String]) -> [OpenOrder] {
            ids.map { uid in
                OpenOrder(id: uid, chain: network.chain, sellAssetID: "", buyAssetID: "", remainingSell: 0, minimumBuy: 0, expiresAt: nil,
                          sources: 1, cancellations: [.offchain], venue: .cow)
            }
        }
        let size = RenewBatchPlanner.cowCancelsPerSignature
        let plan = RenewBatchNetworkPlan(chain: network.chain, account: network.account,
                                         cowCancels: RenewBatchPlanner.chunks(orders(single), of: size) + RenewBatchPlanner.chunks(orders(pairs), of: size),
                                         oneInchCancels: [], creates: [], records: [])
        var prep = try await prepareCancel(plan, savesRecords: false)
        prep?.refused = refused
        return prep
    }

    /// Correcao A: o recibo da transacao da 1inch deste par, lido AGORA, e `.confirmed`. Qualquer outra coisa (sem transacao,
    /// pendente, falha, sem resposta): nao.
    func oneInchConfirmed(_ replacement: LimitRenewal.Replacement, network: any RenewBatchNetwork) async -> Bool {
        guard let transaction = replacement.oneInchCancelTx, !transaction.isEmpty else { return false }
        if case .confirmed? = await network.transactionStatus(transaction) { return true }
        return false
    }

    func prepareCancel(_ plan: RenewBatchNetworkPlan, savesRecords: Bool) async throws -> RenewCancelPrep? {
        guard let network = networks[plan.chain.id] else { throw SendEngineError.message(Self.balanceUnknown) }
        var parts: [RenewCancelPart] = []
        // Os da 1inch: um por bloco, cada um com o nonce seguinte ao do anterior (a fila local conta os de antes como pendentes).
        var queue = await deps.nonceQueue(plan.chain.id)
        // Auditoria de 17/12/2026, L4: o bloco sem base (e os blocos da 1inch seguintes, cujos nonces ficariam a frente de um
        // buraco) sai do lote com o motivo; as linhas da CoW e os blocos anteriores seguem. Antes a rede inteira parava.
        var baselessHashes = Set<String>()
        for (index, chunk) in plan.oneInchCancels.enumerated() where !chunk.isEmpty {
            if !baselessHashes.isEmpty {
                baselessHashes.formUnion(chunk.map { $0.id.lowercased() })
                continue
            }
            // A consulta pelo hash da 1inch (a ordem sem o registro local) espera a vez com a paciencia do lote (15/12/2026).
            // Build 27 (17/12/2026): sem a base da prova (a rede nao respondeu a leitura dela), o bloco e montado de novo, ate
            // `baseAttempts` vezes, com `baseRetryPause` entre elas; sem base na ultima, a rede para AQUI, antes da senha, com o
            // motivo. Antes, a falta so aparecia depois da assinatura, e a rede inteira saia sem nada cancelado.
            var built: SigningPlan?
            for attempt in 1...Self.baseAttempts {
                let plan = try await OneInchRateLimiter.$patience.withValue(.patient) {
                    try await network.planOneInchCancel(chunk, walletID: walletID, nonceQueue: queue)
                }
                if await network.oneInchCancelBaseKnown(plan) {
                    built = plan
                    break
                }
                if attempt < Self.baseAttempts { await deps.sleep(Self.baseRetryPause) }
            }
            guard let built else {
                baselessHashes.formUnion(chunk.map { $0.id.lowercased() })
                continue
            }
            parts.append(RenewCancelPart(venue: .oneInch, orders: chunk, plan: built))
            if let last = built.transactions.compactMap({ $0 as? EVMTransaction }).last {
                queue = PendingNonceQueue(nextNonce: last.nonce + 1,
                                          pendingHashes: (queue?.pendingHashes ?? []) + ["lote-cancelamento-\(index)"])
            }
        }
        // L4: as linhas dos blocos sem base (a antiga da 1inch, ou o par cuja 1inch esta neles) saem do plano da rede inteiro:
        // registro, cancelamento da CoW do par e criacao. Ficam em `refused`, com o motivo.
        let kept = Self.dropping(baselessHashes, from: plan)
        for chunk in kept.plan.cowCancels where !chunk.isEmpty {
            let built = try await network.planCoWCancel(uids: chunk.map { $0.id.lowercased() }, walletID: walletID)
            parts.append(RenewCancelPart(venue: .cow, orders: chunk, plan: built))
        }
        guard !parts.isEmpty else {
            if !kept.dropped.isEmpty { throw SendEngineError.message(Self.oneInchBaseUnknown) }
            return nil
        }
        let combined = parts.count == 1 ? parts[0].plan : try SigningPlan.cancellationBatch(parts.map(\.plan))
        var prep = RenewCancelPrep(network: kept.plan, parts: parts, combined: combined, savesRecords: savesRecords)
        for old in kept.dropped { prep.refused[old] = Self.oneInchBaseUnknown }
        return prep
    }

    /// L4 (17/12/2026): o plano da rede sem as linhas cujo cancelamento da 1inch (`hashes`) nao sai: os registros delas, a CoW
    /// do par delas e a criacao delas. `dropped`: as antigas tiradas (o id do registro, minusculo).
    static func dropping(_ hashes: Set<String>, from plan: RenewBatchNetworkPlan) -> (plan: RenewBatchNetworkPlan, dropped: [String]) {
        guard !hashes.isEmpty else { return (plan, []) }
        var droppedRows = Set<String>()
        var dropped: [String] = []
        let records = plan.records.filter { record in
            guard let replacement = record.replacement,
                  let hash = (replacement.oldVenue == .oneInch ? replacement.oldOrderID : replacement.oneInchHash)?.lowercased(),
                  hashes.contains(hash) else { return true }
            let old = replacement.oldOrderID.lowercased()
            if droppedRows.insert(old).inserted { dropped.append(old) }
            droppedRows.insert(hash)
            return false
        }
        let cowCancels = plan.cowCancels.map { chunk in chunk.filter { !droppedRows.contains($0.id.lowercased()) } }.filter { !$0.isEmpty }
        let oneInchCancels = plan.oneInchCancels.map { chunk in chunk.filter { !hashes.contains($0.id.lowercased()) } }.filter { !$0.isEmpty }
        let creates = plan.creates.filter { create in
            if let hash = create.replacesOneInch?.lowercased(), hashes.contains(hash) { return false }
            if let cow = create.replacesCoW?.lowercased(), droppedRows.contains(cow) { return false }
            return true
        }
        return (RenewBatchNetworkPlan(chain: plan.chain, account: plan.account, cowCancels: cowCancels, oneInchCancels: oneInchCancels,
                                      creates: creates, records: records), dropped)
    }

    /// Assina e envia os cancelamentos de uma rede, na ordem documentada no topo do arquivo.
    public func executeCancel(_ prep: RenewCancelPrep) async -> RenewCancelResult {
        guard networks[prep.network.chain.id] != nil else { return .notSaved(Self.balanceUnknown) }
        guard !prep.combined.isExpired(now: deps.now()) else { return .expired }
        // Pentest de 15/12/2026, N3: a epoca da sessao na assinatura. Pentest de fechamento de 15/12/2026, I1: lida ANTES de
        // assinar (como em `executeCreates`), e nao depois.
        let epoch = await deps.sessionEpoch()
        await deps.cancelProgress(RenewCancelProgress(chainID: prep.network.chain.id, stage: .signing))
        let signed: [SignedTransaction]
        switch await deps.sign(prep.combined) {
        case .signed(let all): signed = all
        case .cancelled: return .notSigned(nil)
        case .failed(let text): return .notSigned(text)
        }
        return await sendCancel(prep, signed: signed, epoch: epoch)
    }

    /// O que vem depois da assinatura de uma rede (16/12/2026: separado para o lote de todas as redes, `executeCancelAll`, que
    /// assina todas numa confirmacao so e chama este por rede, ao mesmo tempo). `signed`: as assinaturas do plano junto
    /// (`prep.combined`), na ordem dele. `epoch`: a da sessao lida ANTES de assinar.
    func sendCancel(_ prep: RenewCancelPrep, signed: [SignedTransaction], epoch: Int?) async -> RenewCancelResult {
        guard let network = networks[prep.network.chain.id] else { return .notSaved(Self.balanceUnknown) }
        let chainID = prep.network.chain.id
        guard signed.count == prep.combined.transactions.count else { return .notSaved(Self.noReferences) }
        // Travada ja aqui (ou travou e destravou durante a assinatura): nada e gravado nem enviado.
        guard await sameSession(epoch) else { return .notSaved(LimitReplacements.notSaved) }
        await deps.cancelProgress(RenewCancelProgress(chainID: chainID, stage: .saving))
        // A fatia das assinaturas de cada parte, na ordem do plano junto.
        var slices: [[SignedTransaction]] = []
        var offset = 0
        for part in prep.parts {
            slices.append(Array(signed[offset..<offset + part.plan.transactions.count]))
            offset += part.plan.transactions.count
        }
        // As referencias da 1inch das transacoes ASSINADAS: cada ordem do bloco tem a sua, ou nada sai.
        var references: [OneInchCancelReference] = []
        // Pentest de 15/12/2026, A6: sem a base (a rede nao respondeu ao montar), a prova nunca sai, e a linha ficaria com a
        // antiga cancelada e a nova presa. Build 27 (17/12/2026): a montagem ja recusa a rede sem base (`prepareCancel`); se
        // ainda assim um bloco chega aqui sem ela, so ele e os blocos da 1inch seguintes (os nonces deles ficariam a frente de
        // um buraco) saem do lote, sem registro gravado e sem envio, com o motivo; o resto da rede segue.
        var baseless = Set<String>()
        for (part, slice) in zip(prep.parts, slices) where part.venue == .oneInch {
            let found = await network.oneInchCancelReferences(plan: part.plan, signed: slice)
            let wanted = Set(part.orders.map { $0.id.lowercased() })
            guard Set(found.map(\.hashText)) == wanted else { return .notSaved(Self.noReferences) }
            guard baseless.isEmpty, found.allSatisfy({ $0.base != nil }) else {
                baseless.formUnion(wanted)
                continue
            }
            references += found
        }
        // As linhas desses blocos (a antiga da 1inch, ou a da CoW do par cuja 1inch esta neles): fora da gravacao e do envio.
        let baselessRows = Set(prep.network.records.compactMap { record -> String? in
            guard let replacement = record.replacement,
                  let hash = (replacement.oldVenue == .oneInch ? replacement.oldOrderID : replacement.oneInchHash)?.lowercased(),
                  baseless.contains(hash) else { return nil }
            return replacement.oldOrderID.lowercased()
        })
        let savedRecords = prep.network.records.filter { record in
            guard let old = record.replacement?.oldOrderID.lowercased() else { return true }
            return !baselessRows.contains(old)
        }
        // 2. TODOS os registros numa gravacao so, com as referencias da 1inch e a marca do fora da cadeia (o planejador ja pos).
        if prep.savesRecords {
            var records = savedRecords
            for reference in references {
                for record in records {
                    guard let old = record.replacement?.oldOrderID else { continue }
                    records = LimitReplacements.updatingOneInchCancel(oldOrderID: old, reference: reference, in: records)
                }
            }
            // Pentest de 15/12/2026, N4: o registro com transacao de cancelamento da 1inch nasce "nunca transmitido"; a
            // gravacao propria logo antes da transmissao (`notingCancelBroadcast`) o passa a transmitido.
            let savedAt = deps.now()
            records = records.map { record in
                guard var replacement = record.replacement, replacement.oneInchCancelTx != nil else { return record }
                replacement.cancelBroadcast = false
                replacement.cancelSavedAt = savedAt
                var next = record
                next.replacement = replacement
                return next
            }
            let fixed = records
            let keys = Set(fixed.map(\.orderID))
            let mine = LimitReplacements.busyIDs(fixed)
            // Pentest de 15/12/2026, A2: um registro com a mesma chave (outra troca da mesma antiga, gravada depois de o lote ser
            // montado) nunca e sobrescrito: a gravacao nao muda nada, e nada do lote e cancelado.
            // Pentest de 15/12/2026, N2: e as trocas em curso sao lidas de novo DENTRO da gravacao, da lista de agora: a antiga
            // ou a irma (sem caixa) de qualquer linha do lote numa troca em curso (a antiga de outro registro, ou o
            // `oneInchHash` dele, de qualquer carteira) tambem recusa a gravacao inteira.
            let conflict = RenewConflictFlag()
            do {
                try await deps.update { list in
                    let busy = LimitReplacements.busyIDs(list)
                    guard !list.contains(where: { keys.contains($0.orderID) }), busy.isDisjoint(with: mine) else {
                        conflict.set()
                        return list
                    }
                    return list + fixed
                }
            } catch {
                return .notSaved(LimitReplacements.notSaved)
            }
            if conflict.value { return .notSaved(Self.recordConflict) }
            // Pentest de 15/12/2026, N1: a lista marca as antigas (e as irmas) como "cancelando" ja, antes de qualquer envio: o
            // Editar, o Renovar e o Cancelar delas somem enquanto o lote cuida delas.
            await deps.afterSaved(prep.network.chain.id, mine.sorted(), [])
        }
        // 3. Os nonces das transacoes da 1inch, antes de qualquer transmissao (os blocos sem base, que nao saem, ficam fora).
        for (part, slice) in zip(prep.parts, slices) where part.venue == .oneInch && baseless.isDisjoint(with: part.orders.map { $0.id.lowercased() }) {
            do { try await deps.recordNonces(part.plan, slice) } catch {
                if prep.savesRecords {
                    let olds = prep.network.records.compactMap(\.replacement?.oldOrderID)
                    // Pentest de 15/12/2026, N4: a retirada que nao gravou fica para a conferencia seguinte, que tira o registro
                    // nunca transmitido pela marca (`cancelBroadcast`); a marca da lista so sai com o registro fora.
                    let pending = await dropRecords(olds)
                    let released = Set(olds.map { $0.lowercased() }).subtracting(pending)
                    await deps.afterSaved(prep.network.chain.id, [], Self.withSiblings(released, prep.network.records))
                }
                // As transacoes que ja anotaram nonce saem da fila: nenhuma foi transmitida.
                for (done, doneSlice) in zip(prep.parts, slices) where done.venue == .oneInch {
                    if done.plan.id == part.plan.id { break }
                    await deps.releaseNonces(done.plan, doneSlice)
                }
                return .notSaved(LimitReplacements.notSaved)
            }
        }
        var report = RenewCancelReport()
        var sent = RenewCancelSent(chainID: prep.network.chain.id)
        // 4. As da 1inch, na ordem dos nonces, cada uma com o recibo. Correcao B (14/12/2026): a transmissao sem resposta certa
        // (ou sem o id da transacao) PARA o lote: os blocos seguintes nao saem (o nonce deles ficaria a frente de um possivel
        // buraco). O bloco incerto fica (registro e transacao gravados: a prova decide); os seguintes saem do lote.
        var failedOneInch = Set<String>()
        var notBroadcast = Set<String>()
        var confirmedOneInch = Set<String>()
        var stopped = false
        // Pentest de 15/12/2026, N3: os blocos que nao sairam porque o app travou (o aviso e outro).
        var lockedOneInch = Set<String>()
        let oneInchParts = prep.parts.filter { $0.venue == .oneInch }.count
        var oneInchIndex = 0
        for (part, slice) in zip(prep.parts, slices) where part.venue == .oneInch {
            let hashes = part.orders.map { $0.id.lowercased() }
            oneInchIndex += 1
            // Build 27: o bloco sem a base nao sai (nada dele foi gravado, nem os nonces).
            if !baseless.isDisjoint(with: hashes) { continue }
            if stopped {
                notBroadcast.formUnion(hashes)
                if report.locked { lockedOneInch.formUnion(hashes) }
                await deps.releaseNonces(part.plan, slice)
                continue
            }
            // Pentest de 15/12/2026, N3: o app travou (e talvez destravou) desde a assinatura: este bloco e os seguintes nao
            // saem, e os nonces deles saem da fila.
            guard await sameSession(epoch) else {
                report.locked = true
                stopped = true
                notBroadcast.formUnion(hashes)
                lockedOneInch.formUnion(hashes)
                await deps.releaseNonces(part.plan, slice)
                continue
            }
            // Pentest de 15/12/2026, N4: a marca de transmitido de cada registro do bloco, numa gravacao propria, ANTES da
            // transmissao. Um registro que ja saiu (outra tela o tirou como nunca transmitido) ou a gravacao recusada: o bloco
            // nao sai, nem os seguintes (o nonce deles ficaria a frente deste).
            if prep.savesRecords {
                let missing = RenewConflictFlag()
                let wallet = walletID
                // As transacoes que as referencias deste bloco (lidas das assinadas, gravadas nos registros) dao.
                let txs = references.filter { hashes.contains($0.hashText) }.map(\.transaction)
                do {
                    try await deps.update { list in
                        guard let marked = LimitReplacements.notingCancelBroadcast(hashes: hashes, transactions: txs, wallet: wallet, in: list) else {
                            missing.set()
                            return list
                        }
                        return marked
                    }
                } catch { missing.set() }
                if missing.value {
                    stopped = true
                    notBroadcast.formUnion(hashes)
                    await deps.releaseNonces(part.plan, slice)
                    continue
                }
                // N3 de novo logo antes da transmissao (a gravacao acima pode ter esperado). A marca volta a "nunca transmitido"
                // quando der (travado, a gravacao falha, e o registro segue a regra de sempre: a prova, ate a desistencia).
                guard await sameSession(epoch) else {
                    try? await deps.update { LimitReplacements.notingCancelNotBroadcast(hashes: hashes, wallet: wallet, in: $0) }
                    report.locked = true
                    stopped = true
                    notBroadcast.formUnion(hashes)
                    lockedOneInch.formUnion(hashes)
                    await deps.releaseNonces(part.plan, slice)
                    continue
                }
            }
            do {
                await deps.cancelProgress(RenewCancelProgress(chainID: chainID, stage: .sendingOneInch(oneInchIndex, oneInchParts)))
                let submission = try await network.submit(slice, plan: part.plan, stillSameSession: { await sameSession(epoch) })
                sent.oneInch += references.filter { hashes.contains($0.hashText) }
                sent.orderIDs += hashes
                guard let tx = submission.ids.last else {
                    report.oneInchPending.append(slice.last?.id ?? "")
                    stopped = true
                    continue
                }
                await deps.cancelProgress(RenewCancelProgress(chainID: chainID, stage: .waitingReceipt(oneInchIndex, oneInchParts)))
                switch await receipt(tx, network: network) {
                case .confirmed?: confirmedOneInch.formUnion(hashes)
                case .failed?:
                    failedOneInch.formUnion(hashes)
                    stopped = true
                case .pending?, nil:
                    report.oneInchPending.append(tx)
                }
            } catch is TradeRefusedForSure {
                failedOneInch.formUnion(hashes)
                stopped = true
            } catch {
                // Sem resposta certa da transmissao: pode ter saido. O registro fica (com a transacao), e a prova decide.
                report.oneInchPending.append(slice.last?.id ?? "")
                sent.oneInch += references.filter { hashes.contains($0.hashText) }
                sent.orderIDs += hashes
                stopped = true
            }
        }
        // As linhas cuja 1inch falhou, ou nao saiu: registro fora, e nada da linha foi cancelado (a da CoW do par nunca sai sem
        // a 1inch confirmada, correcao A).
        var dropped: [String: String] = [:]
        for old in baselessRows { dropped[old] = Self.oneInchBaseUnknown }
        for record in prep.network.records {
            guard let replacement = record.replacement, !baselessRows.contains(replacement.oldOrderID.lowercased()),
                  let hash = (replacement.oldVenue == .oneInch ? replacement.oldOrderID : replacement.oneInchHash)?.lowercased() else { continue }
            let pair = RenewOffchainMarker.isPair(replacement)
            if failedOneInch.contains(hash) {
                dropped[replacement.oldOrderID.lowercased()] = pair ? Self.pairCancelFailed : Self.cancelRefused
            } else if lockedOneInch.contains(hash) {
                dropped[replacement.oldOrderID.lowercased()] = pair ? Self.pairLockedNotSent : Self.lockedNotSent
            } else if notBroadcast.contains(hash) {
                dropped[replacement.oldOrderID.lowercased()] = pair ? Self.pairCancelNotSent : Self.cancelNotSent
            }
        }
        // 5. A da CoW, bloco a bloco. A mensagem assinada leva todos os UIDs do bloco: um que nao pode sair segura o bloco
        // inteiro (os UIDs vao a `cowNotSent`, e a mensagem assinada e descartada).
        if prep.parts.contains(where: { $0.venue == .cow }) {
            await deps.cancelProgress(RenewCancelProgress(chainID: chainID, stage: .sendingCoW))
        }
        for (part, slice) in zip(prep.parts, slices) where part.venue == .cow {
            let uids = part.orders.map { $0.id.lowercased() }
            let current = await deps.load()
            var markers: [String: LimitRenewal.Replacement] = [:]
            for record in current where record.walletID == walletID && record.chainID == prep.network.chain.id {
                guard let replacement = record.replacement, RenewOffchainMarker.isMarker(replacement) else { continue }
                markers[replacement.oldOrderID.lowercased()] = replacement
            }
            // Cada UID com o registro marcado gravado, e nenhum fora do lote.
            guard uids.allSatisfy({ markers[$0] != nil && dropped[$0] == nil }) else {
                report.cowNotSent += uids.filter { dropped[$0] == nil }
                continue
            }
            // Correcao A: o UID de um par so sai com a transacao da 1inch dele confirmada (nesta rodada, ou o recibo lido agora).
            var waitsOneInch = false
            for uid in uids {
                guard let replacement = markers[uid], RenewOffchainMarker.isPair(replacement) else { continue }
                if let hash = replacement.oneInchHash?.lowercased(), confirmedOneInch.contains(hash) { continue }
                if await oneInchConfirmed(replacement, network: network) { continue }
                waitsOneInch = true
                break
            }
            if waitsOneInch {
                report.cowNotSent += uids
                continue
            }
            // Pentest de 15/12/2026, N3: o app travou desde a assinatura: a mensagem assinada e descartada, e os UIDs ficam para
            // outra confirmacao (ou para a espera decidir pela marca).
            guard await sameSession(epoch) else {
                report.locked = true
                report.cowNotSent += uids
                continue
            }
            // Correcao D: a hora do envio vai ao registro ANTES do envio (a folga conta dela). Sem gravar, nada sai.
            let prior = uids.reduce(into: [String: Date]()) { $0[$1] = markers[$1]?.cowCancelSentAt }
            let sentAt = deps.now()
            let originals = uids.compactMap { markers[$0]?.oldOrderID }
            do {
                let wallet = walletID
                try await deps.update { LimitReplacements.notingCoWCancelSent(uids: originals, at: sentAt, in: $0, wallet: wallet) }
            } catch {
                report.cowNotSent += uids
                continue
            }
            // Pentest de 15/12/2026, N3: e de novo logo antes da mensagem (a gravacao acima pode ter esperado).
            guard await sameSession(epoch) else {
                report.locked = true
                report.cowNotSent += uids
                let wallet = walletID
                let restore = uids.compactMap { uid in markers[uid].map { ($0.oldOrderID.lowercased(), prior[uid]) } }
                try? await deps.update { list in
                    list.map { record in
                        guard record.walletID == wallet, let old = record.replacement?.oldOrderID.lowercased(),
                              let entry = restore.first(where: { $0.0 == old }) else { return record }
                        var next = record
                        next.replacement?.cowCancelSentAt = entry.1
                        return next
                    }
                }
                continue
            }
            switch await network.submitCoWCancel(slice, plan: part.plan) {
            case .accepted(let accepted):
                let stamped = accepted.filter { uids.contains($0.uidText) }
                do {
                    try await deps.update { list in
                        var next = list
                        for reference in stamped {
                            guard let at = reference.offchainAcceptedAt else { continue }
                            next = LimitReplacements.updatingCoWOffchainCancel(oldOrderID: reference.uidText, acceptedAt: at, in: next)
                        }
                        return next
                    }
                } catch {
                    // Sem a hora gravada, a espera pergunta a API e anota a hora de entao, com a da rede (so alonga).
                }
                sent.cowOffchain += stamped
                sent.orderIDs += uids
            case .acceptedWithoutTime:
                // Aceito sem a hora da rede (correcao E): a marca fica sem hora, e a espera anota com a API e a rede.
                sent.orderIDs += uids
            case .refused:
                // Correcao C: a recusa nao basta. A API decide, UID a UID. O aviso diz o que aconteceu com a linha (I).
                // Pentest de 15/12/2026, A9: a CoW recusa a mensagem inteira por um UID que ja acabou. Lidos todos antes: com
                // algum UID que nao esta aberto, a recusa pode ser so dele, e os abertos ficam para uma mensagem nova, sem os
                // acabados (`cowNotSent`). So a recusa de uma mensagem com TODOS os UIDs abertos tira a linha ou converte o par.
                var states: [String: OrderProgress.State?] = [:]
                for uid in uids where markers[uid] != nil { states[uid] = await network.cowOrderState(uid: markers[uid]!.oldOrderID) }
                let onlyOpen = uids.allSatisfy { states[$0] == .some(.open) }
                var retried: [String] = []
                for uid in uids {
                    guard let replacement = markers[uid] else { continue }
                    switch await cowRefusal(replacement, state: states[uid] ?? nil, sentBefore: prior[uid] != nil, onlyOpen: onlyOpen,
                                            network: network) {
                    case .cancelled: sent.orderIDs.append(uid)
                    case .keep: report.cowUncertain.append(uid)
                    case .retry:
                        report.cowNotSent.append(uid)
                        retried.append(uid)
                    case .converted(let hash): report.converted[uid] = hash
                    case .drop(let notice): dropped[uid] = notice
                    }
                }
                // A mensagem recusada inteira nao valeu para ninguem: o aberto que volta para uma mensagem nova fica com a hora do
                // envio de antes (nenhuma, se nunca saiu), e nao com a desta (senao a nova recusa dele contaria como repetida).
                if !retried.isEmpty {
                    let wallet = walletID
                    let restore = retried.compactMap { uid in markers[uid].map { ($0.oldOrderID.lowercased(), prior[uid]) } }
                    try? await deps.update { list in
                        list.map { record in
                            guard record.walletID == wallet, let old = record.replacement?.oldOrderID.lowercased(),
                                  let entry = restore.first(where: { $0.0 == old }) else { return record }
                            var next = record
                            next.replacement?.cowCancelSentAt = entry.1
                            return next
                        }
                    }
                }
            case .uncertain:
                report.cowUncertain += uids
            }
        }
        for (old, notice) in dropped { report.dropped[old] = notice }
        if !dropped.isEmpty {
            // Pentest de 15/12/2026, N4: a retirada que nao gravou vai ao relatorio (a tela pede a conferencia de novo); a marca
            // de "cancelando" da lista so sai das que sairam de verdade e cuja linha nao teve nada enviado.
            report.dropPending = await dropRecords(Array(dropped.keys), notices: dropped)
            let released = Set(dropped.keys).subtracting(report.dropPending).filter { !Set(sent.orderIDs).contains($0) }
            if prep.savesRecords, !released.isEmpty {
                await deps.afterSaved(prep.network.chain.id, [], Self.withSiblings(released, prep.network.records))
            }
        }
        if !sent.orderIDs.isEmpty { await deps.afterCancelled(sent) }
        await deps.cancelProgress(RenewCancelProgress(chainID: chainID, stage: .done))
        return .sent(report)
    }

    enum RefusalOutcome: Equatable { case cancelled, keep, retry, converted(String), drop(String) }

    /// Correcao C: a CoW recusou o cancelamento deste UID. A API e lida: cancelada, vale como aceita (a hora so com a da rede);
    /// aberta depois de um envio anterior (a recusa pode ser a do repetido, com a API atrasada), a marca fica e a folga decide;
    /// aberta sem envio anterior, o par vira a gemea na 1inch (a 1inch dele ja confirmou, correcao A) e a linha so da CoW sai;
    /// executada ou vencida, sai com o aviso; sem resposta, a marca fica.
    /// `state`: a leitura da API (feita por quem chama, para todos os UIDs da mensagem). `onlyOpen` (pentest de 15/12/2026, A9):
    /// todos os UIDs da mensagem recusada estavam abertos. Senao, o aberto sem envio anterior fica para uma mensagem nova
    /// (`retry`, sem os acabados), nunca sai nem converte.
    func cowRefusal(_ replacement: LimitRenewal.Replacement, state: OrderProgress.State?, sentBefore: Bool, onlyOpen: Bool,
                    network: any RenewBatchNetwork) async -> RefusalOutcome {
        let pair = RenewOffchainMarker.isPair(replacement)
        switch state {
        case .cancelled?:
            if let chain = await network.chainTime() {
                let at = CancellationWait.offchainAcceptedAt(device: deps.now(), chain: chain)
                let old = replacement.oldOrderID
                try? await deps.update { LimitReplacements.updatingCoWOffchainCancel(oldOrderID: old, acceptedAt: at, in: $0) }
            }
            return .cancelled
        case .open?:
            if sentBefore { return .keep }
            guard onlyOpen else { return .retry }
            guard pair else { return .drop(Self.cowRefused) }
            return await convertPair(replacement).map { .converted($0) } ?? .keep
        case .filled?, .expired?:
            return .drop(pair ? Self.pairCoWEnded : Self.oldEnded)
        case nil:
            return .keep
        }
    }

    /// Correcao C: o registro do par vira o da gemea na 1inch (`LimitReplacements.convertingToOneInchTwin`). Devolve a antiga
    /// nova do registro (o hash da 1inch), lida de volta da lista gravada; nil: nada mudou (a marca fica).
    func convertPair(_ replacement: LimitRenewal.Replacement) async -> String? {
        let uid = replacement.oldOrderID
        do {
            try await deps.update { LimitReplacements.convertingToOneInchTwin(cowOrderID: uid, in: $0) ?? $0 }
        } catch { return nil }
        let twin = await deps.load().first { record in
            record.walletID == walletID && record.replacement?.oldVenue == .oneInch
                && record.replacement?.twinOf?.lowercased() == uid.lowercased()
                && record.replacement?.oldOrderID.lowercased() == replacement.oneInchHash?.lowercased()
        }
        return twin?.replacement?.oldOrderID
    }

    func receipt(_ tx: String, network: any RenewBatchNetwork) async -> TransferStatus? {
        let start = deps.now()
        var last: TransferStatus?
        while deps.now().timeIntervalSince(start) < Self.receiptDeadline {
            // Pentest de 16/12/2026, F7: a tarefa cancelada (a tela fechou) para de ler; o registro fica para a retomada.
            if Task.isCancelled { return last }
            last = await network.transactionStatus(tx)
            switch last {
            case .confirmed?, .failed?: return last
            default: await deps.sleep(Self.receiptPoll)
            }
        }
        return last
    }

    /// Tira os registros destas antigas (o id sem diferenca de maiuscula: os avisos guardam o id minusculo).
    /// Pentest de 15/12/2026, N4: a gravacao recusada nao e mais engolida: devolve as antigas (minusculas) cuja retirada nao foi
    /// gravada e cujo registro ainda esta na lista.
    @discardableResult
    func dropRecords(_ oldIDs: [String], notices: [String: String] = [:]) async -> [String] {
        let ids = Set(oldIDs.map { $0.lowercased() })
        guard !ids.isEmpty else { return [] }
        let wallet = walletID
        let notes = Dictionary(notices.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        do {
            try await RenewDropNotes.$current.withValue(notes) {
              try await deps.update { list in
                list.filter { record in
                    guard record.walletID == wallet, let old = record.replacement?.oldOrderID.lowercased(),
                          record.orderID.lowercased() == (LimitRenewal.replacementPrefix + old).lowercased() else { return true }
                    return !ids.contains(old)
                }
              }
            }
            return []
        } catch {
            let left = Set(LimitReplacements.pending(await deps.load(), wallet: wallet).compactMap { $0.replacement?.oldOrderID.lowercased() })
            return ids.filter(left.contains).sorted()
        }
    }

    /// Pentest de 15/12/2026, N1: as antigas e as irmas (minusculas) dos registros destas antigas.
    static func withSiblings(_ olds: Set<String>, _ records: [LimitRenewal]) -> [String] {
        var out = olds
        for record in records {
            guard let replacement = record.replacement, olds.contains(replacement.oldOrderID.lowercased()) else { continue }
            if let hash = replacement.oneInchHash?.lowercased() { out.insert(hash) }
        }
        return out.sorted()
    }

    // MARK: Espera

    /// Os registros deste lote (as antigas, pelo id) que ainda existem nesta carteira e rede.
    public func records(chainID: String, oldOrderIDs: [String]? = nil) async -> [LimitRenewal] {
        let wanted = oldOrderIDs.map { Set($0.map { $0.lowercased() }) }
        return LimitReplacements.pending(await deps.load(), wallet: walletID).filter { record in
            guard record.chainID == chainID, let old = record.replacement?.oldOrderID.lowercased() else { return false }
            return wanted?.contains(old) ?? true
        }
    }

    /// Uma passada da espera (a tela chama de `pollInterval` em `pollInterval`). Resolve antes a marca do fora da cadeia
    /// (`RenewOffchainMarker.step`): a do par so anda com a 1inch dele confirmada; a API mostra a antiga cancelada e a rede da
    /// a hora, a hora vai ao registro; aberta passada a folga (duas leituras), o registro sai, ou o do par vira o da gemea na
    /// 1inch. Depois, a prova de cada um.
    public func poll(chainID: String, oldOrderIDs: [String]? = nil) async -> RenewWaitStatus {
        var status = RenewWaitStatus()
        guard let network = networks[chainID] else { return status }
        var drop: [String: String] = [:]
        var neverSent: [String: String] = [:]
        // 16/12/2026: os registros lidos ate 4 ao mesmo tempo (o limite dos RPCs publicos); antes, um por um, e 56 ordens
        // levavam minutos por passada. Cada registro so mexe no dele (gravacoes atomicas, `deps.update`).
        let pending = await records(chainID: chainID, oldOrderIDs: oldOrderIDs)
        let outcomes = (try? await OrderedReads.run(count: pending.count, width: Self.pollWidth) { index in
            await pollOne(pending[index], chainID: chainID, network: network)
        }) ?? pending.map { _ in .waiting }
        for (record, outcome) in zip(pending, outcomes) {
            guard let old = record.replacement?.oldOrderID else { continue }
            switch outcome {
            case .neverSent(let notice): neverSent[old] = notice
            case .waiting: status.waiting.append(old)
            case .stillOpen:
                status.cowStillOpen.append(old)
                status.waiting.append(old)
            case .drop(let notice): drop[old] = notice
            case .converted(let hash):
                status.converted[old] = hash
                status.waiting.append(hash)
            case .ready: status.ready.append(old)
            }
        }
        await readyMemo.note(status.ready, at: deps.now())
        if !neverSent.isEmpty {
            // So sai o registro que AINDA esta como nunca transmitido, na mesma gravacao (o lote pode ter acabado de marca-lo).
            let removed = RenewIDsBox()
            let wallet = walletID
            let wanted = Array(neverSent.keys)
            // Auditoria final de 16/12/2026: o motivo tambem vai a gravacao (`RenewDropNotes`), como nas outras retiradas.
            let notes = Dictionary(neverSent.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
            do {
                try await RenewDropNotes.$current.withValue(notes) {
                  try await deps.update { list in
                    let (next, gone) = LimitReplacements.droppingNeverBroadcast(oldOrderIDs: wanted, wallet: wallet, in: list)
                    removed.set(gone)
                    return next
                  }
                }
                for (old, notice) in neverSent {
                    if removed.value.contains(old.lowercased()) { drop[old] = notice } else { status.waiting.append(old) }
                }
            } catch {
                status.waiting += wanted
                status.dropPending += wanted.map { $0.lowercased() }
            }
        }
        let regular = drop.filter { neverSent[$0.key] == nil }
        if !regular.isEmpty {
            let pending = await dropRecords(Array(regular.keys), notices: regular)
            status.dropPending += pending
            // A retirada que nao gravou: o registro fica, e a passada seguinte (ou a conferencia do app) decide de novo.
            for old in regular.keys where pending.contains(old.lowercased()) {
                drop[old] = nil
                status.waiting.append(old)
            }
        }
        status.gone = drop
        return status
    }

    /// Quantos registros a passada le ao mesmo tempo.
    static let pollWidth = 4

    enum PollOutcome: Sendable, Equatable { case neverSent(String), waiting, stillOpen, drop(String), converted(String), ready }

    /// A passada de um registro (a regra de sempre, a mesma ordem): nunca transmitido, a marca do fora da cadeia, a prova.
    func pollOne(_ record: LimitRenewal, chainID: String, network: any RenewBatchNetwork) async -> PollOutcome {
        guard let replacement = record.replacement else { return .waiting }
        let old = replacement.oldOrderID
        // Pentest de 15/12/2026, N4: o cancelamento da 1inch que nunca foi transmitido (a marca de transmitido nunca foi
        // gravada) sai logo, sem esperar as 24 h; antes da marca da CoW (a do par nunca sai sem a 1inch).
        if let notice = await CancellationWait.neverBroadcast(record, now: deps.now(), status: { await network.transactionStatus($0) }) {
            return .neverSent(notice)
        }
        if RenewOffchainMarker.isMarker(replacement) {
            switch await resolveMarker(replacement, network: network) {
            case .stamped: break
            case .waiting: return .waiting
            case .stillOpen: return .stillOpen
            case .drop(let notice): return .drop(notice)
            case .converted(let hash): return .converted(hash)
            }
        }
        let current = await records(chainID: chainID, oldOrderIDs: [old]).first ?? record
        switch await network.replacementState(current, now: deps.now()) {
        case .ready: return .ready
        case .waiting: return .waiting
        case .gone(let notice): return .drop(notice)
        }
    }

    enum MarkerOutcome: Equatable { case stamped, waiting, stillOpen, drop(String), converted(String) }

    /// A marca do fora da cadeia sem a hora do aceite (o app morreu entre o envio e a gravacao, a resposta nao veio certa, a
    /// rede nao deu a hora, ou a mensagem nao chegou a sair), pela regra de `RenewOffchainMarker.step`.
    func resolveMarker(_ replacement: LimitRenewal.Replacement, network: any RenewBatchNetwork) async -> MarkerOutcome {
        let deps = deps
        let action = await RenewOffchainMarker.step(replacement, now: deps.now, state: { await network.cowOrderState(uid: $0) },
                                                    chainTime: { await network.chainTime() },
                                                    oneInchStatus: { await network.transactionStatus($0) }, sleep: deps.sleep)
        let old = replacement.oldOrderID
        switch action {
        case .stamp(let at)?:
            do {
                try await deps.update { LimitReplacements.updatingCoWOffchainCancel(oldOrderID: old, acceptedAt: at, in: $0) }
                return .stamped
            } catch { return .waiting }
        case .noteOpen(let at)?:
            try? await deps.update { LimitReplacements.notingCoWOpenSeen(oldOrderID: old, at: at, in: $0) }
            return .stillOpen
        case .stillOpen?: return .stillOpen
        case .drop(let notice)?: return .drop(notice)
        case .keepCoW?:
            guard let hash = await convertPair(replacement) else { return .waiting }
            return .converted(hash)
        case .wait?, nil: return .waiting
        }
    }

    // MARK: Criacao

    /// A ordem nova de um registro da troca (o lote ou a retomada). nil: o registro nao refaz a ordem (o ativo que a carteira
    /// nao resolve, ou a regra do fora da cadeia: a antiga da CoW cancelada fora da cadeia so e trocada por uma na CoW).
    public static func create(from record: LimitRenewal, network: any RenewBatchNetwork) -> Result<RenewCreate, RenewRefusalText> {
        guard let replacement = record.replacement else { return .failure(RenewRefusalText(Self.noProofYet)) }
        guard let sell = network.asset(id: record.sellAssetID), let buy = network.asset(id: record.buyAssetID) else {
            return .failure(RenewRefusalText(Self.assetMissing))
        }
        let venue = record.venue ?? .cow
        let cancelledOffchain = replacement.oldVenue != .oneInch
            && (replacement.cowCancelOffchainAt != nil || replacement.cowOffchainBatch == true)
        guard !cancelledOffchain || venue != .oneInch else { return .failure(RenewRefusalText(Self.wrongBookAfterOffchain)) }
        var twin: LimitTwinTarget? = replacement.twinOf.map { venue == .oneInch ? .cow(uid: $0) : .oneInch(hash: $0) }
        var validFor: TimeInterval? = twin == nil ? record.validFor : nil
        // Pentest de 15/12/2026, L6: o registro de antes da A3 (a gemea na CoW de uma ordem da 1inch no lugar da ordem da CoW
        // do mesmo par): o mesmo prazo daria o MESMO UID da cancelada, que a CoW nunca aceita de novo, e a retomada era recusada
        // para sempre. A ordem nova sai na CoW com o prazo novo de 30 dias, separada (o par exige o mesmo prazo nas duas
        // metades), e o resumo diz isso (`unpairedAfterA3`).
        if Self.unpairs(replacement, venue: venue) {
            twin = nil
            validFor = RenewBatchPlanner.validFor
        }
        let replacesOneInch = replacement.oldVenue == .oneInch ? replacement.oldOrderID : replacement.oneInchHash
        return .success(RenewCreate(
            rowID: replacement.oldOrderID.lowercased(), chain: network.chain, account: network.account, sell: sell, buy: buy,
            amountIn: record.amountIn, minimumOut: record.minimumOut, venue: venue, validFor: validFor,
            twinOf: twin, replacesCoW: replacement.oldVenue == .oneInch ? nil : replacement.oldOrderID.lowercased(),
            replacesOneInch: replacesOneInch?.lowercased(), replacesOneInchSlot: replacesOneInch == nil ? nil : replacement.oneInchSlot,
            shownSold: replacement.oldVenue == .oneInch ? 0 : replacement.shownSold,
            // I3: a hora de onde o prazo conta, a da rodada que gravou o registro (o L6 de cima conta de agora: prazo novo).
            validFrom: twin == nil && !Self.unpairs(replacement, venue: venue) ? replacement.deadlineBase : nil
        ))
    }

    /// L6: o registro e o de antes da A3 (a gemea na CoW de uma da 1inch, no lugar da CoW cancelada com o mesmo prazo).
    public static func unpairs(_ replacement: LimitRenewal.Replacement, venue: LimitOrderVenue) -> Bool {
        guard venue == .cow, replacement.twinOf != nil, replacement.oldVenue != .oneInch else { return false }
        return LimitTwinOffer.reusesCancelledUID(replacing: replacement.oldOrderID, twinValidTo: nil)
    }

    /// Pentest de 15/12/2026, F8: as chaves "token|spender" (hex sem `0x`, minusculas) que a ordem nova usa: o relayer da CoW
    /// no livro da CoW, o router da 1inch no da 1inch.
    static func spenderKeys(_ create: RenewCreate) -> Set<String> {
        guard case .token(let contract) = create.sell.kind, let token = try? EVMAddress(contract) else { return [] }
        var spenders: [EVMAddress] = []
        if create.venue != .oneInch { spenders.append(CoWProtocol.vaultRelayer) }
        if create.venue != .cow { spenders.append(OneInchProtocol.router) }
        return Set(spenders.map { approvalKey(token: token, spender: $0) })
    }

    static func approvalKey(token: EVMAddress, spender: EVMAddress) -> String {
        Hex.encode(token.bytes).lowercased() + "|" + Hex.encode(spender.bytes).lowercased()
    }

    /// F8: as autorizacoes que o plano da ordem nova leva (o `approve(spender, valor)` de cada transacao). Uma transacao que nao
    /// e um `approve` reconhecido conta como as de todos os livros da ordem (o lado seguro: as que dependem dela nao vao).
    static func approvalKeys(_ plan: SigningPlan, create: RenewCreate) -> Set<String> {
        var keys = Set<String>()
        for transaction in RenewBatchComposer.evmTransactions(plan) {
            if transaction.value.isZero, transaction.data.count == 68, Array(transaction.data.prefix(4)) == TradeOutcome.approveSelector,
               let spender = try? EVMAddress("0x" + Hex.encode(Array(transaction.data[16..<36]))) {
                keys.insert(approvalKey(token: transaction.to, spender: spender))
            } else {
                keys.formUnion(spenderKeys(create))
            }
        }
        return keys
    }

    /// Pentest de 15/12/2026, F3: o mesmo aviso ANTES de assinar (a revisao do lote e a da retomada de uma ordem so).
    public static let unpairsBeforeSigning = kitText("A ordem nova vai para a CoW com prazo novo de 30 dias, separada da ordem da 1inch que continua aberta. As duas podem executar, e você venderia o dobro: cancele uma delas depois, se quiser só uma.")

    /// F3: a marca que a revisao pede antes de assinar a ordem nova separada da 1inch que fica: a mesma da ordem nas duas
    /// (`DualLimitPlanner.dualAcknowledgementText`), com o dobro desta venda.
    public static func unpairedAcknowledgement(_ create: RenewCreate) -> String {
        unpairedAcknowledgement(amountIn: create.amountIn, sell: create.sell)
    }

    public static func unpairedAcknowledgement(amountIn: BigUInt, sell: Asset) -> String {
        DualLimitPlanner.dualAcknowledgementText(double: TradeText.tokenAmount(amountIn * BigUInt(2), decimals: sell.decimals, symbol: sell.symbol))
    }

    /// L6: o aviso da ordem nova que saiu separada da 1inch que ficou.
    public static let unpairedAfterA3 = kitText("A ordem nova saiu na CoW com prazo novo de 30 dias, separada da ordem da 1inch que ficou aberta. As duas podem executar, e você venderia o dobro: cancele uma delas se quiser só uma.")

    /// Monta ate `chunkSize` ordens novas: as dos registros `oldOrderIDs` (a prova lida de novo AGORA; sem ela, de fora) e as
    /// sem antiga (`extras`, a gemea de uma ordem que fica e nao e cancelada). Confere a soma das taxas contra o saldo. Erro:
    /// o texto para a tela (o saldo nao cobre, ou nao foi lido).
    public func prepareCreates(chainID: String, oldOrderIDs: [String], extras: [RenewCreate] = []) async throws -> RenewCreatePrep {
        guard let network = networks[chainID] else { throw SendEngineError.message(Self.balanceUnknown) }
        var excluded: [RenewRefusedCreate] = []
        var creates: [RenewCreate] = []
        var cowCancels: [String: CoWCancelReference] = [:]
        var oneInchCancels: [String: OneInchCancelReference] = [:]
        let stored = await records(chainID: chainID, oldOrderIDs: oldOrderIDs)
        var remaining: [String] = []
        var unpaired = Set<String>()
        var waiting: [String] = []
        // Pentest de 16/12/2026, F1: uma linha (`rowID`) entra uma vez so por montagem, venha do registro ou de `extras`.
        var seen = Set<String>()
        // 16/12/2026: a prova de cada registro do bloco lida ate 4 ao mesmo tempo, antes (antes, uma por uma). O resto da regra
        // e o de sempre: so entra o registro pronto AGORA.
        let considered = Array(stored.prefix(Self.chunkSize))
        let now = deps.now()
        let memo = readyMemo
        let states: [LimitReplacementState] = (try? await OrderedReads.run(count: considered.count, width: Self.pollWidth) { index -> LimitReplacementState in
            // A prova que a passada da espera acabou de ler pronta nao e lida de novo aqui; o motor le de novo ao montar.
            if let old = considered[index].replacement?.oldOrderID, await memo.fresh(old, now: now, within: Self.readyReuse) { return .ready }
            return await network.replacementState(considered[index], now: now)
        }) ?? considered.map { _ in .waiting }
        for (position, record) in stored.enumerated() {
            guard let replacement = record.replacement else { continue }
            if creates.count >= Self.chunkSize || position >= considered.count { remaining.append(replacement.oldOrderID); continue }
            let create: RenewCreate
            switch Self.create(from: record, network: network) {
            case .success(let built): create = built
            case .failure(let text):
                excluded.append(RenewRefusedCreate(create: Self.placeholder(record, network: network), reason: text.text))
                continue
            }
            // Re-auditoria: a linha repetida nao some calada; vai para as de fora, com o motivo.
            guard seen.insert(create.rowID.lowercased()).inserted else {
                excluded.append(RenewRefusedCreate(create: create, reason: RenewBatchComposer.duplicateUID))
                continue
            }
            // A prova, agora: nenhuma ordem nova sai de um registro que nao esta pronto. H7: sem a prova agora, a espera (so o
            // veredito tira, e quem tira e a espera das provas, com o aviso dela).
            switch states[position] {
            case .ready: break
            case .waiting:
                waiting.append(replacement.oldOrderID)
                continue
            case .gone(let notice):
                // O veredito (a antiga executou, o cancelamento falhou): fica de fora, com o aviso dele.
                excluded.append(RenewRefusedCreate(create: create, reason: notice.isEmpty ? Self.noProofYet : notice))
                continue
            }
            if let cow = replacement.cowCancel { cowCancels[cow.uidText] = cow }
            if let one = await network.oneInchCancel(for: replacement) { oneInchCancels[one.hashText] = one }
            // F3: a ordem nova separada da 1inch que fica: a revisao avisa e pede a marca antes de assinar.
            if Self.unpairs(replacement, venue: create.venue) { unpaired.insert(create.rowID.lowercased()) }
            creates.append(create)
        }
        var remainingExtras: [RenewCreate] = []
        for extra in extras {
            guard seen.insert(extra.rowID.lowercased()).inserted else {
                excluded.append(RenewRefusedCreate(create: extra, reason: RenewBatchComposer.duplicateUID))
                continue
            }
            guard extra.replacesCoW == nil, extra.replacesOneInch == nil else {
                excluded.append(RenewRefusedCreate(create: extra, reason: Self.noProofYet))
                continue
            }
            if creates.count >= Self.chunkSize { remainingExtras.append(extra) } else { creates.append(extra) }
        }
        guard !creates.isEmpty else {
            var empty = RenewCreatePrep(chainID: chainID, plans: RenewCreatePlans(planned: [], refused: []), combined: nil,
                                        remaining: remaining, remainingExtras: remainingExtras, excluded: excluded)
            empty.waiting = waiting
            return empty
        }
        let plan = RenewBatchNetworkPlan(chain: network.chain, account: network.account, cowCancels: [], oneInchCancels: [],
                                         creates: creates, records: [])
        let queue = await deps.nonceQueue(chainID)
        let wallet = walletID
        // Auditoria de 17/12/2026, M5: a montagem tem prazo (`RenewBatchComposer.assemblyBudget`); o que passar dele fica para a
        // confirmacao seguinte, como o que passa de `chunkSize` (`remaining` / `remainingExtras`).
        // The deadline and its checks read the injected clock (`deps.now`), and the list retry pauses with `deps.sleep`.
        let deadline = deps.now().addingTimeInterval(RenewBatchComposer.assemblyBudget)
        let plans = await OneInchFeeCache.$current.withValue(feeCache) {
            await RenewBatchComposer.$assemblyClock.withValue(deps.now) {
                await RenewBatchComposer.$assemblySleep.withValue(deps.sleep) {
                    await RenewBatchComposer.$assemblyDeadline.withValue(deadline) {
                        await network.planCreates(plan, walletID: wallet, cowCancels: cowCancels, oneInchCancels: oneInchCancels, nonceQueue: queue)
                    }
                }
            }
        }
        for later in plans.deferred {
            if later.replacesCoW == nil, later.replacesOneInch == nil {
                remainingExtras.append(later)
            } else if let old = stored.first(where: { $0.replacement?.oldOrderID.lowercased() == later.rowID.lowercased() })?.replacement?.oldOrderID {
                remaining.append(old)
            }
        }
        let built = plans.planned.map(\.plan)
        if !built.isEmpty {
            guard let balance = await network.nativeBalance() else { throw SendEngineError.message(Self.balanceUnknown) }
            try RenewBatchComposer.requireFees(built, nativeBalance: balance, l1PerTransaction: network.l1PerTransaction)
        }
        let combined = built.isEmpty ? nil : built.count == 1 ? built[0] : try SigningPlan.limitOrderBatch(built)
        var prep = RenewCreatePrep(chainID: chainID, plans: plans, combined: combined, remaining: remaining,
                                   remainingExtras: remainingExtras, excluded: excluded, unpaired: unpaired)
        prep.waiting = waiting
        return prep
    }

    /// Correcao H: as gemeas sem antiga (`extras`) que voltam para a montagem seguinte. So as de que nada saiu: o plano venceu
    /// antes de assinar, a assinatura nao veio (o dono desistiu, ou falhou), ou a gravacao antes do envio falhou; mais as que
    /// nao couberam nesta montagem (`remainingExtras`). Depois de qualquer envio, a incerta e a nao enviada NUNCA voltam (sem
    /// registro, nada confere se ela ja saiu): vao ao resumo com `extraNotResent` / `extraNotSent`.
    public static func extrasToRetry(_ prep: RenewCreatePrep, after result: RenewCreateResult) -> [RenewCreate] {
        let planned = prep.plans.planned.map(\.create).filter { $0.replacesCoW == nil && $0.replacesOneInch == nil }
        switch result {
        case .expired, .notSigned, .notSaved: return planned + prep.remainingExtras
        // Pentest de 15/12/2026, N3: a que parou porque o app travou (e as seguintes) nunca chegou ao envio: volta.
        case .sent(let report):
            let locked = report.locked.filter { $0.replacesCoW == nil && $0.replacesOneInch == nil }
            return locked + prep.remainingExtras
        }
    }

    /// Correcao H: o aviso de uma gemea sem antiga que o lote nao manda de novo (nil: a ordem tem registro, a retomada confere).
    public static func extraNotice(_ create: RenewCreate, uncertain: Bool) -> String? {
        guard create.replacesCoW == nil, create.replacesOneInch == nil else { return nil }
        return uncertain ? extraNotResent : extraNotSent
    }

    static func placeholder(_ record: LimitRenewal, network: any RenewBatchNetwork) -> RenewCreate {
        let asset = Asset.native(network.chain)
        return RenewCreate(rowID: record.replacement?.oldOrderID.lowercased() ?? record.orderID, chain: network.chain,
                           account: network.account, sell: network.asset(id: record.sellAssetID) ?? asset,
                           buy: network.asset(id: record.buyAssetID) ?? asset, amountIn: record.amountIn, minimumOut: record.minimumOut,
                           venue: record.venue ?? .cow, validFor: nil, twinOf: nil, replacesCoW: nil, replacesOneInch: nil,
                           replacesOneInchSlot: nil, shownSold: 0)
    }

    /// Assina as ordens novas montadas (uma confirmacao), grava as tentativas de TODAS numa gravacao so antes de enviar a
    /// primeira, anota os nonces e envia uma a uma (`RenewBatchSender`: recusa segue, incerta para, 429 espera e confere).
    public func executeCreates(_ prep: RenewCreatePrep) async -> RenewCreateResult {
        // O envio e as consultas de presenca esperam a vez na 1inch com a paciencia do lote (`OneInchRateLimiter`, 15/12/2026).
        // A linha "Enviando…" da tela fica na ordem que espera a vez: e a que esta sendo enviada.
        await OneInchRateLimiter.$patience.withValue(.patient) { await executeCreatesPaced(prep) }
    }

    private func executeCreatesPaced(_ prep: RenewCreatePrep) async -> RenewCreateResult {
        guard networks[prep.chainID] != nil, let combined = prep.combined else { return .sent(RenewCreateReport()) }
        guard !combined.isExpired(now: deps.now()) else { return .expired }
        // Pentest de 15/12/2026, N3: a epoca da sessao na assinatura; conferida antes de cada envio. Pentest de fechamento de
        // 15/12/2026, I1: lida ANTES de assinar, e nao depois: travar e destravar durante a assinatura tambem segura o envio.
        let epoch = await deps.sessionEpoch()
        let signed: [SignedTransaction]
        switch await deps.sign(combined) {
        case .signed(let all): signed = all
        case .cancelled: return .notSigned(nil)
        case .failed(let text): return .notSigned(text)
        }
        return await sendCreatesPaced(prep, signed: signed, epoch: epoch)
    }

    /// O que vem depois da assinatura das ordens novas de uma rede (16/12/2026: separado para `executeCreatesAll`, que assina
    /// todas as redes numa confirmacao so). Chamar dentro da paciencia do lote (`OneInchRateLimiter.patience`).
    /// H2 (17/12/2026): quanto o envio em ritmo de `count` ordens pode levar, com folga: 10 minutos mais 20 s por ordem (o
    /// espaco entre envios, a vez da 1inch no trilho do lote, a espera do recibo da autorizacao, as esperas do 429), ate 2 h.
    static func pacedSendAllowance(_ count: Int) -> TimeInterval {
        min(2 * 3_600, 600 + 20 * TimeInterval(max(count, 0)))
    }

    /// Auditoria 3 de 17/12/2026, L-C: a vida que o envio da aos planos do bloco, fixa: 2 h. O envio para de comecar ordens em
    /// `RenewBatchSender.blockWallCeiling` (80 min), e a ultima que comecou dura no maximo o teto dela (`rowWallCeiling`, 10
    /// min) mais a ultima volta (a presenca, 60 s + 15 s; a vez da 1inch, ate 5 min; a espera do recibo da autorizacao, ate 5
    /// min): abaixo de 2 h. Antes, `pacedSendAllowance` (10 min mais 20 s por ordem) ficava curta para um bloco pequeno com
    /// 429, e as entradas das seguintes venciam no meio. As assinaturas (`signed`) so vivem nesta chamada: no maximo isso.
    static let pacedKeep: TimeInterval = 2 * 3_600
    /// L-C: quando uma ordem comeca a esperar a 1inch (429), a vida dos planos e estendida de novo por isto (nunca encurta).
    static let waitingKeep: TimeInterval = 30 * 60

    func sendCreatesPaced(_ prep: RenewCreatePrep, signed: [SignedTransaction], epoch: Int?) async -> RenewCreateResult {
        guard let network = networks[prep.chainID], let combined = prep.combined else { return .sent(RenewCreateReport()) }
        let planned = prep.plans.planned
        guard signed.count == combined.transactions.count else { return .notSaved(Self.noReferences) }
        // Travada ja aqui (ou travou e destravou durante a assinatura): nada e anotado nem enviado.
        guard await sameSession(epoch) else { return .notSaved(LimitReplacements.notSaved) }
        // Auditoria de 17/12/2026, H2: as assinaturas chegaram; os planos do bloco (as entradas pendentes do motor, so dado
        // publico: a ordem, o UID, o hash, o appData) ficam vivos pelo tempo que o envio em ritmo pode levar
        // (`pacedSendAllowance`). Antes venciam 10 minutos depois da montagem, e o envio de um bloco grande parava no meio. As
        // assinaturas em si (`signed`, `parts`) so vivem nesta chamada e saem com ela.
        let sendStart = deps.now()
        await network.keepPending(planned.map(\.plan), until: sendStart.addingTimeInterval(max(Self.pacedKeep, Self.pacedSendAllowance(planned.count))))
        var slices: [[SignedTransaction]] = []
        var offset = 0
        for item in planned {
            slices.append(Array(signed[offset..<offset + item.plan.transactions.count]))
            offset += item.plan.transactions.count
        }
        // Os ids que cada uma vai ter, e os de uma tentativa anterior (a retomada): qualquer um existindo, ela ja saiu.
        let before = await deps.load()
        let wallet = walletID
        func record(_ create: RenewCreate) -> LimitRenewal? {
            guard create.replacesCoW != nil || create.replacesOneInch != nil else { return nil }
            return before.first { $0.walletID == wallet && $0.replacement?.oldOrderID.lowercased() == create.rowID }
        }
        // (`RenewBatchComposer.describe` tirou do plano: `LimitRenewal.plannedOrderIDs` e a ordem da 1inch.)
        let newIDs = planned.map { item in [item.cowUID, item.oneInchHash].compactMap { $0?.lowercased() } }
        var attempted = Set<Int>()
        for (index, item) in planned.enumerated() where !(record(item.create)?.replacement?.attemptedOrderIDs ?? []).isEmpty {
            attempted.insert(index)
        }
        // Pentest de 15/12/2026, A1: esta rodada e dona das tentativas que anota (`attemptedBy`). Logo antes de cada envio, o
        // registro e lido de novo: sumiu, ou outra tela anotou depois (o dono mudou), a ordem nao sai daqui.
        let token = UUID().uuidString
        let notedAt = deps.now()
        do {
            let pairs = zip(planned, newIDs).compactMap { item, ids in record(item.create).map { ($0.replacement!.oldOrderID, ids) } }
            if !pairs.isEmpty {
                try await deps.update { list in
                    pairs.reduce(list) { LimitReplacements.notingAttempt(oldOrderID: $1.0, ids: $1.1, in: $0, at: notedAt, by: token) }
                }
            }
        } catch {
            return .notSaved(LimitReplacements.notSaved)
        }
        let after = await deps.load()
        // Os ids tentados que ja estavam no registro antes da anotacao desta rodada (lidos DEPOIS dela: uma anotacao de outra
        // tela entre a leitura de `before` e a desta rodada tambem conta). Com qualquer um, a presenca e conferida antes.
        var known: [Set<String>] = []
        for (index, item) in planned.enumerated() {
            let own = Set(newIDs[index])
            let stored = after.first { $0.walletID == wallet && $0.replacement?.oldOrderID.lowercased() == item.create.rowID }?.replacement
            let prior = Set((stored?.attemptedOrderIDs ?? []).map { $0.lowercased() }).subtracting(own)
            if record(item.create) != nil, !prior.isEmpty { attempted.insert(index) }
            known.append(prior.union(own))
        }
        let knownIDs = known
        let recordKeys = planned.map { record($0.create)?.orderID }
        // Os ids das ordens novas de OUTRAS trocas (as tentadas e as enviadas, e as que este registro ja sabe que sao de outra,
        // `foreignOrderIDs`): nunca contam como a desta (a presenca), e uma ordem nova com um desses ids seria a mesma ordem
        // (duas linhas iguais com o mesmo prazo dao o mesmo UID na CoW): nao sai, e a montagem seguinte tem outro prazo.
        let others: [Set<String>] = planned.map { item in
            let own = record(item.create).flatMap { mine in after.first { $0.orderID == mine.orderID } }
            var set = Set((own?.replacement?.foreignOrderIDs ?? []).map { $0.lowercased() })
            for other in after where other.walletID == walletID && other.orderID != own?.orderID {
                set.formUnion(((other.replacement?.attemptedOrderIDs ?? []) + (other.replacement?.newOrderIDs ?? [])).map { $0.lowercased() })
            }
            return set
        }
        let box = SubmissionBox()
        let parts = slices
        let deps = deps
        // Pentest de 15/12/2026, F8: as autorizacoes que cada ordem leva, e as de que ela depende sem levar (a primeira do mesmo
        // token e do mesmo spender neste bloco leva a de todas, `RenewBatchComposer.planRound`).
        let carried: [Set<String>] = planned.map { Self.approvalKeys($0.plan, create: $0.create) }
        let needed: [Set<String>] = planned.indices.map { Self.spenderKeys(planned[$0].create).subtracting(carried[$0]) }
        // Correcao G: antes de mandar de novo uma ordem ja tentada (de outra rodada, ou depois de um 429), espera
        // `presenceAfterAttempt` desde a tentativa gravada (a desta rodada vem depois de qualquer envio anterior) e desde o
        // ultimo envio desta rodada, e le a presenca duas vezes, `presenceRecheck` uma da outra. "Existe" em qualquer uma:
        // enviada. "Sem resposta" em qualquer uma: incerta, o envio para. So "nao existe" nas duas manda de novo.
        // Pentest de 15/12/2026, A13: o registro e o desta carteira, e "enviada" devolve so os ids que existem (lidos um a um);
        // nenhum confirmado sozinho, incerta.
        /// Os ids tentados desta ordem (sem os de outra troca) e desde quando contar a espera.
        @Sendable func attemptedIDs(_ index: Int) async -> (ids: [String], since: Date) {
            let item = planned[index]
            let current = await deps.load()
            let stored = current.first { $0.walletID == wallet && $0.replacement?.oldOrderID.lowercased() == item.create.rowID }?.replacement
                ?? after.first { $0.walletID == wallet && $0.replacement?.oldOrderID.lowercased() == item.create.rowID }?.replacement
            let ids = Array(Set(((stored?.attemptedOrderIDs ?? []) + newIDs[index]).map { $0.lowercased() }).subtracting(others[index])).sorted()
            let since = [stored?.attemptedAt ?? notedAt, notedAt, await box.lastSubmit(index)].compactMap { $0 }.max() ?? notedAt
            return (ids, since)
        }
        /// "Existe": so os ids que existem, lidos um a um; nenhum confirmado sozinho, incerta.
        @Sendable func confirmedIDs(_ ids: [String]) async -> [String]?? {
            var confirmed: [String] = []
            for id in ids where await network.presence(ids: [id]) == .exists { confirmed.append(id) }
            return confirmed.isEmpty ? nil : .some(confirmed)
        }
        @Sendable func presence(_ index: Int) async -> [String]?? {
            let (ids, since) = await attemptedIDs(index)
            // Todos os ids desta sao de outra troca: nada a conferir que seja desta (o envio abaixo recusa a ordem igual).
            guard !ids.isEmpty else { return .some(nil) }
            let wait = since.addingTimeInterval(Self.presenceAfterAttempt).timeIntervalSince(deps.now())
            if wait > 0 { await deps.sleep(.milliseconds(Int64((wait * 1000).rounded(.up)))) }
            var absent = 0
            for read in 0..<2 {
                if read > 0 { await deps.sleep(Self.presenceRecheck) }
                // Auditoria 2 de 17/12/2026, item 2: cada leitura com UMA lista da 1inch do dono (`OrderPresenceRound`, a faixa na
                // rede antes), e nao a consulta pelo hash mais a lista por id: depois de um 429, a conferencia gastava 4 chamadas
                // da chave que outros ja esgotavam.
                let read = await OrderPresenceRound.$current.withValue(OrderPresenceRound()) { await network.presence(ids: ids) }
                switch read {
                case .exists: return await confirmedIDs(ids)
                case .unknown: return nil
                case .absent: absent += 1
                }
            }
            return absent == 2 ? .some(nil) : nil
        }
        // Bug hunt H6 (17/12/2026): as ja tentadas do bloco tem a presenca lida ANTES do envio, todas, ate 4 ao mesmo tempo, com
        // UMA espera para todas (a maior das `presenceAfterAttempt`) e UMA `presenceRecheck` para a segunda leitura, so das
        // ausentes. Antes, cada uma esperava as dela no meio do envio (100 tentadas: mais de 25 minutos). A regra e a mesma:
        // existe em qualquer leitura, enviada; sem resposta, incerta; so ausente nas duas manda de novo. A resposta vale para a
        // primeira conferencia de cada ordem; a ausente lida ha mais de `presenceReuse` e lida de novo uma vez antes do envio
        // (so "existe" ou "sem resposta" mudam a decisao). Depois de um 429, a conferencia e a de sempre (`presence`).
        let early = PresenceMemo()
        if !attempted.isEmpty {
            var targets: [(index: Int, ids: [String])] = []
            var latest = deps.now()
            for index in attempted.sorted() {
                let (ids, since) = await attemptedIDs(index)
                guard !ids.isEmpty else { await early.put(index, .some(nil), at: deps.now()); continue }
                targets.append((index, ids))
                latest = max(latest, since.addingTimeInterval(Self.presenceAfterAttempt))
            }
            let wait = latest.timeIntervalSince(deps.now())
            if !targets.isEmpty, wait > 0 { await deps.sleep(.milliseconds(Int64((wait * 1000).rounded(.up)))) }
            var absent: [(index: Int, ids: [String])] = []
            for round in 0..<2 where !(round == 0 ? targets : absent).isEmpty {
                let asking = round == 0 ? targets : absent
                if round > 0 { await deps.sleep(Self.presenceRecheck) }
                // H2: uma lista da 1inch por leitura do bloco, dividida por todas as ordens dela (`OrderPresenceRound`).
                let reads = await OrderPresenceRound.$current.withValue(OrderPresenceRound()) {
                    (try? await OrderedReads.run(count: asking.count, width: Self.pollWidth) { await network.presence(ids: asking[$0].ids) })
                        ?? asking.map { _ in .unknown }
                }
                var stillAbsent: [(index: Int, ids: [String])] = []
                for (target, read) in zip(asking, reads) {
                    switch read {
                    case .exists: await early.put(target.index, await confirmedIDs(target.ids), at: deps.now())
                    case .unknown: await early.put(target.index, nil, at: deps.now())
                    case .absent:
                        if round == 0 { stillAbsent.append(target) } else { await early.put(target.index, .some(nil), at: deps.now()) }
                    }
                }
                if round == 0 { absent = stillAbsent }
            }
        }
        @Sendable func firstPresence(_ index: Int) async -> [String]?? {
            guard let (at, answer) = await early.take(index) else { return await presence(index) }
            // Enviada ou incerta: a resposta vale. Ausente nas duas: ainda ausente agora?
            guard case .some(.none) = answer, deps.now().timeIntervalSince(at) > Self.presenceReuse else { return answer }
            let (ids, _) = await attemptedIDs(index)
            guard !ids.isEmpty else { return .some(nil) }
            switch await network.presence(ids: ids) {
            case .exists: return await confirmedIDs(ids)
            case .unknown: return nil
            case .absent: return .some(nil)
            }
        }
        /// Pentest de 15/12/2026, A1: o registro desta ordem, lido AGORA, ainda e desta rodada? `nil`: sim, pode enviar. Um texto:
        /// nao sai (o registro saiu, ou outra tela anotou a tentativa dela depois desta). `check`: o registro ganhou ids tentados
        /// que esta rodada nao conhecia; a presenca decide antes.
        enum Ownership { case mine, handled(String), check }
        @Sendable func ownership(_ index: Int) async -> Ownership {
            guard let key = recordKeys[index] else { return .mine }
            guard let now = await deps.load().first(where: { $0.walletID == wallet && $0.orderID == key }),
                  let replacement = now.replacement else { return .handled(Self.handledGone) }
            if let ids = replacement.newOrderIDs, !ids.isEmpty { return .handled(Self.handledGone) }
            guard replacement.attemptedBy == token else { return .handled(Self.handledOther) }
            let unknown = Set((replacement.attemptedOrderIDs ?? []).map { $0.lowercased() }).subtracting(knownIDs[index])
            return unknown.isEmpty ? .mine : .check
        }
        /// Pentest de 15/12/2026, M1 e N1: a gemea sem antiga (sem registro) nao sai se a ordem que fica, ou a da linha, entrou
        /// numa troca em curso (o Editar, o Renovar ou o lote de outra tela) depois da montagem. Lido AGORA, antes de cada envio.
        @Sendable func extraHeld(_ index: Int) async -> String? {
            let create = planned[index].create
            guard recordKeys[index] == nil else { return nil }
            var ids = [create.rowID]
            switch create.twinOf {
            case .cow(let uid)?: ids.append(uid)
            case .oneInch(let hash)?: ids.append(hash)
            case nil: break
            }
            return LimitReplacements.blocking(ids, in: await deps.load()) == nil ? nil : Self.extraHeld
        }
        // Auditoria 2 de 17/12/2026, item 3: as ordens so da CoW sem transacao saem num trilho proprio, ate 4 ao mesmo tempo,
        // depois de TODAS as com transacao (as autorizacoes, de que elas dependem) terminarem; a 1inch e as nas duas seguem uma
        // a uma, na ordem, no trilho delas (a regra do par, a CoW antes da 1inch, e dentro do envio de cada uma). Toda a
        // contabilidade de cada linha (os ids tentados anotados antes, a presenca antes de reenviar, a incerta, o buraco das
        // autorizacoes) e por linha, em atores (`SubmissionBox`, `PresenceMemo`); a parada de uma para os dois trilhos.
        let withTransactions = Set(planned.indices.filter { !RenewBatchComposer.evmTransactions(planned[$0].plan).isEmpty })
        let cowLane = Set(planned.indices.filter { planned[$0].create.venue == .cow && !withTransactions.contains($0) })
        let marks = LimitedMarks()
        let chainID = prep.chainID
        let keptPlans = planned.map(\.plan)
        let report = await RenewBatchSender.send(count: planned.count, attempted: attempted, sleep: deps.sleep,
                                                 parallel: cowLane, before: withTransactions,
                                                 limited: { index, waiting in
            // Item 2: a tela diz que a 1inch esta limitando; a linha fica "enviando", nada sai de novo sem a presenca.
            if await marks.set(index, waiting) { await deps.waiting(chainID, waiting ? .oneInchRateLimited : nil) }
            // Auditoria 3, L-C: a ordem comecou a esperar: os planos do bloco ganham de novo `waitingKeep` (nunca encurta).
            if waiting { await network.keepPending(keptPlans, until: deps.now().addingTimeInterval(Self.waitingKeep)) }
        }, now: deps.now, blockDeadline: sendStart.addingTimeInterval(RenewBatchSender.blockWallCeiling), present: { index in
            let found = await firstPresence(index)
            // Pentest de 15/12/2026 (segunda passada, semente 2328 de novo): a ordem tentada antes que ja esta no livro conta
            // como enviada SEM passar pelo envio, e a transacao desta montagem (a autorizacao, com o nonce novo) nunca sai. Com
            // transacao, abre o buraco, como no envio: a seguinte com transacao nao transmite com o nonce a frente deste.
            if case .some(.some) = found, !RenewBatchComposer.evmTransactions(planned[index].plan).isEmpty {
                await box.openGap()
                // Pentest de 15/12/2026, F8: e a autorizacao desta montagem nao sai: as seguintes que dependiam dela nao vao.
                await box.noteApprovalsNotSent(carried[index])
            }
            return found
        }, submit: { index in
            let attempt = await submitOne(index)
            // Pentest de 15/12/2026, F8: a ordem que levava a autorizacao de um token (e spender) e nao saiu (recusada, ou de
            // outra tela): as seguintes deste bloco que dependiam dela nao vao. A incerta e a travada param o envio inteiro.
            // Auditoria 3 de 17/12/2026, INFO ii: a recusada cuja autorizacao ja confirmou na rede nao segura as que dependem
            // dela (a autorizacao esta la, qualquer que tenha sido a resposta do livro a ordem dela).
            switch attempt {
            case .refused: if !(await box.approvalsLanded(index)) { await box.noteApprovalsNotSent(carried[index]) }
            case .handled: await box.noteApprovalsNotSent(carried[index])
            case .sent, .rateLimited, .uncertain, .locked, .stopped: break
            }
            return attempt
        })
        /// Auditoria 3, L-B e L-C: tira da fila de nonces so as transacoes desta ordem que o motor diz que nunca transmitiu.
        @Sendable func release(_ index: Int, _ refused: TradeRefusedForSure) async {
            let unsent = Set(refused.unbroadcast.map { $0.lowercased() })
            let slice = parts[index].filter { unsent.contains($0.id.lowercased()) }
            if !slice.isEmpty { await deps.releaseNonces(planned[index].plan, slice) }
        }
        @Sendable func submitOne(_ index: Int) async -> RenewSendAttempt {
            let item = planned[index]
            // Leitura de seguranca de 14/12/2026: os nonces do lote sao seguidos (`plannedAhead`). Se uma ordem com transacao
            // (a autorizacao) nao saiu com certeza, a transacao de uma ordem seguinte iria com um nonce a frente de um buraco
            // e ficaria presa na rede. Dali em diante, so vao as ordens sem transacao; as com transacao ficam para depois
            // (recusadas aqui, o registro fica, e a montagem seguinte le os nonces de novo).
            let hasTransactions = !RenewBatchComposer.evmTransactions(item.plan).isEmpty
            // Pentest de 15/12/2026, N3: o app travou desde a assinatura: esta e as seguintes nao saem.
            guard await sameSession(epoch) else { return .locked }
            // Pentest de 15/12/2026, F8: so a primeira ordem de cada token (e spender) do bloco leva a autorizacao; as outras
            // dependem dela. A que a levava nao saiu: esta tambem nao sai (o registro fica para depois), com o texto do buraco.
            if !needed[index].isDisjoint(with: await box.approvalsNotSent) {
                if hasTransactions { await box.openGap() }
                return .refused(Self.nonceGap)
            }
            // Pentest de 15/12/2026 (segunda passada, achado do modelo, semente 2328): toda saida daqui sem transmitir a
            // transacao desta ordem (outra tela levou, a ordem ja estava no livro) abre o buraco, como as de baixo. Antes, a ordem
            // seguinte transmitia com o nonce a frente do desta, que nunca saiu.
            if let reason = await extraHeld(index) {
                if hasTransactions { await box.openGap() }
                return .handled(reason)
            }
            // Pentest de 15/12/2026, A1: antes de qualquer coisa, o registro ainda e desta rodada.
            switch await ownership(index) {
            case .mine: break
            case .handled(let reason):
                if hasTransactions { await box.openGap() }
                return .handled(reason)
            case .check:
                switch await presence(index) {
                case .some(.some(let ids)):
                    if hasTransactions {
                        await box.openGap()
                        // Pentest de fechamento de 15/12/2026, L5: como em `present:` acima, a autorizacao desta montagem nao
                        // sai; as seguintes que dependiam dela nao vao.
                        await box.noteApprovalsNotSent(carried[index])
                    }
                    return .sent(ids)
                case .some(.none): break
                case .none: return .uncertain(nil)
                }
            }
            // A ordem nova igual a de outra troca (o mesmo UID): nao sai. Com transacao, conta como buraco para as seguintes.
            if newIDs[index].contains(where: others[index].contains) {
                if hasTransactions { await box.openGap() }
                return .refused(Self.duplicateNotSent)
            }
            if hasTransactions {
                if await box.nonceGap { return .refused(Self.nonceGap) }
                do { try await deps.recordNonces(item.plan, parts[index]) } catch {
                    await box.openGap()
                    return .refused(LimitReplacements.notSaved)
                }
            }
            await deps.beforeCreate(item, parts[index])
            // E de novo logo antes do envio (a gravacao acima pode ter esperado): outra tela que anotou nesse meio leva a ordem.
            // Com transacao, os nonces ja anotados ficam a frente de um buraco: as seguintes com transacao nao vao.
            // Pentest de 15/12/2026, F1: e os nonces anotados desta ordem saem da fila (nada saiu), como na saida da trava abaixo.
            if case .handled(let reason) = await ownership(index) {
                if hasTransactions {
                    await box.openGap()
                    await deps.releaseNonces(item.plan, parts[index])
                }
                return .handled(reason)
            }
            if let reason = await extraHeld(index) {
                if hasTransactions {
                    await box.openGap()
                    await deps.releaseNonces(item.plan, parts[index])
                }
                return .handled(reason)
            }
            // Pentest de 15/12/2026, N3: e de novo logo antes do envio; os nonces anotados desta ordem saem da fila (nada saiu).
            guard await sameSession(epoch) else {
                if hasTransactions { await deps.releaseNonces(item.plan, parts[index]) }
                return .locked
            }
            await box.noteSubmit(index, deps.now())
            do {
                // Pentest de 15/12/2026, F2: a sessao conferida de novo depois da vez da 1inch, logo antes do POST.
                let submission = try await network.submit(parts[index], plan: item.plan, stillSameSession: { await sameSession(epoch) })
                await box.set(index, submission)
                // Item 3: com dois trilhos, o andamento conta as respondidas (e nao a posicao da ordem).
                let done = await box.answered()
                await deps.progress(done, planned.count)
                await deps.createProgress(prep.chainID, done, planned.count)
                return .sent(submission.ids)
            } catch let refused as TradeRefusedForSure where refused.sessionChanged || refused.senderStopped {
                // Auditoria 4 de 17/12/2026, INFO b: o envio em lote parado, visto pelo motor no ultimo instante, segue o mesmo
                // caminho da trava (nada mais saiu), e a ordem fica nao tentada (`.stopped`). A autorizacao ja confirmada na
                // rede nao abre buraco nem segura as dependentes (INFO ii).
                if refused.prerequisitesConfirmed {
                    await box.noteLanded(index)
                    if hasTransactions { await release(index, refused) }
                    return refused.senderStopped ? .stopped : .locked
                }
                // Auditoria 2 de 17/12/2026, item 3: o motor conferiu a sessao logo antes do livro (so as sem transacao): travou,
                // nada saiu. Como a trava conferida aqui antes do envio. Auditoria 3, L-B: agora para toda ordem, e antes de cada
                // transmissao; as transacoes que o motor nunca transmitiu saem da fila de nonces.
                if hasTransactions {
                    await box.openGap()
                    await release(index, refused)
                }
                return refused.senderStopped ? .stopped : .locked
            } catch let refused as TradeRefusedForSure {
                // A recusa certa de uma ordem com transacao: a transacao pode nao ter saido. Conta como buraco. Auditoria 3: salvo
                // com as transacoes de antes ja confirmadas na rede (os nonces foram usados; INFO ii), e as que o motor diz que
                // nunca transmitiu saem da fila de nonces (L-C: antes ficavam la, um nonce pendente fantasma).
                if refused.prerequisitesConfirmed { await box.noteLanded(index) }
                if hasTransactions, !refused.rateLimited, !refused.prerequisitesConfirmed { await box.openGap() }
                if hasTransactions { await release(index, refused) }
                if !refused.rateLimited {
                    let done = await box.answered()
                    await deps.progress(done, planned.count)
                    await deps.createProgress(prep.chainID, done, planned.count)
                }
                return refused.rateLimited ? .rateLimited : .refused(refused.reason)
            } catch let uncertain as TradeSubmissionUncertain {
                return .uncertain(uncertain.localizedDescription)
            } catch {
                return .uncertain(error.localizedDescription)
            }
        }
        var result = RenewCreateReport()
        var finished: [(String, [String])] = []
        var cleared: [(String, [String])] = []
        var extraIDs: [String] = []
        // Pentest de 15/12/2026, N3: depois da que parou por trava, as nao tentadas tambem sao "o app travou"; os ids que SO esta
        // rodada anotou (os de uma tentativa anterior ficam: a presenca decide) saem do registro.
        var lockedFrom: Int?
        var unlockedClears: [(String, [String])] = []
        for (index, outcome) in report.outcomes.enumerated() {
            let item = planned[index]
            if outcome == .locked || (lockedFrom != nil && outcome == .notTried) {
                if lockedFrom == nil { lockedFrom = index }
                result.locked.append(item.create)
                if let stored = record(item.create)?.replacement {
                    let earlier = Set((stored.attemptedOrderIDs ?? []).map { $0.lowercased() })
                    let mine = newIDs[index].filter { !earlier.contains($0) }
                    if !mine.isEmpty { unlockedClears.append((stored.oldOrderID, mine)) }
                }
                continue
            }
            // Auditoria de 17/12/2026, H2: a ordem que nunca chegou ao envio (`submit` nunca chamado: o envio parou antes dela,
            // ou a presenca nao respondeu) perde os ids que SO esta rodada anotou; os de uma tentativa anterior ficam (a presenca
            // decide). Antes ficavam todos, e a retomada esperava a presenca de cada uma (60 s e duas leituras) sem razao.
            var neverSubmitted = outcome == .notTried
            if case .uncertain = outcome { neverSubmitted = true }
            if neverSubmitted, await box.lastSubmit(index) == nil, let stored = record(item.create)?.replacement {
                let earlier = Set((stored.attemptedOrderIDs ?? []).map { $0.lowercased() })
                let mine = newIDs[index].filter { !earlier.contains($0) }
                if !mine.isEmpty { unlockedClears.append((stored.oldOrderID, mine)) }
            }
            switch outcome {
            case .sent(let ids):
                if let old = record(item.create)?.replacement?.oldOrderID { finished.append((old, ids)) } else { extraIDs += ids }
                var created = RenewCreated(create: item.create, plan: item.plan, submission: await box.get(index), ids: ids, record: record(item.create))
                // Pentest de 15/12/2026, A7: a nas duas sem o hash da 1inch nos ids chegou so a CoW. O aviso diz isso; a parte
                // da 1inch nunca e tentada de novo pelo lote (o dono usa "Criar tambem na 1inch").
                if item.create.venue == .both, let hash = item.oneInchHash?.lowercased(), !ids.contains(where: { $0.lowercased() == hash }) {
                    created.partialNote = created.submission?.note ?? Self.dualOneInchMissing
                }
                // L6: a do registro de antes da A3 saiu separada da 1inch que ficou: o aviso diz isso.
                if let replacement = created.record?.replacement, Self.unpairs(replacement, venue: item.create.venue) {
                    created.partialNote = Self.unpairedAfterA3
                }
                result.created.append(created)
            case .handled(let reason):
                result.handled.append(RenewRefusedCreate(create: item.create, reason: reason))
            case .refused(let reason):
                if let old = record(item.create)?.replacement?.oldOrderID { cleared.append((old, newIDs[index])) }
                // Correcao C: a gemea na 1inch de uma CoW que fica, no lugar da 1inch ja cancelada: o aviso diz isso antes.
                let twinOfKept = item.create.replacesOneInch != nil && item.create.replacesCoW == nil && item.create.twinOf != nil
                result.refused.append(RenewRefusedCreate(create: item.create, reason: twinOfKept ? Self.oneInchTwinNotCreated + " " + reason : reason))
            case .uncertain:
                result.uncertain.append(item.create)
            case .notTried:
                result.notTried.append(item.create)
            case .locked:
                break
            }
        }
        let done = finished, refusedIDs = cleared, extras = extraIDs.map { $0.lowercased() }
        if !unlockedClears.isEmpty {
            // So no registro cuja ultima anotacao ainda e desta rodada (`attemptedBy`). Travado, a gravacao falha: os ids ficam,
            // e a rodada seguinte confere a presenca antes de enviar (correcao G).
            let clears = unlockedClears
            try? await deps.update { list in
                clears.reduce(list) { current, entry in
                    let key = LimitRenewal.replacementPrefix + entry.0
                    guard current.contains(where: { $0.walletID == wallet && $0.orderID == key && $0.replacement?.attemptedBy == token }) else {
                        return current
                    }
                    return LimitReplacements.clearingAttempt(oldOrderID: entry.0, ids: entry.1, in: current)
                }
            }
        }
        if !done.isEmpty || !refusedIDs.isEmpty || !extras.isEmpty {
            // A ordem que saiu leva o registro dela embora (e os ids dela viram "de outra troca" nos outros); a recusada perde os
            // ids tentados e fica para a pergunta de sempre ("Criar a ordem nova agora?"). Pentest de 15/12/2026, A8: os ids das
            // gemeas sem antiga que sairam tambem viram "de outra troca" nos registros desta carteira.
            try? await deps.update { list in
                let finishedList = done.reduce(list) { LimitReplacements.finishing(oldOrderID: $1.0, newIDs: $1.1, in: $0) }
                let clearedList = refusedIDs.reduce(finishedList) { LimitReplacements.clearingAttempt(oldOrderID: $1.0, ids: $1.1, in: $0) }
                return LimitReplacements.notingForeign(extras, wallet: wallet, in: clearedList)
            }
        }
        for created in result.created { await deps.afterCreated(created) }
        result.refused = prep.plans.refused + result.refused
        // Item 2: o envio parou por 429 alem da paciencia: as que ficaram (`notTried`) esperam a 1inch, e a tela diz isso.
        if await marks.stoppedOn(report) { result.waitReason = .oneInchRateLimited }
        return .sent(result)
    }
}

/// A marca do fora da cadeia sem a hora do aceite (`LimitRenewal.Replacement.cowOffchainBatch`), resolvida pela API da CoW. O
/// condutor e a conferencia das trocas do app (`LimitRenewalCenter.refreshReplacements`, e a do Android) usam a mesma regra
/// (`step`).
public enum RenewOffchainMarker {
    public enum Resolution: Sendable, Equatable {
        /// A API mostra a antiga cancelada e a rede deu a hora: esta hora vai ao registro (a maior entre a da rede e o relogio,
        /// correcao E). Nunca antes do aceite: so alonga a espera da prova.
        case stamp(Date)
        /// A API mostra a antiga aberta e a folga ainda nao comecou (a mensagem nunca saiu): anotar agora em `cowOpenSeenAt`.
        case noteOpen
        /// A API ainda mostra a antiga aberta, dentro da folga: a tela do lote pode oferecer "Cancelar na CoW" de novo.
        case stillOpen
        /// A API mostra a antiga aberta passada a folga: a segunda leitura (`RenewBatchDriver.openRecheck` depois) decide.
        case openPastGrace
        /// Sem resposta da API, ou cancelada sem a hora da rede: nada muda agora.
        case wait
        /// O registro sai, com o aviso (ja executada ou vencida; ou nada provado ate a desistencia).
        case drop(String)
    }

    /// O que a passada da espera faz com o registro marcado (`step`).
    public enum Action: Sendable, Equatable {
        case stamp(Date)
        /// Anotar a primeira leitura aberta (`LimitReplacements.notingCoWOpenSeen`) e tratar como `stillOpen`.
        case noteOpen(Date)
        case stillOpen
        case wait
        case drop(String)
        /// Correcao C: o par com a 1inch cancelada e a CoW aberta (duas leituras, passada a folga): o registro vira o da gemea
        /// na 1inch (`LimitReplacements.convertingToOneInchTwin`), e o aviso e `RenewBatchDriver.keptCoW`.
        case keepCoW
    }

    /// O registro marcado do fora da cadeia, ainda sem a hora do aceite e sem transacao na rede.
    public static func isMarker(_ replacement: LimitRenewal.Replacement) -> Bool {
        replacement.cowOffchainBatch == true && replacement.cowCancelOffchainAt == nil && replacement.cowCancelTx == nil
            && replacement.oldVenue != .oneInch
    }

    /// A linha nas duas (o par): a antiga da CoW e a irma da 1inch, as duas canceladas.
    public static func isPair(_ replacement: LimitRenewal.Replacement) -> Bool {
        replacement.oldVenue != .oneInch && replacement.oneInchHash != nil
    }

    /// De quando a folga de "a CoW ainda mostra aberta" conta (correcao D): o ultimo envio, ou a primeira leitura aberta de quem
    /// nunca enviou. Nunca `savedAt`. nil: a folga ainda nao comecou.
    public static func graceStart(_ replacement: LimitRenewal.Replacement) -> Date? {
        [replacement.cowCancelSentAt, replacement.cowOpenSeenAt].compactMap { $0 }.max()
    }

    /// nil: o registro nao tem a marca sem hora (nada a resolver). So a decisao de uma leitura; a do par (a 1inch) e a segunda
    /// leitura ficam em `step`.
    public static func resolve(_ replacement: LimitRenewal.Replacement, state: OrderProgress.State?, chainTime: Date?, now: Date) -> Resolution? {
        guard isMarker(replacement) else { return nil }
        let age = now.timeIntervalSince(replacement.savedAt)
        // Correcao F: a mesma idade do registro. Sem prova ate as 24 h de vida dele, sai; o estado da antiga nao e conhecido, e
        // o aviso manda conferir a lista. Antes disso, a falta de resposta nao e veredito: espera (build 27, 17/12/2026).
        let gaveUp = age > CancellationWait.replacementReadyLifetime
        switch state {
        case .cancelled?:
            if let chainTime { return .stamp(CancellationWait.offchainAcceptedAt(device: now, chain: chainTime)) }
            return gaveUp ? .drop(RenewBatchDriver.markerUnproven) : .wait
        case .open?:
            guard let start = graceStart(replacement) else {
                return age > CancellationWait.replacementReadyLifetime ? .openPastGrace : .noteOpen
            }
            return now.timeIntervalSince(start) > RenewBatchDriver.offchainMarkerGrace
                || age > CancellationWait.replacementReadyLifetime ? .openPastGrace : .stillOpen
        case .filled?, .expired?:
            return .drop(isPair(replacement) ? RenewBatchDriver.pairCoWEnded : RenewBatchDriver.oldEnded)
        case nil:
            return gaveUp ? .drop(RenewBatchDriver.markerUnproven) : .wait
        }
    }

    /// Uma passada sobre o registro marcado. O par primeiro le o recibo da 1inch dele (correcao A): so com ela confirmada a
    /// CoW dele anda; falhou, o registro sai (nada da linha foi cancelado, se a mensagem da CoW nunca saiu); pendente ou sem
    /// resposta, espera ate a desistencia. Depois a API da CoW (`resolve`); aberta passada a folga, a segunda leitura
    /// `RenewBatchDriver.openRecheck` depois tambem aberta tira o registro ("a CoW nao mostrou"), ou converte o do par.
    public static func step(_ replacement: LimitRenewal.Replacement, now: @Sendable () -> Date,
                            state: @Sendable (String) async -> OrderProgress.State?, chainTime: @Sendable () async -> Date?,
                            oneInchStatus: @Sendable (String) async -> TransferStatus?,
                            sleep: @Sendable (Duration) async -> Void) async -> Action? {
        guard isMarker(replacement) else { return nil }
        let gaveUp = now().timeIntervalSince(replacement.savedAt) > CancellationWait.replacementReadyLifetime
        let pair = isPair(replacement)
        if pair {
            let status: TransferStatus?
            if let transaction = replacement.oneInchCancelTx, !transaction.isEmpty { status = await oneInchStatus(transaction) } else { status = nil }
            switch status {
            case .confirmed?: break
            case .failed?:
                return .drop(replacement.cowCancelSentAt == nil ? RenewBatchDriver.pairCancelFailed : RenewBatchDriver.markerUnproven)
            case .pending?, nil:
                return gaveUp ? .drop(RenewBatchDriver.markerUnproven) : .wait
            }
        }
        let uid = replacement.oldOrderID
        let first = await state(uid)
        let time = first == .cancelled ? await chainTime() : nil
        switch resolve(replacement, state: first, chainTime: time, now: now()) {
        case .stamp(let at)?: return .stamp(at)
        case .noteOpen?: return .noteOpen(now())
        case .stillOpen?: return .stillOpen
        case .wait?, nil: return .wait
        case .drop(let notice)?: return .drop(notice)
        case .openPastGrace?:
            await sleep(RenewBatchDriver.openRecheck)
            switch await state(uid) {
            case .open?: return pair ? .keepCoW : .drop(RenewBatchDriver.cowStillOpenNotice)
            case .cancelled?:
                guard let chain = await chainTime() else { return .wait }
                return .stamp(CancellationWait.offchainAcceptedAt(device: now(), chain: chain))
            case .filled?, .expired?: return .drop(pair ? RenewBatchDriver.pairCoWEnded : RenewBatchDriver.oldEnded)
            case nil: return .wait
            }
        }
    }
}

/// O texto de uma recusa (para o `Result` de `RenewBatchDriver.create(from:)`).
public struct RenewRefusalText: Error, Sendable, Equatable {
    public let text: String
    public init(_ text: String) { self.text = text }
}

/// Pentest de 15/12/2026, A2: o "achei um registro com a mesma chave" de dentro da gravacao (`RenewBatchDependencies.update`).
/// Pentest de 15/12/2026, N4: as antigas que a gravacao tirou de verdade (de dentro de `RenewBatchDependencies.update`).
final class RenewIDsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var ids = Set<String>()
    func set(_ value: Set<String>) { lock.withLock { ids = value } }
    var value: Set<String> { lock.withLock { ids } }
}

final class RenewConflictFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}

actor SubmissionBox {
    private var items: [Int: TradeSubmission] = [:]
    /// Uma ordem com transacao nao saiu com certeza: as transacoes seguintes do lote nao vao (os nonces sao seguidos).
    private(set) var nonceGap = false
    func openGap() { nonceGap = true }
    /// Pentest de 15/12/2026, F8: as autorizacoes (token e spender, `RenewBatchDriver.approvalKeys`) de ordens deste bloco que
    /// nao sairam: as ordens seguintes que dependiam delas nao vao.
    private(set) var approvalsNotSent = Set<String>()
    func noteApprovalsNotSent(_ keys: Set<String>) { approvalsNotSent.formUnion(keys) }
    /// Auditoria 3 de 17/12/2026, INFO ii: as ordens recusadas cujas autorizacoes ja tinham CONFIRMADO na rede
    /// (`TradeRefusedForSure.prerequisitesConfirmed`): as que dependem delas seguem.
    private var landed = Set<Int>()
    func noteLanded(_ index: Int) { landed.insert(index) }
    func approvalsLanded(_ index: Int) -> Bool { landed.contains(index) }
    private var submits: [Int: Date] = [:]
    func set(_ index: Int, _ submission: TradeSubmission) { items[index] = submission }
    /// A hora do ultimo envio da ordem `index` nesta rodada (correcao G: o reenvio depois de um 429 espera a partir dela).
    func noteSubmit(_ index: Int, _ at: Date) { submits[index] = at }
    func lastSubmit(_ index: Int) -> Date? { submits[index] }
    func get(_ index: Int) -> TradeSubmission? { items[index] }
    /// Item 3 (17/12/2026): quantas ordens ja tiveram resposta (o andamento, com dois trilhos).
    private var answers = 0
    func answered() -> Int {
        answers += 1
        return answers
    }
}

/// Auditoria 2 de 17/12/2026, item 2: as ordens esperando a 1inch (429) agora. `set` devolve se a rede mudou de estado (a
/// primeira que espera, ou a ultima que voltou), para a tela ser avisada uma vez.
actor LimitedMarks {
    private var waiting = Set<Int>()
    private var stopped = Set<Int>()
    func set(_ index: Int, _ on: Bool) -> Bool {
        let before = waiting.isEmpty
        if on { waiting.insert(index); stopped.insert(index) } else { waiting.remove(index); stopped.remove(index) }
        return before != waiting.isEmpty
    }
    /// A ordem que esperava a 1inch e terminou sem envio (`notTried`): o envio parou por ela.
    func stoppedOn(_ report: RenewBatchSendReport) -> Bool {
        stopped.contains { report.outcomes.indices.contains($0) && report.outcomes[$0] == .notTried }
    }
}

/// H6 (17/12/2026): a presenca das ja tentadas lida antes do envio, uma vez por ordem (`take` tira).
/// Auditoria de 17/12/2026, H2: uma leitura de presenca do bloco inteiro (`sendCreatesPaced`) le a lista da 1inch do dono UMA
/// vez por rede (`OneInchClient.orders(owner:statuses:)`), em vez de duas chamadas da 1inch por id (a consulta pelo hash e a
/// lista). Cada leitura do bloco (a primeira e a segunda, `presenceRecheck` depois) tem a dela: a segunda le de novo. Fora de
/// uma leitura do bloco (`current` nil), a presenca e a de sempre. A falha nao fica (quem pergunta depois pergunta de novo).
actor OrderPresenceRound {
    @TaskLocal static var current: OrderPresenceRound?
    private var lists: [String: Task<OneInchOrderList, any Error>] = [:]

    func oneInchList(chain: Chain, owner: EVMAddress, read: @escaping @Sendable () async throws -> OneInchOrderList) async throws -> OneInchOrderList {
        let key = "\(chain.id)|\(Hex.encode(owner.bytes))"
        let task = lists[key] ?? Task { try await read() }
        lists[key] = task
        do { return try await task.value } catch {
            if lists[key] == task { lists[key] = nil }
            throw error
        }
    }
}

actor PresenceMemo {
    private var answers: [Int: (Date, [String]??)] = [:]
    func put(_ index: Int, _ answer: [String]??, at: Date) { answers[index] = (at, answer) }
    func take(_ index: Int) -> (Date, [String]??)? { answers.removeValue(forKey: index) }
}
