import EscaliburChains
import EscaliburCore
import EscaliburEngines
import Foundation

// O registro de "Refazer quando vencer" (`LimitRenewal`) e o que sobra de cada ordem vencida (`TradeEngine.renewalLeft`) moram no
// Kit (LimitRenewalCheck.swift), os mesmos do iOS, em qualquer livro: so na CoW, so na 1inch e nas duas (29/11/2026). Sem
// servidor, e com a chave so no celular, nada refaz a ordem sozinho: o app avisa quando o prazo acaba e, na abertura seguinte,
// pergunta se refaz. Refazer passa pela mesma revisao, PIN ou biometria e assinatura de qualquer ordem.

enum Renovacoes {
    /// Uma ordem vencida, pronta para a pergunta: o que ainda falta vender (ela pode ter saido em
    /// parte) e o minimo pelo mesmo preco.
    struct Vencida {
        let registro: LimitRenewal
        let rede: Chain
        let vende: Asset
        let compra: Asset
        let quantia: BigUInt
        let minimo: BigUInt
        /// Quanto da ordem vencida chegou a sair, de 0 a 1.
        let fracao: Double
    }

    private static let trava = NSLock()
    nonisolated(unsafe) private static var vencidas: [Vencida] = []
    /// Deixadas para depois nesta abertura do app.
    nonisolated(unsafe) private static var depois: Set<String> = []
    /// Cada leitura sobe a geracao, e so a ultima grava: uma leitura da carteira de antes, ou de antes de travar, nao
    /// poe as vencidas dela na pergunta de outra (revisao da decima terceira passada).
    nonisolated(unsafe) private static var geracao = 0

    /// So as redes com andamento de ordem lido da rede: a CoW. No XRP Ledger e na Stellar a oferta
    /// que some pode ter executado, e o app nao saberia se refaz.
    static func suporta(_ rede: Chain) -> Bool { CoWProtocol.supports(rede) }

    /// A ordem da lista com refazer ligado: a da CoW e a so da 1inch pelo id, a irma da 1inch de uma dupla pelo hash dela, como no iOS.
    static func renova(_ id: String) -> Bool {
        let id = id.lowercased()
        return Sessao.shared.metadata.limitRenewals?.contains { $0.orderID.lowercased() == id || $0.oneInchHash?.lowercased() == id } == true
    }

    /// Depois de a ordem ir para a rede: guarda os dados e marca o aviso do fim do prazo. O livro e o prazo saem da ordem enviada
    /// (`LimitRenewal(plan:ids:request:)`, como no iOS): o `validTo` do UID da CoW, ou a expiracao gravada na da 1inch, nunca o
    /// hash de 32 bytes lido como UID.
    /// `avisar`: o aviso do fim do prazo. A carteira com passphrase fica sem ele: a hora do aviso e o fim do prazo da ordem,
    /// e liga o aviso a ordem e ao dono; a pergunta aparece ao destravar (setima passada de 03/11/2026).
    /// `epoca`: a do apagar tudo, lida antes do envio: depois de um apagar, a ordem antiga nao entra (decima segunda passada).
    static func registrar(_ ids: [String], plano: SigningPlan, pedido: LimitOrderRequest, avisar: Bool, epoca: Int) {
        guard Vigias.epocaAgora == epoca, suporta(pedido.chain), let registro = LimitRenewal(plan: plano, ids: ids, request: pedido) else { return }
        let id = registro.orderID
        // Depois do envio da ordem: vale mesmo que o app tenha travado durante ele.
        Sessao.shared.alterarOuDepois { metadata in
            // A carteira da ordem ainda esta aqui: depois de um apagar tudo, o destravar seguinte e o de outra.
            guard metadata.wallets.contains(where: { $0.id == pedido.walletID }) else { return }
            var lista = metadata.limitRenewals ?? []
            lista.removeAll { $0.orderID == id }
            lista.append(registro)
            metadata.limitRenewals = lista
        }
        if avisar { VigiaDeOrdens.marcarFimDoPrazo(id, em: registro.expiresAt.addingTimeInterval(60), epoca: epoca) }
    }

