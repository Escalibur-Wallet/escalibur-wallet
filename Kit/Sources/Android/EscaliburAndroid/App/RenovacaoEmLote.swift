import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import Foundation

// "Renovar todas" em lote na carteira quente (pedido do dono, 14/12/2026), o `RenewAllFlow` do iOS. Uma confirmacao para
// cancelar (por rede: todas as da CoW numa assinatura fora da cadeia, todas as da 1inch numa transacao), a espera das provas, e
// uma confirmacao para criar (ate 20 ordens novas por confirmacao). Quem decide a ordem das coisas e o condutor do Kit
// (`RenewBatchDriver`): este arquivo so liga o condutor ao que o Android tem (a gravacao atomica, a porta da passphrase, a fila
// de nonces, as gemeas, os vigias) e traduz cada resultado no retrato que a tela (RenovarTodas.kt) mostra.
//
// Nada e assinado sem o dono: a credencial chega com o toque no botao, vale para UM plano (o que a tela mostrava) e sai zerada
// depois de usada ou nao. O app morto em qualquer passo retoma pelos registros gravados (`limitRenewals`): a conferencia das
// trocas (`Renovacoes.atualizarTrocas`) pergunta de novo, e a tela do lote abre em "retomar".

/// O texto de cada aviso do plano (`Envio.textoDoAviso`), pelo nome de fora: dentro da classe, `Envio` e o retrato do envio.
private typealias AvisoDoPlano = Envio

final class RenovacaoEmLote: @unchecked Sendable {
    enum Inicio {
        case novo(livros: LimitOrderVenue)
        /// A retomada: as trocas prontas (as antigas, pelo id) abertas pela pergunta "Criar as N ordens novas agora?".
        case retomar([String])
    }

    // MARK: O retrato

    struct Linha: Encodable, Equatable { let id: String; let titulo: String; let detalhe: String }

    struct RedeDoCancelamento: Encodable {
        let id: String
        let nome: String
        let cancelarCoW: Int
        let cancelarUmInch: Int
        /// A taxa maxima das transacoes da 1inch, ja formatada; nil sem 1inch.
        let taxaUmInch: String?
        let criarCoW: Int
        let criarUmInch: Int
        let criarNasDuas: Int
        let gemeas: Int
        let trintaDias: Int
        let naoMudam: Int
    }

    struct Cancelamento: Encodable {
        let rede: RedeDoCancelamento
        let deFora: [Linha]
        /// O plano que a tela mostra: a confirmacao so assina este (`SigningPlan.id`).
        let plano: String
    }

    struct RedeDaEspera: Encodable { let id: String; let nome: String; let provadas: Int; let esperando: Int; let sairam: Int }

    struct Espera: Encodable {
        let minutos: Int
        let rede: RedeDaEspera
        let avisos: [String]
        let cowAbertas: Int
    }

    struct OrdemNova: Encodable {
        let id: String
        let vende: String
        let minimo: String
        let preco: String
        let livros: String
        let prazo: String
        let abaixo: Bool
        /// Pentest de 15/12/2026, A4 (como no iOS): os avisos do plano desta ordem (`shownInReview`), como na revisao de uma ordem.
        let avisos: [String]
    }

    struct Criacao: Encodable {
        let rede: String
        let ordens: [OrdemNova]
        let deFora: [Linha]
        /// A marca de preco abaixo de 98% (uma so, listando as ordens); nil sem nenhuma.
        let aceitePreco: String?
        /// As antigas (ids minusculos) das ordens que pedem a marca de preco: a confirmacao devolve estes ids marcados.
        let abaixo: [String]
        /// A marca "as duas podem executar" (a linha que vai aos dois livros); nil sem nenhuma.
        let aceiteDuas: String?
        let mais: Int
        let plano: String
    }

    struct Envio: Encodable { let feitas: Int; let total: Int; let linhas: [Linha] }

    struct Resumo: Encodable { let criadas: [Linha]; let recusadas: [Linha]; let naoEnviadas: [Linha]; let podeTentarDeNovo: Bool }

    struct Retrato: Encodable {
        /// Esta tela do lote: o "fechar" de uma tela que ja saiu nunca fecha a de agora.
        let id: String
        /// "montando", "cancelar", "esperando", "criar", "enviando", "resumo" ou "falhou".
        let etapa: String
        let titulo: String
        let ocupado: Bool
        let nota: String?
        /// O texto de "montando" e de "falhou".
        let texto: String?
        let cancelamento: Cancelamento?
        let espera: Espera?
        let criacao: Criacao?
        let envio: Envio?
        let resumo: Resumo?
        let pedePassphrase: Bool
        let nomeDaCarteira: String
        let semConferencia: Bool
    }

    enum Tela {
        case montando(String)
        case cancelar(Cancelamento)
        case esperando(Espera)
        case criar(Criacao)
        case enviando(Envio)
        case resumo(Resumo)
        case falhou(String)
    }

    // MARK: Estado

    let inicio: Inicio
    let carteiraID: UUID
    let id = UUID()
    /// O retrato, a nota e o andamento do envio: lidos a qualquer hora (a tela pergunta, o envio avisa).
    private let travaDoRetrato = NSLock()
    private var tela: Tela = .montando(Textos.t("Montando o lote…"))
    private var nota: String?
    private var ocupado = false
    private var linhasDoEnvio: [Linha] = []
    /// Um passo por vez (o toque repetido nao assina duas vezes). O resto do estado so muda dentro de um passo.
    private let travaDoPasso = NSLock()
    private var fechado = false
    /// Pentest de 15/12/2026, M2: o numero que a tela do Kotlin deu ao abrir (o fechar da tela que saiu ainda montando, sem o
    /// id do lote, acha o lote por ele), e o ultimo contato dela (a tela pergunta o retrato de 30 em 30 s).
    private var tela_: String = ""
    private var ultimoContato = Date()

    private var driver: RenewBatchDriver?
    private var plano: RenewBatchPlan?
    /// As redes em ordem; `indice` e a da vez.
    private var redes: [String] = []
    private var indice = 0
    /// Por rede: as antigas deste lote (os registros) e as ordens novas sem antiga.
    private var antigas: [String: [String]] = [:]
    private var extras: [String: [RenewCreate]] = [:]
    private var cancelamentoPendente: RenewCancelPrep?
    private var cancelamentoFeito = Set<String>()
    private var criacaoPendente: RenewCreatePrep?
    /// Da montagem de `criacaoPendente`: as que ficaram de fora pelo preco e as antigas (ids minusculos) que pedem a marca de
    /// "criar mesmo abaixo do preco". Guardadas junto (como no iOS): a confirmacao recusada ou cancelada mostra a mesma revisao,
    /// com a mesma marca exigida.
    private var excluidasPendentes: [Linha] = []
    private var aceitesPendentes: Set<String> = []
    private var sairam: [String: String] = [:]
    private var criadas: [Linha] = []
    private var recusadas: [Linha] = []
    private var naoEnviadas: [Linha] = []
    private var tomadas = Set<String>()
    /// Pentest de 15/12/2026, A13c (como o `mine` do iOS): as antigas que ESTA rodada tomou e ainda cuida. O "Tentar de novo" so
    /// pega registros daqui; as outras trocas pendentes da carteira ficam com a pergunta de sempre.
    private var minhas = Set<String>()
    private let confirmacao = Confirmacao()

    private init(inicio: Inicio, carteira: UUID) {
        self.inicio = inicio
        self.carteiraID = carteira
    }

    private var redeDaVez: String? { redes.indices.contains(indice) ? redes[indice] : nil }

    private static let trava = NSLock()
    nonisolated(unsafe) private static var atual: RenovacaoEmLote?

    // MARK: Retrato

    func retrato() -> Retrato {
        let carteira = Sessao.shared.metadata.wallets.first { $0.id == carteiraID }
        return travaDoRetrato.withLock {
            var etapa = "montando", titulo = Textos.t("Renovar todas")
            var texto: String?
            var cancelamento: Cancelamento?, espera: Espera?, criacao: Criacao?, envio: Envio?, resumo: Resumo?
            switch tela {
            case .montando(let t): texto = t
            case .falhou(let t): etapa = "falhou"; texto = t
            case .cancelar(let c): etapa = "cancelar"; titulo = Textos.t("Cancelar as ordens antigas"); cancelamento = c
            case .esperando(let e): etapa = "esperando"; titulo = Textos.t("Aguardando a rede"); espera = e
            case .criar(let c): etapa = "criar"; titulo = Textos.t("Criar as ordens novas"); criacao = c
            case .enviando(let e): etapa = "enviando"; titulo = Textos.t("Criando as ordens"); envio = e
            case .resumo(let r): etapa = "resumo"; titulo = Textos.t("Resumo"); resumo = r
            }
            return Retrato(id: id.uuidString, etapa: etapa, titulo: titulo, ocupado: ocupado, nota: nota, texto: texto, cancelamento: cancelamento,
                           espera: espera, criacao: criacao, envio: envio, resumo: resumo,
                           pedePassphrase: PortaDaPassphrase.precisa(carteira), nomeDaCarteira: carteira?.name ?? "",
                           semConferencia: PortaDaPassphrase.semConferencia(carteira))
        }
    }

