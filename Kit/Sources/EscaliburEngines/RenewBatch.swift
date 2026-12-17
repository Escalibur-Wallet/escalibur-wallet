import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

// "Renovar todas" na carteira quente, em lote (pedido do dono, 14/12/2026).
//
// O dono escolhe os livros V (so CoW, so 1inch, ou os dois). Para cada linha da lista (so CoW, so 1inch, ou o par "nas
// duas") e cada livro b em V: a ordem da linha em b e cancelada e criada de novo em b; sem ordem em b, so criada. Os livros
// fora de V nao mudam. A nova vende `remainingSell` pelo `minimumBuy`. Com uma ordem que FICA (o livro fora de V), a nova e
// a gemea dela, com o prazo exato dela (`twinOf`); sem nenhuma que fica, 30 dias (com V = os dois, um par novo "nas duas").
//
// A ordem das coisas, por rede (o app segue esta ordem; o motor recusa o que vier fora dela):
// 1. `RenewBatchPlanner.plan`: puro, sem rede. Os cancelamentos, as ordens novas, as linhas que ficam de fora (com o motivo)
//    e os registros da troca (`LimitRenewal`, um por ordem antiga cancelada).
// 2. O app grava TODOS os registros da troca numa gravacao so, antes de qualquer cancelamento.
// 3. Os cancelamentos: os da 1inch primeiro (as transacoes, `cancelOrders`, ate 62 por transacao, nonces consecutivos); antes
//    de transmitir, a transacao e a base de cada ordem vao ao registro (`LimitReplacements.updatingOneInchCancel`, com
//    `TradeEngine.planOneInchCancel` / `oneInchCancelReferences`). Depois os da CoW, fora da cadeia, numa assinatura so
//    (`OrderCancellations`, ate 128 UIDs); aceita a assinatura, a hora vai ao registro
//    (`LimitReplacements.updatingCoWOffchainCancel`). A linha que tem as duas (o par) so manda a da CoW depois do recibo
//    confirmado da transacao da 1inch dela (correcao A de 14/12/2026, `RenewBatchDriver`).
// 4. A espera das provas (`CancellationWait`), ordem por ordem.
// 5. `RenewBatchComposer.planCreates`: as ordens novas, cada uma so com a prova da antiga que ela substitui.
// 6. `RenewBatchComposer.requireFees`: a soma do gas de todas as transacoes do lote cabe no saldo nativo.
// 7. O app grava as tentativas (`LimitReplacements.notingAttempt`) antes de cada envio, e envia com `RenewBatchSender`.

/// Por que uma linha ficou fora do lote. A tela diz, linha por linha; nada fica de fora calado.
public enum RenewSkipReason: String, Sendable, Equatable, Codable, CaseIterable {
    /// A Escalibur Cold: o lote e so da quente (a fria segue o fluxo de hoje).
    case coldWallet
    /// Fora da EVM (XRP Ledger, Stellar): o lote e so da CoW e da 1inch.
    case notEVM
    /// A linha que hoje ja nao se renova (`OpenOrdersView.renewableOrder`, `Ordens.renovavel`): a gemea sem o par aberto,
    /// sem fonte, sem cancelamento na rede.
    case notRenewable
    /// A carteira sem conta nesta rede.
    case noAccount
    /// O token vendido ou comprado que a carteira nao resolve.
    case unlistedAsset
    /// Nada mais a vender, ou o minimo zero.
    case nothingLeft
    /// Vender a moeda nativa: o embrulho e por ordem, fora do lote.
    case sellsNative
    /// O livro escolhido nao aceita este par (`LimitOrderVenue.options`).
    case bookNotOffered
    /// A CoW nao respondeu se negocia o par: a antiga nao e cancelada.
    case pairSupportUnanswered
    /// A CoW recusa o par.
    case pairRefused
    /// A gemea nao sai: a ordem que fica ja executou em parte, tem menos de 1 hora de prazo, ou o prazo nao e um segundo
    /// inteiro (`LimitTwinOffer.missingVenue`).
    case twinNotPossible
    /// Outra linha do lote ja cria a mesma ordem da CoW (o mesmo UID): a segunda ficaria igual a primeira.
    case duplicateOrder
    /// Pentest de 15/12/2026, A2: a linha de uma ordem so que e metade de um par nas duas (tem irma, ou o par aberto): a outra
    /// metade nao veio junto, e cancelar so esta deixaria a irma sozinha sem que o registro soubesse dela.
    case pairHalfAlone
    /// Pentest de 15/12/2026, A2: uma ordem da linha ja esta numa troca em curso (o registro gravado de uma renovacao ou edicao
    /// anterior): a renovacao dela ja esta em andamento, e um registro novo apagaria o de la.
    case renewalInProgress
    /// Pentest de 15/12/2026, A3: a linha ja esta nos dois livros, e o dono escolheu um livro so. Renovar so um lado faria a
    /// gemea nova com o mesmo prazo da que fica (o mesmo UID da CoW que acabou de ser cancelada). So com "Nas duas".
    case pairNeedsBoth
}

public struct RenewSkip: Sendable, Equatable {
    public let rowID: String
    public let reason: RenewSkipReason
}

/// Uma ordem nova do lote. `replacesCoW` / `replacesOneInch`: as antigas canceladas que ela substitui (a prova de cada uma e
/// exigida antes de montar). `twinOf`: a que fica, de quem ela e a gemea (prazo exato dela). Sem gemea, `validFor`.
public struct RenewCreate: Sendable, Equatable, Identifiable {
    public let rowID: String
    public let chain: Chain
    public let account: DerivedAccount
    public let sell: Asset
    public let buy: Asset
    public let amountIn: BigUInt
    public let minimumOut: BigUInt
    public let venue: LimitOrderVenue
    public let validFor: TimeInterval?
    public let twinOf: LimitTwinTarget?
    public let replacesCoW: String?
    public let replacesOneInch: String?
    public let replacesOneInchSlot: UInt64?
    /// O que a tela mostrava vendido da antiga da CoW (`LimitRenewal.Replacement.shownSold`).
    public let shownSold: BigUInt
    /// Pentest de 15/12/2026, I3: a hora de onde `validFor` conta (uma por rodada, gravada no registro, `deadlineBase`).
    public var validFrom: Date? = nil

    public var id: String { rowID }

    public static func == (lhs: RenewCreate, rhs: RenewCreate) -> Bool {
        lhs.rowID == rhs.rowID && lhs.chain.id == rhs.chain.id && lhs.account.address == rhs.account.address && lhs.sell.id == rhs.sell.id
            && lhs.buy.id == rhs.buy.id && lhs.amountIn == rhs.amountIn && lhs.minimumOut == rhs.minimumOut && lhs.venue == rhs.venue
            && lhs.validFor == rhs.validFor && lhs.twinOf == rhs.twinOf && lhs.replacesCoW == rhs.replacesCoW
            && lhs.replacesOneInch == rhs.replacesOneInch && lhs.replacesOneInchSlot == rhs.replacesOneInchSlot && lhs.shownSold == rhs.shownSold
            && lhs.validFrom == rhs.validFrom
    }

    /// O pedido ao motor. Invariante: a ordem que substitui uma antiga so sai com a referencia do cancelamento DESSA antiga
    /// (o UID igual, o hash igual); sem ela, nil, e nada e montado. O motor confere a prova de novo (`planLimitOrder`).
    public func request(walletID: UUID, batch: LimitOrderRequest.LimitOrderBatch?, nonceQueue: PendingNonceQueue?,
                        cowCancel: CoWCancelReference?, oneInchCancel: OneInchCancelReference?,
                        oneInchRecords: [OneInchOrderRecord], backgroundWatch: Bool) -> LimitOrderRequest? {
        if let old = replacesCoW {
            guard let cowCancel, cowCancel.uidText == old.lowercased() else { return nil }
        } else if cowCancel != nil { return nil }
        if let old = replacesOneInch {
            guard let oneInchCancel, oneInchCancel.hashText == old.lowercased(), replacesOneInchSlot != nil else { return nil }
        } else if oneInchCancel != nil { return nil }
        var request = LimitOrderRequest(
            walletID: walletID, chain: chain, account: account, sell: sell, buy: buy, amountIn: amountIn, minimumOut: minimumOut,
            validFor: validFor, nonceQueue: nonceQueue, replacing: replacesCoW, batch: batch, signsOnColdDevice: false, venue: venue,
            replacingOneInchSlot: replacesOneInchSlot, backgroundWatch: backgroundWatch, replacingOneInchCancel: oneInchCancel,
            oneInchRecords: oneInchRecords, replacingCoWCancel: cowCancel, replacingShownSold: shownSold
        )
        request.twinOf = twinOf
        if twinOf == nil { request.validFrom = validFrom }
        return request
    }
}

/// O lote de uma rede.
public struct RenewBatchNetworkPlan: Sendable {
    public let chain: Chain
    public let account: DerivedAccount
    /// As antigas da CoW a cancelar fora da cadeia, em blocos de ate 128 (`CoWPlanner.planOffchainCancellation`). Primeiro os
    /// blocos das linhas so da CoW, depois os das linhas que cancelam tambem a da 1inch (o par): nunca no mesmo bloco
    /// (correcao A de 14/12/2026; o bloco do par so sai com a 1inch de cada linha dele confirmada).
    public let cowCancels: [[OpenOrder]]
    /// As antigas da 1inch a cancelar na rede, em blocos de ate 62 (`OneInchNonces.maxPerCancellation`): uma transacao por
    /// bloco, nonces consecutivos, antes de qualquer outra transacao do lote.
    public let oneInchCancels: [[OpenOrder]]
    public let creates: [RenewCreate]
    /// Os registros da troca, um por linha com antiga cancelada (chave `edicao:` + o id da antiga: a da CoW, se ela sai;
    /// senao a da 1inch). O app grava todos ANTES de qualquer cancelamento.
    public let records: [LimitRenewal]
}

public struct RenewBatchPlan: Sendable {
    public let networks: [RenewBatchNetworkPlan]
    public let skipped: [RenewSkip]
}

