@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// A revisao independente de 08/12/2026 (segunda rodada): M1 a M4 e os baixos do motor.
@Suite("Troca: revisao de 08/12/2026, segunda rodada")
struct TradeReviewRound2Tests {
    typealias F = EVMTradeFixtures
    typealias E = EVMOneInchEngineTests

    // MARK: M1, "vender tudo" em ETH na Ethereum

    static let gwei = BigUInt(1_000_000_000)
    static let baseFee = gwei * 7 / 100
    static let tips = EVMPriorityFees(slow: gwei / 100, normal: gwei / 100, fast: gwei / 5)
    static let usdcEthereum = EVMToken(chain: .ethereum, contract: try! EVMAddress("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"), symbol: "USDC", decimals: 6)
    static let quoteGas: UInt64 = 180_000

    /// ETH por USDC na Ethereum pela Uniswap (router local), a 3.000 USDC por ETH.
    static func nativeSell(_ amount: BigUInt) throws -> ValidatedTradeQuote {
        let owner = try EVMAddress(EVMTestAccounts.testAccount(on: .ethereum).address)
        let intent = try TradeIntent(owner: owner, sell: .native(.ethereum), buy: .token(usdcEthereum), amountIn: amount, slippageBps: 50)
        let expected = amount * BigUInt(3_000) / BigUInt.power(of: 10, 12)
        let deployment = try #require(UniswapDeployment.on(.ethereum))
        let built = try UniswapCalldata.encode(
            route: .v4(currencies: [.zero, usdcEthereum.contract], tiers: [UniswapV4Tier(fee: 500, tickSpacing: 10)]),
            intent: intent, minimumOut: intent.minimumOut(forExpected: expected),
            deadline: UInt64(Date().addingTimeInterval(600).timeIntervalSince1970), deployment: deployment
        )
        let proposal = TradeProposal(provider: .uniswap, chainID: 1, from: owner, to: deployment.router, value: built.value, data: built.data,
                                     expectedOut: expected, spender: EIP712ValidatedMessage.permit2, gasEstimate: quoteGas, routeSources: nil,
                                     reportedPriceImpactBps: nil)
        return try TradeValidator.validate(proposal, intent: intent)
    }

    /// O estado da rede do enunciado: base 0,07 gwei, gorjeta normal 0,01 e rapida 0,2; a simulacao gasta o que a cotacao estimou.
    static func state(_ quote: ValidatedTradeQuote, balance: BigUInt) -> TradeChainState {
        let simulations = ["publicnode", "drpc"].map { source in
            TradeSimulation(source: source, calls: F.simulation(quote, allowance: nil, source: source).calls.map {
                TradeSimulatedCall(success: $0.success, gasUsed: quoteGas, logs: $0.logs, returnData: $0.returnData)
            })
        }
        let network = EVMNetworkState(chain: .ethereum, pendingNonces: [7, 7], baseFeePerGas: baseFee, priorityFees: tips, gasEstimate: 21_000,
                                      l1DataFee: nil, nativeBalance: balance, destinationHasCode: true)
        return TradeChainState(network: network, sellToken: nil, routerHasCode: true, routerPin: quote.router.pin.expected, simulations: simulations)
    }

    /// O "Max" das duas telas: a cotacao do saldo inteiro diz a reserva (`nativeReserveForMax`), e o valor desce.
    static func fitted(balance: BigUInt, gasPrice: BigUInt) throws -> BigUInt {
        let usdc = try #require(TokenRegistry.find(chainID: "ethereum", contract: usdcEthereum.contract.checksummed))
        let costs = TradeCostModel(gasPriceWei: gasPrice, nativeToBuy: .identity)
        let shown = EVMTradeQuoteMapping.quote(sell: .native(.ethereum), buy: usdc, amountIn: balance,
                                               legs: [EVMTradeLeg(quote: try nativeSell(balance), shareBps: 10_000)], ranked: [],
                                               allowances: [:], costs: costs, chain: .ethereum)
        let reserve = try #require(shown.nativeReserveForMax())
        return try #require(balance.subtractingReportingUnderflow(reserve))
    }

    static func plan(amount: BigUInt, balance: BigUInt) throws -> SigningPlan {
        let quote = try nativeSell(amount)
        let account = try EVMEngineSupport.account(EVMTestAccounts.testAccount(on: .ethereum), chain: .ethereum)
        return try TradePlanner.planSwap(walletID: UUID(), account: account, quote: quote,
                                         state: EVMTradeEngine.privateRouteTip(state(quote, balance: balance)),
                                         speed: EVMTradeEngine.swapSpeed(.ethereum))
    }

