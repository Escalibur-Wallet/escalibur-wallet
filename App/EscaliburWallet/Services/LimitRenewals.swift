import CryptoKit
import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import Foundation
import os
import UserNotifications

// O registro de "Refazer quando vencer" (`LimitRenewal`) e o que sobra de cada ordem vencida (`TradeEngine.renewalLeft`) moram no
// Kit (LimitRenewalCheck.swift), os mesmos no iOS e no Android, em qualquer livro: so na CoW, so na 1inch e nas duas (29/11/2026).
// Sem servidor, e com a chave so no iPhone, nada refaz a ordem sozinho: o app avisa com uma notificacao local quando o prazo acaba
// e, na abertura seguinte, pergunta se refaz. Refazer passa pela mesma revisao, voz, PIN ou Face ID e assinatura de qualquer ordem.

/// Uma ordem vencida, pronta para a pergunta: o que ainda falta vender (ela pode ter
/// saido em parte) e o minimo pelo mesmo preco.
struct DueRenewal: Identifiable, Equatable {
    let record: LimitRenewal
    let chain: Chain
    let sell: Asset
    let buy: Asset
    let amountIn: BigUInt
    let minimumOut: BigUInt
    /// Quanto da ordem vencida chegou a sair, de 0 a 1.
    let filledFraction: Double

    var id: String { record.orderID }

    /// O minimo pelo que falta vender, no preco da ordem: para cima, nunca abaixo dele.
    static func minimum(_ record: LimitRenewal, remaining: BigUInt) -> BigUInt {
        guard !record.amountIn.isZero else { return 0 }
        return (record.minimumOut * remaining + record.amountIn - BigUInt(1)) / record.amountIn
    }
}

/// Uma troca de ordem tirada sem a ordem nova (pedido de 16/12/2026): o registro inteiro (o par, o valor, o minimo, os livros,
/// as antigas), o motivo e a hora. Gravada na MESMA gravacao que tira o registro; a lista de ordens mostra ate o dono
/// dispensar ("Dispensar"; nesta versao sem "Criar de novo"). Nada de segredo: o que o registro da troca ja guardava.
struct DroppedReplacement: Codable, Equatable, Identifiable, Sendable {
    let record: LimitRenewal
    let reason: String
    let at: Date
    /// Auditoria do iOS de 17/12/2026, M4: o que se sabe da antiga (`RenewOldOrderState`, cru), pelo veredito do Kit que tirou
    /// a troca, gravado na mesma hora; nil (gravado antes deste build): desconhecido. Nunca deduzido do texto gravado depois.
    var oldState: String? = nil
    /// Auditoria 8 de 18/12/2026, F2: tirada pelo "Desistir" de uma troca sem resposta (`discardStuck`). Uma tentativa anterior
    /// pode ter criado a ordem nova: a linha nunca oferece "Criar de novo". nil (gravado antes deste build, ou outro motivo): nao.
    var gaveUp: Bool? = nil

    /// F2: a linha do "Desistir".
    var givenUp: Bool { gaveUp == true }

    /// O estado gravado da antiga. O "Criar de novo" do cartao (build 27, 17/12/2026) nao depende dele: abre a ordem limite
    /// preenchida, e a conferencia de sempre do motor (o saldo, a soma das ordens abertas, a antiga ainda aberta) decide.
    var oldOrder: RenewOldOrderState { oldState.flatMap(RenewOldOrderState.init(rawValue:)) ?? .unknown }

    /// A antiga (minuscula).
    var id: String { (record.replacement?.oldOrderID ?? record.orderID).lowercased() }

    /// O teto da lista (as mais novas ficam).
    static let limit = 60

    /// Os registros de `before` que nao estao em `after` e tem motivo em `notes` (pela antiga minuscula) entram na lista; a
    /// mesma antiga substitui a entrada anterior. O registro que ficou na lista nunca entra, com ou sem nota.
    /// `gaveUp` (F2): as entradas desta chamada sao do "Desistir".
    static func noting(removedFrom before: [LimitRenewal], to after: [LimitRenewal], notes: [String: String], at: Date,
                       in list: [DroppedReplacement]?, gaveUp: Bool = false) -> [DroppedReplacement]? {
        guard !notes.isEmpty else { return list }
        let lowered = Dictionary(notes.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        let left = Set(after.map(\.orderID))
        var out = list ?? []
        for record in before where !left.contains(record.orderID) {
            guard let old = record.replacement?.oldOrderID.lowercased(), let reason = lowered[old] else { continue }
            out.removeAll { $0.id == old }
            out.append(DroppedReplacement(record: record, reason: reason, at: at, oldState: RenewOldOrderState.of(verdict: reason).rawValue,
                                          gaveUp: gaveUp ? true : nil))
        }
        return Array(out.suffix(limit))
    }
}

/// Auditoria de 18/12/2026, F1: a tentativa da etapa 2 nao foi anotada porque nao ha id da ordem nova ou o registro da troca
/// desta antiga ja nao esta na lista. Quem chama nao envia nada.
struct ReplacementAttemptUnrecorded: Error {}

@MainActor
@Observable
final class LimitRenewalCenter {
    static let shared = LimitRenewalCenter()
    nonisolated static let category = "ordem-limite"

    /// So as redes com andamento de ordem lido da rede: a CoW (e, nas redes dela, a 1inch, pela faixa do invalidador). No XRP
    /// Ledger e na Stellar a oferta que some pode ter executado, e o app nao saberia se refaz.
    static func supports(_ chain: Chain) -> Bool { CoWProtocol.supports(chain) }

    private(set) var due: [DueRenewal] = []
    /// Deixadas para depois nesta abertura do app.
    var postponed: Set<String> = []
    /// Cada leitura sobe a geracao, e so a ultima grava: a de outra carteira, ou de antes de travar, nao poe as vencidas
    /// dela na pergunta (revisao da decima terceira passada).
    private var generation = 0

    /// So as da carteira escolhida: a de outra carteira nunca vira pergunta nem ordem nesta.
    func pending(for wallet: UUID?) -> [DueRenewal] {
        due.filter { !postponed.contains($0.id) && $0.record.walletID == wallet }
    }

    /// Ao travar e ao apagar tudo (`wallet` nil): nada da leitura de antes fica para a pergunta, e a leitura em curso nao
    /// grava. Ao remover uma carteira, so as vencidas dela saem (a leitura em curso ja confere se a carteira existe).
    /// Bug hunt M3 (17/12/2026): o "Agora nao" da folha do fim do prazo (`postponed`, so os ids das vencidas) vale ate apagar
    /// tudo (`erasing`) ou remover a carteira; antes, travar o esquecia, e a folha voltava a cada destravar.
    func forget(_ wallet: UUID? = nil, erasing: Bool = false) {
        guard let wallet else {
            due = []
            if erasing { postponed = [] }
            generation += 1
            // Auditoria do iOS de 17/12/2026: nenhum registro pronto fica na memoria com o app travado; a leitura seguinte, ao
            // destravar, o traz de volta. O "Agora nao" (`postponedReplacements`) vale enquanto o app estiver aberto, como
            // antes (re-auditoria: o cartao ja mostra as pendentes; a pergunta nao volta a cada destravar).
            readyReplacements = []
            askableIDs = []
            stuckReplacements = []
            // Auditoria 8 de 18/12/2026, F1: as leituras sem resposta contam so com o app destravado; travar recomeca a conta.
            unknownPasses = [:]
            firstUnknownThisRun = [:]
            return
        }
        let leaving = Set(due.filter { $0.record.walletID == wallet }.map(\.id))
        due.removeAll { $0.record.walletID == wallet }
        postponed.subtract(leaving)
    }

    /// A ordem da lista com refazer ligado: a da CoW e a so da 1inch pelo id, a irma da 1inch de uma dupla pelo hash dela.
    func isRenewing(_ orderID: String, session: AppSession) -> Bool {
        let id = orderID.lowercased()
        return session.metadata.limitRenewals?.contains { !$0.isReplacement && ($0.orderID.lowercased() == id || $0.oneInchHash?.lowercased() == id) } == true
    }

    /// Depois de a ordem ir para a rede: guarda os dados e agenda o aviso do fim do prazo. O livro e o prazo saem da ordem
    /// enviada (`LimitRenewal(plan:ids:request:)`): o `validTo` do UID da CoW, ou a expiracao gravada na da 1inch, nunca o hash
    /// de 32 bytes lido como UID. `plan`: nil so na lista da fria, que so tem ordens da CoW.
    /// `notify`: o aviso do fim do prazo. A carteira com passphrase fica sem ele: a hora do aviso e o fim do prazo da ordem,
    /// e liga o aviso a ordem e ao dono; a pergunta aparece ao destravar (setima passada de 03/11/2026).
    func register(ids: [String], plan: SigningPlan?, request: LimitOrderRequest, session: AppSession, notify: Bool) {
        guard Self.supports(request.chain), let record = LimitRenewal(plan: plan, ids: ids, request: request) else { return }
        let orderID = record.orderID
        var list = session.metadata.limitRenewals ?? []
        list.removeAll { $0.orderID == orderID }
        list.append(record)
        session.metadata.limitRenewals = list
        try? session.persist()
        if notify { Self.scheduleNotice(record) }
    }

    /// Editar mudando so o "Refazer quando vencer" (`LimitRenewOnlyEdit`, 09/12/2026): grava ou tira o registro da ordem aberta,
    /// sem cancelar nem assinar nada, e sem rede. A gravacao recusada volta como erro, e a lista fica como estava. O aviso do
    /// fim do prazo segue a mesma regra do envio (`notify`: a carteira com passphrase fica sem ele).
    func applyRenewOnly(_ change: LimitRenewOnlyEdit.Change, session: AppSession, notify: Bool) throws {
        guard session.phase == .unlocked else { throw WalletError.locked }
        let before = session.metadata.limitRenewals
        session.metadata.limitRenewals = LimitRenewOnlyEdit.applying(change, to: before ?? [])
        do { try session.persist() } catch {
            session.metadata.limitRenewals = before
            throw error
        }
        switch change {
        case .turnOn(let record):
            if notify { Self.scheduleNotice(record) }
        case .turnOff(let orderID):
            Self.forgetNotices([orderID])
            due.removeAll { $0.id.lowercased() == orderID.lowercased() }
        }
    }

    // MARK: Edicao ou renovacao em curso (M4 partes 2 e 3, 08/12/2026)

    /// As trocas cujo cancelamento a rede ja provou: a pergunta "Criar a ordem nova agora?" (`LimitRenewalPrompts`).
    private(set) var readyReplacements: [LimitRenewal] = []
    /// As prontas da pergunta "Criar a ordem nova agora?" e "Criar as N ordens novas agora?": so as que a ultima leitura
    /// terminada achou prontas e que seguem prontas (`askableIDs`).
    var askableReplacements: [LimitRenewal] { readyReplacements.filter { askableIDs.contains($0.orderID) } }
    /// O que saiu com aviso e nao fica gravado (a ordem da CoW que ficou com a gemea na 1inch): o alerta e o cartao da lista
    /// de ordens. As trocas tiradas sem a nova ficam gravadas (`droppedReplacements`), ate o dono dispensar.
    var replacementNotices: [String] = []
    /// Pedido de 16/12/2026: as antigas (minusculas) cujo registro esta sendo lido agora ("conferindo N" no cartao).
    private(set) var checkingReplacements: Set<String> = []
    /// As prontas que a pergunta pode mostrar (build 27, 17/12/2026): fixadas no FIM de cada leitura. Durante a leitura,
    /// `readyReplacements` cresce uma a uma (o cartao mostra cada pronta na hora), e a pergunta lida dali abria a de uma
    /// ordem (0 -> 1) e a fechava sozinha em seguida (1 -> 2, a do lote). A que deixa de estar pronta sai na hora.
    private var askableIDs: Set<String> = []
    /// O aviso que a leitura levantou, mostrado no fim dela, junto com as prontas: no meio, abria e era trocado pela pergunta.
    @ObservationIgnored private var heldNotices: [String] = []
    @ObservationIgnored private var replacementRead: Task<Void, Never>?
    @ObservationIgnored private var watch: Task<Void, Never>?
    /// Sobe a cada troca de carteira (`cancelReads`): o vigia cancelado nao apaga o que veio depois dele.
    @ObservationIgnored private var watchEpoch = 0
    /// As leituras das vencidas no ar (`refresh`), pela geracao de cada uma.
    @ObservationIgnored private var expiryReads: [Int: Task<[Int: LimitRenewalLeft], Never>] = [:]

    /// Outra carteira foi escolhida (`AppSession.onWalletChange`, 17/12/2026): as leituras da anterior param na hora (as
    /// vencidas, as trocas em curso e o vigia de 20 s), e nada delas grava depois. A leitura da nova sai pelo intervalo da troca
    /// (`WalletSwitchGap`), pelo `refresh` que a escolha dispara (`LimitRenewalPrompts`).
    func cancelReads() {
        generation += 1
        expiryReads.values.forEach { $0.cancel() }
        expiryReads = [:]
        replacementRead?.cancel()
        replacementRead = nil
        watch?.cancel()
        watch = nil
        watchEpoch &+= 1
    }
    /// As que o dono adiou nesta abertura: a pergunta volta na proxima.
    var postponedReplacements: Set<String> = []

