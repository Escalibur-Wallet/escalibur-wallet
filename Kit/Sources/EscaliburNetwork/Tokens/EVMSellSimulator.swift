import EscaliburChains
import EscaliburCore
import Foundation

/// A simulacao de compra e venda de um token EVM fora da lista (`EVMSellSimulation`), em
/// duas fontes com `eth_simulateV1` (`Endpoints.tradeSimulation`), no bloco que a leitura do
/// contrato fixou.
///
/// Os pedidos, todos a dois provedores da lista de simulacao da rede, nenhum com endereco
/// da carteira: o cabecalho do bloco fixado (e, na Ethereum e na BNB, o de outro bloco recente,
/// pelo minerador), a sonda por `eth_call` no bloco fixado (a rede real), `eth_feeHistory`
/// (a gorjeta), `getPair`, `getReserves` e `token0`, e as rodadas de `eth_simulateV1`: a
/// compra; a compra e a venda pelo router (e, se ela reverter, uma pequena mais tarde); e,
/// em paralelo, a venda direta e a venda pelo encaminhador, duas rodadas cada. Toda rodada
/// confere a sonda do cabecalho; as rodadas das outras rotas conferem tambem que a compra deu
/// igual a da primeira.
///
/// Qualquer falha vira `unavailable` com o motivo, nunca silencio. So o cancelamento sobe.
actor EVMSellSimulator {
    /// O veredito que ja vale se o prazo global acabar no meio da simulacao (`TokenInspector`):
    /// `.sellReverted` logo depois de a venda inteira reverter nas duas fontes, enquanto a venda
    /// pequena e tardia ainda roda. Nil: nada decidido ainda.
    final class Provisional: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: EVMSellOutcome?

        var value: EVMSellOutcome? { lock.withLock { stored } }
        func set(_ outcome: EVMSellOutcome) { lock.withLock { stored = outcome } }
    }

    /// Os erros que os provedores deram numa rodada, um por provedor que falhou.
    final class RoundErrors: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Error] = []

        var all: [Error] { lock.withLock { stored } }
        func add(_ error: Error) { lock.withLock { stored.append(error) } }
    }

    /// Os provedores que falharam pela rede numa rodada (`retriable`), para a nova tentativa. `take` esvazia.
    final class RoundFailures: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [ProviderPool.Provider] = []

        func add(_ provider: ProviderPool.Provider) { lock.withLock { stored.append(provider) } }
        func take() -> [ProviderPool.Provider] { lock.withLock { defer { stored = [] }; return stored } }
    }

    typealias Provider = ProviderPool.Provider

    let transport: ReaderTransport
    let evm: EVMReader
    let providers: [String: [Provider]]
    private var pools: [String: ProviderPool] = [:]

    /// As pausas antes de perguntar de novo, numa rodada de `eth_simulateV1`, a quem falhou pela rede (429, timeout): as
    /// mesmas do `TradeStateReader.collect`. Os testes encurtam.
    let retryPauses: [Duration]
    static let defaultRetryPauses: [Duration] = [.milliseconds(500), .milliseconds(1_500), .milliseconds(3_000)]

    /// Falha de rede que vale perguntar de novo depois de uma pausa: o limite (429), o timeout, a queda. A resposta grande
    /// demais e o host recusado nao: o primeiro e o token, o segundo nunca muda.
    static func retriable(_ error: Error) -> Bool {
        guard let failure = error as? HTTPClient.Failure else { return false }
        return failure != .tooLarge && failure != .hostNotAllowed
    }

    init(transport: ReaderTransport = HTTPClient.shared, evm: EVMReader = .shared, providers: [String: [Provider]] = Endpoints.tradeSimulation,
         retryPauses: [Duration] = EVMSellSimulator.defaultRetryPauses) {
        self.transport = transport
        self.evm = evm
        self.providers = providers
        self.retryPauses = retryPauses
    }

    private func pool(_ chain: Chain) -> ProviderPool? {
        let list = providers[chain.id] ?? []
        guard list.count >= 2 else { return nil }
        if let existing = pools[chain.id] { return existing }
        let created = ProviderPool(list, draws: transport.drawsProviders)
        pools[chain.id] = created
        return created
    }

    /// A simulacao no bloco `pin` (o da leitura do contrato). `provisional` recebe o veredito que
    /// ja vale antes do fim (para o prazo global).
    func simulate(chain: Chain, token: EVMAddress, pin: UInt64, provisional: Provisional? = nil) async throws -> EVMSellOutcome {
        guard let router = EVMSellSimulation.router(on: chain) else { return .unavailable(.noRouterOnNetwork) }
        guard let pool = pool(chain) else { return .unavailable(.providerUnsupported) }
        do {
            return try await run(chain, router: router, token: token, pool: pool, pin: pin, draw: Self.draw(), provisional: provisional)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return .unavailable(Self.reason(error))
        }
    }

    static func reason(_ error: Error) -> EVMSellUnavailable {
        switch error {
        case ReaderError.providersDisagree: return .providersDisagree
        case HTTPClient.Failure.timeout: return .timedOut
        case ReaderError.providerError(let code) where unsupportedCodes.contains(code):
            return .providerUnsupported
        case EVMSellSimulation.OverrideError.outOfRange: return .readFailed
        default: return .readFailed
        }
    }

    /// Metodo que nao existe (-32601), parametro recusado (-32602), saldo ou taxa recusados
    /// (-38014, -38011) ou tempo do bloco fora de ordem (-38021): o provedor nao simula como
    /// precisa.
    static let unsupportedCodes: Set<String> = ["-32601", "-32602", "-38014", "-38011", "-38021"]

    /// Uma rodada depois da compra (que ja passou nas mesmas fontes, de acordo) que falhou de um
    /// jeito que so o token provoca, e nao a rede. Toda chamada leva `gas` (as que imitam a
    /// transacao real, o teto de uma transacao, 2^24): o token que queima todo o gas fica sem gas,
    /// status 0, e a venda sai `.reverted`. Os dois codigos abaixo ficam para o provedor que ainda
    /// responda com eles a queima:
    /// - -38015 ("block gas limit reached"): a soma do gas usado no bloco com o da chamada
    ///   seguinte passa o limite do bloco (mainnet.base.org, Optimism, publicnode na Base e na
    ///   Optimism, bsc-dataseed; medido em 02/12/2026, quando as chamadas da venda iam sem `gas`).
    ///   Com o limite de bloco de 40 milhoes ou mais e o gas sorteado ate 3 milhoes, nenhum bloco da
    ///   simulacao chega la (`EVMSellSimulation.Draw.gasRange`);
    /// - -38013 ("intrinsic gas too low"): a queima esgota o teto de gas do provedor (publicnode
    ///   na Ethereum e na Unichain, 50 milhoes por pedido) e a chamada seguinte recebe menos que o
    ///   gas intrinseco. Nenhuma chamada da simulacao pede menos de 1,2 milhao, e o gas intrinseco
    ///   delas e uns 26 mil: so a queima chega aqui;
    /// - a chamada que reverte no lugar da resposta;
    /// - a resposta grande demais (o token pode encher a resposta de logs: cerca de 400 bytes
    ///   de JSON por LOG0 de 375 gas, alem do teto de 4 MiB do cliente; a rodada normal, com
    ///   200 blocos de salto, tem menos de 500 KB).
    /// Os outros codigos (-32000 do no em timeout, "header not found", "missing trie node";
    /// -32603; -38026, limite do cliente) a rede tambem da a um token legitimo: seguem `reason`,
    /// "venda nao testada". O drpc devolve HTTP 500 ("Temporary internal error") para a mesma
    /// queima: `.status(500)` sozinho tambem segue `reason`; quem decide e o outro provedor
    /// (`saleBreaking`).
    static func breaksSale(_ error: Error) -> Bool {
        switch error {
        case ReaderError.executionReverted: return true
        case ReaderError.providerError(let code): return saleBreakingCodes.contains(code)
        case HTTPClient.Failure.tooLarge: return true
        default: return false
        }
    }

    static let saleBreakingCodes: Set<String> = ["-38015", "-38013"]

    /// O erro de algum provedor que quebra a venda (`breaksSale`), entre os de uma rodada depois
    /// da compra. Um basta, mesmo com o outro provedor em 500, em tempo esgotado ou respondendo:
    /// na queima de gas o drpc da 500 e o publicnode -38015, e o BNB da publicnode, com teto de
    /// gas por chamada, responde com a venda revertida.
    static func saleBreaking(_ errors: [Error]) -> Error? {
        errors.first { breaksSale($0) }
    }

    /// O sorteio da leitura, com o gerador do sistema: enderecos de 20 bytes uniformes,
    /// sorteados de novo so se cairem num reservado. Nao e segredo: so nao pode repetir de uma
    /// leitura para a outra, para o contrato nao reconhecer a simulacao.
    static func draw() -> EVMSellSimulation.Draw {
        var generator = SystemRandomNumberGenerator()
        func bytes(_ count: Int) -> [UInt8] { (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) } }
        func address() -> EVMAddress {
            while true {
                let candidate = EVMAddress(bytes: bytes(20))!
                if !EVMSellSimulation.Draw.isReserved(candidate) { return candidate }
            }
        }
        typealias D = EVMSellSimulation.Draw
        return D(
            sender: address(), probe: address(), forwarder: address(), forwarderTail: bytes(Int.random(in: 1...31, using: &generator)),
            divisor: UInt64.random(in: D.divisors, using: &generator), gas: UInt64.random(in: D.gasRange, using: &generator),
            balanceExtraPerMille: UInt64.random(in: D.extraRange, using: &generator), gap: UInt64.random(in: D.gaps, using: &generator),
            soldPerMillion: UInt64.random(in: D.soldRange, using: &generator), seed: bytes(32),
            tipPosition: UInt64.random(in: 0...1_000_000, using: &generator), tipNoise: UInt64.random(in: D.tipNoiseRange, using: &generator),
            minerOffset: UInt64.random(in: D.minerOffsets, using: &generator)
        )
    }

    private func run(
        _ chain: Chain, router: EVMSellSimulation.Router, token: EVMAddress, pool: ProviderPool, pin: UInt64, draw: EVMSellSimulation.Draw,
        provisional: Provisional?
    ) async throws -> EVMSellOutcome {
        typealias S = EVMSellSimulation
        let pauses = retryPauses
        let transport = self.transport
        let evm = self.evm
        let block = BigUInt(pin).hexString
        @Sendable func rpc(_ provider: Provider, _ method: String, _ params: [StrictJSON]) async throws -> StrictJSON {
            try await evm.verify(provider, chain: chain)
            return try await EVMReader.call(transport, provider.baseURL, method, params)
        }
        @Sendable func agreed<T: Sendable & Equatable>(_ field: String, _ operation: @escaping @Sendable (Provider) async throws -> T) async throws -> T {
            try await Quorum.agree(await pool.available(), pool: pool, field: field, operation)
        }

        // O cabecalho do bloco fixado e o que a rede real devolve a sonda nele.
        let header = try await agreed("eth_getBlockByNumber") { provider in
            try Self.parseHeader(try await rpc(provider, "eth_getBlockByNumber", [.string(block), .bool(false)]), number: pin)
        }
        let realCaller = draw.sender
        let realCall: StrictJSON = .object([
            "from": .string(realCaller.checksummed), "to": .string(draw.probe.checksummed), "data": .string("0x"),
            "gas": .string(BigUInt(100_000).hexString), "gasPrice": .string((header.baseFee * BigUInt(2) + BigUInt(1)).hexString),
        ])
        let realOverrides: StrictJSON = .object([
            draw.probe.checksummed: .object(["code": .string(Hex.encode(S.probeCode, prefix: true))]),
            realCaller.checksummed: .object(["balance": .string(S.ether.hexString)]),
        ])
        let real = try await agreed("sonda") { provider -> S.RealEnvironment in
            let data = try await rpc(provider, "eth_call", [realCall, .string(block), realOverrides]).hexData("sonda")
            guard let environment = S.RealEnvironment.from(data) else { throw ReaderError.malformed(field: "sonda") }
            return environment
        }
        // A gorjeta: o p25 e o p75 dos 10 blocos ate o fixado, a mediana de cada um.
        let percentiles = try await agreed("eth_feeHistory") { provider -> [BigUInt] in
            let result = try await rpc(provider, "eth_feeHistory", [.string("0xa"), .string(block), .array([.int(25), .int(75)])])
            let rewards = try result.field("reward", "eth_feeHistory").array("reward").map { row in try row.array("reward").map { try $0.quantity("reward") } }
            guard !rewards.isEmpty, rewards.allSatisfy({ $0.count == 2 }) else { throw ReaderError.malformed(field: "eth_feeHistory.reward") }
            return [EVMReader.median(rewards.map { $0[0] }), EVMReader.median(rewards.map { $0[1] })]
        }
        var recentMiner: EVMAddress?
        if router.profile.feeRecipient == .otherRecentBlock, pin > draw.minerOffset {
            let number = pin - draw.minerOffset
            recentMiner = try await agreed("minerador") { provider in
                try Self.parseHeader(try await rpc(provider, "eth_getBlockByNumber", [.string(BigUInt(number).hexString), .bool(false)]), number: number).miner
            }
        }

        // O par.
        @Sendable func word(_ to: EVMAddress, _ data: [UInt8], _ field: String) async throws -> [UInt8] {
            let request: StrictJSON = .object(["to": .string(to.checksummed), "data": .string(Hex.encode(data, prefix: true))])
            return try await agreed(field) { provider in try await rpc(provider, "eth_call", [request, .string(block)]).hexData(field) }
        }
        let pairWord = try await word(router.factory, S.pairCall(router, token: token), "getPair")
        guard pairWord.count >= 32, let pairAddress = EVMProxySlots.address(inWord: Array(pairWord.prefix(32))) else { return .unavailable(.noKnownPool) }
        async let reserves = word(pairAddress, S.reservesCall, "getReserves")
        async let first = word(pairAddress, S.token0Call, "token0")
        let token0 = try await first
        guard token0.count >= 32, let pair = S.pair(pairAddress, reserves: try await reserves, token0: Array(token0.prefix(32)), router: router)
        else { return .unavailable(.noKnownPool) }
        guard pair.wrappedReserve >= router.profile.minimumReserve else { return .unavailable(.lowLiquidity) }
        let value = S.buyValue(pair, draw: draw)
        guard !value.isZero else { return .unavailable(.amountTooSmall) }

        let otherMiner = recentMiner
        let tip = S.tip(p25: percentiles[0], p75: percentiles[1], draw: draw)
        let maxFee = S.maxFee(header, tip: tip)
        let balance = S.balance(value: value, maxFee: maxFee, header: header, draw: draw)
        @Sendable func overrides(_ offset: UInt64) throws -> S.BlockOverrides {
            try S.overrides(header, router: router, draw: draw, offset: offset, otherMiner: otherMiner)
        }
        @Sendable func overridesJSON(_ o: S.BlockOverrides) -> StrictJSON {
            var fields: [String: StrictJSON] = [
                "number": .string(BigUInt(o.number).hexString), "time": .string(BigUInt(o.time).hexString),
                "baseFeePerGas": .string(o.baseFee.hexString), "feeRecipient": .string(o.feeRecipient.checksummed),
                "gasLimit": .string(o.gasLimit.hexString), "prevRandao": .string(Hex.encode(o.prevRandao, prefix: true)),
            ]
            if let root = o.beaconRoot { fields["beaconRoot"] = .string(Hex.encode(root, prefix: true)) }
            return .object(fields)
        }
        @Sendable func stateBlock(_ calls: [S.Call], _ o: S.BlockOverrides, first: Bool) -> StrictJSON {
            var object: [String: StrictJSON] = [
                "blockOverrides": overridesJSON(o),
                "calls": .array(calls.map { call in
                    let fields: [String: StrictJSON] = [
                        "from": .string(draw.sender.checksummed), "to": .string(call.to.checksummed), "value": .string(call.value.hexString),
                        "data": .string(Hex.encode(call.data, prefix: true)), "maxFeePerGas": .string(maxFee.hexString),
                        "maxPriorityFeePerGas": .string(tip.hexString),
                        // Toda chamada leva `gas`: as do caminho de venda, o teto de uma transacao (2^24).
                        "gas": .string(BigUInt(call.gas(draw)).hexString),
                    ]
                    return .object(fields)
                }),
            ]
            if first {
                object["stateOverrides"] = .object([
                    draw.sender.checksummed: .object(["balance": .string(balance.hexString)]),
                    draw.probe.checksummed: .object(["code": .string(Hex.encode(S.probeCode, prefix: true))]),
                    draw.forwarder.checksummed: .object(["code": .string(Hex.encode(S.forwarderCode(token: token, tail: draw.forwarderTail), prefix: true))]),
                ])
            }
            return .object(object)
        }
        /// Os blocos vazios do salto, explicitos, entre o da compra e o `sellOffset`.
        @Sendable func gapBlocks(until sellOffset: UInt64) throws -> [StrictJSON] {
            guard sellOffset > 2 else { return [] }
            return try (2..<sellOffset).map { .object(["blockOverrides": overridesJSON(try overrides($0)), "calls": .array([])]) }
        }
        /// Uma rodada: os blocos mandados, os retornos dos que interessam (por numero), iguais
        /// nas duas fontes. `afterBuy`: a compra ja passou nas fontes, e o erro de qualquer
        /// provedor que so o token provoca (`saleBreaking`) decide, mesmo com outro respondendo.
        ///
        /// Quem pergunta (08/12/2026, como o `TradeStateReader.collect`): todos os donos, os do banco do disjuntor por ultimo
        /// (`ProviderPool.everyone`), em vez de so os disponiveis; antes, com o dRPC no banco e o MEV Blocker recusando uma
        /// vez, sobrava uma fonte e a checagem falhava na hora. Quem falhou pela rede (`retriable`) e perguntado de novo depois
        /// das pausas de `retryPauses`. Continuam exigidas duas respostas de donos distintos, e iguais. `drawn: false`: a
        /// ordem de `everyone` ja vem sorteada entre os que nao estao no banco, e sortear de novo poria o do banco na frente.
        @Sendable func round(_ blocks: [StrictJSON], numbers: [UInt64], afterBuy: Bool) async throws -> [[S.CallResult]] {
            let payload: StrictJSON = .object(["blockStateCalls": .array(blocks), "validation": .bool(false)])
            let seen = RoundErrors()
            let failed = RoundFailures()
            let ask: @Sendable (Provider) async throws -> [[S.CallResult]] = { provider in
                do {
                    return try Self.parseSimulation(try await rpc(provider, "eth_simulateV1", [payload, .string(block)]), numbers: numbers)
                } catch {
                    seen.add(error)
                    if Self.retriable(error) { failed.add(provider) }
                    throw error
                }
            }
            var (answers, lastError) = await Quorum.gather(await pool.everyone(), pool: pool, count: 2, drawn: false, ask)
            if Task.isCancelled { throw CancellationError() }
            if afterBuy, let broken = Self.saleBreaking(seen.all) { throw broken }
            for pause in pauses where answers.count < 2 {
                let owners = Set(answers.map(\.provider.operatorName))
                var again: [Provider] = []
                for provider in failed.take() where !owners.contains(provider.operatorName) && !again.contains(where: { $0.operatorName == provider.operatorName }) {
                    again.append(provider)
                }
                if again.isEmpty { break }
                try? await Task.sleep(for: pause)
                if Task.isCancelled { throw CancellationError() }
                for provider in again where answers.count < 2 && !answers.contains(where: { $0.provider.operatorName == provider.operatorName }) {
                    do {
                        answers.append((provider, try await ask(provider)))
                        await pool.reportSuccess(provider)
                    } catch {
                        lastError = error
                    }
                }
                if afterBuy, let broken = Self.saleBreaking(seen.all) { throw broken }
            }
            // Daqui, como `Quorum.collect`.
            guard answers.count >= 2 else {
                if answers.isEmpty, let lastError { throw lastError }
                throw ReaderError.notEnoughProviders(needed: 2, got: answers.count)
            }
            let values = answers.prefix(2).map(\.value)
            guard values.allSatisfy({ $0 == values[0] }) else { throw ReaderError.providersDisagree(field: "eth_simulateV1") }
            return values[0]
        }

        // Compra.
        let buyHeader = try overrides(1)
        let buy = try S.buyBlock(router, token: token, draw: draw, value: value)
        let buyBlock = stateBlock(buy, buyHeader, first: true)
        let firstRound: [[S.CallResult]]
        do {
            firstRound = try await round([buyBlock], numbers: [buyHeader.number], afterBuy: false)
        } catch HTTPClient.Failure.tooLarge {
            // Resposta grande demais na compra: so o token consegue (logs ou retornos enormes; a rodada normal tem poucos
            // KB). Pesa como o token que nao informa o saldo (achado N1, 01/12/2026). Os outros erros seguem `reason`.
            if Task.isCancelled { throw CancellationError() }
            return .tokenReadBroken
        }
        guard S.probeMatches(firstRound[0][0], buyHeader, real: real, router: router, buy: true, maxFee: maxFee, tip: tip) else { return .unavailable(.providerUnsupported) }
        let bought = S.bought(firstRound[0])
        let received: BigUInt, expected: BigUInt
        switch bought {
        case .reverted: return .buyReverted
        case .noQuote: return .unavailable(.noKnownPool)
        case .tooSmall: return .unavailable(.amountTooSmall)
        case .unreadable: return .tokenReadBroken
        case .malformed: return .unavailable(.readFailed)
        case .received(let amount, let quote): (received, expected) = (amount, quote)
        }
        let buyTax = S.taxBps(expected: expected, actual: received)
        let sellOffset = 1 + draw.gap
        let sellHeader = try overrides(sellOffset)
        func test(router routerTax: Int?, direct: (EVMSellOutcome.RouteSale, Int?) = (.notChecked, nil),
                  forwarder: (EVMSellOutcome.RouteSale, Int?) = (.notChecked, nil)) -> EVMSellOutcome {
            .sold(EVMSaleTest(
                buyTaxBps: buyTax, routerSellTaxBps: routerTax, directSellTaxBps: direct.1, forwarderSellTaxBps: forwarder.1,
                direct: direct.0, forwarder: forwarder.0, block: pin, testedValue: value, soldPerMillion: draw.soldPerMillion,
                secondsBetween: sellHeader.time - buyHeader.time, recognizable: router.profile.recognizable
            ))
        }
        // A compra levou quase tudo: a taxa de compra decide antes do teste de valor minimo.
        let amount = S.sellAmount(received, draw: draw)
        guard !amount.isZero else { return buyTax >= ContractRisk.highTaxBps ? test(router: nil) : .unavailable(.amountTooSmall) }

        /// A venda pelo router de `amount` no bloco `offset`: aprovar, cotar e o saldo no bloco
        /// anterior (o ultimo do salto); a venda como primeira chamada do bloco dela, no teto de gas
        /// de uma transacao, e depois a sonda e o saldo.
        func routerSale(_ amount: BigUInt, at offset: UInt64) async throws
            -> (buy: [S.CallResult], pre: [S.CallResult], sale: [S.CallResult], header: S.BlockOverrides) {
            let preHeader = try overrides(offset - 1), saleHeader = try overrides(offset)
            let pre = try S.preSaleBlock(router, token: token, draw: draw, amount: amount)
            let sale = try S.saleBlock(router, token: token, draw: draw, amount: amount)
            let blocks = [buyBlock] + (try gapBlocks(until: offset - 1)) + [stateBlock(pre, preHeader, first: false), stateBlock(sale, saleHeader, first: false)]
            let results = try await round(blocks, numbers: [buyHeader.number, preHeader.number, saleHeader.number], afterBuy: true)
            return (results[0], results[1], results[2], saleHeader)
        }
        /// A sonda do bloco da venda pelo router.
        func saleProbe(_ sale: [S.CallResult], _ header: S.BlockOverrides) -> Bool {
            sale.count > S.saleProbeIndex && S.probeMatches(sale[S.saleProbeIndex], header, real: real, router: router, buy: false, maxFee: maxFee, tip: tip)
        }

        // Venda pelo router, de 20 a 200 blocos depois. Daqui em diante a compra passou nas
        // fontes, de acordo: a rodada que quebra por algo que so o token provoca (`breaksSale`,
        // de qualquer provedor) e a venda fora do formato pesam como venda barrada (achado A1,
        // 01/12/2026), nunca como "nao testada".
        let numbers = [buyHeader.number, sellHeader.number]
        let second: (buy: [S.CallResult], pre: [S.CallResult], sale: [S.CallResult], header: S.BlockOverrides)
        do {
            second = try await routerSale(amount, at: sellOffset)
        } catch let error where Self.breaksSale(error) {
            if Task.isCancelled { throw CancellationError() }
            return .unavailable(.saleRoundBroke)
        }
        guard second.buy == firstRound[0] else { return .unavailable(.providersDisagree) }
        guard second.pre.count == 3, second.sale.count == 3 else { return .unavailable(.saleRoundBroke) }
        guard saleProbe(second.sale, sellHeader) else { return .unavailable(.providerUnsupported) }
        let routerTax: Int
        switch S.sold(pre: second.pre, sale: second.sale) {
        case .taxBps(let tax, _): routerTax = tax
        // Com taxa de compra abaixo de 50%, a cotacao honesta da volta fica perto de um quarto do
        // valor comprado ou mais (mais de 2,5e14 wei: a compra e ao menos 0,1% de uma reserva de
        // 1 embrulhado), longe do piso de 1e6. Abaixo do piso, so com o par mexido entre a compra e
        // a cotacao, e ali so roda o `approve` (um `sync()` depois de mandar token ao par, por
        // exemplo): a venda que voltaria po, venda barrada (segunda revisao, 02/12/2026).
        case .tooSmall: return buyTax >= ContractRisk.highTaxBps ? test(router: nil) : .unavailable(.saleRoundBroke)
        // O token consegue isto, por exemplo mexendo no par dentro do `approve` (a cotacao da
        // volta reverte) ou fazendo a venda terminar sem os retornos esperados.
        case .malformed: return .unavailable(.saleRoundBroke)
        case .reverted:
            // A venda inteira reverteu nas duas fontes: venda barrada ja vale se o prazo acabar
            // durante a venda pequena.
            provisional?.set(.sellReverted)
            // Uma venda pequena (10%), no salto maximo: limite no teste, ou venda barrada. Qualquer
            // falha dela, fora o cancelamento, deixa a venda barrada.
            let late: (buy: [S.CallResult], pre: [S.CallResult], sale: [S.CallResult], header: S.BlockOverrides)
            do {
                late = try await routerSale(received / BigUInt(10), at: 1 + EVMSellSimulation.Draw.gaps.upperBound)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                return .sellReverted
            }
            guard late.buy == firstRound[0], saleProbe(late.sale, late.header) else { return .sellReverted }
            if case .taxBps(let lateTax, _) = S.sold(pre: late.pre, sale: late.sale) {
                // Leva as taxas medidas: limite de venda com taxa alta continua alto.
                return .sellLimitedInTest(EVMSaleTest(
                    buyTaxBps: buyTax, routerSellTaxBps: lateTax, direct: .notChecked, forwarder: .notChecked, block: pin, testedValue: value,
                    soldPerMillion: 100_000, secondsBetween: late.header.time - buyHeader.time, recognizable: router.profile.recognizable
                ))
            }
            return .sellReverted
        }

        // As outras rotas, em paralelo, no mesmo bloco da venda.
        @Sendable func routeSale(_ route: S.Route) async throws -> (EVMSellOutcome.RouteSale, Int?) {
            do {
                let gaps = try gapBlocks(until: sellOffset)
                let delivery = try S.deliveryBlock(route, token: token, pair: pair, draw: draw, amount: amount)
                let third = try await round([buyBlock] + gaps + [stateBlock(delivery, sellHeader, first: false)], numbers: numbers, afterBuy: true)
                guard third[0] == firstRound[0], S.probeMatches(third[1][0], sellHeader, real: real, router: router, buy: false, maxFee: maxFee, tip: tip) else { return (.notChecked, nil) }
                let out: BigUInt, routeTax: Int
                switch S.delivered(third[1], route: route, pair: pair, router: router, amount: amount) {
                case .impossible: return (.reverted, nil)
                case .unreadable: return (.notChecked, nil)
                case .out(let value, let tax): (out, routeTax) = (value, tax)
                }
                let swap = try S.swapBlock(route, router: router, token: token, pair: pair, draw: draw, amount: amount, out: out)
                let fourth = try await round([buyBlock] + gaps + [stateBlock(swap, sellHeader, first: false)], numbers: numbers, afterBuy: true)
                guard fourth[0] == firstRound[0], S.probeMatches(fourth[1][0], sellHeader, real: real, router: router, buy: false, maxFee: maxFee, tip: tip) else { return (.notChecked, nil) }
                switch S.swapped(fourth[1], route: route) {
                // O swap tem de entregar o pedido ao remetente; a taxa da rota e a da entrega.
                case .got(let got): return got >= out ? (.passed, routeTax) : (.reverted, nil)
                case .reverted: return (.reverted, nil)
                case .unreadable: return (.notChecked, nil)
                }
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                // A rodada da rota quebrada pelo token (`breaksSale`, de qualquer provedor) e venda
                // por esta rota barrada, nao "nao conferida": senao o token trocava
                // `sellOnlyThroughRouter` (alto) por `directSaleUntested` (cautela).
                return Self.breaksSale(error) ? (.reverted, nil) : (.notChecked, nil)
            }
        }
        async let direct = routeSale(.direct)
        async let forwarded = routeSale(.forwarder)
        return test(router: routerTax, direct: try await direct, forwarder: try await forwarded)
    }

    /// O cabecalho de `eth_getBlockByNumber`: os campos que vao no `blockOverrides`. Sem
    /// `baseFeePerGas` (rede sem EIP-1559), zero. Tempo e numero com teto de sanidade.
    static func parseHeader(_ json: StrictJSON, number: UInt64) throws -> EVMSellSimulation.Header {
        guard number < EVMSellSimulation.Header.maxNumber,
              try json.field("number", "bloco").quantity("bloco.number").uint64 == number
        else { throw ReaderError.responseMismatch(field: "bloco.number") }
        let baseFee = try json.optionalField("baseFeePerGas")?.quantity("bloco.baseFeePerGas") ?? BigUInt()
        let mix = try json.field("mixHash", "bloco").hexData("bloco.mixHash")
        guard mix.count == 32, let timestamp = try json.field("timestamp", "bloco").quantity("bloco.timestamp").uint64,
              timestamp < EVMSellSimulation.Header.maxTimestamp,
              let miner = try? EVMAddress(json.field("miner", "bloco").string("bloco.miner"))
        else { throw ReaderError.malformed(field: "bloco") }
        let gasLimit = try json.field("gasLimit", "bloco").quantity("bloco.gasLimit")
        let difficulty = try json.optionalField("difficulty")?.quantity("bloco.difficulty") ?? BigUInt()
        let beacon = try json.optionalField("parentBeaconBlockRoot")?.hexData("bloco.parentBeaconBlockRoot")
        guard beacon == nil || beacon?.count == 32 else { throw ReaderError.malformed(field: "bloco.parentBeaconBlockRoot") }
        return EVMSellSimulation.Header(number: number, timestamp: timestamp, baseFee: baseFee, mixHash: mix, difficulty: difficulty, miner: miner,
                                        gasLimit: gasLimit, parentBeaconRoot: beacon)
    }

    /// O retorno de `eth_simulateV1`: um item por bloco, com `calls` e, em cada chamada,
    /// `status` e `returnData`. Os blocos sao achados pelo numero; o gas usado fica de fora da
    /// comparacao entre fontes.
    static func parseSimulation(_ result: StrictJSON, numbers: [UInt64]) throws -> [[EVMSellSimulation.CallResult]] {
        let items = try result.array("eth_simulateV1")
        var byNumber: [UInt64: [EVMSellSimulation.CallResult]] = [:]
        for item in items {
            guard let number = try item.field("number", "bloco").quantity("bloco.number").uint64 else { throw ReaderError.malformed(field: "bloco.number") }
            byNumber[number] = try item.field("calls", "bloco").array("bloco.calls").map { call in
                let status = try call.field("status", "call").string("call.status")
                guard status == "0x1" || status == "0x0" else { throw ReaderError.malformed(field: "call.status") }
                let data = try call.field("returnData", "call").hexData("call.returnData")
                return EVMSellSimulation.CallResult(success: status == "0x1", returnData: data)
            }
        }
        return try numbers.map { number in
            guard let calls = byNumber[number], !calls.isEmpty else { throw ReaderError.malformed(field: "eth_simulateV1") }
            return calls
        }
    }
}