public enum RenewBatchPlanner {
    /// Os 30 dias da ordem sem gemea (o mesmo "Renovar" de sempre).
    public static let validFor: TimeInterval = 30 * 86_400
    /// A ordem igual (mesma rede, venda, compra, valor e minimo) mais de uma vez no lote: cada repeticao vence 2 minutos antes
    /// (prazo diferente, UID diferente). O lote ainda confere os UIDs depois de montar (`RenewBatchComposer`).
    public static let duplicateSpacing: TimeInterval = 120
    public static let cowCancelsPerSignature = 128

    /// A regra de hoje para renovar (`OpenOrdersView.renewableOrder` no iOS, `Ordens.renovavel` no Android).
    public static func renewable(_ order: OpenOrder) -> Bool {
        order.chain.family == .evm && (order.twin == nil || order.twin == .bothOpen) && order.sources > 0
            && order.cancellations.contains(.onchain) && order.venue != .both
    }

    /// A faixa do invalidador de uma ordem da 1inch: da ordem inteira, ou dos traits refeitos do registro das gemeas.
    static func oneInchSlot(_ order: OpenOrder) -> UInt64? {
        guard let traits = order.oneInchOrder?.makerTraits ?? order.oneInchTwinTraits else { return nil }
        let slot = OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: traits))
        return OneInchNonces.slotRange.contains(slot) ? slot : nil
    }

    /// O lote, sem rede. `books`: V. `accounts`: a conta da carteira por rede (`Chain.id`). `pairSupport`: o que a CoW disse
    /// do par de cada linha (`OpenOrderRow.id`); sem a linha, sem resposta. `cold`: a Escalibur Cold (tudo fica de fora).
    /// `renewing`: os ids das ordens abertas (em minusculas) com "Refazer quando vencer" ligado (o `isRenewing` de cada app).
    /// A linha com uma delas leva o refazer para a ordem nova, como o "Renovar" de uma ordem so (pedido do dono, 14/12/2026:
    /// antes o lote o perdia). So no registro da troca: a linha sem antiga cancelada (a gemea da que fica) nao muda.
    /// `pending`: os registros da troca gravados agora (`limitRenewals`) desta carteira E das outras carteiras com a mesma conta
    /// nesta rede (a mesma semente importada duas vezes; o app escolhe, `LimitReplacements.pendingSameAccount`). Todos contam:
    /// a linha com uma ordem que ja e a antiga (ou a irma da 1inch) de um deles fica de fora (pentest de 15/12/2026, A2; F6: a
    /// gravacao do lote recusa a troca em curso de QUALQUER carteira, `busyIDs`, e o lote inteiro parava toda vez).
    public static func plan(rows: [OpenOrderRow], books: LimitOrderVenue, walletID: UUID, cold: Bool,
                            accounts: [String: DerivedAccount], pairSupport: [String: LimitOrderPairSupport],
                            renewing: Set<String> = [], pending: [LimitRenewal] = [], now: Date = .now,
                            assets: ((String, Chain) -> Asset?)? = nil) -> RenewBatchPlan {
        var skipped: [RenewSkip] = []
        // Pentest de 15/12/2026, I3: a hora de onde contam os prazos de todas as ordens novas desta rodada, no segundo cheio.
        let base = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        // As ordens que ja estao numa troca em curso desta carteira, ou de outra com a mesma conta (a antiga, a irma da 1inch, e
        // a chave do registro). F6: os ids de ordem sao da conta (o UID da CoW leva o dono; o hash da 1inch, o maker): o registro
        // de outra conta nunca segura uma linha desta.
        var inProgress = Set<String>()
        for record in pending {
            guard let replacement = record.replacement else { continue }
            inProgress.insert(replacement.oldOrderID.lowercased())
            if let hash = replacement.oneInchHash { inProgress.insert(hash.lowercased()) }
        }
        // `pairCoW`: as antigas da CoW das linhas que cancelam TAMBEM a da 1inch (correcao A de 14/12/2026). Vao em mensagens
        // `OrderCancellations` separadas das linhas so da CoW: a deste par so sai com o cancelamento da 1inch da linha
        // confirmado, e uma linha so da CoW nunca fica presa esperando a 1inch de outra.
        struct Network { var account: DerivedAccount; var cow: [OpenOrder] = []; var pairCoW: [OpenOrder] = []
                         var oneInch: [OpenOrder] = []; var creates: [RenewCreate] = []; var records: [LimitRenewal] = [] }
        var networks: [String: Network] = [:]
        var chainOrder: [Chain] = []
        var seenCoW: [String: Int] = [:]
        var seenRows = Set<String>()
        let wantsCoW = books != .oneInch, wantsOneInch = books != .cow
        for row in rows {
            let lead = row.lead
            func skip(_ reason: RenewSkipReason) { skipped.append(RenewSkip(rowID: row.id, reason: reason)) }
            // A mesma linha duas vezes: a segunda e a mesma ordem.
            guard seenRows.insert(row.id.lowercased()).inserted else { skip(.duplicateOrder); continue }
            guard !cold else { skip(.coldWallet); continue }
            guard lead.chain.family == .evm else { skip(.notEVM); continue }
            guard row.orders.allSatisfy(renewable) else { skip(.notRenewable); continue }
            // Pentest de 15/12/2026, A2: a renovacao em curso (o registro de la nunca e sobrescrito) e a metade de um par vista
            // sozinha (cancelar so ela deixaria a irma sem registro; o registro guarda a irma so pela linha do par).
            guard !row.orders.contains(where: { inProgress.contains($0.id.lowercased()) }) else { skip(.renewalInProgress); continue }
            if row.orders.count == 1, let only = row.orders.first, only.siblingID != nil || only.twin == .bothOpen {
                skip(.pairHalfAlone); continue
            }
            guard let account = accounts[lead.chain.id], account.chainID == lead.chain.id else { skip(.noAccount); continue }
            // FIX 9a (17/12/2026): o token fora da lista entra pelo mesmo caminho da lista de ordens abertas (`assets`, o
            // `TradedAssets.resolve` do app); o comprado fora da lista leva a leitura do contrato antes (`RenewContractScans`).
            guard let sell = lead.sell ?? assets?(lead.sellAssetID, lead.chain), let buy = lead.buy ?? assets?(lead.buyAssetID, lead.chain),
                  sell.chainID == lead.chain.id, buy.chainID == lead.chain.id else { skip(.unlistedAsset); continue }
            guard !lead.remainingSell.isZero, !lead.minimumBuy.isZero else { skip(.nothingLeft); continue }
            guard sell.kind != .native else { skip(.sellsNative); continue }
            let cowOld = row.orders.first { $0.venue == .cow }
            let oneOld = row.orders.first { $0.venue == .oneInch }
            // Pentest de 15/12/2026, A3: a linha ja nos dois livros so se renova com os dois (antes de qualquer cancelamento).
            guard cowOld == nil || oneOld == nil || books == .both else { skip(.pairNeedsBoth); continue }
            let cancelCoW = wantsCoW ? cowOld : nil
            let cancelOne = wantsOneInch ? oneOld : nil
            let stay = (wantsCoW ? nil : cowOld) ?? (wantsOneInch ? nil : oneOld)
            let venue: LimitOrderVenue = stay.map { $0.venue == .cow ? .oneInch : .cow } ?? books
            let support = pairSupport[row.id]
            if venue != .oneInch {
                guard let support else { skip(.pairSupportUnanswered); continue }
                // A CoW executa (o de sempre, ou "so a CoW" do comprado com taxa, 15/12/2026); o livro em si passa por
                // `options` logo abaixo.
                guard support.cowTrades else { skip(.pairRefused); continue }
            }
            guard LimitOrderVenue.options(chain: lead.chain, sell: sell, buy: buy, cold: false, support: support ?? .open).contains(venue)
            else { skip(.bookNotOffered); continue }
            let oneSlot = cancelOne.flatMap(oneInchSlot)
            guard cancelOne == nil || oneSlot != nil else { skip(.notRenewable); continue }
            var validFor: TimeInterval? = Self.validFor
            var twinOf: LimitTwinTarget?
            if let stay {
                // A gemea da que fica: as mesmas regras do botao "Criar tambem na ..." (`LimitTwinOffer.missingVenue`), com a
                // ordem vista sozinha (a irma dela e a que sai).
                var alone = stay
                alone.siblingID = nil
                alone.twin = nil
                guard LimitTwinOffer.missingVenue(of: alone, canSign: true, cold: false, cowSupport: support, now: now) == venue,
                      let expires = stay.expiresAt else { skip(.twinNotPossible); continue }
                validFor = nil
                twinOf = stay.venue == .cow ? .cow(uid: stay.id) : .oneInch(hash: stay.id)
                // A gemea na CoW com o prazo exato: duas iguais dariam o mesmo UID. A segunda fica de fora.
                if venue == .cow {
                    let key = "\(lead.chain.id)|\(sell.id)|\(buy.id)|\(lead.remainingSell)|\(lead.minimumBuy)|\(Int64(expires.timeIntervalSince1970))"
                    guard seenCoW[key] == nil else { skip(.duplicateOrder); continue }
                    seenCoW[key] = 1
                }
            } else if venue != .oneInch {
                // A ordem igual repetida: prazos diferentes, UIDs diferentes.
                let key = "\(lead.chain.id)|\(sell.id)|\(buy.id)|\(lead.remainingSell)|\(lead.minimumBuy)|30d"
                let index = seenCoW[key, default: 0]
                seenCoW[key] = index + 1
                validFor = Self.validFor - TimeInterval(index) * duplicateSpacing
            }
            let shownSold = cancelCoW.map { ($0.totalSell ?? $0.remainingSell).subtractingReportingUnderflow($0.remainingSell) ?? 0 } ?? 0
            let create = RenewCreate(
                rowID: row.id, chain: lead.chain, account: account, sell: sell, buy: buy, amountIn: lead.remainingSell,
                minimumOut: lead.minimumBuy, venue: venue, validFor: validFor, twinOf: twinOf, replacesCoW: cancelCoW?.id.lowercased(),
                replacesOneInch: cancelOne?.id.lowercased(), replacesOneInchSlot: oneSlot, shownSold: shownSold,
                validFrom: twinOf == nil ? base : nil
            )
            if networks[lead.chain.id] == nil {
                networks[lead.chain.id] = Network(account: account)
                chainOrder.append(lead.chain)
            }
            if let cancelCoW {
                if cancelOne != nil { networks[lead.chain.id]?.pairCoW.append(cancelCoW) } else { networks[lead.chain.id]?.cow.append(cancelCoW) }
            }
            if let cancelOne { networks[lead.chain.id]?.oneInch.append(cancelOne) }
            networks[lead.chain.id]?.creates.append(create)
            // O registro da troca: a antiga da CoW (com a irma da 1inch so se ela tambem sai), ou so a da 1inch. A irma que
            // FICA nunca entra (a prova esperaria o fechamento de uma ordem que continua aberta).
            if let old = cancelCoW ?? cancelOne {
                var keyed = old
                if old.venue == .cow { keyed.siblingID = cancelOne?.id }
                var record = LimitReplacements.record(
                    walletID: walletID, chainID: lead.chain.id, sellAssetID: sell.id, buyAssetID: buy.id, amountIn: lead.remainingSell,
                    minimumOut: lead.minimumBuy, validFor: validFor, venue: venue, old: keyed, cancelTransaction: nil, oneInchSlot: oneSlot,
                    renewLimit: row.orders.contains { renewing.contains($0.id.lowercased()) }, now: now
                )
                // A retomada refaz a ordem nova so do registro (`RenewBatchDriver.create(from:)`): a gemea leva o id da que fica
                // (o prazo exato e o dela), e a antiga da CoW sai fora da cadeia (a hora do aceite vem depois).
                record.replacement?.twinOf = stay?.id
                if cancelCoW != nil { record.replacement?.cowOffchainBatch = true }
                // Pentest de 15/12/2026, A8: o registro e do lote, e so sai pelos ids tentados (nunca pela ordem aberta parecida).
                record.replacement?.batch = true
                // I3: a mesma hora de onde o prazo conta, para a retomada dar o mesmo prazo.
                if twinOf == nil { record.replacement?.deadlineBase = base }
                networks[lead.chain.id]?.records.append(record)
            }
        }
        let plans = chainOrder.compactMap { chain -> RenewBatchNetworkPlan? in
            guard let network = networks[chain.id] else { return nil }
            return RenewBatchNetworkPlan(chain: chain, account: network.account,
                                         cowCancels: chunks(network.cow, of: cowCancelsPerSignature)
                                            + chunks(network.pairCoW, of: cowCancelsPerSignature),
                                         oneInchCancels: chunks(network.oneInch, of: OneInchNonces.maxPerCancellation),
                                         creates: network.creates, records: network.records)
        }
        return RenewBatchPlan(networks: plans, skipped: skipped)
    }

    static func chunks<T>(_ items: [T], of size: Int) -> [[T]] {
        stride(from: 0, to: items.count, by: size).map { Array(items[$0..<min($0 + size, items.count)]) }
    }
}

