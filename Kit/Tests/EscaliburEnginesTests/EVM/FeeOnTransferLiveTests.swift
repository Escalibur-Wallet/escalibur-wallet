import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
import EscaliburNetwork

/// Token que cobra taxa em cada transferencia, ao vivo (pedido do dono em 08/12/2026: "Tentei comprar Kishu Inu e deu
/// varios erros diferentes"). So com ESCALIBUR_REDE=1. **So leitura: nada e assinado nem transmitido.** Os planos saem
/// com o estado real e param antes do assinador.
///
/// Compra: a "Binance 8" (`EVMTestAccounts`), que tem USDC. Venda: um detentor publico de KISHU na Ethereum
/// (0x61eD...CfED, sem codigo, com ETH para a taxa), cuja chave publica foi recuperada da assinatura da transacao
/// 0x03b4a3a6...c02f. Nenhum dos dois e do dono.
@Suite("Token com taxa na transferencia, ao vivo", .enabled(if: ProcessInfo.processInfo.environment["ESCALIBUR_REDE"] == "1"), .serialized)
struct FeeOnTransferLiveTests {
    typealias A = EVMTestAccounts

    static let holder = try! EVMAddress("0x61ed4b62e03798305818607c7160b2abff15cfed")
    static let holderPublicKey = [UInt8](hex: "03c06c70017ff61e21fbf6b514d1c55fe031700d742e5ab8cadab5260514cedbd1")!

    static func holderAccount() -> DerivedAccount {
        DerivedAccount(chainID: Chain.ethereum.id, path: A.path, address: holder.checksummed, publicKey: holderPublicKey, accountXPub: nil)
    }

    static func token(_ chain: Chain, _ contract: String, _ symbol: String, _ decimals: Int, _ coingecko: String?) -> Asset {
        Asset(chainID: chain.id, kind: .token(contract: contract), symbol: symbol, name: symbol, decimals: decimals, coingeckoID: coingecko,
              isStablecoin: false, origin: .discovered)
    }

    /// Desde 08/12/2026 na lista verificada (pedido do dono), marcado como token com taxa: a troca mede a taxa sempre.
    static let kishu = TokenRegistry.find(chainID: "ethereum", contract: "0xA2b4C0Af19cC16a6CfAcCe81F192B024d625817D")!

    static func usdc(_ chain: Chain) throws -> Asset {
        try #require(TokenRegistry.assets(on: chain).first { $0.symbol == "USDC" })
    }

    static func line(_ plan: SigningPlan, _ label: String) -> String? { plan.review.lines.first { $0.label == label }?.value }

    struct Tally {
        var planned = 0
        var errors: [String: Int] = [:]
        var quoteSeconds: [Double] = []
        var planSeconds: [Double] = []
        var receivedAtLeastShown = 0

        func report(_ name: String, attempts: Int) {
            func median(_ values: [Double]) -> String {
                let sorted = values.sorted()
                return sorted.isEmpty ? "-" : String(format: "%.2f", sorted[sorted.count / 2])
            }
            print("[ao vivo] \(name): \(planned) de \(attempts) planos (\(receivedAtLeastShown) com recebido simulado >= minimo mostrado); cotacao mediana \(median(quoteSeconds)) s, "
                + "plano mediano \(median(planSeconds)) s; erros: \(errors)")
        }
    }

    static let transferTopic = Hash.keccak256(Array("Transfer(address,address,uint256)".utf8))

