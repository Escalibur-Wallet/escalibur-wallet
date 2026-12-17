import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import Foundation

/// Ajustes > Seguranca > "Contratos instalados na carteira" (pedido do dono, 08/12/2026), como o `InstalledContractsView` e o
/// `RemoveDelegationSheet` do iOS: confere, so quando o dono toca em "Conferir", se a conta EVM da carteira em uso tem
/// contrato instalado por delegacao EIP-7702, rede por rede, com dois operadores de acordo em cada uma, e deixa remover uma
/// de cada vez. O plano, a conferencia dos bytes, a assinatura e a transmissao sao do motor do Kit
/// (`EVMDelegationRevokeEngine`); aqui so a ordem das etapas, o estado da tela e a fila de nonces. O Kotlin so mostra e
/// manda comandos.
enum ContratosInstalados {
    // MARK: A lista

    struct Linha: Encodable, Sendable {
        let rede: String
        let redeNome: String
        /// O logo da rede na linha (o `SeloDaRede`).
        let coingecko: String
        /// "naoConferida", "conferindo", "limpa", "contrato", "semResposta" ou "outroCodigo".
        var estado: String
        /// O contrato instalado, inteiro (checksum).
        var endereco: String? = nil
        /// Por que o botao de remover nao aparece (rede sem tipo 4); nil com o botao ou na carteira de observacao.
        var nota: String? = nil
        /// O saldo da moeda da rede nao cobre a taxa da remocao: o texto que a revisao mostraria.
        var faltaTaxa: String? = nil
        var podeRemover = false

        init(_ rede: Chain, estado: String) {
            self.rede = rede.id
            redeNome = rede.name
            coingecko = rede.coingeckoID
            self.estado = estado
        }
    }

    struct Retrato: Encodable, Sendable {
        let carteira: String?
        let linhas: [Linha]
        let conferindo: Bool
        /// A conferencia em curso e so das redes que nao responderam (o "Tentar de novo"): a tela segue com a lista, e so
        /// essas linhas mostram que estao sendo conferidas. Falso na conferencia de todas, que a tela mostra so pelo andamento.
        var parcial = false
    }

    private static let trava = NSLock()
    nonisolated(unsafe) private static var lidas: (carteira: UUID, linhas: [String: Linha])?
    /// A conferencia em curso: a carteira e o numero dela (B5, caca de bugs de 09/12/2026). Conferir outra carteira comeca
    /// uma nova, e a da anterior para e nao grava mais nada (antes a marca era uma so, e o toque na outra carteira era ignorado).
    nonisolated(unsafe) private static var conferindo: (carteira: UUID, numero: Int, parcial: Bool)?
    nonisolated(unsafe) private static var conferencias = 0
    nonisolated(unsafe) private static var folha: Folha?

    /// As contas EVM das redes ligadas da carteira em uso, na ordem do app.
    private static func contas(_ carteira: WalletMeta, _ metadata: Metadata) -> [(Chain, DerivedAccount)] {
        let desligadas = metadata.settings.disabledChainIDs
        return Chain.all.filter { $0.family == .evm && !desligadas.contains($0.id) }.compactMap { rede in
            carteira.account(rede).map { (rede, $0) }
        }
    }

    /// Por que a remocao nao existe nesta carteira e rede: nil quando existe; vazio na carteira de observacao (sem botao e sem
    /// texto). O Android nao tem carteira fria.
    static func indisponivel(_ carteira: WalletMeta, rede: Chain) -> String? {
        if carteira.isWatchOnly { return "" }
        if !EVMDelegationRevokeEngine.supports(rede) { return EVMDelegationRevokeText.unsupportedChain }
        return nil
    }

