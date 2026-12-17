import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Uma autorizacao que esta valendo: o dono deixou `spender` gastar `amount` de `asset` (08/12/2026).
public struct TradeAllowance: Sendable, Equatable, Identifiable {
    public var id: String { "\(asset.chainID)|\(asset.id)|\(spender.checksummed)" }
    public let asset: Asset
    public let spender: EVMAddress
    /// Quem e o spender, pelo nome que a carteira conhece (o router da troca, a ponte).
    public let spenderName: String
    public let amount: BigUInt

    public init(asset: Asset, spender: EVMAddress, spenderName: String, amount: BigUInt) {
        self.asset = asset
        self.spender = spender
        self.spenderName = spenderName
        self.amount = amount
    }

    /// "ilimitada" a partir de 2^255; senao o valor e o simbolo.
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
