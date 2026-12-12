import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

extension EVMDelegationRevokeEngine {
    /// A linha da lista de contratos instalados (os dois apps): a conta nao tem a moeda da rede para a taxa da remocao? Le
    /// tudo o que a revisao le (dois operadores) e monta o plano, sem guardar nem assinar nada, so para saber se o saldo
    /// cobre a taxa maxima. Devolve o mesmo texto que a revisao mostraria, ou nil: cobre, ou outra coisa impediu a
    /// conta (fila de nonces, leitura que falhou), que a revisao diz quando o dono tocar em Remover.
    public func feeShortfall(account derived: DerivedAccount) async -> String? {
        guard !derived.isAddressOnly, let account = try? EVMEngineSupport.account(derived, chain: chain),
              let reading = try? await reader.delegationRevokeReading(chain: chain, account: account.address) else { return nil }
        do {
            _ = try EVMPlanner.planDelegationRevoke(
                walletID: UUID(), account: account, chain: chain, delegate: reading.delegate, state: reading.state,
                minedNonce: reading.minedNonce, gasEstimated: reading.gasEstimated
            )
            return nil
        } catch let failure as EVMPlanError {
            guard case .insufficientNativeBalance = failure else { return nil }
            return EVMEngineMessages.specific(failure, chain: chain)
        } catch {
            return nil
        }
    }
}
