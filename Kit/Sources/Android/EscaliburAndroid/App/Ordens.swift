import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import Foundation

/// As ordens limite abertas desta carteira em todas as redes com ordem limite, lidas da rede (o
/// `OpenOrdersSection` e o `OpenOrdersBook` do iOS). Nao depende da rede escolhida na troca. A
/// interface rele a cada 6 s enquanto a lista esta na tela; a ordem que some da lista (executou ou
/// venceu) fica com o resultado final ate a lista ser lida do zero.
///
/// O resto da troca usa o livro: o disponivel de uma ordem nova desconta o que ainda falta vender
/// nas abertas do mesmo ativo, e a ordem com cancelamento enviado sai da lista na hora, mas continua
/// contando no que esta preso ate a rede parar de lista-la.
final class Ordens: @unchecked Sendable {
    static let shared = Ordens()
    private let trava = NSLock()

    private var carteiraID: UUID?
    /// nil: ainda nao lida nesta carteira.
    private var ordens: [OpenOrder]?
    private var falha: String?
    /// Cancelamento enviado e ainda listado pela rede: id da ordem e quando foi enviado.
    private var cancelando: [String: Date] = [:]
    /// As que sairam da lista nesta visita, com o andamento final.
    private var terminadas: [(ordem: OpenOrder, andamento: OrderProgress)] = []
    /// Redes que nao responderam na ultima leitura (as outras continuam na lista).
    private var semResposta: [Chain] = []
    /// As ordens assinadas que a CoW disse ter recusado: a lista dela nao as mostra, e o cancelamento
    /// na cadeia precisa delas (auditoria de 03/11/2026).
    private var assinadas: [String: OpenOrder] = [:]

    private init() {}

    // MARK: O que a troca consulta

    /// O que ainda falta vender nas ordens abertas que vendem este ativo (as com cancelamento
    /// enviado contam ate a rede confirmar: ate la elas ainda executam).
    func travado(_ ativo: Asset) -> BigUInt {
        let id = ativo.id.lowercased()
        return trava.withLock {
            guard carteiraID == Sessao.shared.metadata.selectedWallet?.id else { return BigUInt() }
            return (ordens ?? []).filter { $0.sellAssetID.lowercased() == id && $0.chain.id == ativo.chainID }
                .reduce(BigUInt()) { $0 + $1.remainingSell }
        }
    }

    /// A transacao do cancelamento na cadeia de cada ordem marcada, e a rede dela (o `cancelTransactions`
    /// do iOS, terceira passada da auditoria de 03/11/2026).
    private var transacoesDeCancelamento: [String: (transacao: String, rede: Chain)] = [:]

    func marcarCancelando(_ id: String, transacao: String? = nil, rede: Chain? = nil) {
        trava.withLock {
            cancelando[id] = Date()
            if let transacao, let rede { transacoesDeCancelamento[id] = (transacao, rede) }
        }
    }

    /// O cancelamento falhou na rede: a ordem continua viva e volta a aparecer.
    func desmarcarCancelando(_ id: String) {
        trava.withLock {
            cancelando[id] = nil
            transacoesDeCancelamento[id] = nil
        }
    }

    /// O resultado dos cancelamentos na cadeia ainda marcados: o que falhou desmarca (a ordem volta, com os
    /// avisos, que so saem com o cancelamento confirmado); o confirmado tira os avisos.
    private func conferirCancelamentos() async {
        for (id, enviado) in trava.withLock({ transacoesDeCancelamento }) {
            guard let motor = SendEngines.engine(for: enviado.rede) else { continue }
            switch await motor.status(enviado.transacao, chain: enviado.rede) {
            case .confirmed:
                trava.withLock { transacoesDeCancelamento[id] = nil }
                VigiaDeOrdens.esquecer(id)
            case .failed:
                desmarcarCancelando(id)
            case .pending:
                continue
            }
        }
    }

    /// Cancelamento enviado ha menos de 10 minutos. Se a transacao falhar na rede, a ordem volta a
    /// aparecer depois disso: uma ordem viva nunca fica escondida de vez. Chamar com a trava.
    private func cancelandoAgora(_ id: String) -> Bool {
        guard let enviado = cancelando[id] else { return false }
        return Date().timeIntervalSince(enviado) < 600
    }

