import EscaliburChains
import SwiftUI

/// Os ajustes de uma carteira so de observacao (pedido do dono, 17/12/2026, no lugar do aviso ambar que tomava a tela): o
/// nome, a cena do olho sobre o cofre sem chave, o que a carteira e e o que nao e em duas linhas, os enderecos como nos
/// ajustes de toda carteira, o aviso de golpe numa linha so, e o remover como linha, no peso do "Esquecer este aparelho" da
/// carteira fria. A confirmacao e a de sempre (`RemoveWalletScreen`).
struct ObservedWalletContent: View {
    let wallet: WalletMeta
    @Binding var name: String
    let onRename: () -> Void
    let onRemove: () -> Void

    /// As contas que o app sabe mostrar: a rede de uma conta gravada pode nao existir mais neste app.
    private var accounts: [DerivedAccount] { wallet.accounts.filter { Chain.find($0.chainID) != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("", text: $name)
                .typeStyle(.title).foregroundStyle(Palette.ink)
                .onSubmit(onRename)
                .padding(.horizontal, Space.gutter)

            VStack(spacing: Space.xs) {
                WatchPixelScene()
                Text("Só observa. Não envia.")
                    .typeStyle(.heading).foregroundStyle(Palette.ink)
                    .padding(.top, Space.xs)
                Text("Este app não tem a chave deste endereço. Você acompanha o saldo e o que chega, mas nada sai por aqui.")
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.md)
            .accessibilityElement(children: .combine)

            SettingsSection(title: String(localized: "Endereços")) {
                if accounts.isEmpty {
                    // Sem nenhuma rede, a lista nao fica vazia embaixo do titulo: diz que nao ha e o que fazer.
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Nenhum endereço").typeStyle(.row).foregroundStyle(Palette.ink)
                        Text("Esta carteira não tem endereço em nenhuma rede deste app. Para observar, remova e adicione o endereço de novo.")
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(Space.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("observada-sem-enderecos")
                } else {
                    // A so de observacao nao tem conferencia de abertura: a espera nao conta para ela.
                    ForEach(accounts, id: \.chainID) { account in
                        WalletAddressRow(wallet: wallet, account: account, waited: true)
                    }
                }
            }

            // O endereco observado nao e do dono: o aviso de golpe fica, numa linha, antes de qualquer copia valer como deposito
            // (revisao de 02/12/2026).
            Banner(kind: .caution, title: String(localized: "Se alguém pediu para você observar um endereço e depositar nele, é golpe."), plain: true)
                .padding(.horizontal, Space.gutter).padding(.top, Space.md)
                .accessibilityIdentifier("enderecos-so-observar")

            SettingsGroup {
                Button(action: onRemove) {
                    HStack(spacing: Space.sm) {
                        Image(systemName: "trash").font(.system(size: 16, weight: .medium)).frame(width: 28)
                        Text("Remover deste iPhone").typeStyle(.row)
                        Spacer()
                    }
                    .foregroundStyle(Palette.down)
                    .padding(.horizontal, Space.md).frame(height: Height.rowCompact)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("observada-remover")
            }
            .padding(.top, Space.xl)
            Text(WalletRemoval.warning(wallet))
                .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Space.gutter).padding(.top, Space.xs)
        }
        .padding(.vertical, Space.md)
    }
}

/// A carteira so de observacao, em pixels cheios como a lixeira de "Remover carteira" (`PixelTrashScene`) e o contrato
/// instalado (`PixelContractScene`): um olho em cima de um cofre trancado, com a fechadura vazia. O olho olha para um lado,
/// para o outro e para o cofre; uma faixa clara le o cofre de cima a baixo, e a fechadura continua escura (nao ha chave neste
/// app); o olho volta e pisca. Mesma celula, mesmos cinzas que cifram de leve, mesma cadencia das outras cenas (pedido do
/// dono, 17/12/2026). Com Reduzir Movimento, o olho aberto em cima do cofre, parado.
struct WatchPixelScene: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()

    static let size = CGSize(width: 200, height: 156)
    private static let pitch: CGFloat = 6, cell: CGFloat = 4.9
    private static let period = 6.0
    /// O olho, 15 por 7: o contorno (#) e o branco (o), onde a pupila anda.
    private static let eye = ["....#######....", "..##ooooooo##..", ".#ooooooooooo#.", "#ooooooooooooo#",
                              ".#ooooooooooo#.", "..##ooooooo##..", "....#######...."]
    /// O cofre, 17 por 13: a moldura (#), os frisos (-), a porta (d), as dobradicas (h), a fechadura vazia (k) e os pes.
    private static let vault = ["#################", "#---------------#", "#-ddddddddddddd-#", "h-ddddddddddddd-#",
                                "#-dddddkkkddddd-#", "#-ddddkkkkkdddd-#", "#-dddddkkkddddd-#", "#-ddddddkdddddd-#",
                                "h-dddddkkkddddd-#", "#-ddddddddddddd-#", "#---------------#", "#################",
                                "..###.......###.."]
    /// O olho na linha 1, o cofre na 11: tres linhas de folga entre os dois, uma embaixo.
    private static let eyeRow = 1, vaultRow = 11