    /// Auditoria do iOS de 17/12/2026, H4: as antigas (minusculas) cuja etapa 2 esta aberta numa revisao (a edicao ou a retomada
    /// de uma ordem, `TradeReviewFlow`). A pergunta da raiz nao aparece para elas por cima da tela viva: "Desistir" tirava o
    /// registro debaixo dela, e "Criar a ordem nova" abria uma segunda revisao da mesma ordem. Contadas: a mesma antiga em duas
    /// telas so sai quando as duas fecham. Nao e o `claimBatch` (o lote tem dono e regras proprias).
    private var screenHolds: [String: Int] = [:]
    var screenHeld: Set<String> { Set(screenHolds.keys) }

    func holdOnScreen(_ oldOrderID: String) {
        screenHolds[oldOrderID.lowercased(), default: 0] += 1
    }

    func releaseFromScreen(_ oldOrderID: String) {
        let id = oldOrderID.lowercased()
        guard let count = screenHolds[id] else { return }
        screenHolds[id] = count > 1 ? count - 1 : nil
    }

    /// Bug hunt L1 (17/12/2026): o toque no aviso de ordem pede a lista de ordens (a aba Trocar rola ate ela). Sobe a cada toque.
    private(set) var ordersCardRequest = 0

    /// O toque no aviso: a lista de ordens na frente, e o "Agora nao" das trocas desta carteira deixa de valer (o dono veio por
    /// causa delas).
    func showOrdersCard(session: AppSession) {
        ordersCardRequest += 1
        guard let wallet = session.selectedWallet?.id else { return }
        let mine = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: wallet).map(\.orderID)
        postponedReplacements.subtract(mine)
    }

    /// Grava o registro antes de o cancelamento sair. Recusada, o erro sobe e nada e enviado. A fria fica so na sessao (os
    /// metadados dela nunca vao ao disco); a carteira com passphrase grava como os registros de refazer de sempre, sem aviso
    /// do sistema.
    /// Pentest de 15/12/2026, N1: so grava se nenhuma outra troca em curso (o lote, outra tela) segura a antiga ou a irma; senao
    /// o erro com `LimitReplacements.inProgress` sobe e nada e cancelado. `ownSavedAt`: a hora do registro que ESTA tela ja
    /// gravou (o "Enviar de novo"). Devolve a hora do registro gravado agora.
    @discardableResult
    func saveReplacement(next: LimitOrderRequest, old: OpenOrder, cancelTransaction: String?, renew: Bool = false,
                         ownSavedAt: Date? = nil, session: AppSession) throws -> Date {
        guard session.phase == .unlocked else { throw SendEngineError.message(LimitReplacements.notSaved) }
        if let blocked = blocking(old, ownSavedAt: ownSavedAt, session: session) { throw SendEngineError.message(blocked) }
        let slot = old.venue == .oneInch ? DualLimitTwinStore.oneInchSlot(of: old, session: session)
            : old.siblingID.flatMap { _ in DualLimitTwinStore.twin(cowUID: old.id, session: session)?.oneInchSlot }
        let record = LimitReplacements.record(walletID: next.walletID, chainID: next.chain.id, sellAssetID: next.sell.id,
                                              buyAssetID: next.buy.id, amountIn: next.amountIn, minimumOut: next.minimumOut,
                                              validFor: next.validFor, venue: next.venue, old: old, cancelTransaction: cancelTransaction,
                                              oneInchSlot: slot, renewLimit: renew)
        let before = session.metadata.limitRenewals
        _ = try LimitReplacements.addingSingle(record, old: old, to: before ?? [], ownSavedAt: ownSavedAt) { list in
            session.metadata.limitRenewals = list
            do { try session.persist() } catch {
                session.metadata.limitRenewals = before
                throw error
            }
        }
        // Pedido do dono de 17/12/2026: as moedas da ordem nova ficam guardadas com o registro (nome, simbolo, casas e logo de
        // quem esta fora da lista), para o cartao e a pergunta mostrarem a logo e o valor mesmo sem o saldo do token.
        rememberAssets([next.sell, next.buy], wallet: next.walletID, session: session)
        return record.replacement?.savedAt ?? Date()
    }

    /// Pedido do dono de 17/12/2026: as moedas fora da lista de um registro de troca, guardadas na lista dos tokens ja negociados
    /// (`TradedAssets.remember`: nome, simbolo, casas e logo; a da fria so na sessao). So as que ainda nao estao la: nada e
    /// gravado de novo a toa. O registro (`LimitRenewal`, do Kit) guarda so os ids; e por aqui que a linha resolve as moedas.
    func rememberAssets(_ assets: [Asset], wallet: UUID, session: AppSession) {
        let known = Set((session.metadata.tradedAssets ?? []).map(\.id))
        let fresh = assets.filter { $0.origin != nil && !known.contains($0.id) }
        guard !fresh.isEmpty, session.phase == .unlocked else { return }
        TradedAssets.remember(fresh, session: session, wallet: wallet)
    }

    /// O que o registro vende e o minimo, para a pergunta da raiz: o texto da conferencia de preco (`resumeCheck`) ou, sem as
    /// duas moedas resolvidas, a linha do cartao (o contrato curto no lugar da moeda que o app nao conhece).
    func describe(_ record: LimitRenewal, session: AppSession, portfolio: Portfolio) -> String {
        if let text = resumeCheck(record, session: session, portfolio: portfolio)?.1 { return text }
        guard let chain = Chain.all.first(where: { $0.id == record.chainID }) else { return "" }
        func line(_ value: BigUInt, _ id: String) -> String {
            let asset = Self.resolved(id, chain: chain, session: session, portfolio: portfolio)
            let text = RenewAllOrder.amount(value, asset, id: id, chain: chain)
            guard let asset, let contract = Self.unlistedContract(asset) else { return text }
            return text + " · " + contract
        }
        let sell = line(record.amountIn, record.sellAssetID)
        let buy = line(record.minimumOut, record.buyAssetID)
        return String(localized: "Vende \(sell) na \(chain.name)") + "\n" + String(localized: "por no mínimo \(buy)")
    }

    /// Pentest de 15/12/2026, N1 e M1: o texto da recusa quando a ordem (ou a irma) esta numa troca em curso (o registro, de
    /// qualquer tela) ou nas maos do lote aberto (`batchHandled`, que inclui a ordem que fica de uma gemea sem antiga). nil: livre.
    func blocking(_ order: OpenOrder, ownSavedAt: Date? = nil, session: AppSession) -> String? {
        blocking(ids: [order.id, order.siblingID].compactMap { $0 }, ownSavedAt: ownSavedAt, session: session)
    }

    /// O mesmo, pelos ids (pentest de 15/12/2026, F5: a gemea, pela ordem que fica).
    func blocking(ids orderIDs: [String], ownSavedAt: Date? = nil, session: AppSession) -> String? {
        let ids = orderIDs.map { $0.lowercased() }
        if ids.contains(where: batchHandled.contains) { return LimitReplacements.inProgress }
        return LimitReplacements.blocking(ids, in: session.metadata.limitRenewals ?? [], ownSavedAt: ownSavedAt) == nil ? nil : LimitReplacements.inProgress
    }

    func noteReplacementCoWCancel(oldOrderID: String, reference: CoWCancelReference, session: AppSession) {
        guard let list = session.metadata.limitRenewals else { return }
        session.metadata.limitRenewals = LimitReplacements.updatingCoWCancel(oldOrderID: oldOrderID, transaction: reference.transaction,
                                                                            base: reference.base, in: list)
        try? session.persist()
    }

    /// M1 das ordens (revisao final de 08/12/2026): os ids da ordem NOVA (`LimitRenewal.plannedOrderIDs`, do plano assinado)
    /// vao para o registro da troca ANTES do envio da etapa 2. O app que fecha entre o envio e a resposta deixa o id gravado, e
    /// a retomada pergunta a rede por ele em vez de perguntar ao dono (a ordem saia em dobro).
    ///
    /// Auditoria 4 de 17/12/2026: os ids gravados sao a trava contra a ordem em dobro depois de o app reabrir. A gravacao
    /// recusada (disco, travado) segura o envio: o registro volta ao de antes e o erro sobe; quem chama nao envia nada.
    ///
    /// Auditoria de 18/12/2026, F1: sem ids, ou sem o registro da troca desta antiga na lista (tirado por outra tela, pelo
    /// "Desistir", pela conferencia que achou a nova criada), nada foi anotado: `ReplacementAttemptUnrecorded` sobe e quem chama
    /// nao envia, como o `Renovacoes.anotarTentativa` do Android (`.semRegistro`). Antes voltava calado, e a ordem saia sem trava.
    func noteAttempt(oldOrderID: String, ids: [String], session: AppSession) throws {
        guard session.phase == .unlocked else { throw WalletError.locked }
        guard !ids.isEmpty, let list = session.metadata.limitRenewals,
              list.contains(where: { $0.orderID == LimitRenewal.replacementPrefix + oldOrderID && $0.replacement != nil })
        else { throw ReplacementAttemptUnrecorded() }
        // Auditoria de 17/12/2026, M1: a hora da tentativa vai junto (`at`), e a ausencia vista de uma tentativa anterior nao
        // conta como a primeira leitura desta (nem o resultado guardado da conferencia).
        session.metadata.limitRenewals = LimitReplacements.notingAttempt(oldOrderID: oldOrderID, ids: ids, in: list, at: Date())
        do { try session.persist() } catch {
            session.metadata.limitRenewals = list
            throw error
        }
        absentAttempts = absentAttempts.filter { $0.key != oldOrderID && !$0.key.hasPrefix(oldOrderID + "|") }
        unknownPasses = unknownPasses.filter { !$0.key.hasPrefix(oldOrderID + "|") }
        firstUnknownThisRun = firstUnknownThisRun.filter { !$0.key.hasPrefix(oldOrderID + "|") }
        lastSettle = nil
        // Auditoria 6 de 18/12/2026, L1: a troca com uma tentativa nova deixa de estar pronta (e de ser perguntada) ate a
        // conferencia das trocas provar a tentativa ausente em duas leituras (`LimitReplacements.settle`) e ler a prova de novo.
        // Antes ela seguia pronta (`retainingReady` guardava a pronta numa leitura sem veredito), e "Criar a ordem nova agora?"
        // voltava na hora, com a resposta da tentativa ainda perdida. A tela que anotou segue: o "Enviar de novo" manda os mesmos
        // bytes e nao depende da lista das prontas.
        let recordID = LimitRenewal.replacementPrefix + oldOrderID
        readyReplacements.removeAll { $0.orderID == recordID }
        askableIDs.remove(recordID)
        stuckReplacements.remove(recordID)
    }

    /// Auditoria de 18/12/2026, F1: o que a retomada de uma troca faz com as tentativas anteriores gravadas no registro, antes de
    /// enviar a ordem nova.
    enum EarlierAttempts: Equatable {
        /// Nenhuma tentativa anterior, ou todas provadas ausentes: pode enviar.
        case send
        /// Uma tentativa anterior esta na rede: a ordem nova ja existe, e nada sai.
        case created
        /// Sem prova: nada sai, e o dono confere de novo daqui a pouco.
        case unsure
    }