    /// O que chega ao dono na simulacao das transacoes do plano (duas fontes, a menor): os `Transfer` do token comprado para
    /// ele na ultima chamada, a troca.
    static func simulatedReceived(_ plan: SigningPlan, owner: EVMAddress, buy: Asset) async throws -> BigUInt {
        // A moeda nativa aparece como Transfer do endereco 0xEEEE... (`traceTransfers`).
        let token: EVMAddress
        if case .token(let contract) = buy.kind { token = try EVMAddress(contract.lowercased()) } else { token = EVMAddress(bytes: [UInt8](repeating: 0xEE, count: 20))! }
        let calls = plan.transactions.compactMap { $0 as? EVMTransaction }.map {
            TradeSimulationRequest.Call(from: owner, to: $0.to, value: $0.value, data: $0.data)
        }
        let simulations = try await TradeStateReader().simulate(chain: plan.chain, calls: calls)
        return simulations.map { simulation -> BigUInt in
            guard let swap = simulation.calls.last, swap.success else { return 0 }
            return swap.logs.reduce(BigUInt()) { sum, log in
                guard log.address == token, log.topics.count == 3, log.topics[0] == transferTopic,
                      Array(log.topics[2].suffix(20)) == owner.bytes else { return sum }
                return sum + BigUInt(bigEndian: log.data)
            }
        }.min() ?? 0
    }

    static func attempt(_ name: String, round: Int, request: TradeRequest, owner: EVMAddress, tally: inout Tally) async {
        let engine = TradeEngines.engine(for: request.chain)!
        let clock = ContinuousClock()
        var quote: TradeQuote?
        let quoteTime = await clock.measure {
            do { quote = try await engine.quote(request) } catch {
                let text = (error as? SendEngineError)?.errorDescription ?? String(describing: error)
                tally.errors["cotacao: " + text, default: 0] += 1
                print("[ao vivo] \(name) \(round): sem cotacao: \(text)")
            }
        }
        tally.quoteSeconds.append(Double(quoteTime.components.seconds) + Double(quoteTime.components.attoseconds) / 1e18)
        guard let quote else { return }
        // O aceite da regra de preco (decisao do dono em 08/12/2026) e o da taxa, marcados como o dono marcaria na tela.
        var request = request
        request.acceptedBelowMarketBps = quote.belowMarketBps
        if quote.transferFee?.needsConsent == true { request.acceptedTransferFeeBps = quote.transferFee?.maxBps }
        let compared = "desvio do mercado \(quote.marketDeviationBps.map(String.init) ?? "sem referencia") bps, " + "\(quote.providersCompared) provedores, pernas \(quote.legs.map(\.provider)), minimo mostrado \(quote.minimumOut), "
            + "esperado \(quote.expectedOut), taxa do token \(quote.transferFee.map { "\($0.sellBps)/\($0.buyBps) bps" } ?? "nenhuma")"
        do {
            var plan: SigningPlan?
            let planTime = try await clock.measure { plan = try await engine.plan(request, quote: quote) }
            tally.planSeconds.append(Double(planTime.components.seconds) + Double(planTime.components.attoseconds) / 1e18)
            let made = plan!
            let minimum = made.review.incomingMinimum?.amount ?? 0
            #expect(minimum >= quote.minimumOut)
            let received = try await simulatedReceived(made, owner: owner, buy: request.buy)
            #expect(received >= quote.minimumOut)
            if received >= quote.minimumOut { tally.receivedAtLeastShown += 1 }
            tally.planned += 1
            let distance = received.isZero ? 0 : Int(((received.subtractingReportingUnderflow(minimum) ?? 0) * BigUInt(10_000) / received).uint64 ?? 0)
            print("[ao vivo] \(name) \(round): A1 tolerancia \(request.slippageBasisPoints) bps, minimo mostrado \(quote.minimumOut), garantido \(minimum), "
                + "recebido \(received), distancia \(distance) bps")
            print("[ao vivo] \(name) \(round): PLANO. \(compared); minimo do plano \(minimum); recebido simulado \(received); "
                + "executa \(line(made, "Provedor") ?? "?"); taxa na revisao \(line(made, "Taxa do token") ?? "-")")
        } catch {
            let text = (error as? SendEngineError)?.errorDescription ?? String(describing: error)
            tally.errors[text, default: 0] += 1
            print("[ao vivo] \(name) \(round): sem plano. \(compared); erro: \(text)")
        }
    }

