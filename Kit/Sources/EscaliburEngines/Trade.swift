import EscaliburChains
import EscaliburCore
import Foundation

/// A cotacao que a tela mostra, ja validada pelo motor da rede. O que a tela mostra em
/// "Voce recebe" e o `minimumOut`: o minimo decodificado da transacao, ou o gravado na
/// ordem assinada, garantido na cadeia. Chega ele ou mais, nunca menos.
public struct TradeQuote: Sendable, Equatable {
    /// Como a troca executa.
    public enum Execution: Sendable, Equatable {
        /// Transacoes dos agregadores, cada uma com o minimo gravado.
        case transactions
        /// Uma ordem assinada no leilao da CoW, preenchida de uma vez ou em partes, cada
        /// parte pelo minimo ou mais. Nao gasta taxa de rede na troca; vale 30 minutos.
        case order
    }

    /// A troca grande em partes: o mesmo valor por um preco melhor que o de uma vez so,
    /// preenchido conforme chega liquidez. O preco e o que a CoW cota para uma fracao do
    /// valor, e o minimo e garantido na ordem assinada.
    public struct Parts: Sendable, Equatable {
        public let expectedOut: BigUInt
        public let minimumOut: BigUInt
        /// A fracao do valor que a cotacao usada no preco cobriu, em bps.
        public let sampleShareBps: Int
        public let validFor: TimeInterval

        public init(expectedOut: BigUInt, minimumOut: BigUInt, sampleShareBps: Int, validFor: TimeInterval) {
            self.expectedOut = expectedOut
            self.minimumOut = minimumOut
            self.sampleShareBps = sampleShareBps
            self.validFor = validFor
        }
    }

    public struct Leg: Sendable, Equatable {
        public let provider: String
        public let fraction: Double
        public let amountIn: BigUInt
        public let expectedOut: BigUInt
        /// A parte desta perna no minimo mostrado (`TradeQuote.minimumOut` e a soma): o minimo que a transacao dela leva no
        /// plano. `nil` onde o motor nao separa por perna; ai a parte sai na proporcao do esperado.
        public let minimumOut: BigUInt?

        public init(provider: String, fraction: Double, amountIn: BigUInt, expectedOut: BigUInt, minimumOut: BigUInt? = nil) {
            self.provider = provider
            self.fraction = fraction
            self.amountIn = amountIn
            self.expectedOut = expectedOut
            self.minimumOut = minimumOut
        }
    }

    /// A taxa de rede estimada da troca, num ativo: o nativo da rede, ou o vendido na
    /// CoW (o leilao tira a taxa dele).
    public struct NetworkFee: Sendable, Equatable {
        public let asset: Asset
        public let amount: BigUInt

        public init(asset: Asset, amount: BigUInt) {
            self.asset = asset
            self.amount = amount
        }
    }

    public struct Alternative: Sendable, Equatable {
        public let provider: String
        public let out: BigUInt
        /// Quanto ESTA alternativa fica abaixo da referencia do mercado, em bps (B3, revisao final de 08/12/2026): a rodada mede
        /// cada cotacao contra a referencia, e a escolhida pelo dono (`choosing`) leva o desvio dela. `nil` sem referencia.
        public var deviationBps: Int?

        public init(provider: String, out: BigUInt, deviationBps: Int? = nil) {
            self.provider = provider
            self.out = out
            self.deviationBps = deviationBps
        }
    }

    public let sell: Asset
    public let buy: Asset
    public let amountIn: BigUInt
    public let expectedOut: BigUInt
    public let minimumOut: BigUInt
    public let priceImpactPercent: Double?
    /// Vazia quando o motor nao sabe estimar: a tela manda ver na revisao.
    public let networkFees: [NetworkFee]
    public let providerFeeNote: String?
    public let legs: [Leg]
    public let alternatives: [Alternative]
    public let providersCompared: Int
    public let needsApproval: Bool
    public let expiresAt: Date
    public let execution: Execution
    /// So em ordem grande, quando dividir no tempo rende um minimo melhor.
    public let parts: Parts?
    /// Sem preco de referencia do mercado agora: o preco nao foi comparado com o mercado, com uma
    /// fonte so (`TradeValidator.unanchored`) ou com duas ancoradas uma na outra (checagem final de
    /// 16/11/2026, M3). A tela avisa e so revisa depois de o dono marcar que entende o risco, e o
    /// plano recusa sem esse aceite (pedido do dono, 05/11/2026).
    public let unanchored: Bool
    /// Sem comparacao e com uma fonte so (as diretas, que saem do mesmo RPC, contam como uma): o
    /// rotulo da rota diz "sem comparação" em vez de "o melhor entre N" (rodada 3 da revisao de seguranca da
    /// checagem final de 16/11/2026). Na Stellar e no XRPL, `providersCompared` ja e 1.
    public let singleSource: Bool
    /// A rodada respondeu no prazo mole, com parte dos provedores (`TradeAggregator.quoteFirst`): a tela recota logo em
    /// seguida, e a rodada completa vem do cache. Nada muda no plano, que recota a escolhida.
    public var isPartial = false
    /// O token vendido ou o comprado cobra taxa em cada transferencia (`TradeTransferFee`, medida na sonda): a estimativa e o
    /// minimo ja sao o que chega a carteira, e a tela mostra a taxa numa linha propria ("Taxa do token"). Acima de 10%, a
    /// troca so revisa com o aceite do dono (`TradeRequest.acceptedTransferFeeBps`). `nil`: sem taxa medida.
    public var transferFee: TradeTransferFee?
    /// Quanto esta cotacao fica abaixo do preco de referencia do mercado, em bps (negativo: melhor); `nil` sem referencia ou
    /// fora da troca imediata (EVM desde 08/12/2026; Solana, Stellar e XRPL desde 09/12/2026). Acima de 5% a tela avisa e so
    /// revisa com o aceite do dono (`belowMarketBps`, `TradeRequest.acceptedBelowMarketBps`); o plano recusa sem ele.
    public var marketDeviationBps: Int?

    /// O desvio quando ele pede aviso e aceite (acima de `TradeMarketGap.warnBps`); senao `nil`.
    public var belowMarketBps: Int? {
        TradeMarketGap.band(marketDeviationBps) == .none ? nil : marketDeviationBps
    }

    /// A perda contra a referencia em unidades do token comprado, para o aviso vermelho (acima de 15%).
    public var belowMarketLoss: BigUInt? {
        belowMarketBps.map { TradeMarketGap.loss(expectedOut: expectedOut, deviationBps: $0) }
    }

    /// O desvio que pede aviso e aceite, para a execucao escolhida (B4, revisao final de 08/12/2026). Em partes (a ordem da
    /// CoW), nenhum: o desvio medido e o da rota dos routers, que nao executa; a ordem em partes so e oferecida dentro de 5% da
    /// referencia (`EVMTradeEngine.partsOption`), e o plano dela confere de novo (`makeCoWSwapPlan`).
    public func belowMarketBps(inParts: Bool) -> Int? {
        inParts && parts != nil ? nil : belowMarketBps
    }

    public func belowMarketLoss(inParts: Bool) -> BigUInt? {
        inParts && parts != nil ? nil : belowMarketLoss
    }

    /// O impacto em bps, quando ele esta na faixa vermelha (a partir de 15%, `TradeImpactGap`); senao `nil`.
    public var severeImpactBps: Int? {
        let bps = TradeImpactGap.bps(percent: priceImpactPercent)
        return TradeImpactGap.isSevere(bps) ? bps : nil
    }

    /// Na faixa vermelha do impacto: quanto o dono recebe a menos que pelo preco de uma troca pequena do mesmo par, em
    /// unidades do token comprado (a mesma conta da perda contra a referencia, `TradeMarketGap.loss`). `nil` fora dela, ou
    /// quando a conta nao sai (impacto de 100%).
    public var severeImpactLoss: BigUInt? {
        // A mesma conta do aviso da revisao (`TradeImpactGap.reviewWarning`), que o motor faz na rota do plano.
        TradeImpactGap.loss(expectedOut: expectedOut, impactBps: severeImpactBps)
    }

    public init(
        sell: Asset, buy: Asset, amountIn: BigUInt, expectedOut: BigUInt, minimumOut: BigUInt,
        priceImpactPercent: Double?, networkFees: [NetworkFee], providerFeeNote: String?, legs: [Leg],
        alternatives: [Alternative], providersCompared: Int, needsApproval: Bool, expiresAt: Date,
        execution: Execution = .transactions, parts: Parts? = nil, unanchored: Bool = false, singleSource: Bool = false
    ) {
        self.sell = sell
        self.buy = buy
        self.amountIn = amountIn
        self.expectedOut = expectedOut
        self.minimumOut = minimumOut
        self.priceImpactPercent = priceImpactPercent
        self.networkFees = networkFees
        self.providerFeeNote = providerFeeNote
        self.legs = legs
        self.alternatives = alternatives
        self.providersCompared = providersCompared
        self.needsApproval = needsApproval
        self.expiresAt = expiresAt
        self.execution = execution
        self.parts = parts
        self.unanchored = unanchored
        self.singleSource = singleSource
    }

    /// A taxa de rede na moeda do dono, pelos precos que o app tem. nil sem estimativa ou
    /// sem o preco de algum ativo dela.
    public func networkFeeFiat(price: (Asset) -> Double?) -> Double? {
        guard !networkFees.isEmpty else { return nil }
        var total = 0.0
        for fee in networkFees {
            guard let unit = price(fee.asset), let amount = Double(fee.amount.decimalString) else { return nil }
            total += amount / pow(10, Double(fee.asset.decimals)) * unit
        }
        return total
    }

    /// O que o "Max" deixa de fora quando vende a moeda nativa (auditoria de 03/11/2026): a taxa
    /// estimada desta cotacao vezes tres, porque o plano reserva a taxa maxima (o gas com folga e o
    /// preco maximo do gas), e o que a rede ainda pode pedir numa troca: a conta do token na Solana
    /// (o minimo sem aluguel de uma conta de token) e a reserva da linha de confianca no XRP Ledger e
    /// na Stellar. nil fora da nativa ou sem a taxa da rede.
    public func nativeReserveForMax() -> BigUInt? {
        guard sell.kind == .native, let chain = sell.chain else { return nil }
        let native = networkFees.filter { $0.asset.id == sell.id }.reduce(BigUInt()) { $0 + $1.amount }
        guard !native.isZero else { return nil }
        let extra: BigUInt
        switch chain.family {
        case .solana: extra = 2 * 2_039_280        // lamports: a conta do token comprado e a do wSOL temporario
        case .xrpl: extra = 200_000                // drops: 0,2 XRP por objeto novo
        case .stellar: extra = 5_000_000           // stroops: 0,5 XLM por linha nova
        default: extra = 0
        }
        return max(native * 3 + extra, Self.nativeReserveBeforeQuote(chain))
    }

    /// O que o "Max" na nativa ja deixa de fora antes da primeira cotacao. Na Solana a propria cotacao
    /// confere o saldo (o rascunho da transacao), e com o saldo inteiro ela recusa antes de dizer a taxa:
    /// 0,005 SOL cobre as duas contas de token e as taxas (segunda passada da auditoria de 03/11/2026).
    /// Nas outras, a cotacao nao confere o saldo e o ajuste vem dela (`nativeReserveForMax`).
    public static func nativeReserveBeforeQuote(_ chain: Chain) -> BigUInt {
        chain.family == .solana ? 5_000_000 : 0
    }

    /// O minimo garantido da execucao escolhida.
    public func minimumOut(inParts: Bool) -> BigUInt {
        inParts ? parts?.minimumOut ?? minimumOut : minimumOut
    }

    /// A mesma rodada, executada inteira por uma das alternativas: o dono escolheu outro
    /// provedor na rota (pedido do dono, 17/10/2026). O minimo e a estimativa sao o garantido
    /// que essa alternativa cotou (a rodada so guarda o garantido dela). O plano recota esse
    /// provedor, valida, simula e prende a esse minimo, como na troca de rota por falha na
    /// simulacao; o melhor de antes vira alternativa. Nil para o que nao executa sozinho: o
    /// leilao da CoW precisa da propria ordem, e so a EVM tem alternativas.
    /// A mesma cotacao de uma perna com o minimo subido para `minimum` (a trava A1 do plano). So sobe.
    func raisingMinimum(to minimum: BigUInt) -> TradeQuote {
        guard minimum > minimumOut, legs.count == 1 else { return self }
        var raised = TradeQuote(
            sell: sell, buy: buy, amountIn: amountIn, expectedOut: expectedOut, minimumOut: minimum, priceImpactPercent: priceImpactPercent,
            networkFees: networkFees, providerFeeNote: providerFeeNote,
            legs: [Leg(provider: legs[0].provider, fraction: 1, amountIn: legs[0].amountIn, expectedOut: legs[0].expectedOut, minimumOut: minimum)],
            alternatives: alternatives, providersCompared: providersCompared, needsApproval: needsApproval, expiresAt: expiresAt,
            execution: execution, parts: parts, unanchored: unanchored, singleSource: singleSource
        )
        raised.transferFee = transferFee
        raised.marketDeviationBps = marketDeviationBps
        return raised
    }

    public func choosing(_ alternative: Alternative) -> TradeQuote? {
        guard alternatives.contains(alternative), EVMTradeQuoteMapping.provider(named: alternative.provider) != nil else { return nil }
        var others = alternatives.filter { $0 != alternative }
        if execution == .transactions, legs.count == 1, EVMTradeQuoteMapping.provider(named: legs[0].provider) != nil,
           !others.contains(where: { $0.provider == legs[0].provider }) {
            others.append(Alternative(provider: legs[0].provider, out: minimumOut, deviationBps: marketDeviationBps))
        }
        var chosen = TradeQuote(
            sell: sell, buy: buy, amountIn: amountIn, expectedOut: alternative.out, minimumOut: alternative.out,
            priceImpactPercent: priceImpactPercent, networkFees: [], providerFeeNote: nil,
            legs: [Leg(provider: alternative.provider, fraction: 1, amountIn: amountIn, expectedOut: alternative.out)],
            alternatives: others.sorted { $0.out > $1.out }, providersCompared: providersCompared,
            // Outro provedor, outro contrato que gasta: a autorizacao pode faltar. A revisao diz.
            needsApproval: needsApproval || sell.kind != .native, expiresAt: expiresAt, execution: .transactions, parts: nil,
            unanchored: unanchored, singleSource: singleSource
        )
        chosen.transferFee = transferFee
        // O desvio da alternativa, estimado pelo garantido dela contra o da escolhida (a rodada so guarda o garantido): quem
        // garante menos fica mais abaixo da referencia. O plano mede de novo na recotacao e confere o aceite.
        // B3: com o desvio medido da propria alternativa (`Alternative.deviationBps`), vale ele. A ordem imediata da CoW da fria
        // nao tinha desvio nenhum, e o router escolhido na rota saia sem aviso.
        if let measured = alternative.deviationBps {
            chosen.marketDeviationBps = measured
        } else if let deviation = marketDeviationBps, !minimumOut.isZero, deviation < 10_000 {
            let kept = BigUInt(UInt64(10_000 - max(deviation, -10_000))) * alternative.out / minimumOut
            chosen.marketDeviationBps = 10_000 - Int(min(kept.uint64 ?? 20_000, 20_000))
        }
        return chosen
    }
}