    /// A defesa da retomada (F1): com tentativas anteriores gravadas, so envia com a ausencia provada, isto e, o livro (ou a
    /// rede) respondeu `.absent` para todas, passado `RenewBatchDriver.presenceAfterAttempt` da ultima tentativa gravada (antes
    /// disso a API da ordem recem-enviada ainda pode nao mostra-la, a mesma regra de `LimitReplacements.settle`). `.exists`:
    /// criada. Sem resposta, ou cedo demais: incerta.
    ///
    /// Auditoria 6 de 18/12/2026, L1: a ausencia vale so em DUAS leituras, `RenewBatchDriver.presenceRecheck` uma da outra (a
    /// listagem do livro atrasa), a regra de `LimitReplacements.settle` e do lote. Ausente na primeira: espera, confere que a
    /// leitura ainda vale (`stillWanted`: a carteira do plano aberta, o app destravado) e le de novo. `.exists` em qualquer uma:
    /// criada; a segunda sem resposta, ou a leitura que deixou de valer: incerta.
    static func earlierAttempts(ids: [String], attemptedAt: Date?, now: Date,
                                sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) },
                                stillWanted: () -> Bool = { !Task.isCancelled },
                                presence: () async -> OrderPresence) async -> EarlierAttempts {
        guard !ids.isEmpty else { return .send }
        switch await presence() {
        case .exists: return .created
        case .unknown: return .unsure
        case .absent:
            if let attemptedAt, now < attemptedAt.addingTimeInterval(RenewBatchDriver.presenceAfterAttempt) { return .unsure }
        }
        await sleep(RenewBatchDriver.presenceRecheck)
        guard stillWanted() else { return .unsure }
        switch await presence() {
        case .exists: return .created
        case .absent: return .send
        case .unknown: return .unsure
        }
    }

    /// F1: a ordem nova de uma troca ja esta na rede (a retomada achou uma tentativa anterior): o registro sai como criado.
    /// Auditoria 6 de 18/12/2026, I2: pelo mesmo caminho da ordem nova enviada pela tela (`forgetReplacement` com os ids dela):
    /// os ids tentados ficam nos outros registros de troca da carteira como ordens que nao sao deles, e, com a gravacao
    /// recusada, no proprio registro (`notingNewOrder`, na memoria), de onde a proxima leitura o tira como criado. O resto do
    /// caminho (o refazer quando vencer, os avisos) fica com a tela (`TradeReviewFlow.finishCreated`).
    func closeAsCreated(oldOrderID: String, newIDs: [String], session: AppSession) {
        if forgetReplacement(oldOrderID: oldOrderID, newIDs: newIDs, session: session) {
            createdReplacements.remove(oldOrderID)
        } else {
            createdReplacements.insert(oldOrderID)
        }
    }

    /// I2: o plano que registra o "Refazer quando vencer" de uma ordem criada por uma tentativa anterior. `.some(plan)`: os ids
    /// sao os deste plano. `.some(nil)`: a ordem e so da CoW, e o UID dela diz o livro e o prazo (`LimitRenewal(plan: nil, ...)`).
    /// nil: sem como registrar com seguranca (a ordem da 1inch, ou nas duas, de um plano que nao e este: a faixa e o prazo da 1inch
    /// so saem do plano assinado, e registrar como so da CoW refaria por cima de uma parte que pode ter executado).
    nonisolated static func renewalPlan(ids: [String], plan: SigningPlan?, venue: LimitOrderVenue) -> SigningPlan?? {
        let lowered = ids.map { $0.lowercased() }
        if let plan, !lowered.isEmpty, LimitRenewal.plannedOrderIDs(plan) == lowered { return .some(plan) }
        guard venue == .cow, lowered.count == 1, let uid = lowered.first.flatMap({ Hex.decode($0) }), uid.count == CoWProtocol.uidLength
        else { return nil }
        return .some(nil)
    }

    // MARK: A troca sem resposta sobre a tentativa (auditoria 6 de 18/12/2026, I5)

    /// Ha quanto tempo (desde a ultima tentativa) uma troca sem resposta da rede sobre a tentativa ganha o "Desistir" no cartao.
    nonisolated static let stuckAfter: TimeInterval = 86_400

    /// I5: os registros (pelo id do registro) que a ultima leitura achou sem resposta da rede sobre a tentativa (`.unknown`) e cuja
    /// ultima tentativa (`attemptedAt`; sem ela, `savedAt`) tem mais de `stuckAfter`. O id de tres campos do XRP Ledger, ou o
    /// `Sequence` consumido por outra transacao com o historico podado, ficam assim para sempre: nunca ficam prontos, e a pergunta
    /// com o "Desistir" nunca aparece.
    private(set) var stuckReplacements: Set<String> = []

    /// Auditoria 7 de 18/12/2026, LOW-1: em quantas leituras DESTA abertura do app a rede nao soube dizer da tentativa
    /// (`.unknown`), pela chave da tentativa (`LimitReplacements.absenceKey`). Uma resposta (`.exists`, `.absent`) zera.
    @ObservationIgnored private var unknownPasses: [String: Int] = [:]
    /// LOW-1: quantas leituras sem resposta, nesta abertura, o "Desistir" exige da mesma tentativa.
    nonisolated static let stuckPasses = 2
    /// Auditoria 8 de 18/12/2026, F1: a hora da PRIMEIRA leitura sem resposta de cada tentativa nesta abertura destravada do
    /// app, pela chave da tentativa (so na memoria). Uma resposta, uma tentativa nova e o travar (`forget(nil)`) apagam.
    @ObservationIgnored private var firstUnknownThisRun: [String: Date] = [:]
    /// F1: quanto tempo as leituras sem resposta desta abertura tem de cobrir para o "Desistir".
    nonisolated static let stuckSpan: TimeInterval = 30 * 60

    /// LOW-1: alem da tentativa com mais de `stuckAfter`, o "Desistir" exige a rede sem resposta ha mais de `stuckAfter`
    /// contados da PRIMEIRA leitura sem resposta desta tentativa (`presenceUnknownSince`, que uma resposta apaga), e em pelo
    /// menos `stuckPasses` leituras desta abertura (`unknownPasses`). Antes, uma so leitura sem rede um dia depois da tentativa
    /// (o app aberto sem internet) bastava, e o texto dizia "Sem resposta da rede ha mais de um dia".
    /// F1 (auditoria 8): e as leituras sem resposta desta abertura cobrem pelo menos `stuckSpan` (`firstUnknown`, a primeira
    /// delas; uma hora no futuro conta como agora). Antes, duas leituras segundos uma da outra, num momento sem internet depois
    /// de o app ficar um dia fechado, bastavam.
    nonisolated static func stuck(_ records: [LimitRenewal], unknown: Set<String>, unknownPasses: [String: Int],
                                  firstUnknown: [String: Date], now: Date) -> Set<String> {
        Set(records.compactMap { record in
            guard unknown.contains(record.orderID), let replacement = record.replacement,
                  replacement.attemptedOrderIDs?.isEmpty == false,
                  replacement.presenceUnknown(longerThan: stuckAfter, now: now),
                  unknownPasses[LimitReplacements.absenceKey(replacement), default: 0] >= stuckPasses,
                  let first = firstUnknown[LimitReplacements.absenceKey(replacement)],
                  now.timeIntervalSince(min(first, now)) >= stuckSpan else { return nil }
            let since = replacement.attemptedAt ?? replacement.savedAt
            return now.timeIntervalSince(since) > stuckAfter ? record.orderID : nil
        })
    }

    /// LOW-1: o que cada leitura da presenca disse de um registro, com a chave da tentativa lida.
    struct PresenceRead: Equatable, Sendable {
        let key: String
        let presence: OrderPresence
    }

    /// LOW-1: grava a hora da primeira leitura sem resposta da tentativa (`presenceUnknownSince`, uma gravacao por tentativa) e
    /// a apaga quando a rede responde (grava so se estava marcada). So no registro cuja tentativa ainda e a lida (a mesma chave):
    /// uma tentativa anotada durante a leitura ja saiu sem a marca (`notingAttempt`). Nao mexe em `attemptedAt`, nos ids nem na
    /// chave da tentativa (o L1, `attemptUnchanged`, segue igual), nem nas prontas. Conta tambem as leituras sem resposta desta
    /// abertura (`unknownPasses`). Na Escalibur Cold o registro nunca vai ao disco (o `persist` tira a fria): a marca vive so na
    /// memoria da sessao.
    /// F1 (auditoria 8): e a hora da primeira leitura sem resposta desta abertura (`firstUnknownThisRun`; a hora no futuro, de
    /// um relogio que voltou, passa a ser agora).
    func notePresence(_ reads: [String: PresenceRead], session: AppSession, now: Date = Date()) {
        for read in reads.values {
            if read.presence == .unknown {
                unknownPasses[read.key, default: 0] += 1
                firstUnknownThisRun[read.key] = min(firstUnknownThisRun[read.key] ?? now, now)
            } else {
                unknownPasses[read.key] = nil
                firstUnknownThisRun[read.key] = nil
            }
        }
        guard let list = session.metadata.limitRenewals else { return }
        let live = Set(list.compactMap { $0.replacement.map(LimitReplacements.absenceKey) })
        unknownPasses = unknownPasses.filter { live.contains($0.key) }
        firstUnknownThisRun = firstUnknownThisRun.filter { live.contains($0.key) }
        var changed = false
        let next = list.map { record -> LimitRenewal in
            guard let read = reads[record.orderID], var replacement = record.replacement,
                  LimitReplacements.absenceKey(replacement) == read.key else { return record }
            switch read.presence {
            case .unknown:
                guard replacement.presenceUnknownSince == nil else { return record }
                replacement.presenceUnknownSince = now
            case .exists, .absent:
                guard replacement.presenceUnknownSince != nil else { return record }
                replacement.presenceUnknownSince = nil
            }
            changed = true
            var updated = record
            updated.replacement = replacement
            return updated
        }
        guard changed else { return }
        session.metadata.limitRenewals = next
        // Recusada (disco), a marca fica so na memoria: a proxima gravacao de qualquer coisa a leva.
        try? session.persist()
    }

    /// I5: "Desistir" do cartao, para uma troca sem resposta: so o registro local sai (nada e enviado). Os ids tentados ficam nos
    /// outros registros de troca da carteira como ordens que nao sao deles (a tentativa pode ter criado a ordem nova). Nunca com a
    /// troca nas maos do lote ou numa revisao aberta. Devolve se saiu.
    /// F2 (auditoria 8 de 18/12/2026): a troca fica no cartao das que nao foram renovadas (`gaveUpNotice`), sem "Criar de novo",
    /// na mesma gravacao que tira o registro. Antes sumia sem rastro.
    @discardableResult
    func discardStuck(oldOrderID: String, session: AppSession, now: Date = Date()) -> Bool {
        let old = oldOrderID.lowercased()
        guard session.phase == .unlocked, !batchHandled.contains(old), !screenHeld.contains(old),
              let record = session.metadata.limitRenewals?.first(where: { $0.replacement?.oldOrderID.lowercased() == old }),
              stuckReplacements.contains(record.orderID), let replacement = record.replacement,
              // LOW-1: as mesmas condicoes, com o registro gravado de agora (a tentativa pode ter mudado desde a leitura).
              Self.stuck([record], unknown: [record.orderID], unknownPasses: unknownPasses, firstUnknown: firstUnknownThisRun,
                         now: now).contains(record.orderID)
        else { return false }
        let before = session.metadata.limitRenewals
        guard forgetReplacement(oldOrderID: replacement.oldOrderID, newIDs: replacement.attemptedOrderIDs ?? [],
                                notice: Self.gaveUpNotice, gaveUp: true, session: session) else {
            // A gravacao recusada: a lista volta como estava (o `forgetReplacement` deixaria os ids tentados como a ordem nova
            // criada, e a proxima leitura diria "criada" de uma tentativa que ninguem viu). O cartao segue com a troca.
            session.metadata.limitRenewals = before
            return false
        }
        stuckReplacements.remove(record.orderID)
        postponedReplacements.remove(record.orderID)
        return true
    }

    /// F2: o motivo gravado na linha que o "Desistir" deixa no cartao.
    static var gaveUpNotice: String {
        String(localized: "Você desistiu desta troca. A ordem antiga foi cancelada. Uma tentativa anterior pode ter criado a ordem nova: confira em Ordens abertas e na Atividade antes de criar outra.")
    }

    /// A recusa firme da ordem nova (`TradeRefusedForSure`): os ids tentados saem do registro.
    func clearAttempt(oldOrderID: String, ids: [String], session: AppSession) {
        guard !ids.isEmpty, let list = session.metadata.limitRenewals else { return }
        session.metadata.limitRenewals = LimitReplacements.clearingAttempt(oldOrderID: oldOrderID, ids: ids, in: list)
        try? session.persist()
        // Auditoria 8 de 18/12/2026, F4: a tentativa mudou; o "Desistir" da anterior sai, como no `noteAttempt`.
        stuckReplacements.remove(LimitRenewal.replacementPrefix + oldOrderID)
    }

    /// A ultima conferencia das trocas em curso pela rede (`LimitReplacements.settle`): a lista de ordens chama a cada poucos
    /// segundos, e a mesma conferencia vale por um minuto para a mesma carteira e os mesmos registros.
    @ObservationIgnored private var lastSettle: (at: Date, wallet: UUID, records: [LimitRenewal], result: LimitReplacements.Settled)?
    /// Quando a ordem tentada de cada troca foi vista ausente (`Settled.absent`). Auditoria de 17/12/2026, M1: pela chave da
    /// tentativa (`Settled.absentKeys`: o id da antiga, os ids tentados e a hora), nunca so pelo id da antiga. Outra tentativa no
    /// mesmo registro muda a chave: a primeira leitura da tentativa 1 nunca vale como a segunda da 2.
    @ObservationIgnored private var absentAttempts: [String: Date] = [:]

    /// C4 (B4): as trocas que `alreadyCreated` achou com a ordem nova ja criada e cuja retirada a gravacao recusou. A retirada e
    /// tentada de novo na proxima leitura, e a pergunta "Criar a ordem nova?" nunca aparece para elas (nesta abertura do app).
    private var createdReplacements: Set<String> = []
    /// "Renovar todas" em lote (14/12/2026): as antigas (ids minusculos) das trocas que a tela do lote (`RenewAllFlow`) esta
    /// cuidando agora. A conferencia daqui nao pergunta nada sobre elas enquanto a tela esta aberta: a mesma ordem nova nunca
    /// e montada pelos dois caminhos ao mesmo tempo.
    private(set) var batchHandled: Set<String> = []
    /// Auditoria do iOS de 17/12/2026: quem tomou cada antiga (a rodada do lote). Soltar so solta as proprias.
    @ObservationIgnored private var batchOwners: [String: UUID] = [:]

    /// A rodada `owner` toma estas antigas (minusculas); a que outra rodada ja tem fica com ela. Devolve as tomadas.
    @discardableResult
    func claimBatch(_ ids: Set<String>, owner: UUID) -> Set<String> {
        let claimed = ids.filter { batchOwners[$0] == nil || batchOwners[$0] == owner }
        for id in claimed { batchOwners[id] = owner }
        batchHandled.formUnion(claimed)
        return claimed
    }

    /// Solta so as antigas que `owner` tomou.
    func releaseBatch(_ ids: Set<String>, owner: UUID) {
        let own = ids.filter { batchOwners[$0] == owner }
        for id in own { batchOwners[id] = nil }
        batchHandled.subtract(own)
    }

    #if DEBUG
    /// Só a demonstracao (`DemoOpenOrders.marksRenewal`): a marca, sem dono. Fora do build de teste, nem existe.
    func markBatchForDemo(_ id: String) { batchHandled.insert(id.lowercased()) }

    /// So os testes e a demonstracao: registros prontos e perguntaveis como se uma leitura os tivesse achado prontos, e os sem
    /// resposta (`stuck`, pelo id do registro).
    func markReadyForTesting(_ records: [LimitRenewal], stuck: Set<String> = [], unknownPasses: [String: Int] = [:],
                             firstUnknown: [String: Date] = [:]) {
        readyReplacements = records
        askableIDs = Set(records.map(\.orderID))
        stuckReplacements = stuck
        self.unknownPasses = unknownPasses
        firstUnknownThisRun = firstUnknown
    }

    var unknownPassesForTesting: [String: Int] { unknownPasses }
    var firstUnknownForTesting: [String: Date] { firstUnknownThisRun }
    #endif

    /// Pentest de 15/12/2026, N4: o lote tirou estas trocas, e a gravacao da retirada nao foi aceita (travado, disco). A
    /// conferencia das trocas decide de novo (pela prova, e pela marca de nunca transmitido), agora ou no proximo destravar.
    func retryDrops(_ olds: [String], session: AppSession) {
        let lowered = olds.map { $0.lowercased() }
        for id in lowered { batchOwners[id] = nil }
        batchHandled.subtract(lowered)
        session.whenUnlocked { session in
            Task { @MainActor in await LimitRenewalCenter.shared.refreshReplacements(session: session) }
        }
    }

    /// A troca que o lote acabou de criar sai da pergunta "Criar a ordem nova agora?" (o registro ja saiu da lista).
    func forgetReady(oldOrderID: String) {
        readyReplacements.removeAll { $0.replacement?.oldOrderID.lowercased() == oldOrderID.lowercased() }
    }

    /// Tira o registro da troca. A gravacao que falha nao e engolida: o registro volta para a memoria, para a proxima leitura
    /// tentar de novo, e o resultado diz se saiu.
    ///
    /// `newIDs` (M3 do fecho de 08/12/2026): os ids da ordem NOVA que a etapa 2 acabou de enviar. O registro sai e eles ficam
    /// nos outros registros de troca da carteira como ordens que nao sao deles (`LimitReplacements.finishing`); com a gravacao
    /// recusada, ficam no proprio registro (na memoria), e a proxima leitura sabe que a nova ja saiu.
    ///
    /// `notice` (pedido de 16/12/2026): tirada SEM a ordem nova, por este motivo. O aviso persistente (`droppedReplacements`)
    /// vai na mesma gravacao; recusada, nem o registro sai nem o aviso fica. `gaveUp` (F2): o aviso e do "Desistir".
    @discardableResult
    func forgetReplacement(oldOrderID: String, newIDs: [String] = [], notice: String? = nil, gaveUp: Bool = false,
                           session: AppSession) -> Bool {
        readyReplacements.removeAll { $0.replacement?.oldOrderID == oldOrderID }
        guard let list = session.metadata.limitRenewals else { return true }
        let next = LimitReplacements.finishing(oldOrderID: oldOrderID, newIDs: newIDs, in: list)
        let droppedBefore = session.metadata.droppedReplacements
        session.metadata.limitRenewals = next
        if let notice {
            session.metadata.droppedReplacements = DroppedReplacement.noting(removedFrom: list, to: next, notes: [oldOrderID: notice],
                                                                             at: Date(), in: droppedBefore, gaveUp: gaveUp)
        }
        do {
            try session.persist()
            // Baixo 5: sem troca em curso, o aviso agendado "Falta criar a ordem nova" nao tem mais o que lembrar.
            if LimitReplacements.pendingAny(session.metadata.limitRenewals ?? []).isEmpty { Self.cancelEditReminder() }
            return true
        } catch {
            session.metadata.droppedReplacements = droppedBefore
            session.metadata.limitRenewals = notice == nil ? LimitReplacements.notingNewOrder(oldOrderID: oldOrderID, ids: newIDs, in: list) : list
            return false
        }
    }

    // MARK: O cartao da lista de ordens (pedido de 16/12/2026)

    /// As trocas tiradas sem a nova, da carteira escolhida, a mais nova primeiro.
    func droppedReplacements(session: AppSession) -> [DroppedReplacement] {
        guard let wallet = session.selectedWallet?.id else { return [] }
        return (session.metadata.droppedReplacements ?? []).filter { $0.record.walletID == wallet }.sorted { $0.at > $1.at }
    }

    /// "Dispensar" (ou a ordem criada de novo): o aviso sai, gravado. Recusada a gravacao, fica.
    func dismissDropped(_ id: String, session: AppSession) {
        guard session.phase == .unlocked, let list = session.metadata.droppedReplacements else { return }
        session.metadata.droppedReplacements = list.filter { $0.id != id.lowercased() }
        do { try session.persist() } catch { session.metadata.droppedReplacements = list }
    }

    /// O lote fechou e soltou estas antigas: a pergunta volta para elas (sem esperar a proxima abertura). Com o app travado,
    /// fica anotado e vale ao destravar.
    func offerAgain(oldOrderIDs: Set<String>, session: AppSession) {
        let ids = Set(oldOrderIDs.map { $0.lowercased() })
        guard !ids.isEmpty else { return }
        // Travado: a lista de registros nao esta na memoria; as adiadas saem pelo id do registro da troca (o prefixo e a
        // antiga), e as prontas ja sairam ao travar (`forget(nil)`).
        guard session.phase == .unlocked else {
            postponedReplacements = postponedReplacements.filter { orderID in
                !ids.contains(String(orderID.dropFirst(LimitRenewal.replacementPrefix.count)).lowercased())
            }
            return
        }
        let records = (session.metadata.limitRenewals ?? []).filter { ids.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
        postponedReplacements.subtract(records.map(\.orderID))
        // A pergunta volta na leitura seguinte (`watchReplacements`, ate 20 s), e nao no instante em que a tela do lote fecha.
        readyReplacements.removeAll { ids.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
    }

    /// Confere as trocas em curso a cada 20 s enquanto o app esta destravado e alguma da carteira escolhida espera; para
    /// sozinho quando nao ha mais nenhuma, ou ao travar.
    func watchReplacements(session: AppSession) {
        #if DEBUG
        if previewing { return }
        #endif
        guard watch == nil else { return }
        let epoch = watchEpoch
        watch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, session.phase == .unlocked, let wallet = session.selectedWallet,
                      !LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: wallet.id).isEmpty else { break }
                await self.refreshReplacements(session: session)
                // Bug hunt L3 (17/12/2026): com todas prontas, nada mais a provar; so a conferencia de a nova ja ter saido
                // (outra tela, outro aparelho) segue, a cada minuto.
                let pending = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: wallet.id)
                let ready = Set(self.readyReplacements.map(\.orderID))
                try? await Task.sleep(for: .seconds(pending.allSatisfy { ready.contains($0.orderID) } ? 60 : 20))
            }
            // O vigia cancelado na troca de carteira nao apaga o da nova (`cancelReads`).
            if let self, self.watchEpoch == epoch { self.watch = nil }
        }
    }

    /// Quando a ultima leitura das trocas terminou.
    @ObservationIgnored private var lastPassEnded: Date?

    /// A lista de ordens rele a cada 6 s; as trocas, so se a ultima leitura delas tem mais de `age` (o vigia de 20 s cuida
    /// do resto). Bug hunt L3: antes, cada releitura da lista lia de novo a prova de todas.
    func refreshReplacementsIfStale(session: AppSession, age: TimeInterval = 20) async {
        if let last = lastPassEnded, Date().timeIntervalSince(last) < age { return }
        await refreshReplacements(session: session)
    }

    /// Le a prova de cada troca em curso da carteira escolhida (`CancellationWait.replacementState`): pronta, entra na pergunta;
    /// saiu com aviso, o registro sai e o aviso fica gravado (`droppedReplacements`); esperando, calado. Na abertura destravada,
    /// ao abrir a lista de ordens e a cada 20 s enquanto alguma espera (`watchReplacements`). Uma leitura por vez: quem chama
    /// durante uma leitura espera a dela.
    func refreshReplacements(session: AppSession) async {
        #if DEBUG
        if previewing { return }
        #endif
        if let running = replacementRead {
            await running.value
            return
        }
        let task = Task { await self.readReplacements(session: session) }
        replacementRead = task
        await task.value
        // A leitura cancelada na troca de carteira (`cancelReads`) nao apaga a da nova.
        if replacementRead == task { replacementRead = nil }
        lastPassEnded = Date()
    }

    /// Auditoria do iOS de 17/12/2026, H5: o que uma leitura disse de um registro, para a lista das prontas.
    enum ReplacementVerdict: Equatable, Sendable {
        /// O cancelamento provado: pronta.
        case ready
        /// Sem veredito agora (a rede sem resposta, ainda esperando, a marca do lote andando): a pronta de antes continua pronta.
        case undecided
        /// O registro saiu (sem a nova, criada, convertida) ou nao vale mais como esta.
        case removed
    }

    /// As prontas depois de uma leitura (H5): dos registros ainda pendentes (`pending`, a versao gravada de agora), as que a
    /// leitura achou prontas e as que ja estavam prontas (`previous`) sem veredito novo. Uma pronta so deixa de estar pronta com
    /// `.removed` ou nas maos do lote (`batchHeld`, antigas minusculas); uma leitura sem resposta nunca a tira.
    nonisolated static func retainingReady(previous: [LimitRenewal], pending: [LimitRenewal], batchHeld: Set<String>,
                                           verdicts: [String: ReplacementVerdict]) -> [LimitRenewal] {
        let wasReady = Set(previous.map(\.orderID))
        return pending.filter { record in
            if let old = record.replacement?.oldOrderID.lowercased(), batchHeld.contains(old) { return false }
            switch verdicts[record.orderID] {
            case .ready?: return true
            case .removed?: return false
            case .undecided?, nil: return wasReady.contains(record.orderID)
            }
        }
    }

    /// O que a rede disse de um registro (lido fora do ator principal, ate 4 ao mesmo tempo).
    private enum ReplacementRead: Sendable {
        case neverBroadcast(String)
        case marker(RenewOffchainMarker.Action?)
        case state(LimitReplacementState)
    }

    private struct ReplacementJob: Sendable {
        let record: LimitRenewal
        let engine: any TradeEngine
        let account: DerivedAccount
        let chain: Chain
        let records: [OneInchOrderRecord]
        let twins: [DualLimitTwin]
        let cold: Bool
    }

    /// Pedido de 16/12/2026: as leituras de 4 em 4, cada resultado aplicado assim que chega (a pergunta e o cartao nao esperam
    /// a mais lenta).
    static let replacementReadWidth = 4

    nonisolated private static func read(_ job: ReplacementJob) async -> ReplacementRead {
        let record = job.record, chain = job.chain, engine = job.engine, account = job.account
        // Pentest de 15/12/2026, N4: o cancelamento da 1inch do lote que nunca foi transmitido (a marca de transmitido nunca
        // gravada, passada a folga, e a transacao sem recibo): o registro sai ja, sem esperar as 3 h, e so se ainda estiver
        // assim na gravacao (`droppingNeverBroadcast`). Antes da marca da CoW: a do par nunca sai sem a 1inch.
        if let replacement = record.replacement, replacement.cancelBroadcast == false {
            let send = SendEngines.engine(for: chain)
            if let notice = await CancellationWait.neverBroadcast(record, now: Date(), status: { await send?.status($0, chain: chain) }) {
                return .neverBroadcast(notice)
            }
        }
        // A marca do fora da cadeia do lote sem a hora do aceite (`RenewOffchainMarker.step`, a mesma regra do condutor,
        // correcoes de 14/12/2026).
        if let replacement = record.replacement, RenewOffchainMarker.isMarker(replacement) {
            let send = SendEngines.engine(for: chain)
            return .marker(await RenewOffchainMarker.step(
                replacement, now: { Date() },
                state: { try? await engine.orderProgress(id: $0, account: account).state },
                chainTime: { await engine.acceptanceChainTime() },
                oneInchStatus: { await send?.status($0, chain: chain) },
                sleep: { try? await Task.sleep(for: $0) }))
        }
        // Re-auditoria de 16/12/2026, N2: o registro da Escalibur Cold so fica pronto com o bloco definitivo.
        return .state(await CancellationWait.replacementState(record, engine: engine, account: account, chain: chain,
                                                              oneInchRecords: job.records, twins: job.twins, strictFinality: job.cold))
    }

    private func readReplacements(session: AppSession) async {
        guard session.phase == .unlocked, let wallet = session.selectedWallet, wallet.signs else { return }
        let pending = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: wallet.id)
        guard !pending.isEmpty else {
            readyReplacements = []
            askableIDs = []
            stuckReplacements = []
            return
        }
        // De ou para uma silenciosa, o primeiro pedido espera o intervalo da troca (`WalletSwitchGap`); outra carteira escolhida
        // no meio (ou o travar) cancela a leitura (`cancelReads`), e nada sai.
        guard let pass = await WalletSwitchGap.shared.clear(for: wallet, stillWanted: {
            session.phase == .unlocked && session.selectedWallet?.id == wallet.id
        }) else { return }
        defer { WalletSwitchGap.shared.ended(pass) }
        // M3 e M1 das ordens (revisao final de 08/12/2026): a prova e o id da ordem nova. Com o id tentado anotado antes do
        // envio, quem responde e a rede (`orderPresence`); sem ele, a ordem aberta igual, contra as ordens da rede do registro
        // LIDAS AGORA (antes vinha a lista em memoria da tela de ordens, vazia na abertura do app). Sem resposta, espera.
        struct Source: Sendable {
            let engine: any TradeEngine
            let account: DerivedAccount
            let oneInch: Bool
            let twins: [DualLimitTwin]
            let records: [OneInchOrderRecord]
        }
        var sources = [String: Source]()
        for chainID in Set(pending.map(\.chainID)) {
            guard let chain = Chain.all.first(where: { $0.id == chainID }), let engine = TradeEngines.engine(for: chain),
                  let account = wallet.account(chain) else { continue }
            sources[chainID] = Source(engine: engine, account: account, oneInch: wallet.usesOneInch(on: chain),
                                      twins: DualLimitTwinStore.twins(wallet: wallet.id, chain: chain, session: session),
                                      records: DualLimitTwinStore.oneInchRecords(wallet: wallet.id, chain: chain, session: session))
        }
        let reading = sources
        let settled: LimitReplacements.Settled
        // I5 (auditoria 6 de 18/12/2026): o que a rede disse da tentativa de cada registro nesta leitura; `.unknown`, sem resposta.
        // LOW-1 (auditoria 7): com a chave da tentativa lida, para a marca `presenceUnknownSince` e a contagem das leituras.
        let presenceReads = OSAllocatedUnfairLock(initialState: [String: PresenceRead]())
        // Auditoria 8 de 18/12/2026, F3: a marca `presenceUnknownSince` gravada ou apagada pela leitura nao conta como registro
        // mudado (o resto, as tentativas e o pedido, sim).
        if let last = lastSettle, last.wallet == wallet.id, Self.sameRecords(last.records, pending), Date().timeIntervalSince(last.at) < 60 {
            settled = last.result
        } else {
            settled = await LimitReplacements.settle(pending, absentSince: absentAttempts, presence: { record in
                guard let source = reading[record.chainID], let replacement = record.replacement,
                      let ids = replacement.attemptedOrderIDs else { return .unknown }
                let read = await source.engine.orderPresence(ids: ids, account: source.account, oneInchRecords: source.records)
                let entry = PresenceRead(key: LimitReplacements.absenceKey(replacement), presence: read)
                presenceReads.withLock { $0[record.orderID] = entry }
                return read
            }, openOrders: { chainID in
                guard let source = reading[chainID], source.engine.supportsLimitOrders else { return nil }
                // Auditoria 3 de 17/12/2026 (M-B): a lista da 1inch que falhou ou nao veio inteira (`OneInchOwnerListIncomplete`)
                // nao vale como "a ordem nao esta la": sem resposta (a leitura seguinte pergunta de novo).
                guard let read = try? await source.engine.openOrders(account: source.account, includeOneInch: source.oneInch,
                                                                     twins: source.twins, oneInchRecords: source.records),
                      !read.oneInchListFailed else { return nil }
                return read.orders
            })
            let seen = Date()
            // M1: a hora vai pela chave da tentativa (`absentKeys`); a anotacao de outra tentativa, ou de antes do prazo dela
            // (a troca fica em `waiting`, fora de `absent`), sai aqui.
            let keys = settled.absent.map { settled.absentKeys[$0] ?? $0 }
            for key in keys where absentAttempts[key] == nil { absentAttempts[key] = seen }
            absentAttempts = absentAttempts.filter { keys.contains($0.key) }
            // Auditoria do iOS de 17/12/2026, H5: o resultado com alguma sem resposta nao vale por um minuto (a leitura seguinte
            // pergunta de novo); so o resultado inteiro fica guardado.
            lastSettle = settled.waiting.isEmpty ? (seen, wallet.id, pending, settled) : nil
        }
        guard finishPresence(presenceReads.withLock { $0 }, wallet: wallet.id, session: session) else { return }
        var jobs: [ReplacementJob] = []
        var verdicts: [String: ReplacementVerdict] = [:]
        let wasReady = Set(readyReplacements.map(\.orderID))
        for record in pending {
            // "Renovar todas" em lote (14/12/2026): a tela do lote aberta cuida das trocas dela; nada e perguntado por cima. Pentest
            // de 15/12/2026, A8: antes de tudo, tambem antes de tirar o registro como criado (o condutor do lote o tira ele mesmo,
            // pelos ids que tentou).
            if let old = record.replacement?.oldOrderID.lowercased(), batchHandled.contains(old) { continue }
            // B4: a ordem nova ja saiu: o registro sai, sem perguntar. C4: com a gravacao recusada, fica lembrada como criada
            // (nunca vira pergunta) e a retirada e tentada de novo na proxima leitura.
            if let old = record.replacement?.oldOrderID, createdReplacements.contains(old) || settled.created.contains(old) {
                if forgetReplacement(oldOrderID: old, session: session) { createdReplacements.remove(old) } else { createdReplacements.insert(old) }
                verdicts[record.orderID] = .removed
                continue
            }
            // Sem resposta da rede sobre a ordem nova: nada e perguntado de novo nesta leitura, e a pronta de antes fica pronta (H5).
            if let old = record.replacement?.oldOrderID, settled.waiting.contains(old) { continue }
            // Bug hunt L3 (17/12/2026): a pronta ja tem a prova; ler de novo a cada 20 s, por ate 24 h, nao muda nada. Fica pronta
            // ate sair (criada, tirada, o lote).
            if wasReady.contains(record.orderID) { continue }
            guard let chain = Chain.all.first(where: { $0.id == record.chainID }), let engine = TradeEngines.engine(for: chain),
                  let account = wallet.account(chain) else { continue }
            // G1 do "Renovar todas" (14/12/2026): os registros da 1inch e das gemeas desta rede vao junto, de onde a prova le a
            // faixa e a transacao do cancelamento quando o registro da troca ainda nao as tem.
            let source = reading[record.chainID]
            jobs.append(ReplacementJob(record: record, engine: engine, account: account, chain: chain, records: source?.records ?? [],
                                       twins: source?.twins ?? [], cold: wallet.isCold))
        }
        // As que vao ser lidas: "conferindo N" no cartao; a pronta de antes fica pronta ate a leitura dela dizer outra coisa.
        checkingReplacements = Set(jobs.compactMap { $0.record.replacement?.oldOrderID.lowercased() })
        defer {
            checkingReplacements = []
            replacementNotices += heldNotices
            heldNotices = []
        }
        let stillPending = Set(pending.map(\.orderID))
        // H5: so sai da lista das prontas o que saiu dos registros ou foi para o lote; o resto fica ate um veredito.
        readyReplacements.removeAll { record in
            !stillPending.contains(record.orderID) || verdicts[record.orderID] == .removed
                || batchHandled.contains(record.replacement?.oldOrderID.lowercased() ?? "")
        }
        // A pergunta aberta fica como esta durante a leitura; a que saiu da lista entre uma leitura e outra (o lote, criada) so
        // volta a ser perguntada no fim desta, e nao no instante em que for lida.
        askableIDs.formIntersection(readyReplacements.map(\.orderID))
        await withTaskGroup(of: (LimitRenewal, ReplacementRead).self) { group in
            var queue = jobs.makeIterator()
            for _ in 0..<Self.replacementReadWidth {
                guard let job = queue.next() else { break }
                group.addTask { (job.record, await Self.read(job)) }
            }
            while let (record, outcome) = await group.next() {
                if let old = record.replacement?.oldOrderID.lowercased() { checkingReplacements.remove(old) }
                var verdict: ReplacementVerdict = session.phase == .unlocked && session.selectedWallet?.id == wallet.id
                    ? apply(outcome, to: record, wallet: wallet.id, session: session) : .undecided
                // L1 (auditoria 6 de 18/12/2026): uma tentativa anotada durante esta leitura (a etapa 2 de uma revisao aberta) muda
                // o registro: o veredito lido do registro de antes dela nao o deixa pronto (a proxima leitura confere a tentativa).
                if verdict == .ready, !attemptUnchanged(record, session: session) { verdict = .undecided }
                verdicts[record.orderID] = verdict
                switch verdict {
                case .ready:
                    // Pelo id: o mesmo registro com um campo novo nao entra duas vezes (passada final do iOS).
                    if let index = readyReplacements.firstIndex(where: { $0.orderID == record.orderID }) {
                        readyReplacements[index] = record
                    } else {
                        readyReplacements.append(record)
                    }
                case .removed:
                    readyReplacements.removeAll { $0.orderID == record.orderID }
                case .undecided:
                    break
                }
                if let job = queue.next() { group.addTask { (job.record, await Self.read(job)) } }
            }
        }
        guard session.selectedWallet?.id == wallet.id else { return }
        let stored = LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: wallet.id)
        // LOW-2 (auditoria 7 de 18/12/2026): o L1 acima so confere a tentativa quando o veredito e aplicado. Uma tentativa
        // anotada DEPOIS (a etapa 2 confirmada enquanto esta leitura ainda esperava uma mais lenta) tirava a troca das prontas
        // (`noteAttempt`), e o `.ready` guardado aqui a punha de volta. Todo `.ready` e conferido de novo contra o gravado de agora.
        verdicts = Self.revalidatingReady(verdicts, read: jobs.map(\.record), stored: stored)
        let ready = Self.retainingReady(previous: readyReplacements, pending: stored, batchHeld: batchHandled, verdicts: verdicts)
        readyReplacements = ready
        askableIDs = Set(ready.map(\.orderID))
    }

    /// O fim da leitura da presenca das tentativas, antes dos vereditos. false: a leitura deixou de valer (travado, outra carteira,
    /// ou a leitura cancelada por `cancelReads`) e nada mais dela vale.
    /// Auditoria 8 de 18/12/2026, F1: a leitura cancelada nao conta nem marca (o pedido cancelado volta como `.unknown`).
    func finishPresence(_ reads: [String: PresenceRead], wallet: UUID, session: AppSession) -> Bool {
        guard !Task.isCancelled, session.phase == .unlocked, session.selectedWallet?.id == wallet else { return false }
        // I5: so com o resultado desta leitura (o guardado nao tem nenhuma sem resposta: so fica guardado sem `waiting`).
        // LOW-1: a marca da primeira leitura sem resposta e a contagem das leituras vao antes, e a conta usa o registro gravado
        // de agora (com a marca, e com a tentativa de agora).
        notePresence(reads, session: session)
        stuckReplacements = Self.stuck(LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: wallet),
                                       unknown: Set(reads.filter { $0.value.presence == .unknown }.keys),
                                       unknownPasses: unknownPasses, firstUnknown: firstUnknownThisRun, now: Date())
        return true
    }

    /// F3: os mesmos registros, fora da marca `presenceUnknownSince` (como o `mesmoRegistro` do Android). As tentativas (ids e
    /// hora), o pedido e o resto do registro seguem comparados.
    nonisolated static func sameRecords(_ a: [LimitRenewal], _ b: [LimitRenewal]) -> Bool {
        func unmarked(_ record: LimitRenewal) -> LimitRenewal {
            var copy = record
            copy.replacement?.presenceUnknownSince = nil
            return copy
        }
        return a.count == b.count && zip(a, b).allSatisfy { unmarked($0) == unmarked($1) }
    }

    /// L1: o registro gravado agora tem a mesma tentativa (os ids e a hora) que o registro lido.
    private func attemptUnchanged(_ record: LimitRenewal, session: AppSession) -> Bool {
        Self.attemptUnchanged(record, stored: session.metadata.limitRenewals ?? [])
    }

    nonisolated static func attemptUnchanged(_ record: LimitRenewal, stored: [LimitRenewal]) -> Bool {
        guard let read = record.replacement,
              let current = stored.first(where: { $0.orderID == record.orderID })?.replacement else { return false }
        return LimitReplacements.absenceKey(current) == LimitReplacements.absenceKey(read)
    }

    /// LOW-2: no fim da leitura, cada `.ready` cuja tentativa gravada agora nao e a do registro lido (`read`) vira `.undecided`:
    /// a troca so fica pronta se ja estava (e a anotacao da tentativa a tira das prontas).
    nonisolated static func revalidatingReady(_ verdicts: [String: ReplacementVerdict], read: [LimitRenewal],
                                              stored: [LimitRenewal]) -> [String: ReplacementVerdict] {
        var out = verdicts
        for (id, verdict) in verdicts where verdict == .ready {
            let record = read.first { $0.orderID == id }
            if record.map({ attemptUnchanged($0, stored: stored) }) != true { out[id] = .undecided }
        }
        return out
    }

    /// Aplica o que a rede disse de um registro (no ator principal, com a lista gravada de agora).
    private func apply(_ outcome: ReplacementRead, to record: LimitRenewal, wallet: UUID, session: AppSession) -> ReplacementVerdict {
        guard let replacement = record.replacement else { return .removed }
        let old = replacement.oldOrderID
        // Auditoria do iOS de 17/12/2026, L6: o lote pode ter tomado a antiga durante a leitura em paralelo: nada daqui.
        guard !batchHandled.contains(old.lowercased()) else { return .removed }
        switch outcome {
        case .neverBroadcast(let notice):
            guard let list = session.metadata.limitRenewals else { return .undecided }
            let (next, gone) = LimitReplacements.droppingNeverBroadcast(oldOrderIDs: [old], wallet: wallet, in: list)
            guard !gone.isEmpty else { return .undecided }
            let droppedBefore = session.metadata.droppedReplacements
            session.metadata.limitRenewals = next
            // O aviso persistente na mesma gravacao (pedido de 16/12/2026).
            session.metadata.droppedReplacements = DroppedReplacement.noting(
                removedFrom: list, to: next, notes: Dictionary(gone.map { ($0, notice) }, uniquingKeysWith: { first, _ in first }),
                at: Date(), in: droppedBefore)
            do {
                try session.persist()
                OpenOrdersBook.shared.unmarkCancelling(old)
                if let hash = replacement.oneInchHash { OpenOrdersBook.shared.unmarkCancelling(hash) }
            } catch {
                session.metadata.limitRenewals = list
                session.metadata.droppedReplacements = droppedBefore
                return .undecided
            }
            return .removed
        case .marker(let action):
            // A do par so anda com a 1inch dele confirmada; so a API mostrando a antiga cancelada, com a hora da rede, vira hora;
            // aberta passada a folga (duas leituras), a troca sai e a antiga fica, ou o par vira a gemea na 1inch; sem prova ate
            // a desistencia, sai com o aviso de conferir a lista.
            guard let list = session.metadata.limitRenewals else { return .undecided }
            switch action {
            case .stamp(let at)?:
                session.metadata.limitRenewals = LimitReplacements.updatingCoWOffchainCancel(oldOrderID: old, acceptedAt: at, in: list)
                do { try session.persist() } catch { session.metadata.limitRenewals = list }
            case .noteOpen(let at)?:
                session.metadata.limitRenewals = LimitReplacements.notingCoWOpenSeen(oldOrderID: old, at: at, in: list)
                do { try session.persist() } catch { session.metadata.limitRenewals = list }
            case .keepCoW?:
                guard let converted = LimitReplacements.convertingToOneInchTwin(cowOrderID: old, in: list) else { return .undecided }
                session.metadata.limitRenewals = converted
                do {
                    try session.persist()
                    heldNotices.append(RenewBatchDriver.keptCoW)
                    return .removed
                } catch { session.metadata.limitRenewals = list }
            case .drop(let notice)?:
                forgetReplacement(oldOrderID: old, notice: notice, session: session)
                return .removed
            // H5: a marca ainda andando nao tira a pronta.
            case .stillOpen?, .wait?, nil:
                break
            }
            return .undecided
        // H5: "esperando" numa leitura (a rede sem o bloco, uma fonte sem resposta) nao tira a pronta de antes.
        case .state(.waiting):
            return .undecided
        case .state(.ready):
            return .ready
        case .state(.gone(let notice)):
            forgetReplacement(oldOrderID: old, notice: notice, session: session)
            return .removed
        }
    }

    /// M3: a ordem nova comparada com o preco de agora (os precos da carteira, na moeda do dono).
    func resumeCheck(_ record: LimitRenewal, session: AppSession, portfolio: Portfolio) -> (LimitResumeCheck, String)? {
        guard let chain = Chain.all.first(where: { $0.id == record.chainID }),
              let sell = Self.resolved(record.sellAssetID, chain: chain, session: session, portfolio: portfolio),
              let buy = Self.resolved(record.buyAssetID, chain: chain, session: session, portfolio: portfolio)
        else { return nil }
        let price = { (asset: Asset) in asset.coingeckoID.flatMap { portfolio.firmQuote(coingeckoID: $0)?.price } }
        let check = LimitResumeCheck.of(amountIn: record.amountIn, minimumOut: record.minimumOut, sellDecimals: sell.decimals,
                                        buyDecimals: buy.decimals, sellPrice: price(sell), buyPrice: price(buy))
        let text = check.text(sell: Self.label(sell), amount: Fmt.crypto(record.amountIn, decimals: sell.decimals, symbol: "", style: .full),
                              buy: Self.label(buy), minimum: Fmt.crypto(record.minimumOut, decimals: buy.decimals, symbol: "", style: .full))
        return (check, text)
    }

    /// Auditoria de 17/12/2026, A-I3: o contrato curto de um token fora da lista ("0x4ed4…efed"), para a pergunta da raiz
    /// nunca dizer so um simbolo que qualquer um pode copiar. nil na lista e na moeda da rede.
    static func unlistedContract(_ asset: Asset) -> String? {
        guard !ContractReading.listed(asset), let contract = CustomToken.reference(asset.kind) else { return nil }
        return Fmt.address(contract, chain: asset.chain)
    }

    /// O simbolo, com o contrato curto quando o token esta fora da lista: "XYZ · 0x4ed4…efed".
    static func label(_ asset: Asset) -> String {
        unlistedContract(asset).map { "\(asset.symbol) · \($0)" } ?? asset.symbol
    }

    /// A revisao da ordem nova na etapa 2, a partir do registro. As conferencias de hoje sao refeitas la (suporte do par,
    /// prova de que a antiga nao executou, saldo, autorizacao, preco). Nunca cria nem assina sozinha.
    func resumeItem(_ record: LimitRenewal, session: AppSession, portfolio: Portfolio) -> TradeReviewFlow.Item? {
        guard let wallet = session.selectedWallet, wallet.id == record.walletID, let chain = Chain.all.first(where: { $0.id == record.chainID }),
              let account = wallet.account(chain), let old = LimitReplacements.oldOrder(record, chain: chain),
              let sell = TradedAssets.resolve(record.sellAssetID, listed: Self.listed(record.sellAssetID, chain: chain), chain: chain,
                                              session: session, portfolio: portfolio),
              let buy = TradedAssets.resolve(record.buyAssetID, listed: Self.listed(record.buyAssetID, chain: chain), chain: chain,
                                             session: session, portfolio: portfolio)
        else { return nil }
        var request = LimitOrderRequest(walletID: wallet.id, chain: chain, account: account, sell: sell, buy: buy, amountIn: record.amountIn,
                                        minimumOut: record.minimumOut,
                                        validFor: record.validFor == CoWProtocol.untilCancelledValidity ? nil : record.validFor,
                                        signsOnColdDevice: wallet.isCold,
                                        venue: record.book)
        // "Renovar todas" em lote (14/12/2026): a antiga da CoW cancelada FORA DA CADEIA so e trocada por uma ordem na CoW (o
        // motor recusa a outra), e a gemea do lote volta gemea, com o prazo exato da que ficou (`twinOf`), nunca 30 dias.
        guard let replacement = record.replacement else { return nil }
        let offchain = replacement.oldVenue != .oneInch && (replacement.cowCancelOffchainAt != nil || replacement.cowOffchainBatch == true)
        if offchain, record.book == .oneInch { return nil }
        // Pentest de 15/12/2026, L6: o registro de antes da A3 (o mesmo prazo daria o UID da cancelada): a ordem nova sai na
        // CoW com 30 dias, separada da 1inch que ficou.
        let unpaired = RenewBatchDriver.unpairs(replacement, venue: record.book)
        if unpaired {
            request = LimitOrderRequest(walletID: wallet.id, chain: chain, account: account, sell: sell, buy: buy, amountIn: record.amountIn,
                                        minimumOut: record.minimumOut, validFor: RenewBatchPlanner.validFor, signsOnColdDevice: wallet.isCold,
                                        venue: record.book)
        } else if let twin = replacement.twinOf {
            request = LimitOrderRequest(walletID: wallet.id, chain: chain, account: account, sell: sell, buy: buy, amountIn: record.amountIn,
                                        minimumOut: record.minimumOut, validFor: nil, signsOnColdDevice: wallet.isCold, venue: record.book)
            request.twinOf = record.book == .oneInch ? .cow(uid: twin) : .oneInch(hash: twin)
        }
        var item = TradeReviewFlow.Item(kind: .limit(request), chain: chain, fiat: nil)
        item.cancelFirst = TradeReviewFlow.Replacement(order: old, via: .onchain)
        item.resumeFrom = record
        // Pentest de 15/12/2026, F3: o aviso ANTES de assinar, e a marca de "as duas podem executar" obrigatoria.
        if unpaired {
            item.pairNote = RenewBatchDriver.unpairsBeforeSigning
            item.pairAcknowledgement = RenewBatchDriver.unpairedAcknowledgement(amountIn: record.amountIn, sell: sell)
        }
        item.renewLimit = record.replacement?.renewLimit == true
        item.replacesRenewal = record.replacement?.oldOrderID
        return item
    }

    func forget(_ orderID: String, session: AppSession) {
        session.metadata.limitRenewals?.removeAll { $0.orderID == orderID }
        try? session.persist()
        due.removeAll { $0.id == orderID }
        Self.forgetNotices([orderID])
    }

    /// Tira da agenda do sistema os avisos destas ordens (tambem os de antes do resumo).
    static func forgetNotices(_ orderIDs: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(
            withIdentifiers: orderIDs.flatMap { [noticeID($0), "ordem-limite.\(legacyDigest($0))", "ordem-limite.\($0)"] }
        )
    }

    /// Le na rede as ordens vencidas da carteira escolhida. Executada ou cancelada sai da
    /// lista; vencida com algo a vender vira pergunta; sem resposta da rede, fica para a
    /// proxima vez.
    ///
    /// `portfolio`: de onde sai o token fora da lista que a carteira tem (`TradedAssets.resolve`). Sem ele, o token fora da
    /// lista ainda sai dos adicionados e dos ja negociados.
    func refresh(session: AppSession, portfolio: Portfolio? = nil) async {
        // A Escalibur Cold tambem refaz a ordem vencida: a pergunta abre a mesma revisao, e ela assina no aparelho.
        guard session.phase == .unlocked, let wallet = session.selectedWallet, wallet.signs else { return }
        #if DEBUG
        if previewing { return }
        #endif
        generation += 1
        let mine = generation
        let now = Date()
        var jobs: [ExpiryJob] = []
        for record in session.metadata.limitRenewals ?? [] where record.walletID == wallet.id && record.expiresAt <= now && !record.isReplacement
            && !LimitReplacements.inReplacement(record.orderID, list: session.metadata.limitRenewals ?? []) {
            // So a rede sem motor ou a carteira sem conta nela esquecem o registro.
            guard let chain = Chain.all.first(where: { $0.id == record.chainID }), let engine = TradeEngines.engine(for: chain), let account = wallet.account(chain)
            else {
                forget(record.orderID, session: session)
                continue
            }
            // M1 (revisao final de 08/12/2026): o token fora da lista (o adicionado, o que a carteira tem, o ja negociado) e
            // resolvido como na retomada da troca (`resumeCheck`, `resumeItem`). Antes so valia o da lista, e o "Refazer quando
            // vencer" de uma ordem com token fora dela era esquecido calado (o Android ja perguntava). Sem resolver agora, o
            // registro fica para a proxima leitura.
            guard let sell = Self.resolved(record.sellAssetID, chain: chain, session: session, portfolio: portfolio),
                  let buy = Self.resolved(record.buyAssetID, chain: chain, session: session, portfolio: portfolio)
            else { continue }
            jobs.append(ExpiryJob(index: jobs.count, record: record, chain: chain, engine: engine, account: account, sell: sell, buy: buy))
        }
        // Pela rede, em qualquer livro (`renewalLeft`): sem resposta, fica para a proxima vez. O relogio do aparelho (o
        // `expiresAt <= now` acima) e so o filtro de quais registros vale a pena ler: quem diz que a ordem venceu e a hora
        // da rede, dentro do `renewalLeft` (pentest final de 07/12/2026).
        // Bug hunt M5 (17/12/2026): ate 4 leituras ao mesmo tempo (antes uma por vez, e dez vencidas levavam minutos).
        // De ou para uma silenciosa, o primeiro pedido espera o intervalo da troca (`WalletSwitchGap`); outra carteira escolhida
        // (`cancelReads`) para a leitura na hora, e a resposta que ainda chegar nao vira pergunta (a geracao mudou).
        var results: [Int: LimitRenewalLeft] = [:]
        if !jobs.isEmpty {
            guard let pass = await WalletSwitchGap.shared.clear(for: wallet, stillWanted: {
                self.generation == mine && session.phase == .unlocked && session.selectedWallet?.id == wallet.id
            }) else { return }
            // Em toda saida deste bloco (auditoria de 17/12/2026, L1).
            defer { WalletSwitchGap.shared.ended(pass) }
            let reading = Task {
                await withTaskGroup(of: (Int, LimitRenewalLeft).self) { group in
                    var queue = jobs.makeIterator()
                    for _ in 0..<Self.replacementReadWidth {
                        guard let job = queue.next() else { break }
                        group.addTask { (job.index, await job.engine.renewalLeft(job.record, account: job.account, now: now)) }
                    }
                    var out: [Int: LimitRenewalLeft] = [:]
                    while let (index, left) = await group.next() {
                        out[index] = left
                        if let job = queue.next() { group.addTask { (job.index, await job.engine.renewalLeft(job.record, account: job.account, now: now)) } }
                    }
                    return out
                }
            }
            expiryReads[mine] = reading
            results = await withTaskCancellationHandler { await reading.value } onCancel: { reading.cancel() }
            expiryReads[mine] = nil
        }
        var found: [DueRenewal] = []
        for job in jobs {
            let record = job.record
            switch results[job.index] ?? .unknown {
            case .unknown, .open:
                continue
            // Bug hunt L4 (17/12/2026): a ordem nas duas que o Kit da por encerrada sem execucao (a faixa da 1inch fechada sem
            // prova, a da CoW cancelada na rede, ou sem resposta por tempo demais) nao e refeita; antes saia calada. Fica a linha
            // no cartao das que nao foram renovadas, com o motivo, ate o dono dispensar.
            case .done(let executed):
                if record.book == .both, !executed {
                    forgetNoting(record, reason: Self.bothNotRenewed, session: session)
                } else {
                    forget(record.orderID, session: session)
                }
            case .redo(let remaining, let fraction):
                found.append(DueRenewal(
                    record: record, chain: job.chain, sell: job.sell, buy: job.buy, amountIn: remaining,
                    minimumOut: DueRenewal.minimum(record, remaining: remaining), filledFraction: fraction
                ))
            }
        }
        // A ultima leitura, da carteira que ainda e a escolhida e ainda existe, com o app destravado. M5: a pergunta do fim do
        // prazo sai antes da leitura das trocas (a folha espera as perguntas delas, `LimitRenewalPrompts`).
        if generation == mine, session.phase == .unlocked, session.selectedWallet?.id == wallet.id,
           session.metadata.wallets.contains(where: { $0.id == wallet.id }) {
            due = found
        }
        // As trocas de ordem que morreram na espera (M4): a pergunta, ou o aviso de que sairam. A leitura parada pela troca de
        // carteira (`cancelReads`) nao le as da nova: o `refresh` da escolha le.
        guard generation == mine else { return }
        await refreshReplacements(session: session)
        // Bug hunt M2 (17/12/2026): o vigia de 20 s volta a cada leitura (o destravar, a troca de carteira), e nao so ao abrir a
        // lista de ordens: antes, depois de travar, a troca pronta so virava pergunta na proxima abertura da lista.
        if session.phase == .unlocked, let current = session.selectedWallet,
           !LimitReplacements.pending(session.metadata.limitRenewals ?? [], wallet: current.id).isEmpty {
            watchReplacements(session: session)
        }
    }

    private struct ExpiryJob: Sendable {
        let index: Int
        let record: LimitRenewal
        let chain: Chain
        let engine: any TradeEngine
        let account: DerivedAccount
        let sell: Asset
        let buy: Asset
    }

    /// L4: o texto da linha da ordem nas duas que venceu e nao foi refeita.
    static var bothNotRenewed: String {
        String(localized: "O prazo desta ordem nas duas (CoW e 1inch) acabou, e ela não foi refeita: o app não conseguiu provar na rede que nenhuma das duas partes executou. Confira o saldo e, se ainda quiser vender, crie a ordem de novo.")
    }

    /// L4: tira o registro de refazer e deixa a linha no cartao (`droppedReplacements`), na mesma gravacao. Recusada a gravacao,
    /// nada muda, e a proxima leitura tenta de novo.
    private func forgetNoting(_ record: LimitRenewal, reason: String, session: AppSession) {
        let list = session.metadata.limitRenewals
        let droppedBefore = session.metadata.droppedReplacements
        session.metadata.limitRenewals?.removeAll { $0.orderID == record.orderID }
        var dropped = (droppedBefore ?? []).filter { $0.id != record.orderID.lowercased() }
        dropped.append(DroppedReplacement(record: record, reason: reason, at: Date()))
        session.metadata.droppedReplacements = Array(dropped.suffix(DroppedReplacement.limit))
        do {
            try session.persist()
        } catch {
            session.metadata.limitRenewals = list
            session.metadata.droppedReplacements = droppedBefore
            return
        }
        due.removeAll { $0.id == record.orderID }
        Self.forgetNotices([record.orderID])
    }

    #if DEBUG
    /// `-tela refazer`: uma ordem vencida de mentira, so para conferir o desenho.
    func preview(_ item: DueRenewal) {
        previewing = true
        due = [item]
    }

    private var previewing = false

    /// `-tela ordens-trocas`: o cartao da lista de ordens com trocas de mentira, sem ler a rede (a leitura tiraria os registros
    /// falsos), e "conferindo" nas que vierem em `checking`.
    func previewReplacements(checking: Set<String>, stuck: Set<String> = []) {
        previewing = true
        checkingReplacements = checking
        stuckReplacements = stuck
    }
    #endif

    static func listed(_ id: String, chain: Chain) -> Asset? {
        TokenRegistry.assets(on: chain).first { $0.id == id }
    }

    /// O ativo de um registro: o da lista ou, fora dela, o adicionado, o que a carteira tem (com `portfolio`) ou o ja negociado.
    static func resolved(_ id: String, chain: Chain, session: AppSession, portfolio: Portfolio?) -> Asset? {
        if let listed = listed(id, chain: chain) { return listed }
        if let portfolio { return TradedAssets.resolve(id, listed: nil, chain: chain, session: session, portfolio: portfolio) }
        return session.metadata.customTokens.first { $0.id == id } ?? session.metadata.tradedAssets?.first { $0.id == id }
    }

    // MARK: Aviso

    /// Um resumo do UID, e nao o UID: o pedido de notificacao fica no armazenamento do sistema, fora do cofre, e o
    /// UID traz o endereco do dono (o da carteira com passphrase inclusive). O app so precisa saber que e uma ordem
    /// (quinta passada da auditoria de 03/11/2026, como no Android). Com a chave desta instalacao: sem ela, o resumo
    /// se desfazia por dicionario, porque o UID de toda ordem executada e publico na cadeia (sexta passada).
    nonisolated static func digest(_ orderID: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(orderID.lowercased().utf8), using: NoticeKey.current())
            .prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// O resumo sem chave da versao anterior: so para tirar da agenda o que ela marcou.
    nonisolated static func legacyDigest(_ orderID: String) -> String {
        SHA256.hash(data: Data(orderID.lowercased().utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func noticeID(_ orderID: String) -> String { "ordem-limite.\(digest(orderID))" }

    /// O aviso da edicao interrompida: a ordem antiga foi cancelada e o app saiu da frente (ou travou) antes de a nova ser
    /// criada. Um so, sem ativo nem valor (a tela bloqueada nao conta o que a carteira tem). `afterMinutes`: o tempo que a
    /// rede leva para o cancelamento ficar definitivo; zero, agora.
    static let editReminderID = "ordem-limite.edicao-pendente"

    static func scheduleEditReminder(afterMinutes minutes: Int) {
        // Modo calculadora: nenhum aviso sai (a guarda unica, `CalculatorMode`).
        guard CalculatorMode.notificationsAllowed else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Falta criar a ordem nova")
        content.body = String(localized: "A ordem antiga já foi cancelada e a nova ainda não existe. Abra a Escalibur para criar.")
        content.sound = .default
        content.categoryIdentifier = category
        content.userInfo = ["ordem": "1"]
        let request = UNNotificationRequest(
            identifier: editReminderID, content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(max(1, minutes * 60)), repeats: false)
        )
        UNUserNotificationCenter.current().add(request)
    }

    static func cancelEditReminder() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [editReminderID])
    }

    /// O aviso nao diz ativo nem valor: a tela bloqueada nao conta o que a carteira tem.
    static func scheduleNotice(_ record: LimitRenewal) {
        // Modo calculadora: nenhum aviso sai (a guarda unica, `CalculatorMode`).
        guard CalculatorMode.notificationsAllowed else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "O prazo de uma ordem limite acabou")
        content.body = String(localized: "Abra a Escalibur: se ainda faltar vender, o app pergunta se refaz com o mesmo preço.")
        content.categoryIdentifier = category
        // So que e uma ordem: o toque abre a ordem limite, e o id nao precisa ir junto.
        content.userInfo = ["ordem": "1"]
        let interval = max(60, record.expiresAt.timeIntervalSinceNow + 60)
        let request = UNNotificationRequest(
            identifier: noticeID(record.orderID), content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        )
        UNUserNotificationCenter.current().add(request)
    }
}

