import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburChains
@testable import EscaliburEngines
@testable import EscaliburNetwork

private typealias F = SolanaEngineFixtures

/// O motor de troca da Solana contra propostas gravadas da Jupiter (taker = chave de
/// teste), tabelas lidas da cadeia e o `SolanaSwapPlanner` de verdade.
@Suite("Solana: motor de troca")
struct SolanaTradeEngineTests {
    let wallet = UUID()
    /// Saldo sintetico da chave de teste: 2 SOL.
    static let balance = BigUInt(2_000_000_000)

    /// O oraculo das gravacoes: 1 SOL por uns 121,6 dolares, o preco que a Jupiter cotou.
    static let prices = FakeOracle(prices: ["solana": "121.6", "usd-coin": "1"])

    func engine(prices: FakeOracle = prices) async throws -> (SolanaTradeEngine, RecordedSolanaNetwork, SolanaTransferBook) {
        let network = try RecordedSolanaNetwork(balance: Self.balance)
        await network.setSwapAsset(try F.usdcSwapAsset())
        await network.setTables(try F.tables())
        await network.setProposal(try F.proposal("jupiter-build-sol-usdc"))
        await network.setProposal(try F.proposal("jupiter-build-usdc-sol"))
        let book = SolanaTransferBook(resendInterval: 0, expiryFloor: 0)
        return (SolanaTradeEngine(network: network, book: book, prices: prices), network, book)
    }

    /// As contas de token da chave de teste para cada proposta gravada: sem conta de
    /// USDC (compra), ou com 7 USDC (venda).
    func accounts(sellingUSDC: Bool) throws -> SolanaSwapAccounts {
        let rent = try F.rent("rpc-rent-165")
        guard sellingUSDC else { return SolanaSwapAccounts(source: nil, destination: .missing, destinationRentMinimum: rent, wrappedSOLRentMinimum: rent) }
        let owner = try F.testKey()
        let source = SolanaTokenAccountState(
            address: try SolanaAssociatedToken.address(owner: owner, mint: F.usdcMint, tokenProgram: .token), program: .token, mint: F.usdcMint,
            owner: owner, amount: BigUInt(7_000_000), isFrozen: false
        )
        return SolanaSwapAccounts(source: source, destination: .missing, destinationRentMinimum: rent, wrappedSOLRentMinimum: rent)
    }

    /// Os pedidos das duas propostas gravadas: 0,05 SOL por USDC a 0,5%, e 5 USDC por SOL a 1%.
    func solToUSDC(amount: BigUInt = BigUInt(50_000_000), slippage: Int = 50, chain: Chain = .solana) throws -> TradeRequest {
        TradeRequest(walletID: wallet, chain: chain, account: F.account(try F.testKey()), sell: F.sol, buy: F.usdc, amountIn: amount, slippageBasisPoints: slippage)
    }

    func usdcToSOL() throws -> TradeRequest {
        TradeRequest(walletID: wallet, chain: .solana, account: F.account(try F.testKey()), sell: F.usdc, buy: F.sol, amountIn: BigUInt(5_000_000), slippageBasisPoints: 100)
    }

    func message(_ body: () async throws -> some Any) async -> String? {
        do {
            _ = try await body()
            return nil
        } catch let SendEngineError.message(text) {
            return text
        } catch {
            Issue.record("erro sem traducao: \(error)")
            return nil
        }
    }

    /// A mesma proposta com outros numeros no JSON, sem mexer nos bytes da rota.
    static func with(_ p: SolanaSwapProposal, outAmount: UInt64? = nil, threshold: UInt64? = nil, impact: Double?? = nil) -> SolanaSwapProposal {
        SolanaSwapProposal(
            provider: p.provider, inputMint: p.inputMint, outputMint: p.outputMint, inAmount: p.inAmount, outAmount: outAmount ?? p.outAmount,
            otherAmountThreshold: threshold ?? p.otherAmountThreshold, slippageBps: p.slippageBps, priceImpactPercent: impact ?? p.priceImpactPercent,
            computeBudgetInstructions: p.computeBudgetInstructions, setupInstructions: p.setupInstructions, swapInstruction: p.swapInstruction,
            cleanupInstruction: p.cleanupInstruction, otherInstructions: p.otherInstructions, tipInstruction: p.tipInstruction,
            lookupTableAddresses: p.lookupTableAddresses
        )
    }