    static func retrato() -> Retrato {
        let metadata = Sessao.shared.metadata
        guard let carteira = metadata.selectedWallet else { return Retrato(carteira: nil, linhas: [], conferindo: false) }
        let (guardadas, emCurso, parcial) = trava.withLock { () -> ([String: Linha], Bool, Bool) in
            let desta = conferindo?.carteira == carteira.id
            return (lidas?.carteira == carteira.id ? lidas?.linhas ?? [:] : [:], desta, desta && conferindo?.parcial == true)
        }
        let linhas = contas(carteira, metadata).map { rede, _ in
            guardadas[rede.id] ?? Linha(rede, estado: "naoConferida")
        }
        return Retrato(carteira: carteira.id.uuidString, linhas: linhas, conferindo: emCurso, parcial: parcial)
    }

    /// So a conferencia `numero`, ainda a de agora, grava (B5): a que foi trocada por outra descarta o que leu.
    @discardableResult
    private static func gravar(_ linha: Linha, carteira: UUID, conferencia numero: Int) -> Bool {
        trava.withLock {
            guard conferindo?.numero == numero else { return false }
            if lidas?.carteira != carteira { lidas = (carteira, [:]) }
            lidas?.linhas[linha.rede] = linha
            return true
        }
    }

    private static func avisar() {
        guard let json = try? Nucleo.json(retrato()) else { return }
        Eventos.emitir("contratos", json)
    }

    /// Todas as redes, tres por vez (os operadores publicos limitam por IP), cada linha com o proprio estado; a tela recebe
    /// cada linha que chega pelo evento "contratos".
    ///
    /// `pedidas` (redesenho de 10/12/2026, como no iOS): so estas redes, o "Tentar de novo" das que nao responderam. Vale
    /// para a lista ja lida desta carteira, e as outras linhas ficam como estao; sem a lista, todas as redes.
    static func conferir(redes pedidas: Set<String>? = nil) async -> Retrato {
        let metadata = Sessao.shared.metadata
        guard let carteira = metadata.selectedWallet else { return retrato() }
        // A desta carteira ja em curso: a mesma. A de outra carteira: substituida (para na proxima volta e nao grava mais).
        let pego = trava.withLock { () -> (numero: Int, parcial: Bool)? in
            if conferindo?.carteira == carteira.id { return nil }
            let parcial = pedidas != nil && lidas?.carteira == carteira.id
            conferencias += 1
            conferindo = (carteira.id, conferencias, parcial)
            return (conferencias, parcial)
        }
        guard let (numero, parcial) = pego else { return retrato() }
        defer {
            trava.withLock { if conferindo?.numero == numero { conferindo = nil } }
            avisar()
        }
        func vale() -> Bool { trava.withLock { conferindo?.numero == numero } && Sessao.shared.metadata.selectedWalletID == carteira.id }
        let itens = contas(carteira, metadata).filter { rede, _ in !parcial || pedidas?.contains(rede.id) == true }
        if !parcial { trava.withLock { if conferindo?.numero == numero { lidas = (carteira.id, [:]) } } }
        for (rede, _) in itens { gravar(Linha(rede, estado: "conferindo"), carteira: carteira.id, conferencia: numero) }
        avisar()
        var indice = 0
        // M3 (17/12/2026): o intervalo da troca. Sem a licenca (outra carteira escolhida na espera), nada sai.
        let licenca = await IntervaloDaTroca.shared.licenca(carteira, enquanto: vale)
        defer { IntervaloDaTroca.shared.terminou(licenca) }
        while licenca != nil, indice < itens.count, !Task.isCancelled, vale() {
            let lote = Array(itens[indice..<min(indice + 3, itens.count)])
            indice += lote.count
            await withTaskGroup(of: Linha.self) { grupo in
                for (rede, conta) in lote {
                    let falta = indisponivel(carteira, rede: rede)
                    grupo.addTask {
                        var linha = Linha(rede, estado: "semResposta")
                        switch await EVMDelegationRevokeEngine.read(conta) {
                        case .clean: linha.estado = "limpa"
                        case .unknown: linha.estado = "semResposta"
                        case .otherCode: linha.estado = "outroCodigo"
                        case .delegated(let contrato):
                            linha.estado = "contrato"
                            linha.endereco = contrato.checksummed
                            linha.nota = falta?.isEmpty == false ? falta : nil
                            linha.podeRemover = falta == nil
                            // Na carteira que assina aqui, a linha tambem diz se falta a moeda da rede para a taxa.
                            if falta == nil, let motor = EVMDelegationRevokeEngine(chain: rede) {
                                linha.faltaTaxa = await motor.feeShortfall(account: conta)
                            }
                        }
                        return linha
                    }
                }
                for await linha in grupo where vale() {
                    if gravar(linha, carteira: carteira.id, conferencia: numero) { avisar() }
                }
            }
        }
        return retrato()
    }