    @Test("M1: a cotacao usa a gorjeta do plano; na Ethereum a rapida com piso de 0,05 gwei, nas outras a normal")
    func quoteUsesPlanTip() {
        #expect(EVMTradeMarket.gasPriceWei(baseFee: Self.baseFee, tips: Self.tips, chain: .ethereum) == Self.baseFee + Self.gwei / 5)
        let quiet = EVMPriorityFees(slow: 1, normal: 2, fast: 3)
        #expect(EVMTradeMarket.gasPriceWei(baseFee: Self.baseFee, tips: quiet, chain: .ethereum) == Self.baseFee + EVMTradeEngine.privateRouteTipFloor)
        #expect(EVMTradeEngine.planTip(Self.tips, chain: .ethereum) == Self.gwei / 5)
        #expect(EVMTradeEngine.planTip(Self.tips, chain: .base) == Self.gwei / 100)
        // O plano usa a mesma: o estado que vai ao planejador leva a gorjeta de `planTip` como a rapida.
        let network = EVMNetworkState(chain: .ethereum, pendingNonces: [7, 7], baseFeePerGas: Self.baseFee, priorityFees: quiet, gasEstimate: 21_000,
                                      nativeBalance: 1, destinationHasCode: true)
        let planned = EVMTradeEngine.privateRouteTip(TradeChainState(network: network, sellToken: nil, routerHasCode: true, routerPin: nil, simulations: []))
        #expect(planned.network.priorityFees.fast == EVMTradeEngine.planTip(quiet, chain: .ethereum))
    }

