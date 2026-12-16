import EscaliburChains
import EscaliburCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburNetwork

/// O contrato colado em qualquer busca de moeda (pedido do dono, 14/12/2026): reconhecido sem rede, na ordem de confianca, com a
/// lista verificada sempre na frente e o segredo sem linha nenhuma.
@Suite("Busca: contrato colado")
struct ContractLookupTests {
    static let evm = Chain.all.filter { $0.family == .evm }
    static func chain(_ id: String) -> Chain { Chain.find(id)! }

    /// Uma lista de dentro do app so com estas moedas: [id, simbolo, nome, posicao, contratos por rede].
    static func list(_ items: [(String, String, String, [String: String])]) throws -> CoinList {
        let array: [[Any]] = items.map { [$0.0, $0.1, $0.2, NSNull(), $0.3] }
        return try CoinList(data: JSONSerialization.data(withJSONObject: array))
    }

    static func custom(_ chainID: String, _ contract: String, _ symbol: String, name: String? = nil) -> Asset {
        Asset(chainID: chainID, kind: .token(contract: contract), symbol: symbol, name: name ?? symbol, decimals: 18, coingeckoID: nil,
              isStablecoin: false, origin: .custom)
    }

    static func held(_ chainID: String, _ contract: String, _ symbol: String, reasons: [TokenSafety.Reason] = []) -> UnlistedHolding {
        UnlistedHolding(asset: Asset(chainID: chainID, kind: .token(contract: contract), symbol: symbol, name: symbol, decimals: 18,
                                     coingeckoID: nil, isStablecoin: false, origin: .discovered),
                        amount: BigUInt(1_000_000_000_000_000_000 as UInt64), reasons: reasons)
    }

    // Enderecos reais: USDC e PEPE da lista na Ethereum, o PEPE fora da lista na Arbitrum e na BNB Chain (o mesmo 0x).
    static let usdc = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"
    static let pepeBridged = "0x25d887ce7a35172c62febfd67a1856f20faebb00"
    static let other = "0x1111111111111111111111111111111111111111"

    // MARK: EVM

    @Test("EVM: minusculo e com checksum acham o mesmo; checksum errado nao acha nada")
    func evmForms() throws {
        let checksummed = try EVMAddress(Self.other).checksummed
        for text in [Self.other, checksummed, "  \(checksummed)\n"] {
            let found = ContractLookup.candidates(text, chains: [Self.chain("base")])
            #expect(found.count == 1)
            #expect(found.first?.kind == .token(contract: checksummed))
        }
        // Uma letra com a caixa trocada (o "A" do comeco virou "a"): o checksum EIP-55 nao fecha.
        let flipped = "0xa0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"
        #expect(flipped.lowercased() == Self.usdc.lowercased() && flipped != Self.usdc)
        #expect(ContractLookup.candidates(flipped, chains: Self.evm).isEmpty)
        #expect(ContractLookup.resolveOffline(flipped, chains: Self.evm, custom: [], list: nil).isEmpty)
    }

    @Test("Contrato da lista verificada: o ativo verificado, nunca a linha do catalogo nem a de buscar na rede")
    func listedWins() throws {
        // A lista de dentro do app (adulterada, de proposito) diz que o contrato do USDC e outra moeda: nada muda.
        let list = try Self.list([("fake-usdc", "USDC", "USD Coin", ["ethereum": Self.usdc.lowercased()]),
                                  ("outra", "OUT", "Outra", ["ethereum": Self.usdc.lowercased()])])
        for text in [Self.usdc, Self.usdc.lowercased()] {
            let matches = ContractLookup.resolveOffline(text, chains: [Self.chain("ethereum")],
                                                        custom: [Self.custom("ethereum", Self.usdc, "USDC")],
                                                        held: [Self.held("ethereum", Self.usdc, "USDC")], list: list)
            #expect(matches.count == 1)
            #expect(matches.first?.source == .listed)
            #expect(matches.first?.asset?.isVerified == true)
            #expect(matches.first?.asset?.coingeckoID == "usd-coin")
            #expect(matches.first?.coinID == "usd-coin")
            #expect(!matches.contains { $0.source == .catalog || $0.source == .unknown })
        }
    }

