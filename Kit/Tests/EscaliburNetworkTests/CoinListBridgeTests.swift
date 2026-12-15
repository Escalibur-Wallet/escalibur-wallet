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
    /// "Stargate Bridged Pearl" e a Binance-Peg BUSD (o simbolo casa com mais de uma moeda). Fora tambem as de
    /// `CoinList.deniedBridges` e a TrueUSD como moeda (`deniedBridgeParents`), emissor sem confirmacao (pentest de
    /// fechamento de 15/12/2026, L3/L4; ver `denied`). Cada ponte leva os contratos que tem na lista embarcada, por rede
    /// (todas as redes do app, como a lista guarda: minusculos na EVM), gerados da `catalogo-moedas.json` de 15/12/2026: gerar
    /// a lista de novo e mudar um contrato quebra o teste (pentest de fechamento de 15/12/2026, L1).
    static let expected: [String: (parent: String, contracts: [String: String])] = [
        "avalanche-bridged-weth-avalanche": ("weth", ["avalanche": "0x49d5c2bdffac6ce2bfdb6640f4f80f226bc10bab"]),
        "binance-coin-wormhole": ("wbnb", ["avalanche": "0x442f7f22b1ee2c842beaff52880d4573e9201158", "ethereum": "0x418d75f65a02b3d53b2418fb8e1fe493759c7605", "polygon": "0xecdcb5b88f8e3c15f95c720c51c71c9e2080525d", "solana": "9gP2kCy3wA1ctvYWQk75guqXuHfrEomqydHLtcTCqiLa"]),
        "binance-peg-bitcoin-cash": ("bitcoin-cash", ["bnb": "0x8ff795a6f4d97e7887c79bea79aba5cc76444adf"]),
        "binance-peg-eos": ("eos", ["bnb": "0x56b6fb708fc5732dec1afc8d8556423a2edccbd6"]),
        "binance-peg-filecoin": ("filecoin", ["bnb": "0x0d8ce2a99bb6e3b7db580ed848240e4a0f9ae153"]),
        "binance-peg-firo": ("zcoin", ["bnb": "0xd5d0322b6bab6a762c79f8c81a0b674778e13aed"]),
        "binance-peg-iotex": ("iotex", ["bnb": "0x9678e42cebeb63f23197d726b29b1cb20d0064e5"]),
        "binance-peg-ontology": ("ontology", ["bnb": "0xfd7b3a77848f1c2d67e05e54d78d174a0c850335"]),
        "binance-peg-shib": ("shiba-inu", ["bnb": "0x2859e4544c4bb03966803b044a93563bd2d0dd4d"]),
        "binance-peg-tezos-token": ("tezos", ["bnb": "0x16939ef78684453bfdfb47825f8a5f714f12623a"]),
        "binance-peg-zcash-token": ("zcash", ["bnb": "0x1ba42e5193dfa8b03d15dd1b86a3113bbbef8eeb"]),
        "bridged-wrapped-ether-x-layer": ("weth", ["xlayer": "0x5a77f1443d16ee5761d310e38b62f77f726bc71c"]),
        "celo-bridged-wbtc-celo": ("wrapped-bitcoin", ["celo": "0x8ac2901dd8a1f17a1a4768a6ba4c3751e3995b2d"]),
        "celo-bridged-weth-celo": ("weth", ["celo": "0xd221812de1bd094f35587ee8e174b07b6167d9af"]),
        "constitutiondao-wormhole": ("constitutiondao", ["solana": "CobcsUrt3p91FwvULYKorQejgsm5HoQdv5T8RUZ6PnLA"]),
        "decentraland-wormhole": ("decentraland", ["solana": "7dgHoN8wBZCc5wbnQ2C47TDnBMAxG4Q5L3KjP67z8kNi"]),
        "dydx-wormhole": ("dydx-chain", ["solana": "4Hx6Bj56eGyw8EJrrheM6LBQAvVYRikYCWsALeTrwyRU"]),
        "huobi-btc-wormhole": ("huobi-btc", ["solana": "7dVH61ChzgmN9BwG4PkzwRP8PbYwPJ7ZPNF2vamKT2H8"]),
        "linea-bridged-gno-linea": ("gnosis", ["linea": "0xe516a5cff996cc399efbb48355fd5ab83438e7a9"]),
        "linea-bridged-ldo-linea": ("lido-dao", ["linea": "0x0e076aafd86a71dceac65508daf975425c9d0cb6"]),
        "linea-bridged-link-linea": ("chainlink", ["linea": "0x5b16228b94b68c7ce33af2acc5663ebde4dcfa2d"]),
        "linea-bridged-uni-linea": ("uniswap", ["linea": "0x636b22bc471c955a8db60f28d4795066a8201fa3"]),
        "linea-bridged-wbtc-linea": ("wrapped-bitcoin", ["linea": "0x3aab2285ddcddad8edf438c1bab47e1a9d05a9b4"]),
        "omnibridge-bridged-zcash-solana": ("zcash", ["solana": "A7bdiYdS5GjqGFtxf17ppRHtDKPkkRqbKtR27dxvQXaS"]),
        "polygon-pos-bridged-weth-polygon-pos": ("weth", ["polygon": "0x7ceb23fd6bc0add59e62ac25578270cff1b9f619"]),
        "shiba-inu-wormhole": ("shiba-inu", ["bnb": "0xb1547683da678f2e1f003a780143ec10af8a832b", "solana": "CiKu4eHsVrc1eueVQeHn7qhXTcVu95gSQmBpX4utjL9z"]),
        "sol-wormhole": ("wrapped-solana", ["arbitrum": "0x2bcc6d6cdbbdc0a4071e48bb3b969b06b3330c07", "avalanche": "0xfe6b19286885a4f7f55adad09c3cd1f906d2478f", "bnb": "0xfa54ff1a158b5189ebba6ae130ced6bbd3aea76e", "ethereum": "0xd31a59c85ae9d8edefec411d448f90841571b89c", "polygon": "0xd93f7e271cb87c23aaa73edc008a79646d1f9912", "unichain": "0xbde8a5331e8ac4831cf8ea9e42e229219eafab97"]),
        "stargate-bridged-weth": ("weth", ["plasma": "0x9895d81bb462a195b4922ed7de0e3acd007c32cb"]),
        "the-sandbox-wormhole": ("the-sandbox", ["solana": "49c7WuCZkQgc3M4qH8WuEUNXfgwupZf1xqWkDQ7gjRGt"]),
        "unichain-bridged-wbtc-unichain-2": ("wrapped-bitcoin", ["unichain": "0x927b51f251480a681271180da4de28d44ec4afb8"]),
        "unichain-bridged-weth-unichain": ("weth", ["unichain": "0x4200000000000000000000000000000000000006"]),
        "uniswap-wormhole": ("uniswap", ["solana": "8FU95xFJhUUkyyCLU13HSzDLs7oC4QZdXQHL6SCeab36"]),
        "voidai-bridged-wtao-solana": ("wrapped-tao", ["solana": "9wAKgC8zXwSGaNgtkoNeFFkAfuBkW4BfUUuPkrx6nrQQ"]),
        "wormhole-bridged-weth-celo": ("weth", ["celo": "0x66803fb87abd4aac3cbb3fad7c3aa01f6f3fb207"]),
        "wormhole-bridged-wrapped-sol-base": ("wrapped-solana", ["base": "0x1c61629598e4a901136a81bc138e5828dc150d67"]),
    ]

    @Test("A tabela de pontes da lista embarcada e exatamente a revisada")
    func table() throws {
        let list = try Self.catalog()
        let found = list.bridges
        let missing = Self.expected.filter { found[$0.key] != $0.value.parent }.map { ($0.key, $0.value.parent) }
        let extra = found.filter { Self.expected[$0.key]?.parent != $0.value }
        #expect(missing.isEmpty, "a regra deixou de aceitar: \(missing.sorted { $0.0 < $1.0 })")
        #expect(extra.isEmpty, "a regra passou a aceitar (conferir antes de por em `expected`): \(extra.sorted { $0.key < $1.key })")
        // L1: os contratos de cada ponte, em toda rede do app, exatamente os fixados; e cada um liga a moeda dela.
        for (bridge, pin) in Self.expected {
            guard let index = list.byID[bridge] else { Issue.record("\(bridge) sumiu da lista"); continue }
            let contracts = list.entries[index].contracts.filter { Chain.find($0.key) != nil }
            #expect(contracts == pin.contracts, "\(bridge): \(contracts.sorted { $0.key < $1.key })")
            for (chainID, contract) in pin.contracts {
                let chain = try #require(Chain.find(chainID), "\(bridge) \(chainID)")
                #expect(list.ties(contract: contract, chain: chain, to: pin.parent), "\(bridge) \(chainID)")
            }
        }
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

    /// As pontes que a regra aceitava ate 15/12/2026 e que nao levam mais a logo (emissor sem confirmacao), com a moeda que
    /// representavam (pentest de fechamento de 15/12/2026, L3/L4).
    static let denied: [String: String] = [
        "ava-foundation-bridged-ava-bsc": "concierge-io",
        "bridged-nxpc": "nexpace",
        "bridged-sttia-hyperlane": "stride-staked-tia",
        "bridged-trueusd": "true-usd",
        "bridged-wavax": "wrapped-avax",
        "bridged-wbtc": "wrapped-bitcoin",
        "celer-bridged-wavax-linea": "wrapped-avax",
        "celer-bridged-wbnb-linea": "wbnb",
        "layerzero-bridged-sei": "sei-network",
        "stargate-bridged-shell-avalanche": "myshell",
        "stargate-bridged-usdt0": "usdt0",
        "superbridge-bridged-scrvusd": "savings-crvusd",
    ]

    @Test("L3/L4: as pontes sem emissor confirmado nao ligam nenhum contrato a moeda que representavam")
    func deniedBridges() throws {
        let list = try Self.catalog()
        #expect(CoinList.deniedBridges == Set(Self.denied.keys))
        #expect(CoinList.deniedBridgeParents == ["true-usd"])
        for (bridge, parent) in Self.denied {
            #expect(list.bridges[bridge] == nil, "\(bridge)")
            let index = try #require(list.byID[bridge], "\(bridge)")
            let contracts = list.entries[index].contracts.compactMap { chainID, contract in Chain.find(chainID).map { ($0, contract) } }
            #expect(!contracts.isEmpty, "\(bridge)")
            for (chain, contract) in contracts {
                #expect(!list.ties(contract: contract, chain: chain, to: parent), "\(bridge) \(chain.id)")
            }
        }
        // Os contratos que a revisao de 08/12/2026 nao confirmou: a USDT0 da Stargate na Base, a WBTC da Celo e a Binance-Peg TUSD.
        #expect(!list.ties(contract: "0x102d758f688a4c1c5a80b116bd945d4455460282", chain: Chain.find("base")!, to: "usdt0"))
        #expect(!list.ties(contract: "0xd629eb00deced2a080b7ec630ef6ac117e614f1b", chain: Chain.find("celo")!, to: "wrapped-bitcoin"))
        #expect(!list.ties(contract: "0x14016e85a25aeb13065688cafb43044c2ef86784", chain: Self.bnb, to: "true-usd"))
        // A SHIB (a Binance-Peg e a da Wormhole) e a UNI da Linea continuam.
        #expect(list.bridges["binance-peg-shib"] == "shiba-inu" && list.bridges["shiba-inu-wormhole"] == "shiba-inu")
        #expect(list.bridges["linea-bridged-uni-linea"] == "uniswap")
        // A TrueUSD nao e moeda de ponte nenhuma, nem numa lista montada com uma ponte que a regra aceitaria.
        let tusd = try Self.innerList([
            ("true-usd", "tusd", "TrueUSD", ["ethereum": Self.three]),
            ("binance-peg-trueusd", "tusd", "Binance-Peg TrueUSD", ["bnb": Self.two]),
        ])
        #expect(tusd.bridges.isEmpty)
        // O resto da regra passaria: a ponte tem a marca e nao esta em `deniedBridges`, e a TrueUSD passa nas conferencias da
        // lista (a trava e so a de `deniedBridgeParents`).
        #expect(CoinList.bridgeShaped("binance-peg-trueusd", name: "Binance-Peg TrueUSD") && !CoinList.deniedBridges.contains("binance-peg-trueusd"))
        #expect(tusd.coin(id: "true-usd") != nil && !CoinCatalog.staysHome("true-usd"))
    }

    @Test("L2: Multichain e Anyswap em qualquer lugar do id, ou no nome em palavras inteiras, nunca sao ponte")
    func multichain() throws {
        for id in ["mutlichain-bridged-wbnb-avalanche", "multichain-bridged-usdc", "bridged-usdc-multichain", "binance-peg-mutlichain-foo",
                   "anyswap-bridged-foo", "foo-anyswap-wormhole", "bridged-ANYSWAP-foo"] {
            #expect(!CoinList.bridgeShaped(id), "\(id)")
        }
        for name in ["Multichain Bridged FOO", "Foo Coin (Multichain)", "AnySwap FOO", "Bridged FOO (anyswap)"] {
            #expect(!CoinList.bridgeShaped("bridged-foo", name: name), "\(name)")
        }
        // Palavra inteira so: "Multichainy" nao conta, e o resto da regra continua.
        #expect(CoinList.bridgeShaped("bridged-foo", name: "Bridged FOO"))
        #expect(CoinList.bridgeShaped("bridged-foo", name: "Multichainy FOO"))
        // Pelo nome, na regra inteira: a ponte de nome Multichain nao liga nada.
        let named = try Self.innerList([
            ("foo-coin", "foo", "Foo Coin", ["ethereum": Self.three]),
            ("bridged-foo-coin", "foo", "Foo Coin (Multichain)", ["bnb": Self.two]),
        ])
        #expect(named.bridges.isEmpty && !named.ties(contract: Self.two, chain: Self.bnb, to: "foo-coin"))
        // Na lista de verdade: a WBNB da Multichain na Avalanche nao liga a WBNB; a da Wormhole liga.
        let list = try Self.catalog()
        let avalanche = Chain.find("avalanche")!
        #expect(list.bridges["mutlichain-bridged-wbnb-avalanche"] == nil)
        #expect(!list.ties(contract: "0x264c1383ea520f73dd837f915ef3a732e204a493", chain: avalanche, to: "wbnb"))
        #expect(list.ties(contract: "0x442f7f22b1ee2c842beaff52880d4573e9201158", chain: avalanche, to: "wbnb"))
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
