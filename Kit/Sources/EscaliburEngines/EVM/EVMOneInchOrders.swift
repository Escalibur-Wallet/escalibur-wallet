import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

// A ordem limite na 1inch (so nela, ou nas duas com a CoW) no motor EVM. As regras de seguranca
// estao em EscaliburChains (DualLimitPlanner, OneInchProtocol); aqui so se le a rede, se monta o
// pedido e se envia na ordem certa:
//   1. as transacoes de antes (autorizacoes exatas, embrulho), esperando confirmar;
//   2. nas duas: a ordem da CoW;
//   3. a ordem da 1inch, direto a api.1inch.com (nao ha relay).
// Se a CoW recusar, a da 1inch nao vai. Se a 1inch recusar depois da CoW aceitar, a da CoW fica
// (sozinha, como uma ordem da CoW comum) e a tela diz isso (`TradeSubmission.note`). Nenhum cancelamento vai junto:
// desde 07/12/2026 o app nao assina nem envia cancelamento sozinho, e as gemeas ficam no registro (`DualLimitTwin`) so
// para a lista e o aviso.
//
// So a recusa da 1inch (um 4xx) e recusa certa. Sem resposta, erro do servidor ou da rede: a ordem
// assinada pode estar com ela (pentest de 29/11/2026). Na ordem so da 1inch, o envio sai incerto, com a
// ordem assinada e o cancelamento na cadeia; o "Enviar de novo" manda a mesma ordem, e a 1inch reconhece o hash.

extension EVMTradeEngine {
    /// A 1inch sem resposta ao montar, e a taxa dela recusada. Sem o conselho "so na CoW" (15/12/2026): com a CoW fora do par
    /// (o token que ela nao negocia, `LimitOrderPairSupport`), o conselho era impossivel. Com a CoW entre as opcoes desta
    /// ordem, os textos de antes, com o conselho (`oneInchUnavailableOrCoW`, `oneInchFeeRefusedOrCoW`).
    static let oneInchUnavailable = kitText("A 1inch não respondeu agora. Tente de novo em instantes. Nada foi assinado.")
    static let oneInchFeeRefused = kitText("A 1inch pediu uma taxa fora do que a Escalibur aceita para este par. Nada foi assinado.")
    static let oneInchUnavailableOrCoW = kitText("A 1inch não respondeu agora. Tente de novo em instantes ou crie a ordem só na CoW.")
    static let oneInchFeeRefusedOrCoW = kitText("A 1inch pediu uma taxa fora do que a Escalibur aceita para este par. Nada foi assinado. Crie a ordem só na CoW.")
    /// A trava da gravacao antes da 1inch (14/12/2026): o app nao gravou o registro, e a ordem nao foi a 1inch.
    static let oneInchNotMarked = kitText("A ordem não foi enviada: o aparelho não conseguiu gravá-la antes de enviar à 1inch. A assinatura dela foi descartada. Tente de novo com o app aberto.")
    static let oneInchNotMarkedCoW = kitText("A ordem ficou só na CoW: o aparelho não conseguiu gravar a parte da 1inch antes de enviá-la, e ela não foi enviada. A assinatura dessa parte foi descartada.")
    /// O envio a 1inch parou antes de sair do aparelho (pentest de 15/12/2026, B3): a vez da 1inch neste aparelho passou do
    /// teto, a chave ou a rede faltaram. Nao e recusa da 1inch, e nada precisa ser cancelado na rede.
    static let oneInchNotSent = kitText("A ordem não saiu do aparelho: o envio à 1inch parou antes de começar. A assinatura dela foi descartada, e nada precisa ser cancelado na rede. Tente de novo em alguns minutos.")
    static let oneInchNotSentCoW = kitText("A ordem ficou só na CoW: a parte da 1inch não saiu do aparelho (o envio parou antes de começar). A assinatura dessa parte foi descartada, e nada precisa ser cancelado na rede.")

    /// O que o envio a 1inch deu.
    enum OneInchSubmitOutcome: Equatable {
        case created
        /// A 1inch recusou com certeza; `code`, o `code` da resposta (so letras e numeros), quando veio.
        case refused(code: String?)
        /// G2 do "Renovar todas" (14/12/2026): o HTTP 429 da 1inch. Nada foi aceito; para quem envia uma ordem so, e a mesma
        /// recusa de sempre (o mesmo texto e o mesmo caminho). So o lote le a diferenca (`TradeRefusedForSure.rateLimited`).
        case rateLimited(code: String?)
        case uncertain
        /// Pentest de 15/12/2026, B3: o envio parou antes de sair do aparelho (`OneInchClientError.notSent`), no primeiro envio.
        /// Tratado como a trava recusada: `oneInchSent` volta a falso e o app tira o registro.
        case notSent
    }

    /// A recusa da ordem so da 1inch: ela ja foi assinada e vale no contrato ate o prazo, mesmo fora do livro (pentest iOS B6,
    /// 29/11/2026). O texto diz isso e como cancelar; a tela oferece o cancelamento na cadeia.
    static func oneInchRefusal(code: String?) -> String {
        if let code {
            return kitText("A 1inch recusou a ordem (\(code)). Ela já foi assinada e continua válida no contrato da 1inch até o prazo, mesmo fora do livro. Para garantir que ninguém a execute, cancele na rede: custa a taxa da rede.")
        }
        return kitText("A 1inch recusou a ordem. Ela já foi assinada e continua válida no contrato da 1inch até o prazo, mesmo fora do livro. Para garantir que ninguém a execute, cancele na rede: custa a taxa da rede.")
    }