/// c-219: o cartao da revisao da troca com mais de uma transacao, igual no iOS e no Android, dito pelo que cada rede assina de
/// verdade. Na EVM, a autorizacao do token e depois a troca. No XRP Ledger, o `TrustSet` (a linha de confianca do token comprado,
/// com o limite de um trilhao de unidades) e depois o `OfferCreate`: a linha que fica prende a reserva de um objeto da conta
/// enquanto existir (a mesma linha "Reserva" do plano). Na Stellar o `ChangeTrust` vai na mesma transacao da troca, e a Solana
/// assina uma so: la o cartao nao aparece; se um plano dessas redes viesse com mais de uma, so o titulo, sem dizer o que nao se
/// sabe.
public enum TradeTransactionsNote {
    public static func title(count: Int) -> String {
        kitText("Você vai assinar \(count) transações de uma vez")
    }

    public static func message(_ family: ChainFamily) -> String? {
        switch family {
        case .evm:
            return kitText("A autorização do token vai antes e a troca logo depois, em transações separadas. Se a troca não sair, a autorização continua valendo, só para este valor e só para o contrato desta troca.")
        case .xrpl:
            return kitText("A linha de confiança do token vai antes e a troca logo depois, em transações separadas. Se a troca não sair, a linha de confiança fica aberta: ela só permite que a sua conta receba e guarde esse token, e a reserva dela fica presa enquanto a linha existir.")
        default:
            return nil
        }
    }
}

/// O aceite do dono para a cotacao abaixo do preco de mercado (`TradeQuote.belowMarketBps`), igual no iOS e no Android. Prende
/// a carteira e o par (`pair`, a chave que a tela ja usa), a execucao (de uma vez ou em partes), o minimo que a tela mostrou,
/// o valor a pagar e o desvio visto. Vale enquanto o pedido e o mesmo, o minimo nao piora, o valor a pagar nao sobe e o desvio
/// fica na mesma faixa, no maximo `TradeMarketGap.marginBps` pior.
public struct TradeBelowMarketAcceptance: Equatable, Sendable {
    public let pair: String
    public let amountIn: BigUInt
    public let inParts: Bool
    public let minimum: BigUInt
    public let deviationBps: Int

    /// O aceite da cotacao na tela; `nil` quando ela nao pede aviso.
    public init?(pair: String, quote: TradeQuote, inParts: Bool) {
        guard let deviation = quote.belowMarketBps(inParts: inParts) else { return nil }
        let parts = inParts && quote.parts != nil
        self.pair = pair
        self.amountIn = quote.amountIn
        self.inParts = parts
        self.minimum = quote.minimumOut(inParts: parts)
        self.deviationBps = deviation
    }

    public func covers(pair: String, quote: TradeQuote, inParts: Bool) -> Bool {
        guard quote.belowMarketBps(inParts: inParts) != nil else { return true }
        let parts = inParts && quote.parts != nil
        return pair == self.pair && quote.amountIn <= amountIn && parts == self.inParts && quote.minimumOut(inParts: parts) >= minimum
            && TradeMarketGap.covers(accepted: deviationBps, current: quote.belowMarketBps(inParts: inParts))
    }
}

public struct TradeRequest: Sendable {
    public let walletID: UUID
    public let chain: Chain
    public let account: DerivedAccount
    public let sell: Asset
    public let buy: Asset
    public let amountIn: BigUInt
    public let slippageBasisPoints: Int
    /// EVM: a fila local de transacoes desta conta ainda em transito (`PendingNonceQueue`).
    public let nonceQueue: PendingNonceQueue?
    /// O dono escolheu a troca em partes (`TradeQuote.parts`).
    public let inParts: Bool
    /// O dono marcou que entende o risco da cotacao sem comparacao (`TradeQuote.unanchored`).
    public let acceptsUnanchored: Bool
    /// Quem assina e a Escalibur Cold (decisao do dono, 27/11/2026: a fria faz tudo o que a quente faz, so muda quem assina).
    /// As fontes, a divisao entre elas e as conferencias sao as da quente; o que muda e o prazo dos routers que gravam um
    /// (20 minutos, `TradeIntent.coldRouterDeadline`), as redes de cada fonte que o aparelho le (`coldProviders(on:)`) e,
    /// alem das fontes da quente, a ordem imediata da CoW como opcao.
    public let signsOnColdDevice: Bool

    /// As fontes da troca imediata que a Escalibur Cold le e mostra (`escalibur_swaps.py`, `escalibur_aggregators.py` e
    /// `escalibur_uniswap.py` do firmware, branch escalibur-uniswap), nas formas que os `*Calldata.swift` montam, com a taxa
    /// da Escalibur desligada (`TradeFeeSchedule.escaliburFee`).
    public static let coldSignableProviders: Set<TradeProvider> = [.pancakeswap, .shibaswap, .uniswap, .velora, .kyberSwap, .lifi, .de1]

    /// As redes de cada fonte no aparelho (`ColdDeviceNetworks`). PancakeSwap e ShibaSwap: as redes em que o app tem o router.
    public static var coldProviderChains: [TradeProvider: Set<UInt64>] { ColdDeviceNetworks.providerChainIDs }

    /// As redes EVM que o aparelho tem (`ColdDeviceNetworks`). Unichain e Sonic ainda nao: la a fria nao cota.
    public static var coldEVMChainIDs: Set<UInt64> { ColdDeviceNetworks.evmChainIDs }

    /// As fontes que a fria assina nesta rede.
    public static func coldProviders(on chain: Chain) -> Set<TradeProvider> {
        guard let id = chain.evmChainID, coldEVMChainIDs.contains(id) else { return [] }
        return coldSignableProviders.filter { coldProviderChains[$0]?.contains(id) ?? true }
    }

    /// A calldata que o aparelho le numa troca pelas fontes da lista (`ColdEVMOrder.maximumData`, firmware e2ee2da26).
    public static let coldMaximumCalldata = 8_192

    public init(
        walletID: UUID, chain: Chain, account: DerivedAccount, sell: Asset, buy: Asset, amountIn: BigUInt, slippageBasisPoints: Int,
        nonceQueue: PendingNonceQueue? = nil, inParts: Bool = false, acceptsUnanchored: Bool = false, signsOnColdDevice: Bool = false
    ) {
        self.signsOnColdDevice = signsOnColdDevice
        self.walletID = walletID
        self.chain = chain
        self.account = account
        self.sell = sell
        self.buy = buy
        self.amountIn = amountIn
        self.slippageBasisPoints = slippageBasisPoints
        self.nonceQueue = nonceQueue
        self.inParts = inParts
        self.acceptsUnanchored = acceptsUnanchored
    }

    /// A taxa por transferencia que o dono aceitou na tela, quando ela passa de 10% (`TradeTransferFee.consentBps`). O plano
    /// so sai se a taxa medida de novo nao passar desta.
    public var acceptedTransferFeeBps: UInt32?

    /// O desvio abaixo do preco de mercado que o dono aceitou na caixa (`TradeQuote.belowMarketBps`). O plano so sai se o
    /// desvio da recotacao couber nele (`TradeMarketGap.covers`: a mesma faixa, no maximo 1 ponto pior).
    public var acceptedBelowMarketBps: Int?

    /// O impacto no preco que o dono aceitou na faixa vermelha (a partir de 15%, `PriceImpact.acceptedBps`), em bps. O plano so
    /// sai se o impacto da cotacao e o da recotacao couberem nele (`TradeImpactGap.covers`: a faixa vermelha, no maximo 1 ponto
    /// pior). Decisao do dono em 09/12/2026.
    public var acceptedPriceImpactBps: Int?
}

/// "Max" na moeda nativa numa ordem limite (caca de bugs de 19/12/2026). O "Max" dava o saldo inteiro, e o plano recusava: a
/// CoW cobra o gas da autorizacao e do embrulho (`CoWPlanner`, a taxa maxima de cada um), o XRP Ledger a taxa e a reserva da
/// oferta nova (`XRPLPlanner.requireFunds`), a Stellar a taxa e a reserva da subentrada nova (`StellarPlanner.payingSide`).
/// O mesmo nas duas plataformas (c-222, pedido do dono: como nos apps de troca, sem aviso e sem segundo toque):
/// - no toque, o "Max" ja deixa de fora o que o planejador vai pedir (`reserveBeforePlan`): no XRP Ledger e na Stellar a
///   reserva da oferta, a da linha de confianca quando ela falta, e a taxa no teto de cada transacao;
/// - a recusa do plano por falta da nativa chega a tela com os numeros do proprio planejador (`LimitNativeShortfall`), e, so
///   com o "Max" escolhido e uma vez por toque (`autoRefit`), a tela desce o valor para o que cabe (`fitted`) e abre a revisao
///   de novo sozinha. A revisao mostra o valor exato que sera assinado; nada e assinado com um valor que o dono nao viu.
public struct LimitNativeShortfall: LocalizedError, Sendable, Equatable {
    /// O que o planejador pediu da nativa (a venda, a taxa maxima e a reserva nova) e o que havia.
    public let needed: BigUInt
    public let available: BigUInt
    /// O valor vendido no pedido recusado.
    public let amountIn: BigUInt
    /// O texto da recusa, o mesmo de antes.
    public let message: String

    public init(needed: BigUInt, available: BigUInt, amountIn: BigUInt, message: String) {
        self.needed = needed
        self.available = available
        self.amountIn = amountIn
        self.message = message
    }

    public var errorDescription: String? { message }

    /// c-222: a linha curta sob o "Voce vende" enquanto o "Max" na nativa vale numa ordem limite (sem icone, sem caixa).
    public static func maxNote(_ chain: Chain) -> String {
        switch chain.family {
        case .xrpl, .stellar: return kitText("Máx. já sem a taxa e a reserva da rede")
        default: return kitText("Máx. já sem a taxa da rede")
        }
    }

    /// c-222: o valor com que a tela refaz a revisao sozinha, no mesmo toque: so com o "Max" escolhido (`maxActive`), so uma vez
    /// por toque (`alreadyRefitted`) e so quando o valor recusado e o do campo. nil: a recusa de sempre (o valor digitado nunca
    /// muda sozinho).
    public static func autoRefit(_ short: LimitNativeShortfall, maxActive: Bool, alreadyRefitted: Bool, fieldAmount: BigUInt?) -> BigUInt? {
        guard maxActive, !alreadyRefitted, fieldAmount == short.amountIn else { return nil }
        return short.fitted
    }

    /// O valor que cabe: o pedido menos o que faltou, e mais um quarto do custo que nao e a venda (a taxa e a reserva) de folga,
    /// para a taxa da leitura seguinte (na EVM, o preco do gas pode subir entre as duas). nil quando o que faltou nao e da venda
    /// (so a taxa ja nao cabe) ou quando nao sobra nada.
    public var fitted: BigUInt? {
        guard needed > available, needed >= amountIn else { return nil }
        let costs = needed - amountIn
        let cut = (needed - available) + (costs + 3) / 4
        guard cut < amountIn else { return nil }
        return amountIn - cut
    }

    /// O que o "Max" na nativa deixa de fora antes do plano, numa ordem limite, a conta exata do planejador sobre o livre da
    /// tela (o saldo menos a reserva atual da conta, o mesmo gastavel dele):
    /// - XRP Ledger (`XRPLPlanner.requireFunds`): por transacao, 0,2 XRP de reserva do objeto novo e a taxa no teto da carteira
    ///   (`maxFeeDrops`); a oferta, e antes dela a linha de confianca quando falta (a taxa dela tambem sai do saldo);
    /// - Stellar (`StellarPlanner.payingSide`): por operacao, 0,5 XLM da subentrada nova e a taxa no teto
    ///   (`maxFeePerOperation`); a oferta, e o `ChangeTrust` quando a linha falta.
    /// `opensTrustline`: o comprado e um token que a conta nao mostra ter (o saldo lido so traz as linhas com saldo; sem saber,
    /// conta a linha, o lado seguro). Na EVM o gas da ordem limite (o embrulho e a autorizacao) nao e conhecido no toque: so o
    /// plano diz, e a descida automatica (`autoRefit`) cobre.
    public static func reserveBeforePlan(_ chain: Chain, opensTrustline: Bool) -> BigUInt {
        let transactions: BigUInt = opensTrustline ? 2 : 1
        switch chain.family {
        case .xrpl: return transactions * (xrplObjectReserve + XRPLPlanner.maxFeeDrops)
        case .stellar: return transactions * (stellarSubentryReserve + StellarLimits.maxFeePerOperation)
        default: return TradeQuote.nativeReserveBeforeQuote(chain)
        }
    }

    /// A reserva por objeto do XRP Ledger hoje (0,2 XRP, a mesma de `nativeReserveForMax`) e a por subentrada da Stellar (0,5 XLM).
    static let xrplObjectReserve: BigUInt = 200_000
    static let stellarSubentryReserve: BigUInt = 5_000_000

    /// c-222: o comprado pede linha de confianca nova no XRP Ledger ou na Stellar? `held`: o saldo que a tela le do comprado
    /// (nil ou zero: a conta nao mostra a linha, e conta como nova).
    public static func opensTrustline(buy: Asset?, held: BigUInt?) -> Bool {
        guard let buy, buy.kind != .native else { return false }
        return held?.isZero ?? true
    }

    /// A recusa do planejador por falta da nativa, quando o pedido vende a nativa: os numeros dela, com o texto que a tela
    /// mostraria. Qualquer outra recusa: nil, e o texto de sempre.
    public static func from(_ error: Error, sellsNative: Bool, amountIn: BigUInt, message: String) -> LimitNativeShortfall? {
        guard sellsNative else { return nil }
        let numbers: (needed: BigUInt, available: BigUInt)?
        switch error {
        case CoWRefusal.plan(.insufficientNativeBalance(let needed, let available)): numbers = (needed, available)
        case DualLimitRefusal.plan(.insufficientNativeBalance(let needed, let available)): numbers = (needed, available)
        case DualLimitRefusal.cow(.plan(.insufficientNativeBalance(let needed, let available))): numbers = (needed, available)
        case EVMPlanError.insufficientNativeBalance(let needed, let available): numbers = (needed, available)
        case XRPLPlanError.insufficientFunds(let spendable, let required): numbers = (required, spendable)
        case StellarPlanError.insufficientBalance(let available, let required, let asset) where asset.isNative: numbers = (required, available)
        default: numbers = nil
        }
        guard let numbers else { return nil }
        return LimitNativeShortfall(needed: numbers.needed, available: numbers.available, amountIn: amountIn, message: message)
    }
}

