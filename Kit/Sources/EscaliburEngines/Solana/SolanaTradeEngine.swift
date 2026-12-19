import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Troca na Solana pela Jupiter (`/swap/v2/build`), com a mensagem montada e
/// conferida no aparelho pelo `SolanaSwapPlanner` (docs/seguranca.md §4.6).
///
/// A cotacao sai do `/quote` da Jupiter sem o endereco do dono, conferida aqui: mints,
/// valor, tolerancia, taxa zero, minimo igual a formula da rota e preco de referencia.
/// O plano pede a proposta com o dono (`/build`), monta, simula e confere tudo, e nao
/// aceita garantir na cadeia menos que o minimo que a cotacao mostrou.
///
/// A Jupiter e a unica fonte de rota; por isso nao e a unica fonte de preco (auditoria 2,
/// A2): o preco de referencia vem do oraculo do app, e a cotacao mais de 5% pior que ele
/// so troca com o aceite do dono, conferido no plano contra a rota montada (decisao do dono em 09/12/2026, o criterio da
/// EVM; antes recusava). Par que nao e de dois stablecoins da lista, sem referencia, recusa. A simulacao
/// tambem olha as outras contas de token do dono nos mints da lista.
///
/// Sem taxa: nem conta de taxa da plataforma nem `platformFeeBps`
/// (`SolanaSwapPlanner.escaliburFeeBps` = 0, conferido nos bytes da rota).
///
/// Ordem limite fica de fora na v1: o Trigger v2 da Jupiter e custodial, e o
/// programa do Trigger v1 tem IDL que nao fecha com os bytes que a API monta
/// (docs/redes/solana.md). Sem decodificador completo, sem assinatura.
struct SolanaTradeEngine: TradeEngine {
    static let shared = SolanaTradeEngine(network: SolanaLiveNetwork(), book: .shared)

    init(network: any SolanaEngineNetwork, book: SolanaTransferBook, prices: any TradePriceOracle = MarketPriceOracle.shared) {
        self.network = network
        self.book = book
        self.prices = prices
    }

    /// Os degraus de `maxAccounts` do `SolanaPlanningService.planSwap` (o plano, que pede a
    /// rota com o dono): sem limite e, se a mensagem nao couber num pacote, rotas com menos contas.
    static let routeAccountLimits: [Int?] = [nil, 40, 28]
    /// Quanto uma cotacao vale para o plano. A tela recota a cada 15 s; 30 s cobre um
    /// ciclo perdido sem deixar o dono decidir sobre preco velho.
    static let quoteLifetime: TimeInterval = 30
    static let provider = "Jupiter"

    let network: any SolanaEngineNetwork
    let book: SolanaTransferBook
    let prices: any TradePriceOracle

    var supportsLimitOrders: Bool { false }

    var limitCustodyNote: String {
        kitText("Ordem limite na Solana ainda não está disponível nesta versão. Nada sai da sua carteira para esperar uma ordem.")
    }

    // MARK: Cotacao

