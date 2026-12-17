import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import Foundation

// "Renovar todas" em lote na carteira quente (pedido do dono, 14/12/2026), o `RenewAllFlow` do iOS. Desde 16/12/2026 (depois do
// teste do build 26: 56 ordens em 5 redes, uma rede por rodada e 20 minutos de espera), TODAS as redes de uma vez, na ordem do
// Kit (`RenewBatchAll.swift`):
//
// 1. A revisao do cancelamento de todas as redes (`prepareCancelAll`), com as que ficam como estao agrupadas pelo motivo.
// 2. UMA confirmacao (`signAll`: a chave aberta uma vez, `PortaDaPassphrase.assinarTodos`) e os cancelamentos de todas as redes
//    (`refreshCancelAll` no toque, `executeCancelAll`), com o andamento de cada rede (`cancelProgress`).
// 3. A prova pela regra nova (`awaitProofs`, ate 180 s) na mesma tela de andamento, que passa sozinha a revisao das novas.
// 4. A revisao das novas de todas as redes (`prepareCreatesAll`) e uma confirmacao por bloco de ate 20 ordens novas por rede
//    (`refreshCreatesAll` + `reviewDiffers` no toque, `executeCreatesAll`).
// 5. O resumo, em ORDENS.
//
// Quem decide a ordem das coisas e o condutor do Kit (`RenewBatchDriver`): este arquivo liga o condutor ao que o Android tem (a
// gravacao atomica, a porta da passphrase, a fila de nonces, as gemeas, os vigias) e traduz cada resultado no retrato que a tela
// (RenovarTodas.kt) mostra. Nada e assinado sem o dono: a credencial chega com o toque, vale so para os planos que a tela
// mostrava e sai zerada depois de usada ou nao. O app morto em qualquer passo retoma pelos registros gravados (`limitRenewals`):
// a conferencia das trocas (`Renovacoes.atualizarTrocas`) pergunta de novo, a faixa da lista de ordens oferece "Criar agora", e
// a rodada nova adota os registros do lote que ficaram (`RenewBatchDriver.adoptable`).

/// O texto de cada aviso do plano (`Envio.textoDoAviso`), pelo nome de fora: dentro da classe, `Envio` e o retrato do envio.
private typealias AvisoDoPlano = Envio

final class RenovacaoEmLote: @unchecked Sendable {
    enum Inicio {
        case novo(livros: LimitOrderVenue)
        /// A retomada: as trocas pendentes (as antigas, pelo id), da pergunta "Criar as N ordens novas agora?" ou da faixa da
        /// lista de ordens ("Criar agora").
        case retomar([String])
        #if DEBUG
        case demo
        #endif
    }

    // MARK: O retrato

    /// Uma linha de ordem, a mesma da lista de ordens abertas (`Ordens.Linha`): as duas logos, venda e compra, os valores.
    struct LinhaDeOrdem: Encodable {
        let id: String
        let rede: String
        let redeNome: String
        let redeCoingecko: String
        let vende: Troca.Estado.Ativo?
        let compra: Troca.Estado.Ativo?
        let titulo: String
        let detalhe: String
        let preco: String?
        /// Quando a ordem aberta vence, em milissegundos (a ponta da linha, como na lista); nil na ordem nova.
        let vence: Double?
        /// O livro e o prazo da nova, o andamento, ou o motivo (na que falhou); embaixo, como a nota do livro na lista.
        let nota: String?
        let cautela: Bool
        /// Quantas ordens a linha e (o par: 2).
        let ordens: Int
    }

    /// "Ficam como estao" agrupado pelo motivo (`RenewBatchDriver.grouped`): o motivo uma vez, a conta em ordens, as linhas.
    struct Grupo: Encodable { let motivo: String; let ordens: Int; let linhas: [LinhaDeOrdem] }

    struct RedeDoCancelamento: Encodable {
        let id: String
        let nome: String
        /// Ordens antigas a cancelar (CoW + 1inch) e ordens novas a criar, nesta rede.
        let cancelar: Int
        let cancelarCoW: Int
        let cancelarUmInch: Int
        /// A taxa maxima das transacoes da 1inch, a mostrada ("ate X", `shownFee`); nil sem 1inch.
        let taxaUmInch: String?
        let novas: Int
        /// As linhas cuja ordem que fica no outro livro nao muda (a gemea nova herda o prazo dela).
        let naoMudam: Int
        let linhas: [LinhaDeOrdem]
    }

    struct RedeQueFalhou: Encodable { let id: String; let nome: String; let motivo: String }

    struct Cancelamento: Encodable {
        let redes: [RedeDoCancelamento]
        let falharam: [RedeQueFalhou]
        let grupos: [Grupo]
        let cancelar: Int
        let novas: Int
        let ficam: Int
        /// Ordens canceladas numa rodada anterior, esperando ser recriadas: entram na criacao desta.
        let adotadas: Int
        /// Os planos que a tela mostra: a confirmacao so assina estes.
        let plano: String
    }

    struct RedeDoAndamento: Encodable {
        let id: String
        let nome: String
        /// "trabalhando", "pronto" ou "falhou".
        let estado: String
        let texto: String
        let ordens: Int
    }

    struct Andamento: Encodable {
        /// "cancelando" (os envios) ou "provando" (a leitura da prova).
        let fase: String
        let redes: [RedeDoAndamento]
        let provadas: Int
        let esperando: Int
        let segundos: Int
        let teto: Int
        let avisos: [String]
        /// A tela pode fechar ("Fechar e avisar depois"): so na leitura da prova, com todos os envios feitos.
        let podeFechar: Bool
    }

    struct OrdemNova: Encodable {
        let linha: LinhaDeOrdem
        let abaixo: Bool
        /// Pentest de 15/12/2026, A4 (como no iOS): os avisos do plano desta ordem (`shownInReview`).
        let avisos: [String]
    }

    struct RedeDaCriacao: Encodable { let id: String; let nome: String; let ordens: [OrdemNova]; let novas: Int; let mais: Int }

    struct Criacao: Encodable {
        let redes: [RedeDaCriacao]
        /// A marca de preco abaixo de 98% (uma so, listando as ordens); nil sem nenhuma.
        let aceitePreco: String?
        /// As linhas (ids minusculos) que pedem a marca de preco: a confirmacao devolve estes ids marcados.
        let abaixo: [String]
        /// As marcas "as duas podem executar" e da ordem separada da 1inch (F3); nil sem nenhuma.
        let aceiteDuas: String?
        let deFora: [LinhaDeOrdem]
        /// Ordens cujo cancelamento a rede ainda nao provou: ficam para depois, sem nada criado no lugar.
        let esperando: Int
        let novas: Int
        let mais: Int
        let plano: String
    }

    struct RedeDoEnvio: Encodable { let id: String; let nome: String; let feitas: Int; let total: Int }

    struct Envio: Encodable { let redes: [RedeDoEnvio]; let feitas: Int; let total: Int; let linhas: [LinhaDeOrdem] }

    struct RedeDoResumo: Encodable { let id: String; let nome: String; let canceladas: Int; let recriadas: Int }

    struct Resumo: Encodable {
        /// "ok" (todas recriadas), "parcial" ou "falhou" (nenhuma).
        let estado: String
        let recriadas: Int
        let total: Int
        let canceladas: Int
        let ficaram: Int
        let esperando: Int
        let redes: [RedeDoResumo]
        let criadas: [LinhaDeOrdem]
        /// As que falharam ou ficaram de fora, com o motivo (na nota).
        let falhas: [LinhaDeOrdem]
        let podeTentarDeNovo: Bool
    }

    struct Retrato: Encodable {
        /// Esta tela do lote: o "fechar" de uma tela que ja saiu nunca fecha a de agora.
        let id: String
        /// "montando", "cancelar", "andamento", "criar", "enviando", "resumo" ou "falhou".
        let etapa: String
        let titulo: String
        let ocupado: Bool
        let nota: String?
        /// O texto de "montando" e de "falhou".
        let texto: String?
        /// As moedas do lote, para a animacao do carregando.
        let moedas: [Troca.Estado.Ativo]
        let cancelamento: Cancelamento?
        let andamento: Andamento?
        let criacao: Criacao?
        let envio: Envio?
        let resumo: Resumo?
        let pedePassphrase: Bool
        let nomeDaCarteira: String
        let semConferencia: Bool
        /// A carteira avisa pelo sistema (sem passphrase): o "Fechar e avisar depois" agenda a notificacao.
        let avisa: Bool
    }

    enum Tela {
        case montando(String)
        case cancelar(Cancelamento)
        case andamento(Andamento)
        case criar(Criacao)
        case enviando(Envio)
        case resumo(Resumo)
        case falhou(String)
    }

    // MARK: Estado

    let inicio: Inicio
    let carteiraID: UUID
    let id = UUID()
    /// O retrato, a nota e o andamento: lidos a qualquer hora (a tela pergunta, o condutor avisa de varias redes ao mesmo tempo).
    private let travaDoRetrato = NSLock()
    private var tela: Tela = .montando(Textos.t("Montando o lote…"))
    private var nota: String?
    private var ocupado = false
    private var moedas: [Troca.Estado.Ativo] = []
    /// O andamento de cada rede (`cancelProgress`, a prova, `createProgress`), so para a tela.
    private var etapaDaRede: [String: (estado: String, texto: String)] = [:]
    private var envioDaRede: [String: (feitas: Int, total: Int)] = [:]
    private var linhasDoEnvio: [String: [LinhaDeOrdem]] = [:]
    private var inicioDaProva: Date?
    private var faseDoAndamento = "cancelando"
    /// "Fechar e avisar depois" (ou a tela que saiu): a leitura da prova para na passada seguinte.
    private var parar = false
    /// Um passo por vez (o toque repetido nao assina duas vezes). O resto do estado so muda dentro de um passo.
    private let travaDoPasso = NSLock()
    private var fechado = false
    /// Pentest de 15/12/2026, M2: o numero que a tela do Kotlin deu ao abrir, e o ultimo contato dela.
    private var tela_: String = ""
    private var ultimoContato = Date()

