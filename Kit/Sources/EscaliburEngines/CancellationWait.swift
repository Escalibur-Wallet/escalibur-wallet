import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// A edicao de uma ordem limite espera o cancelamento da antiga confirmar na rede antes de montar a
/// nova (segunda passada da auditoria de 03/11/2026). Montada logo depois de transmitir, a nova via a
/// antiga ainda aberta: a CoW pedia saldo e autorizacao para as duas, e o XRP Ledger repetia a Sequence
/// da oferta cancelada, e a nova nunca entrava. Igual no iOS e no Android.
public enum CancellationWait {
    public enum Outcome: Sendable, Equatable {
        case confirmed
        case failed(String)
        /// Nao confirmou no prazo: a revisao fica na tela de incerto, com o reenvio dos mesmos bytes.
        case timedOut
    }

    /// Ate 5 minutos, de 3 em 3 segundos, pelo `status` do motor de envio (que confere em dois provedores).
    /// `stillWanted` (auditoria de 17/12/2026, M3): conferido antes de cada pergunta a rede. Falso (a carteira da transacao nao
    /// esta mais aberta, o app travou): para sem perguntar, com `.timedOut`, e quem chamou retoma pelo registro.
    public static func untilConfirmed(_ id: String, chain: Chain, attempts: Int = 100, interval: Duration = .seconds(3),
                                      stillWanted: @Sendable () async -> Bool = { true }) async -> Outcome {
        guard let engine = SendEngines.engine(for: chain) else { return .timedOut }
        for attempt in 0..<attempts {
            if attempt > 0 { try? await Task.sleep(for: interval) }
            if Task.isCancelled { return .timedOut }
            guard await stillWanted() else { return .timedOut }
            switch await engine.status(id, chain: chain) {
            case .confirmed: return .confirmed
            case .failed(let reason): return .failed(reason)
            case .pending: continue
            }
        }
        return .timedOut
    }
}

/// O que a abertura do app faz com uma edicao ou renovacao que morreu no meio da espera (M4, 08/12/2026).
public enum LimitReplacementState: Sendable, Equatable {
    /// Ainda nao definitivo (ou a rede nao respondeu): calado, confere na proxima abertura.
    case waiting
    /// O cancelamento confirmou com a prova: a tela pergunta "Criar a ordem nova agora?" e abre a revisao na etapa 2.
    case ready
    /// A antiga executou antes, o cancelamento falhou na rede, ou a prova nunca saiu: o registro sai, com este aviso.
    case gone(String)
}

extension CancellationWait {
    /// As 24 h de vida do registro: a unica idade que tira uma troca sem veredito (build 27, 17/12/2026: a desistencia de 3 h
    /// tirava trocas com o cancelamento minerado e a prova so atrasada; saiu).
    public static let replacementReadyLifetime: TimeInterval = 24 * 3_600
    /// Bug hunt H3 (17/12/2026): so o registro que ainda esperava a prova sai nas 24 h (a pronta fica pronta; o passo do preco
    /// ja a confere). O texto nao afirma que o cancelamento aconteceu.
    public static let replacementExpired = kitText("Passaram 24 horas e o cancelamento não foi confirmado. A ordem nova não foi criada; confira em Ordens abertas se a antiga continua aberta.")
    public static let replacementCancelFailed = kitText("O cancelamento da ordem anterior falhou na rede. Ela continua aberta, e a ordem nova não foi criada.")
    /// Auditoria de 17/12/2026, L2: o cancelamento da 1inch sem recibo (pendente ou desconhecido da rede), ou sem prova, e a
    /// faixa da antiga ainda ABERTA nas duas fontes depois de `replacementStillOpenAfter`: a antiga continua valendo, e a linha
    /// sai com isto (antes ficava presa as 24 h). Nada e criado; o dono pode cancelar de novo.
    /// Auditoria 3 de 17/12/2026, L-A: so com o cancelamento da 1inch DESCONHECIDO de todas as fontes (`transactionUnknown`),
    /// nunca pendente; no par, so com o cancelamento da CoW (a `invalidateOrder`) desconhecido tambem.
    public static let replacementStillOpenAfter: TimeInterval = 30 * 60
    public static let replacementStillOpen = kitText("O cancelamento desta ordem não foi confirmado na rede, e ela continua aberta. A ordem nova não foi criada. Confira em Ordens abertas e cancele de novo, se quiser.")
    public static let replacementUnproven = kitText("Não deu para provar que a ordem anterior não executou antes do cancelamento. A ordem nova não foi criada. Confira o saldo e crie de novo, se quiser.")

