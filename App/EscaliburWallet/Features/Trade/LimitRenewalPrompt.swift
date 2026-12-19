import EscaliburChains
import EscaliburCold
import EscaliburCore
import EscaliburEngines
import SwiftUI

/// A pergunta de refazer uma ordem limite vencida, por cima de qualquer aba, quando o
/// app abre destravado. Refazer abre a revisao de sempre, com a ordem nova montada e
/// conferida pelo motor; nada e assinado sem o dono.
struct LimitRenewalPrompts: ViewModifier {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    @State private var reviewing: TradeReviewFlow.Item?
    /// A revisao esperando a folha fechar: apresentar uma por cima da outra que sai
    /// derruba a segunda.
    @State private var queued: TradeReviewFlow.Item?
    @State private var keepRenewing = true
    private var center: LimitRenewalCenter { .shared }
    /// O aviso de "Por na lista Para assinar" que nao entrou.
    @State private var listNote: String?
    /// Refazer nas duas que o plano recusou (o saldo inteiro, outra ordem aberta do token): o motivo, na pergunta, com a
    /// opcao de refazer so na CoW.
    @State private var bothRefusal: (id: String, reason: String)?
    /// "Renovar todas" em lote (14/12/2026): a tela do lote reaberta na criacao, com as trocas prontas desta carteira.
    @State private var batch: RenewAllFlow.Start?

    /// As vencidas da carteira escolhida que ainda nao estao refeitas na lista "Para assinar" da fria (la elas esperam o
    /// dono encostar a Cold; a pergunta nao volta enquanto estiverem la).
    private var pending: [DueRenewal] {
        // Auditoria de 17/12/2026, L6: em "Todas as carteiras" as perguntas esperam (nao dizem de qual carteira, e a de baixo
        // do modo muda pela escolha do Enviar e do Receber): voltam quando o dono abre uma carteira.
        guard !session.allWalletsMode else { return [] }
        let due = center.pending(for: session.selectedWallet?.id)
        let parked = Set(ColdToSignStore.shared.items.compactMap(\.entry.replacesRenewal))
        return due.filter { !parked.contains($0.id) }
    }

    /// M4 (08/12/2026): a troca de ordem cujo cancelamento a rede provou, ainda sem a ordem nova. Nunca cria sozinha.
    private var readyReplacement: LimitRenewal? {
        guard readyBatch.count < 2 else { return nil }
        return readyAll.first
    }

    /// So as prontas de uma leitura terminada (`askableReplacements`): no meio da leitura a lista cresce uma a uma, e a
    /// pergunta de uma ordem abria e fechava sozinha quando a segunda ficava pronta (build 27, 17/12/2026).
    /// Auditoria do iOS de 17/12/2026, H4: nem a que esta aberta numa revisao (a etapa 2 da mesma ordem, `screenHeld`).
    private var readyAll: [LimitRenewal] {
        guard !session.allWalletsMode else { return [] }
        let held = center.screenHeld
        return center.askableReplacements.filter {
            let old = $0.replacement?.oldOrderID.lowercased() ?? ""
            return !center.postponedReplacements.contains($0.orderID) && $0.walletID == session.selectedWallet?.id
                && !center.batchHandled.contains(old) && !held.contains(old)
        }
    }

    /// Mais de uma troca pronta na carteira quente: UMA pergunta para todas, e a tela do lote abre na criacao (uma confirmacao
    /// por bloco de ate 20). A fria segue uma pergunta por vez.
    private var readyBatch: [LimitRenewal] {
        session.selectedWallet?.isCold == true ? [] : readyAll
    }

    /// Uma pergunta das trocas (a de uma, a do lote, o aviso) ou a tela do lote na frente.
    private var replacementAsking: Bool {
        readyReplacement != nil || readyBatch.count > 1 || batch != nil || !center.replacementNotices.isEmpty
    }

