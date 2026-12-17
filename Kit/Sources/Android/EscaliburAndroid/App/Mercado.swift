import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// O Mercado (o MarketView do iOS): so dado publico de mercado, igual para todo mundo, que nao
/// revela nada da carteira do dono.
enum Mercado {
    struct Moeda: Encodable {
        let id: String, simbolo: String, nome: String, preco: Double, variacao24h: Double?
        let capitalizacao: Double?, volume: Double?, posicao: Int?, linha: [Double]
    }

    struct Lista: Encodable { let moedas: [Moeda]; let atualizado: Date; let fonte: String; let velho: Bool; let favoritas: [String] }

    static func lista(moeda: String) async throws -> Lista {
        let retrato = try await MarketService.shared.marketSnapshot(currency: moeda)
        return Lista(
            moedas: retrato.coins.map {
                Moeda(id: $0.id, simbolo: $0.symbol, nome: $0.name, preco: $0.price, variacao24h: $0.change24h, capitalizacao: $0.marketCap,
                      volume: $0.volume24h, posicao: $0.rank, linha: $0.sparkline)
            },
            atualizado: retrato.fetchedAt, fonte: retrato.source.rawValue, velho: retrato.isStale,
            favoritas: Sessao.shared.metadata.settings.favoriteCoins ?? []
        )
    }

    struct Ponto: Encodable { let t: Date; let p: Double }
    /// A pool de DEX de onde vem o preco, dita embaixo do grafico.
    struct Pool: Encodable { let nome: String; let dex: String; let liquidez: Double }
    /// `fonte` "nenhuma": nem o CoinGecko lista o contrato nem ha pool com liquidez.
    struct Grafico: Encodable { let pontos: [Ponto]; let atualizado: Date; let fonte: String; let velho: Bool; var pool: Pool? = nil }

    /// O grafico de uma moeda com id. Como no iOS (f5f79a62): o CoinGecko e a reserva ao mesmo tempo ficam no Kit
    /// (`MarketService.hedged`: a pool do GeckoTerminal, a OKX, o CoinPaprika); a reserva propria daqui (a pool de DEX do
    /// contrato) saiu. `velho`: so voltou o ultimo guardado, e a tela tenta de novo.
    static func grafico(id: String, moeda: String, intervalo: String) async throws -> Grafico {
        let retrato = try await MarketService.shared.chartSnapshot(id: id, currency: moeda, range: ChartRange(rawValue: intervalo) ?? .day)
        return Grafico(pontos: retrato.points.map { Ponto(t: $0.time, p: $0.price) }, atualizado: retrato.fetchedAt,
                       fonte: retrato.source.rawValue, velho: retrato.isStale)
    }

    /// O preco da pagina de uma moeda (f5f79a62, como no iOS): o CoinGecko e a reserva ao mesmo tempo (`pageQuote`). Pode
    /// ser o preco de uma pool de DEX: so a pagina mostra; nunca entra no saldo total, nos alertas nem em conferencia de ordem.
    /// `dePool`: o preco veio da pool de DEX (a tela diz "Preço de pool de DEX"); o Kit nunca o guarda como o ultimo bom.
    struct Preco: Encodable { let preco: Double; let variacao24h: Double?; let atualizado: Date; let dePool: Bool }

    static func preco(id: String, moeda: String) async throws -> Preco {
        let cotacao = try await MarketService.shared.pageQuote(id: id, currency: moeda)
        return Preco(preco: cotacao.quote.price, variacao24h: cotacao.quote.change24h, atualizado: cotacao.fetchedAt, dePool: cotacao.fromPool)
    }

    /// O ultimo preco e o ultimo grafico do dia bons da moeda (`lastKnown`), para a pagina pintar na hora em que abre. Pelo
    /// id do CoinGecko, ou, com `contrato` (o id do ativo), pelo contrato. Nada guardado: tudo vazio.
    struct Memoria: Encodable { let preco: Double?; let variacao24h: Double?; let dia: [Ponto] }

    static func memoria(id: String?, contrato: String?, moeda: String) async -> Memoria {
        let guardada: MarketPageMemory.Entry?
        if let id, !id.isEmpty {
            guardada = await MarketService.shared.lastKnown(id: id, currency: moeda)
        } else if let contrato, let ativo = Ativos.ativo(contrato), Saldos.shared.foraDaLista(contrato)?.isSuspicious != true {
            guardada = await MarketService.shared.lastKnown(contract: ativo, currency: moeda)
        } else {
            guardada = nil
        }
        return Memoria(preco: guardada?.quote?.price, variacao24h: guardada?.quote?.change24h,
                       dia: guardada?.day.map { Ponto(t: $0.time, p: $0.price) } ?? [])
    }

    /// O grafico de um token fora da lista ou de uma moeda custom, pelo contrato: CoinGecko ou a
    /// pool de DEX com mais liquidez. Limite ou rede fora sobe como erro: a tela tenta de novo.
    static func graficoDoContrato(id: String, moeda: String, intervalo: String) async throws -> Grafico {
        guard let ativo = Ativos.ativo(id) else { throw Nucleo.Falha(erro: "mercado.semToken") }
        if Saldos.shared.foraDaLista(id)?.isSuspicious == true { throw Nucleo.Falha(erro: "mercado.semToken") }
        do {
            let grafico = try await MarketService.shared.tokenChart(ativo, currency: moeda, range: ChartRange(rawValue: intervalo) ?? .day)
            return Grafico(
                pontos: grafico.snapshot.points.map { Ponto(t: $0.time, p: $0.price) }, atualizado: grafico.snapshot.fetchedAt,
                fonte: grafico.pool == nil ? "coingecko" : "dex", velho: grafico.snapshot.isStale,
                pool: grafico.pool.map { Pool(nome: $0.name, dex: $0.dex, liquidez: $0.reserveUSD) }
            )
        } catch HTTPClient.Failure.status(404) {
            return Grafico(pontos: [], atualizado: .now, fonte: "nenhuma", velho: false)
        }
    }

    /// O aviso que o CoinGecko poe no token deste contrato, em ingles como ele publica. `nil`: sem
    /// aviso. Erro (limite): a tela tenta de novo.
    static func avisoDoContrato(id: String) async throws -> String? {
        guard let ativo = Ativos.ativo(id) else { return nil }
        return try await MarketService.shared.contractNotice(ativo)
    }

    static func detalhes(id: String, moeda: String) async throws -> MarketCoinDetails {
        try await MarketService.shared.coinDetails(id: id, currency: moeda)
    }

    static func favoritar(_ id: String, _ favorita: Bool) throws {
        try Sessao.shared.alterar { metadata in
            var lista = metadata.settings.favoriteCoins ?? []
            lista.removeAll { $0 == id }
            if favorita { lista.append(id) }
            metadata.settings.favoriteCoins = lista
        }
    }
}
