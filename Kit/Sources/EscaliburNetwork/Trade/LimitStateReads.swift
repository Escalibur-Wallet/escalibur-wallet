import EscaliburChains
import EscaliburCore
import Foundation

// A leitura do estado da ordem limite (CoW e 1inch) com as leituras independentes ao mesmo tempo (pedido do dono,
// 09/12/2026: "Montando a ordem e conferindo os dados da rede." demorava). O QUE se le e de quantas fontes nao muda: cada
// leitura continua a mesma, com as regras dela (duas fontes, o menor saldo, a allowance igual nas fontes, o piso da prova
// de inclusao). So a ordem no tempo muda: a conta (nonce, taxas, saldo), o codigo do contrato e as parcelas L1 saem junto
// com a leitura do token, e o gas medido entra depois, como `withGas` ja fazia nas duas.
//
// O erro e o mesmo de antes: as leituras sao esperadas na ordem em que a versao em serie as fazia, e a primeira que
// falha nessa ordem e a que sai (as outras, ainda em voo, sao canceladas ao sair do escopo). Uma leitura que antes nem
// chegava a acontecer (porque outra falhou antes) agora pode ter acontecido, e o resultado dela e descartado.

/// As leituras que o estado da ordem limite junta, cada uma ja com as regras dela. O leitor de verdade
/// (`TradeStateReader.limitReads`) as liga as fontes; os testes dao respostas gravadas.
struct LimitReads: Sendable {
    /// `balanceOf` e `allowance(dono, spender)` em duas fontes, e o codigo do token (`TradeStateReader.tokenReadings`).
    var tokenReadings: @Sendable (_ token: EVMAddress, _ spender: EVMAddress) async throws -> (hasCode: Bool, balances: [BigUInt], allowances: [BigUInt])
    /// Codigo no endereco, duas fontes concordando.
    var hasCode: @Sendable (EVMAddress) async throws -> Bool
    /// A conta: nonce de duas fontes, taxas, saldo nativo (`TradeStateReader.network`, com o gas padrao).
    var network: @Sendable () async throws -> EVMNetworkState
    /// O gas de cada chamada, pela simulacao ou pelo `eth_estimateGas` (`TradeStateReader.gasUsed`).
    var gasUsed: @Sendable ([TradeSimulationRequest.Call]) async throws -> [UInt64]
    /// A taxa L1 das redes OP Stack para uma calldata deste tamanho.
    var l1DataFee: @Sendable (Int) async throws -> BigUInt?
    /// A parcela L1 em gas na Arbitrum (0 nas outras).
    var arbitrumL1Gas: @Sendable (EVMAddress, [UInt8]) async throws -> UInt64
    /// Uma faixa nova vazia da 1inch, fora das dadas (`TradeStateReader.freshOneInchSlot`).
    var freshSlot: @Sendable (Set<UInt64>) async throws -> (slot: UInt64, word: BigUInt)
}

/// O lado da 1inch de uma ordem (`TradeStateReader.readOneInchSide`): o que `OneInchChainState` leva, e o estado do token
/// vendido da mesma leitura (o "so na 1inch" nao le o token de novo). `network` so quando pedida: nas duas, a conta vem da
/// leitura da CoW, e daqui so o gas do approve, a taxa L1 e o codigo do contrato da 1inch.
public struct OneInchSideReading: Sendable {
    /// `allowance(dono, contrato da 1inch)`, igual nas duas fontes (`agreedAllowance`).
    public let allowance: BigUInt
    public let slot: UInt64
    public let slotWord: BigUInt
    /// O gas do approve exato ao contrato da 1inch (com a parcela L1 da Arbitrum).
    public let gasEstimate: UInt64
    public let l1DataFee: BigUInt?
    public let routerHasCode: Bool
    /// A conta (nonce, taxas, saldo) com o gas acima, ou nil quando nao foi pedida.
    public let network: EVMNetworkState?
    /// O token vendido pela mesma leitura: o codigo, o menor saldo e a menor allowance das fontes (o mesmo que
    /// `TradeStateReader.token`). nil quando quem leu nao tem (os leitores de teste).
    public let token: EVMTokenState?