    private var driver: RenewBatchDriver?
    private var plano: RenewBatchPlan?
    /// As redes do condutor, na ordem do lote.
    private var redes: [String] = []
    /// As gemeas sem antiga de cada rede (criadas sem cancelamento), e as ordens antigas que cada rede cancela.
    private var extras: [String: [RenewCreate]] = [:]
    private var ordensDaRede: [String: Int] = [:]
    /// A revisao do cancelamento que a tela mostra.
    private var cancelamento: RenewCancelAllPrep?
    /// As redes que nao cancelaram (o motivo): nada delas e criado nesta rodada.
    private var redesQueFalharam: [String: String] = [:]
    /// A revisao das novas que a tela mostra: o bloco de cada rede, o que a revisao mostrou de cada ordem (`reviewFacts`), as de
    /// fora pelo preco e as linhas (ids minusculos) que pedem a marca de preco.
    private var criacoes: [String: RenewCreatePrep] = [:]
    private var excluidasPendentes: [LinhaDeOrdem] = []
    private var aceitesPendentes: Set<String> = []
    /// O que sobrou de cada rede para o bloco seguinte (as antigas e as gemeas sem antiga).
    private var fila: [String: (antigas: [String], extras: [RenewCreate])] = [:]
    /// As antigas que a prova ainda nao liberou (por rede): ficam para a retomada.
    private var esperando: [String: [String]] = [:]
    private var sairam: [String: String] = [:]
    private var criadas: [LinhaDeOrdem] = []
    private var falhas: [LinhaDeOrdem] = []
    private var canceladas: [String: Int] = [:]
    private var recriadas: [String: Int] = [:]
    private var ficaram = 0
    private var tomadas = Set<String>()
    /// Pentest de 15/12/2026, A13c (como o `mine` do iOS): as antigas que ESTA rodada tomou e ainda cuida.
    private var minhas = Set<String>()
    /// O motivo de uma rede ficar fora da confirmacao (a fila da conta, a conta fechada), da assinatura de varios planos.
    private var recusasDaAssinatura: [String: String] = [:]
    private let confirmacao = Confirmacao()

    private init(inicio: Inicio, carteira: UUID) {
        self.inicio = inicio
        self.carteiraID = carteira
    }

    private static let trava = NSLock()
    nonisolated(unsafe) private static var atual: RenovacaoEmLote?

    // MARK: Retrato

    func retrato() -> Retrato {
        let carteira = Sessao.shared.metadata.wallets.first { $0.id == carteiraID }
        return travaDoRetrato.withLock {
            var etapa = "montando", titulo = Textos.t("Renovar todas")
            var texto: String?
            var cancelamento: Cancelamento?, andamento: Andamento?, criacao: Criacao?, envio: Envio?, resumo: Resumo?
            switch tela {
            case .montando(let t): texto = t
            case .falhou(let t): etapa = "falhou"; texto = t
            case .cancelar(let c): etapa = "cancelar"; titulo = Textos.t("Cancelar as ordens antigas"); cancelamento = c
            case .andamento(let a): etapa = "andamento"; titulo = Textos.t("Renovar todas"); andamento = a
            case .criar(let c): etapa = "criar"; titulo = Textos.t("Criar as ordens novas"); criacao = c
            case .enviando(let e): etapa = "enviando"; titulo = Textos.t("Criando as ordens"); envio = e
            case .resumo(let r): etapa = "resumo"; titulo = Textos.t("Resumo"); resumo = r
            }
            return Retrato(id: id.uuidString, etapa: etapa, titulo: titulo, ocupado: ocupado, nota: nota, texto: texto, moedas: moedas,
                           cancelamento: cancelamento, andamento: andamento, criacao: criacao, envio: envio, resumo: resumo,
                           pedePassphrase: PortaDaPassphrase.precisa(carteira), nomeDaCarteira: carteira?.name ?? "",
                           semConferencia: PortaDaPassphrase.semConferencia(carteira), avisa: carteira.map { !$0.hasPassphrase } ?? false)
        }
    }

    private func emitir() {
        guard let json = try? Nucleo.json(retrato()) else { return }
        Eventos.emitir("renovarTodas", json)
    }

    /// A tela no meio de um passo (o andamento, o envio): o retrato novo vai a tela na hora.
    private func mostrar(_ nova: Tela) {
        travaDoRetrato.withLock { tela = nova }
        emitir()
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

    private static var nenhuma: String { Textos.t("Nenhuma ordem pôde entrar no lote. As ordens continuam como estavam.") }

    /// Os registros do lote pendentes desta carteira (por rede, as antigas), nas redes dadas (nil: todas).
    private func pendentesDoLote(redes: Set<String>? = nil) -> [String: [String]] {
        RenewBatchDriver.adoptable(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteiraID)
            .filter { redes?.contains($0.key) ?? true }
    }

    private func comecar() async -> Tela {
        guard let carteira = carteiraValida() else { return .falhou(Self.nenhuma) }
        var adotadas: [String: [String]] = [:]
        switch inicio {
        case .novo(let livros):
            // As linhas que a lista mostra como renovaveis (sem as que estao sendo canceladas), lidas da ultima leitura.
            let mostradas = Set(Ordens.shared.retrato().renovaveis.map { $0.ordem.lowercased() })
            let linhas = Ordens.renovaveis(Ordens.shared.abertas()).filter { mostradas.contains($0.lead.id.lowercased()) }
            var contas: [String: DerivedAccount] = [:]
            var suporte: [String: LimitOrderPairSupport] = [:]
            var perguntados: [String: LimitOrderPairSupport?] = [:]
            let doLote = Self.moedasDe(linhas.flatMap { linha in [linha.lead.sell, linha.lead.buy].compactMap { $0 } })
            travaDoRetrato.withLock { moedas = doLote }
            if !doLote.isEmpty { emitir() }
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
            // "Refazer quando vencer" ligado em alguma ordem da linha: a nova herda, como no "Renovar" de uma so.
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
                extras[rede.chain.id] = rede.creates.filter { $0.replacesCoW == nil && $0.replacesOneInch == nil }
            }
            // Os registros do lote de uma rodada anterior (os do build 26, uma rede que nao terminou): entram na criacao desta.
            adotadas = pendentesDoLote()
            for rede in adotadas.keys where !redes.contains(rede) { redes.append(rede) }
            ficaram = plano.skipped.reduce(0) { $0 + Self.ordensDaLinha($1.rowID) }
        case .retomar(let ids):
            let pedidas = Set(ids.map { $0.lowercased() })
            let registros = LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteira.id)
                .filter { pedidas.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
            for registro in registros { adotadas[registro.chainID, default: []].append(registro.replacement?.oldOrderID ?? "") }
            redes = Array(adotadas.keys).sorted()
            let doLote = Self.moedasDe(registros.flatMap { registro -> [Asset] in
                guard let rede = Chain.all.first(where: { $0.id == registro.chainID }) else { return [] }
                return [Self.ativo(registro.sellAssetID, rede: rede), Self.ativo(registro.buyAssetID, rede: rede)].compactMap { $0 }
            })
            travaDoRetrato.withLock { moedas = doLote }
        #if DEBUG
        case .demo:
            return .falhou(Self.nenhuma)
        #endif
        }
        // Pentest de 15/12/2026, M1 (como no iOS): as gemeas sem antiga tomam a ordem que fica (o alvo) e a da linha.
        tomar(adotadas.values.flatMap { $0 } + extras.values.flatMap { $0 }.flatMap(Self.seguradas))
        driver = montarCondutor(carteira)
        guard !redes.isEmpty else { return .falhou(Self.nenhuma) }
        if case .novo = inicio, let plano, let driver, !plano.networks.isEmpty {
            let preparo = await driver.prepareCancelAll(plano)
            cancelamento = preparo
            // A rede que nao montou: nada dela e cancelado nem criado nesta rodada (o motivo vai a revisao e ao resumo).
            for (rede, motivo) in preparo.failed {
                redesQueFalharam[rede] = motivo
                extras[rede] = []
            }
            if !preparo.preps.isEmpty { return .cancelar(revisaoDoCancelamento(preparo)) }
            // So redes sem nada a cancelar (so gemeas) ou que falharam: direto a criacao (das gemeas e das adotadas).
        }
        return await provar(adotadas)
    }

    // MARK: Cancelar

    private static func token(_ ids: [UUID]) -> String { ids.map(\.uuidString).sorted().joined(separator: ",") }