    /// A ordem da lista lida para uma carteira, com a carteira: a edicao fica com ela, e so pela carteira dela cancela e
    /// cria a nova (revisao da decima terceira passada).
    func daLista(_ id: String) -> (ordem: OpenOrder, carteira: UUID)? {
        trava.withLock {
            guard let carteiraID, let ordem = ordens?.first(where: { $0.id == id }) else { return nil }
            return (ordem, carteiraID)
        }
    }

    /// Tambem a do Enviar, lida so na rede dele: o cancelar de la passa pela mesma revisao.
    func ordem(_ id: String) -> OpenOrder? {
        trava.withLock { ordens?.first { $0.id == id } ?? doEnvio?.ordens.first { $0.id == id } ?? assinadas[id] }
    }

    /// A ordem assinada que a CoW disse ter recusado, ou sem resposta certa: para o cancelamento na
    /// cadeia agora, e guardada nos metadados ate vencer ou a cadeia dizer que terminou, como no iOS
    /// (segunda passada da auditoria de 03/11/2026).
    func lembrarAssinada(_ ordem: OpenOrder, carteira: UUID) {
        trava.withLock { assinadas[ordem.id] = ordem }
        guard let guardada = SignedOrderRecord(ordem, walletID: carteira) else { return }
        Sessao.shared.alterarOuDepois { metadata in
            // A carteira removida enquanto travado nao ganha a ordem de volta (sexta passada, como no iOS).
            guard metadata.wallets.contains(where: { $0.id == carteira }) else { return }
            metadata.signedOrders = SignedOrders.adding(guardada, to: metadata.signedOrders)
        }
    }

    /// A ultima leitura na cadeia das ordens assinadas guardadas: no maximo a cada 30 s, e nao a cada 6 da lista.
    private var assinadasConferidasEm: Date?

    /// Le na cadeia o que as ordens assinadas guardadas ja liquidaram, e tira a vencida e a terminada.
    /// So o que foi conferido aqui muda: uma ordem guardada durante a leitura fica.
    private func conferirAssinadas(_ carteira: UUID, desligadas: Set<String>) async {
        // As de carteira que ja nao existe saem antes de qualquer leitura (inclusive as de antes desta regra).
        if Sessao.shared.metadata.signedOrders?.contains(where: { ordem in !Sessao.shared.metadata.wallets.contains { $0.id == ordem.walletID } }) == true {
            Sessao.shared.alterarOuDepois { metadata in
                let vivas = Set(metadata.wallets.map(\.id))
                metadata.signedOrders?.removeAll { !vivas.contains($0.walletID) }
                if metadata.signedOrders?.isEmpty == true { metadata.signedOrders = nil }
            }
        }
        guard let guardadas = Sessao.shared.metadata.signedOrders, guardadas.contains(where: { $0.walletID == carteira }) else { return }
        let devida = trava.withLock { () -> Bool in
            guard assinadasConferidasEm.map({ Date().timeIntervalSince($0) >= 30 }) ?? true else { return false }
            assinadasConferidasEm = Date()
            return true
        }
        guard devida else { return }
        let ficam = await SignedOrders.refreshed(guardadas, wallet: carteira, existingWallets: Set(Sessao.shared.metadata.wallets.map(\.id)),
                                                 skippingChains: desligadas, state: SignedOrders.onChainState)
        guard ficam != guardadas else { return }
        let conferidas = Set(guardadas.map(\.id))
        Sessao.shared.alterarOuDepois { metadata in
            // As carteiras de agora, e nao as de antes da leitura: uma removida no meio nao volta, como no iOS.
            let vivas = Set(metadata.wallets.map(\.id))
            let todas = ((metadata.signedOrders ?? []).filter { !conferidas.contains($0.id) } + ficam).filter { vivas.contains($0.walletID) }
            metadata.signedOrders = todas.isEmpty ? nil : todas
        }
    }

    // MARK: O que o envio consulta

    /// As ordens abertas que vendem o ativo do envio, lidas so na rede dele, e nao em todas (o
    /// `loadSellingOrders` do iOS): o Enviar mostra quanto esta reservado e deixa cancelar a ordem ou
    /// enviar so o livre.
    private var doEnvio: (carteira: UUID, ordens: [OpenOrder])?

