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
    public static func untilConfirmed(_ id: String, chain: Chain, attempts: Int = 100, interval: Duration = .seconds(3)) async -> Outcome {
        guard let engine = SendEngines.engine(for: chain) else { return .timedOut }
        for attempt in 0..<attempts {
            if attempt > 0 { try? await Task.sleep(for: interval) }
            if Task.isCancelled { return .timedOut }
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
    /// Quanto depois do envio do cancelamento a falta de prova vira desistencia com aviso: a espera mais longa e de uns 40
    /// minutos (a Arbitrum); passado isto, o que nao provou nao prova mais.
    public static let replacementGiveUp: TimeInterval = 3 * 3_600

    public static let replacementReadyLifetime: TimeInterval = 24 * 3_600
    public static let replacementExpired = kitText("Passaram 24 horas desde o cancelamento e a ordem nova não foi criada. Crie de novo pela troca, com o preço de agora.")
    public static let replacementCancelFailed = kitText("O cancelamento da ordem anterior falhou na rede. Ela continua aberta, e a ordem nova não foi criada.")
    public static let replacementUnproven = kitText("Não deu para provar que a ordem anterior não executou antes do cancelamento. A ordem nova não foi criada. Confira o saldo e crie de novo, se quiser.")

    /// Le, sem esperar, o estado da troca em curso: cada transacao de cancelamento (falhou: sai; pendente: espera), depois a
    /// prova da 1inch e a da CoW (as mesmas do passo 2 da revisao, `requireOneInchClosed` e `requireCoWCancelled`). So diz
    /// `ready` com as duas provadas; nada e montado nem assinado aqui.
    public static func replacementState(_ record: LimitRenewal, engine: any TradeEngine, account: DerivedAccount,
                                        chain: Chain, now: Date = .now) async -> LimitReplacementState {
        guard let replacement = record.replacement else { return .gone(replacementUnproven) }
        // M3 (revisao final de 08/12/2026): a troca nao fica pronta para sempre. Passadas 24 h, sai com aviso; o preco de entao
        // ja nao e o de agora.
        if now.timeIntervalSince(replacement.savedAt) > replacementReadyLifetime { return .gone(replacementExpired) }
        let expired = now.timeIntervalSince(replacement.savedAt) > replacementGiveUp
        let send = SendEngines.engine(for: chain)
        for transaction in [replacement.oneInchCancelTx, replacement.cowCancelTx].compactMap({ $0 }) {
            switch await send?.status(transaction, chain: chain) {
            case .failed?: return .gone(replacementCancelFailed)
            case .confirmed?: continue
            case .pending?, nil: return expired ? .gone(replacementUnproven) : .waiting
            }
        }
        func classify(_ error: Error) -> LimitReplacementState {
            let text = (error as? LocalizedError)?.errorDescription ?? ""
            if [EVMTradeEngine.cowExecutedBeforeCancel, EVMTradeEngine.oneInchFilledBeforeCancel, EVMTradeEngine.oneInchEndedNotByApp]
                .contains(text) { return .gone(text) }
            return expired ? .gone(replacementUnproven) : .waiting
        }
        if let slot = replacement.oneInchSlot {
            do {
                if case .waitingFinality = try await engine.requireOneInchClosed(account: account, slot: slot, cancel: replacement.oneInchCancel) {
                    return expired ? .gone(replacementUnproven) : .waiting
                }
            } catch { return classify(error) }
        }
        if replacement.oldVenue != .oneInch {
            do {
                if case .waitingFinality = try await engine.requireCoWCancelled(account: account, cancel: replacement.cowCancel,
                                                                                shownSold: replacement.shownSold) {
                    return expired ? .gone(replacementUnproven) : .waiting
                }
            } catch { return classify(error) }
        }
        return .ready
    }
}

extension CancellationWait {
    /// Renovando as gemeas ou uma ordem so da 1inch: a da 1inch antiga tem de estar encerrada na rede com a prova
    /// (`TradeEngine.requireOneInchClosed`), e a prova so vale com o bloco do cancelamento definitivo (`safe`/`finalized`,
    /// ou as confirmacoes da rede). Espera ate isso, de 15 em 15 segundos, ate 40 minutos (a Arbitrum leva uns 20). O veredito
    /// da conferencia (executou antes, ainda aberta, encerrada por fora): volta como veio, na hora. A leitura que falha
    /// (`CancelProofReadFailure`: operador sem resposta, um bloco atras) conta como "ainda esperando" ate o prazo (A4, caca de
    /// bugs de 09/12/2026); antes, o primeiro erro passageiro encerrava a espera. Sem ficar definitivo no prazo: erro com o
    /// texto para a tela (o da ultima leitura que falhou, se a ultima falhou).
    /// Devolve se a prova foi lida agora (o app a grava no registro, `oneInchCancelProved`). `waiting`: chamado uma vez,
    /// quando a espera comeca, para a tela dizer o que espera.
    public static func untilOneInchClosed(_ engine: any TradeEngine, account: DerivedAccount, slot: UInt64, cancel: OneInchCancelReference?,
                                          attempts: Int = 160, interval: Duration = .seconds(15),
                                          waiting: @Sendable () async -> Void = {}) async throws -> Bool {
        var told = false
        var lastFailure: CancelProofReadFailure?
        for attempt in 0..<attempts {
            if attempt > 0 { try await Task.sleep(for: interval) }
            let check: OneInchCancelCheck
            do {
                check = try await engine.requireOneInchClosed(account: account, slot: slot, cancel: cancel)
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
        throw SendEngineError.message(lastFailure?.message ?? oneInchNotFinal)
    }

    /// Editando ou renovando uma ordem da CoW: a antiga tem de estar cancelada na rede com a prova de que nao executou alem
    /// do que a tela mostrava (`TradeEngine.requireCoWCancelled`), e a prova so vale com o bloco do `invalidateOrder`
    /// definitivo. A mesma espera da 1inch, com a mesma regra para a leitura que falha (A4). Devolve se a prova foi lida agora.
    public static func untilCoWCancelled(_ engine: any TradeEngine, account: DerivedAccount, cancel: CoWCancelReference?, shownSold: BigUInt,
                                         attempts: Int = 160, interval: Duration = .seconds(15),
                                         waiting: @Sendable () async -> Void = {}) async throws -> Bool {
        var told = false
        var lastFailure: CancelProofReadFailure?
        for attempt in 0..<attempts {
            if attempt > 0 { try await Task.sleep(for: interval) }
            let check: CoWCancelCheck
            do {
                check = try await engine.requireCoWCancelled(account: account, cancel: cancel, shownSold: shownSold)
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
        throw SendEngineError.message(lastFailure?.message ?? cowNotFinal)
    }

    /// O que a tela diz ANTES de o dono editar uma ordem ou renovar varias, nas redes EVM (pedido da revisao de
    /// 08/12/2026: a espera de 6 a 20 minutos vinha sem aviso): a ordem antiga sai, a nova so entra com o cancelamento
    /// definitivo, e nesse meio tempo nao ha ordem no mercado. Os minutos sao os da rede (`OneInchFinality.waitMinutes`).
    /// `nil` sem rede EVM na lista (no XRP Ledger e na Stellar a espera e a de uma transacao comum).
    public static func notice(chains: [Chain]) -> String? {
        let evm = chains.filter { $0.family == .evm }
        guard let first = evm.first else { return nil }
        let unique = Set(evm.map(\.id))
        let time: String
        if unique.count == 1 {
            let wait = OneInchFinality.waitMinutes(first)
            if let low = wait.low {
                time = kitText("Na \(first.name) leva de \(low) a \(wait.high) minutos.")
            } else {
                time = kitText("Na \(first.name) leva até uns \(wait.high) minutos.")
            }
        } else {
            let others = evm.filter { $0.evmChainID != 1 }.map { OneInchFinality.waitMinutes($0).high }.max() ?? 20
            if let ethereum = evm.first(where: { $0.evmChainID == 1 }), let low = OneInchFinality.waitMinutes(ethereum).low {
                time = kitText("Na \(ethereum.name) leva de \(low) a \(OneInchFinality.waitMinutes(ethereum).high) minutos; em outras redes, até uns \(others).")
            } else {
                time = kitText("Leva até uns \(others) minutos.")
            }
        }
        return [kitText("A ordem antiga é cancelada e a nova só é criada depois de a rede confirmar o cancelamento de vez."), time,
                kitText("Nesse tempo não há ordem no mercado. Deixe o app aberto.")].joined(separator: " ")
    }

    /// O que a tela diz enquanto espera, com os minutos da rede.
    public static func waitingText(chain: Chain) -> String {
        let wait = OneInchFinality.waitMinutes(chain)
        if let low = wait.low {
            return kitText("Esperando o cancelamento da ordem antiga ficar definitivo na rede. Leva de \(low) a \(wait.high) minutos. Deixe o app aberto.")
        }
        return kitText("Esperando o cancelamento da ordem antiga ficar definitivo na rede. Leva até uns \(wait.high) minutos. Deixe o app aberto.")
    }

    /// A espera da CoW acabou sem o bloco do cancelamento ficar definitivo.
    public static let cowNotFinal = kitText("O cancelamento da ordem antiga ainda não está definitivo na rede. A ordem nova não foi montada. Tente de novo em alguns minutos.")
    /// O que a tela diz enquanto espera o cancelamento da CoW.
    public static let cowWaitingFinal = kitText("Esperando o cancelamento da ordem antiga ficar definitivo na rede. Leva alguns minutos.")

    /// A espera acabou sem o bloco do cancelamento ficar definitivo.
    public static let oneInchNotFinal = kitText("O cancelamento da 1inch ainda não está definitivo na rede. A ordem nova não foi montada. Tente de novo em alguns minutos.")
    /// O que a tela diz enquanto espera.
    public static let oneInchWaitingFinal = kitText("Esperando o cancelamento da 1inch ficar definitivo na rede. Leva alguns minutos.")
}