    /// O botao "Remover contrato desta conta" dos avisos de delegacao (Receber, revisao da troca e da ponte), como o
    /// `RemoveDelegationButton` do iOS: so na carteira com chave neste app, com a marca de delegacao lida na rede em que foi
    /// vista e numa rede com tipo 4.
    struct Alvo: Encodable, Sendable {
        let carteira: String
        let rede: String
        /// M1 (revisao final de 08/12/2026, como no iOS): o contrato foi visto numa rede em que o app nao monta a remocao. Sem
        /// botao; a tela mostra este texto no lugar dele. nil quando o botao existe.
        var nota: String? = nil
    }

    static func alvo(_ carteira: WalletMeta?, em rede: Chain) -> Alvo? {
        guard let carteira, let origem = carteira.foreignControlOrigin(on: rede), let marca = carteira.foreignControl?[origem.id],
              marca.kind == .delegation, marca.detail != nil, carteira.account(origem) != nil else { return nil }
        if let falta = indisponivel(carteira, rede: origem) {
            // A carteira de observacao: sem botao e sem texto.
            return falta.isEmpty ? nil : Alvo(carteira: carteira.id.uuidString, rede: origem.id, nota: falta)
        }
        return Alvo(carteira: carteira.id.uuidString, rede: origem.id)
    }

    // MARK: A remocao de uma rede

    enum Etapa: String, Encodable {
        case preparando, revisao, enviando, esperando, removido, continua, pendente
    }

    struct Folha {
        let carteira: UUID
        let rede: Chain
        let conta: DerivedAccount
        var etapa: Etapa = .preparando
        var plano: SigningPlan?
        /// O contrato de quando o plano foi montado: o mesmo, depois do recibo, e leitura atrasada (revisao de 08/12/2026, M1).
        var original: EVMAddress?
        var erro: String?
        var enviada: EVMDelegationRevokeEngine.Sent?
        var prazo: Date?
        /// Um pedido de assinatura em andamento: o toque duplo nao assina duas vezes (B3).
        var assinando = false
        /// O recibo chegou e o app le o codigo da conta ate sair do contrato antigo.
        var conferindo = false
        /// Outro contrato visto depois do recibo (o endereco), ou nil com outro codigo.
        var outro: String?
        /// O numero de cada folha aberta: o resultado de uma chamada longa de uma folha ja fechada nao grava nada na nova.
        let numero: Int
        /// Um passo do acompanhamento em andamento (B5): conferido e marcado na mesma trava.
        var acompanhando = false
        /// O recibo confirmou e as leituras do codigo se esgotaram sem a conta sair do contrato antigo (B9).
        var confirmouSemMostrar = false
        /// Cresce a cada mudanca desta folha (B4): a tela ignora o evento mais velho que o que ja desenhou.
        var versao = 0
    }

    struct LinhaDaRevisao: Encodable { let rotulo: String; let valor: String; let verbatim: Bool }

