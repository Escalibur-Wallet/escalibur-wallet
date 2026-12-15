import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// A busca de qualquer moeda na escolha do que comprar (pedido do dono, 06/11/2026: como a busca de Receber), com a mesma
/// regra nos dois apps (`TradeCatalogLookup` no iPhone, "receber.redesDaTroca" no Android):
///
/// - Moeda da lista verificada (a nativa de uma rede, ou um token da lista, pelo id do CoinGecko): so as formas
///   verificadas, prontas para a troca. Os contratos de fora da lista da mesma moeda (o BNB antigo na Ethereum, o TON
///   embrulhado na BNB Chain) nao entram: seriam outra coisa com o mesmo nome.
/// - Moeda fora da lista: so com a leitura de agora (`live`), que traz o aviso do CoinGecko e o contrato atual. Ficam de
///   fora a rede achada no CoinPaprika so pelo nome (`byName`), e a rede em que a lista embarcada (`local`) tem outro
///   contrato (a moeda mudou de contrato depois desta versao). Cada contrato passa pela validacao da moeda custom; a ja
///   salva vai direto, a nova passa antes pelo Adicionar moeda, que le nome, simbolo e casas na propria rede.
///
/// (revisao de seguranca de 06/11/2026)
///
/// A busca na rede da venda (`onChain`, bug do dono de 10/12/2026: USDT na BEP-20, busca "Shiba", so aparecia a SHIB da
/// Ethereum) e outra porta, mais estreita: a moeda aparece na rede da troca, ainda fora da lista, so com as DUAS fontes de
/// agora concordando no contrato daquela rede. Ela entra pelo mesmo caminho da moeda nova acima (Adicionar moeda, que le
/// nome, simbolo e casas na propria rede; na revisao, o cartao do contrato e a simulacao da venda).
///
/// E a trava de 06/11/2026 continua inteira (revisao de privacidade de 10/12/2026): texto que combina com qualquer moeda
/// local nao sai do aparelho sem o toque em "Buscar ... em todas as moedas". A moeda que a carteira tem so em OUTRA rede e
/// achada na rede da venda sem rede nenhuma, pela lista do CoinGecko que vai dentro do app (`nearby`), e a leitura nas duas
/// fontes so sai no toque nessa linha (`TradeChainSearch.confirm`), antes de qualquer coisa entrar.
public enum TradeCatalog {
    public struct Option: Sendable, Hashable, Identifiable {
        public let asset: Asset
        /// Da lista verificada ou ja adicionada: vai direto para a troca. Senao, passa antes pelo Adicionar moeda.
        public let ready: Bool
        public let verified: Bool
        public var id: String { asset.id }
    }

    /// A moeda e da lista verificada (a nativa de alguma rede, ou um token da lista), em qualquer rede, com troca aqui ou
    /// nao: so as formas verificadas valem, e o contrato de fora da lista dela nunca e oferecido.
    public static func isListed(_ coinID: String) -> Bool {
        Chain.all.contains { $0.coingeckoID == coinID } || TokenRegistry.tokens.contains { $0.coingeckoID == coinID }
    }

    /// A leitura de agora vale para comprar fora da lista: veio do CoinGecko (o id dele, e nao so redes achadas no
    /// CoinPaprika pelo nome), com o aviso e o contrato atual. A moeda achada so no CoinPaprika (`paprika:`) nao tem nem um
    /// nem outro.
    public static func confirmed(coinID: String, live: CatalogCoin?) -> Bool {
        guard let live, !coinID.hasPrefix(CoinCatalog.paprikaPrefix) else { return false }
        return live.networks.isEmpty || live.networks.contains { $0.byName != true }
    }

    /// Onde a troca compra moeda fora da lista: EVM e Solana, com motor (o `TradeAccess` do iPhone, o `permite` do Android).
    public static func takesUnlisted(_ chain: Chain) -> Bool {
        (chain.family == .evm || chain.family == .solana) && TradeEngines.engine(for: chain) != nil
    }