/// A ordem aberta num livro so que ganha a gemea no outro (`LimitOrderRequest.twinOf`).
public enum LimitTwinTarget: Sendable, Equatable {
    /// A ordem que ja esta na CoW, pelo UID (hex com `0x`): a nova vai para a 1inch.
    case cow(uid: String)
    /// A ordem que ja esta so na 1inch, pelo hash (hex com `0x`): a nova vai para a CoW.
    case oneInch(hash: String)
}

public struct LimitOrderRequest: Sendable {
    public let walletID: UUID
    public let chain: Chain
    public let account: DerivedAccount
    public let sell: Asset
    public let buy: Asset
    public let amountIn: BigUInt
    /// Quanto o dono recebe, calculado localmente a partir do preco-alvo digitado.
    public let minimumOut: BigUInt
    /// Por quanto tempo a ordem vale. nil: ate o dono cancelar. Na Stellar e no XRP Ledger
    /// a oferta vai sem prazo; na CoW, que exige um, a ordem vale o maximo pratico do
    /// protocolo (`CoWProtocol.untilCancelledValidity`) e a revisao diz isso.
    public let validFor: TimeInterval?
    /// EVM: a fila local de transacoes desta conta ainda em transito (`PendingNonceQueue`).
    public let nonceQueue: PendingNonceQueue?
    /// Editando: o UID da ordem substituida, ja cancelada na cadeia (a edicao espera o cancelamento
    /// confirmar, `CancellationWait`). A CoW ainda pode lista-la ate indexar o cancelamento, e ela sai
    /// da soma das ordens abertas (segunda passada da auditoria de 03/11/2026).
    public let replacing: String?
    /// Esta ordem e uma de varias assinadas juntas na Escalibur Cold ("Assinar tudo na Cold"), antes de qualquer uma ir a
    /// CoW: o plano conta as outras da lista que vendem o mesmo token, e a autorizacao exata cobre a soma delas uma vez so.
    public let batch: LimitOrderBatch?
    /// Quem assina e a Escalibur Cold. No XRP Ledger e na Stellar, o prazo da transacao (LastLedgerSequence, timeBounds)
    /// passa a ser o da fria (`SigningWindow.coldDevice`): a revisao no aparelho, a passphrase e a leitura da volta levam
    /// minutos. Na CoW nada muda: a ordem assinada tem o prazo dela.
    public let signsOnColdDevice: Bool
    /// A Escalibur Cold desta ordem monta a ordem da 1inch com a FeeTaker (firmware 2.13.1.6 ou mais novo com o lote v2,
    /// `ColdBatch.signsOneInch`, decidido pelo app com o que o aparelho informou). Sem isso, a fria so cria na CoW, e o motor
    /// recusa a 1inch por baixo. Fora da fria, nao conta.
    public var coldSignsOneInch = false
    /// EVM: onde a ordem vai (so CoW, so 1inch, ou as duas). Fora da EVM, sempre o livro da rede.
    public let venue: LimitOrderVenue
    /// EVM: a ordem nova e a gemea, no outro livro, de uma ordem que ja esta aberta (`LimitTwinTarget`, pedido do dono em
    /// 14/12/2026). `venue` e o livro novo: `.oneInch` para a gemea de uma ordem da CoW, `.cow` para a de uma da 1inch. A venda
    /// e o minimo sao os da ordem que ja existe, e o prazo e o dela (`validFor` nao conta). O motor confere a ordem que ja
    /// existe antes de montar. Nunca junto com editar, renovar, a lista da fria ou a fria.
    public var twinOf: LimitTwinTarget?
    /// Pentest de 15/12/2026, I3: "Renovar todas" conta o prazo (`validFor`) desta hora, uma so por rodada do lote e gravada com
    /// os registros, e nao da hora em que cada bloco e assinado. Os blocos de uma rodada (e a retomada) dao os mesmos prazos,
    /// e as ordens iguais repetidas continuam 2 minutos uma da outra (UIDs diferentes). nil: conta de agora, como sempre.
    public var validFrom: Date?

    /// I3: o prazo contado de `now` que vence no mesmo segundo que `validFrom` + `validFor` (meio segundo de folga para o
    /// arredondamento para baixo do planejador). Sem `validFrom`, o `validFor` de sempre. Nunca acima do `validFor` (a folga
    /// passaria dos 30 dias no mesmo segundo da base; o vencimento, arredondado para baixo, e o mesmo).
    public func validFor(at now: Date) -> TimeInterval? {
        guard let validFor, let validFrom else { return validFor }
        return min(validFor, validFrom.timeIntervalSince1970.rounded(.down) + validFor + 0.5 - now.timeIntervalSince1970)
    }
    /// A fria que nao monta a ordem da 1inch: so a CoW (`LimitOrderVenue.options` com `cold`).
    public var coldWithoutOneInch: Bool { signsOnColdDevice && !coldSignsOneInch }
    /// Renovando as gemeas de uma ordem nas duas: a faixa do invalidador da gemea antiga na 1inch (do registro do app). A
    /// nova so e montada com essa faixa cancelada na rede (o cancelamento da 1inch minerado e que deu certo), nunca com a
    /// antiga ainda valendo ao lado da nova.
    public let replacingOneInchSlot: UInt64?
    /// O cancelamento da gemea antiga na 1inch, do registro (o hash dela e a transacao `cancelOrders` do dono). A palavra da
    /// faixa com os bits 0 e 1 nao separa "cancelada" de "executada e depois cancelada": so com a prova do bloco do
    /// cancelamento (`TradeStateReader.oneInchCancelOutcome`) a nova e montada (revisao de seguranca de 07/12/2026).
    public let replacingOneInchCancel: OneInchCancelReference?
    /// As ordens da 1inch desta carteira que o app guardou (`OneInchOrderRecord`): entram na soma das abertas (saldo e
    /// autorizacao) e a faixa nova nunca e a de uma delas, mesmo com a 1inch sem responder ou sem lista-las.
    public let oneInchRecords: [OneInchOrderRecord]
    /// A carteira entra na checagem de segundo plano (a com passphrase nao entra; no iPhone, so com a atualizacao em segundo
    /// plano ligada). Nao muda o texto da revisao da ordem nas duas, que nao promete aviso (pedido do dono, 10/12/2026). O
    /// app nao cancela nada sozinho (decisao do dono, 07/12/2026).
    public let backgroundWatch: Bool
    /// Editando ou renovando uma ordem da CoW: o cancelamento na rede dela (o UID, a transacao `invalidateOrder` e a base,
    /// `CoWCancelBase`). O `filledAmount` no maximo nao diz se a antiga executou antes: a nova so e montada com a prova de
    /// que nao (`TradeEngine.requireCoWCancelled`; pentest final de 07/12/2026).
    public let replacingCoWCancel: CoWCancelReference?
    /// Quanto da ordem substituida a lista mostrava como ja vendido quando o dono abriu a edicao (o total menos o que
    /// faltava). A nova foi pensada com esse numero: se a rede mostrar mais que isso na antiga, a nova nao e montada.
    public let replacingShownSold: BigUInt

    /// O lugar de uma ordem no "Assinar tudo na Cold".
    public struct LimitOrderBatch: Sendable, Equatable {
        /// O que as outras ordens da lista vendem do mesmo token: entra na soma das abertas (saldo e autorizacao).
        public let othersSelling: BigUInt
        /// Um plano anterior da lista ja autoriza a soma deste token: este nao autoriza de novo.
        public let allowanceCoveredByEarlier: Bool
        /// Quantas transacoes os planos anteriores da lista ja montaram (os nonces seguem depois delas; no XRP Ledger e na
        /// Stellar, a Sequence).
        public let plannedAhead: UInt64
        /// XRP Ledger e Stellar: os objetos que os planos anteriores da lista criam (ofertas e linhas de confianca), que
        /// prendem reserva antes desta.
        public let objectsAhead: UInt32
        /// XRP Ledger e Stellar: os ativos (`Asset.id`) cuja linha de confianca um plano anterior da lista ja abre: esta nao
        /// abre de novo.
        public let trustlinesAhead: Set<String>
        /// "Renovar todas" na quente (pedido do dono, 14/12/2026), so EVM. A 1inch tem o seu proprio spender (o contrato dela):
        /// o que as outras ordens novas do lote vendem do mesmo token NA 1INCH entra na soma das abertas dela (saldo e
        /// autorizacao exata ao contrato da 1inch), separado de `othersSelling`, que e so o da CoW (o VaultRelayer).
        public let oneInchOthersSelling: BigUInt
        /// Um plano anterior do lote ja autoriza a soma deste token ao contrato da 1inch: este nao autoriza de novo.
        public let oneInchAllowanceCoveredByEarlier: Bool
        /// As faixas do invalidador da 1inch que os planos anteriores do lote ja tomaram: a faixa nova nunca e uma delas
        /// (somadas as faixas que o app ja conhece). O lote ainda confere, depois de montar, que nenhuma se repete.
        public let oneInchSlotsAhead: Set<UInt64>
        /// Os UIDs das ordens ANTIGAS da CoW das outras linhas do lote, ja com o cancelamento provado por quem monta o lote
        /// (`RenewBatchComposer`). Cancelamento fora da cadeia: a CoW deixa de lista-las na hora; se alguma ainda aparecer
        /// como aberta na lista da CoW, a lista e a prova discordam, e o plano e recusado (nunca contar a antiga E a nova na
        /// autorizacao exata ao VaultRelayer).
        public let replacedAlso: [String]
        /// "Renovar todas" (15/12/2026): as leituras da 1inch da volta da montagem (`OneInchRoundReads`), as mesmas para todas
        /// as ordens da volta. nil: cada plano le as dele, como uma ordem so.
        var oneInchReads: OneInchRoundReads?

        public init(othersSelling: BigUInt, allowanceCoveredByEarlier: Bool, plannedAhead: UInt64, objectsAhead: UInt32 = 0,
                    trustlinesAhead: Set<String> = [], oneInchOthersSelling: BigUInt = 0, oneInchAllowanceCoveredByEarlier: Bool = false,
                    oneInchSlotsAhead: Set<UInt64> = [], replacedAlso: [String] = []) {
            self.othersSelling = othersSelling
            self.allowanceCoveredByEarlier = allowanceCoveredByEarlier
            self.plannedAhead = plannedAhead
            self.objectsAhead = objectsAhead
            self.trustlinesAhead = trustlinesAhead
            self.oneInchOthersSelling = oneInchOthersSelling
            self.oneInchAllowanceCoveredByEarlier = oneInchAllowanceCoveredByEarlier
            self.oneInchSlotsAhead = oneInchSlotsAhead
            self.replacedAlso = replacedAlso
        }
    }

    public init(
        walletID: UUID, chain: Chain, account: DerivedAccount, sell: Asset, buy: Asset, amountIn: BigUInt, minimumOut: BigUInt,
        validFor: TimeInterval?, nonceQueue: PendingNonceQueue? = nil, replacing: String? = nil, batch: LimitOrderBatch? = nil,
        signsOnColdDevice: Bool = false, venue: LimitOrderVenue = .cow, replacingOneInchSlot: UInt64? = nil, backgroundWatch: Bool = true,
        replacingOneInchCancel: OneInchCancelReference? = nil, oneInchRecords: [OneInchOrderRecord] = [],
        replacingCoWCancel: CoWCancelReference? = nil, replacingShownSold: BigUInt = 0
    ) {
        self.replacingCoWCancel = replacingCoWCancel
        self.replacingShownSold = replacingShownSold
        self.replacingOneInchSlot = replacingOneInchSlot
        self.replacingOneInchCancel = replacingOneInchCancel
        self.oneInchRecords = oneInchRecords
        self.backgroundWatch = backgroundWatch
        self.signsOnColdDevice = signsOnColdDevice
        self.venue = venue
        self.batch = batch
        self.replacing = replacing
        self.walletID = walletID
        self.chain = chain
        self.account = account
        self.sell = sell
        self.buy = buy
        self.amountIn = amountIn
        self.minimumOut = minimumOut
        self.validFor = validFor
        self.nonceQueue = nonceQueue
    }
}

/// O cancelamento na rede de uma ordem da 1inch do dono: o hash dela, a transacao `cancelOrders` (hex com `0x`), a base
/// (`OneInchCancelBase`: o bloco em que a faixa estava aberta, lido ao montar) e se a prova ja foi lida e gravada.
public struct OneInchCancelReference: Sendable, Equatable {
    public let orderHash: [UInt8]
    public let transaction: String
    public let base: OneInchCancelBase?
    /// A prova ja foi lida uma vez (`oneInchCancelProved` no registro): com a faixa fechada, nada e lido de novo.
    public var proved: Bool

    public init(orderHash: [UInt8], transaction: String, base: OneInchCancelBase?, proved: Bool = false) {
        self.orderHash = orderHash
        self.transaction = transaction
        self.base = base
        self.proved = proved
    }

    /// O hash em hex minusculo com `0x`, como nos registros.
    public var hashText: String { Hex.encode(orderHash, prefix: true).lowercased() }

    /// A referencia do registro das gemeas, se ele guardou a transacao; senao, a que ficou na memoria deste processo
    /// (`OneInchCancelMemory`: a gravacao recusada).
    public init?(twin: DualLimitTwin) {
        guard let hash = Hex.decode(twin.oneInchHash), hash.count == 32 else { return nil }
        guard let transaction = twin.oneInchCancelTx else {
            guard let kept = OneInchCancelMemory.reference(hash: twin.oneInchHash) else { return nil }
            self = kept
            return
        }
        self.init(orderHash: hash, transaction: transaction, base: twin.oneInchCancelBase, proved: twin.oneInchCancelProved == true)
    }

    /// A referencia do registro da ordem da 1inch, se ele guardou o cancelamento; senao, a da memoria.
    public init?(record: OneInchOrderRecord) {
        guard let hash = record.hashBytes else { return nil }
        guard let transaction = record.cancelTx else {
            guard let kept = OneInchCancelMemory.reference(hash: record.orderHash) else { return nil }
            self = kept
            return
        }
        self.init(orderHash: hash, transaction: transaction, base: record.cancelBase, proved: record.cancelProved == true)
    }
}

