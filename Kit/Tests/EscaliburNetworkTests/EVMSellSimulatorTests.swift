@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// A busca da simulacao de compra e venda contra respostas sinteticas de dois provedores
/// com `eth_simulateV1`, no formato que os RPCs reais deram em 24/11/2026: a sonda por
/// `eth_call` no bloco fixado (a rede real), a sonda no bloco simulado ecoando o
/// `blockOverrides` mandado, os blocos do salto explicitos e vazios. Sem rede.
@Suite("Simulacao de compra e venda: dois provedores, rede real, rotas, sorteio")
struct EVMSellSimulatorTests {
    static let token = try! EVMAddress("0x7171717171717171717171717171717171717171")
    static let pair = try! EVMAddress("0x7272727272727272727272727272727272727272")
    static let miner = try! EVMAddress("0x7474747474747474747474747474747474747474")
    static let router = EVMSellSimulation.routers[1]!
    static let pin: UInt64 = 1_000
    static let baseFee = BigUInt(400_000_000)
    static let gasLimit = BigUInt(36_000_000)
    static let mix = [UInt8](repeating: 0x11, count: 32)

    static func raw(_ value: BigUInt) -> String { Hex.encode(value.bigEndianBytes(padTo: 32)!) }
    static func word(_ value: BigUInt) -> String { "0x" + raw(value) }
    static func word(_ address: EVMAddress) -> String { word(BigUInt(bigEndian: address.bytes)) }
    static func amounts(_ last: BigUInt) -> String { "0x" + [BigUInt(32), 2, 1, last].map(raw).joined() }

    /// Uma rede de mentira e o token nela.
    struct Market {
        var hasPair = true
        var wrappedReserve = BigUInt(10) * BigUInt.power(of: 10, 18)
        var buyTax = 0
        var sellTax = 0
        var buyReverts = false
        var balanceBroken = false
        var sellReverts = false
        /// Vende so ate 10% do comprado.
        var sellRevertsAboveTenth = false
        var directTransferReverts = false
        /// O `transfer` passa e nada chega ao par.
        var directTransferEaten = false
        var directSwapReverts = false
        var forwarderReverts = false
        var forwarderTax = 0
        var simulationMissing = false
        /// A sonda no bloco simulado ve base fee zero.
        var ignoresHeader = false
        /// A sonda no bloco simulado ve outro chainid que a rede real.
        var wrongChainInSimulation = false
        var split = false
        /// Erro do provedor (codigo JSON-RPC) na rodada da compra, sozinha.
        var buyRoundError: Int?
        /// Falha de transporte na rodada da compra, sozinha.
        var buyRoundFailure: HTTPClient.Failure?
        /// Erro do provedor (codigo JSON-RPC) ou falha de transporte na rodada da venda pelo router (a venda inteira).
        var saleRoundError: Int?
        var saleRoundFailure: HTTPClient.Failure?
        /// A cotacao da volta reverte na rodada da venda: o token mexeu no par no `approve`.
        var saleQuoteBroken = false
        /// Erro do provedor na rodada da venda pequena (10%, no salto maximo).
        var lateRoundError: Int?
        /// Erro do provedor nas rodadas das rotas sem o router.
        var routeRoundError: Int?
        /// So este provedor da o erro (ou a falha) da rodada da venda; nil: todos.
        var saleRoundErrorHost: String?
        var saleRoundFailureHost: String?
        /// So este provedor da o erro das rodadas das rotas; nil: todos.
        var routeRoundErrorHost: String?
        /// A cotacao da volta despenca (po) na rodada da venda: o par mexido entre a compra e a venda.
        var saleQuoteDust = false
        /// A venda pelo router exige `gasleft()` acima disto (`require(gasleft() > x)`): reverte com o `gas` pedido igual ou
        /// menor. Sem o campo `gas`, o provedor da 50 milhoes e ela passa (o que a simulacao fazia antes).
        var saleGasFloor: UInt64?
        /// O mesmo na entrega e no `swap` das rotas sem o router (`transfer`, `transferFrom`, `swap` no par).
        var routeGasFloor: UInt64?
    }

    /// A quantidade da venda pelo router, se o pedido e uma rodada dela: a primeira chamada do ultimo bloco e a venda.
    static func routerSaleAmount(_ body: StrictJSON?) -> BigUInt? {
        guard FixtureTransport.method(body) == "eth_simulateV1", case .object(let payload)? = FixtureTransport.params(body).first,
              case .array(let blocks)? = payload["blockStateCalls"], case .object(let last)? = blocks.last,
              case .array(let calls)? = last["calls"], calls.count == 3, case .object(let first) = calls[0],
              let data = string(first["data"]), data.hasPrefix("0x5c11d795")
        else { return nil }
        return BigUInt(hex: String(data.dropFirst(10).prefix(64)))
    }

    /// A rodada da venda pequena (10% do comprado, sem taxa de compra), depois de a venda inteira reverter.
    static func isSmallSale(_ body: StrictJSON?) -> Bool {
        guard let amount = routerSaleAmount(body) else { return false }
        return amount * BigUInt(10) <= expected
    }

    static let tokenReserve = BigUInt.power(of: 10, 24)
    static let expected = BigUInt(1_000_000_000), back = BigUInt(400_000_000)

    static func call(_ success: Bool, _ data: String = "0x") -> String {
        "{\"status\":\"\(success ? "0x1" : "0x0")\",\"returnData\":\"\(data)\",\"gasUsed\":\"0x5208\",\"logs\":[]}"
    }

    /// A sonda: oito palavras.
    static func probeData(gasPrice: BigUInt = 1, baseFee: BigUInt, randao: BigUInt, time: BigUInt, number: BigUInt, coinbase: BigUInt, chainID: BigUInt = 1) -> String {
        "0x" + [baseFee, randao, time, number, coinbase, gasLimit, chainID, gasPrice].map(raw).joined()
    }

    static func string(_ json: StrictJSON?) -> String? { if case .string(let text)? = json { return text } else { return nil } }

