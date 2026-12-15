import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import Foundation

/// O que a carteira recebe e em que endereco: a mesma conta do Receber do iOS (ReceiveSheet e
/// ReceiveCoin), sem a interface.
enum Receber {
    /// Um ativo que a carteira recebe numa rede.
    struct Ativo: Encodable {
        let id: String
        let rede: String
        let redeNome: String
        let redeCoingecko: String
        let familia: String
        let simbolo: String
        let nome: String
        let coingecko: String?
        let nativo: Bool
        /// O contrato (ou o emissor, na XRP Ledger e na Stellar) que quem envia tem de usar.
        let contrato: String?
        let usaEmissor: Bool
        let emitido: Bool
        /// O padrao do token na rede ("ERC-20", "TRC-20"), para achar a opcao certa na corretora.
        let padrao: String
        let custom: Bool
        /// A moeda que esta forma representa (o BTC no WBTC), e a rede nativa dela.
        let formaDe: String?
        let formaDeRedeNome: String?
        let formaDeSimbolo: String?

        init(_ asset: Asset) {
            let chain = asset.chain
            id = asset.id
            rede = asset.chainID
            redeNome = chain?.name ?? asset.chainID
            redeCoingecko = chain?.coingeckoID ?? ""
            familia = chain?.family.rawValue ?? ""
            simbolo = asset.symbol
            nome = asset.kind == .native ? (chain?.nativeName ?? asset.name) : asset.name
            coingecko = asset.coingeckoID
            nativo = asset.kind == .native
            contrato = CustomToken.reference(asset.kind)
            usaEmissor = chain.map(CustomToken.usesIssuer) ?? false
            if case .issued = asset.kind { emitido = true } else { emitido = false }
            padrao = chain.map(Receber.padrao) ?? ""
            custom = asset.isCustom
            let base = asset.coingeckoID.flatMap { Receber.formas[$0] }
            formaDe = base
            let casa = base.flatMap { id in Chain.all.first { $0.coingeckoID == id } }
            formaDeRedeNome = casa?.name
            formaDeSimbolo = casa?.nativeSymbol
        }
    }

    /// Uma moeda na lista de receber, com as redes em que a carteira recebe essa moeda.
    struct Moeda: Encodable {
        let id: String
        let simbolo: String
        let nome: String
        let coingecko: String?
        let custom: Bool
        let ativos: [Ativo]
        /// As versoes embrulhadas (WBTC e cbBTC no BTC): mais uma rede, cada uma com o seu token.
        let outrasFormas: [Ativo]
        let naCarteira: Bool
    }

    struct Endereco: Encodable {
        let endereco: String
        /// XRP Ledger, Stellar, Tron, Polkadot e NEAR: a conta so existe depois do primeiro recebimento.
        let existe: Bool
        /// Token emitido (XRP Ledger, Stellar): a conta ja tem a linha de confianca com o emissor.
        let temLinha: Bool
        let observacao: Bool
        let tronOutraChave: Bool
        /// Outra chave, conta ou contrato no controle desta conta nesta rede: o aviso, no lugar do endereco, que nao sai do
        /// nucleo (auditoria 8, 14/11/2026), como no iOS.
        let outroControle: String?
        /// A rede desta conta ainda nao foi lida para outra chave no controle: o endereco nao sai do nucleo ate a conferencia
        /// (pedido do dono, 15/11/2026, a forma mais segura), como no iOS.
        let naoLida: Bool
        /// A rede desligada nos Ajustes: a conferencia nunca chega, e a tela pede para ligar (15/11/2026), como no iOS.
        let desligada: Bool
        /// XRP Ledger nao lido porque a leitura foi recusada pelo relogio (`XRPLReader.shared.clockDoubted`): o motivo, ao lado do
        /// aviso da conta nao conferida, como no iOS (lote 2, F2).
        let avisoRelogio: String?
        /// A outra carteira deste aparelho com o mesmo endereco, onde a marca foi vista (`marcadaEmOutra`), como no iOS.
        let outraCarteira: String?
        /// O botao "Remover contrato desta conta" no aviso de delegacao: a carteira dona da marca e a rede em que ela foi vista
        /// (pedido do dono, 08/12/2026), como no iOS. nil sem o botao.
        var removerContrato: ContratosInstalados.Alvo? = nil
    }

