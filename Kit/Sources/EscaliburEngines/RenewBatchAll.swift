import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

// "Renovar todas" de todas as redes de uma vez (pedido do dono, 16/12/2026, depois do teste do build 26: 56 ordens, so 10
// canceladas, uma rede por rodada e 20 minutos de espera). A ordem agora:
//
// 1. `prepareCancelAll`: os cancelamentos de TODAS as redes, montados ao mesmo tempo (uma rede que falha nao segura as outras;
//    o motivo dela vai a `RenewCancelAllPrep.failed`, e nada dela e cancelado).
// 2. A revisao mostra todas. No toque, `refreshCancelAll` monta de novo o que passou de `refreshAfter` (o plano vence em 60 s
//    contados da montagem, e a passphrase digitada depois do vencimento era perdida); mudou algo que a revisao mostra (as
//    contagens, a taxa acima da mostrada), a revisao volta.
// 3. `executeCancelAll`: UMA confirmacao (`RenewBatchDependencies.signAll`: uma passphrase, um rosto ou PIN, a chave aberta uma
//    vez para os planos de todas as redes); depois cada rede segue `sendCancel` (a regra de sempre, gravar antes de transmitir,
//    nonces seguidos, regra B) AO MESMO TEMPO que as outras: os nonces sao por rede, e as gravacoes sao atomicas.
// 4. `awaitProofs`: a prova pela regra nova (o recibo minerado da 1inch, o aceite da CoW; `CancellationWait`), de 3 em 3 s,
//    ate `proofCeiling`. Na regra nova isto leva segundos.
// 5. `prepareCreatesAll` e `executeCreatesAll`: as ordens novas de todas as redes, uma confirmacao (`signAll`), cada rede com o
//    envio de sempre (`sendCreatesPaced`, `RenewBatchSender`), ao mesmo tempo.
//
// Nada muda nas invariantes: registro gravado antes de qualquer transmissao; nenhuma ordem nova sem a prova da antiga (lida de
// novo em `prepareCreates` e no motor); "existe" conta como enviada (correcao G), e nada sai duas vezes.

/// O resultado da confirmacao de varios planos (`RenewBatchDependencies.signAll`).
public enum RenewSignAllResult: Sendable {
    /// As assinaturas de cada plano (pelo `SigningPlan.id`). O plano que ja tinha vencido quando a chave abriu fica de fora.
    case signed([UUID: [SignedTransaction]])
    /// O dono desistiu na confirmacao: nada foi assinado.
    case cancelled
    case failed(String)
}

/// O andamento do cancelamento de uma rede, so para a tela.
public struct RenewCancelProgress: Sendable, Equatable {
    public enum Stage: Sendable, Equatable {
        case signing
        /// Gravando os registros antes de qualquer envio.
        case saving
        /// Transmitindo a transacao `cancelOrders` k de n.
        case sendingOneInch(Int, Int)
        /// Esperando a transacao k de n entrar num bloco.
        case waitingReceipt(Int, Int)
        /// Enviando a mensagem de cancelamento a CoW.
        case sendingCoW
        case done
    }
    public let chainID: String
    public let stage: Stage
    public init(chainID: String, stage: Stage) {
        self.chainID = chainID
        self.stage = stage
    }
}

/// Os cancelamentos de todas as redes, montados.
public struct RenewCancelAllPrep: Sendable {
    /// Uma por rede com algo a cancelar, na ordem do lote.
    public var preps: [RenewCancelPrep]
    /// As redes que nao montaram (o motivo): nada delas e cancelado nem criado nesta rodada.
    public var failed: [String: String]
    /// As redes sem nada a cancelar (so gemeas sem antiga): vao direto a criacao.
    public var nothingToCancel: [String]
    public let preparedAt: Date
    /// Pentest de 16/12/2026, F5: o teto que a revisao MOSTROU para cada rede, guardado na primeira montagem e levado pelas
    /// remontagens que nao mudam a revisao. Antes, cada remontagem comparava contra o teto da anterior, e a taxa subia 25% a
    /// cada toque sem a revisao aparecer de novo. So volta a ser calculado quando a revisao e mostrada de novo.
    public var shownFees: [String: BigUInt] = [:]

    init(preps: [RenewCancelPrep], failed: [String: String], nothingToCancel: [String], preparedAt: Date) {
        self.preps = preps
        self.failed = failed
        self.nothingToCancel = nothingToCancel
        self.preparedAt = preparedAt
    }

    /// O reenvio de cancelamentos ja mostrados (o "Cancelar na CoW de novo": as mensagens da CoW, sem taxa), de varias redes
    /// numa confirmacao. Sem redes recusadas nem redes sem nada.
    public init(resending preps: [RenewCancelPrep], preparedAt: Date) {
        self.init(preps: preps, failed: [:], nothingToCancel: [], preparedAt: preparedAt)
    }

    /// A taxa que a revisao mostra para a rede ("ate X"): a maxima montada com folga de 25%, para a remontagem no toque
    /// (`refreshCancelAll`) caber nela sem mostrar a revisao de novo. O que se assina nunca passa do mostrado.
    public func shownFee(_ chainID: String) -> BigUInt {
        if let shown = shownFees[chainID] { return shown }
        return RenewBatchDriver.shownFee(preps.first { $0.network.chain.id == chainID }?.oneInchFee ?? 0)
    }
}

public enum RenewCancelAllResult: Sendable {
    /// Algum plano venceu antes da confirmacao: nada foi assinado. A tela monta de novo (`refreshCancelAll`).
    case expired
    /// O dono desistiu (nil), ou a assinatura falhou. Nada saiu e nada foi gravado.
    case notSigned(String?)
    /// O resultado de cada rede (`RenewCancelResult` de sempre; `.expired` na rede cujo plano venceu antes de a chave abrir).
    case done([String: RenewCancelResult])
}