    static func rules(_ market: Market) throws -> FixtureTransport.Rule {
        let chainID = try ReaderFixtures.data("evm", "eth_chainId-ethereum")
        return { request, body in
            let params = FixtureTransport.params(body)
            switch FixtureTransport.method(body) {
            case "eth_chainId": return chainID
            case "eth_getBlockByNumber":
                guard let number = string(params.first) else { return nil }
                return rpcResult("""
                {"number":"\(number)","timestamp":"0x6553f100","baseFeePerGas":"\(baseFee.hexString)","mixHash":"0x\(Hex.encode(mix))",
                 "difficulty":"0x0","miner":"\(miner.checksummed)","gasLimit":"\(gasLimit.hexString)",
                 "parentBeaconBlockRoot":"0x\(String(repeating: "be", count: 32))"}
                """)
            case "eth_feeHistory":
                return rpcResult("{\"oldestBlock\":\"0x3de\",\"reward\":[[\"0x64\",\"0x12c\"],[\"0x64\",\"0x12c\"],[\"0x64\",\"0x12c\"]],\"baseFeePerGas\":[\"0x1\"]}")
            case "eth_call":
                guard case .object(let call)? = params.first, let to = string(call["to"]), let data = string(call["data"]) else { return nil }
                if params.count == 3 {
                    // A sonda na rede real.
                    return rpcResult("\"\(probeData(baseFee: baseFee, randao: BigUInt(bigEndian: mix), time: 1, number: BigUInt(pin), coinbase: BigUInt(bigEndian: miner.bytes)))\"")
                }
                if to.lowercased() == router.factory.checksummed.lowercased() {
                    return rpcResult("\"\(market.hasPair ? word(pair) : word(BigUInt()))\"")
                }
                if to.lowercased() == pair.checksummed.lowercased() {
                    if data.hasPrefix("0x0902f1ac") { return rpcResult("\"0x\(raw(market.wrappedReserve))\(raw(tokenReserve))\(raw(BigUInt()))\"") }
                    return rpcResult("\"\(word(router.wrappedNative))\"")
                }
                return nil
            case "eth_simulateV1":
                if market.simulationMissing { return rpcError(code: -32601, message: "the method eth_simulateV1 does not exist") }
                guard case .object(let payload)? = params.first, case .array(let blocks)? = payload["blockStateCalls"] else { return nil }
                var received = expected * BigUInt(10_000 - market.buyTax) / BigUInt(10_000)
                if market.split, request.url.host == "s2.test" { received = received + 1 }
                // Que rodada e esta, pelo ultimo bloco: so a compra, a venda pelo router (inteira ou a pequena) ou uma rota.
                let saleAmount = routerSaleAmount(body)
                let routerSale = saleAmount != nil
                let smallSale = saleAmount.map { $0 * BigUInt(10) <= received } ?? false
                let host = request.url.host
                let gasError = "block gas limit reached"
                if blocks.count == 1, let code = market.buyRoundError { return rpcError(code: code, message: gasError) }
                if blocks.count == 1, let failure = market.buyRoundFailure { throw failure }
                if routerSale, !smallSale {
                    if let code = market.saleRoundError, market.saleRoundErrorHost == nil || market.saleRoundErrorHost == host {
                        return rpcError(code: code, message: gasError)
                    }
                    if let failure = market.saleRoundFailure, market.saleRoundFailureHost == nil || market.saleRoundFailureHost == host { throw failure }
                }
                if smallSale, let code = market.lateRoundError { return rpcError(code: code, message: gasError) }
                if blocks.count > 1, !routerSale, let code = market.routeRoundError, market.routeRoundErrorHost == nil || market.routeRoundErrorHost == host {
                    return rpcError(code: code, message: gasError)
                }
                var answers: [String] = []
                for (index, block) in blocks.enumerated() {
                    guard case .object(let fields) = block, case .object(let o)? = fields["blockOverrides"], case .array(let calls)? = fields["calls"],
                          let number = string(o["number"])
                    else { return nil }
                    if calls.isEmpty {
                        answers.append("{\"number\":\"\(number)\",\"calls\":[]}")
                        continue
                    }
                    func value(_ key: String) -> BigUInt { string(o[key]).flatMap { BigUInt(hex: $0) } ?? BigUInt() }
                    var paid = BigUInt(1)
                    if case .object(let probeCall)? = calls.first, let fee = string(probeCall["maxFeePerGas"]).flatMap({ BigUInt(hex: $0) }),
                       let tip = string(probeCall["maxPriorityFeePerGas"]).flatMap({ BigUInt(hex: $0) }) {
                        paid = min(fee, value("baseFeePerGas") + tip)
                    }
                    let probe = call(true, probeData(gasPrice: paid,
                        baseFee: market.ignoresHeader ? BigUInt() : value("baseFeePerGas"), randao: value("prevRandao"), time: value("time"),
                        number: value("number"), coinbase: string(o["feeRecipient"]).flatMap { try? EVMAddress($0) }.map { BigUInt(bigEndian: $0.bytes) } ?? BigUInt(),
                        chainID: market.wrongChainInSimulation ? 2 : 1
                    ))
                    func data(_ i: Int) -> String {
                        guard case .object(let c) = calls[i], let text = string(c["data"]) else { return "" }
                        return text
                    }
                    /// A chamada `i` passa no `require(gasleft() > floor)`: o `gas` pedido, ou 50 milhoes sem o campo.
                    func gasPasses(_ i: Int, _ floor: UInt64?) -> Bool {
                        guard let floor else { return true }
                        guard case .object(let c) = calls[i] else { return false }
                        let gas = string(c["gas"]).flatMap { BigUInt(hex: $0) } ?? BigUInt(50_000_000)
                        return gas > BigUInt(floor)
                    }
                    var results: [String]
                    if index == 0 {
                        results = [probe, call(true, amounts(expected)), call(!market.buyReverts), market.balanceBroken ? call(false) : call(true, word(received))]
                    } else if calls.count == 3, data(1).hasPrefix("0xd06ca61f") {
                        // O ultimo bloco do salto, antes da venda pelo router: aprovar, cotar a volta, o saldo do embrulhado.
                        let quote = market.saleQuoteDust ? amounts(BigUInt(999_999)) : amounts(back)
                        results = [call(true, word(BigUInt(1))), market.saleQuoteBroken ? call(false) : call(true, quote), call(true, word(BigUInt()))]
                    } else if calls.count == 3, data(0).hasPrefix("0x5c11d795") {
                        // A venda pelo router, primeira do bloco; a sonda e o saldo depois.
                        let amount = BigUInt(hex: String(data(0).dropFirst(10).prefix(64))) ?? BigUInt()
                        let reverts = market.sellReverts || (market.sellRevertsAboveTenth && amount * BigUInt(10) > received)
                            || !gasPasses(0, market.saleGasFloor)
                        let got = back * BigUInt(10_000 - market.sellTax) / BigUInt(10_000)
                        results = [call(!reverts), probe, call(true, word(reverts ? BigUInt() : got))]
                    } else if calls.count == 4 {
                        let sent = BigUInt(hex: String(data(1).suffix(64))) ?? BigUInt()
                        let arrived = market.directTransferEaten ? BigUInt() : sent
                        results = [probe, call(!market.directTransferReverts && gasPasses(1, market.routeGasFloor)), call(true, word(tokenReserve + arrived)),
                                   call(true, "0x\(raw(market.wrappedReserve))\(raw(tokenReserve))\(raw(BigUInt()))")]
                    } else if calls.count == 5, data(1).hasPrefix("0xa9059cbb") {
                        // O swap entrega o amount0Out pedido (o embrulhado e o token0).
                        let out = BigUInt(hex: String(data(3).dropFirst(10).prefix(64))) ?? BigUInt()
                        results = [probe, call(gasPasses(1, market.routeGasFloor)), call(true, word(BigUInt())),
                                   call(!market.directSwapReverts && gasPasses(3, market.routeGasFloor)),
                                   call(true, word(market.directSwapReverts ? BigUInt() : out))]
                    } else if calls.count == 5 {
                        let sent = BigUInt(hex: String(data(2).suffix(64))) ?? BigUInt()
                        let arrived = sent * BigUInt(10_000 - market.forwarderTax) / BigUInt(10_000)
                        results = [probe, call(true), call(!market.forwarderReverts && gasPasses(2, market.routeGasFloor)), call(true, word(tokenReserve + arrived)),
                                   call(true, "0x\(raw(market.wrappedReserve))\(raw(tokenReserve))\(raw(BigUInt()))")]
                    } else {
                        let out = BigUInt(hex: String(data(4).dropFirst(10).prefix(64))) ?? BigUInt()
                        let routed = gasPasses(2, market.routeGasFloor) && gasPasses(4, market.routeGasFloor)
                        results = [probe, call(true), call(gasPasses(2, market.routeGasFloor)), call(true, word(BigUInt())), call(gasPasses(4, market.routeGasFloor)),
                                   call(true, word(routed ? out : BigUInt()))]
                    }
                    answers.append("{\"number\":\"\(number)\",\"calls\":[\(results.joined(separator: ","))]}")
                }
                return rpcResult("[\(answers.joined(separator: ","))]")
            default:
                return nil
            }
        }
    }

