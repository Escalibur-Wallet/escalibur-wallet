import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Remover o contrato instalado na conta por delegacao EIP-7702 (`EVMDelegationRevoke`): ler, planejar, transmitir e
/// conferir o resultado. Os dois apps chamam este motor; nada aqui assina.
///
/// 1. `read`: o codigo da conta em dois operadores de acordo. Sem acordo, "nao deu para conferir": nunca "sem contrato"
///    com uma fonte so. O "sem contrato" e confirmado em todos os operadores da rede (revisao de 08/12/2026, B4).
/// 2. `prepare`: codigo, nonce pendente e minerado, saldo, taxas e gas de dois operadores; a fila de nonces deste aparelho
///    tem de estar vazia. O plano sai do `EVMPlanner.planDelegationRevoke` ja conferido byte a byte.
/// 3. `broadcast`: os bytes assinados voltam pelo conferidor, a tupla tirada deles e simulada (`eth_simulateV1`, onde o
///    operador tem: checagem de vivacidade) e so entao a transacao sai: na Ethereum pela rota privada (quem tem a frase
///    vigia a fila publica e poderia gastar o nonce antes), nas outras pela rota da rede.
/// 4. `settle`: confirmada, o codigo da conta de novo, em todos os operadores, ate a leitura sair do contrato antigo.
public struct EVMDelegationRevokeEngine: Sendable {
    public enum Reading: Sendable, Equatable {
        case clean
        case delegated(EVMAddress)
        /// Codigo que nao e uma delegacao: nao ha o que esta operacao remova.
        case otherCode
        case unknown
    }

    /// Uma leitura do codigo da conta depois do recibo, comparada com o contrato de antes (revisao de 08/12/2026, M1).
    public enum Outcome: Sendable, Equatable {
        case removed
        /// O mesmo contrato de antes: o operador ainda esta num bloco anterior a remocao. Le de novo.
        case stale
        /// Outro contrato: alguem instalou de novo.
        case reinstalled(EVMAddress)
        /// Codigo que nao e delegacao.
        case otherCode
        case unknown
    }

    /// O fim do acompanhamento: removido, outro contrato (ou outro codigo, sem endereco) visto em tres leituras seguidas, ou
    /// nada certo no tempo da tela.
    public enum Final: Sendable, Equatable {
        case removed
        case reinstalled(EVMAddress?)
        case pending
    }

    public struct Prepared: Sendable {
        public let plan: SigningPlan
        /// O contrato instalado quando o plano foi montado: o "antigo" do acompanhamento.
        public let delegate: EVMAddress
    }

    public struct Sent: Sendable, Equatable {
        public let id: String
        public let nonce: UInt64
        public let privately: Bool
        /// Algum operador simulou a tupla antes do envio (false: nenhum tinha o metodo, ou a resposta nao provava nada).
        public let simulated: Bool
    }

    /// A transmissao que falhou. `maybeSent`: a rede pode ter recebido os bytes (sem resposta, resposta que nao confere);
    /// a entrada da fila de nonces fica. false: recusa firme (o conferidor, a simulacao, o operador que recusou os bytes),
    /// e a entrada sai (revisao de 08/12/2026, B1).
    public struct BroadcastFailure: Error, LocalizedError, Sendable {
        public let error: SendEngineError
        public let maybeSent: Bool
        public var errorDescription: String? { error.errorDescription }
    }

    public let chain: Chain
    let reader: EVMReader

    /// As redes em que o botao existe: as EVM do app que aceitam transacao tipo 4.
    public static func supports(_ chain: Chain) -> Bool {
        EVMEngineSupport.isSupported(chain) && EVMRevokeAuthorization.supports(chain)
    }

    public init?(chain: Chain) { self.init(chain: chain, reader: .shared) }

    init?(chain: Chain, reader: EVMReader) {
        guard Self.supports(chain) else { return nil }
        self.chain = chain
        self.reader = reader
    }

    /// O codigo da conta nesta rede, com dois operadores de acordo. Vale para toda rede EVM do app, com ou sem tipo 4. A
    /// conta limpa so sai limpa com todos os operadores da rede de acordo, cada um na propria ponta (B4); sem isso, "nao
    /// deu para conferir".
    public static func read(_ account: DerivedAccount, reader: EVMReader = .shared) async -> Reading {
        guard let chain = Chain.find(account.chainID), chain.family == .evm, let owner = try? EVMAddress(account.address),
              let code = try? await reader.accountCode(chain: chain, account: owner) else { return .unknown }
        // B8: "sem contrato" so com TODOS os operadores da lista da rede respondendo o mesmo; quem nao respondeu deixa a linha
        // em "Não deu para conferir agora".
        let confirmed: EVMReader.AccountCode?? = code == .none ? .some(try? await reader.accountCodeOnWholeList(chain: chain, account: owner)) : nil
        return reading(code, everyone: confirmed)
    }

