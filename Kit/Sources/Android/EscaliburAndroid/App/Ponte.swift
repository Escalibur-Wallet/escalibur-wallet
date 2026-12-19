import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import Foundation

/// A ponte da aba Trocar: levar a mesma moeda da sua conta numa rede para a sua conta em outra (o
/// `BridgeFormModel`, o `BridgeReviewFlow` e o `BridgeCenter` do iOS, sem a interface). A revisao cota
/// de novo ao montar, e o plano e conferido contra o pedido (`PlanIntentCheck.bridge`) antes de
/// mostrar e de novo antes de assinar. As pontes ficam nos metadados (`BridgeRecord`, sem segredo) e
/// sao acompanhadas enquanto o app esta aberto; a chegada so conta conferida no destino.
final class Ponte: @unchecked Sendable {
    enum Etapa: String, Encodable { case formulario, montando, revisao, enviando, enviada, incerta }

    static let shared = Ponte()

    /// Em revisao, enviando ou sem resposta.
    var critica: Bool { trava.withLock { [.revisao, .enviando, .incerta].contains(etapa) || resgate?.etapa == .enviando } }
    private let trava = NSLock()
    private init() {}

    // MARK: O formulario

    private var carteiraID: UUID?
    private var de: Chain = .base
    private var para: Chain = .arbitrum
    private var moeda: BridgeAsset = .usdc
    private var textoDoValor = ""
    private var versaoDoValor = 0
    private var rota: BridgeRoute = .cctpFast
    private var opcoes: [ValidatedBridgeQuote] = []
    private var cotando = false
    private var erro: String?
    /// A carteira para a qual a ponte ja abriu escolhida (`BridgeSuggestion`). Uma vez por carteira,
    /// e nunca depois que a pessoa mexeu na rede ou na moeda.
    private var sugeridaPara: UUID?
    private var manual = false
    /// O destino (carteira e rede) ja conferido na rede nesta escolha, para a outra chave no controle (rodada 2 da auditoria 8),
    /// como no iOS: a ponte e uma hora de deposito.
    private var destinoConferido: String?

    // MARK: A revisao

    private var etapa: Etapa = .formulario
    private var rodada = 0
    /// `minimo`: o minimo que o formulario mostrou; a revisao cota de novo e nao aceita menos, nem outra rota (C2).
    private var pedido: (intencao: BridgeIntent, rota: BridgeRoute, minimo: BigUInt)?
    private var cotada: ValidatedBridgeQuote?
    private var plano: SigningPlan?
    private var erroDaRevisao: String?
    private var falhaDaMontagem: String?
    /// A recotacao do Across ficou um pouco abaixo do que o formulario mostrou (`BridgeRequote`): o destaque da revisao,
    /// o primeiro aviso dela. Vale para o plano de agora.
    private var avisoDoMinimo: String?
    /// A revisao esta conferindo se a transacao anterior da conta ja confirmou (a fila de nonces segurando).
    private var conferindoFila = false
    private var valorEmMoeda: Double?
    private var registro: UUID?
    private var assinadoIncerto: [SignedTransaction]?
    private var detalheIncerto: String?

    // MARK: O acompanhamento

    /// O ultimo andamento lido de cada ponte em curso, por id.
    private var andamentos: [UUID: BridgeEngine.Progress] = [:]
    private var lendo = false

    // MARK: O resgate

    private var resgate: ResgateEmCurso?
    private var numeroDoResgate = 0

    private var carteira: WalletMeta? { Sessao.shared.metadata.selectedWallet }
    private var deNaPonte: BridgeChain? { BridgeAllowlist.chain(de) }
    private var paraNaPonte: BridgeChain? { BridgeAllowlist.chain(para) }
    private var moedasDaRota: [BridgeAsset] { BridgeEngine.assets(from: de, to: para) }
    private var ativoQueSai: Asset? { deNaPonte.flatMap { moeda.asset(on: $0) } }
    private var ativoQueChega: Asset? { paraNaPonte.flatMap { moeda.asset(on: $0) } }
    /// As casas do que sai e do que chega: o USDC e o USDT da BNB tem 18, os outros 6.
    private var casasQueSaem: Int { deNaPonte.map { moeda.decimals(on: $0) } ?? 18 }
    private var casasQueChegam: Int { paraNaPonte.map { moeda.decimals(on: $0) } ?? 18 }

    /// O valor pelo leitor unico do app (`Fmt.lerQuantidade`), como a troca e o envio: no Brasil "1.000" e mil (antes,
    /// aqui, valia 1) e "1.5" e recusado (pentest final de 07/12/2026).
    private var quantidade: BigUInt? {
        Fmt.lerQuantidade(textoDoValor, casas: casasQueSaem)
    }

    /// A opcao escolhida, ou a primeira cotada.
    private var escolhida: ValidatedBridgeQuote? { opcoes.first { $0.route == rota } ?? opcoes.first }

    private var chave: String { "\(carteiraID?.uuidString ?? "")|\(de.id)|\(para.id)|\(moeda.rawValue)|\(textoDoValor)" }

    // MARK: O travar (17/12/2026)

    /// O travar tira da memoria o que o dono montou na ponte (valor, redes, moeda, cotacoes, revisao, plano, o andamento lido),
    /// salvo com o deposito em voo (transmitindo, ou incerto com o reenvio dos mesmos bytes): esse fica inteiro e sai quando o
    /// envio termina com o app travado (`avisar`), ou na primeira leitura depois de destravar.
    /// `tudo` (L6 da auditoria de 17/12/2026, o apagar tudo): sem a excecao do deposito em voo.
    func esquecerAoTravar(tudo: Bool = false) { trava.withLock { limparSePuder(marcar: true, tudo: tudo) } }

    private var limparAoTerminar = false
    /// O travar achou o resgate do CCTP transmitindo: ele fica ate o envio terminar e sai na primeira limpeza depois disso, com
    /// o plano e a revisao (endereco, valor) que levava (auditoria de 19/12/2026, L6).
    private var limparResgateAoTerminar = false

    /// Chamar com a trava.
    private func limparSePuder(marcar: Bool = false, tudo: Bool = false) {
        if marcar, !tudo, resgate?.etapa == .enviando { limparResgateAoTerminar = true }
        // Re-auditoria de 19/12/2026, info iii, como o deposito (L3 de 17/12/2026): o resgate terminou com o app ja destravado,
        // e o resultado (enviado, incerto) fica para a tela aberta; so o travar seguinte limpa.
        if !marcar, !tudo, limparResgateAoTerminar, Sessao.shared.fase == .unlocked,
           resgate?.etapa == .enviado || resgate?.etapa == .incerto {
            limparResgateAoTerminar = false
        } else if tudo || ((marcar || limparResgateAoTerminar) && resgate?.etapa != .enviando) {
            resgate = nil
            limparResgateAoTerminar = false
        }
        guard marcar || limparAoTerminar else { return }
        // L3 da auditoria de 17/12/2026: o deposito terminou com o app ja destravado: o resultado (enviada, incerta com o reenvio)
        // fica para a tela; so o travar seguinte limpa.
        if !marcar, Sessao.shared.fase == .unlocked, [.enviada, .incerta].contains(etapa) {
            limparAoTerminar = false
            return
        }
        guard tudo || (etapa != .enviando && etapa != .incerta) else {
            limparAoTerminar = true
            return
        }
        limparAoTerminar = false
        etapa = .formulario
        rodada += 1
        pedido = nil
        cotada = nil
        plano = nil
        erroDaRevisao = nil
        falhaDaMontagem = nil
        avisoDoMinimo = nil
        conferindoFila = false
        valorEmMoeda = nil
        registro = nil
        assinadoIncerto = nil
        detalheIncerto = nil
        carteiraID = nil
        de = .base
        para = .arbitrum
        moeda = .usdc
        textoDoValor = ""
        versaoDoValor += 1
        rota = .cctpFast
        opcoes = []
        erro = nil
        sugeridaPara = nil
        manual = false
        destinoConferido = nil
        andamentos = [:]
    }

    /// Chamar com a trava.
    private func acompanharCarteira() {
        // O deposito em voo no travar terminou: o que ficou para ele sai agora.
        limparSePuder()
        let id = carteira?.id
        guard id != carteiraID else { return }
        carteiraID = id
        manual = false
        opcoes = []
        erro = nil
    }

    /// Chamar com a trava. A stablecoin que a carteira mais tem, da rede com mais para a segunda
    /// (pedido do dono, 27/10/2026), quando os saldos chegam.
    private func sugerir() {
        guard etapa == .formulario, let carteira, sugeridaPara != carteira.id else { return }
        guard !manual else { sugeridaPara = carteira.id; return }
        let posicoes = Saldos.shared.posicoes(carteira: carteira.id)
        guard !posicoes.isEmpty else { return }
        sugeridaPara = carteira.id
        guard let escolha = BridgeSuggestion.pick(holdings: posicoes, currentTo: para),
              escolha.from != de || escolha.to != para || escolha.asset != moeda else { return }
        de = escolha.from
        para = escolha.to
        moeda = escolha.asset
        if !textoDoValor.isEmpty {
            textoDoValor = ""
            versaoDoValor += 1
        }
        mudou()
    }

    /// Chamar com a trava.
    private func mudou() {
        if !moedasDaRota.contains(moeda) { moeda = moedasDaRota.first ?? .usdc }
        opcoes = []
        erro = nil
    }

    /// O que a conta tem do ativo que sai, e quanto disso a rede deixa usar (sem a reserva).
    private var tido: (quantidade: BigUInt, disponivel: BigUInt)? {
        guard let ativo = ativoQueSai, let carteira, let leitura = Saldos.shared.saldo(de, carteira: carteira.id),
              let item = leitura.holdings.first(where: { $0.asset.id == ativo.id }) else { return nil }
        return (item.amount, leitura.available(item))
    }

    /// O que da para levar: o disponivel menos o que ainda falta vender nas ordens abertas do ativo, a mesma conta do
    /// "livre" da troca. Antes o cabecalho, o "passou" e o "Max" usavam o saldo cru, e o "Max" levava o que estava preso
    /// em ordens (pentest final de 07/12/2026).
    private var saldo: BigUInt {
        guard let ativo = ativoQueSai, let tido else { return BigUInt() }
        return tido.disponivel.subtractingReportingUnderflow(Ordens.shared.travado(ativo)) ?? BigUInt()
    }

