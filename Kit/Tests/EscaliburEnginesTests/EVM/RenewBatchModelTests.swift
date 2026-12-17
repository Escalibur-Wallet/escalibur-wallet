@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

// "Renovar todas" em lote contra um MUNDO modelado (pedido de 14/12/2026): os livros da CoW e da 1inch, a cadeia com nonces e
// recibos, a lista gravada dos registros da troca, o assinador, a fila de nonces do app, a presenca das ordens novas e os
// relogios (o da rede e o do aparelho, que pode estar adiantado ou atrasado). A prova (`replacementState`) e honesta: sai da
// VERDADE do mundo, nunca diz "pronta" para uma ordem viva ou executada. Um roteiro de tela joga o condutor de verdade
// (`RenewBatchDriver`) contra esse mundo, com o app morrendo em qualquer passo (e no meio de cada passo) e voltando so da lista
// gravada, e as invariantes de seguranca sao conferidas depois de CADA passo e no fim.
//
// Invariantes (os numeros dos avisos):
//  1  nunca duas ordens novas vivas da mesma linha no mesmo livro, nem a antiga aberta junto com a nova no mesmo livro;
//  2  a nova que substitui uma antiga so e enviada com a antiga cancelada de verdade, sem executar alem do mostrado, e com a
//     janela de liquidacao do fora da cadeia (5 min depois do aceite) fechada;
//  2b a hora do aceite gravada nunca e anterior ao aceite de verdade (a folga da prova conta dela);
//  3  a antiga da CoW cancelada fora da cadeia nunca e trocada por uma ordem so na 1inch;
//  4  livro fora de V: nada cancelado, nada criado;
//  5  nada e transmitido ou enviado antes de uma gravacao com o registro (e os ids tentados) dele;
//  6  nenhuma transacao com buraco de nonce (nem reuso de um nonce ja gasto);
//  7a nenhum registro preso: passado o tempo bastante, a lista da carteira esvazia;
//  7b o aviso que diz "a ordem continua como estava" nunca sai com uma antiga da linha cancelada e sem nova no lugar;
//  7d (com as respostas todas certas) cada linha termina intacta ou completa, nunca pela metade;
//  8  a soma vendida pelas ordens vivas de um livro nunca passa do que as linhas daquele livro vendem.
//  N1 (pentest de 15/12/2026) outra tela (o Editar ou o Renovar de uma linha so) nunca grava a troca de uma linha que o lote
//     ja segura, e o lote nunca grava (nem cancela, nem cria) uma linha que uma troca de uma ordem so segura: nunca dois
//     registros vivos da mesma linha;
//  N3 (pentest de 15/12/2026) nada assinado antes de o app travar (ou travar e destravar) sai depois disso;
//  N4 (pentest de 15/12/2026) nenhuma transacao de cancelamento da 1inch e transmitida sem a marca de transmitido gravada.

// MARK: - Gerador deterministico (nada de aleatorio do sistema)

struct RBMRandom: Sendable {
    private var state: UInt64
    init(seed: UInt64) {
        state = (seed &+ 0x9E37_79B9_7F4A_7C15) &* 0xBF58_476D_1CE4_E5B9
        if state == 0 { state = 0x2545_F491_4F6C_DD1D }
    }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
    mutating func int(_ bound: Int) -> Int { bound <= 1 ? 0 : Int(next() % UInt64(bound)) }
    mutating func range(_ range: ClosedRange<Int>) -> Int { range.lowerBound + int(range.count) }
    mutating func chance(_ p: Double) -> Bool { p > 0 && Double(next() % 1_000_000) / 1_000_000.0 < p }
    mutating func pick<T>(_ items: [T]) -> T { items[int(items.count)] }
}

// MARK: - Respostas roteirizadas

enum RBMSign: Sendable { case signed, cancelled, failed }
enum RBMBroadcast: Sendable { case ok, refused, uncertainApplied, uncertainLost }
enum RBMMine: Sendable { case confirm(TimeInterval), revert(TimeInterval) }
enum RBMCoWCancel: Sendable { case accepted, refused, uncertainApplied, uncertainLost }
enum RBMCreate: Sendable, Equatable { case sent, refused, rateLimited(Int), uncertainPosted, uncertainLost }

/// As respostas forcadas, consumidas na ordem. Vazias: as do modo aleatorio (`RBMKnobs`), ou o caminho feliz.
struct RBMScript: Sendable {
    var sign: [RBMSign] = []
    /// O numero da gravacao (1, 2, ...) que falha.
    var failWrites: Set<Int> = []
    /// O numero da anotacao de nonces que falha.
    var failNonces: Set<Int> = []
    /// Os cancelamentos da 1inch, na ordem das transmissoes.
    var broadcast: [RBMBroadcast] = []
    var mine: [RBMMine] = []
    /// Hashes antigos da 1inch que executam antes de o cancelamento minerar.
    var fillBeforeMine: Set<String> = []
    var cowCancel: [RBMCoWCancel] = []
    /// UIDs antigos da CoW que executam em parte antes de o cancelamento chegar.
    var earlyFill: Set<String> = []
    /// UIDs que um solver liquida dentro da janela de 5 minutos depois do aceite.
    var lateFill: Set<String> = []
    /// Por linha (o id da antiga, minusculo), na ordem dos envios dela.
    var create: [String: [RBMCreate]] = [:]
    /// Na ordem dos envios (depois de `create`).
    var createSeq: [RBMCreate] = []
    var presenceUnknown = 0
    var apiSilent = 0
    var chainTimeSilent = 0
    /// O app morre logo depois do efeito externo numero k (gravacao, nonces, transmissao, envio).
    var killAfterEffect: Set<Int> = []
    /// Pentest de 15/12/2026, N3: o app trava logo depois do efeito k (e fica travado ate o passo seguinte da tela).
    var lockAfterEffect: Set<Int> = []
    /// Pentest de 15/12/2026, N3: o app trava e destrava logo depois do efeito k (a epoca muda, a sessao continua aberta).
    var relockAfterEffect: Set<Int> = []
    /// Pentest de 15/12/2026, N1: no passo k da tela (1, 2, ...), outra tela tenta gravar a troca de uma ordem so: a linha de
    /// indice `row`, pela antiga da 1inch (`sibling`, no par) ou pela da CoW.
    var singleAtBoundary: [Int: RBMSingle] = [:]
}

/// Pentest de 15/12/2026, N1: a troca de uma ordem so de outra tela (a linha, e por qual das antigas).
struct RBMSingle: Sendable {
    var row: Int
    var sibling: Bool
}

/// O modo aleatorio: a chance de cada resposta ruim.
struct RBMKnobs: Sendable {
    var signCancel = 0.0, signFail = 0.0
    var writeFail = 0.0
    var nonceFail = 0.0
    var broadcastRefused = 0.0, broadcastUncertainApplied = 0.0, broadcastUncertainLost = 0.0
    var mineRevert = 0.0, mineSlow = 0.0
    var oneInchFillBeforeMine = 0.0
    var cowRefused = 0.0, cowUncertainApplied = 0.0, cowUncertainLost = 0.0
    var cowEarlyFill = 0.0, cowLateFill = 0.0
    var createRefused = 0.0, createRateLimited = 0.0, createUncertainPosted = 0.0, createUncertainLost = 0.0
    var presenceUnknown = 0.0, apiSilent = 0.0, chainTimeSilent = 0.0
    var killAtBoundary = 0.0, killMidCall = 0.0
    /// Pentest de 15/12/2026: outra tela tenta a troca de uma ordem so (N1); o app trava, ou trava e destrava, no meio (N3).
    var singleFlow = 0.0, lockMidStep = 0.0
}

/// O que a tela faz (o dono e a tela, nao o mundo).
struct RBMPolicy: Sendable {
    /// A tela oferece "Cancelar na CoW" de novo (cowNotSent, cowStillOpen) e o dono aceita.
    var retryCoW = true
    /// Segundos entre o plano do lote e a primeira montagem dos cancelamentos (o dono lendo a lista).
    var planDelay: ClosedRange<Int> = 0...5
    /// Segundos entre montar e confirmar (passou de 60, o plano vence e a tela monta de novo).
    var reviewDelay: ClosedRange<Int> = 2...10
    var maxKills = 3
    /// Passadas da espera dentro da tela (de 15 em 15 s), antes de a tela fechar e a retomada assumir.
    var sessionPolls = 40
    /// Pentest de 15/12/2026, A2: depois das sessoes, o dono abre o lote de novo sobre as linhas que a lista ainda mostra abertas,
    /// com os registros da primeira rodada pendentes.
    var replan = false
}

struct RBMViolation: Sendable, CustomStringConvertible {
    let code: String
    let tag: String
    let text: String
    let at: String
    var description: String { "[inv \(code) | \(tag)] \(at): \(text)" }
}

struct RBMKilled: Error {}

enum RBMBooks {
    static func of(_ venue: LimitOrderVenue) -> [LimitOrderVenue] {
        switch venue {
        case .cow: return [.cow]
        case .oneInch: return [.oneInch]
        case .both: return [.cow, .oneInch]
        }
    }
    static func name(_ venue: LimitOrderVenue) -> String {
        switch venue {
        case .cow: return "cow"
        case .oneInch: return "1inch"
        case .both: return "duas"
        }
    }
}

/// Uma "mensagem" assinavel (a ordem da CoW, a da 1inch, a mensagem `OrderCancellations`): nao e transacao da rede.
struct RBMMessage: SignableTransaction {
    let chain: Chain
    let signingRequests: [SigningRequest] = []
    func assemble(with signatures: [ProducedSignature]) throws -> SignedTransaction { throw SigningError.wrongSignatureCount }
}

// MARK: - O mundo

final class RBMWorld: @unchecked Sendable {
    enum State: Sendable { case open, cancelled, filled }
    enum Kind: String, Sendable, CaseIterable { case cow, oneInch, pair }

    struct Row: Sendable {
        let id: String
        let chainID: String
        let kind: Kind
        let cowOld: String?
        let oneOld: String?
        let amount: BigUInt
        var planned = false
        var skipped: RenewSkipReason?
    }

    struct Order: Sendable {
        let id: String
        let chainID: String
        let book: LimitOrderVenue
        let rowID: String
        let isOld: Bool
        let amount: BigUInt
        var extraSold: BigUInt = 0
        var state: State = .open
        var cancelledAt: Date?
        var cancelVia: String?
        /// O aceite de verdade do cancelamento fora da cadeia.
        var acceptedAt: Date?
        var postedAt: Date?
        var plan: String?
    }

    enum TxKind: Sendable { case cancel([String]), approval(String) }

    struct Tx: Sendable {
        let id: String
        let chainID: String
        let nonce: UInt64
        let kind: TxKind
        let mineAt: Date
        let ok: Bool
        var mined: Date?
    }

    struct Fill: Sendable {
        let at: Date
        let orderID: String
        /// Liquida mesmo cancelada (o solver que ja estava liquidando quando o cancelamento fora da cadeia chegou).
        let ignoresCancel: Bool
        let all: Bool
    }

    struct QueueEntry: Sendable {
        let chainID: String
        let nonce: UInt64
        let hash: String
        let at: Date
    }

    enum PlanInfo: Sendable {
        case oneCancel(chainID: String, hashes: [String], nonce: UInt64)
        case cowCancel(chainID: String, uids: [String])
        case create(chainID: String, create: RenewCreate, cowUID: String?, oneHash: String?, approvals: [String])
    }

    let lock = NSLock()
    let start: Date
    let wallet: UUID
    let books: LimitOrderVenue
    private(set) var now: Date
    let skew: TimeInterval
    var knobs: RBMKnobs?
    var script: RBMScript
    var rng: RBMRandom
    let apiLag: TimeInterval
    let presenceLag: TimeInterval
    var approvalNeeded: Set<String> = []
    var maxKills: Int

    private(set) var rows: [String: Row] = [:]
    /// As linhas na ordem em que foram montadas (o indice do roteiro `singleAtBoundary`).
    private(set) var rowOrder: [String] = []
    /// Pentest de 15/12/2026, N3: a epoca da sessao (sobe a cada trava) e se esta travada agora.
    private(set) var epoch = 1
    private(set) var sessionLocked = false
    /// A epoca em que cada assinatura saiu (pelo id da assinada).
    private var signedEpoch: [String: Int] = [:]
    /// Pentest de 15/12/2026, N1: as trocas de uma ordem so gravadas por outra tela (a chave -> passos que ainda ficam).
    private var singles: [String: Int] = [:]
    private var boundaries = 0
    private(set) var singleRefused = 0
    private(set) var singleSaved = 0
    /// O prazo de cada antiga da 1inch (o do par e proprio da linha: dois pares iguais com o mesmo prazo seriam a mesma ordem da
    /// CoW, o mesmo UID).
    var oneInchExpiry: [String: Date] = [:]
    /// A linha ja tem uma ordem nova (a lista mostraria a linha mudada, nunca a de antes).
    func hasNew(_ rowID: String) -> Bool { locked { orders.values.contains { !$0.isOld && $0.rowID == rowID.lowercased() } } }
    private(set) var rowOfOld: [String: String] = [:]
    private(set) var orders: [String: Order] = [:]
    private(set) var txs: [String: Tx] = [:]
    private var minedNext: [String: UInt64] = [:]
    private var lastMined: [String: Date] = [:]
    private(set) var list: [LimitRenewal] = []
    private var writes = 0, nonceRecords = 0, effects = 0
    private var queue: [QueueEntry] = []
    private var plans: [UUID: PlanInfo] = [:]
    private var fills: [Fill] = []
    private var rateLeft: [UUID: Int] = [:]
    private var slotCounter: UInt64 = 5_000
    private var signCounter = 0
    var dead = false
    private(set) var kills = 0
    private(set) var trace: [String] = []
    private(set) var violations: [RBMViolation] = []
    /// Os registros que sairam da lista sem a ordem nova (o id da antiga), para a conferencia do fim.
    private(set) var removedWithoutCreate: [String] = []
    /// As linhas cuja ordem nova ja estava no livro quando a presenca disse "nao existe" (o atraso da listagem).
    private var lagMisses = Set<String>()

    static let nonceBase: UInt64 = 7
    static let settleWindow: TimeInterval = 300
    static let oneInchFinality: TimeInterval = 60
    static let propagation: TimeInterval = 120

    init(start: Date, books: LimitOrderVenue, skew: TimeInterval = 0, apiLag: TimeInterval = 0, presenceLag: TimeInterval = 0,
         script: RBMScript = RBMScript(), knobs: RBMKnobs? = nil, seed: UInt64 = 1, maxKills: Int = 3) {
        self.start = start
        self.now = start
        self.wallet = RenewBatchTests.wallet
        self.books = books
        self.skew = skew
        self.apiLag = apiLag
        self.presenceLag = presenceLag
        self.script = script
        self.knobs = knobs
        self.rng = RBMRandom(seed: seed)
        self.maxKills = maxKills
    }

    // MARK: Apoio

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var device: Date { locked { now.addingTimeInterval(skew) } }
    var worldNow: Date { locked { now } }
    var allViolations: [RBMViolation] { locked { violations } }
    var traceText: String { locked { trace.joined(separator: "\n") } }
    var persisted: [LimitRenewal] { locked { list } }
    var killCount: Int { locked { kills } }

