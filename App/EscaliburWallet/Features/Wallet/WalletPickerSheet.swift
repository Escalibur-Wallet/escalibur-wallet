import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import SwiftUI

/// Para que o Enviar e o Receber de "Todas as carteiras" pedem a carteira.
enum WalletPickPurpose: String, Identifiable {
    case send, receive
    var id: String { rawValue }

    /// As carteiras que podem fazer isto: as do dono que assinam (a fria envia e recebe pelo aparelho). A de so observar
    /// aparece, sem toque, com o motivo.
    func allows(_ wallet: WalletMeta) -> Bool { wallet.signs }
}

/// "De qual carteira?" e "Em qual carteira?" (17/12/2026): cada carteira num cartao, com o subtotal e os quatro ativos de
/// maior valor dela, montados so do que o app ja tem (`WalletsAggregate`, nenhuma consulta nova). Escolher passa a carteira
/// para baixo do modo e abre o fluxo de sempre nela; fechar volta para a soma.
struct WalletPickerSheet: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    @Environment(\.dismiss) private var dismiss
    let purpose: WalletPickPurpose
    let onPick: (WalletMeta) -> Void
    private let loader = AllWalletsLoader.shared

    private var hide: Bool { session.metadata.settings.hideBalances }

    private var unit: Fmt.DisplayUnit {
        let saved = session.metadata.settings.totalUnit.flatMap(Fmt.DisplayUnit.init(rawValue:)) ?? Fmt.DisplayUnit(session.currency)
        return portfolio.convert(1, to: saved, base: session.currency) != nil ? saved : Fmt.DisplayUnit(session.currency)
    }

    private func shown(_ value: Double) -> String { Fmt.value(portfolio.convert(value, to: unit, base: session.currency) ?? value, unit: unit) }

    var body: some View {
        let result = WalletsAggregate.current(session: session, portfolio: portfolio, loader: loader)
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: purpose == .send ? String(localized: "De qual carteira?") : String(localized: "Em qual carteira?")) { dismiss() }
            ScrollView {
                VStack(spacing: Space.xs) {
                    ForEach(result.subtotals) { subtotal in card(subtotal) }
                }
                .padding(.horizontal, Space.gutter).padding(.top, Space.md).padding(.bottom, Space.lg)
            }
        }
        .background(Palette.void.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationContentInteraction(.scrolls)
        .presentationBackground(Palette.void)
        .presentationCornerRadius(Radius.sheet)
    }

    private func card(_ subtotal: WalletsAggregate.Subtotal) -> some View {
        let wallet = subtotal.wallet
        // Auditoria de 17/12/2026, M2: a silenciosa espera a leitura em curso terminar, com o motivo na linha.
        let waiting = purpose.allows(wallet) && loader.mustWait(before: wallet, session: session, portfolio: portfolio)
        let allowed = purpose.allows(wallet) && !waiting
        return Button {
            guard allowed else { return }
            onPick(wallet)
        } label: {
            VStack(alignment: .leading, spacing: Space.sm) {
                HStack(spacing: Space.sm) {
                    WalletGlyph(id: wallet.id, size: 36, selected: allowed || waiting, passphrase: wallet.hasPassphrase, cold: wallet.isCold)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: wallet.name).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                        Text(waiting ? String(localized: "Aguarde a leitura terminar")
                             : allowed ? wallet.summaryLine : String(localized: "Só observar"))
                            .typeStyle(.note)
                            .foregroundStyle(allowed && !wallet.hasBackup && !wallet.isWatchOnly ? Palette.caution : Palette.inkSoft)
                            .lineLimit(1)
                    }
                    Spacer(minLength: Space.xs)
                    if subtotal.state.hasBalance {
                        Text(hide ? Redaction.fiat : shown(subtotal.total))
                            .typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1).minimumScaleFactor(0.6)
                    } else if subtotal.state == .loading {
                        SkeletonBar(width: 72, height: 14)
                    }
                }
                if allowed { holdings(subtotal) }
            }
            .padding(Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
            .contentShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            .opacity(allowed ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .disabled(!allowed)
        .accessibilityElement(children: .combine)
        .accessibilityHint(allowed ? "" : waiting ? String(localized: "Aguarde a leitura terminar")
                           : String(localized: "Só observar: sem a chave, esta carteira não envia nem recebe pelo app."))
        .accessibilityIdentifier("escolher-carteira-\(wallet.name)")
    }

    /// Os quatro ativos de maior valor, cada um com a logo pequena e o valor; ou o estado da leitura.
    @ViewBuilder
    private func holdings(_ subtotal: WalletsAggregate.Subtotal) -> some View {
        switch subtotal.state {
        case .loading:
            HStack(spacing: Space.md) {
                ForEach(0..<3, id: \.self) { _ in
                    HStack(spacing: 6) { SkeletonCircle(size: 20); SkeletonBar(width: 48, height: 10) }
                }
            }
        case .unread, .failed:
            HStack(spacing: 6) {
                Text(subtotal.state == .failed ? String(localized: "Não foi possível ler") : String(localized: "Ainda não lida"))
                    .typeStyle(.note).foregroundStyle(Palette.caution)
                Text("Abrir").typeStyle(.note).foregroundStyle(Palette.ink).underline()
            }
        case .current, .stale:
            let top = subtotal.top
            if top.isEmpty {
                Text("Sem saldo").typeStyle(.note).foregroundStyle(Palette.inkMuted)
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: Space.sm, alignment: .leading),
                                    GridItem(.flexible(), spacing: Space.sm, alignment: .leading)],
                          alignment: .leading, spacing: Space.xs) {
                    ForEach(top) { row in
                        HStack(spacing: 6) {
                            // So a logo embarcada ou guardada: os tokens de outras carteiras nao saem em rajada (L2).
                            CoinLogo(coingeckoID: row.logoID, symbol: row.symbol, size: 20, ringColor: Palette.body,
                                     unverified: row.origin != nil, logoAsset: row.contractLogoAsset, storedOnly: true)
                            Text(verbatim: row.symbol).typeStyle(.label).foregroundStyle(Palette.inkSoft).lineLimit(1)
                            Text(hide ? Redaction.short : shown(row.countedValue ?? 0))
                                .typeStyle(.note).foregroundStyle(Palette.ink).lineLimit(1).minimumScaleFactor(0.7)
                        }
                    }
                }
            }
            if case .stale(let date) = subtotal.state {
                Text(WalletsAggregate.age(date)).typeStyle(.label).foregroundStyle(Palette.inkMuted)
            }
        }
    }
}
