import EscaliburCore
import Foundation

// O resgate do CCTP pela propria carteira: quando o encaminhamento da Circle falha (`forwardState: FAILED`), o USDC ja foi
// queimado na origem e a mensagem atestada so cunha para a conta do dono. Quem envia o `receiveMessage(message, attestation)`
// no MessageTransmitterV2 do destino e o proprio dono, pagando o gas de la (docs/seguranca.md 4.12).
//
// O que o plano confere antes de montar, e o que a revisao mostra:
// - a mensagem decodifica e e a da queima registrada, campo a campo (`CCTPMessage.check`: dominios, os dois TokenMessengerV2,
//   o USDC queimado, quem recebe e quem queimou sao a conta do dono, o valor, o teto de taxa, sem chamador fixado);
// - o MessageTransmitterV2 e o da lista compilada (`BridgeAllowlist.messageTransmitter`), com a implementacao fixada na
//   rede de destino, e o TokenMessengerV2 do destino (quem cunha) tambem com a implementacao fixada, como no deposito; o
//   endereco nunca vem da API;
// - o nonce da mensagem ainda nao foi usado no destino (`usedNonces`, em duas fontes). Usado, o resgate reverteria; isso nao
//   prova que a cunhagem foi para o dono (o nonce vem da Iris), e o acompanhamento confere a cunhagem a parte;
// - a conta do dono no destino nao tem codigo (o mesmo bloqueio do deposito);
// - a simulacao em duas fontes: a chamada passa, o MessageTransmitterV2 emite o MessageReceived desta mensagem, o USDC do
//   destino e cunhado para o dono no valor da mensagem menos a taxa cobrada, e nada sai do dono nem e autorizado;
// - o dono tem a moeda da rede de destino para o gas.

/// O estado da rede de destino que o resgate precisa, lido pela rede.
public struct CCTPClaimState: Sendable {
    /// Destino: nonce, taxa e saldo nativo do dono.
    public let network: EVMNetworkState
    /// A implementacao do MessageTransmitterV2 do destino, no slot EIP-1967, em duas fontes.
    public let transmitterImplementation: EVMAddress
    /// A implementacao do TokenMessengerV2 do destino (quem cunha), no slot EIP-1967, em duas fontes.
    public let messengerImplementation: EVMAddress
    /// `usedNonces(nonce)` diferente de zero, em duas fontes.
    public let nonceUsed: Bool
    /// `eth_getCode(dono)` no destino nao vazio, em duas fontes.
    public let ownerHasCode: Bool
    /// `eth_simulateV1` do `receiveMessage`, uma por fonte.
    public let simulations: [TradeSimulation]
    public let l1DataFee: BigUInt?
    public let l1Gas: UInt64

    public init(network: EVMNetworkState, transmitterImplementation: EVMAddress, messengerImplementation: EVMAddress, nonceUsed: Bool,
                ownerHasCode: Bool, simulations: [TradeSimulation], l1DataFee: BigUInt? = nil, l1Gas: UInt64 = 0) {
        self.network = network
        self.transmitterImplementation = transmitterImplementation
        self.messengerImplementation = messengerImplementation
        self.nonceUsed = nonceUsed
        self.ownerHasCode = ownerHasCode
        self.simulations = simulations
        self.l1DataFee = l1DataFee
        self.l1Gas = l1Gas
    }
}

public enum CCTPClaimPlanner {
    public static let usedNoncesFunction = try! ABIFunction("usedNonces(bytes32)")

    /// `usedNonces(nonce)` no MessageTransmitterV2.
    public static func usedNonceQuery(_ nonce: [UInt8]) -> [UInt8] {
        (try? usedNoncesFunction.encodeCall([.fixedBytes(nonce)])) ?? []
    }

    /// A mensagem da Iris, conferida contra a queima registrada. Qualquer campo diferente e recusa.
    public static func checkedMessage(_ record: BridgeRecord, messageBytes: [UInt8], attestation: [UInt8]) throws -> CCTPMessage {
        guard record.route.isCCTP, let transfer = record.cctpTransfer, record.to?.cctp != nil else { throw BridgeRefusal.claimMismatch }
        // A attestation e uma ou mais assinaturas de 65 bytes; o contrato as confere com as chaves da Circle.
        guard !attestation.isEmpty, attestation.count % 65 == 0, let message = try? CCTPMessage(messageBytes) else {
            throw BridgeRefusal.claimMismatch
        }
        do {
            try message.check(transfer, sourceMessenger: BridgeAllowlist.tokenMessenger, destinationMessenger: BridgeAllowlist.tokenMessenger)
        } catch {
            throw BridgeRefusal.claimMismatch
        }
        guard !message.mintedAmount.isZero else { throw BridgeRefusal.claimMismatch }
        return message
    }

