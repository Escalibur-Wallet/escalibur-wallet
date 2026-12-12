@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// Os contratos fixados atras dos routers da troca, lidos na cadeia agora: a faceta que o diamond da LI.FI devolve para
/// cada um dos seis seletores e a implementacao atras do proxy da De¹, em duas fontes, em cada rede da lista. Se o
/// provedor trocou o contrato, este teste falha e o pin volta a revisao (docs/blockchain.md 3.5.1): em 07/12/2026 a
/// LI.FI tinha trocado a GenericSwapFacetV3 das oito redes sem que nada avisasse (pentest final). Roda antes de cada
/// versao. So com ESCALIBUR_REDE=1; so leitura, sem endereco de ninguem.
@Suite("Contratos fixados dos routers ao vivo", .enabled(if: Live.enabled), .serialized)
struct TradeRouterPinLiveTests {
    @Test("LI.FI: o diamond devolve a faceta fixada para os seis seletores, em cada rede")
    func lifiFacets() async throws {
        let reader = TradeStateReader()
        for chain in Chain.all where TradeAllowlist.router(for: .lifi, on: chain) != nil {
            let router = try #require(TradeAllowlist.router(for: .lifi, on: chain))
            let expected = try #require(router.pin.expected)
            for function in LiFiCalldata.functions {
                let query = TradePinQuery.call(data: try TradeRouterPin.facetAddressFunction.encodeCall([.fixedBytes(function.selector)]))
                let found = try await reader.pin(chain: chain, router: router.address, query: query)
                #expect(found == expected, "\(chain.id) \(function.signature): \(found?.checksummed ?? "sem leitura")")
            }
            #expect(try await reader.hasCode(chain: chain, expected), "\(chain.id): faceta sem codigo")
            #expect(try await reader.hasCode(chain: chain, TradeAllowlist.lifiFeeForwarder), "\(chain.id): FeeForwarder sem codigo")
        }
    }

    @Test("De¹: a implementacao atras do proxy e a fixada, em cada rede")
    func de1Implementations() async throws {
        let reader = TradeStateReader()
        for chain in Chain.all where TradeAllowlist.router(for: .de1, on: chain) != nil {
            let router = try #require(TradeAllowlist.router(for: .de1, on: chain))
            let found = try await reader.pin(chain: chain, router: router.address, query: .storage(slot: TradeRouterPin.eip1967ImplementationSlot))
            #expect(found == router.pin.expected, "\(chain.id): \(found?.checksummed ?? "sem leitura")")
        }
    }
}
