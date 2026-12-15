@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// As versoes de ponte oficiais da lista embarcada (`CoinList.bridgeParents`, pedido do dono de 15/12/2026: a logo da moeda
/// achada em outra rede, "e nao so para a Shiba"). A tabela que a regra aceita na lista de agora esta escrita aqui, inteira:
/// gerar a lista de novo (tools/catalogo/gerar-catalogo.py) e mudar o conjunto quebra este teste, e alguem confere cada
/// ponte nova antes de atualizar `expected`. Le so o arquivo do repositorio, sem build do app.
@Suite("Lista embarcada: as versoes de ponte oficiais")
struct CoinListBridgeTests {
    static let root = URL(fileURLWithPath: caminhoNoAparelho(#filePath)).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let one = "0x1111111111111111111111111111111111111111"
    static let two = "0x2222222222222222222222222222222222222222"
    static let three = "0x3333333333333333333333333333333333333333"
    static let bnb = Chain.find("bnb")!

    static func catalog() throws -> CoinList {
        try CoinList(data: Data(contentsOf: root.appendingPathComponent("App/EscaliburWallet/Resources/catalogo-moedas.json")))
    }

    /// Uma lista so com estas moedas: [id, simbolo, nome, contratos por rede].
    static func innerList(_ items: [(String, String, String, [String: String])]) throws -> CoinList {
        let array: [[Any]] = items.map { [$0.0, $0.1, $0.2, NSNull(), $0.3] }
        return try CoinList(data: JSONSerialization.data(withJSONObject: array))
    }

    /// Versao de ponte -> moeda que ela representa: tudo o que a regra aceita na lista embarcada de 06/12/2026, revisado em
    /// 15/12/2026. Fora, por exemplo: a Binance-Peg de nativa ou stablecoin (BNB Chain com DOGE, XRP, DAI, USDC, ETH: ficam
    /// em casa), a "Wormhole Bridged HYPE" (o nome so casa com a copia "HYPE", e pelo simbolo sao quatro) e a
    /// "Stargate Bridged Pearl" e a Binance-Peg BUSD (o simbolo casa com mais de uma moeda).
    static let expected: [String: String] = [
        "ava-foundation-bridged-ava-bsc": "concierge-io",
        "avalanche-bridged-weth-avalanche": "weth",
        "binance-coin-wormhole": "wbnb",
        "binance-peg-bitcoin-cash": "bitcoin-cash",
        "binance-peg-eos": "eos",
        "binance-peg-filecoin": "filecoin",
        "binance-peg-firo": "zcoin",
        "binance-peg-iotex": "iotex",
        "binance-peg-ontology": "ontology",
        "binance-peg-shib": "shiba-inu",
        "binance-peg-tezos-token": "tezos",
        "binance-peg-zcash-token": "zcash",
        "bridged-nxpc": "nexpace",
        "bridged-sttia-hyperlane": "stride-staked-tia",
        "bridged-trueusd": "true-usd",
        "bridged-wavax": "wrapped-avax",
        "bridged-wbtc": "wrapped-bitcoin",
        "bridged-wrapped-ether-x-layer": "weth",
        "celer-bridged-wavax-linea": "wrapped-avax",
        "celer-bridged-wbnb-linea": "wbnb",
        "celo-bridged-wbtc-celo": "wrapped-bitcoin",
        "celo-bridged-weth-celo": "weth",
        "constitutiondao-wormhole": "constitutiondao",
        "decentraland-wormhole": "decentraland",
        "dydx-wormhole": "dydx-chain",
        "huobi-btc-wormhole": "huobi-btc",
        "layerzero-bridged-sei": "sei-network",
        "linea-bridged-gno-linea": "gnosis",
        "linea-bridged-ldo-linea": "lido-dao",
        "linea-bridged-link-linea": "chainlink",
        "linea-bridged-uni-linea": "uniswap",
        "linea-bridged-wbtc-linea": "wrapped-bitcoin",
        "omnibridge-bridged-zcash-solana": "zcash",
        "polygon-pos-bridged-weth-polygon-pos": "weth",
        "shiba-inu-wormhole": "shiba-inu",
        "sol-wormhole": "wrapped-solana",
        "stargate-bridged-shell-avalanche": "myshell",
        "stargate-bridged-usdt0": "usdt0",
        "stargate-bridged-weth": "weth",
        "superbridge-bridged-scrvusd": "savings-crvusd",
        "the-sandbox-wormhole": "the-sandbox",
        "unichain-bridged-wbtc-unichain-2": "wrapped-bitcoin",
        "unichain-bridged-weth-unichain": "weth",
        "uniswap-wormhole": "uniswap",
        "voidai-bridged-wtao-solana": "wrapped-tao",
        "wormhole-bridged-weth-celo": "weth",
        "wormhole-bridged-wrapped-sol-base": "wrapped-solana",
    ]

    @Test("A tabela de pontes da lista embarcada e exatamente a revisada")
    func table() throws {
        let list = try Self.catalog()
        let found = list.bridges
        let missing = Self.expected.filter { found[$0.key] != $0.value }
        let extra = found.filter { Self.expected[$0.key] != $0.value }
        #expect(missing.isEmpty, "a regra deixou de aceitar: \(missing.sorted { $0.key < $1.key })")
        #expect(extra.isEmpty, "a regra passou a aceitar (conferir antes de por em `expected`): \(extra.sorted { $0.key < $1.key })")
        // Nenhuma moeda da tabela fica em casa (nativa ou stablecoin da lista), e toda ela passa nas conferencias da lista.
        for (bridge, parent) in found {
            #expect(!CoinCatalog.staysHome(parent) && list.coin(id: parent) != nil, "\(bridge) -> \(parent)")
            #expect(CoinList.bridgeShaped(bridge), "\(bridge)")
        }
    }

    @Test("Fora da tabela: nativa e stablecoin da lista, copia de mesmo simbolo, a SHIB da Ethereum e as copias da SHIB")
    func notBridges() throws {
        let list = try Self.catalog()
        for id in ["binance-peg-dogecoin", "binance-peg-xrp", "binance-peg-dai", "binance-bridged-usdc-bnb-smart-chain", "ethereum-wormhole",
                   "binance-peg-avalanche", "wormhole-bridged-hype", "shiba-inu", "shiba-on-base", "niccagewaluigielmo42069inu"] {
            #expect(list.bridges[id] == nil, "\(id)")
        }
        // O contrato da Binance-Peg SHIB e o da Wormhole ligam a SHIB; o da copia "SHIBA ON BASE" nao liga nada.
        #expect(list.ties(contract: "0x2859e4544c4bb03966803b044a93563bd2d0dd4d", chain: Self.bnb, to: "shiba-inu"))
        #expect(list.ties(contract: "0xb1547683da678f2e1f003a780143ec10af8a832b", chain: Self.bnb, to: "shiba-inu"))
        #expect(!list.ties(contract: "0xfca95aeb5bf44ae355806a5ad14659c940dc6bf7", chain: Chain.find("base")!, to: "shiba-inu"))
        // A ponte so liga a moeda dela, e so com o contrato dela nesta rede.
        #expect(!list.ties(contract: "0x2859e4544c4bb03966803b044a93563bd2d0dd4d", chain: Self.bnb, to: "uniswap"))
        #expect(!list.ties(contract: Self.one, chain: Self.bnb, to: "shiba-inu"))
    }

    @Test("A regra: marca no id, mesmo simbolo, nome que casa com uma moeda so, e o contrato da propria ponte")
    func rule() throws {
        let list = try Self.innerList([
            ("foo-coin", "foo", "Foo Coin", ["ethereum": Self.three]),
            // A copia: mesmo simbolo, sem marca de ponte. Nunca liga nada, nem com o nome parecido.
            ("foo-coin-bnb", "foo", "Foo Coin BNB", ["bnb": Self.one]),
            // A ponte oficial: marca no id e o nome contem o da Foo Coin.
            ("binance-peg-foo-coin", "foo", "Binance-Peg Foo Coin", ["bnb": Self.two]),
            // Marca no id, mas o nome nao casa com nenhuma FOO, e o simbolo casa com duas: nada.
            ("bridged-foo-thing", "foo", "Bridged FOO Thing", ["polygon": Self.one]),
            // Marca no id e simbolo de outra moeda: nada.
            ("bar-wormhole", "bar", "Foo Coin (Wormhole)", ["polygon": Self.two]),
        ])
        #expect(list.bridges == ["binance-peg-foo-coin": "foo-coin"])
        #expect(list.ties(contract: Self.two, chain: Self.bnb, to: "foo-coin"))
        #expect(!list.ties(contract: Self.one, chain: Self.bnb, to: "foo-coin"))
        #expect(list.ties(contract: Self.one, chain: Self.bnb, to: "foo-coin-bnb"))
        // Duas moedas com o nome contido no da ponte: nenhuma.
        let twoNames = try Self.innerList([
            ("foo-coin", "foo", "Foo Coin", ["ethereum": Self.three]),
            ("peg-foo", "foo", "Peg Foo", [:]),
            ("binance-peg-foo", "foo", "Binance-Peg Foo Coin", ["bnb": Self.two]),
        ])
        #expect(twoNames.bridges.isEmpty)
        // So pelo simbolo, com uma moeda so desse simbolo: a ponte dela.
        let bySymbol = try Self.innerList([
            ("foo-coin", "foo", "Foo Coin", ["ethereum": Self.three]),
            ("binance-peg-foo", "foo", "Binance-Peg FOO", ["bnb": Self.two]),
        ])
        #expect(bySymbol.bridges == ["binance-peg-foo": "foo-coin"])
        // O mesmo com uma copia de mesmo simbolo: pelo simbolo sao duas, nenhuma.
        let withCopy = try Self.innerList([
            ("foo-coin", "foo", "Foo Coin", ["ethereum": Self.three]),
            ("foo-copy", "foo", "Foo Copy", ["bnb": Self.one]),
            ("binance-peg-foo", "foo", "Binance-Peg FOO", ["bnb": Self.two]),
        ])
        #expect(withCopy.bridges.isEmpty)
        // Nativa e stablecoin da lista ficam em casa, e a ponte delas tambem: a Binance-Peg DOGE e a USDC de ponte.
        let home = try Self.innerList([
            ("dogecoin", "doge", "Dogecoin", [:]),
            ("binance-peg-dogecoin", "doge", "Binance-Peg Dogecoin", ["bnb": Self.one]),
            ("usd-coin", "usdc", "USDC", [:]),
            ("bridged-usdc-polygon", "usdc", "Bridged USDC (Polygon)", ["polygon": Self.two]),
        ])
        #expect(home.bridges.isEmpty)
        // Isca no nome da ponte: nada.
        let bait = try Self.innerList([
            ("foo-coin", "foo", "Foo Coin", ["ethereum": Self.three]),
            ("binance-peg-foo", "foo", "Binance-Peg Foo Coin claim at foo.io", ["bnb": Self.two]),
        ])
        #expect(bait.bridges.isEmpty)
    }
}