extension LimitReplacements {
    /// O cancelamento fora da cadeia da antiga da CoW aceito pela CoW: a hora vai ao registro da troca (so o desta antiga, e
    /// so sem transacao na rede). A hora tem de ser a do aceite ou DEPOIS dele (nunca antes): a folga da prova conta dela.
    /// Correcao E de 14/12/2026: quem chama so passa uma hora com a hora da REDE junto (a maior entre ela e o relogio do
    /// aparelho, `RenewOffchainMarker`, `EVMTradeEngine.offchainAcceptedAt`); o relogio sozinho nunca vira hora do aceite.
    /// Uma hora ja gravada nunca e trocada por uma anterior.
    public static func updatingCoWOffchainCancel(oldOrderID: String, acceptedAt: Date, in list: [LimitRenewal]) -> [LimitRenewal] {
        list.map { record in
            guard record.orderID == LimitRenewal.replacementPrefix + oldOrderID, var replacement = record.replacement,
                  replacement.oldVenue != .oneInch, replacement.cowCancelTx == nil, replacement.cowCancelBase == nil else { return record }
            replacement.cowCancelOffchainAt = max(replacement.cowCancelOffchainAt ?? acceptedAt, acceptedAt)
            var updated = record
            updated.replacement = replacement
            return updated
        }
    }

    /// Correcao D (14/12/2026): a hora do envio do `OrderCancellations` destes UIDs vai ao registro de cada um
    /// (`cowCancelSentAt`) na gravacao que PRECEDE o envio. So para frente (o reenvio adia a folga, nunca a adianta). So os
    /// registros marcados do fora da cadeia, sem a hora do aceite e sem transacao na rede (`RenewOffchainMarker.isMarker`).
    /// `wallet` (pentest de 15/12/2026, A13): so os registros desta carteira (nil, os de todas, como antes).
    public static func notingCoWCancelSent(uids: [String], at: Date, in list: [LimitRenewal], wallet: UUID? = nil) -> [LimitRenewal] {
        let wanted = Set(uids.map { $0.lowercased() })
        return list.map { record in
            guard wallet == nil || record.walletID == wallet,
                  var replacement = record.replacement, wanted.contains(replacement.oldOrderID.lowercased()),
                  RenewOffchainMarker.isMarker(replacement) else { return record }
            replacement.cowCancelSentAt = max(replacement.cowCancelSentAt ?? at, at)
            var updated = record
            updated.replacement = replacement
            return updated
        }
    }

    /// Correcao D: a primeira leitura da API com a antiga aberta num registro marcado cuja mensagem nunca saiu (sem
    /// `cowCancelSentAt`): a folga dele conta desta hora. Uma hora ja gravada fica (a folga nunca recomeca).
    public static func notingCoWOpenSeen(oldOrderID: String, at: Date, in list: [LimitRenewal]) -> [LimitRenewal] {
        list.map { record in
            guard record.orderID == LimitRenewal.replacementPrefix + oldOrderID, var replacement = record.replacement,
                  RenewOffchainMarker.isMarker(replacement), replacement.cowOpenSeenAt == nil else { return record }
            replacement.cowOpenSeenAt = at
            var updated = record
            updated.replacement = replacement
            return updated
        }
    }

    /// Correcao C (14/12/2026): a linha nas duas cuja antiga da 1inch JA foi cancelada (recibo confirmado) e cuja antiga da
    /// CoW continua ABERTA (a CoW recusou o cancelamento com a API mostrando a ordem aberta, ou a API ainda a mostra aberta
    /// passada a folga, em duas leituras). O registro do par vira exatamente o que o planejador grava para "o par, V = so a
    /// 1inch" (`RenewBatchPlanner.plan`): a troca so da antiga da 1inch (o hash, a faixa, a transacao e a base do cancelamento
    /// dela ficam), e a ordem nova e a gemea da CoW que fica (`twinOf` = o UID dela, o prazo exato dela), na 1inch, sem nenhuma
    /// marca do cancelamento da CoW. A chave muda junto (`edicao:` + o hash da 1inch): a antiga desta troca passa a ser a da
    /// 1inch, e `RenewBatchDriver.create(from:)` monta a gemea que substitui so a da 1inch.
    ///
    /// nil (nada muda): o registro nao esta na lista; nao e de um par; a CoW ja tem hora do aceite, transacao ou base (ela foi
    /// cancelada: nunca vira gemea); falta a faixa ou a transacao da 1inch; ja houve tentativa ou ordem nova anotada; ou ja
    /// existe outro registro com a chave nova.
    public static func convertingToOneInchTwin(cowOrderID: String, in list: [LimitRenewal]) -> [LimitRenewal]? {
        guard let index = list.firstIndex(where: { $0.orderID == LimitRenewal.replacementPrefix + cowOrderID }),
              let pair = list[index].replacement, pair.oldVenue == .cow, let hash = pair.oneInchHash, let slot = pair.oneInchSlot,
              pair.oneInchCancelTx != nil, pair.cowCancelOffchainAt == nil, pair.cowCancelTx == nil, pair.cowCancelBase == nil,
              pair.attemptedOrderIDs?.isEmpty ?? true, pair.newOrderIDs?.isEmpty ?? true else { return nil }
        let key = LimitRenewal.replacementPrefix + hash
        guard !list.contains(where: { $0.orderID == key }) else { return nil }
        let old = list[index]
        var record = LimitRenewal(orderID: key, walletID: old.walletID, chainID: old.chainID, sellAssetID: old.sellAssetID,
                                  buyAssetID: old.buyAssetID, amountIn: old.amountIn, minimumOut: old.minimumOut,
                                  validFor: CoWProtocol.untilCancelledValidity, expiresAt: old.expiresAt, venue: .oneInch)
        // A hora do registro e a do par (as 24 h contam do cancelamento que saiu, nunca de agora).
        var replacement = LimitRenewal.Replacement(oldOrderID: hash, oldVenue: .oneInch, oneInchSlot: slot,
                                                   oneInchCancelTx: pair.oneInchCancelTx, oneInchCancelBase: pair.oneInchCancelBase,
                                                   shownSold: 0, savedAt: pair.savedAt)
        replacement.renewLimit = pair.renewLimit
        replacement.twinOf = pair.oldOrderID
        replacement.foreignOrderIDs = pair.foreignOrderIDs
        replacement.batch = pair.batch
        record.replacement = replacement
        var next = list
        next[index] = record
        return next
    }
}

// MARK: Montagem das ordens novas

/// Uma ordem nova montada: o plano, e os ids que ela vai ter (o UID da CoW, o hash e a faixa da 1inch), tirados do plano.
public struct RenewPlannedCreate: Sendable {
    public let create: RenewCreate
    public let plan: SigningPlan
    public let cowUID: String?
    public let oneInchHash: String?
    public let oneInchSlot: UInt64?
}

public struct RenewRefusedCreate: Sendable, Equatable {
    public let create: RenewCreate
    public let reason: String
}