    /// Pentest de 15/12/2026, N4: a folga do registro do lote marcado "nunca transmitido" (`Replacement.cancelBroadcast`),
    /// contada da gravacao (`cancelSavedAt`): a tela do lote transmite logo depois de gravar, e a espera do recibo de cada bloco
    /// anterior dura ate `RenewBatchDriver.receiptDeadline`. Passada a folga com a marca ainda falsa, a transacao nunca saiu.
    public static let neverBroadcastAfter: TimeInterval = 600

    /// Pentest de 15/12/2026, I5: a hora do aceite do cancelamento fora da cadeia: a maior entre o relogio do aparelho e a hora
    /// da rede lida logo depois do aceite, mas o relogio adiantado mais de 5 minutos da rede nao conta (vale a rede + 120 s).
    /// Antes, sem teto, um relogio dias a frente adiava a prova (e a ordem nova) ate a desistencia.
    /// Pentest de 15/12/2026, F9: a hora da rede e a do bloco mais novo que as fontes conhecem, lida DEPOIS do aceite, mas esse
    /// bloco pode ter sido produzido ANTES do aceite. O limite real: ela fica no maximo um intervalo de bloco antes do aceite (2 s
    /// na Base, 12 s na Ethereum), mais o atraso do provedor em ver o bloco seguinte (segundos num provedor em dia). Com o
    /// relogio do aparelho em dia, `max` da o proprio aceite ou depois; com o relogio atrasado, a hora gravada
    /// pode ficar ate esse tanto antes do aceite, e a folga de 300 s da prova conta dali.
    public static let deviceAheadCap: TimeInterval = 300
    public static func offchainAcceptedAt(device: Date, chain: Date) -> Date {
        device.timeIntervalSince(chain) > deviceAheadCap ? chain.addingTimeInterval(120) : max(device, chain)
    }
    public static let neverBroadcastNotice = kitText("O cancelamento desta ordem não chegou a ser enviado. Ela continua como estava, e nada foi criado no lugar.")
    public static let pairNeverBroadcastNotice = kitText("O cancelamento destas ordens não chegou a ser enviado. As duas continuam como estavam, e nada foi criado no lugar.")

    /// Pentest de 15/12/2026, N4: o aviso de saida do registro cujo cancelamento da 1inch nunca foi transmitido: a marca de
    /// transmitido nunca gravada (a gravacao dela vem ANTES da transmissao), a folga passada, e a transacao sem recibo
    /// (pendente ou desconhecida da rede; com recibo, vale a prova de sempre). nil: nao e o caso, segue a regra de sempre.
    /// Quem tira o registro usa `LimitReplacements.droppingNeverBroadcast` (so sai o que ainda esta marcado assim).
    public static func neverBroadcast(_ record: LimitRenewal, now: Date, status: @Sendable (String) async -> TransferStatus?) async -> String? {
        guard let replacement = record.replacement, replacement.cancelBroadcast == false else { return nil }
        guard now.timeIntervalSince(replacement.cancelSavedAt ?? replacement.savedAt) > neverBroadcastAfter else { return nil }
        if let transaction = replacement.oneInchCancelTx, !transaction.isEmpty {
            switch await status(transaction) {
            case .confirmed?, .failed?: return nil
            case .pending?, nil: break
            }
        }
        // A CoW do par nunca sai sem a 1inch dele confirmada (correcao A do lote): as duas continuam.
        return RenewOffchainMarker.isPair(replacement) ? pairNeverBroadcastNotice : neverBroadcastNotice
    }

