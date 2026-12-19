import EscaliburChains
import EscaliburCold
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import SwiftUI

/// Revisar a ponte, assinar e acompanhar ate chegar.
///
/// A mesma regra da troca: a tela mostra o plano que o motor montou e conferiu, nunca a
/// cotacao da API. A cotacao vale 60 segundos, entao a revisao cota de novo ao montar, e
/// o plano e conferido contra o pedido (`PlanIntentCheck.bridge`) antes de mostrar e de
/// novo antes de assinar.
struct BridgeReviewFlow: View {
    struct Item: Identifiable {
        let id = UUID()
        let intent: BridgeIntent
        /// A rota escolhida na tela (no USDC, rapida ou padrao).
        let route: BridgeRoute
        let fiat: Double?
        /// O minimo que o formulario mostrou: a revisao cota de novo e nao aceita menos que ele, nem outra rota (C2).
        var minimumShown: BigUInt? = nil
    }

    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    @Environment(Portfolio.self) private var portfolio
    let item: Item
    let onClose: (_ completed: Bool) -> Void

    enum Stage { case planning, review, sending, done, unsure }
    @State private var stage: Stage = .planning
    @State private var quote: ValidatedBridgeQuote?
    @State private var plan: SigningPlan?
    @State private var error: String?
    /// A recotacao do Across ficou um pouco abaixo do que o formulario mostrou (`BridgeRequote`): o destaque da revisao.
    @State private var loweredNotice: String?
    /// A revisao esta conferindo se a transacao anterior da conta ja confirmou, e o aviso da fila ficou na tela.
    @State private var checkingQueue = false
    @State private var queueBlocked = false
    @State private var record: BridgeRecord?
    @State private var unsureSigned: [SignedTransaction]?
    @State private var unsureDetail: String?
    /// A assinatura pela Escalibur Cold em andamento: um pedido por transacao (a autorizacao, o deposito).
    @State private var coldSign: ColdSignModel?
    /// A carteira e uma Escalibur Cold: quem assina e o aparelho, por toque.
    private var signsOnCold: Bool { session.selectedWallet?.isCold == true }

    private var intent: BridgeIntent { item.intent }
    private var sellAsset: Asset? { intent.asset.asset(on: intent.from) }
    private var receiveAsset: Asset? { intent.asset.asset(on: intent.to) }

    var body: some View {
        NavigationStack {
            Group {
                switch stage {
                case .planning: planning
                case .review: review
                case .sending: sending
                case .done: done
                case .unsure: unsure
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, waits ? 0 : Space.md)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            // A animacao de espera fica no meio da tela, nao no meio do espaco abaixo do
            // botao de fechar.
            .ignoresSafeArea(.container, edges: waits ? .vertical : [])
            .background(Palette.void.ignoresSafeArea())
            .toolbar {
                if stage != .sending {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { onClose(stage == .done) } label: {
                            Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                        }
                        .accessibilityLabel("Fechar")
                    }
                }
            }
        }
        .interactiveDismissDisabled()
        .fullScreenCover(item: $coldSign) { sign in ColdSignFlow(model: sign) }
        // A folha "Remover contrato desta conta" do aviso de delegacao fica aqui, e nao no botao que some com a marca (A5).
        .removeDelegationHost()
        .task { await makePlan() }
        .task(id: queueBlocked) { await watchQueue() }
    }

    /// Com o aviso da fila na tela: confere de novo a cada 10 segundos e, quando a conta solta, monta a ponte sozinha.
    private func watchQueue() async {
        guard queueBlocked, let wallet = session.selectedWallet, let account = wallet.account(intent.from.chain) else { return }
        while !Task.isCancelled, queueBlocked, stage == .planning {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, queueBlocked, stage == .planning else { return }
            await NonceQueue.prune(session, wallet: wallet.id, chain: intent.from.chain, address: account.address)
            if NonceQueue.blockedReason(session, wallet: wallet.id, chain: intent.from.chain, address: account.address, asset: sellAsset) == nil {
                queueBlocked = false
                await makePlan()
                return
            }
        }
    }

    // MARK: Etapas

    /// Montando ou enviando: so a animacao e o texto, no centro da tela.
    private var waits: Bool { (stage == .planning && error == nil) || stage == .sending }

