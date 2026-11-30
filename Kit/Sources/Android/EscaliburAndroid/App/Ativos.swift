import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Gerenciar ativos (o `ManageAssetsView` do iOS) e as moedas custom (o `AddCustomTokenView`):
/// esconder um ativo da Carteira e do total, ler uma moeda na propria rede antes de guardar,
/// com dois provedores concordando nas casas, e remover. Os textos que dependem da rede vao como
/// codigo, e a tela escreve (`problema`); os da leitura ja vem escritos (`mensagem`).
enum Ativos {
    /// Uma moeda lida na rede, como a previa mostra.
    struct Token: Encodable {
        let id: String
        let simbolo: String
        let nome: String
        let rede: String
        let redeNome: String
        let casas: Int
        let fontes: [String]
        let notaDasCasas: String?
        /// Os sinais de golpe (`TokenSafety.Reason`), pelo nome: a tela tem o texto de cada um.
        let motivos: [String]
        let notas: [String]
        let envioIndisponivel: String?
        /// O contrato, o mint ou o mestre do jetton; na XRPL e na Stellar, o emissor.
        let referencia: String?
        let codigo: String?
        /// O nome do campo na rede ("Contrato do token", "Mint do token") e o explorador que mostra o token.
        let rotulo: String
        let explorador: String?
        let exploradorNome: String?
    }

    struct Opcao: Encodable {
        let rede: String
        let redeNome: String
        let token: Token
    }

    /// O resultado de encontrar ou ler: a moeda, as redes para escolher, ou o problema.
    struct Resposta: Encodable {
        var token: Token?
        var opcoes: [Opcao] = []
        /// "vazio", "enderecoInvalido", "codigoInvalido", "redeSemCustom", "naoToken", "listada",
        /// "jaNaCarteira", "naoAchado", "emissor", "segredo" (a frase ou a chave no campo, com o aviso em `mensagem`).
        var problema: String?
        var redeNome: String?
        var simboloListado: String?
        var mensagem: String?
    }

    /// A pagina de um token fora da lista, de uma moeda custom ou o contrato de um da lista (o `OtherTokenDetailView` e o
    /// `ContractPanel` do iOS): o contrato inteiro, o explorador, os sinais de golpe e o que da
    /// para fazer com ele.
    struct Detalhe: Encodable {
        let token: Token
        let suspeito: Bool
        let custom: Bool
        /// A rede aceita moeda custom e ela ainda nao e uma: "Adicionar como moeda custom".
        let podeAdicionar: Bool
    }

    struct Custom: Encodable {
        let id: String
        let simbolo: String
        let rede: String
        let redeNome: String
        let referencia: String
    }

    struct Lista: Encodable {
        let custom: [Custom]
        let ocultos: [String]
    }

    /// As moedas lidas esperando o dono conferir: so estas podem ser adicionadas.
    private static let trava = NSLock()
    nonisolated(unsafe) private static var lidas: [String: Asset] = [:]
    /// As lidas que a propria fonte da rede marca como golpe (`TokenSafety.Reason.flaggedBySource`), para a leitura do contrato.
    nonisolated(unsafe) private static var marcadasPelaFonte: Set<String> = []