    /// Le, sem esperar, o estado da troca em curso: cada transacao de cancelamento (falhou: sai; pendente: espera), depois a
    /// prova da 1inch e a da CoW (as mesmas do passo 2 da revisao, `requireOneInchClosed` e `requireCoWCancelled`). So diz
    /// `ready` com as duas provadas; nada e montado nem assinado aqui.
    ///
    /// `oneInchRecords` e `twins` (14/12/2026, correcao do bug da renovacao com parte na 1inch): os registros do app, de onde
    /// sai a transacao e a base do cancelamento da 1inch quando o registro da troca nao as tem (`resolvedOneInchCancel`).
    /// `transactionStatus`: o estado de cada transacao de cancelamento; nil, o motor de envio da rede (os testes dao o deles).
    public static func replacementState(_ record: LimitRenewal, engine: any TradeEngine, account: DerivedAccount,
                                        chain: Chain, now: Date = .now, oneInchRecords: [OneInchOrderRecord] = [],
                                        twins: [DualLimitTwin] = [],
                                        transactionStatus: (@Sendable (String) async -> TransferStatus?)? = nil,
                                        strictFinality: Bool = false,
                                        transactionUnknown: (@Sendable (String) async -> Bool)? = nil) async -> LimitReplacementState {
        guard let replacement = record.replacement else { return .gone(replacementUnproven) }
        // M3 (revisao final de 08/12/2026) e bug hunt H3 (17/12/2026): o estado e lido primeiro. So o que ainda espera sai
        // passadas 24 h; a pronta fica pronta (o preco de agora e conferido no passo do preco), e o veredito sai como veredito.
        let state = await readReplacementState(record, replacement: replacement, engine: engine, account: account, chain: chain,
                                               now: now, oneInchRecords: oneInchRecords, twins: twins,
                                               transactionStatus: transactionStatus, strictFinality: strictFinality,
                                               transactionUnknown: transactionUnknown)
        if state == .waiting, now.timeIntervalSince(replacement.savedAt) > replacementReadyLifetime { return .gone(replacementExpired) }
        return state
    }