/// Uma vez, depois de atualizar: os avisos de ordem agendados e mostrados pelas versoes anteriores saem (o id levava o
/// UID cru ou o resumo sem chave, e a carteira com passphrase tambem tinha o aviso do fim do prazo), e os de agora
/// sao marcados de novo, no formato novo (setima passada da auditoria de 03/11/2026).
@MainActor
enum NoticeMigration {
    static var marker: URL { NoticeKey.directory.appendingPathComponent("formato-2") }

    static func runOnce(_ session: AppSession) {
        guard session.phase == .unlocked else { return }
        // A cada destravar: a ordem da carteira com passphrase sai do arquivo das ordens (classe C, com o UID e o dono),
        // se uma versao anterior a deixou entrar; o endereco de uma carteira sem passphrase fica (oitava passada).
        let wallets = session.metadata.wallets
        let hidden = Set(wallets.filter(\.silentWallet).flatMap(AppSession.evmOwners))
            .subtracting(wallets.filter { !$0.silentWallet }.flatMap(AppSession.evmOwners))
        let pending = !FileManager.default.fileExists(atPath: marker.path)
        guard pending else {
            if !hidden.isEmpty { Task { await LimitOrderWatch.shared.purge(owners: hidden) } }
            return
        }
        let now = Date()
        let renewals = (session.metadata.limitRenewals ?? []).filter { record in
            session.metadata.wallets.first { $0.id == record.walletID }?.silentWallet == false && record.expiresAt > now
        }
        let marker = self.marker
        // A epoca do travar e do apagar tudo: travou ou apagou no meio, para, sem marcar nada (um apagar tudo logo
        // depois recriava a chave e agendava avisos das carteiras apagadas; oitava passada). O que ja saiu sai de novo
        // no proximo destravar.
        let epoch = session.lockEpoch
        let still = { session.lockEpoch == epoch && session.phase == .unlocked }
        Task {
            let center = UNUserNotificationCenter.current()
            let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix("ordem-limite.") }
            guard still() else { return }
            center.removePendingNotificationRequests(withIdentifiers: pending)
            let delivered = await center.deliveredNotifications().map(\.request.identifier).filter { $0.hasPrefix("ordem-limite.") }
            guard still() else { return }
            center.removeDeliveredNotifications(withIdentifiers: delivered)
            await LimitOrderWatch.shared.purge(owners: hidden)
            guard still() else { return }
            for record in renewals { LimitRenewalCenter.scheduleNotice(record) }
            await LimitOrderWatch.shared.rescheduleWarnings()
            guard still() else { return }
            NoticeKey.mark(marker)
        }
    }
}

