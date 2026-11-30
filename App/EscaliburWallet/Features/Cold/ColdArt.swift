import SwiftUI

/// O desenho da Escalibur Cold de frente (a Safe 7: tela em cima, queixo que afina embaixo), com a tela que o dono deve
/// ver nela, e o iPhone encostando quando a tela e de toque. Traco do app, sem foto: so o que ajuda a achar a tela certa.
struct ColdDeviceArt: View {
    enum Screen: Equatable {
        /// "Conectar um celular": a tela de encostar aberta.
        case connect(step: Int, of: Int?)
        /// "Receber foto": Menu, Tela inicial, Receber do celular (desde a 2.13.1.3).
        case receivePicture
        /// "Conectar ao app?" com o nome que o iPhone informou.
        case approve
        /// "Permitir que este celular leia os enderecos?"
        case allow
        /// "Encoste o celular" para entregar um pedido (assinar) ou conferir um endereco.
        case tapToSign(step: Int, of: Int, check: Bool = false)
        /// A revisao do envio no aparelho, com o deslizar para assinar.
        case review(amount: String, address: String)
        /// "Passphrase para assinar": o teclado do aparelho.
        case passphrase
        /// O alerta de risco do aparelho, com a origem "Avisado pelo app".
        case risk
        /// "Confira com o app": o endereco que o aparelho calculou.
        case compare(network: String, address: String)
    }

    let screen: Screen
    var withPhone = false
    var height: CGFloat = 230

    var body: some View {
        let w = height * 0.62
        ZStack {
            device(width: w)
            if withPhone {
                phone
                    .frame(width: height * 0.34, height: height * 0.68)
                    .rotationEffect(.degrees(-24))
                    .offset(x: w * 0.62, y: height * 0.06)
            }
        }
        .frame(width: withPhone ? w * 1.9 : w, height: height)
        .offset(x: withPhone ? -w * 0.2 : 0)
        .accessibilityHidden(true)
    }