/// O cancelamento na rede de uma ordem da CoW do dono (`invalidateOrder`): o UID, a transacao (hex com `0x`), a base
/// (`CoWCancelBase`: o bloco e o `filledAmount` lidos ao montar; nil se a rede nao respondeu, e ai nada se prova) e se a
/// prova ja foi lida nesta revisao.
public struct CoWCancelReference: Sendable, Equatable {
    public let uid: [UInt8]
    /// Na rede: a transacao `invalidateOrder`. Fora da cadeia: vazio (nao ha transacao).
    public let transaction: String
    public let base: CoWCancelBase?
    public var proved: Bool
    /// "Renovar todas" na quente (pedido do dono, 14/12/2026): o cancelamento FORA DA CADEIA (`OrderCancellations` assinado,
    /// aceito pela API da CoW), e a hora em que foi aceito (a maior entre o relogio do aparelho e a hora da rede lida logo
    /// depois). nil: o cancelamento na rede de sempre. A prova dos dois e diferente e nunca se mistura
    /// (`TradeEngine.requireCoWCancelled` escolhe pela referencia): o fora da cadeia nunca passa por prova da rede.
    public let offchainAcceptedAt: Date?

    public init(uid: [UInt8], transaction: String, base: CoWCancelBase?, proved: Bool = false) {
        self.uid = uid
        self.transaction = transaction
        self.base = base
        self.proved = proved
        self.offchainAcceptedAt = nil
    }

    /// O cancelamento fora da cadeia, aceito pela CoW em `acceptedAt`: sem transacao, sem base, sem prova lida.
    public init(offchainUID uid: [UInt8], acceptedAt: Date) {
        self.uid = uid
        self.transaction = ""
        self.base = nil
        self.proved = false
        self.offchainAcceptedAt = acceptedAt
    }

    public var isOffchain: Bool { offchainAcceptedAt != nil }

    /// O UID em hex minusculo com `0x`, como nos registros.
    public var uidText: String { Hex.encode(uid, prefix: true).lowercased() }

    /// A referencia do registro das gemeas, se ele guardou o cancelamento da CoW.
    public init?(twin: DualLimitTwin) {
        guard let uid = twin.cowUIDBytes, let transaction = twin.cowCancelTx else { return nil }
        self.init(uid: uid, transaction: transaction, base: twin.cowCancelBase, proved: twin.cowCancelProved == true)
    }
}

/// A4 (caca de bugs de 09/12/2026): a leitura da prova do cancelamento falhou agora (operador sem resposta, um bloco
/// atrasado, as duas fontes discordando, a API da CoW muda). Nao e veredito: a espera do cancelamento
/// (`CancellationWait.untilCoWCancelled` e `untilOneInchClosed`) le de novo ate o prazo, como a abertura do app ja fazia
/// (`replacementState`). Quem nao espera mostra o texto, o mesmo de antes.
public struct CancelProofReadFailure: Error, LocalizedError, Sendable, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Como a prova do cancelamento da antiga e lida (re-auditoria de 16/12/2026). `strictFinality`: a Escalibur Cold, que espera o
/// bloco definitivo pela politica de antes (`OneInchFinality.finalPolicy`). `stampProved`: quem chama grava a marca `proved`
/// (a espera da tela de uma ordem); so entao a prova e lida uma segunda vez pela politica de antes. A montagem, a espera do
/// lote e a retomada passam falso: leem uma vez.
public struct CancelProofOptions: Sendable, Equatable {
    public var strictFinality: Bool
    public var stampProved: Bool
    public init(strictFinality: Bool = false, stampProved: Bool = true) {
        self.strictFinality = strictFinality
        self.stampProved = stampProved
    }
}

/// A conferencia da ordem antiga da CoW antes de montar a nova (`TradeEngine.requireCoWCancelled`).
public enum CoWCancelCheck: Sendable, Equatable {
    /// Cancelada na rede, com a prova de que nao executou alem do que a tela mostrava. `provedNow`: a prova foi lida agora.
    case proved(provedNow: Bool)
    /// O cancelamento esta num bloco que a rede ainda nao da como definitivo: espere e confira de novo
    /// (`CancellationWait.untilCoWCancelled`).
    case waitingFinality
}

/// Os cancelamentos da 1inch deste processo, na memoria: a gravacao nos metadados pode ser recusada, e a renovacao e o vigia
/// ainda precisam da transacao e da base para a prova (revisao de 07/12/2026). Nunca vai a disco. Igual no iOS e no Android.
/// O app usa a do processo (`shared`); os testes, cada motor a sua.
public final class OneInchCancelMemory: @unchecked Sendable {
    public static let shared = OneInchCancelMemory()

    private let lock = NSLock()
    private var kept: [String: OneInchCancelReference] = [:]

    public init() {}

    public func remember(_ reference: OneInchCancelReference) {
        lock.withLock { kept[reference.hashText] = reference }
    }

    /// A prova lida: fica marcada tambem aqui.
    public func markProved(hash: String) {
        lock.withLock { kept[hash.lowercased()]?.proved = true }
    }

    public func reference(hash: String) -> OneInchCancelReference? {
        lock.withLock { kept[hash.lowercased()] }
    }

    /// Ao travar e ao apagar tudo.
    public func forgetAll() {
        lock.withLock { kept = [:] }
    }

    public static func remember(_ reference: OneInchCancelReference) { shared.remember(reference) }
    public static func markProved(hash: String) { shared.markProved(hash: hash) }
    public static func reference(hash: String) -> OneInchCancelReference? { shared.reference(hash: hash) }
    /// O apagar tudo: com os cancelamentos saem os registros nao gravados (`OneInchSigningMemory`) e os blocos em que as
    /// ordens foram vistas abertas (`OneInchFillMemory`), que tambem so moram na memoria e sao da carteira.
    public static func forgetAll() {
        shared.forgetAll()
        OneInchSigningMemory.shared.forgetAll()
        OneInchFillMemory.shared.forgetAll()
    }
}

/// A conferencia da gemea antiga na 1inch antes de renovar (`TradeEngine.requireOneInchClosed`).
public enum OneInchCancelCheck: Sendable, Equatable {
    /// Encerrada na rede, com a prova de que nao executou antes. `provedNow`: a prova foi lida agora, e o app a grava no
    /// registro (`oneInchCancelProved`) para nao ler de novo.
    case closed(provedNow: Bool)
    /// O cancelamento esta num bloco que a rede ainda nao da como definitivo: espere e confira de novo
    /// (`CancellationWait.untilOneInchClosed`).
    case waitingFinality
}

/// O que o app grava antes de a ordem da 1inch sair (`TradeEngine.oneInchSigning`): o registro da ordem e, nas duas, o das
/// gemeas.
public struct OneInchSigning: Sendable, Equatable {
    public let record: OneInchOrderRecord
    public let twin: DualLimitTwin?

    public init(record: OneInchOrderRecord, twin: DualLimitTwin?) {
        self.record = record
        self.twin = twin
    }

    /// O que gravar ANTES do envio (14/12/2026): o registro e a gemea marcados como nao enviados (`OneInchOrderRecord.attempted`
    /// falso). Morto o processo antes do POST, a proxima leitura os tira, em vez de mostrar uma ordem que ninguem recebeu.
    public var markedUnsent: OneInchSigning { marked(false) }

    /// O que gravar logo antes do POST a 1inch (o `beforeOneInch` do envio) e depois dele: a ordem pode estar com ela.
    public var markedAttempted: OneInchSigning { marked(true) }

    private func marked(_ attempted: Bool) -> OneInchSigning {
        var record = record
        record.attempted = attempted
        var twin = twin
        twin?.oneInchAttempted = attempted
        return OneInchSigning(record: record, twin: twin)
    }
}

/// Os registros de ordens da 1inch (e das gemeas) que o app nao conseguiu gravar, nem antes nem depois do envio, na memoria
/// deste processo (pentest final de 07/12/2026). Sem o registro das gemeas, a da CoW aparecia como uma ordem simples, com o
/// Editar, enquanto a da 1inch seguia valendo. A lista e a edicao leem daqui junto com os metadados, e a lista tenta gravar
/// de novo a cada leitura; gravado, sai daqui. Nunca vai a disco. Igual no iOS e no Android.
public final class OneInchSigningMemory: @unchecked Sendable {
    public static let shared = OneInchSigningMemory()

    private let lock = NSLock()
    private var kept: [String: (signing: OneInchSigning, chain: Chain)] = [:]
    /// Os envios da 1inch deste processo (`OneInchOrderRecords.SendState`): o que separa o registro gravado antes de um envio
    /// em curso do de um envio que nunca chegou a 1inch.
    private let sendState: OneInchOrderRecords.SendState

    public init(sendState: OneInchOrderRecords.SendState = .shared) {
        self.sendState = sendState
    }

    public func remember(_ signing: OneInchSigning, chain: Chain) {
        lock.withLock { kept[signing.record.orderHash] = (signing, chain) }
    }

    /// Gravado nos metadados (ou a ordem nao saiu do aparelho): sai da memoria.
    public func forget(hash: String) {
        lock.withLock { kept[hash.lowercased()] = nil }
    }

    public func pending() -> [(signing: OneInchSigning, chain: Chain)] {
        lock.withLock { Array(kept.values) }
    }

    /// As gemeas guardadas mais as da memoria que ainda nao estao nelas. Sem as que ligam uma ordem da 1inch que nunca saiu
    /// do aparelho (`OneInchOrderRecords.neverSent`, 14/12/2026): todo leitor do app passa por aqui (a lista, a edicao, o
    /// "Renovar todas", o envio, o cancelamento), e nenhum liga a da CoW a uma ordem que ninguem recebeu.
    public func twins(adding stored: [DualLimitTwin]) -> [DualLimitTwin] {
        let known = Set(stored.map(\.id))
        return (stored + pending().compactMap(\.signing.twin).filter { !known.contains($0.id) })
            .filter { !OneInchOrderRecords.neverSent($0, state: sendState) }
    }

    /// Os registros guardados mais os da memoria que ainda nao estao neles. Sem os de uma ordem que nunca saiu do aparelho
    /// (`OneInchOrderRecords.neverSent`, 14/12/2026): nenhum leitor do app (a lista, as somas do saldo e da autorizacao, as
    /// faixas conhecidas, o "Renovar todas", o cancelamento) a trata como uma ordem na 1inch. O de um envio em curso neste
    /// processo, ou ja tentado, continua, como sempre.
    public func records(adding stored: [OneInchOrderRecord]) -> [OneInchOrderRecord] {
        let known = Set(stored.map(\.orderHash))
        return (stored + pending().map(\.signing.record).filter { !known.contains($0.orderHash) })
            .filter { !OneInchOrderRecords.neverSent($0, state: sendState) }
    }

    /// Ao travar e ao apagar tudo.
    public func forgetAll() {
        lock.withLock { kept = [:] }
    }
}

/// A outra ponta recusou e disse por que (a CoW recusou a ordem): enviar de novo os mesmos dados nao
/// muda nada. A tela mostra o motivo, sem o "pode ja estar a caminho" de uma resposta incerta
/// (01/11/2026). Mas e a palavra da CoW (auditoria de 03/11/2026): `notes` diz o que ja entrou na
/// rede antes (a autorizacao, o embrulho do nativo), e `signedOrder` e a ordem que chegou assinada a
/// ela. Com a ordem, o app continua acompanhando ate o prazo e oferece o cancelamento na cadeia, o
/// unico que nao depende da CoW.
public struct TradeRefusedForSure: LocalizedError, Equatable, Sendable {
    public let reason: String
    public let notes: [String]
    public let signedOrder: OpenOrder?
    /// Quem parou foi o dono, pelo "Cancelar" da tela de envio da ordem limite (`LimitSubmitStop`), antes de a ordem ir a
    /// qualquer livro. O mesmo caminho da recusa certa antes de a ordem sair do aparelho; so o titulo da tela muda.
    public let stoppedByOwner: Bool
    /// G2 do "Renovar todas" (pedido do dono, 14/12/2026): a recusa foi o HTTP 429 da 1inch (pressa demais), e nada foi
    /// aceito. Para os fluxos de uma ordem nada muda: e a mesma recusa, com o mesmo texto e o mesmo caminho. So o envio em lote
    /// (`RenewBatchSender`) le esta marca: espera, confere que a ordem nao esta no livro e envia de novo.
    public let rateLimited: Bool
    /// Auditoria 2 de 17/12/2026, item 3: a sessao que assinou nao e mais a de agora (o app travou), conferida pelo motor logo
    /// antes de a ordem so da CoW (sem transacao antes) ir ao livro. Nada saiu do aparelho. O lote le como "o app travou".
    public let sessionChanged: Bool
    /// Auditoria 3 de 17/12/2026, L-B e L-C: os ids das transacoes assinadas deste plano que o motor com certeza NAO transmitiu
    /// (o plano vencido sem nada enviado, a sessao que mudou antes da transmissao). O lote tira so estas da fila local de nonces
    /// (`RenewBatchDependencies.releaseNonces`). Vazio: nada a soltar (ou nao se sabe).
    public let unbroadcast: [String]
    /// Auditoria 3 de 17/12/2026, INFO ii: as transacoes de antes deste plano (as autorizacoes, o embrulho) ja CONFIRMARAM na
    /// rede antes da recusa. O lote deixa seguir as ordens que dependem dessas autorizacoes, e nao abre o buraco de nonce.
    public let prerequisitesConfirmed: Bool
    /// Auditoria 4 de 17/12/2026, INFO b: o envio em lote parou (outra ordem ficou incerta, travou, o teto passou) e o motor
    /// conferiu isso logo antes de transmitir ou de ir ao livro (`RenewSendGate`): nada desta ordem saiu dali em diante. So o
    /// lote le esta marca (a ordem fica `notTried`); o texto (`reason`) nunca aparece.
    public let senderStopped: Bool
    public init(reason: String, notes: [String] = [], signedOrder: OpenOrder? = nil, stoppedByOwner: Bool = false, rateLimited: Bool = false,
                sessionChanged: Bool = false, unbroadcast: [String] = [], prerequisitesConfirmed: Bool = false, senderStopped: Bool = false) {
        self.senderStopped = senderStopped
        self.reason = reason
        self.notes = notes
        self.signedOrder = signedOrder
        self.stoppedByOwner = stoppedByOwner
        self.rateLimited = rateLimited
        self.sessionChanged = sessionChanged
        self.unbroadcast = unbroadcast
        self.prerequisitesConfirmed = prerequisitesConfirmed
    }
    public var errorDescription: String? { reason }
}

/// O "Cancelar" da tela de envio da ordem limite (pedido do dono, 09/12/2026): um pedido cooperativo, conferido pelo motor
/// num lugar so, logo antes do primeiro envio da ordem assinada a um livro. A decisao e atomica: ou o pedido chega antes do
/// ponto, e o motor para sem enviar nada a livro nenhum (a assinatura da ordem e descartada), ou o motor ja passou, e o pedido
/// nao muda nada (o envio segue e a tela mostra o resultado de verdade). As transacoes de antes ja transmitidas (a
/// autorizacao, o embrulho) nao sao desfeitas. Nao usa o cancelamento de `Task`: nada no meio do envio e interrompido a
/// esmo, so a espera da confirmacao termina antes e a decisao e tomada no ponto.
public final class LimitSubmitStop: @unchecked Sendable {
    private enum State { case open, stopRequested, passed }
    private let lock = NSLock()
    private var state = State.open