    public init(allowance: BigUInt, slot: UInt64, slotWord: BigUInt, gasEstimate: UInt64, l1DataFee: BigUInt?, routerHasCode: Bool,
                network: EVMNetworkState?, token: EVMTokenState?) {
        self.allowance = allowance
        self.slot = slot
        self.slotWord = slotWord
        self.gasEstimate = gasEstimate
        self.l1DataFee = l1DataFee
        self.routerHasCode = routerHasCode
        self.network = network
        self.token = token
    }

    /// O `OneInchChainState` de sempre, quando a conta foi lida.
    public func state(openSellTotal: BigUInt, fee: OneInchFeeTerms) -> OneInchChainState? {
        network.map { OneInchChainState(network: $0, allowance: allowance, slot: slot, slotWord: slotWord, openSellTotal: openSellTotal, fee: fee) }
    }
}

enum LimitStateCompose {
    /// A conta lida sem o gas (`network` com os padroes), com o gas, a taxa L1 e o codigo do destino desta transacao: os
    /// mesmos campos que `TradeStateReader.network` preencheria com eles.
    static func filling(_ base: EVMNetworkState, gas: UInt64, l1: BigUInt?, hasCode: Bool) -> EVMNetworkState {
        EVMNetworkState(chain: base.chain, pendingNonces: base.pendingNonces, localNextNonce: base.localNextNonce,
                        localPendingCount: base.localPendingCount, baseFeePerGas: base.baseFeePerGas, priorityFees: base.priorityFees,
                        gasEstimate: gas, l1DataFee: l1, nativeBalance: base.nativeBalance, destinationHasCode: hasCode)
    }

    /// O estado de `CoWPlanner.planLimitOrder`. A ordem das esperas (e entao o erro) e a da leitura em serie: o total das
    /// abertas, o token, a allowance igual nas fontes, a simulacao, a parcela L1 da Arbitrum, a taxa L1, o codigo do
    /// VaultRelayer, a conta, e no nativo a taxa L1 e a parcela L1 do embrulho.
    static func cow(intent: CoWLimitOrderIntent, openTotal: @escaping @Sendable () async throws -> BigUInt,
                    reads: LimitReads) async throws -> CoWChainState {
        guard let sellToken = intent.orderSellToken else { throw TradeStateError.badResponse("rede sem CoW") }
        let native = intent.sell.isNative
        let depositData = try TradeWire.depositCall()
        async let open = openTotal()
        async let relayerCode = reads.hasCode(CoWProtocol.vaultRelayer)
        async let tokenRead = reads.tokenReadings(sellToken.contract, CoWProtocol.vaultRelayer)
        async let account = reads.network()
        async let wrapL1 = native ? reads.l1DataFee(depositData.count) : nil
        async let wrapL1Gas = native ? reads.arbitrumL1Gas(sellToken.contract, depositData) : 0
        let openOrdersSellTotal = try await open
        let total = openOrdersSellTotal + intent.sellAmount
        let approveData = ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: total)
        async let approveL1Gas = reads.arbitrumL1Gas(sellToken.contract, approveData)
        async let approveL1 = reads.l1DataFee(approveData.count)
        let readings = try await tokenRead
        let tokenState = EVMTokenState(contractHasCode: readings.hasCode, balance: readings.balances.min() ?? 0,
                                       allowance: try TradeStateReader.agreedAllowance(readings.allowances))
        let wrapValue = native ? intent.sellAmount : 0