    @Test("O mesmo 0x em varias EVM: uma linha por rede que casa, so nas redes pedidas")
    func sameAddressManyChains() throws {
        let list = try Self.list([("pepe", "PEPE", "Pepe", ["arbitrum": Self.pepeBridged, "bnb": Self.pepeBridged, "ethereum": "0x6982508145454ce325ddbe47a25d4ec3d2311933"])])
        let all = ContractLookup.resolveOffline(Self.pepeBridged, chains: Self.evm, custom: [], list: list)
        #expect(all.map(\.source) == [.catalog, .catalog])
        #expect(Set(all.compactMap(\.chain?.id)) == ["arbitrum", "bnb"])
        #expect(all.allSatisfy { $0.coinID == "pepe" && $0.asset?.origin == .discovered && $0.asset?.isVerified == false })
        // So a BNB Chain pedida: so ela.
        let bnb = ContractLookup.resolveOffline(Self.pepeBridged, chains: [Self.chain("bnb")], custom: [], list: list)
        #expect(bnb.count == 1 && bnb.first?.chain?.id == "bnb")
        // Nenhuma das redes da lista: a linha de buscar na rede, com as redes pedidas.
        let elsewhere = ContractLookup.resolveOffline(Self.pepeBridged, chains: [Self.chain("base"), Self.chain("optimism")], custom: [], list: list)
        #expect(elsewhere.map(\.source) == [.unknown])
        #expect(elsewhere.first?.chains.map(\.id) == ["base", "optimism"])
        #expect(elsewhere.first?.asset == nil)
    }

    @Test("Ordem de confianca: custom antes do que a carteira tem, que vem antes do usado numa troca e do catalogo")
    func priority() throws {
        let checksummed = try EVMAddress(Self.other).checksummed
        let list = try Self.list([("outra", "OUT", "Outra", ["base": Self.other, "arbitrum": Self.other, "optimism": Self.other, "polygon": Self.other])])
        let traded = Asset(chainID: "optimism", kind: .token(contract: checksummed), symbol: "OUT", name: "Outra", decimals: 18,
                           coingeckoID: nil, isStablecoin: false, origin: .discovered)
        let matches = ContractLookup.resolveOffline(
            Self.other, chains: [Self.chain("base"), Self.chain("arbitrum"), Self.chain("optimism"), Self.chain("polygon")],
            custom: [Self.custom("base", checksummed, "OUT")], held: [Self.held("arbitrum", checksummed, "OUT")], traded: [traded], list: list
        )
        #expect(matches.map(\.source) == [.custom, .held, .traded, .catalog])
        #expect(matches.map { $0.chain?.id } == ["base", "arbitrum", "optimism", "polygon"])
        // A custom e o que a carteira tem levam o id que a lista de dentro confirma pelo contrato.
        #expect(matches.allSatisfy { $0.coinID == "outra" })
    }

    @Test("Token suspeito que a carteira tem: fora, e sem a linha de buscar na rede")
    func suspiciousHeldExcluded() throws {
        let checksummed = try EVMAddress(Self.other).checksummed
        let list = try Self.list([("outra", "OUT", "Outra", ["base": Self.other])])
        let matches = ContractLookup.resolveOffline(Self.other, chains: [Self.chain("base"), Self.chain("arbitrum")], custom: [],
                                                    held: [Self.held("base", checksummed, "OUT", reasons: [.bait])], list: list)
        #expect(matches.isEmpty)
    }

    @Test("Catalogo que imita um simbolo ou nome protegido: nunca a linha do catalogo")
    func imitatingCatalogRefused() throws {
        let list = try Self.list([
            ("tether", "USDT", "Tether", ["base": Self.other]),
            ("fake-coin", "USDCX", "USD Coin", ["arbitrum": Self.other]),
        ])
        let matches = ContractLookup.resolveOffline(Self.other, chains: [Self.chain("base"), Self.chain("arbitrum")], custom: [], list: list)
        #expect(!matches.contains { $0.source == .catalog })
        // Sem nada confiavel, so o caminho do Adicionar moeda, que le na rede e mostra os sinais de golpe.
        #expect(matches.map(\.source) == [.unknown])
        // A custom que imita aparece com a marca de suspeita, nunca como a moeda verdadeira.
        let fake = Self.custom("base", try EVMAddress(Self.other).checksummed, "USDT", name: "Tether USD")
        let saved = ContractLookup.resolveOffline(Self.other, chains: [Self.chain("base")], custom: [fake], list: list)
        #expect(saved.map(\.source) == [.custom])
        #expect(saved.first?.imitates == true)
        #expect(saved.first?.asset?.isVerified == false)
    }

    // MARK: Solana, Tron, TON

    @Test("Solana: o mint do SOL embrulhado e um programa da rede nao sao token")
    func solanaRefused() {
        let solana = [Self.chain("solana")]
        for text in ["So11111111111111111111111111111111111111112", "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA",
                     "11111111111111111111111111111111"] {
            #expect(ContractLookup.candidates(text, chains: solana).isEmpty)
            #expect(ContractLookup.resolveOffline(text, chains: solana, custom: [], list: nil).isEmpty)
        }
        // Um mint qualquer: a linha de buscar na rede.
        let bonk = "DezXAZ8z7PnrnRJjz3wXBoRgixCa6xjnB7YaB1pPB263"
        #expect(ContractLookup.resolveOffline(bonk, chains: solana, custom: [], list: nil).map(\.source) == [.unknown])
    }

