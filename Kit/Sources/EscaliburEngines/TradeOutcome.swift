import EscaliburChains
import EscaliburCore
import Foundation

/// Como a rede respondeu as transacoes de uma troca enviada, todas e nao so a ultima (quarta passada da
/// auditoria de 03/11/2026): na troca dividida em pernas, uma perna do meio que reverte nao podia sumir
/// atras de uma ultima confirmada. A mesma regra no iOS e no Android.
public enum TradeOutcome: Sendable, Equatable {
    case pending
    /// Todas confirmaram; o detalhe e o da ultima.
    case done(detail: String?)
    /// Uma falhou na rede. `partial`: outra que move valor (nao uma autorizacao) confirmou, e parte da troca saiu.
    case failed(reason: String, partial: Bool)

    /// `statuses`: o resultado final de cada transacao que ja tem um (sem entrada, ainda pendente). Uma falha so
    /// vira o resultado quando nenhuma outra esta pendente: a perna paralela ainda pode confirmar, e a tela diria
    /// que nada saiu (quinta passada da auditoria de 03/11/2026).
    public static func of(_ plan: SigningPlan?, ids: [String], statuses: [String: TransferStatus]) -> TradeOutcome {
        guard !ids.isEmpty else { return .pending }
        let statuses = settled(plan, ids: ids, statuses: statuses)
        for id in ids {
            guard let status = statuses[id] else { return .pending }
            if case .pending = status { return .pending }
        }
        for id in ids {
            guard case .failed(let reason)? = statuses[id] else { continue }
            let moved = ids.indices.contains { index in
                guard case .confirmed? = statuses[ids[index]] else { return false }
                return !isApproval(plan, at: index)
            }
            return .failed(reason: reason, partial: moved)
        }
        var detail: String?
        for id in ids {
            guard case .confirmed(let text)? = statuses[id] else { return .pending }
            detail = text
        }
        return .done(detail: detail)
    }

    /// C9 (08/12/2026): a autorizacao antes de uma troca que ja confirmou entrou num bloco (nonce menor, mesma conta), e
    /// ler o recibo dela nao muda o resultado. Ela conta como confirmada e sai das leituras (`toRead`).
    static func settled(_ plan: SigningPlan?, ids: [String], statuses: [String: TransferStatus]) -> [String: TransferStatus] {
        var out = statuses
        for index in ids.indices where out[ids[index]] == nil && isApproval(plan, at: index) {
            let later = ids.indices.contains { other in
                guard other > index, !isApproval(plan, at: other), case .confirmed? = statuses[ids[other]] else { return false }
                return true
            }
            if later { out[ids[index]] = .confirmed(detail: nil) }
        }
        return out
    }

    /// As transacoes ainda a perguntar a rede: sem resposta final e fora das autorizacoes ja cobertas pela troca confirmada.
    /// A troca primeiro: confirmada, as autorizacoes antes dela nem sao lidas.
    public static func toRead(_ plan: SigningPlan?, ids: [String], statuses: [String: TransferStatus]) -> [String] {
        let known = settled(plan, ids: ids, statuses: statuses)
        return ids.reversed().filter { known[$0] == nil }
    }

    /// Uma passada de leitura: pergunta a rede por cada transacao que ainda falta, a troca antes. A lista e refeita a cada
    /// resposta: a troca que confirma NESTA passada ja tira da leitura as autorizacoes antes dela (B4, 08/12/2026; antes a
    /// lista era feita uma vez por passada, e a autorizacao ainda era lida na passada em que a troca confirmava). O mesmo
    /// laco no iOS e no Android.
    public static func readPass(_ plan: SigningPlan?, ids: [String], statuses: [String: TransferStatus],
                                status: @Sendable (String) async -> TransferStatus) async -> [String: TransferStatus] {
        var known = statuses
        var asked = Set<String>()
        while let id = toRead(plan, ids: ids, statuses: known).first(where: { !asked.contains($0) }) {
            asked.insert(id)
            let now = await status(id)
            if case .pending = now { continue }
            known[id] = now
        }
        return known
    }