        // Gas: simulacao quando a rede tem (approve a partir da allowance atual, com approve(0) antes no USDT, e o deposit);
        // sem simulacao, eth_estimateGas. O approve entra sempre que a allowance nao e exatamente o total.
        var calls = [TradeSimulationRequest.Call]()
        let current = tokenState.allowance ?? 0
        if current != total {
            if EVMPlanner.requiresZeroFirstApproval(sellToken), !current.isZero {
                calls.append(.init(from: intent.owner, to: sellToken.contract, value: 0, data: ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: 0)))
            }
            calls.append(.init(from: intent.owner, to: sellToken.contract, value: 0, data: approveData))
        }
        if native {
            calls.append(.init(from: intent.owner, to: sellToken.contract, value: wrapValue, data: depositData))
        }
        var approveGas: UInt64 = 60_000
        var wrapGas: UInt64?
        if !calls.isEmpty {
            let gas = try await reads.gasUsed(calls)
            let approveCount = calls.count - (native ? 1 : 0)
            if approveCount > 0 { approveGas = gas.prefix(approveCount).max() ?? approveGas }
            if native { wrapGas = gas.last }
        }
        let l1Gas = try await approveL1Gas
        let l1 = try await approveL1
        let code = try await relayerCode
        let network = filling(try await account, gas: approveGas + l1Gas, l1: l1, hasCode: code)
        var wrapFee: BigUInt?
        if native {
            wrapFee = try await wrapL1
            wrapGas = (wrapGas ?? 0) + (try await wrapL1Gas)
        }
        return CoWChainState(network: network, sellToken: tokenState, wrapGasEstimate: wrapGas, wrapL1DataFee: wrapFee,
                             openOrdersSellTotal: openOrdersSellTotal)
    }

    /// O lado da 1inch. A ordem das esperas e a da leitura em serie: o token, a allowance igual nas fontes, a simulacao do
    /// approve, a parcela L1 da Arbitrum, a taxa L1, o codigo do contrato da 1inch, a conta (so quando pedida) e a faixa nova.
    static func oneInch(intent: CoWLimitOrderIntent, openSellTotal: BigUInt, excludingSlots: Set<UInt64>, account wantsAccount: Bool,
                        reads: LimitReads) async throws -> OneInchSideReading {
        guard OneInchProtocol.supports(intent.chain), let sellToken = intent.orderSellToken else { throw TradeStateError.badResponse("rede sem 1inch") }
        let total = openSellTotal + intent.sellAmount
        let approveData = ERC20.approve(spender: OneInchProtocol.router, amount: total)
        async let routerCode = reads.hasCode(OneInchProtocol.router)
        async let slot = reads.freshSlot(excludingSlots)
        async let tokenRead = reads.tokenReadings(sellToken.contract, OneInchProtocol.router)
        async let account = wantsAccount ? reads.network() : nil
        async let approveL1Gas = reads.arbitrumL1Gas(sellToken.contract, approveData)
        async let approveL1 = reads.l1DataFee(approveData.count)
        let readings = try await tokenRead
        let allowance = try TradeStateReader.agreedAllowance(readings.allowances)
        var approveGas: UInt64 = 60_000
        if allowance != total {
            var calls = [TradeSimulationRequest.Call]()
            if EVMPlanner.requiresZeroFirstApproval(sellToken), !allowance.isZero {
                calls.append(.init(from: intent.owner, to: sellToken.contract, value: 0, data: ERC20.approve(spender: OneInchProtocol.router, amount: 0)))
            }
            calls.append(.init(from: intent.owner, to: sellToken.contract, value: 0, data: approveData))
            approveGas = try await reads.gasUsed(calls).max() ?? approveGas
        }
        let gas = approveGas + (try await approveL1Gas)
        let l1 = try await approveL1
        let code = try await routerCode
        let network = try await account.map { filling($0, gas: gas, l1: l1, hasCode: code) }
        let fresh = try await slot
        let token = EVMTokenState(contractHasCode: readings.hasCode, balance: readings.balances.min() ?? 0, allowance: readings.allowances.min() ?? 0)
        return OneInchSideReading(allowance: allowance, slot: fresh.slot, slotWord: fresh.word, gasEstimate: gas, l1DataFee: l1,
                                  routerHasCode: code, network: network, token: token)
    }
}