    public init() {}

    /// O dono tocou "Cancelar". true: o motor ainda nao passou do ponto e vai parar antes de enviar a ordem a qualquer livro.
    /// false: ja passou, e o toque nao tem efeito.
    @discardableResult
    public func request() -> Bool {
        lock.withLock {
            switch state {
            case .open, .stopRequested:
                state = .stopRequested
                return true
            case .passed:
                return false
            }
        }
    }

    /// O pedido foi aceito (o motor vai parar).
    public var requested: Bool { lock.withLock { state == .stopRequested } }

    /// O motor, no ponto da decisao: true, segue (dali em diante nenhum pedido vale); false, o dono cancelou antes.
    func pass() -> Bool {
        lock.withLock {
            switch state {
            case .open, .passed:
                state = .passed
                return true
            case .stopRequested:
                return false
            }
        }
    }
}

/// A ordem assinada saiu para a CoW e a resposta nao veio com certeza (sem resposta no prazo, erro do
/// servidor, recusa sem motivo, resposta sem o UID, "ja existe" que a consulta nao confirma): ela pode
/// estar valendo (segunda passada da auditoria de 03/11/2026). A tela de incerto mostra o que ja entrou
/// na rede, acompanha a ordem e oferece o cancelamento na cadeia; o "Enviar de novo" manda a mesma ordem.
public struct TradeSubmissionUncertain: LocalizedError, Equatable, Sendable {
    public let detail: String?
    public let notes: [String]
    public let signedOrder: OpenOrder
    public init(detail: String?, notes: [String], signedOrder: OpenOrder) {
        self.detail = detail
        self.notes = notes
        self.signedOrder = signedOrder
    }
    public var errorDescription: String? { detail }
}

/// O que o envio devolve: os ids, como `submit`, e o que a tela de concluida tem de dizer alem deles: a ordem nas duas que
/// ficou so na CoW (a 1inch recusou a parte dela, ou nao respondeu com certeza) e o registro das gemeas, que o app guarda.
public struct TradeSubmission: Sendable, Equatable {
    public let ids: [String]
    public let note: String?
    /// A ordem nas duas: o registro das gemeas (`DualLimitTwin`). O app guarda nos
    /// metadados; a lista e a checagem de segundo plano o devolvem ao motor. Vem sempre que a da CoW foi criada, tambem
    /// quando a da 1inch foi recusada ou ficou incerta (ela ja foi assinada e vale no contrato ate o prazo).
    public let twin: DualLimitTwin?
    /// A ordem nas duas cuja parte da 1inch foi recusada ou ficou sem resposta certa: ela ja foi assinada e vale no contrato
    /// da 1inch ate o prazo. A tela de concluida oferece o cancelamento na rede dela, como na ordem so da 1inch recusada.
    public let signedOrder: OpenOrder?
    /// O cancelamento da 1inch enviado: a transacao e a base de cada ordem dele, para o app gravar no registro (a prova de
    /// que chegou antes de qualquer execucao).
    public let oneInchCancels: [OneInchCancelReference]
    /// O cancelamento da CoW na rede enviado (`invalidateOrder`): a transacao e a base, para a prova de que a ordem nao
    /// executou antes (a etapa 2 da edicao e o vigia das gemeas).
    public let cowCancels: [CoWCancelReference]
    /// O cancelamento FORA DA CADEIA da CoW aceito pela API (`OrderCancellations`), uma referencia por UID, com a hora
    /// (`CoWCancelReference.offchainAcceptedAt`). Separado de `cowCancels` de proposito: quem grava `cowCancels` como
    /// `invalidateOrder` (o registro das gemeas, a etapa 2 da edicao) nunca recebe um cancelamento sem transacao.
    public let cowOffchainCancels: [CoWCancelReference]

    public init(ids: [String], note: String? = nil, twin: DualLimitTwin? = nil, signedOrder: OpenOrder? = nil,
                oneInchCancels: [OneInchCancelReference] = [], cowCancels: [CoWCancelReference] = [],
                cowOffchainCancels: [CoWCancelReference] = []) {
        self.ids = ids
        self.note = note
        self.twin = twin
        self.signedOrder = signedOrder
        self.oneInchCancels = oneInchCancels
        self.cowCancels = cowCancels
        self.cowOffchainCancels = cowOffchainCancels
    }
}

/// Em que passo esta o envio de uma ordem limite (pedido do dono, 09/12/2026): a espera da autorizacao parecia travada com um
/// titulo so. A contagem e a dos passos reais desta ordem: cada transacao de antes (a autorizacao, o embrulho do nativo) e cada
/// envio a um livro. A espera da confirmacao e um passo proprio, logo depois das transacoes de antes (14/12/2026: antes ficava
/// no numero da ultima, e o "2 de 4" parado por minutos parecia a segunda autorizacao travada), com a nota de que pode levar
/// minutos (`note`). Com um passo so (a ordem sem nada antes, num livro), sem contagem. A mesma no iOS e no Android; a etapa da
/// edicao ("Etapa 2 de 2") e outra coisa e fica acima, como sempre.
public struct LimitSubmitProgress: Sendable, Equatable {
    public enum Step: Sendable, Equatable {
        /// A autorizacao do token (ou o `approve(0)` antes dela) indo para a rede.
        case approving
        /// O embrulho da moeda nativa indo para a rede.
        case wrapping(native: String, wrapped: String)
        /// Esperando as transacoes de antes confirmarem na rede (a mesma regra de sempre; `waitForConfirmations` pergunta pela
        /// ultima e depois, uma vez, pelas outras).
        case confirming
        /// A ordem assinada indo para o livro (so na CoW, ou so na 1inch).
        case sending
        /// Nas duas: a ordem da CoW, e depois a da 1inch.
        case sendingToCoW
        case sendingToOneInch
    }

    public let step: Step
    /// De 1 a `total`.
    public let index: Int
    public let total: Int

    public init(step: Step, index: Int, total: Int) {
        self.step = step
        self.index = index
        self.total = total
    }

    public var title: String {
        switch step {
        case .approving: return kitText("Autorizando o token")
        case .wrapping(let native, let wrapped): return kitText("Transformando \(native) em \(wrapped)")
        case .confirming: return kitText("Esperando a confirmação na rede")
        case .sending: return kitText("Enviando a ordem")
        case .sendingToCoW: return kitText("Enviando a ordem à CoW")
        case .sendingToOneInch: return kitText("Enviando a ordem à 1inch")
        }
    }

    /// "1 de 2"; nil com um passo so.
    public var count: String? {
        total > 1 ? kitText("\(index) de \(total)") : nil
    }

    /// A nota embaixo do titulo, quando o passo tem uma propria (14/12/2026); nil, a nota de sempre da tela de envio. A espera
    /// da confirmacao diz que pode levar minutos: a nota de antes ("leva alguns segundos") fazia a espera longa da rede lenta
    /// parecer travada. A mesma no iOS e no Android.
    public var note: String? {
        step == .confirming ? kitText("Pode levar alguns minutos quando a rede está lenta. Não feche o app até terminar.") : nil
    }

    /// O "Cancelar" vale neste passo (`LimitSubmitStop`)? So nos passos de antes de a ordem ir a um livro: a autorizacao, o
    /// embrulho e a espera da confirmacao. Os passos do envio ao livro nunca: o motor ja passou do ponto quando os avisa.
    public var cancellable: Bool {
        switch step {
        case .approving, .wrapping, .confirming: return true
        case .sending, .sendingToCoW, .sendingToOneInch: return false
        }
    }
}

/// A nota da tela de envio da ordem (e da troca pela CoW): "precisa de uma confirmacao antes" so quando o plano leva pelo menos
/// uma transacao na rede antes da ordem assinada. Antes a conta era "a ultima e mensagem e ha mais de uma", e a ordem nas duas
/// sem autorizacao (duas mensagens, nenhuma transacao) dizia que esperava uma confirmacao que nao existe. A mesma no iOS e no
/// Android.
public enum LimitSendingNote {
    public static func waitsForConfirmation(_ plan: SigningPlan) -> Bool {
        plan.transactions.last is EIP712ValidatedMessage && plan.transactions.contains { !($0 is EIP712ValidatedMessage) }
    }
}

/// A ordem aberta igual a uma ordem limite nova (item 5 de 17/12/2026 no Android; auditoria de 19/12/2026, M2, no iOS): a mesma
/// rede, venda, compra, valor e minimo, num dos livros pedidos. A tentativa sem resposta que entrou no livro, e o dono que monta
/// de novo a mesma ordem, deixariam duas. A regra das duas plataformas: a revisao diz que ha uma igual aberta (e quando foi
/// criada, se o livro diz), e nada e assinado sem o dono marcar que quer outra igual.
///
/// Auditoria de 19/12/2026 (c-206), M1: o XRP Ledger e a Stellar nao dizem quando a oferta foi criada, nem a lista da 1inch
/// sempre: a igual sem data conta, com a idade desconhecida. A janela de 30 minutos so vale para o livro que da a data. A oferta
/// igual antiga que o dono mantem de proposito tambem aparece: a marca "Criar outra ordem igual mesmo assim" segue.
public enum LimitEqualOrder {
    /// Quanto tempo depois de criada uma ordem aberta igual (com a data do livro) ainda e dita na revisao da nova.
    public static let window: TimeInterval = 30 * 60
    /// Quanto a revisao espera pela lista das ordens desta rede, quando ela ainda nao foi lida depois do ultimo envio.
    public static let listWait: TimeInterval = 4

    /// A ordem aberta igual: quando a mais nova foi criada, ou nil quando o livro nao diz (idade desconhecida).
    public struct Match: Sendable, Equatable {
        public let createdAt: Date?
        public init(createdAt: Date?) { self.createdAt = createdAt }

        /// Ha quantos minutos (pelo menos 1), ou nil com a idade desconhecida.
        public func minutes(now: Date = Date()) -> Int? {
            createdAt.map { Swift.max(1, Int(now.timeIntervalSince($0) / 60)) }
        }
    }

    /// A ordem aberta igual ao pedido, ou nil. A gemea ("Criar tambem na ...") nunca e conferida: ela e, de proposito, a mesma
    /// ordem no outro livro.
    public static func newest(_ request: LimitOrderRequest, in orders: [OpenOrder], now: Date = Date()) -> Match? {
        guard request.twinOf == nil else { return nil }
        return newest(chainID: request.chain.id, venue: request.venue, sellID: request.sell.id, buyID: request.buy.id,
                      amountIn: request.amountIn, minimumOut: request.minimumOut, in: orders, now: now)
    }

    /// O valor e o minimo com 1% de folga (a ordem gravada pode ter o arredondamento do livro), comparados com a ordem como foi
    /// criada (`OpenOrder.headline`: o total com o minimo inteiro, ou o que falta com o minimo do que falta). Com data, a mais nova
    /// das criadas nos ultimos 30 minutos; sem nenhuma dessas, a igual sem data (idade desconhecida).
    public static func newest(chainID: String, venue: LimitOrderVenue, sellID: String, buyID: String, amountIn: BigUInt,
                              minimumOut: BigUInt, in orders: [OpenOrder], now: Date = Date()) -> Match? {
        let books: Set<LimitOrderVenue> = venue == .both ? [.cow, .oneInch] : [venue]
        func near(_ a: BigUInt, _ b: BigUInt) -> Bool {
            let high = Swift.max(a, b), low = Swift.min(a, b)
            return high > 0 && (high - low) * 100 <= high
        }
        let equal = orders.filter { order in
            let shown = order.headline
            return order.chain.id == chainID && books.contains(order.venue)
                && order.sellAssetID.lowercased() == sellID.lowercased() && order.buyAssetID.lowercased() == buyID.lowercased()
                && near(shown.sell, amountIn) && near(shown.minimumBuy, minimumOut)
        }
        let dated = equal.compactMap { order -> Date? in
            guard let created = order.createdAt else { return nil }
            let age = now.timeIntervalSince(created)
            return age >= -60 && age <= window ? created : nil
        }.max()
        if let dated { return Match(createdAt: dated) }
        return equal.contains { $0.createdAt == nil } ? Match(createdAt: nil) : nil
    }
}

/// Uma ordem limite aberta da conta, lida da rede.
public struct OpenOrder: Sendable, Equatable, Identifiable {
    /// Como a ordem pode ser cancelada.
    public enum Cancellation: String, Sendable, Equatable, CaseIterable {
        /// Pedido assinado ao protocolo (CoW), sem taxa de rede. Nao e garantido: um
        /// solver que ja estiver liquidando ainda executa a ordem.
        case offchain
        /// Transacao na cadeia, com taxa de rede. Garantido depois que confirmar.
        case onchain
    }