    private func emitir() {
        guard let json = try? Nucleo.json(retrato()) else { return }
        Eventos.emitir("renovarTodas", json)
    }

    // MARK: Inicio

    /// A carteira quente escolhida, destravada, que assina. A de outra carteira nunca entra no lote desta.
    private func carteiraValida() -> WalletMeta? {
        let metadata = Sessao.shared.metadata
        guard Sessao.shared.fase == .unlocked, metadata.selectedWalletID == carteiraID,
              let carteira = metadata.wallets.first(where: { $0.id == carteiraID }), !carteira.isWatchOnly else { return nil }
        return carteira
    }

    private static func ativo(_ id: String, rede: Chain) -> Asset? {
        if Asset.native(rede).id == id { return .native(rede) }
        return Ordens.resolver(id, listado: TokenRegistry.tokens.first { $0.id == id }, rede: rede)
    }

    private func comecar() async -> Tela {
        guard let carteira = carteiraValida() else {
            return .falhou(Textos.t("Nenhuma ordem pôde entrar no lote. As ordens continuam como estavam."))
        }
        switch inicio {
        case .novo(let livros):
            // As linhas que a lista mostra como renovaveis (sem as que estao sendo canceladas), lidas da ultima leitura.
            let mostradas = Set(Ordens.shared.retrato().renovaveis.map { $0.ordem.lowercased() })
            let linhas = Ordens.renovaveis(Ordens.shared.abertas()).filter { mostradas.contains($0.lead.id.lowercased()) }
            var contas: [String: DerivedAccount] = [:]
            var suporte: [String: LimitOrderPairSupport] = [:]
            var perguntados: [String: LimitOrderPairSupport?] = [:]
            for linha in linhas {
                let ordem = linha.lead
                guard let conta = carteira.account(ordem.chain) else { continue }
                contas[ordem.chain.id] = conta
                // A CoW respondeu se negocia o par? Sem resposta, a linha fica de fora (a antiga nao e cancelada). So onde o
                // planejador pergunta (como no iOS).
                guard livros != .oneInch || linha.orders.contains(where: { $0.venue == .oneInch }),
                      let motor = TradeEngines.engine(for: ordem.chain), let venda = ordem.sell, let compra = ordem.buy else { continue }
                let chave = "\(ordem.chain.id)|\(venda.id)|\(compra.id)"
                if let lida = perguntados[chave] {
                    if let lida { suporte[linha.id] = lida }
                    continue
                }
                let resposta = await motor.limitOrderSupportIfAnswered(sell: venda, buy: compra)
                perguntados[chave] = .some(resposta)
                if let resposta { suporte[linha.id] = resposta }
            }
            // O planejador usa os ativos da lista (`OpenOrder.sell`): o token fora da lista fica de fora do lote, com o motivo.
            // "Refazer quando vencer" ligado em alguma ordem da linha: a nova herda, como no "Renovar" de uma so (14/12/2026, como
            // no iOS).
            let renovando = Set(linhas.flatMap(\.orders).map(\.id).filter(Renovacoes.renova).map { $0.lowercased() })
            // Pentest de 15/12/2026, A2b (como no iOS): as trocas ja pendentes desta carteira ficam fora do lote. F6: e as de outra
            // carteira com a mesma conta na rede (a mesma semente importada duas vezes): a gravacao do lote as recusa.
            let carteiras = Sessao.shared.metadata.wallets
            let pendentes = LimitReplacements.pendingSameAccount(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteira.id) { outra, redeID in
                guard let rede = Chain.all.first(where: { $0.id == redeID }), let minha = carteira.account(rede),
                      let dela = carteiras.first(where: { $0.id == outra })?.account(rede) else { return false }
                return minha.address.lowercased() == dela.address.lowercased()
            }
            let plano = RenewBatchPlanner.plan(rows: linhas, books: livros, walletID: carteira.id, cold: false, accounts: contas,
                                               pairSupport: suporte, renewing: renovando, pending: pendentes)
            self.plano = plano
            redes = plano.networks.map(\.chain.id)
            for rede in plano.networks {
                antigas[rede.chain.id] = rede.records.compactMap(\.replacement?.oldOrderID)
                extras[rede.chain.id] = rede.creates.filter { $0.replacesCoW == nil && $0.replacesOneInch == nil }
            }
        case .retomar(let ids):
            let pedidas = Set(ids.map { $0.lowercased() })
            let registros = LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteira.id)
                .filter { pedidas.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
            for registro in registros { antigas[registro.chainID, default: []].append(registro.replacement?.oldOrderID ?? "") }
            redes = Array(antigas.keys).sorted()
        }
        // Pentest de 15/12/2026, M1 (como no iOS): as gemeas sem antiga tomam a ordem que fica (o alvo) e a da linha: o Editar,
        // o Renovar, o Cancelar e a gemea de uma ordem so ficam fora delas enquanto o lote vive.
        tomar(antigas.values.flatMap { $0 } + extras.values.flatMap { $0 }.flatMap(Self.seguradas))
        driver = montarCondutor(carteira)
        guard !redes.isEmpty else {
            return .falhou(Textos.t("Nenhuma ordem pôde entrar no lote. As ordens continuam como estavam."))
        }
        return await proximoPasso()
    }

    /// A fase seguinte da rede da vez (ou a rede seguinte).
    private func proximoPasso() async -> Tela {
        while let rede = redeDaVez {
            if case .novo = inicio, let plano = plano?.networks.first(where: { $0.chain.id == rede }), cancelamentoPendente == nil,
               !cancelamentoFeito.contains(rede) {
                do {
                    if let preparo = try await driver?.prepareCancel(plano) {
                        cancelamentoPendente = preparo
                        return .cancelar(revisaoDoCancelamento(preparo))
                    }
                    cancelamentoFeito.insert(rede)
                } catch {
                    return .falhou(Self.texto(error))
                }
            }
            if !(antigas[rede] ?? []).isEmpty || !(extras[rede] ?? []).isEmpty { return await conferir() }
            indice += 1
        }
        return .resumo(resumo())
    }

    // MARK: Cancelar