    private func confirmarCancelamento(_ credencial: Credencial, digitada: SecureBytes?, folga: Int?, mostrado: String) async -> (Tela, Error?) {
        func soltar() {
            credencial.zerar()
            digitada?.wipe()
        }
        guard let mostrada = cancelamento, let plano, let driver else {
            soltar()
            return (.resumo(resumo()), nil)
        }
        // O dono confirmou o que a tela mostrava; outro plano (montado de novo no meio), nada e assinado.
        guard Self.token(mostrada.preps.map(\.combined.id)) == mostrado else {
            soltar()
            return (.cancelar(revisaoDoCancelamento(mostrada)), nil)
        }
        // A remontagem no toque (o plano vence em 60 s): mudou o que a revisao mostra, a revisao volta, sem assinar.
        let (fresco, igual) = await driver.refreshCancelAll(mostrada, plan: plano)
        guard igual else {
            soltar()
            cancelamento = fresco
            travaDoRetrato.withLock { nota = Textos.t("Algo mudou desde a revisão. Confira de novo antes de confirmar.") }
            return (.cancelar(revisaoDoCancelamento(fresco)), nil)
        }
        cancelamento = fresco
        travaDoRetrato.withLock { recusasDaAssinatura = [:] }
        travaDoRetrato.withLock {
            faseDoAndamento = "cancelando"
            etapaDaRede = [:]
            for prep in fresco.preps { etapaDaRede[prep.network.chain.id] = ("trabalhando", Textos.t("Esperando a sua confirmação")) }
        }
        mostrar(.andamento(andamento(nil)))
        confirmacao.entregar(credencial, digitada: digitada, folga: folga, planos: Set(fresco.preps.map(\.combined.id)))
        let resultado = await driver.executeCancelAll(fresco)
        let erro = confirmacao.encerrar()
        switch resultado {
        case .expired:
            // Nada foi assinado: monta de novo e mostra a revisao nova.
            let (novo, _) = await driver.refreshCancelAll(fresco, plan: plano)
            cancelamento = novo
            travaDoRetrato.withLock { nota = Textos.t("Os dados da rede venceram. Confira de novo.") }
            return (.cancelar(revisaoDoCancelamento(novo)), nil)
        case .notSigned(let texto):
            // Nada saiu e nada foi gravado: a mesma revisao. O erro da credencial (PIN errado, biometria cancelada, passphrase)
            // volta a tela, que pede de novo.
            travaDoRetrato.withLock { nota = erro == nil ? texto : nil }
            return (.cancelar(revisaoDoCancelamento(fresco)), erro)
        case .done(let porRede):
            cancelamento = nil
            var avisos: [String] = []
            for prep in fresco.preps {
                let rede = prep.network.chain.id
                switch porRede[rede] {
                case .sent(let relatorio)?:
                    for (antiga, motivo) in relatorio.dropped { sairam[antiga.lowercased()] = motivo }
                    canceladas[rede, default: 0] += max(prep.cowCount + prep.oneInchCount - relatorio.dropped.count, 0)
                    for (_, hash) in relatorio.converted { tomar([hash]) }
                    if !relatorio.converted.isEmpty { avisos.append(RenewBatchDriver.keptCoW) }
                    // Pentest de 15/12/2026, N4: a retirada que nao gravou: a conferencia das trocas tenta de novo.
                    if !relatorio.dropPending.isEmpty { Renovacoes.repetirRetiradas(relatorio.dropPending) }
                    // N3: o app travou depois da assinatura; o resto nao saiu (a retomada confere).
                    if relatorio.locked { avisos.append(Self.notaDaTrava) }
                case .notSaved(let texto)?: redesQueFalharam[rede] = texto
                case .notSigned(let texto)?: redesQueFalharam[rede] = texto ?? Textos.t("O cancelamento não saiu. A ordem continua aberta.")
                case .expired?, nil:
                    redesQueFalharam[rede] = travaDoRetrato.withLock { recusasDaAssinatura[rede] }
                        ?? Textos.t("Os dados da rede venceram. Nada desta rede foi cancelado.")
                }
            }
            // As gemeas sem antiga da rede que nao cancelou nao saem nesta rodada (nada dela e criado).
            for rede in redesQueFalharam.keys { extras[rede] = [] }
            let olds = pendentesDoLote(redes: Set(redes))
            tomar(olds.values.flatMap { $0 })
            let tela = await provar(olds)
            if !avisos.isEmpty { travaDoRetrato.withLock { nota = avisos.joined(separator: " ") } }
            return (tela, nil)
        }
    }

    // MARK: A prova

    /// A leitura da prova de todas as redes (`awaitProofs`, ate o teto), na tela de andamento; depois, a revisao das novas.
    private func provar(_ olds: [String: [String]]) async -> Tela {
        guard let driver else { return .resumo(resumo()) }
        let comAntiga = olds.filter { !$0.value.isEmpty }
        let contas = comAntiga.mapValues { Self.ordensDosRegistros($0) }
        travaDoRetrato.withLock {
            faseDoAndamento = "provando"
            inicioDaProva = Date()
            for (rede, ordens) in contas where etapaDaRede[rede]?.estado != "falhou" {
                etapaDaRede[rede] = ("trabalhando", preencher(Textos.t("Confirmando: %@ de %@"), "0", "\(ordens)"))
                if ordensDaRede[rede] == nil { ordensDaRede[rede] = ordens }
            }
        }
        var relatorio = RenewProofsReport()
        if !comAntiga.isEmpty {
            mostrar(.andamento(andamento(nil)))
            relatorio = await driver.awaitProofs(comAntiga, ceiling: RenewBatchDriver.proofCeiling) { [weak self] passada in
                guard let self else { return false }
                let tela = self.andamento(passada)
                self.mostrar(.andamento(tela))
                return !self.travaDoRetrato.withLock { self.parar }
            }
        }
        for (antiga, aviso) in relatorio.gone { sairam[antiga.lowercased()] = aviso }
        for (_, hash) in relatorio.converted { tomar([hash]) }
        if !relatorio.dropPending.isEmpty { Renovacoes.repetirRetiradas(relatorio.dropPending) }
        // A tela fechou no meio ("Fechar e avisar depois"): nada mais aqui; os registros ficam para a retomada.
        if travaDoRetrato.withLock({ parar }) { return .resumo(resumo()) }
        esperando = relatorio.waiting.filter { !$0.value.isEmpty }
        var prontas = relatorio.ready
        for (rede, ids) in comAntiga where relatorio.ready[rede] == nil && relatorio.waiting[rede] == nil {
            // Rede sem passada (nao deveria): tudo dela espera.
            esperando[rede] = ids
        }
        prontas = prontas.filter { !$0.value.isEmpty }
        var gemeas: [String: [RenewCreate]] = [:]
        for (rede, lista) in extras where !lista.isEmpty { gemeas[rede] = lista }
        extras = [:]
        return await prepararCriacao(prontas: prontas, extras: gemeas)
    }

    // MARK: Criar

    private func prepararCriacao(prontas: [String: [String]], extras gemeas: [String: [RenewCreate]]) async -> Tela {
        guard let driver else { return .resumo(resumo()) }
        // O preco de agora (M3, o mesmo degrau da retomada de uma ordem): abaixo de metade, fica de fora; abaixo de 98%, ou sem
        // preco para comparar, a marca explicita, pelo id da linha.
        var liberadas: [String: [String]] = [:]
        var deFora: [LinhaDeOrdem] = []
        var aceites = Set<String>()
        let registros = (Sessao.shared.metadata.limitRenewals ?? []).filter { $0.walletID == carteiraID }
        for (rede, antigas) in prontas {
            for antiga in antigas {
                guard let registro = registros.first(where: { $0.replacement?.oldOrderID.lowercased() == antiga.lowercased() }) else { continue }
                let conferencia = Renovacoes.conferenciaDaTroca(registro)
                if let conferencia, conferencia.0.blocks {
                    deFora.append(linha(registro, nota: conferencia.1, cautela: true))
                    continue
                }
                // Sem conferencia (o ativo que nao resolveu agora): a marca tambem, como o "Sem preco" da retomada de uma ordem.
                if conferencia?.0.needsConsent ?? true { aceites.insert(Self.linhaDoRegistro(registro).lowercased()) }
                liberadas[rede, default: []].append(antiga)
            }
        }
        // Pentest de 15/12/2026, A4 (como no iOS): as gemeas sem antiga passam pelo mesmo degrau de preco, pelo id da linha.
        var gemeasLiberadas: [String: [RenewCreate]] = [:]
        for (rede, lista) in gemeas {
            for nova in lista {
                let conferencia = Self.conferencia(nova)
                if conferencia.0.blocks {
                    deFora.append(linha(nova, nota: conferencia.1, cautela: true))
                    continue
                }
                if conferencia.0.needsConsent { aceites.insert(nova.rowID.lowercased()) }
                gemeasLiberadas[rede, default: []].append(nova)
            }
        }
        let montadas = await driver.prepareCreatesAll(ready: liberadas, extras: gemeasLiberadas)
        return mostrarCriacao(montadas, deFora: deFora, aceites: aceites)
    }

    /// As montagens de cada rede viram a revisao (as que tem plano) e o resumo (as recusas, as redes que falharam).
    private func mostrarCriacao(_ montadas: [String: Result<RenewCreatePrep, RenewRefusalText>], deFora: [LinhaDeOrdem],
                                aceites: Set<String>) -> Tela {
        criacoes = [:]
        for (rede, resultado) in montadas {
            switch resultado {
            case .success(var preparo):
                for recusa in preparo.excluded + preparo.plans.refused {
                    falhas.append(linha(recusa.create, nota: recusa.reason, cautela: true))
                }
                if preparo.combined != nil {
                    // Re-auditoria de 16/12/2026, N4: o que a revisao mostra agora fica no proprio bloco, e o toque compara contra
                    // ele (`changedSinceShown`), nunca contra o bloco remontado sem mostrar. As linhas esperando a prova nao
                    // aparecem uma a uma nesta revisao: nenhuma pendente conta como mostrada, e a que chegar pede revisao nova.
                    preparo.markShown(pending: [])
                    criacoes[rede] = preparo
                } else if !preparo.remaining.isEmpty || !preparo.remainingExtras.isEmpty {
                    fila[rede] = (preparo.remaining, preparo.remainingExtras)
                }
            case .failure(let texto):
                // A rede que nao montou (o saldo das taxas): os registros ficam, para a retomada.
                redesQueFalharam[rede] = texto.text
            }
        }
        excluidasPendentes = deFora
        aceitesPendentes = aceites
        guard !criacoes.isEmpty else {
            falhas += deFora
            excluidasPendentes = []
            return .resumo(resumo())
        }
        return .criar(revisaoDasNovas())
    }

