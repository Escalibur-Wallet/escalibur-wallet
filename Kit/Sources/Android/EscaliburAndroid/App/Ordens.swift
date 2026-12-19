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
    /// Uma leitura desta carteira ja terminou, mesmo a que falhou de todo (14/12/2026): ate la a troca e a ponte mostram
    /// "lendo ordens abertas" com o botao desligado; depois, nunca prendem o dono.
    private var lidaUmaVez = false
    /// Pentest de 15/12/2026, M3 (o `OpenOrdersBook` do iOS): a hora da ultima leitura, e desde quando cada rede nao responde
    /// (a lista dela ficou com a ultima conhecida). A rede da venda sem resposta ha menos de `graca` segura o botao e gira o
    /// indicador; passado isso, o botao liga com a nota de que as ordens nao foram lidas (nunca prende o dono).
    private var lidaEm: Date?
    private var naoLidasDesde: [String: Date] = [:]
    /// L7 (como no iOS): as redes em que a lista da 1inch desta carteira ja respondeu nesta sessao.
    private var umInchListadas = Set<String>()
    /// A ultima vez que uma tela perguntou (`lerSeFaltar`): a nova tentativa de 5 em 5 s so continua com alguem olhando.
    private var ultimoPedido = Date.distantPast
    static let graca: TimeInterval = 20
    static let tentarDeNovoEm: TimeInterval = 5
    static let lerDeNovoEm: TimeInterval = 120
    /// Leituras em curso (a da lista, ou a do `lerSeFaltar`), e se a do `lerSeFaltar` ja esta esperando.
    private var lendoAgora = 0
    private var lendoSozinha = false
    /// L-3 (17/12/2026): cada leitura ganha um numero na hora em que COMECA; `numeroDaLista` e o da leitura que gravou a lista
    /// de agora, e `inicioDaLista` quando ela comecou. A conferencia da ordem igual so vale com uma lista de uma leitura que
    /// comecou depois de ela ser pedida (ou depois do ultimo envio desta carteira).
    private var proximaLeitura = 0
    private var numeroDaLista = -1
    private var inicioDaLista: Date?
    /// L-3: o ultimo envio de cada carteira (comeco e fim de `transmitir`).
    private var ultimoEnvio: [UUID: Date] = [:]
    private var falha: String?
    /// Cancelamento enviado e ainda listado pela rede: id da ordem e quando foi enviado.
    private var cancelando: [String: Date] = [:]
    /// As que sairam da lista nesta visita, com o andamento final.
    private var terminadas: [(ordem: OpenOrder, andamento: OrderProgress)] = []
    /// Redes que nao responderam na ultima leitura (as outras continuam na lista).
    private var semResposta: [Chain] = []
    /// A lista da 1inch nao respondeu na ultima leitura: as ordens dela assinadas fora deste aparelho podem faltar.
    private var umInchSemRespostaAgora = false
    /// Build 28 (FIX 4 do Kit, como no iOS): as redes cuja lista da 1inch falhou na ultima leitura.
    private var umInchFalhouAgora = Set<String>()
    /// Auditoria de 17/12/2026, M3 (como no iOS): as redes que responderam na ultima leitura (a desligada nao e lida), e as
    /// trocas soltas com parte na 1inch cuja faixa foi lida fechada nas duas fontes (`oneInchSlotStateStrict`).
    private var redesLidasAgora = Set<String>()
    private var faixasFechadas = Set<String>()
    /// As ordens assinadas que a CoW disse ter recusado: a lista dela nao as mostra, e o cancelamento
    /// na cadeia precisa delas (auditoria de 03/11/2026).
    private var assinadas: [String: OpenOrder] = [:]

    private init() {}

    // MARK: O que a troca consulta

    /// A primeira leitura das ordens da carteira em uso ja terminou (o `loaded(for:)` do iOS, 14/12/2026).
    func lida() -> Bool {
        trava.withLock { carteiraID == Sessao.shared.metadata.selectedWallet?.id && lidaUmaVez }
    }

    /// Auditoria 3 do Kit (17/12/2026), M-B: as redes desta carteira cuja ultima leitura nao trouxe a lista inteira, com o
    /// motivo: a rede que nao respondeu (a lista da CoW pela metade, `CoWOwnerListIncomplete`, chega aqui como falha da rede) e
    /// a rede em que a carteira usa a 1inch e a lista dela nao veio inteira agora (`OneInchOwnerListIncomplete` chega como
    /// `oneInchListFailed`). A lista de ordens mostra nelas o "nao deu para ler" de sempre; o "Renovar todas" nao comeca.
    func listasIncompletas(carteira: WalletMeta) -> [String: String] {
        let usaUmInch = carteira.oneInchChains ?? []
        return trava.withLock {
            guard carteiraID == carteira.id, lidaUmaVez else { return [:] }
            var saida: [String: String] = [:]
            for rede in naoLidasDesde.keys {
                saida[rede] = umInchFalhouAgora.contains(rede) ? DualLimitTexts.oneInchListFailed
                    : Textos.t("Não foi possível ler as ordens agora. Tente de novo.")
            }
            for rede in umInchFalhouAgora where usaUmInch.contains(rede) && saida[rede] == nil { saida[rede] = DualLimitTexts.oneInchListFailed }
            return saida
        }
    }

    /// M3 (o `ordersPending` do iOS): o livre desta rede ainda pode estar errado: a primeira leitura nao terminou, ou a ultima
    /// leitura desta rede falhou ha menos de `graca`. O botao espera e a linha do saldo gira.
    func pendente(rede: String?, agora: Date = Date()) -> Bool {
        trava.withLock {
            guard carteiraID == Sessao.shared.metadata.selectedWallet?.id, lidaUmaVez else { return true }
            guard let rede, let desde = naoLidasDesde[rede] else { return false }
            return agora.timeIntervalSince(desde) < Self.graca
        }
    }

    /// M3 (o `ordersUnread` do iOS): a leitura desta rede falha ha `graca` ou mais: o botao liga, com a nota.
    func naoLida(rede: String?, agora: Date = Date()) -> Bool {
        trava.withLock {
            guard carteiraID == Sessao.shared.metadata.selectedWallet?.id, lidaUmaVez, let rede, let desde = naoLidasDesde[rede] else { return false }
            return agora.timeIntervalSince(desde) >= Self.graca
        }
    }

    /// M3: a nota do rodape da troca e da ponte com as ordens da rede da venda sem leitura (o texto do iOS).
    func notaSemLeitura(rede: String?) -> String? {
        naoLida(rede: rede) ? Textos.t("Não foi possível ler as ordens agora. Tente de novo.") : nil
    }

    /// Chamar com a trava. M3: a leitura que terminou (`naoLidas`: as redes que nao responderam, ou cuja lista da 1inch nunca
    /// respondeu): cada uma guarda desde quando falha.
    private func anotarLeitura(naoLidas: Set<String>, agora: Date = Date()) {
        lidaEm = agora
        let antes = naoLidasDesde
        naoLidasDesde = Dictionary(uniqueKeysWithValues: naoLidas.map { ($0, antes[$0] ?? agora) })
    }

    /// Chamar com a trava. M3 (o `readDue` do iOS): sem leitura, com a leitura velha, ou com uma rede sem resposta (a cada
    /// `tentarDeNovoEm`).
    private func leituraDevida(agora: Date = Date()) -> Bool {
        guard carteiraID == Sessao.shared.metadata.selectedWallet?.id, lidaUmaVez, let lidaEm else { return true }
        let idade = agora.timeIntervalSince(lidaEm)
        if idade >= Self.lerDeNovoEm || idade < 0 { return true }
        return !naoLidasDesde.isEmpty && idade >= Self.tentarDeNovoEm
    }

    /// Onde a lista de ordens nao esta na tela (a ponte, a edicao retomada), a primeira leitura da carteira em uso sai daqui,
    /// em segundo plano, um instante depois, para a da lista sair antes; com uma leitura em curso, espera por ela. O fim dela
    /// refaz o retrato da troca e da ponte (`avisarSeMudou`). O retrato da troca e o da ponte chamam a cada montagem
    /// (14/12/2026).
    func lerSeFaltar() {
        let sair = trava.withLock { () -> Bool in
            ultimoPedido = Date()
            guard leituraDevida() || !naoLidasDesde.isEmpty, !lendoSozinha else { return true }
            lendoSozinha = true
            return false
        }
        guard !sair else { return }
        Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            // M3 (o `readOrdersIfNeeded` do iOS): de novo a cada 5 s enquanto uma rede nao responde e uma tela ainda pergunta
            // (a troca e a ponte chamam a cada retrato). A troca e a ponte refazem o retrato a cada volta: o botao liga quando a
            // graca de 20 s passa, com a nota.
            while true {
                while trava.withLock({ lendoAgora > 0 }) { try? await Task.sleep(nanoseconds: 300_000_000) }
                if trava.withLock({ leituraDevida() }) { await ler(inicial: false) }
                let seguir = trava.withLock { !naoLidasDesde.isEmpty && Date().timeIntervalSince(ultimoPedido) < 30 }
                Troca.aba.avisar()
                Ponte.shared.avisar()
                guard seguir else { break }
                try? await Task.sleep(nanoseconds: UInt64(Self.tentarDeNovoEm * 1_000_000_000))
            }
            trava.withLock { lendoSozinha = false }
        }
    }

    /// O preso de cada ativo vendido (rede|ativo), pela regra do `SignedOrders.locked`, e se ja houve leitura: o que a troca
    /// e a ponte mostram. Chamar com a trava.
    private func presos() -> (lida: Bool, porAtivo: [String: BigUInt]) {
        let lista = ordens ?? []
        var porAtivo = [String: BigUInt]()
        for ordem in lista {
            let chave = "\(ordem.chain.id)|\(ordem.sellAssetID.lowercased())"
            guard porAtivo[chave] == nil else { continue }
            porAtivo[chave] = SignedOrders.locked(lista, assetID: ordem.sellAssetID, chainID: ordem.chain.id)
        }
        return (lidaUmaVez, porAtivo.filter { !$0.value.isZero })
    }

    /// A leitura mudou o que esta preso (ou terminou a primeira): a troca da aba e a ponte refazem o retrato, com o livre e o
    /// "passou" novos. Antes eles ficavam com a conta de quando o retrato foi montado, e o formulario da ordem limite podia
    /// mostrar o saldo inteiro depois de as ordens chegarem (14/12/2026). Fora da trava: o retrato consulta o livro.
    private func avisarSeMudou(_ antes: (lida: Bool, porAtivo: [String: BigUInt])) {
        let agora = trava.withLock { presos() }
        guard agora.lida != antes.lida || agora.porAtivo != antes.porAtivo else { return }
        Troca.aba.avisar()
        Ponte.shared.avisar()
    }

    /// O que ainda falta vender nas ordens abertas que vendem este ativo (as com cancelamento
    /// enviado contam ate a rede confirmar: ate la elas ainda executam).
    func travado(_ ativo: Asset) -> BigUInt {
        let id = ativo.id.lowercased()
        return trava.withLock {
            guard carteiraID == Sessao.shared.metadata.selectedWallet?.id else { return BigUInt() }
            // A guardada que o livro recusou de vez nao conta (`SignedOrders.locked`, o mesmo do iOS).
            return SignedOrders.locked(ordens ?? [], assetID: id, chainID: ativo.chainID)
        }
    }

    /// A transacao do cancelamento na cadeia de cada ordem marcada, e a rede dela (o `cancelTransactions`
    /// do iOS, terceira passada da auditoria de 03/11/2026).
    /// A carteira vai junto (sweep da M-1, 17/12/2026): a leitura da lista de outra carteira (a com passphrase) nao pergunta a
    /// rede pelas transacoes desta.
    private var transacoesDeCancelamento: [String: (transacao: String, rede: Chain, carteira: UUID?)] = [:]

    /// L5 (17/12/2026): de que carteira e cada cancelamento marcado (tambem o fora da cadeia, sem transacao).
    private var donoDoCancelamento: [String: UUID] = [:]

    func marcarCancelando(_ id: String, transacao: String? = nil, rede: Chain? = nil, carteira: UUID? = nil) {
        let dona = carteira ?? Sessao.shared.metadata.selectedWalletID
        trava.withLock {
            cancelando[id] = Date()
            donoDoCancelamento[id] = dona
            if let transacao, let rede { transacoesDeCancelamento[id] = (transacao, rede, dona) }
        }
    }

    /// Build 28, A5: o cancelamento desta ordem saiu ha menos de 10 minutos e ainda confirma.
    func estaCancelando(_ id: String) -> Bool { trava.withLock { cancelandoAgora(id) || cancelandoAgora(id.lowercased()) } }

    /// O cancelamento falhou na rede: a ordem continua viva e volta a aparecer.
    func desmarcarCancelando(_ id: String) {
        trava.withLock {
            // Build 28: a UID que o Kit devolve pode vir em outra caixa que a marca (bug hunt 9): qualquer caixa sai.
            for chave in Set(cancelando.keys).union(transacoesDeCancelamento.keys).union(donoDoCancelamento.keys)
            where chave.lowercased() == id.lowercased() {
                cancelando[chave] = nil
                transacoesDeCancelamento[chave] = nil
                donoDoCancelamento[chave] = nil
            }
        }
    }

    /// O resultado dos cancelamentos na cadeia ainda marcados: o que falhou desmarca (a ordem volta, com os
    /// avisos, que so saem com o cancelamento confirmado); o confirmado tira os avisos.
    private func conferirCancelamentos(carteira: UUID) async {
        for (id, enviado) in trava.withLock({ transacoesDeCancelamento }) where enviado.carteira == carteira {
            // A carteira mudou no meio: nada mais desta vai a rede.
            guard Sessao.shared.metadata.selectedWalletID == carteira else { return }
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
        return Date().timeIntervalSince(enviado) < Self.janelaDoCancelando
    }

    static let janelaDoCancelando: TimeInterval = 600

    /// L7 (17/12/2026): depois da leitura da lista de `carteira`, sai so o que e DELA e nao esta mais na lista; o das outras fica
    /// (ida e volta A, B, A: o cancelamento em voo de A segue marcado, e um segundo cancelamento nao sai). Qualquer marca com mais
    /// de 10 minutos sai (a de uma carteira que nao volta nao fica para sempre). Chamar com a trava.
    private func podarCancelamentos(carteira: UUID, atuais: Set<String>?) {
        let agora = Date()
        func dela(_ chave: String) -> Bool {
            (donoDoCancelamento[chave] ?? transacoesDeCancelamento[chave]?.carteira) == carteira
        }
        func velha(_ chave: String) -> Bool {
            cancelando[chave].map { agora.timeIntervalSince($0) >= Self.janelaDoCancelando } ?? false
        }
        func fica(_ chave: String) -> Bool {
            !velha(chave) && (atuais.map { !dela(chave) || $0.contains(chave) } ?? true)
        }
        let ficamCancelando = cancelando.filter { fica($0.key) }
        let ficamTransacoes = transacoesDeCancelamento.filter { fica($0.key) }
        cancelando = ficamCancelando
        transacoesDeCancelamento = ficamTransacoes
        donoDoCancelamento = donoDoCancelamento.filter { cancelando[$0.key] != nil || transacoesDeCancelamento[$0.key] != nil }
    }

    /// A gemea da 1inch da linha desta ordem da CoW (as duas numa linha so, `OpenOrderRow.rows`), pela ultima leitura. nil fora
    /// de um par.
    func irmaNaLista(_ ordem: OpenOrder) -> OpenOrder? {
        trava.withLock {
            for linha in OpenOrderRow.rows(ordens ?? []) {
                if case .pair(let cow, let umInch) = linha, cow.id == ordem.id { return umInch }
            }
            return nil
        }
    }

    /// A ordem da lista lida para uma carteira, com a carteira: a edicao fica com ela, e so pela carteira dela cancela e
    /// cria a nova (revisao da decima terceira passada).
    func daLista(_ id: String) -> (ordem: OpenOrder, carteira: UUID)? {
        trava.withLock {
            guard let carteiraID, let ordem = ordens?.first(where: { $0.id == id }) else { return nil }
            return (ordem, carteiraID)
        }
    }

    /// Revisao de 17/12/2026, L4: a lista desta carteira ja respondeu nesta rede (a primeira leitura terminou, e a rede nao esta
    /// entre as sem resposta). So entao a falta de uma ordem igual na lista quer dizer alguma coisa.
    func lidaNaRede(_ rede: String) -> Bool {
        trava.withLock { carteiraID == Sessao.shared.metadata.selectedWallet?.id && lidaUmaVez && naoLidasDesde[rede] == nil }
    }

    /// L4: sem a lista desta rede (o app reaberto que chega a revisao antes da primeira leitura, a rede que nao respondeu), uma
    /// leitura agora (ou a que ja esta em curso), esperada ate `teto`. Devolve se a lista desta rede respondeu. A leitura que
    /// passar do teto continua sozinha, e o fim dela refaz o retrato da troca.
    ///
    /// Revisao de 17/12/2026, L-3: com uma leitura em curso (que pode ter comecado antes da tentativa parada), ou com a lista
    /// de antes do ultimo envio desta carteira, a lista que esta na memoria nao vale: so uma leitura que COMECOU depois desta
    /// chamada, e que leu esta rede, responde. Sem ela ate o teto, falso (a revisao diz que nao deu para conferir).
    func esperarLista(rede: String, teto: TimeInterval) async -> Bool {
        let carteira = Sessao.shared.metadata.selectedWalletID
        let (marco, velha) = trava.withLock { () -> (Int, Bool) in
            let envio = carteira.flatMap { ultimoEnvio[$0] } ?? .distantPast
            let antesDoEnvio = (inicioDaLista ?? .distantPast) <= envio
            return (proximaLeitura, lendoAgora > 0 || antesDoEnvio)
        }
        if !velha, lidaNaRede(rede) { return true }
        Task { await self.ler(inicial: false) }
        let fim = Date().addingTimeInterval(teto)
        while Date() < fim {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if lidaDepois(marco, rede: rede) { return true }
        }
        return lidaDepois(marco, rede: rede)
    }

    /// L-3: a lista de agora e de uma leitura numerada a partir de `marco` (comecou depois dele) e leu esta rede.
    private func lidaDepois(_ marco: Int, rede: String) -> Bool {
        trava.withLock { numeroDaLista >= marco }
            && lidaNaRede(rede)
    }

    /// L-3: um envio desta carteira comecou ou terminou agora: a lista lida antes dele nao conta para a ordem igual.
    func anotarEnvio(carteira: UUID) {
        trava.withLock { ultimoEnvio[carteira] = Date() }
    }

    /// L-7 (17/12/2026, como o iOS): travou ou apagou tudo: nada da lista da ultima carteira fica na memoria (os UIDs trazem o
    /// endereco do dono, tambem o da carteira com passphrase). So fica o de um envio em voo: as assinadas que a CoW recusou e
    /// os cancelamentos marcados, que o envio ainda vai ler ou desmarcar.
    func esquecer(manterEnvioEmVoo: Bool) {
        trava.withLock {
            carteiraID = nil
            ordens = nil
            lidaUmaVez = false
            lidaEm = nil
            naoLidasDesde = [:]
            umInchListadas = []
            falha = nil
            terminadas = []
            semResposta = []
            umInchSemRespostaAgora = false
            umInchFalhouAgora = []
            redesLidasAgora = []
            faixasFechadas = []
            doEnvio = nil
            envioNaoLido = nil
            numeroDaLista = -1
            inicioDaLista = nil
            ultimoEnvio = [:]
            assinadasConferidasEm = nil
            if !manterEnvioEmVoo {
                assinadas = [:]
                cancelando = [:]
                donoDoCancelamento = [:]
                transacoesDeCancelamento = [:]
            }
        }
        travaDasMoedas.withLock { moedasVistas = [:] }
    }

    /// As ordens abertas da carteira em uso, pela ultima leitura (vazio sem leitura).
    func abertas() -> [OpenOrder] {
        trava.withLock { carteiraID == Sessao.shared.metadata.selectedWallet?.id ? ordens ?? [] : [] }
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
    ///
    /// Auditoria 4 de 17/12/2026 (como no iOS, 2b4a2353 e b74998c8): a leitura vale so para a carteira, a rede e o ativo dela
    /// (`chave`); outra chave nao mostra nada dela. `umInchNaoLida`: a lista da 1inch nao respondeu e nunca respondeu nesta
    /// sessao (o reservado pode ser maior). `envioNaoLido`: a chave cuja leitura inteira falhou sem nenhuma certa guardada.
    private var doEnvio: (carteira: UUID, chave: String, ordens: [OpenOrder], umInchNaoLida: Bool)?
    private var envioNaoLido: String?

    struct DoEnvio: Encodable {
        /// O que falta vender nelas, em unidades inteiras do ativo (texto decimal). As com cancelamento
        /// enviado contam ate a rede parar de lista-las: ate la elas ainda executam.
        let reservado: String
        let ordens: [Linha]
        let cancelando: [String]
        /// A leitura inteira falhou, sem nenhuma certa desta carteira, rede e ativo: o reservado nao foi lido.
        var naoLidas = false
        /// A lista da 1inch nao respondeu, e nenhuma dela foi lida nesta sessao: o reservado pode ser maior que o mostrado.
        var umInchNaoLida = false
    }

    private static func chaveDoEnvio(_ carteira: UUID, _ ativo: Asset) -> String {
        "\(carteira.uuidString)|\(ativo.chainID)|\(ativo.id.lowercased())"
    }

    func lerDoEnvio(_ ativo: Asset) async {
        let metadata = Sessao.shared.metadata
        guard let carteira = metadata.selectedWallet, let rede = ativo.chain, let motor = TradeEngines.engine(for: rede), motor.supportsLimitOrders,
              let conta = carteira.account(rede) else { return }
        // Com os registros locais da 1inch e os das gemeas, como a lista de ordens (pentest final de 07/12/2026, como no iOS):
        // sem eles, a ordem da 1inch que a API nao lista ficava fora do reservado do Enviar. So leitura: os registros que
        // voltam nao sao gravados aqui (a lista de ordens grava os dela).
        let gemeas = Self.gemeas().filter { $0.walletID == carteira.id && $0.chainID == rede.id }
        let registros = Self.registrosUmInch().filter { $0.walletID == carteira.id && $0.chainID == rede.id }
        let chave = Self.chaveDoEnvio(carteira.id, ativo)
        // Auditoria 4 de 17/12/2026 (como no iOS): outra carteira, rede ou ativo: o que foi lido antes nao vale para este.
        trava.withLock {
            if let lida = doEnvio, lida.chave != chave { doEnvio = nil }
            if envioNaoLido != chave { envioNaoLido = nil }
        }
        // A 1inch so na conta que ja a usou nesta rede (pentest de 29/11/2026), como no iOS.
        let usaUmInch = carteira.usesOneInch(on: rede)
        // M3 (17/12/2026): o intervalo da troca, com a carteira ainda escolhida.
        let dona = carteira.id
        guard let licenca = await IntervaloDaTroca.shared.licenca(carteira, enquanto: {
            Sessao.shared.fase == .unlocked && Sessao.shared.metadata.selectedWalletID == dona
        }) else { return }
        defer { IntervaloDaTroca.shared.terminou(licenca) }
        guard let leitura = try? await motor.openOrders(account: conta, includeOneInch: usaUmInch, twins: gemeas, oneInchRecords: registros) else {
            // A leitura inteira falhou: com uma certa desta chave guardada, ela fica; sem nenhuma, a tela diz que o reservado nao
            // foi lido (antes ficava zero, calado).
            trava.withLock { if doEnvio?.chave != chave { envioNaoLido = chave } }
            return
        }
        var lidas = leitura.orders
        var umInchNaoLida = false
        let id = ativo.id.lowercased()
        // Como no iOS (b74998c8): a lista da 1inch nao veio (ou nao veio inteira): ficam as ordens da 1inch desta rede que a
        // lista de ordens ou a leitura anterior deste envio conheciam e nao vieram agora, menos as que a rede deu por
        // encerradas. Sem lista da 1inch nenhuma lida nesta sessao, a tela diz que o reservado pode ser maior.
        if leitura.oneInchListFailed {
            let vieram = Set(lidas.map { $0.id.lowercased() })
            let encerradas = Set(leitura.oneInchClosed.map { $0.lowercased() })
            let conhecidas = trava.withLock { () -> [OpenOrder] in
                let daLista = carteiraID == carteira.id ? ordens ?? [] : []
                let daLeituraAnterior = doEnvio.flatMap { $0.chave == chave ? $0.ordens : nil } ?? []
                return daLista + daLeituraAnterior
            }
            var juntadas = Set<String>()
            lidas += conhecidas.filter { ficou in
                let baixo = ficou.id.lowercased()
                return ficou.chain.id == rede.id && ficou.venue == .oneInch && !vieram.contains(baixo) && !encerradas.contains(baixo)
                    && juntadas.insert(baixo).inserted
            }
            umInchNaoLida = usaUmInch && trava.withLock { !umInchListadas.contains(rede.id) }
        } else if usaUmInch {
            trava.withLock { _ = umInchListadas.insert(rede.id) }
        }
        // So as que ainda podem vender (a gemea ja executada aparece na lista de ordens, e nao reserva nada). A executada em
        // parte que o livro ainda lista reserva o resto (`SignedOrders.finishedTwin`, como no iOS).
        let doAtivo = lidas.filter { $0.sellAssetID.lowercased() == id && $0.chain.id == rede.id && !SignedOrders.finishedTwin($0) }
        trava.withLock {
            // A carteira, a rede ou o ativo mudaram durante a leitura: esta nao vale mais.
            guard Sessao.shared.metadata.selectedWalletID == carteira.id else { return }
            doEnvio = (carteira.id, chave, doAtivo, umInchNaoLida)
            if envioNaoLido == chave { envioNaoLido = nil }
        }
    }

    /// Os registros das gemeas: os dos metadados e os que a gravacao recusou, da memoria (`OneInchSigningMemory`, como no
    /// iOS): sem o registro, a da CoW apareceria como uma ordem simples, com o Editar, enquanto a da 1inch vive.
    static func gemeas() -> [DualLimitTwin] {
        OneInchSigningMemory.shared.twins(adding: Sessao.shared.metadata.dualTwins ?? [])
    }

    /// Os registros das ordens da 1inch: os dos metadados e os da memoria.
    static func registrosUmInch() -> [OneInchOrderRecord] {
        OneInchSigningMemory.shared.records(adding: Sessao.shared.metadata.oneInchOrders ?? [])
    }

    /// Os registros que a gravacao recusou vao de novo aos metadados (agora, ou no proximo destravar); o que ja esta la sai
    /// da memoria. A de carteira removida sai sem gravar.
    static func gravarNaoGravados() {
        let pendentes = OneInchSigningMemory.shared.pending()
        guard !pendentes.isEmpty else { return }
        let metadata = Sessao.shared.metadata
        for pendente in pendentes {
            let registro = pendente.signing
            let gravado = metadata.oneInchOrders?.contains { $0.orderHash == registro.record.orderHash } == true
                && (registro.twin == nil || metadata.dualTwins?.contains { $0.id == registro.twin?.id } == true)
            if gravado || !metadata.wallets.contains(where: { $0.id == registro.record.walletID }) {
                OneInchSigningMemory.shared.forget(hash: registro.record.orderHash)
                continue
            }
            let rede = pendente.chain
            Sessao.shared.alterarOuDepois { metadata in
                guard metadata.wallets.contains(where: { $0.id == registro.record.walletID }) else { return }
                Troca.gravarRegistro(registro, rede: rede, em: &metadata)
            }
        }
    }

    func retratoDoEnvio(_ ativo: Asset) -> DoEnvio? {
        let carteira = Sessao.shared.metadata.selectedWallet
        let podeAssinar = carteira?.isWatchOnly == false
        let id = ativo.id.lowercased()
        return trava.withLock {
            guard let carteira else { return nil }
            let chave = Self.chaveDoEnvio(carteira.id, ativo)
            // A leitura inteira falhou sem nenhuma certa guardada desta chave: so a nota (como no iOS).
            if envioNaoLido == chave, doEnvio?.chave != chave {
                return DoEnvio(reservado: "0", ordens: [], cancelando: [], naoLidas: true)
            }
            guard let lidas = doEnvio, lidas.carteira == carteira.id, lidas.chave == chave else { return nil }
            let doAtivo = lidas.ordens.filter { $0.sellAssetID.lowercased() == id && $0.chain.id == ativo.chainID }
            guard !doAtivo.isEmpty || lidas.umInchNaoLida else { return nil }
            return DoEnvio(
                // As gemeas de uma ordem nas duas vendem o mesmo saldo: contam uma vez (`SignedOrders.locked`, o mesmo do
                // "livre" da troca; pedido do dono, 14/12/2026). Antes o envio somava as duas e reservava o dobro.
                reservado: SignedOrders.locked(lidas.ordens, assetID: ativo.id, chainID: ativo.chainID).decimalString,
                ordens: doAtivo.map { linha(.single($0), podeAssinar: podeAssinar) },
                cancelando: doAtivo.map(\.id).filter(cancelandoAgora),
                umInchNaoLida: lidas.umInchNaoLida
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
        let inicioDaLeitura = Date()
        let numeroDaLeitura = trava.withLock { () -> Int in
            lendoAgora += 1
            proximaLeitura += 1
            return proximaLeitura - 1
        }
        defer { trava.withLock { lendoAgora -= 1 } }
        // Sweep da M-1 (17/12/2026): a carteira mudou no meio da leitura: nada mais desta vai a rede (os UIDs trazem o dono). Pela
        // vez da carteira (`Sessao.aindaNa`): tambem a ida e volta (A, B, A) para a leitura de antes.
        guard let vez = Sessao.shared.vez(de: carteira.id) else { return }
        let aindaEla = { Sessao.shared.aindaNa(vez) }
        // De ou para uma carteira com passphrase, o primeiro pedido espera o intervalo da troca (`IntervaloDaTroca`).
        guard let licenca = await IntervaloDaTroca.shared.licenca(carteira, enquanto: aindaEla) else { return }
        defer { IntervaloDaTroca.shared.terminou(licenca) }
        let antes = trava.withLock { () -> [OpenOrder] in
            if carteiraID != carteira.id {
                carteiraID = carteira.id
                numeroDaLista = -1
                inicioDaLista = nil
                ordens = nil
                lidaUmaVez = false
                lidaEm = nil
                naoLidasDesde = [:]
                umInchListadas = []
                terminadas = []
                // L5 da auditoria de 17/12/2026: o cancelamento em voo desta carteira, guardado no travar, fica: sem ele a ordem
                // voltava como aberta e um segundo cancelamento podia sair. So os da carteira (pela transacao anotada).
                // L7: os das outras carteiras tambem ficam (A, B, A), ate a leitura da lista da dona ou os 10 minutos.
                podarCancelamentos(carteira: carteira.id, atuais: nil)
            }
            if inicial {
                terminadas = []
                falha = nil
            }
            return ordens ?? []
        }
        await conferirCancelamentos(carteira: carteira.id)
        // Os registros que a gravacao recusou no envio: mais uma tentativa, e a leitura usa os da memoria ate dar certo.
        Self.gravarNaoGravados()
        // Todas as redes ao mesmo tempo; a que nao responde nao segura as outras. A 1inch so na conta que ja mandou uma ordem a
        // ela nesta rede (pentest de 29/11/2026), como no iOS.
        // Com os registros das gemeas das ordens nas duas (`DualLimitTwin`, como no iOS): o motor liga as duas, roda o vigia
        // e devolve os registros, que voltam aos metadados. O que executou ou fechou vem so da leitura da rede; nada vem do
        // arquivo do segundo plano, como no iOS.
        let gemeas = Self.gemeas()
        let registrosDaUmInch = Self.registrosUmInch()
        var gemeasPorRede = [String: [DualLimitTwin]]()
        var registrosPorRede = [String: [OneInchOrderRecord]]()
        for (rede, _, _) in alvos {
            gemeasPorRede[rede.id] = gemeas.filter { $0.walletID == carteira.id && $0.chainID == rede.id }
            // Os registros locais das ordens da 1inch (revisao de seguranca de 07/12/2026, como no iOS): a linha e o
            // cancelamento na rede sem depender da API da 1inch.
            registrosPorRede[rede.id] = registrosDaUmInch.filter { $0.walletID == carteira.id && $0.chainID == rede.id }
        }
        // L1 da auditoria de 17/12/2026: a carteira conferida de novo depois de `conferirCancelamentos`, antes do lote de leituras.
        guard aindaEla() else { return }
        let resultados = await withTaskGroup(of: (Chain, OpenOrdersRead?).self) { grupo in
            for (rede, motor, conta) in alvos {
                let comUmInch = carteira.usesOneInch(on: rede)
                let daRede = gemeasPorRede[rede.id] ?? []
                let registros = registrosPorRede[rede.id] ?? []
                grupo.addTask { (rede, try? await motor.openOrders(account: conta, includeOneInch: comUmInch, twins: daRede, oneInchRecords: registros)) }
            }
            var saida: [(Chain, OpenOrdersRead?)] = []
            for await resultado in grupo { saida.append(resultado) }
            return saida
        }
        let leituras = resultados.compactMap { rede, lida in lida.map { (rede, $0) } }
        // So os registros das redes que responderam contam como lidos: os outros ficam como estao.
        let gemeasLidas = Set(leituras.flatMap { rede, _ in (gemeasPorRede[rede.id] ?? []).map(\.id) })
        Self.gravarGemeas(lidas: gemeasLidas, novas: leituras.flatMap(\.1.twins))
        VigiaDeOrdens.atualizarGemeas(leituras.flatMap(\.1.twins), epoca: epocaDosAvisos)
        // A ordem nas duas criada por um envio que nao terminou (o app fechado a forca no ultimo passo, 17/12/2026): o vigia do
        // segundo plano passa a acompanhar as gemeas dela tambem. A carteira com passphrase fica de fora, como no envio.
        if !carteira.hasPassphrase { VigiaDeOrdens.acompanharGemeasQueFaltam(leituras.flatMap(\.1.twins), epoca: epocaDosAvisos) }
        // Os registros da 1inch encerrados na rede (ou vencidos) saem; a lista da 1inch que falhou vira a nota, como no iOS.
        Self.gravarRegistrosUmInch(encerrados: leituras.reduce(into: Set<String>()) { $0.formUnion($1.1.oneInchClosed) })
        let umInchSemResposta = leituras.contains { $0.1.oneInchListFailed }
        // A gemea na 1inch nao provadamente encerrada (aberta, executada, ou fechada sem prova), para o aviso de executada da
        // CoW: ele diz que a da 1inch pode ter executado tambem ou ainda valer (revisao de 07/12/2026, como no iOS).
        let umInchAberta = Set(leituras.flatMap(\.1.twins).filter { !$0.oneInchClosedProved }.map { $0.cowUID.lowercased() })
        let responderam = leituras.map { ($0.0, $0.1.orders) }
        let falharam = resultados.filter { $0.1 == nil }.map(\.0)
        guard !responderam.isEmpty || alvos.isEmpty else {
            let antesDoFim = trava.withLock { () -> (lida: Bool, porAtivo: [String: BigUInt]) in
                let antesDoFim = presos()
                if inicial || ordens == nil { falha = Textos.t("Não foi possível ler as ordens agora. Tente de novo.") }
                // Falhou de todo: conta como lida, com a ultima lista conhecida, e a troca nao fica presa (14/12/2026).
                // Pentest de 15/12/2026, M3 (como no iOS): as redes que falharam seguram o botao ate a graca de 20 s, e a
                // leitura tenta de novo a cada 5 s (antes, lida uma vez, nunca mais lia, e o preso nelas contava zero).
                if carteiraID == carteira.id {
                    lidaUmaVez = true
                    anotarLeitura(naoLidas: Set(falharam.map(\.id)))
                }
                return antesDoFim
            }
            avisarSeMudou(antesDoFim)
            return
        }
        let posicao = Dictionary(Chain.all.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { primeiro, _ in primeiro })
        var lidas = responderam.flatMap(\.1)
        // Uma rede que nao respondeu agora fica com o que mostrava.
        let idsQueFalharam = Set(falharam.map(\.id))
        lidas += antes.filter { idsQueFalharam.contains($0.chain.id) }
        // A rede respondeu, mas a lista da 1inch nao: as ordens da 1inch assinadas fora deste aparelho faltam na leitura. As
        // que estavam na lista e nao vieram agora ficam, menos as que a rede deu por encerradas (14/12/2026, como no iOS).
        for (rede, lida) in leituras where lida.oneInchListFailed {
            let vieram = Set(lida.orders.map { $0.id.lowercased() })
            let encerradas = Set(lida.oneInchClosed.map { $0.lowercased() })
            lidas += antes.filter { ficou in
                ficou.chain.id == rede.id && ficou.venue == .oneInch && !vieram.contains(ficou.id.lowercased())
                    && !encerradas.contains(ficou.id.lowercased())
            }
        }
        // As ordens assinadas que a CoW disse ter recusado, ou sem resposta certa: ate vencer ou a cadeia
        // dizer que terminaram, entram como abertas e contam no que esta preso, como no iOS.
        guard aindaEla() else { return }
        await conferirAssinadas(carteira.id, desligadas: desligadas)
        guard aindaEla() else { return }
        lidas = SignedOrders.merged(lidas, records: Sessao.shared.metadata.signedOrders, wallet: carteira.id)
        // A guardada que a CoW recusou de vez (nao negocia o token, e nao tem a ordem): fica na lista, sem prender o saldo.
        lidas = await SignedOrders.markingRefused(lidas)
        lidas = OpenOrder.newestFirst(lidas)
        // A que saiu da lista (numa rede que respondeu) terminou: le o andamento final. Executada
        // ou vencida fica na lista com o resultado; cancelada sai de vez.
        let atuais = Set(lidas.map(\.id))
        let redesQueResponderam = Set(responderam.map(\.0.id))
        let jaTerminadas = trava.withLock { Set(terminadas.map(\.ordem.id)) }
        var novasTerminadas: [(OpenOrder, OrderProgress)] = []
        for saiu in antes where redesQueResponderam.contains(saiu.chain.id) && !atuais.contains(saiu.id) && !jaTerminadas.contains(saiu.id) {
            guard aindaEla() else { return }
            guard let motor = TradeEngines.engine(for: saiu.chain), let conta = carteira.account(saiu.chain) else { continue }
            // A ordem da 1inch que saiu da lista: "Executada" so com o `OrderFilled` dela achado na rede (a faixa fechada
            // sozinha nao diz que executou). Antes ela sumia sem linha: o andamento so aceitava o UID da CoW (pentest final de
            // 07/12/2026, como no iOS). O aviso de executada sai aqui para a ordem so da 1inch, uma vez; a gemea tem o dela.
            if saiu.venue == .oneInch {
                guard let faixa = Troca.faixaUmInch(de: saiu),
                      let andamento = try? await motor.oneInchProgress(saiu, slot: faixa, account: conta), andamento.isFinal else { continue }
                if andamento.state != .cancelled { novasTerminadas.append((saiu, andamento)) }
                if andamento.state == .filled, saiu.siblingID == nil, !carteira.hasPassphrase { VigiaDeOrdens.avisarExecutada(epoca: epocaDosAvisos) }
                continue
            }
            if let andamento = try? await motor.orderProgress(id: saiu.id, account: conta), andamento.isFinal {
                if andamento.state != .cancelled { novasTerminadas.append((saiu, andamento)) }
                VigiaDeOrdens.assentar(saiu.id, executada: andamento.state == .filled, umInchAberta: umInchAberta.contains(saiu.id.lowercased()),
                                       epoca: epocaDosAvisos)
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
        let antesDoFim = trava.withLock { () -> (lida: Bool, porAtivo: [String: BigUInt])? in
            guard carteiraID == carteira.id else { return nil }
            let antesDoFim = presos()
            ordens = lidas
            // A3: as moedas que esta leitura mostrou.
            travaDasMoedas.withLock {
                for ordem in lidas {
                    if let venda = ordem.sell { moedasVistas[Self.chaveDaMoeda(ordem.sellAssetID, rede: ordem.chain.id)] = venda }
                    if let compra = ordem.buy { moedasVistas[Self.chaveDaMoeda(ordem.buyAssetID, rede: ordem.chain.id)] = compra }
                }
            }
            lidaUmaVez = true
            falha = nil
            numeroDaLista = numeroDaLeitura
            inicioDaLista = inicioDaLeitura
            terminadas += novasTerminadas
            semResposta = falharam.sorted { (posicao[$0.id] ?? .max) < (posicao[$1.id] ?? .max) }
            umInchSemRespostaAgora = umInchSemResposta
            umInchFalhouAgora = Set(leituras.filter { $0.1.oneInchListFailed }.map(\.0.id))
            redesLidasAgora = Set(leituras.map(\.0.id)).subtracting(falharam.map(\.id))
            // M3 e L7 (como no iOS): as redes que nao responderam, e a rede em que a carteira usa a 1inch e a lista dela nunca
            // respondeu nesta sessao, contam como nao lidas.
            let usaUmInch = carteira.oneInchChains ?? []
            umInchListadas.formUnion(leituras.filter { !$0.1.oneInchListFailed && usaUmInch.contains($0.0.id) }.map(\.0.id))
            let umInchFaltando = leituras.filter { rede, lida in
                lida.oneInchListFailed && usaUmInch.contains(rede.id) && !umInchListadas.contains(rede.id)
            }.map(\.0.id)
            anotarLeitura(naoLidas: Set(falharam.map(\.id)).union(umInchFaltando))
            podarCancelamentos(carteira: carteira.id, atuais: atuais)
            return antesDoFim
        }
        if let antesDoFim { avisarSeMudou(antesDoFim) }
        guard antesDoFim != nil, aindaEla() else { return }
        await lerFaixasDasSoltas(carteira, vez: vez)
        // A oferta de reduzir ou remover a autorizacao que ficou acima das ordens abertas saiu do app (decisao do dono,
        // 17/12/2026): nenhuma leitura da autorizacao aqui.
        // M4: abrir a lista de ordens tambem confere as trocas em curso (a pergunta vem pela mesma da abertura). Bug hunt 2: sem
        // esperar (a prova de cada troca pode levar segundos); a leitura seguinte da lista ve o que ela achou.
        if Sessao.shared.fase == .unlocked { Task { await Renovacoes.atualizarTrocas() } }
    }

    /// Build 28, A3: as moedas que a lista de ordens mostrou (o token fora da lista tambem), por rede e id. A linha do lote, do
    /// resumo e do cartao das que nao foram renovadas mostra a mesma moeda depois que a ordem sai da lista.
    /// Numa trava propria, que nunca chama outra: a gravacao (`Sessao.alterar`, com a trava da sessao) le daqui sem inverter
    /// a ordem das travas (a da lista le a sessao por dentro).
    private var moedasVistas: [String: Asset] = [:]
    private let travaDasMoedas = NSLock()

    private static func chaveDaMoeda(_ id: String, rede: String) -> String { rede + "|" + id.lowercased() }

    /// A moeda que a lista de ordens mostrou com este id nesta rede, nesta abertura do app.
    static func moedaVista(_ id: String, rede: Chain) -> Asset? {
        shared.travaDasMoedas.withLock { shared.moedasVistas[chaveDaMoeda(id, rede: rede.id)] }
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
        /// "Onde": o livro de cada ordem da linha ("CoW Protocol · 1inch" nas gemeas), como no iOS (`venueRow`). O livro sem
        /// saldo agora vai em cautela.
        let onde: [Livro]
        var podeCancelar: Bool
        var podeEditar: Bool
        let explicacao: String
        /// "Refazer quando vencer" ligado nesta ordem; nil sem prazo ou na rede sem refazer.
        let refazer: Bool?
        /// A ordem assinada que so este aparelho conhece (a CoW disse que recusou, ou nao respondeu):
        /// a tela avisa e so oferece o cancelamento na cadeia.
        let semConfirmacao: Bool
        /// A etiqueta e a frase da guardada (`SignedOrders.keptLabel`, `keptNote`): recusada de vez, ou sem confirmacao.
        var etiquetaDaGuardada: String? = nil
        var notaDaGuardada: String? = nil
        /// A ordem dupla: com quem ela divide a venda, ou que a irma executou primeiro (so com prova na rede).
        let notaDoLivro: String?
        let perdeuParaIrma: Bool
        /// A da CoW vencida pela irma da 1inch: a folha nao oferece editar, e cancelar e a acao principal (como no iOS).
        let cancelarAgora: Bool
        /// As gemeas de uma ordem nas duas numa linha so (pedido do dono, 02/12/2026): o id da da 1inch. A linha e a da CoW.
        let gemea: String?
        /// A da 1inch e as gemeas com o Editar so do "Refazer quando vencer" (`LimitRenewOnlyEdit.onlyRenewNote`, como no iOS):
        /// a nota da folha. nil nas outras (o Editar de sempre, ou nenhum).
        var notaDoEditar: String? = nil
        /// As gemeas: o risco de vender o dobro (`DualLimitTexts.pairNote`), na folha, abaixo do quadro (como no iOS). nil nas
        /// outras.
        var notaDoPar: String? = nil
        /// "Criar também na 1inch" / "Criar também na CoW" (pedido do dono, 14/12/2026): o texto do botao da folha, so na ordem
        /// aberta num livro so que pode ganhar a gemea no outro (`LimitTwinOffer.missingVenue`). nil: sem botao.
        var criarGemea: String? = nil
        /// A ordem so da 1inch que ganharia o botao se a CoW negociar o par: a folha pergunta ao abrir ("ordens.gemea"), e o
        /// botao aparece quando a resposta chega. A lista nao pergunta a CoW por linha.
        var consultarGemea = false
        /// Pentest de 15/12/2026, N1 (como o iOS): a ordem (ou a irma) numa troca em curso, de qualquer tela, ou nas maos do lote:
        /// sem Editar, Renovar, Cancelar e gemea, e a folha diz por que. nil nas outras.
        var notaDaTroca: String? = nil
        /// O ativo comprado: a segunda logo da linha (16/12/2026, a mesma linha do "Renovar todas").
        var compra: Troca.Estado.Ativo? = nil
    }

    struct Livro: Encodable {
        let nome: String
        let semSaldo: Bool
    }

    /// Uma linha do "Renovar todas": a ordem que a renovacao substitui e, nas gemeas, a da 1inch, cancelada antes numa
    /// revisao propria (antes so a da CoW saia, e a da 1inch continuava valendo ao lado das novas).
    struct Renovavel: Encodable {
        let ordem: String
        let cancelarAntes: String?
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
        let renovaveis: [Renovavel]
        let renovarComLivro: Bool
        /// A espera do "Renovar todas", dita antes de comecar (`CancellationWait.notice`), com os minutos das redes das ordens.
        var esperaDeRenovar: String? = nil
        /// "Renovar todas" (16/12/2026, nota 4 do Kit): a faixa fixa no alto da lista, "N ordens canceladas esperando ser
        /// recriadas" com "Criar agora". Relida a cada leitura da lista (de 6 em 6 s com ela na tela).
        var recriar: RenovacaoEmLote.Recriar? = nil
        /// Item 10 da API do Kit: as trocas tiradas sem criar a ordem nova, com o motivo, ate o dono dispensar.
        var soltas: [Solta] = []
        /// Bug hunt 5: quantas trocas em curso desta carteira estao prontas (a prova lida).
        var prontas = 0
        /// Revisao das trocas do Android de 18/12/2026, item 2: quantas trocas presas desta carteira a pergunta do "Desistir"
        /// mostraria agora (`Renovacoes.presasDaCarteira`): a tela pede a pergunta de novo quando a conta muda.
        var presas = 0
    }

    struct Solta: Encodable {
        let id: String
        let titulo: String
        let motivo: String
        /// A3: as duas moedas da linha (logo e simbolo), como a lista de ordens as mostrava.
        var vende: Troca.Estado.Ativo? = nil
        var compra: Troca.Estado.Ativo? = nil
        /// "Criar de novo" (build 27, 17/12/2026, como no iOS): o registro guarda o par, o valor, o minimo, o prazo e os livros,
        /// e as duas moedas sao conhecidas (`Troca.criarDeNovo`).
        var criarDeNovo = false
        /// FIX 4 do Kit: a antiga pode continuar aberta: a nota, e so "Dispensar".
        var confira: String? = nil
    }

    /// A rede e as duas moedas de uma troca solta, como a lista de ordens as resolve. nil: alguma desconhecida, ou nada a vender.
    static func moedasDaSolta(_ solta: TrocaSolta) -> (Chain, Asset, Asset)? {
        let registro = solta.record
        guard !registro.amountIn.isZero, !registro.minimumOut.isZero,
              let rede = Chain.all.first(where: { $0.id == registro.chainID }),
              let vende = moedaDaSolta(registro.sellAssetID, gravada: solta.venda, rede: rede),
              let compra = moedaDaSolta(registro.buyAssetID, gravada: solta.compra, rede: rede)
        else { return nil }
        return (rede, vende, compra)
    }

    /// A moeda de uma troca solta: a gravada com ela (build 28; so com o mesmo id e a mesma rede), senao a que a lista resolve.
    private static func moedaDaSolta(_ id: String, gravada: Asset?, rede: Chain) -> Asset? {
        if let gravada, gravada.id.lowercased() == id.lowercased(), gravada.chain?.id == rede.id { return gravada }
        return RenovacaoEmLote.ativoDoRegistro(id, rede: rede)
    }

    /// As trocas soltas da carteira escolhida (`Metadata.trocasSoltas`), da mais nova para a mais antiga.
    static func soltas() -> [Solta] {
        let metadata = Sessao.shared.metadata
        guard let carteira = metadata.selectedWalletID else { return [] }
        return (metadata.trocasSoltas ?? []).filter { $0.record.walletID == carteira }.sorted { $0.hora > $1.hora }.compactMap { solta in
            let antiga = solta.antiga
            let moedas = moedasDaSolta(solta)
            // FIX 4 do Kit: "Criar de novo" so com a antiga sabidamente fechada; senao, a nota de conferir, e so "Dispensar".
            let fechada = antigaFechada(solta)
            // L4 e L2 do Kit (como no iOS): a da ordem que venceu (sem troca), a encerrada e a ainda aberta (`replacementStillOpen`)
            // ja dizem o que houve no motivo: sem a nota de conferir.
            let jaDiz = solta.record.replacement == nil || solta.oldState == RenewOldOrderState.ended.rawValue
                || solta.oldState == RenewOldOrderState.open.rawValue
            return Solta(id: antiga, titulo: moedas.map { RenovacaoEmLote.tituloDaTroca(solta.record, venda: $0.1, compra: $0.2) } ?? RenovacaoEmLote.tituloDaTroca(solta.record),
                         motivo: solta.motivo, vende: moedas.map { Troca.dto($0.1) }, compra: moedas.map { Troca.dto($0.2) },
                         // F2 da auditoria 8: a troca presa que o dono desistiu nunca tem o "Criar de novo" (`Troca.criarDeNovo`).
                         criarDeNovo: moedas != nil && fechada && solta.desistidaPresa != true,
                         confira: fechada || jaDiz ? nil : Textos.t("Confira em Ordens abertas: a ordem antiga pode continuar aberta."))
        }
    }

    /// Build 28 (FIX 4 do Kit, como no iOS): a antiga de uma troca solta esta sabidamente fechada: o estado gravado diz
    /// cancelada ou encerrada, ou a leitura de agora desta carteira, com a rede lida (e a lista da 1inch, na antiga da 1inch ou
    /// do par), nao mostra nem a antiga nem a irma dela. Senao, "Criar de novo" nao aparece (a antiga pode continuar aberta).
    ///
    /// Auditoria de 17/12/2026, M3 (como no iOS): `.ended` e executada ou vencida: criar de novo venderia uma segunda vez, e o
    /// botao nunca aparece. L2: a antiga lida aberta nas duas fontes (`replacementStillOpen`, `.open`) tambem nao. So `.cancelled`
    /// dispensa a lista. A rede tem de ter respondido nesta leitura; a gemea que fica (`twinOf`) conta como a antiga; e a parte
    /// da 1inch so conta como fora com a faixa dela fechada nas duas fontes, nunca pela lista da 1inch sozinha.
    static func antigaFechada(_ solta: TrocaSolta) -> Bool {
        if solta.oldState == RenewOldOrderState.cancelled.rawValue { return true }
        if solta.oldState == RenewOldOrderState.ended.rawValue || solta.oldState == RenewOldOrderState.open.rawValue { return false }
        let registro = solta.record
        guard let troca = registro.replacement else { return false }
        let ids = Set([troca.oldOrderID, troca.oneInchHash, troca.twinOf].compactMap { $0?.lowercased() })
        let comUmInch = Self.temParteNaUmInch(troca)
        return shared.trava.withLock {
            guard shared.carteiraID == registro.walletID, shared.lidaUmaVez, let lidas = shared.ordens,
                  shared.redesLidasAgora.contains(registro.chainID), shared.naoLidasDesde[registro.chainID] == nil,
                  !(comUmInch && (shared.umInchFalhouAgora.contains(registro.chainID) || !shared.faixasFechadas.contains(solta.antiga)))
            else { return false }
            return !lidas.contains { ordem in
                ordem.chain.id == registro.chainID && (ids.contains(ordem.id.lowercased()) || ids.contains(ordem.siblingID?.lowercased() ?? "\u{0}"))
            }
        }
    }

    private static func temParteNaUmInch(_ troca: LimitRenewal.Replacement) -> Bool {
        troca.oldVenue != .cow || troca.oneInchHash != nil
    }

    /// M3: a faixa da 1inch de cada troca solta com parte na 1inch, lida nas duas fontes (estrita). Aberta, sem resposta, ou sem
    /// a faixa gravada: fica de fora (sem "Criar de novo"). A fechada nao reabre: so as ainda nao vistas fechadas sao lidas.
    /// L2 da auditoria de 17/12/2026: com a `vez` da leitura; outra carteira escolhida no meio, nada mais vai a rede nem e gravado.
    private func lerFaixasDasSoltas(_ carteira: WalletMeta, vez: Sessao.Vez) async {
        let soltas = (Sessao.shared.metadata.trocasSoltas ?? []).filter { $0.record.walletID == carteira.id }
        var fechadas = trava.withLock { faixasFechadas }.intersection(soltas.map(\.antiga))
        for solta in soltas where !fechadas.contains(solta.antiga) {
            guard Sessao.shared.aindaNa(vez) else { return }
            guard let troca = solta.record.replacement, Self.temParteNaUmInch(troca), solta.oldState != RenewOldOrderState.ended.rawValue,
                  solta.oldState != RenewOldOrderState.open.rawValue, let faixa = troca.oneInchSlot,
                  let rede = Chain.all.first(where: { $0.id == solta.record.chainID }), let motor = TradeEngines.engine(for: rede),
                  let conta = carteira.account(rede) else { continue }
            if let estado = try? await motor.oneInchSlotStateStrict(account: conta, slot: faixa), estado != .open { fechadas.insert(solta.antiga) }
        }
        guard Sessao.shared.aindaNa(vez) else { return }
        trava.withLock { if carteiraID == carteira.id { faixasFechadas = fechadas } }
    }

    /// Build 28, A2: "Dispensar todas": as linhas que a tela mostrava, da carteira escolhida.
    static func dispensarSoltas(_ ids: [String]) throws {
        let baixos = Set(ids.map { $0.lowercased() })
        guard !baixos.isEmpty, let carteira = Sessao.shared.metadata.selectedWalletID else { return }
        try Sessao.shared.alterar { metadata in
            metadata.trocasSoltas?.removeAll { $0.record.walletID == carteira && baixos.contains($0.antiga) }
            if metadata.trocasSoltas?.isEmpty == true { metadata.trocasSoltas = nil }
        }
    }

    /// "ordens.dispensarSolta": o dono leu o aviso; sai da lista (gravado).
    static func dispensarSolta(_ id: String) throws {
        try Sessao.shared.alterar { metadata in
            metadata.trocasSoltas?.removeAll { $0.antiga == id.lowercased() }
            if metadata.trocasSoltas?.isEmpty == true { metadata.trocasSoltas = nil }
        }
    }

    /// As da EVM que tem cancelamento na rede, sem as que executaram ou cuja gemea executou, como no iOS.
    static func renovavel(_ ordem: OpenOrder) -> Bool {
        ordem.chain.family == .evm && (ordem.twin == nil || ordem.twin == .bothOpen) && ordem.sources > 0
            && ordem.cancellations.contains(.onchain)
    }

    /// A da CoW de um par no meio de um "Renovar todas": a gemea na 1inch ja foi cancelada pelo dono (com a transacao e a
    /// base guardadas) e a prova ainda nao veio. Ela nao entra na lista do "Renovar todas", mas a renovacao que ja comecou
    /// segue: a prova da 1inch e exigida antes da ordem nova de qualquer jeito.
    static func renovandoPar(_ ordem: OpenOrder) -> Bool {
        ordem.chain.family == .evm && ordem.venue == .cow && ordem.twin == .oneInchClosedChecking && ordem.sources > 0
            && ordem.cancellations.contains(.onchain)
    }

    /// As linhas que o "Renovar todas" refaz: as gemeas sao uma linha so, e a renovacao cancela as duas (como no iOS).
    static func renovaveis(_ ordens: [OpenOrder]) -> [OpenOrderRow] {
        OpenOrderRow.rows(ordens).filter { $0.orders.allSatisfy(renovavel) }
    }

    func retrato() -> Retrato {
        var retrato = retratoSemFaixa()
        // Fora da trava da lista: a faixa le os registros da sessao e a tela do lote.
        retrato.recriar = retrato.podeAssinar ? RenovacaoEmLote.faixa() : nil
        retrato.soltas = Self.soltas()
        // Bug hunt 5: as trocas prontas (a prova lida): a tela pergunta de novo quando a conta muda.
        retrato.prontas = Renovacoes.prontasDaCarteira()
        // Item 2 de 18/12/2026: e as presas, com o "Desistir" ja cabendo. Fora de qualquer trava (a da lista ja saiu acima).
        retrato.presas = Renovacoes.presasDaCarteira()
        return retrato
    }

    private func retratoSemFaixa() -> Retrato {
        let carteira = Sessao.shared.metadata.selectedWallet
        let podeAssinar = carteira?.isWatchOnly == false
        return trava.withLock {
            guard carteiraID == carteira?.id else {
                return Retrato(carregando: true, falha: nil, ordens: [], terminadas: [], semResposta: nil, podeAssinar: podeAssinar,
                               renovaveis: [], renovarComLivro: false)
            }
            let mostradas = (ordens ?? []).filter { !cancelandoAgora($0.id) }
            let renovaveis = Self.renovaveis(mostradas)
            return Retrato(
                carregando: ordens == nil && falha == nil, falha: falha,
                // As gemeas de uma ordem nas duas numa linha so, como no iOS (pedido do dono, 02/12/2026).
                ordens: OpenOrderRow.rows(mostradas).map { linha($0, podeAssinar: podeAssinar) },
                terminadas: terminadas.map { terminada($0.ordem, $0.andamento) },
                semResposta: Self.notaSemResposta(redes: semResposta.isEmpty ? nil
                    : preencher(Textos.t("Sem resposta agora: %@. A lista tenta de novo sozinha."), semResposta.map(\.name).joined(separator: ", ")),
                                                  umInch: umInchSemRespostaAgora),
                podeAssinar: podeAssinar,
                renovaveis: podeAssinar ? renovaveis.map { linha in
                    if case .pair(let cow, let umInch) = linha { return Renovavel(ordem: cow.id, cancelarAntes: umInch.id) }
                    return Renovavel(ordem: linha.lead.id, cancelarAntes: nil)
                } : [],
                renovarComLivro: renovaveis.contains { OneInchProtocol.supports($0.lead.chain) },
                esperaDeRenovar: CancellationWait.notice(chains: renovaveis.map(\.lead.chain))
            )
        }
    }

    /// "ordens.gemea": a folha de uma ordem so da 1inch abriu (`consultarGemea`). Pergunta a CoW se negocia o par (a variante
    /// que diz `nil` sem resposta: sem resposta, sem botao) e devolve a linha de novo, com o "Criar também na CoW" quando cabe.
    /// nil: a ordem saiu da lista, mudou, ou nao e mais da carteira em uso.
    func linhaComGemea(_ id: String) async -> Linha? {
        let carteira = Sessao.shared.metadata.selectedWallet
        let podeAssinar = carteira?.isWatchOnly == false
        guard let (ordem, dona) = daLista(id), dona == carteira?.id,
              LimitTwinOffer.missingVenue(of: ordem, canSign: podeAssinar, cold: false, cowSupport: .open) == .cow,
              let venda = ordem.sell, let compra = ordem.buy, let motor = TradeEngines.engine(for: ordem.chain) else { return nil }
        let suporte = await motor.limitOrderSupportIfAnswered(sell: venda, buy: compra)
        return trava.withLock { () -> Linha? in
            guard carteiraID == dona, !cancelandoAgora(id),
                  let daLinha = OpenOrderRow.rows((ordens ?? []).filter { !cancelandoAgora($0.id) }).first(where: { $0.lead.id == id })
            else { return nil }
            return linha(daLinha, podeAssinar: podeAssinar, suporteDaCoW: suporte)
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

    /// Como no iOS (`OpenOrdersSection.venueNote`): os textos do Kit (`DualLimitTexts`).
    static func notaDoLivro(_ ordem: OpenOrder) -> String? {
        let gemea = DualLimitTexts.note(ordem)
        guard ordem.unfunded else { return gemea }
        return [DualLimitTexts.unfunded, gemea].compactMap { $0 }.joined(separator: " ")
    }

    /// A nota da linha, como no iOS (`OpenOrdersSection.rowNote`): nas gemeas, so o "sem saldo", se algum livro nao cobre
    /// agora. O risco de vender o dobro vai na folha (`notaDoPar`).
    static func notaDaLinha(_ linha: OpenOrderRow) -> String? {
        guard case .pair(let cow, let umInch) = linha else { return notaDoLivro(linha.lead) }
        return cow.unfunded || umInch.unfunded ? DualLimitTexts.unfunded : nil
    }

    /// A ordem que a carteira deixa editar (a linha da lista e o nucleo, `Troca.editar`): confirmada por pelo menos uma fonte, so
    /// da CoW, sem irma na 1inch e sem pedido de cancelar pendente. A carteira que assina e o caminho de cancelamento sao
    /// conferidos por quem chama.
    static func editavel(_ ordem: OpenOrder) -> Bool {
        ordem.sources > 0 && ordem.venue == .cow && ordem.siblingID == nil && !pedeCancelar(ordem)
    }

    /// A da 1inch, ou as gemeas nas duas (`irma`, a da 1inch da mesma linha): o Editar so do "Refazer quando vencer", quando o
    /// interruptor desta ordem pode ser gravado (`LimitRenewOnlyEdit.offersEdit`, as mesmas regras do iOS), na carteira que
    /// assina. Os registros das gemeas e das ordens da 1inch sao os da carteira nesta rede.
    static func soRefazer(_ ordem: OpenOrder, irma: OpenOrder?, carteira: UUID) -> Bool {
        guard LimitRenewOnlyEdit.onlyRenew(ordem, sibling: irma),
              let dona = Sessao.shared.metadata.wallets.first(where: { $0.id == carteira }), !dona.isWatchOnly,
              let conta = dona.account(ordem.chain), maisSeguro(ordem.cancellations) != nil,
              TradeEngines.engine(for: ordem.chain)?.supportsLimitOrders == true,
              let vende = resolver(ordem.sellAssetID, listado: ordem.sell, rede: ordem.chain),
              let compra = resolver(ordem.buyAssetID, listado: ordem.buy, rede: ordem.chain) else { return false }
        return LimitRenewOnlyEdit.offersEdit(order: ordem, sibling: irma, walletID: carteira, account: conta, sell: vende, buy: compra,
                                             twins: gemeas().filter { $0.walletID == carteira && $0.chainID == ordem.chain.id },
                                             oneInchRecords: registrosUmInch().filter { $0.walletID == carteira && $0.chainID == ordem.chain.id })
    }

    /// A outra do par executou e esta ainda vale: o cancelamento e a acao principal, como no iOS.
    static func pedeCancelar(_ ordem: OpenOrder) -> Bool {
        // A gemea da 1inch encerrada fora deste app, sem prova possivel: cancelar esta e o que evita vender o dobro (como no iOS).
        // A faixa da gemea fechada so com o bit 0, sem prova de execucao: o mesmo (ela pode ter executado).
        ordem.twin == .stillValidOnOneInch || ordem.twin == .oneInchFilledCowOpen || ordem.twin == .oneInchClosedUnprovable
            || ordem.twin == .oneInchEndedMaybeFilled
    }

    /// Os registros das gemeas que o motor devolveu, juntos por id aos guardados agora (`DualLimitTwin.afterRead`, como no
    /// iOS): o lido e devolvido e atualizado, o lido e aposentado sai, e o resto fica (uma gemea gravada durante a leitura nao
    /// some). Nada volta de uma carteira removida durante a leitura.
    /// A nota de sem resposta da lista: as redes que nao responderam e, com a 1inch sem responder, o aviso de que ordens dela
    /// assinadas fora deste aparelho podem faltar (o mesmo texto do iOS).
    static func notaSemResposta(redes: String?, umInch: Bool) -> String? {
        let partes = [redes, umInch ? DualLimitTexts.oneInchListFailed : nil].compactMap { $0 }
        return partes.isEmpty ? nil : partes.joined(separator: "\n")
    }

    /// Os registros da 1inch que a leitura mostrou encerrados saem; o resto fica (como no iOS). Os de uma ordem que nunca saiu
    /// do aparelho (`OneInchOrderRecords.neverSent`, 14/12/2026) saem tambem, mesmo sem nada encerrado.
    static func gravarRegistrosUmInch(encerrados: Set<String>) {
        guard !encerrados.isEmpty || (Sessao.shared.metadata.oneInchOrders ?? []).contains(where: { OneInchOrderRecords.neverSent($0) }) else { return }
        Sessao.shared.alterarOuDepois { metadata in
            let antigos = metadata.oneInchOrders ?? []
            let lista = OneInchOrderRecords.afterRead(antigos, closed: encerrados, wallets: Set(metadata.wallets.map(\.id)))
            if lista != antigos { metadata.oneInchOrders = lista.isEmpty ? nil : lista }
        }
    }

    static func gravarGemeas(lidas: Set<String>, novas: [DualLimitTwin]) {
        Sessao.shared.alterarOuDepois { metadata in
            let antigas = metadata.dualTwins ?? []
            let lista = DualLimitTwin.afterRead(antigas, read: lidas, returned: novas, wallets: Set(metadata.wallets.map(\.id)))
            if lista != antigas { metadata.dualTwins = lista.isEmpty ? nil : lista }
        }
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

    /// O livro de uma ordem em "Onde", como no iOS (`OpenOrdersSection.venue`): o sem saldo so conta na EVM.
    static func livro(_ ordem: OpenOrder) -> Livro {
        Livro(nome: ordem.venue == .oneInch ? "1inch" : onde(ordem.chain), semSaldo: ordem.unfunded && ordem.chain.family == .evm)
    }

    static func explicacao(_ via: OpenOrder.Cancellation?) -> String {
        switch via {
        case .onchain?: return Textos.t("A carteira envia uma transação que invalida a ordem de vez, com a taxa da rede. Depois que ela confirmar, a ordem não executa mais, e o que não foi vendido continua na sua carteira.")
        case .offchain?: return Textos.t("A carteira pede à CoW para parar de oferecer a ordem. O que não foi vendido continua na sua carteira.")
        case nil: return Textos.t("Esta ordem não pode ser cancelada pela carteira.")
        }
    }

    /// Chamar com a trava (so le o que nao muda). Nas gemeas, a linha e a da CoW, com os dois livros em "Onde", sem editar
    /// (editar substitui uma ordem so da CoW), e o cancelar pergunta quais.
    /// `suporteDaCoW`: o que a CoW disse do par agora, so na consulta da folha de uma ordem so da 1inch ("ordens.gemea"); nil
    /// na lista (sem resposta, sem o botao da CoW).
    private func linha(_ linhaDaLista: OpenOrderRow, podeAssinar: Bool, suporteDaCoW: LimitOrderPairSupport? = nil) -> Linha {
        var linha = linhaLivre(linhaDaLista, podeAssinar: podeAssinar, suporteDaCoW: suporteDaCoW)
        // Pentest de 15/12/2026, N1: a troca em curso (o registro de qualquer tela, ou o lote vivo) segura a linha inteira.
        let ids = linhaDaLista.orders.flatMap { [$0.id, $0.siblingID].compactMap { $0 } }
        if podeAssinar, Renovacoes.segura(ids: ids) != nil {
            linha.podeCancelar = false
            linha.podeEditar = false
            linha.criarGemea = nil
            linha.consultarGemea = false
            linha.notaDaTroca = Textos.t("Esta ordem está sendo trocada (uma edição ou renovação em curso). Editar, renovar e cancelar voltam quando a troca terminar.")
        }
        return linha
    }

    private func linhaLivre(_ linhaDaLista: OpenOrderRow, podeAssinar: Bool, suporteDaCoW: LimitOrderPairSupport?) -> Linha {
        let ordem = linhaDaLista.lead
        let base = linha(ordem, podeAssinar: podeAssinar)
        // A da 1inch e as gemeas: o Editar so do "Refazer quando vencer", quando o interruptor pode ser gravado (como no iOS).
        let irma: OpenOrder?
        if case .pair(_, let umInch) = linhaDaLista { irma = umInch } else { irma = nil }
        let soRefazer = podeAssinar && !base.semConfirmacao && carteiraID.map { Self.soRefazer(ordem, irma: irma, carteira: $0) } == true
        guard case .pair(_, let umInch) = linhaDaLista else {
            var simples = base.com(soRefazer: soRefazer)
            // A gemea no outro livro (14/12/2026): a da CoW ja na lista; a da 1inch so com a resposta da CoW (a folha pergunta).
            simples.criarGemea = LimitTwinOffer.missingVenue(of: ordem, canSign: podeAssinar, cold: false, cowSupport: suporteDaCoW)
                .flatMap(LimitTwinOffer.title(for:))
            simples.consultarGemea = LimitTwinOffer.missingVenue(of: ordem, canSign: podeAssinar, cold: false, cowSupport: .open) == .cow
            return simples
        }
        return Linha(
            id: base.id, rede: base.rede, redeNome: base.redeNome, redeCoingecko: base.redeCoingecko, vende: base.vende,
            titulo: base.titulo, tituloCurto: base.tituloCurto, detalhe: base.detalhe, porNoMinimo: base.porNoMinimo,
            preco: base.preco, precoCurto: base.precoCurto, vence: base.vence, fracao: base.fracao, recebido: base.recebido,
            falta: base.falta, criada: base.criada, onde: linhaDaLista.orders.map(Self.livro),
            podeCancelar: base.podeCancelar && Self.maisSeguro(umInch.cancellations) != nil,
            // Editar as gemeas muda so o "Refazer quando vencer" (`LimitRenewOnlyEdit`): o valor, o preco e o prazo pedem
            // cancelar e criar de novo (a edicao de sempre substitui so uma ordem da CoW).
            podeEditar: soRefazer && base.podeCancelar && Self.maisSeguro(umInch.cancellations) != nil,
            // Duas revisoes, a da 1inch so na rede e com taxa: o popup de cancelar diz isso, como no iOS.
            explicacao: DualLimitTexts.cancelPairExplanation,
            refazer: base.refazer.map { $0 || Renovacoes.renova(umInch.id) },
            semConfirmacao: base.semConfirmacao, notaDoLivro: Self.notaDaLinha(linhaDaLista), perdeuParaIrma: false,
            cancelarAgora: false, gemea: umInch.id,
            notaDoEditar: soRefazer && base.podeCancelar && Self.maisSeguro(umInch.cancellations) != nil ? LimitRenewOnlyEdit.onlyRenewNote : nil,
            notaDoPar: DualLimitTexts.pairNote, compra: base.compra
        )
    }

    private func linha(_ ordem: OpenOrder, podeAssinar: Bool) -> Linha {
        let vende = Self.resolver(ordem.sellAssetID, listado: ordem.sell, rede: ordem.chain)
        let compra = Self.resolver(ordem.buyAssetID, listado: ordem.buy, rede: ordem.chain)
        // O alto da folha, com os dois do mesmo lado (`OpenOrder.headline`, caca de bugs de 19/12/2026, como no iOS): o total
        // com o minimo inteiro. c-206 (info): a linha da lista tambem, sem nada recebido; com algo recebido, o total, com o que
        // falta vender embaixo ("Recebido…, falta vender…"), como no iOS.
        let alto = ordem.headline
        let recebido = ordem.receivedBuy.flatMap { $0.isZero ? nil : Self.quantia($0, compra) }
        let total = Self.quantia(recebido == nil ? alto.sell : ordem.totalSell ?? ordem.remainingSell, vende)
        let porNoMinimo = preencher(Textos.t("por no mínimo %@"), Self.quantia(alto.minimumBuy, compra))
        let falta = Self.quantia(ordem.remainingSell, vende)
        let via = Self.maisSeguro(ordem.cancellations)
        let precos = Self.preco(ordem, vende: vende, compra: compra)
        return Linha(
            id: ordem.id, rede: ordem.chain.id, redeNome: ordem.chain.name, redeCoingecko: ordem.chain.coingeckoID,
            vende: vende.map(Troca.dto), titulo: preencher(Textos.t("Vende %@ na %@"), total, ordem.chain.name),
            tituloCurto: preencher(Textos.t("Vende %@"), Self.quantia(alto.sell, vende)),
            detalhe: recebido.map { preencher(Textos.t("Recebido %@, falta vender %@"), $0, falta) } ?? porNoMinimo,
            porNoMinimo: porNoMinimo, preco: precos?.linha,
            precoCurto: precos?.curto,
            vence: ordem.expiresAt.map { $0.timeIntervalSince1970 * 1000 }, fracao: ordem.filledFraction,
            recebido: recebido, falta: recebido == nil ? nil : falta, criada: ordem.createdAt.map { $0.timeIntervalSince1970 * 1000 },
            // Cancelar nao depende de saber o nome dos ativos, como no iOS: a ordem guardada de um token fora
            // da lista nunca fica sem o unico cancelamento garantido (terceira passada de 03/11/2026). Editar sim.
            onde: [Self.livro(ordem)], podeCancelar: podeAssinar && via != nil,
            podeEditar: podeAssinar && via != nil && vende != nil && compra != nil && Self.editavel(ordem),
            explicacao: Self.explicacao(via),
            refazer: ordem.expiresAt != nil && Renovacoes.suporta(ordem.chain) ? Renovacoes.renova(ordem.id) : nil,
            semConfirmacao: ordem.sources == 0,
            etiquetaDaGuardada: ordem.sources == 0 ? SignedOrders.keptLabel(ordem) : nil,
            notaDaGuardada: ordem.sources == 0 ? SignedOrders.keptNote(ordem) : nil,
            notaDoLivro: Self.notaDoLivro(ordem), perdeuParaIrma: Self.pedeCancelar(ordem) || ordem.unfunded,
            cancelarAgora: Self.pedeCancelar(ordem), gemea: nil, compra: compra.map(Troca.dto)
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

extension Ordens.Linha {
    /// A mesma linha; `soRefazer`: a da 1inch com o Editar so do "Refazer quando vencer" (como no iOS).
    func com(soRefazer: Bool) -> Ordens.Linha {
        let soRefazer = soRefazer && podeCancelar
        return Ordens.Linha(
            id: id, rede: rede, redeNome: redeNome, redeCoingecko: redeCoingecko, vende: vende, titulo: titulo, tituloCurto: tituloCurto,
            detalhe: detalhe, porNoMinimo: porNoMinimo, preco: preco, precoCurto: precoCurto, vence: vence, fracao: fracao,
            recebido: recebido, falta: falta, criada: criada, onde: onde, podeCancelar: podeCancelar, podeEditar: podeEditar || soRefazer,
            explicacao: explicacao, refazer: refazer, semConfirmacao: semConfirmacao,
            etiquetaDaGuardada: etiquetaDaGuardada, notaDaGuardada: notaDaGuardada, notaDoLivro: notaDoLivro,
            perdeuParaIrma: perdeuParaIrma, cancelarAgora: cancelarAgora, gemea: gemea,
            notaDoEditar: soRefazer ? LimitRenewOnlyEdit.onlyRenewNote : notaDoEditar, notaDoPar: notaDoPar, compra: compra
        )
    }
}
