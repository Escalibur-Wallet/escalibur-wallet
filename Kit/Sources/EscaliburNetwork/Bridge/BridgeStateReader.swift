import EscaliburChains
import EscaliburCore
import Foundation

// O estado publico que o plano de ponte precisa, nas duas redes (docs/seguranca.md 4.12),
// pelas mesmas regras da troca: cada RPC com o chainId conferido, cada leitura em duas
// fontes concordando, saldo e allowance pelo menor, simulacao em duas fontes distintas.

extension TradeStateReader {
    /// Uma palavra de 32 bytes de `eth_call`, igual em duas fontes.
    func agreedWord(chain: Chain, to: EVMAddress, data: [UInt8], what: String) async throws -> [UInt8] {
        let answers = try await collect(readProviders(chain), count: 2, what: what) { provider in
            try await self.rpc(provider, chain: chain, "eth_call",
                               [.object(["to": Self.address(to), "data": Self.data(data)]), .string("latest")], as: String.self).lowercased()
        }
        guard Set(answers.map(\.1)).count == 1, let text = answers.first?.1,
              let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text), bytes.count == 32
        else { throw TradeStateError.sourcesDisagree(what) }
        return bytes
    }

    /// `usedNonces(nonce)` no MessageTransmitterV2 compilado da rede, igual em duas fontes: diferente de zero, a mensagem ja
    /// foi recebida e o USDC dela ja foi cunhado.
    public func cctpNonceUsed(chain: Chain, nonce: [UInt8]) async throws -> Bool {
        let word = try await agreedWord(chain: chain, to: BridgeAllowlist.messageTransmitter,
                                        data: CCTPClaimPlanner.usedNonceQuery(nonce), what: "nonce usado")
        return !BigUInt(bigEndian: word).isZero
    }

    /// Os blocos de cada `eth_getLogs` da busca da cunhagem: o dRPC gratuito recusa faixa acima de 100 blocos, e a
    /// PublicNode da Arbitrum e da Linea recusa bloco antigo sem chave (medido em 19/12/2026).
    static let receiveLogChunk: UInt64 = 100
    /// Quantas faixas para tras da ponta: 500 blocos (uns 2 minutos na Arbitrum, uns 17 nas redes de 2 s, mais de uma hora na
    /// Ethereum). O resto vem do historico da conta (`BridgeEngine.mintedElsewhere`).
    static let receiveLogChunks: UInt64 = 5

    /// As transacoes que emitiram o MessageReceived com este nonce no MessageTransmitterV2 compilado, nos blocos recentes
    /// (`receiveLogChunks` faixas a partir da menor ponta de duas fontes). Cada faixa em duas fontes; o que qualquer uma
    /// mostrar e candidato. So candidato: quem chama confere o recibo em dois RPCs e o recebimento em tres (auditoria de
    /// 19/12/2026, M1).
    public func cctpReceiveCandidates(chain: Chain, nonce: [UInt8]) async throws -> [String] {
        guard nonce.count == 32 else { throw TradeStateError.badResponse("nonce") }
        let heads = try await collect(readProviders(chain), count: 2, what: "eth_blockNumber") { provider in
            try Self.hex(try await self.rpc(provider, chain: chain, "eth_blockNumber", [], as: String.self))
        }
        guard let head = heads.map(\.1).min()?.uint64, head > 0 else { throw TradeStateError.badResponse("eth_blockNumber") }
        var found = [String]()
        for range in Self.receiveLogRanges(head: head) {
            let filter = Self.receiveLogFilter(nonce: nonce, from: range.from, to: range.to)
            let answers = try await collect(readProviders(chain), count: 2, what: "eth_getLogs") { provider in
                try await self.rpc(provider, chain: chain, "eth_getLogs", [filter], as: [JSONValue].self)
            }
            for hash in Self.receiveHashes(answers.flatMap(\.1)) where !found.contains(hash) { found.append(hash) }
            if !found.isEmpty { break }
        }
        return found
    }

    /// As faixas da busca, da ponta para tras: `receiveLogChunks` faixas de `receiveLogChunk` blocos, sem passar do bloco 0.
    static func receiveLogRanges(head: UInt64) -> [(from: UInt64, to: UInt64)] {
        var ranges = [(from: UInt64, to: UInt64)]()
        for step in 0..<receiveLogChunks {
            let (back, overflow) = step.multipliedReportingOverflow(by: receiveLogChunk)
            guard !overflow, back <= head else { break }
            let to = head - back
            ranges.append((from: to >= receiveLogChunk - 1 ? to - (receiveLogChunk - 1) : 0, to: to))
            if to < receiveLogChunk { break }
        }
        return ranges
    }

    /// O filtro: o MessageReceived (`topics[0]`) do MessageTransmitterV2 compilado, com o nonce indexado (`topics[2]`).
    static func receiveLogFilter(nonce: [UInt8], from: UInt64, to: UInt64) -> JSONValue {
        .object([
            "fromBlock": .string("0x" + String(from, radix: 16)), "toBlock": .string("0x" + String(to, radix: 16)),
            "address": address(BridgeAllowlist.messageTransmitter),
            "topics": .array([.string("0x" + Hex.encode(BridgeArrival.messageReceivedTopic)), .null, .string("0x" + Hex.encode(nonce))]),
        ])
    }

    /// Os hashes de transacao dos logs, sem repetir; o que nao e hash de 32 bytes fica de fora.
    static func receiveHashes(_ logs: [JSONValue]) -> [String] {
        var hashes = [String]()
        for log in logs {
            guard let hash = log["transactionHash"]?.stringValue?.lowercased(), hash.hasPrefix("0x"),
                  Hex.decode(String(hash.dropFirst(2)))?.count == 32, !hashes.contains(hash) else { continue }
            hashes.append(hash)
        }
        return hashes
    }

    /// Tudo o que `CCTPClaimPlanner.plan` precisa na rede de destino: a conta do dono (nonce, taxa, saldo nativo, codigo), a
    /// implementacao do MessageTransmitterV2, o nonce da mensagem e a simulacao do `receiveMessage` em duas fontes.
    public func readClaim(chain: Chain, owner: EVMAddress, message: CCTPMessage, messageBytes: [UInt8], attestation: [UInt8],
                          localNextNonce: UInt64?) async throws -> CCTPClaimState {
        let request = try CCTPClaimPlanner.simulationRequest(owner: owner, messageBytes: messageBytes, attestation: attestation)
        guard let call = request.calls.first else { throw TradeStateError.badResponse("resgate") }
        async let network = network(chain: chain, owner: owner, localNextNonce: localNextNonce)
        async let ownerCode = hasCode(chain: chain, owner)
        guard let implementation = try await pin(chain: chain, router: BridgeAllowlist.messageTransmitter,
                                                 query: .storage(slot: TradeRouterPin.eip1967ImplementationSlot)) else {
            throw TradeStateError.badResponse("pin")
        }
        guard let messenger = try await pin(chain: chain, router: BridgeAllowlist.tokenMessenger,
                                            query: .storage(slot: TradeRouterPin.eip1967ImplementationSlot)) else {
            throw TradeStateError.badResponse("pin")
        }
        let used = try await cctpNonceUsed(chain: chain, nonce: message.nonce)
        // Ja recebida: a simulacao reverteria ("nonce ja usado"), e o plano recusa antes dela.
        if used {
            return CCTPClaimState(network: try await network, transmitterImplementation: implementation, messengerImplementation: messenger,
                                  nonceUsed: true,
                                  ownerHasCode: try await ownerCode, simulations: [])
        }
        async let simulations = simulate(chain: chain, calls: request.calls, stateOverrides: nil)
        async let l1 = l1DataFee(chain: chain, calldataSize: call.data.count)
        let l1Gas = chain.evmChainID == 42161 ? try await arbitrumL1Gas(chain: chain, to: call.to, data: call.data) : 0
        return CCTPClaimState(
            network: try await network, transmitterImplementation: implementation, messengerImplementation: messenger, nonceUsed: used,
            ownerHasCode: try await ownerCode,
            simulations: try await simulations, l1DataFee: try await l1, l1Gas: l1Gas
        )
    }

    /// Tudo o que `BridgePlanner.planDeposit` precisa para esta cotacao.
    public func readBridge(for quote: ValidatedBridgeQuote, localNextNonce: UInt64? = nil) async throws -> BridgeChainState {
        try await readBridge(for: quote, localNextNonce: localNextNonce, stateOverrides: nil)
    }

    /// `stateOverrides` so existe para os testes ao vivo darem saldo a conta de teste
    /// dentro da simulacao; o app nunca passa.
    func readBridge(for quote: ValidatedBridgeQuote, localNextNonce: UInt64?, stateOverrides: JSONValue?) async throws -> BridgeChainState {
        // Rota, chamada e pedido dizendo a mesma coisa, antes de ler qualquer estado.
        guard quote.callMatchesRoute else { throw BridgeRefusal.unsupportedRoute }
        let intent = quote.intent
        let from = intent.from.chain
        let to = intent.to.chain
        let slot = TradeRouterPin.eip1967ImplementationSlot

        async let network = network(chain: from, owner: intent.owner, localNextNonce: localNextNonce)
        // Codigo na conta do dono no destino so existe na EVM; na Tron quem recebe e a conta
        // Tron da carteira, conferida pelo motor (`TronReader.ownerControl`).
        let destinationIsEVM = to.family == .evm
        async let ownerCode = destinationIsEVM ? hasCode(chain: to, intent.owner) : false
        var implementations = [EVMAddress]()
        for pin in BridgePlanner.pins(for: quote) {
            guard let found = try await self.pin(chain: pin.chain, router: pin.proxy, query: .storage(slot: slot)) else {
                throw TradeStateError.badResponse("pin")
            }
            implementations.append(found)
        }

        var domain: UInt32?
        var localToken: EVMAddress?
        var blacklisted: Bool?
        if case .cctp = quote.call {
            let domainWord = try await agreedWord(chain: to, to: BridgeAllowlist.messageTransmitter,
                                                  data: BridgePlanner.localDomainFunction.selector, what: "dominio")
            domain = BigUInt(bigEndian: domainWord).uint64.flatMap { UInt32(exactly: $0) }
            let tokenWord = try await agreedWord(chain: to, to: BridgeAllowlist.tokenMinter,
                                                 data: BridgePlanner.localTokenQuery(intent), what: "token local")
            localToken = tokenWord.prefix(12).allSatisfy { $0 == 0 } ? EVMAddress(bytes: Array(tokenWord.suffix(20))) : nil
            let listWord = try await agreedWord(chain: to, to: intent.to.usdc, data: BridgePlanner.blacklistQuery(intent.owner), what: "bloqueio")
            blacklisted = BigUInt(bigEndian: listWord).isZero ? false : true
        }

        var tokenState: EVMTokenState?
        if let token = intent.sell.contract, let spender = quote.spender {
            tokenState = try await self.token(chain: from, token: token, owner: intent.owner, spender: spender)
        }
        let request = BridgePlanner.simulationRequest(for: quote, currentAllowance: tokenState?.allowance)
        async let simulations = simulate(chain: from, calls: request.calls, stateOverrides: stateOverrides)
        let approveData = ERC20.approve(spender: quote.spender ?? .zero, amount: intent.amount)
        async let approveL1 = l1DataFee(chain: from, calldataSize: approveData.count)
        async let depositL1 = l1DataFee(chain: from, calldataSize: quote.data.count)
        var approveL1Gas: UInt64 = 0
        var depositL1Gas: UInt64 = 0
        if from.evmChainID == 42161 {
            if let token = intent.sell.contract { approveL1Gas = try await arbitrumL1Gas(chain: from, to: token, data: approveData) }
            depositL1Gas = try await arbitrumL1Gas(chain: from, to: quote.to, data: quote.data)
        }
        // Legacy Mesh: o UsdtOFT lido de novo agora, com o minimo assinado.
        var mesh: MeshQuote?
        if case .mesh(let transfer) = quote.call {
            mesh = try await readMesh(intent: intent, minimum: transfer.minimumReceived)
        }
        return BridgeChainState(
            network: try await network, token: tokenState, implementations: implementations, destinationDomain: domain,
            destinationLocalToken: localToken, destinationBlacklisted: blacklisted, ownerHasCodeAtDestination: try await ownerCode,
            simulations: try await simulations, approveL1DataFee: try await approveL1, depositL1DataFee: try await depositL1,
            approveL1Gas: approveL1Gas, depositL1Gas: depositL1Gas, mesh: mesh
        )
    }
}
