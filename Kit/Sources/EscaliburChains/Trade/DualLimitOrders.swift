import EscaliburCore
import Foundation

// Ordem limite em dois provedores (decisao do dono, 29/11/2026): a mesma venda vai para a CoW e
// para a 1inch, e "a que executar primeiro, leva".
//
// Nada aqui depende do app para nao vender duas vezes:
// 1. CoW executou primeiro (ou foi cancelada na rede): a ordem da 1inch traz o predicado
//    `filledAmount(uid da CoW) == 0`, que o contrato da 1inch confere ao preencher. Ela morre
//    sozinha (OneInchProtocol.cowNotFilledPredicate).
// 2. 1inch executou primeiro: a CoW fica sem o token. Por isso a ordem dupla so existe quando o
//    valor vendido e o saldo inteiro do token na conta (e nenhuma outra ordem aberta vende o
//    mesmo token): depois do preenchimento da 1inch nao sobra nada para a CoW tirar. Se o saldo
//    subir com as duas abertas, o app avisa (`DualLimitOrderWatch.balanceRose`).
// 3. As autorizacoes sao exatas, cada uma no valor da ordem: nem a CoW nem a 1inch conseguem
//    tirar mais do que a ordem, mesmo com uma assinatura antiga perdida.

public enum DualLimitRefusal: Error, Equatable, Sendable {
    /// A rede nao tem a 1inch e a CoW (OneInchProtocol.supportsDual).
    case unsupportedChain
    /// So ordem limite (nao troca imediata nem em partes).
    case notALimitOrder
    /// O valor nao e o saldo inteiro do token: com sobra, as duas poderiam executar.
    case notWholeBalance(amount: BigUInt, balance: BigUInt)
    /// Ha outra ordem aberta vendendo o mesmo token (na CoW ou na 1inch).
    case otherOpenOrders
    /// Comprar a moeda nativa: a CoW entrega nativa e a 1inch entregaria embrulhada; as duas
    /// ordens tem de prometer o mesmo.
    case nativeBuyNotSupported
    /// O contrato da 1inch nao respondeu com codigo nesta rede.
    case routerHasNoCode
    /// A faixa sorteada para a ordem ja tem bit ligado na rede: sorteie outra.
    case slotInUse
    case oneInch(OneInchError)
    case cow(CoWRefusal)
    case plan(EVMPlanError)
}

/// O estado publico do lado da 1inch.
public struct OneInchChainState: Sendable {
    /// A rede, com o gas do approve ao contrato da 1inch em `gasEstimate` e
    /// `destinationHasCode` do contrato da 1inch. O nonce vem do plano todo, nao daqui.
    public let network: EVMNetworkState
    /// `allowance(dono, contrato da 1inch)` do token vendido (o embrulhado, se vende nativo).
    public let allowance: BigUInt
    /// A faixa sorteada para esta ordem (OneInchNonces) e a palavra do invalidador nela na rede
    /// (`bitInvalidatorForOrder(dono, faixa)`), que tem de ser zero.
    public let slot: UInt64
    public let slotWord: BigUInt
    /// Quanto as ordens abertas da 1inch deste dono vendem do mesmo token.
    public let openSellTotal: BigUInt

    public init(network: EVMNetworkState, allowance: BigUInt, slot: UInt64, slotWord: BigUInt, openSellTotal: BigUInt) {
        self.network = network
        self.allowance = allowance
        self.slot = slot
        self.slotWord = slotWord
        self.openSellTotal = openSellTotal
    }
}

/// Os nonces da 1inch. O contrato guarda, por dono, palavras de 256 bits (faixa = nonce >> 8); a
/// ordem sem execucao parcial usa o bit `nonce & 0xff` da faixa, que liga quando ela e preenchida
/// e tambem quando e cancelada. Para a rede provar qual dos dois aconteceu, cada ordem da
/// Escalibur tem uma faixa so dela, sorteada, e usa o bit 0:
///   - preenchida: so o bit 0 ligado;
///   - cancelada pelo dono: bits 0 e 1 ligados (o cancelamento sempre liga os dois, na mesma
///     transacao, por `cancelOrders`).
/// Nada fica guardado no aparelho (serve a fria, que nao guarda nada): a faixa vem da propria ordem.
public enum OneInchNonces {
    /// A faixa vai de 1 a 2^32 - 1 (o nonce da 1inch tem 40 bits).
    public static let slotRange: ClosedRange<UInt64> = 1...(UInt64(1) << 32 - 1)

