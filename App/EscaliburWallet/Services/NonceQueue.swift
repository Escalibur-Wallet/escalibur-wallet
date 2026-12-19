import EscaliburChains
import EscaliburEngines
import Foundation

/// Uma transacao EVM transmitida deste aparelho e ainda sem confirmacao.
struct PendingEVMTransaction: Codable, Equatable {
    let nonce: UInt64
    let hash: String
    let sentAt: Date
    /// O ativo que esta transacao tira da conta (o id do `Asset`), na troca, no envio e na ponte: a
    /// proxima transacao do mesmo ativo espera ela confirmar (auditoria de 03/11/2026). nil nas antigas.
    var sells: String? = nil
    /// Saiu pela rota privada (protecao de MEV na Ethereum): os provedores so a veem num bloco, e a poda
    /// espera mais antes de dar por perdida (terceira passada de 03/11/2026). nil nas antigas e na publica.
    var privateRoute: Bool? = nil
    /// A rede conhecia a transacao na ultima poda (no mempool de um provedor). nil ou false: ainda nao vista,
    /// e a conta nao monta outra por cima (quarta passada da auditoria de 03/11/2026).
    var seen: Bool? = nil
    /// Dois operadores ja a viram numa poda, e isso nao volta atras: a que ja foi vista so sai por um bloco, por
    /// dois sem ela depois de perguntar a todos ou depois de 3 horas (sexta passada da auditoria de 03/11/2026).
    var everSeen: Bool? = nil
    /// A ultima poda em que uma de baixo vista a segurou (`NonceQueuePruning.Result.held`, decima passada).
    var heldAt: Date? = nil
    /// A primeira poda em que, segurada antes, deixou de estar (`NonceQueuePruning.Result.released`): o prazo recomeca
    /// dali, e nao da ultima vez em que foi segurada (decima primeira passada).
    var releasedAt: Date? = nil
    /// Prova de inclusao na ultima poda que leu o nonce minerado (`NonceQueuePruning.Result.included`): o nonce dela ja foi
    /// gasto num bloco, e ela nao segura mais a conta nem o ativo. Fica na fila ate o recibo ou os 30 minutos, so para o
    /// planejador explicar um provedor atrasado (08/12/2026).
    var included: Bool? = nil
    /// c-221 (L2): a troca a mercado de uma rota sem prazo na cadeia (`PlanReview.Line.Role.noOnChainDeadline`), na ultima
    /// transacao do plano. Tirada da fila por uma de baixo perdida, vira a marca `StuckSwap`. nil nas outras e nas antigas.
    var noDeadlineSwap: Bool? = nil
}

/// A fila local de nonces EVM, por carteira, rede e conta (auditoria 2, M1 dos motores).
///
/// Sem ela, o planejador exige que as duas fontes da rede concordem no nonce, e um
/// segundo envio logo depois do primeiro pode esbarrar num provedor que ainda nao viu
/// a transacao. Com ela, o planejador sabe o que este aparelho ja transmitiu. O perigo
/// e o contrario, uma entrada velha: a transacao que a rede descartou faria o proximo
/// plano usar um nonce que nunca executa. Por isso a fila e podada antes de cada plano
/// e esquecida quando o motor diz que ela esta a frente da rede.
@MainActor
enum NonceQueue {
    nonisolated static func key(wallet: UUID, chain: Chain, address: String) -> String {
        "\(wallet.uuidString)|\(chain.id)|\(address.lowercased())"
    }

    /// A fila para um pedido: nil fora da EVM ou sem transacao em transito. Os nonces
    /// vao consecutivos, terminando em `nextNonce - 1`, como o contrato pede.
    static func queue(_ session: AppSession, wallet: UUID, chain: Chain, address: String) -> PendingNonceQueue? {
        guard chain.family == .evm,
              let entries = session.metadata.pendingEVM?[key(wallet: wallet, chain: chain, address: address)], !entries.isEmpty
        else { return nil }
        return PendingNonceQueue.trailingRun(entries.map { ($0.nonce, $0.hash) })
    }