    private func confirmarCancelamento(_ credencial: Credencial, digitada: SecureBytes?, folga: Int?, mostrado: String) async -> (Tela, Error?) {
        guard let preparo = cancelamentoPendente, let driver, let rede = redeDaVez else {
            credencial.zerar()
            digitada?.wipe()
            return (.resumo(resumo()), nil)
        }
        // O dono confirmou o que a tela mostrava; outro plano (montado de novo no meio), nada e assinado.
        guard preparo.combined.id.uuidString == mostrado else {
            credencial.zerar()
            digitada?.wipe()
            return (.cancelar(revisaoDoCancelamento(preparo)), nil)
        }
        confirmacao.entregar(credencial, digitada: digitada, folga: folga, plano: preparo.combined.id)
        let resultado = await driver.executeCancel(preparo)
        let erro = confirmacao.encerrar()
        switch resultado {
        case .expired:
            cancelamentoPendente = nil
            // A segunda tentativa so da CoW (os registros ja gravados) monta de novo so ela, com os mesmos UIDs: montar o lote
            // inteiro aqui cancelaria de novo as da 1inch ja canceladas e gravaria os registros por cima dos de agora.
            let novo: RenewCancelPrep?
            if preparo.savesRecords, let plano = plano?.networks.first(where: { $0.chain.id == rede }) {
                novo = try? await driver.prepareCancel(plano)
            } else if !preparo.savesRecords {
                let uids = preparo.parts.filter { $0.venue == .cow }.flatMap(\.orders).map { $0.id.lowercased() }
                novo = try? await driver.prepareCoWCancel(chainID: rede, uids: uids)
            } else {
                novo = nil
            }
            if let novo {
                cancelamentoPendente = novo
                travaDoRetrato.withLock { nota = Textos.t("Os dados da rede venceram. Confira de novo.") }
                return (.cancelar(revisaoDoCancelamento(novo)), nil)
            }
            // Na segunda tentativa, nada a montar de novo (a marca ja saiu): a espera decide.
            if !preparo.savesRecords { return (await conferir(), nil) }
            return (.falhou(Textos.t("Não foi possível montar agora. Tente de novo.")), nil)
        case .notSigned(let texto):
            // Nada saiu e nada foi gravado: a mesma revisao. O erro da credencial (PIN errado, biometria cancelada, passphrase)
            // volta a tela, que pede de novo.
            travaDoRetrato.withLock { nota = erro == nil ? texto : nil }
            return (.cancelar(revisaoDoCancelamento(preparo)), erro)
        case .notSaved(let texto):
            return (.falhou(texto), nil)
        case .sent(let relatorio):
            cancelamentoPendente = nil
            cancelamentoFeito.insert(rede)
            for (antiga, motivo) in relatorio.dropped {
                sairam[antiga] = motivo
                antigas[rede]?.removeAll { $0.lowercased() == antiga }
            }
            converter(relatorio.converted, rede: rede)
            // Pentest de 15/12/2026, N4: a retirada que nao gravou: a conferencia das trocas tenta de novo (agora, ou no proximo
            // destravar), pela prova e pela marca de nunca transmitido.
            if !relatorio.dropPending.isEmpty { Renovacoes.repetirRetiradas(relatorio.dropPending) }
            // Os UIDs da CoW que nao sairam (`cowNotSent`) voltam pela espera: a API mostrando a antiga aberta, `cowStillOpen`
            // (e o do par so com a 1inch dele confirmada, correcao A de 14/12/2026). Contar os dois mostrava o mesmo UID duas vezes.
            let tela = await conferir()
            if !relatorio.converted.isEmpty { travaDoRetrato.withLock { nota = RenewBatchDriver.keptCoW } }
            // N3: o app travou depois da assinatura; o resto nao saiu (os avisos de cada linha dizem).
            if relatorio.locked { travaDoRetrato.withLock { nota = Self.notaDaTrava } }
            return (tela, nil)
        }
    }

    /// "Cancelar na CoW de novo": os UIDs que nao sairam, ou que a CoW ainda mostra abertos, numa assinatura nova.
    private func cancelarNaCoWDeNovo() async -> Tela {
        guard let driver, let rede = redeDaVez else { return .resumo(resumo()) }
        let estado = await driver.poll(chainID: rede, oldOrderIDs: antigas[rede])
        anotarSaidas(estado, rede: rede)
        do {
            guard let preparo = try await driver.prepareCoWCancel(chainID: rede, uids: estado.cowStillOpen) else { return await conferir() }
            cancelamentoPendente = preparo
            // O par cuja 1inch ainda nao confirmou fica de fora desta confirmacao, com o motivo (correcao A).
            if let motivo = preparo.refused.values.first { travaDoRetrato.withLock { nota = motivo } }
            return .cancelar(revisaoDoCancelamento(preparo))
        } catch {
            let tela = await conferir()
            travaDoRetrato.withLock { nota = Self.texto(error) }
            return tela
        }
    }

    // MARK: Espera

    private func anotarSaidas(_ estado: RenewWaitStatus, rede: String) {
        for (antiga, aviso) in estado.gone {
            sairam[antiga.lowercased()] = aviso
            antigas[rede]?.removeAll { $0.lowercased() == antiga.lowercased() }
        }
        converter(estado.converted, rede: rede)
    }

    /// Correcao C (14/12/2026): o par que virou "a CoW fica, a 1inch e refeita como gemea dela": a antiga desta troca passa a
    /// ser a da 1inch (o hash). O lote segue com ela, e solta a da CoW so ao fechar (como as outras tomadas).
    private func converter(_ convertidas: [String: String], rede: String) {
        for (uid, hash) in convertidas {
            antigas[rede] = (antigas[rede] ?? []).map { $0.lowercased() == uid.lowercased() ? hash : $0 }
            tomar([hash])
        }
    }

    /// Uma passada da espera (a tela chama de 15 em 15 s enquanto esta nela).
    private func conferir() async -> Tela {
        guard let driver, let rede = redeDaVez else { return .resumo(resumo()) }
        let ids = antigas[rede] ?? []
        let estado = ids.isEmpty ? RenewWaitStatus() : await driver.poll(chainID: rede, oldOrderIDs: ids)
        anotarSaidas(estado, rede: rede)
        if !estado.dropPending.isEmpty { Renovacoes.repetirRetiradas(estado.dropPending) }
        // Ainda esperando alguma: a espera continua (as prontas esperam junto, para uma confirmacao so).
        if !estado.waiting.isEmpty {
            let cadeia = Chain.all.first { $0.id == rede }
            let minutos = (cadeia.map { OneInchFinality.waitMinutes($0).high } ?? 20) + 5
            return .esperando(Espera(
                minutos: minutos,
                rede: RedeDaEspera(id: rede, nome: cadeia?.name ?? rede, provadas: estado.ready.count, esperando: estado.waiting.count,
                                   sairam: estado.gone.count),
                avisos: Array(estado.gone.values) + (estado.converted.isEmpty ? [] : [RenewBatchDriver.keptCoW]),
                cowAbertas: estado.cowStillOpen.count))
        }
        return await prepararCriacao(prontas: estado.ready)
    }

    // MARK: Criar

    private func prepararCriacao(prontas: [String]) async -> Tela {
        guard let driver, let rede = redeDaVez else { return .resumo(resumo()) }
        // O preco de agora (M3, o mesmo degrau da retomada de uma ordem): abaixo de metade, fica de fora; abaixo de 98%, ou sem
        // preco para comparar, a marca explicita, pelo id da antiga (duas ordens podem ter o mesmo texto).
        var liberadas: [String] = []
        var deFora: [Linha] = []
        var aceites = Set<String>()
        let registros = (Sessao.shared.metadata.limitRenewals ?? []).filter { $0.walletID == carteiraID }
        for antiga in prontas {
            guard let registro = registros.first(where: { $0.replacement?.oldOrderID.lowercased() == antiga.lowercased() }) else { continue }
            let conferencia = Renovacoes.conferenciaDaTroca(registro)
            if let conferencia, conferencia.0.blocks {
                deFora.append(Linha(id: antiga, titulo: rotulo(registro), detalhe: conferencia.1))
                continue
            }
            // Sem conferencia (o ativo que nao resolveu agora): a marca tambem, como o "Sem preco" da retomada de uma ordem.
            if conferencia?.0.needsConsent ?? true { aceites.insert(antiga.lowercased()) }
            liberadas.append(antiga)
        }
        // Pentest de 15/12/2026, A4 (como no iOS): as gemeas sem antiga cancelada passam pelo mesmo degrau de preco, pelo id da
        // linha.
        var extrasLiberadas: [RenewCreate] = []
        for nova in extras[rede] ?? [] {
            let conferencia = Self.conferencia(nova)
            if conferencia.0.blocks {
                deFora.append(Linha(id: nova.rowID, titulo: rotulo(nova), detalhe: conferencia.1))
                continue
            }
            if conferencia.0.needsConsent { aceites.insert(nova.rowID.lowercased()) }
            extrasLiberadas.append(nova)
        }
        do {
            let preparo = try await driver.prepareCreates(chainID: rede, oldOrderIDs: liberadas, extras: extrasLiberadas)
            criacaoPendente = preparo
            excluidasPendentes = deFora
            aceitesPendentes = aceites
            extras[rede] = preparo.remainingExtras
            if preparo.combined == nil {
                for recusa in preparo.excluded + preparo.plans.refused {
                    recusadas.append(Linha(id: recusa.create.rowID, titulo: rotulo(recusa.create), detalhe: recusa.reason))
                }
                recusadas += deFora
                criacaoPendente = nil
                antigas[rede] = preparo.remaining
                if preparo.remaining.isEmpty && preparo.remainingExtras.isEmpty { indice += 1 }
                return await proximoPasso()
            }
            return .criar(revisaoDasNovas(preparo, deFora: deFora, aceites: aceites))
        } catch {
            return .falhou(Self.texto(error))
        }
    }