    private static func readReplacementState(_ record: LimitRenewal, replacement: LimitRenewal.Replacement, engine: any TradeEngine,
                                             account: DerivedAccount, chain: Chain, now: Date, oneInchRecords: [OneInchOrderRecord],
                                             twins: [DualLimitTwin], transactionStatus: (@Sendable (String) async -> TransferStatus?)?,
                                             strictFinality: Bool,
                                             transactionUnknown: (@Sendable (String) async -> Bool)?) async -> LimitReplacementState {
        // Auditoria de 17/12/2026, L3: a antiga so da 1inch sem a faixa gravada nunca tem prova (nada a ler na rede): antes
        // passava direto para `ready`, sem prova nenhuma.
        if replacement.oldVenue == .oneInch, replacement.oneInchSlot == nil { return .gone(replacementUnproven) }
        // Re-auditoria de 16/12/2026: a retomada nunca grava a marca `proved` (le uma vez, N5), e a da Escalibur Cold espera o
        // bloco definitivo (N2).
        let options = CancelProofOptions(strictFinality: strictFinality, stampProved: false)
        let send = SendEngines.engine(for: chain)
        let status: @Sendable (String) async -> TransferStatus? = transactionStatus ?? { await send?.status($0, chain: chain) }
        let oneInchCancel = resolvedOneInchCancel(replacement, records: oneInchRecords, twins: twins)
        // L2 (17/12/2026): passada meia hora da gravacao, a faixa da antiga ABERTA nas duas fontes (a leitura estrita; fontes
        // discordando ou sem resposta: nao e veredito) diz que ela continua valendo. So tira o registro; nada e criado.
        let age = now.timeIntervalSince(replacement.cancelSavedAt ?? replacement.savedAt)
        // Auditoria 3 de 17/12/2026, L-A: "desconhecida" e a transacao que nenhuma fonte conhece (nunca chegou, ou caiu da
        // fila); a pendente (lenta) NUNCA e veredito: espera ate as 24 h de vida do registro, porque ainda pode entrar num bloco
        // e cancelar a antiga depois de a troca sair do registro.
        // Auditoria 4 de 17/12/2026, L-2: o padrao e a regra forte (`transactionUnknown(_:from:)`: todos os operadores sem ela).
        let from = account.address
        let unknown: @Sendable (String) async -> Bool = transactionUnknown ?? { [engine] in await engine.transactionUnknown($0, from: from) }
        func stillOpen() async -> Bool {
            guard let slot = replacement.oneInchSlot, age > replacementStillOpenAfter else { return false }
            guard (try? await engine.oneInchSlotStateStrict(account: account, slot: slot)) == .open else { return false }
            // L-A: o par (CoW e 1inch) so "continua aberto" com o cancelamento da CoW tambem desconhecido das fontes. Com o da CoW
            // fora da cadeia (sem transacao), confirmado ou pendente, a metade da CoW pode estar cancelada: o texto nao seria
            // verdade, e a espera continua (ate as 24 h, com o aviso de sempre).
            guard replacement.oldVenue != .oneInch else { return true }
            guard let cowTx = replacement.cowCancelTx, !cowTx.isEmpty else { return false }
            return await unknown(cowTx)
        }
        let oneInchTx = oneInchCancel?.transaction
        // O fora da cadeia da CoW nao tem transacao: so a da 1inch e a `invalidateOrder` entram aqui.
        for transaction in [oneInchTx, replacement.cowCancelTx].compactMap({ $0 }) {
            switch await status(transaction) {
            case .failed?: return .gone(replacementCancelFailed)
            case .confirmed?: continue
            // Sem recibo ou sem resposta: nao e veredito. Espera, ate as 24 h de vida do registro. L2 e L-A: so o cancelamento
            // da 1inch desconhecido de todas as fontes, com a faixa ainda aberta nas duas depois de meia hora, diz que a antiga
            // continua aberta (nunca o pendente, nunca o da CoW sozinho).
            case .pending?, nil:
                guard transaction == oneInchTx, await stillOpen(), await unknown(transaction) else { return .waiting }
                return .gone(replacementStillOpen)
            }
        }
        // Regra de 16/12/2026 (pedido do coordenador do lote): a leitura que falha (`CancelProofReadFailure`: a API ou um
        // operador sem resposta, as fontes discordando, a API da CoW ainda sem o cancelamento) e a espera de uma fonte ainda sem
        // o bloco nunca tiram o registro: so um veredito (executou antes, encerrada por fora) ou as 24 h de vida dele. Build 27
        // (17/12/2026): tambem a recusa sem veredito (a prova que ainda nao fecha) espera; antes, passadas 3 h, ela tirava a
        // troca "sem prova" com o cancelamento minerado e a antiga longe do preco. Nada e criado sem a prova: so espera mais.
        func classify(_ error: Error) -> LimitReplacementState {
            if error is CancelProofReadFailure { return .waiting }
            let text = (error as? LocalizedError)?.errorDescription ?? ""
            if [EVMTradeEngine.cowExecutedBeforeCancel, EVMTradeEngine.oneInchFilledBeforeCancel, EVMTradeEngine.oneInchEndedNotByApp]
                .contains(text) { return .gone(text) }
            return .waiting
        }
        if let slot = replacement.oneInchSlot {
            do {
                if case .waitingFinality = try await engine.requireOneInchClosed(account: account, slot: slot, cancel: oneInchCancel,
                                                                                options: options) {
                    return .waiting
                }
            } catch {
                let state = classify(error)
                // L2: a prova que nao fecha (sem veredito) com a faixa ainda aberta nas duas fontes depois de meia hora.
                // Auditoria 4 de 17/12/2026, L-2: e, como no laco de cima, com o cancelamento da 1inch desconhecido de todas as
                // fontes; sem o id da transacao (a referencia que nao resolveu), espera.
                if state == .waiting, let oneInchTx, await stillOpen(), await unknown(oneInchTx) { return .gone(replacementStillOpen) }
                return state
            }
        }
        if replacement.oldVenue != .oneInch {
            do {
                // `cowCancel` diz como a antiga foi cancelada: a `invalidateOrder` (a prova da rede de sempre) ou fora da cadeia
                // (a prova do lote, `requireCoWCancelledOffchain`). O motor escolhe pela referencia; nunca uma pela outra.
                if case .waitingFinality = try await engine.requireCoWCancelled(account: account, cancel: replacement.cowCancel,
                                                                                shownSold: replacement.shownSold, options: options) {
                    return .waiting
                }
            } catch { return classify(error) }
        }
        return .ready
    }