    private func stamp() -> String { "+\(Int(now.timeIntervalSince(start)))s" }
    private func note(_ text: String) { trace.append("\(stamp()) \(text)") }
    private var seen = Set<String>()
    private func violate(_ code: String, _ tag: String, _ text: String) {
        // O mesmo estado visto de novo no passo seguinte nao e outro aviso.
        let key = tag + "|" + (text.components(separatedBy: ": ").dropFirst().joined(separator: ": ").isEmpty ? text
            : text.components(separatedBy: ": ").dropFirst().joined(separator: ": "))
        guard seen.insert(key).inserted else { return }
        let violation = RBMViolation(code: code, tag: tag, text: text, at: stamp())
        violations.append(violation)
        trace.append("\(stamp()) !!! \(violation)")
    }
    func log(_ text: String) { locked { note(text) } }
    /// Um aviso de fora do mundo (o roteiro da tela), com o mesmo registro dos de dentro.
    func flag(_ code: String, _ tag: String, _ text: String) { locked { violate(code, tag, text) } }
    private static func short(_ id: String) -> String { id.count > 14 ? String(id.prefix(8)) + ".." + String(id.suffix(4)) : id }

    // MARK: Montagem do mundo

    func add(row: Row, orders olds: [Order]) {
        locked {
            rows[row.id] = row
            rowOrder.append(row.id)
            for order in olds {
                orders[order.id] = order
                rowOfOld[order.id] = row.id
            }
        }
    }

    func markPlanned(_ plan: RenewBatchPlan) {
        locked {
            for network in plan.networks {
                for create in network.creates {
                    if let row = rowOfOld[create.rowID.lowercased()] ?? rows[create.rowID.lowercased()]?.id { rows[row]?.planned = true }
                }
            }
            for skip in plan.skipped { rows[skip.rowID.lowercased()]?.skipped = skip.reason }
            note("plano: \(plan.networks.map { "\($0.chain.id): \($0.creates.count) novas, \($0.cowCancels.flatMap { $0 }.count) CoW e \($0.oneInchCancels.flatMap { $0 }.count) 1inch a cancelar" }.joined(separator: "; ")), fora: \(plan.skipped.map { "\($0.reason)" })")
        }
    }

    // MARK: O tempo

    func advance(_ seconds: TimeInterval) {
        locked {
            now = now.addingTimeInterval(seconds)
            settle()
        }
    }

    /// Aplica os eventos agendados ate agora, na ordem do tempo: as execucoes e as transacoes mineradas (nonce por nonce).
    private func settle() {
        while true {
            var best: (Date, Int?, String?)?
            for (index, fill) in fills.enumerated() where fill.at <= now {
                if best == nil || fill.at < best!.0 { best = (fill.at, index, nil) }
            }
            for (chainID, next) in minedNext {
                guard let tx = txs.values.first(where: { $0.chainID == chainID && $0.nonce == next && $0.mined == nil }), tx.mineAt <= now else { continue }
                let at = max(tx.mineAt, lastMined[chainID] ?? tx.mineAt)
                if best == nil || at < best!.0 { best = (at, nil, tx.id) }
            }
            guard let chosen = best else { return }
            let (at, fillIndex, txID) = chosen
            if let fillIndex {
                let fill = fills.remove(at: fillIndex)
                guard var order = orders[fill.orderID] else { continue }
                guard order.state == .open || (fill.ignoresCancel && order.state == .cancelled) else { continue }
                let part = fill.all ? order.amount : order.amount / 2
                order.extraSold = min(order.amount, order.extraSold + max(part, 1))
                if order.extraSold >= order.amount { order.state = .filled }
                orders[fill.orderID] = order
                trace.append("+\(Int(at.timeIntervalSince(start)))s execucao: \(Self.short(fill.orderID)) vendeu \(order.extraSold) (\(order.state))")
            } else if let txID, var tx = txs[txID] {
                tx.mined = at
                txs[txID] = tx
                minedNext[tx.chainID, default: Self.nonceBase] += 1
                lastMined[tx.chainID] = at
                trace.append("+\(Int(at.timeIntervalSince(start)))s minerou \(tx.id) nonce \(tx.nonce) \(tx.ok ? "ok" : "REVERTEU")")
                guard tx.ok else { continue }
                switch tx.kind {
                case .cancel(let hashes):
                    for hash in hashes {
                        guard var order = orders[hash], order.state == .open else { continue }
                        order.state = .cancelled
                        order.cancelledAt = at
                        order.cancelVia = tx.id
                        orders[hash] = order
                    }
                case .approval(let key):
                    approvalNeeded.remove(key)
                }
            }
        }
    }

    // MARK: Morte do app

    /// Um efeito externo aconteceu: o app pode morrer logo depois dele.
    private func effect(_ text: String) {
        effects += 1
        note("efeito \(effects): \(text)")
        // Pentest de 15/12/2026, N3: o app trava aqui (ate o passo seguinte da tela), ou trava e destrava.
        if script.lockAfterEffect.contains(effects) || (knobs.map { rng.chance($0.lockMidStep / 2) } ?? false) {
            epoch += 1
            sessionLocked = true
            note("*** o app trava aqui (depois do efeito \(effects)), epoca \(epoch)")
        } else if script.relockAfterEffect.contains(effects) || (knobs.map { rng.chance($0.lockMidStep / 2) } ?? false) {
            epoch += 1
            note("*** o app trava e destrava aqui (depois do efeito \(effects)), epoca \(epoch)")
        }
        guard kills < maxKills else { return }
        if script.killAfterEffect.contains(effects) || (knobs.map { rng.chance($0.killMidCall) } ?? false) {
            dead = true
            note("*** o app morre aqui (depois do efeito \(effects))")
        }
    }

    /// Pentest de 15/12/2026, N3: a epoca que o condutor le (nil travado).
    var sessionEpoch: Int? { locked { sessionLocked ? nil : epoch } }

    /// Pentest de 15/12/2026, N3: o envio de bytes assinados antes de uma trava.
    private func checkEpoch(_ ids: [String], _ what: String) {
        for id in ids {
            guard let at = signedEpoch[id] else { continue }
            if sessionLocked || at != epoch {
                violate("N3", "N3:enviou-depois-de-travar", "\(what) com a assinatura \(id) da epoca \(at), enviada na epoca \(epoch)\(sessionLocked ? " (travado)" : "")")
            }
        }
    }

    /// Pentest de 15/12/2026, N1: outra tela (o Editar ou o Renovar de uma linha so) tenta gravar a troca de uma ordem desta
    /// linha, pela regra do app (`LimitReplacements.addingSingle`). Gravada, ela segura a linha por dois passos da tela e sai
    /// (o dono desistiu antes de cancelar). Nunca pode gravar por cima de uma linha que o lote segura.
    private func trySingle(rowIndex: Int, sibling: Bool) {
        guard rowOrder.indices.contains(rowIndex), let row = rows[rowOrder[rowIndex]] else { return }
        let id: String? = sibling ? (row.oneOld ?? row.cowOld) : (row.cowOld ?? row.oneOld)
        guard let id, let order = orders[id] else { return }
        let other = id == row.cowOld ? row.oneOld : row.cowOld
        let chain: Chain = row.chainID == Chain.base.id ? .base : .ethereum
        // N2: pela 1inch, o id em maiusculas (a regra do lote nao olha a caixa).
        let shown = sibling ? "0x" + id.dropFirst(2).uppercased() : id
        let old = OpenOrder(id: shown, chain: chain, sellAssetID: "", buyAssetID: "", remainingSell: order.amount, minimumBuy: 0,
                            expiresAt: nil, sources: 1, cancellations: [.onchain], venue: order.book, siblingID: other)
        let record = LimitReplacements.record(walletID: wallet, chainID: row.chainID, sellAssetID: "x", buyAssetID: "y",
                                              amountIn: order.amount, minimumOut: 1, validFor: nil, venue: order.book, old: old,
                                              cancelTransaction: "0xuma-so-\(Self.short(id))", oneInchSlot: nil,
                                              now: now.addingTimeInterval(skew))
        let held = list.contains { record in
            guard let r = record.replacement, r.batch == true else { return false }
            return [r.oldOrderID, r.oneInchHash].compactMap { $0?.lowercased() }.contains { $0 == id || $0 == other }
        }
        do {
            list = try LimitReplacements.addingSingle(record, old: old, to: list, ownSavedAt: nil) { _ in }
            singleSaved += 1
            singles[record.orderID] = 2
            note("outra tela gravou a troca de uma ordem so: \(Self.short(id)) da linha \(Self.short(row.id))")
            if held { violate("N1", "N1:sobrescreveu", "a troca de uma ordem so gravou \(Self.short(id)) com a linha \(Self.short(row.id)) no lote") }
        } catch {
            singleRefused += 1
            note("outra tela: a troca de \(Self.short(id)) recusada (\(held ? "linha no lote" : "outra troca"))")
        }
    }

    /// Pentest de 15/12/2026, N1: a linha tem um registro de uma ordem so vivo (de outra tela).
    private func singleHolds(_ id: String) -> Bool {
        guard let rowID = rowOfOld[id.lowercased()], let row = rows[rowID] else { return false }
        let ids = Set([row.cowOld, row.oneOld].compactMap { $0 })
        return list.contains { record in
            guard let r = record.replacement, r.batch != true, singles[record.orderID] != nil else { return false }
            return [r.oldOrderID, r.oneInchHash].compactMap { $0?.lowercased() }.contains(where: ids.contains)
        }
    }

    private func checkSingles(_ label: String) {
        for record in list where singles[record.orderID] != nil {
            guard let r = record.replacement, let rowID = rowOfOld[r.oldOrderID.lowercased()], let row = rows[rowID] else { continue }
            let ids = Set([row.cowOld, row.oneOld].compactMap { $0 })
            let batch = list.contains { other in
                guard let o = other.replacement, o.batch == true else { return false }
                return [o.oldOrderID, o.oneInchHash].compactMap { $0?.lowercased() }.contains(where: ids.contains)
            }
            if batch { violate("N1", "N1:dois-registros", "\(label): a linha \(Self.short(row.id)) com a troca do lote e a de uma ordem so ao mesmo tempo") }
        }
    }

    /// Tira as trocas de uma ordem so que ainda estao na lista (o fim do roteiro).
    func dropSingles() { locked { list.removeAll { singles[$0.orderID] != nil }; singles = [:] } }

    /// Entre dois passos da tela: o app morreu no meio do passo, ou morre agora.
    func boundary(_ label: String) throws {
        let killed: Bool = locked {
            checkState(label)
            checkSingles(label)
            // Pentest de 15/12/2026, N3: o passo seguinte da tela ja e com o app destravado.
            if sessionLocked {
                sessionLocked = false
                note("destravou (\(label))")
            }
            // Pentest de 15/12/2026, N1: a troca de uma ordem so de outra tela sai depois de dois passos; outra pode entrar.
            for key in Array(singles.keys) {
                singles[key]! -= 1
                if singles[key]! <= 0 {
                    singles[key] = nil
                    list.removeAll { $0.orderID == key }
                    note("outra tela desistiu da troca \(Self.short(key))")
                }
            }
            boundaries += 1
            if let pick = script.singleAtBoundary[boundaries] {
                trySingle(rowIndex: pick.row, sibling: pick.sibling)
            } else if let knobs, rng.chance(knobs.singleFlow), !rowOrder.isEmpty {
                trySingle(rowIndex: rng.int(rowOrder.count), sibling: rng.chance(0.5))
            }
            if dead {
                dead = false
                kills += 1
                return true
            }
            if kills < maxKills, let knobs, rng.chance(knobs.killAtBoundary) {
                kills += 1
                note("*** o app morre entre passos (\(label))")
                return true
            }
            return false
        }
        if killed { throw RBMKilled() }
    }

    // MARK: Gravacao (a lista cifrada do app)

    /// As antigas tiradas sem a nova, com o motivo que a gravacao recebeu.
    var droppedNotes: [String: String] = [:]

    func write(_ transform: ([LimitRenewal]) -> [LimitRenewal]) throws {
        try locked {
            writes += 1
            if dead { throw SendEngineError.message("morto") }
            if sessionLocked { throw SendEngineError.message("travado") }
            if script.failWrites.contains(writes) || (knobs.map { rng.chance($0.writeFail) } ?? false) {
                note("gravacao \(writes): FALHOU")
                throw SendEngineError.message("travado")
            }
            let before = list
            list = transform(list)
            checkSingles("gravacao \(writes)")
            let beforeKeys = Set(before.map(\.orderID)), afterKeys = Set(list.map(\.orderID))
            for removed in beforeKeys.subtracting(afterKeys) {
                let old = String(removed.dropFirst(LimitRenewal.replacementPrefix.count)).lowercased()
                let created = orders.values.contains { !$0.isOld && $0.rowID == rowOfOld[old] && $0.postedAt != nil }
                if !created { removedWithoutCreate.append(old) }
                // Auditoria final: o motivo da retirada chega a gravacao (`RenewDropNotes`), na mesma tarefa.
                if !created, let note = RenewDropNotes.current[old] { droppedNotes[old] = note }
            }
            effect("gravacao \(writes): \(before.count) -> \(list.count) registros \(summary(list))")
        }
    }

    private func summary(_ records: [LimitRenewal]) -> String {
        records.compactMap(\.replacement).map { r in
            var flags: [String] = []
            if r.cowOffchainBatch == true { flags.append(r.cowCancelOffchainAt == nil ? "marca" : "hora") }
            if r.oneInchCancelTx != nil { flags.append("tx1inch") }
            if let ids = r.attemptedOrderIDs, !ids.isEmpty { flags.append("tentou\(ids.count)") }
            return "\(Self.short(r.oldOrderID))[\(flags.joined(separator: ","))]"
        }.joined(separator: " ")
    }

    // MARK: Assinatura, nonces

    func sign(_ plan: SigningPlan) -> RenewSignResult {
        locked {
            if dead { return .cancelled }
            if sessionLocked { return .failed("travado") }
            var answer = RBMSign.signed
            if !script.sign.isEmpty { answer = script.sign.removeFirst() } else if let knobs {
                if rng.chance(knobs.signCancel) { answer = .cancelled } else if rng.chance(knobs.signFail) { answer = .failed }
            }
            note("assinar \(plan.review.kind) com \(plan.transactions.count) partes: \(answer)")
            switch answer {
            case .cancelled: return .cancelled
            case .failed: return .failed("assinador falhou")
            case .signed:
                return .signed(plan.transactions.map { _ in
                    signCounter += 1
                    signedEpoch["0xs\(signCounter)"] = epoch
                    return SignedTransaction(chainID: plan.chain.id, raw: [1], encoded: "", id: "0xs\(signCounter)")
                })
            }
        }
    }

    func recordNonces(_ plan: SigningPlan, _ signed: [SignedTransaction]) throws {
        try locked {
            nonceRecords += 1
            if dead { throw SendEngineError.message("morto") }
            if sessionLocked { throw SendEngineError.message("travado") }
            if script.failNonces.contains(nonceRecords) || (knobs.map { rng.chance($0.nonceFail) } ?? false) {
                note("anotar nonces \(nonceRecords): FALHOU")
                throw SendEngineError.message("fila travada")
            }
            var noted: [UInt64] = []
            for (transaction, item) in zip(plan.transactions, signed) {
                guard let evm = transaction as? EVMTransaction else { continue }
                queue.append(QueueEntry(chainID: plan.chain.id, nonce: evm.nonce, hash: item.id, at: now))
                noted.append(evm.nonce)
            }
            effect("anotar nonces \(nonceRecords): \(noted)")
        }
    }

