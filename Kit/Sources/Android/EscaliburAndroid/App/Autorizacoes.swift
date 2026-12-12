import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import Foundation

/// Tela Autorizacoes (08/12/2026, como o `AllowancesView` do iOS): os contratos que podem gastar um token da carteira em
/// uso, com Retirar pela revisao da troca (`Troca.retirar`). A leitura e o maior de duas fontes, e a retirada le de novo e simula.
/// As linhas mostradas ficam guardadas por id: "troca.retirar" so aceita uma delas (ou a do cartao da troca que falhou).
enum Autorizacoes {
    struct Linha: Encodable, Equatable, Sendable {
        let id: String
        let rede: String
        let redeNome: String
        let simbolo: String
        let valor: String
        let contrato: String
        let endereco: String
        let enderecoCurto: String
        /// Ha ordem aberta que usa esta autorizacao (`SignedOrders.usedByOpenOrder`): o aviso da linha, e o da revisao da
        /// retirada (M3, 08/12/2026, como no iOS). nil sem ordem.
        var aviso: String? = nil
        /// Item 4 (08/12/2026): a reducao ao que as ordens abertas do livro usam (o valor que fica); nil na retirada a zero.
        var manter: String? = nil
        /// "Retirar", "Reduzir", "Autorizar" ou nil (a do livro ja no que as ordens abertas usam: nada a fazer).
        var acao: String? = nil
        /// C3: a volta das ordens abertas sem autorizacao (o cartao "As ordens abertas ficaram sem autorizacao.").
        var restaura = false
        /// A2 (caca de bugs de 09/12/2026, como no iOS): a autorizacao de livro numa rede cujas ordens nao deu para ler agora.
        /// Sem `acao`; a tela mostra este texto e "Tentar de novo". nil com as ordens lidas.
        var ordensNaoLidas: String? = nil
    }

    struct Retrato: Encodable, Sendable {
        let linhas: [Linha]
        /// As redes que nao deu para ler agora.
        let naoLidas: [String]
        /// A carteira de so observar ve a lista sem Retirar.
        let podeRetirar: Bool
    }

    private static let trava = NSLock()
    nonisolated(unsafe) private static var guardadas: [String: (TradeAllowance, Chain, UUID)] = [:]
    /// As guardadas que uma ordem aberta usa, pela ultima conferencia: a revisao da retirada avisa.
    nonisolated(unsafe) private static var emUso: Set<String> = []

    private static func chave(_ autorizacao: TradeAllowance, dona: UUID) -> String { "\(dona.uuidString)|\(autorizacao.id)" }