    private func device(width w: CGFloat) -> some View {
        ZStack(alignment: .top) {
            ColdDeviceShape()
                .fill(LinearGradient(colors: [Color(hex: 0x2C2C31), Color(hex: 0x1C1C20)], startPoint: .top, endPoint: .bottom))
                .overlay(ColdDeviceShape().stroke(Palette.edgeStrong, lineWidth: 1))
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.black)
                .overlay(screenContent.padding(10), alignment: .topLeading)
                .frame(width: w * 0.86, height: height * 0.6)
                .padding(.top, w * 0.07)
        }
        .frame(width: w, height: height)
    }

    @ViewBuilder
    private var screenContent: some View {
        let small = Font.system(size: height * 0.036)
        let title = Font.system(size: height * 0.05, weight: .semibold)
        VStack(alignment: .leading, spacing: height * 0.02) {
            HStack {
                Spacer()
                Text(verbatim: "82%").font(.system(size: height * 0.03)).foregroundStyle(Palette.inkMuted)
            }
            switch screen {
            case .connect(let step, let total):
                Text("Conectar um celular").font(title).foregroundStyle(.white)
                Text("No app, toque em Conectar e encoste o celular aqui.").font(small).foregroundStyle(Palette.inkSoft)
                Spacer(minLength: 0)
                Image(systemName: "iphone.radiowaves.left.and.right").font(.system(size: height * 0.09)).foregroundStyle(Palette.inkSoft)
                    .frame(maxWidth: .infinity)
                Spacer(minLength: 0)
                Group {
                    if let total { Text("Toque \(step) de \(total)") } else { Text("Toque \(step)") }
                }
                .font(.system(size: height * 0.03)).foregroundStyle(Palette.inkSoft).frame(maxWidth: .infinity)
            case .receivePicture:
                Text("Receber foto").font(title).foregroundStyle(.white)
                Text("Encoste o celular conectado. A foto só é gravada depois que você confirmar aqui.").font(small).foregroundStyle(Palette.inkSoft)
                Spacer(minLength: 0)
                Image(systemName: "iphone.radiowaves.left.and.right").font(.system(size: height * 0.09)).foregroundStyle(Palette.inkSoft)
                    .frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            case .approve:
                Text("Conectar ao app?").font(title).foregroundStyle(.white)
                Text("Um celular quer se conectar a este aparelho.").font(small).foregroundStyle(Palette.inkSoft)
                Spacer(minLength: 0)
                Text("Nome informado pelo celular").font(small).foregroundStyle(Palette.inkMuted)
                Text(verbatim: "iPhone").font(.system(size: height * 0.042, weight: .semibold)).foregroundStyle(.white)
                Spacer(minLength: 0)
                buttons(String(localized: "Recusar"), String(localized: "Conectar"))
            case .allow:
                Text("Ler os endereços?").font(title).foregroundStyle(.white)
                Text("Este celular quer os endereços de cada rede. Só endereços: nada que mova valores.").font(small).foregroundStyle(Palette.inkSoft)
                Spacer(minLength: 0)
                buttons(String(localized: "Recusar"), String(localized: "Permitir"))
            case .tapToSign(let step, let total, let check):
                Text("Encoste o celular").font(title).foregroundStyle(.white)
                Text(check ? "Abra o pedido no app e encoste o celular nesta carteira." : "Abra o envio no app e encoste o celular nesta carteira.")
                    .font(small).foregroundStyle(Palette.inkSoft)
                tapGlyph
                Text("Toque \(step) de \(total)").font(.system(size: height * 0.03)).foregroundStyle(Palette.inkSoft).frame(maxWidth: .infinity)
            case .review(let amount, let address):
                Text("Enviar").font(small).foregroundStyle(Palette.inkSoft)
                Text(verbatim: amount).font(title).foregroundStyle(.white).minimumScaleFactor(0.6).lineLimit(1)
                VStack(spacing: height * 0.01) {
                    Text("Para").font(.system(size: height * 0.03)).foregroundStyle(Palette.inkMuted)
                    marked(address)
                }
                .padding(height * 0.025)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(hex: 0x1C1C20)))
                Spacer(minLength: 0)
                slider(String(localized: "Assinar"))
            case .passphrase:
                Text("Passphrase para assinar").font(title).foregroundStyle(.white).multilineTextAlignment(.center).frame(maxWidth: .infinity)
                keypad
            case .risk:
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: height * 0.03))
                    Text("Risco alto").font(.system(size: height * 0.034, weight: .semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Palette.down)
                .padding(height * 0.015)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Palette.downTint))
                Text("Avisado pelo app").font(.system(size: height * 0.028)).foregroundStyle(Palette.inkMuted)
                Text("Este endereço está numa lista de golpes. O que você enviar não volta.").font(small).foregroundStyle(.white)
                Spacer(minLength: 0)
                Text("Continuar mesmo assim").font(.system(size: height * 0.03)).foregroundStyle(Palette.inkSoft).frame(maxWidth: .infinity)
                Text("Recusar").font(.system(size: height * 0.034, weight: .semibold)).foregroundStyle(Palette.onAccent)
                    .frame(maxWidth: .infinity).frame(height: height * 0.08).background(Capsule().fill(Palette.inkSoft))
            case .compare(let network, let address):
                Text("Confira com o app").font(title).foregroundStyle(.white)
                VStack(spacing: height * 0.01) {
                    Text(verbatim: network).font(.system(size: height * 0.028)).foregroundStyle(Palette.inkMuted)
                    marked(address)
                }
                .padding(height * 0.025)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(hex: 0x1C1C20)))
                Spacer(minLength: 0)
                Text("Concluir").font(.system(size: height * 0.034, weight: .semibold)).foregroundStyle(Palette.onAccent)
                    .frame(maxWidth: .infinity).frame(height: height * 0.08).background(Capsule().fill(Palette.inkSoft))
            }
        }
        .lineLimit(4)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// O desenho do celular encostando, no meio da tela de encostar.
    private var tapGlyph: some View {
        VStack {
            Spacer(minLength: 0)
            Image(systemName: "iphone.radiowaves.left.and.right").font(.system(size: height * 0.09)).foregroundStyle(Palette.inkSoft)
                .frame(maxWidth: .infinity)
            Spacer(minLength: 0)
        }
    }

    /// O endereco em mono pequeno, com as pontas em amarelo, como o aparelho mostra.
    private func marked(_ address: String) -> some View {
        let (blocks, highlighted) = AddressBlocks.blocks(address)
        var text = AttributedString()
        for (index, block) in blocks.enumerated() {
            var part = AttributedString(block + (index == blocks.count - 1 ? "" : " "))
            part.foregroundColor = highlighted.contains(index) ? Palette.highlight : Color.white
            text += part
        }
        return Text(text).font(.system(size: height * 0.032, weight: .semibold, design: .monospaced))
            .multilineTextAlignment(.center).lineLimit(4).fixedSize(horizontal: false, vertical: true)
    }

    /// O deslizar do aparelho (so o desenho).
    private func slider(_ label: String) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Palette.control)
            Text(label).font(.system(size: height * 0.03, weight: .semibold)).foregroundStyle(.white).frame(maxWidth: .infinity)
            Circle().fill(.white).frame(width: height * 0.07, height: height * 0.07).padding(.leading, height * 0.008)
        }
        .frame(height: height * 0.085)
    }

    /// O teclado da passphrase (so o desenho).
    private var keypad: some View {
        VStack(spacing: height * 0.012) {
            HStack(spacing: height * 0.012) {
                RoundedRectangle(cornerRadius: 3).fill(Color(hex: 0x2A2A30)).frame(height: height * 0.05)
                RoundedRectangle(cornerRadius: 3).fill(Color(hex: 0x2A2A30)).frame(width: height * 0.08, height: height * 0.05)
            }
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: height * 0.012) {
                    ForEach(0..<3, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 3).fill(Color(hex: 0x26262B)).frame(height: height * 0.055)
                    }
                }
            }
        }
        .padding(.top, height * 0.01)
    }

    private func buttons(_ no: String, _ yes: String) -> some View {
        HStack(spacing: 6) {
            Text(no).font(.system(size: height * 0.034, weight: .semibold)).foregroundStyle(.white)
                .frame(maxWidth: .infinity).frame(height: height * 0.09).background(Capsule().fill(Palette.control))
            Text(yes).font(.system(size: height * 0.034, weight: .semibold)).foregroundStyle(Palette.onAccent)
                .frame(maxWidth: .infinity).frame(height: height * 0.09).background(Capsule().fill(Palette.accent))
        }
    }

    private var phone: some View {
        RoundedRectangle(cornerRadius: height * 0.06, style: .continuous)
            .fill(Color(hex: 0x141417))
            .overlay(RoundedRectangle(cornerRadius: height * 0.06, style: .continuous).stroke(Palette.edgeStrong, lineWidth: 1.5))
            .overlay(alignment: .top) {
                Capsule().fill(Color.black).frame(width: height * 0.09, height: height * 0.025).padding(.top, height * 0.025)
            }
    }
}