    /// Os mesmos textos da troca: o que esta em ordens abertas ou na reserva da rede nao e saldo para levar.
    private var textoDoSaldo: String? {
        guard let ativo = ativoQueSai else { return nil }
        let texto = Fmt.cripto(saldo, casas: ativo.decimals, simbolo: ativo.symbol)
        let linha: String
        if !Ordens.shared.travado(ativo).isZero {
            linha = preencher(Textos.t("Livre %@, o resto em ordens"), texto)
        } else if let tido, tido.quantidade > tido.disponivel {
            linha = preencher(Textos.t("Disponível %@"), texto)
        } else {
            linha = preencher(Textos.t("Saldo %@"), texto)
        }
        // Antes da primeira leitura das ordens desta carteira, a tela desenha o indicador girando depois da linha
        // (`lendoOrdens`), no lugar do texto "lendo ordens abertas" (pedido do dono, 14/12/2026, como no iOS).
        return linha
    }

    private var passou: Bool { (quantidade ?? BigUInt()) > saldo }

    // MARK: Mudar o pedido

    func definir(_ mudanca: JSONValue) {
        trava.withLock {
            acompanharCarteira()
            guard etapa == .formulario else { return }
            let antes = textoDoValor
            defer { if textoDoValor != antes, mudanca["valor"] == nil { versaoDoValor += 1 } }
            // O valor digitado (ou a fracao) tambem (19/12/2026): a sugestao automatica, que chega com os saldos, nao apaga o que o
            // dono digitou antes dela, como no iOS.
            if mudanca["de"] != nil || mudanca["para"] != nil || mudanca["inverter"] != nil || mudanca["moeda"] != nil
                || mudanca["valor"] != nil || mudanca["fracao"] != nil { manual = true }
            if let id = mudanca["de"]?.stringValue, let rede = BridgeEngine.chains.first(where: { $0.id == id }) {
                if rede.id == para.id { para = de }
                de = rede
                // A Tron so recebe USDT, e so da Ethereum e da Arbitrum: de outra origem, o destino
                // volta a uma rede EVM.
                if para == .tron, !BridgeEngine.assets(from: rede, to: .tron).contains(.usdt) { para = rede == .arbitrum ? .base : .arbitrum }
                mudou()
            }
            if let id = mudanca["para"]?.stringValue, let rede = BridgeEngine.destinations.first(where: { $0.id == id }) {
                if rede.id == de.id { de = para }
                para = rede
                // Para a Tron: USDT, saindo da Ethereum ou da Arbitrum.
                if rede == .tron {
                    if !BridgeEngine.assets(from: de, to: .tron).contains(.usdt) { de = .ethereum }
                    moeda = .usdt
                }
                mudou()
            }
            // A Tron nunca e origem: com ela num dos lados, inverter nao faz sentido.
            if mudanca["inverter"]?.boolValue == true, de != .tron, para != .tron {
                swap(&de, &para)
                mudou()
            }
            if let nome = mudanca["moeda"]?.stringValue, let nova = BridgeAsset(rawValue: nome), moedasDaRota.contains(nova) {
                moeda = nova
                textoDoValor = ""
                mudou()
            }
            if let texto = mudanca["valor"]?.stringValue { textoDoValor = String(texto.prefix(40)) }
            if let fracao = mudanca["fracao"]?.doubleValue {
                let livre = saldo
                var parte = fracao >= 1 ? livre : livre * BigUInt(UInt64((min(max(fracao, 0), 1) * 100).rounded())) / BigUInt(100)
                // ETH nativo: deixa o gas do deposito na conta (na BNB o ETH e token, e o gas e BNB).
                if let origem = deNaPonte, moeda.isNativeInput(on: origem), fracao >= 1 {
                    let reserva = BigUInt(decimal: de == .ethereum ? "5000000000000000" : "300000000000000") ?? BigUInt()
                    parte = parte > reserva ? parte - reserva : BigUInt()
                }
                textoDoValor = Fmt.decimalSimples(parte, casas: casasQueSaem)
            }
            if let nome = mudanca["rota"]?.stringValue, let nova = BridgeRoute(rawValue: nome) { rota = nova }
            if textoDoValor != antes || mudanca["de"] != nil || mudanca["para"] != nil || mudanca["moeda"] != nil {
                opcoes = []
                erro = nil
            }
        }
    }

    // MARK: Cotar

    /// As opcoes da ponte para o pedido `pedida` (a `chave` que a interface viu). A resposta de um
    /// pedido que ja mudou nao entra.
    func cotar(_ pedida: String) async {
        // O destino conferido na rede uma vez por escolha, antes da primeira cotacao (rodada 2 da auditoria 8).
        let aConferir = trava.withLock { () -> (UUID, Chain, Set<String>)? in
            guard let carteira, !carteira.isWatchOnly, destinoConferido != "\(carteira.id.uuidString)|\(para.id)" else { return nil }
            // Numa EVM, tambem as outras EVM marcadas, como o Receber (rodada 3 da auditoria 8).
            let marcadas = para.family == .evm ? Set((carteira.foreignControl ?? [:]).keys.filter { Chain.find($0)?.family == .evm }) : []
            return (carteira.id, para, marcadas)
        }
        if let (id, rede, marcadas) = aConferir {
            var aplicada = true
            if rede == .tron {
                aplicada = await Sessao.shared.conferirTron(id).value != nil
            } else {
                aplicada = await Sessao.shared.conferirControle(id, redes: marcadas.union([rede.id])).value
            }
            // Cancelada no meio (a pausa), ou sem ler a rede, a proxima cotacao confere de novo (rodada 4 da auditoria 8; 15/11/2026),
            // como no iOS.
            if aplicada, Sessao.shared.metadata.wallets.first(where: { $0.id == id })?.controlChecked(on: rede) == true {
                trava.withLock { destinoConferido = "\(id.uuidString)|\(rede.id)" }
            }
        }
        let preparo = trava.withLock { () -> (BridgeIntent?, String?)? in
            acompanharCarteira()
            guard etapa == .formulario, pedida == chave, let carteira, !carteira.isWatchOnly, let quantidade, !quantidade.isZero,
                  let conta = carteira.account(de), let dono = try? EVMAddress(conta.address) else { return nil }
            // O "Tentar de novo" da tela cota a mesma chave: o erro da anterior sai ate a resposta desta.
            erro = nil
            // A conta desta carteira na rede de destino com outra chave ou contrato no controle nao recebe nem pela ponte
            // (auditoria 8, 14/11/2026), como no iOS.
            if let marca = carteira.foreignControl(on: para) { return (nil, marca.message) }
            // A rede de destino ainda nao lida para outra chave no controle tambem nao recebe, como o Receber (pedido do dono,
            // 15/11/2026, a forma mais segura), como no iOS.
            guard carteira.controlChecked(on: para) else { return (nil, Textos.t("Esta conta ainda não foi conferida nesta rede. Tente de novo em instantes.")) }
            // Na Tron, quem recebe e a conta Tron desta carteira.
            var tron: TronAddress?
            if para == .tron {
                // A conta da Tron com outra chave no controle nao recebe nem pela ponte (auditoria de 31/10/2026).
                guard carteira.tronForeignControl != true else {
                    return (nil, Textos.t("Esta conta na Tron é controlada por outra chave"))
                }
                guard let conta = carteira.account(.tron), let endereco = TronAddress(base58: conta.address) else {
                    return (nil, Textos.t("Esta carteira não tem conta na Tron para receber."))
                }
                tron = endereco
            }
            do {
                let intencao = try BridgeIntent(owner: dono, asset: moeda, from: de, to: para, amount: quantidade, tronRecipient: tron)
                cotando = true
                return (intencao, nil)
            } catch let recusa as BridgeRefusal {
                return (nil, Self.textoDaRecusa(recusa))
            } catch {
                return (nil, Textos.t("Não foi possível cotar a ponte agora."))
            }
        }
        guard let (intencao, falha) = preparo else { return }
        guard let intencao else {
            trava.withLock { if pedida == chave { erro = falha } }
            return
        }
        // M3 (17/12/2026): a cotacao leva o endereco da conta: o intervalo da troca, com a carteira ainda escolhida. Sem a licenca,
        // nada sai, e a tela cota de novo na proxima mudanca.
        guard let escolhida = Sessao.shared.metadata.selectedWallet,
              let licenca = await IntervaloDaTroca.shared.licenca(escolhida, enquanto: {
                  Sessao.shared.fase == .unlocked && Sessao.shared.metadata.selectedWalletID == escolhida.id
              }) else {
            trava.withLock { if pedida == chave { cotando = false } }
            return
        }
        defer { IntervaloDaTroca.shared.terminou(licenca) }
        do {
            let novas = try await BridgeEngine.shared.quotes(intencao)
            trava.withLock {
                guard pedida == chave else { return }
                opcoes = novas
                if !novas.contains(where: { $0.route == rota }), let primeira = novas.first { rota = primeira.route }
            }
        } catch let recusa as BridgeRefusal {
            trava.withLock { if pedida == chave { erro = Self.textoDaRecusa(recusa) } }
        } catch {
            trava.withLock {
                if pedida == chave { erro = (error as? LocalizedError)?.errorDescription ?? Textos.t("Não foi possível cotar a ponte agora.") }
            }
        }
        trava.withLock { if pedida == chave { cotando = false } }
    }

    /// O texto das recusas que acontecem antes da cotacao (no pedido).
    static func textoDaRecusa(_ recusa: BridgeRefusal) -> String {
        switch recusa {
        case .aboveBurnLimit: return Textos.t("O CCTP da Circle leva até 10 milhões de USDC por vez. Faça em partes.")
        case .unsupportedRoute: return Textos.t("A ponte ainda não leva esta moeda entre estas redes.")
        case .sameChain: return Textos.t("Escolha redes diferentes.")
        default: return Textos.t("A ponte recusou este pedido.")
        }
    }

    // MARK: O botao

    private var botao: (titulo: String, ligado: Bool) {
        guard let quantidade, !quantidade.isZero else { return (Textos.t("Digite um valor"), false) }
        if passou { return (preencher(Textos.t("Saldo de %@ insuficiente na %@"), moeda.symbol, de.name), false) }
        if cotando, opcoes.isEmpty { return (Textos.t("Cotando a ponte"), false) }
        // Antes da primeira leitura das ordens desta carteira o livre ainda nao as desconta (14/12/2026, como no iOS): o botao
        // fica desligado com o titulo de sempre, e o indicador na linha do saldo diz que esta lendo (`lendoOrdens`).
        // Pentest de 15/12/2026, M3: tambem com a leitura das ordens da rede de saida falhando, ate a graca de 20 s.
        return (Textos.t("Revisar ponte"), carteira?.isWatchOnly == false && escolhida != nil && !Ordens.shared.pendente(rede: de.id))
    }

    // MARK: Revisar