    /// Uma faixa sorteada pela fonte segura do sistema (SecureRandom, o SecRandomCopyBytes), a unica do app.
    public static func randomSlot() throws -> UInt64 {
        for _ in 0..<8 {
            let bytes = try SecureRandom.bytes(4)
            let slot = bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            if slotRange.contains(slot) { return slot }
        }
        throw OneInchError.invalidTraits
    }

    public static func nonce(slot: UInt64) -> UInt64 { slot << 8 }
    public static func slot(ofNonce nonce: UInt64) -> UInt64 { nonce >> 8 }

    public enum SlotState: Sendable, Equatable {
        /// Bit 0 desligado: a ordem ainda pode ser preenchida.
        case open
        /// So o bit 0: preenchida (prova na rede).
        case filled
        /// Bits 0 e 1: o dono cancelou pela Escalibur.
        case cancelled
        /// Bit 0 ligado com outros bits: encerrada por fora da Escalibur (outra carteira com a mesma
        /// frase). Nao prova preenchimento.
        case endedElsewhere
    }

    /// O que a palavra da faixa diz da ordem que usa o bit 0 dela.
    public static func state(ofWord word: BigUInt) -> SlotState {
        guard word % 2 == 1 else { return .open }
        if word == 1 { return .filled }
        if word == 3 { return .cancelled }
        return .endedElsewhere
    }

    static let cancelOrdersFunction = try! ABIFunction("cancelOrders(uint256[],bytes32[])")

    /// Os traits do marcador de cancelamento: so o nonce `faixa << 8 | 1`, sem bandeiras (sem
    /// `allowMultipleFills`, o contrato usa o invalidador por bits e liga o bit 1 da faixa).
    static func markerTraits(slot: UInt64) -> BigUInt {
        BigUInt(slot << 8 | 1).shiftedLeft(by: OneInchProtocol.nonceOrEpochOffset)
    }

    /// `cancelOrders` de varias ordens numa transacao: para cada uma, os traits dela (liga o bit 0)
    /// e o marcador (liga o bit 1).
    public static func cancelCall(orders: [(traits: BigUInt, hash: [UInt8])]) throws -> [UInt8] {
        guard !orders.isEmpty, orders.count <= maxPerCancellation else { throw OneInchError.invalidTraits }
        var traits = [ABIValue]()
        var hashes = [ABIValue]()
        for order in orders {
            guard order.hash.count == 32 else { throw OneInchError.invalidTraits }
            let slot = slot(ofNonce: OneInchProtocol.nonce(ofTraits: order.traits))
            guard slotRange.contains(slot) else { throw OneInchError.invalidTraits }
            traits += [.uint(order.traits), .uint(markerTraits(slot: slot))]
            hashes += [.fixedBytes(order.hash), .fixedBytes(order.hash)]
        }
        return try cancelOrdersFunction.encodeCall([.array(traits), .array(hashes)])
    }

    /// 62: acima disso a chamada passa de 8.192 bytes e a Escalibur Cold recusa (firmware, revisao do cancelOrders).
    public static let maxPerCancellation = 62
}

extension OneInchOrder {
    /// Uma ordem so da 1inch (sem irma na CoW): sem extensao, um preenchimento so, inteiro.
    public init(solo intent: CoWLimitOrderIntent, sellToken: EVMAddress, buyToken: EVMAddress, validTo: UInt32, nonce: UInt64) throws {
        guard OneInchProtocol.supports(intent.chain) else { throw OneInchError.unsupportedChain }
        let traits = try OneInchProtocol.soloTraits(expiration: UInt64(validTo), nonce: nonce)
        let seed = Array("escalibur-1inch-solo".utf8) + intent.owner.bytes + sellToken.bytes + buyToken.bytes
            + (intent.sellAmount.bigEndianBytes(padTo: 32) ?? []) + (intent.buyAmount.bigEndianBytes(padTo: 32) ?? [])
            + (traits.bigEndianBytes(padTo: 32) ?? [])
        self.init(chain: intent.chain, salt: BigUInt(bigEndian: Hash.keccak256(seed)), maker: intent.owner, receiver: intent.owner,
                  makerAsset: sellToken, takerAsset: buyToken, makingAmount: intent.sellAmount, takingAmount: intent.buyAmount,
                  makerTraits: traits, extensionData: [])
    }