    static func chamar(_ metodo: String, _ pedido: JSONValue) throws -> Data {
        switch metodo {
        case "ativos.lista":
            return try Nucleo.json(lista())
        case "ativos.visivel":
            try mostrar(pedido["id"]?.stringValue ?? "", visivel: pedido["visivel"]?.boolValue ?? true)
            return try Nucleo.json(Saldos.shared.retratoAtual())
        case "tokens.encontrar":
            let texto = pedido["texto"]?.stringValue ?? ""
            return try Nucleo.json(try esperar { await encontrar(texto) })
        case "tokens.ler":
            let rede = pedido["rede"]?.stringValue
            let endereco = pedido["endereco"]?.stringValue ?? ""
            let codigo = pedido["codigo"]?.stringValue ?? ""
            let emissor = pedido["emissor"]?.stringValue ?? ""
            return try Nucleo.json(try esperar { await ler(rede: rede, endereco: endereco, codigo: codigo, emissor: emissor) })
        case "tokens.adicionar":
            return try Nucleo.json(["simbolo": try adicionar(pedido["id"]?.stringValue ?? "")])
        case "tokens.detalhe":
            guard let detalhe = detalhe(pedido["id"]?.stringValue ?? "") else { throw Nucleo.Falha(erro: "tokens.semToken") }
            return try Nucleo.json(detalhe)
        case "tokens.remover":
            try remover(pedido["id"]?.stringValue ?? "")
            return try Nucleo.json(lista())
        // A leitura do contrato (o `ContractReadingSection` do iOS), com o cartao montado no Kit (`ContractReading`), o mesmo do
        // iPhone. "lendo" responde na hora; "ler" espera a leitura, e "cancelar" a interrompe quando a tela sai.
        // Com "troca" (o alvo da troca), o token comprado fora da lista na revisao dela, com a compra na moeda da rede.
        case "tokens.contrato.lendo":
            guard let alvo = alvoDaLeitura(pedido) else { return try Nucleo.json(["semLeitura": true]) }
            return try Nucleo.json(ContractReading.reading(alvo.asset))
        case "tokens.contrato.ler":
            guard let alvo = alvoDaLeitura(pedido) else { return try Nucleo.json(["semLeitura": true]) }
            return try LeiturasDoContrato.ler(pedido: pedido["pedido"]?.stringValue ?? "") {
                await ContractReading.read(alvo.asset, flaggedBySource: alvo.marcado, purchase: alvo.compra)
            }
        case "tokens.contrato.cancelar":
            LeiturasDoContrato.cancelar(pedido["pedido"]?.stringValue ?? "")
            return try Nucleo.json(["ok": true])
        // O destino do envio que e contrato, so na revisao do envio (o `DestinationContractReading` do iOS).
        case "tokens.destino.lendo":
            guard Envio.destinoDaLeitura() != nil else { return try Nucleo.json(["semLeitura": true]) }
            return try Nucleo.json(ContractReading.destinationReading)
        case "tokens.destino.ler":
            guard let destino = Envio.destinoDaLeitura() else { return try Nucleo.json(["semLeitura": true]) }
            return try LeiturasDoContrato.ler(pedido: pedido["pedido"]?.stringValue ?? "") {
                await ContractReading.readDestination(chain: destino.0, address: destino.1)
            }
        default:
            throw Nucleo.Falha(erro: "metodo desconhecido: \(metodo)")
        }
    }

    // MARK: Gerenciar

    static func lista() -> Lista {
        let metadata = Sessao.shared.metadata
        let custom = metadata.customTokens.compactMap { asset -> Custom? in
            guard let referencia = CustomToken.reference(asset.kind) else { return nil }
            return Custom(id: asset.id, simbolo: asset.symbol, rede: asset.chainID, redeNome: asset.chain?.name ?? asset.chainID, referencia: referencia)
        }
        return Lista(custom: custom, ocultos: Array(metadata.selectedWallet?.hiddenAssetIDs ?? []).sorted())
    }

    /// Esconder tira da Carteira e do total; o saldo continua na rede.
    static func mostrar(_ id: String, visivel: Bool) throws {
        guard !id.isEmpty else { return }
        try Sessao.shared.alterar { metadata in
            guard let indice = metadata.wallets.firstIndex(where: { $0.id == metadata.selectedWalletID }) else { return }
            if visivel { metadata.wallets[indice].hiddenAssetIDs.remove(id) } else { metadata.wallets[indice].hiddenAssetIDs.insert(id) }
        }
        Saldos.shared.reemitir()
    }

    static func remover(_ id: String) throws {
        try Sessao.shared.alterar { metadata in
            metadata.customAssets = metadata.customTokens.filter { $0.id != id }
        }
        Saldos.shared.reemitir()
        Task.detached { await Saldos.shared.atualizar(forcar: true) }
    }

    // MARK: Adicionar

    /// As redes com moeda custom em que esta carteira tem conta (todas, se nenhuma).
    private static func redes() -> [Chain] {
        let contas = Set(Sessao.shared.metadata.selectedWallet?.accounts.map(\.chainID) ?? [])
        let todas = Chain.all.filter(CustomToken.supports)
        let minhas = todas.filter { contas.contains($0.id) }
        return minhas.isEmpty ? todas : minhas
    }

