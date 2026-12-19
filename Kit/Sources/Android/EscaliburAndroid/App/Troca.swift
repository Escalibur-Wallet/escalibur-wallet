import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import Foundation

/// A aba Trocar: o `TradeModel` e o `TradeReviewFlow` do iOS (Features/Trade), sem a interface. A
/// troca imediata, a ordem limite e o cancelamento de uma ordem aberta; a cotacao, o plano e cada
/// conferencia antes de assinar rodam aqui, iguais ao iOS. A interface (Kotlin) so mostra o retrato
/// (`Estado`) e devolve o que o dono escolheu.
///
/// A aba tem a sua troca (`aba`). Editar uma ordem e cancelar uma ordem abrem outras, com o proprio
/// formulario e a propria revisao, como as telas separadas do iOS: o formulario da aba nao muda.
final class Troca: @unchecked Sendable {
    /// `esperandoCancelamento`: na edicao, o cancelamento da ordem antiga saiu e a revisao espera ele
    /// confirmar antes de montar a nova, como no iOS (segunda passada da auditoria de 03/11/2026).
    enum Etapa: String, Encodable { case formulario, montando, revisao, enviando, esperandoCancelamento, enviada, incerta, recusada }
    enum Modo: String, Encodable { case agora, limite }

    /// O que a revisao assina.
    enum Operacao: @unchecked Sendable {
        case troca(TradeRequest, TradeQuote)
        case limite(LimitOrderRequest)
        case cancelar(OpenOrder, OpenOrder.Cancellation)

        var rede: Chain {
            switch self {
            case .troca(let pedido, _): return pedido.chain
            case .limite(let pedido): return pedido.chain
            case .cancelar(let ordem, _): return ordem.chain
            }
        }

        /// Cancelar uma ordem: nada e vendido nem recebido, e nao ha formulario.
        var cancela: Bool {
            switch self {
            case .cancelar: return true
            case .troca, .limite: return false
            }
        }
        var limite: Bool { if case .limite = self { return true }; return false }
        /// A troca imediata: a unica que grava o registro dos envios sem resposta fora da EVM (`UnsureSends.swap`) e espera por ele.
        var troca: Bool { if case .troca = self { return true }; return false }
        /// A gemea criada depois ("troca.gemea", `LimitOrderRequest.twinOf`): sem formulario, como o cancelamento.
        var gemea: Bool { if case .limite(let pedido) = self { return pedido.twinOf != nil }; return false }

        /// O ativo que esta etapa vende (a troca e a ordem limite); o cancelamento nao vende nada.
        var vendido: Asset? {
            switch self {
            case .troca(let pedido, _): return pedido.sell
            case .limite(let pedido): return pedido.sell
            case .cancelar: return nil
            }
        }
    }

    /// A ordem aberta em edicao: a revisao cancela esta antes de criar a nova.
    struct Edicao {
        let ordem: OpenOrder
        let via: OpenOrder.Cancellation
        let sell: Asset
        let buy: Asset
        /// A carteira da ordem: o cancelamento so sai por ela (revisao da decima terceira passada).
        let carteira: UUID?
        /// As gemeas de uma ordem nas duas: a da 1inch da mesma linha (a `ordem` e a da CoW). Nela e na so da 1inch, o Editar
        /// muda so o "Refazer quando vencer" (`LimitRenewOnlyEdit.onlyRenew`, como no iOS).
        var irma: OpenOrder? = nil

        /// So o interruptor se grava nesta edicao: a da 1inch e as gemeas.
        var editaSoRefazer: Bool { LimitRenewOnlyEdit.onlyRenew(ordem, sibling: irma) }
    }

    // MARK: As instancias

    static let aba = Troca(alvo: "aba")
    private static let travaDasOutras = NSLock()
    nonisolated(unsafe) private static var outras: [String: Troca] = [:]
    /// A edicao que estava no meio quando a tela dela saiu sem o dono fechar (o travar, a carteira fechada pela
    /// acessibilidade, a Activity recriada): fica guardada fora das telas, sem contar como operacao critica, e a tela que
    /// voltar com a mesma ordem retoma dali (`retomarEdicao`). Antes, a tela que voltava pedia a ordem antiga, que ja tinha
    /// saido da lista, e fechava calada: a antiga cancelada, a nova nunca criada, e nada avisava (pentest de 17/11/2026).
    /// Uma so, e so os dados da ordem (nenhuma chave): sai ao retomar, ao editar outra ordem e ao apagar tudo.
    nonisolated(unsafe) private static var edicaoSuspensa: Troca?
    /// I1 da auditoria 9 (18/12/2026): cada envio em voo (`transmitir`) de uma troca de uma ordem (editar, renovar, retomar: a
    /// antiga em `cancelarAntes`), pela marca do envio: a instancia que envia e a antiga (minuscula). Fica ate o envio terminar,
    /// mesmo com a tela ja fechada (`encerrar` tira a troca de `outras`, e a tela nova do mesmo alvo poe outra no lugar). Com
    /// `travaDasOutras`.
    nonisolated(unsafe) private static var enviosEmCurso: [UUID: (instancia: String, antiga: String)] = [:]
    /// A troca de uma tela que outra tela do mesmo alvo tirou do lugar (`porNaTela`), pela instancia, com a tela dela ainda
    /// aberta por baixo (auditoria de 0fa31e71, achado 1). A revisao da retomada no meio do envio, ou incerta, e a pergunta da
    /// raiz cria outra retomada por cima: a de baixo continua lendo, acompanhando, reenviando e fechando a PROPRIA troca
    /// (`instancia(_:instancia:)`), e nao a de cima. Sai quando a tela dela sai (`encerrar` com a instancia), no apagar tudo, e
    /// passadas `maximoDeDeslocadas` (a mais velha). Na ordem em que entraram. Com `travaDasOutras`.
    nonisolated(unsafe) private static var deslocadas: [Troca] = []
    private static let maximoDeDeslocadas = 16

    /// Poe a troca na tela do alvo dela. A que estava ali vai para `deslocadas`. Chamar com `travaDasOutras`.
    private static func porNaTela(_ troca: Troca) {
        deslocadas.removeAll { $0 === troca }
        if let antiga = outras[troca.alvo], antiga !== troca {
            deslocadas.append(antiga)
            if deslocadas.count > maximoDeDeslocadas { deslocadas.removeFirst(deslocadas.count - maximoDeDeslocadas) }
        }
        outras[troca.alvo] = troca
    }

    /// As trocas das telas fora da aba: as do lugar de cada alvo e as tiradas do lugar com a tela ainda aberta. Chamar com
    /// `travaDasOutras`.
    private static var dasTelas: [Troca] { Array(outras.values) + deslocadas }

    /// Auditoria de 16/12/2026, P1: as antigas que uma troca de uma ordem (editar, renovar, retomar) esta cancelando ou
    /// trocando agora. O "Renovar todas" nao adota estas.
    /// I9 da auditoria 9: a edicao guardada lida com a trava das telas. I1: e as antigas com um envio em voo (`enviosEmCurso`).
    static func antigasEmCurso() -> Set<String> {
        let (registradas, enviando) = travaDasOutras.withLock {
            (dasTelas + [edicaoSuspensa].compactMap { $0 }, enviosEmCurso.values.map(\.antiga))
        }
        let telas = [aba] + registradas
        return Set(telas.compactMap { troca in troca.trava.withLock { troca.cancelarAntes?.ordem.id.lowercased() } } + enviando)
    }

    /// I1 da auditoria 9: as antigas (minusculas) com um envio em voo de uma instancia que nao e `exceto` (nil: de qualquer uma).
    static func antigasEnviando(exceto instancia: String? = nil) -> [String] {
        travaDasOutras.withLock { enviosEmCurso.values.filter { $0.instancia != instancia }.map(\.antiga) }
    }

    /// Alguma troca (a da aba, ou de editar e cancelar ordem) em revisao, enviando ou sem resposta.
    static var algumaCritica: Bool {
        ([aba] + travaDasOutras.withLock { dasTelas }).contains { $0.critica }
    }

    /// L-7 (17/12/2026): alguma troca transmitindo, esperando o cancelamento ou incerta (com o reenvio): o travar guarda as
    /// assinadas e os cancelamentos marcados da lista de ordens, que esse envio ainda le ou desmarca.
    static var algumEnvioEmVoo: Bool {
        ([aba] + travaDasOutras.withLock { dasTelas }).contains { troca in
            troca.trava.withLock { [.enviando, .esperandoCancelamento, .incerta].contains(troca.etapa) }
        }
    }

    // MARK: O travar (17/12/2026)

    /// O travar tira da memoria o que o dono montou nas trocas (valores, ativos, cotacoes, revisao e plano), como as telas que
    /// saem. A troca com um envio em voo (transmitindo, esperando o cancelamento, incerta com o reenvio, ou a edicao depois do
    /// cancelamento da antiga) fica inteira: o envio ainda usa o plano, a foto e o formulario da etapa 2. Ela e limpa quando o
    /// envio termina com o app travado (`avisar`), ou na primeira leitura depois de destravar.
    /// `tudo` (L6 da auditoria de 17/12/2026, o apagar tudo): sem a excecao do envio em voo. L9: tambem a edicao guardada fora das
    /// telas (`edicaoSuspensa`), que sai quando e limpa.
    static func esquecerAoTravar(tudo: Bool = false) {
        let suspensa = travaDasOutras.withLock { edicaoSuspensa }
        for troca in [aba] + travaDasOutras.withLock({ dasTelas }) + [suspensa].compactMap({ $0 }) {
            troca.trava.withLock { troca.limparSePuder(marcar: true, tudo: tudo) }
        }
        // O apagar tudo: as tiradas do lugar saem tambem (as telas delas saem com o resto).
        if tudo { travaDasOutras.withLock { deslocadas = [] } }
        guard let suspensa, !suspensa.trava.withLock({ suspensa.limparAoTerminar }) else { return }
        travaDasOutras.withLock { if edicaoSuspensa === suspensa { edicaoSuspensa = nil } }
    }

    private var limparAoTerminar = false

    /// Chamar com a trava.
    private var envioEmVoo: Bool { [.enviando, .esperandoCancelamento, .incerta].contains(etapa) || (cancelou && cancelarAntes != nil) }

    /// Chamar com a trava. `marcar`: o travar; com o envio em voo, fica para quando ele terminar.
    private func limparSePuder(marcar: Bool = false, tudo: Bool = false) {
        guard marcar || limparAoTerminar else { return }
        // L3 da auditoria de 17/12/2026: o envio terminou com o app ja destravado: o resultado (enviada, recusada com o motivo e as
        // notas, incerta com o reenvio) fica para a tela; so o travar seguinte limpa.
        if !marcar, Sessao.shared.fase == .unlocked, [.enviada, .recusada, .incerta].contains(etapa) {
            limparAoTerminar = false
            return
        }
        guard tudo || !envioEmVoo else {
            limparAoTerminar = true
            return
        }
        limparAoTerminar = false
        etapa = .formulario
        rodada += 1
        plano = nil
        operacao = nil
        cancelarAntes = nil
        cancelou = false
        horaDaTroca = nil
        tentativaConferida = nil
        conferindoTentativas = false
        faseAConcluida = false
        conferindoFila = false
        ativosDaRevisao = (nil, nil)
        erroDaRevisao = nil
        falhaDaMontagem = nil
        valorEmMoeda = nil
        ids = []
        assinadoIncerto = nil
        detalheIncerto = nil
        motivoDaRecusa = nil
        notasDaRecusa = []
        ordemRecusada = nil
        tituloDaRecusa = nil
        abaixoNaEdicao = nil
        aceitouAbaixoNaEdicao = false
        notaDaEnviada = nil
        situacao = .pending
        situacoes = [:]
        parcial = false
        andamento = nil
        semAndamento = false
        progresso = nil
        paradaDoEnvio = nil
        paradaAceita = false
        salvo = nil
        aceitouRevisao = false
        revisaoEquivalente = []
        idDaRevisao = ""
        textoDoPreco = ""
        precoAceito = nil
        precoAuto = nil
        chaveDoAlvo = nil
        impactoAceito = nil
        taxaAceita = nil
        semComparacaoAceita = nil
        semComparacaoCaiu = false
        abaixoDoMercadoAceito = nil
        abaixoDoMercadoCaiu = false
        // Os ativos, o valor, o recebido e a cotacao: os de partida da rede (`reiniciar`).
        if let chain { reiniciar(chain) } else { textoDoValor = ""; limparRecebido(); cotacao = nil; chaveDaCotacao = nil; erro = nil; erroDoPlano = nil }
        versaoDoValor += 1
        versaoDoRecebido += 1
        versaoDoPreco += 1
        // L9 (17/12/2026): os ids das ordens tambem saem: a edicao e a vencida substituida, a linha do cartao, os cancelamentos
        // enviados, o par perguntado aos livros. A proxima leitura acompanha a carteira de novo.
        edicao = nil
        prazoDaEdicao = nil
        renovacao = false
        substitui = nil
        solta = nil
        refazer = true
        cancelamentosEnviados = []
        cancelamentosCoWEnviados = []
        esperandoDefinitivo = false
        esperandoDefinitivoCoW = false
        notasDaProva = []
        suporteDoPar = nil
        parPerguntado = ""
        carteiraID = nil
    }

    /// Na edicao, a espera do cancelamento e a montagem da ordem nova tambem: fechada a tela ali (um toque numa
    /// notificacao ou um envelope de outro app), a ordem antiga saia cancelada e a nova nunca era criada (decima
    /// passada da auditoria de 03/11/2026).
    var critica: Bool {
        trava.withLock {
            // A edicao recusada depois do cancelamento tambem: e a unica tela que diz que a ordem antiga saiu e a nova nao
            // entrou (decima primeira passada da auditoria de 03/11/2026).
            [.revisao, .enviando, .esperandoCancelamento, .incerta].contains(etapa)
                || (cancelou && cancelarAntes != nil && [.montando, .recusada].contains(etapa))
        }
    }

    /// A troca de uma tela: a da aba, ou a de editar e a de cancelar uma ordem.
    ///
    /// `instancia` (auditoria de 0fa31e71, achado 1): a troca que a tela mostra. Com ela, so essa troca responde: a do lugar do
    /// alvo, se for ela, ou a tirada do lugar por outra tela do mesmo alvo (`deslocadas`). Outra troca nunca: antes a chamada ia a
    /// troca que estivesse no lugar, e a tela de baixo lia, reenviava e fechava a troca da tela de cima. Sem `instancia` (a aba, ou
    /// a tela que ainda nao recebeu o primeiro retrato), a do lugar, como antes.
    static func instancia(_ alvo: String?, instancia id: String? = nil) throws -> Troca {
        guard let alvo, alvo != "aba" else { return aba }
        let achada = travaDasOutras.withLock { () -> Troca? in
            guard let id, !id.isEmpty else { return outras[alvo] }
            if let atual = outras[alvo], atual.instancia == id { return atual }
            return deslocadas.last { $0.instancia == id && $0.alvo == alvo }
        }
        guard let achada else { throw Nucleo.Falha(erro: "troca.semTela") }
        return achada
    }

    let alvo: String
    /// Quem e esta troca: a tela que sai so tira da memoria a troca que era dela (`encerrar`).
    let instancia = UUID().uuidString
    /// A tela que pediu esta troca (o codigo do controle no Kotlin, no pedido que a cria), devolvida no retrato (achado 2 da
    /// auditoria de 0fa31e71): a tela que ainda espera o primeiro retrato so aceita evento da troca que ela mesma pediu. A
    /// edicao retomada (`retomarEdicao`) passa a ser da tela que a retomou. Com a trava.
    private var tela: Int?
    private let trava = NSLock()

    private init(alvo: String) { self.alvo = alvo }

    // MARK: O formulario

    private var carteiraID: UUID?
    private var modo: Modo = .agora
    private var chain: Chain?
    private var sell: Asset?
    private var buy: Asset?
    private var textoDoValor = ""
    /// Sobem quando o proprio nucleo muda o texto (fracao do saldo, inverter, outra rede, troca
    /// concluida): so entao o campo da interface copia o retrato. O que o dono digita nao sobe.
    private var versaoDoValor = 0
    /// O "Max" na moeda nativa, a espera da primeira cotacao: ela diz a taxa, e o valor desce para
    /// deixar a taxa maxima de fora, como no iOS (auditoria de 03/11/2026).
    private var maxNativo = false
    private var versaoDoRecebido = 0
    private var versaoDoPreco = 0
    /// O dono digitou em "Voce recebe". Na troca imediata o valor a pagar sai do `ExactOutSolver`;
    /// na ordem limite, o preco ou o valor vendido sai da conta.
    private var recebeExato = false
    private var textoDoRecebido = ""
    private var entradaCalculada: BigUInt?
    private var resolvendo = false
    /// Nem a ultima tentativa chegou ao recebido digitado: o garantido fica abaixo.
    private var abaixoDoAlvo = false
    private var tolerancia = 50
    private var automatica = true
    private var cotacao: TradeQuote?
    /// O pedido de que a cotacao mostrada e: com o valor ja mudado, ela fica na tela ate a nova
    /// chegar, mas nao vai para a revisao.
    private var chaveDaCotacao: String?
    private var cotando = false
    private var erro: String?
    private var emPartes = false
    /// O impacto que o dono aceitou, em %. Vale enquanto a cotacao nao piorar; trocar par,
    /// valor ou rede zera (auditoria 2, B1).
    private var impactoAceito: Double?
    /// A taxa do token por transferencia que o dono aceitou na tela, quando passa de 10% (`TradeTransferFee.consentBps`).
    private var taxaAceita: UInt32?
    /// A cotacao sem comparacao que o dono aceitou (`TradeQuote.unanchored`): o par, o valor, a
    /// execucao (de uma vez ou em partes) e o minimo que a tela mostrou. Vale enquanto o pedido e o
    /// mesmo e o minimo nao piora (pedido do dono, 05/11/2026).
    private var semComparacaoAceita: (par: String, entrada: BigUInt, emPartes: Bool, minimo: BigUInt)?
    /// O provedor que o dono escolheu na rota, para este par: as recotacoes seguem nele enquanto
    /// ele estiver na rodada.
    private var escolhido: (provedor: String, par: String)?
    /// O plano que nao saiu: o erro volta para o formulario.
    private var erroDoPlano: String?
    /// c-222: a descida automatica do "Max" (`LimitNativeShortfall.autoRefit`) ja aconteceu neste toque do "Revisar ordem": a
    /// segunda recusa mostra o erro do planejador, sem laco.
    private var reajustouNoToque = false
    /// c-218: a vigia do aviso da troca sem resposta que esta rodando (carteira, rede e conta), para nao abrir outra.
    private var vigiaDoAviso: String?

    // Ordem limite
    private var textoDoPreco = ""
    /// O preco-alvo que o app preencheu (o de agora). Enquanto o dono nao muda o campo, trocar o
    /// par preenche de novo.
    private var precoAuto: String?
    /// O par (e se havia preco de mercado) da ultima vez que o app preencheu o preco.
    private var chaveDoAlvo: String?
    /// Por quanto tempo a ordem vale; nil e "ate cancelar".
    private var validade: TimeInterval? = 30 * 86_400
    /// Onde o dono quer a ordem limite, nas redes com a 1inch: nas duas (o padrao, pedido do dono de 07/12/2026), so na 1inch
    /// ou so na CoW, como no iOS. O que vale de fato e `livroValido`.
    private var livro: LimitOrderVenue = .preferred
    /// O que os livros disseram do par no modo Limite (`consultarLivros`), com o par a que a resposta se refere, e o ultimo
    /// par perguntado (uma consulta por par).
    private var suporteDoPar: (par: String, suporte: LimitOrderPairSupport)?
    private var parPerguntado = ""
    /// "Renovar todas": a edicao que cancela na rede e refaz com prazo novo, no livro escolhido.
    private var renovacao = false
    /// Renovando: o cancelamento da 1inch antiga esta num bloco ainda nao definitivo, e a tela espera (revisao de 07/12/2026,
    /// como no iOS).
    private var esperandoDefinitivo = false
    /// O cancelamento da 1inch que esta troca enviou (etapa 1), com a base: a etapa 2 confere a prova por ele mesmo que a
    /// gravacao tenha sido recusada, como no iOS.
    private var cancelamentosEnviados: [OneInchCancelReference] = []
    /// Editando ou renovando: o cancelamento da CoW que esta troca enviou (etapa 1), com a base: a etapa 2 so monta a ordem
    /// nova com a prova de que a antiga nao executou antes dele (pentest final de 07/12/2026, como no iOS).
    private var cancelamentosCoWEnviados: [CoWCancelReference] = []
    /// A etapa 2 espera o bloco do cancelamento da CoW ficar definitivo.
    private var esperandoDefinitivoCoW = false
    /// A prova lida e nao gravada, para a tela de enviada.
    private var notasDaProva: [String] = []
    /// O preco que o dono confirmou mesmo abaixo do mercado, como digitado.
    private var precoAceito: String?
    /// O aceite do preco vale para este par, neste sentido, com este preco: o mesmo numero no par invertido nao
    /// herda o aceite, como no iOS (quinta passada da auditoria de 03/11/2026). Chamar com a trava.
    private var chaveDoAceite: String { "\(sell?.id ?? "")>\(buy?.id ?? "")|\(textoDoPreco)" }
    private enum Deriva { case preco, valor }
    /// Na ordem limite, o que acompanha o recebido digitado.
    private var deriva: Deriva = .preco
    private(set) var edicao: Edicao?
    /// O prazo que a edicao mostrou ao abrir (o mais perto do que restava): igual a ele, o dono nao mexeu no prazo
    /// (`LimitRenewOnlyEdit`, como no iOS).
    private var prazoDaEdicao: TimeInterval?
    /// Editar mudando so o "Refazer quando vencer": o texto do aviso depois de gravar (a tela mostra e fecha).
    private var salvo: String?
    /// O passo do envio da ordem limite (`LimitSubmitProgress`, 09/12/2026, como no iOS): o titulo e a contagem da espera.
    private var progresso: LimitSubmitProgress?
    /// O "Cancelar" da espera do envio da ordem limite (`LimitSubmitStop`, como no iOS): o pedido deste envio (nil fora da
    /// ordem limite nova, no reenvio e na etapa 2 da edicao ou renovacao) e se o motor ja aceitou.
    private var paradaDoEnvio: LimitSubmitStop?
    private var paradaAceita = false
    /// Refazer a ordem quando vencer: o app avisa e pergunta (`Renovacoes`). Ligado de partida na ordem nova, como no iOS; a
    /// edicao, a renovacao e o refazer poem o da ordem de antes. So vale onde o interruptor aparece (`podeRefazer`).
    private var refazer = true
    /// A ordem vencida (ou editada) que esta substitui: sai das renovacoes quando a nova sair.
    private var substitui: String?
    /// "Criar de novo" de uma troca que nao foi renovada (build 27, 17/12/2026, como no iOS): a antiga da linha do cartao
    /// (`TrocaSolta`), que sai quando esta ordem sair.
    private var solta: String?
    /// O minimo exato da ordem editada, renovada ou refeita, enquanto o par, o valor e o preco forem os que o app
    /// preencheu: "mesmo preco" e o mesmo minimo. Na venda, o preco do campo tem seis algarismos, e o minimo relido dele saia
    /// ate 0,0005% abaixo do da ordem original (pentest final de 07/12/2026). Mexeu no valor ou no preco, vale a conta do
    /// que esta digitado.
    private var minimoMantido: (par: String, valor: String, preco: String, minimo: BigUInt)?

    /// Chamar com a trava, depois de preencher o valor e o preco da ordem original.
    private func manterMinimo(_ minimo: BigUInt) {
        if minimo.isZero || textoDoPreco.isEmpty {
            minimoMantido = nil
        } else {
            minimoMantido = (par: par, valor: textoDoValor, preco: textoDoPreco, minimo: minimo)
        }
    }

    // MARK: A revisao

    private(set) var etapa: Etapa = .formulario
    /// Cada revisao tem o seu numero: o plano de uma revisao fechada nao entra noutra.
    private var rodada = 0
    private var operacao: Operacao?
    /// Edicao: a etapa 1 (cancelar a atual) antes da ordem nova.
    private var cancelarAntes: (ordem: OpenOrder, via: OpenOrder.Cancellation)?
    private var cancelou = false
    /// Pentest de 15/12/2026, N1 (como no iOS): a hora do registro da troca que ESTA revisao gravou (o reenvio grava de novo o
    /// mesmo). Zera com a revisao.
    private var horaDaTroca: Date?
    /// Auditoria 8 de 18/12/2026, item 3 (como o `earlierChecked` e o `ownAttemptNoted` do iOS): a tentativa gravada no registro
    /// da troca (`Renovacoes.chaveDaTentativa`, "" sem registro) que esta revisao sabe segura: a que a conferencia das tentativas
    /// anteriores achou ausente na rede (ou sem tentativa nenhuma), ou a que esta revisao mesma anotou. A etapa 2 so sai com o
    /// registro ainda nela (`transmitir`, e de novo dentro da gravacao da anotacao). Zera com a revisao.
    private var tentativaConferida: String?
    /// Item 3: a conferencia das tentativas anteriores no ar (na montagem da etapa 2): o texto da espera.
    private var conferindoTentativas = false
    /// I2 da auditoria 9: a rodada cujo "Enviar de novo" nunca mais sai (a tentativa gravada mudou, ou o registro da troca saiu):
    /// o incerto dela fica sem o botao (`Estado.semReenvio`), so com o "Fechar e acompanhar na Atividade".
    private var reenvioBarradoNa: Int?
    /// A revisao da fase A do "Renovar todas" terminou no cancelamento (M4).
    private var faseAConcluida = false
    /// A revisao esta conferindo se a transacao anterior da conta ja confirmou (a fila de nonces segurando).
    private var conferindoFila = false
    /// Os ativos da revisao (no cancelamento, os da ordem, que podem estar fora da lista).
    private var ativosDaRevisao: (vende: Asset?, compra: Asset?) = (nil, nil)
    private var plano: SigningPlan?
    private var erroDaRevisao: String?
    /// O cancelamento (ou a ordem nova depois dele) nao foi montado: o erro fica na revisao, com o
    /// tentar de novo.
    private var falhaDaMontagem: String?
    private var valorEmMoeda: Double?
    private var ids: [String] = []
    private var assinadoIncerto: [SignedTransaction]?
    private var detalheIncerto: String?
    /// A CoW recusou com certeza e disse por que: nada foi criado (01/11/2026).
    private var motivoDaRecusa: String?
    /// O que ja tinha entrado na rede antes da recusa, e a ordem assinada que a CoW diz ter recusado:
    /// a palavra e dela, e so o cancelamento na cadeia nao depende dela (auditoria de 03/11/2026).
    private var notasDaRecusa: [String] = []
    private var ordemRecusada: String?
    private var tituloDaRecusa: String?
    /// C2 (M3, como no iOS): a etapa 2 da edicao parou num preco abaixo do mercado de agora (sem ser a metade): a rodada e a etapa
    /// em que parou, para o "Criar mesmo assim" seguir dali. `nil` fora disso.
    private var abaixoNaEdicao: (rodada: Int, etapa: Etapa)?
    private var aceitouAbaixoNaEdicao = false
    /// A ordem dupla que ficou so na CoW: o que houve com a da 1inch (`TradeSubmission.note`), na tela de enviada, como no iOS.
    private var notaDaEnviada: String?
    private var situacao: TransferStatus = .pending
    /// O que a rede ja respondeu de cada transacao da troca enviada, e se parte dela saiu antes de uma falha
    /// (`TradeOutcome`, quarta passada da auditoria de 03/11/2026).
    private var situacoes: [String: TransferStatus] = [:]
    private var parcial = false
    private var andamento: OrderProgress?
    private var semAndamento = false

    /// O que a revisao assina agora: na edicao, primeiro o cancelamento, depois a ordem nova.
    private var atual: Operacao? {
        if let antes = cancelarAntes, !cancelou { return .cancelar(antes.ordem, antes.via) }
        return operacao
    }

    private var carteira: WalletMeta? { Sessao.shared.metadata.selectedWallet }
    private var motor: (any TradeEngine)? { chain.flatMap { TradeEngines.engine(for: $0) } }
    private var par: String { "\(chain?.id ?? "")|\(sell?.id ?? "")|\(buy?.id ?? "")" }

    // MARK: O pedido

    /// A carteira escolhida mudou: a cotacao era da outra. Sem rede ainda, a primeira com troca.
    /// Chamar com a trava.
    /// Revisao de 17/12/2026, L-1: travado (sem carteira) ou com um envio em curso (ou incerto, com o reenvio dos mesmos
    /// bytes), nada muda: o travar ou a troca de carteira no meio do envio zeravam `substitui`, `solta` e `refazer`, e a ordem
    /// criada nao tirava o registro vencido nem a linha do cartao (e o refazer voltava a ligar). O envio usa a foto de quando
    /// comecou; a mudanca vale no proximo retrato.
    private func acompanharCarteira() {
        // O envio em voo no travar terminou: o que ficou para ele sai agora (17/12/2026).
        limparSePuder()
        let id = carteira?.id
        if id != nil, id != carteiraID, ![.enviando, .esperandoCancelamento, .incerta].contains(etapa) {
            carteiraID = id
            cotacao = nil
            chaveDaCotacao = nil
            erro = nil
            impactoAceito = nil
            taxaAceita = nil
            semComparacaoAceita = nil
            semComparacaoCaiu = false
            abaixoDoMercadoAceito = nil
            abaixoDoMercadoCaiu = false
            erroDoPlano = nil
            if let edicao {
                // A edicao e de uma ordem da carteira dela: noutra, a tela fica parada com o aviso, e nada e revisado nem
                // assinado (o plano recusa; antes a tela virava uma ordem nova na outra carteira, e a antiga ficava aberta).
                if edicao.carteira != id { erro = Textos.t("Esta ordem é de outra carteira. Volte para ela para mudar a ordem.") }
            } else {
                // A ordem vencida era da carteira de antes: nesta, nada e substituido, e a ordem e nova, com o refazer de partida.
                substitui = nil
                solta = nil
                refazer = true
            }
        }
        if chain == nil, let primeira = TradeEngines.chains.first {
            reiniciar(primeira)
            versaoDoValor += 1
            versaoDoRecebido += 1
        }
    }

    /// Chamar com a trava.
    private func reiniciar(_ rede: Chain) {
        chain = rede
        // Prazo que a rede nova nao tem (o "ate cancelar" fora do XRP Ledger) volta aos 30 dias.
        if validade == nil, rede.family != .xrpl { validade = 30 * 86_400 }
        sell = .native(rede)
        buy = TokenRegistry.tokens.first { $0.chainID == rede.id && $0.isStablecoin }
        cotacao = nil
        chaveDaCotacao = nil
        emPartes = false
        erro = nil
        textoDoValor = ""
        minimoMantido = nil
        limparRecebido()
        escolhido = nil
        erroDoPlano = nil
    }

    private func limparRecebido() {
        recebeExato = false
        textoDoRecebido = ""
        entradaCalculada = nil
        resolvendo = false
        abaixoDoAlvo = false
    }

    private var quantidade: BigUInt? {
        guard let sell else { return nil }
        if modo == .agora, recebeExato { return entradaCalculada }
        return Fmt.lerQuantidade(textoDoValor, casas: sell.decimals)
    }

    private var recebidoQuerido: BigUInt? {
        buy.flatMap { Fmt.lerQuantidade(textoDoRecebido, casas: $0.decimals) }
    }

    /// A tolerancia do pedido: a automatica (o par, o dia e a rede) ou a escolhida no controle. O
    /// impacto que a API do agregador informa nunca entra (auditoria 3, M1).
    private func toleranciaAgora() -> Int {
        guard automatica, let sell, let buy, let chain else { return tolerancia }
        let variacoes = [sell, buy].compactMap { Saldos.shared.variacao($0) }.map(abs)
        return AutoSlippage.basisPoints(sell: sell, buy: buy, chainID: chain.id, volatilityPercent: variacoes.max())
    }

    /// Com o recebido digitado, o valor a pagar e do app: a busca so recomeca quando o recebido,
    /// o par, a tolerancia ou a execucao (em partes) mudam.
    private var chave: String {
        let valor = recebeExato ? "recebe:\(textoDoRecebido)|\(emPartes)" : "paga:\(textoDoValor)"
        return "\(carteiraID?.uuidString ?? "")|\(modo.rawValue)|\(par)|\(valor)|\(toleranciaAgora())"
    }

    /// So a troca imediata cota; a ordem limite sai do preco digitado.
    private var podeCotar: Bool {
        guard modo == .agora, motor != nil, let carteira, !carteira.isWatchOnly, let chain, carteira.account(chain) != nil, sell != nil, buy != nil
        else { return false }
        if recebeExato { return !(recebidoQuerido ?? BigUInt()).isZero }
        return !(quantidade ?? BigUInt()).isZero
    }

    private var cotacaoAtual: TradeQuote? { chaveDaCotacao == chave ? cotacao : nil }

    /// O que a tela mostra em "Voce recebe": o minimo garantido da execucao escolhida, gravado na
    /// transacao ou na ordem assinada. Chega ele ou mais.
    private var minimoMostrado: BigUInt? {
        cotacao.map { $0.minimumOut(inParts: emPartes && $0.parts != nil) }
    }

    /// O aceite do impacto cobre a cotacao de agora (`PriceImpact.accepts`, igual no iOS): o mesmo degrau; na confirmacao, o
    /// impacto nao maior que o aceito; na faixa vermelha (a partir de 15%, decisao do dono em 09/12/2026), no maximo 1 ponto
    /// pior, a regra que o motor confere no plano.
    private var aceitouImpacto: Bool {
        PriceImpact.accepts(accepted: impactoAceito, current: cotacao?.priceImpactPercent)
    }

    /// Acima de 10% por transferencia, o aceite tem de cobrir a taxa da cotacao de agora (como no iOS).
    private var aceitouTaxa: Bool {
        guard let taxa = cotacao?.transferFee, taxa.needsConsent else { return true }
        return (taxaAceita ?? 0) >= taxa.maxBps
    }

    /// A execucao e o minimo que a caixa do aceite prende, na cotacao sem comparacao.
    private func termosSemComparacao(_ cotada: TradeQuote?) -> (emPartes: Bool, minimo: BigUInt)? {
        guard let cotada, cotada.unanchored else { return nil }
        let partes = emPartes && cotada.parts != nil
        return (partes, cotada.minimumOut(inParts: partes))
    }

    private var aceitouSemComparacao: Bool {
        guard let aceita = semComparacaoAceita, let cotacao, let termos = termosSemComparacao(cotacao) else { return false }
        // Paga o mesmo ou menos e recebe o mesmo ou mais: no "Voce recebe" o valor a pagar muda a cada recotacao.
        return aceita.par == par && cotacao.amountIn <= aceita.entrada && aceita.emPartes == termos.emPartes && termos.minimo >= aceita.minimo
    }

    /// Havia aceite e a cotacao nova do mesmo pedido nao cabe nele: o aceite saiu de vez e a tela diz por que. Ele so
    /// volta com outro toque, mesmo que o minimo volte depois (revisao de 05/11/2026).
    private var semComparacaoCaiu = false

    // A cotacao abaixo do preco de mercado (decisao do dono em 08/12/2026, como no iOS): acima de 5% a tela avisa e so revisa
    // com o aceite. O aceite (`TradeBelowMarketAcceptance`) prende a carteira, o par, a execucao, o valor a pagar, o minimo
    // mostrado e o desvio; cai se a cotacao nova muda de faixa ou piora mais de 1 ponto.
    private var abaixoDoMercadoAceito: TradeBelowMarketAcceptance?
    private var abaixoDoMercadoCaiu = false
    private var chaveAbaixoDoMercado: String { "\(carteira?.id.uuidString ?? "")|\(par)" }

    private var aceitouAbaixoDoMercado: Bool {
        guard let cotacao, cotacao.belowMarketBps(inParts: emPartes) != nil else { return true }
        return abaixoDoMercadoAceito?.covers(pair: chaveAbaixoDoMercado, quote: cotacao, inParts: emPartes) ?? false
    }

    /// Chamar com a trava, quando entra uma cotacao nova do mesmo pedido.
    private func acertarAceiteSemComparacao() {
        if abaixoDoMercadoAceito != nil, !aceitouAbaixoDoMercado {
            abaixoDoMercadoAceito = nil
            abaixoDoMercadoCaiu = cotacao?.belowMarketBps(inParts: emPartes) != nil
        }
        guard semComparacaoAceita != nil, !aceitouSemComparacao else { return }
        semComparacaoAceita = nil
        semComparacaoCaiu = cotacao?.unanchored == true
    }

    /// A cotacao nova, pelo provedor que o dono escolheu se ele ainda esta na rodada.
    private func comEscolha(_ nova: TradeQuote) -> TradeQuote {
        guard let escolhido, escolhido.par == par else {
            self.escolhido = nil
            return nova
        }
        if nova.legs.count == 1, nova.legs[0].provider == escolhido.provedor { return nova }
        if let alternativa = nova.alternatives.first(where: { $0.provider == escolhido.provedor }), let trocada = nova.choosing(alternativa) {
            return trocada
        }
        self.escolhido = nil
        return nova
    }

    // MARK: Saldo

    /// A fracao do saldo no "Voce paga" (25%, 50%, "Max", a regua). Chamar com a trava.
    private func aplicarFracao(_ fracao: Double, _ sell: Asset) {
        let total = livre(sell)
        var parte = fracao >= 1 ? total : total * BigUInt(UInt64((min(max(fracao, 0), 1) * 100).rounded())) / BigUInt(100)
        // Na nativa, tudo nao sobra para a taxa: a Solana ja deixa a reserva antes de cotar, e a
        // cotacao ajusta o resto (ver `maxNativo`), como no iOS.
        // Na ordem limite nao ha cotacao: o "Max" ja sai sem o que o planejador vai pedir (c-222: a reserva da oferta, a da linha
        // de confianca quando o comprado ainda nao esta na conta, e a taxa no teto), e o que so o plano sabe (o gas da EVM) desce
        // sozinho na recusa (`LimitNativeShortfall.autoRefit`), como no iOS.
        if fracao >= 1, sell.kind == .native, let rede = sell.chain {
            let reserva = modo == .limite
                ? LimitNativeShortfall.reserveBeforePlan(rede, opensTrustline: LimitNativeShortfall.opensTrustline(buy: buy, held: posicao(buy)?.quantidade))
                : TradeQuote.nativeReserveBeforeQuote(rede)
            parte = parte.subtractingReportingUnderflow(reserva) ?? BigUInt()
        }
        textoDoValor = Fmt.decimalSimples(parte, casas: sell.decimals)
        maxNativo = fracao >= 1 && sell.kind == .native
        limparRecebido()
    }

    private func posicao(_ ativo: Asset?) -> (quantidade: BigUInt, livre: BigUInt)? {
        guard let ativo, let rede = ativo.chain, let carteira else { return nil }
        let saldo = Saldos.shared.saldo(rede, carteira: carteira.id)
        if let item = saldo?.holdings.first(where: { $0.asset.id == ativo.id }) {
            return (item.amount, saldo?.available(item) ?? item.amount)
        }
        if let fora = saldo?.unlisted?.first(where: { $0.asset.id == ativo.id }) { return (fora.amount, fora.amount) }
        return nil
    }

    /// O que ainda falta vender nas ordens abertas do ativo. Editando, o da ordem editada volta a
    /// ser livre: ela sai antes.
    private func travado(_ ativo: Asset) -> BigUInt {
        var preso = Ordens.shared.travado(ativo)
        if let edicao, edicao.sell.id == ativo.id { preso = preso.subtractingReportingUnderflow(edicao.ordem.remainingSell) ?? BigUInt() }
        return preso
    }

    /// O que da para usar do ativo: o saldo menos a reserva da rede (XRP Ledger, Stellar) e menos o
    /// que ainda falta vender nas ordens abertas dele. Na troca imediata tambem: gastar o que uma
    /// ordem aberta ainda vai vender faria a ordem falhar quando o preco chegasse.
    private func livre(_ ativo: Asset?) -> BigUInt {
        guard let ativo, let item = posicao(ativo) else { return BigUInt() }
        return item.livre.subtractingReportingUnderflow(travado(ativo)) ?? BigUInt()
    }

    private var passou: Bool {
        guard let quantidade, let sell else { return false }
        return quantidade > livre(sell)
    }

    private func textoDoSaldo(_ ativo: Asset?) -> String? {
        guard let ativo else { return nil }
        let texto = Fmt.cripto(livre(ativo), casas: ativo.decimals, simbolo: ativo.symbol)
        let saldo: String
        if ativo.id == sell?.id, !travado(ativo).isZero {
            saldo = preencher(Textos.t("Livre %@, o resto em ordens"), texto)
        } else if let item = posicao(ativo), item.quantidade > item.livre {
            saldo = preencher(Textos.t("Disponível %@"), texto)
        } else {
            saldo = preencher(Textos.t("Saldo %@"), texto)
        }
        // O que se vende, antes da primeira leitura das ordens, pode ainda ter parte presa em ordem: a tela desenha o indicador
        // girando depois da linha (`lendoOrdens`), no lugar do texto "lendo ordens abertas" (pedido do dono, 14/12/2026).
        return saldo
    }

    /// Quanto do comprado vale 1 do vendido, pelos precos do app: o sentido da ordem gravada.
    private var precoDeMercado: Double? {
        guard let sell, let buy, let deVenda = Saldos.shared.precoFirme(sell), let deCompra = Saldos.shared.precoFirme(buy), deVenda > 0, deCompra > 0 else { return nil }
        return deVenda / deCompra
    }

    /// Em que sentido o campo do preco le e mostra (pedido do dono, 27/11/2026): pagando com stablecoin ou BNB, e uma
    /// compra, e o preco e o do token comprado, no que se paga (`LimitPriceSide`), como no iOS.
    private var lado: LimitPriceSide {
        guard let sell, let buy else { return .sell }
        return LimitPriceSide.of(sell: sell, buy: buy)
    }

    /// O preco de mercado no sentido do campo.
    private var mercadoNoCampo: Double? {
        guard let taxa = precoDeMercado, taxa > 0 else { return nil }
        return lado == .buy ? 1 / taxa : taxa
    }

    // MARK: Mudar o pedido

    /// Aplica o que o dono mudou. Pedido novo (par, valor, rede ou tolerancia): o aceite do
    /// impacto era do outro, e a cotacao de antes fica na tela so ate a nova chegar.
    func definir(_ mudanca: JSONValue) {
        trava.withLock {
            acompanharCarteira()
            guard etapa == .formulario else { return }
            let antes = chave
            let textosAntes = (textoDoValor, textoDoRecebido, textoDoPreco)
            defer {
                if textoDoValor != textosAntes.0, mudanca["valor"] == nil { versaoDoValor += 1 }
                if textoDoRecebido != textosAntes.1, mudanca["recebe"] == nil { versaoDoRecebido += 1 }
                if textoDoPreco != textosAntes.2, mudanca["preco"] == nil { versaoDoPreco += 1 }
            }
            if let novo = mudanca["modo"]?.stringValue.flatMap(Modo.init(rawValue:)), novo != modo, edicao == nil {
                modo = novo
                // c-222: o "Max" na nativa feito na troca imediata vale de novo com a conta da ordem limite (a linha sob o valor
                // diz que ele ja esta sem a taxa e a reserva).
                if novo == .limite, maxNativo, let sell, sell.kind == .native {
                    aplicarFracao(1, sell)
                    versaoDoValor += 1
                }
                // Outro modo: o recebido digitado era do anterior (o valor a pagar fica), e o preco e o aceite da
                // ordem limite tambem saem: o preco de agora volta pelo `preencherAlvo` (quinta passada de 03/11/2026).
                limparRecebido()
                textoDoPreco = ""
                precoAuto = nil
                precoAceito = nil
                versaoDoPreco += 1
            }
            if let id = mudanca["rede"]?.stringValue, edicao == nil, let rede = TradeEngines.chains.first(where: { $0.id == id }), rede.id != chain?.id {
                reiniciar(rede)
                // Comprando da busca a moeda que a rede nova poe na venda (a nativa): a venda vira a estavel, como no iOS.
                if let compra = mudanca["compra"]?.stringValue, sell?.id == compra {
                    sell = TokenRegistry.tokens.first { $0.chainID == rede.id && $0.isStablecoin && $0.id != compra }
                }
            }
            // Uma moeda que a carteira tem em outra rede leva a troca para la (pedido do dono, 02/11/2026):
            // a rede muda sozinha, e o outro lado volta ao padrao da rede nova sem repetir a escolhida.
            for (chave, vende) in [("vende", true), ("compra", false)] {
                guard let id = mudanca[chave]?.stringValue, edicao == nil, ativoDaLista(id) == nil,
                      let ativo = tidosEmOutrasRedes().first(where: { $0.id == id }), let rede = ativo.chain else { continue }
                reiniciar(rede)
                let estavel = TokenRegistry.tokens.first { $0.chainID == rede.id && $0.isStablecoin && $0.id != ativo.id }
                if vende, buy?.id == ativo.id { buy = estavel ?? .native(rede) }
                if !vende, sell?.id == ativo.id { sell = estavel }
            }
            // Ordem limite: escolher a moeda do outro lado inverte os lados, sem botao de inverter (pedido do dono,
            // 04/11/2026, como no iOS). O valor e o preco eram do sentido anterior: saem, e o preco de agora volta
            // pelo `preencherAlvo`.
            if modo == .limite, edicao == nil,
               (mudanca["vende"]?.stringValue).map({ $0 == buy?.id }) == true || (mudanca["compra"]?.stringValue).map({ $0 == sell?.id }) == true {
                swap(&sell, &buy)
                textoDoValor = ""
                cotacao = nil
                limparRecebido()
                textoDoPreco = ""
                precoAuto = nil
                precoAceito = nil
                versaoDoValor += 1
                versaoDoPreco += 1
            }
            if let id = mudanca["vende"]?.stringValue, edicao == nil, let ativo = ativoDaLista(id), ativo.id != buy?.id {
                sell = ativo
                cotacao = nil
            }
            if let id = mudanca["compra"]?.stringValue, edicao == nil, let ativo = ativoDaLista(id), ativo.id != sell?.id {
                buy = ativo
                cotacao = nil
                // Outra moeda a receber: o recebido digitado era em outra unidade.
                if recebeExato {
                    limparRecebido()
                    if modo == .agora { textoDoValor = "" }
                }
            }
            if mudanca["inverter"]?.boolValue == true, edicao == nil {
                swap(&sell, &buy)
                textoDoValor = ""
                cotacao = nil
                limparRecebido()
                // O preco e o aceite eram do sentido anterior, como no seletor (quinta passada de 03/11/2026).
                textoDoPreco = ""
                precoAuto = nil
                precoAceito = nil
                versaoDoPreco += 1
            }
            if let texto = mudanca["valor"]?.stringValue {
                textoDoValor = String(texto.prefix(40))
                maxNativo = false
                limparRecebido()
            }
            if let fracao = mudanca["fracao"]?.doubleValue, let sell {
                aplicarFracao(fracao, sell)
            }
            if let texto = mudanca["recebe"]?.stringValue {
                if modo == .limite {
                    digitarRecebidoDaOrdem(String(texto.prefix(40)))
                } else {
                    textoDoRecebido = String(texto.prefix(40))
                    recebeExato = true
                }
            }
            // Saiu de "Voce recebe" sem digitar nada: volta a valer o valor de entrada. Na troca
            // imediata, o valor a pagar era do app e sai junto.
            if mudanca["saiuDoRecebe"]?.boolValue == true, recebeExato, textoDoRecebido.isEmpty {
                limparRecebido()
                if modo == .agora { textoDoValor = "" }
            }
            if let bps = mudanca["tolerancia"]?.doubleValue {
                automatica = false
                tolerancia = min(max(Int((bps / 10).rounded()) * 10, 10), 1_000)
            }
            if mudanca["automatica"]?.boolValue == true { automatica = true }
            if let partes = mudanca["partes"]?.boolValue {
                let novo = partes && cotacao?.parts != nil
                // Outra execucao: o aceite da cotacao sem comparacao era da outra, como na rota escolhida.
                if novo != emPartes {
                    semComparacaoAceita = nil
                    semComparacaoCaiu = false
                    abaixoDoMercadoAceito = nil
                    abaixoDoMercadoCaiu = false
                }
                emPartes = novo
            }
            // O aceite do impacto grava o impacto que a tela desenhou, e so na cotacao do pedido de agora: o toque numa
            // cotacao que mudou depois do retrato (impacto maior) nao aceita o numero que o dono nao viu (pentest final de
            // 07/12/2026), como o aceite da cotacao sem comparacao logo abaixo. Desmarcar vale sempre.
            // O aceite da taxa do token grava a taxa desenhada, e so na cotacao do pedido de agora (como o do impacto).
            if let aceita = mudanca["aceitarTaxaDoToken"]?.boolValue {
                if !aceita {
                    taxaAceita = nil
                } else if let taxa = cotacaoAtual?.transferFee, let vista = mudanca["taxaVista"]?.stringValue.flatMap(UInt32.init),
                          vista == taxa.maxBps {
                    taxaAceita = taxa.maxBps
                }
            }
            if let aceita = mudanca["aceitarImpacto"]?.boolValue {
                if !aceita {
                    impactoAceito = nil
                } else if let atual = cotacaoAtual, let impacto = atual.priceImpactPercent,
                          let visto = mudanca["impactoVisto"]?.stringValue.flatMap(Double.init), abs(visto - impacto) < 1e-9 {
                    impactoAceito = impacto
                }
            }
            // O aceite vale para a cotacao do pedido de agora e so com o minimo e o valor a pagar que a tela
            // desenhou: uma recotacao que chegou depois do retrato, ou a cotacao de um pedido que ja mudou, nao leva
            // o aceite (revisao de 05/11/2026).
            // O aviso de que o aceite caiu so sai quando o aceite grava ou o dono desmarca: um toque descartado nao o apaga.
            if let aceita = mudanca["aceitarSemComparacao"]?.boolValue {
                if !aceita {
                    semComparacaoAceita = nil
                    semComparacaoCaiu = false
                } else if let atual = cotacaoAtual, let termos = termosSemComparacao(atual),
                          mudanca["garantidoVisto"]?.stringValue == termos.minimo.decimalString,
                          mudanca["entradaVista"]?.stringValue == atual.amountIn.decimalString {
                    semComparacaoAceita = (par, atual.amountIn, termos.emPartes, termos.minimo)
                    semComparacaoCaiu = false
                }
            }
            // O aceite da cotacao abaixo do preco de mercado: so na cotacao do pedido de agora, com o minimo, o valor a pagar e o
            // desvio que a tela desenhou. Desmarcar vale sempre.
            if let aceita = mudanca["aceitarAbaixoDoMercado"]?.boolValue {
                if !aceita {
                    abaixoDoMercadoAceito = nil
                    abaixoDoMercadoCaiu = false
                } else if let atual = cotacaoAtual, let desvio = atual.belowMarketBps(inParts: emPartes),
                          let novo = TradeBelowMarketAcceptance(pair: chaveAbaixoDoMercado, quote: atual, inParts: emPartes),
                          mudanca["garantidoVisto"]?.stringValue == novo.minimum.decimalString,
                          mudanca["entradaVista"]?.stringValue == atual.amountIn.decimalString,
                          mudanca["desvioVisto"]?.stringValue == String(desvio) {
                    abaixoDoMercadoAceito = novo
                    abaixoDoMercadoCaiu = false
                }
            }
            if let provedor = mudanca["rota"]?.stringValue, let atual = cotacaoAtual,
               let alternativa = atual.alternatives.first(where: { $0.provider == provedor }), let trocada = atual.choosing(alternativa) {
                escolhido = (provedor, par)
                impactoAceito = nil
                taxaAceita = nil
                semComparacaoAceita = nil
                semComparacaoCaiu = false
                abaixoDoMercadoAceito = nil
                abaixoDoMercadoCaiu = false
                cotacao = trocada
            }
            if let texto = mudanca["preco"]?.stringValue {
                // c-213 (como no iOS): o preco mudado depois de o "Max" descer o valor tira o aviso, que era do pedido de antes. O
                // preco nao entra na `chave`, entao o resto do erro do plano segue como antes.
                textoDoPreco = String(texto.prefix(40))
                precoMudou()
            }
            if let percentual = mudanca["percentual"]?.doubleValue { definirAlvo(Int(percentual)) }
            if let aceita = mudanca["aceitarPreco"]?.boolValue { precoAceito = aceita ? chaveDoAceite : nil }
            if let segundos = mudanca["validade"]?.doubleValue, let chain,
               Self.validades(chain).contains(where: { $0.segundos == segundos }) { validade = segundos }
            if mudanca["ateCancelar"]?.boolValue == true, let chain, Self.validades(chain).contains(where: { $0.segundos == nil }) { validade = nil }
            if mudanca["limparErroDoPlano"]?.boolValue == true { erroDoPlano = nil }
            if let novo = mudanca["refazer"]?.boolValue { refazer = novo }
            if let texto = mudanca["livro"]?.stringValue, let novo = LimitOrderVenue(rawValue: texto) { livro = novo }
            preencherAlvo()
            guard chave != antes else { return }
            impactoAceito = nil
            taxaAceita = nil
            semComparacaoAceita = nil
            semComparacaoCaiu = false
            abaixoDoMercadoAceito = nil
            abaixoDoMercadoCaiu = false
            erroDoPlano = nil
            erro = nil
            if !podeCotar {
                cotacao = nil
                chaveDaCotacao = nil
                cotando = false
                if recebeExato, modo == .agora {
                    entradaCalculada = nil
                    resolvendo = false
                    abaixoDoAlvo = false
                }
            } else if recebeExato {
                // O valor a pagar some ate a primeira resposta; nas recotacoes, fica o anterior.
                resolvendo = true
            }
        }
    }

    // MARK: Cotar

    /// Uma rodada de cotacao do pedido `pedida` (a `chave` que a interface viu). A interface chama
    /// de novo a cada 15 s enquanto o pedido nao muda. A resposta de um pedido que ja mudou nao
    /// entra, nem o erro dela.
    func cotar(_ pedida: String) async {
        struct Preparo: @unchecked Sendable {
            let motor: any TradeEngine, carteira: UUID, silenciosa: Bool, chain: Chain, conta: DerivedAccount, sell: Asset, buy: Asset
            let tolerancia: Int, exato: Bool, querido: BigUInt?, quantidade: BigUInt?, partes: Bool, estimativa: BigUInt?
        }
        let preparo = trava.withLock { () -> Preparo? in
            acompanharCarteira()
            guard etapa == .formulario, pedida == chave, podeCotar, let motor, let carteira, let chain, let conta = carteira.account(chain),
                  let sell, let buy else { return nil }
            cotando = true
            erro = nil
            let querido = recebidoQuerido
            return Preparo(motor: motor, carteira: carteira.id, silenciosa: carteira.hasPassphrase, chain: chain, conta: conta, sell: sell, buy: buy,
                           tolerancia: toleranciaAgora(),
                           exato: recebeExato, querido: querido, quantidade: quantidade, partes: emPartes,
                           estimativa: querido.flatMap { estimativa(querido: $0, sell: sell, buy: buy) })
        }
        guard let p = preparo else { return }
        // M3 (17/12/2026): a cotacao leva o endereco da conta: o intervalo da troca, com a carteira ainda escolhida. Sem a licenca,
        // nada sai, e a tela cota de novo na proxima mudanca.
        guard let licenca = await IntervaloDaTroca.shared.licenca(id: p.carteira, silenciosa: p.silenciosa, enquanto: {
            Sessao.shared.fase == .unlocked && Sessao.shared.metadata.selectedWalletID == p.carteira
        }) else {
            trava.withLock {
                guard pedida == chave else { return }
                cotando = false
                resolvendo = false
            }
            return
        }
        defer { IntervaloDaTroca.shared.terminou(licenca) }
        do {
            if p.exato, let querido = p.querido {
                let solucao = try await ExactOutSolver.solve(
                    want: querido, start: p.estimativa, unit: BigUInt.power(of: 10, p.sell.decimals), inParts: p.partes
                ) { valor in
                    try await p.motor.quote(TradeRequest(walletID: p.carteira, chain: p.chain, account: p.conta, sell: p.sell, buy: p.buy,
                                                         amountIn: valor, slippageBasisPoints: p.tolerancia))
                }
                trava.withLock {
                    guard pedida == chave else { return }
                    entradaCalculada = solucao.amountIn
                    if solucao.quote.parts == nil { emPartes = false }
                    cotacao = solucao.quote
                    chaveDaCotacao = chave
                    acertarAceiteSemComparacao()
                    abaixoDoAlvo = !solucao.reached
                }
            } else if let quantidade = p.quantidade {
                // "Em partes" escolhido vai no pedido: a cotacao espera a CoW, que e a escolhida (C4, 08/12/2026).
                let nova = try await p.motor.quote(TradeRequest(walletID: p.carteira, chain: p.chain, account: p.conta, sell: p.sell, buy: p.buy,
                                                                amountIn: quantidade, slippageBasisPoints: p.tolerancia, inParts: p.partes))
                trava.withLock {
                    guard pedida == chave else { return }
                    if nova.parts == nil { emPartes = false }
                    cotacao = comEscolha(nova)
                    chaveDaCotacao = chave
                    acertarAceiteSemComparacao()
                    // "Max" na moeda nativa: o valor desce para deixar a taxa maxima de fora (o plano
                    // recusaria tudo). O valor novo muda a chave, e a tela cota de novo.
                    if maxNativo, let reserva = nova.nativeReserveForMax() {
                        maxNativo = false
                        let ajustado = livre(p.sell).subtractingReportingUnderflow(reserva) ?? BigUInt()
                        if ajustado < quantidade {
                            textoDoValor = Fmt.decimalSimples(ajustado, casas: p.sell.decimals)
                            versaoDoValor += 1
                            cotacao = nil
                            chaveDaCotacao = nil
                        }
                    }
                }
            }
        } catch {
            trava.withLock {
                guard pedida == chave else { return }
                cotacao = nil
                chaveDaCotacao = nil
                if p.exato { entradaCalculada = nil }
                erro = (error as? LocalizedError)?.errorDescription ?? preencher(
                    p.chain.id == "xrpl" ? Textos.t("Nenhum provedor troca %@ por %@ no %@ agora. Tente um valor menor ou outro par.")
                        : Textos.t("Nenhum provedor troca %@ por %@ na %@ agora. Tente um valor menor ou outro par."),
                    p.sell.symbol, p.buy.symbol, p.chain.name
                )
            }
        }
        trava.withLock {
            guard pedida == chave else { return }
            cotando = false
            resolvendo = false
        }
    }

    /// A partida da busca do valor a pagar: a cotacao de agora do mesmo par, ou o preco de
    /// mercado com a tolerancia. Sem nenhum dos dois, o `ExactOutSolver` sonda com uma unidade.
    /// Chamar com a trava.
    private func estimativa(querido: BigUInt, sell: Asset, buy: Asset) -> BigUInt? {
        if let cotacao, cotacao.sell.id == sell.id, cotacao.buy.id == buy.id {
            let recebe = cotacao.minimumOut(inParts: emPartes && cotacao.parts != nil)
            if !recebe.isZero { return ExactOutSolver.ceilDiv(cotacao.amountIn * querido, recebe) }
        }
        guard let taxa = precoDeMercado else { return nil }
        let margem = 1 + Double(toleranciaAgora()) / 10_000
        return Self.unidades(Saldos.decimal(querido, casas: buy.decimals) / taxa * margem, casas: sell.decimals)
    }

    /// Um valor decimal em unidades da rede, arredondado para cima.
    static func unidades(_ valor: Double, casas: Int) -> BigUInt? {
        guard valor.isFinite, valor > 0 else { return nil }
        // O texto sai da conta do app, sempre com ponto: nao e valor digitado e nao passa pelo leitor da regiao (que, no
        // Brasil, recusa "1.5", e a estimativa de partida da busca do valor a pagar sumia).
        let texto = String(format: "%.\(min(casas, 18))f", valor)
        guard let lido = TradeDecimal(texto), lido.scale <= casas else { return nil }
        return lido.mantissa * BigUInt.power(of: 10, casas - lido.scale) + BigUInt(1)
    }

    // MARK: Ordem limite

    /// Os prazos da ordem limite que a rede aceita. Na CoW, de 1 a 30 dias. No XRP Ledger a oferta
    /// pode ir sem prazo de verdade. Na Stellar nao ha prazo nenhum: a oferta fica ate executar ou o
    /// dono cancelar.
    static func validades(_ rede: Chain) -> [(segundos: TimeInterval?, titulo: String)] {
        let dias: [(segundos: TimeInterval?, titulo: String)] = [
            (86_400, Textos.t("1 dia")), (604_800, Textos.t("7 dias")), (2_592_000, Textos.t("30 dias")),
        ]
        switch rede.family {
        case .xrpl: return dias + [(nil, Textos.t("Até cancelar"))]
        case .stellar: return []
        default: return dias
        }
    }

    /// O preco no campo: sem separador de milhar, com seis algarismos que contam, por menor que seja
    /// (o de um token de fracao de centavo nao vira zero).
    static func textoDoPreco(_ valor: Double) -> String {
        guard valor.isFinite, valor > 0 else { return "" }
        let casas = max(2, min(30, 5 - Int(floor(log10(valor)))))
        var texto = String(format: "%.\(casas)f", valor)
        if texto.contains(".") {
            while texto.hasSuffix("0") { texto.removeLast() }
            if texto.hasSuffix(".") { texto.removeLast() }
        }
        return texto.replacingOccurrences(of: ".", with: NumberStyle.current.decimal)
    }

    /// "0,0₄123": quatro zeros ou mais depois da virgula viram um numero pequeno.
    /// So com o texto que o leitor entende, com o decimal da regiao: antes o ponto virava virgula aqui, e o preco colado
    /// "0.0000123", que o leitor recusa no Brasil, aparecia resumido como se tivesse sido entendido (revisao de 08/12/2026,
    /// como no iOS).
    static func zerosCompactos(_ texto: String) -> String? {
        let partes = texto.components(separatedBy: NumberStyle.current.decimal)
        guard partes.count == 2, partes[0].allSatisfy({ $0 == "0" }), !partes[1].isEmpty, partes[1].allSatisfy({ $0.isASCII && $0.isNumber })
        else { return nil }
        let zeros = partes[1].prefix { $0 == "0" }.count
        let resto = partes[1].dropFirst(zeros)
        guard zeros >= 4, !resto.isEmpty else { return nil }
        let subscritos = Array("₀₁₂₃₄₅₆₇₈₉")
        let pequeno = String(zeros).compactMap { $0.wholeNumberValue.map { subscritos[$0] } }
        return "0\(NumberStyle.current.decimal)0" + String(pequeno) + resto.prefix(8)
    }

    /// O minimo da ordem limite em unidades da rede, calculado do preco digitado sem passar pelo
    /// texto formatado. Na venda, valor vendido vezes preco, arredondado para baixo; na compra, valor
    /// pago dividido pelo preco, arredondado para cima (`LimitPriceSide`). Com o recebido digitado,
    /// ele mesmo e o minimo.
    private var minimoDaOrdem: BigUInt? {
        if recebeExato {
            guard let quantidade, !quantidade.isZero, let querido = recebidoQuerido, !querido.isZero else { return nil }
            return querido
        }
        guard let quantidade, !quantidade.isZero, let sell, let buy, let preco = Fmt.lerQuantidade(textoDoPreco, casas: LimitPriceSide.priceScale),
              !preco.isZero else {
            return nil
        }
        // Editando, renovando ou refazendo sem mexer no valor nem no preco: o minimo exato da ordem original.
        if let mantido = minimoMantido, mantido.par == par, mantido.valor == textoDoValor, mantido.preco == textoDoPreco { return mantido.minimo }
        return lado.minimumOut(amountIn: quantidade, price: preco, sellDecimals: sell.decimals, buyDecimals: buy.decimals)
    }

    /// Onde o preco limite fica em relacao ao mercado (auditoria 2, M6). No XRP Ledger e na
    /// Stellar a ordem abaixo do mercado cruza o livro na hora e vai vendendo ate o preco digitado.
    private enum Conferencia { case ok, abaixo(Double), muitoAbaixo(Double), muitoAcima(Double), semMercado }

    private var conferencia: Conferencia {
        guard let minimo = minimoDaOrdem, let quantidade, !quantidade.isZero, let sell, let buy else { return .ok }
        let alvo = Saldos.decimal(minimo, casas: buy.decimals) / Saldos.decimal(quantidade, casas: sell.decimals)
        guard alvo > 0 else { return .ok }
        guard let mercado = precoDeMercado else { return .semMercado }
        let razao = alvo / mercado
        if razao < 0.5 { return .muitoAbaixo((1 - razao) * 100) }
        if razao < 0.98 { return .abaixo((1 - razao) * 100) }
        if razao > 4 { return .muitoAcima(razao) }
        return .ok
    }

    private var precoConfirmado: Bool {
        switch conferencia {
        case .ok, .muitoAcima: return true
        case .muitoAbaixo: return false
        case .abaixo, .semMercado: return precoAceito == chaveDoAceite
        }
    }

    /// O preco de agora no campo, mais `percentual`: na venda acima do mercado, na compra abaixo (o token comprado mais
    /// barato). Os dois esperam um preco melhor que o de agora. Chamar com a trava.
    private func definirAlvo(_ percentual: Int) {
        guard let mercado = mercadoNoCampo else { return }
        let passo = Double(percentual) / 100
        let texto = Self.textoDoPreco(mercado * (lado == .buy ? 1 - passo : 1 + passo))
        textoDoPreco = texto
        precoAuto = percentual == 0 ? texto : nil
        precoMudou()
    }

    /// O preco de agora no campo, se ele esta vazio ou ainda com o que o app preencheu, quando o
    /// par muda ou o preco de mercado chega. Chamar com a trava.
    private func preencherAlvo() {
        let chaveAgora = "\(par)|\(modo.rawValue)|\(precoDeMercado != nil)"
        guard chaveAgora != chaveDoAlvo else { return }
        chaveDoAlvo = chaveAgora
        guard modo == .limite, textoDoPreco.isEmpty || textoDoPreco == precoAuto else { return }
        // Sem o preco de mercado do par novo, o preco que o app preencheu para o par anterior sai do campo, e
        // volta quando o preco chegar: senao o "Voce recebe" seria a conta na moeda de antes com o nome da nova
        // (o BNBFROG por BNB mostrava o valor em USDT, 03/11/2026), como no iOS.
        guard precoDeMercado != nil else {
            if !textoDoPreco.isEmpty {
                textoDoPreco = ""
                precoAuto = nil
                precoMudou()
                versaoDoPreco += 1
            }
            return
        }
        let antes = textoDoPreco
        definirAlvo(0)
        if textoDoPreco != antes { versaoDoPreco += 1 }
    }

    /// "Voce recebe" digitado na ordem limite. Com valor vendido, o preco sai da conta (como na
    /// CoW); sem ele, sai o valor vendido, pelo preco do campo. Chamar com a trava.
    private func digitarRecebidoDaOrdem(_ texto: String) {
        if !recebeExato { deriva = (quantidade?.isZero ?? true) ? .valor : .preco }
        textoDoRecebido = texto
        recebeExato = true
        derivar()
    }

    private func derivar() {
        guard recebeExato, let querido = recebidoQuerido, !querido.isZero, let sell, let buy else { return }
        // Na compra, a conta exata no sentido do campo: o preco por 1 do comprado, para cima; ou o valor a pagar pelo
        // recebido, para baixo. Nenhum dos dois paga mais que o preco do campo.
        if lado == .buy {
            switch deriva {
            case .preco:
                guard let quantidade, !quantidade.isZero,
                      let texto = LimitPriceSide.buyPriceText(amountIn: quantidade, minimumOut: querido, sellDecimals: sell.decimals,
                                                              buyDecimals: buy.decimals, separator: NumberStyle.current.decimal) else { return }
                textoDoPreco = texto
                precoAuto = nil
                versaoDoPreco += 1
            case .valor:
                guard let preco = Fmt.lerQuantidade(textoDoPreco, casas: LimitPriceSide.priceScale),
                      let valor = LimitPriceSide.buyAmountIn(minimumOut: querido, price: preco, sellDecimals: sell.decimals,
                                                             buyDecimals: buy.decimals) else { return }
                textoDoValor = Fmt.decimalSimples(valor, casas: sell.decimals)
                versaoDoValor += 1
            }
            return
        }
        let valorQuerido = Saldos.decimal(querido, casas: buy.decimals)
        switch deriva {
        case .preco:
            guard let quantidade, !quantidade.isZero else { return }
            textoDoPreco = Self.textoDoPreco(valorQuerido / Saldos.decimal(quantidade, casas: sell.decimals))
            precoAuto = nil
            versaoDoPreco += 1
        case .valor:
            // A conta inteira, do preco lido pelo leitor do app: quanto vender para o recebido digitado, para cima.
            guard let preco = precoLido,
                  let valor = LimitPriceSide.sellAmountIn(minimumOut: querido, price: preco, sellDecimals: sell.decimals,
                                                          buyDecimals: buy.decimals) else { return }
            textoDoValor = Fmt.decimalSimples(ExactOutSolver.roundUp(valor), casas: sell.decimals)
            versaoDoValor += 1
        }
    }

    /// O preco mudou (digitado, chip ou o de agora). Se o valor vendido acompanha o recebido
    /// digitado, ele refaz a conta; se era o preco que acompanhava, o recebido volta a sair do preco.
    private func precoMudou() {
        guard recebeExato, modo == .limite else { return }
        if deriva == .valor { derivar() } else {
            limparRecebido()
            versaoDoRecebido += 1
        }
    }

    /// O preco digitado, lido pelo leitor unico do app (`Fmt.lerQuantidade`), com as 36 casas do preco.
    private var precoLido: BigUInt? {
        guard !textoDoPreco.isEmpty, let preco = Fmt.lerQuantidade(textoDoPreco, casas: LimitPriceSide.priceScale), !preco.isZero else { return nil }
        return preco
    }

    /// "Voce recebe" na ordem limite: o minimo exato que vai na ordem, o mesmo numero do motor. Antes a venda mostrava a
    /// conta de uma segunda leitura do preco (ponto flutuante, com o ponto virando virgula): com o preco "3.000", a tela
    /// mostrava 3 e a ordem levava 3.000 (pentest final de 07/12/2026).
    private var recebidoDaOrdem: String {
        guard precoLido != nil, let buy, let minimo = minimoDaOrdem else { return "" }
        return Fmt.agrupado(Saldos.decimal(minimo, casas: buy.decimals), casas: min(buy.decimals, 6), aparar: true)
    }

    // MARK: O botao

    /// O titulo e se o botao principal libera, como o rodape do iOS.
    /// O botao do formulario. Antes da primeira leitura das ordens desta carteira o livre ainda nao as desconta: o botao fica
    /// desligado com o titulo de sempre, e o indicador na linha do saldo diz que esta lendo (pedido do dono, 14/12/2026, como no
    /// iOS; antes o titulo virava "Lendo as ordens abertas"). O "Salvar" de so o refazer grava sem tocar no saldo: liga mesmo antes.
    private var botao: (titulo: String, ligado: Bool) {
        let (titulo, ligado) = botaoDoFormulario
        // Pentest de 15/12/2026, M3 (como no iOS): tambem enquanto a leitura das ordens da rede da venda falha, ate a graca de
        // 20 s; depois o botao liga, com a nota de que as ordens nao foram lidas (`notaDasOrdens`).
        guard ligado, Ordens.shared.pendente(rede: sell?.chainID ?? chain?.id), !(modo == .limite && soRefazer != nil) else { return (titulo, ligado) }
        return (titulo, false)
    }

    private var botaoDoFormulario: (titulo: String, ligado: Bool) {
        guard let motor else { return (Textos.t("Troca indisponível nesta rede"), false) }
        guard let quantidade, !quantidade.isZero else {
            if recebeExato, resolvendo { return (Textos.t("Buscando o melhor preço"), false) }
            return (Textos.t("Digite um valor"), false)
        }
        // Editando e so o "Refazer quando vencer" mudou: gravar nao assina nada nem vai a rede, e o botao "Salvar" liga sempre
        // que a mudanca vale, mesmo com o preco longe do mercado de agora (para ligar ou desligar o refazer), como no iOS. As
        // regras do formulario valido ficam no proprio `soRefazer` (valor, minimo, carteira e rede da ordem).
        if modo == .limite, soRefazer != nil { return (Textos.t("Salvar"), true) }
        // A da 1inch e as gemeas: o Editar so grava o interruptor, e nada mais liga o botao (como no iOS).
        if modo == .limite, edicao?.editaSoRefazer == true { return (Textos.t("Salvar"), false) }
        if passou { return (preencher(Textos.t("Saldo de %@ insuficiente"), sell?.symbol ?? ""), false) }
        if modo == .limite {
            if case .muitoAbaixo = conferencia {
                return (lado == .buy ? Textos.t("Preço muito acima do mercado") : Textos.t("Preço muito abaixo do mercado"), false)
            }
            // Sem livro que negocie o par (`suporteDosLivros`), nao ha ordem a revisar: o aviso na tela diz por que.
            // Editando e so o "Refazer quando vencer" mudou: o botao diz o que faz (grava, sem cancelar nem assinar), como no iOS.
            // A resposta dos livros ainda a caminho, com o comprado fora da lista ou da lista com taxa: espera (15/12/2026,
            // como no iOS).
            return (edicao != nil ? Textos.t("Revisar a mudança") : Textos.t("Revisar ordem"),
                    motor.supportsLimitOrders && minimoDaOrdem != nil && precoConfirmado && !opcoesDeLivro.isEmpty
                        && !suporteEsperado)
        }
        guard let atual = cotacaoAtual, !cotando || cotacao != nil else { return (Textos.t("Buscando o melhor preço"), false) }
        // Sem comparacao, so com o aceite, tambem em partes (pedido do dono, 05/11/2026).
        // Abaixo do preco de mercado (acima de 5%): so com o aceite (decisao do dono em 08/12/2026).
        let semAceite = (atual.unanchored && !aceitouSemComparacao) || !aceitouAbaixoDoMercado
        if emPartes, atual.parts != nil { return (Textos.t("Revisar troca em partes"), !semAceite) }
        // Impacto a partir de 5% e, desde 09/12/2026 (decisao do dono), tambem a partir de 15%: so com o aceite, como no iOS.
        // Antes, a partir de 15% o botao dizia "Impacto no preço alto demais" e ficava apagado.
        let nivel = PriceImpact.level(atual.priceImpactPercent)
        let titulo = atual.needsApproval ? preencher(Textos.t("Autorizar %@ e trocar"), sell?.symbol ?? "") : Textos.t("Revisar troca")
        return (titulo, (nivel.needsAcceptance ? aceitouImpacto : true) && !semAceite && aceitouTaxa)
    }

    // MARK: Revisar

    /// Congela o pedido e monta o plano: o motor recota, valida e simula de novo. O plano que nao
    /// sai volta para o formulario com o erro.
    func revisar(automatico: Bool = false) async {
        let numero = trava.withLock { () -> Int? in
            acompanharCarteira()
            // c-222: o toque do dono comeca a conta da descida automatica do "Max"; a revisao refeita por ela, nao.
            if !automatico { reajustouNoToque = false }
            erroDoPlano = nil
            // So o "Refazer quando vencer" mudou: o botao liga para "troca.salvarRefazer", nunca para uma revisao que pularia as
            // regras do preco (o "Salvar" liga sem elas).
            // A da 1inch e as gemeas: a revisao cancelaria so uma ordem e criaria outra so na CoW. Nunca sai daqui (o botao ja
            // fica apagado; esta e a segunda trava, como no iOS).
            guard etapa == .formulario, soRefazer == nil, edicao?.editaSoRefazer != true, botao.ligado, let carteira, !carteira.isWatchOnly,
                  let chain, let conta = carteira.account(chain),
                  let sell, let buy, let quantidade, !quantidade.isZero else { return nil }
            switch modo {
            case .agora:
                guard let cotada = cotacaoAtual, cotada.amountIn == quantidade, cotada.sell.id == sell.id, cotada.buy.id == buy.id else { return nil }
                let partes = emPartes && cotada.parts != nil
                var pedido = TradeRequest(walletID: carteira.id, chain: chain, account: conta, sell: sell, buy: buy, amountIn: quantidade,
                                          slippageBasisPoints: toleranciaAgora(), inParts: partes,
                                          acceptsUnanchored: cotada.unanchored && aceitouSemComparacao)
                pedido.acceptedTransferFeeBps = taxaAceita
                pedido.acceptedBelowMarketBps = cotada.belowMarketBps(inParts: partes) != nil && aceitouAbaixoDoMercado ? abaixoDoMercadoAceito?.deviationBps : nil
                // O impacto aceito na faixa vermelha (a partir de 15%): o motor confere no plano, contra a cotacao e a recotacao.
                pedido.acceptedPriceImpactBps = PriceImpact.acceptedBps(accepted: impactoAceito, current: cotada.priceImpactPercent)
                operacao = .troca(pedido, cotada)
                cancelarAntes = nil
            case .limite:
                guard let minimo = minimoDaOrdem else { return nil }
                operacao = .limite(LimitOrderRequest(walletID: carteira.id, chain: chain, account: conta, sell: sell, buy: buy, amountIn: quantidade,
                                                     minimumOut: minimo, validFor: validade, venue: livroValido))
                // Editando: a revisao cancela a ordem atual antes de criar esta, e so pela carteira dela.
                if let edicao, edicao.carteira != carteira.id { return nil }
                cancelarAntes = edicao.flatMap { $0.ordem.chain.id == chain.id ? ($0.ordem, $0.via) : nil }
            }
            ativosDaRevisao = (sell, buy)
            valorEmMoeda = Saldos.shared.preco(sell).map { Saldos.decimal(quantidade, casas: sell.decimals) * $0 }
            return comecarRevisao()
        }
        guard let numero else { return }
        avisar()
        await montar(numero)
    }

    /// Editando: a ordem da tela e exatamente a aberta, e so o "Refazer quando vencer" mudou (`LimitRenewOnlyEdit.change`, a
    /// mesma regra do iOS, pelos valores em unidades da rede). A renovacao nao entra: ela muda o prazo. nil: a edicao segue como
    /// sempre. Chamar com a trava.
    private var soRefazer: LimitRenewOnlyEdit.Change? {
        guard modo == .limite, let edicao, !renovacao, let carteira, !carteira.isWatchOnly, edicao.carteira == carteira.id,
              let chain, let conta = carteira.account(chain), let sell, let buy, let quantidade, let minimo = minimoDaOrdem else { return nil }
        // O livro e o da ordem aberta (a edicao nao mostra o seletor): nas duas com a irma da 1inch, senao o dela. Os registros
        // das gemeas e da ordem da 1inch sao os de agora (a lista os atualiza a cada leitura), como no iOS.
        let pedido = LimitOrderRequest(walletID: carteira.id, chain: chain, account: conta, sell: sell, buy: buy, amountIn: quantidade,
                                       minimumOut: minimo, validFor: validade,
                                       venue: LimitRenewOnlyEdit.venue(of: edicao.ordem, sibling: edicao.irma))
        return LimitRenewOnlyEdit.change(order: edicao.ordem, request: pedido, shownValidFor: prazoDaEdicao,
                                         wasRenewing: Renovacoes.renova(edicao.ordem.id), renew: refazer && podeRefazer,
                                         sibling: edicao.irma,
                                         twins: Ordens.gemeas().filter { $0.walletID == carteira.id && $0.chainID == chain.id },
                                         oneInchRecords: Ordens.registrosUmInch().filter { $0.walletID == carteira.id && $0.chainID == chain.id })
    }

    /// "troca.salvarRefazer": so o "Refazer quando vencer" da ordem em edicao mudou. Grava ou tira o registro dela, sem rede,
    /// sem taxa e sem assinatura; a tela mostra o aviso (`salvo`) e fecha. A gravacao recusada fica no formulario, e nada muda.
    func salvarRefazer() {
        let mudanca = trava.withLock { () -> LimitRenewOnlyEdit.Change? in
            acompanharCarteira()
            erroDoPlano = nil
            salvo = nil
            guard etapa == .formulario, botao.ligado else { return nil }
            return soRefazer
        }
        guard let mudanca else { return }
        // O aviso do fim do prazo segue a regra do envio: a carteira com passphrase fica sem ele.
        let avisar = Sessao.shared.metadata.selectedWallet?.hasPassphrase == false
        do {
            try Renovacoes.mudarSoRefazer(mudanca, avisar: avisar)
        } catch {
            trava.withLock { erroDoPlano = Textos.t("Não foi possível salvar agora. Tente de novo.") }
            return
        }
        trava.withLock { salvo = LimitRenewOnlyEdit.saved(mudanca) }
    }

    /// Cancelar uma ordem aberta: a revisao do cancelamento, sem formulario.
    func cancelar(_ ordem: OpenOrder) async {
        let numero = trava.withLock { () -> Int? in
            acompanharCarteira()
            guard etapa == .formulario, carteira?.isWatchOnly == false, let via = Ordens.maisSeguro(ordem.cancellations) else { return nil }
            operacao = .cancelar(ordem, via)
            cancelarAntes = nil
            ativosDaRevisao = (Ordens.resolver(ordem.sellAssetID, listado: ordem.sell, rede: ordem.chain),
                               Ordens.resolver(ordem.buyAssetID, listado: ordem.buy, rede: ordem.chain))
            valorEmMoeda = nil
            return comecarRevisao()
        }
        guard let numero else { return }
        avisar()
        await montar(numero)
    }

    /// Retirar uma autorizacao (tela Autorizacoes ou o cartao da troca que falhou): a revisao e a assinatura da troca.
    /// Retomar a troca de ordem cujo cancelamento a rede provou (M4, como no iOS): a revisao da ordem nova direto na etapa 2,
    /// com as referencias do cancelamento vindas do registro. Todas as conferencias de hoje sao refeitas no plano (suporte do
    /// par, prova de que a antiga nao executou, saldo, autorizacao, preco). Nada e criado nem assinado sem o dono.
    func retomar(_ registro: LimitRenewal) async {
        let numero = trava.withLock { () -> Int? in
            acompanharCarteira()
            guard etapa == .formulario, let carteira, !carteira.isWatchOnly, carteira.id == registro.walletID,
                  let substituicao = registro.replacement, let rede = Chain.all.first(where: { $0.id == registro.chainID }),
                  let conta = carteira.account(rede), let antiga = LimitReplacements.oldOrder(registro, chain: rede),
                  let venda = Ordens.resolver(registro.sellAssetID, listado: TokenRegistry.tokens.first { $0.id == registro.sellAssetID }, rede: rede),
                  let compra = Ordens.resolver(registro.buyAssetID, listado: TokenRegistry.tokens.first { $0.id == registro.buyAssetID }, rede: rede)
            else { return nil }
            // "Renovar todas" em lote (14/12/2026, pedido do dono, como no iOS): a antiga da CoW cancelada FORA DA CADEIA so e
            // trocada por uma ordem na CoW (o motor recusa a outra), e a gemea do lote volta gemea, com o prazo exato da que
            // ficou (`twinOf`), nunca 30 dias.
            let foraDaCadeia = substituicao.oldVenue != .oneInch
                && (substituicao.cowCancelOffchainAt != nil || substituicao.cowOffchainBatch == true)
            if foraDaCadeia, registro.book == .oneInch { return nil }
            var pedido = LimitOrderRequest(
                walletID: carteira.id, chain: rede, account: conta, sell: venda, buy: compra, amountIn: registro.amountIn,
                minimumOut: registro.minimumOut, validFor: registro.validFor == CoWProtocol.untilCancelledValidity ? nil : registro.validFor,
                venue: registro.book)
            // Pentest de 15/12/2026, L6 (como no iOS): o registro de antes da A3: a ordem nova sai na CoW com 30 dias, separada.
            let separa = RenewBatchDriver.unpairs(substituicao, venue: registro.book)
            if separa {
                pedido = LimitOrderRequest(walletID: carteira.id, chain: rede, account: conta, sell: venda, buy: compra,
                                           amountIn: registro.amountIn, minimumOut: registro.minimumOut, validFor: RenewBatchPlanner.validFor,
                                           venue: registro.book)
            } else if let gemea = substituicao.twinOf {
                pedido = LimitOrderRequest(walletID: carteira.id, chain: rede, account: conta, sell: venda, buy: compra,
                                           amountIn: registro.amountIn, minimumOut: registro.minimumOut, validFor: nil, venue: registro.book)
                pedido.twinOf = registro.book == .oneInch ? .cow(uid: gemea) : .oneInch(hash: gemea)
            }
            operacao = .limite(pedido)
            cancelarAntes = (antiga, .onchain)
            refazer = substituicao.renewLimit == true
            substitui = substituicao.oldOrderID
            ativosDaRevisao = (venda, compra)
            valorEmMoeda = nil
            let numero = comecarRevisao()
            cancelou = true
            // Pentest de 15/12/2026, F3 (como no iOS): o aviso ANTES de assinar, e a marca de "as duas podem executar" obrigatoria.
            if separa {
                separada = (RenewBatchDriver.unpairsBeforeSigning,
                            RenewBatchDriver.unpairedAcknowledgement(amountIn: registro.amountIn, sell: venda))
            }
            cancelamentosCoWEnviados = substituicao.cowCancel.map { [$0] } ?? []
            cancelamentosEnviados = substituicao.oneInchCancel.map { [$0] } ?? []
            return numero
        }
        guard let numero else { return }
        avisar()
        await montar(numero)
    }

    /// "Criar também na 1inch" / "Criar também na CoW" (pedido do dono, 14/12/2026, como no iOS): a gemea, no outro livro, de
    /// uma ordem aberta num livro so, com a mesma venda, o mesmo minimo e o mesmo prazo (`LimitTwinOffer.request`). Direto na
    /// revisao, sem formulario: nada a mudar. O motor confere a ordem que ja existe ao montar (`planLimitOrder`, `twinOf`) e
    /// devolve o motivo pelo caminho de erro de sempre. Sem "Refazer quando vencer": a ordem que ja existe pode ter o dela.
    func criarGemea(_ ordem: OpenOrder, carteira dona: UUID) async {
        // A ordem so da 1inch: o que a CoW diz do par agora, na variante que diz `nil` sem resposta (sem resposta, sem pedido).
        var suporte: LimitOrderPairSupport?
        if ordem.venue == .oneInch, let venda = ordem.sell, let compra = ordem.buy, let motor = TradeEngines.engine(for: ordem.chain) {
            suporte = await motor.limitOrderSupportIfAnswered(sell: venda, buy: compra)
        }
        let numero = trava.withLock { () -> Int? in
            acompanharCarteira()
            guard etapa == .formulario, let carteira, !carteira.isWatchOnly, carteira.id == dona, let conta = carteira.account(ordem.chain)
            else { return nil }
            let registros = Ordens.registrosUmInch().filter { $0.walletID == carteira.id && $0.chainID == ordem.chain.id }
            guard let pedido = LimitTwinOffer.request(for: ordem, walletID: carteira.id, account: conta, canSign: !carteira.isWatchOnly, cold: false,
                                                      cowSupport: suporte, oneInchRecords: registros, backgroundWatch: !carteira.hasPassphrase)
            else { return nil }
            operacao = .limite(pedido)
            cancelarAntes = nil
            refazer = false
            substitui = nil
            ativosDaRevisao = (pedido.sell, pedido.buy)
            valorEmMoeda = Saldos.shared.preco(pedido.sell).map { Saldos.decimal(pedido.amountIn, casas: pedido.sell.decimals) * $0 }
            return comecarRevisao()
        }
        guard let numero else { return }
        avisar()
        await montar(numero)
    }

    /// Chamar com a trava.
    private func comecarRevisao() -> Int {
        cancelou = false
        horaDaTroca = nil
        tentativaConferida = nil
        faseAConcluida = false
        plano = nil
        erroDaRevisao = nil
        falhaDaMontagem = nil
        ids = []
        assinadoIncerto = nil
        detalheIncerto = nil
        motivoDaRecusa = nil
        notasDaRecusa = []
        ordemRecusada = nil
        tituloDaRecusa = nil
        abaixoNaEdicao = nil
        aceitouAbaixoNaEdicao = false
        notaDaEnviada = nil
        situacao = .pending
        situacoes = [:]
        parcial = false
        andamento = nil
        semAndamento = false
        progresso = nil
        salvo = nil
        separada = nil
        rodada += 1
        etapa = .montando
        return rodada
    }

    /// Monta de novo depois de o plano nao sair (o tentar de novo da revisao).
    func remontar() async {
        let numero = trava.withLock { () -> Int? in
            guard etapa == .montando, falhaDaMontagem != nil else { return nil }
            falhaDaMontagem = nil
            return rodada
        }
        guard let numero else { return }
        avisar()
        await montar(numero)
    }

    // MARK: A carteira da edicao (M1 das auditorias de 17/12/2026)

    /// Na edicao (o cancelamento da antiga em curso ou feito), a carteira e a da ordem, e nao a escolhida. Com outra escolhida (a
    /// com passphrase, por exemplo) ou o app travado, NADA mais da montagem sai (a poda, a conferencia, as provas do cancelamento,
    /// o plano levariam o endereco de uma junto com a ordem da outra): a revisao fica com o aviso e o "Tentar de novo", que monta
    /// na volta para a carteira da ordem. Conferido no comeco e depois de CADA espera da montagem (`donaAberta`), e as esperas
    /// longas do Kit (as provas do cancelamento, de 13 a 40 minutos, e a confirmacao do cancelamento) conferem antes de cada
    /// pergunta a rede (`stillWanted`, Kit 3b0c1aa0, com `aindaQuerida`).
    private struct ForaDaDona: Error {}

    /// Chamar com a trava.
    private func donaDaEdicao() -> UUID? {
        switch atual {
        case .limite(let pedido)?: return pedido.walletID
        case .troca(let pedido, _)?: return pedido.walletID
        case .cancelar?: return edicao?.carteira ?? carteiraID
        case nil: return nil
        }
    }

    /// Chamar com a trava. A edicao com a carteira da ordem fora (outra escolhida, ou travado).
    private var edicaoLonge: Bool {
        guard cancelou || cancelarAntes != nil else { return false }
        guard Sessao.shared.fase == .unlocked, let dona = donaDaEdicao(), carteira?.id == dona else { return true }
        return false
    }

    /// A montagem `numero` segue (fora da edicao, sempre). Com a carteira da edicao longe: o aviso entra (so nesta montagem,
    /// ainda montando), a tela recebe, e false.
    private func donaAberta(_ numero: Int) -> Bool {
        let longe = trava.withLock { () -> Bool in
            guard edicaoLonge else { return false }
            if rodada == numero, etapa == .montando {
                let nome = donaDaEdicao().flatMap { id in Sessao.shared.metadata.wallets.first { $0.id == id }?.name }
                falhaDaMontagem = cancelou
                    ? nome.map { preencher(Textos.t("Volte para a carteira %@ para criar a ordem nova."), $0) }
                        ?? Textos.t("Volte para a carteira desta ordem para criar a ordem nova.")
                    : Textos.t("Esta ordem é de outra carteira. Volte para ela para mudar a ordem.")
            }
            return true
        }
        if longe { avisar() }
        return !longe
    }

    private func exigirDona(_ numero: Int) throws {
        guard donaAberta(numero) else { throw ForaDaDona() }
    }

    /// O `stillWanted` das esperas do cancelamento (`CancellationWait`, Kit 3b0c1aa0): falso com a carteira da edicao longe (outra
    /// escolhida, ou travado), e a espera para antes da proxima pergunta a rede. Le a trava so pelo tempo da leitura (nunca
    /// atravessa um await, nem e chamado com ela). Fora da edicao, sempre verdadeiro.
    private var aindaQuerida: @Sendable () async -> Bool {
        { [weak self] in
            guard let self else { return false }
            return self.trava.withLock { !self.edicaoLonge }
        }
    }

    /// Revisao das trocas do Android de 18/12/2026, item 1: a etapa 2 sem o registro da troca (outro caminho o tirou, e pode ter
    /// criado a ordem nova). Nada foi enviado por esta revisao, e o dono confere antes de criar outra a mao.
    private static var registroDaTrocaSaiu: String {
        Textos.t("Nada foi enviado.") + " " + Textos.t("Confira em Ordens abertas e na Atividade antes de criar outra.")
    }

    /// Auditoria 8 de 18/12/2026, item 3 (como o `checkEarlierAttempts` do iOS e o `LimitRenewalCenter.earlierAttempts`): a etapa
    /// 2 de uma troca cujo registro tem tentativas anteriores (de outra tela, do lote, de um envio que ficou incerto, do app
    /// fechado no meio) so segue com a ausencia delas provada na rede, ANTES de assinar: `.absent` lido pelo menos
    /// `RenewBatchDriver.presenceAfterAttempt` depois da ultima tentativa gravada, e de novo `.absent`
    /// `RenewBatchDriver.presenceRecheck` depois. `.exists` em qualquer leitura: a ordem nova ja saiu, o registro sai como criado
    /// (so com os ids confirmados um a um), a revisao diz isso, e nada e montado nem assinado. O resto: nada sai, e a revisao
    /// oferece conferir de novo. A mesma tentativa ja conferida (ou anotada) por esta revisao nao e lida de novo (o plano vencido
    /// e montado de novo, por exemplo). Dentro da montagem: a licenca do intervalo da troca dela conta as leituras, e a carteira
    /// da ordem aberta e conferida depois de cada espera (`exigirDona`). Devolve se a montagem segue.
    private func conferirTentativasAnteriores(_ numero: Int, antiga: String, pedido: LimitOrderRequest, motor: any TradeEngine,
                                              conta: DerivedAccount, registros: [OneInchOrderRecord]) async throws -> Bool {
        // I1 da auditoria 9: outra instancia com um envio em voo desta antiga (a etapa 2 que anotou a tentativa e espera a
        // autorizacao confirmar antes do livro, mesmo com a tela dela ja fechada): nada e lido nem montado aqui ate ele terminar.
        if Self.antigasEnviando(exceto: instancia).contains(antiga.lowercased()) { throw SendEngineError.message(LimitReplacements.inProgress) }
        let id = LimitRenewal.replacementPrefix + antiga
        var gravada = Sessao.shared.metadata.limitRenewals?.first { $0.orderID == id }?.replacement
        // Revisao das trocas do Android de 18/12/2026, item 1: a etapa 2 sem o registro da troca. Ele e gravado antes de a etapa 1
        // sair, entao aqui so falta se outro caminho o tirou (a pergunta da raiz criou a ordem nova, o lote, o "Desistir", a
        // leitura das trocas que achou a nova criada ou a antiga executada). Antes isso contava como "nenhuma tentativa anterior":
        // o plano era montado e assinado, nada saia, e o texto mandava montar a ordem de novo, o que a mao criava uma segunda.
        // Agora para aqui, antes de qualquer plano ou assinatura, com o que conferir. Travado ou com outra carteira escolhida, a
        // lista lida vem vazia e nao quer dizer nada: o aviso de voltar para a carteira da ordem (`exigirDona`), e so depois a
        // leitura de novo.
        if gravada == nil {
            // Auditoria de 6711aa6f: a vez (destravado, com a carteira da ordem escolhida) e o travar de antes da conferencia. O
            // travar entre ela e a leitura abaixo esvazia os metadados (`Sessao.travar`), e a leitura vazia virava a recusa final
            // com o registro intacto no disco; a troca de carteira no meio, idem.
            let vez = Sessao.shared.vez(de: pedido.walletID)
            let epoca = Sessao.shared.epocaAtual
            try exigirDona(numero)
            gravada = Sessao.shared.metadata.limitRenewals?.first { $0.orderID == id }?.replacement
            guard gravada != nil else {
                // A falta so vale lida com o app destravado, sem travar nem troca de carteira desde a conferencia, e com a carteira
                // da ordem ainda escolhida. Senao, o aviso de voltar para a carteira da ordem; ja de volta, o "Tentar de novo"
                // (`montar`, `ForaDaDona`), que le o registro de novo.
                guard Sessao.shared.aindaNa(vez), Sessao.shared.epocaAtual == epoca else {
                    try exigirDona(numero)
                    throw ForaDaDona()
                }
                trava.withLock {
                    guard rodada == numero, etapa == .montando else { return }
                    plano = nil
                    motivoDaRecusa = Self.registroDaTrocaSaiu
                    notasDaRecusa = []
                    ordemRecusada = nil
                    tituloDaRecusa = Textos.t("A ordem nova não foi criada")
                    etapa = .recusada
                }
                avisar()
                return false
            }
        }
        let chave = gravada.map(LimitReplacements.absenceKey) ?? ""
        let anteriores = gravada?.attemptedOrderIDs ?? []
        let jaConferida = trava.withLock { () -> Bool in
            guard rodada == numero, etapa == .montando else { return false }
            if tentativaConferida == chave { return true }
            guard anteriores.isEmpty else { return false }
            tentativaConferida = chave
            return true
        }
        if jaConferida { return true }
        // L1 da auditoria 9: o que o fim de uma ordem enviada usa (`transmitir`), lido antes das leituras.
        let (renova, velha) = trava.withLock { (refazer && Self.podeRefazer(pedido) && pedido.twinOf == nil, substitui) }
        let avisosDeOrdem = Sessao.shared.metadata.wallets.first(where: { $0.id == pedido.walletID })?.hasPassphrase == false
        let epocaDosAvisos = Vigias.epocaAgora
        let incerta = SendEngineError.message(
            Textos.t("Não deu para confirmar na rede se a tentativa anterior criou a ordem nova. Nada foi enviado; confira de novo daqui a pouco."))
        guard trava.withLock({ () -> Bool in
            guard rodada == numero, etapa == .montando else { return false }
            conferindoTentativas = true
            return true
        }) else { return false }
        avisar()
        defer {
            trava.withLock { conferindoTentativas = false }
            avisar()
        }
        func ler(_ ids: [String]) async throws -> OrderPresence {
            try exigirDona(numero)
            let lida = await motor.orderPresence(ids: ids, account: conta, oneInchRecords: registros)
            try exigirDona(numero)
            return lida
        }
        var existe = false
        let antesDaLeitura = Date()
        switch try await ler(anteriores) {
        case .exists: existe = true
        case .unknown: throw incerta
        case .absent:
            // Antes do prazo da ultima tentativa gravada, a API da ordem recem-enviada ainda pode nao mostra-la.
            if let tentada = gravada?.attemptedAt, antesDaLeitura < tentada.addingTimeInterval(RenewBatchDriver.presenceAfterAttempt) {
                throw incerta
            }
            // I5 da auditoria 9: a espera cancelada nao vira duas leituras seguidas; nada e montado.
            do { try await Task.sleep(for: RenewBatchDriver.presenceRecheck) } catch { throw incerta }
            guard trava.withLock({ rodada == numero && etapa == .montando }) else { return false }
            switch try await ler(anteriores) {
            case .exists: existe = true
            case .unknown: throw incerta
            case .absent: break
            }
        }
        guard existe else {
            return trava.withLock { () -> Bool in
                guard rodada == numero, etapa == .montando else { return false }
                tentativaConferida = chave
                return true
            }
        }
        // So os ids que existem, lidos um a um (como o lote e o iOS): os de uma tentativa ausente nao viram a ordem nova. A leitura
        // junta disse que existe e nenhum confirmou sozinho: incerta (nada fecha, e a proxima conferencia le tudo de novo).
        var confirmados: [String] = []
        for tentativa in anteriores {
            if try await ler([tentativa]) == .exists { confirmados.append(tentativa) }
        }
        guard !confirmados.isEmpty else { throw incerta }
        Renovacoes.fecharComoCriada(antiga: antiga, novas: confirmados)
        // L1 da auditoria 9 (como o `finishCreated` do iOS): o fim de uma ordem enviada. O registro de refazer da antiga e o aviso
        // dele saem; o "Refazer quando vencer" da nova entra so com um UID da CoW so (o `renewalPlan` do iOS: sem o plano assinado,
        // nunca a da 1inch nem a nas duas); os avisos de 24 horas e de executada acompanham a nova.
        if let velha { Renovacoes.esquecer(velha) }
        if confirmados.count == 1, let uid = confirmados.first, let bytes = Hex.decode(uid), bytes.count == CoWProtocol.uidLength,
           let vence = CoWProtocol.validTo(ofUID: bytes) {
            if renova, pedido.venue == .cow { Renovacoes.registrar([uid], plano: nil, pedido: pedido, avisar: avisosDeOrdem, epoca: epocaDosAvisos) }
            if avisosDeOrdem {
                VigiaDeOrdens.acompanhar(id: uid, rede: pedido.chain, venceEm: Date(timeIntervalSince1970: TimeInterval(vence)), epoca: epocaDosAvisos)
            }
        }
        trava.withLock {
            guard rodada == numero, etapa == .montando else { return }
            plano = nil
            motivoDaRecusa = Textos.t("Uma tentativa anterior criou a ordem nova. Confira em Ordens abertas e na Atividade.")
            notasDaRecusa = []
            ordemRecusada = nil
            tituloDaRecusa = Textos.t("A ordem nova já tinha sido criada")
            etapa = .recusada
        }
        avisar()
        return false
    }

    private func montar(_ numero: Int) async {
        // c-222: a descida automatica do "Max" pede a revisao de novo, fora da trava.
        var revisarDeNovo = false
        let preparo = trava.withLock { () -> (Operacao, WalletMeta)? in
            guard rodada == numero, etapa == .montando, let atual, !edicaoLonge else { return nil }
            return carteira.map { (atual, $0) }
        }
        // A edicao com a carteira da ordem fora: o aviso e o "Tentar de novo" (antes, travado na espera do cancelamento, a edicao
        // ficava em "montando" para sempre).
        guard donaAberta(numero) else { return }
        guard let (operacao, carteira) = preparo else { return }
        // F7 da auditoria 5 (18/12/2026): o plano le a rede com o endereco desta carteira. Toda montagem (revisar, cancelar, o
        // "Tentar de novo", a retomada, a etapa 2 da edicao, o plano vencido) passa pelo intervalo da troca, fora da trava desta
        // troca: logo depois de uma carteira com passphrase (ou abrindo uma), espera o intervalo e conta como trafego dela. Entre
        // duas sem passphrase, nada espera. A licenca vale a montagem inteira.
        let dona = carteira.id
        guard let licenca = await IntervaloDaTroca.shared.licenca(carteira, enquanto: { [weak self] in
            guard let self, Sessao.shared.fase == .unlocked, Sessao.shared.metadata.selectedWalletID == dona else { return false }
            return self.trava.withLock { self.rodada == numero && self.etapa == .montando && !self.edicaoLonge }
        }) else {
            // Parou na espera: a carteira mudou, travou, ou esta montagem saiu. Na edicao, o aviso de voltar para a carteira da
            // ordem; fora dela, a revisao ainda montando fica com o "Tentar de novo", e nao parada.
            guard donaAberta(numero) else { return }
            trava.withLock {
                guard rodada == numero, etapa == .montando, falhaDaMontagem == nil else { return }
                falhou(Textos.t("Não foi possível montar agora. Tente de novo."))
            }
            avisar()
            return
        }
        defer { IntervaloDaTroca.shared.terminou(licenca) }
        let rede = operacao.rede
        guard let motor = TradeEngines.engine(for: rede), let conta = carteira.account(rede) else {
            trava.withLock { falhou(Textos.t("Esta carteira não tem conta nesta rede.")) }
            return
        }
        // A rede da conta conferida de novo antes, como o Receber a cada abertura: a compra chegaria nesta conta (15/11/2026, e a
        // revisao de seguranca), como no iOS. Numa EVM, tambem as outras EVM marcadas, como o Receber e a ponte.
        // Corre junto com a poda e o plano (C6, 08/12/2026) e e esperada antes de a revisao aparecer, como no iOS.
        var conferencia: Task<Void, Never>?
        if !operacao.cancela, !carteira.isWatchOnly {
            if rede == .tron {
                let tarefa = Sessao.shared.conferirTron(carteira.id)
                conferencia = Task { _ = await tarefa.value }
            } else {
                let marcadas = rede.family == .evm ? Set((carteira.foreignControl ?? [:]).keys.filter { Chain.find($0)?.family == .evm }) : []
                let tarefa = Sessao.shared.conferirControle(carteira.id, redes: marcadas.union([rede.id]))
                conferencia = Task { _ = await tarefa.value }
            }
        }
        // A fila de nonces EVM desta conta, sem o que a rede ja confirmou, entra no pedido: o
        // planejador sabe o que este aparelho ja transmitiu.
        await FilaDeNonces.podar(carteira: carteira.id, rede: rede, endereco: conta.address)
        guard donaAberta(numero) else { return }
        // A fila e lida DEPOIS de cada espera, na hora de montar (revisao final de 08/12/2026, A1, como no iOS): a copia lida
        // antes da espera automatica saia velha quando a poda tirava, no meio da espera, uma transacao descartada, e o
        // planejador devolvia o nonce seguinte com um buraco (a transacao ficava presa e podia executar tarde).
        // `depoisDeEspera`: houve espera longa depois da ultima poda (a prova do cancelamento), e a fila e podada de novo.
        func filaAgora(depoisDeEspera: Bool = false) async throws -> PendingNonceQueue? {
            if depoisDeEspera {
                try exigirDona(numero)
                await FilaDeNonces.podar(carteira: carteira.id, rede: rede, endereco: conta.address)
                try exigirDona(numero)
            }
            return FilaDeNonces.fila(Sessao.shared.metadata, carteira: carteira.id, rede: rede, endereco: conta.address)
        }
        // Uma transacao anterior desta conta que a rede ainda nao viu, ou que tira o mesmo ativo e ainda nao
        // confirmou: o plano pularia o nonce dela, ou leria o saldo de antes dela (auditoria de 03/11/2026).
        // A transacao nao vista so pesa no plano com transacao na cadeia: conferida de novo depois de montar.
        // A fila segurando: a revisao confere sozinha, de 5 em 5 segundos por ate um minuto, e segue quando a conta solta
        // (revisao de 08/12/2026, como o envio e o iOS). Antes o dono via o texto e tinha de tocar de novo, minutos depois
        // de uma troca ja confirmada. Passado o minuto, o aviso volta para o formulario, e o nucleo continua conferindo a
        // cada 10 segundos e apaga o aviso quando a conta solta (`vigiarFila`).
        // c-220, regra do dono de 19/12/2026 (como no iOS): a troca a mercado nunca espera nem e bloqueada pela fila; o aviso em
        // cautela (`avisoSemResposta`, pelo `FilaDeNonces.avisoDaTroca`) diz o que acontece. A fila segue no pedido (`filaAgora`): o
        // nonce e o seguinte ao das transacoes deste aparelho, nunca o de uma delas.
        let ehTroca: Bool = { if case .troca = operacao { return true } else { return false } }()
        let motivoDaFila = { () -> String? in
            ehTroca ? nil : FilaDeNonces.motivoDoBloqueio(carteira: carteira.id, rede: rede, endereco: conta.address, ativo: operacao.vendido,
                                                          usaNonce: false)
        }
        if motivoDaFila() != nil {
            trava.withLock { conferindoFila = true }
            avisar()
            // A vez da carteira (17/12/2026): outra escolhida ou travado, a espera para e a revisao volta ao formulario. A edicao
            // e a renovacao (a antiga em cancelamento ou ja cancelada) seguem: e o envio em voo, a excecao aceita.
            let vezDaEspera = Sessao.shared.vez(de: carteira.id)
            let emEdicao = trava.withLock { cancelou || cancelarAntes != nil }
            let limite = Date().addingTimeInterval(Envio.esperaDaFila)
            var parou = false
            while Date() < limite {
                try? await Task.sleep(nanoseconds: Envio.passoDaFila)
                guard trava.withLock({ rodada == numero && etapa == .montando }) else { break }
                guard emEdicao || Sessao.shared.aindaNa(vezDaEspera) else { parou = true; break }
                // Na edicao: so com a carteira da ordem aberta (M1).
                guard donaAberta(numero) else {
                    trava.withLock { conferindoFila = false }
                    return
                }
                await FilaDeNonces.podar(carteira: carteira.id, rede: rede, endereco: conta.address, vez: emEdicao ? nil : vezDaEspera)
                guard donaAberta(numero) else {
                    trava.withLock { conferindoFila = false }
                    return
                }
                if motivoDaFila() == nil { break }
            }
            trava.withLock { conferindoFila = false }
            if parou {
                trava.withLock {
                    guard rodada == numero, etapa == .montando else { return }
                    etapa = .formulario
                    rodada += 1
                    self.operacao = nil
                    plano = nil
                    falhaDaMontagem = nil
                }
                avisar()
                return
            }
            avisar()
        }
        if let motivo = motivoDaFila() {
            let voltou = trava.withLock { () -> Bool in
                guard rodada == numero, etapa == .montando else { return false }
                falhou(motivo)
                return erroDoPlano == motivo
            }
            if voltou { vigiarFila(motivo, carteira: carteira.id, rede: rede, endereco: conta.address, ativo: operacao.vendido) }
            return
        }
        // Fora da EVM, a troca ou o envio desta conta que ficou sem resposta da rede (`EnviosSemResposta`). c-218, regra do dono
        // de 19/12/2026: a troca nunca e bloqueada por ele (como no iOS). Podado antes, para o aviso da revisao
        // (`avisoSemResposta`, em cautela, que nao segura nada) dizer o de agora.
        if case .troca = operacao, UnsureSends.applies(to: rede) {
            await EnviosSemResposta.podar(carteira: carteira.id, rede: rede, endereco: conta.address)
            guard donaAberta(numero) else { return }
        }
        do {
            let novo: SigningPlan
            switch operacao {
            case .troca(let r, let cotada):
                var pedido = TradeRequest(walletID: r.walletID, chain: r.chain, account: r.account, sell: r.sell, buy: r.buy,
                                          amountIn: r.amountIn, slippageBasisPoints: r.slippageBasisPoints, nonceQueue: try await filaAgora(),
                                          inParts: r.inParts, acceptsUnanchored: r.acceptsUnanchored)
                pedido.acceptedTransferFeeBps = r.acceptedTransferFeeBps
                pedido.acceptedBelowMarketBps = r.acceptedBelowMarketBps
                pedido.acceptedPriceImpactBps = r.acceptedPriceImpactBps
                novo = try await motor.plan(pedido, quote: cotada)
            case .limite(let r):
                // Editando, depois do cancelamento confirmado: a ordem antiga sai da soma das abertas.
                let antiga = trava.withLock { cancelou ? cancelarAntes?.ordem : nil }
                // Renovando as gemeas: a da 1inch antiga tem de estar cancelada na rede antes da nova, como no iOS.
                // A prova do cancelamento dela (a transacao guardada) e os registros da 1inch da carteira (a soma das abertas e o
                // sorteio da faixa nova), como no iOS.
                let gemeaAntiga = antiga.flatMap { Self.gemea(de: $0) }
                let registros = Ordens.registrosUmInch().filter { $0.walletID == carteira.id && $0.chainID == r.chain.id }
                // A da 1inch antiga (a gemea, ou a ordem so da 1inch renovada): a faixa e o cancelamento enviado, para a mesma
                // conferencia contra a corrida (revisao de 07/12/2026, como no iOS). Antes, a ordem so da 1inch renovava sem ela.
                let enviados = trava.withLock { cancelamentosEnviados }
                var faixaUmInch = gemeaAntiga?.oneInchSlot
                var cancelamentoUmInch = gemeaAntiga.flatMap { Self.referenciaDoCancelamento(hash: $0.oneInchHash, enviados: enviados) }
                if let antiga, antiga.venue == .oneInch {
                    faixaUmInch = Self.faixaUmInch(de: antiga)
                    cancelamentoUmInch = Self.referenciaDoCancelamento(hash: antiga.id, enviados: enviados)
                    guard faixaUmInch != nil else { throw SendEngineError.message(DualLimitTexts.oldOneInchUnknown) }
                }
                if let faixa = faixaUmInch {
                    try exigirDona(numero)
                    if try await conferirUmInchEncerrada(motor, conta: conta, faixa: faixa, cancelamento: cancelamentoUmInch, numero: numero) {
                        cancelamentoUmInch?.proved = true
                    }
                    try exigirDona(numero)
                }
                // A ordem antiga da CoW: a nova so e montada com a prova de que ela nao executou alem do que a lista mostrava
                // quando o dono abriu a edicao (o `invalidateOrder` grava o maximo por cima do que havia). Espera o bloco do
                // cancelamento ficar definitivo. Executou, ou sem prova: o motor recusa com o texto, e nada novo e montado
                // (pentest final de 07/12/2026, como no iOS).
                var cancelamentoCoW: CoWCancelReference?
                var vendidoMostrado = BigUInt()
                if let antiga, antiga.venue == .cow, antiga.chain.family == .evm, antiga.id.hasPrefix("0x"),
                   let uid = Hex.decode(antiga.id), uid.count == CoWProtocol.uidLength {
                    vendidoMostrado = (antiga.totalSell ?? antiga.remainingSell).subtractingReportingUnderflow(antiga.remainingSell) ?? BigUInt()
                    cancelamentoCoW = trava.withLock { cancelamentosCoWEnviados.first { $0.uid == uid } }
                        ?? Ordens.gemeas().first { $0.cowUID.lowercased() == antiga.id.lowercased() }.flatMap(CoWCancelReference.init(twin:))
                    try exigirDona(numero)
                    if try await conferirCoWCancelada(motor, conta: conta, cancelamento: cancelamentoCoW, vendido: vendidoMostrado, numero: numero) {
                        cancelamentoCoW?.proved = true
                    }
                    try exigirDona(numero)
                }
                // Auditoria 8 de 18/12/2026, item 3 (como o `checkEarlierAttempts` do iOS): a etapa 2 cujo registro tem tentativas
                // anteriores so monta (e so assina) com a ausencia delas provada na rede. Antes da fila: ela e lida depois da espera.
                if let antiga {
                    let segue = try await conferirTentativasAnteriores(numero, antiga: antiga.id, pedido: r, motor: motor, conta: conta,
                                                                       registros: registros)
                    guard segue else { return }
                }
                let fila = try await filaAgora(depoisDeEspera: antiga != nil)
                // Pentest de 15/12/2026, A5 (como no iOS): `replacing` so leva o UID de uma antiga da CoW; a da 1inch vai pela faixa
                // e pela referencia do cancelamento.
                let substituiCoW = LimitTwinOffer.replacingID(antiga)
                var pedido = LimitOrderRequest(walletID: r.walletID, chain: r.chain, account: r.account, sell: r.sell,
                                               buy: r.buy, amountIn: r.amountIn, minimumOut: r.minimumOut,
                                               validFor: r.validFor, nonceQueue: fila, replacing: substituiCoW, venue: r.venue,
                                               replacingOneInchSlot: faixaUmInch,
                                               backgroundWatch: !carteira.hasPassphrase,
                                               replacingOneInchCancel: cancelamentoUmInch,
                                               oneInchRecords: registros,
                                               replacingCoWCancel: cancelamentoCoW,
                                               replacingShownSold: vendidoMostrado)
                // A gemea criada depois ("troca.gemea"): o alvo fica fora do init e vai junto, no livro do pedido. Ela nunca tem
                // `cancelarAntes`, entao `antiga` e nil e nada de substituicao entra; o prazo sai da ordem que ja existe.
                pedido.twinOf = r.twinOf
                try exigirDona(numero)
                novo = try await motor.planLimitOrder(pedido)
                try exigirDona(numero)
            case .cancelar(let ordem, let via):
                // Editando ou renovando as gemeas: antes de cancelar a da CoW (o primeiro passo), a da 1inch antiga tem de estar
                // encerrada na rede, com a conferencia do segundo passo (revisao de seguranca de 07/12/2026, como no iOS).
                let primeiroPasso = trava.withLock { cancelarAntes != nil && !cancelou }
                // Antes de cancelar a antiga: os livros negociam o par da ordem nova, no livro pedido? Sem isso, a antiga
                // saia cancelada e a nova era recusada na etapa 2 (a CoW que nao negocia o token), e o dono ficava sem
                // ordem (revisao de 08/12/2026, como no iOS). Cancelar sozinho nunca passa por aqui.
                if primeiroPasso, case .limite(let nova)? = trava.withLock({ self.operacao }) {
                    // Aqui a falta de resposta nao vira "aberto": sem saber se a CoW negocia o par, a antiga nao e cancelada.
                    guard let suporte = await motor.limitOrderSupportIfAnswered(sell: nova.sell, buy: nova.buy) else {
                        throw SendEngineError.message(LimitOrderPairSupport.unanswered)
                    }
                    try exigirDona(numero)
                    let oferecidos = LimitOrderVenue.options(chain: nova.chain, sell: nova.sell, buy: nova.buy, cold: false, support: suporte)
                    if suporte != .open, !oferecidos.contains(nova.venue) {
                        throw SendEngineError.message(suporte.notice(oneInchOffered: oferecidos.contains(.oneInch)) ?? Textos.t("Não foi possível montar agora. Tente de novo."))
                    }
                }
                // Pentest de 15/12/2026, A3 (como no iOS): a gemea na CoW de uma ordem da 1inch no lugar desta da CoW teria o
                // mesmo UID da que sai. Recusada aqui, antes de cancelar.
                if primeiroPasso, ordem.venue == .cow, case .limite(let nova)? = trava.withLock({ self.operacao }),
                   case .oneInch(let hash)? = nova.twinOf,
                   LimitTwinOffer.reusesCancelledUID(replacing: ordem.id,
                                                     twinValidTo: Ordens.registrosUmInch().first { $0.orderHash == hash.lowercased() }?.validTo) {
                    throw SendEngineError.message(LimitTwinOffer.sameAsCancelled)
                }
                if primeiroPasso, let gemea = Self.gemea(de: ordem) {
                    // O cancelamento da 1inch que acabou de sair ("Renovar todas" o manda antes): espera ele confirmar. A da
                    // 1inch ainda aberta, executada, ou encerrada sem prova possivel: o erro vem aqui, antes de cancelar a da
                    // CoW. O bloco ainda nao definitivo nao segura mais este passo (pentest final de 07/12/2026, como no iOS):
                    // a da CoW ficava viva de 13 a 40 minutos a espera da prova da 1inch, e podia executar nesse tempo. As
                    // duas provas (a da 1inch e a da CoW) rodam na etapa 2, depois dos dois cancelamentos, antes da ordem nova.
                    let referencia = Self.referenciaDoCancelamento(hash: gemea.oneInchHash, enviados: trava.withLock { cancelamentosEnviados })
                    if let transacao = referencia?.transaction, referencia?.proved != true {
                        _ = await CancellationWait.untilConfirmed(transacao, chain: rede, stillWanted: aindaQuerida)
                        try exigirDona(numero)
                    }
                    // So conferencia (re-auditoria de 16/12/2026, N5): nada aqui grava a marca `proved`. O Android nao tem a
                    // carteira fria: a espera e a da quente (`strictFinality` falso).
                    _ = try await motor.requireOneInchClosed(account: conta, slot: gemea.oneInchSlot, cancel: referencia,
                                                             options: CancelProofOptions(strictFinality: false, stampProved: false))
                    try exigirDona(numero)
                }
                novo = try await motor.planCancel(ordem, walletID: carteira.id, account: conta, via: via,
                                                  nonceQueue: try await filaAgora(depoisDeEspera: primeiroPasso))
                try exigirDona(numero)
                // Bug hunt L8 do iOS (pedido K3, 17/12/2026): a troca de uma ordem da 1inch (editar ou renovar) so cancela com
                // a base da prova lida; sem ela, o registro nunca seria provado e a ordem nova nunca sairia. Recusa aqui, antes
                // de assinar, e a revisao oferece tentar de novo.
                if trava.withLock({ cancelarAntes != nil }), ordem.venue == .oneInch, !(await motor.oneInchCancelBaseKnown(plan: novo)) {
                    throw SendEngineError.message(Textos.t("Não deu para ler a rede para a conferência do cancelamento. Nada foi cancelado. Tente de novo."))
                }
                try exigirDona(numero)
            }
            let naoVista = ehTroca ? nil : FilaDeNonces.motivoDoBloqueio(carteira: carteira.id, rede: rede, endereco: conta.address, ativo: nil,
                                                                         usaNonce: novo.transactions.contains { $0 is EVMTransaction })
            await conferencia?.value
            try exigirDona(numero)
            // Fora da trava desta troca: a lista das ordens tem a dela.
            var igual: LimitEqualOrder.Match?
            // Revisao de 17/12/2026, L4: sem a lista desta rede lida (o app reaberto chega a revisao antes da primeira leitura, que
            // sai um segundo depois), a falta da igual nao quer dizer nada. Uma leitura esperada ate 4 s; sem ela, a revisao diz
            // que nao deu para conferir, em vez de calar.
            var igualSemConferir = false
            if case .limite(let r) = operacao, r.twinOf == nil, trava.withLock({ cancelarAntes == nil }) {
                let lida = await Ordens.shared.esperarLista(rede: r.chain.id, teto: Self.esperaDaListaDaIgual)
                igual = Self.ordemIgualAberta(r)
                igualSemConferir = igual == nil && !lida
            }
            trava.withLock {
                guard rodada == numero, etapa == .montando else { return }
                igualAberta = igual
                igualNaoConferida = igualSemConferir
                if let motivo = naoConfere(novo) {
                    falhou(motivo)
                    return
                }
                if let naoVista {
                    falhou(naoVista)
                    return
                }
                plano = novo
                // Plano novo, aceite novo.
                aceitouRevisao = false
                revisaoEquivalente = []
                idDaRevisao = novo.id.uuidString
                etapa = .revisao
            }
            agendarRenovacao(numero, plano: novo)
        } catch is ForaDaDona {
            // A carteira da edicao saiu no meio: o aviso ja entrou (`donaAberta`); nada mais sai. Se ela ja voltou (a espera parou
            // e o dono voltou antes desta conferencia), a revisao fica com o "Tentar de novo", e nao parada em "montando".
            if donaAberta(numero) {
                trava.withLock {
                    guard rodada == numero, etapa == .montando else { return }
                    falhou(Textos.t("Não foi possível montar agora. Tente de novo."))
                }
            }
        } catch {
            // A fila a frente da rede nao e apagada aqui: a poda de antes do plano ja tira, no prazo dela, a transacao que a rede
            // descartou. Apagar tudo numa leitura so (dois nos atrasados logo depois de uma confirmacao) fazia o plano seguinte reusar
            // o nonce de uma transacao viva, como a troca pela rota privada (auditoria 8, 14/11/2026).
            trava.withLock {
                guard rodada == numero, etapa == .montando else { return }
                // O "Max" na nativa de uma ordem limite que o plano recusou por falta da nativa (caca de bugs de 19/12/2026; c-222,
                // pedido do dono, como no iOS): o valor desce para o que cabe pelos numeros do planejador, nunca sobe, e a revisao
                // e montada de novo sozinha, no mesmo toque e uma vez so. Ela mostra o valor exato que sera assinado.
                if let falta = error as? LimitNativeShortfall, let caber = cabeNoMax(falta) {
                    falhou("")
                    erroDoPlano = nil
                    textoDoValor = caber
                    // c-206, L2: o campo do Kotlin so copia o valor do nucleo quando a versao muda (`LaunchedEffect(r.versaoDoValor)`).
                    versaoDoValor += 1
                    maxNativo = true
                    reajustouNoToque = true
                    limparRecebido()
                    revisarDeNovo = true
                    return
                }
                falhou((error as? LocalizedError)?.errorDescription ?? Textos.t("Não foi possível montar agora. Tente de novo."))
            }
        }
        if revisarDeNovo {
            avisar()
            await revisar(automatico: true)
        }
    }

    /// O valor que cabe, no texto do campo, quando a recusa e do "Max" na nativa de uma ordem limite com formulario (nem a
    /// gemea, nem o cancelamento), o valor recusado e o do campo e a descida ainda nao aconteceu neste toque. nil: a recusa de
    /// sempre (o valor digitado nunca desce sozinho). Chamar com a trava.
    private func cabeNoMax(_ falta: LimitNativeShortfall) -> String? {
        guard modo == .limite, case .limite(let pedido)? = atual, pedido.twinOf == nil, !cancelou,
              let sell, sell.kind == .native, pedido.sell == sell, pedido.amountIn == quantidade,
              let caber = LimitNativeShortfall.autoRefit(falta, maxActive: maxNativo, alreadyRefitted: reajustouNoToque, fieldAmount: pedido.amountIn)
        else { return nil }
        return Fmt.decimalSimples(caber, casas: sell.decimals)
    }

    /// Quanto tempo depois de criada uma ordem aberta igual ainda e dita na revisao da nova (item 5 de 17/12/2026).
    static let janelaDaIgual: TimeInterval = LimitEqualOrder.window
    /// L4: quanto a revisao espera pela lista das ordens desta rede, quando ela ainda nao foi lida, antes de conferir a igual.
    static let esperaDaListaDaIgual: TimeInterval = LimitEqualOrder.listWait

    /// A ordem aberta igual a nova, pela ultima leitura da lista desta carteira: quando a mais nova foi criada. Sem a lista
    /// lida, nil (nada a dizer com certeza). A regra e a do Kit (`LimitEqualOrder`), a mesma do iOS (auditoria de 19/12/2026, M2).
    static func ordemIgualAberta(_ r: LimitOrderRequest, agora: Date = Date()) -> LimitEqualOrder.Match? {
        LimitEqualOrder.newest(r, in: Ordens.shared.abertas(), now: agora)
    }

    /// O aviso da ordem igual: com a hora quando o livro diz, sem ela quando nao (c-206, M1). O mesmo texto do iOS.
    static func textoDaIgual(_ igual: LimitEqualOrder.Match) -> String {
        guard let minutos = igual.minutes() else { return Textos.t("Você já tem uma ordem igual aberta.") }
        return preencher(Textos.t("Você já tem uma ordem igual aberta, criada há %lld min."), "\(minutos)")
    }

    /// Item 5 (09/12/2026, como no iOS): a ordem limite nova na revisao monta o plano de novo em silencio pouco antes de ele
    /// vencer (`renovarDepois`). A mesma revisao (as mesmas linhas, valores, taxas, avisos e o texto do aceite): troca calada,
    /// e o aceite fica. Diferente: a tela mostra a nova, e o aceite cai, como numa remontagem. Falhou (a rede, a fila
    /// segurando): nada muda, e o confirmar remonta como sempre quando o plano vence. A edicao e a renovacao (a antiga ja
    /// cancelada) ficam de fora.
    private func agendarRenovacao(_ numero: Int, plano: SigningPlan) {
        guard plano.review.kind == .limitOrder else { return }
        let id = plano.id, criado = plano.createdAt
        Task { [weak self] in
            let espera = criado.addingTimeInterval(Self.renovarDepois).timeIntervalSinceNow
            if espera > 0 { try? await Task.sleep(nanoseconds: UInt64(espera * 1_000_000_000)) }
            await self?.renovarEmSilencio(numero, plano: id)
        }
    }

    private func renovarEmSilencio(_ numero: Int, plano id: UUID) async {
        let preparo = trava.withLock { () -> (LimitOrderRequest, WalletMeta)? in
            // A gemea criada depois fica de fora, como a edicao: o plano dela que vence e montado de novo no confirmar
            // (`montar`, com o `twinOf`).
            guard rodada == numero, etapa == .revisao, plano?.id == id, !assinando, cancelarAntes == nil, !cancelou,
                  case .limite(let pedido)? = atual, pedido.twinOf == nil, let carteira else { return nil }
            return (pedido, carteira)
        }
        guard let (r, carteira) = preparo, let motor = TradeEngines.engine(for: r.chain), let conta = carteira.account(r.chain) else { return }
        // A vez da carteira (17/12/2026): outra escolhida (ou travado) no meio, nenhum pedido mais desta remontagem sai, e o plano
        // mostrado fica como esta (o confirmar remonta, como quando a remontagem falha).
        guard let vez = Sessao.shared.vez(de: carteira.id) else { return }
        await FilaDeNonces.podar(carteira: carteira.id, rede: r.chain, endereco: conta.address, vez: vez)
        guard Sessao.shared.aindaNa(vez),
              FilaDeNonces.motivoDoBloqueio(carteira: carteira.id, rede: r.chain, endereco: conta.address, ativo: r.sell, usaNonce: false) == nil
        else { return }
        let registros = Ordens.registrosUmInch().filter { $0.walletID == carteira.id && $0.chainID == r.chain.id }
        let fila = FilaDeNonces.fila(Sessao.shared.metadata, carteira: carteira.id, rede: r.chain, endereco: conta.address)
        guard let novo = try? await motor.planLimitOrder(LimitOrderRequest(walletID: r.walletID, chain: r.chain, account: r.account, sell: r.sell,
                                                                         buy: r.buy, amountIn: r.amountIn, minimumOut: r.minimumOut,
                                                                         validFor: r.validFor, nonceQueue: fila, venue: r.venue,
                                                                         backgroundWatch: !carteira.hasPassphrase, oneInchRecords: registros)),
              Sessao.shared.aindaNa(vez)
        else { return }
        guard FilaDeNonces.motivoDoBloqueio(carteira: carteira.id, rede: r.chain, endereco: conta.address, ativo: nil,
                                            usaNonce: novo.transactions.contains { $0 is EVMTransaction }) == nil else { return }
        // A conta conferida de novo, como na montagem (a compra chegaria nela).
        if !carteira.isWatchOnly {
            let marcadas = r.chain.family == .evm ? Set((carteira.foreignControl ?? [:]).keys.filter { Chain.find($0)?.family == .evm }) : []
            _ = await Sessao.shared.conferirControle(carteira.id, redes: marcadas.union([r.chain.id])).value
        }
        guard Sessao.shared.aindaNa(vez) else { return }
        let trocou = trava.withLock { () -> Bool in
            guard rodada == numero, etapa == .revisao, !assinando, let mostrado = plano, mostrado.id == id, naoConfere(novo) == nil else { return false }
            // A mesma revisao, ou so o prazo contado de agora ou uma taxa que nao subiu (`keepsAcknowledgements`, caca de bugs de
            // 19/12/2026, como no iOS): a tela mostra as linhas novas, o aceite e o do risco ficam (a `epoca` nao muda), e o toque
            // que chega com a revisao de antes vale para esta. O "Válida até" mudava de minuto, e o aceite caia quase sempre.
            if novo.review == mostrado.review || novo.review.keepsAcknowledgements(of: mostrado.review) {
                revisaoEquivalente.insert(mostrado.id.uuidString)
            } else {
                // Diferente: o que a tela mostra muda, e o aceite cai, como numa remontagem.
                revisaoEquivalente = []
                idDaRevisao = novo.id.uuidString
                aceitouRevisao = false
            }
            plano = novo
            return true
        }
        guard trocou else { return }
        avisar()
        agendarRenovacao(numero, plano: novo)
    }

    /// Com o aviso da fila no formulario: confere de novo a cada 10 segundos, por ate 10 minutos, e apaga o aviso quando a
    /// conta solta. So apaga o aviso que e o da fila: outro erro que tenha entrado no lugar fica.
    /// So com a carteira do aviso ainda escolhida (17/12/2026): outra escolhida ou travado, a vigia para (o aviso era da outra, e o
    /// `acompanharCarteira` o tira na proxima leitura do formulario).
    private func vigiarFila(_ mostrado: String, carteira: UUID, rede: Chain, endereco: String, ativo: Asset?) {
        guard let vez = Sessao.shared.vez(de: carteira) else { return }
        Task { [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard let self, Sessao.shared.aindaNa(vez), self.trava.withLock({ self.etapa == .formulario && self.erroDoPlano == mostrado })
                else { return }
                await FilaDeNonces.podar(carteira: carteira, rede: rede, endereco: endereco, vez: vez)
                guard Sessao.shared.aindaNa(vez) else { return }
                guard FilaDeNonces.motivoDoBloqueio(carteira: carteira, rede: rede, endereco: endereco, ativo: ativo, usaNonce: false) == nil
                else { continue }
                self.trava.withLock { if self.erroDoPlano == mostrado { self.erroDoPlano = nil } }
                self.avisar()
                return
            }
        }
    }

    /// c-218: o aviso em cautela da troca ou do envio anterior desta conta sem resposta da rede, no formulario e na revisao da
    /// troca (`EnviosSemResposta.aviso`, o mesmo do iOS). Nao bloqueia nada e fica fora do plano. Chamar com a trava.
    private var avisoSemResposta: String? {
        guard modo == .agora, let chain, let conta = carteira?.account(chain) else { return nil }
        // c-220: na EVM, a fila de nonces deste aparelho (a transacao anterior que a rede ainda nao viu, ou que tira o mesmo ativo).
        let usaNonce = etapa == .revisao ? plano?.transactions.contains { $0 is EVMTransaction } ?? true : true
        guard let aviso = EnviosSemResposta.aviso(carteira: carteira?.id ?? UUID(), rede: chain, endereco: conta.address, acao: .swap)
            ?? FilaDeNonces.avisoDaTroca(carteira: carteira?.id ?? UUID(), rede: chain, endereco: conta.address, ativo: sell, usaNonce: usaNonce)
            ?? FilaDeNonces.avisoDaTrocaPresa(carteira: carteira?.id ?? UUID(), rede: chain, endereco: conta.address)
        else { return nil }
        vigiarAvisoSemResposta(rede: chain, endereco: conta.address)
        return aviso
    }

    /// A vigia do aviso: com ele na tela, confere de novo no ritmo da fila (`QueueWatchPace`: 10 s nos dois primeiros minutos,
    /// 30 s depois), por ate uma hora (`UnsureBlockText.watchLimit`), para o aviso trocar o tempo e sumir quando o registro sai
    /// (como o `watchUnsureWarning` do iOS). Uma por carteira, rede e conta. Nunca mexe no botao. Chamar com a trava.
    private func vigiarAvisoSemResposta(rede: Chain, endereco: String) {
        guard let carteira = carteira?.id else { return }
        let chave = "\(carteira.uuidString)|\(rede.id)|\(endereco)"
        guard vigiaDoAviso != chave, let vez = Sessao.shared.vez(de: carteira) else { return }
        vigiaDoAviso = chave
        Task { [weak self] in
            let inicio = Date()
            defer { self?.trava.withLock { if self?.vigiaDoAviso == chave { self?.vigiaDoAviso = nil } } }
            while Date().timeIntervalSince(inicio) < UnsureBlockText.watchLimit {
                try? await Task.sleep(nanoseconds: UInt64(QueueWatchPace.seconds(elapsed: Date().timeIntervalSince(inicio))) * 1_000_000_000)
                guard let self, Sessao.shared.aindaNa(vez) else { return }
                let segue = self.trava.withLock { () -> Bool in
                    guard self.vigiaDoAviso == chave, self.modo == .agora, self.chain?.id == rede.id else { return false }
                    return [.formulario, .revisao].contains(self.etapa)
                }
                guard segue else { return }
                let ativo = self.trava.withLock { self.sell }
                if FilaDeNonces.avisoDaTrocaPresa(carteira: carteira, rede: rede, endereco: endereco) != nil {
                    // c-221 (L2): a marca da troca antiga presa sai quando o hash dela aparece minerado.
                    await FilaDeNonces.assentarPresas(carteira: carteira, rede: rede, endereco: endereco, vez: vez)
                }
                if FilaDeNonces.avisoDaTroca(carteira: carteira, rede: rede, endereco: endereco, ativo: ativo) != nil {
                    // c-220: o aviso da fila de nonces da EVM, podado para sumir quando a anterior aparece ou confirma.
                    await FilaDeNonces.podar(carteira: carteira, rede: rede, endereco: endereco, vez: vez)
                } else {
                    guard EnviosSemResposta.aviso(carteira: carteira, rede: rede, endereco: endereco, acao: .swap) != nil else { self.avisar(); return }
                    await EnviosSemResposta.podar(carteira: carteira, rede: rede, endereco: endereco, vez: vez)
                }
                guard Sessao.shared.aindaNa(vez) else { return }
                self.avisar()
            }
        }
    }

    /// O plano nao saiu. Na troca e na ordem nova, antes de qualquer etapa assinada, o erro volta
    /// para o formulario; no cancelamento (e depois dele, na edicao), fica na revisao. Chamar com a
    /// trava.
    private func falhou(_ mensagem: String) {
        // A gemea criada depois nao tem formulario para onde voltar: o motivo do motor (`LimitTwinOffer.changed` e os outros)
        // fica na revisao, com o tentar de novo.
        if atual?.cancela == true || atual?.gemea == true || cancelou {
            falhaDaMontagem = mensagem
            return
        }
        erroDoPlano = mensagem
        // O plano nao saiu: o aceite da cotacao sem comparacao vale de novo so com outro toque, como no iOS.
        semComparacaoAceita = nil
        semComparacaoCaiu = false
        abaixoDoMercadoAceito = nil
        abaixoDoMercadoCaiu = false
        etapa = .formulario
        operacao = nil
        cancelarAntes = nil
        plano = nil
    }

    /// Desta carteira, desta rede e do tipo pedido; vende o ativo pedido, nunca mais que o valor;
    /// garante pelo menos o minimo mostrado do ativo comprado; e o que entra vai para a propria
    /// conta (auditoria 2, M1). O cancelamento nao move valor. Chamar com a trava.
    private func confere(_ plano: SigningPlan) -> Bool { naoConfere(plano) == nil }

    /// Por que o plano nao e o que a tela pediu, no texto que a tela mostra; `nil` quando confere. A conferencia e a mesma de
    /// sempre e nada dela afrouxou: o minimo e o que a cotacao mostrou (`TradeQuote.minimumOut`), o mesmo numero que o motor
    /// exige da recotacao. So o texto muda quando a troca garante menos que esse minimo: e o preco que andou, e a tela pede
    /// outra cotacao em vez de dizer que o plano nao confere, como no iOS (visto no aparelho do dono em 07/12/2026). Chamar
    /// com a trava.
    private func naoConfere(_ plano: SigningPlan) -> String? {
        let diferente = Textos.t("O plano montado não confere com a troca pedida. Nada foi assinado.")
        guard let atual, let carteira, plano.walletID == carteira.id, plano.chain.id == atual.rede.id else { return diferente }
        do {
            switch atual {
            case .troca(let r, let cotada):
                guard plano.review.kind == .swap, r.walletID == carteira.id else { return diferente }
                do {
                    try PlanIntentCheck.trade(plano.review, sell: r.sell, amountIn: r.amountIn, buy: r.buy,
                                              minimumOut: cotada.minimumOut(inParts: r.inParts), owner: r.account.address, chain: r.chain)
                } catch PlanIntentCheck.Mismatch.belowMinimum {
                    return Textos.t("O preço mudou desde a cotação. Atualize para ver o preço de agora.")
                }
            case .limite(let r):
                guard plano.review.kind == .limitOrder, r.walletID == carteira.id else { return diferente }
                try PlanIntentCheck.trade(plano.review, sell: r.sell, amountIn: r.amountIn, buy: r.buy, minimumOut: r.minimumOut,
                                          owner: r.account.address, chain: r.chain)
            case .cancelar:
                guard plano.review.kind == .cancelOrder, plano.review.outgoing == nil || plano.review.outgoing?.amount.isZero == true else { return diferente }
            }
            return nil
        } catch {
            return diferente
        }
    }

    // MARK: Assinar e transmitir

    /// O plano confere de novo, e plano vencido monta de novo. Carteira com passphrase: ela chega
    /// antes da biometria ou do PIN e o assinador confere. Cancelar uma ordem nao tira valor: nao
    /// pede a passphrase.
    /// O aceite da revisao (`PlanReview.acknowledgement`), marcado pela caixa de aceite da tela. Sai com cada plano novo.
    private var aceitouRevisao = false
    /// Item 5 do conserto de 17/12/2026 (Play 1016): a ordem limite nova igual a uma aberta criada ha pouco (a tentativa de
    /// antes, que a tela deixou parada no ultimo passo, criou as duas): quando a mais nova delas foi criada. A revisao diz antes
    /// de assinar, e o dono escolhe seguir. nil: nenhuma igual. A igual do XRP Ledger e da Stellar (e da 1inch sem data) vem sem
    /// a hora (c-206, M1).
    private var igualAberta: LimitEqualOrder.Match?
    /// L4 (revisao de 17/12/2026): a lista das ordens desta rede nao respondeu a tempo e nenhuma igual foi achada: a revisao diz
    /// que nao deu para conferir, numa linha neutra, em vez de calar.
    private var igualNaoConferida = false
    /// Pentest de 15/12/2026, F3 (como no iOS): a retomada de um registro de antes da A3 (a ordem nova sai na CoW separada da
    /// 1inch que fica aberta, `RenewBatchDriver.unpairs`): o aviso antes de assinar e a marca de "as duas podem executar",
    /// obrigatoria. Sai com cada revisao nova (`comecarRevisao`).
    private var separada: (nota: String, aceite: String)?

    /// A marca que esta revisao pede: a do plano (a ordem nas duas) ou, F3, a da ordem nova separada da 1inch que fica.
    private func aceiteExigido(_ plano: SigningPlan) -> String? {
        plano.review.acknowledgement ?? (cancelou ? separada?.aceite : nil)
    }
    /// O plano renovado em silencio antes de vencer (item 5, 09/12/2026, como no iOS): os ids dos planos de antes com a mesma
    /// revisao do de agora (o dono viu exatamente isso), e o id do primeiro deles (`Estado.Revisao.epoca`). Um plano novo
    /// com a revisao diferente zera os dois.
    private var revisaoEquivalente: Set<String> = []
    private var idDaRevisao = ""
    /// A assinatura em curso (do "troca.assinar" ate o envio comecar): o plano nao e renovado no meio dela, e o que vai a
    /// rede e sempre o plano que ela leu.
    private var assinando = false
    /// Quanto antes de o plano vencer (`SigningPlan.lifetime`, 60 s) a revisao monta outro em silencio.
    static let renovarDepois: TimeInterval = SigningPlan.lifetime - 10

    /// A caixa de aceite da revisao ("troca.aceitarRevisao"): vale so para o plano que a tela mostrava (`plano`, o id dele).
    /// Um plano novo (vencido e remontado) zera o aceite e nao herda a marca de outro.
    func marcarAceiteDaRevisao(_ marcado: Bool, plano idDoPlano: String) {
        trava.withLock {
            guard etapa == .revisao, let plano, aceiteExigido(plano) != nil,
                  plano.id.uuidString == idDoPlano || revisaoEquivalente.contains(idDoPlano) else { return }
            aceitouRevisao = marcado
        }
    }

    /// Renovando as gemeas de uma ordem nas duas: a faixa da 1inch antiga, do registro das gemeas da carteira (so se a da CoW
    /// tem irma na lista).
    static func faixaDaGemea(de ordem: OpenOrder) -> UInt64? {
        gemea(de: ordem)?.oneInchSlot
    }

    /// O registro das gemeas da ordem da CoW (so se ela tem irma na lista).
    static func gemea(de ordem: OpenOrder) -> DualLimitTwin? {
        guard ordem.venue == .cow, ordem.siblingID != nil else { return nil }
        return Ordens.gemeas().first { $0.cowUID.lowercased() == ordem.id.lowercased() }
    }

    /// O cancelamento da 1inch desta ordem para a prova (o `DualLimitTwinStore.cancelReference` do iOS): o que esta troca
    /// enviou, o do registro das gemeas, o do registro da ordem e o da memoria, nesta ordem; o primeiro com a base vale.
    /// Provado em qualquer um com a mesma transacao, vale provado.
    static func referenciaDoCancelamento(hash: String, enviados: [OneInchCancelReference]) -> OneInchCancelReference? {
        let hash = hash.lowercased()
        let gemea = Ordens.gemeas().first { $0.oneInchHash.lowercased() == hash }
        let registro = Ordens.registrosUmInch().first { $0.orderHash == hash }
        let candidatos = enviados.filter { $0.hashText == hash }
            + [gemea.flatMap(OneInchCancelReference.init(twin:)), registro.flatMap(OneInchCancelReference.init(record:)),
               OneInchCancelMemory.reference(hash: hash)].compactMap { $0 }
        guard var escolhido = candidatos.first(where: { $0.base != nil }) ?? candidatos.first else { return nil }
        if candidatos.contains(where: { $0.transaction.lowercased() == escolhido.transaction.lowercased() && $0.proved }) { escolhido.proved = true }
        return escolhido
    }

    /// A faixa de uma ordem da 1inch da lista: do registro local, ou dos traits da ordem (como no iOS).
    static func faixaUmInch(de ordem: OpenOrder) -> UInt64? {
        if let registro = Ordens.registrosUmInch().first(where: { $0.orderHash == ordem.id.lowercased() }) { return registro.slot }
        guard let traits = ordem.oneInchOrder?.makerTraits ?? ordem.oneInchTwinTraits else { return nil }
        let faixa = OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: traits))
        return OneInchNonces.slotRange.contains(faixa) ? faixa : nil
    }

    /// A da 1inch antiga encerrada na rede com a prova (`CancellationWait.untilOneInchClosed`), como no iOS: espera o bloco do
    /// cancelamento ficar definitivo, com o texto da espera na tela. A prova lida agora vai ao registro; a gravacao recusada
    /// vira nota. Devolve se a prova esta lida.
    private func conferirUmInchEncerrada(_ motor: any TradeEngine, conta: DerivedAccount, faixa: UInt64,
                                         cancelamento: OneInchCancelReference?, numero: Int) async throws -> Bool {
        defer {
            trava.withLock { esperandoDefinitivo = false }
            avisar()
        }
        let provadaAgora: Bool
        do {
          provadaAgora = try await CancellationWait.untilOneInchClosed(motor, account: conta, slot: faixa, cancel: cancelamento,
                                                                       waiting: { [weak self] in
            guard let self else { return }
            let ainda = self.trava.withLock { () -> Bool in
                guard self.rodada == numero, self.etapa == .montando else { return false }
                self.esperandoDefinitivo = true
                return true
            }
            if ainda { self.avisar() }
          }, stillWanted: aindaQuerida)
        } catch is CancellationError {
            // A carteira da edicao saiu (`aindaQuerida` falso): a montagem para com o aviso.
            throw ForaDaDona()
        }
        if provadaAgora, let cancelamento {
            do {
                try Self.anotarProvaUmInch(hash: cancelamento.hashText)
            } catch {
                trava.withLock { if !notasDaProva.contains(DualLimitTexts.proofNotSaved) { notasDaProva.append(DualLimitTexts.proofNotSaved) } }
            }
        }
        return provadaAgora || cancelamento?.proved == true
    }

    /// A ordem antiga da CoW cancelada na rede com a prova de que nao executou antes (`CancellationWait.untilCoWCancelled`),
    /// como no iOS: espera o bloco do cancelamento ficar definitivo, com o texto da espera na tela. A prova lida vai ao
    /// registro das gemeas, se a ordem tem um. Devolve se a prova esta lida.
    private func conferirCoWCancelada(_ motor: any TradeEngine, conta: DerivedAccount, cancelamento: CoWCancelReference?, vendido: BigUInt,
                                      numero: Int) async throws -> Bool {
        defer {
            trava.withLock { esperandoDefinitivoCoW = false }
            avisar()
        }
        let provadaAgora: Bool
        do {
          provadaAgora = try await CancellationWait.untilCoWCancelled(motor, account: conta, cancel: cancelamento, shownSold: vendido,
                                                                      waiting: { [weak self] in
            guard let self else { return }
            let ainda = self.trava.withLock { () -> Bool in
                guard self.rodada == numero, self.etapa == .montando else { return false }
                self.esperandoDefinitivoCoW = true
                return true
            }
            if ainda { self.avisar() }
          }, stillWanted: aindaQuerida)
        } catch is CancellationError {
            throw ForaDaDona()
        }
        if provadaAgora, let cancelamento {
            let uid = cancelamento.uidText
            Sessao.shared.alterarOuDepois { metadata in
                guard var lista = metadata.dualTwins, let indice = lista.firstIndex(where: { $0.cowUID.lowercased() == uid }) else { return }
                lista[indice].cowCancelProved = true
                metadata.dualTwins = lista
            }
        }
        return provadaAgora || cancelamento?.proved == true
    }

    /// O cancelamento da CoW na rede que saiu: a transacao e a base no registro das gemeas, se a ordem tem um (o
    /// `DualLimitTwinStore.noteCoWCancel` do iOS), para o vigia provar que ela nao executou antes. A gravacao recusada volta
    /// como erro; a etapa 2 da edicao usa a copia desta troca de qualquer jeito.
    static func anotarCancelamentoCoW(_ referencia: CoWCancelReference) throws {
        let uid = referencia.uidText
        guard Ordens.gemeas().contains(where: { $0.cowUID.lowercased() == uid }) else { return }
        try Sessao.shared.alterar { metadata in
            guard var lista = metadata.dualTwins, let indice = lista.firstIndex(where: { $0.cowUID.lowercased() == uid }) else { return }
            lista[indice].note(cowCancel: referencia)
            metadata.dualTwins = lista
        }
    }

    /// `mostrado`: o plano que a tela mostrava no toque ("plano" da revisao). Um plano renovado em silencio com a mesma revisao
    /// vale; com a revisao diferente, nada e assinado e a tela mostra a nova (o dono nunca assina o que nao viu).
    /// `criarIgual` (L-3 de 17/12/2026): a marca "Criar outra ordem igual mesmo assim" veio com o pedido. Com uma ordem igual
    /// aberta achada na revisao, sem ela nada e assinado: o aceite vale no nucleo, e nao so na tela, como os outros.
    func assinar(_ credencial: Credencial, passphrase: SecureBytes?, folga: Int?, mostrado: String? = nil, criarIgual: Bool = false) async throws {
        defer { passphrase?.wipe() }
        trava.withLock { assinando = true }
        defer { trava.withLock { assinando = false } }
        let preparo = trava.withLock { () -> (SigningPlan, any TradeEngine, Int, Bool, Asset?, Bool)? in
            erroDaRevisao = nil
            guard etapa == .revisao, let plano, let atual, let motor = TradeEngines.engine(for: plano.chain) else { return nil }
            if let mostrado, !mostrado.isEmpty, mostrado != plano.id.uuidString, !revisaoEquivalente.contains(mostrado) {
                erroDaRevisao = Textos.t("Os dados da rede venceram. Confira de novo.")
                return nil
            }
            guard confere(plano) else {
                erroDaRevisao = Textos.t("O plano montado não confere com a troca pedida. Nada foi assinado.")
                return nil
            }
            // A ordem nas duas pede o aceite (`PlanReview.acknowledgement`: as duas podem executar, e vende o dobro), marcado na
            // caixa da revisao, como no iOS. Sem a marca, nada e assinado.
            if aceiteExigido(plano) != nil, !aceitouRevisao {
                erroDaRevisao = Textos.t("Marque que entendeu que as duas ordens podem executar para continuar.")
                return nil
            }
            if case .limite = atual, let igual = igualAberta, !criarIgual {
                erroDaRevisao = Self.textoDaIgual(igual)
                return nil
            }
            if plano.isExpired() {
                self.plano = nil
                etapa = .montando
                return (plano, motor, rodada, true, atual.vendido, atual.troca)
            }
            return (plano, motor, rodada, false, atual.vendido, atual.troca)
        }
        guard let (plano, motor, numero, vencido, vendido, troca) = preparo else {
            credencial.zerar()
            return
        }
        if vencido {
            credencial.zerar()
            // A passphrase nao e usada aqui, e nao atravessa a cotacao de rede de `montar` (nem a entregue pela folha).
            passphrase?.wipe()
            PortaDaPassphrase.descartarEntregue()
            avisar()
            await montar(numero)
            trava.withLock { if rodada == numero, etapa == .revisao { erroDaRevisao = Textos.t("Os dados da rede venceram. Confira de novo.") } }
            return
        }
        let dona = Sessao.shared.metadata.wallets.first { $0.id == plano.walletID }
        // A conta que deixou de receber depois da revisao (a marca que chegou com a tela aberta): nada e assinado.
        if let motivo = Troca.contaFechada(dona, plano) {
            credencial.zerar()
            trava.withLock { erroDaRevisao = motivo }
            return
        }
        // Ate a assinatura: outra transacao desta conta pode ter saido depois da revisao. c-220: a troca a mercado nao (o aviso).
        if plano.review.kind != .swap, let conta = dona?.account(plano.chain),
           let motivo = FilaDeNonces.motivoDoBloqueio(carteira: plano.walletID, rede: plano.chain, endereco: conta.address, ativo: vendido,
                                                      usaNonce: plano.transactions.contains { $0 is EVMTransaction }) {
            credencial.zerar()
            trava.withLock { erroDaRevisao = motivo }
            return
        }
        // O autoteste da assinatura antes da porta da passphrase e da RK: com um defeito do aparelho, nada conta nem abre
        // (o Signer confere de novo antes de abrir o cofre; revisao da decima terceira passada).
        guard SigningSelfTest.passed(for: plano) else { credencial.zerar(); throw SigningSelfTest.Failure() }
        // Carteira com passphrase: ela nunca fica salva, e sai zerada logo depois de assinar (pedido do dono,
        // 05/11/2026; ver `PortaDaPassphrase.assinar`). Cancelar uma ordem tambem assina, e sem a passphrase o
        // cofre nao tem como; a folga vale nele como no envio e na troca (pedido do dono, 08/11/2026): so comeca depois de
        // a passphrase conferir, e a biometria ou o PIN continuam.
        // Pentest de 15/12/2026, F2: a epoca do travar deste envio; o POST a 1inch so sai com ela igual (conferida em
        // `transmitir`). Pentest de fechamento de 15/12/2026, I1 (como no iOS): lida ANTES de assinar, e nao depois.
        let epocaDoEnvio = Sessao.shared.epocaAtual
        let assinado = try PortaDaPassphrase.assinar(plano, carteira: dona, digitada: passphrase, folga: folga, credencial: credencial)
        // Travou entre assinar e enviar: nada sai (ver o envio). Destravado, o dono envia de novo.
        guard Sessao.shared.fase == .unlocked else { throw Sessao.Falha.travada }
        await transmitir(assinado, plano: plano, motor: motor, numero: numero, epocaDoEnvio: epocaDoEnvio)
    }

    /// Auditoria 8 de 18/12/2026, item 3: a etapa 2 nao saiu porque o registro da troca tem outra tentativa anotada depois da que
    /// esta revisao conferiu (o lote, outra tela): este envio nao anotou nem enviou nada. O primeiro envio volta a montagem com o
    /// "Tentar de novo", que confere a tentativa nova na rede antes de montar; o reenvio volta ao incerto e nao sai mais por esta
    /// revisao (a outra tentativa pode ter criado a ordem nova; a leitura das trocas e a retomada cuidam dela).
    private func tentativaMudou(_ numero: Int, assinado: [SignedTransaction], reenvio: Bool, notas: [String] = []) {
        trava.withLock {
            guard rodada == numero else { return }
            tentativaConferida = nil
            if reenvio {
                assinadoIncerto = assinado
                detalheIncerto = Textos.t("O envio parou antes desta ordem. A retomada confere antes de enviar.")
                etapa = .incerta
                // I2 da auditoria 9: daqui o reenvio desta revisao nunca mais sai; a tela tira o "Enviar de novo".
                reenvioBarradoNa = numero
            } else {
                plano = nil
                falhaDaMontagem = ([Textos.t("Não deu para confirmar na rede se a tentativa anterior criou a ordem nova. Nada foi enviado; confira de novo daqui a pouco.")]
                                   + notas).joined(separator: " ")
                etapa = .montando
            }
        }
        avisar()
    }

    /// I3 da auditoria 9: as assinadas que SO este envio pos na fila de nonces, nem pelo hash nem pelo nonce ja la antes da anotacao
    /// dele (`antes`); so estas saem quando ele para sem transmitir nada. O motor nao diz ao app o que uma tentativa anterior ja
    /// entregou a uma transmissao (o registro dele e interno; so a recusa traz `unbroadcast`), e a transacao que uma tentativa
    /// anterior transmitiu (a autorizacao antes de um `sessionChanged`) continua na fila ate a poda: o nonce dela, ja la antes,
    /// fica. O que a fila nao tinha nenhuma tentativa transmitiu ainda viva (a poda so tira a confirmada, a de nonce minerado e a
    /// que a rede descartou).
    private static func soDesteEnvio(_ plano: SigningPlan, _ assinado: [SignedTransaction], antes: [PendingEVMTransaction]) -> [String] {
        zip(plano.transactions, assinado).compactMap { transacao, assinatura in
            guard let evm = transacao as? EVMTransaction,
                  !antes.contains(where: { $0.nonce == evm.nonce || $0.hash.lowercased() == assinatura.id.lowercased() }) else { return nil }
            return assinatura.id
        }
    }

    /// Envia o que foi assinado. Erro aqui nao quer dizer que nada saiu: a resposta pode ter se
    /// perdido depois de a rede (ou a CoW) receber. A tela diz isso e so oferece enviar de novo os
    /// mesmos bytes, que tem o mesmo id e nao pagam duas vezes.
    /// `reenvio`: o "Enviar de novo" de um envio incerto; a ordem pode ja estar num livro, e o "Cancelar" nao e oferecido.
    /// `epocaDoEnvio`: a epoca do travar lida antes de assinar (o reenvio, que nao assina: a do toque).
    private func transmitir(_ assinado: [SignedTransaction], plano: SigningPlan, motor: any TradeEngine, numero: Int, epocaDoEnvio: Int,
                            reenvio: Bool = false) async {
        // M3 (17/12/2026): o envio em voo nao espera o intervalo da troca (a excecao aceita), mas conta como trafego da carteira
        // dele: a carteira com passphrase aberta no meio espera ele terminar (ate 10 s) e mais 1,5 s.
        let contada = IntervaloDaTroca.shared.contar(carteira: plano.walletID)
        defer { IntervaloDaTroca.shared.terminou(contada) }
        // Antes de tudo, a revisao tem de ser a mesma que assinou: fechada no meio da assinatura (a rodada mudou), nada e
        // gravado nem enviado. Antes o registro da ordem da 1inch era gravado primeiro, e a revisao fechada nesse instante
        // deixava na lista uma ordem que nunca foi enviada (pentest final de 07/12/2026). Daqui em diante a etapa e
        // "enviando", e a tela nao fecha.
        // O `cancelou` de quando o envio comecou: se a etapa 2 da edicao comecou enquanto ele estava em voo, o resultado
        // dele nao grava nada nela (nona passada da auditoria de 03/11/2026).
        // L-1 (17/12/2026): o refazer, a vencida substituida e a linha do cartao, fotografados aqui, com a trava: o que vale no
        // fim do envio e o que a revisao assinou, mesmo que um travar ou outra carteira escolhida no meio mude o formulario.
        let comeco = trava.withLock { () -> (Operacao, Bool, (renova: Bool, velha: String?, daSolta: String?), Bool)? in
            guard rodada == numero, let atual else { return nil }
            // Auditoria de 19/12/2026, M1: a primeira tentativa desta revisao (nem o "Enviar de novo", nem com a tela ja no
            // incerto). So nela a recusa certa do motor tira o registro da troca sem resposta: depois dela, a primeira pode ter
            // entrado, e a recusa pode ser justamente por isso.
            let primeira = !reenvio && assinadoIncerto == nil
            etapa = .enviando
            progresso = nil
            // O "Cancelar" so na ordem limite nova (nem no reenvio, nem na etapa 2 da edicao ou da renovacao: a antiga ja foi
            // cancelada, e parar ali deixaria o dono sem a antiga e sem a nova), como no iOS.
            if case .limite = atual, !reenvio, cancelarAntes == nil, !cancelou { paradaDoEnvio = LimitSubmitStop() } else { paradaDoEnvio = nil }
            paradaAceita = false
            var renova = false
            if case .limite(let pedido)? = self.operacao { renova = refazer && Self.podeRefazer(pedido) }
            return (atual, cancelou, (renova, substitui, solta), primeira)
        }
        guard let (operacao, cancelouAoComecar, fotoDoFim, primeiraTentativa) = comeco else { return }
        // I1 da auditoria 9: o envio de uma troca de ordem fica marcado ate terminar (`enviosEmCurso`), com a tela fechada ou nao:
        // a pergunta da raiz, a retomada e a conferencia de outra tela nao tocam nesta antiga enquanto isso.
        let marcaDoEnvio = UUID()
        let antigaDoEnvio = trava.withLock { cancelarAntes?.ordem.id.lowercased() }
        if let antigaDoEnvio { Self.travaDasOutras.withLock { Self.enviosEmCurso[marcaDoEnvio] = (instancia, antigaDoEnvio) } }
        // L-3 (17/12/2026): a conferencia da ordem igual da proxima revisao so vale com uma lista lida depois deste envio.
        Ordens.shared.anotarEnvio(carteira: plano.walletID)
        defer { Ordens.shared.anotarEnvio(carteira: plano.walletID) }
        // 17/12/2026 (Play 1016, a ordem nas duas parada em "4 de 4"): toda saida daqui leva o retrato final a tela por evento.
        // Antes o fim (enviada, recusada, incerta) so voltava como resposta de "troca.assinar", e a tela do Android que pediu a
        // assinatura ja tinha saido da composicao no primeiro "enviando": a resposta caia, e a tela ficava no ultimo passo.
        defer { avisar() }
        // Declarado depois do aviso, sai antes dele: a leitura que o ultimo retrato dispara ja ve o envio terminado.
        defer { if antigaDoEnvio != nil { Self.travaDasOutras.withLock { Self.enviosEmCurso[marcaDoEnvio] = nil } } }
        // Pentest de 15/12/2026, F2 (como no iOS): o POST a 1inch so sai com a epoca do travar igual a `epocaDoEnvio` (conferida
        // depois da vez da 1inch, logo antes do pedido); I1: ela vem lida de antes da assinatura.
        // Pentest de 15/12/2026, N1 (como no iOS): o cancelamento (o Cancelar, ou a etapa 1 do Editar e do Renovar) de uma ordem
        // que ja esta numa troca em curso (o lote, outra tela) nao sai. Antes da fila de nonces, para nada ficar anotado.
        if case .cancelar(let antiga, _) = operacao, !cancelouAoComecar,
           let recusa = Renovacoes.segura(antiga, propriaHora: trava.withLock({ horaDaTroca })) {
            trava.withLock {
                motivoDaRecusa = recusa
                notasDaRecusa = []
                ordemRecusada = nil
                etapa = .recusada
            }
            avisar()
            return
        }
        // Pentest de 15/12/2026, F5 (como no iOS): o mesmo na gemea ("Criar tambem na ..."): a ordem que fica entrou numa troca em
        // curso (o lote, outra tela) depois da revisao: a gemea nao sai. A gemea da retomada de uma troca segue a conferencia
        // da propria troca.
        if case .limite(let pedido) = operacao, let alvo = pedido.twinOf, trava.withLock({ cancelarAntes == nil }) {
            let fica: String
            switch alvo {
            case .cow(let uid): fica = uid
            case .oneInch(let hash): fica = hash
            }
            if let recusa = Renovacoes.segura(ids: [fica]) {
                trava.withLock {
                    motivoDaRecusa = recusa
                    notasDaRecusa = []
                    ordemRecusada = nil
                    etapa = .recusada
                }
                avisar()
                return
            }
        }
        // Auditoria 8 de 18/12/2026, item 3 (como o `transmit` do iOS): a etapa 2 so sai com o registro da troca ainda na tentativa
        // que esta revisao conferiu na rede (ou anotou ela mesma). Outra anotada depois (o lote, outra tela): nada e anotado nem
        // enviado, antes da fila de nonces. A anotacao confere de novo, dentro da gravacao dela. Sem o registro, a anotacao recusa
        // com o texto proprio (`.semRegistro`), como antes.
        if case .limite = operacao, cancelouAoComecar, let antiga = trava.withLock({ cancelarAntes?.ordem.id }) {
            let gravada = Renovacoes.chaveDaTentativa(antiga: antiga)
            if !gravada.isEmpty, trava.withLock({ tentativaConferida }) != gravada {
                tentativaMudou(numero, assinado: assinado, reenvio: reenvio)
                return
            }
        }
        let parada = trava.withLock { paradaDoEnvio }
        defer { trava.withLock { if paradaDoEnvio === parada { paradaDoEnvio = nil } } }
        // A troca imediata fora da EVM fica anotada antes de os bytes sairem, como o envio (`UnsureSend`, caca de bugs de
        // 19/12/2026, como no iOS): se a resposta nao vier, ou o app morrer no meio, a Atividade mostra a linha em "Pendentes" e a
        // conta nao monta outra troca por cima dela. Sem o registro gravado nada sai. O "Enviar de novo" grava o mesmo (o mesmo
        // id), e o registro de antes segue valendo se a gravacao nova falhar. Na EVM nada e gravado aqui: a fila de nonces segura.
        var semResposta: UnsureSend?
        if case .troca(let r, _) = operacao,
           let conta = Sessao.shared.metadata.wallets.first(where: { $0.id == plano.walletID })?.account(plano.chain) {
            // c-214: o prazo dos bytes vai junto (Solana, XRP Ledger, Stellar): a conta solta com a prova da rede de que a troca nao
            // entra mais, e nao 30 minutos depois.
            let motor = SendEngines.engine(for: plano.chain)
            let prazo = await motor?.unsureBound(for: plano, signed: assinado, window: .immediate)
            semResposta = UnsureSends.swap(wallet: plano.walletID, chain: plano.chain, address: conta.address, signed: assinado, sold: r.sell,
                                           amount: r.amountIn, bought: r.buy, context: motor?.unsureContext(for: plano), bound: prazo)
        }
        // Auditoria de 19/12/2026, L1: a troca numa rede que grava o registro, e o registro que nao deu para montar (a conta que
        // sumiu com o app travado entre a conferencia e aqui, os bytes sem id): o mesmo que o registro nao gravado, e nada sai.
        var semRegistro = false
        if case .troca = operacao, UnsureSends.applies(to: plano.chain), semResposta == nil { semRegistro = true }
        if semRegistro || semResposta.map({ !EnviosSemResposta.anotar($0) }) == true {
            trava.withLock {
                guard rodada == numero else { return }
                let motivo = Textos.t("Não foi possível montar agora. Tente de novo.")
                if assinadoIncerto != nil {
                    detalheIncerto = motivo
                    etapa = .incerta
                } else {
                    erroDaRevisao = motivo
                    etapa = .revisao
                }
            }
            return
        }
        // A fila de nonces ANTES de qualquer outra anotacao e de qualquer envio (B3, revisao final de 08/12/2026, como no iOS):
        // a gravacao recusada nao e mais engolida. Sem ela nada sai, e nada mais e gravado (o registro da 1inch, o da troca).
        // I3 da auditoria 9: o que a fila desta conta ja tinha antes desta anotacao (`soDesteEnvio`).
        var filaAntes: [PendingEVMTransaction] = []
        if let conta = Sessao.shared.metadata.wallets.first(where: { $0.id == plano.walletID })?.account(plano.chain) {
            filaAntes = Sessao.shared.metadata.pendingEVM?[FilaDeNonces.chave(carteira: plano.walletID, rede: plano.chain, endereco: conta.address)] ?? []
            // A troca imediata na Ethereum sai pela rota privada (protecao de MEV), e a poda espera mais por ela. A
            // "em partes" e da CoW: a autorizacao e o embrulho dela saem pela publica.
            var trocaNaEthereum = false
            if case .troca(let r, _) = operacao { trocaNaEthereum = plano.chain.evmChainID == 1 && !r.inParts }
            // O cancelamento da 1inch na Ethereum tambem sai pela rota privada (revisao de 07/12/2026, como no iOS).
            if case .cancelar(let ordem, .onchain) = operacao, ordem.venue == .oneInch { trocaNaEthereum = plano.chain.evmChainID == 1 }
            guard FilaDeNonces.anotar(carteira: plano.walletID, rede: plano.chain, endereco: conta.address, plano: plano, assinado: assinado,
                                      vende: operacao.vendido?.id, privada: trocaNaEthereum) else {
                trava.withLock {
                    motivoDaRecusa = Textos.t("Não foi possível montar agora. Tente de novo.")
                    notasDaRecusa = []
                    ordemRecusada = nil
                    etapa = .recusada
                }
                avisar()
                return
            }
        }
        // M4 (08/12/2026, como no iOS): editando ou renovando, o registro da troca vai para a lista cifrada ANTES de o cancelamento
        // sair. Gravacao recusada: o cancelamento nao e enviado, e a ordem antiga continua aberta.
        if case .cancelar(let antiga, let via) = operacao, !cancelouAoComecar,
           let (nova, renova) = trava.withLock({ () -> (LimitOrderRequest, Bool)? in
               guard cancelarAntes != nil, case .limite(let pedido)? = self.operacao else { return nil }
               return (pedido, refazer && podeRefazer)
           }) {
            do {
                let hora = try Renovacoes.gravarTroca(nova: nova, antiga: antiga, transacao: via == .onchain ? assinado.last?.id : nil,
                                                      refazer: renova, propriaHora: trava.withLock { horaDaTroca })
                trava.withLock { horaDaTroca = hora }
            } catch {
                // Pentest de 15/12/2026, N1: a troca em curso de outra tela tem o texto proprio; o resto, o de sempre.
                let texto = (error as? LocalizedError)?.errorDescription
                trava.withLock {
                    motivoDaRecusa = texto == LimitReplacements.inProgress ? LimitReplacements.inProgress : LimitReplacements.notSaved
                    notasDaRecusa = []
                    ordemRecusada = nil
                    etapa = .recusada
                }
                avisar()
                return
            }
        }
        // O registro da ordem da 1inch (e, nas duas, o das gemeas), gravado antes de qualquer envio, com o app destravado: a
        // lista e o cancelamento na rede saem dele sem a API da 1inch, e o app travado no meio do envio nao o deixa so na
        // memoria (revisao de seguranca de 07/12/2026, como no iOS). A gravacao recusada nao segura o envio: a tela avisa.
        let registro = await motor.oneInchSigning(plan: plano, signed: assinado)
        var registroNaoGravado = false
        // Gravado como nao enviado (`markedUnsent`, 14/12/2026, como no iOS): vale enquanto este envio esta em curso, e passa a
        // enviado logo antes do POST a 1inch (`beforeOneInch`, abaixo). O app morto antes disso nao deixa uma ordem que ninguem
        // recebeu.
        if let naoEnviado = registro?.markedUnsent {
            do {
                try Sessao.shared.alterar { metadata in Self.gravarRegistro(naoEnviado, rede: plano.chain, em: &metadata) }
            } catch {
                registroNaoGravado = true
                // Ate gravar, o registro vale da memoria (`OneInchSigningMemory`, como no iOS): sem ele a da CoW apareceria
                // como uma ordem simples, com o Editar, enquanto a da 1inch vive (pentest final de 07/12/2026).
                OneInchSigningMemory.shared.remember(naoEnviado, chain: plano.chain)
            }
        }
        // A carteira com passphrase fica fora dos avisos de ordem, decidido antes de enviar, pela carteira do plano:
        // sem ela (travou), fica de fora (setima passada da auditoria de 03/11/2026, como no iOS).
        let avisosDeOrdem = Sessao.shared.metadata.wallets.first(where: { $0.id == plano.walletID })?.hasPassphrase == false
        // A epoca dos avisos antes do envio, como no iOS (decima primeira passada).
        let epocaDosAvisos = Vigias.epocaAgora
        // M1 das ordens (revisao final de 08/12/2026, como no iOS): na etapa 2 de uma edicao ou renovacao, os ids da ordem
        // NOVA (do plano assinado) vao para o registro da troca ANTES do envio. Antes, so depois da resposta: o app fechado no
        // meio (ou a resposta incerta) deixava o registro sem id, e a retomada perguntava "Criar a ordem nova?" com a primeira
        // ja criada.
        // M2 da auditoria de 17/12/2026 (Kit b2074fbb, como no iOS): os ids da tentativa saem das transacoes ja assinadas, antes de
        // qualquer envio. Na EVM, os da ordem EIP-712; no XRP Ledger e na Stellar, o hash da transacao que cria a oferta com o limite
        // de tempo dela, de onde a retomada prova pela rede (`orderPresence`) se ela entrou ou nao entra mais.
        let idsTentados = LimitRenewal.attemptIDs(plan: plano, signed: assinado)
        var antigaDaTroca: String?
        if case .limite = operacao, cancelouAoComecar { antigaDaTroca = trava.withLock { cancelarAntes?.ordem.id } }
        // Auditoria 4 do Kit (17/12/2026), item 4: sem os ids anotados neste aparelho, nada sai. O que esta preparacao anotou
        // (a fila de nonces, o registro da 1inch como nao enviado) sai tambem: nada foi transmitido. O registro da troca fica, e
        // a retomada pergunta de novo.
        // L-4 (17/12/2026): sem ids, ou sem o registro da troca, nada foi anotado: o texto diz isso, e nada sai.
        // M2: a regra do Kit (`attemptIDsRequired`): na EVM com a ordem EIP-712, e sempre no XRP Ledger e na Stellar. Exigida e
        // sem ids (as assinadas nao conferem com o plano), nada sai. Ordem: assinar, anotar (gravado), enviar.
        let exigeIds = LimitRenewal.attemptIDsRequired(plano, signed: assinado)
        // Auditoria 8, item 3: a anotacao so com o registro ainda na tentativa conferida (`.mudou`); anotada, a tentativa gravada
        // agora (a desta revisao) passa a ser a conferida: o reenvio e a remontagem desta revisao a conferem.
        var anotacao = Renovacoes.Anotacao.anotada
        if let antiga = antigaDaTroca, exigeIds {
            let (resultado, chave) = Renovacoes.anotarTentativa(antiga: antiga, ids: idsTentados, esperada: trava.withLock { tentativaConferida })
            anotacao = resultado
            if resultado == .anotada, let chave { trava.withLock { if rodada == numero { tentativaConferida = chave } } }
        }
        if anotacao == .mudou {
            // I3 da auditoria 9: so o que este envio pos na fila sai dela (`soDesteEnvio`).
            if !reenvio, let conta = Sessao.shared.metadata.wallets.first(where: { $0.id == plano.walletID })?.account(plano.chain) {
                FilaDeNonces.esquecer(carteira: plano.walletID, rede: plano.chain, endereco: conta.address,
                                      hashes: Self.soDesteEnvio(plano, assinado, antes: filaAntes))
            }
            let notas = reenvio ? [] : await Self.descartarUmInchNaoEnviada(registro, plano: plano, motor: motor)
            tentativaMudou(numero, assinado: assinado, reenvio: reenvio, notas: notas)
            return
        }
        if anotacao != .anotada {
            // No reenvio a primeira tentativa pode ja ter saido: "Nada foi enviado" nao vale, e fica o texto de sempre.
            // I4 da auditoria 9: com os ids, o registro da troca que existia na conferencia (ou na anotacao desta revisao) saiu
            // depois dela (outro caminho pode ter criado a ordem nova): nada de "monte a ordem de novo", e sim o que conferir antes.
            // Revisao das trocas do Android de 18/12/2026, item 1: com os ids, `.semRegistro` so quer dizer que o registro nao esta
            // la (`anotarTentativa`), e na etapa 2 ele foi gravado antes da etapa 1: saiu. Antes valia so com a tentativa conferida
            // nao vazia, e o registro que ja faltava na conferencia (a conferida "") caia no "monte a ordem de novo".
            let registroSaiu = !idsTentados.isEmpty
            let motivo = anotacao == .semRegistro && !reenvio
                ? (registroSaiu ? Self.registroDaTrocaSaiu
                    : Textos.t("Não foi possível identificar a ordem para registrar a tentativa. Nada foi enviado; monte a ordem de novo."))
                : Textos.t("O envio parou antes desta ordem. A retomada confere antes de enviar.")
            // O reenvio de um incerto: a primeira tentativa pode ja ter saido (as transacoes, a ordem). Nada sai da fila de
            // nonces, e a tela volta ao incerto.
            if reenvio {
                trava.withLock {
                    guard rodada == numero else { return }
                    assinadoIncerto = assinado
                    detalheIncerto = motivo
                    etapa = .incerta
                    // I2 da auditoria 9: sem o registro da troca, o reenvio desta revisao nunca mais sai.
                    if anotacao == .semRegistro { reenvioBarradoNa = numero }
                }
                avisar()
                return
            }
            // I3 da auditoria 9: so o que este envio pos na fila sai dela (`soDesteEnvio`).
            if let conta = Sessao.shared.metadata.wallets.first(where: { $0.id == plano.walletID })?.account(plano.chain) {
                FilaDeNonces.esquecer(carteira: plano.walletID, rede: plano.chain, endereco: conta.address,
                                      hashes: Self.soDesteEnvio(plano, assinado, antes: filaAntes))
            }
            let notas = await Self.descartarUmInchNaoEnviada(registro, plano: plano, motor: motor)
            trava.withLock {
                guard rodada == numero else { return }
                motivoDaRecusa = motivo
                notasDaRecusa = notas
                ordemRecusada = nil
                tituloDaRecusa = Textos.t("A ordem nova não foi criada")
                etapa = .recusada
            }
            avisar()
            return
        }
        // Os ativos da ordem limite ficam lembrados antes do envio (17/12/2026, Play 1016): o app fechado a forca no meio deixava
        // as ordens criadas sem eles, e a lista mostrava o token fora da lista sem nome nem casas. Lembrar sem a ordem nao muda nada.
        if case .limite(let r) = operacao { Self.lembrar([r.sell, r.buy], carteira: plano.walletID) }
        avisar()
        // I1 da auditoria 9: na etapa 2 com uma espera de transacao de antes (a autorizacao, o embrulho), a tentativa e anotada de
        // novo, com os mesmos ids, no primeiro passo do livro (`anotarTentativa`, o `notingAttempt` do Kit): o "60 s depois da
        // tentativa" das conferencias conta da ida ao livro, e nao da anotacao de antes da espera (que pode levar minutos). Recusada
        // (outra tentativa anotada no meio, o registro que saiu, a gravacao recusada), a sessao conferida logo antes do livro diz
        // que nao, e a ordem nao vai a livro nenhum.
        let antigaDaEspera = exigeIds ? antigaDaTroca : nil
        let esperouAntes = Guarda(false)
        let reanotacao = Guarda(Renovacoes.Anotacao.anotada)
        do {
            // A marca de que esta carteira usou a 1inch nesta rede, logo antes de a ordem sair para ela: dali em diante a lista
            // de ordens pergunta a 1inch por esta conta (pentest de 29/11/2026), como no iOS.
            let carteiraDoPlano = plano.walletID, redeDoPlano = plano.chain
            // Bug hunt L8 do iOS (K7): a base guardada com o cancelamento da 1inch, lida ANTES do envio (o envio a consome). A
            // referencia de reserva abaixo grava esta base, e nao nil: a troca de uma ordem da 1inch so segue com a base da prova.
            var baseGuardada: OneInchCancelBase?
            if case .cancelar(let ordem, _) = operacao, ordem.venue == .oneInch { baseGuardada = await motor.oneInchCancelBase(plan: plano) }
            let envio = try await motor.submit(assinado, plan: plano, oneInchGate: { () -> Bool in
                Sessao.shared.alterarOuDepois { metadata in
                    guard let indice = metadata.wallets.firstIndex(where: { $0.id == carteiraDoPlano }) else { return }
                    var redes = metadata.wallets[indice].oneInchChains ?? []
                    guard redes.insert(redeDoPlano.id).inserted else { return }
                    metadata.wallets[indice].oneInchChains = redes
                }
                // A ordem da 1inch vai sair agora: o registro passa a enviado ANTES do POST (14/12/2026, como no iOS). Recusada a
                // gravacao (travado no meio do envio, disco), a ordem NAO vai a 1inch (revisao de 14/12/2026): nas duas, fica so
                // na CoW; so na 1inch, a recusa certa de que nao saiu. Nenhuma ordem chega a 1inch sem a marca gravada.
                guard let enviado = registro?.markedAttempted else { return true }
                do {
                    try Sessao.shared.alterar { metadata in Troca.gravarRegistro(enviado, rede: redeDoPlano, em: &metadata) }
                    return true
                } catch {
                    return false
                }
            }, stillSameSession: {
                // F2: travou (ou travou e destravou) enquanto a ordem esperava a vez da 1inch: a parte da 1inch nao sai do aparelho.
                // I1 da auditoria 9: e a nova anotacao da tentativa, depois da espera, recusada.
                Sessao.shared.fase == .unlocked && Sessao.shared.epocaAtual == epocaDoEnvio && reanotacao.withLock { $0 } == .anotada
            }, progress: { [weak self] passo in
                // O passo do envio da ordem limite chega a tela pelo retrato de sempre (`avisar`), so desta rodada e enquanto envia.
                guard let self else { return }
                // I1 da auditoria 9: a espera das transacoes de antes, e depois dela o primeiro passo do livro (a nova anotacao, uma vez).
                if let antiga = antigaDaEspera {
                    if passo.step == .confirming {
                        esperouAntes.withLock { $0 = true }
                    } else if [.sending, .sendingToCoW, .sendingToOneInch].contains(passo.step),
                              esperouAntes.withLock({ (esperou: inout Bool) -> Bool in
                                  let era = esperou
                                  esperou = false
                                  return era
                              }) {
                        let (resultado, chave) = Renovacoes.anotarTentativa(antiga: antiga, ids: idsTentados,
                                                                            esperada: self.trava.withLock { self.tentativaConferida })
                        if resultado == .anotada, let chave { self.trava.withLock { if self.rodada == numero { self.tentativaConferida = chave } } }
                        reanotacao.withLock { $0 = resultado }
                    }
                }
                let vale = self.trava.withLock { () -> Bool in
                    guard self.rodada == numero, self.etapa == .enviando else { return false }
                    self.progresso = passo
                    return true
                }
                if vale { self.avisar() }
            }, stop: parada)
            // A rede aceitou: o registro da troca sem resposta sai, e a linha que um envio anterior sem resposta deixou em
            // "Pendentes" perde a nota ate a leitura da rede trazer a de verdade (como no iOS).
            if let semResposta {
                EnviosSemResposta.tirar(hash: semResposta.hash, carteira: semResposta.wallet, rede: semResposta.chainID)
                Atividade.shared.assentarEnviado(hash: semResposta.hash, carteira: semResposta.wallet, situacao: .pending(nil))
            }
            let novos = envio.ids
            // A ordem nas duas cuja parte da 1inch foi recusada ou ficou incerta: ela ja foi assinada e vale no contrato. A tela de
            // enviada oferece o cancelamento na rede dela, como no iOS.
            if let assinada = envio.signedOrder { Ordens.shared.lembrarAssinada(assinada, carteira: plano.walletID) }
            // A ordem da 1inch (e, nas duas, as gemeas): ja gravada antes do envio; de novo, inteira (o registro da 1inch e o das
            // gemeas), so se aquela gravacao falhou. Recusada de novo, a nota fica (revisao de 07/12/2026, como no iOS). Sem o
            // `alterarOuDepois`: a gravacao para depois nao diz se deu certo.
            // Nas duas com a trava recusada (a parte da 1inch nao saiu do aparelho, `oneInchLeftDevice` falso; 14/12/2026, como
            // no iOS): o registro gravado antes como nao enviado sai, e nada e gravado como enviado. A remocao recusada nao vira
            // nota: nenhum leitor mostra o registro nao enviado (`OneInchOrderRecords.neverSent`), e a leitura seguinte o tira.
            if let registro, !(await motor.oneInchLeftDevice(plan: plano)) {
                _ = await Self.descartarUmInchNaoEnviada(registro, plano: plano, motor: motor)
                registroNaoGravado = false
            } else if registroNaoGravado || (envio.twin != nil && registro?.twin == nil) {
                do {
                    try Sessao.shared.alterar { metadata in
                        // O envio voltou: a ordem da 1inch ja foi tentada (`markedAttempted`, 14/12/2026).
                        if let registro { Self.gravarRegistro(registro.markedAttempted, rede: plano.chain, em: &metadata) }
                        if let gemea = envio.twin, registro?.twin == nil, metadata.wallets.contains(where: { $0.id == gemea.walletID }) {
                            var lista = metadata.dualTwins ?? []
                            lista.removeAll { $0.id == gemea.id }
                            lista.append(gemea)
                            metadata.dualTwins = lista
                        }
                    }
                    registroNaoGravado = false
                    if let registro { OneInchSigningMemory.shared.forget(hash: registro.record.orderHash) }
                } catch {
                    registroNaoGravado = true
                    // Recusada duas vezes: fica na memoria (a lista e a edicao leem dela) e na fila do proximo destravar; a
                    // lista tenta gravar de novo a cada leitura (`Ordens.gravarNaoGravados`).
                    if let registro {
                        OneInchSigningMemory.shared.remember(registro.markedAttempted, chain: plano.chain)
                        Ordens.gravarNaoGravados()
                    }
                }
            }
            if let gemea = envio.twin, avisosDeOrdem { VigiaDeOrdens.acompanharGemeas(gemea, epoca: epocaDosAvisos) }
            // O cancelamento da 1inch: a transacao e a base no registro, para a prova (a renovacao e o vigia). A gravacao
            // recusada vira nota; a copia na memoria vale ate o app fechar (revisao de 07/12/2026, como no iOS).
            var cancelamentoNaoGravado = false
            if case .cancelar(let ordem, _) = operacao, ordem.venue == .oneInch {
                var enviados = envio.oneInchCancels
                if enviados.isEmpty, let transacao = novos.last, let hash = Hex.decode(ordem.id), hash.count == 32 {
                    enviados = [OneInchCancelReference(orderHash: hash, transaction: transacao, base: baseGuardada)]
                }
                trava.withLock { cancelamentosEnviados = enviados }
                for referencia in enviados {
                    do { try Self.anotarCancelamentoUmInch(referencia) } catch { cancelamentoNaoGravado = true }
                }
            }
            // O cancelamento da CoW na rede: a transacao e a base, para a prova de que a ordem nao executou antes (a etapa 2
            // da edicao, por esta copia, e o vigia das gemeas, pelo registro), como no iOS.
            if case .cancelar(let ordem, _) = operacao, ordem.venue == .cow, !envio.cowCancels.isEmpty {
                trava.withLock { cancelamentosCoWEnviados = envio.cowCancels }
                if trava.withLock({ cancelarAntes != nil }), let referencia = envio.cowCancels.first {
                    Renovacoes.anotarCancelamentoDaTroca(antiga: ordem.id, referencia: referencia)
                }
                for referencia in envio.cowCancels {
                    do { try Self.anotarCancelamentoCoW(referencia) } catch { cancelamentoNaoGravado = true }
                }
            }
            switch operacao {
            case .troca(let r, _): Self.lembrar([r.sell, r.buy], carteira: plano.walletID)
            case .limite(let r):
                Self.lembrar([r.sell, r.buy], carteira: plano.walletID)
                // A gemea criada depois nunca liga o refazer: a ordem que ja existia pode ter o dela.
                // L-1: a foto do comeco do envio, e nao o formulario de agora.
                let (renova, velha, daSolta) = (fotoDoFim.renova && r.twinOf == nil, fotoDoFim.velha, fotoDoFim.daSolta)
                // "Criar de novo": a linha do cartao sai com a ordem enviada (gravado; recusada a gravacao, fica).
                if let daSolta { try? Ordens.dispensarSolta(daSolta) }
                if let antiga = trava.withLock({ cancelou ? cancelarAntes?.ordem : nil }) { Renovacoes.esquecerTroca(antiga: antiga.id, novas: novos) }
                if let velha { Renovacoes.esquecer(velha) }
                // O livro e o prazo saem da ordem enviada: so na CoW, so na 1inch ou nas duas (29/11/2026), como no iOS.
                if renova { Renovacoes.registrar(novos, plano: plano, pedido: r, avisar: avisosDeOrdem, epoca: epocaDosAvisos) }
                // Os avisos de 24 horas antes de vencer e de executada (fora a carteira com passphrase).
                if let uid = novos.first, let bytes = Hex.decode(uid), let vence = CoWProtocol.validTo(ofUID: bytes), avisosDeOrdem {
                    VigiaDeOrdens.acompanhar(id: uid, rede: r.chain, venceEm: Date(timeIntervalSince1970: TimeInterval(vence)), epoca: epocaDosAvisos)
                }
            case .cancelar(let ordem, let via):
                // A ordem sai da lista ate a rede responder; os avisos so saem com o cancelamento confirmado, e
                // o que falha devolve a ordem (terceira passada da auditoria de 03/11/2026).
                Ordens.shared.marcarCancelando(ordem.id, transacao: via == .onchain ? novos.last : nil, rede: ordem.chain, carteira: plano.walletID)
            }
            // Edicao: o cancelamento saiu; a etapa 2 monta a ordem nova na mesma revisao, depois de ele
            // confirmar na rede (o pedido a CoW fora da cadeia nao tem transacao para esperar).
            var descartado = false
            let espera: String?? = trava.withLock { () -> String?? in
                guard rodada == numero, cancelou == cancelouAoComecar else {
                    descartado = true
                    return nil
                }
                assinadoIncerto = nil
                detalheIncerto = nil
                if cancelarAntes != nil, !cancelou, case .cancelar(_, let via) = operacao {
                    if via == .onchain, let transacao = novos.last {
                        etapa = .esperandoCancelamento
                        return .some(transacao)
                    }
                    return .some(nil)
                }
                ids = novos
                notaDaEnviada = ([envio.note, registroNaoGravado ? DualLimitTexts.recordNotSaved : nil,
                                  cancelamentoNaoGravado ? DualLimitTexts.cancelNotSaved : nil] + notasDaProva)
                    .compactMap { $0 }.joined(separator: "\n\n")
                if notaDaEnviada?.isEmpty == true { notaDaEnviada = nil }
                ordemRecusada = envio.signedOrder?.id
                etapa = .enviada
                return nil
            }
            guard !descartado else { return }
            if let espera {
                // D: a ordem antiga foi (ou vai ser) cancelada e a nova ainda nao existe. O aviso "Falta criar a ordem nova", para
                // quando a espera do cancelamento termina, como o do iPhone; sai quando o registro da troca sai (criada,
                // desistida, ou o cancelamento que falhou).
                if avisosDeOrdem, let antiga = trava.withLock({ cancelarAntes?.ordem.id }) {
                    let minutos = OneInchFinality.waitMinutes(plano.chain).high
                    VigiaDeOrdens.marcarEdicaoPendente(antiga: antiga, em: Date().addingTimeInterval(TimeInterval(max(1, minutos) * 60)),
                                                       epoca: epocaDosAvisos)
                }
                avisar()
                if let transacao = espera {
                    // M3 (Kit 3b0c1aa0): com a carteira da ordem longe, a espera para antes da proxima pergunta (`.timedOut`), a
                    // tela fica no incerto com os mesmos bytes, e o acompanhar na volta a ela segue a etapa 2.
                    switch await CancellationWait.untilConfirmed(transacao, chain: plano.chain, stillWanted: aindaQuerida) {
                    case .confirmed: break
                    case .failed(let motivo):
                        // A transacao do cancelamento falhou: a ordem antiga continua aberta, e nada novo e montado.
                        if case .cancelar(let ordem, _) = operacao {
                            Ordens.shared.desmarcarCancelando(ordem.id)
                            Renovacoes.esquecerTroca(antiga: ordem.id)
                        }
                        trava.withLock {
                            guard rodada == numero, cancelou == cancelouAoComecar else { return }
                            motivoDaRecusa = motivo
                            notasDaRecusa = []
                            ordemRecusada = nil
                            etapa = .recusada
                        }
                        avisar()
                        return
                    case .timedOut:
                        // Sem confirmar no prazo: o reenvio dos mesmos bytes, como em qualquer envio incerto. Segue
                        // acompanhando o cancelamento, e a etapa 2 continua sozinha quando ele confirmar, como no
                        // iOS (terceira passada da auditoria de 03/11/2026).
                        guard trava.withLock({ () -> Bool in
                            guard rodada == numero, cancelou == cancelouAoComecar else { return false }
                            ids = novos
                            assinadoIncerto = assinado
                            etapa = .incerta
                            return true
                        }) else { return }
                        avisar()
                        let rede = plano.chain
                        let dona = plano.walletID
                        Task {
                            // M3 (17/12/2026): a espera conta como trafego da carteira da ordem e para quando ela deixa de estar
                            // aberta (`stillWanted`); a etapa 2 fica para o acompanhar na volta, o "Enviar de novo" ou a retomada.
                            let contada = IntervaloDaTroca.shared.contar(carteira: dona)
                            defer { IntervaloDaTroca.shared.terminou(contada) }
                            guard trava.withLock({ !edicaoLonge }),
                                  case .confirmed = await CancellationWait.untilConfirmed(transacao, chain: rede, stillWanted: aindaQuerida),
                                  trava.withLock({ rodada == numero && etapa == .incerta && !cancelou && !edicaoLonge }) else { return }
                            await continuarEdicao(numero, de: [.incerta])
                        }
                        return
                    }
                }
                await continuarEdicao(numero, de: espera == nil ? [.enviando] : [.esperandoCancelamento])
            }
        } catch let recusa as TradeRefusedForSure where recusa.sessionChanged || (reenvio && recusa.stoppedByOwner) {
            // Auditoria 2, 3 e 4 do Kit (17/12/2026), como no iOS (2b4a2353): o motor conferiu a sessao antes de uma transmissao
            // ou do livro, e o app tinha travado depois do toque. Nao e recusa de vez: nada sai do registro da troca (a retomada
            // confere a presenca antes de enviar de novo), as assinadas nunca transmitidas (`unbroadcast`) saem da fila de nonces,
            // e a tela volta a revisao com o aviso. No "Enviar de novo" a primeira tentativa pode ja ter saido: a tela volta ao
            // incerto, e o aviso nunca diz que nada foi enviado (nem o da troca, que diz que ela nao foi), so o do meio do envio,
            // com as notas do motor (o que ja tinha saido, `EVMTradeEngine.swapMayHaveGone`).
            if !recusa.unbroadcast.isEmpty,
               let conta = Sessao.shared.metadata.wallets.first(where: { $0.id == plano.walletID })?.account(plano.chain) {
                FilaDeNonces.esquecer(carteira: plano.walletID, rede: plano.chain, endereco: conta.address, hashes: recusa.unbroadcast)
            }
            // L2 (auditoria de 19/12/2026): nada saiu nesta tentativa; na primeira, o registro da troca sem resposta sai junto.
            if primeiraTentativa, let semResposta { Self.tirarSemResposta(semResposta) }
            let notasDoDescarte = await Self.descartarUmInchNaoEnviada(registro, plano: plano, motor: motor)
            let meio = Textos.t("O app travou no meio do envio. O que não tinha saído não foi enviado; destrave e tente de novo.")
            let primeira: String
            let reanotada = reanotacao.withLock { $0 }
            // I1 da auditoria 9: parou pela nova anotacao da tentativa recusada, com o app destravado na mesma sessao: o texto dela
            // (o registro que saiu, o de I4; o resto, o do meio do envio), e nunca "o app travou".
            if reanotada != .anotada, Sessao.shared.fase == .unlocked, Sessao.shared.epocaAtual == epocaDoEnvio {
                primeira = reanotada == .semRegistro ? Textos.t("Confira em Ordens abertas e na Atividade antes de criar outra.")
                    : Textos.t("O envio parou antes desta ordem. A retomada confere antes de enviar.")
            } else if reenvio || recusa.notes.contains(EVMTradeEngine.swapMayHaveGone) {
                // Auditoria 5 do Kit (17/12/2026), INFO 1: a nota `swapMayHaveGone` diz que uma tentativa anterior ja entregou
                // transacoes desta troca a rede: o aviso tambem nao diz que ela nao foi enviada.
                primeira = meio
            } else if case .troca = operacao {
                primeira = recusa.reason
            } else {
                primeira = recusa.notes.isEmpty ? Textos.t("O app travou antes do envio. Nada foi enviado; destrave e tente de novo.") : meio
            }
            let texto = ([primeira] + recusa.notes + notasDoDescarte).joined(separator: " ")
            trava.withLock {
                guard rodada == numero, cancelou == cancelouAoComecar else { return }
                if reenvio {
                    ids = assinado.map(\.id)
                    assinadoIncerto = assinado
                    detalheIncerto = texto
                    etapa = .incerta
                    // I2 da auditoria 9: outra tentativa anotada no meio, ou o registro que saiu: este reenvio nunca mais sai.
                    if reanotada == .mudou || reanotada == .semRegistro { reenvioBarradoNa = numero }
                } else {
                    erroDaRevisao = texto
                    etapa = .revisao
                }
            }
        } catch let recusa as TradeRefusedForSure where semResposta != nil {
            // Auditoria de 19/12/2026, M1 e L2: a troca fora da EVM que o motor prova que nao saiu (os bytes que nao conferem, a
            // simulacao recusada por todos os provedores da Solana, o XRP Ledger antes do primeiro byte ou com o primeiro passo
            // recusado de vez). Na primeira tentativa, o registro da troca sem resposta sai (antes a conta ficava presa 30
            // minutos ou mais por uma troca que nunca saiu) e a tela volta a revisao com o motivo. No "Enviar de novo", ou com a
            // tela ja no incerto, a primeira pode ter entrado (a simulacao recusa justamente por isso): o registro fica, e a tela
            // segue no incerto, sem dizer que nada foi enviado.
            if primeiraTentativa, let semResposta {
                Self.tirarSemResposta(semResposta)
                trava.withLock {
                    guard rodada == numero, cancelou == cancelouAoComecar else { return }
                    ids = []
                    assinadoIncerto = nil
                    detalheIncerto = nil
                    erroDaRevisao = ([recusa.reason] + recusa.notes).joined(separator: " ")
                    etapa = .revisao
                }
            } else {
                trava.withLock {
                    guard rodada == numero, cancelou == cancelouAoComecar else { return }
                    ids = assinado.map(\.id)
                    assinadoIncerto = assinado
                    detalheIncerto = Textos.t("Não foi possível confirmar a transmissão. Confira a Atividade antes de enviar de novo.")
                    etapa = .incerta
                }
                if let semResposta { Atividade.shared.anotarEnviado(semResposta.entry(unanswered: EnviosSemResposta.nota), carteira: semResposta.wallet) }
            }
        } catch let recusa as TradeRefusedForSure {
            // Auditoria 3 do Kit (17/12/2026), L-B/L-C: as transacoes assinadas que o motor com certeza nao transmitiu (o app que
            // travou antes da autorizacao, o plano vencido sem nada enviado) saem da fila de nonces anotada antes do envio, como
            // no lote (`releaseNonces`). So estas: as transmitidas ficam.
            if !recusa.unbroadcast.isEmpty,
               let conta = Sessao.shared.metadata.wallets.first(where: { $0.id == plano.walletID })?.account(plano.chain) {
                FilaDeNonces.esquecer(carteira: plano.walletID, rede: plano.chain, endereco: conta.address, hashes: recusa.unbroadcast)
            }
            // O cancelamento da etapa 1 recusado: a ordem antiga continua, e o registro da troca sai (como no iOS).
            if case .cancelar(let antiga, _) = operacao, !cancelouAoComecar, trava.withLock({ cancelarAntes != nil }) {
                Renovacoes.esquecerTroca(antiga: antiga.id)
            }
            // A ordem nova recusada de vez: os ids tentados saem do registro da troca, e a retomada volta a perguntar.
            if let antigaDaTroca { Renovacoes.limparTentativa(antiga: antigaDaTroca, ids: idsTentados) }
            let notasDoDescarte = await Self.descartarUmInchNaoEnviada(registro, plano: plano, motor: motor)
            // A CoW diz que recusou, com o motivo: enviar de novo nao muda nada. O que entrou na rede
            // antes e a ordem assinada ficam na tela, e a ordem continua acompanhada, como no iOS. Os ativos
            // ficam lembrados: a ordem guardada mostra nome e casas mesmo depois de sair do saldo.
            if case .limite(let r) = operacao { Self.lembrar([r.sell, r.buy], carteira: plano.walletID) }
            if let ordem = recusa.signedOrder {
                Ordens.shared.lembrarAssinada(ordem, carteira: plano.walletID)
                if let bytes = Hex.decode(ordem.id), let vence = CoWProtocol.validTo(ofUID: bytes), avisosDeOrdem {
                    VigiaDeOrdens.acompanhar(id: ordem.id, rede: ordem.chain, venceEm: Date(timeIntervalSince1970: TimeInterval(vence)), epoca: epocaDosAvisos)
                }
            }
            trava.withLock {
                guard rodada == numero, cancelou == cancelouAoComecar else { return }
                ids = []
                assinadoIncerto = nil
                detalheIncerto = nil
                motivoDaRecusa = recusa.reason
                // So o cancelamento na cadeia foi esperado ate confirmar: o pedido a CoW fora dela nao tem como.
                // O pedido fora dela foi aceito pela CoW, sem confirmacao na cadeia: a nota diz isso, e onde conferir
                // (decima primeira passada).
                notasDaRecusa = recusa.notes + (!cancelou || cancelarAntes == nil ? [] : cancelarAntes?.via == .onchain
                    ? [Textos.t("A ordem anterior já tinha sido cancelada.")]
                    : [Textos.t("O pedido de cancelamento da ordem anterior foi aceito pela CoW. Confira em Ordens abertas.")]) + notasDoDescarte
                    // A ordem da CoW ja assinada: o que fazer com ela, numa frase (como no iOS).
                    + (recusa.signedOrder.map { $0.venue != .oneInch } == true ? [SignedOrders.refusedNote] : [])
                ordemRecusada = recusa.signedOrder?.id
                // A recusa da 1inch nao e a da CoW: o titulo diz quem recusou, como no iOS.
                // O dono cancelou antes de a ordem ir a um livro: o mesmo fim da recusa certa, com o titulo dele (como no iOS).
                tituloDaRecusa = recusa.stoppedByOwner ? Textos.t("Envio cancelado")
                    : recusa.signedOrder?.venue == .oneInch ? Textos.t("A 1inch recusou a ordem") : nil
                etapa = .recusada
            }
        } catch let incerta as TradeSubmissionUncertain {
            let notasDoDescarte = await Self.descartarUmInchNaoEnviada(registro, plano: plano, motor: motor)
            // A ordem assinada saiu para a CoW sem resposta certa: o mesmo incerto, mais o que ja entrou na
            // rede, o acompanhamento e o cancelamento na cadeia, como no iOS (segunda passada da auditoria de 03/11/2026).
            let ordem = incerta.signedOrder
            if case .limite(let r) = operacao { Self.lembrar([r.sell, r.buy], carteira: plano.walletID) }
            Ordens.shared.lembrarAssinada(ordem, carteira: plano.walletID)
            if let bytes = Hex.decode(ordem.id), let vence = CoWProtocol.validTo(ofUID: bytes), avisosDeOrdem {
                VigiaDeOrdens.acompanhar(id: ordem.id, rede: ordem.chain, venceEm: Date(timeIntervalSince1970: TimeInterval(vence)), epoca: epocaDosAvisos)
            }
            trava.withLock {
                guard rodada == numero, cancelou == cancelouAoComecar else { return }
                ids = assinado.map(\.id)
                assinadoIncerto = assinado
                detalheIncerto = incerta.detail
                notasDaRecusa = incerta.notes + notasDoDescarte
                ordemRecusada = ordem.id
                etapa = .incerta
            }
            if let semResposta { Atividade.shared.anotarEnviado(semResposta.entry(unanswered: EnviosSemResposta.nota), carteira: semResposta.wallet) }
        } catch {
            let notasDoDescarte = await Self.descartarUmInchNaoEnviada(registro, plano: plano, motor: motor)
            trava.withLock {
                guard rodada == numero, cancelou == cancelouAoComecar else { return }
                ids = assinado.map(\.id)
                assinadoIncerto = assinado
                notasDaRecusa = notasDoDescarte
                detalheIncerto = (error as? LocalizedError)?.errorDescription
                etapa = .incerta
            }
            // A troca sem resposta ja aparece em "Pendentes", como o envio: o registro gravado antes do envio fica, e a tela
            // oferece fechar e acompanhar na Atividade.
            if let semResposta { Atividade.shared.anotarEnviado(semResposta.entry(unanswered: EnviosSemResposta.nota), carteira: semResposta.wallet) }
        }
    }

    /// A troca fora da EVM que com certeza nao saiu (auditoria de 19/12/2026, M1 e L2): o registro gravado antes do envio sai, e a
    /// linha que ele punha em "Pendentes" tambem. Travado no meio, `tirar` deixa para o destravar.
    static func tirarSemResposta(_ registro: UnsureSend) {
        EnviosSemResposta.tirar(hash: registro.hash, carteira: registro.wallet, rede: registro.chainID)
        Atividade.shared.retirarEnviado(hash: registro.hash, carteira: registro.wallet)
    }

    /// O registro da ordem da 1inch, o das gemeas e a marca de que a carteira usou a 1inch nesta rede, numa gravacao so
    /// (o `DualLimitTwinStore.addSigning` do iOS).
    static func gravarRegistro(_ registro: OneInchSigning, rede: Chain, em metadata: inout Metadata) {
        metadata.oneInchOrders = OneInchOrderRecords.adding(registro.record, to: metadata.oneInchOrders)
        // A marca de que a da 1inch pode ter saido nunca volta a "nao saiu" (`DualLimitTwin.adding`, 14/12/2026, como no iOS).
        if let gemea = registro.twin { metadata.dualTwins = DualLimitTwin.adding(gemea, to: metadata.dualTwins) }
        if let indice = metadata.wallets.firstIndex(where: { $0.id == registro.record.walletID }) {
            var redes = metadata.wallets[indice].oneInchChains ?? []
            redes.insert(rede.id)
            metadata.wallets[indice].oneInchChains = redes
        }
    }

    /// O envio parou antes de a ordem da 1inch sair do aparelho: o registro gravado antes sai, como no iOS. Sem saber se
    /// saiu, fica. A remocao recusada (travado, gravacao falhou) volta como nota para a tela (revisao de 07/12/2026).
    static func descartarUmInchNaoEnviada(_ registro: OneInchSigning?, plano: SigningPlan, motor: any TradeEngine) async -> [String] {
        guard let registro, !(await motor.oneInchLeftDevice(plan: plano)) else { return [] }
        OneInchSigningMemory.shared.forget(hash: registro.record.orderHash)
        do {
            try Sessao.shared.alterar { metadata in
                metadata.oneInchOrders?.removeAll { $0.orderHash == registro.record.orderHash }
                if metadata.oneInchOrders?.isEmpty == true { metadata.oneInchOrders = nil }
                if let gemea = registro.twin { metadata.dualTwins?.removeAll { $0.id == gemea.id } }
                if metadata.dualTwins?.isEmpty == true { metadata.dualTwins = nil }
            }
            return []
        } catch {
            // Pentest de 15/12/2026, N5 (como no iOS): a remocao fica para o proximo destravar.
            let hash = registro.record.orderHash
            let gemea = registro.twin?.id
            Sessao.shared.alterarOuDepois { metadata in
                metadata.oneInchOrders?.removeAll { $0.orderHash == hash }
                if metadata.oneInchOrders?.isEmpty == true { metadata.oneInchOrders = nil }
                if let gemea { metadata.dualTwins?.removeAll { $0.id == gemea } }
                if metadata.dualTwins?.isEmpty == true { metadata.dualTwins = nil }
            }
            return [DualLimitTexts.unsentRecordNotRemoved]
        }
    }

    /// O cancelamento da 1inch que saiu: a transacao e a base no registro das gemeas e no da ordem (o
    /// `DualLimitTwinStore.noteOneInchCancel` do iOS). A copia na memoria fica de qualquer jeito; a gravacao recusada volta como
    /// erro.
    static func anotarCancelamentoUmInch(_ referencia: OneInchCancelReference) throws {
        OneInchCancelMemory.remember(referencia)
        let hash = referencia.hashText
        try Sessao.shared.alterar { metadata in
            if var lista = metadata.dualTwins, let indice = lista.firstIndex(where: { $0.oneInchHash.lowercased() == hash }) {
                lista[indice].oneInchCancelTx = referencia.transaction
                lista[indice].oneInchCancelBase = referencia.base
                lista[indice].oneInchCancelProved = nil
                metadata.dualTwins = lista
            }
            metadata.oneInchOrders = OneInchOrderRecords.noting(cancel: referencia.transaction, base: referencia.base, hash: hash,
                                                                in: metadata.oneInchOrders)
            // G1 do "Renovar todas" (14/12/2026, pedido do dono, como no iOS): a transacao e a base tambem no registro da troca
            // desta antiga (a so da 1inch pelo id, a irma da 1inch de um par pelo hash), na mesma gravacao. Antes so o registro
            // das gemeas e o da ordem recebiam, e a prova da troca (`requireOneInchClosed`) ficava sem base.
            if var trocas = metadata.limitRenewals {
                for registro in trocas {
                    guard let substituicao = registro.replacement,
                          (substituicao.oldVenue == .oneInch ? substituicao.oldOrderID : substituicao.oneInchHash)?.lowercased() == hash
                    else { continue }
                    trocas = LimitReplacements.updatingOneInchCancel(oldOrderID: substituicao.oldOrderID, reference: referencia, in: trocas)
                }
                metadata.limitRenewals = trocas
            }
        }
    }

    /// A prova lida: fica no registro das gemeas e no da ordem (o `DualLimitTwinStore.noteOneInchProved` do iOS).
    static func anotarProvaUmInch(hash: String) throws {
        OneInchCancelMemory.markProved(hash: hash)
        let hash = hash.lowercased()
        try Sessao.shared.alterar { metadata in
            if var lista = metadata.dualTwins, let indice = lista.firstIndex(where: { $0.oneInchHash.lowercased() == hash }) {
                lista[indice].oneInchCancelProved = true
                metadata.dualTwins = lista
            }
            if var registros = metadata.oneInchOrders, let indice = registros.firstIndex(where: { $0.orderHash == hash }) {
                registros[indice].cancelProved = true
                metadata.oneInchOrders = registros
            }
        }
    }

    /// Os tokens fora da lista que ja passaram por uma troca: as ordens abertas resolvem o nome
    /// deles depois (o `TradedAssets` do iOS).
    static func lembrar(_ ativos: [Asset], carteira: UUID) {
        // Depois do envio: vale mesmo que o app tenha travado durante ele. A lista e o mapa da carteira (`lembrarTrocados`).
        Sessao.shared.alterarOuDepois { metadata in metadata.lembrarTrocados(ativos, carteira: carteira) }
    }

    func retransmitir() async {
        let preparo = trava.withLock { () -> ([SignedTransaction], SigningPlan, any TradeEngine, Int)? in
            guard etapa == .incerta, let assinadoIncerto, let plano, let motor = TradeEngines.engine(for: plano.chain) else { return nil }
            // Marca o envio na mesma trava em que confere: dois toques no mesmo quadro nao enviam duas vezes, e a
            // etapa 2 da edicao nao comeca com ele em voo (nona passada).
            etapa = .enviando
            return (assinadoIncerto, plano, motor, rodada)
        }
        guard let (assinado, plano, motor, numero) = preparo else { return }
        guard Sessao.shared.fase == .unlocked else {
            trava.withLock { if rodada == numero, etapa == .enviando { etapa = .incerta } }
            return
        }
        await transmitir(assinado, plano: plano, motor: motor, numero: numero, epocaDoEnvio: Sessao.shared.epocaAtual, reenvio: true)
    }

    /// "troca.pararEnvio": o "Cancelar" da espera do envio da ordem limite. O motor decide num ponto so, logo antes de a ordem
    /// ir a um livro; o toque que chega depois dele nao tem efeito, e a tela mostra o resultado de verdade.
    func pararEnvio() {
        guard let parada = trava.withLock({ etapa == .enviando ? paradaDoEnvio : nil }), parada.request() else { return }
        trava.withLock { if paradaDoEnvio === parada { paradaAceita = true } }
        avisar()
    }

    /// A troca pela CoW: o id devolvido e o UID da ordem, e a tela acompanha o preenchimento. A
    /// ordem limite nao: ela espera o preco, e o andamento fica em Ordens abertas.
    private var ordemDaCoW: Bool {
        guard case .troca = atual else { return false }
        return plano?.transactions.last is EIP712ValidatedMessage
    }

    /// Pergunta pelo que ja saiu: na ordem da CoW, o preenchimento; na transacao, a confirmacao.
    /// Na troca incerta, a rede (ou a CoW) conhecer o que foi assinado quer dizer que saiu.
    func acompanhar() async {
        // A rodada e os ids de quando a leitura comecou: uma leitura lenta da troca anterior, que volta depois de
        // o dono fechar e mandar outra, nao grava nada nesta (sexta passada da auditoria de 03/11/2026).
        let (plano, ids, cow, numero) = trava.withLock { (plano, ids, ordemDaCoW, rodada) }
        guard let plano, !ids.isEmpty,
              let conta = Sessao.shared.metadata.wallets.first(where: { $0.id == plano.walletID })?.account(plano.chain) else { return }
        // M3 das auditorias de 17/12/2026: o UID da CoW e os ids das transacoes levam o endereco da carteira do plano. So com ela
        // escolhida e o app destravado; senao nada sai, e a tela fica com o ultimo retrato. A leitura conta como trafego dela.
        guard Sessao.shared.fase == .unlocked, Sessao.shared.metadata.selectedWalletID == plano.walletID else { return }
        let contada = IntervaloDaTroca.shared.contar(carteira: plano.walletID)
        defer { IntervaloDaTroca.shared.terminou(contada) }
        if cow {
            guard let motor = TradeEngines.engine(for: plano.chain), let uid = ids.first else { return }
            do {
                let lido = try await motor.orderProgress(id: uid, account: conta)
                trava.withLock {
                    guard rodada == numero, self.ids == ids else { return }
                    andamento = lido
                    semAndamento = false
                    if etapa == .incerta {
                        assinadoIncerto = nil
                        etapa = .enviada
                    }
                }
            } catch {
                trava.withLock { if rodada == numero, self.ids == ids { semAndamento = true } }
            }
            return
        }
        guard plano.transactions.last is EIP712ValidatedMessage == false, let envio = SendEngines.engine(for: plano.chain) else { return }
        // Todas as transacoes do plano, e nao so a ultima: uma perna do meio que reverte nao some atras de uma
        // ultima confirmada (`TradeOutcome`, como no iOS).
        var lidas = trava.withLock { situacoes }
        // C9 (08/12/2026, como no iOS): a troca antes; confirmada, a autorizacao antes dela nem e lida.
        // A lista do que falta e refeita a cada resposta (`TradeOutcome.readPass`, B4, como no iOS).
        let redeDoPlano = plano.chain
        lidas = await TradeOutcome.readPass(plano, ids: ids, statuses: lidas) { await envio.status($0, chain: redeDoPlano) }
        let resultado = TradeOutcome.of(plano, ids: ids, statuses: lidas)
        let editar = trava.withLock { () -> Bool in
            guard rodada == numero, self.ids == ids else { return false }
            situacoes = lidas
            switch resultado {
            case .pending: situacao = .pending
            case .done(let detalhe): situacao = .confirmed(detail: detalhe)
            case .failed(let motivo, let saiuParte):
                situacao = .failed(reason: motivo)
                parcial = saiuParte
            }
            // Na edicao, o cancelamento confirmado nao encerra: segue a etapa 2 (a ordem nova), aqui ou pela espera do
            // cancelamento, o que chegar antes (setima e oitava passadas da auditoria de 03/11/2026).
            guard etapa == .incerta, case .done = resultado else { return false }
            if cancelarAntes != nil, !cancelou { return true }
            assinadoIncerto = nil
            etapa = .enviada
            return false
        }
        if editar { await continuarEdicao(numero, de: [.incerta]) }
    }

    /// O saldo da rede da troca lido de novo: a tela chama ao abrir e ao trocar de rede.
    func lerSaldo() async {
        guard let rede = trava.withLock({ chain }) else { return }
        await Saldos.shared.atualizarRede(rede)
    }

    /// Edicao: o cancelamento da ordem antiga confirmou (ou foi o pedido a CoW, que nao tem transacao); a
    /// etapa 2 monta a ordem nova na mesma revisao.
    private func continuarEdicao(_ numero: Int, de esperadas: Set<Etapa>) async {
        // "Renovar todas", fase A (M4, como no iOS): esta revisao so cancela e grava o registro; as novas vem depois de uma
        // espera so, pela pergunta "Criar a ordem nova agora?" (fase B).
        let paraNaFaseA = trava.withLock { () -> Bool in
            guard renovacao, rodada == numero, !cancelou, cancelarAntes != nil, esperadas.contains(etapa) else { return false }
            etapa = .enviada
            faseAConcluida = true
            return true
        }
        if paraNaFaseA {
            avisar()
            return
        }
        // M3 (como no iOS): a etapa 2 da mesma sessao compara o preco da ordem nova com o de agora. Abaixo de metade do mercado,
        // para aqui (o registro fica para a pergunta, que manda criar de novo pela troca).
        let bloqueada = trava.withLock { () -> Bool in
            guard rodada == numero, case .limite(let nova)? = operacao else { return false }
            let conferencia = LimitResumeCheck.of(amountIn: nova.amountIn, minimumOut: nova.minimumOut, sellDecimals: nova.sell.decimals,
                                                  buyDecimals: nova.buy.decimals, sellPrice: Saldos.shared.precoFirme(nova.sell),
                                                  buyPrice: Saldos.shared.precoFirme(nova.buy))
            let texto = conferencia.text(sell: nova.sell.symbol, amount: Fmt.decimalSimples(nova.amountIn, casas: nova.sell.decimals),
                                         buy: nova.buy.symbol, minimum: Fmt.decimalSimples(nova.minimumOut, casas: nova.buy.decimals))
            // C2: abaixo do mercado de agora, sem ser a metade: o mesmo aviso com a porcentagem e o aceite explicito da retomada
            // ("Criar mesmo assim"). Sem o aceite, a ordem nova nao e montada; "Voltar" deixa o registro para a pergunta.
            // Baixo 6 do fecho de 08/12/2026: sem preco de mercado agora (`.unknown`), o mesmo aceite, como na retomada e no iOS.
            if conferencia.needsConsent, !aceitouAbaixoNaEdicao, !cancelou, esperadas.contains(etapa) {
                abaixoNaEdicao = (numero, etapa)
                motivoDaRecusa = texto
                notasDaRecusa = []
                ordemRecusada = nil
                tituloDaRecusa = Textos.t("A ordem nova ainda não foi criada")
                etapa = .recusada
                return true
            }
            guard conferencia.blocks else { return false }
            motivoDaRecusa = texto
            notasDaRecusa = []
            ordemRecusada = nil
            // A3 (caca de bugs de 09/12/2026, como no iOS): quem parou foi o app (preco abaixo da metade do mercado), e nao a
            // CoW; sem titulo proprio, a tela dizia "A CoW diz que recusou a ordem".
            tituloDaRecusa = Textos.t("A ordem nova não foi criada")
            etapa = .recusada
            return true
        }
        if bloqueada {
            avisar()
            return
        }
        // Confere e marca na mesma trava: a espera do cancelamento, a leitura da tela incerta e o "Enviar de novo"
        // podem chegar juntos, e a etapa 2 so comeca uma vez, nesta revisao, e so da etapa que cada um esperava (um
        // reenvio em voo nao a deixa comecar; oitava e nona passadas da auditoria de 03/11/2026). O resultado do
        // cancelamento nao passa para a ordem nova.
        let segue = trava.withLock { () -> Bool in
            guard rodada == numero, !cancelou, cancelarAntes != nil, esperadas.contains(etapa) else { return false }
            cancelou = true
            self.plano = nil
            ids = []
            assinadoIncerto = nil
            situacao = .pending
            situacoes = [:]
            parcial = false
            andamento = nil
            semAndamento = false
            etapa = .montando
            return true
        }
        guard segue else { return }
        avisar()
        await montar(numero)
    }

    /// C2: o "Criar mesmo assim" da etapa 2 parada abaixo do mercado: segue dali, com o aceite gravado so nesta revisao.
    func criarAbaixoDoMercado() async {
        let seguir = trava.withLock { () -> (Int, Etapa)? in
            guard let parada = abaixoNaEdicao, parada.rodada == rodada, etapa == .recusada, !cancelou else { return nil }
            abaixoNaEdicao = nil
            aceitouAbaixoNaEdicao = true
            motivoDaRecusa = nil
            tituloDaRecusa = nil
            etapa = parada.etapa
            return (parada.rodada, parada.etapa)
        }
        guard let (numero, antes) = seguir else { return }
        avisar()
        await continuarEdicao(numero, de: [antes])
    }

    /// Fecha a revisao. Transmitindo, nao fecha. Devolve se algo saiu (a troca, a ordem ou o
    /// cancelamento, ou a etapa 1 da edicao): o formulario volta limpo e as ordens releem.
    @discardableResult
    func fechar() -> Bool {
        trava.withLock {
            // Transmitindo, ou esperando o cancelamento da edicao confirmar (a ordem antiga ja saiu), nao fecha.
            guard etapa != .enviando, etapa != .esperandoCancelamento else { return false }
            let saiu = etapa == .enviada || etapa == .incerta || cancelou
            // Depois de uma troca enviada: o saldo agora e de novo quando a rede deve ter confirmado.
            if etapa == .enviada || etapa == .incerta, let rede = operacao?.rede {
                Task.detached {
                    await Saldos.shared.atualizarRede(rede)
                    try? await Task.sleep(nanoseconds: UInt64(rede.typicalConfirmationSeconds + 10) * 1_000_000_000)
                    await Saldos.shared.atualizarRede(rede)
                }
            }
            let formulario = operacao.map { !$0.cancela } ?? false
            etapa = .formulario
            rodada += 1
            plano = nil
            operacao = nil
            cancelarAntes = nil
            cancelou = false
            horaDaTroca = nil
            tentativaConferida = nil
            erroDaRevisao = nil
            falhaDaMontagem = nil
            if saiu, formulario {
                textoDoValor = ""
                textoDoPreco = ""
                // O aceite do preco vale por ordem, como no iOS (sexta passada da auditoria de 03/11/2026).
                precoAceito = nil
                precoAuto = nil
                chaveDoAlvo = nil
                versaoDoValor += 1
                versaoDoRecebido += 1
                versaoDoPreco += 1
                limparRecebido()
                cotacao = nil
                chaveDaCotacao = nil
                impactoAceito = nil
                taxaAceita = nil
                semComparacaoAceita = nil
                semComparacaoCaiu = false
                abaixoDoMercadoAceito = nil
                abaixoDoMercadoCaiu = false
                edicao = nil
                preencherAlvo()
            }
            return saiu
        }
    }

    // MARK: As outras telas

    /// Editar uma ordem abre a tela propria: so a ordem limite, com os valores dela (o que falta
    /// vender, o preco dela e o prazo mais perto do que restava).
    static func editar(_ ordem: OpenOrder, carteira dona: UUID, tela: Int? = nil) throws -> Troca {
        // A elegibilidade do "Editar" conferida tambem aqui, e nao so na tela (fecho de 08/12/2026): a mesma regra da linha
        // (`Ordens.editavel`: confirmada por uma fonte, so da CoW, sem irma na 1inch, sem pedido de cancelar pendente) e uma
        // carteira que assina. Um pedido `troca.editar` montado fora da tela nao abre a edicao de uma ordem que ela nao oferece.
        // A da 1inch e as gemeas nas duas (10/12/2026, como no iOS): a edicao so do "Refazer quando vencer", com a mesma regra
        // da linha (`Ordens.soRefazer`); nas gemeas, a da 1inch vem da mesma linha da lista.
        let irma = Ordens.editavel(ordem) ? nil : Ordens.shared.irmaNaLista(ordem)
        let soRefazer = !Ordens.editavel(ordem) && Ordens.soRefazer(ordem, irma: irma, carteira: dona)
        guard Ordens.editavel(ordem) || soRefazer, Sessao.shared.metadata.wallets.first(where: { $0.id == dona })?.isWatchOnly == false else {
            throw Nucleo.Falha(erro: "troca.naoEdita")
        }
        guard let via = Ordens.maisSeguro(ordem.cancellations),
              let sell = Ordens.resolver(ordem.sellAssetID, listado: ordem.sell, rede: ordem.chain),
              let buy = Ordens.resolver(ordem.buyAssetID, listado: ordem.buy, rede: ordem.chain),
              TradeEngines.engine(for: ordem.chain)?.supportsLimitOrders == true,
              // Na EVM, so com cancelamento na cadeia: sem transacao nao ha prova, e a antiga saia sem a nova (como no iOS).
              ordem.chain.family != .evm || via == .onchain else { throw Nucleo.Falha(erro: "troca.naoEdita") }
        let troca = Troca(alvo: "edicao")
        troca.trava.withLock {
            troca.tela = tela
            troca.acompanharCarteira()
            troca.reiniciar(ordem.chain)
            troca.modo = .limite
            troca.sell = sell
            troca.buy = buy
            troca.textoDoValor = Fmt.decimalSimples(ordem.remainingSell, casas: sell.decimals)
            let vendido = Saldos.decimal(ordem.remainingSell, casas: sell.decimals)
            if LimitPriceSide.of(sell: sell, buy: buy) == .buy {
                // Na compra, o preco do comprado, exato: lido de novo, ele da o mesmo minimo da ordem.
                if let texto = LimitPriceSide.buyPriceText(amountIn: ordem.remainingSell, minimumOut: ordem.minimumBuy, sellDecimals: sell.decimals,
                                                           buyDecimals: buy.decimals, separator: NumberStyle.current.decimal) {
                    troca.textoDoPreco = texto
                    troca.precoAuto = nil
                }
            } else if vendido > 0 {
                troca.textoDoPreco = textoDoPreco(Saldos.decimal(ordem.minimumBuy, casas: buy.decimals) / vendido)
                troca.precoAuto = nil
            }
            let opcoes = validades(ordem.chain)
            if let vence = ordem.expiresAt {
                let resta = vence.timeIntervalSinceNow
                troca.validade = opcoes.compactMap(\.segundos).first { $0 >= resta } ?? opcoes.compactMap(\.segundos).last ?? troca.validade
            } else if opcoes.contains(where: { $0.segundos == nil }) {
                troca.validade = nil
            }
            troca.edicao = Edicao(ordem: ordem, via: via, sell: sell, buy: buy, carteira: dona, irma: soRefazer ? irma : nil)
            troca.prazoDaEdicao = troca.validade
            troca.manterMinimo(ordem.minimumBuy)
            troca.refazer = Renovacoes.renova(ordem.id)
            troca.substitui = ordem.id
            troca.chaveDoAlvo = "\(troca.par)|\(troca.modo.rawValue)|\(troca.precoDeMercado != nil)"
            troca.versaoDoValor += 1
            troca.versaoDoPreco += 1
        }
        travaDasOutras.withLock {
            porNaTela(troca)
            edicaoSuspensa = nil
        }
        return troca
    }

    /// Renovar: a edicao da ordem com o cancelamento na rede (o garantido: a nova nunca convive com a antiga), prazo de
    /// 30 dias e o livro escolhido (so nas redes da 1inch).
    static func renovar(_ ordem: OpenOrder, carteira dona: UUID, livro: LimitOrderVenue, tela: Int? = nil) throws -> Troca {
        // So a ordem que o Editar de sempre abre (`Ordens.editavel`): a edicao so do "Refazer quando vencer" nao renova nada.
        guard ordem.cancellations.contains(.onchain), Ordens.editavel(ordem) else { throw Nucleo.Falha(erro: "troca.naoEdita") }
        let troca = try editar(ordem, carteira: dona, tela: tela)
        troca.trava.withLock {
            if let atual = troca.edicao {
                troca.edicao = Edicao(ordem: atual.ordem, via: .onchain, sell: atual.sell, buy: atual.buy, carteira: atual.carteira)
            }
            troca.renovacao = true
            troca.livro = livro
            if validades(ordem.chain).contains(where: { $0.segundos == 30 * 86_400 }) { troca.validade = 30 * 86_400 }
            // A ordem com refazer ligado passa o refazer para a nova, no livro escolhido agora (29/11/2026), como no iOS.
            troca.refazer = Renovacoes.renova(ordem.id)
        }
        return troca
    }

    /// A edicao desta ordem que ficou no meio, da carteira em uso e ainda num passo que so a tela dela resolve: volta a ser
    /// a da tela. A que terminou sozinha nesse meio tempo nao volta (a tela fecha, e a lista de ordens mostra o resultado).
    static func retomarEdicao(ordem: String, tela: Int? = nil) -> Troca? {
        let carteira = Sessao.shared.metadata.selectedWalletID
        let candidatas = travaDasOutras.withLock { [outras["edicao"], edicaoSuspensa].compactMap { $0 } }
        guard !ordem.isEmpty, carteira != nil,
              let atual = candidatas.first(where: { candidata in
                  candidata.trava.withLock { candidata.edicao?.ordem.id == ordem && candidata.edicao?.carteira == carteira }
              }), atual.critica else { return nil }
        // A tela que retoma passa a ser a dona dos eventos dela (achado 2 da auditoria de 0fa31e71).
        atual.trava.withLock { atual.tela = tela }
        travaDasOutras.withLock {
            porNaTela(atual)
            if edicaoSuspensa === atual { edicaoSuspensa = nil }
        }
        return atual
    }

    static func esquecerEdicaoSuspensa() { travaDasOutras.withLock { edicaoSuspensa = nil } }

    /// Refazer uma ordem vencida: a ordem limite com o que falta vender, o mesmo preco e o mesmo
    /// prazo, na tela propria. O dono confere e revisa como qualquer ordem.
    static func refazer(_ vencida: Renovacoes.Vencida, continuar: Bool, tela: Int? = nil) -> Troca {
        let troca = Troca(alvo: "refazer")
        troca.trava.withLock {
            troca.tela = tela
            troca.acompanharCarteira()
            troca.reiniciar(vencida.rede)
            troca.modo = .limite
            troca.sell = vencida.vende
            troca.buy = vencida.compra
            troca.textoDoValor = Fmt.decimalSimples(vencida.quantia, casas: vencida.vende.decimals)
            let quantia = Saldos.decimal(vencida.quantia, casas: vencida.vende.decimals)
            if LimitPriceSide.of(sell: vencida.vende, buy: vencida.compra) == .buy {
                // Na compra, o preco do comprado, exato: refeita, a ordem leva o mesmo minimo.
                if let texto = LimitPriceSide.buyPriceText(amountIn: vencida.quantia, minimumOut: vencida.minimo, sellDecimals: vencida.vende.decimals,
                                                           buyDecimals: vencida.compra.decimals, separator: NumberStyle.current.decimal) {
                    troca.textoDoPreco = texto
                    troca.precoAuto = nil
                }
            } else if quantia > 0 {
                troca.textoDoPreco = textoDoPreco(Saldos.decimal(vencida.minimo, casas: vencida.compra.decimals) / quantia)
                troca.precoAuto = nil
            }
            troca.manterMinimo(vencida.minimo)
            let opcoes = validades(vencida.rede).compactMap(\.segundos)
            troca.validade = opcoes.first { $0 >= vencida.registro.validFor } ?? opcoes.last ?? troca.validade
            troca.refazer = continuar
            // No mesmo livro da vencida (29/11/2026). Nas duas, se o plano recusar (saldo que nao cobre a soma das ordens de
            // um livro), o motivo aparece e a escolha do livro esta na mesma tela: "Só CoW" refaz so na CoW.
            troca.livro = vencida.registro.book
            troca.substitui = vencida.registro.orderID
            troca.chaveDoAlvo = "\(troca.par)|\(troca.modo.rawValue)|\(troca.precoDeMercado != nil)"
            troca.versaoDoValor += 1
            troca.versaoDoPreco += 1
        }
        travaDasOutras.withLock { porNaTela(troca) }
        return troca
    }

    /// "Criar de novo" de uma troca que nao foi renovada (build 27, 17/12/2026, como no iOS): a ordem limite com o par, o
    /// valor, o preco, o prazo, os livros e o "Refazer quando vencer" gravados nela, como se o dono os tivesse digitado. Nada
    /// e criado aqui: a revisao, as conferencias do motor (o saldo, a soma das ordens abertas) e a assinatura sao as de sempre.
    /// nil: a linha nao e desta carteira, ou uma das moedas e desconhecida.
    static func criarDeNovo(_ id: String, tela: Int? = nil) -> Troca? {
        let metadata = Sessao.shared.metadata
        guard let carteira = metadata.selectedWalletID,
              let solta = (metadata.trocasSoltas ?? []).first(where: {
                  $0.record.walletID == carteira && $0.record.replacement?.oldOrderID.lowercased() == id.lowercased()
              }),
              // FIX 4 do Kit: so com a antiga sabidamente fechada (a lista tambem so mostra o botao assim).
              Ordens.antigaFechada(solta),
              // F2 da auditoria 8: nunca a de uma troca presa que o dono desistiu (a tentativa anterior pode ter criado a nova).
              solta.desistidaPresa != true,
              let moedas = Ordens.moedasDaSolta(solta) else { return nil }
        let (rede, vende, compra) = moedas
        let registro = solta.record
        let troca = Troca(alvo: "criarDeNovo")
        troca.trava.withLock {
            troca.tela = tela
            troca.acompanharCarteira()
            troca.reiniciar(rede)
            troca.modo = .limite
            troca.sell = vende
            troca.buy = compra
            troca.textoDoValor = Fmt.decimalSimples(registro.amountIn, casas: vende.decimals)
            let quantia = Saldos.decimal(registro.amountIn, casas: vende.decimals)
            if LimitPriceSide.of(sell: vende, buy: compra) == .buy {
                if let texto = LimitPriceSide.buyPriceText(amountIn: registro.amountIn, minimumOut: registro.minimumOut, sellDecimals: vende.decimals,
                                                           buyDecimals: compra.decimals, separator: NumberStyle.current.decimal) {
                    troca.textoDoPreco = texto
                    troca.precoAuto = nil
                }
            } else if quantia > 0 {
                troca.textoDoPreco = textoDoPreco(Saldos.decimal(registro.minimumOut, casas: compra.decimals) / quantia)
                troca.precoAuto = nil
            }
            troca.manterMinimo(registro.minimumOut)
            let opcoes = validades(rede).compactMap(\.segundos)
            troca.validade = opcoes.first { $0 >= registro.validFor - 1 } ?? opcoes.last ?? troca.validade
            troca.refazer = registro.replacement?.renewLimit ?? true
            troca.livro = registro.book
            troca.solta = id.lowercased()
            troca.chaveDoAlvo = "\(troca.par)|\(troca.modo.rawValue)|\(troca.precoDeMercado != nil)"
            troca.versaoDoValor += 1
            troca.versaoDoPreco += 1
        }
        travaDasOutras.withLock { porNaTela(troca) }
        return troca
    }

    static func paraRetomar(tela: Int? = nil) -> Troca { naTela(Troca(alvo: "retomada"), tela: tela) }

    static func paraGemea(tela: Int? = nil) -> Troca { naTela(Troca(alvo: "gemea"), tela: tela) }

    static func paraCancelar(tela: Int? = nil) -> Troca { naTela(Troca(alvo: "cancelamento"), tela: tela) }

    /// A troca nova de uma tela, com o codigo dela, antes de qualquer evento.
    private static func naTela(_ troca: Troca, tela: Int?) -> Troca {
        troca.trava.withLock { troca.tela = tela }
        travaDasOutras.withLock { porNaTela(troca) }
        return troca
    }

    /// A tela fechou: a troca dela sai da memoria (a da aba fica). A edicao no meio fica guardada a parte
    /// (`edicaoSuspensa`): a tela pode ter saido sem o dono fechar.
    ///
    /// `instancia`: a troca que a tela tinha. So ela sai: numa fila (cancelar as duas, renovar todas), o encerrar da tela
    /// que sai chega depois de a tela seguinte ja ter a troca dela no mesmo alvo, e apagava a da seguinte (pentest final de
    /// 07/12/2026). Sem `instancia` (a tela que nunca recebeu o retrato), nada sai: a proxima tela do alvo poe a dela no lugar.
    ///
    /// `tela` (achado A da auditoria de 9f730c9b): a tela que saiu antes do primeiro retrato nao sabe a instancia, e a troca dela
    /// ficava sem tela no lugar (e, tirada do lugar pela seguinte, nas `deslocadas` para sempre, contando como critica). Sem
    /// `instancia`, saem as trocas do alvo com o codigo dessa tela. O Kotlin so manda o codigo depois de a chamada que cria ter
    /// voltado (nunca no meio dela), e uma troca que nenhuma tela mostrou nunca foi assinada: nada em voo sai por aqui.
    static func encerrar(_ alvo: String, instancia: String?, tela: Int? = nil) {
        guard alvo != "aba" else { return }
        guard let instancia else {
            guard let tela else { return }
            // Fora da trava das telas: o codigo vive com a trava da propria troca.
            let candidatas = travaDasOutras.withLock { ([outras[alvo]].compactMap { $0 } + deslocadas).filter { $0.alvo == alvo } }
            for troca in candidatas where troca.trava.withLock({ troca.tela == tela }) { encerrar(alvo, instancia: troca.instancia) }
            return
        }
        let saiu = travaDasOutras.withLock { () -> Troca? in
            // A tirada do lugar (achado 1 da auditoria de 0fa31e71): a tela dela saiu, e ela sai das `deslocadas`. A do lugar fica.
            deslocadas.removeAll { $0.instancia == instancia && $0.alvo == alvo }
            guard let atual = outras[alvo], atual.instancia == instancia else { return nil }
            outras[alvo] = nil
            return atual
        }
        // Fora da trava das telas: a `critica` usa a trava da propria troca.
        guard alvo == "edicao", let saiu, saiu.critica else { return }
        travaDasOutras.withLock { if outras["edicao"] == nil { edicaoSuspensa = saiu } }
    }

    // MARK: Os atalhos

    /// Um ativo pelo id: as nativas, a lista conferida, as moedas custom e os tokens fora da lista
    /// que a carteira tem (sem suspeita).
    private func acharAtivo(_ id: String) -> Asset? {
        if let rede = Chain.all.first(where: { Asset.native($0).id == id }) { return .native(rede) }
        if let listado = TokenRegistry.tokens.first(where: { $0.id == id }) { return listado }
        if let custom = Sessao.shared.metadata.customTokens.first(where: { $0.id == id }) { return custom }
        guard let carteira else { return nil }
        for rede in Chain.all {
            if let fora = Saldos.shared.saldo(rede, carteira: carteira.id)?.unlisted?.first(where: { $0.asset.id == id && !$0.isSuspicious }) {
                return fora.asset
            }
        }
        return nil
    }

    /// O que pode ir para a troca: a lista conferida em toda rede com troca; fora da lista, so nas
    /// redes EVM e na Solana (o `TradeAccess` do iOS).
    static func permite(_ ativo: Asset) -> Bool {
        guard let rede = ativo.chain, TradeEngines.engine(for: rede) != nil else { return false }
        return ativo.origin == nil || rede.family == .evm || rede.family == .solana
    }

    /// "Trocar", "Vender" e "Comprar" de outras telas: a aba abre na troca imediata, na rede do
    /// ativo, com ele de um lado e uma stablecoin (ou a nativa) do outro.
    func preparar(ativo id: String, vende: Bool) throws {
        try trava.withLock {
            acompanharCarteira()
            guard etapa == .formulario, let ativo = acharAtivo(id), Self.permite(ativo), let rede = ativo.chain else {
                throw Nucleo.Falha(erro: "troca.indisponivel")
            }
            modo = .agora
            reiniciar(rede)
            versaoDoValor += 1
            versaoDoRecebido += 1
            let estavel = TokenRegistry.tokens.first { $0.chainID == rede.id && $0.isStablecoin && $0.id != ativo.id }
            if vende {
                sell = ativo
                if buy?.id == ativo.id { buy = estavel ?? .native(rede) }
            } else {
                buy = ativo
                if sell?.id == ativo.id { sell = estavel }
            }
        }
    }

    /// Todos os ativos da lista podem ir para a troca (o "Trocar" do detalhe do ativo).
    func permite(_ ids: [String]) -> Bool {
        trava.withLock {
            !ids.isEmpty && ids.allSatisfy { id in acharAtivo(id).map(Self.permite) ?? false }
        }
    }

    struct DaMoeda: Encodable { let comprar: String?; let vender: String? }

    /// O detalhe da moeda no Mercado: comprar pela primeira rede com troca que tem a moeda; vender
    /// o que a carteira tem dela, na rede onde ha mais.
    func daMoeda(_ coingecko: String) -> DaMoeda {
        var comprar: Asset?
        for rede in TradeEngines.chains {
            if rede.coingeckoID == coingecko { comprar = .native(rede); break }
            if let token = TokenRegistry.tokens.first(where: { $0.chainID == rede.id && $0.coingeckoID == coingecko }) { comprar = token; break }
        }
        let carteira = trava.withLock { carteira }
        let vender = carteira.flatMap { carteira in
            Saldos.shared.posicoes(carteira: carteira.id)
                .filter { $0.asset.coingeckoID == coingecko && !$0.amount.isZero && Self.permite($0.asset) }
                .max { Saldos.decimal($0.amount, casas: $0.asset.decimals) < Saldos.decimal($1.amount, casas: $1.asset.decimals) }?.asset
        }
        return DaMoeda(comprar: comprar?.id, vender: vender?.id)
    }

    // MARK: A lista de tokens

    /// O que pode ir para a troca nesta rede: a lista conferida e, nas redes EVM e na Solana, o
    /// token fora da lista que a carteira tem (sem suspeita) e a moeda que o dono adicionou (o
    /// `TradeAccess` do iOS). Chamar com a trava.
    private func candidatos() -> (conferidas: [Asset], fora: [Asset]) {
        guard let chain else { return ([], []) }
        let conferidas = TokenRegistry.assets(on: chain)
        guard (chain.family == .evm || chain.family == .solana), TradeEngines.engine(for: chain) != nil, let carteira else { return (conferidas, []) }
        let custom = Sessao.shared.metadata.customTokens.filter { $0.chainID == chain.id }
        let tidos = (Saldos.shared.saldo(chain, carteira: carteira.id)?.unlisted ?? []).filter { !$0.isSuspicious }.map(\.asset)
        var vistos = Set<String>()
        return (conferidas, (custom + tidos).filter { vistos.insert($0.id).inserted })
    }

    private func ativoDaLista(_ id: String) -> Asset? {
        let (conferidas, fora) = candidatos()
        return conferidas.first { $0.id == id } ?? fora.first { $0.id == id }
    }

    struct Opcao: Encodable {
        let ativo: Estado.Ativo
        let quantidade: String?
        let fora: Bool
        /// Uma moeda que a carteira tem em outra rede da troca: escolher leva a troca para la.
        var outraRede = false
        /// O token fora da lista: a logo da moeda que a lista embarcada confirma pelo contrato (`TokenLogoPolicy`, a mesma da
        /// Carteira e do `TokenPickerSheet` do iOS; 14/12/2026). Nunca com alto risco, suspeito ou imitacao. Nil: as letras.
        var logoConfirmada: String? = nil
    }

    /// O que a carteira tem nas outras redes da troca (no modo limite, so as que tem ordem limite):
    /// da lista e, na EVM e na Solana, fora dela, sem suspeita. Chamar com a trava.
    private func tidosEmOutrasRedes() -> [Asset] {
        guard let chain, let carteira else { return [] }
        let redes = TradeEngines.chains.filter { rede in
            rede.id != chain.id && (modo != .limite || TradeEngines.engine(for: rede)?.supportsLimitOrders == true)
        }
        return redes.flatMap { rede -> [Asset] in
            let saldo = Saldos.shared.saldo(rede, carteira: carteira.id)
            let listados = (saldo?.holdings ?? []).filter { !$0.amount.isZero }.map(\.asset)
            let fora = (rede.family == .evm || rede.family == .solana)
                ? (saldo?.unlisted ?? []).filter { !$0.isSuspicious && !$0.amount.isZero }.map(\.asset) : []
            return listados + fora
        }.filter(Self.permite)
    }

    /// Do maior saldo para o menor, nas duas secoes: pelo valor na moeda local quando ha preco,
    /// senao pela quantidade; sem saldo, depois, na ordem da lista. Vendendo, so o que tem saldo.
    func opcoes(vendendo: Bool) -> [Opcao] {
        trava.withLock {
            acompanharCarteira()
            // Na ordem limite (fora da edicao) a moeda do outro lado aparece: escolhe-la inverte os lados.
            let excluir = modo == .limite && edicao == nil ? nil : (vendendo ? buy?.id : sell?.id)
            let listas = candidatos()
            let conferidas = listas.conferidas
            var fora = listas.fora
            // Na Solana o token fora da lista so pode ser vendido: o motor recusa a compra dele (pentest final, C7, como no iOS).
            let compraFora = chain?.family != .solana
            if !vendendo, !compraFora { fora = [] }
            let catalogo = Receber.lista()
            func ordenar(_ ativos: [Asset], fora: Bool) -> [Opcao] {
                let pesados = ativos.enumerated().filter { $0.element.id != excluir }.map { indice, ativo -> (Asset, Int, Double, Double, BigUInt?) in
                    let tido = posicao(ativo)?.quantidade
                    let quantia = tido.map { Saldos.decimal($0, casas: ativo.decimals) } ?? 0
                    let preco = ativo.origin == nil ? (Saldos.shared.preco(ativo) ?? 0) : 0
                    return (ativo, indice, quantia * preco, quantia, tido)
                }
                let mostrados = vendendo ? pesados.filter { $0.3 > 0 } : pesados
                return mostrados.sorted { a, b in
                    if (a.3 > 0) != (b.3 > 0) { return a.3 > 0 }
                    if a.2 != b.2 { return a.2 > b.2 }
                    if a.3 > 0, a.3 != b.3 { return a.3 > b.3 }
                    return a.1 < b.1
                }.map { Opcao(ativo: Self.dto($0.0), quantidade: $0.4.flatMap { $0.isZero ? nil : $0.decimalString }, fora: fora,
                              logoConfirmada: $0.0.origin == nil ? nil : TokenLogoPolicy.logoID(for: $0.0, catalog: catalogo)) }
            }
            let outras = ordenar(tidosEmOutrasRedes().filter { vendendo || $0.origin == nil || $0.chain?.family != .solana }, fora: false).map { opcao -> Opcao in
                var marcada = opcao
                marcada.outraRede = true
                return marcada
            }
            return ordenar(conferidas, fora: false) + ordenar(fora, fora: true) + outras
        }
    }

    // MARK: A moeda da carteira em outra rede, achada na rede da venda sem rede (revisao de privacidade, 10/12/2026)

    /// Uma moeda que a carteira tem em outra rede, achada nesta pela lista de dentro do app (`TradeCatalog.nearby`, a mesma
    /// do `TokenPickerSheet` do iOS). A linha so mostra a moeda e a rede; `contrato` so quando a lista de dentro tem um so
    /// candidato (nil: o toque escolhe, entre os candidatos). `moeda`: o id do CoinGecko, o unico que a conferencia leva.
    struct Sugerida: Encodable {
        let id: String
        let moeda: String
        let simbolo: String
        let nome: String
        let rede: String
        let redeNome: String
        let redeCoingecko: String
        let contrato: String?
        /// O logo da moeda sugerida (`Suggestion.logoID`), que a linha da sugestao no Kotlin le, so do pacote: com qualquer
        /// numero de candidatos desde 15/12/2026 (pedido do dono), nil com alto risco ou imitacao num candidato.
        let logo: String?
    }

    /// As de `ids` (as moedas de outras redes que a folha mostra para o texto) que combinam com `texto` e existem na rede da
    /// venda pela lista de dentro. Nada sai do aparelho: a conferencia nas duas fontes so no toque (`conferirNaRede`).
    func sugeridasNaRede(texto: String, ids: [String]) -> [Sugerida] {
        let lista = Receber.lista()
        let (rede, tidos, excluir) = trava.withLock { () -> (Chain?, [Asset], String?) in
            let pedidos = Set(ids)
            return (chain, tidosEmOutrasRedes().filter { pedidos.contains($0.id) }, sell?.id)
        }
        guard let rede else { return [] }
        return TradeCatalog.nearby(tidos, query: texto, chain: rede, list: lista, custom: Sessao.shared.metadata.customTokens, exclude: excluir)
            .map { Sugerida(id: $0.id, moeda: $0.coinID, simbolo: $0.symbol, nome: $0.name, rede: rede.id, redeNome: rede.name,
                            redeCoingecko: rede.coingeckoID, contrato: $0.contract, logo: $0.logoID(list: lista)) }
    }

    struct ConferidaNaRede: Encodable {
        /// "ok": as duas fontes confirmam um dos candidatos da lista de dentro; "recusada": responderam e nao confirmam;
        /// "indisponivel": uma delas nao respondeu (fora do ar, limite). So "ok" traz o ativo.
        let estado: String
        let ativo: Receber.Ativo?
        let pronta: Bool
    }

    /// O toque na sugerida: a sugestao e refeita aqui pela lista de dentro (a tela manda so o id da moeda), e a leitura nas
    /// duas fontes e a regra sao as de `TradeChainSearch.confirm`, as mesmas do iOS. Nada e salvo aqui: a nova segue para o
    /// Adicionar moeda.
    func conferirNaRede(moeda: String) async -> ConferidaNaRede {
        let recusada = ConferidaNaRede(estado: "recusada", ativo: nil, pronta: false)
        // O que volta da tela: so o que caberia num id do CoinGecko.
        guard moeda.count <= 120 else { return recusada }
        let lista = Receber.lista()
        let (rede, excluir) = trava.withLock { (chain, sell?.id) }
        let custom = Sessao.shared.metadata.customTokens
        guard let rede else { return recusada }
        switch await TradeChainSearch.shared.confirm(coinID: moeda, chain: rede, list: lista, custom: custom, exclude: excluir) {
        case .confirmed(let opcao): return ConferidaNaRede(estado: "ok", ativo: Receber.Ativo(opcao.asset), pronta: opcao.ready)
        case .refused: return recusada
        case .unavailable: return ConferidaNaRede(estado: "indisponivel", ativo: nil, pronta: false)
        }
    }

    // MARK: O retrato

    struct Estado: Encodable {
        /// `aceitaFora`: a troca aceita token fora da lista nesta rede (EVM e Solana), e a escolha do token oferece adicionar
        /// pelo contrato.
        struct Rede: Encodable {
            let id: String; let nome: String; let coingecko: String; var aceitaFora = false
            /// A troca tambem COMPRA token fora da lista nesta rede: na Solana, so vende.
            var compraFora = false
            init(_ rede: Chain) {
                id = rede.id
                nome = rede.name
                coingecko = rede.coingeckoID
                aceitaFora = (rede.family == .evm || rede.family == .solana) && TradeEngines.engine(for: rede) != nil
                compraFora = aceitaFora && rede.family == .evm
            }
        }
        struct Ativo: Encodable {
            let id: String, simbolo: String, nome: String, rede: String, redeCoingecko: String, coingecko: String?, casas: Int
            let conferido: Bool, custom: Bool, preco: Double?
            /// O nome da rede, escrito na linha da moeda de outra rede na escolha do token (10/12/2026), como no iOS.
            var redeNome = ""
        }
        struct Perna: Encodable { let provedor: String; let fracao: Double; let recebe: String }
        struct Alternativa: Encodable { let provedor: String; let garante: String; let diferenca: String?; let usar: Bool }
        struct Partes: Encodable { let deUmaVez: String; let emPartes: String; let ganho: String?; let notaDeUmaVez: String }
        struct Cotacao: Encodable {
            let atual: Bool
            let garantido: String
            /// A cotacao e de um pedido que ja mudou (outro valor ou outra tolerancia, o mesmo par):
            /// o garantido proporcional ao valor novo, mostrado na hora, apagado e pulsando, ate a
            /// cotacao nova chegar (pedido do dono, 23/10/2026).
            let estimativa: String?
            let preco: String
            let precoInvertido: String
            let rota: String
            let provedores: [String]
            let taxaDaRede: Double?
            let garantidoTexto: String
            let doProvedor: String
            let prazo: String?
            let impacto: Double?
            /// "normal", "visivel", "confirmar" ou "severo" (a partir de 15%: o aviso vermelho e o aceite, decisao do dono em
            /// 09/12/2026; antes "bloqueado").
            let nivel: String
            /// Na faixa vermelha do impacto: a porcentagem ("16,5%") e a perda, na moeda do dono (`impactoPerda`, que a tela
            /// formata) ou, sem preco, no token (`impactoPerdaNoToken`); as duas nil quando a perda nao sai. Como no iOS.
            let impactoPercentual: String?
            let impactoPerda: Double?
            let impactoPerdaNoToken: String?
            let partes: Partes?
            let tituloDaRota: String
            let pernas: [Perna]
            let explicacao: String
            let alternativas: [Alternativa]
            /// So uma fonte de cotacao e sem preco de referencia: a tela avisa e pede o aceite (05/11/2026).
            let semComparacao: Bool
            /// Mais de 5% abaixo do preco de mercado (decisao do dono em 08/12/2026): a porcentagem do aviso; `nil` sem aviso.
            let abaixoDoMercado: String?
            /// Acima de 15%: o aviso em vermelho (a cor de queda), com a perda: na moeda do dono (`abaixoPerda`, que a tela
            /// formata) ou, sem preco, no token (`abaixoPerdaNoToken`).
            let abaixoDoMercadoVermelho: Bool
            let abaixoPerda: Double?
            let abaixoPerdaNoToken: String?
            /// O desvio em bps: volta com o aceite.
            let desvio: String?
            /// A perda que so a simulacao mostrou (`TradeTransferFee.fromSimulation`): a linha no lugar de "Taxa do token".
            let naSimulacao: String?
            /// O valor a pagar desta cotacao, na menor unidade: o aceite volta com ele.
            let entrada: String
            /// A rodada respondeu com parte dos provedores (`TradeQuote.isPartial`): a tela cota de novo em 2 s.
            let parcial: Bool
            /// A taxa que o token cobra em cada transferencia ("2% em cada transferência"), numa linha propria; `nil` sem taxa.
            let taxaDoToken: String?
            /// Acima de 10%: o aviso e a caixa do aceite; `taxaBps` volta com o aceite.
            let taxaPedeAceite: Bool
            let taxaBps: Int
            /// Os poderes que o dono do contrato do token comprado ainda tem (`TokenRegistry.powerNotes`): uma frase por poder,
            /// no maximo duas, como no iOS.
            let poderes: [String]
        }
        struct Validade: Encodable { let segundos: Double?; let titulo: String }
        struct ConferenciaDoPreco: Encodable { let texto: String; let forte: Bool; let confirmacao: String?; let confirmado: Bool }
        struct Limite: Encodable {
            let preco: String
            let versaoDoPreco: Int
            let precoCompacto: String?
            let rotuloDoPreco: String
            /// A moeda em que o preco vem (ao lado do campo): a comprada na venda, a paga na compra.
            let moedaDoPreco: String
            /// Compra (pagando com stablecoin ou BNB): os degraus do preco descem ("-5%"), em vez de subir.
            let compra: Bool
            let recebido: String
            let calculado: Bool
            let validades: [Validade]
            let validade: Double?
            /// Onde a ordem fica (nas redes com a 1inch, fora da edicao): os tres, o escolhido e a nota dele.
            let livros: [Livro]
            let livro: String?
            let notaDoLivro: String?
            let alertaDoLivro: Bool
            /// O livro que nao negocia o token deste par (`LimitOrderPairSupport.notice`): a faixa acima da escolha do livro.
            let avisoDoLivro: String?
            /// O aviso acima em cautela, nao em falha (`LimitOrderPairSupport.noticeIsCaution`): a ordem ainda sai pela 1inch.
            let avisoDoLivroCautela: Bool
            let semPrazo: String?
            let custodia: String?
            let conferencia: ConferenciaDoPreco?
            let editando: String?
            /// Refazer quando vencer: so na CoW e com prazo.
            let podeRefazer: Bool
            let refazer: Bool
        }
        struct Linha: Encodable { let rotulo: String; let valor: String }
        struct Livro: Encodable { let id: String; let titulo: String }
        struct Revisao: Encodable {
            let titulo: String
            let sai: String?
            let entra: String?
            let enderecos: [Linha]
            let linhas: [Linha]
            let avisos: [String]
            let transacoes: Int
            /// c-219: o cartao das varias transacoes, pelo que a rede assina (`TradeTransactionsNote`, o mesmo do iOS).
            /// Com valor padrao: a revisao da ponte (Ponte.swift) monta o mesmo Revisao e nao mostra este cartao.
            var tituloDasTransacoes: String = ""
            var mensagemDasTransacoes: String? = nil
            let nota: String
            let erro: String?
            /// A troca e a ordem limite numa conta que nao recebe: o motivo, e o confirmar apagado (`Troca.contaFechada`).
            let fechada: String?
            /// A ordem nas duas: o texto da caixa de aceite (`PlanReview.acknowledgement`), se ela foi marcada, e o plano a que a
            /// marca vale. Sem a marca, o confirmar fica apagado e o nucleo recusa de novo na assinatura.
            /// (A ponte nao tem aceite: os valores de sempre.)
            var aceite: String? = nil
            var aceitou = false
            var plano = ""
            /// O botao "Remover contrato desta conta" no aviso de delegacao (pedido do dono, 08/12/2026), como no iOS. nil sem ele.
            var removerContrato: ContratosInstalados.Alvo? = nil
            /// B6 (revisao final de 08/12/2026, como no iOS): a revisao repete o aviso de abaixo do preco de mercado do
            /// formulario, com o desvio medido no plano. nil sem ele.
            var abaixoDoMercado: AbaixoDoMercado? = nil
            /// O impacto no preco a partir de 15% (09/12/2026, como no iOS): a revisao repete o aviso vermelho do formulario, com
            /// o impacto e a perda medidos pelo motor na rota do plano. nil abaixo de 15% (o aviso de sempre vai em `avisos`).
            var impactoSevero: ImpactoSevero? = nil
            /// O conteudo da revisao (`idDaRevisao`): muda so quando o que a tela mostra muda (um plano novo diferente). O
            /// Kotlin refaz a leitura do contrato e o aceite do risco quando ele muda, como o iOS na remontagem.
            var epoca = ""
            /// Item 5 de 17/12/2026: ha quantos minutos foi criada a ordem aberta igual a esta (`ordemIgualAberta`). nil: nenhuma.
            /// 0: ha uma igual, sem a hora de criacao (o XRP Ledger, a Stellar, a 1inch sem data; c-206, M1).
            var igualAbertaHaMinutos: Int? = nil
            /// L4: a lista das ordens desta rede nao respondeu a tempo, e a igual nao foi conferida.
            var igualNaoConferida = false
        }
        /// A porcentagem, a faixa vermelha (acima de 15%) e, nela, a perda: na moeda do dono (o Kotlin formata) ou, sem preco,
        /// no token.
        struct AbaixoDoMercado: Encodable {
            let percentual: String
            let vermelho: Bool
            let perda: Double?
            let perdaNoToken: String?
        }
        /// O impacto na faixa vermelha: a porcentagem e a perda, na moeda do dono (o Kotlin formata) ou, sem preco, no token; as
        /// duas nil quando a perda nao sai.
        struct ImpactoSevero: Encodable {
            let percentual: String
            let perda: Double?
            let perdaNoToken: String?
        }
        /// Os textos de cada etapa, pelo que a revisao assina: troca, ordem limite ou cancelamento.
        struct Frases: Encodable {
            let tipo: String
            let montando: String
            let naoMontou: String
            let confirmar: String
            let enviando: String
            let feito: String
            let mensagemDoFeito: String
            let incerto: String
            let passo: String?
            let explorador: Bool
        }
        struct Resultado: Encodable {
            let id: String?, explorador: String, url: String?, situacao: String, detalhe: String?, ordem: Bool
            /// Parte da troca saiu antes da falha: a tela nao diz que o valor continua na carteira.
            var parcial = false
            /// C9: a primeira leitura do resultado, em ms (12 s na Ethereum, 2 s nas outras), e as seguintes.
            var primeiraLeituraMs = 2_000
            var leituraMs = 4_000
        }
        struct Andamento: Encodable { let estado: String; let fracao: Double; let recebido: String; let garantido: String }

        let alvo: String
        let instancia: String
        /// O codigo da tela que pediu esta troca (achado 2 da auditoria de 0fa31e71); nil na aba.
        var tela: Int? = nil
        let carteira: String?
        /// L-2 (17/12/2026): a carteira do plano montado (a que assina e a do resultado), que pode nao ser mais a escolhida: a
        /// tela so reabre a revisao no fim do envio com ela escolhida.
        var carteiraDoPlano: String? = nil
        /// M3 (17/12/2026): a carteira do plano nao esta aberta (outra escolhida, ou travado). O andamento nao e lido: a tela mostra
        /// o ultimo estado parado, sem girar.
        var longe = false
        /// I2 da auditoria 9: o incerto cujo "Enviar de novo" nunca mais sai nesta revisao (a tentativa gravada mudou, ou o registro
        /// da troca saiu): a tela tira o botao e fica com o "Fechar e acompanhar na Atividade".
        var semReenvio = false
        let observa: Bool
        let modo: Modo
        let temLimite: Bool
        let redes: [Rede]
        let rede: Rede?
        let vende: Ativo?
        let compra: Ativo?
        let valor: String
        let versaoDoValor: Int
        let entrada: String?
        let recebeExato: Bool
        let recebido: String
        let versaoDoRecebido: Int
        let resolvendo: Bool
        let abaixoDoAlvo: String?
        let saldo: String?
        /// O que se vende, antes da primeira leitura das ordens desta carteira: a linha do saldo leva o indicador girando
        /// (14/12/2026).
        let lendoOrdens: Bool
        /// M3: a leitura das ordens da rede da venda falha ha 20 s ou mais: a nota acima do botao (o botao ja liga).
        let notaDasOrdens: String?
        let saldoDaCompra: String?
        let temSaldo: Bool
        let passou: Bool
        let tolerancia: Int
        let automatica: Bool
        let toleranciaAuto: Int
        let chave: String
        let podeCotar: Bool
        let cotando: Bool
        let emPartes: Bool
        let cotacao: Cotacao?
        let limite: Limite?
        let erro: String?
        let erroDoPlano: String?
        /// c-222: a linha curta sob o "Voce vende" do Limite enquanto o "Max" na nativa vale (`LimitNativeShortfall.maxNote`).
        var notaDoMax: String? = nil
        /// c-218: a troca ou o envio anterior desta conta sem resposta da rede, em cautela, no formulario e na revisao da troca. Nao
        /// bloqueia nada.
        let avisoSemResposta: String?
        let naoVerificado: String?
        let impactoAceito: Bool
        /// A caixa da taxa do token (acima de 10%) marcada para a taxa da cotacao de agora.
        let taxaDoTokenAceita: Bool
        let semComparacaoAceita: Bool
        let semComparacaoCaiu: Bool
        let abaixoDoMercadoAceito: Bool
        let abaixoDoMercadoCaiu: Bool
        let botao: String
        let botaoLigado: Bool
        let protecao: Bool
        let etapa: Etapa
        let frases: Frases?
        let revisaoVende: Ativo?
        let revisaoCompra: Ativo?
        let falhaDaMontagem: String?
        /// Edicao: a etapa 1 (cancelar a ordem atual) ja saiu.
        let cancelou: Bool
        let revisao: Revisao?
        let resultado: Resultado?
        let andamento: Andamento?
        let semAndamento: Bool
        let detalheIncerto: String?
        let motivoDaRecusa: String?
        /// C2: a recusa e o aviso de preco abaixo do mercado na etapa 2 da edicao, e a tela mostra o "Criar mesmo assim".
        var criarMesmoAssim = false
        let notasDaRecusa: [String]
        let ordemRecusada: String?
        /// O titulo da tela de recusa quando nao e a da CoW (a ordem so da 1inch); nil, o de sempre.
        let tituloDaRecusa: String?
        let valorEmMoeda: Double?
        /// A ordem dupla que ficou so na CoW: o que houve com a da 1inch, na tela de enviada.
        let notaDaEnviada: String?
        /// Esperando o cancelamento da ordem antiga ficar definitivo na rede (minutos): a tela nao apaga sozinha nessa espera.
        var esperaLonga = false
        /// Editando e so o "Refazer quando vencer" mudou: o botao ("Salvar") grava pelo "troca.salvarRefazer", sem revisao.
        var soRefazer = false
        /// Depois de gravar: o aviso curto, e a tela de editar fecha.
        var salvo: String? = nil
        /// Editando a da 1inch ou as gemeas: so o "Refazer quando vencer" se grava. A nota da tela (no lugar de "Mude o que
        /// quiser"), e o botao fica no "Salvar", apagado ate o interruptor mudar (como no iOS). nil nas outras.
        var notaSoRefazer: String? = nil
        /// O passo do envio da ordem limite (`LimitSubmitProgress`, como no iOS): o titulo e a contagem ("1 de 2"; nil com um
        /// passo so). nil fora do envio.
        var progresso: Progresso? = nil
        /// `cancelavel`: o "Cancelar" aparece (o passo e de antes do livro, e o motor ainda nao aceitou o pedido).
        /// `livro`: o passo e o pedido a um livro (um POST com prazo, sem espera de bloco): passado o teto dele sem resposta, a
        /// tela do Android pergunta o estado e, sem fim, diz o incerto e deixa fechar (17/12/2026). `umInch`: o pedido a 1inch
        /// da ordem nas duas (a da CoW ja foi).
        struct Progresso: Encodable { let titulo: String; let contagem: String?; let cancelavel: Bool; var livro = false; var umInch = false }
    }

    static func dto(_ ativo: Asset) -> Estado.Ativo {
        Estado.Ativo(
            // C5: o embrulhado de ponte isento de imitacao leva o nome da ponte ao lado do nome ("USD Coin · Wormhole"), como no iOS.
            id: ativo.id, simbolo: ativo.symbol, nome: ativo.name + (TokenSafety.bridgeName(ativo).map { " · " + $0 } ?? ""),
            rede: ativo.chainID, redeCoingecko: ativo.chain?.coingeckoID ?? "",
            coingecko: ativo.coingeckoID, casas: ativo.decimals, conferido: ativo.isVerified, custom: ativo.isCustom,
            preco: Saldos.shared.preco(ativo), redeNome: ativo.chain?.name ?? ativo.chainID
        )
    }

    func estado() -> Estado {
        // Sem a lista de ordens na tela, a primeira leitura sai daqui (14/12/2026).
        Ordens.shared.lerSeFaltar()
        return trava.withLock {
            acompanharCarteira()
            // O preco de mercado pode ter chegado depois: a ordem limite preenche o de agora.
            preencherAlvo()
            consultarLivros()
            return montarEstado()
        }
    }

    /// O par do modo Limite; vazio fora dele ou sem par.
    private var parDoLimite: String {
        guard modo == .limite, let chain, let sell, let buy else { return "" }
        return "\(chain.id)|\(sell.id)|\(buy.id)"
    }

    /// O que os livros disseram deste par (`TradeEngine.limitOrderSupport`); sem resposta para ele, nada a dizer.
    private var suporteDosLivros: LimitOrderPairSupport {
        guard let sabido = suporteDoPar, sabido.par == parDoLimite else { return .open }
        return sabido.suporte
    }

    /// Pergunta aos livros, ao escolher o par no modo Limite, se negociam o token: leitura publica, com endereco sorteado,
    /// uma vez por par (como no iOS). Antes a recusa da CoW so chegava depois de o dono assinar e pagar as autorizacoes.
    /// Chamar com a trava.
    private func consultarLivros() {
        let par = parDoLimite
        guard !par.isEmpty, par != parPerguntado, let motor, motor.supportsLimitOrders, let sell, let buy else { return }
        parPerguntado = par
        let valor = quantidade
        Task { [weak self] in
            // A sonda da taxa sem resposta (`LimitOrderPairSupport.checksAgain`, 15/12/2026, como no iOS): pergunta de novo a
            // cada 15 s, algumas vezes, enquanto o par for o mesmo; nada disso e guardado no motor. A sonda que nunca responde
            // (a rede ou o token sem a v2) nao pergunta de novo.
            for tentativa in 0..<8 {
                if tentativa > 0 {
                    try? await Task.sleep(for: .seconds(15))
                    guard let self, self.trava.withLock({ par == self.parDoLimite }) else { return }
                }
                let suporte = await motor.limitOrderSupport(sell: sell, buy: buy, amountIn: valor)
                guard let self else { return }
                let (mesmoPar, mudou) = self.trava.withLock { () -> (Bool, Bool) in
                    guard par == self.parDoLimite else { return (false, false) }
                    let antes = self.suporteDoPar?.par == par ? self.suporteDosLivros : nil
                    self.suporteDoPar = (par, suporte)
                    return (true, antes != suporte)
                }
                if mudou { self.avisar() }
                guard mesmoPar, suporte.checksAgain else { return }
            }
        }
    }

    /// A resposta dos livros para este par ainda nao chegou, e o comprado pede a resposta antes da ordem (fora da lista do
    /// app, ou da lista com taxa, `LimitOrderPairSupport.awaitsAnswer`): o botao espera (15/12/2026, como no iOS). Os pares
    /// comuns da lista seguem sem esperar, como antes. Chamar com a trava.
    private var suporteEsperado: Bool {
        guard !parDoLimite.isEmpty, suporteDoPar?.par != parDoLimite else { return false }
        return LimitOrderPairSupport.awaitsAnswer(chain: chain, buy: buy)
    }

    /// Chamar com a trava.
    private func montarEstado() -> Estado {
        let metadata = Sessao.shared.metadata
        let atualCotada = cotacaoAtual
        let (titulo, ligado) = botao
        let rede = chain.map { Estado.Rede($0) }
        let semVerificar = [sell, buy].compactMap { $0 }.first { $0.origin != nil }
        let abaixo: String? = {
            guard modo == .agora, recebeExato, abaixoDoAlvo, let buy, let minimo = minimoMostrado else { return nil }
            return preencher(Textos.t("A liquidez de agora não chega a %@ %@. O garantido fica em %@."), textoDoRecebido, buy.symbol,
                             Fmt.cripto(minimo, casas: buy.decimals, simbolo: buy.symbol, cheio: true))
        }()
        var estado = Estado(
            alvo: alvo, instancia: instancia, carteira: carteira?.id.uuidString, observa: carteira?.isWatchOnly == true, modo: modo,
            temLimite: motor?.supportsLimitOrders == true,
            redes: TradeEngines.chains.map { Estado.Rede($0) }, rede: rede,
            vende: sell.map(Self.dto), compra: buy.map(Self.dto), valor: textoDoValor, versaoDoValor: versaoDoValor, entrada: quantidade?.decimalString,
            recebeExato: recebeExato, recebido: textoDoRecebido, versaoDoRecebido: versaoDoRecebido, resolvendo: resolvendo, abaixoDoAlvo: abaixo,
            saldo: textoDoSaldo(sell), lendoOrdens: sell != nil && Ordens.shared.pendente(rede: sell?.chainID ?? chain?.id),
            notaDasOrdens: sell == nil ? nil : Ordens.shared.notaSemLeitura(rede: sell?.chainID ?? chain?.id), saldoDaCompra: textoDoSaldo(buy), temSaldo: !(posicao(sell)?.quantidade.isZero ?? true), passou: passou,
            tolerancia: tolerancia, automatica: automatica, toleranciaAuto: toleranciaAgora(), chave: chave, podeCotar: podeCotar,
            cotando: cotando, emPartes: emPartes && cotacao?.parts != nil,
            cotacao: modo == .agora ? cotacao.map { cotacaoDTO($0, atual: atualCotada != nil) } : nil,
            limite: modo == .limite ? limiteDTO() : nil, erro: erro, erroDoPlano: erroDoPlano,
            notaDoMax: modo == .limite && maxNativo && sell?.kind == .native && !textoDoValor.isEmpty ? chain.map(LimitNativeShortfall.maxNote) : nil, avisoSemResposta: avisoSemResposta,
            naoVerificado: semVerificar.map { preencher(Textos.t("%@ não está na lista verificada da Escalibur. Qualquer pessoa cria um token com qualquer nome, e alguns deixam comprar mas não deixam vender. Confira o contrato antes."), $0.symbol) },
            impactoAceito: aceitouImpacto, taxaDoTokenAceita: aceitouTaxa && taxaAceita != nil,
            semComparacaoAceita: aceitouSemComparacao, semComparacaoCaiu: semComparacaoCaiu,
            abaixoDoMercadoAceito: abaixoDoMercadoAceito != nil && aceitouAbaixoDoMercado, abaixoDoMercadoCaiu: abaixoDoMercadoCaiu,
            botao: titulo, botaoLigado: ligado,
            protecao: chain == .ethereum && metadata.settings.mevProtection,
            etapa: etapa, frases: atual.map(frases), revisaoVende: ativosDaRevisao.vende.map(Self.dto), revisaoCompra: ativosDaRevisao.compra.map(Self.dto),
            falhaDaMontagem: falhaDaMontagem, cancelou: cancelou, revisao: plano.map(revisaoDTO), resultado: resultadoDTO(), andamento: andamentoDTO(),
            semAndamento: semAndamento, detalheIncerto: detalheIncerto, motivoDaRecusa: motivoDaRecusa,
            criarMesmoAssim: etapa == .recusada && abaixoNaEdicao?.rodada == rodada,
            notasDaRecusa: notasDaRecusa, ordemRecusada: ordemRecusada, tituloDaRecusa: tituloDaRecusa, valorEmMoeda: valorEmMoeda, notaDaEnviada: notaDaEnviada,
            esperaLonga: esperandoDefinitivo || esperandoDefinitivoCoW,
            soRefazer: etapa == .formulario && soRefazer != nil, salvo: salvo,
            notaSoRefazer: modo == .limite && edicao?.editaSoRefazer == true ? LimitRenewOnlyEdit.onlyRenewNote : nil,
            progresso: etapa == .enviando && atual?.limite == true ? progresso.map {
                Estado.Progresso(titulo: $0.title, contagem: $0.count, cancelavel: $0.cancellable && paradaDoEnvio != nil && !paradaAceita,
                                 livro: [.sending, .sendingToCoW, .sendingToOneInch].contains($0.step), umInch: $0.step == .sendingToOneInch)
            } : nil
        )
        estado.carteiraDoPlano = plano?.walletID.uuidString
        estado.tela = tela
        estado.semReenvio = etapa == .incerta && reenvioBarradoNa == rodada
        estado.longe = plano.map { Sessao.shared.fase != .unlocked || metadata.selectedWalletID != $0.walletID } ?? false
        return estado
    }

    private func limiteDTO() -> Estado.Limite {
        let comprando = lado == .buy
        let moedaDoPreco = (comprando ? sell?.symbol : buy?.symbol) ?? ""
        let conferenciaDTO: Estado.ConferenciaDoPreco? = {
            let confirmado = precoAceito == chaveDoAceite
            switch conferencia {
            case .ok: return nil
            // Na compra, a mesma conferencia lida no sentido do campo: pagar mais caro pelo token comprado e o "pior que
            // o mercado" (`LimitPriceSide.buyAbovePercent`), como no iOS.
            case .abaixo(let percentual) where lado == .buy:
                let acima = LimitPriceSide.buyAbovePercent(sellPercentBelow: percentual)
                return Estado.ConferenciaDoPreco(
                    texto: preencher(Textos.t("%@%% acima do preço de mercado. A ordem pode sair na hora, comprando acima do mercado até este preço."),
                                     Fmt.agrupado(acima, casas: acima < 10 ? 1 : 0)),
                    forte: true, confirmacao: Textos.t("Conferi o preço e quero assim"), confirmado: confirmado
                )
            case .abaixo(let percentual):
                return Estado.ConferenciaDoPreco(
                    texto: preencher(Textos.t("%@%% abaixo do preço de mercado. A ordem pode sair na hora, vendendo abaixo do mercado até este preço."),
                                     Fmt.agrupado(percentual, casas: percentual < 10 ? 1 : 0)),
                    forte: true, confirmacao: Textos.t("Conferi o preço e quero assim"), confirmado: confirmado
                )
            case .muitoAbaixo(let percentual) where lado == .buy:
                return Estado.ConferenciaDoPreco(
                    texto: preencher(Textos.t("%@%% acima do preço de mercado. Confira o número: a ordem sairia na hora, com prejuízo."),
                                     Fmt.agrupado(LimitPriceSide.buyAbovePercent(sellPercentBelow: percentual), casas: 0)),
                    forte: true, confirmacao: nil, confirmado: false
                )
            case .muitoAbaixo(let percentual):
                return Estado.ConferenciaDoPreco(
                    texto: preencher(Textos.t("%@%% abaixo do preço de mercado. Confira o número: a ordem sairia na hora, com prejuízo."),
                                     Fmt.agrupado(percentual, casas: 0)),
                    forte: true, confirmacao: nil, confirmado: false
                )
            case .muitoAcima(let razao) where lado == .buy:
                return Estado.ConferenciaDoPreco(
                    texto: preencher(Textos.t("%@%% abaixo do preço de mercado: a ordem provavelmente nunca executa."),
                                     Fmt.agrupado(LimitPriceSide.buyBelowPercent(sellRatio: razao), casas: 0)),
                    forte: false, confirmacao: nil, confirmado: true
                )
            case .muitoAcima(let razao):
                return Estado.ConferenciaDoPreco(
                    texto: preencher(Textos.t("%@ vezes o preço de mercado: a ordem provavelmente nunca executa."), Fmt.agrupado(razao, casas: 0)),
                    forte: false, confirmacao: nil, confirmado: true
                )
            case .semMercado:
                return Estado.ConferenciaDoPreco(texto: Textos.t("Sem preço de mercado agora para comparar. Confira o número antes de seguir."),
                                                 forte: false, confirmacao: Textos.t("Conferi o preço"), confirmado: confirmado)
            }
        }()
        let editando = edicao.map { e in
            preencher(Textos.t("Ordem de %@ por %@, na %@"), Fmt.cripto(e.ordem.remainingSell, casas: e.sell.decimals, simbolo: e.sell.symbol),
                      e.buy.symbol, e.ordem.chain.name)
        }
        return Estado.Limite(
            preco: textoDoPreco, versaoDoPreco: versaoDoPreco,
            precoCompacto: Self.zerosCompactos(textoDoPreco).map { "\($0) \(moedaDoPreco)" },
            // Na compra, o preco e o do token comprado: "Quando 1 ETH valer", pagando USDT.
            rotuloDoPreco: preencher(Textos.t("Quando 1 %@ valer"), (comprando ? buy?.symbol : sell?.symbol) ?? ""),
            moedaDoPreco: moedaDoPreco, compra: comprando, recebido: recebidoDaOrdem,
            calculado: recebeExato && deriva == .valor,
            validades: chain.map { Self.validades($0).map { Estado.Validade(segundos: $0.segundos, titulo: $0.titulo) } } ?? [],
            validade: validade,
            livros: livroDisponivel ? opcoesDeLivro.map { opcao in
                switch opcao {
                case .both: return Estado.Livro(id: "both", titulo: Textos.t("Nas duas"))
                case .oneInch: return Estado.Livro(id: "oneInch", titulo: Textos.t("Só 1inch"))
                case .cow: return Estado.Livro(id: "cow", titulo: Textos.t("Só CoW"))
                }
            } : [],
            livro: livroDisponivel ? livroValido.rawValue : nil,
            notaDoLivro: renovacao && livro != .cow && livroValido == .cow ? DualLimitTexts.onlyCoWThisOne : (livroDisponivel ? notaDoLivro : nil),
            alertaDoLivro: livroDisponivel && livroValido == .both, avisoDoLivro: avisoDoLivro,
            avisoDoLivroCautela: avisoDoLivro != nil && suporteDosLivros.noticeIsCaution(oneInchOffered: opcoesDeLivro.contains(.oneInch)),
            semPrazo: chain.flatMap { rede in Self.validades(rede).isEmpty ? preencher(Textos.t("Na %@ a oferta não tem prazo: fica até executar ou você cancelar."), rede.name) : nil },
            custodia: motor?.limitCustodyNote, conferencia: conferenciaDTO, editando: editando,
            podeRefazer: podeRefazer, refazer: refazerMostrado
        )
    }

    /// Os livros que esta ordem aceita (`LimitOrderVenue.options`, a mesma regra do iOS): a rede sem a 1inch e a edicao (que
    /// substitui uma ordem so da CoW; a renovacao escolhe de novo) ficam so com a CoW; a compra da moeda nativa nao vai nas
    /// duas. No Android nao ha a fria.
    private var opcoesDeLivro: [LimitOrderVenue] {
        guard modo == .limite, let chain else { return [.cow] }
        return LimitOrderVenue.options(chain: chain, sell: sell, buy: buy, cold: false, editing: edicao != nil && !renovacao,
                                       support: suporteDosLivros)
    }

    /// A escolha do livro aparece quando ha mais de um livro para esta ordem, ou quando um livro saiu por nao negociar o
    /// token e sobrou um: o dono ve onde a ordem fica e a nota dele (cancelar na 1inch e sempre na rede).
    private var livroDisponivel: Bool { opcoesDeLivro.count > 1 || (suporteDosLivros != .open && !opcoesDeLivro.isEmpty) }

    /// O livro que a ordem usa de fato, o marcado na tela (como no iOS): nunca "Nas duas" quando ela iria so para a CoW, e
    /// nunca a CoW quando ela nao negocia o token (`LimitOrderVenue.effective`).
    private var livroValido: LimitOrderVenue {
        guard modo == .limite, let chain else { return .cow }
        return LimitOrderVenue.effective(livro, chain: chain, sell: sell, buy: buy, cold: false, editing: edicao != nil && !renovacao,
                                         support: suporteDosLivros)
    }

    /// O aviso do par que um livro nao negocia, no texto do Kit (o mesmo do iOS e da recusa do motor).
    private var avisoDoLivro: String? {
        guard modo == .limite else { return nil }
        return suporteDosLivros.notice(oneInchOffered: opcoesDeLivro.contains(.oneInch))
    }

    private var notaDoLivro: String {
        switch livroValido {
        case .both:
            // Duas ordens independentes (decisao do dono, 29/11/2026), como no iOS: o texto do Kit.
            return DualLimitPlanner.dualWhereText()
        case .oneInch: return Textos.t("A ordem fica só na 1inch. Cancelar é sempre na rede, pagando a taxa da rede.")
        case .cow: return Textos.t("A ordem fica só na CoW, como sempre.")
        }
    }

    /// Refazer quando vencer vale com prazo (a ordem "ate cancelar" nao vence), em qualquer livro: so na CoW, so na 1inch e nas
    /// duas (29/11/2026), como no iOS.
    private var podeRefazer: Bool {
        guard modo == .limite, validade != nil, let chain else { return false }
        return Renovacoes.suporta(chain)
    }

    /// O mesmo, lido do pedido da revisao: vale tambem na retomada de uma troca, que nao passa pelo formulario.
    static func podeRefazer(_ pedido: LimitOrderRequest) -> Bool {
        pedido.validFor != nil && Renovacoes.suporta(pedido.chain)
    }

    /// O refazer que a tela mostra: na revisao, o mesmo que o fim do envio registra (`transmitir`); no formulario (sem a ordem
    /// limite da revisao), o do formulario, como sempre. Chamar com a trava.
    private var refazerMostrado: Bool {
        if case .limite(let pedido)? = operacao { return refazer && Self.podeRefazer(pedido) && pedido.twinOf == nil }
        return refazer && podeRefazer
    }

    private func frases(_ operacao: Operacao) -> Estado.Frases {
        func por(_ troca: String, _ limite: String, _ cancelar: String) -> String {
            switch operacao {
            case .troca: return troca
            case .limite: return limite
            case .cancelar: return cancelar
            }
        }
        let mensagem: String
        switch operacao {
        case .troca: mensagem = Textos.t("O saldo novo aparece quando a rede confirmar.")
        case .limite: mensagem = Textos.t("A ordem fica aberta até executar, vencer ou você cancelar.")
        case .cancelar(_, .offchain): mensagem = Textos.t("A CoW recebeu o pedido. Se um solver já estava executando a ordem, ela ainda pode sair.")
        case .cancelar(_, .onchain): mensagem = Textos.t("A ordem deixa de valer quando a rede confirmar a transação.")
        }
        var offchain = false
        if case .cancelar(_, .offchain) = operacao { offchain = true }
        return Estado.Frases(
            tipo: por("troca", "limite", "cancelar"),
            // Com os minutos da rede, e o pedido de deixar o app aberto (revisao de 08/12/2026, como no iOS).
            montando: conferindoFila ? FilaDeNonces.conferindo
                // Auditoria 8, item 3 (como o "conferindo" do iOS): a conferencia das tentativas anteriores da etapa 2.
                : conferindoTentativas ? Textos.t("Conferindo na rede se uma tentativa anterior já criou a ordem nova.")
                : (esperandoDefinitivo || esperandoDefinitivoCoW) && chain != nil ? CancellationWait.waitingText(chain: chain ?? .ethereum)
                : por(Textos.t("Recotando e simulando a troca antes de mostrar."), Textos.t("Montando a ordem e conferindo os dados da rede."),
                      Textos.t("Montando o cancelamento e conferindo a ordem na rede.")),
            naoMontou: por(Textos.t("A troca não foi montada"), Textos.t("A ordem não foi montada"), Textos.t("O cancelamento não foi montado")),
            confirmar: por(Textos.t("Confirmar troca"), Textos.t("Criar ordem limite"), Textos.t("Cancelar a ordem")),
            enviando: por(Textos.t("Enviando a troca"), Textos.t("Enviando a ordem"), Textos.t("Enviando o cancelamento")),
            feito: por(Textos.t("Troca enviada"), Textos.t("Ordem limite criada"), Textos.t("Ordem cancelada")),
            mensagemDoFeito: faseAConcluida
                ? Textos.t("Cancelamento enviado. As ordens novas vêm depois que todos os cancelamentos confirmarem: a carteira pergunta uma por uma.")
                : mensagem,
            incerto: por(Textos.t("Não deu para confirmar a troca"), Textos.t("Não deu para confirmar a ordem"), Textos.t("Não deu para confirmar o cancelamento")),
            passo: cancelarAntes == nil ? nil : (cancelou ? Textos.t("Etapa 2 de 2: a ordem nova") : Textos.t("Etapa 1 de 2: cancelar a ordem atual")),
            explorador: !operacao.limite && !offchain
        )
    }

    private func cotacaoDTO(_ cotacao: TradeQuote, atual: Bool) -> Estado.Cotacao {
        let compra = cotacao.buy
        let partes = emPartes && cotacao.parts != nil
        let minimo = cotacao.minimumOut(inParts: partes)
        func quantia(_ valor: BigUInt) -> String { Fmt.cripto(valor, casas: compra.decimals, simbolo: compra.symbol) }
        let rota: String = {
            if partes { return Textos.t("Em partes pela CoW, conforme chega liquidez") }
            if cotacao.execution == .order { return preencher(Textos.t("Leilão da CoW, o melhor entre %lld"), "\(cotacao.providersCompared)") }
            // Sem comparacao, "o melhor entre" sugeriria a comparacao que o aviso nega (revisao de 05/11/2026).
            if cotacao.unanchored, cotacao.legs.count == 1, cotacao.singleSource || cotacao.providersCompared == 1 { return preencher(Textos.t("%@, sem comparação"), cotacao.legs[0].provider) }
            if let escolhido, escolhido.par == par, cotacao.legs.first?.provider == escolhido.provedor {
                return preencher(Textos.t("%@, escolhido por você"), escolhido.provedor)
            }
            return cotacao.legs.count > 1
                ? preencher(Textos.t("Dividida entre %lld provedores para você receber mais"), "\(cotacao.legs.count)")
                : preencher(Textos.t("%@, o melhor entre %lld"), cotacao.legs.first?.provider ?? "", "\(cotacao.providersCompared)")
        }()
        let explicacao: String = {
            if cotacao.execution == .order {
                return Textos.t("Uma ordem assinada no leilão da CoW: os solvers disputam com a liquidez das corretoras descentralizadas e dos formadores de mercado. Se não couber de uma vez, ela é preenchida em partes, cada uma pelo mínimo garantido ou mais. O que não sair em 30 minutos continua na sua carteira, sem custo.")
            }
            return cotacao.legs.count > 1
                ? preencher(Textos.t("São %lld transações, uma por provedor, assinadas de uma vez. Cada parte é independente: se uma não passar, você fica com o que foi trocado, e o saldo daquela parte continua na sua carteira."), "\(cotacao.legs.count)")
                : Textos.t("Tudo acontece numa transação só. Ou executa inteira, ou nada sai da sua carteira.")
        }()
        let atualGarante = Saldos.decimal(cotacao.minimumOut, casas: compra.decimals)
        let alternativas = cotacao.alternatives.map { alternativa -> Estado.Alternativa in
            let outra = Saldos.decimal(alternativa.out, casas: compra.decimals)
            var diferenca: String?
            if atualGarante > 0 {
                let percentual = (outra / atualGarante - 1) * 100
                diferenca = abs(percentual) < 0.01 ? Textos.t("o mesmo") : (percentual > 0 ? "+" : "−") + Fmt.agrupado(abs(percentual), casas: 2)
                    + "%"
            }
            return Estado.Alternativa(provedor: alternativa.provider, garante: quantia(alternativa.out), diferenca: diferenca,
                                      usar: cotacao.choosing(alternativa) != nil)
        }
        let impacto = cotacao.priceImpactPercent
        let nivel: String
        switch PriceImpact.level(impacto) {
        case .normal: nivel = "normal"
        case .visible: nivel = "visivel"
        case .confirm: nivel = "confirmar"
        case .severe: nivel = "severo"
        }
        // A faixa vermelha do impacto (a partir de 15%): a porcentagem e a perda, na moeda do dono pelo preco do comprado ou,
        // sem preco, no token. Como no iOS.
        let impactoSevero = cotacao.severeImpactBps
        let perdaDoImpacto = cotacao.severeImpactLoss
        let deVenda = Saldos.decimal(cotacao.amountIn, casas: cotacao.sell.decimals)
        let deCompra = Saldos.decimal(minimo, casas: compra.decimals)
        let (preco, invertido): (String, String) = deVenda > 0 && deCompra > 0
            ? (Self.linhaDoPreco(deCompra / deVenda, base: cotacao.sell.symbol, cotada: compra.symbol, quantia: deVenda),
               Self.linhaDoPreco(deVenda / deCompra, base: compra.symbol, cotada: cotacao.sell.symbol, quantia: deCompra))
            : ("", "")
        let dePartes: Estado.Partes? = cotacao.parts.map { p in
            let unica = Saldos.decimal(cotacao.minimumOut, casas: compra.decimals)
            let melhor = Saldos.decimal(p.minimumOut, casas: compra.decimals)
            return Estado.Partes(
                deUmaVez: quantia(cotacao.minimumOut), emPartes: quantia(p.minimumOut),
                ganho: unica > 0 && melhor > unica ? "+" + Fmt.agrupado((melhor / unica - 1) * 100, casas: 2) + "%" : nil,
                notaDeUmaVez: cotacao.execution == .order ? Textos.t("Agora, no leilão da CoW") : Textos.t("Agora, numa transação")
            )
        }
        // O valor mudou e a cotacao e do anterior: a estimativa proporcional, com seis algarismos.
        var estimativa: String?
        if !atual, !recebeExato, let quantidade, !quantidade.isZero, !cotacao.amountIn.isZero,
           cotacao.sell.id == sell?.id, compra.id == buy?.id {
            let bruta = minimo * quantidade / cotacao.amountIn
            let digitos = bruta.decimalString.count
            let unidade = BigUInt.power(of: 10, max(digitos - 6, 0))
            estimativa = (bruta / unidade * unidade).decimalString
        }
        // Abaixo do preco de mercado: a porcentagem e, acima de 15%, a perda (na moeda do dono pelo preco do comprado).
        // B4: em partes (a ordem da CoW) o aviso nao aparece; a ordem fica dentro de 5% da referencia por regra propria.
        let desvio = cotacao.belowMarketBps(inParts: partes)
        let vermelho = TradeMarketGap.band(desvio) == .severe
        let perda = cotacao.belowMarketLoss(inParts: partes) ?? 0
        return Estado.Cotacao(
            atual: atual, garantido: minimo.decimalString, estimativa: estimativa, preco: preco, precoInvertido: invertido, rota: rota,
            provedores: Array(cotacao.legs.prefix(3).map(\.provider)),
            // Em partes, a conta da taxa e outra: fica a da revisao, como no iOS (auditoria de 03/11/2026).
            taxaDaRede: partes ? nil : cotacao.networkFeeFiat(price: { Saldos.shared.preco($0) }),
            garantidoTexto: Fmt.cripto(minimo, casas: compra.decimals, simbolo: compra.symbol, cheio: true),
            doProvedor: Fmt.cripto(partes ? cotacao.parts?.expectedOut ?? cotacao.expectedOut : cotacao.expectedOut, casas: compra.decimals,
                                   simbolo: compra.symbol, cheio: true),
            prazo: cotacao.execution == .order || partes ? (partes ? Textos.t("1 hora") : Textos.t("30 minutos")) : nil,
            impacto: impacto, nivel: nivel,
            impactoPercentual: impactoSevero.map { TradeText.feePercent(UInt32(clamping: max(0, $0))) },
            impactoPerda: perdaDoImpacto.flatMap { perda in Saldos.shared.preco(cotacao.buy).map { Saldos.decimal(perda, casas: cotacao.buy.decimals) * $0 } },
            impactoPerdaNoToken: perdaDoImpacto.map { Fmt.cripto($0, casas: cotacao.buy.decimals, simbolo: cotacao.buy.symbol, cheio: true) },
            partes: dePartes,
            tituloDaRota: cotacao.legs.count > 1 ? Textos.t("Como a sua ordem foi dividida") : Textos.t("Rota da troca"),
            pernas: cotacao.legs.map { Estado.Perna(provedor: $0.provider, fracao: $0.fraction, recebe: quantia($0.expectedOut)) },
            explicacao: explicacao, alternativas: alternativas, semComparacao: cotacao.unanchored,
            abaixoDoMercado: desvio.map { TradeText.feePercent(UInt32(max(0, $0))) }, abaixoDoMercadoVermelho: vermelho,
            abaixoPerda: vermelho ? Saldos.shared.preco(cotacao.buy).map { Saldos.decimal(perda, casas: cotacao.buy.decimals) * $0 } : nil,
            abaixoPerdaNoToken: vermelho ? Fmt.cripto(perda, casas: cotacao.buy.decimals, simbolo: cotacao.buy.symbol, cheio: true) : nil,
            desvio: desvio.map(String.init),
            naSimulacao: cotacao.transferFee.flatMap { $0.fromSimulation ? preencher(Textos.t("Na simulação chegou %@ a menos"), TradeText.feePercent($0.maxBps)) : nil },
            entrada: cotacao.amountIn.decimalString,
            parcial: cotacao.isPartial,
            taxaDoToken: cotacao.transferFee.map { preencher(Textos.t("%@ em cada transferência"), TradeText.feePercent($0.maxBps)) },
            taxaPedeAceite: cotacao.transferFee?.needsConsent == true, taxaBps: Int(cotacao.transferFee?.maxBps ?? 0),
            poderes: TokenRegistry.powerNotes(for: compra)
        )
    }

    /// "1 SOL = 180,25 USDC". Com o preco pequeno demais para seis casas, a base e a potencia de
    /// dez logo abaixo do valor da troca: com 10 milhoes de SHI, "10.000.000 SHI = 0,5829 USDT", e
    /// nao "1 bi SHI = 58,29 USDT" (pedido do dono, 23/10/2026). Sem o valor, a base cresce de mil
    /// em mil: "1 mi BNBFROG = 12,34 USDT", nunca "= 0".
    static func linhaDoPreco(_ taxa: Double, base: String, cotada: String, quantia: Double? = nil) -> String {
        guard taxa.isFinite, taxa > 0, taxa < 0.001 else {
            return "1 \(base) = \(Fmt.agrupado(taxa, casas: 6, aparar: true)) \(cotada)"
        }
        if let quantia, quantia.isFinite, quantia >= 10, quantia < 1e15 {
            let unidade = pow(10, (log10(quantia)).rounded(.down))
            let escalada = taxa * unidade
            if escalada >= 1e-6 {
                let casas = escalada >= 1 ? 4 : min(12, max(4, 3 - Int((log10(escalada)).rounded(.down))))
                return "\(Fmt.agrupado(unidade, casas: 0)) \(base) = \(Fmt.agrupado(escalada, casas: casas, aparar: true)) \(cotada)"
            }
        }
        let unidades = [Textos.t("1 mil"), Textos.t("1 mi"), Textos.t("1 bi"), Textos.t("1 tri"), Textos.t("1 quatri")]
        var escalada = taxa
        var indice = -1
        while escalada < 1, indice < unidades.count - 1 {
            escalada *= 1_000
            indice += 1
        }
        return "\(unidades[indice]) \(base) = \(Fmt.agrupado(escalada, casas: escalada < 1 ? 6 : 4, aparar: true)) \(cotada)"
    }

    /// O aviso de abaixo do preco de mercado do plano, para a revisao (B6): a porcentagem e, na faixa vermelha, a perda.
    static func abaixoDoMercado(_ avisos: [PlanReview.Warning], compra: Asset?) -> Estado.AbaixoDoMercado? {
        for aviso in avisos {
            guard case .belowMarket(let bps, let perda) = aviso else { continue }
            let vermelho = TradeMarketGap.band(bps) == .severe
            let mostra = vermelho ? zip(perda, compra) : nil
            return Estado.AbaixoDoMercado(
                percentual: TradeText.feePercent(UInt32(max(0, bps))), vermelho: vermelho,
                perda: mostra.flatMap { perda, compra in Saldos.shared.preco(compra).map { Saldos.decimal(perda, casas: compra.decimals) * $0 } },
                perdaNoToken: mostra.map { perda, compra in Fmt.cripto(perda, casas: compra.decimals, simbolo: compra.symbol, cheio: true) }
            )
        }
        return nil
    }

    /// O aviso do impacto no preco do plano na faixa vermelha (a partir de 15%), para a revisao: a porcentagem e a perda.
    static func impactoSevero(_ avisos: [PlanReview.Warning], compra: Asset?) -> Estado.ImpactoSevero? {
        for aviso in avisos {
            guard case .highPriceImpact(let percentual, let perda) = aviso, Self.impactoVermelho(aviso) else { continue }
            let mostra = zip(perda, compra)
            return Estado.ImpactoSevero(
                percentual: TradeText.feePercent(UInt32(clamping: max(0, TradeImpactGap.bps(percent: percentual) ?? 0))),
                perda: mostra.flatMap { perda, compra in Saldos.shared.preco(compra).map { Saldos.decimal(perda, casas: compra.decimals) * $0 } },
                perdaNoToken: mostra.map { perda, compra in Fmt.cripto(perda, casas: compra.decimals, simbolo: compra.symbol, cheio: true) }
            )
        }
        return nil
    }

    /// O aviso de impacto no preco na faixa vermelha (a partir de 15%): vai a parte, em `Estado.Revisao.impactoSevero`.
    static func impactoVermelho(_ aviso: PlanReview.Warning) -> Bool {
        if case .highPriceImpact(let percentual, _) = aviso { return TradeImpactGap.isSevere(percent: percentual) }
        return false
    }

    private func revisaoDTO(_ plano: SigningPlan) -> Estado.Revisao {
        let review = plano.review
        let (venda, compra) = ativosDaRevisao
        let sai = zip(review.outgoing, venda).map { Fmt.cripto($0.amount, casas: $1.decimals, simbolo: $1.symbol) }
        let entra = zip(review.incomingMinimum, compra).map { Textos.t("no mínimo ") + Fmt.cripto($0.amount, casas: $1.decimals, simbolo: $1.symbol) }
        // A ordem da CoW com autorizacao antes: a CoW so aceita a ordem depois que a autorizacao
        // confirma na rede, e a espera e essa.
        // Na Ethereum, um bloco a cada 12 s: a espera, dita, nao parece travamento (pedido do dono, 06/11/2026, como no iOS).
        // So com uma transacao na rede antes da ordem (`LimitSendingNote`, o mesmo do iOS): a ordem nas duas sem autorizacao tem
        // duas mensagens e nenhuma confirmacao a esperar.
        // Enviando a ordem limite, a espera da confirmacao tem a nota dela (`LimitSubmitProgress.note`, 14/12/2026, como no iOS):
        // pode levar minutos.
        let notaDoPasso: String? = etapa == .enviando && atual?.limite == true ? progresso?.note : nil
        let nota = notaDoPasso ?? (LimitSendingNote.waitsForConfirmation(plano)
            ? (plano.chain.evmChainID == 1 ? Textos.t("Esta ordem precisa de uma confirmação na Ethereum antes. Leva uns 15 a 30 segundos. Não feche o app até terminar.")
                : preencher(Textos.t("Esta ordem precisa de uma confirmação na %@ antes. Leva alguns segundos. Não feche o app até terminar."), plano.chain.name))
            : Textos.t("Não feche o app até terminar."))
        return Estado.Revisao(
            titulo: review.title, sai: atual?.cancela == true ? nil : sai, entra: atual?.cancela == true ? nil : entra,
            enderecos: review.lines.filter(\.verbatim).map { Estado.Linha(rotulo: $0.label, valor: $0.value) },
            linhas: review.lines.filter { !$0.verbatim }.map { Estado.Linha(rotulo: $0.label, valor: $0.value) }
                + [Estado.Linha(rotulo: Textos.t("De"), valor: carteira?.name ?? "")]
                + (atual?.limite == true && refazerMostrado
                    ? [Estado.Linha(rotulo: Textos.t("Quando vencer"), valor: Textos.t("O app avisa e pergunta se refaz, com o mesmo preço"))] : []),
            // Outra chave ou contrato no controle desta conta vem primeiro (auditoria 8, 14/11/2026): a operacao segue, com o aviso.
            // Editando ou renovando: a espera dita ANTES de o dono assinar o cancelamento (revisao de 08/12/2026, como no iOS).
            avisos: (cancelarAntes != nil && !cancelou ? [CancellationWait.notice(chains: [plano.chain])].compactMap { $0 } : [])
                + (carteira?.foreignControl(on: plano.chain).map { [$0.message] } ?? [])
                // F3: a ordem nova separada da 1inch que fica: as duas podem executar, dito antes de assinar.
                + (cancelou && atual?.limite == true ? [separada?.nota].compactMap { $0 } : [])
                // O de abaixo do preco de mercado e o do impacto a partir de 15% vao a parte (`abaixoDoMercado`, `impactoSevero`):
                // a perda sai na moeda do dono, pelo Kotlin.
                + review.warnings.filter(\.shownInReview).filter { if case .belowMarket = $0 { return false } else { return !Self.impactoVermelho($0) } }
                    .map { Envio.textoDoAviso($0, chain: plano.chain, tipo: .tag) },
            // Na ordem limite, o aviso das duas assinaturas sai.
            transacoes: atual?.limite == true ? 1 : review.transactionCount,
            tituloDasTransacoes: TradeTransactionsNote.title(count: review.transactionCount),
            mensagemDasTransacoes: TradeTransactionsNote.message(plano.chain.family), nota: nota, erro: erroDaRevisao,
            fechada: Troca.contaFechada(Sessao.shared.metadata.wallets.first { $0.id == plano.walletID }, plano),
            aceite: aceiteExigido(plano), aceitou: aceitouRevisao, plano: plano.id.uuidString,
            removerContrato: ContratosInstalados.alvo(carteira, em: plano.chain),
            abaixoDoMercado: Self.abaixoDoMercado(review.warnings, compra: compra),
            impactoSevero: Self.impactoSevero(review.warnings, compra: compra),
            epoca: idDaRevisao.isEmpty ? plano.id.uuidString : idDaRevisao,
            igualAbertaHaMinutos: igualAberta.map { $0.minutes() ?? 0 },
            igualNaoConferida: igualNaoConferida
        )
    }

    /// A troca e a ordem limite numa conta que nao recebe (outra chave no controle, nesta carteira ou no mesmo endereco de outra):
    /// o que for comprado chegaria nela, e quem controla a outra chave leva (pedido do dono, 15/11/2026, a forma mais segura), como
    /// no iOS. Cancelar uma ordem nao recebe nada e segue. Devolve o motivo, ou nil.
    /// A rede ainda nao lida para outra chave no controle tambem nao recebe a compra: ela espera a conferencia, como o Receber.
    static func contaFechada(_ dona: WalletMeta?, _ plano: SigningPlan) -> String? {
        guard plano.review.kind != .cancelOrder, let dona else { return nil }
        if !dona.recebe(on: plano.chain) || Sessao.shared.metadata.wallets.marcadaEmOutra(dona, on: plano.chain) != nil {
            return Textos.t("A troca fica fechada nesta conta: o que você comprar chegaria nela, e quem controla a outra chave leva.")
        }
        return dona.controlChecked(on: plano.chain) ? nil : Textos.t("Esta conta ainda não foi conferida nesta rede. Tente de novo em instantes.")
    }

    private func resultadoDTO() -> Estado.Resultado? {
        guard etapa == .enviada || etapa == .incerta, let rede = atual?.rede ?? chain else { return nil }
        let (nome, detalhe): (String, String?)
        switch situacao {
        case .pending: (nome, detalhe) = ("pendente", nil)
        case .confirmed(let texto): (nome, detalhe) = ("confirmado", texto)
        case .failed(let motivo): (nome, detalhe) = ("falhou", motivo)
        }
        let ultimo = ids.last
        let mostraExplorador = atual.map(frases)?.explorador == true && !ordemDaCoW
        func ms(_ duracao: Duration) -> Int { Int(duracao.components.seconds * 1_000) }
        return Estado.Resultado(id: ultimo, explorador: rede.explorerName,
                                url: mostraExplorador ? ultimo.flatMap { rede.explorerURL(tx: $0)?.absoluteString } : nil,
                                situacao: nome, detalhe: detalhe, ordem: ordemDaCoW, parcial: parcial,
                                primeiraLeituraMs: ms(TradeOutcome.firstRead(rede)), leituraMs: ms(TradeOutcome.readEvery))
    }

    private func andamentoDTO() -> Estado.Andamento? {
        guard let andamento, let compra = ativosDaRevisao.compra else { return nil }
        let estado: String
        switch andamento.state {
        case .open: estado = "aberta"
        case .filled: estado = "preenchida"
        case .expired: estado = "vencida"
        case .cancelled: estado = "cancelada"
        }
        return Estado.Andamento(estado: estado, fracao: andamento.fraction,
                                recebido: Fmt.cripto(andamento.receivedBuy, casas: compra.decimals, simbolo: compra.symbol),
                                garantido: Fmt.cripto(andamento.minimumBuy, casas: compra.decimals, simbolo: compra.symbol))
    }
}

private func zip<A, B>(_ a: A?, _ b: B?) -> (A, B)? {
    guard let a, let b else { return nil }
    return (a, b)
}

// MARK: A ponte

extension Troca {
    /// Os metodos "troca.*" e "ordens.*". As chamadas que vao a rede bloqueiam ate a resposta: o
    /// Kotlin chama de uma corrotina fora da thread principal e recebe o retrato novo. `alvo` diz a
    /// troca de qual tela: a da aba (sem alvo), a de editar uma ordem ou a de cancelar uma.
    static func chamar(_ metodo: String, _ pedido: JSONValue) throws -> Data {
        // Achado 2 da auditoria de 0fa31e71: o codigo da tela que pede uma troca nova, devolvido nos retratos dela.
        let tela = pedido["tela"]?.doubleValue.map { Int($0) }
        switch metodo {
        case let lote where lote.hasPrefix("ordens.renovarTodas."):
            // "Renovar todas" em lote na carteira quente (14/12/2026): a tela do lote (`RenovacaoEmLote`).
            return try RenovacaoEmLote.chamar(lote, pedido)
        case "ordens.lista":
            // Revisao de 17/12/2026, g: travado, nada e lido (a resposta de travado de sempre), sem depender de o laco do Kotlin
            // ter parado.
            guard Sessao.shared.fase == .unlocked else { throw Sessao.Falha.travada }
            RenovacaoEmLote.fecharSemTela()
            let inicial = pedido["inicial"]?.boolValue ?? false
            Nucleo.esperarSemErro { await Ordens.shared.ler(inicial: inicial) }
            return try Nucleo.json(Ordens.shared.retrato())
        case "ordens.retrato":
            RenovacaoEmLote.fecharSemTela()
            return try Nucleo.json(Ordens.shared.retrato())
        case "ordens.dispensarSolta":
            if let id = pedido["id"]?.stringValue { try Ordens.dispensarSolta(id) }
            return try Nucleo.json(Ordens.shared.retrato())
        case "ordens.dispensarSoltas":
            // Build 28, A2: "Dispensar todas": as linhas desta carteira que a tela mostrava (os ids), numa gravacao so.
            try Ordens.dispensarSoltas((pedido["ids"]?.arrayValue ?? []).compactMap(\.stringValue))
            return try Nucleo.json(Ordens.shared.retrato())
        case "troca.editar":
            // A edicao desta mesma ordem que ficou no meio retoma de onde parou: a ordem antiga pode ja ter saido da lista,
            // cancelada pela etapa 1 (pentest de 17/11/2026).
            if let retomada = retomarEdicao(ordem: pedido["ordem"]?.stringValue ?? "", tela: tela) { return try retrato(retomada) }
            // So a ordem da lista da carteira em uso.
            guard let (ordem, dona) = Ordens.shared.daLista(pedido["ordem"]?.stringValue ?? ""),
                  dona == Sessao.shared.metadata.selectedWalletID else { throw Nucleo.Falha(erro: "troca.semOrdem") }
            // Pentest de 15/12/2026, N1 e M1: a ordem (ou a irma) numa troca em curso, ou nas maos do lote vivo: nada abre.
            guard Renovacoes.segura(ordem) == nil else { throw Nucleo.Falha(erro: "troca.semOrdem") }
            return try retrato(try editar(ordem, carteira: dona, tela: tela))
        case "troca.renovar":
            // Renovar todas: a ordem da lista da carteira em uso, cancelada na rede e refeita com prazo de 30 dias.
            // A da CoW de um par cuja gemea na 1inch este "Renovar todas" acabou de cancelar tambem passa: a lista pode ter
            // sido lida de novo depois de o cancelamento da 1inch entrar na rede, e a ordem deixava de ser "renovavel" no
            // meio do caminho (pentest final de 07/12/2026). A prova da 1inch continua exigida antes da ordem nova.
            guard let (ordem, dona) = Ordens.shared.daLista(pedido["ordem"]?.stringValue ?? ""),
                  dona == Sessao.shared.metadata.selectedWalletID,
                  Ordens.renovavel(ordem) || Ordens.renovandoPar(ordem),
                  // Pentest de 15/12/2026, N1 e M1.
                  Renovacoes.segura(ordem) == nil else { throw Nucleo.Falha(erro: "troca.semOrdem") }
            let livro = LimitOrderVenue(rawValue: pedido["livro"]?.stringValue ?? "") ?? .cow
            return try retrato(try renovar(ordem, carteira: dona, livro: livro, tela: tela))
        case "ordens.gemea":
            // A folha de uma ordem so da 1inch abriu: a linha de novo, com o "Criar também na CoW" se a CoW negocia o par.
            let id = pedido["ordem"]?.stringValue ?? ""
            return try esperar {
                guard let linha = await Ordens.shared.linhaComGemea(id) else { throw Nucleo.Falha(erro: "troca.semOrdem") }
                return try Nucleo.json(linha)
            }
        case "troca.gemea":
            // "Criar também na ...": so a ordem da lista da carteira em uso, direto na revisao da gemea no outro livro.
            guard let (ordem, dona) = Ordens.shared.daLista(pedido["ordem"]?.stringValue ?? ""),
                  dona == Sessao.shared.metadata.selectedWalletID,
                  // Pentest de 15/12/2026, N1 e M1.
                  Renovacoes.segura(ordem) == nil else { throw Nucleo.Falha(erro: "troca.semOrdem") }
            let troca = paraGemea(tela: tela)
            Nucleo.esperarSemErro { await troca.criarGemea(ordem, carteira: dona) }
            // Sem pedido (a ordem deixou de caber desde a leitura, ou a CoW nao respondeu agora): nada a revisar, e a tela rele.
            guard troca.trava.withLock({ troca.etapa != .formulario }) else {
                encerrar("gemea", instancia: troca.instancia)
                throw Nucleo.Falha(erro: "troca.semOrdem")
            }
            return try retrato(troca)
        case "troca.cancelar":
            guard let ordem = Ordens.shared.ordem(pedido["ordem"]?.stringValue ?? ""),
                  // Pentest de 15/12/2026, N1 e M1: o Cancelar de uma ordem numa troca em curso deixaria a troca criar a nova.
                  Renovacoes.segura(ordem) == nil else { throw Nucleo.Falha(erro: "troca.semOrdem") }
            let troca = paraCancelar(tela: tela)
            Nucleo.esperarSemErro { await troca.cancelar(ordem) }
            return try retrato(troca)
        case "troca.encerrar":
            encerrar(pedido["alvo"]?.stringValue ?? "", instancia: pedido["instancia"]?.stringValue,
                     tela: pedido["tela"]?.doubleValue.map { Int($0) })
            return try Nucleo.json(["ok": true])
        case "ordens.vencidas":
            RenovacaoEmLote.fecharSemTela()
            Nucleo.esperarSemErro { await Renovacoes.atualizar() }
            return try Nucleo.json(Renovacoes.Perguntas(pergunta: Renovacoes.pergunta(), troca: Renovacoes.perguntaDaTroca(),
                                                        avisoDaTroca: Renovacoes.avisoDaTroca()))
        case "ordens.adiarTroca", "ordens.desistirTroca", "ordens.vistoAvisoDaTroca":
            let id = pedido["id"]?.stringValue ?? ""
            if metodo == "ordens.adiarTroca" { Renovacoes.adiarTroca(id) }
            if metodo == "ordens.desistirTroca" { Renovacoes.desistirTroca(id) }
            if metodo == "ordens.vistoAvisoDaTroca" { Renovacoes.avisoDaTrocaVisto() }
            return try Nucleo.json(Renovacoes.Perguntas(pergunta: Renovacoes.pergunta(), troca: Renovacoes.perguntaDaTroca(),
                                                        avisoDaTroca: Renovacoes.avisoDaTroca()))
        case "ordens.adiarTrocasDoLote":
            // A pergunta do lote, so o "Agora nao" (16/12/2026): todas saem da pergunta desta abertura.
            Renovacoes.adiarTodas((pedido["antigas"]?.arrayValue ?? []).compactMap(\.stringValue))
            return try Nucleo.json(Renovacoes.Perguntas(pergunta: Renovacoes.pergunta(), troca: Renovacoes.perguntaDaTroca(),
                                                        avisoDaTroca: Renovacoes.avisoDaTroca()))
        case "troca.retomar":
            guard let registro = Renovacoes.trocaPronta(pedido["id"]?.stringValue ?? ""),
                  registro.walletID == Sessao.shared.metadata.selectedWalletID,
                  // A troca que a tela do lote esta cuidando nao e retomada por fora (14/12/2026).
                  !Renovacoes.noLote(registro.replacement?.oldOrderID ?? ""),
                  // I1 da auditoria 9: nem a que tem um envio em voo noutra tela (a etapa 2 esperando a autorizacao, a tela ja fechada).
                  !antigasEnviando().contains((registro.replacement?.oldOrderID ?? "").lowercased()),
                  Renovacoes.conferenciaDaTroca(registro)?.0.blocks != true else { throw Nucleo.Falha(erro: "troca.semOrdem") }
            Renovacoes.adiarTroca(registro.orderID)
            let troca = paraRetomar(tela: tela)
            Nucleo.esperarSemErro { await troca.retomar(registro) }
            return try retrato(troca)
        case "ordens.adiar":
            Renovacoes.adiar(pedido["ordem"]?.stringValue ?? "")
            return try Nucleo.json(["pergunta": Renovacoes.pergunta()])
        case "ordens.naoRefazer":
            Renovacoes.esquecer(pedido["ordem"]?.stringValue ?? "")
            return try Nucleo.json(["pergunta": Renovacoes.pergunta()])
        case "troca.criarDeNovo":
            guard let troca = criarDeNovo(pedido["id"]?.stringValue ?? "", tela: tela) else { throw Nucleo.Falha(erro: "troca.semOrdem") }
            return try retrato(troca)
        case "troca.refazer":
            guard let vencida = Renovacoes.vencida(pedido["ordem"]?.stringValue ?? ""),
                  vencida.registro.walletID == Sessao.shared.metadata.selectedWalletID else { throw Nucleo.Falha(erro: "troca.semOrdem") }
            return try retrato(refazer(vencida, continuar: pedido["continuar"]?.boolValue ?? true, tela: tela))
        default:
            break
        }
        // g: o retrato da troca nao sai com o app travado (o vigia do fim do envio pergunta de 5 em 5 s).
        if metodo == "troca.estado", Sessao.shared.fase != .unlocked { throw Sessao.Falha.travada }
        // Achado 1 da auditoria de 0fa31e71: a tela que ja mostra uma troca manda a instancia dela, e so ela responde.
        let troca = try instancia(pedido["alvo"]?.stringValue, instancia: pedido["instancia"]?.stringValue)
        switch metodo {
        case "troca.estado": break
        case "troca.lerSaldo": Nucleo.esperarSemErro { await troca.lerSaldo() }
        case "troca.definir": troca.definir(pedido)
        case "troca.cotar": Nucleo.esperarSemErro { await troca.cotar(pedido["chave"]?.stringValue ?? "") }
        case "troca.opcoes": return try Nucleo.json(troca.opcoes(vendendo: pedido["vende"]?.boolValue ?? false))
        case "troca.sugeridasNaRede":
            let ids = (pedido["ativos"]?.arrayValue ?? []).prefix(200).compactMap(\.stringValue)
            return try Nucleo.json(troca.sugeridasNaRede(texto: String((pedido["texto"]?.stringValue ?? "").prefix(128)), ids: Array(ids)))
        case "troca.conferirNaRede":
            let moeda = pedido["moeda"]?.stringValue ?? ""
            return try Nucleo.json(esperar { await troca.conferirNaRede(moeda: moeda) })
        case "troca.preparar": try troca.preparar(ativo: pedido["ativo"]?.stringValue ?? "", vende: pedido["vende"]?.boolValue ?? true)
        case "troca.permite":
            let ids = (pedido["ativos"]?.arrayValue ?? []).compactMap(\.stringValue)
            return try Nucleo.json(["permite": troca.permite(ids)])
        case "troca.daMoeda": return try Nucleo.json(troca.daMoeda(pedido["coingecko"]?.stringValue ?? ""))
        case "troca.revisar": Nucleo.esperarSemErro { await troca.revisar() }
        case "troca.salvarRefazer": troca.salvarRefazer()
        case "troca.remontar": Nucleo.esperarSemErro { await troca.remontar() }
        case "troca.retransmitir": Nucleo.esperarSemErro { await troca.retransmitir() }
        case "troca.pararEnvio": troca.pararEnvio()
        case "troca.acompanhar": Nucleo.esperarSemErro { await troca.acompanhar() }
        case "troca.fechar": troca.fechar()
        case "troca.criarMesmoAssim": Nucleo.esperarSemErro { await troca.criarAbaixoDoMercado() }
        case "troca.aceitarRevisao":
            troca.marcarAceiteDaRevisao(pedido["marcado"]?.boolValue ?? false, plano: pedido["plano"]?.stringValue ?? "")
        default: throw Nucleo.Falha(erro: "metodo desconhecido: \(metodo)")
        }
        return try retrato(troca)
    }

    /// "troca.assinar": a credencial e, na carteira com passphrase, a passphrase depois dela.
    /// `instancia`: a troca que a revisao mostra (achado 1 da auditoria de 0fa31e71): so ela assina, mesmo tirada do lugar.
    static func assinar(_ credencial: Credencial, passphrase: SecureBytes?, folga: Int?, alvo: String?, instancia id: String? = nil,
                        mostrado: String? = nil, criarIgual: Bool = false) throws -> Data {
        let troca: Troca
        do { troca = try instancia(alvo, instancia: id) } catch {
            credencial.zerar()
            passphrase?.wipe()
            throw error
        }
        let pedido = Embrulho((credencial, passphrase))
        try esperar { try await troca.assinar(pedido.valor.0, passphrase: pedido.valor.1, folga: folga, mostrado: mostrado, criarIgual: criarIgual) }
        return try retrato(troca)
    }

    private static func retrato(_ troca: Troca) throws -> Data {
        let numero = contagem.withLock { () -> Int in
            ultimoNumero += 1
            return ultimoNumero
        }
        let metadata = Sessao.shared.metadata
        let estado = troca.estado()
        // L-2 (17/12/2026): com um plano montado, o nome, a passphrase e a conferencia sao os da carteira do plano (a que assina e
        // a do resultado), e nao os da escolhida agora.
        let doPlano = estado.carteiraDoPlano.flatMap(UUID.init(uuidString:)).flatMap { id in metadata.wallets.first { $0.id == id } }
        let carteira = doPlano ?? metadata.selectedWallet
        return try Nucleo.json(Retrato(numero: numero, troca: estado, moeda: metadata.settings.currency,
                                       pedePassphrase: PortaDaPassphrase.precisa(carteira), nomeDaCarteira: carteira?.name ?? "",
                                       semConferencia: PortaDaPassphrase.semConferencia(carteira), epocaDoTravar: Sessao.shared.epocaAtual))
    }

    private static let contagem = NSLock()
    nonisolated(unsafe) private static var ultimoNumero = 0

    /// A etapa mudou no meio de uma chamada longa (montando, transmitindo): a interface fica
    /// sabendo sem esperar a resposta.
    func avisar() {
        // O envio em voo no travar terminou com o app ainda travado: o que ficou para ele sai aqui (17/12/2026).
        if Sessao.shared.fase != .unlocked { trava.withLock { limparSePuder() } }
        guard let json = try? Self.retrato(self) else { return }
        Eventos.emitir("troca", json)
    }

    /// Cada retrato leva um numero crescente: a interface descarta o que chegar fora de ordem.
    struct Retrato: Encodable {
        let numero: Int
        let troca: Estado
        let moeda: String
        let pedePassphrase: Bool
        let nomeDaCarteira: String
        /// A carteira com passphrase que esta versao nao confere: a tela recusa antes de pedir a passphrase e o PIN.
        let semConferencia: Bool
        /// L-2: sobe a cada travar. A tela que espera o fim de um envio so reabre a revisao sem nenhum travar no meio.
        let epocaDoTravar: Int
    }
}

// MARK: A leitura do contrato do token comprado

extension Troca {
    /// O token comprado fora da lista na revisao desta troca (a troca ou a ordem limite, nunca o cancelamento) e a compra
    /// na moeda da rede, para a leitura do contrato (`ContractReading`, a mesma do iOS). Nil: nada a ler.
    /// `instancia`: a troca que a revisao mostra (achado 1 da auditoria de 0fa31e71). Sem ela, o token do pedido de outra tela do
    /// mesmo alvo (ou nenhum, e o "sem leitura" tirava o aceite do risco alto da revisao de baixo).
    static func compraDaLeitura(alvo: String, instancia id: String? = nil) -> (Asset, BigUInt?)? {
        guard let troca = try? instancia(alvo, instancia: id) else { return nil }
        return troca.trava.withLock { () -> (Asset, BigUInt?)? in
            guard troca.etapa == .revisao, let atual = troca.atual else { return nil }
            let pedido: (sell: Asset, buy: Asset, amount: BigUInt, chain: Chain)
            switch atual {
            case .troca(let request, _): pedido = (request.sell, request.buy, request.amountIn, request.chain)
            case .limite(let request): pedido = (request.sell, request.buy, request.amountIn, request.chain)
            case .cancelar: return nil
            }
            guard ContractReading.readsOnTrade(pedido.buy) else { return nil }
            let compra = ContractReading.nativeEquivalent(amount: pedido.amount, sell: pedido.sell, chain: pedido.chain,
                                                          // Pentest de 15/12/2026, L4 (como no iOS): so a cotacao firme decide.
                                                          sellPrice: Saldos.shared.precoFirme(pedido.sell),
                                                          nativePrice: Saldos.shared.precoFirme(.native(pedido.chain)))
            return (pedido.buy, compra)
        }
    }
}