    /// A conferencia da ordem so da 1inch: recebe o dono, sem extensao, so os traits da Escalibur.
    public func checkSolo(owner: EVMAddress) throws {
        guard OneInchProtocol.supports(chain) else { throw OneInchError.unsupportedChain }
        guard maker == owner, receiver == owner else { throw OneInchError.receiverNotOwner }
        let expiration = OneInchProtocol.expiration(ofTraits: makerTraits)
        let nonce = OneInchProtocol.nonce(ofTraits: makerTraits)
        guard expiration > 0, extensionData.isEmpty,
              (try? OneInchProtocol.soloTraits(expiration: expiration, nonce: nonce)) == makerTraits
        else { throw OneInchError.unexpectedTraits }
    }
}

extension OneInchProtocol {
    /// Os traits da ordem sem irma: sem o bit de extensao.
    public static func soloTraits(expiration: UInt64, nonce: UInt64) throws -> BigUInt {
        try makerTraits(expiration: expiration, nonce: nonce) - hasExtensionFlag
    }

    /// A regra da mensagem tipada da 1inch: dominio e tipo compilados, e o conteudo igual a ordem
    /// montada. A extensao nao entra na mensagem; o `salt` a amarra (os 160 bits de baixo sao os
    /// de keccak(extensao)), entao conferir o `salt` e conferir o predicado.
    static func orderRule(order: OneInchOrder) -> EIP712Rule {
        EIP712Rule(
            chain: order.chain, verifyingContract: router, primaryType: "Order",
            encodedType: orderEncodedType, domainName: domainName, domainVersion: domainVersion
        ) { message, owner in
            func text(_ key: String) -> String? {
                switch message[key] {
                case .string(let value)?, .number(let value)?: return value
                default: return nil
                }
            }
            guard text("maker").flatMap({ try? EVMAddress($0) }) == owner,
                  text("receiver").flatMap({ try? EVMAddress($0) }) == owner,
                  text("makerAsset").flatMap({ try? EVMAddress($0) }) == order.makerAsset,
                  text("takerAsset").flatMap({ try? EVMAddress($0) }) == order.takerAsset,
                  text("makingAmount") == order.makingAmount.decimalString,
                  text("takingAmount") == order.takingAmount.decimalString,
                  text("makerTraits") == order.makerTraits.decimalString,
                  text("salt") == order.salt.decimalString
            else { throw EIP712Error.notAllowlisted }
        }
    }
}

/// O plano do lado da 1inch: approve exato ao contrato da 1inch (se preciso) e a ordem assinada.
public struct OneInchLimitOrderPlan: Sendable {
    public let signingPlan: SigningPlan
    public let order: OneInchOrder
    public let orderHash: [UInt8]
    /// O UID da irma na CoW, ou nil na ordem so da 1inch.
    public let cowUID: [UInt8]?
}

public struct DualLimitOrderPlan: Sendable {
    public let cow: CoWLimitOrderPlan
    public let oneInch: OneInchLimitOrderPlan
    /// As duas para assinar de uma vez, nesta ordem: as transacoes da CoW (autorizacao, embrulho),
    /// a autorizacao a 1inch, a ordem da CoW e a da 1inch. Os nonces ja seguem essa ordem.
    public let signingPlan: SigningPlan

    /// Quantas transacoes vao a rede antes das ordens (todas as que nao sao a assinatura de uma ordem).
    public var prerequisiteCount: Int { signingPlan.transactions.count - 2 }
    public var cowSignatureIndex: Int { signingPlan.transactions.count - 2 }
    public var oneInchSignatureIndex: Int { signingPlan.transactions.count - 1 }
}

/// Onde a ordem limite vai: so na CoW (como sempre), so na 1inch, ou nas duas ("a que executar
/// primeiro, leva").
public enum LimitOrderVenue: String, Sendable, CaseIterable, Codable {
    case cow, oneInch, both
}