    /// A proposta SOL -> USDC gravada com o valor cotado rebaixado nos bytes da rota
    /// (`shared_accounts_route_v2`: discriminante, id u8, in u64, cotado u64) e no JSON,
    /// coerente: a mesma rota, com um minimo menor que o da cotacao.
    static func lowered(_ p: SolanaSwapProposal, by delta: UInt64) -> SolanaSwapProposal {
        let quoted = p.outAmount - delta
        var data = p.swapInstruction.data
        for (index, byte) in quoted.littleEndianByteArray.enumerated() { data[17 + index] = byte }
        let swap = SolanaInstruction(programID: p.swapInstruction.programID, accounts: p.swapInstruction.accounts, data: data)
        return SolanaSwapProposal(
            provider: p.provider, inputMint: p.inputMint, outputMint: p.outputMint, inAmount: p.inAmount, outAmount: quoted,
            otherAmountThreshold: JupiterRoute.minimumOut(quoted: quoted, slippageBps: p.slippageBps), slippageBps: p.slippageBps,
            priceImpactPercent: p.priceImpactPercent, computeBudgetInstructions: p.computeBudgetInstructions, setupInstructions: p.setupInstructions,
            swapInstruction: swap, cleanupInstruction: p.cleanupInstruction, otherInstructions: p.otherInstructions, tipInstruction: p.tipInstruction,
            lookupTableAddresses: p.lookupTableAddresses
        )
    }

    // MARK: Cotacao