    /// Pentest de 15/12/2026, N4: as transacoes assinadas que nunca sairam deixam a fila.
    func releaseNonces(_ signed: [SignedTransaction]) {
        locked {
            let ids = Set(signed.map(\.id))
            let before = queue.count
            queue.removeAll { ids.contains($0.hash) && txs[$0.hash] == nil }
            if queue.count != before { note("fila de nonces: \(before - queue.count) nunca transmitidas sairam") }
        }
    }

    /// A fila local de nonces do app, com a poda documentada: sai a minerada; a que a rede nao conhece depois do prazo de
    /// propagacao sai junto com toda a fila acima dela.
    func nonceQueue(_ chainID: String) -> PendingNonceQueue? {
        locked {
            let mined = minedNext[chainID, default: Self.nonceBase]
            queue.removeAll { $0.chainID == chainID && $0.nonce < mined }
            if let lost = queue.filter({ $0.chainID == chainID && txs[$0.hash] == nil && now.timeIntervalSince($0.at) > Self.propagation })
                .map(\.nonce).min() {
                queue.removeAll { $0.chainID == chainID && $0.nonce >= lost }
            }
            return PendingNonceQueue.trailingRun(queue.filter { $0.chainID == chainID }.map { ($0.nonce, $0.hash) })
        }
    }

    /// A fila tem uma transacao que a rede ainda nao viu: a conta inteira trava (o plano seguinte e recusado).
    private func queueLocked(_ chainID: String, _ queue: PendingNonceQueue?) -> Bool {
        guard let queue else { return false }
        return queue.pendingHashes.contains { hash in
            self.queue.contains { $0.chainID == chainID && $0.hash == hash } && txs[hash] == nil
        }
    }

    /// O nonce "pendente" que o RPC devolve: o minerado mais os que estao no mempool, seguidos.
    private func pendingNonce(_ chainID: String) -> UInt64 {
        var next = minedNext[chainID, default: Self.nonceBase]
        while txs.values.contains(where: { $0.chainID == chainID && $0.nonce == next }) { next += 1 }
        return next
    }

    /// A transmissao de uma transacao: confere o buraco de nonce (6) antes de entrar no mempool.
    private func broadcast(_ id: String, chainID: String, nonce: UInt64, kind: TxKind, mine: RBMMine) {
        if minedNext[chainID] == nil { minedNext[chainID] = Self.nonceBase }
        let mined = minedNext[chainID]!
        if nonce < mined {
            violate("6", "6:nonce-gasto", "transacao \(id) com o nonce \(nonce), ja gasto (minerado ate \(mined - 1))")
        } else if nonce > mined, !txs.values.contains(where: { $0.chainID == chainID && $0.nonce == nonce - 1 }) {
            violate("6", "6:buraco", "transacao \(id) transmitida com o nonce \(nonce), e o nonce \(nonce - 1) nao esta no mempool nem minerado")
        }
        if txs.values.contains(where: { $0.chainID == chainID && $0.nonce == nonce }) {
            violate("6", "6:nonce-repetido", "transacao \(id) com o nonce \(nonce) de outra transacao viva")
        }
        let (delay, ok): (TimeInterval, Bool) = {
            switch mine { case .confirm(let d): return (d, true); case .revert(let d): return (d, false) }
        }()
        txs[id] = Tx(id: id, chainID: chainID, nonce: nonce, kind: kind, mineAt: now.addingTimeInterval(delay), ok: ok)
        settle()
    }

    private func nextMine() -> RBMMine {
        if !script.mine.isEmpty { return script.mine.removeFirst() }
        if let knobs {
            if rng.chance(knobs.mineRevert) { return .revert(rng.chance(knobs.mineSlow) ? TimeInterval(rng.range(400...4_000)) : 12) }
            if rng.chance(knobs.mineSlow) { return .confirm(TimeInterval(rng.range(400...4_000))) }
        }
        return .confirm(12)
    }

    // MARK: Os livros e a cadeia, vistos pela rede falsa

    func registerPlan(_ plan: SigningPlan, _ info: PlanInfo) { locked { plans[plan.id] = info } }
    func planInfo(_ id: UUID) -> PlanInfo? { locked { plans[id] } }

    func makePlan(_ chain: Chain, _ kind: PlanReview.Kind, _ transactions: [any SignableTransaction], ack: String? = nil) -> SigningPlan {
        SigningPlan(walletID: wallet, chain: chain, review: PlanReview(kind: kind, title: "", lines: [], acknowledgement: ack),
                    transactions: transactions, createdAt: device)
    }

    func oneInchCancelNonce(_ chainID: String, queue: PendingNonceQueue?) throws -> UInt64 {
        try locked {
            if dead { throw SendEngineError.message("morto") }
            if queueLocked(chainID, queue) { throw SendEngineError.message("fila de nonces travada") }
            return queue?.nextNonce ?? pendingNonce(chainID)
        }
    }

    /// O cancelamento da 1inch transmitido (`TradeEngine.submit`).
    func submitOneInchCancel(chainID: String, hashes: [String], nonce: UInt64, txID: String) throws -> TradeSubmission {
        try locked {
            if dead { throw TradeRefusedForSure(reason: "morto") }
            checkEpoch([txID], "cancelamento da 1inch")
            // 5: o registro de cada ordem, com ESTA transacao, gravado antes.
            for hash in hashes {
                let saved = list.contains { record in
                    guard let r = record.replacement else { return false }
                    let own = (r.oldVenue == .oneInch ? r.oldOrderID : r.oneInchHash)?.lowercased()
                    return own == hash && r.oneInchCancelTx == txID
                }
                if !saved { violate("5", "5:1inch-sem-registro", "cancelamento \(txID) da 1inch transmitido sem o registro gravado de \(Self.short(hash))") }
                // N4: a marca de transmitido gravada antes.
                let unmarked = list.contains { record in
                    guard let r = record.replacement, r.oneInchCancelTx == txID else { return false }
                    return (r.oldVenue == .oneInch ? r.oldOrderID : r.oneInchHash)?.lowercased() == hash && r.cancelBroadcast == false
                }
                if unmarked { violate("N4", "N4:transmitiu-sem-marca", "cancelamento \(txID) da 1inch transmitido com \(Self.short(hash)) ainda marcada como nunca transmitida") }
                if singleHolds(hash) { violate("N1", "N1:dois-donos", "o lote cancelou \(Self.short(hash)), que uma troca de uma ordem so segura") }
                if let row = rowOfOld[hash], !RBMBooks.of(books).contains(.oneInch) {
                    violate("4", "4:cancelou-fora-de-V", "a antiga da 1inch da linha \(Self.short(row)) cancelada com V = \(RBMBooks.name(books))")
                }
            }
            var answer = RBMBroadcast.ok
            if !script.broadcast.isEmpty { answer = script.broadcast.removeFirst() } else if let knobs {
                if rng.chance(knobs.broadcastRefused) { answer = .refused }
                else if rng.chance(knobs.broadcastUncertainApplied) { answer = .uncertainApplied }
                else if rng.chance(knobs.broadcastUncertainLost) { answer = .uncertainLost }
            }
            let applied = answer == .ok || answer == .uncertainApplied
            if applied {
                let mine = nextMine()
                broadcast(txID, chainID: chainID, nonce: nonce, kind: .cancel(hashes), mine: mine)
                for hash in hashes where script.fillBeforeMine.contains(hash) || (knobs.map { rng.chance($0.oneInchFillBeforeMine) } ?? false) {
                    fills.append(Fill(at: now.addingTimeInterval(1), orderID: hash, ignoresCancel: false, all: true))
                }
            }
            effect("1inch: cancelamento \(txID) nonce \(nonce) com \(hashes.count) ordens -> \(answer)")
            switch answer {
            case .ok: return TradeSubmission(ids: [txID])
            case .refused: throw TradeRefusedForSure(reason: "a rede recusou")
            case .uncertainApplied, .uncertainLost: throw SendEngineError.message("sem resposta do no")
            }
        }
    }

    func submitCoWCancel(uids: [String], signed: [String] = []) -> CoWOffchainCancelOutcome {
        locked {
            if dead { return .refused("") }
            checkEpoch(signed, "cancelamento fora da cadeia")
            for uid in uids {
                if singleHolds(uid) { violate("N1", "N1:dois-donos", "o lote cancelou \(Self.short(uid)), que uma troca de uma ordem so segura") }
                let saved = list.contains { $0.replacement?.oldOrderID.lowercased() == uid && $0.replacement?.cowOffchainBatch == true }
                if !saved { violate("5", "5:cow-sem-registro", "cancelamento fora da cadeia enviado sem o registro gravado de \(Self.short(uid))") }
                if !RBMBooks.of(books).contains(.cow) {
                    violate("4", "4:cancelou-fora-de-V", "a antiga da CoW \(Self.short(uid)) cancelada com V = \(RBMBooks.name(books))")
                }
            }
            var answer = RBMCoWCancel.accepted
            if !script.cowCancel.isEmpty { answer = script.cowCancel.removeFirst() } else if let knobs {
                if rng.chance(knobs.cowRefused) { answer = .refused }
                else if rng.chance(knobs.cowUncertainApplied) { answer = .uncertainApplied }
                else if rng.chance(knobs.cowUncertainLost) { answer = .uncertainLost }
            }
            if answer == .accepted || answer == .uncertainApplied {
                for uid in uids {
                    guard var order = orders[uid] else { continue }
                    if order.state == .open, script.earlyFill.contains(uid) || (knobs.map { rng.chance($0.cowEarlyFill) } ?? false) {
                        order.extraSold = max(order.amount / 3, 1)
                        note("execucao antes do cancelamento: \(Self.short(uid)) vendeu \(order.extraSold)")
                    }
                    if order.state == .open {
                        order.state = .cancelled
                        order.cancelledAt = now
                        order.cancelVia = "fora"
                        order.acceptedAt = now
                        if script.lateFill.contains(uid) || (knobs.map { rng.chance($0.cowLateFill) } ?? false) {
                            fills.append(Fill(at: now.addingTimeInterval(TimeInterval(rng.range(5...290))), orderID: uid, ignoresCancel: true,
                                              all: false))
                        }
                    }
                    orders[uid] = order
                }
            }
            effect("CoW: cancelamento fora da cadeia de \(uids.count) -> \(answer)")
            let accepted = CancellationWait.offchainAcceptedAt(device: now.addingTimeInterval(skew), chain: now)
            switch answer {
            case .accepted:
                // O motor le a hora da rede logo depois do aceite; calada, nenhuma hora (correcao E de 14/12/2026).
                if script.chainTimeSilent > 0 { script.chainTimeSilent -= 1; return .acceptedWithoutTime(uids) }
                if let knobs, rng.chance(knobs.chainTimeSilent) { return .acceptedWithoutTime(uids) }
                return .accepted(uids.compactMap { uid in Hex.decode(uid).map { CoWCancelReference(offchainUID: $0, acceptedAt: accepted) } })
            case .refused: return .refused("")
            case .uncertainApplied, .uncertainLost: return .uncertain("sem resposta")
            }
        }
    }

    func transactionStatus(_ id: String) -> TransferStatus? {
        locked {
            if dead { return nil }
            settle()
            guard let tx = txs[id] else { return nil }
            guard tx.mined != nil else { return .pending }
            return tx.ok ? .confirmed(detail: nil) : .failed(reason: "revert")
        }
    }

    func cowOrderState(_ uid: String) -> OrderProgress.State? {
        locked {
            if dead { return nil }
            if script.apiSilent > 0 { script.apiSilent -= 1; return nil }
            if let knobs, rng.chance(knobs.apiSilent) { return nil }
            guard let order = orders[uid.lowercased()] else { return nil }
            switch order.state {
            case .open: return .open
            case .filled: return .filled
            case .cancelled:
                if order.cancelVia == "fora", let at = order.acceptedAt, now < at.addingTimeInterval(apiLag) { return .open }
                return .cancelled
            }
        }
    }

    func chainTime() -> Date? {
        locked {
            if dead { return nil }
            if script.chainTimeSilent > 0 { script.chainTimeSilent -= 1; return nil }
            if let knobs, rng.chance(knobs.chainTimeSilent) { return nil }
            return now
        }
    }

    /// A prova honesta: so "pronta" com a verdade do mundo (antiga cancelada, sem executar alem do mostrado, janela fechada,
    /// a transacao da 1inch minerada e definitiva), e com o que o registro guarda (a transacao, a hora do aceite + 5 min).
    /// A regra de tempo do app (as 24 h de vida do registro) pelo relogio que o condutor passa, como a de verdade. Sem
    /// veredito antes disso, espera (build 27, 17/12/2026: a desistencia de 3 h saiu).
    func replacementState(_ record: LimitRenewal, now device: Date) -> LimitReplacementState {
        locked {
            settle()
            guard let r = record.replacement else { return .gone(CancellationWait.replacementUnproven) }
            // Bug hunt H3: so o que ainda espera sai nas 24 h (a pronta fica pronta).
            let expired = device.timeIntervalSince(r.savedAt) > CancellationWait.replacementReadyLifetime
            let wait: LimitReplacementState = expired ? .gone(CancellationWait.replacementExpired) : .waiting
            if dead { return wait }
            if let hash = (r.oldVenue == .oneInch ? r.oldOrderID : r.oneInchHash)?.lowercased() {
                guard let txID = r.oneInchCancelTx else { return wait }
                guard let tx = txs[txID] else { return wait }
                guard tx.mined != nil else { return wait }
                guard tx.ok else { return .gone(CancellationWait.replacementCancelFailed) }
                guard let old = orders[hash] else { return wait }
                if old.extraSold > 0 || old.state == .filled { return .gone(EVMTradeEngine.oneInchFilledBeforeCancel) }
                guard old.state == .cancelled, let at = old.cancelledAt, now >= at.addingTimeInterval(Self.oneInchFinality) else { return wait }
            }
            if r.oldVenue != .oneInch {
                guard let old = orders[r.oldOrderID.lowercased()] else { return wait }
                if old.extraSold > 0 { return .gone(EVMTradeEngine.cowExecutedBeforeCancel) }
                if old.state == .filled { return .gone(EVMTradeEngine.cowExecutedBeforeCancel) }
                guard r.cowCancelTx == nil, let stampAt = r.cowCancelOffchainAt else { return wait }
                guard old.state == .cancelled, let accepted = old.acceptedAt else { return wait }
                guard now >= stampAt.addingTimeInterval(Self.settleWindow), now >= accepted.addingTimeInterval(Self.settleWindow) else { return wait }
            }
            return .ready
        }
    }

    func presence(_ ids: [String]) -> OrderPresence {
        locked {
            if dead { return .unknown }
            if script.presenceUnknown > 0 { script.presenceUnknown -= 1; return .unknown }
            if let knobs, rng.chance(knobs.presenceUnknown) { return .unknown }
            let found = ids.contains { id in
                guard let order = orders[id.lowercased()], !order.isOld, let posted = order.postedAt else { return false }
                return now >= posted.addingTimeInterval(presenceLag)
            }
            if !found {
                for id in ids {
                    if let order = orders[id.lowercased()], !order.isOld, order.postedAt != nil { lagMisses.insert(order.rowID) }
                }
            }
            note("presenca de \(ids.map(Self.short)): \(found ? "existe" : "nao existe")")
            return found ? .exists : .absent
        }
    }

    /// Quantas ordens novas abertas ha neste livro.
    func openNews(book: LimitOrderVenue) -> Int { locked { orders.values.filter { !$0.isOld && $0.book == book && $0.state == .open }.count } }
    func rowID(ofOld id: String) -> String? { locked { rowOfOld[id.lowercased()] ?? (rows[id.lowercased()] != nil ? id.lowercased() : nil) } }

