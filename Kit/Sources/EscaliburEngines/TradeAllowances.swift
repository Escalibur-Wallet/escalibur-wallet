import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Uma autorizacao que esta valendo: o dono deixou `spender` gastar `amount` de `asset` (tela Autorizacoes, 08/12/2026).
public struct TradeAllowance: Sendable, Equatable, Identifiable {
    public var id: String { "\(asset.chainID)|\(asset.id)|\(spender.checksummed)" }
    public let asset: Asset
    public let spender: EVMAddress
    /// Quem e o spender, pelo nome que a carteira conhece (o router da troca, a ponte).
    public let spenderName: String
    public let amount: BigUInt

    public init(asset: Asset, spender: EVMAddress, spenderName: String, amount: BigUInt, keep: BigUInt = 0, restore: Bool = false) {
        self.asset = asset
        self.spender = spender
        self.spenderName = spenderName
        self.amount = amount
        self.keep = keep
        self.restore = restore
    }

    /// C3 (B3, 08/12/2026): a autorizacao do livro de ordem limite ficou ABAIXO do que as ordens abertas usam (a reducao do USDT
    /// em duas transacoes: o `approve(0)` entrou e o `approve(valor)` nao). O plano e `approve(spender, keep)` EXATO, so para o
    /// VaultRelayer da CoW e o router da 1inch, e `keep` nunca passa da soma das ordens abertas (`limitAllowanceShort`).
    public var restore = false

    /// Baixo 7 do fecho de 08/12/2026: o teto da volta, que e o `keep` da reducao que acabou de confirmar. Quem pede a volta
    /// (a tela) passa esse valor ao motor (`limitAllowanceShort`), e o plano recusa `keep` acima dele (`planRevoke`): a volta
    /// nunca autoriza mais do que a reducao tinha deixado.
    public var restoreCeiling: BigUInt?

    /// O que fica autorizado depois: zero na retirada; na reducao (08/12/2026), a soma do que as ordens abertas daquele
    /// livro ainda vendem. Nunca abaixo disso.
    public var keep: BigUInt = 0

    /// "ilimitada" a partir de 2^255; senao o valor e o simbolo.
    /// A conferencia da tela (iOS e Android) do plano da retirada ou da reducao: so `approve` ao contrato do token pedido, sem
    /// valor; `approve(spender, keep)`, e no token que exige zerar antes (USDT) reduzindo, `approve(spender, 0)` antes, nonces
    /// seguidos (08/12/2026).
    public func matches(_ plan: SigningPlan) -> Bool {
        guard plan.review.kind == .revoke, case .token(let contract) = asset.kind, let token = try? EVMAddress(contract) else { return false }
        let transactions = plan.transactions.compactMap { $0 as? EVMTransaction }
        guard transactions.count == plan.transactions.count, transactions.allSatisfy({ $0.to == token && $0.value.isZero }) else { return false }
        if restore, keep.isZero || ![CoWProtocol.vaultRelayer, OneInchProtocol.router].contains(spender) { return false }
        let zeroFirst = !restore && !keep.isZero && EVMPlanner.requiresZeroFirstApproval(chainID: plan.chain.evmChainID, contract: token)
        let expected = (zeroFirst ? [ERC20.approve(spender: spender, amount: 0)] : []) + [ERC20.approve(spender: spender, amount: keep)]
        guard transactions.map(\.data) == expected else { return false }
        return zip(transactions, transactions.dropFirst()).allSatisfy { $1.nonce == $0.nonce + 1 }
    }

    /// O que fica autorizado na reducao, como a tela mostra.
    public var keepText: String { TradeAllowance(asset: asset, spender: spender, spenderName: spenderName, amount: keep).amountText }

    public var amountText: String {
        guard case .token(let contract) = asset.kind, let address = try? EVMAddress(contract),
              let chain = Chain.all.first(where: { $0.id == asset.chainID }), let decimals = UInt8(exactly: asset.decimals)
        else { return "" }
        return TradeText.allowance(amount, .token(EVMToken(chain: chain, contract: address, symbol: asset.symbol, decimals: decimals)))
    }
}

/// Os contratos que a carteira autoriza a gastar numa rede, com o nome que a tela mostra: os routers da troca, o
/// VaultRelayer da CoW, o Permit2, o router da 1inch e os contratos das pontes.
public enum TradeAllowanceSpenders {
    public static func known(on chain: Chain) -> [(address: EVMAddress, name: String)] {
        var out = [(EVMAddress, String)]()
        func add(_ address: EVMAddress, _ name: String) {
            if !out.contains(where: { $0.0 == address }) { out.append((address, name)) }
        }
        for router in TradeAllowlist.routers(on: chain) { add(router.spender, router.provider.displayName) }
        if CoWProtocol.supports(chain) { add(CoWProtocol.vaultRelayer, "CoW Swap") }
        // `deployed`, e nao `supports` (B2, revisao final de 08/12/2026, como `usesOneInch`): com o interruptor da 1inch
        // desligado numa versao futura, a autorizacao ja dada ao router dela continua valendo na rede, e a tela tem de mostra-la.
        if OneInchProtocol.deployed(chain) { add(OneInchProtocol.router, "1inch") }
        add(EIP712ValidatedMessage.permit2, "Permit2")
        if let bridge = BridgeAllowlist.chain(chain) {
            if bridge.cctp != nil { add(BridgeAllowlist.tokenMessenger, "Circle CCTP") }
            if let across = bridge.across { add(across.spokePool, "Across") }
        }
        if let mesh = USDT0Mesh.source(chain) { add(mesh.oft, "USDT0") }
        return out
    }
}