    /// A chamada que a simulacao roda: o `receiveMessage` do dono no MessageTransmitterV2 compilado.
    public static func simulationRequest(owner: EVMAddress, messageBytes: [UInt8], attestation: [UInt8]) throws -> TradeSimulationRequest {
        TradeSimulationRequest(calls: [.init(from: owner, to: BridgeAllowlist.messageTransmitter, value: 0,
                                             data: try CCTPCalldata.encodeReceive(message: messageBytes, attestation: attestation))],
                               approvals: [])
    }

    public static func plan(
        walletID: UUID, account: EVMAccount, record: BridgeRecord, messageBytes: [UInt8], attestation: [UInt8], state: CCTPClaimState,
        speed: EVMFeeSpeed = .normal, format: EVMTransactionFormat = .eip1559, now: Date = .now
    ) throws -> SigningPlan {
        let message = try checkedMessage(record, messageBytes: messageBytes, attestation: attestation)
        guard let destination = record.to, let cctp = destination.cctp, let owner = record.ownerAddress else { throw BridgeRefusal.claimMismatch }
        let chain = destination.chain
        guard account.address == owner, message.destinationDomain == cctp.domain else { throw BridgeRefusal.ownerMismatch }
        guard state.network.chain.id == chain.id else { throw BridgeRefusal.plan(.chainMismatch) }
        guard state.transmitterImplementation == cctp.transmitterImplementation else {
            throw BridgeRefusal.implementationChanged("MessageTransmitterV2 na \(chain.name)")
        }
        guard state.messengerImplementation == cctp.messengerImplementation else {
            throw BridgeRefusal.implementationChanged("TokenMessengerV2 na \(chain.name)")
        }
        guard !state.nonceUsed else { throw BridgeRefusal.alreadyClaimed }
        guard !state.ownerHasCode else { throw BridgeRefusal.destinationHasCode }

        let data = try CCTPCalldata.encodeReceive(message: messageBytes, attestation: attestation)
        let gas = try CCTPClaimCheck.verify(state.simulations, owner: owner, message: message, usdc: destination.usdc)

        let claimState = TradePlanner.derivedState(state.network, gas: TradePlanner.grossGas(gas) + state.l1Gas, l1: state.l1DataFee, hasCode: true)
        let quote: EVMFeeQuote
        let nonce: UInt64
        do {
            quote = try EVMFeeCalculator.quote(chain: chain, state: claimState, speed: speed, format: format, plainTransfer: false)
            nonce = try EVMFeeCalculator.nonce(state.network)
        } catch let error as EVMPlanError {
            throw BridgeRefusal.plan(error)
        }
        guard state.network.nativeBalance >= quote.maxCost else {
            throw BridgeRefusal.plan(.insufficientNativeBalance(needed: quote.maxCost, available: state.network.nativeBalance))
        }
        let transaction: EVMTransaction
        do {
            transaction = try EVMTransaction(chain: chain, account: account, nonce: nonce, fee: quote.fee, gasLimit: quote.gasLimit,
                                             to: BridgeAllowlist.messageTransmitter, value: 0, data: data)
        } catch {
            throw BridgeRefusal.plan(.gasLimitAboveCap)
        }
        let review = CCTPClaimReview.review(record: record, message: message, chain: chain, quote: quote, nonce: nonce, owner: owner)
        return SigningPlan(walletID: walletID, chain: chain, review: review, transactions: [transaction], createdAt: now)
    }

    /// O plano e um resgate desta ponte e so isto: uma transacao, na rede de destino (a do plano e o chainId da transacao), para o MessageTransmitterV2 compilado,
    /// sem valor, com a calldata do `receiveMessage` desta mensagem, pela conta do dono. Antes de mostrar e antes de assinar.
    public static func matches(_ plan: SigningPlan, record: BridgeRecord, messageBytes: [UInt8], attestation: [UInt8], walletID: UUID) -> Bool {
        guard plan.walletID == walletID, let destination = record.to, plan.chain.id == destination.chain.id, plan.review.kind == .bridge,
              plan.review.outgoing == nil, plan.transactions.count == 1, let transaction = plan.transactions.first as? EVMTransaction,
              transaction.chain.id == destination.chain.id, transaction.chain.evmChainID == destination.chain.evmChainID,
              let owner = record.ownerAddress, transaction.account.address == owner,
              let message = try? checkedMessage(record, messageBytes: messageBytes, attestation: attestation),
              let data = try? CCTPCalldata.encodeReceive(message: messageBytes, attestation: attestation)
        else { return false }
        return transaction.to == BridgeAllowlist.messageTransmitter && transaction.value.isZero && transaction.data == data
            && plan.review.beneficiary == owner.checksummed && plan.review.incomingMinimum?.amount == message.mintedAmount
    }
}