    /// As opcoes de compra. `chains`: as redes da troca com conta nesta carteira. `custom`: as moedas custom salvas.
    /// `exclude`: o ativo do outro lado. Sem a leitura de agora confirmada (`confirmed`), so as verificadas.
    public static func options(coinID: String, local: CatalogCoin?, live: CatalogCoin?, chains: [Chain], custom: [Asset],
                               exclude: String?) -> [Option] {
        let listed = chains.filter { TradeEngines.engine(for: $0) != nil }.flatMap { chain -> [Option] in
            var found: [Asset] = chain.coingeckoID == coinID ? [.native(chain)] : []
            found += TokenRegistry.tokens.filter { $0.chainID == chain.id && $0.coingeckoID == coinID }
            return found.map { Option(asset: $0, ready: true, verified: true) }
        }
        guard !isListed(coinID) else { return unique(listed, exclude: exclude) }
        guard let live, confirmed(coinID: coinID, live: live) else { return [] }
        let open = Set(chains.filter(takesUnlisted).map(\.id))
        let priceID = coinID.hasPrefix(CoinCatalog.paprikaPrefix) ? nil : coinID
        var options: [Option] = []
        for network in live.networks where network.byName != true && open.contains(network.chainID) {
            guard let chain = network.chain else { continue }
            if let old = local?.networks.first(where: { $0.chainID == network.chainID }), !same(old.contract, network.contract, chain) { continue }
            let kind: Asset.Kind
            do {
                kind = try CustomToken.kind(chain: chain, address: network.contract)
            } catch CustomToken.Problem.alreadyListed(let asset) {
                options.append(Option(asset: asset, ready: true, verified: true))
                continue
            } catch {
                continue
            }
            let asset = Asset(chainID: chain.id, kind: kind, symbol: live.symbol, name: live.name, decimals: 0,
                              coingeckoID: priceID, isStablecoin: false, origin: .discovered)
            if let saved = saved(asset, custom: custom) {
                options.append(Option(asset: saved, ready: true, verified: false))
            } else {
                options.append(Option(asset: asset, ready: false, verified: false))
            }
        }
        return unique(options, exclude: exclude)
    }

    /// A custom salva com o mesmo contrato na mesma rede (na EVM, sem olhar a caixa).
    public static func saved(_ asset: Asset, custom: [Asset]) -> Asset? {
        guard let chain = asset.chain, let reference = CustomToken.reference(asset.kind) else { return nil }
        return custom.first { token in
            guard token.chainID == chain.id, let stored = CustomToken.reference(token.kind) else { return false }
            return same(stored, reference, chain)
        }
    }

    static func same(_ a: String, _ b: String, _ chain: Chain) -> Bool {
        chain.family == .evm ? a.lowercased() == b.lowercased() : a == b
    }

    static func unique(_ options: [Option], exclude: String?) -> [Option] {
        var seen = Set<String>()
        return options.filter { $0.id != exclude && seen.insert($0.id).inserted }
    }
}

// MARK: A busca na rede da venda (10/12/2026)

extension TradeCatalog {
    /// Uma moeda da busca achada na rede da venda: o id do CoinGecko dela e a opcao de compra.
    public struct OnChainFind: Sendable, Hashable, Identifiable {
        public let coinID: String
        public let option: Option
        /// O contrato esta ligado a ESTA moeda por um fato mais forte que a concordancia das duas fontes (pentest de 15/12/2026,
        /// D1): o CoinGecko de agora lista o contrato na propria moeda, ou a lista embarcada o tem na propria moeda ou numa
        /// versao de ponte oficial dela (`CoinList.ties`, com as pontes da regra de `CoinList.bridgeParents` desde 15/12/2026,
        /// pedido do dono). A moeda de mesmo simbolo qualquer da lista embarcada (que inclui a copia) confirma o contrato para
        /// a compra, mas nao empresta a logo: ali o CoinPaprika sozinho escolheria o contrato.
        public let logoTrusted: Bool
        public var id: String { option.id }
        /// A moeda que pode emprestar a logo embarcada a este contrato (`TokenLogoPolicy`), so com `logoTrusted`.
        public var logoCoinID: String? { logoTrusted ? coinID : nil }