    func revisar() async {
        let numero = trava.withLock { () -> Int? in
            acompanharCarteira()
            guard etapa == .formulario, botao.ligado, let opcao = escolhida else { return nil }
            pedido = (opcao.intent, opcao.route, opcao.minimumReceived)
            valorEmMoeda = ativoQueSai.flatMap { Saldos.shared.preco($0) }.map { Saldos.decimal(opcao.intent.amount, casas: casasQueSaem) * $0 }
            cotada = nil
            plano = nil
            erroDaRevisao = nil
            falhaDaMontagem = nil
            registro = nil
            assinadoIncerto = nil
            detalheIncerto = nil
            rodada += 1
            etapa = .montando
            return rodada
        }
        guard let numero else { return }
        avisar()
        await montar(numero)
    }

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

    /// A cotacao vale 60 segundos: a revisao cota de novo ao montar. O erro fica na revisao, com o
    /// tentar de novo.
    private func montar(_ numero: Int) async {
        let preparo = trava.withLock { () -> (BridgeIntent, BridgeRoute, BigUInt, WalletMeta)? in
            guard rodada == numero, etapa == .montando, let pedido, let carteira, !carteira.isWatchOnly else { return nil }
            return (pedido.intencao, pedido.rota, pedido.minimo, carteira)
        }
        guard let (intencao, rotaPedida, minimoMostrado, carteira) = preparo else { return }
        // A vez da carteira (17/12/2026): outra escolhida ou travado no meio, nenhum pedido mais desta montagem sai, e a revisao
        // volta ao formulario (nada fica "montando").
        guard let vez = Sessao.shared.vez(de: carteira.id) else { return parouNaTroca(numero) }
        guard let conta = carteira.account(intencao.from.chain), let destino = carteira.account(intencao.to.chain) else {
            trava.withLock { if rodada == numero { falhaDaMontagem = Textos.t("Esta carteira não tem conta nas duas redes.") } }
            return
        }
        let origem = intencao.from.chain
        await FilaDeNonces.podar(carteira: carteira.id, rede: origem, endereco: conta.address, vez: vez)
        guard Sessao.shared.aindaNa(vez) else { return parouNaTroca(numero) }
        // A fila segurando: a revisao confere sozinha, de 5 em 5 segundos por ate um minuto, e segue quando a conta solta
        // (revisao de 08/12/2026, como o envio e o iOS). Passado o minuto, o aviso fica na tela, e o nucleo continua
        // conferindo a cada 10 segundos e monta a ponte quando a conta soltar.
        if Self.emTransito(intencao, carteira: carteira.id, endereco: conta.address) != nil {
            trava.withLock { conferindoFila = true }
            avisar()
            let limite = Date().addingTimeInterval(Envio.esperaDaFila)
            while Date() < limite {
                try? await Task.sleep(nanoseconds: Envio.passoDaFila)
                guard trava.withLock({ rodada == numero && etapa == .montando }) else { break }
                guard Sessao.shared.aindaNa(vez) else { break }
                await FilaDeNonces.podar(carteira: carteira.id, rede: origem, endereco: conta.address, vez: vez)
                if Self.emTransito(intencao, carteira: carteira.id, endereco: conta.address) == nil { break }
            }
            trava.withLock { conferindoFila = false }
            avisar()
        }
        guard Sessao.shared.aindaNa(vez) else { return parouNaTroca(numero) }
        if let motivo = Self.emTransito(intencao, carteira: carteira.id, endereco: conta.address) {
            let ficou = trava.withLock { () -> Bool in
                guard rodada == numero, etapa == .montando else { return false }
                falhaDaMontagem = motivo
                return true
            }
            if ficou {
                avisar()
                Task { [weak self] in
                    for _ in 0..<60 {
                        try? await Task.sleep(nanoseconds: 10_000_000_000)
                        guard let self, self.trava.withLock({ self.rodada == numero && self.etapa == .montando && self.falhaDaMontagem == motivo })
                        else { return }
                        // Outra carteira escolhida ou travado: a espera para (a revisao volta ao formulario).
                        guard Sessao.shared.aindaNa(vez) else { return self.parouNaTroca(numero) }
                        await FilaDeNonces.podar(carteira: carteira.id, rede: origem, endereco: conta.address, vez: vez)
                        guard Sessao.shared.aindaNa(vez) else { return self.parouNaTroca(numero) }
                        guard Self.emTransito(intencao, carteira: carteira.id, endereco: conta.address) == nil else { continue }
                        self.trava.withLock { if self.falhaDaMontagem == motivo { self.falhaDaMontagem = nil } }
                        self.avisar()
                        await self.montar(numero)
                        self.avisar()
                        return
                    }
                }
            }
            return
        }
        do {
            let novas = try await BridgeEngine.shared.quotes(intencao)
            guard Sessao.shared.aindaNa(vez) else { return parouNaTroca(numero) }
            guard !novas.isEmpty else {
                trava.withLock { if rodada == numero { falhaDaMontagem = Textos.t("A ponte não cotou esta rota agora. Tente de novo.") } }
                return
            }
            // A rota e o minimo sao os que o formulario mostrou: sem a rota na cotacao nova, ou com o minimo menor, a revisao
            // nao troca calada (pentest final, C2, como no iOS).
            // No Across o valor oscila alguns wei a cada pedido (`BridgeRequote`, como no iOS): a queda de poeira sai com o
            // valor que a tela mostrou; ate 5 bps, vale a cotacao nova, com o minimo novo em destaque na revisao; abaixo,
            // recusa. CCTP e Legacy Mesh: qualquer minimo menor recusa, como antes.
            let acerto = novas.first(where: { $0.route == rotaPedida }).map { BridgeRequote.settle($0, shownMinimum: minimoMostrado) }
            guard let acerto, let fresca = acerto.quote else {
                trava.withLock { if rodada == numero { falhaDaMontagem = Textos.t("A cotação mudou. Confira de novo.") } }
                return
            }
            // A fila e lida aqui, DEPOIS da espera automatica e da cotacao (revisao final de 08/12/2026, A1, como no iOS): a
            // copia lida antes da espera saia velha quando a poda tirava uma transacao descartada, e o plano saia com um
            // buraco no nonce (o approve e o deposito do CCTP nao tem prazo, e executariam tarde).
            let fila = FilaDeNonces.fila(Sessao.shared.metadata, carteira: carteira.id, rede: origem, endereco: conta.address)
            guard Sessao.shared.aindaNa(vez) else { return parouNaTroca(numero) }
            let novo = try await BridgeEngine.shared.plan(fresca, walletID: carteira.id, account: conta, destination: destino, nonceQueue: fila)
            guard Sessao.shared.aindaNa(vez) else { return parouNaTroca(numero) }
            trava.withLock {
                guard rodada == numero, etapa == .montando else { return }
                guard confere(novo, cotada: fresca) else {
                    falhaDaMontagem = Textos.t("O plano montado não confere com a ponte pedida. Nada foi assinado.")
                    return
                }
                cotada = fresca
                plano = novo
                avisoDoMinimo = acerto.loweredNotice
                etapa = .revisao
            }
        } catch {
            // A fila a frente da rede nao e apagada aqui: a poda de antes do plano ja tira, no prazo dela, a transacao que a rede
            // descartou. Apagar tudo numa leitura so (dois nos atrasados logo depois de uma confirmacao) fazia o plano seguinte reusar
            // o nonce de uma transacao viva, como a troca pela rota privada (auditoria 8, 14/11/2026).
            trava.withLock {
                guard rodada == numero, etapa == .montando else { return }
                falhaDaMontagem = (error as? LocalizedError)?.errorDescription ?? Textos.t("Não foi possível montar agora. Tente de novo.")
            }
        }
    }

    /// A montagem parou porque outra carteira foi escolhida (ou o app travou): a revisao desta rodada volta ao formulario.
    private func parouNaTroca(_ numero: Int) {
        let voltou = trava.withLock { () -> Bool in
            guard rodada == numero, etapa == .montando else { return false }
            etapa = .formulario
            rodada += 1
            pedido = nil
            falhaDaMontagem = nil
            conferindoFila = false
            return true
        }
        if voltou { avisar() }
    }

    /// Uma transacao anterior desta conta com o ativo da ponte (troca, envio, ponte) ainda nao
    /// confirmou: o plano leria o saldo de antes dela (auditoria de 03/11/2026, como no iOS). Ler
    /// depois de `podar`. Devolve o motivo para a tela.
    private static func emTransito(_ intencao: BridgeIntent, carteira: UUID, endereco: String) -> String? {
        FilaDeNonces.motivoDoBloqueio(carteira: carteira, rede: intencao.from.chain, endereco: endereco, ativo: intencao.asset.asset(on: intencao.from))
    }

    /// Desta carteira e da rede de origem; sai exatamente o valor pedido; chega pelo menos o minimo
    /// mostrado, na rede de destino; e quem recebe e a propria conta. Chamar com a trava.
    private func confere(_ plano: SigningPlan, cotada: ValidatedBridgeQuote) -> Bool {
        guard let pedido, let carteira, plano.walletID == carteira.id, plano.chain.id == pedido.intencao.from.chain.id,
              cotada.intent == pedido.intencao,
              let vende = pedido.intencao.asset.asset(on: pedido.intencao.from), let recebe = pedido.intencao.asset.asset(on: pedido.intencao.to)
        else { return false }
        let intencao = pedido.intencao
        return (try? PlanIntentCheck.bridge(plano.review, sell: vende, amount: intencao.amount, from: intencao.from.chain, receive: recebe,
                                            minimumOut: cotada.minimumReceived, to: intencao.to.chain, owner: intencao.recipientText)) != nil
    }

    // MARK: Assinar e transmitir