    func body(content: Content) -> some View {
        content
            .alert(LimitReplacements.readyQuestion, isPresented: Binding(
                get: { reviewing == nil && queued == nil && readyReplacement != nil },
                // Pedido de 16/12/2026: adiada SO pelo "Agora não". Fechar a revisao sem criar oferece de novo, e o cartao da
                // lista de ordens segue mostrando a troca.
                set: { _ in }
            ), presenting: readyReplacement) { record in
                // M3: comparada com o preco de agora. Abaixo de metade do mercado, nao cria por aqui; abaixo de 98%, o toque e o
                // aceite explicito ("Criar mesmo assim").
                let check = center.resumeCheck(record, session: session, portfolio: portfolio)?.0 ?? .unknown
                if !check.blocks {
                    Button(check.needsConsent ? String(localized: "Criar mesmo assim") : String(localized: "Criar a ordem nova")) {
                        // Bug hunt M10 (17/12/2026): a revisao que nao abre (a moeda ou a conta que a carteira nao resolve agora)
                        // nao deixa o toque sem efeito: a pergunta sai, com o motivo, e a troca fica no cartao da lista.
                        if let item = center.resumeItem(record, session: session, portfolio: portfolio) {
                            reviewing = item
                        } else {
                            center.postponedReplacements.insert(record.orderID)
                            center.replacementNotices.append(String(localized: "Não deu para abrir a revisão desta ordem agora. Ela continua no cartão da lista de ordens."))
                        }
                    }
                }
                Button(String(localized: "Desistir"), role: .destructive) {
                    if let old = record.replacement?.oldOrderID { center.forgetReplacement(oldOrderID: old, session: session) }
                }
                Button(String(localized: "Agora não"), role: .cancel) { center.postponedReplacements.insert(record.orderID) }
            } message: { record in
                // Pedido do dono de 17/12/2026: sem as duas moedas resolvidas, a linha do cartao (o contrato curto), nunca vazio.
                let order = center.describe(record, session: session, portfolio: portfolio)
                let base = order + "\n\n" + String(localized: "A ordem nova abre na revisão, com tudo conferido de novo. Nada é criado sem você.")
                Text(session.selectedWallet?.isCold == true ? base + "\n\n" + LimitReplacements.coldNote : base)
            }
            .alert(String(localized: "Criar as \(readyBatch.count) ordens novas agora?"), isPresented: Binding(
                get: { reviewing == nil && queued == nil && batch == nil && readyBatch.count > 1 },
                set: { _ in }
            )) {
                Button(String(localized: "Revisar as novas")) {
                    batch = .resume(oldOrderIDs: readyBatch.compactMap { $0.replacement?.oldOrderID })
                }
                Button(String(localized: "Agora não"), role: .cancel) { center.postponedReplacements.formUnion(readyBatch.map(\.orderID)) }
            } message: {
                Text(String(localized: "Os cancelamentos foram provados na rede. As ordens novas abrem numa revisão só, com tudo conferido de novo. Nada é criado sem você."))
            }
            .fullScreenCover(item: $batch) { start in
                RenewAllFlow(start: start) { batch = nil }
            }
            // Bug hunt L2 (17/12/2026): o aviso da CoW que fica (a 1inch refeita como gemea dela) nao diz "nao foi criada".
            .alert(center.replacementNotices.first == RenewBatchDriver.keptCoW ? String(localized: "A ordem da CoW continua aberta")
                   : String(localized: "A ordem nova não foi criada"), isPresented: Binding(
                get: { !session.allWalletsMode && !center.replacementNotices.isEmpty && readyReplacement == nil && readyBatch.count < 2
                       && reviewing == nil && batch == nil },
                set: { if !$0, !center.replacementNotices.isEmpty { center.replacementNotices.removeFirst() } }
            )) {
                Button(String(localized: "Entendi"), role: .cancel) {}
            } message: {
                Text(center.replacementNotices.first ?? "")
            }
            .sheet(isPresented: Binding(
                // Bug hunt M4 (17/12/2026): a folha do fim do prazo espera as perguntas das trocas prontas (as duas nunca disputam a
                // tela).
                get: { queued == nil && reviewing == nil && !pending.isEmpty && !replacementAsking },
                set: { shown in
                    // Arrastar para baixo: pergunta de novo so na proxima abertura.
                    if !shown, queued == nil, reviewing == nil, !replacementAsking { center.postponed.formUnion(pending.map(\.id)) }
                }
            ), onDismiss: {
                if let queued {
                    reviewing = queued
                    self.queued = nil
                }
            }) {
                if let due = pending.first {
                    let refusal = bothRefusal.flatMap { $0.id == due.id ? $0.reason : nil }
                    LimitRenewalSheet(
                        due: due, more: pending.count - 1, marketRate: marketRate(due), keepRenewing: $keepRenewing,
                        cold: session.selectedWallet?.isCold == true, listNote: refusal ?? listNote,
                        onRenew: { renew(due, venue: refusal == nil ? due.record.book : .cow) },
                        onDrop: { center.forget(due.id, session: session) },
                        onLater: { center.postponed.insert(due.id) },
                        // A lista da fria so leva ordens da CoW.
                        onList: due.record.book == .cow ? { toList(due) } : nil,
                        renewTitle: refusal == nil ? nil : String(localized: "Renovar na CoW")
                    )
                }
            }
            .fullScreenCover(item: $reviewing) { item in
                TradeReviewFlow(item: item, onClose: { completed in
                    // Auditoria de 19/12/2026, M2: a revisao sem resposta tambem fecha como concluida (o X e o "Fechar e acompanhar
                    // na Atividade"), e a ordem pode ter entrado: a vencida fica adiada, e a pergunta nao volta ja para criar outra.
                    // Concluida de verdade, o registro dela ja saiu, e adiar nao muda nada.
                    if let id = item.replacesRenewal { center.postponed.insert(id) }
                    if completed { bothRefusal = nil }
                    reviewing = nil
                }, onPlanFailed: planFailed(item))
            }
            .task(id: session.selectedWallet?.id) { await center.refresh(session: session, portfolio: portfolio) }
    }

