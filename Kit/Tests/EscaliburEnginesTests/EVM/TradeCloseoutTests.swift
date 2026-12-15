import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines

/// O fecho da troca de 08/12/2026: uma fonte de simulacao sozinha nao planta taxa nem rebaixa o minimo (M1), a divisao
/// passa pelas mesmas travas (M2), a troca de ordem limite casa a ordem nova pelo id (M3), e a cotacao abaixo do preco
/// de mercado vira aviso e aceite, sem recusa por preco (decisao do dono).
@Suite("Fecho da troca: simulacao, divisao, troca de ordem e preco de mercado")
struct TradeCloseoutTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness

    static func simulations(_ quote: ValidatedTradeQuote, _ parts: [(String, UInt64)]) -> [TradeSimulation] {
        parts.map { F.simulation(quote, allowance: 0, source: $0.0, receivedBps: $0.1) }
    }

    // MARK: M1

    @Test("M1: o recebido simulado so vale com duas fontes diferentes fechando em 10 bps, e vale o MAIOR; uma fonte 9,9% menor nao decide nada")
    func receiptNeedsAgreement() throws {
        let quote = try F.validated(.velora)
        let request = TradePlanner.simulationRequest(for: quote, currentAllowance: 0)
        func received(_ parts: [(String, UInt64)]) -> BigUInt? {
            TradeSimulationReceipt.received(Self.simulations(quote, parts), request: request, quote: quote)
        }
        #expect(received([("publicnode", 10_000), ("drpc", 10_000)]) == quote.expectedOut)
        // Uma fonte mente para baixo: antes valia o menor, e a "taxa" de 9,9% era plantada.
        #expect(received([("publicnode", 10_000), ("drpc", 9_010)]) == nil)
        #expect(received([("publicnode", 10_000), ("drpc", 9_980)]) == nil)
        // Dentro da faixa: o maior.
        #expect(received([("publicnode", 9_995), ("drpc", 10_000)]) == quote.expectedOut)
        // Uma fonte so, ou a mesma duas vezes: nada.
        #expect(received([("publicnode", 10_000)]) == nil)
        #expect(received([("publicnode", 10_000), ("publicnode", 10_000)]) == nil)
        #expect(TradeSimulationReceipt.agreed([10_000, 9_990]) == 10_000)
        #expect(TradeSimulationReceipt.agreed([10_000, 9_989]) == nil)
    }

    @Test("M1: a perda achada na simulacao exige as duas fontes de acordo; com os dois tokens fora da lista nao e atribuida a nenhum")
    func unmeasuredFeeNeedsTwoSources() throws {
        let quote = try F.validated(.velora)
        let request = TradePlanner.simulationRequest(for: quote, currentAllowance: 0)
        let unlisted = TransferFeeEngineTests.unlisted
        let context = try TransferFeeEngineTests.context(sell: F.usdc, buy: unlisted)
        func found(_ parts: [(String, UInt64)], _ context: EVMTradeContext) -> EVMTradeEngine.EVMUnmeasuredTransferFee? {
            EVMTradeEngine.unmeasuredFee(Self.simulations(quote, parts), request: request, quote: quote, context: context, chain: .base)
        }
        let both = try #require(found([("publicnode", 9_600), ("drpc", 9_600)], context))
        let contract = try EVMAddress("0x1234567890abcdef1234567890abcdef12345678")
        #expect(both.bps == 400 && both.token == contract)
        // O cenario da revisao: um dos dois RPCs devolve 9,9% a menos. Nada e achado, nada e guardado.
        #expect(found([("publicnode", 10_000), ("drpc", 9_010)], context)?.bps == nil)
        #expect(found([("drpc", 9_010)], context)?.bps == nil)
        // A perda e a MENOR (o maior recebido): 9.600 e 9.605 fecham, e valem os 395 bps.
        #expect(found([("publicnode", 9_600), ("drpc", 9_605)], context)?.bps == 395)
        let other = Asset(chainID: Chain.base.id, kind: .token(contract: "0xabcdefabcdefabcdefabcdefabcdefabcdefabcd"), symbol: "OUTRO", name: "Outro",
                          decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)
        let twoUnlisted = try #require(found([("publicnode", 9_600), ("drpc", 9_600)], try TransferFeeEngineTests.context(sell: other, buy: unlisted)))
        #expect(twoUnlisted.token == nil && twoUnlisted.bps == 400)
    }

    @Test("M1: fontes de simulacao que nao fecham no recebido: o plano nao sai (recusa por leitura), e nada e rebaixado")
    func disagreeingSourcesRefuse() async throws {
        let state = FakeTradeChain()
        let engine = H.engine(state: state, sources: try H.sources(EVMCallCounter()), transport: try H.baseTransport())
        let request = try F.request(acceptsUnanchored: true)
        let quote = try await engine.quote(request)
        await state.setReceived(source: "drpc", bps: 9_970)
        await #expect(throws: SendEngineError.message("A simulação da troca não está disponível agora, e sem ela a carteira não troca. Tente de novo em instantes.")) {
            _ = try await engine.plan(request, quote: quote)
        }
    }

    @Test("M1: a perda guardada da simulacao vale so para o par, leva a marca da origem, pede aceite em qualquer valor, e a sonda nova que mede zero a apaga")
    func simulatedLossNeedsConsent() async throws {
        let context = try TransferFeeEngineTests.context(sell: F.usdc, buy: TransferFeeEngineTests.unlisted)
        let token = try EVMAddress("0x1234567890abcdef1234567890abcdef12345678")
        let state = FakeTradeChain()
        await state.setFeeReadings([.measured(buyBps: 100, sellBps: 100), .measured(buyBps: 0, sellBps: 0)])
        let engine = try TransferFeeEngineTests.engine(state)
        await engine.services.simulatedFees.store(.measured(buyBps: 400, sellBps: 400), key: EVMTradeEngine.simulatedFeeKey(token, intent: context.intent))
        let fee = try #require(try await engine.transferFee(context, fresh: true))
        #expect(fee.buyBps == 400 && fee.fromSimulation && fee.needsConsent)
        // 4% da sonda nao pede aceite; 4% que veio da simulacao pede, e o aceite tem de cobrir o valor.
        #expect(!TradeTransferFee(sellBps: 0, buyBps: 400).needsConsent)
        #expect(throws: EVMEngineFailure.simulatedLossNotAccepted(bps: 400)) { try EVMTradeEngine.checkTransferFeeConsent(fee, accepted: nil) }
        #expect(throws: EVMEngineFailure.simulatedLossNotAccepted(bps: 400)) { try EVMTradeEngine.checkTransferFeeConsent(fee, accepted: 399) }
        try EVMTradeEngine.checkTransferFeeConsent(fee, accepted: 400)
        // A revisao nao afirma que o token cobra.
        var intent = context.intent
        intent.transferFee = fee
        #expect(TradePlanner.transferFeeLines(intent) == [PlanReview.Line("Na simulação", "Chegou 4% a menos")])
        // Outro par do mesmo token (vendendo o token): a entrada nao vale; fica a sonda guardada (1%, sem marca).
        let reverse = try TransferFeeEngineTests.context(sell: TransferFeeEngineTests.unlisted, buy: F.usdc)
        let plain = try #require(try await engine.transferFee(reverse, fresh: false))
        #expect(plain == TradeTransferFee(sellBps: 100, buyBps: 0) && !plain.fromSimulation)
        // A sonda nova, em duas fontes, mede zero: a entrada sai, na hora e nas leituras seguintes.
        #expect(try await engine.transferFee(context, fresh: true) == TradeTransferFee.none)
        #expect(try await engine.transferFee(context, fresh: false) == TradeTransferFee.none)
        #expect(await engine.services.simulatedFees.value(EVMTradeEngine.simulatedFeeKey(token, intent: context.intent)) == nil)
    }

    @Test("Ao vivo, BNBFROG: o estimado do provedor ja vinha sem a taxa e o modelo descontava de novo; a segunda tentativa usa a fracao que a simulacao mediu, e so para cima")
    func simulatedKeepOnlyRaises() throws {
        let fee = TradeTransferFee(sellBps: 0, buyBps: 900)
        // O provedor anuncia 1.000.000 ja liquido; o modelo desconta 9% (910.000); a simulacao entrega 1.000.000.
        let measured = try #require(EVMTradeEngine.simulatedKeep(fee, expected: 910_000, received: 1_000_000))
        #expect(measured.estimateKeepE8 == 100_000_000 && measured.buyBps == 900 && !measured.isZero)
        #expect(measured.delivered(1_000_000) == 1_000_000 && fee.delivered(1_000_000) == 910_000)
        // A tolerancia pedida a API deixa de compor a taxa: fica a do dono.
        #expect(measured.apiToleranceE8(base: 1_150_000) == 1_150_000 && fee.apiToleranceE8(base: 1_150_000) > 9_000_000)
        // Chega parte do que o modelo tirou (o provedor desconta so um dos saltos): a fracao medida, para baixo.
        #expect(EVMTradeEngine.simulatedKeep(fee, expected: 910_000, received: 950_000)?.estimateKeepE8 == 95_000_000)
        // Nunca acima do bruto anunciado, e nunca para baixo: chegou o que o modelo previa, ou menos, nada muda.
        #expect(EVMTradeEngine.simulatedKeep(fee, expected: 910_000, received: 2_000_000)?.estimateKeepE8 == 100_000_000)
        #expect(EVMTradeEngine.simulatedKeep(fee, expected: 910_000, received: 910_000) == nil)
        #expect(EVMTradeEngine.simulatedKeep(fee, expected: 910_000, received: 800_000) == nil)
        // Sem taxa medida, nada a corrigir; e a correcao nao se aplica duas vezes.
        #expect(EVMTradeEngine.simulatedKeep(nil, expected: 910_000, received: 1_000_000) == nil)
        #expect(EVMTradeEngine.simulatedKeep(.none, expected: 910_000, received: 1_000_000) == nil)
        #expect(EVMTradeEngine.simulatedKeep(measured, expected: 910_000, received: 1_000_000) == nil)
    }

    // MARK: Baixo 3 e M2

    @Test("Baixo 3: a calldata frouxa duas vezes nao vira 'O preco mudou' direto; a troca vai pela alternativa que passa nas mesmas travas")
    func looseMinimumTriesAlternatives() async throws {
        let state = FakeTradeChain()
        let engine = H.engine(state: state, sources: try H.sources(EVMCallCounter()), transport: try H.baseTransport())
        let request = try F.request(acceptsUnanchored: true)
        let quote = try await engine.quote(request)
        // O dono escolheu a alternativa que garante menos: as outras alcancam o minimo mostrado.
        let worst = try #require(quote.alternatives.min { $0.out < $1.out })
        let chosen = try #require(quote.choosing(worst))
        let provider = try #require(EVMTradeQuoteMapping.provider(named: worst.provider))
        // A simulacao entrega 3% a mais que o estimado dela: o minimo da calldata esta frouxo, e o provedor nao alcanca o alvo.
        await state.setReceived(provider: provider, bps: 10_300)
        let plan = try await engine.plan(request, quote: chosen)
        #expect(plan.review.lines.contains { $0.label == "Rota escolhida" && $0.value.hasPrefix("A \(provider.displayName) não garantiu o mínimo que esta troca pede.") })
        #expect(plan.review.lines.contains { $0.label == "Provedor" && $0.value != provider.displayName })
        // Sem alternativa que passe (todas frouxas): ai sim, o preco mudou (na cotacao sem comparacao, o texto do aceite).
        for other in F.baseProviders { await state.setReceived(provider: other, bps: 10_300) }
        await #expect(throws: SendEngineError.message("O mínimo garantido caiu desde o seu aceite. Atualize a cotação e marque de novo.")) {
            _ = try await engine.plan(request, quote: chosen)
        }
    }

    @Test("M2: a divisao cuja soma simulada deixa o minimo frouxo cai na rota unica; e o recebido em sequencia e a soma das pernas, em fontes que fecham")
    func splitPassesLooseTrap() async throws {
        let counter = EVMCallCounter()
        let total = F.amount * BigUInt(2)
        let quote = try EVMTradeEngineTests.splitQuote(alternatives: ["PancakeSwap"])
        let single = try EVMTradeEngineTests.pancake(amount: total, expectedOut: quote.expectedOut)
        let sources = try H.sources(counter, proposals: [try F.proposals()[0], try F.proposals()[1]])
            + [RecordedQuoteSource(provider: .pancakeswap, proposal: single, amountIn: total, counter: counter)]
        let ethMicros = BigUInt(100) * BigUInt.power(of: 10, 24) / (quote.expectedOut / BigUInt(2))
        let text = ethMicros.decimalString
        let prices = ["usd-coin": "1", "ethereum": String(text.dropLast(6)) + "." + String(text.suffix(6))]
        let state = FakeTradeChain(tokenBalance: BigUInt(250_000_000))
        // Em sequencia, cada perna entrega 3% a mais que o estimado: a soma dos garantidos esta frouxa.
        await state.setSequenceReceived(bps: 10_300)
        let engine = H.engine(state: state, prices: prices, sources: sources, transport: try H.baseTransport())
        let plan = try await engine.plan(try F.request(amount: total), quote: quote)
        #expect(await state.sequences == [[.velora, .kyberSwap]])
        #expect(plan.review.lines.contains { $0.label == "Provedor" && $0.value == "PancakeSwap" })
        #expect(plan.review.lines.contains { $0.label == "Rota escolhida" && $0.value.hasPrefix("Dividir entre Velora e KyberSwap não funcionaria agora.") })

        // A soma por fonte, e o fechamento entre as fontes.
        let velora = try F.validated(.velora), kyber = try F.validated(.kyberSwap)
        let legs = [velora, kyber].map { TradeSimulationLeg(quote: $0, request: TradePlanner.simulationRequest(for: $0, currentAllowance: 0)) }
        func sequence(_ source: String, _ bps: UInt64) -> TradeSimulation {
            TradeSimulation(source: source, calls: legs.flatMap { F.simulation($0.quote, allowance: 0, source: source, receivedBps: bps).calls })
        }
        #expect(TradeSimulationReceipt.receivedInSequence([sequence("publicnode", 10_000), sequence("drpc", 10_000)], legs: legs)
                == velora.expectedOut + kyber.expectedOut)
        #expect(TradeSimulationReceipt.receivedInSequence([sequence("publicnode", 10_000), sequence("drpc", 9_010)], legs: legs) == nil)
        #expect(TradeSimulationReceipt.receivedInSequence([sequence("publicnode", 10_000)], legs: legs) == nil)
    }

    // MARK: M3

    static func old(_ id: String, venue: LimitOrderVenue = .cow, sibling: String? = nil) -> OpenOrder {
        OpenOrder(id: id, chain: .base, sellAssetID: "a", buyAssetID: "b", remainingSell: 10, minimumBuy: 9, expiresAt: nil, sources: 2,
                  cancellations: [.onchain], totalSell: 10, createdAt: Date().addingTimeInterval(-86_400), venue: venue, siblingID: sibling)
    }

    static func replacement(_ old: OpenOrder, wallet: UUID, venue: LimitOrderVenue = .cow, savedAt: Date) -> LimitRenewal {
        LimitReplacements.record(walletID: wallet, chainID: Chain.base.id, sellAssetID: "a", buyAssetID: "b", amountIn: 10, minimumOut: 9,
                                 validFor: 3_600, venue: venue, old: old, cancelTransaction: nil, oneInchSlot: nil, now: savedAt)
    }

    @Test("Pentest de 15/12/2026, A8: o registro do lote so sai pelos ids tentados; a antiga de outra troca e a gemea sem antiga nunca provam um registro")
    func batchRecordsNotByHeuristic() throws {
        let wallet = UUID()
        let saved = Date().addingTimeInterval(-600)
        let a = Self.old("0xaaaa"), b = Self.old("0xbbbb")
        var batch = Self.replacement(a, wallet: wallet, savedAt: saved)
        batch.replacement?.batch = true
        let single = Self.replacement(b, wallet: wallet, savedAt: saved.addingTimeInterval(1))
        let twin = OpenOrder(id: "0xgemea", chain: .base, sellAssetID: "a", buyAssetID: "b", remainingSell: 10, minimumBuy: 9, expiresAt: nil,
                             sources: 2, cancellations: [.onchain], totalSell: 10, createdAt: Date())
        // A ordem igual (a gemea criada sem antiga) nunca prova o registro do lote; o registro de uma ordem so continua como antes.
        #expect(LimitReplacements.alreadyCreated([batch], open: [twin]).isEmpty)
        #expect(LimitReplacements.alreadyCreated([batch, single], open: [twin]) == [b.id])
        // Os ids das gemeas sem antiga que sairam viram "de outra troca" nos registros desta carteira: nem o de uma ordem so
        // e provado por ela.
        let foreign = LimitReplacements.notingForeign([twin.id], wallet: wallet, in: [batch, single])
        #expect(foreign.allSatisfy { $0.replacement?.foreignOrderIDs == [twin.id.lowercased()] })
        #expect(LimitReplacements.alreadyCreated(foreign, open: [twin]).isEmpty)
        // A de outra carteira nao muda.
        let other = LimitReplacements.notingForeign([twin.id], wallet: UUID(), in: [single])
        #expect(other[0].replacement?.foreignOrderIDs == nil)
        // A antiga (ou a irma da 1inch) de outra troca pendente nunca prova um registro, mesmo igual em tudo.
        let lookalike = OpenOrder(id: "0xcccc", chain: .base, sellAssetID: "a", buyAssetID: "b", remainingSell: 10, minimumBuy: 9, expiresAt: nil,
                                  sources: 2, cancellations: [.onchain], totalSell: 10, createdAt: Date())
        let pendingOther = Self.replacement(lookalike, wallet: wallet, savedAt: saved.addingTimeInterval(2))
        #expect(LimitReplacements.alreadyCreated([single, pendingOther], open: [lookalike]).isEmpty)
        // O do lote sai pelo id tentado que existe (a presenca), como sempre.
        let attempted = LimitReplacements.notingNewOrder(oldOrderID: a.id, ids: ["0xn1"], in: [batch])
        #expect(LimitReplacements.alreadyCreated(attempted, open: []) == [a.id])
    }

    @Test("M3: 'Renovar todas' com duas ordens iguais: a nova da primeira nao prova a segunda; o id anotado decide; cada ordem aberta prova um registro so")
    func replacementMatchesByNewOrderID() throws {
        let wallet = UUID()
        let saved = Date().addingTimeInterval(-600)
        let a = Self.old("0xaaaa"), b = Self.old("0xbbbb")
        let recordA = Self.replacement(a, wallet: wallet, savedAt: saved), recordB = Self.replacement(b, wallet: wallet, savedAt: saved.addingTimeInterval(1))
        let new = OpenOrder(id: "0xNOVA", chain: .base, sellAssetID: "a", buyAssetID: "b", remainingSell: 10, minimumBuy: 9, expiresAt: nil,
                            sources: 2, cancellations: [.onchain], totalSell: 10, createdAt: Date())
        // A etapa 2 da primeira saiu: o registro dela sai, e o id da nova fica no da segunda como ordem que nao e dela.
        let after = LimitReplacements.finishing(oldOrderID: a.id, newIDs: [new.id], in: [recordA, recordB])
        #expect(after.count == 1 && after[0].replacement?.oldOrderID == b.id && after[0].replacement?.foreignOrderIDs == [new.id])
        #expect(LimitReplacements.alreadyCreated(after, open: [new]).isEmpty)
        #expect(!LimitReplacements.alreadyCreated(after[0], open: [new]))
        // O que acontecia antes: so os ativos, o minimo, o valor e a data. A segunda antiga ficava cancelada, sem nova e sem pergunta.
        #expect(LimitReplacements.alreadyCreated(recordB, open: [new]))
        // Sem id em nenhum dos dois (o app fechou no meio): uma ordem aberta prova UM registro, o mais antigo.
        #expect(LimitReplacements.alreadyCreated([recordA, recordB], open: [new]) == [a.id])
        // O id anotado (a gravacao da retirada recusada): a nova saiu, mesmo que a lista ainda nao a mostre.
        let noted = LimitReplacements.notingNewOrder(oldOrderID: b.id, ids: ["0xN2"], in: [recordB])
        #expect(LimitReplacements.alreadyCreated(noted, open: []) == [b.id])
        // E a ordem de id anotado nao prova outro registro.
        let second = OpenOrder(id: "0xn2", chain: .base, sellAssetID: "a", buyAssetID: "b", remainingSell: 10, minimumBuy: 9, expiresAt: nil,
                               sources: 2, cancellations: [.onchain], totalSell: 10, createdAt: Date())
        #expect(LimitReplacements.alreadyCreated([recordA] + noted, open: [second]) == [b.id])
        // O formato: os campos novos vao e voltam, e o registro de antes le nil.
        let json = try JSONEncoder().encode(noted[0])
        #expect(try JSONDecoder().decode(LimitRenewal.self, from: json) == noted[0])
        #expect(recordA.replacement?.newOrderIDs == nil && recordA.replacement?.foreignOrderIDs == nil)
    }

    @Test("M3: registro sem id: a propria ordem antiga, a irma dela, outra rede ou outro livro nao provam nada")
    func legacyReplacementProof() {
        let wallet = UUID()
        let saved = Date().addingTimeInterval(-600)
        func open(_ id: String, chain: Chain = .base, venue: LimitOrderVenue = .cow, sibling: String? = nil) -> OpenOrder {
            OpenOrder(id: id, chain: chain, sellAssetID: "a", buyAssetID: "b", remainingSell: 10, minimumBuy: 9, expiresAt: nil, sources: 2,
                      cancellations: [.onchain], totalSell: 10, createdAt: Date(), venue: venue, siblingID: sibling)
        }
        let record = Self.replacement(Self.old("0xaaaa", sibling: "0x1111"), wallet: wallet, savedAt: saved)
        #expect(LimitReplacements.alreadyCreated(record, open: [open("0xnova")]))
        // A antiga que a CoW ainda lista (ate indexar o cancelamento), em qualquer caixa.
        #expect(!LimitReplacements.alreadyCreated(record, open: [open("0xAAAA")]))
        #expect(!LimitReplacements.alreadyCreated(record, open: [open("0x1111", venue: .cow)]))
        #expect(!LimitReplacements.alreadyCreated(record, open: [open("0xnova", sibling: "0x1111")]))
        #expect(!LimitReplacements.alreadyCreated(record, open: [open("0xnova", chain: .ethereum)]))
        #expect(!LimitReplacements.alreadyCreated(record, open: [open("0xnova", venue: .oneInch)]))
    }

    // MARK: Preco de mercado

    static func prices(expected: BigUInt, belowBps: UInt64) -> [String: String] {
        // ETH pelo preco que a cotacao implica, e depois mais barato: pelo oraculo os 100 USDC valeriam mais ETH.
        let micros = BigUInt(100) * BigUInt.power(of: 10, 24) / expected * BigUInt(10_000 - belowBps) / BigUInt(10_000)
        let text = micros.decimalString
        return ["usd-coin": "1", "ethereum": String(text.dropLast(6)) + "." + String(text.suffix(6))]
    }

    @Test("Preco de mercado: as faixas (ate 5% nada; de 5% a 15% aviso; acima de 15% aviso vermelho com a perda) e a margem do aceite")
    func marketGapBands() {
        #expect(TradeMarketGap.band(nil) == .none && TradeMarketGap.band(-300) == .none && TradeMarketGap.band(500) == .none)
        #expect(TradeMarketGap.band(501) == .warn && TradeMarketGap.band(1_500) == .warn)
        #expect(TradeMarketGap.band(1_501) == .severe && TradeMarketGap.band(9_000) == .severe)
        // Sem aviso, nada a aceitar.
        #expect(TradeMarketGap.covers(accepted: nil, current: nil) && TradeMarketGap.covers(accepted: nil, current: 500))
        // Com aviso: so com aceite, na mesma faixa e no maximo 1 ponto pior.
        #expect(!TradeMarketGap.covers(accepted: nil, current: 501))
        #expect(TradeMarketGap.covers(accepted: 800, current: 800) && TradeMarketGap.covers(accepted: 800, current: 900))
        #expect(TradeMarketGap.covers(accepted: 800, current: 600))
        #expect(!TradeMarketGap.covers(accepted: 800, current: 901))
        #expect(!TradeMarketGap.covers(accepted: 1_450, current: 1_510))
        #expect(!TradeMarketGap.covers(accepted: 1_600, current: 1_400))
        // A perda em unidades do comprado: 20% abaixo, recebendo 80, a referencia era 100.
        #expect(TradeMarketGap.loss(expectedOut: 80, deviationBps: 2_000) == 20)
        #expect(TradeMarketGap.loss(expectedOut: 80, deviationBps: 0) == 0)
    }

    @Test("Preco de mercado: 8% abaixo cota com a marca, o plano recusa sem o aceite e sai com ele, preso ao minimo mostrado; nada de recusa por preco")
    func belowMarketNeedsAcceptance() async throws {
        let best = try #require(try EVMTradeEngineTests.expectedRanking().first)
        let engine = H.engine(prices: Self.prices(expected: best.quote.expectedOut, belowBps: 800), sources: try H.sources(EVMCallCounter()),
                              transport: try H.baseTransport())
        var request = try F.request()
        let quote = try await engine.quote(request)
        let deviation = try #require(quote.belowMarketBps)
        #expect((780...820).contains(deviation) && TradeMarketGap.band(deviation) == .warn && !quote.unanchored)
        #expect(quote.belowMarketLoss == TradeMarketGap.loss(expectedOut: quote.expectedOut, deviationBps: deviation))
        await #expect(throws: SendEngineError.message("Esta cotação está abaixo do preço de mercado. Marque que entende para trocar.")) {
            _ = try await engine.plan(request, quote: quote)
        }
        request.acceptedBelowMarketBps = deviation
        let plan = try await engine.plan(request, quote: quote)
        expectIntent(plan, request, quote)
        #expect(plan.review.lines.contains { $0.label == "Preço de referência" })
        // O aceite dado a outra faixa (ou a um desvio mais de 1 ponto melhor) nao vale.
        request.acceptedBelowMarketBps = deviation - 150
        await #expect(throws: SendEngineError.message("A diferença para o preço de mercado mudou desde a cotação. Atualize a cotação e confira de novo.")) {
            _ = try await engine.plan(request, quote: quote)
        }
    }

    @Test("Preco de mercado: 30% abaixo cota em vermelho (antes recusava todas); o desvio que piora entre a cotacao e o plano derruba o aceite")
    func belowMarketWorsens() async throws {
        let best = try #require(try EVMTradeEngineTests.expectedRanking().first)
        let severe = H.engine(prices: Self.prices(expected: best.quote.expectedOut, belowBps: 3_000), sources: try H.sources(EVMCallCounter()),
                              transport: try H.baseTransport())
        var request = try F.request()
        let red = try await severe.quote(request)
        #expect(TradeMarketGap.band(red.belowMarketBps) == .severe && (red.belowMarketLoss ?? 0) > 0)
        // Cotou a 8% e aceitou; no plano a referencia andou e a mesma cotacao esta 12% abaixo: o aceite nao cobre.
        let before = H.engine(prices: Self.prices(expected: best.quote.expectedOut, belowBps: 800), sources: try H.sources(EVMCallCounter()),
                              transport: try H.baseTransport())
        let quote = try await before.quote(request)
        request.acceptedBelowMarketBps = quote.belowMarketBps
        let after = H.engine(prices: Self.prices(expected: best.quote.expectedOut, belowBps: 1_200), sources: try H.sources(EVMCallCounter()),
                             transport: try H.baseTransport())
        await #expect(throws: SendEngineError.message("A diferença para o preço de mercado mudou desde a cotação. Atualize a cotação e confira de novo.")) {
            _ = try await after.plan(request, quote: quote)
        }
        // Dentro da margem (8% para 8,5%), o plano sai.
        let near = H.engine(prices: Self.prices(expected: best.quote.expectedOut, belowBps: 850), sources: try H.sources(EVMCallCounter()),
                            transport: try H.baseTransport())
        _ = try await near.plan(request, quote: quote)
        // A cotacao sem aviso (4%) cuja recotacao passa a pedir aviso (9%): o plano nao sai sem o dono ver.
        let calm = H.engine(prices: Self.prices(expected: best.quote.expectedOut, belowBps: 400), sources: try H.sources(EVMCallCounter()),
                            transport: try H.baseTransport())
        let fine = try await calm.quote(request)
        #expect(fine.belowMarketBps == nil && (380...420).contains(fine.marketDeviationBps ?? 0))
        request.acceptedBelowMarketBps = nil
        let late = H.engine(prices: Self.prices(expected: best.quote.expectedOut, belowBps: 900), sources: try H.sources(EVMCallCounter()),
                            transport: try H.baseTransport())
        await #expect(throws: SendEngineError.message("A diferença para o preço de mercado mudou desde a cotação. Atualize a cotação e confira de novo.")) {
            _ = try await late.plan(request, quote: fine)
        }
    }

    @Test("Preco de mercado: o aceite prende o par, a execucao, o valor a pagar, o minimo e o desvio")
    func acceptanceIsPinned() throws {
        func quote(amountIn: BigUInt = 100, minimum: BigUInt = 90, deviation: Int? = 800) -> TradeQuote {
            var quote = TradeQuote(sell: F.usdc, buy: .native(.base), amountIn: amountIn, expectedOut: 95, minimumOut: minimum, priceImpactPercent: nil,
                                   networkFees: [], providerFeeNote: nil, legs: [], alternatives: [], providersCompared: 2, needsApproval: false,
                                   expiresAt: .now.addingTimeInterval(60))
            quote.marketDeviationBps = deviation
            return quote
        }
        #expect(TradeBelowMarketAcceptance(pair: "p", quote: quote(deviation: 400), inParts: false) == nil)
        let accepted = try #require(TradeBelowMarketAcceptance(pair: "p", quote: quote(), inParts: false))
        #expect(accepted.covers(pair: "p", quote: quote(), inParts: false))
        // Recebe mais, paga menos: cabe. Minimo menor, paga mais, outro par: nao cabe.
        #expect(accepted.covers(pair: "p", quote: quote(amountIn: 99, minimum: 91), inParts: false))
        #expect(!accepted.covers(pair: "p", quote: quote(minimum: 89), inParts: false))
        #expect(!accepted.covers(pair: "p", quote: quote(amountIn: 101), inParts: false))
        #expect(!accepted.covers(pair: "q", quote: quote(), inParts: false))
        // O desvio: 1 ponto pior cabe; mais que isso, ou outra faixa, nao.
        #expect(accepted.covers(pair: "p", quote: quote(deviation: 900), inParts: false))
        #expect(!accepted.covers(pair: "p", quote: quote(deviation: 901), inParts: false))
        #expect(!accepted.covers(pair: "p", quote: quote(deviation: 1_600), inParts: false))
        // A cotacao que deixou de pedir aviso nao precisa de aceite.
        #expect(accepted.covers(pair: "q", quote: quote(deviation: 300), inParts: false))
        // A alternativa escolhida leva o desvio estimado pelo garantido dela: garante 10% menos, fica mais abaixo.
        var round = TradeQuote(sell: F.usdc, buy: .native(.base), amountIn: 100, expectedOut: 1_000, minimumOut: 1_000, priceImpactPercent: nil,
                               networkFees: [], providerFeeNote: nil, legs: [.init(provider: "Velora", fraction: 1, amountIn: 100, expectedOut: 1_000)],
                               alternatives: [.init(provider: "KyberSwap", out: 900)], providersCompared: 2, needsApproval: false,
                               expiresAt: .now.addingTimeInterval(60))
        round.marketDeviationBps = 400
        #expect(round.choosing(round.alternatives[0])?.marketDeviationBps == 1_360)
    }
}