    @Test("Tron: o USDT da lista e um TRC-20 do catalogo")
    func tron() throws {
        let tron = [Self.chain("tron")]
        let usdt = ContractLookup.resolveOffline("TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t", chains: tron, custom: [], list: nil)
        #expect(usdt.map(\.source) == [.listed] && usdt.first?.asset?.symbol == "USDT")
        let contract = "TQgcDvhr6c1EUDnFxiAmuYpBewT3uJSnHF"
        let list = try Self.list([("4tb-coin", "4TB", "4TB Coin", ["tron": contract])])
        let found = ContractLookup.resolveOffline(contract, chains: tron, custom: [], list: list)
        #expect(found.map(\.source) == [.catalog] && found.first?.coinID == "4tb-coin")
        // Uma letra trocada: o checksum do base58 nao fecha.
        #expect(ContractLookup.candidates("TQgcDvhr6c1EUDnFxiAmuYpBewT3uJSnHG", chains: tron).isEmpty)
    }

    @Test("TON: EQ, UQ e a forma crua sao o mesmo mestre, dos dois lados")
    func tonForms() throws {
        let ton = [Self.chain("ton")]
        guard case .success(let parsed) = TONAddress.parse("EQCxE6mUtQJKFnGfaROTKOt1lZbDiiX1kCixRv7Nw2Id_sDs") else {
            Issue.record("USDT da TON nao abriu")
            return
        }
        for text in [parsed.address.friendly(bounceable: true), parsed.address.friendly(bounceable: false), parsed.address.raw] {
            let found = ContractLookup.resolveOffline(text, chains: ton, custom: [], list: nil)
            #expect(found.map(\.source) == [.listed], "\(text)")
        }
        // Um jetton fora da lista, escrito cru na lista de dentro e colado como UQ: o mesmo.
        guard case .success(let jetton) = TONAddress.parse("EQBT2Ee4Lx5w9uI7oMly5upXNs3ABWL_Fwk1uiM74gZCGaYt") else {
            Issue.record("jetton nao abriu")
            return
        }
        let list = try Self.list([("1rus-dao", "1RUSD", "1RUS DAO", ["ton": jetton.address.raw])])
        for text in [jetton.address.friendly(bounceable: false), jetton.address.friendly(bounceable: true), jetton.address.raw] {
            let found = ContractLookup.resolveOffline(text, chains: ton, custom: [], list: list)
            #expect(found.map(\.source) == [.catalog], "\(text)")
            #expect(found.first?.kind == .token(contract: jetton.address.friendly(bounceable: true)))
        }
        // A custom salva em EQ acha o UQ colado.
        let saved = Self.custom("ton", jetton.address.friendly(bounceable: true), "1RUSD")
        let custom = ContractLookup.resolveOffline(jetton.address.friendly(bounceable: false), chains: ton, custom: [saved], list: list)
        #expect(custom.map(\.source) == [.custom])
    }

    // MARK: XRP Ledger e Stellar

    @Test("XRP Ledger e Stellar: o emissor sozinho acha so a lista e as custom, nunca a linha de buscar na rede")
    func issuers() {
        let rlusd = ContractLookup.resolveOffline("rMxCKbEDwqr76QuheSUMdEGf4B9xJ8m5De", chains: [Self.chain("xrpl")], custom: [], list: nil)
        #expect(rlusd.map(\.source) == [.listed] && rlusd.first?.asset?.symbol == "RLUSD")
        let usdc = ContractLookup.resolveOffline("GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN", chains: [Self.chain("stellar")],
                                                 custom: [], list: nil)
        #expect(usdc.contains { $0.source == .listed && $0.asset?.symbol == "USDC" })
        // Um emissor que a carteira nao conhece: nada (o Adicionar moeda pede o codigo junto).
        let issuer = "rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh"
        #expect(ContractLookup.resolveOffline(issuer, chains: [Self.chain("xrpl")], custom: [], list: nil).isEmpty)
        let saved = Asset(chainID: "xrpl", kind: .issued(code: "SOLO", issuer: issuer), symbol: "SOLO", name: "Sologenic", decimals: 15,
                          coingeckoID: nil, isStablecoin: false, origin: .custom)
        let custom = ContractLookup.resolveOffline(issuer, chains: [Self.chain("xrpl")], custom: [saved], list: nil)
        #expect(custom.map(\.source) == [.custom] && custom.first?.asset == saved)
        // O emissor em rede nao pedida: nada.
        #expect(ContractLookup.resolveOffline(issuer, chains: Self.evm, custom: [saved], list: nil).isEmpty)
    }