    /// Pausas curtas na nova tentativa da rodada (as do app somam 5 s).
    static func simulator(_ transport: ReaderTransport, providers: [String] = ["s1", "s2"]) -> EVMSellSimulator {
        let evm = EVMReader(transport: transport, rpc: [:], history: [:], privateRelays: [])
        return EVMSellSimulator(transport: transport, evm: evm, providers: ["ethereum": providers.map { testProviders($0)[0] }],
                                retryPauses: [.milliseconds(1), .milliseconds(1), .milliseconds(1)])
    }

    static func run(_ market: Market) async throws -> (EVMSellOutcome, FixtureTransport) {
        let transport = FixtureTransport([try rules(market)])
        return (try await simulator(transport).simulate(chain: .ethereum, token: token, pin: pin), transport)
    }

    static func test(_ outcome: EVMSellOutcome) -> EVMSaleTest? {
        if case .sold(let test) = outcome { return test }
        return nil
    }

    @Test("Vendeu com 0%, 12% e 60%; taxa de compra; os dados do teste vao para a tela")
    func sold() async throws {
        let clean = try #require(Self.test(try await Self.run(Market()).0))
        #expect(clean.buyTaxBps == 0 && clean.sellTaxBps == 0 && clean.direct == .passed && clean.forwarder == .passed && !clean.recognizable)
        let reserve = Market().wrappedReserve
        #expect(clean.block == Self.pin && clean.testedValue >= reserve / BigUInt(1000) && clean.testedValue <= reserve / BigUInt(100))
        #expect((500_001...998_999).contains(clean.soldPerMillion) && clean.soldPerMillion % 1_000 != 0)
        #expect((20 * 12...200 * 12).contains(clean.secondsBetween))
        let twelve = try #require(Self.test(try await Self.run(Market(buyTax: 1_200, sellTax: 1_200)).0))
        #expect(twelve.buyTaxBps == 1_200 && twelve.routerSellTaxBps == 1_200)
        let sixty = try #require(Self.test(try await Self.run(Market(sellTax: 6_000)).0))
        #expect(sixty.sellTaxBps == 6_000 && sixty.roundTripBps == 6_000)
    }

    @Test("Compra e venda que revertem; venda limitada no teste; token que nao le saldo")
    func reverts() async throws {
        #expect(try await Self.run(Market(buyReverts: true)).0 == .buyReverted)
        #expect(try await Self.run(Market(sellReverts: true)).0 == .sellReverted)
        guard case .sellLimitedInTest(let limited) = try await Self.run(Market(sellRevertsAboveTenth: true)).0 else { Issue.record("limitada"); return }
        #expect(limited.sellTaxBps == 0 && limited.soldPerMillion == 100_000)
        // Limite de venda com 60% de taxa: continua alto. Com 0%: cautela.
        guard case .sellLimitedInTest(let taxed) = try await Self.run(Market(sellTax: 6_000, sellRevertsAboveTenth: true)).0 else { Issue.record("limitada"); return }
        let code = EVMBytecodeScan.scan([0x00])
        #expect(ContractRisk.assess(evm: EVMContractEvidence(code: code, sale: .sellLimitedInTest(taxed)), subject: .token(listed: false)).verdict == .high)
        #expect(ContractRisk.assess(evm: EVMContractEvidence(code: code, sale: .sellLimitedInTest(limited)), subject: .token(listed: false)).verdict == .caution)
        #expect(try await Self.run(Market(balanceBroken: true)).0 == .tokenReadBroken)
    }

    static func risk(_ sale: EVMSellOutcome, listed: Bool = false) -> ContractRisk {
        ContractRisk(findings: ContractRisk.saleFindings(sale, listed: listed), subject: .token(listed: listed), sale: sale)
    }

