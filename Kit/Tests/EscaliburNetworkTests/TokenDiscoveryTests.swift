import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// Tudo o que a conta tem, sem rede: o indexador EVM (Blockscout e Routescan) com o saldo
/// relido no Multicall3, a lista `trc20` da TronGrid com nome e casas lidos do contrato, os
/// jettons da tonapi, as contas de token da Solana com a Metaplex, os saldos da Stellar, a
/// leitura da moeda custom antes de salvar e o preco por contrato. Respostas gravadas em
/// Fixtures/leitores/tokens (04/10/2026, conta publica de teste do BIP-39 e contas publicas
/// de emissor; ver LEIA-ME.txt).
@Suite("Tokens fora da lista: descoberta, moeda custom e preco por contrato")
struct TokenDiscoveryTests {
    static let owner = "0x9858EfFD232B4033E47d90003D41EC34EcaEda94"
    static let custom = Asset(
        chainID: "base", kind: .token(contract: "0x58bDC4310db1b19854Ca9066deEd7E3dF4F2Ec9B"), symbol: "ABC", name: "Abc",
        decimals: 6, coingeckoID: nil, isStablecoin: false, origin: .custom
    )
    static let openAI = "0xd77cD3531c306204069684F48Af23F1213FE0165"
    static let xau = "0x3C3689f93A9869D1176Ccd187f93AD196EaF103E"
    static let decimalsSelector: [UInt8] = [0x31, 0x3c, 0xe5, 0x67]
    static let balanceOfSelector: [UInt8] = [0x70, 0xa0, 0x82, 0x31]

    /// O endereco perguntado num `balanceOf`; `nil` em outra chamada.
    static func balanceOfQuery(_ data: [UInt8]) -> EVMAddress? {
        guard data.count == 36, Array(data.prefix(4)) == balanceOfSelector else { return nil }
        return EVMAddress(bytes: Array(data[16..<36]))
    }

    /// Um token de verdade: saldo zero para quem nao e o dono (o canario da prova, 10/12/2026).
    static func otherHolder(_ data: [UInt8], owner: String = Self.owner) -> Bool {
        guard let asked = balanceOfQuery(data) else { return false }
        return asked != (try? EVMAddress(owner))
    }

    static func data(_ name: String) throws -> Data { try ReaderFixtures.data("tokens", name) }

    // MARK: EVM

    /// Base: o Blockscout diz quais contratos a conta tem; saldo e casas vem do Multicall3.
    static func baseTransport(indexer: Bool = true, openAIDecimalsFail: Bool = false) -> FixtureTransport {
        FixtureTransport([{ request, body in
            if request.url.host == "idx.test" {
                guard indexer else { throw HTTPClient.Failure.status(503) }
                #expect(request.url.path.hasSuffix("/addresses/\(Self.owner)/tokens"))
                return try Self.data("blockscout-tokens-base")
            }
            switch FixtureTransport.method(body) {
            case "eth_getBalance": return rpcResult("\"0x0\"")
            case "eth_call":
                let calls = try BalanceBatchTests.calls(body)
                let items: [(Bool, [UInt8])] = calls.map { call in
                    let target = call.target.checksummed
                    if Self.otherHolder(call.data) { return (true, BalanceBatchTests.word(0)) }
                    if Array(call.data.prefix(4)) == Self.decimalsSelector {
                        if openAIDecimalsFail, target == Self.openAI { return (false, []) }
                        // O indexador diz 18 para o OpenAI; a rede diz 6, e vale a rede.
                        return (true, BalanceBatchTests.word(target == Self.openAI ? 6 : 18))
                    }
                    if target == Self.custom.contractForTests { return (true, BalanceBatchTests.word(7_000_000)) }
                    if target == Self.xau { return (true, BalanceBatchTests.word(0)) }
                    if target == Self.openAI { return (true, BalanceBatchTests.word(4_000_000)) }
                    if TokenRegistry.find(chainID: "base", contract: target) != nil { return (true, BalanceBatchTests.word(0)) }
                    return (true, BalanceBatchTests.word(1_000_000_000_000_000_000))
                }
                return rpcResult("\"\(try BalanceBatchTests.aggregate3Result(items))\"")
            default: return nil
            }
        }])
    }

    static func service(_ transport: FixtureTransport) -> BalanceService {
        BalanceService(
            client: .shared, transport: transport, evm: ["base": testProviders("rpc-a")], xrpl: [],
            tokenIndex: ["base": ProviderPool.Provider(name: "blockscout", baseURL: URL(string: "https://idx.test/api/v2")!)]
        )
    }

