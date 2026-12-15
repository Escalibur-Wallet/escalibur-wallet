@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// A espera do envio da ordem limite (pedido do dono, 09/12/2026): o passo e a contagem para a tela, as transacoes de antes
/// esperadas juntas, o appData registrado durante a espera, a nova tentativa curta da CoW atrasada e a nota da tela de envio.
/// Sem rede e sem esperar de verdade (a pausa da nova tentativa e a dos testes).
@Suite("Ordem limite: o envio por passos")
struct LimitSubmitProgressTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness

    static let week: TimeInterval = 7 * 86_400
    static let minimumOut = BigUInt(decimal: "40000000000000000")!

    static func request() throws -> LimitOrderRequest {
        LimitOrderRequest(walletID: UUID(), chain: .base, account: try EVMTestAccounts.testAccount(on: .base), sell: F.usdc,
                          buy: .native(.base), amountIn: F.amount, minimumOut: minimumOut, validFor: week)
    }

    /// O mesmo motor, com a pausa da nova tentativa anotada em `log`.
    static func pausing(_ engine: EVMTradeEngine, _ log: PauseLog) -> EVMTradeEngine {
        var services = engine.services
        services.pause = { await log.add($0) }
        return EVMTradeEngine(chain: engine.chain, services: services)!
    }

    // MARK: O passo e a contagem

    @Test("Sem nada antes: um passo so, \"Enviando a ordem\", sem contagem")
    func noPrerequisite() async throws {
        let engine = H.engine(state: FakeTradeChain(allowance: F.amount), cow: FakeCoW(), sources: [], transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(Self.request())
        #expect(plan.transactions.count == 1)
        let log = ProgressLog()
        let any: any TradeEngine = engine
        _ = try await any.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {}, progress: { log.add($0) })
        #expect(log.all == [LimitSubmitProgress(step: .sending, index: 1, total: 1)])
        #expect(log.all.first?.title == "Enviando a ordem")
        #expect(log.all.first?.count == nil)
    }

    @Test("Com a autorizacao: autorizando no 1 de 3, a espera no passo dela (2 de 3, com a nota dos minutos), enviando no 3 de 3")
    func oneApproval() async throws {
        let engine = H.engine(cow: FakeCoW(), sources: [], transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(Self.request())
        #expect(plan.transactions.count == 2)
        let log = ProgressLog()
        let any: any TradeEngine = engine
        _ = try await any.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {}, progress: { log.add($0) })
        // 14/12/2026: a espera e um passo proprio (antes ficava no numero da autorizacao, "1 de 2" parado por minutos).
        #expect(log.all == [
            LimitSubmitProgress(step: .approving, index: 1, total: 3),
            LimitSubmitProgress(step: .confirming, index: 2, total: 3),
            LimitSubmitProgress(step: .sending, index: 3, total: 3),
        ])
        #expect(log.all.map(\.title) == ["Autorizando o token", "Esperando a confirmação na rede", "Enviando a ordem"])
        #expect(log.all.map(\.count) == ["1 de 3", "2 de 3", "3 de 3"])
        #expect(log.all.map(\.note) == [nil, "Pode levar alguns minutos quando a rede está lenta. Não feche o app até terminar.", nil])
    }

    @Test("O envio sem `progress` (o de sempre) e a troca pela CoW nao avisam nada e saem iguais")
    func silentByDefault() async throws {
        let cow = FakeCoW()
        let engine = H.engine(cow: cow, sources: [], transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(Self.request())
        let ids = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan)
        #expect(ids.count == 1)
        #expect(await cow.registered == [CoWAppData.limitOrder])
    }

    // MARK: A nota da tela de envio

    @Test("A nota \"precisa de uma confirmacao antes\": so com uma transacao na rede antes da ordem")
    func sendingNote() async throws {
        let approve = H.engine(cow: FakeCoW(), sources: [], transport: try H.baseTransport())
        #expect(LimitSendingNote.waitsForConfirmation(try await approve.planLimitOrder(Self.request())))
        let exact = H.engine(state: FakeTradeChain(allowance: F.amount), cow: FakeCoW(), sources: [], transport: try H.baseTransport())
        #expect(!LimitSendingNote.waitsForConfirmation(try await exact.planLimitOrder(Self.request())))
    }

    // MARK: A nova tentativa curta da CoW

    @Test("CoW atrasada: \"sem autorizacao\" logo depois da confirmacao, a mesma ordem vai de novo em 3 s e sai na segunda")
    func lagRetrySucceeds() async throws {
        let cow = FakeCoW()
        await cow.rejectNext(["InsufficientAllowance"])
        let pauses = PauseLog()
        let engine = Self.pausing(H.engine(cow: cow, sources: [], transport: try H.baseTransport()), pauses)
        let plan = try await engine.planLimitOrder(Self.request())
        let ids = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan)
        #expect(ids == [Hex.encode(try EVMLimitOrderTests.uid(of: plan), prefix: true)])
        #expect(await cow.submitAttempts == 2)
        #expect(await cow.submitted.count == 1)
        #expect(await pauses.all == [.seconds(3)])
    }

    @Test("CoW atrasada de verdade: depois de duas novas tentativas, a recusa sai como sempre")
    func lagRetryGivesUp() async throws {
        let cow = FakeCoW()
        await cow.rejectNext(["InsufficientBalance", "InsufficientBalance", "InsufficientBalance", "InsufficientBalance"])
        let pauses = PauseLog()
        let engine = Self.pausing(H.engine(cow: cow, sources: [], transport: try H.baseTransport()), pauses)
        let plan = try await engine.planLimitOrder(Self.request())
        do {
            _ = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan)
            Issue.record("a recusa devia sair depois de duas novas tentativas")
        } catch let refusal as TradeRefusedForSure {
            #expect(refusal.reason.contains("saldo do token"))
            #expect(refusal.notes.contains { $0.contains("autorização do token entrou na rede") })
            #expect(refusal.signedOrder != nil)
        }
        #expect(await cow.submitAttempts == 3)
        #expect(await cow.submitted.isEmpty)
        #expect(await pauses.all == [.seconds(3), .seconds(3)])
    }

    // MARK: O "Cancelar" da tela de envio

    @Test("Cancelar na espera da confirmacao: nada vai a CoW, a ordem guardada sai, e a autorizacao enviada e dita numa linha")
    func stopDuringWait() async throws {
        let cow = FakeCoW()
        let engine = H.engine(cow: cow, sources: [], transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(Self.request())
        let stop = LimitSubmitStop()
        let accepted = AcceptLog()
        let log = ProgressLog()
        let any: any TradeEngine = engine
        do {
            _ = try await any.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {}, progress: {
                log.add($0)
                if $0.step == .confirming { accepted.add(stop.request()) }
            }, stop: stop)
            Issue.record("o envio devia parar antes da CoW")
        } catch let refusal as TradeRefusedForSure {
            #expect(refusal.stoppedByOwner)
            #expect(refusal.reason == "A ordem não foi enviada a nenhum livro, e a assinatura dela foi descartada.")
            #expect(refusal.notes.count == 1)
            #expect(refusal.signedOrder == nil)
        }
        #expect(accepted.all == [true])
        #expect(await cow.submitAttempts == 0)
        #expect(await cow.submitted.isEmpty)
        // O mesmo fim da recusa certa antes de a ordem sair: a ordem guardada nao vai mais (nem pelo "Enviar de novo").
        #expect(await engine.services.pendingOrders.entry(plan.id) == nil)
        #expect(log.all.map(\.step) == [.approving, .confirming])
        // Um toque depois disso tambem nao muda nada: o pedido ja foi aceito.
        #expect(stop.requested)
    }

    @Test("Cancelar depois de o envio a CoW comecar: sem efeito, a ordem sai e o resultado e o de verdade")
    func stopAfterPost() async throws {
        let cow = FakeCoW()
        let engine = H.engine(cow: cow, sources: [], transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(Self.request())
        let stop = LimitSubmitStop()
        let accepted = AcceptLog()
        let any: any TradeEngine = engine
        let result = try await any.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {}, progress: {
            if $0.step == .sending { accepted.add(stop.request()) }
        }, stop: stop)
        #expect(result.ids == [Hex.encode(try EVMLimitOrderTests.uid(of: plan), prefix: true)])
        #expect(accepted.all == [false])
        #expect(!stop.requested)
        #expect(await cow.submitted.count == 1)
    }

    @Test("Sem nada antes da ordem, o primeiro passo ja e o envio: o Cancelar nunca aparece, e um pedido de antes ainda para")
    func stopWithoutPrerequisite() async throws {
        let cow = FakeCoW()
        let engine = H.engine(state: FakeTradeChain(allowance: F.amount), cow: cow, sources: [], transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(Self.request())
        let log = ProgressLog()
        let any: any TradeEngine = engine
        _ = try await any.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {}, progress: { log.add($0) }, stop: LimitSubmitStop())
        #expect(log.all.allSatisfy { !$0.cancellable })
        // O pedido aceito antes do ponto, mesmo sem espera: nada sai, e sem transacao de antes nao ha nota.
        let stopped = LimitSubmitStop()
        #expect(stopped.request())
        let again = try await engine.planLimitOrder(Self.request())
        do {
            _ = try await any.submit(try EVMTestAccounts.sign(again), plan: again, beforeOneInch: {}, progress: { _ in }, stop: stopped)
            Issue.record("o pedido aceito devia parar")
        } catch let refusal as TradeRefusedForSure {
            #expect(refusal.stoppedByOwner)
            #expect(refusal.notes.isEmpty)
        }
        #expect(await cow.submitted.count == 1)
    }

    @Test("O botao segue os passos: so a autorizacao, o embrulho e a espera; o pedido depois do ponto nao vale")
    func cancellableSteps() {
        #expect(LimitSubmitProgress(step: .approving, index: 1, total: 2).cancellable)
        #expect(LimitSubmitProgress(step: .wrapping(native: "ETH", wrapped: "WETH"), index: 1, total: 3).cancellable)
        #expect(LimitSubmitProgress(step: .confirming, index: 1, total: 2).cancellable)
        #expect(!LimitSubmitProgress(step: .sending, index: 2, total: 2).cancellable)
        #expect(!LimitSubmitProgress(step: .sendingToCoW, index: 3, total: 4).cancellable)
        #expect(!LimitSubmitProgress(step: .sendingToOneInch, index: 4, total: 4).cancellable)
        let passed = LimitSubmitStop()
        #expect(passed.pass())
        #expect(!passed.request())
        #expect(!passed.requested)
        let stopped = LimitSubmitStop()
        #expect(stopped.request())
        #expect(!stopped.pass())
        #expect(stopped.request())
    }

    @Test("Outra recusa nunca vai de novo, nem a de autorizacao sem uma confirmacao agora")
    func lagRetryOnlyForLag() async throws {
        let other = FakeCoW()
        await other.rejectNext(["TooManyLimitOrders"])
        let pauses = PauseLog()
        let engine = Self.pausing(H.engine(cow: other, sources: [], transport: try H.baseTransport()), pauses)
        let plan = try await engine.planLimitOrder(Self.request())
        await #expect(throws: TradeRefusedForSure.self) { _ = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan) }
        #expect(await other.submitAttempts == 1)
        #expect(await pauses.all.isEmpty)

        // Sem nada antes da ordem (a autorizacao ja era a exata), "sem autorizacao" e a resposta da CoW, e sai na hora.
        let noApproval = FakeCoW()
        await noApproval.rejectNext(["InsufficientAllowance"])
        let exact = Self.pausing(H.engine(state: FakeTradeChain(allowance: F.amount), cow: noApproval, sources: [],
                                          transport: try H.baseTransport()), pauses)
        let bare = try await exact.planLimitOrder(Self.request())
        await #expect(throws: TradeRefusedForSure.self) { _ = try await exact.submit(try EVMTestAccounts.sign(bare), plan: bare) }
        #expect(await noApproval.submitAttempts == 1)
        #expect(await pauses.all.isEmpty)
    }
}