extension LimitStateCompose {
    /// Nas duas: o lado da 1inch e a leitura da CoW ao mesmo tempo, com a conta (nonce, taxas, saldo) lida UMA vez para os
    /// dois (antes, cada lado lia a sua; o lado da 1inch so usava dela o gas, a taxa L1 e o codigo). A conta e esperada no
    /// lugar de antes em cada lado, e o lado da 1inch e esperado primeiro: o erro e o de antes.
    static func dual(intent: CoWLimitOrderIntent, cowOpenTotal: @escaping @Sendable () async throws -> BigUInt, oneInchOpenSellTotal: BigUInt,
                     excludingSlots: Set<UInt64>, reads: LimitReads) async throws -> (cow: CoWChainState, oneInch: OneInchSideReading) {
        let account = Task { try await reads.network() }
        defer { account.cancel() }
        var shared = reads
        shared.network = { try await account.value }
        let both = shared
        async let one = oneInch(intent: intent, openSellTotal: oneInchOpenSellTotal, excludingSlots: excludingSlots, account: true, reads: both)
        async let cowSide = cow(intent: intent, openTotal: cowOpenTotal, reads: both)
        let oneInchSide = try await one
        return (try await cowSide, oneInchSide)
    }
}

extension TradeStateReader {
    /// As duas: o lado da 1inch e a CoW juntos, com a conta lida uma vez (`LimitStateCompose.dual`).
    public func readDualLimit(intent: CoWLimitOrderIntent, cowOpenTotal: @escaping @Sendable () async throws -> BigUInt,
                              oneInchOpenSellTotal: BigUInt, localNextNonce: UInt64? = nil,
                              excludingSlots: Set<UInt64> = []) async throws -> (cow: CoWChainState, oneInch: OneInchSideReading) {
        try await LimitStateCompose.dual(intent: intent, cowOpenTotal: cowOpenTotal, oneInchOpenSellTotal: oneInchOpenSellTotal,
                                         excludingSlots: excludingSlots,
                                         reads: limitReads(chain: intent.chain, owner: intent.owner, localNextNonce: localNextNonce))
    }

    /// As leituras de verdade da ordem limite desta conta, ligadas as fontes deste leitor.
    func limitReads(chain: Chain, owner: EVMAddress, localNextNonce: UInt64?) -> LimitReads {
        LimitReads(
            tokenReadings: { token, spender in try await self.tokenReadings(chain: chain, token: token, owner: owner, spender: spender) },
            hasCode: { address in try await self.hasCode(chain: chain, address) },
            network: { try await self.network(chain: chain, owner: owner, localNextNonce: localNextNonce) },
            gasUsed: { calls in try await self.gasUsed(chain: chain, calls: calls) },
            l1DataFee: { size in try await self.l1DataFee(chain: chain, calldataSize: size) },
            arbitrumL1Gas: { to, data in try await self.arbitrumL1Gas(chain: chain, to: to, data: data) },
            freshSlot: { excluding in try await self.freshOneInchSlot(chain: chain, owner: owner, excluding: excluding) }
        )
    }

    /// O mesmo de `readCoW`, com o total das ordens abertas lido ao mesmo tempo que a rede (`openTotal`: a lista da CoW,
    /// pela API). O erro do total vem primeiro, como quando ele era lido antes de tudo.
    public func readCoW(intent: CoWLimitOrderIntent, openTotal: @escaping @Sendable () async throws -> BigUInt,
                        localNextNonce: UInt64? = nil) async throws -> CoWChainState {
        try await LimitStateCompose.cow(intent: intent, openTotal: openTotal,
                                        reads: limitReads(chain: intent.chain, owner: intent.owner, localNextNonce: localNextNonce))
    }

    /// O lado da 1inch de uma ordem, com o token da mesma leitura. `account`: a conta (nonce, taxas, saldo) tambem; nas duas
    /// ela vem da leitura da CoW, e nao e lida de novo aqui.
    public func readOneInchSide(intent: CoWLimitOrderIntent, openSellTotal: BigUInt, localNextNonce: UInt64? = nil,
                                excludingSlots: Set<UInt64> = [], account: Bool) async throws -> OneInchSideReading {
        try await LimitStateCompose.oneInch(intent: intent, openSellTotal: openSellTotal, excludingSlots: excludingSlots, account: account,
                                            reads: limitReads(chain: intent.chain, owner: intent.owner, localNextNonce: localNextNonce))
    }
}
