@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// Tela Autorizacoes e cartao depois da troca que falha (08/12/2026): listar o que esta valendo e retirar com approve(0).
@Suite("Autorizacoes: listar e retirar")
struct TradeAllowanceTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness

    static let usdc = Asset(chainID: Chain.base.id, kind: .token(contract: "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"), symbol: "USDC",
                            name: "USD Coin", decimals: 6, coingeckoID: "usd-coin", isStablecoin: true)

    func engine(_ state: FakeTradeChain) throws -> EVMTradeEngine {
        H.engine(state: state, sources: try H.sources(EVMCallCounter()), transport: try H.baseTransport())
    }

    @Test("Lista cada contrato conhecido com allowance acima de zero; nada sem allowance; nativo e outra rede ficam fora")
    func listing() async throws {
        let account = try EVMTestAccounts.testAccount(on: .base)
        let none = try await engine(FakeTradeChain(allowance: 0)).allowances(account: account, tokens: [Self.usdc, .native(.base)])
        #expect(none.isEmpty)
        let some = try await engine(FakeTradeChain(allowance: 5_000_000)).allowances(account: account, tokens: [Self.usdc, Self.usdc, .native(.base)])
        let spenders = TradeAllowanceSpenders.known(on: .base)
        #expect(some.count == spenders.count)
        #expect(Set(some.map(\.spender)) == Set(spenders.map(\.address)))
        #expect(some.allSatisfy { $0.amount == 5_000_000 && $0.asset == Self.usdc })
        #expect(spenders.contains { $0.address == CoWProtocol.vaultRelayer } && spenders.contains { $0.address == EIP712ValidatedMessage.permit2 })
        #expect(some.first?.amountText.hasPrefix("5") == true)
        let unlimited = TradeAllowance(asset: Self.usdc, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: .uint256Max)
        #expect(unlimited.amountText == "ilimitada")
    }

    @Test("Retirar: approve(spender, 0) ao contrato do token, plano de revogacao; sem allowance, recusa")
    func revoke() async throws {
        let account = try EVMTestAccounts.testAccount(on: .base)
        let allowance = TradeAllowance(asset: Self.usdc, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: 5_000_000)
        let plan = try await engine(FakeTradeChain(allowance: 5_000_000)).planRevoke(allowance, walletID: UUID(), account: account, nonceQueue: nil)
        #expect(plan.review.kind == PlanReview.Kind.revoke)
        let transaction = try #require(plan.transactions.first as? EVMTransaction)
        #expect(plan.transactions.count == 1)
        #expect(transaction.to == (try EVMAddress("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913")))
        #expect(transaction.data == ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: 0))
        #expect(transaction.value == 0)
        await #expect(throws: (any Error).self) {
            _ = try await engine(FakeTradeChain(allowance: 0)).planRevoke(allowance, walletID: UUID(), account: account, nonceQueue: nil)
        }
    }

    @Test("Item 4: reduzir ao que as ordens abertas usam; ordem aberta de 100 e cancelar uma de 50 reduz para 100, nunca para 0")
    func reduceToOpen() async throws {
        let account = try EVMTestAccounts.testAccount(on: .base)
        // Duas ordens na CoW: 100 e 50 autorizados (150). A de 50 foi cancelada: fica a de 100.
        let state = FakeTradeChain(allowance: 150)
        let first = try engine(state)
        let left = try #require(await first.limitAllowanceLeft(account: account, sell: Self.usdc, venue: .cow, openTotal: 100))
        #expect(left.amount == 150 && left.keep == 100 && left.spender == CoWProtocol.vaultRelayer)
        let plan = try await engine(state).planRevoke(left, walletID: UUID(), account: account, nonceQueue: nil)
        let transaction = try #require(plan.transactions.first as? EVMTransaction)
        #expect(plan.transactions.count == 1 && transaction.data == ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: 100))
        #expect(plan.review.lines.contains { $0.label == "Fica autorizado" })
        // Sem ordem aberta, a retirada a zero; ja no que as ordens usam, nada; a 1inch tem o router dela.
        let empty = try engine(state)
        let exact = try engine(FakeTradeChain(allowance: 100))
        #expect(await empty.limitAllowanceLeft(account: account, sell: Self.usdc, venue: .cow, openTotal: 0)?.keep == 0)
        #expect(await exact.limitAllowanceLeft(account: account, sell: Self.usdc, venue: .cow, openTotal: 100) == nil)
        #expect(await empty.limitAllowanceLeft(account: account, sell: Self.usdc, venue: .oneInch, openTotal: 0)?.spender == OneInchProtocol.router)
        // Nunca abaixo do que esta aberto, nem pelo planejador direto.
        var below = left
        below.keep = 160
        await #expect(throws: (any Error).self) { _ = try await engine(state).planRevoke(below, walletID: UUID(), account: account, nonceQueue: nil) }
    }

    @Test("USDT reduzindo com ordem aberta: duas transacoes (zerar e aprovar o que fica), nonces seguidos, o risco dito; a conferencia da tela exige isso")
    func usdtTwoTransactions() throws {
        let derived = try EVMTestAccounts.testAccount(on: .ethereum)
        let account = try EVMAccount(path: EVMTestAccounts.path, publicKey: derived.publicKey)
        let contract = try EVMAddress("0xdac17f958d2ee523a2206206994597c13d831ec7")
        let token = EVMToken(chain: .ethereum, contract: contract, symbol: "USDT", decimals: 6)
        let state = EVMNetworkState(chain: .ethereum, pendingNonces: [5, 5], baseFeePerGas: 1_000_000_000,
                                    priorityFees: EVMPriorityFees(slow: 1, normal: 1, fast: 1), gasEstimate: 60_000,
                                    nativeBalance: BigUInt.power(of: 10, 18), destinationHasCode: true)
        let plan = try EVMPlanner.planRevoke(walletID: UUID(), account: account, token: token, spender: CoWProtocol.vaultRelayer, state: state,
                                             tokenState: EVMTokenState(contractHasCode: true, balance: 0, allowance: 150), keep: 100)
        let transactions = plan.transactions.compactMap { $0 as? EVMTransaction }
        #expect(transactions.map(\.data) == [ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: 0), ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: 100)])
        #expect(transactions.map(\.nonce) == [5, 6] && plan.review.transactionCount == 2)
        #expect(plan.review.lines.contains { $0.value == "Entre as duas transações as ordens abertas ficam sem autorização por instantes" })
        let usdt = try #require(TokenRegistry.find(chainID: "ethereum", contract: contract.checksummed))
        #expect(TradeAllowance(asset: usdt, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: 150, keep: 100).matches(plan))
        #expect(!TradeAllowance(asset: usdt, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: 150, keep: 90).matches(plan))
        // Retirada a zero do USDT: uma transacao so, como sempre.
        let zero = try EVMPlanner.planRevoke(walletID: UUID(), account: account, token: token, spender: CoWProtocol.vaultRelayer, state: state,
                                             tokenState: EVMTokenState(contractHasCode: true, balance: 0, allowance: 150))
        #expect(zero.transactions.count == 1)
    }

    @Test("B2: reduzir (manter um valor) so a autorizacao de livro de ordem limite; outro spender, o motor recusa")
    func reduceOnlyBookSpenders() async throws {
        let account = try EVMTestAccounts.testAccount(on: .base)
        let other = try EVMAddress("0x6131b5fae19ea4f9d964eac0408e4408b66337b5")
        let allowance = TradeAllowance(asset: Self.usdc, spender: other, spenderName: "KyberSwap", amount: 150, keep: 100)
        await #expect(throws: (any Error).self) {
            _ = try await engine(FakeTradeChain(allowance: 150)).planRevoke(allowance, walletID: UUID(), account: account, nonceQueue: nil)
        }
    }

    @Test("C3: as ordens abertas sem autorizacao (USDT, o approve(0) entrou e o approve(valor) nao): approve EXATO de volta, uma transacao, so de baixo para cima e so para os livros")
    func restoreAfterHalfReduction() async throws {
        let derived = try EVMTestAccounts.testAccount(on: .ethereum)
        let account = try EVMAccount(path: EVMTestAccounts.path, publicKey: derived.publicKey)
        let contract = try EVMAddress("0xdac17f958d2ee523a2206206994597c13d831ec7")
        let token = EVMToken(chain: .ethereum, contract: contract, symbol: "USDT", decimals: 6)
        let state = EVMNetworkState(chain: .ethereum, pendingNonces: [7, 7], baseFeePerGas: 1_000_000_000,
                                    priorityFees: EVMPriorityFees(slow: 1, normal: 1, fast: 1), gasEstimate: 60_000,
                                    nativeBalance: BigUInt.power(of: 10, 18), destinationHasCode: true)
        func plan(from current: BigUInt, keep: BigUInt = 100) throws -> SigningPlan {
            try EVMPlanner.planRevoke(walletID: UUID(), account: account, token: token, spender: CoWProtocol.vaultRelayer, state: state,
                                      tokenState: EVMTokenState(contractHasCode: true, balance: 0, allowance: current), keep: keep, restore: true)
        }
        let restored = try plan(from: 0)
        let transactions = restored.transactions.compactMap { $0 as? EVMTransaction }
        #expect(transactions.map(\.data) == [ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: 100)] && transactions.map(\.nonce) == [7])
        #expect(restored.review.kind == .revoke && restored.review.title.contains("USDT"))
        let usdt = try #require(TokenRegistry.find(chainID: "ethereum", contract: contract.checksummed))
        let item = TradeAllowance(asset: usdt, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: 0, keep: 100, restore: true)
        #expect(item.matches(restored))
        // A conferencia da tela: outro valor, a reducao em duas transacoes, ou outro spender nao passam.
        #expect(!TradeAllowance(asset: usdt, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: 0, keep: 101, restore: true).matches(restored))
        #expect(!TradeAllowance(asset: usdt, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: 0, keep: 100).matches(restored))
        #expect(!TradeAllowance(asset: usdt, spender: EIP712ValidatedMessage.permit2, spenderName: "Permit2", amount: 0, keep: 100, restore: true).matches(restored))
        // Ja no valor (ou acima), nada; o USDT com sobra que nao e zero nao vai direto ao valor; zero nao e volta.
        #expect(throws: (any Error).self) { _ = try plan(from: 100) }
        #expect(throws: (any Error).self) { _ = try plan(from: 150) }
        #expect(throws: (any Error).self) { _ = try plan(from: 50) }
        #expect(throws: (any Error).self) { _ = try plan(from: 0, keep: 0) }
        // Pelo motor: so os livros, e o USDC (sem zerar antes) volta de 40 para 100 numa transacao.
        let base = try EVMTestAccounts.testAccount(on: .base)
        var back = TradeAllowance(asset: Self.usdc, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: 40, keep: 100, restore: true)
        // Baixo 7 do fecho de 08/12/2026: o teto no motor. Sem o `keep` da reducao, ou com a volta acima dele, o plano nao sai.
        let noCeiling = back
        await #expect(throws: (any Error).self) { _ = try await engine(FakeTradeChain(allowance: 40)).planRevoke(noCeiling, walletID: UUID(), account: base, nonceQueue: nil) }
        back.restoreCeiling = 99
        let lowCeiling = back
        await #expect(throws: (any Error).self) { _ = try await engine(FakeTradeChain(allowance: 40)).planRevoke(lowCeiling, walletID: UUID(), account: base, nonceQueue: nil) }
        back.restoreCeiling = 100
        let engineed = try await engine(FakeTradeChain(allowance: 40)).planRevoke(back, walletID: UUID(), account: base, nonceQueue: nil)
        #expect((engineed.transactions.first as? EVMTransaction)?.data == ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: 100) && engineed.transactions.count == 1)
        #expect(back.matches(engineed))
        var kyberBack = TradeAllowance(asset: Self.usdc, spender: try EVMAddress("0x6131b5fae19ea4f9d964eac0408e4408b66337b5"), spenderName: "KyberSwap",
                                   amount: 0, keep: 100, restore: true)
        kyberBack.restoreCeiling = 100
        let kyber = kyberBack
        await #expect(throws: (any Error).self) { _ = try await engine(FakeTradeChain(allowance: 0)).planRevoke(kyber, walletID: UUID(), account: base, nonceQueue: nil) }
        // Sem ordem aberta, nada a voltar.
        let idle = try engine(FakeTradeChain(allowance: 0))
        #expect(await idle.limitAllowanceShort(account: base, sell: Self.usdc, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", openTotal: 0, ceiling: 100) == nil)
        // A volta pedida acima do `keep` da reducao: o motor nao devolve nada.
        #expect(await idle.limitAllowanceShort(account: base, sell: Self.usdc, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", openTotal: 101, ceiling: 100) == nil)
    }

    // MARK: Envio da retirada (pentest de 12/12/2026: a reducao do USDT em duas transacoes era recusada no envio)

    static let usdtContract = try! EVMAddress("0xdac17f958d2ee523a2206206994597c13d831ec7")
    static let batchRefused = SendEngineError.message("As transações assinadas não conferem com o plano revisado. Nada foi transmitido.")

    static func ethereumAccount() throws -> EVMAccount {
        try EVMAccount(path: EVMTestAccounts.path, publicKey: EVMTestAccounts.testAccount(on: .ethereum).publicKey)
    }

    /// O motor da Ethereum sobre a rede gravada, com o transporte a mao para ver o que foi transmitido.
    static func ethereumEngine() throws -> (EVMTradeEngine, EVMFixtureTransport) {
        let transport = try EVMEthereumFixtures.transport()
        return (H.engine(chain: .ethereum, sources: [], transport: transport), transport)
    }

    /// A reducao do USDT pelo planejador: 150 autorizados, ficam 100, nonces 5 e 6.
    static func usdtReductionPlan(keep: BigUInt? = 100) throws -> SigningPlan {
        let state = EVMNetworkState(chain: .ethereum, pendingNonces: [5, 5], baseFeePerGas: 1_000_000_000,
                                    priorityFees: EVMPriorityFees(slow: 1, normal: 1, fast: 1), gasEstimate: 60_000,
                                    nativeBalance: BigUInt.power(of: 10, 18), destinationHasCode: true)
        let token = EVMToken(chain: .ethereum, contract: usdtContract, symbol: "USDT", decimals: 6)
        let tokenState = EVMTokenState(contractHasCode: true, balance: 0, allowance: 150)
        if let keep {
            return try EVMPlanner.planRevoke(walletID: UUID(), account: try ethereumAccount(), token: token, spender: CoWProtocol.vaultRelayer,
                                             state: state, tokenState: tokenState, keep: keep)
        }
        return try EVMPlanner.planRevoke(walletID: UUID(), account: try ethereumAccount(), token: token, spender: CoWProtocol.vaultRelayer,
                                         state: state, tokenState: tokenState)
    }

    /// Um plano `.revoke` de duas transacoes montado a mao, para as formas que o planejador nunca monta.
    static func handRevoke(_ pairs: [(to: EVMAddress, nonce: UInt64, value: BigUInt, data: [UInt8])]) throws -> SigningPlan {
        let account = try ethereumAccount()
        let transactions = try pairs.map {
            try EVMTransaction(chain: .ethereum, account: account, nonce: $0.nonce,
                               fee: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 2_000_000_000), gasLimit: 60_000,
                               to: $0.to, value: $0.value, data: $0.data)
        }
        return SigningPlan(walletID: UUID(), chain: .ethereum, review: PlanReview(kind: .revoke, title: "Retirar", lines: []),
                           transactions: transactions)
    }

    /// Os bytes transmitidos, sem repetir (cada transacao vai a mais de um provedor), na ordem em que sairam.
    static func broadcastOnce(_ transport: EVMFixtureTransport) -> [String] {
        var seen = [String]()
        for raw in transport.calls("eth_sendRawTransaction").compactMap({ $0.params.first as? String }) where !seen.contains(raw) {
            seen.append(raw)
        }
        return seen
    }

    @Test("Envio da reducao do USDT: as duas transacoes (zerar e aprovar o que fica) passam pelo motor e saem em ordem de nonce, com os dois ids")
    func submitUSDTReduction() async throws {
        let plan = try Self.usdtReductionPlan()
        let transactions = plan.transactions.compactMap { $0 as? EVMTransaction }
        #expect(plan.review.kind == .revoke && transactions.map(\.nonce) == [5, 6])
        #expect(transactions.map(\.data) == [ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: 0),
                                             ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: 100)])
        let signed = try EVMTestAccounts.sign(plan)
        let (engine, transport) = try Self.ethereumEngine()
        let ids = try await engine.submit(signed, plan: plan)
        #expect(ids.count == 2)
        #expect(ids == signed.map { Hex.encode(Hash.keccak256($0.raw), prefix: true) })
        // Primeiro o approve(0) (nonce 5), depois o approve(100) (nonce 6), cada um a mais de um provedor.
        #expect(Self.broadcastOnce(transport) == [signed[0].encoded, signed[1].encoded])
        let sent = transport.calls("eth_sendRawTransaction").compactMap { $0.params.first as? String }
        let lastOfFirst = try #require(sent.lastIndex(of: signed[0].encoded))
        let firstOfSecond = try #require(sent.firstIndex(of: signed[1].encoded))
        #expect(lastOfFirst < firstOfSecond)
    }

    @Test("Envio da retirada simples (approve(spender, 0), uma transacao) continua saindo como antes: USDC na Base pelo motor e USDT a zero")
    func submitSingleRevoke() async throws {
        // USDC na Base, plano feito pelo motor.
        let account = try EVMTestAccounts.testAccount(on: .base)
        let allowance = TradeAllowance(asset: Self.usdc, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: 5_000_000)
        let transport = try H.baseTransport()
        let engine = H.engine(state: FakeTradeChain(allowance: 5_000_000), sources: try H.sources(EVMCallCounter()), transport: transport)
        let plan = try await engine.planRevoke(allowance, walletID: UUID(), account: account, nonceQueue: nil)
        #expect(plan.transactions.count == 1)
        let signed = try EVMTestAccounts.sign(plan)
        let ids = try await engine.submit(signed, plan: plan)
        #expect(ids == [Hex.encode(Hash.keccak256(signed[0].raw), prefix: true)])
        #expect(Self.broadcastOnce(transport) == [signed[0].encoded])
        // USDT a zero na Ethereum: uma transacao so, approve(spender, 0).
        let zero = try Self.usdtReductionPlan(keep: nil)
        let zeroTransaction = try #require(zero.transactions.first as? EVMTransaction)
        #expect(zero.transactions.count == 1 && zeroTransaction.data == ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: 0))
        let zeroSigned = try EVMTestAccounts.sign(zero)
        let (ethereum, ethereumTransport) = try Self.ethereumEngine()
        #expect(try await ethereum.submit(zeroSigned, plan: zero) == [Hex.encode(Hash.keccak256(zeroSigned[0].raw), prefix: true)])
        #expect(Self.broadcastOnce(ethereumTransport) == [zeroSigned[0].encoded])
    }

    @Test("Envio de retirada com duas transacoes fora da forma (nao zera, spenders, nonces, contratos, valor, tres): recusa e nada sai")
    func submitMalformedRevoke() async throws {
        let usdt = Self.usdtContract
        let relayer = CoWProtocol.vaultRelayer
        let other = EIP712ValidatedMessage.permit2
        // A conversao do motor: batchMismatch vira a mensagem de tela de lote que nao confere.
        #expect(EVMEngineMessages.userFacing(EVMEngineFailure.batchMismatch, .submit, chain: .ethereum) == Self.batchRefused)
        let cases: [(String, SigningPlan)] = [
            ("controle: a forma certa feita a mao", try Self.handRevoke([
                (usdt, 5, 0, ERC20.approve(spender: relayer, amount: 0)), (usdt, 6, 0, ERC20.approve(spender: relayer, amount: 100))])),
            ("a primeira nao zera", try Self.handRevoke([
                (usdt, 5, 0, ERC20.approve(spender: relayer, amount: 1)), (usdt, 6, 0, ERC20.approve(spender: relayer, amount: 100))])),
            ("spenders diferentes (zera um, aprova outro)", try Self.handRevoke([
                (usdt, 5, 0, ERC20.approve(spender: relayer, amount: 0)), (usdt, 6, 0, ERC20.approve(spender: other, amount: 100))])),
            ("nonces nao seguidos (5 e 7)", try Self.handRevoke([
                (usdt, 5, 0, ERC20.approve(spender: relayer, amount: 0)), (usdt, 7, 0, ERC20.approve(spender: relayer, amount: 100))])),
            ("nonces invertidos (o approve(valor) antes do zero)", try Self.handRevoke([
                (usdt, 6, 0, ERC20.approve(spender: relayer, amount: 0)), (usdt, 5, 0, ERC20.approve(spender: relayer, amount: 100))])),
            ("contratos diferentes", try Self.handRevoke([
                (usdt, 5, 0, ERC20.approve(spender: relayer, amount: 0)), (EVMEthereumFixtures.usdc, 6, 0, ERC20.approve(spender: relayer, amount: 100))])),
            ("com valor nativo", try Self.handRevoke([
                (usdt, 5, 0, ERC20.approve(spender: relayer, amount: 0)), (usdt, 6, 1, ERC20.approve(spender: relayer, amount: 100))])),
            ("tres transacoes", try Self.handRevoke([
                (usdt, 5, 0, ERC20.approve(spender: relayer, amount: 0)), (usdt, 6, 0, ERC20.approve(spender: relayer, amount: 100)),
                (usdt, 7, 0, ERC20.approve(spender: relayer, amount: 100))])),
        ]
        for (index, (name, plan)) in cases.enumerated() {
            let signed = try EVMTestAccounts.sign(plan)
            let (engine, transport) = try Self.ethereumEngine()
            if index == 0 {
                // A mesma montagem a mao, na forma certa, passa: a recusa dos outros e pela forma, nao pela montagem.
                let ids = try await engine.submit(signed, plan: plan)
                #expect(ids.count == 2, "\(name)")
                #expect(Self.broadcastOnce(transport) == signed.map(\.encoded), "\(name)")
                continue
            }
            await #expect(throws: Self.batchRefused, "\(name)") { _ = try await engine.submit(signed, plan: plan) }
            #expect(transport.calls("eth_sendRawTransaction").isEmpty, "\(name)")
        }
    }
}