    /// Anota as transacoes EVM de um plano ANTES de ele ser transmitido.
    ///
    /// Devolve se ficou gravado (B3, revisao final de 08/12/2026); `true` tambem quando nao ha o que anotar (fora da EVM, plano
    /// sem transacao na cadeia). Antes a gravacao recusada era engolida (`try?`): a transacao saia sem estar na fila, e o plano
    /// seguinte, sem saber dela, reusava o nonce ou lia o saldo de antes. Com `false`, nada ficou na memoria nem no disco, e
    /// quem chama NAO transmite.
    @discardableResult
    static func record(_ session: AppSession, wallet: UUID, chain: Chain, address: String, plan: SigningPlan, signed: [SignedTransaction],
                       sells: String? = nil, privately: Bool = false) -> Bool {
        guard chain.family == .evm, plan.transactions.count == signed.count else { return true }
        let now = Date()
        let key = key(wallet: wallet, chain: chain, address: address)
        // "Enviar de novo" dos mesmos bytes: a que a rede ja viu continua vista (setima passada de 03/11/2026).
        let old = session.metadata.pendingEVM?[key] ?? []
        var fresh = zip(plan.transactions, signed).compactMap { transaction, signature -> PendingEVMTransaction? in
            guard let evm = transaction as? EVMTransaction else { return nil }
            let wasSeen = old.contains { $0.hash == signature.id && ($0.everSeen == true || $0.seen == true) }
            return PendingEVMTransaction(nonce: evm.nonce, hash: signature.id, sentAt: now, sells: sells, privateRoute: privately ? true : nil,
                                         everSeen: wasSeen ? true : nil)
        }
        // c-221 (L2): a troca de uma rota sem prazo na cadeia, marcada na ultima transacao (a troca, depois da autorizacao).
        if plan.review.kind == .swap, plan.review.lines.contains(where: { $0.role == .noOnChainDeadline }),
           let last = fresh.indices.max(by: { fresh[$0].nonce < fresh[$1].nonce }) {
            fresh[last].noDeadlineSwap = true
        }
        guard !fresh.isEmpty else { return true }
        let before = session.metadata.pendingEVM
        var all = before ?? [:]
        let kept = (all[key] ?? []).filter { old in !fresh.contains { $0.nonce == old.nonce } }
        all[key] = kept + fresh
        session.metadata.pendingEVM = all
        return saved(session, restoring: before)
    }

    /// Grava; recusada (travado, disco), a fila volta ao que era e o resultado diz.
    private static func saved(_ session: AppSession, restoring before: [String: [PendingEVMTransaction]]?) -> Bool {
        do {
            try session.persist()
            return true
        } catch {
            session.metadata.pendingEVM = before
            return false
        }
    }

    /// Anota a transacao que remove a delegacao EIP-7702 (`EVMDelegationRevokeEngine.broadcast`): o plano dela tem duas
    /// etapas e uma transacao so, que nao e um `EVMTransaction`.
    /// Devolve se ficou gravado, como a de cima.
    @discardableResult
    static func record(_ session: AppSession, wallet: UUID, chain: Chain, address: String, nonce: UInt64, hash: String, privately: Bool) -> Bool {
        guard chain.family == .evm else { return true }
        let key = key(wallet: wallet, chain: chain, address: address)
        let before = session.metadata.pendingEVM
        var all = before ?? [:]
        let kept = (all[key] ?? []).filter { $0.nonce != nonce }
        all[key] = kept + [PendingEVMTransaction(nonce: nonce, hash: hash, sentAt: Date(), privateRoute: privately ? true : nil)]
        session.metadata.pendingEVM = all
        return saved(session, restoring: before)
    }

    /// A remocao da delegacao que o operador recusou de vez (`EVMDelegationRevokeEngine.BroadcastFailure.maybeSent` false):
    /// anotada antes de transmitir, sai da fila. A que pode ter chegado a rede fica (revisao de 08/12/2026, B1).
    static func forget(_ session: AppSession, wallet: UUID, chain: Chain, address: String, hash: String) {
        let key = key(wallet: wallet, chain: chain, address: address)
        guard var entries = session.metadata.pendingEVM?[key] else { return }
        entries.removeAll { $0.hash.lowercased() == hash.lowercased() }
        session.metadata.pendingEVM?[key] = entries.isEmpty ? nil : entries
        try? session.persist()
    }

