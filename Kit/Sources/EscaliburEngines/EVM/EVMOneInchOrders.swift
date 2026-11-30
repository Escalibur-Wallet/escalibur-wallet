import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

// A ordem limite na 1inch (so nela, ou nas duas com a CoW) no motor EVM. As regras de seguranca
// estao em EscaliburChains (DualLimitPlanner, OneInchProtocol); aqui so se le a rede, se monta o
// pedido e se envia na ordem certa:
//   1. as transacoes de antes (autorizacoes exatas, embrulho), esperando confirmar;
//   2. nas duas: a ordem da CoW (o UID dela esta no predicado da 1inch);
//   3. a ordem da 1inch, pelo relay.
// Se a CoW recusar, a da 1inch nao vai. Se a 1inch recusar depois da CoW aceitar, a da CoW fica
// (sozinha, como uma ordem da CoW comum) e a tela diz isso (`TradeSubmission.note`).
//
// So a recusa da 1inch (um 4xx) e recusa certa. Sem resposta, erro do servidor ou da rede: a ordem
// assinada pode estar com ela (pentest de 29/11/2026). Na ordem so da 1inch, o envio sai incerto, com a
// ordem assinada e o cancelamento na cadeia; o "Enviar de novo" manda a mesma ordem, e a 1inch reconhece o hash.

extension EVMTradeEngine {
    static let oneInchUnavailable = kitText("A 1inch não respondeu agora. Tente de novo em instantes ou crie a ordem só na CoW.")

    /// O que o envio a 1inch deu.
    enum OneInchSubmitOutcome { case created, refused, uncertain }

