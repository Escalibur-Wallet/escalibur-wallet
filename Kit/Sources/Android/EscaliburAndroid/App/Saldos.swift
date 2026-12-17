import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import Foundation

/// Os saldos e precos da carteira em uso: o `Portfolio` do iOS (App/Services/Portfolio.swift),
/// com a mesma leitura (seis redes por vez, as com saldo primeiro, mais duas tentativas para quem
/// falhou) e a mesma conta das linhas. A cada rede que chega, a interface recebe o retrato novo
/// pelo evento "saldos".
final class Saldos: @unchecked Sendable {
    static let shared = Saldos()

    /// Um ativo na lista: o mesmo ativo em varias redes vira uma linha so.
    struct Linha: Encodable {
        let id: String
        let simbolo: String
        let nome: String
        let coingecko: String?
        /// O id do grafico: o da lista conferida ou, no token reconhecido, o que o CoinGecko deu
        /// ao contrato (o grafico do iOS para reconhecido, MarketChartSection).
        let grafico: String?
        /// A logo embarcada da linha: a da moeda da lista ou, no reconhecido, a da moeda que ele e, so quando a lista
        /// embarcada tem esse contrato para esse id (`CoinList.confirms`). Sem isso, as letras.
        let logo: String?
        let estavel: Bool
        var posicoes: [Posicao]
        let preco: Double?
        let variacao24h: Double?
        let valor: Double?
        let casas: Int
        /// A soma das redes nas casas da linha, em unidades inteiras (texto decimal).
        let total: String
        let reconhecido: Bool
        let custom: Bool
        let conferido: Bool
        /// Token que chegou sozinho e o dono nunca trocou pelo app: o valor e estimativa de uma fonte so, fora do total
        /// e da variacao (`WalletTotal`, pentest final, C1, o `outsideTotal` do iOS).
        var foraDoTotal = false
        /// O que a linha soma no total, posicao por posicao (`WalletTotal.split`): a rede que conta entra e a que so chegou
        /// fica de fora. nil: a linha inteira conta (lista conferida, custom).
        var valorNoTotal: Double? = nil
        /// O valor estimado das posicoes que ficaram de fora, e quantas sao.
        var valorFora: Double = 0
        var posicoesFora: Int = 0
        /// A moeda custom imita uma protegida: o selo vira "Suspeito" em toda linha (C3, o `imitatesKnown` do iOS).
        var imita = false
        /// As redes em que a carteira recebe esta moeda, com saldo ou nao (as da linha primeiro): a pergunta "Em qual rede
        /// receber?" da pagina da moeda (o `receivable` do iOS). Vazio: so as da linha.
        var receber: [Posicao] = []
        /// O preco e o ultimo conhecido, mais velho que `LastKnownQuotes.staleAfter`: a hora dele (o `staleSince` do iOS,
        /// pedido do dono, 15/12/2026). A linha mostra o valor com a hora no lugar da variacao. nil: recente, ou ainda
        /// esperando a leitura (a marca so vem depois dela).
        var desde: Date? = nil
        /// Nenhuma posicao da linha foi lida agora (`Posicao.naoLida`): a linha fica apagada (pentest de 15/12/2026, D12).
        var naoLida = false
    }

    struct Posicao: Encodable {
        let rede: String
        let redeNome: String
        let ativo: String
        let quantidade: String
        let disponivel: String
        let casas: Int
        let contrato: String?
        /// O ultimo saldo conhecido, nao lido agora (`ChainBalance.carried`, pentest de 15/12/2026, D12): so para a tela,
        /// apagado. `disponivel` vem "0", e a pagina do ativo nao envia, troca nem leva por ponte a partir dela.
        var naoLida = false
        /// Pentest de 15/12/2026, L1 (como no iOS): sem leitura de verdade ha mais de 6 horas, a hora dela (ms): a posicao sai
        /// do total, e a pagina do ativo diz "Não lido desde …". nil nas outras.
        var naoLidaDesde: Double? = nil
    }

    struct Outro: Encodable {
        let id: String
        let simbolo: String
        let nome: String
        let rede: String
        let quantidade: String
        let casas: Int
        let preco: Double?
        let variacao24h: Double?
        let valor: Double?
        let suspeito: Bool
        let logo: String?
        /// O id da moeda que a lista embarcada confirma pelo contrato (`CoinList.coinID`): o preco e o grafico pelo id.
        let idDoCatalogo: String?
        /// A logo embarcada que este token pode mostrar (`TokenLogoPolicy`): nunca com alto risco, suspeito ou imitacao.
        let logoConfirmada: String?
        /// O valor e estimativa de uma fonte so, fora do total: o token so chegou, nunca passou por uma troca do dono (C1).
        var foraDoTotal = true
        /// C5: o nome da ponte do embrulhado isento de imitacao (`TokenSafety.bridgeName`), ao lado da rede, como no iOS.
        var ponte: String? = nil
        /// O preco e o ultimo conhecido, desta hora (`Linha.desde`).
        var desde: Date? = nil
    }

    struct Retrato: Encodable {
        let carteira: String?
        let linhas: [Linha]
        let todasAsLinhas: [Linha]
        let outros: [Outro]
        /// Os outros sem suspeita, escondidos ou nao: o Gerenciar ativos lista todos.
        let todosOsOutros: [Outro]
        let suspeitos: [Outro]
        let total: Double
        let variacao24h: Double
        let variacao24hPct: Double
        let carregando: Bool
        /// Algum saldo desta leitura ainda pode chegar (as novas tentativas incluidas): o Enviar so diz "nada para enviar"
        /// sem isto, sem esperar as cotacoes e o reconhecimento (o `readingBalances` do iOS, 09/12/2026).
        let lendoSaldos: Bool
        let falhas: [String]
        let atualizado: Date?
        let semRede: Bool
        let tokensDesconhecidos: Int
        let moeda: String
        /// O preco do bitcoin nas outras moedas, para o total em outra unidade.
        let bitcoin: [String: Double]
        /// O valor estimado dos tokens a mostra que ficaram fora do total, e quantos sao: a linha discreta sob o total
        /// (o `outsideValue` e o `outsideCount` do iOS).
        var valorForaDoTotal: Double = 0
        var tokensForaDoTotal: Int = 0
    }

    private let trava = NSLock()
    private var carteiraID: UUID?
    private var saldos: [String: ChainBalance] = [:]
    private var cotacoes: [String: Quote] = [:]
    /// Os precos convertidos na troca de moeda, e quando: ficam por 10 minutos enquanto o preco na moeda nova nao chega (a
    /// fonte de reserva nao tem os tokens menores, e um token pequeno ficava carregando). O resto que a resposta nao traz sai, e
    /// o convertido nunca vai para o cache. As chaves: o id do CoinGecko, ou `prefixoDeContrato` + o `Asset.id`.
    private var convertidas: [String: Date] = [:]
    /// Pentest de 15/12/2026, F4 (o `convertedFetchedAt` do iOS): a hora em que o preco convertido foi buscado na fonte (na
    /// moeda antiga). So vale com a chave em `convertidas`; o mais velho que `LastKnownQuotes.staleAfter` mostra essa hora.
    private var buscadasEm: [String: Date] = [:]
    static let prazoDasConvertidas: TimeInterval = 600
    private var cotacoesPorContrato: [String: Quote] = [:]
    /// A ultima cotacao de verdade de cada ativo, com a hora dela (o `lastKnown` do iOS, pedido do dono, 15/12/2026): a
    /// resposta que falhou ou veio sem alguns ids (o CoinGecko em pausa e a reserva sem os tokens menores) nunca tira o
    /// preco que a carteira ja tinha; a linha e o total mostram esse preco com a hora, ate um dia. As chaves sao as do cache.
    /// `cotacoes` e `cotacoesPorContrato` NAO sao so a resposta de agora (o cache da abertura, o convertido na troca de
    /// moeda, o preco por contrato ate um dia): quem DECIDE pelo preco le `cotacaoFirme` / `precoFirme` / `variacao`, so a
    /// resposta de verdade de ate `LastKnownQuotes.staleAfter` (o `firmQuote` do iOS, pentest de 15/12/2026, D6).
    private var conhecidas = LastKnownQuotes()
    #if DEBUG
    /// So no build de depuracao (`--es tela carteira-precos|carteira-sem-fonte`, o `-tela carteira-desatualizada` do iOS,
    /// 16/12/2026), so na tela: 100 ETH e 1.250 USDC de exemplo; `precos`, a ultima cotacao conhecida do ETH de 2 horas atras
    /// (a fonte respondeu pelo resto); `sem-fonte`, a leitura de precos sem resposta de nenhuma fonte e toda cotacao conhecida
    /// de 2 horas atras. Desde 16/12/2026 nenhum dos dois mostra aviso, relogio nem tom apagado (decisao do dono).
    nonisolated(unsafe) static var demo: String?
    private static var demoSemFonte: Bool { demo == "sem-fonte" }

