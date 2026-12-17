import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import SwiftUI

/// "Todas as carteiras" (pedido do dono, 17/12/2026): a Carteira com a soma de todas, na mesma pilha da Carteira. A soma sai
/// do que o app ja tem (`WalletsAggregate`): entrar aqui nao consulta endereco nenhum, e so o puxar le as carteiras de novo,
/// uma de cada vez (`AllWalletsLoader`). O numero grande nunca se chama total quando nao e: "Soma dos ultimos saldos lidos"
/// com a hora de cada carteira velha, ou "Total parcial" com o nome das que faltam.
struct AllWalletsHomeView: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    @Environment(Router.self) private var router
    @Environment(ToastCenter.self) private var toasts
    @Binding var switching: Bool
    @Binding var receiving: Bool
    /// O ativo aberto na folha de quanto ha em cada carteira.
    @State private var breakdown: PortfolioRow?
    /// A escolha da carteira do Enviar ou do Receber, e a escolhida, que abre o fluxo quando a folha termina de fechar.
    @State private var picking: WalletPickPurpose?
    @State private var picked: (purpose: WalletPickPurpose, wallet: WalletMeta)?
    private let loader = AllWalletsLoader.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hide: Bool { session.metadata.settings.hideBalances }

    var body: some View {
        let result = WalletsAggregate.current(session: session, portfolio: portfolio, loader: loader)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header(result)
                actions.padding(.top, Space.lg)
                if session.hardenedHold > 0 {
                    Banner(kind: .caution, title: AuthCoordinator.hardenedHoldMessage(session.hardenedHold))
                        .padding(.horizontal, Space.gutter)
                        .padding(.top, Space.lg)
                        .accessibilityIdentifier("reforcado-espera")
                }
                if DeviceIntegrity.suspicious {
                    Banner(kind: .caution, title: String(localized: "Este iPhone parece ter jailbreak"),
                           message: String(localized: "Apps de fora da App Store podem ler o que este app guarda. Para valor alto, prefira uma carteira de hardware."))
                        .padding(.horizontal, Space.gutter).padding(.top, Space.lg)
                }
                assets(result).padding(.top, Space.xl)
                if result.rows.count >= 2 {
                    VStack(alignment: .leading, spacing: Space.md) {
                        Text("Distribuição").typeStyle(.heading).foregroundStyle(Palette.ink)
                        AllocationDonut(rows: result.rows.filter { !$0.outsideTotal }, hidden: hide)
                    }
                    .padding(.horizontal, Space.gutter)
                    .padding(.top, Space.xl)
                }
            }
            .padding(.bottom, Space.xl)
        }
        .defaultScrollAnchor(.top)
        // O puxar le as carteiras que podem ser lidas juntas, uma de cada vez; o progresso fica no alto ("Lendo 2 de 4").
        .refreshable { await pull() }
        .background(Palette.void.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .statusBarBackdrop()
        #if DEBUG
        // `-tela todas-receber`, `todas-enviar`, `todas-ativo`, `todas-trocar` e `todas-carteiras` (17/12/2026).
        .task {
            guard let screen = DebugDemo.screen, screen.hasPrefix("todas-") else { return }
            await DebugDemo.settle()
            switch screen {
            case "todas-receber": choose(.receive)
            case "todas-enviar": choose(.send)
            case "todas-ativo":
                breakdown = result.rows.first { (result.walletCount[$0.id] ?? 0) > 1 } ?? result.rows.first
            case "todas-trocar": toasts.show(Router.tradeLockedReason, kind: .info)
            case "todas-carteiras": withAnimation { loader.showsWallets = true }
            default: break
            }
        }
        #endif
        .sheet(item: $picking, onDismiss: handOff) { purpose in
            WalletPickerSheet(purpose: purpose) { wallet in
                picked = (purpose, wallet)
                picking = nil
            }
        }
        .sheet(item: $breakdown) { row in
            // A linha de agora (o preco pode ter chegado depois do toque), e nao a guardada no toque.
            AllWalletsAssetSheet(row: result.rows.first { $0.id == row.id } ?? row, shares: result.shares[row.id] ?? [], states: Dictionary(uniqueKeysWithValues: result.subtotals.map { ($0.id, $0.state) }),
                                 currency: session.currency, unit: unit,
                                 rate: portfolio.convert(1, to: unit, base: session.currency), hidden: hide,
                                 waiting: { loader.mustWait(before: $0, session: session, portfolio: portfolio) }) { share in
                open(share)
            }
        }
    }

    /// O puxar: le as carteiras que podem ser lidas juntas. Com uma silenciosa por baixo do modo, so os precos, e o motivo
    /// (auditoria de 17/12/2026, M1).
    private func pull() async {
        switch loader.sweep(session: session, portfolio: portfolio) {
        case .silentUnderlying:
            toasts.show(String(localized: "Com esta carteira aberta, as outras não são lidas agora."), kind: .info)
            await portfolio.refreshQuotes(session.selectedWallet, session: session)
        case .started, .nothingToRead, .refused:
            break
        }
    }

    // MARK: Unidade

    private var unit: Fmt.DisplayUnit {
        let saved = session.metadata.settings.totalUnit.flatMap(Fmt.DisplayUnit.init(rawValue:)) ?? Fmt.DisplayUnit(session.currency)
        return availableUnits.contains(saved) ? saved : Fmt.DisplayUnit(session.currency)
    }

    private var availableUnits: [Fmt.DisplayUnit] {
        Fmt.DisplayUnit.allCases.filter { portfolio.convert(1, to: $0, base: session.currency) != nil }
    }

    private var unitBinding: Binding<Fmt.DisplayUnit> {
        Binding(get: { unit }, set: { newValue in
            let old = session.metadata.settings.currency
            let changed = session.metadata.settings.choose(newValue)
            if changed {
                session.metadata.quoteCache = [:]
                session.metadata.quoteDates = nil
            }
            try? session.persist()
            if changed { portfolio.currencyChanged(session.selectedWallet, session: session, from: old) }
        })
    }

    private func shown(_ value: Double) -> Double { portfolio.convert(value, to: unit, base: session.currency) ?? value }

    // MARK: Cabecalho

    private func header(_ result: WalletsAggregate.Result) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button { switching = true } label: {
                    HStack(spacing: Space.xs) {
                        Text("Todas as carteiras").typeStyle(.action).foregroundStyle(Palette.ink).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                    }
                    .frame(minHeight: Height.touch)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("carteira-nome")
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.4)) { session.metadata.settings.hideBalances.toggle() }
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(600))
                        try? session.persist()
                    }
                } label: {
                    Image(systemName: hide ? "eye.slash" : "eye")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Palette.inkSoft)
                        .frame(width: Height.touch, height: Height.touch, alignment: .trailing)
                }
                .accessibilityLabel(hide ? "Mostrar valores" : "Ocultar valores")
            }
            .padding(.horizontal, Space.gutter)

            HStack(alignment: .center, spacing: Space.xs) {
                Text(headlineTitle(result.headline)).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .accessibilityIdentifier("todas-titulo-total")
                if loader.running {
                    ProgressView().tint(Palette.inkMuted).scaleEffect(0.7)
                    Text("Lendo \(loader.position) de \(loader.count)").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                        .accessibilityIdentifier("todas-lendo")
                }
                Spacer()
                UnitPicker(selection: unitBinding, available: availableUnits)
            }
            .padding(.horizontal, Space.gutter).padding(.top, Space.md)

            Group {
                // Antes do primeiro preco, a barra que brilha; com a consulta dos precos caida e nada com preco, o aviso: nunca
                // um zero que nao e de verdade (pedido do dono, 17/12/2026).
                if !priced(result) && !portfolio.priceWaitOver {
                    SkeletonBar(width: 200, height: 34).padding(.vertical, 5)
                        .accessibilityLabel("Carregando")
                        .accessibilityIdentifier("todas-total-carregando")
                } else if !priced(result) && !result.rows.isEmpty && portfolio.quotesFailed {
                    Text("Não deu para carregar").typeStyle(.title).foregroundStyle(Palette.inkSoft)
                        .padding(.vertical, 6)
                        .accessibilityIdentifier("todas-total-sem-preco")
                } else {
                    BalanceFigure(value: shown(result.total), symbol: unit.symbol, fractionDigits: unit.fractionDigits, hidden: hide)
                }
            }
            .padding(.horizontal, Space.gutter).padding(.top, Space.xxs)

            changeLine(result)
                .padding(.horizontal, Space.gutter).padding(.top, Space.xxs)
            headlineNotes(result)
                .padding(.horizontal, Space.gutter).padding(.top, Space.xxs)
        }
    }

    /// Alguma linha ja tem preco: o total e um numero de verdade.
    private func priced(_ result: WalletsAggregate.Result) -> Bool { result.rows.contains { $0.fiatValue != nil } }

    private func headlineTitle(_ headline: WalletsAggregate.Headline) -> String {
        switch headline {
        case .complete: return String(localized: "Saldo total")
        case .lastRead: return String(localized: "Soma dos últimos saldos lidos")
        case .partial: return String(localized: "Total parcial")
        }
    }

    @ViewBuilder
    private func changeLine(_ result: WalletsAggregate.Result) -> some View {
        if hide || result.total == 0 || !priced(result) {
            Text(" ").typeStyle(.row)
        } else {
            let color = result.change24hFiat > 0 ? Palette.up : (result.change24hFiat < 0 ? Palette.down : Palette.inkSoft)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(WalletHomeView.signed(shown(result.change24hFiat), unit)) (\(Fmt.percent(result.change24hPercent)))")
                    .typeStyle(.row).foregroundStyle(color)
                Text("24h").typeStyle(.note).foregroundStyle(Palette.inkMuted)
            }
            .contentTransition(.numericText())
        }
    }

    /// Embaixo do numero: o nome das carteiras que faltam na soma, ou a hora de cada uma que entrou so com o ultimo saldo.
    @ViewBuilder
    private func headlineNotes(_ result: WalletsAggregate.Result) -> some View {
        switch result.headline {
        case .complete:
            EmptyView()
        case .partial(let gaps):
            VStack(alignment: .leading, spacing: 2) {
                if !gaps.missing.isEmpty {
                    let names = gaps.missing.compactMap { id in result.subtotal(id)?.wallet.name }
                    Text("sem \(ListFormatter.localizedString(byJoining: names))")
                        .typeStyle(.note).foregroundStyle(Palette.caution)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("todas-parcial")
                }
                // Auditoria de 17/12/2026, L5: o ativo que conta e esta sem preco, e a rede que nao respondeu, com a carteira.
                if !gaps.unpriced.isEmpty {
                    Text("Sem preço: \(gapList(gaps.unpriced, result))")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).lineLimit(2)
                        .accessibilityIdentifier("todas-sem-preco")
                }
                if !gaps.unread.isEmpty {
                    Text("Não lida agora: \(gapList(gaps.unread, result))")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).lineLimit(2)
                        .accessibilityIdentifier("todas-rede-nao-lida")
                }
                staleLines(gaps.stale, result)
            }
        case .lastRead(let stale):
            staleLines(stale, result)
                .accessibilityIdentifier("todas-ultimos-lidos")
        }
    }

    /// A hora de cada carteira que entrou so com o ultimo saldo (tambem num "Total parcial", com os cartoes fechados).
    private func staleLines(_ stale: [UUID], _ result: WalletsAggregate.Result) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(stale, id: \.self) { id in
                if let subtotal = result.subtotal(id), case .stale(let date) = subtotal.state {
                    Text(verbatim: "\(subtotal.wallet.name): \(WalletsAggregate.age(date))")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).lineLimit(1)
                }
            }
        }
    }

    /// "PEPE (Reserva), Ethereum (Viagem)": ate tres, e quantos mais.
    private func gapList(_ gaps: [WalletsAggregate.Gap], _ result: WalletsAggregate.Result) -> String {
        let named = gaps.prefix(3).map { gap in "\(gap.item) (\(result.subtotal(gap.wallet)?.wallet.name ?? ""))" }
        let list = ListFormatter.localizedString(byJoining: named)
        return gaps.count > 3 ? list + " +\(gaps.count - 3)" : list
    }

    // MARK: Acoes

    private var actions: some View {
        HStack(spacing: 0) {
            QuickAction(title: String(localized: "Enviar"), systemImage: "arrow.up") { choose(.send) }
                .accessibilityIdentifier("todas-enviar")
            QuickAction(title: String(localized: "Receber"), systemImage: "arrow.down") { choose(.receive) }
                .accessibilityIdentifier("todas-receber")
            if !TradeEngines.chains.isEmpty {
                // Trocar le e assina uma carteira so: apagado, com o motivo no toque (decisao do dono, 17/12/2026).
                DimmedAction(title: String(localized: "Trocar"), systemImage: "arrow.left.arrow.right") {
                    toasts.show(Router.tradeLockedReason, kind: .info)
                }
                .accessibilityIdentifier("todas-trocar")
            }
        }
        .padding(.horizontal, Space.xs)
    }

    /// Enviar e Receber abrem antes a escolha da carteira; com uma carteira so que pode, vai direto nela.
    private func choose(_ purpose: WalletPickPurpose) {
        let allowed = session.metadata.wallets.filter(purpose.allows)
        if allowed.count == 1, let only = allowed.first {
            start(purpose, in: only)
        } else if !allowed.isEmpty {
            picking = purpose
        }
    }

    private func handOff() {
        guard let picked else { return }
        self.picked = nil
        start(picked.purpose, in: picked.wallet)
    }

    /// A escolhida passa a ser a de baixo do modo (o modo fica: fechar o fluxo volta para a soma), e o fluxo de sempre abre
    /// nela: o Enviar e o Receber leem a carteira escolhida e a Carteira dela, como fora do modo.
    private func start(_ purpose: WalletPickPurpose, in wallet: WalletMeta) {
        // Auditoria de 17/12/2026, L4: o app travou no fechar da folha, ou a carteira saiu: nada abre (o Enviar abriria na
        // carteira de antes depois do PIN).
        guard session.phase == .unlocked, session.metadata.wallets.contains(where: { $0.id == wallet.id }) else { return }
        // M2: a silenciosa nao abre com uma leitura correndo (a escolha mostra o motivo; aqui, quando ela era a unica).
        if loader.mustWait(before: wallet, session: session, portfolio: portfolio) {
            toasts.show(String(localized: "Aguarde a leitura terminar"), kind: .info)
            return
        }
        // Antes de abrir uma carteira silenciosa (com passphrase ou fria), a leitura das outras para: ela e lida sozinha.
        if wallet.silentWallet { loader.cancel() }
        session.select(wallet, keepingAllWallets: true)
        // L1: o Enviar abre ja com os saldos desta carteira, nunca um quadro com os da anterior.
        portfolio.show(session.selectedWallet, session: session)
        switch purpose {
        case .send: router.present(.send(nil))
        case .receive: receiving = true
        }
    }

    // MARK: Carteiras

    /// Os cartoes de cada carteira, abertos pela seta de "Ativos".
    private func walletsStrip(_ result: WalletsAggregate.Result) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Space.xs) {
                // Antes do primeiro preco, nenhum cartao mostra um R$ 0,00 que nao e de verdade (como o total).
                let waiting = !priced(result) && !portfolio.priceWaitOver
                ForEach(result.subtotals) { subtotal in walletCard(subtotal, waiting: waiting) }
            }
            .padding(.horizontal, Space.gutter)
        }
        .accessibilityIdentifier("todas-carteiras")
    }

    /// A seta ao lado de "Ativos": abre e fecha os cartoes das carteiras (fechados de inicio; o estado vale ate travar).
    private var walletsToggle: some View {
        Button {
            withAnimation(reduceMotion ? Motion.fade : .spring(response: 0.35, dampingFraction: 0.86)) { loader.showsWallets.toggle() }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Palette.inkSoft)
                .rotationEffect(.degrees(loader.showsWallets ? 180 : 0))
                .frame(width: 30, height: 30)
                .background(Circle().fill(Palette.control))
                .frame(width: Height.touch, height: Height.touch, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Ver por carteira")
        .accessibilityAddTraits(loader.showsWallets ? .isSelected : [])
        .accessibilityIdentifier("todas-ver-por-carteira")
    }

    private func walletCard(_ subtotal: WalletsAggregate.Subtotal, waiting: Bool) -> some View {
        let wallet = subtotal.wallet
        let mustWait = loader.mustWait(before: wallet, session: session, portfolio: portfolio)
        return Button { open(wallet) } label: {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.xs) {
                    WalletGlyph(id: wallet.id, size: 28, selected: true, passphrase: wallet.hasPassphrase, cold: wallet.isCold)
                    Text(verbatim: wallet.name).typeStyle(.body).foregroundStyle(Palette.ink).lineLimit(1)
                }
                subtotalText(subtotal, waiting: waiting)
                if mustWait {
                    Text("Aguarde a leitura terminar").typeStyle(.note).foregroundStyle(Palette.inkMuted).lineLimit(1)
                        .minimumScaleFactor(0.8)
                } else {
                    stateLine(subtotal)
                }
            }
            .padding(Space.sm)
            .frame(width: 168, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
            .contentShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(mustWait)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Abre esta carteira")
        .accessibilityIdentifier("todas-carteira-\(wallet.name)")
    }

    @ViewBuilder
    private func subtotalText(_ subtotal: WalletsAggregate.Subtotal, waiting: Bool) -> some View {
        if subtotal.state == .loading || loader.reading == subtotal.id && !subtotal.state.hasBalance
            || waiting && subtotal.state.hasBalance {
            SkeletonBar(width: 88, height: 14).padding(.vertical, 3)
        } else if subtotal.state.hasBalance {
            Text(hide ? Redaction.fiat : Fmt.value(shown(subtotal.total), unit: unit))
                .typeStyle(.row).foregroundStyle(subtotal.counts ? Palette.ink : Palette.inkSoft)
                .lineLimit(1).minimumScaleFactor(0.6)
        } else {
            Text("Sem saldo lido").typeStyle(.row).foregroundStyle(Palette.inkMuted).lineLimit(1).minimumScaleFactor(0.6)
        }
    }

    /// O estado da carteira na soma: lida agora, a hora da ultima leitura, nunca lida, a leitura que falhou, ou fora do total.
    @ViewBuilder
    private func stateLine(_ subtotal: WalletsAggregate.Subtotal) -> some View {
        let wallet = subtotal.wallet
        if loader.reading == subtotal.id {
            HStack(spacing: 4) {
                ProgressView().tint(Palette.inkMuted).scaleEffect(0.6).frame(width: 14, height: 14)
                Text("Lendo").typeStyle(.note).foregroundStyle(Palette.inkMuted)
            }
        } else if !wallet.hasBackup, !wallet.isWatchOnly {
            Text(wallet.summaryLine).typeStyle(.note).foregroundStyle(Palette.caution).lineLimit(1)
        } else if !subtotal.counts {
            Text("Só observar, fora do total").typeStyle(.note).foregroundStyle(Palette.inkMuted).lineLimit(1)
        } else {
            switch subtotal.state {
            case .current: Text("Lida agora").typeStyle(.note).foregroundStyle(Palette.inkMuted).lineLimit(1)
            case .stale(let date): Text(WalletsAggregate.age(date)).typeStyle(.note).foregroundStyle(Palette.inkMuted).lineLimit(1)
            case .loading: Text("Lendo").typeStyle(.note).foregroundStyle(Palette.inkMuted)
            case .unread: retryLine(String(localized: "Ainda não lida"), action: String(localized: "Abrir"), wallet: wallet)
            case .failed:
                retryLine(String(localized: "Não foi possível ler"),
                          action: AllWalletsLoader.sweepSet([wallet]).isEmpty ? String(localized: "Abrir") : String(localized: "Tentar de novo"),
                          wallet: wallet)
            }
        }
    }

    private func retryLine(_ text: String, action: String, wallet: WalletMeta) -> some View {
        HStack(spacing: 6) {
            Text(text).typeStyle(.note).foregroundStyle(Palette.caution).lineLimit(1)
            Text(action).typeStyle(.note).foregroundStyle(Palette.ink).underline()
        }
    }

    /// Tocar numa carteira: a nao lida que pode ser lida junto com as outras le pelo puxar; o resto abre a carteira (sai do
    /// modo), e ela e lida sozinha, como sempre.
    private func open(_ wallet: WalletMeta) {
        if loader.failed.contains(wallet.id), !AllWalletsLoader.sweepSet([wallet]).isEmpty {
            Task { await pull() }
            return
        }
        // M2: a silenciosa espera a leitura em curso terminar (o cartao diz; aqui, o toque que passou nao abre).
        guard !loader.mustWait(before: wallet, session: session, portfolio: portfolio) else { return }
        withAnimation(Motion.fade) { session.select(wallet) }
    }

    // MARK: Ativos

    @ViewBuilder
    private func assets(_ result: WalletsAggregate.Result) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Ativos").typeStyle(.heading).foregroundStyle(Palette.ink)
                Spacer()
                walletsToggle
            }
            .padding(.horizontal, Space.gutter)
            if loader.showsWallets {
                walletsStrip(result)
                    .padding(.top, Space.xs).padding(.bottom, Space.sm)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
            if result.rows.isEmpty {
                if result.subtotals.contains(where: { $0.state == .loading }) {
                    VStack(spacing: 0) {
                        ForEach(0..<3, id: \.self) { _ in
                            HStack(spacing: Space.sm) {
                                SkeletonCircle(size: 40)
                                VStack(alignment: .leading, spacing: 8) { SkeletonBar(width: 56); SkeletonBar(width: 88) }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 8) { SkeletonBar(width: 72); SkeletonBar(width: 48) }
                            }
                            .padding(.horizontal, Space.gutter)
                            .frame(minHeight: Height.row)
                        }
                    }
                    .padding(.top, Space.xs)
                } else {
                    Text("Nenhum saldo nas carteiras lidas.")
                        .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                        .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(result.rows) { row in
                        Button { breakdown = row } label: {
                            AssetRowView(row: row, currency: session.currency, hidden: hide,
                                         unit: unit, rate: portfolio.convert(1, to: unit, base: session.currency),
                                         awaitingPrice: portfolio.awaitingPrice(row),
                                         priceFailed: portfolio.quotesFailed && row.coingeckoID != nil,
                                         note: (result.walletCount[row.id] ?? 0) > 1
                                            ? String(localized: "em \(result.walletCount[row.id] ?? 0) carteiras") : nil,
                                         storedLogoOnly: true)
                                .opacity(row.allNotReadNow ? 0.45 : 1)
                        }
                        .buttonStyle(RowStyle())
                        .accessibilityIdentifier("todas-ativo-\(row.id)")
                    }
                }
                .padding(.top, Space.xs)
            }
        }
    }

    /// "Abrir nesta carteira": a carteira passa a ser a da tela (sai do modo), e o detalhe de sempre do ativo abre nela.
    private func open(_ share: WalletsAggregate.Share) {
        guard !loader.mustWait(before: share.wallet, session: session, portfolio: portfolio) else { return }
        breakdown = nil
        session.select(share.wallet)
        guard session.selectedWallet?.id == share.wallet.id else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            // L4: travou no fechar da folha, ou outra carteira foi escolhida: nada abre.
            guard session.phase == .unlocked, session.selectedWallet?.id == share.wallet.id else { return }
            // O outro token que conta (L5) abre o detalhe de "Outros tokens", como na Carteira.
            if let other = share.other { router.walletPath.append(other) } else { router.walletPath.append(share.row) }
        }
    }
}

