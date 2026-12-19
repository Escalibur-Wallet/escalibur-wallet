import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// O plano de troca: approve exato e troca, simulacao de duas fontes, pin do router e a
/// revisao em portugues. Assina de ponta a ponta com a chave de teste (docs/convencoes.md).
@Suite("Troca: plano")
struct TradePlannerTests {
    typealias S = TradeTestSupport
    typealias T = EVMTestSupport

    static let wallet = UUID()

    static func quote(_ provider: TradeProvider, _ name: String, _ intent: TradeIntent) throws -> ValidatedTradeQuote {
        try TradeValidator.validate(S.proposal(provider, name), intent: intent, now: S.recordedAt)
    }

    static func line(_ plan: SigningPlan, _ label: String) -> String? {
        plan.review.lines.first { $0.label == label }?.value
    }

    @Test("USDC -> ETH na Base: approve exato e troca, nonces em sequencia, revisao e assinatura")
    func approveAndSwap() throws {
        let account = try T.account(T.testKey)
        #expect(account.address == S.owner)
        let quote = try Self.quote(.kyberSwap, "kyber-base-usdc-eth-build", S.baseIntent())
        let state = S.chainState(quote, allowance: 0, l1: BigUInt(20_000_000_000))
        let plan = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote, state: state,
                                             now: S.recordedAt.addingTimeInterval(10))
        #expect(plan.transactions.count == 2)
        #expect(plan.review.kind == .swap)
        #expect(plan.review.transactionCount == 2)
        let approve = plan.transactions[0] as! EVMTransaction
        let swap = plan.transactions[1] as! EVMTransaction
        #expect(approve.nonce == 7 && swap.nonce == 8)
        #expect(approve.to == S.baseUSDC.contract)
        #expect(approve.data == ERC20.approve(spender: quote.spender, amount: 100_000_000))
        #expect(swap.to == quote.to && swap.data == quote.data && swap.value == 0)
        #expect(swap.chainID == 8453)
        // Gas da simulacao (310.000) com o reembolso devolvido (x 5/4) e x 1,2; nunca o do provedor.
        #expect(swap.gasLimit == 465_000)
        #expect(approve.gasLimit == 69_000)

        #expect(plan.review.title == "Trocar 100\u{00A0}USDC por ETH")
        #expect(Self.line(plan, "Sai") == "100\u{00A0}USDC")
        #expect(Self.line(plan, "Entra, no mínimo") == EVMText.amount(quote.guaranteedOut, decimals: 18, symbol: "ETH"))
        #expect(Self.line(plan, "Taxa da Escalibur") == "Sem taxa da Escalibur")
        #expect(Self.line(plan, "Autorização") == "Exata: 100\u{00A0}USDC, nunca ilimitada")
        #expect(plan.review.lines.contains(PlanReview.Line("Autorizado a gastar", "0x6131B5fae19EA4f9D964eAc0408E4408b66337b5", verbatim: true)))
        #expect(Self.line(plan, "Provedor") == "KyberSwap")
        #expect(Self.line(plan, "Taxa do provedor") == "Nenhuma")
        #expect(Self.line(plan, "Preço")?.hasPrefix("1\u{00A0}ETH ≈ ") == true)
        #expect(Self.line(plan, "Parte da taxa paga à L1") != nil)
        #expect(Self.line(plan, "Etapas") == "2 transações: autorizar e trocar, nesta ordem")
        #expect(Self.line(plan, "Nonce") == "7 a 8")
        // O que sai, o minimo que entra e quem recebe: da calldata da transacao montada.
        #expect(plan.review.outgoing == PlanReview.Movement(assetID: "base:0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913", amount: 100_000_000))
        #expect(plan.review.incomingMinimum == PlanReview.Movement(assetID: "base:native", amount: quote.decoded.guaranteedOut))
        #expect(plan.review.beneficiary == S.owner.checksummed)
        #expect(plan.review.recipient == nil)
        // Nenhum texto com travessao.
        for line in plan.review.lines { #expect(!line.value.contains("—") && !line.value.contains("–")) }

        // Ponta a ponta: assina as duas com a chave de teste e monta.
        for transaction in [approve, swap] {
            let signed = try transaction.assemble(with: [T.sign(transaction.signingDigest, key: T.testKey)])
            #expect(signed.raw.first == 0x02)
        }
    }