    /// A referencia do cancelamento da 1inch da antiga (so na 1inch, ou a irma de um par). A do registro da troca, se ela ja
    /// tem a base; senao, a que o app gravou no registro da ordem da 1inch (`OneInchOrderRecord`), no das gemeas
    /// (`DualLimitTwin`) ou na memoria deste processo (`OneInchCancelMemory`), SO pelo hash da antiga. Regras:
    /// - so referencias com base (sem base, a prova nunca sai, e a do registro da troca fica como estava);
    /// - o registro da troca com uma transacao: so a dos registros com a MESMA transacao;
    /// - sem transacao no registro da troca: so se todos os registros apontam a mesma transacao (duas transacoes
    ///   diferentes para o mesmo hash e duvida, e nada e escolhido).
    /// A prova em si continua sendo a da rede (`requireOneInchClosed`): o recibo do dono ao contrato da 1inch e nenhum
    /// `OrderFilled` desta ordem da base ate o bloco dele.
    public static func resolvedOneInchCancel(_ replacement: LimitRenewal.Replacement, records: [OneInchOrderRecord],
                                             twins: [DualLimitTwin]) -> OneInchCancelReference? {
        let own = replacement.oneInchCancel
        guard let hash = (replacement.oldVenue == .oneInch ? replacement.oldOrderID : replacement.oneInchHash)?.lowercased() else { return own }
        let stored = records.filter { $0.orderHash.lowercased() == hash }.compactMap { OneInchCancelReference(record: $0) }
            + twins.filter { $0.oneInchHash.lowercased() == hash }.compactMap { OneInchCancelReference(twin: $0) }
            + [OneInchCancelMemory.reference(hash: hash)].compactMap { $0 }
        let usable = stored.filter { $0.hashText == hash && $0.base != nil }
        // 16/12/2026 (a retomada do build 26 lia a prova de novo a cada registro): o registro da troca com a base propria ainda
        // aproveita a marca `proved` gravada noutro registro para a MESMA transacao e a mesma base. A marca so e gravada com o
        // bloco definitivo (F3), e a faixa continua conferida na rede (`requireOneInchClosed`).
        if var own, let base = own.base {
            if !own.proved, usable.contains(where: { $0.proved && $0.transaction.lowercased() == own.transaction.lowercased() && $0.base == base }) {
                own.proved = true
            }
            return own
        }
        if let own {
            return usable.first { $0.transaction.lowercased() == own.transaction.lowercased() } ?? own
        }
        guard Set(usable.map { $0.transaction.lowercased() }).count == 1 else { return nil }
        return usable.first { $0.proved } ?? usable.first
    }
}