    /// Ao travar e ao apagar tudo (`carteira` nil): nada da leitura de antes fica para a pergunta, e a leitura em curso nao
    /// grava. Ao remover uma carteira, so as vencidas dela saem (a leitura em curso ja confere se a carteira existe).
    static func esquecer(carteira: UUID?) {
        trava.withLock {
            guard let carteira else {
                vencidas = []
                depois = []
                geracao += 1
                return
            }
            vencidas.removeAll { $0.registro.walletID == carteira }
            geracao += 1
        }
    }

    static func esquecer(_ id: String) {
        Sessao.shared.alterarOuDepois { $0.limitRenewals?.removeAll { $0.orderID == id } }
        VigiaDeOrdens.desmarcarFimDoPrazo(id)
        trava.withLock { vencidas.removeAll { $0.registro.orderID == id } }
    }

    /// O minimo pelo que falta vender, no preco da ordem: para cima, nunca abaixo dele.
    static func minimo(_ registro: LimitRenewal, resta: BigUInt) -> BigUInt {
        guard !registro.amountIn.isZero else { return 0 }
        return (registro.minimumOut * resta + registro.amountIn - BigUInt(1)) / registro.amountIn
    }

    private static func ativo(_ id: String, _ rede: Chain) -> Asset? {
        if Asset.native(rede).id == id { return .native(rede) }
        return TokenRegistry.assets(on: rede).first { $0.id == id } ?? Ordens.resolver(id, listado: nil, rede: rede)
    }

    /// Le na rede as ordens vencidas da carteira escolhida. Executada ou cancelada sai da lista;
    /// vencida com algo a vender vira pergunta; sem resposta da rede, fica para a proxima vez.
    static func atualizar() async {
        guard Sessao.shared.fase == .unlocked, let carteira = Sessao.shared.metadata.selectedWallet, !carteira.isWatchOnly else { return }
        let minha = trava.withLock { () -> Int in
            geracao += 1
            return geracao
        }
        let agora = Date()
        var achadas: [Vencida] = []
        for registro in Sessao.shared.metadata.limitRenewals ?? [] where registro.walletID == carteira.id && registro.expiresAt <= agora {
            guard let rede = Chain.all.first(where: { $0.id == registro.chainID }), let motor = TradeEngines.engine(for: rede),
                  let conta = carteira.account(rede), let vende = ativo(registro.sellAssetID, rede), let compra = ativo(registro.buyAssetID, rede) else {
                esquecer(registro.orderID)
                continue
            }
            // Pela rede, em qualquer livro (`renewalLeft`, como no iOS): sem resposta, fica para a proxima vez.
            switch await motor.renewalLeft(registro, account: conta, now: agora) {
            case .unknown, .open:
                continue
            case .done:
                esquecer(registro.orderID)
            case .redo(let resta, let fracao):
                achadas.append(Vencida(registro: registro, rede: rede, vende: vende, compra: compra, quantia: resta,
                                       minimo: minimo(registro, resta: resta), fracao: fracao))
            }
        }
        // A carteira ainda e a escolhida, ainda existe e o app nao travou no meio.
        let metadata = Sessao.shared.metadata
        guard Sessao.shared.fase == .unlocked, metadata.selectedWalletID == carteira.id, metadata.wallets.contains(where: { $0.id == carteira.id })
        else { return }
        trava.withLock {
            guard geracao == minha else { return }
            vencidas = achadas
        }
    }

    /// So as da carteira escolhida: a de outra carteira nunca vira pergunta nem ordem nesta.
    private static func daEscolhida(_ lista: [Vencida]) -> [Vencida] {
        let escolhida = Sessao.shared.metadata.selectedWalletID
        return lista.filter { $0.registro.walletID == escolhida }
    }

    static func vencida(_ id: String) -> Vencida? {
        daEscolhida(trava.withLock { vencidas }).first { $0.registro.orderID == id }
    }