    /// Quando ler o resultado da troca (C9): na Ethereum, o primeiro bloco leva uns 12 segundos, e perguntar antes so gasta
    /// leitura; nas outras, 2 segundos. Depois, a cada 4 segundos.
    public static func firstRead(_ chain: Chain) -> Duration { chain.evmChainID == 1 ? .seconds(12) : .seconds(2) }
    public static let readEvery: Duration = .seconds(4)

    /// A troca falhou na rede e a autorizacao exata que o plano deu ficou valendo (F3b): o que retirar. `nil` sem
    /// autorizacao no plano, ou com parte da troca saida. Na troca pela Uniswap a autorizacao do token e ao Permit2, e a
    /// permissao do Permit2 ao router (`Permit2.approve`) vem depois: o que se oferece retirar e a do token ao Permit2,
    /// tambem quando o plano so levou a permissao (o token ja estava autorizado ao Permit2).
    public static func allowanceLeft(_ plan: SigningPlan?, sell: Asset, outcome: TradeOutcome) -> TradeAllowance? {
        guard case .failed(_, let partial) = outcome, !partial, let plan, plan.review.kind == .swap,
              case .token(let contract) = sell.kind, sell.chainID == plan.chain.id, let token = try? EVMAddress(contract) else { return nil }
        let transactions = plan.transactions.compactMap { $0 as? EVMTransaction }
        for transaction in transactions.reversed() {
            guard transaction.to == token, transaction.value.isZero, transaction.data.count == 68,
                  Array(transaction.data.prefix(4)) == approveSelector,
                  let spender = try? EVMAddress("0x" + Hex.encode(Array(transaction.data[16..<36]))),
                  let amount = try? ERC20.decodeUInt256(Array(transaction.data[36..<68])), !amount.isZero else { continue }
            let name = TradeAllowanceSpenders.known(on: plan.chain).first { $0.address == spender }?.name ?? spender.checksummed
            return TradeAllowance(asset: sell, spender: spender, spenderName: name, amount: amount)
        }
        for transaction in transactions.reversed() {
            // `approve(token, spender, uint160 valor, uint48 prazo)` do Permit2: o token e o primeiro argumento.
            guard transaction.to == EIP712ValidatedMessage.permit2, transaction.value.isZero, transaction.data.count == 132,
                  Array(transaction.data.prefix(4)) == permit2ApproveSelector, Array(transaction.data[16..<36]) == token.bytes,
                  transaction.data[4..<16].allSatisfy({ $0 == 0 }),
                  let amount = try? ERC20.decodeUInt256(Array(transaction.data[68..<100])), !amount.isZero else { continue }
            // O nome e o da lista de Autorizacoes, para a mesma autorizacao ter o mesmo nome nas duas telas.
            let permit2 = EIP712ValidatedMessage.permit2
            let name = TradeAllowanceSpenders.known(on: plan.chain).first { $0.address == permit2 }?.name ?? "Permit2"
            return TradeAllowance(asset: sell, spender: permit2, spenderName: name, amount: amount)
        }
        return nil
    }

    static let approveSelector: [UInt8] = [0x09, 0x5e, 0xa7, 0xb3]
    /// `approve(address,address,uint160,uint48)` do Permit2.
    static let permit2ApproveSelector: [UInt8] = [0x87, 0x51, 0x7c, 0x45]

    /// A transacao do plano nesta posicao e uma autorizacao (sem valor): o `approve` do token, ou a permissao do Permit2
    /// ao router (`Permit2.approve`, na troca pela Uniswap). Nenhuma das duas move nada. Sem a segunda, a troca pela
    /// Uniswap que revertia virava "parte da troca saiu", e o cartao de retirar a autorizacao sumia (M2, 08/12/2026).
    static func isApproval(_ plan: SigningPlan?, at index: Int) -> Bool {
        guard let plan, plan.transactions.indices.contains(index), let transaction = plan.transactions[index] as? EVMTransaction,
              transaction.value.isZero else { return false }
        let selector = Array(transaction.data.prefix(4))
        if selector == approveSelector { return true }
        return transaction.to == EIP712ValidatedMessage.permit2 && selector == permit2ApproveSelector
    }
}