        public init(coinID: String, option: Option, logoTrusted: Bool = false) {
            self.coinID = coinID
            self.option = option
            self.logoTrusted = logoTrusted
        }
    }

    /// Onde a busca na rede da venda oferece moeda fora da lista: EVM com motor. Na Solana a troca so VENDE token fora da
    /// lista (pentest final, C7), como o `TradeAccess.supportsUnlisted(_, buying: true)` do iPhone e o `compraFora` do Android.
    public static func buysUnlisted(_ chain: Chain) -> Bool {
        chain.family == .evm && TradeEngines.engine(for: chain) != nil
    }

    /// A moeda que nunca entra por contrato em outra rede: a nativa de uma rede (o BNB antigo na Ethereum, o TON embrulhado
    /// na BNB Chain seriam outra coisa com o mesmo nome) e a stablecoin da lista (o simbolo dela e protegido em toda rede).
    /// Essas vao pela Ponte. A regra fica em `CoinCatalog.staysHome`, a mesma das versoes de ponte da lista embarcada
    /// (`CoinList.bridgeParents`, 15/12/2026).
    static func staysHome(_ coinID: String) -> Bool {
        CoinCatalog.staysHome(coinID)
    }

    /// As moedas da busca que valem a leitura nas duas fontes: as de simbolo ou nome igual ao texto, na ordem da busca, ou so a
    /// primeira quando nenhuma e igual; no maximo `limit`. Cada uma custa tres pedidos (o CoinGecko e o CoinPaprika limitam
    /// por IP). Fora: a achada so no CoinPaprika (sem o id do CoinGecko), a que fica em casa e a que a lista ja tem nesta rede.
    public static func candidates(_ results: [CoinSearchResult], query: String, chain: Chain, limit: Int = 3) -> [CoinSearchResult] {
        func fold(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        let text = fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard text.count >= 2 else { return [] }
        let eligible = results.filter { result in
            !result.id.hasPrefix(CoinCatalog.paprikaPrefix) && !staysHome(result.id)
                && !TokenRegistry.tokens.contains { $0.chainID == chain.id && $0.coingeckoID == result.id }
        }
        let exact = eligible.filter { fold($0.symbol) == text || fold($0.name) == text }
        return Array((exact.isEmpty ? Array(eligible.prefix(1)) : exact).prefix(limit))
    }

    /// A moeda `coinID` nesta rede, fora da lista, ou nil. So com as duas leituras de agora concordando no contrato DESTA
    /// rede (nunca uma fonte so):
    ///
    /// - o CoinPaprika (a mesma moeda, pelo simbolo e nome) lista um contrato aqui;
    /// - o CoinGecko o confirma: na propria moeda, ou, quando ela nao tem esta rede no CoinGecko de agora nem na lista de
    ///   dentro do app, numa moeda com o mesmo simbolo e exatamente esse contrato na lista do CoinGecko de dentro do app (a
    ///   versao de ponte que ele lista a parte, como a Binance-Peg SHIB). Um contrato diferente em qualquer das duas: nil.
    ///
    /// E as travas da compra fora da lista: o CoinGecko de agora respondeu (sem ele, nem o aviso de golpe) e sem aviso
    /// publicado, a validacao da moeda custom, nada que imite um simbolo ou nome protegido nesta rede, e a moeda ja salva
    /// vai direto. A de fora entra com o preco pelo id so quando o proprio CoinGecko lista o contrato nela.
    public static func onChain(coinID: String, chain: Chain, sources: CoinSources, local: CatalogCoin?, list: CoinList?,
                               custom: [Asset], exclude: String?) -> Option? {
        onChainFind(coinID: coinID, chain: chain, sources: sources, local: local, list: list, custom: custom, exclude: exclude)?.option
    }

    /// O mesmo que `onChain`, com o fato que deixa a logo da moeda neste contrato (`OnChainFind.logoTrusted`, pentest de
    /// 15/12/2026, D1): o CoinGecko de agora lista o contrato na propria moeda (`geckoHere`), ou a lista embarcada liga o
    /// contrato a ela (`CoinList.ties`: a propria moeda ou uma versao de ponte oficial dela). A confirmacao pela moeda de mesmo
    /// simbolo qualquer (`geckoLists`) segue valendo para a compra, sem a logo.
    public static func onChainFind(coinID: String, chain: Chain, sources: CoinSources, local: CatalogCoin?, list: CoinList?,
                                   custom: [Asset], exclude: String?) -> OnChainFind? {
        guard buysUnlisted(chain), !coinID.hasPrefix(CoinCatalog.paprikaPrefix), !staysHome(coinID),
              !TokenRegistry.tokens.contains(where: { $0.chainID == chain.id && $0.coingeckoID == coinID })
        else { return nil }
        // Dois contratos diferentes do CoinPaprika nesta rede: nenhum entra (a mesma regra do toque, `confirm`; 10/12/2026).
        // Antes o primeiro da resposta valia, e a ordem da resposta escolhia o contrato.
        guard !sources.paprikaSeveral.contains(chain.id) else { return nil }
        guard let gecko = sources.gecko, gecko.id == coinID, !gecko.hasNotice, let paprika = sources.paprika,
              let reserve = paprika.networks.first(where: { $0.chainID == chain.id })
        else { return nil }
        let contract = reserve.contract
        let geckoHere = gecko.networks.first { $0.chainID == chain.id }
        let localHere = local?.networks.first { $0.chainID == chain.id }
        let agrees: Bool
        if let geckoHere {
            agrees = same(geckoHere.contract, contract, chain)
        } else if localHere != nil {
            // A lista de dentro do app tinha a moeda nesta rede e o CoinGecko de agora nao tem mais: nada.
            agrees = false
        } else {
            agrees = list?.geckoLists(contract: contract, chain: chain, symbol: gecko.symbol) == true
        }
        guard agrees else { return nil }
        let logoTrusted = geckoHere != nil || list?.ties(contract: contract, chain: chain, to: coinID) == true
        // A lista de dentro do app com outro contrato nesta rede: a moeda mudou de contrato depois desta versao.
        if let localHere, !same(localHere.contract, contract, chain) { return nil }
        guard let kind = try? CustomToken.kind(chain: chain, address: contract),
              !TokenSafety.imitates(symbol: gecko.symbol, name: gecko.name, chainID: chain.id, kind: kind)
        else { return nil }
        let asset = Asset(chainID: chain.id, kind: kind, symbol: gecko.symbol, name: gecko.name, decimals: 0,
                          coingeckoID: geckoHere != nil ? coinID : nil, isStablecoin: false, origin: .discovered)
        if let saved = saved(asset, custom: custom) {
            return saved.id == exclude ? nil
                : OnChainFind(coinID: coinID, option: Option(asset: saved, ready: true, verified: false), logoTrusted: logoTrusted)
        }
        return asset.id == exclude ? nil
            : OnChainFind(coinID: coinID, option: Option(asset: asset, ready: false, verified: false), logoTrusted: logoTrusted)
    }
}

// MARK: A moeda da carteira em outra rede, achada na rede da venda sem rede (revisao de privacidade, 10/12/2026)

extension TradeCatalog {
    /// Uma moeda que a carteira tem em outra rede, achada na rede da venda so pela lista do CoinGecko que vai dentro do app.
    /// Nada saiu do aparelho para acha-la. A linha mostra so a moeda e a rede ("Shiba Inu · BNB Chain"), com o selo de nao
    /// verificada, sem logo baixada (so a do pacote, `logoID`) e sem preco; nada entra antes da leitura nas duas fontes no toque
    /// (`TradeChainSearch.confirm`), e nunca so pela lista de dentro.
    public struct Suggestion: Sendable, Hashable, Identifiable {
        public let coinID: String
        /// Simbolo e nome da moeda na lista de dentro: o que a linha mostra e o que a leitura do toque leva (o CoinPaprika
        /// acha pelos dois).
        public let symbol: String
        public let name: String
        public let chainID: String
        /// Os contratos que a lista de dentro tem nesta rede para a moeda e para as de mesmo simbolo, ja sem os que nao podem
        /// entrar (fora do formato, ja cadastrados na lista verificada, o do outro lado da troca), em ordem, minusculos na EVM.
        /// O toque so aceita um destes.
        public let candidates: [String]
        public var id: String { "\(chainID):\(coinID)" }
        public var chain: Chain? { Chain.find(chainID) }
        /// O contrato quando a lista de dentro tem um so; nil quando ha mais de um (a SHIB na BNB Chain: a Binance-Peg e a da
        /// Wormhole), e o toque escolhe pelo CoinPaprika, so entre estes.
        public var contract: String? { candidates.count == 1 ? candidates.first : nil }