    struct RetratoDaFolha: Encodable {
        let etapa: String
        let titulo: String
        let redeNome: String
        /// As linhas do plano (e a carteira, antes delas), sem a "O que esta transacao faz": essa vai em `faz`.
        let linhas: [LinhaDaRevisao]
        /// O valor da linha "O que esta transacao faz" do plano: a tela mostra no ponto "O que a remocao faz" (redesenho de
        /// 10/12/2026, como no iOS), e nao repete nas linhas.
        let faz: String?
        let aviso: String
        /// Remover nao apaga o que o contrato gravou na conta (M2): na revisao e no resultado.
        let gravado: String
        let removido: String
        let continua: String
        /// Lendo a conta depois do recibo: o texto da espera.
        let conferindo: String?
        /// Notas do envio: a rota publica na Ethereum (B2) e a falta da simulacao (M3).
        let notas: [String]
        let erro: String?
        let pedePassphrase: Bool
        let semConferencia: Bool
        let nomeDaCarteira: String
        /// B2 e B4 (revisao final de 08/12/2026): o numero desta folha, a versao do retrato (crescente) e o plano que a
        /// revisao mostra. A tela devolve o numero e o plano em "contratos.assinar", e o nucleo recusa se nao forem os da
        /// folha de agora; e ignora o evento de uma folha ou de uma versao mais velha.
        let numero: Int
        let versao: Int
        let plano: String
        /// O texto da etapa "pendente": a rede ainda nao confirmou, ou confirmou e os operadores ainda mostram o contrato (B9).
        let pendente: String
    }

    nonisolated(unsafe) private static var contagem = 0

    static func retratoDaFolha() -> RetratoDaFolha? {
        guard let atual = trava.withLock({ folha }) else { return nil }
        let carteira = Sessao.shared.metadata.wallets.first { $0.id == atual.carteira }
        // B1: a folha diz de qual carteira e a conta, antes das linhas do plano.
        let rotuloDoQueFaz = kitText("O que esta transação faz")
        let doPlano = atual.etapa == .revisao ? atual.plano?.review.lines ?? [] : []
        let linhas = atual.etapa == .revisao && atual.plano != nil
            ? [LinhaDaRevisao(rotulo: Textos.t("Carteira"), valor: carteira?.name ?? "", verbatim: false)]
                + doPlano.filter { $0.label != rotuloDoQueFaz }.map { LinhaDaRevisao(rotulo: $0.label, valor: $0.value, verbatim: $0.verbatim) }
            : []
        let faz = doPlano.first { $0.label == rotuloDoQueFaz }?.value
        var notas: [String] = []
        if let enviada = atual.enviada {
            if atual.rede.evmChainID == 1, !enviada.privately { notas.append(EVMDelegationRevokeText.publicRoute) }
            if !enviada.simulated { notas.append(EVMDelegationRevokeText.notSimulated) }
        }
        return RetratoDaFolha(
            etapa: atual.etapa.rawValue, titulo: EVMDelegationRevokeText.title, redeNome: atual.rede.name, linhas: linhas, faz: faz,
            aviso: EVMDelegationRevokeText.leakWarning, gravado: EVMDelegationRevokeText.storageNote, removido: EVMDelegationRevokeText.removed,
            continua: atual.outro.map(EVMDelegationRevokeText.reinstalled) ?? EVMDelegationRevokeText.stillInstalled,
            conferindo: atual.conferindo ? EVMDelegationRevokeText.stillReading : nil, notas: notas, erro: atual.erro,
            pedePassphrase: PortaDaPassphrase.precisa(carteira), semConferencia: PortaDaPassphrase.semConferencia(carteira),
            nomeDaCarteira: carteira?.name ?? "", numero: atual.numero, versao: atual.versao, plano: atual.plano?.id.uuidString ?? "",
            pendente: atual.confirmouSemMostrar ? EVMDelegationRevokeText.confirmedNotShown
                : Textos.t("A rede ainda não confirmou. Confira de novo em Contratos instalados na carteira daqui a pouco.")
        )
    }

    private static func mudar(_ numero: Int, _ corpo: (inout Folha) -> Void) {
        trava.withLock {
            guard var atual = folha, atual.numero == numero else { return }
            corpo(&atual)
            atual.versao += 1
            folha = atual
        }
    }

    private static func texto(_ error: Error) -> String? {
        if let falha = error as? EVMDelegationRevokeEngine.BroadcastFailure { return falha.errorDescription }
        return (error as? SendEngineError)?.errorDescription
    }