    /// Na fria: a ordem refeita entra na lista "Para assinar", pronta para o dono encostar a Cold com as outras. Nada e
    /// assinado aqui; a vencida sai da renovacao quando a refeita for enviada.
    private func toList(_ due: DueRenewal) {
        guard let wallet = session.selectedWallet, wallet.isCold, wallet.id == due.record.walletID else { return }
        // A compra de um token fora da lista le o contrato na revisao: vai sozinha (`ColdToSignRules`).
        if let refusal = ColdToSignRules.renewalRefusal(buy: due.buy) {
            listNote = refusal
            return
        }
        let entry = ColdSigningQueue.Entry(walletID: wallet.id, chainID: due.chain.id, sellAssetID: due.sell.id, buyAssetID: due.buy.id,
                                           amountIn: due.amountIn, minimumOut: due.minimumOut, validFor: due.record.validFor,
                                           renewOnExpiry: keepRenewing, replacesRenewal: due.record.orderID)
        do {
            try ColdToSignStore.shared.add(ColdToSignStore.Item(entry: entry, sell: due.sell, buy: due.buy))
            listNote = nil
        } catch {
            listNote = String(localized: "Esta ordem não entra na lista Para assinar agora. Toque em Refazer a ordem para assinar só ela.")
        }
    }

    /// Quanto 1 unidade do vendido vale no comprado, pelos precos do app.
    private func marketRate(_ due: DueRenewal) -> Double? {
        guard let sell = due.sell.coingeckoID.flatMap({ portfolio.firmQuote(coingeckoID: $0)?.price }),
              let buy = due.buy.coingeckoID.flatMap({ portfolio.firmQuote(coingeckoID: $0)?.price }), sell > 0, buy > 0 else { return nil }
        return sell / buy
    }