/// Um ativo de "Todas as carteiras": quanto ha em cada carteira, uma linha por carteira, no desenho das listas do app (pedido
/// do dono, 17/12/2026: sem cartoes nem botoes). A linha inteira abre o detalhe de sempre do ativo, naquela carteira.
struct AllWalletsAssetSheet: View {
    @Environment(\.dismiss) private var dismiss
    let row: PortfolioRow
    let shares: [WalletsAggregate.Share]
    let states: [UUID: WalletsAggregate.ReadState]
    let currency: Fmt.Currency
    let unit: Fmt.DisplayUnit
    let rate: Double?
    let hidden: Bool
    /// A carteira silenciosa espera a leitura em curso (`AllWalletsLoader.mustWait`).
    var waiting: (WalletMeta) -> Bool = { _ in false }
    let onOpen: (WalletsAggregate.Share) -> Void
    @State private var sheet: CGFloat = 0
    @State private var window: CGFloat = 0
    @State private var inner: CGFloat = 0

    /// Ate cinco linhas sem rolar; mais que isso, rola por dentro.
    private static let visibleRows: CGFloat = 5

    private var shownUnit: Fmt.DisplayUnit { rate != nil ? unit : Fmt.DisplayUnit(currency) }

    private func fiat(_ value: Double?) -> String {
        guard !hidden else { return Redaction.fiat }
        return value.map { Fmt.value($0 * (rate ?? 1), unit: shownUnit) } ?? String(localized: "sem preço")
    }

