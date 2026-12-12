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
        return Sessao.shared.metadata.limitRenewals?.contains { !$0.isReplacement && ($0.orderID.lowercased() == id || $0.oneInchHash?.lowercased() == id) } == true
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

    /// Editar mudando so o "Refazer quando vencer" (`LimitRenewOnlyEdit`, 09/12/2026, como no iOS): grava ou tira o registro da
    /// ordem aberta, sem cancelar nem assinar nada, e sem rede. A gravacao recusada volta como erro, e nada muda. `avisar`: o
    /// aviso do fim do prazo (a carteira com passphrase fica sem ele).
    static func mudarSoRefazer(_ mudanca: LimitRenewOnlyEdit.Change, avisar: Bool) throws {
        guard Sessao.shared.fase == .unlocked else { throw Sessao.Falha.travada }
        let epoca = Vigias.epocaAgora
        try Sessao.shared.alterar { metadata in
            metadata.limitRenewals = LimitRenewOnlyEdit.applying(mudanca, to: metadata.limitRenewals ?? [])
        }
        switch mudanca {
        case .turnOn(let registro):
            if avisar { VigiaDeOrdens.marcarFimDoPrazo(registro.orderID, em: registro.expiresAt.addingTimeInterval(60), epoca: epoca) }
        case .turnOff(let id):
            VigiaDeOrdens.desmarcarFimDoPrazo(id)
            trava.withLock { vencidas.removeAll { $0.registro.orderID.lowercased() == id.lowercased() } }
        }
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
        // As trocas de ordem que morreram na espera (M4): a pergunta, ou o aviso de que sairam.
        await atualizarTrocas()
        let minha = trava.withLock { () -> Int in
            geracao += 1
            return geracao
        }
        let agora = Date()
        var achadas: [Vencida] = []
        for registro in Sessao.shared.metadata.limitRenewals ?? [] where registro.walletID == carteira.id && registro.expiresAt <= agora
            && !registro.isReplacement && !LimitReplacements.inReplacement(registro.orderID, list: Sessao.shared.metadata.limitRenewals ?? []) {
            // So a rede sem motor ou a carteira sem conta nela esquecem o registro; o token que nao resolveu agora (fora da
            // lista, ainda nao lido) fica para a proxima leitura (M1 da revisao final de 08/12/2026, como no iOS).
            guard let rede = Chain.all.first(where: { $0.id == registro.chainID }), let motor = TradeEngines.engine(for: rede),
                  let conta = carteira.account(rede) else {
                esquecer(registro.orderID)
                continue
            }
            guard let vende = ativo(registro.sellAssetID, rede), let compra = ativo(registro.buyAssetID, rede) else { continue }
            // Pela rede, em qualquer livro (`renewalLeft`, como no iOS): sem resposta, fica para a proxima vez. O relogio do
            // aparelho (o `expiresAt <= agora` acima) e so o filtro de quais registros vale a pena ler: quem diz que a ordem
            // venceu e a hora da rede, dentro do `renewalLeft` (pentest final de 07/12/2026).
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
            // O preco de muitos zeros sai resumido, como na lista de ordens (`Ordens.preco`) e no iOS: com seis casas fixas, o
            // token de fracao de centavo aparecia "1 KISHU a 0 USDT" (revisao de 08/12/2026).
            guard comprando else {
                let texto = Troca.textoDoPreco(alvo)
                if let resumido = Troca.zerosCompactos(texto) { return (v.vende.symbol, resumido, v.compra.symbol) }
                return (v.vende.symbol, alvo >= 0.001 ? Fmt.agrupado(alvo, casas: 6, aparar: true) : (texto.isEmpty ? "0" : texto), v.compra.symbol)
            }
            let texto = LimitPriceSide.buyPriceText(amountIn: v.quantia, minimumOut: v.minimo, sellDecimals: v.vende.decimals,
                                                    buyDecimals: v.compra.decimals, separator: NumberStyle.current.decimal) ?? "0"
            return (v.compra.symbol, Troca.zerosCompactos(texto) ?? TradeAmountInput.shown(texto), v.vende.symbol)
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

    // MARK: Troca de ordem em curso (M4 partes 2 e 3, 08/12/2026, como no iOS)

    nonisolated(unsafe) private static var trocasProntas: [LimitRenewal] = []
    nonisolated(unsafe) private static var trocasAdiadas: Set<String> = []
    nonisolated(unsafe) private static var avisosDeTroca: [String] = []

    /// Grava o registro antes de o cancelamento sair. Recusada (travado, gravacao que falhou), o erro sobe e nada e enviado. A
    /// carteira com passphrase grava como os registros de refazer de sempre, sem aviso do sistema.
    static func gravarTroca(nova: LimitOrderRequest, antiga: OpenOrder, transacao: String?, refazer: Bool) throws {
        guard Sessao.shared.fase == .unlocked else { throw SendEngineError.message(LimitReplacements.notSaved) }
        let faixa = antiga.venue == .oneInch ? Troca.faixaUmInch(de: antiga) : antiga.siblingID.flatMap { _ in Troca.faixaDaGemea(de: antiga) }
        let registro = LimitReplacements.record(walletID: nova.walletID, chainID: nova.chain.id, sellAssetID: nova.sell.id,
                                                buyAssetID: nova.buy.id, amountIn: nova.amountIn, minimumOut: nova.minimumOut,
                                                validFor: nova.validFor, venue: nova.venue, old: antiga, cancelTransaction: transacao,
                                                oneInchSlot: faixa, renewLimit: refazer)
        try Sessao.shared.alterar { metadata in
            metadata.limitRenewals = try LimitReplacements.adding(registro, to: metadata.limitRenewals ?? []) { _ in }
        }
    }

    static func anotarCancelamentoDaTroca(antiga: String, referencia: CoWCancelReference) {
        Sessao.shared.alterarOuDepois { metadata in
            guard let lista = metadata.limitRenewals else { return }
            metadata.limitRenewals = LimitReplacements.updatingCoWCancel(oldOrderID: antiga, transaction: referencia.transaction,
                                                                         base: referencia.base, in: lista)
        }
    }

    /// M1 das ordens (revisao final de 08/12/2026, como no iOS): os ids da ordem NOVA, do plano assinado, no registro da troca
    /// ANTES do envio da etapa 2. A gravacao recusada nao segura o envio: sem o id, a retomada cai na leitura das ordens
    /// abertas (`LimitReplacements.settle`).
    static func anotarTentativa(antiga: String, ids: [String]) {
        guard !ids.isEmpty else { return }
        try? Sessao.shared.alterar { (metadata: inout Metadata) -> Void in
            guard let lista = metadata.limitRenewals else { return }
            metadata.limitRenewals = LimitReplacements.notingAttempt(oldOrderID: antiga, ids: ids, in: lista)
        }
    }

    /// A recusa firme da ordem nova (`TradeRefusedForSure`): os ids tentados saem do registro.
    static func limparTentativa(antiga: String, ids: [String]) {
        guard !ids.isEmpty else { return }
        Sessao.shared.alterarOuDepois { metadata in
            guard let lista = metadata.limitRenewals else { return }
            metadata.limitRenewals = LimitReplacements.clearingAttempt(oldOrderID: antiga, ids: ids, in: lista)
        }
    }

    /// A ultima conferencia das trocas em curso pela rede (`LimitReplacements.settle`), como no iOS: a lista de ordens chama a
    /// cada poucos segundos, e a mesma conferencia vale por um minuto para a mesma carteira e os mesmos registros.
    nonisolated(unsafe) private static var ultimaConferencia: (em: Date, carteira: UUID, registros: [LimitRenewal], resultado: LimitReplacements.Settled)?
    /// Quando a ordem tentada de cada troca foi vista ausente (`Settled.absent`), pelo id da antiga.
    nonisolated(unsafe) private static var tentativasAusentes: [String: Date] = [:]

    /// C4 (B4, como no iOS): as trocas que `alreadyCreated` achou com a ordem nova ja criada e cuja retirada a gravacao recusou.
    /// A retirada e tentada de novo na proxima leitura, e a pergunta "Criar a ordem nova?" nunca aparece para elas.
    nonisolated(unsafe) private static var trocasJaCriadas: Set<String> = []

    /// Tira o registro da troca. A gravacao que falha (ou o app travado no meio) nao e engolida: o registro fica, para a proxima
    /// leitura tentar de novo, e o resultado diz se saiu.
    ///
    /// `novas` (M3 do fecho de 08/12/2026, como no iOS): os ids da ordem NOVA que a etapa 2 acabou de enviar. O registro sai e
    /// eles ficam nos outros registros de troca da carteira como ordens que nao sao deles (`LimitReplacements.finishing`); com
    /// a gravacao recusada, ficam lembrados na memoria (`trocasJaCriadas`), e a pergunta nunca aparece para esta troca.
    @discardableResult
    static func esquecerTroca(antiga: String, novas: [String] = []) -> Bool {
        trava.withLock { trocasProntas.removeAll { $0.replacement?.oldOrderID == antiga } }
        do {
            try Sessao.shared.alterar { metadata in
                guard let lista = metadata.limitRenewals else { return }
                metadata.limitRenewals = LimitReplacements.finishing(oldOrderID: antiga, newIDs: novas, in: lista)
            }
        } catch {
            if !novas.isEmpty { trava.withLock { _ = trocasJaCriadas.insert(antiga) } }
            return false
        }
        // D e baixo 4: o aviso "Falta criar a ordem nova" DESTA troca sai, e so depois de o registro sair de verdade (antes
        // saia antes da gravacao: recusada, a troca continuava em curso sem aviso).
        VigiaDeOrdens.desmarcarEdicaoPendente(antiga: antiga)
        Eventos.emitir("estado", Data("{}".utf8))
        return true
    }

    /// Le a prova de cada troca em curso da carteira escolhida: pronta, entra na pergunta; saiu com aviso, o registro sai e o
    /// aviso fica; esperando, calado. Na abertura destravada (`atualizar`) e ao abrir a lista de ordens.
    static func atualizarTrocas() async {
        guard Sessao.shared.fase == .unlocked, let carteira = Sessao.shared.metadata.selectedWallet, !carteira.isWatchOnly else { return }
        var prontas: [LimitRenewal] = []
        let pendentes = LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteira.id)
        guard !pendentes.isEmpty else {
            trava.withLock { trocasProntas = [] }
            return
        }
        // M3 e M1 das ordens (revisao final de 08/12/2026, como no iOS): a prova e o id da ordem nova. Com o id tentado
        // anotado antes do envio, quem responde e a rede (`orderPresence`); sem ele, a ordem aberta igual, contra as ordens
        // da rede do registro LIDAS AGORA (antes vinha a ultima leitura da tela de ordens, vazia na abertura do app). Sem
        // resposta, espera.
        let gemeas = Ordens.gemeas().filter { $0.walletID == carteira.id }
        let registrosUmInch = Ordens.registrosUmInch().filter { $0.walletID == carteira.id }
        let (guardada, ausentes) = trava.withLock { () -> (LimitReplacements.Settled?, [String: Date]) in
            if let ultima = ultimaConferencia, ultima.carteira == carteira.id, ultima.registros == pendentes, Date().timeIntervalSince(ultima.em) < 60 {
                return (ultima.resultado, tentativasAusentes)
            }
            return (nil, tentativasAusentes)
        }
        let resolvidas: LimitReplacements.Settled
        if let guardada {
            resolvidas = guardada
        } else {
          resolvidas = await LimitReplacements.settle(pendentes, absentSince: ausentes, presence: { registro in
            guard let rede = Chain.all.first(where: { $0.id == registro.chainID }), let motor = TradeEngines.engine(for: rede),
                  let conta = carteira.account(rede), let ids = registro.replacement?.attemptedOrderIDs else { return .unknown }
            return await motor.orderPresence(ids: ids, account: conta, oneInchRecords: registrosUmInch.filter { $0.chainID == rede.id })
        }, openOrders: { redeID in
            guard let rede = Chain.all.first(where: { $0.id == redeID }), let motor = TradeEngines.engine(for: rede),
                  motor.supportsLimitOrders, let conta = carteira.account(rede) else { return nil }
            return try? await motor.openOrders(account: conta, includeOneInch: carteira.usesOneInch(on: rede),
                                               twins: gemeas.filter { $0.chainID == rede.id },
                                               oneInchRecords: registrosUmInch.filter { $0.chainID == rede.id }).orders
          })
          let lida = resolvidas
          trava.withLock {
              let agora = Date()
              for antiga in lida.absent where tentativasAusentes[antiga] == nil { tentativasAusentes[antiga] = agora }
              tentativasAusentes = tentativasAusentes.filter { lida.absent.contains($0.key) }
              ultimaConferencia = (agora, carteira.id, pendentes, lida)
          }
        }
        guard Sessao.shared.fase == .unlocked, Sessao.shared.metadata.selectedWalletID == carteira.id else { return }
        for registro in pendentes {
            // B4 (como no iOS): a ordem nova ja saiu, o registro sai sem perguntar. C4: com a gravacao recusada, fica lembrada
            // como criada (nunca vira pergunta) e a retirada e tentada de novo na proxima leitura.
            if let antiga = registro.replacement?.oldOrderID,
               trava.withLock({ trocasJaCriadas.contains(antiga) }) || resolvidas.created.contains(antiga) {
                let saiu = esquecerTroca(antiga: antiga)
                trava.withLock { if saiu { trocasJaCriadas.remove(antiga) } else { trocasJaCriadas.insert(antiga) } }
                continue
            }
            // Sem resposta da rede sobre a ordem nova: nada e perguntado nesta leitura.
            if let antiga = registro.replacement?.oldOrderID, resolvidas.waiting.contains(antiga) { continue }
            guard let rede = Chain.all.first(where: { $0.id == registro.chainID }), let motor = TradeEngines.engine(for: rede),
                  let conta = carteira.account(rede) else { continue }
            switch await CancellationWait.replacementState(registro, engine: motor, account: conta, chain: rede) {
            case .waiting: continue
            case .ready: prontas.append(registro)
            case .gone(let aviso):
                if let antiga = registro.replacement?.oldOrderID { esquecerTroca(antiga: antiga) }
                trava.withLock { avisosDeTroca.append(aviso) }
            }
        }
        guard Sessao.shared.metadata.selectedWalletID == carteira.id else { return }
        trava.withLock { trocasProntas = prontas }
    }

    struct PerguntaDaTroca: Encodable { let id: String; let titulo: String; let texto: String; let bloqueia: Bool; let pedeAceite: Bool }

    /// M3 (como no iOS): a ordem nova comparada com o preco de agora; o texto com ativo, valor e preco.
    static func conferenciaDaTroca(_ registro: LimitRenewal) -> (LimitResumeCheck, String)? {
        guard let rede = Chain.all.first(where: { $0.id == registro.chainID }),
              let venda = Ordens.resolver(registro.sellAssetID, listado: TokenRegistry.tokens.first { $0.id == registro.sellAssetID }, rede: rede),
              let compra = Ordens.resolver(registro.buyAssetID, listado: TokenRegistry.tokens.first { $0.id == registro.buyAssetID }, rede: rede)
        else { return nil }
        let conferencia = LimitResumeCheck.of(amountIn: registro.amountIn, minimumOut: registro.minimumOut, sellDecimals: venda.decimals,
                                              buyDecimals: compra.decimals, sellPrice: Saldos.shared.preco(venda), buyPrice: Saldos.shared.preco(compra))
        let texto = conferencia.text(sell: venda.symbol, amount: Fmt.decimalSimples(registro.amountIn, casas: venda.decimals), buy: compra.symbol,
                                     minimum: Fmt.decimalSimples(registro.minimumOut, casas: compra.decimals))
        return (conferencia, texto)
    }
    struct Perguntas: Encodable { let pergunta: Pergunta?; let troca: PerguntaDaTroca?; let avisoDaTroca: String? }

    static func perguntaDaTroca() -> PerguntaDaTroca? {
        let dona = Sessao.shared.metadata.selectedWalletID
        guard let pronta = trava.withLock({ trocasProntas.first { !trocasAdiadas.contains($0.orderID) && $0.walletID == dona } }) else { return nil }
        let (conferencia, ordem) = conferenciaDaTroca(pronta) ?? (.unknown, "")
        return PerguntaDaTroca(id: pronta.orderID, titulo: LimitReplacements.readyQuestion,
                               texto: ordem + "\n\n" + Textos.t("A ordem nova abre na revisão, com tudo conferido de novo. Nada é criado sem você."),
                               bloqueia: conferencia.blocks, pedeAceite: conferencia.needsConsent)
    }

    static func trocaPronta(_ id: String) -> LimitRenewal? { trava.withLock { trocasProntas.first { $0.orderID == id } } }
    /// "Agora nao": pergunta de novo na proxima abertura.
    static func adiarTroca(_ id: String) { trava.withLock { _ = trocasAdiadas.insert(id) } }
    static func desistirTroca(_ id: String) {
        guard let antiga = trocaPronta(id)?.replacement?.oldOrderID else { return }
        esquecerTroca(antiga: antiga)
    }
    static func avisoDaTroca() -> String? { trava.withLock { avisosDeTroca.first } }
    static func avisoDaTrocaVisto() { trava.withLock { if !avisosDeTroca.isEmpty { avisosDeTroca.removeFirst() } } }
}