    /// Os saldos e as idades do `demo`, por cima do que a rede trouxe, a cada retrato. Chamar com a trava.
    private func aplicarDemo() {
        guard let demo = Self.demo else { return }
        let agora = Date()
        let exemplos: [(String, Holding)] = [
            ("ethereum", Holding(asset: .native(.ethereum), amount: BigUInt(100) * BigUInt.power(of: 10, 18))),
        ] + (TokenRegistry.tokens.first { $0.chainID == "base" && $0.symbol == "USDC" }.map { [("base", Holding(asset: $0, amount: BigUInt(1_250_000_000)))] } ?? [])
        for (rede, exemplo) in exemplos {
            let lido = saldos[rede]
            let resto = (lido?.holdings ?? []).filter { $0.asset.id != exemplo.asset.id }
            saldos[rede] = ChainBalance(chainID: rede, holdings: resto + [exemplo], accountExists: true, unknownTokenCount: lido?.unknownTokenCount ?? 0,
                                        fetchedAt: lido?.fetchedAt ?? agora, unlisted: lido?.unlisted, reservedNative: lido?.reservedNative,
                                        carried: lido?.carried, carriedReadAt: lido?.carriedReadAt)
        }
        let velha = agora.addingTimeInterval(-2 * 3_600)
        var chaves = Set(conhecidas.entries.keys.filter { demo == "sem-fonte" || $0 == "ethereum" })
        if conhecidas.entries["ethereum"] == nil, cotacoes["ethereum"] != nil { chaves.insert("ethereum") }
        for chave in chaves {
            guard let cotacao = conhecidas.entries[chave]?.quote ?? cotacoes[chave],
                  (conhecidas.entries[chave]?.fetchedAt ?? agora) > velha else { continue }
            conhecidas.remove(chave)
            conhecidas.record([chave: DatedQuote(quote: cotacao, fetchedAt: velha)], now: agora)
            if chave == "ethereum", cotacoes[chave] == nil { cotacoes[chave] = cotacao }
        }
    }
    #endif
    private var precosDoBitcoin: [String: Double] = [:]
    /// A moeda em que as cotacoes guardadas estao: logo depois de trocar a moeda do app, os valores
    /// ainda sao da anterior ate a leitura nova chegar, e o retrato diz isso para a tela converter.
    private var moedaDasCotacoes: String?
    private var carregando = false
    /// Os saldos da carteira em uso ja chegaram nesta leitura, as novas tentativas incluidas (o `balancesSettled` do iOS).
    private var saldosLidos = false
    private var pendente = false
    private var falhas: [Chain] = []
    private var atualizado: Date?
    private var semRede = false
    private var lidas: Set<UUID> = []
    private var ultimaLeitura: [UUID: Date] = [:]

    static let intervaloAutomatico: TimeInterval = 60
    static let intervaloRedeVazia: TimeInterval = 300
    static let leiturasParalelas = 6
    static let prefixoDeContrato = "contrato:"

    /// As cotacoes novas, com as convertidas na troca de moeda que ainda nao vieram e estao no prazo. Chamar com a trava.
    /// A resposta entra tambem em `conhecidas`, com a hora de cada cotacao, e o que nao veio fica la (15/12/2026).
    private func juntar(_ novas: [String: DatedQuote], moeda: String) -> [String: Quote] {
        guard moedaDasCotacoes == moeda else {
            // As conhecidas eram de outra moeda: recomecam nesta.
            if moedaDasCotacoes != nil { conhecidas.removeAll() }
            conhecidas.record(novas)
            convertidas = [:]
            return novas.mapValues(\.quote)
        }
        conhecidas.record(novas)
        let agora = Date()
        let ficam = cotacoes.filter { chave, _ in novas[chave] == nil && noPrazo(chave, agora) }
        convertidas = convertidas.filter { chave, _ in chave.hasPrefix(Self.prefixoDeContrato) || ficam[chave] != nil }
        return novas.mapValues(\.quote).merging(ficam) { nova, _ in nova }
    }

    /// Tira dos mapas o convertido que passou do prazo: com as fontes fora, ele sumia so do `preco`, e os totais e as
    /// linhas ainda o mostravam (revisao de seguranca de 05/11/2026). Chamar com a trava.
    private func purgarConvertidasVencidas() {
        let agora = Date()
        for chave in convertidas.keys where !noPrazo(chave, agora) {
            convertidas[chave] = nil
            if chave.hasPrefix(Self.prefixoDeContrato) {
                cotacoesPorContrato[String(chave.dropFirst(Self.prefixoDeContrato.count))] = nil
            } else {
                cotacoes[chave] = nil
            }
        }
        // A cotacao de verdade que passou de um dia sem resposta nova (`LastKnownQuotes.maxAge`): volta a "sem preco".
        for chave in conhecidas.expire(now: agora) where convertidas[chave] == nil {
            if chave.hasPrefix(Self.prefixoDeContrato) {
                cotacoesPorContrato[String(chave.dropFirst(Self.prefixoDeContrato.count))] = nil
            } else {
                cotacoes[chave] = nil
            }
        }
    }

    /// A cotacao que a linha mostra, e desde quando ela esta desatualizada (o `shownQuote` do iOS). O convertido mostra o
    /// que esta em `atual`, como antes; o resto, a ultima conhecida que ainda vale. Chamar com a trava.
    private func mostrada(_ chave: String, atual: Quote?, agora: Date) -> (cotacao: Quote, desde: Date?)? {
        if convertidas[chave] != nil {
            // F4: a idade de verdade do convertido (a hora da busca na moeda antiga), e nao a da conversao.
            let origem = buscadasEm[chave].flatMap { LastKnownQuotes.isStale($0, now: agora) ? $0 : nil }
            return atual.map { ($0, origem) }
        }
        if let conhecida = conhecidas.quote(chave, now: agora) {
            return (conhecida.quote, LastKnownQuotes.isStale(conhecida.fetchedAt, now: agora) ? conhecida.fetchedAt : nil)
        }
        return atual.map { ($0, nil) }
    }

    /// O convertido ainda esta no prazo. Chamar com a trava.
    private func noPrazo(_ chave: String, _ agora: Date) -> Bool {
        convertidas[chave].map { agora.timeIntervalSince($0) < Self.prazoDasConvertidas } ?? false
    }

    /// Os precos por contrato novos, com os de antes: os de verdade ficam, como antes; os convertidos, so no prazo. Chamar
    /// com a trava.
    private func juntarPorContrato(_ achados: [String: DatedQuote]) -> [String: Quote] {
        let agora = Date()
        conhecidas.record(Dictionary(uniqueKeysWithValues: achados.map { (Self.prefixoDeContrato + $0.key, $0.value) }))
        let ficam = cotacoesPorContrato.filter { id, _ in
            let chave = Self.prefixoDeContrato + id
            guard achados[id] == nil else { return false }
            if convertidas[chave] != nil { return noPrazo(chave, agora) }
            // Os de verdade ficam ate vencer (`LastKnownQuotes.maxAge`); sem hora (nunca deveria faltar), como antes.
            return conhecidas.entries[chave] == nil || conhecidas.quote(chave, now: agora) != nil
        }
        convertidas = convertidas.filter { chave, _ in
            !chave.hasPrefix(Self.prefixoDeContrato) || ficam[String(chave.dropFirst(Self.prefixoDeContrato.count))] != nil
        }
        return ficam.merging(achados.mapValues(\.quote)) { $1 }
    }