    @Test("Regressao B5: nenhum dos quatro routers confere prazo; a revisao diz isso sem prometer cancelamento")
    func noOnchainDeadline() throws {
        let account = try T.account(T.testKey)
        let recorded: [(TradeProvider, String)] = [
            (.velora, "velora-base-usdc-eth"), (.kyberSwap, "kyber-base-usdc-eth-build"),
            (.lifi, "lifi-base-usdc-eth"), (.de1, "de1-base-usdc-eth"),
        ]
        for (provider, name) in recorded {
            let quote = try Self.quote(provider, name, S.baseIntent())
            #expect(quote.decoded.deadline == nil, "\(provider)")
            let plan = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                                 state: S.chainState(quote, allowance: 0), now: S.recordedAt.addingTimeInterval(10))
            let line = try #require(Self.line(plan, "Prazo na cadeia"), "\(provider)")
            #expect(line.hasPrefix("Nenhum que a carteira consiga conferir"))
            // c-221 (L2): a linha leva o papel que a fila de nonces usa para marcar a troca presa.
            #expect(plan.review.lines.contains { $0.label == "Prazo na cadeia" && $0.role == .noOnChainDeadline })
            #expect(line.contains("o contrato da \(provider.displayName) não tem prazo"))
            #expect(line.contains("pode executar bem mais tarde") && line.contains("vale só o mínimo acima"))
            // O app nao tem cancelamento por nonce: a revisao nao manda fazer.
            #expect(!plan.review.lines.contains { $0.value.contains("nonce") && $0.label != "Nonce" })
            #expect(!line.contains("—") && !line.contains("–"))
        }