    static func run(_ name: String, attempts: Int, account: DerivedAccount, sell: Asset, buy: Asset, amount: (Int) -> BigUInt) async throws {
        var tally = Tally()
        for round in 1...attempts {
            let request = TradeRequest(walletID: UUID(), chain: try #require(sell.chain), account: account, sell: sell, buy: buy,
                                       amountIn: amount(round), slippageBasisPoints: 115, acceptsUnanchored: true)
            await attempt(name, round: round, request: request, owner: try EVMAddress(account.address.lowercased()), tally: &tally)
            try await Task.sleep(for: .seconds(2))
        }
        tally.report(name, attempts: attempts)
    }

    static var attempts: Int { Int(ProcessInfo.processInfo.environment["ESCALIBUR_TENTATIVAS"] ?? "8") ?? 8 }

    @Test("KISHU na Ethereum: compras de 15 USDC e vendas de 100 bilhoes, cotacao e plano com estado real")
    func kishu() async throws {
        try await Self.run("compra KISHU", attempts: Self.attempts, account: A.binance8(on: .ethereum), sell: try Self.usdc(.ethereum),
                           buy: Self.kishu) { BigUInt(15_000_000 + UInt64($0) * 1_013) }
        try await Self.run("venda KISHU", attempts: Self.attempts, account: Self.holderAccount(), sell: Self.kishu,
                           buy: try Self.usdc(.ethereum)) { BigUInt(100_000_000_000) * BigUInt(1_000_000_000) + BigUInt($0) * BigUInt(1_000_000_007) }
    }