    static func adiar(_ id: String) {
        trava.withLock { _ = depois.insert(id) }
    }

    // MARK: A pergunta

    struct Pergunta: Encodable {
        let id: String
        let vende: Troca.Estado.Ativo
        let titulo: String
        let minimo: String
        let texto: String
        let parcial: String?
        let abaixoDoMercado: String?
        let mais: String?
    }

    static func validade(_ segundos: TimeInterval) -> String {
        let dias = max(1, Int((segundos / 86_400).rounded()))
        return dias == 1 ? Textos.t("1 dia") : preencher(Textos.t("%lld dias"), "\(dias)")
    }

    /// A primeira vencida que o dono nao deixou para depois.
    static func pergunta() -> Pergunta? {
        let pendentes = daEscolhida(trava.withLock { vencidas.filter { !depois.contains($0.registro.orderID) } })
        guard let v = pendentes.first else { return nil }
        let quantia = Saldos.decimal(v.quantia, casas: v.vende.decimals)
        let alvo = quantia > 0 ? Saldos.decimal(v.minimo, casas: v.compra.decimals) / quantia : 0
        // O mercado ja paga mais que o preco da ordem: refeita, ela sai na hora.
        var abaixo = false
        if let precoDaVenda = Saldos.shared.preco(v.vende), let precoDaCompra = Saldos.shared.preco(v.compra), precoDaVenda > 0, precoDaCompra > 0, alvo > 0 {
            abaixo = alvo < (precoDaVenda / precoDaCompra) * 0.98
        }
        let fracao = v.fracao * 100
        let restantes = pendentes.count - 1
        // Pagando com stablecoin ou BNB, a ordem e uma compra e o preco e o do token comprado (`LimitPriceSide`), como no iOS.
        let comprando = LimitPriceSide.of(sell: v.vende, buy: v.compra) == .buy
        let linha: (ativo: String, preco: String, moeda: String) = {
            guard comprando else { return (v.vende.symbol, Fmt.agrupado(alvo, casas: 6, aparar: true), v.compra.symbol) }
            let texto = LimitPriceSide.buyPriceText(amountIn: v.quantia, minimumOut: v.minimo, sellDecimals: v.vende.decimals,
                                                    buyDecimals: v.compra.decimals) ?? "0"
            return (v.compra.symbol, Fmt.agrupado(Double(texto) ?? 0, casas: 6, aparar: true), v.vende.symbol)
        }()
        return Pergunta(
            id: v.registro.orderID, vende: Troca.dto(v.vende),
            titulo: preencher(Textos.t("Vender %@"), Fmt.cripto(v.quantia, casas: v.vende.decimals, simbolo: v.vende.symbol)),
            minimo: preencher(Textos.t("por no mínimo %@"), Fmt.cripto(v.minimo, casas: v.compra.decimals, simbolo: v.compra.symbol)),
            texto: preencher(Textos.t("1 %@ a %@ %@, na %@. Refeita, vale por mais %@."), linha.ativo, linha.preco,
                             linha.moeda, v.rede.name, validade(v.registro.validFor)),
            parcial: v.fracao > 0 ? preencher(Textos.t("%@ da ordem chegou a sair antes de vencer. Refazer vende o que falta, no mesmo preço."),
                                              Fmt.agrupado(fracao, casas: fracao < 10 ? 1 : 0, aparar: true) + "%") : nil,
            abaixoDoMercado: !abaixo ? nil : comprando
                ? Textos.t("O preço de mercado já está abaixo do preço desta ordem. Refeita agora, ela sai na hora, ao preço de mercado ou melhor.")
                : Textos.t("O mercado já paga mais que o preço desta ordem. Refeita agora, ela sai na hora, ao preço de mercado ou melhor."),
            mais: restantes <= 0 ? nil : restantes == 1 ? Textos.t("Mais 1 ordem vencida depois desta")
                : preencher(Textos.t("Mais %lld ordens vencidas depois desta"), "\(restantes)")
        )
    }
}
