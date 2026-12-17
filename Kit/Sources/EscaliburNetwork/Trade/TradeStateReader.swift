import EscaliburChains
import EscaliburCore
import Foundation

// A leitura do estado publico que o plano de troca e a ordem limite precisam.
//
// Regras (docs/seguranca.md 4.3, 5.5):
// - todo RPC tem o `eth_chainId` conferido contra a constante compilada antes do
//   primeiro uso;
// - nonce pending de duas fontes (o plano exige que concordem, ou que a fila local do
//   app explique a diferenca);
// - baseFee e gorjetas: a mediana de duas fontes; saldo e allowance: o menor de duas
//   (o plano recusa se nao cobre, em vez de apostar no maior);
// - codigo do router e implementacao/faceta fixada: duas fontes concordando;
// - simulacao `eth_simulateV1` com `traceTransfers` em duas fontes distintas; cada uma
//   e conferida em EscaliburChains, e o gas vem dela;
// - OP e Base: taxa L1 pelo `getL1FeeUpperBound` do GasPriceOracle; Arbitrum: a parcela
//   L1 em gas pelo NodeInterface, que a simulacao nao conta.

public enum TradeStateError: Error, Equatable, Sendable {
    case wrongChainID(String)
    case notEnoughSources(String)
    case sourcesDisagree(String)
    case badResponse(String)
    case simulationUnavailable
}