public struct RenewCreatePlans: Sendable {
    public let planned: [RenewPlannedCreate]
    public let refused: [RenewRefusedCreate]
    /// Auditoria de 17/12/2026, M5: as que nao couberam no tempo da montagem (`RenewBatchComposer.assemblyBudget`): ficam para a
    /// confirmacao seguinte, sem recusa (o condutor as devolve em `RenewCreatePrep.remaining` / `remainingExtras`).
    public var deferred: [RenewCreate] = []
    /// Auditoria 2 de 17/12/2026, item 2: linhas da 1inch ficaram em `deferred` porque a 1inch respondeu 429 (a chave esgotada
    /// por outros usuarios): a tela diz `RenewWaitReason.oneInchRateLimited`.
    public var rateLimited = false
    public init(planned: [RenewPlannedCreate], refused: [RenewRefusedCreate], deferred: [RenewCreate] = []) {
        self.planned = planned
        self.refused = refused
        self.deferred = deferred
    }
}

public enum RenewBatchComposer {
    /// Quantas montagens ao mesmo tempo (o limite dos RPCs publicos, como `EVMTradeEngine.slotReadWidth`).
    public static let width = 4
    /// Auditoria de 17/12/2026, M5: o plano junto vence 60 s depois da parte mais velha (as primeiras de cada token, montadas
    /// antes). Passados estes segundos de montagem, as ordens que ainda nao comecaram a ser montadas ficam para a confirmacao
    /// seguinte (a tela a abre sozinha), e a volta e montada de novo sem elas (as somas das autorizacoes mudam).
    public static let assemblyBudget: TimeInterval = 25
    /// Auditoria 3 de 17/12/2026, INFO iii: as ja montadas que entram de novo numa volta refeita (`keep`) tambem tem prazo:
    /// `assemblyBudget` mais isto. Passado, ficam para a confirmacao seguinte (`deferred`, que o condutor poe em `remaining`):
    /// um bloco grande nao chega perto dos 60 s de vida do plano no toque.
    public static let replanGrace: TimeInterval = 15
    /// O prazo da montagem em curso (o condutor o poe; nil: sem prazo).
    @TaskLocal static var assemblyDeadline: Date?
    /// The clock the assembly deadline is read with (the driver sets `RenewBatchDependencies.now`), and the pause of the one
    /// 1inch list retry (`RenewBatchDependencies.sleep`). Default: the wall clock. Tests drive both with a fake clock, so a
    /// slow machine never changes what is deferred.
    @TaskLocal static var assemblyClock: @Sendable () -> Date = { Date() }
    @TaskLocal static var assemblySleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// Quantas voltas, no maximo: cada recusa muda as somas das outras (a autorizacao exata), e a volta seguinte monta de novo
    /// sem a recusada.
    /// Revisao do lote (14/12/2026): eram 3, e com 50 ordens tres recusas individuais (as primeiras de um token, montadas uma a
    /// uma) derrubavam a rede inteira. As somas continuam refeitas depois de cada retirada.
    public static let maxRounds = 6

    static let missingProof = kitText("Sem a prova do cancelamento da ordem antiga. A nova não foi montada.")
    static let duplicateUID = kitText("Esta ordem ficaria igual a outra do lote. Ela não foi montada.")
    static let outOfOrder = kitText("O lote mudou durante a montagem. Tente de novo.")
    static let tooManyRounds = kitText("Esta ordem não foi montada: outras do lote foram recusadas e as somas mudaram vezes demais. Tente de novo.")
    public static let feesExceedBalance = kitText("O saldo não cobre as taxas de rede de todas as transações do lote.")

    /// Monta as ordens novas de uma rede. Invariantes, cada uma conferida aqui:
    /// - a ordem que substitui uma antiga so e montada com a referencia do cancelamento dela (`RenewCreate.request`); o motor
    ///   le a prova de novo antes de montar;
    /// - as somas por spender (VaultRelayer, contrato da 1inch) contam as outras ordens novas do lote no mesmo token, e nunca
    ///   as antigas (a CoW ja nao lista a cancelada; o motor recusa se listar, `replacedAlso`; a faixa fechada da 1inch ja nao
    ///   conta);
    /// - so a primeira de cada token em cada spender autoriza; as primeiras sao montadas uma depois da outra, com os nonces
    ///   seguindo (`plannedAhead`), e as outras ao mesmo tempo, sem transacao nenhuma (conferido: uma com transacao derruba a
    ///   volta);
    /// - os UIDs da CoW sao todos diferentes entre si e das antigas; as faixas da 1inch, entre si e das que o app conhece;
    /// - uma recusa tira a ordem e monta de novo as outras (as somas mudaram), ate `maxRounds` voltas.
    public static func planCreates(_ network: RenewBatchNetworkPlan, engine: any TradeEngine, walletID: UUID,
                                   cowCancels: [String: CoWCancelReference], oneInchCancels: [String: OneInchCancelReference],
                                   nonceQueue: PendingNonceQueue?, oneInchRecords: [OneInchOrderRecord], backgroundWatch: Bool = true,
                                   knownSlots: Set<UInt64> = []) async -> RenewCreatePlans {
        // O lote pode esperar a vez na 1inch (`OneInchRateLimiter`, 15/12/2026): a montagem toda e paciente.
        await OneInchRateLimiter.$patience.withValue(.patient) {
            await planCreatesPaced(network, engine: engine, walletID: walletID, cowCancels: cowCancels, oneInchCancels: oneInchCancels,
                                   nonceQueue: nonceQueue, oneInchRecords: oneInchRecords, backgroundWatch: backgroundWatch, knownSlots: knownSlots)
        }
    }

    private static func planCreatesPaced(_ network: RenewBatchNetworkPlan, engine: any TradeEngine, walletID: UUID,
                                         cowCancels: [String: CoWCancelReference], oneInchCancels: [String: OneInchCancelReference],
                                         nonceQueue: PendingNonceQueue?, oneInchRecords: [OneInchOrderRecord], backgroundWatch: Bool,
                                         knownSlots: Set<UInt64>) async -> RenewCreatePlans {
        var refused: [RenewRefusedCreate] = []
        var active: [RenewCreate] = []
        for create in network.creates {
            let cow = create.replacesCoW.flatMap { cowCancels[$0.lowercased()] }
            let one = create.replacesOneInch.flatMap { oneInchCancels[$0.lowercased()] }
            if create.request(walletID: walletID, batch: nil, nonceQueue: nil, cowCancel: cow, oneInchCancel: one, oneInchRecords: [],
                              backgroundWatch: backgroundWatch) == nil {
                refused.append(RenewRefusedCreate(create: create, reason: missingProof))
            } else {
                active.append(create)
            }
        }
        let oldUIDs = Set(network.cowCancels.flatMap { $0 }.map { $0.id.lowercased() })
        let replacedAll = active.compactMap(\.replacesCoW)
        let storedSlots = knownSlots.union(oneInchRecords.filter { $0.chainID == network.chain.id }.map(\.slot))
        var deferred: [RenewCreate] = []
        var rateLimited = false
        var montadas = Set<String>()
        var failedRounds = 0
        while failedRounds < maxRounds {
            let reads = OneInchRoundReads()
            var round = await planRound(active, network: network, engine: engine, walletID: walletID, cowCancels: cowCancels,
                                        oneInchCancels: oneInchCancels, nonceQueue: nonceQueue, oneInchRecords: oneInchRecords,
                                        backgroundWatch: backgroundWatch, replacedAll: replacedAll, storedSlots: storedSlots, reads: reads,
                                        keep: montadas)
            // Auditoria 2 de 17/12/2026, item 2: a 1inch respondeu 429 nesta volta (a chave e uma so para todos os usuarios, e
            // outros podem esgota-la no meio da rodada). As linhas da 1inch que falharam nesta volta nao sao recusadas: ficam
            // para a confirmacao seguinte (`deferred`, que o condutor devolve em `remaining`), e a tela diz por que
            // (`RenewCreatePrep.waitReason`). Nada delas foi assinado nem enviado. Conservador: a linha da 1inch que falhou por
            // outro motivo na mesma volta tambem espera (a volta seguinte a recusa, se o motivo continuar).
            if await reads.rateLimited {
                // Todas as da 1inch que esta volta nao montou (as que falharam e as que nem comecaram porque uma primeira falhou):
                // uma volta nova por linha so gastaria mais da chave esgotada.
                let planned = Set(round.planned.map(\.create.rowID))
                let already = Set(round.deferred.map(\.rowID))
                let limited = active.filter { $0.venue != .cow && !planned.contains($0.rowID) && !already.contains($0.rowID) }
                if !limited.isEmpty {
                    let ids = Set(limited.map(\.rowID))
                    round.failed.removeAll { ids.contains($0.0.rowID) }
                    round.deferred += limited
                    rateLimited = true
                }
            }
            var failed = round.failed
            // M5: as que passaram do prazo ficam para a confirmacao seguinte; a volta e montada de novo sem elas (as somas das
            // autorizacoes das primeiras contavam com elas). Nao conta como volta recusada: cada uma tira pelo menos uma ordem.
            // Item 2 (17/12/2026): as que ficam saem da volta mesmo com recusas nela (antes, so sem recusa).
            if !round.deferred.isEmpty {
                // Item 1 (17/12/2026): as que esta volta ja montou entram na volta seguinte mesmo passado o prazo (as leituras
                // delas estao guardadas: a taxa no guardado do lote); antes, a volta seguinte adiava tambem todas elas, e so as
                // primeiras de cada token ficavam no bloco.
                montadas = Set(round.planned.map(\.create.rowID))
                let later = Set(round.deferred.map(\.rowID))
                deferred += round.deferred
                active.removeAll { later.contains($0.rowID) }
                if failed.isEmpty {
                    if active.isEmpty { break }
                    continue
                }
            }
            failedRounds += 1
            if failed.isEmpty {
                // As conferencias depois de montar: UIDs e faixas unicos.
                var uids = oldUIDs, slots = storedSlots
                for planned in round.planned {
                    if let uid = planned.cowUID, !uids.insert(uid).inserted { failed.append((planned.create, duplicateUID)) }
                    if let slot = planned.oneInchSlot, !slots.insert(slot).inserted { failed.append((planned.create, duplicateUID)) }
                }
                if failed.isEmpty {
                    var plans = RenewCreatePlans(planned: round.planned, refused: refused, deferred: deferred)
                    plans.rateLimited = rateLimited
                    return plans
                }
            }
            let gone = Set(failed.map(\.0.rowID))
            refused += failed.map { RenewRefusedCreate(create: $0.0, reason: $0.1) }
            active.removeAll { gone.contains($0.rowID) }
            if active.isEmpty { break }
        }
        // As voltas acabaram com recusas: nada desta rede e montado (as somas da ultima volta nao fecham). Cada uma diz por que.
        refused += active.map { RenewRefusedCreate(create: $0, reason: tooManyRounds) }
        var plans = RenewCreatePlans(planned: [], refused: refused, deferred: deferred)
        plans.rateLimited = rateLimited
        return plans
    }