    private var planning: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            if let error {
                Text("A ponte não foi montada").typeStyle(.title).foregroundStyle(Palette.ink)
                Banner(kind: .failure, title: error)
                Spacer()
                PrimaryButton(title: String(localized: "Tentar de novo")) { Task { await makePlan() } }
                    .padding(.bottom, Space.xs)
            } else {
                Spacer()
                SwapProcessingIndicator(sell: sellAsset, buy: receiveAsset).frame(maxWidth: .infinity)
                Text(checkingQueue ? String(localized: "Conferindo se a transação anterior já confirmou.")
                     : String(localized: "Cotando de novo, conferindo os contratos nas duas redes e simulando antes de mostrar."))
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                    .frame(maxWidth: .infinity).multilineTextAlignment(.center)
                    .padding(.top, Space.lg)
                Spacer()
            }
        }
    }

    private var review: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let plan {
                    TradeDirectionHeader(sell: sellAsset, buy: receiveAsset, sellAmount: plan.review.outgoing?.amount,
                                         buyMinimum: plan.review.incomingMinimum?.amount)
                        .padding(.bottom, Space.lg)
                    Text(plan.review.title).typeStyle(.title).foregroundStyle(Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if let fiat {
                        Text("cerca de \(Fmt.fiat(fiat, session.currency))").typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, 2)
                    }
                    if let loweredNotice {
                        // O minimo novo, menor que o do formulario, dito antes da assinatura.
                        Banner(kind: .caution, title: loweredNotice).padding(.top, Space.md)
                            .accessibilityIdentifier("ponte-minimo-mudou")
                    }
                    PlanVerbatimPlate(review: plan.review, collapsible: true).padding(.top, Space.lg)
                    PlanDetailLines(review: plan.review, extra: [(String(localized: "Carteira"), session.selectedWallet?.name ?? "")])
                        .padding(.top, Space.lg)
                    // Outra chave ou contrato no controle desta conta (auditoria 8, 14/11/2026): a operacao segue, com o aviso.
                    if let mark = session.selectedWallet?.foreignControl(on: plan.chain) {
                        Banner(kind: .failure, title: mark.message).padding(.top, Space.sm)
                        // Tirar o contrato, na rede em que ele foi visto (pedido do dono, 08/12/2026), como no Receber.
                        if let wallet = session.selectedWallet {
                            RemoveDelegationButton(wallet: wallet, chain: wallet.foreignControlOrigin(on: plan.chain) ?? plan.chain).padding(.top, Space.xs)
                        }
                    }
                    ForEach(Array(plan.review.warnings.filter(\.shownInReview).enumerated()), id: \.offset) { _, warning in
                        Banner(kind: .caution, title: PlanWarningText.text(warning, chain: plan.chain)).padding(.top, Space.sm)
                    }
                }
                if signsOnCold { ColdSignerCard(trade: true).padding(.top, Space.lg) }
                if let error { Banner(kind: .failure, title: error).padding(.top, Space.md) }
            }
            .padding(.bottom, Space.lg)
        }
        .safeAreaInset(edge: .bottom) {
            PrimaryButton(title: signsOnCold ? String(localized: "Continuar na Escalibur Cold") : String(localized: "Confirmar ponte")) {
                Task { await confirm() }
            }
                .padding(.top, Space.sm)
                .padding(.bottom, Space.xs)
                .background(Palette.void)
        }
    }

    private var sending: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Spacer()
            SwapProcessingIndicator(sell: sellAsset, buy: receiveAsset).frame(maxWidth: .infinity)
            Text("Enviando para a ponte").typeStyle(.title).foregroundStyle(Palette.ink)
                .frame(maxWidth: .infinity).padding(.top, Space.lg)
            Text("Não feche o app até terminar.").typeStyle(.body).foregroundStyle(Palette.inkSoft)
                .multilineTextAlignment(.center).frame(maxWidth: .infinity)
            Spacer()
        }
    }

    /// O andamento no meio da tela inteira, como a troca enviada; o botao fica embaixo.
    private var done: some View {
        VStack(spacing: 0) {
            Spacer()
            PrimaryButton(title: String(localized: "Concluir")) { onClose(true) }.padding(.top, Space.sm).padding(.bottom, Space.xs)
        }
        .background {
            Group { if let record { BridgeProgressPanel(recordID: record.id) } }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .offset(y: -56)
                .ignoresSafeArea()
        }
    }

    private var unsure: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            Image(systemName: "questionmark.circle").font(.system(size: 44)).foregroundStyle(Palette.caution)
            Text("Não deu para confirmar o depósito").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
            Text("A resposta não veio com certeza, e o que foi assinado pode já estar a caminho. Não monte de novo: enviar de novo usa os mesmos dados e não paga duas vezes. Confira na Atividade antes de qualquer outra operação.")
                .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs)
                .fixedSize(horizontal: false, vertical: true)
            if let unsureDetail {
                Text(unsureDetail).typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            PrimaryButton(title: String(localized: "Enviar de novo")) {
                guard let signed = unsureSigned, let plan, let quote else { return }
                Task { await transmit(signed, plan: plan, quote: quote) }
            }
            .padding(.top, Space.sm)
            TertiaryButton(title: String(localized: "Fechar e acompanhar na Atividade")) { onClose(true) }.frame(maxWidth: .infinity)
                .padding(.bottom, Space.xs)
        }
    }

    // MARK: Acoes

    private func makePlan() async {
        error = nil
        stage = .planning
        // A fria tambem: a mesma ponte, assinada no aparelho. So a de observar nao.
        guard let wallet = session.selectedWallet, wallet.signs,
              let account = wallet.account(intent.from.chain), let destination = wallet.account(intent.to.chain) else {
            error = String(localized: "Esta carteira não tem conta nas duas redes.")
            return
        }
        await NonceQueue.prune(session, wallet: wallet.id, chain: intent.from.chain, address: account.address)
        // A fila segurando: a revisao confere sozinha, de 5 em 5 segundos por ate um minuto, e segue quando a conta solta
        // (revisao de 08/12/2026, como o envio). Passado o minuto, o aviso fica na tela, que continua conferindo a cada 10
        // segundos e monta a ponte quando a conta soltar (`watchQueue`).
        if NonceQueue.blockedReason(session, wallet: wallet.id, chain: intent.from.chain, address: account.address, asset: sellAsset) != nil {
            checkingQueue = true
            let deadline = ContinuousClock.now + .seconds(60)
            while ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard stage == .planning, !Task.isCancelled else { break }
                await NonceQueue.prune(session, wallet: wallet.id, chain: intent.from.chain, address: account.address)
                if NonceQueue.blockedReason(session, wallet: wallet.id, chain: intent.from.chain, address: account.address, asset: sellAsset) == nil { break }
            }
            checkingQueue = false
        }
        guard !sellsInFlight(wallet: wallet.id, address: account.address) else {
            queueBlocked = true
            return
        }
        queueBlocked = false
        do {
            let options = try await BridgeEngine.shared.quotes(intent)
            guard !options.isEmpty else {
                error = String(localized: "A ponte não cotou esta rota agora. Tente de novo.")
                return
            }
            // A rota e o minimo sao os que o formulario mostrou: sem a rota na cotacao nova, ou com o minimo menor, a revisao
            // nao troca calada. Volta ao formulario, que cota de novo (pentest final, C2; a troca faz o mesmo com o minimo dela).
            // No Across o valor oscila alguns wei a cada pedido (`BridgeRequote`): a queda de poeira sai com o valor que a tela
            // mostrou; ate 5 bps, vale a cotacao nova, com o minimo novo em destaque nesta revisao; abaixo, recusa. CCTP: a taxa
            // da Circle que sobe ate 25% da taxa mostrada (ou ate 5 bps do minimo) vale, tambem com o minimo novo em destaque;
            // acima, recusa (`BridgeRequote.cctpFeeBandPercent`). Legacy Mesh: qualquer minimo menor recusa, como antes.
            let settled = options.first(where: { $0.route == item.route }).map { BridgeRequote.settle($0, shownMinimum: item.minimumShown) }
            guard let settled, let fresh = settled.quote else {
                error = String(localized: "A cotação mudou. Confira de novo.")
                return
            }
            loweredNotice = settled.loweredNotice
            // A fila e lida aqui, DEPOIS da espera automatica e da cotacao (revisao final de 08/12/2026, A1): a copia lida
            // antes da espera saia velha quando a poda tirava uma transacao descartada, e o plano saia com um buraco no nonce
            // (o approve e o deposito do CCTP nao tem prazo, e executariam tarde).
            let queue = NonceQueue.queue(session, wallet: wallet.id, chain: intent.from.chain, address: account.address)
            // A Escalibur Cold: a revisao nao promete o resgate do CCTP, que ela ainda nao assina (N3).
            let built = try await BridgeEngine.shared.plan(fresh, walletID: wallet.id, account: account, destination: destination, nonceQueue: queue,
                                                           coldSigner: wallet.isCold && !BridgeClaimFlow.coldSignsClaim)
            guard planMatches(built, quote: fresh) else {
                error = String(localized: "O plano montado não confere com a ponte pedida. Nada foi assinado.")
                return
            }
            quote = fresh
            plan = built
            stage = .review
        } catch {
            // A fila a frente da rede nao e apagada aqui: a poda de antes do plano ja tira, no prazo dela, a transacao que a rede
            // descartou. Apagar tudo numa leitura so (dois nos atrasados logo depois de uma confirmacao) fazia o plano seguinte reusar
            // o nonce de uma transacao viva, como a troca pela rota privada (auditoria 8, 14/11/2026).
            self.error = (error as? LocalizedError)?.errorDescription ?? String(localized: "Não foi possível montar agora. Tente de novo.")
        }
    }

    /// Uma transacao anterior desta conta que a rede ainda nao viu, ou com o ativo da ponte e ainda sem
    /// confirmar: o plano pularia o nonce dela, ou leria o saldo de antes dela (auditoria de 03/11/2026).
    /// Ler depois do `prune`. Mostra o motivo e devolve true.
    private func sellsInFlight(wallet: UUID, address: String) -> Bool {
        guard let reason = NonceQueue.blockedReason(session, wallet: wallet, chain: intent.from.chain, address: address, asset: sellAsset)
        else { return false }
        error = reason
        return true
    }

    /// Desta carteira e da rede de origem; sai exatamente o valor pedido; chega pelo
    /// menos o minimo mostrado, na rede de destino; e quem recebe e a propria conta.
    private func planMatches(_ plan: SigningPlan, quote: ValidatedBridgeQuote) -> Bool {
        guard let wallet = session.selectedWallet, plan.walletID == wallet.id, plan.chain.id == intent.from.chain.id,
              let sell = sellAsset, let receive = receiveAsset, quote.intent == intent else { return false }
        do {
            try PlanIntentCheck.bridge(plan.review, sell: sell, amount: intent.amount, from: intent.from.chain, receive: receive,
                                       minimumOut: quote.minimumReceived, to: intent.to.chain, owner: intent.recipientText)
            return true
        } catch {
            return false
        }
    }

    private var fiat: Double? {
        guard let sell = sellAsset, let price = sell.coingeckoID.flatMap({ portfolio.quotes[$0]?.price }) else { return item.fiat }
        return Fmt.double(intent.amount, decimals: sell.decimals) * price
    }

    /// O mesmo valor para a voz, so com a cotacao da fonte: a estimativa do formulario e o preco convertido na troca de
    /// moeda nao decidem se a voz e pedida (sem valor, ela e pedida).
    private var voiceFiat: Double? {
        guard let sell = sellAsset, sell.coingeckoID != nil, let price = portfolio.firmPrice(of: sell) else { return nil }
        return Fmt.double(intent.amount, decimals: sell.decimals) * price
    }

    private func confirm() async {
        guard let plan, let quote else { return }
        guard !plan.isExpired() else {
            await makePlan()
            error = String(localized: "Os dados da rede venceram. Confira de novo.")
            return
        }
        guard planMatches(plan, quote: quote) else { return }
        // O destino de novo ate a assinatura: a marca de outra chave que chegou depois da cotacao barra a ponte (rodada 2 da
        // auditoria 8), e so com a rede de destino lida (15/11/2026), como a cotacao.
        if let closed = destinationClosedReason(plan) {
            error = closed
            return
        }
        // Ate a assinatura: uma troca ou um envio deste ativo pode ter saido depois da revisao.
        if let account = session.selectedWallet?.account(intent.from.chain), sellsInFlight(wallet: plan.walletID, address: account.address) { return }
        // A carteira fria: o mesmo plano, as mesmas conferencias de antes, e quem confirma e o dono no aparelho.
        if signsOnCold {
            startCold(plan, quote: quote)
            return
        }
        guard await VoiceGate.shared.confirm(.send(fiat: voiceFiat), session: session) else { return }
        // O autoteste da assinatura antes da passphrase e do PIN, fora da thread principal: com um defeito do aparelho,
        // nada e pedido a toa (o Signer confere de novo antes de abrir o cofre; revisao da decima terceira passada).
        guard (try? await Offload.run({ SigningSelfTest.passed(for: plan) })) == true else {
            error = SigningSelfTest.Failure().errorDescription
            return
        }
        // Carteira com passphrase: a passphrase antes do Face ID ou do PIN, conferida dentro do assinador. Ela nunca fica
        // salva e sai zerada logo depois de assinar (pedido do dono, 05/11/2026; ver `PassphraseGate.sign`).
        let signed: [SignedTransaction]
        switch await PassphraseGate.shared.sign(plan, session: session, auth: auth, reason: plan.review.title) {
        case .signed(let result):
            signed = result
        case .cancelled:
            return
        case .waiting(let wait):
            self.error = wait
            return
        case .failed(let error):
            self.error = (error as? Signer.Failure) == .passphraseMismatch ? PassphraseGate.mismatchMessage
                : AuthCoordinator.refusalMessage(error) ?? (error as? LocalizedError)?.errorDescription ?? String(localized: "A ponte não saiu. Nada foi debitado.")
            stage = .review
            return
        }
        await transmit(signed, plan: plan, quote: quote)
    }

    /// Um pedido por transacao do plano (a autorizacao exata, o deposito), com a carteira do aparelho. O que volta e
    /// conferido contra o plano (`ColdOrderCheck`); antes de transmitir, o deposito tem de ainda entrar como foi revisto
    /// (`BridgeColdWindow`: o prazo do Across, a taxa do CCTP e da Legacy Mesh cotadas de novo). Com o lote EVM anunciado,
    /// a autorizacao e o deposito vao num toque so (formato-ponte.md, Lote).
    private func startCold(_ plan: SigningPlan, quote: ValidatedBridgeQuote) {
        guard let wallet = session.selectedWallet, wallet.id == plan.walletID else { return }
        guard ColdOrderBuilder.deviceKnows(plan.chain) else {
            error = String(localized: "A Escalibur Cold ainda não tem a rede \(plan.chain.name). Troque numa rede que o aparelho conhece. Nada foi assinado.")
            return
        }
        let orders: [ColdOrder]
        do {
            orders = try ColdOrderBuilder.build(plan, wallet: wallet.coldOrderWallet)
        } catch ColdOrderError.tooLarge {
            error = String(localized: "Esta ponte é grande demais para a Escalibur Cold guardar. Nada foi assinado.")
            return
        } catch {
            self.error = String(localized: "A Escalibur Cold ainda não assina esta operação. Nada foi assinado.")
            return
        }
        let assets = (sell: sellAsset, buy: receiveAsset)
        let summary = ColdTradeSummary.summary(plan: plan, orders: orders, assets: assets, passphrase: wallet.coldOrderWallet == .passphrase)
        let intent = self.intent
        let expired: @MainActor ([SignedTransaction]) async -> Bool = { _ in
            let fresh = try? await BridgeEngine.shared.quotes(intent)
            return BridgeColdWindow.expired(quote, fresh: fresh)
        }
        let onSigned: ([SignedTransaction]) -> Void = { signed in
            coldSign = nil
            // O destino de novo depois dos toques, como antes de assinar: a marca de outra chave ou a conferencia da rede de destino
            // podem ter mudado no meio. Os bytes assinados ficam aqui, sem sair.
            if let closed = destinationClosedReason(plan) {
                error = closed
                return
            }
            Task { await transmit(signed, plan: plan, quote: quote) }
        }
        let onClose: () -> Void = { coldSign = nil }
        let sequential = { ColdSignModel(plan: plan, orders: orders, summary: summary, wallet: wallet, expired: expired,
                                         stepTitles: ColdTradeSummary.stepTitles(plan: plan, assets: assets), onSigned: onSigned, onClose: onClose) }
        // Com o lote v2 anunciado (nas redes da CoW): a autorizacao e o deposito num toque so. O approve(0) do USDT da Ethereum
        // nao entra no lote, e entao vai tudo em sequencia.
        if ColdBatch.supported(by: wallet.coldBatchVersion), CoWProtocol.supports(plan.chain),
           let owner = (plan.transactions.first as? EVMTransaction)?.account,
           let batchPlan = ColdBatch.Plan(plan, account: owner, wallet: wallet.coldOrderWallet),
           let package = try? ColdBatch.package(batchPlan) {
            let model = ColdSignModel(plan: plan, orders: [], summary: summary, wallet: wallet, expired: expired,
                                      batch: ColdSignModel.Batch(package: package, plan: batchPlan), onSigned: onSigned, onClose: onClose)
            model.onBatchRefused = {
                coldSign = nil
                Task { @MainActor in coldSign = sequential() }
            }
            coldSign = model
            return
        }
        coldSign = sequential()
    }

    /// A conta de destino que nao recebe (outra chave no controle) ou ainda nao conferida na rede de destino. Pela carteira do
    /// plano, e nao pela escolhida agora (rodada 6). Antes de assinar e, na fria, de novo depois dos toques.
    private func destinationClosedReason(_ plan: SigningPlan) -> String? {
        guard let owner = session.metadata.wallets.first(where: { $0.id == plan.walletID }) else { return nil }
        if !owner.receives(on: intent.to.chain) {
            return owner.foreignControl(on: intent.to.chain)?.message ?? String(localized: "Esta conta na Tron é controlada por outra chave")
        }
        return owner.controlChecked(on: intent.to.chain) ? nil : String(localized: "Esta conta ainda não foi conferida nesta rede. Tente de novo em instantes.")
    }

    private func transmit(_ signed: [SignedTransaction], plan: SigningPlan, quote: ValidatedBridgeQuote) async {
        // Item 4 (auditoria de 17/12/2026): o envio em curso conta como trafego da carteira dele no intervalo da troca.
        let gapPass = WalletSwitchGap.shared.sending(session.metadata.wallets.first { $0.id == plan.walletID })
        defer { WalletSwitchGap.shared.ended(gapPass) }
        // Travou entre assinar e enviar: nada sai (ver o envio). Antes, a carteira sumida da sessao
        // travada fazia a ponte parar calada no meio. Destravado, o dono envia de novo.
        // A carteira do plano assinado, e nao a escolhida agora, como no Android (rodada 7 da auditoria 8).
        guard session.phase == .unlocked, let wallet = session.metadata.wallets.first(where: { $0.id == plan.walletID }),
              let account = wallet.account(intent.from.chain) else {
            error = WalletError.locked.errorDescription
            stage = unsureSigned == nil ? .review : .unsure
            return
        }
        // A marca de outra chave no destino que chegou entre a assinatura e o envio: nada sai (rodada 3 da auditoria 8). Pelo
        // `receives`, que tambem ve a marca propria da Tron (rodada 4).
        if unsureSigned == nil, !wallet.receives(on: intent.to.chain) {
            error = wallet.foreignControl(on: intent.to.chain)?.message ?? String(localized: "Esta conta na Tron é controlada por outra chave")
            stage = .review
            return
        }
        // Na Ethereum a ponte sai pela rota privada (protecao de MEV), e a poda espera mais por ela.
        // A gravacao da fila recusada: nada sai (B3, revisao final de 08/12/2026).
        guard NonceQueue.record(session, wallet: wallet.id, chain: intent.from.chain, address: account.address, plan: plan, signed: signed,
                                sells: sellAsset?.id, privately: intent.from.chain.evmChainID == 1) else {
            error = String(localized: "Não foi possível preparar o envio.")
            stage = unsureSigned == nil ? .review : .unsure
            return
        }
        // O registro da ponte ANTES de transmitir, pelo hash calculado aqui (como a fila de nonces): travar ou fechar o app no
        // meio do envio nao deixa um deposito que saiu sem acompanhamento. "Enviar de novo" usa os mesmos bytes e o mesmo
        // registro. O nonce do deposito vai junto, para a prova de que ele nunca saiu (`BridgeEngine.depositNeverLeft`).
        let firstAttempt = unsureSigned == nil
        guard let last = signed.last else { return }
        let local = last.id.lowercased()
        if !(session.metadata.bridges ?? []).contains(where: { $0.depositTxHash == local && $0.walletID == wallet.id }) {
            BridgeCenter.shared.add(BridgeRecord(quote: quote, walletID: wallet.id, depositTxHash: local,
                                                 depositNonce: (plan.transactions.last as? EVMTransaction)?.nonce,
                                                 approval: plan.transactions.count > 1), session: session)
        }
        stage = .sending
        do {
            VoiceGate.shared.noteSendTransmitted(session: session)
            let hash = try await BridgeEngine.shared.submit(signed, plan: plan)
            unsureSigned = nil
            if hash.lowercased() != local {
                // Nao acontece (o hash e o dos bytes assinados); se acontecer, o registro segue o que a rede devolveu.
                let saved = BridgeRecord(quote: quote, walletID: wallet.id, depositTxHash: hash, depositNonce: (plan.transactions.last as? EVMTransaction)?.nonce,
                                         approval: plan.transactions.count > 1)
                session.whenUnlocked { BridgeCenter.shared.add(saved, session: $0) }
            }
            record = session.metadata.bridges?.first { $0.depositTxHash == hash.lowercased() && $0.walletID == wallet.id }
            stage = .done
            portfolio.show(session.selectedWallet, session: session, force: true)
        } catch let nothing as BridgeNothingSent where firstAttempt {
            // Recusada com certeza na primeira transmissao: nada saiu. O registro e a fila desta assinatura saem, e a revisao
            // volta com o motivo. No "Enviar de novo" nao: a primeira transmissao pode ter entrado.
            if let saved = session.metadata.bridges?.first(where: { $0.depositTxHash == local && $0.walletID == wallet.id }) {
                BridgeCenter.shared.forget(saved.id, session: session, force: true)
            }
            for item in signed {
                NonceQueue.forget(session, wallet: wallet.id, chain: intent.from.chain, address: account.address, hash: item.id)
            }
            error = nothing.message
            stage = .review
        } catch {
            unsureSigned = signed
            unsureDetail = (error as? LocalizedError)?.errorDescription
            // O deposito pode ter saido: o registro gravado antes de transmitir segue, e a ponte e acompanhada igual. Se a rede
            // nunca viu a transacao, o acompanhamento so a da como "nao saiu" com prova, e o dono tira da lista.
            stage = .unsure
        }
    }
}

