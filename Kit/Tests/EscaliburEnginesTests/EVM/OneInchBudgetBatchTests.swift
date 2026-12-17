@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// O orcamento da chave da 1inch no "Renovar todas" (15/12/2026): a chave e uma so para todos os usuarios, e o plano gratis
/// da 1inch da 60 pedidos por minuto para a conta inteira. O lote de 50 ordens nas duas fazia ~150 pedidos de um aparelho so
/// em poucos minutos. Aqui, contados pelos fakes: a lista da 1inch uma vez por volta da montagem (e nao uma por ordem), o
/// `/fee-info` uma vez por ordem (os termos podem depender dos valores) e o envio uma vez por ordem.
@Suite("Orcamento da 1inch: o lote", .oneInchOn)
struct OneInchBudgetBatchTests {
    typealias F = EVMTradeFixtures
    typealias E = EVMOneInchEngineTests
    typealias T = LimitTwinEngineTests

    /// `count` ordens novas nas duas, do mesmo par, sem antiga (nada a provar), cada uma com o prazo 2 minutos antes da
    /// anterior (UIDs diferentes na CoW), como o planejador faz com as iguais.
    static func creates(_ count: Int, venue: LimitOrderVenue = .both, varyAmounts: Bool = false) throws -> [RenewCreate] {
        let account = try T.account
        return (0..<count).map { index in
            RenewCreate(rowID: "linha-\(index)", chain: .base, account: account, sell: F.usdc, buy: E.weth,
                        amountIn: varyAmounts ? F.amount + BigUInt(index) : F.amount, minimumOut: E.minimumOut, venue: venue,
                        validFor: RenewBatchPlanner.validFor - TimeInterval(index) * RenewBatchPlanner.duplicateSpacing, twinOf: nil,
                        replacesCoW: nil, replacesOneInch: nil, replacesOneInchSlot: nil, shownSold: 0)
        }
    }

    struct Counts: Equatable {
        var lists = 0
        var fees = 0
        var submits = 0
        var lookups = 0
        var planned = 0
        var total: Int { lists + fees + submits + lookups }
    }

    /// Monta e envia `count` ordens nas duas como o condutor: blocos de `RenewBatchDriver.chunkSize`, cada bloco montado pelo
    /// `RenewBatchComposer` e enviado ordem por ordem. Devolve o que o fake da 1inch contou.
    static func run(count: Int, varyAmounts: Bool = false) async throws -> Counts {
        let r = try await T.rig(balance: F.amount * BigUInt(count + 1))
        await r.chain.setFreshSlots(true)
        let all = try Self.creates(count, varyAmounts: varyAmounts)
        var counts = Counts()
        for start in stride(from: 0, to: all.count, by: RenewBatchDriver.chunkSize) {
            let chunk = Array(all[start..<min(start + RenewBatchDriver.chunkSize, all.count)])
            let network = RenewBatchNetworkPlan(chain: .base, account: try T.account, cowCancels: [], oneInchCancels: [], creates: chunk, records: [])
            let plans = await RenewBatchComposer.planCreates(network, engine: r.engine, walletID: T.wallet, cowCancels: [:], oneInchCancels: [:],
                                                             nonceQueue: nil, oneInchRecords: [])
            #expect(plans.refused.isEmpty, "\(plans.refused.map(\.reason))")
            counts.planned += plans.planned.count
            for item in plans.planned {
                _ = try await r.engine.submit(try EVMTestAccounts.sign(item.plan), plan: item.plan, beforeOneInch: {})
            }
        }
        counts.lists = await r.oneInch.openCalls + r.oneInch.listCalls
        counts.fees = await r.oneInch.feeCalls
        counts.submits = await r.oneInch.submitted.count
        counts.lookups = await r.oneInch.lookups
        return counts
    }

    /// Antes (14/12/2026, medido com este mesmo teste no codigo de antes): 50 listas, 50 fee-info e 50 envios, 150 pedidos.
    @Test("50 ordens nas duas: a lista uma vez por volta (FIX 9b: um bloco so), a taxa por pergunta, o envio por ordem")
    func fiftyBoth() async throws {
        let same = try await Self.run(count: 50)
        #expect(same.planned == 50)
        #expect(same == Counts(lists: 1, fees: 1, submits: 50, lookups: 0, planned: 50))
        // Os valores diferentes (o caso comum): uma taxa por ordem, a lista ainda uma por volta.
        let varied = try await Self.run(count: 50, varyAmounts: true)
        #expect(varied == Counts(lists: 1, fees: 50, submits: 50, lookups: 0, planned: 50))
        print("1inch, 50 nas duas (antes: 150): valores iguais \(same.total) (listas \(same.lists), fee-info \(same.fees), envios \(same.submits)); "
              + "valores diferentes \(varied.total) (listas \(varied.lists), fee-info \(varied.fees), envios \(varied.submits))")
    }