    private struct Round {
        var planned: [RenewPlannedCreate] = []
        var failed: [(RenewCreate, String)] = []
        var deferred: [RenewCreate] = []
    }

    private static func planRound(_ creates: [RenewCreate], network: RenewBatchNetworkPlan, engine: any TradeEngine, walletID: UUID,
                                  cowCancels: [String: CoWCancelReference], oneInchCancels: [String: OneInchCancelReference],
                                  nonceQueue: PendingNonceQueue?, oneInchRecords: [OneInchOrderRecord], backgroundWatch: Bool,
                                  replacedAll: [String], storedSlots: Set<UInt64>, reads: OneInchRoundReads,
                                  keep: Set<String> = []) async -> Round {
        func usesCoW(_ create: RenewCreate) -> Bool { create.venue != .oneInch }
        func usesOneInch(_ create: RenewCreate) -> Bool { create.venue != .cow }
        // As somas das OUTRAS ordens novas por token e spender.
        var cowTotal: [String: BigUInt] = [:], oneTotal: [String: BigUInt] = [:]
        for create in creates {
            if usesCoW(create) { cowTotal[create.sell.id] = (cowTotal[create.sell.id] ?? 0) + create.amountIn }
            if usesOneInch(create) { oneTotal[create.sell.id] = (oneTotal[create.sell.id] ?? 0) + create.amountIn }
        }
        // As leituras da 1inch desta volta, uma vez para todas as ordens dela (15/12/2026): a lista das abertas do dono (antes,
        // uma por ordem) e a taxa de cada pergunta igual. Volta nova, leituras novas (`reads`, uma por volta, de quem chama).
        var cowCovered = Set<String>(), oneCovered = Set<String>()
        var firsts: [(RenewCreate, cowCovered: Bool, oneCovered: Bool)] = []
        var rest: [RenewCreate] = []
        for create in creates {
            let cowFirst = usesCoW(create) && cowCovered.insert(create.sell.id).inserted
            let oneFirst = usesOneInch(create) && oneCovered.insert(create.sell.id).inserted
            if cowFirst || oneFirst { firsts.append((create, !cowFirst, !oneFirst)) } else { rest.append(create) }
        }
        func batch(_ create: RenewCreate, cowCovered: Bool, oneCovered: Bool, ahead: UInt64, slots: Set<UInt64>) -> LimitOrderRequest.LimitOrderBatch {
            let others = usesCoW(create) ? (cowTotal[create.sell.id] ?? 0) - create.amountIn : 0
            let oneOthers = usesOneInch(create) ? (oneTotal[create.sell.id] ?? 0) - create.amountIn : 0
            var batch = LimitOrderRequest.LimitOrderBatch(
                othersSelling: others, allowanceCoveredByEarlier: usesCoW(create) && cowCovered, plannedAhead: ahead,
                oneInchOthersSelling: oneOthers, oneInchAllowanceCoveredByEarlier: usesOneInch(create) && oneCovered,
                oneInchSlotsAhead: slots, replacedAlso: replacedAll.filter { $0 != create.replacesCoW }
            )
            batch.oneInchReads = reads
            return batch
        }
        func request(_ create: RenewCreate, _ batch: LimitOrderRequest.LimitOrderBatch) -> LimitOrderRequest? {
            create.request(walletID: walletID, batch: batch, nonceQueue: nonceQueue,
                           cowCancel: create.replacesCoW.flatMap { cowCancels[$0.lowercased()] },
                           oneInchCancel: create.replacesOneInch.flatMap { oneInchCancels[$0.lowercased()] },
                           oneInchRecords: oneInchRecords, backgroundWatch: backgroundWatch)
        }
        var round = Round()
        var ahead: UInt64 = 0
        var slots = storedSlots
        // As primeiras de cada token: a autorizacao de cada uma tem o nonce seguinte ao da anterior. FIX 9b (17/12/2026): antes,
        // uma depois da outra (30 tokens, 30 montagens em fila, e o bloco vencia antes do toque). Agora todas ao mesmo tempo com
        // `ahead` zero, so para saber quantas transacoes cada uma leva; as que levam transacao depois de outra com transacao sao
        // montadas de novo, ao mesmo tempo, com o `ahead` certo (a soma das anteriores), e o numero de transacoes tem de ser o
        // mesmo da primeira montagem: diferente, a volta falha (`outOfOrder`) e a seguinte monta de novo, como antes. A que nao
        // leva transacao, ou a primeira com transacao, fica com a primeira montagem (o nonce dela ja e o certo).
        let firstRequests = firsts.map { request($0.0, batch($0.0, cowCovered: $0.cowCovered, oneCovered: $0.oneCovered, ahead: 0, slots: slots)) }
        let probes = (try? await OrderedReads.run(count: firsts.count, width: width) { index -> Result<SigningPlan, RenewPlanFailure> in
            guard let request = firstRequests[index] else { return .failure(RenewPlanFailure(message: missingProof)) }
            do { return .success(try await engine.planLimitOrder(request)) } catch {
                return .failure(RenewPlanFailure(message: error.localizedDescription))
            }
        }) ?? firsts.map { _ in .failure(RenewPlanFailure(message: outOfOrder)) }
        var probed: [SigningPlan] = []
        for (first, result) in zip(firsts, probes) {
            switch result {
            case .success(let plan): probed.append(plan)
            case .failure(let failure): round.failed.append((first.0, failure.message))
            }
        }
        guard round.failed.isEmpty else { return round }
        var offsets: [UInt64] = []
        for plan in probed {
            offsets.append(ahead)
            ahead += UInt64(evmTransactions(plan).count)
        }
        let again = firsts.indices.filter { offsets[$0] > 0 && !evmTransactions(probed[$0]).isEmpty }
        let againRequests = again.map { index in
            request(firsts[index].0, batch(firsts[index].0, cowCovered: firsts[index].cowCovered, oneCovered: firsts[index].oneCovered,
                                           ahead: offsets[index], slots: slots))
        }
        let replanned = (try? await OrderedReads.run(count: again.count, width: width) { position -> Result<SigningPlan, RenewPlanFailure> in
            guard let request = againRequests[position] else { return .failure(RenewPlanFailure(message: missingProof)) }
            do { return .success(try await engine.planLimitOrder(request)) } catch {
                return .failure(RenewPlanFailure(message: error.localizedDescription))
            }
        }) ?? again.map { _ in .failure(RenewPlanFailure(message: outOfOrder)) }
        for (position, index) in again.enumerated() {
            switch replanned[position] {
            case .success(let plan):
                // O numero de transacoes mudou entre as duas montagens: os nonces das seguintes nao fecham.
                guard evmTransactions(plan).count == evmTransactions(probed[index]).count else {
                    round.failed.append((firsts[index].0, outOfOrder))
                    continue
                }
                probed[index] = plan
            case .failure(let failure):
                round.failed.append((firsts[index].0, failure.message))
            }
        }
        guard round.failed.isEmpty else { return round }
        // Auditoria de 17/12/2026, L5: cada primeira montagem le a base de nonce dela; o numero de transacoes igual nao basta.
        // Os nonces de todas as transacoes das primeiras, na ordem do bloco, tem de ser seguidos, sem buraco nem repeticao
        // (uma transacao que confirmou entre duas leituras mudaria a base de uma so). Senao a volta falha (`outOfOrder`).
        if !consecutiveNonces(probed) {
            for (index, first) in firsts.enumerated() where !evmTransactions(probed[index]).isEmpty { round.failed.append((first.0, outOfOrder)) }
            return round
        }
        for (first, plan) in zip(firsts, probed) {
            let planned = describe(first.0, plan)
            if let slot = planned.oneInchSlot { slots.insert(slot) }
            round.planned.append(planned)
        }
        // As outras ao mesmo tempo: nenhuma autoriza, nenhuma tem transacao.
        let requests = rest.map { request($0, batch($0, cowCovered: true, oneCovered: true, ahead: ahead, slots: slots)) }
        // M5: passado o prazo da montagem, a que ainda nao comecou nao e montada (fica para a confirmacao seguinte).
        let deadline = assemblyDeadline
        let now = assemblyClock
        let restIDs = rest.map(\.rowID)
        let results = (try? await OrderedReads.run(count: rest.count, width: width) { index -> Result<SigningPlan, RenewPlanFailure>? in
            if let deadline, now() >= deadline, !keep.contains(restIDs[index]) { return nil }
            // INFO iii: a ja montada (`keep`) tambem para, um pouco depois (as leituras dela estao guardadas).
            if let deadline, now() >= deadline.addingTimeInterval(replanGrace) { return nil }
            guard let request = requests[index] else { return .failure(RenewPlanFailure(message: missingProof)) }
            do { return .success(try await engine.planLimitOrder(request)) } catch {
                return .failure(RenewPlanFailure(message: error.localizedDescription))
            }
        }) ?? []
        for (create, maybe) in zip(rest, results) {
            guard let result = maybe else {
                round.deferred.append(create)
                continue
            }
            switch result {
            case .success(let plan):
                guard evmTransactions(plan).isEmpty else { round.failed.append((create, outOfOrder)); continue }
                round.planned.append(describe(create, plan))
            case .failure(let failure):
                round.failed.append((create, failure.message))
            }
        }
        return round
    }

    struct RenewPlanFailure: Error, Sendable { let message: String }

    /// L5 (17/12/2026): os nonces das transacoes destes planos, na ordem, sao seguidos a partir do primeiro (sem buraco nem
    /// repeticao). Sem transacao nenhuma: sim.
    static func consecutiveNonces(_ plans: [SigningPlan]) -> Bool {
        consecutive(plans.flatMap { evmTransactions($0).map(\.nonce) })
    }