    struct DoEnvio: Encodable {
        /// O que falta vender nelas, em unidades inteiras do ativo (texto decimal). As com cancelamento
        /// enviado contam ate a rede parar de lista-las: ate la elas ainda executam.
        let reservado: String
        let ordens: [Linha]
        let cancelando: [String]
    }

    func lerDoEnvio(_ ativo: Asset) async {
        let metadata = Sessao.shared.metadata
        guard let carteira = metadata.selectedWallet, let rede = ativo.chain, let motor = TradeEngines.engine(for: rede), motor.supportsLimitOrders,
              // A 1inch so na conta que ja a usou nesta rede (pentest de 29/11/2026), como no iOS.
              let conta = carteira.account(rede), let lidas = try? await motor.openOrders(account: conta, includeOneInch: carteira.usesOneInch(on: rede))
        else { return }
        let id = ativo.id.lowercased()
        trava.withLock { doEnvio = (carteira.id, lidas.filter { $0.sellAssetID.lowercased() == id && $0.chain.id == rede.id }) }
    }

    func retratoDoEnvio(_ ativo: Asset) -> DoEnvio? {
        let carteira = Sessao.shared.metadata.selectedWallet
        let podeAssinar = carteira?.isWatchOnly == false
        let id = ativo.id.lowercased()
        return trava.withLock {
            guard let lidas = doEnvio, lidas.carteira == carteira?.id else { return nil }
            let doAtivo = lidas.ordens.filter { $0.sellAssetID.lowercased() == id && $0.chain.id == ativo.chainID }
            guard !doAtivo.isEmpty else { return nil }
            return DoEnvio(
                reservado: doAtivo.reduce(BigUInt()) { $0 + $1.remainingSell }.decimalString,
                ordens: doAtivo.map { linha($0, podeAssinar: podeAssinar) },
                cancelando: doAtivo.map(\.id).filter(cancelandoAgora)
            )
        }
    }

    /// Um jeito so de cancelar, o garantido: a transacao na rede, que invalida a ordem de vez. O
    /// pedido gratis a CoW nao garante (um solver que ja estava executando ainda conclui).
    static func maisSeguro(_ opcoes: [OpenOrder.Cancellation]) -> OpenOrder.Cancellation? {
        opcoes.contains(.onchain) ? .onchain : opcoes.first
    }

    /// O ativo de uma ordem pelo id: o da lista, a moeda adicionada, o que esta no saldo e o que ja
    /// passou por uma troca deste aparelho. Fora disso, nil: sem nome nem casas que poderiam estar
    /// errados.
    static func resolver(_ id: String, listado: Asset?, rede: Chain) -> Asset? {
        if let listado { return listado }
        let metadata = Sessao.shared.metadata
        if let custom = metadata.customTokens.first(where: { $0.id == id }) { return custom }
        if let carteira = metadata.selectedWallet,
           let tido = Saldos.shared.saldo(rede, carteira: carteira.id)?.unlisted?.first(where: { $0.asset.id == id && !$0.isSuspicious }) {
            return tido.asset
        }
        return metadata.tradedAssets?.first { $0.id == id }
    }

    // MARK: Ler