    /// O identificador na rede: o UID da CoW (hex com `0x`), a Sequence da transacao que
    /// criou a oferta no XRP Ledger, o id da oferta na Stellar.
    public let id: String
    public let chain: Chain
    /// O `Asset.id` do que a ordem vende e do que recebe, e o `Asset` da lista quando o
    /// ativo esta nela (ordem criada fora da carteira pode ser de ativo fora da lista).
    public let sellAssetID: String
    public let buyAssetID: String
    public let sell: Asset?
    public let buy: Asset?
    /// O que ainda falta vender, na menor unidade.
    public let remainingSell: BigUInt
    /// O minimo que a ordem recebe pelo que ainda falta vender, pelo preco gravado.
    public let minimumBuy: BigUInt
    /// Quando a ordem vence sozinha. nil: nao vence, fica ate executar ou ser cancelada.
    public let expiresAt: Date?
    /// Quantas fontes independentes mostraram a ordem (1 onde o protocolo so tem uma API).
    public let sources: Int
    /// Os jeitos de cancelar esta ordem, do preferido para o outro.
    public let cancellations: [Cancellation]
    /// O valor inteiro que a ordem vende e o que ja entrou, onde o protocolo diz (CoW).
    /// Sem eles, a tela nao mostra andamento.
    public let totalSell: BigUInt?
    public let receivedBuy: BigUInt?
    /// O minimo da ordem inteira (o `buyAmount` assinado), onde o protocolo diz (CoW). nil: so o minimo do que falta.
    public var totalMinimumBuy: BigUInt?
    /// Quando a ordem foi criada, onde o protocolo diz (CoW). nil: nao se sabe.
    public let createdAt: Date?
    /// EVM: em que livro a ordem esta. A da 1inch tem como id o hash da ordem (32 bytes).
    public let venue: LimitOrderVenue
    /// Ordem nas duas: o id da gemea no outro livro (na da 1inch, o UID da CoW; na da CoW, o hash da 1inch), do registro
    /// do app (`DualLimitTwin`), nunca da ordem assinada.
    public var siblingID: String?
    /// Ordem nas duas: o estado das gemeas, pela rede (`DualLimitTexts.note` diz o texto).
    public var twin: TwinMark?
    /// O saldo ou a autorizacao deste livro nao cobrem a ordem agora (pelo maior de duas fontes): ela nao executa, e volta a
    /// valer se o saldo voltar, ate vencer (`DualLimitTexts.unfunded`). Na da 1inch (inteira), quando nao cobrem o valor
    /// todo; na da CoW (pode sair em partes), quando nao sobra nada.
    public var unfunded = false
    /// A ordem assinada guardada (`sources == 0`) que o livro recusou: a CoW tem o token do par na lista de bloqueio e, em
    /// duas consultas espacadas, nao tem a ordem (`TradeEngine.bookRefusesForGood`). Continua na lista, com o aviso, o
    /// cancelamento na cadeia e a retirada da autorizacao, ate vencer; so deixa de contar no que esta preso
    /// (`SignedOrders.locked`), e a resposta e perguntada de novo a cada 5 minutos.
    public var refusedByBook = false
    /// Na da 1inch: a ordem assinada, do registro local do app (`OneInchOrderRecord`, com o hash refeito) ou da lista da 1inch
    /// (conferida). O cancelamento na rede sai dela, sem pedir a 1inch de novo (revisao de seguranca de 07/12/2026; a da lista
    /// desde o pentest de 15/12/2026, B4).
    public var oneInchOrder: OneInchOrder?
    /// Na da 1inch sem registro nem lista (uma gemea de antes desta versao, com a 1inch sem responder): os traits refeitos do
    /// registro das gemeas (prazo e faixa). O cancelamento (`cancelOrders`, so o nonce conta no contrato) sai deles.
    public var oneInchTwinTraits: BigUInt?

    /// O estado das gemeas visto desta ordem.
    public enum TwinMark: Sendable, Equatable {
        case bothOpen
        /// Na da CoW: a da 1inch executou, e esta ainda vale. O cancelar e a acao principal; o app nao cancela sozinho.
        case oneInchFilledCowOpen
        /// Na da 1inch: a da CoW executou, e esta ainda vale ("Cancelar a ordem da 1inch", na rede, a acao principal).
        case stillValidOnOneInch
        /// Na da CoW: ela executou em parte e a gemea da 1inch ainda vale. As duas ainda podem vender; nao se renova (a da
        /// 1inch antiga continuaria ao lado das novas) nem se junta na linha das gemeas.
        case cowFilledTwinOpen
        /// As duas executaram: esta entrada e uma delas, ja executada (nada a cancelar).
        case executedTwin
        /// Na da CoW: a gemea da 1inch foi cancelada pelo dono e a prova de que nao executou antes ainda nao veio (o bloco
        /// nao e definitivo, ou a rede nao respondeu). O par segue ligado: esta nao se edita nem se renova ate a prova.
        case oneInchClosedChecking
        /// Na da CoW: a gemea da 1inch fechou sem um cancelamento deste app guardado (encerrada por fora): nao ha como provar
        /// que nao executou. Esta nao se edita nem se renova, e o cancelar e a acao principal.
        case oneInchClosedUnprovable
        /// Na da CoW: a faixa da gemea da 1inch fechou so com o bit 0, sem `OrderFilled` achado: executada, ou cancelada fora
        /// deste app. Esta nao se edita nem se renova, e o cancelar e a acao principal. Nada afirma que ela executou.
        case oneInchEndedMaybeFilled
        /// Na da CoW: a gemea da 1inch foi cancelada pelo dono por este app sem a base da prova (a rede nao respondeu ao montar
        /// o cancelamento): nunca havera prova. Esta nao se edita nem se renova; o texto nao diz "fora deste app".
        case oneInchCancelledNoProof
        /// Na da 1inch: a gemea da CoW foi cancelada na rede pelo dono, e a prova de que nao executou antes ainda nao veio.
        case cowCancelledChecking
        /// Na da 1inch: a gemea da CoW foi cancelada na rede sem um cancelamento deste app guardado: nao ha como saber se
        /// executou antes.
        case cowCancelledUnknown
    }

    public init(
        id: String, chain: Chain, sellAssetID: String, buyAssetID: String, remainingSell: BigUInt, minimumBuy: BigUInt,
        expiresAt: Date?, sources: Int, cancellations: [Cancellation], totalSell: BigUInt? = nil, receivedBuy: BigUInt? = nil,
        createdAt: Date? = nil, venue: LimitOrderVenue = .cow, siblingID: String? = nil
    ) {
        self.venue = venue
        self.siblingID = siblingID
        self.id = id
        self.chain = chain
        self.sellAssetID = sellAssetID
        self.buyAssetID = buyAssetID
        self.sell = Self.listed(sellAssetID, chain: chain)
        self.buy = Self.listed(buyAssetID, chain: chain)
        self.remainingSell = remainingSell
        self.minimumBuy = minimumBuy
        self.expiresAt = expiresAt
        self.sources = sources
        self.cancellations = cancellations
        self.totalSell = totalSell
        self.receivedBuy = receivedBuy
        self.createdAt = createdAt
    }

    /// Quanto da ordem ja foi preenchido, de 0 a 1. nil onde o total nao e conhecido.
    public var filledFraction: Double? {
        guard let totalSell, !totalSell.isZero else { return nil }
        let sold = totalSell.subtractingReportingUnderflow(remainingSell) ?? 0
        return OrderProgress.fraction(sold, of: totalSell)
    }

    /// O alto da folha da ordem, "Vende X / por no minimo Y", com os dois do mesmo lado (caca de bugs de 19/12/2026): antes
    /// vinha o total vendido com o minimo do que falta (10 ETH "por no minimo" o minimo de 4). A folha mostra o andamento a
    /// parte ("Já recebido", "Falta vender"), entao o alto e a ordem como foi criada: o total com o minimo inteiro. Sem o
    /// minimo inteiro (o livro so diz o do que falta), o que falta com o minimo dele. Igual no iOS e no Android.
    public var headline: (sell: BigUInt, minimumBuy: BigUInt) {
        guard let totalSell, totalSell != remainingSell else { return (totalSell ?? remainingSell, minimumBuy) }
        if let totalMinimumBuy { return (totalSell, totalMinimumBuy) }
        return (remainingSell, minimumBuy)
    }

    static func listed(_ id: String, chain: Chain) -> Asset? {
        TokenRegistry.assets(on: chain).first { $0.id == id }
    }
}

extension OpenOrder {
    /// A mais recente primeiro (pedido do dono, 31/10/2026). A CoW diz quando a ordem nasceu;
    /// na Stellar e no XRP Ledger o numero da oferta so cresce, entao o maior e o mais novo.
    /// A ordem sem data vem depois das datadas, rede por rede.
    public static func newestFirst(_ orders: [OpenOrder]) -> [OpenOrder] {
        let position = Dictionary(Chain.all.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        return orders.sorted { a, b in
            switch (a.createdAt, b.createdAt) {
            case let (x?, y?): return x > y
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil):
                if a.chain.id != b.chain.id { return (position[a.chain.id] ?? .max) < (position[b.chain.id] ?? .max) }
                return (UInt64(a.id) ?? 0) > (UInt64(b.id) ?? 0)
            }
        }
    }
}

/// O andamento de uma ordem: quanto ja foi vendido e recebido, lido da rede.
public struct OrderProgress: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        /// Aberta: esperando o preco ou sendo preenchida.
        case open
        /// Preenchida por inteiro.
        case filled
        /// O prazo passou; o que nao foi preenchido continua na carteira.
        case expired
        /// Cancelada; o que nao foi preenchido continua na carteira.
        case cancelled
    }

    public let id: String
    public let state: State
    public let totalSell: BigUInt
    public let soldSell: BigUInt
    public let receivedBuy: BigUInt
    /// O minimo que a ordem inteira garante.
    public let minimumBuy: BigUInt
    public let expiresAt: Date?

    public init(id: String, state: State, totalSell: BigUInt, soldSell: BigUInt, receivedBuy: BigUInt, minimumBuy: BigUInt, expiresAt: Date?) {
        self.id = id
        self.state = state
        self.totalSell = totalSell
        self.soldSell = soldSell
        self.receivedBuy = receivedBuy
        self.minimumBuy = minimumBuy
        self.expiresAt = expiresAt
    }

    /// De 0 a 1, pelo que ja foi vendido.
    public var fraction: Double {
        state == .filled ? 1 : Self.fraction(soldSell, of: totalSell)
    }

    /// `part / total` em ponto flutuante, sem estourar com valores de 18 casas.
    static func fraction(_ part: BigUInt, of total: BigUInt) -> Double {
        guard !total.isZero else { return 0 }
        let scaled = (min(part, total) * BigUInt(1_000_000) / total).uint64 ?? 0
        return Double(scaled) / 1_000_000
    }

    /// Terminou, por qualquer motivo: nao muda mais.
    public var isFinal: Bool { state != .open }
}

/// O motor de troca de uma rede: cotar entre provedores, montar o plano validado,
/// transmitir. Ordens limite quando a rede tem protocolo nao custodial para elas.
public protocol TradeEngine: Sendable {
    func quote(_ request: TradeRequest) async throws -> TradeQuote
    func plan(_ request: TradeRequest, quote: TradeQuote) async throws -> SigningPlan
    func planLimitOrder(_ request: LimitOrderRequest) async throws -> SigningPlan
    /// Transmite qualquer plano deste motor: troca, ordem limite e cancelamento.
    func submit(_ signed: [SignedTransaction], plan: SigningPlan) async throws -> [String]
    /// O mesmo, com o que a tela de concluida diz (`TradeSubmission.note`). `beforeOneInch` roda logo antes de a ordem
    /// assinada sair para a 1inch (o envio da 1inch, e nao o das transacoes de antes): o app marca ali que esta carteira usou a
    /// 1inch nesta rede, e a lista passa a perguntar a ela. O registro da ordem (`oneInchSigning`) o app grava antes, com o
    /// aparelho destravado, antes de enviar. O motor nao le nem grava os metadados do app.
    func submit(_ signed: [SignedTransaction], plan: SigningPlan, beforeOneInch: @escaping @Sendable () async -> Void) async throws -> TradeSubmission
    /// O mesmo, dizendo a tela em que passo o envio da ordem limite esta (`LimitSubmitProgress`, pedido do dono de 09/12/2026):
    /// a autorizacao (ou o embrulho) indo a rede, a espera da confirmacao, a ordem indo ao livro. So a ordem limite da EVM
    /// avisa; o padrao e os outros motores nao dizem nada, e o envio e o mesmo.
    func submit(_ signed: [SignedTransaction], plan: SigningPlan, beforeOneInch: @escaping @Sendable () async -> Void,
                progress: @escaping @Sendable (LimitSubmitProgress) -> Void) async throws -> TradeSubmission
    /// O mesmo, com o "Cancelar" da tela de envio (`LimitSubmitStop`): aceito antes do ponto, o motor para sem enviar a ordem
    /// a livro nenhum e sai com `TradeRefusedForSure(stoppedByOwner: true)`. So a ordem limite da EVM confere; o padrao ignora
    /// o pedido (e nenhum passo dele e `cancellable`, porque ele nao avisa passos).
    func submit(_ signed: [SignedTransaction], plan: SigningPlan, beforeOneInch: @escaping @Sendable () async -> Void,
                progress: @escaping @Sendable (LimitSubmitProgress) -> Void, stop: LimitSubmitStop?) async throws -> TradeSubmission
    /// O mesmo, com a trava da gravacao antes da 1inch (revisao de 14/12/2026): `oneInchGate` roda onde roda o
    /// `beforeOneInch` e devolve se o app gravou o registro da ordem como enviado (`OneInchSigning.markedAttempted`). Falso
    /// no primeiro envio: a ordem NAO vai a 1inch (nas duas, fica so na CoW; so na 1inch, a recusa certa de que nao saiu), e
    /// o motor diz que ela nao saiu do aparelho (`oneInchLeftDevice` falso), para o app tirar o registro gravado antes. Assim
    /// nenhuma ordem chega a 1inch sem a marca gravada. Os fluxos do `beforeOneInch` seguem como sempre (a trava deles e
    /// sempre verdadeira).
    func submit(_ signed: [SignedTransaction], plan: SigningPlan, oneInchGate: @escaping @Sendable () async -> Bool,
                progress: @escaping @Sendable (LimitSubmitProgress) -> Void, stop: LimitSubmitStop?) async throws -> TradeSubmission
    /// Pentest de 15/12/2026, F2: o mesmo, com `stillSameSession`: a sessao que assinou ainda e a de agora? Conferido logo
    /// antes do POST a 1inch, DEPOIS de a vez da 1inch ser dada (`OneInchClient.submit`); falso, a parte da 1inch nao sai do
    /// aparelho (`notSent`, o caminho de sempre). O lote e os fluxos de uma ordem passam a epoca do travar que ja tem.
    func submit(_ signed: [SignedTransaction], plan: SigningPlan, oneInchGate: @escaping @Sendable () async -> Bool,
                stillSameSession: (@Sendable () async -> Bool)?,
                progress: @escaping @Sendable (LimitSubmitProgress) -> Void, stop: LimitSubmitStop?) async throws -> TradeSubmission
    var supportsLimitOrders: Bool { get }
    /// O que os livros da ordem limite dizem deste par, por leitura publica e antes de qualquer assinatura
    /// (`LimitOrderPairSupport`): a tela pergunta ao escolher o par no modo Limite, mostra o motivo e tira das opcoes o livro
    /// que nao negocia (`LimitOrderVenue.options`). O motor pergunta de novo ao montar. O padrao: nada a dizer.
    func limitOrderSupport(sell: Asset, buy: Asset, amountIn: BigUInt?) async -> LimitOrderPairSupport
    /// O mesmo, com `nil` quando o livro nao respondeu (`limitOrderSupport` diz `open` nesse caso). O Editar e o Renovar
    /// perguntam por aqui antes de cancelar a ordem antiga: sem resposta, nao cancelam. O padrao: `open`.
    func limitOrderSupportIfAnswered(sell: Asset, buy: Asset) async -> LimitOrderPairSupport?
    /// Onde fica o dinheiro enquanto a ordem espera, dito como fato.
    var limitCustodyNote: String { get }