/// Os registros das gemeas das ordens nas duas nos metadados (`DualLimitTwin`, do Kit): entram no envio, saem quando vencem.
/// A lista de ordens abertas grava o que o motor devolve (`openOrders(account:includeOneInch:twins:)`).
@MainActor
enum DualLimitTwinStore {
    /// Grava o registro das gemeas. A gravacao recusada volta como erro: a tela de concluida diz que o registro nao ficou
    /// (revisao de seguranca de 07/12/2026), em vez de a ordem parecer acompanhada sem estar.
    static func add(_ twin: DualLimitTwin, session: AppSession) throws {
        var list = session.metadata.dualTwins ?? []
        list.removeAll { $0.id == twin.id }
        list.append(twin)
        session.metadata.dualTwins = list
        try session.persist()
    }

    /// O que gravar antes de a ordem da 1inch sair (`TradeEngine.oneInchSigning`): o registro da ordem, o das gemeas (nas
    /// duas) e a marca de que a carteira usou a 1inch nesta rede, numa gravacao so, com o aparelho destravado. Erro: nada
    /// ficou gravado, e quem chama avisa.
    static func addSigning(_ signing: OneInchSigning, chain: Chain, session: AppSession) throws {
        session.metadata.oneInchOrders = OneInchOrderRecords.adding(signing.record, to: session.metadata.oneInchOrders)
        // A marca de que a da 1inch pode ter saido nunca volta a "nao saiu" (`DualLimitTwin.adding`, 14/12/2026).
        if let twin = signing.twin { session.metadata.dualTwins = DualLimitTwin.adding(twin, to: session.metadata.dualTwins) }
        if let index = session.metadata.wallets.firstIndex(where: { $0.id == signing.record.walletID }) {
            var chains = session.metadata.wallets[index].oneInchChains ?? []
            chains.insert(chain.id)
            session.metadata.wallets[index].oneInchChains = chains
        }
        try session.persist()
    }