    private static func jaNaCarteira(_ chain: Chain, _ kind: Asset.Kind) -> Bool {
        Sessao.shared.metadata.customTokens.contains { $0.chainID == chain.id && $0.kind == kind }
    }

    private static func problema(_ problema: CustomToken.Problem, _ chain: Chain) -> Resposta {
        var resposta = Resposta(redeNome: chain.name)
        switch problema {
        case .unsupportedChain: resposta.problema = "redeSemCustom"
        case .empty: resposta.problema = "vazio"
        case .invalidAddress: resposta.problema = "enderecoInvalido"
        case .invalidCode: resposta.problema = "codigoInvalido"
        case .alreadyListed(let listada):
            resposta.problema = "listada"
            resposta.simboloListado = listada.symbol
        case .notAToken: resposta.problema = "naoToken"
        }
        return resposta
    }

    private static func guardar(_ facts: TokenFacts) -> Token {
        trava.withLock {
            lidas[facts.asset.id] = facts.asset
            if facts.reasons.contains(.flaggedBySource) { marcadasPelaFonte.insert(facts.asset.id) }
        }
        return token(facts.asset, fontes: facts.sources, notaDasCasas: facts.decimalsNote, motivos: facts.reasons, notas: facts.notes)
    }

    // MARK: A pagina do token

    /// Um ativo da carteira em uso pelo id: nativa, da lista, custom ou fora da lista.
    static func ativo(_ id: String) -> Asset? {
        if let rede = Chain.all.first(where: { Asset.native($0).id == id }) { return .native(rede) }
        if let listado = TokenRegistry.tokens.first(where: { $0.id == id }) { return listado }
        if let custom = Sessao.shared.metadata.customTokens.first(where: { $0.id == id }) { return custom }
        return Saldos.shared.foraDaLista(id)?.asset
    }

    static func detalhe(_ id: String) -> Detalhe? {
        let custom = Sessao.shared.metadata.customTokens.first { $0.id == id }
        let fora = custom == nil ? Saldos.shared.foraDaLista(id) : nil
        // Tambem o token da lista: o contrato dele, com o explorador, na pagina do ativo.
        guard let asset = custom ?? fora?.asset ?? ativo(id), CustomToken.reference(asset.kind) != nil else { return nil }
        let suspeito = fora?.isSuspicious == true
        return Detalhe(
            token: token(asset, fontes: [], notaDasCasas: nil, motivos: suspeito ? fora?.reasons ?? [] : [], notas: []),
            suspeito: suspeito, custom: custom != nil,
            podeAdicionar: custom == nil && !suspeito && asset.chain.map(CustomToken.supports) == true
        )
    }

    /// O token da leitura do contrato: uma moeda lida esperando a conferencia, ou um ativo da carteira, so na EVM e na Solana. E se
    /// a fonte da rede o marca como golpe (o mesmo que o iOS passa).
    private static func alvoDaLeitura(_ pedido: JSONValue) -> (asset: Asset, marcado: Bool, compra: BigUInt?)? {
        if let troca = pedido["troca"]?.stringValue {
            guard let compra = Troca.compraDaLeitura(alvo: troca) else { return nil }
            return (compra.0, Saldos.shared.foraDaLista(compra.0.id)?.reasons.contains(.flaggedBySource) == true, compra.1)
        }
        let id = pedido["id"]?.stringValue ?? ""
        let (lida, marcada) = trava.withLock { (lidas[id], marcadasPelaFonte.contains(id)) }
        guard let asset = lida ?? ativo(id), ContractReading.supports(asset) else { return nil }
        return (asset, marcada || Saldos.shared.foraDaLista(id)?.reasons.contains(.flaggedBySource) == true, nil)
    }