    private func confirmarCriacao(_ credencial: Credencial, digitada: SecureBytes?, folga: Int?, mostrado: String,
                                  aceitos: Set<String>, duas: Bool) async -> (Tela, Error?) {
        guard let preparo = criacaoPendente, let combinado = preparo.combined, let driver, let rede = redeDaVez else {
            credencial.zerar()
            digitada?.wipe()
            return (.resumo(resumo()), nil)
        }
        let revisao = revisaoDasNovas(preparo, deFora: excluidasPendentes, aceites: aceitesPendentes)
        // O plano que a tela mostrava, e as marcas que ela pede: sem elas, nada e assinado.
        let exigidos = Set(preparo.plans.planned.map { $0.create.rowID.lowercased() }).intersection(aceitesPendentes)
        guard combinado.id.uuidString == mostrado, exigidos.isSubset(of: aceitos), revisao.aceiteDuas == nil || duas else {
            credencial.zerar()
            digitada?.wipe()
            if combinado.id.uuidString != mostrado {
                travaDoRetrato.withLock { nota = Textos.t("Os dados da rede venceram. Confira de novo.") }
            } else {
                travaDoRetrato.withLock { nota = revisao.aceitePreco ?? revisao.aceiteDuas }
            }
            return (.criar(revisao), nil)
        }
        linhasDoEnvio = preparo.plans.planned.map { Linha(id: $0.create.rowID, titulo: rotulo($0.create), detalhe: Textos.t("Na fila")) }
        confirmacao.entregar(credencial, digitada: digitada, folga: folga, plano: combinado.id)
        let resultado = await driver.executeCreates(preparo)
        let erro = confirmacao.encerrar()
        switch resultado {
        case .expired:
            // As sem antiga deste bloco voltam para a montagem nova (nada delas saiu; correcao H, `extrasToRetry`).
            extras[rede] = RenewBatchDriver.extrasToRetry(preparo, after: resultado)
            criacaoPendente = nil
            let tela = await prepararCriacao(prontas: preparo.plans.planned.compactMap { $0.create.replacesCoW ?? $0.create.replacesOneInch }
                                             + preparo.remaining)
            travaDoRetrato.withLock { nota = Textos.t("Os dados da rede venceram. Confira de novo.") }
            return (tela, nil)
        case .notSigned(let texto):
            // A mesma revisao, com as mesmas de fora e a mesma marca de preco exigida (revisao de seguranca de 14/12/2026).
            travaDoRetrato.withLock { nota = erro == nil ? texto : nil }
            return (.criar(revisao), erro)
        case .notSaved(let texto):
            return (.falhou(texto), nil)
        case .sent(let relatorio):
            criacaoPendente = nil
            // Pentest de 15/12/2026, A7 (como no iOS): o livro que a ordem alcancou de fato, com a nota.
            for item in relatorio.created {
                let detalhe = [livros(item.reached), item.partialNote].compactMap { $0 }.joined(separator: ". ")
                criadas.append(Linha(id: item.create.rowID, titulo: rotulo(item.create), detalhe: detalhe))
            }
            for item in relatorio.refused {
                recusadas.append(Linha(id: item.create.rowID, titulo: rotulo(item.create), detalhe: item.reason))
            }
            // A1 (como no iOS): as que outra tela levou (ou cujo registro saiu) no meio: nada saiu daqui, e o "Tentar de novo" nao
            // as pega.
            for item in relatorio.handled {
                recusadas.append(Linha(id: item.create.rowID, titulo: rotulo(item.create), detalhe: item.reason))
                minhas.remove(item.create.rowID.lowercased())
            }
            // Correcao H: a gemea sem antiga nunca volta pelo lote (nada confere se ela ja saiu); o aviso diz isso. A de um
            // registro: a retomada confere antes de enviar de novo.
            for item in relatorio.uncertain {
                naoEnviadas.append(Linha(id: item.rowID, titulo: rotulo(item), detalhe: RenewBatchDriver.extraNotice(item, uncertain: true)
                    ?? Textos.t("Sem resposta certa do livro. A retomada confere antes de enviar de novo.")))
            }
            for item in relatorio.notTried {
                naoEnviadas.append(Linha(id: item.rowID, titulo: rotulo(item), detalhe: RenewBatchDriver.extraNotice(item, uncertain: false)
                    ?? Textos.t("O envio parou antes desta ordem. A retomada confere antes de enviar.")))
            }
            // Pentest de 15/12/2026, N3: as que nao sairam porque o app travou.
            for item in relatorio.locked {
                naoEnviadas.append(Linha(id: item.rowID, titulo: rotulo(item), detalhe: RenewBatchDriver.lockedCreate))
            }
            // As que nao entraram nesta confirmacao (o preco de agora, a prova que ainda nao veio) tambem vao ao resumo: nada
            // fica de fora calado. O registro delas fica, e a pergunta de sempre volta a elas.
            recusadas += excluidasPendentes
                + preparo.excluded.map { Linha(id: $0.create.rowID, titulo: rotulo($0.create), detalhe: $0.reason) }
            excluidasPendentes = []
            let tratadas = Set((relatorio.created.map(\.create.rowID) + relatorio.refused.map(\.create.rowID)
                                + relatorio.handled.map(\.create.rowID)).map { $0.lowercased() })
            antigas[rede] = (antigas[rede] ?? []).filter { !tratadas.contains($0.lowercased()) }
            // A incerta para tudo: nada mais sai agora.
            if !relatorio.uncertain.isEmpty || !relatorio.notTried.isEmpty || !relatorio.locked.isEmpty { return (.resumo(resumo()), nil) }
            if !preparo.remaining.isEmpty || !preparo.remainingExtras.isEmpty { return (await prepararCriacao(prontas: preparo.remaining), nil) }
            indice += 1
            return (await proximoPasso(), nil)
        }
    }

    /// "Tentar de novo": os registros que ficaram (a presenca e conferida antes de cada envio).
    private func tentarDeNovo() async -> Tela {
        guard carteiraValida() != nil else {
            return .falhou(Textos.t("Nenhuma ordem pôde entrar no lote. As ordens continuam como estavam."))
        }
        recusadas = []
        naoEnviadas = []
        indice = 0
        // Pentest de 15/12/2026, A13c: so os registros desta rodada (`minhas`).
        let sobraram = LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteiraID)
            .filter { minhas.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
        antigas = [:]
        for registro in sobraram where redes.contains(registro.chainID) {
            antigas[registro.chainID, default: []].append(registro.replacement?.oldOrderID ?? "")
        }
        tomar(antigas.values.flatMap { $0 })
        return await proximoPasso()
    }

    // MARK: Textos

    private func rotulo(_ registro: LimitRenewal) -> String {
        guard let rede = Chain.all.first(where: { $0.id == registro.chainID }),
              let venda = Self.ativo(registro.sellAssetID, rede: rede), let compra = Self.ativo(registro.buyAssetID, rede: rede) else {
            return Textos.t("Ordem limite")
        }
        return preencher(Textos.t("Vender %@ por %@"), Fmt.cripto(registro.amountIn, casas: venda.decimals, simbolo: venda.symbol), compra.symbol)
    }

    private func rotulo(_ criacao: RenewCreate) -> String {
        preencher(Textos.t("Vender %@ por %@"), Fmt.cripto(criacao.amountIn, casas: criacao.sell.decimals, simbolo: criacao.sell.symbol),
                  criacao.buy.symbol)
    }

    private func livros(_ criacao: RenewCreate) -> String { livros(criacao.venue) }

    private func livros(_ livro: LimitOrderVenue) -> String {
        switch livro {
        case .cow: return Textos.t("CoW")
        case .oneInch: return Textos.t("1inch")
        case .both: return Textos.t("CoW e 1inch")
        }
    }

    private func revisaoDoCancelamento(_ preparo: RenewCancelPrep) -> Cancelamento {
        let rede = preparo.network
        let novas = rede.creates
        let taxa: String? = preparo.oneInchCount > 0
            ? Fmt.cripto(preparo.oneInchFee, casas: rede.chain.nativeDecimals, simbolo: rede.chain.nativeSymbol) : nil
        let doPlano = plano?.networks.first { $0.chain.id == rede.chain.id }
        let naoMudam = (doPlano?.creates ?? []).filter { $0.twinOf != nil }.count
        let deFora = (plano?.skipped ?? []).map { Linha(id: $0.rowID, titulo: Textos.t("Ordem fora do lote"), detalhe: Self.motivo($0.reason)) }
        return Cancelamento(
            rede: RedeDoCancelamento(
                id: rede.chain.id, nome: rede.chain.name, cancelarCoW: preparo.cowCount, cancelarUmInch: preparo.oneInchCount,
                taxaUmInch: taxa, criarCoW: novas.filter { $0.venue == .cow }.count,
                criarUmInch: novas.filter { $0.venue == .oneInch }.count, criarNasDuas: novas.filter { $0.venue == .both }.count,
                gemeas: novas.filter { $0.twinOf != nil }.count, trintaDias: novas.filter { $0.twinOf == nil }.count, naoMudam: naoMudam),
            deFora: deFora, plano: preparo.combined.id.uuidString)
    }

