import EscaliburChains
import EscaliburCore
import Foundation

// A leitura na rede da ordem dupla (CoW + 1inch). Quem decide que uma ordem executou e a rede,
// nunca a API de nenhuma das duas: `filledAmount(uid)` no GPv2Settlement e a palavra da faixa da
// ordem da 1inch (`bitInvalidatorForOrder(dono, faixa)` no contrato da 1inch). Duas fontes de
// operadores diferentes em cada leitura; na duvida, vale o que diz "ainda aberta" (nada e marcado
// como executado ou cancelado sem as duas fontes concordarem).
extension TradeStateReader {
    static let bitInvalidatorFunction = try! ABIFunction("bitInvalidatorForOrder(address,uint256)")

    /// A palavra do invalidador da faixa. Se as duas fontes discordam, zero (aberta).
    public func oneInchSlotWord(chain: Chain, owner: EVMAddress, slot: UInt64) async throws -> BigUInt {
        guard OneInchProtocol.supports(chain) else { throw TradeStateError.badResponse("1inch") }
        let data = try Self.bitInvalidatorFunction.encodeCall([.address(owner), .uint(BigUInt(slot))])
        let answers = try await collect(readProviders(chain), count: 2, what: "bitInvalidatorForOrder") { provider in
            let text = try await self.rpc(provider, chain: chain, "eth_call",
                                          [.object(["to": Self.address(OneInchProtocol.router), "data": Self.data(data)]), .string("latest")],
                                          as: String.self)
            guard let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text), bytes.count == 32 else {
                throw TradeStateError.badResponse("bitInvalidatorForOrder")
            }
            return BigUInt(bigEndian: bytes)
        }
        let words = answers.map(\.1)
        return Set(words).count == 1 ? words[0] : 0
    }

    /// Uma faixa nova, sorteada, que a rede diz estar vazia (as duas fontes). Ate 4 sorteios.
    public func freshOneInchSlot(chain: Chain, owner: EVMAddress) async throws -> (slot: UInt64, word: BigUInt) {
        for _ in 0..<4 {
            let slot = try OneInchNonces.randomSlot()
            let data = try Self.bitInvalidatorFunction.encodeCall([.address(owner), .uint(BigUInt(slot))])
            let answers = try await collect(readProviders(chain), count: 2, what: "bitInvalidatorForOrder") { provider in
                let text = try await self.rpc(provider, chain: chain, "eth_call",
                                              [.object(["to": Self.address(OneInchProtocol.router), "data": Self.data(data)]), .string("latest")],
                                              as: String.self)
                guard let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text), bytes.count == 32 else {
                    throw TradeStateError.badResponse("bitInvalidatorForOrder")
                }
                return BigUInt(bigEndian: bytes)
            }
            if answers.allSatisfy({ $0.1.isZero }) { return (slot, 0) }
        }
        throw TradeStateError.badResponse("faixa da 1inch")
    }

    /// O estado dos dois lados, pela rede. `validTo` e o prazo das duas (o mesmo), comparado com o
    /// tempo do bloco, nao com o relogio do aparelho.
    public func dualStatus(chain: Chain, owner: EVMAddress, cowUID: [UInt8], oneInchTraits: BigUInt, validTo: UInt32) async throws -> DualLimitStatus {
        let slot = OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: oneInchTraits))
        async let filled = cowFilledAmount(chain: chain, uid: cowUID)
        async let word = oneInchSlotWord(chain: chain, owner: owner, slot: slot)
        async let now = latestBlockTimestamp(chain: chain)
        let (cowFilled, slotWord, blockTime) = try await (filled, word, now)
        return DualLimitOrderWatch.status(cowFilledAmount: cowFilled, oneInchSlotWord: slotWord, expired: blockTime > UInt64(validTo))
    }
}

extension TradeStateReader {
    /// O estado do lado da 1inch de uma ordem: a autorizacao ao contrato da 1inch (igual nas
    /// fontes), o gas do approve exato, o codigo do contrato, a rede e uma faixa nova vazia.
    /// `openSellTotal`: o que as ordens abertas da 1inch do dono ja vendem do token (da API, conferida).
    public func readOneInch(intent: CoWLimitOrderIntent, openSellTotal: BigUInt, localNextNonce: UInt64? = nil) async throws -> OneInchChainState {
        let chain = intent.chain
        guard OneInchProtocol.supports(chain), let sellToken = intent.orderSellToken else { throw TradeStateError.badResponse("rede sem 1inch") }
        async let routerCode = hasCode(chain: chain, OneInchProtocol.router)
        async let slot = freshOneInchSlot(chain: chain, owner: intent.owner)
        let readings = try await tokenReadings(chain: chain, token: sellToken.contract, owner: intent.owner, spender: OneInchProtocol.router)
        let allowance = try Self.agreedAllowance(readings.allowances)
        let total = openSellTotal + intent.sellAmount
        let approveData = ERC20.approve(spender: OneInchProtocol.router, amount: total)
        var approveGas: UInt64 = 60_000
        if allowance != total {
            var calls = [TradeSimulationRequest.Call]()
            if EVMPlanner.requiresZeroFirstApproval(sellToken), !allowance.isZero {
                calls.append(.init(from: intent.owner, to: sellToken.contract, value: 0, data: ERC20.approve(spender: OneInchProtocol.router, amount: 0)))
            }
            calls.append(.init(from: intent.owner, to: sellToken.contract, value: 0, data: approveData))
            approveGas = try await gasUsed(chain: chain, calls: calls).max() ?? approveGas
        }
        let approveL1Gas = try await arbitrumL1Gas(chain: chain, to: sellToken.contract, data: approveData)
        let network = try await network(chain: chain, owner: intent.owner, localNextNonce: localNextNonce,
                                        gasEstimate: approveGas + approveL1Gas,
                                        l1DataFee: try await l1DataFee(chain: chain, calldataSize: approveData.count),
                                        destinationHasCode: try await routerCode)
        let fresh = try await slot
        return OneInchChainState(network: network, allowance: allowance, slot: fresh.slot, slotWord: fresh.word, openSellTotal: openSellTotal)
    }

    /// O gas do `cancelOrders` exato, a taxa L1 e o estado da conta.
    public func readOneInchCancellation(chain: Chain, owner: EVMAddress, call: [UInt8], localNextNonce: UInt64? = nil) async throws -> EVMNetworkState {
        async let gas = gasUsed(chain: chain, calls: [.init(from: owner, to: OneInchProtocol.router, value: 0, data: call)])
        async let l1 = l1DataFee(chain: chain, calldataSize: call.count)
        async let l1Gas = arbitrumL1Gas(chain: chain, to: OneInchProtocol.router, data: call)
        let used = (try await gas).max() ?? 200_000
        return try await network(chain: chain, owner: owner, localNextNonce: localNextNonce, gasEstimate: used + (try await l1Gas),
                                 l1DataFee: try await l1, destinationHasCode: true)
    }
}

extension TradeStateReader {
    /// O saldo do token pelo MAIOR de duas fontes. A ordem nas duas so existe com o saldo inteiro, e
    /// a pergunta ali e "ha mais que a ordem?": basta uma fonte dizer que sim para recusar (o menor,
    /// que serve para "da para pagar?", esconderia a sobra).
    public func tokenBalanceCeiling(chain: Chain, token: EVMAddress, owner: EVMAddress) async throws -> BigUInt {
        let readings = try await tokenReadings(chain: chain, token: token, owner: owner, spender: OneInchProtocol.router)
        return readings.balances.max() ?? 0
    }
}