    private static func token(_ asset: Asset, fontes: [String], notaDasCasas: String?, motivos: [TokenSafety.Reason], notas: [String]) -> Token {
        var codigo: String?
        if case .issued(let code, _) = asset.kind { codigo = code }
        return Token(
            id: asset.id, simbolo: asset.symbol, nome: asset.name, rede: asset.chainID, redeNome: asset.chain?.name ?? asset.chainID,
            casas: asset.decimals, fontes: fontes, notaDasCasas: notaDasCasas, motivos: motivos.map(\.rawValue),
            notas: notas, envioIndisponivel: asset.chain.flatMap(CustomToken.sendUnavailableReason),
            referencia: CustomToken.reference(asset.kind), codigo: codigo,
            rotulo: asset.chain.map(CustomToken.addressLabel) ?? "",
            explorador: asset.chain.flatMap { rede in
                guard CustomToken.explorerShowsToken(rede), let referencia = CustomToken.reference(asset.kind) else { return nil }
                return rede.explorerURL(address: referencia)?.absoluteString
            },
            exploradorNome: asset.chain?.explorerName
        )
    }

    /// A rede pelo contrato: as redes da carteira em que o formato vale, lidas ao mesmo tempo; fica
    /// a que tem o token. Mais de uma (o mesmo endereco em varias EVM), o dono escolhe.
    static func encontrar(_ bruto: String) async -> Resposta {
        let texto = bruto.trimmingCharacters(in: .whitespacesAndNewlines)
        // Nada com cara de segredo vai a rede: o encontrar le o contrato em todas as redes da carteira (como no iOS).
        if Envio.ehSegredo(texto, rede: nil) { return Resposta(problema: "segredo", mensagem: Envio.avisoDoSegredo(texto)) }
        var listada: Resposta?
        var candidatos: [(Chain, Asset.Kind)] = []
        for rede in redes() where !CustomToken.usesIssuer(rede) {
            do {
                candidatos.append((rede, try CustomToken.kind(chain: rede, address: texto)))
            } catch let falha as CustomToken.Problem {
                if case .alreadyListed = falha { listada = problema(falha, rede) }
            } catch {}
        }
        guard !candidatos.isEmpty else { return listada ?? Resposta(problema: "enderecoNenhumaRede") }
        let novos = candidatos.filter { !jaNaCarteira($0.0, $0.1) }
        guard !novos.isEmpty else { return Resposta(problema: "jaNaCarteira") }
        // Uma rede que nao respondeu nao e uma rede sem o token: sem nenhum achado, o aviso diz
        // para tentar de novo em vez de dizer que o contrato nao existe.
        var achados: [(Chain, TokenFacts)] = []
        var semResposta = false
        await withTaskGroup(of: (Chain, Result<TokenFacts, TokenInspectionError>).self) { grupo in
            for (rede, kind) in novos {
                grupo.addTask {
                    do {
                        return (rede, .success(try await TokenInspector.shared.inspect(chain: rede, kind: kind)))
                    } catch {
                        return (rede, .failure(error as? TokenInspectionError ?? .notEnoughSources))
                    }
                }
            }
            for await (rede, resultado) in grupo {
                switch resultado {
                case .success(let facts): achados.append((rede, facts))
                case .failure(.notAToken), .failure(.unsupported): break
                case .failure: semResposta = true
                }
            }
        }
        let ordem = Dictionary(Chain.all.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { primeiro, _ in primeiro })
        achados.sort { (ordem[$0.0.id] ?? .max) < (ordem[$1.0.id] ?? .max) }
        if achados.count == 1, let unico = achados.first { return Resposta(token: guardar(unico.1)) }
        if achados.count > 1 {
            return Resposta(opcoes: achados.map { Opcao(rede: $0.0.id, redeNome: $0.0.name, token: guardar($0.1)) })
        }
        if let listada { return listada }
        if semResposta { return Resposta(mensagem: TokenInspectionError.notEnoughSources.errorDescription) }
        return Resposta(problema: "naoAchado")
    }

