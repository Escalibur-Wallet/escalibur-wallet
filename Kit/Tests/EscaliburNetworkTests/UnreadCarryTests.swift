import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// Pentest de 15/12/2026, D12: o token da lista cujo `balanceOf` falhou agora nao some da carteira. A leitura nova leva o
/// ultimo saldo dele em `carried`, so para a tela; `holdings` (o que o envio, o Max, a troca e a ponte leem) nunca o tem.
@Suite("Saldo nao lido: o ultimo conhecido so na tela")
struct UnreadCarryTests {
    static let usdt = TokenRegistry.tokens.first { $0.chainID == "bnb" && $0.symbol == "USDT" }!
    static let usdc = TokenRegistry.tokens.first { $0.chainID == "bnb" && $0.symbol == "USDC" }!
    static let bnb = Asset.native(.bnb)
    static let at = Date(timeIntervalSince1970: 1_700_000_000)

    static func balance(_ holdings: [Holding], unread: [String]? = nil, carried: [Holding]? = nil, chain: String = "bnb") -> ChainBalance {
        ChainBalance(chainID: chain, holdings: holdings, accountExists: true, unknownTokenCount: 0, fetchedAt: at, unread: unread,
                     carried: carried)
    }

    @Test("o token nao lido fica com o ultimo saldo, fora de holdings")
    func carriesUnread() {
        let before = Self.balance([Holding(asset: Self.bnb, amount: 5), Holding(asset: Self.usdt, amount: 700)])
        let now = Self.balance([Holding(asset: Self.bnb, amount: 6)], unread: [Self.usdt.id])
        let carried = now.carryingUnread(from: before)
        #expect(carried.holdings == [Holding(asset: Self.bnb, amount: 6)])
        #expect(carried.carried == [Holding(asset: Self.usdt, amount: 700)])
        #expect(!carried.holdings.contains { $0.asset.id == Self.usdt.id })
        #expect(carried.unread == [Self.usdt.id])
    }

    @Test("o que a leitura nova leu nunca e trocado pelo antigo")
    func readWins() {
        let before = Self.balance([Holding(asset: Self.usdt, amount: 700), Holding(asset: Self.usdc, amount: 30)])
        // O USDC foi lido agora (zerou: fora de holdings, fora de unread): nao volta.
        let now = Self.balance([], unread: [Self.usdt.id])
        let carried = now.carryingUnread(from: before)
        #expect(carried.carried == [Holding(asset: Self.usdt, amount: 700)])
        // Lido agora com outro valor: fica o novo, nada levado.
        let read = Self.balance([Holding(asset: Self.usdt, amount: 1)], unread: [Self.usdt.id]).carryingUnread(from: before)
        #expect(read.carried == nil)
        #expect(read.holdings == [Holding(asset: Self.usdt, amount: 1)])
    }

    @Test("falhas seguidas levam o levado; leitura boa o tira")
    func carriesAcrossFailures() {
        let first = Self.balance([Holding(asset: Self.usdt, amount: 700)])
        let second = Self.balance([], unread: [Self.usdt.id]).carryingUnread(from: first)
        let third = Self.balance([], unread: [Self.usdt.id]).carryingUnread(from: second)
        #expect(third.carried == [Holding(asset: Self.usdt, amount: 700)])
        #expect(third.holdings.isEmpty)
        let good = Self.balance([Holding(asset: Self.usdt, amount: 650)]).carryingUnread(from: third)
        #expect(good.carried == nil)
        #expect(good.holdings == [Holding(asset: Self.usdt, amount: 650)])
    }

    @Test("sem leitura anterior, com zero nela, ou de outra rede: nada levado")
    func nothingToCarry() {
        let now = Self.balance([], unread: [Self.usdt.id])
        #expect(now.carryingUnread(from: nil).carried == nil)
        #expect(now.carryingUnread(from: Self.balance([Holding(asset: Self.usdt, amount: 0)])).carried == nil)
        #expect(now.carryingUnread(from: Self.balance([Holding(asset: Self.usdt, amount: 700)], chain: "ethereum")).carried == nil)
        // Sem nada em `unread`: igual ao que veio.
        let full = Self.balance([Holding(asset: Self.bnb, amount: 1)])
        #expect(full.carryingUnread(from: Self.balance([Holding(asset: Self.usdt, amount: 700)])) == full)
    }

    @Test("o cache antigo, sem o campo, abre; o novo grava e le o levado")
    func codable() throws {
        let carried = Self.balance([], unread: [Self.usdt.id]).carryingUnread(from: Self.balance([Holding(asset: Self.usdt, amount: 700)]))
        let data = try JSONEncoder().encode(carried)
        let back = try JSONDecoder().decode(ChainBalance.self, from: data)
        #expect(back.carried == [Holding(asset: Self.usdt, amount: 700)])
        #expect(back.holdings.isEmpty)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy["carried"] = nil
        let old = try JSONDecoder().decode(ChainBalance.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old.carried == nil)
    }

    /// Pentest de 15/12/2026, L1: o levado guarda a hora da ultima leitura de verdade; passadas 6 horas (ou no futuro), fica
    /// fora do total.
    @Test("L1: a hora da ultima leitura de verdade passa pelas falhas; 6 horas depois, fora do total")
    func carriedAges() {
        func read(_ holdings: [Holding], unread: [String]? = nil, at: Date) -> ChainBalance {
            ChainBalance(chainID: "bnb", holdings: holdings, accountExists: true, unknownTokenCount: 0, fetchedAt: at, unread: unread)
        }
        let t0 = Self.at
        let first = read([Holding(asset: Self.usdt, amount: 700)], at: t0)
        let second = read([], unread: [Self.usdt.id], at: t0.addingTimeInterval(3_600)).carryingUnread(from: first)
        #expect(second.carriedReadTime(Self.usdt.id) == t0)
        let third = read([], unread: [Self.usdt.id], at: t0.addingTimeInterval(7 * 3_600)).carryingUnread(from: second)
        // A hora fica a da leitura de verdade, nao a da rodada que falhou.
        #expect(third.carriedReadTime(Self.usdt.id) == t0)
        #expect(third.carriedOutsideTotal(now: t0.addingTimeInterval(5 * 3_600)).isEmpty)
        #expect(third.carriedOutsideTotal(now: t0.addingTimeInterval(6 * 3_600 + 1)) == [Self.usdt.id])
        // A hora no futuro (o relogio voltou): fora tambem.
        #expect(third.carriedOutsideTotal(now: t0.addingTimeInterval(-60)) == [Self.usdt.id])
        // Ida e volta no cache.
        let decoded = try? JSONDecoder().decode(ChainBalance.self, from: JSONEncoder().encode(third))
        #expect(decoded?.carriedReadTime(Self.usdt.id) == t0)
        // Sem levado, sem hora.
        #expect(first.carriedReadTime(Self.usdt.id) == nil)
        #expect(first.carriedOutsideTotal(now: t0.addingTimeInterval(10 * 3_600)).isEmpty)
    }
}
