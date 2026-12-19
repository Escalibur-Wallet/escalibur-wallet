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
// 4. A revisao das novas de todas as redes (`prepareCreatesAll`) e UMA confirmacao para todas (FIX 9b, 17/12/2026: blocos de
//    ate 200 por rede; acima disso, a confirmacao seguinte abre sozinha na mesma tela) (`refreshCreatesAll` no toque,
//    `executeCreatesAll`). As que ainda esperam a prova seguem no andamento e voltam numa revisao nova quando a rede provar.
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
        /// Auditoria F4: o fim da ordem nova (ms), contado de onde o Kit conta; a tela escreve "Vale até" com a data e a hora.
        var valeAte: Double? = nil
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
        /// api-kit 24: as linhas de par nos dois livros (duas ordens cada), ditas no motivo da biometria.
        var nasDuas = 0
        /// As linhas cuja ordem que fica no outro livro nao muda (a gemea nova herda o prazo dela).
        let naoMudam: Int
        let linhas: [LinhaDeOrdem]
        /// L5 (17/12/2026, como no iOS): as novas por livro, uma unidade por linha da tabela ("Criar nas duas" em linhas).
        var criarCoW = 0
        var criarUmInch = 0
        var criarDuas = 0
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
        /// Auditoria de 16/12/2026, F6: a segunda confirmacao so da CoW (o cancelamento que nao saiu ou ficou sem resposta).
        var reenvio = false
        /// Build 28, A5: o envio desta revisao nao saiu em rede nenhuma: o motivo de cada rede no alto, e "Tentar de novo".
        var naoSaiu: [RedeQueFalhou] = []
        /// FIX 9a (17/12/2026, como no iOS): a leitura do contrato de cada token comprado fora da lista (uma por rede e token).
        var contratos: [ContratoDoLote] = []
    }

    /// FIX 9a: o cartao da leitura de um token (o mesmo da revisao de uma ordem so), o aceite do risco alto e se a leitura nao
    /// veio (o "Ler de novo").
    struct ContratoDoLote: Encodable {
        let id: String
        let titulo: String
        let cartao: ContractReadingCard
        let aceito: Bool
        let ilegivel: Bool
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
        /// FIX 9c (17/12/2026): a conta de todas as redes juntas ("Cancelando: 37 de 100", "Confirmando: 91 de 100").
        var linha: String? = nil
        /// Auditoria 2 do Kit (17/12/2026), A1: as provas prontas e os termos da 1inch ainda chegando ("Preparando as ordens
        /// novas"). A2: por que a rodada espera agora (`RenewWaitReason.text`); nil: nada a dizer.
        var preparando = false
        var espera: String? = nil
    }

    struct OrdemNova: Encodable {
        let linha: LinhaDeOrdem
        let abaixo: Bool
        /// M9 (17/12/2026, como no iOS): sem preco de mercado para comparar (o rotulo diz isso, e nao "abaixo do preco").
        var semPreco = false
        /// Pentest de 15/12/2026, A4 (como no iOS): os avisos do plano desta ordem (`shownInReview`).
        let avisos: [String]
        /// Auditoria de 16/12/2026, F3: cada autorizacao que o plano assina (`RenewBatchDriver.approvals`): valor e contrato.
        let autorizacoes: [String]
    }

    struct RedeDaCriacao: Encodable {
        let id: String
        let nome: String
        let ordens: [OrdemNova]
        let novas: Int
        /// api-kit 24: as novas "nas duas" deste bloco, ditas no motivo da biometria.
        var nasDuas = 0
        let mais: Int
        /// F3: as transacoes na rede deste bloco e a taxa maxima delas (o custo montado com a folga de 25% do Kit); nil sem
        /// transacao (so mensagens da CoW).
        let transacoes: Int
        let taxa: String?
        /// M2 da auditoria do Kit (17/12/2026, como no iOS): TODAS as autorizacoes do bloco (`blockApprovals`), na ordem do
        /// envio, no cartao da rede, fora da lista que recolhe depois de 5 linhas: o token, o valor exato e quem pode gastar.
        var autorizacoes: [String] = []
        /// Auditoria 2, A2: por que linhas desta rede ficaram para a confirmacao seguinte sem recusa (`RenewCreatePrep.waitReason`).
        var espera: String? = nil
    }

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
        /// F5: a vez desta revisao; a tela avisa que a mostrou ("ordens.renovarTodas.mostrou") e so entao ela conta como vista.
        let vez: Int
        /// Build 28, A5: as redes cujo cancelamento nao saiu nesta rodada, com o motivo, no alto (ate a tela mudar).
        var falharam: [RedeQueFalhou] = []
        /// Auditoria de 17/12/2026, L1 (como no iOS): a marca das antigas canceladas ha mais de 24 h, com a idade de cada uma;
        /// nil sem nenhuma. A confirmacao devolve "antigas" marcada.
        var aceiteAntigas: String? = nil
    }

    struct RedeDoEnvio: Encodable {
        let id: String; let nome: String; let feitas: Int; let total: Int
        /// Auditoria 2, A2: a rede esperando a 1inch liberar (`deps.waiting`); as linhas continuam "enviando".
        var espera: String? = nil
    }

    struct Envio: Encodable {
        let redes: [RedeDoEnvio]; let feitas: Int; let total: Int; let linhas: [LinhaDeOrdem]
        var espera: String? = nil
    }

    struct RedeDoResumo: Encodable { let id: String; let nome: String; let canceladas: Int; let recriadas: Int; let esperando: Int }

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
        /// Build 28, A5: as ja canceladas antes (adotadas), fora das contas desta rodada, e quantas delas foram criadas.
        let adotadas: Int
        let adotadasCriadas: Int
        let podeTentarDeNovo: Bool
        /// Auditoria 2, A2: o envio parou por um 429 da 1inch alem da paciencia (`RenewCreateReport.waitReason`).
        var espera: String? = nil
        /// Auditoria 2, item 7: as linhas da 1inch sem base da prova do cancelamento, listadas (nao so contadas em "ficaram").
        var semBase: [Grupo] = []
    }

    struct Retrato: Encodable {
        /// Esta tela do lote: o "fechar" de uma tela que ja saiu nunca fecha a de agora.
        let id: String
        /// Auditoria de 16/12/2026, P4: cresce a cada retrato; a tela ignora um mais velho que o que ja mostra.
        let versao: Int
        /// O numero da tela que abriu este lote (dado ao abrir): antes da primeira resposta, a tela aceita os eventos com o numero
        /// dela, e o andamento da chamada de abertura aparece (17/12/2026).
        let tela: String
        /// P2: as antigas desta rodada, para a tela reabrir dos registros se o lote fechar sem ela.
        let antigas: [String]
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
    /// P4: a versao do retrato (na trava do retrato).
    private var versao = 0
    /// F5: a vez da revisao das novas que a tela mostra.
    private var vezDaRevisao = 0
    /// F5: as redes cujo bloco a tela avisou ter mostrado nesta vez (`markShown` feito).
    private var mostradas = Set<String>()
    /// F6: os UIDs da CoW cujo cancelamento nao saiu ou ficou sem resposta (por rede), a segunda confirmacao so da CoW, e o que
    /// a prova ja liberou enquanto ela espera o dono.
    private var cowPendente: [String: [String]] = [:]
    private var reenvio: RenewCancelAllPrep?
    private var uidsDoReenvio: [String: [String]] = [:]
    private var reenvioFeito = false
    private var prontasGuardadas: [String: [String]] = [:]
    private var gemeasGuardadas: [String: [RenewCreate]] = [:]
    /// api-kit 23, M1: o resto de cada rede alem do bloco de 20 mostrado (o `remaining` da montagem). A remontagem do toque so
    /// leva o bloco, por isso o resto e guardado aqui e segue para o bloco seguinte.
    private var resto: [String: (antigas: [String], extras: [RenewCreate])] = [:]
    /// api-kit 23, M2: a epoca da sessao no inicio do passo; antes de cada envio e dentro da assinatura, o passo so segue com a
    /// tela aberta, o app destravado e a mesma epoca.
    private var epocaDoPasso: Int?
    /// api-kit 23, L3: a parada pela CoW pendente ja aconteceu nesta rodada.
    private var paradaPelaCoW = false
    /// api-kit 24: do toque confirmado ate o envio voltar (na trava do retrato).
    private var emEnvio = false
    /// Re-auditoria R1: as antigas cujo aviso persistente "Falta criar a ordem nova" esta rodada armou (na trava do retrato).
    private var avisosArmados = Set<String>()
    /// Re-auditoria N1: as antigas cujos registros o condutor ja gravou nesta rodada (antes de `tomar`), para armar o aviso
    /// de quem sai do app no meio do envio do cancelamento (na trava do retrato).
    private var salvas = Set<String>()
    /// Re-auditoria R2: as antigas que a prova liberou nesta rodada, por rede (a conta de "Canceladas" nunca conta duas vezes).
    private var provadas: [String: Set<String>] = [:]
    /// Build 28, A5: as antigas de rodadas anteriores que esta adotou (fora de "Canceladas"), e as linhas cujo cancelamento ja
    /// saiu e ainda confirma quando o lote montou (fora de "Ficam como estao").
    private var adotadasDaRodada = Set<String>()
    private var adotadasCriadas = 0
    private var confirmando = Set<String>()
    /// A5: as redes cujo envio do cancelamento falhou nesta rodada, com o motivo, no alto da revisao (cancelar ou criar).
    private var falhasDoEnvio: [String: String] = [:]
    /// FIX 9a e M6 (17/12/2026, como no iOS): o que a rodada ja perguntou (o par a CoW, a leitura do contrato de cada token),
    /// guardado ate ela acabar; o aceite do risco alto de cada token (a chave de `RenewContractScans.key`); as linhas que a
    /// leitura tirou, pelo motivo.
    private var respostasDoPar: [RenewPairProbes.Pair: LimitOrderPairSupport] = [:]
    private var leituras: [String: RenewContractScans.Group] = [:]
    private var ordemDasLeituras: [String] = []
    private var leiturasAceitas = Set<String>()
    private var bloqueadas: [RenewContractScans.Block: [String]] = [:]
    /// Algum cancelamento desta rodada ja saiu: a leitura do contrato nao monta mais a rodada de novo.
    private var cancelouAlgo = false
    /// FIX 9c: a conta de todas as redes no andamento (na trava do retrato), e o que ela soma.
    private var cabecalho: String?
    private var linhasACancelar: [String: Int] = [:]
    private var redesCanceladas = Set<String>()
    private var aProvar = 0
    /// M9: as linhas da marca de preco sem preco de mercado (ids minusculos).
    private var semPrecoPendentes = Set<String>()
    /// L1 da auditoria (17/12/2026): as linhas cuja antiga foi cancelada ha mais de 24 h, com os dias (a marca propria).
    private var antigasPendentes: [String: Int] = [:]
    /// As redes do condutor, para as linhas que a revisao mostra esperando a prova (`markShown(pending:)`).
    private var redesDoLote: [String: any RenewBatchNetwork] = [:]
    /// L4 do Kit (auditoria de 17/12/2026, como no iOS): as linhas cujo cancelamento da 1inch nao tem base saem do lote da rede
    /// (`RenewCancelPrep.refused`) e ficam como estao, com o motivo: nada delas e cancelado nem criado, e a prova nunca as espera.
    private var semBase: [(rede: String, antiga: String, motivo: String)] = []
    /// Auditoria 2 do Kit (17/12/2026), A1: a leitura dos termos da taxa da 1inch (`warmCreates`) que anda enquanto o dono le a
    /// revisao do cancelamento; cancelada ao fechar (na trava do retrato).
    private var aquecimento: Task<Void, Never>?
    /// A2: a rede que espera a 1inch liberar durante o envio (`deps.waiting`), com o texto (na trava do retrato).
    private var esperaDaRede: [String: String] = [:]
    /// A2: a espera da montagem (as linhas que a 1inch limitou, montadas de novo sozinhas), e a do envio que parou por ela.
    private var esperaDaMontagem: String?
    /// Auditoria 4, item 6: o inicio da espera da montagem (o teto de 10 minutos), e as linhas guardadas quando ela parou no teto.
    private var inicioDaEspera: Date?
    private var paradas: [String: (antigas: [String], extras: [RenewCreate])] = [:]
    private var esperaDoResumo: String?
    /// A3: as linhas (rowID minusculo) que o condutor ja comecou a enviar (`beforeCreate`); o andamento chega como contagem,
    /// fora da ordem das linhas (na trava do retrato).
    private var iniciadas = Set<String>()

    /// A5: as antigas (e as irmas da 1inch) com troca em curso desta carteira, ou com cancelamento enviado ainda confirmando.
    private static func cancelamentosEmCurso(_ carteira: UUID) -> Set<String> {
        var saida = Set<String>()
        for registro in LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteira) {
            for id in [registro.replacement?.oldOrderID, registro.replacement?.oneInchHash].compactMap({ $0 }) { saida.insert(id.lowercased()) }
        }
        for linha in OpenOrderRow.rows(Ordens.shared.abertas()) where linha.orders.contains(where: { Ordens.shared.estaCancelando($0.id) }) {
            saida.insert(linha.id.lowercased())
        }
        return saida
    }

    private init(inicio: Inicio, carteira: UUID) {
        self.inicio = inicio
        self.carteiraID = carteira
    }

    private static let trava = NSLock()
    nonisolated(unsafe) private static var atual: RenovacaoEmLote?

    /// Build 28, A4: uma tela do lote aberta (a oferta de remover a autorizacao espera ela fechar).
    static var aberto: Bool { trava.withLock { atual.map { lote in lote.travaDoRetrato.withLock { !lote.fechado } } ?? false } }

    /// Bug hunt 16: montar e emitir o retrato numa trava so (dois avisos ao mesmo tempo nunca saem fora de ordem).
    private let travaDoEmitir = NSLock()

    // MARK: Retrato

    func retrato() -> Retrato {
        let carteira = Sessao.shared.metadata.wallets.first { $0.id == carteiraID }
        return travaDoRetrato.withLock {
            versao += 1
            var etapa = "montando", titulo = Textos.t("Renovar todas")
            var texto: String?
            var cancelamento: Cancelamento?, andamento: Andamento?, criacao: Criacao?, envio: Envio?, resumo: Resumo?
            switch tela {
            case .montando(let t): texto = t
            case .falhou(let t): etapa = "falhou"; texto = t
            case .cancelar(let c):
                etapa = "cancelar"; cancelamento = c
                titulo = c.reenvio ? Textos.t("Cancelar na CoW") : Textos.t("Cancelar as ordens antigas")
            case .andamento(let a): etapa = "andamento"; titulo = Textos.t("Renovar todas"); andamento = a
            case .criar(let c): etapa = "criar"; titulo = Textos.t("Criar as ordens novas"); criacao = c
            case .enviando(let e): etapa = "enviando"; titulo = Textos.t("Criando as ordens"); envio = e
            case .resumo(let r): etapa = "resumo"; titulo = Textos.t("Resumo"); resumo = r
            }
            return Retrato(id: id.uuidString, versao: versao, tela: tela_, antigas: minhas.sorted(), etapa: etapa, titulo: titulo, ocupado: ocupado, nota: nota, texto: texto, moedas: moedas,
                           cancelamento: cancelamento, andamento: andamento, criacao: criacao, envio: envio, resumo: resumo,
                           pedePassphrase: PortaDaPassphrase.precisa(carteira), nomeDaCarteira: carteira?.name ?? "",
                           semConferencia: PortaDaPassphrase.semConferencia(carteira), avisa: carteira.map { !$0.hasPassphrase } ?? false)
        }
    }

    private func emitir() {
        travaDoEmitir.withLock { emitirJa() }
    }

    /// Com a trava do emitir.
    private func emitirJa() {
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

    private static func ativo(_ id: String, rede: Chain) -> Asset? { ativoDoRegistro(id, rede: rede) }

    /// Build 28, A3: a moeda de um registro como a lista de ordens a mostra: a da lista, a do dono, a que a carteira tem, e
    /// por ultimo a que a lista de ordens mostrou nesta abertura (o token fora da lista, lido com a ordem). Nunca "?".
    static func ativoDoRegistro(_ id: String, rede: Chain) -> Asset? {
        if Asset.native(rede).id == id { return .native(rede) }
        return Ordens.resolver(id, listado: TokenRegistry.tokens.first { $0.id == id }, rede: rede) ?? Ordens.moedaVista(id, rede: rede)
    }

    /// Pedido do dono de 17/12/2026 (como no iOS, `RenewAllOrder.amount`): o valor e a moeda de uma linha de troca. Com a moeda
    /// resolvida, o valor e o simbolo; sem ela, o contrato curto (sem as casas, nenhum valor e dito); sem contrato, "um token
    /// fora da lista".
    static func quantiaDoRegistro(_ valor: BigUInt, _ ativo: Asset?, id: String, rede: Chain?) -> String {
        if ativo == nil, let rede, let contrato = contrato(de: id, rede: rede) { return Fmt.endereco(contrato, chain: rede) }
        return Ordens.quantia(valor, ativo)
    }

    /// So o simbolo (o "por" do titulo): o da moeda resolvida, o contrato curto, ou "um token fora da lista".
    static func simboloDoRegistro(_ ativo: Asset?, id: String, rede: Chain?) -> String {
        if let ativo { return ativo.symbol }
        if let rede, let contrato = contrato(de: id, rede: rede) { return Fmt.endereco(contrato, chain: rede) }
        return Textos.t("um token fora da lista")
    }

    /// O contrato de um id de token desta rede (`base:0x...`); nil na moeda da rede e no ativo emitido (codigo e emissor).
    static func contrato(de id: String, rede: Chain) -> String? {
        let prefixo = rede.id + ":"
        guard id.hasPrefix(prefixo) else { return nil }
        let resto = String(id.dropFirst(prefixo.count))
        guard !resto.isEmpty, resto != "native", !resto.contains(":") else { return nil }
        return resto
    }

    /// Pedido do dono de 17/12/2026 (como no iOS, `LimitRenewalCenter.rememberAssets`): as moedas fora da lista dos registros
    /// de troca desta carteira entram na lista dos tokens ja negociados (nome, simbolo, casas e logo), na MESMA gravacao do
    /// registro, para o cartao e a pergunta mostrarem a moeda depois que o token sai do saldo. So as que ainda nao estao la.
    static func lembrarMoedas(_ ativos: [Asset], dos registros: [LimitRenewal], carteira: UUID, em metadata: inout Metadata) {
        let ids = Set(registros.filter { $0.walletID == carteira }.flatMap { [$0.sellAssetID, $0.buyAssetID] })
        let conhecidas = Set((metadata.tradedAssets ?? []).map(\.id))
        var vistas = Set<String>()
        let novas = ativos.filter { $0.origin != nil && ids.contains($0.id) && !conhecidas.contains($0.id) && vistas.insert($0.id).inserted }
        guard !novas.isEmpty else { return }
        metadata.lembrarTrocados(novas, carteira: carteira)
    }

    private static var nenhuma: String { Textos.t("Nenhuma ordem pôde entrar no lote. As ordens continuam como estavam.") }
    /// Bug hunt 19: a retomada e o "Tentar de novo" nunca dizem "as ordens continuam como estavam" (as antigas ja sairam).
    private static var semAsNovas: String {
        Textos.t("Não foi possível abrir as ordens novas agora. As que faltam continuam no cartão da lista de ordens, para criar depois.")
    }
    private static var nadaEsperando: String { Textos.t("Nenhuma ordem nova está esperando agora. Confira a lista de ordens.") }
    private var falhaDoInicio: String {
        if case .retomar = inicio { return Self.semAsNovas }
        return Self.nenhuma
    }

    /// Os registros do lote pendentes desta carteira (por rede, as antigas), nas redes dadas (nil: todas).
    private func pendentesDoLote(redes: Set<String>? = nil) -> [String: [String]] {
        // Auditoria de 16/12/2026, P1: sem as que a retomada de uma ordem (a tela de editar ou renovar) esta cuidando agora.
        // api-kit 21/23: nem as que outra rodada do lote ainda segura (duas rodadas nunca conduzem o mesmo registro).
        RenewBatchDriver.adoptable(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteiraID,
                                   excluding: Troca.antigasEmCurso().union(Renovacoes.doLote(outroQue: id)))
            .filter { redes?.contains($0.key) ?? true }
    }

    private func comecar() async -> Tela {
        guard let carteira = carteiraValida() else { return .falhou(falhaDoInicio) }
        var adotadas: [String: [String]] = [:]
        switch inicio {
        case .novo(let livros):
            // FIX 9a: o aceite de uma leitura (ou o "Ler de novo") monta a rodada de novo, antes de qualquer envio.
            recomecar()
            // As linhas que a lista mostra como renovaveis (sem as que estao sendo canceladas), lidas da ultima leitura.
            let mostradas = Set(Ordens.shared.retrato().renovaveis.map { $0.ordem.lowercased() })
            // Auditoria 3 do Kit (17/12/2026), M-B: a rodada nunca comeca de uma lista pela metade (a CoW ou a 1inch que nao
            // entregou a lista inteira, a rede que nao respondeu): nada e montado, e a tela diz onde e por que.
            let incompletas = Ordens.shared.listasIncompletas(carteira: carteira)
            guard incompletas.isEmpty else {
                let linhas = incompletas.sorted { $0.key < $1.key }.map { rede, motivo in
                    (Chain.all.first { $0.id == rede }?.name ?? rede) + ": " + motivo
                }
                return .falhou((linhas + [Textos.t("Nada foi cancelado. As ordens continuam como estavam.")]).joined(separator: "\n"))
            }
            let todas = Ordens.renovaveis(Ordens.shared.abertas()).filter { mostradas.contains($0.lead.id.lowercased()) }
            var contas: [String: DerivedAccount] = [:]
            var parDaLinha: [String: RenewPairProbes.Pair] = [:]
            var motores: [RenewPairProbes.Pair: (any TradeEngine, Asset, Asset)] = [:]
            var paraLer: [(rowID: String, chain: Chain, buy: Asset, purchase: BigUInt?)] = []
            // FIX 9a: o token fora da lista entra com a moeda que a lista de ordens mostra (`ativoDoRegistro`, o mesmo resolvedor).
            let doLote = Self.moedasDe(todas.flatMap { linha in
                [Self.ativo(linha.lead.sellAssetID, rede: linha.lead.chain), Self.ativo(linha.lead.buyAssetID, rede: linha.lead.chain)].compactMap { $0 }
            })
            travaDoRetrato.withLock { moedas = doLote }
            if !doLote.isEmpty { emitir() }
            for linha in todas {
                let ordem = linha.lead
                guard let conta = carteira.account(ordem.chain) else { continue }
                contas[ordem.chain.id] = conta
                guard let venda = ordem.sell ?? Self.ativo(ordem.sellAssetID, rede: ordem.chain),
                      let compra = ordem.buy ?? Self.ativo(ordem.buyAssetID, rede: ordem.chain) else { continue }
                // A leitura do contrato do comprado (so o que a revisao de uma ordem so le), com a compra na moeda da rede pelo
                // preco firme, como na revisao de uma ordem so.
                if ordem.chain.family == .evm {
                    let compraNativa = ContractReading.nativeEquivalent(amount: ordem.remainingSell, sell: venda, chain: ordem.chain,
                                                                        sellPrice: Saldos.shared.precoFirme(venda),
                                                                        nativePrice: Saldos.shared.precoFirme(.native(ordem.chain)))
                    paraLer.append((linha.id, ordem.chain, compra, compraNativa))
                }
                // A CoW respondeu se negocia o par? So onde o planejador pergunta (como no iOS).
                guard livros != .oneInch || linha.orders.contains(where: { $0.venue == .oneInch }),
                      let motor = TradeEngines.engine(for: ordem.chain) else { continue }
                let par = RenewPairProbes.Pair(chainID: ordem.chain.id, sell: venda.id, buy: compra.id)
                parDaLinha[linha.id] = par
                motores[par] = (motor, venda, compra)
            }
            // M6: uma pergunta por par, ate 4 ao mesmo tempo, a calada de novo uma vez; sem resposta, a linha fica de fora (a
            // antiga nao e cancelada). FIX 9a: ao mesmo tempo, a leitura do contrato do comprado fora da lista, uma por token.
            let perguntar = motores
            let conhecidas = respostasDoPar
            async let respondidas = RenewPairProbes.ask(Array(parDaLinha.values), known: conhecidas) { par in
                guard let (motor, venda, compra) = perguntar[par] else { return nil }
                return await motor.limitOrderSupportIfAnswered(sell: venda, buy: compra)
            }
            let pedidos = RenewContractScans.requests(paraLer)
            let faltam = pedidos.filter { leituras[$0.id] == nil }
            async let lidas = RenewContractScans.scan(faltam)
            respostasDoPar = await respondidas
            for grupo in await lidas { leituras[grupo.id] = grupo }
            var suporte: [String: LimitOrderPairSupport] = [:]
            for (linha, par) in parDaLinha { if let resposta = respostasDoPar[par] { suporte[linha] = resposta } }
            // A linha so sai pelo que a revisao de uma ordem so recusaria (`RenewContractScans.block`).
            ordemDasLeituras = pedidos.map(\.id)
            var tiradas: [RenewContractScans.Block: [String]] = [:]
            for chave in ordemDasLeituras {
                guard let grupo = leituras[chave], let bloqueio = grupo.block(accepted: leiturasAceitas.contains(chave)) else { continue }
                tiradas[bloqueio, default: []] += grupo.rowIDs
            }
            bloqueadas = tiradas
            let fora = Set(tiradas.values.flatMap { $0 })
            let linhas = todas.filter { !fora.contains($0.id) }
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
            // FIX 9a: o token fora da lista entra quando resolve (o mesmo resolvedor da lista de ordens); o de outra rede, nao.
            let plano = RenewBatchPlanner.plan(rows: linhas, books: livros, walletID: carteira.id, cold: false, accounts: contas,
                                               pairSupport: suporte, renewing: renovando, pending: pendentes,
                                               assets: { id, rede in Self.ativoDoRegistro(id, rede: rede) })
            self.plano = plano
            redes = plano.networks.map(\.chain.id)
            for rede in plano.networks {
                extras[rede.chain.id] = rede.creates.filter { $0.replacesCoW == nil && $0.replacesOneInch == nil }
            }
            // Os registros do lote de uma rodada anterior (os do build 26, uma rede que nao terminou): entram na criacao desta.
            adotadas = pendentesDoLote()
            for rede in adotadas.keys where !redes.contains(rede) { redes.append(rede) }
            // Build 28, A5: as adotadas (de uma rodada anterior) nunca contam como "Canceladas" desta.
            adotadasDaRodada = Set(adotadas.values.flatMap { $0 }.map { $0.lowercased() })
            // A5: "Ficam como estao" nunca conta a linha cujo cancelamento ja saiu e ainda confirma.
            confirmando = Self.cancelamentosEmCurso(carteira.id)
            ficaram = plano.skipped.filter { !confirmando.contains($0.rowID.lowercased()) }.reduce(0) { $0 + Self.ordensDaLinha($1.rowID) }
                + fora.count
        case .retomar(let ids):
            let pedidas = Set(ids.map { $0.lowercased() })
            // Re-auditoria R4: a mesma exclusao de `pendentesDoLote` (a retomada de uma ordem, outra rodada do lote).
            let fora = Troca.antigasEmCurso().union(Renovacoes.doLote(outroQue: id))
            let registros = LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteira.id)
                .filter { pedidas.contains($0.replacement?.oldOrderID.lowercased() ?? "") && !fora.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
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
        guard !redes.isEmpty else {
            if case .retomar = inicio { return .falhou(Self.nadaEsperando) }
            // FIX 9a: tudo ficou de fora pela leitura do contrato: a revisao mostra as leituras (o aceite, o "Ler de novo"),
            // sem nada a cancelar.
            if !bloqueadas.isEmpty {
                var revisao = Cancelamento(redes: [], falharam: [], grupos: grupos(), cancelar: 0, novas: 0, ficam: ficaram, adotadas: 0, plano: "")
                revisao.contratos = contratosMostrados()
                return .cancelar(revisao)
            }
            return .falhou(Self.nenhuma)
        }
        if case .novo = inicio, let plano, let driver, !plano.networks.isEmpty {
            let preparo = await driver.prepareCancelAll(plano)
            cancelamento = preparo
            anotarSemBase(preparo)
            // A rede que nao montou: nada dela e cancelado nem criado nesta rodada (o motivo vai a revisao e ao resumo).
            for (rede, motivo) in preparo.failed {
                redesQueFalharam[rede] = motivo
                extras[rede] = []
            }
            if !preparo.preps.isEmpty {
                // A1: os termos da 1inch das novas lidos enquanto o dono le a revisao, no MESMO condutor ate a criacao.
                aquecer()
                return .cancelar(revisaoDoCancelamento(preparo))
            }
            // So redes sem nada a cancelar (so gemeas) ou que falharam: direto a criacao (das gemeas e das adotadas).
        }
        return await provar(adotadas)
    }

    /// FIX 9a: antes de montar a rodada de novo (o aceite de uma leitura, o "Ler de novo"): nada desta rodada saiu ainda. As
    /// trocas tomadas voltam (a montagem nova toma as dela).
    private func recomecar() {
        pararAquecimento()
        plano = nil
        redes = []
        extras = [:]
        ordensDaRede = [:]
        cancelamento = nil
        redesQueFalharam = [:]
        adotadasDaRodada = []
        confirmando = []
        ficaram = 0
        falhasDoEnvio = [:]
        bloqueadas = [:]
        semBase = []
        let soltas = travaDoRetrato.withLock { () -> [String] in
            defer { tomadas = []; minhas = [] }
            return Array(tomadas)
        }
        if !soltas.isEmpty { Renovacoes.soltarDoLote(soltas, dono: id) }
    }

    /// Auditoria 2, A1: le e guarda no condutor desta rodada os termos da taxa da 1inch das novas do plano (so leitura). A
    /// leitura anterior (outra montagem da rodada) para.
    private func aquecer() {
        guard let driver, let plano else { return }
        let tarefa = Task { _ = await driver.warmCreates(plano) }
        travaDoRetrato.withLock { () -> Task<Void, Never>? in defer { aquecimento = tarefa }; return aquecimento }?.cancel()
    }

    private func pararAquecimento() {
        travaDoRetrato.withLock { () -> Task<Void, Never>? in defer { aquecimento = nil }; return aquecimento }?.cancel()
    }

    /// L4: as linhas recusadas de cada rede (`prep.refused`), cada uma uma vez, contadas em "Ficam como estao".
    private func anotarSemBase(_ preparo: RenewCancelAllPrep?) {
        for prep in preparo?.preps ?? [] {
            let rede = prep.network.chain.id
            for (antiga, motivo) in prep.refused.sorted(by: { $0.key < $1.key }) {
                let chave = antiga.lowercased()
                guard !semBase.contains(where: { $0.antiga == chave }) else { continue }
                semBase.append((rede, chave, motivo))
                ficaram += 1
            }
        }
    }

    /// FIX 9a (como no iOS): o aceite do risco alto de um token (a caixa da leitura na revisao do cancelamento), ou o "Ler de
    /// novo" da leitura que nao veio: a rodada e montada de novo, com as linhas dele dentro (ou fora). So na revisao do
    /// cancelamento desta rodada nova, antes de qualquer envio.
    private func mudarLeitura(_ chave: String, aceita: Bool?, lerDeNovo: Bool) async -> Tela {
        let agora = travaDoRetrato.withLock { tela }
        guard case .novo = inicio, !cancelouAlgo, reenvio == nil, case .cancelar = agora, ordemDasLeituras.contains(chave) else { return agora }
        if let aceita { if aceita { leiturasAceitas.insert(chave) } else { leiturasAceitas.remove(chave) } }
        if lerDeNovo { leituras[chave] = nil }
        return await comecar()
    }

    /// As leituras desta rodada, para a revisao do cancelamento (o cartao de cada token, como na revisao de uma ordem so).
    private func contratosMostrados() -> [ContratoDoLote] {
        ordemDasLeituras.compactMap { chave -> ContratoDoLote? in
            guard let grupo = leituras[chave] else { return nil }
            let cartao = grupo.card ?? ContractReading.failedCard(worst: nil, listed: false)
            let n = grupo.rowIDs.count
            let linhas = n == 1 ? Textos.t("1 linha") : preencher(Textos.t("%lld linhas"), "\(n)")
            return ContratoDoLote(id: chave, titulo: [grupo.asset.symbol, grupo.chain.name, linhas].joined(separator: " · "),
                                  cartao: cartao, aceito: leiturasAceitas.contains(chave), ilegivel: grupo.card == nil)
        }
    }

    /// FIX 9a: o motivo de quem a leitura do contrato tirou (os textos do cartao da revisao de uma ordem so).
    static func motivo(_ bloqueio: RenewContractScans.Block) -> String {
        switch bloqueio {
        case .refused: return Textos.t("No teste da carteira, a venda deste token foi barrada. A troca não compra token que não se consegue vender.")
        case .notAccepted: return Textos.t("Risco alto na leitura do contrato. Marque o aceite na leitura, acima, para incluir estas ordens.")
        case .unreadable: return Textos.t("Não deu para ler o contrato agora. Toque em Ler de novo na leitura, acima. A ordem não foi cancelada.")
        }
    }

    /// "Cancelando: 37 de 100" (FIX 9c).
    private static func contador(_ verbo: String, _ feitas: Int, de total: Int) -> String {
        preencher(Textos.t("%@: %lld de %lld"), verbo, "\(feitas)", "\(total)")
    }

    // MARK: Cancelar

    private static func token(_ ids: [UUID]) -> String { ids.map(\.uuidString).sorted().joined(separator: ",") }

    private func confirmarCancelamento(_ credencial: Credencial, digitada: SecureBytes?, folga: Int?, mostrado: String) async -> (Tela, Error?) {
        if reenvio != nil { return await confirmarReenvio(credencial, digitada: digitada, folga: folga, mostrado: mostrado) }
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
        anotarSemBase(fresco)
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
        // Re-auditoria R5: como no reenvio e na criacao, a tela aberta, destravado e a mesma epoca antes do envio.
        guard podeSeguir() else {
            soltar()
            return (.resumo(resumo()), nil)
        }
        confirmacao.entregar(credencial, digitada: digitada, folga: folga, planos: Set(fresco.preps.map(\.combined.id)))
        // FIX 9c: uma conta so, de todas as redes ("Cancelando: 37 de 100"), em linhas da lista.
        travaDoRetrato.withLock {
            emEnvio = true
            linhasACancelar = Dictionary(fresco.preps.map { prep in
                (prep.network.chain.id, prep.network.records.isEmpty ? prep.cowCount + prep.oneInchCount : prep.network.records.count)
            }, uniquingKeysWith: +)
            redesCanceladas = []
            cabecalho = Self.contador(Textos.t("Cancelando"), 0, de: linhasACancelar.values.reduce(0, +))
        }
        mostrar(.andamento(andamento(nil)))
        let resultado = await driver.executeCancelAll(fresco)
        travaDoRetrato.withLock { emEnvio = false; cabecalho = nil }
        let erro = confirmacao.encerrar()
        switch resultado {
        case .expired:
            // Nada foi assinado: monta de novo e mostra a revisao nova.
            let (novo, _) = await driver.refreshCancelAll(fresco, plan: plano)
            anotarSemBase(novo)
            cancelamento = novo
            travaDoRetrato.withLock { nota = Textos.t("Os dados da rede venceram. Confira de novo.") }
            return (.cancelar(revisaoDoCancelamento(novo)), nil)
        case .notSigned(let texto):
            // Nada saiu e nada foi gravado: a mesma revisao. O erro da credencial (PIN errado, biometria cancelada, passphrase)
            // volta a tela, que pede de novo.
            travaDoRetrato.withLock { nota = erro == nil ? texto : nil }
            return (.cancelar(revisaoDoCancelamento(fresco)), erro)
        case .done(let porRede):
            // Build 28, A5: nada saiu em rede nenhuma: a revisao do cancelamento de novo, montada agora, com o motivo de cada
            // rede no alto e "Tentar de novo". Nunca a revisao das novas so com as adotadas.
            let saiuAlguma = porRede.values.contains { if case .sent = $0 { return true } else { return false } }
            if !saiuAlguma {
                var motivos: [RedeQueFalhou] = []
                for prep in fresco.preps {
                    let rede = prep.network.chain.id
                    let motivo: String
                    switch porRede[rede] {
                    case .notSaved(let texto)?: motivo = texto
                    case .notSigned(let texto)?: motivo = texto ?? Textos.t("O cancelamento não saiu. A ordem continua aberta.")
                    default: motivo = travaDoRetrato.withLock { recusasDaAssinatura[rede] } ?? Textos.t("Os dados da rede venceram. Nada desta rede foi cancelado.")
                    }
                    motivos.append(RedeQueFalhou(id: rede, nome: prep.network.chain.name, motivo: motivo))
                }
                let (novo, _) = await driver.refreshCancelAll(fresco, plan: plano)
                anotarSemBase(novo)
                cancelamento = novo
                var revisao = revisaoDoCancelamento(novo)
                revisao.naoSaiu = motivos
                return (.cancelar(revisao), nil)
            }
            cancelamento = nil
            // FIX 9a: algo saiu; a leitura do contrato nao monta mais esta rodada de novo.
            cancelouAlgo = true
            var avisos: [String] = []
            for prep in fresco.preps {
                let rede = prep.network.chain.id
                switch porRede[rede] {
                case .sent(let relatorio)?:
                    for (antiga, motivo) in relatorio.dropped { sairam[antiga.lowercased()] = motivo }
                    // F6: nada conta como cancelado aqui; so a prova (`provar`) conta. A CoW que nao saiu ou ficou sem resposta
                    // vai a segunda confirmacao so da CoW, dentro do mesmo fluxo.
                    let semCoW = (relatorio.cowNotSent + relatorio.cowUncertain).map { $0.lowercased() }
                    if !semCoW.isEmpty { cowPendente[rede, default: []].append(contentsOf: semCoW) }
                    // Bug hunt 9: a ordem da CoW cujo cancelamento nao saiu (ou ficou sem resposta) volta a lista na hora, e nao
                    // so depois dos 10 minutos da marca de cancelando gravada antes do envio.
                    for uid in relatorio.cowNotSent + relatorio.cowUncertain { Ordens.shared.desmarcarCancelando(uid) }
                    for (_, hash) in relatorio.converted { tomar([hash]) }
                    if !relatorio.converted.isEmpty { avisos.append(RenewBatchDriver.keptCoW) }
                    // Pentest de 15/12/2026, N4: a retirada que nao gravou: a conferencia das trocas tenta de novo.
                    if !relatorio.dropPending.isEmpty { Renovacoes.repetirRetiradas(relatorio.dropPending) }
                    // N3: o app travou depois da assinatura; o resto nao saiu (a retomada confere).
                    if relatorio.locked { avisos.append(Self.notaDaTrava) }
                case .notSaved(let texto)?:
                    // api-kit 23, L4: o motivo tambem na nota.
                    redesQueFalharam[rede] = texto
                    avisos.append(texto)
                case .notSigned(let texto)?: redesQueFalharam[rede] = texto ?? Textos.t("O cancelamento não saiu. A ordem continua aberta.")
                case .expired?, nil:
                    redesQueFalharam[rede] = travaDoRetrato.withLock { recusasDaAssinatura[rede] }
                        ?? Textos.t("Os dados da rede venceram. Nada desta rede foi cancelado.")
                }
                // A5: a rede que nao cancelou fica dita no alto da revisao das novas.
                if let motivo = redesQueFalharam[rede], porRede[rede].map({ if case .sent = $0 { return false } else { return true } }) ?? true {
                    falhasDoEnvio[rede] = motivo
                }
            }
            // As gemeas sem antiga da rede que nao cancelou nao saem nesta rodada (nada dela e criado).
            for rede in redesQueFalharam.keys { extras[rede] = [] }
            let olds = pendentesDoLote(redes: Set(redes))
            tomar(olds.values.flatMap { $0 })
            // N1: o app foi para o fundo durante o envio: as trocas desta rodada armam o aviso agora.
            if Sessao.shared.noFundo { armarAviso() }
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
            aProvar = contas.values.reduce(0, +)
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
                if self.travaDoRetrato.withLock({ self.parar }) { return false }
                // api-kit 23, L3: a CoW ainda aberta, sem o reenvio desta rodada: a espera para UMA vez, e a tela oferece
                // confirmar o cancelamento na CoW ou "Criar as prontas agora".
                // Bug hunt 10: so a que a CoW ainda mostra aberta 20 s depois do envio do cancelamento dela (a API atrasa).
                if !self.reenvioFeito, !self.paradaPelaCoW, Self.abertaPassadaAFolga(passada.cowStillOpen) {
                    self.paradaPelaCoW = true
                    return false
                }
                return true
            }
        }
        absorver(relatorio)
        // A tela fechou no meio ("Fechar e avisar depois"): nada mais aqui; os registros ficam para a retomada.
        if travaDoRetrato.withLock({ parar }) { return .resumo(resumo()) }
        esperando = relatorio.waiting.filter { !$0.value.isEmpty }
        var prontas = relatorio.ready
        for (rede, ids) in comAntiga where relatorio.ready[rede] == nil && relatorio.waiting[rede] == nil {
            // Rede sem passada (nao deveria): tudo dela espera.
            esperando[rede] = ids
        }
        // As que a prova liberou antes da confirmacao so da CoW seguem junto.
        for (rede, ids) in prontasGuardadas { prontas[rede, default: []].append(contentsOf: ids) }
        prontasGuardadas = [:]
        prontas = prontas.filter { !$0.value.isEmpty }
        var gemeas = gemeasGuardadas
        gemeasGuardadas = [:]
        for (rede, lista) in extras where !lista.isEmpty { gemeas[rede, default: []].append(contentsOf: lista) }
        extras = [:]
        // F6: o cancelamento da CoW que nao saiu (ou ficou sem resposta, ou a CoW ainda mostra aberta) e terminado aqui, numa
        // confirmacao so da CoW, antes das novas. Uma vez por rodada; "Agora nao" segue para as novas, e os registros ficam.
        if !reenvioFeito, let tela = await oferecerReenvio(prontas: prontas, gemeas: gemeas) { return tela }
        return await prepararCriacao(prontas: prontas, extras: gemeas)
    }

    /// O que uma passada da prova disse: as provadas contam como canceladas, as que sairam com o aviso, a CoW ainda aberta.
    private func absorver(_ relatorio: RenewProofsReport) {
        // F6: cancelada e so a que a prova liberou (as contas em ordens, lidas enquanto o registro existe).
        // Re-auditoria R2: o "Tentar de novo" prova as mesmas de novo; cada antiga conta uma vez.
        for (rede, ids) in relatorio.ready where !ids.isEmpty {
            provadas[rede, default: []].formUnion(ids.map { $0.lowercased() })
            canceladas[rede] = provadas[rede]?.subtracting(adotadasDaRodada).count ?? 0
        }
        for (antiga, aviso) in relatorio.gone { sairam[antiga.lowercased()] = aviso }
        for (_, hash) in relatorio.converted { tomar([hash]) }
        if !relatorio.converted.isEmpty { travaDoRetrato.withLock { nota = RenewBatchDriver.keptCoW } }
        if !relatorio.dropPending.isEmpty { Renovacoes.repetirRetiradas(relatorio.dropPending) }
        for (rede, uids) in relatorio.cowStillOpen where !uids.isEmpty {
            cowPendente[rede, default: []].append(contentsOf: uids.map { $0.lowercased() })
        }
    }

    /// Bug hunt 10: alguma destas UIDs da CoW esta aberta ha pelo menos 20 s do envio do cancelamento dela (ou nunca saiu).
    private static func abertaPassadaAFolga(_ abertas: [String: [String]]) -> Bool {
        let uids = Set(abertas.values.flatMap { $0 }.map { $0.lowercased() })
        guard !uids.isEmpty else { return false }
        let agora = Date()
        return (Sessao.shared.metadata.limitRenewals ?? []).contains { registro in
            guard let troca = registro.replacement, uids.contains(troca.oldOrderID.lowercased()) else { return false }
            guard let enviada = troca.cowCancelSentAt else { return true }
            return agora.timeIntervalSince(enviada) >= 20
        }
    }

    // MARK: A segunda confirmacao so da CoW (F6)

    /// Monta a mensagem de cancelamento da CoW de cada rede com UIDs pendentes (`prepareCoWCancel`: o par so com a 1inch dele
    /// confirmada). Nada a montar: nil, e o fluxo segue.
    private func oferecerReenvio(prontas: [String: [String]], gemeas: [String: [RenewCreate]]) async -> Tela? {
        guard let driver else { return nil }
        let pedidos = cowPendente.mapValues { Array(Set($0)).sorted() }.filter { !$0.value.isEmpty }
        guard !pedidos.isEmpty else { return nil }
        var preps: [RenewCancelPrep] = []
        var avisos: [String] = []
        var pedidosReenviados: [String: [String]] = [:]
        for (rede, uids) in pedidos.sorted(by: { $0.key < $1.key }) {
            do {
                if let prep = try await driver.prepareCoWCancel(chainID: rede, uids: uids) {
                    preps.append(prep)
                    avisos += prep.refused.values
                    // api-kit 23, L2: so as que saem de novo contam como reenviadas; as recusadas do par seguem pendentes.
                    let recusadas = Set(prep.refused.keys.map { $0.lowercased() })
                    pedidosReenviados[rede] = uids.filter { !recusadas.contains($0.lowercased()) }
                }
            } catch {
                avisos.append(preencher("%@: %@", Chain.all.first { $0.id == rede }?.name ?? rede, Self.texto(error)))
            }
        }
        if !avisos.isEmpty { travaDoRetrato.withLock { nota = Array(Set(avisos)).sorted().joined(separator: " ") } }
        guard !preps.isEmpty else { return nil }
        reenvio = RenewCancelAllPrep(resending: preps, preparedAt: Date())
        uidsDoReenvio = pedidosReenviados
        prontasGuardadas = prontas
        gemeasGuardadas = gemeas
        return .cancelar(revisaoDoReenvio())
    }

    private func revisaoDoReenvio() -> Cancelamento {
        let preps = reenvio?.preps ?? []
        // Bug hunt 11: as linhas das ordens que a confirmacao so da CoW cancela, dos registros das UIDs dela.
        let registros = (Sessao.shared.metadata.limitRenewals ?? []).filter { $0.walletID == carteiraID }
        let redes = preps.map { prep -> RedeDoCancelamento in
            let uids = Set((uidsDoReenvio[prep.network.chain.id] ?? []).map { $0.lowercased() })
            let linhas = registros.filter { uids.contains($0.replacement?.oldOrderID.lowercased() ?? "") }.map { linha($0, nota: nil) }
            return RedeDoCancelamento(id: prep.network.chain.id, nome: prep.network.chain.name, cancelar: prep.cowCount, cancelarCoW: prep.cowCount,
                                      cancelarUmInch: 0, taxaUmInch: nil, novas: 0, naoMudam: 0, linhas: linhas)
        }
        return Cancelamento(redes: redes, falharam: [], grupos: [], cancelar: redes.reduce(0) { $0 + $1.cancelar }, novas: 0, ficam: 0,
                            adotadas: 0, plano: Self.token(preps.map(\.combined.id)), reenvio: true)
    }

    /// "Agora nao" na confirmacao so da CoW: segue para as novas que a prova ja liberou; os registros pendentes ficam.
    private func pularReenvio() async -> Tela {
        reenvio = nil
        reenvioFeito = true
        cowPendente = [:]
        let prontas = prontasGuardadas, gemeas = gemeasGuardadas
        prontasGuardadas = [:]
        gemeasGuardadas = [:]
        return await prepararCriacao(prontas: prontas, extras: gemeas)
    }

    private func confirmarReenvio(_ credencial: Credencial, digitada: SecureBytes?, folga: Int?, mostrado: String) async -> (Tela, Error?) {
        func soltar() {
            credencial.zerar()
            digitada?.wipe()
        }
        guard let mostrada = reenvio, let driver else {
            soltar()
            return (.resumo(resumo()), nil)
        }
        guard Self.token(mostrada.preps.map(\.combined.id)) == mostrado else {
            soltar()
            return (.cancelar(revisaoDoReenvio()), nil)
        }
        // A remontagem no toque (passou de 15 s): outra conta de UIDs por rede, a revisao volta, sem assinar.
        var fresca = mostrada
        if mostrada.preps.contains(where: { Date().timeIntervalSince($0.combined.createdAt) > RenewBatchDriver.refreshAfter }) {
            var novas: [RenewCancelPrep] = []
            for prep in mostrada.preps {
                if let nova = try? await driver.prepareCoWCancel(chainID: prep.network.chain.id, uids: uidsDoReenvio[prep.network.chain.id] ?? []) {
                    novas.append(nova)
                }
            }
            fresca = RenewCancelAllPrep(resending: novas, preparedAt: Date())
            let antes = Dictionary(uniqueKeysWithValues: mostrada.preps.map { ($0.network.chain.id, $0.cowCount) })
            let depois = Dictionary(uniqueKeysWithValues: novas.map { ($0.network.chain.id, $0.cowCount) })
            guard antes == depois else {
                soltar()
                reenvio = novas.isEmpty ? nil : fresca
                travaDoRetrato.withLock { nota = Textos.t("Algo mudou desde a revisão. Confira de novo antes de confirmar.") }
                if novas.isEmpty { return (await pularReenvio(), nil) }
                return (.cancelar(revisaoDoReenvio()), nil)
            }
            reenvio = fresca
        }
        travaDoRetrato.withLock {
            faseDoAndamento = "cancelando"
            for prep in fresca.preps { etapaDaRede[prep.network.chain.id] = ("trabalhando", Textos.t("Esperando a sua confirmação")) }
        }
        mostrar(.andamento(andamento(nil)))
        guard podeSeguir() else {
            soltar()
            return (.resumo(resumo()), nil)
        }
        confirmacao.entregar(credencial, digitada: digitada, folga: folga, planos: Set(fresca.preps.map(\.combined.id)))
        travaDoRetrato.withLock { emEnvio = true }
        let resultado = await driver.executeCancelAll(fresca)
        travaDoRetrato.withLock { emEnvio = false }
        let erro = confirmacao.encerrar()
        switch resultado {
        case .expired:
            travaDoRetrato.withLock { nota = Textos.t("Os dados da rede venceram. Confira de novo.") }
            reenvio = nil
            cowPendente = uidsDoReenvio
            guard let tela = await oferecerReenvio(prontas: prontasGuardadas, gemeas: gemeasGuardadas) else { return (await pularReenvio(), nil) }
            return (tela, nil)
        case .notSigned(let texto):
            travaDoRetrato.withLock { nota = erro == nil ? texto : nil }
            return (.cancelar(revisaoDoReenvio()), erro)
        case .done(let porRede):
            reenvio = nil
            reenvioFeito = true
            cowPendente = [:]
            var avisos: [String] = []
            for prep in fresca.preps {
                let rede = prep.network.chain.id
                switch porRede[rede] {
                case .sent(let relatorio)?:
                    for (antiga, motivo) in relatorio.dropped { sairam[antiga.lowercased()] = motivo }
                    for (_, hash) in relatorio.converted { tomar([hash]) }
                    if !relatorio.converted.isEmpty { avisos.append(RenewBatchDriver.keptCoW) }
                    if !relatorio.dropPending.isEmpty { Renovacoes.repetirRetiradas(relatorio.dropPending) }
                    if relatorio.locked { avisos.append(Self.notaDaTrava) }
                case .notSaved(let texto)?: avisos.append(texto)
                case .notSigned(let texto)?: avisos.append(texto ?? Textos.t("O cancelamento não saiu. A ordem continua aberta."))
                case .expired?, nil:
                    avisos.append(travaDoRetrato.withLock { recusasDaAssinatura[rede] } ?? Textos.t("Os dados da rede venceram. Confira de novo."))
                }
            }
            // A prova de novo, so das que ainda esperavam (as liberadas antes seguem guardadas).
            let olds = esperando
            esperando = [:]
            let tela = await provar(olds)
            if !avisos.isEmpty { travaDoRetrato.withLock { nota = Array(Set(avisos)).sorted().joined(separator: " ") } }
            return (tela, nil)
        }
    }

    // MARK: Criar

    /// O degrau de preco das que vao ser criadas (M3, o mesmo da retomada de uma ordem): abaixo de metade, fica de fora; abaixo de
    /// 98%, ou sem preco para comparar, a marca explicita, pelo id da linha. Auditoria de 17/12/2026, L1 (como no iOS): sem a
    /// conferencia (uma das moedas sem resolver), como sem preco; e a antiga cancelada ha mais de 24 h pede a marca propria.
    private struct Precos {
        var liberadas: [String: [String]] = [:]
        var gemeas: [String: [RenewCreate]] = [:]
        var deFora: [LinhaDeOrdem] = []
        var aceites = Set<String>()
        var semPreco = Set<String>()
        var antigas: [String: Int] = [:]
    }

    private func conferirPrecos(prontas: [String: [String]], gemeas: [String: [RenewCreate]]) -> Precos {
        var saida = Precos()
        let registros = (Sessao.shared.metadata.limitRenewals ?? []).filter { $0.walletID == carteiraID }
        let agora = Date()
        for (rede, antigas) in prontas {
            for antiga in antigas {
                guard let registro = registros.first(where: { $0.replacement?.oldOrderID.lowercased() == antiga.lowercased() }) else { continue }
                let conferencia = Renovacoes.conferenciaDaTroca(registro)
                if let conferencia, conferencia.0.blocks {
                    saida.deFora.append(linha(registro, nota: conferencia.1, cautela: true))
                    continue
                }
                let linhaID = Self.linhaDoRegistro(registro).lowercased()
                let estado = conferencia?.0 ?? .unknown
                if estado.needsConsent { saida.aceites.insert(linhaID) }
                // M9: sem preco de mercado nao e "abaixo do preco": o rotulo e a marca dizem o que e.
                if estado == .unknown { saida.semPreco.insert(linhaID) }
                // L1: a pronta nao vence mais em 24 h: cancelada ha mais que isso, a idade vai na marca propria.
                if let gravada = registro.replacement?.savedAt, agora.timeIntervalSince(gravada) > 86_400 {
                    saida.antigas[linhaID] = max(1, Int(agora.timeIntervalSince(gravada) / 86_400))
                }
                saida.liberadas[rede, default: []].append(antiga)
            }
        }
        // Pentest de 15/12/2026, A4 (como no iOS): as gemeas sem antiga passam pelo mesmo degrau de preco, pelo id da linha.
        for (rede, lista) in gemeas {
            for nova in lista {
                let conferencia = Self.conferencia(nova)
                if conferencia.0.blocks {
                    saida.deFora.append(linha(nova, nota: conferencia.1, cautela: true))
                    continue
                }
                if conferencia.0.needsConsent { saida.aceites.insert(nova.rowID.lowercased()) }
                if conferencia.0 == .unknown { saida.semPreco.insert(nova.rowID.lowercased()) }
                saida.gemeas[rede, default: []].append(nova)
            }
        }
        return saida
    }

    private func prepararCriacao(prontas: [String: [String]], extras gemeas: [String: [RenewCreate]]) async -> Tela {
        guard let driver else { return .resumo(resumo()) }
        let precos = conferirPrecos(prontas: prontas, gemeas: gemeas)
        let montadas: Montadas
        switch await esperarMontagem(await driver.prepareCreatesAll(ready: precos.liberadas, extras: precos.gemeas)) {
        case .montadas(let prontasAgora): montadas = prontasAgora
        case .fechou: return .resumo(resumo())
        case .parada: return .andamento(andamento(nil))
        }
        // M1: o resto de cada rede alem do bloco fica guardado; a remontagem do toque nao o conhece. M5 do Kit: as adiadas pelo
        // tempo da montagem tambem vem aqui (`remaining`), e nunca contam como criadas nem como falhas.
        resto = [:]
        for (rede, resultado) in montadas {
            guard case .success(let preparo) = resultado, preparo.combined != nil,
                  !preparo.remaining.isEmpty || !preparo.remainingExtras.isEmpty else { continue }
            resto[rede] = (preparo.remaining, preparo.remainingExtras)
        }
        semPrecoPendentes = precos.semPreco
        antigasPendentes = precos.antigas
        return mostrarCriacao(montadas, deFora: precos.deFora, aceites: precos.aceites)
    }

    typealias Montadas = [String: Result<RenewCreatePrep, RenewRefusalText>]

    /// O fim da espera da montagem: as montagens (com bloco, ou sem nada esperando), a tela que fechou (ou travou) no meio, ou a
    /// espera parada no teto (a tela fica no andamento, calma, com "Conferir de novo").
    enum FimDaEspera { case montadas(Montadas), fechou, parada }

    /// Auditoria 4 do Kit (17/12/2026), item 6: o teto de toda a espera da montagem, contado da primeira pausa (uma vez so:
    /// o bloco formado, ou o "Conferir de novo", recomeca a conta).
    static let tetoDaEspera: TimeInterval = 600

    /// Auditoria 2 do Kit (17/12/2026), A2 e item 6, e auditoria 4, item 6: a montagem em que NENHUMA rede formou bloco e
    /// alguma deixou linhas para depois (`remaining` / `remainingExtras`): pela 1inch limitando (`waitReason`), ou adiadas sem
    /// motivo (o tempo da montagem). Essas linhas nao sao recusa nem "nao criadas": o andamento diz o motivo (quando ha), e a
    /// montagem delas e refeita sozinha depois de uma pausa (15 s com a 1inch limitando, 3 s sem motivo), ate formar um bloco
    /// (a revisao), a tela fechar (`fechou`: os registros ficam para a retomada, contados como esperando) ou o teto de 10
    /// minutos (`parada`: as linhas ficam guardadas, e o "Conferir de novo" monta de novo). Com um bloco formado em outra
    /// rede, nada espera aqui: a rede sem bloco segue na fila, para depois do envio.
    private func esperarMontagem(_ montadas: Montadas) async -> FimDaEspera {
        guard let driver else { return .montadas(montadas) }
        var atuais = montadas
        var feitas: Montadas = [:]
        while true {
            let comBloco = atuais.values.contains { if case .success(let preparo) = $0 { return preparo.combined != nil } else { return false } }
            var adiadas: [String: RenewCreatePrep] = [:]
            for (rede, resultado) in atuais {
                guard case .success(let preparo) = resultado, preparo.combined == nil,
                      !preparo.remaining.isEmpty || !preparo.remainingExtras.isEmpty else { continue }
                adiadas[rede] = preparo
            }
            guard !comBloco, !adiadas.isEmpty else { break }
            // O resto destas montagens (recusas, as que voltam a espera da prova) conta agora; a montagem seguinte so leva as
            // adiadas.
            for (rede, preparo) in adiadas {
                for recusa in preparo.excluded + preparo.plans.refused { falhas.append(linha(recusa.create, nota: recusa.reason, cautela: true)) }
                juntarAEspera(preparo.waiting, rede: rede)
            }
            for (rede, resultado) in atuais where adiadas[rede] == nil { feitas[rede] = resultado }
            let texto = adiadas.values.compactMap { $0.waitReason?.text }.first
            let agora = Date()
            let inicio = inicioDaEspera ?? agora
            inicioDaEspera = inicio
            if agora.timeIntervalSince(inicio) >= Self.tetoDaEspera {
                // O teto: as adiadas ficam guardadas (os registros tambem), e o que as outras redes disseram conta agora.
                for (rede, preparo) in adiadas {
                    let antes = paradas[rede]
                    paradas[rede] = ((antes?.antigas ?? []) + preparo.remaining, (antes?.extras ?? []) + preparo.remainingExtras)
                }
                for (rede, resultado) in feitas {
                    switch resultado {
                    case .success(let preparo):
                        for recusa in preparo.excluded + preparo.plans.refused { falhas.append(linha(recusa.create, nota: recusa.reason, cautela: true)) }
                        juntarAEspera(preparo.waiting, rede: rede)
                    case .failure(let texto):
                        redesQueFalharam[rede] = texto.text
                    }
                }
                travaDoRetrato.withLock {
                    faseDoAndamento = "parada"
                    esperaDaMontagem = texto ?? Textos.t("Não foi possível montar agora. Tente de novo.")
                }
                return .parada
            }
            travaDoRetrato.withLock {
                faseDoAndamento = "esperando"
                esperaDaMontagem = texto
            }
            mostrar(.andamento(andamento(nil)))
            for _ in 0..<(texto == nil ? 3 : 15) where !travaDoRetrato.withLock({ parar }) && podeSeguir() { try? await Task.sleep(for: .seconds(1)) }
            guard !travaDoRetrato.withLock({ parar }), podeSeguir() else {
                travaDoRetrato.withLock { esperaDaMontagem = nil }
                inicioDaEspera = nil
                // As antigas ficam com o registro, como as que esperam a prova (nunca "nao criadas"); a sem antiga nao tem
                // registro e vai ao resumo com o motivo.
                for (rede, preparo) in adiadas {
                    juntarAEspera(preparo.remaining, rede: rede)
                    for item in preparo.remainingExtras {
                        falhas.append(linha(item, nota: RenewBatchDriver.extraNotice(item, uncertain: false)
                            ?? Textos.t("O envio parou antes desta ordem. A retomada confere antes de enviar."), cautela: true))
                    }
                }
                return .fechou
            }
            atuais = await driver.prepareCreatesAll(ready: adiadas.mapValues(\.remaining).filter { !$0.value.isEmpty },
                                                    extras: adiadas.mapValues(\.remainingExtras).filter { !$0.value.isEmpty })
        }
        travaDoRetrato.withLock { esperaDaMontagem = nil }
        inicioDaEspera = nil
        return .montadas(feitas.merging(atuais) { _, nova in nova })
    }

    /// Auditoria 4, item 6: o "Conferir de novo" da espera parada no teto: as linhas guardadas montam de novo (o preco de agora
    /// e conferido de novo), com a conta do teto recomecada.
    private func conferirDeNovo() async -> Tela {
        let agora = travaDoRetrato.withLock { tela }
        guard case .andamento = agora, travaDoRetrato.withLock({ faseDoAndamento == "parada" }), !paradas.isEmpty,
              carteiraValida() != nil else { return agora }
        let sobra = paradas
        paradas = [:]
        inicioDaEspera = nil
        return await prepararCriacao(prontas: sobra.mapValues(\.antigas).filter { !$0.value.isEmpty },
                                     extras: sobra.mapValues(\.extras).filter { !$0.value.isEmpty })
    }

    /// As montagens de cada rede viram a revisao (as que tem plano) e o resumo (as recusas, as redes que falharam).
    private func mostrarCriacao(_ montadas: [String: Result<RenewCreatePrep, RenewRefusalText>], deFora: [LinhaDeOrdem],
                                aceites: Set<String>) -> Tela {
        criacoes = [:]
        for (rede, resultado) in montadas {
            switch resultado {
            case .success(let preparo):
                for recusa in preparo.excluded + preparo.plans.refused {
                    falhas.append(linha(recusa.create, nota: recusa.reason, cautela: true))
                }
                // K8 (bug hunt H7 do Kit, 17/12/2026): a que a montagem nao leu provada AGORA nao e recusa: volta a espera das
                // provas (o andamento), e entra numa revisao nova quando a rede confirmar.
                juntarAEspera(preparo.waiting, rede: rede)
                if preparo.combined != nil {
                    // Re-auditoria de 16/12/2026, N4, e auditoria F5: o bloco so conta como mostrado quando a tela avisa que
                    // mostrou esta revisao ("ordens.renovarTodas.mostrou", `marcarMostrada`). Sem a marca, o toque mostra de
                    // novo (`changedSinceShown` e verdadeiro sem `shown`).
                    criacoes[rede] = preparo
                } else {
                    // A rede sem bloco agora: o resto dela (da montagem, ou o guardado) segue na fila, somado.
                    let guardado = resto.removeValue(forKey: rede)
                    let antigas = (fila[rede]?.antigas ?? []) + preparo.remaining + (guardado?.antigas ?? [])
                    let extras = (fila[rede]?.extras ?? []) + preparo.remainingExtras + (guardado?.extras ?? [])
                    if !antigas.isEmpty || !extras.isEmpty { fila[rede] = (antigas, extras) }
                }
            case .failure(let texto):
                // A rede que nao montou (o saldo das taxas): os registros ficam, para a retomada; nada dela sai nesta rodada,
                // nem o resto (o resumo mostra cada antiga como nao criada).
                redesQueFalharam[rede] = texto.text
                perderResto(rede)
            }
        }
        excluidasPendentes = deFora
        aceitesPendentes = aceites
        travaDoRetrato.withLock { vezDaRevisao += 1 }
        mostradas = []
        guard !criacoes.isEmpty else {
            // Nada a revisar: o resto guardado nao segue (as gemeas sem antiga ao resumo, com o motivo).
            for rede in Array(resto.keys) { perderResto(rede) }
            falhas += deFora
            excluidasPendentes = []
            return .resumo(resumo())
        }
        return .criar(revisaoDasNovas())
    }

    /// K8: as antigas que ainda esperam a prova, somadas as que ja esperavam (cada uma uma vez).
    private func juntarAEspera(_ antigas: [String], rede: String) {
        let conhecidas = Set((esperando[rede] ?? []).map { $0.lowercased() })
        let novas = antigas.filter { !conhecidas.contains($0.lowercased()) }
        if !novas.isEmpty { esperando[rede, default: []] += novas }
    }

    /// Re-auditoria R7: o resto guardado de uma rede que nao segue nesta rodada: as gemeas sem antiga vao ao resumo com o
    /// motivo (sem registro, nada as traria de volta); as antigas o resumo ja mostra pelo registro pendente.
    private func perderResto(_ rede: String) {
        guard let sobra = resto.removeValue(forKey: rede) else { return }
        for item in sobra.extras {
            falhas.append(linha(item, nota: RenewBatchDriver.extraNotice(item, uncertain: false)
                ?? Textos.t("O envio parou antes desta ordem. A retomada confere antes de enviar."), cautela: true))
        }
    }

    /// F5: a tela mostrou a revisao das novas desta vez (o plano e a vez que ela recebeu): so agora o bloco de cada rede guarda
    /// o que foi visto (`markShown`). Outra revisao no meio, ou um passo em curso: nada e marcado.
    private func marcarMostrada(plano mostrado: String, vez: Int) -> Bool {
        guard travaDoPasso.try() else { return false }
        defer { travaDoPasso.unlock() }
        // Re-auditoria N5: o travar que fechou o lote durante esta marca solta as trocas aqui (com a trava do passo).
        defer { soltarSeFechou() }
        guard case .criar = travaDoRetrato.withLock({ tela }), travaDoRetrato.withLock({ vezDaRevisao }) == vez,
              !criacoes.isEmpty, revisaoDasNovas().plano == mostrado else { return false }
        // Item 8 (como no iOS): o que a revisao mostra fica guardado com as linhas esperando a prova; a recem-provada no toque
        // entra na mesma confirmacao sem contar como mudanca.
        let registros = (Sessao.shared.metadata.limitRenewals ?? []).filter { $0.walletID == carteiraID }
        for rede in criacoes.keys {
            let pendentes = (esperando[rede] ?? []).compactMap { antiga -> RenewCreate? in
                guard let registro = registros.first(where: { $0.replacement?.oldOrderID.lowercased() == antiga.lowercased() }),
                      let rededoLote = redesDoLote[rede], case .success(let nova) = RenewBatchDriver.create(from: registro, network: rededoLote) else { return nil }
                return nova
            }
            criacoes[rede]?.markShown(pending: pendentes)
        }
        mostradas = Set(criacoes.keys)
        return true
    }

    private func confirmarCriacao(_ credencial: Credencial, digitada: SecureBytes?, folga: Int?, mostrado: String,
                                  aceitos: Set<String>, duas: Bool, antigas: Bool) async -> (Tela, Error?) {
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
        guard revisao.plano == mostrado, exigidos.isSubset(of: aceitos), revisao.aceiteDuas == nil || duas,
              revisao.aceiteAntigas == nil || antigas else {
            soltar()
            travaDoRetrato.withLock {
                nota = revisao.plano != mostrado ? Textos.t("Os dados da rede venceram. Confira de novo.")
                    : (revisao.aceitePreco ?? revisao.aceiteDuas ?? revisao.aceiteAntigas)
            }
            return (.criar(revisao), nil)
        }
        // Item 8 (como no iOS, FIX 9d): as que a revisao mostrava esperando a prova, uma passada so; as provadas agora entram
        // nesta mesma confirmacao (a revisao as guardou como pendentes, `markShown(pending:)`).
        var recemProvadas: [String: [String]] = [:]
        if !esperando.isEmpty {
            let passada = await driver.awaitProofs(esperando, ceiling: 0)
            absorver(passada)
            recemProvadas = passada.ready.filter { !$0.value.isEmpty }
            esperando = passada.waiting.filter { !$0.value.isEmpty }
        }
        // As linhas que a revisao mostrou, pelo id da antiga (ou a sem antiga), para o degrau de preco de novo.
        var mostradasAntigas: [String: [String]] = [:]
        var mostradasGemeas: [String: [RenewCreate]] = [:]
        for (rede, preparo) in criacoes {
            for item in preparo.plans.planned {
                if let antiga = item.create.replacesCoW ?? item.create.replacesOneInch {
                    mostradasAntigas[rede, default: []].append(antiga)
                } else {
                    mostradasGemeas[rede, default: []].append(item.create)
                }
            }
        }
        // L1 da auditoria (como no iOS): o preco mudou desde a revisao: a que agora fica de fora, ou pede outra marca, faz a
        // revisao voltar. As recem-provadas passam pelo mesmo degrau.
        let deAgora = conferirPrecos(prontas: mostradasAntigas, gemeas: mostradasGemeas)
        let novas = conferirPrecos(prontas: recemProvadas, gemeas: [:])
        // So as linhas mostradas sao comparadas (as alem do bloco passam pelo degrau na montagem delas).
        let mostradasIDs = Set(criacoes.values.flatMap { $0.plans.planned.map { $0.create.rowID.lowercased() } })
        let aceitesAntes = aceitesPendentes, semPrecoAntes = semPrecoPendentes, antigasAntes = antigasPendentes
        var mudou = deAgora.aceites != aceitesAntes.intersection(mostradasIDs) || deAgora.semPreco != semPrecoAntes.intersection(mostradasIDs)
            || deAgora.antigas != antigasAntes.filter { mostradasIDs.contains($0.key) } || !deAgora.deFora.isEmpty
            || !novas.aceites.isEmpty || !novas.antigas.isEmpty
        aceitesPendentes = aceitesAntes.subtracting(mostradasIDs).union(deAgora.aceites).union(novas.aceites)
        semPrecoPendentes = semPrecoAntes.subtracting(mostradasIDs).union(deAgora.semPreco).union(novas.semPreco)
        antigasPendentes = antigasAntes.filter { !mostradasIDs.contains($0.key) }.merging(deAgora.antigas.merging(novas.antigas) { a, _ in a }) { _, b in b }
        excluidasPendentes += deAgora.deFora + novas.deFora
        // A remontagem no toque: com recem-provadas ou alguma de fora agora, montada de novo com o que a revisao mostrou passado
        // adiante (`carryingShown`); senao, a de sempre (o que passou de 15 s). Mudou o que a revisao mostra, ela volta.
        let montarDeNovo = !recemProvadas.isEmpty || !deAgora.deFora.isEmpty
        var prontas = deAgora.liberadas
        for (rede, ids) in novas.liberadas { prontas[rede, default: []] += ids }
        let de_novo = montarDeNovo
            ? RenewBatchDriver.carryingShown(from: Array(criacoes.values), into: await driver.prepareCreatesAll(ready: prontas, extras: deAgora.gemeas))
            : await driver.refreshCreatesAll(Array(criacoes.values), extras: [:])
        // Uma rede que a revisao mostrava e que a remontagem nao devolveu tambem pede a revisao de novo.
        if !Set(criacoes.keys).isSubset(of: Set(de_novo.keys)) { mudou = true }
        var frescas: [RenewCreatePrep] = []
        var todas: [RenewCreatePrep] = []
        for (rede, resultado) in de_novo {
            switch resultado {
            case .success(let preparo):
                todas.append(preparo)
                // F5: o bloco que a tela nao avisou ter mostrado conta como mudado. K8: a que a remontagem nao leu provada
                // volta a espera (e a revisao volta: a linha saiu do bloco).
                if !preparo.waiting.isEmpty { mudou = true }
                // M5 do Kit: o que a remontagem deixou para depois (as adiadas pelo tempo, as alem do bloco) vai junto com o resto
                // da rede, para a confirmacao seguinte; nunca conta como criada nem como falha.
                if preparo.combined != nil, !preparo.remaining.isEmpty || !preparo.remainingExtras.isEmpty {
                    let guardado = resto[rede]
                    let conhecidas = Set((guardado?.antigas ?? []).map { $0.lowercased() })
                    resto[rede] = ((guardado?.antigas ?? []) + preparo.remaining.filter { !conhecidas.contains($0.lowercased()) },
                                   (guardado?.extras ?? []) + preparo.remainingExtras.filter { nova in !(guardado?.extras ?? []).contains { $0.rowID == nova.rowID } })
                }
                if preparo.combined == nil || !mostradas.contains(rede) || preparo.changedSinceShown { mudou = true }
                guard preparo.combined != nil else { continue }
                frescas.append(preparo)
            case .failure(let texto):
                mudou = true
                redesQueFalharam[rede] = texto.text
                // Re-auditoria (info b): o resto desta rede nao segue; as gemeas sem antiga vao ao resumo com o motivo.
                perderResto(rede)
            }
        }
        guard !mudou else {
            soltar()
            // A6: so linhas que a 1inch limitou, nenhum bloco: esperam aqui e montam de novo sozinhas (nunca "nao criadas").
            let montadas: Montadas
            switch await esperarMontagem(Dictionary(uniqueKeysWithValues: todas.map { ($0.chainID, .success($0)) })) {
            case .montadas(let prontasAgora): montadas = prontasAgora
            case .fechou: return (.resumo(resumo()), nil)
            case .parada: return (.andamento(andamento(nil)), nil)
            }
            let tela = mostrarCriacao(montadas, deFora: excluidasPendentes, aceites: aceitesPendentes)
            travaDoRetrato.withLock { nota = Textos.t("Algo mudou desde a revisão. Confira de novo antes de confirmar.") }
            return (tela, nil)
        }
        for preparo in frescas { criacoes[preparo.chainID] = preparo }
        travaDoRetrato.withLock {
            envioDaRede = [:]
            linhasDoEnvio = [:]
            iniciadas = []
            esperaDaRede = [:]
            for preparo in frescas {
                envioDaRede[preparo.chainID] = (0, preparo.plans.planned.count)
                linhasDoEnvio[preparo.chainID] = preparo.plans.planned.map { linha($0.create, nota: Textos.t("Na fila")) }
            }
        }
        mostrar(.enviando(envio()))
        guard podeSeguir() else {
            soltar()
            return (.resumo(resumo()), nil)
        }
        confirmacao.entregar(credencial, digitada: digitada, folga: folga, planos: Set(frescas.compactMap { $0.combined?.id }))
        travaDoRetrato.withLock { emEnvio = true }
        let resultado = await driver.executeCreatesAll(frescas)
        travaDoRetrato.withLock { emEnvio = false }
        let erro = confirmacao.encerrar()
        switch resultado {
        case .expired:
            let novas: Montadas
            switch await esperarMontagem(await driver.refreshCreatesAll(frescas, extras: [:])) {
            case .montadas(let prontasAgora): novas = prontasAgora
            case .fechou: return (.resumo(resumo()), nil)
            case .parada: return (.andamento(andamento(nil)), nil)
            }
            let tela = mostrarCriacao(novas, deFora: excluidasPendentes, aceites: aceitesPendentes)
            travaDoRetrato.withLock { nota = Textos.t("Os dados da rede venceram. Confira de novo.") }
            return (tela, nil)
        case .notSigned(let texto):
            // A mesma revisao, com as mesmas de fora e a mesma marca de preco exigida (revisao de seguranca de 14/12/2026).
            travaDoRetrato.withLock { nota = erro == nil ? texto : nil }
            return (.criar(revisaoDasNovas()), erro)
        case .done(let porRede):
            var proxima: [String: (antigas: [String], extras: [RenewCreate])] = [:]
            var notas: [String] = []
            for preparo in frescas {
                let rede = preparo.chainID
                switch porRede[rede] {
                case .sent(let relatorio)?:
                    // Pentest de 15/12/2026, A7 (como no iOS): o livro que a ordem alcancou de fato, com a nota.
                    for item in relatorio.created {
                        let detalhe = [livros(item.reached), item.partialNote].compactMap { $0 }.joined(separator: ". ")
                        criadas.append(linha(item.create, nota: detalhe))
                        // Build 28, A5 (FIX 8 d/e do iOS): a adotada criada conta a parte, fora de "Criadas" desta rodada.
                        let ids = ([item.create.rowID] + [item.create.replacesCoW, item.create.replacesOneInch].compactMap { $0 }).map { $0.lowercased() }
                        if ids.contains(where: adotadasDaRodada.contains) { adotadasCriadas += 1 } else { recriadas[rede, default: 0] += 1 }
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
                    // Auditoria 2, A5: a CoW so de mensagem que o motor recusou porque a sessao mudou (`sessionChanged`) vem aqui
                    // tambem: o app travou, nada dela saiu (nunca uma recusa do livro).
                    for item in relatorio.locked { falhas.append(linha(item, nota: RenewBatchDriver.lockedCreate, cautela: true)) }
                    if !relatorio.locked.isEmpty { notas.append(Self.notaDaTrava) }
                    // A2: o envio parou por um 429 da 1inch alem da paciencia: as que faltam estao em `notTried` (o registro
                    // fica); o resumo diz por que.
                    if let espera = relatorio.waitReason { esperaDoResumo = espera.text }
                    let incerta = !relatorio.uncertain.isEmpty || !relatorio.notTried.isEmpty || !relatorio.locked.isEmpty
                    // A incerta para a rede: nada mais dela sai agora. M1: o resto e o guardado na montagem (a remontagem do
                    // toque nao o tem).
                    if !incerta, let sobra = resto.removeValue(forKey: rede), !sobra.antigas.isEmpty || !sobra.extras.isEmpty { proxima[rede] = sobra }
                case .notSaved(let texto)?:
                    // api-kit 23, L4: o motivo na nota e em cada linha da rede.
                    notas.append(texto)
                    for item in preparo.plans.planned { falhas.append(linha(item.create, nota: texto, cautela: true)) }
                case .notSigned(let texto)?:
                    let motivo = texto ?? Textos.t("A ordem não saiu. Nada foi debitado.")
                    for item in preparo.plans.planned { falhas.append(linha(item.create, nota: motivo, cautela: true)) }
                case .expired?, nil:
                    if let motivo = travaDoRetrato.withLock({ recusasDaAssinatura[rede] }) {
                        for item in preparo.plans.planned { falhas.append(linha(item.create, nota: motivo, cautela: true)) }
                    } else {
                        // M1: a rede vencida volta inteira para o bloco seguinte: as antigas do bloco, as sem antiga de que nada
                        // saiu (`extrasToRetry`), e o resto guardado, somados (sem sobrescrever).
                        let doBloco = preparo.plans.planned.compactMap { $0.create.replacesCoW ?? $0.create.replacesOneInch }
                        let sobra = resto.removeValue(forKey: rede)
                        proxima[rede] = (doBloco + (sobra?.antigas ?? []),
                                         RenewBatchDriver.extrasToRetry(preparo, after: .expired) + (sobra?.extras ?? []))
                        notas.append(Textos.t("Os dados da rede venceram. Confira de novo."))
                    }
                }
            }
            // Re-auditoria R7: o resto das redes que pararam (incerta, nao gravou, nao assinou): a gemea sem antiga diz o motivo
            // no resumo (a de registro aparece pela conferencia do resumo).
            for rede in Array(resto.keys) { perderResto(rede) }
            resto = [:]
            // As que nao entraram nesta confirmacao (o preco de agora) tambem vao ao resumo: nada fica de fora calado. O registro
            // delas fica, e a pergunta de sempre volta a elas.
            falhas += excluidasPendentes
            excluidasPendentes = []
            criacoes = [:]
            // As redes que nao montaram o bloco anterior seguem no proximo, somadas (nunca sobrescritas).
            for (rede, sobra) in fila {
                proxima[rede] = ((proxima[rede]?.antigas ?? []) + sobra.antigas, (proxima[rede]?.extras ?? []) + sobra.extras)
            }
            fila = [:]
            let notaDaRodada = notas.isEmpty ? nil : Array(Set(notas)).sorted().joined(separator: " ")
            // FIX 9d (como no iOS): o "Criar" criou as provadas na hora; as que esperam a prova seguem no andamento e voltam numa
            // revisao nova quando a rede confirmar (no teto, as que ainda confirmam vao ao resumo).
            if proxima.isEmpty, !esperando.isEmpty, !travaDoRetrato.withLock({ parar }) {
                let olds = esperando
                esperando = [:]
                let tela = await provar(olds)
                if let notaDaRodada { travaDoRetrato.withLock { nota = notaDaRodada } }
                return (tela, nil)
            }
            if proxima.isEmpty {
                travaDoRetrato.withLock { nota = notaDaRodada }
                return (.resumo(resumo()), nil)
            }
            let tela = await prepararCriacao(prontas: proxima.mapValues(\.antigas).filter { !$0.value.isEmpty },
                                             extras: proxima.mapValues(\.extras).filter { !$0.value.isEmpty })
            if let notaDaRodada { travaDoRetrato.withLock { nota = notaDaRodada } }
            return (tela, nil)
        }
    }

    /// "Tentar de novo": os registros desta rodada que ficaram (a prova e a presenca sao conferidas de novo antes de cada envio).
    private func tentarDeNovo() async -> Tela {
        guard carteiraValida() != nil else { return .falhou(Self.semAsNovas) }
        falhas = []
        redesQueFalharam = [:]
        falhasDoEnvio = [:]
        sairam = [:]
        reenvioFeito = false
        paradaPelaCoW = false
        resto = [:]
        esperaDoResumo = nil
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
            // Auditoria P6: a linha e a da ordem que o plano cancela (`parts`), nunca a da lista lida agora pelo id.
            let linhas = OpenOrderRow.rows(ordens).map { Self.linhaDaOrdem($0, nota: nil) }
            // N5: a conta em linhas; o cartao segue com as ordens por livro (`cancelarCoW`, `cancelarUmInch`).
            ordensDaRede[rede.chain.id] = linhas.count
            var dto = RedeDoCancelamento(
                id: rede.chain.id, nome: rede.chain.name, cancelar: linhas.count, cancelarCoW: prep.cowCount,
                cancelarUmInch: prep.oneInchCount, taxaUmInch: taxa, novas: novas.count, nasDuas: linhas.filter { $0.ordens > 1 }.count,
                naoMudam: novas.filter { $0.twinOf != nil }.count, linhas: linhas)
            let semGemea = novas.filter { $0.twinOf == nil }
            dto.criarCoW = semGemea.filter { $0.venue == .cow }.count
            dto.criarUmInch = semGemea.filter { $0.venue == .oneInch }.count
            dto.criarDuas = semGemea.filter { $0.venue == .both }.count
            return dto
        }
        // As redes so de gemeas (sem nada a cancelar) tambem contam nas novas.
        let soGemeas = doPlano.filter { preparo.nothingToCancel.contains($0.chain.id) }
            .reduce(0) { $0 + $1.creates.count }
        let falharam = preparo.failed.sorted { $0.key < $1.key }.map { id, motivo in
            RedeQueFalhou(id: id, nome: Chain.all.first { $0.id == id }?.name ?? id, motivo: motivo)
        }
        let adotadas = pendentesDoLote().values.reduce(0) { $0 + Self.ordensDosRegistros($1) }
        let cancelar = redesDaRevisao.reduce(0) { $0 + $1.cancelar }
        let novas = redesDaRevisao.reduce(0) { $0 + $1.novas } + soGemeas
        var revisao = Cancelamento(redes: redesDaRevisao, falharam: falharam, grupos: grupos(), cancelar: cancelar, novas: novas, ficam: ficaram,
                                   adotadas: adotadas, plano: Self.token(preparo.preps.map(\.combined.id)))
        // FIX 9a: a leitura do contrato de cada token fora da lista, so antes de qualquer envio (o aceite monta a rodada de novo).
        if !cancelouAlgo { revisao.contratos = contratosMostrados() }
        return revisao
    }

    /// "Ficam como estao": agrupado pelo motivo, as linhas iguais as da lista de ordens.
    private func grupos() -> [Grupo] {
        // FIX 9a: as linhas que a leitura do contrato tirou, com o motivo de cada uma, antes das outras de fora.
        let daLeitura = [RenewContractScans.Block.refused, .notAccepted, .unreadable].compactMap { bloqueio -> Grupo? in
            guard let ids = bloqueadas[bloqueio], !ids.isEmpty else { return nil }
            let linhas = ids.map { linhaDaAberta($0, nota: nil) }
            return Grupo(motivo: Self.motivo(bloqueio), ordens: linhas.count, linhas: linhas)
        }
        return daLeitura + RenewBatchDriver.grouped((plano?.skipped ?? []).filter { !confirmando.contains($0.rowID.lowercased()) }).map { grupo in
            let linhas = grupo.rowIDs.map { linhaDaAberta($0, nota: nil) }
            return Grupo(motivo: Self.motivo(grupo.reason), ordens: linhas.count, linhas: linhas)
        } + gruposSemBase()
    }

    /// L4: as sem base da prova do cancelamento da 1inch, por rede e motivo (o titulo diz os dois), na revisao do cancelamento
    /// e, auditoria 2 item 7, listadas no resumo.
    private func gruposSemBase() -> [Grupo] {
        Dictionary(grouping: semBase, by: { $0.rede + "|" + $0.motivo }).sorted { $0.key < $1.key }.map { _, linhas in
            let nome = Chain.all.first { $0.id == linhas[0].rede }?.name ?? linhas[0].rede
            let mostradas = linhas.map { linhaDaAberta($0.antiga, nota: nil) }
            return Grupo(motivo: nome + ": " + linhas[0].motivo, ordens: mostradas.count, linhas: mostradas)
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
        let esperandoNaPassada = passada.map { Self.ordensDosRegistros($0.waiting.values.flatMap { $0 }) }
        return travaDoRetrato.withLock {
            // FIX 9c: antes da primeira passada, todas as da prova esperam ("Confirmando: 0 de N").
            let esperandoAgora = esperandoNaPassada ?? (faseDoAndamento == "provando" ? aProvar : 0)
            for (rede, etapa) in daPassada where etapaDaRede[rede]?.estado != "falhou" { etapaDaRede[rede] = etapa }
            for (rede, motivo) in redesQueFalharam { etapaDaRede[rede] = ("falhou", motivo) }
            let linhas = redes.compactMap { rede -> RedeDoAndamento? in
                guard let etapa = etapaDaRede[rede] else { return nil }
                return RedeDoAndamento(id: rede, nome: Chain.all.first { $0.id == rede }?.name ?? rede, estado: etapa.estado, texto: etapa.texto,
                                       ordens: ordensDaRede[rede] ?? 0)
            }
            let segundos = inicioDaProva.map { Int(Date().timeIntervalSince($0)) } ?? 0
            // Auditoria 2, A6: "esperando" e a montagem que a 1inch limitou, de novo sozinha; a tela pode fechar (os registros
            // ficam para a retomada).
            var tela = Andamento(fase: faseDoAndamento, redes: linhas, provadas: provadas, esperando: esperandoAgora, segundos: segundos,
                                 teto: Int(RenewBatchDriver.proofCeiling),
                                 avisos: passada.map { Array(Set($0.gone.values)).sorted() } ?? [],
                                 podeFechar: ["provando", "esperando", "parada"].contains(faseDoAndamento),
                                 linha: faseDoAndamento == "provando"
                                     ? Self.contador(Textos.t("Confirmando"), provadas, de: provadas + esperandoAgora)
                                     : ["esperando", "parada"].contains(faseDoAndamento) ? nil : cabecalho)
            // A1 e A2: a passada diz o que a espera faz agora; sem passada, a espera da montagem. nil limpa a linha.
            tela.preparando = passada?.preparingCreates ?? false
            tela.espera = passada.map { $0.waitReason?.text } ?? (["esperando", "parada"].contains(faseDoAndamento) ? esperaDaMontagem : nil)
            return tela
        }
    }

    private func revisaoDasNovas() -> Criacao {
        var abaixo: [String] = []
        var rotulosAbaixo: [String] = []
        var rotulosSemPreco: [String] = []
        var rotulosAntigas: [String] = []
        var marcas: [String] = []
        let redesDaRevisao = redes.compactMap { rede -> RedeDaCriacao? in
            guard let preparo = criacoes[rede] else { return nil }
            let cadeia = Chain.all.first { $0.id == rede }
            let ordens = preparo.plans.planned.map { item -> OrdemNova in
                let nova = item.create
                let marcada = aceitesPendentes.contains(nova.rowID.lowercased())
                // M9: a sem preco de mercado tem o rotulo e a frase dela, separados de "abaixo do preco".
                let semPreco = marcada && semPrecoPendentes.contains(nova.rowID.lowercased())
                if marcada {
                    abaixo.append(nova.rowID.lowercased())
                    if semPreco { rotulosSemPreco.append(rotulo(nova)) } else { rotulosAbaixo.append(rotulo(nova)) }
                }
                // L1: a idade da antiga cancelada ha mais de 24 h, na linha e na marca propria.
                let dias = antigasPendentes[nova.rowID.lowercased()]
                if let dias {
                    rotulosAntigas.append(dias == 1 ? preencher(Textos.t("%@ (cancelada há 1 dia)"), rotulo(nova))
                                          : preencher(Textos.t("%@ (cancelada há %lld dias)"), rotulo(nova), "\(dias)"))
                }
                return OrdemNova(
                    linha: linha(nova, nota: nil, cautela: marcada), abaixo: marcada && !semPreco, semPreco: semPreco,
                    avisos: item.plan.review.warnings.filter(\.shownInReview).map { AvisoDoPlano.textoDoAviso($0, chain: item.plan.chain, tipo: .tag) }
                        // Pentest de 15/12/2026, F3 (como no iOS): a ordem separada da 1inch que fica: o aviso antes de assinar.
                        + (preparo.unpaired.contains(nova.rowID.lowercased()) ? [RenewBatchDriver.unpairsBeforeSigning] : [])
                        + (dias.map { [$0 == 1 ? Textos.t("Cancelada há 1 dia") : preencher(Textos.t("Cancelada há %lld dias"), "\($0)")] } ?? []),
                    // M2: as autorizacoes vao no cartao da rede (`RedeDaCriacao.autorizacoes`), todas, fora da lista recolhida.
                    autorizacoes: [])
            }
            for marca in preparo.acknowledgements where !marcas.contains(marca) { marcas.append(marca) }
            // F3: as transacoes na rede e o teto da taxa: o custo maximo montado com a folga do Kit (`shownFee`, 125%), o mesmo
            // que `changedSinceShown` usa para pedir revisao nova.
            let transacoes = preparo.plans.planned.flatMap { $0.plan.transactions.compactMap { $0 as? EVMTransaction } }
            let custo = transacoes.reduce(BigUInt()) { $0 + $1.maxExecutionCost }
            let taxa = transacoes.isEmpty || cadeia == nil ? nil
                : Fmt.cripto(RenewBatchDriver.shownFee(custo), casas: cadeia!.nativeDecimals, simbolo: cadeia!.nativeSymbol)
            return RedeDaCriacao(id: rede, nome: cadeia?.name ?? rede, ordens: ordens,
                                 novas: preparo.plans.planned.count, nasDuas: preparo.plans.planned.filter { $0.create.venue == .both }.count,
                                 // Re-auditoria N4: o resto guardado e o `remaining` da mesma montagem: um ou outro.
                                 mais: resto[rede].map { $0.antigas.count + $0.extras.count }
                                     ?? (preparo.remaining.count + preparo.remainingExtras.count),
                                 transacoes: transacoes.count, taxa: taxa,
                                 // Uma por autorizacao (o valor e quem pode gastar, em linhas).
                                 autorizacoes: RenewBatchDriver.blockApprovals(preparo).compactMap { item -> String? in
                                     guard let nova = preparo.plans.planned.first(where: { $0.create.rowID == item.rowID })?.create else { return nil }
                                     return Self.textoDaAutorizacao(item.approval, nova: nova, rede: nova.chain).joined(separator: "\n")
                                 },
                                 // Auditoria 2, A2: as que a 1inch limitou na montagem seguem na confirmacao seguinte, sozinhas.
                                 espera: preparo.waitReason?.text)
        }
        let frases = (rotulosAbaixo.isEmpty ? [] : [preencher(Textos.t("Criar mesmo abaixo do preço de agora: %@."), rotulosAbaixo.joined(separator: "; "))])
            + (rotulosSemPreco.isEmpty ? [] : [preencher(Textos.t("Criar mesmo sem preço de mercado para comparar: %@."), rotulosSemPreco.joined(separator: "; "))])
        let aceitePreco = frases.isEmpty ? nil : frases.joined(separator: " ")
        let planos = criacoes.values.compactMap { $0.combined?.id }
        var criacao = Criacao(redes: redesDaRevisao, aceitePreco: aceitePreco, abaixo: abaixo, aceiteDuas: marcas.isEmpty ? nil : marcas.joined(separator: "\n"),
                              deFora: excluidasPendentes, esperando: esperando.values.reduce(0) { $0 + Self.ordensDosRegistros($1) },
                              novas: redesDaRevisao.reduce(0) { $0 + $1.novas }, mais: redesDaRevisao.reduce(0) { $0 + $1.mais },
                              plano: Self.token(planos), vez: travaDoRetrato.withLock { vezDaRevisao })
        criacao.aceiteAntigas = rotulosAntigas.isEmpty ? nil
            : preencher(Textos.t("Criar mesmo assim as que foram canceladas há mais de 24 horas: %@."), rotulosAntigas.joined(separator: "; "))
        // A5: as redes cujo cancelamento nao saiu nesta rodada, no alto da revisao das novas.
        criacao.falharam = falhasDoEnvio.sorted { $0.key < $1.key }.map { id, motivo in
            RedeQueFalhou(id: id, nome: Chain.all.first { $0.id == id }?.name ?? id, motivo: motivo)
        }
        return criacao
    }

    /// F3: "Autorizado a gastar: 120 USDC · CoW Swap", o valor como a lista de autorizacoes o escreve e o nome do contrato.
    /// Build 27 (17/12/2026, como no iOS): acima do que a linha vende, o valor e o total do token naquele livro
    /// (`RenewBatchDriver.approvalIsBookTotal`): a linha do total, e o contrato na linha de baixo.
    private static func textoDaAutorizacao(_ autorizacao: RenewBatchDriver.Approval, nova: RenewCreate, rede: Chain) -> [String] {
        // M2: quem pode gastar, pelo nome e pelo endereco inteiro (o desconhecido, so o endereco).
        let nome = TradeAllowanceSpenders.known(on: rede).first { $0.address == autorizacao.spender }.map { $0.name + " · " + autorizacao.spender.checksummed }
            ?? autorizacao.spender.checksummed
        let valor = TradeAllowance(asset: nova.sell, spender: autorizacao.spender, spenderName: nome, amount: autorizacao.amount).amountText
        guard RenewBatchDriver.approvalIsBookTotal(autorizacao, row: nova) else { return [Textos.t("Autorizado a gastar") + ": " + valor + " · " + nome] }
        return [RenewBatchDriver.approvalTotalText(amount: valor, symbol: nova.sell.symbol), Textos.t("Autorizado a gastar") + ": " + nome]
    }

    private func envio() -> Envio { travaDoRetrato.withLock { envioJa() } }

    /// Com a trava do retrato. Auditoria 2, A3: o andamento e a CONTAGEM de respondidas da rede (a CoW sai de 4 em 4, fora da
    /// ordem das linhas): nada aqui usa a posicao da linha. A linha que o condutor ja comecou (`beforeCreate`) diz "Enviando…"
    /// ate a rede responder todas; a que nao comecou, "Na fila".
    private func envioJa() -> Envio {
        let lista = redes.compactMap { rede -> RedeDoEnvio? in
            guard let andamento = envioDaRede[rede] else { return nil }
            var linha = RedeDoEnvio(id: rede, nome: Chain.all.first { $0.id == rede }?.name ?? rede, feitas: andamento.feitas, total: andamento.total)
            linha.espera = esperaDaRede[rede]
            return linha
        }
        let linhas = redes.flatMap { rede -> [LinhaDeOrdem] in
            let todas = envioDaRede[rede].map { $0.feitas >= $0.total } ?? false
            return (linhasDoEnvio[rede] ?? []).map { linha in
                LinhaDeOrdem(id: linha.id, rede: linha.rede, redeNome: linha.redeNome, redeCoingecko: linha.redeCoingecko, vende: linha.vende,
                             compra: linha.compra, titulo: linha.titulo, detalhe: linha.detalhe, preco: linha.preco, vence: nil,
                             nota: todas ? Textos.t("Respondida") : iniciadas.contains(linha.id.lowercased()) ? Textos.t("Enviando…") : Textos.t("Na fila"),
                             cautela: false, ordens: linha.ordens)
            }
        }
        var envio = Envio(redes: lista, feitas: lista.reduce(0) { $0 + $1.feitas }, total: lista.reduce(0) { $0 + $1.total }, linhas: linhas)
        envio.espera = redes.lazy.compactMap { self.esperaDaRede[$0] }.first
        return envio
    }

    private func resumo() -> Resumo {
        // Build 28, A3: a linha que saiu do lote com as moedas e os valores dela (o registro gravado no cartao das que nao foram
        // renovadas), como a lista de ordens a mostrava.
        let soltas = Sessao.shared.metadata.trocasSoltas ?? []
        let linhasQueSairam = sairam.sorted { $0.key < $1.key }.map { antiga, aviso -> LinhaDeOrdem in
            if let registro = soltas.last(where: { $0.record.replacement?.oldOrderID.lowercased() == antiga })?.record {
                return linha(registro, nota: aviso, cautela: true)
            }
            return LinhaDeOrdem(id: antiga, rede: "", redeNome: "", redeCoingecko: "", vende: nil, compra: nil, titulo: Textos.t("Ordem que saiu do lote"),
                                detalhe: "", preco: nil, vence: nil, nota: aviso, cautela: true, ordens: 1)
        }
        let redesQueNaoCancelaram = redesQueFalharam.sorted { $0.key < $1.key }.map { rede, motivo in
            LinhaDeOrdem(id: "rede:" + rede, rede: rede, redeNome: Chain.all.first { $0.id == rede }?.name ?? rede,
                         redeCoingecko: Chain.all.first { $0.id == rede }?.coingeckoID ?? "", vende: nil, compra: nil,
                         titulo: Chain.all.first { $0.id == rede }?.name ?? rede, detalhe: "", preco: nil, vence: nil, nota: motivo, cautela: true,
                         ordens: 0)
        }
        // api-kit 24, N5: a nao criada uma vez por linha (a primeira com o motivo), nunca a criada ou a que ainda espera.
        var vistas = Set(criadas.map { $0.id.lowercased() }).union(esperando.values.flatMap { $0 }.map { $0.lowercased() })
        let unicas = falhas.filter { vistas.insert($0.id.lowercased()).inserted }
        // api-kit 23, M1: a antiga desta rodada cujo registro ainda espera e que nenhuma lista mostra (a nova nao saiu nesta
        // rodada) conta como nao criada, nunca como sucesso.
        let listadas = Set((Array(unicas) + linhasQueSairam).map { $0.id.lowercased() })
            .union(esperando.values.flatMap { $0 }.map { $0.lowercased() })
        let minhasAgora = travaDoRetrato.withLock { minhas }
        var sobrando: [LinhaDeOrdem] = []
        for registro in LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteiraID) {
            let antiga = Self.linhaDoRegistro(registro).lowercased()
            guard minhasAgora.contains(antiga), !listadas.contains(antiga), !sobrando.contains(where: { $0.id.lowercased() == antiga }) else { continue }
            sobrando.append(linha(registro, nota: Self.naoSaiuNestaRodada, cautela: true))
        }
        let todasAsFalhas = Array(unicas) + sobrando + linhasQueSairam + redesQueNaoCancelaram
        let recriadasAgora = recriadas.values.reduce(0, +)
        let esperandoAgora = esperando.values.reduce(0) { $0 + Self.ordensDosRegistros($1) }
        // A5: as adotadas (de uma rodada anterior) ficam fora das contas desta; a linha propria diz quantas e quantas foram criadas.
        let total = recriadasAgora + todasAsFalhas.filter { !$0.id.hasPrefix("rede:") && !adotadasDaRodada.contains($0.id.lowercased()) }.count + esperandoAgora
        // Bug hunt 4: nada criado, nada falhou, e ainda ha cancelamentos confirmando: "esperando", nunca "falhou".
        let feitas = recriadasAgora + adotadasCriadas
        let estado = feitas == 0 && esperandoAgora > 0 && todasAsFalhas.isEmpty ? "esperando"
            : feitas == 0 ? "falhou" : recriadasAgora >= total && todasAsFalhas.isEmpty ? "ok" : "parcial"
        let porRede = redes.compactMap { rede -> RedeDoResumo? in
            let c = canceladas[rede] ?? 0, r = recriadas[rede] ?? 0
            // F6: o que esta rede ainda espera (a prova, a CoW), dito por rede.
            let e = Self.ordensDosRegistros(esperando[rede] ?? [])
            guard c > 0 || r > 0 || e > 0 else { return nil }
            return RedeDoResumo(id: rede, nome: Chain.all.first { $0.id == rede }?.name ?? rede, canceladas: c, recriadas: r, esperando: e)
        }
        var saida = Resumo(estado: estado, recriadas: recriadasAgora, total: total, canceladas: canceladas.values.reduce(0, +), ficaram: ficaram,
                           esperando: esperandoAgora, redes: porRede, criadas: criadas, falhas: todasAsFalhas,
                           adotadas: adotadasDaRodada.count, adotadasCriadas: adotadasCriadas,
                           // api-kit 24: "Tentar de novo" so com um registro desta rodada ainda pendente.
                           podeTentarDeNovo: temPendente())
        saida.espera = esperaDoResumo
        saida.semBase = gruposSemBase()
        return saida
    }

    // MARK: As linhas

    /// Um registro desta rodada ainda pendente (a troca cancelada sem a nova).
    private func temPendente() -> Bool {
        let minhasAgora = travaDoRetrato.withLock { minhas }
        guard !minhasAgora.isEmpty else { return false }
        return LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteiraID)
            .contains { minhasAgora.contains(Self.linhaDoRegistro($0).lowercased()) }
    }

    /// api-kit 23, M1 (o `notSent` do iOS).
    static let naoSaiuNestaRodada = Textos.t("A nova não saiu nesta rodada. Ela continua no cartão da lista de ordens, para criar depois.")

    private static func moedasDe(_ ativos: [Asset]) -> [Troca.Estado.Ativo] {
        var vistos = Set<String>()
        return ativos.filter { vistos.insert($0.id).inserted }.prefix(6).map(Troca.dto)
    }

    /// api-kit 24, N5: uma unidade so, a linha da lista de ordens abertas (o par nas duas e uma linha).
    private static func ordensDaLinha(_ id: String) -> Int { 1 }

    /// N5: as linhas destas antigas (um registro por linha).
    private static func ordensDosRegistros(_ antigas: [String]) -> Int { Set(antigas.map { $0.lowercased() }).count }

    /// O id da linha de um registro (a antiga), para a marca de preco.
    private static func linhaDoRegistro(_ registro: LimitRenewal) -> String { registro.replacement?.oldOrderID ?? registro.orderID }

    /// "Ficam como estao": as que nao entram no plano, lidas da lista (so para mostrar).
    private func linhaDaAberta(_ id: String, nota: String?) -> LinhaDeOrdem {
        // L4: o id da antiga recusada pode ser a parte da 1inch do par; a linha e a que tem a ordem.
        let baixo = id.lowercased()
        guard let linha = OpenOrderRow.rows(Ordens.shared.abertas()).first(where: { $0.id.lowercased() == baixo || $0.orders.contains { $0.id.lowercased() == baixo } }) else {
            return LinhaDeOrdem(id: id, rede: "", redeNome: "", redeCoingecko: "", vende: nil, compra: nil, titulo: Textos.t("Ordem limite"),
                                detalhe: "", preco: nil, vence: nil, nota: nota, cautela: false, ordens: 1)
        }
        return Self.linhaDaOrdem(linha, nota: nota)
    }

    private static func linhaDaOrdem(_ linha: OpenOrderRow, nota: String?) -> LinhaDeOrdem {
        let ordem = linha.lead
        let vende = Ordens.resolver(ordem.sellAssetID, listado: ordem.sell, rede: ordem.chain)
        let compra = Ordens.resolver(ordem.buyAssetID, listado: ordem.buy, rede: ordem.chain)
        return LinhaDeOrdem(
            id: ordem.id, rede: ordem.chain.id, redeNome: ordem.chain.name, redeCoingecko: ordem.chain.coingeckoID,
            vende: vende.map(Troca.dto), compra: compra.map(Troca.dto),
            titulo: preencher(Textos.t("Vende %@ na %@"), quantiaDoRegistro(ordem.totalSell ?? ordem.remainingSell, vende, id: ordem.sellAssetID,
                                                                            rede: ordem.chain), ordem.chain.name),
            detalhe: preencher(Textos.t("por no mínimo %@"), quantiaDoRegistro(ordem.minimumBuy, compra, id: ordem.buyAssetID, rede: ordem.chain)),
            preco: Ordens.preco(ordem, vende: vende, compra: compra)?.linha, vence: ordem.expiresAt.map { $0.timeIntervalSince1970 * 1000 },
            nota: nota ?? linha.orders.map { Ordens.livro($0).nome }.joined(separator: " · "), cautela: false, ordens: linha.orders.count)
    }

    private func linha(_ nova: RenewCreate, nota: String?, cautela: Bool = false) -> LinhaDeOrdem {
        // Auditoria F4: o prazo de verdade da ordem nova, contado de onde o Kit conta (`validFrom`, a hora gravada da rodada), e
        // nao um "30 dias" fixo; a gemea tem o prazo da que fica.
        let fim = nova.twinOf == nil ? nova.validFor.map { (nova.validFrom ?? Date()).addingTimeInterval($0) } : nil
        // Com o fim, a tela escreve "Vale até <data e hora>" (`valeAte`); sem prazo (ate cancelar), nada.
        let prazo: String? = nova.twinOf != nil ? Textos.t("O mesmo da ordem que fica") : nil
        var saida = LinhaDeOrdem(
            id: nova.rowID, rede: nova.chain.id, redeNome: nova.chain.name, redeCoingecko: nova.chain.coingeckoID,
            vende: Troca.dto(nova.sell), compra: Troca.dto(nova.buy), titulo: rotulo(nova),
            detalhe: preencher(Textos.t("por no mínimo %@"), Fmt.cripto(nova.minimumOut, casas: nova.buy.decimals, simbolo: nova.buy.symbol)),
            preco: Self.preco(nova.amountIn, nova.minimumOut, vende: nova.sell, compra: nova.buy), vence: nil,
            nota: nota ?? ([livros(nova.venue)] + [prazo].compactMap { $0 }).joined(separator: " · "), cautela: cautela,
            ordens: RenewBatchDriver.newOrders(nova))
        saida.valeAte = fim.map { $0.timeIntervalSince1970 * 1000 }
        return saida
    }

    private func linha(_ registro: LimitRenewal, nota: String?, cautela: Bool = false) -> LinhaDeOrdem {
        let rede = Chain.all.first { $0.id == registro.chainID }
        let vende = rede.flatMap { Self.ativo(registro.sellAssetID, rede: $0) }
        let compra = rede.flatMap { Self.ativo(registro.buyAssetID, rede: $0) }
        return LinhaDeOrdem(
            id: Self.linhaDoRegistro(registro), rede: registro.chainID, redeNome: rede?.name ?? registro.chainID, redeCoingecko: rede?.coingeckoID ?? "",
            vende: vende.map(Troca.dto), compra: compra.map(Troca.dto), titulo: rotulo(registro),
            detalhe: preencher(Textos.t("por no mínimo %@"), Self.quantiaDoRegistro(registro.minimumOut, compra, id: registro.buyAssetID, rede: rede)),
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
        guard let rede = Chain.all.first(where: { $0.id == registro.chainID }) else { return Textos.t("Ordem limite") }
        let venda = Self.ativo(registro.sellAssetID, rede: rede), compra = Self.ativo(registro.buyAssetID, rede: rede)
        if let venda, let compra { return tituloDaTroca(registro, venda: venda, compra: compra) }
        // Pedido do dono de 17/12/2026 (como no iOS): a moeda que nao resolve vira o contrato curto, sem valor.
        return preencher(Textos.t("Vender %@ por %@"), quantiaDoRegistro(registro.amountIn, venda, id: registro.sellAssetID, rede: rede),
                         simboloDoRegistro(compra, id: registro.buyAssetID, rede: rede))
    }

    static func tituloDaTroca(_ registro: LimitRenewal, venda: Asset, compra: Asset) -> String {
        preencher(Textos.t("Vender %@ por %@"), Fmt.cripto(registro.amountIn, casas: venda.decimals, simbolo: venda.symbol), compra.symbol)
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
        // Bug hunt 16: a etapa, o andamento montado e o retrato emitido na mesma trava (o de outra rede espera).
        travaDoEmitir.withLock {
            travaDoRetrato.withLock {
                etapaDaRede[andamento.chainID] = (estado, texto)
                // FIX 9c: a rede que terminou de enviar soma as linhas dela na conta de todas.
                if case .done = andamento.stage, linhasACancelar[andamento.chainID] != nil, cabecalho != nil {
                    redesCanceladas.insert(andamento.chainID)
                    cabecalho = Self.contador(Textos.t("Cancelando"), redesCanceladas.reduce(0) { $0 + (linhasACancelar[$1] ?? 0) },
                                              de: linhasACancelar.values.reduce(0, +))
                }
            }
            let tela = self.andamento(nil)
            travaDoRetrato.withLock { self.tela = .andamento(tela) }
            emitirJa()
        }
    }

    private func anotarRecusa(_ rede: String, _ motivo: String) { travaDoRetrato.withLock { recusasDaAssinatura[rede] = motivo } }

    /// Auditoria 2, A3 e item 4: `createProgress`, `beforeCreate` e `waiting` chegam AO MESMO TEMPO de linhas da mesma rede
    /// (a CoW de 4 em 4). Cada um muda o estado, monta a tela e a poe no retrato numa trava do retrato so (nada de ler, soltar e
    /// escrever), e emite com a trava do emitir: dois avisos nunca saem fora de ordem nem apagam um ao outro.
    private func mudarEnvio(_ mudanca: () -> Void) {
        travaDoEmitir.withLock {
            travaDoRetrato.withLock {
                mudanca()
                // So durante o envio: um aviso atrasado nunca tira a tela do resumo ou da revisao.
                if case .enviando = tela { tela = .enviando(envioJa()) }
            }
            emitirJa()
        }
    }

    /// A contagem de respondidas: a maior ja vista vale (uma chamada atrasada com a contagem menor nao volta a barra).
    private func andouCriacao(_ rede: String, _ feitas: Int, _ total: Int) {
        mudarEnvio { envioDaRede[rede] = (max(feitas, envioDaRede[rede]?.feitas ?? 0), total) }
    }

    private func comecouLinha(_ rowID: String) {
        mudarEnvio { iniciadas.insert(rowID.lowercased()) }
    }

    private func esperouNaRede(_ rede: String, _ motivo: RenewWaitReason?) {
        mudarEnvio { esperaDaRede[rede] = motivo?.text }
    }

    // MARK: As dependencias do Android

    private func montarCondutor(_ carteira: WalletMeta) -> RenewBatchDriver {
        let carteiraID = carteira.id
        let avisos = !carteira.hasPassphrase
        let confirmacao = confirmacao
        // As moedas das ordens novas do plano (o token fora da lista com nome, casas e logo), para a gravacao dos registros.
        let moedasDoPlano = plano?.networks.flatMap(\.creates).flatMap { [$0.sell, $0.buy] } ?? []
        var deps = RenewBatchDependencies(
            // A lista inteira como esta gravada agora.
            // A lista inteira como esta gravada agora (uma copia lida na trava da sessao: segura ao mesmo tempo, item 4).
            load: { Sessao.shared.metadata.limitRenewals ?? [] },
            // Uma gravacao so, atomica (`Sessao.alterar`: copia, grava, e so entao troca a da memoria). Recusada (travado, a
            // carteira removida, o disco), o erro sobe e NADA mudou, nem na memoria.
            update: { [weak self] transformar in
                guard Sessao.shared.fase == .unlocked else { throw SendEngineError.message(LimitReplacements.notSaved) }
                // Item 10 da API do Kit: o motivo de cada antiga tirada sem criar a nova, lido aqui dentro (TaskLocal).
                let notas = RenewDropNotes.current
                var tiradas: [String] = []
                try Sessao.shared.alterar { metadata in
                    guard metadata.wallets.contains(where: { $0.id == carteiraID }) else {
                        throw SendEngineError.message(LimitReplacements.notSaved)
                    }
                    let antes = metadata.limitRenewals ?? []
                    let depois = transformar(antes)
                    metadata.limitRenewals = depois
                    // Pedido do dono de 17/12/2026 (como no iOS): as moedas fora da lista dos registros, na mesma gravacao.
                    Self.lembrarMoedas(moedasDoPlano, dos: depois, carteira: carteiraID, em: &metadata)
                    let ficaram = Set(depois.compactMap { $0.replacement?.oldOrderID.lowercased() })
                    tiradas = antes.compactMap { $0.replacement?.oldOrderID.lowercased() }.filter { !ficaram.contains($0) }
                    // O aviso persistente na MESMA gravacao que tira o registro: nunca um sem o outro.
                    guard !notas.isEmpty else { return }
                    for registro in antes {
                        guard let antiga = registro.replacement?.oldOrderID.lowercased(), !ficaram.contains(antiga),
                              let motivo = notas[antiga] else { continue }
                        Renovacoes.anotarSolta(registro, motivo: motivo, em: &metadata)
                    }
                }
                // Re-auditoria N3: gravado, a troca que saiu (criada ou largada) leva o aviso "Falta criar" dela.
                for antiga in tiradas { VigiaDeOrdens.desmarcarEdicaoPendente(antiga: antiga) }
                if let self, !tiradas.isEmpty {
                    self.travaDoRetrato.withLock {
                        self.avisosArmados.subtract(tiradas)
                        self.salvas.subtract(tiradas)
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
            // Auditoria 2, A3 e item 4: chamada AO MESMO TEMPO para linhas da mesma rede (a CoW de 4 em 4). A gravacao e uma so
            // `Sessao.alterar` (copia, muda e grava na trava da sessao, nada lido fora dela); a memoria tem trava propria; a
            // marca da linha na tela, na trava do retrato (`comecouLinha`).
            beforeCreate: { [weak self] planejada, assinado in
                self?.comecouLinha(planejada.create.rowID)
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
            // M2: a tela fechou, o app travou ou a epoca mudou desde o inicio do passo: nada e assinado.
            guard let self, self.podeSeguir() else {
                _ = confirmacao.encerrar()
                return .cancelled
            }
            return Self.assinarTodos(planos, carteiraID: carteiraID, confirmacao: confirmacao) { rede, motivo in self.anotarRecusa(rede, motivo) }
        }
        deps.cancelProgress = { [weak self] andamento in self?.andouCancelamento(andamento) }
        deps.createProgress = { [weak self] rede, feitas, total in self?.andouCriacao(rede, feitas, total) }
        // Auditoria 2, A2: a rede esperando a 1inch liberar (o 429 no envio) e a volta (nil): a linha da rede diz o motivo.
        deps.waiting = { [weak self] rede, motivo in self?.esperouNaRede(rede, motivo) }
        // Pentest de 15/12/2026, N1 (como no iOS): as antigas (e as irmas) marcadas "cancelando" na lista logo depois de gravar os
        // registros, antes de qualquer envio; as que sairam do lote sem nada enviado, desmarcadas.
        deps.afterSaved = { [weak self] _, marcadas, soltas in
            for id in marcadas { Ordens.shared.marcarCancelando(id) }
            for id in soltas { Ordens.shared.desmarcarCancelando(id) }
            // Re-auditoria R1 e N1: os registros gravados ficam lembrados (o alvo do aviso antes de `tomar`); com o app ja no
            // fundo, armam o aviso persistente agora.
            guard let self else { return }
            self.travaDoRetrato.withLock { self.salvas.formUnion(marcadas.map { $0.lowercased() }) }
            if Sessao.shared.noFundo { self.armarAviso(antigas: Set(marcadas.map { $0.lowercased() })) }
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
        let conhecidos = Dictionary(moedasDoPlano.map { ($0.id, $0) }, uniquingKeysWith: { primeiro, _ in primeiro })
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
        redesDoLote = Dictionary(redesDoCondutor.map { ($0.chain.id, $0) }, uniquingKeysWith: { primeira, _ in primeira })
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

    /// A confirmacao do dono para UM plano (o condutor sem `signAll`; o lote assina por `assinarTodos`): a credencial que chegou com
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
        } catch let falha as Nucleo.Falha {
            // P5: a credencial ou a passphrase recusada (o dono pede de novo): desistencia, sem texto de falha por cima.
            confirmacao.anotar(falha)
            return .cancelled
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
        // api-kit 23, L1: uma confirmacao e de um tipo so (cancelar, ou criar); misturados, nada e assinado.
        guard Set(planos.map { "\($0.review.kind)" }).count <= 1 else { return .failed(Textos.t("Não foi possível montar agora. Tente de novo.")) }
        var validos: [SigningPlan] = []
        for plano in planos {
            if let motivo = recusa(plano, carteiraID: carteiraID) { recusada(plano.chain.id, motivo) } else { validos.append(plano) }
        }
        // F8: todos recusados antes de assinar: o motivo, e nao "os dados venceram" (o Kit trata o mapa vazio como vencido).
        guard !validos.isEmpty else {
            return .failed(planos.lazy.compactMap { recusa($0, carteiraID: carteiraID) }.first ?? Textos.t("Não foi possível montar agora. Tente de novo."))
        }
        do {
            let dona = Sessao.shared.metadata.wallets.first { $0.id == carteiraID }
            let assinados = try PortaDaPassphrase.assinarTodos(validos, carteira: dona, digitada: digitada, folga: folga, credencial: credencial)
            guard Sessao.shared.fase == .unlocked else { return .failed(Textos.t("Não foi possível montar agora. Tente de novo.")) }
            return .signed(assinados)
        } catch let falha as Nucleo.Falha {
            confirmacao.anotar(falha)
            return .cancelled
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

    struct Recriar: Encodable {
        let ordens: Int
        let antigas: [String]
        /// Bug hunt 9: quantas ja estao prontas (a prova lida). Todas: "N ordens canceladas esperando ser recriadas"; senao,
        /// "N renovacoes em curso".
        var prontas = 0
    }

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
        // Bug hunt 5: todas as trocas em curso da carteira, do lote ou de uma ordem so (menos a que uma tela de ordem cuida agora).
        let emTela = Troca.antigasEmCurso()
        let pendentes = LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteira.id)
            .filter { !emTela.contains($0.replacement?.oldOrderID.lowercased() ?? "") }
        guard !pendentes.isEmpty else { return nil }
        let antigas = pendentes.compactMap { $0.replacement?.oldOrderID }
        return Recriar(ordens: pendentes.count, antigas: antigas, prontas: antigas.filter { Renovacoes.estaPronta(antiga: $0) }.count)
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
        case "ordens.renovarTodas.conferirDeNovo":
            return try daVez(pedido).passo { await $0.conferirDeNovo() }
        case "ordens.renovarTodas.pularReenvio":
            let lote = try daVez(pedido)
            guard lote.reenvio != nil else { return try Nucleo.json(lote.retrato()) }
            return try lote.passo { await $0.pularReenvio() }
        case "ordens.renovarTodas.aceitarLeitura", "ordens.renovarTodas.lerDeNovo":
            // FIX 9a: o aceite do risco alto de um token, ou a leitura dele de novo: a rodada e montada de novo, antes de qualquer
            // envio (fora da revisao do cancelamento desta rodada, nada muda).
            let lote = try daVez(pedido)
            let chave = pedido["chave"]?.stringValue ?? ""
            let aceita: Bool? = metodo == "ordens.renovarTodas.aceitarLeitura" ? (pedido["marcado"]?.boolValue ?? false) : nil
            let deNovo = metodo == "ordens.renovarTodas.lerDeNovo"
            return try lote.passo { await $0.mudarLeitura(chave, aceita: aceita, lerDeNovo: deNovo) }
        case "ordens.renovarTodas.mostrou":
            let lote = try daVez(pedido)
            let marcado = lote.marcarMostrada(plano: pedido["plano"]?.stringValue ?? "", vez: Int(pedido["vez"]?.doubleValue ?? -1))
            return try Nucleo.json(["marcado": marcado])
        case "ordens.renovarTodas.avisarDepois":
            // "Fechar e avisar depois": a leitura da prova para na passada seguinte; a tela fecha em seguida ("fechar").
            let lote = try daVez(pedido)
            lote.pararJa()
            // Re-auditoria R1: o aviso persistente, no nucleo (vive alem do processo), para as trocas pendentes desta rodada.
            lote.armarAviso()
            let antigas = lote.travaDoRetrato.withLock { lote.minhas.sorted() }
            return try Nucleo.json(Recriar(ordens: 0, antigas: antigas))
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
        let folga = pedido["folga"]?.doubleValue.flatMap { Int(exactly: $0) }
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
            let antigas = pedido["antigas"]?.boolValue ?? false
            return try lote.passoComErro(segredo: segredo) {
                await $0.confirmarCriacao(segredo.valor.0, digitada: segredo.valor.1, folga: folga, mostrado: mostrado,
                                          aceitos: aceitos, duas: duas, antigas: antigas)
            }
        }
    }

    /// A tela do lote aberta, da carteira escolhida. A de outra carteira (o dono trocou no meio) nao responde por esta.
    private static func daVez(_ pedido: JSONValue) throws -> RenovacaoEmLote {
        guard let lote = trava.withLock({ atual }), !lote.travaDoRetrato.withLock({ lote.fechado }),
              Sessao.shared.metadata.selectedWalletID == lote.carteiraID else { throw Nucleo.Falha(erro: "troca.semOrdem") }
        // Auditoria F7: o pedido de outra tela do lote (o id dela) nunca fala por esta.
        if let pedida = pedido["id"]?.stringValue, !pedida.isEmpty, pedida != lote.id.uuidString { throw Nucleo.Falha(erro: "troca.semOrdem") }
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
        Renovacoes.soltarDoLote(Array(lote.tomadas), dono: lote.id)
        lote.esvaziar()
    }

    /// Auditoria P3: o app travou. O lote fecha na hora (sem esperar o passo: a leitura da prova para na passada seguinte, e o
    /// condutor confere a sessao antes de cada envio), a credencial que sobrou sai zerada, e os planos montados e nao assinados
    /// saem da memoria quando nenhum passo esta em curso.
    static func fecharAoTravar() {
        guard let lote = trava.withLock({ () -> RenovacaoEmLote? in defer { atual = nil }; return atual }) else { return }
        lote.travaDoRetrato.withLock {
            lote.parar = true
            lote.fechado = true
        }
        _ = lote.confirmacao.encerrar()
        // Re-auditoria R4: com um passo em curso, as trocas so voltam quando ele termina (`soltarSeFechou`).
        guard lote.travaDoPasso.try() else { return }
        defer { lote.travaDoPasso.unlock() }
        Renovacoes.soltarDoLote(Array(lote.travaDoRetrato.withLock { lote.tomadas }), dono: lote.id)
        lote.esvaziar()
    }

    /// api-kit 23, Info: a rodada fechada esvazia a memoria (os planos montados, as filas). Chamar com o passo travado.
    private func esvaziar() {
        pararAquecimento()
        paradas = [:]
        cancelamento = nil
        reenvio = nil
        criacoes = [:]
        resto = [:]
        fila = [:]
        prontasGuardadas = [:]
        gemeasGuardadas = [:]
        cowPendente = [:]
        uidsDoReenvio = [:]
        travaDoRetrato.withLock { salvas = [] }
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

    // MARK: O aviso persistente (re-auditoria R1)

    /// Arma "Falta criar a ordem nova" (o aviso gravado da edicao de uma ordem, `VigiaDeOrdens.marcarEdicaoPendente`) para
    /// cada troca pendente desta rodada (`antigas` nil: as `minhas`), daqui a 3 minutos. So na carteira sem passphrase: nada
    /// da passphrase e gravado, e o aviso nao diz valor, ativo nem endereco.
    private func armarAviso(antigas: Set<String>? = nil) {
        guard let carteira = Sessao.shared.metadata.wallets.first(where: { $0.id == carteiraID }), !carteira.hasPassphrase else { return }
        let (alvo, jaArmadas) = antigas.map { ($0, travaDoRetrato.withLock { avisosArmados }) }
            ?? travaDoRetrato.withLock { (minhas.union(salvas), avisosArmados) }
        guard !alvo.isEmpty else { return }
        let em = Date().addingTimeInterval(180), epoca = Vigias.epocaAgora
        var armadas: [String] = []
        for registro in LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteiraID) {
            guard let antiga = registro.replacement?.oldOrderID, alvo.contains(antiga.lowercased()) else { continue }
            // Re-auditoria (info a): o aviso que outra tela armou (a troca de uma ordem) nao e deste lote: nem a hora dele muda,
            // nem o desarmar do lote o tira.
            if !jaArmadas.contains(antiga.lowercased()), VigiaDeOrdens.temEdicaoPendente(antiga: antiga) { continue }
            VigiaDeOrdens.marcarEdicaoPendente(antiga: antiga, em: em, epoca: epoca)
            armadas.append(antiga.lowercased())
        }
        travaDoRetrato.withLock { avisosArmados.formUnion(armadas) }
    }

    /// Tira os avisos que esta rodada armou (a volta a frente com a tela aberta, ou o fechar sem nada pendente).
    private func desarmarAviso() {
        let armadas = travaDoRetrato.withLock { () -> Set<String> in defer { avisosArmados = [] }; return avisosArmados }
        for antiga in armadas { VigiaDeOrdens.desmarcarEdicaoPendente(antiga: antiga) }
    }

    /// `Sessao.foiParaSegundoPlano`: o lote aberto, com um envio em curso ou uma troca desta rodada pendente, arma o aviso.
    static func armarAvisoNoFundo() {
        guard let lote = trava.withLock({ atual }), !lote.travaDoRetrato.withLock({ lote.fechado }) else { return }
        guard lote.travaDoRetrato.withLock({ lote.emEnvio }) || lote.temPendente() else { return }
        lote.armarAviso()
    }

    /// `Sessao.voltouAoPrimeiroPlano` (destravado): a tela do lote esta aberta de novo, o aviso que ela armou sai.
    static func desarmarAvisoNaVolta() {
        guard let lote = trava.withLock({ atual }), !lote.travaDoRetrato.withLock({ lote.fechado }) else { return }
        // Bug hunt 12: a volta conta como contato da tela (o Android parou o sinal de 30 s no fundo; a volta antes dele chegar
        // nao fecha o lote por "sem tela").
        lote.travaDoRetrato.withLock { lote.ultimoContato = Date() }
        lote.desarmarAviso()
    }

    /// api-kit 23, M2: a tela aberta, o app destravado, a carteira e a epoca do inicio do passo.
    private func podeSeguir() -> Bool {
        let (aberto, epoca) = travaDoRetrato.withLock { (!fechado, epocaDoPasso) }
        return aberto && Sessao.shared.fase == .unlocked && Sessao.shared.metadata.selectedWalletID == carteiraID
            && epoca != nil && Sessao.shared.epocaAtual == epoca
    }

    /// A leitura da prova para na passada seguinte (a tela vai fechar).
    private func pararJa() { travaDoRetrato.withLock { parar = true } }

    /// Um passo, com a tela "ocupada" ate ele terminar. Outro passo em curso (o toque repetido): nada novo, so o retrato.
    private func passo(_ corpo: @escaping @Sendable (RenovacaoEmLote) async -> Tela) throws -> Data {
        guard travaDoPasso.try() else { return try Nucleo.json(retrato()) }
        defer { travaDoPasso.unlock() }
        let epoca = Sessao.shared.fase == .unlocked ? Sessao.shared.epocaAtual : nil
        travaDoRetrato.withLock { ocupado = true; nota = nil; parar = false; epocaDoPasso = epoca }
        // M3 (17/12/2026): o passo do lote nao espera o intervalo da troca (a excecao aceita), mas conta como trafego da carteira
        // dele: a carteira com passphrase aberta no meio espera ele terminar (ate 10 s) e mais 1,5 s.
        let contada = IntervaloDaTroca.shared.contar(carteira: carteiraID)
        defer { IntervaloDaTroca.shared.terminou(contada) }
        let tela = (try? esperar { await corpo(self) }) ?? .falhou(Textos.t("Não foi possível montar agora. Tente de novo."))
        travaDoRetrato.withLock { self.tela = tela; ocupado = false; ultimoContato = Date() }
        // 17/12/2026 (a ordem nas duas parada em "4 de 4" no Android): o fim do passo vai a tela tambem por evento, e nao so pela
        // resposta, que a tela perde se o pedido dela foi cancelado no meio.
        emitir()
        soltarSeAcabou(tela)
        soltarSeFechou()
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
        let epoca = Sessao.shared.fase == .unlocked ? Sessao.shared.epocaAtual : nil
        travaDoRetrato.withLock { ocupado = true; nota = nil; parar = false; epocaDoPasso = epoca }
        // M3 (17/12/2026): o passo do lote nao espera o intervalo da troca (a excecao aceita), mas conta como trafego da carteira
        // dele: a carteira com passphrase aberta no meio espera ele terminar (ate 10 s) e mais 1,5 s.
        let contada = IntervaloDaTroca.shared.contar(carteira: carteiraID)
        defer { IntervaloDaTroca.shared.terminou(contada) }
        let resultado = (try? esperar { Embrulho(await corpo(self)) })?.valor
            ?? (.falhou(Textos.t("Não foi possível montar agora. Tente de novo.")), nil)
        travaDoRetrato.withLock { tela = resultado.0; ocupado = false; ultimoContato = Date() }
        emitir()
        soltarSeAcabou(resultado.0)
        soltarSeFechou()
        if let erro = resultado.1 { throw erro }
        return try Nucleo.json(retrato())
    }

    /// A tela saiu: as trocas deste lote voltam para a pergunta de sempre. Espera o passo em curso terminar (o envio nao para
    /// no meio; a leitura da prova para na passada seguinte).
    private func fechar() {
        travaDoPasso.lock()
        defer { travaDoPasso.unlock() }
        travaDoRetrato.withLock { fechado = true }
        Renovacoes.soltarDoLote(Array(tomadas), dono: id)
        esvaziar()
        // Re-auditoria R1 e N2: fechar sem nada desta rodada pendente tira o aviso que ela armou; travado (os metadados vazios)
        // nao se sabe, e o aviso fica.
        if Sessao.shared.fase == .unlocked, Sessao.shared.metadata.wallets.contains(where: { $0.id == carteiraID }), !temPendente() {
            desarmarAviso()
        }
    }

    /// Pentest de 15/12/2026, M2: o lote que acabou (o resumo, a falha) solta as trocas na hora, com a tela ainda aberta. O
    /// "Tentar de novo" do resumo toma de novo as desta rodada (`minhas`). Chamar dentro do passo.
    private func soltarSeAcabou(_ tela: Tela) {
        switch tela {
        case .resumo, .falhou:
            Renovacoes.soltarDoLote(Array(tomadas), dono: id)
            travaDoRetrato.withLock { tomadas = [] }
        default: break
        }
    }

    /// Re-auditoria R4: o travar fechou o lote no meio do passo: as trocas so voltam agora, com o passo terminado.
    private func soltarSeFechou() {
        guard travaDoRetrato.withLock({ fechado }) else { return }
        Renovacoes.soltarDoLote(Array(travaDoRetrato.withLock { tomadas }), dono: id)
        esvaziar()
    }

    /// As trocas que a tela toma da pergunta de sempre. Todas voltam ao fechar.
    private func tomar(_ ids: [String]) {
        travaDoRetrato.withLock {
            tomadas.formUnion(ids.map { $0.lowercased() })
            minhas.formUnion(ids.map { $0.lowercased() })
        }
        Renovacoes.tomarParaOLote(ids, dono: id)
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
                RedeDaCriacao(id: cadeia.id, nome: cadeia.name,
                              ordens: (0..<3).map { j in
                                  var linha = nova(j, cadeia, venue: j == 0 ? .both : .cow)
                                  linha.valeAte = Date().addingTimeInterval(30 * 86_400).timeIntervalSince1970 * 1000
                                  return OrdemNova(linha: linha, abaixo: false, avisos: [],
                                                   autorizacoes: j == 0 ? [Textos.t("Autorizado a gastar") + ": 150 USDC · 1inch"] : [])
                              },
                              novas: contas[i] - 1, mais: 0, transacoes: i == 0 ? 2 : 1, taxa: "0.0004 " + cadeia.nativeSymbol)
            }
            tela = .criar(Criacao(redes: redesDaCriacao, aceitePreco: nil, abaixo: [], aceiteDuas: nil, deFora: [], esperando: 0, novas: 51, mais: 0,
                                  plano: "demo", vez: 0))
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
                RedeDoResumo(id: c.id, nome: c.name, canceladas: contas[i], recriadas: falhou && i == 3 ? contas[i] - 2 : contas[i] - 1,
                             esperando: falhou && i == 4 ? 2 : 0)
            }
            let recriadasDemo = redesDoResumo.reduce(0) { $0 + $1.recriadas }
            tela = .resumo(Resumo(estado: falhou ? "parcial" : "ok", recriadas: recriadasDemo, total: falhou ? recriadasDemo + 1 : recriadasDemo,
                                  canceladas: contas.reduce(0, +), ficaram: 10, esperando: 0, redes: redesDoResumo, criadas: criadasDemo,
                                  falhas: falhasDemo, adotadas: 0, adotadasCriadas: 0, podeTentarDeNovo: falhou))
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