    /// Tokens que representam outra moeda, pelo id de preco: aparecem tambem dentro dela no
    /// Receber. So agrupamento de tela.
    static let formas: [String: String] = [
        "wrapped-bitcoin": "bitcoin", "binance-bitcoin": "bitcoin", "coinbase-wrapped-btc": "bitcoin",
        "weth": "ethereum",
        "binance-peg-xrp": "ripple", "binance-peg-dogecoin": "dogecoin", "binance-peg-cardano": "cardano",
        "binance-peg-polkadot": "polkadot", "binance-peg-litecoin": "litecoin", "binance-peg-avalanche": "avalanche-2",
        "binance-peg-near-protocol": "near", "binance-peg-sol": "solana", "sol-wormhole": "solana",
    ]

    static func padrao(_ chain: Chain) -> String {
        switch chain.family {
        case .evm: return chain.id == "bnb" ? "BEP-20" : "ERC-20"
        case .tron: return "TRC-20"
        case .solana: return "SPL"
        case .ton: return Textos.t("Jetton")
        case .stellar, .xrpl: return Textos.t("Ativo emitido")
        case .utxo, .sui, .cardano, .polkadot, .near, .aptos: return ""
        }
    }

    /// Tudo o que a carteira recebe: nativas e tokens da lista nas redes com conta, e as moedas
    /// custom (cada uma na sua linha, nunca junto de um ativo da lista).
    static func recebiveis(_ metadata: Metadata) -> [Asset] {
        let contas = Set(metadata.selectedWallet?.accounts.map(\.chainID) ?? [])
        let custom = metadata.customTokens.filter { contas.contains($0.chainID) }
        return Chain.all.filter { contas.contains($0.id) }.flatMap { TokenRegistry.assets(on: $0) } + custom
    }

    /// Agrupa pelo id de preco: primeiro as moedas nativas, na ordem das redes; depois os tokens,
    /// na ordem da lista curada.
    static func agrupar(_ ativos: [Asset]) -> [(chave: String, ativos: [Asset])] {
        var ordem: [String] = []
        var porChave: [String: [Asset]] = [:]
        for ativo in ativos {
            let chave = ativo.coingeckoID ?? (ativo.isCustom ? ativo.id : "\(ativo.symbol):\(ativo.chainID)")
            if porChave[chave] == nil { ordem.append(chave) }
            porChave[chave, default: []].append(ativo)
        }
        var posicao: [String: Int] = [:]
        for (indice, token) in TokenRegistry.tokens.enumerated() where posicao[token.coingeckoID ?? token.id] == nil {
            posicao[token.coingeckoID ?? token.id] = indice
        }
        let grupos = ordem.compactMap { chave in porChave[chave].map { (chave, $0) } }
        let nativas = grupos.filter { $0.1.contains { $0.kind == .native } }
        let tokens = grupos.filter { !$0.1.contains { $0.kind == .native } }
        let todas = nativas + tokens.sorted { (posicao[$0.0] ?? .max, $0.0) < (posicao[$1.0] ?? .max, $1.0) }
        let fixas = todas.filter { primeiras.contains($0.0) }.sorted { primeiras.firstIndex(of: $0.0)! < primeiras.firstIndex(of: $1.0)! }
        return fixas + todas.filter { !primeiras.contains($0.0) }
    }

    /// As primeiras da lista, nesta ordem, e depois as outras como antes (pedido do dono,
    /// 30/10/2026): BTC, XRP, ETH, USDT, USDC, XLM, BNB e TRX. A mesma do iOS.
    static let primeiras = ["bitcoin", "ripple", "ethereum", "tether", "usd-coin", "stellar", "binancecoin", "tron"]