    /// Abre a folha da remocao desta carteira nesta rede e monta o plano.
    static func abrir(carteira id: UUID, rede: Chain) async throws {
        guard let carteira = Sessao.shared.metadata.wallets.first(where: { $0.id == id }), let conta = carteira.account(rede),
              rede.family == .evm else { throw Nucleo.Falha(erro: "contratos.semConta") }
        let numero = trava.withLock { () -> Int in
            contagem += 1
            folha = Folha(carteira: id, rede: rede, conta: conta, numero: contagem)
            return contagem
        }
        await preparar(numero)
    }

    /// O plano: a conta lida de novo em dois operadores, a fila de nonces podada e vazia, e os bytes conferidos pelo
    /// decodificador antes de a revisao aparecer.
    /// `motivo`: por que o plano esta sendo refeito (a transmissao que falhou, B4 da caca de bugs de 09/12/2026). Fica na tela
    /// junto com o resultado, como no iOS.
    private static func preparar(_ numero: Int, motivo: String? = nil) async {
        guard let atual = trava.withLock({ folha }), atual.numero == numero else { return }
        mudar(numero) { $0.etapa = .preparando; $0.plano = nil; $0.erro = nil }
        func falhou(_ texto: String) -> String { motivo.map { "\($0)\n\n\(texto)" } ?? texto }
        guard let carteira = Sessao.shared.metadata.wallets.first(where: { $0.id == atual.carteira }),
              indisponivel(carteira, rede: atual.rede) == nil, let motor = EVMDelegationRevokeEngine(chain: atual.rede) else {
            mudar(numero) { $0.erro = falhou(EVMDelegationRevokeText.unsupportedChain) }
            return
        }
        let endereco = atual.conta.address
        await FilaDeNonces.podar(carteira: atual.carteira, rede: atual.rede, endereco: endereco)
        do {
            let fila = FilaDeNonces.fila(Sessao.shared.metadata, carteira: atual.carteira, rede: atual.rede, endereco: endereco)
            let pronto = try await motor.prepare(walletID: atual.carteira, account: atual.conta, nonceQueue: fila)
            // Os bytes que serao assinados, decodificados: so a remocao desta conta nesta rede passa para a revisao.
            try EVMDelegationRevokeCheck.plan(pronto.plan, chain: atual.rede, owner: endereco)
            mudar(numero) {
                $0.plano = pronto.plan
                $0.original = pronto.delegate
                $0.etapa = .revisao
                $0.erro = motivo
            }
        } catch {
            let razao = falhou(texto(error) ?? Textos.t("Não foi possível preparar a remoção agora. Nada foi assinado."))
            mudar(numero) { $0.erro = razao }
        }
    }