    /// Com a rede escolhida, ou a moeda emitida (a rede sai do emissor: r... e XRP Ledger, G... e Stellar).
    static func ler(rede id: String?, endereco: String, codigo: String, emissor: String) async -> Resposta {
        var alvo = id.flatMap(Chain.find)
        if alvo == nil {
            let limpo = emissor.trimmingCharacters(in: .whitespacesAndNewlines)
            alvo = limpo.hasPrefix("r") ? Chain.find("xrpl") : (limpo.hasPrefix("G") ? Chain.find("stellar") : nil)
            guard alvo != nil else { return Resposta(problema: "emissor") }
        }
        guard let rede = alvo else { return Resposta(problema: "emissor") }
        for campo in [endereco, codigo, emissor] {
            let texto = campo.trimmingCharacters(in: .whitespacesAndNewlines)
            if Envio.ehSegredo(texto, rede: rede) { return Resposta(problema: "segredo", mensagem: Envio.avisoDoSegredo(texto, rede: rede)) }
        }
        let kind: Asset.Kind
        do {
            kind = CustomToken.usesIssuer(rede)
                ? try CustomToken.kind(chain: rede, code: codigo, issuer: emissor)
                : try CustomToken.kind(chain: rede, address: endereco)
        } catch let falha as CustomToken.Problem {
            return problema(falha, rede)
        } catch {
            return Resposta(problema: "enderecoInvalido", redeNome: rede.name)
        }
        if jaNaCarteira(rede, kind) { return Resposta(problema: "jaNaCarteira") }
        do {
            return Resposta(token: guardar(try await TokenInspector.shared.inspect(chain: rede, kind: kind)))
        } catch {
            return Resposta(mensagem: (error as? LocalizedError)?.errorDescription ?? Textos.t("Não foi possível ler a moeda na rede agora."))
        }
    }

    /// Guarda a moeda que o dono conferiu na previa, e le a rede dela de novo.
    static func adicionar(_ id: String) throws -> String {
        guard let asset = trava.withLock({ lidas[id] }) else {
            // Ja salva (um segundo toque enquanto a folha fecha): a mesma resposta, sem salvar de novo e sem erro.
            if let salva = Sessao.shared.metadata.customTokens.first(where: { $0.id == id }) { return salva.symbol }
            throw Nucleo.Falha(erro: "tokens.naoLida")
        }
        try Sessao.shared.alterar { metadata in
            var lista = metadata.customTokens
            guard !lista.contains(where: { $0.id == asset.id }) else { return }
            lista.append(asset)
            metadata.customAssets = lista
        }
        trava.withLock {
            lidas = [:]
            marcadasPelaFonte = []
        }
        Saldos.shared.reemitir()
        Task.detached { await Saldos.shared.atualizar(forcar: true) }
        return asset.symbol
    }
}

/// As leituras de contrato em andamento, por pedido: a tela do Kotlin espera a resposta numa thread de fundo e, ao sair, cancela
/// pelo mesmo pedido (a espera da ponte nao para sozinha com a corrotina). Nada fica guardado depois da resposta.
enum LeiturasDoContrato {
    private static let trava = NSLock()
    nonisolated(unsafe) private static var tarefas: [String: Task<ContractReadingCard?, Never>] = [:]
    /// Cancelamentos que chegaram antes da leitura comecar.
    nonisolated(unsafe) private static var antecipados: Set<String> = []

    static func ler(pedido: String, _ leitura: @escaping @Sendable () async -> ContractReadingCard?) throws -> Data {
        let tarefa = Task { await leitura() }
        let cancelada = trava.withLock { () -> Bool in
            if antecipados.remove(pedido) != nil { return true }
            tarefas[pedido] = tarefa
            return false
        }
        if cancelada { tarefa.cancel() }
        defer { trava.withLock { tarefas[pedido] = nil } }
        guard let cartao = try esperar({ await tarefa.value }) else { return try Nucleo.json(["cancelada": true]) }
        return try Nucleo.json(cartao)
    }

    static func cancelar(_ pedido: String) {
        guard !pedido.isEmpty else { return }
        let tarefa = trava.withLock { () -> Task<ContractReadingCard?, Never>? in
            if let tarefa = tarefas[pedido] { return tarefa }
            // A tela saiu antes da leitura chegar aqui; o conjunto nunca cresce sem limite.
            if antecipados.count > 64 { antecipados.removeAll() }
            antecipados.insert(pedido)
            return nil
        }
        tarefa?.cancel()
    }
}
