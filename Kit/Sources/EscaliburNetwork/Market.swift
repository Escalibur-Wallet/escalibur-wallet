import EscaliburChains
import EscaliburCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Uma moeda na lista de mercado.
public struct MarketCoin: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    public let symbol: String
    public let name: String
    public let imageURL: URL?
    public let price: Double
    public let change24h: Double?
    public let marketCap: Double?
    public let volume24h: Double?
    public let rank: Int?
    public let sparkline: [Double]

    /// Tambem para a moeda achada na busca do Mercado, fora da lista das maiores: so id, simbolo, nome e logo, e a pagina
    /// dela le preco, grafico e numeros pelo id do CoinGecko, como para as da lista.
    public init(id: String, symbol: String, name: String, imageURL: URL?, price: Double, change24h: Double?,
                marketCap: Double?, volume24h: Double?, rank: Int?, sparkline: [Double]) {
        self.id = id
        self.symbol = symbol
        self.name = name
        self.imageURL = imageURL
        self.price = price
        self.change24h = change24h
        self.marketCap = marketCap
        self.volume24h = volume24h
        self.rank = rank
        self.sparkline = sparkline
    }
}

public struct PricePoint: Sendable, Hashable, Codable {
    public let time: Date
    public let price: Double

    public init(time: Date, price: Double) {
        self.time = time
        self.price = price
    }
}

public struct Quote: Sendable, Hashable, Codable {
    public let price: Double
    public let change24h: Double?

    public init(price: Double, change24h: Double?) {
        self.price = price
        self.change24h = change24h
    }

    /// O mesmo preco em outra moeda, pela razao entre as duas (a variacao em % nao muda).
    public func converted(by factor: Double) -> Quote {
        Quote(price: price * factor, change24h: change24h)
    }
}

/// Uma cotacao com a hora em que a fonte respondeu. Com as fontes fora, `quotes` devolve
/// o ultimo preco bom, que pode ser de horas atras: quem decide alguma coisa pelo preco
/// (a referencia das trocas) precisa da idade dele.
public struct DatedQuote: Sendable, Hashable {
    public let quote: Quote
    public let fetchedAt: Date

    public init(quote: Quote, fetchedAt: Date) {
        self.quote = quote
        self.fetchedAt = fetchedAt
    }
}

/// O preco da pagina de uma moeda (`MarketService.pageQuote`), com a fonte: `fromPool` quando veio da pool de DEX
/// (GeckoTerminal), e a tela diz "Preco de pool de DEX" embaixo dele.
public struct PageQuote: Sendable, Hashable {
    public let quote: Quote
    public let fetchedAt: Date
    public let fromPool: Bool

    public init(quote: Quote, fetchedAt: Date, fromPool: Bool) {
        self.quote = quote
        self.fetchedAt = fetchedAt
        self.fromPool = fromPool
    }
}

public enum ChartRange: String, CaseIterable, Sendable, Identifiable {
    case day, week, month, year, all

    public var id: String { rawValue }

    /// O parametro `days` do CoinGecko.
    var days: String {
        switch self {
        case .day: return "1"
        case .week: return "7"
        case .month: return "30"
        case .year: return "365"
        case .all: return "max"
        }
    }
}

/// De onde veio um dado de mercado: a tela diz a fonte e a hora.
public enum MarketSource: String, Sendable, Codable, Hashable {
    case coingecko = "CoinGecko"
    case coinpaprika = "CoinPaprika"
    case okx = "OKX"
    case geckoTerminal = "GeckoTerminal"
    case kraken = "Kraken"
}

/// A pool de DEX de onde vem o preco de um token que o CoinGecko nao lista.
public struct DexPool: Sendable, Hashable {
    /// O nome do par, como a pool foi criada ("BNBFrog / WBNB"): texto de quem criou o
    /// token, limpo de controle e bidi e com tamanho limitado.
    public let name: String
    public let dex: String
    public let reserveUSD: Double
}

/// O grafico de um token fora da lista: pelo contrato no CoinGecko ou, se ele nao
/// lista, pela pool de DEX com mais liquidez no GeckoTerminal.
public struct TokenChart: Sendable, Hashable {
    public let snapshot: ChartSnapshot
    /// So no preco de DEX: a pool de onde ele vem.
    public let pool: DexPool?
}

/// A lista de mercado com a hora e a fonte.
public struct MarketSnapshot: Sendable, Hashable {
    public let coins: [MarketCoin]
    public let fetchedAt: Date
    public let source: MarketSource
    /// As fontes falharam agora: e o ultimo dado bom, da hora `fetchedAt`.
    public let isStale: Bool
}

/// O historico de preco com a hora e a fonte.
public struct ChartSnapshot: Sendable, Hashable {
    public let points: [PricePoint]
    public let fetchedAt: Date
    public let source: MarketSource
    public let isStale: Bool
}

/// O que a pagina da moeda mostra alem do grafico, como as boas corretoras. Todo campo
/// pode faltar: a fonte nem sempre tem, e a tela mostra so o que veio.
public struct MarketCoinDetails: Sendable, Hashable, Codable {
    public let id: String
    public let currency: String
    public var price: Double?
    public var high24h: Double?
    public var low24h: Double?
    public var allTimeHigh: Double?
    public var allTimeHighDate: Date?
    /// Distancia do preco ate a maxima historica, em %, negativa abaixo dela.
    public var fromAllTimeHigh: Double?
    public var marketCap: Double?
    public var fullyDilutedValuation: Double?
    public var volume24h: Double?
    public var rank: Int?
    public var circulatingSupply: Double?
    public var totalSupply: Double?
    public var maxSupply: Double?
    /// A fonte diz que a emissao nao tem teto (CoinGecko `max_supply_infinite`).
    public var unlimitedSupply: Bool
    /// "Sobre", em texto puro e curto, sem links.
    public var about: String?
    public var aboutInPortuguese: Bool
    public let source: MarketSource
    public let fetchedAt: Date
    public var isStale: Bool
}

