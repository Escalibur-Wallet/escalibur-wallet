import EscaliburCore
import Foundation
import Testing
@testable import EscaliburChains

/// Token fora da lista: o filtro de golpe, a forma da moeda custom colada pelo dono e a
/// compatibilidade do `Asset` com o cache gravado antes da origem existir. Os nomes de
/// golpe sao os que chegaram de verdade na conta publica de teste do BIP-39 ("abandon ...
/// about") na Base, na OP e na Polygon (Blockscout, 04/10/2026).
@Suite("Tokens fora da lista: filtro de golpe e moeda custom")
struct TokenSafetyTests {
    static func reasons(
        _ symbol: String, _ name: String, chain: Chain = .base, contract: String = "0x1111111111111111111111111111111111111111",
        amount: BigUInt = BigUInt(1_000_000_000_000_000_000), decimals: Int = 18
    ) -> [TokenSafety.Reason] {
        TokenSafety.reasons(
            symbol: symbol, name: name, chainID: chain.id, kind: .token(contract: contract), amount: amount, decimals: decimals,
            unsolicited: TokenSafety.arrivesUnsolicited(chain)
        )
    }

    // MARK: Filtro

    @Test("Isca de verdade: site, arroba, claim, visit, reward e emoji")
    func baitFromTheWild() {
        #expect(Self.reasons("Telegram @CheckSeedAndNancyBot", "Telegram @CheckSeedAndNancyBot").contains(.link))
        let badrp = Self.reasons("www.badrp.co ✅", "www.badrp.co ✅ Reward inside! ✅")
        #expect(badrp.contains(.link) && badrp.contains(.bait))
        #expect(Self.reasons("Airdrop: degen.gifts/?claim", "Degen", decimals: 0).contains(.link))
        #expect(Self.reasons("Claim on https://t.ly/OPT", "Optimism (OP)").contains(.link))
        #expect(Self.reasons("$Visit Reward at [ airdrop.li ]", "$30,000,000 Blastup").contains(.bait))
        #expect(Self.reasons("bridge for 14500 $POL(polbridge.vercel.a", "MATIC").contains(.bait))
        #expect(Self.reasons("RAFFLE TICKET", "@ MetaWin.to").contains(.link))
    }