    /// `everyone`: nil quando nao foi preciso confirmar; `.some(nil)` quando a confirmacao nao fechou.
    static func reading(_ code: EVMReader.AccountCode, everyone: EVMReader.AccountCode??) -> Reading {
        switch code {
        case .delegation(let delegate): return .delegated(delegate)
        case .contract: return .otherCode
        case .none:
            switch everyone {
            case .some(.some(.none)): return .clean
            case .some(.some(.delegation(let delegate))): return .delegated(delegate)
            case .some(.some(.contract)): return .otherCode
            default: return .unknown
            }
        }
    }

    public func prepare(walletID: UUID, account derived: DerivedAccount, nonceQueue: PendingNonceQueue?) async throws -> Prepared {
        do {
            guard !derived.isAddressOnly else { throw EVMEngineFailure.accountMismatch }
            let account = try EVMEngineSupport.account(derived, chain: chain)
            guard nonceQueue == nil else { throw EVMDelegationRevokeError.nonceQueueBusy }
            let reading = try await reader.delegationRevokeReading(chain: chain, account: account.address)
            let plan = try EVMPlanner.planDelegationRevoke(
                walletID: walletID, account: account, chain: chain, delegate: reading.delegate, state: reading.state,
                minedNonce: reading.minedNonce, gasEstimated: reading.gasEstimated
            )
            guard let delegate = reading.delegate else { throw EVMDelegationRevokeError.accountNotDelegated }
            return Prepared(plan: plan, delegate: delegate)
        } catch {
            throw Self.userFacing(error, chain: chain, sending: false)
        }
    }

    /// O nonce e o id da transacao da etapa 2 de um plano assinado, para a fila de nonces ANTES de transmitir (B1).
    public static func pending(_ signed: [SignedTransaction], plan: SigningPlan) -> (nonce: UInt64, id: String)? {
        guard plan.transactions.count == 2, signed.count == 2, let step = plan.transactions[1] as? EVMRevokeTransactionStep else { return nil }
        return (step.revoke.nonce, Hex.encode(Hash.keccak256(signed[1].raw), prefix: true))
    }

    /// Transmite a etapa 2 do plano assinado (a etapa 1 e a tupla, que vai dentro dela).
    public func broadcast(_ signed: [SignedTransaction], plan: SigningPlan) async throws -> Sent {
        var transmitting = false
        do {
            guard plan.chain.id == chain.id, plan.transactions.count == 2, signed.count == 2,
                  let step = plan.transactions[1] as? EVMRevokeTransactionStep, signed[1].chainID == chain.id else {
                throw EVMEngineFailure.batchMismatch
            }
            let owner = step.revoke.account
            try EVMDelegationRevokeCheck.plan(plan, chain: chain, owner: owner.address.checksummed)
            let decoded = try EVMDelegationRevokeCheck.signed(signed[1].raw, chain: chain, account: owner)
            // A tupla simulada e a que esta dentro dos bytes que saem (B5).
            guard decoded.nonce == step.revoke.nonce, decoded.gasLimit == step.revoke.gasLimit, decoded.maxFeePerGas == step.revoke.maxFeePerGas,
                  let authorization = EVMDelegationRevokeCheck.signedAuthorization(signed[1].raw) else { throw EVMEngineFailure.batchMismatch }
            let simulation = await reader.revokeAuthorizationApplies(chain: chain, account: owner.address, authorization: authorization)
            if simulation == false {
                throw SendEngineError.message(kitText("A simulação mostrou que a rede não aceitaria a remoção agora. Nada foi enviado. Tente de novo em instantes."))
            }
            let transaction = signed[1]
            let local = Hex.encode(Hash.keccak256(transaction.raw), prefix: true)
            var privately = chain.evmChainID == 1
            transmitting = true
            do {
                do {
                    let receipt = try await reader.broadcast(transaction, chain: chain, route: privately ? .mevProtected : .publicMempool)
                    guard receipt.id.lowercased() == local else { throw ReaderError.broadcastMismatch }
                } catch ReaderError.broadcastRejected(let rejection, _) where privately && rejection != .nonceTooLow {
                    // A rota privada recusou a transacao (o tipo 4 pode nao ser aceito la): os mesmos bytes pela publica.
                    privately = false
                    let receipt = try await reader.broadcast(transaction, chain: chain, route: .publicMempool)
                    guard receipt.id.lowercased() == local else { throw ReaderError.broadcastMismatch }
                }
            } catch {
                guard await EVMEngineSupport.alreadyMined(error, id: local, chain: chain, reader: reader) else { throw error }
            }
            return Sent(id: local, nonce: decoded.nonce, privately: privately, simulated: simulation == true)
        } catch {
            throw BroadcastFailure(error: Self.userFacing(error, chain: chain, sending: true),
                                   maybeSent: transmitting && Self.maybeSent(error))
        }
    }