    /// As ordens limite abertas da conta, lidas da rede (das duas fontes quando o leitor
    /// tem duas). Onde nao ha ordem limite, `SendEngineError.unavailable`.
    func openOrders(account: DerivedAccount) async throws -> [OpenOrder]
    /// O mesmo, dizendo se a 1inch entra (EVM): so na conta e na rede em que a carteira ja mandou uma ordem a 1inch por este
    /// app, ou em que a descoberta da sessao da fria achou uma (`hasOneInchOrders`). Sem isso, o endereco nao vai a 1inch a cada
    /// leitura da lista (pentest de 29/11/2026). O padrao e o de cima: fora da EVM nao ha 1inch.
    func openOrders(account: DerivedAccount, includeOneInch: Bool) async throws -> [OpenOrder]
    /// O mesmo, com os registros das gemeas das ordens nas duas desta carteira (`DualLimitTwin`): liga as duas na lista,
    /// marca o estado delas e o "sem saldo para executar agora" dos dois livros, mostra as duas executadas, e roda o vigia
    /// (`watchTwins`). Devolve a lista e os registros atualizados, que o app grava (os que vencerem saem). A lista de ordens
    /// abertas chama este a cada leitura enquanto a tela de troca esta aberta.
    func openOrders(account: DerivedAccount, includeOneInch: Bool, twins: [DualLimitTwin]) async throws -> OpenOrdersRead
    /// O mesmo, com os registros locais das ordens da 1inch desta carteira (`OneInchOrderRecord`): a linha da 1inch sai do
    /// registro e da faixa lida na rede, sem depender da API, e junta com a lista da 1inch pelo hash. `OpenOrdersRead` diz
    /// quais registros fecharam (o app os tira) e se a lista da 1inch falhou (a nota da lista).
    func openOrders(account: DerivedAccount, includeOneInch: Bool, twins: [DualLimitTwin], oneInchRecords: [OneInchOrderRecord]) async throws -> OpenOrdersRead
    /// O que gravar antes de a ordem da 1inch deste plano sair (o registro dela e, nas duas, o das gemeas): o app grava com o
    /// aparelho destravado, antes de enviar. nil fora de um plano com ordem da 1inch.
    func oneInchSigning(plan: SigningPlan, signed: [SignedTransaction]) async -> OneInchSigning?
    /// O cancelamento da 1inch deste plano (`planOneInchCancel`), ja assinado e ANTES de transmitir ("Renovar todas",
    /// 14/12/2026): a transacao (o id da assinada) e a base de cada ordem dele, para o app gravar no registro da troca
    /// (`LimitReplacements.updatingOneInchCancel`) antes de a transacao sair. Vazio fora de um cancelamento da 1inch.
    func oneInchCancelReferences(plan: SigningPlan, signed: [SignedTransaction]) async -> [OneInchCancelReference]
    /// Build 27 (17/12/2026): o cancelamento da 1inch deste plano (`planOneInchCancel`) foi montado com a base da prova? Lido
    /// antes de assinar ("Renovar todas" recusa a rede sem ela antes da senha). Fora de um cancelamento da 1inch: true.
    func oneInchCancelBaseKnown(plan: SigningPlan) async -> Bool
    /// Bug hunt L8 (17/12/2026): a base da prova guardada com o cancelamento da 1inch deste plano (`planOneInchCancel`), lida
    /// ANTES do envio (o envio a consome). A tela de uma ordem so usa esta no lugar de `base: nil` quando o envio nao devolveu
    /// as referencias. Nil: sem base guardada (ou fora de um cancelamento da 1inch).
    func oneInchCancelBase(plan: SigningPlan) async -> OneInchCancelBase?
    /// Auditoria de 17/12/2026, H2: o envio do lote estende a vida dos planos de ordem limite ainda nao enviados (so dado
    /// publico) ate `until`. Padrao: nada (os motores sem planos guardados).
    func keepPendingPlans(_ ids: [UUID], until: Date) async
    /// Auditoria 2 de 17/12/2026, item 1: le e guarda (no `OneInchFeeCache.current` da tarefa) os termos da taxa da 1inch das
    /// linhas da 1inch destas ordens novas, antes do toque (so leitura: nada assina nem envia). Padrao: nada.
    func warmOneInchFees(_ creates: [RenewCreate]) async -> RenewFeeWarmth
    /// Auditoria 3 de 17/12/2026, L-A: a transacao e desconhecida de todas as fontes que responderam (nem pendente, nem num
    /// bloco: nunca chegou, ou caiu da fila). So leitura. Na duvida (sem resposta, fontes discordando), false. Padrao: false.
    func transactionUnknown(_ id: String) async -> Bool
    /// Auditoria 4 de 17/12/2026, L-2: o mesmo, pela regra do proprio app para a transacao perdida: sem recibo, e TODOS os
    /// operadores da rede respondendo sem ela (`EVMReader.sighting == .unknown`; um provedor publico que nao mostra a fila nao
    /// basta). `from`: quem assinou. Padrao: a de cima.
    func transactionUnknown(_ id: String, from: String) async -> Bool
    /// A ordem da 1inch deste plano saiu (ou pode ter saido) do aparelho? false so quando o motor sabe que nao: o envio parou
    /// antes (a autorizacao falhou, a CoW recusou a dela). O app tira o registro gravado antes de enviar. Sem saber, true.
    func oneInchLeftDevice(plan: SigningPlan) async -> Bool
    /// As ordens da 1inch deste plano, como o motor as montou (com os termos da taxa da extensao): o lote da Escalibur Cold
    /// refaz cada uma como o aparelho (`ColdBatch.Plan`, `oneInchOrders`) e so segue se o digesto bater. Vazio fora da EVM.
    func oneInchOrders(plan: SigningPlan) async -> [OneInchOrder]
    /// A gemea antiga na 1inch esta encerrada na rede, com a prova de que nao executou antes do cancelamento (`cancel`)? A
    /// mesma conferencia da renovacao, antes do primeiro passo (cancelar a da CoW): senao, erro com o texto para a tela. O
    /// bloco do cancelamento ainda nao definitivo: `waitingFinality`.
    @discardableResult
    func requireOneInchClosed(account: DerivedAccount, slot: UInt64, cancel: OneInchCancelReference?) async throws -> OneInchCancelCheck
    /// O mesmo com as opcoes (re-auditoria de 16/12/2026, N1 e N5): `strictFinality` (a Escalibur Cold, o bloco definitivo pela
    /// politica de antes) e `stampProved` (so quem grava a marca `proved` le a prova uma segunda vez pela politica de antes).
    @discardableResult
    func requireOneInchClosed(account: DerivedAccount, slot: UInt64, cancel: OneInchCancelReference?,
                              options: CancelProofOptions) async throws -> OneInchCancelCheck
    /// A ordem antiga da CoW (`cancel.uid`) esta cancelada na rede, com a prova de que nao executou alem de `shownSold` (o
    /// que a lista mostrava como vendido)? A base lida ao montar o cancelamento nao passa de `shownSold`; nenhum `Trade`
    /// dela da base ate o bloco do `invalidateOrder`, definitivo, nas duas fontes; e a API da CoW nao mostra mais que isso.
    /// Senao, erro com o texto para a tela (executou antes, ou sem prova). O bloco ainda nao definitivo: `waitingFinality`.
    @discardableResult
    func requireCoWCancelled(account: DerivedAccount, cancel: CoWCancelReference?, shownSold: BigUInt) async throws -> CoWCancelCheck
    /// O mesmo; `strictFinality` (a Escalibur Cold, pentest de 16/12/2026, F6): a prova do `invalidateOrder` espera o bloco
    /// definitivo pela politica de antes (`OneInchFinality.finalPolicy`).
    @discardableResult
    func requireCoWCancelled(account: DerivedAccount, cancel: CoWCancelReference?, shownSold: BigUInt, strictFinality: Bool) async throws -> CoWCancelCheck
    /// O mesmo com as opcoes (`CancelProofOptions`).
    @discardableResult
    func requireCoWCancelled(account: DerivedAccount, cancel: CoWCancelReference?, shownSold: BigUInt,
                             options: CancelProofOptions) async throws -> CoWCancelCheck
    /// A hora da rede: o menor tempo do ultimo bloco de duas fontes. nil sem resposta, ou na rede sem essa leitura.
    func chainTime() async -> Date?
    /// A hora da rede para o aceite de um cancelamento fora da cadeia: o MAIOR tempo do ultimo bloco de duas fontes que
    /// concordam (pentest de 15/12/2026, A12). So para anotar a hora do aceite; prazo e vencimento usam `chainTime`.
    func acceptanceChainTime() async -> Date?
    /// A faixa da 1inch, estrita: as duas fontes iguais; fontes discordando, erro (o "Refazer quando vencer").
    func oneInchSlotStateStrict(account: DerivedAccount, slot: UInt64) async throws -> OneInchNonces.SlotState
    /// O `filledAmount(uid)` da ordem da CoW na rede, estrito: as duas fontes iguais (o maximo: cancelada na rede).
    func cowFilledStrict(id: String, account: DerivedAccount) async throws -> BigUInt
    /// O fim de uma ordem da 1inch que saiu da lista, pela rede: `filled` so com o `OrderFilled` dela achado nas duas
    /// fontes; `cancelled` com os bits do cancelamento deste app. A faixa fechada sem prova de execucao: erro (nada e dito).
    func oneInchProgress(_ order: OpenOrder, slot: UInt64, account: DerivedAccount) async throws -> OrderProgress
    /// O vigia das gemeas (`DualLimitTwinWatch.report`): le na rede as duas de cada registro desta rede (o que executou, o que
    /// fechou). So le: nunca envia nem assina nada. O dono sai do UID da CoW: a checagem de segundo plano roda sem a carteira
    /// aberta. Roda onde o contrato da 1inch existe (`OneInchProtocol.deployed`),
    /// tambem com o interruptor desligado numa versao futura: as ordens ja estao assinadas. Os registros de outra rede voltam
    /// como vieram. Sem resposta da rede, o registro fica como estava. Sem o motor, a checagem de segundo plano usa
    /// `DualLimitTwinWatch.live` (EscaliburNetwork), o mesmo vigia.
    func watchTwins(_ twins: [DualLimitTwin]) async -> [DualLimitTwin]
    /// A 1inch tem ordem da Escalibur desta conta nesta rede? Uma consulta, a descoberta da sessao da Escalibur Cold, que nao
    /// guarda nada no aparelho. Sem resposta, erro (a descoberta tenta de novo; na EVM, o cache da lista da 1inch segura a
    /// chamada seguinte pela espera depois da falha). Fora da EVM, nao.
    func hasOneInchOrders(account: DerivedAccount) async throws -> Bool
    /// A faixa `slot` do invalidador da 1inch desta conta, lida na rede (o estado da ordem que usa o bit 0 dela): a renovacao
    /// da ordem da 1inch (`renewalLeft`). Sem resposta, erro. Fora da EVM, indisponivel.
    func oneInchSlotState(account: DerivedAccount, slot: UInt64) async throws -> OneInchNonces.SlotState
    /// O plano que cancela a ordem, por um dos jeitos que `order.cancellations` oferece.
    /// O plano sai com `kind == .cancelOrder` e vai para `submit` como os outros.
    /// `nonceQueue`: no EVM, a fila local da conta (o cancelamento na cadeia usa nonce).
    func planCancel(
        _ order: OpenOrder, walletID: UUID, account: DerivedAccount, via: OpenOrder.Cancellation, nonceQueue: PendingNonceQueue?
    ) async throws -> SigningPlan
    /// O mesmo, sabendo se quem assina e a Escalibur Cold: no XRP Ledger e na Stellar, o cancelamento leva o prazo da fria.
    /// O padrao e o de cima (na EVM o cancelamento na cadeia e na CoW nao muda).
    func planCancel(
        _ order: OpenOrder, walletID: UUID, account: DerivedAccount, via: OpenOrder.Cancellation, nonceQueue: PendingNonceQueue?,
        signsOnColdDevice: Bool
    ) async throws -> SigningPlan
    /// O que foi assinado ainda pode entrar na rede? Pela hora da propria rede, como `SendEngine.expiry`: o ledger validado do
    /// XRP contra o LastLedgerSequence de cada transacao, o fechamento do ultimo ledger da Stellar contra o maxTime. A
    /// Escalibur Cold pergunta antes de transmitir: `.expired` quer dizer que nada saiu e o dono monta de novo. Sem leitura,
    /// ou rede sem prazo na transacao, `.unknown`.
    func expiry(of signed: [SignedTransaction], plan: SigningPlan) async -> SignedExpiry
    /// O andamento de uma ordem desta conta (o id que `submit` devolveu). Onde a rede nao
    /// tem ordem com andamento, `SendEngineError.unavailable`.
    func orderProgress(id: String, account: DerivedAccount) async throws -> OrderProgress

    /// Quanto da ordem a cadeia ja liquidou, lido no contrato e nao na API, e o tempo do ultimo bloco (a
    /// ordem assinada que a CoW disse ter recusado, `SignedOrders`).
    func onChainState(_ order: OpenOrder) async throws -> SignedOrderChainState
    /// A ordem nova de uma troca em curso (os ids tentados, `LimitRenewal.Replacement.attemptedOrderIDs`) existe? Pergunta a
    /// rede e ao livro pelo id, so leitura publica: qualquer um deles existindo, em qualquer estado, `exists`; todos
    /// respondidos como ausentes, `absent`; sem resposta, `unknown` (o padrao). `oneInchRecords`: os registros locais, de
    /// onde sai a faixa da ordem da 1inch.
    func orderPresence(ids: [String], account: DerivedAccount, oneInchRecords: [OneInchOrderRecord]) async -> OrderPresence
    /// A ordem assinada guardada foi recusada de vez pelo livro (o token do par nao e negociado la, e o livro nao tem a
    /// ordem em duas consultas espacadas)? So leitura publica. O padrao, e qualquer duvida: `false` (continua contando
    /// como presa).
    func bookRefusesForGood(_ order: OpenOrder) async -> Bool

    // "Renovar todas" em lote na quente (pedido do dono, 14/12/2026). Fora da EVM, o padrao recusa antes de montar.
    /// O cancelamento fora da cadeia da CoW de varias ordens numa assinatura so (`OrderCancellations`, ate 128 UIDs).
    func planCoWOffchainCancellation(walletID: UUID, account: DerivedAccount, uids: [String]) async throws -> SigningPlan
    /// Envia o cancelamento fora da cadeia assinado e diz o que a CoW respondeu, sem juntar os casos: aceito (uma referencia
    /// por UID, com a hora do aceite), recusado com certeza (nada foi cancelado), ou sem resposta certa (pode ter sido).
    func submitCoWOffchainCancellation(_ signed: [SignedTransaction], plan: SigningPlan) async -> CoWOffchainCancelOutcome
    /// O cancelamento na rede de varias ordens da 1inch numa transacao so (`cancelOrders`, ate 62).
    func planOneInchCancellation(_ orders: [OpenOrder], walletID: UUID, account: DerivedAccount,
                                 nonceQueue: PendingNonceQueue?) async throws -> SigningPlan
}