/// Precos, lista de mercado, historico e detalhe, com contingencia entre provedores e
/// cache.
///
/// Preco serve para exibir e para checagem de sanidade de cotacao, **nunca** para
/// calcular o minimo garantido de um swap (docs/seguranca.md §5.4). Por isso um
/// provedor de preco mentindo muda um numero na tela, e nada mais.
///
/// Primario: CoinGecko (API publica, que corta o IP com 429 quando a cota acaba).
/// Reserva: CoinPaprika (lista, cotacoes e detalhe, sem chave) e OKX (velas publicas em
/// USDT) para o grafico. Depois de um 429 o CoinGecko fica de fora por um tempo que
/// dobra a cada recusa (1 a 10 min), e as leituras vao direto a reserva.
///
/// Cache: cotacao por moeda vale 30 s (a lista do Mercado tambem preenche), a lista 25
/// s (a tela pede a cada 30 s, so com a aba na frente), o grafico de 24 h 2 min e os
/// outros 10, o detalhe 5 min. Quando as fontes falham, volta o ultimo dado bom, com a
/// hora dele, em vez de nada.
public actor MarketService {
    public static let shared = MarketService()

    private let transport: ReaderTransport
    private let now: @Sendable () -> Date

    private var prices: [String: [String: (at: Date, quote: Quote)]] = [:]
    private var lists: [String: MarketSnapshot] = [:]
    /// A logo de cada moeda que uma lista do CoinGecko ja trouxe. A lista de reserva do
    /// CoinPaprika vem sem logo (e o CDN dele recusa quem nao e navegador): com o CoinGecko
    /// em 429, a lista reusa estas, em vez de mostrar so as iniciais.
    private var knownImages: [String: URL] = [:]

    /// A imagem que a lista de mercado do CoinGecko deu para a moeda `id` (a "large", no host de imagens dele), para quem nao
    /// tem a logo no pacote (o Android). So o que veio da lista: nenhum pedido sai daqui.
    public func imageURL(id: String) -> URL? { knownImages[id].flatMap { ImageLoader.isAllowed($0) ? $0 : nil } }

    /// A logo que a busca do CoinGecko deu para a moeda `id` (pedido do dono, 14/12/2026: a moeda achada na busca ficava nas
    /// letras no Android, porque `imageURL` so conhecia as 100 da lista). Entra so o que a lista nao deu (a da lista de mercado
    /// nunca e trocada pela da busca), so com o id no formato do CoinGecko (nada de `paprika:`) e so nos hosts de imagem do
    /// CoinGecko (`ImageLoader.allowedHosts`, por HTTPS): uma resposta de busca nao aponta a logo para outro lugar. A logo que
    /// vai dentro do app vem antes desta nas duas telas (`CoinLogo`, `LogoDaMoeda`), e esta nunca a substitui. Com teto.
    public func rememberImage(id: String, url: URL) {
        guard CoinCatalog.isValidID(id), knownImages[id] == nil, knownImages.count < Self.knownImagesLimit,
              url.scheme == "https", ImageLoader.allowedHosts.contains(url.host ?? ""), ImageLoader.isAllowed(url)
        else { return }
        knownImages[id] = url
    }

    /// As logos de uma busca: as que vieram nela ficam guardadas (`rememberImage`), e a que veio sem (a do CoinPaprika, a da
    /// lista que vai dentro do app) recebe a que o app ja conhece pelo id do CoinGecko, quando conhece (14/12/2026).
    public func rememberingImages(_ results: [CoinSearchResult]) -> [CoinSearchResult] {
        for result in results { if let image = result.image { rememberImage(id: result.id, url: image) } }
        return results.map { result in
            guard result.image == nil, CoinCatalog.isValidID(result.id), let known = imageURL(id: result.id) else { return result }
            return CoinSearchResult(id: result.id, symbol: result.symbol, name: result.name, rank: result.rank, image: known)
        }
    }

    static let knownImagesLimit = 4000
    private var charts: [String: ChartSnapshot] = [:]
    /// A pool escolhida de cada token no GeckoTerminal (ou nenhuma), por 30 minutos.
    private var dexPools: [String: (at: Date, pool: (address: String, info: DexPool)?)] = [:]
    private var details: [String: MarketCoinDetails] = [:]
    private var paprikaLists: [String: (at: Date, tickers: [PaprikaTicker])] = [:]
    /// Id e simbolo do CoinPaprika por id do CoinGecko, aprendidos da lista do CoinPaprika pelo
    /// nome depois do simbolo (`geckoID(forPaprika:)`). Palpite: so vale com o simbolo conferido
    /// (`paprikaID(for:)`).
    private var learnedPaprikaIDs: [String: (id: String, symbol: String)] = [:]
    /// Os simbolos que o app ja viu para cada id do CoinGecko: a lista conferida e as nativas
    /// (embarcadas) e as listas de mercado do CoinGecko desta sessao. O palpite do CoinPaprika so
    /// vale para estes ids, e com o mesmo simbolo. A lista de reserva do CoinPaprika nao entra:
    /// o simbolo dela e o do proprio ticker do palpite, e o palpite se confirmaria sozinho
    /// (segunda revisao, 02/12/2026).
    private var knownSymbols: [String: Set<String>] = MarketService.bundledSymbols
    private var geckoPausedUntil: Date?
    private var geckoPause: TimeInterval = 0
    /// Quantas recusas (429) o CoinGecko ja deu: a resposta boa de um pedido que saiu antes da ultima nao zera a pausa.
    private var geckoRefusals = 0
    /// A pausa acabou e um pedido so (a sonda) esta perguntando ao CoinGecko se ele voltou: os outros vao a reserva ate a
    /// resposta dela, em vez de sair todos juntos e ganhar outro 429 (17/12/2026).
    private var geckoProbing = false
    /// Ate quando a pagina da moeda que o dono abriu tem a frente: a lista do Mercado nao pede ao CoinGecko nesse tempo e
    /// fica com a que tem (17/12/2026, Volt Inu sem preco nem grafico).
    private var foregroundUntil: Date?
    /// O ultimo preco e o ultimo grafico do dia de cada moeda aberta, para pintar a pagina na hora (`lastKnown`).
    private var pageMemory = MarketPageMemory()
    /// O preco em dolar de cada token na pool escolhida do GeckoTerminal, com a variacao de 24 h quando o token e a base.
    private var dexPrices: [String: (at: Date, usd: Double, change: Double?)] = [:]
    /// A cotacao do USDT na moeda pedida que as reservas em dolar (OKX, Kraken, GeckoTerminal) estao buscando agora.
    private var ratesInFlight: [String: Task<Double, Error>] = [:]
    /// Sobe a cada `eraseCaches` (auditoria de 17/12/2026, L2): quem escreve no cache guarda a de antes da espera pela rede e
    /// nao escreve se ela mudou. O pedido que estava no ar quando o app travou nao devolve ao cache o que o apagar tirou.
    private var eraseEpoch = 0

    /// A resposta pedida na epoca `epoch` ainda pode ir ao cache: nenhum `eraseCaches` passou desde entao.
    private func current(_ epoch: Int) -> Bool { epoch == eraseEpoch }
    /// Quando o grafico do dia (ou o preco) de cada pagina terminou a primeira leitura: o detalhe espera por ela.
    private var painted: [String: Date] = [:]
    /// Preco por contrato (moeda custom e token fora da lista), por moeda e por
    /// `Asset.id`. `nil` guardado: a fonte respondeu e nao tem preco para o contrato.
    private var tokenPrices: [String: [String: (at: Date, quote: Quote?)]] = [:]
    /// A ficha do CoinGecko por `Asset.id`; `.some(nil)`: nao listado.
    private var contractCoins: [String: ContractCoin?] = [:]
    /// Os contratos de cada id do CoinGecko que o CoinGecko confirmou pelo contrato (a ficha
    /// do contrato, ou o reconhecimento que o app guardou). So servem para o grafico de
    /// reserva pela pool de DEX; preco de saldo nunca vem dai.
    private var learnedContracts: [String: [Asset]] = [:]
    /// Contrato para id do CoinPaprika, por plataforma: a reserva do preco por contrato.
    private var paprikaContracts: [String: (at: Date, ids: [String: String])] = [:]

    static let quoteLifetime: TimeInterval = 30
    static let listLifetime: TimeInterval = 25
    static let detailLifetime: TimeInterval = 300
    static func chartLifetime(_ range: ChartRange) -> TimeInterval { range == .day ? 120 : 600 }

    public init(client: HTTPClient = .shared) {
        self.init(transport: client, now: { Date() }, deadline: nil, hedgeDelay: Self.hedgeDelay,
                  retryAfter: { [client] host in client.rateLimitHints.retryAfter(host: host) }, hints: client.rateLimitHints)
    }

    init(transport: ReaderTransport, now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(transport: transport, now: now, deadline: nil)
    }

    /// Nos testes, a reserva so sai quando o CoinGecko falha ou esta de fora (`unhurriedHedge`), a menos que o teste peca a
    /// espera: com a maquina carregada, 1,5 s de relogio de verdade passavam e a reserva saia num teste que nao era dela.
    init(transport: ReaderTransport, now: @escaping @Sendable () -> Date = { Date() }, deadline: TimeInterval?,
         hedgeDelay: TimeInterval = MarketService.unhurriedHedge,
         retryAfter: @escaping @Sendable (String) -> TimeInterval? = { _ in nil }, hints: RateLimitHints? = nil) {
        self.transport = transport
        self.now = now
        self.deadline = deadline
        self.hedgeWait = hedgeDelay
        self.retryAfter = retryAfter
        self.clientHints = hints
    }

    /// Quanto a reserva espera pelo CoinGecko antes de sair tambem (`hedged`). Nos testes, menor.
    private let hedgeWait: TimeInterval
    /// O `Retry-After` guardado pelo cliente deste servico, apagado com os caches (`eraseCaches`).
    private let clientHints: RateLimitHints?
    /// O `Retry-After` do ultimo 429 do host, quando veio: o do proprio cliente (`HTTPClient.rateLimitHints`); com
    /// transporte de mentira, nenhum.
    private let retryAfter: @Sendable (String) -> TimeInterval?

    /// O teto de cada pedido, aqui e nao so no transporte: um transporte que nao responde nunca segura a tela nem o lote.
    /// Nos testes, no lugar do de cada pedido: menor (o transporte que nao responde) ou maior (o teste que segura a resposta
    /// de proposito: com a maquina carregada, os 10 s de relogio de verdade passavam e o pedido segurado ia para a reserva).
    private let deadline: TimeInterval?

    static let gecko = URL(string: "https://api.coingecko.com/api/v3")!
    static let paprika = URL(string: "https://api.coinpaprika.com/v1")!
    static let okx = URL(string: "https://www.okx.com/api/v5")!
    static let kraken = URL(string: "https://api.kraken.com/0/public")!
    static let geckoTerminal = URL(string: "https://api.geckoterminal.com/api/v2")!

    // MARK: Rede

    private func get<T: Decodable>(_ type: T.Type, _ url: URL, timeout: TimeInterval = 10) async throws -> T {
        let limit = deadline ?? timeout
        let transport = self.transport
        let data = try await Self.withDeadline(limit) { try await transport.send(ReaderRequest(method: .get, url: url, timeout: limit)) }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw HTTPClient.Failure.decoding(String(describing: type))
        }
    }

    /// A operacao, ou `HTTPClient.Failure.timeout` depois de `seconds`: o que nao responde termina, sempre.
    static func withDeadline<T: Sendable>(_ seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw HTTPClient.Failure.timeout
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw HTTPClient.Failure.timeout }
            return first
        }
    }

    /// Uma entrada da resposta de preco que nao e o esperado (um id sem dados, um valor que nao e numero) fica de fora
    /// sozinha: nunca derruba o lote inteiro.
    struct LossyPrices: Decodable {
        let values: [String: Double?]
        init(from decoder: Decoder) throws {
            values = (try? decoder.singleValueContainer().decode([String: Double?].self)) ?? [:]
        }
    }

    private static func url(_ base: URL, _ path: String, _ query: [(String, String)] = []) -> URL {
        var components = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        return components.url!
    }

    /// O CoinGecko, se nao estiver de castigo. Um 429 poe de castigo, e o tempo dobra a
    /// cada recusa seguida; uma resposta boa zera.
    ///
    /// So zera a resposta boa de um pedido que SAIU depois da ultima recusa (pedido do dono, 14/12/2026: moedas lentas e "Nao
    /// foi possivel carregar mais dados desta moeda agora"). Antes, qualquer resposta boa zerava: a de um pedido que saiu antes
    /// do 429 e chegou depois, ou a de fora de um `fromGecko` dentro de outro (o detalhe, que pede o grafico do dia la dentro),
    /// e o app voltava a bater no CoinGecko no meio da pausa, ganhando outro 429. A recusa e contada (`geckoRefusals`), e nao
    /// marcada pelo relogio: duas leituras no mesmo instante nao dizem qual veio antes.
    ///
    /// A pausa tem teto curto (pedido do dono, 17/12/2026: a Volt Inu sem preco nem grafico): 20 s na primeira recusa,
    /// dobrando ate 2 minutos, e nao mais 1 a 10 minutos. Com o `Retry-After` do CoinGecko, vale o tempo que ele disse (ate 5
    /// minutos, para um cabecalho estranho nao prender o app). Quando a pausa acaba, sai um pedido so, a sonda; ate a
    /// resposta dela os outros recebem o 429 na hora e vao a reserva, em vez de uma rajada que ganha outro 429.
    private func fromGecko<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        var probe = false
        if let until = geckoPausedUntil {
            if now() < until || geckoProbing { throw HTTPClient.Failure.status(429) }
            geckoProbing = true
            probe = true
        }
        defer { if probe { geckoProbing = false } }
        let refusalsAtStart = geckoRefusals
        do {
            let value = try await operation()
            if geckoRefusals == refusalsAtStart {
                geckoPause = 0
                geckoPausedUntil = nil
            }
            geckoSlowUntil = nil
            return value
        } catch HTTPClient.Failure.status(429) {
            geckoRefusals &+= 1
            geckoPause = min(max(geckoPause * 2, Self.pauseStart), Self.pauseCeiling)
            let told = retryAfter(Self.gecko.host ?? "").map { min(max($0, 1), Self.retryAfterCeiling) }
            geckoPausedUntil = now().addingTimeInterval(told ?? geckoPause)
            throw HTTPClient.Failure.status(429)
        }
    }

    /// A primeira pausa, o teto dela sem `Retry-After`, e o teto do `Retry-After`.
    static let pauseStart: TimeInterval = 20
    static let pauseCeiling: TimeInterval = 120
    static let retryAfterCeiling: TimeInterval = 300

    /// O CoinGecko esta de fora agora (pausa, ou a sonda no ar): a reserva sai na hora.
    private var geckoOut: Bool {
        guard let until = geckoPausedUntil else { return false }
        return now() < until || geckoProbing
    }

    /// Quanto a reserva espera pelo CoinGecko antes de sair tambem.
    public static let hedgeDelay: TimeInterval = 1.5
    /// A espera dos testes que nao pedem outra (`init(transport:now:deadline:)`): uma hora, que nenhum teste alcanca, nem com a
    /// maquina carregada (um teste levou 71 s de relogio de verdade com dois builds juntos).
    static let unhurriedHedge: TimeInterval = 3600

    /// Ate quando o CoinGecko conta como lento: um pedido dele passou de `hedgeWait` sem resposta, e por 30 s a reserva sai
    /// junto com ele. A resposta boa zera.
    private var geckoSlowUntil: Date?

    private func noteGeckoSlow() { geckoSlowUntil = now().addingTimeInterval(Self.slowHold) }

    static let slowHold: TimeInterval = 30

    /// O CoinGecko e a reserva, quem responder bem primeiro (17/12/2026). O CoinGecko sai na hora; a reserva sai se ele
    /// estiver de fora, se falhar, ou se nao responder em `hedgeWait` (1,5 s), e nunca espera o prazo de 10 s dele. O pedido
    /// ao CoinGecko e uma tarefa solta (`primary`): se a reserva ganha, ele continua e a resposta dele fica no cache de quem o
    /// criou. As duas falharam: o erro do CoinGecko sobe (o 429 da pausa, o prazo, sem rede).
    private func hedged<T: Sendable>(_ primary: Task<T, Error>?, reserve: (@Sendable () async throws -> T)?) async throws -> T {
        guard let primary, !geckoOut else {
            primary?.cancel()
            guard let reserve else { throw HTTPClient.Failure.status(429) }
            return try await reserve()
        }
        guard let reserve else { return try await primary.value }
        // Sem grupo de tarefas: o grupo so termina quando todas terminam, e esperar o `primary.value` nao atende o
        // cancelamento; a reserva que ganhava em 2 s esperava o CoinGecko pendurado ate o prazo de 10 s.
        let race = HedgeRace<T>(reserve: reserve)
        // O CoinGecko ja deixou um pedido sem resposta por 1,5 s ha pouco: a reserva sai junto, sem esperar de novo.
        let wait = (geckoSlowUntil.map { now() < $0 } ?? false) ? 0 : hedgeWait
        // O prazo nunca sobrevive a corrida: quem sair (ganhou, as duas falharam, cancelado) leva ele junto.
        defer { race.stopTimer() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
                Task {
                    do { race.win(try await primary.value, fromPrimary: true) } catch { race.primaryFailed(error) }
                }
                race.timer = Task {
                    if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                    guard !Task.isCancelled else { return }
                    // Lento so quando foi o prazo que soltou a reserva (e nao a falha do CoinGecko, nem o fim da corrida).
                    if race.startReserve(), wait > 0 { self.noteGeckoSlow() }
                }
            }
        } onCancel: {
            race.abandon()
        }
    }

    /// A mesma pausa do CoinGecko para quem pede a ele fora daqui: a busca e as redes de uma moeda (`CoinCatalog.search` e
    /// `CoinCatalog.coin`, 14/12/2026). Em pausa, o `429` na hora, sem pedido, e quem chama vai a reserva de sempre; um 429
    /// da operacao poe de castigo o Mercado tambem.
    public func throughGecko<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await fromGecko(operation)
    }

    /// So para os testes: ate quando o CoinGecko esta de fora.
    func geckoPaused() -> Date? { geckoPausedUntil }

    // MARK: Precos

    /// Preco e variacao de 24 h por id do CoinGecko, na moeda pedida ("brl", "usd").
    ///
    /// O que esta no cache ha menos de 30 s nao e pedido de novo; o resto vai numa
    /// chamada so. Se as duas fontes falham, o id volta com o ultimo preco bom (a
    /// carteira nao perde o preco de uma moeda por uma consulta que falhou).
    public func quotes(ids: [String], currency: String) async throws -> [String: Quote] {
        try await datedQuotes(ids: ids, currency: currency).mapValues(\.quote)
    }

    /// As mesmas cotacoes, com a hora de cada uma: a do cache, a da resposta de agora ou a
    /// do ultimo preco bom. `maxAge`: o que for mais velho fica de fora, inclusive o
    /// ultimo preco bom; sem nenhum novo o bastante, erro, como sem rede.
    public func datedQuotes(ids: [String], currency: String, maxAge: TimeInterval? = nil) async throws -> [String: DatedQuote] {
        try await datedQuotes(ids: ids, currency: currency, maxAge: maxAge, epoch: eraseEpoch)
    }

    /// The same, with the epoch of a caller that started before (`usdRate`, audit of 17/12/2026, L-5): after an erase, the
    /// answer goes back to the caller and nothing of it to the cache.
    private func datedQuotes(ids: [String], currency: String, maxAge: TimeInterval?, epoch: Int) async throws -> [String: DatedQuote] {
        let unique = Array(Set(ids)).sorted()
        guard !unique.isEmpty else { return [:] }
        let moment = now()
        let known = prices[currency] ?? [:]
        var out: [String: DatedQuote] = [:]
        var missing: [String] = []
        for id in unique {
            if let entry = known[id], moment.timeIntervalSince(entry.at) < Self.quoteLifetime {
                out[id] = DatedQuote(quote: entry.quote, fetchedAt: entry.at)
            } else {
                missing.append(id)
            }
        }
        if !missing.isEmpty {
            var fetched: [String: Quote]?
            if missing.count <= Self.hedgedQuoteIDs {
                // Poucas moedas (a pagina, o USDT das reservas, o bitcoin das outras moedas): a reserva por moeda e barata, e
                // sai junto se o CoinGecko demorar (17/12/2026). Muitas (a carteira) continuam em fila: a reserva delas e a
                // lista inteira do CoinPaprika (1,4 MB).
                let ids = missing
                let primary = geckoOut ? nil : Task {
                    let found = try await self.fromGecko { try await self.geckoQuotes(ids: ids, currency: currency, epoch: epoch) }
                    self.remember(found, currency: currency, epoch: epoch)
                    // O CoinGecko respondeu sem nenhuma das moedas: conta como falha, e a reserva decide (senao a corrida
                    // acabava com uma resposta vazia e o USDT das reservas nao chegava).
                    guard !found.isEmpty else { throw HTTPClient.Failure.status(404) }
                    return found
                }
                var reserve: (@Sendable () async throws -> [String: Quote])?
                if ids.contains(where: { paprikaID(for: $0) != nil }) { reserve = { try await self.paprikaQuotes(ids: ids, currency: currency) } }
                fetched = try? await hedged(primary, reserve: reserve)
            } else {
                do {
                    fetched = try await fromGecko { try await self.geckoQuotes(ids: missing, currency: currency, epoch: epoch) }
                } catch {
                    fetched = try? await paprikaQuotes(ids: missing, currency: currency)
                }
            }
            if let fetched, !fetched.isEmpty {
                remember(fetched, currency: currency, epoch: epoch)
                let stored = prices[currency] ?? [:]
                for id in fetched.keys {
                    if let entry = stored[id] {
                        out[id] = DatedQuote(quote: entry.quote, fetchedAt: entry.at)
                    } else if let quote = fetched[id] {
                        // Apagado no meio (L2): a resposta volta a quem pediu, sem ir ao cache.
                        out[id] = DatedQuote(quote: quote, fetchedAt: now())
                    }
                }
            }
            for id in missing where out[id] == nil {
                if let stale = known[id] { out[id] = DatedQuote(quote: stale.quote, fetchedAt: stale.at) }
            }
        }
        if let maxAge {
            let current = now()
            out = out.filter { current.timeIntervalSince($0.value.fetchedAt) < maxAge }
        }
        guard !out.isEmpty else { throw HTTPClient.Failure.offline }
        return out
    }

    /// Quanto as duas fontes podem discordar para um preco valer como alerta.
    static let alertAgreement = 0.02

    /// Precos para os alertas de preco: so o que duas fontes confirmam agora.
    ///
    /// O CoinGecko da o preco e a variacao (os mesmos da tela); o CoinPaprika tem de
    /// concordar dentro de 2%. Sem cache e sem o ultimo preco bom: preco velho, ou de uma
    /// fonte so, nao vira aviso na tela bloqueada. Moeda que uma das fontes nao tem, ou
    /// em que elas discordam, fica de fora desta vez.
    public func alertQuotes(ids: [String], currency: String) async -> [String: Quote] {
        let unique = Array(Set(ids)).sorted()
        let epoch = eraseEpoch
        guard !unique.isEmpty,
              let primary = try? await fromGecko({ try await self.geckoQuotes(ids: unique, currency: currency, epoch: epoch) }),
              !primary.isEmpty
        else { return [:] }
        remember(primary, currency: currency, epoch: epoch)
        let wanted = primary.keys.sorted()
        var second: [String: Quote] = [:]
        if wanted.count <= 3, wanted.allSatisfy({ paprikaID(for: $0) != nil }) {
            second = (try? await paprikaQuotes(ids: wanted, currency: currency)) ?? [:]
        } else if let tickers = try? await paprikaTickers(currency: currency) {
            let byPaprika = Dictionary(tickers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for id in wanted {
                if let paprikaID = paprikaID(for: id), let quote = byPaprika[paprikaID]?.quote(currency) { second[id] = quote }
            }
        }
        var out: [String: Quote] = [:]
        for (id, quote) in primary {
            guard let other = second[id], abs(quote.price / other.price - 1) <= Self.alertAgreement else { continue }
            out[id] = quote
        }
        return out
    }

    private func remember(_ quotes: [String: Quote], currency: String, epoch: Int) {
        guard current(epoch) else { return }
        let moment = now()
        for (id, quote) in quotes { prices[currency, default: [:]][id] = (moment, quote) }
    }

    /// Ate quantas moedas a cotacao corre o CoinGecko e a reserva juntos (`hedged`), e vem nas tres moedas do app de uma vez.
    static let hedgedQuoteIDs = 3
    /// As moedas que o app mostra (`Portfolio.referenceCurrencies`). Para poucas moedas, o mesmo pedido traz as tres: o
    /// bitcoin em real, dolar e euro, que a pagina da moeda pedia em tres chamadas seguidas, sai numa so (17/12/2026).
    static let companionCurrencies = ["brl", "usd", "eur"]

    private func geckoQuotes(ids: [String], currency: String, epoch: Int) async throws -> [String: Quote] {
        let currencies = ids.count <= Self.hedgedQuoteIDs ? [currency] + Self.companionCurrencies.filter { $0 != currency } : [currency]
        // `precision=full`: sem ele o CoinGecko arredonda o preco para poucas casas, e o de
        // um token de fracao infima (BNB Frog, 9e-20 dolar) chega como 0.
        let url = Self.url(Self.gecko, "simple/price", [
            ("ids", ids.joined(separator: ",")), ("vs_currencies", currencies.joined(separator: ",")), ("include_24hr_change", "true"),
            ("precision", "full"),
        ])
        let raw = try await get([String: LossyPrices].self, url).mapValues(\.values)
        var out: [String: Quote] = [:]
        for other in currencies {
            var found: [String: Quote] = [:]
            for (id, values) in raw {
                guard let price = values[other] ?? nil, price.isFinite, price > 0 else { continue }
                found[id] = Quote(price: price, change24h: values["\(other)_24h_change"] ?? nil)
            }
            if other == currency { out = found } else if !found.isEmpty { remember(found, currency: other, epoch: epoch) }
        }
        return out
    }

    /// Poucas moedas: uma chamada por moeda (`/tickers/{id}`, rapida). Muitas: a lista
    /// inteira do CoinPaprika numa chamada so (1,4 MB), guardada por um minuto.
    private func paprikaQuotes(ids: [String], currency: String) async throws -> [String: Quote] {
        var out: [String: Quote] = [:]
        if ids.count <= 3 {
            for id in ids {
                guard let paprikaID = paprikaID(for: id) else { continue }
                let url = Self.url(Self.paprika, "tickers/\(paprikaID)", [("quotes", currency.uppercased())])
                guard let ticker = try? await get(PaprikaTicker.self, url), let quote = ticker.quote(currency) else { continue }
                out[id] = quote
            }
        } else {
            let tickers = try await paprikaTickers(currency: currency)
            let byPaprika = Dictionary(tickers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for id in ids {
                if let paprikaID = paprikaID(for: id), let quote = byPaprika[paprikaID]?.quote(currency) { out[id] = quote }
            }
        }
        guard !out.isEmpty else { throw HTTPClient.Failure.offline }
        return out
    }

    /// Ids equivalentes no CoinPaprika das moedas que a carteira lista. As outras sao
    /// achadas pela lista do CoinPaprika (`btc-bitcoin` vira `bitcoin`).
    static let paprikaIDs: [String: String] = [
        "bitcoin": "btc-bitcoin", "ethereum": "eth-ethereum", "solana": "sol-solana", "ripple": "xrp-xrp",
        "stellar": "xlm-stellar", "tron": "trx-tron", "the-open-network": "toncoin-the-open-network", "litecoin": "ltc-litecoin",
        "dogecoin": "doge-dogecoin", "tether": "usdt-tether", "usd-coin": "usdc-usd-coin", "binancecoin": "bnb-binance-coin",
        "avalanche-2": "avax-avalanche", "polygon-ecosystem-token": "pol-polygon-ecosystem-token",
        "wrapped-bitcoin": "wbtc-wrapped-bitcoin", "dai": "dai-dai", "chainlink": "link-chainlink",
        "uniswap": "uni-uniswap", "arbitrum": "arb-arbitrum", "optimism": "op-optimism", "jupiter-exchange-solana": "jup-jupiter",
        "plasma": "xpl-plasma", "okb": "okb-okb", "sonic-3": "s-sonic", "celo": "celo-celo",
        "cardano": "ada-cardano", "polkadot": "dot-polkadot", "near": "near-near-protocol", "aptos": "apt-aptos", "sui": "sui-sui",
    ]

    /// A tabela feita a mao vale mais que a gerada (`PaprikaGeckoIDs.swift`).
    static let geckoIDs: [String: String] = Dictionary(paprikaIDs.map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        .merging(generatedGeckoIDs) { hand, _ in hand }
    static let generatedPaprikaIDs: [String: String] = Dictionary(generatedGeckoIDs.map { ($1, $0) }, uniquingKeysWith: { a, _ in a })

    /// O id do CoinPaprika de um id do CoinGecko: o das tabelas fixas; fora delas, o palpite
    /// aprendido da lista do CoinPaprika, so se o id ja apareceu para o app (lista conferida,
    /// nativa ou lista de mercado) com o mesmo simbolo do ticker. Achado A3 (01/12/2026): com
    /// qualquer id da busca geral abrindo a pagina de mercado, o palpite pelo nome punha nela o
    /// preco de outra moeda (o ticker `xyz-foo` respondendo pelo id `foo` de outra). Os simbolos
    /// conferidos vem do CoinGecko ou da lista embarcada, nunca do proprio CoinPaprika. Sem
    /// conferencia, sem preco da reserva (a pagina aguenta preco ausente). As maiores do Mercado
    /// continuam: medido em 01/12/2026, as 117 das 250 maiores do CoinGecko que dependem do
    /// palpite tem o mesmo simbolo nas duas fontes (depois de tirar os espacos).
    private func paprikaID(for geckoID: String) -> String? {
        if let fixed = Self.paprikaIDs[geckoID] ?? Self.generatedPaprikaIDs[geckoID] { return fixed }
        guard let learned = learnedPaprikaIDs[geckoID], knownSymbols[geckoID]?.contains(learned.symbol) == true else { return nil }
        return learned.id
    }

    /// O simbolo para comparar: sem espacos nas pontas, em maiuscula.
    static func symbolKey(_ symbol: String) -> String {
        symbol.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    private func noteSymbols(_ coins: [MarketCoin]) {
        for coin in coins { knownSymbols[coin.id, default: []].insert(Self.symbolKey(coin.symbol)) }
    }

    /// Os simbolos embarcados por id do CoinGecko: os tokens da lista conferida e as moedas nativas.
    static let bundledSymbols: [String: Set<String>] = {
        var out: [String: Set<String>] = [:]
        for token in TokenRegistry.tokens { if let id = token.coingeckoID { out[id, default: []].insert(symbolKey(token.symbol)) } }
        for chain in Chain.all { out[chain.coingeckoID, default: []].insert(symbolKey(chain.nativeSymbol)) }
        return out
    }()

    /// O id do CoinGecko que corresponde a um do CoinPaprika: o da tabela, ou o nome
    /// depois do simbolo (`ada-cardano` vira `cardano`), que e o do CoinGecko na
    /// maioria das moedas. So serve para a lista de reserva e os favoritos.
    static func geckoID(forPaprika id: String) -> String {
        if let known = geckoIDs[id] { return known }
        guard let dash = id.firstIndex(of: "-") else { return id }
        return String(id[id.index(after: dash)...])
    }

    private func paprikaTickers(currency: String) async throws -> [PaprikaTicker] {
        if let cached = paprikaLists[currency], now().timeIntervalSince(cached.at) < 60 { return cached.tickers }
        let epoch = eraseEpoch
        let url = Self.url(Self.paprika, "tickers", [("quotes", currency.uppercased())])
        let tickers = try await get([PaprikaTicker].self, url, timeout: 20)
        guard current(epoch) else { return tickers }
        paprikaLists[currency] = (now(), tickers)
        for ticker in tickers {
            let guess = Self.geckoID(forPaprika: ticker.id)
            if Self.paprikaIDs[guess] == nil, learnedPaprikaIDs[guess] == nil {
                learnedPaprikaIDs[guess] = (ticker.id, Self.symbolKey(ticker.symbol))
            }
        }
        return tickers
    }

    struct PaprikaTicker: Decodable, Sendable {
        struct Values: Decodable, Sendable {
            let price: Double?
            let volume_24h: Double?
            let market_cap: Double?
            let percent_change_24h: Double?
            let ath_price: Double?
            let ath_date: String?
            let percent_from_price_ath: Double?
        }
        let id: String
        let name: String
        let symbol: String
        let rank: Int?
        let total_supply: Double?
        let max_supply: Double?
        let quotes: [String: Values]?

        func values(_ currency: String) -> Values? { quotes?[currency.uppercased()] }

        func quote(_ currency: String) -> Quote? {
            guard let values = values(currency), let price = values.price, price.isFinite, price > 0 else { return nil }
            return Quote(price: price, change24h: values.percent_change_24h)
        }
    }

    // MARK: Preco por contrato

    /// A plataforma de cada rede no CoinGecko (`/asset_platforms`, conferido em
    /// 04/10/2026) e no CoinPaprika (`/contracts`). Sem plataforma no CoinPaprika, a rede
    /// fica so com o CoinGecko.
    static let tokenPlatforms: [String: (gecko: String, paprika: String?)] = [
        "ethereum": ("ethereum", "eth-ethereum"), "base": ("base", "base-base"), "arbitrum": ("arbitrum-one", "arb-arbitrum"),
        "optimism": ("optimistic-ethereum", "op-optimism"), "polygon": ("polygon-pos", "matic-polygon"),
        "bnb": ("binance-smart-chain", "bnb-binance-coin"), "avalanche": ("avalanche", "avax-avalanche"), "plasma": ("plasma", nil),
        "xlayer": ("x-layer", "okb-okb"), "linea": ("linea", "linea-linea"), "unichain": ("unichain", "uni-uniswap"),
        "sonic": ("sonic", "s-sonic"), "celo": ("celo", "celo-celo"), "solana": ("solana", "sol-solana"), "tron": ("tron", "trx-tron"),
        "ton": ("the-open-network", "toncoin-the-open-network"), "sui": ("sui", "sui-sui"), "aptos": ("aptos", "apt-aptos"),
        // NEAR: o contrato e o nome da conta; Cardano: politica seguida do nome em hex.
        // Conferidos no CoinGecko em 04/10/2026. A Asset Hub da Polkadot nao responde por
        // numero de ativo, e fica sem preco por contrato.
        "near": ("near-protocol", "near-near-protocol"), "cardano": ("cardano", "ada-cardano"),
    ]

    /// 15 minutos: cada consulta por contrato diz ao CoinGecko que este aparelho tem este token, e
    /// a cada 5 minutos o conjunto de tokens raros virava uma assinatura do aparelho (auditoria de
    /// privacidade, 22/10/2026).
    static let tokenPriceLifetime: TimeInterval = 900
    /// "Sem preco" vale meia hora: o CoinGecko sem chave aceita um contrato por chamada
    /// e poucas chamadas por minuto, e a maioria dos tokens que chegam sozinhos nunca vai
    /// ter preco.
    static let tokenMissLifetime: TimeInterval = 1800
    /// Contratos novos consultados por vez; os outros ficam para a proxima atualizacao.
    static let tokenLookupsPerCall = 6

    /// Preco por endereco de contrato, numa fonte que lista o contrato: o CoinGecko
    /// (`simple/token_price/{plataforma}`) e, com ele fora (429, sem rede), o CoinPaprika
    /// (contrato para moeda em `/contracts/{plataforma}`, preco em `/tickers/{id}`). Nunca
    /// pelo simbolo: qualquer um cria um "USDC". Devolve por `Asset.id`; o que nao tem
    /// preco nao aparece.
    ///
    /// `knownIDs` (`Asset.id` para o id do CoinGecko, dos tokens ja reconhecidos pelo contrato
    /// exato): esses vao todos num pedido so, pelo id, e nao um pedido por contrato.
    public func tokenQuotes(_ assets: [Asset], currency: String, knownIDs: [String: String] = [:]) async -> [String: Quote] {
        await datedTokenQuotes(assets, currency: currency, knownIDs: knownIDs).mapValues(\.quote)
    }

    /// Os mesmos precos por contrato, com a hora em que a fonte deu cada um: a do cache, a da resposta de agora ou a do
    /// ultimo preco bom. A carteira marca o preco velho como velho, e nunca como de agora (pedido do dono, 15/12/2026).
    public func datedTokenQuotes(_ assets: [Asset], currency: String, knownIDs: [String: String] = [:]) async -> [String: DatedQuote] {
        let epoch = eraseEpoch
        let moment = now()
        var out: [String: DatedQuote] = [:]
        var pending: [Asset] = []
        var seen = Set<String>()
        func stale(_ asset: Asset) -> DatedQuote? {
            tokenPrices[currency]?[asset.id].flatMap { entry in entry.quote.map { DatedQuote(quote: $0, fetchedAt: entry.at) } }
        }
        for asset in assets where seen.insert(asset.id).inserted {
            guard case .token = asset.kind, Self.tokenPlatforms[asset.chainID] != nil else { continue }
            if let cached = tokenPrices[currency]?[asset.id],
               moment.timeIntervalSince(cached.at) < (cached.quote == nil ? Self.tokenMissLifetime : Self.tokenPriceLifetime) {
                if let quote = cached.quote { out[asset.id] = DatedQuote(quote: quote, fetchedAt: cached.at) }
                continue
            }
            pending.append(asset)
        }
        // O reconhecimento guardado diz o contrato de cada id: e ele que desenha o grafico pela
        // pool de DEX quando o CoinGecko e a OKX nao respondem.
        for asset in assets { if let id = knownIDs[asset.id] { learnContract(asset, id: id) } }
        let byID = pending.compactMap { asset in knownIDs[asset.id].map { (asset: asset, id: $0) } }
        if !byID.isEmpty {
            if let found = try? await datedQuotes(ids: Array(Set(byID.map(\.id))).sorted(), currency: currency) {
                for entry in byID {
                    if let dated = found[entry.id] {
                        if current(epoch) { tokenPrices[currency, default: [:]][entry.asset.id] = (dated.fetchedAt, dated.quote) }
                        out[entry.asset.id] = dated
                    } else if let last = stale(entry.asset) {
                        // A resposta veio sem este id (a reserva, com o CoinGecko em pausa, nao tem os tokens menores): o ultimo
                        // preco bom, com a hora dele, e nenhum "sem preco" guardado por cima (15/12/2026).
                        out[entry.asset.id] = last
                    } else if current(epoch) {
                        tokenPrices[currency, default: [:]][entry.asset.id] = (moment, nil)
                    }
                }
            } else {
                for entry in byID { if let last = stale(entry.asset) { out[entry.asset.id] = last } }
            }
            pending.removeAll { knownIDs[$0.id] != nil }
        }
        for asset in pending.prefix(Self.tokenLookupsPerCall) {
            guard let answer = await tokenQuote(asset, currency: currency) else {
                // As duas fontes falharam: o ultimo preco bom, se houver, e nada se guarda.
                if let last = stale(asset) { out[asset.id] = last }
                continue
            }
            if current(epoch) { tokenPrices[currency, default: [:]][asset.id] = (moment, answer.quote) }
            if let quote = answer.quote { out[asset.id] = DatedQuote(quote: quote, fetchedAt: moment) }
        }
        return out
    }

    /// `nil`: nenhuma fonte respondeu. `quote == nil`: a fonte respondeu sem preco.
    private func tokenQuote(_ asset: Asset, currency: String) async -> (quote: Quote?, Void)? {
        guard case .token(let contract) = asset.kind, let platform = Self.tokenPlatforms[asset.chainID] else { return nil }
        do {
            // O CoinGecko respondeu: com ou sem preco, e a resposta.
            return (try await fromGecko { try await self.geckoTokenQuote(platform.gecko, contract: contract, currency: currency) }, ())
        } catch {
            // Fora do ar ou de castigo: a reserva.
        }
        guard let paprikaPlatform = platform.paprika else { return nil }
        return try? await (paprikaTokenQuote(paprikaPlatform, contract: contract, currency: currency), ())
    }

    /// A ficha que o CoinGecko tem do contrato (`/coins/{plataforma}/contract/{contrato}`):
    /// so os campos que a carteira usa. Uma consulta por contrato por abertura do app,
    /// para a logo e o reconhecimento.
    struct ContractCoin: Decodable, Sendable {
        struct Images: Decodable, Sendable { let large: String?; let small: String? }
        struct Detail: Decodable, Sendable { let decimal_place: Int?; let contract_address: String? }
        let id: String?
        let symbol: String?
        let name: String?
        let image: Images?
        let platforms: [String: String?]?
        let detail_platforms: [String: Detail]?
        let preview_listing: Bool?
        let public_notice: String?
    }

    /// `nil`: o CoinGecko respondeu e nao lista o contrato. Erro: nao respondeu (429, sem
    /// rede), e vale perguntar de novo depois. A resposta fica na memoria ate o app fechar.
    func contractCoin(_ asset: Asset) async throws -> ContractCoin? {
        guard case .token(let contract) = asset.kind, let platform = Self.tokenPlatforms[asset.chainID] else { return nil }
        if let cached = contractCoins[asset.id] { return cached }
        let epoch = eraseEpoch
        let url = Self.url(Self.gecko, "coins/\(platform.gecko)/contract/\(contract)")
        do {
            let coin = try await fromGecko { try await self.get(ContractCoin.self, url) }
            guard current(epoch) else { return coin }
            contractCoins[asset.id] = .some(coin)
            if let id = coin.id, !id.isEmpty { learnContract(asset, id: id) }
            return coin
        } catch HTTPClient.Failure.status(404) {
            if current(epoch) { contractCoins[asset.id] = .some(nil) }
            return nil
        }
    }

    /// A imagem da moeda que o CoinGecko lista com este contrato, so se ela estiver num
    /// host de imagem do CoinGecko. `nil`: nao listado (ou a imagem nao serve).
    public func tokenImage(_ asset: Asset) async throws -> URL? {
        guard let coin = try await contractCoin(asset) else { return nil }
        let link = (coin.image?.large ?? coin.image?.small).flatMap(URL.init(string:))
        return link.flatMap { ImageLoader.isAllowed($0) ? $0 : nil }
    }

    /// O reconhecimento do contrato pelo CoinGecko, ja conferido por
    /// `TokenRecognitionRules`. `nil`: nao listado, ou listado sem passar nas regras.
    public func tokenIdentity(_ asset: Asset, now: Date = .now) async throws -> TokenIdentity? {
        guard let coin = try await contractCoin(asset), let platform = Self.tokenPlatforms[asset.chainID]?.gecko else { return nil }
        return TokenRecognitionRules.identity(
            asset: asset, platform: platform, id: coin.id, symbol: coin.symbol, name: coin.name,
            listedContract: coin.platforms?[platform] ?? nil, listedDecimals: coin.detail_platforms?[platform]?.decimal_place,
            previewListing: coin.preview_listing, publicNotice: coin.public_notice,
            image: (coin.image?.large ?? coin.image?.small).flatMap(URL.init(string:)), now: now
        )
    }

    private func geckoTokenQuote(_ platform: String, contract: String, currency: String) async throws -> Quote? {
        let url = Self.url(Self.gecko, "simple/token_price/\(platform)", [
            ("contract_addresses", contract), ("vs_currencies", currency), ("include_24hr_change", "true"), ("precision", "full"),
        ])
        let raw = try await get([String: LossyPrices].self, url).mapValues(\.values)
        return Self.tokenQuote(raw, contract: contract, currency: currency)
    }

    /// A resposta do CoinGecko vem com o contrato como chave (minusculo na EVM).
    static func tokenQuote(_ raw: [String: [String: Double?]], contract: String, currency: String) -> Quote? {
        guard let values = raw.first(where: { $0.key.lowercased() == contract.lowercased() })?.value,
              let price = values[currency] ?? nil, price.isFinite, price > 0
        else { return nil }
        return Quote(price: price, change24h: values["\(currency)_24h_change"] ?? nil)
    }

    private func paprikaTokenQuote(_ platform: String, contract: String, currency: String) async throws -> Quote? {
        let ids: [String: String]
        if let cached = paprikaContracts[platform], now().timeIntervalSince(cached.at) < 6 * 3600 {
            ids = cached.ids
        } else {
            struct Entry: Decodable { let address: String; let id: String; let active: Bool? }
            let epoch = eraseEpoch
            let list = try await get([Entry].self, Self.url(Self.paprika, "contracts/\(platform)"), timeout: 20)
            ids = Dictionary(list.filter { $0.active != false }.map { ($0.address.lowercased(), $0.id) }, uniquingKeysWith: { a, _ in a })
            if current(epoch) { paprikaContracts[platform] = (now(), ids) }
        }
        guard let id = ids[contract.lowercased()] else { return nil }
        let ticker = try await get(PaprikaTicker.self, Self.url(Self.paprika, "tickers/\(id)", [("quotes", currency.uppercased())]))
        return ticker.quote(currency)
    }

    // MARK: Lista de mercado

    /// As maiores moedas por capitalizacao, com minigrafico de 7 dias.
    public func markets(currency: String, perPage: Int = 100) async throws -> [MarketCoin] {
        try await marketSnapshot(currency: currency, perPage: perPage).coins
    }

    /// A lista com a fonte e a hora. CoinGecko; sem ele, a lista do CoinPaprika (sem
    /// minigrafico e sem logo de fora); sem os dois, a ultima boa, marcada como antiga.
    public func marketSnapshot(currency: String, perPage: Int = 100) async throws -> MarketSnapshot {
        let key = "\(currency):\(perPage)"
        if let cached = lists[key], !cached.isStale, now().timeIntervalSince(cached.fetchedAt) < Self.listLifetime { return cached }
        // A pagina de uma moeda pediu ha pouco: a lista fica com a que tem e nao gasta a cota que a pagina precisa
        // (17/12/2026). Volta a pedir quando a pagina fica `foregroundHold` sem pedir nada.
        if let cached = lists[key], let until = foregroundUntil, now() < until { return cached }
        let epoch = eraseEpoch
        let fresh: MarketSnapshot
        do {
            let coins = try await fromGecko { try await self.geckoMarkets(currency: currency, perPage: perPage) }
            fresh = MarketSnapshot(coins: coins, fetchedAt: now(), source: .coingecko, isStale: false)
        } catch {
            do {
                let coins = try await paprikaMarkets(currency: currency, perPage: perPage)
                fresh = MarketSnapshot(coins: coins, fetchedAt: now(), source: .coinpaprika, isStale: false)
            } catch {
                guard let last = lists[key] else { throw error }
                let stale = MarketSnapshot(coins: last.coins, fetchedAt: last.fetchedAt, source: last.source, isStale: true)
                if current(epoch) { lists[key] = stale }
                return stale
            }
        }
        guard current(epoch) else { return fresh }
        lists[key] = fresh
        remember(Dictionary(fresh.coins.map { ($0.id, Quote(price: $0.price, change24h: $0.change24h)) }, uniquingKeysWith: { a, _ in a }),
                 currency: currency, epoch: epoch)
        return fresh
    }

    private func geckoMarkets(currency: String, perPage: Int) async throws -> [MarketCoin] {
        let url = Self.url(Self.gecko, "coins/markets", [
            ("vs_currency", currency), ("order", "market_cap_desc"), ("per_page", String(perPage)), ("page", "1"),
            ("sparkline", "true"), ("price_change_percentage", "24h"), ("precision", "full"),
        ])
        let epoch = eraseEpoch
        let raw = try await get([GeckoMarket].self, url)
        let coins = raw.compactMap { item -> MarketCoin? in
            guard let price = item.current_price, price.isFinite, price > 0 else { return nil }
            let image = item.image.flatMap(URL.init(string:)).flatMap { ImageLoader.isAllowed($0) ? $0 : nil }
            return MarketCoin(
                id: item.id, symbol: Self.clean(item.symbol.uppercased()), name: Self.clean(item.name), imageURL: image,
                price: price, change24h: item.price_change_percentage_24h, marketCap: item.market_cap,
                volume24h: item.total_volume, rank: item.market_cap_rank,
                sparkline: item.sparkline_in_7d?.price.filter(\.isFinite) ?? []
            )
        }
        guard !coins.isEmpty else { throw HTTPClient.Failure.invalidResponse }
        guard current(epoch) else { return coins }
        for coin in coins { if let image = coin.imageURL { knownImages[coin.id] = image } }
        noteSymbols(coins)
        return coins
    }

    private func paprikaMarkets(currency: String, perPage: Int) async throws -> [MarketCoin] {
        let tickers = try await paprikaTickers(currency: currency)
        let ranked = tickers.filter { ($0.rank ?? 0) > 0 }.sorted { ($0.rank ?? .max) < ($1.rank ?? .max) }
        var seen = Set<String>()
        let coins = ranked.compactMap { ticker -> MarketCoin? in
            guard let values = ticker.values(currency), let price = values.price, price.isFinite, price > 0 else { return nil }
            let id = Self.geckoID(forPaprika: ticker.id)
            guard seen.insert(id).inserted else { return nil }
            return MarketCoin(
                id: id, symbol: Self.clean(ticker.symbol.uppercased()), name: Self.clean(ticker.name), imageURL: knownImages[id],
                price: price, change24h: values.percent_change_24h, marketCap: values.market_cap,
                volume24h: values.volume_24h, rank: ticker.rank, sparkline: []
            )
        }
        guard !coins.isEmpty else { throw HTTPClient.Failure.invalidResponse }
        // Sem `noteSymbols`: o id destas moedas e o proprio palpite (`geckoID(forPaprika:)`), e o
        // simbolo e o do ticker; anotados, confirmavam o palpite que deviam conferir.
        return Array(coins.prefix(perPage))
    }

    private struct GeckoMarket: Decodable {
        struct Sparkline: Decodable { let price: [Double] }
        let id: String
        let symbol: String
        let name: String
        let image: String?
        let current_price: Double?
        let market_cap: Double?
        let market_cap_rank: Int?
        let total_volume: Double?
        let price_change_percentage_24h: Double?
        let sparkline_in_7d: Sparkline?
    }

    /// Nome vindo de fora: sem controles, sem bidi, tamanho limitado.
    static func clean(_ text: String) -> String {
        String(String(text.unicodeScalars.filter { !forbidden.contains($0) }).prefix(40))
    }

    static let forbidden = CharacterSet(charactersIn: "\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}\u{200B}\u{200E}\u{200F}")
        .union(.controlCharacters)

    // MARK: Historico

    public func chart(id: String, currency: String, range: ChartRange) async throws -> [PricePoint] {
        try await chartSnapshot(id: id, currency: currency, range: range).points
    }

    /// O historico com fonte e hora. CoinGecko; sem ele, as velas da OKX; sem os dois, o
    /// ultimo bom, marcado como antigo.
    public func chartSnapshot(id: String, currency: String, range: ChartRange) async throws -> ChartSnapshot {
        try await chartSnapshot(id: id, currency: currency, range: range, epoch: eraseEpoch)
    }

    /// The same, for a caller that started before: `epoch` is the caller's (audit of 17/12/2026, L-5). The coin details still
    /// in flight when the app locks ask for the day chart after the erase; with their own epoch, nothing of it is cached.
    private func chartSnapshot(id: String, currency: String, range: ChartRange, epoch: Int) async throws -> ChartSnapshot {
        guard current(epoch) else { throw CancellationError() }
        let key = "\(id):\(currency):\(range.rawValue)"
        noteForeground()
        if let cached = charts[key], !cached.isStale, now().timeIntervalSince(cached.fetchedAt) < Self.chartLifetime(range) { return cached }
        // O mesmo grafico ja sendo pedido: espera aquele, sem outro pedido (14/12/2026). A pagina da moeda pedia o do dia duas
        // vezes ao mesmo tempo, pela secao do grafico e pelo detalhe (a faixa de 24 h), e a cota do CoinGecko sem chave ia
        // em dobro.
        if let running = chartsInFlight[key] { return try await running.value }
        let task = Task { try await self.loadChart(id: id, currency: currency, range: range, key: key, epoch: epoch) }
        chartsInFlight[key] = task
        defer {
            // So a propria entrada: depois de um apagar no meio, a de um pedido novo fica.
            if chartsInFlight[key] == task { chartsInFlight[key] = nil }
            if range == .day, current(epoch) { painted["\(id):\(currency)"] = now() }
        }
        let snapshot = try await task.value
        // O grafico da pool de DEX nunca volta como "ultimo bom": so o do CoinGecko e o da OKX (auditoria de 17/12/2026, B-L1).
        if range == .day, !snapshot.isStale, snapshot.source != .geckoTerminal, current(epoch) {
            pageMemory.record(day: snapshot.points, at: snapshot.fetchedAt, key: "\(id):\(currency)", now: now())
        }
        return snapshot
    }

    /// Os graficos sendo pedidos agora, pela chave do cache.
    private var chartsInFlight: [String: Task<ChartSnapshot, Error>] = [:]

    /// O CoinGecko e a reserva ao mesmo tempo (`hedged`, 17/12/2026). Antes era em fila: o CoinGecko ate o prazo de 10 s,
    /// depois a OKX, depois a pool de DEX, e o USDT da conversao de novo no CoinGecko por mais 10 s. Medido com o CoinGecko
    /// sem responder: 21,9 s ate o grafico da Volt Inu. A resposta do CoinGecko que chega depois da reserva fica no cache.
    private func loadChart(id: String, currency: String, range: ChartRange, key: String, epoch: Int) async throws -> ChartSnapshot {
        // "Tudo": o CoinGecko e o CoinPaprika sem chave so entregam os ultimos 365 dias. A
        // historia inteira vem, semana a semana, da Kraken e da OKX, as duas em paralelo, e
        // fica a serie que comeca mais cedo: na OKX o BTC so existe desde 2017, e as
        // stablecoins nem estao (visto pelo dono, 17/10/2026); na Kraken o BTC vai a 2013 e
        // o USDT a 2017, mas a BNB so a 2025. O CoinGecko, de um ano, fica de reserva.
        if range == .all, let (points, source) = await fullHistory(id: id, currency: currency, epoch: epoch) {
            let fresh = ChartSnapshot(points: points, fetchedAt: now(), source: source, isStale: false)
            if current(epoch) { charts[key] = fresh }
            return fresh
        }
        let primary = geckoOut ? nil : Task {
            let points = try await self.fromGecko { try await self.geckoChart(id: id, currency: currency, range: range) }
            let fresh = ChartSnapshot(points: points, fetchedAt: self.now(), source: .coingecko, isStale: false)
            if self.current(epoch) { self.charts[key] = fresh }
            return fresh
        }
        // A OKX nao tem a moeda (Volt Inu, BNB Frog e quase todo token pequeno): a pool de DEX de um contrato que o app conhece
        // para este id (a lista conferida, ou o que o CoinGecko confirmou), como na falta do CoinGecko (relato do dono,
        // 23/10/2026).
        let hasReserve = Self.okxSymbols[id] != nil || !contractAssets(forID: id).isEmpty
        var reserve: (@Sendable () async throws -> ChartSnapshot)?
        if hasReserve { reserve = { try await self.reserveChart(id: id, currency: currency, range: range, epoch: epoch) } }
        do {
            let fresh = try await hedged(primary, reserve: reserve)
            if fresh.source != .coingecko {
                // A reserva ganhou, mas o do CoinGecko pode ter chegado no mesmo instante: o dele fica.
                if let kept = charts[key], kept.source == .coingecko, !kept.isStale,
                   now().timeIntervalSince(kept.fetchedAt) < Self.chartLifetime(range) { return kept }
                if current(epoch) { charts[key] = fresh }
            }
            return fresh
        } catch {
            guard let last = charts[key] else { throw error }
            let stale = ChartSnapshot(points: last.points, fetchedAt: last.fetchedAt, source: last.source, isStale: true)
            if current(epoch) { charts[key] = stale }
            return stale
        }
    }

    /// A reserva do grafico de uma moeda com id: as velas da OKX, se ela lista a moeda; senao (ou sem resposta), a pool de DEX.
    private func reserveChart(id: String, currency: String, range: ChartRange, epoch: Int) async throws -> ChartSnapshot {
        if Self.okxSymbols[id] != nil, let points = try? await okxChart(id: id, currency: currency, range: range, epoch: epoch) {
            return ChartSnapshot(points: points, fetchedAt: now(), source: .okx, isStale: false)
        }
        guard let dex = await dexReserve(id: id, currency: currency, range: range, epoch: epoch) else { throw HTTPClient.Failure.offline }
        return dex
    }

    /// A pagina da moeda pediu algo agora: a lista do Mercado espera `foregroundHold` antes de pedir ao CoinGecko de novo.
    private func noteForeground() { foregroundUntil = now().addingTimeInterval(Self.foregroundHold) }

    static let foregroundHold: TimeInterval = 20

    /// Os contratos conhecidos de um id do CoinGecko, nas redes que o GeckoTerminal tem: os
    /// da lista conferida e os que o CoinGecko confirmou pelo contrato.
    func contractAssets(forID id: String) -> [Asset] {
        var seen = Set<String>()
        return (TokenRegistry.tokens.filter { $0.coingeckoID == id } + (learnedContracts[id] ?? [])).filter { asset in
            guard case .token = asset.kind, Self.geckoTerminalNetworks[asset.chainID] != nil else { return false }
            return seen.insert(asset.id).inserted
        }
    }

    private func learnContract(_ asset: Asset, id: String) {
        guard case .token = asset.kind, !(learnedContracts[id] ?? []).contains(where: { $0.id == asset.id }) else { return }
        learnedContracts[id, default: []].append(asset)
    }

    /// O grafico de uma moeda com id pela pool de DEX do contrato: a primeira das tres
    /// primeiras redes que tiver pool acima do minimo.
    private func dexReserve(id: String, currency: String, range: ChartRange, epoch: Int) async -> ChartSnapshot? {
        for asset in contractAssets(forID: id).prefix(3) {
            if let chart = try? await dexChart(asset, currency: currency, range: range, epoch: epoch), chart.snapshot.points.count >= 2,
               let last = chart.snapshot.points.last?.price, agreesWithReference(last, id: id, currency: currency) {
                return chart.snapshot
            }
        }
        return nil
    }

    /// O historico de um token pelo contrato (`/coins/{rede}/contract/{contrato}/market_chart`),
    /// para o que nao tem id na lista nem foi reconhecido: um token com aviso do CoinGecko
    /// continua sem reconhecimento (logo, nome e confianca), mas o grafico de preco e o do
    /// proprio contrato e pode aparecer. Sem contingencia da OKX: ela nao lista por contrato.
    public func contractChartSnapshot(_ asset: Asset, currency: String, range: ChartRange) async throws -> ChartSnapshot {
        try await contractChartSnapshot(asset, currency: currency, range: range, epoch: eraseEpoch)
    }

    private func contractChartSnapshot(_ asset: Asset, currency: String, range: ChartRange, epoch: Int) async throws -> ChartSnapshot {
        guard case .token(let contract) = asset.kind, let platform = Self.tokenPlatforms[asset.chainID]?.gecko else {
            throw HTTPClient.Failure.invalidResponse
        }
        let key = "contrato:\(asset.id):\(currency):\(range.rawValue)"
        if let cached = charts[key], !cached.isStale, now().timeIntervalSince(cached.fetchedAt) < Self.chartLifetime(range) { return cached }
        do {
            let path = "coins/\(platform)/contract/\(TokenRecognitionRules.canonical(contract, chainID: asset.chainID))/market_chart"
            let points = try await fromGecko { try await self.geckoChart(path: path, currency: currency, range: range) }
            let fresh = ChartSnapshot(points: points, fetchedAt: now(), source: .coingecko, isStale: false)
            if current(epoch) { charts[key] = fresh }
            return fresh
        } catch {
            guard let last = charts[key] else { throw error }
            let stale = ChartSnapshot(points: last.points, fetchedAt: last.fetchedAt, source: last.source, isStale: true)
            if current(epoch) { charts[key] = stale }
            return stale
        }
    }

    /// O grafico de um token fora da lista: pelo contrato no CoinGecko; se o CoinGecko nao
    /// lista o contrato, pela pool de DEX com mais liquidez no GeckoTerminal. Erro de
    /// limite ou de rede sobe: a tela tenta de novo.
    ///
    /// As duas fontes sao perguntadas ao mesmo tempo e vale a primeira que responder: o
    /// CoinGecko sem chave fica de fora por minutos depois de um limite, e esperar por
    /// ele deixava o grafico de um token como o BNB Frog Inu demorando (relato do dono,
    /// 14/10/2026). A tela diz de qual fonte veio.
    public func tokenChart(_ asset: Asset, currency: String, range: ChartRange) async throws -> TokenChart {
        enum Answer: Sendable {
            case chart(TokenChart)
            /// A fonte respondeu que nao tem o token (CoinGecko sem o contrato, nenhuma
            /// pool com liquidez).
            case absent
            case failed(Error)
        }
        func classify(_ error: Error) -> Answer {
            switch error {
            case HTTPClient.Failure.status(404), HTTPClient.Failure.invalidResponse: return .absent
            default: return .failed(error)
            }
        }
        let epoch = eraseEpoch
        return try await withThrowingTaskGroup(of: Answer.self) { group in
            group.addTask {
                do {
                    let snapshot = try await self.contractChartSnapshot(asset, currency: currency, range: range, epoch: epoch)
                    return .chart(TokenChart(snapshot: snapshot, pool: nil))
                } catch { return classify(error) }
            }
            group.addTask {
                do { return .chart(try await self.dexChart(asset, currency: currency, range: range, epoch: epoch)) }
                catch { return classify(error) }
            }
            var absent = 0
            var lastError: Error?
            for try await answer in group {
                switch answer {
                case .chart(let chart):
                    group.cancelAll()
                    if range == .day, !chart.snapshot.isStale, chart.pool == nil, self.current(epoch) {
                        self.rememberContractDay(asset, currency: currency, chart.snapshot)
                    }
                    return chart
                case .absent:
                    absent += 1
                case .failed(let error):
                    lastError = error
                }
            }
            // As duas disseram que nao tem: sem grafico. Senao, limite ou rede: a tela tenta de novo.
            if absent == 2 { throw HTTPClient.Failure.status(404) }
            throw lastError ?? HTTPClient.Failure.status(404)
        }
    }

    /// As redes do GeckoTerminal (`/networks`, conferido em 12/10/2026). A Asset Hub da
    /// Polkadot nao esta la.
    static let geckoTerminalNetworks: [String: String] = [
        "ethereum": "eth", "bnb": "bsc", "polygon": "polygon_pos", "arbitrum": "arbitrum", "base": "base", "optimism": "optimism",
        "avalanche": "avax", "solana": "solana", "linea": "linea", "sonic": "sonic", "celo": "celo", "unichain": "unichain",
        "xlayer": "x-layer", "plasma": "plasma", "tron": "tron", "ton": "ton", "sui": "sui-network", "aptos": "aptos",
        "near": "near", "cardano": "cardano",
    ]

    /// Abaixo disso a pool e pequena demais: qualquer um cria uma pool com centavos e
    /// desenha o preco que quiser. Mesmo acima, o preco de DEX so desenha o grafico; o
    /// saldo total so usa preco de fonte que lista o contrato (`tokenQuotes`).
    static let dexMinimumReserveUSD: Double = 5_000

    /// O grafico pela pool de DEX com mais liquidez do token, em dolar convertido pela
    /// cotacao do USDT na moeda pedida, como a contingencia da OKX.
    public func dexChart(_ asset: Asset, currency: String, range: ChartRange) async throws -> TokenChart {
        try await dexChart(asset, currency: currency, range: range, epoch: eraseEpoch)
    }

    private func dexChart(_ asset: Asset, currency: String, range: ChartRange, epoch: Int) async throws -> TokenChart {
        guard case .token(let contract) = asset.kind, let network = Self.geckoTerminalNetworks[asset.chainID] else {
            throw HTTPClient.Failure.invalidResponse
        }
        let token = TokenRecognitionRules.canonical(contract, chainID: asset.chainID)
        let key = "dex:\(asset.id):\(currency):\(range.rawValue)"
        guard let pool = try await dexPool(network: network, token: token, assetID: asset.id, epoch: epoch) else {
            throw HTTPClient.Failure.status(404)
        }
        if let cached = charts[key], now().timeIntervalSince(cached.fetchedAt) < Self.chartLifetime(range) {
            return TokenChart(snapshot: cached, pool: pool.info)
        }
        // A conversao do dolar sai junto com as velas, e nao depois delas.
        let rateTask = Task { try await self.usdRate(currency, epoch: epoch) }
        let (timeframe, aggregate, limit, window): (String, String, Int, TimeInterval) = {
            switch range {
            case .day: return ("minute", "15", 96, 86_400)
            case .week: return ("hour", "1", 168, 7 * 86_400)
            case .month: return ("hour", "4", 180, 30 * 86_400)
            case .year: return ("day", "1", 365, 365 * 86_400)
            case .all: return ("day", "1", 1000, .infinity)
            }
        }()
        // "Tudo": as velas diarias em paginas de 1000, para tras ("before_timestamp"), ate
        // tres paginas: a historia da pool, e nao so os ultimos 1000 dias.
        var rows: [JSONValue] = []
        for _ in 0..<(range == .all ? 3 : 1) {
            var query = [("aggregate", aggregate), ("limit", String(limit)), ("currency", "usd"), ("token", token)]
            // Numero fora do que um Int guarda (ou NaN) nao derruba o app (auditoria de 31/10/2026).
            if let oldest = rows.compactMap({ $0[0]?.doubleValue }).min(), let seconds = Int(exactly: oldest.rounded(.down)) {
                query.append(("before_timestamp", String(seconds)))
            }
            let json = try await get(JSONValue.self, Self.url(Self.geckoTerminal, "networks/\(network)/pools/\(pool.address)/ohlcv/\(timeframe)", query))
            guard let page = json["data"]?["attributes"]?["ohlcv_list"]?.arrayValue else { throw HTTPClient.Failure.invalidResponse }
            rows += page
            if page.count < limit { break }
        }
        let rate = try await rateTask.value
        guard rate > 0 else { throw HTTPClient.Failure.invalidResponse }
        let start = now().addingTimeInterval(-window)
        // As velas so existem quando houve negocio: 96 velas de 15 min podem cobrir dias.
        let all = rows.compactMap { row -> PricePoint? in
            guard let ts = row[0]?.doubleValue, let close = row[4]?.doubleValue, close.isFinite, close > 0 else { return nil }
            return PricePoint(time: Date(timeIntervalSince1970: ts), price: close * rate)
        }
        .sorted { $0.time < $1.time }
        var points = all.filter { $0.time >= start }
        // Periodo sem negocio: o preco ficou parado no da ultima vela de antes. A linha comeca
        // nele e vai ate agora, reta, em vez de "sem historico" (visto no BNB Frog,
        // 17/10/2026).
        if window.isFinite, let before = all.last(where: { $0.time < start }) {
            points.insert(PricePoint(time: start, price: before.price), at: 0)
        }
        if let last = points.last, now().timeIntervalSince(last.time) > 60 {
            points.append(PricePoint(time: now(), price: last.price))
        }
        let snapshot = ChartSnapshot(points: points, fetchedAt: now(), source: .geckoTerminal, isStale: false)
        if current(epoch) { charts[key] = snapshot }
        return TokenChart(snapshot: snapshot, pool: pool.info)
    }

    /// A pool do token com mais liquidez, acima do minimo. `nil`: nenhuma serve.
    ///
    /// A mesma resposta traz o preco em dolar do token na pool (`base_token_price_usd` ou `quote_token_price_usd`), guardado
    /// para o preco de reserva da pagina (`dexQuote`). `fresh`: pede de novo mesmo com a pool guardada, pelo preco de agora.
    private func dexPool(network: String, token: String, assetID: String, fresh: Bool = false,
                         epoch: Int) async throws -> (address: String, info: DexPool)? {
        if !fresh, let cached = dexPools[assetID], now().timeIntervalSince(cached.at) < 1800 { return cached.pool }
        // O grafico e o preco da pagina pedem a mesma lista de pools ao mesmo tempo: sai uma vez so.
        if let running = poolsInFlight[assetID] { return try await running.value }
        let task = Task { try await self.fetchDexPool(network: network, token: token, assetID: assetID, epoch: epoch) }
        poolsInFlight[assetID] = task
        defer { if poolsInFlight[assetID] == task { poolsInFlight[assetID] = nil } }
        return try await task.value
    }

    private var poolsInFlight: [String: Task<(address: String, info: DexPool)?, Error>] = [:]

    private func fetchDexPool(network: String, token: String, assetID: String, epoch: Int) async throws -> (address: String, info: DexPool)? {
        let json = try await get(JSONValue.self, Self.url(Self.geckoTerminal, "networks/\(network)/tokens/\(token)/pools", [("page", "1")]))
        guard let list = json["data"]?.arrayValue else { throw HTTPClient.Failure.invalidResponse }
        let id = "\(network)_\(token)".lowercased()
        var best: (address: String, info: DexPool)?
        var bestPrice: (usd: Double, change: Double?)?
        for entry in list {
            guard let attributes = entry["attributes"], let address = attributes["address"]?.stringValue,
                  let reserve = attributes["reserve_in_usd"]?.stringValue.flatMap(Double.init), reserve.isFinite,
                  reserve >= Self.dexMinimumReserveUSD, reserve > (best?.info.reserveUSD ?? 0)
            else { continue }
            let base = entry["relationships"]?["base_token"]?["data"]?["id"]?.stringValue?.lowercased()
            let quote = entry["relationships"]?["quote_token"]?["data"]?["id"]?.stringValue?.lowercased()
            guard base == id || quote == id, base != quote else { continue }
            // A outra ponta tem de ser um token da lista conferida desta rede, ou o embrulhado da moeda da rede: uma pool do
            // token com um token que alguem cunhou informa a liquidez que quiser (auditoria de 17/12/2026, B-L1).
            guard let other = base == id ? quote : base, Self.isTrustedCounter(other, network: network) else { continue }
            let dex = entry["relationships"]?["dex"]?["data"]?["id"]?.stringValue ?? ""
            best = (address, DexPool(name: Self.clean(attributes["name"]?.stringValue ?? ""), dex: Self.dexName(dex), reserveUSD: reserve))
            // A variacao de 24 h do GeckoTerminal e a do token base da pool: so vale quando o token e a base.
            let isBase = base == id
            let usd = attributes[isBase ? "base_token_price_usd" : "quote_token_price_usd"]?.stringValue.flatMap(Double.init)
            if let usd, usd.isFinite, usd > 0 {
                let change = isBase ? attributes["price_change_percentage"]?["h24"]?.stringValue.flatMap(Double.init).flatMap(Self.finite) : nil
                bestPrice = (usd, change)
            } else {
                bestPrice = nil
            }
        }
        guard current(epoch) else { return best }
        dexPools[assetID] = (now(), best)
        if let bestPrice { dexPrices[assetID] = (now(), bestPrice.usd, bestPrice.change) } else { dexPrices[assetID] = nil }
        return best
    }

    /// O embrulhado da moeda da rede que nao esta na `TokenRegistry`: o wSOL (o mint nativo do programa Token da Solana). Nas
    /// redes EVM, os embrulhados que o app usa ja estao na lista (WETH, WBNB, WPOL, WAVAX, WXPL).
    static let wrappedNativeTokens: [String: String] = ["solana": "So11111111111111111111111111111111111111112"]

    /// Os ids do GeckoTerminal ("rede_contrato", em minusculas) aceitos como a outra ponta de uma pool: os contratos da lista
    /// conferida e o embrulhado da moeda, por rede.
    static let trustedCounters: Set<String> = {
        var ids = Set<String>()
        for asset in TokenRegistry.tokens {
            guard case .token(let contract) = asset.kind, let network = geckoTerminalNetworks[asset.chainID] else { continue }
            ids.insert("\(network)_\(TokenRecognitionRules.canonical(contract, chainID: asset.chainID))".lowercased())
        }
        for (chainID, address) in wrappedNativeTokens {
            if let network = geckoTerminalNetworks[chainID] { ids.insert("\(network)_\(address)".lowercased()) }
        }
        return ids
    }()

    static func isTrustedCounter(_ id: String?, network: String) -> Bool {
        guard let id, id.hasPrefix("\(network.lowercased())_"), id.count > network.count + 1 else { return false }
        return trustedCounters.contains(id)
    }

    /// "pancakeswap_v2" vira "PancakeSwap v2".
    static func dexName(_ id: String) -> String {
        let known = ["pancakeswap": "PancakeSwap", "uniswap": "Uniswap", "sushiswap": "SushiSwap", "aerodrome": "Aerodrome",
                     "velodrome": "Velodrome", "raydium": "Raydium", "orca": "Orca", "meteora": "Meteora", "pumpswap": "PumpSwap",
                     "camelot": "Camelot", "quickswap": "QuickSwap", "traderjoe": "Trader Joe", "curve": "Curve", "balancer": "Balancer"]
        let words = id.split(whereSeparator: { $0 == "_" || $0 == "-" }).map(String.init)
        guard let first = words.first else { return "DEX" }
        let rest = words.dropFirst().filter { !["bsc", "eth", "base", "arbitrum", "polygon", "avalanche", "solana"].contains($0) }
        return Self.clean(([known[first] ?? first.capitalized] + rest).joined(separator: " "))
    }

    /// O aviso publico que o CoinGecko poe no token deste contrato (risco de contrato,
    /// listagem em teste), em texto puro. `nil`: sem aviso ou sem listagem. Erro: o
    /// CoinGecko nao respondeu (limite), e a tela tenta de novo.
    public func contractNotice(_ asset: Asset) async throws -> String? {
        guard let coin = try await contractCoin(asset) else { return nil }
        let text = (coin.public_notice ?? "").replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let clean = String(String(text.unicodeScalars.filter { !Self.forbidden.contains($0) }).prefix(400))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty { return clean }
        return coin.preview_listing == true ? "Listed as a preview on CoinGecko." : nil
    }

    private func geckoChart(id: String, currency: String, range: ChartRange) async throws -> [PricePoint] {
        try await geckoChart(path: "coins/\(id)/market_chart", currency: currency, range: range)
    }

    private func geckoChart(path: String, currency: String, range: ChartRange) async throws -> [PricePoint] {
        let url = Self.url(Self.gecko, path, [("vs_currency", currency), ("days", range.days)])
        let raw = try await get(GeckoChart.self, url)
        let points = raw.prices.compactMap { pair -> PricePoint? in
            guard pair.count == 2, pair[1].isFinite, pair[1] > 0 else { return nil }
            return PricePoint(time: Date(timeIntervalSince1970: pair[0] / 1000), price: pair[1])
        }
        guard !points.isEmpty else { throw HTTPClient.Failure.invalidResponse }
        return points
    }

    private struct GeckoChart: Decodable { let prices: [[Double]] }

    /// A historia inteira pela Kraken e pela OKX, a que comeca mais cedo; nil sem nenhuma.
    func fullHistory(id: String, currency: String, epoch: Int? = nil) async -> ([PricePoint], MarketSource)? {
        async let kraken = Self.krakenPairs[id] == nil ? nil : try? await krakenChart(id: id, currency: currency, epoch: epoch)
        async let okx = Self.okxSymbols[id] == nil ? nil : try? await okxChart(id: id, currency: currency, range: .all, epoch: epoch)
        let options = [(await kraken, MarketSource.kraken), (await okx, MarketSource.okx)].compactMap { pair -> ([PricePoint], MarketSource)? in
            guard let points = pair.0, !points.isEmpty else { return nil }
            return (points, pair.1)
        }
        return options.min { ($0.0.first?.time ?? .distantFuture) < ($1.0.first?.time ?? .distantFuture) }
    }

    /// Velas semanais da Kraken em dolar (`OHLC`, `interval=10080`: as ultimas 720 semanas,
    /// mais que a historia de qualquer par la), convertidas pela cotacao do USDT na moeda pedida.
    func krakenChart(id: String, currency: String, epoch: Int? = nil) async throws -> [PricePoint] {
        guard let pair = Self.krakenPairs[id] else { throw HTTPClient.Failure.offline }
        let json = try await get(JSONValue.self, Self.url(Self.kraken, "OHLC", [("pair", pair), ("interval", "10080")]))
        let rows = try Self.parseKraken(json)
        let rate = try await usdRate(currency, epoch: epoch)
        guard rate > 0 else { throw HTTPClient.Failure.invalidResponse }
        return rows.map { PricePoint(time: $0.time, price: $0.close * rate) }
    }

    /// `{"error": [], "result": {"<par>": [[tempo, abertura, maxima, minima, fechamento, ...]], "last": ...}}`:
    /// o fechamento de cada vela, da mais antiga para a mais nova.
    static func parseKraken(_ json: JSONValue) throws -> [(time: Date, close: Double)] {
        if let errors = json["error"]?.arrayValue, !errors.isEmpty { throw HTTPClient.Failure.invalidResponse }
        guard case .object(let result)? = json["result"],
              let rows = result.first(where: { $0.key != "last" })?.value.arrayValue
        else { throw HTTPClient.Failure.invalidResponse }
        let points = rows.compactMap { row -> (time: Date, close: Double)? in
            guard let ts = row[0]?.doubleValue, let close = row[4]?.stringValue.flatMap(Double.init), close.isFinite, close > 0 else { return nil }
            return (Date(timeIntervalSince1970: ts), close)
        }
        .sorted { $0.time < $1.time }
        guard !points.isEmpty else { throw HTTPClient.Failure.invalidResponse }
        return points
    }

    /// Os pares em dolar da Kraken, conferidos ao vivo em 17/10/2026 (a primeira vela semanal
    /// de cada um: BTC e LTC 2013, ETH 2015, XLM e XRP 2017, USDT 2017, USDC 2020).
    static let krakenPairs: [String: String] = [
        "bitcoin": "XBTUSD", "ethereum": "ETHUSD", "solana": "SOLUSD", "ripple": "XRPUSD", "stellar": "XLMUSD", "tron": "TRXUSD",
        "litecoin": "LTCUSD", "dogecoin": "XDGUSD", "cardano": "ADAUSD", "polkadot": "DOTUSD", "chainlink": "LINKUSD",
        "uniswap": "UNIUSD", "avalanche-2": "AVAXUSD", "tether": "USDTUSD", "usd-coin": "USDCUSD", "dai": "DAIUSD",
        "binancecoin": "BNBUSD", "the-open-network": "TONUSD", "near": "NEARUSD", "aptos": "APTUSD", "sui": "SUIUSD",
        "polygon-ecosystem-token": "POLUSD", "arbitrum": "ARBUSD", "optimism": "OPUSD", "celo": "CELOUSD", "shiba-inu": "SHIBUSD",
        "pepe": "PEPEUSD", "wrapped-bitcoin": "WBTCUSD", "okb": "OKBUSD", "sonic-3": "SUSD", "plasma": "XPLUSD",
        "ethena-usde": "USDEUSD", "paypal-usd": "PYUSDUSD",
    ]

    /// Contingencia de historico: velas publicas da OKX em USDT, convertidas pela
    /// cotacao do USDT na moeda pedida.
    private func okxChart(id: String, currency: String, range: ChartRange, epoch: Int? = nil) async throws -> [PricePoint] {
        guard let symbol = Self.okxSymbols[id] else { throw HTTPClient.Failure.offline }
        let (bar, limit): (String, Int) = {
            switch range {
            case .day: return ("15m", 96)
            case .week: return ("1H", 168)
            case .month: return ("4H", 180)
            case .year: return ("1D", 300)
            case .all: return ("1W", 300)
            }
        }()
        // "Tudo" pede a historia inteira: a OKX entrega uma pagina por vez, da mais nova para
        // a mais velha; a seguinte comeca antes da vela mais antiga ("after"). Quatro paginas
        // de 300 semanas passam de 20 anos, mais do que qualquer par existe.
        var rows: [JSONValue] = []
        for _ in 0..<(range == .all ? 4 : 1) {
            var query = [("instId", "\(symbol)-USDT"), ("bar", bar), ("limit", String(limit))]
            if let oldest = rows.last?[0]?.stringValue { query.append(("after", oldest)) }
            let json = try await get(JSONValue.self, Self.url(Self.okx, "market/history-candles", query))
            guard let page = json["data"]?.arrayValue else { throw HTTPClient.Failure.invalidResponse }
            rows += page
            if page.count < limit { break }
        }
        let rate = try await usdRate(currency, epoch: epoch)
        guard rate > 0 else { throw HTTPClient.Failure.invalidResponse }
        let points = rows.compactMap { row -> PricePoint? in
            guard let ts = row[0]?.stringValue.flatMap(Double.init), let close = row[4]?.stringValue.flatMap(Double.init),
                  close.isFinite, close > 0 else { return nil }
            return PricePoint(time: Date(timeIntervalSince1970: ts / 1000), price: close * rate)
        }
        .sorted { $0.time < $1.time }
        guard !points.isEmpty else { throw HTTPClient.Failure.invalidResponse }
        return points
    }

    static let okxSymbols: [String: String] = [
        "bitcoin": "BTC", "ethereum": "ETH", "solana": "SOL", "ripple": "XRP", "stellar": "XLM", "tron": "TRX",
        "the-open-network": "TON", "litecoin": "LTC", "dogecoin": "DOGE", "binancecoin": "BNB", "avalanche-2": "AVAX",
        "polygon-ecosystem-token": "POL", "chainlink": "LINK", "uniswap": "UNI", "arbitrum": "ARB", "optimism": "OP",
        "plasma": "XPL", "okb": "OKB", "sonic-3": "S", "celo": "CELO", "cardano": "ADA", "polkadot": "DOT",
        "near": "NEAR", "aptos": "APT", "sui": "SUI",
    ]

    // MARK: A pagina da moeda (17/12/2026)

    /// O preco da pagina de uma moeda com id: o CoinGecko e, se ele nao responder em 1,5 s, estiver de fora ou falhar, a
    /// reserva ao mesmo tempo (`hedged`): o CoinPaprika para quem ele lista, senao o preco da pool de DEX de um contrato que o
    /// app conhece para o id (a lista conferida, ou o que o CoinGecko confirmou). A Volt Inu nao esta no CoinPaprika: com o
    /// CoinGecko de castigo, a pagina ficava sem preco nenhum (relato do dono, 17/12/2026).
    ///
    /// O preco da pool so serve a esta pagina: nunca entra nas cotacoes da carteira (`quotes`) nem no saldo total, como o
    /// grafico de DEX (`dexMinimumReserveUSD`). A resposta boa fica na memoria da pagina (`lastKnown`).
    public func pageQuote(id: String, currency: String) async throws -> PageQuote {
        noteForeground()
        let key = "\(id):\(currency)"
        let epoch = eraseEpoch
        defer { if current(epoch) { painted[key] = now() } }
        if let entry = prices[currency]?[id], now().timeIntervalSince(entry.at) < Self.quoteLifetime {
            let dated = DatedQuote(quote: entry.quote, fetchedAt: entry.at)
            pageMemory.record(quote: dated, key: key, now: now())
            return PageQuote(quote: entry.quote, fetchedAt: entry.at, fromPool: false)
        }
        let primary = geckoOut ? nil : Task { () throws -> PageQuote in
            let found = try await self.fromGecko { try await self.geckoQuotes(ids: [id], currency: currency, epoch: epoch) }
            self.remember(found, currency: currency, epoch: epoch)
            guard let quote = found[id] else { throw HTTPClient.Failure.status(404) }
            return PageQuote(quote: quote, fetchedAt: self.now(), fromPool: false)
        }
        let canReserve = paprikaID(for: id) != nil || !contractAssets(forID: id).isEmpty
        var reserve: (@Sendable () async throws -> PageQuote)?
        if canReserve { reserve = { try await self.reserveQuote(id: id, currency: currency, epoch: epoch) } }
        let found = try await hedged(primary, reserve: reserve)
        // O preco da pool de DEX nunca volta como "ultimo bom" (auditoria de 17/12/2026, B-L1): so o do CoinGecko e o do
        // CoinPaprika ficam na memoria da pagina.
        if !found.fromPool, current(epoch) {
            pageMemory.record(quote: DatedQuote(quote: found.quote, fetchedAt: found.fetchedAt), key: key, now: now())
        }
        return found
    }

    /// A reserva do preco da pagina: o CoinPaprika, se lista a moeda; senao (ou sem resposta), a pool de DEX das tres
    /// primeiras redes com contrato conhecido, se o preco dela nao se afasta mais de 20% do ultimo do CoinGecko ou do
    /// CoinPaprika que o app tem desta moeda (`dexAgreement`).
    private func reserveQuote(id: String, currency: String, epoch: Int) async throws -> PageQuote {
        if paprikaID(for: id) != nil, let found = try? await paprikaQuotes(ids: [id], currency: currency)[id] {
            remember([id: found], currency: currency, epoch: epoch)
            return PageQuote(quote: found, fetchedAt: now(), fromPool: false)
        }
        for asset in contractAssets(forID: id).prefix(3) {
            guard let pool = try? await dexQuote(asset, currency: currency, epoch: epoch),
                  agreesWithReference(pool.quote.price, id: id, currency: currency)
            else { continue }
            return PageQuote(quote: pool.quote, fetchedAt: pool.fetchedAt, fromPool: true)
        }
        throw HTTPClient.Failure.offline
    }

    /// Quanto o preco de uma pool de DEX pode se afastar do ultimo preco do CoinGecko ou do CoinPaprika da moeda: uma pool
    /// montada com um token que alguem cunhou pode informar a liquidez que quiser, e o preco dela nao vira o da moeda.
    static let dexAgreement = 0.20

    /// O preco (ou o ultimo ponto do grafico) da pool concorda com o ultimo do CoinGecko ou do CoinPaprika desta moeda, se o
    /// app tem um das ultimas 24 horas. Sem referencia, passa: a tela diz que e preco de pool de DEX.
    private func agreesWithReference(_ value: Double, id: String, currency: String) -> Bool {
        guard value.isFinite, value > 0 else { return false }
        guard let entry = prices[currency]?[id], now().timeIntervalSince(entry.at) < LastKnownQuotes.maxAge,
              entry.quote.price.isFinite, entry.quote.price > 0
        else { return true }
        return Self.dexAgrees(value, reference: entry.quote.price)
    }

    /// A regra de `dexAgreement` contra uma referencia que o chamador ja tem (o ultimo ponto da linha do CoinGecko na tela, o
    /// "Tudo" da pagina da moeda; auditoria de 17/12/2026, L6): os dois finitos e positivos, e o da pool a no maximo 20% dela.
    public static func dexAgrees(_ value: Double, reference: Double) -> Bool {
        guard value.isFinite, value > 0, reference.isFinite, reference > 0 else { return false }
        return abs(value / reference - 1) <= dexAgreement
    }

    /// O teto de um preco convertido da pool: acima disso e numero quebrado, e nao chega a tela.
    static let dexPriceCeiling: Double = 1e9

    /// O preco do token na pool de DEX com mais liquidez (acima do minimo), em dolar convertido pelo USDT. A pool ja escolhida
    /// vale 30 minutos; o preco, 30 s, e depois a lista de pools e pedida de novo.
    func dexQuote(_ asset: Asset, currency: String, epoch: Int? = nil) async throws -> DatedQuote {
        let epoch = epoch ?? eraseEpoch
        guard case .token(let contract) = asset.kind, let network = Self.geckoTerminalNetworks[asset.chainID] else {
            throw HTTPClient.Failure.invalidResponse
        }
        let rateTask = Task { try await self.usdRate(currency, epoch: epoch) }
        if dexPrices[asset.id].map({ now().timeIntervalSince($0.at) >= Self.quoteLifetime }) ?? true {
            let token = TokenRecognitionRules.canonical(contract, chainID: asset.chainID)
            guard try await dexPool(network: network, token: token, assetID: asset.id, fresh: true, epoch: epoch) != nil else {
                rateTask.cancel()
                throw HTTPClient.Failure.status(404)
            }
        }
        guard let price = dexPrices[asset.id] else {
            rateTask.cancel()
            throw HTTPClient.Failure.status(404)
        }
        let rate = try await rateTask.value
        // Finito, positivo e abaixo do teto, ou nada (auditoria de 17/12/2026, B-I2).
        let value = price.usd * rate
        guard rate.isFinite, rate > 0, value.isFinite, value > 0, value < Self.dexPriceCeiling else { throw HTTPClient.Failure.invalidResponse }
        return DatedQuote(quote: Quote(price: value, change24h: price.change.flatMap(Self.finite)), fetchedAt: price.at)
    }

    /// Quanto vale um dolar (o USDT) na moeda pedida, para as reservas que respondem em dolar (OKX, Kraken, GeckoTerminal).
    /// Vale a cotacao guardada de ate uma hora: o que muda e o cambio, que nao anda em minutos o bastante para desenhar outro
    /// grafico. Antes cada reserva pedia o USDT de novo ao CoinGecko, e com ele pendurado eram mais 10 s ate o grafico. Os
    /// pedidos ao mesmo tempo esperam o mesmo.
    ///
    /// `epoch`: the caller's (a reserve chart or a pool price that started before an erase), so the USDT it asks for is not
    /// cached after the erase (audit of 17/12/2026, L-5). A caller from before the erase never joins nor leaves a shared request.
    func usdRate(_ currency: String, epoch: Int? = nil) async throws -> Double {
        if currency == "usd" { return 1 }
        let epoch = epoch ?? eraseEpoch
        if let entry = prices[currency]?["tether"], now().timeIntervalSince(entry.at) < Self.rateLifetime, entry.quote.price > 0 {
            return entry.quote.price
        }
        let shared = current(epoch)
        if shared, let running = ratesInFlight[currency] { return try await running.value }
        let task = Task { () throws -> Double in
            let price = try await self.datedQuotes(ids: ["tether"], currency: currency, maxAge: nil, epoch: epoch)["tether"]?.quote.price ?? 0
            guard price.isFinite, price > 0 else { throw HTTPClient.Failure.invalidResponse }
            return price
        }
        guard shared else { return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() } }
        ratesInFlight[currency] = task
        defer { if ratesInFlight[currency] == task { ratesInFlight[currency] = nil } }
        return try await task.value
    }

    static let rateLifetime: TimeInterval = 3600

    private func rememberContractDay(_ asset: Asset, currency: String, _ snapshot: ChartSnapshot) {
        pageMemory.record(day: snapshot.points, at: snapshot.fetchedAt, key: "contrato:\(asset.id):\(currency)", now: now())
    }

    /// O ultimo preco e o ultimo grafico do dia bons desta moeda, para a pagina pintar na hora em que abre, enquanto o de
    /// agora chega. A tela nao mostra a idade (decisao do dono); se o de agora nao chega em `pagePatience`, ela diz que
    /// esta tentando de novo, com estes ainda na tela.
    public func lastKnown(id: String, currency: String) -> MarketPageMemory.Entry? {
        pageMemory.entry("\(id):\(currency)", now: now())
    }

    /// O mesmo, para o token sem id que a pagina desenha pelo contrato.
    public func lastKnown(contract asset: Asset, currency: String) -> MarketPageMemory.Entry? {
        pageMemory.entry("contrato:\(asset.id):\(currency)", now: now())
    }

    /// A memoria da pagina inteira, para o app guardar junto das cotacoes, no arquivo cifrado da carteira; e a volta dela ao
    /// abrir. Nada disto vai para outro lugar no aparelho: diz quais moedas o dono abriu.
    public func pageMemorySnapshot() -> MarketPageMemory { pageMemory }

    public func restorePageMemory(_ memory: MarketPageMemory) { pageMemory.merge(memory, now: now()) }

    /// Apaga tudo o que diz quais moedas o dono olhou: precos, graficos, detalhes, pools, a memoria da pagina e o
    /// `Retry-After` guardado. Ao trancar e ao apagar tudo (auditoria de 17/12/2026, B-I1).
    ///
    /// O pedido no ar nao volta ao cache (auditoria de 17/12/2026, L2): a epoca sobe, e quem escreve depois da espera pela rede
    /// confere a dele (`current`); os pedidos repartidos (as pools, o USDT das reservas, os graficos) sao cancelados.
    public func eraseCaches() {
        eraseEpoch &+= 1
        for task in poolsInFlight.values { task.cancel() }
        for task in ratesInFlight.values { task.cancel() }
        for task in chartsInFlight.values { task.cancel() }
        poolsInFlight = [:]
        ratesInFlight = [:]
        chartsInFlight = [:]
        prices = [:]
        lists = [:]
        charts = [:]
        dexPools = [:]
        details = [:]
        paprikaLists = [:]
        learnedPaprikaIDs = [:]
        knownImages = [:]
        pageMemory = MarketPageMemory()
        dexPrices = [:]
        painted = [:]
        tokenPrices = [:]
        contractCoins = [:]
        learnedContracts = [:]
        paprikaContracts = [:]
        foregroundUntil = nil
        clientHints?.erase()
    }

    /// O detalhe espera a primeira pintura da pagina (o grafico do dia que esta sendo pedido) ate `firstPaintWait`: o preco e
    /// o grafico gastam a cota primeiro, e o resto vem depois.
    private func awaitFirstPaint(id: String, currency: String) async {
        let key = "\(id):\(currency)"
        if let at = painted[key], now().timeIntervalSince(at) < 120 { return }
        let start = now()
        // A secao do grafico e o detalhe abrem juntos: um instante para o pedido do grafico chegar aqui primeiro.
        try? await Task.sleep(for: .milliseconds(120))
        while chartsInFlight["\(key):day"] != nil, now().timeIntervalSince(start) < Self.firstPaintWait, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    static let firstPaintWait: TimeInterval = 3

    /// Quando a pagina tenta de novo depois de uma falha: 2 s, 5 s, 15 s e dai a cada 30 s enquanto ela esta na tela
    /// (17/12/2026). Antes o grafico parava depois de 20, 45 e 90 s, e ficava vazio ate o dono sair e voltar.
    public static let pageRetryDelays: [TimeInterval] = [2, 5, 15, 30]

    /// A espera depois de `failures` falhas seguidas (1 ou mais).
    public static func pageRetryDelay(afterFailures failures: Int) -> TimeInterval {
        pageRetryDelays[min(max(failures, 1), pageRetryDelays.count) - 1]
    }

    /// Sem dado novo nesse tempo, a pagina diz que esta tentando de novo (com o ultimo na tela), ou, sem nada, oferece o
    /// Tentar de novo.
    public static let pagePatience: TimeInterval = 15

    // MARK: Detalhe da moeda

    /// Maxima e minima de 24 h, maxima historica, oferta, valor totalmente diluido e um
    /// "Sobre" curto. Pedido so quando a pagina da moeda abre, e guardado por 5 min.
    ///
    /// CoinGecko (`/coins/{id}`, sem tickers e sem dados de comunidade); sem ele, o
    /// CoinPaprika (`/tickers/{id}` e `/coins/{id}`), com maxima e minima de 24 h tiradas
    /// do grafico do dia. Sem os dois, o ultimo bom, marcado como antigo.
    public func coinDetails(id: String, currency: String) async throws -> MarketCoinDetails {
        let key = "\(id):\(currency)"
        if let cached = details[key], !cached.isStale, now().timeIntervalSince(cached.fetchedAt) < Self.detailLifetime { return cached }
        let epoch = eraseEpoch
        await awaitFirstPaint(id: id, currency: currency)
        // Audit of 17/12/2026, item 6: an erase (lock, erase all) that landed while this waited for the first paint sends nothing.
        guard current(epoch) else { throw CancellationError() }
        let fresh: MarketCoinDetails
        do {
            // Moeda que o CoinPaprika lista: ele sai junto se o CoinGecko demorar, como o preco e o grafico.
            let primary = geckoOut ? nil : Task {
                let found = try await self.fromGecko { try await self.geckoDetails(id: id, currency: currency, epoch: epoch) }
                if self.current(epoch) { self.details[key] = found }
                return found
            }
            var reserve: (@Sendable () async throws -> MarketCoinDetails)?
            if paprikaID(for: id) != nil { reserve = { try await self.paprikaDetails(id: id, currency: currency, epoch: epoch) } }
            fresh = try await hedged(primary, reserve: reserve)
        } catch {
            do {
                // A reserva ja correu junto (e falhou): nao pede de novo.
                guard paprikaID(for: id) == nil, current(epoch) else { throw error }
                fresh = try await paprikaDetails(id: id, currency: currency, epoch: epoch)
            } catch {
                guard var last = details[key] else { throw error }
                last.isStale = true
                if current(epoch) { details[key] = last }
                return last
            }
        }
        if current(epoch) { details[key] = fresh }
        return fresh
    }

    private func geckoDetails(id: String, currency: String, epoch: Int) async throws -> MarketCoinDetails {
        let url = Self.url(Self.gecko, "coins/\(id)", [
            ("localization", "true"), ("tickers", "false"), ("market_data", "true"),
            ("community_data", "false"), ("developer_data", "false"), ("sparkline", "false"),
        ])
        let json = try await get(JSONValue.self, url)
        var details = try Self.parseGecko(json, id: id, currency: currency, at: now())
        // `/coins/{id}` nao aceita `precision`: preco de fracao infima chega como 0. O
        // preco vem do `simple/price` com precisao cheia, e a faixa do dia, do grafico.
        if details.price == nil {
            details.price = try? await geckoQuotes(ids: [id], currency: currency, epoch: epoch)[id]?.price
            // L-5: the day chart with the details' own epoch, and only before an erase (a lock in the middle caches nothing).
            if details.price != nil, details.high24h == nil || details.low24h == nil, current(epoch) {
                let day = Self.dayRange(try? await chartSnapshot(id: id, currency: currency, range: .day, epoch: epoch))
                details.high24h = details.high24h ?? day.high
                details.low24h = details.low24h ?? day.low
            }
        }
        return details
    }

    static func parseGecko(_ json: JSONValue, id: String, currency: String, at: Date) throws -> MarketCoinDetails {
        guard json["id"]?.stringValue == id, let market = json["market_data"] else { throw HTTPClient.Failure.invalidResponse }
        func money(_ field: String) -> Double? { positive(market[field]?[currency]?.doubleValue) }
        let portuguese = json["description"]?["pt"]?.stringValue.flatMap(about)
        let english = json["description"]?["en"]?.stringValue.flatMap(about)
        return MarketCoinDetails(
            id: id, currency: currency, price: money("current_price"),
            high24h: money("high_24h"), low24h: money("low_24h"),
            allTimeHigh: money("ath"), allTimeHighDate: market["ath_date"]?[currency]?.stringValue.flatMap(isoDate),
            fromAllTimeHigh: finite(market["ath_change_percentage"]?[currency]?.doubleValue),
            marketCap: money("market_cap"), fullyDilutedValuation: money("fully_diluted_valuation"),
            volume24h: money("total_volume"),
            rank: (market["market_cap_rank"]?.doubleValue ?? json["market_cap_rank"]?.doubleValue).flatMap(rank),
            circulatingSupply: positive(market["circulating_supply"]?.doubleValue),
            totalSupply: positive(market["total_supply"]?.doubleValue),
            maxSupply: positive(market["max_supply"]?.doubleValue),
            unlimitedSupply: market["max_supply_infinite"]?.boolValue == true,
            about: portuguese ?? english, aboutInPortuguese: portuguese != nil,
            source: .coingecko, fetchedAt: at, isStale: false
        )
    }

    /// The 24 h high and low taken from a day chart: only from CoinGecko, OKX or Kraken, and fresh. A DEX pool's line (another
    /// market, sometimes another token with the same symbol) or the last good chart kept from before gives none (audit of
    /// 17/12/2026, info b).
    static func dayRange(_ chart: ChartSnapshot?) -> (high: Double?, low: Double?) {
        guard let chart, chart.source != .geckoTerminal, !chart.isStale else { return (nil, nil) }
        let prices = chart.points.map(\.price)
        return (prices.max(), prices.min())
    }

    private func paprikaDetails(id: String, currency: String, epoch: Int) async throws -> MarketCoinDetails {
        // A lista inteira (1,4 MB) so vale a pena para um id que o palpite pode atender.
        if paprikaID(for: id) == nil, knownSymbols[id] != nil { _ = try? await paprikaTickers(currency: currency) }
        guard let paprikaID = paprikaID(for: id) else { throw HTTPClient.Failure.offline }
        let ticker = try await get(PaprikaTicker.self, Self.url(Self.paprika, "tickers/\(paprikaID)", [("quotes", currency.uppercased())]))
        guard ticker.id == paprikaID, let values = ticker.values(currency) else { throw HTTPClient.Failure.invalidResponse }
        struct Coin: Decodable { let id: String; let description: String? }
        let coin = try? await get(Coin.self, Self.url(Self.paprika, "coins/\(paprikaID)"))
        // Maxima e minima de 24 h: o CoinPaprika sem chave nao tem; saem do grafico do dia (`dayRange`: nunca o da pool de DEX).
        // L-5: com a epoca do detalhe, e so antes de um apagar.
        let day = current(epoch) ? try? await chartSnapshot(id: id, currency: currency, range: .day, epoch: epoch) : nil
        let range = Self.dayRange(day)
        var details = Self.parsePaprika(ticker, values: values, currency: currency, at: now())
        details.high24h = range.high
        details.low24h = range.low
        details.about = coin.flatMap { $0.id == paprikaID ? $0.description : nil }.flatMap(Self.about)
        return details
    }

    static func parsePaprika(_ ticker: PaprikaTicker, values: PaprikaTicker.Values, currency: String, at: Date) -> MarketCoinDetails {
        let price = positive(values.price)
        let cap = positive(values.market_cap)
        // O CoinPaprika calcula a capitalizacao pela oferta em circulacao: a conta volta.
        let circulating = price.flatMap { p in cap.map { $0 / p } }
        let maxSupply = positive(ticker.max_supply)
        let total = positive(ticker.total_supply)
        return MarketCoinDetails(
            id: geckoID(forPaprika: ticker.id), currency: currency, price: price, high24h: nil, low24h: nil,
            allTimeHigh: positive(values.ath_price), allTimeHighDate: values.ath_date.flatMap(isoDate),
            fromAllTimeHigh: finite(values.percent_from_price_ath),
            marketCap: cap, fullyDilutedValuation: price.flatMap { p in (maxSupply ?? total).map { $0 * p } },
            volume24h: positive(values.volume_24h), rank: ticker.rank.flatMap { $0 > 0 ? $0 : nil },
            circulatingSupply: circulating, totalSupply: total, maxSupply: maxSupply, unlimitedSupply: false,
            about: nil, aboutInPortuguese: false, source: .coinpaprika, fetchedAt: at, isStale: false
        )
    }

    static func positive(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    static func finite(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    static func rank(_ value: Double) -> Int? {
        guard value.isFinite, value >= 1, value < 1_000_000 else { return nil }
        return Int(value)
    }

    static func isoDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    /// O "Sobre" que a tela mostra: texto puro (sem HTML e sem links, que nao sao
    /// tocaveis por enquanto), sem controles nem bidi, nos primeiros paragrafos ate
    /// cerca de 600 caracteres, cortado no fim de uma frase.
    static func about(_ raw: String) -> String? {
        var text = raw.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        for (entity, plain) in [("&amp;", "&"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " ")] {
            text = text.replacingOccurrences(of: entity, with: plain)
        }
        text = String(text.unicodeScalars.filter { $0 == "\n" || !forbidden.contains($0) })
        text = text.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "[ \t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\n\\s*\n+", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let limit = 600
        guard text.count > limit else { return text }
        let head = String(text.prefix(limit))
        if let end = head.range(of: ". ", options: .backwards) ?? head.range(of: ".\n", options: .backwards), head.distance(from: head.startIndex, to: end.lowerBound) > 200 {
            return String(head[..<end.lowerBound]) + "."
        }
        return head.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}

/// A corrida entre o CoinGecko e a reserva (`MarketService.hedged`): quem responder bem primeiro responde, uma vez so. A
/// reserva sai no `startReserve` (o prazo de 1,5 s ou a falha do CoinGecko), uma vez so; o CoinGecko que ganha cancela a
/// reserva. As duas falharam: o erro do CoinGecko.
final class HedgeRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let reserve: @Sendable () async throws -> T
    private var continuation: CheckedContinuation<T, Error>?
    private var finished = false
    private var reserveTask: Task<Void, Never>?
    private var reserveStarted = false
    private var primaryError: Error?
    private var reserveError: Error?
    /// O prazo da reserva. Posto depois que a corrida acabou (o CoinGecko respondeu antes), sai cancelado na hora.
    var timer: Task<Void, Never>? {
        get { lock.withLock { timerTask } }
        set {
            let late = lock.withLock { () -> Bool in
                timerTask = newValue
                return finished
            }
            if late { newValue?.cancel() }
        }
    }

    func stopTimer() { lock.withLock { timerTask }?.cancel() }
    private var timerTask: Task<Void, Never>?

    init(reserve: @escaping @Sendable () async throws -> T) { self.reserve = reserve }

    func install(_ continuation: CheckedContinuation<T, Error>) {
        let cancelled = lock.withLock { () -> Bool in
            if finished { return true }
            self.continuation = continuation
            return false
        }
        if cancelled { continuation.resume(throwing: CancellationError()) }
    }

    func win(_ value: T, fromPrimary: Bool) {
        let (waiting, stop) = lock.withLock { () -> (CheckedContinuation<T, Error>?, [Task<Void, Never>?]) in
            guard !finished else { return (nil, []) }
            finished = true
            defer { continuation = nil }
            return (continuation, [timerTask, fromPrimary ? reserveTask : nil])
        }
        stop.forEach { $0?.cancel() }
        waiting?.resume(returning: value)
    }

    func primaryFailed(_ error: Error) {
        lock.withLock { primaryError = error }
        startReserve()
        failIfBothFailed()
    }

    /// Solta a reserva, uma vez so. `true`: foi esta chamada que soltou.
    @discardableResult
    func startReserve() -> Bool {
        let start = lock.withLock { () -> Bool in
            guard !finished, !reserveStarted else { return false }
            reserveStarted = true
            return true
        }
        guard start else { return false }
        let reserve = self.reserve
        let task = Task {
            do { self.win(try await reserve(), fromPrimary: false) } catch {
                self.lock.withLock { self.reserveError = error }
                self.failIfBothFailed()
            }
        }
        lock.withLock { reserveTask = task }
        return true
    }

    private func failIfBothFailed() {
        let (waiting, error, stop) = lock.withLock { () -> (CheckedContinuation<T, Error>?, Error?, Task<Void, Never>?) in
            guard !finished, let primaryError, reserveError != nil else { return (nil, nil, nil) }
            finished = true
            defer { continuation = nil }
            return (continuation, primaryError, timerTask)
        }
        stop?.cancel()
        if let error { waiting?.resume(throwing: error) }
    }

    /// Quem esperava foi cancelado: responde o cancelamento e para a reserva e o prazo (o CoinGecko segue, e o resultado
    /// dele fica no cache de quem o criou).
    func abandon() {
        let (waiting, stop) = lock.withLock { () -> (CheckedContinuation<T, Error>?, [Task<Void, Never>?]) in
            guard !finished else { return (nil, []) }
            finished = true
            defer { continuation = nil }
            return (continuation, [timerTask, reserveTask])
        }
        stop.forEach { $0?.cancel() }
        waiting?.resume(throwing: CancellationError())
    }
}

/// O `Retry-After` do ultimo 429 de cada host (17/12/2026): cada HTTPClient tem o seu (`rateLimitHints`) e anota ao ver a
/// recusa; o Mercado daquele cliente le uma vez ao pausar o CoinGecko. Nada do processo inteiro: um cliente, ou um teste,
/// nao pausa nem solta o CoinGecko de outro. So o numero de segundos ou a data HTTP, ate 5 minutos, ate 32 hosts.
final class RateLimitHints: @unchecked Sendable {
    private let lock = NSLock()
    private var until: [String: Date] = [:]
    /// Quantos hosts guarda, e o teto do que um host pode pedir: um cabecalho estranho nao cresce a memoria nem prende o app.
    static let capacity = 32
    static let ceiling: TimeInterval = 300

    func note(_ response: HTTPURLResponse, now: Date = Date()) {
        guard response.statusCode == 429, let host = response.url?.host,
              let value = response.allHeaderFields.first(where: { ($0.key as? String)?.lowercased() == "retry-after" })?.value as? String,
              let seconds = Self.seconds(value, now: now)
        else { return }
        lock.withLock {
            until = until.filter { $0.value > now }
            if until[host] == nil, until.count >= Self.capacity, let soonest = until.min(by: { $0.value < $1.value })?.key {
                until[soonest] = nil
            }
            until[host] = now.addingTimeInterval(min(seconds, Self.ceiling))
        }
    }

    func erase() { lock.withLock { until = [:] } }

    /// Quanto falta do que o host pediu, lido uma vez (a anotacao sai daqui). `nil`: nao pediu, ou ja passou.
    func retryAfter(host: String, now: Date = Date()) -> TimeInterval? {
        lock.withLock {
            guard let date = until.removeValue(forKey: host) else { return nil }
            let left = date.timeIntervalSince(now)
            return left > 0 ? left : nil
        }
    }

    /// "120" ou "Wed, 21 Oct 2026 07:28:00 GMT".
    static func seconds(_ value: String, now: Date) -> TimeInterval? {
        let text = value.trimmingCharacters(in: .whitespaces)
        if let number = Int(text) { return number >= 0 ? TimeInterval(number) : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: text) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }
}

/// Baixa logos da lista de mercado, com as regras de docs/seguranca.md §5.4: so
/// hosts conhecidos, so PNG ou JPEG (decodificador de imagem e superficie de ataque
/// dentro do processo que assina), tamanho limitado.
///
/// So as logos que todo mundo ve (`persist`: as moedas da lista e do Mercado) ficam guardadas no
/// aparelho (Caches, fora do backup, protecao completa), e passam pelas mesmas regras ao ser
/// lidas. A de token fora da lista, e a marca de que ela nao existe, ficam so na memoria: no
/// disco, sobreviviam a remocao da carteira e diziam a quem abrisse o iPhone quais tokens raros
/// ela tinha (revisao de 23/10/2026). `eraseStored` apaga a pasta.
public actor ImageLoader {
    public static let shared = ImageLoader()
    /// De onde as logos podem vir. Entram no hosts.lock e na Politica de privacidade
    /// como qualquer outro endereco.
    static let origins = ["https://coin-images.coingecko.com", "https://assets.coingecko.com"]
    static let allowedHosts: Set<String> = Set(origins.compactMap { URL(string: $0)?.host })
    /// As logos da Trust Wallet tem 256 px e passam de 70 KB em algumas.
    static let maxBytes = 160 * 1024

    private var cache: [URL: Data] = [:]
    private var order: [URL] = []
    /// Logo que nao existe (404 da Trust Wallet, a maioria dos tokens) ou que nao passou nas conferencias: nao pede de novo
    /// nesta abertura do app.
    private var missing: Set<URL> = []
    /// Logo que nao respondeu (sem rede, prazo, limite): so pede de novo depois do recuo, nunca em laco a cada redesenho. O
    /// recuo cresce a cada falha seguida da mesma logo (`retryDelay`), e a resposta boa zera.
    private var failedUntil: [URL: (until: Date, failures: Int)] = [:]
    /// O recuo depois da 1a, da 2a e da 3a falha em diante (pedido do dono, 14/12/2026). Antes eram 5 min ja na primeira, e
    /// um prazo de 8 s numa rede lenta deixava a moeda nas letras por 5 min. A mesma regra do Android (`Logos.RECUOS_MS`).
    static let retryDelays: [TimeInterval] = [20, 60, 300]

    /// O recuo depois de `failures` falhas seguidas (1 ou mais).
    static func retryDelay(afterFailures failures: Int) -> TimeInterval {
        retryDelays[min(max(failures, 1), retryDelays.count) - 1]
    }
    /// O prazo de cada logo: curto, e a linha fica com as letras enquanto isso.
    static let timeout: TimeInterval = 8

    /// A logo grande do CoinGecko no lugar da miniatura (`/thumb/`, 25 px) ou da pequena (`/small/`, 50 px), que ficam borradas
    /// no circulo da moeda. Outro endereco volta igual.
    public static func largeVariant(_ url: URL) -> URL {
        guard url.scheme == "https", allowedHosts.contains(url.host ?? "") else { return url }
        let text = url.absoluteString
        guard text.contains("/thumb/") || text.contains("/small/"),
              let large = URL(string: text.replacingOccurrences(of: "/thumb/", with: "/large/").replacingOccurrences(of: "/small/", with: "/large/")),
              isAllowed(large) else { return url }
        return large
    }

    /// Os hosts de logo do mercado, ou uma logo do repositorio da Trust Wallet (so o
    /// caminho das logos, nao qualquer arquivo do GitHub).
    public static func isAllowed(_ url: URL) -> Bool {
        (url.scheme == "https" && allowedHosts.contains(url.host ?? "")) || TokenLogos.isLogo(url)
    }

    /// A logo ja conferida pelo `StrictImage` (so os blocos que desenham a imagem, nada depois do fim), ou nil. O app
    /// decodifica so depois disso, e regrava o resultado so com os pixels (`rewrite`).
    public func data(for url: URL, persist: Bool = false) async -> Data? {
        if let cached = cache[url] { return cached }
        guard Self.isAllowed(url), !missing.contains(url) else { return nil }
        if let failed = failedUntil[url], Date() < failed.until { return nil }
        switch persist ? Self.stored(url) : nil {
        case .image(let data):
            remember(data, for: url)
            return data
        case .missing:
            missing.insert(url)
            return nil
        case nil:
            break
        }
        let fetched: Data
        do {
            // O teto de bytes vale enquanto a resposta chega: um servidor que manda mais nao enche a memoria.
            fetched = try await HTTPClient.shared.get(url, timeout: Self.timeout, limit: Self.maxBytes)
        } catch HTTPClient.Failure.status(404) {
            missing.insert(url)
            if persist { Self.store(nil, for: url) }
            return nil
        } catch HTTPClient.Failure.tooLarge {
            missing.insert(url)
            return nil
        } catch {
            let failures = (failedUntil[url]?.failures ?? 0) + 1
            failedUntil[url] = (Date().addingTimeInterval(Self.retryDelay(afterFailures: failures)), failures)
            return nil
        }
        failedUntil[url] = nil
        // So PNG e JPEG pelos bytes magicos, remontados pelo leitor rigido (dimensao ate 2048 px lida do cabecalho, sem
        // metadados, nada depois do fim). Recusada, a moeda fica com as letras e a logo nao e pedida de novo.
        guard fetched.count <= Self.maxBytes, Self.isPNGOrJPEG(fetched), let clean = StrictImage.sanitize(fetched) else {
            missing.insert(url)
            return nil
        }
        if persist { Self.store(clean, for: url) }
        remember(clean, for: url)
        return clean
    }

    /// A logo regravada pelo app so com os pixels (PNG de ate 256 px, sem metadados nem perfil de cor): passa a ser a unica
    /// guardada, na memoria e, nas logos que todo mundo ve, no disco.
    public func rewrite(_ data: Data, for url: URL, persist: Bool = false) {
        guard data.count <= Self.maxBytes, let clean = StrictImage.sanitize(data) else { return }
        if cache[url] != nil { cache[url] = clean } else { remember(clean, for: url) }
        if persist { Self.store(clean, for: url) }
    }

    // MARK: Logo por moeda (decisao do dono, 28/11/2026)

    /// A logo da moeda `id` ja baixada e regravada, lida do disco sem rede (as pequenas que iam no pacote sairam). O nome do
    /// arquivo sai so do id da moeda (resumo SHA-256), nunca de um endereco da carteira, e nada liga o arquivo a uma carteira.
    /// Lida pelas mesmas regras (`StrictImage`); fora delas, como se nao existisse.
    public static func storedLogo(id: String) -> Data? {
        guard let file = logoFile(id: id), let data = try? Data(contentsOf: file), !data.isEmpty, data.count <= maxBytes,
              isPNGOrJPEG(data), let clean = StrictImage.sanitize(data) else { return nil }
        // Lida agora: fica entre as mais novas para o descarte.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return clean
    }

    /// Guarda a logo regravada da moeda `id` (o PNG so com os pixels, de ate 256 px): Caches, fora do backup, protecao
    /// completa no iPhone. Passou do teto da pasta, saem as mais antigas. A que continua pequena depois de baixada de novo
    /// (`storedLogoNeedsUpgrade`) ganha a marca de ja tentada: nao e pedida outra vez.
    public static func storeLogo(_ data: Data, id: String) {
        guard data.count <= maxBytes, let clean = StrictImage.sanitize(data), let directory, let file = logoFile(id: id) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        try? clean.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try? clean.write(to: file, options: [.atomic])
        #endif
        if let marker = smallMarker(id: id) {
            if Self.isSmall(clean) { try? Data().write(to: marker, options: [.atomic]) } else { try? FileManager.default.removeItem(at: marker) }
        }
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        trim(directory, limit: maxStoredBytes)
    }

    /// A guardada da moeda `id` e menor que `minimumWidth` (a miniatura de 25 px da busca, guardada antes de 29/11/2026) e ainda
    /// nao foi baixada de novo: conta como faltando. O app mostra a pequena e baixa a grande uma vez; continuou pequena, fica.
    public static func storedLogoNeedsUpgrade(id: String) -> Bool {
        guard let file = logoFile(id: id), let marker = smallMarker(id: id), let data = try? Data(contentsOf: file) else { return false }
        return isSmall(data) && !FileManager.default.fileExists(atPath: marker.path)
    }

    /// A menor largura de uma logo guardada que nao fica borrada no circulo da moeda.
    public static let minimumWidth = 96

    /// A largura de um PNG, do cabecalho (o IHDR, logo depois da assinatura), sem decodificar nada. nil fora do PNG.
    public static func pngWidth(_ data: Data) -> Int? {
        let bytes = [UInt8](data.prefix(24))
        guard bytes.count == 24, bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
              Array(bytes[12..<16]) == Array("IHDR".utf8) else { return nil }
        return bytes[16..<20].reduce(0) { $0 << 8 | Int($1) }
    }

    static func isSmall(_ data: Data) -> Bool { pngWidth(data).map { $0 < minimumWidth } ?? false }

    static func smallMarker(id: String) -> URL? {
        logoFile(id: id).map { $0.appendingPathExtension("pequena") }
    }

    /// O teto da pasta das logos: perto de 600 logos de 25 KB.
    public static let maxStoredBytes = 15 * 1024 * 1024

    static func logoFile(id: String) -> URL? {
        guard CoinCatalog.isValidID(id) else { return nil }
        return directory?.appendingPathComponent("moeda-" + Hex.encode(Hash.sha256(Array("logo:\(id)".utf8))))
    }

    /// Descarta as mais antigas (pela data de modificacao) ate a pasta caber em `limit`.
    static func trim(_ directory: URL, limit: Int) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        var items = files.compactMap { file -> (URL, Int, Date)? in
            guard let values = try? file.resourceValues(forKeys: Set(keys)) else { return nil }
            return (file, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = items.reduce(0) { $0 + $1.1 }
        guard total > limit else { return }
        items.sort { $0.2 < $1.2 }
        for (file, size, _) in items where total > limit {
            try? FileManager.default.removeItem(at: file)
            total -= size
        }
    }

    /// Apaga as logos guardadas no aparelho (remover carteira, apagar tudo).
    public static func eraseStored() {
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    private func remember(_ data: Data, for url: URL) {
        cache[url] = data
        order.append(url)
        if order.count > 300 { cache[order.removeFirst()] = nil }
    }

    // MARK: Guardado no aparelho

    enum Stored { case image(Data), missing }

    /// Quanto vale "esta logo nao existe": depois disso, pergunta de novo uma vez.
    static let missingLifetime: TimeInterval = 30 * 24 * 3600

    static var directory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("Logos", isDirectory: true)
    }

    static func file(for url: URL) -> URL? {
        directory?.appendingPathComponent(Hex.encode(Hash.sha256(Array(url.absoluteString.utf8))))
    }

    static func stored(_ url: URL, now: Date = .now) -> Stored? {
        guard let file = file(for: url), let data = try? Data(contentsOf: file) else { return nil }
        if data.isEmpty {
            let date = (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? .distantPast
            return now.timeIntervalSince(date) < missingLifetime ? .missing : nil
        }
        guard data.count <= maxBytes, isPNGOrJPEG(data), let clean = StrictImage.sanitize(data) else { return nil }
        return .image(clean)
    }

    /// `nil` guarda "nao existe" (arquivo vazio).
    static func store(_ data: Data?, for url: URL) {
        guard let directory, let file = file(for: url) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        try? (data ?? Data()).write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try? (data ?? Data()).write(to: file, options: [.atomic])
        #endif
    }

    static func isPNGOrJPEG(_ data: Data) -> Bool {
        let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        let bytes = [UInt8](data.prefix(8))
        return bytes == png || bytes.starts(with: [0xFF, 0xD8, 0xFF])
    }
}