    // MARK: Segredo

    @Test("Segredo colado: a frase, a chave privada e os 64 hexadecimais nao dao linha nenhuma")
    func secrets() {
        let hex64 = "4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318"
        let secrets = [
            hex64, "0x" + hex64,
            "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",
            "abandonabandonabandonabandonabandonabout",
            // A chave da Solana (64 bytes em base58).
            Base58.bitcoin.encode((0..<64).map { UInt8(($0 * 37 + 11) % 256) }),
            // WIF do Bitcoin.
            "5HueCGU8rMjxEXxiPuD5BDku4MkFqeZyd4dZ1jvhTVqvbTLvyTJ",
            "PRIVATE_KEY=" + hex64,
        ]
        for text in secrets {
            #expect(!ContractLookup.passesSecretGate(text) || ContractLookup.candidates(text, chains: Chain.all).isEmpty, "\(text.prefix(8))")
            #expect(ContractLookup.resolveOffline(text, chains: Chain.all, custom: [], list: nil).isEmpty, "\(text.prefix(8))")
        }
        #expect(!ContractLookup.passesSecretGate(hex64))
        #expect(!ContractLookup.passesSecretGate("abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"))
        // Os contratos de verdade passam na porta.
        for text in [Self.usdc, "TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t", "DezXAZ8z7PnrnRJjz3wXBoRgixCa6xjnB7YaB1pPB263",
                     "EQCxE6mUtQJKFnGfaROTKOt1lZbDiiX1kCixRv7Nw2Id_sDs", "rMxCKbEDwqr76QuheSUMdEGf4B9xJ8m5De",
                     "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN"] {
            #expect(ContractLookup.passesSecretGate(text), "\(text)")
        }
    }

    @Test("O contrato continua nunca indo ao /search: a porta do CoinCatalog segue fechada para ele")
    func neverSentToSearch() {
        for text in [Self.usdc, Self.usdc.lowercased(), "TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t", "DezXAZ8z7PnrnRJjz3wXBoRgixCa6xjnB7YaB1pPB263",
                     "EQCxE6mUtQJKFnGfaROTKOt1lZbDiiX1kCixRv7Nw2Id_sDs"] {
            #expect(CoinCatalog.mayCarrySecret(text), "\(text)")
        }
    }

    /// Conta os pedidos que saem; responde vazio.
    final class CountingStub: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var asked: [String] = []
        static let lock = NSLock()
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            guard let url = request.url, let client else { return }
            Self.lock.withLock { Self.asked.append(url.absoluteString) }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: Data("{\"coins\":[]}".utf8))
            client.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @Test("D3: o jetton da TON com - e _ passa por mayCarrySecret, mas nunca vai ao /search do CoinGecko nem do CoinPaprika")
    func jettonNeverSearched() async throws {
        let jetton = "EQB60FnT-Owhhwua_9ppxdh3XMvk-C5q7nKya5s_Y7Z5yD62"
        #expect(ContractLookup.looksLikeContract(jetton))
        let client = HTTPClient(protocolClasses: [CountingStub.self], allowedHosts: ["api.coingecko.com", "api.coinpaprika.com"])
        CountingStub.lock.withLock { CountingStub.asked = [] }
        for text in [jetton, " \(jetton) ", "EQCxE6mUtQJKFnGfaROTKOt1lZbDiiX1kCixRv7Nw2Id_sDs", Self.usdc] {
            #expect(try await CoinCatalog.search(text, client: client).isEmpty, "\(text)")
        }
        #expect(CountingStub.lock.withLock { CountingStub.asked }.isEmpty)
        // A busca por nome segue saindo.
        _ = try? await CoinCatalog.search("pepe", client: client)
        #expect(!CountingStub.lock.withLock { CountingStub.asked }.isEmpty)
    }

    @Test("Texto que nao e contrato: nada, e a busca por nome segue como sempre")
    func notAContract() {
        for text in ["pepe", "Shiba Inu", "0x1234", "", "   ", "bitcoin:bc1qxy2kgdygjrsqtzq2n0yrf2493p83kkfjhx0wlh"] {
            #expect(ContractLookup.resolveOffline(text, chains: Chain.all, custom: [], list: nil).isEmpty, "\(text)")
            #expect(!ContractLookup.looksLikeContract(text), "\(text)")
        }
    }

    @Test("A linha encurta o contrato; o inteiro fica no Adicionar moeda")
    func shortened() {
        #expect(ContractLookup.shortened("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48") == "0xA0b8…eB48")
        #expect(ContractLookup.shortened("short") == "short")
    }
}