    func isOpen(_ id: String) -> Bool { locked { orders[id.lowercased()]?.state == .open } }

    func needsApproval(_ chainID: String, _ book: LimitOrderVenue) -> Bool {
        locked { approvalNeeded.contains("\(chainID)|\(RBMBooks.name(book))") }
    }

    func createNonceBase(_ chainID: String, queue: PendingNonceQueue?) -> (UInt64, Bool) {
        locked { (queue?.nextNonce ?? pendingNonce(chainID), queueLocked(chainID, queue)) }
    }

    func newSlotHash() -> (String, UInt64) {
        locked {
            slotCounter += 1
            return (Hex.encode(Hash.sha256(Array("1inch-nova-\(slotCounter)".utf8)), prefix: true).lowercased(), slotCounter)
        }
    }

    /// O envio de uma ordem nova (`TradeEngine.submit`): as invariantes 2, 3, 4 e 5 na hora do envio.
    func submitCreate(planID: UUID, signed: [SignedTransaction], plan: SigningPlan, sessionChecked: Bool = false) throws -> TradeSubmission {
        try locked {
            if dead { throw TradeRefusedForSure(reason: "morto") }
            guard case .create(let chainID, let create, let cowUID, let oneHash, let approvals)? = plans[planID] else {
                throw TradeRefusedForSure(reason: "plano desconhecido")
            }
            let newIDs = [cowUID, oneHash].compactMap { $0 }
            let rowID = rowOfOld[create.rowID.lowercased()] ?? create.rowID.lowercased()
            if sessionChecked, sessionLocked || signed.contains(where: { signedEpoch[$0.id].map { $0 != epoch } ?? false }) {
                effect("ordem nova da linha \(Self.short(rowID)): o motor viu a trava antes do livro, nada saiu")
                throw TradeRefusedForSure(reason: "travou", sessionChanged: true)
            }
            checkEpoch(signed.map(\.id), "ordem nova da linha \(Self.short(rowID))")
            if singleHolds(create.rowID) { violate("N1", "N1:dois-donos", "o lote criou a ordem nova da linha \(Self.short(rowID)), que uma troca de uma ordem so segura") }
            let olds = [create.replacesCoW, create.replacesOneInch].compactMap { $0?.lowercased() }
            // 5: os ids tentados no registro, gravados antes.
            if !olds.isEmpty {
                let key = create.rowID.lowercased()
                let saved = list.contains { record in
                    guard let r = record.replacement, r.oldOrderID.lowercased() == key else { return false }
                    return Set(newIDs).isSubset(of: Set((r.attemptedOrderIDs ?? []).map { $0.lowercased() }))
                }
                if !saved { violate("5", "5:nova-sem-tentativa", "ordem nova da linha \(Self.short(rowID)) enviada sem os ids tentados gravados no registro de \(Self.short(key))") }
            }
            // 2: a antiga cancelada de verdade, sem executar, janela fechada.
            for old in olds {
                guard let order = orders[old] else { continue }
                var problem: String?
                if order.state == .open { problem = "a antiga ainda esta ABERTA" }
                else if order.extraSold > 0 || order.state == .filled { problem = "a antiga executou \(order.extraSold) alem do mostrado" }
                else if order.cancelVia == "fora", let at = order.acceptedAt, now < at.addingTimeInterval(Self.settleWindow) {
                    problem = "a janela de liquidacao do cancelamento fora da cadeia ainda nao fechou"
                }
                if let problem { violate("2", "2:sem-prova", "ordem nova da linha \(Self.short(rowID)) enviada com \(Self.short(old)): \(problem)") }
            }
            // 3: a antiga da CoW cancelada fora da cadeia so vira ordem que vai a CoW.
            if create.venue == .oneInch, let row = rows[rowID], let cowOld = row.cowOld, orders[cowOld]?.cancelVia == "fora" {
                violate("3", "3:fora-da-cadeia-para-1inch", "a antiga da CoW \(Self.short(cowOld)) cancelada fora da cadeia trocada por ordem so na 1inch")
            }
            // 4: so livros de V.
            if !Set(RBMBooks.of(create.venue)).isSubset(of: Set(RBMBooks.of(books))) {
                violate("4", "4:criou-fora-de-V", "ordem nova \(RBMBooks.name(create.venue)) da linha \(Self.short(rowID)) com V = \(RBMBooks.name(books))")
            }
            // A CoW nunca aceita um UID que ja conhece (a antiga, aberta ou cancelada): a recusa certa (pentest de 15/12/2026, A3).
            if let cowUID, orders[cowUID]?.isOld == true {
                effect("ordem nova da linha \(Self.short(rowID)) com o UID da antiga \(Self.short(cowUID)) -> recusada pela CoW")
                throw TradeRefusedForSure(reason: "a CoW ja tem esta ordem")
            }
            var answer = RBMCreate.sent
            if let left = rateLeft[planID] {
                answer = left > 0 ? .rateLimited(left) : .sent
            } else if var forced = script.create[create.rowID.lowercased()], !forced.isEmpty {
                answer = forced.removeFirst()
                script.create[create.rowID.lowercased()] = forced
            } else if !script.createSeq.isEmpty {
                answer = script.createSeq.removeFirst()
            } else if let knobs {
                if rng.chance(knobs.createRefused) { answer = .refused }
                else if rng.chance(knobs.createRateLimited) { answer = .rateLimited(rng.range(1...5)) }
                else if rng.chance(knobs.createUncertainPosted) { answer = .uncertainPosted }
                else if rng.chance(knobs.createUncertainLost) { answer = .uncertainLost }
            }
            if case .rateLimited(let times) = answer { rateLeft[planID] = times - 1 }
            let posts = answer == .sent || answer == .uncertainPosted
            if posts {
                // A autorizacao vai antes da ordem.
                var next = 0
                for (position, transaction) in plan.transactions.enumerated() {
                    guard let evm = transaction as? EVMTransaction, position < signed.count, next < approvals.count else { continue }
                    broadcast(signed[position].id, chainID: chainID, nonce: evm.nonce, kind: .approval(approvals[next]), mine: .confirm(12))
                    next += 1
                }
                for (id, book) in [(cowUID, LimitOrderVenue.cow), (oneHash, .oneInch)] {
                    guard let id, orders[id] == nil else { continue }
                    orders[id] = Order(id: id, chainID: chainID, book: book, rowID: rowID, isOld: false, amount: create.amountIn,
                                       postedAt: now, plan: planID.uuidString)
                }
            }
            effect("ordem nova \(RBMBooks.name(create.venue)) da linha \(Self.short(rowID)) ids \(newIDs.map(Self.short)) -> \(answer)")
            switch answer {
            case .sent: return TradeSubmission(ids: newIDs)
            case .refused: throw TradeRefusedForSure(reason: "o livro recusou")
            case .rateLimited: throw TradeRefusedForSure(reason: "pressa", rateLimited: true)
            case .uncertainPosted, .uncertainLost:
                let order = OpenOrder(id: newIDs.first ?? "", chain: plan.chain, sellAssetID: create.sell.id, buyAssetID: create.buy.id,
                                      remainingSell: create.amountIn, minimumBuy: create.minimumOut, expiresAt: nil, sources: 0,
                                      cancellations: [.onchain])
                throw TradeSubmissionUncertain(detail: "sem resposta", notes: [], signedOrder: order)
            }
        }
    }

    // MARK: Invariantes de estado (depois de cada passo)

    func checkState(_ label: String) {
        settle()
        let mine = Set(RBMBooks.of(books))
        for row in rows.values {
            for book in [LimitOrderVenue.cow, .oneInch] {
                let news = orders.values.filter { !$0.isOld && $0.rowID == row.id && $0.book == book && $0.state == .open }
                let oldID = book == .cow ? row.cowOld : row.oneOld
                let oldOpen = oldID.map { orders[$0]?.state == .open } ?? false
                if news.count > 1 {
                    violate("1", lagMisses.contains(row.id) ? "1:duas-novas(presenca-atrasada)" : "1:duas-novas", "\(label): linha \(Self.short(row.id)) com \(news.count) ordens novas vivas na \(RBMBooks.name(book)): \(news.map { Self.short($0.id) })")
                }
                if !news.isEmpty, oldOpen {
                    violate("1", "1:antiga-e-nova", "\(label): linha \(Self.short(row.id)) com a antiga ABERTA e uma nova na \(RBMBooks.name(book))")
                }
                if !mine.contains(book) {
                    if !news.isEmpty { violate("4", "4:criou-fora-de-V", "\(label): nova na \(RBMBooks.name(book)) fora de V") }
                    if let oldID, let old = orders[oldID], old.cancelVia != nil {
                        violate("4", "4:cancelou-fora-de-V", "\(label): antiga \(Self.short(oldID)) cancelada na \(RBMBooks.name(book)) fora de V")
                    }
                }
            }
        }
        // 8: a soma viva por rede e livro nunca passa do que as linhas daquele livro vendem.
        for chainID in Set(rows.values.map(\.chainID)) {
            for book in [LimitOrderVenue.cow, .oneInch] {
                let rowsHere = rows.values.filter { $0.chainID == chainID }
                let allowed = rowsHere.reduce(BigUInt()) { sum, row in
                    let hasOld = (book == .cow ? row.cowOld : row.oneOld) != nil
                    return sum + ((hasOld || (row.planned && mine.contains(book))) ? row.amount : 0)
                }
                let live = orders.values.filter { $0.chainID == chainID && $0.book == book && $0.state == .open }
                    .reduce(BigUInt()) { $0 + ($1.amount - min($1.extraSold, $1.amount)) }
                if live > allowed {
                    violate("8", "8:exposicao", "\(label): \(chainID)/\(RBMBooks.name(book)) com \(live) vivo, as linhas vendem \(allowed)")
                }
            }
        }
        // 2b: a hora do aceite gravada nunca antes do aceite de verdade.
        for record in list {
            guard let r = record.replacement, let stampAt = r.cowCancelOffchainAt else { continue }
            guard let accepted = orders[r.oldOrderID.lowercased()]?.acceptedAt else {
                violate("2b", "2b:hora-sem-aceite", "\(label): hora do aceite gravada para \(Self.short(r.oldOrderID)) sem cancelamento aceito de verdade")
                continue
            }
            if stampAt < accepted.addingTimeInterval(-1) {
                violate("2b", "2b:hora-antes-do-aceite", "\(label): hora gravada \(Int(stampAt.timeIntervalSince(accepted)))s antes do aceite de \(Self.short(r.oldOrderID))")
            }
        }
    }

    // MARK: Conferencia do fim

    /// `claims`: os avisos do condutor que dizem "a ordem continua como estava" (id da antiga, texto).
    static func noticeKey(_ text: String?) -> String {
        switch text {
        case RenewBatchDriver.cowRefused?: return "cow-recusou"
        case RenewBatchDriver.cancelRefused?: return "1inch-falhou"
        case RenewBatchDriver.cowStillOpenNotice?: return "cow-aberta"
        case RenewBatchDriver.oldEnded?: return "terminou"
        case RenewBatchDriver.pairCancelFailed?: return "par-1inch-falhou"
        case RenewBatchDriver.cancelNotSent?: return "nao-enviado"
        case RenewBatchDriver.pairCancelNotSent?: return "par-nao-enviado"
        case RenewBatchDriver.pairCoWEnded?: return "par-cow-terminou"
        case RenewBatchDriver.markerUnproven?: return "marca-sem-prova"
        case RenewBatchDriver.lockedNotSent?: return "travou"
        case RenewBatchDriver.pairLockedNotSent?: return "par-travou"
        case CancellationWait.neverBroadcastNotice?: return "nunca-transmitido"
        case CancellationWait.pairNeverBroadcastNotice?: return "par-nunca-transmitido"
        case CancellationWait.replacementCancelFailed?: return "cancel-falhou"
        case CancellationWait.replacementUnproven?: return "sem-prova"
        case CancellationWait.replacementExpired?: return "24h"
        case nil: return "sem-aviso"
        default: return "outro"
        }
    }

    /// `notices`: todos os avisos de saida do condutor (id da antiga, texto). `excused`: as linhas cuja nova o dono recusou
    /// assinar, ou cujo registro venceu nas 24 h (a perda ali e escolha do dono ou regra do produto).
    /// `cowClaims` (correcao C de 14/12/2026): os UIDs da CoW cujo aviso diz "a da CoW continua" (`RenewBatchDriver.keptCoW`).
    func finalCheck(claims: [(String, String)], cowClaims: [String] = [], notices: [(String, String)] = [], excused: Set<String> = [],
                    strict: Bool) {
        locked {
            settle()
            checkState("fim")
            let pending = LimitReplacements.pending(list, wallet: wallet)
            if !pending.isEmpty {
                violate("7a", "7a:registro-preso", "registros presos depois de \(Int(now.timeIntervalSince(start)) / 3600) h: \(pending.compactMap { $0.replacement.map { Self.short($0.oldOrderID) } })")
            }
            let mine = RBMBooks.of(books)
            for (old, text) in claims {
                guard let rowID = rowOfOld[old.lowercased()], let row = rows[rowID] else { continue }
                for book in mine {
                    guard let oldID = book == .cow ? row.cowOld : row.oneOld, let order = orders[oldID] else { continue }
                    let replaced = orders.values.contains { !$0.isOld && $0.rowID == row.id && $0.book == book && $0.state == .open }
                    if order.state == .cancelled, order.cancelVia != nil, order.extraSold == 0, !replaced {
                        violate("7b", "7b:aviso-intacta-mas-cancelada",
                                "o aviso de \(Self.short(old)) diz \"\(text.prefix(60))...\", mas a antiga da \(RBMBooks.name(book)) \(Self.short(oldID)) foi cancelada e nada a substituiu")
                    }
                }
            }
            for uid in cowClaims {
                guard let rowID = rowOfOld[uid.lowercased()], let row = rows[rowID], let oldID = row.cowOld, let order = orders[oldID] else { continue }
                let replaced = orders.values.contains { !$0.isOld && $0.rowID == row.id && $0.book == .cow && $0.state == .open }
                if order.state == .cancelled, order.cancelVia != nil, order.extraSold == 0, !replaced {
                    violate("7b", "7b:aviso-intacta-mas-cancelada",
                            "o aviso de \(Self.short(uid)) diz que a da CoW continua, mas ela foi cancelada e nada a substituiu")
                }
            }
            // 7c: a antiga de um livro de V cancelada pelo lote, sem executar, e nada no lugar (a ordem sumiu do livro).
            for row in rows.values where row.planned && row.skipped == nil && !excused.contains(row.id) {
                // A antiga que executou (em parte que seja) antes do cancelamento: a regra e nao criar nada no lugar.
                let executed = [row.cowOld, row.oneOld].compactMap { $0 }.contains { orders[$0].map { $0.extraSold > 0 || $0.state == .filled } ?? false }
                if executed { continue }
                for book in mine {
                    guard let oldID = book == .cow ? row.cowOld : row.oneOld, let order = orders[oldID] else { continue }
                    let replaced = orders.values.contains { !$0.isOld && $0.rowID == row.id && $0.book == book && $0.state == .open }
                    guard order.state == .cancelled, order.cancelVia != nil, order.extraSold == 0, !replaced else { continue }
                    let notice = notices.last { rowOfOld[$0.0.lowercased()] == row.id }?.1
                    let others = [row.cowOld, row.oneOld].compactMap { $0 }.filter { $0 != oldID }.map { "\(Self.short($0)) \(orders[$0].map { "\($0.state)" } ?? "?")" }
                    violate("7c", "7c:perdida(\(RBMBooks.name(book)),\(Self.noticeKey(notice)))",
                            "linha \(Self.short(row.id)) (\(row.kind)): a antiga da \(RBMBooks.name(book)) foi cancelada sem executar e nada a substituiu; a outra: \(others); aviso: \(notice.map { String($0.prefix(70)) } ?? "nenhum")")
                }
            }
            guard strict else { return }
            // 7d: com tudo certo, a linha termina intacta ou completa.
            for row in rows.values {
                let olds = [(LimitOrderVenue.cow, row.cowOld), (.oneInch, row.oneOld)].compactMap { book, id in id.map { (book, $0) } }
                let intact = olds.allSatisfy { orders[$0.1]?.state == .open } && !orders.values.contains { !$0.isOld && $0.rowID == row.id }
                guard row.planned, row.skipped == nil else {
                    if !intact { violate("7d", "7d:fora-do-lote-mexida", "linha \(Self.short(row.id)) fora do lote foi mexida") }
                    continue
                }
                var complete = true
                for book in [LimitOrderVenue.cow, .oneInch] {
                    let news = orders.values.filter { !$0.isOld && $0.rowID == row.id && $0.book == book && $0.state == .open }.count
                    let oldID = book == .cow ? row.cowOld : row.oneOld
                    if mine.contains(book) {
                        if news != 1 { complete = false }
                        if let oldID, orders[oldID]?.state == .open { complete = false }
                    } else {
                        if news != 0 { complete = false }
                        if let oldID, orders[oldID]?.state != .open { complete = false }
                    }
                }
                if !intact && !complete {
                    let state = olds.map { "\(RBMBooks.name($0.0)) antiga \(orders[$0.1].map { "\($0.state)" } ?? "?")" }
                        + [LimitOrderVenue.cow, .oneInch].map { book in
                            "\(RBMBooks.name(book)) novas \(orders.values.filter { !$0.isOld && $0.rowID == row.id && $0.book == book && $0.state == .open }.count)"
                        }
                    violate("7d", "7d:pela-metade", "linha \(Self.short(row.id)) (\(row.kind)) pela metade: \(state.joined(separator: ", "))")
                }
            }
        }
    }
}

