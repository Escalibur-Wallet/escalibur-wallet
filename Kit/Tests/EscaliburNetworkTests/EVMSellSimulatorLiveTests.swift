import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// A simulacao de compra e venda nos RPCs de verdade, com tokens publicos conhecidos: o
/// bloco simulado conferido contra a rede real, o salto explicito e as tres rotas de venda.
/// So com ESCALIBUR_REDE=1. Conferidos em 24/11/2026.
// Em serie (02/12/2026): os tres testes juntos estouram o limite dos RPCs publicos da Ethereum e viram "nao testada".
@Suite("Simulacao de compra e venda ao vivo", .enabled(if: Live.enabled), .serialized)
struct EVMSellSimulatorLiveTests {
    static func simulate(_ chain: Chain, _ token: String) async throws -> EVMSellOutcome {
        let pin = try await EVMReader.shared.pinnedBlockNumber(chain)
        let outcome = try await EVMSellSimulator().simulate(chain: chain, token: try EVMAddress(token), pin: pin)
        Live.note("\(chain.id) \(token): \(outcome)")
        return outcome
    }

    static func sold(_ outcome: EVMSellOutcome) -> EVMSaleTest? {
        if case .sold(let test) = outcome { return test }
        return nil
    }

    @Test("Ethereum: PEPE sem taxa pelas tres rotas; KISHU com a taxa de 2% na transferencia")
    func ethereum() async throws {
        let pepe = try #require(Self.sold(try await Self.simulate(.ethereum, "0x6982508145454Ce325dDbE47a25d4ec3d2311933")))
        #expect(pepe.buyTaxBps == 0 && pepe.sellTaxBps == 0 && pepe.direct == .passed && !pepe.recognizable)
        let kishu = try #require(Self.sold(try await Self.simulate(.ethereum, "0xA2b4C0Af19cC16a6CfAcCe81F192B024d625817D")))
        #expect((150...250).contains(kishu.buyTaxBps) && (150...250).contains(kishu.sellTaxBps ?? 0))
    }

    @Test("BNB (CAKE), Base (VIRTUAL) e o token com PUSH0 na Arbitrum: o bloco simulado bate com a rede real e vende")
    func otherNetworks() async throws {
        let cake = try #require(Self.sold(try await Self.simulate(.bnb, "0x0E09FaBB73Bd3Ade0a17ECC321fD13a19e81cE82")))
        #expect(cake.recognizable && cake.buyTaxBps == 0)
        let virtual = try #require(Self.sold(try await Self.simulate(.base, "0x0b3e328455c4059EEb9e3f84b5543F74E24e7E1b")))
        #expect(virtual.recognizable)
        // Com prevRandao 1 a Nitro desliga o PUSH0 e a compra reverte; com o mixHash, compra.
        let push0 = try await Self.simulate(.arbitrum, "0x99ac2ae1b2de9832a0713bc1f8a2cb69b14b9682")
        if case .unavailable(let reason) = push0 {
            // O RPC oficial da Arbitrum corta rajada: registra, sem falhar.
            Live.note("Arbitrum sem simulacao agora: \(reason)")
        } else {
            #expect(push0 != .buyReverted)
        }
    }

    @Test("Pelo TokenInspector: PEPE (da lista) nao simula; KISHU (fora da lista) simula e fica em cautela no minimo")
    func inspector() async throws {
        let pepe = try await TokenInspector.shared.contractRisk(chain: .ethereum, kind: .token(contract: "0x6982508145454Ce325dDbE47a25d4ec3d2311933"))
        Live.note("PEPE: \(pepe.verdict) \(pepe.items.map(\.finding)) venda \(String(describing: pepe.sale))")
        #expect(pepe.sale == nil && pepe.verdict != .high)
        let kishu = try await TokenInspector.shared.contractRisk(chain: .ethereum, kind: .token(contract: "0xA2b4C0Af19cC16a6CfAcCe81F192B024d625817D"))
        Live.note("KISHU: \(kishu.verdict) \(kishu.items.map { "\($0.finding) \($0.level)" }) venda \(String(describing: kishu.sale))")
        guard case .sold = kishu.sale else { Issue.record("KISHU sem venda: \(String(describing: kishu.sale))"); return }
        #expect(kishu.verdict == .caution || kishu.verdict == .high)
    }
}