    /// Detentor publico de BNBFROG na BNB, com BNB para a taxa: a chave saiu da transacao 0x60f5fc44...2bd7 (recuperada da
    /// assinatura).
    static func frogHolder() throws -> DerivedAccount {
        let address = try EVMAddress("0x3901d0c8e3e03502c42bff51fc2f8f43898c8d90")
        return DerivedAccount(chainID: Chain.bnb.id, path: A.path, address: address.checksummed,
                              publicKey: try #require([UInt8](hex: "027e5fdbf546b36291ec0bcc1aa65db6f44a05822a483b7c33805d2e4dd7edd610")), accountXPub: nil)
    }

    @Test("Fecho de 08/12/2026: KISHU na Ethereum (8 compras, 8 vendas) e BNBFROG na BNB (4 e 4), tolerancia padrao, com o aceite da regra de preco (so leitura e simulacao; nada e assinado)")
    func closeout() async throws {
        try await Self.run("fecho compra KISHU", attempts: 8, account: A.binance8(on: .ethereum), sell: try Self.usdc(.ethereum),
                           buy: Self.kishu) { BigUInt(15_000_000 + UInt64($0) * 1_013) }
        try await Self.run("fecho venda KISHU", attempts: 8, account: Self.holderAccount(), sell: Self.kishu,
                           buy: try Self.usdc(.ethereum)) { BigUInt(100_000_000_000) * BigUInt(1_000_000_000) + BigUInt($0) * BigUInt(1_000_000_007) }
        let frog = try #require(TokenRegistry.find(chainID: "bnb", contract: "0x64da67A12a46f1DDF337393e2dA12eD0A507Ad3D"))
        let usdt = try #require(TokenRegistry.assets(on: .bnb).first { $0.symbol == "USDT" })
        try await Self.run("fecho compra BNBFROG", attempts: 4, account: A.binance8(on: .bnb), sell: usdt, buy: frog) {
            BigUInt.power(of: 10, usdt.decimals) * BigUInt(15) + BigUInt($0) * BigUInt(1_000_000_007)
        }
        try await Self.run("fecho venda BNBFROG", attempts: 4, account: try Self.frogHolder(), sell: frog, buy: .native(.bnb)) {
            // 200 quintilhoes de BNBFROG (9 casas), perto de 10 dolares em 08/12/2026.
            BigUInt.power(of: 10, frog.decimals) * BigUInt(200_000_000_000) * BigUInt(1_000_000_000) + BigUInt($0) * BigUInt(1_000_000_007)
        }
    }

    @Test("Tempo do plano: token da lista (USDC por SHIB) e com taxa (USDC por KISHU), 4 de cada")
    func planTimes() async throws {
        let shib = try #require(TokenRegistry.assets(on: .ethereum).first { $0.symbol == "SHIB" })
        try await Self.run("tempo SHIB (lista)", attempts: 4, account: A.binance8(on: .ethereum), sell: try Self.usdc(.ethereum),
                           buy: shib) { BigUInt(15_000_000 + UInt64($0) * 1_021) }
        try await Self.run("tempo KISHU (taxa)", attempts: 4, account: A.binance8(on: .ethereum), sell: try Self.usdc(.ethereum),
                           buy: Self.kishu) { BigUInt(15_000_000 + UInt64($0) * 1_031) }
    }

    static let floki = token(.bnb, "0xfb5b838b6cfeedc2873ab27866079ac55363d37e", "FLOKI", 9, nil)
    static let mog = token(.ethereum, "0xaaee1a9723aadb7afa2810263653a34ba2c21c7a", "MOG", 18, nil)

    @Test("FLOKI na BNB (taxa na compra) e MOG na Ethereum (fora da lista, sem taxa: o controle)")
    func others() async throws {
        let usdt = try #require(TokenRegistry.assets(on: .bnb).first { $0.symbol == "USDT" })
        let count = max(1, Self.attempts / 2)
        try await Self.run("compra FLOKI na BNB", attempts: count, account: A.binance8(on: .bnb), sell: usdt, buy: Self.floki) {
            BigUInt(15) * BigUInt.power(of: 10, 18) + BigUInt($0) * BigUInt(1_000_003)
        }
        try await Self.run("venda FLOKI na BNB", attempts: count, account: A.binance8(on: .bnb), sell: Self.floki, buy: usdt) {
            BigUInt(300_000) * BigUInt(1_000_000_000) + BigUInt($0) * BigUInt(1_000_007)
        }
        try await Self.run("compra MOG (controle)", attempts: count, account: A.binance8(on: .ethereum), sell: try Self.usdc(.ethereum),
                           buy: Self.mog) { BigUInt(15_000_000 + UInt64($0) * 1_019) }
    }
}

@Suite("Sonda da taxa, ao vivo", .enabled(if: ProcessInfo.processInfo.environment["ESCALIBUR_REDE"] == "1"), .serialized)
struct TransferFeeProbeLiveTests {
    @Test("A sonda mede a taxa do KISHU (2%) em duas fontes")
    func kishu() async throws {
        let reader = TradeStateReader()
        let token = try EVMAddress("0xA2b4C0Af19cC16a6CfAcCe81F192B024d625817D")
        let router = try #require(EVMSellSimulation.router(on: .ethereum))
        let pairWord = try await reader.call(chain: .ethereum, to: router.factory, data: EVMSellSimulation.pairCall(router, token: token))
        let pair = try #require(EVMProxySlots.address(inWord: pairWord))
        let held = try ERC20.decodeUInt256(try await reader.call(chain: .ethereum, to: token, data: ERC20.balanceOf(owner: pair)))
        let amount = held / BigUInt(1_000)
        let hop = try EVMAddress("0x1111111111111111111111111111111111111112")
        let receiver = try EVMAddress("0x2222222222222222222222222222222222222223")
        let simulations = try await reader.simulate(chain: .ethereum, calls: TransferFeeProbe.feeCalls(token: token, pair: pair, amount: amount, hop: hop, receiver: receiver))
        for simulation in simulations {
            print("[ao vivo] sonda \(simulation.source): \(simulation.calls.map { $0.success ? "ok" : "falhou \($0.error ?? "")" }) -> \(String(describing: TransferFeeProbe.fees(simulation, amount: amount)))")
        }
        let reading = try await reader.transferFee(chain: .ethereum, token: token)
        print("[ao vivo] sonda: \(String(describing: reading))")
        #expect(reading == .measured(buyBps: 200, sellBps: 200))
    }
}

extension TransferFeeProbeLiveTests {
    @Test("Levantamento: a sonda em tokens fora da lista (so imprime)", arguments: [
        ("bnb", "0xc748673057861a797275cd8a068abb95a902e8de"), ("bnb", "0x7f792db54b0e580cdc755178443f0430cf799aca"),
        ("ethereum", "0x7f792db54b0e580cdc755178443f0430cf799aca"), ("ethereum", "0xaaee1a9723aadb7afa2810263653a34ba2c21c7a"),
        ("ethereum", "0xa35923162c49cf95e6bf26623385eb431ad920d3"), ("base", "0x58ecef26335af7b04a998105a6603b0dc475af33"),
        ("bnb", "0xfb5b838b6cfeedc2873ab27866079ac55363d37e"),
    ])
    func survey(chainID: String, contract: String) async throws {
        let chain = try #require(["bnb": Chain.bnb, "ethereum": .ethereum, "base": .base][chainID])
        let token = try EVMAddress(contract.lowercased())
        let listed = TokenRegistry.find(chainID: chain.id, contract: token.checksummed) != nil
        let reading = try? await TradeStateReader().transferFee(chain: chain, token: token)
        print("[ao vivo] levantamento \(chainID) \(contract): na lista \(listed), sonda \(String(describing: reading))")
    }
}

extension TransferFeeProbeLiveTests {
    @Test("Poderes dos contratos pedidos para a lista (so imprime): leitura do contrato do app e a sonda", arguments: [
        ("ethereum", "0xa2b4c0af19cc16a6cfacce81f192b024d625817d"), ("ethereum", "0x7f792db54b0e580cdc755178443f0430cf799aca"),
        ("bnb", "0x7f792db54b0e580cdc755178443f0430cf799aca"), ("polygon", "0x7f792db54b0e580cdc755178443f0430cf799aca"),
    ])
    func powers(chainID: String, contract: String) async throws {
        let chain = try #require(["bnb": Chain.bnb, "ethereum": .ethereum, "polygon": .polygon][chainID])
        let risk = try? await TokenInspector().contractRisk(chain: chain, kind: .token(contract: contract))
        let reading = try? await TradeStateReader().transferFee(chain: chain, token: try EVMAddress(contract))
        print("[ao vivo] poderes \(chainID) \(contract): veredito \(String(describing: risk?.verdict)), achados "
            + "\(risk?.items.map { "\($0.finding)" } ?? []), sonda \(String(describing: reading))")
    }
}

extension FeeOnTransferLiveTests {
    @Test("Diagnostico: a rodada do KISHU da lista, falha por provedor (so imprime)")
    func roundFailures() async throws {
        let request = TradeRequest(walletID: UUID(), chain: .ethereum, account: A.binance8(on: .ethereum), sell: try Self.usdc(.ethereum),
                                   buy: Self.kishu, amountIn: BigUInt(15_000_000), slippageBasisPoints: 115, acceptsUnanchored: true)
        let engine = try #require(EVMTradeEngine(chain: .ethereum))
        var context = try EVMTradeContext(request, chain: .ethereum)
        let market = try await EVMTradeMarket.read(context, services: engine.services)
        context.applying(try await engine.transferFee(context, fresh: true))
        let set = await engine.services.aggregator.quote(context.quoteIntent, market: market.reference, costs: market.costs, providers: nil)
        print("[ao vivo] diag oraculo \(String(describing: market.reference.oracleOut)) taxa \(String(describing: context.intent.transferFee))")
        print("[ao vivo] diag validas \(set.ranked.map { "\($0.quote.provider) \($0.quote.expectedOut)" })")
        print("[ao vivo] diag falhas \(set.failures.map { "\($0.key): \($0.value)" })")
    }
}

extension TransferFeeProbeLiveTests {
    /// M1 (revisao final de 08/12/2026): todo token ERC-20 da lista que nao e stablecoin nem embrulhado canonico passa pela
    /// sonda; o que medir taxa e nao estiver em `TokenRegistry.transferFeeContracts` e acusado.
    @Test("Varredura: nenhum token da lista com taxa medida fora de transferFeeContracts")
    func registrySweep() async throws {
        var untagged: [String] = []
        for token in TokenRegistry.tokens where !token.isStablecoin {
            // O embrulhado canonico da rede a sonda ja pula (`transferFee` devolve nil para ele).
            guard case .token(let contract) = token.kind, contract.hasPrefix("0x"),
                  let chain = TradeEngines.chains.first(where: { $0.id == token.chainID }), chain.family == .evm,
                  let address = try? EVMAddress(contract.lowercased()) else { continue }
            let reading = try? await TradeStateReader().transferFee(chain: chain, token: address)
            guard case .measured(let buy, let sell)? = reading, max(buy, sell) > 0 else { continue }
            print("[ao vivo] varredura \(token.chainID) \(token.symbol): compra \(buy) bps, venda \(sell) bps, marcado "
                + "\(TokenRegistry.chargesTransferFee(chainID: token.chainID, contract: contract))")
            if !TokenRegistry.chargesTransferFee(chainID: token.chainID, contract: contract) { untagged.append("\(token.chainID) \(token.symbol)") }
        }
        #expect(untagged.isEmpty, "\(untagged)")
    }
}

/// Volt Inu na lista (pedido do dono, 08/12/2026), ao vivo: compra e venda nas tres redes listadas, 4 de cada, valor pequeno.
/// **So leitura e simulacao: nada e assinado nem transmitido.** Compra: a "Binance 8". Venda: detentores publicos de VOLT
/// (sem codigo, com a moeda da rede para a taxa), cuja chave publica foi recuperada da assinatura de uma transacao deles em
/// 08/12/2026. Nenhum e do dono. Imprime o impacto no preco, a distancia do oraculo e o resultado do plano.
@Suite("Volt Inu na lista, ao vivo", .enabled(if: ProcessInfo.processInfo.environment["ESCALIBUR_REDE"] == "1"), .serialized)
struct VoltInuLiveTests {
    typealias A = EVMTestAccounts
    static let contract = "0x7f792db54B0e580Cdc755178443f0430Cf799aCa"