    /// Tira da fila o que a rede ja confirmou ou recusou num bloco, o que esta pendente ha tempo demais e
    /// o que a rede nao conhece depois do prazo de propagacao, com tudo acima, salvo a de nonce ja minerado, que sai
    /// sozinha (`NonceQueuePruning`, a
    /// mesma regra do Android). Leitura que falha: a entrada fica, a nao ser que esteja velha.
    static func prune(_ session: AppSession, wallet: UUID, chain: Chain, address: String) async {
        let key = key(wallet: wallet, chain: chain, address: address)
        guard chain.family == .evm, let entries = session.metadata.pendingEVM?[key], !entries.isEmpty,
              let engine = SendEngines.engine(for: chain) else { return }
        // Uma leitura por poda: o que esta abaixo do nonce minerado sai sem depender do recibo antigo (bug de 14/11/2026).
        // Com o menor nonce da fila: a prova de inclusao so e gravada quando o nonce minerado passou dele (B3).
        let mined = await engine.minedNonce(chain: chain, from: address, above: NonceQueuePruning.lowestNonce(entries.map(\.nonce)))
        let result = await NonceQueuePruning.pruned(
            entries.map {
                NonceQueuePruning.Entry(nonce: $0.nonce, hash: $0.hash, sentAt: $0.sentAt, privateRoute: $0.privateRoute == true,
                                        wasSeen: $0.everSeen == true || $0.seen == true, heldAt: $0.heldAt, releasedAt: $0.releasedAt)
            },
            minedNonce: mined,
            settled: { entry in
                if case .pending = await engine.status(entry.hash, chain: chain) { return false }
                return true
            },
            known: { await engine.sighting($0.hash, chain: chain, from: address, nonce: $0.nonce) })
        // So muda o que foi conferido aqui, pelo hash e pela hora do envio: um envio anotado durante as
        // leituras fica, e um "Enviar de novo" dos mesmos bytes tambem (antes a poda o apagava pelo hash).
        // Travado no meio, nada e gravado; a proxima poda refaz (caca de bugs de 25/10/2026).
        let checked = Set(entries.map { "\($0.hash)|\($0.sentAt.timeIntervalSince1970)" })
        let agoraDaPoda = Date()
        // Sem o nonce minerado lido agora, a marca `included` gravada so segue com a prova ainda viva em memoria (B2).
        let proven = result.minedRead ? true : await engine.inclusionProven(chain: chain, from: address)
        // Parada no meio (a troca de carteira cancela a leitura dela, re-auditoria de 17/12/2026): as leituras canceladas nao
        // sao resposta, e nada e gravado; a proxima poda refaz.
        guard !Task.isCancelled, session.phase == .unlocked, var current = session.metadata.pendingEVM?[key] else { return }
        let before = current
        // A que outra transacao da conta substituiu (o numero dela foi gasto por outra, e nenhum operador conhece o hash): a
        // linha da Atividade deixa de dizer "Pendente" (B1). So a conferida aqui, que sai da fila nesta poda.
        for entry in current where result.replaced.contains(entry.hash) && checked.contains("\(entry.hash)|\(entry.sentAt.timeIntervalSince1970)") {
            ActivityFeed.shared.settleSent(hash: entry.hash, wallet: wallet, status: .failed(NonceQueuePruning.replacedText))
        }
        // c-221 (L2): a troca sem prazo na cadeia que sai so porque uma de baixo se perdeu continua assinada: a marca e o aviso.
        let stuck = current.filter {
            $0.noDeadlineSwap == true && result.droppedAbove.contains($0.hash) && checked.contains("\($0.hash)|\($0.sentAt.timeIntervalSince1970)")
        }.map { StuckSwap(wallet: wallet, chainID: chain.id, address: address, hash: $0.hash, at: agoraDaPoda) }
        let stuckBefore = session.metadata.stuckSwaps
        if !stuck.isEmpty { session.metadata.stuckSwaps = StuckSwaps.adding(stuck, to: stuckBefore, now: agoraDaPoda) }
        current.removeAll { result.gone.contains($0.hash) && checked.contains("\($0.hash)|\($0.sentAt.timeIntervalSince1970)") }
        for index in current.indices where checked.contains("\(current[index].hash)|\(current[index].sentAt.timeIntervalSince1970)") {
            // A vista de antes desta versao (so `seen`) tambem fica marcada, antes de `seen` mudar (setima passada).
            let vista = result.seen.contains(current[index].hash)
            if vista || current[index].seen == true { current[index].everSeen = true }
            current[index].seen = vista
            if result.held.contains(current[index].hash) {
                current[index].heldAt = agoraDaPoda
                current[index].releasedAt = nil
            }
            if result.released.contains(current[index].hash) { current[index].releasedAt = agoraDaPoda }
            // A prova de inclusao e a de agora quando o nonce minerado foi lido; sem a leitura, a marca de antes so fica
            // enquanto a prova da conta ainda vale em memoria (`NonceQueuePruning.includedMark`).
            current[index].included = NonceQueuePruning.includedMark(
                before: current[index].included, hash: current[index].hash, result: result, proven: proven)
        }
        guard current != before || session.metadata.stuckSwaps != stuckBefore else { return }
        session.metadata.pendingEVM?[key] = current.isEmpty ? nil : current
        try? session.persist()
    }

