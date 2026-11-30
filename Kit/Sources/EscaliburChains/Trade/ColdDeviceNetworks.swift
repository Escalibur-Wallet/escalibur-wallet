/// O que a Escalibur Cold tem no firmware, num lugar so: as redes EVM que ele conhece pelo nome e pela moeda
/// (`apps/ethereum/networks.py` e `cow_order.CHAINS`) e, por fonte de troca, as redes em que ele le a calldata
/// (`escalibur_aggregators.py` e `escalibur_uniswap.py`, branch escalibur-uniswap). O app usa estas listas para nao cotar nem
/// montar o que o aparelho recusaria; quando o firmware ganhar uma rede, ela entra aqui e em
/// mais nenhum lugar.
public enum ColdDeviceNetworks {
    /// Ethereum, Optimism, BNB Smart Chain, Polygon, Base, Plasma, Arbitrum, Avalanche, Linea, e desde 27/11 (firmware
    /// 8b4b2c051) Unichain e Sonic.
    public static let evmChainIDs: Set<UInt64> = [1, 10, 56, 130, 137, 146, 8453, 9745, 42161, 43114, 59144]

    /// As redes de cada agregador e da Uniswap no aparelho. PancakeSwap e ShibaSwap nao estao aqui: valem nas redes em que
    /// o app tem o router (`PancakeDeployment`, `ShibaSwapDeployment`).
    public static let providerChainIDs: [TradeProvider: Set<UInt64>] = [
        .uniswap: [1, 10, 42161, 137, 56, 43114, 8453, 59144, 130],
        .velora: [1, 42161, 8453, 10, 137, 56, 43114, 130],
        .kyberSwap: [1, 42161, 8453, 10, 137, 56, 43114, 9745, 59144, 130, 146],
        .lifi: [1, 10, 42161, 8453, 137, 56, 43114, 146],
        .de1: [1, 42161, 8453, 10, 137, 56, 59144, 130],
    ]

    /// O aparelho tem esta rede EVM.
    public static func knows(_ chain: Chain) -> Bool {
        guard chain.family == .evm else { return true }
        return chain.evmChainID.map(evmChainIDs.contains) ?? false
    }
}