        /// O id da moeda cuja logo do PACOTE esta linha mostra antes da conferencia do toque, ou nil (as letras). Pedido do dono
        /// de 15/12/2026 (a logo tinha sumido de novo da "Shiba Inu · BNB Chain"): a logo da moeda sugerida, com qualquer
        /// numero de contratos candidatos. A linha sugere a MOEDA, e nome e logo vem os dois da lista confiavel que vai dentro
        /// do app; nenhum contrato foi escolhido nem aparece ainda, nada e baixado antes do toque (so a logo do pacote: a tela
        /// confere o arquivo e nunca baixa por ela), o selo de nao verificada e as frases continuam, e o contrato so entra
        /// depois do toque, pela conferencia nas duas fontes (`TradeChainSearch.confirm`, a regra de `TradeCatalog.onChain`).
        /// A linha achada depois do toque segue a regra forte (`OnChainFind.logoCoinID`). Continuam as travas de
        /// `TokenLogoPolicy` em cada candidato: alto risco no leitor de contrato e `TokenSafety.reasons` (imitacao, link, isca,
        /// caractere escondido) dao as letras. Antes (pentest de 15/12/2026, D1) so com UM candidato que a lista embarcada
        /// reconhecia como a moeda, e a SHIB na BNB Chain (a Binance-Peg e a da Wormhole) voltava para as letras.
        /// E TODO candidato tem de estar ligado a moeda pela lista embarcada (`CoinList.ties`: a propria moeda ou uma versao de
        /// ponte oficial dela, com exatamente este contrato nesta rede); um so que nao esteja (a copia de mesmo simbolo, como a
        /// "SHIBA ON BASE", ou a ponte sem lastro, como a da Multichain) da as letras, mesmo ao lado de um ligado (pentest de
        /// fechamento de 15/12/2026, M1: a linha emprestava a logo da moeda a um contrato parecido). A SHIB na BNB Chain (a
        /// Binance-Peg e a da Wormhole, as duas pontes oficiais) e a UNI na Linea continuam com a logo.
        public func logoID(list: CoinList?, memory: ContractReadingMemory = .session) -> String? {
            // `coin(id:)` confere o id (so o formato do CoinGecko) e o nome e simbolo da moeda na lista embarcada.
            guard let list, let chain, !candidates.isEmpty, !CoinCatalog.staysHome(coinID), list.coin(id: coinID) != nil
            else { return nil }
            for contract in candidates {
                guard list.ties(contract: contract, chain: chain, to: coinID) else { return nil }
                guard let kind = try? CustomToken.kind(chain: chain, address: contract) else { return nil }
                let asset = Asset(chainID: chainID, kind: kind, symbol: symbol, name: name, decimals: 0, coingeckoID: nil,
                                  isStablecoin: false, origin: .discovered)
                guard TokenLogoPolicy.allows(asset, memory: memory) else { return nil }
            }
            return coinID
        }
    }