    /// Os mapas por ativo (a cotacao por contrato e o reconhecimento de token) so com o que as carteiras que ficam tem no
    /// cache de saldo: os tokens que so a removida tinha saem com ela (revisao da decima terceira passada).
    /// `mantendo`: o que a leitura em curso tem na memoria e o cache de saldo ainda nao tem.
    static func podarPorAtivo(_ metadata: inout Metadata, mantendo extra: Set<String> = []) {
        let restam = Set(metadata.balanceCache.values.flatMap(\.values).flatMap { saldo in
            saldo.holdings.map(\.asset.id) + (saldo.carried ?? []).map(\.asset.id) + (saldo.unlisted ?? []).map(\.asset.id)
        }).union(extra)
        metadata.recognizedTokens = metadata.recognizedTokens?.filter { restam.contains($0.key) }
        metadata.unrecognizedChecks = metadata.unrecognizedChecks?.filter { restam.contains($0.key) }
        metadata.quoteCache = metadata.quoteCache.filter { chave, _ in
            !chave.hasPrefix(prefixoDeContrato) || restam.contains(String(chave.dropFirst(prefixoDeContrato.count)))
        }
        let cache = metadata.quoteCache
        metadata.quoteDates = metadata.quoteDates?.filter { cache[$0.key] != nil }
    }

    /// Travou ou apagou: nada da carteira fica na memoria.
    func esquecer() {
        trava.withLock {
            carteiraID = nil
            saldos = [:]
            cotacoes = [:]
            convertidas = [:]
            moedaDasCotacoes = nil
            cotacoesPorContrato = [:]
            conhecidas.removeAll()
            falhas = []
            atualizado = nil
            lidas = []
            ultimaLeitura = [:]
        }
    }

    /// Mostra o cache da carteira em uso na hora.
    func mostrar() -> Retrato {
        let metadata = Sessao.shared.metadata
        guard let wallet = metadata.selectedWallet else { return retrato(nil, metadata) }
        trava.withLock {
            if carteiraID != wallet.id {
                carteiraID = wallet.id
                saldosLidos = false
                saldos = metadata.balanceCache[wallet.id] ?? [:]
                // O cache com a hora de cada cotacao; a gravada antes de 15/12/2026 leva a hora da ultima leitura. A que passou
                // de um dia nao volta para a tela.
                conhecidas = LastKnownQuotes(cache: metadata.quoteCache, dates: metadata.quoteDates, fallback: metadata.cachedAt)
                conhecidas.expire(now: Date())
                let guardadas = conhecidas.quotes
                cotacoes = guardadas.filter { !$0.key.hasPrefix(Self.prefixoDeContrato) }
                convertidas = [:]
                moedaDasCotacoes = cotacoes.isEmpty ? nil : metadata.settings.currency
                cotacoesPorContrato = Dictionary(uniqueKeysWithValues: guardadas.compactMap { chave, cotacao in
                    chave.hasPrefix(Self.prefixoDeContrato) ? (String(chave.dropFirst(Self.prefixoDeContrato.count)), cotacao) : nil
                })
                atualizado = metadata.cachedAt
                falhas = []
            }
        }
        return retrato(wallet, metadata)
    }

    /// `forcar`: o dono pediu (puxar, tentar de novo). Sem ele, so le se a ultima leitura tiver
    /// mais de 1 minuto, e pula a rede vazia lida ha pouco.
    func atualizar(forcar: Bool) async {
        _ = mostrar()
        // A vez da carteira (17/12/2026): outra escolhida (a com passphrase, por exemplo) ou travado no meio, nenhum pedido mais
        // desta leitura sai (`Sessao.aindaNa`), e nada pela metade e gravado: a proxima abertura dela le de novo.
        guard let wallet = Sessao.shared.metadata.selectedWallet, let vez = Sessao.shared.vez, vez.carteira == wallet.id else { return }
        let seguir = trava.withLock { () -> Bool in
            if !forcar, lidas.contains(wallet.id), let ultima = ultimaLeitura[wallet.id],
               Date().timeIntervalSince(ultima) < Self.intervaloAutomatico {
                return false
            }
            guard !carregando else { pendente = true; return false }
            carregando = true
            saldosLidos = false
            return true
        }
        guard seguir else { return }
        emitir()
        var alvo = (carteira: wallet, vez: vez)
        var forcarAgora = forcar
        while true {
            // De ou para uma carteira com passphrase, o primeiro pedido espera o intervalo da troca (`IntervaloDaTroca`).
            let atual = alvo
            if let licenca = await IntervaloDaTroca.shared.licenca(atual.carteira, enquanto: { Sessao.shared.aindaNa(atual.vez) }) {
                await ler(atual.carteira, forcar: forcarAgora, vez: atual.vez)
                IntervaloDaTroca.shared.terminou(licenca)
            }
            // Outro pedido chegou durante esta leitura: le de novo a carteira escolhida AGORA. Antes so lia se ainda fosse a
            // mesma, e a carteira escolhida no meio de uma leitura da anterior nunca era lida (sweep de 17/12/2026).
            // A conferencia do pedido e o fim da leitura na mesma trava (17/12/2026): o pedido que chegava entre as duas se perdia.
            let mais = trava.withLock { () -> Bool in
                guard pendente else {
                    carregando = false
                    return false
                }
                pendente = false
                return true
            }
            guard mais else { break }
            guard let escolhida = Sessao.shared.metadata.selectedWallet, let vezAgora = Sessao.shared.vez, vezAgora.carteira == escolhida.id else {
                // Travado ou sem carteira: nada a ler.
                trava.withLock {
                    pendente = false
                    carregando = false
                }
                break
            }
            alvo = (escolhida, vezAgora)
            forcarAgora = true
        }
        emitir()
        // A fila de nonces desta carteira (o `pruneAll` do iOS): a transacao que confirmou com o app em segundo plano ou em
        // outra tela deixa de segurar a conta na volta, sem o dono abrir um envio (08/12/2026). So com ela ainda escolhida, e
        // parando a cada conta se deixar de ser.
        if Sessao.shared.aindaNa(alvo.vez) { await FilaDeNonces.podarTodas(carteira: alvo.carteira.id, vez: alvo.vez) }
    }

    /// Le uma rede so, agora (o `refreshChain` do iOS): a troca le de novo o saldo da rede ao abrir
    /// e depois de cada troca, para o "Max" nunca usar um saldo velho (visto pelo dono, 03/11/2026).
    func atualizarRede(_ rede: Chain) async {
        let metadata = Sessao.shared.metadata
        guard let wallet = metadata.selectedWallet, let conta = wallet.account(rede), !metadata.settings.disabledChainIDs.contains(rede.id),
              let vez = Sessao.shared.vez, vez.carteira == wallet.id else { return }
        let enderecos = Self.enderecos(conta, rede: rede, uso: wallet.utxoUsage[rede.id])
        guard let licenca = await IntervaloDaTroca.shared.licenca(wallet, enquanto: { Sessao.shared.aindaNa(vez) }) else { return }
        defer { IntervaloDaTroca.shared.terminou(licenca) }
        guard let lido = try? await BalanceService.shared.balance(chain: rede, addresses: enderecos, custom: metadata.customTokens),
              Sessao.shared.aindaNa(vez) else { return }
        let mesma = trava.withLock { () -> Bool in
            guard carteiraID == wallet.id else { return false }
            saldos[rede.id] = lido.carryingUnread(from: saldos[rede.id])
            return true
        }
        if mesma { emitir() }
    }

    static func redeVaziaConhecida(_ saldo: ChainBalance?) -> Bool {
        guard let saldo else { return false }
        // Com um token nao lido (`carried`) a rede nao e "vazia conhecida" (pentest de 15/12/2026, D12).
        return saldo.holdings.allSatisfy { $0.amount.isZero } && (saldo.unlisted ?? []).isEmpty && (saldo.carried ?? []).isEmpty
    }