    /// Achado A1 (01/12/2026): o token que quebra a rodada da venda depois da compra trocava "Risco alto" por "Atencao".
    @Test("Rodada da venda quebrada pelo token (-38015, -38013, resposta grande demais, venda fora do formato, volta em po) e venda barrada, alto")
    func saleRoundBroke() async throws {
        for market in [Market(saleRoundError: -38015), Market(saleRoundError: -38013), Market(saleRoundFailure: .tooLarge),
                       Market(saleQuoteBroken: true), Market(saleQuoteDust: true)] {
            let outcome = try await Self.run(market).0
            #expect(outcome == .unavailable(.saleRoundBroke), "\(market)")
            let risk = Self.risk(outcome)
            #expect(risk.verdict == .high && risk.items == [ContractRisk.Item(finding: .sellReverted, level: .high)], "\(market)")
            #expect(risk.items == Self.risk(.sellReverted).items)
            // Na lista, o mesmo peso da venda que reverte: cautela.
            #expect(Self.risk(outcome, listed: true).items == [ContractRisk.Item(finding: .sellReverted, level: .caution)])
            // O cartao: Risco alto, com o bloqueio e a recusa da compra (sem aceite: a venda barrada nao se compra, pedido do
            // dono em 08/12/2026), a frase da venda barrada, sem painel nem "nao testada".
            let card = ContractReading.card(risk, chain: .ethereum, listed: false)
            #expect(card.title == "Risco alto" && card.tone == .high && card.blocksAdding && card.gate != nil && card.riskConsent == nil
                && card.refusesTrade != nil)
            #expect(card.lines.map(\.text) == ["A venda foi barrada no teste."])
            #expect(card.saleTest == nil && card.message == nil)
        }
        #expect(!ContractReading.hidesSaleTestPanel(.saleRoundBroke))
        // A venda pequena (depois da inteira reverter) que falha por qualquer motivo, fora o cancelamento: venda barrada.
        for code in [-38015, -38013, -32000, -32603, -38026, -32601] {
            #expect(try await Self.run(Market(sellReverts: true, lateRoundError: code)).0 == .sellReverted, "\(code)")
        }
        // Rodada de uma rota sem o router quebrada pelo token: a rota fica barrada (alto), nao "nao conferida".
        for code in [-38015, -38013] {
            let routes = try #require(Self.test(try await Self.run(Market(routeRoundError: code)).0))
            #expect(routes.direct == .reverted && routes.forwarder == .reverted, "\(code)")
            #expect(Self.risk(.sold(routes)).items.first == ContractRisk.Item(finding: .sellOnlyThroughRouter, level: .high))
        }
        // Erro de rede na rota: "nao conferida", como antes.
        let untested = try #require(Self.test(try await Self.run(Market(routeRoundError: -32000)).0))
        #expect(untested.direct == .notChecked && untested.forwarder == .notChecked)
        // A volta em po so pesa com taxa de compra baixa; com 50% ou mais, a taxa de compra decide (alto), como antes.
        let taxed = try #require(Self.test(try await Self.run(Market(buyTax: 6_000, saleQuoteDust: true)).0))
        #expect(taxed.buyTaxBps == 6_000 && taxed.routerSellTaxBps == nil)
    }

    /// Segunda revisao (02/12/2026): o erro de um so provedor virava `notEnoughProviders` e "venda nao testada". Na queima de
    /// gas, o publicnode da -38015 (ou -38013) e o drpc HTTP 500 ("Temporary internal error").
    @Test("Rodada depois da compra: o erro que quebra a venda de um so provedor decide, com o outro respondendo ou em 500")
    func oneProviderBreaksSale() async throws {
        for market in [Market(saleRoundError: -38015, saleRoundErrorHost: "s1.test"),
                       Market(saleRoundError: -38013, saleRoundErrorHost: "s2.test"),
                       Market(saleRoundError: -38015, saleRoundFailure: .status(500), saleRoundErrorHost: "s1.test", saleRoundFailureHost: "s2.test"),
                       Market(saleRoundFailure: .tooLarge, saleRoundFailureHost: "s1.test")] {
            #expect(try await Self.run(market).0 == .unavailable(.saleRoundBroke), "\(market)")
        }
        // So o 500, ou um codigo que a rede tambem da: Atencao, como antes.
        #expect(try await Self.run(Market(saleRoundFailure: .status(500))).0 == .unavailable(.readFailed))
        #expect(try await Self.run(Market(saleRoundFailure: .status(500), saleRoundFailureHost: "s1.test")).0 == .unavailable(.readFailed))
        #expect(try await Self.run(Market(saleRoundError: -32000, saleRoundErrorHost: "s1.test")).0 == .unavailable(.readFailed))
        // Rota: um provedor com -38015 basta para a rota ficar barrada.
        let routes = try #require(Self.test(try await Self.run(Market(routeRoundError: -38015, routeRoundErrorHost: "s2.test")).0))
        #expect(routes.direct == .reverted && routes.forwarder == .reverted)
        // Antes da compra, nada muda: o erro de um so provedor segue `reason`.
        #expect(try await Self.run(Market(buyRoundError: -38015)).0 == .unavailable(.readFailed))
        #expect(EVMSellSimulator.saleBreaking([HTTPClient.Failure.status(500), ReaderError.providerError(code: "-38015")])
                as? ReaderError == .providerError(code: "-38015"))
        #expect(EVMSellSimulator.saleBreaking([HTTPClient.Failure.status(500), HTTPClient.Failure.timeout]) == nil)
    }

    /// Conta as chamadas de `eth_simulateV1` de um host e recusa as primeiras `refusals` com 429.
    final class Refuser: @unchecked Sendable {
        let lock = NSLock()
        var seen = 0
        let host: String, refusals: Int
        init(host: String, refusals: Int) { self.host = host; self.refusals = refusals }
        func rule() -> FixtureTransport.Rule {
            { request, body in
                guard request.url.host == self.host, FixtureTransport.method(body) == "eth_simulateV1" else { return nil }
                let refuse = self.lock.withLock { () -> Bool in self.seen += 1; return self.seen <= self.refusals }
                if refuse { throw HTTPClient.Failure.status(429) }
                return nil
            }
        }
    }

    @Test("08/12/2026: a rodada pergunta de novo, depois da pausa, a quem recusou por limite; o banco vai por ultimo, sem sair; continua exigindo dois donos")
    func roundRetriesAndKeepsBenched() async throws {
        // O s1 recusa as tres primeiras simulacoes: sem a nova tentativa, sobrava o s2 sozinho e a checagem falhava.
        let refuser = Refuser(host: "s1.test", refusals: 3)
        let transport = FixtureTransport([refuser.rule(), try Self.rules(Market())])
        let simulator = Self.simulator(transport)
        #expect(Self.test(try await simulator.simulate(chain: .ethereum, token: Self.token, pin: Self.pin)) != nil)
        // Sem nova tentativa: tres rodadas com o s1 recusando poem ele no banco do disjuntor (tres falhas seguidas). Na
        // quarta ele ja responde; antes ele ficava fora (`available`) e sobrava o s2 sozinho; agora vai por ultimo e entra.
        let benching = Refuser(host: "s1.test", refusals: 3)
        let benchingTransport = FixtureTransport([benching.rule(), try Self.rules(Market())])
        let noRetry = EVMSellSimulator(transport: benchingTransport, evm: EVMReader(transport: benchingTransport, rpc: [:], history: [:], privateRelays: []),
                                       providers: ["ethereum": ["s1", "s2"].map { testProviders($0)[0] }], retryPauses: [])
        for _ in 0..<3 { #expect(try await noRetry.simulate(chain: .ethereum, token: Self.token, pin: Self.pin) == .unavailable(.readFailed)) }
        #expect(Self.test(try await noRetry.simulate(chain: .ethereum, token: Self.token, pin: Self.pin)) != nil)
        // Recusa que nao passa: depois das tres pausas, Atencao, como antes.
        let always = Refuser(host: "s1.test", refusals: .max)
        let stuck = FixtureTransport([always.rule(), try Self.rules(Market())])
        #expect(try await Self.simulator(stuck).simulate(chain: .ethereum, token: Self.token, pin: Self.pin) == .unavailable(.readFailed))
        #expect(always.seen >= 4)
        // Dois enderecos do mesmo dono nao fazem as duas respostas, nem depois da nova tentativa.
        let plain = FixtureTransport([try Self.rules(Market())])
        let sameOwner = EVMSellSimulator(transport: plain, evm: EVMReader(transport: plain, rpc: [:], history: [:], privateRelays: []), providers: ["ethereum": [
            ProviderPool.Provider(name: "s1", baseURL: URL(string: "https://s1.test")!, operatorName: "dono"),
            ProviderPool.Provider(name: "s2", baseURL: URL(string: "https://s2.test")!, operatorName: "dono"),
        ]], retryPauses: [.milliseconds(1)])
        #expect(try await sameOwner.simulate(chain: .ethereum, token: Self.token, pin: Self.pin) == .unavailable(.readFailed))
    }

    @Test("Rodada da venda: tempo esgotado, provedor que nao simula, rede caida e codigos que a rede da continuam Atencao")
    func saleRoundNetwork() async throws {
        // -32000 (timeout do no, "header not found", "missing trie node"), -32603 e -38026 (limite do cliente): Atencao.
        for code in [-32000, -32603, -38026] {
            let outcome = try await Self.run(Market(saleRoundError: code)).0
            #expect(outcome == .unavailable(.readFailed), "\(code)")
            #expect(Self.risk(outcome).verdict == .caution && Self.risk(outcome).items == [ContractRisk.Item(finding: .saleNotSimulated(.readFailed), level: .caution)])
            #expect(!EVMSellSimulator.breaksSale(ReaderError.providerError(code: String(code))), "\(code)")
        }
        let timed = try await Self.run(Market(saleRoundFailure: .timeout)).0
        #expect(timed == .unavailable(.timedOut))
        #expect(Self.risk(timed).items == [ContractRisk.Item(finding: .saleNotSimulated(.timedOut), level: .caution)])
        #expect(try await Self.run(Market(saleRoundError: -32601)).0 == .unavailable(.providerUnsupported))
        #expect(try await Self.run(Market(saleRoundError: -38021)).0 == .unavailable(.providerUnsupported))
        #expect(try await Self.run(Market(saleRoundFailure: .status(503))).0 == .unavailable(.readFailed))
        #expect(try await Self.run(Market(saleRoundFailure: .offline)).0 == .unavailable(.readFailed))
        #expect(!EVMSellSimulator.breaksSale(HTTPClient.Failure.timeout))
        #expect(!EVMSellSimulator.breaksSale(HTTPClient.Failure.status(503)))
        #expect(!EVMSellSimulator.breaksSale(ReaderError.providersDisagree(field: "x")))
        #expect(!EVMSellSimulator.breaksSale(ReaderError.notEnoughProviders(needed: 2, got: 1)))
        #expect(!EVMSellSimulator.breaksSale(ReaderError.malformed(field: "x")))
        #expect(!EVMSellSimulator.breaksSale(ReaderError.providerError(code: "-38014")))
        #expect(EVMSellSimulator.breaksSale(ReaderError.providerError(code: "-38015")))
        #expect(EVMSellSimulator.breaksSale(ReaderError.providerError(code: "-38013")))
        #expect(!EVMSellSimulator.breaksSale(HTTPClient.Failure.status(500)) && !EVMSellSimulator.breaksSale(ReaderError.providerError(code: "19")))
        #expect(EVMSellSimulator.breaksSale(ReaderError.executionReverted))
        #expect(EVMSellSimulator.breaksSale(HTTPClient.Failure.tooLarge))
    }

    @Test("Falha antes da compra continua Atencao, sem o painel, com a frase de leitura incompleta")
    func failureBeforeBuy() async throws {
        let outcome = try await Self.run(Market(buyRoundError: -38015)).0
        #expect(outcome == .unavailable(.readFailed))
        let risk = Self.risk(outcome)
        #expect(risk.verdict == .caution && risk.items == [ContractRisk.Item(finding: .saleNotSimulated(.readFailed), level: .caution)])
        let card = ContractReading.card(risk, chain: .ethereum, listed: false)
        #expect(card.title == "Atenção" && card.tone == .caution && !card.blocksAdding && card.gate == nil)
        // A venda nao testada nao aparece mais (pedido do dono, 14/12/2026): no lugar, a frase de leitura incompleta.
        #expect(card.saleTest == nil && card.lines.isEmpty && card.message == "A leitura não conseguiu conferir tudo neste contrato.")
        // Rede caida ou tempo esgotado na compra: Atencao, como antes.
        #expect(try await Self.run(Market(buyRoundFailure: .status(503))).0 == .unavailable(.readFailed))
        let timed = try await Self.run(Market(buyRoundFailure: .timeout)).0
        #expect(timed == .unavailable(.timedOut) && Self.risk(timed).verdict == .caution)
    }

    /// Achado N1 (01/12/2026): o token enchia a resposta da compra de logs, o cliente recusava (teto de 4 MiB) e a leitura
    /// caia em "nao testada", Atencao.
    @Test("Resposta grande demais na rodada da compra e o token: alto fora da lista, cautela na lista")
    func buyRoundTooLarge() async throws {
        let outcome = try await Self.run(Market(buyRoundFailure: .tooLarge)).0
        #expect(outcome == .tokenReadBroken)
        #expect(Self.risk(outcome).items == [ContractRisk.Item(finding: .tokenReadBroken, level: .high)])
        #expect(Self.risk(outcome, listed: true).items == [ContractRisk.Item(finding: .tokenReadBroken, level: .caution)])
        let card = ContractReading.card(Self.risk(outcome), chain: .ethereum, listed: false)
        #expect(card.title == "Risco alto" && card.blocksAdding && card.lines.map(\.text) == ["O token não informa o saldo direito."])
    }

    @Test("Rotas sem o router: direta que reverte ou nao entrega, por contrato que reverte ou cobra; a pior taxa decide")
    func routes() async throws {
        #expect(Self.test(try await Self.run(Market(directTransferReverts: true)).0)?.direct == .reverted)
        #expect(Self.test(try await Self.run(Market(directTransferEaten: true)).0)?.direct == .reverted)
        #expect(Self.test(try await Self.run(Market(directSwapReverts: true)).0)?.direct == .reverted)
        #expect(Self.test(try await Self.run(Market(forwarderReverts: true)).0)?.forwarder == .reverted)
        let taxed = try #require(Self.test(try await Self.run(Market(forwarderTax: 7_000)).0))
        #expect(taxed.forwarderSellTaxBps == 7_000 && taxed.sellTaxBps == 7_000 && taxed.routerSellTaxBps == 0)
        let risk = ContractRisk.assess(evm: EVMContractEvidence(code: .scan([0x00]), sale: .sold(taxed)), subject: .token(listed: false))
        #expect(risk.verdict == .high && risk.findings.contains(.sellOnlyThroughRouter))
    }

    /// Uma transacao de verdade nao passa de 2^24 de gas (EIP-7825). Sem o campo `gas`, o provedor dava de 32 a 80 milhoes
    /// as chamadas da venda, e o token com `require(gasleft() > 17_000_000)` passava so na simulacao (terceira revisao, 02/12/2026).
    @Test("Venda que exige mais gas que uma transacao comporta (gasleft() > 16.800.000): venda barrada e as duas rotas revertidas")
    func gasAboveTransactionCap() async throws {
        let floor: UInt64 = 16_800_000
        #expect(floor > EVMTransaction.maxGasLimit)
        #expect(try await Self.run(Market(saleGasFloor: floor)).0 == .sellReverted)
        #expect(Self.risk(.sellReverted).verdict == .high)
        let routes = try #require(Self.test(try await Self.run(Market(routeGasFloor: floor)).0))
        #expect(routes.direct == .reverted && routes.forwarder == .reverted)
        // Abaixo do teto a transacao de verdade passa, e a simulacao tambem.
        let fits = try #require(Self.test(try await Self.run(Market(saleGasFloor: 16_000_000, routeGasFloor: 16_000_000)).0))
        #expect(fits.direct == .passed && fits.forwarder == .passed && fits.routerSellTaxBps == 0)
    }

    @Test("Sem par, par de fachada, sem eth_simulateV1, cabecalho ignorado, rede simulada diferente da real, fontes divergindo")
    func unavailable() async throws {
        #expect(try await Self.run(Market(hasPair: false)).0 == .unavailable(.noKnownPool))
        #expect(try await Self.run(Market(wrappedReserve: BigUInt.power(of: 10, 18))).0 == .unavailable(.lowLiquidity))
        #expect(try await Self.run(Market(simulationMissing: true)).0 == .unavailable(.providerUnsupported))
        #expect(try await Self.run(Market(ignoresHeader: true)).0 == .unavailable(.providerUnsupported))
        #expect(try await Self.run(Market(wrongChainInSimulation: true)).0 == .unavailable(.providerUnsupported))
        #expect(try await Self.run(Market(split: true)).0 == .unavailable(.providersDisagree))
        let transport = FixtureTransport([try Self.rules(Market())])
        #expect(try await Self.simulator(transport).simulate(chain: .polygon, token: Self.token, pin: Self.pin) == .unavailable(.noRouterOnNetwork))
        #expect(try await Self.simulator(transport, providers: ["s1"]).simulate(chain: .ethereum, token: Self.token, pin: Self.pin)
                == .unavailable(.providerUnsupported))
        #expect(transport.requests.isEmpty)
    }

    @Test("Blocos do salto explicitos com cabecalho completo; venda pelo router no teto de gas (2^24) e primeira do bloco; gorjeta do feeHistory; sorteio a cada leitura")
    func requests() async throws {
        let (outcome, transport) = try await Self.run(Market())
        let saleTest = try #require(Self.test(outcome))
        let bodies = transport.requests.compactMap { $0.body.flatMap { try? StrictJSON.parse($0) } }
        #expect(!bodies.contains { FixtureTransport.method($0) == "eth_gasPrice" })
        #expect(bodies.contains { FixtureTransport.method($0) == "eth_feeHistory" })
        let simulations = bodies.filter { FixtureTransport.method($0) == "eth_simulateV1" }
        #expect(simulations.count == 12)
        #expect(simulations.allSatisfy { FixtureTransport.params($0).last == .string(BigUInt(Self.pin).hexString) })
        let cap = BigUInt(EVMTransaction.maxGasLimit)
        var senders = Set<String>(), noGas = 0, atCap = 0, gases: [BigUInt] = []
        guard case .object(let second)? = FixtureTransport.params(simulations[2]).first, case .array(let blocks)? = second["blockStateCalls"] else {
            Issue.record("sem blocos"); return
        }
        // Compra, o salto inteiro explicito, venda.
        let gap = UInt64(blocks.count - 1)
        #expect((20...200).contains(gap) && saleTest.secondsBetween == gap * 12)
        var lastNumber: UInt64 = 0, lastTime: UInt64 = 0
        for block in blocks {
            guard case .object(let fields) = block, case .object(let o)? = fields["blockOverrides"], case .array(let calls)? = fields["calls"]
            else { Issue.record("bloco"); return }
            for key in ["number", "time", "baseFeePerGas", "feeRecipient", "gasLimit", "prevRandao", "beaconRoot"] { #expect(o[key] != nil, "\(key)") }
            let number = Self.string(o["number"]).flatMap { BigUInt(hex: $0)?.uint64 } ?? 0
            let time = Self.string(o["time"]).flatMap { BigUInt(hex: $0)?.uint64 } ?? 0
            #expect(number == lastNumber + 1 || lastNumber == 0)
            #expect(time > lastTime)
            lastNumber = number
            lastTime = time
            for call in calls {
                guard case .object(let c) = call, let from = Self.string(c["from"]), let tip = Self.string(c["maxPriorityFeePerGas"]).flatMap({ BigUInt(hex: $0) })
                else { Issue.record("chamada"); return }
                senders.insert(from)
                #expect(tip >= BigUInt(100) && tip <= BigUInt(300 + 9_999))
                if c["gas"] == nil { noGas += 1 }
                if let gas = Self.string(c["gas"]).flatMap({ BigUInt(hex: $0) }) {
                    if gas == cap { atCap += 1 } else { gases.append(gas) }
                }
            }
        }
        // Toda chamada leva `gas`. No teto de uma transacao (2^24), so o `approve` (primeiro do ultimo bloco do salto) e a venda
        // (primeira do bloco dela); as outras levam o sorteado de todas, o mesmo em todas.
        #expect(senders.count == 1 && noGas == 0 && atCap == 2)
        guard case .object(let last)? = blocks.last, case .array(let saleCalls)? = last["calls"], saleCalls.count == 3,
              case .object(let saleCall) = saleCalls[0], case .object(let pre)? = blocks.dropLast().last, case .array(let preCalls)? = pre["calls"],
              preCalls.count == 3, case .object(let approveCall) = preCalls[0], let common = gases.first?.uint64
        else { Issue.record("venda"); return }
        #expect(Self.string(saleCall["data"])?.hasPrefix("0x5c11d795") == true && Self.string(saleCall["gas"]) == cap.hexString)
        #expect(Self.string(approveCall["data"])?.hasPrefix("0x095ea7b3") == true && Self.string(approveCall["gas"]) == cap.hexString)
        #expect(EVMSellSimulation.Draw.gasRange.contains(common) && gases.allSatisfy { $0 == BigUInt(common) })
        // As rotas: a entrega e o `swap` no teto de 2^24; o `approve` ao encaminhador e as leituras com o sorteado.
        for body in simulations.dropFirst(4) {
            guard case .object(let payload)? = FixtureTransport.params(body).first, case .array(let routeBlocks)? = payload["blockStateCalls"],
                  case .object(let routeLast)? = routeBlocks.last, case .array(let routeCalls)? = routeLast["calls"]
            else { Issue.record("rota"); continue }
            let selectors = routeCalls.compactMap { call -> (String, BigUInt?)? in
                guard case .object(let c) = call, let data = Self.string(c["data"]) else { return nil }
                return (String(data.prefix(10)), Self.string(c["gas"]).flatMap { BigUInt(hex: $0) })
            }
            for (selector, gas) in selectors {
                switch selector {
                case "0xa9059cbb", "0x23b872dd", "0x022c0d9f": #expect(gas == cap, "\(selector)")
                default: #expect(gas == BigUInt(common), "\(selector)")
                }
            }
        }
        // O remetente, a sonda e o encaminhador por override no primeiro bloco; o codigo do encaminhador muda o rabo.
        guard case .object(let first)? = blocks.first, case .object(let state)? = first["stateOverrides"] else { Issue.record("override"); return }
        #expect(state.count == 3 && senders.isSubset(of: Set(state.keys)))
        let (_, again) = try await Self.run(Market())
        let otherSenders = Set(again.requests.compactMap { $0.body.flatMap { try? StrictJSON.parse($0) } }
            .filter { FixtureTransport.method($0) == "eth_simulateV1" }
            .flatMap { body -> [String] in
                guard case .object(let payload)? = FixtureTransport.params(body).first, case .array(let blocks)? = payload["blockStateCalls"] else { return [] }
                return blocks.flatMap { block -> [String] in
                    guard case .object(let fields) = block, case .array(let calls)? = fields["calls"] else { return [] }
                    return calls.compactMap { if case .object(let c) = $0 { return Self.string(c["from"]) } else { return nil } }
                }
            })
        #expect(otherSenders.isDisjoint(with: senders))
    }

    // MARK: TokenInspector

    /// O que os hosts que nunca respondem viveram, em ordem: o pedido chegou e ficou parado
    /// ("parado <host>") e o prazo injetado acabou ("prazo"). Os testes de prazo esperam por
    /// estes eventos, e nunca pelo relogio de parede: com a suite em paralelo e a maquina
    /// carregada, o relogio de parede mede a fila do executor, nao o prazo. A espera atende ao
    /// cancelamento (o `timeLimit` do teste), para um evento que nunca vem reprovar o teste em
    /// vez de prender o processo.
    final class HangWatch: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        private var waiters: [Int: (prefix: String, continuation: CheckedContinuation<Bool, Never>)] = [:]
        private var next = 0

        var events: [String] { lock.withLock { log } }

        func note(_ event: String) {
            let ready: [CheckedContinuation<Bool, Never>] = lock.withLock {
                log.append(event)
                let hit = waiters.filter { event.hasPrefix($0.value.prefix) }
                for id in hit.keys { waiters[id] = nil }
                return hit.values.map(\.continuation)
            }
            for waiter in ready { waiter.resume(returning: true) }
        }

        /// Verdadeiro quando um evento que comeca com `prefix` ja aconteceu (ou acontecer);
        /// falso se a tarefa for cancelada antes.
        @discardableResult
        func wait(for prefix: String) async -> Bool {
            let id: Int = lock.withLock {
                next += 1
                return next
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    let now: Bool? = lock.withLock {
                        if log.contains(where: { $0.hasPrefix(prefix) }) { return true }
                        if Task.isCancelled { return false }
                        waiters[id] = (prefix, continuation)
                        return nil
                    }
                    if let now { continuation.resume(returning: now) }
                }
            } onCancel: {
                let waiting = lock.withLock { waiters.removeValue(forKey: id) }
                waiting?.continuation.resume(returning: false)
            }
        }
    }

    /// Um transporte que junta a leitura ("a", "b") e a simulacao ("s1", "s2"); os hosts de
    /// `hanging` nunca respondem (ate o cancelamento).
    final class Joined: ReaderTransport, @unchecked Sendable {
        let reads: FixtureTransport
        let sells: FixtureTransport.Rule
        let hanging: Set<String>
        /// Os pedidos que nunca respondem, pelo corpo (a rodada da venda pequena, por exemplo).
        let hangs: (@Sendable (StrictJSON?) -> Bool)?
        let watch: HangWatch?
        private let lock = NSLock()
        private var log: [ReaderRequest] = []

        init(reads: FixtureTransport, sells: @escaping FixtureTransport.Rule, hanging: Set<String> = [],
             hangs: (@Sendable (StrictJSON?) -> Bool)? = nil, watch: HangWatch? = nil) {
            self.reads = reads
            self.sells = sells
            self.hanging = hanging
            self.hangs = hangs
            self.watch = watch
        }

        var requests: [ReaderRequest] { lock.withLock { log } }

        func send(_ request: ReaderRequest) async throws -> Data {
            lock.withLock { log.append(request) }
            let host = request.url.host ?? ""
            let body = request.body.flatMap { try? StrictJSON.parse($0) }
            if hanging.contains(host) || hangs?(body) == true {
                watch?.note("parado \(host)")
                try await Task.sleep(for: .seconds(3_600))
                throw HTTPClient.Failure.timeout
            }
            if host.hasPrefix("s"), let data = try sells(request, body) { return data }
            if let data = try reads.answer(request, body) { return data }
            throw HTTPClient.Failure.status(404)
        }
    }

    static func inspector(
        _ market: Market, hanging: Set<String> = [], hangs: (@Sendable (StrictJSON?) -> Bool)? = nil, watch: HangWatch? = nil,
        deadline: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(60)) }
    ) throws -> (TokenInspector, Joined) {
        var plain = ContractRiskReadingTests.World()
        plain.code[Self.token.checksummed.lowercased()] = ContractRiskReadingTests.dispatcher(EVMKnownFunctions.tokenBasics + [EVMKnownFunctions.approve])
        let transport = Joined(reads: try ContractRiskReadingTests.transport(plain), sells: try Self.rules(market), hanging: hanging, hangs: hangs,
                               watch: watch)
        let evm = EVMReader(transport: transport, rpc: ["ethereum": testProviders("a", "b")], history: [:], privateRelays: [])
        let inspector = TokenInspector(transport: transport, evm: evm, simulation: ["ethereum": testProviders("s1", "s2")], deadline: deadline)
        return (inspector, transport)
    }

    @Test("TokenInspector: so o token fora da lista simula, no bloco da leitura; a venda que reverte e alta")
    func inspector() async throws {
        let (inspector, transport) = try Self.inspector(Market(sellReverts: true))
        let risk = try await inspector.contractRisk(chain: .ethereum, kind: .token(contract: Self.token.checksummed))
        #expect(risk.sale == .sellReverted && risk.verdict == .high)
        #expect(risk.items.first == ContractRisk.Item(finding: .sellReverted, level: .high))
        let reads = transport.requests.compactMap { $0.body.flatMap { try? StrictJSON.parse($0) } }
        let storagePin = reads.first { FixtureTransport.method($0) == "eth_getStorageAt" }.flatMap { FixtureTransport.params($0).last }
        let headerPin = reads.first { FixtureTransport.method($0) == "eth_getBlockByNumber" }.flatMap { FixtureTransport.params($0).first }
        #expect(storagePin != nil && storagePin == headerPin)
        let before = transport.requests.filter { $0.url.host?.hasPrefix("s") == true }.count
        _ = try? await inspector.contractRisk(chain: .ethereum, kind: .token(contract: "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"))
        #expect(transport.requests.filter { $0.url.host?.hasPrefix("s") == true }.count == before)
    }

    /// Um pedido parado no transporte e o prazo depois dele, nesta ordem: o prazo acabou com o pedido ainda parado.
    static func expectParkedThenDeadline(_ watch: HangWatch, hosts prefix: String) throws {
        let events = watch.events
        let parked = try #require(events.firstIndex { $0.hasPrefix("parado \(prefix)") }, "\(events)")
        let fired = try #require(events.firstIndex(of: "prazo"), "\(events)")
        #expect(parked < fired, "\(events)")
    }

    /// Todos os hosts param (o pedido dorme uma hora). O prazo injetado so acaba depois que um pedido ja esta parado no
    /// transporte, e entao voltar so pode ser obra do prazo. Sem relogio de parede: com a suite em paralelo ele media a
    /// fila do executor (8,4 s numa maquina carregada contra o teto de 5 s, e o mesmo no runner em 24/11/2026). O que
    /// reprova a leitura que esperasse pelo transporte e o limite de 10 minutos, seis vezes menor que a hora dele. Nao se
    /// espera o pedido parado ser cancelado: a conferencia de chainId em andamento nao atende ao cancelamento, e o prazo
    /// existe justamente para nao esperar por ela (`TokenInspector.race`).
    // Limite de 10 minutos, o da suite para travamento (17/12/2026): na suite inteira em paralelo, o tempo do teste conta a fila
    // do pool cooperativo (de 40 a 100 s com a maquina carregada, para menos de 1 s de trabalho), e 1 ou 2 minutos falhavam a toa.
    @Test("Prazo: transporte que nunca responde termina no prazo (relogio injetado) e a leitura lanca", .timeLimit(.minutes(10)))
    func deadlineReader() async throws {
        let watch = HangWatch()
        let (inspector, transport) = try Self.inspector(Market(), hanging: ["a.test", "b.test", "s1.test", "s2.test"], watch: watch, deadline: {
            guard await watch.wait(for: "parado ") else { return }
            watch.note("prazo")
        })
        await #expect(throws: HTTPClient.Failure.timeout) {
            try await inspector.contractRisk(chain: .ethereum, kind: .token(contract: Self.token.checksummed))
        }
        try Self.expectParkedThenDeadline(watch, hosts: "")
        #expect(!transport.requests.isEmpty && transport.requests.allSatisfy { transport.hanging.contains($0.url.host ?? "") })
    }

    /// A leitura responde e a simulacao para nos dois provedores. O prazo injetado acaba depois que a simulacao ja esta
    /// parada, e de uma folga para a leitura, que corre em paralelo, terminar. A folga e a condicao do teste, nao o que ele
    /// prova: se a maquina carregada atrasa a leitura alem dela, o prazo pega a leitura tambem, que lanca (como deve), e o
    /// teste repete com uma folga maior, em vez de medir o relogio de parede. A simulacao que esperasse pelo transporte
    /// (uma hora) reprova pelo limite de 10 minutos.
    // Limite de 10 minutos, o da suite para travamento (17/12/2026): na suite inteira em paralelo, o tempo do teste conta a fila
    // do pool cooperativo (de 40 a 100 s com a maquina carregada, para menos de 1 s de trabalho), e 1 ou 2 minutos falhavam a toa.
    @Test("Prazo: a leitura termina e a simulacao que nao responde vira tempo esgotado", .timeLimit(.minutes(10)))
    func deadlineSimulation() async throws {
        for grace: Duration in [.milliseconds(500), .seconds(5), .seconds(30)] {
            let watch = HangWatch()
            let (inspector, _) = try Self.inspector(Market(), hanging: ["s1.test", "s2.test"], watch: watch, deadline: {
                guard await watch.wait(for: "parado s") else { return }
                try? await Task.sleep(for: grace)
                watch.note("prazo")
            })
            let risk: ContractRisk
            do {
                risk = try await inspector.contractRisk(chain: .ethereum, kind: .token(contract: Self.token.checksummed))
            } catch HTTPClient.Failure.timeout {
                continue
            }
            #expect(risk.sale == .unavailable(.timedOut), "\(watch.events)")
            #expect(risk.items.contains(ContractRisk.Item(finding: .saleNotSimulated(.timedOut), level: .caution)))
            try Self.expectParkedThenDeadline(watch, hosts: "s")
            return
        }
        Issue.record("a leitura nao terminou antes do prazo nem com 30 s de folga")
    }

    /// Segunda revisao (02/12/2026): a venda inteira reverteu nas duas fontes e o prazo global acabou durante a venda pequena;
    /// a tela dizia "venda nao testada" (Atencao) para um token que ja tinha a venda barrada.
    // Limite de 10 minutos, o da suite para travamento (17/12/2026): na suite inteira em paralelo, o tempo do teste conta a fila
    // do pool cooperativo (de 40 a 100 s com a maquina carregada, para menos de 1 s de trabalho), e 1 ou 2 minutos falhavam a toa.
    @Test("Prazo durante a venda pequena, depois de a inteira reverter: o veredito provisorio, venda barrada, alto", .timeLimit(.minutes(10)))
    func deadlineProvisional() async throws {
        for grace: Duration in [.milliseconds(500), .seconds(5), .seconds(30)] {
            let watch = HangWatch()
            let (inspector, _) = try Self.inspector(Market(sellReverts: true), hangs: { Self.isSmallSale($0) }, watch: watch, deadline: {
                guard await watch.wait(for: "parado s") else { return }
                try? await Task.sleep(for: grace)
                watch.note("prazo")
            })
            let risk: ContractRisk
            do {
                risk = try await inspector.contractRisk(chain: .ethereum, kind: .token(contract: Self.token.checksummed))
            } catch HTTPClient.Failure.timeout {
                continue
            }
            #expect(risk.sale == .sellReverted && risk.verdict == .high, "\(watch.events)")
            #expect(risk.items.first == ContractRisk.Item(finding: .sellReverted, level: .high))
            try Self.expectParkedThenDeadline(watch, hosts: "s")
            return
        }
        Issue.record("a leitura nao terminou antes do prazo nem com 30 s de folga")
    }

    @Test("Veredito provisorio: venda barrada logo depois de a venda inteira reverter; nada antes disso")
    func provisional() async throws {
        let transport = FixtureTransport([try Self.rules(Market(sellReverts: true))])
        let reverted = EVMSellSimulator.Provisional()
        #expect(try await Self.simulator(transport).simulate(chain: .ethereum, token: Self.token, pin: Self.pin, provisional: reverted) == .sellReverted)
        #expect(reverted.value == .sellReverted)
        let clean = EVMSellSimulator.Provisional()
        _ = try await Self.simulator(FixtureTransport([try Self.rules(Market())])).simulate(chain: .ethereum, token: Self.token, pin: Self.pin, provisional: clean)
        #expect(clean.value == nil)
    }

    @Test("Tempo esgotado do provedor e tempo esgotado; -38021 e provedor que nao simula; cabecalho fora do teto")
    func reasons() throws {
        #expect(EVMSellSimulator.reason(HTTPClient.Failure.timeout) == .timedOut)
        #expect(EVMSellSimulator.reason(ReaderError.providerError(code: "-38021")) == .providerUnsupported)
        #expect(EVMSellSimulator.reason(ReaderError.providersDisagree(field: "x")) == .providersDisagree)
        let late = try StrictJSON.parse(Data("""
        {"number":"0x3e8","timestamp":"0x10000000000","baseFeePerGas":"0x1","mixHash":"0x\(String(repeating: "11", count: 32))","miner":"\(Self.miner.checksummed)","gasLimit":"0x1"}
        """.utf8))
        #expect(throws: ReaderError.self) { try EVMSellSimulator.parseHeader(late, number: 1_000) }
    }
}