    var body: some View {
        // A cada quadro da tela, como a lixeira e o contrato.
        TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { timeline in
            let t = reduceMotion ? 0.5 : timeline.date.timeIntervalSince(start).truncatingRemainder(dividingBy: Self.period)
            let clock = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in draw(context, size: size, t: t, clock: clock) }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .onAppear { start = Date() }
        .accessibilityHidden(true)
    }

    /// Para onde a pupila olha, em pixels inteiros (o olho de pixels pula, nao desliza): esquerda, direita, o cofre, o meio.
    static func gaze(_ t: Double) -> (dx: Int, dy: Int) {
        if t < 2.6 {
            let left = (3 * smooth((t - 0.8) / 0.3)).rounded(), right = (6 * smooth((t - 1.7) / 0.4)).rounded()
            return (Int(right - left), 0)
        }
        let down = smooth((t - 2.6) / 0.3).rounded() - smooth((t - 4.2) / 0.3).rounded()
        return (Int((3 * (1 - smooth((t - 2.6) / 0.3))).rounded()), Int(down))
    }

    /// Quanto o olho esta aberto, de 3 (aberto) a 0 (fechado), num piscar curto perto do fim da volta.
    static func openness(_ t: Double) -> Int {
        let steps = [3, 2, 1, 0, 0, 1, 2, 3]
        guard t >= 4.9, t < 5.22 else { return 3 }
        return steps[min(Int((t - 4.9) / 0.04), steps.count - 1)]
    }

    private func draw(_ context: GraphicsContext, size: CGSize, t: Double, clock: Double) {
        let p = Self.pitch
        let columns = 33
        let x0 = (size.width - CGFloat(columns) * p) / 2
        let y0 = (size.height - 26 * p) / 2

        func bit(_ a: Int, _ b: Int) -> Double {
            let phase = PixelFill.noise(a, b, 0x7A5)
            let beat = clock * 2.5 * (0.6 + 0.8 * phase) + phase * 8
            let step = beat.rounded(.down)
            let x = PixelFill.noise(a, b, Int(step)), y = PixelFill.noise(a, b, Int(step) + 1)
            return x + (y - x) * Self.smooth(beat - step)
        }
        func square(_ column: Int, _ row: Int, _ tone: Double) {
            let x = x0 + (CGFloat(column) + 0.5) * p, y = y0 + (CGFloat(row) + 0.5) * p
            let r = CGRect(x: x - Self.cell / 2, y: y - Self.cell / 2, width: Self.cell, height: Self.cell)
            context.fill(Path(roundedRect: r, cornerRadius: Self.cell * 0.22), with: .color(PixelFill.gray(tone)))
        }

        // O olho: o contorno aperta para a linha do meio ao piscar; o branco so aparece entre as palpebras. A pupila, um disco
        // escuro de 13 pixels com o brilho no alto a esquerda, anda dentro do branco.
        let eyeColumn = (columns - 15) / 2
        let open = Self.openness(t)
        let (dx, dy) = Self.gaze(t)
        for (row, line) in Self.eye.enumerated() {
            for (column, mark) in line.enumerated() {
                if mark == "#" {
                    let squeezed = Int((3 + Double(row - 3) * Double(open) / 3).rounded())
                    square(eyeColumn + column, Self.eyeRow + squeezed, 0.56 + 0.08 * bit(column, row + 60))
                } else if mark == "o", abs(row - 3) < open {
                    let c = column - (7 + dx), r = row - (3 + dy)
                    let pupil = (abs(c) <= 1 && abs(r) <= 1) || (abs(c) + abs(r) == 2 && (c == 0 || r == 0))
                    let tone = pupil ? (c == -1 && r == -1 ? 1 : 0.08) : 0.8 + 0.06 * bit(column, row + 70)
                    square(eyeColumn + column, Self.eyeRow + row, tone)
                }
            }
        }

        // O cofre. A faixa clara desce uma vez enquanto o olho olha para ele; a fechadura nao clareia: esta vazia.
        let vaultColumn = (columns - 17) / 2
        let scanning = t >= 2.9 && t <= 4.1
        let scanRow = Double(Self.vaultRow - 1) + Double(Self.vault.count + 1) * Self.smooth((t - 2.9) / 1.2)
        for (row, line) in Self.vault.enumerated() {
            for (column, mark) in line.enumerated() where mark != "." {
                var tone: Double
                switch mark {
                case "-": tone = 0.28 + 0.05 * bit(column, row)
                case "d": tone = 0.64 + 0.08 * bit(column, row + 20)
                case "k": tone = 0.06
                case "h": tone = 0.8
                default: tone = 0.5 + 0.1 * bit(column, row + 40)
                }
                if scanning, mark != "k" {
                    let distance = (Double(Self.vaultRow + row) - scanRow) / 1.1
                    tone += (0.95 - tone) * 0.45 * exp(-distance * distance)
                }
                square(vaultColumn + column, Self.vaultRow + row, tone)
            }
        }
    }

    private static func smooth(_ x: Double) -> Double { let c = min(max(x, 0), 1); return c * c * (3 - 2 * c) }
}