public enum DualLimitPlanner {
    /// As duas ordens da mesma venda. A da CoW e montada pelo `CoWPlanner` de sempre (mesmas
    /// conferencias); a da 1inch e a irma dela, com o predicado.
    /// `balanceCeiling`: o saldo do token vendido pelo maior das fontes (o `cowState` traz o menor).
    public static func plan(
        walletID: UUID, account: EVMAccount, intent: CoWLimitOrderIntent, cowState: CoWChainState,
        oneInchState: OneInchChainState, balanceCeiling: BigUInt? = nil, speed: EVMFeeSpeed = .normal, now: Date = .now
    ) throws -> DualLimitOrderPlan {
        let chain = intent.chain
        guard OneInchProtocol.supportsDual(chain) else { throw DualLimitRefusal.unsupportedChain }
        guard intent.style == .limit else { throw DualLimitRefusal.notALimitOrder }
        guard intent.buy.contract != nil else { throw DualLimitRefusal.nativeBuyNotSupported }
        guard cowState.openOrdersSellTotal.isZero, oneInchState.openSellTotal.isZero else { throw DualLimitRefusal.otherOpenOrders }
        // O saldo inteiro: depois que uma executa, nao sobra nada para a outra.
        let wrapping = intent.sell.isNative
        let held = max(cowState.sellToken.balance, balanceCeiling ?? 0)
        let available = held + (wrapping ? intent.sellAmount : 0)
        guard available == intent.sellAmount else {
            throw DualLimitRefusal.notWholeBalance(amount: intent.sellAmount, balance: available)
        }

        let cow: CoWLimitOrderPlan
        do {
            cow = try CoWPlanner.planLimitOrder(walletID: walletID, account: account, intent: intent, state: cowState, speed: speed, now: now)
        } catch let refusal as CoWRefusal {
            throw DualLimitRefusal.cow(refusal)
        }
        let oneInch = try planOneInch(
            walletID: walletID, account: account, intent: intent, state: oneInchState, cowPlan: cow,
            tokenHasCode: cowState.sellToken.contractHasCode, speed: speed, now: now
        )
        // A taxa maxima das transacoes dos dois lados, mais o valor embrulhado, cabe no saldo
        // nativo (o CoWPlanner conferiu so o lado dele).
        let evm = (cow.signingPlan.transactions + oneInch.signingPlan.transactions).compactMap { $0 as? EVMTransaction }
        let needed = evm.reduce(BigUInt()) { $0 + $1.fee.maxPerGas * BigUInt($1.gasLimit) + $1.value }
            + (oneInchState.network.l1DataFee ?? 0) * BigUInt(evm.count)
        guard cowState.network.nativeBalance >= needed else {
            throw DualLimitRefusal.plan(.insufficientNativeBalance(needed: needed, available: cowState.network.nativeBalance))
        }
        let cowTx = cow.signingPlan.transactions
        let oneTx = oneInch.signingPlan.transactions
        let transactions = Array(cowTx.dropLast()) + Array(oneTx.dropLast()) + [cowTx[cowTx.count - 1], oneTx[oneTx.count - 1]]
        // Os nonces das transacoes seguem em sequencia (a 1inch ja comeca depois da CoW).
        let nonces = transactions.compactMap { ($0 as? EVMTransaction)?.nonce }
        guard nonces == nonces.sorted(), Set(nonces).count == nonces.count,
              nonces.isEmpty || nonces.last! - nonces.first! == UInt64(nonces.count - 1)
        else { throw DualLimitRefusal.plan(.nonceSourcesDisagree) }
        let review = dualReview(intent: intent, cow: cow.signingPlan.review, oneInch: oneInch.signingPlan.review,
                                transactionCount: transactions.count)
        let signing = SigningPlan(walletID: walletID, chain: chain, review: review, transactions: transactions, createdAt: now)
        return DualLimitOrderPlan(cow: cow, oneInch: oneInch, signingPlan: signing)
    }