    func quote(_ request: TradeRequest) async throws -> TradeQuote {
        do {
            let swap = try SolanaSwapRequest(request)
            let sell = try await verifiedAsset(swap.sell)
            let buy = try await verifiedAsset(swap.buy)
            guard buy.isVerified else { throw Self.buysOnlyListed }
            let reference = await MarketReference.reference(amountIn: request.amountIn, sell: request.sell, buy: request.buy, oracle: prices)
            let intent = SolanaSwapIntent(sell: sell, buy: buy, amountIn: request.amountIn, slippageBps: swap.slippageBps, reference: reference)
            // A cotacao vai a Jupiter sem o endereco do dono (`/quote`, sem `taker`): o mesmo principio
            // do endereco sorteado nas cotacoes EVM (docs/seguranca.md §5.3). So o plano pede o `/build`
            // com o dono, uma vez por toque em Revisar, e prende a rota montada ao minimo mostrado aqui.
            async let offered = network.swapQuote(
                sellMint: swap.sell.swapMint, buyMint: swap.buy.swapMint, amount: swap.amount, slippageBps: swap.slippageBps
            )
            async let reading = network.networkState(owner: swap.owner.publicKey, writableAccounts: [])
            let offer = try await offered
            let (minimum, deviation) = try SolanaSwapPlanner.checkOffer(
                offer, intent: intent, sellMint: swap.sell.swapMint, buyMint: swap.buy.swapMint, amountIn: swap.amount
            )
            let state = try await reading
            let expected = BigUInt(offer.outAmount)
            let fee = SolanaSwapPlanner.quoteFee(state)
            var quote = TradeQuote(
                sell: request.sell, buy: request.buy, amountIn: BigUInt(offer.inAmount), expectedOut: expected,
                minimumOut: BigUInt(minimum), priceImpactPercent: offer.priceImpactPercent ?? 0,
                networkFees: [.init(asset: .native(request.chain), amount: fee)],
                providerFeeNote: kitText("Sem taxa da Escalibur e sem taxa de plataforma da Jupiter. A taxa dos pools já está no preço."),
                legs: [TradeQuote.Leg(provider: Self.provider, fraction: 1, amountIn: BigUInt(offer.inAmount), expectedOut: expected)],
                alternatives: [], providersCompared: 1, needsApproval: false,
                expiresAt: state.fetchedAt.addingTimeInterval(Self.quoteLifetime)
            )
            // O desvio contra a referencia (decisao do dono em 09/12/2026, o criterio da EVM): acima de 5% a tela avisa e pede o
            // aceite, acima de 15% em vermelho com a perda; nada e recusado por ele aqui. O plano confere o aceite.
            quote.marketDeviationBps = deviation
            return quote
        } catch {
            throw SolanaEngineMessages.map(error, .swap)
        }
    }

    /// O lado da troca lido da rede, conferido contra a lista: token da lista com
    /// outras casas na rede e recusado (a revisao mostraria outro valor). Token fora da
    /// lista que a carteira tem passa com as casas lidas no mint; as extensoes perigosas
    /// do Token-2022 continuam recusadas pelo planejador.
    func verifiedAsset(_ asset: SolanaEngineAsset) async throws -> SolanaSwapAsset {
        switch asset {
        case .sol:
            return .sol
        case .token(let mint, let listed):
            let read = try await network.swapAsset(mint: mint)
            guard read.mint == mint, !read.isNativeSOL, read.isVerified || listed.origin != nil, Int(read.decimals) == listed.decimals else {
                throw SolanaEngineProblem.tokenNotVerified
            }
            return read
        }
    }

    // MARK: Plano

    func plan(_ request: TradeRequest, quote: TradeQuote) async throws -> SigningPlan {
        do {
            let swap = try SolanaSwapRequest(request)
            guard quote.sell == request.sell, quote.buy == request.buy, quote.amountIn == request.amountIn, !quote.minimumOut.isZero else {
                throw SolanaEngineProblem.quoteMismatch
            }
            guard quote.expiresAt > Date() else { throw SolanaEngineProblem.quoteExpired }
            // A cotacao que a tela mostrou abaixo do preco de mercado (acima de 5%) ou com impacto a partir de 15% so vira plano
            // com o aceite do dono que a cobre (decisoes do dono de 08/12 e 09/12/2026, como na EVM). A rota montada e conferida
            // de novo: o desvio dela no planejador (`SolanaSwapIntent.acceptedBelowMarketBps`) e o impacto dela em `check`.
            try TradeMath.requireAccepted(quote, for: request)
            let reference = await MarketReference.reference(amountIn: request.amountIn, sell: request.sell, buy: request.buy, oracle: prices)
            var attempt = 1
            while true {
                do {
                    // Outra proposta, montada, simulada e conferida do zero, presa ao
                    // minimo que a tela mostrou.
                    let plan: SigningPlan
                    do {
                        plan = try await network.planSwap(
                            walletID: request.walletID, owner: swap.owner, sellMint: swap.sell.swapMint, buyMint: swap.buy.swapMint,
                            amountIn: request.amountIn, slippageBps: swap.slippageBps, minimumOutShown: quote.minimumOut, reference: reference,
                            acceptedBelowMarketBps: request.acceptedBelowMarketBps
                        )
                    } catch SolanaSwapError.priceFarFromReference {
                        // A rota montada agora fica abaixo da referencia fora do aceite: o desvio mudou desde a cotacao.
                        throw SendEngineError.message(TradeMath.belowMarketChanged)
                    }
                    try Self.check(plan, request: request, swap: swap)
                    // A troca vai por RPC comum: validadores com bundles fazem sanduiche ate o
                    // minimo, e a revisao diz (auditoria 4, M2).
                    let warned = plan.addingWarnings([.publicMempool])
                    await book.planned(warned)
                    return warned
                } catch SolanaSwapError.minimumBelowShown where attempt < Self.planAttempts {
                    attempt += 1
                }
            }
        } catch {
            throw SolanaEngineMessages.map(error, .swap)
        }
    }