    /// Uma transacao deste aparelho nesta conta que a rede ainda nao viu (ler depois de `prune`): a proxima
    /// nao monta, de nenhum ativo, em vez de pular o nonce dela ou reusar o de uma transacao viva. Vale para a
    /// rota privada ate ela sair num bloco (quarta passada da auditoria de 03/11/2026).
    static func unseen(_ session: AppSession, wallet: UUID, chain: Chain, address: String) -> Bool {
        guard chain.family == .evm else { return false }
        return session.metadata.pendingEVM?[key(wallet: wallet, chain: chain, address: address)]?
            .contains { $0.seen != true && NonceQueuePruning.holds(included: $0.included) } == true
    }

    /// A poda de todas as contas desta carteira com transacao na fila: ao voltar para a carteira (`Portfolio.refresh`), a
    /// transacao que confirmou com o app fechado ou em outra tela deixa de segurar sem o dono abrir um envio (08/12/2026).
    static func pruneAll(_ session: AppSession, wallet: UUID) async {
        let prefix = wallet.uuidString + "|"
        for key in (session.metadata.pendingEVM ?? [:]).keys.sorted() where key.hasPrefix(prefix) {
            guard !Task.isCancelled else { return }
            let parts = key.split(separator: "|").map(String.init)
            guard parts.count == 3, let chain = Chain.find(parts[1]), session.phase == .unlocked,
                  let address = session.metadata.pendingEVM?[key]?.isEmpty == false ? parts[2] : nil else { continue }
            await prune(session, wallet: wallet, chain: chain, address: address)
        }
    }

    /// O texto enquanto a tela confere sozinha se a transacao anterior ja confirmou (o primeiro minuto do bloqueio).
    static var checkingText: String { String(localized: "Conferindo se a transação anterior já confirmou.") }

    /// O motivo para a tela quando a conta nao pode montar outra transacao agora, ou nil.
    /// `usesNonce`: o plano tem transacao na cadeia. O que so assina (cancelar fora da cadeia, a ordem da CoW sem
    /// autorizacao) nao usa nonce e nao espera a transacao nao vista (quinta passada de 03/11/2026).
    static func blockedReason(_ session: AppSession, wallet: UUID, chain: Chain, address: String, asset: Asset?, usesNonce: Bool = true) -> String? {
        if usesNonce, unseen(session, wallet: wallet, chain: chain, address: address) {
            return String(localized: "Uma transação anterior desta conta ainda não apareceu na rede. O app libera assim que ela aparecer.")
        }
        if let asset, sellsInFlight(session, wallet: wallet, chain: chain, address: address, asset: asset.id) {
            return String(localized: "Uma transação anterior com \(asset.symbol) ainda não confirmou. O app libera assim que ela confirmar.")
        }
        return nil
    }