    /// A ordem so da 1inch.
    public static func planSolo(
        walletID: UUID, account: EVMAccount, intent: CoWLimitOrderIntent, state: OneInchChainState,
        sellTokenState: EVMTokenState, speed: EVMFeeSpeed = .normal, now: Date = .now
    ) throws -> OneInchLimitOrderPlan {
        guard OneInchProtocol.supports(intent.chain) else { throw DualLimitRefusal.unsupportedChain }
        guard intent.style == .limit else { throw DualLimitRefusal.notALimitOrder }
        guard intent.buy.contract != nil, !intent.sell.isNative else { throw DualLimitRefusal.nativeBuyNotSupported }
        let approvalTotal = state.openSellTotal + intent.sellAmount
        guard sellTokenState.balance >= approvalTotal else {
            throw DualLimitRefusal.cow(.insufficientBalance(needed: approvalTotal, available: sellTokenState.balance))
        }
        return try planOneInch(walletID: walletID, account: account, intent: intent, state: state, cowPlan: nil,
                               tokenHasCode: sellTokenState.contractHasCode, approvalTotal: approvalTotal, speed: speed, now: now)
    }

    static func planOneInch(
        walletID: UUID, account: EVMAccount, intent: CoWLimitOrderIntent, state: OneInchChainState, cowPlan: CoWLimitOrderPlan?,
        tokenHasCode: Bool, approvalTotal: BigUInt? = nil, speed: EVMFeeSpeed, now: Date
    ) throws -> OneInchLimitOrderPlan {
        let chain = intent.chain
        guard state.network.chain.id == chain.id else { throw DualLimitRefusal.plan(.chainMismatch) }
        guard state.network.destinationHasCode else { throw DualLimitRefusal.routerHasNoCode }
        guard OneInchNonces.slotRange.contains(state.slot) else { throw DualLimitRefusal.slotInUse }
        guard state.slotWord.isZero else { throw DualLimitRefusal.slotInUse }
        let nonce = OneInchNonces.nonce(slot: state.slot)
        let order: OneInchOrder
        let sellToken: EVMToken
        do {
            if let cowPlan {
                order = try OneInchOrder(sibling: cowPlan.order, cowUID: cowPlan.uid, owner: account.address, nonce: nonce)
                try order.check(owner: account.address, cowUID: cowPlan.uid)
            } else {
                guard let buy = intent.buy.contract, let token = intent.orderSellToken else { throw DualLimitRefusal.nativeBuyNotSupported }
                let validTo = UInt32(min(Double(UInt32.max), (now.timeIntervalSince1970 + intent.validFor).rounded(.down)))
                order = try OneInchOrder(solo: intent, sellToken: token.contract, buyToken: buy, validTo: validTo, nonce: nonce)
                try order.checkSolo(owner: account.address)
            }
            guard let token = intent.orderSellToken, token.contract == order.makerAsset else { throw OneInchError.unexpectedTraits }
            sellToken = token
        } catch let error as OneInchError {
            throw DualLimitRefusal.oneInch(error)
        }

        // Os nonces das transacoes deste lado vem depois das da CoW.
        var transactions = [any SignableTransaction]()
        let firstNonce: UInt64
        do {
            let cowTransactions = cowPlan?.signingPlan.transactions.filter { $0 is EVMTransaction }.count ?? 0
            firstNonce = try EVMFeeCalculator.nonce(state.network) + UInt64(cowTransactions)
            let total = approvalTotal ?? order.makingAmount
            if state.allowance != total {
                let shifted = EVMNetworkState(
                    chain: state.network.chain, pendingNonces: [firstNonce, firstNonce], localNextNonce: nil, localPendingCount: 0,
                    baseFeePerGas: state.network.baseFeePerGas, priorityFees: state.network.priorityFees,
                    gasEstimate: state.network.gasEstimate, l1DataFee: state.network.l1DataFee,
                    nativeBalance: state.network.nativeBalance, destinationHasCode: true
                )
                let approve = try EVMPlanner.planApprove(
                    walletID: walletID, account: account, token: sellToken, spender: OneInchProtocol.router,
                    amount: .exact(total), state: shifted,
                    tokenState: EVMTokenState(contractHasCode: tokenHasCode, balance: total, allowance: state.allowance),
                    policy: EVMCallPolicy(approvedSpenders: [OneInchProtocol.router]), speed: speed, now: now
                )
                transactions += approve.transactions
            }
        } catch let error as EVMPlanError {
            throw DualLimitRefusal.plan(error)
        }

        let message = try EIP712ValidatedMessage(
            order.typedData(), chain: chain, account: account, allowlist: [OneInchProtocol.orderRule(order: order)]
        )
        guard message.digest == (try order.orderHash()) else { throw DualLimitRefusal.oneInch(.unexpectedTraits) }
        transactions.append(message)

        let review = oneInchReview(intent: intent, order: order, sellToken: sellToken, approves: transactions.count - 1,
                                   sibling: cowPlan != nil, firstNonce: firstNonce)
        let plan = SigningPlan(walletID: walletID, chain: chain, review: review, transactions: transactions, createdAt: now)
        return OneInchLimitOrderPlan(signingPlan: plan, order: order, orderHash: message.digest, cowUID: cowPlan?.uid)
    }

