import EscaliburChains
import EscaliburCore
import Foundation

/// "Preparar a Solana" (Escalibur Cold): a conta de nonce da Escalibur de cada conta Solana assinada no aparelho.
///
/// Todo envio pela fria comeca avancando essa conta e usa o valor dela no lugar do blockhash recente (`SolanaDurableNonce`),
/// e por isso nao vence enquanto o dono confere no aparelho. Ela e criada uma vez por conta, por uma transacao propria com
/// blockhash recente: `CreateAccountWithSeed` e `InitializeNonceAccount`, o deposito isento de aluguel (uns 0,0015 SOL, teto
/// de 0,01 SOL) fica nela. A transmissao e a do envio de sempre (`SendEngines.engine(for: .solana)`).
public enum SolanaColdPreparation {
    public enum Status: Sendable, Equatable {
        /// A conta de nonce existe, com o dono como autoridade: o envio pela fria sai direto.
        case ready
        /// Ainda nao criada: o primeiro envio pela fria pede o "Preparar a Solana".
        case needed
        /// O endereco da conta de nonce ja recebeu SOL de alguem: o "Preparar" usa esse saldo e so completa o que faltar.
        case neededWithBalance
    }

    /// Le a conta de nonce desta carteira. Conta ocupada, de outro programa ou com outra autoridade: erro com o motivo, e o
    /// app nao oferece o envio pela fria nesta conta.
    public static func status(of account: DerivedAccount) async throws -> Status {
        try await status(of: account, network: SolanaSendEngine.shared.network)
    }

    static func status(of account: DerivedAccount, network: any SolanaEngineNetwork) async throws -> Status {
        do {
            let owner = try SolanaEngineGuard.owner(account)
            switch try await network.escaliburNonce(owner: owner.publicKey) {
            case .missing: return .needed
            case .funded: return .neededWithBalance
            case .ready: return .ready
            }
        } catch {
            throw SolanaEngineMessages.map(error, .sendSOL)
        }
    }

    /// "Anular" o envio assinado na fria que ainda pode entrar (`SendLookup.stillValid`): 1 lamport para a propria conta,
    /// com o nonce da Escalibur na frente (`SolanaPlanner.planVoidNonce`). A conta de nonce tem de estar pronta.
    public static func planVoid(walletID: UUID, account: DerivedAccount) async throws -> SigningPlan {
        try await planVoid(walletID: walletID, account: account, network: SolanaSendEngine.shared.network)
    }

    static func planVoid(walletID: UUID, account: DerivedAccount, network: any SolanaEngineNetwork) async throws -> SigningPlan {
        do {
            let owner = try SolanaEngineGuard.owner(account)
            guard case .ready(let nonce) = try await network.escaliburNonce(owner: owner.publicKey) else { throw SolanaEngineProblem.nonceNotPrepared }
            let state = try await network.networkState(owner: owner.publicKey, writableAccounts: [SolanaDurableNonce.address(owner: owner.publicKey)])
            let plan = try SolanaPlanner.planVoidNonce(walletID: walletID, owner: owner, network: state.withDurableNonce(nonce))
            guard plan.transactions.count == 1, let transaction = plan.transactions.first as? SolanaTransaction,
                  transaction.signer == owner.publicKey, transaction.signerPath == owner.path, plan.review.recipient == owner.publicKey.base58
            else { throw SolanaEngineProblem.planMismatch }
            return plan
        } catch {
            throw SolanaEngineMessages.map(error, .sendSOL)
        }
    }

    /// O plano do "Preparar a Solana": uma transacao, do dono, no caminho dele, so com as duas instrucoes da conta de nonce e o
    /// orcamento de computacao (o verificador confere de novo aqui, com a politica do preparo).
    public static func plan(walletID: UUID, account: DerivedAccount) async throws -> SigningPlan {
        try await plan(walletID: walletID, account: account, network: SolanaSendEngine.shared.network)
    }

    static func plan(walletID: UUID, account: DerivedAccount, network: any SolanaEngineNetwork) async throws -> SigningPlan {
        do {
            let owner = try SolanaEngineGuard.owner(account)
            // A forma sai do que a rede mostra agora: conta nova, ou endereco que ja recebeu SOL. Pronta, nada a preparar.
            let existing: UInt64?
            switch try await network.escaliburNonce(owner: owner.publicKey) {
            case .missing: existing = nil
            case .funded(let lamports): existing = lamports
            case .ready: throw SolanaEngineProblem.planMismatch
            }
            let plan = try await network.planPrepareNonce(walletID: walletID, owner: owner, existing: existing)
            guard plan.chain == .solana, plan.walletID == walletID, plan.transactions.count == 1,
                  let transaction = plan.transactions.first as? SolanaTransaction,
                  transaction.signer == owner.publicKey, transaction.signerPath == owner.path,
                  plan.review.recipient == SolanaDurableNonce.address(owner: owner.publicKey).base58
            else { throw SolanaEngineProblem.planMismatch }
            do {
                _ = try SolanaMessageVerifier.verify(transaction.message, policy: SolanaVerificationPolicy(
                    owner: owner.publicKey, allowedPrograms: [.computeBudget, .system], allowedRecipients: [], durableNonce: .prepare
                ))
            } catch {
                throw SolanaEngineProblem.planMismatch
            }
            return plan
        } catch {
            throw SolanaEngineMessages.map(error, .sendSOL)
        }
    }
}