/// O contorno do aparelho: retangulo de cantos redondos em cima, e um queixo que afina ate a base.
struct ColdDeviceShape: Shape {
    func path(in rect: CGRect) -> Path {
        let r = rect.width * 0.12
        let shoulder = rect.minY + rect.height * 0.74
        let inset = rect.width * 0.17
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: shoulder))
        p.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.maxY - r * 0.6))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - inset - r * 0.6, y: rect.maxY), control: CGPoint(x: rect.maxX - inset, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + inset + r * 0.6, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.minX + inset, y: rect.maxY - r * 0.6), control: CGPoint(x: rect.minX + inset, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: shoulder))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

/// O selo redondo das telas de aviso (erro, sem NFC, ocupado), centralizado com o titulo e o texto.
struct ColdSeal: View {
    let systemImage: String
    var tint: Color = Palette.ink
    var fill: Color = Palette.rail

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 30, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 90, height: 90)
            .background(Circle().fill(fill))
            .accessibilityHidden(true)
    }
}

/// O botao redondo de fechar ou voltar, no canto de cima, como nas telas de toque da galeria.
struct ColdCornerButton: View {
    let systemImage: String
    let label: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Palette.ink)
                .frame(width: 40, height: 40)
                .background(Circle().fill(Palette.rail))
                .frame(width: Height.touch, height: Height.touch)
        }
        .accessibilityLabel(label)
    }
}