extension CancellationWait {
    /// Renovando as gemeas ou uma ordem so da 1inch: a da 1inch antiga tem de estar encerrada na rede com a prova
    /// (`TradeEngine.requireOneInchClosed`), com o bloco do cancelamento ja visto nas duas fontes (regra de 16/12/2026: o
    /// recibo minerado basta). Espera ate isso, de 5 em 5 segundos, ate 40 minutos (o teto de sempre). O veredito
    /// da conferencia (executou antes, ainda aberta, encerrada por fora): volta como veio, na hora. A leitura que falha
    /// (`CancelProofReadFailure`: operador sem resposta, um bloco atras) conta como "ainda esperando" ate o prazo (A4, caca de
    /// bugs de 09/12/2026); antes, o primeiro erro passageiro encerrava a espera. Sem a confirmacao no prazo: erro com o
    /// texto para a tela (o da ultima leitura que falhou, se a ultima falhou).
    /// Devolve se a prova foi lida agora (o app a grava no registro, `oneInchCancelProved`). `waiting`: chamado uma vez,
    /// quando a espera comeca, para a tela dizer o que espera.
    /// `strictFinality`: a Escalibur Cold (re-auditoria de 16/12/2026, N1), que espera o bloco definitivo pela politica de antes.
    public static func untilOneInchClosed(_ engine: any TradeEngine, account: DerivedAccount, slot: UInt64, cancel: OneInchCancelReference?,
                                          strictFinality: Bool = false,
                                          attempts: Int = 480, interval: Duration = .seconds(5),
                                          waiting: @Sendable () async -> Void = {},
                                          stillWanted: @Sendable () async -> Bool = { true }) async throws -> Bool {
        var told = false
        var lastFailure: CancelProofReadFailure?
        for attempt in 0..<attempts {
            if attempt > 0 { try await Task.sleep(for: interval) }
            // Auditoria de 17/12/2026, M1: conferido antes de cada leitura; falso, para com `CancellationError`.
            guard await stillWanted() else { throw CancellationError() }
            let check: OneInchCancelCheck
            do {
                check = try await engine.requireOneInchClosed(account: account, slot: slot, cancel: cancel,
                                                              options: CancelProofOptions(strictFinality: strictFinality))
                lastFailure = nil
            } catch let failure as CancelProofReadFailure {
                lastFailure = failure
                if !told {
                    told = true
                    await waiting()
                }
                continue
            }
            switch check {
            case .closed(let provedNow):
                if let cancel {
                    if provedNow || cancel.proved { OneInchCancelMemory.markProved(hash: cancel.hashText) }
                }
                return provedNow
            case .waitingFinality:
                if !told {
                    told = true
                    await waiting()
                }
            }
        }
        throw SendEngineError.message(lastFailure?.message ?? (strictFinality ? oneInchNotFinalStrict : oneInchNotFinal))
    }

    /// Editando ou renovando uma ordem da CoW: a antiga tem de estar cancelada na rede com a prova de que nao executou alem
    /// do que a tela mostrava (`TradeEngine.requireCoWCancelled`), e a prova so vale com o bloco do `invalidateOrder`
    /// minerado e visto nas duas fontes (16/12/2026; na Cold, definitivo). A mesma espera da 1inch, com a mesma regra para
    /// a leitura que falha (A4). Devolve se a prova foi lida agora.
    /// `strictFinality`: a Escalibur Cold, que espera o bloco do `invalidateOrder` definitivo pela politica de antes (F6).
    public static func untilCoWCancelled(_ engine: any TradeEngine, account: DerivedAccount, cancel: CoWCancelReference?, shownSold: BigUInt,
                                         strictFinality: Bool = false,
                                         attempts: Int = 480, interval: Duration = .seconds(5),
                                         waiting: @Sendable () async -> Void = {},
                                         stillWanted: @Sendable () async -> Bool = { true }) async throws -> Bool {
        var told = false
        var lastFailure: CancelProofReadFailure?
        for attempt in 0..<attempts {
            if attempt > 0 { try await Task.sleep(for: interval) }
            // Auditoria de 17/12/2026, M1: conferido antes de cada leitura; falso, para com `CancellationError`.
            guard await stillWanted() else { throw CancellationError() }
            let check: CoWCancelCheck
            do {
                check = try await engine.requireCoWCancelled(account: account, cancel: cancel, shownSold: shownSold,
                                                             options: CancelProofOptions(strictFinality: strictFinality))
                lastFailure = nil
            } catch let failure as CancelProofReadFailure {
                lastFailure = failure
                if !told {
                    told = true
                    await waiting()
                }
                continue
            }
            switch check {
            case .proved(let provedNow):
                return provedNow
            case .waitingFinality:
                if !told {
                    told = true
                    await waiting()
                }
            }
        }
        throw SendEngineError.message(lastFailure?.message ?? (strictFinality ? cowNotFinalStrict : cowNotFinal))
    }