    static func consecutive(_ nonces: [UInt64]) -> Bool {
        guard let first = nonces.first else { return true }
        return nonces.enumerated().allSatisfy { $0.element == first + UInt64($0.offset) }
    }

    static func describe(_ create: RenewCreate, _ plan: SigningPlan) -> RenewPlannedCreate {
        let ids = LimitRenewal.plannedOrderIDs(plan)
        let cow = ids.first { LimitRenewal.cowValidTo($0) != nil }
        let one = LimitRenewal.oneInchOrder(plan)
        return RenewPlannedCreate(create: create, plan: plan, cowUID: cow, oneInchHash: one?.hash, oneInchSlot: one?.slot)
    }

    static func evmTransactions(_ plan: SigningPlan) -> [EVMTransaction] {
        plan.transactions.compactMap { $0 as? EVMTransaction }
    }

    /// O gas de todo o lote de uma rede contra o saldo nativo: a soma do custo maximo de execucao, do valor e da taxa L1
    /// (`l1PerTransaction`, o teto que o app tem para a rede; zero fora das redes OP) de TODAS as transacoes dos planos (os
    /// cancelamentos da 1inch e as autorizacoes). Cada plano ja conferiu o dele sozinho; aqui e a soma. Passou: recusa, e nada
    /// do lote e enviado.
    public static func requireFees(_ plans: [SigningPlan], nativeBalance: BigUInt, l1PerTransaction: BigUInt = 0) throws {
        var total = BigUInt()
        for transaction in plans.flatMap(evmTransactions) {
            total = total + transaction.maxExecutionCost + transaction.value + l1PerTransaction
        }
        guard total <= nativeBalance else { throw SendEngineError.message(feesExceedBalance) }
    }
}

/// As leituras da 1inch de uma volta da montagem do lote (15/12/2026). A chave da 1inch e uma so para todos os usuarios, e o
/// lote de 50 ordens lia a lista das abertas do dono uma vez por ordem. Numa volta, nada foi enviado ainda (as ordens da volta
/// sao assinadas juntas depois), e as outras ordens novas do lote entram pelas somas do lote (`LimitOrderBatch`): a lista lida
/// no comeco da volta e tao nova para a ultima ordem quanto para a primeira. Cada volta tem as dela (uma recusa refaz a volta,
/// e a lista e lida de novo). A taxa (`/fee-info`) so e dividida na mesma pergunta (o par E os valores): os termos podem
/// depender dos valores, e a ordem montada com os termos de outra seria recusada pela 1inch depois de assinada.
///
/// Duas perguntas iguais ao mesmo tempo fazem um pedido so. Uma resposta que falhou nao fica: quem pergunta depois pergunta
/// de novo (quem esperava aquele pedido recebe a falha dele, como antes).
actor OneInchRoundReads {
    private var lists: [String: Task<OneInchOrderList, any Error>] = [:]
    private var fees: [String: Task<OneInchFeeTerms, any Error>] = [:]
    /// 16/12/2026: os termos da taxa que o condutor guarda entre as voltas e as montagens do mesmo lote (`OneInchFeeCache`,
    /// pelo `RenewBatchDriver.feeCache` da tarefa). Sem ela, cada montagem pedia de novo um `/fee-info` por ordem (3 s cada na
    /// fila do lote), e o bloco de 20 vencia (60 s) antes de ser assinado.
    private let cache: OneInchFeeCache? = OneInchFeeCache.current

    func openOrders(owner: EVMAddress, chain: Chain, read: @escaping @Sendable () async throws -> OneInchOrderList) async throws -> OneInchOrderList {
        let key = "\(chain.id)|\(Hex.encode(owner.bytes))"
        // Auditoria 2 de 17/12/2026, item 2: a lista e a leitura de que todas as ordens da 1inch da volta dependem. Um 429 (a
        // chave esgotada por outros usuarios) tem UMA nova tentativa, `listRetryPause` depois, se o prazo da montagem deixa.
        let deadline = RenewBatchComposer.assemblyDeadline
        let now = RenewBatchComposer.assemblyClock, sleep = RenewBatchComposer.assemblySleep
        let task = lists[key] ?? Task {
            do { return try await read() } catch where RenewWaitReason.isRateLimit(error) {
                guard deadline.map({ now().addingTimeInterval(Self.listRetryPause) < $0 }) ?? true else { throw error }
                await sleep(.milliseconds(Int64(Self.listRetryPause * 1_000)))
                try Task.checkCancellation()
                return try await read()
            }
        }
        lists[key] = task
        do { return try await task.value } catch {
            if lists[key] == task { lists[key] = nil }
            if RenewWaitReason.isRateLimit(error) { rateLimited = true }
            throw error
        }
    }

    static let listRetryPause: TimeInterval = 3

    /// FIX 9b (17/12/2026): a lista da CoW do dono (`openOrders`) e a soma aberta por token (`openSellTotal`), uma vez por volta,
    /// pela mesma razao da lista da 1inch acima: nada da volta foi enviado, e as outras ordens novas entram pelas somas do lote.
    /// Antes, cada ordem da CoW lia a lista inteira (ate 1000 ordens) duas vezes, e 100 ordens eram 200 leituras da API da CoW
    /// a cada montagem. A falha nao fica (quem pergunta depois pergunta de novo).
    private var cowLists: [String: Task<[CoWOrderStatus], any Error>] = [:]
    private var cowTotals: [String: Task<BigUInt, any Error>] = [:]

    func cowOpenOrders(owner: EVMAddress, chain: Chain, read: @escaping @Sendable () async throws -> [CoWOrderStatus]) async throws -> [CoWOrderStatus] {
        let key = "\(chain.id)|\(Hex.encode(owner.bytes))"
        let task = cowLists[key] ?? Task { try await read() }
        cowLists[key] = task
        do { return try await task.value } catch {
            if cowLists[key] == task { cowLists[key] = nil }
            throw error
        }
    }

    func cowOpenSellTotal(owner: EVMAddress, token: EVMAddress, chain: Chain, read: @escaping @Sendable () async throws -> BigUInt) async throws -> BigUInt {
        let key = "\(chain.id)|\(Hex.encode(owner.bytes))|\(Hex.encode(token.bytes))"
        let task = cowTotals[key] ?? Task { try await read() }
        cowTotals[key] = task
        do { return try await task.value } catch {
            if cowTotals[key] == task { cowTotals[key] = nil }
            throw error
        }
    }

    /// Auditoria de 17/12/2026, M4: a palavra de cada faixa do invalidador da 1inch, uma vez por volta, por rede, dono e faixa
    /// (cada ordem do mesmo token lia as faixas de todas as outras). A falha nao fica.
    private var slotWords: [String: Task<BigUInt, any Error>] = [:]

    func slotWord(chain: Chain, owner: EVMAddress, slot: UInt64, read: @escaping @Sendable () async throws -> BigUInt) async throws -> BigUInt {
        let key = "\(chain.id)|\(Hex.encode(owner.bytes))|\(slot)"
        let task = slotWords[key] ?? Task { try await read() }
        slotWords[key] = task
        do { return try await task.value } catch {
            if slotWords[key] == task { slotWords[key] = nil }
            throw error
        }
    }

    func feeTerms(chain: Chain, makerAsset: EVMAddress, takerAsset: EVMAddress, making: BigUInt, taking: BigUInt,
                  read: @escaping @Sendable () async throws -> OneInchFeeTerms) async throws -> OneInchFeeTerms {
        let key = [chain.id, Hex.encode(makerAsset.bytes), Hex.encode(takerAsset.bytes), making.decimalString, taking.decimalString]
            .joined(separator: "|")
        // Auditoria 2 de 17/12/2026, item 1: com o guardado do lote, a pergunta passa por ele (a resposta guardada, ou o pedido
        // ja em curso para a mesma pergunta, o do aquecimento inclusive: nunca dois pedidos iguais).
        do {
            if let cache { return try await cache.value(key, read: read) }
            let task = fees[key] ?? Task { try await read() }
            fees[key] = task
            do {
                return try await task.value
            } catch {
                if fees[key] == task { fees[key] = nil }
                throw error
            }
        } catch {
            if RenewWaitReason.isRateLimit(error) { rateLimited = true }
            throw error
        }
    }

    /// Auditoria 2 de 17/12/2026, item 2: a 1inch respondeu 429 a uma leitura desta volta (a chave e uma so para todos os
    /// usuarios: outros podem esgota-la no meio da rodada). As ordens da 1inch que falharam nesta volta ficam para a
    /// confirmacao seguinte, sem recusa (`RenewBatchComposer.planRound`).
    private(set) var rateLimited = false
    func noteRateLimited() { rateLimited = true }
}

/// Auditoria 2 de 17/12/2026, item 2: o motivo de uma espera que a tela mostra. A chave da 1inch e uma so para todos os
/// usuarios do app (60 pedidos por minuto no plano publicado): quando OUTROS a esgotam no meio da rodada, a 1inch responde 429
/// e as linhas esperam (nunca saem do lote, nunca vao duas vezes: a presenca e lida antes de qualquer reenvio).
public enum RenewWaitReason: String, Sendable, Equatable {
    case oneInchRateLimited

    /// O texto da tela (pt-BR, chave do catalogo).
    public var text: String {
        switch self {
        case .oneInchRateLimited: return RenewWaitReason.oneInchRateLimitedText
        }
    }

    public static let oneInchRateLimitedText = kitText("A 1inch está limitando as chamadas agora. As ordens esperam aqui e seguem sozinhas quando ela liberar.")

    /// A falha e o 429 (o da 1inch, ou o do orcamento deste aparelho, `OneInchRateLimiter`)?
    public static func isRateLimit(_ error: any Error) -> Bool {
        switch error {
        case HTTPClient.Failure.status(429): return true
        case let refusal as HTTPClient.Refusal: return refusal.status == 429
        case OneInchClientError.rejected(429, _): return true
        case let refused as TradeRefusedForSure: return refused.rateLimited
        default: return false
        }
    }
}