/// O que a espera das provas de todas as redes deu.
public struct RenewProofsReport: Sendable, Equatable {
    /// Por rede: as antigas prontas (a prova lida) e as que ainda esperam.
    public var ready: [String: [String]] = [:]
    public var waiting: [String: [String]] = [:]
    /// As antigas que sairam do lote, com o aviso (de todas as passadas).
    public var gone: [String: String] = [:]
    /// Correcao C: o UID da CoW -> a antiga nova do registro (o hash da 1inch).
    public var converted: [String: String] = [:]
    /// Por rede: os UIDs da CoW que a API ainda mostra abertos (a tela pode oferecer "Cancelar na CoW de novo").
    public var cowStillOpen: [String: [String]] = [:]
    /// As retiradas que nao gravaram (a conferencia das trocas tenta de novo).
    public var dropPending: [String] = []
    /// Auditoria 2 de 17/12/2026, item 1: os termos da taxa da 1inch das ordens novas ainda estao sendo lidos (`warmCreates`):
    /// a tela diz "Preparando as ordens novas". A espera segue ate eles chegarem, dentro do teto (`ceiling`), para a revisao
    /// das novas ser uma confirmacao so.
    public var preparingCreates = false
    /// Item 2: a 1inch respondeu 429 ha pouco (a chave esgotada por outros usuarios): "A 1inch está limitando as chamadas
    /// agora..." (`RenewWaitReason.text`).
    public var waitReason: RenewWaitReason? = nil
    public init() {}

    public var waitingCount: Int { waiting.values.reduce(0) { $0 + $1.count } }
    public var readyCount: Int { ready.values.reduce(0) { $0 + $1.count } }
}

public enum RenewCreateAllResult: Sendable {
    case expired
    case notSigned(String?)
    case done([String: RenewCreateResult])
}

/// O que a revisao das ordens novas mostrou de um bloco (`RenewCreatePrep.markShown`): os fatos de cada linha montada
/// (`RenewBatchDriver.reviewFacts`, com o custo) e, das linhas que esperavam a prova, o que a linha mostrava (`identityFact`).
public struct RenewReviewShown: Sendable, Equatable {
    public let facts: [String: [String]]
    public let pending: [String: String]
}

/// Um grupo de "Ficam como estao": o motivo, uma vez, e as linhas dele (pedido do dono, 16/12/2026: antes, N linhas iguais).
public struct RenewSkipGroup: Sendable, Equatable {
    public let reason: RenewSkipReason
    public let rowIDs: [String]
}

extension RenewBatchDriver {
    /// A remontagem no toque: o plano montado ha mais que isto e montado de novo antes da confirmacao.
    public static let refreshAfter: TimeInterval = 15
    /// A espera das provas depois dos cancelamentos (e antes do envio das novas): ate isto, de `proofInterval` em
    /// `proofInterval`. Passado o teto, as prontas seguem e as outras ficam para a retomada.
    public static let proofCeiling: TimeInterval = 180
    public static let proofInterval: Duration = .seconds(3)

    /// As assinaturas que voltaram nao conferem com os planos revisados: nada sai.
    static let signaturesMismatch = kitText("As assinaturas não conferiram com o que foi revisado. Nada foi enviado.")

    /// A taxa mostrada para uma taxa maxima montada (folga de 25%).
    public static func shownFee(_ fee: BigUInt) -> BigUInt { fee * BigUInt(5) / BigUInt(4) }

    // MARK: Cancelar todas

    /// Monta os cancelamentos de todas as redes do plano ao mesmo tempo. Nada e assinado nem gravado.
    public func prepareCancelAll(_ plan: RenewBatchPlan, only chains: Set<String>? = nil) async -> RenewCancelAllPrep {
        let wanted = plan.networks.filter { chains?.contains($0.chain.id) ?? true }
        enum Outcome: Sendable { case prep(RenewCancelPrep), nothing, failed(String) }
        let outcomes = await withTaskGroup(of: (Int, Outcome).self) { group in
            for (index, network) in wanted.enumerated() {
                group.addTask {
                    do {
                        guard let prep = try await prepareCancel(network) else { return (index, .nothing) }
                        return (index, .prep(prep))
                    } catch {
                        let text = (error as? LocalizedError)?.errorDescription ?? ""
                        return (index, .failed(text.isEmpty ? Self.balanceUnknown : text))
                    }
                }
            }
            var all = [Int: Outcome]()
            for await (index, outcome) in group { all[index] = outcome }
            return all
        }
        var result = RenewCancelAllPrep(preps: [], failed: [:], nothingToCancel: [], preparedAt: deps.now())
        for (index, network) in wanted.enumerated() {
            switch outcomes[index] {
            case .prep(let prep)?:
                result.preps.append(prep)
                result.shownFees[network.chain.id] = Self.shownFee(prep.oneInchFee)
            case .nothing?: result.nothingToCancel.append(network.chain.id)
            case .failed(let text)?: result.failed[network.chain.id] = text
            case nil: result.failed[network.chain.id] = Self.balanceUnknown
            }
        }
        return result
    }

