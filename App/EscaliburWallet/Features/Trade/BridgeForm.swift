import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import SwiftUI

/// O estado da ponte na tela de Trocar: redes, moeda, valor e as opcoes cotadas.
@MainActor
@Observable
final class BridgeFormModel {
    var from: Chain = .base
    var to: Chain = .arbitrum
    var asset: BridgeAsset = .usdc
    var amountText = ""
    var route: BridgeRoute = .cctpFast
    var options: [ValidatedBridgeQuote] = []
    /// A rede de destino ja conferida na rede nesta escolha (carteira e rede), para a outra chave no controle (rodada 2 da
    /// auditoria 8): a ponte e uma hora de deposito, como abrir o Receber.
    var checkedDestination: String?
    var quoting = false
    var error: String?
    /// A carteira para a qual a ponte ja abriu escolhida (`BridgeSuggestion`). Uma vez por carteira,
    /// e nunca depois que a pessoa mexeu na rede ou na moeda.
    var suggestedFor: UUID?
    var manual = false
    /// "Tentar de novo" depois de uma cotacao que falhou: muda a chave da cotacao, que cota de novo.
    var retry = 0

    var assets: [BridgeAsset] { BridgeEngine.assets(from: from, to: to) }
    var fromBridge: BridgeChain? { BridgeAllowlist.chain(from) }
    var toBridge: BridgeChain? { BridgeAllowlist.chain(to) }
    var sellAsset: Asset? { fromBridge.flatMap { asset.asset(on: $0) } }
    var receiveAsset: Asset? { toBridge.flatMap { asset.asset(on: $0) } }
    /// As casas do que sai e do que chega: o USDC e o USDT da BNB tem 18, os outros 6.
    var sellDecimals: Int { fromBridge.map { asset.decimals(on: $0) } ?? 18 }
    var receiveDecimals: Int { toBridge.map { asset.decimals(on: $0) } ?? 18 }

    /// O valor pelo leitor unico do app (`Fmt.parseAmount`), como a troca e o envio: no Brasil "1.000" e mil (antes, aqui,
    /// valia 1) e "1.5" e recusado (pentest final de 07/12/2026). Campo vazio: sem valor.
    var amount: BigUInt? {
        guard !amountText.allSatisfy({ $0 == " " }) else { return nil }
        return Fmt.parseAmount(amountText, decimals: sellDecimals)
    }

    /// A opcao escolhida, ou a primeira cotada.
    var selected: ValidatedBridgeQuote? { options.first { $0.route == route } ?? options.first }

    /// A escolha automatica, quando os saldos da carteira chegam.
    func suggest(_ pick: BridgeSuggestion.Pick) {
        guard pick.from != from || pick.to != to || pick.asset != asset else { return }
        from = pick.from
        to = pick.to
        asset = pick.asset
        amountText = ""
        changed()
    }

    func setFrom(_ chain: Chain) {
        manual = true
        if chain.id == to.id { to = from }
        from = chain
        // A Tron so recebe USDT, e so da Ethereum e da Arbitrum: de outra origem, o destino
        // volta a uma rede EVM.
        if to == .tron, !BridgeEngine.assets(from: chain, to: .tron).contains(.usdt) { to = chain == .arbitrum ? .base : .arbitrum }
        changed()
    }

    func setTo(_ chain: Chain) {
        manual = true
        if chain.id == from.id { from = to }
        to = chain
        // Para a Tron (pedido do dono, 17/10/2026): USDT, saindo da Ethereum ou da Arbitrum.
        if chain == .tron {
            if !BridgeEngine.assets(from: from, to: .tron).contains(.usdt) { from = .ethereum }
            asset = .usdt
        }
        changed()
    }

    /// A Tron nunca e origem: com ela num dos lados, inverter nao faz sentido.
    var canSwap: Bool { from != .tron && to != .tron }

    func swapNetworks() {
        guard canSwap else { return }
        manual = true
        (from, to) = (to, from)
        changed()
    }