/// Auditoria 2 de 17/12/2026, item 1: o aquecimento dos termos da taxa da 1inch de uma rodada (`RenewBatchDriver.warmCreates`).
public struct RenewFeeWarmth: Sendable, Equatable {
    /// As perguntas diferentes (rede, par, valores) das linhas da 1inch.
    public var asked = 0
    /// As que ja estao guardadas para a rodada (respondidas agora ou antes).
    public var kept = 0
    /// Alguma respondeu 429 (a chave esgotada por outros): a tela diz `RenewWaitReason.oneInchRateLimited`.
    public var rateLimited = false
    public init(asked: Int = 0, kept: Int = 0, rateLimited: Bool = false) {
        self.asked = asked
        self.kept = kept
        self.rateLimited = rateLimited
    }
    public var left: Int { max(0, asked - kept) }
    static func + (a: RenewFeeWarmth, b: RenewFeeWarmth) -> RenewFeeWarmth {
        RenewFeeWarmth(asked: a.asked + b.asked, kept: a.kept + b.kept, rateLimited: a.rateLimited || b.rateLimited)
    }
}

/// 16/12/2026: os termos da taxa da 1inch (`/fee-info`) de cada pergunta (o par E os valores), guardados por `lifetime` entre
/// as montagens do mesmo lote. Os termos ainda sao conferidos contra as constantes compiladas a cada montagem
/// (`OneInchClient.feeTerms` so devolve os conferidos); se a 1inch os mudar nesse meio, ela recusa a ordem no envio, com
/// certeza, e a linha fica para a retomada.
///
/// Auditoria 2 de 17/12/2026, item 1 (pedido do dono: "100 ordens, um toque"): os termos sao lidos ANTES do toque, durante a
/// revisao do cancelamento e a espera das provas (`RenewBatchDriver.warmCreates`), e guardados pela rodada inteira
/// (`lifetime`, 30 min: a vida do condutor, como `readyReuse`). A chave continua a pergunta exata (rede, par E valores): a API
/// recebe os valores (`makerAmount`, `takerAmount`, como o SDK da 1inch, `getFeeParams`), e nada publicado diz que os termos
/// nao dependem deles. O risco de guardar: a 1inch mudar os termos dentro da rodada. A ordem sai com os termos guardados (os
/// que foram assinados), a 1inch a recusa no envio com certeza (4xx), e a linha fica para a retomada; os termos entram nos fatos
/// da revisao (`RenewBatchDriver.reviewFacts`, "ext:"), e uma remontagem com termos novos e revisao nova (`changedSinceShown`).
public actor OneInchFeeCache {
    public static let lifetime: TimeInterval = 30 * 60
    @TaskLocal public static var current: OneInchFeeCache?

    private var entries: [String: (OneInchFeeTerms, Date)] = [:]
    /// A pergunta em curso (o aquecimento e a montagem juntos fazem um pedido so).
    private var running: [String: Task<OneInchFeeTerms, any Error>] = [:]
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

    func terms(_ key: String) -> OneInchFeeTerms? {
        guard let (terms, at) = entries[key] else { return nil }
        guard now().timeIntervalSince(at) < Self.lifetime else {
            entries[key] = nil
            return nil
        }
        return terms
    }

    func keep(_ terms: OneInchFeeTerms, for key: String) { entries[key] = (terms, now()) }

    /// A resposta guardada, a do pedido em curso para a mesma pergunta, ou um pedido novo (guardado se der certo). A falha nao
    /// fica: quem pergunta depois pergunta de novo.
    func value(_ key: String, read: @escaping @Sendable () async throws -> OneInchFeeTerms) async throws -> OneInchFeeTerms {
        if let kept = terms(key) { return kept }
        let task = running[key] ?? Task { try await read() }
        running[key] = task
        do {
            let terms = try await task.value
            if running[key] == task { running[key] = nil }
            keep(terms, for: key)
            return terms
        } catch {
            if running[key] == task { running[key] = nil }
            throw error
        }
    }
}

extension OneInchRoundReads: Equatable {
    static func == (lhs: OneInchRoundReads, rhs: OneInchRoundReads) -> Bool { lhs === rhs }
}

// MARK: Envio

/// O envio do lote, ordem por ordem, com a mesma regra do "Assinar tudo na Cold" (`ColdBatchSendReport`, que o motor nao
/// importa): a recusa certa de um livro nao derruba as outras (segue); o envio sem resposta certa para ali (pode estar no
/// livro, e as seguintes podem depender de nonces depois dela). As que nao foram ficam para a retomada.
public struct RenewBatchSendReport: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case sent([String])
        case refused(String)
        case uncertain(String?)
        case notTried
        /// Pentest de 15/12/2026, A1: logo antes do envio, o registro desta ordem ja nao era deste lote (saiu, ou outra tela
        /// anotou a tentativa dela): nada foi enviado aqui, e o registro fica como esta. O envio segue para a seguinte.
        case handled(String)
        /// Pentest de 15/12/2026, N3: o app travou (a epoca da sessao mudou) antes do envio desta ordem: nada foi enviado, e o
        /// envio para aqui. O que sobra assinado e descartado.
        case locked
    }

    public private(set) var outcomes: [Outcome]

    public init(count: Int) { outcomes = Array(repeating: .notTried, count: count) }

    /// Anota a ordem `index`. Devolve se o envio continua para a seguinte.
    @discardableResult
    public mutating func record(_ index: Int, _ outcome: Outcome) -> Bool {
        guard outcomes.indices.contains(index) else { return false }
        outcomes[index] = outcome
        switch outcome {
        case .sent, .refused, .handled: return true
        case .uncertain, .notTried, .locked: return false
        }
    }

    public var sent: [Int] { outcomes.indices.filter { if case .sent = outcomes[$0] { return true } else { return false } } }
    public var refused: [Int] { outcomes.indices.filter { if case .refused = outcomes[$0] { return true } else { return false } } }
    public var uncertain: [Int] { outcomes.indices.filter { if case .uncertain = outcomes[$0] { return true } else { return false } } }
    public var notTried: [Int] { outcomes.indices.filter { outcomes[$0] == .notTried } }
    public var locked: [Int] { outcomes.indices.filter { outcomes[$0] == .locked } }
}

/// O que uma tentativa de envio devolveu.
public enum RenewSendAttempt: Sendable, Equatable {
    case sent([String])
    case refused(String)
    /// O livro pediu calma (HTTP 429): nada foi aceito; a mesma ordem vai de novo depois da espera, so depois de conferir que
    /// ela nao esta la.
    case rateLimited
    case uncertain(String?)
    /// Pentest de 15/12/2026, A1: nada enviado, a ordem e de outra tela (ou ja saiu); o envio segue.
    case handled(String)
    /// Pentest de 15/12/2026, N3: nada enviado, o app travou depois da assinatura; o envio para.
    case locked
    /// Auditoria 4 de 17/12/2026, INFO b: o motor viu o envio em lote parado logo antes de transmitir ou de ir ao livro, e
    /// nada desta ordem saiu dali em diante: fica `notTried` (a retomada confere a presenca).
    case stopped
}

public enum RenewBatchSender {
    /// As esperas curtas do 429 antes da regra da paciencia (`rateLimitPatience`): a primeira de `rateLimitWait`, dobrando.
    /// Auditoria 2 de 17/12/2026, item 2: eram o teto (3 esperas, ~14 s), e o lote parava quando OUTROS usuarios esgotavam a
    /// chave da 1inch por um minuto. Agora o teto e o tempo (`rateLimitPatience`); este numero fica para quem o le.
    public static let rateLimitRetries = 3
    public static let rateLimitWait: Duration = .seconds(2)
    /// Item 2: quanto o lote espera a 1inch liberar a chave (o 429 seguido), com esperas que dobram ate `rateLimitMaxWait`.
    /// Passado isso, a ordem e as seguintes ficam para a retomada (`notTried`), sem envio novo.
    public static let rateLimitPatience: Duration = .seconds(600)
    public static let rateLimitMaxWait: Duration = .seconds(60)
    /// O intervalo entre dois envios ao mesmo livro (a 1inch corta rajadas), em cada trilho.
    public static let spacing: Duration = .milliseconds(400)
    /// Auditoria 2 de 17/12/2026, item 3: quantas ordens so da CoW (sem transacao) saem ao mesmo tempo. A CoW nao tem o limite
    /// da chave dividida; a 1inch continua uma de cada vez no trilho dela.
    public static let cowWidth = 4
    /// Auditoria 3 de 17/12/2026, L-C: o teto do relogio de UMA ordem no envio (os 429, as conferencias de presenca e as esperas
    /// da vez da 1inch juntas). Antes so as pausas contavam, e uma ordem segurava o trilho por mais de 30 minutos.
    public static let rowWallCeiling: TimeInterval = 600
    /// L-C: depois disto (contado do comeco do envio do bloco), nenhuma ordem comeca: as que faltam ficam `notTried` (o registro
    /// fica; a retomada confere a presenca). Com o teto de uma ordem e a ultima volta dela (presenca, vez, recibo), o envio
    /// inteiro cabe nas 2 h de vida que o condutor da aos planos (`RenewBatchDriver.pacedKeep`).
    public static let blockWallCeiling: TimeInterval = 80 * 60
    /// So para os testes: a ordem das decisoes do envio (quem pode comecar, o que foi anotado), no ator que as serializa.
    @TaskLocal static var trace: (@Sendable (String) -> Void)?