    static func moedas() -> [Moeda] {
        let metadata = Sessao.shared.metadata
        let recebiveis = recebiveis(metadata)
        let saldos = metadata.selectedWallet.flatMap { metadata.balanceCache[$0.id] } ?? [:]
        let comSaldo = Set(saldos.values.flatMap(\.holdings).filter { !$0.amount.isZero }.map(\.asset.id))
        return agrupar(recebiveis).map { grupo in
            let primeiro = grupo.ativos[0]
            let nativo = grupo.ativos.first { $0.kind == .native }
            let outras: [Asset]
            if let id = primeiro.coingeckoID, nativo != nil {
                outras = recebiveis.filter { ativo in ativo.coingeckoID.flatMap { formas[$0] } == id }
            } else {
                outras = []
            }
            return Moeda(
                id: grupo.chave, simbolo: primeiro.symbol, nome: nativo.map { $0.chain?.nativeName ?? $0.name } ?? primeiro.name,
                coingecko: primeiro.coingeckoID, custom: primeiro.isCustom, ativos: grupo.ativos.map(Ativo.init),
                outrasFormas: outras.map(Ativo.init), naCarteira: grupo.ativos.contains { comSaldo.contains($0.id) }
            )
        }
    }

    /// `rede`: a moeda achada na busca, fora da lista; o endereco e o da conta nessa rede. `esperou`: a tela ja esperou a
    /// conferencia da abertura (ate 3 s), e a rede ainda nao lida da carteira tambem mostra o endereco, com o aviso de que nao foi
    /// conferida (decisao do dono, 29/11/2026, como no iOS).
    static func endereco(ativo id: String, rede: String? = nil, esperou: Bool = false) throws -> Endereco {
        let metadata = Sessao.shared.metadata
        guard let wallet = metadata.selectedWallet else { throw Sessao.Falha.carteiraNaoEncontrada }
        let achado = recebiveis(metadata).first(where: { $0.id == id })
        guard let chain = achado?.chain ?? rede.flatMap(Chain.find), achado != nil || CustomToken.supports(chain),
              let conta = wallet.account(chain) else { throw Nucleo.Falha(erro: "ativo desconhecido") }
        let ativo = achado ?? Asset(chainID: chain.id, kind: .native, symbol: "", name: "", decimals: 0, coingeckoID: nil,
                                    isStablecoin: false, origin: .discovered)
        let saldo = metadata.balanceCache[wallet.id]?[chain.id]
        // A conta da Tron com outra chave no controle: o endereco nem sai do nucleo (auditoria de 31/10/2026). Nem o da conta
        // com outra chave ou contrato no controle em qualquer rede (auditoria 8, 14/11/2026).
        // O mesmo endereco em outra carteira deste aparelho, com a marca: a so de observacao dele tambem nao mostra (pedido do
        // dono, 15/11/2026), com o aviso de la. A rede ainda nao lida mostra o endereco depois da espera da tela, mesmo sem
        // resposta da rede (decisao do dono, 29/11/2026, no lugar da de 15/11/2026), como no iOS: o Android so tem carteira quente.
        let dono = wallet.recebe(on: chain) ? metadata.wallets.marcadaEmOutra(wallet, on: chain) : nil
        let marcada = dono ?? wallet
        let lida = wallet.isWatchOnly || wallet.controlChecked(on: chain)
        let desligada = metadata.settings.disabledChainIDs.contains(chain.id)
        let mostra = wallet.mostraEndereco(on: chain, esperou: esperou, desligada: desligada)
        let outraChave = chain.family == .tron && marcada.tronForeignControl == true
        return Endereco(
            endereco: wallet.recebe(on: chain) && dono == nil && mostra ? conta.address : "", existe: saldo?.accountExists ?? true,
            temLinha: saldo?.holdings.contains { $0.asset.id == ativo.id } ?? false,
            observacao: wallet.isWatchOnly, tronOutraChave: outraChave, outroControle: marcada.foreignControl(on: chain).map { marca in
                // A marca de outra rede EVM diz onde foi vista (rodada 3 da auditoria 8), como no iOS.
                guard let origem = marcada.foreignControlOrigin(on: chain), origem != chain else { return marca.message }
                var aviso = marca.message + " " + preencher(Textos.t("Vista na rede %@. O endereço e a chave são os mesmos em todas as redes EVM."), origem.name)
                // A rede desligada nao e consultada, e a marca dela nunca sairia (rodada 4 da auditoria 8).
                if Sessao.shared.metadata.settings.disabledChainIDs.contains(origem.id) {
                    aviso += " " + preencher(Textos.t("Ligue a rede %@ nos Ajustes para o app conferir de novo."), origem.name)
                }
                return aviso
            },
            naoLida: !lida, desligada: desligada,
            avisoRelogio: !lida && chain == .xrpl && XRPLReader.shared.clockDoubted ? XRPLReader.clockText : nil, outraCarteira: dono?.name,
            removerContrato: marcada.foreignControl(on: chain) == nil ? nil : ContratosInstalados.alvo(marcada, em: chain)
        )
    }