    /// Refazer nas duas, e o plano recusou: a revisao fecha e a pergunta volta com o motivo e a opcao de refazer so na CoW. Nos
    /// outros livros, o erro fica na revisao, como sempre.
    private func planFailed(_ item: TradeReviewFlow.Item) -> ((String) -> Void)? {
        guard case .limit(let request) = item.kind, request.venue == .both, let id = item.replacesRenewal else { return nil }
        return { reason in
            bothRefusal = (id, reason)
            reviewing = nil
        }
    }

    /// No mesmo livro da vencida (so na CoW, so na 1inch ou nas duas), pela revisao, PIN ou Face ID e assinatura de sempre.
    private func renew(_ due: DueRenewal, venue: LimitOrderVenue) {
        // A ordem vencida e da carteira em uso: a de outra carteira nunca vira ordem nesta.
        guard let wallet = session.selectedWallet, wallet.id == due.record.walletID, let account = wallet.account(due.chain) else { return }
        let request = LimitOrderRequest(
            walletID: wallet.id, chain: due.chain, account: account, sell: due.sell, buy: due.buy, amountIn: due.amountIn,
            minimumOut: due.minimumOut, validFor: due.record.validFor, signsOnColdDevice: wallet.isCold,
            venue: LimitOrderVenue.effective(venue, chain: due.chain, sell: due.sell, buy: due.buy, cold: wallet.coldWithoutOneInch)
        )
        let fiat = due.sell.coingeckoID.flatMap { portfolio.quotes[$0]?.price }.map { Fmt.double(due.amountIn, decimals: due.sell.decimals) * $0 }
        queued = TradeReviewFlow.Item(kind: .limit(request), chain: due.chain, fiat: fiat, renewLimit: keepRenewing,
                                      replacesRenewal: due.record.orderID)
    }
}

/// Uma ordem vencida: o que ela vendia, por quanto, quanto ja tinha saido, e se o
/// mercado ja passou do preco dela.
struct LimitRenewalSheet: View {
    let due: DueRenewal
    let more: Int
    let marketRate: Double?
    @Binding var keepRenewing: Bool
    /// A carteira e uma Escalibur Cold: refazer pede o aparelho, e a refeita pode ir para a lista "Para assinar".
    var cold = false
    var listNote: String?
    let onRenew: () -> Void
    let onDrop: () -> Void
    let onLater: () -> Void
    var onList: (() -> Void)?
    /// O botao principal com outro titulo (refazer so na CoW, depois da recusa nas duas).
    var renewTitle: String? = nil

    private var targetRate: Double {
        let amount = Fmt.double(due.amountIn, decimals: due.sell.decimals)
        return amount > 0 ? Fmt.double(due.minimumOut, decimals: due.buy.decimals) / amount : 0
    }

    /// Pagando com stablecoin ou BNB, a ordem e uma compra e o preco e o do token comprado
    /// (`LimitPriceSide`), como no campo em que o dono o digitou.
    private var buying: Bool { LimitPriceSide.of(sell: due.sell, buy: due.buy) == .buy }

    /// "1 ETH a 2.950 USDT": o preco no sentido do campo. O preco de muitos zeros sai resumido, como na lista de ordens
    /// (`OpenOrdersSection.limitPrice`): com seis casas fixas, o token de fracao de centavo aparecia "1 KISHU a 0 USDT"
    /// (revisao de 08/12/2026).
    private var priceLine: (asset: String, price: String, unit: String) {
        guard buying else { return (due.sell.symbol, Self.priceNumber(TradeView.priceText(targetRate), rate: targetRate), due.buy.symbol) }
        let text = LimitPriceSide.buyPriceText(amountIn: due.amountIn, minimumOut: due.minimumOut, sellDecimals: due.sell.decimals,
                                               buyDecimals: due.buy.decimals, separator: Fmt.decimal) ?? "0"
        return (due.buy.symbol, Fmt.compactZeros(text) ?? TradeAmountInput.shown(text), due.sell.symbol)
    }