    /// `cowOffered`: a CoW esta entre as opcoes desta ordem (`LimitOrderVenue.options` com o que os livros disseram do par);
    /// so entao a falta de resposta da 1inch sugere a ordem so na CoW (15/12/2026).
    func makeOneInchOrder(_ request: LimitOrderRequest, cowOffered: Bool = false) async throws -> SigningPlan {
        guard request.chain.id == chain.id else { throw EVMEngineFailure.wrongChain }
        guard OneInchProtocol.supports(chain) else { throw DualLimitRefusal.unsupportedChain }
        // A Escalibur Cold so assina a ordem da 1inch com o firmware que a monta com a FeeTaker (2.13.1.6, com o lote v2:
        // `ColdBatch.signsOneInch`, `coldSignsOneInch`). Com o firmware de antes, a tela esconde a escolha, e o motor recusa por
        // baixo, para nenhum caminho mandar ao aparelho um formato que ele nao confere.
        guard !request.coldWithoutOneInch else { throw DualLimitRefusal.unsupportedChain }
        // O lote na 1inch so na quente ("Renovar todas", 14/12/2026, pedido do dono): a lista da fria continua so da CoW.
        guard request.batch == nil || !request.signsOnColdDevice else { throw EVMEngineFailure.batchMismatch }
        let batch = request.batch
        let account = try EVMEngineSupport.account(request.account, chain: chain)
        let sell = try EVMEngineSupport.resolve(request.sell, on: chain, allowUnlisted: true).tradeAsset(on: chain)
        let buy = try EVMEngineSupport.resolve(request.buy, on: chain, allowUnlisted: true).tradeAsset(on: chain)
        try await checkUnlistedDecimals([request.sell, request.buy])
        guard !request.minimumOut.isZero else { throw CoWRefusal.zeroBuyAmount }
        guard !request.amountIn.isZero else { throw TradeRefusal.zeroAmount }
        // A gemea criada depois para uma ordem que ja esta na CoW (`LimitOrderRequest.twinOf`): so na 1inch, deste dono, com o
        // prazo do UID. A ordem da CoW e conferida mais abaixo, antes de montar.
        var twinOfCoW: [UInt8]?
        if let target = request.twinOf {
            guard case .cow(let text) = target, request.venue == .oneInch, let uid = Hex.decode(text), uid.count == CoWProtocol.uidLength,
                  CoWProtocol.owner(ofUID: uid) == account.address, let validTo = CoWProtocol.validTo(ofUID: uid)
            else { throw SendEngineError.message(LimitTwinOffer.changed) }
            // Com menos de 1 hora de prazo a gemea nao sai (o planejador recusa de novo, com a hora do plano).
            guard CoWLimitOrderIntent.acceptsExactValidTo(validTo, now: services.limitClock()) else {
                throw SendEngineError.message(LimitTwinOffer.tooLate)
            }
            twinOfCoW = uid
        }
        // A 1inch exige prazo; "ate cancelar" vale o mesmo maximo da CoW, e as duas vencem juntas.
        var draft = try CoWLimitOrderIntent(owner: account.address, sell: sell, buy: buy, sellAmount: request.amountIn,
                                            buyAmount: request.minimumOut,
                                            validFor: request.validFor(at: services.limitClock()) ?? CoWProtocol.untilCancelledValidity,
                                            partiallyFillable: request.venue == .both)
        draft.exactValidTo = twinOfCoW.flatMap(CoWProtocol.validTo(ofUID:))
        let intent = draft
        guard intent.buyAmount == request.minimumOut, let sellToken = intent.orderSellToken else {
            throw EVMEngineFailure.limitPriceNotRepresentable
        }
        // No lote, vender o nativo nao entra (o embrulho e por ordem), como na lista da CoW.
        if batch != nil, intent.sell.isNative { throw EVMEngineFailure.quoteMismatch }

        // As leituras independentes ao mesmo tempo (09/12/2026): a lista da 1inch, a da CoW (nas duas), os termos da taxa e a
        // hora da rede (so com registros locais desta conta nesta rede, os unicos que a usam). Cada uma e esperada no lugar em
        // que era lida antes, e o erro que sai e o de antes: a lista da 1inch, as faixas, o par sem contrato, a taxa, o lado da
        // 1inch, e nas duas a lista da CoW e a leitura da CoW.
        let services = self.services, chain = self.chain, owner = account.address
        let buyContract = intent.buy.contract
        // No lote, a lista e a taxa vem das leituras da volta (`OneInchRoundReads`, 15/12/2026): a lista lida uma vez no comeco
        // da volta serve a todas as ordens dela (nada da volta foi enviado ainda; as outras do lote entram pelas somas do lote).
        // FIX 9b (17/12/2026): a soma aberta da CoW (nas duas) tambem.
        let shared = batch?.oneInchReads
        let cowList: Task<BigUInt, any Error>? = request.venue == .both
            ? Task { try await Self.openSellTotal(cow: services.cow, owner: owner, token: sellToken.contract, chain: chain, shared: shared) } : nil
        defer { cowList?.cancel() }
        async let listing = Self.oneInchListingResult(services.oneInch, owner: owner, chain: chain, shared: shared)
        async let feeRead = Self.feeTermsResult(services.oneInch, chain: chain, sellToken: sellToken.contract, buyToken: buyContract,
                                                making: intent.sellAmount, taking: intent.buyAmount, shared: shared)
        let needsClock = request.oneInchRecords.contains { $0.chainID == chain.id && $0.maker == owner }
        async let clock = needsClock ? chainTime() : nil

        let listed: OneInchOrderList
        switch await listing {
        case .success(let list): listed = list
        case .failure(let error):
            // O motivo dito (15/12/2026): sem internet, demora, limite de consultas, recusa desta conexao, ou so sem resposta.
            throw TradeRefusedForSure(reason: EVMEngineMessages.oneInchUnreachable(error, cowOffered: cowOffered))
        }
        // So contam as ordens da 1inch que ainda valem na rede (a faixa vazia; a API ainda lista por um tempo a que ja foi
        // preenchida ou cancelada). A gemea de uma ordem nas duas cuja CoW ja executou ainda vale, e conta. Na duvida a
        // leitura falha e o plano para. A autorizacao ao contrato da 1inch fica nesta soma mais a ordem nova, exata.
        // Os registros locais deste dono nesta rede entram tambem (a 1inch pode nao listar uma ordem viva), uma vez por hash.
        let recorded = Self.usableRecords(request.oneInchRecords, owner: account.address, chain: chain, chainTime: await clock)
        let listedHashes = Set(listed.orders.map { Hex.encode($0.orderHash, prefix: true).lowercased() })
        let known = listed.orders.map(\.order) + recorded.filter { !listedHashes.contains($0.record.orderHash) }.map(\.order)
        // As faixas das que vendem o mesmo token, no maximo 4 leituras de cada vez (o limite dos RPCs publicos), com o erro da
        // primeira na ordem, como antes.
        let selling = known.filter { $0.makerAsset == sellToken.contract }
        let oneInchChain = services.oneInchChain
        // Auditoria de 17/12/2026, M4: no lote, cada faixa e lida uma vez por volta (`OneInchRoundReads.slotWord`): antes cada
        // ordem do mesmo token lia as faixas de todas as outras (100 ordens: ~10 mil leituras por fonte a cada montagem).
        let words = try await OrderedReads.run(count: selling.count, width: Self.slotReadWidth) { index in
            let slot = OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: selling[index].makerTraits))
            guard let shared else { return try await oneInchChain.oneInchSlotWord(chain: chain, owner: owner, slot: slot) }
            return try await shared.slotWord(chain: chain, owner: owner, slot: slot) {
                try await oneInchChain.oneInchSlotWord(chain: chain, owner: owner, slot: slot)
            }
        }
        var oneInchOpen = BigUInt()
        for (order, word) in zip(selling, words) where OneInchNonces.state(ofWord: word) == .open {
            // Inteira, de uma vez: enquanto vale, pode tirar o valor todo.
            oneInchOpen = oneInchOpen + order.makingAmount
        }
        // O lote ("Renovar todas"): as outras ordens novas do lote na 1inch com este token contam como abertas (o saldo e a
        // autorizacao exata ao contrato da 1inch cobrem todas). As antigas da 1inch so saem desta soma pela rede: a faixa
        // fechada (o cancelamento provado antes) ja nao conta acima.
        oneInchOpen = oneInchOpen + (batch?.oneInchOthersSelling ?? 0)
        // A faixa nova nunca e a de uma ordem que o app conhece (revisao de seguranca de 07/12/2026), mesmo que a rede a
        // mostre vazia (a ordem guardada e ainda nao enviada), nem a de um plano anterior do lote.
        let knownSlots = Set(known.map { OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: $0.makerTraits)) })
            .union(batch?.oneInchSlotsAhead ?? [])
        // Os termos da taxa do par, do /fee-info, agora: o livro so aceita a ordem com a taxa em vigor. Conferidos
        // contra as constantes compiladas (OneInchClient.feeTerms); fora delas, nada e montado.
        guard buyContract != nil else { throw DualLimitRefusal.nativeBuyNotSupported }
        let fee: OneInchFeeTerms
        switch await feeRead {
        case .success(let terms?): fee = terms
        case .success(nil): throw DualLimitRefusal.nativeBuyNotSupported
        case .failure(OneInchClientError.feeTermsRefused):
            // A mensagem certa ate a tela (o planLimitOrder deixa SendEngineError passar como esta).
            throw SendEngineError.message(cowOffered ? Self.oneInchFeeRefusedOrCoW : Self.oneInchFeeRefused)
        case .failure(let error):
            throw TradeRefusedForSure(reason: EVMEngineMessages.oneInchUnreachable(error, cowOffered: cowOffered))
        }
        let now = services.limitClock()
        switch request.venue {
        case .cow:
            _ = try await oneInchChain.readOneInchSide(intent: intent, openSellTotal: oneInchOpen, fee: fee, localNextNonce: request.nonceQueue?.nextNonce,
                                                       excludingSlots: knownSlots, account: true)
            throw EVMEngineFailure.batchMismatch
        case .oneInch:
            // O token sai da mesma leitura do lado da 1inch (o mesmo par de fontes, o menor saldo e a menor allowance); antes
            // ele era lido de novo logo depois.
            let side = try await oneInchChain.readOneInchSide(intent: intent, openSellTotal: oneInchOpen, fee: fee,
                                                              localNextNonce: request.nonceQueue?.nextNonce, excludingSlots: knownSlots, account: true)
            guard let oneInchState = side.state(openSellTotal: oneInchOpen, fee: fee) else { throw EVMEngineFailure.batchMismatch }
            let tokenState: EVMTokenState
            if let token = side.token {
                tokenState = token
            } else {
                tokenState = try await services.chainState.token(chain: chain, token: sellToken.contract, owner: owner, spender: OneInchProtocol.router)
            }
            let network = try Self.batchNetwork(oneInchState.network, request: request)
            // Um plano anterior do lote ja autoriza a soma ao contrato da 1inch: este nao autoriza de novo.
            let allowance = batch?.oneInchAllowanceCoveredByEarlier == true ? oneInchOpen + intent.sellAmount : oneInchState.allowance
            let state = OneInchChainState(network: network, allowance: allowance, slot: oneInchState.slot,
                                          slotWord: oneInchState.slotWord, openSellTotal: oneInchOpen, fee: fee)
            if let twinOfCoW {
                // Sem o prazo exato ou sem o token comprado, nada e montado (nunca a gemea sem a conferencia abaixo).
                guard let validTo = intent.exactValidTo, let buyContract else { throw SendEngineError.message(LimitTwinOffer.changed) }
                // A ordem da CoW ja tem gemea: o registro local de uma ordem da 1inch com este UID, ou uma ordem da 1inch aberta
                // deste dono com a mesma venda, o mesmo minimo e o mesmo prazo (a gemea ligada so pelo registro das gemeas).
                let uidText = Hex.encode(twinOfCoW, prefix: true).lowercased()
                // A antiga da 1inch do par que esta gemea substitui ("Renovar todas", so 1inch, 14/12/2026): a faixa dela ja foi
                // provada fechada em `planLimitOrder` (`replacingOneInchSlot` com a referencia), e so ela deixa de contar como
                // gemea viva. Qualquer outro registro com este UID continua recusando a segunda gemea.
                let closedSlot = request.replacingOneInchCancel != nil ? request.replacingOneInchSlot : nil
                let linked = recorded.contains { $0.record.cowUID?.lowercased() == uidText && $0.record.slot != closedSlot }
                let same = zip(selling, words).contains { order, word in
                    OneInchNonces.state(ofWord: word) == .open && order.takerAsset == buyContract && order.makingAmount == intent.sellAmount
                        && order.takingAmount == intent.buyAmount && OneInchProtocol.expiration(ofTraits: order.makerTraits) == UInt64(validTo)
                }
                guard !linked, !same else { throw SendEngineError.message(LimitTwinOffer.alreadyTwinned) }
                try await requireOpenCoWForTwin(uid: twinOfCoW, request: request, owner: owner, sellToken: sellToken.contract, buyToken: buyContract)
            }
            // A autorizacao com a gorjeta da troca (`swapSpeed`: rapida so na Ethereum), dentro dos mesmos tetos.
            let plan = try DualLimitPlanner.planSolo(walletID: request.walletID, account: account, intent: intent, state: state,
                                                     sellTokenState: tokenState, twinOfCoW: twinOfCoW, speed: Self.swapSpeed(chain), now: now)
            await services.pendingOneInch.store(id: plan.signingPlan.id, cow: nil, oneInch: plan, existingCoWUID: twinOfCoW, now: now)
            return plan.signingPlan
        case .both:
            // O lado da 1inch e a leitura da CoW ao mesmo tempo, com a conta lida uma vez para os dois (`readDualLimit`). O lado
            // da 1inch e esperado primeiro, como era lido antes; dele so entram o gas, a taxa L1 e o codigo.
            let replacing = request.replacing, chainState = services.chainState, cow = services.cow
            let offchain = EVMTradeEngine.offchainReplaced(request)
            let othersSelling = batch?.othersSelling ?? 0
            let cowOpen: @Sendable () async throws -> BigUInt = {
                guard var open = try await cowList?.value else { throw EVMEngineFailure.batchMismatch }
                // A antiga cancelada fora da cadeia nunca sai por subtracao (o `filledAmount` dela nao e o maximo, e a
                // subtracao abaixo so vale com ele); se ainda aparece aberta na lista da CoW, o plano para.
                // M4 (17/12/2026): no lote, a lista da volta (a mesma leitura da soma acima), nao uma lista inteira por ordem.
                try await EVMTradeEngine.requireOffchainUnlisted(offchain, cow: cow, owner: owner, chain: chain, shared: shared)
                // Renovando: a ordem substituida ja foi cancelada na rede, mas a CoW ainda pode lista-la ate indexar.
                // Sai da soma so se a rede confirma o cancelamento (filledAmount no maximo), como na edicao.
                if let replacing, let uid = Hex.decode(replacing), uid.count == CoWProtocol.uidLength,
                   CoWProtocol.owner(ofUID: uid) == owner,
                   let old = try? await cow.order(uid: uid, chain: chain, expected: nil),
                   old.owner == owner, old.sellToken == sellToken.contract, old.status == .open,
                   (try await chainState.cowFilledAmount(chain: chain, uid: uid)) == BigUInt.uint256Max {
                    open = open.subtractingReportingUnderflow(old.remainingSellAmount) ?? BigUInt()
                }
                // O lote: as outras ordens novas do lote na CoW com este token contam como abertas.
                return open + othersSelling
            }
            let (read, side) = try await oneInchChain.readDualLimit(intent: intent, cowOpenTotal: cowOpen, oneInchOpenSellTotal: oneInchOpen, fee: fee,
                                                                    localNextNonce: request.nonceQueue?.nextNonce, excludingSlots: knownSlots,
                                                                    cowReader: chainState)
            let network = try Self.batchNetwork(read.network, request: request)
            // O lote: cada spender tem a sua soma e a sua autorizacao. Um plano anterior do lote ja autoriza a soma deste token
            // ao VaultRelayer (`allowanceCoveredByEarlier`) ou ao contrato da 1inch (`oneInchAllowanceCoveredByEarlier`): este
            // nao autoriza de novo naquele spender.
            var sellTokenState = read.sellToken
            if batch?.allowanceCoveredByEarlier == true {
                sellTokenState = EVMTokenState(contractHasCode: read.sellToken.contractHasCode, balance: read.sellToken.balance,
                                               allowance: read.openOrdersSellTotal + intent.sellAmount)
            }
            let oneInchAllowance = batch?.oneInchAllowanceCoveredByEarlier == true ? oneInchOpen + intent.sellAmount : side.allowance
            let cowState = CoWChainState(network: network, sellToken: sellTokenState, wrapGasEstimate: read.wrapGasEstimate,
                                         wrapL1DataFee: read.wrapL1DataFee, openOrdersSellTotal: read.openOrdersSellTotal)
            let oneState = OneInchChainState(network: network.withGas(side.gasEstimate, l1: side.l1DataFee, hasCode: side.routerHasCode),
                                             allowance: oneInchAllowance, slot: side.slot,
                                             slotWord: side.slotWord, openSellTotal: oneInchOpen, fee: fee)
            let plan = try DualLimitPlanner.plan(walletID: request.walletID, account: account, intent: intent, cowState: cowState,
                                                 oneInchState: oneState, backgroundWatch: request.backgroundWatch,
                                                 speed: Self.swapSpeed(chain), now: now)
            await services.pendingOneInch.store(id: plan.signingPlan.id, cow: plan.cow, oneInch: plan.oneInch, now: now)
            return plan.signingPlan
        }
    }

    /// A rede com a fila local e, no lote, os nonces das transacoes dos planos anteriores do lote (`plannedAhead`, ainda nem
    /// transmitidas), como na CoW (`makeLimitOrder`): os nonces do lote ficam consecutivos.
    static func batchNetwork(_ network: EVMNetworkState, request: LimitOrderRequest) throws -> EVMNetworkState {
        let applied = network.applying(request.nonceQueue)
        guard let ahead = request.batch?.plannedAhead, ahead > 0 else { return applied }
        let base = try EVMFeeCalculator.nonce(applied)
        return network.applying(request.nonceQueue, plannedNext: base + ahead, plannedAhead: ahead)
    }

    /// A gemea criada depois (`LimitOrderRequest.twinOf`): a ordem da CoW que ja existe, lida agora da CoW e da rede. Aberta,
    /// deste dono e para ele, com a venda, o minimo e o prazo do pedido, e sem nada executado nem cancelado (na CoW e no
    /// `filledAmount` da rede, que tambem vai ao maximo no cancelamento). Qualquer diferenca, ou a falta de resposta, e nada e
    /// montado.
    func requireOpenCoWForTwin(uid: [UInt8], request: LimitOrderRequest, owner: EVMAddress, sellToken: EVMAddress,
                               buyToken: EVMAddress) async throws {
        let status: CoWOrderStatus
        let filled: BigUInt
        do {
            status = try await services.cow.order(uid: uid, chain: chain, expected: nil)
            filled = try await services.chainState.cowFilledAmount(chain: chain, uid: uid)
        } catch {
            throw SendEngineError.message(LimitTwinOffer.notChecked)
        }
        guard status.uid == uid, status.status == .open, !status.invalidated, status.owner == owner, status.receiver == owner,
              status.sellToken == sellToken, status.buyToken == buyToken, status.sellAmount == request.amountIn,
              status.buyAmount == request.minimumOut, status.validTo == CoWProtocol.validTo(ofUID: uid),
              status.executedSellAmount.isZero, status.executedBuyAmount.isZero, filled.isZero
        else { throw SendEngineError.message(LimitTwinOffer.changed) }
    }

    /// Quantas faixas da 1inch sao lidas de cada vez ao montar (o limite dos RPCs publicos).
    static let slotReadWidth = 4

    /// Auditoria 2 de 17/12/2026, item 1: o aquecimento dos termos da taxa da 1inch antes do toque ("Renovar todas"). A mesma
    /// pergunta que `makeOneInchOrder` faz (`feeTermsResult`: a rede, o token vendido, o comprado, o valor vendido e o minimo, que
    /// e o `takingAmount`), pelas leituras da volta (`OneInchRoundReads`) e portanto pelo guardado do lote
    /// (`OneInchFeeCache.current`). Sem guardado, nada e lido (nao serviria a montagem). So as linhas da 1inch (so 1inch e nas
    /// duas) desta rede, que vendem um token (o nativo nao entra no lote) e compram um com contrato. Cada pergunta uma vez,
    /// ate `slotReadWidth` ao mesmo tempo, na vez da 1inch de quem chama (o lote: `OneInchRateLimiter.patience`).
    public func warmOneInchFees(_ creates: [RenewCreate]) async -> RenewFeeWarmth {
        guard OneInchFeeCache.current != nil, OneInchProtocol.supports(chain) else { return RenewFeeWarmth() }
        var questions: [(sell: EVMAddress, buy: EVMAddress, making: BigUInt, taking: BigUInt)] = []
        var seen = Set<String>()
        for create in creates where create.venue != .cow && create.chain.id == chain.id && !create.amountIn.isZero && !create.minimumOut.isZero {
            guard let sell = try? EVMEngineSupport.resolve(create.sell, on: chain, allowUnlisted: true).tradeAsset(on: chain),
                  let buy = try? EVMEngineSupport.resolve(create.buy, on: chain, allowUnlisted: true).tradeAsset(on: chain),
                  case .token(let sellToken) = sell, case .token(let buyToken) = buy else { continue }
            let key = [Hex.encode(sellToken.contract.bytes), Hex.encode(buyToken.contract.bytes), create.amountIn.decimalString,
                       create.minimumOut.decimalString].joined(separator: "|")
            guard seen.insert(key).inserted else { continue }
            questions.append((sellToken.contract, buyToken.contract, create.amountIn, create.minimumOut))
        }
        guard !questions.isEmpty else { return RenewFeeWarmth() }
        let reads = OneInchRoundReads()
        let service = services.oneInch, chain = self.chain
        let asked = questions
        let results = (try? await OrderedReads.run(count: asked.count, width: Self.slotReadWidth) { index -> Bool? in
            // A tela fechou: o resto fica para a montagem (nada aqui assina nem envia).
            if Task.isCancelled { return nil }
            let question = asked[index]
            switch await Self.feeTermsResult(service, chain: chain, sellToken: question.sell, buyToken: question.buy,
                                             making: question.making, taking: question.taking, shared: reads) {
            case .success(.some): return true
            case .success(nil): return nil
            case .failure(let error): return RenewWaitReason.isRateLimit(error) ? false : nil
            }
        }) ?? []
        return RenewFeeWarmth(asked: asked.count, kept: results.filter { $0 == true }.count,
                              rateLimited: results.contains { $0 == false })
    }

    /// A lista da 1inch, sem lancar: quem espera decide o erro, no lugar de antes. `shared`: as leituras da volta do lote.
    static func oneInchListingResult(_ service: any EVMOneInchService, owner: EVMAddress, chain: Chain,
                                     shared: OneInchRoundReads? = nil) async -> Result<OneInchOrderList, any Error> {
        do {
            let read: @Sendable () async throws -> OneInchOrderList = { try await service.openOrders(owner: owner, chain: chain) }
            if let shared { return .success(try await shared.openOrders(owner: owner, chain: chain, read: read)) }
            return .success(try await read())
        } catch {
            return .failure(error)
        }
    }

    /// Os termos da taxa do par, sem lancar. nil: o par compra o nativo, sem contrato (a recusa de sempre, no lugar dela).
    /// `shared`: as leituras da volta do lote (so a mesma pergunta, o par E os valores, e dividida).
    static func feeTermsResult(_ service: any EVMOneInchService, chain: Chain, sellToken: EVMAddress, buyToken: EVMAddress?,
                               making: BigUInt, taking: BigUInt, shared: OneInchRoundReads? = nil) async -> Result<OneInchFeeTerms?, any Error> {
        guard let buyToken else { return .success(nil) }
        do {
            let read: @Sendable () async throws -> OneInchFeeTerms = {
                try await service.feeTerms(chain: chain, makerAsset: sellToken, takerAsset: buyToken, makingAmount: making, takingAmount: taking)
            }
            if let shared {
                return .success(try await shared.feeTerms(chain: chain, makerAsset: sellToken, takerAsset: buyToken, making: making, taking: taking, read: read))
            }
            return .success(try await read())
        } catch {
            return .failure(error)
        }
    }

    /// Envia a ordem so da 1inch ou a nas duas, na ordem certa. Devolve os ids (UID da CoW, hash da 1inch), na que ficou so
    /// na CoW a nota que a tela mostra, e nas duas o registro das gemeas (`DualLimitTwin`).
    /// `oneInchGate` roda logo antes do envio a 1inch: o app grava ali o registro como enviado, e devolve se gravou. Falso no
    /// primeiro envio, a ordem nao vai a 1inch (revisao de 14/12/2026).
    /// `progress`: o andamento para a tela (`LimitSubmitProgress`): cada transacao de antes, a espera delas, e o envio a cada
    /// livro (nas duas, a CoW e depois a 1inch). So avisa.
    func submitOneInchOrder(_ signed: [SignedTransaction], plan: SigningPlan, entry: EVMPendingOneInchOrders.Entry,
                            oneInchGate: @Sendable () async -> Bool = { true },
                            stillSameSession: (@Sendable () async -> Bool)? = nil,
                            progress: @escaping @Sendable (LimitSubmitProgress) -> Void = { _ in },
                            stop: LimitSubmitStop? = nil) async throws -> TradeSubmission {
        // A 1inch desligada (`OneInchProtocol.enabled`): nada vai a rede, nem as transacoes de antes.
        guard OneInchProtocol.supports(chain) else { throw DualLimitRefusal.unsupportedChain }
        let dual = entry.cow != nil
        let count = plan.transactions.count
        // Nas duas: a ordem da CoW e a da 1inch; so na 1inch, a ordem.
        let messages = dual ? DualLimitOrderPlan.messageCount : 1
        guard signed.count == count, count >= messages,
              plan.transactions.suffix(messages).allSatisfy({ $0 is EIP712ValidatedMessage })
        else { throw EVMEngineFailure.batchMismatch }
        let prerequisites = plan.transactions.dropLast(messages).compactMap { $0 as? EVMTransaction }
        guard prerequisites.count == count - messages else { throw EVMEngineFailure.batchMismatch }
        let owner = entry.oneInch.order.maker
        // O envio em curso neste processo (`OneInchOrderRecords.SendState`, 14/12/2026): enquanto ele dura, o registro que o
        // app gravou antes como nao enviado (`OneInchOrderRecord.attempted` falso) vale como hoje, na lista e nas somas.
        let sendState = services.oneInchSendState
        let oneInchHash = Hex.encode(entry.oneInch.orderHash, prefix: true).lowercased()
        sendState.begin(oneInchHash)
        defer { sendState.end(oneInchHash) }
        // Cada transacao de antes e um passo, a espera da confirmacao outro (so com transacao antes), e cada livro outro: nas
        // duas, a CoW e depois a 1inch.
        let steps = LimitSubmitSteps(total: LimitSubmitSteps.total(prerequisites: prerequisites.count, books: dual ? 2 : 1), report: progress)
        var justConfirmed = false
        // O "Cancelar" (`LimitSubmitStop`) so vale enquanto nenhuma ordem foi (ou pode ter ido) a um livro: no reenvio, nunca.
        let stop = entry.cowSent || entry.cowDone || entry.oneInchSent ? nil : stop
        var waitCut = false

        if !prerequisites.isEmpty, !entry.prerequisitesDone {
            var pending: [(EVMTransaction, SignedTransaction)] = []
            var positions: [Int] = []
            // Auditoria 5, L-3: the confirmed one just before the first that goes again (a landed `approve(spender, 0)` makes
            // the `approve(spender, N)` after it one step with it for the gates).
            var landed: EVMTransaction?
            for (offset, pair) in try EVMEngineSupport.pairs(Array(signed.prefix(prerequisites.count)), prerequisites).enumerated() {
                if entry.prerequisitesSent, case .confirmed? = try? await services.reader.status(of: pair.1.id, chain: chain) {
                    if pending.isEmpty { landed = pair.0 }
                    continue
                }
                pending.append(pair)
                positions.append(offset + 1)
            }
            // Auditoria 4, L-1 e L-3: o que a entrada dizia antes desta tentativa; e a entrada podada no meio volta com a marca.
            let earlier = entry.prerequisitesSent
            await services.pendingOneInch.update(plan.id, restoring: entry) { $0.prerequisitesSent = true }
            let sending = pending, places = positions, landedBefore = landed
            let ids: [String]
            do {
                // Auditoria 3 de 17/12/2026, L-B: a sessao conferida logo antes de cada transmissao.
                ids = sending.isEmpty ? [] : try await EVMEngineSupport.broadcast(
                    sending, chain: chain, route: .publicMempool, reader: services.reader,
                    beforeEach: { steps.emit(prerequisiteStep(sending[$0].0), at: places[$0]) }, gate: stillSameSession,
                    mayPost: RenewSendGate.mayPost, ledger: services.broadcastLedger, landed: landedBefore
                )
            } catch let stopped as EVMBroadcastStopped {
                throw await sessionStopped(stopped, prerequisites: prerequisites, earlier: earlier)
            }
            if !ids.isEmpty {
                // A espera e o passo dela, depois das transacoes de antes (14/12/2026; antes ficava no numero da ultima).
                steps.emit(.confirming, at: prerequisites.count + 1)
                // Nas duas, o appData da CoW vai enquanto a rede confirma (o mesmo da ordem so da CoW): so o registro que deu
                // certo conta; o que falhou e feito de novo no envio da CoW, depois da confirmacao, como sempre.
                let appData = entry.cow.flatMap { entry.cowDone ? nil : $0.appData }
                let wait = try await confirmAll(ids, registering: appData, stop: stop)
                if wait.registered, let cow = entry.cow {
                    if await services.pendingOrders.entry(cow.signingPlan.id) == nil { await services.pendingOrders.store(cow) }
                    await services.pendingOrders.markAppDataDone(cow.signingPlan.id)
                }
                waitCut = !wait.confirmed
                justConfirmed = wait.confirmed
            }
            if !waitCut { await services.pendingOneInch.update(plan.id) { $0.prerequisitesDone = true } }
        }

        // O ponto da decisao do "Cancelar" (`LimitSubmitStop`): o unico, logo antes do primeiro envio a um livro (nas duas, a
        // CoW; so na 1inch, a 1inch). Aceito antes daqui, nada vai a livro nenhum, pelo caminho da recusa certa antes de a
        // ordem da 1inch sair do aparelho (a CoW que recusa a dela nas duas): a ordem guardada da CoW sai, o registro do envio
        // fica com `oneInchSent` falso (o app tira o registro da 1inch gravado antes, `oneInchLeftDevice`). Depois daqui (a
        // CoW aceitou e a 1inch vem a seguir), o pedido nao vale mais.
        if let stop, waitCut || !stop.pass() {
            if let cow = entry.cow { await services.pendingOrders.finish(cow.signingPlan.id) }
            throw stoppedBeforeBook(prerequisites)
        }

        var cowUID: String?
        var twin: DualLimitTwin?
        if let cow = entry.cow {
            if !entry.cowDone {
                // A ordem da CoW pelo caminho de sempre (appData, envio, UID conferido), com as
                // assinaturas dela: as transacoes de antes da CoW (as primeiras do plano, ja
                // confirmadas acima) e a ordem dela (a penultima).
                let cowPrerequisites = cow.prerequisiteCount
                let cowSigned = Array(signed.prefix(cowPrerequisites)) + [signed[count - messages]]
                if await services.pendingOrders.entry(cow.signingPlan.id) == nil { await services.pendingOrders.store(cow) }
                await services.pendingOrders.markPrerequisitesDone(cow.signingPlan.id)
                // Auditoria 3 de 17/12/2026, L-B: a sessao conferida logo antes do envio da metade da CoW (antes, nenhuma
                // conferencia: a CoW saia depois de uma trava e a 1inch parava, o par pela metade). `cowSent` so depois dela.
                let pending = services.pendingOneInch, dualID = plan.id
                let uid: String
                do {
                    uid = try await submitLimitOrder(cowSigned, plan: cow.signingPlan, steps: steps,
                                                     send: (.sendingToCoW, steps.total - 1), confirmedNow: justConfirmed,
                                                     stillSameSession: stillSameSession,
                                                     beforeBook: { [entry] in await pending.update(dualID, restoring: entry) { $0.cowSent = true } },
                                                     resend: entry.cowSent)
                } catch let refused as TradeRefusedForSure where refused.sessionChanged || refused.senderStopped {
                    // Nada foi a livro nenhum: as transacoes de antes (todas do plano, ja confirmadas) ficam na rede. Auditoria 4,
                    // INFO b: o mesmo com o envio em lote parado.
                    throw TradeRefusedForSure(reason: refused.reason, notes: stoppedBeforeBook(prerequisites).notes,
                                              sessionChanged: refused.sessionChanged, prerequisitesConfirmed: !prerequisites.isEmpty,
                                              senderStopped: refused.senderStopped)
                }
                guard uid == Hex.encode(cow.uid, prefix: true) else { throw EVMEngineFailure.batchMismatch }
                await services.pendingOneInch.update(plan.id) { $0.cowDone = true }
            }
            cowUID = Hex.encode(cow.uid, prefix: true)
            twin = Self.twin(cow: cow, oneInch: entry.oneInch, walletID: plan.walletID, chain: chain)
        } else if let existing = entry.existingCoWUID {
            // A gemea criada depois: a da CoW ja existe, e so a da 1inch sai. O registro das gemeas liga as duas.
            twin = Self.twin(cowUID: Hex.encode(existing, prefix: true), oneInch: entry.oneInch.order,
                             oneInchHash: Hex.encode(entry.oneInch.orderHash, prefix: true), walletID: plan.walletID, chain: chain)
        }

        // Daqui em diante a ordem assinada pode estar com a 1inch: o registro fica ate o prazo dela. A marca do app (esta
        // carteira usou a 1inch nesta rede) vem antes de o endereco e a ordem sairem.
        let resend = entry.oneInchSent
        // A trava (revisao de 14/12/2026): o app grava o registro como enviado (`OneInchOrderRecord.attempted`) ANTES do POST.
        // Recusada a gravacao (travado no meio do envio, disco), a ordem nao vai a 1inch: o app morto depois de um POST sem a
        // marca gravada deixaria uma ordem que pode estar no livro e que o proprio app tira dos registros. `oneInchSent` fica
        // falso (`oneInchLeftDevice`), e o app tira o registro gravado antes como nao enviado. No reenvio, a marca ja foi
        // gravada no primeiro envio (so depois dela `oneInchSent` fica verdadeiro, e ela nunca volta, `OneInchOrderRecords.adding`):
        // a ordem pode estar la, e o reenvio segue.
        if !(await oneInchGate()), !resend {
            if let cowUID {
                // A da CoW ja foi aceita: fica so na CoW, como uma ordem simples, sem gemea (a da 1inch nunca saiu do aparelho).
                return TradeSubmission(ids: [cowUID], note: Self.oneInchNotMarkedCoW)
            }
            // So na 1inch: a recusa certa de que nada foi a livro, com o que ja foi a rede antes (as mesmas notas do "Cancelar").
            // Auditoria 3, L-B: a gravacao recusada porque o app travou e, para o lote, "o app travou".
            throw TradeRefusedForSure(reason: Self.oneInchNotMarked, notes: stoppedBeforeBook(prerequisites).notes,
                                      sessionChanged: await sessionGone(stillSameSession),
                                      prerequisitesConfirmed: !prerequisites.isEmpty)
        }
        await services.pendingOneInch.update(plan.id, restoring: entry) { $0.oneInchSent = true }
        // A assinatura vai sair (14/12/2026): neste processo o registro vale como enviado dali em diante (o reenvio com a
        // gravacao recusada, e a resposta incerta).
        let notedHere = sendState.noteAttempted(oneInchHash)
        steps.emit(dual ? .sendingToOneInch : .sending, at: steps.total)
        let outcome: OneInchSubmitOutcome
        do {
            // Pentest de 15/12/2026, F2: a sessao conferida depois da vez da 1inch e antes do POST (`notSent` se mudou).
            // Auditoria 4 de 17/12/2026, INFO b: e o envio em lote ainda corre, na mesma conferencia (depois da vez, logo antes
            // do pedido). Parou: `notSent`, e abaixo a marca dele.
            let senderGate = RenewSendGate.mayPost
            let lastCheck: (@Sendable () async -> Bool)? = stillSameSession == nil && senderGate == nil ? nil : { @Sendable in
                if let stillSameSession, !(await stillSameSession()) { return false }
                if let senderGate, !(await senderGate()) { return false }
                return true
            }
            try await services.oneInch.submit(entry.oneInch, signature: signed[count - messages + (dual ? 1 : 0)], owner: owner,
                                              stillSameSession: lastCheck)
            outcome = .created
        } catch {
            outcome = await oneInchOutcome(error, resend: resend, plan: entry.oneInch, owner: owner)
        }
        await services.oneInchOrders.invalidate(owner: owner, chain: chain)
        let hash = Hex.encode(entry.oneInch.orderHash, prefix: true)
        switch outcome {
        case .notSent:
            // Nada saiu do aparelho (pentest de 15/12/2026, B3): como a trava recusada. A marca volta a "nao saiu"
            // (`oneInchLeftDevice` falso) e o app tira o registro gravado antes; nada de "cancele na rede".
            await services.pendingOneInch.update(plan.id) { $0.oneInchSent = false }
            await services.pendingOneInch.forgetSentIfNothingSent(plan.id)
            // Pentest de 15/12/2026, N5: e o hash deixa de contar como tentado neste processo (so se foi este envio que o anotou).
            if notedHere { sendState.forgetAttempt(oneInchHash) }
            if let cowUID { return TradeSubmission(ids: [cowUID], note: Self.oneInchNotSentCoW) }
            // Auditoria 3 de 17/12/2026, L-B: o `notSent` pela sessao que mudou (`OneInchClient.submit`, F2) volta como "o app
            // travou" (`sessionChanged`), e o lote anota `.locked`, nao `.refused`. Auditoria 4, INFO b: pelo envio em lote
            // parado, `senderStopped` (a ordem fica nao tentada).
            let locked = await sessionGone(stillSameSession)
            let senderOpen = await RenewSendGate.open()
            throw TradeRefusedForSure(reason: Self.oneInchNotSent, notes: stoppedBeforeBook(prerequisites).notes,
                                      sessionChanged: locked, prerequisitesConfirmed: !prerequisites.isEmpty,
                                      senderStopped: !locked && !senderOpen)
        case .created:
            await services.pendingOneInch.finish(plan.id)
            return TradeSubmission(ids: [cowUID, hash].compactMap { $0 }, twin: twin)
        case .refused(let code), .rateLimited(let code):
            // A da CoW ja existe: a ordem fica na CoW, registrada como qualquer ordem criada, e a tela diz por que. A parte da
            // 1inch ja foi assinada e vale no contrato ate o prazo, fora do livro: o registro das gemeas fica, para o vigia, e a
            // ordem assinada vai junto (`signedOrder`), para a tela oferecer o cancelamento na rede, como na so da 1inch. O
            // registro do envio fica ate o prazo (`sentOrder`): o cancelamento a monta dele, sem a 1inch lista-la.
            if let cowUID {
                return TradeSubmission(ids: [cowUID], note: kitText("A ordem ficou na CoW: a 1inch recusou a parte dela. Essa parte já foi assinada e continua válida no contrato da 1inch até o prazo, mesmo fora do livro. Para garantir que ela não execute, cancele na rede: custa a taxa da rede."), twin: twin,
                                       signedOrder: Self.signedOrder(entry.oneInch, chain: chain))
            }
            // So na 1inch: a ordem assinada continua valendo no contrato. O registro fica ate o prazo dela (o cancelamento na
            // cadeia a monta daqui, `sentOrder`, sem a 1inch lista-la), e a tela oferece o cancelamento.
            let approved = prerequisites.contains { $0.value.isZero }
                ? [kitText("A autorização do token entrou na rede antes da recusa e continua valendo.")] : []
            throw TradeRefusedForSure(reason: Self.oneInchRefusal(code: code), notes: approved,
                                      signedOrder: Self.signedOrder(entry.oneInch, chain: chain),
                                      rateLimited: outcome == .rateLimited(code: code), prerequisitesConfirmed: !prerequisites.isEmpty)
        case .uncertain:
            if let cowUID {
                // A da 1inch pode estar la, independente da da CoW: as duas podem executar. O registro das gemeas fica, e a ordem
                // assinada vai junto, com o cancelamento na rede, como na so da 1inch (o registro do envio fica ate o prazo).
                return TradeSubmission(ids: [cowUID], note: kitText("A ordem está na CoW e pode estar também na 1inch, que não respondeu com certeza. Confira em Ordens abertas."), twin: twin,
                                       signedOrder: Self.signedOrder(entry.oneInch, chain: chain))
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

    /// Auditoria 3, L-B: a sessao que assinou mudou (conferida agora). Sem conferencia (fora do lote e da tela que a passa): false.
    func sessionGone(_ stillSameSession: (@Sendable () async -> Bool)?) async -> Bool {
        guard let stillSameSession else { return false }
        return !(await stillSameSession())
    }

    /// So o 4xx da 1inch e recusa certa. O que nao chegou a sair do aparelho (`notSent`) e outro caminho (pentest de 15/12/2026, B3).
    /// Sem resposta, erro do servidor ou da rede: incerto. No reenvio, a 1inch recusa o hash que ja tem: conta como criada so
    /// se a consulta pelo hash devolver esta mesma ordem.
    func oneInchOutcome(_ error: any Error, resend: Bool, plan: OneInchLimitOrderPlan, owner: EVMAddress) async -> OneInchSubmitOutcome {
        switch error {
        case OneInchClientError.rejected(let status, let code):
            // O 429 (pressa demais) continua sendo recusa para quem envia uma ordem so; o lote le a marca e envia de novo.
            let refusal: OneInchSubmitOutcome = status == 429 ? .rateLimited(code: code) : .refused(code: code)
            guard resend else { return refusal }
            do {
                guard let listed = try await services.oneInch.order(hash: plan.orderHash, owner: owner, chain: chain) else { return refusal }
                return listed.orderHash == plan.orderHash && listed.order == plan.order ? .created : refusal
            } catch {
                return .uncertain
            }
        case OneInchClientError.notSent:
            // Parou antes de sair do aparelho (pentest de 15/12/2026, B3). No reenvio, a primeira tentativa pode ter chegado:
            // incerto, e o registro fica.
            return resend ? .uncertain : .notSent
        case OneInchClientError.relayWithoutKey, OneInchClientError.malformedSignature, OneInchClientError.unsupportedChain:
            // A recusa da chave (HTTP 401) depois do envio; os outros nem chegam aqui (`notSent`), ficam por seguranca.
            return .refused(code: nil)
        default:
            return .uncertain
        }
    }

    /// O que o app grava antes de a ordem da 1inch deste plano sair: o registro dela (todos os campos da ordem assinada, o hash,
    /// a carteira, a gemea na CoW) e, nas duas, o registro das gemeas.
    /// Da entrada guardada do plano, a mesma que o envio usa.
    public func oneInchSigning(plan: SigningPlan, signed: [SignedTransaction]) async -> OneInchSigning? {
        guard plan.chain.id == chain.id, let entry = await services.pendingOneInch.entry(plan.id) else { return nil }
        let record = OneInchOrderRecord(order: entry.oneInch.order, orderHash: entry.oneInch.orderHash,
                                        cowUID: entry.cow?.uid ?? entry.existingCoWUID, walletID: plan.walletID)
        var twin: DualLimitTwin?
        if let cow = entry.cow {
            twin = Self.twin(cow: cow, oneInch: entry.oneInch, walletID: plan.walletID, chain: chain)
        } else if let existing = entry.existingCoWUID {
            twin = Self.twin(cowUID: Hex.encode(existing, prefix: true), oneInch: entry.oneInch.order,
                             oneInchHash: Hex.encode(entry.oneInch.orderHash, prefix: true), walletID: plan.walletID, chain: chain)
        }
        return OneInchSigning(record: record, twin: twin)
    }

    /// Os registros locais que valem para este dono nesta rede: a ordem refeita confere o hash e a forma da Escalibur
    /// (`checkSolo`), e o prazo nao passou pela hora da rede (`chainTime`; sem ela, o prazo nao tira nenhum). O resto e
    /// ignorado (nunca vira linha nem cancelamento).
    static func usableRecords(_ records: [OneInchOrderRecord], owner: EVMAddress, chain: Chain, chainTime: Date?) -> [(record: OneInchOrderRecord, order: OneInchOrder)] {
        records.compactMap { record in
            guard record.chainID == chain.id, record.maker == owner, !record.retired(chainTime: chainTime), let order = record.order,
                  (try? order.checkSolo(owner: owner)) != nil else { return nil }
            return (record, order)
        }
    }

    /// O registro das gemeas de uma ordem nas duas: so os ids, a faixa, o prazo e os valores.
    static func twin(cow: CoWLimitOrderPlan, oneInch: OneInchLimitOrderPlan, walletID: UUID, chain: Chain) -> DualLimitTwin {
        let order = cow.order
        return DualLimitTwin(
            walletID: walletID, chainID: chain.id, cowUID: Hex.encode(cow.uid, prefix: true),
            oneInchHash: Hex.encode(oneInch.orderHash, prefix: true),
            oneInchSlot: OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: oneInch.order.makerTraits)),
            validTo: order.validTo, sellAssetID: assetID(order.sellToken, chain: chain), buyAssetID: assetID(order.buyToken, chain: chain),
            sellAmount: order.sellAmount, minimumBuy: order.buyAmount
        )
    }

    /// O registro das gemeas quando so uma das duas ordens e deste plano (a gemea criada depois): os valores e o prazo saem
    /// da ordem da 1inch, que sao os mesmos da ordem da CoW (conferidos ao montar).
    static func twin(cowUID: String, oneInch order: OneInchOrder, oneInchHash: String, walletID: UUID, chain: Chain) -> DualLimitTwin {
        DualLimitTwin(
            walletID: walletID, chainID: chain.id, cowUID: cowUID.lowercased(), oneInchHash: oneInchHash.lowercased(),
            oneInchSlot: OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: order.makerTraits)),
            validTo: UInt32(truncatingIfNeeded: OneInchProtocol.expiration(ofTraits: order.makerTraits)),
            sellAssetID: assetID(order.makerAsset, chain: chain), buyAssetID: assetID(order.takerAsset, chain: chain),
            sellAmount: order.makingAmount, minimumBuy: order.takingAmount
        )
    }

    /// A hora da rede: o menor tempo do ultimo bloco de duas fontes, como `SendEngine.expiry` (o contrato compara o prazo com
    /// o bloco, e nao com o relogio do aparelho). Sem resposta, nil: o prazo nao tira nada.
    public func chainTime() async -> Date? {
        guard let seconds = try? await services.chainState.latestBlockTimestamp(chain: chain) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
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

    /// A lista da 1inch deste dono nesta rede, pelo cache de 5 minutos (`OneInchOrdersCache`). As ordens listadas ja estao
    /// assinadas: a lista segue onde o contrato existe (`OneInchProtocol.deployed`), tambem com o interruptor desligado numa
    /// versao futura, para nao esconder uma ordem viva. Quem decide perguntar e o app, so para a conta que ja mandou ordem a
    /// 1inch nesta rede (`includeOneInch`); a descoberta da fria (`hasOneInchOrders`) segue no interruptor.
    func oneInchListing(owner: EVMAddress) async throws -> OneInchOrderList {
        guard OneInchProtocol.deployed(chain) else { throw OneInchClientError.unsupportedChain }
        let service = services.oneInch
        let chain = self.chain
        return try await services.oneInchOrders.list(owner: owner, chain: chain) {
            try await service.orders(owner: owner, chain: chain, statuses: "1,2,3")
        }
    }

    // MARK: Ordens abertas da 1inch

    /// Junta as ordens da 1inch (conferidas) as da CoW. A rede decide o estado de cada uma, nunca a API: a da 1inch aparece
    /// so com a faixa vazia na rede. Sem a 1inch (a API fora do ar), sai a lista da CoW como sempre. A lista da 1inch vem do cache
    /// de 5 minutos; a leitura da rede, a cada vez. O laco das gemeas vem depois, dos registros (`linkTwins`).
    func mergeOneInch(cow: [OpenOrder], owner: EVMAddress) async -> [OpenOrder] {
        await mergeOneInchWithTokens(cow: cow, owner: owner).map(\.order)
    }

    /// A leitura da 1inch numa passada da lista: as linhas (com o token vendido, para o "sem saldo"), os registros que
    /// acabaram e se a lista da 1inch falhou.
    struct OneInchRead {
        var entries: [(order: OpenOrder, token: EVMAddress?)] = []
        var closed: Set<String> = []
        var listFailed = false
        /// Os registros nao listados por nunca terem saido do aparelho NESTA leitura (pentest de 15/12/2026, B1). So informa:
        /// o app decide pelo registro guardado na hora de gravar, nunca por esta lista.
        var neverSent: Set<String> = []
    }

    /// O mesmo, com o token vendido de cada ordem da 1inch (para o "sem saldo").
    func mergeOneInchWithTokens(cow: [OpenOrder], owner: EVMAddress) async -> [(order: OpenOrder, token: EVMAddress?)] {
        cow.map { (order: $0, token: EVMAddress?.none) } + (await readOneInchOrders(owner: owner, records: [], askAPI: true, chainTime: nil)).entries
    }

    /// As ordens da 1inch deste dono: as dos registros locais (`OneInchOrderRecord`, conferidos) e as da lista da 1inch,
    /// juntas pelo hash. A linha so sai com a faixa vazia na rede, lida a cada vez; a API nunca decide o estado. Sem a lista
    /// (fora do ar, 429), as dos registros continuam, e `listFailed` diz que pode faltar alguma (revisao de seguranca de
    /// 07/12/2026). O registro com a faixa fechada (as duas fontes) ou vencido pela hora da rede (`chainTime`, uma hora de
    /// folga) vai em `closed`, para o app tirar; nunca pelo relogio do aparelho.
    func readOneInchOrders(owner: EVMAddress, records: [OneInchOrderRecord], askAPI: Bool, chainTime: Date?) async -> OneInchRead {
        var read = OneInchRead()
        guard OneInchProtocol.deployed(chain) else { return read }
        // O registro gravado antes do envio cuja assinatura nunca saiu do aparelho (o app fechou ou morreu antes do POST, e
        // nenhum envio deste processo o tem em curso, `OneInchOrderRecords.neverSent`; 14/12/2026): nao e ordem nenhuma. A
        // faixa dele segue aberta na rede, e listado parecia uma ordem viva na 1inch, cujo cancelamento custava a taxa a toa.
        // Nao e listado. Pentest de 15/12/2026, B1: ele NAO vai mais em `closed`. Um "Enviar de novo" que comeca durante esta
        // leitura marca o registro como tentado, e o `closed` velho o tirava depois de a ordem ir a 1inch. Quem tira o nao
        // enviado e o app, pelo registro guardado AGORA (`OneInchOrderRecords.afterRead` confere `neverSent` na hora de gravar).
        let state = services.oneInchSendState
        read.neverSent = Set(records.filter { $0.chainID == chain.id && $0.maker == owner && OneInchOrderRecords.neverSent($0, state: state) }.map(\.orderHash))
        let records = records.filter { !OneInchOrderRecords.neverSent($0, state: state) }
        for record in records where record.chainID == chain.id && record.maker == owner && record.retired(chainTime: chainTime) {
            read.closed.insert(record.orderHash)
        }
        let usable = Self.usableRecords(records, owner: owner, chain: chain, chainTime: chainTime)
        var listed: [OneInchListedOrder] = []
        if askAPI {
            do { listed = try await oneInchListing(owner: owner).orders } catch { read.listFailed = true }
            if await services.oneInchOrders.failing(owner: owner, chain: chain) { read.listFailed = true }
        }
        // O registro com o cancelamento do dono guardado e ainda sem a prova fica ate a prova ou o prazo (pela hora da rede):
        // a transacao e a base dele sao o que a renovacao usa para provar que a ordem nao executou antes (revisao de
        // 07/12/2026). A linha some do mesmo jeito (a faixa fechada).
        let awaitingProof = Set(usable.filter { $0.record.cancelTx != nil && $0.record.cancelProved != true }.map(\.record.orderHash))
        var candidates = [(hash: String, order: OneInchOrder, createdAt: Date?, local: Bool)]()
        for item in usable { candidates.append((item.record.orderHash, item.order, item.record.createdAt, true)) }
        let local = Set(candidates.map(\.hash))
        for item in listed {
            let hash = Hex.encode(item.orderHash, prefix: true).lowercased()
            guard !local.contains(hash) else { continue }
            candidates.append((hash, item.order, item.createdAt, false))
        }
        // O ultimo bloco antes das leituras das faixas: a ordem lida aberta depois dele estava aberta nele (o bit so liga), e a
        // busca do `OrderFilled` comeca dali se a faixa fechar so com o bit 0 (`OneInchFillMemory`).
        let head = candidates.isEmpty ? nil : try? await services.chainState.latestBlockNumber(chain: chain)
        for candidate in candidates {
            let order = candidate.order
            let slot = OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: order.makerTraits))
            // Sem resposta da faixa, a linha fica, como aberta: uma ordem que pode estar viva nunca some da lista nem do que
            // esta preso por falta de leitura (pentest final de 07/12/2026). So a faixa fechada nas duas fontes a tira.
            let word = try? await services.oneInchChain.oneInchSlotWord(chain: chain, owner: owner, slot: slot)
            if let word {
                guard OneInchNonces.state(ofWord: word) == .open else {
                    if candidate.local, !awaitingProof.contains(candidate.hash) { read.closed.insert(candidate.hash) }
                    continue
                }
                if let head { services.fillMemory.note(chain: chain, owner: owner, slot: slot, block: head) }
            }
            let validTo = OneInchProtocol.expiration(ofTraits: order.makerTraits)
            var entry = OpenOrder(
                id: candidate.hash, chain: chain,
                sellAssetID: Self.assetID(order.makerAsset, chain: chain), buyAssetID: Self.assetID(order.takerAsset, chain: chain),
                remainingSell: order.makingAmount, minimumBuy: order.takingAmount,
                expiresAt: Date(timeIntervalSince1970: TimeInterval(validTo)), sources: 1, cancellations: [.onchain],
                totalSell: order.makingAmount, receivedBuy: 0, createdAt: candidate.createdAt, venue: .oneInch
            )
            // A ordem assinada vai na linha, a do registro local e a da lista da 1inch (ja conferida: hash refeito, dono, forma
            // da Escalibur, `OneInchClient.verified`). Pentest de 15/12/2026, B4: sem ela, o cancelamento da ordem so da lista
            // pedia a 1inch de novo pelo hash, na vez curta da tela, e o limite do aparelho o recusava. O cancelamento confere
            // tudo de novo antes de montar (`planOneInchCancel`).
            entry.oneInchOrder = order
            read.entries.append((entry, order.makerAsset))
        }
        return read
    }

    // MARK: As gemeas das ordens nas duas

    public func openOrders(account: DerivedAccount, includeOneInch: Bool, twins: [DualLimitTwin]) async throws -> OpenOrdersRead {
        try await openOrders(account: account, includeOneInch: includeOneInch, twins: twins, oneInchRecords: [])
    }

    public func openOrders(account: DerivedAccount, includeOneInch: Bool, twins: [DualLimitTwin],
                           oneInchRecords: [OneInchOrderRecord]) async throws -> OpenOrdersRead {
        do {
            guard supportsLimitOrders else { throw EVMEngineFailure.limitOrdersUnavailable }
            let owner = try EVMEngineSupport.account(account, chain: chain).address
            let statuses = try await services.cow.openOrders(owner: owner, chain: chain)
            var entries = statuses.map { (order: Self.openOrder(chain: chain)($0), token: Optional($0.sellToken)) }
            // Os registros locais sempre (nao revelam nada: a faixa e lida na rede, como a das gemeas); a lista da 1inch so na
            // conta que ja usou a 1inch nesta rede (`includeOneInch`).
            // O prazo dos registros pela hora da rede, uma leitura por passada (revisao de 07/12/2026).
            let clock = (oneInchRecords.isEmpty && twins.isEmpty) ? nil : await chainTime()
            let oneInch = await readOneInchOrders(owner: owner, records: oneInchRecords, askAPI: includeOneInch, chainTime: clock)
            entries += oneInch.entries
            let now = Date()
            // A gemea cuja ordem da 1inch nunca saiu do aparelho (`OneInchOrderRecords.neverSent`, 14/12/2026) nao liga nada:
            // a da CoW, se foi, aparece sozinha, que e a verdade. Pentest de 15/12/2026, B1: ela volta como veio, sem vigia,
            // para o app nao a tirar como "lida e nao devolvida" (aposentada). Um "Enviar de novo" que comeca durante esta
            // leitura a marca como tentada; quem tira a que nunca saiu e o app, pela gemea guardada AGORA (`DualLimitTwin.afterRead`
            // confere `neverSent` na hora de gravar).
            let unsentTwins = twins.filter { OneInchOrderRecords.neverSent($0, state: services.oneInchSendState) }
            let unsentIDs = Set(unsentTwins.map(\.id))
            let twins = twins.filter { !unsentIDs.contains($0.id) }
            let watched = await watch(twins, owner: owner, now: now, chainTime: clock)
            var orders = Self.linkTwins(entries.map(\.order), twins: watched.filter { $0.chainID == chain.id && Self.owns($0, owner) }, now: now)
            await markUnfunded(&orders, tokens: Dictionary(entries.compactMap { e in e.token.map { (e.order.id, $0) } }, uniquingKeysWith: { a, _ in a }),
                               owner: owner)
            return OpenOrdersRead(orders: orders, twins: watched.filter { !$0.retired(now: now, chainTime: clock) } + unsentTwins,
                                  oneInchClosed: oneInch.closed, oneInchListFailed: oneInch.listFailed,
                                  oneInchNeverSent: oneInch.neverSent, neverSentTwins: unsentIDs)
        } catch {
            throw EVMEngineMessages.userFacing(error, .cancellation, chain: chain)
        }
    }

    public func watchTwins(_ twins: [DualLimitTwin]) async -> [DualLimitTwin] {
        await watch(twins, owner: nil, now: Date(), chainTime: await chainTime())
    }

    static func owns(_ twin: DualLimitTwin, _ owner: EVMAddress) -> Bool { twin.owner == owner }

    /// O registro com o cancelamento que ficou so na memoria (a gravacao recusada), se ele nao tem um gravado.
    static func withRememberedCancel(_ twin: DualLimitTwin, memory: OneInchCancelMemory) -> DualLimitTwin {
        guard twin.oneInchCancelTx == nil, let kept = memory.reference(hash: twin.oneInchHash) else { return twin }
        var twin = twin
        twin.oneInchCancelTx = kept.transaction
        twin.oneInchCancelBase = kept.base
        if kept.proved { twin.oneInchCancelProved = true }
        return twin
    }

    /// O vigia desta rede (`DualLimitTwinWatch.report`) pelos servicos do motor: a CoW pelo menor de duas fontes, a faixa da
    /// 1inch pelas duas concordando, e a prova do cancelamento da 1inch (`OneInchCancelProver`). So le: nada sai daqui, e o
    /// aviso e da checagem de segundo plano. `owner`: so os registros deste dono (a lista aberta); nil, todos desta rede. O
    /// registro sem o cancelamento gravado (a gravacao recusada) leva o da memoria deste processo (`OneInchCancelMemory`), e
    /// o que voltar vai aos metadados na proxima gravacao. `chainTime`: a hora da rede para o prazo.
    func watch(_ twins: [DualLimitTwin], owner: EVMAddress?, now: Date, chainTime: Date?) async -> [DualLimitTwin] {
        let services = self.services
        let memory = services.cancelMemory
        let mine = twins.filter { owner == nil || Self.owns($0, owner!) }.map { Self.withRememberedCancel($0, memory: memory) }
        let others = twins.filter { owner != nil && !Self.owns($0, owner!) }
        // O ultimo bloco antes das leituras: a gemea da 1inch lida aberta depois dele estava aberta nele (`OneInchFillMemory`).
        let head = mine.contains(where: { $0.chainID == chain.id }) ? try? await services.chainState.latestBlockNumber(chain: chain) : nil
        let watched = await DualLimitTwinWatch.report(
            mine, chain: chain, now: now, chainTime: chainTime,
            filled: { chain, uid in try await services.chainState.cowFilledAmount(chain: chain, uid: uid) },
            slotWord: { chain, owner, slot in
                let word = try await services.oneInchChain.oneInchSlotWord(chain: chain, owner: owner, slot: slot)
                if OneInchNonces.state(ofWord: word) == .open, let head { services.fillMemory.note(chain: chain, owner: owner, slot: slot, block: head) }
                return word
            },
            cancelOutcome: { chain, owner, twin in
                await DualLimitTwinWatch.proof(twin, chain: chain, owner: owner) { hash, tx, base in
                    // F3 (16/12/2026): as marcas permanentes so com o bloco definitivo pela politica de antes.
                    try await services.oneInchChain.oneInchCancelOutcome(chain: chain, owner: owner, orderHash: hash, transaction: tx, base: base,
                                                                         final: true)
                }
            },
            // A faixa so com o bit 0: executada so com o `OrderFilled` desta ordem achado nas duas fontes.
            oneInchFill: { [self] _, owner, twin in
                guard let hash = Hex.decode(twin.oneInchHash), hash.count == 32 else { return nil }
                return await searchOneInchFill(owner: owner, orderHash: hash, slot: twin.oneInchSlot)
            },
            // A da CoW cancelada na rede pelo dono: a prova de que nenhum `Trade` dela veio antes do `invalidateOrder`.
            cowCancelOutcome: { chain, owner, twin in
                guard let uid = twin.cowUIDBytes, let tx = twin.cowCancelTx, let base = twin.cowCancelBase else { return nil }
                switch try? await services.chainState.cowCancelOutcome(chain: chain, owner: owner, uid: uid, transaction: tx, base: base,
                                                                         final: true) {
                case .cancelledFirst?: return .cancelledFirst
                case .filledFirst?: return .filledFirst
                case .pendingFinality?, nil: return nil
                }
            }
        ).twins
        // A ordem de entrada, para o app comparar.
        return twins.compactMap { twin in watched.first { $0.id == twin.id } ?? others.first { $0.id == twin.id } }
    }

    /// Liga as gemeas na lista pelos registros: o id da outra, o estado das duas e, quando as duas executaram (e por isso
    /// ja nao estao abertas), as duas como executadas.
    static func linkTwins(_ orders: [OpenOrder], twins: [DualLimitTwin], now: Date = Date()) -> [OpenOrder] {
        var orders = orders
        var executed = [OpenOrder]()
        for twin in twins {
            let cowIndex = orders.firstIndex { $0.venue == .cow && $0.id.lowercased() == twin.cowUID.lowercased() }
            var oneIndex = orders.firstIndex { $0.venue == .oneInch && $0.id.lowercased() == twin.oneInchHash.lowercased() }
            // A da 1inch aberta na rede, sem registro local nem lista (uma gemea de antes desta versao, com a 1inch sem responder):
            // a linha sai do registro das gemeas, com o cancelamento pelos traits refeitos (revisao de seguranca de 07/12/2026).
            if oneIndex == nil, [.bothOpen, .stillValidOnOneInch, .onlyOneInchOpen, .cowCancelledUnproven].contains(twin.mark),
               let entry = oneInchRow(from: twin) {
                orders.append(entry)
                oneIndex = orders.count - 1
            }
            // Uma fechou na rede sem executar: a que sobra e uma ordem simples, sem a nota do dobro e com o Editar (sem irma).
            if twin.mark == .onlyCoWOpen || twin.mark == .onlyOneInchOpen { continue }
            if let cowIndex { orders[cowIndex].siblingID = twin.oneInchHash }
            if let oneIndex { orders[oneIndex].siblingID = twin.cowUID }
            switch twin.mark {
            case .bothOpen:
                if let cowIndex { orders[cowIndex].twin = .bothOpen }
                if let oneIndex { orders[oneIndex].twin = .bothOpen }
            case .oneInchFilledCowOpen:
                // A da 1inch executou: a da CoW ainda vale, com o cancelar como acao principal.
                if let cowIndex { orders[cowIndex].twin = .oneInchFilledCowOpen }
            case .stillValidOnOneInch:
                if let oneIndex { orders[oneIndex].twin = .stillValidOnOneInch }
                // A da CoW executou em parte e segue aberta: nao se renova (a da 1inch antiga continuaria ao lado das novas).
                if let cowIndex { orders[cowIndex].twin = .cowFilledTwinOpen }
            case .bothFilled:
                if let cowIndex { orders[cowIndex].twin = .executedTwin }
                if let oneIndex { orders[oneIndex].twin = .executedTwin }
                guard let chain = Chain.all.first(where: { $0.id == twin.chainID }) else { continue }
                let expires = Date(timeIntervalSince1970: TimeInterval(twin.validTo))
                if cowIndex == nil {
                    var entry = OpenOrder(id: twin.cowUID, chain: chain, sellAssetID: twin.sellAssetID, buyAssetID: twin.buyAssetID,
                                          remainingSell: twin.sellAmount - min(twin.cowFilledAmount, twin.sellAmount), minimumBuy: twin.minimumBuy,
                                          expiresAt: expires, sources: 1, cancellations: [], totalSell: twin.sellAmount,
                                          createdAt: twin.bothFilledAt, venue: .cow, siblingID: twin.oneInchHash)
                    entry.twin = .executedTwin
                    executed.append(entry)
                }
                if oneIndex == nil {
                    var entry = OpenOrder(id: twin.oneInchHash, chain: chain, sellAssetID: twin.sellAssetID, buyAssetID: twin.buyAssetID,
                                          remainingSell: 0, minimumBuy: twin.minimumBuy, expiresAt: expires, sources: 1, cancellations: [],
                                          totalSell: twin.sellAmount, createdAt: twin.bothFilledAt, venue: .oneInch, siblingID: twin.cowUID)
                    entry.twin = .executedTwin
                    executed.append(entry)
                }
            case .oneInchClosedUnproven:
                // A da 1inch fechou sem a prova de que nao executou antes: o par segue ligado, e a da CoW nao se edita nem se
                // renova ate a prova (revisao de 07/12/2026). Com o cancelamento do dono e a base guardados, a prova vem na
                // leitura seguinte; sem eles (encerrada por fora), nunca vem.
                // A faixa so com o bit 0 e sem `OrderFilled` achado: executada, ou cancelada fora deste app. A nota diz isso,
                // sem afirmar que executou (pentest final de 07/12/2026).
                if let cowIndex {
                    orders[cowIndex].twin = twin.oneInchEndedUnknown == true ? .oneInchEndedMaybeFilled
                        : twin.oneInchCancelTx == nil ? .oneInchClosedUnprovable
                        // Cancelada por este app sem a base (o cancelamento nunca fica preso a ela): sem prova possivel.
                        : twin.oneInchCancelBase == nil ? .oneInchCancelledNoProof : .oneInchClosedChecking
                }
            case .cowCancelledUnproven:
                // A da CoW cancelada na rede sem a prova de que nao executou antes (o maximo apaga o que foi preenchido): a
                // da 1inch segue ligada ao par, com a nota. Com o cancelamento do dono e a base guardados, a prova vem numa
                // leitura seguinte; sem eles, nunca vem.
                if let oneIndex {
                    orders[oneIndex].twin = twin.cowCancelTx != nil && twin.cowCancelBase != nil ? .cowCancelledChecking : .cowCancelledUnknown
                }
            case .settled, .onlyCoWOpen, .onlyOneInchOpen:
                break
            }
        }
        return orders + executed
    }

    /// A linha da 1inch refeita do registro das gemeas: o prazo e a faixa dele dao os traits da ordem (a forma da Escalibur,
    /// `OneInchProtocol.makerTraits`), que bastam ao `cancelOrders` (o contrato so usa o nonce). Os valores sao os da gemea.
    static func oneInchRow(from twin: DualLimitTwin) -> OpenOrder? {
        guard let chain = twin.chain, OneInchNonces.slotRange.contains(twin.oneInchSlot), let hash = Hex.decode(twin.oneInchHash), hash.count == 32,
              let traits = try? OneInchProtocol.makerTraits(expiration: UInt64(twin.validTo), nonce: OneInchNonces.nonce(slot: twin.oneInchSlot))
        else { return nil }
        var entry = OpenOrder(id: twin.oneInchHash.lowercased(), chain: chain, sellAssetID: twin.sellAssetID, buyAssetID: twin.buyAssetID,
                              remainingSell: twin.sellAmount, minimumBuy: twin.minimumBuy,
                              expiresAt: Date(timeIntervalSince1970: TimeInterval(twin.validTo)), sources: 1, cancellations: [.onchain],
                              totalSell: twin.sellAmount, receivedBuy: 0, venue: .oneInch)
        entry.oneInchTwinTraits = traits
        return entry
    }

    /// O "sem saldo para executar agora" dos dois livros: o saldo e a autorizacao de cada livro, pelo maior de duas fontes,
    /// uma leitura por token e livro. A da 1inch (inteira) precisa do valor todo; a da CoW (em partes), de qualquer coisa.
    /// Sem resposta da rede, nenhuma marca.
    func markUnfunded(_ orders: inout [OpenOrder], tokens: [String: EVMAddress], owner: EVMAddress) async {
        var funding = [String: (balance: BigUInt, allowance: BigUInt)]()
        for index in orders.indices where orders[index].twin != .executedTwin && !orders[index].cancellations.isEmpty {
            guard let token = tokens[orders[index].id] else { continue }
            let spender = orders[index].venue == .oneInch ? OneInchProtocol.router : CoWProtocol.vaultRelayer
            let key = "\(Hex.encode(token.bytes))|\(Hex.encode(spender.bytes))"
            if funding[key] == nil {
                guard let read = try? await services.oneInchChain.tokenFunding(chain: chain, token: token, owner: owner, spender: spender) else { continue }
                funding[key] = read
            }
            guard let available = funding[key].map({ min($0.balance, $0.allowance) }) else { continue }
            let remaining = orders[index].remainingSell
            orders[index].unfunded = orders[index].venue == .oneInch ? available < remaining : (available.isZero && !remaining.isZero)
        }
    }

    // MARK: Cancelar na 1inch

    /// Cancela na rede ordens da 1inch (uma transacao para todas). Cada ordem vem, nesta ordem: do registro local do app
    /// (`OpenOrder.oneInchOrder`), da 1inch pelo hash, do registro do envio (a mesma ordem assinada aqui, sem resposta certa)
    /// ou, numa gemea sem nenhum desses, dos traits refeitos do registro das gemeas (`oneInchTwinTraits`). A lista e o
    /// cancelamento nao dependem da API da 1inch (revisao de seguranca de 07/12/2026). Tudo passa pelas conferencias do
    /// planejador (hash refeito, forma da Escalibur) antes de entrar na transacao. Antes de montar, a faixa de cada uma e lida
    /// na rede: com o bit 0 ligado ela ja executou (ou acabou), e nada e montado.
    public func planOneInchCancel(_ orders: [OpenOrder], walletID: UUID, account: DerivedAccount, nonceQueue: PendingNonceQueue?) async throws -> SigningPlan {
        do {
            // `deployed`: o cancelamento de uma ordem ja assinada nunca fica preso ao interruptor de lancamento.
            guard OneInchProtocol.deployed(chain), !orders.isEmpty, orders.allSatisfy({ $0.venue == .oneInch && $0.chain.id == chain.id }) else {
                throw EVMEngineFailure.invalidOrderReference
            }
            let owner = try EVMEngineSupport.account(account, chain: chain)
            var entries = [(order: OneInchOrder, hash: [UInt8])]()
            var fromTwins = [(traits: BigUInt, hash: [UInt8])]()
            for open in orders {
                guard open.id.hasPrefix("0x"), let hash = Hex.decode(open.id), hash.count == 32 else { throw EVMEngineFailure.invalidOrderReference }
                if let local = open.oneInchOrder, (try? local.orderHash()) == hash, local.maker == owner.address {
                    entries.append((local, hash))
                    continue
                }
                let sent = await services.pendingOneInch.sentOrder(hash: hash, maker: owner.address)
                let listed: OneInchListedOrder?
                do {
                    listed = try await services.oneInch.order(hash: hash, owner: owner.address, chain: chain)
                } catch {
                    guard sent != nil || open.oneInchTwinTraits != nil else { throw error }
                    listed = nil
                }
                if let listed, listed.orderHash == hash {
                    entries.append((listed.order, listed.orderHash))
                } else if let sent {
                    entries.append((sent.order, sent.orderHash))
                } else if let traits = open.oneInchTwinTraits {
                    fromTwins.append((traits, hash))
                } else {
                    throw EVMEngineFailure.invalidOrderReference
                }
            }
            // A faixa de cada uma, agora (as duas fontes): ja executada, o cancelamento nao desfaz a venda e so ligaria o bit 1
            // por cima, e a palavra ficaria igual a de uma cancelada.
            let traits = entries.map(\.order.makerTraits) + fromTwins.map(\.traits)
            let slots = traits.map { OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: $0)) }
            // So as duas fontes com o bit ligado dizem "ja encerrada". A leitura que nao veio nao segura o cancelamento de uma
            // ordem que ja existe (pentest final de 07/12/2026).
            // Auditoria de 17/12/2026, M5: as faixas lidas ate 8 ao mesmo tempo (eram uma atras da outra, ate 62 por bloco).
            let chainState = services.oneInchChain, ownerAddress = owner.address, slotChain = self.chain
            let uniqueSlots = Array(Set(slots)).sorted()
            let words = try await OrderedReads.run(count: uniqueSlots.count, width: 8) { index in
                try? await chainState.oneInchSlotWord(chain: slotChain, owner: ownerAddress, slot: uniqueSlots[index])
            }
            if words.contains(where: { word in word.map { !($0 % 2).isZero } ?? false }) {
                throw SendEngineError.message(Self.oneInchAlreadyEnded)
            }
            // A base da prova (revisao de 07/12/2026): o bloco, fixado pelo hash, em que as duas fontes leram cada faixa com o
            // bit 0 desligado. A prova depois le so os `OrderFilled` dali ate o bloco do cancelamento, sem estado historico.
            // A base e opcional: se nao der para ler (a rede sem resposta, fontes discordando), o cancelamento sai sem ela,
            // com a nota na revisao, e so o Renovar e o Editar ficam sem a prova. Cancelar nunca fica preso a prova.
            // M5 (17/12/2026): no lote (o contexto paciente da 1inch), so a leitura da base e repetida, ate 3 vezes com 2 s entre
            // elas, em vez de o condutor montar o bloco inteiro de novo (as consultas a 1inch pelo hash e as faixas).
            var base: OneInchCancelBase?
            let baseReads = OneInchRateLimiter.patience == .patient ? Self.batchBaseReads : 1
            for attempt in 1...baseReads {
                do {
                    base = try await services.oneInchChain.oneInchCancelBase(chain: chain, owner: owner.address, slots: slots)
                } catch is OneInchSlotEnded {
                    throw SendEngineError.message(Self.oneInchAlreadyEnded)
                } catch {
                    base = nil
                }
                if base != nil || attempt == baseReads { break }
                try await Task.sleep(for: Self.batchBaseReadPause)
            }
            let call = try OneInchNonces.cancelCall(orders: entries.map { (traits: $0.order.makerTraits, hash: $0.hash) } + fromTwins)
            let state = try await services.oneInchChain.readOneInchCancellation(chain: chain, owner: owner.address, call: call,
                                                                               localNextNonce: nonceQueue?.nextNonce).applying(nonceQueue)
            let plan = try DualLimitPlanner.planOneInchCancellation(walletID: walletID, account: owner, chain: chain, orders: entries,
                                                                    twinOrders: fromTwins, state: state, unproven: base == nil)
            await services.pendingOneInch.storeCancel(id: plan.id, base: base, hashes: entries.map(\.hash) + fromTwins.map(\.hash))
            return plan
        } catch {
            throw EVMEngineMessages.userFacing(error, .cancellation, chain: chain)
        }
    }

    /// O mesmo, pelo protocolo do motor ("Renovar todas" em lote, 14/12/2026).
    public func planOneInchCancellation(_ orders: [OpenOrder], walletID: UUID, account: DerivedAccount,
                                        nonceQueue: PendingNonceQueue?) async throws -> SigningPlan {
        try await planOneInchCancel(orders, walletID: walletID, account: account, nonceQueue: nonceQueue)
    }

    /// M5 (17/12/2026): as leituras da base da prova no lote, e a pausa entre elas.
    static let batchBaseReads = 3
    static let batchBaseReadPause: Duration = .seconds(2)

    static let oneInchAlreadyEnded = kitText("A ordem da 1inch já executou ou já foi encerrada na rede: não há o que cancelar. Nada foi montado. A lista se atualiza na próxima leitura.")

    /// Na Ethereum o cancelamento vai direto aos construtores (`mevProtected`, a mesma rota da troca): na fila publica, quem
    /// o ve executa a ordem antes (revisao de 07/12/2026). A prova continua de qualquer jeito. Nas L2 de sequenciador unico
    /// nao ha fila publica para ler; nas demais, a publica.
    static func cancellationRoute(_ chain: Chain) -> EVMBroadcastRoute {
        chain.evmChainID == 1 ? .mevProtected : .publicMempool
    }

    /// O cancelamento da 1inch montado aqui, assinado e ainda nao transmitido: a mesma transacao (o id da assinada que bate com
    /// a do plano) e a mesma base que o envio devolveria em `TradeSubmission.oneInchCancels`. Sem o plano guardado, a
    /// assinatura de outra transacao ou outra rede: vazio (nada a gravar, e a prova nao sai sem a referencia).
    public func oneInchCancelReferences(plan: SigningPlan, signed: [SignedTransaction]) async -> [OneInchCancelReference] {
        let transactions = plan.transactions.compactMap { $0 as? EVMTransaction }
        guard plan.chain.id == chain.id, transactions.count == 1, plan.transactions.count == 1, transactions[0].to == OneInchProtocol.router,
              let ordered = try? EVMEngineSupport.pairs(signed, transactions), ordered.count == 1,
              let stored = await services.pendingOneInch.cancel(plan.id) else { return [] }
        let tx = ordered[0].1.id
        return stored.hashes.map { OneInchCancelReference(orderHash: $0, transaction: tx, base: stored.base) }
    }

    /// Build 27 (17/12/2026): o cancelamento da 1inch montado aqui tem a base guardada. Sem o plano guardado: false (a
    /// referencia tambem nao sairia).
    public func oneInchCancelBaseKnown(plan: SigningPlan) async -> Bool {
        guard plan.chain.id == chain.id, let stored = await services.pendingOneInch.cancel(plan.id) else { return false }
        return stored.base != nil
    }

    /// Bug hunt L8 (17/12/2026): a base guardada com este cancelamento, lida antes do envio (o envio a consome).
    public func oneInchCancelBase(plan: SigningPlan) async -> OneInchCancelBase? {
        guard plan.chain.id == chain.id else { return nil }
        return await services.pendingOneInch.cancel(plan.id)?.base
    }

    /// Transmite o cancelamento e devolve a transacao com a base de cada ordem dele (`oneInchCancels`), que o app grava no
    /// registro e guarda na memoria (`OneInchCancelMemory`) para a prova.
    func submitOneInchCancellation(_ signed: [SignedTransaction], plan: SigningPlan) async throws -> TradeSubmission {
        let transactions = plan.transactions.compactMap { $0 as? EVMTransaction }
        guard transactions.count == 1, plan.transactions.count == 1, transactions[0].to == OneInchProtocol.router else {
            throw EVMEngineFailure.batchMismatch
        }
        let ordered = try EVMEngineSupport.pairs(signed, transactions)
        let stored = await services.pendingOneInch.cancel(plan.id)
        // A lista da 1inch guardada sai, tenha a transmissao saido ou nao: a proxima leitura pergunta de novo.
        do {
            let ids = try await EVMEngineSupport.broadcast(ordered, chain: chain, route: Self.cancellationRoute(chain), reader: services.reader)
            await services.oneInchOrders.invalidate(owner: transactions[0].account.address, chain: chain)
            let references = (stored?.hashes ?? []).compactMap { hash -> OneInchCancelReference? in
                guard let tx = ids.last else { return nil }
                return OneInchCancelReference(orderHash: hash, transaction: tx, base: stored?.base)
            }
            for reference in references { services.cancelMemory.remember(reference) }
            return TradeSubmission(ids: ids, oneInchCancels: references)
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