    private func ler(_ wallet: WalletMeta, forcar: Bool, vez: Sessao.Vez) async {
        let segue = { Sessao.shared.aindaNa(vez) }
        let metadata = Sessao.shared.metadata
        let desligadas = metadata.settings.disabledChainIDs
        let agora = Date()
        let conhecidos = trava.withLock { saldos }
        let alvos: [(Chain, [String])] = wallet.accounts.compactMap { conta -> (Chain, [String])? in
            guard let rede = Chain.find(conta.chainID), !desligadas.contains(rede.id) else { return nil }
            if !forcar, Self.redeVaziaConhecida(conhecidos[rede.id]), let lida = conhecidos[rede.id]?.fetchedAt,
               agora.timeIntervalSince(lida) < Self.intervaloRedeVazia {
                return nil
            }
            return (rede, Self.enderecos(conta, rede: rede, uso: wallet.utxoUsage[rede.id]))
        }
        .sorted { (conhecidos[$0.0.id]?.holdings.isEmpty == false ? 1 : 0) > (conhecidos[$1.0.id]?.holdings.isEmpty == false ? 1 : 0) }
        // A hora da leitura so com a leitura inteira: a que parou na troca de carteira nao segura a proxima abertura dela.
        var inteira = false
        defer { if inteira { trava.withLock { ultimaLeitura[wallet.id] = .now } } }
        trava.withLock { saldosLidos = false }

        let custom = metadata.customTokens
        let ids = Set(Chain.all.map(\.coingeckoID) + TokenRegistry.tokens.compactMap(\.coingeckoID))
        let moeda = metadata.settings.currency
        async let cotadas = try? MarketService.shared.datedQuotes(ids: Array(ids), currency: moeda)
        async let referencias = Self.precosDoBitcoin(exceto: moeda)

        var novos: [String: ChainBalance] = [:]
        var falharam: [Chain] = []
        func lerGrupo(_ grupo: [(Chain, [String])]) async {
            await withTaskGroup(of: (Chain, ChainBalance?).self) { tarefas in
                var fila = grupo[...]
                func proxima() {
                    // Outra carteira escolhida: nenhuma rede mais desta vai a rede.
                    guard segue(), let (rede, enderecos) = fila.popFirst() else { return }
                    tarefas.addTask { (rede, try? await BalanceService.shared.balance(chain: rede, addresses: enderecos, custom: custom)) }
                }
                for _ in 0..<Self.leiturasParalelas { proxima() }
                for await (rede, saldo) in tarefas {
                    proxima()
                    // O token da lista que nao foi lido agora fica com o ultimo saldo, so na tela (pentest de 15/12/2026, D12).
                    if let saldo = saldo?.carryingUnread(from: novos[rede.id] ?? conhecidos[rede.id]) {
                        novos[rede.id] = saldo
                        let mesma = trava.withLock { () -> Bool in
                            guard carteiraID == wallet.id else { return false }
                            saldos[rede.id] = saldo
                            return true
                        }
                        if mesma { emitir() }
                    } else {
                        falharam.append(rede)
                    }
                }
            }
        }
        await lerGrupo(alvos)
        // Mais duas tentativas, 2 s e 6 s depois: provedor gratis corta rajada.
        for espera in [2, 6] where !falharam.isEmpty {
            guard segue() else { return }
            try? await Task.sleep(nanoseconds: UInt64(espera) * 1_000_000_000)
            guard segue() else { return }
            let denovo = alvos.filter { alvo in falharam.contains { $0.id == alvo.0.id } }
            falharam = []
            await lerGrupo(denovo)
        }
        // Parou na troca de carteira: o resumo (falhas, lida, hora) nao e gravado pela metade; cada rede lida ja ficou inteira.
        guard segue() else { return }
        // Os saldos desta leitura terminaram: daqui para baixo so precos e reconhecimento, e o Enviar ja pode responder.
        let mesmaCarteira = trava.withLock { () -> Bool in
            guard carteiraID == wallet.id else { return false }
            saldosLidos = true
            return true
        }
        if mesmaCarteira { emitir() }

        var novasCotacoes = await cotadas
        #if DEBUG
        if Self.demoSemFonte { novasCotacoes = nil }
        #endif
        var precos = await referencias
        if let btc = novasCotacoes?["bitcoin"]?.quote.price { precos[moeda] = btc }
        guard segue() else { return }
        let continua = trava.withLock { () -> Bool in
            // A moeda conferida dentro da trava, a mesma do `moedaMudou`: conferida fora, uma troca de moeda no meio deixava a
            // lista numa moeda e o rotulo em outra (decima terceira passada). Dentro dela, a leitura grava antes da conversao
            // ou nao grava.
            let mesmaMoeda = Sessao.shared.metadata.settings.currency == moeda
            precosDoBitcoin.merge(precos) { $1 }
            semRede = novos.isEmpty && novasCotacoes == nil && !alvos.isEmpty
            if !novos.isEmpty { lidas.insert(wallet.id) }
            guard carteiraID == wallet.id else { return false }
            for (id, saldo) in novos { saldos[id] = saldo }
            if let novasCotacoes, !novasCotacoes.isEmpty, mesmaMoeda {
                cotacoes = juntar(novasCotacoes, moeda: moeda)
                moedaDasCotacoes = moeda
            }
            falhas = falharam.filter { !Self.redeVaziaConhecida(saldos[$0.id]) }.sorted { $0.name < $1.name }
            if !novos.isEmpty { atualizado = .now }
            return true
        }
        guard continua else { return }
        inteira = true
        emitir()
        // Os precos por contrato e o reconhecimento levam os contratos que esta carteira tem: so com ela ainda escolhida.
        guard segue() else { return }
        await precificarPorContrato(wallet, moeda: moeda, vez: vez)
        guard segue() else { return }
        await reconhecer(wallet, vez: vez)
        guarda(wallet, moeda: moeda)
    }

    /// Preco por contrato: moedas custom e outros tokens sem suspeita. Nunca pelo simbolo.
    private func precificarPorContrato(_ wallet: WalletMeta, moeda: String, vez: Sessao.Vez? = nil) async {
        let comPrecoPorContrato = Self.precificadosPorContrato(trava.withLock { saldos })
        guard !comPrecoPorContrato.isEmpty else { return }
        // Os ja reconhecidos pelo contrato exato vao num pedido so, pelo id do CoinGecko, e nao
        // um pedido por contrato (auditoria de privacidade, 22/10/2026).
        // So o reconhecimento que ainda vale para o contrato: o que venceu volta ao preco por contrato.
        let identidades = Sessao.shared.metadata.recognizedTokens ?? [:]
        var reconhecidos = Dictionary(comPrecoPorContrato.compactMap { ativo in
            identidades[ativo.id].flatMap { TokenRecognitionRules.isValid($0, for: ativo, now: .now) ? (ativo.id, $0.coingeckoID) : nil }
        }, uniquingKeysWith: { mantido, _ in mantido })
        // Sem reconhecimento pela rede: o id que a lista embarcada confirma pelo contrato, como no iOS. O preco vai pelo id, e o
        // token sem preco na fonte so fica de fora da resposta (relato do dono, 28/11/2026).
        if let lista = Receber.lista() {
            for ativo in comPrecoPorContrato where reconhecidos[ativo.id] == nil {
                if let id = lista.coinID(for: ativo) { reconhecidos[ativo.id] = id }
            }
        }
        guard Sessao.shared.segue(vez) else { return }
        let achados = await MarketService.shared.datedTokenQuotes(comPrecoPorContrato, currency: moeda, knownIDs: reconhecidos)
        guard Sessao.shared.segue(vez) else { return }
        trava.withLock {
            let aindaNaMoeda = Sessao.shared.metadata.settings.currency == moeda && (moedaDasCotacoes ?? moeda) == moeda
            if carteiraID == wallet.id, aindaNaMoeda { cotacoesPorContrato = juntarPorContrato(achados) }
        }
        emitir()
    }