    /// No toque de "Cancelar": monta de novo o que passou de `refreshAfter` (so as redes que a revisao mostrava). `unchanged`:
    /// o que a revisao mostra continua igual (as mesmas redes, as mesmas contagens, a taxa dentro da mostrada); falso, a tela
    /// mostra a revisao nova antes de qualquer assinatura.
    public func refreshCancelAll(_ shown: RenewCancelAllPrep, plan: RenewBatchPlan) async -> (prep: RenewCancelAllPrep, unchanged: Bool) {
        let now = deps.now()
        let stale = shown.preps.contains { now.timeIntervalSince($0.combined.createdAt) > Self.refreshAfter }
        guard stale else { return (shown, true) }
        let chains = Set(shown.preps.map(\.network.chain.id))
        var fresh = await prepareCancelAll(plan, only: chains)
        fresh.failed.merge(shown.failed) { new, _ in new }
        fresh.nothingToCancel = Array(Set(fresh.nothingToCancel + shown.nothingToCancel)).sorted()
        guard fresh.preps.count == shown.preps.count else { return (fresh, false) }
        for old in shown.preps {
            // F5: contra o teto que a revisao mostrou (nunca contra o de uma remontagem).
            guard let new = fresh.preps.first(where: { $0.network.chain.id == old.network.chain.id }),
                  new.oneInchCount == old.oneInchCount, new.cowCount == old.cowCount,
                  new.oneInchFee <= shown.shownFee(old.network.chain.id) else { return (fresh, false) }
        }
        // A revisao nao muda: o teto mostrado segue o mesmo.
        fresh.shownFees = shown.shownFees
        return (fresh, true)
    }

    /// Assina os cancelamentos de todas as redes numa confirmacao so e os envia, rede a rede ao mesmo tempo.
    public func executeCancelAll(_ all: RenewCancelAllPrep) async -> RenewCancelAllResult {
        let preps = all.preps.filter { networks[$0.network.chain.id] != nil }
        guard !preps.isEmpty else { return .done([:]) }
        guard !preps.contains(where: { $0.combined.isExpired(now: deps.now()) }) else { return .expired }
        let epoch = await deps.sessionEpoch()
        for prep in preps { await deps.cancelProgress(RenewCancelProgress(chainID: prep.network.chain.id, stage: .signing)) }
        let signed: [UUID: [SignedTransaction]]
        var results: [String: RenewCancelResult] = [:]
        let (outcome, mismatched) = await signManyChecked(preps.map(\.combined))
        switch outcome {
        case .signed(let map): signed = map
        case .cancelled: return .notSigned(nil)
        case .failed(let text): return .notSigned(text)
        }
        guard !signed.isEmpty else { return .expired }
        let sent = await withTaskGroup(of: (String, RenewCancelResult).self) { group in
            for prep in preps {
                guard let signatures = signed[prep.combined.id] else { continue }
                group.addTask { (prep.network.chain.id, await sendCancel(prep, signed: signatures, epoch: epoch)) }
            }
            var out = [String: RenewCancelResult]()
            for await (chain, result) in group { out[chain] = result }
            return out
        }
        for prep in preps {
            results[prep.network.chain.id] = sent[prep.network.chain.id]
                ?? (mismatched.contains(prep.combined.id) ? .notSigned(Self.signaturesMismatch) : .expired)
        }
        return .done(results)
    }

    /// A confirmacao de varios planos: `signAll` do app (uma confirmacao), ou, sem ele, uma por plano (o dono que desiste da
    /// primeira para tudo; da seguinte em diante, as ja assinadas seguem).
    func signMany(_ plans: [SigningPlan]) async -> RenewSignAllResult {
        await signManyChecked(plans).result
    }

    /// `signMany`, e os planos assinados cujas assinaturas nao conferem (o numero de transacoes): a rede deles diz o motivo
    /// de verdade (`signaturesMismatch`), e nao "venceu" (auditoria do delta, 16/12/2026).
    func signManyChecked(_ plans: [SigningPlan]) async -> (result: RenewSignAllResult, mismatched: Set<UUID>) {
        if let signAll = deps.signAll {
            let result = await signAll(plans)
            if case .signed(let map) = result {
                // Cada plano com o numero certo de assinaturas; o que nao confere nao sai.
                let kept = map.filter { id, items in plans.first { $0.id == id }?.transactions.count == items.count }
                let mismatched = Set(map.keys).subtracting(kept.keys)
                // Auditoria de 16/12/2026: assinado e nada conferiu: o motivo de verdade, e nao "venceu" (a tela voltaria a
                // revisao sem fim). O mapa vazio de verdade (todos vencidos antes de assinar) continua `expired`.
                if kept.isEmpty, !map.isEmpty { return (.failed(Self.signaturesMismatch), mismatched) }
                return (.signed(kept), mismatched)
            }
            return (result, [])
        }
        var map: [UUID: [SignedTransaction]] = [:]
        for plan in plans {
            switch await deps.sign(plan) {
            case .signed(let items): map[plan.id] = items
            case .cancelled: return (map.isEmpty ? .cancelled : .signed(map), [])
            case .failed(let text): return (map.isEmpty ? .failed(text) : .signed(map), [])
            }
        }
        return (.signed(map), [])
    }

    // MARK: Provas de todas

    /// Uma passada da espera em todas as redes, ao mesmo tempo.
    public func pollAll(_ olds: [String: [String]]) async -> [String: RenewWaitStatus] {
        let chains = olds.filter { !$0.value.isEmpty }
        return await withTaskGroup(of: (String, RenewWaitStatus).self) { group in
            for (chain, ids) in chains { group.addTask { (chain, await poll(chainID: chain, oldOrderIDs: ids)) } }
            var out = [String: RenewWaitStatus]()
            for await (chain, status) in group { out[chain] = status }
            return out
        }
    }

