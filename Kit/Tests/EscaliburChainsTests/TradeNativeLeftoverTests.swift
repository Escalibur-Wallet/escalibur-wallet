import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// A sobra da moeda nativa nos routers locais (pentest final de 07/12/2026).
///
/// Num pool que nao absorve o valor inteiro, o Universal Router (v3 e v4) e o SmartRouter da PancakeSwap cobram do
/// `msg.value` so o que o pool usou, e a sobra ficava no router. Visto em `eth_simulateV1` na Ethereum e na BNB Chain em
/// 07/12/2026, com a calldata antiga e com a nova. Aqui, sem rede: a venda de nativo fecha devolvendo a sobra ao dono, o
/// decodificador so aceita essa forma (e so a antiga com a Escalibur Cold), e a simulacao recusa a troca que deixaria
/// sobra no router.
@Suite("Troca: sobra da moeda nativa nos routers locais")
struct TradeNativeLeftoverTests {
    typealias S = TradeTestSupport
    typealias T = EVMTestSupport
    typealias U = UniswapTests
    typealias P = PancakeTests

    static func cold(_ intent: TradeIntent) -> TradeIntent {
        var cold = intent
        cold.refundsNativeLeftover = false
        cold.routerDeadline = TradeIntent.coldRouterDeadline
        return cold
    }

    static func execute(_ data: [UInt8]) throws -> (commands: [UInt8], inputs: [[UInt8]]) {
        let arguments = try UniswapCalldata.execute.decodeCall(data)
        return (arguments[0].bytesValue!, arguments[1].arrayValue!.map { $0.bytesValue! })
    }

    static func multicall(_ data: [UInt8]) throws -> [[UInt8]] {
        try PancakeCalldata.multicall.decodeCall(data)[1].arrayValue!.map { $0.bytesValue! }
    }

    // MARK: Uniswap

