@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// O que a tela diz quando a ordem "So 1inch" nao sai (15/12/2026: um dono vendendo KISHU por USDT so via o texto generico
/// "Não foi possível preparar a ordem limite agora."). Tudo por `planLimitOrder`, o caminho da tela, com o texto final.
@Suite("Ordem limite na 1inch: o motivo certo chega a tela", .oneInchOn)
struct LimitOneInchMessagesTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness
    typealias E = EVMOneInchEngineTests

    static let generic = SendEngineError.message("Não foi possível preparar a ordem limite agora. Nada foi assinado.")
    static let blocked = "A 1inch recusou o pedido desta conexão. Tente de novo mais tarde. Nada foi assinado."

    /// O motor com a CoW negociando o par (a CoW entre as opcoes) ou recusando o token (so a 1inch).
    static func engine(cowTrades: Bool, oneInch: FakeOneInch = FakeOneInch(), oneInchChain: FakeOneInchChain = FakeOneInchChain(),
                       state: FakeTradeChain = FakeTradeChain()) async throws -> EVMTradeEngine {
        let cow = FakeCoW()
        await cow.setPairAnswer(cowTrades ? .supported : .unsupported("UnsupportedToken"))
        await state.setTaxed(try EVMAddress("0x4200000000000000000000000000000000000006"), false)
        await state.setTaxed(F.usdcToken.contract, false)
        return E.engine(state: state, cow: cow, oneInch: oneInch, oneInchChain: oneInchChain, transport: try H.baseTransport())
    }

    static func text(_ engine: EVMTradeEngine, _ request: LimitOrderRequest? = nil) async throws -> String? {
        do {
            _ = try await engine.planLimitOrder(try request ?? E.request(.oneInch))
            return nil
        } catch SendEngineError.message(let text) {
            return text
        }
    }

    @Test("A lista das ordens da 1inch sem resposta: \"nao respondeu\"; o conselho da CoW so quando ela e opcao desta ordem")
    func ordersListFails() async throws {
        for cowTrades in [true, false] {
            let oneInch = FakeOneInch()
            await oneInch.failOpenOrders(TradeStateError.badResponse("lista"))
            let engine = try await Self.engine(cowTrades: cowTrades, oneInch: oneInch)
            let expected = cowTrades
                ? "A 1inch não respondeu agora. Tente de novo em instantes ou crie a ordem só na CoW."
                : "A 1inch não respondeu agora. Tente de novo em instantes. Nada foi assinado."
            #expect(try await Self.text(engine) == expected)
        }
    }

    @Test("Sem internet e demora na lista: os textos da rede de sempre")
    func ordersListOfflineOrSlow() async throws {
        for (failure, expected) in [(HTTPClient.Failure.offline, "Sem conexão com a internet."),
                                    (.timeout, "A rede demorou para responder. Tente de novo em instantes.")] {
            let oneInch = FakeOneInch()
            await oneInch.failOpenOrders(failure)
            #expect(try await Self.text(try await Self.engine(cowTrades: false, oneInch: oneInch)) == expected)
        }
    }

    @Test("O /fee-info com 429: limite de consultas; com 402, 403 ou 451: a recusa desta conexao, sem prometer nada")
    func feeInfoRefusals() async throws {
        let oneInch = FakeOneInch()
        await oneInch.failFee(HTTPClient.Failure.status(429))
        #expect(try await Self.text(try await Self.engine(cowTrades: false, oneInch: oneInch))
                == "Os provedores estão limitando as consultas agora. Tente de novo em instantes.")
        for status in [402, 403, 451] {
            let refused = FakeOneInch()
            await refused.failFee(HTTPClient.Failure.status(status))
            #expect(try await Self.text(try await Self.engine(cowTrades: true, oneInch: refused)) == Self.blocked, "\(status)")
        }
        // A mesma recusa vinda do cliente da 1inch, e na lista das ordens.
        let client = FakeOneInch()
        await client.failOpenOrders(OneInchClientError.rejected(403))
        #expect(try await Self.text(try await Self.engine(cowTrades: false, oneInch: client)) == Self.blocked)
        // A taxa fora do que a Escalibur aceita: sem o conselho da CoW quando ela nao negocia o token.
        let fee = FakeOneInch()
        await fee.failFee(OneInchClientError.feeTermsRefused("teto"))
        #expect(try await Self.text(try await Self.engine(cowTrades: false, oneInch: fee))
                == "A 1inch pediu uma taxa fora do que a Escalibur aceita para este par. Nada foi assinado.")
    }

    @Test("Falta ETH para a taxa da autorizacao a 1inch: o texto diz isso")
    func nativeShortForApproval() async throws {
        let chain = FakeOneInchChain()
        await chain.setNativeBalance(1)
        let text = try await Self.text(try await Self.engine(cowTrades: false, oneInchChain: chain))
        #expect(text == "Falta ETH para a taxa da autorização à 1inch. Nada foi assinado.")
    }

    @Test("O saldo do token nao cobre esta ordem mais as abertas na 1inch: o texto diz que as abertas contam")
    func tokenShortCountingOpenOrders() async throws {
        let oneInch = FakeOneInch()
        let state = FakeTradeChain()
        let engine = try await Self.engine(cowTrades: false, oneInch: oneInch, state: state)
        // Uma ordem da 1inch ja aberta vendendo o mesmo valor; o saldo cobre uma so.
        await oneInch.setListed([try await E.listedSolo(engine)])
        await state.setTokenBalance(F.amount)
        #expect(try await Self.text(engine) == "Saldo insuficiente para esta ordem, somando o que as suas ordens abertas já vendem deste token.")
    }

    @Test("A fila local a frente da rede: o texto de sempre, e o app volta a reconhecer para limpar a fila")
    func localNonceQueueAhead() async throws {
        let engine = try await Self.engine(cowTrades: false)
        let request = LimitOrderRequest(walletID: UUID(), chain: .base, account: try EVMTestAccounts.testAccount(on: .base), sell: F.usdc,
                                        buy: E.weth, amountIn: F.amount, minimumOut: E.minimumOut, validFor: 7 * 86_400,
                                        nonceQueue: PendingNonceQueue(nextNonce: 40, pendingHashes: []), venue: .oneInch)
        do {
            _ = try await engine.planLimitOrder(request)
            Issue.record("a ordem nao podia ser montada")
        } catch let error as SendEngineError {
            #expect(error == .message(EVMEngineMessages.localNonceQueueAhead))
            #expect(error.isLocalNonceQueueAhead)
        }
    }

    @Test("As recusas do planejador da 1inch, uma a uma: nenhuma cai no texto generico")
    func plannerRefusalsMapped() {
        let refusals: [DualLimitRefusal] = [
            .unsupportedChain, .notALimitOrder, .nativeBuyNotSupported, .routerHasNoCode, .slotInUse, .oneInch(.invalidFee),
            .cow(.insufficientBalance(needed: 2, available: 1)), .cow(.validityOutOfRange), .plan(.insufficientNativeBalance(needed: 2, available: 1)),
            .plan(.feeAboveCeiling), .plan(.localNonceQueueAhead), .plan(.nonceSourcesDisagree),
        ]
        for refusal in refusals {
            let error = EVMEngineMessages.userFacing(refusal, .limitOrder, chain: .base)
            #expect(error != Self.generic, "\(refusal)")
        }
        for failure: OneInchClientError in [.rejected(429), .rejected(403), .badResponse("x"), .relayWithoutKey, .unsupportedChain,
                                            .feeTermsRefused("x"), .malformedSignature] {
            #expect(EVMEngineMessages.userFacing(failure, .limitOrder, chain: .base) != Self.generic, "\(failure)")
        }
        #expect(EVMEngineMessages.userFacing(DualLimitRefusal.plan(.localNonceQueueAhead), .limitOrder, chain: .base).isLocalNonceQueueAhead)
    }
}