/// O que a CoW respondeu ao cancelamento fora da cadeia ("Renovar todas", 14/12/2026).
public enum CoWOffchainCancelOutcome: Sendable, Equatable {
    /// Aceito: uma referencia por UID (`CoWCancelReference(offchainUID:acceptedAt:)`), com a hora do aceite pela rede.
    case accepted([CoWCancelReference])
    /// Aceito, mas a hora da rede nao veio (correcao E de 14/12/2026): nada vira hora do aceite, porque o relogio do aparelho
    /// sozinho (atrasado) encurtaria a folga da prova. Os UIDs aceitos (hex minusculo com `0x`); a marca do registro fica sem
    /// hora, e a espera anota quando a API mostrar a ordem cancelada e a rede der a hora (`RenewOffchainMarker`).
    case acceptedWithoutTime([String])
    /// Recusado com certeza (4xx da CoW, ou parado antes de sair do aparelho): nada foi cancelado.
    case refused(String)
    /// Sem resposta certa: pode ter sido cancelado. Nunca vira "aceito" sem a API mostrar a ordem cancelada depois.
    case uncertain(String)
}

extension TradeEngine {
    public func planCoWOffchainCancellation(walletID: UUID, account: DerivedAccount, uids: [String]) async throws -> SigningPlan {
        throw SendEngineError.message(kitText("Não foi possível cancelar a ordem agora. Tente de novo em instantes."))
    }

    public func submitCoWOffchainCancellation(_ signed: [SignedTransaction], plan: SigningPlan) async -> CoWOffchainCancelOutcome {
        .refused(kitText("Não foi possível cancelar a ordem agora. Tente de novo em instantes."))
    }

    public func planOneInchCancellation(_ orders: [OpenOrder], walletID: UUID, account: DerivedAccount,
                                        nonceQueue: PendingNonceQueue?) async throws -> SigningPlan {
        throw SendEngineError.message(kitText("Não foi possível cancelar a ordem agora. Tente de novo em instantes."))
    }
}

extension TradeEngine {
    public func limitOrderSupport(sell: Asset, buy: Asset, amountIn: BigUInt?) async -> LimitOrderPairSupport { .open }

    public func limitOrderSupportIfAnswered(sell: Asset, buy: Asset) async -> LimitOrderPairSupport? { .open }


    public func openOrders(account: DerivedAccount) async throws -> [OpenOrder] {
        throw SendEngineError.unavailable(kitText("Ordens limite ainda não estão disponíveis nesta rede."))
    }

    public func openOrders(account: DerivedAccount, includeOneInch: Bool) async throws -> [OpenOrder] {
        try await openOrders(account: account)
    }

    public func hasOneInchOrders(account: DerivedAccount) async throws -> Bool { false }

    public func openOrders(account: DerivedAccount, includeOneInch: Bool, twins: [DualLimitTwin]) async throws -> OpenOrdersRead {
        OpenOrdersRead(orders: try await openOrders(account: account, includeOneInch: includeOneInch), twins: twins)
    }

    public func openOrders(account: DerivedAccount, includeOneInch: Bool, twins: [DualLimitTwin],
                           oneInchRecords: [OneInchOrderRecord]) async throws -> OpenOrdersRead {
        try await openOrders(account: account, includeOneInch: includeOneInch, twins: twins)
    }

    public func oneInchSigning(plan: SigningPlan, signed: [SignedTransaction]) async -> OneInchSigning? { nil }

    public func oneInchCancelReferences(plan: SigningPlan, signed: [SignedTransaction]) async -> [OneInchCancelReference] { [] }

    public func oneInchCancelBaseKnown(plan: SigningPlan) async -> Bool { true }

    public func oneInchCancelBase(plan: SigningPlan) async -> OneInchCancelBase? { nil }
    public func keepPendingPlans(_ ids: [UUID], until: Date) async {}
    public func warmOneInchFees(_ creates: [RenewCreate]) async -> RenewFeeWarmth { RenewFeeWarmth() }
    public func transactionUnknown(_ id: String) async -> Bool { false }
    public func transactionUnknown(_ id: String, from: String) async -> Bool { await transactionUnknown(id) }

    public func oneInchLeftDevice(plan: SigningPlan) async -> Bool { true }

    public func oneInchOrders(plan: SigningPlan) async -> [OneInchOrder] { [] }

    @discardableResult
    public func requireOneInchClosed(account: DerivedAccount, slot: UInt64, cancel: OneInchCancelReference?) async throws -> OneInchCancelCheck {
        throw SendEngineError.unavailable(kitText("O andamento da ordem não está disponível nesta rede."))
    }

    public func watchTwins(_ twins: [DualLimitTwin]) async -> [DualLimitTwin] { twins }

    @discardableResult
    public func requireCoWCancelled(account: DerivedAccount, cancel: CoWCancelReference?, shownSold: BigUInt) async throws -> CoWCancelCheck {
        throw SendEngineError.unavailable(kitText("O andamento da ordem não está disponível nesta rede."))
    }

    @discardableResult
    public func requireCoWCancelled(account: DerivedAccount, cancel: CoWCancelReference?, shownSold: BigUInt,
                                    strictFinality: Bool) async throws -> CoWCancelCheck {
        try await requireCoWCancelled(account: account, cancel: cancel, shownSold: shownSold)
    }

    @discardableResult
    public func requireCoWCancelled(account: DerivedAccount, cancel: CoWCancelReference?, shownSold: BigUInt,
                                    options: CancelProofOptions) async throws -> CoWCancelCheck {
        try await requireCoWCancelled(account: account, cancel: cancel, shownSold: shownSold, strictFinality: options.strictFinality)
    }

    @discardableResult
    public func requireOneInchClosed(account: DerivedAccount, slot: UInt64, cancel: OneInchCancelReference?,
                                     options: CancelProofOptions) async throws -> OneInchCancelCheck {
        try await requireOneInchClosed(account: account, slot: slot, cancel: cancel)
    }

    public func chainTime() async -> Date? { nil }

    public func acceptanceChainTime() async -> Date? { await chainTime() }

    public func oneInchSlotStateStrict(account: DerivedAccount, slot: UInt64) async throws -> OneInchNonces.SlotState {
        try await oneInchSlotState(account: account, slot: slot)
    }

    public func cowFilledStrict(id: String, account: DerivedAccount) async throws -> BigUInt {
        throw SendEngineError.unavailable(kitText("O andamento da ordem não está disponível nesta rede."))
    }

    public func oneInchProgress(_ order: OpenOrder, slot: UInt64, account: DerivedAccount) async throws -> OrderProgress {
        throw SendEngineError.unavailable(kitText("O andamento da ordem não está disponível nesta rede."))
    }

    public func oneInchSlotState(account: DerivedAccount, slot: UInt64) async throws -> OneInchNonces.SlotState {
        throw SendEngineError.unavailable(kitText("O andamento da ordem não está disponível nesta rede."))
    }

    public func submit(_ signed: [SignedTransaction], plan: SigningPlan,
                       beforeOneInch: @escaping @Sendable () async -> Void) async throws -> TradeSubmission {
        TradeSubmission(ids: try await submit(signed, plan: plan))
    }

    public func submit(_ signed: [SignedTransaction], plan: SigningPlan, beforeOneInch: @escaping @Sendable () async -> Void,
                       progress: @escaping @Sendable (LimitSubmitProgress) -> Void) async throws -> TradeSubmission {
        try await submit(signed, plan: plan, beforeOneInch: beforeOneInch)
    }

    public func submit(_ signed: [SignedTransaction], plan: SigningPlan, beforeOneInch: @escaping @Sendable () async -> Void,
                       progress: @escaping @Sendable (LimitSubmitProgress) -> Void, stop: LimitSubmitStop?) async throws -> TradeSubmission {
        try await submit(signed, plan: plan, beforeOneInch: beforeOneInch, progress: progress)
    }

    /// O padrao (motores sem a 1inch): a trava roda no lugar do `beforeOneInch`, e o envio e o de sempre.
    public func submit(_ signed: [SignedTransaction], plan: SigningPlan, oneInchGate: @escaping @Sendable () async -> Bool,
                       progress: @escaping @Sendable (LimitSubmitProgress) -> Void, stop: LimitSubmitStop?) async throws -> TradeSubmission {
        try await submit(signed, plan: plan, beforeOneInch: { _ = await oneInchGate() }, progress: progress, stop: stop)
    }

    /// F2, o padrao (motores sem a 1inch): sem envio a 1inch, nao ha espera da vez para conferir; o envio e o de sempre.
    public func submit(_ signed: [SignedTransaction], plan: SigningPlan, oneInchGate: @escaping @Sendable () async -> Bool,
                       stillSameSession: (@Sendable () async -> Bool)?,
                       progress: @escaping @Sendable (LimitSubmitProgress) -> Void, stop: LimitSubmitStop?) async throws -> TradeSubmission {
        try await submit(signed, plan: plan, oneInchGate: oneInchGate, progress: progress, stop: stop)
    }

    public func planCancel(
        _ order: OpenOrder, walletID: UUID, account: DerivedAccount, via: OpenOrder.Cancellation, nonceQueue: PendingNonceQueue?
    ) async throws -> SigningPlan {
        throw SendEngineError.unavailable(kitText("Ordens limite ainda não estão disponíveis nesta rede."))
    }

    public func planCancel(
        _ order: OpenOrder, walletID: UUID, account: DerivedAccount, via: OpenOrder.Cancellation, nonceQueue: PendingNonceQueue?,
        signsOnColdDevice: Bool
    ) async throws -> SigningPlan {
        try await planCancel(order, walletID: walletID, account: account, via: via, nonceQueue: nonceQueue)
    }

    public func expiry(of signed: [SignedTransaction], plan: SigningPlan) async -> SignedExpiry { .unknown }

    public func onChainState(_ order: OpenOrder) async throws -> SignedOrderChainState {
        throw SendEngineError.unavailable(kitText("O andamento da ordem não está disponível nesta rede."))
    }

    public func bookRefusesForGood(_ order: OpenOrder) async -> Bool { false }

    public func orderPresence(ids: [String], account: DerivedAccount, oneInchRecords: [OneInchOrderRecord]) async -> OrderPresence { .unknown }

    public func orderProgress(id: String, account: DerivedAccount) async throws -> OrderProgress {
        throw SendEngineError.unavailable(kitText("O andamento da ordem não está disponível nesta rede."))
    }

    /// Cancela pelo jeito escolhido, sem fila local.
    public func planCancel(_ order: OpenOrder, walletID: UUID, account: DerivedAccount, via: OpenOrder.Cancellation) async throws -> SigningPlan {
        try await planCancel(order, walletID: walletID, account: account, via: via, nonceQueue: nil)
    }

    /// Cancela pelo jeito preferido da ordem.
    public func planCancel(_ order: OpenOrder, walletID: UUID, account: DerivedAccount) async throws -> SigningPlan {
        guard let via = order.cancellations.first else { throw SendEngineError.unavailable(kitText("Esta ordem não pode ser cancelada pela carteira.")) }
        return try await planCancel(order, walletID: walletID, account: account, via: via, nonceQueue: nil)
    }
}

public enum TradeEngines {
    /// As redes com troca nesta versao, na ordem da interface.
    public static var chains: [Chain] { Chain.all.filter { engine(for: $0) != nil } }

    public static func engine(for chain: Chain) -> (any TradeEngine)? {
        switch chain.family {
        case .utxo: return EngineRegistry.utxoTrade(chain)
        case .evm: return EngineRegistry.evmTrade(chain)
        case .solana: return EngineRegistry.solanaTrade(chain)
        case .xrpl: return EngineRegistry.xrplTrade(chain)
        case .stellar: return EngineRegistry.stellarTrade(chain)
        case .tron: return EngineRegistry.tronTrade(chain)
        case .ton: return EngineRegistry.tonTrade(chain)
        case .sui: return EngineRegistry.suiTrade(chain)
        case .cardano: return EngineRegistry.cardanoTrade(chain)
        case .polkadot: return EngineRegistry.polkadotTrade(chain)
        case .near: return EngineRegistry.nearTrade(chain)
        case .aptos: return EngineRegistry.aptosTrade(chain)
        }
    }
}

/// Os degraus de impacto no preco (docs/design/produto-ux.md T1). Acima de 15% (`severe`) a troca ja nao e recusada (decisao
/// do dono em 09/12/2026): o aviso fica vermelho, com a porcentagem e a perda, e a troca so revisa com o aceite, que o motor
/// confere no plano (`TradeImpactGap`, `TradeRequest.acceptedPriceImpactBps`). Os degraus de 1% e de 5% ficam como estavam.
public enum PriceImpact: Sendable {
    case normal, visible, confirm, severe

    public static func level(_ percent: Double?) -> PriceImpact {
        guard let percent else { return .normal }
        // A faixa vermelha pela mesma conta que o motor usa no plano (`TradeImpactGap`), para a tela e o motor nunca
        // discordarem na borda dos 15%.
        if TradeImpactGap.isSevere(TradeImpactGap.bps(percent: percent)) { return .severe }
        switch percent {
        case ..<1: return .normal
        case ..<5: return .visible
        default: return .confirm
        }
    }

    /// O degrau pede o aceite do dono na tela ("Entendo e quero trocar assim").
    public var needsAcceptance: Bool { self == .confirm || self == .severe }

    /// O aceite dado ao impacto `accepted` (em %, o da cotacao desenhada quando o dono marcou) cobre a cotacao com `current`?
    /// Igual no iOS e no Android. O mesmo degrau; na confirmacao (5% a 15%), o impacto de agora nao maior que o aceito, como
    /// sempre foi; na faixa vermelha, a regra que o motor confere (`TradeImpactGap.covers`: no maximo 1 ponto pior).
    public static func accepts(accepted: Double?, current: Double?) -> Bool {
        guard let accepted, let current else { return false }
        let now = level(current)
        guard level(accepted) == now else { return false }
        if now == .severe {
            return TradeImpactGap.covers(accepted: TradeImpactGap.bps(percent: accepted), current: TradeImpactGap.bps(percent: current))
        }
        return current <= accepted
    }

    /// O impacto aceito que vai no pedido do plano (`TradeRequest.acceptedPriceImpactBps`): so na faixa vermelha, e so com o
    /// aceite cobrindo a cotacao de agora. `nil` fora disso.
    public static func acceptedBps(accepted: Double?, current: Double?) -> Int? {
        guard level(current) == .severe, accepts(accepted: accepted, current: current) else { return nil }
        return TradeImpactGap.bps(percent: accepted)
    }
}