    func assinar(_ credencial: Credencial, passphrase: SecureBytes?, folga: Int?) async throws {
        defer { passphrase?.wipe() }
        let preparo = trava.withLock { () -> (SigningPlan, ValidatedBridgeQuote, Int, Bool)? in
            erroDaRevisao = nil
            guard etapa == .revisao, let plano, let cotada else { return nil }
            guard confere(plano, cotada: cotada) else {
                erroDaRevisao = Textos.t("O plano montado não confere com a ponte pedida. Nada foi assinado.")
                return nil
            }
            // O destino de novo ate a assinatura: a marca de outra chave que chegou depois da cotacao barra a ponte (rodada 2 da
            // auditoria 8), como no iOS.
            // Pela carteira e pelo destino do plano, e nao pelos do formulario (rodada 6).
            let dona = Sessao.shared.metadata.wallets.first { $0.id == plano.walletID }
            if let dona, !dona.recebe(on: cotada.intent.to.chain) {
                erroDaRevisao = dona.foreignControl(on: cotada.intent.to.chain)?.message ?? Textos.t("Esta conta na Tron é controlada por outra chave")
                return nil
            }
            // E so com a rede de destino lida (15/11/2026), como no iOS.
            if let dona, !dona.controlChecked(on: cotada.intent.to.chain) {
                erroDaRevisao = Textos.t("Esta conta ainda não foi conferida nesta rede. Tente de novo em instantes.")
                return nil
            }
            if plano.isExpired() {
                self.plano = nil
                etapa = .montando
                return (plano, cotada, rodada, true)
            }
            return (plano, cotada, rodada, false)
        }
        guard let (plano, cotada, numero, vencido) = preparo else {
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
        // Ate a assinatura: uma troca ou um envio deste ativo pode ter saido depois da revisao.
        if let conta = dona?.account(plano.chain), let motivo = Self.emTransito(cotada.intent, carteira: plano.walletID, endereco: conta.address) {
            credencial.zerar()
            trava.withLock { erroDaRevisao = motivo }
            return
        }
        // O autoteste da assinatura antes da porta da passphrase e da RK: com um defeito do aparelho, nada conta nem abre
        // (o Signer confere de novo antes de abrir o cofre; revisao da decima terceira passada).
        guard SigningSelfTest.passed(for: plano) else { credencial.zerar(); throw SigningSelfTest.Failure() }
        // Carteira com passphrase: ela nunca fica salva, e sai zerada logo depois de assinar (pedido do dono,
        // 05/11/2026; ver `PortaDaPassphrase.assinar`).
        let assinado = try PortaDaPassphrase.assinar(plano, carteira: dona, digitada: passphrase, folga: folga, credencial: credencial)
        // Travou entre assinar e enviar: nada sai (ver o envio). Destravado, o dono envia de novo.
        guard Sessao.shared.fase == .unlocked else { throw Sessao.Falha.travada }
        // A marca de outra chave no destino que chegou durante a biometria da assinatura: nada sai (rodada 4 da auditoria 8),
        // como no iOS.
        // Pelo destino do plano assinado, e nao pelo do formulario, que pode ter mudado (rodada 5).
        let destino = cotada.intent.to.chain
        if let atual = Sessao.shared.metadata.wallets.first(where: { $0.id == plano.walletID }), !atual.recebe(on: destino) {
            trava.withLock { erroDaRevisao = atual.foreignControl(on: destino)?.message ?? Textos.t("Esta conta na Tron é controlada por outra chave") }
            return
        }
        // E so com a rede de destino lida (15/11/2026), como a cotacao e o iOS.
        if let atual = Sessao.shared.metadata.wallets.first(where: { $0.id == plano.walletID }), !atual.controlChecked(on: destino) {
            trava.withLock { erroDaRevisao = Textos.t("Esta conta ainda não foi conferida nesta rede. Tente de novo em instantes.") }
            return
        }
        await transmitir(assinado, plano: plano, cotada: cotada, numero: numero)
    }

    private func transmitir(_ assinado: [SignedTransaction], plano: SigningPlan, cotada: ValidatedBridgeQuote, numero: Int) async {
        // M3 (17/12/2026): o envio em voo nao espera o intervalo da troca (a excecao aceita), mas conta como trafego da carteira
        // dele: a carteira com passphrase aberta no meio espera ele terminar (ate 10 s) e mais 1,5 s.
        let contada = IntervaloDaTroca.shared.contar(carteira: plano.walletID)
        defer { IntervaloDaTroca.shared.terminou(contada) }
        guard trava.withLock({ () -> Bool in
            guard rodada == numero else { return false }
            etapa = .enviando
            return true
        }) else { return }
        // 17/12/2026 (a ordem nas duas parada em "4 de 4" no Android): toda saida daqui leva o retrato final a tela por evento,
        // e nao so pela resposta de "ponte.assinar", que a tela do Android perdia ao sair da composicao no "enviando".
        defer { avisar() }
        if let conta = Sessao.shared.metadata.wallets.first(where: { $0.id == plano.walletID })?.account(plano.chain) {
            // Na Ethereum a ponte sai pela rota privada (protecao de MEV), e a poda espera mais por ela.
            // A gravacao da fila recusada: nada sai (B3, revisao final de 08/12/2026, como no iOS).
            guard FilaDeNonces.anotar(carteira: plano.walletID, rede: plano.chain, endereco: conta.address, plano: plano, assinado: assinado,
                                      vende: cotada.intent.asset.asset(on: cotada.intent.from)?.id, privada: plano.chain.evmChainID == 1) else {
                trava.withLock {
                    erroDaRevisao = Textos.t("Não foi possível preparar o envio.")
                    if rodada == numero { etapa = .revisao }
                }
                avisar()
                return
            }
        }
        // O registro da ponte ANTES de transmitir, pelo hash calculado aqui (como a fila de nonces e o iOS): travar ou fechar o
        // app no meio do envio nao deixa um deposito que saiu sem acompanhamento. "Enviar de novo" usa os mesmos bytes e o mesmo
        // registro. O nonce do deposito vai junto, para a prova de que ele nunca saiu (`BridgeEngine.depositNeverLeft`).
        let primeira = trava.withLock { assinadoIncerto == nil }
        guard let ultimo = assinado.last else { return }
        let local = ultimo.id.lowercased()
        let jaTem = (Sessao.shared.metadata.bridges ?? []).first { $0.depositTxHash == local && $0.walletID == plano.walletID }
        let guardado = jaTem ?? BridgeRecord(quote: cotada, walletID: plano.walletID, depositTxHash: local,
                                             depositNonce: (plano.transactions.last as? EVMTransaction)?.nonce,
                                             approval: plano.transactions.count > 1)
        if jaTem == nil { guardar(guardado) }
        trava.withLock { registro = guardado.id }
        avisar()
        do {
            let hash = try await BridgeEngine.shared.submit(assinado, plan: plano)
            var id = guardado.id
            if hash.lowercased() != local {
                // Nao acontece (o hash e o dos bytes assinados); se acontecer, o registro segue o que a rede devolveu.
                let novo = BridgeRecord(quote: cotada, walletID: plano.walletID, depositTxHash: hash,
                                        depositNonce: (plano.transactions.last as? EVMTransaction)?.nonce,
                                        approval: plano.transactions.count > 1)
                guardar(novo)
                id = novo.id
            }
            trava.withLock {
                assinadoIncerto = nil
                registro = id
                etapa = .enviada
            }
        } catch let nada as BridgeNothingSent where primeira {
            // Recusada com certeza na primeira transmissao: nada saiu. O registro e a fila desta assinatura saem, e a revisao
            // volta com o motivo. No "Enviar de novo" nao: a primeira transmissao pode ter entrado.
            tirar(guardado.id)
            if let conta = Sessao.shared.metadata.wallets.first(where: { $0.id == plano.walletID })?.account(plano.chain) {
                FilaDeNonces.esquecer(carteira: plano.walletID, rede: plano.chain, endereco: conta.address, hashes: assinado.map(\.id))
            }
            trava.withLock {
                registro = nil
                erroDaRevisao = nada.message
                if rodada == numero { etapa = .revisao }
            }
        } catch {
            // O deposito pode ter saido: o registro gravado antes de transmitir segue, e a ponte e acompanhada igual. Se a rede
            // nunca viu a transacao, o acompanhamento so a da como "nao saiu" com prova, e o dono tira da lista.
            trava.withLock {
                assinadoIncerto = assinado
                detalheIncerto = (error as? LocalizedError)?.errorDescription
                registro = guardado.id
                etapa = .incerta
            }
        }
    }

    func retransmitir() async {
        let preparo = trava.withLock { () -> ([SignedTransaction], SigningPlan, ValidatedBridgeQuote, Int)? in
            guard etapa == .incerta, let assinadoIncerto, let plano, let cotada else { return nil }
            return (assinadoIncerto, plano, cotada, rodada)
        }
        guard let (assinado, plano, cotada, numero) = preparo, Sessao.shared.fase == .unlocked else { return }
        await transmitir(assinado, plano: plano, cotada: cotada, numero: numero)
    }

    /// Fecha a revisao. Transmitindo, nao fecha. Depois de enviada, o valor do formulario sai.
    func fechar() {
        trava.withLock {
            guard etapa != .enviando else { return }
            if etapa == .enviada || etapa == .incerta {
                textoDoValor = ""
                versaoDoValor += 1
                opcoes = []
            }
            etapa = .formulario
            rodada += 1
            plano = nil
            cotada = nil
            pedido = nil
            erroDaRevisao = nil
            falhaDaMontagem = nil
        }
    }

    // MARK: As pontes guardadas

    /// Guarda as 50 mais recentes: o resto ja esta na Atividade das duas redes.
    /// A ponte saiu: o registro vale mesmo que o app tenha travado durante o envio.
    private func guardar(_ novo: BridgeRecord) {
        Sessao.shared.alterarOuDepois { metadata in
            var lista = metadata.bridges ?? []
            lista.removeAll { $0.depositTxHash == novo.depositTxHash }
            lista.append(novo)
            metadata.bridges = Array(lista.sorted { $0.createdAt > $1.createdAt }.prefix(50))
        }
        trava.withLock { andamentos[novo.id] = .depositPending }
    }

    private func registros() -> [BridgeRecord] {
        let metadata = Sessao.shared.metadata
        guard let carteira = metadata.selectedWallet else { return [] }
        return (metadata.bridges ?? []).filter { $0.walletID == carteira.id }.sorted { $0.createdAt > $1.createdAt }
    }

    /// Le o andamento das pontes em curso. Chegada e reembolso conferidos ficam gravados.
    func atualizarPontes() async {
        guard trava.withLock({ () -> Bool in
            guard !lendo else { return false }
            lendo = true
            return true
        }) else { return }
        defer { trava.withLock { lendo = false } }
        // A vez da carteira (17/12/2026): outra escolhida ou travado no meio, nenhuma ponte mais desta vai a rede. Cada ponte lida
        // e gravada inteira; as que faltaram sao lidas na proxima abertura dela.
        guard let carteira = Sessao.shared.metadata.selectedWallet, let vez = Sessao.shared.vez(de: carteira.id) else { return }
        // As paradas pelo dono nao vao a rede (re-auditoria de 19/12/2026, N2).
        let pendentes = registros().filter { $0.tracked && $0.walletID == carteira.id }
        guard !pendentes.isEmpty else { return }
        // De ou para uma carteira com passphrase, o primeiro pedido espera o intervalo da troca (`IntervaloDaTroca`).
        guard let licenca = await IntervaloDaTroca.shared.licenca(carteira, enquanto: { Sessao.shared.aindaNa(vez) }) else { return }
        defer { IntervaloDaTroca.shared.terminou(licenca) }
        for registro in pendentes {
            guard Sessao.shared.aindaNa(vez) else { return }
            guard let lido = try? await BridgeEngine.shared.progress(registro), Sessao.shared.aindaNa(vez) else { continue }
            // O resgate marcado ou desmarcado durante a leitura: ela e de antes dele, e nao apaga o "resgatando" (L2).
            guard let atual = (Sessao.shared.metadata.bridges ?? []).first(where: { $0.id == registro.id }),
                  atual.claimTxHash == registro.claimTxHash, atual.tracked else { continue }
            trava.withLock { andamentos[registro.id] = lido }
            switch lido {
            case .arrived(let hash, let quantia):
                // Sempre com a entrega conferida no destino e o hash dela (o nonce usado sozinho nao chega aqui: `mintedUnverified`).
                assentar(registro.id, estado: .arrived, hash: hash.isEmpty ? nil : hash, quantia: quantia)
                // Sem valor nem moeda: a tela bloqueada nao conta o que a carteira tem.
                Vigias.enfileirar(Aviso(id: "ponte.\(registro.id.uuidString)", canal: "pontes", tipo: "chegou",
                                        rede: registro.to?.chain.name ?? registro.toChainID))
            case .refunded(let hash): assentar(registro.id, estado: .refunded, hash: hash, quantia: nil)
            case .depositFailed: assentar(registro.id, estado: .failed, hash: nil, quantia: nil)
            // Nunca entrou na rede, com prova (`BridgeEngine.depositNeverLeft`): para de acompanhar (o `emCurso` desliga a leitura
            // de 6 em 6 segundos), e o dono tira da lista.
            case .notSent: assentar(registro.id, estado: .failed, hash: nil, quantia: nil, naoSaiu: true)
            default: break
            }
        }
    }

    private func assentar(_ id: UUID, estado: BridgeRecord.State, hash: String?, quantia: BigUInt?, naoSaiu: Bool = false) {
        try? Sessao.shared.alterar { metadata in
            guard var lista = metadata.bridges, let indice = lista.firstIndex(where: { $0.id == id }) else { return }
            lista[indice].state = estado
            lista[indice].notSent = naoSaiu ? true : nil
            lista[indice].settledTxHash = hash
            lista[indice].receivedAmount = quantia?.decimalString
            metadata.bridges = lista
        }
    }

    /// O texto do andamento de uma ponte, para a lista e o painel.
    private func texto(_ registro: BridgeRecord, _ andamento: BridgeEngine.Progress?) -> (titulo: String, detalhe: String, feito: Bool) {
        let origem = registro.from?.chain.name ?? registro.fromChainID
        let destino = registro.to?.chain.name ?? registro.toChainID
        if registro.stopped {
            return (Textos.t("Acompanhamento parado"),
                    Textos.t("A Escalibur não confere mais esta ponte. Toque em “Voltar a acompanhar” para ver o andamento de novo."), true)
        }
        switch registro.state {
        case .arrived:
            let quantia = registro.receivedAmount.flatMap(BigUInt.init(decimal:)).map {
                Fmt.cripto($0, casas: registro.to.map { registro.asset.decimals(on: $0) } ?? 18, simbolo: registro.asset.symbol)
            } ?? registro.asset.symbol
            return (preencher(Textos.t("Chegou na %@"), destino), preencher(Textos.t("%@, conferido na rede de destino."), quantia), true)
        case .refunded:
            return (preencher(Textos.t("Devolvido na %@"), origem),
                    Textos.t("Nenhum relayer entregou no prazo, e o Across devolveu o depósito para a sua conta."), true)
        case .failed:
            if registro.notSent == true { return (Textos.t("O depósito não saiu"), Self.naoSaiu(registro, origem: origem), true) }
            return (Textos.t("O depósito não saiu"), preencher(Textos.t("A transação falhou na %@. Só a taxa de rede foi cobrada."), origem), true)
        case .pending:
            switch andamento {
            case .depositPending?, nil:
                return (preencher(Textos.t("Confirmando na %@"), origem), Textos.t("O depósito está entrando na rede."), false)
            case .notSent?:
                return (Textos.t("O depósito não saiu"), Self.naoSaiu(registro, origem: origem), true)
            case .depositUnknown?:
                return (Textos.t("Depósito sem confirmação"),
                        preencher(Textos.t("A rede não mostra este depósito, e a carteira não consegue provar se ele ainda entra. Confira a Atividade da %@ e o seu saldo."), origem), false)
            case .mintedUnverified?:
                return (Textos.t("Cunhagem sem conferir"),
                        preencher(Textos.t("A rede de destino diz que a mensagem da Circle desta ponte já foi recebida, mas a carteira não achou a transação para conferir que o USDC chegou à sua conta. Confira o seu saldo de USDC na %@."), destino), false)
            case .needsClaim?:
                // O resgate existe ("ponte.resgate.montar"): o botao "Resgatar" aparece no painel da ponte, na carteira que assina.
                return (Textos.t("A entrega da Circle falhou"),
                        preencher(Textos.t("O USDC queimado só pode ser cunhado para a sua conta. O resgate é uma transação na %@ que você assina e paga em %@."),
                                  destino, registro.to?.chain.nativeSymbol ?? ""), false)
            case .claiming?:
                return (preencher(Textos.t("Resgatando na %@"), destino), Textos.t("O resgate foi enviado. A chegada é conferida na rede de destino."), false)
            case .refundPending?:
                return (Textos.t("Prazo da entrega vencido"),
                        preencher(Textos.t("Nenhum relayer entregou no prazo. O Across devolve o depósito para a sua conta na %@, o que pode levar algumas horas."), origem), false)
            case .mismatch?:
                return (Textos.t("A entrega não confere"), Textos.t("O destino mostrou algo diferente do que você assinou. Confira a Atividade das duas redes."), false)
            default:
                if registro.route == .usdt0 {
                    return (Textos.t("A caminho da Tron"),
                            preencher(Textos.t("A LayerZero espera a confirmação na %@ e o contrato da Tether entrega o USDT na sua conta Tron, em uns minutos."), origem), false)
                }
                if registro.route.isCCTP {
                    return (preencher(Textos.t("A caminho da %@"), destino), registro.route == .cctpFast
                        ? Textos.t("A Circle atesta e entrega em menos de 1 minuto.")
                        : preencher(Textos.t("A Circle espera a finalidade da %@, %@, e entrega."), origem,
                                    registro.from.map { CCTPStandardTime.of($0.chain).text } ?? CCTPStandardTime.unlisted.text), false)
                }
                // O tempo da cotacao da rota, como no formulario; registros antigos, sem ele, ficam com o texto de antes.
                if let segundos = registro.estimatedSeconds, segundos >= 120 {
                    return (preencher(Textos.t("A caminho da %@"), destino), preencher(Textos.t("Um relayer do Across entrega em uns %lld minutos."), "\(segundos / 60)"), false)
                }
                return (preencher(Textos.t("A caminho da %@"), destino), Textos.t("Um relayer do Across entrega em segundos."), false)
            }
        }
    }

    /// O deposito que nunca entrou, com prova: o valor da ponte nao saiu. A autorizacao que saiu antes dele, no mesmo plano,
    /// pode ter entrado, com a taxa dela (auditoria de 19/12/2026, L8).
    private static func naoSaiu(_ registro: BridgeRecord, origem: String) -> String {
        registro.approvalSent == true
            ? preencher(Textos.t("Este depósito não entrou na %@ e não entra mais: o valor da ponte não saiu da conta. A autorização enviada antes dele pode ter entrado, com a taxa dela; ela vale só para este valor."), origem)
            : preencher(Textos.t("Este depósito não entrou na %@ e não entra mais: o valor da ponte não saiu da conta."), origem)
    }

    // MARK: O retrato

    struct Estado: Encodable {
        struct Rede: Encodable { let id: String; let nome: String; let coingecko: String }
        struct Rota: Encodable { let rota: String; let titulo: String }
        struct Moeda: Encodable {
            let moeda: String; let simbolo: String; let coingecko: String?; let motivo: String?; let caminho: String; let saldo: String?
        }
        struct LinhaDaPonte: Encodable {
            let id: String
            let valor: String
            let titulo: String
            let detalhe: String
            let feito: Bool
            let chegou: Bool
            let de: Rede?
            let para: Rede?
            let deposito: String?
            let nomeDoDeposito: String?
            let entrega: String?
            let nomeDaEntrega: String?
            /// As moedas da figura do andamento.
            let vende: Troca.Estado.Ativo?
            let chega: Troca.Estado.Ativo?
            /// O botao do resgate do CCTP ("Resgatar na Base"), so na carteira da ponte que assina e com a entrega da Circle falha.
            let resgatar: String?
            /// O registro terminado (chegou, devolvido, falhou ou nao saiu): o "Tirar da lista".
            let removivel: Bool
            /// A ponte que nao fecha sozinha (deposito sem confirmacao, cunhagem sem conferir): "Parar de acompanhar", com a
            /// confirmacao do dono (L8). `textoDaParada`: o texto dela (no CCTP, nao parar sem o USDC na conta; N2).
            let parar: Bool
            let textoDaParada: String?
            /// Parada pelo dono: "Voltar a acompanhar" (N2).
            let parada: Bool
        }
        /// O resgate do CCTP em curso na tela (`montarResgate`).
        struct Resgate: Encodable {
            let registro: String
            let etapa: String
            let revisao: Troca.Estado.Revisao?
            let falha: String?
            let detalhe: String?
        }

        let observa: Bool
        let redesDe: [Rede]
        let redesPara: [Rede]
        let de: Rede
        let para: Rede
        let podeInverter: Bool
        let vende: Troca.Estado.Ativo?
        let chega: Troca.Estado.Ativo?
        let moedas: [Moeda]
        let valor: String
        let versaoDoValor: Int
        let emMoedaQueSai: Double?
        let emMoedaQueChega: Double?
        let chegaTexto: String
        let saldo: String?
        /// As ordens abertas desta carteira ainda nao foram lidas: a linha do saldo leva o indicador girando (14/12/2026).
        let lendoOrdens: Bool
        /// M3: a leitura das ordens da rede de saida falha ha 20 s ou mais: a nota acima do botao.
        let notaDasOrdens: String?
        let temSaldo: Bool
        let passou: Bool
        let chave: String
        let podeCotar: Bool
        let cotando: Bool
        let rotas: [Rota]
        let rota: String?
        let detalhes: [String]
        let nota: String?
        let erro: String?
        let botao: String
        let botaoLigado: Bool
        let etapa: Etapa
        let revisao: Troca.Estado.Revisao?
        let falhaDaMontagem: String?
        /// A revisao esta conferindo se a transacao anterior da conta ja confirmou: o texto da espera muda.
        var conferindoFila = false
        let valorEmMoeda: Double?
        let detalheIncerto: String?
        let registro: LinhaDaPonte?
        let pontes: [LinhaDaPonte]
        /// As paradas pelo dono (N2): so em "Mostrar pontes paradas".
        let paradas: [LinhaDaPonte]
        let emCurso: Bool
        var resgate: Resgate? = nil
    }

    private static func rede(_ chain: Chain) -> Estado.Rede { Estado.Rede(id: chain.id, nome: chain.name, coingecko: chain.coingeckoID) }

    func estado() -> Estado {
        let todos = registros()
        // A ponte nao tem a lista de ordens na tela: a primeira leitura da carteira sai daqui (14/12/2026).
        Ordens.shared.lerSeFaltar()
        return trava.withLock {
            acompanharCarteira()
            sugerir()
            return montarEstado(todos)
        }
    }

    /// Chamar com a trava.
    private func montarEstado(_ todos: [BridgeRecord]) -> Estado {
        let (titulo, ligado) = botao
        let opcao = escolhida
        let preco = ativoQueSai.flatMap { Saldos.shared.preco($0) }
        let emMoeda = { (valor: BigUInt?, casas: Int) -> Double? in
            guard let valor, let preco else { return nil }
            return Saldos.decimal(valor, casas: casas) * preco
        }
        // As em curso e acompanhadas primeiro; das terminadas, as 5 mais recentes. As paradas a parte (N2).
        let visiveis = todos.filter(\.tracked) + todos.filter { $0.state != .pending }.prefix(5)
        return Estado(
            observa: carteira?.isWatchOnly == true,
            redesDe: Chain.all.filter { BridgeEngine.chains.contains($0) }.map(Self.rede),
            redesPara: Chain.all.filter { BridgeEngine.destinations.contains($0) }.map(Self.rede),
            de: Self.rede(de), para: Self.rede(para), podeInverter: de != .tron && para != .tron,
            vende: ativoQueSai.map(Troca.dto), chega: ativoQueChega.map(Troca.dto), moedas: moedasDTO(),
            valor: textoDoValor, versaoDoValor: versaoDoValor,
            emMoedaQueSai: emMoeda(quantidade, casasQueSaem), emMoedaQueChega: emMoeda(opcao?.minimumReceived, casasQueChegam),
            chegaTexto: opcao.map { Fmt.decimalSimples($0.minimumReceived, casas: casasQueChegam) } ?? "",
            saldo: textoDoSaldo, lendoOrdens: ativoQueSai != nil && Ordens.shared.pendente(rede: de.id),
            notaDasOrdens: ativoQueSai == nil ? nil : Ordens.shared.notaSemLeitura(rede: de.id),
            temSaldo: !saldo.isZero, passou: passou, chave: chave,
            podeCotar: carteira?.isWatchOnly == false && !(quantidade ?? BigUInt()).isZero,
            cotando: cotando,
            rotas: moeda == .usdc && opcoes.count > 1
                ? opcoes.map { Estado.Rota(rota: $0.route.rawValue, titulo: $0.route == .cctpFast ? Textos.t("Rápida") : Textos.t("Padrão")) } : [],
            rota: opcao?.route.rawValue, detalhes: opcao.map(detalhes) ?? [],
            nota: opcao == nil && erro == nil ? (de == .bnb || para == .bnb
                ? Textos.t("Leva a moeda para a sua conta em outra rede, pelo Across. Na BNB, o USDC, o USDT e o ETH são os da Binance (Binance-Peg): valem enquanto a Binance mantiver o lastro, e não são os da Circle nem os da Tether. Sem taxa da Escalibur.")
                : Textos.t("Leva a mesma moeda para a sua conta em outra rede. USDC pelo CCTP da própria Circle; ETH e USDT pelo Across; USDT para a Tron pela USDT0 da própria Tether. Sem taxa da Escalibur.")) : nil,
            erro: erro, botao: titulo, botaoLigado: ligado, etapa: etapa, revisao: plano.map(revisaoDTO), falhaDaMontagem: falhaDaMontagem,
            conferindoFila: conferindoFila, valorEmMoeda: valorEmMoeda, detalheIncerto: detalheIncerto,
            registro: registro.flatMap { id in todos.first { $0.id == id } }.map(linha),
            pontes: visiveis.map(linha), paradas: todos.filter(\.stopped).map(linha), emCurso: todos.contains(where: \.tracked),
            resgate: resgate.map { atual in
                Estado.Resgate(registro: atual.registro.uuidString, etapa: atual.etapa.rawValue,
                               revisao: atual.montado.map { montado in
                                   let alvo = todos.first { $0.id == atual.registro }
                                   return revisaoDoResgate(montado.plan, erro: atual.erro, ativo: alvo.flatMap { r in r.to.flatMap { r.asset.asset(on: $0) } })
                               }, falha: atual.falha, detalhe: atual.detalhe)
            }
        )
    }

    private func detalhes(_ cotacao: ValidatedBridgeQuote) -> [String] {
        let taxa = Fmt.cripto(cotacao.bridgeFee, casas: casasQueSaem, simbolo: moeda.symbol, cheio: true)
        var linhas: [String] = []
        if cotacao.route == .usdt0 {
            linhas.append(Textos.t("Pela USDT0 da própria Tether: o contrato dela entrega o mesmo valor em USDT na Tron (TRC-20)"))
            linhas.append(preencher(Textos.t("Taxa da Tether: %@"), taxa))
            let entrega = Fmt.cripto(cotacao.messageFee, casas: de.nativeDecimals, simbolo: de.nativeSymbol, cheio: true)
            linhas.append(preencher(Textos.t("Taxa de entrega na Tron: %@, paga aqui. Você não precisa de TRX"), entrega))
        } else {
            linhas.append(cotacao.route.isCCTP ? preencher(Textos.t("Pelo CCTP da Circle: queima aqui e a própria Circle cunha o mesmo USDC na %@"), para.name)
                                               : preencher(Textos.t("Pelo Across: um relayer entrega na %@ em segundos"), para.name))
            linhas.append(cotacao.route.isCCTP ? preencher(Textos.t("Taxa da ponte, no máximo: %@"), taxa) : preencher(Textos.t("Taxa da ponte: %@"), taxa))
        }
        let tempo: String
        switch cotacao.route {
        case .cctpFast: tempo = Textos.t("menos de 1 minuto")
        // Pela rede de origem, da tabela da Circle: na Linea sao horas (`CCTPStandardTime`).
        case .cctpStandard: tempo = preencher(Textos.t("%@ (sem taxa do protocolo)"), CCTPStandardTime.of(cotacao.intent.from.chain).text)
        case .across: tempo = cotacao.estimatedSeconds < 120 ? Textos.t("segundos") : preencher(Textos.t("uns %lld minutos"), "\(cotacao.estimatedSeconds / 60)")
        case .usdt0: tempo = Textos.t("uns minutos")
        }
        linhas.append(preencher(Textos.t("Tempo: %@"), tempo))
        linhas.append(para == .tron ? Textos.t("Vai para a sua própria conta na Tron, desta mesma carteira")
                                    : preencher(Textos.t("Vai para a sua própria conta na %@, o mesmo endereço"), para.name))
        if de == .bnb || para == .bnb {
            linhas.append(preencher(Textos.t("Na BNB, o %@ é o da Binance (Binance-Peg): vale enquanto a Binance mantiver o lastro"), moeda.symbol))
        }
        linhas.append(Textos.t("Sem taxa da Escalibur"))
        return linhas
    }

    /// As moedas da ponte: a que nao faz esta rota aparece com o motivo. Chamar com a trava.
    private func moedasDTO() -> [Estado.Moeda] {
        BridgeAsset.allCases.map { item in
            let listado = deNaPonte.flatMap { item.asset(on: $0) }
            let motivo = motivo(item)
            var saldo: String?
            if motivo == nil, let listado, let carteira,
               let tido = Saldos.shared.saldo(de, carteira: carteira.id)?.holdings.first(where: { $0.asset.id == listado.id }) {
                let disponivel = Saldos.shared.saldo(de, carteira: carteira.id)?.available(tido) ?? tido.amount
                let livre = disponivel.subtractingReportingUnderflow(Ordens.shared.travado(listado)) ?? BigUInt()
                saldo = Fmt.cripto(livre, casas: tido.asset.decimals, simbolo: item.symbol)
            }
            let cctp = deNaPonte.flatMap { origem in paraNaPonte.map { BridgeAsset.usesCCTP(item, from: origem, to: $0) } } == true
            // O logo da moeda mesmo onde ela nao faz a rota (sem ativo listado na origem).
            let logo: String
            switch item {
            case .usdc: logo = "usd-coin"
            case .usdt: logo = "tether"
            case .eth: logo = "ethereum"
            case .wbtc: logo = "wrapped-bitcoin"
            }
            return Estado.Moeda(moeda: item.rawValue, simbolo: item.symbol, coingecko: listado?.coingeckoID ?? logo, motivo: motivo,
                                caminho: cctp ? Textos.t("Pelo CCTP da Circle") : Textos.t("Pelo Across"), saldo: saldo)
        }
    }

    private func motivo(_ item: BridgeAsset) -> String? {
        guard let origem = deNaPonte, let destino = paraNaPonte else { return Textos.t("Rede fora da ponte.") }
        guard !item.available(from: origem, to: destino) else { return nil }
        let semAcross = origem.across == nil ? origem.chain.name : destino.chain.name
        switch item {
        case .usdc: return Textos.t("Fora da ponte nestas redes.")
        case .eth:
            if origem.across == nil || destino.across == nil { return preencher(Textos.t("O Across não atende %@."), semAcross) }
            return Textos.t("ETH só entre redes em que ele é a moeda nativa, e na BNB, onde é o da Binance.")
        case .usdt:
            if origem.across == nil || destino.across == nil { return preencher(Textos.t("O Across não atende %@."), semAcross) }
            return Textos.t("USDT só onde o Across entrega o USDT da Tether (Ethereum, Arbitrum, Unichain e Plasma) ou o da Binance, na BNB.")
        case .wbtc:
            if origem.across == nil || destino.across == nil { return preencher(Textos.t("O Across não atende %@."), semAcross) }
            return Textos.t("WBTC só entre Ethereum, Arbitrum, Optimism e Polygon.")
        }
    }

    private func revisaoDTO(_ plano: SigningPlan) -> Troca.Estado.Revisao {
        let review = plano.review
        let intencao = pedido?.intencao
        let vende = intencao.flatMap { $0.asset.asset(on: $0.from) }
        let recebe = intencao.flatMap { $0.asset.asset(on: $0.to) }
        let sai = review.outgoing.flatMap { saida in vende.map { Fmt.cripto(saida.amount, casas: $0.decimals, simbolo: $0.symbol) } }
        let entra = review.incomingMinimum.flatMap { entrada in recebe.map { Textos.t("no mínimo ") + Fmt.cripto(entrada.amount, casas: $0.decimals, simbolo: $0.symbol) } }
        return Troca.Estado.Revisao(
            titulo: review.title, sai: sai, entra: entra,
            enderecos: review.lines.filter(\.verbatim).map { Troca.Estado.Linha(rotulo: $0.label, valor: $0.value) },
            linhas: review.lines.filter { !$0.verbatim }.map { Troca.Estado.Linha(rotulo: $0.label, valor: $0.value) }
                + [Troca.Estado.Linha(rotulo: Textos.t("Carteira"), valor: carteira?.name ?? "")],
            // Outra chave ou contrato no controle desta conta vem primeiro (auditoria 8, 14/11/2026): a operacao segue, com o aviso.
            avisos: (avisoDoMinimo.map { [$0] } ?? []) + (carteira?.foreignControl(on: plano.chain).map { [$0.message] } ?? [])
                + review.warnings.filter(\.shownInReview).map { Envio.textoDoAviso($0, chain: plano.chain, tipo: .tag) },
            transacoes: review.transactionCount, nota: Textos.t("Não feche o app até terminar."), erro: erroDaRevisao,
            // A ponte fecha pelo erro da revisao (o destino marcado ou nao lido), e nao por aqui.
            fechada: nil, removerContrato: ContratosInstalados.alvo(carteira, em: plano.chain)
        )
    }

    /// Chamar com a trava (le `andamentos`).
    private func linha(_ registro: BridgeRecord) -> Estado.LinhaDaPonte {
        let (titulo, detalhe, feito) = texto(registro, andamentos[registro.id])
        let casas = registro.from.map { registro.asset.decimals(on: $0) } ?? 18
        let valor = BigUInt(decimal: registro.amount).map { Fmt.cripto($0, casas: casas, simbolo: registro.asset.symbol) } ?? ""
        let origem = registro.from?.chain
        let destino = registro.to?.chain
        return Estado.LinhaDaPonte(
            id: registro.id.uuidString, valor: valor, titulo: titulo, detalhe: detalhe, feito: feito, chegou: registro.state == .arrived,
            de: origem.map(Self.rede), para: destino.map(Self.rede),
            deposito: origem?.explorerURL(tx: registro.depositTxHash)?.absoluteString, nomeDoDeposito: origem?.explorerName,
            entrega: registro.state == .arrived ? registro.settledTxHash.flatMap { hash in destino?.explorerURL(tx: hash)?.absoluteString } : nil,
            nomeDaEntrega: destino?.explorerName,
            vende: registro.from.flatMap { registro.asset.asset(on: $0) }.map(Troca.dto),
            chega: registro.to.flatMap { registro.asset.asset(on: $0) }.map(Troca.dto),
            resgatar: podeResgatar(registro) ? destino.map { preencher(Textos.t("Resgatar na %@"), $0.name) } : nil,
            removivel: registro.removable,
            parar: registro.tracked && BridgeEngine.stopsWithConfirmation(andamentos[registro.id]),
            textoDaParada: registro.route.isCCTP
                ? Textos.t("Se o USDC ainda não chegou à sua conta, não pare: o resgate, se for preciso, sai deste acompanhamento. Parada, a ponte sai de “Suas pontes” e fica em “Mostrar pontes paradas”, de onde volta com “Voltar a acompanhar”.")
                : Textos.t("A Escalibur deixa de conferir esta ponte, e ela sai de “Suas pontes”. Ela fica em “Mostrar pontes paradas”, de onde volta com “Voltar a acompanhar”. Se o valor chegar ou voltar, ele aparece no saldo e na Atividade das redes."),
            parada: registro.stopped
        )
    }

    /// O resgate do CCTP: a entrega da Circle falhou e a carteira aberta e a da ponte e assina (a de observar nao). Chamar com a
    /// trava.
    private func podeResgatar(_ registro: BridgeRecord) -> Bool {
        guard case .needsClaim? = andamentos[registro.id], registro.tracked, registro.route.isCCTP,
              let carteira, !carteira.isWatchOnly, carteira.id == registro.walletID, let destino = registro.to else { return false }
        return carteira.account(destino.chain) != nil
    }

    // MARK: Tirar da lista (19/12/2026)

    /// "Tirar da lista", a pedido do dono: so o registro terminado (`BridgeRecord.removable`) da carteira aberta. O que ainda
    /// pode estar a caminho nunca sai.
    func esquecer(_ id: String) {
        guard let uuid = UUID(uuidString: id) else { return }
        try? Sessao.shared.alterar { metadata in
            guard let alvo = metadata.bridges?.first(where: { $0.id == uuid }), alvo.removable,
                  alvo.walletID == metadata.selectedWalletID else { return }
            metadata.bridges?.removeAll { $0.id == uuid }
        }
        trava.withLock { andamentos[uuid] = nil }
    }

    /// "Parar de acompanhar", com a confirmacao do dono: so a ponte que nao fecha sozinha (`BridgeEngine.stopsWithConfirmation`;
    /// L8), da carteira aberta. O registro nao e apagado (re-auditoria de 19/12/2026, N2): sai de "Suas pontes", nao e mais lido
    /// na rede, e volta com `retomar`. No CCTP, o resgate sai dele.
    func parar(_ id: String) {
        guard let uuid = UUID(uuidString: id), trava.withLock({ BridgeEngine.stopsWithConfirmation(andamentos[uuid]) }) else { return }
        try? Sessao.shared.alterar { metadata in
            guard var lista = metadata.bridges, let indice = lista.firstIndex(where: { $0.id == uuid }), lista[indice].tracked,
                  lista[indice].walletID == metadata.selectedWalletID else { return }
            lista[indice].stoppedAt = Date()
            metadata.bridges = lista
        }
        trava.withLock { andamentos[uuid] = nil }
    }

    /// "Voltar a acompanhar": a ponte parada volta para "Suas pontes" e para a leitura, com a busca da cunhagem sem esperar.
    func retomar(_ id: String) {
        guard let uuid = UUID(uuidString: id) else { return }
        try? Sessao.shared.alterar { metadata in
            guard var lista = metadata.bridges, let indice = lista.firstIndex(where: { $0.id == uuid }), lista[indice].stoppedAt != nil,
                  lista[indice].walletID == metadata.selectedWalletID else { return }
            lista[indice].stoppedAt = nil
            metadata.bridges = lista
        }
        BridgeEngine.shared.searchMintSoon(uuid)
    }

    /// O painel do andamento abriu: a busca da cunhagem do CCTP nao espera o intervalo dela (N4).
    func abriuPainel(_ id: String) {
        guard let uuid = UUID(uuidString: id) else { return }
        BridgeEngine.shared.searchMintSoon(uuid)
    }

    /// O deposito recusado com certeza na primeira transmissao (`BridgeNothingSent`): nada saiu, e o registro gravado antes sai.
    private func tirar(_ id: UUID) {
        Sessao.shared.alterarOuDepois { metadata in metadata.bridges?.removeAll { $0.id == id } }
        trava.withLock { andamentos[id] = nil }
    }

    // MARK: O resgate do CCTP (19/12/2026)

    /// O resgate de uma ponte do CCTP cuja entrega a Circle deu como falha (docs/seguranca.md, 4.12), como o `BridgeClaimFlow`
    /// do iOS: uma transacao na rede de destino, `receiveMessage(mensagem, attestation)` no MessageTransmitterV2 da lista do
    /// app, assinada pelo dono como qualquer outra (autoteste, passphrase, PIN ou biometria). Tudo o que ela leva e conferido
    /// pelo motor (`BridgeEngine.planClaim`), e de novo antes de assinar e de transmitir (`CCTPClaimPlanner.matches`).
    enum EtapaDoResgate: String, Encodable { case montando, revisao, enviando, enviado, incerto }

    struct ResgateEmCurso {
        let registro: UUID
        let numero: Int
        var etapa: EtapaDoResgate = .montando
        var montado: BridgeClaim?
        var falha: String?
        var erro: String?
        var detalhe: String?
    }

    private func revisaoDoResgate(_ plano: SigningPlan, erro: String?, ativo: Asset?) -> Troca.Estado.Revisao {
        let review = plano.review
        let chega = review.incomingMinimum.flatMap { entrada in ativo.map { Fmt.cripto(entrada.amount, casas: $0.decimals, simbolo: $0.symbol) } }
        return Troca.Estado.Revisao(
            titulo: review.title, sai: nil, entra: chega,
            enderecos: review.lines.filter(\.verbatim).map { Troca.Estado.Linha(rotulo: $0.label, valor: $0.value) },
            linhas: review.lines.filter { !$0.verbatim }.map { Troca.Estado.Linha(rotulo: $0.label, valor: $0.value) }
                + [Troca.Estado.Linha(rotulo: Textos.t("Carteira"), valor: carteira?.name ?? "")],
            avisos: review.warnings.filter(\.shownInReview).map { Envio.textoDoAviso($0, chain: plano.chain, tipo: .tag) },
            transacoes: review.transactionCount, nota: Textos.t("Não feche o app até terminar."), erro: erro,
            fechada: nil, removerContrato: nil
        )
    }

    /// O plano e o desta ponte, desta carteira, com esta mensagem.
    private static func confereResgate(_ montado: BridgeClaim, registro: BridgeRecord, carteira: UUID?) -> Bool {
        guard let carteira, montado.recordID == registro.id, montado.plan.walletID == carteira, registro.walletID == carteira else { return false }
        return CCTPClaimPlanner.matches(montado.plan, record: registro, messageBytes: montado.messageBytes, attestation: montado.attestation,
                                        walletID: carteira)
    }

    func montarResgate(_ id: String) async {
        guard let uuid = UUID(uuidString: id), let registro = registros().first(where: { $0.id == uuid }) else { return }
        let numero = trava.withLock { () -> Int? in
            guard resgate?.etapa != .enviando else { return nil }
            // O resgate desta ponte ja saiu (ou ficou incerto) nesta tela: a tela recomposta nao monta outro (L2).
            if resgate?.registro == uuid, resgate?.etapa == .enviado || resgate?.etapa == .incerto { return nil }
            numeroDoResgate += 1
            resgate = ResgateEmCurso(registro: uuid, numero: numeroDoResgate)
            return numeroDoResgate
        }
        guard let numero else { return }
        avisar()
        defer { avisar() }
        let falhar = { (texto: String) in
            self.trava.withLock { if self.resgate?.numero == numero { self.resgate?.falha = texto } }
        }
        // So a carteira da ponte, aberta agora e que assina: a de observar nao resgata.
        guard let carteira = Sessao.shared.metadata.selectedWallet, !carteira.isWatchOnly, carteira.id == registro.walletID,
              let destino = registro.to, let conta = carteira.account(destino.chain) else {
            return falhar(Textos.t("Esta carteira não assina o resgate desta ponte."))
        }
        guard let vez = Sessao.shared.vez(de: carteira.id) else { return falhar(Textos.t("Não foi possível montar o resgate agora. Nada foi assinado.")) }
        await FilaDeNonces.podar(carteira: carteira.id, rede: destino.chain, endereco: conta.address, vez: vez)
        guard Sessao.shared.aindaNa(vez) else { return falhar(Textos.t("Não foi possível montar o resgate agora. Nada foi assinado.")) }
        // Pela moeda da rede (o gas): qualquer transacao desta conta ainda sem confirmar segura, inclusive o resgate anterior (L2).
        if let motivo = FilaDeNonces.motivoDoBloqueio(carteira: carteira.id, rede: destino.chain, endereco: conta.address, ativo: .native(destino.chain)) {
            return falhar(motivo)
        }
        do {
            let fila = FilaDeNonces.fila(Sessao.shared.metadata, carteira: carteira.id, rede: destino.chain, endereco: conta.address)
            let montado = try await BridgeEngine.shared.planClaim(registro, walletID: carteira.id, account: conta, nonceQueue: fila)
            guard Sessao.shared.aindaNa(vez) else { return falhar(Textos.t("Não foi possível montar o resgate agora. Nada foi assinado.")) }
            trava.withLock {
                guard resgate?.numero == numero else { return }
                guard Self.confereResgate(montado, registro: registro, carteira: carteira.id) else {
                    resgate?.falha = Textos.t("O resgate montado não confere com a sua ponte. Nada foi assinado.")
                    return
                }
                resgate?.montado = montado
                resgate?.etapa = .revisao
            }
        } catch {
            falhar((error as? LocalizedError)?.errorDescription ?? Textos.t("Não foi possível montar o resgate agora. Nada foi assinado."))
        }
    }

    func fecharResgate() {
        trava.withLock { if resgate?.etapa != .enviando { resgate = nil } }
    }

    func assinarResgate(_ credencial: Credencial, passphrase: SecureBytes?, folga: Int?) async throws {
        defer { passphrase?.wipe() }
        let todos = registros()
        let preparo = trava.withLock { () -> (BridgeClaim, BridgeRecord, Int, Bool)? in
            resgate?.erro = nil
            guard let atual = resgate, atual.etapa == .revisao, let montado = atual.montado,
                  let registro = todos.first(where: { $0.id == atual.registro }) else { return nil }
            guard Self.confereResgate(montado, registro: registro, carteira: carteira?.id) else {
                resgate?.erro = Textos.t("O resgate montado não confere com a sua ponte. Nada foi assinado.")
                return nil
            }
            return (montado, registro, atual.numero, montado.plan.isExpired())
        }
        guard let (montado, registro, numero, vencido) = preparo else {
            credencial.zerar()
            return
        }
        if vencido {
            credencial.zerar()
            passphrase?.wipe()
            PortaDaPassphrase.descartarEntregue()
            await montarResgate(registro.id.uuidString)
            trava.withLock { if resgate?.etapa == .revisao { resgate?.erro = Textos.t("Os dados da rede venceram. Confira de novo.") } }
            return
        }
        let plano = montado.plan
        let dona = Sessao.shared.metadata.wallets.first { $0.id == plano.walletID }
        guard SigningSelfTest.passed(for: plano) else { credencial.zerar(); throw SigningSelfTest.Failure() }
        let assinado = try PortaDaPassphrase.assinar(plano, carteira: dona, digitada: passphrase, folga: folga, credencial: credencial)
        // Travou entre assinar e enviar: nada sai.
        guard Sessao.shared.fase == .unlocked else { throw Sessao.Falha.travada }
        await transmitirResgate(assinado, montado: montado, registro: registro, numero: numero)
    }

    private func transmitirResgate(_ assinado: [SignedTransaction], montado: BridgeClaim, registro: BridgeRecord, numero: Int) async {
        let plano = montado.plan
        let contada = IntervaloDaTroca.shared.contar(carteira: plano.walletID)
        defer { IntervaloDaTroca.shared.terminou(contada) }
        guard trava.withLock({ () -> Bool in
            guard resgate?.numero == numero, resgate?.etapa == .revisao else { return false }
            resgate?.etapa = .enviando
            return true
        }) else { return }
        defer { avisar() }
        // Na fila de nonces e no registro da ponte ANTES de transmitir: a transmissao sem resposta pode ter chegado a rede.
        guard let conta = Sessao.shared.metadata.wallets.first(where: { $0.id == plano.walletID })?.account(plano.chain),
              let hash = assinado.last?.id,
              FilaDeNonces.anotar(carteira: plano.walletID, rede: plano.chain, endereco: conta.address, plano: plano, assinado: assinado,
                                  privada: plano.chain.evmChainID == 1) else {
            trava.withLock {
                guard resgate?.numero == numero else { return }
                resgate?.erro = Textos.t("Não foi possível preparar o envio.")
                resgate?.etapa = .revisao
            }
            return
        }
        // A marca que nao foi gravada: nada sai, e a fila desta assinatura sai (L5).
        guard marcarResgate(registro.id, hash: hash) else {
            FilaDeNonces.esquecer(carteira: plano.walletID, rede: plano.chain, endereco: conta.address, hashes: [hash])
            trava.withLock {
                guard resgate?.numero == numero else { return }
                resgate?.erro = Textos.t("Não foi possível preparar o envio.")
                resgate?.etapa = .revisao
            }
            return
        }
        avisar()
        do {
            _ = try await BridgeEngine.shared.submitClaim(assinado, claim: montado, record: registro)
            trava.withLock { if resgate?.numero == numero { resgate?.etapa = .enviado } }
        } catch let nada as BridgeNothingSent {
            // Recusado com certeza: nada saiu. A marca e a fila saem, e a tela volta ao comeco, com o motivo.
            FilaDeNonces.esquecer(carteira: plano.walletID, rede: plano.chain, endereco: conta.address, hashes: [hash])
            marcarResgate(registro.id, hash: nil)
            trava.withLock {
                guard resgate?.numero == numero else { return }
                resgate?.montado = nil
                resgate?.falha = nada.message
                resgate?.etapa = .montando
            }
        } catch {
            trava.withLock {
                guard resgate?.numero == numero else { return }
                resgate?.detalhe = (error as? LocalizedError)?.errorDescription
                resgate?.etapa = .incerto
            }
        }
    }

    /// O resgate assinado, anotado ANTES de transmitir: o acompanhamento confere ele no destino. `nil`: recusado com certeza.
    /// `false`: a marca nao foi gravada (o registro sumiu ou a gravacao falhou), e quem transmite nao transmite (L5).
    @discardableResult
    private func marcarResgate(_ id: UUID, hash: String?) -> Bool {
        var marcado = false
        do {
            try Sessao.shared.alterar { metadata in
                guard var lista = metadata.bridges, let indice = lista.firstIndex(where: { $0.id == id }) else { return }
                lista[indice].claimTxHash = hash?.lowercased()
                lista[indice].claimedAt = hash == nil ? nil : Date()
                metadata.bridges = lista
                marcado = true
            }
        } catch {
            return false
        }
        guard marcado else { return false }
        trava.withLock { andamentos[id] = hash == nil ? .needsClaim : .claiming }
        return true
    }
}

// MARK: A ponte

extension Ponte {
    static func chamar(_ metodo: String, _ pedido: JSONValue) throws -> Data {
        let ponte = Ponte.shared
        switch metodo {
        case "ponte.estado": break
        case "ponte.definir": ponte.definir(pedido)
        case "ponte.cotar": Nucleo.esperarSemErro { await ponte.cotar(pedido["chave"]?.stringValue ?? "") }
        case "ponte.revisar": Nucleo.esperarSemErro { await ponte.revisar() }
        case "ponte.remontar": Nucleo.esperarSemErro { await ponte.remontar() }
        case "ponte.retransmitir": Nucleo.esperarSemErro { await ponte.retransmitir() }
        case "ponte.atualizar": Nucleo.esperarSemErro { await ponte.atualizarPontes() }
        case "ponte.fechar": ponte.fechar()
        case "ponte.esquecer": ponte.esquecer(pedido["id"]?.stringValue ?? "")
        case "ponte.parar": ponte.parar(pedido["id"]?.stringValue ?? "")
        case "ponte.retomar": ponte.retomar(pedido["id"]?.stringValue ?? "")
        case "ponte.painel": ponte.abriuPainel(pedido["id"]?.stringValue ?? "")
        case "ponte.resgate.montar": Nucleo.esperarSemErro { await ponte.montarResgate(pedido["id"]?.stringValue ?? "") }
        case "ponte.resgate.fechar": ponte.fecharResgate()
        default: throw Nucleo.Falha(erro: "metodo desconhecido: \(metodo)")
        }
        return try retrato()
    }