    // MARK: Busca fora da lista

    /// A busca de qualquer moeda, a mesma do iOS (`CoinSearchStore`, pedido do dono, 30/10/2026: o
    /// Android so filtrava a lista verificada). O CoinGecko primeiro; com ele em pausa (resposta do
    /// CoinPaprika) ou sem nada, a lista embarcada antes; as duas fontes fora, so a lista.
    struct Resultado: Encodable {
        let id: String
        let simbolo: String
        let nome: String
        let posicao: Int?
        /// Moeda da lista verificada (a de uma rede, ou um token do `TokenRegistry`): o Mercado mostra antes do titulo "fora
        /// da lista verificada", como o `CoinSearchResults.verifiedIDs` do iOS. Receber e a troca nao olham.
        let verificada: Bool
    }

    /// Os ids do CoinGecko da lista verificada, os mesmos do iOS.
    static let verificadas: Set<String> = Set(Chain.all.map(\.coingeckoID)).union(TokenRegistry.tokens.compactMap(\.coingeckoID))

    struct Busca: Encodable {
        /// "ok", "frase" (parece o comeco das palavras de uma carteira: nada saiu do celular) ou
        /// "falhou" (as fontes e a lista nao responderam).
        let estado: String
        let resultados: [Resultado]
    }

    static func buscar(_ texto: String) async -> Busca {
        let chave = texto.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard chave.count >= 2 else { return Busca(estado: "ok", resultados: []) }
        // A chave privada colada na busca tambem nao vai ao CoinGecko (como no iOS, revisao de seguranca, 09/11/2026).
        if PrivateKeyGuard.looksLikePrivateKey(texto) { return Busca(estado: "chave", resultados: []) }
        if pareceFrase(chave) { return Busca(estado: "frase", resultados: []) }
        func saida(_ lista: [CoinSearchResult]) -> Busca {
            Busca(estado: "ok", resultados: lista.map { Resultado(id: $0.id, simbolo: $0.symbol, nome: $0.name, posicao: $0.rank, verificada: verificadas.contains($0.id)) })
        }
        // O texto como foi digitado: a porta do `CoinCatalog` olha as maiusculas.
        if let achados = try? await CoinCatalog.search(texto.trimmingCharacters(in: .whitespacesAndNewlines)) {
            // As logos que a busca do CoinGecko deu ficam conhecidas pelo id ("mercado.logo"): a moeda achada aqui ficava nas
            // letras, porque so as 100 da lista do Mercado tinham endereco (pedido do dono, 14/12/2026). So os hosts de imagem do
            // CoinGecko, so ids do CoinGecko, e nunca no lugar da logo da lista (`MarketService.rememberImage`). Todas as buscas do
            // Android passam por aqui: Receber, Mercado e a escolha do token da troca.
            _ = await MarketService.shared.rememberingImages(achados)
            let reserva = achados.isEmpty || achados.contains { $0.id.hasPrefix(CoinCatalog.paprikaPrefix) }
            let locais = reserva ? (lista()?.search(chave) ?? []) : []
            guard !locais.isEmpty else { return saida(achados) }
            return saida(locais + achados.filter { r in !locais.contains { $0.symbol == r.symbol && $0.name == r.name } })
        }
        let locais = lista()?.search(chave) ?? []
        return locais.isEmpty ? Busca(estado: "falhou", resultados: []) : saida(locais)
    }