    @Test("Simbolo que imita stablecoin ou moeda nativa, com letra cirilica, cifrao ou largura cheia")
    func imitation() {
        // "UЅDС" com S e C cirilicos, como chegou na Base.
        #expect(Self.reasons("UЅDС", "UЅDС TOKEN").contains(.imitation))
        #expect(Self.reasons("$USDT", "Tether").contains(.imitation))
        #expect(Self.reasons("ＵＳＤＴ", "Tether").contains(.imitation))
        #expect(Self.reasons("USD₮", "Tether USD", chain: .ton, contract: "EQAvlWFDxGF2lXm67y4yzC17wYKD9A0guwPkMs1gOsM__NOT").contains(.imitation))
        #expect(Self.reasons("ETH", "Ether").contains(.imitation))
        #expect(TokenSafety.normalizedSymbol("UЅDС") == "USDC")
        // Ponte conhecida nao e imitacao: o sufixo muda o simbolo.
        #expect(Self.reasons("USDC.e", "Bridged USDC").isEmpty)
        // O proprio USDC da lista nunca e imitacao de si mesmo.
        #expect(TokenSafety.reasons(
            symbol: "USDC", name: "USD Coin", chainID: "ethereum", kind: .token(contract: "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"),
            amount: BigUInt(1_000_000), decimals: 6, unsolicited: true
        ).isEmpty)
    }

    @Test("Quase igual a um protegido: o nome, o nome como simbolo, o comeco e a letra repetida (pentest final, C4)")
    func nearMiss() {
        // O nome de um protegido com outro simbolo, e o nome que e o simbolo de um protegido.
        #expect(Self.reasons("TUSDX", "Tether USD").contains(.imitation))
        #expect(Self.reasons("XYZ", "USD Coin").contains(.imitation))
        #expect(Self.reasons("XYZ", "Tеther").contains(.imitation))  // "e" cirilico
        #expect(Self.reasons("XYZ", "USDC").contains(.imitation))
        #expect(Self.reasons("XYZ", "Wrapped Ether").contains(.imitation))
        // O simbolo que e o nome de um protegido.
        for symbol in ["TETHER", "BITCOIN", "ETHEREUM", "SOLANA", "Tether"] { #expect(Self.reasons(symbol, "Token").contains(.imitation), "\(symbol)") }
        // O comeco de uma stablecoin, e a stablecoin com letra repetida.
        for symbol in ["USD", "USDTT", "UUSDT", "USDDT", "USDCC", "USDTTT"] { #expect(Self.reasons(symbol, "Token").contains(.imitation), "\(symbol)") }
        // Tokens de verdade com um protegido dentro do simbolo continuam limpos.
        for (symbol, name) in [("aUSDC", "Aave USDC"), ("USDC.e", "Bridged USDC"), ("LUSD", "Liquity USD"), ("stETH", "Lido Staked Ether"),
                               ("WBT", "WhiteBIT Coin"), ("SDT", "Stake DAO"), ("ETHFI2", "Outro"), ("US", "Us"), ("PEPE2", "Pepe Two")] {
            #expect(Self.reasons(symbol, name).isEmpty, "\(symbol)")
        }
        // O da lista, pelo contrato, nunca imita a si mesmo; nem a moeda nativa.
        let listed = Asset(chainID: "ethereum", kind: .token(contract: "0xdAC17F958D2ee523a2206206994597C13D831ec7"), symbol: "USDT", name: "Tether",
                           decimals: 6, coingeckoID: "tether", isStablecoin: true)
        #expect(!TokenSafety.imitates(listed) && !TokenSafety.imitates(.native(.ethereum)))
        // A moeda custom salva e conferida de novo pelo que esta gravado (C3).
        let custom = Asset(chainID: "base", kind: .token(contract: "0x1111111111111111111111111111111111111111"), symbol: "USDT", name: "Tether USD",
                           decimals: 6, coingeckoID: nil, isStablecoin: false, origin: .custom)
        let plain = Asset(chainID: "base", kind: .token(contract: "0x1111111111111111111111111111111111111111"), symbol: "PRUMO", name: "Prumo",
                          decimals: 6, coingeckoID: nil, isStablecoin: false, origin: .custom)
        #expect(TokenSafety.imitates(custom) && !TokenSafety.imitates(plain))
    }

    /// As regras do quase igual contra a lista embarcada (catalogo-moedas.json, as moedas do CoinGecko com contrato nas redes da
    /// carteira): quantos pares de moeda e rede, fora da lista conferida, passam a ser imitacao sem serem pelo simbolo igual.
    /// Medido em 07/12/2026: 28.745 pares, 132 ja marcados pelo simbolo igual e 31 novos (0,11%): simbolos que sao o nome de uma
    /// moeda nativa ("bitcoin", "ethereum", "solana", "tron", "dogecoin", "sonic"), "usd" e "usd+", e "uusdc"/"uusdt". O teto do
    /// teste e 0,3% dos pares.
    @Test("Falso positivo das regras do quase igual contra a lista embarcada")
    func nearMissFalsePositives() async throws {
        let url = URL(fileURLWithPath: caminhoNoAparelho(#filePath))
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App/EscaliburWallet/Resources/catalogo-moedas.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        // Dezenas de segundos de conta: fora do pool cooperativo (`foraDoPool`), e o `#expect` aqui fora.
        let counted = try await foraDoPool { () -> (pairs: Int, added: Int)? in
            guard let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[Any]] else { return nil }
            var pairs = 0, before = 0, added: [String] = []
            for row in rows {
                guard row.count >= 5, let symbol = row[1] as? String, let name = row[2] as? String, let platforms = row[4] as? [String: String] else { continue }
                for (chainID, contract) in platforms where Chain.find(chainID) != nil {
                    let kind = Asset.Kind.token(contract: contract)
                    guard TokenRegistry.listed(chainID: chainID, kind: kind) == nil else { continue }
                    pairs += 1
                    if TokenSafety.protectedSymbols(chainID: chainID).contains(TokenSafety.protectedKey(symbol)) { before += 1; continue }
                    if TokenSafety.imitates(symbol: symbol, name: name, chainID: chainID, kind: kind) { added.append("\(symbol)|\(name)|\(chainID)") }
                }
            }
            _ = before
            return (pairs, added.count)
        }
        let (pairs, added) = try #require(counted)
        #expect(pairs > 20_000)
        #expect(Double(added) / Double(pairs) < 0.003)
    }

    @Test("Tokens de ponte oficiais da Avalanche (.e) com o nome de um protegido nao sao imitacao; o mesmo nome em outro contrato, sim")
    func avalancheBridged() {
        let official: [(String, String, String)] = [
            ("0xA7D7079b0FEaD91F3e65f86E8915Cb59c1a4C664", "USDC.e", "USD Coin"),
            ("0xc7198437980c041c805A1EDcbA50c1Ce5db95118", "USDT.e", "Tether USD"),
            ("0x49D5c2BdFfac6CE2BFdB6640F4F80f226bc10bAB", "WETH.e", "Wrapped Ether"),
            ("0x50b7545627a5162F82A992c33b87aDc75187B218", "WBTC.e", "Wrapped BTC"),
            ("0xd586E7F844cEa2F87f50152665BCbc2C279D8d70", "DAI.e", "Dai Stablecoin"),
            ("0x19860CCB0A68fd4213aB9D8266F7bBf05A8dDe98", "BUSD.e", "Binance USD"),
        ]
        for (contract, symbol, name) in official {
            // Com o contrato como a rede o devolve (com maiusculas) e em minusculas.
            for written in [contract, contract.lowercased()] {
                #expect(!TokenSafety.imitates(symbol: symbol, name: name, chainID: "avalanche", kind: .token(contract: written)), "\(symbol)")
            }
        }
        // O mesmo simbolo e o mesmo nome em outro contrato, ou o contrato oficial em outra rede: imitacao.
        let other = "0x000000000000000000000000000000000000dEaD"
        #expect(TokenSafety.imitates(symbol: "USDC.e", name: "USD Coin", chainID: "avalanche", kind: .token(contract: other)))
        #expect(TokenSafety.imitates(symbol: "USDT.e", name: "Tether USD", chainID: "avalanche", kind: .token(contract: other)))
        #expect(TokenSafety.imitates(symbol: "USDC.e", name: "USD Coin", chainID: "base", kind: .token(contract: official[0].0)))
    }

    /// Os tokens oficiais de ponte, de embrulho da rede e de emissor isentos pelo contrato em 08/12/2026, com o simbolo e o nome
    /// que o contrato devolve (lidos em dois RPCs). Pelo contrato exato: o mesmo simbolo e o mesmo nome noutro contrato da mesma
    /// rede, ou o contrato isento noutra rede, continuam imitacao. Isento nao e verificado.
    @Test("Tokens oficiais fora da lista com simbolo ou nome de um protegido: isentos pelo contrato exato, e so por ele (08/12/2026)")
    func officialBridgedAcrossChains() throws {
        let official: [(String, String, String, String)] = [
            ("optimism", "0x7f5c764cbc14f9669b88837ca1490cca17c31607", "USDC", "USD Coin"),
            ("optimism", "0x94b008aa00579c1307b0ef2c499ad98a8ce58e58", "USDT", "Tether USD"),
            ("optimism", "0xda10009cbd5d07dd0cecc66161fc93d7c9000da1", "DAI", "Dai Stablecoin"),
            ("base", "0x50c5725949a6f0c72e6c4a641f24049a917db0cb", "DAI", "Dai Stablecoin"),
            ("base", "0xfde4c96c8593536e31f229ea8f37b2ada2699bb2", "USDT", "Tether USD"),
            ("unichain", "0x588ce4f028d8e7b53b687865d6a67b3a54c75518", "USDT", "Tether USD"),
            ("unichain", "0x927b51f251480a681271180da4de28d44ec4afb8", "WBTC", "Wrapped BTC"),
            ("celo", "0xd221812de1bd094f35587ee8e174b07b6167d9af", "WETH", "Wrapped Ether (Celo native bridge)"),
            ("celo", "0x8ac2901dd8a1f17a1a4768a6ba4c3751e3995b2d", "WBTC", "Wrapped BTC (Celo native bridge)"),
            ("unichain", "0x4200000000000000000000000000000000000006", "WETH", "Wrapped Ether"),
            ("unichain", "0x0555e30da8f98308edb960aa94c0db47230d2b9c", "WBTC", "Wrapped BTC"),
            ("arbitrum", "0xff970a61a04b1ca14834a43f5de4533ebddb5cc8", "USDC", "USD Coin (Arb1)"),
            ("arbitrum", "0xda10009cbd5d07dd0cecc66161fc93d7c9000da1", "DAI", "Dai Stablecoin"),
            ("polygon", "0x2791bca1f2de4661ed88a30c99a7a9449aa84174", "USDC", "USD Coin (PoS)"),
            ("polygon", "0x7ceb23fd6bc0add59e62ac25578270cff1b9f619", "WETH", "Wrapped Ether"),
            ("polygon", "0x8f3cf7ad23cd3cadbd9735aff958023239c6a063", "DAI", "(PoS) Dai Stablecoin"),
            ("xlayer", "0x5a77f1443d16ee5761d310e38b62f77f726bc71c", "WETH", "Wrapped Ether"),
            ("xlayer", "0x1e4a5963abfd975d8c9021ce480b42188849d41d", "USDT", "Tether USD"),
            ("linea", "0xa219439258ca9da29e9cc4ce5596924745e12b93", "USDT", "Tether USD"),
            ("linea", "0x4af15ec2a0bd43db75dd04e62faa3b8ef36b00d5", "DAI", "Dai Stablecoin"),
            ("linea", "0x3aab2285ddcddad8edf438c1bab47e1a9d05a9b4", "WBTC", "Wrapped BTC"),
            ("sonic", "0x50c42deacd8fc9773493ed674b675be577f2634b", "WETH", "Wrapped Ether on Sonic"),
            ("sonic", "0x6047828dc181963ba44974801ff68e538da5eaf9", "USDT", "Tether USD"),
            ("plasma", "0x9895d81bb462a195b4922ed7de0e3acd007c32cb", "WETH", "WETH"),
            ("avalanche", "0x152b9d0fdc40c096757f570a51e494bd4b943e50", "BTC.b", "Bitcoin"),
            ("ethereum", "0xb0f70c0bd6fd87dbeb7c10dc692a2a6106817072", "BTC.b", "Bitcoin"),
            ("optimism", "0x73cb180bf0521828d8849bc8cf2b920918e23032", "USD+", "USD+"),
            ("base", "0xb79dd08ea68a908a97220c76d19a6aa9cbde4376", "USD+", "USD+"),
            ("linea", "0xb79dd08ea68a908a97220c76d19a6aa9cbde4376", "USD+", "USD+"),
            ("bnb", "0xe80772eaf6e2e18b651f160bc9158b2a5cafca65", "USD+", "USD+"),
            ("polygon", "0x236eec6359fb44cce8f97e99387aa7f8cd5cde1f", "USD+", "USD+"),
            ("sonic", "0x53e24706d6642ca495498557415b1af7a025d8da", "USD+", "USD+"),
            ("arbitrum", "0xb1084db8d3c05cebd5fa9335df95ee4b8a0edc30", "USDT+", "USDT+"),
            ("bnb", "0x5335e87930b410b8c5bb4d43c3360aca15ec0c8c", "USDT+", "USDT+"),
            ("linea", "0x1e1f509963a6d33e169d9497b11c7dbfe73b7f13", "USDT+", "USDT+"),
            ("base", "0x85483696cc9970ad9edd786b2c5ef735f38d156f", "USDC+", "USDC+"),
            ("avalanche", "0xb24ca28d4e2742907115fecda335b40dbda07a4c", "USDC", "USD Coin"),
            ("avalanche", "0xf0ff231e3f1a50f83136717f287adab862f89431", "USDT", "USDT"),
            ("bnb", "0xb04906e95ab5d797ada81508115611fee694c2b3", "USDC", "USD Coin"),
            ("bnb", "0x524bc91dc82d6b90ef29f76a3ecaabafffd490bc", "USDT", "Tether USD"),
            ("celo", "0x37f750b7cc259a2f741af45294f6a16572cf5cad", "USDC", "USD Coin"),
            ("celo", "0x66803fb87abd4aac3cbb3fad7c3aa01f6f3fb207", "WETH", "Wrapped Ether"),
            ("ethereum", "0x1cdd2eab61112697626f7b4bb0e23da4febf7b7c", "USDT", "USDT"),
            ("polygon", "0x4318cb63a2b8edf2de971e2f17f77097e499459d", "USDC", "USD Coin"),
            ("polygon", "0x9417669fbf23357d2774e9d421307bd5ea1006d2", "USDT", "Tether USD"),
            ("polygon", "0x3553f861dec0257bada9f8ed268bf0d74e45e89c", "USDT", "USDT"),
            ("polygon", "0x5d49c278340655b56609fdf8976eb0612af3a0c3", "WBTC", "Wrapped BTC"),
        ]
        let fake = "0x000000000000000000000000000000000000dEaD"
        for (chainID, contract, symbol, name) in official {
            let chain = try #require(Chain.find(chainID), "\(chainID)")
            #expect(TokenRegistry.listed(chainID: chainID, kind: .token(contract: contract)) == nil, "\(chainID) \(symbol)")
            // Sem a isencao, a regra marcava: o teste pega uma isencao que sobra sem motivo.
            #expect(TokenSafety.imitates(symbol: symbol, name: name, chainID: chainID, kind: .token(contract: fake)), "\(chainID) \(symbol)")
            // Com o contrato em minusculas e com o hexadecimal em maiusculas (a caixa do EIP-55 nao muda o contrato).
            for written in [contract, "0x" + contract.dropFirst(2).uppercased()] {
                #expect(!TokenSafety.imitates(symbol: symbol, name: name, chainID: chainID, kind: .token(contract: written)), "\(chainID) \(symbol)")
                let reasons = TokenSafety.reasons(symbol: symbol, name: name, chainID: chainID, kind: .token(contract: written),
                                                  amount: BigUInt(1_000_000_000), decimals: 6, unsolicited: TokenSafety.arrivesUnsolicited(chain))
                #expect(!reasons.contains(.imitation), "\(chainID) \(symbol)")
            }
            // Isento nao e verificado: o ativo continua fora da lista.
            let asset = Asset(chainID: chainID, kind: .token(contract: contract), symbol: symbol, name: name, decimals: 6, coingeckoID: nil,
                              isStablecoin: false, origin: .discovered)
            #expect(!asset.isVerified && !TokenSafety.imitates(asset), "\(chainID) \(symbol)")
        }
        // O contrato isento noutra rede (onde nao e o oficial): imitacao.
        #expect(TokenSafety.imitates(symbol: "USDC", name: "USD Coin", chainID: "base", kind: .token(contract: "0x7f5c764cbc14f9669b88837ca1490cca17c31607")))
        #expect(TokenSafety.imitates(symbol: "USDT", name: "Tether USD", chainID: "arbitrum", kind: .token(contract: "0x94b008aa00579c1307b0ef2c499ad98a8ce58e58")))
        #expect(TokenSafety.imitates(symbol: "BTC.b", name: "Bitcoin", chainID: "arbitrum", kind: .token(contract: "0x152b9d0fdc40c096757f570a51e494bd4b943e50")))
        // Os que ficaram de fora (sem as duas fontes) continuam imitacao.
        for (chainID, contract, symbol, name) in [
            ("arbitrum", "0x2297aebd383787a160dd0d9f71508148769342e3", "BTC.b", "Bitcoin"),
            ("avalanche", "0x0555e30da8f98308edb960aa94c0db47230d2b9c", "WBTC", "Wrapped BTC"),
            ("base", "0x102d758f688a4c1c5a80b116bd945d4455460282", "USD₮0", "Stargate USD₮0 (Bridged)"),
            ("xlayer", "0x74b7f16337b8972027f6196a17a631ac6de26d22", "USDC", "USD Coin"),
        ] {
            #expect(TokenSafety.imitates(symbol: symbol, name: name, chainID: chainID, kind: .token(contract: contract)), "\(chainID) \(symbol)")
        }
    }

    /// A medida com os nomes LIDOS DO CONTRATO (e nao os do CoinGecko, que a lista embarcada guarda): as stablecoins e os
    /// embrulhados de ponte por rede EVM. So com ESCALIBUR_NOMES apontando para o JSON gerado pela leitura ao vivo
    /// (`[{chain, contract, symbol, name, catalogName}]`). Imprime o que as regras marcam.
    @Test("Medida: imitacao pelo nome lido do contrato nas stablecoins e embrulhados de ponte",
          .enabled(if: ProcessInfo.processInfo.environment["ESCALIBUR_NOMES"] != nil))
    func onChainNames() throws {
        struct Row: Decodable { let chain: String; let contract: String; let symbol: String; let name: String; let catalogName: String }
        let path = try #require(ProcessInfo.processInfo.environment["ESCALIBUR_NOMES"])
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        var flagged: [String] = [], listed = 0, byName = 0
        for row in rows {
            let kind = Asset.Kind.token(contract: row.contract)
            if TokenRegistry.listed(chainID: row.chain, kind: kind) != nil { listed += 1; continue }
            if TokenSafety.imitates(symbol: row.symbol, name: row.name, chainID: row.chain, kind: kind) {
                // Pelo simbolo igual ao de um protegido (a regra antiga), ou so pelas regras do nome e do quase igual.
                let bySymbol = TokenSafety.protectedSymbols(chainID: row.chain).contains(TokenSafety.protectedKey(row.symbol))
                if !bySymbol { byName += 1 }
                flagged.append("[\(bySymbol ? "simbolo" : "nome")] \(row.chain) \(row.contract) \(row.symbol) | \(row.name) | catalogo: \(row.catalogName)")
            }
        }
        print("MEDIDA nomes na rede: \(rows.count) lidos, \(listed) da lista, \(flagged.count) marcados como imitacao, \(byName) deles so pelo nome")
        for line in flagged.sorted() { print("MARCADO " + line) }
    }

    @Test("Letra de outro alfabeto no simbolo vira imitacao onde o token chega sem pedir (pentest B2)")
    func foreignLetters() {
        for symbol in ["ꓴꓢꓓꓚ", "USDϹ", "ᴜꜱᴅᴄ", "ՍSDC", "UՏDT", "ꓰꓔꓧ"] {
            #expect(Self.reasons(symbol, "Token").contains(.imitation), "\(symbol)")
        }
        // ₮ e o cirilico que o mapa conhece continuam como antes; ASCII comum passa limpo.
        #expect(Self.reasons("PEPE2", "Pepe Two").isEmpty)
        #expect(Self.reasons("USD₮0", "USDT0").contains(.imitation) == Self.reasons("USDT0", "USDT0").contains(.imitation))
    }

    @Test("USDT0 protegido em toda rede, XAUT0 so onde a lista tem XAUT; os da lista continuam isentos (A2, 01/12/2026)")
    func usdt0AndXaut0() throws {
        let plasma = try #require(Chain.find("plasma"))
        let bnb = try #require(Chain.find("bnb"))
        let celo = try #require(Chain.find("celo"))
        // USDT0 num contrato qualquer, em qualquer rede: imitacao, com ₮, minusculas ou cifrao.
        for chain in [Chain.base, .ethereum, plasma, bnb, .avalanche] {
            for symbol in ["USDT0", "USD₮0", "usdt0", "$USDT0"] {
                #expect(Self.reasons(symbol, "Token", chain: chain).contains(.imitation), "\(symbol) \(chain.id)")
            }
        }
        // XAUT0 num contrato qualquer: imitacao so onde a lista tem o XAUT (Ethereum e BNB).
        for chain in [Chain.ethereum, bnb] {
            for symbol in ["XAUT0", "XAUt0", "XAU₮0"] {
                #expect(Self.reasons(symbol, "Token", chain: chain).contains(.imitation), "\(symbol) \(chain.id)")
            }
        }
        #expect(TokenSafety.normalizedSymbol("USD₮0") == "USDT0" && TokenSafety.normalizedSymbol("XAUt0") == "XAUT0")
        for symbol in ["USDT0", "USD₮0"] { #expect(TokenSafety.isProtectedAnywhere(symbol), "\(symbol)") }
        // O XAUt0 verdadeiro da Tether fora da lista (os contratos do CoinGecko "tether-gold-tokens", os mesmos do
        // catalogo embarcado): nao vira imitacao nem sai do saldo, e a busca nao o esconde.
        let realXaut0: [(Chain, String)] = [
            (.arbitrum, "0x40461291347e1eCbb09499F3371D3f17f10d7159"), (.polygon, "0xF1815bd50389c46847f0Bda824eC8da914045D14"),
            (celo, "0xaf37E8B6C9ED7f6318979f56Fc287d76c30847ff"), (plasma, "0x1B64B9025EEbb9A6239575dF9Ea4b9Ac46D4d193"),
            (.avalanche, "0x2775d5105276781B4b85bA6eA6a6653bEeD1dd32"),
        ]
        for (chain, contract) in realXaut0 {
            #expect(TokenRegistry.listed(chainID: chain.id, kind: .token(contract: contract)) == nil, "\(chain.id)")
            #expect(Self.reasons("XAUt0", "Tether Gold Tokens", chain: chain, contract: contract, amount: BigUInt(1_000_000), decimals: 6).isEmpty,
                    "\(chain.id)")
        }
        #expect(!TokenSafety.isProtectedAnywhere("XAUt0"))
        // O XAUT sem zero continua protegido como antes, em toda parte.
        #expect(TokenSafety.isProtectedAnywhere("XAUT"))
        // O USDT0 de verdade da lista (o contrato "Token" da docs.usdt0.to, com o nome curto USDT na lista), em qualquer caixa
        // do endereco e com o simbolo que o contrato devolve: isento.
        let usdt0: [(String, String)] = [
            ("plasma", "0xB8CE59FC3717ada4C02eaDF9682A9e934F625ebb"), ("arbitrum", "0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9"),
            ("optimism", "0x01bFF41798a0BcF287b996046Ca68b395DbC1071"), ("unichain", "0x9151434b16b9763660705744891fA906F660EcC5"),
            ("xlayer", "0x779Ded0c9e1022225f8E0630b35a9b54bE713736"), ("polygon", "0xc2132D05D31c914a87C6611C10748AEb04B58e8F"),
        ]
        for (chainID, contract) in usdt0 {
            #expect(TokenRegistry.listed(chainID: chainID, kind: .token(contract: contract)) != nil, "\(chainID)")
            for shaped in [contract, contract.lowercased()] {
                for symbol in ["USDT0", "USD₮0"] {
                    let reasons = TokenSafety.reasons(symbol: symbol, name: "USDT0", chainID: chainID, kind: .token(contract: shaped),
                                                      amount: BigUInt(1_000_000), decimals: 6, unsolicited: true)
                    #expect(reasons.isEmpty, "\(chainID) \(symbol) \(shaped)")
                }
            }
        }
        // O XAUt0 da lista (BNB Chain, nome curto XAUT): isento.
        let xaut0 = "0x21cAef8A43163Eea865baeE23b9C2E327696A3bf"
        #expect(TokenRegistry.listed(chainID: "bnb", kind: .token(contract: xaut0)) != nil)
        for shaped in [xaut0, xaut0.lowercased()] {
            #expect(TokenSafety.reasons(symbol: "XAUt0", name: "XAUt0", chainID: "bnb", kind: .token(contract: shaped),
                                        amount: BigUInt(1_000_000), decimals: 6, unsolicited: true).isEmpty)
        }
        // Simbolo vizinho que nao e o protegido continua limpo.
        #expect(Self.reasons("USDT01", "Other").isEmpty)
    }

    @Test("0 e O iguais na comparacao com os protegidos: USDTO e XAUTO, com O latino, cirilico ou grego (02/12/2026)")
    func zeroAndLetterO() throws {
        let bnb = try #require(Chain.find("bnb"))
        let usdtO = ["USDTO", "usdto", "USDTО", "USDTΟ", "$USDTO"]  // O latino, cirilico (U+041E), grego (U+039F)
        for chain in [Chain.base, .ethereum, .arbitrum, bnb] {
            for symbol in usdtO { #expect(Self.reasons(symbol, "Token", chain: chain).contains(.imitation), "\(symbol) \(chain.id)") }
        }
        for chain in [Chain.ethereum, bnb] {
            for symbol in ["XAUTO", "XAUtO", "XAUTО", "XAUTΟ"] {
                #expect(Self.reasons(symbol, "Token", chain: chain).contains(.imitation), "\(symbol) \(chain.id)")
            }
        }
        // Nos dois sentidos: zero no lugar do O de um protegido.
        #expect(Self.reasons("T0N", "Toncoin").contains(.imitation))
        #expect(Self.reasons("P0L", "Polygon").contains(.imitation))
        for symbol in ["USDTO", "USDTО", "T0N"] { #expect(TokenSafety.isProtectedAnywhere(symbol), "\(symbol)") }
        // O XAUt0 verdadeiro fora da lista, com O no lugar do zero, continua de fora onde a lista nao tem XAUT.
        #expect(Self.reasons("XAUTO", "Token", chain: .arbitrum).isEmpty)
        // O USDT0 da lista com O no simbolo: isento pelo contrato.
        #expect(TokenSafety.reasons(symbol: "USDTO", name: "USDT0", chainID: "arbitrum", kind: .token(contract: "0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9"),
                                    amount: BigUInt(1_000_000), decimals: 6, unsolicited: true).isEmpty)
        // Vizinho que nao e protegido continua limpo; a letra repetida de um protegido passou a ser imitacao (pentest final, C4).
        #expect(Self.reasons("USD0", "Usual USD").isEmpty)
        #expect(Self.reasons("USDTOO", "Other") == [.imitation])
    }

    @Test("Poeira so conta onde o token chega sem pedir")
    func dust() {
        // BUSD.e na Avalanche: 500000000 com 18 casas, 0,0000000005 unidade.
        #expect(Self.reasons("BUSD.e", "Binance USD", chain: .avalanche, amount: BigUInt(500_000_000)) == [.dust])
        #expect(Self.reasons("OpenAI", "OpenAI", amount: BigUInt(9_000_000_000_000_000_000)).isEmpty)
        // XRP Ledger e Stellar: so com linha de confianca aberta pelo dono.
        #expect(!TokenSafety.arrivesUnsolicited(.xrpl) && !TokenSafety.arrivesUnsolicited(.stellar))
        let xrpl = TokenSafety.reasons(
            symbol: "SOLO", name: "SOLO", chainID: "xrpl", kind: .issued(code: "SOLO", issuer: "rsoLo2S1kiGeCcn6hCUXVrCpGMWLrRrLZz"),
            amount: BigUInt(1), decimals: 6, unsolicited: false
        )
        #expect(xrpl.isEmpty)
    }

    @Test("Caractere invisivel e de direcao de texto")
    func hiddenCharacters() {
        #expect(Self.reasons("US\u{200B}DC", "USD Coin").contains(.hiddenCharacters))
        #expect(Self.reasons("ABC", "\u{202E}cba").contains(.hiddenCharacters))
        #expect(TokenSafety.clean("Nome\u{202E} com\nquebra  e   espacos", limit: 40) == "Nome com quebra e espacos")
        #expect(TokenSafety.clean(String(repeating: "A", count: 100), limit: 16).count == 16)
    }

    // MARK: Moeda custom

    @Test("EVM: endereco minusculo vira EIP-55; checksum errado e token da lista sao recusados")
    func customEVM() throws {
        let kind = try CustomToken.kind(chain: .ethereum, address: " 0x58bdc4310db1b19854ca9066deed7e3df4f2ec9b ")
        #expect(kind == .token(contract: "0x58bDC4310db1b19854Ca9066deEd7E3dF4F2Ec9B"))
        #expect(throws: CustomToken.Problem.invalidAddress) {
            _ = try CustomToken.kind(chain: .ethereum, address: "0x58BDC4310db1b19854Ca9066deEd7E3dF4F2Ec9B")
        }
        #expect(throws: CustomToken.Problem.invalidAddress) {
            _ = try CustomToken.kind(chain: .ethereum, address: "0x0000000000000000000000000000000000000000")
        }
        do {
            _ = try CustomToken.kind(chain: .ethereum, address: "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48")
            Issue.record("USDC da lista virou custom")
        } catch CustomToken.Problem.alreadyListed(let listed) {
            #expect(listed.symbol == "USDC" && listed.isVerified)
        }
        #expect(throws: CustomToken.Problem.unsupportedChain) { _ = try CustomToken.kind(chain: .bitcoin, address: "bc1q") }
    }

    @Test("Solana, Tron e TON: mint, contrato e mestre na forma canonica")
    func customOtherFamilies() throws {
        #expect(try CustomToken.kind(chain: .solana, address: "DezXAZ8z7PnrnRJjz3wXBoRgixCa6xjnB7YaB1pPB263")
            == .token(contract: "DezXAZ8z7PnrnRJjz3wXBoRgixCa6xjnB7YaB1pPB263"))
        #expect(throws: CustomToken.Problem.notAToken) {
            _ = try CustomToken.kind(chain: .solana, address: "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA")
        }
        #expect(throws: CustomToken.Problem.invalidAddress) { _ = try CustomToken.kind(chain: .solana, address: "0x1234") }
        #expect(try CustomToken.kind(chain: .tron, address: "TQGaH1PigTUJsSbCootv52Hi92Gx2Hbmw8") == .token(contract: "TQGaH1PigTUJsSbCootv52Hi92Gx2Hbmw8"))
        #expect(throws: CustomToken.Problem.invalidAddress) { _ = try CustomToken.kind(chain: .tron, address: "TQGaH1PigTUJsSbCootv52Hi92Gx2Hbmw9") }
        // Mestre do NOT em forma crua: vira a forma amigavel que a lista usa.
        let not = try CustomToken.kind(chain: .ton, address: "0:2f956143c461769579baef2e32cc2d7bc18283f40d20bb03e432cd603ac33ffc")
        #expect(not == .token(contract: "EQAvlWFDxGF2lXm67y4yzC17wYKD9A0guwPkMs1gOsM__NOT"))
        // O USDT da TON em forma crua ainda e o da lista.
        #expect(throws: CustomToken.Problem.self) {
            _ = try CustomToken.kind(chain: .ton, address: "0:b113a994b5024a16719f69139328eb759596c38a25f59028b146fecdc3621dfe")
        }
    }

    @Test("XRP Ledger e Stellar: codigo mais emissor; XRP, codigo invalido e token da lista recusados")
    func customIssued() throws {
        #expect(try CustomToken.kind(chain: .xrpl, code: "534f4c4f00000000000000000000000000000000", issuer: "rsoLo2S1kiGeCcn6hCUXVrCpGMWLrRrLZz")
            == .issued(code: "534F4C4F00000000000000000000000000000000", issuer: "rsoLo2S1kiGeCcn6hCUXVrCpGMWLrRrLZz"))
        #expect(CustomToken.xrplSymbol("534F4C4F00000000000000000000000000000000") == "SOLO")
        #expect(throws: CustomToken.Problem.invalidCode) {
            _ = try CustomToken.kind(chain: .xrpl, code: "XRP", issuer: "rsoLo2S1kiGeCcn6hCUXVrCpGMWLrRrLZz")
        }
        #expect(throws: CustomToken.Problem.invalidAddress) {
            _ = try CustomToken.kind(chain: .xrpl, code: "USD", issuer: "rsoLo2S1kiGeCcn6hCUXVrCpGMWLrRrLZy")
        }
        #expect(throws: CustomToken.Problem.self) {
            _ = try CustomToken.kind(chain: .xrpl, code: "524C555344000000000000000000000000000000", issuer: "rMxCKbEDwqr76QuheSUMdEGf4B9xJ8m5De")
        }
        #expect(try CustomToken.kind(chain: .stellar, code: "AQUA", issuer: "GBNZILSTVQZ4R7IKQDGHYGY2QXL5QOFJYQMXPKWRRM5PAV7Y4M67AQUA")
            == .issued(code: "AQUA", issuer: "GBNZILSTVQZ4R7IKQDGHYGY2QXL5QOFJYQMXPKWRRM5PAV7Y4M67AQUA"))
        #expect(throws: CustomToken.Problem.invalidCode) {
            _ = try CustomToken.kind(chain: .stellar, code: "MUITOLONGO1234", issuer: "GBNZILSTVQZ4R7IKQDGHYGY2QXL5QOFJYQMXPKWRRM5PAV7Y4M67AQUA")
        }
        #expect(throws: CustomToken.Problem.self) {
            _ = try CustomToken.kind(chain: .stellar, code: "USDC", issuer: "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN")
        }
    }

    @Test("Envio de moeda custom: EVM, Solana e Stellar sim; Tron, TON e XRP Ledger dizem por que nao")
    func sendAvailability() {
        for chain in [Chain.ethereum, .base, .solana, .stellar] { #expect(CustomToken.sendUnavailableReason(chain) == nil) }
        for chain in [Chain.tron, .ton, .xrpl] {
            let reason = CustomToken.sendUnavailableReason(chain) ?? ""
            #expect(!reason.isEmpty && !reason.contains("—") && !reason.contains("–"))
        }
    }

    @Test("Texto ABI de name() e symbol(): string e bytes32 dos tokens antigos")
    func abiText() throws {
        let string = try #require([UInt8](hex: "0000000000000000000000000000000000000000000000000000000000000020"
            + "0000000000000000000000000000000000000000000000000000000000000003" + "4b59430000000000000000000000000000000000000000000000000000000000"))
        #expect(CustomToken.decodeABIText(string) == "KYC")
        // MKR: symbol() devolve bytes32.
        let mkr = try #require([UInt8](hex: "4d4b520000000000000000000000000000000000000000000000000000000000"))
        #expect(CustomToken.decodeABIText(mkr) == "MKR")
        #expect(CustomToken.decodeABIText([UInt8](repeating: 1, count: 40)) == nil)
    }

    // MARK: Asset

    @Test("Asset sem origem (cache antigo) decodifica como da lista; a custom vai e volta")
    func assetCompatibility() throws {
        let old = #"{"chainID":"ethereum","kind":{"native":{}},"symbol":"ETH","name":"Ether","decimals":18,"coingeckoID":"ethereum","isStablecoin":false}"#
        let decoded = try JSONDecoder().decode(Asset.self, from: Data(old.utf8))
        #expect(decoded == .native(.ethereum) && decoded.origin == nil && decoded.isVerified)
        let custom = CustomToken.asset(chain: .base, kind: .token(contract: "0x58bDC4310db1b19854Ca9066deEd7E3dF4F2Ec9B"), symbol: "USDC\u{202E}",
                                       name: "USD Coin", decimals: 6)
        #expect(custom.isCustom && custom.symbol == "USDC" && custom.coingeckoID == nil)
        #expect(try JSONDecoder().decode(Asset.self, from: JSONEncoder().encode(custom)) == custom)
        // Mesmo simbolo da lista, outra origem: nunca e o mesmo ativo.
        let listed = try #require(TokenRegistry.assets(on: .base).first { $0.symbol == "USDC" })
        #expect(custom != listed && custom.id != listed.id)
    }

    @Test("O envio de moeda custom passa pela mesma conferencia de ativo e valor")
    func intentCheck() throws {
        let custom = CustomToken.asset(chain: .ethereum, kind: .token(contract: "0x58bDC4310db1b19854Ca9066deEd7E3dF4F2Ec9B"), symbol: "ABC",
                                       name: "Abc", decimals: 6)
        let movement = PlanReview.Movement.token(.ethereum, contract: "0x58bdc4310db1b19854ca9066deed7e3df4f2ec9b", BigUInt(5))
        let review = PlanReview(kind: .send, title: "Enviar", lines: [], outgoing: movement)
        try PlanIntentCheck.send(review, asset: custom, amount: BigUInt(5), ceiling: BigUInt(5), chain: .ethereum)
        #expect(throws: PlanIntentCheck.Mismatch.wrongAmount) {
            try PlanIntentCheck.send(review, asset: custom, amount: BigUInt(6), ceiling: BigUInt(6), chain: .ethereum)
        }
        // Outro contrato com o mesmo simbolo nao passa.
        let other = CustomToken.asset(chain: .ethereum, kind: .token(contract: "0x1111111111111111111111111111111111111111"), symbol: "ABC",
                                      name: "Abc", decimals: 6)
        #expect(throws: PlanIntentCheck.Mismatch.wrongAsset) {
            try PlanIntentCheck.send(review, asset: other, amount: BigUInt(5), ceiling: BigUInt(5), chain: .ethereum)
        }
    }

    @Test("C5: o nome da ponte de cada embrulhado isento, so para os de officialBridged e pelo contrato exato")
    func bridgeNames() {
        for key in TokenSafety.bridgeNames.keys {
            #expect(TokenSafety.officialBridged.contains(key) && key == key.lowercased(), "\(key)")
        }
        #expect(TokenSafety.bridgeName(chainID: "polygon", kind: .token(contract: "0x4318CB63A2b8edf2De971E2F17F77097e499459D")) == "Wormhole")
        #expect(TokenSafety.bridgeName(chainID: "avalanche", kind: .token(contract: "0xA7D7079b0FEaD91F3e65f86E8915Cb59c1a4C664")) == "Avalanche Bridge")
        // O mesmo contrato noutra rede, o do emissor (USD+) e um da lista: nada.
        #expect(TokenSafety.bridgeName(chainID: "base", kind: .token(contract: "0x4318cb63a2b8edf2de971e2f17f77097e499459d")) == nil)
        #expect(TokenSafety.bridgeName(chainID: "base", kind: .token(contract: "0xb79dd08ea68a908a97220c76d19a6aa9cbde4376")) == nil)
        #expect(TokenSafety.bridgeName(chainID: "ethereum", kind: .token(contract: "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48")) == nil)
        #expect(TokenSafety.bridgeName(chainID: "ethereum", kind: .native) == nil)
    }
}