    /// `inicial`: a primeira leitura da visita limpa as terminadas e mostra o erro. As seguintes so
    /// trocam a lista quando a leitura volta; falha no meio mantem a lista que havia.
    func ler(inicial: Bool) async {
        // A epoca dos avisos antes de qualquer leitura, como no iOS (decima primeira passada).
        let epocaDosAvisos = Vigias.epocaAgora
        let metadata = Sessao.shared.metadata
        guard let carteira = metadata.selectedWallet else { return }
        let desligadas = metadata.settings.disabledChainIDs
        let alvos: [(Chain, any TradeEngine, DerivedAccount)] = TradeEngines.chains.compactMap { rede in
            guard !desligadas.contains(rede.id), let motor = TradeEngines.engine(for: rede), motor.supportsLimitOrders,
                  let conta = carteira.account(rede) else { return nil }
            return (rede, motor, conta)
        }
        let antes = trava.withLock { () -> [OpenOrder] in
            if carteiraID != carteira.id {
                carteiraID = carteira.id
                ordens = nil
                terminadas = []
                cancelando = [:]
            }
            if inicial {
                terminadas = []
                falha = nil
            }
            return ordens ?? []
        }
        await conferirCancelamentos()
        // Todas as redes ao mesmo tempo; a que nao responde nao segura as outras. A 1inch so na conta que ja mandou uma ordem a
        // ela nesta rede (pentest de 29/11/2026), como no iOS.
        let resultados = await withTaskGroup(of: (Chain, [OpenOrder]?).self) { grupo in
            for (rede, motor, conta) in alvos {
                let comUmInch = carteira.usesOneInch(on: rede)
                grupo.addTask { (rede, try? await motor.openOrders(account: conta, includeOneInch: comUmInch)) }
            }
            var saida: [(Chain, [OpenOrder]?)] = []
            for await resultado in grupo { saida.append(resultado) }
            return saida
        }
        let responderam = resultados.compactMap { rede, lidas in lidas.map { (rede, $0) } }
        let falharam = resultados.filter { $0.1 == nil }.map(\.0)
        guard !responderam.isEmpty || alvos.isEmpty else {
            trava.withLock {
                if inicial || ordens == nil { falha = Textos.t("Não foi possível ler as ordens agora. Tente de novo.") }
            }
            return
        }
        let posicao = Dictionary(Chain.all.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { primeiro, _ in primeiro })
        var lidas = responderam.flatMap(\.1)
        // Uma rede que nao respondeu agora fica com o que mostrava.
        let idsQueFalharam = Set(falharam.map(\.id))
        lidas += antes.filter { idsQueFalharam.contains($0.chain.id) }
        // As ordens assinadas que a CoW disse ter recusado, ou sem resposta certa: ate vencer ou a cadeia
        // dizer que terminaram, entram como abertas e contam no que esta preso, como no iOS.
        await conferirAssinadas(carteira.id, desligadas: desligadas)
        lidas = SignedOrders.merged(lidas, records: Sessao.shared.metadata.signedOrders, wallet: carteira.id)
        lidas = OpenOrder.newestFirst(lidas)
        // A que saiu da lista (numa rede que respondeu) terminou: le o andamento final. Executada
        // ou vencida fica na lista com o resultado; cancelada sai de vez.
        let atuais = Set(lidas.map(\.id))
        let redesQueResponderam = Set(responderam.map(\.0.id))
        let jaTerminadas = trava.withLock { Set(terminadas.map(\.ordem.id)) }
        var novasTerminadas: [(OpenOrder, OrderProgress)] = []
        for saiu in antes where redesQueResponderam.contains(saiu.chain.id) && !atuais.contains(saiu.id) && !jaTerminadas.contains(saiu.id) {
            guard let motor = TradeEngines.engine(for: saiu.chain), let conta = carteira.account(saiu.chain) else { continue }
            if let andamento = try? await motor.orderProgress(id: saiu.id, account: conta), andamento.isFinal {
                if andamento.state != .cancelled { novasTerminadas.append((saiu, andamento)) }
                VigiaDeOrdens.assentar(saiu.id, executada: andamento.state == .filled, epoca: epocaDosAvisos)
            }
        }
        // Ordem da CoW aberta (criada antes destes avisos, ou em outro aparelho): passa a ser
        // acompanhada para o aviso de vencimento e o de executada. A carteira com passphrase fica de
        // fora: o UID traz o endereco, e o arquivo dos avisos abre com o app travado.
        if !carteira.hasPassphrase {
            for aberta in lidas where !trava.withLock({ cancelandoAgora(aberta.id) }) {
                guard let vence = aberta.expiresAt else { continue }
                VigiaDeOrdens.acompanhar(id: aberta.id, rede: aberta.chain, venceEm: vence, epoca: epocaDosAvisos)
            }
        }
        trava.withLock {
            guard carteiraID == carteira.id else { return }
            ordens = lidas
            falha = nil
            terminadas += novasTerminadas
            semResposta = falharam.sorted { (posicao[$0.id] ?? .max) < (posicao[$1.id] ?? .max) }
            cancelando = cancelando.filter { atuais.contains($0.key) }
            transacoesDeCancelamento = transacoesDeCancelamento.filter { atuais.contains($0.key) }
        }
    }

