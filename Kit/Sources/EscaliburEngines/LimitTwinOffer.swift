import EscaliburChains
import EscaliburCore
import Foundation

/// "Criar tambem na 1inch" e "Criar tambem na CoW" (pedido do dono, 14/12/2026): a ordem limite aberta num livro so ganha a
/// gemea no outro, com a mesma venda, o mesmo minimo e o mesmo prazo, e as duas ficam ligadas pelo registro das gemeas
/// (`DualLimitTwin`), como a ordem que ja nasce nas duas. A mesma regra no iOS e no Android: quando a folha da ordem oferece
/// o botao, e o pedido que ele monta. Quem confere de verdade e o motor (`EVMTradeEngine.planLimitOrder`, `twinOf`), com a
/// ordem lida agora do livro e da rede; aqui e so o que a lista ja mostra.
public enum LimitTwinOffer {
    public static let createOnOneInch = kitText("Criar também na 1inch")
    public static let createOnCoW = kitText("Criar também na CoW")
    /// A ordem que ja existe nao e mais a que a lista mostrava (executou em parte, foi cancelada, venceu, mudou).
    public static let changed = kitText("Esta ordem mudou desde que a lista foi lida. Atualize as ordens abertas e tente de novo.")
    public static let notChecked = kitText("Não deu para conferir agora a ordem que já existe. Tente de novo.")
    public static let alreadyTwinned = kitText("Esta ordem já tem a gêmea no outro livro.")
    public static let tooLate = kitText("Falta menos de 1 hora para esta ordem vencer: não dá mais para criar a gêmea.")

    /// O livro que falta a esta ordem, ou `nil` quando o botao nao aparece.
    ///
    /// So a ordem aberta num livro so (sem gemea ligada, `siblingID` e `twin` vazios), confirmada por uma fonte, sem recusa do
    /// livro, sem nada executado, com pelo menos 1 hora de prazo, numa rede com os dois livros, numa carteira que assina no
    /// aparelho (a fria fica de fora) e num par que os dois livros aceitam: nem a venda nem a compra da moeda nativa (a 1inch
    /// nao embrulha) e, para criar na CoW, so com a CoW dizendo que negocia o par (`support == .open`; sem resposta dela,
    /// `nil`, o botao nao aparece).
    public static func missingVenue(of order: OpenOrder, canSign: Bool, cold: Bool, cowSupport: LimitOrderPairSupport?,
                                    now: Date = Date()) -> LimitOrderVenue? {
        guard canSign, !cold, order.chain.family == .evm, OneInchProtocol.supportsDual(order.chain),
              order.siblingID == nil, order.twin == nil, order.sources > 0, !order.refusedByBook,
              let sell = order.sell, let buy = order.buy, sell.kind != .native, buy.kind != .native,
              !order.remainingSell.isZero, !order.minimumBuy.isZero, order.totalSell.map({ $0 == order.remainingSell }) ?? false,
              order.receivedBuy.map(\.isZero) ?? true,
              let expires = order.expiresAt, expires.timeIntervalSince1970 == expires.timeIntervalSince1970.rounded(.down),
              expires.timeIntervalSince1970 >= 0, expires.timeIntervalSince1970 <= TimeInterval(UInt32.max),
              CoWLimitOrderIntent.acceptsExactValidTo(UInt32(expires.timeIntervalSince1970), now: now) else { return nil }
        switch order.venue {
        case .cow:
            // O par na 1inch: as mesmas opcoes da ordem nova, sem depender do que a CoW diz dele (ela ja tem a ordem).
            return LimitOrderVenue.options(chain: order.chain, sell: sell, buy: buy, cold: false).contains(.oneInch) ? .oneInch : nil
        case .oneInch:
            guard let cowSupport, cowSupport == .open, CoWProtocol.supports(order.chain),
                  LimitOrderVenue.options(chain: order.chain, sell: sell, buy: buy, cold: false, support: cowSupport).contains(.cow)
            else { return nil }
            return .cow
        case .both:
            return nil
        }
    }

    /// O texto do botao para o livro que falta.
    public static func title(for venue: LimitOrderVenue) -> String? {
        switch venue {
        case .oneInch: return createOnOneInch
        case .cow: return createOnCoW
        case .both: return nil
        }
    }

    /// O pedido da gemea: a venda e o minimo da ordem que ja existe (inteira, sem nada executado), no livro que falta, com a
    /// ordem que ja existe como alvo. O prazo sai dela, no motor; `validFor` nao conta. `nil` quando `missingVenue` nao
    /// oferece o botao.
    public static func request(for order: OpenOrder, walletID: UUID, account: DerivedAccount, canSign: Bool, cold: Bool,
                               cowSupport: LimitOrderPairSupport?, oneInchRecords: [OneInchOrderRecord], backgroundWatch: Bool,
                               nonceQueue: PendingNonceQueue? = nil, now: Date = Date()) -> LimitOrderRequest? {
        guard let venue = missingVenue(of: order, canSign: canSign, cold: cold, cowSupport: cowSupport, now: now),
              let sell = order.sell, let buy = order.buy, account.chainID == order.chain.id else { return nil }
        var request = LimitOrderRequest(
            walletID: walletID, chain: order.chain, account: account, sell: sell, buy: buy, amountIn: order.remainingSell,
            minimumOut: order.minimumBuy, validFor: nil, nonceQueue: nonceQueue, venue: venue, backgroundWatch: backgroundWatch,
            oneInchRecords: oneInchRecords
        )
        request.twinOf = venue == .oneInch ? .cow(uid: order.id) : .oneInch(hash: order.id)
        return request
    }
}
