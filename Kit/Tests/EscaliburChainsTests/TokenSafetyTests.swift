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
        // Vizinhos que nao sao protegidos continuam limpos.
        #expect(Self.reasons("USDTOO", "Other").isEmpty && Self.reasons("USD0", "Usual USD").isEmpty)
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
}