    private func revisaoDasNovas(_ preparo: RenewCreatePrep, deFora: [Linha], aceites: Set<String>) -> Criacao {
        let cadeia = Chain.all.first { $0.id == preparo.chainID }
        let ordens = preparo.plans.planned.map { item -> OrdemNova in
            let nova = item.create
            let minimo = Fmt.cripto(nova.minimumOut, casas: nova.buy.decimals, simbolo: nova.buy.symbol)
            return OrdemNova(
                id: nova.rowID, vende: rotulo(nova), minimo: minimo,
                preco: preencher(Textos.t("%@ por %@"), minimo, Fmt.cripto(nova.amountIn, casas: nova.sell.decimals, simbolo: nova.sell.symbol)),
                livros: livros(nova),
                prazo: nova.twinOf != nil ? Textos.t("O mesmo da ordem que fica") : Textos.t("30 dias"),
                abaixo: aceites.contains(nova.rowID.lowercased()),
                avisos: item.plan.review.warnings.filter(\.shownInReview).map { AvisoDoPlano.textoDoAviso($0, chain: item.plan.chain, tipo: .tag) }
                    // Pentest de 15/12/2026, F3 (como no iOS): a ordem separada da 1inch que fica: o aviso antes de assinar.
                    + (preparo.unpaired.contains(nova.rowID.lowercased()) ? [RenewBatchDriver.unpairsBeforeSigning] : []))
        }
        let abaixo = preparo.plans.planned.filter { aceites.contains($0.create.rowID.lowercased()) }
        let recusadasAqui = (preparo.excluded + preparo.plans.refused).map { Linha(id: $0.create.rowID, titulo: rotulo($0.create), detalhe: $0.reason) }
        let aceitePreco = abaixo.isEmpty ? nil
            : preencher(Textos.t("Criar mesmo abaixo do preço de agora: %@."), abaixo.map { rotulo($0.create) }.joined(separator: "; "))
        return Criacao(rede: cadeia?.name ?? preparo.chainID, ordens: ordens, deFora: deFora + recusadasAqui, aceitePreco: aceitePreco,
                       // F3 (como no iOS): todas as marcas distintas (a ordem nas duas e a separada da 1inch que fica), numa caixa so.
                       abaixo: abaixo.map { $0.create.rowID.lowercased() },
                       aceiteDuas: preparo.acknowledgements.isEmpty ? nil : preparo.acknowledgements.joined(separator: "\n"),
                       mais: preparo.remaining.count + preparo.remainingExtras.count, plano: preparo.combined?.id.uuidString ?? "")
    }

    private func resumo() -> Resumo {
        let linhasQueSairam = sairam.sorted { $0.key < $1.key }
            .map { Linha(id: $0.key, titulo: Textos.t("Ordem que saiu do lote"), detalhe: $0.value) }
        return Resumo(criadas: criadas, recusadas: recusadas + linhasQueSairam, naoEnviadas: naoEnviadas,
                      podeTentarDeNovo: !naoEnviadas.isEmpty || !recusadas.isEmpty)
    }

    static func motivo(_ motivo: RenewSkipReason) -> String {
        switch motivo {
        case .coldWallet: return Textos.t("Na Escalibur Cold, cada ordem tem a sua revisão.")
        case .notEVM: return Textos.t("Esta rede não tem o lote.")
        case .notRenewable: return Textos.t("Esta ordem não se renova: só se cancela.")
        case .noAccount: return Textos.t("A carteira não tem conta nesta rede.")
        case .unlistedAsset: return Textos.t("Token fora da lista: renove esta ordem sozinha, com a leitura do contrato.")
        case .nothingLeft: return Textos.t("Não sobrou nada a vender.")
        case .sellsNative: return Textos.t("Vender a moeda da rede pede o embrulho, ordem por ordem.")
        case .bookNotOffered: return Textos.t("O livro escolhido não negocia este par.")
        case .pairSupportUnanswered: return Textos.t("A CoW não respondeu se negocia o par. A ordem não foi cancelada.")
        case .pairRefused: return Textos.t("A CoW não negocia este par.")
        case .twinNotPossible: return Textos.t("A ordem que fica já executou em parte ou vence em menos de 1 hora.")
        case .duplicateOrder: return Textos.t("Outra ordem do lote já cria esta mesma ordem.")
        case .pairHalfAlone: return Textos.t("Esta ordem tem a gêmea no outro livro, fora desta linha. Renove a linha com as duas.")
        case .renewalInProgress: return Textos.t("Esta ordem já tem uma renovação em curso.")
        case .pairNeedsBoth: return Textos.t("Esta ordem já está nos dois livros. Para renová-la, escolha Nas duas.")
        }
    }

    /// Pentest de 15/12/2026, A4 (como no iOS): o degrau de preco de agora (`LimitResumeCheck`) de uma ordem nova sem antiga.
    static func conferencia(_ nova: RenewCreate) -> (LimitResumeCheck, String) {
        let conferencia = LimitResumeCheck.of(amountIn: nova.amountIn, minimumOut: nova.minimumOut, sellDecimals: nova.sell.decimals,
                                              buyDecimals: nova.buy.decimals, sellPrice: Saldos.shared.precoFirme(nova.sell),
                                              buyPrice: Saldos.shared.precoFirme(nova.buy))
        let texto = conferencia.text(sell: nova.sell.symbol, amount: Fmt.decimalSimples(nova.amountIn, casas: nova.sell.decimals),
                                     buy: nova.buy.symbol, minimum: Fmt.decimalSimples(nova.minimumOut, casas: nova.buy.decimals))
        return (conferencia, texto)
    }

    static func texto(_ erro: Error) -> String {
        let texto = (erro as? LocalizedError)?.errorDescription ?? ""
        return texto.isEmpty ? Textos.t("Não foi possível montar agora. Tente de novo.") : texto
    }

    // MARK: As dependencias do Android

