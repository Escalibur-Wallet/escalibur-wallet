import EscaliburChains
import EscaliburCore
import EscaliburEngines
import SwiftUI

/// Navegacao do app: aba atual, pilhas, e os fluxos em tela cheia.
@MainActor
@Observable
final class Router {
    enum Tab: Hashable { case wallet, market, trade, activity, settings }
    enum TradeMode: Hashable { case now, limit, bridge }

    enum Flow: Identifiable, Hashable {
        case send(Asset?)
        var id: String {
            switch self {
            case .send(let asset): return "send:\(asset?.id ?? "")"
            }
        }
    }

    var tab: Tab = .wallet {
        // A Trocar recusada em "Todas as carteiras" vale em todo caminho que muda a aba, nao so no toque na barra (o
        // `MainTabs` diz o motivo; aqui so nao muda).
        didSet { if tab == .trade, tradeLocked, oldValue != .trade { tab = oldValue } }
    }
    var tradeMode: TradeMode = .now
    /// "Todas as carteiras" ligado (`AppSession.allWalletsMode`, que `MainTabs` acompanha): a aba Trocar e os atalhos para ela
    /// recusam, com o motivo (`tradeLockedReason`). A troca le e assina uma carteira so.
    var tradeLocked = false
    var walletPath = NavigationPath()
    var marketPath = NavigationPath()
    var flow: Flow?
    /// Ativo que a aba Trocar deve abrir escolhido, vindo do detalhe de uma moeda.
    /// `sell` verdadeiro: vender este ativo; falso: comprar.
    var tradePreset: (asset: Asset, sell: Bool)?
    /// Editar uma ordem limite aberta (pedido do dono, 17/10/2026): a ordem limite abre com
    /// os valores dela, e a revisao cancela a atual antes de criar a nova.
    var limitEdit: LimitEdit?
    /// "Criar de novo" de uma troca que nao foi renovada (build 27, 17/12/2026): a ordem limite da aba Trocar preenchida com
    /// os valores dela, como se o dono os tivesse digitado (`TradeView.applyLimitPrefill`).
    var limitPrefill: LimitPrefill?
    /// Envelope aberto pelo sistema (AirDrop, Arquivos) esperando o app destravar.
    var incomingEnvelope: URL?
    /// Moeda de um alerta de preco tocado: o Mercado abre a pagina dela.
    var pendingCoinID: String?

    func present(_ flow: Flow) { self.flow = flow }

    /// O motivo do Trocar apagado em "Todas as carteiras": a troca le e assina uma carteira so.
    static var tradeLockedReason: String { String(localized: "Trocar funciona em uma carteira por vez. Escolha uma carteira.") }

    /// Comprar, Vender e Trocar de uma moeda (a pagina do Mercado, o detalhe da Carteira, o token fora da lista): a propria aba
    /// Trocar, sempre na troca imediata, com a moeda ja escolhida do lado certo (pedido do dono, 15/12/2026: "deve simplesmente
    /// abrir o swap"). O modo muda aqui, na hora, e nao depende de a aba ler a escolha: deixada no Limite ou na Ponte, ela podia
    /// abrir no modo de antes. A escolha e aplicada pela aba (`TradeView.applyPreset`), com as regras de sempre. A pagina da moeda
    /// sai da pilha, como no Android (`Navegacao.fecharTudo`).
    /// Devolve falso, sem mudar nada, com o Trocar recusado em "Todas as carteiras": quem chama diz o motivo.
    @discardableResult
    func openTrade(_ asset: Asset, sell: Bool) -> Bool {
        guard !tradeLocked else { return false }
        tradeMode = .now
        tradePreset = (asset, sell)
        tab = .trade
        walletPath = NavigationPath()
        marketPath = NavigationPath()
        return true
    }

    /// "Criar de novo" do cartao das trocas que nao foram renovadas: a aba Trocar, no modo Limite, com a ordem preenchida.
    /// Nada e criado aqui: a revisao, a conferencia do motor e a assinatura sao as de sempre.
    @discardableResult
    func openLimit(_ prefill: LimitPrefill) -> Bool {
        guard !tradeLocked else { return false }
        limitPrefill = prefill
        tradeMode = .limit
        tab = .trade
        walletPath = NavigationPath()
        marketPath = NavigationPath()
        return true
    }

    /// Travou: o que sobe por cima da carteira e mora aqui (o envio, o envelope aberto de outro app) nao volta depois do
    /// PIN. A tela fechada perde o que tinha digitado, como no bloqueio de sempre (a folha do Receber, as de dentro do
    /// envio). A aba e as pilhas de cada aba ficam. O envelope que chega com o app ja travado nao passa por aqui: espera o
    /// destravar, como antes.
    func closeOnLock() {
        flow = nil
        incomingEnvelope = nil
    }

    /// Sem carteira, o app volta ao comeco: a proxima abre na aba Carteira, e nao na aba de
    /// onde a ultima foi removida (visto no Android, 24/10/2026).
    func restart() {
        tab = .wallet
        tradeMode = .now
        walletPath = NavigationPath()
        marketPath = NavigationPath()
        flow = nil
        tradePreset = nil
        limitEdit = nil
        limitPrefill = nil
        pendingCoinID = nil
    }
}

/// A ordem em edicao: a aberta, o jeito de cancelar e os ativos de cada lado.
struct LimitEdit: Equatable, Identifiable {
    let order: OpenOrder
    let via: OpenOrder.Cancellation
    let sell: Asset
    let buy: Asset
    /// As gemeas de uma ordem nas duas: a da 1inch da mesma linha (a `order` e a da CoW). Nela e na so da 1inch, o Editar muda
    /// so o "Refazer quando vencer" (`LimitRenewOnlyEdit.onlyRenew`).
    var sibling: OpenOrder? = nil

    var id: String { order.id }

    static func == (a: LimitEdit, b: LimitEdit) -> Bool { a.order.id == b.order.id }
}

/// A ordem limite preenchida por "Criar de novo" (`Router.openLimit`): o par, o valor vendido, o minimo, o prazo, os livros e
/// o "Refazer quando vencer" da troca que nao foi renovada, e a linha do cartao (`DroppedReplacement.id`) que sai quando a
/// ordem nova for enviada.
struct LimitPrefill: Identifiable {
    let id = UUID()
    let sell: Asset
    let buy: Asset
    let amountIn: BigUInt
    let minimumOut: BigUInt
    let validFor: TimeInterval?
    let venue: LimitOrderVenue
    let renew: Bool
    let droppedID: String
}