    // MARK: O retrato

    struct Linha: Encodable {
        let id: String
        let rede: String
        let redeNome: String
        let redeCoingecko: String
        let vende: Troca.Estado.Ativo?
        let titulo: String
        let tituloCurto: String
        let detalhe: String
        let porNoMinimo: String
        let preco: String?
        let precoCurto: String?
        let vence: Double?
        let fracao: Double?
        let recebido: String?
        let falta: String?
        let criada: Double?
        let onde: String
        let podeCancelar: Bool
        let podeEditar: Bool
        let explicacao: String
        /// "Refazer quando vencer" ligado nesta ordem; nil sem prazo ou na rede sem refazer.
        let refazer: Bool?
        /// A ordem assinada que so este aparelho conhece (a CoW disse que recusou, ou nao respondeu):
        /// a tela avisa e so oferece o cancelamento na cadeia.
        let semConfirmacao: Bool
        /// A ordem dupla: com quem ela divide a venda, ou que a irma executou primeiro (so com prova na rede).
        let notaDoLivro: String?
        let perdeuParaIrma: Bool
        /// A da CoW vencida pela irma da 1inch: a folha nao oferece editar, e cancelar e a acao principal (como no iOS).
        let cancelarAgora: Bool
    }

    struct Terminada: Encodable {
        let id: String
        let vende: Troca.Estado.Ativo?
        let titulo: String
        let resultado: String
        let executada: Bool
        let fracao: Double
    }

    struct Retrato: Encodable {
        let carregando: Bool
        let falha: String?
        let ordens: [Linha]
        let terminadas: [Terminada]
        let semResposta: String?
        let podeAssinar: Bool
        /// "Renovar todas" (como no iOS): as ordens que ele refaz e se pergunta onde (CoW, 1inch ou as duas).
        let renovaveis: [String]
        let renovarComLivro: Bool
    }

    /// As da EVM que tem cancelamento na rede, sem a vencida pela irma; o par duplo conta pela da CoW (cancelar a
    /// da CoW na rede derruba a da 1inch pela condicao da propria rede).
    static func renovaveis(_ ordens: [OpenOrder]) -> [OpenOrder] {
        let daCoW = Set(ordens.filter { $0.venue == .cow }.map(\.id))
        return ordens.filter { ordem in
            guard ordem.chain.family == .evm, !ordem.lostToSibling, ordem.sources > 0, ordem.cancellations.contains(.onchain) else { return false }
            if ordem.venue == .oneInch, let irma = ordem.siblingID, daCoW.contains(irma) { return false }
            return true
        }
    }

    func retrato() -> Retrato {
        let carteira = Sessao.shared.metadata.selectedWallet
        let podeAssinar = carteira?.isWatchOnly == false
        return trava.withLock {
            guard carteiraID == carteira?.id else {
                return Retrato(carregando: true, falha: nil, ordens: [], terminadas: [], semResposta: nil, podeAssinar: podeAssinar,
                               renovaveis: [], renovarComLivro: false)
            }
            let mostradas = (ordens ?? []).filter { !cancelandoAgora($0.id) }
            return Retrato(
                carregando: ordens == nil && falha == nil, falha: falha,
                ordens: mostradas.map { linha($0, podeAssinar: podeAssinar) },
                terminadas: terminadas.map { terminada($0.ordem, $0.andamento) },
                semResposta: semResposta.isEmpty ? nil
                    : preencher(Textos.t("Sem resposta agora: %@. A lista tenta de novo sozinha."), semResposta.map(\.name).joined(separator: ", ")),
                podeAssinar: podeAssinar,
                renovaveis: podeAssinar ? Self.renovaveis(mostradas).map(\.id) : [],
                renovarComLivro: Self.renovaveis(mostradas).contains { OneInchProtocol.supports($0.chain) }
            )
        }
    }