/// As ordens nas duas: as duas autorizacoes, a espera conjunta e o envio a cada livro.
@Suite("Ordem limite nas duas: o envio por passos", .oneInchOn)
struct DualLimitSubmitProgressTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests

    @Test("Nas duas com duas autorizacoes: 1 e 2 de 5 autorizando, a espera no 3, a CoW no 4 e a 1inch no 5")
    func dualTwoApprovals() async throws {
        let cow = FakeCoW()
        let oneInch = FakeOneInch()
        let engine = E.engine(cow: cow, oneInch: oneInch, transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(E.request(.both))
        #expect(plan.transactions.filter { $0 is EVMTransaction }.count == 2)
        #expect(plan.transactions.filter { $0 is EIP712ValidatedMessage }.count == 2)
        let log = ProgressLog()
        let any: any TradeEngine = engine
        let result = try await any.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {}, progress: { log.add($0) })
        #expect(result.ids.count == 2)
        // 14/12/2026: a espera e um passo proprio, depois das duas autorizacoes.
        #expect(log.all == [
            LimitSubmitProgress(step: .approving, index: 1, total: 5),
            LimitSubmitProgress(step: .approving, index: 2, total: 5),
            LimitSubmitProgress(step: .confirming, index: 3, total: 5),
            LimitSubmitProgress(step: .sendingToCoW, index: 4, total: 5),
            LimitSubmitProgress(step: .sendingToOneInch, index: 5, total: 5),
        ])
        #expect(log.all.map(\.title).suffix(2) == ["Enviando a ordem à CoW", "Enviando a ordem à 1inch"])
        // O appData saiu uma vez so, durante a espera.
        #expect(await cow.registered == [CoWAppData.limitOrder])
    }

    @Test("As duas autorizacoes esperadas juntas: a segunda falha na rede, e nada vai a CoW nem a 1inch")
    func parallelConfirmationFailureStops() async throws {
        let cow = FakeCoW()
        let oneInch = FakeOneInch()
        let transport = try H.baseTransport()
        let engine = E.engine(cow: cow, oneInch: oneInch, transport: transport)
        let plan = try await engine.planLimitOrder(E.request(.both))
        let signed = try EVMTestAccounts.sign(plan)
        let failing = signed[1].id.lowercased()
        let failed = String(decoding: try EVMFixtures.data("eth_getTransactionReceipt-binance8"), as: UTF8.self)
            .replacingOccurrences(of: "\"status\":\"0x1\"", with: "\"status\":\"0x0\"")
        transport.prepend { call in
            guard call.method == "eth_getTransactionReceipt", (call.params.first as? String)?.lowercased() == failing else { return nil }
            return Data(failed.utf8)
        }
        let log = ProgressLog()
        let any: any TradeEngine = engine
        await #expect(throws: SendEngineError.message("A autorização da ordem falhou na rede. A ordem não foi enviada.")) {
            _ = try await any.submit(signed, plan: plan, beforeOneInch: {}, progress: { log.add($0) })
        }
        // As duas sairam, uma depois da outra; nenhuma ordem foi a livro nenhum.
        #expect(transport.calls("eth_sendRawTransaction").contains { ($0.params.first as? String)?.lowercased() == Hex.encode(signed[0].raw, prefix: true).lowercased() })
        #expect(transport.calls("eth_sendRawTransaction").contains { ($0.params.first as? String)?.lowercased() == Hex.encode(signed[1].raw, prefix: true).lowercased() })
        #expect(await cow.submitted.isEmpty)
        #expect(await oneInch.submitted.isEmpty)
        let sends: [LimitSubmitProgress.Step] = [.sendingToCoW, .sendingToOneInch, .sending]
        #expect(!log.all.contains { sends.contains($0.step) })
        #expect(await engine.oneInchLeftDevice(plan: plan) == false)
    }

    // MARK: O "Cancelar" da tela de envio

    @Test("Nas duas, cancelar na espera da confirmacao: nada vai a CoW nem a 1inch, e o registro da 1inch sai como o nao enviado")
    func dualStopDuringWait() async throws {
        let cow = FakeCoW()
        let oneInch = FakeOneInch()
        let engine = E.engine(cow: cow, oneInch: oneInch, transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(E.request(.both))
        let stop = LimitSubmitStop()
        let accepted = AcceptLog()
        let log = ProgressLog()
        let any: any TradeEngine = engine
        do {
            _ = try await any.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {}, progress: {
                log.add($0)
                if $0.step == .confirming { accepted.add(stop.request()) }
            }, stop: stop)
            Issue.record("o envio devia parar antes da CoW")
        } catch let refusal as TradeRefusedForSure {
            #expect(refusal.stoppedByOwner)
            #expect(refusal.signedOrder == nil)
            #expect(refusal.notes == ["A autorização já enviada fica na rede, no valor exato desta ordem, e a taxa dela foi paga. A próxima ordem deste token ajusta esse valor."])
        }
        #expect(accepted.all == [true])
        #expect(await cow.submitAttempts == 0)
        #expect(await oneInch.submitted.isEmpty)
        #expect(!log.all.contains { !$0.cancellable })
        // O mesmo que a CoW recusando nas duas: a ordem da 1inch nao saiu, e o app tira o registro gravado antes.
        #expect(await engine.oneInchLeftDevice(plan: plan) == false)
    }

    @Test("Nas duas, depois de a CoW aceitar: o Cancelar nao vale, e as duas saem como sempre")
    func dualStopAfterCoW() async throws {
        let cow = FakeCoW()
        let oneInch = FakeOneInch()
        let engine = E.engine(cow: cow, oneInch: oneInch, transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(E.request(.both))
        let stop = LimitSubmitStop()
        let accepted = AcceptLog()
        let any: any TradeEngine = engine
        let result = try await any.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {}, progress: {
            if $0.step == .sendingToCoW || $0.step == .sendingToOneInch { accepted.add(stop.request()) }
        }, stop: stop)
        #expect(result.ids.count == 2)
        #expect(accepted.all == [false, false])
        #expect(await cow.submitted.count == 1)
        #expect(await oneInch.submitted.count == 1)
    }

    @Test("So na 1inch, cancelar na espera: nada vai a 1inch")
    func oneInchStopDuringWait() async throws {
        let oneInch = FakeOneInch()
        let engine = E.engine(oneInch: oneInch, transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(E.request(.oneInch))
        #expect(plan.transactions.contains { $0 is EVMTransaction })
        let stop = LimitSubmitStop()
        let any: any TradeEngine = engine
        await #expect(throws: TradeRefusedForSure.self) {
            _ = try await any.submit(try EVMTestAccounts.sign(plan), plan: plan, beforeOneInch: {}, progress: {
                if $0.step == .confirming { stop.request() }
            }, stop: stop)
        }
        #expect(await oneInch.submitted.isEmpty)
        #expect(await engine.oneInchLeftDevice(plan: plan) == false)
    }

    @Test("A nota: a ordem nas duas com autorizacao espera a confirmacao; so as duas mensagens (nenhuma transacao), nao")
    func dualNote() async throws {
        let engine = E.engine(oneInch: FakeOneInch(), transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(E.request(.both))
        #expect(LimitSendingNote.waitsForConfirmation(plan))
        // As mesmas duas mensagens sem nada antes: a conta antiga ("a ultima e mensagem e ha mais de uma") dizia que esperava.
        let messages = plan.transactions.filter { $0 is EIP712ValidatedMessage }
        #expect(messages.count == 2)
        let bare = SigningPlan(walletID: plan.walletID, chain: plan.chain, review: plan.review, transactions: messages)
        #expect(!LimitSendingNote.waitsForConfirmation(bare))
    }
}

/// O passo do envio, anotado na ordem em que o motor avisa.
final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [LimitSubmitProgress] = []

    func add(_ progress: LimitSubmitProgress) { lock.withLock { items.append(progress) } }
    var all: [LimitSubmitProgress] { lock.withLock { items } }
}

/// O que cada toque no "Cancelar" respondeu (`LimitSubmitStop.request`).
final class AcceptLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Bool] = []

    func add(_ accepted: Bool) { lock.withLock { items.append(accepted) } }
    var all: [Bool] { lock.withLock { items } }
}

/// As pausas da nova tentativa, sem esperar.
actor PauseLog {
    private(set) var all: [Duration] = []
    func add(_ pause: Duration) { all.append(pause) }
}