public actor TradeStateReader {
    let client: HTTPClient
    private var verified = Set<String>()
    /// Quando cada pin de router foi visto igual ao fixado pela ultima vez (`quotePinMatches`).
    private var quotePinsSeen: [String: Date] = [:]
    /// A allowance de exibicao da cotacao (`quoteAllowance`).
    private var quoteAllowances: [String: (value: BigUInt, at: Date)] = [:]
    /// O par v2 e o valor da sonda da taxa de cada token (`transferFee`), por rede e contrato.
    private var feeProbeSetup: [String: (pair: EVMAddress, amount: BigUInt, at: Date)] = [:]
    /// Quanto vale o par e o valor guardados da sonda.
    static let feeProbeSetupLifetime: TimeInterval = 10 * 60
    /// As taxas da rede para ranking, por rede (`quoteFees`).
    private var quoteFeeCache: [String: (value: (BigUInt, EVMPriorityFees), at: Date)] = [:]

    /// GasPriceOracle das redes OP Stack.
    static let gasPriceOracle = try! EVMAddress("0x420000000000000000000000000000000000000f")
    static let getL1FeeUpperBound = try! ABIFunction("getL1FeeUpperBound(uint256)")
    /// NodeInterface da Arbitrum (virtual, so por eth_call).
    static let nodeInterface = try! EVMAddress("0x00000000000000000000000000000000000000c8")
    static let gasEstimateL1Component = try! ABIFunction("gasEstimateL1Component(address,bool,bytes)")
    /// Bytes que uma transacao tipo 2 tem alem da calldata (nonce, taxas, gas, to, value,
    /// chainId, lista vazia), com folga. Entra no limite superior da taxa L1.
    static let transactionOverhead = 150

    public init(client: HTTPClient = .shared) {
        self.client = client
    }

    /// O piso do bloco das leituras de saldo e autorizacao de uma conta: o bloco em que a fila de nonces deu a transacao
    /// anterior por incluida (`EVMReader.inclusionFloor`, vale 2 minutos). Os testes trocam a fonte.
    var inclusionFloor: @Sendable (Chain, EVMAddress) async -> BigUInt? = { await EVMReader.shared.inclusionFloor($0, $1) }

    func setInclusionFloor(_ source: @escaping @Sendable (Chain, EVMAddress) async -> BigUInt?) { inclusionFloor = source }

    static let floorAttempts = 4
    var floorPause: Duration = .seconds(1)

    func setFloorPause(_ pause: Duration) { floorPause = pause }

    /// A fonte ja chegou ao bloco da prova de inclusao? Sem isto, o no atrasado respondia o saldo e a autorizacao de antes
    /// da transacao anterior da conta, o plano saia por cima deles, e o pior caso era a taxa de uma transacao que reverte
    /// (revisao de 08/12/2026, o mesmo do envio: `EVMReader.pinnedBlock(account:)`). A fonte atrasada ganha tres
    /// tentativas, um segundo entre elas; se seguir atras, nao responde por esta leitura, e outra fonte e perguntada. Sem
    /// duas fontes no piso, o plano recusa. Sem prova recente (`floor` nil), nada muda.
    ///
    /// Devolve o bloco em que a leitura desta fonte tem de ser feita: o numero conferido (>= piso), e nao `latest`
    /// (revisao de 08/12/2026, como o envio). Com `latest`, o no atras de um balanceador podia dizer a altura por uma
    /// maquina em dia e responder o saldo por outra, ainda antes do piso. Sem prova recente, `latest`, como antes.
    @discardableResult
    func requireFloor(_ provider: ProviderPool.Provider, chain: Chain, floor: BigUInt?) async throws -> JSONValue {
        guard let floor else { return .string("latest") }
        for attempt in 0..<Self.floorAttempts {
            if attempt > 0 { try await Task.sleep(for: floorPause) }
            let head = try Self.hex(try await rpc(provider, chain: chain, "eth_blockNumber", [], as: String.self))
            if head >= floor { return .string(head.hexString) }
        }
        throw TradeStateError.badResponse("bloco anterior ao da transação anterior")
    }

    // MARK: RPC

    func rpc<T: Decodable & Sendable>(_ provider: ProviderPool.Provider, chain: Chain, _ method: String, _ params: [JSONValue], as type: T.Type) async throws -> T {
        let key = chain.id + "|" + provider.baseURL.absoluteString
        if !verified.contains(key) {
            let id = try await JSONRPC.call(provider.baseURL, method: "eth_chainId", params: [], as: String.self, client: client)
            guard let value = BigUInt(hex: id), value == BigUInt(chain.evmChainID ?? 0) else { throw TradeStateError.wrongChainID(provider.name) }
            verified.insert(key)
        }
        return try await JSONRPC.call(provider.baseURL, method: method, params: params, as: type, client: client)
    }

    /// Varias chamadas num POST so a este provedor (`JSONRPC.batch`), com a rede conferida como em `rpc`. Lembra quem
    /// recusou o lote ou aceitou (`batchSupport`), por provedor, nesta abertura do app.
    func rpcBatch(_ provider: ProviderPool.Provider, chain: Chain, _ calls: [(method: String, params: [JSONValue])]) async throws -> JSONRPC.BatchReply {
        let key = chain.id + "|" + provider.baseURL.absoluteString
        if !verified.contains(key) {
            let id = try await JSONRPC.call(provider.baseURL, method: "eth_chainId", params: [], as: String.self, client: client)
            guard let value = BigUInt(hex: id), value == BigUInt(chain.evmChainID ?? 0) else { throw TradeStateError.wrongChainID(provider.name) }
            verified.insert(key)
        }
        let reply = try await JSONRPC.batch(provider.baseURL, calls: calls, client: client)
        batchSupport[key] = reply != .unsupported
        return reply
    }

    /// Quem aceitou (true) ou recusou (false) o lote JSON-RPC, por rede e provedor. Sem entrada: nao perguntado ainda.
    private var batchSupport: [String: Bool] = [:]

    /// Todos os provedores de leitura desta rede ja aceitaram o lote (e nenhum recusou). Os que nunca foram perguntados sao
    /// perguntados agora, com um lote de duas alturas (um POST cada, uma vez por abertura do app).
    func batchesSupported(_ chain: Chain) async -> Bool {
        let providers = readProviders(chain)
        guard !providers.isEmpty else { return false }
        for provider in providers {
            let key = chain.id + "|" + provider.baseURL.absoluteString
            if let known = batchSupport[key] {
                if !known { return false }
                continue
            }
            let probe = try? await rpcBatch(provider, chain: chain, [("eth_blockNumber", []), ("eth_blockNumber", [])])
            guard case .answers? = probe else { return false }
        }
        return true
    }

    /// Os disjuntores das leituras desta instancia, um por conjunto de provedores: o 429 de uma leitura vale para as
    /// seguintes (o leitor compartilhado do app junta a cotacao e o plano).
    private var pools: [String: ProviderPool] = [:]
    /// Quanto esperar a resposta das fontes sorteadas antes de perguntar a mais uma (C2, 08/12/2026).
    var hedgeDelay: Duration = .milliseconds(1_200)

    func setHedgeDelay(_ delay: Duration) { hedgeDelay = delay }

    /// As pausas antes de repetir a pergunta as fontes que falharam (`collect`). Os testes encurtam.
    var retryPauses: [Duration] = [.milliseconds(500), .milliseconds(1_500), .milliseconds(3_000)]

    func setRetryPauses(_ pauses: [Duration]) { retryPauses = pauses }

    func pool(for providers: [ProviderPool.Provider]) -> ProviderPool {
        let key = providers.map(\.baseURL.absoluteString).joined(separator: ",")
        if let pool = pools[key] { return pool }
        let pool = ProviderPool(providers, draws: client.drawsProviders)
        pools[key] = pool
        return pool
    }

    private enum CollectEvent<T: Sendable>: Sendable {
        case answer(ProviderPool.Provider, Result<T, Error>)
        case hedge
    }

    /// Pergunta a `count` fontes de operadores distintos e devolve as respostas delas: de operadores distintos
    /// (`operatorName`), e nao so de enderecos distintos. Dois nos do mesmo dono (as dataseeds da BNB Chain) contavam como as
    /// duas simulacoes que conferem o calldata (revisao de seguranca de 15/11/2026).
    ///
    /// Quem e perguntado (C2, 08/12/2026): os donos sorteados pelo gerador do sistema (`ProviderPool.consensusOrder`, §5.5),
    /// fora os que estao no banco do disjuntor, que vao por ultimo. So `count` saem de inicio; mais uma fonte entra quando
    /// uma falha ou quando nenhuma responde em `hedgeDelay`. Antes iam todas de uma vez em toda leitura, os dois mais
    /// rapidos decidiam, e o no gratuito que ja dizia 429 seguia recebendo pedidos (o "Nao houve provedores suficientes").
    /// O minimo continua o mesmo: `count` donos distintos, ou a leitura falha.
    func collect<T: Sendable>(_ providers: [ProviderPool.Provider], count: Int, what: String,
                              _ operation: @escaping @Sendable (ProviderPool.Provider) async throws -> T) async throws -> [(String, T)] {
        let pool = pool(for: providers)
        let order = await pool.everyone()
        let hedge = hedgeDelay
        var answers = [(String, T)]()
        var owners = Set<String>()
        var errors = [String]()
        var failed = [ProviderPool.Provider]()
        await withTaskGroup(of: CollectEvent<T>.self) { group in
            var next = 0
            var running = 0
            func launch() -> Bool {
                while next < order.count {
                    let provider = order[next]
                    next += 1
                    if owners.contains(provider.operatorName) { continue }
                    group.addTask {
                        do { return .answer(provider, .success(try await operation(provider))) } catch { return .answer(provider, .failure(error)) }
                    }
                    running += 1
                    return true
                }
                return false
            }
            func armHedge() {
                guard next < order.count else { return }
                group.addTask {
                    try? await Task.sleep(for: hedge)
                    return .hedge
                }
            }
            for _ in 0..<count { _ = launch() }
            armHedge()
            for await event in group {
                switch event {
                case .hedge:
                    if answers.count < count, !Task.isCancelled, launch() { armHedge() }
                case .answer(let provider, let result):
                    running -= 1
                    switch result {
                    case .success(let value):
                        await pool.reportSuccess(provider)
                        if owners.insert(provider.operatorName).inserted { answers.append((provider.name, value)) }
                    case .failure(let error):
                        if error is HTTPClient.Failure { await pool.reportFailure(provider, error: error) }
                        errors.append("\(provider.name): \(error)")
                        failed.append(provider)
                        if answers.count < count { _ = launch() }
                    }
                }
                if answers.count >= count || (running == 0 && next >= order.count) { group.cancelAll(); break }
            }
        }
        // Nos publicos limitam taxa (429) por segundos: mais tres tentativas, com pausa crescente, nos que falharam, depois
        // de todos os outros terem sido perguntados. So leitura; nada aqui transmite.
        // Sem ninguem para repetir (todos responderam, e so nao ha donos distintos que cheguem), a pausa nao muda nada: a
        // leitura falha na hora, em vez de esperar 5 segundos por nada.
        for pause in retryPauses where answers.count < count && failed.contains(where: { !owners.contains($0.operatorName) }) {
            try? await Task.sleep(for: pause)
            for provider in failed where !owners.contains(provider.operatorName) {
                if let value = try? await operation(provider) {
                    owners.insert(provider.operatorName)
                    answers.append((provider.name, value))
                }
                if answers.count >= count { break }
            }
        }
        guard answers.count >= count else { throw TradeStateError.notEnoughSources(what + " (" + errors.joined(separator: "; ") + ")") }
        return answers
    }

    static func hex(_ text: String?) throws -> BigUInt {
        guard let text, let value = BigUInt(hex: text) else { throw TradeStateError.badResponse("hex") }
        return value
    }

    static func data(_ bytes: [UInt8]) -> JSONValue { .string(Hex.encode(bytes, prefix: true)) }
    static func address(_ address: EVMAddress) -> JSONValue { .string("0x" + Hex.encode(address.bytes)) }

    /// Os RPCs de leitura da rede e, depois, os de simulacao que nao estao na lista (mais
    /// fontes para quando os publicos devolvem 429). O MEV Blocker fica so na simulacao: aqui
    /// iriam o nonce, o saldo e as permissoes do Permit2 do endereco do dono (terceira revisao,
    /// 02/12/2026; a politica de privacidade diz que ele recebe o endereco so ao simular a troca).
    func readProviders(_ chain: Chain) -> [ProviderPool.Provider] {
        let base = Endpoints.evm[chain.id] ?? []
        let known = Set(base.map(\.baseURL))
        return base + (Endpoints.tradeSimulation[chain.id] ?? []).filter { !known.contains($0.baseURL) && !Self.simulationOnly($0) }
    }

    /// Fonte de simulacao que nunca entra nas leituras de saldo e autorizacao do plano: o MEV Blocker (02/12/2026). A
    /// politica de privacidade diz que ele recebe o endereco ao simular e, desde 08/12/2026, so le tambem o recibo e a
    /// transacao por hash (`Endpoints.evmReceiptWitnesses`, no `EVMReader`); o nonce minerado nao passa por ele. O
    /// BlockRazor chegou a estar aqui tambem (06/12/2026) e saiu antes de publicar, por decisao do dono (08/12/2026).
    static let simulationOnlyHosts: Set<String> = ["rpc.mevblocker.io"]

    static func simulationOnly(_ provider: ProviderPool.Provider) -> Bool {
        provider.name == "mevblocker" || simulationOnlyHosts.contains(provider.baseURL.host?.lowercased() ?? "")
    }

    // MARK: Leitura agrupada (C1)

    static let getEthBalanceFunction = try! ABIFunction("getEthBalance(address)")  // 4d2301cc

    /// O estado da conta que o plano le de uma fonte, num `eth_call` so ao Multicall3: o bloco, o saldo nativo e, quando
    /// pedidos, o saldo do token, a allowance ao spender e a permissao do Permit2. Tudo do MESMO bloco, que vem junto.
    struct AccountReading: Sendable, Equatable {
        let block: BigUInt
        let native: BigUInt
        let token: BigUInt?
        let allowance: BigUInt?
        let permit2: TradePermit2Allowance?
    }

    /// Uma fonte: as subchamadas tem de dar certo todas, com o tamanho exato; qualquer outra coisa recusa a fonte inteira.
    func accountReading(_ provider: ProviderPool.Provider, chain: Chain, owner: EVMAddress, token: EVMAddress?, spender: EVMAddress?,
                        permit2Spender: EVMAddress?) async throws -> AccountReading {
        var calls = [
            // O bloco da propria rede: na Arbitrum, o do ArbSys (A1, `Multicall3.blockNumberCall`).
            Multicall3.blockNumberCall(on: chain),
            Multicall3.Call(target: Multicall3.address, data: try Self.getEthBalanceFunction.encodeCall([.address(owner)])),
        ]
        if let token {
            calls.append(.init(target: token, data: ERC20.balanceOf(owner: owner)))
            if let spender { calls.append(.init(target: token, data: ERC20.allowance(owner: owner, spender: spender))) }
            if let permit2Spender {
                calls.append(.init(target: EIP712ValidatedMessage.permit2,
                                   data: try Self.permit2AllowanceFunction.encodeCall([.address(owner), .address(token), .address(permit2Spender)])))
            }
        }
        let text = try await rpc(provider, chain: chain, "eth_call",
                                 [.object(["to": Self.address(Multicall3.address), "data": Self.data(try Multicall3.aggregate3(calls))]),
                                  .string("latest")], as: String.self)
        guard let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text) else { throw TradeStateError.badResponse("multicall") }
        let results = try Multicall3.decodeAggregate3(bytes, expected: calls.count)
        func word(_ index: Int) throws -> BigUInt {
            guard let data = results[index], data.count == 32 else { throw TradeStateError.badResponse("multicall") }
            return BigUInt(bigEndian: data)
        }
        var index = 2
        var tokenBalance: BigUInt?, allowance: BigUInt?, permit2: TradePermit2Allowance?
        if token != nil {
            tokenBalance = try word(index); index += 1
            if spender != nil { allowance = try word(index); index += 1 }
            if permit2Spender != nil {
                guard let data = results[index], data.count == 96 else { throw TradeStateError.badResponse("permit2") }
                permit2 = TradePermit2Allowance(amount: BigUInt(bigEndian: Array(data[0..<32])),
                                                expiration: BigUInt(bigEndian: Array(data[32..<64])).uint64 ?? 0)
            }
        }
        return AccountReading(block: try word(0), native: try word(1), token: tokenBalance, allowance: allowance, permit2: permit2)
    }

    /// Quantos blocos duas fontes podem estar uma da outra na mesma leitura: cerca de um minuto de cadeia.
    static func maxBlockSpread(_ chain: Chain) -> BigUInt {
        let seconds: Double = switch chain.evmChainID ?? 0 {
        case 1: 12
        case 42161: 0.25
        case 56: 0.75
        case 130, 146, 196, 9745, 42220: 1
        default: 2
        }
        return BigUInt(max(1, Int((60 / seconds).rounded(.up))))
    }

    /// O estado da conta em duas fontes de operadores distintos, cada uma no piso: o bloco da prova de inclusao da
    /// transacao anterior (`requireFloor`, aqui com o bloco que vem no mesmo `eth_call`) e, se as duas ficaram longe uma da
    /// outra, o bloco da mais adiantada menos `maxBlockSpread`. A atrasada ganha as mesmas tres tentativas; se seguir atras,
    /// outra fonte e perguntada; sem duas no piso, a leitura falha. Saldo e allowance: o menor das duas, como antes.
    func accountReadings(chain: Chain, owner: EVMAddress, token: EVMAddress?, spender: EVMAddress?,
                         permit2Spender: EVMAddress?) async throws -> [AccountReading] {
        let proof = await inclusionFloor(chain, owner)
        let pause = floorPause
        let providers = readProviders(chain)
        let ask: @Sendable (BigUInt?, Int) async throws -> [AccountReading] = { floor, count in
            try await self.collect(providers, count: count, what: "conta") { provider in
                for attempt in 0..<Self.floorAttempts {
                    if attempt > 0 { try await Task.sleep(for: pause) }
                    let reading = try await self.accountReading(provider, chain: chain, owner: owner, token: token, spender: spender,
                                                                 permit2Spender: permit2Spender)
                    if reading.block >= (floor ?? 0) { return reading }
                }
                throw TradeStateError.badResponse("bloco anterior ao piso")
            }.map(\.1)
        }
        let first = try await ask(proof, 2)
        let spread = Self.maxBlockSpread(chain)
        if let pair = Self.closePair(first, spread: spread) { return pair }
        // Longe uma da outra. Antes o piso da segunda rodada era o bloco da mais adiantada, e UMA fonte dizendo um bloco
        // gigante derrubava a leitura (B1, 08/12/2026). Agora um terceiro dono desempata: valem as duas mais adiantadas que
        // estao perto uma da outra, e a que ficou sozinha (adiantada demais ou atrasada) nao responde.
        var anchor = first.map(\.block).max() ?? 0
        if Set(providers.map(\.operatorName)).count >= 3, let three = try? await ask(proof, 3) {
            if let pair = Self.closePair(three, spread: spread) { return pair }
            // Nenhuma dupla perto: o piso e o segundo maior bloco, nunca o maior.
            anchor = three.map(\.block).sorted().dropLast().last ?? anchor
        }
        let again = try await ask(max(proof ?? 0, anchor.subtractingReportingUnderflow(spread) ?? 0), 2)
        guard let pair = Self.closePair(again, spread: spread) else { throw TradeStateError.notEnoughSources("conta (fontes longe uma da outra)") }
        return pair
    }

    /// As duas leituras mais adiantadas que estao a no maximo `spread` blocos uma da outra. `nil` sem dupla assim.
    static func closePair(_ readings: [AccountReading], spread: BigUInt) -> [AccountReading]? {
        let sorted = readings.sorted { $0.block > $1.block }
        for index in sorted.indices.dropLast() where sorted[index + 1].block + spread >= sorted[index].block {
            return [sorted[index], sorted[index + 1]]
        }
        return nil
    }

    func codeIfToken(chain: Chain, _ token: EVMAddress?) async throws -> Bool? {
        guard let token else { return nil }
        return try await hasCode(chain: chain, token)
    }

    // MARK: Autorizacoes (tela Autorizacoes, 08/12/2026)

    /// `allowance(dono, spender)` de cada par, em duas fontes de operadores distintos e no piso da prova de inclusao,
    /// num `eth_call` ao Multicall3 por fonte (sem o Multicall3, uma chamada por par). Vale o MAIOR das duas (o contrario
    /// da troca, de proposito): aqui a leitura so decide o que a tela oferece retirar, e uma fonte que diz zero nao esconde
    /// uma autorizacao que esta valendo. Retirar o que ja e zero so custa a taxa, e a retirada simula antes.
    public func allowances(chain: Chain, owner: EVMAddress, pairs: [(token: EVMAddress, spender: EVMAddress)]) async throws -> [BigUInt] {
        guard !pairs.isEmpty else { return [] }
        let floor = await inclusionFloor(chain, owner)
        let deployed = Multicall3.isDeployed(on: chain)
        let answers = try await collect(readProviders(chain), count: 2, what: "autorizacoes") { provider -> [BigUInt] in
            let block = try await self.requireFloor(provider, chain: chain, floor: floor)
            func ethCall(_ to: EVMAddress, _ data: [UInt8]) async throws -> [UInt8] {
                let text = try await self.rpc(provider, chain: chain, "eth_call",
                                              [.object(["to": Self.address(to), "data": Self.data(data)]), block], as: String.self)
                guard let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text) else { throw TradeStateError.badResponse("eth_call") }
                return bytes
            }
            if deployed {
                let calls = pairs.map { Multicall3.Call(target: $0.token, data: ERC20.allowance(owner: owner, spender: $0.spender)) }
                let results = try Multicall3.decodeAggregate3(try await ethCall(Multicall3.address, try Multicall3.aggregate3(calls)), expected: calls.count)
                // Token que nao responde (sem codigo, ou sem `allowance`): zero, nada a retirar.
                return results.map { data in data.flatMap { $0.count == 32 ? BigUInt(bigEndian: $0) : nil } ?? 0 }
            }
            // Na rede sem Multicall3, token a token. B1 (revisao final de 08/12/2026): so o token que nao responde (a chamada
            // que reverte, ou o retorno vazio de um endereco sem codigo) vira zero. Antes qualquer erro virava zero calado: um
            // 429 ou a queda da conexao apagava da tela Autorizacoes uma autorizacao viva. O resto sobe, e a fonte nao conta.
            var values = [BigUInt]()
            for pair in pairs {
                do {
                    let data = try await ethCall(pair.token, ERC20.allowance(owner: owner, spender: pair.spender))
                    values.append(data.isEmpty ? 0 : try ERC20.decodeUInt256(data))
                } catch let error as JSONRPC.RPCError where Self.executionReverted(error) {
                    values.append(0)
                }
            }
            return values
        }
        return pairs.indices.map { index in answers.map { $0.1[index] }.max() ?? 0 }
    }

    /// O erro JSON-RPC de uma chamada que reverteu (o codigo 3 do geth, ou a mensagem "execution reverted"): a resposta do
    /// contrato, e nao uma falha do provedor ou do transporte.
    static func executionReverted(_ error: JSONRPC.RPCError) -> Bool {
        error.code == 3 || error.message.lowercased().contains("revert")
    }

    /// O que `EVMPlanner.planRevoke` precisa: a conta (nonce, taxa, saldo nativo) com o gas do `approve(spender, 0)`, e o
    /// token com a allowance de agora, tudo em duas fontes.
    public func readRevoke(chain: Chain, owner: EVMAddress, token: EVMAddress, spender: EVMAddress,
                           localNextNonce: UInt64? = nil, keep: BigUInt = 0, restore: Bool = false) async throws -> (network: EVMNetworkState, token: EVMTokenState) {
        let data = ERC20.approve(spender: spender, amount: keep)
        async let gas = revokeGas(chain: chain, owner: owner, token: token, spender: spender, data: data, keep: keep, restore: restore)
        async let l1Gas = arbitrumL1Gas(chain: chain, to: token, data: data)
        async let l1Fee = l1DataFee(chain: chain, calldataSize: data.count)
        // A allowance pelo MAIOR das duas fontes (como na lista): uma fonte dizendo zero nao impede a retirada.
        async let readings = tokenReadings(chain: chain, token: token, owner: owner, spender: spender)
        let base = try await network(chain: chain, owner: owner, localNextNonce: localNextNonce, destinationHasCode: true)
        let used = try await gas
        // A folga de 20% do plano de troca (`TradePlanner.grossGas`), sobre o gas medido.
        let network = EVMNetworkState(
            chain: base.chain, pendingNonces: base.pendingNonces, localNextNonce: base.localNextNonce, baseFeePerGas: base.baseFeePerGas,
            priorityFees: base.priorityFees, gasEstimate: TradePlanner.grossGas(used) + (try await l1Gas), l1DataFee: try await l1Fee,
            nativeBalance: base.nativeBalance, destinationHasCode: true
        )
        let read = try await readings
        // B2 (revisao final de 08/12/2026): a reducao nunca vira aumento: o valor que fica abaixo da MENOR das duas fontes.
        if restore {
            // C3: a volta ao que as ordens abertas usam so aumenta, e so ate `keep`: as duas fontes abaixo dele.
            guard !keep.isZero, (read.allowances.max() ?? keep) < keep else {
                throw TradeStateError.badResponse("a autorizacao ja nao esta abaixo do que as ordens usam")
            }
        } else if !keep.isZero, (read.allowances.min() ?? 0) <= keep {
            throw TradeStateError.badResponse("a reducao nao fica abaixo da autorizacao atual")
        }
        return (network, EVMTokenState(contractHasCode: read.hasCode, balance: read.balances.min() ?? 0, allowance: read.allowances.max() ?? 0))
    }

    /// O gas do `approve(spender, 0)` da retirada. Com simulacao na rede, a sonda `allowance(dono, spender)` vai logo
    /// depois, no mesmo bloco simulado, e tem de devolver zero nas duas fontes: antes a simulacao so media o gas, e o token
    /// cujo `approve` devolve sucesso sem zerar passava, com a taxa paga por nada (B5, 08/12/2026). Sem simulacao na rede
    /// (`eth_estimateGas`, chamada a chamada), so o gas, como antes.
    func revokeGas(chain: Chain, owner: EVMAddress, token: EVMAddress, spender: EVMAddress, data: [UInt8], keep: BigUInt = 0,
                   restore: Bool = false) async throws -> UInt64 {
        let approve = TradeSimulationRequest.Call(from: owner, to: token, value: 0, data: data)
        guard (Endpoints.tradeSimulation[chain.id] ?? []).count >= 2 else { return try await gasUsed(chain: chain, calls: [approve]).first ?? 0 }
        // O USDT reduzindo para outro valor: zerar antes, na mesma simulacao, e a sonda depois das duas. Na volta (C3), uma so.
        let zeroFirst = !restore && !keep.isZero && EVMPlanner.requiresZeroFirstApproval(chainID: chain.evmChainID, contract: token)
        let reset = TradeSimulationRequest.Call(from: owner, to: token, value: 0, data: ERC20.approve(spender: spender, amount: 0))
        let probe = TradeSimulationRequest.Call(from: owner, to: token, value: 0, data: ERC20.allowance(owner: owner, spender: spender))
        let calls = zeroFirst ? [reset, approve, probe] : [approve, probe]
        let simulations = try await simulate(chain: chain, calls: calls)
        for simulation in simulations {
            guard simulation.calls.count == calls.count, simulation.calls.allSatisfy(\.success) else { throw TradeStateError.badResponse("simulacao reverteu") }
            // A autorizacao final: zero na retirada, ou exatamente o que as ordens abertas usam na reducao.
            guard let left = try? ERC20.decodeUInt256(simulation.calls[calls.count - 1].returnData), left == keep else {
                throw TradeStateError.badResponse("a retirada nao deixa a autorizacao no valor pedido")
            }
        }
        guard let gas = TradeGasAgreement.agreed(simulations.map { $0.calls.dropLast().map(\.gasUsed).max() ?? 0 },
                                                 operators: simulations.map(\.operators).max() ?? 3) else {
            throw TradeStateError.sourcesDisagree("gas da simulacao")
        }
        return gas
    }

    /// O nonce pending de duas fontes.
    func pendingNonces(chain: Chain, owner: EVMAddress) async throws -> [UInt64] {
        let ownerValue = Self.address(owner)
        return try await collect(readProviders(chain), count: 2, what: "nonce") { provider in
            let text = try await self.rpc(provider, chain: chain, "eth_getTransactionCount", [ownerValue, .string("pending")], as: String.self)
            guard let value = try Self.hex(text).uint64 else { throw TradeStateError.badResponse("nonce") }
            return value
        }.map(\.1)
    }

    // MARK: Estado da rede

    /// Nonce, taxa e saldo nativo. `gasEstimate`, `l1DataFee` e `destinationHasCode` vem
    /// preenchidos com o que se passa; o plano deriva cada transacao a partir daqui.
    public func network(chain: Chain, owner: EVMAddress, localNextNonce: UInt64? = nil, gasEstimate: UInt64 = 21_000,
                        l1DataFee: BigUInt? = nil, destinationHasCode: Bool = true) async throws -> EVMNetworkState {
        let providers = readProviders(chain)
        let ownerValue = Self.address(owner)
        async let nonces = pendingNonces(chain: chain, owner: owner)
        async let fees = fees(chain: chain, providers: providers)
        let balance: BigUInt
        if Multicall3.isDeployed(on: chain) {
            // O saldo e o bloco num `eth_call` so por fonte, com o piso da prova e a distancia entre as fontes (C1).
            balance = try await accountReadings(chain: chain, owner: owner, token: nil, spender: nil, permit2Spender: nil).map(\.native).min() ?? 0
        } else {
            let floor = await inclusionFloor(chain, owner)
            balance = try await collect(providers, count: 2, what: "saldo") { provider in
                let block = try await self.requireFloor(provider, chain: chain, floor: floor)
                return try Self.hex(try await self.rpc(provider, chain: chain, "eth_getBalance", [ownerValue, block], as: String.self))
            }.map(\.1).min() ?? 0
        }
        let nonceValues = try await nonces
        let (baseFee, tips) = try await fees
        return EVMNetworkState(
            chain: chain, pendingNonces: nonceValues, localNextNonce: localNextNonce, baseFeePerGas: baseFee, priorityFees: tips,
            gasEstimate: gasEstimate, l1DataFee: l1DataFee, nativeBalance: balance, destinationHasCode: destinationHasCode
        )
    }

    /// baseFee e gorjetas de duas fontes. Cada fonte da a sua baseFee e as suas gorjetas (mediana dos 10 blocos); vale a
    /// mediana das fontes (com duas, a media), nunca o numero de uma so (auditoria 2, B1). Nenhum endereco vai junto.
    func fees(chain: Chain, providers: [ProviderPool.Provider]) async throws -> (BigUInt, EVMPriorityFees) {
        let histories = try await collect(providers, count: 2, what: "taxa") { provider in
            try await self.rpc(provider, chain: chain, "eth_feeHistory",
                               [.string("0xa"), .string("latest"), .array([.number(25), .number(50), .number(75)])], as: JSONValue.self)
        }
        var baseFees = [BigUInt]()
        var sourceTips: [[BigUInt]] = [[], [], []]
        for (_, history) in histories {
            guard let fees = history["baseFeePerGas"]?.arrayValue, let next = fees.last?.stringValue else {
                throw TradeStateError.badResponse("feeHistory")
            }
            baseFees.append(try Self.hex(next))
            var tips: [[BigUInt]] = [[], [], []]
            for block in history["reward"]?.arrayValue ?? [] {
                for column in 0..<3 {
                    if let text = block[column]?.stringValue, let value = BigUInt(hex: text) { tips[column].append(value) }
                }
            }
            for column in 0..<3 { sourceTips[column].append(Self.median(tips[column])) }
        }
        return (Self.median(baseFees),
                EVMPriorityFees(slow: Self.median(sourceTips[0]), normal: Self.median(sourceTips[1]), fast: Self.median(sourceTips[2])))
    }

    // MARK: Leituras so da cotacao

    /// O preco do gas para o ranking da cotacao: so `eth_feeHistory`, sem o nonce e o saldo do dono. Antes a cotacao lia os
    /// tres a cada 15 s so para usar a taxa, e o endereco do dono ia aos RPCs a cada rodada. O plano le tudo de novo.
    public func quoteFees(chain: Chain) async throws -> (baseFee: BigUInt, tips: EVMPriorityFees) {
        // Item 7 de 08/12/2026: guardada `quoteFeesLifetime`. So entra no ranking e no parametro de gas da De¹; o plano le
        // de novo as taxas que vao na transacao (`read`, em duas fontes), e nada assinado sai daqui.
        if let seen = quoteFeeCache[chain.id], Date().timeIntervalSince(seen.at) < Self.quoteFeesLifetime, Date() >= seen.at {
            return seen.value
        }
        let (base, tips) = try await fees(chain: chain, providers: readProviders(chain))
        quoteFeeCache[chain.id] = ((base, tips), Date())
        return (base, tips)
    }

    /// Quanto vale a taxa lida para ranking: o tempo de um bloco e pouco, e a cotacao repete a cada 15 s.
    static let quoteFeesLifetime: TimeInterval = 15

    /// A allowance que a cotacao mostra e usa no ranking ("falta autorizar"): o menor de duas fontes, guardado por
    /// `quoteAllowanceLifetime` ou ate a conta transmitir (`forgetQuoteReadings`). So exibicao: o plano le de novo em duas
    /// fontes, sem memoria, e a simulacao confere a autorizacao final.
    public func quoteAllowance(chain: Chain, token: EVMAddress, owner: EVMAddress, spender: EVMAddress) async throws -> BigUInt {
        let key = [chain.id, Hex.encode(owner.bytes), Hex.encode(token.bytes), Hex.encode(spender.bytes)].joined(separator: "|")
        if let seen = quoteAllowances[key], Date().timeIntervalSince(seen.at) < Self.quoteAllowanceLifetime { return seen.value }
        let data = ERC20.allowance(owner: owner, spender: spender)
        // O piso tambem aqui: logo depois de a conta transmitir, a fonte atrasada dizia a allowance de antes, e a cotacao
        // mostrava "falta autorizar" (ou o contrario) por dois minutos.
        let floor = await inclusionFloor(chain, owner)
        let answers = try await collect(readProviders(chain), count: 2, what: "allowance") { provider in
            let block = try await self.requireFloor(provider, chain: chain, floor: floor)
            let text = try await self.rpc(provider, chain: chain, "eth_call",
                                          [.object(["to": Self.address(token), "data": Self.data(data)]), block], as: String.self)
            guard let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text) else { throw TradeStateError.badResponse("eth_call") }
            return try ERC20.decodeUInt256(bytes)
        }
        let value = answers.map(\.1).min() ?? 0
        if quoteAllowances.count > 256 { quoteAllowances.removeAll() }
        quoteAllowances[key] = (value, Date())
        return value
    }

    static let quoteAllowanceLifetime: TimeInterval = 2 * 60

    public func forgetQuoteReadings(owner: EVMAddress) {
        let prefix = Hex.encode(owner.bytes)
        quoteAllowances = quoteAllowances.filter { $0.key.split(separator: "|").dropFirst().first.map(String.init) != prefix }
    }

    /// A mediana; com numero par de valores, a media dos dois do meio, para cima.
    static func median(_ values: [BigUInt]) -> BigUInt {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[middle] }
        return (sorted[middle - 1] + sorted[middle] + 1) / 2
    }

    /// Codigo no endereco, em duas fontes concordando.
    public func hasCode(chain: Chain, _ address: EVMAddress) async throws -> Bool {
        let answers = try await collect(readProviders(chain), count: 2, what: "codigo") { provider in
            let code = try await self.rpc(provider, chain: chain, "eth_getCode", [Self.address(address), .string("latest")], as: String.self)
            return code.count > 2
        }
        guard Set(answers.map(\.1)).count == 1 else { throw TradeStateError.sourcesDisagree("codigo") }
        return answers[0].1
    }

    /// Saldo e allowance do token: o menor de duas fontes.
    public func token(chain: Chain, token: EVMAddress, owner: EVMAddress, spender: EVMAddress) async throws -> EVMTokenState {
        let readings = try await tokenReadings(chain: chain, token: token, owner: owner, spender: spender)
        return EVMTokenState(contractHasCode: readings.hasCode, balance: readings.balances.min() ?? 0, allowance: readings.allowances.min() ?? 0)
    }

    /// `balanceOf` e `allowance` em duas fontes, cada uma com o seu par, e o codigo do
    /// contrato em duas fontes concordando.
    func tokenReadings(chain: Chain, token: EVMAddress, owner: EVMAddress, spender: EVMAddress) async throws
        -> (hasCode: Bool, balances: [BigUInt], allowances: [BigUInt]) {
        async let code = hasCode(chain: chain, token)
        let floor = await inclusionFloor(chain, owner)
        let answers = try await collect(readProviders(chain), count: 2, what: "token") { provider in
            let block = try await self.requireFloor(provider, chain: chain, floor: floor)
            let call: @Sendable ([UInt8]) async throws -> BigUInt = { data in
                let text = try await self.rpc(provider, chain: chain, "eth_call",
                                              [.object(["to": Self.address(token), "data": Self.data(data)]), block], as: String.self)
                guard let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text) else { throw TradeStateError.badResponse("eth_call") }
                return try ERC20.decodeUInt256(bytes)
            }
            // As duas no mesmo bloco, ao mesmo tempo (09/12/2026). O erro e o de antes: o do saldo primeiro, depois o da allowance.
            async let balance = call(ERC20.balanceOf(owner: owner))
            async let allowance = call(ERC20.allowance(owner: owner, spender: spender))
            let balanceValue = try await balance
            return [balanceValue, try await allowance]
        }
        return (try await code, answers.map { $0.1[0] }, answers.map { $0.1[1] })
    }

    /// A allowance ao VaultRelayer da CoW, igual nas fontes (auditoria 2, B4). Ela e o
    /// teto que a cadeia impoe a todas as ordens do dono que vendem o token: a ordem so e
    /// montada se a autorizacao terminar exatamente no valor dela, e decidir "ja esta
    /// exata" com o numero de uma fonte so deixaria a outra esconder uma sobra.
    static func agreedAllowance(_ allowances: [BigUInt]) throws -> BigUInt {
        guard let first = allowances.first, allowances.count >= 2, allowances.allSatisfy({ $0 == first }) else {
            throw TradeStateError.sourcesDisagree("allowance")
        }
        return first
    }

    // MARK: Pin do router

    /// O que a cadeia diz para a consulta de pin, com duas fontes concordando.
    public func pin(chain: Chain, router: EVMAddress, query: TradePinQuery) async throws -> EVMAddress? {
        switch query {
        case .none:
            return nil
        case .storage(let slot):
            let answers = try await collect(readProviders(chain), count: 2, what: "pin") { provider in
                try await self.rpc(provider, chain: chain, "eth_getStorageAt",
                                   [Self.address(router), Self.data(slot), .string("latest")], as: String.self).lowercased()
            }
            return try Self.agreedAddress(answers.map(\.1))
        case .call(let data):
            let answers = try await collect(readProviders(chain), count: 2, what: "pin") { provider in
                try await self.rpc(provider, chain: chain, "eth_call",
                                   [.object(["to": Self.address(router), "data": Self.data(data)]), .string("latest")], as: String.self).lowercased()
            }
            return try Self.agreedAddress(answers.map(\.1))
        }
    }

    /// O pin na cotacao: a cadeia devolve o esperado para esta consulta? Duas fontes concordando, como no plano. O "sim"
    /// vale 10 minutos por router e consulta, para a rodada de cotacao (a cada 15 s) nao pagar duas leituras por provedor
    /// fixado; o "nao" e lido de novo a cada rodada. So tira cotacao do ranking: o plano le sempre, sem memoria (`read`).
    public func quotePinMatches(chain: Chain, router: EVMAddress, query: TradePinQuery, expected: EVMAddress) async throws -> Bool {
        let key = [chain.id, Hex.encode(router.bytes), String(describing: query), Hex.encode(expected.bytes)].joined(separator: "|")
        if let seen = quotePinsSeen[key], Date().timeIntervalSince(seen) < Self.quotePinLifetime { return true }
        let matches = try await pin(chain: chain, router: router, query: query) == expected
        quotePinsSeen[key] = matches ? Date() : nil
        return matches
    }

    static let quotePinLifetime: TimeInterval = 10 * 60

    static func agreedAddress(_ words: [String]) throws -> EVMAddress {
        guard Set(words).count == 1, let word = words.first,
              let bytes = Hex.decode(word.hasPrefix("0x") ? String(word.dropFirst(2)) : word), bytes.count == 32,
              bytes.prefix(12).allSatisfy({ $0 == 0 }), let address = EVMAddress(bytes: Array(bytes.suffix(20)))
        else { throw TradeStateError.sourcesDisagree("pin") }
        return address
    }

    // MARK: Simulacao

    /// A transferencia comum deste token perde valor no caminho (`TransferFeeProbe`)? Simulada em duas fontes, que tem de
    /// dizer o mesmo; nada e enviado, e nenhum endereco do dono entra (o detentor e o par do token com a moeda embrulhada,
    /// e os outros enderecos sao sorteados). `nil`: sem par, simulacao que falhou ou fontes que discordam; nada e afirmado.
    public func transferLosesAmount(chain: Chain, token: EVMAddress) async throws -> Bool? {
        try await transferProbe(chain: chain, token: token).loses
    }

    /// A sonda da rede existe na carteira (15/12/2026): o router v2 (`EVMSellSimulation.routers`) e duas fontes que
    /// simulam (`Endpoints.tradeSimulation`). Sem um dos dois, a sonda nunca responde nesta rede (Polygon, Avalanche, Linea).
    public static func transferProbeAvailable(on chain: Chain) -> Bool {
        EVMSellSimulation.router(on: chain) != nil && (Endpoints.tradeSimulation[chain.id]?.count ?? 0) >= 2
    }

    /// O mesmo, com o motivo quando nao responde (`TransferFeeProbe.Answer`, 15/12/2026): a rede sem a sonda e o token sem
    /// par v2 (as fontes concordam que o par e zero, ou o par tem tao pouco do token que a sonda nao mede) nao mudam tentando
    /// de novo. Erro de rede: lanca, como antes (quem pergunta trata como sem resposta).
    public func transferProbe(chain: Chain, token: EVMAddress) async throws -> TransferFeeProbe.Answer {
        guard Self.transferProbeAvailable(on: chain), let router = EVMSellSimulation.router(on: chain) else { return .unavailableOnNetwork }
        guard token != router.wrappedNative else { return .unanswered }
        // O par em duas fontes que concordam, como em `transferFee` (15/12/2026): uma fonte so podia apontar outro par.
        let pair: EVMAddress
        switch try await pairLookup(chain: chain, router: router, token: token) {
        case .found(let found): pair = found
        case .none: return .noPair
        case .disagree: return .unanswered
        }
        // O saldo do par em duas fontes (pentest de 15/12/2026, B6): uma fonte so podia dizer "quase nada no par" e o token
        // ficava "sem como conferir" (guardado). So as duas abaixo do minimo dizem `noPair`; uma de cada lado, sem resposta.
        let balances = try await collect(readProviders(chain), count: 2, what: "saldo do par") { provider in
            let text = try await self.rpc(provider, chain: chain, "eth_call",
                                          [.object(["to": Self.address(token), "data": Self.data(ERC20.balanceOf(owner: pair))]), .string("latest")],
                                          as: String.self)
            guard let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text) else { throw TradeStateError.badResponse("saldo do par") }
            return try ERC20.decodeUInt256(bytes)
        }.map(\.1)
        guard let answer = Self.probeAmount(balances) else { return .unanswered }
        guard let amount = answer else { return .noPair }
        func random() -> EVMAddress? {
            var generator = SystemRandomNumberGenerator()
            return EVMAddress(bytes: (0..<20).map { _ in UInt8.random(in: 0...255, using: &generator) })
        }
        guard let hop = random(), let receiver = random() else { return .unanswered }
        let calls = TransferFeeProbe.calls(token: token, holder: pair, amount: amount, hop: hop, feeTaker: OneInchProtocol.feeTaker,
                                           receiver: receiver)
        let readings = try await simulate(chain: chain, calls: calls).map { TransferFeeProbe.losesAmount($0, amount: amount) }
        guard readings.count >= 2, let first = readings.first, let answer = first, readings.allSatisfy({ $0 == answer }) else { return .unanswered }
        return TransferFeeProbe.Answer(answer)
    }

    /// O valor da sonda pelo saldo do par em duas fontes (pentest de 15/12/2026, B6): `.some(nil)`, as duas abaixo do minimo
    /// (sem par que sirva); `.some(valor)`, as duas acima (o milesimo do menor); nil, menos de duas respostas ou uma de cada
    /// lado (sem resposta, nada guardado).
    static func probeAmount(_ balances: [BigUInt]) -> BigUInt?? {
        guard balances.count >= 2 else { return nil }
        let amounts = balances.map { $0 / BigUInt(1_000) }
        if amounts.allSatisfy({ $0 < TransferFeeProbe.minimumAmount }) { return .some(nil) }
        guard amounts.allSatisfy({ $0 >= TransferFeeProbe.minimumAmount }), let lowest = amounts.min() else { return nil }
        return .some(lowest)
    }

    /// A taxa que o token cobra em cada transferencia, para a troca imediata (`TransferFeeProbe.feeCalls`): simulada em duas
    /// fontes, que tem de dizer o mesmo (`TransferFeeProbe.agreed`); nada e enviado e nenhum endereco do dono entra (quem
    /// manda e o par do token com a moeda embrulhada, os outros sao sorteados). `nil`: sem par na v2 da rede, simulacao
    /// que nao serviu ou fontes que discordam.
    public func transferFee(chain: Chain, token: EVMAddress) async throws -> TransferFeeReading? {
        guard let router = EVMSellSimulation.router(on: chain), token != router.wrappedNative else { return nil }
        // O par e o valor movido ficam guardados na sessao (item 7 de 08/12/2026): o par nao muda, e o valor so precisa caber
        // no saldo dele (se nao couber mais, a simulacao falha e nada e afirmado). A medida de novo no plano e so a simulacao.
        let key = chain.id + "|" + Hex.encode(token.bytes)
        let pair: EVMAddress, amount: BigUInt
        if let seen = feeProbeSetup[key], Date().timeIntervalSince(seen.at) < Self.feeProbeSetupLifetime, Date() >= seen.at {
            (pair, amount) = (seen.pair, seen.amount)
        } else {
            // O par em duas fontes que concordam (revisao final de 08/12/2026, M2): uma fonte so podia apontar outro par.
            guard let found = try await agreedPair(chain: chain, router: router, token: token) else { return nil }
            let held = try ERC20.decodeUInt256(try await call(chain: chain, to: token, data: ERC20.balanceOf(owner: found)))
            guard held / BigUInt(1_000) >= TransferFeeProbe.minimumAmount * BigUInt(8) else { return nil }
            (pair, amount) = (found, held / BigUInt(1_000))
            feeProbeSetup[key] = (found, held / BigUInt(1_000), Date())
        }
        var generator = SystemRandomNumberGenerator()
        func random() -> EVMAddress? { EVMAddress(bytes: (0..<20).map { _ in UInt8.random(in: 0...255, using: &generator) }) }
        guard let hop = random(), let receiver = random() else { return nil }
        let calls = TransferFeeProbe.feeCalls(token: token, pair: pair, amount: amount, hop: hop, receiver: receiver)
        // B6 (revisao final de 08/12/2026): a saida do par num bloco, as transferencias do intermediario no seguinte, como o
        // teste de venda: o token que barra compra e venda no mesmo bloco nao sai mais como venda barrada.
        let simulations = try await simulate(chain: chain, calls: calls, stateOverrides: nil, splitAt: TransferFeeProbe.secondBlockStart)
        return TransferFeeProbe.agreed(simulations.map { TransferFeeProbe.fees($0, amount: amount) })
    }

    /// O par v2 do token com a moeda embrulhada, lido em duas fontes que tem de concordar (`nil`: discordam, ou sem par).
    /// A sonda da taxa (`transferFee`) e a da ordem limite (`transferLosesAmount`) usam este (15/12/2026).
    func agreedPair(chain: Chain, router: EVMSellSimulation.Router, token: EVMAddress) async throws -> EVMAddress? {
        if case .found(let pair) = try await pairLookup(chain: chain, router: router, token: token) { return pair }
        return nil
    }

    /// A leitura do par com o motivo (15/12/2026): `none` so quando as duas fontes concordam no endereco zero.
    enum PairLookup: Equatable { case found(EVMAddress), none, disagree }

    func pairLookup(chain: Chain, router: EVMSellSimulation.Router, token: EVMAddress) async throws -> PairLookup {
        let pairWords = try await collect(readProviders(chain), count: 2, what: "par") { provider in
            try await self.rpc(provider, chain: chain, "eth_call",
                               [.object(["to": Self.address(router.factory), "data": Self.data(EVMSellSimulation.pairCall(router, token: token))]),
                                .string("latest")], as: String.self).lowercased()
        }
        return Self.pairLookup(pairWords.map(\.1))
    }

    static func pairLookup(_ words: [String]) -> PairLookup {
        guard words.count >= 2, Set(words).count == 1, let word = words.first,
              let bytes = Hex.decode(word.hasPrefix("0x") ? String(word.dropFirst(2)) : word), bytes.count == 32 else { return .disagree }
        if bytes.allSatisfy({ $0 == 0 }) { return .none }
        guard let found = EVMProxySlots.address(inWord: bytes) else { return .disagree }
        return .found(found)
    }

    /// `eth_simulateV1` das chamadas pedidas, em duas fontes distintas.
    public func simulate(chain: Chain, calls: [TradeSimulationRequest.Call]) async throws -> [TradeSimulation] {
        try await simulate(chain: chain, calls: calls, stateOverrides: nil)
    }

    /// A divisao inteira num bloco so, na ordem das pernas: o estado passa de uma chamada para
    /// a seguinte (`TradeSimulationSequence`).
    public func simulateSequence(_ legs: [TradeSimulationLeg]) async throws -> [TradeSimulation] {
        guard let chain = legs.first?.quote.intent.chain else { return [] }
        return try await simulate(chain: chain, calls: TradeSimulationSequence.calls(legs))
    }

    /// `stateOverrides` so existe para os testes ao vivo darem saldo a conta de teste; o
    /// app nunca passa (a simulacao tem de ver o estado real).
    ///
    /// `closes` (B1, revisao final de 08/12/2026): a conferencia de quem chama que tambem precisa de um par fechando (o
    /// recebido simulado da troca, `TradeSimulationReceipt.closes`). Enquanto nao fecha, mais um operador e perguntado, como
    /// no gas.
    func simulate(chain: Chain, calls: [TradeSimulationRequest.Call], stateOverrides: JSONValue?, splitAt: Int? = nil,
                  closes: (@Sendable ([TradeSimulation]) -> Bool)? = nil) async throws -> [TradeSimulation] {
        let providers = Endpoints.tradeSimulation[chain.id] ?? []
        guard providers.count >= 2 else { throw TradeStateError.simulationUnavailable }
        func encoded(_ part: ArraySlice<TradeSimulationRequest.Call>) -> JSONValue {
            .array(part.map { call in
                .object([
                    "from": Self.address(call.from), "to": Self.address(call.to),
                    "value": .string(call.value.hexString), "data": Self.data(call.data),
                ])
            })
        }
        // `splitAt`: as chamadas dali em diante num bloco seguinte (B6: o token que barra compra e venda no mesmo bloco).
        let cut = min(splitAt ?? calls.count, calls.count)
        var block: [String: JSONValue] = ["calls": encoded(calls[0..<cut])]
        if let stateOverrides { block["stateOverrides"] = stateOverrides }
        var blocks: [JSONValue] = [.object(block)]
        if cut < calls.count { blocks.append(.object(["calls": encoded(calls[cut...])])) }
        let payload: JSONValue = .object([
            "blockStateCalls": .array(blocks),
            "traceTransfers": .bool(true),
            "validation": .bool(false),
        ])
        let operators = Set(providers.map(\.operatorName)).count
        let ask: @Sendable (ProviderPool.Provider) async throws -> TradeSimulation = { provider in
            let result = try await self.rpc(provider, chain: chain, "eth_simulateV1", [payload, .string("latest")], as: JSONValue.self)
            return try Self.parseSimulation(result, source: provider.name, operators: operators)
        }
        var simulations = try await collect(providers, count: 2, what: "simulacao", ask).map(\.1)
        // O gas de cada chamada sai da maior de duas fontes que fecham entre si (`TradeSimulationCheck.agreedGas`). Enquanto
        // nenhum par fecha numa chamada, mais um operador e perguntado; sem mais operadores, as que ha seguem e a
        // conferencia recusa com erro de leitura (pentest final de 07/12/2026, A7).
        var wanted = 3
        while !(Self.gasCloses(simulations) && (closes?(simulations) ?? true)), wanted <= operators {
            guard let more = try? await collect(providers, count: wanted, what: "simulacao", ask) else { break }
            simulations = more.map(\.1)
            wanted += 1
        }
        return simulations
    }

    /// Em toda chamada, ha duas fontes com o gas fechando entre si. Simulacao com outra forma ou com chamada que falhou
    /// conta como fechada aqui: quem a recusa e a conferencia, pelo motivo dela.
    static func gasCloses(_ simulations: [TradeSimulation]) -> Bool {
        guard let count = simulations.first?.calls.count, simulations.allSatisfy({ $0.calls.count == count && $0.calls.allSatisfy(\.success) }) else {
            return true
        }
        let operators = simulations.map(\.operators).max() ?? 3
        return (0..<count).allSatisfy { index in TradeGasAgreement.agreed(simulations.map { $0.calls[index].gasUsed }, operators: operators) != nil }
    }

    static func parseSimulation(_ result: JSONValue, source: String, operators: Int = 3) throws -> TradeSimulation {
        // Um bloco ou varios (a sonda da taxa, B6): as chamadas de todos, na ordem.
        guard let blocks = result.arrayValue, !blocks.isEmpty else { throw TradeStateError.badResponse("simulacao") }
        var calls: [JSONValue] = []
        for block in blocks {
            guard let inBlock = block["calls"]?.arrayValue else { throw TradeStateError.badResponse("simulacao") }
            calls += inBlock
        }
        return TradeSimulation(source: source, calls: try calls.map { call in
            guard let status = call["status"]?.stringValue, let gas = call["gasUsed"]?.stringValue,
                  let gasUsed = BigUInt(hex: gas)?.uint64
            else { throw TradeStateError.badResponse("simulacao") }
            let logs = try (call["logs"]?.arrayValue ?? []).map { log -> TradeSimulatedLog in
                guard let address = log["address"]?.stringValue, let bytes = Hex.decode(String(address.dropFirst(2))),
                      let contract = EVMAddress(bytes: bytes), let data = log["data"]?.stringValue,
                      let raw = Hex.decode(String(data.dropFirst(2)))
                else { throw TradeStateError.badResponse("log") }
                let topics = (log["topics"]?.arrayValue ?? []).compactMap { $0.stringValue.flatMap { Hex.decode(String($0.dropFirst(2))) } }
                return TradeSimulatedLog(address: contract, topics: topics, data: raw)
            }
            let returned = call["returnData"]?.stringValue.flatMap { $0.hasPrefix("0x") ? Hex.decode(String($0.dropFirst(2))) : nil } ?? []
            return TradeSimulatedCall(success: status == "0x1", gasUsed: gasUsed, logs: logs, error: call["error"]?["message"]?.stringValue,
                                      returnData: returned)
        }, operators: operators)
    }

    // MARK: Parcelas L1

    /// Redes OP Stack: `getL1FeeUpperBound(tamanho)`, o maior de duas fontes.
    public func l1DataFee(chain: Chain, calldataSize: Int) async throws -> BigUInt? {
        guard EVMFeeProfile.for(chain)?.chargesL1DataFee == true else { return nil }
        let data = try Self.getL1FeeUpperBound.encodeCall([.uint(BigUInt(calldataSize + Self.transactionOverhead))])
        let answers = try await collect(readProviders(chain), count: 2, what: "taxa L1") { provider in
            try Self.hex(try await self.rpc(provider, chain: chain, "eth_call",
                                            [.object(["to": Self.address(Self.gasPriceOracle), "data": Self.data(data)]), .string("latest")],
                                            as: String.self))
        }
        return answers.map(\.1).max()
    }

    /// Arbitrum: a parcela L1 em unidades de gas (NodeInterface.gasEstimateL1Component).
    public func arbitrumL1Gas(chain: Chain, to: EVMAddress, data: [UInt8]) async throws -> UInt64 {
        guard chain.evmChainID == 42161 else { return 0 }
        let call = try Self.gasEstimateL1Component.encodeCall([.address(to), .bool(false), .bytes(data)])
        let answers = try await collect(readProviders(chain), count: 1, what: "gas L1") { provider in
            let text = try await self.rpc(provider, chain: chain, "eth_call",
                                          [.object(["to": Self.address(Self.nodeInterface), "data": Self.data(call)]), .string("latest")],
                                          as: String.self)
            guard let bytes = Hex.decode(String(text.dropFirst(2))),
                  let values = try? ABI.decode([.uint(64), .uint256, .uint256], from: bytes),
                  let gas = values.first?.uintValue?.uint64
            else { throw TradeStateError.badResponse("NodeInterface") }
            return gas
        }
        return answers.map(\.1).max() ?? 0
    }

    // MARK: Troca

    /// `allowance(dono, token, spender)` do Permit2: (uint160 valor, uint48 prazo, uint48 nonce).
    static let permit2AllowanceFunction = try! ABIFunction("allowance(address,address,address)")  // 927da105
    static let cowFilledAmountFunction = try! ABIFunction("filledAmount(bytes)")  // 2479fb6e

    /// O que o Permit2 ja permite ao router (Uniswap): o menor valor e o menor prazo de duas
    /// fontes. Ler a mais so faria o plano pular a permissao e a troca falhar na cadeia.
    public func permit2Allowance(chain: Chain, owner: EVMAddress, token: EVMAddress, spender: EVMAddress) async throws -> TradePermit2Allowance {
        let data = try Self.permit2AllowanceFunction.encodeCall([.address(owner), .address(token), .address(spender)])
        let floor = await inclusionFloor(chain, owner)
        let answers = try await collect(readProviders(chain), count: 2, what: "permit2") { provider in
            let block = try await self.requireFloor(provider, chain: chain, floor: floor)
            let text = try await self.rpc(provider, chain: chain, "eth_call",
                                          [.object(["to": Self.address(EIP712ValidatedMessage.permit2), "data": Self.data(data)]), block],
                                          as: String.self)
            guard let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text), bytes.count == 96 else {
                throw TradeStateError.badResponse("permit2")
            }
            return (BigUInt(bigEndian: Array(bytes[0..<32])), BigUInt(bigEndian: Array(bytes[32..<64])).uint64 ?? 0)
        }
        return TradePermit2Allowance(amount: answers.map(\.1.0).min() ?? 0, expiration: answers.map(\.1.1).min() ?? 0)
    }

    /// O `filledAmount(uid)` do GPv2Settlement: quanto da ordem a cadeia ja liquidou, ou o maximo
    /// depois do `invalidateOrder`. Duas fontes, e vale o menor: a ordem so deixa de valer quando as
    /// duas concordam (a ordem assinada que a CoW disse ter recusado, auditoria de 03/11/2026).
    public func cowFilledAmount(chain: Chain, uid: [UInt8]) async throws -> BigUInt {
        let data = try Self.cowFilledAmountFunction.encodeCall([.bytes(uid)])
        let answers = try await collect(readProviders(chain), count: 2, what: "filledAmount") { provider in
            let text = try await self.rpc(provider, chain: chain, "eth_call",
                                          [.object(["to": Self.address(CoWProtocol.settlement), "data": Self.data(data)]), .string("latest")],
                                          as: String.self)
            guard let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text), bytes.count == 32 else {
                throw TradeStateError.badResponse("filledAmount")
            }
            return BigUInt(bigEndian: bytes)
        }
        return answers.map(\.1).min() ?? 0
    }

    /// O tempo do ultimo bloco, em segundos, o menor de duas fontes: o contrato compara o `validTo` com ele,
    /// e nao com o relogio do aparelho, que pode estar adiantado (terceira passada da auditoria de 03/11/2026).
    public func latestBlockTimestamp(chain: Chain) async throws -> UInt64 {
        struct Block: Decodable, Sendable { let timestamp: String }
        let answers = try await collect(readProviders(chain), count: 2, what: "timestamp") { provider in
            let block = try await self.rpc(provider, chain: chain, "eth_getBlockByNumber", [.string("latest"), .bool(false)], as: Block.self)
            guard block.timestamp.hasPrefix("0x"), let seconds = UInt64(block.timestamp.dropFirst(2), radix: 16) else {
                throw TradeStateError.badResponse("timestamp")
            }
            return seconds
        }
        guard let lowest = answers.map(\.1).min() else { throw TradeStateError.badResponse("timestamp") }
        return lowest
    }

    /// O tempo do ultimo bloco, o MAIOR de duas fontes que concordam (ate `newestAgreement` de distancia; mais que isso, erro).
    /// So para a hora do aceite de um cancelamento fora da cadeia (pentest de 15/12/2026, A12): a prova conta a folga a partir
    /// dela, e a fonte atrasada encurtava a folga. Para prazo e vencimento, o menor (`latestBlockTimestamp`) continua.
    public func newestBlockTimestamp(chain: Chain) async throws -> UInt64 {
        struct Block: Decodable, Sendable { let timestamp: String }
        let answers = try await collect(readProviders(chain), count: 2, what: "timestamp") { provider in
            let block = try await self.rpc(provider, chain: chain, "eth_getBlockByNumber", [.string("latest"), .bool(false)], as: Block.self)
            guard block.timestamp.hasPrefix("0x"), let seconds = UInt64(block.timestamp.dropFirst(2), radix: 16) else {
                throw TradeStateError.badResponse("timestamp")
            }
            return seconds
        }
        return try Self.newest(answers.map(\.1))
    }

    /// A hora mais nova de duas fontes que concordam (`newestAgreement`); menos de duas, ou longe uma da outra, lanca.
    static func newest(_ times: [UInt64]) throws -> UInt64 {
        guard times.count >= 2, let lowest = times.min(), let highest = times.max() else { throw TradeStateError.notEnoughSources("timestamp") }
        guard highest - lowest <= Self.newestAgreement else { throw TradeStateError.sourcesDisagree("timestamp") }
        return highest
    }

    /// A distancia maxima, em segundos, entre as duas fontes do `newestBlockTimestamp`.
    public static let newestAgreement: UInt64 = 120

    /// Uma leitura `eth_call` do primeiro RPC da rede que responder. So para cotar (a
    /// Uniswap): o que decide o plano continua vindo de duas fontes e da simulacao.
    public func call(chain: Chain, to: EVMAddress, data: [UInt8]) async throws -> [UInt8] {
        let answers = try await collect(readProviders(chain), count: 1, what: "eth_call") { provider in
            let text = try await self.rpc(provider, chain: chain, "eth_call",
                                          [.object(["to": Self.address(to), "data": Self.data(data)]), .string("latest")], as: String.self)
            guard let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text) else { throw TradeStateError.badResponse("eth_call") }
            return bytes
        }
        return answers[0].1
    }

    /// Tudo o que `TradePlanner.planSwap` precisa para esta cotacao.
    public func read(for quote: ValidatedTradeQuote, localNextNonce: UInt64? = nil) async throws -> TradeChainState {
        let intent = quote.intent
        let chain = intent.chain
        async let routerCode = hasCode(chain: chain, quote.to)
        async let pinned = pin(chain: chain, router: quote.to, query: quote.pinQuery)
        let network: EVMNetworkState
        var tokenState: EVMTokenState?
        var permit2: TradePermit2Allowance?
        if Multicall3.isDeployed(on: chain) {
            // C1 (08/12/2026): por fonte, o nonce, as taxas e um `eth_call` ao Multicall3 com o bloco, o saldo nativo, o
            // saldo do token, a allowance e a permissao do Permit2, todos do mesmo bloco. As regras sao as de antes: duas
            // fontes de operadores distintos, o menor saldo e a menor allowance, o piso da prova de inclusao, e agora tambem
            // as duas a no maximo um minuto de cadeia uma da outra.
            let token = intent.sell.contract
            async let nonces = pendingNonces(chain: chain, owner: intent.owner)
            async let fees = fees(chain: chain, providers: readProviders(chain))
            async let tokenCode = codeIfToken(chain: chain, token)
            let readings = try await accountReadings(chain: chain, owner: intent.owner, token: token, spender: token == nil ? nil : quote.spender,
                                                     permit2Spender: quote.router.viaPermit2 && token != nil ? quote.to : nil)
            let (baseFee, tips) = try await fees
            network = EVMNetworkState(
                chain: chain, pendingNonces: try await nonces, localNextNonce: localNextNonce, baseFeePerGas: baseFee, priorityFees: tips,
                gasEstimate: 21_000, l1DataFee: nil, nativeBalance: readings.map(\.native).min() ?? 0, destinationHasCode: true
            )
            if let hasCode = try await tokenCode {
                tokenState = EVMTokenState(contractHasCode: hasCode, balance: readings.compactMap(\.token).min() ?? 0,
                                           allowance: readings.compactMap(\.allowance).min() ?? 0)
            }
            if quote.router.viaPermit2, token != nil {
                let grants = readings.compactMap(\.permit2)
                permit2 = TradePermit2Allowance(amount: grants.map(\.amount).min() ?? 0, expiration: grants.map(\.expiration).min() ?? 0)
            }
        } else {
            async let state = self.network(chain: chain, owner: intent.owner, localNextNonce: localNextNonce)
            if let token = intent.sell.contract {
                tokenState = try await self.token(chain: chain, token: token, owner: intent.owner, spender: quote.spender)
            }
            if quote.router.viaPermit2, let token = intent.sell.contract {
                permit2 = try await permit2Allowance(chain: chain, owner: intent.owner, token: token, spender: quote.to)
            }
            network = try await state
        }
        let request = TradePlanner.simulationRequest(for: quote, currentAllowance: tokenState?.allowance, permit2: permit2)
        // B1: o recebido de cada fonte sai do "latest" dela; sem par fechando em 10 bps, mais um operador e perguntado.
        async let simulations = simulate(chain: chain, calls: request.calls, stateOverrides: nil,
                                         closes: { TradeSimulationReceipt.closes($0, request: request, quote: quote) })
        var permit2L1: BigUInt?
        var permit2L1Gas: UInt64 = 0
        if let grant = TradePlanner.permit2Approval(for: quote, current: permit2), let grantData = try? grant.calldata() {
            permit2L1 = try await l1DataFee(chain: chain, calldataSize: grantData.count)
            if chain.evmChainID == 42161 {
                permit2L1Gas = try await arbitrumL1Gas(chain: chain, to: EIP712ValidatedMessage.permit2, data: grantData)
            }
        }
        let approveData = ERC20.approve(spender: quote.spender, amount: intent.amountIn)
        async let approveL1 = l1DataFee(chain: chain, calldataSize: approveData.count)
        async let swapL1 = l1DataFee(chain: chain, calldataSize: quote.data.count)
        var approveL1Gas: UInt64 = 0
        if let token = intent.sell.contract, chain.evmChainID == 42161 {
            approveL1Gas = try await arbitrumL1Gas(chain: chain, to: token, data: approveData)
        }
        let swapL1Gas = try await arbitrumL1Gas(chain: chain, to: quote.to, data: quote.data)
        return TradeChainState(
            network: network, sellToken: tokenState, routerHasCode: try await routerCode, routerPin: try await pinned,
            simulations: try await simulations, approveL1DataFee: try await approveL1, swapL1DataFee: try await swapL1,
            approveL1Gas: approveL1Gas, swapL1Gas: swapL1Gas,
            permit2: permit2, permit2L1DataFee: permit2L1, permit2L1Gas: permit2L1Gas
        )
    }

    // MARK: Ordem limite

    /// O estado de `CoWPlanner.planLimitOrder`. `openOrdersSellTotal` vem de
    /// `CoWClient.openSellTotal`, a API da CoW (a unica que conhece o livro de ordens).
    /// O saldo e o menor de duas fontes; a allowance ao VaultRelayer tem de ser a mesma
    /// nas duas (`agreedAllowance`).
    public func readCoW(intent: CoWLimitOrderIntent, openOrdersSellTotal: BigUInt = 0, localNextNonce: UInt64? = nil) async throws -> CoWChainState {
        // As leituras independentes ao mesmo tempo, esperadas na ordem de antes (`LimitStateCompose.cow`).
        try await readCoW(intent: intent, openTotal: { openOrdersSellTotal }, localNextNonce: localNextNonce)
    }

    /// O estado do cancelamento na cadeia de uma ordem da CoW: `invalidateOrder(uid)` no
    /// GPv2Settlement, com o gas medido da chamada exata e a taxa L1 dela.
    /// O gas do `invalidateOrder`, a taxa L1 e o estado da conta, lidos ao mesmo tempo:
    /// um depois do outro, cada um em duas fontes, deixavam o cancelamento varios
    /// segundos na tela de espera.
    public func readCancellation(chain: Chain, owner: EVMAddress, uid: [UInt8], localNextNonce: UInt64? = nil) async throws -> EVMNetworkState {
        let data = try CoWProtocol.invalidateOrderCall(uid: uid)
        async let gas = gasUsed(chain: chain, calls: [.init(from: owner, to: CoWProtocol.settlement, value: 0, data: data)])
        async let l1Gas = arbitrumL1Gas(chain: chain, to: CoWProtocol.settlement, data: data)
        async let l1Fee = l1DataFee(chain: chain, calldataSize: data.count)
        async let account = network(chain: chain, owner: owner, localNextNonce: localNextNonce, destinationHasCode: true)
        let base = try await account
        return EVMNetworkState(
            chain: base.chain, pendingNonces: base.pendingNonces, localNextNonce: base.localNextNonce, baseFeePerGas: base.baseFeePerGas,
            priorityFees: base.priorityFees, gasEstimate: (try await gas.first ?? 0) + (try await l1Gas), l1DataFee: try await l1Fee,
            nativeBalance: base.nativeBalance, destinationHasCode: true
        )
    }

    /// Gas de cada chamada: pela simulacao ou, sem ela, por `eth_estimateGas` chamada a chamada. Nos dois, a MAIOR de duas
    /// fontes de operadores distintos que fecham entre si (ate 20% uma da outra); sem par, mais um operador e perguntado, e
    /// sem par nenhum a leitura falha. Antes valia a menor de duas quaisquer, e uma fonte so dizendo pouco fazia a transacao
    /// reverter por falta de gas, com a taxa cobrada (pentest final de 07/12/2026, A7; o mesmo de `EVMReader.agreedGasEstimate`).
    /// Quem infla dentro da faixa sobe o limite em no maximo 20%; o plano soma os 20% de folga dele, sob os tetos de gas.
    func gasUsed(chain: Chain, calls: [TradeSimulationRequest.Call]) async throws -> [UInt64] {
        if (Endpoints.tradeSimulation[chain.id] ?? []).count >= 2 {
            let simulations = try await simulate(chain: chain, calls: calls)
            for simulation in simulations {
                guard simulation.calls.count == calls.count, simulation.calls.allSatisfy(\.success) else {
                    throw TradeStateError.badResponse("simulacao reverteu")
                }
            }
            return try calls.indices.map { index in
                // Com exatamente dois operadores de simulacao na rede, a faixa de 35% (`TradeGasAgreement`).
                guard let gas = TradeGasAgreement.agreed(simulations.map { $0.calls[index].gasUsed }, operators: simulations.map(\.operators).max() ?? 3) else {
                    throw TradeStateError.sourcesDisagree("gas da simulacao")
                }
                return gas
            }
        }
        let operators = Set(readProviders(chain).map(\.operatorName)).count
        var out = [UInt64]()
        for call in calls {
            let ask: @Sendable (ProviderPool.Provider) async throws -> UInt64 = { provider in
                let value = try Self.hex(try await self.rpc(provider, chain: chain, "eth_estimateGas", [.object([
                    "from": Self.address(call.from), "to": Self.address(call.to),
                    "value": .string(call.value.hexString), "data": Self.data(call.data),
                ])], as: String.self))
                guard let gas = value.uint64 else { throw TradeStateError.badResponse("estimateGas") }
                return gas
            }
            var estimates = try await collect(readProviders(chain), count: 2, what: "estimateGas", ask).map(\.1)
            var wanted = 3
            while EVMReader.agreedGasEstimate(estimates) == nil, wanted <= operators {
                guard let more = try? await collect(readProviders(chain), count: wanted, what: "estimateGas", ask) else { break }
                estimates = more.map(\.1)
                wanted += 1
            }
            guard let gas = EVMReader.agreedGasEstimate(estimates) else { throw TradeStateError.sourcesDisagree("estimateGas") }
            out.append(gas)
        }
        return out
    }
}

extension TradeWire {
    /// `deposit()` do token embrulhado.
    static func depositCall() throws -> [UInt8] {
        try ABIFunction("deposit()").selector
    }
}