    /// Tres palavras ou mais das listas BIP-39: quem cola a frase aqui mandaria ao CoinGecko o
    /// bastante para o resto cair numa GPU (auditoria 6, A6-11). A mesma regra do iOS.
    static func pareceFrase(_ chave: String) -> Bool {
        let palavras = chave.split { !$0.isLetter }
        guard palavras.count >= 3 else { return false }
        let listas = BIP39Language.allCases.compactMap { try? WordlistStore.shared.wordlist(for: $0) }
        return palavras.filter { palavra in listas.contains { $0.contains(String(palavra)) } }.count >= 3
    }

    /// As redes de uma moeda da busca em que esta carteira recebe ela.
    struct Redes: Encodable {
        let id: String
        let simbolo: String
        let nome: String
        /// O CoinGecko publicou um aviso sobre a moeda (ataque, migracao, golpe).
        let aviso: Bool
        /// Uma por rede, com o contrato, e se ja esta entre as moedas custom da carteira.
        let ativos: [AtivoDoCatalogo]
        /// Redes em que a moeda existe e a carteira tem, mas que estao desligadas nela.
        let desligadas: [String]
        /// Todas as redes com conta sao tokens da lista, de uma moeda so: o id dela em `moedas()` (`Moeda.id`), para abrir a
        /// moeda verificada direto (o `verifiedCoin` do iOS). Nil nos outros casos.
        let verificada: String?
    }

    struct AtivoDoCatalogo: Encodable {
        let ativo: Ativo
        let jaAdicionada: Bool
        /// Token da lista (o USDT0 verdadeiro achado pela busca): a linha mostra so o padrao, sem o "nao verificado".
        let verificado: Bool
        /// A forma que ja esta na carteira (a custom ja adicionada, o token da lista): o endereco abre sem o cartao da busca
        /// ("fora da lista verificada", o Adicionar), como o `existingNetworkRow` do iOS.
        let existente: Bool
    }

    /// A lista embarcada primeiro, sem esperar; a leitura na rede (o aviso e as redes do
    /// CoinPaprika) entra se responder em ate 2 s, como no iOS. Sem a moeda na lista, so a rede.
    static func moedaDoCatalogo(id: String, simbolo: String?, nome: String?) async throws -> CatalogCoin {
        if let local = lista()?.coin(id: id) {
            let naRede = await comPrazo(segundos: 2) { try? await CoinCatalog.coinAllNetworks(id: id, symbol: simbolo, name: nome) }
            return naRede.map { local.merged(with: $0, addingNetworks: true) } ?? local
        }
        return try await CoinCatalog.coinAllNetworks(id: id, symbol: simbolo, name: nome)
    }

