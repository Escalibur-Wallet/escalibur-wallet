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
