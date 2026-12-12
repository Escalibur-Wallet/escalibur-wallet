import EscaliburCore
import Foundation
import Testing
@testable import EscaliburChains

/// As regras da lista curada, sem rede: vale para os tokens de hoje e para qualquer um
/// que entrar depois. O que a cadeia diz de cada contrato (simbolo, casas, mint) e
/// conferido ao vivo em EscaliburNetworkTests/BalanceLiveTests.swift.
@Suite("Lista curada de tokens")
struct TokenRegistryTests {
    static let tokens = TokenRegistry.tokens

    @Test("Id unico, e contrato unico por rede sem olhar a caixa")
    func uniqueIDs() {
        #expect(Set(Self.tokens.map(\.id)).count == Self.tokens.count)
        for chain in Chain.all {
            let keys: [String] = Self.tokens.filter { $0.chainID == chain.id }.map { token in
                switch token.kind {
                case .native: return "native"
                case .token(let contract): return contract.lowercased()
                case .issued(let code, let issuer): return code.uppercased() + ":" + issuer
                }
            }
            #expect(Set(keys).count == keys.count, "\(chain.id): contrato repetido")
        }
    }

    @Test("Nenhum simbolo repetido numa rede, nem igual ao da moeda nativa")
    func noSymbolCollision() {
        for chain in Chain.all {
            let symbols = TokenRegistry.assets(on: chain).map { $0.symbol.uppercased() }
            #expect(Set(symbols).count == symbols.count, "\(chain.id): \(symbols)")
        }
    }

    @Test("Contrato no formato da familia da rede, com o checksum da fonte")
    func contractFormat() throws {
        for token in Self.tokens {
            let chain = try #require(token.chain, "\(token.id): rede desconhecida")
            switch (chain.family, token.kind) {
            case (.evm, .token(let contract)):
                // Caixa mista da fonte: o EIP-55 tem de bater (EVMAddress recusa o errado).
                let address = try EVMAddress(contract)
                #expect(address.checksummed == contract, "\(token.id): checksum")
            case (.solana, .token(let mint)):
                let key = try SolanaPublicKey(base58: mint)
                #expect(key.base58 == mint, "\(token.id)")
            case (.tron, .token(let contract)):
                #expect(TronAddress(base58: contract)?.base58 == contract, "\(token.id)")
            case (.ton, .token(let master)):
                guard case .success = TONAddress.parse(master) else { Issue.record("\(token.id): mestre invalido"); continue }
            case (.xrpl, .issued(let code, let issuer)):
                #expect(XRPLAddress.accountID(issuer) != nil, "\(token.id): emissor")
                #expect((try? XRPLCurrency(code: code)) != nil, "\(token.id): codigo")
            case (.stellar, .issued(let code, let issuer)):
                #expect((try? StellarAsset(code: code, issuer: issuer)) != nil, "\(token.id)")
            default:
                Issue.record("\(token.id): tipo de ativo que a familia \(chain.family) nao tem")
            }
        }
    }

    @Test("Casas decimais possiveis na rede")
    func decimals() throws {
        for token in Self.tokens {
            let chain = try #require(token.chain)
            let range: ClosedRange<Int>
            switch chain.family {
            case .evm, .tron: range = 0...18
            case .solana, .ton: range = 0...9
            case .stellar: range = 7...7
            case .xrpl: range = 0...15
            case .utxo: range = 0...0
            // Coin<T> da Sui: `decimals` e u8 no CoinMetadata.
            case .sui: range = 0...18
            // Tokens nativos da Cardano: `decimals` do registro CIP-26/CIP-68, ate 255; a lista
            // nao tem nenhum na v1.
            case .cardano: range = 0...18
            // Ativos da Polkadot Asset Hub: `decimals` e u8 nos metadados; a lista nao tem
            // nenhum na v1.
            case .polkadot: range = 0...18
            // Tokens NEP-141 da NEAR: `decimals` e u8 nos metadados; a lista nao tem nenhum
            // na v1.
            case .near: range = 0...24
            // Fungible assets da Aptos: `decimals` e u8 nos metadados; a lista nao tem nenhum
            // na v1.
            case .aptos: range = 0...18
            }
            #expect(range.contains(token.decimals), "\(token.id): \(token.decimals) casas")
        }
    }