    @Test("M1: \"tudo\" em ETH cotado vira plano sem saldo insuficiente, com base 0,07, normal 0,01 e rapida 0,2 gwei")
    func sellAllNativeBecomesPlan() throws {
        let balance = BigUInt(decimal: "50000000000000000")!
        let price = EVMTradeMarket.gasPriceWei(baseFee: Self.baseFee, tips: Self.tips, chain: .ethereum)
        let amount = try Self.fitted(balance: balance, gasPrice: price)
        let plan = try Self.plan(amount: amount, balance: balance)
        let swap = try #require(plan.transactions.last as? EVMTransaction)
        #expect(swap.value == amount)
        #expect(swap.maxExecutionCost + swap.value <= balance)

        // Com a gorjeta normal (o de antes), a reserva nao cobria a taxa maxima do plano.
        let before = try Self.fitted(balance: balance, gasPrice: Self.baseFee + Self.tips.normal)
        #expect(before > amount)
        #expect { _ = try Self.plan(amount: before, balance: balance) } throws: { error in
            guard case TradeRefusal.plan(.insufficientNativeBalance) = error else { return false }
            return true
        }
    }

    // MARK: M2, a permissao do Permit2 e autorizacao

    static let router = try! EVMAddress("0x6fF5693b99212Da76ad316178A184AB56D299b43")

    /// [approve ao Permit2, Permit2.approve ao router, troca], como o plano da Uniswap.
    static func uniswapPlan(withTokenApproval: Bool = true) throws -> SigningPlan {
        let account = try EVMAccount(path: EVMTestAccounts.path, publicKey: EVMTestAccounts.testAccount(on: .base).publicKey)
        let fee = EVMTransaction.Fee.eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 10)
        var transactions = [EVMTransaction]()
        if withTokenApproval {
            transactions.append(try EVMTransaction(chain: .base, account: account, nonce: 7, fee: fee, gasLimit: 60_000, to: F.usdcToken.contract, value: 0,
                                                   data: ERC20.approve(spender: EIP712ValidatedMessage.permit2, amount: F.amount)))
        }
        let grant = try ABIFunction("approve(address,address,uint160,uint48)").encodeCall([
            .address(F.usdcToken.contract), .address(router), .uint(F.amount), .uint(BigUInt(1_900_000_000)),
        ])
        #expect(Array(grant.prefix(4)) == [0x87, 0x51, 0x7c, 0x45] && grant.count == 132)
        transactions.append(try EVMTransaction(chain: .base, account: account, nonce: 8, fee: fee, gasLimit: 60_000, to: EIP712ValidatedMessage.permit2,
                                               value: 0, data: grant))
        transactions.append(try EVMTransaction(chain: .base, account: account, nonce: 9, fee: fee, gasLimit: 300_000, to: router, value: 0,
                                               data: [0x35, 0x93, 0x56, 0x4c] + [UInt8](repeating: 0, count: 32)))
        return SigningPlan(walletID: UUID(), chain: .base, review: PlanReview(kind: .swap, title: "", lines: []), transactions: transactions)
    }

    @Test("M2: troca pela Uniswap que reverte nao e \"parte da troca saiu\", e o cartao oferece retirar a autorizacao ao Permit2")
    func permit2GrantIsAnApproval() throws {
        let plan = try Self.uniswapPlan()
        let ids = ["0xapprove", "0xgrant", "0xswap"]
        let statuses: [String: TransferStatus] = ["0xapprove": .confirmed(detail: nil), "0xgrant": .confirmed(detail: nil), "0xswap": .failed(reason: "r")]
        let outcome = TradeOutcome.of(plan, ids: ids, statuses: statuses)
        #expect(outcome == .failed(reason: "r", partial: false))
        let left = try #require(TradeOutcome.allowanceLeft(plan, sell: F.usdc, outcome: outcome))
        #expect(left.spender == EIP712ValidatedMessage.permit2 && left.amount == F.amount && left.asset == F.usdc)
        // O nome e o que a tela Autorizacoes da ao mesmo contrato.
        let listed = try #require(TradeAllowanceSpenders.known(on: .base).first { $0.address == EIP712ValidatedMessage.permit2 })
        #expect(left.spenderName == listed.name)
        // A troca confirmada cobre as duas autorizacoes antes dela: nenhuma e lida.
        #expect(TradeOutcome.toRead(plan, ids: ids, statuses: ["0xswap": .confirmed(detail: "ok")]).isEmpty)

        // O token ja estava autorizado ao Permit2 e o plano so levou a permissao: retirar e a do token ao Permit2.
        let short = try Self.uniswapPlan(withTokenApproval: false)
        let failed = TradeOutcome.of(short, ids: ["0xgrant", "0xswap"], statuses: ["0xgrant": .confirmed(detail: nil), "0xswap": .failed(reason: "r")])
        #expect(failed == .failed(reason: "r", partial: false))
        let onlyGrant = try #require(TradeOutcome.allowanceLeft(short, sell: F.usdc, outcome: failed))
        #expect(onlyGrant.spender == EIP712ValidatedMessage.permit2 && onlyGrant.spenderName == listed.name && onlyGrant.amount == F.amount)
        // A permissao de OUTRO token nao vira oferta para este, e uma chamada qualquer ao Permit2 nao e autorizacao.
        #expect(TradeOutcome.allowanceLeft(short, sell: E.weth, outcome: failed) == nil)
        #expect(!TradeOutcome.isApproval(plan, at: 2))
    }

    // MARK: B4, a lista do que falta ler e refeita a cada resposta

    actor Asked {
        var ids = [String]()
        func note(_ id: String) { ids.append(id) }
    }

    @Test("B4: a troca que confirma nesta passada tira da leitura as autorizacoes antes dela")
    func readPassSkipsCoveredApprovals() async throws {
        let plan = try Self.uniswapPlan()
        let ids = ["0xapprove", "0xgrant", "0xswap"]
        let asked = Asked()
        let done = await TradeOutcome.readPass(plan, ids: ids, statuses: [:]) { id in
            await asked.note(id)
            return .confirmed(detail: "ok")
        }
        #expect(await asked.ids == ["0xswap"])
        #expect(TradeOutcome.of(plan, ids: ids, statuses: done) == .done(detail: "ok"))

        // A troca ainda pendente: as autorizacoes sao lidas, cada uma uma vez por passada.
        let pending = Asked()
        let partial = await TradeOutcome.readPass(plan, ids: ids, statuses: [:]) { id in
            await pending.note(id)
            return id == "0xswap" ? .pending : .confirmed(detail: nil)
        }
        #expect(await pending.ids == ["0xswap", "0xgrant", "0xapprove"])
        #expect(partial.count == 2 && TradeOutcome.of(plan, ids: ids, statuses: partial) == .pending)
    }

    // MARK: M3 e M4, a autorizacao que uma ordem aberta usa

    static func order(_ id: String = "0x01", venue: LimitOrderVenue, sell: String = F.usdc.id, chain: Chain = .base, remaining: BigUInt = 7_000_000,
                      sources: Int = 1) -> OpenOrder {
        OpenOrder(id: id, chain: chain, sellAssetID: sell, buyAssetID: E.weth.id, remainingSell: remaining, minimumBuy: 1, expiresAt: nil,
                  sources: sources, cancellations: [.onchain], totalSell: remaining, venue: venue)
    }

    @Test("M3: a autorizacao ao VaultRelayer ou ao router da 1inch com ordem aberta do mesmo token e \"em uso\"; as outras, nao")
    func allowanceUsedByOpenOrder() throws {
        let cow = TradeAllowance(asset: F.usdc, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: 5)
        let oneInch = TradeAllowance(asset: F.usdc, spender: OneInchProtocol.router, spenderName: "1inch", amount: 5)
        let permit2 = TradeAllowance(asset: F.usdc, spender: EIP712ValidatedMessage.permit2, spenderName: "Permit2", amount: 5)
        let onCoW = Self.order(venue: .cow), onOneInch = Self.order(venue: .oneInch)
        #expect(SignedOrders.usedByOpenOrder(cow, orders: [onCoW]) && !SignedOrders.usedByOpenOrder(cow, orders: [onOneInch]))
        #expect(SignedOrders.usedByOpenOrder(oneInch, orders: [onOneInch]) && !SignedOrders.usedByOpenOrder(oneInch, orders: [onCoW]))
        #expect(!SignedOrders.usedByOpenOrder(permit2, orders: [onCoW, onOneInch]))
        #expect(!SignedOrders.usedByOpenOrder(cow, orders: []))
        // Outro token, outra rede, ou nada mais a vender: nao usa.
        #expect(!SignedOrders.usedByOpenOrder(cow, orders: [Self.order(venue: .cow, sell: E.weth.id)]))
        #expect(!SignedOrders.usedByOpenOrder(cow, orders: [Self.order(venue: .cow, chain: .ethereum)]))
        #expect(!SignedOrders.usedByOpenOrder(cow, orders: [Self.order(venue: .cow, remaining: 0)]))
        // A ordem que vende a moeda nativa usa a autorizacao da embrulhada.
        let wrapped = try #require(CoWProtocol.wrappedNative(on: .base))
        let weth = Asset(chainID: Chain.base.id, kind: .token(contract: wrapped.contract.checksummed), symbol: "WETH", name: "WETH", decimals: 18,
                         coingeckoID: nil, isStablecoin: false)
        let wethAllowance = TradeAllowance(asset: weth, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: 5)
        #expect(SignedOrders.usedByOpenOrder(wethAllowance, orders: [Self.order(venue: .cow, sell: Asset.native(.base).id)]))
        #expect(SignedOrders.allowanceInUseNote == "Há ordem aberta que usa esta autorização. Retirar impede a ordem de executar.")
    }

    @Test("M4: a ordem recusada oferece retirar a autorizacao do token vendido ao VaultRelayer")
    func refusedOrderAllowance() throws {
        var refused = Self.order("0x02", venue: .cow, remaining: 60_000_000, sources: 0)
        refused.refusedByBook = true
        let allowance = try #require(SignedOrders.allowance(of: refused, sell: F.usdc))
        #expect(allowance.spender == CoWProtocol.vaultRelayer && allowance.asset == F.usdc && allowance.amount == 60_000_000)
        #expect(SignedOrders.usedByOpenOrder(allowance, orders: [refused]))
        // A que vende a moeda nativa: a embrulhada. Sem o ativo conhecido, ou fora da CoW: nada.
        let native = Self.order(venue: .cow, sell: Asset.native(.base).id, sources: 0)
        let wrapped = try #require(CoWProtocol.wrappedNative(on: .base))
        #expect(SignedOrders.allowance(of: native, sell: .native(.base))?.asset.kind == .token(contract: wrapped.contract.checksummed))
        #expect(SignedOrders.allowance(of: refused, sell: nil) == nil)
        #expect(SignedOrders.allowance(of: Self.order(venue: .oneInch), sell: F.usdc) == nil)
    }

    @Test("M4: o \"recusada\" vence em 5 minutos como o \"nao\", e e perguntado de novo")
    func refusedMemoryExpires() {
        let memory = SignedOrders.RefusedMemory()
        let start = Date()
        memory.note("a", true, now: start)
        memory.note("b", false, now: start)
        #expect(memory.known("a", now: start.addingTimeInterval(299)) == true)
        #expect(memory.known("b", now: start.addingTimeInterval(299)) == false)
        #expect(memory.known("a", now: start.addingTimeInterval(301)) == nil)
        #expect(memory.known("b", now: start.addingTimeInterval(301)) == nil)
        #expect(memory.known("c", now: start) == nil)
    }
}