    /// "contratos.assinar": a credencial e, na carteira com passphrase, a passphrase depois dela (ou a entregue pela folha).
    /// Assina pelo assinador do Kit (as duas etapas do plano), transmite pelo motor e anota na fila de nonces.
    ///
    /// `vista` (B2, revisao final de 08/12/2026): o numero da folha e o plano que a tela mostrava quando o dono confirmou.
    /// Outra folha, ou outro plano (refeito no meio), e nada e assinado: a revisao volta com o que vale agora.
    static func assinar(_ credencial: Credencial, passphrase: SecureBytes?, folga: Int?, vista: (numero: Int, plano: String)) async throws {
        defer { passphrase?.wipe() }
        // Um pedido por folha em andamento (B3): marcado na mesma trava que le a etapa.
        let venceu = Textos.t("Os dados da rede venceram. Confira de novo.")
        let tentativa = trava.withLock { () -> (pego: (Folha, SigningPlan, EVMDelegationRevokeEngine)?, outraRevisao: Bool) in
            guard var atual = folha, atual.etapa == .revisao, !atual.assinando, let plano = atual.plano,
                  let motor = EVMDelegationRevokeEngine(chain: atual.rede) else { return (nil, false) }
            guard atual.numero == vista.numero, plano.id.uuidString == vista.plano else {
                atual.erro = venceu
                atual.versao += 1
                folha = atual
                return (nil, true)
            }
            atual.assinando = true
            atual.erro = nil
            folha = atual
            return ((atual, plano, motor), false)
        }
        guard let (atual, plano, motor) = tentativa.pego else {
            credencial.zerar()
            PortaDaPassphrase.descartarEntregue()
            if tentativa.outraRevisao { avisarFolha() }
            return
        }
        let numero = atual.numero
        defer { mudar(numero) { $0.assinando = false } }
        if plano.isExpired() {
            // Nonce e taxa ficaram velhos: o plano e refeito, e a revisao volta com os numeros de agora.
            credencial.zerar()
            passphrase?.wipe()
            PortaDaPassphrase.descartarEntregue()
            await preparar(numero)
            mudar(numero) { if $0.etapa == .revisao { $0.erro = Textos.t("Os dados da rede venceram. Confira de novo.") } }
            return
        }
        let endereco = atual.conta.address
        let dona = Sessao.shared.metadata.wallets.first { $0.id == atual.carteira }
        // De novo antes do PIN ou da biometria: os bytes do plano tem de ser exatamente a remocao, desta carteira.
        guard let dona, indisponivel(dona, rede: atual.rede) == nil, plano.walletID == atual.carteira,
              (try? EVMDelegationRevokeCheck.plan(plano, chain: atual.rede, owner: endereco)) != nil else {
            credencial.zerar()
            PortaDaPassphrase.descartarEntregue()
            mudar(numero) { $0.erro = Textos.t("Não foi possível preparar a remoção agora. Nada foi assinado.") }
            return
        }
        guard SigningSelfTest.passed(for: plano) else {
            credencial.zerar()
            PortaDaPassphrase.descartarEntregue()
            throw SigningSelfTest.Failure()
        }
        let assinado = try PortaDaPassphrase.assinar(plano, carteira: dona, digitada: passphrase, folga: folga, credencial: credencial)
        // Travou entre assinar e enviar: nada sai, como no envio.
        guard Sessao.shared.fase == .unlocked else { throw Sessao.Falha.travada }
        // A folha fechada no meio da assinatura: nada sai.
        guard trava.withLock({ folha?.numero == numero }) else { return }
        mudar(numero) { $0.etapa = .enviando }
        avisarFolha()
        // Na fila de nonces ANTES de transmitir (B1): a transmissao sem resposta pode ter chegado a rede.
        let pendente = EVMDelegationRevokeEngine.pending(assinado, plan: plano)
        if let pendente {
            anotar(carteira: atual.carteira, rede: atual.rede, endereco: endereco, nonce: pendente.nonce, hash: pendente.id,
                   privada: atual.rede.evmChainID == 1)
        }
        do {
            let enviada = try await motor.broadcast(assinado, plan: plano)
            anotar(carteira: atual.carteira, rede: atual.rede, endereco: endereco, nonce: enviada.nonce, hash: enviada.id, privada: enviada.privately)
            // Na Atividade, ja pendente (B7).
            Atividade.shared.anotarEnviado(EVMDelegationRevokeEngine.activityEntry(enviada, chain: atual.rede), carteira: atual.carteira)
            mudar(numero) {
                $0.enviada = enviada
                $0.prazo = Date().addingTimeInterval(240)
                $0.etapa = .esperando
            }
        } catch {
            if let falha = error as? EVMDelegationRevokeEngine.BroadcastFailure, !falha.maybeSent, let pendente {
                esquecer(carteira: atual.carteira, rede: atual.rede, endereco: endereco, hash: pendente.id)
            }
            let motivo = texto(error) ?? Textos.t("A remoção não saiu. Confira a Atividade antes de tentar de novo.")
            // O plano nao serve mais (o nonce pode ter sido gasto): e refeito (B4), com o motivo na tela, e o botao volta a
            // funcionar com o plano novo. Com a transmissao que talvez tenha saido, a fila de nonces ocupada faz o motor recusar
            // o plano novo, e a tela diz por que.
            await preparar(numero, motivo: motivo)
        }
    }

