@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// A4 (caca de bugs de 09/12/2026): a espera do cancelamento (6 a 40 minutos) nao morre no primeiro erro passageiro de
/// leitura. A leitura que falha conta como "ainda esperando" ate o prazo; so os vereditos encerram na hora.
@Suite("Espera do cancelamento: leitura que falha nao encerra", .oneInchOn)
struct CancellationWaitReadTests {
    typealias P = PentestFinalLimitTests

    @Test("CoW: a leitura estrita falha 3 vezes (um operador um bloco atras) e depois responde: a prova sai")
    func cowReadFailsThenAnswers() async throws {
        let s = try await P.setup()
        await s.state.failFilled(times: 3)
        let told = Counter()
        let proved = try await CancellationWait.untilCoWCancelled(s.engine, account: s.account, cancel: P.reference(s.uid), shownSold: 0,
                                                                  attempts: 5, interval: .milliseconds(1), waiting: { await told.bump() })
        #expect(proved)
        #expect(await s.state.strictFilledReads == 4)
        // A tela soube uma vez que a espera comecou.
        #expect(await told.value == 1)
    }

    @Test("CoW: a leitura que nunca responde ate o prazo: erro com o texto da prova que faltou")
    func cowReadNeverAnswers() async throws {
        let s = try await P.setup()
        await s.state.failFilled(times: 100)
        let message = await P.message {
            _ = try await CancellationWait.untilCoWCancelled(s.engine, account: s.account, cancel: P.reference(s.uid), shownSold: 0,
                                                             attempts: 4, interval: .milliseconds(1))
        }
        #expect(message == EVMTradeEngine.cowCancelUnproven)
        #expect(await s.state.strictFilledReads == 4)
    }

    @Test("CoW: o veredito encerra na hora, sem ler de novo; a falta da referencia tambem")
    func cowVerdictEndsAtOnce() async throws {
        let s = try await P.setup()
        await s.state.setCoWOutcome(P.tx, .filledFirst)
        let executed = await P.message {
            _ = try await CancellationWait.untilCoWCancelled(s.engine, account: s.account, cancel: P.reference(s.uid), shownSold: 0,
                                                             attempts: 5, interval: .milliseconds(1))
        }
        #expect(executed == EVMTradeEngine.cowExecutedBeforeCancel)
        #expect(await s.state.strictFilledReads == 1)
        // Sem a referencia do cancelamento: nada a esperar, a recusa e na hora.
        let missing = await P.message {
            _ = try await CancellationWait.untilCoWCancelled(s.engine, account: s.account, cancel: nil, shownSold: 0,
                                                             attempts: 5, interval: .milliseconds(1))
        }
        #expect(missing == EVMTradeEngine.cowCancelUnproven)
        #expect(await s.state.strictFilledReads == 1)
    }

    @Test("CoW: a API da CoW muda duas vezes e depois responde: a prova sai")
    func cowAPIFailsThenAnswers() async throws {
        let s = try await P.setup()
        let validTo = try #require(CoWProtocol.validTo(ofUID: s.uid))
        await s.cow.setStatuses([:])
        let cow = s.cow
        let calls = Counter()
        // A cada leitura que falha, a espera tenta de novo; na terceira, a API voltou.
        let proved = try await CancellationWait.untilCoWCancelled(s.engine, account: s.account, cancel: P.reference(s.uid), shownSold: 0,
                                                                  attempts: 5, interval: .milliseconds(1), waiting: {
            await calls.bump()
            await cow.setStatus(try! LimitRenewalOneInchTests.cowStatus(uid: s.uid, validTo: validTo, invalidated: true))
        })
        #expect(proved)
        #expect(await calls.value == 1)
    }

    @Test("1inch: a leitura da faixa falha 2 vezes e depois responde: a prova sai")
    func oneInchReadFailsThenAnswers() async throws {
        let p = try await DualLimitTwinTests.placed()
        let account = try EVMTestAccounts.testAccount(on: .base)
        let tx = "0x" + String(repeating: "e2", count: 32)
        let hash = try #require(Hex.decode(p.twin.oneInchHash))
        let reference = OneInchCancelReference(orderHash: hash, transaction: tx,
                                               base: OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32)))
        await p.chain.setWord(p.twin.oneInchSlot, 3)
        await p.chain.setOutcome(tx, .cancelledFirst)
        await p.chain.failSlot(times: 2)
        let before = await p.chain.slotReads
        let proved = try await CancellationWait.untilOneInchClosed(p.engine, account: account, slot: p.twin.oneInchSlot, cancel: reference,
                                                                   attempts: 5, interval: .milliseconds(1))
        #expect(proved)
        #expect(await p.chain.slotReads - before == 3)
        // A executada antes do cancelamento: veredito, sem esperar mais.
        await p.chain.setOutcome(tx, .filledFirst)
        let reads = await p.chain.slotReads
        await #expect(throws: (any Error).self) {
            _ = try await CancellationWait.untilOneInchClosed(p.engine, account: account, slot: p.twin.oneInchSlot, cancel: reference,
                                                              attempts: 5, interval: .milliseconds(1))
        }
        #expect(await p.chain.slotReads - reads == 1)
    }

    @Test("Auditoria de 17/12/2026, M1: a carteira da ordem deixou de estar aberta no meio da espera: para com CancellationError, sem ler mais")
    func stopsWhenNoLongerWanted() async throws {
        let s = try await P.setup()
        await s.state.failFilled(times: 100)
        let wanted = Counter()
        await #expect(throws: CancellationError.self) {
            _ = try await CancellationWait.untilCoWCancelled(s.engine, account: s.account, cancel: P.reference(s.uid), shownSold: 0,
                                                             attempts: 10, interval: .milliseconds(1), stillWanted: {
                await wanted.bump()
                return await wanted.value <= 2
            })
        }
        // Duas leituras com a carteira aberta; a terceira nao sai.
        #expect(await s.state.strictFilledReads == 2)

        let p = try await DualLimitTwinTests.placed()
        let account = try EVMTestAccounts.testAccount(on: .base)
        let hash = try #require(Hex.decode(p.twin.oneInchHash))
        let reference = OneInchCancelReference(orderHash: hash, transaction: "0x" + String(repeating: "e3", count: 32),
                                               base: OneInchCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32)))
        let before = await p.chain.slotReads
        await #expect(throws: CancellationError.self) {
            _ = try await CancellationWait.untilOneInchClosed(p.engine, account: account, slot: p.twin.oneInchSlot, cancel: reference,
                                                              attempts: 10, interval: .milliseconds(1), stillWanted: { false })
        }
        #expect(await p.chain.slotReads == before)
    }
}