    private func montarCondutor(_ carteira: WalletMeta) -> RenewBatchDriver {
        let carteiraID = carteira.id
        let avisos = !carteira.hasPassphrase
        let confirmacao = confirmacao
        var deps = RenewBatchDependencies(
            // A lista inteira como esta gravada agora.
            load: { Sessao.shared.metadata.limitRenewals ?? [] },
            // Uma gravacao so, atomica (`Sessao.alterar`: copia, grava, e so entao troca a da memoria). Recusada (travado, a
            // carteira removida, o disco), o erro sobe e NADA mudou, nem na memoria.
            update: { transformar in
                guard Sessao.shared.fase == .unlocked else { throw SendEngineError.message(LimitReplacements.notSaved) }
                try Sessao.shared.alterar { metadata in
                    guard metadata.wallets.contains(where: { $0.id == carteiraID }) else {
                        throw SendEngineError.message(LimitReplacements.notSaved)
                    }
                    metadata.limitRenewals = transformar(metadata.limitRenewals ?? [])
                }
            },
            sign: { plano in Self.assinar(plano, carteiraID: carteiraID, confirmacao: confirmacao) },
            // A fila de nonces ANTES de transmitir (B3), como no fluxo de uma ordem. O cancelamento da 1inch na Ethereum sai pela
            // rota privada. Recusada, o condutor nao transmite.
            recordNonces: { plano, assinado in
                let metadata = Sessao.shared.metadata
                guard metadata.selectedWalletID == carteiraID,
                      let conta = metadata.wallets.first(where: { $0.id == carteiraID })?.account(plano.chain) else {
                    throw SendEngineError.message(LimitReplacements.notSaved)
                }
                let privada = plano.review.kind == .cancelOrder && plano.chain.evmChainID == 1
                guard FilaDeNonces.anotar(carteira: carteiraID, rede: plano.chain, endereco: conta.address, plano: plano, assinado: assinado,
                                          privada: privada) else {
                    throw SendEngineError.message(LimitReplacements.notSaved)
                }
            },
            // A fila podada agora (a mesma `filaAgora` da montagem de uma ordem).
            nonceQueue: { redeID in
                guard let rede = Chain.all.first(where: { $0.id == redeID }),
                      let conta = Sessao.shared.metadata.wallets.first(where: { $0.id == carteiraID })?.account(rede) else { return nil }
                await FilaDeNonces.podar(carteira: carteiraID, rede: rede, endereco: conta.address)
                return FilaDeNonces.fila(Sessao.shared.metadata, carteira: carteiraID, rede: rede, endereco: conta.address)
            },
            afterCancelled: { enviado in
                let rede = Chain.all.first { $0.id == enviado.chainID }
                // A ordem sai da lista ate a rede responder (a da 1inch com a transacao: falhou, ela volta).
                let lista = Ordens.shared.abertas()
                for id in enviado.orderIDs {
                    let daLista = lista.first { $0.id.lowercased() == id.lowercased() }?.id ?? id
                    let transacao = enviado.oneInch.first { $0.hashText == id.lowercased() }?.transaction
                    Ordens.shared.marcarCancelando(daLista, transacao: transacao, rede: rede)
                }
                // A transacao e a base de cada cancelamento da 1inch no registro das gemeas, no da ordem e no da troca (G1).
                for referencia in enviado.oneInch { try? Troca.anotarCancelamentoUmInch(referencia) }
                // O fora da cadeia nunca vira `invalidateOrder` no registro das gemeas (`DualLimitTwin.note` ignora), como no iOS.
                for referencia in enviado.cowOffchain { try? Troca.anotarCancelamentoCoW(referencia) }
            },
            // O registro da ordem da 1inch (e, nas duas, o das gemeas) antes do envio, como no fluxo de uma ordem. Recusada a
            // gravacao, vale da memoria (`OneInchSigningMemory`) e nao segura o envio. Pentest de 15/12/2026, B8 (como no iOS):
            // gravado como NAO enviado (`markedUnsent`); passa a enviado so na trava logo antes do POST (`oneInchGate`).
            beforeCreate: { [weak self] planejada, assinado in
                self?.comecouOEnvio()
                guard let motor = TradeEngines.engine(for: planejada.plan.chain),
                      let registro = await motor.oneInchSigning(plan: planejada.plan, signed: assinado)?.markedUnsent else { return }
                let rede = planejada.plan.chain
                do {
                    try Sessao.shared.alterar { metadata in
                        guard metadata.wallets.contains(where: { $0.id == registro.record.walletID }) else { return }
                        Troca.gravarRegistro(registro, rede: rede, em: &metadata)
                    }
                } catch {
                    OneInchSigningMemory.shared.remember(registro, chain: rede)
                }
            },
            afterCreated: { criada in Self.depoisDeCriar(criada, carteiraID: carteiraID, avisos: avisos) }
        )
        deps.progress = { [weak self] feitas, total in self?.andou(feitas, total) }
        // Pentest de 15/12/2026, N1 (como no iOS): as antigas (e as irmas) marcadas "cancelando" na lista logo depois de gravar os
        // registros, antes de qualquer envio; as que sairam do lote sem nada enviado, desmarcadas.
        deps.afterSaved = { _, marcadas, soltas in
            for id in marcadas { Ordens.shared.marcarCancelando(id) }
            for id in soltas { Ordens.shared.desmarcarCancelando(id) }
        }
        // Pentest de 15/12/2026, N3: a epoca da sessao; travada (ou outra carteira escolhida), nil. Mudou desde a assinatura,
        // nada mais sai.
        deps.sessionEpoch = {
            Sessao.shared.fase == .unlocked && Sessao.shared.metadata.selectedWalletID == carteiraID ? Sessao.shared.epocaAtual : nil
        }
        // Pentest de 15/12/2026, N4: as transacoes assinadas que nunca foram transmitidas saem da fila de nonces (ja, ou no
        // proximo destravar).
        deps.releaseNonces = { plano, assinado in
            guard let conta = Sessao.shared.metadata.wallets.first(where: { $0.id == carteiraID })?.account(plano.chain) else { return }
            FilaDeNonces.esquecer(carteira: carteiraID, rede: plano.chain, endereco: conta.address, hashes: assinado.map(\.id))
        }
        let doPlano = plano?.networks.flatMap(\.creates).flatMap { [$0.sell, $0.buy] } ?? []
        let conhecidos = Dictionary(doPlano.map { ($0.id, $0) }, uniquingKeysWith: { primeiro, _ in primeiro })
        let redesDoCondutor: [any RenewBatchNetwork] = redes.compactMap { redeID in
            guard let rede = Chain.all.first(where: { $0.id == redeID }), let motor = TradeEngines.engine(for: rede),
                  let conta = carteira.account(rede) else { return nil }
            return EngineRenewBatchNetwork(
                engine: motor, chain: rede, account: conta,
                // Lidos a cada pedido, e nao uma vez ao montar o condutor (como no iOS): as somas das ordens abertas (saldo e
                // autorizacao exata), as faixas, a presenca e as referencias do cancelamento precisam das ordens da 1inch que o
                // bloco anterior acabou de criar e do que `afterCancelled` e `beforeCreate` gravaram.
                oneInchRecords: { Ordens.registrosUmInch().filter { $0.walletID == carteiraID && $0.chainID == rede.id } },
                twins: { Ordens.gemeas().filter { $0.walletID == carteiraID && $0.chainID == rede.id } },
                status: { id in await SendEngines.engine(for: rede)?.status(id, chain: rede) },
                // O saldo da moeda da rede, o ultimo lido (nil sem leitura: nada e montado).
                balance: { Saldos.shared.saldo(rede, carteira: carteiraID)?.holdings.first { $0.asset.kind == .native }?.amount },
                assets: { id in conhecidos[id] ?? Self.ativo(id, rede: rede) },
                backgroundWatch: avisos,
                beforeOneInch: {
                    // A marca de que esta carteira usou a 1inch nesta rede, logo antes de a ordem sair para ela.
                    Sessao.shared.alterarOuDepois { metadata in
                        guard let indice = metadata.wallets.firstIndex(where: { $0.id == carteiraID }) else { return }
                        var redes = metadata.wallets[indice].oneInchChains ?? []
                        guard redes.insert(rede.id).inserted else { return }
                        metadata.wallets[indice].oneInchChains = redes
                    }
                },
                // B8 (como no iOS): a trava do fluxo de uma ordem. A marca de enviado gravada antes do POST; recusada a gravacao,
                // a ordem NAO vai a 1inch. A parte da 1inch que nao saiu do aparelho leva o registro gravado antes.
                oneInchGate: { plano, assinado in
                    guard let registro = await motor.oneInchSigning(plan: plano, signed: assinado)?.markedAttempted else { return true }
                    do {
                        try Sessao.shared.alterar { metadata in
                            guard metadata.wallets.contains(where: { $0.id == registro.record.walletID }) else {
                                throw SendEngineError.message(LimitReplacements.notSaved)
                            }
                            Troca.gravarRegistro(registro, rede: plano.chain, em: &metadata)
                        }
                        return true
                    } catch {
                        return false
                    }
                },
                oneInchNotSent: { plano, assinado in
                    _ = await Troca.descartarUmInchNaoEnviada(await motor.oneInchSigning(plan: plano, signed: assinado), plano: plano, motor: motor)
                }
            )
        }
        return RenewBatchDriver(walletID: carteiraID, deps: deps, networks: redesDoCondutor)
    }

    /// A primeira ordem assinada vai sair: a tela passa a "Criando as ordens".
    private func comecouOEnvio() {
        let mudou = travaDoRetrato.withLock { () -> Bool in
            if case .enviando = tela { return false }
            tela = .enviando(Envio(feitas: 0, total: linhasDoEnvio.count, linhas: linhasDoEnvio))
            return true
        }
        if mudou { emitir() }
    }

    private func andou(_ feitas: Int, _ total: Int) {
        travaDoRetrato.withLock {
            let linhas = linhasDoEnvio.enumerated().map { indice, linha in
                Linha(id: linha.id, titulo: linha.titulo,
                      detalhe: indice < feitas ? Textos.t("Respondida") : indice == feitas ? Textos.t("Enviando…") : Textos.t("Na fila"))
            }
            tela = .enviando(Envio(feitas: feitas, total: total, linhas: linhas))
        }
        emitir()
    }

