import Foundation

/// A ultima cotacao que a carteira teve de cada ativo, com a hora em que a fonte a deu (pedido do dono, 15/12/2026).
///
/// O relato: dois tokens pequenos apareceram "sem preco" e o saldo total caiu. Com o CoinGecko em pausa (429), a reserva
/// (CoinPaprika) responde so as moedas grandes; a resposta chegava sem esses tokens, e a carteira trocava as cotacoes que
/// tinha pela resposta inteira: o que nao veio saia da tela, do total e do cache no disco. Aqui, a resposta de agora so
/// substitui o que trouxe; o que nao veio fica com a hora dele, marcado como desatualizado na tela, ate `maxAge`.
///
/// As chaves sao as do cache de cotacoes da carteira: o id do CoinGecko, ou o prefixo do preco por contrato e o
/// `Asset.id`. So entra o que veio de uma fonte, na moeda de agora: o convertido na troca de moeda nunca entra.
public struct LastKnownQuotes: Sendable, Equatable {
    /// Mais velha que isto, a cotacao sai e o ativo volta a "sem preco". Um dia: a carteira de quem abre o app toda manha
    /// ainda mostra o valor de ontem, marcado com a hora; mais que isso, um token pequeno pode ter mudado tanto que o
    /// numero velho engana mais do que ajuda, e o total diz que ele ficou de fora.
    public static let maxAge: TimeInterval = 24 * 60 * 60
    /// Mais velha que isto, a cotacao aparece como desatualizada (a hora no lugar da variacao, e o aviso sob o total).
    /// Vinte minutos: o preco por contrato e pedido de novo a cada 15 minutos (`MarketService.tokenPriceLifetime`) e a
    /// pausa do CoinGecko dura ate 10; abaixo disso, o preco esta dentro do ciclo normal do app.
    public static let staleAfter: TimeInterval = 20 * 60

    public private(set) var entries: [String: DatedQuote]

    public init(_ entries: [String: DatedQuote] = [:]) {
        self.entries = entries
    }

    /// O cache gravado no disco. A hora de cada cotacao nunca passa de `now` (pentest de 15/12/2026, D7: o relogio do
    /// aparelho adiantado na gravacao nao deixa uma cotacao "do futuro" parecer recente por horas).
    ///
    /// A cotacao sem hora (gravada antes de 15/12/2026) nao vale como recente: nunca leva a hora da ultima leitura como se
    /// fosse dela (D7). Entra ja desatualizada (com a marca na tela), na hora da ultima leitura quando essa e mais velha
    /// (e entao pode ate ja ter vencido); sem a hora da ultima leitura, nao entra.
    public init(cache: [String: Quote], dates: [String: Date]?, fallback: Date?, now: Date = Date()) {
        var out: [String: DatedQuote] = [:]
        let legacy = now.addingTimeInterval(-(Self.staleAfter + 1))
        for (key, quote) in cache {
            let at: Date
            if let dated = dates?[key] {
                // Pentest de 15/12/2026, L2: a hora gravada no futuro (o relogio voltou desde a gravacao) nao vira "agora": a
                // cotacao entra ja desatualizada, como a sem hora. Antes, `min(dated, now)` a deixava firme por 20 minutos.
                at = dated > now ? legacy : dated
            } else if let fallback {
                at = min(fallback, legacy)
            } else {
                continue
            }
            out[key] = DatedQuote(quote: quote, fetchedAt: at)
        }
        entries = out
    }

    public var quotes: [String: Quote] { entries.mapValues(\.quote) }
    public var dates: [String: Date] { entries.mapValues(\.fetchedAt) }
    public var isEmpty: Bool { entries.isEmpty }

    /// A resposta de agora por cima do que havia: cada cotacao que veio substitui a de antes (a mais nova fica, se a
    /// fonte devolver uma mais velha que a guardada), e o que nao veio fica como estava. Resposta parcial, vazia ou
    /// que falhou nunca tira uma cotacao daqui.
    ///
    /// Pentest de 15/12/2026, D7: a hora da cotacao nunca passa de `now` (a fonte ou o relogio adiantado nao a deixam
    /// "do futuro"), e a guardada com hora no futuro (o relogio voltou) nao segura a nova: a de agora entra.
    public mutating func record(_ fresh: [String: DatedQuote], now: Date = Date()) {
        for (key, value) in fresh {
            let dated = DatedQuote(quote: value.quote, fetchedAt: min(value.fetchedAt, now))
            if let kept = entries[key], kept.fetchedAt <= now, kept.fetchedAt > dated.fetchedAt { continue }
            entries[key] = dated
        }
    }

    /// A cotacao que pode DECIDIR algo (a tolerancia automatica, o "abaixo do mercado", a voz, o valor digitado em moeda),
    /// ou nil. Pentest de 15/12/2026, D6: so a resposta de verdade com no maximo `maxAge` (de 0 ate `staleAfter`); a mais
    /// velha, ou com a hora no futuro (o relogio voltou), e "sem preco" para quem decide, que ja pede o aceite ou desliga a
    /// conferencia dizendo isso. A tela continua mostrando a ultima conhecida com a marca de desatualizada (`quote`).
    public func firm(_ key: String, now: Date, maxAge: TimeInterval = LastKnownQuotes.staleAfter) -> DatedQuote? {
        guard let entry = entries[key], Self.isFirm(entry.fetchedAt, now: now, maxAge: maxAge),
              entry.quote.price.isFinite, entry.quote.price > 0
        else { return nil }
        return entry
    }

    /// A hora e de uma cotacao firme: nem no futuro, nem mais velha que `maxAge` (no maximo `staleAfter`).
    public static func isFirm(_ date: Date, now: Date, maxAge: TimeInterval = staleAfter) -> Bool {
        let age = now.timeIntervalSince(date)
        return age >= 0 && age <= min(maxAge, staleAfter)
    }