    /// As moedas de `local` (o que a carteira tem nas outras redes, como a tela mostra) que combinam com o texto e existem
    /// na rede da venda pela lista de dentro, na ordem de `local`, uma por moeda. Sem rede nenhuma: nao recebe cliente HTTP.
    public static func nearby(_ local: [Asset], query: String, chain: Chain, list: CoinList?, custom: [Asset],
                              exclude: String?) -> [Suggestion] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2, buysUnlisted(chain), let list else { return [] }
        func matches(_ asset: Asset) -> Bool {
            [asset.symbol, asset.name].contains { $0.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
        var seen = Set<String>()
        return local.compactMap { asset -> Suggestion? in
            guard asset.chainID != chain.id, matches(asset),
                  // Da lista verificada, o id dela; fora da lista, so o id que a lista de dentro confirma pelo contrato.
                  let coinID = asset.origin == nil ? asset.coingeckoID : list.coinID(for: asset),
                  seen.insert(coinID).inserted
            else { return nil }
            return nearby(coinID: coinID, chain: chain, list: list, custom: custom, exclude: exclude)
        }
    }

    /// A moeda `coinID` na rede da venda pela lista de dentro, ou nil. Os candidatos sao os contratos que a lista tem nesta
    /// rede para ela e para as moedas de mesmo simbolo (a propria moeda com contrato aqui, ou a versao de ponte, como a
    /// `binance-peg-shib`), um ou mais. E as travas de `onChain` que nao dependem de rede: onde a troca compra fora da lista,
    /// a nativa e a stablecoin ficam em casa, a moeda que a lista verificada ja tem nesta rede nao volta, cada candidato passa
    /// pela validacao da moeda custom (o contrato da lista verificada fica de fora), nada que imite um simbolo ou nome
    /// protegido nesta rede, e o ativo do outro lado da troca sai dos candidatos. Ja cadastrada nesta rede como moeda custom
    /// (um dos candidatos salvo): nada, porque ela ja aparece na folha e vai direto.
    public static func nearby(coinID: String, chain: Chain, list: CoinList?, custom: [Asset], exclude: String?) -> Suggestion? {
        guard buysUnlisted(chain), !coinID.hasPrefix(CoinCatalog.paprikaPrefix), !staysHome(coinID),
              !TokenRegistry.tokens.contains(where: { $0.chainID == chain.id && $0.coingeckoID == coinID }),
              let list, let coin = list.coin(id: coinID)
        else { return nil }
        var candidates: [String] = []
        for contract in list.contracts(on: chain, id: coinID, symbol: coin.symbol).sorted() {
            // Ja cadastrada na lista verificada (`alreadyListed`) ou fora do formato: fora.
            guard let kind = try? CustomToken.kind(chain: chain, address: contract),
                  !TokenSafety.imitates(symbol: coin.symbol, name: coin.name, chainID: chain.id, kind: kind)
            else { continue }
            let asset = Asset(chainID: chain.id, kind: kind, symbol: coin.symbol, name: coin.name, decimals: 0,
                              coingeckoID: nil, isStablecoin: false, origin: .discovered)
            if saved(asset, custom: custom) != nil { return nil }
            if let exclude, same(exclude, asset.id, chain) { continue }
            candidates.append(contract)
        }
        guard !candidates.isEmpty else { return nil }
        return Suggestion(coinID: coinID, symbol: coin.symbol, name: coin.name, chainID: chain.id, candidates: candidates)
    }
}

/// A busca na rede da venda nas duas fontes, para os dois apps (o `TokenPickerSheet` do iPhone e o "receber.naRedeDaTroca"
/// do Android). `find` recebe os resultados da busca de sempre, que so sai quando nada local combina com o texto ou com o
/// toque em "Buscar ... em todas as moedas" (a trava de 06/11/2026), e le, de cada candidata, so o id no CoinGecko e o
/// simbolo no CoinPaprika: nunca um endereco do dono. `confirm` faz a mesma leitura so no toque na moeda achada sem rede
/// (`TradeCatalog.nearby`). As leituras ficam na memoria (completas por 15 min, incompletas por 1 min, para o limite por IP
/// das fontes nao virar uma rajada), e a tarefa cancelada nao guarda nada.
public actor TradeChainSearch {
    public static let shared = TradeChainSearch()

    struct Entry {
        let at: Date
        let sources: CoinSources
    }

    private var cache: [String: Entry] = [:]
    private let now: @Sendable () -> Date
    static let fullLife: TimeInterval = 15 * 60
    static let partialLife: TimeInterval = 60

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// As moedas da busca que existem na rede da venda pelas duas fontes, na ordem da busca. Fontes fora: vazio.
    public func find(results: [CoinSearchResult], query: String, chain: Chain, list: CoinList?, custom: [Asset], exclude: String?,
                     client: HTTPClient = .shared) async -> [TradeCatalog.OnChainFind] {
        guard TradeCatalog.buysUnlisted(chain) else { return [] }
        let picked = TradeCatalog.candidates(results, query: query, chain: chain)
        guard !picked.isEmpty else { return [] }
        var read: [String: CoinSources] = [:]
        var missing: [CoinSearchResult] = []
        for result in picked {
            if let entry = cache[result.id], now().timeIntervalSince(entry.at) < Self.life(entry.sources) {
                read[result.id] = entry.sources
            } else {
                missing.append(result)
            }
        }
        let fresh = await withTaskGroup(of: (String, CoinSources).self) { group -> [(String, CoinSources)] in
            for result in missing {
                group.addTask { (result.id, await CoinCatalog.sources(id: result.id, symbol: result.symbol, name: result.name, client: client)) }
            }
            var out: [(String, CoinSources)] = []
            for await item in group { out.append(item) }
            return out
        }
        guard !Task.isCancelled else { return [] }
        let at = now()
        for (id, sources) in fresh {
            read[id] = sources
            cache[id] = Entry(at: at, sources: sources)
        }
        var seen = Set<String>()
        return picked.compactMap { result in
            guard let sources = read[result.id],
                  let found = TradeCatalog.onChainFind(coinID: result.id, chain: chain, sources: sources, local: list?.coin(id: result.id),
                                                       list: list, custom: custom, exclude: exclude),
                  seen.insert(found.id).inserted
            else { return nil }
            return found
        }
    }

    static func life(_ sources: CoinSources) -> TimeInterval {
        sources.gecko != nil && sources.paprika != nil ? fullLife : partialLife
    }

    /// O que a leitura do toque disse da moeda sugerida pela lista de dentro.
    public enum Confirmation: Sendable, Hashable {
        /// As duas fontes confirmam um dos contratos candidatos da lista de dentro: a opcao de `onChain` (a nova passa pelo
        /// Adicionar moeda; a ja salva vai direto).
        case confirmed(TradeCatalog.Option)
        /// As fontes responderam e nao confirmam: discordam, aviso publicado, a moeda nao esta nesta rede nelas, o CoinPaprika
        /// lista mais de um contrato nesta rede, ou o contrato fica fora dos candidatos da lista de dentro. Nada entra.
        case refused
        /// Uma das fontes nao respondeu (fora do ar, limite 429 ou 402): nada entra, nada fica guardado, e o dono pode tentar
        /// de novo.
        case unavailable
    }

    /// No toque na linha de `TradeCatalog.nearby`, a unica porta por onde ela entra. A sugestao e refeita aqui pela lista de
    /// dentro (a guardada pela tela nao decide nada) e a leitura e a de `find`: o id no CoinGecko e o simbolo no CoinPaprika,
    /// nunca um endereco do dono, os mesmos hosts. O contrato:
    ///
    /// 1. e o que o CoinPaprika lista para a moeda NESTA rede, e um so (`CoinSources.paprikaSeveral`): dois ou mais, nada;
    /// 2. esta ENTRE os candidatos da lista de dentro (`Suggestion.candidates`, pelo mesmo `same` de `onChain`): fora, nada;
    /// 3. passa por `TradeCatalog.onChain`, inalterada: o CoinGecko de agora respondeu e sem aviso publicado; se ele lista a
    ///    moeda NESTA rede, com o mesmo contrato; a validacao da moeda custom, `TokenSafety.imitates`, `staysHome`, a ja
    ///    cadastrada e o outro lado da troca.
    ///
    /// Pensado como atacante: um CoinPaprika comprometido (ou alguem no meio, com o pinning furado) so escolhe ENTRE os
    /// contratos que a lista do CoinGecko dentro do app ja tinha, no build, com o mesmo simbolo nesta rede. A lista vem do
    /// pacote do app (`EmbeddedCatalog` no iPhone, `Receber.lista` dos recursos do proprio app no Android), nunca de uma
    /// resposta de rede, e os candidatos sao refeitos dela aqui. Um contrato que nenhuma entrada da lista tem nesta rede nao
    /// entra nem com as duas fontes de agora concordando nele (a regra 2 vem depois de `onChain`, que aceitaria o contrato
    /// novo que o CoinGecko de agora lista). O CoinGecko comprometido sozinho nao escolhe contrato (quem aponta e o
    /// CoinPaprika); os dois juntos continuam presos ao conjunto. O que sobra: a escolha entre candidatos que o CoinGecko
    /// listou com o mesmo simbolo (a Binance-Peg ou a Wormhole, na SHIB da BNB Chain), e por isso a linha e a moeda nova
    /// seguem como nao verificadas, pelo Adicionar moeda (nome, simbolo e casas lidos na rede, o contrato inteiro na tela) e,
    /// na revisao, pelo cartao do contrato e pela simulacao da venda. A leitura completa fica na memoria como a de `find`; a
    /// incompleta nao (o "tente de novo" pergunta de novo).
    public func confirm(_ suggestion: TradeCatalog.Suggestion, chain: Chain, list: CoinList?, custom: [Asset], exclude: String?,
                        client: HTTPClient = .shared) async -> Confirmation {
        await confirm(coinID: suggestion.coinID, chain: chain, list: list, custom: custom, exclude: exclude, client: client)
    }

    /// O mesmo, so pelo id da moeda (o Android manda so ele).
    public func confirm(coinID: String, chain: Chain, list: CoinList?, custom: [Asset], exclude: String?,
                        client: HTTPClient = .shared) async -> Confirmation {
        guard let again = TradeCatalog.nearby(coinID: coinID, chain: chain, list: list, custom: custom, exclude: exclude)
        else { return .refused }
        let sources: CoinSources
        if let entry = cache[again.coinID], entry.sources.answered, now().timeIntervalSince(entry.at) < Self.life(entry.sources) {
            sources = entry.sources
        } else {
            sources = await CoinCatalog.sources(id: again.coinID, symbol: again.symbol, name: again.name, client: client)
            guard !Task.isCancelled else { return .unavailable }
            if sources.answered { cache[again.coinID] = Entry(at: now(), sources: sources) }
        }
        guard sources.answered else { return .unavailable }
        // 1. O CoinPaprika com um contrato so nesta rede.
        guard !sources.paprikaSeveral.contains(chain.id) else { return .refused }
        // 3, depois 2: a regra de `onChain` inteira, e o contrato dela entre os candidatos da lista de dentro.
        guard let option = TradeCatalog.onChain(coinID: again.coinID, chain: chain, sources: sources, local: list?.coin(id: again.coinID),
                                                list: list, custom: custom, exclude: exclude),
              let reference = CustomToken.reference(option.asset.kind),
              again.candidates.contains(where: { TradeCatalog.same($0, reference, chain) })
        else { return .refused }
        return .confirmed(option)
    }
}