    /// Detentores publicos: a transacao de onde a chave saiu, em cada rede.
    /// Ethereum 0x9a265212...9324, BNB 0x454d794c...85ca, Polygon 0x11d35322...875e.
    static let holders: [String: (address: String, key: String)] = [
        "ethereum": ("0xf0c9edf6d5c1844bcf18fa2d5190001fae316445", "03b6dd8fe21942ec44efe8da0e4ced1d6a7520630f4daeec7ea06594a6d87afeb3"),
        "bnb": ("0xdd25752c961558ab0d6c2aaa0cfc9c677aea02af", "02f75013554d9615431eb077c0ac0bd12868822f6241523c9c46ab9062481c4605"),
        "polygon": ("0xe454af356231e2daf00bb2baa31b48e08269fa18", "035935869aa21e8f20ca4673dc3179ee5176cc75a4848d7514e3ae4b40461c6306"),
    ]

    static func holder(_ chain: Chain) throws -> DerivedAccount {
        let entry = try #require(holders[chain.id])
        let address = try EVMAddress(entry.address)
        return DerivedAccount(chainID: chain.id, path: A.path, address: address.checksummed, publicKey: try #require([UInt8](hex: entry.key)),
                              accountXPub: nil)
    }

    static func stable(_ chain: Chain) throws -> Asset {
        try #require(TokenRegistry.assets(on: chain).first { $0.symbol == (chain == .bnb ? "USDT" : "USDC") })
    }

