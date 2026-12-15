import EscaliburChains
import EscaliburCore
import Foundation

/// Uma moeda achada na busca de Receber, ainda sem as redes: so o que a lista mostra.
public struct CoinSearchResult: Sendable, Hashable, Identifiable {
    /// O id do CoinGecko.
    public let id: String
    public let symbol: String
    public let name: String
    /// A posicao no mercado, quando a moeda tem.
    public let rank: Int?
    /// A logo pequena, so no host de imagens do CoinGecko.
    public let image: URL?

    public init(id: String, symbol: String, name: String, rank: Int?, image: URL?) {
        self.id = id
        self.symbol = symbol
        self.name = name
        self.rank = rank
        self.image = image
    }
}

/// As redes de uma moeda em cada fonte, separadas: o CoinGecko pelo id e o CoinPaprika pelo mesmo simbolo e nome. A busca
/// da troca na rede da venda so aceita o contrato em que as duas concordam (`TradeCatalog.onChain`, 10/12/2026).
public struct CoinSources: Sendable, Hashable {
    /// O CoinGecko, pelo id da moeda (com o aviso de ataque, migracao ou golpe). Nil: nao respondeu.
    public let gecko: CatalogCoin?
    /// O CoinPaprika, achado pelo mesmo simbolo e nome, com as redes sem a marca `byName`. Nil: nao respondeu ou nao achou.
    public let paprika: CatalogCoin?
    /// As duas fontes responderam: o CoinGecko com a moeda, e o CoinPaprika com a busca (achando a moeda ou nao) e, achando,
    /// com ela. False: alguma estava fora do ar, com limite (429, 402) ou respondeu o que nao se le. Na conferencia do toque
    /// (`TradeChainSearch.confirm`), e "tente de novo", nunca "nao existe".
    public let answered: Bool
    /// As redes em que o CoinPaprika lista MAIS de um contrato para a moeda (`paprika` guarda so o primeiro de cada rede). A
    /// conferencia do toque (`TradeChainSearch.confirm`) nao escolhe nessas.
    public let paprikaSeveral: Set<String>

    /// `answered` nil: as duas leituras vieram.
    public init(gecko: CatalogCoin?, paprika: CatalogCoin?, answered: Bool? = nil, paprikaSeveral: Set<String> = []) {
        self.gecko = gecko
        self.paprika = paprika
        self.answered = answered ?? (gecko != nil && paprika != nil)
        self.paprikaSeveral = paprikaSeveral
    }
}

/// Uma moeda com as redes em que a carteira recebe ela, lida quando o dono toca nela.
public struct CatalogCoin: Codable, Sendable, Hashable, Identifiable {
    /// Uma rede em que a carteira recebe esta moeda, com o contrato fora da lista
    /// conferida.
    public struct Network: Codable, Sendable, Hashable {
        public let chainID: String
        /// O contrato como o CoinGecko escreve (minusculo na EVM), com o formato da rede
        /// conferido. A validacao completa (checksum, chave da rede) e a da moeda custom,
        /// `CustomToken.kind`, na hora de mostrar o endereco.
        public let contract: String
        /// Achada no CoinPaprika so pelo mesmo simbolo e nome (`coinAllNetworks`), e nao pelo id da moeda. Vale em Receber
        /// (pedido do dono, 17/10/2026); a busca da troca nao a oferece para compra: um clone listado com o mesmo nome
        /// viraria compra direta (revisao de seguranca de 06/11/2026).
        public var byName: Bool? = nil

        public var chain: Chain? { Chain.find(chainID) }
    }

    public let id: String
    public let symbol: String
    public let name: String
    /// Onde a carteira recebe: EVM, Solana, Tron e TON, contrato com o formato da rede e
    /// fora da lista.
    public let networks: [Network]
    /// O CoinGecko publicou um aviso sobre a moeda (ataque, migracao, golpe) ou ela esta
    /// em pre-listagem. O texto do aviso nao e mostrado: e de quem escreveu, com link.
    public let hasNotice: Bool

    public var isReceivable: Bool { !networks.isEmpty }

    /// A mesma moeda com o que a outra leitura sabe a mais: o aviso, e as redes que faltam
    /// quando `addingNetworks`. Nome, simbolo e id ficam os desta.
    public func merged(with other: CatalogCoin, addingNetworks: Bool) -> CatalogCoin {
        var joined = networks
        if addingNetworks {
            for network in other.networks where !joined.contains(where: { $0.chainID == network.chainID }) {
                joined.append(network)
            }
            let order = Dictionary(Chain.all.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            joined.sort { (order[$0.chainID] ?? .max) < (order[$1.chainID] ?? .max) }
        }
        return CatalogCoin(id: id, symbol: symbol, name: name, networks: joined, hasNotice: hasNotice || other.hasNotice)
    }
}

/// A lista de moedas com as redes, embarcada no app do iPhone (`tools/catalogo/gerar-catalogo.py`,
/// da lista do CoinGecko com os contratos). As redes de uma moeda saem dela sem perguntar
/// nada na hora, e a busca cai nela quando o CoinGecko e o CoinPaprika nao respondem (pedido
/// do dono, 30/10/2026: a pausa do CoinGecko nunca deve aparecer). Tudo passa pelas mesmas
/// conferencias da leitura na rede: nome e simbolo limpos, simbolo protegido so com o id da
/// lista, contrato no formato da rede e fora da lista verificada. A lista nao traz o aviso
/// do CoinGecko (ataque, migracao, golpe): ele vem da leitura na rede, quando ela responde.
public struct CoinList: Sendable {
    struct Entry: Decodable, Sendable {
        let id: String
        let symbol: String
        let name: String
        let rank: Int?
        let contracts: [String: String]
        /// Simbolo e nome sem acento e sem caixa, para a busca.
        let foldedSymbol: String
        let foldedName: String

