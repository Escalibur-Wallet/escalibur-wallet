import EscaliburCore
import Foundation

// A allowlist de routers, compilada.
//
// Para cada rede e provedor: o `to` aceito, o spender que recebe o approve exato, as
// funcoes aceitas (seletores tirados do ABI verificado) e como conferir que o codigo
// atras do endereco ainda e o que foi auditado. A allowlist vive no binario: a config
// remota so pode desligar provedor, nunca acrescentar endereco (docs/blockchain.md 3.5).
//
// Conferencia feita em 25/09/2026, para cada endereco e cada uma das 7 redes:
// - `eth_getCode` nao vazio em dois RPCs;
// - codigo verificado no Sourcify (sourcify.dev/server/v2/contract/<chainId>/<endereco>):
//   AugustusV6 (solc 0.8.22), MetaAggregationRouterV2, GenericSwapFacetV3,
//   OpenOceanExchange (implementacao atras do proxy);
// - o endereco devolvido pela API ao vivo (`to` da transacao e `approvalAddress`/
//   `tokenTransferProxy`/`routerAddress`) bateu com o daqui.
//
// Segunda leva, conferida em 26/09/2026 do mesmo jeito (codigo em dois RPCs, Sourcify ou
// explorador, `to` da API ao vivo): Plasma, Linea, Unichain e Sonic. Cada provedor so
// entra onde tudo fechou; o que ficou de fora esta dito na lista do provedor.

/// Como conferir, antes de assinar, que o codigo atras do router e o que foi lido.
public enum TradeRouterPin: Sendable, Equatable {
    /// Contrato sem proxy: o codigo e imutavel. A Augustus V6.2 e um diamond, mas
    /// `swapExactAmountIn` esta no bytecode principal (Routers.sol), e funcao declarada
    /// tem precedencia sobre o fallback de facetas.
    case immutable
    /// Proxy EIP-1967: a implementacao no slot
    /// `0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc` tem de ser
    /// esta. Upgrade do dono do proxy desliga o provedor ate a proxima versao do app.
    case eip1967(implementation: EVMAddress)
    /// Diamond EIP-2535: `facetAddress(seletor)` tem de devolver esta faceta para cada
    /// seletor aceito.
    case diamondFacet(EVMAddress)

    /// `keccak256("eip1967.proxy.implementation") - 1`.
    public static let eip1967ImplementationSlot = [UInt8](hex: "360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc")!

    /// `facetAddress(bytes4)` do DiamondLoupe (EIP-2535).
    public static let facetAddressFunction = try! ABIFunction("facetAddress(bytes4)")  // cdffacc6

    /// O endereco que a leitura na cadeia tem de devolver; `nil` se nao ha o que ler.
    public var expected: EVMAddress? {
        switch self {
        case .immutable: return nil
        case .eip1967(let implementation): return implementation
        case .diamondFacet(let facet): return facet
        }
    }
}

/// Um router aceito numa rede.
public struct TradeRouter: Sendable, Equatable {
    public let provider: TradeProvider
    public let chainID: UInt64
    /// O `to` da transacao de troca.
    public let address: EVMAddress
    /// Quem recebe o `approve` exato do token vendido.
    public let spender: EVMAddress
    public let pin: TradeRouterPin
    /// As funcoes aceitas. Seletor fora desta lista e recusado antes de decodificar.
    public let functions: [ABIFunction]
    /// LI.FI: o contrato de taxa que pode aparecer dentro do `swapData`.
    public let feeForwarder: EVMAddress?

    public var selectors: Set<[UInt8]> { Set(functions.map(\.selector)) }

    /// O router puxa o token pelo Permit2 (Uniswap): o approve exato vai ao Permit2, e o
    /// plano soma a permissao do Permit2 a este router (`EVMPermit2Approval`).
    public var viaPermit2: Bool { spender == EIP712ValidatedMessage.permit2 }

    /// A calldata de `facetAddress(seletor)` para cada seletor aceito (so diamond).
    public var facetQueries: [[UInt8]] {
        guard case .diamondFacet = pin else { return [] }
        return functions.compactMap { function in
            try? TradeRouterPin.facetAddressFunction.encodeCall([.fixedBytes(function.selector)])
        }
    }
}