    /// Le as provas de todas as redes de `proofInterval` em `proofInterval` ate nenhuma esperar, ou ate `ceiling`. `onPass`
    /// recebe o relatorio de cada passada (para a tela); devolve falso para parar (a tela fechou).
    public func awaitProofs(_ olds: [String: [String]], ceiling: TimeInterval = proofCeiling,
                            onPass: @Sendable (RenewProofsReport) async -> Bool = { _ in true }) async -> RenewProofsReport {
        let start = deps.now()
        var current = olds.filter { !$0.value.isEmpty }
        var report = RenewProofsReport()
        // F7: as prontas ficam prontas (a montagem le a prova de novo antes de criar); a passada seguinte so le as que esperam.
        var readySoFar: [String: [String]] = [:]
        // Auditoria 2 de 17/12/2026, item 1: enquanto a rede confirma os cancelamentos (tempo parado para o dono), os termos da
        // taxa da 1inch das ordens novas destes registros sao lidos e guardados para a rodada (`warmCreates`). Sem isso, a
        // montagem no toque lia ~16 deles nos 25 s do prazo, e 100 linhas da 1inch pediam 6 ou 7 confirmacoes. So leitura; com
        // teto zero (a passada do toque), nada. Sai daqui (fim, teto, tela fechada): o que faltava fica para a montagem.
        let flag = RenewWarmFlag()
        var warmTask: Task<Void, Never>?
        if ceiling > 0 {
            let creates = await createsOf(current)
            if creates.values.contains(where: { $0.contains { $0.venue != .cow } }) {
                warmTask = Task { await flag.finish(await warm(creates)) }
            } else {
                await flag.finish(RenewFeeWarmth())
            }
        } else {
            await flag.finish(RenewFeeWarmth())
        }
        defer { warmTask?.cancel() }
        while true {
            // F7: a tela fechou (a tarefa cancelada): para, e os registros ficam para a retomada.
            if Task.isCancelled { return report }
            let statuses = await pollAll(current)
            report.waiting = [:]
            report.cowStillOpen = [:]
            for (chain, status) in statuses {
                readySoFar[chain, default: []] += status.ready.filter { id in
                    !(readySoFar[chain] ?? []).contains { $0.lowercased() == id.lowercased() }
                }
                report.waiting[chain] = status.waiting
                if !status.cowStillOpen.isEmpty { report.cowStillOpen[chain] = status.cowStillOpen }
                for (old, notice) in status.gone { report.gone[old.lowercased()] = notice }
                for (uid, hash) in status.converted { report.converted[uid.lowercased()] = hash }
                report.dropPending += status.dropPending
                let goneIDs = Set(status.gone.keys.map { $0.lowercased() })
                let readyIDs = Set((readySoFar[chain] ?? []).map { $0.lowercased() })
                current[chain] = (current[chain] ?? []).compactMap { old in
                    if goneIDs.contains(old.lowercased()) { return nil }
                    let id = status.converted.first { $0.key.lowercased() == old.lowercased() }?.value ?? old
                    return readyIDs.contains(id.lowercased()) ? nil : id
                }
                if current[chain]?.isEmpty == true { current[chain] = nil }
            }
            report.ready = readySoFar.filter { !$0.value.isEmpty }
            report.preparingCreates = !(await flag.done)
            report.waitReason = await Self.warmWaitReason(preparing: report.preparingCreates)
            guard await onPass(report) else { return report }
            if deps.now().timeIntervalSince(start) >= ceiling { return report }
            if report.waitingCount == 0 || current.isEmpty {
                // Item 1: as provas acabaram; a espera segue so pelos termos da taxa, ate o teto, com uma passada para a tela a
                // cada `proofInterval` (de relogio: a tela fechada cancela a tarefa, e o `onPass` falso para).
                while !(await flag.done), deps.now().timeIntervalSince(start) < ceiling, !Task.isCancelled {
                    await flag.wait(upTo: Self.proofInterval)
                    report.preparingCreates = !(await flag.done)
                    report.waitReason = await Self.warmWaitReason(preparing: report.preparingCreates)
                    guard await onPass(report) else { return report }
                }
                report.preparingCreates = false
                report.waitReason = nil
                return report
            }
            await deps.sleep(Self.proofInterval)
            if Task.isCancelled { return report }
        }
    }

    // MARK: A taxa da 1inch antes do toque

    /// Item 2: com os termos ainda sendo lidos e a 1inch respondendo 429 ha pouco, a tela diz que ela esta limitando.
    static func warmWaitReason(preparing: Bool) async -> RenewWaitReason? {
        guard preparing else { return nil }
        return await OneInchRateLimiter.shared.limitedNow() ? .oneInchRateLimited : nil
    }

    /// Auditoria 2 de 17/12/2026, item 1: le e guarda (no `feeCache` deste condutor, por `OneInchFeeCache.lifetime`) os termos
    /// da taxa da 1inch de todas as linhas da 1inch do plano, na vez do lote (`OneInchRateLimiter`, 40 por minuto). Chamar
    /// quando a revisao do cancelamento aparece: o dono le, e as leituras andam nesse tempo. So leitura, nada assina nem envia;
    /// o que ja esta guardado nao e lido de novo, e uma pergunta em curso nao e repetida. Cancelar a tarefa (a tela fechou)
    /// para as leituras. A espera das provas (`awaitProofs`) aquece sozinha as linhas dos registros dela.
    public func warmCreates(_ plan: RenewBatchPlan) async -> RenewFeeWarmth {
        var byChain: [String: [RenewCreate]] = [:]
        for network in plan.networks { byChain[network.chain.id, default: []] += network.creates }
        return await warm(byChain)
    }

