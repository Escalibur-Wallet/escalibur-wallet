@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines

/// "Refazer quando vencer" no "Renovar todas" em lote (pedido do dono, 14/12/2026): a ordem com o refazer ligado o levava
/// perdido para a nova (o registro da troca saia com `renewLimit` desligado). Agora o planejador recebe os ids com o refazer
/// (`renewing`, em minusculas) e liga `renewLimit` no registro da linha com uma delas, como o "Renovar" de uma ordem so.
@Suite("Renovar todas em lote: refazer quando vencer", .oneInchOn)
struct RenewBatchRenewLimitTests {
    typealias R = RenewBatchTests

    /// Um relogio fixo: duas montagens comparadas (`creates`, cujo `==` inclui o `validFrom`) nunca caem em segundos diferentes.
    static let now = Date(timeIntervalSince1970: 1_797_000_000)

    static func plan(_ rows: [OpenOrderRow], _ books: LimitOrderVenue, renewing: Set<String>) throws -> RenewBatchPlan {
        var answers: [String: LimitOrderPairSupport] = [:]
        for row in rows { answers[row.id] = .open }
        return RenewBatchPlanner.plan(rows: rows, books: books, walletID: R.wallet, cold: false, accounts: [Chain.base.id: try R.account],
                                      pairSupport: answers, renewing: renewing, now: Self.now)
    }

    /// O refazer do registro da linha (pela antiga do registro), nil sem registro.
    static func renews(_ plan: RenewBatchPlan) -> [String: Bool] {
        var out: [String: Bool] = [:]
        for record in plan.networks.flatMap(\.records) {
            guard let replacement = record.replacement else { continue }
            out[replacement.oldOrderID.lowercased()] = replacement.renewLimit == true
        }
        return out
    }

    @Test("Cada linha x cada escolha de livros: o refazer de qualquer ordem da linha vai para o registro; sem antiga cancelada, nada muda")
    func matrix() throws {
        let (cow, one, pair) = try R.rows()
        // Quem tem o refazer ligado: a da CoW sozinha, a da 1inch sozinha, e cada lado do par (o registro do par e o da CoW
        // quando ela sai; senao o da 1inch).
        // Pentest de 15/12/2026, A3: o par com um livro so fica fora do lote (`pairNeedsBoth`); so o par com as duas entra.
        for (row, books) in [(cow, LimitOrderVenue.cow), (cow, .both), (one, .oneInch), (one, .both), (pair, .both)] {
            let name = "\(row.lead.venue) \(row.orders.count) -> \(books)"
            for marked in row.orders {
                let plan = try Self.plan([row], books, renewing: [marked.id.lowercased()])
                let records = plan.networks.flatMap(\.records)
                #expect(records.count == 1, "\(name)")
                #expect(records.first?.replacement?.renewLimit == true, "\(name), ligada em \(marked.venue)")
            }
            // Sem nenhuma marcada, desligado (como antes).
            let off = try Self.plan([row], books, renewing: [])
            #expect(off.networks.flatMap(\.records).allSatisfy { $0.replacement?.renewLimit == nil }, "\(name)")
            // Outra ordem marcada (fora da linha): desligado.
            let other = try Self.plan([row], books, renewing: [R.hash(0x99)])
            #expect(other.networks.flatMap(\.records).allSatisfy { $0.replacement?.renewLimit == nil }, "\(name)")
        }
        // A linha sem antiga cancelada (so a gemea da que fica): sem registro, e o plano igual ao de sem refazer.
        for (row, books) in [(cow, LimitOrderVenue.oneInch), (one, .cow)] {
            let marked = try Self.plan([row], books, renewing: Set(row.orders.map { $0.id.lowercased() }))
            let plain = try Self.plan([row], books, renewing: [])
            #expect(marked.networks.flatMap(\.records).isEmpty)
            #expect(marked.networks.flatMap(\.creates) == plain.networks.flatMap(\.creates))
            #expect(marked.skipped == plain.skipped)
        }
    }

    @Test("Varias linhas: so a que tem o refazer liga, e o resto do plano nao muda")
    func severalRows() throws {
        let (cow, one, pair) = try R.rows()
        guard case .pair(_, let pairOne) = pair else { Issue.record("par"); return }
        let plan = try Self.plan([cow, one, pair], .both, renewing: [cow.lead.id.lowercased(), pairOne.id.lowercased()])
        let renews = Self.renews(plan)
        #expect(renews.count == 3)
        #expect(renews[cow.lead.id.lowercased()] == true)
        #expect(renews[one.lead.id.lowercased()] == false)
        // O registro do par e o da CoW (a da 1inch vai junto como irma): o refazer da 1inch liga o registro do par.
        #expect(renews[pair.lead.id.lowercased()] == true)
        // A ordem do lote e o resto do plano nao mudam com o refazer.
        let plain = try Self.plan([cow, one, pair], .both, renewing: [])
        #expect(plan.networks.flatMap(\.creates) == plain.networks.flatMap(\.creates))
        #expect(plan.networks.map { $0.cowCancels.flatMap { $0 }.map(\.id) } == plain.networks.map { $0.cowCancels.flatMap { $0 }.map(\.id) })
        #expect(plan.networks.map { $0.oneInchCancels.flatMap { $0 }.map(\.id) } == plain.networks.map { $0.oneInchCancels.flatMap { $0 }.map(\.id) })
    }
}