    /// Ativo fora da lista (ordem criada fora da carteira) nao ganha nome nem casas da rede:
    /// aparece como tal, sem numero que poderia estar errado.
    static func quantia(_ valor: BigUInt, _ ativo: Asset?) -> String {
        guard let ativo else { return Textos.t("um token fora da lista") }
        return Fmt.cripto(valor, casas: ativo.decimals, simbolo: ativo.symbol)
    }

    /// O preco limite: quanto do comprado por uma unidade do vendido, pelo minimo gravado na ordem.
    /// A linha da lista ("Preço: 1 XRP = 1,32 RLUSD") e so o preco, para o detalhe.
    /// Na compra (pagando com stablecoin ou BNB), no sentido do campo: quanto do pago por uma unidade do comprado, o
    /// mesmo numero que o dono digitou (`LimitPriceSide`), como no iOS.
    static func preco(_ ordem: OpenOrder, vende: Asset?, compra: Asset?) -> (linha: String, curto: String)? {
        guard let vende, let compra, !ordem.remainingSell.isZero else { return nil }
        if LimitPriceSide.of(sell: vende, buy: compra) == .buy {
            guard let texto = LimitPriceSide.buyPriceText(amountIn: ordem.remainingSell, minimumOut: ordem.minimumBuy, sellDecimals: vende.decimals,
                                                          buyDecimals: compra.decimals, separator: NumberStyle.current.decimal) else { return nil }
            let numero = Troca.zerosCompactos(texto) ?? texto
            return (preencher(Textos.t("Preço: 1 %@ = %@ %@"), compra.symbol, numero, vende.symbol), "1 \(compra.symbol) = \(numero) \(vende.symbol)")
        }
        let vendido = Saldos.decimal(ordem.remainingSell, casas: vende.decimals)
        let comprado = Saldos.decimal(ordem.minimumBuy, casas: compra.decimals)
        guard vendido > 0, comprado > 0 else { return nil }
        let texto = Troca.textoDoPreco(comprado / vendido)
        let numero = Troca.zerosCompactos(texto) ?? texto
        return (preencher(Textos.t("Preço: 1 %@ = %@ %@"), vende.symbol, numero, compra.symbol), "1 \(vende.symbol) = \(numero) \(compra.symbol)")
    }

    /// Como no iOS (`OpenOrdersSection.venueNote`).
    static func notaDoLivro(_ ordem: OpenOrder) -> String? {
        if ordem.lostToSibling {
            // A da CoW continua assinada e valendo ate o prazo (pentest de 29/11/2026), como no iOS.
            return Textos.t("A 1inch executou primeiro. Esta ordem continua assinada: se este token voltar para a carteira, ela ainda pode vender. Cancele agora.")
        }
        guard ordem.siblingID != nil else { return nil }
        if ordem.dualOverBalance {
            return Textos.t("O saldo deste token subiu. Com as duas abertas, as duas podem executar: cancele uma delas.")
        }
        return ordem.venue == .oneInch ? Textos.t("Também na CoW. A primeira que executar leva.") : Textos.t("Também na 1inch. A primeira que executar leva.")
    }

    /// Onde a ordem esta: o livro da CoW nas redes EVM, o livro do proprio ledger nas outras.
    static func onde(_ rede: Chain) -> String {
        switch rede.family {
        case .evm: return "CoW Protocol"
        case .xrpl: return Textos.t("Livro de ofertas do XRP Ledger")
        case .stellar: return Textos.t("Livro de ofertas da Stellar")
        default: return rede.name
        }
    }

    static func explicacao(_ via: OpenOrder.Cancellation?) -> String {
        switch via {
        case .onchain?: return Textos.t("A carteira envia uma transação que invalida a ordem de vez, com a taxa da rede. Depois que ela confirmar, a ordem não executa mais, e o que não foi vendido continua na sua carteira.")
        case .offchain?: return Textos.t("A carteira pede à CoW para parar de oferecer a ordem. O que não foi vendido continua na sua carteira.")
        case nil: return Textos.t("Esta ordem não pode ser cancelada pela carteira.")
        }
    }

