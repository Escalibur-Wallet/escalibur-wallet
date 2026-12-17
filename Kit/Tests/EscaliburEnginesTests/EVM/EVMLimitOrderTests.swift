@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// Ordem limite pela CoW e o cancelamento fora da cadeia, sem rede: estado sintetico, a
/// CoW de mentira conferindo a assinatura com o codigo real do `CoWClient`, e a Base pelo
/// transporte gravado.
@Suite("Motor EVM: ordem limite")
struct EVMLimitOrderTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness

    static let week: TimeInterval = 7 * 86_400
    /// 100 USDC por no minimo 0,04 ETH.
    static let minimumOut = BigUInt(decimal: "40000000000000000")!

    static func request(minimumOut: BigUInt = minimumOut, validFor: TimeInterval? = week) throws -> LimitOrderRequest {
        LimitOrderRequest(walletID: UUID(), chain: .base, account: try EVMTestAccounts.testAccount(on: .base), sell: F.usdc,
                          buy: .native(.base), amountIn: F.amount, minimumOut: minimumOut, validFor: validFor)
    }

    @Test("Minimo minusculo: a ordem grava exatamente o minimo calculado, sem preco decimal no meio")
    func tinyPrice() async throws {
        let cow = FakeCoW()
        let engine = H.engine(cow: cow, sources: [], transport: try H.baseTransport())
        let minimum = BigUInt(123)
        let plan = try await engine.planLimitOrder(Self.request(minimumOut: minimum))
        let order = try #require(plan.transactions.last as? EIP712ValidatedMessage)
        #expect(order.typedData.message["buyAmount"] == .string("123"))
    }

    @Test("Ordem limite: autorizacao exata ao VaultRelayer e ordem EIP-712; o envio espera a autorizacao e devolve o UID")
    func limitOrder() async throws {
        let transport = try H.baseTransport()
        let cow = FakeCoW()
        let engine = H.engine(cow: cow, sources: [], transport: transport)
        let plan = try await engine.planLimitOrder(Self.request())
        #expect(plan.review.kind == .limitOrder)
        #expect(plan.review.transactionCount == 2)
        let approve = try #require(plan.transactions.first as? EVMTransaction)
        #expect(approve.data == ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: F.amount))
        let order = try #require(plan.transactions.last as? EIP712ValidatedMessage)
        #expect(order.typedData.primaryType == "Order")
        #expect(order.typedData.message["buyAmount"] == .string(Self.minimumOut.decimalString))
        #expect(order.typedData.message["feeAmount"] == .string("0"))
        #expect(plan.review.lines.contains { $0.label == "Recebe, no mínimo" && $0.value == "0,04\u{00A0}ETH" })
        #expect(plan.review.lines.contains { $0.label == "Taxa da Escalibur" && $0.value == "Sem taxa da Escalibur" })

        let signed = try EVMTestAccounts.sign(plan)
        let result = try await engine.submit(signed, plan: plan)
        // O UID: digesto da ordem, dono e validTo. A CoW de mentira so aceitou depois de
        // conferir a assinatura com o codigo do cliente real.
        let uid = try #require(result.first.flatMap { Hex.decode($0) })
        #expect(result.count == 1 && uid.count == CoWProtocol.uidLength)
        #expect(Array(uid.prefix(32)) == order.digest)
        #expect(CoWProtocol.owner(ofUID: uid) == order.account.address)
        #expect(await cow.submitted == [uid])
        #expect(await cow.registered == [CoWAppData.limitOrder])
        // A autorizacao saiu e foi acompanhada antes da ordem.
        #expect(transport.calls("eth_sendRawTransaction").count == 2)
        #expect(!transport.calls("eth_getTransactionReceipt").isEmpty)

        // Um plano e enviado uma vez so.
        await #expect(throws: SendEngineError.message("A ordem venceu antes de ser enviada. Monte a ordem de novo.")) {
            _ = try await engine.submit(signed, plan: plan)
        }
    }

    @Test("Auditoria 2, B4: sobra de autorizacao ao VaultRelayer e reduzida ao valor da ordem; exata, nada a autorizar")
    func approvalCap() async throws {
        let leftover = H.engine(state: FakeTradeChain(allowance: BigUInt(1_000_000_000)), cow: FakeCoW(), sources: [], transport: try H.baseTransport())
        let reduced = try await leftover.planLimitOrder(Self.request())
        #expect(reduced.review.transactionCount == 2)
        let approve = try #require(reduced.transactions.first as? EVMTransaction)
        #expect(approve.data == ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: F.amount))
        #expect(reduced.review.lines.contains { $0.label == "Autorização atual" })
        #expect(reduced.review.lines.contains { $0.label == "Outras ordens" && $0.value.contains("vem só da CoW") })

        let exact = H.engine(state: FakeTradeChain(allowance: F.amount), cow: FakeCoW(), sources: [], transport: try H.baseTransport())
        let plan = try await exact.planLimitOrder(Self.request())
        #expect(plan.transactions.count == 1 && plan.transactions.first is EIP712ValidatedMessage)
        #expect(plan.review.lines.contains { $0.label == "Autorização" && $0.value == "Já existe e é exatamente o valor da ordem" })
    }

    @Test("Auditoria 2 de 17/12/2026, item 3: sem transacao antes, a sessao e conferida logo antes do livro; travado, nada sai")
    func sessionCheckedBeforeBook() async throws {
        let cow = FakeCoW()
        let engine = H.engine(state: FakeTradeChain(allowance: F.amount), cow: cow, sources: [], transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(Self.request())
        #expect(plan.transactions.count == 1)
        let signed = try EVMTestAccounts.sign(plan)
        do {
            _ = try await engine.submit(signed, plan: plan, oneInchGate: { true }, stillSameSession: { false }, progress: { _ in }, stop: nil)
            Issue.record("saiu travado")
        } catch let refused as TradeRefusedForSure {
            #expect(refused.sessionChanged && !refused.rateLimited)
        }
        #expect(await cow.submitted.isEmpty)
        // Destravado na mesma sessao: o mesmo plano sai (a entrada ficou).
        let result = try await engine.submit(signed, plan: plan, oneInchGate: { true }, stillSameSession: { true }, progress: { _ in }, stop: nil)
        let posted = await cow.submitted.count
        #expect(result.ids.count == 1 && posted == 1)
    }

    @Test("Autorizacao revertida na cadeia: a ordem nao vai para a CoW")
    func prerequisiteFailed() async throws {
        let cow = FakeCoW()
        // A falha pede o recibo em tres operadores (auditoria 8, 14/11/2026).
        let engine = H.engine(cow: cow, sources: [], transport: try H.baseTransport(receiptStatus: "0x0"), providers: testProviders("a", "b", "c"))
        let plan = try await engine.planLimitOrder(Self.request())
        await #expect(throws: SendEngineError.message("A autorização da ordem falhou na rede. A ordem não foi enviada.")) {
            _ = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan)
        }
        #expect(await cow.submitted.isEmpty)
    }

    @Test("Outra ordem aberta vendendo o mesmo token: a nova soma, e a autorizacao cobre exatamente a soma")
    func stackedOrders() async throws {
        let engine = H.engine(cow: FakeCoW(openTotal: 1), sources: [], transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(Self.request())
        #expect(plan.review.lines.contains { $0.label == "Outras ordens" && $0.value.hasPrefix("Já há ordens abertas vendendo") })
    }

    @Test("Editando: a ordem substituida, ja cancelada na cadeia e ainda listada pela CoW, sai da soma das abertas (auditoria de 03/11/2026)")
    func replacedOrderLeavesTheOpenTotal() async throws {
        let account = try EVMTestAccounts.testAccount(on: .base)
        let owner = try EVMAddress(account.address)
        let old = [UInt8](repeating: 0xCD, count: 32) + owner.bytes + [0x70, 0x00, 0x00, 0x00]
        let cow = FakeCoW(openTotal: F.amount)
        await cow.setStatus(Self.status(uid: old, owner: owner))
        let state = FakeTradeChain()
        let engine = H.engine(state: state, cow: cow, sources: [], transport: try H.baseTransport())
        // Sem dizer qual substitui: a antiga conta, e a revisao fala das outras ordens.
        let stacked = try await engine.planLimitOrder(Self.request())
        #expect(stacked.review.lines.contains { $0.label == "Outras ordens" && $0.value.hasPrefix("Já há ordens abertas vendendo") })
        // Dizendo: ela sai da soma, e a autorizacao fica so no valor da nova. Desde o pentest final de 07/12/2026 a nova so e
        // montada com a prova de que a antiga nao executou antes do cancelamento (`PentestFinalLimitTests`): aqui, cancelada
        // na rede (o maximo), com a base e nenhum `Trade` desde ela.
        let base = try Self.request()
        let tx = "0x" + String(repeating: "ee", count: 32)
        await state.setFilled(Hex.encode(old, prefix: true), BigUInt.uint256Max)
        await state.setCoWOutcome(tx, .cancelledFirst)
        let cancel = CoWCancelReference(uid: old, transaction: tx,
                                        base: CoWCancelBase(number: 100, hash: "0x" + String(repeating: "ab", count: 32), filled: 0))
        let request = LimitOrderRequest(walletID: base.walletID, chain: base.chain, account: base.account, sell: base.sell, buy: base.buy,
                                        amountIn: base.amountIn, minimumOut: base.minimumOut, validFor: base.validFor,
                                        replacing: Hex.encode(old, prefix: true), replacingCoWCancel: cancel)
        // Sem o cancelamento e a base, a etapa 2 recusa.
        await #expect(throws: SendEngineError.message(EVMTradeEngine.cowCancelUnproven)) {
            _ = try await engine.planLimitOrder(LimitOrderRequest(walletID: base.walletID, chain: base.chain, account: base.account, sell: base.sell,
                                                                  buy: base.buy, amountIn: base.amountIn, minimumOut: base.minimumOut,
                                                                  validFor: base.validFor, replacing: Hex.encode(old, prefix: true)))
        }
        let plan = try await engine.planLimitOrder(request)
        #expect(plan.review.lines.contains { $0.label == "Outras ordens" && $0.value.hasPrefix("A lista de ordens abertas vem só da CoW") })
        let approve = try #require(plan.transactions.first as? EVMTransaction)
        #expect(approve.data == ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: F.amount))
    }

    @Test("Validade fora da faixa e rede sem CoW: recusa")
    func refusals() async throws {
        let fresh = H.engine(sources: [], transport: try H.baseTransport())
        await #expect(throws: SendEngineError.message("A validade da ordem precisa ficar entre 1 hora e 30 dias.")) {
            _ = try await fresh.planLimitOrder(Self.request(validFor: 31 * 86_400))
        }
        let optimism = H.engine(chain: .optimism, sources: [], transport: try H.baseTransport())
        let request = LimitOrderRequest(
            walletID: UUID(), chain: .optimism, account: try EVMTestAccounts.testAccount(on: .optimism), sell: .native(.optimism),
            buy: TokenRegistry.find(chainID: "optimism", contract: "0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85")!,
            amountIn: 1, minimumOut: 1, validFor: Self.week
        )
        await #expect(throws: SendEngineError.message("Ordens limite ainda não estão disponíveis na Optimism.")) {
            _ = try await optimism.planLimitOrder(request)
        }
    }

    @Test("Cancelamento fora da cadeia: plano EIP-712 das ordens do dono, assinatura conferida antes de ir a CoW")
    func cancellation() async throws {
        let cow = FakeCoW()
        let engine = H.engine(cow: cow, sources: [], transport: try H.baseTransport())
        let account = try EVMTestAccounts.testAccount(on: .base)
        let owner = try EVMAddress(account.address)
        let uid = [UInt8](repeating: 0xAB, count: 32) + owner.bytes + [0x70, 0x00, 0x00, 0x00]
        let plan = try engine.planLimitOrderCancellation(walletID: UUID(), account: account, orderUIDs: [Hex.encode(uid, prefix: true)])
        #expect(plan.review.kind == .cancelOrder)
        #expect(plan.review.lines.contains { $0.label == "Garantia" })
        try await engine.submitLimitOrderCancellation(try EVMTestAccounts.sign(plan), plan: plan)
        let cancelled = await cow.cancelled
        #expect(cancelled.count == 1 && cancelled.first?.uids == [uid] && cancelled.first?.owner == owner)

        // Ordem de outra conta: recusa antes de assinar.
        let foreign = [UInt8](repeating: 0xAB, count: 32) + EVMTestAccounts.binance8.bytes + [0x70, 0x00, 0x00, 0x00]
        #expect(throws: SendEngineError.message("Estas ordens não são desta conta.")) {
            _ = try engine.planLimitOrderCancellation(walletID: UUID(), account: account, orderUIDs: [Hex.encode(foreign, prefix: true)])
        }
    }

    @Test("Ate cancelar: a CoW exige prazo, e a ordem vale o maximo pratico dela, dito na revisao")
    func untilCancelled() async throws {
        // O relogio do plano fixo (`limitClock`): o prazo sai exato, por mais que o teste espere na fila. A fracao de
        // segundo confere que o validTo e o instante do plano mais a validade, arredondado para baixo.
        let now = Date(timeIntervalSince1970: 1_800_000_000.75)
        var engine = H.engine(cow: FakeCoW(), sources: [], transport: try H.baseTransport())
        var services = engine.services
        services.limitClock = { now }
        engine = try #require(EVMTradeEngine(chain: .base, services: services))
        let plan = try await engine.planLimitOrder(Self.request(validFor: nil))
        let order = try #require(plan.transactions.last as? EIP712ValidatedMessage)
        guard case .number(let text)? = order.typedData.message["validTo"], let validTo = TimeInterval(text) else {
            Issue.record("validTo"); return
        }
        #expect(validTo == 1_800_000_000 + CoWProtocol.untilCancelledValidity)
        #expect(CoWProtocol.untilCancelledValidity < 31_536_000)
        #expect(plan.review.lines.contains { $0.label == "Válida até" && $0.value.contains("o prazo mais longo que a CoW aceita") })
    }

    static func status(uid: [UInt8], owner: EVMAddress, executed: BigUInt = 0) -> CoWOrderStatus {
        CoWOrderStatus(
            uid: uid, status: .open, invalidated: false, owner: owner, sellToken: F.usdcToken.contract,
            buyToken: CoWProtocol.buyNativeToken, receiver: owner, sellAmount: F.amount, buyAmount: minimumOut,
            validTo: 0x7000_0000, executedSellAmount: executed, executedBuyAmount: 0
        )
    }

    @Test("Ordens abertas da CoW: o que falta vender, o minimo pelo preco gravado e os dois jeitos de cancelar")
    func openOrders() async throws {
        let cow = FakeCoW()
        let chain = FakeTradeChain()
        let engine = H.engine(state: chain, cow: cow, sources: [], transport: try H.baseTransport())
        let account = try EVMTestAccounts.testAccount(on: .base)
        let owner = try EVMAddress(account.address)
        let uid = [UInt8](repeating: 0xAB, count: 32) + owner.bytes + [0x70, 0x00, 0x00, 0x00]
        await cow.setOpen([Self.status(uid: uid, owner: owner, executed: 25_000_000)])
        let orders = try await engine.openOrders(account: account)
        #expect(orders.count == 1)
        let open = try #require(orders.first)
        #expect(open.id == Hex.encode(uid, prefix: true))
        #expect(open.sell == F.usdc && open.buy == .native(.base))
        #expect(open.remainingSell == 75_000_000)
        #expect(open.minimumBuy == BigUInt(decimal: "30000000000000000")!)
        #expect(open.expiresAt == Date(timeIntervalSince1970: TimeInterval(0x7000_0000)))
        #expect(open.cancellations == [.offchain, .onchain] && open.sources == 1)

        // Pela CoW: o pedido assinado vai pelo `submit` como qualquer plano.
        let offchain = try await engine.planCancel(open, walletID: UUID(), account: account)
        #expect(offchain.review.kind == .cancelOrder)
        let ids = try await engine.submit(try EVMTestAccounts.sign(offchain), plan: offchain)
        #expect(ids == [open.id])
        #expect(await cow.cancelled.first?.uids == [uid])

        // Na cadeia: invalidateOrder(uid) no GPv2Settlement, com o gas da chamada exata.
        let onchain = try await engine.planCancel(open, walletID: UUID(), account: account, via: .onchain)
        #expect(onchain.review.kind == .cancelOrder && onchain.review.lines.contains { $0.label == "Garantia" })
        let transaction = try #require(onchain.transactions.first as? EVMTransaction)
        let expectedCall = try CoWProtocol.invalidateOrderCall(uid: uid)
        #expect(transaction.to == CoWProtocol.settlement && transaction.data == expectedCall)
        #expect(await chain.cancellationReads == [uid])

        // UID de outra conta nao vira plano.
        let foreign = [UInt8](repeating: 0xAB, count: 32) + EVMTestAccounts.binance8.bytes + [0x70, 0x00, 0x00, 0x00]
        let stranger = OpenOrder(
            id: Hex.encode(foreign, prefix: true), chain: .base, sellAssetID: open.sellAssetID, buyAssetID: open.buyAssetID,
            remainingSell: 1, minimumBuy: 1, expiresAt: nil, sources: 1, cancellations: [.onchain]
        )
        await #expect(throws: SendEngineError.self) { _ = try await engine.planCancel(stranger, walletID: UUID(), account: account) }
    }

    @Test("Ordens abertas: a mais recente primeiro; sem data, a oferta de numero maior primeiro")
    func newestFirst() {
        func order(_ id: String, _ chain: Chain, _ created: TimeInterval?) -> OpenOrder {
            OpenOrder(id: id, chain: chain, sellAssetID: "a", buyAssetID: "b", remainingSell: 1, minimumBuy: 1, expiresAt: nil,
                      sources: 1, cancellations: [.onchain], createdAt: created.map { Date(timeIntervalSince1970: $0) })
        }
        let sorted = OpenOrder.newestFirst([
            order("x1", .ethereum, 100), order("12", .stellar, nil), order("x2", .base, 300),
            order("40", .stellar, nil), order("x3", .ethereum, 200),
        ])
        #expect(sorted.map(\.id) == ["x2", "x3", "x1", "40", "12"])
    }

    @Test("A CoW diz que recusou depois da autorizacao: a recusa conta o que entrou na rede e devolve a ordem assinada, so para cancelar na cadeia (auditoria de 03/11/2026)")
    func refusalAfterApproval() async throws {
        let cow = FakeCoW()
        await cow.rejectSubmit("TooManyLimitOrders")
        let engine = H.engine(cow: cow, sources: [], transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(Self.request())
        let message = try #require(plan.transactions.last as? EIP712ValidatedMessage)
        do {
            _ = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan)
            Issue.record("a recusa da CoW devia sair como TradeRefusedForSure")
        } catch let refusal as TradeRefusedForSure {
            #expect(refusal.reason.contains("máximo de ordens limite"))
            #expect(refusal.notes.contains { $0.contains("autorização do token entrou na rede") })
            #expect(refusal.notes.contains { $0.contains("cancele na cadeia") })
            let order = try #require(refusal.signedOrder)
            #expect(order.cancellations == [.onchain])
            let uid = try #require(Hex.decode(order.id))
            #expect(Array(uid.prefix(32)) == message.digest)
            #expect(order.remainingSell == F.amount && order.minimumBuy == Self.minimumOut)
            #expect(order.chain.id == Chain.base.id)
        }
    }

    /// O UID que a CoW calcula para a ordem do plano: digesto, dono e validTo.
    static func uid(of plan: SigningPlan) throws -> [UInt8] {
        let message = try #require(plan.transactions.last as? EIP712ValidatedMessage)
        guard case .number(let text)? = message.typedData.message["validTo"], let validTo = UInt32(text) else { throw CoWClientError.badResponse("validTo") }
        return message.digest + message.account.address.bytes + withUnsafeBytes(of: validTo.bigEndian) { Array($0) }
    }

    @Test("DuplicatedOrder: conta como criada so com a consulta pelo UID devolvendo a ordem; sem ela, incerto com a ordem assinada (auditoria de 03/11/2026)")
    func duplicatedOrderIsCreated() async throws {
        let cow = FakeCoW()
        await cow.rejectSubmit("DuplicatedOrder")
        let engine = H.engine(cow: cow, sources: [], transport: try H.baseTransport())
        let unconfirmed = try await engine.planLimitOrder(Self.request())
        do {
            _ = try await engine.submit(try EVMTestAccounts.sign(unconfirmed), plan: unconfirmed)
            Issue.record("sem a consulta, a ordem nao pode contar como criada")
        } catch let uncertain as TradeSubmissionUncertain {
            #expect(uncertain.signedOrder.cancellations == [.onchain])
        }
        let plan = try await engine.planLimitOrder(Self.request())
        let uid = try Self.uid(of: plan)
        await cow.setStatus(Self.status(uid: uid, owner: try EVMAddress(try EVMTestAccounts.testAccount(on: .base).address)))
        let result = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan)
        #expect(result == [Hex.encode(uid, prefix: true)])
    }

    @Test("Sem resposta certa depois de a ordem sair: incerto com a ordem assinada; o reenvio manda a mesma ordem sem repetir a autorizacao (auditoria de 03/11/2026)")
    func uncertainThenResend() async throws {
        let cow = FakeCoW()
        await cow.failSubmit(HTTPClient.Failure.status(502))
        let transport = try H.baseTransport()
        let engine = H.engine(cow: cow, sources: [], transport: transport)
        let plan = try await engine.planLimitOrder(Self.request())
        let signed = try EVMTestAccounts.sign(plan)
        do {
            _ = try await engine.submit(signed, plan: plan)
            Issue.record("o 502 depois do envio devia sair incerto")
        } catch let uncertain as TradeSubmissionUncertain {
            #expect(uncertain.signedOrder.cancellations == [.onchain])
            #expect(uncertain.notes.contains { $0.contains("autorização do token entrou na rede") })
            #expect(uncertain.notes.contains { $0.contains("cancele na cadeia") })
        }
        let sent = transport.calls.filter { $0.method == "eth_sendRawTransaction" }.count
        // A autorizacao sai uma vez, por todos os provedores de transmissao.
        #expect(sent > 0)
        await cow.failSubmit(nil)
        let result = try await engine.submit(signed, plan: plan)
        #expect(result == [Hex.encode(try Self.uid(of: plan), prefix: true)])
        #expect(transport.calls.filter { $0.method == "eth_sendRawTransaction" }.count == sent, "o reenvio mandou a autorizacao de novo")
        // O appData ja registrado nao vai de novo: a recusa dele no reenvio nao poderia soltar a ordem assinada.
        #expect(await cow.registered.count == 1, "o reenvio registrou o appData de novo")
    }

    @Test("A CoW responde outro UID: incerto com a ordem assinada, e nao recusa, porque ninguem recusou (terceira passada de 03/11/2026)")
    func otherUIDIsUncertain() async throws {
        let cow = FakeCoW()
        await cow.answerUID([UInt8](repeating: 9, count: CoWProtocol.uidLength))
        let engine = H.engine(cow: cow, sources: [], transport: try H.baseTransport())
        let plan = try await engine.planLimitOrder(Self.request())
        do {
            _ = try await engine.submit(try EVMTestAccounts.sign(plan), plan: plan)
            Issue.record("outro UID nao pode contar como criada")
        } catch let uncertain as TradeSubmissionUncertain {
            #expect(uncertain.detail?.contains("outro código") == true)
            #expect(uncertain.signedOrder.cancellations == [.onchain])
            #expect(uncertain.notes.contains { $0.contains("pode estar com a CoW") })
        }
    }

    @Test("Recusa da CoW: o motivo exato vira a mensagem, e nada do texto livre do servidor passa")
    func cowRefusalReasons() {
        let body = Data(#"{"errorType":"TooManyLimitOrders","description":"Too many limit orders"}"#.utf8)
        #expect(CoWClient.errorType(body) == "TooManyLimitOrders")
        #expect(CoWClient.errorType(Data(#"{"errorType":"Insufficient<script>Balance"}"#.utf8)) == "InsufficientscriptBalance")
        #expect(CoWClient.errorType(Data("nao e json".utf8)) == nil)
        #expect(CoWClient.errorType(Data(#"{"description":"sem tipo"}"#.utf8)) == nil)
        #expect(EVMEngineMessages.cowRejection("TooManyLimitOrders").contains("máximo de ordens limite"))
        #expect(EVMEngineMessages.cowRejection("InsufficientBalance").contains("saldo do token"))
        #expect(EVMEngineMessages.cowRejection("DuplicatedOrder").contains("Ordens abertas"))
        // Motivo que o app nao conhece: texto generico, sem nada do servidor (auditoria de 03/11/2026).
        #expect(!EVMEngineMessages.cowRejection("AlgoNovo").contains("AlgoNovo"))
        #expect(EVMEngineMessages.cowRejection("AlgoNovo") == "A CoW recusou a ordem sem um motivo que o app conheça.")
        #expect(EVMEngineMessages.cowClient(.rejected("ZeroAmount"), chain: .base) == EVMEngineMessages.cowRejection("ZeroAmount"))
    }
}
