import EscaliburChains
import Foundation
import Testing
@testable import EscaliburNetwork

/// Auditoria de 17/12/2026, L2: o `eraseCaches` (ao travar e ao apagar tudo) nao para os pedidos no ar; o que estava esperando a
/// rede voltava depois e gravava no cache o preco, o grafico, a pool e a memoria da pagina da moeda que o dono abriu. Agora a
/// epoca sobe no apagar, quem grava confere a dele, e os pedidos repartidos sao cancelados.
@Suite("Apagar os caches do mercado com pedidos no ar")
struct MarketEraseTests {
    typealias P = MarketPageLoadTests
    typealias Gate = MarketPauseAndLogosTests.Gate

    static let chartPath = P.gecko + "coins/\(P.voltID)/market_chart"
    static let pricePath = P.gecko + "simple/price"
    static let poolsPath = P.gt + "networks/eth/tokens/\(P.voltToken)/pools"

    @Test("O grafico pedido antes do apagar e respondido depois nao volta ao cache nem a memoria da pagina")
    func chartInFlightDoesNotComeBack() async throws {
        let net = P.Net(), gate = Gate()
        P.volt(net) { url in if url.path.hasSuffix("market_chart") { await gate.pass() } }
        let service = P.service(net)
        let first = Task { try await service.chartSnapshot(id: P.voltID, currency: "brl", range: .day) }
        await gate.arrived()
        await service.eraseCaches()
        await gate.open()
        _ = try? await first.value
        #expect(await service.lastKnown(id: P.voltID, currency: "brl") == nil)
        // Nada ficou no cache: a proxima leitura pergunta de novo.
        let again = try await service.chartSnapshot(id: P.voltID, currency: "brl", range: .day)
        #expect(again.source == .coingecko && !again.isStale)
        #expect(net.count(path: Self.chartPath) == 2)
        // A leitura depois do apagar grava como sempre.
        #expect(await service.lastKnown(id: P.voltID, currency: "brl")?.day.isEmpty == false)
    }

    @Test("O preco da pagina pedido antes do apagar chega a quem pediu, mas nao ao cache de precos nem a memoria da pagina")
    func pageQuoteInFlightDoesNotComeBack() async throws {
        let net = P.Net(), gate = Gate()
        P.volt(net) { url in if url.path.hasSuffix("simple/price") { await gate.pass() } }
        let service = P.service(net)
        let first = Task { try await service.pageQuote(id: P.voltID, currency: "brl") }
        await gate.arrived()
        await service.eraseCaches()
        await gate.open()
        _ = try? await first.value
        #expect(await service.lastKnown(id: P.voltID, currency: "brl") == nil)
        // O preco (e o das outras moedas do mesmo pedido) nao ficou: a cotacao pede de novo, em real e em dolar.
        let quotes = try await service.datedQuotes(ids: [P.voltID], currency: "usd")
        #expect(quotes[P.voltID] != nil)
        #expect(net.count(path: Self.pricePath) == 2)
    }

    @Test("A lista de pools pedida antes do apagar nao volta: a pool e o preco dela sao pedidos de novo")
    func poolInFlightDoesNotComeBack() async throws {
        let net = P.Net(), gate = Gate()
        P.volt(net)
        let pools = Data(("{\"data\":[" + P.poolJSON() + "]}").utf8)
        net.on(Self.poolsPath) { _ in
            await gate.pass()
            return pools
        }
        let service = P.service(net)
        let first = Task { try await service.dexChart(P.voltAsset, currency: "brl", range: .day) }
        await gate.arrived()
        await service.eraseCaches()
        await gate.open()
        _ = try? await first.value
        let again = try await service.dexChart(P.voltAsset, currency: "brl", range: .day)
        #expect(again.pool != nil)
        #expect(net.count(path: Self.poolsPath) == 2)
        // E a segunda ficou: a terceira leitura e do cache.
        _ = try await service.dexChart(P.voltAsset, currency: "brl", range: .day)
        #expect(net.count(path: Self.poolsPath) == 2)
    }

    static let detailsPath = P.gecko + "coins/\(P.voltID)"