    /// A revisao das duas juntas: a venda uma vez so (so uma das duas pode executar, o saldo e um
    /// so), e as linhas de cada provedor, sob o nome dele.
    static func dualReview(intent: CoWLimitOrderIntent, cow: PlanReview, oneInch: PlanReview, transactionCount: Int) -> PlanReview {
        var lines: [PlanReview.Line] = [
            .init(kitText("Onde"), kitText("Na CoW e na 1inch ao mesmo tempo. A primeira que executar leva, e a outra deixa de valer")),
            .init(kitText("Por que é seguro"), kitText("A ordem vende o saldo inteiro deste token. Depois que uma executa, não sobra nada para a outra vender, e a da 1inch tem na própria rede a condição de só valer enquanto a da CoW não executou")),
        ]
        lines += cow.lines.map { PlanReview.Line(kitText("CoW: \($0.label)"), $0.value, verbatim: $0.verbatim, role: $0.role) }
        lines += oneInch.lines.map { PlanReview.Line(kitText("1inch: \($0.label)"), $0.value, verbatim: $0.verbatim, role: $0.role) }
        return PlanReview(
            kind: .limitOrder,
            title: kitText("Ordem limite na CoW e na 1inch: vender \(TradeText.amount(intent.sellAmount, intent.sell)) por \(intent.buy.symbol)"),
            lines: lines, warnings: cow.warnings + oneInch.warnings, transactionCount: transactionCount,
            outgoing: cow.outgoing, incomingMinimum: cow.incomingMinimum, beneficiary: cow.beneficiary
        )
    }

    static func oneInchReview(intent: CoWLimitOrderIntent, order: OneInchOrder, sellToken: EVMToken, approves: Int,
                              sibling: Bool, firstNonce: UInt64) -> PlanReview {
        let expiry = NumberStyle.current.utcStamp(Date(timeIntervalSince1970: TimeInterval(OneInchProtocol.expiration(ofTraits: order.makerTraits))))
        var lines: [PlanReview.Line] = [
            .init(kitText("Rede"), intent.chain.name),
            .init(kitText("Vende"), TradeText.amount(order.makingAmount, intent.sell)),
            .init(kitText("Recebe, no mínimo"), TradeText.amount(order.takingAmount, intent.buy)),
            .init(kitText("Válida até"), expiry),
            .init(kitText("Execução"), kitText("Só inteira, de uma vez")),
            .init(kitText("Destinatário"), order.receiver.checksummed, verbatim: true),
            .init(kitText("Contrato da 1inch"), OneInchProtocol.router.checksummed, verbatim: true, role: .assetReference),
        ]
        if sibling {
            lines.append(.init(kitText("Junto com a CoW"), kitText("A primeira que executar leva. Se a CoW executar antes, esta deixa de valer sozinha, na própria rede")))
        }
        if approves > 0 {
            lines.append(.init(kitText("Autorização"), kitText("Exata: \(EVMText.amount(order.makingAmount, decimals: Int(sellToken.decimals), symbol: sellToken.symbol)), nunca ilimitada")))
            lines.append(.init(kitText("Autorizado a gastar"), OneInchProtocol.router.checksummed, verbatim: true))
        }
        lines.append(.init(kitText("Cancelar"), kitText("Só na rede, pagando taxa de rede: a 1inch não tem cancelamento grátis garantido")))
        return PlanReview(
            kind: .limitOrder, title: kitText("Ordem limite na 1inch: vender \(TradeText.amount(order.makingAmount, intent.sell)) por \(intent.buy.symbol)"),
            lines: lines, transactionCount: approves + 1,
            outgoing: intent.sell.movement(order.makingAmount), incomingMinimum: intent.buy.movement(order.takingAmount),
            beneficiary: order.receiver.checksummed
        )
    }
}