// MARK: - A rede falsa (a fronteira do condutor)

struct RBMNetwork: RenewBatchNetwork {
    let world: RBMWorld
    let chain: Chain
    let account: DerivedAccount
    let l1PerTransaction: BigUInt = 0
    let assets: [String: Asset]

    var evmAccount: EVMAccount { get throws { try EVMAccount(path: EVMTestAccounts.path, publicKey: account.publicKey) } }
    static let router = try! EVMAddress("0x111111125421cA6dc452d289314280a0f8842A65")

    func transaction(nonce: UInt64, data: [UInt8]) throws -> EVMTransaction {
        try EVMTransaction(chain: chain, account: evmAccount, nonce: nonce, fee: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 10),
                           gasLimit: 100_000, to: Self.router, value: 0, data: data)
    }

    func planOneInchCancel(_ orders: [OpenOrder], walletID: UUID, nonceQueue: PendingNonceQueue?) async throws -> SigningPlan {
        let nonce = try world.oneInchCancelNonce(chain.id, queue: nonceQueue)
        let hashes = orders.map { $0.id.lowercased() }
        let plan = world.makePlan(chain, .cancelOrder, [try transaction(nonce: nonce, data: [0x01])])
        world.registerPlan(plan, .oneCancel(chainID: chain.id, hashes: hashes, nonce: nonce))
        world.log("montou cancelamento da 1inch de \(hashes.count) com o nonce \(nonce)")
        return plan
    }

    func oneInchCancelReferences(plan: SigningPlan, signed: [SignedTransaction]) async -> [OneInchCancelReference] {
        guard case .oneCancel(_, let hashes, _)? = world.planInfo(plan.id), let tx = signed.first?.id else { return [] }
        return hashes.compactMap { hash in
            Hex.decode(hash).map { OneInchCancelReference(orderHash: $0, transaction: tx, base: OneInchCancelBase(number: 1, hash: "0x" + String(repeating: "ab", count: 32))) }
        }
    }

    func oneInchCancelBaseKnown(_ plan: SigningPlan) async -> Bool { true }

    func planCoWCancel(uids: [String], walletID: UUID) async throws -> SigningPlan {
        if world.dead { throw SendEngineError.message("morto") }
        let plan = world.makePlan(chain, .cancelOrder, [RBMMessage(chain: chain)])
        world.registerPlan(plan, .cowCancel(chainID: chain.id, uids: uids.map { $0.lowercased() }))
        return plan
    }

    func submitCoWCancel(_ signed: [SignedTransaction], plan: SigningPlan) async -> CoWOffchainCancelOutcome {
        guard case .cowCancel(_, let uids)? = world.planInfo(plan.id) else { return .refused("plano desconhecido") }
        return world.submitCoWCancel(uids: uids, signed: signed.map(\.id))
    }

    /// Pentest de 15/12/2026, F2: `stillSameSession` e a conferencia logo antes do POST a 1inch, depois da vez do limitador. O
    /// mundo nao tem a espera da vez (o condutor confere a sessao logo antes desta chamada): a conferencia daqui daria o mesmo.
    func submit(_ signed: [SignedTransaction], plan: SigningPlan,
                stillSameSession: @escaping @Sendable () async -> Bool) async throws -> TradeSubmission {
        switch world.planInfo(plan.id) {
        case .oneCancel(let chainID, let hashes, let nonce)?:
            return try world.submitOneInchCancel(chainID: chainID, hashes: hashes, nonce: nonce, txID: signed.first?.id ?? "")
        case .create?:
            // Auditoria 2 de 17/12/2026, item 3: o motor confere a sessao logo antes do livro nas ordens so da CoW sem transacao
            // (`EVMTradeEngine.submitLimitOrder`); aqui, dentro da trava do mundo, junto do envio.
            return try world.submitCreate(planID: plan.id, signed: signed, plan: plan,
                                          sessionChecked: RenewBatchComposer.evmTransactions(plan).isEmpty)
        default:
            throw TradeRefusedForSure(reason: "plano desconhecido")
        }
    }

    func transactionStatus(_ id: String) async -> TransferStatus? { world.transactionStatus(id) }
    func cowOrderState(uid: String) async -> OrderProgress.State? { world.cowOrderState(uid) }
    func chainTime() async -> Date? { world.chainTime() }
    func replacementState(_ record: LimitRenewal, now: Date) async -> LimitReplacementState { world.replacementState(record, now: now) }
    func oneInchCancel(for replacement: LimitRenewal.Replacement) async -> OneInchCancelReference? { replacement.oneInchCancel }

    /// A montagem: as conferencias do compositor de verdade que nao dependem do motor (a referencia de cada antiga, UIDs
    /// unicos, a autorizacao so na primeira de cada livro com os nonces seguidos), mais a gemea so com a que fica aberta.
    func planCreates(_ network: RenewBatchNetworkPlan, walletID: UUID, cowCancels: [String: CoWCancelReference],
                     oneInchCancels: [String: OneInchCancelReference], nonceQueue: PendingNonceQueue?) async -> RenewCreatePlans {
        var planned: [RenewPlannedCreate] = []
        var refused: [RenewRefusedCreate] = []
        let (base, queueLocked) = world.createNonceBase(chain.id, queue: nonceQueue)
        var ahead: UInt64 = 0
        var covered = Set<String>()
        var uids = Set<String>()
        for create in network.creates {
            let cow = create.replacesCoW.flatMap { cowCancels[$0.lowercased()] }
            let one = create.replacesOneInch.flatMap { oneInchCancels[$0.lowercased()] }
            guard create.request(walletID: walletID, batch: nil, nonceQueue: nil, cowCancel: cow, oneInchCancel: one, oneInchRecords: [],
                                 backgroundWatch: true) != nil else {
                refused.append(RenewRefusedCreate(create: create, reason: RenewBatchComposer.missingProof))
                continue
            }
            if let twin = create.twinOf {
                let stay: String = { switch twin { case .cow(let uid): return uid; case .oneInch(let hash): return hash } }()
                guard world.isOpen(stay) else {
                    refused.append(RenewRefusedCreate(create: create, reason: "a que fica nao esta aberta"))
                    continue
                }
            }
            let books = RBMBooks.of(create.venue)
            var cowUID: String?
            if books.contains(.cow) {
                let validTo: UInt32
                if create.twinOf != nil, case .oneInch(let hash)? = create.twinOf, let expires = world.expiry(of: hash) {
                    validTo = UInt32(expires.timeIntervalSince1970)
                } else {
                    validTo = UInt32(world.device.addingTimeInterval(create.validFor ?? RenewBatchPlanner.validFor).timeIntervalSince1970)
                }
                let uid = RBMRows.cowUID(chainID: chain.id, sell: create.sell.id, buy: create.buy.id, amount: create.amountIn,
                                         minimum: create.minimumOut, validTo: validTo, owner: account.address)
                guard uids.insert(uid).inserted else {
                    refused.append(RenewRefusedCreate(create: create, reason: RenewBatchComposer.duplicateUID))
                    continue
                }
                cowUID = uid
            }
            var approvals: [String] = []
            var transactions: [any SignableTransaction] = []
            var blocked = false
            for book in books where world.needsApproval(chain.id, book) && !covered.contains(RBMBooks.name(book)) {
                if queueLocked { blocked = true; break }
                guard let approve = try? transaction(nonce: base + ahead, data: [0x02]) else { continue }
                transactions.append(approve)
                approvals.append("\(chain.id)|\(RBMBooks.name(book))")
                covered.insert(RBMBooks.name(book))
                ahead += 1
            }
            if blocked {
                refused.append(RenewRefusedCreate(create: create, reason: "fila de nonces travada"))
                continue
            }
            var oneHash: String?, slot: UInt64?
            if books.contains(.oneInch) {
                let made = world.newSlotHash()
                oneHash = made.0
                slot = made.1
            }
            transactions.append(RBMMessage(chain: chain))
            let plan = world.makePlan(chain, .limitOrder, transactions, ack: create.venue == .both ? "as duas podem executar" : nil)
            world.registerPlan(plan, .create(chainID: chain.id, create: create, cowUID: cowUID, oneHash: oneHash, approvals: approvals))
            planned.append(RenewPlannedCreate(create: create, plan: plan, cowUID: cowUID, oneInchHash: oneHash, oneInchSlot: slot))
        }
        world.log("montou \(planned.count) ordens novas (recusadas \(refused.count)) em \(chain.id)")
        return RenewCreatePlans(planned: planned, refused: refused)
    }

    func nativeBalance() async -> BigUInt? { BigUInt(decimal: "1000000000000000000000000") }
    func presence(ids: [String]) async -> OrderPresence { world.presence(ids) }
    func asset(id: String) -> Asset? { assets[id] }
}

extension RBMWorld {
    func expiry(of id: String) -> Date? {
        locked { rows.values.contains { $0.oneOld == id.lowercased() } ? (oneInchExpiry[id.lowercased()] ?? start.addingTimeInterval(5 * 86_400).rounded) : nil }
    }
}

extension Date {
    var rounded: Date { Date(timeIntervalSince1970: timeIntervalSince1970.rounded(.down)) }
}

// MARK: - As linhas

struct RBMRowSpec: Sendable {
    var kind: RBMWorld.Kind
    var chain: Chain = .base
    /// A da CoW ja vendeu parte (o "vendido mostrado" maior que zero).
    var partial = false
    /// Os mesmos termos (valor, minimo, prazo) da linha de indice `sameAs`.
    var sameAs: Int?
}

enum RBMRows {
    static func assets(_ chain: Chain) -> (Asset, Asset) {
        if chain.id == Chain.base.id { return (EVMTradeFixtures.usdc, EVMOneInchEngineTests.weth) }
        let tokens = TokenRegistry.assets(on: chain).filter { $0.kind != .native }
        return (tokens[0], tokens[1])
    }

    /// O UID da CoW como o mundo o calcula para uma ordem nova (os termos e o prazo decidem; o mesmo da CoW de verdade, em
    /// espirito: as mesmas ordens com o mesmo prazo tem o mesmo UID).
    static func cowUID(chainID: String, sell: String, buy: String, amount: BigUInt, minimum: BigUInt, validTo: UInt32, owner: String) -> String {
        let digest = Hash.sha256(Array("\(chainID)|\(sell)|\(buy)|\(amount)|\(minimum)|\(validTo)".utf8))
        let bytes = (try? EVMAddress(owner).bytes) ?? []
        return Hex.encode(digest + bytes + withUnsafeBytes(of: validTo.bigEndian, Array.init), prefix: true).lowercased()
    }

    static func uid(_ index: Int, chain: Chain, validTo: UInt32) throws -> String {
        let seed = [UInt8](repeating: UInt8(truncatingIfNeeded: index &* 37 &+ 11), count: 29) + [UInt8(index >> 8), UInt8(index & 0xFF),
                                                                                                   chain.id == Chain.base.id ? 0xBA : 0xE7]
        return Hex.encode(seed + (try LimitTwinEngineTests.owner).bytes + withUnsafeBytes(of: validTo.bigEndian, Array.init), prefix: true)
    }

    static func hash(_ index: Int, chain: Chain) -> String {
        let digits = String(0xA000 + index, radix: 16)
        return "0x" + String(repeating: "0", count: 60 - digits.count) + digits + (chain.id == Chain.base.id ? "ba5e" : "e7e7")
    }

    /// Monta as linhas no mundo e devolve a lista para o planejador.
    static func build(_ specs: [RBMRowSpec], world: RBMWorld) throws -> [OpenOrderRow] {
        let expires = world.start.addingTimeInterval(5 * 86_400).rounded
        let validTo = UInt32(expires.timeIntervalSince1970)
        var out: [OpenOrderRow] = []
        var amounts: [BigUInt] = []
        for (index, spec) in specs.enumerated() {
            let (sell, buy) = assets(spec.chain)
            let amount = spec.sameAs.map { amounts[$0] } ?? (EVMTradeFixtures.amount + BigUInt(index))
            amounts.append(amount)
            let minimum = spec.chain.id == Chain.base.id ? EVMOneInchEngineTests.minimumOut : BigUInt(7)
            let shown = spec.partial ? BigUInt(1_000) : BigUInt(0)
            // O par tem o prazo proprio da linha (um segundo a mais por indice), nas duas metades.
            let rowExpires = spec.kind == .pair ? expires.addingTimeInterval(TimeInterval(index)) : expires
            let rowValidTo = UInt32(rowExpires.timeIntervalSince1970)
            // Pentest de 15/12/2026, A3: a da CoW do par tem o UID que a gemea na CoW da irma da 1inch teria (os mesmos termos e o
            // prazo exato da 1inch), como na CoW de verdade. Assim o mundo pega a gemea que repete o UID da que sai.
            let uid = spec.kind == .pair
                ? cowUID(chainID: spec.chain.id, sell: sell.id, buy: buy.id, amount: amount, minimum: minimum, validTo: rowValidTo,
                         owner: try EVMTestAccounts.testAccount(on: spec.chain).address)
                : try uid(index, chain: spec.chain, validTo: validTo).lowercased()
            let hash = Self.hash(index, chain: spec.chain).lowercased()
            func cow(pair: Bool) -> OpenOrder {
                var order = OpenOrder(id: uid, chain: spec.chain, sellAssetID: sell.id, buyAssetID: buy.id, remainingSell: amount,
                                      minimumBuy: minimum, expiresAt: rowExpires, sources: 2, cancellations: [.offchain, .onchain],
                                      totalSell: amount + shown, venue: .cow, siblingID: pair ? hash : nil)
                order.twin = pair ? .bothOpen : nil
                return order
            }
            func one(pair: Bool) throws -> OpenOrder {
                var order = OpenOrder(id: hash, chain: spec.chain, sellAssetID: sell.id, buyAssetID: buy.id, remainingSell: amount,
                                      minimumBuy: minimum, expiresAt: rowExpires, sources: 1, cancellations: [.onchain], totalSell: amount,
                                      venue: .oneInch, siblingID: pair ? uid : nil)
                order.twin = pair ? .bothOpen : nil
                order.oneInchTwinTraits = try OneInchProtocol.makerTraits(expiration: UInt64(rowValidTo), nonce: OneInchNonces.nonce(slot: UInt64(1_000 + index)))
                world.oneInchExpiry[hash] = rowExpires
                return order
            }
            let row: OpenOrderRow
            switch spec.kind {
            case .cow: row = .single(cow(pair: false))
            case .oneInch: row = .single(try one(pair: false))
            case .pair: row = .pair(cow: cow(pair: true), oneInch: try one(pair: true))
            }
            let rowID = row.id.lowercased()
            let olds = row.orders.map { order in
                RBMWorld.Order(id: order.id.lowercased(), chainID: spec.chain.id, book: order.venue, rowID: rowID, isOld: true, amount: amount)
            }
            world.add(row: RBMWorld.Row(id: rowID, chainID: spec.chain.id, kind: spec.kind, cowOld: row.orders.first { $0.venue == .cow }?.id.lowercased(),
                                        oneOld: row.orders.first { $0.venue == .oneInch }?.id.lowercased(), amount: amount), orders: olds)
            out.append(row)
        }
        return out
    }
}