/// O andamento de uma ponte, lido de novo a cada 6 segundos enquanto esta na tela. Tudo
/// centralizado (pedido do dono, 27/10/2026): em curso, o cometa vai da moeda de origem a de
/// destino; chegou, a moeda de destino gira com o visto; sem entrega, a figura para com o
/// destino apagado.
struct BridgeProgressPanel: View {
    @Environment(AppSession.self) private var session
    let recordID: UUID
    /// Na lista: o "Tirar da lista" do registro terminado, que fecha o painel.
    var onRemoved: (() -> Void)? = nil
    @State private var claiming: ClaimItem?
    @State private var askingStop = false
    @State private var bridgeIsCCTP = false

    private struct ClaimItem: Identifiable { let id: UUID }

    private var record: BridgeRecord? { session.metadata.bridges?.first { $0.id == recordID } }

    /// O resgate do CCTP: a entrega da Circle falhou e a carteira aberta e a da ponte e assina no aparelho. A de observar nao;
    /// a Escalibur Cold ainda nao assina o resgate (re-auditoria de 19/12/2026, N3), e o botao so levaria a uma recusa.
    private func canClaim(_ record: BridgeRecord) -> Bool {
        guard case .needsClaim? = BridgeCenter.shared.progress[record.id], record.tracked, record.route.isCCTP,
              let wallet = session.selectedWallet, wallet.id == record.walletID, wallet.signs, let to = record.to,
              !wallet.isCold || BridgeClaimFlow.coldSignsClaim else { return false }
        return wallet.account(to.chain) != nil
    }