        init(from decoder: Decoder) throws {
            var item = try decoder.unkeyedContainer()
            id = try item.decode(String.self)
            symbol = try item.decode(String.self)
            name = try item.decode(String.self)
            rank = try item.decodeIfPresent(Int.self)
            contracts = try item.decode([String: String].self)
            foldedSymbol = CoinList.fold(symbol)
            foldedName = CoinList.fold(name)
        }
    }

    let entries: [Entry]
    let byID: [String: Int]
    /// "rede:contrato" (o contrato na forma de `CoinCatalog.shape`, minusculo na EVM) para o id da moeda, so com as mesmas
    /// conferencias de `coin(id:)`: e o reconhecimento sem rede, pela lista que vai dentro do app.
    let byContract: [String: String]
    /// As versoes de ponte oficiais desta lista: o id da versao de ponte e o id da moeda que ela representa
    /// (`bridgeParents`, 15/12/2026). Sai so das entradas da propria lista, que vem do pacote do app.
    public let bridges: [String: String]

    public init(data: Data) throws {
        do { entries = try JSONDecoder().decode([Entry].self, from: data) } catch { throw HTTPClient.Failure.decoding("lista de moedas") }
        byID = Dictionary(entries.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        byContract = Self.contractIndex(entries)
        bridges = Self.bridgeParents(entries)
    }

    /// Dois ids com o mesmo contrato na mesma rede (a lista do CoinGecko as vezes repete): vale o de melhor posicao por
    /// capitalizacao; sem posicao nos dois, o id que vem antes na ordem alfabetica. Sempre o mesmo, em qualquer aparelho.
    static func contractIndex(_ entries: [Entry]) -> [String: String] {
        var chosen: [String: (id: String, rank: Int)] = [:]
        for entry in entries {
            guard CoinCatalog.isValidID(entry.id), CoinCatalog.acceptable(id: entry.id, symbol: entry.symbol, name: entry.name) != nil
            else { continue }
            let rank = entry.rank ?? .max
            for (chainID, contract) in entry.contracts {
                guard let chain = Chain.find(chainID), CustomToken.supports(chain), !CustomToken.usesIssuer(chain),
                      let shaped = CoinCatalog.shape(contract, chain: chain), !CoinCatalog.listedContracts.contains("\(chain.id):\(shaped)")
                else { continue }
                let key = "\(chain.id):\(shaped)"
                if let current = chosen[key], (current.rank, current.id) <= (rank, entry.id) { continue }
                chosen[key] = (entry.id, rank)
            }
        }
        return chosen.mapValues(\.id)
    }

    /// O id da moeda que a lista embarcada tem com exatamente este contrato nesta rede, ou nil. E o mesmo que
    /// `confirms(id:asset:)` aceita: com ele, a logo embarcada, o nome e o preco pelo id saem sem perguntar nada na hora.
    public func coinID(for asset: Asset) -> String? {
        guard case .token(let contract) = asset.kind, let chain = asset.chain, let shaped = CoinCatalog.shape(contract, chain: chain),
              let id = byContract["\(chain.id):\(shaped)"], confirms(id: id, asset: asset)
        else { return nil }
        return id
    }

    public var count: Int { entries.count }

    /// A lista do CoinGecko que vai dentro do app tem exatamente este contrato nesta rede, numa moeda com o mesmo simbolo,
    /// com qualquer id: a versao de ponte que o CoinGecko lista a parte (a "Binance-Peg SHIB", id `binance-peg-shib`, e o
    /// contrato da SHIB na BNB Chain que o CoinPaprika lista na propria SHIB). So confirma o contrato que outra fonte deu:
    /// nome, logo e preco nao saem daqui, porque o simbolo protegido de outro id nao passa em `coin(id:)` (10/12/2026).
    public func geckoLists(contract: String, chain: Chain, symbol: String) -> Bool {
        guard let shaped = CoinCatalog.shape(contract, chain: chain) else { return false }
        let wanted = Self.fold(symbol)
        return entries.contains { entry in
            guard entry.foldedSymbol == wanted, let listed = entry.contracts[chain.id], let other = CoinCatalog.shape(listed, chain: chain)
            else { return false }
            return chain.family == .evm ? other.lowercased() == shaped.lowercased() : other == shaped
        }
    }

    /// As marcas que o CoinGecko poe no id da versao atrelada ou de ponte que ele lista a parte da moeda, tiradas dos ids que
    /// existem na lista embarcada (15/12/2026): `binance-peg-` no comeco (a atrelada da Binance na BNB Chain, como a
    /// `binance-peg-shib`), `-wormhole` no fim (a da Wormhole, como a `shiba-inu-wormhole`), e `bridged-` no comeco ou
    /// `-bridged-` no meio (as que o CoinGecko chama de "X Bridged Y", como a `polygon-pos-bridged-weth-polygon-pos` e a
    /// `arbitrum-bridged-wrapped-eeth`). Lista curta e fechada: um id fora destas marcas nunca e ponte, mesmo com o mesmo
    /// simbolo (a copia).
    static func bridgeShaped(_ id: String, name: String = "") -> Bool {
        // A ponte Multichain (antes Anyswap) quebrou em 2023 e os tokens dela ficaram sem lastro (o CoinGecko escreve
        // "mutlichain" no id): nunca levam a logo da moeda original (revisao de 15/12/2026). Em qualquer lugar do id, nao so
        // no comeco, e tambem pelo nome, em palavras inteiras (pentest de fechamento de 15/12/2026, L2).
        let lower = id.lowercased()
        guard !["multichain", "mutlichain", "anyswap"].contains(where: { lower.contains($0) }) else { return false }
        let named = words(name)
        guard !named.contains(" multichain "), !named.contains(" anyswap ") else { return false }
        return id.hasPrefix("binance-peg-") || id.hasSuffix("-wormhole") || id.hasPrefix("bridged-") || id.contains("-bridged-")
    }

    /// As versoes de ponte que nunca levam a logo da moeda, mesmo passando na regra de `bridgeParents` (pentest de fechamento
    /// de 15/12/2026, L3/L4): o emissor delas nao foi confirmado. Cada uma so sai desta lista com o emissor confirmado em duas
    /// fontes independentes.
    /// - `bridged-trueusd`: a TUSD (o emissor da TrueUSD nao responde pelas versoes de ponte; inclui a Binance-Peg TUSD da
    ///   BNB Chain `0x14016e85…`, que esta nesta entrada);
    /// - `stargate-bridged-usdt0` (a USDT0 da Stargate na Base, `0x102d758f…`) e `bridged-wbtc` (a da Celo, `0xd629eb00…`):
    ///   a revisao de 08/12/2026 nao confirmou;
    /// - `bridged-nxpc`, `bridged-wavax`, `celer-bridged-wavax-linea`, `celer-bridged-wbnb-linea`,
    ///   `stargate-bridged-shell-avalanche`, `layerzero-bridged-sei`, `bridged-sttia-hyperlane`, `superbridge-bridged-scrvusd`,
    ///   `ava-foundation-bridged-ava-bsc`: ponte de terceiro ou emissor sem confirmacao.
    static let deniedBridges: Set<String> = [
        "bridged-trueusd",
        "stargate-bridged-usdt0",
        "bridged-wbtc",
        "bridged-nxpc",
        "bridged-wavax",
        "celer-bridged-wavax-linea",
        "celer-bridged-wbnb-linea",
        "stargate-bridged-shell-avalanche",
        "layerzero-bridged-sei",
        "bridged-sttia-hyperlane",
        "superbridge-bridged-scrvusd",
        "ava-foundation-bridged-ava-bsc",
    ]

    /// As moedas que nunca emprestam a logo a uma versao de ponte (pentest de fechamento de 15/12/2026, L3): a TrueUSD, cujo
    /// emissor nao responde por nenhuma ponte. Sai daqui so com o emissor confirmado em duas fontes.
    static let deniedBridgeParents: Set<String> = ["true-usd"]

    /// As versoes de ponte oficiais da lista (pedido do dono de 15/12/2026: a logo da moeda achada em outra rede, "e nao so
    /// para a Shiba"; no lugar da lista de uma entrada so, escrita a mao, do pentest de 15/12/2026, D1). A entrada E e a
    /// versao de ponte da moeda P quando TUDO vale:
    ///
    /// - o id de E tem uma das marcas de `bridgeShaped`, nome e simbolo limpos (`TokenSafety.textReasons`: sem link, isca
    ///   nem caractere escondido) e contrato numa rede de moeda custom, fora da lista verificada;
    /// - P tem o mesmo simbolo de E (sem caixa e sem acento) e nao tem marca de ponte;
    /// - P e a UNICA moeda com esse simbolo cujo nome casa com o de E: o nome de E contem o nome de P ("Shiba Inu (Wormhole)"
    ///   e "Shiba Inu"), em palavras inteiras, sem caixa, acento nem pontuacao (o nome que e so o simbolo nao conta como
    ///   nome); sem nenhuma assim, o nome de E contem o simbolo de P ("Binance-Peg SHIB"). Se a lista verificada (`CoinCatalog.listedIDs`) tem moeda com esse simbolo, so ela
    ///   concorre (a lista verificada decide de quem e o simbolo, e a copia nem entra na conta); senao, todas as da lista
    ///   embarcada. Duas casando: nenhuma;
    /// - P passa nas conferencias (`coin(id:)` aceitaria) e nao e nativa nem stablecoin da lista (`CoinCatalog.staysHome`):
    ///   essas nunca entram por contrato em outra rede, e a logo delas tambem nao;
    /// - E nao esta em `deniedBridges` e P nao esta em `deniedBridgeParents` (emissor sem confirmacao, pentest de fechamento
    ///   de 15/12/2026, L3/L4).
    ///
    /// O contrato que liga (E tem exatamente o contrato achado, nesta rede) e conferido em `ties`. O conjunto que esta regra
    /// aceita na lista de agora esta escrito no teste (`CoinListBridgeTests`): gerar a lista de novo e mudar o conjunto
    /// quebra o teste, e alguem confere a mudanca.
    static func bridgeParents(_ entries: [Entry]) -> [String: String] {
        let shaped = entries.filter { entry in
            // O simbolo protegido vale aqui (a Binance-Peg SHIB tem o simbolo da SHIB da lista verificada): e a moeda P, de
            // simbolo igual, que precisa passar por `acceptable`. Do texto de E, so o limpo (sem link, isca, escondido).
            bridgeShaped(entry.id, name: entry.name) && CoinCatalog.isValidID(entry.id)
                && !entry.symbol.trimmingCharacters(in: .whitespaces).isEmpty && !entry.name.trimmingCharacters(in: .whitespaces).isEmpty
                && TokenSafety.textReasons(symbol: entry.symbol, name: entry.name).isEmpty
                && entry.contracts.contains { chainID, contract in
                    guard let chain = Chain.find(chainID), CustomToken.supports(chain), !CustomToken.usesIssuer(chain),
                          let shaped = CoinCatalog.shape(contract, chain: chain)
                    else { return false }
                    return !CoinCatalog.listedContracts.contains("\(chain.id):\(shaped)")
                }
        }
        guard !shaped.isEmpty else { return [:] }
        let symbols = Set(shaped.map(\.foldedSymbol))
        var sameSymbol: [String: [Entry]] = [:]
        for entry in entries where symbols.contains(entry.foldedSymbol) && !bridgeShaped(entry.id, name: entry.name) {
            sameSymbol[entry.foldedSymbol, default: []].append(entry)
        }
        var out: [String: String] = [:]
        for bridge in shaped {
            // A ponte sem emissor confirmado nao liga nada (`deniedBridges`, L3/L4).
            guard !deniedBridges.contains(bridge.id), let pool = sameSymbol[bridge.foldedSymbol] else { continue }
            let listed = pool.filter { CoinCatalog.listedIDs.contains($0.id) }
            let rivals = listed.isEmpty ? pool : listed
            let name = words(bridge.name)
            // Pelo nome primeiro ("Shiba Inu (Wormhole)"); so sem nenhum pelo nome, pelo simbolo ("Binance-Peg SHIB"), que
            // casaria com toda copia de mesmo simbolo e por isso so resolve quando sobra uma. O nome que e so o simbolo (a
            // "HYPE" de id `hype-3`, ao lado da Hyperliquid) conta como simbolo: senao a copia ganharia a "Wormhole Bridged HYPE".
            let byName = rivals.filter { rival in
                let rivalName = words(rival.name)
                return rivalName != " " && rivalName != words(rival.symbol) && name.contains(rivalName)
            }
            let related = byName.isEmpty ? rivals.filter { words($0.symbol) != " " && name.contains(words($0.symbol)) } : byName
            // Duas entradas com o mesmo id contam como uma (a primeira, como `byID`); dois ids, nenhuma.
            guard Set(related.map(\.id)).count == 1, let parent = related.first, parent.id != bridge.id,
                  CoinCatalog.isValidID(parent.id),
                  CoinCatalog.acceptable(id: parent.id, symbol: parent.symbol, name: parent.name) != nil,
                  !CoinCatalog.staysHome(parent.id), !deniedBridgeParents.contains(parent.id)
            else { continue }
            out[bridge.id] = parent.id
        }
        return out
    }

    /// O texto em palavras, sem caixa, acento nem pontuacao, com um espaco antes e depois: "Binance-Peg SHIB" vira
    /// " binance peg shib ". Contem outra assim so em palavras inteiras.
    static func words(_ text: String) -> String {
        let folded = fold(text).lowercased()
        let parts = folded.split { !$0.isLetter && !$0.isNumber }
        return " " + parts.joined(separator: " ") + " "
    }

    /// A lista embarcada liga este contrato a moeda `coinID`: a entrada que tem exatamente este contrato nesta rede e a
    /// propria moeda, ou uma versao de ponte oficial dela (`bridges`, a regra de `bridgeParents`; 15/12/2026). A moeda de
    /// mesmo simbolo qualquer (a copia) nao liga nada (pentest de 15/12/2026, D1). E o que deixa a logo de uma moeda num
    /// contrato que `coinID(for:)` nao reconhece; nunca escolhe contrato.
    public func ties(contract: String, chain: Chain, to coinID: String) -> Bool {
        guard CoinCatalog.isValidID(coinID), let shaped = CoinCatalog.shape(contract, chain: chain) else { return false }
        return entries.contains { entry in
            guard entry.id == coinID || bridges[entry.id] == coinID, let listed = entry.contracts[chain.id],
                  let other = CoinCatalog.shape(listed, chain: chain)
            else { return false }
            return chain.family == .evm ? other.lowercased() == shaped.lowercased() : other == shaped
        }
    }

    /// Os contratos que esta lista tem nesta rede para a moeda `id` e para toda moeda de mesmo simbolo (a versao de ponte que
    /// o CoinGecko lista a parte, e tambem a copia), no formato da rede, minusculos na EVM. Sem pedir nada a ninguem: e a
    /// descoberta da troca na rede da venda (`TradeCatalog.nearby`, revisao de privacidade de 10/12/2026). Mais de um e
    /// ambiguo, e a troca nao oferece nenhum. Conta tambem a entrada que `coin(id:)` recusaria: so torna a regra mais estrita.
    public func contracts(on chain: Chain, id: String, symbol: String) -> Set<String> {
        let wanted = Self.fold(symbol)
        var found = Set<String>()
        for entry in entries where entry.id == id || entry.foldedSymbol == wanted {
            guard let raw = entry.contracts[chain.id], let shaped = CoinCatalog.shape(raw, chain: chain) else { continue }
            found.insert(chain.family == .evm ? shaped.lowercased() : shaped)
        }
        return found
    }

    /// A lista embarcada confirma que este token e a moeda `id`: a rede dele tem exatamente esse contrato na lista. O token
    /// reconhecido pelo CoinGecko so ganha a logo embarcada assim: uma resposta adulterada na hora nao escolhe a logo de
    /// outra moeda, porque a lista vai dentro do app (revisao de seguranca, 23/11/2026).
    public func confirms(id: String, asset: Asset) -> Bool {
        guard case .token(let contract) = asset.kind, let chain = asset.chain, let shaped = CoinCatalog.shape(contract, chain: chain),
              let network = coin(id: id)?.networks.first(where: { $0.chainID == chain.id })
        else { return false }
        return chain.family == .evm ? network.contract.lowercased() == shaped.lowercased() : network.contract == shaped
    }

    /// A moeda com as redes em que a carteira recebe ela, ou nil se nao esta na lista (moeda
    /// listada depois do build) ou nao passa nas conferencias.
    public func coin(id: String) -> CatalogCoin? {
        guard let index = byID[id], CoinCatalog.isValidID(id) else { return nil }
        let entry = entries[index]
        guard let (symbol, name) = CoinCatalog.acceptable(id: id, symbol: entry.symbol, name: entry.name) else { return nil }
        var networks: [CatalogCoin.Network] = []
        for (chainID, contract) in entry.contracts.sorted(by: { $0.key < $1.key }) {
            guard let chain = Chain.find(chainID), CustomToken.supports(chain), !CustomToken.usesIssuer(chain),
                  let shaped = CoinCatalog.shape(contract, chain: chain),
                  !CoinCatalog.listedContracts.contains("\(chain.id):\(shaped)"), !networks.contains(where: { $0.chainID == chain.id })
            else { continue }
            networks.append(.init(chainID: chain.id, contract: shaped))
        }
        let order = Dictionary(Chain.all.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        networks.sort { (order[$0.chainID] ?? .max) < (order[$1.chainID] ?? .max) }
        return CatalogCoin(id: id, symbol: symbol, name: name, networks: networks, hasNotice: false)
    }

    /// A busca sem rede: simbolo igual primeiro, depois simbolo ou nome que comeca com o
    /// texto, depois nome com uma palavra que comeca com ele. Em cada grupo, a maior no
    /// mercado primeiro (a copia com o mesmo simbolo quase nunca tem posicao).
    public func search(_ query: String, limit: Int = 30) -> [CoinSearchResult] {
        let text = Self.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard text.count >= 2, text.count <= 60 else { return [] }
        var found: [(score: Int, entry: Entry)] = []
        for entry in entries {
            let score: Int
            if entry.foldedSymbol == text || entry.foldedName == text {
                score = 0
            } else if entry.foldedSymbol.hasPrefix(text) || entry.foldedName.hasPrefix(text) {
                score = 1
            } else if entry.foldedName.split(separator: " ").contains(where: { $0.hasPrefix(text) }) {
                score = 2
            } else {
                continue
            }
            found.append((score, entry))
        }
        found.sort { a, b in
            if a.score != b.score { return a.score < b.score }
            if (a.entry.rank ?? .max) != (b.entry.rank ?? .max) { return (a.entry.rank ?? .max) < (b.entry.rank ?? .max) }
            return a.entry.name.count < b.entry.name.count
        }
        var results: [CoinSearchResult] = []
        for (_, entry) in found where results.count < limit {
            guard CoinCatalog.isValidID(entry.id), let (symbol, name) = CoinCatalog.acceptable(id: entry.id, symbol: entry.symbol, name: entry.name) else { continue }
            results.append(CoinSearchResult(id: entry.id, symbol: symbol, name: name, rank: entry.rank, image: nil))
        }
        return results
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

/// A busca de Receber no CoinGecko, sem chave: so o que o dono digitou, e as redes de uma
/// moeda so quando ele toca nela.
///
/// - `GET /search?query=` devolve as moedas que casam com o texto (cerca de 8 KB). O
///   CoinGecko ve o que foi buscado; a politica de privacidade diz isso.
/// - `GET /coins/{id}` (sem mercado, tickers nem comunidade) devolve as plataformas com o
///   contrato de cada uma.
/// - So entra rede em que a carteira recebe token por endereco e mostra o saldo (EVM,
///   Solana, Tron e TON, as redes de moeda custom por contrato). XRP Ledger e Stellar
///   pedem linha de confianca; Sui, Cardano, Polkadot, NEAR e Aptos ainda nao mostram
///   token fora da lista. Moeda so dessas redes, ou de redes que a carteira nao tem, fica
///   sem endereco.
/// - O contrato precisa ter o formato da rede, e o que ja esta na lista conferida fica de
///   fora: aparece pela lista, com o selo. Antes de virar endereco na tela, passa pela
///   validacao completa da moeda custom (`CustomToken.kind`).
/// - Nome e simbolo sao de quem listou: limpos, e fora quem tem link, isca ou caractere
///   escondido. Simbolo de stablecoin, de nativa ou da lista so com o id da lista: um
///   "USDT" de outro id nao aparece.
public enum CoinCatalog {
    static let base = URL(string: "https://api.coingecko.com/api/v3")!

    /// A reserva: o CoinPaprika, quando o CoinGecko sem chave pede pausa ou nao responde
    /// (pedido do dono, 17/10/2026). O id do resultado leva o prefixo `paprika:`, para a
    /// leitura das redes ir ao mesmo lugar; nada do CoinPaprika vira id de preco.
    static let paprika = URL(string: "https://api.coinpaprika.com/v1")!
    public static let paprikaPrefix = "paprika:"

    /// A busca procura nome e simbolo, e nenhum tem um pedaco de 20 letras e algarismos seguidos, ou 16 algarismos: um texto
    /// assim e um endereco, uma chave (inteira, entre aspas, com "bitcoin:", ou o comeco dela sendo digitada) ou os numeros
    /// secretos do Xaman, e nao sai do aparelho. A porta e uma so, aqui, para as duas plataformas (revisao de seguranca,
    /// 09/11/2026). O pedaco de 12 com algarismo ou maiuscula no meio tambem fica: o comeco de uma semente da XRPL digitada a
    /// mao, com 19 caracteres, deixava pouco para adivinhar. O nome comprido ("Decentraland") continua indo; o resto acha pela
    /// lista embarcada. Recebe o texto como foi digitado, sem passar para minusculas.
    public static func mayCarrySecret(_ raw: String) -> Bool {
        // Sem os caracteres invisiveis e com os de largura cheia trocados pelos comuns, como no `PrivateKeyGuard`.
        let text = PrivateKeyGuard.visible(raw)
        // A frase chinesa digitada sem espaco, como o teclado chines escreve: seis caracteres seguidos das listas. So 10 dos 22 mil
        // nomes de moeda do catalogo dao isso, e a lista embarcada continua achando-os (revisao de seguranca, 09/11/2026).
        if PrivateKeyGuard.longestHanRun(text) >= 6 { return true }
        // Tres palavras das listas, ou do comeco de 4 letras delas (a placa de aco), com o espaco de largura zero ja tirado: a frase
        // digitada na busca deixava sair o bastante para o resto cair numa GPU.
        if PrivateKeyGuard.listTokenCount(text) >= 3 { return true }
        for run in text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            if run.count >= 20 { return true }
            if run.count >= 12, run.contains(where: \.isNumber) || run.dropFirst().contains(where: \.isUppercase) { return true }
        }
        if text.filter(\.isNumber).count >= 16 { return true }
        return PrivateKeyGuard.containsSecret(text)
    }

    public static func search(_ query: String, client: HTTPClient = .shared) async throws -> [CoinSearchResult] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2, text.count <= 60, !mayCarrySecret(text) else { return [] }
        // Um contrato colado nunca vai a busca de texto (pentest de 15/12/2026, D3): o jetton da TON com `-` e `_` passava por
        // `mayCarrySecret` (os pedacos entre eles ficam curtos) e saia sem toque, ao lado das linhas do contrato. O contrato
        // so e procurado pelas linhas dele, no aparelho, e na rede so pelo toque em "Buscar este contrato na rede".
        guard !ContractLookup.looksLikeContract(text) else { return [] }
        var components = URLComponents(url: base.appendingPathComponent("search"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "query", value: text)]
        guard let url = components.url else { return [] }
        do {
            return try parseSearch(try await throughGecko(client: client) { try await client.get(url, timeout: 10) })
        } catch {
            try Task.checkCancellation()
            // O caminho termina em barra: sem ela, o CoinPaprika responde com redirecionamento.
            var reserve = URLComponents(url: paprika.appendingPathComponent("search/"), resolvingAgainstBaseURL: false)!
            reserve.queryItems = [URLQueryItem(name: "q", value: text), URLQueryItem(name: "c", value: "currencies"), URLQueryItem(name: "limit", value: "30")]
            guard let reserveURL = reserve.url else { throw error }
            return try parsePaprikaSearch(try await client.get(reserveURL, timeout: 10))
        }
    }

    public static func coin(id: String, client: HTTPClient = .shared) async throws -> CatalogCoin {
        if id.hasPrefix(paprikaPrefix) {
            let reserveID = String(id.dropFirst(paprikaPrefix.count))
            guard isValidID(reserveID) else { throw HTTPClient.Failure.decoding("moeda") }
            return try parsePaprikaCoin(try await client.get(paprika.appendingPathComponent("coins/\(reserveID)"), timeout: 10), id: id)
        }
        guard isValidID(id) else { throw HTTPClient.Failure.decoding("moeda") }
        var components = URLComponents(url: base.appendingPathComponent("coins/\(id)"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            "localization", "tickers", "market_data", "community_data", "developer_data", "sparkline",
        ].map { URLQueryItem(name: $0, value: "false") }
        guard let url = components.url else { throw HTTPClient.Failure.decoding("moeda") }
        return try parseCoin(try await throughGecko(client: client) { try await client.get(url, timeout: 10) }, id: id)
    }

    /// O pedido ao CoinGecko pela pausa do Mercado (`MarketService.throughGecko`, 14/12/2026): a busca e as redes de uma moeda
    /// pediam fora dela e continuavam ganhando 429 no meio da pausa, que entao durava mais. Em pausa, o 429 sai na hora, sem
    /// pedido, e quem chama segue para a reserva de sempre (a busca no CoinPaprika; as redes pelo CoinPaprika e pela lista que
    /// vai dentro do app). So com o cliente de sempre, o mesmo do `MarketService.shared`: o cliente de teste ou o da rede
    /// gravada nao mexe na pausa do app.
    static func throughGecko(client: HTTPClient, _ operation: @escaping @Sendable () async throws -> Data) async throws -> Data {
        guard client === HTTPClient.shared else { return try await operation() }
        return try await MarketService.shared.throughGecko(operation)
    }

    /// As redes da moeda pelas duas fontes juntas (pedido do dono, 17/10/2026): o CoinGecko e o
    /// CoinPaprika, achado pelo mesmo simbolo e nome. O CoinGecko lista o SHIB so na Ethereum;
    /// o CoinPaprika tambem na BNB Chain. Uma fonte basta: com o CoinGecko em pausa, vale o
    /// CoinPaprika sozinho. O id continua o do CoinGecko, e a moeda e aceita por ele.
    public static func coinAllNetworks(id: String, symbol: String?, name: String?, client: HTTPClient = .shared) async throws -> CatalogCoin {
        guard !id.hasPrefix(paprikaPrefix), let symbol, let name else { return try await coin(id: id, client: client) }
        let read = await sources(id: id, symbol: symbol, name: name, client: client)
        let base = read.gecko
        let reserve = read.paprika.map { found in
            CatalogCoin(id: found.id, symbol: found.symbol, name: found.name,
                        networks: found.networks.map { network in var marked = network; marked.byName = true; return marked },
                        hasNotice: found.hasNotice)
        }
        guard let first = base ?? reserve else { throw HTTPClient.Failure.offline }
        let joined = reserve.map { first.merged(with: $0, addingNetworks: true) } ?? first
        return CatalogCoin(id: id, symbol: joined.symbol, name: joined.name, networks: joined.networks, hasNotice: base?.hasNotice ?? false)
    }

    /// As duas leituras de `coinAllNetworks`, sem juntar: o CoinGecko pelo id e o CoinPaprika pelo mesmo simbolo e nome, ao
    /// mesmo tempo. Cada uma e nil quando nao responde. Vai as fontes so o id da moeda e o simbolo dela, nunca um endereco.
    /// `answered` separa a fonte fora do ar (ou com limite) do CoinPaprika que respondeu sem a moeda.
    public static func sources(id: String, symbol: String, name: String, client: HTTPClient = .shared) async -> CoinSources {
        guard !id.hasPrefix(paprikaPrefix) else { return CoinSources(gecko: nil, paprika: nil, answered: false) }
        async let geckoCoin = try? coin(id: id, client: client)
        var reserve: CatalogCoin?
        var reserveAnswered = false
        var several: Set<String> = []
        do {
            if let match = try await paprikaMatch(symbol: symbol, name: name, client: client) {
                let data = try await client.get(paprika.appendingPathComponent("coins/\(match)"), timeout: 10)
                reserve = try parsePaprikaCoin(data, id: paprikaPrefix + match, acceptAs: id)
                several = paprikaSeveral(data)
            }
            reserveAnswered = true
        } catch {}
        let base = await geckoCoin
        return CoinSources(gecko: base, paprika: reserve, answered: base != nil && reserveAnswered, paprikaSeveral: several)
    }

    /// O id do CoinPaprika da moeda de mesmo simbolo e mesmo nome (sem acento e sem caixa).
    static func paprikaMatch(symbol: String, name: String, client: HTTPClient) async throws -> String? {
        var reserve = URLComponents(url: paprika.appendingPathComponent("search/"), resolvingAgainstBaseURL: false)!
        reserve.queryItems = [URLQueryItem(name: "q", value: symbol), URLQueryItem(name: "c", value: "currencies"), URLQueryItem(name: "limit", value: "20")]
        guard let url = reserve.url else { return nil }
        struct Response: Decodable {
            struct Coin: Decodable { let id: String; let name: String; let symbol: String; let is_active: Bool? }
            let currencies: [Coin]?
        }
        let response = try JSONDecoder().decode(Response.self, from: try await client.get(url, timeout: 10))
        func fold(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        return response.currencies?.first { coin in
            coin.is_active != false && isValidID(coin.id) && fold(coin.symbol) == fold(symbol) && fold(coin.name) == fold(name)
        }?.id
    }

    /// O id vai no caminho da URL: so letras minusculas, digitos e hifen.
    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 120
            && id.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    // MARK: Leitura

    static func parseSearch(_ data: Data) throws -> [CoinSearchResult] {
        struct Response: Decodable {
            struct Coin: Decodable {
                let id: String
                let name: String
                let symbol: String
                let market_cap_rank: Int?
                let thumb: String?
            }
            let coins: [Coin]
        }
        let response: Response
        do { response = try JSONDecoder().decode(Response.self, from: data) } catch { throw HTTPClient.Failure.decoding("busca") }
        var seen = Set<String>()
        return response.coins.prefix(60).compactMap { coin -> CoinSearchResult? in
            guard isValidID(coin.id), seen.insert(coin.id).inserted,
                  let (symbol, name) = acceptable(id: coin.id, symbol: coin.symbol, name: coin.name)
            else { return nil }
            // A busca so da a miniatura de 25 px (`thumb`): a logo e a grande, como a lista de tokens faz (`TokenListScan.logo`).
            // Guardada pelo id da moeda, a pequena ficava borrada em todo lugar (29/11/2026).
            let image = coin.thumb.flatMap(URL.init(string:)).map(ImageLoader.largeVariant).flatMap { ImageLoader.isAllowed($0) ? $0 : nil }
            return CoinSearchResult(id: coin.id, symbol: symbol, name: name, rank: coin.market_cap_rank, image: image)
        }
    }

    static func parseCoin(_ data: Data, id: String) throws -> CatalogCoin {
        struct Response: Decodable {
            let id: String
            let symbol: String
            let name: String
            let platforms: [String: String?]?
            let public_notice: String?
            let preview_listing: Bool?
        }
        let response: Response
        do { response = try JSONDecoder().decode(Response.self, from: data) } catch { throw HTTPClient.Failure.decoding("moeda") }
        guard response.id == id, let (symbol, name) = acceptable(id: id, symbol: response.symbol, name: response.name) else {
            throw HTTPClient.Failure.decoding("moeda")
        }
        let order = Dictionary(Chain.all.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var networks: [CatalogCoin.Network] = []
        for (platform, contract) in (response.platforms ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let contract, let chain = chains[platform], let shaped = shape(contract, chain: chain),
                  !listedContracts.contains("\(chain.id):\(shaped)"), !networks.contains(where: { $0.chainID == chain.id })
            else { continue }
            networks.append(.init(chainID: chain.id, contract: shaped))
        }
        networks.sort { (order[$0.chainID] ?? .max) < (order[$1.chainID] ?? .max) }
        let notice = !(response.public_notice ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || response.preview_listing == true
        return CatalogCoin(id: id, symbol: symbol, name: name, networks: networks, hasNotice: notice)
    }

    static func parsePaprikaSearch(_ data: Data) throws -> [CoinSearchResult] {
        struct Response: Decodable {
            struct Coin: Decodable {
                let id: String
                let name: String
                let symbol: String
                let rank: Int?
                let is_active: Bool?
            }
            let currencies: [Coin]?
        }
        let response: Response
        do { response = try JSONDecoder().decode(Response.self, from: data) } catch { throw HTTPClient.Failure.decoding("busca") }
        var seen = Set<String>()
        return (response.currencies ?? []).prefix(60).compactMap { coin -> CoinSearchResult? in
            let id = paprikaPrefix + coin.id
            guard coin.is_active != false, isValidID(coin.id), seen.insert(id).inserted,
                  let (symbol, name) = acceptable(id: id, symbol: coin.symbol, name: coin.name)
            else { return nil }
            return CoinSearchResult(id: id, symbol: symbol, name: name, rank: coin.rank.flatMap { $0 > 0 ? $0 : nil }, image: nil)
        }
    }

    /// `acceptAs`: o id do CoinGecko da moeda, quando ela ja e conhecida por ele (o simbolo
    /// protegido vale com o id da lista).
    static func parsePaprikaCoin(_ data: Data, id: String, acceptAs: String? = nil) throws -> CatalogCoin {
        struct Response: Decodable {
            struct Contract: Decodable {
                let contract: String
                let platform: String
            }
            let id: String
            let symbol: String
            let name: String
            let contracts: [Contract]?
        }
        let response: Response
        do { response = try JSONDecoder().decode(Response.self, from: data) } catch { throw HTTPClient.Failure.decoding("moeda") }
        guard paprikaPrefix + response.id == id, let (symbol, name) = acceptable(id: acceptAs ?? id, symbol: response.symbol, name: response.name) else {
            throw HTTPClient.Failure.decoding("moeda")
        }
        let order = Dictionary(Chain.all.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var networks: [CatalogCoin.Network] = []
        for item in response.contracts ?? [] {
            guard let chain = paprikaChains[item.platform], let shaped = shape(item.contract, chain: chain),
                  !listedContracts.contains("\(chain.id):\(shaped)"), !networks.contains(where: { $0.chainID == chain.id })
            else { continue }
            networks.append(.init(chainID: chain.id, contract: shaped))
        }
        networks.sort { (order[$0.chainID] ?? .max) < (order[$1.chainID] ?? .max) }
        return CatalogCoin(id: id, symbol: symbol, name: name, networks: networks, hasNotice: false)
    }

    /// As redes em que a moeda do CoinPaprika lista mais de um contrato diferente (no formato da rede, minusculo na EVM),
    /// contando tambem o da lista verificada: `parsePaprikaCoin` guarda so o primeiro de cada rede, e a conferencia do toque
    /// nao escolhe entre eles (10/12/2026).
    static func paprikaSeveral(_ data: Data) -> Set<String> {
        struct Response: Decodable {
            struct Contract: Decodable { let contract: String; let platform: String }
            let contracts: [Contract]?
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else { return [] }
        var seen: [String: Set<String>] = [:]
        for item in response.contracts ?? [] {
            guard let chain = paprikaChains[item.platform], let shaped = shape(item.contract, chain: chain) else { continue }
            seen[chain.id, default: []].insert(chain.family == .evm ? shaped.lowercased() : shaped)
        }
        return Set(seen.filter { $0.value.count > 1 }.keys)
    }

    /// A plataforma do CoinPaprika de cada rede, como os contratos da moeda dizem. A da BNB
    /// aparece como "bnb-bnb" nos contratos e "bnb-binance-coin" na lista de contratos: as
    /// duas valem.
    static let paprikaChains: [String: Chain] = {
        var out: [String: Chain] = [:]
        for (chainID, platform) in MarketService.tokenPlatforms {
            guard let reserve = platform.paprika, let chain = Chain.find(chainID), CustomToken.supports(chain), !CustomToken.usesIssuer(chain) else { continue }
            out[reserve] = chain
        }
        if let bnb = Chain.find("bnb") { out["bnb-bnb"] = bnb }
        return out
    }()

    /// Simbolo e nome limpos, ou nil: texto com link, isca ou caractere escondido, ou
    /// simbolo protegido com id fora da lista.
    static func acceptable(id: String, symbol rawSymbol: String, name rawName: String) -> (String, String)? {
        let symbol = TokenSafety.clean(rawSymbol.uppercased(), limit: TokenSafety.symbolLimit)
        let name = TokenSafety.clean(rawName, limit: TokenSafety.nameLimit)
        guard !symbol.isEmpty, !name.isEmpty, TokenSafety.textReasons(symbol: rawSymbol, name: rawName).isEmpty else { return nil }
        guard listedIDs.contains(id) || issuerIDs.contains(id) || !(TokenSafety.isProtectedAnywhere(symbol) || TokenSafety.isListedVariant(symbol))
        else { return nil }
        return (symbol, name)
    }

    /// Ids do CoinGecko do proprio emissor cujo simbolo passou a ser protegido em 01/12/2026 (USDT0 e XAUT0, A2), mas
    /// que a lista guarda com outro id (o USDT0 como "tether", o XAUt0 como "tether-gold"): sem eles, a busca sumia com
    /// o USDT0 e o XAUt0 de verdade. O id e unico no CoinGecko, entao um token falso com o mesmo simbolo continua fora.
    /// Desde 02/12/2026 o XAUT0 so e imitacao nas redes em que a lista tem o XAUT (`TokenSafety.listedVariants`), mas a
    /// busca continua so com o id do emissor (`TokenSafety.isListedVariant`): ela oferece a moeda em todas as redes.
    static let issuerIDs: Set<String> = ["usdt0", "tether-gold-tokens"]

    static let listedIDs = Set(TokenRegistry.tokens.compactMap(\.coingeckoID) + Chain.all.map(\.coingeckoID))

    /// A moeda que nunca entra por contrato em outra rede: a nativa de uma rede (o BNB antigo na Ethereum, o TON embrulhado
    /// na BNB Chain seriam outra coisa com o mesmo nome) e a stablecoin da lista (o simbolo dela e protegido em toda rede).
    /// Essas vao pela Ponte. A mesma regra da troca (`TradeCatalog.staysHome`) e das versoes de ponte da lista embarcada
    /// (`CoinList.bridgeParents`, 15/12/2026).
    public static func staysHome(_ coinID: String) -> Bool {
        Chain.all.contains { $0.coingeckoID == coinID } || TokenRegistry.tokens.contains { $0.coingeckoID == coinID && $0.isStablecoin }
    }

    /// A plataforma do CoinGecko de cada rede que recebe token por endereco.
    static let chains: [String: Chain] = {
        var out: [String: Chain] = [:]
        for (chainID, platform) in MarketService.tokenPlatforms {
            guard let chain = Chain.find(chainID), CustomToken.supports(chain), !CustomToken.usesIssuer(chain) else { continue }
            out[platform.gecko] = chain
        }
        return out
    }()

    /// Os contratos da lista conferida, como "rede:contrato" (minusculo na EVM).
    static let listedContracts: Set<String> = Set(TokenRegistry.tokens.compactMap { token -> String? in
        guard case .token(let contract) = token.kind, let chain = Chain.find(token.chainID) else { return nil }
        return "\(token.chainID):\(chain.family == .evm ? contract.lowercased() : contract)"
    })

    static let base58 = Set("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
    static let base64url = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
    static let hex = Set("0123456789abcdef")

    /// O formato do contrato na rede, sem checksum.
    static func shape(_ raw: String, chain: Chain) -> String? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        switch chain.family {
        case .evm:
            let lower = text.lowercased()
            guard lower.count == 42, lower.hasPrefix("0x") else { return nil }
            let body = lower.dropFirst(2)
            guard body.allSatisfy(hex.contains), body.contains(where: { $0 != "0" }) else { return nil }
            return lower
        case .solana:
            return (32...44).contains(text.count) && text.allSatisfy(base58.contains) ? text : nil
        case .tron:
            return text.count == 34 && text.hasPrefix("T") && text.allSatisfy(base58.contains) ? text : nil
        case .ton:
            if text.count == 48, text.allSatisfy(base64url.contains) { return text }
            if text.count == 66, text.hasPrefix("0:"), text.dropFirst(2).lowercased().allSatisfy(hex.contains) { return text }
            return nil
        default:
            return nil
        }
    }
}
