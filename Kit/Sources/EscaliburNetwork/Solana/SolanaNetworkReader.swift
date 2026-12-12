import EscaliburChains
import EscaliburCore
import Foundation

/// Leitura do estado da Solana que os planejadores precisam, so dados publicos.
///
/// O que decide para onde o dinheiro vai, quanto sai ou ate quando a transacao vale vem de dois
/// RPCs de donos diferentes concordando (docs/seguranca.md §5.5): as tabelas de enderecos, que
/// trocariam o destino de uma troca sem mudar um byte da mensagem, o destino de um envio, a conta
/// de token dele e o mint (casas e extensoes), o estado do plano (o prazo do blockhash, o saldo,
/// o aluguel minimo e a prioridade, `networkState`) e o nonce duravel da Escalibur Cold. A
/// simulacao da troca tambem roda em dois, e o estado das contas vigiadas dela vem de dois, com o maior saldo. O que
/// sobra num provedor so (a simulacao que mede o consumo de um envio simples) passa pelo `ProviderPool`.
/// Consulta endereco por endereco; nada de chave, frase ou caminho passa por aqui.
public actor SolanaNetworkReader {
    public static let shared = SolanaNetworkReader()

    /// Blockhash com mais folga que isto ate vencer indica altura de bloco errada
    /// (o blockhash vale ~150 blocos).
    static let maxBlockhashWindow: UInt64 = 300

    let client: HTTPClient
    let pool: ProviderPool
    /// A cancela do operador de cota baixa, a mesma do `SolanaBroadcaster` que usa este leitor.
    public nonisolated let gate: SolanaQuotaGate

    public init(client: HTTPClient = .shared, providers: [ProviderPool.Provider] = Endpoints.solana, gate: SolanaQuotaGate = .shared) {
        self.client = client
        self.pool = ProviderPool(providers, draws: client.drawsProviders)
        self.gate = gate
    }

    // MARK: Chamadas

    func call<T: Decodable & Sendable>(_ method: String, _ params: [JSONValue], as type: T.Type = T.self) async throws -> T {
        let client = self.client
        return try await pool.first { provider in
            try await SolanaRPC.call(provider.baseURL, method, params, as: T.self, client: client)
        }
    }

    func accountInfo(_ address: SolanaPublicKey, encoding: String = "jsonParsed") async throws -> RPCAccount? {
        let result: RPCContextualOptional<RPCAccount> = try await call(
            "getAccountInfo", [.string(address.base58), .object(["encoding": .string(encoding), "commitment": .string("confirmed")])]
        )
        return result.value
    }

    // MARK: Estado para uma transacao

    /// Um blockhash acabado de sair vale 150 blocos: o prazo dele menos a altura que OUTRO dono ve agora tem de cair nesta
    /// faixa. Abaixo de 100, o prazo veio encurtado (ou o blockhash e velho); acima de 300, esticado.
    static let freshWindow: ClosedRange<UInt64> = 100...300

    /// O que um provedor diz do estado para um plano.
    struct StateReading: Sendable {
        let hash: RPCBlockhash
        /// O `context.slot` da resposta que trouxe o blockhash: ele ja existia nesse slot (`blockhashValidity`).
        var slot: UInt64 = 0
        let height: UInt64
        let lamports: UInt64
        let rent: UInt64
        let priorityFee: UInt64
    }

    /// Blockhash e `lastValidBlockHeight`, altura de bloco, saldo, rent minimo de
    /// uma conta vazia e o preco de prioridade (percentil 50 a 75 de
    /// `getRecentPrioritizationFees` sobre as contas gravaveis).
    ///
    /// Tudo em dois provedores de donos diferentes (pentest final, A1 e A8). Um so decidia o prazo da transacao: com o
    /// `lastValidBlockHeight` e a altura dele deslocados uns 300 blocos para baixo, o acompanhamento dizia "venceu, pode
    /// enviar de novo" com a primeira ainda podendo entrar, e a Solana nao tem numero de sequencia que segure o segundo
    /// envio. Agora o prazo do blockhash e conferido contra a altura que o OUTRO dono ve (`freshWindow`); fora da faixa, o
    /// plano e recusado. Do que varia de um bloco para outro vale o lado que so pode fazer o plano recusar ou pedir menos:
    /// a maior altura, o menor saldo, o maior aluguel minimo e a maior prioridade (que o planejador limita no teto
    /// compilado de `SolanaLimits`).
    ///
    /// A altura de cada provedor vem de `getEpochInfo` do MESMO no que deu o blockhash dele, e a janela e
    /// conferida: em 26/09/2026 um dos provedores publicos devolvia o slot no lugar
    /// da altura em `getBlockHeight` com `commitment`, o que faria todo blockhash
    /// parecer vencido (ou, ao contrario, eterno).
    public func networkState(
        owner: SolanaPublicKey, writableAccounts: [SolanaPublicKey] = [], feePercentile: Int = 75, simulatedComputeUnits: UInt32? = nil
    ) async throws -> SolanaNetworkState {
        let fetchedAt = Date()
        let client = self.client
        let accounts = Array(Set([owner] + writableAccounts).map(\.base58).sorted().prefix(128))
        let confirmed: JSONValue = .object(["commitment": .string("confirmed")])
        let reading = try await onTwo({ provider in
            let url = provider.baseURL
            async let latest: RPCContextual<RPCBlockhash> = SolanaRPC.call(url, "getLatestBlockhash", [confirmed], client: client)
            async let epoch: RPCEpochInfo = SolanaRPC.call(url, "getEpochInfo", [confirmed], client: client)
            // A conta do dono com o programa dono dela, e nao so o saldo: conta entregue a
            // um programa nao paga taxa, e a simulacao so diria "InvalidAccountForFee".
            async let ownerAccount: RPCContextualOptional<RPCAccount> = SolanaRPC.call(
                url, "getAccountInfo", [.string(owner.base58), .object(["encoding": .string("base64"), "commitment": .string("confirmed")])],
                client: client
            )
            async let rent: UInt64 = SolanaRPC.call(url, "getMinimumBalanceForRentExemption", [.number(0)], client: client)
            async let fees: [RPCPrioritizationFee] = SolanaRPC.call(
                url, "getRecentPrioritizationFees", [.array(accounts.map { .string($0) })], client: client
            )
            let answer = try await latest
            let hash = answer.value
            let height = try await epoch.blockHeight
            try Self.checkWindow(lastValid: hash.lastValidBlockHeight, current: height)
            let account = try await ownerAccount.value
            if let account, account.owner != SolanaAccountParser.systemProgram {
                throw SolanaAccountParseError.ownerAssignedToProgram
            }
            return StateReading(
                hash: hash, slot: answer.context.slot, height: height, lamports: account?.lamports ?? 0, rent: try await rent,
                priorityFee: SolanaAccountParser.priorityFee((try await fees).map(\.prioritizationFee), percentile: feePercentile)
            )
        }, merge: Self.mergeState)
        noteReadSlot(reading.hash.blockhash, slot: reading.slot)
        return SolanaNetworkState(
            recentBlockhash: try SolanaBlockhash(base58: reading.hash.blockhash), lastValidBlockHeight: reading.hash.lastValidBlockHeight,
            currentBlockHeight: reading.height, fetchedAt: fetchedAt, balance: BigUInt(reading.lamports),
            rentExemptMinimum: BigUInt(reading.rent), suggestedComputeUnitPrice: reading.priorityFee,
            simulatedComputeUnits: simulatedComputeUnits
        )
    }

    /// As leituras de dois donos viram um estado. O blockhash e o prazo sao os do primeiro, e o prazo tem de caber na
    /// altura do segundo (`checkSecondWindow`); o resto, o lado prudente de cada numero.
    static func mergeState(_ a: StateReading, _ b: StateReading) throws -> StateReading {
        try checkSecondWindow(lastValid: a.hash.lastValidBlockHeight, other: b.height)
        // O slot da leitura: o maior dos dois. O blockhash e o do primeiro, e ja existia no slot que ele disse; o maior so
        // atrasa o "venceu" (`blockhashValidity` so aceita o `false` de um estado finalizado que ja passou dele).
        return StateReading(
            hash: a.hash, slot: max(a.slot, b.slot), height: max(a.height, b.height), lamports: min(a.lamports, b.lamports), rent: max(a.rent, b.rent),
            priorityFee: max(a.priorityFee, b.priorityFee)
        )
    }

    /// O slot em que cada blockhash de um plano foi lido (`context.slot` do `getLatestBlockhash`), so em memoria, como o
    /// livro dos envios (`SolanaTransferBook`), que o copia para o registro de cada transmissao.
    private var readSlots: [String: UInt64] = [:]
    private var readSlotOrder: [String] = []
    static let readSlotCapacity = 64

    func noteReadSlot(_ blockhash: String, slot: UInt64) {
        if let known = readSlots[blockhash] {
            readSlots[blockhash] = max(known, slot)
            return
        }
        readSlots[blockhash] = slot
        readSlotOrder.append(blockhash)
        if readSlotOrder.count > Self.readSlotCapacity { readSlots[readSlotOrder.removeFirst()] = nil }
    }

    /// O slot em que este blockhash foi lido para um plano deste processo, ou nil (o plano nao saiu deste leitor).
    public func readSlot(of blockhash: SolanaBlockhash) -> UInt64? { readSlots[blockhash.base58] }

    static func checkWindow(lastValid: UInt64, current: UInt64) throws {
        guard current <= lastValid, lastValid - current <= maxBlockhashWindow else {
            throw SolanaInconsistentResponse(reason: "altura de bloco fora da janela do blockhash")
        }
    }

    /// O prazo do blockhash de um dono contra a altura de bloco de outro.
    static func checkSecondWindow(lastValid: UInt64, other: UInt64) throws {
        guard other <= lastValid, freshWindow.contains(lastValid - other) else {
            throw SolanaInconsistentResponse(reason: "prazo do blockhash nao confere com a altura de outro provedor")
        }
    }

    /// Altura de bloco atual (para saber se um blockhash ja venceu).
    public func blockHeight() async throws -> UInt64 {
        let epoch: RPCEpochInfo = try await call("getEpochInfo", [.object(["commitment": .string("confirmed")])])
        return epoch.blockHeight
    }

    /// A altura finalizada em dois provedores diferentes (`getEpochInfo` finalizado, a
    /// mesma leitura que da a altura do blockhash). Para decidir que uma transacao venceu:
    /// uma fonte so, ou uma altura so confirmada, nao basta (auditoria 2, M4).
    public func finalizedBlockHeights() async throws -> [UInt64] {
        let client = self.client
        var heights = [UInt64]()
        for provider in pool.consensusOrder(await pool.available()) where heights.count < 2 {
            do {
                let epoch: RPCEpochInfo = try await SolanaRPC.call(
                    provider.baseURL, "getEpochInfo", [.object(["commitment": .string("finalized")])], client: client
                )
                heights.append(epoch.blockHeight)
            } catch {
                await pool.reportFailure(provider)
            }
        }
        guard heights.count == 2 else { throw ConsensusFailure(answers: heights.count) }
        return heights
    }

    /// O blockhash ainda vale? `isBlockhashValid` no estado finalizado de todos os donos, uma resposta por dono, na ordem
    /// sorteada, e pelo menos tres (ou todos os donos da lista, se forem menos), o mesmo piso do historico
    /// (`SolanaBroadcaster.historyStatuses`): a prova do "venceu" pede os tres donos, e com dois o par fixo fechava sozinho
    /// (revisao de 08/12/2026, M1). E a prova de que a transacao venceu que nao depende do prazo guardado no plano (pentest
    /// final, A1): o blockhash sai dos bytes assinados. Quem chama so conclui "venceu" com todas as respostas dizendo `false`.
    ///
    /// O `false` do estado finalizado NAO e definitivo sozinho: o blockhash lido ha pouco em `confirmed` ainda nao chegou
    /// ao estado finalizado do no, que responde `false` antes de responder `true` (e so depois `false` de vez). Por isso o
    /// `false` so conta, e so fica guardado, quando o `context.slot` da resposta e maior que `readSlot`, o slot em que o
    /// blockhash foi lido para o plano: o estado finalizado ja passou do slot em que ele existia e nao o tem mais. `false`
    /// com slot menor ou igual, ou sem `readSlot` (o plano nao saiu deste leitor), e "sem resposta": aquele dono nao entra
    /// na conta e o veredito fica pendente. O `true` conta sempre.
    ///
    /// Pergunta tambem a quem esta no banco do disjuntor, e o operador de cota baixa passa pela cancela
    /// (`SolanaQuotaGate`), como em `SolanaBroadcaster.historyStatuses`.
    public func blockhashValidity(_ blockhash: SolanaBlockhash, readSlot: UInt64?) async throws -> [Bool] {
        let client = self.client
        var answers = [Bool]()
        var asked = Set<String>()
        let operators = Set(pool.providers.map(\.operatorName)).count
        for provider in await pool.everyone() where !asked.contains(provider.operatorName) {
            guard !Task.isCancelled else { throw CancellationError() }
            let key = "blockhash|" + blockhash.base58
            if provider.lowQuota {
                switch await gate.turn(provider, key: key) {
                case .cached(let data):
                    // So o `false` aceito fica guardado; outra coisa ali nao e resposta.
                    if data == Data([0]) {
                        answers.append(false)
                        asked.insert(provider.operatorName)
                    }
                    continue
                case .wait: continue
                case .go: break
                }
            }
            do {
                let result: RPCContextual<Bool> = try await SolanaRPC.call(
                    provider.baseURL, "isBlockhashValid", [.string(blockhash.base58), .object(["commitment": .string("finalized")])], client: client
                )
                await pool.reportSuccess(provider)
                guard result.value || Self.settledInvalid(answerSlot: result.context.slot, readSlot: readSlot) else { continue }
                answers.append(result.value)
                asked.insert(provider.operatorName)
                // So o `false` de um estado finalizado que ja passou do slot da leitura fica guardado: dali em diante o
                // blockhash nao volta a valer naquele no. O `false` de antes disso ainda vira `true`.
                if provider.lowQuota, !result.value { await gate.answered(provider, key: key, data: Data([0])) }
            } catch {
                if provider.lowQuota { await gate.failed(provider, error: error) }
                await pool.reportFailure(provider, error: error)
            }
        }
        guard answers.count >= min(3, max(2, operators)) else { throw ConsensusFailure(answers: answers.count) }
        return answers
    }

    /// O `false` do `isBlockhashValid` finalizado vale como "nao volta a valer"? So com o estado finalizado da resposta
    /// alem do slot em que o blockhash foi lido. Sem o slot da leitura, nunca.
    static func settledInvalid(answerSlot: UInt64, readSlot: UInt64?) -> Bool {
        guard let readSlot else { return false }
        return answerSlot > readSlot
    }

    /// O que um provedor diz da conta de nonce: o estado, ou o problema dela (que e resposta, e nao falha do provedor).
    enum NonceReading: Sendable, Equatable {
        case state(SolanaEscaliburNonce)
        case problem(SolanaDurableNonce.Problem)
    }

    /// A conta de nonce da Escalibur desta carteira (Escalibur Cold): ainda nao criada, ou pronta com o valor do nonce (o
    /// "blockhash" do proximo envio). Conta de outro programa, com outra autoridade, ou com SOL sem ser conta de nonce:
    /// `SolanaDurableNonce.Problem`, e nada e montado.
    ///
    /// Dois provedores de donos diferentes de acordo (pentest final, A8). Um valor errado so faria a rede recusar a
    /// transacao, mas o registro dos envios sem resposta decide por este valor se o envio da fria ainda pode entrar
    /// (`SolanaTransfers.nonceLookup`), e ali um provedor so nao decide. Os dois discordando (um envio entrou entre as duas
    /// leituras, ou um deles mente): erro, e quem chama le de novo.
    public func escaliburNonce(owner: SolanaPublicKey) async throws -> SolanaEscaliburNonce {
        let address = SolanaDurableNonce.address(owner: owner)
        let client = self.client
        let reading = try await onTwo({ provider in
            let result: RPCContextualOptional<RPCAccount> = try await SolanaRPC.call(
                provider.baseURL, "getAccountInfo",
                [.string(address.base58), .object(["encoding": .string("base64"), "commitment": .string("confirmed")])], client: client
            )
            return Self.nonceReading(result.value, owner: owner)
        }, merge: Self.mergeNonce)
        switch reading {
        case .state(let state): return state
        case .problem(let problem): throw problem
        }
    }

    static func nonceReading(_ account: RPCAccount?, owner: SolanaPublicKey) -> NonceReading {
        guard let account else { return .state(.missing) }
        guard account.owner == SolanaAccountParser.systemProgram, !account.executable, case .encoded(let data) = account.data else {
            return .problem(.occupied)
        }
        // So SOL recebido, sem dados: o "Preparar" aloca a conta ali (`prepareOccupiedInstructions`).
        if data.isEmpty { return .state(.funded(lamports: account.lamports)) }
        guard data.count == Int(SolanaDurableNonce.accountSize) else { return .problem(.occupied) }
        do {
            return .state(.ready(try SolanaDurableNonce.state(data, owner: owner).nonce))
        } catch let problem as SolanaDurableNonce.Problem {
            return .problem(problem)
        } catch {
            return .problem(.malformed)
        }
    }

    /// As duas leituras da conta de nonce: iguais. So o saldo do endereco ainda sem dados pode diferir de um bloco para
    /// outro, e vale o menor (o "Preparar" completa mais, nunca menos).
    static func mergeNonce(_ a: NonceReading, _ b: NonceReading) throws -> NonceReading {
        if case .state(.funded(let x)) = a, case .state(.funded(let y)) = b { return .state(.funded(lamports: min(x, y))) }
        guard a == b else { throw SolanaInconsistentResponse(reason: "conta de nonce diferente nos dois provedores") }
        return a
    }

    /// O minimo isento de aluguel em dois provedores diferentes, um valor de cada (o deposito do "Preparar a Solana").
    public func rentExemptMinimums(dataSize: Int) async throws -> [BigUInt] {
        let client = self.client
        var values = [BigUInt]()
        for provider in pool.consensusOrder(await pool.available()) where values.count < 2 {
            do {
                let value: UInt64 = try await SolanaRPC.call(provider.baseURL, "getMinimumBalanceForRentExemption", [.number(Double(dataSize))], client: client)
                values.append(BigUInt(value))
            } catch {
                await pool.reportFailure(provider)
            }
        }
        guard values.count == 2 else { throw ConsensusFailure(answers: values.count) }
        return values
    }

    /// O minimo isento de aluguel de uma conta com `dataSize` bytes: o maior de dois provedores diferentes (pentest final,
    /// A8). O maior so pode fazer o plano pedir mais SOL ou recusar; um provedor so, dizendo menos, montava a criacao de
    /// conta que a rede recusa.
    public func rentExemptMinimum(dataSize: Int) async throws -> BigUInt {
        guard let high = try await rentExemptMinimums(dataSize: dataSize).max() else { throw ConsensusFailure(answers: 0) }
        return high
    }

    // MARK: Simulacao

    /// `simulateTransaction` da mensagem, sem assinatura (`sigVerify: false`) e com o
    /// blockhash trocado pelo no (`replaceRecentBlockhash`), pedindo o estado final
    /// de `accounts`.
    public func simulate(_ message: SolanaMessage, accounts: [SolanaPublicKey] = []) async throws -> SolanaSimulationOutcome {
        try await simulate(base64: SolanaSimulationEncoding.unsignedTransactionBase64(message), accounts: accounts)
    }

    public func simulate(base64 transaction: String, accounts: [SolanaPublicKey]) async throws -> SolanaSimulationOutcome {
        let result: RPCContextual<RPCSimulation> = try await call("simulateTransaction", Self.simulationParams(transaction, accounts: accounts))
        return try Self.outcome(result.value, accounts: accounts)
    }

    /// A simulacao da troca em dois provedores diferentes, em paralelo, cada resultado
    /// com o nome de quem simulou. O planejador so segue com as duas confirmando o efeito
    /// (`SolanaSwapPlanner.plan`): o estado final das contas e o que confere o que a rota
    /// faz, e um RPC so que mentisse esse estado aprovaria sozinho a troca que drena a
    /// conta (auditoria de 16/10/2026, B1).
    public func simulateOnTwo(_ message: SolanaMessage, accounts: [SolanaPublicKey]) async throws -> [SolanaSimulationOutcome] {
        try await simulateOnTwo(base64: SolanaSimulationEncoding.unsignedTransactionBase64(message), accounts: accounts)
    }

    public func simulateOnTwo(base64 transaction: String, accounts: [SolanaPublicKey]) async throws -> [SolanaSimulationOutcome] {
        let params = Self.simulationParams(transaction, accounts: accounts)
        let client = self.client
        return try await Quorum.collect(await pool.available(), pool: pool, count: 2) { provider in
            let result: RPCContextual<RPCSimulation> = try await SolanaRPC.call(provider.baseURL, "simulateTransaction", params, client: client)
            return try Self.outcome(result.value, accounts: accounts, source: provider.name)
        }.map(\.value)
    }

    static func simulationParams(_ transaction: String, accounts: [SolanaPublicKey]) -> [JSONValue] {
        var config: [String: JSONValue] = [
            "encoding": .string("base64"), "sigVerify": .bool(false), "replaceRecentBlockhash": .bool(true),
            "commitment": .string("confirmed"),
        ]
        if !accounts.isEmpty {
            config["accounts"] = .object(["encoding": .string("base64"), "addresses": .array(accounts.map { .string($0.base58) })])
        }
        return [.string(transaction), .object(config)]
    }

    static func outcome(_ value: RPCSimulation, accounts: [SolanaPublicKey], source: String = "") throws -> SolanaSimulationOutcome {
        var snapshots = [SolanaAccountSnapshot]()
        if !accounts.isEmpty {
            let returned = value.accounts ?? []
            guard returned.count == accounts.count else { throw SolanaInconsistentResponse(reason: "simulacao devolveu contas a menos") }
            for (address, account) in zip(accounts, returned) {
                guard let account else { snapshots.append(.missing(address)); continue }
                guard let bytes = account.data.bytes else { throw SolanaInconsistentResponse(reason: "conta simulada sem base64") }
                snapshots.append(SolanaAccountSnapshot.parse(
                    address: address, lamports: account.lamports, programOwner: try SolanaAccountParser.key(account.owner), data: bytes
                ))
            }
        }
        let error = value.err.flatMap { $0.isNull ? nil : $0.compactText }
        return SolanaSimulationOutcome(error: error, unitsConsumed: value.unitsConsumed, accounts: snapshots, logs: value.logs ?? [], source: source)
    }

    /// Consumo simulado * 1,1, o valor que `SolanaNetworkState.simulatedComputeUnits` espera.
    public func simulatedComputeUnits(for message: SolanaMessage) async throws -> UInt32 {
        let outcome = try await simulate(message)
        guard outcome.succeeded else { throw SolanaSimulationFailure(error: outcome.error ?? "", logs: outcome.logs) }
        guard let units = outcome.suggestedComputeUnitLimit else { throw SolanaInconsistentResponse(reason: "simulacao sem consumo") }
        return units
    }

    /// O estado atual de contas (lamports, dono, token), em base64.
    public func snapshots(_ addresses: [SolanaPublicKey]) async throws -> [SolanaAccountSnapshot] {
        guard !addresses.isEmpty else { return [] }
        let result: RPCContextual<[RPCAccount?]> = try await call(
            "getMultipleAccounts", [.array(addresses.map { .string($0.base58) }), .object(["encoding": .string("base64"), "commitment": .string("confirmed")])]
        )
        guard result.value.count == addresses.count else { throw SolanaInconsistentResponse(reason: "contas a menos") }
        return try zip(addresses, result.value).map { address, account in
            guard let account else { return .missing(address) }
            guard let bytes = account.data.bytes else { throw SolanaInconsistentResponse(reason: "conta sem base64") }
            return SolanaAccountSnapshot.parse(address: address, lamports: account.lamports, programOwner: try SolanaAccountParser.key(account.owner), data: bytes)
        }
    }

    // MARK: Contas gravaveis da rota

    /// Quantos bytes de cada conta gravavel da rota sao lidos: os 165 do layout base de uma conta de token (mint em 0..32,
    /// dono em 32..64, saldo em 64..72), que o Token-2022 mantem, mais o byte 165, o tipo da conta no Token-2022 com
    /// extensoes (2 = conta de token, 1 = mint). Com ele o instantaneo sai igual ao lido da conta inteira
    /// (`SolanaAccountSnapshot.parse`); com 165 secos, um mint do Token-2022 com extensoes pareceria conta de token.
    static let routeAccountSlice = 166
    /// O teto de enderecos do `getMultipleAccounts`.
    static let multipleAccountsLimit = 100

    /// O estado de ANTES das contas que a instrucao da rota pode gravar (pentest final, S1): `getMultipleAccounts` com
    /// `dataSlice` de `routeAccountSlice` bytes, em dois provedores de donos diferentes de acordo. O planejador recusa a
    /// rota que grava numa conta de token que hoje e do dono e nao e a vendida, a comprada nem uma vigiada
    /// (`SolanaSwapPlanner.checkRouteAccounts`). O fatiamento segura o tamanho da resposta: uma conta de pool tem
    /// megabytes, e aqui cada uma custa umas 300 letras (100 contas, uns 40 KB).
    ///
    /// De acordo: a mesma existencia, o mesmo programa dono, o mesmo mint e o mesmo dono de token em cada conta. Saldo e
    /// lamports mudam de um bloco para outro num pool e nao entram na comparacao. Discordando, ou sem dois respondendo,
    /// erro: nada e montado.
    public func routeAccounts(_ addresses: [SolanaPublicKey]) async throws -> [SolanaAccountSnapshot] {
        var seen = Set<SolanaPublicKey>()
        let unique = addresses.filter { seen.insert($0).inserted }
        guard !unique.isEmpty else { return [] }
        let client = self.client
        return try await onTwo({ provider in try await Self.slicedSnapshots(unique, at: provider, client: client) }, merge: Self.mergeRouteAccounts)
    }

    /// O que um provedor diz de `addresses`, na fatia de `routeAccountSlice` bytes.
    static func slicedSnapshots(_ addresses: [SolanaPublicKey], at provider: ProviderPool.Provider, client: HTTPClient) async throws -> [SolanaAccountSnapshot] {
        var all = [SolanaAccountSnapshot]()
        var rest = addresses[...]
        while !rest.isEmpty {
            let chunk = Array(rest.prefix(multipleAccountsLimit))
            rest = rest.dropFirst(chunk.count)
            let result: RPCContextual<[RPCAccount?]> = try await SolanaRPC.call(
                provider.baseURL, "getMultipleAccounts", routeAccountsParams(chunk), client: client
            )
            guard result.value.count == chunk.count else { throw SolanaInconsistentResponse(reason: "contas a menos") }
            for (address, account) in zip(chunk, result.value) {
                guard let account else { all.append(.missing(address)); continue }
                guard let bytes = account.data.bytes, bytes.count <= routeAccountSlice else {
                    throw SolanaInconsistentResponse(reason: "conta fora do fatiamento pedido")
                }
                all.append(SolanaAccountSnapshot.parse(
                    address: address, lamports: account.lamports, programOwner: try SolanaAccountParser.key(account.owner), data: bytes
                ))
            }
        }
        return all
    }

    /// As contas vigiadas da troca (as contas de token do dono nos mints da lista, fora os dois lados), em dois provedores
    /// de donos diferentes de acordo na existencia, no programa, no mint e no dono, com o MAIOR saldo dos dois como o saldo
    /// de antes (revisao de 08/12/2026). A conta vigiada que ja existia e a excecao de `checkRouteAccounts` (a rota pode
    /// grava-la), coberta pela simulacao, que confere que o saldo nao cai abaixo do de antes. Com o saldo de antes vindo de
    /// um provedor so, esse provedor dizia 0 para a conta de USDT do dono e a rota que a esvaziasse passava na conferencia.
    public func guardedSnapshots(_ addresses: [SolanaPublicKey]) async throws -> [SolanaAccountSnapshot] {
        guard !addresses.isEmpty else { return [] }
        let client = self.client
        return try await onTwo({ provider in try await Self.slicedSnapshots(addresses, at: provider, client: client) }, merge: Self.mergeGuarded)
    }

    static func mergeGuarded(_ a: [SolanaAccountSnapshot], _ b: [SolanaAccountSnapshot]) throws -> [SolanaAccountSnapshot] {
        _ = try mergeRouteAccounts(a, b)
        return zip(a, b).map { x, y in
            guard let held = [x.tokenAmount, y.tokenAmount].compactMap({ $0 }).max() else { return x }
            return SolanaAccountSnapshot(
                address: x.address, exists: x.exists, lamports: max(x.lamports, y.lamports), programOwner: x.programOwner,
                tokenMint: x.tokenMint, tokenOwner: x.tokenOwner, tokenAmount: held
            )
        }
    }

    static func routeAccountsParams(_ addresses: [SolanaPublicKey]) -> [JSONValue] {
        [
            .array(addresses.map { .string($0.base58) }),
            .object([
                "encoding": .string("base64"), "commitment": .string("confirmed"),
                "dataSlice": .object(["offset": .number(0), "length": .number(Double(routeAccountSlice))]),
            ]),
        ]
    }

    static func mergeRouteAccounts(_ a: [SolanaAccountSnapshot], _ b: [SolanaAccountSnapshot]) throws -> [SolanaAccountSnapshot] {
        guard a.count == b.count else { throw SolanaInconsistentResponse(reason: "contas da rota diferentes nos dois provedores") }
        for (x, y) in zip(a, b) {
            guard x.address == y.address, x.exists == y.exists, x.programOwner == y.programOwner, x.tokenMint == y.tokenMint,
                  x.tokenOwner == y.tokenOwner
            else { throw SolanaInconsistentResponse(reason: "contas da rota diferentes nos dois provedores") }
        }
        return a
    }

    // MARK: Destino e tokens

    /// A mesma leitura em dois provedores diferentes, juntadas por `merge`, que recusa o
    /// que nao concorda. O destino de um envio e o mint de uma troca decidem para onde o
    /// dinheiro vai e quantas casas ele tem: um provedor so nao decide (auditoria 2, B3).
    ///
    /// Os dois discordando, o terceiro dono desempata (revisao de 08/12/2026, B6): vale o par que concordar com ele, e sem
    /// par de acordo, a recusa de antes. Com a recusa seca, um dos dois mentindo negava o servico para sempre (o par e
    /// quase fixo: o operador de cota baixa vai por ultimo). O terceiro e perguntado tambem se estiver no banco do
    /// disjuntor, e o de cota baixa passa pela cancela (`SolanaQuotaGate`); sem vez, a recusa. Continua valendo que um so
    /// nao decide: toda resposta aceita tem dois donos atras.
    func onTwo<T: Sendable>(
        _ read: @escaping @Sendable (ProviderPool.Provider) async throws -> T, merge: (T, T) throws -> T
    ) async throws -> T {
        var answers = [T]()
        var operators = Set<String>()
        // Os dois donos sorteados a cada pergunta, como no consenso das outras redes (rodada 1 da auditoria 8). Dois
        // enderecos do mesmo dono nao sao duas opinioes.
        for provider in pool.consensusOrder(await pool.available()) where answers.count < 2 && !operators.contains(provider.operatorName) {
            do {
                answers.append(try await read(provider))
                operators.insert(provider.operatorName)
                await pool.reportSuccess(provider)
            } catch let error as SolanaAccountParseError {
                // Resposta que nao e o que se espera (conta de outro dono, nao e mint): e a
                // resposta, nao falha do provedor, e nao se tenta outro para contornar.
                throw error
            } catch {
                // Com o motivo: a recusa por limite (429) tira o provedor por mais tempo, em vez de insistir nele.
                await pool.reportFailure(provider, error: error)
            }
        }
        guard answers.count == 2 else { throw ConsensusFailure(answers: answers.count) }
        do {
            return try merge(answers[0], answers[1])
        } catch let disagreement {
            for provider in await pool.everyone() where !operators.contains(provider.operatorName) {
                guard !Task.isCancelled else { throw disagreement }
                operators.insert(provider.operatorName)
                if provider.lowQuota {
                    // Nada fica guardado: o desempate e sempre uma leitura de agora.
                    guard case .go = await gate.turn(provider, key: "desempate") else { continue }
                }
                let third: T
                do {
                    third = try await read(provider)
                    await pool.reportSuccess(provider)
                } catch let error as SolanaAccountParseError {
                    throw error
                } catch {
                    if provider.lowQuota { await gate.failed(provider, error: error) }
                    await pool.reportFailure(provider, error: error)
                    continue
                }
                for answer in answers {
                    if let agreed = try? merge(answer, third) { return agreed }
                }
            }
            throw disagreement
        }
    }

    func accountInfo(_ address: SolanaPublicKey, at provider: ProviderPool.Provider) async throws -> RPCAccount? {
        let result: RPCContextualOptional<RPCAccount> = try await SolanaRPC.call(
            provider.baseURL, "getAccountInfo",
            [.string(address.base58), .object(["encoding": .string("jsonParsed"), "commitment": .string("confirmed")])], client: client
        )
        return result.value
    }

    /// O que existe no endereco digitado: inexistente, carteira, conta de token (com
    /// o mint) ou conta de programa. Dois provedores concordando no tipo e no dono.
    public func destinationAccount(_ address: SolanaPublicKey) async throws -> SolanaDestinationAccount {
        try await onTwo({ provider in
            try SolanaAccountParser.destination(try await self.accountInfo(address, at: provider), address: address)
        }, merge: Self.mergeDestination)
    }

    /// Outro controle sobre a conta do dono na Solana (rodada 1 da auditoria 8): a conta de sistema entregue a um programa
    /// (`Assign`: o programa debita o SOL que entrar; o envio ja recusa, `ownerAssignedToProgram`) e, nas contas de token do
    /// USDC e do USDT, o dono trocado (`SetAuthority`), um delegado (`Approve`) ou uma autoridade de fechamento: o que entrar
    /// ali sai para outro. Dois provedores de acordo (`onTwo`); discordando, erro, e a marca fica como estava.
    /// `everyone`: a conta ja tem a marca, e "limpa" so vale com todos os donos que respondem, e nao dois (rodada 1).
    public func foreignControl(owner: SolanaPublicKey, everyone: Bool = false) async throws -> Bool {
        let mints = TokenRegistry.tokens.filter { $0.chainID == Chain.solana.id && ["USDC", "USDT"].contains($0.symbol) }
            .compactMap { asset -> SolanaPublicKey? in
                guard case .token(let mint) = asset.kind else { return nil }
                return try? SolanaPublicKey(base58: mint)
            }
        let atas = try mints.map { try SolanaAssociatedToken.address(owner: owner, mint: $0, tokenProgram: .token, allowOwnerOffCurve: false) }
        let read: @Sendable (ProviderPool.Provider) async throws -> Bool = { provider in
            if let account = try await self.accountInfo(owner, at: provider), account.owner != SolanaAccountParser.systemProgram { return true }
            for ata in atas {
                guard let account = try await self.accountInfo(ata, at: provider) else { continue }
                if SolanaAccountParser.tokenControlChanged(account, owner: owner) { return true }
            }
            return false
        }
        guard everyone else {
            return try await onTwo(read, merge: { a, b in
                guard a == b else { throw SolanaInconsistentResponse(reason: "outro controle diferente nos dois provedores") }
                return a
            })
        }
        var answers = [Bool]()
        var operators = Set<String>()
        for provider in pool.consensusOrder(await pool.available()) where !operators.contains(provider.operatorName) {
            // Cancelada, para, e a consulta cortada nao conta contra o operador (rodada 3 da auditoria 8).
            guard !Task.isCancelled else { break }
            do {
                answers.append(try await read(provider))
                operators.insert(provider.operatorName)
                await pool.reportSuccess(provider)
            } catch let error as SolanaAccountParseError {
                throw error
            } catch {
                if !Task.isCancelled { await pool.reportFailure(provider) }
            }
        }
        // Cancelada no meio, nao decide com quem respondeu antes (rodada 4). Pelo menos tres donos, ou todos os da lista, se
        // forem menos (rodada 2 da auditoria 8).
        if Task.isCancelled { throw CancellationError() }
        guard answers.count >= Quorum.floorOfEveryone(pool) else { throw ConsensusFailure(answers: answers.count) }
        guard answers.allSatisfy({ $0 == answers[0] }) else { throw SolanaInconsistentResponse(reason: "outro controle diferente entre os provedores") }
        return answers[0]
    }

    /// O ATA de `owner` para o mint: existe? E de quem diz ser? Dois provedores.
    public func destinationTokenAccount(owner: SolanaPublicKey, mint: SolanaPublicKey, program: SolanaTokenProgram, allowOwnerOffCurve: Bool = false) async throws -> SolanaDestinationTokenAccount {
        let ata = try SolanaAssociatedToken.address(owner: owner, mint: mint, tokenProgram: program, allowOwnerOffCurve: allowOwnerOffCurve)
        return try await onTwo({ provider in
            guard let account = try await self.accountInfo(ata, at: provider) else { return SolanaDestinationTokenAccount.missing }
            let state = try SolanaAccountParser.tokenAccount(account, address: ata, program: program)
            guard state.mint == mint else { throw SolanaAccountParseError.tokenAccountMismatch }
            guard state.owner == owner else { throw SolanaAccountParseError.tokenAccountOwnerChanged }
            return .existing(state)
        }, merge: Self.mergeTokenAccount)
    }

    /// O mint: programa, casas e extensoes Token-2022. Dois provedores, iguais.
    public func mintInfo(_ mint: SolanaPublicKey) async throws -> SolanaMintInfo {
        let client = self.client
        let body = try SolanaRPC.body("getAccountInfo", [.string(mint.base58), .object(["encoding": .string("jsonParsed"), "commitment": .string("confirmed")])])
        return try await onTwo({ provider in
            try SolanaAccountParser.mint(fromResponse: try await client.post(provider.baseURL, json: body), address: mint)
        }, merge: { a, b in
            guard a == b else { throw SolanaInconsistentResponse(reason: "mint diferente nos dois provedores") }
            return a
        })
    }

    /// Duas leituras do mesmo destino: o mesmo tipo e o mesmo dono. Saldo muda de um
    /// bloco para outro; vale o menor, que so pode fazer o plano pedir mais.
    static func mergeDestination(_ a: SolanaDestinationAccount, _ b: SolanaDestinationAccount) throws -> SolanaDestinationAccount {
        switch (a, b) {
        case (.nonexistent, .nonexistent):
            return .nonexistent
        case (.system(let x), .system(let y)):
            return .system(lamports: min(x, y))
        case (.tokenAccount(let x), .tokenAccount(let y)):
            return .tokenAccount(try mergeToken(x, y))
        case (.programOwned(let x), .programOwned(let y)) where x == y:
            return a
        default:
            throw SolanaInconsistentResponse(reason: "destino diferente nos dois provedores")
        }
    }

    static func mergeTokenAccount(_ a: SolanaDestinationTokenAccount, _ b: SolanaDestinationTokenAccount) throws -> SolanaDestinationTokenAccount {
        switch (a, b) {
        case (.missing, .missing): return .missing
        case (.existing(let x), .existing(let y)): return .existing(try mergeToken(x, y))
        default: throw SolanaInconsistentResponse(reason: "conta de token diferente nos dois provedores")
        }
    }

    static func mergeToken(_ x: SolanaTokenAccountState, _ y: SolanaTokenAccountState) throws -> SolanaTokenAccountState {
        guard x.address == y.address, x.mint == y.mint, x.owner == y.owner, x.program == y.program, x.isFrozen == y.isFrozen else {
            throw SolanaInconsistentResponse(reason: "conta de token diferente nos dois provedores")
        }
        return SolanaTokenAccountState(address: x.address, program: x.program, mint: x.mint, owner: x.owner, amount: min(x.amount, y.amount), isFrozen: x.isFrozen)
    }

    /// O token a enviar: mint, conta de origem do dono (o ATA) e o rent de uma conta
    /// de token deste mint. Simbolo e "curado" vem da lista compilada, nunca da rede.
    public func tokenState(owner: SolanaPublicKey, mint: SolanaPublicKey) async throws -> SolanaTokenState {
        let info = try await mintInfo(mint)
        guard case .existing(let source) = try await destinationTokenAccount(owner: owner, mint: mint, program: info.program) else {
            throw SolanaAccountParseError.notATokenAccount
        }
        let rent = try await rentExemptMinimum(dataSize: info.tokenAccountSize)
        let curated = TokenRegistry.find(chainID: Chain.solana.id, contract: mint.base58)
        return SolanaTokenState(
            mint: mint, program: info.program, decimals: info.decimals, symbol: curated?.symbol ?? Self.shortSymbol(mint),
            isVerified: curated != nil && curated?.decimals == Int(info.decimals), extensions: info.extensions, source: source,
            tokenAccountRentMinimum: rent
        )
    }

    /// Um lado de troca: SOL (mint do SOL embrulhado) ou um token lido da cadeia.
    public func swapAsset(mint: SolanaPublicKey) async throws -> SolanaSwapAsset {
        if mint == SolanaWrappedSOL.mint { return .sol }
        let info = try await mintInfo(mint)
        let curated = TokenRegistry.find(chainID: Chain.solana.id, contract: mint.base58)
        return SolanaSwapAsset(
            mint: mint, program: info.program, decimals: info.decimals, symbol: curated?.symbol ?? Self.shortSymbol(mint),
            isVerified: curated != nil && curated?.decimals == Int(info.decimals), extensions: info.extensions
        )
    }

    /// As contas de token do dono que a troca toca.
    public func swapAccounts(owner: SolanaPublicKey, sell: SolanaSwapAsset, buy: SolanaSwapAsset) async throws -> SolanaSwapAccounts {
        var source: SolanaTokenAccountState?
        if !sell.isNativeSOL {
            guard case .existing(let account) = try await destinationTokenAccount(owner: owner, mint: sell.mint, program: sell.program) else {
                throw SolanaAccountParseError.notATokenAccount
            }
            source = account
        }
        let destination = try await destinationTokenAccount(owner: owner, mint: buy.mint, program: buy.program)
        let wrappedRent = try await rentExemptMinimum(dataSize: 165)
        // SOL embrulhado e Token: 165 bytes. Token-2022: depende das extensoes do mint.
        var destinationRent = wrappedRent
        if buy.program == .token2022 {
            destinationRent = try await rentExemptMinimum(dataSize: try await mintInfo(buy.mint).tokenAccountSize)
        }
        let guarded = try await guardedSnapshots(Self.guardedAccounts(owner: owner, excluding: [sell.mint, buy.mint]))
        return SolanaSwapAccounts(
            source: source, destination: destination, destinationRentMinimum: destinationRent, wrappedSOLRentMinimum: wrappedRent,
            guarded: guarded
        )
    }

    /// As contas de token do dono nos mints da lista curada, fora os dois lados da
    /// troca: a simulacao confere que nenhuma perde saldo. Os mints da lista (USDC, USDT
    /// e JUP) sao do programa Token classico, e o ATA e derivado com ele.
    static func guardedAccounts(owner: SolanaPublicKey, excluding: [SolanaPublicKey]) -> [SolanaPublicKey] {
        TokenRegistry.tokens.compactMap { asset -> SolanaPublicKey? in
            guard asset.chainID == Chain.solana.id, case .token(let contract) = asset.kind,
                  let mint = try? SolanaPublicKey(base58: contract), !excluding.contains(mint)
            else { return nil }
            return try? SolanaAssociatedToken.address(owner: owner, mint: mint, tokenProgram: .token)
        }
    }

    /// Token fora da lista nao ganha nome vindo da rede: aparece pelo inicio do mint.
    static func shortSymbol(_ mint: SolanaPublicKey) -> String {
        String(mint.base58.prefix(4)) + "…"
    }

    // MARK: Tabelas de enderecos

    /// Cada tabela lida de dois RPCs diferentes, que tem de concordar (a mesma lista,
    /// ou uma prefixo da outra). Sem dois concordando, falha.
    public func lookupTables(_ addresses: [SolanaPublicKey]) async throws -> [SolanaAddressLookupTable] {
        var tables = [SolanaAddressLookupTable]()
        let providers = await pool.available()
        let client = self.client
        for address in addresses {
            var answers = [SolanaAddressLookupTable]()
            var agreed: SolanaAddressLookupTable?
            for provider in providers where agreed == nil {
                do {
                    let result: RPCContextualOptional<RPCAccount> = try await SolanaRPC.call(
                        provider.baseURL, "getAccountInfo",
                        [.string(address.base58), .object(["encoding": .string("base64"), "commitment": .string("confirmed")])], client: client
                    )
                    let table = try SolanaAccountParser.lookupTable(result.value, address: address)
                    agreed = answers.lazy.compactMap { SolanaAccountParser.agree($0, table) }.first
                    answers.append(table)
                } catch {
                    await pool.reportFailure(provider)
                }
            }
            guard let agreed else { throw ConsensusFailure(answers: answers.count) }
            tables.append(agreed)
        }
        return tables
    }
}

/// A simulacao rejeitou a transacao.
public struct SolanaSimulationFailure: Error, Sendable, Equatable {
    public let error: String
    public let logs: [String]
}

extension SolanaNetworkState {
    /// O mesmo estado, com o consumo simulado de uma mensagem ja montada.
    public func withSimulatedComputeUnits(_ units: UInt32?) -> SolanaNetworkState {
        SolanaNetworkState(
            recentBlockhash: recentBlockhash, lastValidBlockHeight: lastValidBlockHeight, currentBlockHeight: currentBlockHeight,
            fetchedAt: fetchedAt, balance: balance, rentExemptMinimum: rentExemptMinimum,
            suggestedComputeUnitPrice: suggestedComputeUnitPrice, simulatedComputeUnits: units, durableNonce: durableNonce
        )
    }
}