    static func describe(_ quote: TradeQuote, market: BigUInt?) -> String {
        let distance = market.map { oracle -> String in
            guard !oracle.isZero else { return "-" }
            let expected = quote.expectedOut
            let gap = expected > oracle ? expected - oracle : oracle - expected
            return String(format: "%.2f%%", Double((gap * BigUInt(10_000) / oracle).uint64 ?? 0) / 100) + (expected > oracle ? " acima" : " abaixo")
        } ?? "sem oraculo"
        return "impacto \(quote.priceImpactPercent.map { String(format: "%.2f%%", $0) } ?? "-"), esperado \(quote.expectedOut), "
            + "garantido \(quote.minimumOut), taxa do token \(quote.transferFee.map { "\($0.maxBps) bps" } ?? "nenhuma"), "
            + "pernas \(quote.legs.map(\.provider)), distancia do oraculo \(distance)"
    }

    static func round(_ name: String, chain: Chain, account: DerivedAccount, sell: Asset, buy: Asset, amount: BigUInt) async -> Bool {
        guard let engine = EVMTradeEngine(chain: chain) else { return false }
        let request = TradeRequest(walletID: UUID(), chain: chain, account: account, sell: sell, buy: buy, amountIn: amount,
                                   slippageBasisPoints: 115, acceptsUnanchored: true)
        var oracle: BigUInt?
        if let context = try? EVMTradeContext(request, chain: chain), let market = try? await EVMTradeMarket.read(context, services: engine.services) {
            oracle = market.reference.oracleOut
        }
        do {
            let quote = try await engine.quote(request)
            do {
                let plan = try await engine.plan(request, quote: quote)
                print("[ao vivo] VOLT \(name): PLANO. \(describe(quote, market: oracle)); minimo do plano \(plan.review.incomingMinimum?.amount ?? 0)")
                return true
            } catch {
                print("[ao vivo] VOLT \(name): cotou, sem plano. \(describe(quote, market: oracle)); erro: \((error as? SendEngineError)?.errorDescription ?? "\(error)")")
                return false
            }
        } catch {
            print("[ao vivo] VOLT \(name): sem cotacao, oraculo \(String(describing: oracle)); erro: \((error as? SendEngineError)?.errorDescription ?? "\(error)")")
            return false
        }
    }