    /// c-220: o aviso em cautela da troca a mercado na EVM, que nunca e bloqueada pela fila (`EVMQueueWarningText`, o mesmo do
    /// Android). `usesNonce`: o plano tem transacao na cadeia (no formulario, sem plano, sim).
    static func swapWarning(_ session: AppSession, wallet: UUID, chain: Chain, address: String, asset: Asset?, usesNonce: Bool = true) -> String? {
        guard chain.family == .evm else { return nil }
        let inFlight = asset.flatMap { asset in
            sellsInFlight(session, wallet: wallet, chain: chain, address: address, asset: asset.id)
                ? (symbol: asset.symbol, native: asset.id == Asset.native(chain).id) : nil
        }
        return EVMQueueWarningText.text(unseen: usesNonce && unseen(session, wallet: wallet, chain: chain, address: address), inFlight: inFlight)
    }

    /// c-221 (L2): o aviso da troca antiga sem prazo que a poda tirou e que ainda pode executar (`StuckSwaps`), ou nil.
    static func stuckSwapWarning(_ session: AppSession, wallet: UUID, chain: Chain, address: String, now: Date = Date()) -> String? {
        guard chain.family == .evm else { return nil }
        return StuckSwaps.warning(session.metadata.stuckSwaps, wallet: wallet, chainID: chain.id, address: address, now: now)
    }

    /// c-221 (L2): as marcas desta conta cujo hash ja saiu num bloco saem (e as vencidas, de todas). Leitura que falha: fica.
    static func settleStuckSwaps(_ session: AppSession, wallet: UUID, chain: Chain, address: String) async {
        let markers = StuckSwaps.of(session.metadata.stuckSwaps, wallet: wallet, chainID: chain.id, address: address)
        guard chain.family == .evm, let engine = SendEngines.engine(for: chain) else { return }
        var mined = Set<String>()
        for marker in markers {
            if case .pending = await engine.status(marker.hash, chain: chain) { continue }
            mined.insert(marker.hash)
        }
        guard !Task.isCancelled, session.phase == .unlocked else { return }
        let next = StuckSwaps.removing(mined, from: session.metadata.stuckSwaps)
        guard next != session.metadata.stuckSwaps else { return }
        session.metadata.stuckSwaps = next
        try? session.persist()
    }

    /// Uma transacao deste aparelho que tira `asset` desta conta ainda nao confirmou (ler depois de
    /// `prune`). O saldo e a autorizacao que o plano le ainda contam o que ela vai tirar: a nova do mesmo
    /// ativo reverteria na rede, cobrando a taxa (auditoria de 03/11/2026). Na moeda da rede, qualquer
    /// uma conta: toda transacao paga o gas nela (terceira passada de 03/11/2026).
    static func sellsInFlight(_ session: AppSession, wallet: UUID, chain: Chain, address: String, asset: String) -> Bool {
        guard chain.family == .evm, let entries = session.metadata.pendingEVM?[key(wallet: wallet, chain: chain, address: address)] else { return false }
        let holding = entries.filter { NonceQueuePruning.holds(included: $0.included) }
        return asset == Asset.native(chain).id ? !holding.isEmpty : holding.contains { $0.sells == asset }
    }
}

/// Os envios fora da EVM transmitidos sem resposta certa da rede (`UnsureSend`; a regra, no Kit, e a mesma do Android,
/// onde isto e o `EnviosSemResposta`). Gravado antes de os bytes sairem, tirado quando a transmissao responde. Enquanto
/// fica: a Atividade mostra a linha em "Pendentes" e, ate a rede conhecer a transacao, a conta nao monta outro envio nesta
/// rede. Antes, travar, fechar a tela do envio sem resposta ou o sistema matar o app apagava o unico rastro, e o dono
/// podia pagar duas vezes (pentest de 17/11/2026).
@MainActor
enum UnsureSendLedger {
    /// A nota da linha na Atividade.
    static var note: String { String(localized: "Sem resposta da rede") }