        // Um router que conferisse prazo: a revisao diz ate quando, e o validador so aceita
        // de agora ate 20 minutos.
        let base = try Self.quote(.kyberSwap, "kyber-base-usdc-eth-build", S.baseIntent())
        let d = base.decoded
        let dated = DecodedSwap(
            provider: d.provider, function: d.function, sellToken: d.sellToken, buyToken: d.buyToken, amountIn: d.amountIn,
            minOutField: d.minOutField, guaranteedOut: d.guaranteedOut, recipient: d.recipient, integratorFee: d.integratorFee,
            providerFeeAmount: d.providerFeeAmount, outputCap: d.outputCap, deadline: 1_790_391_600
        )
        let quote = ValidatedTradeQuote(
            intent: base.intent, router: base.router, to: base.to, value: base.value, data: base.data, decoded: dated,
            expectedOut: base.expectedOut, requiredMinimum: base.requiredMinimum, assessment: base.assessment,
            gasEstimate: base.gasEstimate, routeSources: base.routeSources, validatedAt: base.validatedAt
        )
        #expect(TradePlanner.deadlineLine(quote).value == "Até 26/09/2026 03:00 UTC. Depois disso, o contrato da KyberSwap recusa a troca")
        try TradeValidator.checkDeadline(1_790_392_200, now: S.recordedAt)
        #expect(throws: TradeRefusal.deadlineExpired) { try TradeValidator.checkDeadline(1_790_391_000, now: S.recordedAt) }
        #expect(throws: TradeRefusal.deadlineTooFar(seconds: 1_201)) { try TradeValidator.checkDeadline(1_790_392_201, now: S.recordedAt) }
    }

    @Test("Regressao A1: a divisao e escrita pelo compositor, das pernas validadas; envio, perna trocada ou nonce solto recusa")
    func combineSplit() throws {
        let account = try T.account(T.testKey)
        let velora = try Self.quote(.velora, "velora-base-usdc-eth", S.baseIntent())
        let kyber = try Self.quote(.kyberSwap, "kyber-base-usdc-eth-build", S.baseIntent())
        func leg(_ quote: ValidatedTradeQuote, nonce: UInt64) throws -> SigningPlan {
            try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                      state: S.chainState(quote, allowance: 0, nonce: nonce), now: S.recordedAt)
        }
        let first = try leg(velora, nonce: 7)
        let second = try leg(kyber, nonce: 9)
        let joined = try TradePlanner.combineSplit([first, second], quotes: [velora, kyber])
        #expect(joined.review.kind == .swap && joined.transactions.count == 4 && joined.review.transactionCount == 4)
        #expect(joined.review.title == "Trocar 200\u{00A0}USDC por ETH em 2 etapas")
        #expect(Self.line(joined, "Divisão") == "50% pela Velora, 50% pela KyberSwap")
        #expect(Self.line(joined, "Sai") == "200\u{00A0}USDC")
        #expect(joined.review.outgoing == PlanReview.Movement(assetID: "base:0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913", amount: 200_000_000))
        #expect(joined.review.incomingMinimum == PlanReview.Movement(assetID: "base:native", amount: velora.guaranteedOut + kyber.guaranteedOut))
        #expect(joined.review.beneficiary == S.owner.checksummed)
        // As linhas de conferir de cada etapa continuam la.
        #expect(joined.review.lines.contains(PlanReview.Line("Etapa 1 · Contrato do provedor", velora.to.checksummed, verbatim: true, role: .assetReference)))
        #expect(joined.review.lines.contains(PlanReview.Line("Etapa 2 · Contrato do provedor", kyber.to.checksummed, verbatim: true, role: .assetReference)))

        #expect(throws: SigningPlan.CompositionError.partsDoNotMatch) { try TradePlanner.combineSplit([first, second], quotes: [kyber, velora]) }
        #expect(throws: SigningPlan.CompositionError.partsDoNotMatch) { try TradePlanner.combineSplit([first], quotes: [velora]) }
        #expect(throws: SigningPlan.CompositionError.partsDoNotMatch) {
            try TradePlanner.combineSplit([first, try leg(kyber, nonce: 10)], quotes: [velora, kyber])
        }
        // Um envio de USDC para outra conta no lugar da segunda perna.
        let send = try EVMPlanner.planTokenSend(
            walletID: Self.wallet, account: account, token: S.baseUSDC, to: S.stranger, amount: 100_000_000,
            state: S.network(.base, nonce: 9, l1: BigUInt(10_000_000_000)),
            tokenState: EVMTokenState(contractHasCode: true, balance: 500_000_000), now: S.recordedAt
        )
        #expect(throws: SigningPlan.CompositionError.sendInsideTrade) { try TradePlanner.combineSplit([first, send], quotes: [velora, kyber]) }
    }

    @Test("Impacto a partir de 15% na revisao: o aviso vermelho com a perda da rota; na divisao, um so, o maior impacto sobre o esperado somado")
    func severeImpactReviewWarning() throws {
        let account = try T.account(T.testKey)
        func validated(_ provider: TradeProvider, _ name: String, impact: Int) throws -> ValidatedTradeQuote {
            try TradeValidator.validate(S.with(S.proposal(provider, name), impact: .some(impact)), intent: S.baseIntent(), now: S.recordedAt)
        }
        func leg(_ quote: ValidatedTradeQuote, nonce: UInt64) throws -> SigningPlan {
            try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                      state: S.chainState(quote, allowance: 0, nonce: nonce), riskConfirmed: true, now: S.recordedAt)
        }
        // Uma rota so, a 18%: a perda medida no esperado dela.
        let severe = try validated(.velora, "velora-base-usdc-eth", impact: 1_800)
        let loss = try #require(TradeImpactGap.loss(expectedOut: severe.expectedOut, impactBps: 1_800))
        #expect(loss == TradeMarketGap.loss(expectedOut: severe.expectedOut, deviationBps: 1_800) && loss > 0)
        let single = try leg(severe, nonce: 7)
        #expect(single.review.warnings == [.highPriceImpact(percent: 18, loss: loss)])
        // 15% em ponto: ja e a faixa vermelha; 14,99%, ainda o aviso de sempre.
        #expect(try leg(try validated(.velora, "velora-base-usdc-eth", impact: 1_500), nonce: 7).review.warnings
            == [.highPriceImpact(percent: 15, loss: TradeImpactGap.loss(expectedOut: severe.expectedOut, impactBps: 1_500))])
        #expect(try leg(try validated(.velora, "velora-base-usdc-eth", impact: 1_499), nonce: 7).review.warnings
            == [.highPriceImpact(percent: 14.99, loss: nil)])

        // Divisao com uma perna na faixa vermelha: um aviso so, o maior impacto e a perda sobre o esperado somado.
        let calm = try validated(.kyberSwap, "kyber-base-usdc-eth-build", impact: 300)
        let joined = try TradePlanner.combineSplit([single, try leg(calm, nonce: 9)], quotes: [severe, calm])
        let total = severe.expectedOut + calm.expectedOut
        #expect(joined.review.warnings == [.highPriceImpact(percent: 18, loss: TradeImpactGap.loss(expectedOut: total, impactBps: 1_800))])

        // Abaixo de 15% nas duas pernas: o aviso de cada uma, como antes.
        let mild = try validated(.velora, "velora-base-usdc-eth", impact: 700)
        let below = try TradePlanner.combineSplit([try leg(mild, nonce: 7), try leg(calm, nonce: 9)], quotes: [mild, calm])
        #expect(below.review.warnings == [.highPriceImpact(percent: 7, loss: nil), .highPriceImpact(percent: 3, loss: nil)])
    }

    @Test("Regressao 27/10/2026: o limite cobre o gas de antes do reembolso, que a simulacao ja desconta")
    func grossGasCoversRefund() {
        // O deposito do Across de USDT na Arbitrum: a simulacao disse 70.982, a L1 2.885, e a execucao
        // so passa com 89.500 de limite (eth_call no bloco anterior). Com x 1,2 sobre o usado, 88.640.
        #expect((70_982 + 2_885) * 12 / 10 < 89_500)
        #expect((TradePlanner.grossGas(70_982) + 2_885) * 12 / 10 >= 89_500)
        #expect(TradePlanner.grossGas(46_000) == 57_500)
        #expect(TradePlanner.grossGas(.max) > EVMTransaction.maxGasLimit)
    }

    @Test("Regressao B1 e A7: o gas vem da maior de duas simulacoes que fecham entre si; a fonte que infla 5 vezes nao sobe a taxa maxima, e a que diz pouco nao baixa o limite")
    func agreedSimulatedGas() throws {
        let account = try T.account(T.testKey)
        let quote = try Self.quote(.kyberSwap, "kyber-base-usdc-eth-build", S.baseIntent())
        let honest = S.simulation(quote, source: "publicnode", allowance: 0)
        func scaled(_ source: String, _ numerator: UInt64, _ denominator: UInt64) -> TradeSimulation {
            TradeSimulation(source: source, calls: honest.calls.map {
                TradeSimulatedCall(success: $0.success, gasUsed: $0.gasUsed * numerator / denominator, logs: $0.logs, returnData: $0.returnData)
            })
        }
        func plan(_ simulations: [TradeSimulation]) throws -> SigningPlan {
            try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                      state: S.chainState(quote, allowance: 0, simulations: simulations), now: S.recordedAt)
        }
        // Uma fonte so inflando (ou dizendo pouco) nao fecha com a honesta: com duas fontes, erro de leitura, e nada e montado.
        #expect(throws: TradeRefusal.simulationUnavailable) { _ = try plan([scaled("drpc", 5, 1), honest]) }
        #expect(throws: TradeRefusal.simulationUnavailable) { _ = try plan([scaled("drpc", 1, 5), honest]) }
        // Com mais um operador (a rede pergunta), as duas que fecham decidem: 310.000 e 46.000, x 5/4, x 1,2.
        for liar in [scaled("drpc", 5, 1), scaled("drpc", 1, 5)] {
            let built = try plan([liar, honest, scaled("onfinality", 1, 1)])
            #expect((built.transactions[1] as! EVMTransaction).gasLimit == 465_000)
            #expect((built.transactions[0] as! EVMTransaction).gasLimit == 69_000)
        }
        // Dentro da faixa de 20%, vale a maior das duas.
        let near = try plan([scaled("drpc", 11, 10), honest])
        #expect((near.transactions[1] as! EVMTransaction).gasLimit == 511_500)
    }

    @Test("S1: numa rede com exatamente dois operadores de simulacao, duas medidas ate 35% uma da outra fecham, e vale a maior; com tres, 20%")
    func twoOperatorGasBand() throws {
        let account = try T.account(T.testKey)
        let quote = try Self.quote(.kyberSwap, "kyber-base-usdc-eth-build", S.baseIntent())
        let honest = S.simulation(quote, source: "publicnode", allowance: 0)
        func scaled(_ source: String, _ numerator: UInt64, _ denominator: UInt64, operators: Int) -> TradeSimulation {
            TradeSimulation(source: source, calls: honest.calls.map {
                TradeSimulatedCall(success: $0.success, gasUsed: $0.gasUsed * numerator / denominator, logs: $0.logs, returnData: $0.returnData)
            }, operators: operators)
        }
        func plan(_ simulations: [TradeSimulation]) throws -> SigningPlan {
            try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                      state: S.chainState(quote, allowance: 0, simulations: simulations), now: S.recordedAt)
        }
        // 30% de diferenca: com tres operadores na rede nao fecha; com dois, fecha, pela maior (310.000 x 1,3 x 5/4 x 1,2).
        #expect(throws: TradeRefusal.simulationUnavailable) {
            _ = try plan([scaled("drpc", 13, 10, operators: 3), scaled("publicnode", 1, 1, operators: 3)])
        }
        let built = try plan([scaled("drpc", 13, 10, operators: 2), scaled("publicnode", 1, 1, operators: 2)])
        #expect((built.transactions[1] as! EVMTransaction).gasLimit == 604_500)
        // Acima de 35%, nem com dois.
        #expect(throws: TradeRefusal.simulationUnavailable) {
            _ = try plan([scaled("drpc", 14, 10, operators: 2), scaled("publicnode", 1, 1, operators: 2)])
        }
    }

    @Test("B1: o saldo nativo que nem cobre o valor enviado na troca recusa pelo saldo, antes da simulacao, que reverteria por isso")
    func nativeBalanceBeforeSimulation() throws {
        let account = try T.account(T.testKey)
        let quote = try Self.quote(.velora, "velora-arbitrum-eth-usdc", S.arbIntent())
        let value = BigUInt(decimal: "40000000000000000")!
        let reverted = ["publicnode", "drpc"].map { source in
            TradeSimulation(source: source, calls: [TradeSimulatedCall(success: false, gasUsed: 30_000, logs: [], error: "insufficient funds")])
        }
        #expect(throws: TradeRefusal.plan(.insufficientNativeBalance(needed: value, available: value - 1))) {
            _ = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                          state: S.chainState(quote, simulations: reverted, nativeBalance: value - 1), now: S.recordedAt)
        }
    }

    @Test("Venda de nativo: so a troca, com msg.value, e a autorizacao dita 'nao precisa'")
    func nativeSell() throws {
        let account = try T.account(T.testKey)
        for (provider, name) in [(TradeProvider.velora, "velora-arbitrum-eth-usdc"), (.lifi, "lifi-arbitrum-eth-usdc"), (.de1, "de1-arbitrum-eth-usdc")] {
            let quote = try Self.quote(provider, name, S.arbIntent())
            let plan = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                                 state: S.chainState(quote), now: S.recordedAt)
            #expect(plan.transactions.count == 1, "\(provider)")
            let swap = plan.transactions[0] as! EVMTransaction
            #expect(swap.value == BigUInt(decimal: "40000000000000000")!)
            #expect(Self.line(plan, "Autorização") == "Não precisa: moeda nativa")
        }
    }

    @Test("F1 e F7: allowance exata: sem approve, e a revisao diz quanto e para quem; maior: reduzida para o exato e dito; parcial: approve do exato")
    func existingAllowance() throws {
        let account = try T.account(T.testKey)
        let quote = try Self.quote(.velora, "velora-base-usdc-eth", S.baseIntent())
        let exact = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                              state: S.chainState(quote, allowance: 100_000_000), now: S.recordedAt)
        #expect(exact.transactions.count == 1)
        let hundred = TradeText.amount(100_000_000, quote.intent.sell)
        #expect(Self.line(exact, "Autorização") == "Já existe, exata: \(hundred)")
        #expect(Self.line(exact, "Autorizado a gastar") == quote.spender.checksummed)
        // Maior que o valor (de uma troca que nao saiu, ou de outra carteira): reduzida para o exato antes da troca.
        let covered = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                                state: S.chainState(quote, allowance: 500_000_000), now: S.recordedAt)
        #expect(covered.transactions.count == 2)
        #expect((covered.transactions[0] as! EVMTransaction).data == ERC20.approve(spender: quote.spender, amount: 100_000_000))
        #expect(Self.line(covered, "Autorização") == "Exata: \(hundred), nunca ilimitada")
        #expect(Self.line(covered, "Autorização atual") == "\(TradeText.amount(500_000_000, quote.intent.sell)), reduzida para o exato")
        let unlimited = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                                  state: S.chainState(quote, allowance: .uint256Max), now: S.recordedAt)
        #expect(Self.line(unlimited, "Autorização atual") == "ilimitada, reduzida para o exato")
        let partial = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                                state: S.chainState(quote, allowance: 1), now: S.recordedAt)
        #expect(partial.transactions.count == 2)
        #expect((partial.transactions[0] as! EVMTransaction).data == ERC20.approve(spender: quote.spender, amount: 100_000_000))
    }

    @Test("USDT na Ethereum com allowance antiga: approve(0), approve exato e troca")
    func usdtZeroFirst() throws {
        let account = try T.account(T.testKey)
        let intent = try TradeIntent(owner: S.owner, sell: .token(S.ethUSDT), buy: .native(.ethereum), amountIn: 50_000_000, slippageBps: 50)
        // Calldata da Velora montada localmente para o par, com os campos que a API poe.
        let router = TradeAllowlist.router(for: .velora, on: .ethereum)!
        let expected = BigUInt(decimal: "20000000000000000")!
        let data = try VeloraCalldata.swapExactAmountIn.encodeCall([
            .address(T.address("0x000010036c0190e009a000d0fc3541100a07380a")),
            .tuple([.address(S.ethUSDT.contract), .address(TradeConstants.eeeeSentinel), .uint(50_000_000),
                    .uint(intent.minimumOut(forExpected: expected)), .uint(expected), .fixedBytes([UInt8](repeating: 7, count: 32)),
                    .address(S.owner)]),
            .uint(BigUInt(1).shiftedLeft(by: 92)), .bytes([]), .bytes([1, 2, 3, 4]),
        ])
        let proposal = TradeProposal(provider: .velora, chainID: 1, from: S.owner, to: router.address, value: 0, data: data,
                                     expectedOut: expected, spender: router.spender, gasEstimate: 200_000, routeSources: nil,
                                     reportedPriceImpactBps: nil)
        let quote = try TradeValidator.validate(proposal, intent: intent, now: S.recordedAt)
        let plan = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                             state: S.chainState(quote, allowance: 3), now: S.recordedAt)
        #expect(plan.transactions.count == 3)
        #expect((plan.transactions[0] as! EVMTransaction).data == ERC20.approve(spender: router.spender, amount: 0))
        #expect((plan.transactions[1] as! EVMTransaction).data == ERC20.approve(spender: router.spender, amount: 50_000_000))
        #expect((plan.transactions.map { ($0 as! EVMTransaction).nonce }) == [7, 8, 9])
        #expect(Self.line(plan, "Antes") == "Zerar a autorização atual (exigência do USDT)")
    }

    @Test("Simulacao: uma fonte so, recebido abaixo do minimo, outro token saindo, approval estranho")
    func simulationRefusals() throws {
        let account = try T.account(T.testKey)
        let quote = try Self.quote(.kyberSwap, "kyber-base-usdc-eth-build", S.baseIntent())
        func plan(_ simulations: [TradeSimulation]) throws -> SigningPlan {
            try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                      state: S.chainState(quote, allowance: 0, simulations: simulations), now: S.recordedAt)
        }
        let honest = S.simulation(quote, source: "a", allowance: 0)
        #expect(throws: TradeRefusal.simulationUnavailable) { try plan([honest]) }
        #expect(throws: TradeRefusal.simulationUnavailable) { try plan([honest, honest]) }

        let short = S.simulation(quote, source: "b", allowance: 0, received: quote.guaranteedOut - 1)
        #expect(throws: TradeRefusal.simulationReceivedTooLittle(found: quote.guaranteedOut - 1, required: quote.guaranteedOut)) {
            try plan([honest, short])
        }
        let weth = T.address("0x4200000000000000000000000000000000000006")
        let drain = S.simulation(quote, source: "b", allowance: 0, extraSwapLogs: [S.transferLog(weth, from: S.owner, to: S.stranger, 1)])
        #expect(throws: TradeRefusal.simulationUnexpectedTransfer(token: weth)) { try plan([honest, drain]) }
        let approval = S.simulation(quote, source: "b", allowance: 0,
                                    extraSwapLogs: [S.approvalLog(S.baseUSDC.contract, owner: S.owner, spender: S.stranger, .uint256Max)])
        #expect(throws: TradeRefusal.simulationUnexpectedApproval(token: S.baseUSDC.contract, spender: S.stranger)) { try plan([honest, approval]) }
        var reverted = S.simulation(quote, source: "b", allowance: 0)
        reverted = TradeSimulation(source: "b", calls: [reverted.calls[0], TradeSimulatedCall(success: false, gasUsed: 90_000, logs: []), reverted.calls[2]])
        #expect(throws: TradeRefusal.simulationFailed(call: 1)) { try plan([honest, reverted]) }
        // Simulou so a troca, sem o approve que o plano vai assinar.
        let noApprove = TradeSimulation(source: "b", calls: [honest.calls[1], honest.calls[2]])
        #expect(throws: TradeRefusal.simulationShape) { try plan([honest, noApprove]) }
        // F2: a troca que nao puxa o valor inteiro deixaria autorizacao valendo: a leitura final tem de dar zero.
        let left = TradeSimulation(source: "b", calls: [honest.calls[0], honest.calls[1],
            TradeSimulatedCall(success: true, gasUsed: 2_600, logs: [], returnData: [UInt8](repeating: 0, count: 31) + [7])])
        #expect(throws: TradeRefusal.simulationAllowanceLeft(found: 7)) { try plan([honest, left]) }
        // Sem a leitura final (simulacao antiga, sem o terceiro passo): forma errada, nada montado.
        let noProbe = TradeSimulation(source: "b", calls: [honest.calls[0], honest.calls[1]])
        #expect(throws: TradeRefusal.simulationShape) { try plan([honest, noProbe]) }
    }

    @Test("Pin: faceta da LI.FI e implementacao da De¹ tem de ser as compiladas")
    func routerPin() throws {
        let account = try T.account(T.testKey)
        let lifi = try Self.quote(.lifi, "lifi-base-usdc-eth", S.baseIntent())
        #expect(lifi.pinQuery == .call(data: try TradeRouterPin.facetAddressFunction.encodeCall([.fixedBytes(Array(lifi.data.prefix(4)))])))
        _ = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: lifi, state: S.chainState(lifi), now: S.recordedAt)
        #expect(throws: TradeRefusal.routerPinMismatch(found: S.stranger)) {
            try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: lifi, state: S.chainState(lifi, pin: .some(S.stranger)), now: S.recordedAt)
        }
        #expect(throws: TradeRefusal.routerPinMissing) {
            try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: lifi, state: S.chainState(lifi, pin: .some(nil)), now: S.recordedAt)
        }
        let de1 = try Self.quote(.de1, "de1-base-usdc-eth", S.baseIntent())
        #expect(de1.pinQuery == .storage(slot: TradeRouterPin.eip1967ImplementationSlot))
        #expect(throws: TradeRefusal.routerPinMismatch(found: S.stranger)) {
            try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: de1, state: S.chainState(de1, pin: .some(S.stranger)), now: S.recordedAt)
        }
        let kyber = try Self.quote(.kyberSwap, "kyber-base-usdc-eth-build", S.baseIntent())
        #expect(kyber.pinQuery == .none)
    }

    @Test("Recusas do plano: outra conta, cotacao vencida, risco sem confirmacao, saldos")
    func planRefusals() throws {
        let account = try T.account(T.testKey)
        let other = try T.account("4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318")
        let quote = try Self.quote(.velora, "velora-base-usdc-eth", S.baseIntent())
        #expect(throws: TradeRefusal.ownerMismatch) {
            try TradePlanner.planSwap(walletID: Self.wallet, account: other, quote: quote, state: S.chainState(quote), now: S.recordedAt)
        }
        #expect(throws: TradeRefusal.quoteExpired) {
            try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote, state: S.chainState(quote),
                                      now: S.recordedAt.addingTimeInterval(61))
        }
        #expect(throws: TradeRefusal.insufficientTokenBalance(needed: 100_000_000, available: 99_999_999)) {
            try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                      state: S.chainState(quote, balance: 99_999_999), now: S.recordedAt)
        }
        #expect(throws: TradeRefusal.self) {
            try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote,
                                      state: S.chainState(quote, nativeBalance: 1), now: S.recordedAt)
        }
        let risky = try TradeValidator.validate(S.with(S.proposal(.velora, "velora-base-usdc-eth"), impact: .some(700)),
                                                intent: S.baseIntent(), now: S.recordedAt)
        #expect(throws: TradeRefusal.riskNotConfirmed) {
            try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: risky, state: S.chainState(risky), now: S.recordedAt)
        }
        let confirmed = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: risky, state: S.chainState(risky),
                                                  riskConfirmed: true, now: S.recordedAt)
        #expect(confirmed.review.warnings == [.highPriceImpact(percent: 7, loss: nil)])
        #expect(Self.line(confirmed, "Impacto no preço") == "7%")
    }

    @Test("Taxa do provedor na revisao: LI.FI mostra os 0,25 USDC, Velora explica a sobra")
    func providerFeeLines() throws {
        let account = try T.account(T.testKey)
        let lifi = try Self.quote(.lifi, "lifi-base-usdc-eth", S.baseIntent())
        let lifiPlan = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: lifi, state: S.chainState(lifi), now: S.recordedAt)
        #expect(Self.line(lifiPlan, "Taxa do provedor") == "0,25\u{00A0}USDC para a LI.FI, já descontada do mínimo")
        let velora = try Self.quote(.velora, "velora-base-usdc-eth", S.baseIntent())
        let veloraPlan = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: velora, state: S.chainState(velora), now: S.recordedAt)
        #expect(Self.line(veloraPlan, "Taxa do provedor")?.contains("Velora") == true)
    }

    @Test("Etapa de uma divisao: a revisao diz que as transacoes sao independentes")
    func splitStep() throws {
        let account = try T.account(T.testKey)
        let quote = try Self.quote(.kyberSwap, "kyber-base-usdc-eth-build", S.baseIntent())
        let plan = try TradePlanner.planSwap(walletID: Self.wallet, account: account, quote: quote, state: S.chainState(quote),
                                             split: TradeSplitStep(index: 0, count: 2, shareBps: 6_000), now: S.recordedAt)
        #expect(Self.line(plan, "Divisão") == "Etapa 1 de 2: 60% do valor")
        #expect(Self.line(plan, "Transações independentes")?.contains("Não existe desfazer") == true)
    }
}