    @Test("C1: sem decimals() lido na rede, o token aparece com as casas do indexador e fica sem valor em moeda")
    func decimalsUnread() async throws {
        let balance = try await Self.service(Self.baseTransport(openAIDecimalsFail: true)).balance(chain: .base, addresses: [Self.owner], custom: [Self.custom])
        let unlisted = try #require(balance.unlisted)
        let openAI = try #require(unlisted.first { $0.asset.id == "base:\(Self.openAI)" })
        #expect(openAI.decimalsUnread == true && !openAI.canBePriced && openAI.asset.decimals == 18)
        // Sem suspeita nenhuma, so as casas nao lidas ja tiram o valor.
        #expect(!UnlistedHolding(asset: openAI.asset, amount: openAI.amount, reasons: [], decimalsUnread: true).canBePriced)
        #expect(UnlistedHolding(asset: openAI.asset, amount: openAI.amount, reasons: []).canBePriced)
        let others = unlisted.filter { $0.asset.id != openAI.asset.id }
        #expect(others.allSatisfy { $0.decimalsUnread == nil } && others.contains(where: \.canBePriced))
        #expect(others.allSatisfy { $0.canBePriced == !$0.isSuspicious })
        // O cache gravado antes do campo abre, e o campo vai e volta.
        var fields = try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(openAI)) as? [String: Any])
        #expect(fields.removeValue(forKey: "decimalsUnread") != nil)
        let old = try JSONDecoder().decode(UnlistedHolding.self, from: try JSONSerialization.data(withJSONObject: fields))
        #expect(old.decimalsUnread == nil && old.asset == openAI.asset)
        #expect(try JSONDecoder().decode(UnlistedHolding.self, from: try JSONEncoder().encode(openAI)) == openAI)
    }

    @Test("C1: no total entram a lista, a nativa, a moeda custom e o token ja usado numa troca; o que so chegou, nao")
    func walletTotal() {
        let arrived = Asset(chainID: "base", kind: .token(contract: Self.openAI), symbol: "OPENAI", name: "OpenAI", decimals: 6, coingeckoID: nil,
                            isStablecoin: false, origin: .discovered)
        #expect(!WalletTotal.counts(arrived, traded: []))
        #expect(!WalletTotal.counts(arrived, traded: ["base:0x0000000000000000000000000000000000000001"]))
        #expect(WalletTotal.counts(arrived, traded: [arrived.id]))
        #expect(WalletTotal.counts(Self.custom, traded: []))
        #expect(WalletTotal.counts(.native(.base), traded: []))
        #expect(TokenRegistry.assets(on: .base).allSatisfy { WalletTotal.counts($0, traded: []) })
    }

    @Test("Total por posicao: a moeda em duas redes, uma que conta e outra que so chegou, soma a que conta (08/12/2026)")
    func walletTotalByPosition() {
        func arrived(_ chain: String) -> Asset {
            Asset(chainID: chain, kind: .token(contract: Self.openAI), symbol: "OPENAI", name: "OpenAI", decimals: 6, coingeckoID: nil,
                  isStablecoin: false, origin: .discovered)
        }
        let base = arrived("base"), arbitrum = arrived("arbitrum")
        // Trocada na Base (conta), so recebida na Arbitrum (fica de fora): antes a linha inteira saia do total.
        let mixed = WalletTotal.split([(base, 100), (arbitrum, 40)], traded: [base.id])
        #expect(mixed == WalletTotal.Split(counted: 100, outside: 40, outsidePositions: 1, allOutside: false))
        // Nenhuma conta: a linha inteira e estimativa.
        let none = WalletTotal.split([(base, 100), (arbitrum, 40)], traded: [])
        #expect(none.counted == 0 && none.outside == 140 && none.outsidePositions == 2 && none.allOutside)
        // Todas contam, e a posicao de fora sem valor nao entra na contagem da linha "fora do total".
        #expect(WalletTotal.split([(base, 100)], traded: [base.id]) == WalletTotal.Split(counted: 100, outside: 0, outsidePositions: 0, allOutside: false))
        #expect(WalletTotal.split([(base, 100), (arbitrum, 0)], traded: [base.id]).outsidePositions == 0)
        #expect(!WalletTotal.split([], traded: []).allOutside)
    }

    @Test("Trocados por carteira (08/12/2026): o da A nao conta na B, sem teto, e a migracao leva a lista de antes a todas")
    func tradedByWallet() throws {
        let a = UUID(), b = UUID(), novo = UUID()
        func token(_ n: Int) -> Asset {
            Asset(chainID: "base", kind: .token(contract: String(format: "0x%040x", n)), symbol: "T\(n)", name: "T\(n)", decimals: 6,
                  coingeckoID: nil, isStablecoin: false, origin: .discovered)
        }
        let legacy = [token(1), token(2)]
        // Migracao: cada carteira gravada leva a lista de antes inteira; nada sai do total de ninguem.
        let migrated = try #require(TradedByWallet.migrated(nil, legacy: legacy.map(\.id), wallets: [a, b]))
        #expect(migrated == [a: Set(legacy.map(\.id)), b: Set(legacy.map(\.id))])
        #expect(TradedByWallet.migrated(migrated, legacy: legacy.map(\.id), wallets: [a, b]) == nil)
        // Sem o mapa (antes da migracao), a lista de antes vale para todas, como antes.
        #expect(TradedByWallet.ids(for: novo, map: nil, legacy: legacy.map(\.id)) == Set(legacy.map(\.id)))
        // A troca na A: conta na A, e nao na B, que so recebeu o mesmo contrato; nem na carteira criada depois.
        let traded = token(3)
        var map = TradedByWallet.adding([traded.id], wallet: a, to: migrated)
        var list = [traded] + legacy
        #expect(WalletTotal.counts(traded, traded: TradedByWallet.ids(for: a, map: map, legacy: list.map(\.id))))
        #expect(!WalletTotal.counts(traded, traded: TradedByWallet.ids(for: b, map: map, legacy: list.map(\.id))))
        #expect(TradedByWallet.ids(for: novo, map: map, legacy: list.map(\.id)).isEmpty)
        // Sem teto: a 60a troca nao tira a primeira do total (antes, a lista cortada em 50 tirava, e o total caia sem aviso).
        for n in 100..<160 { map = TradedByWallet.adding([token(n).id], wallet: a, to: map) }
        let cut = Array(([traded] + legacy + (100..<160).map(token)).prefix(50)).map(\.id)
        #expect(TradedByWallet.ids(for: a, map: map, legacy: cut).isSuperset(of: [traded.id, legacy[0].id, token(100).id, token(159).id]))
        // Um id na lista que nenhuma carteira tem no mapa (gravado por um caminho que ainda nao diz quem trocou): vale para
        // todas, como antes.
        let orphan = token(9)
        #expect(TradedByWallet.ids(for: b, map: map, legacy: list.map(\.id) + [orphan.id]).contains(orphan.id))
        // A carteira A sai: os ids que so ela tinha saem da lista e nao viram "de ninguem" no total da B.
        list.append(orphan)
        let removed = TradedByWallet.removing(a, map: map, legacy: list)
        #expect(removed.map?[a] == nil && removed.map?[b] == Set(legacy.map(\.id)))
        #expect(removed.legacy?.map(\.id) == legacy.map(\.id) + [orphan.id])
        #expect(!TradedByWallet.ids(for: b, map: removed.map, legacy: (removed.legacy ?? []).map(\.id)).contains(traded.id))
    }

    @Test("C9: o mestre do jetton casa pelo endereco inteiro; o mesmo hash noutra workchain nao e o token")
    func tonWholeAddress() throws {
        let hash = [UInt8](repeating: 0xAB, count: 32)
        guard case .success(let parsed) = TONAddress.parse("0:" + String(repeating: "ab", count: 32)) else { Issue.record("endereco"); return }
        let master = parsed.address
        let asset = Asset(chainID: "ton", kind: .token(contract: master.friendly(bounceable: true)), symbol: "JET", name: "Jet", decimals: 9,
                          coingeckoID: nil, isStablecoin: false, origin: .custom)
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        #expect(TONAddressMatcher.same(asset, raw: "0:" + hex))
        #expect(TONAddressMatcher.same(asset, raw: "0:" + hex.uppercased()))
        #expect(!TONAddressMatcher.same(asset, raw: "-1:" + hex))
        #expect(!TONAddressMatcher.same(asset, raw: "0:" + String(repeating: "cd", count: 32)))
        #expect(!TONAddressMatcher.same(asset, raw: hex))
    }

    @Test("C8: codigo de moeda do XRP Ledger exato; so o de 40 hexadecimais ignora a caixa")
    func xrplExactCode() throws {
        #expect(XRPLCodeMatcher.same("USD", "USD") && !XRPLCodeMatcher.same("USD", "usd") && !XRPLCodeMatcher.same("Usd", "USD"))
        let hex = "5553444300000000000000000000000000000000"
        #expect(XRPLCodeMatcher.same(hex, hex.lowercased()) && !XRPLCodeMatcher.same(hex, "USDC"))
        let issuer = "rMxCKbEDwqr76QuheSUMdEGf4B9xJ8m5De"
        let lower = Asset(chainID: "xrpl", kind: .issued(code: "usd", issuer: issuer), symbol: "usd", name: "usd", decimals: 6, coingeckoID: nil,
                          isStablecoin: false, origin: .custom)
        let json = try StrictJSON.parse(Data(#"{"lines":[{"account":"\#(issuer)","currency":"USD","balance":"2"}]}"#.utf8))
        let read = BalanceService.trustLineHoldings(json, custom: [lower])
        // A linha "USD" nao e a moeda custom "usd": fica em outros tokens, e nao no saldo da custom.
        #expect(read.holdings.isEmpty && read.unlisted.count == 1)
        let exact = Asset(chainID: "xrpl", kind: .issued(code: "USD", issuer: issuer), symbol: "USD", name: "USD", decimals: 6, coingeckoID: nil,
                          isStablecoin: false, origin: .custom)
        #expect(BalanceService.trustLineHoldings(json, custom: [exact]).holdings.map(\.asset) == [exact])
    }

    @Test("Base: os 17 tokens do indexador, com saldo e casas relidos na rede, a moeda custom e o filtro de golpe")
    func evmDiscovery() async throws {
        let transport = Self.baseTransport()
        let balance = try await Self.service(transport).balance(chain: .base, addresses: [Self.owner], custom: [Self.custom])
        // A moeda custom entra no saldo como qualquer outra, marcada.
        let custom = try #require(balance.holdings.first { $0.asset == Self.custom })
        #expect(custom.amount == BigUInt(7_000_000) && custom.asset.isCustom)
        let unlisted = try #require(balance.unlisted)
        // XAU tem saldo zero na rede (o indexador dizia 9): fica fora.
        #expect(unlisted.count == 16)
        #expect(!unlisted.contains { $0.asset.id == "base:\(Self.xau)" })
        // OpenAI: saldo e casas da rede, nao do indexador.
        let openAI = try #require(unlisted.first { $0.asset.id == "base:\(Self.openAI)" })
        #expect(openAI.amount == BigUInt(4_000_000) && openAI.asset.decimals == 6 && !openAI.isSuspicious)
        #expect(openAI.asset.origin == .discovered && openAI.asset.coingeckoID == nil)
        // Os que nao levantam suspeita vem primeiro; os de golpe ficam marcados.
        #expect(unlisted.prefix(2).allSatisfy { !$0.isSuspicious })
        #expect(unlisted.filter(\.isSuspicious).count == 14)
        let fakeUSDC = try #require(unlisted.first { $0.asset.id == "base:0xe6758D2203A62C16960c55E97b43fA0Cfed93b1A" })
        #expect(fakeUSDC.reasons.contains(.link) && fakeUSDC.reasons.contains(.bait))
        #expect(balance.unknownTokenCount == 16)
        // Uma leitura de saldo nativo, o indexador, um lote de saldos e um de casas.
        #expect(transport.requests.count == 4)
    }

    @Test("Indexador fora do ar: a lista e a moeda custom continuam")
    func evmIndexerDown() async throws {
        let balance = try await Self.service(Self.baseTransport(indexer: false)).balance(chain: .base, addresses: [Self.owner], custom: [Self.custom])
        #expect(balance.holdings.contains { $0.asset == Self.custom })
        #expect(balance.unlisted == [])
    }

    @Test("Blockscout: pagina seguinte pelos parametros que a propria resposta da")
    func blockscoutPaging() async throws {
        let first = """
        {"items":[{"token":{"address_hash":"0x58bDC4310db1b19854Ca9066deEd7E3dF4F2Ec9B","name":"A","symbol":"A","decimals":"6","type":"ERC-20","reputation":"ok"},"value":"1"}],
         "next_page_params":{"fiat_value":null,"id":1234,"items_count":50,"value":"1"}}
        """
        let second = """
        {"items":[{"token":{"address_hash":"0x1111111111111111111111111111111111111111","name":null,"symbol":null,"decimals":null,"type":"ERC-20","reputation":"scam"},"value":"2"},
                  {"token":{"address_hash":"0x2222222222222222222222222222222222222222","name":"NFT","symbol":"N","decimals":null,"type":"ERC-721"},"value":"1"}],
         "next_page_params":null}
        """
        let transport = FixtureTransport([{ request, _ in
            let query = request.url.query ?? ""
            return Data((query.contains("id=1234") ? second : first).utf8)
        }])
        let provider = ProviderPool.Provider(name: "blockscout", baseURL: URL(string: "https://idx.test/api/v2")!)
        let tokens = try await TokenIndex.fetch(provider, owner: try EVMAddress(Self.owner), transport: transport)
        #expect(tokens.count == 2)
        #expect(tokens[1].flagged && tokens[1].decimals == nil && tokens[1].symbol.isEmpty)
        #expect(transport.requests.count == 2)
        let query = transport.requests[1].url.query ?? ""
        #expect(query.contains("type=ERC-20") && query.contains("items_count=50") && !query.contains("fiat_value"))
    }

    @Test("Routescan (Avalanche): os ERC-20 da conta; BUSD.e de poeira fica suspeito")
    func routescan() throws {
        let tokens = try TokenIndex.parseRoutescan(StrictJSON.parse(Self.data("routescan-erc20-holdings-avalanche")))
        #expect(tokens.count == 2)
        let busd = try #require(tokens.first { $0.symbol == "BUSD.e" })
        let holding = UnlistedHolding.make(
            chain: .avalanche, kind: .token(contract: busd.contract.checksummed), symbol: busd.symbol, name: busd.name,
            decimals: busd.decimals ?? 0, amount: BigUInt(500_000_000)
        )
        #expect(holding.reasons == [.dust])
    }

    /// Base pela Alchemy (gravado em 15/10/2026): os saldos de todos os ERC-20 que a conta
    /// ja teve, e o lote de metadados dos que tem saldo.
    static func alchemyTransport(metadata: Bool = true) -> FixtureTransport {
        FixtureTransport([{ _, body in
            if case .array? = body { return metadata ? try Self.data("alchemy-metadados-base") : nil }
            guard FixtureTransport.method(body) == "alchemy_getTokenBalances" else { return nil }
            return try Self.data("alchemy-saldos-base")
        }])
    }

    @Test("Alchemy (Base): so os contratos com saldo, nome e simbolo num lote, endereco so no corpo")
    func alchemyIndex() async throws {
        let owner = try EVMAddress(Self.owner)
        let transport = Self.alchemyTransport()
        let provider = ProviderPool.Provider(name: "alchemy", baseURL: URL(string: "https://alchemy.test/v2/chave")!)
        let tokens = try await TokenIndex.fetch(provider, owner: owner, transport: transport)

        let balances = try StrictJSON.parse(Self.data("alchemy-saldos-base")).field("result", "r")
        let nonZero = try balances.field("tokenBalances", "t").array("t").filter {
            (try? $0.field("tokenBalance", "b").quantity("b").isZero) == false
        }
        #expect(tokens.count == nonZero.count)
        #expect(tokens.count < (try balances.field("tokenBalances", "t").array("t").count))
        #expect(transport.requests.count == 2)
        #expect(transport.requests.allSatisfy { !$0.url.absoluteString.lowercased().contains(Self.owner.lowercased()) })
        #expect(tokens.allSatisfy { !$0.symbol.isEmpty && $0.logo == nil && !$0.flagged })
    }

    @Test("Alchemy: sem o lote de metadados, os tokens vem sem nome, mas vem")
    func alchemyIndexWithoutMetadata() async throws {
        let transport = Self.alchemyTransport(metadata: false)
        let provider = ProviderPool.Provider(name: "alchemy", baseURL: URL(string: "https://alchemy.test/v2/chave")!)
        let tokens = try await TokenIndex.fetch(provider, owner: try EVMAddress(Self.owner), transport: transport)
        #expect(!tokens.isEmpty)
        #expect(tokens.allSatisfy { $0.symbol.isEmpty && $0.decimals == nil })
    }

    /// BNB Chain pela Alchemy (gravado em 16/10/2026): os saldos em tres paginas, cada uma
    /// pedida com a `pageKey` da anterior, e o lote de metadados dos que tem saldo.
    static func alchemyBNBTransport() throws -> FixtureTransport {
        let pages = try (1...3).map { try Self.data("alchemy-saldos-bnb-\($0)") }
        let keys = try pages.map { page -> String? in
            try StrictJSON.parse(page).field("result", "r").optionalField("pageKey").map { try $0.string("pageKey") }
        }
        return FixtureTransport([{ _, body in
            if case .array? = body { return try Self.data("alchemy-metadados-bnb") }
            guard FixtureTransport.method(body) == "alchemy_getTokenBalances" else { return nil }
            let params = FixtureTransport.params(body)
            guard params.count == 3, case .object(let options) = params[2], case .string(let key)? = options["pageKey"] else {
                return pages[0]
            }
            guard let previous = keys.firstIndex(of: key), previous + 1 < pages.count else { return nil }
            return pages[previous + 1]
        }])
    }

    @Test("Alchemy (BNB Chain): as tres paginas pela pageKey, so os contratos com saldo, nome e simbolo num lote")
    func alchemyIndexBNB() async throws {
        Segredos.definir(["alchemy": "teste"])
        #expect(Endpoints.evmTokenIndex["bnb"]?.name == "alchemy")
        #expect(Endpoints.evmTokenIndex["bnb"]?.baseURL == Endpoints.alchemy["bnb"])
        let owner = try EVMAddress(Self.owner)
        let transport = try Self.alchemyBNBTransport()
        let provider = ProviderPool.Provider(name: "alchemy", baseURL: URL(string: "https://alchemy.test/v2/chave")!)
        let tokens = try await TokenIndex.fetch(provider, owner: owner, transport: transport)

        var held = 0
        for page in 1...3 {
            let balances = try StrictJSON.parse(Self.data("alchemy-saldos-bnb-\(page)")).field("result", "r")
            held += try balances.field("tokenBalances", "t").array("t").filter {
                (try? $0.field("tokenBalance", "b").quantity("b").isZero) == false
            }.count
        }
        #expect(held == 145)
        #expect(tokens.count == held)
        #expect(Set(tokens.map { $0.contract.checksummed }).count == tokens.count)
        // Tres paginas e um lote de metadados; o endereco nunca vai na URL.
        #expect(transport.requests.count == 4)
        #expect(transport.requests.allSatisfy { !$0.url.absoluteString.lowercased().contains(Self.owner.lowercased()) })
        #expect(tokens.allSatisfy { $0.logo == nil && !$0.flagged })
        #expect(tokens.contains { !$0.symbol.isEmpty && $0.decimals != nil })
    }

    @Test("BNB Chain: com a Alchemy fora do ar, os tokens voltam pela lista do CoinGecko; com ela no ar, a lista nem e baixada")
    func bnbTokenListFallback() async throws {
        let listed = try EVMAddress("0x1111111111111111111111111111111111111111")
        #expect(TokenRegistry.find(chainID: "bnb", contract: listed.checksummed) == nil)
        let list = """
        {"tokens":[{"chainId":56,"address":"\(listed.checksummed)","name":"Prumo Token","symbol":"PRUMO","decimals":18,
          "logoURI":"https://assets.coingecko.com/coins/images/1/thumb/prumo.png"}]}
        """
        func transport(alchemyUp: Bool) -> FixtureTransport {
            FixtureTransport([{ request, body in
                if request.url.host == "alchemy.test" {
                    guard alchemyUp else { throw HTTPClient.Failure.status(503) }
                    return rpcResult(#"{"address":"\#(Self.owner.lowercased())","tokenBalances":[]}"#)
                }
                if request.url.host == "tokens.coingecko.com" {
                    #expect(request.url.path == "/binance-smart-chain/all.json")
                    return Data(list.utf8)
                }
                switch FixtureTransport.method(body) {
                case "eth_getBalance": return rpcResult("\"0x0\"")
                case "eth_call":
                    let items: [(Bool, [UInt8])] = try BalanceBatchTests.calls(body).map { call in
                        if Array(call.data.prefix(4)) == Self.decimalsSelector { return (true, BalanceBatchTests.word(18)) }
                        if Self.otherHolder(call.data) { return (true, BalanceBatchTests.word(0)) }
                        return (true, BalanceBatchTests.word(call.target == listed ? 2_000_000_000_000_000_000 : 0))
                    }
                    return rpcResult("\"\(try BalanceBatchTests.aggregate3Result(items))\"")
                default: return nil
                }
            }])
        }
        func service(_ transport: FixtureTransport) -> BalanceService {
            BalanceService(
                client: .shared, transport: transport, evm: ["bnb": testProviders("rpc-a")], xrpl: [],
                tokenIndex: ["bnb": ProviderPool.Provider(name: "alchemy", baseURL: URL(string: "https://alchemy.test/v2/chave")!)],
                listScan: true
            )
        }

        let down = transport(alchemyUp: false)
        let balance = try await service(down).balance(chain: .bnb, addresses: [Self.owner])
        let prumo = try #require(balance.unlisted?.first { $0.asset.id == "bnb:\(listed.checksummed)" })
        #expect(prumo.amount == BigUInt(2_000_000_000_000_000_000) && !prumo.isSuspicious)
        #expect(prumo.logo?.absoluteString == "https://assets.coingecko.com/coins/images/1/large/prumo.png")
        #expect(down.requests.contains { $0.url.host == "alchemy.test" })

        let up = transport(alchemyUp: true)
        let normal = try await service(up).balance(chain: .bnb, addresses: [Self.owner])
        #expect(normal.unlisted?.isEmpty != false)
        #expect(!up.requests.contains { $0.url.host == "tokens.coingecko.com" })
    }

    /// Os dois tokens de golpe do relato (10/12/2026): na BNB Chain, sem a Alchemy, a varredura da lista do CoinGecko achava
    /// os dois em toda carteira, porque o `balanceOf` deles da saldo a qualquer endereco.
    static let posi = "0x5ca42204cdaa70d5c773946e69de942b85ca6706"
    static let tangyuan = "0x683e9dcf085e5efcc7925858aace94d4b8882024"

    @Test("Prova do canario (BNB, 10/12/2026): POSI e TANGYUAN somem, o token de verdade fica, canario sem resposta fica sem prova")
    func canaryProof() async throws {
        let real = try EVMAddress("0x1111111111111111111111111111111111111111")
        let silent = try EVMAddress("0x2222222222222222222222222222222222222222")
        let fakers = try [EVMAddress(Self.posi), EVMAddress(Self.tangyuan)]
        for token in [real, silent] + fakers { #expect(TokenRegistry.find(chainID: "bnb", contract: token.checksummed) == nil) }
        let owner = try EVMAddress(Self.owner)
        let entries = ([real, silent] + fakers).enumerated().map { index, token in
            #"{"chainId":56,"address":"\#(token.checksummed)","name":"T\#(index)","symbol":"T\#(index)","decimals":18}"#
        }
        let list = #"{"tokens":[\#(entries.joined(separator: ","))]}"#
        let transport = FixtureTransport([{ request, body in
            if request.url.host == "alchemy.test" { throw HTTPClient.Failure.status(503) }
            if request.url.host == "tokens.coingecko.com" { return Data(list.utf8) }
            switch FixtureTransport.method(body) {
            case "eth_getBalance": return rpcResult("\"0x0\"")
            case "eth_call":
                let items: [(Bool, [UInt8])] = try BalanceBatchTests.calls(body).map { call in
                    if Array(call.data.prefix(4)) == Self.decimalsSelector { return (true, BalanceBatchTests.word(18)) }
                    guard let asked = Self.balanceOfQuery(call.data) else { return (false, []) }
                    // O golpe: o mesmo saldo para qualquer endereco.
                    if fakers.contains(call.target) { return (true, BalanceBatchTests.word(5_000_000_000_000_000_000)) }
                    // O que nao responde ao canario (a chamada reverte), mas da o saldo do dono.
                    if call.target == silent { return asked == owner ? (true, BalanceBatchTests.word(3_000_000_000_000_000_000)) : (false, []) }
                    if call.target == real, asked == owner { return (true, BalanceBatchTests.word(2_000_000_000_000_000_000)) }
                    return (true, BalanceBatchTests.word(0))
                }
                return rpcResult("\"\(try BalanceBatchTests.aggregate3Result(items))\"")
            default: return nil
            }
        }])
        let service = BalanceService(
            client: .shared, transport: transport, evm: ["bnb": testProviders("rpc-a")], xrpl: [],
            tokenIndex: ["bnb": ProviderPool.Provider(name: "alchemy", baseURL: URL(string: "https://alchemy.test/v2/chave")!)],
            listScan: true
        )
        let balance = try await service.balance(chain: .bnb, addresses: [Self.owner])
        let unlisted = try #require(balance.unlisted)
        #expect(Set(unlisted.map(\.asset.id)) == ["bnb:\(real.checksummed)", "bnb:\(silent.checksummed)"])
        #expect(unlisted.first { $0.asset.id == "bnb:\(real.checksummed)" }?.balanceUnproven == nil)
        let unproven = try #require(unlisted.first { $0.asset.id == "bnb:\(silent.checksummed)" })
        #expect(unproven.balanceUnproven == true && unproven.amount == BigUInt(3_000_000_000_000_000_000))
        #expect(balance.unknownTokenCount == 2)

        // A prova: no mesmo `aggregate3`, por token, o canario antes do dono de novo, e as casas.
        let bodies = transport.requests.compactMap { $0.body.flatMap { try? StrictJSON.parse($0) } }
        let proofBody = try #require(bodies.last { body in
            (try? BalanceBatchTests.calls(body))?.contains { Array($0.data.prefix(4)) == Self.decimalsSelector } == true
        })
        let calls = try BalanceBatchTests.calls(proofBody)
        #expect(calls.count == 12)
        for (index, token) in ([real, silent] + fakers).enumerated() {
            let triple = Array(calls[(3 * index)..<(3 * index + 3)])
            #expect(triple.allSatisfy { $0.target == token })
            #expect(Self.balanceOfQuery(triple[0].data) == BalanceService.canary(owner: owner, token: token))
            #expect(Self.balanceOfQuery(triple[1].data) == owner)
            #expect(Array(triple[2].data.prefix(4)) == Self.decimalsSelector)
        }
    }

    @Test("O canario: keccak de rotulo, dono e contrato; outro por dono e por token, nunca o dono nem o zero")
    func canaryAddress() throws {
        let owner = try EVMAddress(Self.owner)
        let other = try EVMAddress("0x1111111111111111111111111111111111111111")
        let posi = try EVMAddress(Self.posi)
        let tangyuan = try EVMAddress(Self.tangyuan)
        let canary = BalanceService.canary(owner: owner, token: posi)
        #expect(canary.bytes == Array(Hash.keccak256(Array("escalibur.canario".utf8) + owner.bytes + posi.bytes).suffix(20)))
        #expect(canary == BalanceService.canary(owner: owner, token: posi))
        #expect(canary != BalanceService.canary(owner: owner, token: tangyuan))
        #expect(canary != BalanceService.canary(owner: other, token: posi))
        #expect(canary != owner && !canary.isZero)
        #expect(BalanceService.proofBatch % 3 == 0 && BalanceService.proofBatch <= Multicall3.maxCallsPerBatch)
    }

    @Test("A regra do canario: com saldo, golpe; zerado com o dono confirmado, prova; o resto, sem prova")
    func canaryVerdicts() {
        let some = BigUInt(5)
        #expect(BalanceService.canaryVerdict(owner: some, canary: some) == .faker)
        #expect(BalanceService.canaryVerdict(owner: nil, canary: some) == .faker)
        #expect(BalanceService.canaryVerdict(owner: some, canary: BigUInt()) == .proven)
        #expect(BalanceService.canaryVerdict(owner: some, canary: nil) == .unproven)
        #expect(BalanceService.canaryVerdict(owner: nil, canary: BigUInt()) == .unproven)
        #expect(BalanceService.canaryVerdict(owner: BigUInt(), canary: BigUInt()) == .unproven)
    }

    @Test("O cache gravado antes da prova do canario abre, e o campo vai e volta")
    func canaryFieldCodable() throws {
        let asset = Asset(chainID: "bnb", kind: .token(contract: Self.posi), symbol: "T", name: "T", decimals: 18, coingeckoID: nil,
                          isStablecoin: false, origin: .discovered)
        let holding = UnlistedHolding(asset: asset, amount: BigUInt(1), reasons: [], balanceUnproven: true)
        var fields = try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(holding)) as? [String: Any])
        #expect(fields.removeValue(forKey: "balanceUnproven") != nil)
        let old = try JSONDecoder().decode(UnlistedHolding.self, from: try JSONSerialization.data(withJSONObject: fields))
        #expect(old.balanceUnproven == nil && old.asset == asset)
        #expect(try JSONDecoder().decode(UnlistedHolding.self, from: try JSONEncoder().encode(holding)) == holding)
        let balance = ChainBalance(chainID: "bnb", holdings: [], accountExists: true, unknownTokenCount: 0, fetchedAt: .now, unlisted: [holding])
        #expect(try JSONDecoder().decode(ChainBalance.self, from: try JSONEncoder().encode(balance)).unlisted == [holding])
    }

    // MARK: Tron

    @Test("Tron: USDT da lista; os outros TRC-20 com nome e casas da TronGrid numa chamada, e o que faltar lido do contrato")
    func tron() async throws {
        let transport = FixtureTransport([{ request, body in
            if request.url.host == "trongrid.test", request.url.path.hasSuffix("v1/trc20/info") {
                // Gravada com 4 dos 5 contratos: o quinto vai ao contrato.
                return try Self.data("trongrid-trc20-info")
            }
            if request.url.host == "trongrid.test" { return try Self.data("trongrid-account-abandon") }
            // O contrato que faltou na gravacao responde como o KYC.
            guard request.url.path.hasSuffix("wallet/triggerconstantcontract"), case .object(let fields)? = body,
                  case .string("TVh4nokXoSxQGxh7T6Tn6NTb2uSUhAhLwb")? = fields["contract_address"],
                  case .string(let selector)? = fields["function_selector"]
            else { throw HTTPClient.Failure.status(500) }
            return try Self.data("tron-constant-\(selector.replacingOccurrences(of: "()", with: ""))-kyc")
        }])
        let service = BalanceService(client: .shared, transport: transport, evm: [:], xrpl: [], tron: testProviders("trongrid"))
        let balance = try await service.balance(chain: .tron, addresses: ["TUEZSdKsoDHQMeZwihtdoBiN46zxhGWYdH"])
        #expect(balance.holdings.contains { $0.asset.symbol == "USDT" && $0.asset.isVerified && $0.amount == BigUInt(8_235_005_783) })
        let unlisted = try #require(balance.unlisted)
        #expect(unlisted.count == 5)
        let kyc = try #require(unlisted.first { $0.asset.id == "tron:TQGaH1PigTUJsSbCootv52Hi92Gx2Hbmw8" })
        #expect(kyc.asset.symbol == "KYC" && kyc.asset.name == "KYC Public Welfare Token" && kyc.asset.decimals == 6)
        #expect(kyc.amount == BigUInt(1_000_000) && !kyc.isSuspicious)
        // Outro contrato com o simbolo USDT: imitacao.
        let fake = try #require(unlisted.first { $0.asset.id == "tron:TATx8MfXpWZ5tKiFVhB6K9r1kDY9hraoyT" })
        #expect(fake.asset.symbol == "USDT" && fake.reasons.contains(.imitation))
        // O que faltou na TronGrid foi lido do contrato.
        let direct = try #require(unlisted.first { $0.asset.id == "tron:TVh4nokXoSxQGxh7T6Tn6NTb2uSUhAhLwb" })
        #expect(direct.asset.symbol == "KYC" && direct.asset.decimals == 6)
        #expect(transport.requests.filter { $0.url.path.hasSuffix("v1/trc20/info") }.count == 1)
    }

    // MARK: TON

    @Test("TON: jettons da tonapi; lista negra da propria tonapi vira suspeito; moeda custom casa pelo mestre")
    func tonJettons() throws {
        let json = try StrictJSON.parse(Self.data("tonapi-jettons"))
        let plain = BalanceService.tonJettons(json)
        #expect(plain.holdings.isEmpty)
        #expect(plain.unlisted.count == 8)
        #expect(plain.unlisted.filter { $0.reasons.contains(.flaggedBySource) }.count == 2)
        // O mestre cru da tonapi vira a forma amigavel, a mesma da moeda custom.
        let first = try #require(plain.unlisted.first { !$0.isSuspicious })
        let custom = Asset(chainID: "ton", kind: first.asset.kind, symbol: first.asset.symbol, name: first.asset.name,
                           decimals: first.asset.decimals, coingeckoID: nil, isStablecoin: false, origin: .custom)
        let withCustom = BalanceService.tonJettons(json, custom: [custom])
        #expect(withCustom.holdings.map(\.asset) == [custom])
        #expect(withCustom.unlisted.count == 7)
    }

    // MARK: Stellar

    @Test("Stellar: XLM, a moeda custom e o resto em outros tokens, todos com 7 casas")
    func stellar() {
        let aqua = Asset(chainID: "stellar", kind: .issued(code: "AQUA", issuer: "GBNZILSTVQZ4R7IKQDGHYGY2QXL5QOFJYQMXPKWRRM5PAV7Y4M67AQUA"),
                         symbol: "AQUA", name: "AQUA", decimals: 7, coingeckoID: nil, isStablecoin: false, origin: .custom)
        let json = try! StrictJSON.parse(Data("""
        {"balances":[
          {"balance":"12.5000000","asset_type":"credit_alphanum4","asset_code":"AQUA","asset_issuer":"GBNZILSTVQZ4R7IKQDGHYGY2QXL5QOFJYQMXPKWRRM5PAV7Y4M67AQUA"},
          {"balance":"3.0000000","asset_type":"credit_alphanum4","asset_code":"SHX","asset_issuer":"GDSTRSHXHGJ7ZIVRBXEYE5Q74XUVCUSEKEBR7UCHEUUEK72N7I7KJ6JH"},
          {"balance":"0.0000000","asset_type":"credit_alphanum4","asset_code":"ZERO","asset_issuer":"GDSTRSHXHGJ7ZIVRBXEYE5Q74XUVCUSEKEBR7UCHEUUEK72N7I7KJ6JH"},
          {"balance":"1.5000000","asset_type":"native"}
        ]}
        """.utf8))
        let read = BalanceService.stellarBalances(json, custom: [aqua])
        #expect(read.holdings.first?.asset == .native(.stellar))
        #expect(read.holdings.contains(Holding(asset: aqua, amount: BigUInt(125_000_000))))
        #expect(read.unlisted.map(\.asset.symbol) == ["SHX"])
        #expect(read.unlisted.first?.reasons.isEmpty == true)
    }

    // MARK: Solana

    @Test("Solana: USDC da lista, a moeda custom e o BONK com nome e simbolo da Metaplex")
    func solana() async throws {
        let bonk = "DezXAZ8z7PnrnRJjz3wXBoRgixCa6xjnB7YaB1pPB263"
        let usdc = "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v"
        let mine = "7GCihgDB8fe6KNjn2MYtkzZcRjQy3t9GHdC8uHYmW2hr"
        let custom = Asset(chainID: "solana", kind: .token(contract: mine), symbol: "MINE", name: "Mine", decimals: 6, coingeckoID: nil,
                           isStablecoin: false, origin: .custom)
        @Sendable func account(_ mint: String, _ amount: String, _ decimals: Int) -> String {
            #"{"pubkey":"x","account":{"data":{"parsed":{"info":{"mint":"\#(mint)","owner":"o","tokenAmount":{"amount":"\#(amount)","decimals":\#(decimals),"uiAmountString":"0"}},"type":"account"},"program":"spl-token","space":165}}}"#
        }
        let metaplex = try Self.data("solana-getMultipleAccounts-metaplex-bonk")
        let transport = FixtureTransport([{ _, body in
            switch FixtureTransport.method(body) {
            case "getBalance": return rpcResult(#"{"context":{"slot":1},"value":5000}"#)
            case "getTokenAccountsByOwner":
                guard case .object(let filter)? = FixtureTransport.params(body).dropFirst().first,
                      case .string(let program)? = filter["programId"]
                else { return nil }
                if program == SolanaTokenProgram.token2022.programID.base58 { return rpcResult(#"{"context":{"slot":1},"value":[]}"#) }
                return rpcResult(#"{"context":{"slot":1},"value":[\#(account(bonk, "123450000", 5)),\#(account(usdc, "2000000", 6)),\#(account(mine, "3000000", 6)),\#(account(bonk, "0", 5))]}"#)
            case "getMultipleAccounts": return metaplex
            default: return nil
            }
        }])
        let service = BalanceService(client: .shared, transport: transport, evm: [:], xrpl: [], solana: testProviders("sol-a"))
        let balance = try await service.balance(chain: .solana, addresses: ["HAgk14JpMQLgt6rVgv7cBQFJWFto5Dqxi472uT3DKpqk"], custom: [custom])
        #expect(balance.holdings.first == Holding(asset: .native(.solana), amount: BigUInt(5000)))
        #expect(balance.holdings.contains { $0.asset.symbol == "USDC" && $0.asset.isVerified })
        #expect(balance.holdings.contains(Holding(asset: custom, amount: BigUInt(3_000_000))))
        let unlisted = try #require(balance.unlisted)
        #expect(unlisted.count == 1)
        #expect(unlisted[0].asset.symbol == "Bonk" && unlisted[0].asset.name == "Bonk" && unlisted[0].asset.decimals == 5)
        #expect(unlisted[0].amount == BigUInt(123_450_000) && !unlisted[0].isSuspicious)
    }

    @Test("Metaplex: o endereco derivado e a leitura da conta gravada")
    func metaplex() throws {
        let mint = try SolanaPublicKey(base58: "DezXAZ8z7PnrnRJjz3wXBoRgixCa6xjnB7YaB1pPB263")
        #expect(SolanaMetaplex.metadataAddress(mint: mint)?.base58 == "FDZZbyY9XGpL3CNKUZxLk3wFTTQYL3TkDiDzqxrizcPN")
        let json = try StrictJSON.parse(Self.data("solana-getMultipleAccounts-metaplex-bonk"))
        let encoded = try json.field("result", "r").field("value", "r").array("v")[0].field("data", "d").array("d")[0].string("d")
        let bytes = try #require(Data(base64Encoded: encoded))
        let parsed = try #require(SolanaMetaplex.parse([UInt8](bytes)))
        #expect(parsed.mint == mint && parsed.name == "Bonk" && parsed.symbol == "Bonk")
        #expect(SolanaMetaplex.parse([4] + [UInt8](repeating: 0, count: 10)) == nil)
    }

    // MARK: Sui, Aptos e Cardano (so exibicao)

    @Test("Sui: as outras moedas com nome, simbolo e casas do GraphQL; o tipo vai em variavel")
    func suiOtherCoins() throws {
        let usdc = "0xdba34672e30cb065b1f93e3ab55318768fd6fef66c15942c9f7cb846e2f900e7::usdc::USDC"
        let bait = "0x01392d0aa4e392e63f46d32823040775c555d43d0d02aac6de7563c7a50734dd::asui::ASUI"
        let bare = "0x0618a6296ed8cdf64d89ee4b1cb418f69346e8fb1eaa6275027df4fbe08b4b00::x::X"
        let query = SuiReader.metadataQuery([usdc, bait])
        #expect(String(decoding: query.serialized, as: UTF8.self).contains("$t1: String!"))
        #expect(!String(decoding: (try query.field("query", "q")).serialized, as: UTF8.self).contains("usdc"))
        let json = try StrictJSON.parse(Data("""
        {"data":{"m0":{"decimals":6,"name":"USDC","symbol":"USDC"},
                 "m1":{"decimals":9,"name":"aSUI (Bridge on: suibridgev2.com)","symbol":"aSUI"},"m2":null}}
        """.utf8))
        let readings = [
            SuiReader.BalanceReading(coinType: usdc, total: 2_500_000, address: 0, coins: 1),
            SuiReader.BalanceReading(coinType: bait, total: 1_000_000_000_000, address: 0, coins: 1),
            SuiReader.BalanceReading(coinType: bare, total: 7, address: 0, coins: 1),
        ]
        let coins = try SuiReader.parseOtherCoins(json, readings: readings)
        // O USDC oficial da Circle na Sui nao e imitacao; o "aSUI" com site no nome e isca.
        #expect(coins[0].asset.symbol == "USDC" && coins[0].asset.decimals == 6 && !coins[0].isSuspicious)
        #expect(coins[1].reasons.contains(.link))
        #expect(coins[2].asset.symbol == "X" && coins[2].asset.decimals == 0)
    }

    @Test("Aptos: o indexador da Aptos Labs; APT fica de fora, isca e USDT de ponte ficam suspeitos")
    func aptosOtherAssets() throws {
        let assets = try AptosReader.parseOtherAssets(StrictJSON.parse(Self.data("aptos-indexer-saldos")))
        #expect(assets.count == 2)
        let unlock = try #require(assets.first { $0.asset.symbol == "LAPT" })
        #expect(unlock.reasons.contains(.link) && unlock.reasons.contains(.bait))
        // O USDT da LayerZero nao e o fungible asset da Tether: imita o simbolo.
        let bridged = try #require(assets.first { $0.asset.symbol == "USDT" })
        #expect(bridged.reasons.contains(.imitation) && bridged.asset.decimals == 6)
    }

    @Test("Cardano: tokens nativos somados por politica e nome, com as casas do registro")
    func cardanoNativeTokens() throws {
        let tokens = try CardanoReader.nativeTokens(koios: ReaderFixtures.data("cardano", "koios-address_utxos-tokens"))
        #expect(!tokens.isEmpty)
        let night = try #require(tokens.first { $0.asset.symbol == "NIGHT" })
        #expect(night.asset.decimals == 6 && night.asset.id.hasPrefix("cardano:0691b2fecca1ac4f53cb6dfb00b7013e561d1f34403b957cbb5af1fa"))
        #expect(night.amount > BigUInt(100_000_000))
    }

    @Test("Polkadot Asset Hub: ativos com saldo pelo sidecar; USDt e USDC oficiais nao sao imitacao")
    func polkadotAssets() async throws {
        let transport = FixtureTransport([{ request, _ in
            let path = request.url.path
            if path.hasSuffix("/asset-balances") { return try Self.data("sidecar-asset-balances") }
            for id in ["1984", "30", "31337", "42069", "1337"] where path.hasSuffix("/assets/\(id)/asset-info") {
                return try Self.data("sidecar-asset-info-\(id)")
            }
            throw HTTPClient.Failure.status(404)
        }])
        let reader = PolkadotReader(transport: transport, providers: testProviders("dot-a"), sidecar: URL(string: "https://sidecar.test")!)
        let assets = try await reader.otherAssets("13UVJyLnbVp9RBZYFwFGyDvVd1y27Tt8tkntv6Q7JVPhFsTB")
        #expect(assets.count == 7)
        let usdt = try #require(assets.first { $0.asset.id == "polkadot:1984" })
        #expect(usdt.asset.symbol == "USDt" && usdt.asset.name == "Tether USD" && usdt.asset.decimals == 6 && !usdt.isSuspicious)
        #expect(assets.first { $0.asset.id == "polkadot:1337" }?.isSuspicious == false)
        // Sem metadados gravados: o numero do ativo, sem casas inventadas.
        let bare = try #require(assets.first { $0.asset.id == "polkadot:23" })
        #expect(bare.asset.symbol == "#23" && bare.asset.decimals == 0)
    }

    @Test("NEAR: tokens da FastNEAR, com nome e casas do ft_metadata do contrato")
    func nearTokens() async throws {
        let transport = FixtureTransport([{ request, body in
            if request.url.host == "fastnear-api.test" { return try Self.data("fastnear-ft-aurora") }
            if FixtureTransport.method(body) == "query" { return try Self.data("near-ft_metadata-metapool") }
            return nil
        }])
        let reader = NEARReader(transport: transport, providers: testProviders("near-a"), tokens: URL(string: "https://fastnear-api.test")!)
        let tokens = try await reader.otherTokens("aurora")
        #expect(tokens.count == 6)
        let staked = try #require(tokens.first { $0.asset.id == "near:meta-pool.near" })
        #expect(staked.asset.symbol == "STNEAR" && staked.asset.decimals == 24)
        #expect(transport.requests.first?.url.path == "/v1/account/aurora/ft")
    }

    // MARK: Moeda custom

    static func inspector(_ transport: FixtureTransport) -> TokenInspector {
        TokenInspector(
            transport: transport, evm: EVMReader(transport: transport, rpc: [:], history: [:], privateRelays: []),
            solana: testProviders("sol-a", "sol-b"), tron: testProviders("tron-a", "tron-b"),
            tonapi: URL(string: "https://tonapi.test/v2")!, toncenter: URL(string: "https://toncenter.test/api/v3")!,
            xrpl: testProviders("xrpl-a", "xrpl-b"), stellar: testProviders("horizon-a", "horizon-b")
        )
    }

    @Test("TON: tonapi e toncenter concordam nas casas do NOT; se discordam, nada e salvo")
    func inspectTON() async throws {
        let toncenter = LockedData(try Self.data("toncenter-jetton-masters-not"))
        let transport = FixtureTransport([{ request, _ in
            if request.url.host == "tonapi.test" { return try Self.data("tonapi-jetton-not") }
            if request.url.host == "toncenter.test" { return toncenter.value }
            return nil
        }])
        let kind = Asset.Kind.token(contract: "EQAvlWFDxGF2lXm67y4yzC17wYKD9A0guwPkMs1gOsM__NOT")
        let facts = try await Self.inspector(transport).inspect(chain: .ton, kind: kind)
        #expect(facts.asset.symbol == "NOT" && facts.asset.name == "Notcoin" && facts.asset.decimals == 9)
        #expect(facts.asset.isCustom && facts.sources == ["tonapi", "toncenter"] && facts.reasons.isEmpty)
        // O endereco vai cru para as duas fontes.
        #expect(transport.requests.allSatisfy { $0.url.absoluteString.contains("2f956143c461769579baef2e32cc2d7bc18283f40d20bb03e432cd603ac33ffc") })
        toncenter.value = Data(String(decoding: toncenter.value, as: UTF8.self).replacingOccurrences(of: "\"decimals\": \"9\"", with: "\"decimals\": \"6\"").utf8)
        await #expect(throws: TokenInspectionError.providersDisagree) {
            _ = try await Self.inspector(transport).inspect(chain: .ton, kind: kind)
        }
    }

    @Test("XRP Ledger: o emissor existe em dois servidores e tem a moeda em circulacao")
    func inspectXRPL() async throws {
        let transport = FixtureTransport([{ _, body in
            switch FixtureTransport.method(body) {
            case "account_info": return try Self.data("xrpl-account_info-solo")
            case "gateway_balances": return try Self.data("xrpl-gateway_balances-solo")
            default: return nil
            }
        }])
        let solo = Asset.Kind.issued(code: "534F4C4F00000000000000000000000000000000", issuer: "rsoLo2S1kiGeCcn6hCUXVrCpGMWLrRrLZz")
        let facts = try await Self.inspector(transport).inspect(chain: .xrpl, kind: solo)
        #expect(facts.asset.symbol == "SOLO" && facts.asset.decimals == 6 && facts.sources == ["xrpl-a", "xrpl-b"])
        #expect(facts.decimalsNote?.isEmpty == false)
        await #expect(throws: TokenInspectionError.unknownAsset) {
            _ = try await Self.inspector(transport).inspect(chain: .xrpl, kind: .issued(code: "USD", issuer: "rsoLo2S1kiGeCcn6hCUXVrCpGMWLrRrLZz"))
        }
    }

    @Test("Stellar: o ativo nas duas Horizons; sem registro, recusado")
    func inspectStellar() async throws {
        let aqua = Asset.Kind.issued(code: "AQUA", issuer: "GBNZILSTVQZ4R7IKQDGHYGY2QXL5QOFJYQMXPKWRRM5PAV7Y4M67AQUA")
        let found = FixtureTransport([{ _, _ in try Self.data("horizon-assets-aqua") }])
        let facts = try await Self.inspector(found).inspect(chain: .stellar, kind: aqua)
        #expect(facts.asset.symbol == "AQUA" && facts.asset.decimals == 7 && facts.sources == ["horizon-a", "horizon-b"])
        let empty = FixtureTransport([{ _, _ in Data(#"{"_embedded":{"records":[]}}"#.utf8) }])
        await #expect(throws: TokenInspectionError.unknownAsset) { _ = try await Self.inspector(empty).inspect(chain: .stellar, kind: aqua) }
    }

    @Test("Solana: o mint em dois provedores e o nome da Metaplex")
    func inspectSolana() async throws {
        let mint = try Self.data("solana-getAccountInfo-mint-bonk")
        let metaplex = try StrictJSON.parse(Self.data("solana-getMultipleAccounts-metaplex-bonk"))
        let account = try metaplex.field("result", "r").field("value", "r").array("v")[0]
        let pda = rpcResult(#"{"context":{"slot":1},"value":\#(String(decoding: account.serialized, as: UTF8.self))}"#)
        let transport = FixtureTransport([{ _, body in
            guard FixtureTransport.method(body) == "getAccountInfo", case .object(let options)? = FixtureTransport.params(body).last else { return nil }
            return options["encoding"] == .string("base64") ? pda : mint
        }])
        let facts = try await Self.inspector(transport).inspect(chain: .solana, kind: .token(contract: "DezXAZ8z7PnrnRJjz3wXBoRgixCa6xjnB7YaB1pPB263"))
        #expect(facts.asset.symbol == "Bonk" && facts.asset.decimals == 5 && facts.sources == ["sol-a", "sol-b"] && facts.notes.isEmpty)
    }

    @Test("Tron: decimals() em dois nos; simbolo e nome do contrato")
    func inspectTron() async throws {
        let transport = FixtureTransport([{ _, body in
            guard case .object(let fields)? = body, case .string(let selector)? = fields["function_selector"] else { return nil }
            return try Self.data("tron-constant-\(selector.replacingOccurrences(of: "()", with: ""))-kyc")
        }])
        let facts = try await Self.inspector(transport).inspect(chain: .tron, kind: .token(contract: "TQGaH1PigTUJsSbCootv52Hi92Gx2Hbmw8"))
        #expect(facts.asset.symbol == "KYC" && facts.asset.decimals == 6 && facts.sources == ["tron-a", "tron-b"])
    }

    // MARK: Preco por contrato

    @Test("Preco por contrato: CoinGecko, cache, contrato sem preco e a reserva do CoinPaprika")
    func tokenPrices() async throws {
        let arb = Asset(chainID: "arbitrum", kind: .token(contract: "0x912CE59144191C1204E64559FE8253a0e49E6548"), symbol: "ARB", name: "Arbitrum",
                        decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)
        let unknown = Asset(chainID: "arbitrum", kind: .token(contract: "0x1111111111111111111111111111111111111111"), symbol: "X", name: "X",
                            decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)
        let geckoDown = LockedFlag()
        let transport = FixtureTransport([{ request, _ in
            let url = request.url.absoluteString
            if request.url.host == "api.coingecko.com" {
                if geckoDown.value { throw HTTPClient.Failure.status(429) }
                #expect(url.contains("simple/token_price/arbitrum-one"))
                return url.contains("0x912CE59144191C1204E64559FE8253a0e49E6548") ? try Self.data("coingecko-token_price-arb") : Data("{}".utf8)
            }
            if url.contains("contracts/arb-arbitrum") {
                return Data(#"[{"address":"0x912ce59144191c1204e64559fe8253a0e49e6548","type":"Other","id":"arb-arbitrum","active":true}]"#.utf8)
            }
            if url.contains("tickers/arb-arbitrum") {
                return Data(#"{"id":"arb-arbitrum","name":"Arbitrum","symbol":"ARB","quotes":{"BRL":{"price":1.05,"percent_change_24h":2.0}}}"#.utf8)
            }
            return nil
        }])
        let clock = LockedClock()
        let market = MarketService(transport: transport, now: { clock.now })
        let first = await market.tokenQuotes([arb, unknown], currency: "brl")
        #expect(first[arb.id]?.price == 1.062 && first[unknown.id] == nil)
        #expect(transport.requests.count == 2)
        // Dentro da validade: nada novo, nem para o contrato sem preco.
        _ = await market.tokenQuotes([arb, unknown], currency: "brl")
        #expect(transport.requests.count == 2)
        // Vencido e com o CoinGecko em 429: a reserva por contrato.
        clock.advance(MarketService.tokenMissLifetime + 1)
        geckoDown.value = true
        let reserve = await market.tokenQuotes([arb], currency: "brl")
        #expect(reserve[arb.id]?.price == 1.05)
    }

    @Test("Token ja reconhecido: o preco vai pelo id do CoinGecko, nunca por contrato (auditoria de privacidade)")
    func recognizedTokenPricedByID() async throws {
        let arb = Asset(chainID: "arbitrum", kind: .token(contract: "0x912CE59144191C1204E64559FE8253a0e49E6548"), symbol: "ARB", name: "Arbitrum",
                        decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)
        let transport = FixtureTransport([{ request, _ in
            let url = request.url.absoluteString
            #expect(!url.contains("token_price") && !url.contains("/contracts/") && !url.contains("0x912"), "consulta por contrato: \(url)")
            if url.contains("simple/price") { return Data(#"{"arbitrum":{"brl":1.07,"brl_24h_change":1.5}}"#.utf8) }
            return nil
        }])
        let market = MarketService(transport: transport, now: { LockedClock().now })
        let found = await market.tokenQuotes([arb], currency: "brl", knownIDs: [arb.id: "arbitrum"])
        #expect(found[arb.id]?.price == 1.07)
        #expect(transport.requests.count == 1)
    }

    @Test("Logo guardada no aparelho: lida de volta pelas mesmas regras; 'nao existe' vale 30 dias")
    func logoStoredOnDevice() throws {
        let url = try #require(URL(string: "https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/ethereum/assets/0xTeste/logo.png"))
        // Um PNG de verdade (1x1): desde 28/11/2026 o guardado tambem passa pelo leitor rigido (`StrictImage`) ao ser lido.
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01,
                        0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, 0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
                        0x54, 0x78, 0x9C, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0xC9, 0xFE, 0x92, 0xEF, 0x00, 0x00, 0x00,
                        0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82])
        ImageLoader.store(png, for: url)
        guard case .image(let data)? = ImageLoader.stored(url) else { Issue.record("sem a logo guardada"); return }
        #expect(data == png)
        // So a assinatura de PNG, sem os blocos, ou com lixo depois do fim: nao e lida de volta.
        ImageLoader.store(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3]), for: url)
        #expect(ImageLoader.stored(url) == nil)
        ImageLoader.store(png + Data([0x00]), for: url)
        #expect(ImageLoader.stored(url) == nil)
        ImageLoader.store(Data("<svg>".utf8), for: url)
        #expect(ImageLoader.stored(url) == nil)
        ImageLoader.store(nil, for: url)
        guard case .missing? = ImageLoader.stored(url) else { Issue.record("sem a marca de logo que nao existe"); return }
        #expect(ImageLoader.stored(url, now: .now.addingTimeInterval(ImageLoader.missingLifetime + 60)) == nil)
        if let file = ImageLoader.file(for: url) { try? FileManager.default.removeItem(at: file) }
    }
}

extension Asset {
    var contractForTests: String? {
        if case .token(let contract) = kind { return contract }
        return nil
    }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}

final class LockedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_790_000_000)
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data
    init(_ data: Data) { self.data = data }
    var value: Data {
        get { lock.withLock { data } }
        set { lock.withLock { data = newValue } }
    }
}