public enum TradeAllowlist {
    static func address(_ hex: String) -> EVMAddress {
        EVMAddress(uncheckedBytes: [UInt8](hex: hex)!)
    }

    /// As redes EVM com troca, pelo chainId compilado: as 7 da v1 e Plasma, Linea,
    /// Unichain e Sonic.
    static let evmChainIDs: [UInt64] = [1, 42161, 8453, 10, 137, 56, 43114, 9745, 59144, 130, 146]

    // MARK: Velora (ex-ParaSwap), Augustus V6.2

    /// Mesmo endereco em todas as redes da Velora. Fonte: developers.velora.xyz,
    /// "Augustus v6.2 smart contracts"; Sourcify "AugustusV6" em cada uma;
    /// `contractAddress` e `tokenTransferProxy` da API ao vivo. O spender e o proprio
    /// router (v6.2 nao tem TokenTransferProxy separado).
    static let velora = address("6a000f20005980200259b80c5102003040001068")
    /// As 7 da v1 e a Unichain. A pagina da Velora nao lista mais Plasma nem Sonic, e a
    /// API responde 503 para as duas.
    static let veloraChainIDs: Set<UInt64> = [1, 42161, 8453, 10, 137, 56, 43114, 130]

    // MARK: KyberSwap, MetaAggregationRouterV2

    /// Mesmo endereco em todas as redes. Fonte: docs.kyberswap.com (Aggregator API,
    /// "router address"); Sourcify "MetaAggregationRouterV2" em cada uma (solc 0.8.9 ou
    /// 0.8.17 conforme a rede); `routerAddress` da API ao vivo. Sem proxy: `Ownable` so
    /// mexe em whitelist e resgate.
    static let kyber = address("6131b5fae19ea4f9d964eac0408e4408b66337b5")
    /// Todas as redes com troca: a API atende `plasma`, `linea`, `unichain` e `sonic`
    /// (nao atende X Layer nem Celo).
    static let kyberChainIDs: Set<UInt64> = [1, 42161, 8453, 10, 137, 56, 43114, 9745, 59144, 130, 146]

    // MARK: LI.FI, LiFiDiamond