    /// A transacao da remocao na fila de nonces (o `NonceQueue.record` da remocao no iOS): o plano tem duas etapas e uma
    /// transacao so, que nao e um `EVMTransaction`, e o `FilaDeNonces.anotar` nao a ve.
    private static func anotar(carteira: UUID, rede: Chain, endereco: String, nonce: UInt64, hash: String, privada: Bool) {
        let chave = FilaDeNonces.chave(carteira: carteira, rede: rede, endereco: endereco)
        Sessao.shared.alterarOuDepois { metadata in
            var todas = metadata.pendingEVM ?? [:]
            let mantidas = (todas[chave] ?? []).filter { $0.nonce != nonce }
            todas[chave] = mantidas + [PendingEVMTransaction(nonce: nonce, hash: hash, sentAt: Date(), privateRoute: privada ? true : nil)]
            metadata.pendingEVM = todas
        }
    }

    /// A remocao que o operador recusou de vez sai da fila (o `NonceQueue.forget` do iOS, B1).
    private static func esquecer(carteira: UUID, rede: Chain, endereco: String, hash: String) {
        let chave = FilaDeNonces.chave(carteira: carteira, rede: rede, endereco: endereco)
        Sessao.shared.alterarOuDepois { metadata in
            guard var entradas = metadata.pendingEVM?[chave] else { return }
            entradas.removeAll { $0.hash.lowercased() == hash.lowercased() }
            metadata.pendingEVM?[chave] = entradas.isEmpty ? nil : entradas
        }
    }

    private static func avisarFolha() {
        guard let json = try? respostaDaFolha() else { return }
        Eventos.emitir("contratos.folha", json)
    }

    /// Um passo do acompanhamento (a tela chama a cada 4 s): o recibo pela regra de tres operadores do leitor e, confirmada
    /// (ou falha: a remocao vale mesmo com a execucao falhando), o codigo da conta em todos os operadores ate sair do
    /// contrato antigo (M1). Depois de 4 minutos sem confirmar, "pendente": segue na Atividade.
    ///
    /// B5 (revisao final de 08/12/2026): a leitura da folha e a marca de "em andamento" numa trava so. Antes eram duas, e duas
    /// chamadas seguidas passavam as duas pela conferencia e rodavam o acompanhamento em dobro.
    static func acompanhar() async {
        let pego = trava.withLock { () -> (Folha, EVMDelegationRevokeEngine.Sent, EVMDelegationRevokeEngine)? in
            guard var atual = folha, atual.etapa == .esperando, !atual.conferindo, !atual.acompanhando, let enviada = atual.enviada,
                  let motor = EVMDelegationRevokeEngine(chain: atual.rede) else { return nil }
            atual.acompanhando = true
            folha = atual
            return (atual, enviada, motor)
        }
        guard let (atual, enviada, motor) = pego else { return }
        let numero = atual.numero
        defer {
            trava.withLock {
                if var agora = folha, agora.numero == numero {
                    agora.acompanhando = false
                    folha = agora
                }
            }
        }
        if let prazo = atual.prazo, Date() > prazo {
            mudar(numero) { $0.etapa = .pendente }
            return
        }
        switch await motor.status(enviada.id) {
        case .pending:
            return
        case .failed, .confirmed:
            guard let original = atual.original else {
                mudar(numero) { $0.etapa = .pendente }
                return
            }
            mudar(numero) { $0.conferindo = true }
            avisarFolha()
            let fim = await motor.settle(atual.conta, original: original)
            mudar(numero) { $0.conferindo = false }
            switch fim {
            case .removed:
                mudar(numero) { $0.etapa = .removido }
                // A lista so muda se for a desta carteira: a folha aberta por um aviso de outra nao apaga a lista guardada.
                trava.withLock {
                    if lidas?.carteira == atual.carteira {
                        lidas?.linhas[atual.rede.id] = Linha(atual.rede, estado: "limpa")
                    }
                }
                await FilaDeNonces.podar(carteira: atual.carteira, rede: atual.rede, endereco: atual.conta.address)
                // A marca sai pela conferencia de sempre (todos os operadores), e a conta volta a receber e trocar.
                _ = await Sessao.shared.conferirControle(atual.carteira, redes: [atual.rede.id]).value
            case .reinstalled(let outro):
                mudar(numero) {
                    $0.outro = outro?.checksummed
                    $0.etapa = .continua
                }
            case .pending:
                // B9: o recibo confirmou; o que falta e os operadores mostrarem a conta sem o contrato.
                mudar(numero) {
                    $0.confirmouSemMostrar = true
                    $0.etapa = .pendente
                }
            }
        }
    }

