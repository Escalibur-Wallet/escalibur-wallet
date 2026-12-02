import EscaliburChains
import EscaliburCore
import Foundation

/// A chamada que vai ser assinada, do jeito que o leitor precisa dela: para estimar o
/// gas da chamada exata e para saber de quem e o `eth_getCode` que o plano confere.
public enum EVMReadIntent: Sendable, Equatable {
    /// Envio nativo: `eth_getCode` do destino.
    case native(to: EVMAddress, amount: BigUInt)
    /// `transfer` de ERC-20: `eth_getCode` do destinatario do token (nao do contrato).
    case token(EVMToken, to: EVMAddress, amount: BigUInt)
    /// `approve`: `eth_getCode` do spender. No USDT da Ethereum com allowance atual
    /// diferente de zero, a estimativa sai de allowance zero por state override, porque
    /// estimar direto reverte (o plano manda `approve(0)` antes).
    case approve(EVMToken, spender: EVMAddress, amount: EVMApprovalAmount)
    /// `approve(spender, 0)`.
    case revoke(EVMToken, spender: EVMAddress)
}

/// Por onde a transacao assinada sai.
public enum EVMBroadcastRoute: Sendable, Equatable {
    /// Os RPCs publicos da rede, dois deles, com os mesmos bytes.
    case publicMempool
    /// So Ethereum: Flashbots Protect e MEV Blocker, direto aos construtores de bloco.
    /// Para troca, onde o mempool publico expoe a ordem a sanduiche.
    case mevProtected
}