    /// So a recusa do operador e firme; o resto (sem resposta, id que nao confere) pode ter chegado a rede.
    static func maybeSent(_ error: Error) -> Bool {
        if case ReaderError.broadcastRejected(let rejection, _)? = error as? ReaderError { return rejection == .alreadyKnown }
        return true
    }

    public func status(_ id: String) async -> TransferStatus {
        guard let status = try? await reader.status(of: id, chain: chain) else { return .pending }
        return EVMSendEngine.transferStatus(status)
    }

    /// Uma leitura do codigo da conta em todos os operadores, cada um no bloco mais novo dele, comparada com o contrato de
    /// antes.
    public func outcome(_ derived: DerivedAccount, original: EVMAddress) async -> Outcome {
        guard let owner = try? EVMAddress(derived.address) else { return .unknown }
        // B8: "Contrato removido" tambem so com todos os operadores da lista da rede.
        return Self.judge(try? await reader.accountCodeOnWholeList(chain: chain, account: owner), original: original)
    }

    static func judge(_ code: EVMReader.AccountCode??, original: EVMAddress) -> Outcome {
        switch code {
        case .some(.some(.none)): return .removed
        case .some(.some(.delegation(let delegate))): return delegate == original ? .stale : .reinstalled(delegate)
        case .some(.some(.contract)): return .otherCode
        default: return .unknown
        }
    }

    /// Depois do recibo: le ate a conta sair do contrato antigo (M1). O mesmo contrato e leitura atrasada; so outro
    /// contrato (ou outro codigo) visto em `firm` leituras seguidas, com `pause` entre elas, vira o aviso forte.
    public func settle(_ derived: DerivedAccount, original: EVMAddress, attempts: Int = 12) async -> Final {
        await Self.settle(original: original, attempts: attempts, firm: 3, read: { await outcome(derived, original: original) },
                          pause: { try? await Task.sleep(for: .seconds(5)) })
    }

    static func settle(original: EVMAddress, attempts: Int, firm: Int, read: () async -> Outcome, pause: () async -> Void) async -> Final {
        var last: Outcome?
        var streak = 0
        for attempt in 0..<attempts {
            if attempt > 0 { await pause() }
            let outcome = await read()
            switch outcome {
            case .removed: return .removed
            case .reinstalled, .otherCode:
                streak = outcome == last ? streak + 1 : 1
                last = outcome
                if streak >= firm {
                    if case .reinstalled(let delegate) = outcome { return .reinstalled(delegate) }
                    return .reinstalled(nil)
                }
            case .stale, .unknown:
                streak = 0
                last = nil
            }
        }
        return .pending
    }

    /// A linha da Atividade (B7): "outro", na rede, com o hash, pendente ate a leitura da rede trazer a de verdade.
    public static func activityEntry(_ sent: Sent, chain: Chain) -> ActivityEntry {
        ActivityEntry(id: "remover-contrato-\(chain.id)-\(sent.id)", chainID: chain.id, direction: .other, asset: nil, amount: 0,
                      counterparty: nil, date: Date(), status: .pending(nil), fee: nil, hash: sent.id, suspicious: false)
    }

    static func userFacing(_ error: Error, chain: Chain, sending: Bool) -> SendEngineError {
        if let ready = error as? SendEngineError { return ready }
        switch error as? EVMDelegationRevokeError {
        case .accountNotDelegated?:
            return .message(kitText("Esta conta não tem contrato instalado nesta rede. Não há o que remover."))
        case .nonceQueueBusy?, .nonceSourcesDisagree?:
            return .message(kitText("Há uma transação desta conta em andamento nesta rede. Espere ela confirmar e tente de novo. Nada foi assinado."))
        case .networkWithoutSetCode?, .notEVMChain?:
            return .message(EVMDelegationRevokeText.unsupportedChain)
        default: break
        }
        if sending { return EVMEngineMessages.userFacing(error, .broadcast, chain: chain) }
        return .message(EVMEngineMessages.specific(error, chain: chain) ?? kitText("Não foi possível preparar a remoção agora. Nada foi assinado."))
    }
}