/// O estado de cada lado de uma ordem dupla, so de leitura confirmada da rede (o leitor passa o
/// estado num bloco com as confirmacoes da rede, nunca o pendente).
public struct DualLimitStatus: Sendable, Equatable {
    public enum Side: Sendable, Equatable {
        case open
        /// Executou (a CoW pode ter executado so parte).
        case filled
        /// Deixou de valer porque a outra executou primeiro: na CoW, so com a prova de que a 1inch
        /// preencheu; na 1inch, pelo predicado, assim que a CoW preencheu qualquer parte.
        case lostToOther
        /// O dono cancelou na rede.
        case cancelled
        /// Encerrada por fora da Escalibur.
        case endedElsewhere
        case expired
    }

    public let cow: Side
    public let oneInch: Side

    /// Quem levou: a primeira que executou.
    public var winner: String? {
        if cow == .filled { return "cow" }
        if oneInch == .filled { return "1inch" }
        return nil
    }
}

public enum DualLimitOrderWatch {
    /// `cowFilledAmount`: `filledAmount(uid)` no GPv2Settlement (0 aberta, parte ou tudo
    /// preenchida, o maximo cancelada na rede). `oneInchSlotWord`: a palavra da faixa da ordem da
    /// 1inch (OneInchNonces). `expired`: o prazo das duas (e o mesmo) passou, pelo bloco.
    public static func status(cowFilledAmount: BigUInt, oneInchSlotWord: BigUInt, expired: Bool) -> DualLimitStatus {
        let cowCancelled = cowFilledAmount == BigUInt.uint256Max
        let cowFilled = !cowFilledAmount.isZero && !cowCancelled
        let slot = OneInchNonces.state(ofWord: oneInchSlotWord)
        let oneInch: DualLimitStatus.Side
        switch slot {
        case .filled: oneInch = .filled
        case .cancelled: oneInch = .cancelled
        case .endedElsewhere: oneInch = .endedElsewhere
        case .open:
            // O predicado: qualquer preenchimento da CoW, ou o cancelamento dela na rede (que grava o
            // maximo), ja impede a da 1inch.
            if cowFilled { oneInch = .lostToOther } else if cowCancelled { oneInch = .cancelled } else { oneInch = expired ? .expired : .open }
        }
        let cow: DualLimitStatus.Side
        if cowCancelled { cow = .cancelled }
        else if cowFilled { cow = .filled }
        else if slot == .filled { cow = .lostToOther }
        else { cow = expired ? .expired : .open }
        return DualLimitStatus(cow: cow, oneInch: oneInch)
    }

    /// O saldo do token subiu com as duas abertas: agora as duas podem executar.
    public static func balanceRose(balance: BigUInt, orderAmount: BigUInt) -> Bool {
        balance > orderAmount
    }
}

// MARK: Cancelar e renovar na 1inch