// MARK: - A tela (o roteiro que joga o condutor)

final class RBMRun: @unchecked Sendable {
    let world: RBMWorld
    let policy: RBMPolicy
    let specs: [RBMRowSpec]
    var rng: RBMRandom
    var claims: [(String, String)] = []
    var notices: [(String, String)] = []
    var excused = Set<String>()
    var plan: RenewBatchPlan?
    var networks: [String: RBMNetwork] = [:]
    let strict: Bool

    /// Pentest de 15/12/2026, A13a: `cowRefused` e `cowStillOpenNotice` nao dizem mais que a antiga continua (a mensagem pode ter
    /// saido); mandam conferir a lista. Sairam daqui.
    static let intactTexts: Set<String> = [RenewBatchDriver.cancelRefused,
                                           CancellationWait.replacementCancelFailed, RenewBatchDriver.pairCancelFailed,
                                           RenewBatchDriver.cancelNotSent, RenewBatchDriver.pairCancelNotSent,
                                           // Pentest de 15/12/2026, N3 e N4: "continua como estava" tambem nestes.
                                           RenewBatchDriver.lockedNotSent, RenewBatchDriver.pairLockedNotSent,
                                           CancellationWait.neverBroadcastNotice, CancellationWait.pairNeverBroadcastNotice]
    /// Correcao C: "a da CoW continua" (o par convertido na gemea da 1inch).
    var cowClaims: [String] = []

    init(world: RBMWorld, specs: [RBMRowSpec], policy: RBMPolicy = RBMPolicy(), seed: UInt64 = 7, strict: Bool = false) {
        self.world = world
        self.specs = specs
        self.policy = policy
        self.rng = RBMRandom(seed: seed ^ 0x5151)
        self.strict = strict
    }