    /// A ponte e de uma Escalibur Cold (o texto do resgate, N3).
    private func isCold(_ record: BridgeRecord) -> Bool {
        session.metadata.wallets.first { $0.id == record.walletID }?.isCold == true
    }

    var body: some View {
        VStack(spacing: 0) {
            if let record {
                let text = BridgeText.status(record, BridgeCenter.shared.progress[record.id], cold: isCold(record))
                figure(record, done: text.done)
                Text(text.title).typeStyle(.title).foregroundStyle(Palette.ink)
                    .multilineTextAlignment(.center).padding(.top, Space.lg)
                Text(text.detail).typeStyle(.body).foregroundStyle(Palette.inkSoft)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.top, Space.xs)
                HStack(spacing: Space.lg) {
                    if let from = record.from, let url = from.chain.explorerURL(tx: record.depositTxHash) {
                        explorerLink(String(localized: "Depósito no \(from.chain.explorerName)"), url)
                    }
                    if record.state == .arrived, let to = record.to, let hash = record.settledTxHash, let url = to.chain.explorerURL(tx: hash) {
                        explorerLink(String(localized: "Entrega no \(to.chain.explorerName)"), url)
                    }
                }
                .padding(.top, Space.md)
                if canClaim(record), let to = record.to {
                    PrimaryButton(title: String(localized: "Resgatar na \(to.chain.name)")) { claiming = ClaimItem(id: record.id) }
                        .padding(.top, Space.lg)
                        .accessibilityIdentifier("ponte-resgatar")
                }
                if let onRemoved, record.removable {
                    TertiaryButton(title: String(localized: "Tirar da lista")) {
                        BridgeCenter.shared.forget(record.id, session: session)
                        onRemoved()
                    }
                    .padding(.top, Space.md)
                    .accessibilityIdentifier("ponte-tirar-da-lista")
                }
                // A ponte que nao fecha sozinha (sem confirmacao do deposito, ou a cunhagem sem conferir): so com a confirmacao do
                // dono, que diz que o acompanhamento para (auditoria de 19/12/2026, L8). Nunca sai sozinha, e o registro fica, parado
                // (re-auditoria, N2).
                if onRemoved != nil, record.tracked, BridgeEngine.stopsWithConfirmation(BridgeCenter.shared.progress[record.id]) {
                    TertiaryButton(title: String(localized: "Parar de acompanhar")) {
                        bridgeIsCCTP = record.route.isCCTP
                        askingStop = true
                    }
                    .padding(.top, Space.md)
                    .accessibilityIdentifier("ponte-parar-de-acompanhar")
                }
                if record.stopped {
                    PrimaryButton(title: String(localized: "Voltar a acompanhar")) {
                        BridgeCenter.shared.resume(record.id, session: session)
                    }
                    .padding(.top, Space.lg)
                    .accessibilityIdentifier("ponte-voltar-a-acompanhar")
                }
            }
        }
        .frame(maxWidth: .infinity)
        .confirmationDialog(String(localized: "Parar de acompanhar esta ponte?"), isPresented: $askingStop, titleVisibility: .visible) {
            Button(String(localized: "Parar de acompanhar"), role: .destructive) {
                BridgeCenter.shared.stop(recordID, session: session)
                onRemoved?()
            }
        } message: {
            // No CCTP, o resgate sai deste registro: o texto diz para nao parar sem o USDC na conta (N2b).
            Text(bridgeIsCCTP ? BridgeText.stopCCTP : BridgeText.stopOther)
        }
        .fullScreenCover(item: $claiming) { item in
            BridgeClaimFlow(recordID: item.id) { claiming = nil }
        }
        .task(id: "\(recordID.uuidString)|\(record?.stoppedAt == nil)") {
            // A tela do andamento aberta: a busca da cunhagem do CCTP nao espera o intervalo dela (N4).
            BridgeEngine.shared.searchMintSoon(recordID)
            while !Task.isCancelled, record?.tracked == true {
                await BridgeCenter.shared.refresh(session: session)
                try? await Task.sleep(for: .seconds(6))
            }
        }
    }

    @ViewBuilder
    private func figure(_ record: BridgeRecord, done: Bool) -> some View {
        let sell = record.from.flatMap { record.asset.asset(on: $0) }
        let buy = record.to.flatMap { record.asset.asset(on: $0) }
        if record.state == .arrived {
            CoinFlipBadge(asset: buy)
        } else {
            SwapProcessingIndicator(sell: sell, buy: buy, cancelling: done, still: done)
        }
    }

    private func explorerLink(_ title: String, _ url: URL) -> some View {
        Link(destination: url) {
            HStack(spacing: 4) {
                Text(title)
                Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .semibold))
            }
        }
        .typeStyle(.note).foregroundStyle(Palette.ink)
    }
}

