import EscaliburCore
import Foundation

// A revisao da ponte, em portugues: de onde sai, para onde vai, quanto chega no minimo,
// quem recebe (a propria conta, caractere a caractere), a taxa da ponte, o tempo e o que
// acontece se nao chegar. O que sai, o minimo que chega e quem recebe vem da transferencia
// que o app montou e reconferiu (`BridgePlanner.reencode`), nunca da API.

enum BridgeReview {
    /// `coldWallet`: quem assina e a Escalibur Cold, que ainda nao assina o resgate do CCTP (re-auditoria de 19/12/2026, N3):
    /// a linha "Se nao chegar" diz isso antes do deposito, em vez de prometer o resgate.
    static func review(
        quote: ValidatedBridgeQuote, approvalValues: [BigUInt], approveQuote: EVMFeeQuote?, depositQuote: EVMFeeQuote,
        firstNonce: UInt64, coldWallet: Bool = false
    ) -> PlanReview {
        let intent = quote.intent
        let from = intent.from.chain
        let to = intent.to.chain
        let sell = intent.sell
        let receive = intent.receive
        let native = TradeAsset.native(from)
        let count = approvalValues.count + 1

        var lines: [PlanReview.Line] = [
            .init(kitText("De"), from.name),
            .init(kitText("Para"), to.name),
            .init(kitText("Sai"), TradeText.amount(intent.amount, sell), role: .sold),
            .init(kitText("Chega, no mínimo"), TradeText.amount(quote.minimumReceived, receive)),
            .init(kitText("Recebe"), kitText("A sua conta na \(to.name)")),
            .init(kitText("Endereço que recebe"), intent.recipientText, verbatim: true),
        ]

        switch quote.call {
        case .cctp(let transfer):
            lines.append(.init(kitText("Ponte"), kitText("CCTP da Circle: o USDC é queimado na \(from.name) e a própria Circle cunha o mesmo USDC na \(to.name)")))
            lines.append(.init(kitText("Taxa da ponte (máxima)"), TradeText.amount(transfer.maxFee, sell)))
            lines.append(.init(kitText("Entrega"), kitText("A Circle entrega na \(to.name) e cobra o gás de lá dentro da taxa acima. Você não precisa ter \(to.nativeSymbol) na \(to.name)")))
            // O tempo da padrao pela rede de origem, da tabela da Circle (`CCTPStandardTime`): na Linea sao horas.
            lines.append(.init(kitText("Tempo estimado"), quote.route == .cctpFast ? kitText("Menos de 1 minuto")
                               : kitText("Na \(from.name), \(CCTPStandardTime.of(from).text): o tempo da finalidade de lá")))
            // O resgate existe (`CCTPClaimPlanner`): a tela da ponte oferece "Resgatar" quando a Circle diz que a entrega falhou,
            // na carteira do aparelho. A Escalibur Cold ainda nao assina o resgate (N3): o aviso vem aqui, antes do deposito.
            lines.append(.init(kitText("Se não chegar"), coldWallet
                ? kitText("O USDC queimado só pode ser cunhado para a sua conta. Se a entrega da Circle falhar, esta versão não faz o resgate pela Escalibur Cold: o app mostra a falha, mas o resgate não sai da Cold")
                : kitText("O USDC queimado só pode ser cunhado para a sua conta. Se a entrega da Circle falhar, a tela da ponte oferece o resgate, que você assina e paga com \(to.nativeSymbol) na \(to.name)")))
            lines.append(.init(kitText("Contrato da Circle"), BridgeAllowlist.tokenMessenger.checksummed, verbatim: true, role: .assetReference))
        case .across(let transfer):
            lines.append(.init(kitText("Ponte"), kitText("Across: um relayer entrega na \(to.name) do próprio bolso, e o Across devolve a ele o seu depósito depois")))
            lines.append(.init(kitText("Taxa da ponte"), TradeText.amount(quote.bridgeFee, sell)))
            lines.append(.init(kitText("Tempo estimado"), quote.estimatedSeconds < 120 ? kitText("Segundos") : kitText("Uns \(quote.estimatedSeconds / 60) minutos")))
            let hours = (transfer.fillDeadline - transfer.quoteTimestamp) / 3_600
            lines.append(.init(kitText("Se não chegar"), kitText("Sem entrega em \(hours) horas, o depósito volta para esta conta na \(from.name), algumas horas depois do prazo")))
            lines.append(.init(kitText("Contrato do Across"), quote.to.checksummed, verbatim: true, role: .assetReference))
        case .mesh(let transfer):
            lines.append(.init(kitText("Ponte"), kitText("USDT0 da Tether: o USDT fica no contrato da própria Tether na \(from.name), e o contrato dela na Tron entrega o mesmo valor em USDT da Tron (TRC-20)")))
            lines.append(.init(kitText("Taxa da Tether"), TradeText.amount(quote.bridgeFee, sell)))
            lines.append(.init(kitText("Taxa de entrega"), kitText("\(TradeText.amount(transfer.nativeFee, native)) para a LayerZero levar a mensagem até a Tron. O que sobrar volta para você na mesma transação")))
            lines.append(.init(kitText("Entrega"), kitText("Você não precisa ter TRX na Tron: a entrega já está paga acima")))
            lines.append(.init(kitText("Tempo estimado"), kitText("Uns minutos: a LayerZero espera a confirmação na \(from.name) antes de entregar")))
            lines.append(.init(kitText("Se não chegar"), kitText("O USDT fica guardado no contrato da Tether até a entrega, que só pode ir para a sua conta na Tron. Ele não volta sozinho para a \(from.name)")))
            lines.append(.init(kitText("Contrato da Tether"), quote.to.checksummed, verbatim: true, role: .assetReference))
        }

        if sell.isNative {
            lines.append(.init(kitText("Autorização"), kitText("Não precisa: moeda nativa")))
        } else if approvalValues.isEmpty {
            lines.append(.init(kitText("Autorização"), kitText("Já existe, exata: \(TradeText.amount(intent.amount, sell))")))
            if let spender = quote.spender { lines.append(.init(kitText("Autorizado a gastar"), spender.checksummed, verbatim: true)) }
        } else if let spender = quote.spender {
            lines.append(.init(kitText("Autorização"), kitText("Exata: \(TradeText.amount(intent.amount, sell)), nunca ilimitada")))
            lines.append(.init(kitText("Autorizado a gastar"), spender.checksummed, verbatim: true))
            if approvalValues.count == 2 {
                lines.append(.init(kitText("Antes"), kitText("Zerar a autorização atual (exigência do \(sell.symbol))")))
            }
        }

        let approveCount = BigUInt(approvalValues.count)
        let expectedFee = depositQuote.expectedCost + (approveQuote?.expectedCost ?? 0) * approveCount
        let maxFee = depositQuote.maxCost + (approveQuote?.maxCost ?? 0) * approveCount
        lines.append(.init(kitText("Taxa da rede (estimada)"), TradeText.amount(expectedFee, native)))
        lines.append(.init(kitText("Taxa da rede (máxima)"), TradeText.amount(maxFee, native)))
        let l1 = depositQuote.l1DataFee + (approveQuote?.l1DataFee ?? 0) * approveCount
        if !l1.isZero { lines.append(.init(kitText("Parte da taxa paga à L1"), TradeText.amount(l1, native))) }
        lines.append(.init(kitText("Taxa da Escalibur"), kitText("Sem taxa da Escalibur")))
        lines.append(.init(kitText("Etapas"), approvalValues.isEmpty ? kitText("1 transação: o depósito na ponte") : kitText("\(count) transações: autorizar e depositar, nesta ordem")))
        lines.append(.init(kitText("Nonce"), count == 1 ? String(firstNonce) : kitText("\(String(firstNonce)) a \(String(firstNonce + UInt64(count - 1)))")))

        var warnings: [PlanReview.Warning] = []
        if quote.feePercent >= 1 { warnings.append(.highFee(percentOfAmount: quote.feePercent)) }
        if quote.touchesBinancePeg {
            // A moeda nao e a mesma dos dois lados: na BNB e a da Binance (revisao, M1).
            lines.append(.init(kitText("Na BNB"), kitText("\(intent.asset.symbol) da Binance (Binance-Peg): vale enquanto a Binance mantiver o lastro e o resgate")))
            warnings.append(.binancePeg(symbol: intent.asset.symbol))
        }
        // Na Tron, o que chega e o USDT da lista de la (o contrato em base58) e quem recebe e a
        // conta Tron da carteira; nas redes EVM, o ativo do destino e o proprio dono.
        let incoming: PlanReview.Movement
        if intent.to.chain.family == .tron {
            incoming = .token(intent.to.chain, contract: USDT0Mesh.tronUSDT.base58, quote.minimumReceived)
        } else {
            incoming = receive.movement(quote.minimumReceived)
        }
        return PlanReview(
            kind: .bridge, title: kitText("Levar \(TradeText.amount(intent.amount, sell)) para a \(to.name)"), lines: lines, warnings: warnings,
            transactionCount: count, outgoing: sell.movement(intent.amount), incomingMinimum: incoming,
            beneficiary: intent.recipientText
        )
    }
}