    @Test("Uma volta de 20 ordens iguais: uma lista e uma taxa; a volta seguinte (depois de uma recusa) le de novo")
    func sharedRound() async throws {
        let r = try await T.rig(balance: F.amount * 21)
        await r.chain.setFreshSlots(true)
        let network = RenewBatchNetworkPlan(chain: .base, account: try T.account, cowCancels: [], oneInchCancels: [], creates: try Self.creates(20),
                                            records: [])
        let plans = await RenewBatchComposer.planCreates(network, engine: r.engine, walletID: T.wallet, cowCancels: [:], oneInchCancels: [:],
                                                         nonceQueue: nil, oneInchRecords: [])
        #expect(plans.planned.count == 20 && plans.refused.isEmpty)
        #expect(await r.oneInch.openCalls == 1)
        #expect(await r.oneInch.feeCalls == 1)
        // Os valores diferentes: a taxa de cada pergunta (os termos podem depender dos valores); a lista, uma.
        let fresh = try await T.rig(balance: F.amount * 21)
        await fresh.chain.setFreshSlots(true)
        let varied = RenewBatchNetworkPlan(chain: .base, account: try T.account, cowCancels: [], oneInchCancels: [],
                                           creates: try Self.creates(20, varyAmounts: true), records: [])
        let variedPlans = await RenewBatchComposer.planCreates(varied, engine: fresh.engine, walletID: T.wallet, cowCancels: [:], oneInchCancels: [:],
                                                               nonceQueue: nil, oneInchRecords: [])
        #expect(variedPlans.planned.count == 20)
        #expect(await fresh.oneInch.openCalls == 1)
        #expect(await fresh.oneInch.feeCalls == 20)
        // Saldo para 19: a soma das 20 nao cabe, a primeira e recusada, e a volta seguinte le a lista de novo (uma vez).
        let short = try await T.rig(balance: F.amount * 19)
        await short.chain.setFreshSlots(true)
        let again = await RenewBatchComposer.planCreates(network, engine: short.engine, walletID: T.wallet, cowCancels: [:], oneInchCancels: [:],
                                                         nonceQueue: nil, oneInchRecords: [])
        #expect(!again.refused.isEmpty)
        let rounds = 1 + again.refused.filter { $0.reason != RenewBatchComposer.tooManyRounds }.count
        #expect(await short.oneInch.openCalls == min(rounds, RenewBatchComposer.maxRounds))
    }

    @Test("A lista que falhou na volta nao fica: com 429, as ordens ficam para a seguinte (sem recusa), e nada e montado com lista velha")
    func failedListNotKept() async throws {
        let r = try await T.rig(balance: F.amount * 5)
        await r.chain.setFreshSlots(true)
        await r.oneInch.failOpenOrders(HTTPClient.Failure.status(429))
        let network = RenewBatchNetworkPlan(chain: .base, account: try T.account, cowCancels: [], oneInchCancels: [], creates: try Self.creates(4),
                                            records: [])
        // The one retry pauses `listRetryPause` on the assembly's sleeper (the driver passes `deps.sleep`), never for real.
        let clock = RoundClock(Date(timeIntervalSince1970: 1_795_000_000))
        let start = clock.now
        let plans = await RenewBatchComposer.$assemblyClock.withValue({ clock.now }) {
            await RenewBatchComposer.$assemblySleep.withValue({ clock.advance(TimeInterval($0.components.seconds)) }) {
                await RenewBatchComposer.$assemblyDeadline.withValue(start.addingTimeInterval(RenewBatchComposer.assemblyBudget)) {
                    await RenewBatchComposer.planCreates(network, engine: r.engine, walletID: T.wallet, cowCancels: [:], oneInchCancels: [:],
                                                         nonceQueue: nil, oneInchRecords: [])
                }
            }
        }
        #expect(clock.now.timeIntervalSince(start) == OneInchRoundReads.listRetryPause)
        #expect(plans.planned.isEmpty)
        // Auditoria 2 de 17/12/2026, item 2: o 429 (a chave esgotada por outros usuarios) nao recusa: as linhas ficam para a
        // confirmacao seguinte, e a tela diz que a 1inch esta limitando.
        #expect(plans.refused.isEmpty, "\(plans.refused.map(\.reason))")
        #expect(plans.deferred.count == 4 && plans.rateLimited)
        // A lista com 429 foi pedida de novo uma vez (`listRetryPause`), e nenhuma falha ficou guardada.
        #expect(await r.oneInch.openCalls == 2)
        await r.oneInch.failOpenOrders(nil)
        let again = await RenewBatchComposer.planCreates(network, engine: r.engine, walletID: T.wallet, cowCancels: [:], oneInchCancels: [:],
                                                         nonceQueue: nil, oneInchRecords: [])
        #expect(again.planned.count == 4 && !again.rateLimited)
    }

    @Test("O tempo que o orcamento acrescenta ao lote de 50 (pior caso: os pedidos um atras do outro, sem pausa do dono)")
    func addedTime() async throws {
        // Os pedidos do lote na ordem: por bloco, a lista e as taxas da montagem, depois os envios.
        func lastWait(_ calls: Int) async -> TimeInterval {
            let limiter = OneInchRateLimiter(clock: { 0 }, sleep: { _ in })
            var last: TimeInterval = 0
            for _ in 0..<calls { last = await limiter.reserve(.patient) ?? .infinity }
            return last
        }
        let varied = await lastWait(3 + 50 + 50)
        let same = await lastWait(3 + 3 + 50)
        // Antes, o envio ja tinha 400 ms entre uma ordem e a seguinte (`RenewBatchSender.spacing`): 49 x 0,4 s.
        let before = 49 * 0.4
        // Pentest de 15/12/2026, I2: o lote anda a 2/3 do ritmo, e a tela fica com o resto. Auditoria de 17/12/2026, H2: o ritmo
        // e o teto publicado da chave (60 por minuto): o lote a 40 (1,5 s); eram 3 s (296 e 155).
        #expect(abs(varied - 148) < 0.001 && abs(same - 77.5) < 0.001)
        print("1inch, tempo do lote de 50: valores diferentes \(varied) s (antes ~\(before) s), valores iguais \(same) s")
    }
}