/// O resgate de uma ponte do CCTP cuja entrega a Circle deu como falha (docs/seguranca.md, 4.12): uma transacao na rede de
/// destino, `receiveMessage(mensagem, attestation)` no MessageTransmitterV2 da lista do app, assinada pelo dono como qualquer
/// outra (autoteste, passphrase, PIN ou Face ID; na fria, no aparelho). Tudo o que ela leva e conferido pelo motor
/// (`BridgeEngine.planClaim`): a mensagem e a da queima gravada e so cunha para a conta do dono, o nonce dela ainda nao foi
/// usado, o contrato e o compilado, ha gas, e a simulacao em duas fontes cunha o valor da mensagem para o dono. A chegada e a
/// do acompanhamento de sempre.
struct BridgeClaimFlow: View {
    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    let recordID: UUID
    let onClose: () -> Void

    enum Stage { case planning, review, sending, sent, unsure }
    @State private var stage: Stage = .planning
    @State private var claim: BridgeClaim?
    @State private var error: String?
    @State private var working = false
    @State private var coldSign: ColdSignModel?

    private var record: BridgeRecord? { session.metadata.bridges?.first { $0.id == recordID } }
    private var wallet: WalletMeta? { record.flatMap { saved in session.metadata.wallets.first { $0.id == saved.walletID } } }
    private var signsOnCold: Bool { wallet?.isCold == true }
    private var receiveAsset: Asset? { record.flatMap { saved in saved.to.flatMap { saved.asset.asset(on: $0) } } }
    /// O resgate na Escalibur Cold. Desligado ate o que o aparelho mostra para o `receiveMessage` ser conferido nele. Ao ligar:
    /// o `ColdSignModel` precisa de um `expired:` que leia de novo o nonce da mensagem, porque o `submitClaim` recusa o plano de
    /// mais de 60 s (`SigningPlan.lifetime`), e a fria leva mais que isso.
    static let coldSignsClaim = false