    static func redes(id: String, simbolo: String?, nome: String?) async throws -> Redes {
        let moeda = try await moedaDoCatalogo(id: id, simbolo: simbolo, nome: nome)
        let metadata = Sessao.shared.metadata
        let contas = Set(metadata.selectedWallet?.accounts.map(\.chainID) ?? [])
        let recebidos = recebiveis(metadata)
        let conhecidos = Set(recebidos.map(\.id))
        var ativos: [AtivoDoCatalogo] = []
        // As redes que a carteira ja recebe pelo mesmo contrato (a moeda custom ja adicionada, ou o token da lista: o USDT0 e o
        // XAUt0 verdadeiros), marcadas "ja adicionada" (o endereco, sem o Adicionar), e nunca o "ainda nao recebe". Sempre junto
        // das novas: com uma rede nova e outra ja adicionada, as duas (o `existingNetworks` do iOS, revisao de 02/12/2026).
        var existentes: [AtivoDoCatalogo] = []
        var formasExistentes: [Asset] = []
        for rede in moeda.networks where contas.contains(rede.chainID) {
            let doCatalogo = ativoDoCatalogo(moeda, rede)
            let listado = doCatalogo == nil ? ativoDaLista(rede) : nil
            guard let ativo = doCatalogo ?? listado else { continue }
            if conhecidos.contains(ativo.id) {
                if let existente = recebidos.first(where: { $0.id == ativo.id }), !existentes.contains(where: { $0.ativo.id == existente.id }) {
                    existentes.append(AtivoDoCatalogo(ativo: Ativo(existente), jaAdicionada: true, verificado: existente.isVerified, existente: true))
                    formasExistentes.append(existente)
                }
                continue
            }
            // O token da lista sempre esta entre os recebiveis da rede com conta; fora deles, nunca como moeda nova.
            if listado != nil { continue }
            ativos.append(AtivoDoCatalogo(ativo: Ativo(ativo), jaAdicionada: jaAdicionada(ativo, metadata), verificado: false, existente: false))
        }
        // Todas as redes com conta sao contratos da lista, de uma moeda so: o id dela na lista de receber (`moedas()`), para a
        // tela abrir a moeda verificada como se tocada na lista (o `verifiedCoin` do iOS).
        let verificada = ativos.isEmpty ? moedaVerificada(formasExistentes, recebidos: recebidos) : nil
        let desligadas = moeda.networks.filter { !contas.contains($0.chainID) }.compactMap { $0.chain?.name }
        return Redes(id: moeda.id, simbolo: moeda.symbol, nome: moeda.name, aviso: moeda.hasNotice, ativos: existentes + ativos,
                     desligadas: desligadas, verificada: verificada)
    }

    /// O token da lista com o contrato desta rede da moeda, ou nil. O `ativoDoCatalogo` recusa esse contrato (o
    /// `CustomToken.kind` lanca `.alreadyListed`), e o USDT0 e o XAUt0 verdadeiros caiam no "ainda nao recebe, nao envie"
    /// (revisao de 02/12/2026). O mesmo `listedAsset` do iOS.
    static func ativoDaLista(_ rede: CatalogCoin.Network) -> Asset? {
        guard let chain = rede.chain else { return nil }
        do {
            _ = try CustomToken.kind(chain: chain, address: rede.contract)
            return nil
        } catch CustomToken.Problem.alreadyListed(let listado) {
            return listado
        } catch {
            return nil
        }
    }

    /// Os existentes, todos da lista e de uma moeda so da lista de receber: o id dessa moeda (`Moeda.id`). Com uma custom no
    /// meio, ou tokens de moedas diferentes, nil. O mesmo `verifiedCoin` do iOS.
    static func moedaVerificada(_ existentes: [Asset], recebidos: [Asset]) -> String? {
        guard !existentes.isEmpty, existentes.allSatisfy(\.isVerified) else { return nil }
        let ids = Set(existentes.map(\.id))
        return agrupar(recebidos).first { grupo in ids.isSubset(of: Set(grupo.ativos.map(\.id))) }?.chave
    }

    /// A moeda da busca como ativo: token fora da lista, so para mostrar. O contrato passa pela
    /// validacao completa da moeda custom; invalido, nil. O mesmo `catalogAsset` do iOS.
    static func ativoDoCatalogo(_ moeda: CatalogCoin, _ rede: CatalogCoin.Network) -> Asset? {
        guard let chain = rede.chain, case .token(let contrato)? = try? CustomToken.kind(chain: chain, address: rede.contract) else { return nil }
        // A rede achada so pelo nome fica sem id: um clone com o mesmo nome levaria a logo e o preco (revisao de 23/11/2026).
        // E so com a lista embarcada confirmando o contrato: a tela do QR mostra a logo por esse id (rodada 4).
        let sem = Asset(chainID: chain.id, kind: .token(contract: contrato), symbol: moeda.symbol, name: moeda.name, decimals: 0,
                        coingeckoID: nil, isStablecoin: false, origin: .discovered)
        guard !moeda.id.hasPrefix(CoinCatalog.paprikaPrefix), rede.byName != true, lista()?.confirms(id: moeda.id, asset: sem) == true else { return sem }
        return Asset(chainID: chain.id, kind: .token(contract: contrato), symbol: moeda.symbol, name: moeda.name, decimals: 0,
                     coingeckoID: moeda.id, isStablecoin: false, origin: .discovered)
    }