extension DualLimitPlanner {
    /// Cancela na rede, numa transacao so, ate 64 ordens da 1inch do dono (`cancelOrders`, bits 0
    /// e 1 de cada faixa). A 1inch nao tem cancelamento gratis garantido: e sempre na rede.
    /// Serve ao "Cancelar" e ao "Renovar todas" (cancela as antigas; as novas sao planejadas
    /// depois, com faixas novas). `state.gasEstimate` e o desta chamada.
    public static func planOneInchCancellation(
        walletID: UUID, account: EVMAccount, chain: Chain, orders: [(order: OneInchOrder, hash: [UInt8])],
        state: EVMNetworkState, speed: EVMFeeSpeed = .normal, now: Date = .now
    ) throws -> SigningPlan {
        guard OneInchProtocol.supports(chain) else { throw DualLimitRefusal.unsupportedChain }
        guard state.chain.id == chain.id else { throw DualLimitRefusal.plan(.chainMismatch) }
        guard !orders.isEmpty, orders.count <= OneInchNonces.maxPerCancellation else { throw DualLimitRefusal.oneInch(.invalidTraits) }
        let owner = account.address
        // So ordens da Escalibur, do dono, com o hash certo.
        for entry in orders {
            guard entry.order.chain.id == chain.id, entry.order.maker == owner, (try? entry.order.orderHash()) == entry.hash else {
                throw DualLimitRefusal.oneInch(.receiverNotOwner)
            }
            if let uid = OneInchProtocol.cowUID(ofExtension: entry.order.extensionData) {
                do { try entry.order.check(owner: owner, cowUID: uid) } catch let error as OneInchError { throw DualLimitRefusal.oneInch(error) }
            } else {
                do { try entry.order.checkSolo(owner: owner) } catch let error as OneInchError { throw DualLimitRefusal.oneInch(error) }
            }
        }
        let pairs = orders.map { (traits: $0.order.makerTraits, hash: $0.hash) }
        let data: [UInt8]
        do { data = try OneInchNonces.cancelCall(orders: pairs) } catch let error as OneInchError { throw DualLimitRefusal.oneInch(error) }
        let expected = pairs
        let rule = EVMContractCallRule(contract: OneInchProtocol.router, function: OneInchNonces.cancelOrdersFunction) { arguments, value in
            guard value.isZero, arguments.count == 2, let traits = arguments[0].arrayValue, let hashes = arguments[1].arrayValue,
                  traits.count == expected.count * 2, hashes.count == traits.count
            else { throw EVMCallRefusal.ruleRejected("cancelOrders") }
            for (index, entry) in expected.enumerated() {
                let slot = OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: entry.traits))
                guard traits[2 * index].uintValue == entry.traits, traits[2 * index + 1].uintValue == OneInchNonces.markerTraits(slot: slot),
                      hashes[2 * index].bytesValue == entry.hash, hashes[2 * index + 1].bytesValue == entry.hash
                else { throw EVMCallRefusal.ruleRejected("cancelOrders") }
            }
        }
        do {
            let quote = try EVMFeeCalculator.quote(chain: chain, state: state, speed: speed, format: .eip1559, plainTransfer: false)
            let nonce = try EVMFeeCalculator.nonce(state)
            guard state.nativeBalance >= quote.maxCost else {
                throw EVMPlanError.insufficientNativeBalance(needed: quote.maxCost, available: state.nativeBalance)
            }
            let transaction = try EVMTransaction(
                chain: chain, account: account, nonce: nonce, fee: quote.fee, gasLimit: quote.gasLimit,
                to: OneInchProtocol.router, value: 0, data: data
            )
            do {
                _ = try EVMCallGuard.inspect(EVMCallProposal(transaction), policy: EVMCallPolicy(contractRules: [rule]))
            } catch let refusal as EVMCallRefusal {
                throw EVMPlanError.refused(refusal)
            }
            let review = PlanReview(
                kind: .cancelOrder,
                title: orders.count == 1 ? kitText("Cancelar ordem limite na 1inch") : kitText("Cancelar \(orders.count) ordens limite na 1inch"),
                lines: [
                    .init(kitText("Rede"), chain.name),
                    .init(kitText("Como"), kitText("cancelOrders no contrato da 1inch, numa transação só")),
                    .init(kitText("Garantia"), kitText("Garantido depois que a transação confirmar: o contrato não aceita mais estas ordens")),
                    .init(kitText("Contrato"), OneInchProtocol.router.checksummed, verbatim: true, role: .assetReference),
                ] + EVMPlanner.feeLines(chain: chain, quote: quote, count: 1) + [.init(kitText("Nonce"), "\(nonce)")],
                transactionCount: 1
            )
            return SigningPlan(walletID: walletID, chain: chain, review: review, transactions: [transaction], createdAt: now)
        } catch let error as EVMPlanError {
            throw DualLimitRefusal.plan(error)
        } catch is EVMTransactionError {
            throw DualLimitRefusal.plan(.gasLimitAboveCap)
        }
    }
}