    /// A confirmacao do dono: a credencial que chegou com o toque, so para o plano que a tela mostrava. Antes da porta da
    /// passphrase, as mesmas conferencias da assinatura de uma ordem (`Troca.assinar`): a carteira ainda e esta, a conta que
    /// recebe, a fila da conta, o autoteste. A credencial sai zerada em qualquer caminho.
    private static func assinar(_ plano: SigningPlan, carteiraID: UUID, confirmacao: Confirmacao) -> RenewSignResult {
        guard let (credencial, digitada, folga) = confirmacao.tomar(plano.id) else {
            return .failed(Textos.t("Os dados da rede venceram. Confira de novo."))
        }
        defer {
            credencial.zerar()
            digitada?.wipe()
        }
        let metadata = Sessao.shared.metadata
        guard Sessao.shared.fase == .unlocked, plano.walletID == carteiraID, metadata.selectedWalletID == carteiraID,
              let dona = metadata.wallets.first(where: { $0.id == carteiraID }), !dona.isWatchOnly else {
            return .failed(Textos.t("Não foi possível montar agora. Tente de novo."))
        }
        if let motivo = Troca.contaFechada(dona, plano) { return .failed(motivo) }
        if let conta = dona.account(plano.chain),
           let motivo = FilaDeNonces.motivoDoBloqueio(carteira: carteiraID, rede: plano.chain, endereco: conta.address, ativo: nil,
                                                      usaNonce: plano.transactions.contains { $0 is EVMTransaction }) {
            return .failed(motivo)
        }
        guard SigningSelfTest.passed(for: plano) else { return .failed(SigningSelfTest.Failure().errorDescription ?? "") }
        do {
            let assinado = try PortaDaPassphrase.assinar(plano, carteira: dona, digitada: digitada, folga: folga, credencial: credencial)
            // Travou entre assinar e enviar: nada sai.
            guard Sessao.shared.fase == .unlocked else { return .failed(Textos.t("Não foi possível montar agora. Tente de novo.")) }
            return .signed(assinado)
        } catch {
            confirmacao.anotar(error)
            return .failed(texto(error))
        }
    }

    /// O resto do fluxo de uma ordem, depois de a nova sair (o registro da troca o condutor ja tirou), como no iOS.
    private static func depoisDeCriar(_ criada: RenewCreated, carteiraID: UUID, avisos: Bool) {
        let epoca = Vigias.epocaAgora
        let nova = criada.create
        if let antiga = criada.record?.replacement?.oldOrderID {
            Renovacoes.esquecerPronta(antiga: antiga)
            VigiaDeOrdens.desmarcarEdicaoPendente(antiga: antiga)
            if Sessao.shared.metadata.wallets.contains(where: { $0.id == carteiraID }) {
                // O "refazer quando vencer" da antiga sai; a nova herda so se a troca pedia (e nunca a gemea, como no fluxo de
                // uma ordem: a que ficou pode ter o dela).
                Renovacoes.esquecer(antiga)
                if criada.record?.replacement?.renewLimit == true, nova.twinOf == nil {
                    let pedido = LimitOrderRequest(walletID: carteiraID, chain: nova.chain, account: nova.account, sell: nova.sell, buy: nova.buy,
                                                   amountIn: nova.amountIn, minimumOut: nova.minimumOut, validFor: nova.validFor, venue: nova.venue)
                    Renovacoes.registrar(criada.ids, plano: criada.plan, pedido: pedido, avisar: avisos, epoca: epoca)
                }
            }
        }
        // A gemea nova: o registro dela entra, e o da gemea antiga do mesmo par sai (a nova substitui a antiga cancelada).
        if let gemea = criada.submission?.twin {
            Sessao.shared.alterarOuDepois { metadata in
                guard metadata.wallets.contains(where: { $0.id == gemea.walletID }) else { return }
                var lista = metadata.dualTwins ?? []
                lista.removeAll {
                    $0.id == gemea.id || $0.oneInchHash.lowercased() == gemea.oneInchHash.lowercased() || $0.cowUID.lowercased() == gemea.cowUID.lowercased()
                }
                lista.append(gemea)
                metadata.dualTwins = lista
            }
            if avisos { VigiaDeOrdens.acompanharGemeas(gemea, epoca: epoca) }
        }
        if let assinada = criada.submission?.signedOrder { Ordens.shared.lembrarAssinada(assinada, carteira: carteiraID) }
        Troca.lembrar([nova.sell, nova.buy], carteira: carteiraID)
        // Os avisos de 24 horas antes de vencer e de executada (fora a carteira com passphrase).
        if avisos, let uid = criada.ids.first, let bytes = Hex.decode(uid), let vence = CoWProtocol.validTo(ofUID: bytes) {
            VigiaDeOrdens.acompanhar(id: uid, rede: nova.chain, venceEm: Date(timeIntervalSince1970: TimeInterval(vence)), epoca: epoca)
        }
    }

    /// A ordem da linha e a ordem que fica (o alvo da gemea), que o lote segura enquanto vive.
    static func seguradas(_ nova: RenewCreate) -> [String] {
        switch nova.twinOf {
        case .cow(let uid)?: return [nova.rowID, uid]
        case .oneInch(let hash)?: return [nova.rowID, hash]
        case nil: return [nova.rowID]
        }
    }

    static var notaDaTrava: String { Textos.t("O app travou durante o envio. O que ainda não tinha saído não foi enviado; cada linha diz o que ficou.") }

    // MARK: A ponte

    /// Os metodos "ordens.renovarTodas.*" sem segredo.
    static func chamar(_ metodo: String, _ pedido: JSONValue) throws -> Data {
        switch metodo {
        case "ordens.renovarTodas.planejar", "ordens.renovarTodas.retomar":
            guard let carteira = Sessao.shared.metadata.selectedWallet, !carteira.isWatchOnly, Sessao.shared.fase == .unlocked else {
                throw Nucleo.Falha(erro: "troca.semOrdem")
            }
            let inicio: Inicio
            if metodo == "ordens.renovarTodas.planejar" {
                // Pentest de 15/12/2026, A13e: o livro que nao se reconhece falha, e nao vira "so CoW" calado.
                guard let livros = LimitOrderVenue(rawValue: pedido["livros"]?.stringValue ?? "") else {
                    throw Nucleo.Falha(erro: "troca.semOrdem")
                }
                inicio = .novo(livros: livros)
            } else {
                inicio = .retomar((pedido["antigas"]?.arrayValue ?? []).compactMap(\.stringValue))
            }
            let lote = RenovacaoEmLote(inicio: inicio, carteira: carteira.id)
            lote.tela_ = pedido["tela"]?.stringValue ?? ""
            // Uma tela do lote por vez: a de antes fecha (espera o passo dela terminar) e solta as trocas dela.
            let antes = trava.withLock { () -> RenovacaoEmLote? in
                let antes = atual
                atual = lote
                return antes
            }
            antes?.fechar()
            return try lote.passo { await $0.comecar() }
        case "ordens.renovarTodas.retrato":
            return try Nucleo.json(try daVez(pedido).retrato())
        case "ordens.renovarTodas.estado":
            // A espera: uma passada (a tela chama de 15 em 15 s). Fora da espera, so o retrato.
            let lote = try daVez(pedido)
            guard case .esperando = lote.travaDoRetrato.withLock({ lote.tela }) else { return try Nucleo.json(lote.retrato()) }
            return try lote.passo { await $0.conferir() }
        case "ordens.renovarTodas.cowDeNovo":
            return try daVez(pedido).passo { await $0.cancelarNaCoWDeNovo() }
        case "ordens.renovarTodas.tentarDeNovo":
            return try daVez(pedido).passo { await $0.tentarDeNovo() }
        case "ordens.renovarTodas.fechar":
            // Com o id, so a tela que pediu (a que saiu de cena sem o toque, por exemplo ao travar, nao fecha a seguinte).
            // Pentest de 15/12/2026, M2: a tela que saiu ainda "Montando o lote…" nao tem o id do lote; ela manda o numero dela
            // ("tela"), dado ao abrir. Sem id e sem numero (o id vazio), fecha o lote aberto.
            let pedida = pedido["id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let numero = pedido["tela"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let lote = trava.withLock { () -> RenovacaoEmLote? in
                guard let lote = atual else { return nil }
                if let pedida, pedida != lote.id.uuidString, numero == nil || numero != lote.tela_ { return nil }
                if pedida == nil, let numero, numero != lote.tela_ { return nil }
                atual = nil
                return lote
            }
            lote?.fechar()
            return try Nucleo.json(["ok": true])
        default:
            throw Nucleo.Falha(erro: "metodo desconhecido: \(metodo)")
        }
    }