    /// O mesmo contrato na mesma rede ja esta entre as custom (na EVM, sem olhar a caixa).
    static func jaAdicionada(_ ativo: Asset, _ metadata: Metadata) -> Bool {
        guard let referencia = CustomToken.reference(ativo.kind), let chain = ativo.chain else { return false }
        return metadata.customTokens.contains { token in
            guard token.chainID == chain.id, let salvo = CustomToken.reference(token.kind) else { return false }
            return chain.family == .evm ? salvo.lowercased() == referencia.lowercased() : salvo == referencia
        }
    }

    /// As redes de uma moeda da busca em que a troca a compra.
    struct RedesDaTroca: Encodable {
        let simbolo: String
        /// O CoinGecko publicou um aviso sobre a moeda (ataque, migracao, golpe).
        let aviso: Bool
        /// A leitura de agora respondeu. Sem ela, so as formas verificadas.
        let conferida: Bool
        let opcoes: [OpcaoDaTroca]
    }

    struct OpcaoDaTroca: Encodable {
        let ativo: Ativo
        /// Da lista verificada ou ja adicionada: vai direto para a troca. Senao, passa antes pelo Adicionar moeda.
        let pronta: Bool
        let verificada: Bool
    }

    /// Comprando na troca (pedido do dono, 06/11/2026: a busca de Receber tambem na escolha do token): a regra de
    /// `TradeCatalog`, a mesma do `TradeCatalogLookup` do iOS, com a lista embarcada e a leitura de agora inteira (sem o
    /// prazo de 2 s de Receber: o aviso do CoinGecko e o contrato atual decidem a compra). `excluir`: o ativo do outro lado.
    static func redesDaTroca(id: String, simbolo: String?, nome: String?, excluir: String?) async -> RedesDaTroca {
        // Moeda da lista verificada: so as formas verificadas, sem perguntar nada na rede.
        let listada = TradeCatalog.isListed(id)
        let local = listada ? nil : lista()?.coin(id: id)
        let viva = listada ? nil : try? await CoinCatalog.coinAllNetworks(id: id, symbol: simbolo, name: nome)
        let metadata = Sessao.shared.metadata
        let contas = Set(metadata.selectedWallet?.accounts.map(\.chainID) ?? [])
        let opcoes = TradeCatalog.options(coinID: id, local: local, live: viva, chains: TradeEngines.chains.filter { contas.contains($0.id) },
                                          custom: metadata.customTokens, exclude: excluir)
        return RedesDaTroca(simbolo: viva?.symbol ?? local?.symbol ?? simbolo ?? "", aviso: viva?.hasNotice ?? false,
                            conferida: listada || TradeCatalog.confirmed(coinID: id, live: viva),
                            opcoes: opcoes.map { OpcaoDaTroca(ativo: Ativo($0.asset), pronta: $0.ready, verificada: $0.verified) })
    }

