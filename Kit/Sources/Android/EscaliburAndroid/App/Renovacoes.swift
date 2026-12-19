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
    /// Deixadas para depois nesta abertura do app. L-7 (17/12/2026): guardadas so pela `marca` do id, e nao pelo id (o UID da
    /// CoW traz o endereco do dono, e o travar guarda estas listas de proposito).
    nonisolated(unsafe) private static var depois: Set<String> = []
    /// O sal das marcas, sorteado uma vez por processo. Sem o sorteio (17/12/2026), nil: nenhuma marca e guardada (o "Agora nao"
    /// nao fica lembrado e a pergunta volta), em vez de um sal fixo que deixaria o id adivinhavel.
    private static let salDasMarcas: [UInt8]? = try? SecureRandom.bytes(32)

    /// L-7: o resumo com sal do id de uma ordem (ou de um registro de troca) adiada: a lista guardada com o app travado nao
    /// tem endereco. nil sem o sal.
    private static func marca(_ id: String) -> String? {
        salDasMarcas.map { Hex.encode(Array(Hash.hmacSHA256(key: $0, data: Array(id.utf8)).prefix(16))) }
    }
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
    /// `plano` nil (L1 da auditoria 9): a ordem que uma tentativa anterior criou, so pelo UID da CoW (`LimitRenewal(plan:ids:request:)`).
    static func registrar(_ ids: [String], plano: SigningPlan?, pedido: LimitOrderRequest, avisar: Bool, epoca: Int) {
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
    ///
    /// `travando` (bug hunt 20): o travar guarda as adiadas ("Agora nao") desta carteira; o apagar tudo as tira.
    static func esquecer(carteira: UUID?, travando: Bool = false) {
        trava.withLock {
            guard let carteira else {
                vencidas = []
                // Re-auditoria R6: travado, nada das trocas prontas nem da ultima conferencia fica na memoria.
                trocasProntas = []
                trocasPresas = []
                ultimaConferencia = nil
                avisosDeTroca = []
                // L9 (17/12/2026): os ids das tentativas vistas ausentes tambem. Sem a hora anotada, a proxima leitura anota de
                // novo e o veredito "ausente" so vem na seguinte (`LimitReplacements.settle`): apagar so atrasa, nunca causa.
                tentativasAusentes = [:]
                // LOW-1: a contagem das leituras sem resposta tambem (recomecar so atrasa o "Desistir").
                leiturasSemResposta = [:]
                // F1 da auditoria 8: e a hora da primeira delas.
                primeiraSemResposta = [:]
                if !travando {
                    depois = []
                    trocasAdiadas = []
                    carteiraDosAvisos = nil
                }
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

    /// L4 do iOS: o texto da linha da ordem nas duas que venceu e nao foi refeita.
    static var nasDuasNaoRenovada: String {
        Textos.t("O prazo desta ordem nas duas (CoW e 1inch) acabou, e ela não foi refeita: o app não conseguiu provar na rede que nenhuma das duas partes executou. Confira o saldo e, se ainda quiser vender, crie a ordem de novo.")
    }

    /// L4: tira o registro de refazer e deixa a linha no cartao das que nao foram renovadas, na mesma gravacao. Recusada a
    /// gravacao, nada muda, e a proxima leitura tenta de novo.
    private static func esquecerAnotando(_ registro: LimitRenewal, motivo: String) {
        let feito = (try? Sessao.shared.alterar { metadata -> Bool in
            guard metadata.wallets.contains(where: { $0.id == registro.walletID }) else { return false }
            metadata.limitRenewals?.removeAll { $0.orderID == registro.orderID }
            anotarSolta(registro, motivo: motivo, estado: .unknown, em: &metadata)
            return true
        }) ?? false
        guard feito else { return }
        VigiaDeOrdens.desmarcarFimDoPrazo(registro.orderID)
        trava.withLock { vencidas.removeAll { $0.registro.orderID == registro.orderID } }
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
        guard Sessao.shared.fase == .unlocked, let carteira = Sessao.shared.metadata.selectedWallet, !carteira.isWatchOnly,
              let vez = Sessao.shared.vez(de: carteira.id) else { return }
        // A vez da carteira (17/12/2026): outra escolhida (a com passphrase, por exemplo) ou travado no meio, nenhuma ordem mais
        // desta vai a rede, e a lista das vencidas nao e trocada pela metade. De ou para uma carteira com passphrase, o primeiro
        // pedido espera o intervalo da troca (`IntervaloDaTroca`).
        guard let licenca = await IntervaloDaTroca.shared.licenca(carteira, enquanto: { Sessao.shared.aindaNa(vez) }) else { return }
        defer { IntervaloDaTroca.shared.terminou(licenca) }
        // As trocas de ordem que morreram na espera (M4): a pergunta, ou o aviso de que sairam.
        await atualizarTrocas()
        guard Sessao.shared.aindaNa(vez) else { return }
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
            guard Sessao.shared.aindaNa(vez) else { return }
            // Pela rede, em qualquer livro (`renewalLeft`, como no iOS): sem resposta, fica para a proxima vez. O relogio do
            // aparelho (o `expiresAt <= agora` acima) e so o filtro de quais registros vale a pena ler: quem diz que a ordem
            // venceu e a hora da rede, dentro do `renewalLeft` (pentest final de 07/12/2026).
            let resposta = await motor.renewalLeft(registro, account: conta, now: agora)
            // A resposta que chegou depois da troca de carteira nao muda nada (a proxima abertura desta le de novo).
            guard Sessao.shared.aindaNa(vez) else { return }
            switch resposta {
            case .unknown, .open:
                continue
            case .done(let executada):
                // L4 do iOS (pedido K2, 17/12/2026): a ordem nas duas que venceu sem prova de que nenhuma parte executou nao e
                // refeita, e nao sai calada: fica a linha no cartao das que nao foram renovadas, com o motivo, ate o dono
                // dispensar.
                if registro.book == .both, !executada {
                    esquecerAnotando(registro, motivo: Self.nasDuasNaoRenovada)
                } else {
                    esquecer(registro.orderID)
                }
            case .redo(let resta, let fracao):
                achadas.append(Vencida(registro: registro, rede: rede, vende: vende, compra: compra, quantia: resta,
                                       minimo: minimo(registro, resta: resta), fracao: fracao))
            }
        }
        // A carteira ainda e a escolhida, ainda existe e o app nao travou no meio.
        let metadata = Sessao.shared.metadata
        guard Sessao.shared.aindaNa(vez), metadata.wallets.contains(where: { $0.id == carteira.id }) else { return }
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
        let carteira = Sessao.shared.metadata.selectedWalletID
        trava.withLock {
            trocarCarteiraDosAvisos(carteira)
            if let marcada = marca(id) { depois.insert(marcada) }
        }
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
        let pendentes = daEscolhida(trava.withLock { vencidas.filter { registro in marca(registro.registro.orderID).map { !depois.contains($0) } ?? true } })
        guard let v = pendentes.first else { return nil }
        let quantia = Saldos.decimal(v.quantia, casas: v.vende.decimals)
        let alvo = quantia > 0 ? Saldos.decimal(v.minimo, casas: v.compra.decimals) / quantia : 0
        // O mercado ja paga mais que o preco da ordem: refeita, ela sai na hora.
        var abaixo = false
        if let precoDaVenda = Saldos.shared.precoFirme(v.vende), let precoDaCompra = Saldos.shared.precoFirme(v.compra), precoDaVenda > 0, precoDaCompra > 0, alvo > 0 {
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
    /// I5 da auditoria 6 (18/12/2026): as trocas com a tentativa da ordem nova sem resposta da rede (`orderPresence` `.unknown`)
    /// ha mais de um dia desde a ultima tentativa (ids antigos do XRP Ledger, uma Sequence usada por outra transacao com o
    /// historico podado). Nunca ficam prontas; sem isto, o registro ficava para sempre, sem nada na tela. O dono pode desistir
    /// (so o registro local sai; nada e enviado).
    nonisolated(unsafe) private static var trocasPresas: [LimitRenewal] = []
    static let esperaParaDesistir: TimeInterval = 24 * 60 * 60

    /// LOW-1 da auditoria 7 (18/12/2026, como o `stuckPasses` do iOS): em quantas leituras inteiras desta abertura a rede precisa
    /// nao saber dizer da mesma tentativa para o "Desistir".
    static let leiturasParaDesistir = 2

    /// F1 da auditoria 8 (18/12/2026, como no iOS): quanto tempo as leituras sem resposta desta abertura precisam cobrir, da
    /// primeira a de agora, para o "Desistir". Duas leituras segundos uma da outra, num so momento sem internet logo depois de
    /// o app ficar um dia fechado, nao sao a rede sem resposta.
    static let janelaSemResposta: TimeInterval = 30 * 60

    /// F1: as leituras sem resposta desta abertura cobrem `janelaSemResposta` desde a primeira (`primeira`). Uma primeira no
    /// futuro (relogio que voltou) conta como agora.
    static func cobreJanela(_ primeira: Date?, agora: Date) -> Bool {
        guard let primeira else { return false }
        return agora.timeIntervalSince(min(primeira, agora)) >= janelaSemResposta
    }

    /// I5: a troca espera so pela resposta da rede sobre a tentativa (nem ausente vista, nem a lista sem leitura), ha mais de
    /// `esperaParaDesistir` desde a ultima tentativa.
    /// LOW-1: e a rede sem resposta ha mais de `esperaParaDesistir` contados da PRIMEIRA leitura `.unknown` desta tentativa
    /// (`presenceUnknownSince`, que uma resposta apaga), em pelo menos `leiturasParaDesistir` leituras desta abertura
    /// (`semResposta`). Antes, uma so leitura sem rede um dia depois da tentativa (o app aberto sem internet) bastava.
    /// F1 da auditoria 8: e essas leituras desta abertura cobrem `janelaSemResposta` desde a primeira (`primeiraSemResposta`).
    static func presa(_ registro: LimitRenewal, _ lida: LimitReplacements.Settled, semResposta: Int, primeiraSemResposta: Date?,
                      agora: Date) -> Bool {
        guard let troca = registro.replacement, troca.newOrderIDs?.isEmpty ?? true, !(troca.attemptedOrderIDs ?? []).isEmpty,
              lida.waiting.contains(troca.oldOrderID), !lida.absent.contains(troca.oldOrderID), !lida.created.contains(troca.oldOrderID),
              troca.presenceUnknown(longerThan: esperaParaDesistir, now: agora), semResposta >= leiturasParaDesistir,
              cobreJanela(primeiraSemResposta, agora: agora)
        else { return false }
        return agora.timeIntervalSince(troca.attemptedAt ?? troca.savedAt) > esperaParaDesistir
    }

    /// LOW-1: o registro gravado e o lido sao o mesmo, fora da hora da primeira leitura sem resposta (`presenceUnknownSince`),
    /// que a leitura grava e apaga sem mudar a tentativa.
    static func mesmoRegistro(_ um: LimitRenewal, _ outro: LimitRenewal) -> Bool {
        var um = um, outro = outro
        um.replacement?.presenceUnknownSince = nil
        outro.replacement?.presenceUnknownSince = nil
        return um == outro
    }
    /// Bug hunt 20: o "Agora nao" vale enquanto o processo vive, para a carteira em que foi dado (o travar nao o desfaz; a
    /// faixa e os cartoes da lista seguem como a volta). Outra carteira escolhida: as adiadas desta saem.
    nonisolated(unsafe) private static var trocasAdiadas: Set<String> = []
    /// Bug hunt 7: um aviso por antiga (a mesma troca lida de novo nao conta duas vezes).
    nonisolated(unsafe) private static var avisosDeTroca: [(antiga: String, texto: String)] = []
    /// A carteira das adiadas (`depois`, `trocasAdiadas`) e dos avisos de troca.
    nonisolated(unsafe) private static var carteiraDosAvisos: UUID?
    /// Bug hunt 2: uma leitura das trocas em curso.
    nonisolated(unsafe) private static var lendoTrocas = false

    /// Bug hunt 5: quantas trocas da carteira escolhida estao prontas.
    static func prontasDaCarteira() -> Int {
        let dona = Sessao.shared.metadata.selectedWalletID
        return trava.withLock { trocasProntas.filter { $0.walletID == dona }.count }
    }

    /// Uma leitura das trocas em curso agora (a oferta de remover a autorizacao espera ela terminar).
    static var lendo: Bool { trava.withLock { lendoTrocas } }

    /// Outra carteira escolhida: as adiadas e os avisos da de antes saem. Chamar com a trava.
    private static func trocarCarteiraDosAvisos(_ carteira: UUID?) {
        guard carteira != carteiraDosAvisos else { return }
        carteiraDosAvisos = carteira
        depois = []
        trocasAdiadas = []
        avisosDeTroca = []
    }

    /// Bug hunt 7: o aviso de troca que saiu entra uma vez (o mesmo texto de varias trocas vira um aviso so). Chamar com a trava.
    private static func anotarAviso(_ aviso: String, antiga: String?) {
        let chave = antiga?.lowercased() ?? aviso
        avisosDeTroca.removeAll { $0.antiga == chave }
        avisosDeTroca.append((chave, aviso))
    }

    /// Bug hunt 2: `ler` para cada item, ate `largura` ao mesmo tempo, na ordem dos itens.
    static func lerEmParalelo<T: Sendable, R: Sendable>(_ itens: [T], largura: Int, _ ler: @escaping @Sendable (T) async -> R) async -> [R] {
        await withTaskGroup(of: (Int, R).self) { grupo in
            var saida = [R?](repeating: nil, count: itens.count)
            var proximo = 0
            for _ in 0..<min(max(1, largura), itens.count) {
                let i = proximo
                proximo += 1
                grupo.addTask { (i, await ler(itens[i])) }
            }
            while let (i, valor) = await grupo.next() {
                saida[i] = valor
                if proximo < itens.count {
                    let j = proximo
                    proximo += 1
                    grupo.addTask { (j, await ler(itens[j])) }
                }
            }
            return saida.compactMap { $0 }
        }
    }

    /// Bug hunt 9: a troca desta antiga esta pronta (a prova lida), e nao so em curso.
    static func estaPronta(antiga: String) -> Bool {
        trava.withLock { trocasProntas.contains { $0.replacement?.oldOrderID.lowercased() == antiga.lowercased() } }
    }

    /// Grava o registro antes de o cancelamento sair. Recusada (travado, gravacao que falhou), o erro sobe e nada e enviado. A
    /// carteira com passphrase grava como os registros de refazer de sempre, sem aviso do sistema.
    /// Pentest de 15/12/2026, N1 (como no iOS): so grava se nenhuma outra troca em curso (o lote, outra tela) segura a antiga
    /// ou a irma, na mesma gravacao (`LimitReplacements.addingSingle`); senao o erro com `LimitReplacements.inProgress` sobe e
    /// nada e cancelado. `propriaHora`: a hora do registro que ESTA tela ja gravou (o reenvio). Devolve a hora do gravado.
    @discardableResult
    static func gravarTroca(nova: LimitOrderRequest, antiga: OpenOrder, transacao: String?, refazer: Bool, propriaHora: Date? = nil) throws -> Date {
        guard Sessao.shared.fase == .unlocked else { throw SendEngineError.message(LimitReplacements.notSaved) }
        if let recusa = segura(antiga, propriaHora: propriaHora) { throw SendEngineError.message(recusa) }
        let faixa = antiga.venue == .oneInch ? Troca.faixaUmInch(de: antiga) : antiga.siblingID.flatMap { _ in Troca.faixaDaGemea(de: antiga) }
        let registro = LimitReplacements.record(walletID: nova.walletID, chainID: nova.chain.id, sellAssetID: nova.sell.id,
                                                buyAssetID: nova.buy.id, amountIn: nova.amountIn, minimumOut: nova.minimumOut,
                                                validFor: nova.validFor, venue: nova.venue, old: antiga, cancelTransaction: transacao,
                                                oneInchSlot: faixa, renewLimit: refazer)
        try Sessao.shared.alterar { metadata in
            metadata.limitRenewals = try LimitReplacements.addingSingle(registro, old: antiga, to: metadata.limitRenewals ?? [],
                                                                        ownSavedAt: propriaHora) { _ in }
            // Pedido do dono de 17/12/2026 (como no iOS): as moedas fora da lista da ordem nova ficam guardadas com o registro.
            RenovacaoEmLote.lembrarMoedas([nova.sell, nova.buy], dos: metadata.limitRenewals ?? [], carteira: nova.walletID, em: &metadata)
        }
        return registro.replacement?.savedAt ?? Date()
    }

    /// Pentest de 15/12/2026, N1 e M1 (como no iOS): o texto da recusa quando a ordem (ou a irma) esta numa troca em curso (o
    /// registro, de qualquer tela) ou nas maos do lote vivo (`emLote`, que inclui a ordem que fica de uma gemea sem antiga).
    /// nil: livre para editar, renovar, criar a gemea e cancelar.
    static func segura(_ ordem: OpenOrder, propriaHora: Date? = nil) -> String? {
        segura(ids: [ordem.id, ordem.siblingID].compactMap { $0 }, propriaHora: propriaHora)
    }

    static func segura(ids: [String], propriaHora: Date? = nil) -> String? {
        let baixos = ids.map { $0.lowercased() }
        if trava.withLock({ baixos.contains { emLote[$0] != nil } }) { return LimitReplacements.inProgress }
        let lista = Sessao.shared.metadata.limitRenewals ?? []
        return LimitReplacements.blocking(baixos, in: lista, ownSavedAt: propriaHora) == nil ? nil : LimitReplacements.inProgress
    }

    static func anotarCancelamentoDaTroca(antiga: String, referencia: CoWCancelReference) {
        Sessao.shared.alterarOuDepois { metadata in
            guard let lista = metadata.limitRenewals else { return }
            metadata.limitRenewals = LimitReplacements.updatingCoWCancel(oldOrderID: antiga, transaction: referencia.transaction,
                                                                         base: referencia.base, in: lista)
        }
    }

    /// M1 das ordens (revisao final de 08/12/2026, como no iOS): os ids da ordem NOVA, do plano assinado, no registro da troca
    /// ANTES do envio da etapa 2. Auditoria 4 do Kit (17/12/2026), item 4: a gravacao recusada SEGURA o envio (false): sem os
    /// ids anotados, uma ordem criada com o app morto logo depois nao seria reconhecida, e a retomada criaria outra igual.
    ///
    /// Revisao de 17/12/2026, L-4: o "anotado" so com algo anotado de verdade. Sem ids (o plano nao diz qual ordem cria), ou sem
    /// o registro da troca desta antiga na lista, `.semRegistro`: quem chama para antes de enviar, com o texto proprio.
    /// `mudou` (auditoria 8 de 18/12/2026, item 3): a tentativa gravada no registro nao e mais a que a tela conferiu (outra
    /// tela, o lote, anotou outra depois): nada foi anotado, e nada sai.
    enum Anotacao { case anotada, gravacaoRecusada, semRegistro, mudou }

    private struct SemRegistro: Error {}
    private struct MudouAntes: Error {}

    /// A tentativa gravada no registro da troca desta antiga (`LimitReplacements.absenceKey`); "" sem o registro.
    static func chaveDaTentativa(antiga: String) -> String {
        let id = LimitRenewal.replacementPrefix + antiga
        return Sessao.shared.metadata.limitRenewals?.first { $0.orderID == id }?.replacement.map(LimitReplacements.absenceKey) ?? ""
    }

    /// Item 3 da auditoria 8: `esperada`, a tentativa gravada que a tela conferiu (`chaveDaTentativa`), comparada DENTRO da
    /// gravacao que anota: outra anotada no meio (o lote, outra tela), `.mudou`, e nada muda. Devolve tambem a tentativa gravada
    /// depois desta anotacao (a da propria tela, que o reenvio e a remontagem conferem).
    static func anotarTentativa(antiga: String, ids: [String], esperada: String?) -> (Anotacao, chave: String?) {
        guard !ids.isEmpty else { return (.semRegistro, nil) }
        let chave: String
        do {
            chave = try Sessao.shared.alterar { (metadata: inout Metadata) -> String in
                let id = LimitRenewal.replacementPrefix + antiga
                guard let lista = metadata.limitRenewals, let gravada = lista.first(where: { $0.orderID == id })?.replacement else {
                    throw SemRegistro()
                }
                guard LimitReplacements.absenceKey(gravada) == esperada else { throw MudouAntes() }
                // Auditoria de 17/12/2026, M1 (como no iOS): a hora da tentativa vai junto (`at`), e a ausencia vista de uma
                // tentativa anterior nao conta como a primeira leitura desta (nem o resultado guardado da conferencia).
                let nova = LimitReplacements.notingAttempt(oldOrderID: antiga, ids: ids, in: lista, at: Date())
                metadata.limitRenewals = nova
                return nova.first { $0.orderID == id }?.replacement.map(LimitReplacements.absenceKey) ?? ""
            }
        } catch is SemRegistro {
            return (.semRegistro, nil)
        } catch is MudouAntes {
            return (.mudou, nil)
        } catch {
            return (.gravacaoRecusada, nil)
        }
        let baixa = antiga.lowercased()
        trava.withLock {
            tentativasAusentes = tentativasAusentes.filter { $0.key != antiga && !$0.key.hasPrefix(antiga + "|") }
            leiturasSemResposta = leiturasSemResposta.filter { !$0.key.hasPrefix(antiga + "|") }
            primeiraSemResposta = primeiraSemResposta.filter { !$0.key.hasPrefix(antiga + "|") }
            ultimaConferencia = nil
            // Item 3 da auditoria 8 (como o `noteAttempt` do iOS): a troca com uma tentativa nova deixa de estar pronta (e de ser
            // perguntada, sozinha ou no lote) e de estar presa, ate a leitura das trocas provar a tentativa ausente em duas
            // leituras e ler a prova de novo. A tela que anotou segue: o "Enviar de novo" manda os mesmos bytes.
            trocasProntas.removeAll { $0.replacement?.oldOrderID.lowercased() == baixa }
            trocasPresas.removeAll { $0.replacement?.oldOrderID.lowercased() == baixa }
        }
        return (.anotada, chave)
    }

    /// Item 3 da auditoria 8 (como o `closeAsCreated` do iOS): a etapa 2 achou na rede a ordem nova de uma tentativa anterior. O
    /// registro sai como criado, como na leitura das trocas (`trocasJaCriadas`: recusada a gravacao, a leitura seguinte tenta de
    /// novo e nunca pergunta), com os ids confirmados nos outros registros como de outra troca.
    static func fecharComoCriada(antiga: String, novas: [String]) {
        let saiu = esquecerTroca(antiga: antiga, novas: novas)
        trava.withLock { if saiu { trocasJaCriadas.remove(antiga) } else { trocasJaCriadas.insert(antiga) } }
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
    /// LOW-1 da auditoria 7 (como o `unknownPasses` do iOS): em quantas leituras inteiras DESTA abertura do app a rede nao soube
    /// dizer da tentativa (`.unknown`), pela chave da tentativa (`LimitReplacements.absenceKey`). Uma resposta zera.
    nonisolated(unsafe) private static var leiturasSemResposta: [String: Int] = [:]
    /// F1 da auditoria 8 (18/12/2026): a hora da PRIMEIRA leitura inteira desta abertura em que a rede nao soube dizer da
    /// tentativa, pela mesma chave. Sai junto com a contagem: ao travar, numa tentativa nova e em qualquer resposta.
    nonisolated(unsafe) private static var primeiraSemResposta: [String: Date] = [:]

    /// LOW-1: o que a rede disse da tentativa de um registro numa leitura, com a chave da tentativa lida.
    struct LidaDaPresenca: Sendable {
        let chave: String
        let presenca: OrderPresence
    }
    private struct NadaMudou: Error {}

    /// LOW-1 (como o `notePresence` do iOS): conta as leituras sem resposta desta abertura e grava a hora da primeira leitura
    /// sem resposta da tentativa (`presenceUnknownSince`, uma gravacao por tentativa), apagando-a quando a rede responde (grava
    /// so se estava marcada). So no registro cuja tentativa gravada ainda e a lida (a mesma chave): uma tentativa anotada no
    /// meio ja saiu sem a marca (`notingAttempt`). Nao mexe nos ids, em `attemptedAt` nem na chave da tentativa. So de uma
    /// leitura inteira; sem trava nenhuma dentro da gravacao.
    private static func anotarPresencas(_ lidas: [String: LidaDaPresenca]) {
        guard !lidas.isEmpty else { return }
        let vivas = (Sessao.shared.metadata.limitRenewals ?? []).compactMap { $0.replacement.map(LimitReplacements.absenceKey) }
        let agoraDaLeitura = Date()
        trava.withLock {
            for lida in lidas.values {
                if lida.presenca == .unknown {
                    leiturasSemResposta[lida.chave, default: 0] += 1
                    // F1: a primeira leitura sem resposta desta abertura, desta tentativa (as seguintes nao mudam a hora).
                    if primeiraSemResposta[lida.chave] == nil { primeiraSemResposta[lida.chave] = agoraDaLeitura }
                } else {
                    leiturasSemResposta[lida.chave] = nil
                    primeiraSemResposta[lida.chave] = nil
                }
            }
            leiturasSemResposta = leiturasSemResposta.filter { vivas.contains($0.key) }
            primeiraSemResposta = primeiraSemResposta.filter { vivas.contains($0.key) }
        }
        // Recusada (travado, disco) ou sem nada a mudar: nada e gravado; sem a hora gravada, nenhuma troca fica presa.
        _ = try? Sessao.shared.alterar { metadata in
            guard let lista = metadata.limitRenewals else { throw NadaMudou() }
            let agora = Date()
            var mudou = false
            metadata.limitRenewals = lista.map { registro in
                guard let lida = lidas[registro.orderID], var troca = registro.replacement,
                      LimitReplacements.absenceKey(troca) == lida.chave else { return registro }
                switch lida.presenca {
                case .unknown:
                    guard troca.presenceUnknownSince == nil else { return registro }
                    troca.presenceUnknownSince = agora
                case .exists, .absent:
                    guard troca.presenceUnknownSince != nil else { return registro }
                    troca.presenceUnknownSince = nil
                }
                mudou = true
                var novo = registro
                novo.replacement = troca
                return novo
            }
            if !mudou { throw NadaMudou() }
        }
    }

    /// C4 (B4, como no iOS): as trocas que `alreadyCreated` achou com a ordem nova ja criada e cuja retirada a gravacao recusou.
    /// A retirada e tentada de novo na proxima leitura, e a pergunta "Criar a ordem nova?" nunca aparece para elas.
    nonisolated(unsafe) private static var trocasJaCriadas: Set<String> = []

    /// Tira o registro da troca. A gravacao que falha (ou o app travado no meio) nao e engolida: o registro fica, para a proxima
    /// leitura tentar de novo, e o resultado diz se saiu.
    ///
    /// `novas` (M3 do fecho de 08/12/2026, como no iOS): os ids da ordem NOVA que a etapa 2 acabou de enviar. O registro sai e
    /// eles ficam nos outros registros de troca da carteira como ordens que nao sao deles (`LimitReplacements.finishing`); com
    /// a gravacao recusada, ficam lembrados na memoria (`trocasJaCriadas`), e a pergunta nunca aparece para esta troca.
    ///
    /// `motivo` (auditoria de 16/12/2026, F2): a troca tirada SEM criar a ordem nova deixa o aviso persistente (`TrocaSolta`)
    /// na MESMA gravacao que tira o registro; nil so quando a ordem nova saiu (ou o dono desistiu na tela).
    ///
    /// `estranhas` (I-e da auditoria 7, 18/12/2026, como o `discardStuck` do iOS): ids que talvez tenham virado ordem (as
    /// tentativas de uma troca presa que o dono desistiu) ficam nos outros registros de troca da carteira como de outra troca
    /// (`LimitReplacements.notingForeign`), na mesma gravacao, sem virar "criada" desta. `seAinda`: a gravacao so sai com o
    /// registro gravado ainda passando nela (e a carteira dele a escolhida); senao nada muda. Sem trava nenhuma dentro.
    /// `presa` (F2 da auditoria 8): o cartao e o de uma troca presa que o dono desistiu (`TrocaSolta.desistidaPresa`).
    @discardableResult
    static func esquecerTroca(antiga: String, novas: [String] = [], motivo: String? = nil, estado: RenewOldOrderState? = nil,
                              estranhas: [String] = [], presa: Bool = false, seAinda: ((LimitRenewal) -> Bool)? = nil) -> Bool {
        trava.withLock { trocasProntas.removeAll { $0.replacement?.oldOrderID == antiga } }
        do {
            try Sessao.shared.alterar { metadata in
                guard let lista = metadata.limitRenewals else { return }
                let registro = lista.first { $0.replacement?.oldOrderID.lowercased() == antiga.lowercased() }
                if let seAinda {
                    guard let registro, registro.walletID == metadata.selectedWalletID, seAinda(registro) else { throw MudouAntes() }
                }
                metadata.limitRenewals = LimitReplacements.finishing(oldOrderID: antiga, newIDs: novas, in: lista)
                if !estranhas.isEmpty, let registro {
                    metadata.limitRenewals = LimitReplacements.notingForeign(estranhas, wallet: registro.walletID,
                                                                             in: metadata.limitRenewals ?? [])
                }
                if let motivo, let registro { anotarSolta(registro, motivo: motivo, estado: estado, presa: presa, em: &metadata) }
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

    /// L1 da auditoria 9: a troca que a leitura achou com a ordem nova ja criada, e cujo registro acabou de sair. O que e certo sem
    /// a revisao que a enviou: o registro de refazer da antiga e o aviso do fim do prazo dela saem (a antiga foi trocada); e a nova
    /// e acompanhada pelos avisos de 24 horas e de executada (fora a carteira com passphrase) so quando ESTA leitura viu existir a
    /// tentativa gravada, de um UID da CoW so. O "Refazer quando vencer" da nova nao entra daqui: a leitura nao tem o plano
    /// assinado nem o pedido que a criou (o prazo da gemea e o da separada sao outros), e um registro errado refaria a ordem
    /// com outros termos. Sem trava nenhuma.
    private static func depoisDaCriada(_ registro: LimitRenewal, lida: LidaDaPresenca?, carteira: WalletMeta, epoca: Int) {
        guard let troca = registro.replacement else { return }
        esquecer(troca.oldOrderID)
        guard let lida, lida.presenca == .exists, lida.chave == LimitReplacements.absenceKey(troca), let ids = troca.attemptedOrderIDs,
              ids.count == 1, let bytes = Hex.decode(ids[0]), bytes.count == CoWProtocol.uidLength,
              let vence = CoWProtocol.validTo(ofUID: bytes), !carteira.hasPassphrase,
              let rede = Chain.all.first(where: { $0.id == registro.chainID }) else { return }
        VigiaDeOrdens.acompanhar(id: ids[0], rede: rede, venceEm: Date(timeIntervalSince1970: TimeInterval(vence)), epoca: epoca)
    }

    /// O aviso persistente de uma troca que saiu sem a ordem nova (`Metadata.trocasSoltas`): dentro da gravacao de quem tira o
    /// registro. O mesmo registro (a antiga) fica uma vez, com o motivo mais novo.
    /// `presa` (F2 da auditoria 8): o dono desistiu de uma troca presa; o cartao fica sem o "Criar de novo".
    static func anotarSolta(_ registro: LimitRenewal, motivo: String, estado: RenewOldOrderState? = nil, presa: Bool = false,
                            em metadata: inout Metadata) {
        // K2: o registro de refazer quando vencer (sem troca) entra pelo id da propria ordem.
        let antiga = (registro.replacement?.oldOrderID ?? registro.orderID).lowercased()
        var soltas = metadata.trocasSoltas ?? []
        soltas.removeAll { $0.antiga == antiga }
        // api-kit 23, M4: o estado da antiga pelo veredito do Kit, gravado cru na hora da retirada (nunca deduzido do texto).
        // Build 28, A2 e A3: as duas moedas como a lista as mostrava, gravadas com a linha.
        // Dentro da gravacao (com a trava da sessao): so a copia que esta sendo gravada, nunca `Sessao.shared.metadata`.
        let rede = Chain.all.first { $0.id == registro.chainID }
        let lida = metadata
        soltas.append(TrocaSolta(record: registro, motivo: motivo, hora: Date(), oldState: (estado ?? RenewOldOrderState.of(verdict: motivo)).rawValue,
                                 venda: rede.flatMap { moedaDaGravacao(registro.sellAssetID, rede: $0, em: lida) },
                                 compra: rede.flatMap { moedaDaGravacao(registro.buyAssetID, rede: $0, em: lida) },
                                 desistidaPresa: presa ? true : nil))
        // Bug hunt 18: ate 200 (antes 60, que tirava a mais velha calada).
        if soltas.count > 200 { soltas.removeFirst(soltas.count - 200) }
        metadata.trocasSoltas = soltas
    }

    /// Build 28, A2 e A3: a moeda de um registro, dentro de uma gravacao: a nativa, a da lista, a do dono, a ja trocada, e a que a
    /// lista de ordens mostrou (o token fora da lista).
    private static func moedaDaGravacao(_ id: String, rede: Chain, em metadata: Metadata) -> Asset? {
        if Asset.native(rede).id == id { return .native(rede) }
        if let listado = TokenRegistry.tokens.first(where: { $0.id == id }) { return listado }
        if let custom = metadata.customTokens.first(where: { $0.id == id }) { return custom }
        return metadata.tradedAssets?.first { $0.id == id } ?? Ordens.moedaVista(id, rede: rede)
    }

    /// Le a prova de cada troca em curso da carteira escolhida: pronta, entra na pergunta; saiu com aviso, o registro sai e o
    /// aviso fica; esperando, calado. Na abertura destravada (`atualizar`) e ao abrir a lista de ordens.
    static func atualizarTrocas() async {
        guard Sessao.shared.fase == .unlocked, let carteira = Sessao.shared.metadata.selectedWallet, !carteira.isWatchOnly,
              let vez = Sessao.shared.vez(de: carteira.id) else { return }
        // A vez da carteira (17/12/2026): outra escolhida ou travado no meio, nenhum pedido mais desta leitura sai, e nada lido
        // pela metade e gravado (as tentativas ausentes, a conferencia guardada, as prontas).
        let segue: @Sendable () -> Bool = { Sessao.shared.aindaNa(vez) }
        // L1 da auditoria 9: a epoca dos avisos de antes das leituras (`depoisDaCriada`): depois de um apagar tudo, nada volta.
        let epocaDosAvisos = Vigias.epocaAgora
        // Bug hunt 2: uma leitura das trocas por vez; a chamada que chega com outra em curso volta ja (a lista nao espera).
        guard trava.withLock({ () -> Bool in
            guard !lendoTrocas else { return false }
            lendoTrocas = true
            return true
        }) else { return }
        defer { trava.withLock { lendoTrocas = false } }
        trava.withLock { trocarCarteiraDosAvisos(carteira.id) }
        guard let licenca = await IntervaloDaTroca.shared.licenca(carteira, enquanto: segue) else { return }
        defer { IntervaloDaTroca.shared.terminou(licenca) }
        var prontas: [LimitRenewal] = []
        let pendentes = LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteira.id)
        guard !pendentes.isEmpty else {
            trava.withLock {
                trocasProntas = []
                trocasPresas = []
            }
            return
        }

        // M3 e M1 das ordens (revisao final de 08/12/2026, como no iOS): a prova e o id da ordem nova. Com o id tentado
        // anotado antes do envio, quem responde e a rede (`orderPresence`); sem ele, a ordem aberta igual, contra as ordens
        // da rede do registro LIDAS AGORA (antes vinha a ultima leitura da tela de ordens, vazia na abertura do app). Sem
        // resposta, espera.
        let gemeas = Ordens.gemeas().filter { $0.walletID == carteira.id }
        let registrosUmInch = Ordens.registrosUmInch().filter { $0.walletID == carteira.id }
        let (guardada, ausentes) = trava.withLock { () -> (LimitReplacements.Settled?, [String: Date]) in
            // So o resultado inteiro (nada esperando, nem a ausente vista pela primeira vez, K9) fica guardado por um minuto,
            // como no iOS (H5): a leitura seguinte pergunta de novo.
            // LOW-1: a hora da primeira leitura sem resposta (gravada ou apagada pela leitura) nao conta como outro registro.
            if let ultima = ultimaConferencia, ultima.carteira == carteira.id, ultima.registros.count == pendentes.count,
               zip(ultima.registros, pendentes).allSatisfy({ mesmoRegistro($0, $1) }), Date().timeIntervalSince(ultima.em) < 60 {
                return (ultima.resultado, tentativasAusentes)
            }
            return (nil, tentativasAusentes)
        }
        let resolvidas: LimitReplacements.Settled
        // LOW-1 (como no iOS): o que a rede disse da tentativa de cada registro nesta leitura, com a chave da tentativa lida.
        let lidas = Guarda([String: LidaDaPresenca]())
        if let guardada {
            resolvidas = guardada
        } else {
          resolvidas = await LimitReplacements.settle(pendentes, absentSince: ausentes, presence: { registro in
            guard segue() else { return .unknown }
            guard let rede = Chain.all.first(where: { $0.id == registro.chainID }), let motor = TradeEngines.engine(for: rede),
                  let conta = carteira.account(rede), let troca = registro.replacement, let ids = troca.attemptedOrderIDs else { return .unknown }
            let presenca = await motor.orderPresence(ids: ids, account: conta, oneInchRecords: registrosUmInch.filter { $0.chainID == rede.id })
            let anotada = LidaDaPresenca(chave: LimitReplacements.absenceKey(troca), presenca: presenca)
            lidas.withLock { $0[registro.orderID] = anotada }
            return presenca
        }, openOrders: { redeID in
            guard segue() else { return nil }
            guard let rede = Chain.all.first(where: { $0.id == redeID }), let motor = TradeEngines.engine(for: rede),
                  motor.supportsLimitOrders, let conta = carteira.account(rede) else { return nil }
            return try? await motor.openOrders(account: conta, includeOneInch: carteira.usesOneInch(on: rede),
                                               twins: gemeas.filter { $0.chainID == rede.id },
                                               oneInchRecords: registrosUmInch.filter { $0.chainID == rede.id }).orders
          })
          // Parou na troca de carteira: as respostas que faltaram viriam como "sem resposta", e a hora das ausentes sairia.
          guard segue() else { return }
          let lida = resolvidas
          trava.withLock {
              let agora = Date()
              // Auditoria de 17/12/2026, M1 (como no iOS): a hora vai pela chave da tentativa (`absentKeys`); a anotacao de outra
              // tentativa, ou de antes do prazo dela (a troca fica em `waiting`, fora de `absent`), sai aqui.
              let chaves = Set(lida.absent.map { lida.absentKeys[$0] ?? $0 })
              for chave in chaves where tentativasAusentes[chave] == nil { tentativasAusentes[chave] = agora }
              tentativasAusentes = tentativasAusentes.filter { chaves.contains($0.key) }
              ultimaConferencia = lida.waiting.isEmpty ? (agora, carteira.id, pendentes, lida) : nil
          }
          // LOW-1: so de uma leitura inteira (o `segue` acima): a contagem desta abertura e a hora gravada da primeira sem resposta.
          anotarPresencas(lidas.withLock { $0 })
        }
        guard segue() else { return }
        // I5: so de uma leitura inteira (a parada nunca e resposta: o `segue` acima). O resultado guardado so existe sem espera.
        // LOW-1: com o registro gravado de agora (com a hora da primeira sem resposta), so o lido `.unknown` NESTA leitura com a
        // mesma tentativa, e a contagem das leituras desta abertura.
        let lidasAgora = lidas.withLock { $0 }
        let (semResposta, primeiras) = trava.withLock { (leiturasSemResposta, primeiraSemResposta) }
        let agoraDasPresas = Date()
        let presas = LimitReplacements.pending(Sessao.shared.metadata.limitRenewals ?? [], wallet: carteira.id).filter { registro in
            guard let troca = registro.replacement, let lidaAgora = lidasAgora[registro.orderID], lidaAgora.presenca == .unknown,
                  lidaAgora.chave == LimitReplacements.absenceKey(troca) else { return false }
            return presa(registro, resolvidas, semResposta: semResposta[lidaAgora.chave] ?? 0,
                         primeiraSemResposta: primeiras[lidaAgora.chave], agora: agoraDasPresas)
        }
        trava.withLock { trocasPresas = presas }
        // Bug hunt 2: cada registro numa leitura propria, 4 ao mesmo tempo (a marca da CoW passada a folga dorme 15 s na
        // leitura dela, sem segurar as outras).
        @Sendable func lerUma(_ registro: LimitRenewal) async -> LimitRenewal? {
            // "Renovar todas" em lote (14/12/2026, pedido do dono, como no iOS): a tela do lote aberta cuida das trocas dela;
            // nada e perguntado por cima (a mesma ordem nova nunca e montada pelos dois caminhos ao mesmo tempo). Pentest de
            // 15/12/2026, A8 (como no iOS): antes de tudo, tambem antes de tirar o registro como criado.
            if let antiga = registro.replacement?.oldOrderID.lowercased(), trava.withLock({ emLote[antiga] != nil }) { return nil }
            guard segue() else { return nil }
            // B4 (como no iOS): a ordem nova ja saiu, o registro sai sem perguntar. C4: com a gravacao recusada, fica lembrada
            // como criada (nunca vira pergunta) e a retirada e tentada de novo na proxima leitura.
            if let antiga = registro.replacement?.oldOrderID,
               trava.withLock({ trocasJaCriadas.contains(antiga) }) || resolvidas.created.contains(antiga) {
                let saiu = esquecerTroca(antiga: antiga)
                trava.withLock { if saiu { trocasJaCriadas.remove(antiga) } else { trocasJaCriadas.insert(antiga) } }
                if saiu { depoisDaCriada(registro, lida: lidasAgora[registro.orderID], carteira: carteira, epoca: epocaDosAvisos) }
                return nil
            }
            // Sem resposta da rede sobre a ordem nova: nada e perguntado nesta leitura.
            if let antiga = registro.replacement?.oldOrderID, resolvidas.waiting.contains(antiga) { return nil }
            guard let rede = Chain.all.first(where: { $0.id == registro.chainID }), let motor = TradeEngines.engine(for: rede),
                  let conta = carteira.account(rede) else { return nil }
            // Pentest de 15/12/2026, N4 (como no iOS): o cancelamento da 1inch do lote que nunca foi transmitido sai ja, sem
            // esperar as 24 h, e so se ainda estiver assim na gravacao (`droppingNeverBroadcast`).
            if let substituicao = registro.replacement, substituicao.cancelBroadcast == false {
                let envio = SendEngines.engine(for: rede)
                if let aviso = await CancellationWait.neverBroadcast(registro, now: Date(), status: { segue() ? await envio?.status($0, chain: rede) : nil }) {
                    guard segue() else { return nil }
                    let saiu = (try? Sessao.shared.alterar { metadata -> Bool in
                        let antes = metadata.limitRenewals ?? []
                        let (nova, foram) = LimitReplacements.droppingNeverBroadcast(oldOrderIDs: [substituicao.oldOrderID], wallet: carteira.id,
                                                                                     in: antes)
                        guard !foram.isEmpty else { return false }
                        metadata.limitRenewals = nova
                        // F2: o aviso persistente na mesma gravacao.
                        let ficaram = Set(nova.compactMap { $0.replacement?.oldOrderID.lowercased() })
                        for registro in antes where registro.walletID == carteira.id {
                            guard let antiga = registro.replacement?.oldOrderID.lowercased(), !ficaram.contains(antiga) else { continue }
                            anotarSolta(registro, motivo: aviso, em: &metadata)
                        }
                        return true
                    }) ?? false
                    if saiu {
                        trava.withLock { anotarAviso(aviso, antiga: substituicao.oldOrderID) }
                        for id in [substituicao.oldOrderID, substituicao.oneInchHash].compactMap({ $0 }) { Ordens.shared.desmarcarCancelando(id) }
                        Eventos.emitir("estado", Data("{}".utf8))
                    }
                    return nil
                }
            }
            // A marca do fora da cadeia do lote sem a hora do aceite (`RenewOffchainMarker.step`, a mesma regra do condutor e do
            // iOS, correcoes de 14/12/2026): a do par so anda com a 1inch dele confirmada; so a API mostrando a antiga
            // cancelada, com a hora da rede, vira hora; aberta passada a folga (duas leituras), a troca sai e a antiga fica, ou o
            // par vira a gemea na 1inch; sem prova ate a desistencia, sai com o aviso de conferir a lista.
            if let substituicao = registro.replacement, RenewOffchainMarker.isMarker(substituicao) {
                let envio = SendEngines.engine(for: rede)
                let acao = await RenewOffchainMarker.step(
                    substituicao, now: { Date() },
                    state: { segue() ? try? await motor.orderProgress(id: $0, account: conta).state : nil },
                    chainTime: { segue() ? await motor.acceptanceChainTime() : nil },
                    oneInchStatus: { segue() ? await envio?.status($0, chain: rede) : nil },
                    sleep: { try? await Task.sleep(for: $0) })
                guard segue() else { return nil }
                let antiga = substituicao.oldOrderID
                switch acao {
                case .stamp(let hora)?:
                    try? Sessao.shared.alterar { metadata in
                        guard let lista = metadata.limitRenewals else { return }
                        metadata.limitRenewals = LimitReplacements.updatingCoWOffchainCancel(oldOrderID: antiga, acceptedAt: hora, in: lista)
                    }
                case .noteOpen(let hora)?:
                    try? Sessao.shared.alterar { metadata in
                        guard let lista = metadata.limitRenewals else { return }
                        metadata.limitRenewals = LimitReplacements.notingCoWOpenSeen(oldOrderID: antiga, at: hora, in: lista)
                    }
                case .keepCoW?:
                    let convertida = (try? Sessao.shared.alterar { metadata -> Bool in
                        guard let lista = metadata.limitRenewals,
                              let nova = LimitReplacements.convertingToOneInchTwin(cowOrderID: antiga, in: lista) else { return false }
                        metadata.limitRenewals = nova
                        // F2: a troca pedida nao acontece como pedida (a da CoW fica): o aviso persistente na mesma gravacao.
                        if let registro = lista.first(where: { $0.replacement?.oldOrderID.lowercased() == antiga.lowercased() }) {
                            anotarSolta(registro, motivo: RenewBatchDriver.keptCoW, em: &metadata)
                        }
                        return true
                    }) ?? false
                    if convertida { trava.withLock { anotarAviso(RenewBatchDriver.keptCoW, antiga: antiga) } }
                case .drop(let aviso)?:
                    esquecerTroca(antiga: antiga, motivo: aviso)
                    trava.withLock { anotarAviso(aviso, antiga: antiga) }
                case .stillOpen?, .wait?, nil:
                    break
                }
                return nil
            }
            // G1 do "Renovar todas" (14/12/2026, como no iOS): os registros da 1inch e das gemeas desta rede vao junto, de onde a
            // prova le a faixa e a transacao do cancelamento quando o registro da troca ainda nao as tem.
            let estado = await CancellationWait.replacementState(registro, engine: motor, account: conta, chain: rede,
                                                                 oneInchRecords: registrosUmInch.filter { $0.chainID == rede.id },
                                                                 twins: gemeas.filter { $0.chainID == rede.id })
            guard segue() else { return nil }
            switch estado {
            case .waiting: return nil
            case .ready: return registro
            case .gone(let aviso):
                if let antiga = registro.replacement?.oldOrderID { esquecerTroca(antiga: antiga, motivo: aviso) }
                trava.withLock { anotarAviso(aviso, antiga: registro.replacement?.oldOrderID) }
            }
            return nil
        }
        prontas = await lerEmParalelo(pendentes, largura: 4, lerUma).compactMap { $0 }
        guard segue() else { return }
        let lidasProntas = prontas
        trava.withLock {
            // Item 3 da auditoria 8 (como o `revalidatingReady` do iOS): so fica pronta a troca cuja tentativa gravada AGORA e a do
            // registro lido. Uma tentativa anotada durante esta leitura (`anotarTentativa`, que tira a troca das prontas) nao
            // volta a ser pronta pelo veredito do registro de antes dela; a proxima leitura confere a tentativa. Lido com esta
            // trava (a ordem de sempre: esta, depois a da sessao): a anotacao grava antes de tirar a troca daqui.
            let gravadas = Sessao.shared.metadata.limitRenewals ?? []
            trocasProntas = lidasProntas.filter { lida in
                guard let troca = lida.replacement,
                      let gravada = gravadas.first(where: { $0.orderID == lida.orderID })?.replacement else { return false }
                return LimitReplacements.absenceKey(gravada) == LimitReplacements.absenceKey(troca)
            }
        }
    }

    struct PerguntaDaTroca: Encodable { let id: String; let titulo: String; let texto: String; let bloqueia: Bool; let pedeAceite: Bool }

    /// M3 (como no iOS): a ordem nova comparada com o preco de agora; o texto com ativo, valor e preco.
    static func conferenciaDaTroca(_ registro: LimitRenewal) -> (LimitResumeCheck, String)? {
        guard let rede = Chain.all.first(where: { $0.id == registro.chainID }),
              // Pedido do dono de 17/12/2026 (como no iOS): as moedas pelo caminho da lista de ordens e do lote.
              let venda = RenovacaoEmLote.ativoDoRegistro(registro.sellAssetID, rede: rede),
              let compra = RenovacaoEmLote.ativoDoRegistro(registro.buyAssetID, rede: rede)
        else { return nil }
        let conferencia = LimitResumeCheck.of(amountIn: registro.amountIn, minimumOut: registro.minimumOut, sellDecimals: venda.decimals,
                                              buyDecimals: compra.decimals, sellPrice: Saldos.shared.precoFirme(venda), buyPrice: Saldos.shared.precoFirme(compra))
        let texto = conferencia.text(sell: venda.symbol, amount: Fmt.decimalSimples(registro.amountIn, casas: venda.decimals), buy: compra.symbol,
                                     minimum: Fmt.decimalSimples(registro.minimumOut, casas: compra.decimals))
        return (conferencia, texto)
    }
    struct Perguntas: Encodable {
        let pergunta: Pergunta?
        let troca: PerguntaDaTroca?
        let avisoDaTroca: String?
        /// "Renovar todas" em lote (14/12/2026): com mais de uma troca pronta, a pergunta e uma so, para todas.
        var lote: PerguntaDoLote? = Renovacoes.perguntaDoLote()
        /// I5: a troca presa ha mais de um dia, com o "Desistir".
        var presa: PerguntaDaTroca? = Renovacoes.perguntaDaPresa()
        var avisoDaPresa: String = Renovacoes.avisoDaPresa
    }

    // MARK: "Renovar todas" em lote (14/12/2026, pedido do dono, como no iOS)

    /// As antigas (ids minusculos) das trocas que a tela do lote (`RenovacaoEmLote`) esta cuidando agora. A conferencia e a
    /// pergunta daqui nao tocam nelas enquanto a tela esta aberta: a mesma ordem nova nunca e montada pelos dois caminhos.
    /// A antiga e a rodada do lote que a tomou (api-kit 23, Info: so a dona solta).
    nonisolated(unsafe) private static var emLote: [String: UUID] = [:]

    static func tomarParaOLote(_ antigas: [String], dono: UUID) {
        trava.withLock { for antiga in antigas where emLote[antiga.lowercased()] == nil { emLote[antiga.lowercased()] = dono } }
    }
    /// `dono` nil: a retirada que a gravacao nao aceitou (`repetirRetiradas`), de qualquer rodada.
    static func soltarDoLote(_ antigas: [String], dono: UUID? = nil) {
        trava.withLock {
            for antiga in antigas.map({ $0.lowercased() }) where dono == nil || emLote[antiga] == dono { emLote[antiga] = nil }
        }
    }
    static func noLote(_ antiga: String) -> Bool { trava.withLock { emLote[antiga.lowercased()] != nil } }
    /// As antigas que outra rodada do lote segura.
    static func doLote(outroQue dono: UUID) -> Set<String> { trava.withLock { Set(emLote.filter { $0.value != dono }.keys) } }
    /// Pentest de 15/12/2026, N4: o lote tirou estas trocas e a gravacao nao foi aceita: a conferencia decide de novo (agora ou
    /// no proximo destravar), pela prova e pela marca de nunca transmitido.
    static func repetirRetiradas(_ antigas: [String]) {
        soltarDoLote(antigas)
        // Travado, o proximo destravar ja confere as trocas (`atualizar`).
        if Sessao.shared.fase == .unlocked { Task { await atualizarTrocas() } }
    }

    /// A troca que o lote acabou de criar sai da pergunta "Criar a ordem nova agora?" (o registro ja saiu da lista).
    static func esquecerPronta(antiga: String) {
        trava.withLock { trocasProntas.removeAll { $0.replacement?.oldOrderID.lowercased() == antiga.lowercased() } }
    }

    /// As trocas prontas da carteira escolhida que nem foram deixadas para depois nem estao na tela do lote.
    /// I1 da auditoria 9 (como o `screenHeld` do iOS): nem as que tem um envio em voo noutra tela (`Troca.antigasEnviando`, lidas
    /// antes e fora desta trava: nunca esta e depois a das telas).
    private static func prontasLivres() -> [LimitRenewal] {
        let dona = Sessao.shared.metadata.selectedWalletID
        let enviando = Troca.antigasEnviando()
        return trava.withLock {
            trocasProntas.filter { registro in
                let antiga = registro.replacement?.oldOrderID.lowercased() ?? ""
                return registro.walletID == dona && (marca(registro.orderID).map { !trocasAdiadas.contains($0) } ?? true)
                    && emLote[antiga] == nil && !enviando.contains(antiga)
            }
        }
    }

    struct PerguntaDoLote: Encodable { let antigas: [String]; let titulo: String; let texto: String }

    /// Mais de uma troca pronta: "Criar as N ordens novas agora?", e a revisao do lote abre com todas (cada uma conferida de
    /// novo la: a prova, o preco de agora, o saldo das taxas). Uma so segue a pergunta de sempre.
    static func perguntaDoLote() -> PerguntaDoLote? {
        let prontas = prontasLivres()
        guard prontas.count >= 2 else { return nil }
        return PerguntaDoLote(
            antigas: prontas.compactMap { $0.replacement?.oldOrderID },
            titulo: preencher(Textos.t("Criar as %lld ordens novas agora?"), "\(prontas.count)"),
            texto: Textos.t("Os cancelamentos foram provados na rede. As ordens novas abrem numa revisão só, com tudo conferido de novo. Nada é criado sem você.")
        )
    }

    /// "Agora nao" da pergunta do lote (16/12/2026): todas saem da pergunta desta abertura. "Revisar as novas" nao passa
    /// aqui: a tela do lote toma as trocas, e fechar sem criar as devolve a pergunta.
    static func adiarTodas(_ antigas: [String]) {
        let ids = Set(antigas.map { $0.lowercased() })
        let carteira = Sessao.shared.metadata.selectedWalletID
        trava.withLock {
            trocarCarteiraDosAvisos(carteira)
            for registro in trocasProntas where ids.contains(registro.replacement?.oldOrderID.lowercased() ?? "") {
                if let marcada = marca(registro.orderID) { trocasAdiadas.insert(marcada) }
            }
        }
    }

    static func perguntaDaTroca() -> PerguntaDaTroca? {
        // Com mais de uma pronta, a pergunta e a do lote (`perguntaDoLote`).
        guard prontasLivres().count < 2 else { return nil }
        guard let pronta = prontasLivres().first else { return nil }
        // Pedido do dono de 17/12/2026 (como no iOS): sem as duas moedas, a linha do cartao (o contrato curto), nunca vazio.
        let (conferencia, ordem) = conferenciaDaTroca(pronta) ?? (.unknown, linhaDaTroca(pronta))
        return PerguntaDaTroca(id: pronta.orderID, titulo: LimitReplacements.readyQuestion,
                               texto: ordem + "\n\n" + Textos.t("A ordem nova abre na revisão, com tudo conferido de novo. Nada é criado sem você."),
                               bloqueia: conferencia.blocks, pedeAceite: conferencia.needsConsent)
    }

    /// "Vende X na rede" e "por no mínimo Y" de um registro, com o contrato curto no lugar da moeda que o app nao conhece.
    static func linhaDaTroca(_ registro: LimitRenewal) -> String {
        guard let rede = Chain.all.first(where: { $0.id == registro.chainID }) else { return "" }
        let venda = RenovacaoEmLote.quantiaDoRegistro(registro.amountIn, RenovacaoEmLote.ativoDoRegistro(registro.sellAssetID, rede: rede),
                                                      id: registro.sellAssetID, rede: rede)
        let compra = RenovacaoEmLote.quantiaDoRegistro(registro.minimumOut, RenovacaoEmLote.ativoDoRegistro(registro.buyAssetID, rede: rede),
                                                       id: registro.buyAssetID, rede: rede)
        return preencher(Textos.t("Vende %@ na %@"), venda, rede.name) + "\n" + preencher(Textos.t("por no mínimo %@"), compra)
    }

    static func trocaPronta(_ id: String) -> LimitRenewal? { trava.withLock { trocasProntas.first { $0.orderID == id } } }
    /// "Agora nao": pergunta de novo na proxima abertura.
    static func adiarTroca(_ id: String) {
        let carteira = Sessao.shared.metadata.selectedWalletID
        trava.withLock {
            trocarCarteiraDosAvisos(carteira)
            if let marcada = marca(id) { trocasAdiadas.insert(marcada) }
        }
    }
    static func desistirTroca(_ id: String) {
        guard let antiga = trocaPronta(id)?.replacement?.oldOrderID else {
            desistirDaPresa(id)
            return
        }
        // Bug hunt 18: a desistencia deixa a linha no cartao das que nao foram renovadas (com "Criar de novo"), nunca some calada.
        // A pergunta so vem com o cancelamento provado na rede: a antiga esta cancelada.
        esquecerTroca(antiga: antiga, motivo: Textos.t("Você desistiu de criar a ordem nova. A antiga já foi cancelada."), estado: .cancelled)
    }
    /// I5: o texto da desistencia de uma troca presa, na confirmacao da tela.
    static var avisoDaPresa: String {
        Textos.t("A ordem antiga foi cancelada. Uma tentativa anterior pode ter criado a ordem nova: confira as Ordens abertas e a Atividade antes de criar outra.")
    }
    /// F2 da auditoria 8 (como no iOS): o cartao que fica na lista depois de desistir de uma troca presa, sem o "Criar de novo"
    /// (a tentativa anterior pode ter criado a ordem nova); a ordem nova, so pelo formulario, depois de conferir.
    static var cartaoDaPresa: String {
        Textos.t("Você desistiu desta troca. A ordem antiga foi cancelada. Uma tentativa anterior pode ter criado a ordem nova: confira em Ordens abertas e na Atividade antes de criar outra.")
    }

    /// I5: so a troca presa da ultima leitura, ainda gravada igual (nenhuma tentativa nova depois) e ainda passada de um dia. O
    /// registro local sai, com o cartao que diz o que conferir; nada e enviado.
    /// I-f da auditoria 7 (como o `discardStuck` do iOS): nunca travado, nunca com a troca nas maos do lote (`emLote`) ou de uma
    /// tela de troca (`Troca.antigasEmCurso`), so da carteira escolhida; o registro gravado igual e conferido DENTRO da gravacao.
    /// I-e: os ids tentados ficam nos outros registros da carteira como de outra troca (`estranhas`).
    /// LOW-1: as mesmas condicoes da leitura: as leituras sem resposta desta abertura, e no registro gravado (dentro da
    /// gravacao) a rede sem resposta ha mais de um dia desde a primeira leitura sem resposta.
    /// F1 da auditoria 8: e as leituras sem resposta desta abertura cobrindo `janelaSemResposta`. F2: o cartao sem "Criar de novo".
    private static func desistirDaPresa(_ id: String) {
        guard Sessao.shared.fase == .unlocked,
              let presa = trava.withLock({ trocasPresas.first { $0.orderID == id } }), let troca = presa.replacement,
              presa.walletID == Sessao.shared.metadata.selectedWalletID,
              !noLote(troca.oldOrderID), !Troca.antigasEmCurso().contains(troca.oldOrderID.lowercased()) else { return }
        let chave = LimitReplacements.absenceKey(troca)
        let agora = Date()
        guard trava.withLock({ (leiturasSemResposta[chave] ?? 0) >= leiturasParaDesistir && cobreJanela(primeiraSemResposta[chave], agora: agora) }),
              agora.timeIntervalSince(troca.attemptedAt ?? troca.savedAt) > esperaParaDesistir else { return }
        if esquecerTroca(antiga: troca.oldOrderID, motivo: cartaoDaPresa, estado: .cancelled, estranhas: troca.attemptedOrderIDs ?? [],
                         presa: true, seAinda: { gravado in
                             mesmoRegistro(gravado, presa)
                                 && gravado.replacement?.presenceUnknown(longerThan: esperaParaDesistir, now: Date()) == true
                         }) {
            trava.withLock { trocasPresas.removeAll { $0.orderID == id } }
        }
    }

    /// I5: a troca presa da carteira escolhida (uma por vez), fora das adiadas e das que a tela do lote cuida. I-f: so a que
    /// ainda esta gravada igual (uma tentativa nova depois da leitura nunca vira "Desistir").
    static func perguntaDaPresa() -> PerguntaDaTroca? {
        guard let presa = presaDaVez() else { return nil }
        return PerguntaDaTroca(id: presa.orderID, titulo: Textos.t("A ordem nova não foi confirmada"),
                               texto: linhaDaTroca(presa) + "\n\n"
                                   + Textos.t("Faz mais de um dia que a rede não responde se a ordem nova foi criada."),
                               bloqueia: true, pedeAceite: false)
    }

    /// Revisao das trocas do Android de 18/12/2026, item 2: quantas trocas presas da carteira escolhida a pergunta do "Desistir"
    /// mostraria agora (0 ou 1, uma por vez), com as mesmas condicoes dela (`presaDaVez`). Vai no retrato da lista de ordens: a
    /// janela de 30 minutos das leituras sem resposta so se cumpre com o app destravado, e a pergunta so era pedida na troca
    /// de carteira, na volta ao app ou quando as prontas mudavam; a lista, que le de 6 em 6 s, pede de novo quando esta conta
    /// muda. Le a sessao e depois a trava daqui, uma de cada vez (nunca com outra trava na mao).
    static func presasDaCarteira() -> Int { presaDaVez() == nil ? 0 : 1 }

    /// A troca presa da pergunta (`perguntaDaPresa`), sem montar o texto.
    private static func presaDaVez() -> LimitRenewal? {
        let metadata = Sessao.shared.metadata
        let dona = metadata.selectedWalletID
        let gravadas = metadata.limitRenewals ?? []
        let agora = Date()
        let candidatas = trava.withLock {
            trocasPresas.filter { registro in
                registro.walletID == dona && (marca(registro.orderID).map { !trocasAdiadas.contains($0) } ?? true)
                    && emLote[registro.replacement?.oldOrderID.lowercased() ?? ""] == nil
                    // F1 da auditoria 8: as leituras sem resposta desta abertura cobrem `janelaSemResposta`.
                    && (registro.replacement.map { cobreJanela(primeiraSemResposta[LimitReplacements.absenceKey($0)], agora: agora) } ?? false)
            }
        }
        return candidatas.first(where: { registro in
            gravadas.first { $0.orderID == registro.orderID }.map { gravado in
                mesmoRegistro(gravado, registro) && gravado.replacement?.presenceUnknown(longerThan: esperaParaDesistir, now: agora) == true
            } ?? false
        })
    }

    /// Bug hunt 7: um aviso so. Com mais de uma troca que saiu, o resumo, e os cartoes da lista dizem cada uma.
    static func avisoDaTroca() -> String? {
        trava.withLock {
            guard carteiraDosAvisos == Sessao.shared.metadata.selectedWalletID else { return nil }
            if avisosDeTroca.count > 1 { return preencher(Textos.t("%lld ordens novas não foram criadas. Veja os cartões na lista."), "\(avisosDeTroca.count)") }
            return avisosDeTroca.first?.texto
        }
    }
    /// "Entendi": todos saem.
    static func avisoDaTrocaVisto() { trava.withLock { avisosDeTroca = [] } }
}
