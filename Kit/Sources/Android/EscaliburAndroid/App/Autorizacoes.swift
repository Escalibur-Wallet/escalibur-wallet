import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import Foundation

/// As autorizacoes que o app oferece retirar ou reduzir (08/12/2026, como no iOS): o cartao da troca que falhou, o da ordem
/// que saiu da lista e o da ordem recusada pelo livro, com Retirar pela revisao da troca (`Troca.retirar`), que le de novo e
/// simula. As linhas mostradas ficam guardadas por id: "troca.retirar" so aceita uma delas.
enum Autorizacoes {
    struct Linha: Encodable, Equatable, Sendable {
        let id: String
        let valor: String
        let contrato: String
        /// Item 4 (08/12/2026): a reducao ao que as ordens abertas do livro usam (o valor que fica); nil na retirada a zero.
        var manter: String? = nil
        /// "Retirar", "Reduzir", "Autorizar" ou nil (a do livro ja no que as ordens abertas usam: nada a fazer).
        var acao: String? = nil
        /// C3: a volta das ordens abertas sem autorizacao (o cartao "As ordens abertas ficaram sem autorizacao.").
        var restaura = false
        /// Build 28, A4: a linha discreta da lista de ordens ("SHIB (1inch, CoW)"): o simbolo do token e o nome do livro; e a
        /// rede, o token e o livro, para nunca oferecer a remocao com uma troca em curso nele.
        var simbolo: String? = nil
        var livro: String? = nil
        var rede: String? = nil
        var ativo: String? = nil
        var venue: String? = nil
    }

    private static let trava = NSLock()
    nonisolated(unsafe) private static var guardadas: [String: (TradeAllowance, Chain, UUID)] = [:]
    /// As guardadas que uma ordem aberta usa, pela ultima conferencia: a revisao da retirada avisa.
    nonisolated(unsafe) private static var emUso: Set<String> = []

    private static func chave(_ autorizacao: TradeAllowance, dona: UUID) -> String { "\(dona.uuidString)|\(autorizacao.id)" }

    /// Guarda a autorizacao para "troca.retirar" e devolve a linha que o cartao mostra. `ordens`: as ordens abertas contra as
    /// quais conferir (o aviso da revisao da retirada); sem elas, a ultima lista da tela de ordens.
    static func guardar(_ autorizacao: TradeAllowance, rede: Chain, ordens: [OpenOrder]? = nil) -> Linha? {
        guard let dona = Sessao.shared.metadata.selectedWalletID else { return nil }
        let id = chave(autorizacao, dona: dona)
        let usada = SignedOrders.usedByOpenOrder(autorizacao, orders: ordens ?? Ordens.shared.abertas())
        trava.withLock {
            guardadas[id] = (autorizacao, rede, dona)
            if usada { emUso.insert(id) } else { emUso.remove(id) }
        }
        return Linha(id: id, valor: autorizacao.amountText, contrato: autorizacao.spenderName,
                     manter: autorizacao.keep.isZero ? nil : autorizacao.keepText,
                     acao: autorizacao.restore ? Textos.t("Autorizar") : autorizacao.keep.isZero ? Textos.t("Retirar") : Textos.t("Reduzir"),
                     restaura: autorizacao.restore)
    }


    /// O aviso da revisao da retirada: ha ordem aberta que usa a autorizacao.
    static func avisoDaRetirada(_ autorizacao: TradeAllowance) -> String? {
        guard let dona = Sessao.shared.metadata.selectedWalletID else { return nil }
        return trava.withLock { emUso.contains(chave(autorizacao, dona: dona)) } ? SignedOrders.allowanceInUseNote : nil
    }

    static func guardada(_ id: String) -> (TradeAllowance, Chain, UUID)? { trava.withLock { guardadas[id] } }

    static func esquecerTudo() { trava.withLock { guardadas = [:]; emUso = [] } }
}