    /// O mesmo, pelas antigas de cada rede (os registros gravados: a forma de `awaitProofs` e `prepareCreatesAll`).
    public func warmCreates(olds: [String: [String]]) async -> RenewFeeWarmth {
        await warm(await createsOf(olds))
    }

    func warm(_ creates: [String: [RenewCreate]]) async -> RenewFeeWarmth {
        let networks = self.networks
        return await OneInchFeeCache.$current.withValue(feeCache) {
            await OneInchRateLimiter.$patience.withValue(.patient) {
                await withTaskGroup(of: RenewFeeWarmth.self) { group in
                    for (chain, list) in creates where !list.isEmpty {
                        guard let network = networks[chain] else { continue }
                        group.addTask { await network.warmOneInchFees(list) }
                    }
                    var total = RenewFeeWarmth()
                    for await part in group { total = total + part }
                    return total
                }
            }
        }
    }

    /// As ordens novas dos registros destas antigas (as mesmas que `prepareCreates` monta), por rede.
    func createsOf(_ olds: [String: [String]]) async -> [String: [RenewCreate]] {
        var out: [String: [RenewCreate]] = [:]
        for (chain, ids) in olds where !ids.isEmpty {
            guard let network = networks[chain] else { continue }
            out[chain] = await records(chainID: chain, oldOrderIDs: ids).compactMap { record in
                if case .success(let create) = Self.create(from: record, network: network) { return create }
                return nil
            }
        }
        return out
    }

    // MARK: Criar todas

    /// Monta o bloco seguinte de ordens novas de cada rede, ao mesmo tempo. A falha de uma rede (o saldo das taxas) vem com o
    /// texto, e nao segura as outras.
    public func prepareCreatesAll(ready: [String: [String]], extras: [String: [RenewCreate]]) async -> [String: Result<RenewCreatePrep, RenewRefusalText>] {
        let chains = Set(ready.filter { !$0.value.isEmpty }.keys).union(extras.filter { !$0.value.isEmpty }.keys)
        return await withTaskGroup(of: (String, Result<RenewCreatePrep, RenewRefusalText>).self) { group in
            for chain in chains {
                group.addTask {
                    do {
                        return (chain, .success(try await prepareCreates(chainID: chain, oldOrderIDs: ready[chain] ?? [], extras: extras[chain] ?? [])))
                    } catch {
                        let text = (error as? LocalizedError)?.errorDescription ?? ""
                        return (chain, .failure(RenewRefusalText(text.isEmpty ? Self.balanceUnknown : text)))
                    }
                }
            }
            var out = [String: Result<RenewCreatePrep, RenewRefusalText>]()
            for await (chain, result) in group { out[chain] = result }
            return out
        }
    }

    /// O que a revisao das ordens novas mostra de cada ordem montada (pelo `rowID` minusculo): os avisos do plano, a marca que
    /// ela pede, e se sai separada da 1inch (F3). A remontagem no toque compara isto (`reviewDiffers`).
    ///
    /// Pentest de 16/12/2026, F4: tambem quantas transacoes cada ordem assina e cada autorizacao (o token, o contrato e o
    /// valor exato, `approvals`): uma autorizacao que aparece ou muda de valor e revisao nova. E, na chave `reviewCostKey`, a
    /// soma do custo maximo de execucao do bloco (o teto da revisao e ela com folga de 25%, `shownFee`).
    public static let reviewCostKey = "*cost"

    public static func reviewFacts(_ prep: RenewCreatePrep) -> [String: [String]] {
        var facts: [String: [String]] = [:]
        var cost = BigUInt()
        for item in prep.plans.planned {
            let row = item.create.rowID.lowercased()
            var list = item.plan.review.warnings.filter(\.shownInReview).map { "\($0)" }
            if let ack = item.plan.review.acknowledgement { list.append("ack:" + ack) }
            if prep.unpaired.contains(row) { list.append("unpaired") }
            // Re-auditoria: o que a linha mostra (valor, minimo, moedas, livros) tambem e fato da revisao.
            list.append(identityFact(item.create))
            // Auditoria final de 16/12/2026: de cada ordem assinada, quem recebe e o prazo (em dias, como a revisao mostra).
            list += orderFacts(item.plan)
            // Auditoria 2 de 17/12/2026, item 1: a extensao assinada de cada ordem da 1inch (os termos da taxa, guardados pela
            // rodada): uma remontagem com termos novos e revisao nova (`changedSinceShown`).
            list += extensionFacts(item.plan)
            list.append("tx:\(item.plan.transactions.count)")
            for approval in approvals(item.plan) {
                list.append("approve:\(Hex.encode(approval.token.bytes)):\(Hex.encode(approval.spender.bytes)):\(approval.amount)")
            }
            facts[row] = list
            cost = item.plan.transactions.compactMap { $0 as? EVMTransaction }.reduce(cost) { $0 + $1.maxExecutionCost }
        }
        facts[reviewCostKey] = ["\(cost)"]
        return facts
    }

    /// O que a linha mostra na revisao: o valor vendido, o minimo, as moedas e os livros.
    public static func identityFact(_ create: RenewCreate) -> String {
        "row:\(create.amountIn)|\(create.minimumOut)|\(create.sell.id)|\(create.buy.id)|\(create.venue.rawValue)"
    }