    /// O que a tela diz ANTES de o dono editar uma ordem ou renovar varias, nas redes EVM (pedido da revisao de
    /// 08/12/2026: a espera vinha sem aviso): a ordem antiga sai, a nova so entra com o cancelamento confirmado na rede, e
    /// nesse meio tempo nao ha ordem no mercado. Os minutos sao os da rede (`OneInchFinality.waitMinutes`). `strict`: a
    /// Escalibur Cold, que ainda espera o bloco definitivo (`OneInchFinality.finalPolicy`, pentest de 16/12/2026, F6).
    /// `nil` sem rede EVM na lista (no XRP Ledger e na Stellar a espera e a de uma transacao comum).
    public static func notice(chains: [Chain], strict: Bool = false) -> String? {
        let evm = chains.filter { $0.family == .evm }
        guard let first = evm.first else { return nil }
        let minutes = { (chain: Chain) in strict ? OneInchFinality.finalWaitMinutes(chain) : OneInchFinality.waitMinutes(chain) }
        let unique = Set(evm.map(\.id))
        let time: String
        if unique.count == 1 {
            let wait = minutes(first)
            if let low = wait.low {
                time = kitText("Na \(first.name) leva de \(low) a \(wait.high) minutos.")
            } else {
                time = kitText("Na \(first.name) leva até uns \(wait.high) minutos.")
            }
        } else {
            let others = evm.filter { $0.evmChainID != 1 }.map { minutes($0).high }.max() ?? 20
            if let ethereum = evm.first(where: { $0.evmChainID == 1 }), let low = minutes(ethereum).low {
                time = kitText("Na \(ethereum.name) leva de \(low) a \(minutes(ethereum).high) minutos; em outras redes, até uns \(others).")
            } else {
                time = kitText("Leva até uns \(others) minutos.")
            }
        }
        // F6 (16/12/2026): a quente nao espera mais o cancelamento "de vez"; so a Cold.
        let lead = strict ? kitText("A ordem antiga é cancelada e a nova só é criada depois de a rede confirmar o cancelamento de vez.")
            : kitText("A ordem antiga é cancelada e a nova só é criada depois de a rede confirmar o cancelamento.")
        return [lead, time, kitText("Nesse tempo não há ordem no mercado. Deixe o app aberto.")].joined(separator: " ")
    }

    /// O que a tela diz enquanto espera, com os minutos da rede. `strict`: a Escalibur Cold (o bloco definitivo, F6).
    public static func waitingText(chain: Chain, strict: Bool = false) -> String {
        if strict {
            let wait = OneInchFinality.finalWaitMinutes(chain)
            if let low = wait.low {
                return kitText("Esperando o cancelamento da ordem antiga ficar definitivo na rede. Leva de \(low) a \(wait.high) minutos. Deixe o app aberto.")
            }
            return kitText("Esperando o cancelamento da ordem antiga ficar definitivo na rede. Leva até uns \(wait.high) minutos. Deixe o app aberto.")
        }
        return kitText("Esperando a rede confirmar o cancelamento da ordem antiga. Leva até uns \(OneInchFinality.waitMinutes(chain).high) minutos. Deixe o app aberto.")
    }

    /// A espera da CoW acabou sem o cancelamento confirmado na rede (F6: sem "definitivo" na quente).
    public static let cowNotFinal = kitText("O cancelamento da ordem antiga ainda não foi confirmado na rede. A ordem nova não foi montada. Tente de novo em alguns minutos.")
    /// O mesmo na Escalibur Cold, que espera o bloco definitivo (`OneInchFinality.finalPolicy`).
    public static let cowNotFinalStrict = kitText("O cancelamento da ordem antiga ainda não está definitivo na rede. A ordem nova não foi montada. Tente de novo em alguns minutos.")
    /// O que a tela diz enquanto espera o cancelamento da CoW.
    public static let cowWaitingFinal = kitText("Esperando a rede confirmar o cancelamento da ordem antiga. Leva alguns minutos.")

    /// A espera acabou sem o cancelamento da 1inch confirmado na rede.
    public static let oneInchNotFinal = kitText("O cancelamento da 1inch ainda não foi confirmado na rede. A ordem nova não foi montada. Tente de novo em alguns minutos.")
    /// O mesmo na Escalibur Cold, que espera o bloco definitivo (N1).
    public static let oneInchNotFinalStrict = kitText("O cancelamento da 1inch ainda não está definitivo na rede. A ordem nova não foi montada. Tente de novo em alguns minutos.")
    /// O que a tela diz enquanto espera.
    public static let oneInchWaitingFinal = kitText("Esperando a rede confirmar o cancelamento da 1inch. Leva alguns minutos.")
}