    /// Guarda a autorizacao para "troca.retirar" e devolve a linha que a tela mostra. `ordens`: as ordens abertas contra as
    /// quais conferir; sem elas, a ultima lista da tela de ordens.
    static func guardar(_ autorizacao: TradeAllowance, rede: Chain, ordens: [OpenOrder]? = nil) -> Linha? {
        guard let dona = Sessao.shared.metadata.selectedWalletID else { return nil }
        let id = chave(autorizacao, dona: dona)
        let usada = SignedOrders.usedByOpenOrder(autorizacao, orders: ordens ?? Ordens.shared.abertas())
        trava.withLock {
            guardadas[id] = (autorizacao, rede, dona)
            if usada { emUso.insert(id) } else { emUso.remove(id) }
        }
        let endereco = autorizacao.spender.checksummed
        return Linha(id: id, rede: rede.id, redeNome: rede.name, simbolo: autorizacao.asset.symbol, valor: autorizacao.amountText,
                     contrato: autorizacao.spenderName, endereco: endereco,
                     enderecoCurto: "\(endereco.prefix(6))…\(endereco.suffix(4))",
                     // B6 (caca de bugs de 09/12/2026): o aviso aparece tambem com Reduzir, como no iOS.
                     aviso: usada ? SignedOrders.allowanceInUseNote : nil,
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

    static func ler() async throws -> Retrato {
        let metadata = Sessao.shared.metadata
        guard let carteira = metadata.selectedWallet else { return Retrato(linhas: [], naoLidas: [], podeRetirar: false) }
        let desligadas = metadata.settings.disabledChainIDs
        // Os tokens da carteira: os que ela tem, as moedas adicionadas e os que ja trocou.
        let ativos = Saldos.shared.posicoes(carteira: carteira.id).map(\.asset) + metadata.customTokens + (metadata.tradedAssets ?? [])
        let alvos: [(Chain, any TradeEngine, DerivedAccount, [Asset])] = TradeEngines.chains.compactMap { rede in
            guard rede.family == .evm, !desligadas.contains(rede.id), let motor = TradeEngines.engine(for: rede),
                  let conta = carteira.account(rede) else { return nil }
            let daRede = ativos.filter { $0.chainID == rede.id }
            return daRede.isEmpty ? nil : (rede, motor, conta, daRede)
        }
        var achadas = [(TradeAllowance, Chain)]()
        var naoLidas = [String]()
        await withTaskGroup(of: (Chain, [TradeAllowance]?).self) { grupo in
            for (rede, motor, conta, tokens) in alvos {
                grupo.addTask { (rede, try? await motor.allowances(account: conta, tokens: tokens)) }
            }
            for await (rede, lidas) in grupo {
                if let lidas { achadas += lidas.map { ($0, rede) } } else { naoLidas.append(rede.name) }
            }
        }
        // As ordens abertas desta carteira nas redes com autorizacao a CoW ou a 1inch, lidas agora, como no iOS: a autorizacao
        // que uma delas usa ganha o aviso, e o Reduzir e o Retirar saem da regra do Kit (`SignedOrders.allowanceOffer`). A rede
        // que nao responde nao usa lista velha: as linhas de livro dela ficam sem botao, com tentar de novo (A2).
        let redesComLivro = alvos.map(\.0).filter { rede in achadas.contains { $0.1.id == rede.id && SignedOrders.isBookSpender($0.0.spender) } }
        let lido = redesComLivro.isEmpty ? (ordens: [OpenOrder](), naoLidas: Set<String>())
            : await Ordens.shared.lerParaConferir(carteira: carteira, redes: redesComLivro)
        let ordens = lido.ordens
        // A carteira mudou durante a leitura: nada desta lista vale para a nova.
        // A tela mostra "Nao deu para ler agora" com tentar de novo, e nunca a lista vazia como se nao houvesse autorizacao.
        guard Sessao.shared.metadata.selectedWalletID == carteira.id else { throw Nucleo.Falha(erro: "autorizacoes.outraCarteira") }
        let linhas = achadas
            .sorted { ($0.0.asset.chainID, $0.0.asset.symbol, $0.0.spenderName) < ($1.0.asset.chainID, $1.0.asset.symbol, $1.0.spenderName) }
            .compactMap { achada -> Linha? in
                switch SignedOrders.allowanceOffer(achada.0, orders: lido.naoLidas.contains(achada.1.id) ? nil : ordens) {
                case .revoke:
                    return guardar(achada.0, rede: achada.1, ordens: ordens)
                case .reduce(let manter):
                    var reduzida = achada.0
                    reduzida.keep = manter
                    return guardar(reduzida, rede: achada.1, ordens: ordens)
                case .nothing:
                    var linha = guardar(achada.0, rede: achada.1, ordens: ordens)
                    linha?.acao = nil
                    return linha
                case .ordersUnread:
                    var linha = guardar(achada.0, rede: achada.1, ordens: ordens)
                    linha?.acao = nil
                    linha?.ordensNaoLidas = SignedOrders.ordersUnreadNote
                    return linha
                }
            }
        return Retrato(linhas: linhas, naoLidas: naoLidas.sorted(), podeRetirar: !carteira.isWatchOnly)
    }
}