    /// Na Solana a carteira so compra token da lista: o planejador marca o comprado de fora como nao
    /// verificado e o plano recusa. A cotacao ja recusa, com a frase que diz o motivo; antes ela
    /// saia e a revisao parava em "os dados deste token nao conferem com a lista" (pentest final, C7).
    static var buysOnlyListed: SendEngineError {
        .message(kitText("Na Solana, a carteira só compra moedas da lista verificada. Nada foi montado."))
    }

    /// Propostas pedidas para o plano quando a unica recusa e o minimo abaixo do
    /// mostrado. O preco oscila para os dois lados de um bloco para outro, e conferido
    /// ao vivo: a proposta pedida segundos depois da cotacao garante, com frequencia,
    /// uma fracao a menos. Outra proposta costuma voltar ao minimo da tela; o plano
    /// nunca aceita menos que ele. Cada tentativa espera a vez na Jupiter (2 s).
    static let planAttempts = 3

    /// O plano que voltou e o da troca pedida: rede, carteira, troca, uma transacao do
    /// dono no caminho dele; o valor que sai aparece na revisao com as casas da lista
    /// compilada (as do mint vendido vem da rede, e a revisao nao pode mostrar menos
    /// do que sai); token comprado fora da lista recusa, e o impacto da rota montada a partir de 15% so passa com o aceite
    /// do dono que o cobre (decisao do dono em 09/12/2026; antes recusava sempre).
    static func check(_ plan: SigningPlan, request: TradeRequest, swap: SolanaSwapRequest) throws {
        guard plan.chain == .solana, plan.walletID == request.walletID, plan.review.kind == .swap,
              plan.transactions.count == 1, let transaction = plan.transactions.first as? SolanaTransaction,
              transaction.signer == swap.owner.publicKey, transaction.signerPath == swap.owner.path
        else { throw SolanaEngineProblem.planMismatch }
        let sold = SolanaAmountText.format(request.amountIn, decimals: swap.sell.decimals, symbol: swap.sell.symbol)
        guard plan.review.lines.first(where: { $0.role == .sold })?.value == sold else { throw SolanaEngineProblem.planMismatch }
        for warning in plan.review.warnings {
            switch warning {
            // Fora da lista: a carteira nao compra. Da lista com outros dados na rede: os dados nao conferem.
            case .unverifiedToken: throw request.buy.origin != nil ? buysOnlyListed : SolanaEngineProblem.tokenNotVerified
            case .highPriceImpact(let percent, _): try TradeMath.requireImpact(TradeImpactGap.bps(percent: percent), request: request, reread: true)
            default: continue
            }
        }
    }

    func planLimitOrder(_ request: LimitOrderRequest) async throws -> SigningPlan {
        throw SolanaEngineMessages.map(SolanaEngineProblem.limitOrdersUnavailable, .swap)
    }

    // MARK: Transmissao