    @Test("Compra e venda de VOLT na Ethereum, na BNB e na Polygon, 4 de cada (so imprime o resultado; nada e assinado)",
          arguments: ["ethereum", "bnb", "polygon"])
    func buyAndSell(chainID: String) async throws {
        let chain = try #require(Chain.find(chainID))
        let volt = try #require(TokenRegistry.find(chainID: chain.id, contract: Self.contract))
        let stable = try Self.stable(chain)
        let unit = BigUInt.power(of: 10, stable.decimals)
        var bought = 0, sold = 0
        for attempt in 1...4 {
            // Compra de 10 dolares (com um troco para a cotacao nao vir do cache); na Polygon, a "Binance 8" nao tem POL para a
            // taxa: a compra e com 10 POL do detentor publico. Venda de 40 milhoes de VOLT (~1 dolar), para a moeda nativa (a
            // Velora recusa vender 400 milhoes pelo impacto estimado; a KyberSwap roteia os 40 milhoes nas tres redes).
            let (buyer, paying, paid): (DerivedAccount, Asset, BigUInt) = chain == .polygon
                ? (try Self.holder(chain), .native(chain), BigUInt(10) * BigUInt.power(of: 10, 18) + BigUInt(UInt64(attempt) * 1_003))
                : (A.binance8(on: chain), stable, unit * BigUInt(10) + BigUInt(UInt64(attempt) * 1_003))
            if await Self.round("compra \(chainID) \(attempt)", chain: chain, account: buyer, sell: paying, buy: volt, amount: paid) { bought += 1 }
            if await Self.round("venda \(chainID) \(attempt)", chain: chain, account: try Self.holder(chain), sell: volt, buy: .native(chain),
                                amount: BigUInt(40_000_000) * BigUInt(1_000_000_000) + BigUInt(UInt64(attempt) * 1_000_007)) { sold += 1 }
            try await Task.sleep(for: .seconds(5))
        }
        print("[ao vivo] VOLT \(chainID): compra \(bought) de 4, venda \(sold) de 4")
    }