    /// "ponte.assinar": a credencial e, na carteira com passphrase, a passphrase depois dela.
    static func assinar(_ credencial: Credencial, passphrase: SecureBytes?, folga: Int?) throws -> Data {
        let pedido = Embrulho((credencial, passphrase))
        try esperar { try await Ponte.shared.assinar(pedido.valor.0, passphrase: pedido.valor.1, folga: folga) }
        return try retrato()
    }

    /// "ponte.resgate.assinar": o resgate do CCTP, com a mesma credencial e passphrase da ponte.
    static func assinarResgate(_ credencial: Credencial, passphrase: SecureBytes?, folga: Int?) throws -> Data {
        let pedido = Embrulho((credencial, passphrase))
        try esperar { try await Ponte.shared.assinarResgate(pedido.valor.0, passphrase: pedido.valor.1, folga: folga) }
        return try retrato()
    }

    private static func retrato() throws -> Data {
        let numero = contagem.withLock { () -> Int in
            ultimoNumero += 1
            return ultimoNumero
        }
        let metadata = Sessao.shared.metadata
        let carteira = metadata.selectedWallet
        return try Nucleo.json(Retrato(numero: numero, ponte: Ponte.shared.estado(), moeda: metadata.settings.currency,
                                       pedePassphrase: PortaDaPassphrase.precisa(carteira), nomeDaCarteira: carteira?.name ?? "",
                                       semConferencia: PortaDaPassphrase.semConferencia(carteira)))
    }

    private static let contagem = NSLock()
    nonisolated(unsafe) private static var ultimoNumero = 0

    func avisar() {
        if Sessao.shared.fase != .unlocked { trava.withLock { limparSePuder() } }
        guard let json = try? Self.retrato() else { return }
        Eventos.emitir("ponte", json)
    }

    struct Retrato: Encodable {
        let numero: Int
        let ponte: Estado
        let moeda: String
        let pedePassphrase: Bool
        let nomeDaCarteira: String
        /// A carteira com passphrase que esta versao nao confere: a tela recusa antes de pedir a passphrase e o PIN.
        let semConferencia: Bool
    }
}