    /// Grava o registro antes de os bytes sairem. false: nao gravou (o app travou no meio, a gravacao falhou, a carteira
    /// saiu) e nao ha um registro deste mesmo envio de antes; quem chama nao transmite.
    static func record(_ session: AppSession, _ send: UnsureSend) -> Bool {
        let before = session.metadata.unsureSends
        // Transmitir de novo os mesmos bytes: o registro de antes segue valendo se o novo nao gravar.
        let already = before?.contains { $0.wallet == send.wallet && $0.chainID == send.chainID && $0.hash == send.hash } == true
        // A carteira removida no meio nao volta a ter rastro.
        guard session.phase == .unlocked, session.metadata.wallets.contains(where: { $0.id == send.wallet }) else { return already }
        session.metadata.unsureSends = UnsureSends.recording(send, in: before ?? [])
        do {
            try session.persist()
        } catch {
            session.metadata.unsureSends = before
            return already
        }
        ActivityFeed.shared.syncUnsure(session, wallet: send.wallet)
        return true
    }

    /// A transmissao respondeu, ou a rede confirmou com a tela aberta: o registro sai. Travado no meio, fica para o destravar.
    static func remove(_ session: AppSession, hash: String, wallet: UUID, chainID: String) {
        session.whenUnlocked { session in
            guard let list = session.metadata.unsureSends else { return }
            let left = UnsureSends.removing(hash: hash, wallet: wallet, chainID: chainID, from: list)
            guard left.count != list.count else { return }
            session.metadata.unsureSends = left.isEmpty ? nil : left
            try? session.persist()
            ActivityFeed.shared.syncUnsure(session, wallet: wallet)
        }
    }

    /// As linhas de "Pendentes" da carteira, para a Atividade.
    static func entries(_ session: AppSession, wallet: UUID) -> [ActivityEntry] {
        (session.metadata.unsureSends ?? []).filter { $0.wallet == wallet && UnsureSends.shown($0) }.map { $0.entry(unanswered: note) }
    }

    /// O motivo para a tela quando a conta tem um envio que a rede ainda nao disse se saiu, ou nil (ler depois de `prune`).
    /// Auditoria de 19/12/2026, L3: a troca sem resposta segurando a conta diz que e uma troca. c-214: com o prazo da transacao
    /// gravado (Solana, XRP Ledger, Stellar), o texto diz quanto ela ainda pode entrar e que o app libera sozinho
    /// (`UnsureBlockText`, o mesmo do Android); a tela que o mostra confere sozinha e o atualiza.
    /// c-218: so para o ENVIO, e so pelos envios sem resposta (`UnsureSends.holdingSends`): a troca nunca e bloqueada, e a troca
    /// sem resposta nao segura nada (regra do dono de 19/12/2026). Para ela, o aviso (`warning`).
    static func blockedReason(_ session: AppSession, wallet: UUID, chain: Chain, address: String) -> String? {
        UnsureBlockText.text(UnsureSends.holdingSends(in: session.metadata.unsureSends ?? [], wallet: wallet, chainID: chain.id, address: address))
    }

    /// c-218: o aviso em cautela, que nao bloqueia nada, quando a conta tem uma troca ou um envio sem resposta que ainda pode
    /// entrar (`UnsureWarningText`, o mesmo do Android): na troca, por qualquer registro; no envio, so pelos de troca.
    static func warning(_ session: AppSession, wallet: UUID, chain: Chain, address: String, action: UnsureWarningText.Action,
                        now: Date = Date()) -> String? {
        guard UnsureSends.applies(to: chain) else { return nil }
        return UnsureWarningText.text(UnsureSends.pending(in: session.metadata.unsureSends ?? [], wallet: wallet, chainID: chain.id, address: address),
                                      action: action, now: now)
    }