    @Test("Todo token tem id do CoinGecko e logo embarcado")
    func coingeckoAndLogo() throws {
        let logos = URL(fileURLWithPath: caminhoNoAparelho(#filePath))
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App/EscaliburWallet/Resources/Assets.xcassets/Logos")
        for token in Self.tokens {
            let gecko = try #require(token.coingeckoID, "\(token.id): sem id do CoinGecko")
            #expect(!gecko.isEmpty && gecko == gecko.lowercased() && !gecko.contains(" "), "\(token.id)")
            let set = logos.appendingPathComponent("logo-\(gecko).imageset")
            let contents = try Data(contentsOf: set.appendingPathComponent("Contents.json"))
            let json = try #require(try JSONSerialization.jsonObject(with: contents) as? [String: Any])
            let images = try #require(json["images"] as? [[String: Any]])
            let file = try #require(images.first?["filename"] as? String, "\(gecko): Contents.json sem arquivo")
            let bytes = [UInt8](try Data(contentsOf: set.appendingPathComponent(file)).prefix(4))
            #expect(bytes == [0x89, 0x50, 0x4E, 0x47] || bytes.starts(with: [0xFF, 0xD8, 0xFF]), "\(gecko): logo nao e PNG nem JPEG")
        }
    }

    @Test("Nome e simbolo sem travessao, sem controle e de tamanho de tela")
    func displayText() {
        for token in Self.tokens {
            for text in [token.symbol, token.name] {
                #expect(!text.isEmpty && text.count <= 40, "\(token.id)")
                #expect(!text.contains("\u{2014}") && !text.contains("\u{2013}"), "\(token.id): travessao")
                #expect(text.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }, "\(token.id)")
            }
            #expect(token.symbol.count <= 8, "\(token.id): simbolo longo")
        }
    }

    /// Os motores da Tron e da TON so enviam USDT, e o historico dessas redes so reconhece
    /// o USDT: outro token la chegaria e ficaria preso na interface.
    @Test("Tron e TON: so o USDT")
    func tronAndTonOnlyUSDT() {
        for chain in [Chain.tron, .ton] {
            let listed = Self.tokens.filter { $0.chainID == chain.id }
            #expect(listed.map(\.symbol) == ["USDT"], "\(chain.id)")
        }
    }

    /// A tela de troca comeca comprando o primeiro stablecoin da rede: continua sendo o
    /// USDC ou o USDT do emissor, e nao um que entrou depois.
    @Test("O primeiro stablecoin de cada rede EVM e o USDC ou o USDT")
    func firstStablecoin() throws {
        for chain in Chain.evmChains {
            let first = try #require(Self.tokens.first { $0.chainID == chain.id && $0.isStablecoin }, "\(chain.id)")
            #expect(["USDC", "USDT"].contains(first.symbol), "\(chain.id): \(first.symbol)")
        }
    }

    /// `isStablecoin` faz a troca usar a paridade de 1 dolar sem perguntar ao oraculo:
    /// so moeda atrelada ao dolar entra (o EURC, em euro, nao).
    @Test("Stablecoin da lista e de dolar")
    func stablecoinsAreDollar() {
        for token in Self.tokens where token.isStablecoin {
            #expect(token.symbol.uppercased().contains("USD") || token.symbol == "DAI", "\(token.id): \(token.symbol)")
        }
        #expect(!Self.tokens.contains { $0.symbol == "EURC" && $0.isStablecoin })
    }

    @Test("Multicall3 conferido em toda rede EVM, com o mesmo endereco")
    func multicallEverywhere() {
        #expect(Multicall3.address.checksummed == "0xcA11bde05977b3631167028862bE2a173976CA11")
        for chain in Chain.evmChains {
            #expect(Multicall3.isDeployed(on: chain), "\(chain.id)")
        }
        #expect(!Multicall3.isDeployed(on: .solana))
    }

    @Test("Multicall3: seletor, lotes de ate 100 e decodificacao estrita")
    func multicallEncoding() throws {
        #expect(Hex.encode(Multicall3.aggregate3Function.selector) == "82ad56cb")
        let owner = try EVMAddress("0x28C6c06298d514Db089934071355E5743bf21d60")
        let tokens = (0..<250).map { i in EVMAddress(bytes: [UInt8](repeating: 0, count: 19) + [UInt8(i % 256)])! }
        let batches = Multicall3.balanceBatches(owner: owner, tokens: tokens)
        #expect(batches.map(\.count) == [100, 100, 50])
        #expect(batches.joined().map(\.target) == tokens)

        // Tres resultados: saldo, reverteu, e retorno que nao e uint256.
        let encoded = try ABI.encode(
            [.array([
                .tuple([.bool(true), .bytes(BigUInt(12345).bigEndianBytes(padTo: 32)!)]),
                .tuple([.bool(false), .bytes([])]),
                .tuple([.bool(true), .bytes([1, 2, 3])]),
            ])],
            types: Multicall3.resultTypes
        )
        #expect(try Multicall3.decodeBalances(encoded, expected: 3) == [BigUInt(12345), nil, nil])
        #expect(throws: (any Error).self) { try Multicall3.decodeBalances(encoded, expected: 2) }
        #expect(throws: (any Error).self) { try Multicall3.decodeBalances(encoded + [0], expected: 3) }
        #expect(throws: (any Error).self) { try Multicall3.decodeBalances([UInt8](repeating: 0xFF, count: 64), expected: 1) }
    }

    // MARK: Volt Inu e os poderes do contrato (pedido do dono, 08/12/2026)

    @Test("Volt Inu na lista: o mesmo contrato na Ethereum, na BNB e na Polygon, 9 casas, id do CoinGecko, sem taxa marcada")
    func voltInu() throws {
        let contract = "0x7f792db54B0e580Cdc755178443f0430Cf799aCa"
        for chainID in ["ethereum", "bnb", "polygon"] {
            let volt = try #require(TokenRegistry.find(chainID: chainID, contract: contract.lowercased()), "\(chainID)")
            #expect(volt.symbol == "VOLT" && volt.name == "Volt Inu" && volt.decimals == 9 && volt.coingeckoID == "volt-inu-2")
            #expect(volt.isVerified && !volt.isStablecoin)
            #expect(!TokenRegistry.chargesTransferFee(chainID: chainID, contract: contract))
            #expect(TokenRegistry.powers(chainID: chainID, contract: contract).isEmpty)
            #expect(TokenRegistry.powerNotes(for: volt).isEmpty)
            // O da lista nao e imitacao; "VOLT" noutro contrato da mesma rede e.
            #expect(!TokenSafety.imitates(symbol: "VOLT", name: "Volt Inu", chainID: chainID, kind: volt.kind))
            #expect(TokenSafety.imitates(symbol: "VOLT", name: "Volt", chainID: chainID, kind: .token(contract: "0x000000000000000000000000000000000000dEaD")))
            #expect(TokenSafety.imitates(symbol: "V0LT", name: "Volt", chainID: chainID, kind: .token(contract: "0x000000000000000000000000000000000000dEaD")))
            let reasons = TokenSafety.reasons(symbol: "VOLT", name: "Volt Inu", chainID: chainID, kind: .token(contract: "0x000000000000000000000000000000000000dEaD"),
                                              amount: BigUInt(1_000_000_000_000), decimals: 9, unsolicited: true)
            #expect(reasons.contains(.imitation))
        }
        // Fora das redes listadas, o contrato nao e da lista.
        #expect(TokenRegistry.find(chainID: "base", contract: contract) == nil)
    }

    @Test("Poderes do contrato: KISHU com limite por transferencia e o getter; BNBFROG e Volt Inu sem poder restante; no maximo duas frases")
    func contractPowers() throws {
        let kishu = try #require(TokenRegistry.find(chainID: "ethereum", contract: "0xA2b4C0Af19cC16a6CfAcCe81F192B024d625817D"))
        #expect(TokenRegistry.powers(chainID: "ethereum", contract: "0xA2B4C0AF19CC16A6CFACCE81F192B024D625817D") == [.transferLimit])
        #expect(TokenRegistry.powerNotes(for: kishu) == [TokenRegistry.ContractPower.transferLimit.note])
        let frog = try #require(TokenRegistry.find(chainID: "bnb", contract: "0x64da67A12a46f1DDF337393e2dA12eD0A507Ad3D"))
        #expect(TokenRegistry.powerNotes(for: frog).isEmpty)
        // Cada chave e de um token da lista, em minusculas, e o getter so existe com o poder.
        for key in TokenRegistry.contractPowers.keys {
            let parts = key.split(separator: ":").map(String.init)
            #expect(parts.count == 2 && key == key.lowercased() && TokenRegistry.find(chainID: parts[0], contract: parts[1]) != nil, "\(key)")
        }
        for key in TokenRegistry.transferLimitGetters.keys {
            #expect(TokenRegistry.contractPowers[key]?.contains(.transferLimit) == true, "\(key)")
        }
        // Moeda fora da lista com o mesmo contrato nao ganha frase (a frase e da lista).
        let custom = Asset(chainID: "ethereum", kind: kishu.kind, symbol: "KISHU", name: "Kishu Inu", decimals: 9, coingeckoID: nil,
                           isStablecoin: false, origin: .custom)
        #expect(TokenRegistry.powerNotes(for: custom).isEmpty)
        #expect(TokenRegistry.ContractPower.allCases.allSatisfy { !$0.note.isEmpty && !$0.note.contains("—") })
    }
}