    func changed() {
        if !assets.contains(asset) { asset = assets.first ?? .usdc }
        options = []
        error = nil
    }
}

/// O saldo que a ponte pode levar: o disponivel (sem a reserva da rede) menos o que ainda falta vender nas ordens abertas
/// do ativo, a mesma conta do "livre" da troca (`TradeView.free`).
@MainActor
enum BridgeBalance {
    static func held(_ asset: Asset?, on chain: Chain, portfolio: Portfolio) -> Holding? {
        guard let asset else { return nil }
        return portfolio.balance(chain)?.holdings.first { $0.asset.id == asset.id }
    }

    /// `wallet`: a carteira da tela; so as ordens dela contam (14/12/2026).
    static func free(_ asset: Asset?, on chain: Chain, portfolio: Portfolio, wallet: UUID?) -> BigUInt {
        guard let asset, let held = held(asset, on: chain, portfolio: portfolio) else { return 0 }
        return portfolio.available(held).subtractingReportingUnderflow(OpenOrdersBook.shared.lockedSell(asset, wallet: wallet)) ?? BigUInt()
    }
}

/// A ponte: levar a mesma moeda da sua conta numa rede para a sua conta em outra.
struct BridgeForm: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    @Bindable var model: BridgeFormModel
    @State private var pickingAsset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            networks
            VStack(spacing: 4) {
                AmountBox(title: String(localized: "Você envia"), asset: model.sellAsset, amount: typedAmount, balance: balanceText, balanceUpdating: balanceUpdating,
                          fiat: fiatText(model.amount, decimals: model.sellDecimals), editable: true, over: over,
                          onPick: { pickingAsset = true }, onFraction: fractionAction)
                AmountBox(title: String(localized: "Chega na \(model.to.name)"), asset: model.receiveAsset, amount: .constant(receiveText), balance: nil,
                          fiat: fiatText(model.selected?.minimumReceived, decimals: model.receiveDecimals), editable: false, over: false,
                          loading: model.quoting && model.options.isEmpty && model.amount != nil,
                          onPick: { pickingAsset = true }, onFraction: nil)
            }
            .padding(.top, Space.md)
            if model.asset == .usdc, model.options.count > 1 {
                Segmented(options: model.options.map { ($0.route, $0.route == .cctpFast ? String(localized: "Rápida") : String(localized: "Padrão")) }, selection: $model.route)
                    .padding(.top, Space.md)
            }
            details.padding(.top, Space.lg)
            BridgeList().padding(.top, Space.lg)
        }
        // A folha "Remover contrato desta conta" do aviso de delegacao fica aqui, e nao no botao que some com a marca (A5).
        .removeDelegationHost()
        .sheet(isPresented: $pickingAsset) {
            BridgeAssetSheet(model: model) { asset in
                model.manual = true
                model.asset = asset
                model.amountText = ""
                model.changed()
                pickingAsset = false
            }
        }
        .task(id: suggestionKey) { suggest() }
        .task(id: quoteKey) { await refresh() }
        .task { await BridgeCenter.shared.refresh(session: session) }
        #if DEBUG
        .onAppear {
            if DebugDemo.screen == "ponte", model.amountText.isEmpty { model.amountText = "250" }
            if DebugDemo.screen == "ponte-tron", model.amountText.isEmpty {
                model.setFrom(.ethereum)
                model.setTo(.tron)
                model.amountText = "1000"
            }
        }
        #endif
    }

    /// O valor digitado conta como escolha do dono ja na primeira tecla: a sugestao automatica, que chega com os saldos, nao
    /// apaga o que ele digitou (antes so a rede e a moeda marcavam).
    private var typedAmount: Binding<String> {
        Binding(get: { model.amountText }, set: { text in
            model.manual = true
            model.amountText = text
        })
    }

    /// A carteira e a leitura de saldos: a escolha espera os saldos chegarem.
    private var suggestionKey: String {
        "\(session.selectedWallet?.id.uuidString ?? "")|\(portfolio.lastUpdated?.timeIntervalSinceReferenceDate ?? 0)"
    }

    /// A stablecoin que a carteira mais tem, da rede com mais para a segunda (pedido do dono, 27/10/2026).
    private func suggest() {
        guard let wallet = session.selectedWallet, model.suggestedFor != wallet.id else { return }
        if model.suggestedFor != nil { model.manual = false }
        guard !model.manual else { model.suggestedFor = wallet.id; return }
        let holdings = portfolio.balances.values.flatMap(\.holdings)
        guard !holdings.isEmpty else { return }
        model.suggestedFor = wallet.id
        if let pick = BridgeSuggestion.pick(holdings: holdings, currentTo: model.to) { model.suggest(pick) }
    }

    /// As redes na mesma ordem da troca (pedido do dono, 15/10/2026).
    private var bridgeChains: [Chain] { Chain.all.filter { BridgeEngine.chains.contains($0) } }
    /// No destino, tambem a Tron (so USDT, pela Tether).
    private var destinationChains: [Chain] { Chain.all.filter { BridgeEngine.destinations.contains($0) } }

    /// De e Para em colunas de largura igual: o botao de inverter fica parado no meio,
    /// qualquer que seja o nome da rede (pedido do dono, 15/10/2026). Alinhado por baixo: o
    /// botao, da altura do seletor, fica no meio dos seletores, e nao no meio de rotulo e
    /// seletor (pedido do dono, 16/10/2026).
    private var networks: some View {
        HStack(alignment: .bottom, spacing: Space.xs) {
            VStack(alignment: .leading, spacing: 4) {
                Text("De").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                NetworkMenu(chains: bridgeChains, selected: model.from) { model.setFrom($0) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { withAnimation(Motion.flip) { model.swapNetworks() } } label: {
                Image(systemName: "arrow.left.arrow.right").font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(model.canSwap ? Palette.ink : Palette.inkDead)
                    .frame(width: 36, height: 36).background(Circle().fill(Palette.rail))
            }
            .disabled(!model.canSwap)
            .accessibilityLabel("Inverter redes")
            VStack(alignment: .trailing, spacing: 4) {
                Text("Para").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                NetworkMenu(chains: destinationChains, selected: model.to) { model.setTo($0) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    @ViewBuilder
    private var details: some View {
        if let quote = model.selected {
            VStack(alignment: .leading, spacing: Space.xs) {
                let bridgeFee = Fmt.crypto(quote.bridgeFee, decimals: model.sellDecimals, symbol: model.asset.symbol, style: .full)
                if quote.route == .usdt0 {
                    routeLine("USDT0", String(localized: "Pela USDT0 da própria Tether: o contrato dela entrega o mesmo valor em USDT na Tron (TRC-20)"))
                    line(String(localized: "Taxa da Tether: \(bridgeFee)"))
                    let delivery = Fmt.crypto(quote.messageFee, decimals: model.from.nativeDecimals, symbol: model.from.nativeSymbol, style: .full)
                    line(String(localized: "Taxa de entrega na Tron: \(delivery), paga aqui. Você não precisa de TRX"))
                } else {
                    routeLine(quote.route.isCCTP ? "Circle" : "Across",
                              quote.route.isCCTP ? String(localized: "Pelo CCTP da Circle: queima aqui e a própria Circle cunha o mesmo USDC na \(model.to.name)")
                                                 : String(localized: "Pelo Across: um relayer entrega na \(model.to.name) em segundos"))
                    line(quote.route.isCCTP ? String(localized: "Taxa da ponte, no máximo: \(bridgeFee)") : String(localized: "Taxa da ponte: \(bridgeFee)"))
                }
                line(String(localized: "Tempo: \(timeText(quote))"))
                line(model.to == .tron ? String(localized: "Vai para a sua própria conta na Tron, desta mesma carteira")
                                       : String(localized: "Vai para a sua própria conta na \(model.to.name), o mesmo endereço"))
                if model.from == .bnb || model.to == .bnb {
                    line(String(localized: "Na BNB, o \(model.asset.symbol) é o da Binance (Binance-Peg): vale enquanto a Binance mantiver o lastro"))
                }
                line(String(localized: "Sem taxa da Escalibur"))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let error = model.error {
            // c-221 (pedido do dono): o aviso neutro da cotacao (a que falhou, o abaixo do minimo) sem fundo nem borda.
            Banner(kind: .neutral, title: error).flatStyle()
            // A cotacao que falhou cota de novo por aqui, sem precisar mexer no valor.
            TertiaryButton(title: String(localized: "Tentar de novo")) { model.retry += 1 }
                .accessibilityIdentifier("ponte-cotar-de-novo")
            // A conta de destino com contrato instalado (EIP-7702): tirar o contrato, na rede em que ele foi visto (08/12/2026).
            if let wallet = session.selectedWallet, wallet.foreignControl(on: model.to) != nil {
                RemoveDelegationButton(wallet: wallet, chain: wallet.foreignControlOrigin(on: model.to) ?? model.to).padding(.top, Space.xs)
            }
        } else {
            Text(model.from == .bnb || model.to == .bnb
                 ? "Leva a moeda para a sua conta em outra rede, pelo Across. Na BNB, o USDC, o USDT e o ETH são os da Binance (Binance-Peg): valem enquanto a Binance mantiver o lastro, e não são os da Circle nem os da Tether. Sem taxa da Escalibur."
                 : "Leva a mesma moeda para a sua conta em outra rede. USDC pelo CCTP da própria Circle; ETH e USDT pelo Across; USDT para a Tron pela USDT0 da própria Tether. Sem taxa da Escalibur.")
                .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func line(_ text: String) -> some View {
        Text(text).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
    }

    /// A linha de por onde vai, com o logo de quem leva (Circle, Across ou a USDT0 da Tether).
    private func routeLine(_ provider: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
            ProviderLogo(name: provider, size: 18).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            line(text)
        }
    }

    private func timeText(_ quote: ValidatedBridgeQuote) -> String {
        switch quote.route {
        case .cctpFast: return String(localized: "menos de 1 minuto")
        // Pela rede de origem, da tabela da Circle: na Linea sao horas (`CCTPStandardTime`).
        case .cctpStandard: return String(localized: "\(CCTPStandardTime.of(quote.intent.from.chain).text) (sem taxa do protocolo)")
        case .across: return quote.estimatedSeconds < 120 ? String(localized: "segundos") : String(localized: "uns \(quote.estimatedSeconds / 60) minutos")
        case .usdt0: return String(localized: "uns minutos")
        }
    }

    private var receiveText: String {
        guard let quote = model.selected else { return "" }
        return Fmt.plainDecimal(quote.minimumReceived, decimals: model.receiveDecimals)
    }

    // MARK: Saldo

    /// O que da para levar: o livre, como na troca (`BridgeBalance.free`). Antes era o saldo cru, e o "Max" levava o que
    /// estava preso em ordens abertas (pentest final de 07/12/2026).
    private var holding: BigUInt { BridgeBalance.free(model.sellAsset, on: model.from, portfolio: portfolio, wallet: session.selectedWallet?.id) }

    private var over: Bool { (model.amount ?? 0) > holding }

    private var balanceText: String? {
        guard let asset = model.sellAsset else { return nil }
        let amount = Fmt.crypto(holding, decimals: asset.decimals, symbol: asset.symbol, style: .list)
        // Os mesmos textos da troca: o que esta em ordens abertas ou na reserva da rede nao e saldo para levar.
        let text: String
        if !OpenOrdersBook.shared.lockedSell(asset, wallet: session.selectedWallet?.id).isZero {
            text = String(localized: "Livre \(amount), o resto em ordens")
        } else if let held = BridgeBalance.held(asset, on: model.from, portfolio: portfolio), held.amount > portfolio.available(held) {
            text = String(localized: "Disponível \(amount)")
        } else {
            text = String(localized: "Saldo \(amount)")
        }
        return text
    }

    /// Antes da primeira leitura das ordens desta carteira (a da tela de troca, `readOrdersIfNeeded`), como na troca: o
    /// indicador girando na linha do saldo, no lugar do texto (pedido do dono, 14/12/2026).
    ///
    /// Pentest de 15/12/2026, D4: tambem enquanto a ultima leitura das ordens da rede de saida falhou (ate
    /// `OpenOrdersBook.unreadGrace`), em vez de tratar o preso nela como zero.
    private var balanceUpdating: Bool {
        model.sellAsset != nil && OpenOrdersBook.shared.ordersPending(for: session.selectedWallet?.id, chainID: model.from.id)
    }

    private var fractionAction: ((Double) -> Void)? {
        guard !holding.isZero else { return nil }
        return { fraction in
            // A fracao arredondada, como na troca: 0,29 * 100 em ponto flutuante da 28,999..., e truncada virava 28%.
            var part = fraction >= 1 ? holding : holding * BigUInt(UInt64((fraction * 100).rounded())) / BigUInt(100)
            // ETH nativo: deixa o gas do deposito na conta (na BNB o ETH e token, e o gas e BNB).
            if let from = model.fromBridge, model.asset.isNativeInput(on: from), fraction >= 1 {
                let reserve = BigUInt(decimal: model.from == .ethereum ? "5000000000000000" : "300000000000000")!
                part = part > reserve ? part - reserve : 0
            }
            model.manual = true
            model.amountText = Fmt.plainDecimal(part, decimals: model.sellDecimals)
        }
    }

    /// O valor na moeda do app, com as casas do lado do valor: o que chega na BNB tem 18,
    /// o que sai da Base 6 (revisao da ponte BNB, B3).
    private func fiatText(_ amount: BigUInt?, decimals: Int) -> String? {
        guard let amount, let asset = model.sellAsset, let price = asset.coingeckoID.flatMap({ portfolio.quotes[$0]?.price }) else { return nil }
        return String(localized: "≈ \(Fmt.fiat(Fmt.double(amount, decimals: decimals) * price, session.currency))")
    }

    // MARK: Cotacao

    private var quoteKey: String { "\(model.from.id)|\(model.to.id)|\(model.asset.rawValue)|\(model.amountText)|\(model.retry)" }

    private func refresh() async {
        model.options = []
        model.error = nil
        // A fria tambem cota e faz a ponte (o aparelho assina); so a de observar nao.
        guard let chosen = session.selectedWallet, chosen.signs, let amount = model.amount, !amount.isZero else { return }
        // A digitacao do valor assenta antes de qualquer consulta: a conferencia do destino saia a cada tecla (rodada 3).
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        // O destino conferido na rede uma vez por escolha, antes da primeira cotacao (rodada 2 da auditoria 8); a marca que
        // chegar vale ja para esta cotacao.
        let destinationKey = "\(chosen.id.uuidString)|\(model.to.id)"
        if model.checkedDestination != destinationKey {
            var applied = true
            if model.to == .tron {
                applied = await session.checkTronControl(chosen.id).value != nil
            } else {
                // Numa EVM, tambem as outras EVM marcadas, como o Receber (rodada 3 da auditoria 8).
                let marked = model.to.family == .evm
                    ? Set((chosen.foreignControl ?? [:]).keys.filter { Chain.find($0)?.family == .evm }) : []
                applied = await session.checkForeignControl(chosen.id, chains: marked.union([model.to.id])).value
            }
            // Cancelada no meio (a pausa), ou sem ler a rede, a proxima cotacao confere de novo (rodada 4 da auditoria 8; 15/11/2026).
            if applied, session.metadata.wallets.first(where: { $0.id == chosen.id })?.controlChecked(on: model.to) == true {
                model.checkedDestination = destinationKey
            }
        }
        guard let wallet = session.selectedWallet, wallet.id == chosen.id,
              let account = wallet.account(model.from), let owner = try? EVMAddress(account.address) else { return }
        // A conta desta carteira na rede de destino com outra chave ou contrato no controle nao recebe nem pela ponte: o que
        // chegar sai sem a assinatura do dono (auditoria 8, 14/11/2026).
        if let mark = wallet.foreignControl(on: model.to) {
            model.error = mark.message
            return
        }
        // A rede de destino ainda nao lida para outra chave no controle tambem nao recebe, como o Receber (pedido do dono,
        // 15/11/2026, a forma mais segura).
        guard wallet.controlChecked(on: model.to) else {
            model.error = String(localized: "Esta conta ainda não foi conferida nesta rede. Tente de novo em instantes.")
            return
        }
        // Na Tron, quem recebe e a conta Tron desta carteira.
        var tronRecipient: TronAddress?
        if model.to == .tron {
            // A conta da Tron com outra chave no controle nao recebe nem pela ponte (auditoria de 31/10/2026).
            guard wallet.receives(on: .tron) else {
                model.error = String(localized: "Esta conta na Tron é controlada por outra chave")
                return
            }
            guard let tron = wallet.account(.tron).flatMap({ TronAddress(base58: $0.address) }) else {
                model.error = String(localized: "Esta carteira não tem conta na Tron para receber.")
                return
            }
            tronRecipient = tron
        }
        guard !Task.isCancelled else { return }
        model.quoting = true
        defer { model.quoting = false }
        do {
            let intent = try BridgeIntent(owner: owner, asset: model.asset, from: model.from, to: model.to, amount: amount, tronRecipient: tronRecipient)
            let options = try await BridgeEngine.shared.quotes(intent)
            guard !Task.isCancelled else { return }
            model.options = options
            if !options.contains(where: { $0.route == model.route }), let first = options.first { model.route = first.route }
        } catch let refusal as BridgeRefusal {
            model.error = BridgeRefusalText.text(refusal)
        } catch {
            guard !Task.isCancelled else { return }
            model.error = (error as? LocalizedError)?.errorDescription ?? String(localized: "Não foi possível cotar a ponte agora.")
        }
    }
}

/// O texto das recusas que acontecem antes da cotacao (no pedido).
enum BridgeRefusalText {
    static func text(_ refusal: BridgeRefusal) -> String {
        switch refusal {
        case .aboveBurnLimit: return String(localized: "O CCTP da Circle leva até 10 milhões de USDC por vez. Faça em partes.")
        case .unsupportedRoute: return String(localized: "A ponte ainda não leva esta moeda entre estas redes.")
        case .sameChain: return String(localized: "Escolha redes diferentes.")
        default: return String(localized: "A ponte recusou este pedido.")
        }
    }
}

/// O rodape da ponte: o botao de revisar.
struct BridgeFooter: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    let model: BridgeFormModel
    let onReview: (BridgeReviewFlow.Item) -> Void

    var body: some View {
        // As ordens abertas da rede de saida nao foram lidas: o livre pode nao descontar todas (pentest de 15/12/2026, D4).
        if ordersUnread {
            Text("Não foi possível ler as ordens agora. Tente de novo.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                .multilineTextAlignment(.center).frame(maxWidth: .infinity).fixedSize(horizontal: false, vertical: true)
        }
        PrimaryButton(title: title, enabled: enabled, loading: model.quoting && model.options.isEmpty && model.amount != nil) {
            guard let quote = model.selected else { return }
            let price = model.sellAsset?.coingeckoID.flatMap { portfolio.quotes[$0]?.price }
            onReview(.init(intent: quote.intent, route: quote.route,
                           fiat: price.map { Fmt.double(quote.intent.amount, decimals: model.sellDecimals) * $0 },
                           minimumShown: quote.minimumReceived))
        }
    }

    private var over: Bool {
        guard let amount = model.amount else { return false }
        return amount > BridgeBalance.free(model.sellAsset, on: model.from, portfolio: portfolio, wallet: session.selectedWallet?.id)
    }

    /// As ordens abertas desta carteira ainda nao foram lidas nenhuma vez: o livre ainda nao as desconta (14/12/2026). E,
    /// desde o pentest de 15/12/2026 (D4), a leitura da rede de saida que falhou, ate `OpenOrdersBook.unreadGrace`.
    private var ordersReading: Bool { OpenOrdersBook.shared.ordersPending(for: session.selectedWallet?.id, chainID: model.from.id) }

    /// A leitura das ordens da rede de saida falha ha mais que `OpenOrdersBook.unreadGrace`: o botao liga, com a nota.
    private var ordersUnread: Bool { OpenOrdersBook.shared.ordersUnread(for: session.selectedWallet?.id, chainID: model.from.id) }

    private var title: String {
        guard let amount = model.amount, !amount.isZero else { return String(localized: "Digite um valor") }
        if over { return String(localized: "Saldo de \(model.asset.symbol) insuficiente na \(model.from.name)") }
        // Lendo as ordens abertas: o botao fica desligado (`enabled`) com o titulo de sempre; o indicador fica na linha do saldo.
        if model.quoting && model.options.isEmpty { return String(localized: "Cotando a ponte") }
        return String(localized: "Revisar ponte")
    }

    private var enabled: Bool {
        guard session.selectedWallet?.signs == true, let amount = model.amount, !amount.isZero, !over, !ordersReading else { return false }
        return model.selected != nil
    }
}

/// As pontes da carteira: em curso primeiro, depois as ultimas terminadas.
struct BridgeList: View {
    @Environment(AppSession.self) private var session
    @State private var opened: UUID?
    /// As pontes paradas pelo dono (re-auditoria de 19/12/2026, N2), atras de um toque.
    @State private var showingStopped = false

    var body: some View {
        let records = BridgeCenter.shared.visible(session)
        let stopped = BridgeCenter.shared.stopped(session)
        if !records.isEmpty || !stopped.isEmpty {
            VStack(alignment: .leading, spacing: Space.sm) {
                Text("Suas pontes").typeStyle(.row).foregroundStyle(Palette.ink)
                ForEach(records) { record in
                    Button { opened = record.id } label: { row(record) }.buttonStyle(.plain)
                }
                if !stopped.isEmpty {
                    Button {
                        showingStopped.toggle()
                    } label: {
                        Text(showingStopped ? String(localized: "Esconder pontes paradas") : String(localized: "Mostrar pontes paradas"))
                            .typeStyle(.note).foregroundStyle(Palette.accent)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("ponte-mostrar-paradas")
                    if showingStopped {
                        ForEach(stopped) { record in
                            Button { opened = record.id } label: { row(record) }.buttonStyle(.plain)
                        }
                    }
                }
            }
            .sheet(item: Binding(get: { opened.map(Opened.init) }, set: { opened = $0?.id })) { item in
                BridgeProgressPanel(recordID: item.id, onRemoved: { opened = nil })
                    .padding(Space.gutter)
                    .frame(maxHeight: .infinity)
                .presentationDetents([.medium])
                .presentationBackground(Palette.body)
            }
        }
    }

    private struct Opened: Identifiable { let id: UUID }

    private func row(_ record: BridgeRecord) -> some View {
        let cold = session.metadata.wallets.first { $0.id == record.walletID }?.isCold == true
        let text = BridgeText.status(record, BridgeCenter.shared.progress[record.id], cold: cold)
        let decimals = record.from.map { record.asset.decimals(on: $0) } ?? 18
        let amount = BigUInt(decimal: record.amount).map { Fmt.crypto($0, decimals: decimals, symbol: record.asset.symbol, style: .list) } ?? ""
        return HStack(spacing: Space.sm) {
            if let from = record.from?.chain, let to = record.to?.chain {
                HStack(spacing: -6) {
                    NetworkBadge(chain: from, size: 24, ring: Palette.void)
                    NetworkBadge(chain: to, size: 24, ring: Palette.void)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(amount).typeStyle(.row).foregroundStyle(Palette.ink)
                Text(text.title).typeStyle(.note).foregroundStyle(record.state == .arrived ? Palette.up : Palette.inkSoft)
            }
            Spacer()
            if record.tracked { ProgressView().tint(Palette.accent) }
        }
        .padding(Space.sm)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
    }
}

/// Escolher a moeda da ponte, como o seletor da troca: logo, nome, saldo na rede de
/// origem. A que nao faz esta rota aparece apagada, com o motivo.
struct BridgeAssetSheet: View {
    @Environment(Portfolio.self) private var portfolio
    @Environment(\.dismiss) private var dismiss
    let model: BridgeFormModel
    let onPick: (BridgeAsset) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: String(localized: "Moeda")) { dismiss() }
            Text("Da \(model.from.name) para a \(model.to.name)").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                .padding(.horizontal, Space.gutter).padding(.top, Space.xs)
            ScrollView {
                VStack(spacing: Space.xs) {
                    ForEach(BridgeAsset.allCases, id: \.self) { asset in row(asset) }
                }
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.md)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Palette.void)
    }

    private func reason(_ asset: BridgeAsset) -> String? {
        guard let from = model.fromBridge, let to = model.toBridge else { return String(localized: "Rede fora da ponte.") }
        guard !asset.available(from: from, to: to) else { return nil }
        switch asset {
        case .usdc: return String(localized: "Fora da ponte nestas redes.")
        case .eth:
            if from.across == nil || to.across == nil { return String(localized: "O Across não atende \(from.across == nil ? from.chain.name : to.chain.name).") }
            return String(localized: "ETH só entre redes em que ele é a moeda nativa, e na BNB, onde é o da Binance.")
        case .usdt:
            if from.across == nil || to.across == nil { return String(localized: "O Across não atende \(from.across == nil ? from.chain.name : to.chain.name).") }
            return String(localized: "USDT só onde o Across entrega o USDT da Tether (Ethereum, Arbitrum, Unichain e Plasma) ou o da Binance, na BNB.")
        case .wbtc:
            if from.across == nil || to.across == nil { return String(localized: "O Across não atende \(from.across == nil ? from.chain.name : to.chain.name).") }
            return String(localized: "WBTC só entre Ethereum, Arbitrum, Optimism e Polygon.")
        }
    }

    private func row(_ asset: BridgeAsset) -> some View {
        let listed = model.fromBridge.flatMap { asset.asset(on: $0) }
        let held = listed.flatMap { item in portfolio.balance(model.from)?.holdings.first { $0.asset.id == item.id } }
        let why = reason(asset)
        return Button { if why == nil { onPick(asset) } } label: {
            HStack(spacing: Space.sm) {
                CoinLogo(coingeckoID: listed?.coingeckoID, symbol: asset.symbol, size: 40, network: model.from, ringColor: Palette.body)
                VStack(alignment: .leading, spacing: 2) {
                    Text(asset.symbol).typeStyle(.row).foregroundStyle(Palette.ink)
                    Text(why ?? (model.fromBridge.flatMap { from in model.toBridge.map { BridgeAsset.usesCCTP(asset, from: from, to: $0) } } == true
                                 ? String(localized: "Pelo CCTP da Circle") : String(localized: "Pelo Across"))).typeStyle(.note)
                        .foregroundStyle(why == nil ? Palette.inkSoft : Palette.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if let held, why == nil {
                    Text(Fmt.crypto(portfolio.available(held), decimals: held.asset.decimals, symbol: asset.symbol, style: .list))
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                }
                if asset == model.asset {
                    Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.accent)
                }
            }
            .padding(Space.sm)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
            .opacity(why == nil ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .disabled(why != nil)
        .accessibilityIdentifier("ponte-moeda-\(asset.symbol)")
    }
}
