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

/// O aviso dos precos sob o total da Carteira, a mesma regra no iOS e no Android (relato do dono, 16/12/2026, build 26: "Sem
/// conexao com os dados de mercado agora" com a internet e as fontes respondendo).
///
/// Antes, qualquer preco do total mais velho que `LastKnownQuotes.staleAfter` levantava o aviso: um token so que a fonte nao
/// devolveu nesta leitura (o CoinGecko em pausa e a reserva sem os tokens menores, o preco por contrato que nao veio) dizia que
/// nao havia conexao nenhuma, e o aviso ficava ate um dia (`LastKnownQuotes.maxAge`). Agora ele so aparece quando a leitura de
/// precos inteira ficou sem resposta; no caso parcial, so a linha afetada leva a hora dela. So a tela: quem DECIDE pelo preco
/// continua lendo a cotacao firme (`LastKnownQuotes.firm`).
public enum PriceNotice {
    /// A leitura de precos de agora teve resposta de alguma fonte: alguma cotacao dela e recente (ate
    /// `LastKnownQuotes.staleAfter`). Com as duas fontes fora, o `MarketService.datedQuotes` devolve o ultimo preco bom da
    /// memoria, com a hora dele: uma resposta so com cotacoes velhas conta como sem resposta, igual a que falhou (nil).
    public static func answered(_ read: [String: DatedQuote]?, now: Date = Date()) -> Bool {
        read?.values.contains { !LastKnownQuotes.isStale($0.fetchedAt, now: now) } ?? false
    }

    /// De quando sao os precos que o aviso mostra, ou nil (sem aviso). `oldestStale`: a cotacao desatualizada mais velha entre
    /// as que entram no total (nil na espera do preco e com todas recentes). `answered`: a ultima leitura de precos teve
    /// resposta (`answered(_:now:)`). `settled`: os saldos da leitura em curso ja chegaram (o aviso diz que estao em dia).
    public static func since(oldestStale: Date?, answered: Bool, settled: Bool) -> Date? {
        guard !answered, settled else { return nil }
        return oldestStale
    }
}