    /// Mesmo diamond nas 7 redes e na Sonic. Fonte: github.com/lifinance/contracts,
    /// deployments/<rede>.json (`LiFiDiamond`, `GenericSwapFacetV3`, `FeeForwarder`),
    /// conferido com `facetAddress(seletor)` na cadeia em 25/09/2026. O
    /// `swapTokensGeneric` antigo nao esta mais no diamond (facetAddress devolve zero),
    /// entao a v1 so aceita as seis funcoes da GenericSwapFacetV3.
    ///
    /// Sonic (26/09/2026): diamond e faceta `0xf24c...1715` com Sourcify, os seis
    /// seletores devolvem a faceta em dois RPCs, FeeForwarder com o mesmo bytecode da
    /// Base. Plasma, Linea e Unichain ficam de fora: la o diamond e o FeeForwarder estao
    /// em outros enderecos (deployments/plasma.json, linea.json, unichain.json), e esta
    /// allowlist so conhece um diamond.
    static let lifiDiamond = address("1231deb6f5749ef6ce6943a275a1d3e7486f4eae")
    /// FeeForwarder 2.0.0, mesmo endereco e mesmo codehash nas 7 redes e na Sonic
    /// (Sourcify na Base).
    static let lifiFeeForwarder = address("ce40449b773a3e6e5e769adb4e567179d4828cbd")
    ///
    /// A faceta, conferida de novo em 07/12/2026 (pentest final; a rotina esta em docs/blockchain.md 3.5.1). A LI.FI trocou
    /// a GenericSwapFacetV3 das oito redes pela 2.0.0, no mesmo endereco em todas, e as fixadas antes (0x8c9d...7790,
    /// 0x8dfd...c665, 0x31a9...5f5f e 0xf24c...1715) deixaram de responder pelos seis seletores. O que foi lido:
    /// - `facetAddress(seletor)` do diamond devolve 0x02Db8a1c2170AEE6cd17715EcD1c567C9B296E2c para os seis seletores, em
    ///   duas fontes de RPC por rede (PublicNode e outra: dRPC, o RPC oficial da rede ou a dataseed da BNB), nas oito;
    /// - `eth_getCode` da faceta igual nas oito (7.625 bytes, keccak256 0xe014807a...99545040), e igual ao bytecode que o
    ///   Sourcify guarda;
    /// - Sourcify, match exato de criacao e de execucao nas oito: "GenericSwapFacetV3" (`@custom:version 2.0.0`), solc
    ///   0.8.29, os mesmos dez arquivos em todas; o fonte inteiro lido e comparado linha a linha com o da faceta anterior;
    /// - o que o `LiFiCalldata` assume continua valendo: as seis assinaturas (os seletores sao os mesmos) e o `SwapData`
    ///   de sete campos na mesma ordem; o deposito so por `transferFrom(msg.sender)` do `sendingAssetId` (no Single, o
    ///   unico passo; no Multiple, os passos com `requiresDeposit`); o `minAmountOut` conferido no saldo final do diamond; a
    ///   entrega do saldo inteiro ao `_receiver`; a moeda nativa como endereco zero (`NATIVE_ADDRESS()` lido na faceta: zero);
    /// - o que mudou, tudo para o mais estrito ou sem efeito no que a carteira confere: a lista de permitidos passou a ser
    ///   por par contrato e seletor (`contractSelectorIsAllowed`), o `approveTo` diferente do `callTo` precisa estar na lista
    ///   como alvo so de aprovacao (seletor 0xffffffff), deposito de moeda nativa com `requiresDeposit` agora reverte, a
    ///   sobra do token vendido volta ao dono so acima de 1 unidade minima (1 wei pode ficar no diamond), e as bibliotecas
    ///   de transferencia sao as da solady.
    /// Sem funcao nova: o diamond roteia para a faceta os seis seletores e o getter `NATIVE_ADDRESS()`.
    static let lifiFacets: [UInt64: EVMAddress] = [
        1: lifiFacetV3,
        10: lifiFacetV3,
        42161: lifiFacetV3,
        8453: lifiFacetV3,
        137: lifiFacetV3,
        56: lifiFacetV3,
        43114: lifiFacetV3,
        146: lifiFacetV3,
    ]
    /// GenericSwapFacetV3 2.0.0, o mesmo endereco e o mesmo codigo nas oito redes.
    static let lifiFacetV3 = address("02db8a1c2170aee6cd17715ecd1c567c9b296e2c")

    // MARK: De¹ (ex-OpenOcean), OpenOceanExchange

    /// Proxy transparente, mesmo endereco em todas as redes; a implementacao muda por
    /// rede e fica fixada aqui. So entram as redes em que a implementacao esta
    /// verificada: Sourcify em Ethereum, Arbitrum, Base, OP, BNB e Linea; Blockscout na
    /// Polygon e na Unichain, todas "OpenOceanExchange" com solc 0.8.9. Ficam de fora a
    /// Avalanche (`0x6a27...f993`) e a Plasma (`0xed85...4615`), com implementacao sem
    /// codigo verificado em nenhum explorador que conferimos, e a Sonic: la a
    /// implementacao `0x8d2b...be74` esta verificada (SonicScan), mas a API devolve a
    /// venda de S sem o endereco 0xEeee e com `flags` 0, e a validacao recusa a calldata
    /// (conferido ao vivo em 26/09/2026).
    static let de1Proxy = address("6352a56caadc4f1e25cd6c75970fa768a3304e64")
    static let de1Implementations: [UInt64: EVMAddress] = [
        1: address("e29b6b6e96befe1e9c6f948bcb5a3f71058bda9b"),
        42161: address("94e8da4a7707b2edd1688c1ab3b09fd0fb8267eb"),
        8453: address("201263cea08e8f1d6e2fdd1fd2ca44bf6145e2af"),
        10: address("dcbf4cb83d27c408b30dd7f39bfcabd7176b1ba3"),
        137: address("2691f337abeb0146f16441ca4f82f363275851d5"),
        56: address("86f2058ba5e1466260055d1f3dab38b15f98be09"),
        59144: address("1aa298ae7c53d8dafa200ed49608649bfa76a446"),
        130: address("170100a288dc3d7e83fea20441f98166b15b6df0"),
    ]