    /// Das ordens que o plano assina (as mensagens EIP-712): quem recebe a compra e o prazo, em dias inteiros a partir da
    /// montagem (a CoW: `validTo`; a 1inch: a expiracao de `makerTraits`). "order:<receiver>|<dias>d".
    public static func orderFacts(_ plan: SigningPlan) -> [String] {
        plan.transactions.compactMap { $0 as? EIP712ValidatedMessage }.compactMap { message -> String? in
            let m = message.typedData.message
            func text(_ key: String) -> String? {
                switch m[key] { case .string(let v)?, .number(let v)?: return v; default: return nil }
            }
            guard let receiver = text("receiver")?.lowercased() else { return nil }
            let deadline: UInt64
            if let validTo = text("validTo").flatMap({ UInt64($0) }) {
                deadline = validTo
            } else if let traits = text("makerTraits").flatMap({ BigUInt(decimal: $0) }) {
                deadline = OneInchProtocol.expiration(ofTraits: traits)
            } else {
                return "order:\(receiver)|?"
            }
            let days = Int(((Double(deadline) - plan.createdAt.timeIntervalSince1970) / 86_400).rounded())
            return "order:\(receiver)|\(days)d"
        }.sorted()
    }

    /// Auditoria 2 de 17/12/2026, item 1: de cada ordem da 1inch que o plano assina, os 160 bits de baixo do `salt`, que sao
    /// keccak(extensao) (`OneInchProtocol.salt`): a FeeTaker, os termos da taxa do `/fee-info` e o dono como recebedor final. A
    /// extensao muda se e so se os termos (ou o dono) mudam; a semente de cima do `salt` muda com a faixa e nao entra.
    /// "ext:<hex de 40>".
    public static func extensionFacts(_ plan: SigningPlan) -> [String] {
        plan.transactions.compactMap { $0 as? EIP712ValidatedMessage }.compactMap { message -> String? in
            let m = message.typedData.message
            guard m["makerTraits"] != nil else { return nil }
            let text: String
            switch m["salt"] { case .string(let v)?, .number(let v)?: text = v; default: return nil }
            guard let salt = BigUInt(decimal: text), let bytes = salt.bigEndianBytes(padTo: 32) else { return nil }
            return "ext:" + Hex.encode(Array(bytes.suffix(20)))
        }.sorted()
    }

    /// A ordem de uma linha que a revisao mostrava pendente pode entrar sem revisao nova: quem recebe e o dono (a CoW) ou o
    /// FeeTaker da 1inch (que repassa ao dono), e o prazo e o da linha (`validFor`, em dias; a gemea, o da que fica).
    static func pendingOrderFactAllowed(_ fact: String, create: RenewCreate) -> Bool {
        let body = fact.dropFirst("order:".count).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard body.count == 2 else { return false }
        let owner = (try? EVMEngineSupport.account(create.account, chain: create.chain))?.address
        let allowed = [owner.map { "0x" + Hex.encode($0.bytes) }, "0x" + Hex.encode(OneInchProtocol.feeTaker.bytes)].compactMap { $0 }
        guard allowed.contains(body[0]) else { return false }
        guard let validFor = create.validFor else { return body[1] != "?" }
        return body[1] == "\(Int((validFor / 86_400).rounded()))d"
    }

    /// Uma autorizacao (`approve`) que o plano assina: o token, o contrato autorizado e o valor exato.
    public struct Approval: Sendable, Equatable {
        public let token: EVMAddress
        public let spender: EVMAddress
        public let amount: BigUInt
    }

    /// As autorizacoes do plano, lidas das transacoes que serao assinadas (`approve(address,uint256)`).
    public static func approvals(_ plan: SigningPlan) -> [Approval] {
        plan.transactions.compactMap { $0 as? EVMTransaction }.compactMap { transaction in
            let data = transaction.data
            guard data.count == 68, Array(data.prefix(4)) == Array(ERC20.approveFunction.selector),
                  let spender = EVMAddress(bytes: Array(data[16..<36])),
                  let amount = try? ERC20.decodeUInt256(Array(data[36..<68])) else { return nil }
            return Approval(token: transaction.to, spender: spender, amount: amount)
        }
    }

    /// Auditoria de 17/12/2026, M2: uma autorizacao do bloco e a linha que a assina.
    public struct BlockApproval: Sendable, Equatable {
        public let rowID: String
        public let approval: Approval
    }

    /// M2: todas as autorizacoes do bloco desta rede, na ordem do envio, para a revisao lista-las fora da lista recolhida.
    public static func blockApprovals(_ prep: RenewCreatePrep) -> [BlockApproval] {
        prep.plans.planned.flatMap { item in approvals(item.plan).map { BlockApproval(rowID: item.create.rowID, approval: $0) } }
    }

    /// A autorizacao desta linha cobre mais que o que ela vende (build 27, 17/12/2026)? A autorizacao e uma por token e por
    /// contrato, no valor exato da soma de todas as ordens abertas da carteira nesse livro vendendo o token, as novas do lote
    /// inclusive (`EVMTradeEngine`, `openTotal`), e so a primeira ordem de cada token a assina: debaixo dela, o valor parecia
    /// ser o que aquela ordem autorizava. Do token vendido pela linha e acima do valor dela: o texto do total
    /// (`approvalTotalText`); igual, o de sempre.
    public static func approvalIsBookTotal(_ approval: Approval, row create: RenewCreate) -> Bool {
        guard case .token(let contract) = create.sell.kind,
              contract.lowercased() == "0x" + Hex.encode(approval.token.bytes).lowercased() else { return false }
        return approval.amount > create.amountIn
    }

    /// "Autorização: exatos 66.497.812,30 SHIB no total, a soma de todas as suas ordens abertas de SHIB neste livro; nunca
    /// ilimitada". `amount`: o valor com o simbolo, escrito pelo app.
    public static func approvalTotalText(amount: String, symbol: String) -> String {
        kitText("Autorização: exatos \(amount) no total, a soma de todas as suas ordens abertas de \(symbol) neste livro; nunca ilimitada")
    }