    func makeOneInchOrder(_ request: LimitOrderRequest) async throws -> SigningPlan {
        guard request.chain.id == chain.id else { throw EVMEngineFailure.wrongChain }
        guard OneInchProtocol.supports(chain) else { throw DualLimitRefusal.unsupportedChain }
        guard request.batch == nil else { throw EVMEngineFailure.batchMismatch }
        let account = try EVMEngineSupport.account(request.account, chain: chain)
        let sell = try EVMEngineSupport.resolve(request.sell, on: chain, allowUnlisted: true).tradeAsset(on: chain)
        let buy = try EVMEngineSupport.resolve(request.buy, on: chain, allowUnlisted: true).tradeAsset(on: chain)
        try await checkUnlistedDecimals([request.sell, request.buy])
        guard !request.minimumOut.isZero else { throw CoWRefusal.zeroBuyAmount }
        guard !request.amountIn.isZero else { throw TradeRefusal.zeroAmount }
        // A 1inch exige prazo; "ate cancelar" vale o mesmo maximo da CoW, e as duas vencem juntas.
        let intent = try CoWLimitOrderIntent(owner: account.address, sell: sell, buy: buy, sellAmount: request.amountIn,
                                             buyAmount: request.minimumOut, validFor: request.validFor ?? CoWProtocol.untilCancelledValidity,
                                             partiallyFillable: request.venue == .both)
        guard intent.buyAmount == request.minimumOut, let sellToken = intent.orderSellToken else {
            throw EVMEngineFailure.limitPriceNotRepresentable
        }

        let listed: OneInchOrderList
        do { listed = try await services.oneInch.openOrders(owner: account.address, chain: chain) } catch {
            throw TradeRefusedForSure(reason: Self.oneInchUnavailable)
        }
        // So contam as ordens da 1inch que ainda valem na rede: a faixa vazia e, sendo irma, a CoW dela
        // sem preenchimento (a API ainda lista por um tempo a que o predicado ja derrubou, como a irma de
        // uma CoW cancelada na rede ao renovar). Na duvida a leitura falha e o plano para.
        var oneInchOpen = BigUInt()
        for item in listed.orders where item.order.makerAsset == sellToken.contract {
            let slot = OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: item.order.makerTraits))
            let word = try await services.oneInchChain.oneInchSlotWord(chain: chain, owner: account.address, slot: slot)
            guard OneInchNonces.state(ofWord: word) == .open else { continue }
            if case .sibling(let uid) = item.kind, !(try await services.chainState.cowFilledAmount(chain: chain, uid: uid)).isZero { continue }
            oneInchOpen = oneInchOpen + (item.remainingMakerAmount ?? item.order.makingAmount)
        }
        let oneInchState = try await services.oneInchChain.readOneInch(intent: intent, openSellTotal: oneInchOpen,
                                                                       localNextNonce: request.nonceQueue?.nextNonce)
        let now = Date()
        switch request.venue {
        case .cow:
            throw EVMEngineFailure.batchMismatch
        case .oneInch:
            let tokenState = try await services.chainState.token(chain: chain, token: sellToken.contract, owner: account.address,
                                                                 spender: OneInchProtocol.router)
            let network = oneInchState.network.applying(request.nonceQueue)
            let state = OneInchChainState(network: network, allowance: oneInchState.allowance, slot: oneInchState.slot,
                                          slotWord: oneInchState.slotWord, openSellTotal: oneInchOpen)
            let plan = try DualLimitPlanner.planSolo(walletID: request.walletID, account: account, intent: intent, state: state,
                                                     sellTokenState: tokenState, now: now)
            await services.pendingOneInch.store(id: plan.signingPlan.id, cow: nil, oneInch: plan, now: now)
            return plan.signingPlan
        case .both:
            var cowOpen = try await services.cow.openSellTotal(owner: account.address, sellToken: sellToken.contract, chain: chain)
            // Renovando: a ordem substituida ja foi cancelada na rede, mas a CoW ainda pode lista-la ate indexar.
            // Sai da soma so se a rede confirma o cancelamento (filledAmount no maximo), como na edicao.
            if let replacing = request.replacing, let uid = Hex.decode(replacing), uid.count == CoWProtocol.uidLength,
               CoWProtocol.owner(ofUID: uid) == account.address,
               let old = try? await services.cow.order(uid: uid, chain: chain, expected: nil),
               old.owner == account.address, old.sellToken == sellToken.contract, old.status == .open,
               (try await services.chainState.cowFilledAmount(chain: chain, uid: uid)) == BigUInt.uint256Max {
                cowOpen = cowOpen.subtractingReportingUnderflow(old.remainingSellAmount) ?? BigUInt()
            }
            let read = try await services.chainState.readCoW(intent: intent, openOrdersSellTotal: cowOpen, localNextNonce: request.nonceQueue?.nextNonce)
            let network = read.network.applying(request.nonceQueue)
            let cowState = CoWChainState(network: network, sellToken: read.sellToken, wrapGasEstimate: read.wrapGasEstimate,
                                         wrapL1DataFee: read.wrapL1DataFee, openOrdersSellTotal: cowOpen)
            let oneState = OneInchChainState(network: network.withGas(oneInchState.network.gasEstimate, l1: oneInchState.network.l1DataFee,
                                                                      hasCode: oneInchState.network.destinationHasCode),
                                             allowance: oneInchState.allowance, slot: oneInchState.slot,
                                             slotWord: oneInchState.slotWord, openSellTotal: oneInchOpen)
            let ceiling = try await services.oneInchChain.tokenBalanceCeiling(chain: chain, token: sellToken.contract, owner: account.address)
            let plan = try DualLimitPlanner.plan(walletID: request.walletID, account: account, intent: intent, cowState: cowState,
                                                 oneInchState: oneState, balanceCeiling: ceiling, now: now)
            await services.pendingOneInch.store(id: plan.signingPlan.id, cow: plan.cow, oneInch: plan.oneInch, now: now)
            return plan.signingPlan
        }
    }

    /// Envia a ordem so da 1inch ou a dupla, na ordem certa. Devolve os ids (UID da CoW, hash da 1inch) e, na dupla que ficou
    /// so na CoW, a nota que a tela mostra. `beforeOneInch` roda logo antes do envio a 1inch.
    func submitOneInchOrder(_ signed: [SignedTransaction], plan: SigningPlan, entry: EVMPendingOneInchOrders.Entry,
                            beforeOneInch: @Sendable () async -> Void = {}) async throws -> TradeSubmission {
        // A 1inch desligada (`OneInchProtocol.enabled`): nada vai a rede, nem as transacoes de antes.
        guard OneInchProtocol.supports(chain) else { throw DualLimitRefusal.unsupportedChain }
        let dual = entry.cow != nil
        let count = plan.transactions.count
        let messages = dual ? 2 : 1
        guard signed.count == count, count >= messages,
              plan.transactions.suffix(messages).allSatisfy({ $0 is EIP712ValidatedMessage })
        else { throw EVMEngineFailure.batchMismatch }
        let prerequisites = plan.transactions.dropLast(messages).compactMap { $0 as? EVMTransaction }
        guard prerequisites.count == count - messages else { throw EVMEngineFailure.batchMismatch }
        let owner = entry.oneInch.order.maker

        if !prerequisites.isEmpty, !entry.prerequisitesDone {
            var pending: [(EVMTransaction, SignedTransaction)] = []
            for pair in try EVMEngineSupport.pairs(Array(signed.prefix(prerequisites.count)), prerequisites) {
                if entry.prerequisitesSent, case .confirmed? = try? await services.reader.status(of: pair.1.id, chain: chain) { continue }
                pending.append(pair)
            }
            await services.pendingOneInch.update(plan.id) { $0.prerequisitesSent = true }
            let ids = pending.isEmpty ? [] : try await EVMEngineSupport.broadcast(pending, chain: chain, route: .publicMempool, reader: services.reader)
            for id in ids { try await waitForConfirmation(id) }
            await services.pendingOneInch.update(plan.id) { $0.prerequisitesDone = true }
        }

        var cowUID: String?
        if let cow = entry.cow {
            if !entry.cowDone {
                await services.pendingOneInch.update(plan.id) { $0.cowSent = true }
                // A ordem da CoW pelo caminho de sempre (appData, envio, UID conferido), com as
                // assinaturas dela: as transacoes de antes da CoW (as primeiras do plano, ja
                // confirmadas acima) e a ordem dela (a penultima).
                let cowPrerequisites = cow.prerequisiteCount
                let cowSigned = Array(signed.prefix(cowPrerequisites)) + [signed[count - 2]]
                if await services.pendingOrders.entry(cow.signingPlan.id) == nil { await services.pendingOrders.store(cow) }
                await services.pendingOrders.markPrerequisitesDone(cow.signingPlan.id)
                let uid = try await submitLimitOrder(cowSigned, plan: cow.signingPlan)
                guard uid == Hex.encode(cow.uid, prefix: true) else { throw EVMEngineFailure.batchMismatch }
                await services.pendingOneInch.update(plan.id) { $0.cowDone = true }
            }
            cowUID = Hex.encode(cow.uid, prefix: true)
        }

        // Daqui em diante a ordem assinada pode estar com a 1inch: o registro fica ate o prazo dela. A marca do app (esta
        // carteira usou a 1inch nesta rede) vem antes de o endereco e a ordem sairem.
        let resend = entry.oneInchSent
        await services.pendingOneInch.update(plan.id) { $0.oneInchSent = true }
        await beforeOneInch()
        let outcome: OneInchSubmitOutcome
        do {
            try await services.oneInch.submit(entry.oneInch, signature: signed[count - 1], owner: owner)
            outcome = .created
        } catch {
            outcome = await oneInchOutcome(error, resend: resend, plan: entry.oneInch, owner: owner)
        }
        await services.oneInchOrders.invalidate(owner: owner, chain: chain)
        let hash = Hex.encode(entry.oneInch.orderHash, prefix: true)
        switch outcome {
        case .created:
            await services.pendingOneInch.finish(plan.id)
            return TradeSubmission(ids: [cowUID, hash].compactMap { $0 })
        case .refused:
            await services.pendingOneInch.finish(plan.id)
            // A da CoW ja existe: a dupla fica so na CoW, registrada como qualquer ordem criada, e a tela diz por que.
            if let cowUID { return TradeSubmission(ids: [cowUID], note: kitText("A ordem ficou só na CoW: a 1inch recusou a parte dela.")) }
            throw TradeRefusedForSure(reason: kitText("A 1inch recusou a ordem. Nada foi criado nela."))
        case .uncertain:
            if let cowUID {
                // A da 1inch pode estar la, presa a da CoW pelo predicado: cancelar a da CoW na rede derruba as duas.
                await services.pendingOneInch.finish(plan.id)
                return TradeSubmission(ids: [cowUID], note: kitText("A ordem está na CoW e pode estar também na 1inch, que não respondeu com certeza. Confira em Ordens abertas."))
            }
            // So na 1inch: a ordem assinada pode estar com ela. O registro fica, e o "Enviar de novo" manda a mesma ordem.
            let approved = prerequisites.contains { $0.value.isZero }
                ? [kitText("A autorização do token entrou na rede antes da recusa e continua valendo.")] : []
            throw TradeSubmissionUncertain(
                detail: nil,
                notes: approved + [kitText("A ordem já foi assinada e pode estar com a 1inch. Só o cancelamento na cadeia garante que ela não executa: custa a taxa da rede e não depende da 1inch.")],
                signedOrder: Self.signedOrder(entry.oneInch, chain: chain)
            )
        }
    }

    /// So o 4xx da 1inch e recusa certa; o que nao chegou a sair do aparelho (sem a chave, assinatura que nao confere) tambem.
    /// Sem resposta, erro do servidor ou da rede: incerto. No reenvio, a 1inch recusa o hash que ja tem: conta como criada so
    /// se a consulta pelo hash devolver esta mesma ordem.
    func oneInchOutcome(_ error: any Error, resend: Bool, plan: OneInchLimitOrderPlan, owner: EVMAddress) async -> OneInchSubmitOutcome {
        switch error {
        case OneInchClientError.rejected:
            guard resend else { return .refused }
            do {
                guard let listed = try await services.oneInch.order(hash: plan.orderHash, owner: owner, chain: chain) else { return .refused }
                return listed.orderHash == plan.orderHash && listed.order == plan.order ? .created : .refused
            } catch {
                return .uncertain
            }
        case OneInchClientError.relayWithoutKey, OneInchClientError.malformedSignature, OneInchClientError.unsupportedChain:
            return .refused
        default:
            return .uncertain
        }
    }

    /// A ordem da 1inch que pode estar com ela, como uma ordem aberta: o id e o hash, e so o cancelamento na cadeia.
    static func signedOrder(_ plan: OneInchLimitOrderPlan, chain: Chain) -> OpenOrder {
        let order = plan.order
        return OpenOrder(
            id: Hex.encode(plan.orderHash, prefix: true), chain: chain,
            sellAssetID: assetID(order.makerAsset, chain: chain), buyAssetID: assetID(order.takerAsset, chain: chain),
            remainingSell: order.makingAmount, minimumBuy: order.takingAmount,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(OneInchProtocol.expiration(ofTraits: order.makerTraits))), sources: 1,
            cancellations: [.onchain], totalSell: order.makingAmount, venue: .oneInch,
            siblingID: plan.cowUID.map { Hex.encode($0, prefix: true) }
        )
    }

    /// A lista da 1inch deste dono nesta rede, pelo cache de 5 minutos (`OneInchOrdersCache`).
    func oneInchListing(owner: EVMAddress) async throws -> OneInchOrderList {
        // A 1inch desligada (`OneInchProtocol.enabled`): a lista nunca pergunta a ela.
        guard OneInchProtocol.supports(chain) else { throw OneInchClientError.unsupportedChain }
        let service = services.oneInch
        let chain = self.chain
        return try await services.oneInchOrders.list(owner: owner, chain: chain) {
            try await service.orders(owner: owner, chain: chain, statuses: "1,2,3")
        }
    }

    // MARK: Ordens abertas da 1inch

    /// Junta as ordens da 1inch (conferidas) as da CoW. A rede decide o estado de cada uma, nunca a
    /// API: a da 1inch aparece so com a faixa vazia na rede e, sendo irma, com `filledAmount` da CoW
    /// zero (senao o predicado ja a impede); a da CoW e marcada como vencida pela irma so quando a
    /// faixa da irma tem so o bit 0 (prova de que a 1inch preencheu). Sem a 1inch (relay fora), sai a
    /// lista da CoW como sempre. A lista da 1inch vem do cache de 5 minutos; a leitura da rede, a cada vez.
    func mergeOneInch(cow: [OpenOrder], owner: EVMAddress) async -> [OpenOrder] {
        guard OneInchProtocol.supports(chain), let listed = try? await oneInchListing(owner: owner) else { return cow }
        var merged = cow
        var oneInch = [OpenOrder]()
        for item in listed.orders {
            let order = item.order
            let slot = OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: order.makerTraits))
            guard let word = try? await services.oneInchChain.oneInchSlotWord(chain: chain, owner: owner, slot: slot) else { continue }
            var siblingUID: [UInt8]?
            if case .sibling(let uid) = item.kind { siblingUID = uid }
            let siblingID = siblingUID.map { Hex.encode($0, prefix: true) }
            switch OneInchNonces.state(ofWord: word) {
            case .filled:
                if let siblingID, let index = merged.firstIndex(where: { $0.id == siblingID }) {
                    merged[index].lostToSibling = true
                    merged[index].siblingID = Hex.encode(item.orderHash, prefix: true)
                }
                continue
            case .cancelled, .endedElsewhere:
                continue
            case .open:
                break
            }
            let validTo = OneInchProtocol.expiration(ofTraits: order.makerTraits)
            if let siblingUID {
                guard let filled = try? await services.chainState.cowFilledAmount(chain: chain, uid: siblingUID), filled.isZero else { continue }
            }
            // As duas abertas e o saldo acima da ordem (chegou mais do token): agora as duas podem
            // executar. A lista avisa para cancelar uma.
            var overBalance = false
            if siblingUID != nil, let held = try? await services.oneInchChain.tokenBalanceCeiling(chain: chain, token: order.makerAsset, owner: owner) {
                overBalance = DualLimitOrderWatch.balanceRose(balance: held, orderAmount: order.makingAmount)
            }
            var entry = OpenOrder(
                id: Hex.encode(item.orderHash, prefix: true), chain: chain,
                sellAssetID: Self.assetID(order.makerAsset, chain: chain), buyAssetID: Self.assetID(order.takerAsset, chain: chain),
                remainingSell: order.makingAmount, minimumBuy: order.takingAmount,
                expiresAt: Date(timeIntervalSince1970: TimeInterval(validTo)), sources: 1, cancellations: [.onchain],
                totalSell: order.makingAmount, receivedBuy: 0, createdAt: item.createdAt, venue: .oneInch, siblingID: siblingID
            )
            entry.dualOverBalance = overBalance
            oneInch.append(entry)
        }
        for open in oneInch {
            if let sibling = open.siblingID, let index = merged.firstIndex(where: { $0.id == sibling }) {
                merged[index].siblingID = open.id
                merged[index].dualOverBalance = open.dualOverBalance
            }
        }
        return merged + oneInch
    }

    // MARK: Cancelar na 1inch

    /// Cancela na rede ordens da 1inch (uma transacao para todas). Cada ordem e buscada de novo pelo
    /// hash e conferida antes: nada da tela entra na transacao sem passar pelo aparelho. A que saiu daqui
    /// sem resposta certa e a 1inch nao lista vem do registro do envio (a mesma ordem assinada aqui).
    public func planOneInchCancel(_ orders: [OpenOrder], walletID: UUID, account: DerivedAccount, nonceQueue: PendingNonceQueue?) async throws -> SigningPlan {
        do {
            guard OneInchProtocol.supports(chain), !orders.isEmpty, orders.allSatisfy({ $0.venue == .oneInch && $0.chain.id == chain.id }) else {
                throw EVMEngineFailure.invalidOrderReference
            }
            let owner = try EVMEngineSupport.account(account, chain: chain)
            var entries = [(order: OneInchOrder, hash: [UInt8])]()
            for open in orders {
                guard open.id.hasPrefix("0x"), let hash = Hex.decode(open.id), hash.count == 32 else { throw EVMEngineFailure.invalidOrderReference }
                let sent = await services.pendingOneInch.sentOrder(hash: hash, maker: owner.address)
                let listed: OneInchListedOrder?
                do {
                    listed = try await services.oneInch.order(hash: hash, owner: owner.address, chain: chain)
                } catch {
                    guard sent != nil else { throw error }
                    listed = nil
                }
                if let listed {
                    entries.append((listed.order, listed.orderHash))
                } else if let sent {
                    entries.append((sent.order, sent.orderHash))
                } else {
                    throw EVMEngineFailure.invalidOrderReference
                }
            }
            let call = try OneInchNonces.cancelCall(orders: entries.map { (traits: $0.order.makerTraits, hash: $0.hash) })
            let state = try await services.oneInchChain.readOneInchCancellation(chain: chain, owner: owner.address, call: call,
                                                                               localNextNonce: nonceQueue?.nextNonce).applying(nonceQueue)
            return try DualLimitPlanner.planOneInchCancellation(walletID: walletID, account: owner, chain: chain, orders: entries, state: state)
        } catch {
            throw EVMEngineMessages.userFacing(error, .cancellation, chain: chain)
        }
    }

    func submitOneInchCancellation(_ signed: [SignedTransaction], plan: SigningPlan) async throws -> [String] {
        let transactions = plan.transactions.compactMap { $0 as? EVMTransaction }
        guard transactions.count == 1, plan.transactions.count == 1, transactions[0].to == OneInchProtocol.router else {
            throw EVMEngineFailure.batchMismatch
        }
        let ordered = try EVMEngineSupport.pairs(signed, transactions)
        // A lista da 1inch guardada sai, tenha a transmissao saido ou nao: a proxima leitura pergunta de novo.
        do {
            let ids = try await EVMEngineSupport.broadcast(ordered, chain: chain, route: .publicMempool, reader: services.reader)
            await services.oneInchOrders.invalidate(owner: transactions[0].account.address, chain: chain)
            return ids
        } catch {
            await services.oneInchOrders.invalidate(owner: transactions[0].account.address, chain: chain)
            throw error
        }
    }
}

extension EVMNetworkState {
    /// O mesmo estado (nonce, taxa, saldo) com o gas, a taxa L1 e o codigo de outro destino.
    func withGas(_ gas: UInt64, l1: BigUInt?, hasCode: Bool) -> EVMNetworkState {
        EVMNetworkState(chain: chain, pendingNonces: pendingNonces, localNextNonce: localNextNonce, localPendingCount: localPendingCount,
                        baseFeePerGas: baseFeePerGas, priorityFees: priorityFees, gasEstimate: gas, l1DataFee: l1,
                        nativeBalance: nativeBalance, destinationHasCode: hasCode)
    }
}