    private var summary: String {
        let total = fiat(row.fiatValue)
        return shares.count == 1 ? String(localized: "Em 1 carteira · \(total)") : String(localized: "Em \(shares.count) carteiras · \(total)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: row.name, close: { dismiss() },
                        icon: AnyView(CoinLogo(coingeckoID: row.logoID, symbol: row.symbol, size: 28, ringColor: Palette.void,
                                               unverified: row.origin != nil, logoAsset: row.contractLogoAsset, storedOnly: true)))
            Text(summary)
                .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                .padding(.horizontal, Space.gutter).padding(.top, Space.xxs).padding(.bottom, Space.sm)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(shares.enumerated()), id: \.element.id) { index, share in
                        if index > 0 { Divider().overlay(Palette.edge).padding(.leading, Space.gutter + 32 + Space.sm) }
                        line(share)
                    }
                }
                .padding(.bottom, Space.md)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { inner = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { window = $0 }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sheet = $0 }
        .background(Palette.void.ignoresSafeArea())
        .presentationDetents([detent])
        .presentationBackground(Palette.void)
        .presentationCornerRadius(Radius.sheet)
    }

    /// A altura do que a folha mostra, com o meio ate cinco linhas (como a `FittedScrollSheet`, com teto).
    private var detent: PresentationDetent {
        guard sheet > 0, inner > 0 else { return .medium }
        let middle = min(inner, Height.row * Self.visibleRows + Space.md)
        return .height((sheet - window + middle).rounded(.up))
    }

    private func line(_ share: WalletsAggregate.Share) -> some View {
        let wallet = share.wallet
        var soft = hidden ? Redaction.short : Fmt.crypto(share.row.totalAmount, decimals: share.row.decimals, symbol: share.row.symbol,
                                                         style: share.row.isStablecoin ? .stable : .list)
        if case .stale(let date) = states[wallet.id] { soft += " · " + WalletsAggregate.age(date) }
        let held = waiting(wallet)
        if held { soft = String(localized: "Aguarde a leitura terminar") }
        return Button { onOpen(share) } label: {
            HStack(spacing: Space.sm) {
                WalletGlyph(id: wallet.id, size: 32, selected: true, plain: true, passphrase: wallet.hasPassphrase, cold: wallet.isCold)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: wallet.name).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                    Text(verbatim: soft).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1).minimumScaleFactor(0.7)
                }
                Spacer(minLength: Space.xs)
                Text(fiat(share.row.fiatValue))
                    .typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1).minimumScaleFactor(0.6)
                Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
            }
            .padding(.horizontal, Space.gutter)
            .frame(minHeight: Height.row)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowStyle())
        .disabled(held)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Abre nesta carteira")
        .accessibilityIdentifier("abrir-nesta-carteira-\(wallet.name)")
    }
}

/// Uma acao rapida que nao vale agora: apagada, e o toque diz por que (o Trocar de "Todas as carteiras").
struct DimmedAction: View {
    let title: String
    let systemImage: String
    let reason: () -> Void

    var body: some View {
        Button(action: reason) {
            VStack(spacing: Space.xs) {
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Palette.inkDead)
                    .frame(width: Height.quickAction, height: Height.quickAction)
                    .background(Circle().fill(Palette.body))
                Text(title).typeStyle(.label).foregroundStyle(Palette.inkDead)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .accessibilityHint(Router.tradeLockedReason)
    }
}