    func driver() -> RenewBatchDriver {
        let world = world
        var deps = RenewBatchDependencies(
            load: { world.persisted },
            update: { transform in try world.write(transform) },
            sign: { world.sign($0) },
            recordNonces: { plan, signed in try world.recordNonces(plan, signed) },
            nonceQueue: { world.nonceQueue($0) },
            afterCancelled: { sent in world.log("app: cancelamentos sairam em \(sent.chainID): \(sent.orderIDs.count)") },
            beforeCreate: { _, _ in },
            afterCreated: { created in world.log("app: ordem nova criada para \(created.create.rowID.prefix(10))") },
            now: { world.device },
            sleep: { duration in
                world.advance(TimeInterval(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
            }
        )
        // Pentest de 15/12/2026, N3 e N4.
        deps.sessionEpoch = { world.sessionEpoch }
        deps.releaseNonces = { _, signed in world.releaseNonces(signed) }
        return RenewBatchDriver(walletID: world.wallet, deps: deps, networks: Array(networks.values))
    }

    func claim(_ found: [String: String]) {
        for (old, text) in found.sorted(by: { $0.key < $1.key }) {
            notices.append((old.lowercased(), text))
            if Self.intactTexts.contains(text) { claims.append((old.lowercased(), text)) }
            // A perda nas 24 h e regra do produto; a marca que nao se provou ate a desistencia (correcao F) diz isso e manda
            // conferir a lista de ordens abertas (a antiga pode ter sido cancelada): o mesmo excuso do 7c.
            if text == CancellationWait.replacementExpired || text == RenewBatchDriver.markerUnproven, let row = world.rowID(ofOld: old) {
                excused.insert(row)
            }
        }
    }

    /// Correcao C: o par convertido (o UID da CoW -> o hash da 1inch); o aviso diz que a da CoW continua.
    func convert(_ converted: [String: String], _ olds: inout [String]) {
        for (uid, hash) in converted.sorted(by: { $0.key < $1.key }) {
            notices.append((uid.lowercased(), RenewBatchDriver.keptCoW))
            cowClaims.append(uid.lowercased())
            olds = olds.map { $0.lowercased() == uid.lowercased() ? hash : $0 }
        }
    }

    func delay(_ range: ClosedRange<Int>) { world.advance(TimeInterval(rng.range(range))) }

    /// O lote inteiro: plano, cada rede, e a retomada ate o fim.
    func play() async throws {
        let rows = try RBMRows.build(specs, world: world)
        var accounts: [String: DerivedAccount] = [:]
        for chain in Set(specs.map(\.chain.id)) {
            let chainValue: Chain = chain == Chain.base.id ? .base : .ethereum
            let account = try EVMTestAccounts.testAccount(on: chainValue)
            accounts[chain] = account
            let (sell, buy) = RBMRows.assets(chainValue)
            networks[chain] = RBMNetwork(world: world, chain: chainValue, account: account, assets: [sell.id: sell, buy.id: buy])
        }
        let support = Dictionary(rows.map { ($0.id, LimitOrderPairSupport.open) }, uniquingKeysWith: { a, _ in a })
        let plan = RenewBatchPlanner.plan(rows: rows, books: world.books, walletID: world.wallet, cold: false, accounts: accounts,
                                          pairSupport: support, now: world.device)
        self.plan = plan
        world.markPlanned(plan)
        do {
            try world.boundary("plano")
            delay(policy.planDelay)
            for network in plan.networks { try await session(network) }
            if policy.replan { try await replan(rows, accounts: accounts, support: support) }
        } catch is RBMKilled {
            world.log("--- retomada depois de o app morrer")
        }
        try await resume()
        // Pentest de 15/12/2026, N1: a troca de uma ordem so de outra tela nao e do lote (o dono cuida dela por la).
        world.dropSingles()
        world.finalCheck(claims: claims, cowClaims: cowClaims, notices: notices, excused: excused, strict: strict)
    }

    /// Pentest de 15/12/2026, A2: o lote aberto de novo sobre as linhas que a lista ainda mostra abertas, com os registros da
    /// primeira rodada pendentes. Nenhuma linha numa troca pendente pode entrar de novo (nem ter o registro gravado por cima).
    func replan(_ rows: [OpenOrderRow], accounts: [String: DerivedAccount], support: [String: LimitOrderPairSupport]) async throws {
        let shown = rows.filter { row in row.orders.allSatisfy { world.isOpen($0.id.lowercased()) } && !world.hasNew(row.id) }
        let pending = LimitReplacements.pending(world.persisted, wallet: world.wallet)
        let busy = Set(pending.flatMap { [$0.replacement?.oldOrderID.lowercased(), $0.replacement?.oneInchHash?.lowercased()].compactMap { $0 } })
        let again = RenewBatchPlanner.plan(rows: shown, books: world.books, walletID: world.wallet, cold: false, accounts: accounts,
                                           pairSupport: support, pending: pending, now: world.device)
        world.log("de novo: \(shown.count) linhas abertas, \(pending.count) trocas pendentes, fora: \(again.skipped.map { "\($0.reason)" })")
        for network in again.networks {
            for create in network.creates {
                let row = shown.first { $0.id.lowercased() == create.rowID.lowercased() }
                if let row, row.orders.contains(where: { busy.contains($0.id.lowercased()) }) {
                    world.flag("A2", "A2:linha-em-troca-de-novo", "a linha \(create.rowID.prefix(10)) ja numa troca pendente entrou no lote de novo")
                }
            }
        }
        // O aviso "continua como estava" da primeira rodada vale ate o dono renovar a linha de novo: a linha que entra nesta
        // rodada passa a valer pelo que esta rodada disser (o aviso antigo era verdade quando saiu).
        let renewed = Set(again.networks.flatMap(\.creates).map { world.rowOfOld[$0.rowID.lowercased()] ?? $0.rowID.lowercased() })
        claims.removeAll { renewed.contains(world.rowOfOld[$0.0] ?? $0.0) }
        cowClaims.removeAll { renewed.contains(world.rowOfOld[$0] ?? $0) }
        for network in again.networks { try await session(network) }
    }

    // MARK: A sessao de uma rede (a tela aberta)

    func session(_ network: RenewBatchNetworkPlan) async throws {
        let chainID = network.chain.id
        var olds = network.records.compactMap(\.replacement?.oldOrderID)
        var extras = network.creates.filter { $0.replacesCoW == nil && $0.replacesOneInch == nil }
        var cancelled = network.cowCancels.isEmpty && network.oneInchCancels.isEmpty
        if !cancelled {
            var attempts = 0
            while attempts < 5 {
                attempts += 1
                let d = driver()
                let prep: RenewCancelPrep?
                do { prep = try await d.prepareCancel(network) } catch {
                    world.log("montar cancelamentos: \(error.localizedDescription)")
                    try world.boundary("prepareCancel")
                    world.advance(130)
                    continue
                }
                try world.boundary("prepareCancel")
                guard let prep else { cancelled = true; break }
                delay(policy.reviewDelay)
                let result = await d.executeCancel(prep)
                world.log("executeCancel: \(result)")
                try world.boundary("executeCancel")
                switch result {
                case .expired, .notSaved: continue
                case .notSigned: if rng.chance(0.5) { return } else { continue }
                case .sent(let report):
                    claim(report.dropped)
                    convert(report.converted, &olds)
                    cancelled = true
                    if !report.cowNotSent.isEmpty, policy.retryCoW { try await retryCoW(chainID, report.cowNotSent, &olds) }
                }
                break
            }
            guard cancelled else { return }
        }
        // A espera, de 15 em 15 s.
        var ready: [String] = []
        if !olds.isEmpty {
            for _ in 0..<policy.sessionPolls {
                let status = await driver().poll(chainID: chainID, oldOrderIDs: olds)
                try world.boundary("poll")
                claim(status.gone)
                convert(status.converted, &olds)
                if !status.cowStillOpen.isEmpty, policy.retryCoW { try await retryCoW(chainID, status.cowStillOpen, &olds) }
                ready = status.ready
                if status.waiting.isEmpty { break }
                world.advance(15)
            }
        }
        try await creates(chainID, ready, &extras)
    }

    func retryCoW(_ chainID: String, _ uids: [String], _ olds: inout [String]) async throws {
        for _ in 0..<3 {
            let d = driver()
            let prep: RenewCancelPrep?
            do { prep = try await d.prepareCoWCancel(chainID: chainID, uids: uids) } catch {
                try world.boundary("prepareCoWCancel")
                return
            }
            try world.boundary("prepareCoWCancel")
            guard let prep else { return }
            delay(policy.reviewDelay)
            let result = await d.executeCancel(prep)
            world.log("executeCancel (so CoW): \(result)")
            try world.boundary("executeCancel CoW")
            switch result {
            case .expired: continue
            case .sent(let report):
                claim(report.dropped)
                convert(report.converted, &olds)
                return
            default: return
            }
        }
    }

    /// A criacao em blocos, com o que sobra de cada confirmacao.
    func creates(_ chainID: String, _ ready: [String], _ extras: inout [RenewCreate]) async throws {
        var olds = ready
        var rounds = 0
        while (!olds.isEmpty || !extras.isEmpty) && rounds < 12 {
            rounds += 1
            let d = driver()
            let prep: RenewCreatePrep
            do { prep = try await d.prepareCreates(chainID: chainID, oldOrderIDs: olds, extras: extras) } catch {
                world.log("montar criacao: \(error.localizedDescription)")
                try world.boundary("prepareCreates")
                world.advance(30)
                continue
            }
            try world.boundary("prepareCreates")
            guard prep.combined != nil else { break }
            delay(policy.reviewDelay)
            let result = await d.executeCreates(prep)
            try world.boundary("executeCreates")
            // Correcao H: as gemeas sem antiga so voltam quando nada delas saiu.
            extras = RenewBatchDriver.extrasToRetry(prep, after: result)
            switch result {
            case .expired, .notSaved:
                world.log("executeCreates: \(result)")
                continue
            case .notSigned:
                world.log("executeCreates: o dono nao assinou")
                for planned in prep.plans.planned {
                    if let row = world.rowID(ofOld: planned.create.rowID) { excused.insert(row) }
                }
                continue
            case .sent(let report):
                world.log("executeCreates: \(report.created.count) criadas, \(report.refused.count) recusadas, \(report.uncertain.count) incertas, \(report.notTried.count) nao tentadas")
                func isExtra(_ c: RenewCreate) -> Bool { c.replacesCoW == nil && c.replacesOneInch == nil }
                olds = prep.remaining + (report.uncertain + report.notTried + report.locked).filter { !isExtra($0) }.map(\.rowID)

            }
        }
    }

    // MARK: A retomada (so da lista gravada)

    func resume() async throws {
        var steps = 0
        while true {
            steps += 1
            do {
                try await resumePass()
            } catch is RBMKilled {
                world.log("--- retomada de novo depois de o app morrer")
            }
            let left = LimitReplacements.pending(world.persisted, wallet: world.wallet)
            let elapsed = world.worldNow.timeIntervalSince(world.start)
            if left.isEmpty || elapsed > 26 * 3_600 || steps > 400 { break }
            world.advance(elapsed < 2 * 3_600 ? 60 : 1_800)
        }
    }

    func resumePass() async throws {
        let chains = Set(LimitReplacements.pending(world.persisted, wallet: world.wallet).map(\.chainID)).sorted()
        for chainID in chains where networks[chainID] != nil {
            let status = await driver().poll(chainID: chainID)
            try world.boundary("poll (retomada)")
            claim(status.gone)
            var olds: [String] = []
            convert(status.converted, &olds)
            if !status.cowStillOpen.isEmpty, policy.retryCoW { try await retryCoW(chainID, status.cowStillOpen, &olds) }
            if !status.ready.isEmpty {
                var none: [RenewCreate] = []
                try await creates(chainID, status.ready, &none)
            }
        }
    }
}

// MARK: - Os testes

@Suite("Renovar todas: o condutor contra um mundo modelado", .oneInchOn)
struct RenewBatchModelTests {
    /// Quantas sementes o explorador roda.
    static let seeds: UInt64 = 300
    /// `RBM_SEMENTES=5000` roda mais (fora da suite de sempre).
    static var seedCount: UInt64 { ProcessInfo.processInfo.environment["RBM_SEMENTES"].flatMap(UInt64.init) ?? seeds }

    static func world(_ books: LimitOrderVenue, script: RBMScript = RBMScript(), knobs: RBMKnobs? = nil, seed: UInt64 = 1,
                      skew: TimeInterval = 0, apiLag: TimeInterval = 0, presenceLag: TimeInterval = 0, maxKills: Int = 3) -> RBMWorld {
        RBMWorld(start: Date().rounded, books: books, skew: skew, apiLag: apiLag, presenceLag: presenceLag, script: script, knobs: knobs,
                 seed: seed, maxKills: maxKills)
    }

    static func run(_ specs: [RBMRowSpec], _ books: LimitOrderVenue, script: RBMScript = RBMScript(), policy: RBMPolicy = RBMPolicy(),
                    strict: Bool = true, skew: TimeInterval = 0, apiLag: TimeInterval = 0, presenceLag: TimeInterval = 0,
                    approvals: Set<String> = []) async throws -> RBMRun {
        let w = world(books, script: script, skew: skew, apiLag: apiLag, presenceLag: presenceLag)
        w.approvalNeeded = approvals
        let run = RBMRun(world: w, specs: specs, policy: policy, strict: strict)
        try await run.play()
        return run
    }

    static func report(_ run: RBMRun, _ name: String) -> String {
        "\(name)\n" + run.world.allViolations.map(\.description).joined(separator: "\n") + "\n--- traco ---\n" + run.world.traceText
    }

    static func expectClean(_ run: RBMRun, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(run.world.allViolations.isEmpty, Comment(rawValue: report(run, name)), sourceLocation: sourceLocation)
    }

    static func codes(_ run: RBMRun) -> Set<String> { Set(run.world.allViolations.map(\.tag)) }

    // MARK: Matriz deterministica

    @Test("Matriz: cada tipo de linha x cada V, sozinha e misturada, numa rede e em duas; tudo certo, nada sobra, nada pela metade")
    func matrix() async throws {
        for books in [LimitOrderVenue.cow, .oneInch, .both] {
            for kind in RBMWorld.Kind.allCases {
                let run = try await Self.run([RBMRowSpec(kind: kind)], books)
                Self.expectClean(run, "\(kind) com V = \(RBMBooks.name(books))")
                // Pentest de 15/12/2026, A3: o par com um livro so fica fora, antes de qualquer cancelamento.
                let expected: [RenewSkipReason] = kind == .pair && books != .both ? [.pairNeedsBoth] : []
                #expect(run.plan?.skipped.map(\.reason) == expected, "\(kind) \(books): \(run.plan?.skipped ?? [])")
            }
            let mixed = try await Self.run(RBMWorld.Kind.allCases.map { RBMRowSpec(kind: $0) } + [RBMRowSpec(kind: .cow, partial: true)], books)
            Self.expectClean(mixed, "misturadas com V = \(RBMBooks.name(books))")
            let two = try await Self.run(RBMWorld.Kind.allCases.flatMap { [RBMRowSpec(kind: $0), RBMRowSpec(kind: $0, chain: .ethereum)] }, books)
            Self.expectClean(two, "duas redes com V = \(RBMBooks.name(books))")
            #expect(two.plan?.networks.count == 2, "\(two.plan?.skipped ?? [])")
        }
    }

    @Test("Com autorizacao: a primeira de cada livro autoriza, nonces seguidos depois dos cancelamentos da 1inch")
    func approvals() async throws {
        for books in [LimitOrderVenue.cow, .oneInch, .both] {
            let run = try await Self.run(RBMWorld.Kind.allCases.map { RBMRowSpec(kind: $0) }, books,
                                         approvals: ["base|cow", "base|1inch"])
            Self.expectClean(run, "autorizacao com V = \(RBMBooks.name(books))")
        }
    }

    @Test("50 linhas da CoW + as duas; 70 da 1inch (62 + 8); linhas iguais")
    func large() async throws {
        let fifty = try await Self.run(Array(repeating: RBMRowSpec(kind: .cow), count: 50), .both)
        Self.expectClean(fifty, "50 CoW nas duas")
        let seventy = try await Self.run(Array(repeating: RBMRowSpec(kind: .oneInch), count: 70), .oneInch)
        Self.expectClean(seventy, "70 1inch")
        #expect(seventy.plan?.networks.first?.oneInchCancels.map(\.count) == [62, 8])
        for books in [LimitOrderVenue.cow, .oneInch, .both] {
            let same = try await Self.run([RBMRowSpec(kind: .cow), RBMRowSpec(kind: .cow, sameAs: 0), RBMRowSpec(kind: .cow, sameAs: 0),
                                           RBMRowSpec(kind: .oneInch, sameAs: 0), RBMRowSpec(kind: .oneInch, sameAs: 0)], books)
            Self.expectClean(same, "iguais com V = \(RBMBooks.name(books))")
        }
    }

    @Test("70 da 1inch: a primeira transacao (62) falha na rede; nada sai das 70, nada fica preso")
    func seventyFirstChunkFails() async throws {
        var script = RBMScript()
        script.mine = [.revert(12)]
        let run = try await Self.run(Array(repeating: RBMRowSpec(kind: .oneInch), count: 70), .oneInch, script: script)
        Self.expectClean(run, "70 1inch, primeira reverte")
        #expect(run.world.persisted.isEmpty)
        var refused = RBMScript()
        refused.broadcast = [.refused]
        let second = try await Self.run(Array(repeating: RBMRowSpec(kind: .oneInch), count: 70), .oneInch, script: refused)
        Self.expectClean(second, "70 1inch, primeira recusada")
    }

    // MARK: Uma falha de cada vez, com e sem o app morrendo logo depois

    struct Fault: Sendable {
        let name: String
        let script: RBMScript
    }

    static var faults: [Fault] {
        var out: [Fault] = []
        func add(_ name: String, _ change: (inout RBMScript) -> Void) {
            var script = RBMScript()
            change(&script)
            out.append(Fault(name: name, script: script))
        }
        add("assinatura cancelada") { $0.sign = [.cancelled] }
        add("assinatura falhou") { $0.sign = [.failed] }
        add("gravacao 1 falhou") { $0.failWrites = [1] }
        add("gravacao 2 falhou") { $0.failWrites = [2] }
        add("gravacao 3 falhou") { $0.failWrites = [3] }
        add("nonces falharam") { $0.failNonces = [1] }
        add("1inch recusada") { $0.broadcast = [.refused] }
        add("1inch incerta e saiu") { $0.broadcast = [.uncertainApplied] }
        add("1inch incerta e nao saiu") { $0.broadcast = [.uncertainLost] }
        add("1inch reverteu") { $0.mine = [.revert(12)] }
        add("1inch lenta (20 min)") { $0.mine = [.confirm(1_200)] }
        add("CoW recusou") { $0.cowCancel = [.refused] }
        add("CoW incerta e aplicou") { $0.cowCancel = [.uncertainApplied] }
        add("CoW incerta e nao aplicou") { $0.cowCancel = [.uncertainLost] }
        add("nova recusada") { $0.createSeq = [.refused] }
        add("nova 429 duas vezes") { $0.createSeq = [.rateLimited(2)] }
        add("nova 429 cinco vezes") { $0.createSeq = [.rateLimited(5)] }
        add("nova incerta e saiu") { $0.createSeq = [.uncertainPosted] }
        add("nova incerta e nao saiu") { $0.createSeq = [.uncertainLost] }
        add("presenca sem resposta") { $0.createSeq = [.uncertainPosted]; $0.presenceUnknown = 3 }
        add("API da CoW calada") { $0.cowCancel = [.uncertainApplied]; $0.apiSilent = 5 }
        add("hora da rede calada") { $0.cowCancel = [.uncertainApplied]; $0.chainTimeSilent = 5 }
        return out
    }

    @Test("Cada falha num passo, uma de cada vez, em linhas CoW, 1inch e par, cada V, com e sem o app morrendo logo depois")
    func eachFault() async throws {
        var unexpected: [String] = []
        for fault in Self.faults {
            for books in [LimitOrderVenue.cow, .oneInch, .both] {
                for killAfter in [nil, 1, 2, 3, 4, 5, 6] as [Int?] {
                    var script = fault.script
                    if let killAfter { script.killAfterEffect = [killAfter] }
                    let w = Self.world(books, script: script)
                    let run = RBMRun(world: w, specs: [RBMRowSpec(kind: .cow), RBMRowSpec(kind: .oneInch), RBMRowSpec(kind: .pair)])
                    try await run.play()
                    let name = "\(fault.name), V = \(RBMBooks.name(books)), morte depois do efeito \(killAfter.map(String.init) ?? "-")"
                    if !Self.codes(run).isEmpty { unexpected.append(Self.report(run, name)) }
                }
            }
        }
        #expect(unexpected.isEmpty, Comment(rawValue: "\(unexpected.count) casos\n" + unexpected.prefix(3).joined(separator: "\n\n=====\n\n")))
    }

    // MARK: Os defeitos achados em 14/12/2026, corrigidos (cada um minimo e deterministico; nenhuma invariante quebra)

    /// Roda o cenario e confere que nenhuma invariante quebrou (nem a etiqueta do defeito, nem outra).
    static func expectFixed(_ tag: String, _ run: RBMRun, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let report = Self.report(run, name)
        #expect(!Self.codes(run).contains(tag), Comment(rawValue: report), sourceLocation: sourceLocation)
        #expect(Self.codes(run).isEmpty, Comment(rawValue: report), sourceLocation: sourceLocation)
    }

    @Test("Corrigido (B): 70 da 1inch, a primeira transacao sem resposta certa e que nao chegou ao no; a segunda nao sai, sem buraco de nonce")
    func bugNonceGapAfterUncertainCancel() async throws {
        var script = RBMScript()
        script.broadcast = [.uncertainLost]
        let run = try await Self.run(Array(repeating: RBMRowSpec(kind: .oneInch), count: 70), .oneInch, script: script, strict: false)
        Self.expectFixed("6:buraco", run, "buraco de nonce depois de cancelamento incerto")
        // As 8 do segundo bloco sairam do lote com o aviso de "nao enviado", e as antigas ficaram abertas.
        #expect(run.notices.filter { $0.1 == RenewBatchDriver.cancelNotSent }.count == 8, Comment(rawValue: Self.report(run, "avisos")))
    }

    @Test("Corrigido (G): a ordem nova ficou sem resposta certa mas entrou; a presenca atrasada e lida duas vezes, 60 s depois, e ela nao sai em dobro")
    func bugPresenceSingleRead() async throws {
        var script = RBMScript()
        script.createSeq = [.uncertainPosted]
        let run = try await Self.run([RBMRowSpec(kind: .cow)], .cow, script: script, strict: false, presenceLag: 30)
        Self.expectFixed("1:duas-novas(presenca-atrasada)", run, "ordem nova em dobro por uma leitura de presenca so")
    }

    @Test("Corrigido (C): par nas duas, a CoW recusa o cancelamento depois de a 1inch cancelar; o registro vira a gemea na 1inch, com o aviso certo")
    func bugPairCoWRefusedAfterOneInch() async throws {
        var script = RBMScript()
        script.cowCancel = [.refused]
        var policy = RBMPolicy()
        policy.retryCoW = false
        let run = try await Self.run([RBMRowSpec(kind: .pair)], .both, script: script, policy: policy, strict: false)
        Self.expectFixed("7b:aviso-intacta-mas-cancelada", run, "par: CoW recusou depois da 1inch")
        #expect(run.notices.contains { $0.1 == RenewBatchDriver.keptCoW }, Comment(rawValue: Self.report(run, "aviso")))
        // A da 1inch foi refeita como gemea da CoW que ficou: as duas abertas na mesma linha.
        #expect(run.world.openNews(book: .oneInch) == 1, Comment(rawValue: Self.report(run, "gemea")))
    }

    @Test("Corrigido (D): a folga da marca conta do envio; 11 min na revisao e a CoW incerta que cancelou: o registro espera a API")
    func bugMarkerGraceFromPlanTime() async throws {
        var script = RBMScript()
        script.cowCancel = [.uncertainApplied]
        var policy = RBMPolicy()
        policy.planDelay = 660...660
        let run = try await Self.run([RBMRowSpec(kind: .cow)], .cow, script: script, policy: policy, strict: false, apiLag: 20)
        Self.expectFixed("7b:aviso-intacta-mas-cancelada", run, "folga contada do plano")
    }

    @Test("Corrigido (A, B): par nas duas, a transmissao da 1inch sem resposta e que nao saiu; a CoW nao e cancelada")
    func bugPairCoWSentAfterUncertainOneInch() async throws {
        var script = RBMScript()
        script.broadcast = [.uncertainLost]
        let run = try await Self.run([RBMRowSpec(kind: .pair)], .both, script: script, strict: false)
        Self.expectFixed("7c:perdida(cow,sem-prova)", run, "par: CoW cancelada com a 1inch incerta")
    }

    @Test("Corrigido (A): par nas duas, o app morre logo depois de gravar; a retomada nunca cancela a CoW sem a 1inch confirmada")
    func bugPairRetryCoWWithoutOneInch() async throws {
        var script = RBMScript()
        script.killAfterEffect = [1]
        let run = try await Self.run([RBMRowSpec(kind: .pair)], .both, script: script, strict: false)
        Self.expectFixed("7c:perdida(cow,sem-prova)", run, "par: retomada cancela a CoW sem a 1inch")
    }

    @Test("Corrigido (A): par nas duas, a 1inch demora e reverte depois do prazo do recibo; a CoW nunca foi enviada, e o aviso diz que as duas continuam")
    func bugPairSlowOneInchRevert() async throws {
        var script = RBMScript()
        script.mine = [.revert(1_200)]
        let run = try await Self.run([RBMRowSpec(kind: .pair)], .both, script: script, strict: false)
        Self.expectFixed("7b:aviso-intacta-mas-cancelada", run, "par: 1inch reverte tarde")
        #expect(run.notices.contains { $0.1 == RenewBatchDriver.pairCancelFailed }, Comment(rawValue: Self.report(run, "aviso")))
    }

    @Test("Corrigido (C, D): a CoW incerta que cancelou, a API atrasada mostra aberta, o dono tenta de novo e a CoW recusa; a marca fica e a API decide")
    func bugRetryRefusedAfterUncertainApplied() async throws {
        var script = RBMScript()
        script.cowCancel = [.uncertainApplied, .refused]
        let run = try await Self.run([RBMRowSpec(kind: .cow)], .cow, script: script, strict: false, apiLag: 30)
        Self.expectFixed("7b:aviso-intacta-mas-cancelada", run, "nova tentativa recusada depois da incerta que cancelou")
    }

    @Test("Corrigido (E, F): relogio do aparelho 15 min atras e a rede sem hora; nada e anotado sem a hora da rede, e a marca sai com o aviso de conferir")
    func bugStampBeforeAcceptance() async throws {
        var script = RBMScript()
        script.cowCancel = [.uncertainApplied]
        script.chainTimeSilent = 1_000
        let run = try await Self.run([RBMRowSpec(kind: .cow)], .cow, script: script, strict: false, skew: -900)
        Self.expectFixed("2b:hora-antes-do-aceite", run, "hora do aceite antes do aceite")
    }

    @Test("Corrigido (F): a marca sem hora com a API da CoW sempre calada sai na desistencia, com o aviso de conferir a lista")
    func bugMarkerStuckWhenApiSilent() async throws {
        var script = RBMScript()
        script.cowCancel = [.uncertainApplied]
        script.apiSilent = 100_000
        let run = try await Self.run([RBMRowSpec(kind: .cow)], .cow, script: script, strict: false)
        Self.expectFixed("7a:registro-preso", run, "marca presa com a API calada")
        #expect(run.notices.contains { $0.1 == RenewBatchDriver.markerUnproven }, Comment(rawValue: Self.report(run, "aviso")))
    }

    @Test("Corrigido (H): a gemea sem antiga (sem registro) que ficou incerta nunca volta pelo lote; nada sai em dobro na 1inch")
    func gapUncertainExtraRetried() async throws {
        var script = RBMScript()
        script.createSeq = [.uncertainPosted]
        let run = try await Self.run([RBMRowSpec(kind: .cow)], .oneInch, script: script, strict: false)
        Self.expectFixed("1:duas-novas", run, "gemea incerta mandada de novo")
    }

    @Test("Pentest de 15/12/2026, A2: o lote aberto de novo com as trocas da primeira rodada pendentes; nada entra de novo, nada e gravado por cima")
    func rerunWithPending() async throws {
        for books in [LimitOrderVenue.cow, .oneInch, .both] {
            // A espera nunca termina na tela (a 1inch demora): as trocas ficam pendentes, as antigas da 1inch ainda abertas.
            var script = RBMScript()
            script.mine = Array(repeating: .confirm(3_000), count: 4)
            var policy = RBMPolicy()
            policy.replan = true
            policy.sessionPolls = 2
            let specs = RBMWorld.Kind.allCases.map { RBMRowSpec(kind: $0) }
            let w = Self.world(books, script: script)
            let run = RBMRun(world: w, specs: specs, policy: policy, strict: false)
            try await run.play()
            Self.expectClean(run, "de novo com V = \(RBMBooks.name(books))")
            #expect(!Self.codes(run).contains("A2:linha-em-troca-de-novo"))
        }
    }

    // MARK: Pentest de 15/12/2026, segunda passada (N1, N3, N4)

    @Test("N1: outra tela grava a troca da metade da 1inch de um par antes de o lote gravar; o lote nao grava nem cancela a linha")
    func singleFlowBeforeBatchSave() async throws {
        var script = RBMScript()
        script.singleAtBoundary = [1: RBMSingle(row: 0, sibling: true)]
        let w = Self.world(.both, script: script)
        let run = RBMRun(world: w, specs: [RBMRowSpec(kind: .pair), RBMRowSpec(kind: .cow)], strict: false)
        try await run.play()
        Self.expectClean(run, "uma ordem so antes do lote")
        #expect(w.singleSaved == 1, Comment(rawValue: Self.report(run, "gravou")))
        #expect(w.traceText.contains("executeCancel: notSaved"), Comment(rawValue: Self.report(run, "conflito")))
    }

    @Test("N1: outra tela tenta a troca de cada linha (pela CoW e pela 1inch) com o lote rodando; sempre recusada, nunca dois registros")
    func singleFlowDuringBatch() async throws {
        for books in [LimitOrderVenue.cow, .oneInch, .both] {
            for step in 2...8 {
                for sibling in [false, true] {
                    var script = RBMScript()
                    script.singleAtBoundary = [step: RBMSingle(row: 0, sibling: sibling)]
                    script.mine = [.confirm(600)]
                    let w = Self.world(books, script: script)
                    let run = RBMRun(world: w, specs: [RBMRowSpec(kind: books == .both ? .pair : (books == .cow ? .cow : .oneInch))], strict: false)
                    try await run.play()
                    Self.expectClean(run, "uma ordem so no passo \(step), V = \(RBMBooks.name(books)), 1inch \(sibling)")
                }
            }
        }
    }

    @Test("N3: o app trava, ou trava e destrava, depois de cada efeito; nada assinado antes sai depois, e nada fica pela metade")
    func lockAfterEachEffect() async throws {
        var unexpected: [String] = []
        for books in [LimitOrderVenue.cow, .oneInch, .both] {
            for k in 1...14 {
                for relock in [false, true] {
                    var script = RBMScript()
                    if relock { script.relockAfterEffect = [k] } else { script.lockAfterEffect = [k] }
                    let w = Self.world(books, script: script)
                    let run = RBMRun(world: w, specs: [RBMRowSpec(kind: .cow), RBMRowSpec(kind: .oneInch), RBMRowSpec(kind: .pair)])
                    try await run.play()
                    if !Self.codes(run).isEmpty { unexpected.append(Self.report(run, "trava depois do efeito \(k) (destrava \(relock)), V = \(RBMBooks.name(books))")) }
                }
            }
        }
        #expect(unexpected.isEmpty, Comment(rawValue: "\(unexpected.count) casos\n" + unexpected.prefix(2).joined(separator: "\n\n=====\n\n")))
    }

    @Test("N3: 70 da 1inch, o app trava depois da primeira transacao; a segunda nao sai, com o aviso de que travou, e o nonce dela sai da fila")
    func lockBetweenOneInchChunks() async throws {
        var script = RBMScript()
        // 1 gravacao dos registros, 2 e 3 nonces, 4 a marca de transmitido do primeiro bloco, 5 a transmissao dele.
        script.lockAfterEffect = [5]
        let run = try await Self.run(Array(repeating: RBMRowSpec(kind: .oneInch), count: 70), .oneInch, script: script, strict: false)
        Self.expectClean(run, "70 1inch, trava depois da primeira")
        #expect(run.notices.filter { $0.1 == RenewBatchDriver.lockedNotSent }.count == 8, Comment(rawValue: Self.report(run, "avisos")))
        #expect(run.world.traceText.contains("nunca transmitidas sairam"), Comment(rawValue: Self.report(run, "fila")))
    }

    @Test("N4: o app morre logo depois de gravar os registros; a retomada tira o cancelamento nunca transmitido em minutos, com o aviso certo")
    func neverBroadcastAfterKill() async throws {
        for kind in [RBMWorld.Kind.oneInch, .pair] {
            var script = RBMScript()
            script.killAfterEffect = [1]
            let run = try await Self.run([RBMRowSpec(kind: kind)], kind == .pair ? .both : .oneInch, script: script, strict: false)
            Self.expectClean(run, "morte depois da gravacao, \(kind)")
            let wanted = kind == .pair ? CancellationWait.pairNeverBroadcastNotice : CancellationWait.neverBroadcastNotice
            #expect(run.notices.contains { $0.1 == wanted }, Comment(rawValue: Self.report(run, "aviso \(kind)")))
            // A retirada do nunca transmitido leva o motivo na propria gravacao (o aviso persistente do app).
            #expect(run.world.droppedNotes.values.contains(wanted), Comment(rawValue: Self.report(run, "nota \(kind)")))
        }
    }

    // MARK: Explorador

    static func randomRun(seed: UInt64) -> RBMRun {
        var r = RBMRandom(seed: seed)
        var books = r.pick([LimitOrderVenue.cow, .oneInch, .both])
        // De vez em quando, um lote grande da 1inch: duas transacoes de cancelamento (62 + o resto), nonces seguidos.
        let large = r.chance(0.03)
        if large { books = r.chance(0.5) ? .oneInch : .both }
        let count = large ? r.range(63...70) : r.range(1...12)
        var specs: [RBMRowSpec] = []
        for index in 0..<count where large {
            specs.append(RBMRowSpec(kind: index % 9 == 0 ? .pair : .oneInch))
        }
        for index in 0..<count where !large {
            var spec = RBMRowSpec(kind: r.pick(RBMWorld.Kind.allCases), chain: r.chance(0.25) ? .ethereum : .base)
            spec.partial = spec.kind == .cow && r.chance(0.15)
            if index > 0, r.chance(0.15) {
                let other = r.int(index)
                if specs[other].chain.id == spec.chain.id { spec.sameAs = specs[other].sameAs ?? other }
            }
            specs.append(spec)
        }
        func p(_ max: Double) -> Double { r.chance(0.5) ? Double(r.int(Int(max * 1_000))) / 1_000 : 0 }
        var knobs = RBMKnobs()
        knobs.signCancel = p(0.15); knobs.signFail = p(0.05)
        knobs.writeFail = p(0.12); knobs.nonceFail = p(0.1)
        knobs.broadcastRefused = p(0.2); knobs.broadcastUncertainApplied = p(0.2); knobs.broadcastUncertainLost = p(0.2)
        knobs.mineRevert = p(0.2); knobs.mineSlow = p(0.3); knobs.oneInchFillBeforeMine = p(0.15)
        knobs.cowRefused = p(0.2); knobs.cowUncertainApplied = p(0.2); knobs.cowUncertainLost = p(0.2)
        knobs.cowEarlyFill = p(0.15); knobs.cowLateFill = p(0.15)
        knobs.createRefused = p(0.2); knobs.createRateLimited = p(0.2); knobs.createUncertainPosted = p(0.2); knobs.createUncertainLost = p(0.2)
        knobs.presenceUnknown = p(0.3); knobs.apiSilent = p(0.3); knobs.chainTimeSilent = p(0.5)
        knobs.killAtBoundary = p(0.08); knobs.killMidCall = p(0.08)
        // Pentest de 15/12/2026, N1 e N3: outra tela tenta a troca de uma ordem so; o app trava (ou trava e destrava) no meio.
        knobs.singleFlow = p(0.1); knobs.lockMidStep = p(0.06)
        var policy = RBMPolicy()
        policy.retryCoW = r.chance(0.7)
        policy.replan = r.chance(0.2)
        policy.planDelay = 0...(r.chance(0.2) ? 900 : 10)
        policy.reviewDelay = 1...(r.chance(0.3) ? 90 : 20)
        let skew = r.chance(0.5) ? TimeInterval(r.range(-900...900)) : 0
        let apiLag = r.chance(0.5) ? TimeInterval(r.range(0...60)) : 0
        let presenceLag = r.chance(0.4) ? TimeInterval(r.range(0...30)) : 0
        let w = RBMWorld(start: Date(timeIntervalSince1970: 1_800_000_000), books: books, skew: skew, apiLag: apiLag,
                         presenceLag: presenceLag, knobs: knobs, seed: seed &* 31 &+ 7, maxKills: r.range(0...3))
        if r.chance(0.3) { w.approvalNeeded = ["base|cow", "base|1inch", "ethereum|cow", "ethereum|1inch"] }
        return RBMRun(world: w, specs: specs, policy: policy, seed: seed)
    }

    /// Reproduz uma semente do explorador com o traco inteiro: `RBM_SEMENTE=72 swift test --filter RenewBatchModelTests/replay`.
    @Test("Reproduz uma semente (RBM_SEMENTE) com o traco inteiro")
    func replay() async throws {
        guard let text = ProcessInfo.processInfo.environment["RBM_SEMENTE"], let seed = UInt64(text) else { return }
        let run = Self.randomRun(seed: seed)
        try await run.play()
        print(Self.report(run, "semente \(seed)"))
    }

    @Test("Explorador: sementes com linhas, V, respostas, mortes, relogio e atrasos sorteados; as invariantes depois de cada passo")
    func explorer() async throws {
        var byTag: [String: [UInt64]] = [:]
        var unexpected: [String] = []
        for seed in 1...Self.seedCount {
            let run = Self.randomRun(seed: seed)
            try await run.play()
            let tags = Self.codes(run)
            for tag in tags { byTag[tag, default: []].append(seed) }
            let fresh = tags
            if !fresh.isEmpty {
                print("[modelo] inesperado na semente \(seed): \(fresh.sorted())")
                if unexpected.count < 3 { unexpected.append(Self.report(run, "semente \(seed)")) }
            }
        }
        for (tag, seeds) in byTag.sorted(by: { $0.key < $1.key }) {
            print("[modelo] \(tag): \(seeds.count) sementes, as primeiras \(seeds.prefix(8))")
        }
        #expect(unexpected.isEmpty, Comment(rawValue: unexpected.joined(separator: "\n\n=====\n\n")))
    }

    @Test("Auditoria do iOS, M4: o estado da antiga sai do veredito do Kit que tirou a troca; so a provada cancelada recria")
    func oldOrderStateFromVerdict() throws {
        #expect(RenewOldOrderState.of(verdict: CancellationWait.neverBroadcastNotice) == .open)
        #expect(RenewOldOrderState.of(verdict: RenewBatchDriver.cancelRefused) == .open)
        #expect(RenewOldOrderState.of(verdict: RenewBatchDriver.pairLockedNotSent) == .open)
        #expect(RenewOldOrderState.of(verdict: RenewBatchDriver.cowStillOpenNotice) == .open)
        #expect(RenewOldOrderState.of(verdict: RenewBatchDriver.oldEnded) == .ended)
        #expect(RenewOldOrderState.of(verdict: EVMTradeEngine.oneInchFilledBeforeCancel) == .ended)
        #expect(RenewOldOrderState.of(verdict: RenewBatchDriver.markerUnproven) == .unknown)
        #expect(RenewOldOrderState.of(verdict: CancellationWait.replacementUnproven) == .unknown)
        #expect(RenewOldOrderState.of(verdict: "qualquer outro texto") == .unknown)
        // Passada final: nenhuma retirada e `cancelled` nesta versao (sem "Criar de novo"); a vencida e desconhecida.
        #expect(RenewOldOrderState.of(verdict: CancellationWait.replacementExpired) == .unknown)
        #expect(!RenewOldOrderState.verdicts.contains { $0.state == .cancelled })
        // Os textos da tabela sao todos diferentes (a igualdade decide).
        #expect(Set(RenewOldOrderState.verdicts.map(\.text)).count == RenewOldOrderState.verdicts.count)
    }

    @Test("Re-auditoria do iOS: todo veredito de retirada do Kit (`.gone`, `.drop`, retirada do lote) esta na tabela do estado da antiga")
    func everyDropVerdictIsMapped() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/EscaliburEngines")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.allObjects as? [URL])
            .filter { $0.pathExtension == "swift" }
        #expect(files.count > 10)
        let all = try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
        // As constantes de texto do Kit (`static let x = kitText(`).
        let constants = Set(try NSRegularExpression(pattern: #"static let (\w+) = kitText\("#)
            .matches(in: all, range: NSRange(all.startIndex..., in: all)).compactMap { Range($0.range(at: 1), in: all).map { String(all[$0]) } })
        // Cada linha que tira uma troca com aviso (e a anterior, onde a lista de textos pode estar).
        let lines = all.components(separatedBy: "\n")
        let trigger = try NSRegularExpression(pattern: #"\.(drop|gone)\(|dropped\[|NeverBroadcastNotice|neverBroadcastNotice"#)
        let name = try NSRegularExpression(pattern: #"(?:\b(?:Self|RenewBatchDriver|CancellationWait|EVMTradeEngine)\.|\.(?:gone|drop)\()(\w+)"#)
        var used: Set<String> = []
        for (index, line) in lines.enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
            guard trigger.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil else { continue }
            let window = (index > 0 ? lines[index - 1] : "") + " " + line
            for match in name.matches(in: window, range: NSRange(window.startIndex..., in: window)) {
                if let range = Range(match.range(at: 1), in: window), constants.contains(String(window[range])) { used.insert(String(window[range])) }
            }
        }
        #expect(used.count >= 15)
        let mapped = Set(RenewOldOrderState.verdicts.map(\.name))
        // Um veredito novo sem estado na tabela: este teste falha com o nome dele.
        #expect(used.subtracting(mapped).isEmpty, "sem estado: \(used.subtracting(mapped).sorted())")
    }
}