    /// "ordens.renovarTodas.cancelar" e "ordens.renovarTodas.criar": com a credencial do toque (e a passphrase, se veio aqui).
    static func confirmar(_ metodo: String, _ pedido: JSONValue, credencial: Credencial, passphrase: SecureBytes?) throws -> Data {
        let lote: RenovacaoEmLote
        do { lote = try daVez(pedido) } catch {
            credencial.zerar()
            passphrase?.wipe()
            throw error
        }
        let folga = pedido["folga"]?.doubleValue.map { Int($0) }
        let mostrado = pedido["plano"]?.stringValue ?? ""
        let segredo = Embrulho((credencial, passphrase))
        switch metodo {
        case "ordens.renovarTodas.cancelar":
            return try lote.passoComErro(segredo: segredo) {
                await $0.confirmarCancelamento(segredo.valor.0, digitada: segredo.valor.1, folga: folga, mostrado: mostrado)
            }
        default:
            let aceitos = Set((pedido["aceites"]?.arrayValue ?? []).compactMap(\.stringValue).map { $0.lowercased() })
            let duas = pedido["duas"]?.boolValue ?? false
            return try lote.passoComErro(segredo: segredo) {
                await $0.confirmarCriacao(segredo.valor.0, digitada: segredo.valor.1, folga: folga, mostrado: mostrado,
                                          aceitos: aceitos, duas: duas)
            }
        }
    }

    /// A tela do lote aberta, da carteira escolhida. A de outra carteira (o dono trocou no meio) nao responde por esta.
    private static func daVez(_ pedido: JSONValue) throws -> RenovacaoEmLote {
        guard let lote = trava.withLock({ atual }), !lote.travaDoRetrato.withLock({ lote.fechado }),
              Sessao.shared.metadata.selectedWalletID == lote.carteiraID else { throw Nucleo.Falha(erro: "troca.semOrdem") }
        lote.travaDoRetrato.withLock { lote.ultimoContato = Date() }
        return lote
    }

    /// Pentest de 15/12/2026, M2: sem contato da tela por este tempo, fora de um passo (a assinatura e o envio correm dentro de
    /// um), o lote solta as trocas dele: a tela sumiu sem fechar (o processo da interface morreu, a navegacao a tirou).
    static let semTela: TimeInterval = 120

    /// Pentest de 15/12/2026, M2: o lote sem tela ha `semTela` fecha (as trocas voltam a pergunta de sempre). Chamado por quem le
    /// as trocas seguradas (`Renovacoes.segura`) e pela pergunta da operacao critica. Nunca no meio de um passo.
    static func fecharSemTela(agora: Date = Date()) {
        let lote = trava.withLock { () -> RenovacaoEmLote? in
            guard let lote = atual, lote.travaDoRetrato.withLock({ !lote.ocupado && agora.timeIntervalSince(lote.ultimoContato) > semTela })
            else { return nil }
            // Um passo em curso (a trava do passo tomada): fica. Livre, a trava fica tomada ate soltar (nada espera aqui).
            guard lote.travaDoPasso.try() else { return nil }
            atual = nil
            return lote
        }
        guard let lote else { return }
        defer { lote.travaDoPasso.unlock() }
        lote.travaDoRetrato.withLock { lote.fechado = true }
        Renovacoes.soltarDoLote(Array(lote.tomadas))
    }

    /// Pentest de 15/12/2026, M1: o lote vivo trabalhando (um passo em curso) ou numa etapa de assinatura e envio: a notificacao
    /// tocada e o envelope de outro app nao fecham a tela dele.
    static var critico: Bool {
        guard let lote = trava.withLock({ atual }) else { return false }
        return lote.travaDoRetrato.withLock {
            guard !lote.fechado else { return false }
            if lote.ocupado { return true }
            switch lote.tela {
            case .cancelar, .criar, .enviando: return true
            default: return false
            }
        }
    }

    /// Um passo, com a tela "ocupada" ate ele terminar. Outro passo em curso (o toque repetido): nada novo, so o retrato.
    private func passo(_ corpo: @escaping @Sendable (RenovacaoEmLote) async -> Tela) throws -> Data {
        guard travaDoPasso.try() else { return try Nucleo.json(retrato()) }
        defer { travaDoPasso.unlock() }
        travaDoRetrato.withLock { ocupado = true; nota = nil }
        let tela = (try? esperar { await corpo(self) }) ?? .falhou(Textos.t("Não foi possível montar agora. Tente de novo."))
        travaDoRetrato.withLock { self.tela = tela; ocupado = false; ultimoContato = Date() }
        soltarSeAcabou(tela)
        return try Nucleo.json(retrato())
    }

    /// O passo da confirmacao: o erro da credencial (PIN errado, biometria cancelada, passphrase) sobe depois de a tela voltar a
    /// revisao, para a tela pedir de novo. Sem passo livre, a credencial sai zerada e nada e assinado.
    private func passoComErro(segredo: Embrulho<(Credencial, SecureBytes?)>,
                              _ corpo: @escaping @Sendable (RenovacaoEmLote) async -> (Tela, Error?)) throws -> Data {
        guard travaDoPasso.try() else {
            segredo.valor.0.zerar()
            segredo.valor.1?.wipe()
            return try Nucleo.json(retrato())
        }
        defer { travaDoPasso.unlock() }
        travaDoRetrato.withLock { ocupado = true; nota = nil }
        let resultado = (try? esperar { Embrulho(await corpo(self)) })?.valor
            ?? (.falhou(Textos.t("Não foi possível montar agora. Tente de novo.")), nil)
        travaDoRetrato.withLock { tela = resultado.0; ocupado = false; ultimoContato = Date() }
        soltarSeAcabou(resultado.0)
        if let erro = resultado.1 { throw erro }
        return try Nucleo.json(retrato())
    }

    /// A tela saiu: as trocas deste lote voltam para a pergunta de sempre. Espera o passo em curso terminar (o envio nao para
    /// no meio).
    private func fechar() {
        travaDoPasso.lock()
        defer { travaDoPasso.unlock() }
        travaDoRetrato.withLock { fechado = true }
        Renovacoes.soltarDoLote(Array(tomadas))
    }

    /// Pentest de 15/12/2026, M2: o lote que acabou (o resumo, a falha) solta as trocas na hora, com a tela ainda aberta. O
    /// "Tentar de novo" do resumo toma de novo as desta rodada (`minhas`). Chamar dentro do passo.
    private func soltarSeAcabou(_ tela: Tela) {
        switch tela {
        case .resumo, .falhou:
            Renovacoes.soltarDoLote(Array(tomadas))
            tomadas = []
        default: break
        }
    }

    /// As trocas que a tela toma da pergunta de sempre. Todas voltam ao fechar, tambem as que sairam de `antigas` no meio (a
    /// de fora pelo preco, a sem prova agora): soltar so as de `antigas` deixava essas caladas ate o app fechar.
    private func tomar(_ ids: [String]) {
        tomadas.formUnion(ids.map { $0.lowercased() })
        minhas.formUnion(ids.map { $0.lowercased() })
        Renovacoes.tomarParaOLote(ids)
    }
}

/// A credencial do toque, guardada so ate a assinatura do plano que a tela mostrava. Tomada uma vez; o que sobrar sai zerado.
private final class Confirmacao: @unchecked Sendable {
    private let trava = NSLock()
    private var credencial: Credencial?
    private var digitada: SecureBytes?
    private var folga: Int?
    private var plano: UUID?
    private var erro: Error?

    func entregar(_ credencial: Credencial, digitada: SecureBytes?, folga: Int?, plano: UUID) {
        trava.withLock {
            self.credencial?.zerar()
            self.digitada?.wipe()
            self.credencial = credencial
            self.digitada = digitada
            self.folga = folga
            self.plano = plano
            erro = nil
        }
    }

    /// So para o plano entregue, e uma vez.
    func tomar(_ id: UUID) -> (Credencial, SecureBytes?, Int?)? {
        trava.withLock {
            guard plano == id, let credencial else { return nil }
            let saida = (credencial, digitada, folga)
            self.credencial = nil
            digitada = nil
            plano = nil
            return saida
        }
    }

    func anotar(_ erro: Error) { trava.withLock { self.erro = erro } }

    /// Depois do passo: o que nao foi usado sai zerado, e o erro da credencial (se houve) volta.
    func encerrar() -> Error? {
        trava.withLock {
            credencial?.zerar()
            digitada?.wipe()
            credencial = nil
            digitada = nil
            plano = nil
            let saida = erro
            erro = nil
            return saida
        }
    }
}