    @Test("Uniswap v3: a venda de nativo fecha com UNWRAP_WETH(dono, 0), volta pelo decodificador com o mesmo resumo, e a fria fica na forma antiga")
    func uniswapV3() throws {
        let intent = try U.ethToUSDC()
        let route = UniswapRoute.v3(tokens: [U.weth, S.baseUSDC.contract], fees: [500])
        let proposal = try U.proposal(intent, route)
        let built = try Self.execute(proposal.data)
        #expect(built.commands == [0x0b, 0x00, 0x0c])
        let refund = try UniswapCalldata.decodePair(built.inputs[2], "UNWRAP_WETH")
        #expect(refund.address == S.owner && refund.amount.isZero)

        let quote = try U.validate(proposal, intent)
        #expect(quote.value == intent.amountIn)
        #expect(quote.decoded.sellToken.isZero && quote.decoded.buyToken == S.baseUSDC.contract)
        #expect(quote.decoded.amountIn == intent.amountIn && quote.guaranteedOut == 1_000_000 && quote.decoded.recipient == S.owner)

        // A fria: a forma antiga, a unica que o firmware le; e ela volta com o mesmo resumo.
        let coldIntent = Self.cold(intent)
        let coldProposal = try U.proposal(coldIntent, route)
        #expect(try Self.execute(coldProposal.data).commands == [0x0b, 0x00])
        let coldQuote = try U.validate(coldProposal, coldIntent)
        #expect(coldQuote.decoded.amountIn == quote.decoded.amountIn && coldQuote.guaranteedOut == quote.guaranteedOut)
        #expect(coldQuote.decoded.sellToken == quote.decoded.sellToken && coldQuote.decoded.buyToken == quote.decoded.buyToken)

        // Cada forma so no seu lugar.
        #expect(throws: TradeRefusal.malformed("UNWRAP_WETH")) { try U.validate(coldProposal, intent) }
        #expect(throws: TradeRefusal.malformed("UNWRAP_WETH")) { try U.validate(proposal, coldIntent) }

        // A devolucao para outro, ou com minimo (o router reverteria sem sobra): recusa.
        let router = try #require(TradeAllowlist.router(for: .uniswap, on: .base))
        func refunding(_ to: EVMAddress, _ minimum: BigUInt) throws -> TradeProposal {
            S.with(proposal, data: try S.mutate(proposal.data, router: router) { arguments in
                var inputs = arguments[1].arrayValue!
                inputs[2] = .bytes(try! ABI.encode([.address(to), .uint(minimum)], types: UniswapCalldata.pairTypes))
                return [arguments[0], .array(inputs), arguments[2]]
            })
        }
        #expect(throws: TradeRefusal.recipientMismatch(S.stranger)) { try U.validate(try refunding(S.stranger, 0), intent) }
        #expect(throws: TradeRefusal.recipientMismatch(UniswapCalldata.addressThis)) {
            try U.validate(try refunding(UniswapCalldata.addressThis, 0), intent)
        }
        #expect(throws: TradeRefusal.malformed("UNWRAP_WETH")) { try U.validate(try refunding(S.owner, 1), intent) }
    }

    @Test("Uniswap v4: a venda de nativo fecha com SWEEP(0, dono, 0); vendendo token nunca ha SWEEP; a fria fica na forma antiga")
    func uniswapV4() throws {
        let intent = try U.ethToUSDC()
        let route = UniswapRoute.v4(currencies: [.zero, S.baseUSDC.contract], tiers: [U.v4Tier])
        let proposal = try U.proposal(intent, route)
        let built = try Self.execute(proposal.data)
        #expect(built.commands == [0x10, 0x04])
        let sweep = try ABI.decode(UniswapCalldata.sweepTypes, from: built.inputs[1])
        #expect(sweep[0].addressValue == .zero && sweep[1].addressValue == S.owner && sweep[2].uintValue == 0)

        let quote = try U.validate(proposal, intent)
        #expect(quote.value == intent.amountIn && quote.decoded.sellToken.isZero && quote.decoded.buyToken == S.baseUSDC.contract)
        #expect(quote.decoded.amountIn == intent.amountIn && quote.guaranteedOut == 1_000_000 && quote.decoded.recipient == S.owner)

        let coldIntent = Self.cold(intent)
        let coldProposal = try U.proposal(coldIntent, route)
        #expect(try Self.execute(coldProposal.data).commands == [0x10])
        #expect(try U.validate(coldProposal, coldIntent).guaranteedOut == quote.guaranteedOut)
        #expect(throws: TradeRefusal.malformed("SWEEP")) { try U.validate(coldProposal, intent) }
        #expect(throws: TradeRefusal.malformed("SWEEP")) { try U.validate(proposal, coldIntent) }

        let router = try #require(TradeAllowlist.router(for: .uniswap, on: .base))
        func sweeping(_ token: EVMAddress, _ to: EVMAddress, _ minimum: BigUInt) throws -> TradeProposal {
            S.with(proposal, data: try S.mutate(proposal.data, router: router) { arguments in
                var inputs = arguments[1].arrayValue!
                inputs[1] = .bytes(try! ABI.encode([.address(token), .address(to), .uint(minimum)], types: UniswapCalldata.sweepTypes))
                return [arguments[0], .array(inputs), arguments[2]]
            })
        }
        #expect(throws: TradeRefusal.recipientMismatch(S.stranger)) { try U.validate(try sweeping(.zero, S.stranger, 0), intent) }
        #expect(throws: TradeRefusal.malformed("SWEEP")) { try U.validate(try sweeping(S.baseUSDC.contract, S.owner, 0), intent) }
        #expect(throws: TradeRefusal.malformed("SWEEP")) { try U.validate(try sweeping(.zero, S.owner, 1), intent) }

        // Vendendo token pela v4, um SWEEP no fim (mesmo para o dono) nao passa: nao e forma que o app monta.
        let tokenIntent = try S.baseIntent()
        let tokenProposal = try U.proposal(tokenIntent, .v4(currencies: [S.baseUSDC.contract, .zero], tiers: [U.v4Tier]))
        #expect(try Self.execute(tokenProposal.data).commands == [0x10])
        let swept = try S.mutate(tokenProposal.data, router: router) { arguments in
            [.bytes(arguments[0].bytesValue! + [0x04]),
             .array(arguments[1].arrayValue! + [.bytes(try! ABI.encode([.address(.zero), .address(S.owner), .uint(0)], types: UniswapCalldata.sweepTypes))]),
             arguments[2]]
        }
        #expect(throws: TradeRefusal.malformed("SWEEP")) { try U.validate(S.with(tokenProposal, data: swept), tokenIntent) }
    }

    // MARK: PancakeSwap

    @Test("PancakeSwap: a venda de nativo fecha com refundETH() como ultima chamada (v3 e v2); a fria fica na forma antiga")
    func pancake() throws {
        let intent = try P.intent(.native(.bnb), .token(P.usdt))
        let router = try #require(TradeAllowlist.router(for: .pancakeswap, on: .bnb))
        #expect(PancakeCalldata.refundETH.selector == [0x12, 0x21, 0x0e, 0x8a])
        for route in [PancakeRoute.v3(tokens: [P.wbnb, P.usdt.contract], fees: [500]), .v2(tokens: [P.wbnb, P.usdt.contract]),
                      .v3(tokens: [P.wbnb, P.cake.contract, P.usdt.contract], fees: [2_500, 500])] {
            // A CAKE nao e ponte da lista: a rota de duas etapas so entra aqui se for.
            if case .v3(let tokens, _) = route, tokens.count == 3, !P.bnb.bases.contains(P.cake.contract) { continue }
            let proposal = try P.proposal(intent, route)
            let calls = try Self.multicall(proposal.data)
            #expect(calls.count == 2 && calls[1] == [0x12, 0x21, 0x0e, 0x8a], "\(route)")
            let quote = try P.validate(proposal, intent)
            #expect(quote.value == intent.amountIn && quote.decoded.sellToken.isZero && quote.decoded.buyToken == P.usdt.contract)
            #expect(quote.decoded.amountIn == intent.amountIn && quote.guaranteedOut == 1_000_000 && quote.decoded.recipient == S.owner)

            let coldIntent = Self.cold(intent)
            let coldProposal = try P.proposal(coldIntent, route, deadline: P.deadline + 600)
            #expect(try Self.multicall(coldProposal.data).count == 1)
            #expect(try P.validate(coldProposal, coldIntent).guaranteedOut == quote.guaranteedOut)
            #expect(throws: TradeRefusal.malformed("refundETH")) { try P.validate(S.with(coldProposal, data: try P.proposal(coldIntent, route).data), intent) }
            #expect(throws: TradeRefusal.self) { try P.validate(proposal, coldIntent) }

            // No lugar do refundETH, outra chamada (um sweep para o dono), ou o refundETH com bytes a mais: recusa.
            for last in [[UInt8]([0xdf, 0x2a, 0xb5, 0xbb] + [UInt8](repeating: 0, count: 96)), [0x12, 0x21, 0x0e, 0x8a, 0x00]] {
                let changed = try S.mutate(proposal.data, router: router) { arguments in
                    [arguments[0], .array([arguments[1].arrayValue![0], .bytes(last)])]
                }
                #expect(throws: TradeRefusal.malformed("refundETH")) { try P.validate(S.with(proposal, data: changed), intent) }
            }
        }

        // Vendendo token, um refundETH no fim nao passa.
        let tokenIntent = try P.intent(.token(P.cake), .token(P.usdt))
        let tokenProposal = try P.proposal(tokenIntent, .v2(tokens: [P.cake.contract, P.usdt.contract]))
        #expect(try Self.multicall(tokenProposal.data).count == 1)
        let refunded = try S.mutate(tokenProposal.data, router: router) { arguments in
            [arguments[0], .array(arguments[1].arrayValue! + [.bytes([0x12, 0x21, 0x0e, 0x8a])])]
        }
        #expect(throws: TradeRefusal.self) { try P.validate(S.with(tokenProposal, data: refunded), tokenIntent) }
    }

    @Test("A perna de uma divisao herda a forma da intencao")
    func legKeepsShape() throws {
        let cold = Self.cold(try U.ethToUSDC())
        #expect(try cold.withAmount(1_000).refundsNativeLeftover == false)
        #expect(try U.ethToUSDC().withAmount(1_000).refundsNativeLeftover)
    }

    // MARK: Simulacao

    static let depositTopic = [UInt8](hex: "e1fffcc4923d04b559f4d29a8bfc6cda04eb5b0d3c460751c2402c5c5cc9109c")!
    static let withdrawalTopic = [UInt8](hex: "7fcf532c15f0a6db0bd6d0e038bea71d30d808c7d98cb3bf7268a95bf5081b65")!

    static func wrapLog(_ wrapped: EVMAddress, _ topic: [UInt8], _ account: EVMAddress, _ amount: BigUInt) -> TradeSimulatedLog {
        TradeSimulatedLog(address: wrapped, topics: [topic, S.topic(account)], data: S.word(amount))
    }

    static func check(_ quote: ValidatedTradeQuote, _ logs: [TradeSimulatedLog]) throws {
        let request = TradePlanner.simulationRequest(for: quote, currentAllowance: nil)
        // Antes da troca, os approves exatos e a permissao do Permit2 que o plano declarou.
        var before = request.approvals.map { value in
            TradeSimulatedCall(success: true, gasUsed: 46_000, logs: [S.approvalLog(quote.intent.sell.contract!, owner: S.owner, spender: quote.spender, value)])
        }
        if request.permit2 != nil { before.append(TradeSimulatedCall(success: true, gasUsed: 48_000, logs: [])) }
        // Depois da troca, a leitura da autorizacao que sobra ao spender (zero), quando o vendido e token.
        let after = request.allowanceProbe ? [TradeSimulatedCall(success: true, gasUsed: 2_600, logs: [], returnData: [UInt8](repeating: 0, count: 32))] : []
        let simulations = ["publicnode", "drpc"].map {
            TradeSimulation(source: $0, calls: before + [TradeSimulatedCall(success: true, gasUsed: 200_000, logs: logs)] + after)
        }
        _ = try TradeSimulationCheck.verify(simulations, request: request, quote: quote)
    }

    @Test("Os topicos do embrulhado sao os do WETH9, como a simulacao ao vivo mostrou")
    func wrapTopics() {
        #expect(TradeSimulationCheck.wrapDepositTopic == Self.depositTopic)
        #expect(TradeSimulationCheck.wrapWithdrawalTopic == Self.withdrawalTopic)
    }

    @Test("Simulacao, Uniswap v3: embrulhado sobrando no router recusa; com a sobra devolvida ao dono, passa")
    func simulationV3() throws {
        let intent = try U.ethToUSDC()
        let quote = try U.validate(try U.proposal(intent, .v3(tokens: [U.weth, S.baseUSDC.contract], fees: [500])), intent)
        let router = quote.to, owner = S.owner, native = TradeConstants.eeeeSentinel, pool = S.pool
        let amount = intent.amountIn
        let used = amount / 4
        let leftover = amount - used
        let wrap = [
            S.transferLog(native, from: owner, to: router, amount),
            S.transferLog(native, from: router, to: U.weth, amount),
            Self.wrapLog(U.weth, Self.depositTopic, router, amount),
        ]
        let paid = S.transferLog(S.baseUSDC.contract, from: pool, to: owner, quote.expectedOut)
        // O pool usou tudo.
        try Self.check(quote, wrap + [S.transferLog(U.weth, from: router, to: pool, amount), paid])
        // O pool usou um quarto e ninguem devolveu o resto: fica no router.
        #expect(throws: TradeRefusal.simulationLeftAtRouter(token: U.weth)) {
            try Self.check(quote, wrap + [S.transferLog(U.weth, from: router, to: pool, used), paid])
        }
        // O mesmo, com o UNWRAP_WETH(dono, 0) do fim: o router desembrulha a sobra e manda ao dono.
        try Self.check(quote, wrap + [
            S.transferLog(U.weth, from: router, to: pool, used), paid,
            Self.wrapLog(U.weth, Self.withdrawalTopic, router, leftover),
            S.transferLog(native, from: U.weth, to: router, leftover),
            S.transferLog(native, from: router, to: owner, leftover),
        ])
        // Desembrulhou e nao mandou: a sobra fica no router como moeda nativa.
        #expect(throws: TradeRefusal.simulationLeftAtRouter(token: U.weth)) {
            try Self.check(quote, wrap + [
                S.transferLog(U.weth, from: router, to: pool, used), paid,
                Self.wrapLog(U.weth, Self.withdrawalTopic, router, leftover),
                S.transferLog(native, from: U.weth, to: router, leftover),
            ])
        }
        // O embrulhado que emite Transfer do endereco zero ao embrulhar (o da Arbitrum), com ou sem Deposit junto: a mesma
        // conta, sem somar duas vezes.
        for both in [false, true] {
            let minted = [
                S.transferLog(native, from: owner, to: router, amount),
                S.transferLog(native, from: router, to: U.weth, amount),
                S.transferLog(U.weth, from: .zero, to: router, amount),
            ] + (both ? [Self.wrapLog(U.weth, Self.depositTopic, router, amount)] : [])
            try Self.check(quote, minted + [S.transferLog(U.weth, from: router, to: pool, amount), paid])
            #expect(throws: TradeRefusal.simulationLeftAtRouter(token: U.weth)) {
                try Self.check(quote, minted + [S.transferLog(U.weth, from: router, to: pool, used), paid])
            }
        }
    }

    @Test("Simulacao, Uniswap v4 e PancakeSwap: moeda nativa sobrando no router recusa; devolvida ao dono, passa")
    func simulationNative() throws {
        let native = TradeConstants.eeeeSentinel, owner = S.owner, pool = S.pool
        let uniswapIntent = try U.ethToUSDC()
        let uniswap = try U.validate(try U.proposal(uniswapIntent, .v4(currencies: [.zero, S.baseUSDC.contract], tiers: [U.v4Tier])), uniswapIntent)
        let pancakeIntent = try P.intent(.native(.bnb), .token(P.usdt))
        let pancake = try P.validate(try P.proposal(pancakeIntent, .v3(tokens: [P.wbnb, P.usdt.contract], fees: [500])), pancakeIntent)

        // v4: o SETTLE_ALL paga ao PoolManager so a divida.
        do {
            let router = uniswap.to, amount = uniswapIntent.amountIn, used = amount / 3
            let paid = S.transferLog(S.baseUSDC.contract, from: pool, to: owner, uniswap.expectedOut)
            let start = [S.transferLog(native, from: owner, to: router, amount), S.transferLog(native, from: router, to: pool, used), paid]
            #expect(throws: TradeRefusal.simulationLeftAtRouter(token: U.weth)) { try Self.check(uniswap, start) }
            try Self.check(uniswap, start + [S.transferLog(native, from: router, to: owner, amount - used)])
        }
        // PancakeSwap: `pay` embrulha so o que o pool cobrou.
        do {
            let router = pancake.to, amount = pancakeIntent.amountIn, used = amount / 3
            let paid = S.transferLog(P.usdt.contract, from: pool, to: owner, pancake.expectedOut)
            let start = [
                S.transferLog(native, from: owner, to: router, amount),
                S.transferLog(native, from: router, to: P.wbnb, used),
                Self.wrapLog(P.wbnb, Self.depositTopic, router, used),
                S.transferLog(P.wbnb, from: router, to: pool, used), paid,
            ]
            #expect(throws: TradeRefusal.simulationLeftAtRouter(token: P.wbnb)) { try Self.check(pancake, start) }
            try Self.check(pancake, start + [S.transferLog(native, from: router, to: owner, amount - used)])
        }
    }

    @Test("Simulacao: o token da ponte sobrando no router numa rota de duas etapas recusa; token por nativo passa; agregador fica fora da regra")
    func simulationOthers() throws {
        let native = TradeConstants.eeeeSentinel, owner = S.owner, pool = S.pool
        // v3 em duas etapas: o embrulhado passa pelo router entre um pool e outro.
        let intent = try U.usdcToCbBTC()
        let cbBTC = intent.buy.contract!
        let quote = try U.validate(try U.proposal(intent, .v3(tokens: [S.baseUSDC.contract, U.weth, cbBTC], fees: [500, 3_000])), intent)
        let router = quote.to
        let second = T.address("0x4585FE77225b41b697C938B018E2Ac67Ac5a20c0")
        let head = [S.transferLog(S.baseUSDC.contract, from: owner, to: pool, intent.amountIn), S.transferLog(U.weth, from: pool, to: router, 1_000)]
        let paid = S.transferLog(cbBTC, from: second, to: owner, quote.expectedOut)
        try Self.check(quote, head + [S.transferLog(U.weth, from: router, to: second, 1_000), paid])
        #expect(throws: TradeRefusal.simulationLeftAtRouter(token: U.weth)) {
            try Self.check(quote, head + [S.transferLog(U.weth, from: router, to: second, 400), paid])
        }
        // Ponte por stablecoin: a mesma regra, por token.
        let dai = T.address("0x50c5725949A6F0c72E6C4a641F24049A917DB0Cb")
        #expect(throws: TradeRefusal.simulationLeftAtRouter(token: dai)) {
            try Self.check(quote, [S.transferLog(S.baseUSDC.contract, from: owner, to: pool, intent.amountIn),
                                   S.transferLog(dai, from: pool, to: router, 1_000), S.transferLog(dai, from: router, to: second, 999), paid])
        }

        // Token por nativo: o embrulhado entra no router, e desembrulhado e vai ao dono.
        let toNative = try S.baseIntent()
        let unwrap = try U.validate(try U.proposal(toNative, .v3(tokens: [S.baseUSDC.contract, U.weth], fees: [500])), toNative)
        let out = unwrap.expectedOut
        try Self.check(unwrap, [
            S.transferLog(S.baseUSDC.contract, from: owner, to: pool, toNative.amountIn),
            S.transferLog(U.weth, from: pool, to: unwrap.to, out),
            Self.wrapLog(U.weth, Self.withdrawalTopic, unwrap.to, out),
            S.transferLog(native, from: U.weth, to: unwrap.to, out),
            S.transferLog(native, from: unwrap.to, to: owner, out),
        ])

        // Um agregador pode guardar taxa no proprio contrato: a regra e so dos routers locais.
        let kyber = try TradeValidator.validate(S.proposal(.kyberSwap, "kyber-base-usdc-eth-build"), intent: S.baseIntent(), now: S.recordedAt)
        try Self.check(kyber, [
            S.transferLog(kyber.intent.sell.contract ?? native, from: owner, to: kyber.to, kyber.intent.amountIn),
            S.transferLog(kyber.intent.buy.contract ?? native, from: kyber.to, to: owner, kyber.expectedOut),
        ])
    }

    // MARK: Gas da simulacao (pentest final de 07/12/2026, A7)

    @Test("Gas: a maior de duas fontes que fecham entre si; uma fonte dizendo pouco nao baixa o limite, e sem par a simulacao nao serve")
    func agreedGas() throws {
        #expect(TradeSimulationCheck.agreedGas([300_000, 310_000]) == 310_000)
        #expect(TradeSimulationCheck.agreedGas([100_000, 120_000]) == 120_000)
        #expect(TradeSimulationCheck.agreedGas([100_000, 120_001]) == nil)
        #expect(TradeSimulationCheck.agreedGas([60_000, 300_000, 305_000]) == 305_000)
        #expect(TradeSimulationCheck.agreedGas([300_000]) == nil && TradeSimulationCheck.agreedGas([]) == nil)

        // Na troca: approve e troca, por chamada.
        let quote = try TradeValidator.validate(S.proposal(.kyberSwap, "kyber-base-usdc-eth-build"), intent: S.baseIntent(), now: S.recordedAt)
        let request = TradePlanner.simulationRequest(for: quote, currentAllowance: 0)
        func simulation(_ source: String, approve: UInt64, swap: UInt64) -> TradeSimulation {
            let honest = S.simulation(quote, source: source, allowance: 0)
            #expect(honest.calls.count == 3)
            return TradeSimulation(source: source, calls: [
                TradeSimulatedCall(success: true, gasUsed: approve, logs: honest.calls[0].logs),
                TradeSimulatedCall(success: true, gasUsed: swap, logs: honest.calls[1].logs),
                honest.calls[2],
            ])
        }
        let agreed = try TradeSimulationCheck.verify([simulation("a", approve: 46_000, swap: 300_000), simulation("b", approve: 47_000, swap: 310_000)],
                                                    request: request, quote: quote)
        #expect(agreed.approvals == [47_000] && agreed.swap == 310_000)
        // Uma fonte dizendo 60 mil para uma troca de 300 mil: antes o plano saia com 60 mil (mais 20%) e revertia na rede.
        #expect(throws: TradeRefusal.simulationUnavailable) {
            _ = try TradeSimulationCheck.verify([simulation("a", approve: 46_000, swap: 300_000), simulation("b", approve: 46_000, swap: 60_000)],
                                                request: request, quote: quote)
        }
        // Com mais um operador, as duas honestas fecham, e vale a maior delas.
        let three = try TradeSimulationCheck.verify([
            simulation("a", approve: 46_000, swap: 300_000), simulation("b", approve: 46_000, swap: 60_000), simulation("c", approve: 46_000, swap: 305_000),
        ], request: request, quote: quote)
        #expect(three.swap == 305_000 && three.approvals == [46_000])
    }
}