    /// Fecha a folha `numero` (B3, revisao final de 08/12/2026). So ela: o fechar atrasado de uma folha antiga (a chamada sai
    /// da tela que ja foi embora) nao apaga a folha nova que o dono acabou de abrir. Sem numero (a tela de antes), fecha a de
    /// agora, salvo durante o envio.
    static func fechar(_ numero: Int? = nil) {
        trava.withLock {
            guard let atual = folha else { return }
            if let numero, atual.numero != numero { return }
            if numero == nil, atual.etapa == .enviando { return }
            folha = nil
        }
    }

    // MARK: A ponte

    /// A folha aberta, ou nenhuma ("folha" nulo).
    struct RespostaDaFolha: Encodable { let folha: RetratoDaFolha? }

    private static func respostaDaFolha() throws -> Data { try Nucleo.json(RespostaDaFolha(folha: retratoDaFolha())) }

    static func chamar(_ metodo: String, _ pedido: JSONValue) throws -> Data {
        switch metodo {
        case "contratos.lista":
            return try Nucleo.json(retrato())
        case "contratos.conferir":
            // "redes": so estas (o "Tentar de novo" das que nao responderam); sem elas, todas.
            let redes = pedido["redes"]?.arrayValue.map { Set($0.compactMap(\.stringValue)) }
            return try Nucleo.json(try esperar { await conferir(redes: redes) })
        case "contratos.abrir":
            // So a carteira em uso (a da lista dos Ajustes) ou a dona do aviso que a tela mostrou (`alvo`): o nucleo confere de
            // novo tudo antes de montar.
            guard let id = UUID(uuidString: pedido["carteira"]?.stringValue ?? ""), let rede = Chain.find(pedido["rede"]?.stringValue ?? ""),
                  let carteira = Sessao.shared.metadata.wallets.first(where: { $0.id == id }), indisponivel(carteira, rede: rede) == nil
            else { throw Nucleo.Falha(erro: "contratos.semConta") }
            try esperar { try await abrir(carteira: id, rede: rede) }
            return try respostaDaFolha()
        case "contratos.folha":
            return try respostaDaFolha()
        case "contratos.preparar":
            // So a folha parada na preparacao (o "Tentar de novo" depois da falha, B4): a revisao em curso nao perde o plano.
            if let numero = trava.withLock({ folha?.etapa == .preparando ? folha?.numero : nil }) { try esperar { await preparar(numero) } }
            return try respostaDaFolha()
        case "contratos.acompanhar":
            try esperar { await acompanhar() }
            return try respostaDaFolha()
        case "contratos.fechar":
            fechar(pedido["numero"]?.doubleValue.map { Int($0) })
            return try Nucleo.json(["ok": true])
        default:
            throw Nucleo.Falha(erro: "metodo desconhecido: \(metodo)")
        }
    }

    static func assinar(_ credencial: Credencial, passphrase: SecureBytes?, folga: Int?, numero: Int, plano: String) throws -> Data {
        let pedido = Embrulho((credencial, passphrase))
        try esperar { try await assinar(pedido.valor.0, passphrase: pedido.valor.1, folga: folga, vista: (numero, plano)) }
        return try respostaDaFolha()
    }
}