    /// Os registros das ordens da 1inch da carteira nesta rede, para o motor: os dos metadados e os que a gravacao recusou,
    /// da memoria (`OneInchSigningMemory`).
    static func oneInchRecords(wallet: UUID, chain: Chain, session: AppSession) -> [OneInchOrderRecord] {
        allOneInchRecords(session).filter { $0.walletID == wallet && $0.chainID == chain.id }
    }

    /// Todos os registros das gemeas: os dos metadados e os que a gravacao recusou, da memoria (`OneInchSigningMemory`, o
    /// mesmo do Android). Sem o registro, a da CoW apareceria como uma ordem simples, com o Editar, enquanto a da 1inch vive
    /// (pentest final de 07/12/2026).
    static func allTwins(_ session: AppSession) -> [DualLimitTwin] {
        OneInchSigningMemory.shared.twins(adding: session.metadata.dualTwins ?? [])
    }

    static func allOneInchRecords(_ session: AppSession) -> [OneInchOrderRecord] {
        OneInchSigningMemory.shared.records(adding: session.metadata.oneInchOrders ?? [])
    }

    /// O registro das gemeas da ordem da CoW com este UID.
    static func twin(cowUID: String, session: AppSession) -> DualLimitTwin? {
        allTwins(session).first { $0.cowUID.lowercased() == cowUID.lowercased() }
    }