    private func confirmarCriacao(_ credencial: Credencial, digitada: SecureBytes?, folga: Int?, mostrado: String,
                                  aceitos: Set<String>, duas: Bool) async -> (Tela, Error?) {
        func soltar() {
            credencial.zerar()
            digitada?.wipe()
        }
        guard !criacoes.isEmpty, let driver else {
            soltar()
            return (.resumo(resumo()), nil)
        }
        let revisao = revisaoDasNovas()
        // Os planos que a tela mostrava, e as marcas que ela pede: sem elas, nada e assinado.
        let exigidos = Set(criacoes.values.flatMap { $0.plans.planned.map { $0.create.rowID.lowercased() } }).intersection(aceitesPendentes)
        guard revisao.plano == mostrado, exigidos.isSubset(of: aceitos), revisao.aceiteDuas == nil || duas else {
            soltar()
            travaDoRetrato.withLock {
                nota = revisao.plano != mostrado ? Textos.t("Os dados da rede venceram. Confira de novo.") : (revisao.aceitePreco ?? revisao.aceiteDuas)
            }
            return (.criar(revisao), nil)
        }
        // A remontagem no toque (o que passou de 15 s): o que a revisao mostra mudou, a revisao volta, sem assinar.
        let de_novo = await driver.refreshCreatesAll(Array(criacoes.values), extras: [:])
        // Uma rede que a revisao mostrava e que a remontagem nao devolveu tambem pede a revisao de novo.
        var mudou = Set(criacoes.keys) != Set(de_novo.keys)
        var frescas: [RenewCreatePrep] = []
        for (rede, resultado) in de_novo {
            switch resultado {
            case .success(let preparo):
                if preparo.combined == nil || preparo.changedSinceShown { mudou = true }
                frescas.append(preparo)
            case .failure(let texto):
                mudou = true
                redesQueFalharam[rede] = texto.text
            }
        }
        guard !mudou else {
            soltar()
            let tela = mostrarCriacao(Dictionary(uniqueKeysWithValues: frescas.map { ($0.chainID, .success($0)) }),
                                      deFora: excluidasPendentes, aceites: aceitesPendentes)
            travaDoRetrato.withLock { nota = Textos.t("Algo mudou desde a revisão. Confira de novo antes de confirmar.") }
            return (tela, nil)
        }
        for preparo in frescas { criacoes[preparo.chainID] = preparo }
        travaDoRetrato.withLock {
            envioDaRede = [:]
            linhasDoEnvio = [:]
            for preparo in frescas {
                envioDaRede[preparo.chainID] = (0, preparo.plans.planned.count)
                linhasDoEnvio[preparo.chainID] = preparo.plans.planned.map { linha($0.create, nota: Textos.t("Na fila")) }
            }
        }
        mostrar(.enviando(envio()))
        confirmacao.entregar(credencial, digitada: digitada, folga: folga, planos: Set(frescas.compactMap { $0.combined?.id }))
        let resultado = await driver.executeCreatesAll(frescas)
        let erro = confirmacao.encerrar()
        switch resultado {
        case .expired:
            let novas = await driver.refreshCreatesAll(frescas, extras: [:])
            let tela = mostrarCriacao(novas, deFora: excluidasPendentes, aceites: aceitesPendentes)
            travaDoRetrato.withLock { nota = Textos.t("Os dados da rede venceram. Confira de novo.") }
            return (tela, nil)
        case .notSigned(let texto):
            // A mesma revisao, com as mesmas de fora e a mesma marca de preco exigida (revisao de seguranca de 14/12/2026).
            travaDoRetrato.withLock { nota = erro == nil ? texto : nil }
            return (.criar(revisaoDasNovas()), erro)
        case .done(let porRede):
            var proxima: [String: (antigas: [String], extras: [RenewCreate])] = [:]
            for preparo in frescas {
                let rede = preparo.chainID
                switch porRede[rede] {
                case .sent(let relatorio)?:
                    // Pentest de 15/12/2026, A7 (como no iOS): o livro que a ordem alcancou de fato, com a nota.
                    for item in relatorio.created {
                        let detalhe = [livros(item.reached), item.partialNote].compactMap { $0 }.joined(separator: ". ")
                        criadas.append(linha(item.create, nota: detalhe))
                        recriadas[rede, default: 0] += item.reached == .both ? 2 : 1
                    }
                    for item in relatorio.refused { falhas.append(linha(item.create, nota: item.reason, cautela: true)) }
                    // A1 (como no iOS): as que outra tela levou no meio: nada saiu daqui, e o "Tentar de novo" nao as pega.
                    for item in relatorio.handled {
                        falhas.append(linha(item.create, nota: item.reason, cautela: true))
                        let levadas = ([item.create.rowID] + [item.create.replacesCoW, item.create.replacesOneInch].compactMap { $0 }).map { $0.lowercased() }
                        travaDoRetrato.withLock { minhas.subtract(levadas) }
                    }
                    // Correcao H: a gemea sem antiga nunca volta pelo lote; a de um registro: a retomada confere antes de enviar.
                    for item in relatorio.uncertain {
                        falhas.append(linha(item, nota: RenewBatchDriver.extraNotice(item, uncertain: true)
                            ?? Textos.t("Sem resposta certa do livro. A retomada confere antes de enviar de novo."), cautela: true))
                    }
                    for item in relatorio.notTried {
                        falhas.append(linha(item, nota: RenewBatchDriver.extraNotice(item, uncertain: false)
                            ?? Textos.t("O envio parou antes desta ordem. A retomada confere antes de enviar."), cautela: true))
                    }
                    // Pentest de 15/12/2026, N3: as que nao sairam porque o app travou.
                    for item in relatorio.locked { falhas.append(linha(item, nota: RenewBatchDriver.lockedCreate, cautela: true)) }
                    let incerta = !relatorio.uncertain.isEmpty || !relatorio.notTried.isEmpty || !relatorio.locked.isEmpty
                    // A incerta para a rede: nada mais dela sai agora.
                    if !incerta, !preparo.remaining.isEmpty || !preparo.remainingExtras.isEmpty {
                        proxima[rede] = (preparo.remaining, preparo.remainingExtras)
                    }
                case .notSaved(let texto)?:
                    for item in preparo.plans.planned { falhas.append(linha(item.create, nota: texto, cautela: true)) }
                case .notSigned(let texto)?:
                    let motivo = texto ?? Textos.t("A ordem não saiu. Nada foi debitado.")
                    for item in preparo.plans.planned { falhas.append(linha(item.create, nota: motivo, cautela: true)) }
                case .expired?, nil:
                    let motivo = travaDoRetrato.withLock { recusasDaAssinatura[rede] } ?? Textos.t("Os dados da rede venceram. Confira de novo.")
                    for item in preparo.plans.planned { falhas.append(linha(item.create, nota: motivo, cautela: true)) }
                }
            }
            // As que nao entraram nesta confirmacao (o preco de agora) tambem vao ao resumo: nada fica de fora calado. O registro
            // delas fica, e a pergunta de sempre volta a elas.
            falhas += excluidasPendentes
            excluidasPendentes = []
            criacoes = [:]
            // As redes que nao montaram o bloco anterior seguem no proximo, junto.
            for (rede, sobra) in fila where proxima[rede] == nil { proxima[rede] = sobra }
            fila = [:]
            if proxima.isEmpty { return (.resumo(resumo()), nil) }
            let tela = await prepararCriacao(prontas: proxima.mapValues(\.antigas).filter { !$0.value.isEmpty },
                                             extras: proxima.mapValues(\.extras).filter { !$0.value.isEmpty })
            return (tela, nil)
        }
    }