    /// A moeda do app mudou. Os precos na tela viram a moeda nova na hora, pela cotacao do bitcoin nas duas (a mesma conta
    /// do total em outra unidade), os da lista e os por contrato, e so os precos sao buscados de novo, por baixo
    /// (`atualizarCotacoes`): os saldos das redes ficam. Antes a carteira inteira era lida de novo, um token pequeno voltava a
    /// carregar o preco, e o preco por contrato ficava na moeda antiga ate a proxima leitura (pedido do dono, 04/11/2026;
    /// o mesmo do iPhone, 18/10/2026). Sem a cotacao do bitcoin nas duas, os precos saem ate os novos chegarem.
    func moedaMudou(de antiga: String) {
        trava.withLock {
            let nova = Sessao.shared.metadata.settings.currency
            // As ultimas conhecidas sao da moeda antiga: as que a resposta de agora nao trazia viram convertidas como as outras
            // (no prazo do convertido), e a memoria recomeca na moeda nova (15/12/2026).
            let agora = Date()
            for (chave, conhecida) in conhecidas.entries where convertidas[chave] == nil && conhecidas.quote(chave, now: agora) != nil {
                if chave.hasPrefix(Self.prefixoDeContrato) {
                    let id = String(chave.dropFirst(Self.prefixoDeContrato.count))
                    if cotacoesPorContrato[id] == nil { cotacoesPorContrato[id] = conhecida.quote }
                } else if cotacoes[chave] == nil {
                    cotacoes[chave] = conhecida.quote
                }
            }
            // Pentest de 15/12/2026, F4 (como no iOS): a hora em que cada preco foi buscado de verdade fica com o convertido (a
            // conversao nao renova a idade): o ja convertido guarda a de antes, o resto a da ultima conhecida que ainda vale.
            var origens: [String: Date] = [:]
            for (chave, conhecida) in conhecidas.entries where conhecidas.quote(chave, now: agora) != nil { origens[chave] = conhecida.fetchedAt }
            for (chave, hora) in buscadasEm where convertidas[chave] != nil { origens[chave] = hora }
            conhecidas.removeAll()
            let de = moedaDasCotacoes ?? antiga
            if let daAntiga = precosDoBitcoin[de], let daNova = precosDoBitcoin[nova], daAntiga > 0, daNova > 0 {
                let fator = daNova / daAntiga
                cotacoes = cotacoes.mapValues { $0.converted(by: fator) }
                cotacoesPorContrato = cotacoesPorContrato.mapValues { $0.converted(by: fator) }
                // O prazo conta da primeira conversao: trocar de moeda de novo nao renova uma estimativa velha.
                let chaves = Array(cotacoes.keys) + cotacoesPorContrato.keys.map { Self.prefixoDeContrato + $0 }
                convertidas = Dictionary(uniqueKeysWithValues: chaves.map { ($0, convertidas[$0] ?? agora) })
                buscadasEm = origens.filter { convertidas[$0.key] != nil }
            } else {
                cotacoes = [:]
                cotacoesPorContrato = [:]
                convertidas = [:]
                buscadasEm = [:]
            }
            moedaDasCotacoes = cotacoes.isEmpty && cotacoesPorContrato.isEmpty ? nil : nova
        }
        emitir()
        // No fim do prazo, o convertido sai da tela mesmo sem resposta das fontes (o `montar` tira o vencido).
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.prazoDasConvertidas + 1))
            self?.emitir()
        }
    }

    /// So os precos, na moeda de agora, para os saldos que ja estao na tela (o `refreshQuotes` do iPhone).
    func atualizarCotacoes() async {
        let metadata = Sessao.shared.metadata
        guard let wallet = metadata.selectedWallet, let vez = Sessao.shared.vez, vez.carteira == wallet.id else { return }
        let moeda = metadata.settings.currency
        let ids = Set(Chain.all.map(\.coingeckoID) + TokenRegistry.tokens.compactMap(\.coingeckoID))
        async let cotadas = try? MarketService.shared.datedQuotes(ids: Array(ids), currency: moeda)
        async let referencias = Self.precosDoBitcoin(exceto: moeda)
        var novas = await cotadas
        #if DEBUG
        if Self.demoSemFonte { novas = nil }
        #endif
        var precos = await referencias
        if let btc = novas?["bitcoin"]?.quote.price { precos[moeda] = btc }
        let segue = trava.withLock { () -> Bool in
            precosDoBitcoin.merge(precos) { $1 }
            guard carteiraID == wallet.id, Sessao.shared.metadata.settings.currency == moeda else { return false }
            if let novas, !novas.isEmpty {
                cotacoes = juntar(novas, moeda: moeda)
                moedaDasCotacoes = moeda
            }
            return true
        }
        guard segue else { return }
        emitir()
        await precificarPorContrato(wallet, moeda: moeda, vez: vez)
        guard Sessao.shared.aindaNa(vez) else { return }
        guarda(wallet, moeda: moeda)
    }

    /// Guarda o que foi lido nos metadados, para a proxima abertura mostrar na hora.
    /// So a carteira que ainda e a da tela e ainda existe: trocar de carteira no meio gravava os saldos da outra no cache
    /// desta, e remover a carteira com a leitura em voo trazia o rastro dela de volta. Os precos, so na moeda em que estao
    /// (decima terceira passada da auditoria de 03/11/2026).
    private func guarda(_ wallet: WalletMeta, moeda: String) {
        // O cache vem das conhecidas, com a hora de cada uma: a que a resposta de agora nao trouxe vai junto, e reabrir o app no
        // meio da pausa do CoinGecko nao perde o preco (15/12/2026). A que nao tem hora nao vai para o disco.
        let lido = trava.withLock { () -> ([String: ChainBalance], [String: DatedQuote], Date?, String?)? in
            guard carteiraID == wallet.id else { return nil }
            return (saldos, conhecidas.entries.filter { convertidas[$0.key] == nil }, atualizado, moedaDasCotacoes)
        }
        guard let (copia, guardadas, quando, moedaDelas) = lido else { return }
        try? Sessao.shared.alterar { metadata in
            guard metadata.wallets.contains(where: { $0.id == wallet.id }) else { return }
            metadata.balanceCache[wallet.id] = copia
            if metadata.settings.currency == moeda, (moedaDelas ?? moeda) == moeda {
                metadata.quoteCache = guardadas.mapValues(\.quote)
                metadata.quoteDates = guardadas.mapValues(\.fetchedAt)
            }
            metadata.cachedAt = quando
            // Os mapas por ativo so com o que alguma carteira tem: a removida fora da tela nao volta por esta gravacao
            // (revisao da decima terceira passada).
            Self.podarPorAtivo(&metadata, mantendo: Set(copia.values.flatMap {
                $0.holdings.map(\.asset.id) + ($0.carried ?? []).map(\.asset.id) + ($0.unlisted ?? []).map(\.asset.id)
            }))
        }
        let cache = Sessao.shared.metadata.quoteCache
        // O convertido nao esta no cache e fica, no prazo dele (sai na troca de carteira, que zera `convertidas`).
        trava.withLock {
            cotacoesPorContrato = cotacoesPorContrato.filter { cache[Self.prefixoDeContrato + $0.key] != nil || convertidas[Self.prefixoDeContrato + $0.key] != nil }
            conhecidas.keep { !$0.hasPrefix(Self.prefixoDeContrato) || cache[$0] != nil }
        }
    }

    /// Pergunta ao CoinGecko pelos tokens fora da lista, sem suspeita, ainda sem resposta de menos
    /// de 7 dias: no maximo 8 por leitura, um a cada 1,5 s.
    /// `vez`: outra carteira escolhida no meio, nenhum contrato mais desta vai ao CoinGecko, e nada desta rodada e gravado.
    private func reconhecer(_ wallet: WalletMeta, vez: Sessao.Vez) async {
        let agora = Date.now
        let metadata = Sessao.shared.metadata
        var conhecidos = metadata.recognizedTokens ?? [:]
        var sem = metadata.unrecognizedChecks ?? [:]
        let custom = Set(metadata.customTokens.map(\.id))
        let ativos = trava.withLock { Chain.all.compactMap { saldos[$0.id]?.unlisted }.flatMap { $0 } }
            .filter { !$0.isSuspicious && !custom.contains($0.asset.id) }.map(\.asset)
        let pendentes = ativos.filter { ativo in
            if let identidade = conhecidos[ativo.id] { return !TokenRecognitionRules.isValid(identidade, for: ativo, now: agora) }
            if let conferido = sem[ativo.id] { return agora.timeIntervalSince(conferido) >= TokenRecognitionRules.lifetime }
            return true
        }
        guard !pendentes.isEmpty else { return }
        var mudou = false
        var conferidos: Set<String> = []
        for (indice, ativo) in pendentes.prefix(8).enumerated() {
            if indice > 0 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            guard Sessao.shared.aindaNa(vez) else { return }
            do {
                if let identidade = try await MarketService.shared.tokenIdentity(ativo, now: agora) {
                    conhecidos[ativo.id] = identidade
                    sem[ativo.id] = nil
                } else {
                    conhecidos[ativo.id] = nil
                    sem[ativo.id] = agora
                }
                conferidos.insert(ativo.id)
                mudou = true
            } catch {
                continue
            }
        }
        // A mesma guarda do cache de saldo: so a carteira que ainda e a da tela e ainda existe. Depois de remover ou de
        // apagar tudo, a lista de tokens dela nao volta (revisao da decima terceira passada).
        guard mudou, Sessao.shared.aindaNa(vez), trava.withLock({ carteiraID == wallet.id }) else { return }
        try? Sessao.shared.alterar { metadata in
            guard metadata.wallets.contains(where: { $0.id == wallet.id }) else { return }
            // So o que esta rodada conferiu, por cima do que esta no disco: a foto do comeco desfazia a poda feita no meio.
            var guardados = metadata.recognizedTokens ?? [:]
            var semResposta = metadata.unrecognizedChecks ?? [:]
            for id in conferidos {
                guardados[id] = conhecidos[id]
                semResposta[id] = sem[id]
            }
            metadata.recognizedTokens = guardados
            metadata.unrecognizedChecks = semResposta
        }
        emitir()
    }

    static func precificadosPorContrato(_ saldos: [String: ChainBalance]) -> [Asset] {
        var custom: [Asset] = []
        var oficiais: [Asset] = []
        var outros: [Asset] = []
        for rede in Chain.all {
            guard let saldo = saldos[rede.id] else { continue }
            custom += saldo.holdings.filter { $0.asset.isCustom && !$0.amount.isZero }.map(\.asset)
            for item in saldo.unlisted ?? [] where item.canBePriced {
                if TokenSafety.officialOutsideList.contains(item.asset.id) { oficiais.append(item.asset) } else { outros.append(item.asset) }
            }
        }
        return custom + oficiais + outros
    }

    private static func precosDoBitcoin(exceto base: String) async -> [String: Double] {
        var saida: [String: Double] = [:]
        for moeda in ["brl", "usd", "eur"] where moeda != base {
            if let preco = try? await MarketService.shared.quotes(ids: ["bitcoin"], currency: moeda)["bitcoin"]?.price {
                saida[moeda] = preco
            }
        }
        return saida
    }

    /// Enderecos a consultar: um por rede, e nas UTXO os de recebimento e troco ja usados mais o
    /// proximo, derivados da xpub (a seed nao e tocada).
    static func enderecos(_ conta: DerivedAccount, rede: Chain, uso: UTXOUsage?) -> [String] {
        guard rede.family == .utxo, let xpub = conta.accountXPub else { return [conta.address] }
        let uso = uso ?? UTXOUsage()
        var saida: [String] = []
        for (ramo, usados) in [(UInt32(0), uso.receiveUsed), (UInt32(1), uso.changeUsed)] {
            for indice in 0...UInt32(max(0, usados)) {
                if let chave = try? xpub.derive([ramo, indice]), let endereco = try? Address.from(publicKey: chave.publicKey, chain: rede) {
                    saida.append(endereco)
                }
            }
        }
        return saida.isEmpty ? [conta.address] : saida
    }

    // MARK: O que o envio consulta

    /// O saldo lido da rede, da carteira `id` (o `Portfolio.balance` do iOS).
    func saldo(_ rede: Chain, carteira id: UUID) -> ChainBalance? {
        trava.withLock { carteiraID == id ? saldos[rede.id] : nil }
    }

    /// Um token fora da lista da carteira em uso, como a rede leu (suspeito ou nao): a pagina dele.
    func foraDaLista(_ id: String) -> UnlistedHolding? {
        trava.withLock {
            for rede in Chain.all {
                if let achado = saldos[rede.id]?.unlisted?.first(where: { $0.asset.id == id }) { return achado }
            }
            return nil
        }
    }

    /// As posicoes com saldo da carteira `id`, em todas as redes, menos as moedas custom que o
    /// dono tirou da lista.
    func posicoes(carteira id: UUID) -> [Holding] {
        let custom = Set(Sessao.shared.metadata.customTokens.map(\.id))
        return trava.withLock {
            guard carteiraID == id else { return [] }
            return Chain.all.compactMap { saldos[$0.id] }.flatMap(\.holdings)
                .filter { !$0.amount.isZero && (!$0.asset.isCustom || custom.contains($0.asset.id)) }
        }
    }

    /// A variacao de 24 h do preco, em %: a folga da tolerancia automatica da troca. Decide, entao so da cotacao firme
    /// (`cotacaoFirme`, pentest de 15/12/2026, D6): a de horas atras e de outro dia, e sem ela a tolerancia segue sem a
    /// volatilidade, como sem preco.
    func variacao(_ ativo: Asset) -> Double? {
        cotacaoFirme(ativo)?.change24h
    }

    /// A cotacao que pode DECIDIR algo, ou nil (o `Portfolio.firmQuote` do iOS, pentest de 15/12/2026, D6): so a resposta
    /// de verdade de uma fonte, na moeda de agora, com no maximo `idadeMaxima` (ate `LastKnownQuotes.staleAfter`). O
    /// convertido na troca de moeda, o cache da abertura mais velho que isso e a ultima conhecida que a resposta de agora
    /// nao trouxe ficam de fora: para quem decide, "sem preco", que ja pede o aceite ou desliga a conferencia dizendo isso.
    /// A tela continua com `preco` (a ultima conhecida, com a marca de desatualizada na linha).
    func cotacaoFirme(_ ativo: Asset, idadeMaxima: TimeInterval = LastKnownQuotes.staleAfter, agora: Date = Date()) -> Quote? {
        let chave = ativo.coingeckoID ?? Self.prefixoDeContrato + ativo.id
        return trava.withLock {
            guard convertidas[chave] == nil else { return nil }
            return conhecidas.firm(chave, now: agora, maxAge: idadeMaxima)?.quote
        }
    }

    /// O preco firme (`cotacaoFirme`): o "abaixo do mercado" da ordem limite e a conferencia de antes de recriar uma ordem.
    func precoFirme(_ ativo: Asset) -> Double? {
        cotacaoFirme(ativo)?.price
    }

    func preco(_ ativo: Asset) -> Double? {
        trava.withLock {
            // O convertido vencido nao vale, mesmo com as fontes fora (o `juntar` so roda quando uma resposta chega).
            let chave = ativo.coingeckoID ?? Self.prefixoDeContrato + ativo.id
            if convertidas[chave] != nil, !noPrazo(chave, Date()) { return nil }
            if let id = ativo.coingeckoID { return cotacoes[id]?.price }
            return cotacoesPorContrato[ativo.id]?.price
        }
    }

    // MARK: O retrato

    func retratoAtual() -> Retrato {
        let metadata = Sessao.shared.metadata
        return retrato(metadata.selectedWallet, metadata)
    }

    private func retrato(_ wallet: WalletMeta?, _ metadata: Metadata) -> Retrato {
        trava.withLock {
            guard let wallet, carteiraID == wallet.id else {
                return Retrato(carteira: nil, linhas: [], todasAsLinhas: [], outros: [], todosOsOutros: [], suspeitos: [], total: 0, variacao24h: 0, variacao24hPct: 0,
                               carregando: carregando, lendoSaldos: carregando && !saldosLidos, falhas: [], atualizado: nil, semRede: semRede, tokensDesconhecidos: 0,
                               moeda: metadata.settings.currency, bitcoin: precosDoBitcoin)
            }
            return montar(wallet, metadata)
        }
    }

    /// A mesma conta do `Portfolio.recompute` do iOS. Chamar com a trava.
    private func montar(_ wallet: WalletMeta, _ metadata: Metadata) -> Retrato {
        #if DEBUG
        aplicarDemo()
        #endif
        purgarConvertidasVencidas()
        var agrupados: [String: [Holding]] = [:]
        var ordem: [String] = []
        var desconhecidos = 0
        var foraDaLista: [UnlistedHolding] = []
        let custom = Set(metadata.customTokens.map(\.id))
        // Os que ESTA carteira usou numa troca (por carteira desde 08/12/2026).
        let trocados = metadata.trocados(carteira: wallet.id)
        let reconhecidos = metadata.recognizedTokens ?? [:]
        var naoLidos = Set<String>()
        var naoLidosDesde: [String: Date] = [:]
        var redesNaoLidas: [Chain] = []
        for rede in Chain.all {
            guard let saldo = saldos[rede.id] else { continue }
            // L1: o levado sem leitura de verdade ha mais de 6 horas sai do total, com a hora da ultima leitura.
            for id in saldo.carriedOutsideTotal(now: Date()) { naoLidosDesde[id] = saldo.carriedReadTime(id) }
            if let lista = saldo.unlisted { foraDaLista += lista } else { desconhecidos += saldo.unknownTokenCount }
            // O token da lista nao lido agora entra na linha com o ultimo saldo, apagado, e a rede vai para o aviso (pentest
            // de 15/12/2026, D12). So a tela: o envio, a troca e a ponte leem `holdings`, onde ele nao esta.
            if let levados = saldo.carried, !levados.isEmpty {
                naoLidos.formUnion(levados.map(\.asset.id))
                if !falhas.contains(where: { $0.id == rede.id }) { redesNaoLidas.append(rede) }
            }
            for item in saldo.holdings + (saldo.carried ?? []) where !item.amount.isZero {
                if item.asset.isCustom, !custom.contains(item.asset.id) { continue }
                let chave = item.asset.coingeckoID ?? item.asset.id
                if agrupados[chave] == nil { ordem.append(chave) }
                agrupados[chave, default: []].append(item)
            }
        }
        // A cotacao de cada linha: a resposta de agora ou, sem ela, a ultima conhecida com a hora (`mostrada`, 15/12/2026). A
        // marca de desatualizado so vem depois da leitura: na abertura, o cache fica na tela sem ela, como antes.
        let agora = Date()
        let marcar = !carregando
        let conferidas = ordem.compactMap { chave -> Linha? in
            guard let itens = agrupados[chave], let primeiro = itens.first?.asset else { return nil }
            let exibida = mostrada(primeiro.coingeckoID ?? Self.prefixoDeContrato + primeiro.id,
                                   atual: primeiro.coingeckoID.map { cotacoes[$0] } ?? cotacoesPorContrato[primeiro.id], agora: agora)
            var feita = linha(id: chave, simbolo: primeiro.symbol, nome: primeiro.name, coingecko: primeiro.coingeckoID,
                              estavel: primeiro.isStablecoin, itens: itens, cotacao: exibida?.cotacao, reconhecido: false, naoLidos: naoLidos)
            if marcar { feita.desde = exibida?.desde }
            // L1: as posicoes sem leitura ha mais de 6 horas ficam fora do total (o resto da linha conta).
            let velhas = itens.filter { naoLidosDesde[$0.asset.id] != nil }
            if !velhas.isEmpty {
                feita.posicoes = feita.posicoes.map { posicao in
                    var posicao = posicao
                    posicao.naoLidaDesde = naoLidosDesde[posicao.ativo].map { $0.timeIntervalSince1970 * 1000 }
                    return posicao
                }
                if let preco = exibida?.cotacao.price {
                    let fora = velhas.reduce(0.0) { $0 + Self.decimal($1.amount, casas: $1.asset.decimals) * preco }
                    feita.valorFora = fora
                    feita.posicoesFora = velhas.filter { !$0.amount.isZero }.count
                    feita.valorNoTotal = max(0, (feita.valor ?? 0) - fora)
                }
                feita.foraDoTotal = velhas.count == itens.count
            }
            if let id = primeiro.coingeckoID {
                // As outras redes da lista conferida com a mesma moeda, onde a carteira tem conta e a rede esta ligada.
                let desligadas = metadata.settings.disabledChainIDs
                let daLista = Chain.all.filter { $0.coingeckoID == id }.map(Asset.native) + TokenRegistry.tokens.filter { $0.coingeckoID == id }
                let outras = daLista.filter { ativo in
                    guard let rede = ativo.chain, !itens.contains(where: { $0.asset.id == ativo.id }) else { return false }
                    return wallet.account(rede) != nil && !desligadas.contains(rede.id)
                }
                var vistos = Set<String>()
                feita.receber = feita.posicoes + outras.filter { vistos.insert($0.id).inserted }.map { ativo in
                    Posicao(rede: ativo.chainID, redeNome: ativo.chain?.name ?? ativo.chainID, ativo: ativo.id, quantidade: "0", disponivel: "0",
                            casas: ativo.decimals, contrato: Self.contrato(ativo))
                }
            }
            return feita
        }
        // Sem valor: suspeito, ou com as casas decimais que a rede nao confirmou (`canBePriced`).
        let tokens = foraDaLista.map { item -> (UnlistedHolding, Quote?, Date?) in
            let exibida = item.canBePriced
                ? mostrada(Self.prefixoDeContrato + item.asset.id, atual: cotacoesPorContrato[item.asset.id], agora: agora) : nil
            return (item, exibida?.cotacao, marcar ? exibida?.desde : nil)
        }
        var grupos: [String: (TokenIdentity, [(UnlistedHolding, Quote?, Date?)])] = [:]
        var ordemReconhecidos: [String] = []
        var simples: [(UnlistedHolding, Quote?, Date?)] = []
        for token in tokens where !token.0.isSuspicious && !custom.contains(token.0.asset.id) {
            if let identidade = reconhecidos[token.0.asset.id], TokenRecognitionRules.isValid(identidade, for: token.0.asset, now: identidade.checkedAt) {
                let chave = "rec:" + identidade.coingeckoID
                if grupos[chave] == nil {
                    ordemReconhecidos.append(chave)
                    grupos[chave] = (identidade, [])
                }
                grupos[chave]?.1.append(token)
            } else {
                simples.append(token)
            }
        }
        let reconhecidas = ordemReconhecidos.compactMap { chave -> Linha? in
            guard let (identidade, itens) = grupos[chave] else { return nil }
            let primeiraCotada = itens.first { $0.1 != nil }
            let cotada = primeiraCotada?.1
            let lista = Receber.lista()
            let confirmada = lista.map { lista in
                !itens.isEmpty && itens.allSatisfy { TokenLogoPolicy.logoID(for: $0.0.asset, catalog: lista) == identidade.coingeckoID }
            } ?? false
            var reconhecida = linha(id: chave, simbolo: identidade.symbol, nome: identidade.name, coingecko: nil, grafico: identidade.coingeckoID,
                                    logo: confirmada ? identidade.coingeckoID : nil, estavel: false,
                                    itens: itens.map { Holding(asset: $0.0.asset, amount: $0.0.amount) }, cotacao: cotada, reconhecido: true)
            // Reconhecido pelo contrato continua sendo um token que chegou: so entra no total o que o dono ja trocou.
            // Por posicao (`WalletTotal.split`): a rede que conta entra, e a linha so e estimativa inteira quando nenhuma conta.
            let preco = cotada?.price ?? 0
            let partes = WalletTotal.split(itens.map { ($0.0.asset, Self.decimal($0.0.amount, casas: $0.0.asset.decimals) * preco) }, traded: trocados)
            reconhecida.foraDoTotal = partes.allOutside
            reconhecida.desde = primeiraCotada?.2
            if cotada != nil {
                reconhecida.valorNoTotal = partes.counted
                reconhecida.valorFora = partes.outside
                reconhecida.posicoesFora = partes.outsidePositions
            }
            return reconhecida
        }
        let todas = (conferidas + reconhecidas).sorted { ($0.valor ?? 0) > ($1.valor ?? 0) }
        let linhas = todas.filter { !wallet.hiddenAssetIDs.contains($0.id) }
        let todosOsOutros = simples.map { item -> Outro in
            var feito = outro(item.0, item.1, noTotal: WalletTotal.counts(item.0.asset, traded: trocados))
            feito.desde = item.2
            return feito
        }
            .sorted { (($0.valor ?? 0), $1.simbolo.lowercased()) > (($1.valor ?? 0), $0.simbolo.lowercased()) }
        let outros = todosOsOutros.filter { !wallet.hiddenAssetIDs.contains($0.id) }
        let suspeitos = tokens.filter { $0.0.isSuspicious }.map { outro($0.0, nil) }

        // O total so soma o que tem preco e o dono pos na carteira: a lista conferida, as moedas custom e os tokens que ele ja
        // trocou pelo app. O que so chegou fica fora da soma e da variacao, com o valor na linha como estimativa (C1, como no iOS).
        let linhasDoTotal = linhas.filter { !$0.foraDoTotal }
        let outrosDoTotal = outros.filter { !$0.foraDoTotal }
        let precificados = linhasDoTotal.compactMap { $0.valorNoTotal ?? $0.valor } + outrosDoTotal.compactMap(\.valor)
        let total = precificados.reduce(0, +)
        // A variacao de 24 h do total e a soma das que as linhas mostram, a do ultimo preco conhecido inclusive (decisao do dono,
        // 16/12/2026, como no iOS).
        let movimentos = linhasDoTotal.map { ($0.valorNoTotal ?? $0.valor, $0.variacao24h) }
            + outrosDoTotal.map { ($0.valor, $0.variacao24h) }
        // O que tem valor e ficou de fora: a Carteira diz quanto e em quantos tokens, sob o total (08/12/2026, como no iOS).
        let outrosDeFora = outros.filter { $0.foraDoTotal && ($0.valor ?? 0) > 0 }
        let valorDeFora = linhas.reduce(0.0) { $0 + $1.valorFora } + outrosDeFora.reduce(0.0) { $0 + ($1.valor ?? 0) }
        let tokensDeFora = linhas.reduce(0) { $0 + ($1.valorFora > 0 ? $1.posicoesFora : 0) } + outrosDeFora.count
        let variacao = movimentos.reduce(0.0) { soma, item in
            guard let valor = item.0, let mudanca = item.1 else { return soma }
            return soma + valor - valor / (1 + mudanca / 100)
        }
        let antes = total - variacao
        return Retrato(
            carteira: wallet.id.uuidString, linhas: linhas, todasAsLinhas: todas, outros: outros, todosOsOutros: todosOsOutros, suspeitos: suspeitos, total: total,
            variacao24h: variacao, variacao24hPct: antes > 0 ? variacao / antes * 100 : 0, carregando: carregando,
            lendoSaldos: carregando && !saldosLidos, falhas: (falhas + redesNaoLidas.sorted { $0.name < $1.name }).map(\.name), atualizado: atualizado, semRede: semRede, tokensDesconhecidos: desconhecidos,
            moeda: moedaDasCotacoes ?? metadata.settings.currency, bitcoin: precosDoBitcoin,
            valorForaDoTotal: valorDeFora, tokensForaDoTotal: tokensDeFora
        )
    }

    private func linha(id: String, simbolo: String, nome: String, coingecko: String?, grafico: String? = nil, logo: String? = nil, estavel: Bool,
                       itens: [Holding], cotacao: Quote?, reconhecido: Bool, naoLidos: Set<String> = []) -> Linha {
        let casas = itens.map(\.asset.decimals).max() ?? 0
        let total = itens.reduce(BigUInt()) { $0 + $1.amount * BigUInt.power(of: 10, casas - $1.asset.decimals) }
        let valor = cotacao.map { cotacao in itens.reduce(0.0) { $0 + Self.decimal($1.amount, casas: $1.asset.decimals) * cotacao.price } }
        let primeiro = itens.first?.asset
        return Linha(
            id: id, simbolo: simbolo, nome: nome, coingecko: coingecko, grafico: grafico ?? coingecko, logo: logo ?? coingecko, estavel: estavel,
            posicoes: itens.map { item in
                // Nao lida agora: nada disponivel (pentest de 15/12/2026, D12).
                let naoLida = naoLidos.contains(item.asset.id)
                let disponivel = naoLida ? BigUInt() : item.asset.chain.flatMap { saldos[$0.id] }.map { $0.available(item) } ?? item.amount
                return Posicao(rede: item.asset.chainID, redeNome: item.asset.chain?.name ?? item.asset.chainID, ativo: item.asset.id,
                               quantidade: item.amount.decimalString, disponivel: disponivel.decimalString, casas: item.asset.decimals,
                               contrato: Self.contrato(item.asset), naoLida: naoLida)
            },
            preco: cotacao?.price, variacao24h: cotacao?.change24h, valor: valor, casas: casas, total: total.decimalString,
            reconhecido: reconhecido, custom: primeiro?.isCustom ?? false, conferido: itens.allSatisfy { $0.asset.isVerified },
            imita: primeiro?.isCustom == true && itens.contains { TokenSafety.imitates($0.asset) },
            naoLida: !itens.isEmpty && itens.allSatisfy { naoLidos.contains($0.asset.id) }
        )
    }

    private func outro(_ item: UnlistedHolding, _ cotacao: Quote?, noTotal: Bool = false) -> Outro {
        Outro(
            id: item.asset.id, simbolo: item.asset.symbol, nome: item.asset.name + (TokenSafety.bridgeName(item.asset).map { " · " + $0 } ?? ""),
            rede: item.asset.chainID,
            quantidade: item.amount.decimalString, casas: item.asset.decimals, preco: cotacao?.price, variacao24h: cotacao?.change24h,
            valor: cotacao.map { Self.decimal(item.amount, casas: item.asset.decimals) * $0.price }, suspeito: item.isSuspicious,
            logo: item.logo?.absoluteString,
            idDoCatalogo: item.isSuspicious ? nil : Receber.lista()?.coinID(for: item.asset),
            logoConfirmada: TokenLogoPolicy.logoID(for: item.asset, catalog: Receber.lista(), suspicious: item.isSuspicious),
            foraDoTotal: !noTotal, ponte: TokenSafety.bridgeName(item.asset)
        )
    }

    /// A logo de fora de um token desta carteira que a lista embarcada confirma pelo contrato (`TokenLogoPolicy`, conferida de
    /// novo aqui, e nunca pelo que o Kotlin diz): a imagem do CoinGecko daquela moeda (a Trust Wallet na reserva), so dos hosts
    /// da lista, ate 160 KB, ja remontada pelo `StrictImage` (PNG ou JPEG, ate 2048 px, sem metadados, nada depois do fim). O
    /// Kotlin confere de novo, decodifica reduzida e regrava so com os pixels. So na memoria. Falha ou recusa: nil, e as letras.
    func logoDeFora(ativo id: String) async -> Data? {
        let item = trava.withLock { saldos.values.flatMap { $0.unlisted ?? [] }.first { $0.asset.id == id } }
        guard let item, TokenLogoPolicy.logoID(for: item.asset, catalog: Receber.lista(), suspicious: item.isSuspicious) != nil,
              let url = await TokenLogoResolver.shared.logo(for: item.asset) else { return nil }
        return await ImageLoader.shared.data(for: url)
    }

    static func contrato(_ ativo: Asset) -> String? {
        switch ativo.kind {
        case .native: return nil
        case .token(let contrato): return contrato
        case .issued(let codigo, let emissor): return "\(codigo):\(emissor)"
        }
    }

    static func decimal(_ quantidade: BigUInt, casas: Int) -> Double {
        Double(quantidade.decimalString).map { $0 / pow(10, Double(casas)) } ?? 0
    }

    /// O retrato de novo, sem ler a rede: depois de esconder um ativo ou mudar as moedas custom.
    func reemitir() { emitir() }

    private func emitir() {
        guard let json = try? Nucleo.json(retratoAtual()) else { return }
        Eventos.emitir("saldos", json)
    }
}