/// Leitura de estado, transmissao e historico das redes EVM.
///
/// Cada provedor tem o `eth_chainId` conferido contra `Chain.evmChainID` (compilado) na
/// primeira chamada da sessao; o que divergir fica fora ate o app reiniciar. Um RPC de
/// outra rede daria nonce, saldo e taxa de outra rede, e a transacao assinada com o
/// chainId certo seria recusada na melhor hipotese.
public actor EVMReader {
    public static let shared = EVMReader()

    let transport: ReaderTransport
    let rpcProviders: [String: [Provider]]
    let historyProviders: [String: [Provider]]
    let privateRelays: [Provider]

    private var pools: [String: ProviderPool] = [:]
    private var chainIDChecks: [String: Task<Bool, Error>] = [:]
    private var wrongNetwork: Set<String> = []
    /// O que a recuperacao do historico da Alchemy ja achou nesta sessao, por rede e dono
    /// (`EVMHistoryRecovery.swift`).
    var recoveryMemos: [String: AlchemyRecoveryMemo] = [:]

    public init(
        transport: ReaderTransport = HTTPClient.shared,
        rpc: [String: [ProviderPool.Provider]] = Endpoints.evm.merging(Endpoints.evmContingency) { $0 + $1 },
        history: [String: [ProviderPool.Provider]] = Endpoints.evmHistory,
        privateRelays: [ProviderPool.Provider] = Endpoints.ethereumPrivateRelays
    ) {
        self.transport = transport
        self.rpcProviders = rpc
        self.historyProviders = history
        self.privateRelays = privateRelays
    }

    // MARK: Tetos e constantes

    /// Teto de sanidade da taxa L1 (redes OP Stack): 0,01 da moeda nativa por
    /// transacao. Hoje sao milionesimos de ETH na OP, na Base e na Unichain, e zero na
    /// Celo e na X Layer; acima disso o oraculo esta errado ou o provedor mente, e a
    /// conferencia de saldo com esse numero nao significaria nada.
    static let maxL1DataFee = BigUInt(10_000_000_000_000_000)

    /// GasPriceOracle das redes OP Stack (predeploy, mesmo endereco em OP e Base).
    /// Fonte: specs.optimism.io, "Predeploys", GasPriceOracle
    /// `0x420000000000000000000000000000000000000F`; docs/blockchain.md §2.2.
    static let gasPriceOracle = EVMAddress(bytesUnchecked: [UInt8](hex: "420000000000000000000000000000000000000f")!)
    static let l1FeeUpperBound = try! ABIFunction("getL1FeeUpperBound(uint256)")  // f1c7a58b

    /// Slot do mapping `allowed` dos tokens que exigem `approve(0)` antes (state override
    /// da estimativa). USDT da Ethereum (TetherToken): `allowed` e o slot 5 (Ownable e
    /// Pausable no 0, _totalSupply no 1, balances, basisPointsRate e maximumFee de 2 a 4),
    /// conferido ao vivo em 25/09/2026 com `eth_getStorageAt` contra `allowance()` de
    /// aprovacoes reais (ver EVMReaderLiveTests).
    static let allowanceSlots: [(chainID: UInt64, contract: String, slot: UInt64)] = [
        (1, "dac17f958d2ee523a2206206994597c13d831ec7", 5),
    ]

    /// Quantos blocos atras as leituras que precisam de dois provedores concordando sao
    /// fixadas (saldo, codigo, `balanceOf`, `allowance`). Em `latest` dois provedores um
    /// bloco defasados discordam de saldo de conta movimentada; no mesmo bloco, nao. Uns
    /// 10 segundos em cada rede.
    static func pinLag(_ chain: Chain) -> UInt64 {
        switch chain.evmChainID {
        case 1: return 1
        case 42161: return 40
        case 56: return 12
        // Blocos de 1 s (Plasma, X Layer, Unichain, Celo) e de ~1,7 s (Sonic).
        case 9745, 196, 130, 42220: return 10
        case 146: return 6
        // Linea: bloco so com transacao, de 4 a 18 s entre um e outro.
        case 59144: return 2
        default: return 5
        }
    }

    // MARK: Estado para o plano

    /// Tudo que `EVMPlanner` precisa para montar o plano de `intent`.
    ///
    /// - nonce `pending` de dois provedores (o plano exige que concordem, ou que a fila
    ///   local do app explique a diferenca); `localNextNonce` vem dessa fila.
    /// - baseFee do proximo bloco e gorjetas p25/p50/p75 de `eth_feeHistory(10)`, a
    ///   mediana de dois provedores.
    /// - `eth_estimateGas` da chamada exata, a menor de dois provedores; `eth_getCode` do destino certo e saldo
    ///   nativo, com dois provedores concordando no mesmo bloco.
    /// - OP e Base: `getL1FeeUpperBound` no GasPriceOracle, o maior de dois provedores.
    public func networkState(
        chain: Chain, account: EVMAddress, intent: EVMReadIntent, localNextNonce: UInt64? = nil
    ) async throws -> EVMNetworkState {
        guard let profile = EVMFeeProfile.for(chain) else { throw ReaderError.invalidInput("rede nao EVM") }
        try Self.check(intent, chain: chain)
        let (pool, providers) = try await eligible(chain)
        let call = try await plannedCall(intent, chain: chain, account: account, pool: pool, providers: providers)
        let pin = try await pinnedBlock(chain, pool: pool, providers: providers)

        async let nonces = pendingNonces(chain, account: account, pool: pool, providers: providers)
        async let fees = feeReadings(chain, pool: pool, providers: providers)
        async let gas = estimateGas(chain, from: account, call: call, pool: pool, providers: providers)
        async let code = hasCode(chain, call.codeTarget, block: pin, pool: pool, providers: providers)
        async let balance = nativeBalance(chain, account, block: pin, pool: pool, providers: providers)
        let l1: BigUInt? = profile.chargesL1DataFee
            ? try await l1DataFee(chain, call: call, mayBeZero: profile.l1DataFeeMayBeZero, pool: pool, providers: providers)
            : nil

        let (baseFee, tips) = try await fees
        return EVMNetworkState(
            chain: chain, pendingNonces: try await nonces, localNextNonce: localNextNonce,
            baseFeePerGas: baseFee, priorityFees: tips, gasEstimate: try await gas, l1DataFee: l1,
            nativeBalance: try await balance, destinationHasCode: try await code
        )
    }

    /// O endereco ja fez alguma coisa nesta rede? O nonce e o saldo nativo, de dois provedores
    /// concordando, sem depender de indexador. Para a busca de movimento da carteira com passphrase
    /// (`UsageCheck`, revisao de blockchain de 26/10/2026): o indexador que recusa ou responde vazio
    /// nao vira "nunca usada".
    public func accountFootprint(chain: Chain, address: EVMAddress) async throws -> (nonce: UInt64, nativeBalance: BigUInt) {
        guard EVMFeeProfile.for(chain) != nil else { throw ReaderError.invalidInput("rede nao EVM") }
        let (pool, providers) = try await eligible(chain)
        let pin = try await pinnedBlock(chain, pool: pool, providers: providers)
        async let nonces = pendingNonces(chain, account: address, pool: pool, providers: providers)
        async let balance = nativeBalance(chain, address, block: pin, pool: pool, providers: providers)
        return (try await nonces.max() ?? 0, try await balance)
    }

    /// Estado do token para os planos ERC-20: codigo do contrato, `balanceOf(dono)` e,
    /// com `spender`, `allowance(dono, spender)`. Tudo com dois provedores concordando.
    public func tokenState(token: EVMToken, owner: EVMAddress, spender: EVMAddress? = nil) async throws -> EVMTokenState {
        guard token.chain.family == .evm else { throw ReaderError.invalidInput("rede nao EVM") }
        let chain = token.chain
        let (pool, providers) = try await eligible(chain)
        let pin = try await pinnedBlock(chain, pool: pool, providers: providers)
        async let code = hasCode(chain, token.contract, block: pin, pool: pool, providers: providers)
        async let balance = callUInt256(chain, token.contract, ERC20.balanceOf(owner: owner), block: pin, field: "balanceOf", pool: pool, providers: providers)
        var allowance: BigUInt?
        if let spender {
            allowance = try await callUInt256(
                chain, token.contract, ERC20.allowance(owner: owner, spender: spender), block: pin, field: "allowance",
                pool: pool, providers: providers
            )
        }
        return EVMTokenState(contractHasCode: try await code, balance: try await balance, allowance: allowance)
    }

    /// Nome, simbolo e casas decimais de um contrato, para a previa da moeda custom. O
    /// contrato tem de ter codigo, e as casas vem de dois provedores concordando no mesmo
    /// bloco (o valor digitado e lido nessa escala). Nome e simbolo tambem pedem dois;
    /// sem acordo, ficam vazios e a tela mostra o contrato.
    public func tokenFacts(chain: Chain, contract: EVMAddress) async throws -> EVMTokenFacts {
        let (pool, providers) = try await eligible(chain)
        let pin = try await pinnedBlock(chain, pool: pool, providers: providers)
        guard try await hasCode(chain, contract, block: pin, pool: pool, providers: providers) else {
            throw ReaderError.unsupported("sem codigo")
        }
        let (decimals, sources) = try await decimalsReading(chain, contract, block: pin, pool: pool, providers: providers)
        async let symbol = textCall(chain, contract, "symbol()", block: pin, pool: pool, providers: providers)
        async let name = textCall(chain, contract, "name()", block: pin, pool: pool, providers: providers)
        return EVMTokenFacts(name: await name ?? "", symbol: await symbol ?? "", decimals: decimals, sources: sources)
    }

    /// As casas decimais de um token, com dois provedores concordando: o envio de moeda
    /// custom confere contra as casas salvas antes de montar o plano.
    public func tokenDecimals(chain: Chain, contract: EVMAddress) async throws -> Int {
        let (pool, providers) = try await eligible(chain)
        let pin = try await pinnedBlock(chain, pool: pool, providers: providers)
        return try await decimalsReading(chain, contract, block: pin, pool: pool, providers: providers).value
    }

    private func decimalsReading(
        _ chain: Chain, _ contract: EVMAddress, block: String, pool: ProviderPool, providers: [Provider]
    ) async throws -> (value: Int, sources: [String]) {
        let transport = self.transport
        let request: StrictJSON = .object(["to": .string(contract.checksummed), "data": .string(Hex.encode(ERC20.decimals(), prefix: true))])
        let (value, sources) = try await Quorum.agreeing(providers, pool: pool, field: "decimals") { provider in
            try await self.verify(provider, chain: chain)
            let returned = try await Self.call(transport, provider.baseURL, "eth_call", [request, .string(block)]).hexData("decimals")
            do { return try ERC20.decodeUInt256(returned) } catch { throw ReaderError.malformed(field: "decimals") }
        }
        guard let places = value.uint64, places <= 36 else { throw ReaderError.implausibleValue(field: "decimals") }
        return (Int(places), sources)
    }

    private func textCall(
        _ chain: Chain, _ contract: EVMAddress, _ signature: String, block: String, pool: ProviderPool, providers: [Provider]
    ) async -> String? {
        guard let selector = try? ABI.selector(signature) else { return nil }
        let transport = self.transport
        let request: StrictJSON = .object(["to": .string(contract.checksummed), "data": .string(Hex.encode(selector, prefix: true))])
        return try? await Quorum.agree(providers, pool: pool, field: signature) { provider in
            try await self.verify(provider, chain: chain)
            let returned = try await Self.call(transport, provider.baseURL, "eth_call", [request, .string(block)]).hexData(signature)
            guard let text = CustomToken.decodeABIText(returned) else { throw ReaderError.malformed(field: signature) }
            return text
        }
    }

    /// `eth_getCode` de um endereco, com dois provedores concordando no bloco fixado. O
    /// motor de envio diz ao dono, antes do valor, que o destino e contrato (ou conta com
    /// delegacao EIP-7702), e nao uma carteira comum.
    public func hasCode(chain: Chain, address: EVMAddress) async throws -> Bool {
        let (pool, providers) = try await eligible(chain)
        let pin = try await pinnedBlock(chain, pool: pool, providers: providers)
        return try await hasCode(chain, address, block: pin, pool: pool, providers: providers)
    }

    /// O codigo de uma conta da carteira na rede. A conta de uma frase nao tem codigo; com a delegacao EIP-7702
    /// (`0xef0100` e o endereco do contrato, 23 bytes), quem controla o contrato pode mover o que entrar nela sem a
    /// assinatura do dono: e o golpe da "frase com saldo" na EVM depois do Pectra, e o sinal de uma frase vazada.
    public enum AccountCode: Sendable, Equatable {
        case none
        case delegation(EVMAddress)
        case contract
    }

    /// `eth_getCode` da conta do dono no bloco fixado (auditoria 8, 14/11/2026), por `Quorum.firm`: dois de acordo sem contra,
    /// ou, com `everyone` (para tirar uma marca), todos os operadores iguais, cada um no bloco mais novo dele (rodada 2: o bloco
    /// fixado por dois combinados podia ser de antes da delegacao). Nil quando nada decide.
    public func accountCode(chain: Chain, account: EVMAddress, everyone: Bool = false) async throws -> AccountCode? {
        let (pool, providers) = try await eligible(chain)
        let pin = everyone ? "latest" : try await pinnedBlock(chain, pool: pool, providers: providers)
        let transport = self.transport
        let code = try await Quorum.firm(providers, pool: pool, everyone: everyone) { provider in
            try await self.verify(provider, chain: chain)
            return try await Self.call(transport, provider.baseURL, "eth_getCode", [.string(account.checksummed), .string(pin)])
                .hexData("eth_getCode")
        }
        return code.map(Self.classify)
    }

    static func classify(code: [UInt8]) -> AccountCode {
        if code.isEmpty { return .none }
        if code.count == 23, code.starts(with: [0xef, 0x01, 0x00]), let delegate = EVMAddress(bytes: Array(code[3...])) {
            return .delegation(delegate)
        }
        return .contract
    }

    /// O que um provedor respondeu ao `eth_call` da transacao exata.
    enum CallOutcome: Sendable, Equatable {
        case returned([UInt8])
        case reverted
    }

    /// Executa a transacao exata que vai ser assinada (`from`, `to`, `value`, `data`) com
    /// `eth_call`, no bloco fixado, em dois provedores diferentes. Devolve os dados de
    /// retorno so se os dois executaram sem reverter e devolveram o mesmo.
    ///
    /// Revert conta como resposta, nao como falha do provedor: se um dos dois reverte, a
    /// transacao falharia com o estado de agora, e o erro e `executionReverted`. Retornos
    /// diferentes sao `providersDisagree`. Nenhum dos dois casos cai para uma resposta so.
    public func simulateCall(chain: Chain, from: EVMAddress, to: EVMAddress, value: BigUInt, data: [UInt8]) async throws -> [UInt8] {
        let (pool, providers) = try await eligible(chain)
        let pin = try await pinnedBlock(chain, pool: pool, providers: providers)
        var object: [String: StrictJSON] = [
            "from": .string(from.checksummed), "to": .string(to.checksummed), "data": .string(Hex.encode(data, prefix: true)),
        ]
        if !value.isZero { object["value"] = .string(value.hexString) }
        let params: [StrictJSON] = [.object(object), .string(pin)]
        let transport = self.transport
        let answers = try await Quorum.collect(providers, pool: pool, count: 2) { provider -> CallOutcome in
            try await self.verify(provider, chain: chain)
            do {
                return .returned(try await Self.call(transport, provider.baseURL, "eth_call", params).hexData("eth_call"))
            } catch ReaderError.executionReverted {
                return .reverted
            }
        }
        let outcomes = answers.map(\.value)
        guard !outcomes.contains(.reverted) else { throw ReaderError.executionReverted }
        guard case .returned(let returned) = outcomes[0], outcomes.allSatisfy({ $0 == outcomes[0] }) else {
            throw ReaderError.providersDisagree(field: "eth_call")
        }
        return returned
    }

    // MARK: Leitura de contrato de terceiro

    /// O que `ContractRisk.assess(evm:)` precisa de um contrato, no bloco fixado:
    ///
    /// - `eth_getCode` com dois provedores concordando, lido por `EVMBytecodeScan` fora do actor;
    /// - delegacao EIP-7702: o codigo do contrato apontado;
    /// - todo codigo comum ou clone: os cinco slots de `EVMProxySlots` por `eth_getStorageAt`
    ///   (dois concordando em cada), no proprio endereco. Todo codigo da cadeia roda no
    ///   armazenamento dele por DELEGATECALL: um clone que aponta para um proxy le o slot do clone;
    /// - a cadeia, ate `EVMContractEvidence.maxProxyHops` saltos, com os enderecos ja vistos:
    ///   clone, slot padrao, `implementation()` quando os slots estao vazios e o codigo tem a
    ///   funcao, beacon (`implementation()` chamado com `from` = o proxy, e `owner()` do beacon
    ///   como admin). Laco, teto, implementacao sem codigo ou fora do formato param a cadeia;
    /// - as sondas por `eth_call` que aparecem no codigo (`EVMContractEvidence.probes`).
    ///
    /// Codigo e slots sem acordo derrubam a leitura (sem eles o veredito nao vale nada). Sonda
    /// que reverte fica sem valor (a funcao nao esta disponivel); sonda sem acordo, com erro de
    /// rede ou resposta fora do formato entra em `unreadProbes`, que vira achado. Cancelada,
    /// a leitura inteira para.
    public func contractEvidence(chain: Chain, address: EVMAddress) async throws -> EVMContractEvidence {
        try await contractEvidence(chain: chain, address: address, pin: try await pinnedBlockNumber(chain))
    }

    /// O bloco fixado da rede, para a leitura do contrato e a simulacao de venda usarem o mesmo.
    func pinnedBlockNumber(_ chain: Chain) async throws -> UInt64 {
        let (pool, providers) = try await eligible(chain)
        let pin = try await pinnedBlock(chain, pool: pool, providers: providers)
        guard let number = BigUInt(hex: pin)?.uint64 else { throw ReaderError.malformed(field: "eth_blockNumber") }
        return number
    }

    /// `contractEvidence` num bloco ja fixado (o mesmo da simulacao de venda). Os cinco slots
    /// e as sondas vao em paralelo.
    func contractEvidence(chain: Chain, address: EVMAddress, pin number: UInt64) async throws -> EVMContractEvidence {
        let (pool, providers) = try await eligible(chain)
        let pin = BigUInt(number).hexString
        func read(_ target: EVMAddress) async throws -> EVMBytecodeScan {
            try Task.checkCancellation()
            let scan = await Self.scanned(try await code(chain, target, block: pin, pool: pool, providers: providers))
            try Task.checkCancellation()
            return scan
        }
        let scan = try await read(address)
        var evidence = EVMContractEvidence(code: scan)
        switch scan.format {
        case .empty, .unsupported:
            return evidence
        case .delegation(let target):
            evidence.delegationCode = try await read(target)
            return evidence
        case .legacy, .minimalClone:
            break
        }
        var unread: [String] = []
        let slots = EVMProxySlots.all
        let words: [[UInt8]] = try await Self.bounded(slots.count) { index in
            try await self.storageWord(chain, address, slot: slots[index], block: pin, pool: pool, providers: providers)
        }
        evidence.malformedSlots = EVMProxyReading.malformedSlots(words: words)
        if scan.format == .legacy, !scan.hasDelegateCall, let idle = EVMProxyReading.resolve(words: words, code: scan) {
            // Slot preenchido sem DELEGATECALL: nao e proxy, e a logica e o proprio codigo.
            evidence.idleProxySlot = idle.implementation ?? idle.beacon
        }

        var current = scan, currentAddress = address
        var visited: Set<EVMAddress> = [address]
        walk: while true {
            var hop: EVMProxyReading?
            switch current.format {
            case .minimalClone(let target):
                hop = EVMProxyReading(kind: .minimalClone, implementation: target, admin: nil)
            case .legacy where current.hasDelegateCall:
                let top = evidence.proxies.isEmpty
                hop = EVMProxyReading.resolve(words: words, code: current, requirePushedSlot: !top)
                if hop == nil, top, current.mentions(EVMKnownFunctions.implementation.selector),
                   let word = try await probe(chain, address, EVMKnownFunctions.implementation, block: pin, pool: pool, providers: providers, unread: &unread),
                   let implementation = EVMProxySlots.address(inWord: word) {
                    hop = EVMProxyReading(kind: .implementationGetter, implementation: implementation, admin: nil, confirmed: false)
                }
                if let found = hop, found.kind == .eip1967Beacon, let beacon = found.beacon {
                    let implementation = try await probe(
                        chain, beacon, EVMKnownFunctions.implementation, from: address, block: pin, pool: pool, providers: providers, unread: &unread
                    ).flatMap(EVMProxySlots.address(inWord:))
                    let owner = try await probe(chain, beacon, EVMKnownFunctions.owner, block: pin, pool: pool, providers: providers, unread: &unread)
                        .flatMap(EVMProxySlots.address(inWord:))
                    hop = EVMProxyReading(kind: .eip1967Beacon, implementation: implementation, admin: owner ?? found.admin, beacon: beacon, confirmed: found.confirmed)
                }
                // A implementacao de um UUPS empurra o proprio slot (o `upgradeTo` grava nele) e
                // resolve para si mesma: e a logica, nao outro salto.
                if !top, hop?.implementation == currentAddress { hop = nil }
            default:
                hop = nil
            }
            guard let hop else { break walk }
            guard evidence.proxies.count < EVMContractEvidence.maxProxyHops else {
                evidence.chainProblem = .tooDeep
                break walk
            }
            evidence.proxies.append(hop)
            guard let next = hop.implementation else {
                evidence.chainProblem = .unknownImplementation
                break walk
            }
            guard visited.insert(next).inserted else {
                evidence.chainProblem = .loop(next)
                break walk
            }
            let nextScan = try await read(next)
            evidence.implementationCodes.append(nextScan)
            switch nextScan.format {
            case .legacy, .minimalClone:
                current = nextScan
                currentAddress = next
            case .empty:
                evidence.chainProblem = .noCode(next)
                break walk
            case .delegation, .unsupported:
                evidence.chainProblem = .notLegacy(next)
                break walk
            }
        }

        let probes = EVMContractEvidence.probes(evidence.constants)
        let answers: [ProbeAnswer] = try await Self.bounded(probes.count) { index in
            try await self.probeAnswer(chain, address, probes[index], block: pin, pool: pool, providers: providers)
        }
        var owners: [EVMOwnerReading] = []
        for (index, function) in probes.enumerated() {
            let word: [UInt8]
            switch answers[index] {
            case .word(let value): word = value
            case .unread: unread.append(function.signature); continue
            case .reverted:
                // `paused()` que esta no codigo e reverte: nao da para saber se esta pausado.
                if function == EVMKnownFunctions.paused { unread.append(function.signature) }
                continue
            }
            let value = BigUInt(bigEndian: word)
            switch function {
            case EVMKnownFunctions.owner, EVMKnownFunctions.getOwner:
                let reading = EVMOwnerReading.from(word: word)
                if reading == .unread { unread.append(function.signature) }
                owners.append(reading)
            case EVMKnownFunctions.paused:
                if let flag = value.uint64, flag <= 1 { evidence.paused = flag == 1 } else { unread.append(function.signature) }
            case EVMKnownFunctions.decimals:
                if let places = value.uint64, places <= 255 { evidence.decimals = Int(places) } else { unread.append(function.signature) }
            case EVMKnownFunctions.totalSupply:
                evidence.totalSupply = value
            default:
                break
            }
        }
        evidence.owner = EVMOwnerReading.combined(owners)
        evidence.unreadProbes = unread
        return evidence
    }

    /// `count` trabalhos em paralelo, no maximo `limit` ao mesmo tempo (nenhum provedor recebe
    /// rajada), com os resultados na ordem dos indices.
    static func bounded<T: Sendable>(_ count: Int, limit: Int = 4, _ work: @escaping @Sendable (Int) async throws -> T) async throws -> [T] {
        try await withThrowingTaskGroup(of: (Int, T).self) { group in
            var results = [T?](repeating: nil, count: count)
            var next = 0
            while next < min(limit, count) {
                let index = next
                group.addTask { (index, try await work(index)) }
                next += 1
            }
            while let (index, value) = try await group.next() {
                results[index] = value
                if next < count {
                    let following = next
                    group.addTask { (following, try await work(following)) }
                    next += 1
                }
            }
            return results.compactMap { $0 }
        }
    }

    /// A leitura do bytecode, fora do actor (ate 64 KB, linear).
    static func scanned(_ code: [UInt8]) async -> EVMBytecodeScan {
        await Task.detached { EVMBytecodeScan.scan(code) }.value
    }

    enum ProbeAnswer: Sendable {
        case word([UInt8])
        case reverted
        /// Fontes sem acordo, rede, retorno curto.
        case unread
    }

    /// Uma sonda, sem lancar: so o cancelamento sobe.
    private func probeAnswer(
        _ chain: Chain, _ contract: EVMAddress, _ function: EVMKnownFunction, from: EVMAddress? = nil, block: String,
        pool: ProviderPool, providers: [Provider]
    ) async throws -> ProbeAnswer {
        do {
            return .word(try await callWord(chain, contract, function, from: from, block: block, pool: pool, providers: providers))
        } catch ReaderError.executionReverted {
            try Task.checkCancellation()
            return .reverted
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return .unread
        }
    }

    /// Uma sonda: a palavra, ou nil quando a funcao reverte. Outro erro (fontes sem acordo,
    /// rede, retorno curto) poe a assinatura em `unread` e tambem da nil. Cancelamento sobe.
    private func probe(
        _ chain: Chain, _ contract: EVMAddress, _ function: EVMKnownFunction, from: EVMAddress? = nil, block: String,
        pool: ProviderPool, providers: [Provider], unread: inout [String]
    ) async throws -> [UInt8]? {
        do {
            return try await callWord(chain, contract, function, from: from, block: block, pool: pool, providers: providers)
        } catch ReaderError.executionReverted {
            try Task.checkCancellation()
            return nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            unread.append(function.signature)
            return nil
        }
    }

    /// O codigo de uma conta, com dois provedores concordando no bloco fixado.
    private func code(_ chain: Chain, _ address: EVMAddress, block: String, pool: ProviderPool, providers: [Provider]) async throws -> [UInt8] {
        let transport = self.transport
        return try await Quorum.agree(providers, pool: pool, field: "eth_getCode") { provider in
            try await self.verify(provider, chain: chain)
            return try await Self.call(transport, provider.baseURL, "eth_getCode", [.string(address.checksummed), .string(block)])
                .hexData("eth_getCode")
        }
    }

    /// Uma palavra de armazenamento, com dois provedores concordando.
    private func storageWord(
        _ chain: Chain, _ address: EVMAddress, slot: [UInt8], block: String, pool: ProviderPool, providers: [Provider]
    ) async throws -> [UInt8] {
        let transport = self.transport
        let params: [StrictJSON] = [.string(address.checksummed), .string(Hex.encode(slot, prefix: true)), .string(block)]
        return try await Quorum.agree(providers, pool: pool, field: "eth_getStorageAt") { provider in
            try await self.verify(provider, chain: chain)
            let word = try await Self.call(transport, provider.baseURL, "eth_getStorageAt", params).hexData("eth_getStorageAt")
            guard word.count == 32 else { throw ReaderError.malformed(field: "eth_getStorageAt") }
            return word
        }
    }

    /// A primeira palavra do retorno de uma funcao sem argumento, com dois provedores
    /// concordando. `from`: quem chama (o proxy, na chamada ao beacon).
    private func callWord(
        _ chain: Chain, _ contract: EVMAddress, _ function: EVMKnownFunction, from: EVMAddress? = nil, block: String,
        pool: ProviderPool, providers: [Provider]
    ) async throws -> [UInt8] {
        let transport = self.transport
        let data = Hex.encode(EVMKnownFunctions.calldata(function), prefix: true)
        var object: [String: StrictJSON] = ["to": .string(contract.checksummed), "data": .string(data)]
        if let from { object["from"] = .string(from.checksummed) }
        let request: StrictJSON = .object(object)
        return try await Quorum.agree(providers, pool: pool, field: function.signature) { provider in
            try await self.verify(provider, chain: chain)
            let returned = try await Self.call(transport, provider.baseURL, "eth_call", [request, .string(block)]).hexData(function.signature)
            guard returned.count >= 32 else { throw ReaderError.malformed(field: function.signature) }
            return Array(returned.prefix(32))
        }
    }

    // MARK: Transmissao e acompanhamento

    /// Transmite os mesmos bytes assinados a dois provedores. Aceita se pelo menos um
    /// aceitou; o id e sempre o calculado localmente.
    ///
    /// Volta no primeiro que aceita: esperar o segundo segurava a tela de "Enviando" pelo
    /// provedor mais lento (relato do dono, 14/10/2026). O segundo envio segue sozinho, com
    /// os mesmos bytes; a resposta dele so conta se o primeiro recusou.
    public func broadcast(_ signed: SignedTransaction, chain: Chain, route: EVMBroadcastRoute = .publicMempool) async throws -> BroadcastReceipt {
        guard chain.family == .evm, signed.chainID == chain.id else { throw ReaderError.broadcastMismatch }
        // O que sai e exatamente `raw`, e o id e o keccak dele: um `encoded` que nao fosse
        // os mesmos bytes transmitiria outra coisa.
        guard Hex.decode(signed.encoded) == signed.raw, signed.encoded.hasPrefix("0x"),
              Hex.encode(Hash.keccak256(signed.raw), prefix: true) == signed.id.lowercased()
        else { throw ReaderError.broadcastMismatch }

        let targets: [Provider]
        let pool: ProviderPool
        switch route {
        case .publicMempool:
            let eligible = try await eligible(chain)
            pool = eligible.pool
            targets = Array(eligible.providers.prefix(2))
        case .mevProtected:
            guard chain.evmChainID == 1 else { throw ReaderError.invalidInput("protecao de MEV so na Ethereum") }
            pool = self.pool("ethereum-relays", privateRelays)
            targets = await pool.available()
        }
        guard !targets.isEmpty else { throw ReaderError.notEnoughProviders(needed: 1, got: 0) }
        let transport = self.transport
        let id = signed.id.lowercased()
        let (answers, delivery) = AsyncStream<(Provider, Result<String, Error>)>.makeStream()
        for provider in targets {
            Task {
                let result: Result<String, Error>
                do {
                    try await self.verify(provider, chain: chain)
                    let answer = try await Self.call(transport, provider.baseURL, "eth_sendRawTransaction", [.string(signed.encoded)])
                    guard try answer.string("result").lowercased() == id else { throw ReaderError.broadcastMismatch }
                    result = .success(id)
                } catch {
                    result = .failure(error)
                    await Quorum.record(error, provider, pool)
                }
                delivery.yield((provider, result))
            }
        }
        var tally = BroadcastTally()
        var heard = 0
        for await (provider, result) in answers {
            tally.add(result, provider: provider)
            heard += 1
            if !tally.accepted.isEmpty || heard == targets.count { break }
        }
        delivery.finish()
        return try tally.receipt(chainID: chain.id, id: signed.id)
    }

    /// `eth_getTransactionReceipt` com as testemunhas (`witnessed`). Sucesso: o recibo que decide (`Quorum.decided`, com
    /// quem disse `null` e nao viu a transacao no mesmo bloco contando contra), com tres operadores atras dele (`vouched`):
    /// com dois, os dois que combinam davam por confirmada a transacao recem-minerada enquanto o honesto falhava (pedido do
    /// dono, 15/11/2026, a forma mais segura, no lugar de conferir o `receiptsRoot`, que tambem dependeria do cabecalho de
    /// tres). Falha: o recibo de tres, nenhum recibo diferente e nenhuma testemunha contra, porque a falha forjada leva o dono
    /// a reenviar e pagar duas vezes. No resto, pendente.
    public func status(of hash: String, chain: Chain) async throws -> TransactionStatus {
        guard let bytes = Hex.decode(hash), bytes.count == 32, hash.hasPrefix("0x") else { throw ReaderError.invalidInput("hash") }
        let (pool, providers) = try await eligible(chain)
        let transport = self.transport
        let gathered = try await witnessed(hash, chain: chain, providers: providers, pool: pool, needs: { _ in Self.moneyVotes }) {
            provider -> Receipt? in
            try await self.verify(provider, chain: chain)
            return try Self.parseReceipt(try await Self.call(transport, provider.baseURL, "eth_getTransactionReceipt", [.string(hash)]))
        }
        guard case .found(let receipts, let testimonies, let silent, let support) = gathered else {
            if case .nothing(let unknown) = gathered, unknown { return .notFound }
            return .pending
        }
        // Contra: a testemunha que nao viu a transacao no bloco do recibo e o `null` sem testemunha (a que falhou, um 429).
        // Senao, dois operadores fora do primeiro par aproveitavam a falha passageira de um honesto para forjar o
        // "confirmado" de uma pendente (revisao de seguranca de 14/11/2026); a leitura seguinte resolve o honesto.
        let against: (Receipt) -> Int = { receipt in
            silent - testimonies.count + testimonies.filter { !$0.places(block: receipt.block, blockHash: receipt.blockHash) }.count
        }
        guard let receipt = Quorum.decided(receipts, against: against),
              Self.vouched(receipts: receipts.filter({ $0 == receipt }).count,
                           placing: (testimonies + support).filter({ $0.places(block: receipt.block, blockHash: receipt.blockHash) }).count) else {
            return .pending
        }
        // A falha: alem disso, o mesmo recibo em tres operadores, todos os recibos iguais e todo `null` explicado por uma
        // testemunha que viu a transacao no mesmo bloco, porque a falha forjada leva o dono a reenviar e pagar duas vezes.
        // A testemunha nao conta como voto: ela ve o bloco, e nao o status (auditoria 8, 14/11/2026).
        guard receipt.success else {
            let failed = receipts.count >= Self.moneyVotes && receipts.allSatisfy({ $0 == receipt }) && against(receipt) == 0
            return failed ? .failed(reason: "reverted") : .pending
        }
        // A ponta de dois operadores, a menor: as confirmacoes que a tela mostra nao vem de um so (rodada 1 da auditoria 8).
        let head = try await Quorum.collect(providers, pool: pool, count: 2) { provider in
            try await Self.call(transport, provider.baseURL, "eth_blockNumber", []).quantity("eth_blockNumber")
        }.map(\.value).min() ?? 0
        let confirmations = head >= BigUInt(receipt.block) ? (head - BigUInt(receipt.block)).uint64.map { $0 + 1 } : 0
        return .confirmed(block: receipt.block, confirmations: confirmations)
    }

    /// Recibos iguais de operadores diferentes que um veredito que move dinheiro pede: a falha (o dono reenvia) e o
    /// recebimento conferido (quem vendeu entrega). Com dois, o par sorteado decidia sozinho (auditoria 8, 14/11/2026).
    public static let moneyVotes = 3

    /// Tres operadores atras do recibo que confirma: tres recibos iguais, ou dois e a testemunha de um terceiro que ve a
    /// transacao no mesmo bloco (a publicnode apaga o recibo de mais de uns 2 dias e segue devolvendo a transacao; sem isso, a
    /// ponte e o envio de dias atras ficavam em andamento para sempre). O honesto que falha nao testemunha: dois que combinam
    /// nao confirmam sozinhos a transacao recem-minerada (15/11/2026).
    static func vouched(receipts: Int, placing: Int) -> Bool {
        receipts >= moneyVotes || (receipts >= 2 && receipts + placing >= moneyVotes)
    }

    /// O que um provedor que respondeu sem recibo sabe da transacao pelo hash: nao existe para ele, ainda sem bloco, ou
    /// num bloco (com o hash do bloco e a transacao).
    enum Inclusion: Sendable {
        case unknown
        case waiting
        case mined(block: UInt64, blockHash: String, tx: StrictJSON)

        /// A testemunha viu a transacao neste bloco.
        func places(block: UInt64, blockHash: String) -> Bool {
            if case .mined(let seen, let hash, _) = self { return seen == block && hash == blockHash }
            return false
        }
    }

    /// O resultado de perguntar algo tirado do recibo (`fetch`), com as testemunhas de quem respondeu sem recibo.
    enum Witnessed<T: Sendable>: Sendable {
        /// Ninguem tem o recibo e nenhuma testemunha viu a transacao num bloco. `unknown`: todas que responderam nao a
        /// conhecem (e alguma respondeu).
        case nothing(unknown: Bool)
        /// Os valores encontrados, o que disse cada testemunha que respondeu e quantos responderam sem recibo (`silent`).
        /// Quem chama conta contra o `null` cuja testemunha falhou (`silent - testimonies.count`), no sucesso e na falha.
        /// `support`: o que disseram pelo hash os operadores cujo recibo falhou (o 403 da publicnode na OP, um 429, o
        /// disjuntor), com algum recibo ja achado. So completam os tres atras do recibo (`vouched`) e nunca contam contra
        /// (revisao de seguranca de 15/11/2026).
        case found([T], testimonies: [Inclusion], silent: Int, support: [Inclusion])
    }

    /// Pergunta `fetch` aos provedores (revisao de seguranca de 14/11/2026). A primeira volta para quando o valor
    /// decide sem nenhum `null`, ou com dois `null`: a transacao pendente nao vai a todos os operadores (o hash com o IP).
    /// Com algum `null` e algum valor, pergunta a todos, para que dois operadores que forjam nao decidam antes do honesto
    /// de baixo ser ouvido. Cada um que disse `null` testemunha pelo hash (so ele, que ja viu o hash): nem todo RPC
    /// guarda indice de transacoes antigas (medido em 14/11/2026, a publicnode apaga o recibo depois de uns 2 dias, mas
    /// ainda devolve a transacao com o bloco), e antes os dois `null` davam a transacao antiga por pendente para sempre,
    /// e a fila de nonces travava a conta ("Uma transacao anterior com ETH...", bug de 14/11/2026). So `null` na
    /// primeira volta: com alguma testemunha que viu a transacao num bloco, os outros sao perguntados; senao, para ali.
    ///
    /// `needs`: quantos recibos iguais o valor que decide pede antes de a volta parar. Dois no comum; tres no veredito que
    /// move dinheiro (a falha, que leva a reenviar; o recebimento conferido, que leva a entregar o que foi vendido), para
    /// que o par sorteado na primeira onda nao decida sozinho (auditoria 8, 14/11/2026).
    func witnessed<T: Sendable & Equatable>(_ hash: String, chain: Chain, providers: [Provider], pool: ProviderPool,
                                             needs: @escaping @Sendable (T) -> Int = { _ in 2 },
                                             _ fetch: @escaping @Sendable (Provider) async throws -> T?) async throws -> Witnessed<T> {
        let first = await Quorum.gather(providers, pool: pool, count: providers.count, firstWave: 2, until: { values in
            let found = values.compactMap { $0 }
            if found.isEmpty { return values.count >= 2 }
            guard found.count == values.count, let best = Quorum.decided(found) else { return false }
            return found.filter { $0 == best }.count >= needs(best)
        }, fetch)
        var answers = first.answers
        guard answers.count >= 2 else {
            if answers.isEmpty, let lastError = first.lastError { throw lastError }
            throw ReaderError.notEnoughProviders(needed: 2, got: answers.count)
        }
        var silent = answers.filter { $0.value == nil }.map(\.provider)
        var testimonies = await inclusions(hash, chain: chain, asking: silent, pool: pool)
        if answers.allSatisfy({ $0.value == nil }) {
            guard testimonies.contains(where: { if case .mined = $0 { return true } else { return false } }) else {
                return .nothing(unknown: !testimonies.isEmpty && testimonies.allSatisfy { if case .unknown = $0 { return true } else { return false } })
            }
            let asked = Set(answers.map(\.provider.operatorName))
            let rest = providers.filter { !asked.contains($0.operatorName) }
            let more = await Quorum.gather(rest, pool: pool, count: rest.count, firstWave: 2, fetch).answers
            answers += more
            let quiet = more.filter { $0.value == nil }.map(\.provider)
            silent += quiet
            testimonies += await inclusions(hash, chain: chain, asking: quiet, pool: pool)
        }
        // Algum recibo achado: quem falhou no recibo testemunha pelo hash. A transacao esta num bloco, e o hash ja nao e so
        // deste aparelho (revisao de seguranca de 15/11/2026).
        var support: [Inclusion] = []
        if answers.contains(where: { $0.value != nil }) {
            let answered = Set(answers.map(\.provider.operatorName))
            let failed = providers.filter { !answered.contains($0.operatorName) }
            support = await inclusions(hash, chain: chain, asking: failed, pool: pool)
        }
        return .found(answers.compactMap(\.value), testimonies: testimonies, silent: silent.count, support: support)
    }

    /// O que cada provedor pedido diz da transacao pelo hash (`Inclusion`), em paralelo. O que falha nao entra aqui;
    /// quem chama conta contra o `null` sem testemunha (`silent - testimonies.count`).
    func inclusions(_ hash: String, chain: Chain, asking providers: [Provider], pool: ProviderPool) async -> [Inclusion] {
        guard !providers.isEmpty else { return [] }
        let transport = self.transport
        let id = hash.lowercased()
        return await Quorum.gather(providers, pool: pool, count: providers.count) { provider -> Inclusion in
            try await self.verify(provider, chain: chain)
            let tx = try await Self.call(transport, provider.baseURL, "eth_getTransactionByHash", [.string(hash)])
            if tx.isNull { return .unknown }
            guard (try? tx.field("hash", "tx").string("tx.hash"))?.lowercased() == id else {
                throw ReaderError.responseMismatch(field: "eth_getTransactionByHash")
            }
            guard let number = tx.optionalField("blockNumber") else { return .waiting }
            guard let block = try number.quantity("tx.blockNumber").uint64,
                  let blockHash = try tx.optionalField("blockHash")?.hexData("tx.blockHash"), blockHash.count == 32
            else { throw ReaderError.malformed(field: "tx.blockHash") }
            return .mined(block: block, blockHash: Hex.encode(blockHash), tx: tx)
        }.answers.map(\.value)
    }

    /// O que a rede diz de uma transacao deste aparelho, pela fila de nonces (quinta passada da auditoria de
    /// 03/11/2026): `seen` so com dois operadores diferentes devolvendo a transacao com esta conta e este nonce;
    /// `unknown` so com a resposta de todos os operadores, nenhum com ela; `partial` no resto (um so a
    /// conhece, ou faltou resposta). Um provedor sozinho nao destrava a conta nem faz a transacao sumir, e dois nos
    /// atrasados nao a dao por perdida enquanto um terceiro a tem (sexta passada). A transacao com o mesmo hash e
    /// outra conta ou outro nonce e resposta mentirosa, e nao conta.
    public enum Sighting: Sendable, Equatable { case seen, unknown, partial }

    public func sighting(_ hash: String, chain: Chain, from: String, nonce: UInt64) async throws -> Sighting {
        guard let bytes = Hex.decode(hash), bytes.count == 32, hash.hasPrefix("0x") else { throw ReaderError.invalidInput("hash") }
        let (pool, providers) = try await eligible(chain)
        let transport = self.transport
        let id = hash.lowercased(), conta = from.lowercased()
        let (answers, _) = await Quorum.gather(providers, pool: pool, count: providers.count, firstWave: 2, until: { values in
            values.filter { $0 }.count >= 2
        }) { (provider: Provider) async throws -> Bool in
            try await self.verify(provider, chain: chain)
            let answer = try await Self.call(transport, provider.baseURL, "eth_getTransactionByHash", [.string(hash)])
            guard !answer.isNull else { return false }
            guard (try? answer.field("hash", "tx").string("tx.hash"))?.lowercased() == id,
                  (try? answer.field("from", "tx").string("tx.from"))?.lowercased() == conta,
                  (try? answer.field("nonce", "tx").quantity("tx.nonce"))?.uint64 == nonce
            else { throw ReaderError.responseMismatch(field: "eth_getTransactionByHash") }
            return true
        }
        let vistas = answers.filter { $0.value }.count
        if vistas >= 2 { return .seen }
        // Desconhecida so com a resposta de todos os operadores da rede: um que falhou, deu 429 ou esta no banco do
        // circuit breaker pode ser justamente o que tem a transacao (setima passada da auditoria de 03/11/2026).
        let todos = Set((rpcProviders[chain.id] ?? []).filter { !wrongNetwork.contains(Self.checkKey(chain, $0)) }.map(\.operatorName))
        let responderam = Set(answers.map(\.provider.operatorName))
        if vistas == 0, answers.count >= 2, responderam == todos { return .unknown }
        return .partial
    }

    /// O resultado de conferir na rede um recebimento que o indexador mostrou.
    public enum IncomingCheck: Sendable, Equatable {
        /// Tres operadores tem o mesmo recibo de sucesso, com o valor chegando a esta conta.
        case confirmed(confirmations: UInt64)
        /// Ainda sem recibo nos RPCs (o indexador pode estar a frente, ou inventando).
        case notFound
        /// O recibo existe, mas nao diz o que o indexador disse (falhou, outro valor,
        /// outro destino).
        case mismatch
        /// Valor que chega por transacao interna: o recibo nao tem como mostrar.
        case unverifiable
    }

    /// Confere em tres operadores um recebimento do historico (auditoria 3, M2): o indexador
    /// e um so, e um indexador comprometido poderia mostrar "+5.000 USDT, confirmada"
    /// que nunca chegou. Token: o recibo tem de ter o `Transfer` do contrato para esta
    /// conta com o valor exato. Moeda nativa: a transacao vai para esta conta com o valor
    /// exato; a que chega por transacao interna nao aparece no recibo e fica sem conferir.
    public func verifyIncoming(chain: Chain, hash: String, owner: EVMAddress, contract: EVMAddress?, amount: BigUInt) async throws -> IncomingCheck {
        guard let bytes = Hex.decode(hash), bytes.count == 32, hash.hasPrefix("0x") else { throw ReaderError.invalidInput("hash") }
        let (pool, providers) = try await eligible(chain)
        let transport = self.transport
        struct Seen: Sendable, Equatable {
            let receipt: Receipt
            let delivered: Bool
        }
        // Sem recibo e `nil`, que nao vota. Quem o disse testemunha pelo hash (`witnessed`): o recibo que decide tem de
        // estar no bloco que ele viu e, na moeda da rede, a transacao dele tem de dizer o mesmo do destino e do valor; a
        // testemunha que diz outra coisa conta contra. Sem isso, dois operadores forjavam o recebimento de um hash que nem
        // existe, ou o de uma transacao antiga antes do honesto de baixo ser ouvido (revisao de seguranca de 14/11/2026).
        let gathered = try await witnessed(hash, chain: chain, providers: providers, pool: pool,
                                           needs: { $0.receipt.success && $0.delivered ? Self.moneyVotes : 2 }) { provider -> Seen? in
            try await self.verify(provider, chain: chain)
            let raw = try await Self.call(transport, provider.baseURL, "eth_getTransactionReceipt", [.string(hash)])
            guard let receipt = try Self.parseReceipt(raw) else { return nil }
            let delivered: Bool
            if let contract {
                delivered = Self.receiptTransfers(raw, contract: contract, to: owner, amount: amount)
            } else {
                let tx = try await Self.call(transport, provider.baseURL, "eth_getTransactionByHash", [.string(hash)])
                let to = try? tx.optionalField("to").map { try Self.address($0, "tx.to") } ?? nil
                let value = try? tx.field("value", "tx").quantity("tx.value")
                delivered = to == owner && value == amount
            }
            return Seen(receipt: receipt, delivered: delivered)
        }
        guard case .found(let values, let testimonies, let silent, _) = gathered else { return .notFound }
        // Contra: o `null` sem testemunha e a testemunha que diz outra coisa (como no `status`).
        let against: (Seen) -> Int = { seen in
            silent - testimonies.count + testimonies.filter { testimony in
                guard testimony.places(block: seen.receipt.block, blockHash: seen.receipt.blockHash) else { return true }
                guard contract == nil, case .mined(_, _, let tx) = testimony else { return false }
                let to = try? tx.optionalField("to").map { try Self.address($0, "tx.to") } ?? nil
                let value = try? tx.field("value", "tx").quantity("tx.value")
                return (to == owner && value == amount) != seen.delivered
            }.count
        }
        // Recibos diferentes: discordancia. Recibos iguais que so a testemunha segura (um no atrasado numa rede de tres):
        // ainda nao conferido, e a tela tenta de novo.
        guard let seen = Quorum.decided(values, against: against) else {
            if values.contains(where: { $0 != values[0] }) { throw ReaderError.providersDisagree(field: "incoming") }
            return .notFound
        }
        let receipt = seen.receipt
        guard receipt.success else { return .mismatch }
        guard seen.delivered else { return contract == nil ? .unverifiable : .mismatch }
        // O "conferido" leva quem vendeu a entregar: o mesmo recibo em tres operadores, e nao so no par sorteado. Sem o
        // terceiro (um fora do ar, ou o que nao guarda recibos antigos), fica sem conferir agora (auditoria 8, 14/11/2026).
        let votes = values.filter { $0 == seen }.count
        guard votes >= Self.moneyVotes else { throw ReaderError.notEnoughProviders(needed: Self.moneyVotes, got: votes) }
        // A ponta de dois operadores, a menor: as confirmacoes que a tela mostra nao vem de um so (rodada 1 da auditoria 8).
        let head = try await Quorum.collect(providers, pool: pool, count: 2) { provider in
            try await Self.call(transport, provider.baseURL, "eth_blockNumber", []).quantity("eth_blockNumber")
        }.map(\.value).min() ?? 0
        let confirmations = head >= BigUInt(receipt.block) ? (head - BigUInt(receipt.block)).uint64.map { $0 + 1 } ?? 0 : 0
        return .confirmed(confirmations: confirmations)
    }

    /// `Transfer(address,address,uint256)`.
    static let transferTopic = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"

    /// O recibo tem o `Transfer` do contrato para a conta, com o valor exato?
    static func receiptTransfers(_ receipt: StrictJSON, contract: EVMAddress, to owner: EVMAddress, amount: BigUInt) -> Bool {
        guard let logs = try? receipt.field("logs", "receipt").array("receipt.logs") else { return false }
        let ownerTopic = "0x" + String(repeating: "0", count: 24) + Hex.encode(owner.bytes)
        return logs.contains { log in
            guard let address = try? Self.address(log.field("address", "log"), "log.address"), address == contract,
                  let topics = try? log.field("topics", "log").array("log.topics"), topics.count == 3,
                  (try? topics[0].string("topic0").lowercased()) == transferTopic,
                  (try? topics[2].string("topic2").lowercased()) == ownerTopic.lowercased(),
                  let data = try? log.field("data", "log").hexData("log.data"), data.count == 32
            else { return false }
            return BigUInt(bigEndian: data) == amount
        }
    }

    /// Um recibo com os logs, igual em dois provedores (mesmo bloco, status e logs).
    public struct ReceiptLogs: Sendable, Equatable {
        public let success: Bool
        public let block: UInt64
        /// O hash do bloco, que a testemunha de fora do par confere (`inclusion`).
        public let blockHash: String
        public let logs: [TradeSimulatedLog]
    }

    /// O recibo e os logs de uma transacao, em dois RPCs concordando; `nil` se ainda nao
    /// ha recibo. A ponte confere por aqui o evento de entrega no destino.
    /// `votes`: recibos iguais de operadores diferentes que o valor pede. Tres (`moneyVotes`) no que leva o dono a refazer ou a
    /// dar por chegado: o "devolvido" e o "entregue" do Across (rodada 1 da auditoria 8). No resto, dois e tres operadores atras
    /// do recibo, como o `status(of:)` (`vouched`, 15/11/2026).
    public func receiptLogs(chain: Chain, hash: String, votes: Int = 2) async throws -> ReceiptLogs? {
        guard let bytes = Hex.decode(hash), bytes.count == 32, hash.hasPrefix("0x") else { throw ReaderError.invalidInput("hash") }
        let (pool, providers) = try await eligible(chain)
        let transport = self.transport
        // Sem recibo e `nil`, que nao vota: dois nos sem indice antigo deixavam a ponte em andamento para sempre. Quem o
        // disse testemunha pelo hash (`witnessed`), e a que nao viu a transacao no bloco do recibo conta contra.
        let gathered = try await witnessed(hash, chain: chain, providers: providers, pool: pool, needs: { _ in max(votes, Self.moneyVotes) }) { provider -> ReceiptLogs? in
            try await self.verify(provider, chain: chain)
            let raw = try await Self.call(transport, provider.baseURL, "eth_getTransactionReceipt", [.string(hash)])
            guard let receipt = try Self.parseReceipt(raw) else { return nil }
            let logs = try raw.field("logs", "receipt").array("receipt.logs").map { log -> TradeSimulatedLog in
                let address = try Self.address(log.field("address", "log"), "log.address")
                let topics = try log.field("topics", "log").array("log.topics").map { try $0.hexData("log.topic") }
                return TradeSimulatedLog(address: address, topics: topics, data: try log.field("data", "log").hexData("log.data"))
            }
            return ReceiptLogs(success: receipt.success, block: receipt.block, blockHash: receipt.blockHash, logs: logs)
        }
        guard case .found(let values, let testimonies, let silent, let support) = gathered else { return nil }
        let against: (ReceiptLogs) -> Int = { logs in
            silent - testimonies.count + testimonies.filter { !$0.places(block: logs.block, blockHash: logs.blockHash) }.count
        }
        if let logs = Quorum.decided(values, against: against) {
            let count = values.filter { $0 == logs }.count
            let placing = (testimonies + support).filter { $0.places(block: logs.block, blockHash: logs.blockHash) }.count
            guard count >= votes, votes >= Self.moneyVotes || Self.vouched(receipts: count, placing: placing) else {
                throw ReaderError.notEnoughProviders(needed: max(votes, Self.moneyVotes), got: count + placing)
            }
            return logs
        }
        if values.contains(where: { $0 != values[0] }) { throw ReaderError.providersDisagree(field: "receipt-logs") }
        return nil
    }

    // MARK: Historico

    /// Os ultimos movimentos da conta na rede, pelo indexador publico (Blockscout; na
    /// Avalanche, Routescan; na Base, Arbitrum, Polygon e BNB Chain, Alchemy).
    /// O endereco vai no caminho do GET no Blockscout e no Routescan, que nao tem consulta
    /// por POST (docs/seguranca.md §5.3); na Alchemy, no corpo do POST.
    public func history(chain: Chain, address: EVMAddress) async throws -> ActivityPage {
        guard chain.family == .evm else { throw ReaderError.invalidInput("rede nao EVM") }
        guard let providers = historyProviders[chain.id], !providers.isEmpty else {
            throw ReaderError.unsupported("historico sem indexador publico nesta rede")
        }
        let pool = self.pool("history-" + chain.id, providers)
        let transport = self.transport
        let available = await pool.available()
        return try await Quorum.first(available, pool: pool) { provider in
            // As transacoes sao obrigatorias. As transferencias de token, se o indexador nao
            // entregar (o Blockscout da Polygon passa de 30 s em conta muito movimentada),
            // a pagina sai marcada como parcial: os envios do dono continuam aparecendo
            // pelas transacoes.
            if provider.name == "alchemy" {
                // A Alchemy lista so o que de fato se moveu: transacao revertida nao
                // aparece (conferido na Base em 15/10/2026 e na BNB Chain em 16/10/2026).
                // Uma consulta por categoria e lado: as "saidas" de token falsas do
                // envenenamento nao empurram os envios do dono para fora da pagina. As
                // transacoes do dono sao obrigatorias; tokens, internas e taxas, opcionais.
                @Sendable func query(_ side: String, _ category: String) async throws -> StrictJSON {
                    try await Self.call(transport, provider.baseURL, "alchemy_getAssetTransfers", [.object([
                        side: .string(address.checksummed), "category": .array([.string(category)]),
                        "order": .string("desc"), "withMetadata": .bool(true), "excludeZeroValue": .bool(false),
                        "maxCount": .string("0x32"),
                    ])])
                }
                // So a Ethereum e a Polygon tem a categoria `internal` na Alchemy; na
                // Arbitrum e na BNB Chain ela recusa o pedido, entao nem e feito.
                @Sendable func internalTransfers() async -> StrictJSON? {
                    guard Self.alchemyInternalChains.contains(chain.id) else { return nil }
                    return try? await query("toAddress", "internal")
                }
                async let sent = query("fromAddress", "external")
                async let received = query("toAddress", "external")
                async let tokensIn = try? query("toAddress", "erc20")
                async let tokensOut = try? query("fromAddress", "erc20")
                async let internals = internalTransfers()
                let outgoing = try await sent
                let incoming = try await received
                let receipts = await Self.alchemyReceipts(transport, provider.baseURL, sent: outgoing)
                let fees = receipts.mapValues(\.fee)
                let tokens = [await tokensIn, await tokensOut]
                let tokenLists = tokens.compactMap { $0 }
                let complete = !tokens.contains { $0 == nil }
                let inner = await internals
                let page = try Self.parseAlchemyHistory(
                    chain: chain, owner: address, transactions: [outgoing, incoming], tokenTransfers: tokenLists,
                    complete: complete, internals: inner, fees: fees
                )
                // BNB Chain: as falhas do dono e o BNB que um contrato mandou para ele, que
                // a Alchemy nao lista (`EVMHistoryRecovery.swift`). Opcional como as taxas.
                guard Self.alchemyRecoveryChains.contains(chain.id) else { return page }
                let recovered = await self.recoverAlchemyHistory(
                    chain: chain, owner: address, url: provider.baseURL, sent: outgoing, received: incoming,
                    tokenTransfers: tokenLists, receipts: receipts, page: page
                )
                guard !recovered.isEmpty else { return page }
                return try Self.parseAlchemyHistory(
                    chain: chain, owner: address, transactions: [outgoing, incoming], tokenTransfers: tokenLists,
                    complete: complete && !recovered.incomplete, internals: inner, fees: fees,
                    extraRows: recovered.rows, extraInternals: recovered.internals
                )
            }
            if provider.name == "routescan" {
                let base = provider.baseURL
                let common = [("module", "account"), ("address", address.checksummed), ("page", "1"), ("offset", "50"), ("sort", "desc")]
                let txs = try StrictJSON.parse(try await transport.send(.get(base.adding(query: common + [("action", "txlist")]), timeout: 30)))
                let tokens = try? StrictJSON.parse(try await transport.send(.get(base.adding(query: common + [("action", "tokentx")]), timeout: 30)))
                let internals = try? StrictJSON.parse(try await transport.send(.get(base.adding(query: common + [("action", "txlistinternal")]), timeout: 30)))
                return try Self.parseEtherscanHistory(
                    chain: chain, owner: address, transactions: txs,
                    tokenTransfers: tokens ?? .object(["status": .string("1"), "result": .array([])]), complete: tokens != nil,
                    internals: internals
                )
            }
            let path = "addresses/" + address.checksummed
            let txs = try StrictJSON.parse(try await transport.send(.get(provider.baseURL.adding(path: path + "/transactions"), timeout: 30)))
            let tokens = try? StrictJSON.parse(try await transport.send(
                .get(provider.baseURL.adding(path: path + "/token-transfers").adding(query: [("type", "ERC-20")]), timeout: 30)
            ))
            // O ETH que volta de uma troca de token por ETH chega por transacao interna (o
            // roteador manda), que nao esta em `/transactions`. Opcional como os tokens.
            let internals = try? StrictJSON.parse(try await transport.send(.get(provider.baseURL.adding(path: path + "/internal-transactions"), timeout: 30)))
            return try Self.parseBlockscoutHistory(
                chain: chain, owner: address, transactions: txs, tokenTransfers: tokens ?? .object(["items": .array([])]), complete: tokens != nil,
                internals: internals
            )
        }
    }

    // MARK: Provedores

    private func pool(_ key: String, _ providers: [Provider]) -> ProviderPool {
        if let existing = pools[key] { return existing }
        let created = ProviderPool(providers, draws: transport.drawsProviders)
        pools[key] = created
        return created
    }

    /// Os RPCs da rede que nao divergiram no chainId nesta sessao, na ordem de preferencia.
    private func eligible(_ chain: Chain) async throws -> (pool: ProviderPool, providers: [Provider]) {
        guard chain.family == .evm, chain.evmChainID != nil, let list = rpcProviders[chain.id], !list.isEmpty else {
            throw ReaderError.invalidInput("rede sem RPC")
        }
        let pool = self.pool(chain.id, list)
        let providers = await pool.available().filter { !wrongNetwork.contains(Self.checkKey(chain, $0)) }
        guard !providers.isEmpty else { throw ReaderError.wrongNetwork }
        return (pool, providers)
    }

    /// A chave da conferencia de chainId: a rede e a URL do provedor (dois provedores com o
    /// mesmo nome e URLs diferentes, como os de leitura e os de simulacao, sao conferidos cada um).
    static func checkKey(_ chain: Chain, _ provider: Provider) -> String {
        chain.id + "|" + provider.baseURL.absoluteString
    }

    /// `eth_chainId` do provedor contra o compilado, uma vez por sessao. Falha de
    /// transporte nao conta como conferido: tenta de novo na proxima.
    func verify(_ provider: Provider, chain: Chain) async throws {
        let key = Self.checkKey(chain, provider)
        guard !wrongNetwork.contains(key) else { throw ReaderError.wrongNetwork }
        let task: Task<Bool, Error>
        if let existing = chainIDChecks[key] {
            task = existing
        } else {
            let transport = self.transport
            let expected = BigUInt(chain.evmChainID ?? 0)
            task = Task { try await Self.call(transport, provider.baseURL, "eth_chainId", []).quantity("eth_chainId") == expected }
            chainIDChecks[key] = task
        }
        let matches: Bool
        do {
            matches = try await task.value
        } catch {
            chainIDChecks[key] = nil
            throw error
        }
        guard matches else {
            wrongNetwork.insert(key)
            throw ReaderError.wrongNetwork
        }
    }

    // MARK: Leituras

    struct PlannedCall: Sendable {
        let to: EVMAddress
        let value: BigUInt
        let data: [UInt8]
        let codeTarget: EVMAddress
        let stateOverride: StrictJSON?
    }

    static func check(_ intent: EVMReadIntent, chain: Chain) throws {
        switch intent {
        case .native: return
        case .token(let token, _, _), .approve(let token, _, _), .revoke(let token, _):
            guard token.chain.id == chain.id else { throw ReaderError.invalidInput("token de outra rede") }
        }
    }

    private func plannedCall(
        _ intent: EVMReadIntent, chain: Chain, account: EVMAddress, pool: ProviderPool, providers: [Provider]
    ) async throws -> PlannedCall {
        switch intent {
        case .native(let to, let amount):
            return PlannedCall(to: to, value: amount, data: [], codeTarget: to, stateOverride: nil)
        case .token(let token, let to, let amount):
            return PlannedCall(to: token.contract, value: 0, data: ERC20.transfer(to: to, amount: amount), codeTarget: to, stateOverride: nil)
        case .revoke(let token, let spender):
            return PlannedCall(to: token.contract, value: 0, data: ERC20.approve(spender: spender, amount: 0), codeTarget: spender, stateOverride: nil)
        case .approve(let token, let spender, let amount):
            let value: BigUInt
            switch amount {
            case .exact(let exact): value = exact
            case .unlimited: value = .uint256Max
            }
            var override: StrictJSON?
            if EVMPlanner.requiresZeroFirstApproval(token) {
                let current = try await callUInt256(
                    chain, token.contract, ERC20.allowance(owner: account, spender: spender), block: "latest", field: "allowance",
                    pool: pool, providers: providers
                )
                if !current.isZero {
                    override = try Self.zeroAllowanceOverride(token: token, owner: account, spender: spender)
                }
            }
            return PlannedCall(to: token.contract, value: 0, data: ERC20.approve(spender: spender, amount: value), codeTarget: spender, stateOverride: override)
        }
    }

    /// State override que zera `allowed[dono][spender]` so para a estimativa:
    /// `keccak256(spender . keccak256(dono . slot))`.
    static func zeroAllowanceOverride(token: EVMToken, owner: EVMAddress, spender: EVMAddress) throws -> StrictJSON {
        let contract = Hex.encode(token.contract.bytes)
        guard let entry = allowanceSlots.first(where: { $0.chainID == token.chain.evmChainID && $0.contract == contract }) else {
            throw ReaderError.unsupported("token sem slot de allowance conhecido")
        }
        let slotWord = BigUInt(entry.slot).bigEndianBytes(padTo: 32) ?? []
        let inner = Hash.keccak256([UInt8](repeating: 0, count: 12) + owner.bytes + slotWord)
        let key = Hash.keccak256([UInt8](repeating: 0, count: 12) + spender.bytes + inner)
        return .object([
            token.contract.checksummed: .object([
                "stateDiff": .object([Hex.encode(key, prefix: true): .string(Hex.encode([UInt8](repeating: 0, count: 32), prefix: true))]),
            ]),
        ])
    }

    /// Um bloco recente e fixo para as leituras que dois provedores precisam confirmar: a
    /// ponta de dois provedores diferentes, a menor das duas, menos o recuo da rede. Com a
    /// ponta de um so, esse provedor fixaria as leituras num bloco antigo, e os dois
    /// concordariam sobre saldo, codigo e allowance que ja nao valem (auditoria de
    /// 16/10/2026, B2).
    private func pinnedBlock(_ chain: Chain, pool: ProviderPool, providers: [Provider]) async throws -> String {
        let transport = self.transport
        let heads = try await Quorum.collect(providers, pool: pool, count: 2) { provider in
            try await self.verify(provider, chain: chain)
            return try await Self.call(transport, provider.baseURL, "eth_blockNumber", []).quantity("eth_blockNumber")
        }
        return try Self.pin(heads: heads.map(\.value), chain: chain).hexString
    }

    /// Quantos blocos as pontas de dois provedores podem diferir: o triplo do recuo do
    /// pin, uns 30 s na maior parte das redes (na Linea, de bloco irregular, seis blocos).
    /// Dois nos em dia ficam a um ou dois blocos um do outro; mais que isso e no parado ou
    /// mentindo, e o pin pela ponta dele ficaria velho.
    static func maxHeadGap(_ chain: Chain) -> UInt64 { 3 * pinLag(chain) }

    /// O bloco fixado a partir das pontas: a menor, menos o recuo. Pontas longe demais uma
    /// da outra, recusa.
    static func pin(heads: [BigUInt], chain: Chain) throws -> BigUInt {
        guard heads.count >= 2, let low = heads.min(), let high = heads.max() else {
            throw ReaderError.notEnoughProviders(needed: 2, got: heads.count)
        }
        guard high - low <= BigUInt(maxHeadGap(chain)) else { throw ReaderError.providersDisagree(field: "eth_blockNumber") }
        let lag = BigUInt(pinLag(chain))
        guard low > lag else { throw ReaderError.implausibleValue(field: "eth_blockNumber") }
        return low - lag
    }

    private func pendingNonces(_ chain: Chain, account: EVMAddress, pool: ProviderPool, providers: [Provider]) async throws -> [UInt64] {
        let transport = self.transport
        return try await Quorum.collect(providers, pool: pool, count: 2) { provider in
            try await self.verify(provider, chain: chain)
            let result = try await Self.call(transport, provider.baseURL, "eth_getTransactionCount", [.string(account.checksummed), .string("pending")])
            guard let nonce = try result.quantity("eth_getTransactionCount").uint64 else {
                throw ReaderError.implausibleValue(field: "eth_getTransactionCount")
            }
            return nonce
        }.map(\.value)
    }

    /// Quantas transacoes da conta ja entraram num bloco ate o bloco fixado (`eth_getTransactionCount` nele), igual em
    /// dois operadores. E estado, e nao indice de transacoes: todo no completo responde, ate pela transacao de meses
    /// atras. A poda da fila de nonces da por resolvida toda entrada abaixo dele (revisao de seguranca de 14/11/2026).
    public func minedNonce(chain: Chain, account: EVMAddress) async throws -> UInt64 {
        let (pool, providers) = try await eligible(chain)
        let pin = try await pinnedBlock(chain, pool: pool, providers: providers)
        let transport = self.transport
        // O primeiro par de acordo decide. Se ele discordar, todos respondem e vale o menor valor com dois votos: dois
        // operadores fora do primeiro par nao inflam o nonce contra um honesto (revisao de seguranca de 14/11/2026).
        let (answers, lastError) = await Quorum.gather(providers, pool: pool, count: providers.count, firstWave: 2, until: { values in
            values.count == 2 && values[0] == values[1]
        }) { (provider: Provider) async throws -> UInt64 in
            try await self.verify(provider, chain: chain)
            let result = try await Self.call(transport, provider.baseURL, "eth_getTransactionCount", [.string(account.checksummed), .string(pin)])
            guard let nonce = try result.quantity("eth_getTransactionCount").uint64 else {
                throw ReaderError.implausibleValue(field: "eth_getTransactionCount")
            }
            return nonce
        }
        let values = answers.map(\.value)
        guard let mined = values.filter({ value in values.filter { $0 == value }.count >= 2 }).min() else {
            if answers.isEmpty, let lastError { throw lastError }
            throw ReaderError.providersDisagree(field: "eth_getTransactionCount")
        }
        return mined
    }

    private func feeReadings(_ chain: Chain, pool: ProviderPool, providers: [Provider]) async throws -> (BigUInt, EVMPriorityFees) {
        let transport = self.transport
        let (answers, lastError) = await Quorum.gather(providers, pool: pool, count: 2) { provider in
            try await self.verify(provider, chain: chain)
            let result = try await Self.call(
                transport, provider.baseURL, "eth_feeHistory",
                [.string("0xa"), .string("latest"), .array([.int(25), .int(50), .int(75)])]
            )
            return try Self.parseFeeHistory(result)
        }
        // Duas fontes, e a mediana de cada numero (com duas, a media): um provedor que
        // infla a baseFee ou a gorjeta leva no maximo metade do exagero para o plano, e os
        // tetos do perfil da rede limitam o resto (auditoria 2, B1).
        guard answers.count >= 2 else {
            if answers.isEmpty, let lastError { throw lastError }
            throw ReaderError.notEnoughProviders(needed: 2, got: answers.count)
        }
        let values = answers.map(\.value)
        let baseFee = Self.median(values.map(\.baseFee))
        let tips = EVMPriorityFees(
            slow: Self.median(values.map(\.tips.slow)),
            normal: Self.median(values.map(\.tips.normal)),
            fast: Self.median(values.map(\.tips.fast))
        )
        return (baseFee, tips)
    }

    /// A mediana; com numero par de valores, a media dos dois do meio, para cima.
    static func median(_ values: [BigUInt]) -> BigUInt {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[middle] }
        return (sorted[middle - 1] + sorted[middle] + 1) / 2
    }

    private func estimateGas(_ chain: Chain, from: EVMAddress, call: PlannedCall, pool: ProviderPool, providers: [Provider]) async throws -> UInt64 {
        let transport = self.transport
        var object: [String: StrictJSON] = [
            "from": .string(from.checksummed), "to": .string(call.to.checksummed),
            "data": .string(Hex.encode(call.data, prefix: true)),
        ]
        if !call.value.isZero { object["value"] = .string(call.value.hexString) }
        var params: [StrictJSON] = [.object(object)]
        if let override = call.stateOverride { params += [.string("latest"), override] }
        let frozen = params
        // Duas estimativas e a menor: um provedor que infla o gas nao sobe a taxa maxima
        // nem o saldo exigido; o plano ainda soma 20% de folga (auditoria 2, B1).
        let estimates = try await Quorum.collect(providers, pool: pool, count: 2) { provider in
            try await self.verify(provider, chain: chain)
            let result = try await Self.call(transport, provider.baseURL, "eth_estimateGas", frozen)
            guard let gas = try result.quantity("eth_estimateGas").uint64, gas >= 21_000, gas <= EVMTransaction.maxGasLimit else {
                throw ReaderError.implausibleValue(field: "eth_estimateGas")
            }
            return gas
        }.map(\.value)
        return estimates.min() ?? 0
    }

    private func hasCode(_ chain: Chain, _ address: EVMAddress, block: String, pool: ProviderPool, providers: [Provider]) async throws -> Bool {
        let transport = self.transport
        return try await Quorum.agree(providers, pool: pool, field: "eth_getCode") { provider in
            try await self.verify(provider, chain: chain)
            let code = try await Self.call(transport, provider.baseURL, "eth_getCode", [.string(address.checksummed), .string(block)])
                .hexData("eth_getCode")
            return !code.isEmpty
        }
    }

    private func nativeBalance(_ chain: Chain, _ address: EVMAddress, block: String, pool: ProviderPool, providers: [Provider]) async throws -> BigUInt {
        let transport = self.transport
        return try await Quorum.agree(providers, pool: pool, field: "eth_getBalance") { provider in
            try await self.verify(provider, chain: chain)
            return try await Self.call(transport, provider.baseURL, "eth_getBalance", [.string(address.checksummed), .string(block)])
                .quantity("eth_getBalance")
        }
    }

    private func callUInt256(
        _ chain: Chain, _ contract: EVMAddress, _ data: [UInt8], block: String, field: String, pool: ProviderPool, providers: [Provider]
    ) async throws -> BigUInt {
        let transport = self.transport
        let request: StrictJSON = .object(["to": .string(contract.checksummed), "data": .string(Hex.encode(data, prefix: true))])
        return try await Quorum.agree(providers, pool: pool, field: field) { provider in
            try await self.verify(provider, chain: chain)
            let returned = try await Self.call(transport, provider.baseURL, "eth_call", [request, .string(block)]).hexData(field)
            do { return try ERC20.decodeUInt256(returned) } catch { throw ReaderError.malformed(field: field) }
        }
    }

    /// Taxa L1 das redes OP Stack: `getL1FeeUpperBound(tamanho)`, com o tamanho maximo
    /// que a transacao sem assinatura pode ter (o oraculo soma a assinatura). O maior de
    /// dois provedores, com teto de sanidade. Zero so vale onde o perfil da rede diz que
    /// o oraculo responde zero (Celo e X Layer).
    private func l1DataFee(
        _ chain: Chain, call: PlannedCall, mayBeZero: Bool, pool: ProviderPool, providers: [Provider]
    ) async throws -> BigUInt {
        let size = Self.unsignedSizeUpperBound(dataCount: call.data.count)
        let data = try Self.l1FeeUpperBound.encodeCall([.uint(BigUInt(size))])
        let request: StrictJSON = .object(["to": .string(Self.gasPriceOracle.checksummed), "data": .string(Hex.encode(data, prefix: true))])
        let transport = self.transport
        let (answers, lastError) = await Quorum.gather(providers, pool: pool, count: 2) { provider in
            try await self.verify(provider, chain: chain)
            let returned = try await Self.call(transport, provider.baseURL, "eth_call", [request, .string("latest")]).hexData("getL1FeeUpperBound")
            do { return try ERC20.decodeUInt256(returned) } catch { throw ReaderError.malformed(field: "getL1FeeUpperBound") }
        }
        guard let fee = answers.map(\.value).max() else { throw lastError ?? ReaderError.notEnoughProviders(needed: 1, got: 0) }
        guard mayBeZero || !fee.isZero, fee <= Self.maxL1DataFee else { throw ReaderError.implausibleValue(field: "getL1FeeUpperBound") }
        return fee
    }

    /// Tamanho maximo do RLP de um tipo 2 sem assinatura: prefixo de tipo e de lista,
    /// chainId, nonce, gorjeta, maxFee, gas, to, value, data e access list vazia, cada
    /// inteiro no maior tamanho que o RLP permite.
    static func unsignedSizeUpperBound(dataCount: Int) -> Int {
        let dataPrefix = dataCount < 56 ? 1 : (dataCount < 256 ? 2 : 3)
        return 1 + 3 + 9 + 9 + 33 + 33 + 9 + 21 + 33 + dataPrefix + dataCount + 1
    }

    // MARK: JSON-RPC

    /// Uma chamada JSON-RPC. Erro do no vira `ReaderError` sem a mensagem (que pode trazer
    /// endereco e saldo); na transmissao, a mensagem so e classificada.
    static func call(_ transport: ReaderTransport, _ url: URL, _ method: String, _ params: [StrictJSON]) async throws -> StrictJSON {
        let body: StrictJSON = .object([
            "jsonrpc": .string("2.0"), "id": .int(1), "method": .string(method), "params": .array(params),
        ])
        let json = try StrictJSON.parse(try await transport.send(.post(url, body)))
        if let error = json.optionalField("error") {
            let code = (try? error.field("code", "error").int64("error.code")).map(String.init) ?? "rpc"
            let message = (try? error.field("message", "error").string("error.message")) ?? ""
            // A chamada que reverte vem antes do limite de taxa: o texto do revert e do contrato,
            // e um "rate limit exceeded" ou "quota" nele derrubava o provedor no circuit breaker
            // como se fosse um 429 (segunda revisao, 02/12/2026). A transmissao segue sendo
            // classificada abaixo.
            if method != "eth_sendRawTransaction", code == "3" || message.lowercased().contains("revert") { throw ReaderError.executionReverted }
            // Cota esgotada ou limite de taxa do plano gratuito: e o provedor que esta
            // indisponivel, nao a pergunta que nao tem resposta. Conta como falha de
            // transporte, e o circuit breaker o tira por um minuto.
            if Self.isRateLimit(code: code, message: message) { throw HTTPClient.Failure.status(429) }
            if method == "eth_sendRawTransaction" {
                throw ReaderError.broadcastRejected(BroadcastRejection.evm(message: message), code: ReaderError.sanitized(code))
            }
            throw ReaderError.providerError(code: ReaderError.sanitized(code))
        }
        guard let result = json.objectValue?["result"] else { throw ReaderError.malformed(field: method + ".result") }
        return result
    }

    /// -32005 e "limit exceeded" na EIP-1474; os agregadores gratuitos usam outros
    /// codigos com a mesma ideia no texto ("usage limit", "free plan", "rate limit").
    static func isRateLimit(code: String, message: String) -> Bool {
        if code == "-32005" { return true }
        let text = message.lowercased()
        return ["rate limit", "usage limit", "request limit", "too many requests", "free plan", "quota", "upgrade to paid"]
            .contains { text.contains($0) }
    }

    // MARK: Parse

    /// `eth_feeHistory`: a baseFee do proximo bloco (o ultimo item de `baseFeePerGas`,
    /// que a especificacao diz ser o bloco seguinte ao mais novo) e, por percentil, a
    /// mediana das gorjetas dos 10 blocos.
    static func parseFeeHistory(_ result: StrictJSON) throws -> (baseFee: BigUInt, tips: EVMPriorityFees) {
        let baseFees = try result.field("baseFeePerGas", "eth_feeHistory").array("eth_feeHistory.baseFeePerGas")
        guard let next = baseFees.last else { throw ReaderError.malformed(field: "eth_feeHistory.baseFeePerGas") }
        let baseFee = try next.quantity("eth_feeHistory.baseFeePerGas")
        let rewards = try result.field("reward", "eth_feeHistory").array("eth_feeHistory.reward")
        var columns: [[BigUInt]] = [[], [], []]
        for block in rewards {
            let row = try block.array("eth_feeHistory.reward")
            guard row.count == 3 else { throw ReaderError.malformed(field: "eth_feeHistory.reward") }
            for index in 0..<3 { columns[index].append(try row[index].quantity("eth_feeHistory.reward")) }
        }
        func median(_ values: [BigUInt]) -> BigUInt {
            guard !values.isEmpty else { return 0 }
            return values.sorted()[(values.count - 1) / 2]
        }
        return (baseFee, EVMPriorityFees(slow: median(columns[0]), normal: median(columns[1]), fast: median(columns[2])))
    }

    struct Receipt: Sendable, Equatable {
        let block: UInt64
        let blockHash: String
        let success: Bool
    }


    /// Recibo ou `nil` (ainda sem bloco).
    static func parseReceipt(_ result: StrictJSON) throws -> Receipt? {
        if result.isNull { return nil }
        let status = try result.field("status", "receipt").quantity("receipt.status")
        guard status <= 1 else { throw ReaderError.malformed(field: "receipt.status") }
        guard let block = try result.field("blockNumber", "receipt").quantity("receipt.blockNumber").uint64 else {
            throw ReaderError.malformed(field: "receipt.blockNumber")
        }
        let blockHash = try result.field("blockHash", "receipt").hexData("receipt.blockHash")
        guard blockHash.count == 32 else { throw ReaderError.malformed(field: "receipt.blockHash") }
        return Receipt(block: block, blockHash: Hex.encode(blockHash), success: status == 1)
    }

    static func address(_ json: StrictJSON, _ path: String) throws -> EVMAddress {
        do { return try EVMAddress(try json.string(path)) } catch { throw ReaderError.malformed(field: path) }
    }

    /// Um movimento de uma transacao, antes de virar item: nativo ou token, com o sinal
    /// em relacao ao dono.
    struct Movement {
        let key: String
        let asset: Asset?
        let amount: BigUInt
        let outgoing: Bool
        let incoming: Bool
        let counterparty: EVMAddress?
    }

    struct TransactionRow {
        let hash: String
        let date: Date
        let status: ActivityItem.Status
        let from: EVMAddress
        let to: EVMAddress?
        let value: BigUInt
        let fee: BigUInt?
    }

    struct TokenRow {
        let hash: String
        let index: String
        let date: Date
        let from: EVMAddress
        let to: EVMAddress
        let contract: EVMAddress
        let amount: BigUInt
    }

    /// Valor nativo movido por um contrato dentro de uma transacao (transacao interna).
    struct InternalRow {
        let hash: String
        let index: String
        let date: Date
        let from: EVMAddress
        let to: EVMAddress
        let value: BigUInt
    }

    /// Blockscout v2: `/addresses/{a}/transactions`, `/token-transfers?type=ERC-20` e,
    /// quando vier, `/internal-transactions`.
    static func parseBlockscoutHistory(
        chain: Chain, owner: EVMAddress, transactions: StrictJSON, tokenTransfers: StrictJSON, complete: Bool = true,
        internals: StrictJSON? = nil
    ) throws -> ActivityPage {
        var rows: [TransactionRow] = []
        for (offset, item) in try transactions.field("items", "transactions").array("transactions.items").enumerated() {
            let path = "transactions.items[\(offset)]"
            let hash = try item.field("hash", path).string(path + ".hash")
            let statusText = item.optionalField("status").flatMap { try? $0.string(path + ".status") }
            let status: ActivityItem.Status = statusText == "ok" ? .confirmed : (statusText == "error" ? .failed : .pending)
            let date = try isoDate(try item.field("timestamp", path).string(path + ".timestamp"), path + ".timestamp")
            let from = try address(try item.field("from", path).field("hash", path + ".from"), path + ".from.hash")
            let to = try item.optionalField("to").map { try address(try $0.field("hash", path + ".to"), path + ".to.hash") }
            let value = try item.field("value", path).decimalString(path + ".value")
            let fee = try item.optionalField("fee").map { try $0.field("value", path + ".fee").decimalString(path + ".fee.value") }
            rows.append(TransactionRow(hash: hash, date: date, status: status, from: from, to: to, value: value, fee: fee))
        }
        var tokens: [TokenRow] = []
        for (offset, item) in try tokenTransfers.field("items", "tokenTransfers").array("tokenTransfers.items").enumerated() {
            let path = "tokenTransfers.items[\(offset)]"
            tokens.append(TokenRow(
                hash: try item.field("transaction_hash", path).string(path + ".transaction_hash"),
                // Inteiro com sinal: o Blockscout da Celo da indice negativo as transferencias
                // de CELO que ele sintetiza (sem log proprio), e isso nao pode derrubar a pagina.
                index: try item.field("log_index", path).int64(path + ".log_index").description,
                date: try isoDate(try item.field("timestamp", path).string(path + ".timestamp"), path + ".timestamp"),
                from: try address(try item.field("from", path).field("hash", path + ".from"), path + ".from.hash"),
                to: try address(try item.field("to", path).field("hash", path + ".to"), path + ".to.hash"),
                contract: try address(try item.field("token", path).field("address_hash", path + ".token"), path + ".token.address_hash"),
                amount: try item.field("total", path).field("value", path + ".total").decimalString(path + ".total.value")
            ))
        }
        // Internas: so as que deram certo, com valor e destino. Item torto sai sozinho, sem
        // derrubar a pagina: elas so completam o que as transacoes ja mostram.
        var inner: [InternalRow] = []
        let internalItems = (try? internals?.field("items", "internals").array("internals.items")) ?? []
        for (offset, item) in internalItems.enumerated() {
            let path = "internals.items[\(offset)]"
            guard (try? item.field("success", path).bool(path + ".success")) != false,
                  let hash = try? item.field("transaction_hash", path).string(path + ".transaction_hash"),
                  let date = try? isoDate(try item.field("timestamp", path).string(path + ".timestamp"), path + ".timestamp"),
                  let from = try? address(try item.field("from", path).field("hash", path + ".from"), path + ".from.hash"),
                  let toField = item.optionalField("to"), let to = try? address(try toField.field("hash", path + ".to"), path + ".to.hash"),
                  let value = try? item.field("value", path).decimalString(path + ".value"), !value.isZero
            else { continue }
            let index = (try? item.field("index", path).int64(path + ".index")).map { "i\($0)" } ?? "i\(offset)"
            inner.append(InternalRow(hash: hash, index: index, date: date, from: from, to: to, value: value))
        }
        return assemble(chain: chain, owner: owner, rows: rows, tokens: tokens, internals: inner, complete: complete)
    }

    /// Formato Etherscan (Routescan na Avalanche): `txlist`, `tokentx` e, quando vier,
    /// `txlistinternal`. Status "0" com texto e erro, nunca lista vazia: o "chain not
    /// supported" que o Routescan passou a dar na Plasma em 01/12/2026 vira "nao atualizou".
    static func parseEtherscanHistory(
        chain: Chain, owner: EVMAddress, transactions: StrictJSON, tokenTransfers: StrictJSON, complete: Bool = true,
        internals: StrictJSON? = nil
    ) throws -> ActivityPage {
        func results(_ json: StrictJSON, _ path: String) throws -> [StrictJSON] {
            let status = try json.field("status", path).string(path + ".status")
            let result = try json.field("result", path)
            // "0" com lista vazia e "nenhuma transacao"; "0" com texto e erro.
            if status != "1" {
                if case .array(let items) = result, items.isEmpty { return [] }
                throw ReaderError.providerError(code: ReaderError.sanitized("etherscan-" + status))
            }
            return try result.array(path + ".result")
        }
        var rows: [TransactionRow] = []
        for (offset, item) in try results(transactions, "txlist").enumerated() {
            let path = "txlist.result[\(offset)]"
            let failed = try item.field("isError", path).string(path + ".isError") == "1"
            let gasUsed = try item.field("gasUsed", path).decimalString(path + ".gasUsed")
            let gasPrice = try item.field("gasPrice", path).decimalString(path + ".gasPrice")
            let toText = try item.field("to", path).string(path + ".to")
            rows.append(TransactionRow(
                hash: try item.field("hash", path).string(path + ".hash"),
                date: try unixDate(try item.field("timeStamp", path).decimalString(path + ".timeStamp"), path + ".timeStamp"),
                status: failed ? .failed : .confirmed,
                from: try address(try item.field("from", path), path + ".from"),
                to: toText.isEmpty ? nil : try address(.string(toText), path + ".to"),
                value: try item.field("value", path).decimalString(path + ".value"),
                fee: gasUsed * gasPrice
            ))
        }
        var tokens: [TokenRow] = []
        for (offset, item) in try results(tokenTransfers, "tokentx").enumerated() {
            let path = "tokentx.result[\(offset)]"
            // O Routescan nao manda `logIndex`; a posicao na lista separa duas transferencias
            // da mesma transacao.
            let index = try item.optionalField("logIndex")?.string(path + ".logIndex") ?? "t\(offset)"
            tokens.append(TokenRow(
                hash: try item.field("hash", path).string(path + ".hash"),
                index: index,
                date: try unixDate(try item.field("timeStamp", path).decimalString(path + ".timeStamp"), path + ".timeStamp"),
                from: try address(try item.field("from", path), path + ".from"),
                to: try address(try item.field("to", path), path + ".to"),
                contract: try address(try item.field("contractAddress", path), path + ".contractAddress"),
                amount: try item.field("value", path).decimalString(path + ".value")
            ))
        }
        var inner: [InternalRow] = []
        let internalItems = (try? internals.map { try results($0, "txlistinternal") }) ?? []
        for (offset, item) in internalItems.enumerated() {
            let path = "txlistinternal.result[\(offset)]"
            guard (try? item.field("isError", path).string(path + ".isError")) != "1",
                  let hash = try? item.field("hash", path).string(path + ".hash"),
                  let stamp = try? item.field("timeStamp", path).decimalString(path + ".timeStamp"), let date = try? unixDate(stamp, path),
                  let from = try? address(try item.field("from", path), path + ".from"),
                  let to = try? address(try item.field("to", path), path + ".to"),
                  let value = try? item.field("value", path).decimalString(path + ".value"), !value.isZero
            else { continue }
            inner.append(InternalRow(hash: hash, index: "i\(offset)", date: date, from: from, to: to, value: value))
        }
        return assemble(chain: chain, owner: owner, rows: rows, tokens: tokens, internals: inner, complete: complete)
    }

    /// Redes em que a Alchemy tem transferencias internas (documentacao da Alchemy,
    /// "Transfers API": so Ethereum e Polygon). Na Arbitrum e na BNB Chain ela responde
    /// -32602 ("The 'internal' category is not supported for this network", conferido em
    /// 16/10/2026).
    static let alchemyInternalChains: Set<String> = ["ethereum", "polygon"]

    /// Alchemy (`alchemy_getAssetTransfers`): cada resposta e uma categoria e um lado.
    /// `external` e a transacao; `erc20`, a transferencia de token, com o indice do evento
    /// no fim do `uniqueId` ("hash:log:12"); `internal`, o valor nativo que um contrato
    /// mandou. O valor exato vem de `rawContract.value` (hex): o campo `value` e um numero
    /// com casas decimais, arredondado, e nunca e lido. Nome e simbolo que o provedor
    /// manda sao ignorados: o ativo vem da lista curada. A Alchemy so lista o que se
    /// moveu, entao tudo sai confirmado; a taxa vem dos recibos (`fees`), quando vierem.
    /// `extraRows` e `extraInternals`: o que a recuperacao achou fora das listas (as
    /// falhas do dono e o BNB mandado por contrato, `EVMHistoryRecovery.swift`).
    static func parseAlchemyHistory(
        chain: Chain, owner: EVMAddress, transactions: [StrictJSON], tokenTransfers: [StrictJSON], complete: Bool = true,
        internals: StrictJSON? = nil, fees: [String: BigUInt] = [:], extraRows: [TransactionRow] = [],
        extraInternals: [InternalRow] = []
    ) throws -> ActivityPage {
        func transfers(_ json: StrictJSON, _ path: String) throws -> [StrictJSON] {
            try json.field("transfers", path).array(path + ".transfers")
        }
        func date(_ item: StrictJSON, _ path: String) throws -> Date {
            let text = try item.field("metadata", path).field("blockTimestamp", path + ".metadata").string(path + ".metadata.blockTimestamp")
            return try isoDate(text, path + ".metadata.blockTimestamp")
        }
        /// `rawContract.value`; nulo so em NFT, que nao e pedido.
        func amount(_ item: StrictJSON, _ path: String) throws -> BigUInt {
            try item.field("rawContract", path).field("value", path + ".rawContract").quantity(path + ".rawContract.value")
        }
        var rows: [TransactionRow] = []
        for (list, json) in transactions.enumerated() {
            for (offset, item) in try transfers(json, "external[\(list)]").enumerated() {
                let path = "external[\(list)][\(offset)]"
                let hash = try item.field("hash", path).string(path + ".hash")
                let from = try address(try item.field("from", path), path + ".from")
                rows.append(TransactionRow(
                    hash: hash, date: try date(item, path), status: .confirmed, from: from,
                    to: try item.optionalField("to").map { try address($0, path + ".to") },
                    value: try amount(item, path),
                    fee: from == owner ? fees[hash.lowercased()] : nil
                ))
            }
        }
        var tokens: [TokenRow] = []
        var seenEvents = Set<String>()
        for (list, json) in tokenTransfers.enumerated() {
            for (offset, item) in try transfers(json, "erc20[\(list)]").enumerated() {
                let path = "erc20[\(list)][\(offset)]"
                let hash = try item.field("hash", path).string(path + ".hash")
                let unique = try item.field("uniqueId", path).string(path + ".uniqueId")
                guard let log = unique.split(separator: ":").last, unique.contains(":log:"), let number = UInt64(log) else {
                    throw ReaderError.malformed(field: path + ".uniqueId")
                }
                let index = "l" + String(number)
                // De e para o proprio dono vem nas duas listas: o mesmo evento conta uma vez.
                guard seenEvents.insert(hash.lowercased() + "|" + index).inserted else { continue }
                tokens.append(TokenRow(
                    hash: hash, index: index, date: try date(item, path),
                    from: try address(try item.field("from", path), path + ".from"),
                    to: try address(try item.field("to", path), path + ".to"),
                    contract: try address(try item.field("rawContract", path).field("address", path + ".rawContract"), path + ".rawContract.address"),
                    amount: try amount(item, path)
                ))
            }
        }
        var inner: [InternalRow] = []
        let internalItems = (try? internals.map { try transfers($0, "internal") }) ?? []
        for (offset, item) in internalItems.enumerated() {
            let path = "internal[\(offset)]"
            guard let hash = try? item.field("hash", path).string(path + ".hash"),
                  let date = try? date(item, path),
                  let from = try? address(try item.field("from", path), path + ".from"),
                  let to = try? address(try item.field("to", path), path + ".to"),
                  let value = try? amount(item, path), !value.isZero
            else { continue }
            inner.append(InternalRow(hash: hash, index: "i\(offset)", date: date, from: from, to: to, value: value))
        }
        return assemble(
            chain: chain, owner: owner, rows: rows + extraRows, tokens: tokens, internals: inner + extraInternals, complete: complete
        )
    }

    /// O que o leitor tira do recibo de uma transacao do dono.
    struct ReceiptFacts: Sendable, Equatable {
        /// `gasUsed` vezes `effectiveGasPrice`, mais `l1Fee` na OP Stack.
        let fee: BigUInt
        /// `status` 0x1; `nil` se o recibo nao trouxe.
        let success: Bool?
        /// Quantos eventos; `nil` se o recibo nao trouxe a lista.
        let logs: Int?
    }

    /// A taxa, o status e os eventos das transacoes do dono, pelos recibos num lote
    /// JSON-RPC so: `gasUsed` vezes `effectiveGasPrice`, mais a taxa da L1 (`l1Fee`) na
    /// OP Stack. Opcional: sem resposta, os itens saem sem a linha da taxa.
    static func alchemyReceipts(_ transport: ReaderTransport, _ url: URL, sent: StrictJSON) async -> [String: ReceiptFacts] {
        guard let items = try? sent.field("transfers", "sent").array("sent.transfers") else { return [:] }
        var hashes: [String] = []
        for item in items {
            guard let hash = try? item.field("hash", "sent").string("sent.hash").lowercased(), !hashes.contains(hash) else { continue }
            hashes.append(hash)
        }
        guard !hashes.isEmpty else { return [:] }
        let batch: StrictJSON = .array(hashes.enumerated().map { id, hash in
            .object(["jsonrpc": .string("2.0"), "id": .int(id), "method": .string("eth_getTransactionReceipt"), "params": .array([.string(hash)])])
        })
        guard let data = try? await transport.send(.post(url, batch)), let json = try? StrictJSON.parse(data) else { return [:] }
        return parseReceipts(json)
    }

    static func parseReceiptFees(_ json: StrictJSON) -> [String: BigUInt] {
        parseReceipts(json).mapValues(\.fee)
    }

    /// As respostas de um lote de `eth_getTransactionReceipt`, pelo hash. Recibo fora do
    /// formato fica de fora.
    static func parseReceipts(_ json: StrictJSON) -> [String: ReceiptFacts] {
        guard let answers = try? json.array("recibos") else { return [:] }
        var out: [String: ReceiptFacts] = [:]
        for answer in answers {
            guard let receipt = answer.optionalField("result"), let facts = receiptFacts(receipt),
                  let hash = try? receipt.field("transactionHash", "recibo").string("recibo.transactionHash")
            else { continue }
            out[hash.lowercased()] = facts
        }
        return out
    }

    static func receiptFacts(_ receipt: StrictJSON) -> ReceiptFacts? {
        guard let used = try? receipt.field("gasUsed", "recibo").quantity("recibo.gasUsed"),
              let price = try? receipt.field("effectiveGasPrice", "recibo").quantity("recibo.effectiveGasPrice")
        else { return nil }
        let l1 = (try? receipt.optionalField("l1Fee")?.quantity("recibo.l1Fee")) ?? 0
        let status: BigUInt? = try? receipt.optionalField("status")?.quantity("recibo.status")
        let success: Bool? = status.flatMap { $0 == 1 ? true : ($0.isZero ? false : nil) }
        let events: [StrictJSON]? = try? receipt.optionalField("logs")?.array("recibo.logs")
        return ReceiptFacts(fee: used * price + l1, success: success, logs: events?.count)
    }

    /// Contratos ERC-20 que sao a propria moeda nativa. Celo: o CELO e nativo e ERC-20
    /// ao mesmo tempo, sem embrulho (docs.celo.org, "Token Duality"): `transfer` no
    /// contrato move o saldo nativo por um precompile, e o indexador mostra esse
    /// movimento como transferencia do token. No historico ele vale como CELO nativo; se
    /// fosse lido como token fora da lista, todo CELO recebido por contrato sumiria como
    /// suspeito.
    static let nativeTokenContracts: [UInt64: EVMAddress] = [
        42220: EVMAddress(bytesUnchecked: [UInt8](hex: "471ece3750da237f93b8e339c536989b8978a438")!),
    ]

    /// Junta transacoes e transferencias de token por hash e aplica as regras de
    /// `ActivityRules`: saiu um ativo e entrou outro na mesma transacao do dono, troca;
    /// recebimento de valor zero, de token fora da lista ou po, suspeito.
    static func assemble(
        chain: Chain, owner: EVMAddress, rows: [TransactionRow], tokens: [TokenRow], internals: [InternalRow] = [], complete: Bool = true
    ) -> ActivityPage {
        let native = Asset.native(chain)
        let nativeContract = chain.evmChainID.flatMap { nativeTokenContracts[$0] }
        var suspicious = SuspiciousSummary()
        var items: [ActivityItem] = []
        let rowsByHash = Dictionary(rows.map { ($0.hash.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let tokensByHash = Dictionary(grouping: tokens, by: { $0.hash.lowercased() })
        // So o valor que chega ao dono: a saida dele ja e a transacao que ele assinou.
        let internalsByHash = Dictionary(grouping: internals.filter { $0.to == owner && $0.from != owner }, by: { $0.hash.lowercased() })
        var hashes = rows.map { $0.hash.lowercased() }
        for hash in tokensByHash.keys where rowsByHash[hash] == nil { hashes.append(hash) }
        for hash in internalsByHash.keys where rowsByHash[hash] == nil && tokensByHash[hash] == nil { hashes.append(hash) }
        var seen = Set<String>()

        for hash in hashes where seen.insert(hash).inserted {
            let row = rowsByHash[hash]
            let sentByOwner = row?.from == owner
            let date = row?.date ?? tokensByHash[hash]?.first?.date ?? internalsByHash[hash]?.first?.date ?? .distantPast
            let status = row?.status ?? .confirmed
            let fee = sentByOwner ? row?.fee : nil
            let explorer = chain.explorerURL(tx: row?.hash ?? tokensByHash[hash]?.first?.hash ?? hash)
            let displayHash = row?.hash ?? tokensByHash[hash]?.first?.hash ?? hash

            var movements: [Movement] = []
            if let row, !row.value.isZero, row.from == owner || row.to == owner {
                let outgoing = row.from == owner
                let incoming = row.to == owner
                movements.append(Movement(
                    key: "native", asset: native, amount: row.value, outgoing: outgoing, incoming: incoming,
                    counterparty: outgoing ? row.to : row.from
                ))
            }
            for inner in internalsByHash[hash] ?? [] {
                movements.append(Movement(
                    key: inner.index, asset: native, amount: inner.value, outgoing: false, incoming: true, counterparty: inner.from
                ))
            }
            for token in tokensByHash[hash] ?? [] where token.from == owner || token.to == owner {
                let isNative = token.contract == nativeContract
                // O mesmo valor ja contado pela transacao (envio nativo direto) nao entra duas vezes.
                if isNative, let row, row.value == token.amount, row.from == token.from, row.to == token.to { continue }
                let asset = isNative ? native : TokenRegistry.find(chainID: chain.id, contract: token.contract.checksummed)
                let outgoing = token.from == owner
                let incoming = token.to == owner
                movements.append(Movement(
                    key: token.index, asset: asset, amount: token.amount, outgoing: outgoing, incoming: incoming,
                    counterparty: outgoing ? token.to : token.from
                ))
            }

            // Recebimentos passam pelo filtro. "Saida" que o dono nao assinou tambem: um
            // contrato qualquer emite `Transfer(dono, sosia, x)` sem permissao nenhuma, e
            // um `transferFrom` de valor zero do token real passa sem allowance
            // (docs/seguranca.md §4.10). Saida real do token real, por um spender
            // aprovado, continua aparecendo.
            var shown: [Movement] = []
            for movement in movements {
                if movement.incoming, !movement.outgoing,
                   let suspicion = ActivityRules.judgeIncoming(asset: movement.asset, amount: movement.amount) {
                    ActivityRules.count(suspicion, in: &suspicious)
                    continue
                }
                if movement.outgoing, !movement.incoming, !sentByOwner {
                    if movement.asset == nil { suspicious.unknownAsset += 1; continue }
                    if movement.amount.isZero { suspicious.zeroValue += 1; continue }
                }
                // Envio do dono de token fora da lista: nao ha ativo curado para mostrar.
                if movement.asset == nil { continue }
                shown.append(movement)
            }

            let outs = shown.filter { $0.outgoing && !$0.incoming }
            let ins = shown.filter { $0.incoming && !$0.outgoing }
            // Troca: o dono assinou, saiu um ativo e entrou outro. Ou a ordem da CoW
            // executada pelo solver: o ativo sai do dono para o contrato de liquidacao e o
            // outro volta dele, na mesma transacao. So esse contrato: um spender qualquer
            // que levasse o token e devolvesse uma migalha nao pode virar "troca".
            let settled = !sentByOwner && outs.first?.counterparty == CoWProtocol.settlement && ins.first?.counterparty == CoWProtocol.settlement
            if sentByOwner || settled, let out = outs.first, let into = ins.first, out.asset != into.asset, let outAsset = out.asset, let inAsset = into.asset {
                items.append(ActivityItem(
                    id: "\(chain.id):\(hash):swap", chainID: chain.id, direction: .swap, asset: outAsset, amount: out.amount,
                    receivedAsset: inAsset, receivedAmount: into.amount, counterparty: nil, date: date, status: status,
                    fee: fee, hash: displayHash, explorerURL: explorer
                ))
                continue
            }
            for movement in shown {
                guard let asset = movement.asset else { continue }
                let direction: ActivityItem.Direction = movement.outgoing && movement.incoming ? .other : (movement.outgoing ? .sent : .received)
                items.append(ActivityItem(
                    id: "\(chain.id):\(hash):\(movement.key)", chainID: chain.id, direction: direction, asset: asset,
                    amount: movement.amount, counterparty: movement.counterparty?.checksummed, date: date, status: status,
                    fee: movement.outgoing ? fee : nil, hash: displayHash, explorerURL: explorer
                ))
            }
            // Chamada do dono sem movimento de valor: aprovacao, revogacao, interacao.
            if shown.isEmpty, sentByOwner, let row {
                items.append(ActivityItem(
                    id: "\(chain.id):\(hash):call", chainID: chain.id, direction: .other, asset: native, amount: 0,
                    counterparty: row.to?.checksummed, date: date, status: status, fee: fee, hash: displayHash, explorerURL: explorer
                ))
            } else if movements.isEmpty, let row, row.to == owner, row.from != owner {
                // Chamada de terceiro para a conta, sem valor: o formato do envenenamento.
                suspicious.zeroValue += 1
            }
        }
        return ActivityRules.page(chainID: chain.id, items: items, suspicious: suspicious, complete: complete)
    }

    static func isoDate(_ text: String, _ path: String) throws -> Date {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: text) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        guard let date = plain.date(from: text) else { throw ReaderError.malformed(field: path) }
        return date
    }

    static func unixDate(_ seconds: BigUInt, _ path: String) throws -> Date {
        guard let value = seconds.uint64, value < 10_000_000_000 else { throw ReaderError.malformed(field: path) }
        return Date(timeIntervalSince1970: TimeInterval(value))
    }
}

extension EVMAddress {
    /// So para constantes compiladas deste arquivo, sempre com 20 bytes.
    init(bytesUnchecked bytes: [UInt8]) {
        self = EVMAddress(bytes: bytes)!
    }
}

/// O que um contrato ERC-20 declara de si, para a previa da moeda custom.
public struct EVMTokenFacts: Sendable, Equatable {
    public let name: String
    public let symbol: String
    public let decimals: Int
    /// Os dois provedores que concordaram nas casas decimais.
    public let sources: [String]
}