    @Test("L-5: o detalhe pedido antes do apagar nao pede o grafico do dia depois dele, e nada volta ao cache nem a memoria")
    func detailsInFlightDoNotFetchTheChart() async throws {
        let net = P.Net(), gate = Gate()
        P.volt(net)
        // `/coins/{id}` sem preco e sem a faixa do dia: o detalhe completa pelo `simple/price` e pelo grafico do dia.
        let bare = Data(#"{"id":"volt-inu-2","market_data":{"market_cap":{"brl":70000000}}}"#.utf8)
        net.on(Self.detailsPath) { _ in
            await gate.pass()
            return bare
        }
        let service = P.service(net)
        let first = Task { try await service.coinDetails(id: P.voltID, currency: "brl") }
        await gate.arrived()
        await service.eraseCaches()
        await gate.open()
        let details = try await first.value
        // A resposta volta a quem pediu, sem a faixa do dia: o grafico nao foi pedido depois do apagar.
        #expect(details.high24h == nil && details.low24h == nil)
        #expect(net.count(path: Self.chartPath) == 0)
        #expect(await service.lastKnown(id: P.voltID, currency: "brl") == nil)
        // O detalhe tambem nao ficou: a proxima leitura pergunta de novo, e essa (depois do apagar) completa com o grafico.
        _ = try await service.coinDetails(id: P.voltID, currency: "brl")
        #expect(net.count(path: Self.detailsPath) == 2)
        #expect(net.count(path: Self.chartPath) == 1)
        #expect(await service.lastKnown(id: P.voltID, currency: "brl")?.day.isEmpty == false)
    }

    @Test("Item 6: o detalhe que esperava o grafico pintar (nada no cache) nao pede nada depois de um apagar no meio")
    func detailsWaitingTheFirstPaintSendNothing() async throws {
        let net = P.Net(), gate = Gate()
        P.volt(net) { url in if url.path.hasSuffix("market_chart") { await gate.pass() } }
        let service = P.service(net)
        // O grafico do dia no ar: o detalhe espera ele pintar primeiro (`awaitFirstPaint`).
        let chart = Task { try await service.chartSnapshot(id: P.voltID, currency: "brl", range: .day) }
        await gate.arrived()
        let details = Task { try await service.coinDetails(id: P.voltID, currency: "brl") }
        try await Task.sleep(for: .milliseconds(400))
        await service.eraseCaches()
        await gate.open()
        _ = try? await chart.value
        await #expect(throws: CancellationError.self) { try await details.value }
        #expect(net.count(path: Self.detailsPath) == 0)
        #expect(await service.lastKnown(id: P.voltID, currency: "brl") == nil)
    }

    @Test("L-5: o USDT da conversao pedido com a epoca de antes do apagar volta a quem pediu, mas nao ao cache de precos")
    func rateOfAnEarlierEpochIsNotCached() async throws {
        let net = P.Net()
        P.volt(net)
        let service = P.service(net)
        // A epoca de um servico novo e 0; o apagar a leva a 1. Um grafico de reserva ou um preco de pool que comecou antes
        // pede a conversao com a dele.
        await service.eraseCaches()
        #expect(try await service.usdRate("brl", epoch: 0) == 5.4)
        #expect(net.count(path: Self.pricePath) == 1)
        // O USDT nao ficou no cache: a cotacao dele pergunta de novo, e essa (da epoca de agora) fica.
        _ = try await service.datedQuotes(ids: ["tether"], currency: "brl")
        #expect(net.count(path: Self.pricePath) == 2)
        #expect(try await service.usdRate("brl") == 5.4)
        #expect(net.count(path: Self.pricePath) == 2)
    }
}

/// Auditoria de 17/12/2026, info b: a maxima e a minima de 24 h so saem de um grafico do dia do CoinGecko, da OKX ou da Kraken,
/// e de agora. A linha da pool de DEX ou o ultimo bom de antes nao dao faixa nenhuma.
@Suite("A faixa de 24 h do detalhe")
struct DetailsDayRangeTests {
    static func chart(_ source: MarketSource, stale: Bool = false) -> ChartSnapshot {
        let start = Date()
        return ChartSnapshot(points: [1.0, 3.0, 2.0].enumerated().map { PricePoint(time: start.addingTimeInterval(Double($0.offset) * 60), price: $0.element) },
                             fetchedAt: start, source: source, isStale: stale)
    }

    @Test("CoinGecko, OKX e Kraken de agora: a maxima e a minima da linha; pool de DEX, antigo ou nenhum: vazio")
    func onlyFreshNonPool() {
        for source in [MarketSource.coingecko, .okx, .kraken] {
            let range = MarketService.dayRange(Self.chart(source))
            #expect(range.high == 3 && range.low == 1)
        }
        for chart in [Self.chart(.geckoTerminal), Self.chart(.coingecko, stale: true), nil] {
            let range = MarketService.dayRange(chart)
            #expect(range.high == nil && range.low == nil)
        }
    }
}

/// Auditoria de 17/12/2026, L6: a regra dos 20% da pool de DEX, aberta para a pagina da moeda comparar com a linha que ja tem.
@Suite("A pool de DEX contra a referencia na tela")
struct DexAgreementRuleTests {
    @Test("Ate 20% da referencia, nos dois sentidos; fora disso, ou com numero quebrado, nao")
    func twentyPercent() {
        #expect(MarketService.dexAgrees(1.2, reference: 1))
        #expect(MarketService.dexAgrees(0.8, reference: 1))
        #expect(!MarketService.dexAgrees(1.21, reference: 1))
        #expect(!MarketService.dexAgrees(0.79, reference: 1))
        #expect(!MarketService.dexAgrees(.nan, reference: 1) && !MarketService.dexAgrees(1, reference: 0))
        #expect(!MarketService.dexAgrees(-1, reference: -1) && !MarketService.dexAgrees(.infinity, reference: 1))
    }
}