    /// Chamar com a trava (so le o que nao muda).
    private func linha(_ ordem: OpenOrder, podeAssinar: Bool) -> Linha {
        let vende = Self.resolver(ordem.sellAssetID, listado: ordem.sell, rede: ordem.chain)
        let compra = Self.resolver(ordem.buyAssetID, listado: ordem.buy, rede: ordem.chain)
        let total = Self.quantia(ordem.totalSell ?? ordem.remainingSell, vende)
        let porNoMinimo = preencher(Textos.t("por no mínimo %@"), Self.quantia(ordem.minimumBuy, compra))
        let recebido = ordem.receivedBuy.flatMap { $0.isZero ? nil : Self.quantia($0, compra) }
        let falta = Self.quantia(ordem.remainingSell, vende)
        let via = Self.maisSeguro(ordem.cancellations)
        let precos = Self.preco(ordem, vende: vende, compra: compra)
        return Linha(
            id: ordem.id, rede: ordem.chain.id, redeNome: ordem.chain.name, redeCoingecko: ordem.chain.coingeckoID,
            vende: vende.map(Troca.dto), titulo: preencher(Textos.t("Vende %@ na %@"), total, ordem.chain.name),
            tituloCurto: preencher(Textos.t("Vende %@"), total),
            detalhe: recebido.map { preencher(Textos.t("Recebido %@, falta vender %@"), $0, falta) } ?? porNoMinimo,
            porNoMinimo: porNoMinimo, preco: precos?.linha, precoCurto: precos?.curto,
            vence: ordem.expiresAt.map { $0.timeIntervalSince1970 * 1000 }, fracao: ordem.filledFraction,
            recebido: recebido, falta: recebido == nil ? nil : falta, criada: ordem.createdAt.map { $0.timeIntervalSince1970 * 1000 },
            // Cancelar nao depende de saber o nome dos ativos, como no iOS: a ordem guardada de um token fora
            // da lista nunca fica sem o unico cancelamento garantido (terceira passada de 03/11/2026). Editar sim.
            onde: ordem.venue == .oneInch ? "1inch" : Self.onde(ordem.chain), podeCancelar: podeAssinar && via != nil,
            podeEditar: podeAssinar && via != nil && vende != nil && compra != nil && ordem.sources > 0 && ordem.venue == .cow && ordem.siblingID == nil
                && !ordem.lostToSibling,
            explicacao: Self.explicacao(via),
            refazer: ordem.expiresAt != nil && Renovacoes.suporta(ordem.chain) ? Renovacoes.renova(ordem.id) : nil,
            semConfirmacao: ordem.sources == 0,
            notaDoLivro: Self.notaDoLivro(ordem), perdeuParaIrma: ordem.lostToSibling || ordem.dualOverBalance,
            cancelarAgora: ordem.lostToSibling
        )
    }

    private func terminada(_ ordem: OpenOrder, _ andamento: OrderProgress) -> Terminada {
        let vende = Self.resolver(ordem.sellAssetID, listado: ordem.sell, rede: ordem.chain)
        let compra = Self.resolver(ordem.buyAssetID, listado: ordem.buy, rede: ordem.chain)
        let percentual = Self.percentual(andamento.fraction)
        let resultado: String
        switch andamento.state {
        case .filled: resultado = preencher(Textos.t("Executada. Recebido %@"), Self.quantia(andamento.receivedBuy, compra))
        case .expired: resultado = andamento.fraction > 0 ? preencher(Textos.t("Venceu com %@ preenchido"), percentual) : Textos.t("Venceu sem preencher")
        case .cancelled: resultado = andamento.fraction > 0 ? preencher(Textos.t("Cancelada com %@ preenchido"), percentual) : Textos.t("Cancelada")
        case .open: resultado = ""
        }
        return Terminada(id: ordem.id, vende: vende.map(Troca.dto), titulo: preencher(Textos.t("Vende %@"), Self.quantia(andamento.totalSell, vende)),
                         resultado: resultado, executada: andamento.state == .filled, fracao: andamento.fraction)
    }

    /// "37%": para baixo, nunca 0% com algo preenchido nem 100% sem estar inteira.
    static func percentual(_ fracao: Double) -> String {
        guard fracao > 0 else { return "0%" }
        guard fracao < 1 else { return "100%" }
        let inteiro = Int((fracao * 100).rounded(.down))
        return inteiro == 0 ? "<1%" : "\(min(inteiro, 99))%"
    }
}