    struct NaRedeDaTroca: Encodable {
        /// `moeda`: o id do CoinGecko, para a folha nao repetir a mesma moeda achada sem rede ("troca.sugeridasNaRede").
        struct Opcao: Encodable {
            let ativo: Ativo
            let pronta: Bool
            let verificada: Bool
            let moeda: String
            /// A logo embarcada que esta linha pode mostrar (`TokenLogoPolicy`, com a moeda que as duas fontes confirmaram no
            /// contrato desta rede, 14/12/2026: a SHIB da BNB Chain): nunca com alto risco, suspeito ou imitacao, e so com o
            /// contrato ligado a moeda por um fato mais forte (`OnChainFind.logoCoinID`, pentest de 15/12/2026, D1: a propria
            /// moeda, ou uma ponte oficial dela pela regra da lista embarcada, `CoinList.bridges`, 15/12/2026). So a do
            /// pacote: a tela nao baixa nada por ela.
            let logoConfirmada: String?
        }
        let opcoes: [Opcao]
    }

    /// Comprando na troca de agora: a moeda pesquisada na rede da venda, pelas duas fontes (bug do dono, 10/12/2026: USDT na
    /// BEP-20, busca "Shiba", so aparecia a SHIB da Ethereum). A regra de `TradeCatalog.onChain` e a leitura guardada de
    /// `TradeChainSearch`, as mesmas do `TokenPickerSheet` do iOS. `resultados`: os da busca de sempre ("receber.buscar"), que
    /// so sai com nada local combinando ou com o toque em "Buscar ... em todas as moedas" (a trava de 06/11/2026; a moeda que a
    /// carteira tem em outra rede vai por "troca.sugeridasNaRede", sem rede ate o toque); as fontes recebem so o id e o
    /// simbolo de cada um. Rede sem conta nesta carteira, ou sem troca: nada.
    static func naRedeDaTroca(resultados: [CoinSearchResult], texto: String, rede: String, excluir: String?) async -> NaRedeDaTroca {
        let metadata = Sessao.shared.metadata
        let contas = Set(metadata.selectedWallet?.accounts.map(\.chainID) ?? [])
        guard let chain = Chain.find(rede), contas.contains(chain.id), TradeEngines.chains.contains(where: { $0.id == chain.id })
        else { return NaRedeDaTroca(opcoes: []) }
        // O que volta da tela: so o que caberia num resultado da busca, e nada que pareca segredo.
        let validos = resultados.filter { resultado in
            resultado.symbol.count <= 40 && resultado.name.count <= 120
                && !CoinCatalog.mayCarrySecret(resultado.symbol) && !CoinCatalog.mayCarrySecret(resultado.name)
        }
        let achados = await TradeChainSearch.shared.find(results: validos, query: texto, chain: chain, list: lista(),
                                                         custom: metadata.customTokens, exclude: excluir)
        let catalogo = lista()
        return NaRedeDaTroca(opcoes: achados.map {
            NaRedeDaTroca.Opcao(ativo: Ativo($0.option.asset), pronta: $0.option.ready, verificada: $0.option.verified, moeda: $0.coinID,
                                logoConfirmada: TokenLogoPolicy.logoID(for: $0.option.asset, catalog: catalogo, tiedCoinID: $0.logoCoinID))
        })
    }

    /// O resultado de `operacao`, ou nil se passar de `segundos`.
    static func comPrazo<T: Sendable>(segundos: Double, _ operacao: @escaping @Sendable () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { grupo in
            grupo.addTask { await operacao() }
            grupo.addTask {
                try? await Task.sleep(nanoseconds: UInt64(segundos * 1_000_000_000))
                return nil
            }
            let primeiro = await grupo.next() ?? nil
            grupo.cancelAll()
            return primeiro
        }
    }

    /// A lista embarcada (catalogo-moedas.json, a mesma do iOS), que o app copia do APK para a pasta
    /// dos recursos do nucleo. Lida uma vez.
    nonisolated(unsafe) private static var listaLida: CoinList??
    private static let trava = NSLock()

    static func lista() -> CoinList? {
        trava.lock()
        defer { trava.unlock() }
        if let listaLida { return listaLida }
        let lida = CoreResources.directory.flatMap { pasta in
            (try? Data(contentsOf: URL(fileURLWithPath: pasta).appendingPathComponent("catalogo-moedas.json"))).flatMap { try? CoinList(data: $0) }
        }
        listaLida = .some(lida)
        return lida
    }
}