/// A simulacao do resgate em duas fontes.
enum CCTPClaimCheck {
    static func verify(_ simulations: [TradeSimulation], owner: EVMAddress, message: CCTPMessage, usdc: EVMAddress) throws -> UInt64 {
        guard Set(simulations.map(\.source)).count >= 2 else { throw BridgeRefusal.simulationUnavailable }
        var measures = [UInt64]()
        for simulation in simulations {
            guard simulation.calls.count == 1, let call = simulation.calls.first else { throw BridgeRefusal.simulationShape }
            guard call.success else { throw BridgeRefusal.simulationFailed(call: 0) }
            var minted = BigUInt()
            for log in call.logs {
                try BridgeSimulationCheck.refuseApprovalForAll(log, owner: owner)
                if let approval = TradeSimulationCheck.parseApproval(log), approval.owner == owner {
                    throw BridgeRefusal.simulationUnexpectedApproval(token: log.address, spender: approval.spender)
                }
                guard let transfer = TradeSimulationCheck.parseTransfer(log), !transfer.value.isZero else { continue }
                if transfer.from == owner { throw BridgeRefusal.simulationUnexpectedTransfer(token: log.address) }
                if transfer.to == owner {
                    // So o USDC do destino, cunhado (do endereco zero).
                    guard log.address == usdc, transfer.from == .zero else { throw BridgeRefusal.simulationUnexpectedTransfer(token: log.address) }
                    minted = minted + transfer.value
                }
            }
            guard minted == message.mintedAmount else { throw BridgeRefusal.simulationSpentWrong(found: minted, expected: message.mintedAmount) }
            guard BridgeArrival.cctpMinted(call.logs, message: message, transmitter: BridgeAllowlist.messageTransmitter) else {
                throw BridgeRefusal.simulationEventMissing
            }
            measures.append(call.gasUsed)
        }
        guard let gas = TradeSimulationCheck.agreedGas(measures, operators: simulations.map(\.operators).min() ?? 3) else {
            throw BridgeRefusal.simulationUnavailable
        }
        return gas
    }
}

/// A revisao do resgate: o que se assina, em portugues claro.
enum CCTPClaimReview {
    static func review(record: BridgeRecord, message: CCTPMessage, chain: Chain, quote: EVMFeeQuote, nonce: UInt64, owner: EVMAddress) -> PlanReview {
        let receive = record.to.map { record.asset.tradeAsset(on: $0) } ?? .native(chain)
        let native = TradeAsset.native(chain)
        let amount = TradeText.amount(message.mintedAmount, receive)
        var lines: [PlanReview.Line] = [
            .init(kitText("Rede"), chain.name),
            .init(kitText("O que você assina"), kitText("O resgate da sua ponte: o contrato da Circle na \(chain.name) cunha na sua conta o USDC que já foi queimado na origem")),
            .init(kitText("Chega"), amount),
            .init(kitText("Endereço que recebe"), owner.checksummed, verbatim: true),
            .init(kitText("Contrato da Circle"), BridgeAllowlist.messageTransmitter.checksummed, verbatim: true, role: .assetReference),
            .init(kitText("Taxa da rede (estimada)"), TradeText.amount(quote.expectedCost, native)),
            .init(kitText("Taxa da rede (máxima)"), TradeText.amount(quote.maxCost, native)),
        ]
        if !quote.l1DataFee.isZero { lines.append(.init(kitText("Parte da taxa paga à L1"), TradeText.amount(quote.l1DataFee, native))) }
        lines.append(.init(kitText("Taxa da Escalibur"), kitText("Sem taxa da Escalibur")))
        lines.append(.init(kitText("Nonce"), String(nonce)))
        return PlanReview(
            kind: .bridge, title: kitText("Resgatar \(amount) na \(chain.name)"), lines: lines, transactionCount: 1,
            incomingMinimum: receive.movement(message.mintedAmount), beneficiary: owner.checksummed
        )
    }
}