    /// Envia `count` ordens. `attempted`: as que uma rodada anterior ja tentou (gravadas em
    /// `LimitRenewal.Replacement.attemptedOrderIDs` antes de enviar): cada uma so vai de novo depois de `present` dizer que
    /// ela nao esta no livro (`.some(nil)`). Esta (`.some(ids)`): conta como enviada, sem enviar. Sem resposta (`nil`):
    /// incerta, e o envio para. O mesmo antes de cada nova tentativa depois de um 429. Retomar e idempotente: a ordem que ja
    /// esta no livro nunca e enviada de novo.
    ///
    /// Item 2 (17/12/2026): o 429 espera e tenta de novo, conferindo a presenca antes, ate `rateLimitPatience`; a conferencia
    /// sem resposta DEPOIS de um 429 (a chave esgotada tambem para as leituras) espera tambem, e nunca reenvia sem "nao esta".
    /// `limited(index, true)` quando a ordem comeca a esperar a 1inch, `(index, false)` quando volta a andar (so para a tela).
    ///
    /// Item 3 (17/12/2026): as ordens em `parallel` (so da CoW, sem transacao) vao num trilho proprio, ate `width` ao mesmo
    /// tempo, depois de TODAS as de `before` terminarem (as que levam as autorizacoes de que elas dependem); as outras vao uma a
    /// uma, na ordem, no trilho delas, ao mesmo tempo que o da CoW. Qualquer parada (incerta, travada, 429 alem da paciencia)
    /// para os dois trilhos: nenhuma comeca depois dela, as que ja estavam saindo terminam, e o resto fica `notTried`.
    public static func send(count: Int, attempted: Set<Int> = [], spacing: Duration = spacing, wait: Duration = rateLimitWait,
                            sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
                            parallel: Set<Int> = [], before: Set<Int> = [], width: Int = cowWidth,
                            limited: @escaping @Sendable (_ index: Int, _ waiting: Bool) async -> Void = { _, _ in },
                            now: @escaping @Sendable () -> Date = { Date() }, blockDeadline: Date? = nil,
                            present: @escaping @Sendable (Int) async -> [String]??,
                            submit: @escaping @Sendable (Int) async -> RenewSendAttempt) async -> RenewBatchSendReport {
        let state = SenderState(count: count)
        @Sendable func one(_ index: Int) async -> Bool {
            // Auditoria 3 (17/12/2026), o envio depois da parada: a decisao do trilho (`mayStart`) e o envio de verdade ficam em
            // tarefas e esperas diferentes (no trilho da CoW, a tarefa filha comeca depois). Uma parada anotada no meio deixava a
            // ordem sair depois dela. Agora a ordem so envia com a marca de inicio, dada pelo ator no mesmo passo em que ele confere
            // a parada (`SenderState.begin`), logo antes de CADA envio (o primeiro e o de depois de um 429).
            let outcome = await attempt(index, mustCheck: attempted.contains(index), wait: wait, sleep: sleep, limited: limited,
                                        now: now, mayPost: { await state.begin(index) }, present: present, submit: { index in
                // Auditoria 4 de 17/12/2026, INFO b: e, dentro do motor, a mesma parada conferida de novo no ultimo instante antes
                // de cada transmissao e de cada envio a um livro (`RenewSendGate`): a marca de inicio nao segura minutos de espera.
                await RenewSendGate.$mayPost.withValue({ await state.stillRunning(index) }) { await submit(index) }
            })
            return await state.record(index, outcome)
        }
        /// L-C: passado o teto do bloco, nenhuma ordem comeca (as que faltam ficam `notTried`, e o envio para).
        @Sendable func mayStart(_ index: Int, _ lane: String) async -> Bool {
            await state.mayStart(pastDeadline: blockDeadline.map { now() >= $0 } ?? false, index: index, lane: lane)
        }
        let serial = (0..<count).filter { !parallel.contains($0) }
        let lane = (0..<count).filter { parallel.contains($0) }
        let gate = before.intersection(serial)
        await withTaskGroup(of: Void.self) { group in
            // O trilho de uma em uma (as com transacao primeiro, na ordem do bloco; a 1inch; as nas duas).
            group.addTask {
                for (position, index) in serial.enumerated() {
                    if position > 0 { await sleep(spacing) }
                    guard await mayStart(index, "serial") else { break }
                    _ = await one(index)
                    await state.finished(index, gate: gate)
                }
                await state.openGate()
            }
            // O trilho da CoW: espera as autorizacoes (`before`), depois ate `width` ao mesmo tempo.
            group.addTask {
                guard !lane.isEmpty else { return }
                await state.waitGate(gate)
                await withTaskGroup(of: Void.self) { cow in
                    var inFlight = 0
                    for (position, index) in lane.enumerated() {
                        if inFlight >= max(1, width) {
                            await cow.next()
                            inFlight -= 1
                        }
                        if position > 0 { await sleep(spacing) }
                        guard await mayStart(index, "cow") else { break }
                        inFlight += 1
                        cow.addTask { _ = await one(index) }
                    }
                }
            }
        }
        return await state.report
    }

    /// Uma ordem: a conferencia (se ja tentada), o envio, e o 429 com a espera da paciencia.
    static func attempt(_ index: Int, mustCheck first: Bool, wait: Duration, sleep: @Sendable (Duration) async -> Void,
                        limited: @Sendable (Int, Bool) async -> Void, now: @Sendable () -> Date = { Date() },
                        mayPost: @Sendable () async -> Bool = { true },
                        present: @Sendable (Int) async -> [String]??,
                        submit: @Sendable (Int) async -> RenewSendAttempt) async -> RenewBatchSendReport.Outcome {
        var mustCheck = first
        var delay = wait
        var waited: Duration = .zero
        var throttled = false
        // Auditoria 3 de 17/12/2026, L-C: a paciencia e tambem a do relogio, desde o comeco desta ordem (as pausas, as
        // conferencias de presenca e as esperas da vez juntas), com o teto `rowWallCeiling`. Acaba a que vier primeiro.
        let started = now()
        func patient() -> Bool { waited < rateLimitPatience && now().timeIntervalSince(started) < rowWallCeiling }
        func pause() async {
            if !throttled { await limited(index, true) }
            throttled = true
            await sleep(delay)
            waited += delay
            delay = min(delay * 2, rateLimitMaxWait)
        }
        func ended(_ outcome: RenewBatchSendReport.Outcome) async -> RenewBatchSendReport.Outcome {
            if throttled { await limited(index, false) }
            return outcome
        }
        while true {
            if mustCheck {
                switch await present(index) {
                case .some(.some(let ids)): return await ended(.sent(ids))
                case .some(.none): break
                case .none:
                    // Item 2: depois de um 429, a conferencia sem resposta (a chave esgotada tambem para as leituras) espera; nunca
                    // reenvia sem "nao esta". Fora disso, ou passada a paciencia, incerta (o envio para, como sempre).
                    guard throttled, patient() else { return await ended(.uncertain(nil)) }
                    await pause()
                    continue
                }
            }
            // O envio parou (outra ordem ficou incerta, travou, o teto passou): esta nao sai. Nada dela foi aceito (nunca enviada,
            // ou so 429), entao fica `notTried`, e a retomada confere a presenca antes de enviar.
            guard await mayPost() else { return await ended(.notTried) }
            switch await submit(index) {
            case .sent(let ids): return await ended(.sent(ids))
            case .refused(let reason): return await ended(.refused(reason))
            case .uncertain(let detail): return await ended(.uncertain(detail))
            case .handled(let reason): return await ended(.handled(reason))
            case .locked: return await ended(.locked)
            case .stopped: return await ended(.notTried)
            case .rateLimited:
                // Nada foi aceito. Passada a paciencia, a ordem fica para a retomada, e o lote para (a tela segue dizendo que a
                // 1inch limita: `limited(index, true)` sem o `false`).
                guard patient() else { return .notTried }
                await pause()
                mustCheck = true
            }
        }
    }
}

/// Auditoria 4 de 17/12/2026, INFO b: a ultima conferencia do envio em lote, no motor. O `RenewBatchSender` poe aqui, para a
/// tarefa de cada ordem, "o envio ainda corre?" (`SenderState`); o motor confere logo antes de cada transmissao e de cada envio
/// a um livro (depois da vez da 1inch, das esperas de confirmacao e de presenca). Fora do lote: nil, sempre aberto.
enum RenewSendGate {
    @TaskLocal static var mayPost: (@Sendable () async -> Bool)?
    static func open() async -> Bool { await mayPost?() ?? true }
    /// O motivo da recusa `senderStopped`: so o lote a le (a ordem fica nao tentada), nunca aparece numa tela.
    static let stoppedReason = "renew-sender-stopped"
}

/// Item 3 (17/12/2026): o relatorio e a parada do envio, entre os dois trilhos.
actor SenderState {
    private(set) var report: RenewBatchSendReport
    private(set) var running = true
    private var done = Set<Int>()
    private var gateOpen = false

    init(count: Int) { report = RenewBatchSendReport(count: count) }

    /// Anota a ordem; uma parada (incerta, travada, nao tentada) para os dois trilhos.
    func record(_ index: Int, _ outcome: RenewBatchSendReport.Outcome) -> Bool {
        let goes = report.record(index, outcome)
        if !goes { running = false }
        RenewBatchSender.trace?("record \(index) goes=\(goes)")
        return goes
    }

    func finished(_ index: Int, gate: Set<Int>) {
        done.insert(index)
        if gate.isSubset(of: done) { gateOpen = true }
    }

    func openGate() { gateOpen = true }

    /// L-C: a proxima ordem pode comecar? Nao com o envio parado, nem passado o teto do bloco (que para o envio: as que faltam
    /// ficam `notTried`). Uma leitura so do ator, como a de `running` antes.
    /// A marca de inicio de um envio, no mesmo passo do ator que confere a parada: o que `record` parar depois disto ja estava
    /// saindo; nada recebe a marca depois da parada.
    func begin(_ index: Int) -> Bool {
        RenewBatchSender.trace?("start \(index) -> \(running)")
        return running
    }

    /// Auditoria 4, INFO b: a conferencia do motor logo antes de cada transmissao e de cada envio a um livro (`RenewSendGate`).
    func stillRunning(_ index: Int) -> Bool {
        RenewBatchSender.trace?("gate \(index) -> \(running)")
        return running
    }

    func mayStart(pastDeadline: Bool, index: Int, lane: String) -> Bool {
        if pastDeadline { running = false }
        RenewBatchSender.trace?("mayStart \(lane) \(index) -> \(running)")
        return running
    }

    func gateReady(_ gate: Set<Int>) -> Bool { gateOpen || !running || gate.isSubset(of: done) }

    /// O trilho da CoW espera as autorizacoes do bloco (ou a parada: com ela, nada da CoW sai).
    nonisolated func waitGate(_ gate: Set<Int>) async {
        while true {
            if await gateReady(gate) { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