    /// A remontagem difere do que a revisao mostrava? `shown`: os fatos de cada ordem montada na revisao (`reviewFacts`).
    /// `pendingShown`: as linhas que a revisao mostrava esperando a prova (sem plano ainda): entram so sem aviso nenhum, com
    /// uma transacao so e sem autorizacao. F4: uma linha que a revisao mostrava montada e sumiu, ou o custo maximo do bloco
    /// acima do teto mostrado (`shownFee` do custo da revisao), tambem e revisao nova.
    static func reviewDiffers(_ fresh: RenewCreatePrep, shown: [String: [String]], pendingShown: Set<String>) -> Bool {
        reviewDiffers(fresh, shown: shown, pendingShown: Dictionary(pendingShown.map { ($0.lowercased(), "") }, uniquingKeysWith: { a, _ in a }))
    }

    /// O mesmo, com o que cada linha pendente mostrava (`identityFact`; vazio: nao conferido). A linha pendente entra sem
    /// revisao nova so com o que ela mostrava, o numero de transacoes das ordens dela (uma; duas nas duas) e, nas duas, a
    /// marca de "as duas podem executar" (que a revisao pede para toda linha nas duas). Qualquer outro fato (aviso,
    /// autorizacao, outro valor) traz a revisao de volta.
    static func reviewDiffers(_ fresh: RenewCreatePrep, shown: [String: [String]], pendingShown: [String: String]) -> Bool {
        var facts = reviewFacts(fresh)
        // Auditoria 3 de 17/12/2026, INFO iv: as extensoes (os termos da taxa da 1inch) que a revisao mostrou em alguma linha.
        let shownExtensions = Set(shown.filter { $0.key != reviewCostKey }.values.flatMap { $0.filter { $0.hasPrefix("ext:") } })
        let cost = facts.removeValue(forKey: reviewCostKey)?.first.flatMap { BigUInt(decimal: $0) } ?? BigUInt()
        if let shownCost = shown[reviewCostKey]?.first.flatMap({ BigUInt(decimal: $0) }) {
            if cost > shownFee(shownCost) { return true }
        } else if cost > 0 {
            return true
        }
        for (row, list) in facts {
            if let before = shown[row] {
                if before != list { return true }
            } else if let identity = pendingShown[row] {
                guard let create = fresh.plans.planned.first(where: { $0.create.rowID.lowercased() == row })?.create else { return true }
                var expected = [identityFact(create), "tx:\(newOrders(create))"]
                if !identity.isEmpty, identity != identityFact(create) { return true }
                var rest = list
                guard rest.filter({ $0.hasPrefix("order:") }).allSatisfy({ pendingOrderFactAllowed($0, create: create) }) else { return true }
                rest.removeAll { $0.hasPrefix("order:") }
                // Item 1 (17/12/2026): a linha pendente nao mostrava extensao nenhuma (nao tinha plano). Auditoria 3, INFO iv: ao
                // entrar no bloco, a extensao dela (os termos da taxa) tem de ser uma das que a revisao mostrou em outra linha;
                // termos que a revisao nunca mostrou (mudaram, ou nenhuma linha da 1inch foi mostrada) sao revisao nova.
                guard rest.filter({ $0.hasPrefix("ext:") }).allSatisfy(shownExtensions.contains) else { return true }
                rest.removeAll { $0.hasPrefix("ext:") }
                if create.venue == .both {
                    guard rest.contains(where: { $0.hasPrefix("ack:") }) else { return true }
                    rest.removeAll { $0.hasPrefix("ack:") }
                }
                expected.sort()
                if rest.sorted() != expected { return true }
            } else {
                return true
            }
        }
        for row in shown.keys where row != reviewCostKey && facts[row] == nil { return true }
        return false
    }

    /// No toque de "Criar": o bloco de cada rede montado ha mais que `refreshAfter` e montado de novo (os termos da taxa da
    /// 1inch ja guardados, `feeCache`, deixam isto em segundos), com as mesmas linhas.
    public func refreshCreatesAll(_ preps: [RenewCreatePrep], extras: [String: [RenewCreate]]) async -> [String: Result<RenewCreatePrep, RenewRefusalText>] {
        let now = deps.now()
        var out: [String: Result<RenewCreatePrep, RenewRefusalText>] = [:]
        var again: [String: [String]] = [:]
        var againExtras: [String: [RenewCreate]] = [:]
        for prep in preps {
            if let combined = prep.combined, now.timeIntervalSince(combined.createdAt) <= Self.refreshAfter {
                out[prep.chainID] = .success(prep)
                continue
            }
            // Pentest de 16/12/2026, F1: a remontagem leva TODAS as linhas da montagem (as montadas, as recusadas, as de fora
            // por falta de prova e as que ficaram para o bloco seguinte), cada uma uma vez: antes, as gemeas sem antiga
            // entravam duas vezes (as montadas mais `extras`, que ja as trazia), e o resto do bloco era esquecido.
            let isExtra = { (create: RenewCreate) in create.replacesCoW == nil && create.replacesOneInch == nil }
            let extraRows = Set((prep.plans.planned.map(\.create) + prep.plans.refused.map(\.create) + prep.remainingExtras
                                 + (extras[prep.chainID] ?? [])).filter(isExtra).map { $0.rowID.lowercased() })
            var rows: [String] = []
            for row in prep.plans.planned.map(\.create).filter({ !isExtra($0) }).map(\.rowID)
                + prep.plans.refused.map(\.create).filter({ !isExtra($0) }).map(\.rowID)
                + prep.excluded.map(\.create.rowID).filter({ !extraRows.contains($0.lowercased()) })
                + prep.waiting + prep.remaining where !rows.contains(where: { $0.lowercased() == row.lowercased() }) {
                rows.append(row)
            }
            var keptExtras: [RenewCreate] = []
            for extra in prep.plans.planned.map(\.create) + prep.plans.refused.map(\.create) + prep.remainingExtras + (extras[prep.chainID] ?? [])
            where isExtra(extra) && !keptExtras.contains(where: { $0.rowID.lowercased() == extra.rowID.lowercased() }) {
                keptExtras.append(extra)
            }
            again[prep.chainID] = rows
            againExtras[prep.chainID] = keptExtras
        }
        guard !again.isEmpty else { return out }
        let fresh = Self.carryingShown(from: preps, into: await prepareCreatesAll(ready: again, extras: againExtras))
        out.merge(fresh) { _, new in new }
        return out
    }