    /// O numero do preco: os zeros resumidos quando sao muitos; o preco pequeno como esta; o resto com o milhar e ate seis casas.
    static func priceNumber(_ text: String, rate: Double) -> String {
        if let compact = Fmt.compactZeros(text) { return compact }
        guard rate >= 0.001 else { return text.isEmpty ? "0" : text }
        return Fmt.grouped(rate, fractionDigits: 6, trimZeros: true)
    }

    /// O mercado ja paga mais que o preco da ordem: refeita, ela sai na hora.
    private var belowMarket: Bool {
        guard let marketRate, targetRate > 0 else { return false }
        return targetRate < marketRate * 0.98
    }

    static func validity(_ seconds: TimeInterval) -> String {
        switch seconds {
        case 86_400: return String(localized: "1 dia")
        case 604_800: return String(localized: "7 dias")
        case 2_592_000: return String(localized: "30 dias")
        default:
            let days = max(1, Int((seconds / 86_400).rounded()))
            return days == 1 ? String(localized: "1 dia") : String(localized: "\(days) dias")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: String(localized: "Uma ordem limite venceu")) { onLater() }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: Space.sm) {
                        CoinLogo(coingeckoID: due.sell.coingeckoID, symbol: due.sell.symbol, size: 40, network: due.chain, ringColor: Palette.body)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Vender \(Fmt.crypto(due.amountIn, decimals: due.sell.decimals, symbol: due.sell.symbol))")
                                .typeStyle(.row).foregroundStyle(Palette.ink)
                            Text("por no mínimo \(Fmt.crypto(due.minimumOut, decimals: due.buy.decimals, symbol: due.buy.symbol))")
                                .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        }
                    }
                    Text("1 \(priceLine.asset) a \(priceLine.price) \(priceLine.unit), na \(due.chain.name). Refeita, vale por mais \(Self.validity(due.record.validFor)).")
                        .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Space.md)
                    if due.filledFraction > 0 {
                        Text("\(FillRing.percentText(due.filledFraction)) da ordem chegou a sair antes de vencer. Refazer vende o que falta, no mesmo preço.")
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                            .padding(.top, Space.sm)
                    }
                    if belowMarket {
                        Text(buying ? String(localized: "O preço de mercado já está abaixo do preço desta ordem. Refeita agora, ela sai na hora, ao preço de mercado ou melhor.")
                             : String(localized: "O mercado já paga mais que o preço desta ordem. Refeita agora, ela sai na hora, ao preço de mercado ou melhor."))
                            .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                            .padding(.top, Space.sm)
                    }
                    Toggle(isOn: $keepRenewing) {
                        Text("Perguntar de novo quando vencer").typeStyle(.row).foregroundStyle(Palette.ink)
                    }
                    .tint(Palette.accent)
                    .padding(.top, Space.lg)
                    Text(cold ? String(localized: "Refazer pede a Escalibur Cold: nada é assinado sem você encostar o iPhone e confirmar no aparelho.")
                         : String(localized: "Refazer pede o seu Face ID ou PIN: sem você, ninguém assina uma ordem nova com a sua chave."))
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Space.xs)
                    if let listNote {
                        Text(listNote).typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                            .padding(.top, Space.xs)
                    }
                }
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.md)
            }
            VStack(spacing: Space.xs) {
                PrimaryButton(title: renewTitle ?? String(localized: "Refazer a ordem")) { onRenew() }
                if cold, let onList {
                    SecondaryButton(title: String(localized: "Pôr na lista Para assinar")) { onList() }
                }
                TertiaryButton(title: String(localized: "Não refazer")) { onDrop() }
                if more > 0 {
                    Text(more == 1 ? "Mais 1 ordem vencida depois desta" : "Mais \(more) ordens vencidas depois desta")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.bottom, Space.xs)
        }
        .presentationDetents([.large])
        .presentationBackground(Palette.body)
        .presentationCornerRadius(Radius.sheet)
        .accessibilityIdentifier("refazer-pergunta")
    }
}