    /// Os registros que a gravacao recusou no envio vao de novo aos metadados (agora, ou no proximo destravar); o que ja esta
    /// la sai da memoria. O de carteira removida sai sem gravar. A lista de ordens chama a cada leitura.
    static func saveUnsaved(session: AppSession) {
        let pending = OneInchSigningMemory.shared.pending()
        guard !pending.isEmpty else { return }
        for item in pending {
            let signing = item.signing, chain = item.chain
            let saved = session.metadata.oneInchOrders?.contains { $0.orderHash == signing.record.orderHash } == true
                && (signing.twin == nil || session.metadata.dualTwins?.contains { $0.id == signing.twin?.id } == true)
            if saved || !session.metadata.wallets.contains(where: { $0.id == signing.record.walletID }) {
                OneInchSigningMemory.shared.forget(hash: signing.record.orderHash)
                continue
            }
            session.whenUnlocked { session in
                guard session.metadata.wallets.contains(where: { $0.id == signing.record.walletID }) else { return }
                try? addSigning(signing, chain: chain, session: session)
            }
        }
    }

    /// O cancelamento da CoW na rede que saiu (`TradeSubmission.cowCancels`): a transacao e a base no registro das gemeas, se
    /// a ordem tem um, para o vigia provar que ela nao executou antes. So destravado; a gravacao recusada volta como erro. A
    /// etapa 2 da edicao usa a copia da propria tela de qualquer jeito.
    static func noteCoWCancel(_ reference: CoWCancelReference, session: AppSession) throws {
        let uid = reference.uidText
        guard var list = session.metadata.dualTwins, let index = list.firstIndex(where: { $0.cowUID.lowercased() == uid }) else { return }
        guard session.phase == .unlocked else { throw WalletError.locked }
        list[index].note(cowCancel: reference)
        session.metadata.dualTwins = list
        try session.persist()
    }