    /// Transmite os bytes assinados do plano. A mensagem assinada tem de ser a do
    /// plano, byte a byte; o prazo do acompanhamento e o do proprio plano.
    ///
    /// Auditoria de 19/12/2026, M1: o que prova que nada saiu do aparelho, ou que a rede recusou os bytes sem leva-los adiante,
    /// vem como `TradeRefusedForSure` (`provenNotSent`): os bytes que nao conferem com o plano, antes de qualquer envio, e a
    /// recusa de todo provedor pela simulacao. O app tira o registro da troca sem resposta so na primeira tentativa (no
    /// "Enviar de novo" a primeira pode ter entrado, e a simulacao recusa justamente por isso). O resto segue incerto.
    func submit(_ signed: [SignedTransaction], plan: SigningPlan) async throws -> [String] {
        let transaction: SolanaTransaction
        let envelope: SolanaSignedEnvelope
        do {
            guard plan.chain == .solana, plan.review.kind == .swap, signed.count == 1, plan.transactions.count == 1,
                  let planned = plan.transactions.first as? SolanaTransaction
            else { throw SolanaEngineProblem.signedMismatch }
            let read = try SolanaSignedEnvelope(signed[0])
            guard read.messageBytes == planned.messageBytes, read.signer == planned.signer else {
                throw SolanaEngineProblem.signedMismatch
            }
            transaction = planned
            envelope = read
        } catch {
            // Nada foi entregue a provedor nenhum.
            if error is CancellationError { throw error }
            throw TradeRefusedForSure(reason: SolanaEngineMessages.text(error, .broadcast))
        }
        do {
            let id = try await SolanaTransfers.transmit(
                signed[0], envelope: envelope, network: network, book: book, lastValidBlockHeight: transaction.lastValidBlockHeight
            )
            return [id]
        } catch let problem as SolanaBroadcastError where Self.provenNotSent(problem) {
            throw TradeRefusedForSure(reason: SolanaEngineMessages.text(problem))
        } catch {
            throw SolanaEngineMessages.map(error, .broadcast)
        }
    }

    /// A recusa do transmissor que prova que os bytes nao seguiram: a conferencia antes de qualquer provedor (rede errada, base64
    /// que nao confere) e a simulacao recusada por todo provedor perguntado (`preflightFailed`, que ja exige isso), menos a do
    /// blockhash que o no nao tem (tambem a resposta a quem manda de novo bytes que ja entraram). `preflightUnconfirmed` (um
    /// recusou, outro calou) e `rejected` ficam incertos.
    static func provenNotSent(_ problem: SolanaBroadcastError) -> Bool {
        switch problem {
        case .wrongChain, .malformedTransaction: return true
        case .preflightFailed(let reason): return !SolanaEngineMessages.blockhashExpired(reason)
        case .preflightUnconfirmed, .rejected: return false
        }
    }
}

/// O pedido de troca, conferido antes de qualquer leitura: rede, conta do dono,
/// ativos da lista (SOL ou token), valor que cabe em u64 e tolerancia dentro do teto.
struct SolanaSwapRequest {
    let walletID: UUID
    let owner: SolanaOwner
    let sell: SolanaEngineAsset
    let buy: SolanaEngineAsset
    let amount: UInt64
    let slippageBps: UInt16

    init(_ request: TradeRequest) throws {
        try SolanaEngineGuard.chain(request.chain)
        owner = try SolanaEngineGuard.owner(request.account)
        sell = try SolanaEngineAsset(request.sell, allowUnlisted: true)
        buy = try SolanaEngineAsset(request.buy, allowUnlisted: true)
        guard sell != buy else { throw SolanaSwapError.sameAsset }
        guard !request.amountIn.isZero else { throw SolanaSwapError.zeroAmount }
        guard let amount = request.amountIn.uint64 else { throw SolanaEngineProblem.amountOutOfRange }
        guard (0...Int(SolanaSwapPlanner.maxSlippageBps)).contains(request.slippageBasisPoints) else {
            throw SolanaEngineProblem.slippageOutOfRange
        }
        walletID = request.walletID
        self.amount = amount
        slippageBps = UInt16(request.slippageBasisPoints)
    }
}