    /// Pergunta a rede por cada envio sem resposta da carteira (ou so os de uma conta) e aplica a regra
    /// (`UnsureSends.step`): o confirmado vira envio feito; o que falhou com prova sai (c-214: tambem o que venceu sem entrar,
    /// provado pelo prazo gravado); o que a rede conhece deixa de segurar a conta; o que ela diz nao conhecer, sem essa prova,
    /// sai 30 minutos depois da primeira resposta dessas; sem resposta, nada muda. Travado no meio, nada e gravado, e a
    /// proxima poda refaz.
    static func prune(_ session: AppSession, wallet: UUID, chain: Chain? = nil, address: String? = nil) async {
        let records = (session.metadata.unsureSends ?? []).filter { record in
            record.wallet == wallet && chain.map { $0.id == record.chainID } != false && address.map { $0 == record.address } != false
        }
        var changed = false
        for record in records {
            // Rede que esta versao nao conhece mais, ou sem motor: nao ha a quem perguntar, e so o tempo decide.
            var answer = SendLookup.unknowable
            if let known = Chain.find(record.chainID), let engine = SendEngines.engine(for: known) {
                answer = await engine.lookup(record, chain: known)
            }
            // Parada no meio: a consulta cancelada nao e resposta. O que ja foi conferido antes fica, cada registro inteiro.
            guard !Task.isCancelled else { break }
            let step = UnsureSends.step(record, lookup: answer)
            if case .keep(let same) = step, same == record { continue }
            // Depois da espera: so o registro conferido aqui, com o app ainda destravado. O confirmado sai sempre; o resto, so
            // se ele segue como foi lido (um "Transmitir de novo" durante a leitura refez a hora, e esse e conferido na proxima poda).
            guard session.phase == .unlocked, var list = session.metadata.unsureSends,
                  let index = list.firstIndex(where: { $0.wallet == record.wallet && $0.chainID == record.chainID && $0.hash == record.hash })
            else { continue }
            var traded: [Asset]?
            switch step {
            case .sent:
                list.remove(at: index)
                // O que o envio feito anota (`SendStages.finish`), uma vez so: junto com a saida do registro.
                if let to = record.recipient { session.noteSent(to, chainID: record.chainID, wallet: record.wallet) }
                // Auditoria de 19/12/2026, L3: a troca sem resposta que a rede confirmou e uma troca feita, e nao um envio: nao
                // conta para o pedido de avaliacao, e os dois ativos ficam lembrados (o que a troca anota quando sai).
                if let bought = record.bought {
                    traded = [record.asset, bought]
                } else {
                    session.metadata.settings.completedSends = (session.metadata.settings.completedSends ?? 0) + 1
                }
                // A rede desta carteira le o historico de novo: a linha de verdade entra no lugar da pendente.
                session.metadata.activityFetched?[record.wallet]?[record.chainID] = nil
                ActivityFeed.shared.settleSent(hash: record.hash, wallet: record.wallet, status: .confirmed)
            case .dropped(let reason):
                guard list[index] == record else { continue }
                list.remove(at: index)
                if let reason {
                    ActivityFeed.shared.settleSent(hash: record.hash, wallet: record.wallet, status: .failed(reason))
                } else {
                    ActivityFeed.shared.dropSent(hash: record.hash, wallet: record.wallet)
                }
            case .keep(let updated):
                guard list[index] == record else { continue }
                list[index] = updated
                // A linha que a memoria ainda mostra acompanha o registro; a marca das moedas sai da Atividade, como o envio
                // que a rede nao conhece saia antes.
                if UnsureSends.shown(updated) {
                    ActivityFeed.shared.settleSent(hash: record.hash, wallet: record.wallet, status: updated.entry(unanswered: note).status)
                } else {
                    ActivityFeed.shared.dropSent(hash: record.hash, wallet: record.wallet)
                }
            }
            session.metadata.unsureSends = list.isEmpty ? nil : list
            if let traded { TradedAssets.remember(traded, session: session, wallet: record.wallet) }
            changed = true
        }
        guard changed else { return }
        try? session.persist()
        ActivityFeed.shared.syncUnsure(session, wallet: wallet)
    }
}