    /// A prova do cancelamento da CoW lida (`CancellationWait.untilCoWCancelled`): fica no registro das gemeas, se ha um.
    static func noteCoWProved(uid: String, session: AppSession) {
        let uid = uid.lowercased()
        session.whenUnlocked { session in
            guard var list = session.metadata.dualTwins, let index = list.firstIndex(where: { $0.cowUID.lowercased() == uid }) else { return }
            list[index].cowCancelProved = true
            session.metadata.dualTwins = list
            try? session.persist()
        }
    }

    /// Os registros que a leitura mostrou encerrados (a faixa fechada na rede ou o prazo passado) saem; o resto fica. Os de uma
    /// ordem que nunca saiu do aparelho (`OneInchOrderRecords.neverSent`, 14/12/2026) saem tambem, mesmo sem nada encerrado.
    static func applyOneInchRead(closed: Set<String>, session: AppSession) {
        guard !closed.isEmpty || (session.metadata.oneInchOrders ?? []).contains(where: { OneInchOrderRecords.neverSent($0) }) else { return }
        session.whenUnlocked { session in
            let old = session.metadata.oneInchOrders ?? []
            let list = OneInchOrderRecords.afterRead(old, closed: closed, wallets: Set(session.metadata.wallets.map(\.id)))
            guard list != old else { return }
            session.metadata.oneInchOrders = list.isEmpty ? nil : list
            try? session.persist()
        }
    }

    /// O cancelamento da 1inch que saiu (`TradeSubmission.oneInchCancels`): a transacao e a base, no registro das gemeas e no
    /// da ordem com este hash, para a prova de que ele chegou antes de qualquer execucao (a renovacao e o vigia). So
    /// destravado; a gravacao recusada volta como erro, e a tela diz isso (revisao de 07/12/2026). A copia na memoria
    /// (`OneInchCancelMemory`) fica de qualquer jeito.
    static func noteOneInchCancel(_ reference: OneInchCancelReference, session: AppSession) throws {
        OneInchCancelMemory.remember(reference)
        guard session.phase == .unlocked else { throw WalletError.locked }
        let hash = reference.hashText
        if var list = session.metadata.dualTwins, let index = list.firstIndex(where: { $0.oneInchHash.lowercased() == hash }) {
            list[index].oneInchCancelTx = reference.transaction
            list[index].oneInchCancelBase = reference.base
            list[index].oneInchCancelProved = nil
            session.metadata.dualTwins = list
        }
        session.metadata.oneInchOrders = OneInchOrderRecords.noting(cancel: reference.transaction, base: reference.base, hash: hash,
                                                                    in: session.metadata.oneInchOrders)
        // G1 do "Renovar todas" (14/12/2026): o registro da troca cuja antiga (ou a irma da 1inch dela) e esta ordem leva a
        // mesma transacao e base, na mesma gravacao (a prova le dali; antes ficava sem, e a troca esperava sem fim).
        if let list = session.metadata.limitRenewals {
            var next = list
            for record in list {
                guard let replacement = record.replacement,
                      (replacement.oldVenue == .oneInch ? replacement.oldOrderID : replacement.oneInchHash)?.lowercased() == hash else { continue }
                next = LimitReplacements.updatingOneInchCancel(oldOrderID: replacement.oldOrderID, reference: reference, in: next)
            }
            if next != list { session.metadata.limitRenewals = next }
        }
        try session.persist()
    }

    /// A prova lida (`CancellationWait.untilOneInchClosed`): fica no registro das gemeas e no da ordem, e a faixa fechada
    /// basta dali em diante. A gravacao recusada volta como erro: a prova e refeita na proxima vez.
    static func noteOneInchProved(hash: String, session: AppSession) throws {
        OneInchCancelMemory.markProved(hash: hash)
        guard session.phase == .unlocked else { throw WalletError.locked }
        let hash = hash.lowercased()
        if var list = session.metadata.dualTwins, let index = list.firstIndex(where: { $0.oneInchHash.lowercased() == hash }) {
            list[index].oneInchCancelProved = true
            session.metadata.dualTwins = list
        }
        if var records = session.metadata.oneInchOrders, let index = records.firstIndex(where: { $0.orderHash == hash }) {
            records[index].cancelProved = true
            session.metadata.oneInchOrders = records
        }
        try session.persist()
    }

    /// O cancelamento da 1inch desta ordem para a prova: o que esta tela enviou (`sent`), o do registro das gemeas, o do
    /// registro da ordem e o da memoria (`OneInchCancelMemory`), nesta ordem; o primeiro com a base vale. Provado em qualquer
    /// um deles com a mesma transacao, vale provado.
    static func cancelReference(hash: String, session: AppSession, sent: [OneInchCancelReference] = []) -> OneInchCancelReference? {
        let hash = hash.lowercased()
        let twin = allTwins(session).first { $0.oneInchHash.lowercased() == hash }
        let record = oneInchRecord(hash: hash, session: session)
        let candidates = sent.filter { $0.hashText == hash }
            + [twin.flatMap(OneInchCancelReference.init(twin:)), record.flatMap(OneInchCancelReference.init(record:)),
               OneInchCancelMemory.reference(hash: hash)].compactMap { $0 }
        guard var chosen = candidates.first(where: { $0.base != nil }) ?? candidates.first else { return nil }
        if candidates.contains(where: { $0.transaction.lowercased() == chosen.transaction.lowercased() && $0.proved }) { chosen.proved = true }
        return chosen
    }

    /// A faixa de uma ordem da 1inch da lista: do registro local, ou dos traits da ordem (a da lista ou a refeita da gemea).
    static func oneInchSlot(of order: OpenOrder, session: AppSession) -> UInt64? {
        if let record = oneInchRecord(hash: order.id, session: session) { return record.slot }
        guard let traits = order.oneInchOrder?.makerTraits ?? order.oneInchTwinTraits else { return nil }
        let slot = OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: traits))
        return OneInchNonces.slotRange.contains(slot) ? slot : nil
    }

    /// O registro da ordem da 1inch com este hash, se o app guardou.
    static func oneInchRecord(hash: String, session: AppSession) -> OneInchOrderRecord? {
        allOneInchRecords(session).first { $0.orderHash == hash.lowercased() }
    }

    /// Tira os registros de uma ordem da 1inch que nao saiu do aparelho. A gravacao recusada volta como erro: a tela diz que
    /// ela pode aparecer na lista ate vencer (revisao de 07/12/2026).
    static func removeUnsent(_ signing: OneInchSigning, session: AppSession) throws {
        OneInchSigningMemory.shared.forget(hash: signing.record.orderHash)
        guard session.phase == .unlocked else { throw WalletError.locked }
        session.metadata.oneInchOrders?.removeAll { $0.orderHash == signing.record.orderHash }
        if session.metadata.oneInchOrders?.isEmpty == true { session.metadata.oneInchOrders = nil }
        if let twin = signing.twin { session.metadata.dualTwins?.removeAll { $0.id == twin.id } }
        if session.metadata.dualTwins?.isEmpty == true { session.metadata.dualTwins = nil }
        try session.persist()
    }

    /// As da carteira nesta rede, para o motor.
    static func twins(wallet: UUID, chain: Chain, session: AppSession) -> [DualLimitTwin] {
        allTwins(session).filter { $0.walletID == wallet && $0.chainID == chain.id }
    }

    /// O que o motor devolveu: `read`, os ids que foram a ele (so das redes que responderam); `fresh`, os que voltaram (sem os
    /// aposentados). Junta por id aos guardados agora (`DualLimitTwin.afterRead`, o mesmo do Android): o lido e devolvido e
    /// atualizado (o que a rede ja mostrou so cresce), o lido e aposentado sai, e o resto fica (uma gemea gravada durante a
    /// leitura nao some). Nada volta de uma carteira removida durante a leitura.
    static func applyRead(read: Set<String>, fresh: [DualLimitTwin], session: AppSession) {
        session.whenUnlocked { session in
            let old = session.metadata.dualTwins ?? []
            let list = DualLimitTwin.afterRead(old, read: read, returned: fresh, wallets: Set(session.metadata.wallets.map(\.id)))
            guard list != old else { return }
            session.metadata.dualTwins = list.isEmpty ? nil : list
            try? session.persist()
        }
    }
}