    // MARK: Consulta

    /// O router de um provedor numa rede, ou `nil` se o provedor nao atende ali.
    public static func router(for provider: TradeProvider, on chain: Chain) -> TradeRouter? {
        guard chain.family == .evm, let chainID = chain.evmChainID, evmChainIDs.contains(chainID) else { return nil }
        switch provider {
        case .velora:
            guard veloraChainIDs.contains(chainID) else { return nil }
            return TradeRouter(provider: .velora, chainID: chainID, address: velora, spender: velora,
                               pin: .immutable, functions: VeloraCalldata.functions, feeForwarder: nil)
        case .kyberSwap:
            guard kyberChainIDs.contains(chainID) else { return nil }
            return TradeRouter(provider: .kyberSwap, chainID: chainID, address: kyber, spender: kyber,
                               pin: .immutable, functions: KyberCalldata.functions, feeForwarder: nil)
        case .lifi:
            guard let facet = lifiFacets[chainID] else { return nil }
            return TradeRouter(provider: .lifi, chainID: chainID, address: lifiDiamond, spender: lifiDiamond,
                               pin: .diamondFacet(facet), functions: LiFiCalldata.functions, feeForwarder: lifiFeeForwarder)
        case .de1:
            guard let implementation = de1Implementations[chainID] else { return nil }
            return TradeRouter(provider: .de1, chainID: chainID, address: de1Proxy, spender: de1Proxy,
                               pin: .eip1967(implementation: implementation), functions: De1Calldata.functions, feeForwarder: nil)
        case .uniswap:
            // O token vendido e aprovado ao Permit2, e o Permit2 da ao router a permissao
            // exata de 30 minutos (`TradeRouter.viaPermit2`). Router sem proxy.
            guard let deployment = UniswapDeployment.all[chainID] else { return nil }
            return TradeRouter(provider: .uniswap, chainID: chainID, address: deployment.router, spender: EIP712ValidatedMessage.permit2,
                               pin: .immutable, functions: UniswapCalldata.functions, feeForwarder: nil)
        case .pancakeswap:
            // SmartRouter sem proxy, com o approve exato a ele mesmo. O `Ownable` dele so
            // mexe na rota de stable swap, que a carteira nao monta.
            guard let deployment = PancakeDeployment.all[chainID] else { return nil }
            return TradeRouter(provider: .pancakeswap, chainID: chainID, address: deployment.router, spender: deployment.router,
                               pin: .immutable, functions: PancakeCalldata.functions, feeForwarder: nil)
        case .shibaswap:
            // UniswapV2Router02 sem proxy e sem dono, com o approve exato a ele mesmo.
            guard let deployment = ShibaSwapDeployment.all[chainID] else { return nil }
            return TradeRouter(provider: .shibaswap, chainID: chainID, address: deployment.router, spender: deployment.router,
                               pin: .immutable, functions: ShibaSwapCalldata.functions, feeForwarder: nil)
        }
    }

    /// Todos os routers aceitos numa rede.
    public static func routers(on chain: Chain) -> [TradeRouter] {
        TradeProvider.allCases.compactMap { router(for: $0, on: chain) }
    }

    /// Os spenders de troca de uma rede, para a tela de aprovacoes vigentes e revogacao
    /// (docs/seguranca.md 4.4), incluindo o VaultRelayer da CoW.
    public static func spenders(on chain: Chain) -> Set<EVMAddress> {
        var out = Set(routers(on: chain).map(\.spender))
        if CoWProtocol.supports(chain) { out.insert(CoWProtocol.vaultRelayer) }
        return out
    }
}