    @Test("Diagnostico: a venda de VOLT por rede, falha por provedor (so imprime)", arguments: ["ethereum", "bnb", "polygon"])
    func sellDiagnostic(chainID: String) async throws {
        let chain = try #require(Chain.find(chainID))
        let volt = try #require(TokenRegistry.find(chainID: chain.id, contract: Self.contract))
        for buy in [Asset.native(chain), try Self.stable(chain)] {
            let request = TradeRequest(walletID: UUID(), chain: chain, account: try Self.holder(chain), sell: volt, buy: buy,
                                       amountIn: BigUInt(40_000_000) * BigUInt(1_000_000_000), slippageBasisPoints: 115, acceptsUnanchored: true)
            let engine = try #require(EVMTradeEngine(chain: chain))
            var context = try EVMTradeContext(request, chain: chain)
            let market = try await EVMTradeMarket.read(context, services: engine.services)
            context.applying(try? await engine.transferFee(context, fresh: true))
            let set = await engine.services.aggregator.quote(context.quoteIntent, market: market.reference, costs: market.costs, providers: nil)
            print("[ao vivo] diag venda VOLT \(chainID) por \(buy.symbol): oraculo \(String(describing: market.reference.oracleOut)); validas "
                + "\(set.ranked.map { "\($0.quote.provider) \($0.quote.expectedOut)" }); falhas \(set.failures.map { "\($0.key): \($0.value)" })")
        }
    }

    @Test("Distancia do oraculo hoje (item E): KISHU, VOLT nas tres redes e BNBFROG, compra de 15 dolares (so imprime)",
          arguments: [("ethereum", "0xA2b4C0Af19cC16a6CfAcCe81F192B024d625817D"), ("ethereum", "0x7f792db54B0e580Cdc755178443f0430Cf799aCa"),
                      ("bnb", "0x7f792db54B0e580Cdc755178443f0430Cf799aCa"), ("polygon", "0x7f792db54B0e580Cdc755178443f0430Cf799aCa"),
                      ("bnb", "0x64da67A12a46f1DDF337393e2dA12eD0A507Ad3D"), ("ethereum", "0x95aD61b0a150d79219dCF64E1E6Cc01f0B64C4cE"),
                      ("ethereum", "0x6982508145454Ce325dDbE47a25d4ec3d2311933")])
    func oracleDistance(chainID: String, contract: String) async throws {
        let chain = try #require(Chain.find(chainID))
        let token = try #require(TokenRegistry.find(chainID: chain.id, contract: contract))
        let stable = try Self.stable(chain)
        let request = TradeRequest(walletID: UUID(), chain: chain, account: A.binance8(on: chain), sell: stable, buy: token,
                                   amountIn: BigUInt.power(of: 10, stable.decimals) * BigUInt(15), slippageBasisPoints: 115, acceptsUnanchored: true)
        let engine = try #require(EVMTradeEngine(chain: chain))
        var context = try EVMTradeContext(request, chain: chain)
        let market = try await EVMTradeMarket.read(context, services: engine.services)
        context.applying(try? await engine.transferFee(context, fresh: true))
        let set = await engine.services.aggregator.quote(context.quoteIntent, market: market.reference, costs: market.costs, providers: nil)
        let oracle = market.reference.oracleOut ?? 0
        let lines = set.ranked.map { candidate -> String in
            let out = candidate.quote.expectedOut
            let gap = oracle.isZero ? 0 : Int((((out > oracle ? out - oracle : oracle - out) * BigUInt(10_000)) / oracle).uint64 ?? 0)
            return "\(candidate.quote.provider) \(out) (\(Double(gap) / 100)% \(out > oracle ? "acima" : "abaixo"))"
        }
        let refused = set.failures.filter { if case .refused = $0.value { return true } else { return false } }.map { "\($0.key): \($0.value)" }
        print("[ao vivo] oraculo \(chainID) \(token.symbol): oraculo \(oracle), taxa \(String(describing: context.intent.transferFee)); validas \(lines); recusadas \(refused)")
        let blocked: Bool
        do {
            _ = try await engine.quote(request)
            blocked = false
        } catch {
            let text = (error as? SendEngineError)?.errorDescription ?? "\(error)"
            blocked = text.contains("longe demais do preço médio")
            print("[ao vivo] oraculo \(chainID) \(token.symbol): sem cotacao: \(text)")
        }
        print("[ao vivo] oraculo \(chainID) \(token.symbol): bloqueado pela regra dos 5%: \(blocked)")
    }
}