    @Test("Cotacao SOL -> USDC: o minimo e a formula da rota sobre o cotado, sem pedir o /build com o dono")
    func quoteSOLToUSDC() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let before = Date()
        let quote = try await engine.quote(try solToUSDC())
        // Da proposta gravada: 6.080.466 cotados a 0,5%. O minimo e calculado dos bytes
        // da rota compilada: q - piso(q * 50 / 10000).
        #expect(quote.amountIn == BigUInt(50_000_000))
        #expect(quote.expectedOut == BigUInt(6_080_466))
        #expect(quote.minimumOut == BigUInt(JupiterRoute.minimumOut(quoted: 6_080_466, slippageBps: 50)))
        #expect(quote.minimumOut == BigUInt(6_050_064))
        #expect(quote.sell == F.sol && quote.buy == F.usdc)
        #expect(quote.legs == [TradeQuote.Leg(provider: "Jupiter", fraction: 1, amountIn: BigUInt(50_000_000), expectedOut: BigUInt(6_080_466))])
        #expect(quote.providersCompared == 1 && quote.alternatives.isEmpty && !quote.needsApproval)
        #expect(quote.priceImpactPercent == 0)
        #expect(quote.expiresAt > before && quote.expiresAt <= Date().addingTimeInterval(SolanaTradeEngine.quoteLifetime))
        #expect(quote.providerFeeNote?.contains("Sem taxa da Escalibur") == true)
        // C11: a cotacao vai ao /quote, sem o endereco do dono; nenhum /build (que leva o dono) foi pedido.
        #expect(await network.quoteRequests == 1)
        #expect(await network.requestedRouteLimits.isEmpty)
    }

    @Test("Regressao A2: sem preco de referencia, SOL por USDC recusa na cotacao e no plano; longe demais cota com o aviso (09/12/2026)")
    func referenceRequired() async throws {
        let (blind, network, _) = try await engine(prices: FakeOracle(prices: nil))
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let text = await message { try await blind.quote(try solToUSDC()) }
        #expect(text == SolanaEngineMessages.text(.noPriceReference))

        // Longe demais (6,45% abaixo): a cotacao ja nao recusa; leva o desvio para o aviso e o aceite (decisao do dono).
        let (far, farNetwork, _) = try await engine(prices: FakeOracle(prices: ["solana": "130", "usd-coin": "1"]))
        await farNetwork.setSwapAccounts(try accounts(sellingUSDC: false))
        let farQuote = try await far.quote(try solToUSDC())
        #expect(farQuote.belowMarketBps == 645 && TradeMarketGap.band(farQuote.belowMarketBps) == .warn)

        // O plano pede a referencia de novo e a entrega ao planejador.
        let (engine, recorded, _) = try await engine()
        await recorded.setSwapAccounts(try accounts(sellingUSDC: false))
        let quote = try await engine.quote(try solToUSDC())
        _ = try await engine.plan(try solToUSDC(), quote: quote)
        #expect(await recorded.references.last?.oracleOut == BigUInt(6_080_000))
    }

    @Test("Cotacao USDC -> SOL (route_v2): minimo garantido dos bytes")
    func quoteUSDCToSOL() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: true))
        let quote = try await engine.quote(try usdcToSOL())
        #expect(quote.expectedOut == BigUInt(41_123_821))
        #expect(quote.minimumOut == BigUInt(JupiterRoute.minimumOut(quoted: 41_123_821, slippageBps: 100)))
    }

    @Test("Minimo anunciado pela Jupiter diferente da formula da rota: a cotacao recusa em vez de mostrar; no plano, os bytes mandam")
    func advertisedNumbers() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let recorded = try F.proposal("jupiter-build-sol-usdc")
        // O /quote promete 1 a mais que a formula da rota garante.
        await network.setProposal(Self.with(recorded, threshold: recorded.otherAmountThreshold + 1))
        #expect(await message { try await engine.quote(try solToUSDC()) } == SolanaEngineMessages.routeRefused)
        await network.setProposal(Self.with(recorded, outAmount: recorded.outAmount + 1))
        #expect(await message { try await engine.quote(try solToUSDC()) } == SolanaEngineMessages.routeRefused)
        // Cotacao honesta, mas o /build do plano anuncia mais do que os bytes garantem: o plano recusa.
        await network.setProposal(recorded)
        let quote = try await engine.quote(try solToUSDC())
        await network.setProposal(Self.with(recorded, threshold: recorded.otherAmountThreshold + 1))
        #expect(await message { try await engine.plan(try solToUSDC(), quote: quote) } == SolanaEngineMessages.routeRefused)
    }

    @Test("Mensagem grande demais para um pacote: o plano pede rota com menos contas")
    func routeLadder() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        await network.setTablesTooSmallOnFirstProposal()
        let quote = try await engine.quote(try solToUSDC())
        #expect(await network.requestedRouteLimits.isEmpty)
        _ = try await engine.plan(try solToUSDC(), quote: quote)
        #expect(await network.requestedRouteLimits == [nil, 40])
        #expect(quote.minimumOut == BigUInt(6_050_064))
    }

    @Test("S1: conta gravavel da rota que antes e do dono: pede rota menor e, sem outra, recusa; sem o estado de antes em duas fontes, recusa")
    func routeAccountsBefore() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let owner = try F.testKey()
        let proposal = try F.proposal("jupiter-build-sol-usdc")
        let ata = try SolanaAssociatedToken.address(owner: owner, mint: F.usdcMint, tokenProgram: .token)
        let wrapped = try SolanaAssociatedToken.address(owner: owner, mint: SolanaWrappedSOL.mint, tokenProgram: .token)
        let third = try #require(proposal.swapInstruction.accounts.first { $0.isWritable && ![owner, ata, wrapped].contains($0.publicKey) }?.publicKey)
        let bonk = try SolanaPublicKey(base58: "DezXAZ8z7PnrnRJjz3wXBoRgixCa6xjnB7YaB1pPB263")
        // A conta e do dono ANTES da transacao (a rota a fecharia ou entregaria la dentro: o estado final nao mostraria).
        await network.setRouteAccount(SolanaAccountSnapshot(
            address: third, exists: true, lamports: 2_039_280, programOwner: SolanaProgramID.token, tokenMint: bonk, tokenOwner: owner, tokenAmount: 5
        ))
        let quote = try await engine.quote(try solToUSDC())
        let text = await message { try await engine.plan(try solToUSDC(), quote: quote) }
        #expect(text == "A rota desta troca mexe em outra conta de token sua. Troca bloqueada. Nada foi assinado.")
        // Antes de recusar, pediu rotas com menos contas.
        #expect(await network.requestedRouteLimits == [nil, 40, 28])
        // As duas fontes sem acordo sobre o estado de antes: nada e montado.
        await network.setRouteAccountsFail(true)
        #expect(await message { try await engine.plan(try solToUSDC(), quote: quote) } != nil)
    }

    @Test("Tabela de enderecos sem dois RPCs concordando: o plano falha, sem aceitar resposta unica")
    func lookupConsensus() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let quote = try await engine.quote(try solToUSDC())
        await network.setTables([])
        let text = await message { try await engine.plan(try solToUSDC(), quote: quote) }
        #expect(text?.hasPrefix("Os provedores da rede Solana não concordaram") == true)
    }

    @Test("Pedido fora do contrato: tolerancia acima do teto ou negativa, mesmo ativo, valor zero, outra rede")
    func refusedRequests() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let slippage = SolanaEngineMessages.text(SolanaEngineProblem.slippageOutOfRange)
        #expect(await message { try await engine.quote(try solToUSDC(slippage: 1_001)) } == slippage)
        #expect(await message { try await engine.quote(try solToUSDC(slippage: -1)) } == slippage)
        #expect(await message { try await engine.quote(try solToUSDC(amount: BigUInt())) } == "Digite um valor maior que zero.")
        let same = TradeRequest(walletID: wallet, chain: .solana, account: F.account(try F.testKey()), sell: F.usdc, buy: F.usdc, amountIn: BigUInt(1), slippageBasisPoints: 50)
        #expect(await message { try await engine.quote(same) } == "Escolha dois ativos diferentes para trocar.")
        #expect(await message { try await engine.quote(try solToUSDC(chain: .ethereum)) } == SolanaEngineMessages.text(SolanaEngineProblem.wrongChain))
    }

    @Test("Token da lista com casas trocadas na rede: a cotacao recusa")
    func unverifiedQuote() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        await network.setSwapAsset(try F.usdcSwapAsset(decimals: 9))
        #expect(await message { try await engine.quote(try solToUSDC()) } == SolanaEngineMessages.text(SolanaEngineProblem.tokenNotVerified))
    }

    // MARK: Plano

    @Test("Plano: outra proposta, montada, simulada e presa ao minimo que a cotacao mostrou")
    func plan() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let request = try solToUSDC()
        let quote = try await engine.quote(request)
        let plan = try await engine.plan(request, quote: quote)
        expectIntent(plan, request, quote)
        #expect(await network.shownMinimums == [quote.minimumOut])
        #expect(plan.review.kind == .swap && plan.chain == .solana && plan.walletID == wallet)
        #expect(plan.review.lines.first { $0.label == "Sai" }?.value == "0,05 SOL")
        #expect(plan.review.lines.contains { $0.label == "Escalibur" && $0.value == "Sem taxa da Escalibur" })
        let transaction = try #require(plan.transactions.first as? SolanaTransaction)
        #expect(transaction.signer == (try F.testKey()) && transaction.message.version == .v0)
    }

    @Test("Plano: proposta que garante menos que a tela mostrou e trocada por outra; nunca aceita menos")
    func planBelowShown() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let request = try solToUSDC()
        let quote = try await engine.quote(request)
        let lower = Self.lowered(try F.proposal("jupiter-build-sol-usdc"), by: 200)
        #expect(BigUInt(JupiterRoute.minimumOut(quoted: lower.outAmount, slippageBps: 50)) < quote.minimumOut)

        // Primeira proposta abaixo do mostrado, a segunda volta ao preco da cotacao.
        await network.queuePlanProposals([lower])
        let plan = try await engine.plan(request, quote: quote)
        expectIntent(plan, request, quote)
        #expect(await network.shownMinimums == [quote.minimumOut, quote.minimumOut])
        #expect(plan.review.lines.first { $0.label == "Entra, no mínimo" }?.value == "6,050064 USDC")

        // Todas abaixo: o preco mudou de verdade, e o dono fica sabendo.
        await network.queuePlanProposals(Array(repeating: lower, count: SolanaTradeEngine.planAttempts))
        let text = await message { try await engine.plan(request, quote: quote) }
        #expect(text?.hasPrefix("O preço mudou desde a cotação") == true)
    }

    @Test("Plano recusa cotacao de outra troca e cotacao vencida")
    func planQuoteChecks() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let quote = try await engine.quote(try solToUSDC())
        #expect(await message { try await engine.plan(try solToUSDC(amount: BigUInt(40_000_000)), quote: quote) }
            == SolanaEngineMessages.text(SolanaEngineProblem.quoteMismatch))
        let old = TradeQuote(
            sell: quote.sell, buy: quote.buy, amountIn: quote.amountIn, expectedOut: quote.expectedOut, minimumOut: quote.minimumOut,
            priceImpactPercent: quote.priceImpactPercent, networkFees: [], providerFeeNote: nil, legs: quote.legs, alternatives: [],
            providersCompared: 1, needsApproval: false, expiresAt: Date().addingTimeInterval(-1)
        )
        #expect(await message { try await engine.plan(try solToUSDC(), quote: old) } == SolanaEngineMessages.text(SolanaEngineProblem.quoteExpired))
        #expect(await network.shownMinimums.isEmpty)
    }

    /// Os avisos de impacto no preco da revisao.
    static func impactWarnings(_ plan: SigningPlan) -> [PlanReview.Warning] {
        plan.review.warnings.filter { if case .highPriceImpact = $0 { true } else { false } }
    }

    @Test("Impacto a partir de 15% (09/12/2026): sem o aceite o plano recusa; com o aceite do impacto visto sai, com o minimo de sempre; a rota que piora mais de 1 ponto, ou o aceite de outra faixa, recusa")
    func severeImpactNeedsAcceptance() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let recorded = try F.proposal("jupiter-build-sol-usdc")
        // Impacto gravado (0%) trocado por 20%.
        await network.setProposal(Self.with(recorded, impact: .some(20)))
        let quote = try await engine.quote(try solToUSDC())
        #expect(PriceImpact.level(quote.priceImpactPercent) == .severe && quote.severeImpactBps == 2_000)
        #expect(quote.severeImpactLoss == TradeMarketGap.loss(expectedOut: quote.expectedOut, deviationBps: 2_000))
        #expect(await message { try await engine.plan(try solToUSDC(), quote: quote) }
            == "O impacto no preço desta troca é alto. Marque que entende para trocar.")
        // O aceite do impacto visto: o plano sai, preso ao minimo que a tela mostrou.
        var request = try solToUSDC()
        request.acceptedPriceImpactBps = PriceImpact.acceptedBps(accepted: quote.priceImpactPercent, current: quote.priceImpactPercent)
        #expect(request.acceptedPriceImpactBps == 2_000)
        let plan = try await engine.plan(request, quote: quote)
        expectIntent(plan, request, quote)
        // A revisao repete o aviso vermelho, com a perda medida pelo motor na rota montada do plano (09/12/2026).
        #expect(Self.impactWarnings(plan) == [.highPriceImpact(percent: 20, loss: quote.severeImpactLoss)] && quote.severeImpactLoss != nil)
        #expect(await network.shownMinimums.last == quote.minimumOut)
        // A rota montada agora com 20,5%: dentro de 1 ponto, sai.
        await network.setProposal(Self.with(recorded, impact: .some(20.5)))
        let requoted = try await engine.plan(request, quote: quote)
        // A revisao leva o impacto e a perda da rota montada agora, nao os da cotacao vista.
        let requotedLoss = try #require(TradeImpactGap.loss(expectedOut: quote.expectedOut, impactBps: 2_050))
        #expect(Self.impactWarnings(requoted) == [.highPriceImpact(percent: 20.5, loss: requotedLoss)] && requotedLoss != quote.severeImpactLoss)
        // Com 21,5%: mais de 1 ponto pior que o aceito, recusa.
        await network.setProposal(Self.with(recorded, impact: .some(21.5)))
        #expect(await message { try await engine.plan(request, quote: quote) }
            == "O impacto no preço subiu desde a cotação. Atualize a cotação e confirme de novo.")
        // O aceite dado na faixa de 5% a 15% nao cobre a faixa vermelha.
        await network.setProposal(Self.with(recorded, impact: .some(20)))
        request.acceptedPriceImpactBps = 1_000
        #expect(await message { try await engine.plan(request, quote: quote) }
            == "O impacto no preço subiu desde a cotação. Atualize a cotação e confirme de novo.")
        // A cotacao vista a 10% (sem aceite da faixa vermelha) cuja rota montada passa de 15%: recusa.
        await network.setProposal(Self.with(recorded, impact: .some(10)))
        let calm = try await engine.quote(try solToUSDC())
        #expect(PriceImpact.level(calm.priceImpactPercent) == .confirm)
        // Abaixo de 15%, a revisao leva o aviso de sempre, sem a perda.
        #expect(Self.impactWarnings(try await engine.plan(try solToUSDC(), quote: calm)) == [.highPriceImpact(percent: 10, loss: nil)])
        await network.setProposal(Self.with(recorded, impact: .some(16)))
        #expect(await message { try await engine.plan(try solToUSDC(), quote: calm) }
            == "O impacto no preço subiu desde a cotação. Atualize a cotação e confirme de novo.")
    }

    @Test("Abaixo do preco de mercado (09/12/2026, como na EVM): a cotacao leva o desvio; o plano recusa sem o aceite, sai com ele e repete o aviso; o desvio que piora derruba o aceite")
    func belowMarketNeedsAcceptance() async throws {
        let (engine, network, book) = try await engine(prices: FakeOracle(prices: ["solana": "130", "usd-coin": "1"]))
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let quote = try await engine.quote(try solToUSDC())
        let deviation = try #require(quote.belowMarketBps)
        #expect(deviation == 645 && !quote.unanchored)
        #expect(await message { try await engine.plan(try solToUSDC(), quote: quote) }
            == "Esta cotação está abaixo do preço de mercado. Marque que entende para trocar.")
        var request = try solToUSDC()
        request.acceptedBelowMarketBps = deviation
        let plan = try await engine.plan(request, quote: quote)
        expectIntent(plan, request, quote)
        #expect(plan.review.warnings.contains(.belowMarket(bps: 645, loss: nil)))
        #expect(await network.shownMinimums.last == quote.minimumOut)
        // O aceite mais de 1 ponto melhor que o desvio visto nao cobre.
        request.acceptedBelowMarketBps = deviation - 150
        #expect(await message { try await engine.plan(request, quote: quote) }
            == "A diferença para o preço de mercado mudou desde a cotação. Atualize a cotação e confira de novo.")
        // No plano a referencia andou: a mesma rota fica 8,4% abaixo (mais de 1 ponto pior que o aceito), recusa.
        request.acceptedBelowMarketBps = deviation
        let later = SolanaTradeEngine(network: network, book: book, prices: FakeOracle(prices: ["solana": "132.8", "usd-coin": "1"]))
        #expect(await message { try await later.plan(request, quote: quote) }
            == "A diferença para o preço de mercado mudou desde a cotação. Atualize a cotação e confira de novo.")
        // Dentro da margem (6,45% para 7,2%), sai.
        let near = SolanaTradeEngine(network: network, book: book, prices: FakeOracle(prices: ["solana": "131", "usd-coin": "1"]))
        _ = try await near.plan(request, quote: quote)
        // A faixa vermelha (20% abaixo): o aviso com a perda; o aceite da faixa de aviso nao cobre.
        let (red, redNetwork, _) = try await self.engine(prices: FakeOracle(prices: ["solana": "152", "usd-coin": "1"]))
        await redNetwork.setSwapAccounts(try accounts(sellingUSDC: false))
        let severe = try await red.quote(try solToUSDC())
        #expect(TradeMarketGap.band(severe.belowMarketBps) == .severe && (severe.belowMarketLoss ?? 0) > 0)
        var redRequest = try solToUSDC()
        redRequest.acceptedBelowMarketBps = 1_400
        #expect(await message { try await red.plan(redRequest, quote: severe) }
            == "A diferença para o preço de mercado mudou desde a cotação. Atualize a cotação e confira de novo.")
        redRequest.acceptedBelowMarketBps = severe.belowMarketBps
        let redPlan = try await red.plan(redRequest, quote: severe)
        #expect(redPlan.review.warnings.contains { if case .belowMarket(_, let loss?) = $0 { loss > 0 } else { false } })
    }

    @Test("Plano: casas do token vendido trocadas na rede mudariam o valor da revisao; recusa")
    func soldDecimals() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: true))
        let request = try usdcToSOL()
        let quote = try await engine.quote(request)
        // Entre a cotacao e o plano, a rede passa a dizer 9 casas para o USDC: a revisao
        // mostraria "Sai 0,005 USDC" para 5 USDC.
        await network.setSwapAsset(try F.usdcSwapAsset(decimals: 9))
        #expect(await message { try await engine.plan(request, quote: quote) } == SolanaEngineMessages.text(SolanaEngineProblem.planMismatch))
    }

    @Test("Plano: token comprado com casas trocadas vira token fora da lista; recusa")
    func boughtUnverified() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let request = try solToUSDC()
        let quote = try await engine.quote(request)
        await network.setSwapAsset(try F.usdcSwapAsset(decimals: 9))
        #expect(await message { try await engine.plan(request, quote: quote) } == SolanaEngineMessages.text(SolanaEngineProblem.tokenNotVerified))
    }

    // MARK: Transmissao

    @Test("Envio da troca: os bytes do plano, o id calculado aqui e o prazo do plano")
    func submit() async throws {
        let (engine, network, book) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let request = try solToUSDC()
        let plan = try await engine.plan(request, quote: try await engine.quote(request))
        let signed = try F.sign(plan)
        let ids = try await engine.submit([signed], plan: plan)
        #expect(ids == [signed.id])
        #expect(await network.sent == [signed])
        let transaction = try #require(plan.transactions.first as? SolanaTransaction)
        #expect(await book.transfer(signed.id)?.lastValidBlockHeight == transaction.lastValidBlockHeight)

        // Uma transacao valida do mesmo dono, mas de outro plano (um envio de SOL): nao sai
        // com este plano.
        let owner = SolanaOwner(path: DefaultPaths.path(for: .solana), publicKey: try F.testKey())
        let otherPlan = try SolanaPlanner.planSendSOL(
            walletID: wallet, owner: owner, to: F.exchange.base58, lamports: BigUInt(10_000_000), destination: .system(lamports: BigUInt(1)),
            network: try F.state(balance: Self.balance)
        )
        // Auditoria de 19/12/2026, M1: nada foi entregue a provedor nenhum, e o motor diz isso (`TradeRefusedForSure`).
        let refused = TradeRefusedForSure(reason: SolanaEngineMessages.text(SolanaEngineProblem.signedMismatch))
        await #expect(throws: refused) { _ = try await engine.submit([try F.sign(otherPlan)], plan: plan) }
        await #expect(throws: refused) { _ = try await engine.submit([], plan: plan) }
        #expect(await network.sent == [signed])
    }

    @Test("Auditoria de 19/12/2026, M1: a simulacao recusada por todos e recusa certa; o blockhash e o silencio seguem incertos")
    func submitRefusals() async throws {
        let (engine, network, _) = try await engine()
        await network.setSwapAccounts(try accounts(sellingUSDC: false))
        let request = try solToUSDC()
        let plan = try await engine.plan(request, quote: try await engine.quote(request))
        let signed = try F.sign(plan)
        let simulated = "Transaction simulation failed: Error processing Instruction 3: custom program error: 0x1771"
        for proven in [SolanaBroadcastError.preflightFailed(simulated), .wrongChain, .malformedTransaction] {
            await network.setSendError(proven)
            await #expect(throws: TradeRefusedForSure(reason: SolanaEngineMessages.text(proven)), "\(proven)") {
                _ = try await engine.submit([signed], plan: plan)
            }
        }
        for unsure in [SolanaBroadcastError.preflightFailed("Transaction simulation failed: Blockhash not found"),
                       .preflightUnconfirmed(simulated), .rejected(["a": "timeout"])] {
            await network.setSendError(unsure)
            #expect(await message { try await engine.submit([signed], plan: plan) } == SolanaEngineMessages.text(unsure), "\(unsure)")
        }
    }

    @Test("Ordem limite fica de fora na v1, dita como fato")
    func limitOrders() async throws {
        let (engine, _, _) = try await engine()
        #expect(!engine.supportsLimitOrders)
        #expect(!engine.limitCustodyNote.contains("—") && !engine.limitCustodyNote.contains("–"))
        let order = LimitOrderRequest(
            walletID: wallet, chain: .solana, account: F.account(try F.testKey()), sell: F.sol, buy: F.usdc, amountIn: BigUInt(1),
            minimumOut: BigUInt(1), validFor: 3600
        )
        #expect(await message { try await engine.planLimitOrder(order) } == SolanaEngineMessages.text(SolanaEngineProblem.limitOrdersUnavailable))
        // Sem ordem limite, sem lista de ordens abertas nem cancelamento: o motor diz que
        // nao existe nesta rede, e a tela nao oferece tentar de novo.
        await #expect(throws: SendEngineError.unavailable("Ordens limite ainda não estão disponíveis nesta rede.")) {
            _ = try await engine.openOrders(account: F.account(try F.testKey()))
        }
    }
}