    /// N4: o que a revisao mostrou de cada rede (`RenewCreatePrep.shown`) passa para o bloco remontado da mesma rede.
    public static func carryingShown(from shownPreps: [RenewCreatePrep],
                                     into fresh: [String: Result<RenewCreatePrep, RenewRefusalText>]) -> [String: Result<RenewCreatePrep, RenewRefusalText>] {
        fresh.mapValues { result in
            guard case .success(var prep) = result, let old = shownPreps.first(where: { $0.chainID == prep.chainID }) else { return result }
            prep.shown = old.shown
            return .success(prep)
        }
    }

    /// Assina as ordens novas de todas as redes numa confirmacao so e envia, rede a rede ao mesmo tempo.
    public func executeCreatesAll(_ preps: [RenewCreatePrep]) async -> RenewCreateAllResult {
        let ready = preps.filter { $0.combined != nil && networks[$0.chainID] != nil }
        guard !ready.isEmpty else { return .done([:]) }
        guard !ready.contains(where: { $0.combined!.isExpired(now: deps.now()) }) else { return .expired }
        let epoch = await deps.sessionEpoch()
        let signed: [UUID: [SignedTransaction]]
        let (outcome, mismatched) = await signManyChecked(ready.compactMap(\.combined))
        switch outcome {
        case .signed(let map): signed = map
        case .cancelled: return .notSigned(nil)
        case .failed(let text): return .notSigned(text)
        }
        guard !signed.isEmpty else { return .expired }
        let sent = await withTaskGroup(of: (String, RenewCreateResult).self) { group in
            for prep in ready {
                guard let combined = prep.combined, let signatures = signed[combined.id] else { continue }
                group.addTask {
                    let result = await OneInchRateLimiter.$patience.withValue(.patient) {
                        await sendCreatesPaced(prep, signed: signatures, epoch: epoch)
                    }
                    return (prep.chainID, result)
                }
            }
            var out = [String: RenewCreateResult]()
            for await (chain, result) in group { out[chain] = result }
            return out
        }
        var results: [String: RenewCreateResult] = [:]
        for prep in ready {
            results[prep.chainID] = sent[prep.chainID]
                ?? (prep.combined.map { mismatched.contains($0.id) } == true ? .notSigned(Self.signaturesMismatch) : .expired)
        }
        return .done(results)
    }

    // MARK: Contas e grupos

    /// As trocas do lote ja gravadas desta carteira (de uma rodada anterior, como as do build 26) que a rodada nova adota na
    /// criacao: so as do lote (`batch`), e nenhuma de `excluding` (as que outra tela cuida). Por rede, as antigas.
    public static func adoptable(_ records: [LimitRenewal], wallet: UUID, excluding: Set<String> = []) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for record in LimitReplacements.pending(records, wallet: wallet) where record.replacement?.batch == true {
            guard let old = record.replacement?.oldOrderID, !excluding.contains(old.lowercased()) else { continue }
            out[record.chainID, default: []].append(old)
        }
        return out
    }

    /// Quantas ordens antigas um registro cancela (o par: a da CoW e a da 1inch).
    public static func oldOrders(_ record: LimitRenewal) -> Int {
        guard let replacement = record.replacement else { return 0 }
        return RenewOffchainMarker.isPair(replacement) ? 2 : 1
    }

    /// Quantas ordens uma ordem nova cria (nas duas: duas).
    public static func newOrders(_ create: RenewCreate) -> Int { create.venue == .both ? 2 : 1 }

    /// As linhas de fora agrupadas pelo motivo, na ordem em que cada motivo aparece.
    public static func grouped(_ skipped: [RenewSkip]) -> [RenewSkipGroup] {
        var order: [RenewSkipReason] = []
        var rows: [RenewSkipReason: [String]] = [:]
        for skip in skipped {
            if rows[skip.reason] == nil { order.append(skip.reason) }
            rows[skip.reason, default: []].append(skip.rowID)
        }
        return order.map { RenewSkipGroup(reason: $0, rowIDs: rows[$0] ?? []) }
    }
}

/// Auditoria 2 de 17/12/2026, item 1: o aquecimento da taxa da 1inch em curso na espera das provas.
actor RenewWarmFlag {
    private(set) var done = false
    private(set) var result = RenewFeeWarmth()

    func finish(_ warmth: RenewFeeWarmth) {
        result = warmth
        done = true
    }

    /// Volta quando o aquecimento acaba ou depois de `duration` (de relogio), o que vier antes. Le a marca de 100 em 100 ms.
    nonisolated func wait(upTo duration: Duration) async {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: duration)
        while clock.now < end, !Task.isCancelled, !(await done) {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}