    /// "Tentar de novo": os registros desta rodada que ficaram (a prova e a presenca sao conferidas de novo antes de cada envio).
    private func tentarDeNovo() async -> Tela {
        guard carteiraValida() != nil else { return .falhou(Self.nenhuma) }
        falhas = []
        redesQueFalharam = [:]
        sairam = [:]
        // Pentest de 15/12/2026, A13c: so os registros desta rodada (`minhas`).
        let sobraram = LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteiraID)
            .filter { minhas.contains($0.replacement?.oldOrderID.lowercased() ?? "") && redes.contains($0.chainID) }
        var olds: [String: [String]] = [:]
        for registro in sobraram { olds[registro.chainID, default: []].append(registro.replacement?.oldOrderID ?? "") }
        tomar(olds.values.flatMap { $0 })
        travaDoRetrato.withLock { etapaDaRede = [:] }
        return await provar(olds)
    }

    // MARK: As telas

    private func revisaoDoCancelamento(_ preparo: RenewCancelAllPrep) -> Cancelamento {
        let doPlano = plano?.networks ?? []
        let redesDaRevisao = preparo.preps.map { prep -> RedeDoCancelamento in
            let rede = prep.network
            let novas = rede.creates
            let taxa: String? = prep.oneInchCount > 0
                ? Fmt.cripto(preparo.shownFee(rede.chain.id), casas: rede.chain.nativeDecimals, simbolo: rede.chain.nativeSymbol) : nil
            let ordens = prep.parts.flatMap(\.orders)
            // As linhas: uma por linha da lista (o par numa so), na ordem do lote.
            let linhas = OpenOrderRow.rows(ordens).map { self.linhaDaAberta($0.id, nota: nil) }
            ordensDaRede[rede.chain.id] = prep.cowCount + prep.oneInchCount
            return RedeDoCancelamento(
                id: rede.chain.id, nome: rede.chain.name, cancelar: prep.cowCount + prep.oneInchCount, cancelarCoW: prep.cowCount,
                cancelarUmInch: prep.oneInchCount, taxaUmInch: taxa, novas: novas.reduce(0) { $0 + RenewBatchDriver.newOrders($1) },
                naoMudam: novas.filter { $0.twinOf != nil }.count, linhas: linhas)
        }
        // As redes so de gemeas (sem nada a cancelar) tambem contam nas novas.
        let soGemeas = doPlano.filter { preparo.nothingToCancel.contains($0.chain.id) }
            .reduce(0) { $0 + $1.creates.reduce(0) { $0 + RenewBatchDriver.newOrders($1) } }
        let falharam = preparo.failed.sorted { $0.key < $1.key }.map { id, motivo in
            RedeQueFalhou(id: id, nome: Chain.all.first { $0.id == id }?.name ?? id, motivo: motivo)
        }
        let adotadas = pendentesDoLote().values.reduce(0) { $0 + Self.ordensDosRegistros($1) }
        let cancelar = redesDaRevisao.reduce(0) { $0 + $1.cancelar }
        let novas = redesDaRevisao.reduce(0) { $0 + $1.novas } + soGemeas
        return Cancelamento(redes: redesDaRevisao, falharam: falharam, grupos: grupos(), cancelar: cancelar, novas: novas, ficam: ficaram,
                            adotadas: adotadas, plano: Self.token(preparo.preps.map(\.combined.id)))
    }

    /// "Ficam como estao": agrupado pelo motivo, as linhas iguais as da lista de ordens.
    private func grupos() -> [Grupo] {
        RenewBatchDriver.grouped(plano?.skipped ?? []).map { grupo in
            let linhas = grupo.rowIDs.map { linhaDaAberta($0, nota: nil) }
            return Grupo(motivo: Self.motivo(grupo.reason), ordens: linhas.reduce(0) { $0 + $1.ordens }, linhas: linhas)
        }
    }

    private func andamento(_ passada: RenewProofsReport?) -> Andamento {
        // As contas em ordens fora da trava do retrato (leem os registros da sessao).
        var daPassada: [String: (estado: String, texto: String)] = [:]
        if let passada {
            for rede in Set(passada.ready.keys).union(passada.waiting.keys) {
                let prontas = Self.ordensDosRegistros(passada.ready[rede] ?? [])
                let todas = prontas + Self.ordensDosRegistros(passada.waiting[rede] ?? [])
                daPassada[rede] = (passada.waiting[rede]?.isEmpty ?? true)
                    ? ("pronto", Textos.t("Cancelamentos confirmados"))
                    : ("trabalhando", preencher(Textos.t("Confirmando: %@ de %@"), "\(prontas)", "\(todas)"))
            }
        }
        let provadas = passada.map { Self.ordensDosRegistros($0.ready.values.flatMap { $0 }) } ?? 0
        let esperandoAgora = passada.map { Self.ordensDosRegistros($0.waiting.values.flatMap { $0 }) } ?? 0
        return travaDoRetrato.withLock {
            for (rede, etapa) in daPassada where etapaDaRede[rede]?.estado != "falhou" { etapaDaRede[rede] = etapa }
            for (rede, motivo) in redesQueFalharam { etapaDaRede[rede] = ("falhou", motivo) }
            let linhas = redes.compactMap { rede -> RedeDoAndamento? in
                guard let etapa = etapaDaRede[rede] else { return nil }
                return RedeDoAndamento(id: rede, nome: Chain.all.first { $0.id == rede }?.name ?? rede, estado: etapa.estado, texto: etapa.texto,
                                       ordens: ordensDaRede[rede] ?? 0)
            }
            let segundos = inicioDaProva.map { Int(Date().timeIntervalSince($0)) } ?? 0
            return Andamento(fase: faseDoAndamento, redes: linhas, provadas: provadas, esperando: esperandoAgora, segundos: segundos,
                             teto: Int(RenewBatchDriver.proofCeiling),
                             avisos: passada.map { Array(Set($0.gone.values)).sorted() } ?? [],
                             podeFechar: faseDoAndamento == "provando")
        }
    }

    private func revisaoDasNovas() -> Criacao {
        var abaixo: [String] = []
        var rotulosAbaixo: [String] = []
        var marcas: [String] = []
        let redesDaRevisao = redes.compactMap { rede -> RedeDaCriacao? in
            guard let preparo = criacoes[rede] else { return nil }
            let cadeia = Chain.all.first { $0.id == rede }
            let ordens = preparo.plans.planned.map { item -> OrdemNova in
                let nova = item.create
                let marcada = aceitesPendentes.contains(nova.rowID.lowercased())
                if marcada {
                    abaixo.append(nova.rowID.lowercased())
                    rotulosAbaixo.append(rotulo(nova))
                }
                return OrdemNova(
                    linha: linha(nova, nota: nil, cautela: marcada), abaixo: marcada,
                    avisos: item.plan.review.warnings.filter(\.shownInReview).map { AvisoDoPlano.textoDoAviso($0, chain: item.plan.chain, tipo: .tag) }
                        // Pentest de 15/12/2026, F3 (como no iOS): a ordem separada da 1inch que fica: o aviso antes de assinar.
                        + (preparo.unpaired.contains(nova.rowID.lowercased()) ? [RenewBatchDriver.unpairsBeforeSigning] : []))
            }
            for marca in preparo.acknowledgements where !marcas.contains(marca) { marcas.append(marca) }
            return RedeDaCriacao(id: rede, nome: cadeia?.name ?? rede, ordens: ordens,
                                 novas: preparo.plans.planned.reduce(0) { $0 + RenewBatchDriver.newOrders($1.create) },
                                 mais: preparo.remaining.count + preparo.remainingExtras.count)
        }
        let aceitePreco = rotulosAbaixo.isEmpty ? nil
            : preencher(Textos.t("Criar mesmo abaixo do preço de agora: %@."), rotulosAbaixo.joined(separator: "; "))
        let planos = criacoes.values.compactMap { $0.combined?.id }
        return Criacao(redes: redesDaRevisao, aceitePreco: aceitePreco, abaixo: abaixo, aceiteDuas: marcas.isEmpty ? nil : marcas.joined(separator: "\n"),
                       deFora: excluidasPendentes, esperando: esperando.values.reduce(0) { $0 + Self.ordensDosRegistros($1) },
                       novas: redesDaRevisao.reduce(0) { $0 + $1.novas }, mais: redesDaRevisao.reduce(0) { $0 + $1.mais },
                       plano: Self.token(planos))
    }

    private func envio() -> Envio {
        travaDoRetrato.withLock {
            let lista = redes.compactMap { rede -> RedeDoEnvio? in
                guard let andamento = envioDaRede[rede] else { return nil }
                return RedeDoEnvio(id: rede, nome: Chain.all.first { $0.id == rede }?.name ?? rede, feitas: andamento.feitas, total: andamento.total)
            }
            let linhas = redes.flatMap { rede -> [LinhaDeOrdem] in
                let feitas = envioDaRede[rede]?.feitas ?? 0
                return (linhasDoEnvio[rede] ?? []).enumerated().map { indice, linha in
                    LinhaDeOrdem(id: linha.id, rede: linha.rede, redeNome: linha.redeNome, redeCoingecko: linha.redeCoingecko, vende: linha.vende,
                                 compra: linha.compra, titulo: linha.titulo, detalhe: linha.detalhe, preco: linha.preco, vence: nil,
                                 nota: indice < feitas ? Textos.t("Respondida") : indice == feitas ? Textos.t("Enviando…") : Textos.t("Na fila"),
                                 cautela: false, ordens: linha.ordens)
                }
            }
            return Envio(redes: lista, feitas: lista.reduce(0) { $0 + $1.feitas }, total: lista.reduce(0) { $0 + $1.total }, linhas: linhas)
        }
    }

    private func resumo() -> Resumo {
        let linhasQueSairam = sairam.sorted { $0.key < $1.key }.map { antiga, aviso in
            LinhaDeOrdem(id: antiga, rede: "", redeNome: "", redeCoingecko: "", vende: nil, compra: nil, titulo: Textos.t("Ordem que saiu do lote"),
                         detalhe: "", preco: nil, vence: nil, nota: aviso, cautela: true, ordens: 1)
        }
        let redesQueNaoCancelaram = redesQueFalharam.sorted { $0.key < $1.key }.map { rede, motivo in
            LinhaDeOrdem(id: "rede:" + rede, rede: rede, redeNome: Chain.all.first { $0.id == rede }?.name ?? rede,
                         redeCoingecko: Chain.all.first { $0.id == rede }?.coingeckoID ?? "", vende: nil, compra: nil,
                         titulo: Chain.all.first { $0.id == rede }?.name ?? rede, detalhe: "", preco: nil, vence: nil, nota: motivo, cautela: true,
                         ordens: 0)
        }
        // A mesma linha mostrada de novo (a revisao que voltou) conta uma vez: a ultima diz o motivo.
        var vistas = Set<String>()
        let unicas = falhas.reversed().filter { vistas.insert($0.id.lowercased()).inserted }.reversed()
        let todasAsFalhas = Array(unicas) + linhasQueSairam + redesQueNaoCancelaram
        let recriadasAgora = recriadas.values.reduce(0, +)
        let esperandoAgora = esperando.values.reduce(0) { $0 + Self.ordensDosRegistros($1) }
        let total = recriadasAgora + todasAsFalhas.reduce(0) { $0 + $1.ordens } + esperandoAgora
        let estado = recriadasAgora == 0 ? "falhou" : recriadasAgora >= total ? "ok" : "parcial"
        let porRede = redes.compactMap { rede -> RedeDoResumo? in
            let c = canceladas[rede] ?? 0, r = recriadas[rede] ?? 0
            guard c > 0 || r > 0 else { return nil }
            return RedeDoResumo(id: rede, nome: Chain.all.first { $0.id == rede }?.name ?? rede, canceladas: c, recriadas: r)
        }
        return Resumo(estado: estado, recriadas: recriadasAgora, total: total, canceladas: canceladas.values.reduce(0, +), ficaram: ficaram,
                      esperando: esperandoAgora, redes: porRede, criadas: criadas, falhas: todasAsFalhas,
                      podeTentarDeNovo: !falhas.isEmpty || !redesQueFalharam.isEmpty || esperandoAgora > 0)
    }

    // MARK: As linhas

    private static func moedasDe(_ ativos: [Asset]) -> [Troca.Estado.Ativo] {
        var vistos = Set<String>()
        return ativos.filter { vistos.insert($0.id).inserted }.prefix(6).map(Troca.dto)
    }

    /// Quantas ordens a linha da lista e (o par: 2).
    private static func ordensDaLinha(_ id: String) -> Int {
        OpenOrderRow.rows(Ordens.shared.abertas()).first { $0.id.lowercased() == id.lowercased() }?.orders.count ?? 1
    }

    /// Quantas ordens antigas os registros pendentes destas antigas cancelam (`RenewBatchDriver.oldOrders`: o par conta 2).
    private static func ordensDosRegistros(_ antigas: [String]) -> Int {
        let ids = Set(antigas.map { $0.lowercased() })
        let registros = (Sessao.shared.metadata.limitRenewals ?? []).filter { ids.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
        let contadas = registros.reduce(0) { $0 + max(RenewBatchDriver.oldOrders($1), 1) }
        return contadas + max(ids.count - registros.count, 0)
    }

    /// O id da linha de um registro (a antiga), para a marca de preco.
    private static func linhaDoRegistro(_ registro: LimitRenewal) -> String { registro.replacement?.oldOrderID ?? registro.orderID }

    private func linhaDaAberta(_ id: String, nota: String?) -> LinhaDeOrdem {
        guard let linha = OpenOrderRow.rows(Ordens.shared.abertas()).first(where: { $0.id.lowercased() == id.lowercased() }) else {
            return LinhaDeOrdem(id: id, rede: "", redeNome: "", redeCoingecko: "", vende: nil, compra: nil, titulo: Textos.t("Ordem limite"),
                                detalhe: "", preco: nil, vence: nil, nota: nota, cautela: false, ordens: 1)
        }
        let ordem = linha.lead
        let vende = Ordens.resolver(ordem.sellAssetID, listado: ordem.sell, rede: ordem.chain)
        let compra = Ordens.resolver(ordem.buyAssetID, listado: ordem.buy, rede: ordem.chain)
        return LinhaDeOrdem(
            id: ordem.id, rede: ordem.chain.id, redeNome: ordem.chain.name, redeCoingecko: ordem.chain.coingeckoID,
            vende: vende.map(Troca.dto), compra: compra.map(Troca.dto),
            titulo: preencher(Textos.t("Vende %@ na %@"), Ordens.quantia(ordem.totalSell ?? ordem.remainingSell, vende), ordem.chain.name),
            detalhe: preencher(Textos.t("por no mínimo %@"), Ordens.quantia(ordem.minimumBuy, compra)),
            preco: Ordens.preco(ordem, vende: vende, compra: compra)?.linha, vence: ordem.expiresAt.map { $0.timeIntervalSince1970 * 1000 },
            nota: nota ?? linha.orders.map { Ordens.livro($0).nome }.joined(separator: " · "), cautela: false, ordens: linha.orders.count)
    }

    private func linha(_ nova: RenewCreate, nota: String?, cautela: Bool = false) -> LinhaDeOrdem {
        let prazo = nova.twinOf != nil ? Textos.t("O mesmo da ordem que fica") : Textos.t("30 dias")
        return LinhaDeOrdem(
            id: nova.rowID, rede: nova.chain.id, redeNome: nova.chain.name, redeCoingecko: nova.chain.coingeckoID,
            vende: Troca.dto(nova.sell), compra: Troca.dto(nova.buy), titulo: rotulo(nova),
            detalhe: preencher(Textos.t("por no mínimo %@"), Fmt.cripto(nova.minimumOut, casas: nova.buy.decimals, simbolo: nova.buy.symbol)),
            preco: Self.preco(nova.amountIn, nova.minimumOut, vende: nova.sell, compra: nova.buy), vence: nil,
            nota: nota ?? livros(nova.venue) + " · " + prazo, cautela: cautela, ordens: RenewBatchDriver.newOrders(nova))
    }

    private func linha(_ registro: LimitRenewal, nota: String?, cautela: Bool = false) -> LinhaDeOrdem {
        let rede = Chain.all.first { $0.id == registro.chainID }
        let vende = rede.flatMap { Self.ativo(registro.sellAssetID, rede: $0) }
        let compra = rede.flatMap { Self.ativo(registro.buyAssetID, rede: $0) }
        return LinhaDeOrdem(
            id: Self.linhaDoRegistro(registro), rede: registro.chainID, redeNome: rede?.name ?? registro.chainID, redeCoingecko: rede?.coingeckoID ?? "",
            vende: vende.map(Troca.dto), compra: compra.map(Troca.dto), titulo: rotulo(registro),
            detalhe: preencher(Textos.t("por no mínimo %@"), Ordens.quantia(registro.minimumOut, compra)),
            preco: vende.flatMap { v in compra.flatMap { Self.preco(registro.amountIn, registro.minimumOut, vende: v, compra: $0) } }, vence: nil,
            nota: nota, cautela: cautela, ordens: max(RenewBatchDriver.oldOrders(registro), 1))
    }

    /// O preco limite da ordem nova, como a linha da lista (`Ordens.preco`): no sentido do campo.
    private static func preco(_ vendido: BigUInt, _ minimo: BigUInt, vende: Asset, compra: Asset) -> String? {
        guard !vendido.isZero else { return nil }
        if LimitPriceSide.of(sell: vende, buy: compra) == .buy {
            guard let texto = LimitPriceSide.buyPriceText(amountIn: vendido, minimumOut: minimo, sellDecimals: vende.decimals,
                                                          buyDecimals: compra.decimals, separator: NumberStyle.current.decimal) else { return nil }
            return preencher(Textos.t("Preço: 1 %@ = %@ %@"), compra.symbol, Troca.zerosCompactos(texto) ?? texto, vende.symbol)
        }
        let a = Saldos.decimal(vendido, casas: vende.decimals)
        let b = Saldos.decimal(minimo, casas: compra.decimals)
        guard a > 0, b > 0 else { return nil }
        let texto = Troca.textoDoPreco(b / a)
        return preencher(Textos.t("Preço: 1 %@ = %@ %@"), vende.symbol, Troca.zerosCompactos(texto) ?? texto, compra.symbol)
    }

    private func rotulo(_ registro: LimitRenewal) -> String { Self.tituloDaTroca(registro) }

    /// "Vender X por Y" do registro (a linha do lote e o aviso da troca solta na lista de ordens).
    static func tituloDaTroca(_ registro: LimitRenewal) -> String {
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

    private func livros(_ livro: LimitOrderVenue) -> String {
        switch livro {
        case .cow: return Textos.t("CoW")
        case .oneInch: return Textos.t("1inch")
        case .both: return Textos.t("CoW e 1inch")
        }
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

    // MARK: O andamento que o condutor avisa

    private func andouCancelamento(_ andamento: RenewCancelProgress) {
        let texto: String
        var estado = "trabalhando"
        switch andamento.stage {
        case .signing: texto = Textos.t("Esperando a sua confirmação")
        case .saving: texto = Textos.t("Gravando antes de enviar")
        case .sendingOneInch(let k, let n): texto = Textos.t("Enviando o cancelamento à 1inch") + (n > 1 ? " · \(k)/\(n)" : "")
        case .waitingReceipt(let k, let n): texto = Textos.t("Esperando o bloco da rede") + (n > 1 ? " · \(k)/\(n)" : "")
        case .sendingCoW: texto = Textos.t("Enviando o cancelamento à CoW")
        case .done:
            texto = Textos.t("Cancelamentos enviados")
            estado = "pronto"
        }
        travaDoRetrato.withLock { etapaDaRede[andamento.chainID] = (estado, texto) }
        let tela = self.andamento(nil)
        mostrar(.andamento(tela))
    }

    private func anotarRecusa(_ rede: String, _ motivo: String) { travaDoRetrato.withLock { recusasDaAssinatura[rede] = motivo } }

    private func andouCriacao(_ rede: String, _ feitas: Int, _ total: Int) {
        travaDoRetrato.withLock { envioDaRede[rede] = (feitas, total) }
        mostrar(.enviando(envio()))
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
                // Item 10 da API do Kit: o motivo de cada antiga tirada sem criar a nova, lido aqui dentro (TaskLocal).
                let notas = RenewDropNotes.current
                try Sessao.shared.alterar { metadata in
                    guard metadata.wallets.contains(where: { $0.id == carteiraID }) else {
                        throw SendEngineError.message(LimitReplacements.notSaved)
                    }
                    let antes = metadata.limitRenewals ?? []
                    let depois = transformar(antes)
                    metadata.limitRenewals = depois
                    // O aviso persistente na MESMA gravacao que tira o registro: nunca um sem o outro.
                    guard !notas.isEmpty else { return }
                    let ficaram = Set(depois.compactMap { $0.replacement?.oldOrderID.lowercased() })
                    let agora = Date()
                    for registro in antes {
                        guard let antiga = registro.replacement?.oldOrderID.lowercased(), !ficaram.contains(antiga),
                              let motivo = notas[antiga] else { continue }
                        var soltas = metadata.trocasSoltas ?? []
                        soltas.removeAll { $0.record.replacement?.oldOrderID.lowercased() == antiga }
                        soltas.append(TrocaSolta(record: registro, motivo: motivo, hora: agora))
                        metadata.trocasSoltas = soltas
                    }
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
            beforeCreate: { planejada, assinado in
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
        // UMA confirmacao para os planos de todas as redes (nota 1 do Kit): a chave aberta uma vez.
        deps.signAll = { [weak self] planos in
            Self.assinarTodos(planos, carteiraID: carteiraID, confirmacao: confirmacao) { rede, motivo in self?.anotarRecusa(rede, motivo) }
        }
        deps.cancelProgress = { [weak self] andamento in self?.andouCancelamento(andamento) }
        deps.createProgress = { [weak self] rede, feitas, total in self?.andouCriacao(rede, feitas, total) }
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
                // Lidos a cada pedido (como no iOS): as ordens da 1inch que o bloco anterior acabou de criar e o que
                // `afterCancelled` e `beforeCreate` gravaram.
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
                // a ordem NAO vai a 1inch.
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

    /// As conferencias da assinatura de uma ordem (`Troca.assinar`) antes da porta da passphrase: a carteira ainda e esta, a
    /// conta que recebe, a fila da conta, o autoteste. nil: o plano pode ser assinado; senao, o motivo.
    private static func recusa(_ plano: SigningPlan, carteiraID: UUID) -> String? {
        let metadata = Sessao.shared.metadata
        guard Sessao.shared.fase == .unlocked, plano.walletID == carteiraID, metadata.selectedWalletID == carteiraID,
              let dona = metadata.wallets.first(where: { $0.id == carteiraID }), !dona.isWatchOnly else {
            return Textos.t("Não foi possível montar agora. Tente de novo.")
        }
        if let motivo = Troca.contaFechada(dona, plano) { return motivo }
        if let conta = dona.account(plano.chain),
           let motivo = FilaDeNonces.motivoDoBloqueio(carteira: carteiraID, rede: plano.chain, endereco: conta.address, ativo: nil,
                                                      usaNonce: plano.transactions.contains { $0 is EVMTransaction }) {
            return motivo
        }
        guard SigningSelfTest.passed(for: plano) else { return SigningSelfTest.Failure().errorDescription ?? "" }
        return nil
    }

    /// A confirmacao do dono para UM plano (o "Cancelar na CoW de novo", e o condutor sem `signAll`): a credencial que chegou com
    /// o toque, so para os planos que a tela mostrava. A credencial sai zerada em qualquer caminho.
    private static func assinar(_ plano: SigningPlan, carteiraID: UUID, confirmacao: Confirmacao) -> RenewSignResult {
        guard let (credencial, digitada, folga) = confirmacao.tomar([plano.id]) else {
            return .failed(Textos.t("Os dados da rede venceram. Confira de novo."))
        }
        defer {
            credencial.zerar()
            digitada?.wipe()
        }
        if let motivo = recusa(plano, carteiraID: carteiraID) { return .failed(motivo) }
        do {
            let dona = Sessao.shared.metadata.wallets.first { $0.id == carteiraID }
            let assinado = try PortaDaPassphrase.assinar(plano, carteira: dona, digitada: digitada, folga: folga, credencial: credencial)
            // Travou entre assinar e enviar: nada sai.
            guard Sessao.shared.fase == .unlocked else { return .failed(Textos.t("Não foi possível montar agora. Tente de novo.")) }
            return .signed(assinado)
        } catch {
            confirmacao.anotar(error)
            return .failed(texto(error))
        }
    }

    /// A confirmacao de varios planos (as redes do lote): UMA credencial, UMA abertura da chave (`PortaDaPassphrase.assinarTodos`).
    /// O plano que nao passa nas conferencias de antes (a fila da conta, a conta fechada) fica fora do mapa, com o motivo: o Kit
    /// trata essa rede como vencida, e nada dela sai. A credencial sai zerada em qualquer caminho.
    private static func assinarTodos(_ planos: [SigningPlan], carteiraID: UUID, confirmacao: Confirmacao,
                                     recusada: (String, String) -> Void) -> RenewSignAllResult {
        guard let (credencial, digitada, folga) = confirmacao.tomar(Set(planos.map(\.id))) else {
            return .failed(Textos.t("Os dados da rede venceram. Confira de novo."))
        }
        defer {
            credencial.zerar()
            digitada?.wipe()
        }
        var validos: [SigningPlan] = []
        for plano in planos {
            if let motivo = recusa(plano, carteiraID: carteiraID) { recusada(plano.chain.id, motivo) } else { validos.append(plano) }
        }
        guard !validos.isEmpty else { return .signed([:]) }
        do {
            let dona = Sessao.shared.metadata.wallets.first { $0.id == carteiraID }
            let assinados = try PortaDaPassphrase.assinarTodos(validos, carteira: dona, digitada: digitada, folga: folga, credencial: credencial)
            guard Sessao.shared.fase == .unlocked else { return .failed(Textos.t("Não foi possível montar agora. Tente de novo.")) }
            return .signed(assinados)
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
                // O "refazer quando vencer" da antiga sai; a nova herda so se a troca pedia (e nunca a gemea).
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

    // MARK: A faixa da lista de ordens e o aviso depois

    struct Recriar: Encodable { let ordens: Int; let antigas: [String] }

    #if DEBUG
    nonisolated(unsafe) static var faixaDeDemonstracao: Recriar?
    #endif

    /// A faixa fixa da lista de ordens abertas (nota 4 do Kit): TODAS as trocas do lote pendentes da carteira escolhida, em
    /// ordens, sem olhar as deixadas para depois nem as da tela do lote. nil sem nenhuma, ou com a tela do lote aberta.
    static func faixa() -> Recriar? {
        #if DEBUG
        if let faixaDeDemonstracao { return faixaDeDemonstracao }
        #endif
        guard Sessao.shared.fase == .unlocked, let carteira = Sessao.shared.metadata.selectedWallet, !carteira.isWatchOnly,
              trava.withLock({ atual.map { lote in lote.travaDoRetrato.withLock { lote.fechado } } ?? true }) else { return nil }
        let pendentes = LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteira.id)
            .filter { $0.replacement?.batch == true }
        guard !pendentes.isEmpty else { return nil }
        return Recriar(ordens: pendentes.reduce(0) { $0 + max(RenewBatchDriver.oldOrders($1), 1) },
                       antigas: pendentes.compactMap { $0.replacement?.oldOrderID })
    }

    struct Prontas: Encodable {
        let prontas: Int
        let esperando: Int
        let fim: Bool
        /// A notificacao a publicar (so com alguma pronta, na carteira sem passphrase, como os outros avisos de ordem).
        var aviso: Aviso? = nil
    }

    /// "Fechar e avisar depois" (nota 10 do Kit): a tela fechou com a prova ainda vindo. O Kotlin pergunta aqui de 15 em 15 s,
    /// com o app vivo e destravado: a conferencia de sempre das trocas (`Renovacoes.atualizarTrocas`) le a prova; com alguma
    /// pronta, ele publica a notificacao (sem valor nem endereco). Travado, ou sem nada pendente, a pergunta acaba: no proximo
    /// destravar, a pergunta e a faixa de sempre.
    static func prontas(_ antigas: [String]) async -> Prontas {
        guard Sessao.shared.fase == .unlocked, let carteira = Sessao.shared.metadata.selectedWallet, !carteira.isWatchOnly else {
            return Prontas(prontas: 0, esperando: 0, fim: true)
        }
        let ids = Set(antigas.map { $0.lowercased() })
        let pendentes = LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteira.id)
            .filter { ids.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
        guard !pendentes.isEmpty else { return Prontas(prontas: 0, esperando: 0, fim: true) }
        await Renovacoes.atualizarTrocas()
        let prontas = Renovacoes.prontas(entre: Array(ids))
        return Prontas(prontas: prontas, esperando: pendentes.count - prontas, fim: prontas > 0,
                       aviso: prontas > 0 && !carteira.hasPassphrase ? VigiaDeOrdens.avisoDoLotePronto() : nil)
    }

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
            antes?.pararJa()
            antes?.fechar()
            return try lote.passo { await $0.comecar() }
        case "ordens.renovarTodas.retrato":
            return try Nucleo.json(try daVez(pedido).retrato())
        case "ordens.renovarTodas.tentarDeNovo":
            return try daVez(pedido).passo { await $0.tentarDeNovo() }
        case "ordens.renovarTodas.avisarDepois":
            // "Fechar e avisar depois": a leitura da prova para na passada seguinte; a tela fecha em seguida ("fechar").
            let lote = try daVez(pedido)
            lote.pararJa()
            let antigas = lote.travaDoRetrato.withLock { Array(lote.minhas) }
            return try Nucleo.json(Recriar(ordens: 0, antigas: antigas))
        case "ordens.renovarTodas.prontas":
            let antigas = (pedido["antigas"]?.arrayValue ?? []).compactMap(\.stringValue)
            return try Nucleo.json(try esperar { await prontas(antigas) })
        case "ordens.renovarTodas.fechar":
            // Com o id, so a tela que pediu. Pentest de 15/12/2026, M2: a tela que saiu ainda "Montando o lote…" nao tem o id do
            // lote; ela manda o numero dela ("tela"), dado ao abrir. Sem id e sem numero (o id vazio), fecha o lote aberto.
            let pedida = pedido["id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let numero = pedido["tela"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let lote = trava.withLock { () -> RenovacaoEmLote? in
                guard let lote = atual else { return nil }
                if let pedida, pedida != lote.id.uuidString, numero == nil || numero != lote.tela_ { return nil }
                if pedida == nil, let numero, numero != lote.tela_ { return nil }
                atual = nil
                return lote
            }
            lote?.pararJa()
            lote?.fechar()
            return try Nucleo.json(["ok": true])
        #if DEBUG
        case "ordens.renovarTodas.demo":
            return try demonstrar(pedido)
        #endif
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

    /// Pentest de 15/12/2026, M2: sem contato da tela por este tempo, fora de um passo, o lote solta as trocas dele.
    static let semTela: TimeInterval = 120

    /// Pentest de 15/12/2026, M2: o lote sem tela ha `semTela` fecha (as trocas voltam a pergunta de sempre). Nunca no meio de
    /// um passo.
    static func fecharSemTela(agora: Date = Date()) {
        let lote = trava.withLock { () -> RenovacaoEmLote? in
            guard let lote = atual, lote.travaDoRetrato.withLock({ !lote.ocupado && agora.timeIntervalSince(lote.ultimoContato) > semTela })
            else { return nil }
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
            case .cancelar, .criar, .enviando, .andamento: return true
            default: return false
            }
        }
    }

    /// A leitura da prova para na passada seguinte (a tela vai fechar).
    private func pararJa() { travaDoRetrato.withLock { parar = true } }

    /// Um passo, com a tela "ocupada" ate ele terminar. Outro passo em curso (o toque repetido): nada novo, so o retrato.
    private func passo(_ corpo: @escaping @Sendable (RenovacaoEmLote) async -> Tela) throws -> Data {
        guard travaDoPasso.try() else { return try Nucleo.json(retrato()) }
        defer { travaDoPasso.unlock() }
        travaDoRetrato.withLock { ocupado = true; nota = nil; parar = false }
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
        travaDoRetrato.withLock { ocupado = true; nota = nil; parar = false }
        let resultado = (try? esperar { Embrulho(await corpo(self)) })?.valor
            ?? (.falhou(Textos.t("Não foi possível montar agora. Tente de novo.")), nil)
        travaDoRetrato.withLock { tela = resultado.0; ocupado = false; ultimoContato = Date() }
        soltarSeAcabou(resultado.0)
        if let erro = resultado.1 { throw erro }
        return try Nucleo.json(retrato())
    }

    /// A tela saiu: as trocas deste lote voltam para a pergunta de sempre. Espera o passo em curso terminar (o envio nao para
    /// no meio; a leitura da prova para na passada seguinte).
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
            travaDoRetrato.withLock { tomadas = [] }
        default: break
        }
    }

    /// As trocas que a tela toma da pergunta de sempre. Todas voltam ao fechar.
    private func tomar(_ ids: [String]) {
        travaDoRetrato.withLock {
            tomadas.formUnion(ids.map { $0.lowercased() })
            minhas.formUnion(ids.map { $0.lowercased() })
        }
        Renovacoes.tomarParaOLote(ids)
    }

    // MARK: Demonstracao (so no build de depuracao)

    #if DEBUG
    /// `--es tela renovar-<etapa>`: cada tela do lote com ordens de exemplo, sem rede, sem chave e sem nada gravado. Os botoes
    /// de confirmar nao acham plano nenhum (a credencial sai zerada).
    private static func demonstrar(_ pedido: JSONValue) throws -> Data {
        let etapa = pedido["etapa"]?.stringValue ?? "montando"
        if etapa == "faixa" {
            faixaDeDemonstracao = Recriar(ordens: 12, antigas: [])
            return try Nucleo.json(["ok": true])
        }
        faixaDeDemonstracao = nil
        let lote = RenovacaoEmLote(inicio: .demo, carteira: Sessao.shared.metadata.selectedWalletID ?? UUID())
        lote.tela_ = pedido["tela"]?.stringValue ?? ""
        let antes = trava.withLock { () -> RenovacaoEmLote? in
            let antes = atual
            atual = lote
            return antes
        }
        antes?.pararJa()
        antes?.fechar()
        lote.preencherDemo(etapa)
        return try Nucleo.json(lote.retrato())
    }

    private func preencherDemo(_ etapa: String) {
        let nomes = ["ethereum", "arbitrum", "base", "polygon", "bsc"]
        let cadeias = nomes.compactMap { nome in Chain.all.first { $0.id == nome } }
        func token(_ simbolo: String, _ cadeia: Chain) -> Asset {
            TokenRegistry.tokens.first { $0.chainID == cadeia.id && $0.symbol == simbolo } ?? .native(cadeia)
        }
        func par(_ indice: Int, _ cadeia: Chain) -> (vende: Asset, compra: Asset, quantia: String, minimo: String) {
            let usdc = token("USDC", cadeia), nativa = Asset.native(cadeia)
            return indice % 2 == 0
                ? (usdc, nativa, "\(150 + indice * 25) USDC", "0.0\(indice + 4) \(nativa.symbol)")
                : (nativa, usdc, "0.0\(indice + 2) \(nativa.symbol)", "\(120 + indice * 10) USDC")
        }
        func preco(_ indice: Int, _ cadeia: Chain) -> String {
            preencher(Textos.t("Preço: 1 %@ = %@ %@"), Asset.native(cadeia).symbol, "\(3100 + indice * 40)", "USDC")
        }
        func nova(_ indice: Int, _ cadeia: Chain, venue: LimitOrderVenue = .cow, nota: String? = nil, cautela: Bool = false) -> LinhaDeOrdem {
            let (vende, compra, quantia, minimo) = par(indice, cadeia)
            return LinhaDeOrdem(id: "demo-\(cadeia.id)-\(indice)", rede: cadeia.id, redeNome: cadeia.name, redeCoingecko: cadeia.coingeckoID,
                                vende: Troca.dto(vende), compra: Troca.dto(compra), titulo: preencher(Textos.t("Vender %@ por %@"), quantia, compra.symbol),
                                detalhe: preencher(Textos.t("por no mínimo %@"), minimo), preco: preco(indice, cadeia), vence: nil,
                                nota: nota ?? livros(venue) + " · " + Textos.t("30 dias"), cautela: cautela, ordens: venue == .both ? 2 : 1)
        }
        func antiga(_ indice: Int, _ cadeia: Chain) -> LinhaDeOrdem {
            let (vende, compra, quantia, minimo) = par(indice, cadeia)
            let doPar = indice % 3 == 0
            return LinhaDeOrdem(id: "demo-antiga-\(cadeia.id)-\(indice)", rede: cadeia.id, redeNome: cadeia.name, redeCoingecko: cadeia.coingeckoID,
                                vende: Troca.dto(vende), compra: Troca.dto(compra), titulo: preencher(Textos.t("Vende %@ na %@"), quantia, cadeia.name),
                                detalhe: preencher(Textos.t("por no mínimo %@"), minimo), preco: preco(indice, cadeia),
                                vence: Date().addingTimeInterval(Double(indice + 1) * 86_400 * 3).timeIntervalSince1970 * 1000,
                                nota: doPar ? "CoW Protocol · 1inch" : "CoW Protocol", cautela: false, ordens: doPar ? 2 : 1)
        }
        moedas = Self.moedasDe(cadeias.prefix(3).flatMap { [Asset.native($0), token("USDC", $0)] })
        let contas = [14, 12, 11, 10, 9]
        switch etapa {
        case "cancelar":
            let redes = cadeias.enumerated().map { i, cadeia in
                RedeDoCancelamento(id: cadeia.id, nome: cadeia.name, cancelar: contas[i], cancelarCoW: contas[i] - 3, cancelarUmInch: 3,
                                   taxaUmInch: i == 0 ? "0.0021 ETH" : "0.0000\(i + 3) \(cadeia.nativeSymbol)", novas: contas[i] - 1, naoMudam: 1,
                                   linhas: (0..<min(contas[i], 3)).map { antiga($0, cadeia) })
            }
            let grupos = [
                Grupo(motivo: Self.motivo(.unlistedAsset), ordens: 3, linhas: (0..<3).map { antiga($0 + 5, cadeias[0]) }),
                Grupo(motivo: Self.motivo(.renewalInProgress), ordens: 7, linhas: (0..<7).map { antiga($0 + 1, cadeias[$0 % cadeias.count]) }),
            ]
            tela = .cancelar(Cancelamento(redes: redes, falharam: [], grupos: grupos, cancelar: contas.reduce(0, +), novas: 51, ficam: 10,
                                          adotadas: 0, plano: "demo"))
        case "andamento":
            redes = cadeias.map(\.id)
            let estados: [(String, String)] = [
                ("pronto", Textos.t("Cancelamentos confirmados")),
                ("trabalhando", Textos.t("Esperando o bloco da rede")),
                ("trabalhando", Textos.t("Enviando o cancelamento à 1inch") + " · 2/3"),
                ("trabalhando", Textos.t("Enviando o cancelamento à CoW")),
                ("trabalhando", Textos.t("Gravando antes de enviar")),
            ]
            tela = .andamento(Andamento(fase: "cancelando", redes: cadeias.enumerated().map { i, c in
                RedeDoAndamento(id: c.id, nome: c.name, estado: estados[i].0, texto: estados[i].1, ordens: contas[i])
            }, provadas: 14, esperando: 42, segundos: 12, teto: 180, avisos: [], podeFechar: false))
        case "criar":
            let redesDaCriacao = cadeias.enumerated().map { i, cadeia in
                RedeDaCriacao(id: cadeia.id, nome: cadeia.name, ordens: (0..<3).map { OrdemNova(linha: nova($0, cadeia, venue: $0 == 0 ? .both : .cow), abaixo: false, avisos: []) },
                              novas: contas[i] - 1, mais: 0)
            }
            tela = .criar(Criacao(redes: redesDaCriacao, aceitePreco: nil, abaixo: [], aceiteDuas: nil, deFora: [], esperando: 0, novas: 51, mais: 0,
                                  plano: "demo"))
        case "enviando":
            redes = cadeias.map(\.id)
            let lista = cadeias.enumerated().map { i, c in RedeDoEnvio(id: c.id, nome: c.name, feitas: [13, 8, 11, 4, 9][i], total: contas[i] - 1) }
            let linhas = cadeias.prefix(2).flatMap { c in (0..<3).map { j in nova(j, c, nota: j < 2 ? Textos.t("Respondida") : Textos.t("Enviando…")) } }
            tela = .enviando(Envio(redes: lista, feitas: lista.reduce(0) { $0 + $1.feitas }, total: lista.reduce(0) { $0 + $1.total }, linhas: linhas))
        case "resumo", "resumo-falha":
            let falhou = etapa == "resumo-falha"
            let criadasDemo = cadeias.flatMap { c in (0..<2).map { nova($0, c) } }
            let falhasDemo = falhou
                ? [nova(3, cadeias[3], nota: Textos.t("Não foi possível ler o saldo para as taxas de rede. Tente de novo em instantes."), cautela: true)] : []
            let redesDoResumo = cadeias.enumerated().map { i, c in
                RedeDoResumo(id: c.id, nome: c.name, canceladas: contas[i], recriadas: falhou && i == 3 ? contas[i] - 2 : contas[i] - 1)
            }
            let recriadasDemo = redesDoResumo.reduce(0) { $0 + $1.recriadas }
            tela = .resumo(Resumo(estado: falhou ? "parcial" : "ok", recriadas: recriadasDemo, total: falhou ? recriadasDemo + 1 : recriadasDemo,
                                  canceladas: contas.reduce(0, +), ficaram: 10, esperando: 0, redes: redesDoResumo, criadas: criadasDemo,
                                  falhas: falhasDemo, podeTentarDeNovo: falhou))
        default:
            tela = .montando(Textos.t("Montando o lote…"))
        }
    }
    #endif
}

/// A credencial do toque, guardada so ate a assinatura dos planos que a tela mostrava. Tomada uma vez; o que sobrar sai zerado.
private final class Confirmacao: @unchecked Sendable {
    private let trava = NSLock()
    private var credencial: Credencial?
    private var digitada: SecureBytes?
    private var folga: Int?
    private var planos: Set<UUID> = []
    private var erro: Error?

    func entregar(_ credencial: Credencial, digitada: SecureBytes?, folga: Int?, planos: Set<UUID>) {
        trava.withLock {
            self.credencial?.zerar()
            self.digitada?.wipe()
            self.credencial = credencial
            self.digitada = digitada
            self.folga = folga
            self.planos = planos
            erro = nil
        }
    }

    /// So para planos entregues (todos os pedidos entre eles), e uma vez.
    func tomar(_ ids: Set<UUID>) -> (Credencial, SecureBytes?, Int?)? {
        trava.withLock {
            guard !ids.isEmpty, ids.isSubset(of: planos), let credencial else { return nil }
            let saida = (credencial, digitada, folga)
            self.credencial = nil
            digitada = nil
            planos = []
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
            planos = []
            let saida = erro
            erro = nil
            return saida
        }
    }
}