    var body: some View {
        NavigationStack {
            Group {
                switch stage {
                case .planning: planning
                case .review: review
                case .sending: sending
                case .sent: sent
                case .unsure: unsure
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.md)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Palette.void.ignoresSafeArea())
            .toolbar {
                if stage != .sending {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { onClose() } label: {
                            Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                        }
                        .accessibilityLabel("Fechar")
                    }
                }
            }
        }
        .interactiveDismissDisabled()
        .fullScreenCover(item: $coldSign) { sign in ColdSignFlow(model: sign) }
        .task { await makePlan() }
    }

    private var planning: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            if let error {
                Text("O resgate não foi montado").typeStyle(.title).foregroundStyle(Palette.ink)
                Banner(kind: .failure, title: error)
                Spacer()
                PrimaryButton(title: String(localized: "Tentar de novo")) { Task { await makePlan() } }
                    .padding(.bottom, Space.xs)
            } else {
                Spacer()
                ProgressView().tint(Palette.accent).frame(maxWidth: .infinity)
                Text("Lendo a mensagem da Circle, conferindo com a sua ponte e simulando o resgate antes de mostrar.")
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                    .frame(maxWidth: .infinity).multilineTextAlignment(.center)
                    .padding(.top, Space.lg)
                Spacer()
            }
        }
    }

    private var review: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let plan = claim?.plan {
                    Text(plan.review.title).typeStyle(.title).foregroundStyle(Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    PlanVerbatimPlate(review: plan.review, collapsible: true).padding(.top, Space.lg)
                    PlanDetailLines(review: plan.review, extra: [(String(localized: "Carteira"), wallet?.name ?? "")])
                        .padding(.top, Space.lg)
                    ForEach(Array(plan.review.warnings.filter(\.shownInReview).enumerated()), id: \.offset) { _, warning in
                        Banner(kind: .caution, title: PlanWarningText.text(warning, chain: plan.chain)).padding(.top, Space.sm)
                    }
                }
                if signsOnCold { ColdSignerCard(trade: true).padding(.top, Space.lg) }
                if let error { Banner(kind: .failure, title: error).padding(.top, Space.md) }
            }
            .padding(.bottom, Space.lg)
        }
        .safeAreaInset(edge: .bottom) {
            PrimaryButton(title: signsOnCold ? String(localized: "Continuar na Escalibur Cold") : String(localized: "Assinar o resgate"),
                          enabled: !working) {
                Task { await confirm() }
            }
            .padding(.top, Space.sm)
            .padding(.bottom, Space.xs)
            .background(Palette.void)
        }
    }

    private var sending: some View {
        VStack(spacing: Space.md) {
            Spacer()
            ProgressView().tint(Palette.accent)
            Text("Enviando o resgate").typeStyle(.title).foregroundStyle(Palette.ink)
            Text("Não feche o app até terminar.").typeStyle(.body).foregroundStyle(Palette.inkSoft).multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var sent: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            Image(systemName: "checkmark.circle").font(.system(size: 44)).foregroundStyle(Palette.up)
            Text("O resgate foi enviado. A chegada é conferida na rede de destino.")
                .typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md).fixedSize(horizontal: false, vertical: true)
            Spacer()
            PrimaryButton(title: String(localized: "Concluir")) { onClose() }.padding(.bottom, Space.xs)
        }
    }

    private var unsure: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            Image(systemName: "questionmark.circle").font(.system(size: 44)).foregroundStyle(Palette.caution)
            Text("Não deu para confirmar o resgate").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
            Text("A resposta não veio com certeza, e o resgate pode já estar a caminho. A tela da ponte confere a chegada; se ele não entrou, o resgate volta a aparecer lá.")
                .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs).fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(error).typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            PrimaryButton(title: String(localized: "Concluir")) { onClose() }.padding(.bottom, Space.xs)
        }
    }

    // MARK: Acoes

    private func makePlan() async {
        error = nil
        claim = nil
        stage = .planning
        // So a carteira da ponte, aberta agora e que assina: a de observar nao resgata.
        guard let record, let to = record.to, let wallet, wallet.signs, session.selectedWallet?.id == wallet.id,
              let account = wallet.account(to.chain) else {
            error = String(localized: "Esta carteira não assina o resgate desta ponte.")
            return
        }
        // A Escalibur Cold: o que o aparelho mostra para este `receiveMessage` ainda nao foi conferido no aparelho, e nada e
        // assinado as cegas. Ate la, o resgate na fria e recusado (decisao de seguranca de 19/12/2026); o USDC queimado segue
        // resgatavel, so para a conta do dono. Para ligar de novo: `Self.coldSignsClaim`.
        if signsOnCold, !Self.coldSignsClaim {
            error = String(localized: "A Escalibur Cold ainda não assina esta operação. Nada foi assinado.")
            return
        }
        await NonceQueue.prune(session, wallet: wallet.id, chain: to.chain, address: account.address)
        // Pela moeda da rede (o gas): qualquer transacao desta conta ainda sem confirmar segura, inclusive o resgate anterior (L2).
        if let reason = NonceQueue.blockedReason(session, wallet: wallet.id, chain: to.chain, address: account.address, asset: .native(to.chain)) {
            error = reason
            return
        }
        do {
            let queue = NonceQueue.queue(session, wallet: wallet.id, chain: to.chain, address: account.address)
            let built = try await BridgeEngine.shared.planClaim(record, walletID: wallet.id, account: account, nonceQueue: queue)
            guard planMatches(built) else {
                error = String(localized: "O resgate montado não confere com a sua ponte. Nada foi assinado.")
                return
            }
            claim = built
            stage = .review
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? String(localized: "Não foi possível montar o resgate agora. Nada foi assinado.")
            // Ja cunhado, por exemplo: o acompanhamento le de novo e assenta a ponte.
            await BridgeCenter.shared.refresh(session: session)
        }
    }

    /// Antes de mostrar e de novo antes de assinar: o plano e o desta ponte, desta carteira, com esta mensagem.
    private func planMatches(_ built: BridgeClaim) -> Bool {
        guard let record, let wallet, built.recordID == record.id, built.plan.walletID == wallet.id, record.walletID == wallet.id else { return false }
        return CCTPClaimPlanner.matches(built.plan, record: record, messageBytes: built.messageBytes, attestation: built.attestation, walletID: wallet.id)
    }

    private func confirm() async {
        guard let claim, !working else { return }
        // O toque duplo nao assina duas vezes: marcado antes de qualquer espera.
        working = true
        defer { working = false }
        error = nil
        let plan = claim.plan
        guard !plan.isExpired() else {
            await makePlan()
            error = String(localized: "Os dados da rede venceram. Confira de novo.")
            return
        }
        guard planMatches(claim), session.selectedWallet?.id == plan.walletID else {
            error = String(localized: "O resgate montado não confere com a sua ponte. Nada foi assinado.")
            return
        }
        if signsOnCold {
            guard Self.coldSignsClaim else {
                error = String(localized: "A Escalibur Cold ainda não assina esta operação. Nada foi assinado.")
                return
            }
            startCold(claim)
            return
        }
        guard (try? await Offload.run({ SigningSelfTest.passed(for: plan) })) == true else {
            error = SigningSelfTest.Failure().errorDescription
            return
        }
        let signed: [SignedTransaction]
        switch await PassphraseGate.shared.sign(plan, session: session, auth: auth, reason: plan.review.title) {
        case .signed(let result):
            signed = result
        case .cancelled:
            return
        case .waiting(let wait):
            error = wait
            return
        case .failed(let failure):
            error = (failure as? Signer.Failure) == .passphraseMismatch ? PassphraseGate.mismatchMessage
                : AuthCoordinator.refusalMessage(failure) ?? (failure as? LocalizedError)?.errorDescription
                ?? String(localized: "O resgate não saiu. Nada foi enviado.")
            return
        }
        await transmit(signed, claim: claim)
    }

    /// A fria: um pedido so (a transacao do resgate), conferido contra o plano no retorno (`ColdOrderCheck`), como a ponte.
    private func startCold(_ claim: BridgeClaim) {
        let plan = claim.plan
        guard let wallet, wallet.id == plan.walletID else { return }
        guard ColdOrderBuilder.deviceKnows(plan.chain) else {
            error = String(localized: "A Escalibur Cold ainda não assina esta operação. Nada foi assinado.")
            return
        }
        let orders: [ColdOrder]
        do {
            orders = try ColdOrderBuilder.build(plan, wallet: wallet.coldOrderWallet)
        } catch {
            self.error = String(localized: "A Escalibur Cold ainda não assina esta operação. Nada foi assinado.")
            return
        }
        let assets: (sell: Asset?, buy: Asset?) = (nil, receiveAsset)
        let summary = ColdTradeSummary.summary(plan: plan, orders: orders, assets: assets, passphrase: wallet.coldOrderWallet == .passphrase)
        coldSign = ColdSignModel(plan: plan, orders: orders, summary: summary, wallet: wallet,
                                 stepTitles: ColdTradeSummary.stepTitles(plan: plan, assets: assets),
                                 onSigned: { signed in
                                     coldSign = nil
                                     Task { await transmit(signed, claim: claim) }
                                 },
                                 onClose: { coldSign = nil })
    }

    private func transmit(_ signed: [SignedTransaction], claim: BridgeClaim) async {
        let plan = claim.plan
        let gapPass = WalletSwitchGap.shared.sending(session.metadata.wallets.first { $0.id == plan.walletID })
        defer { WalletSwitchGap.shared.ended(gapPass) }
        // Travou entre assinar e enviar: nada sai, como na ponte.
        guard session.phase == .unlocked, let record, let to = record.to, let wallet, wallet.id == plan.walletID,
              let account = wallet.account(to.chain), let hash = signed.last?.id else {
            error = WalletError.locked.errorDescription
            return
        }
        // Na fila de nonces e no registro da ponte ANTES de transmitir: a transmissao sem resposta pode ter chegado a rede.
        guard NonceQueue.record(session, wallet: wallet.id, chain: to.chain, address: account.address, plan: plan, signed: signed,
                                privately: to.chain.evmChainID == 1) else {
            error = String(localized: "Não foi possível preparar o envio.")
            return
        }
        // A marca que nao foi gravada: nada sai, e a fila desta assinatura sai (L5).
        guard BridgeCenter.shared.markClaim(record.id, hash: hash, session: session) else {
            NonceQueue.forget(session, wallet: wallet.id, chain: to.chain, address: account.address, hash: hash)
            error = String(localized: "Não foi possível preparar o envio.")
            return
        }
        stage = .sending
        do {
            _ = try await BridgeEngine.shared.submitClaim(signed, claim: claim, record: record)
            stage = .sent
        } catch let nothing as BridgeNothingSent {
            // Recusado com certeza: nada saiu. A marca e a fila saem, e a tela volta ao comeco, com o motivo.
            NonceQueue.forget(session, wallet: wallet.id, chain: to.chain, address: account.address, hash: hash)
            BridgeCenter.shared.markClaim(record.id, hash: nil, session: session)
            self.claim = nil
            error = nothing.message
            stage = .planning
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription
            stage = .unsure
        }
    }
}
