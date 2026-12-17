@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// FIX 9a e M6 (17/12/2026): o token fora da lista entra no lote com a leitura do contrato (uma por rede e token, a linha so
/// sai pelo que a revisao de uma ordem so recusaria), e a pergunta do par uma vez por par, ate 4 ao mesmo tempo.
@Suite("Renovar todas: a leitura do contrato e a pergunta do par")
struct RenewContractScansTests {
    typealias B = RenewBatchTests
    typealias T = LimitTwinEngineTests

    static func token(_ fill: String, symbol: String) -> Asset {
        Asset(chainID: Chain.base.id, kind: .token(contract: "0x" + String(repeating: fill, count: 40)), symbol: symbol, name: symbol,
              decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)
    }

    static let pepe = token("a", symbol: "PEPE")
    static let scam = token("b", symbol: "SCAM")
    static let risky = token("c", symbol: "RISK")
    static let silent = token("d", symbol: "MUDO")

    static func row(buy: Asset, fill: UInt8) throws -> OpenOrderRow {
        let validTo = UInt32(B.whole(5 * 86_400).timeIntervalSince1970)
        let uid = try T.uid(validTo: validTo, fill: fill)
        let order = OpenOrder(id: Hex.encode(uid, prefix: true), chain: .base, sellAssetID: B.F.usdc.id, buyAssetID: buy.id,
                              remainingSell: B.F.amount + BigUInt(fill), minimumBuy: 1_000,
                              expiresAt: Date(timeIntervalSince1970: TimeInterval(validTo)), sources: 2,
                              cancellations: [.offchain, .onchain], totalSell: B.F.amount + BigUInt(fill), venue: .cow, siblingID: nil)
        return .single(order)
    }

    static let done = ContractReadingCard(phase: .done, tone: .caution, title: "Atenção")
    static let high = ContractReadingCard(phase: .done, tone: .high, title: "Risco alto")
    static let barred = ContractReadingCard(phase: .done, tone: .high, title: "Risco alto", saleBlocked: true)
    static let failed = ContractReading.failedCard(worst: nil, listed: false)

    actor Reads {
        var calls: [String: Int] = [:]
        var running = 0
        var peak = 0
        func begin(_ id: String) { calls[id, default: 0] += 1; running += 1; peak = max(peak, running) }
        func end() { running -= 1 }
    }

    @Test("Uma leitura por rede e token, ate 4 ao mesmo tempo; a que falha e lida de novo uma vez; a calada fica de fora so ela")
    func scanOncePerTokenWithRetry() async throws {
        let rows = [(Self.pepe, 1), (Self.pepe, 2), (Self.scam, 3), (Self.risky, 4), (Self.silent, 5), (B.E.weth, 6)]
            .map { (rowID: "linha-\($0.1)", chain: Chain.base, buy: $0.0, purchase: BigUInt($0.1) as BigUInt?) }
        let requests = RenewContractScans.requests(rows)
        // O comprado da lista (WETH) nao e lido, como na revisao de uma ordem so.
        #expect(requests.map(\.asset.symbol) == ["PEPE", "SCAM", "RISK", "MUDO"])
        #expect(requests[0].rowIDs == ["linha-1", "linha-2"] && requests[0].purchase == 2)
        let reads = Reads()
        let groups = await RenewContractScans.scan(requests, sleep: { _ in }) { asset, _ in
            await reads.begin(asset.symbol)
            try? await Task.sleep(for: .milliseconds(20))
            await reads.end()
            switch asset.symbol {
            case "PEPE":
                // Falha na primeira, le na segunda.
                return await reads.calls["PEPE"] == 1 ? Self.failed : Self.done
            case "SCAM": return Self.barred
            case "RISK": return Self.high
            default: return Self.failed
            }
        }
        #expect(await reads.calls == ["PEPE": 2, "SCAM": 1, "RISK": 1, "MUDO": 2])
        let peak = await reads.peak
        #expect(peak <= RenewContractScans.width && peak > 1)
        let byToken = Dictionary(uniqueKeysWithValues: groups.map { ($0.asset.symbol, $0) })
        #expect(byToken["PEPE"]?.block(accepted: false) == nil)
        #expect(byToken["SCAM"]?.block(accepted: true) == .refused)
        #expect(byToken["RISK"]?.block(accepted: false) == .notAccepted && byToken["RISK"]?.block(accepted: true) == nil)
        #expect(byToken["RISK"]?.asksConsent == true && byToken["SCAM"]?.asksConsent == false)
        #expect(byToken["MUDO"]?.card == nil && byToken["MUDO"]?.block(accepted: true) == .unreadable)
    }

    @Test("O planejador: o token fora da lista entra pelo resolvedor do app; sem ele, fica de fora como antes")
    func plannerResolvesUnlisted() async throws {
        let rows = [try Self.row(buy: Self.pepe, fill: 0x31), try Self.row(buy: Self.pepe, fill: 0x32)]
        let account = try B.account
        let support = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, LimitOrderPairSupport.open) })
        let before = RenewBatchPlanner.plan(rows: rows, books: .cow, walletID: B.wallet, cold: false, accounts: [Chain.base.id: account],
                                            pairSupport: support)
        #expect(before.networks.isEmpty && before.skipped.map(\.reason) == [.unlistedAsset, .unlistedAsset])
        let known = [Self.pepe.id: Self.pepe]
        let after = RenewBatchPlanner.plan(rows: rows, books: .cow, walletID: B.wallet, cold: false, accounts: [Chain.base.id: account],
                                           pairSupport: support, assets: { id, _ in known[id] })
        #expect(after.skipped.isEmpty)
        #expect(after.networks.first?.creates.map(\.buy) == [Self.pepe, Self.pepe])
        // O resolvedor que devolve o token de outra rede nunca entra.
        let wrong = Asset(chainID: Chain.arbitrum.id, kind: Self.pepe.kind, symbol: "PEPE", name: "PEPE", decimals: 18, coingeckoID: nil,
                          isStablecoin: false, origin: .discovered)
        let crossed = RenewBatchPlanner.plan(rows: rows, books: .cow, walletID: B.wallet, cold: false, accounts: [Chain.base.id: account],
                                             pairSupport: support, assets: { _, _ in wrong })
        #expect(crossed.networks.isEmpty && crossed.skipped.count == 2)
    }

    actor Asked {
        var calls: [RenewPairProbes.Pair: Int] = [:]
        func note(_ pair: RenewPairProbes.Pair) -> Int { calls[pair, default: 0] += 1; return calls[pair]! }
    }

    @Test("M6: a pergunta do par uma vez por (rede, vendido, comprado); a calada e perguntada de novo uma vez; a conhecida nao")
    func pairProbeDeduped() async throws {
        let a = RenewPairProbes.Pair(chainID: "base", sell: "USDC", buy: "WETH")
        let b = RenewPairProbes.Pair(chainID: "base", sell: "usdc", buy: "pepe")
        let c = RenewPairProbes.Pair(chainID: "base", sell: "usdc", buy: "mudo")
        let d = RenewPairProbes.Pair(chainID: "arbitrum", sell: "usdc", buy: "weth")
        let asked = Asked()
        let answers = await RenewPairProbes.ask([a, a, b, c, a, d], known: [d: .cowRefuses]) { pair in
            let count = await asked.note(pair)
            switch pair {
            case b: return count == 1 ? nil : .open
            case c: return nil
            default: return .open
            }
        }
        #expect(await asked.calls == [a: 1, b: 2, c: 2])
        #expect(answers == [a: .open, b: .open, d: .cowRefuses])
    }
}