    /// A cotacao de um ativo, se ainda vale: ate `maxAge`.
    public func quote(_ key: String, now: Date) -> DatedQuote? {
        guard let entry = entries[key], !Self.isExpired(entry.fetchedAt, now: now) else { return nil }
        return entry
    }

    /// Tira as que passaram de `maxAge`, e devolve as chaves delas.
    @discardableResult
    public mutating func expire(now: Date) -> Set<String> {
        let gone = Set(entries.filter { Self.isExpired($0.value.fetchedAt, now: now) }.keys)
        for key in gone { entries[key] = nil }
        return gone
    }

    public mutating func remove(_ key: String) { entries[key] = nil }
    public mutating func removeAll() { entries = [:] }
    public mutating func keep(where included: (String) -> Bool) { entries = entries.filter { included($0.key) } }

    public static func isExpired(_ date: Date, now: Date) -> Bool { now.timeIntervalSince(date) >= maxAge }
    public static func isStale(_ date: Date, now: Date) -> Bool { now.timeIntervalSince(date) > staleAfter }

    /// A hora da cotacao, se ela esta desatualizada (e ainda vale); nil se e recente ou nao existe.
    public func staleSince(_ key: String, now: Date) -> Date? {
        guard let entry = quote(key, now: now), Self.isStale(entry.fetchedAt, now: now) else { return nil }
        return entry.fetchedAt
    }
}

/// O ultimo preco e o ultimo grafico do dia bons de cada moeda aberta no Mercado ou na carteira (pedido do dono,
/// 17/12/2026: a pagina da Volt Inu abria vazia). A pagina pinta estes na hora, sem a idade (o dono tirou as idades dos
/// precos), e diz "Sem atualizacao agora" se o de agora nao chega em `MarketService.pagePatience`.
///
/// Com teto: `capacity` moedas, a usada ha mais tempo sai primeiro; o grafico vai reduzido a `maxPoints` pontos; e o que
/// passou de `maxAge` nao pinta mais nada. Diz quais moedas o dono abriu: fica na memoria do `MarketService`, e no aparelho
/// so dentro do arquivo cifrado da carteira, junto das cotacoes (`MarketService.pageMemorySnapshot`).
public struct MarketPageMemory: Sendable, Codable, Equatable {
    public struct Entry: Sendable, Codable, Equatable {
        public var quote: Quote?
        public var quoteAt: Date?
        public var day: [PricePoint]
        public var dayAt: Date?
        public var usedAt: Date
    }

    public static let capacity = 40
    public static let maxPoints = 160
    /// Um dia, como `LastKnownQuotes.maxAge`: depois disso o numero velho engana mais do que ajuda.
    public static let maxAge: TimeInterval = LastKnownQuotes.maxAge

    public private(set) var entries: [String: Entry] = [:]

    public init() {}

    /// O que ainda vale desta chave: o preco e o grafico com no maximo `maxAge` (e nunca do futuro).
    public func entry(_ key: String, now: Date) -> Entry? {
        guard var entry = entries[key] else { return nil }
        func valid(_ date: Date?) -> Bool { date.map { now.timeIntervalSince($0) >= 0 && now.timeIntervalSince($0) < Self.maxAge } ?? false }
        if !valid(entry.quoteAt) { entry.quote = nil; entry.quoteAt = nil }
        if !valid(entry.dayAt) { entry.day = []; entry.dayAt = nil }
        guard entry.quote != nil || entry.day.count >= 2 else { return nil }
        return entry
    }

    public mutating func record(quote: DatedQuote, key: String, now: Date) {
        guard quote.quote.price.isFinite, quote.quote.price > 0 else { return }
        var entry = entries[key] ?? Entry(quote: nil, quoteAt: nil, day: [], dayAt: nil, usedAt: now)
        if let kept = entry.quoteAt, kept > quote.fetchedAt, kept <= now { return }
        entry.quote = quote.quote
        entry.quoteAt = min(quote.fetchedAt, now)
        entry.usedAt = now
        entries[key] = entry
        trim()
    }

    public mutating func record(day points: [PricePoint], at: Date, key: String, now: Date) {
        let clean = points.filter { $0.price.isFinite && $0.price > 0 }
        guard clean.count >= 2 else { return }
        var entry = entries[key] ?? Entry(quote: nil, quoteAt: nil, day: [], dayAt: nil, usedAt: now)
        entry.day = Self.reduced(clean)
        entry.dayAt = min(at, now)
        entry.usedAt = now
        entries[key] = entry
        trim()
    }

    /// A memoria guardada por cima da de agora: em cada chave fica a mais nova.
    public mutating func merge(_ other: MarketPageMemory, now: Date) {
        for (key, entry) in other.entries {
            guard entries[key].map({ $0.usedAt < entry.usedAt }) ?? true else { continue }
            var clean = entry
            clean.day = Self.reduced(entry.day.filter { $0.price.isFinite && $0.price > 0 })
            entries[key] = clean
        }
        trim()
    }

    /// No maximo `maxPoints` pontos, tirados por igual, sempre com o primeiro e o ultimo.
    static func reduced(_ points: [PricePoint]) -> [PricePoint] {
        guard points.count > maxPoints else { return points }
        let step = Double(points.count - 1) / Double(maxPoints - 1)
        return (0..<maxPoints).map { points[Int((Double($0) * step).rounded())] }
    }

    private mutating func trim() {
        guard entries.count > Self.capacity else { return }
        let gone = entries.sorted { $0.value.usedAt < $1.value.usedAt }.prefix(entries.count - Self.capacity).map(\.key)
        for key in gone { entries[key] = nil }
    }
}
