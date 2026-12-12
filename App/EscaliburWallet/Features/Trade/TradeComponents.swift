import EscaliburEngines
import EscaliburChains
import EscaliburCore
import SwiftUI

/// O logo de quem executa a troca ou a ponte. Todos embarcados: os de quem tem token pelo
/// tools/baixar-logos.py (o UNI para a Uniswap, o SHIB para a ShibaSwap, o ACX para o Across, o
/// USDT0 para a ponte da Tether); os de LI.FI, De¹ e Circle, que nao tem token, do site de cada
/// um, conferidos a mao (pedido do dono, 23/10/2026); o da 1inch, que no CoinGecko e um quadrado preto, da lista de
/// logos da Trust Wallet, remontado pelo sips no sandbox e conferido a mao (07/12/2026). Nome desconhecido: a inicial num disco.
struct ProviderLogo: View {
    let name: String
    var size: CGFloat = 18

    private var assetName: String? {
        let key = name.lowercased()
        // A da PancakeSwap e o coelho oficial dela sobre o azul da marca (pedido do dono,
        // 17/10/2026), como a da CoW.
        for (needle, asset) in [("1inch", "provedor-1inch"), ("velora", "provedor-velora"), ("kyber", "provedor-kyberswap"), ("cow", "provedor-cow"), ("jupiter", "provedor-jupiter"),
                                ("pancake", "provedor-pancakeswap"), ("uniswap", "provedor-uniswap"), ("shiba", "provedor-shibaswap"),
                                ("li.fi", "provedor-lifi"), ("lifi", "provedor-lifi"), ("de¹", "provedor-de1"), ("de1", "provedor-de1"),
                                ("across", "provedor-across"), ("circle", "provedor-circle"), ("cctp", "provedor-circle"), ("usdt0", "provedor-usdt0")]
            where key.contains(needle) { return asset }
        if key.contains("stellar") { return "rede-stellar" }
        if key.contains("xrp") { return "rede-xrpl" }
        return nil
    }

    var body: some View {
        Group {
            if assetName == "provedor-pancakeswap", let image = UIImage(named: "provedor-pancakeswap") {
                // O coelho vem sem fundo: o disco azul da marca por tras, e as orelhas inteiras.
                Image(uiImage: image).resizable().interpolation(.high).scaledToFit()
                    .frame(width: size * 0.68, height: size * 0.68)
                    .offset(y: -size * 0.02)
                    .frame(width: size, height: size)
                    .background(Circle().fill(Color(hex: 0x1FC7D4)))
            } else if let assetName, let image = UIImage(named: assetName) {
                Image(uiImage: image).resizable().interpolation(.high).scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                Text(String(name.prefix(1)).uppercased())
                    .font(.system(size: size * 0.55, weight: .bold))
                    .foregroundStyle(Palette.ink)
                    .frame(width: size, height: size)
                    .background(Circle().fill(Palette.control))
            }
        }
        .accessibilityHidden(true)
    }
}

/// As logos redondas de onde a ordem limite fica (pedido do dono, 07/12/2026): a da 1inch, a da CoW, ou as duas
/// sobrepostas em "Nas duas".
struct VenueLogos: View {
    let venue: LimitOrderVenue
    var size: CGFloat = 16

    var body: some View {
        HStack(spacing: -size * 0.3) {
            if venue != .cow { ProviderLogo(name: "1inch", size: size) }
            if venue != .oneInch { ProviderLogo(name: "CoW", size: size) }
        }
        .accessibilityHidden(true)
    }
}

/// A rede da troca, num menu: capsula com o selo da rede, o nome e a seta.
struct NetworkMenu: View {
    let chains: [Chain]
    let selected: Chain
    let onSelect: (Chain) -> Void
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            HStack(spacing: 6) {
                NetworkBadge(chain: selected, size: 20, ring: .clear)
                Text(selected.name).typeStyle(.label).foregroundStyle(Palette.ink).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold)).foregroundStyle(Palette.inkSoft)
            }
            .padding(.leading, 6).padding(.trailing, 12)
            .frame(minHeight: 36)
            .background(Capsule(style: .continuous).fill(Palette.body)
                .overlay(Capsule(style: .continuous).strokeBorder(Palette.edge, lineWidth: 1)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Rede: \(selected.name)")
        // Lista propria no lugar do Menu do sistema: o Menu nao mostra o logo redondo de
        // cada rede, e escolher rede e justamente reconhecer o logo.
        .popover(isPresented: $open, arrowEdge: .top) {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(chains) { chain in
                        Button {
                            open = false
                            onSelect(chain)
                        } label: {
                            HStack(spacing: Space.sm) {
                                NetworkBadge(chain: chain, size: 28, ring: .clear)
                                Text(chain.name).typeStyle(.row).foregroundStyle(Palette.ink)
                                Spacer(minLength: Space.sm)
                                if chain == selected {
                                    Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.ink)
                                }
                            }
                            .padding(.horizontal, Space.md)
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RowStyle())
                        .accessibilityLabel(chain.name)
                        .accessibilityAddTraits(chain == selected ? .isSelected : [])
                    }
                }
                .padding(.vertical, Space.xs)
            }
            .frame(width: 250)
            .frame(maxHeight: 440)
            .presentationCompactAdaptation(.popover)
            .presentationBackground(Palette.body)
        }
    }
}

/// Uma barra que brilha enquanto a cotacao chega: o lugar do numero, sem numero falso. O
/// brilho segue o relogio, e nao o momento em que a barra apareceu: todas as barras da tela
/// passam juntas (pedido do dono, 16/10/2026).
struct ShimmerBar: View {
    var width: CGFloat = 150
    var height: CGFloat = 26
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let period = 1.1

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.period) / Self.period
            let phase = reduceMotion ? -1 : -1 + 2.4 * t
            Capsule(style: .continuous)
                .fill(Palette.rail)
                .overlay {
                    GeometryReader { geometry in
                        LinearGradient(colors: [.clear, Palette.edgeStrong.opacity(0.9), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: geometry.size.width * 0.6)
                            .offset(x: phase * geometry.size.width)
                    }
                    .clipShape(Capsule(style: .continuous))
                }
        }
        .frame(width: width, height: height)
        .accessibilityLabel("Buscando cotação")
    }
}

/// Tolerancia de preco num controle deslizante, de 0,1% a 10% (ate 3% antes de 17/10/2026:
/// token com taxa na transferencia so passa com mais folga, pedido do dono).
///
/// O preenchimento cresce com mola ao mudar, sempre na tinta do app: monocromatico como o
/// resto (pedido do dono, 23/10/2026: o mesmo controle, "so tirando as cores"; antes ele ia
/// do branco ao amarelo e ao rosa, com uma passada de luz no maximo). Embaixo, o que cada
/// faixa troca: tolerancia maior passa com mercado agitado ou pouca liquidez, e em troca
/// aceita receber menos e atrai robos.
struct SlippageSlider: View {
    @Binding var basisPoints: Int
    /// Com ele, a ponta esquerda do controle e "Auto": a tolerancia sai de
    /// `AutoSlippage` a cada cotacao, e `autoValue` e a de agora.
    var automatic: Binding<Bool>? = nil
    var autoValue: Int = AutoSlippage.floor
    @State private var shown: CGFloat = 0
    @State private var dragging = false

    nonisolated static let range: ClosedRange<Int> = 10...1_000
    nonisolated static let step = 10
    /// Marcas de referencia, em pontos-base: 0,1%, 0,5%, 1%, 3% e 10%.
    nonisolated static let marks = [10, 50, 100, 300, 1_000]

    /// As marcas ficam a distancias iguais e a escala e linear entre duas vizinhas: o
    /// trecho baixo, onde a tolerancia importa mais, ganha mais espaco para o dedo.
    nonisolated static func position(_ bps: Int) -> CGFloat {
        let value = Double(min(max(bps, range.lowerBound), range.upperBound))
        let segments = Double(marks.count - 1)
        for index in 0..<(marks.count - 1) where value <= Double(marks[index + 1]) {
            let low = Double(marks[index]), high = Double(marks[index + 1])
            return CGFloat((Double(index) + (value - low) / (high - low)) / segments)
        }
        return 1
    }

    /// O inverso de `position`, ja no passo de 0,1%.
    nonisolated static func value(at ratio: Double) -> Int {
        let x = min(max(ratio, 0), 1) * Double(marks.count - 1)
        let index = min(Int(x), marks.count - 2)
        let raw = Double(marks[index]) + (x - Double(index)) * Double(marks[index + 1] - marks[index])
        let snapped = Int((raw / Double(step)).rounded()) * step
        return min(max(snapped, range.lowerBound), range.upperBound)
    }

    static func label(_ bps: Int) -> String {
        String(localized: "\(Fmt.grouped(Double(bps) / 100, fractionDigits: 2, trimZeros: true))%")
    }

    private var isAuto: Bool { automatic?.wrappedValue == true }

    private var fraction: CGFloat { isAuto ? 0 : Self.position(basisPoints) }

    private func markLabel(_ mark: Int) -> String {
        automatic != nil && mark == Self.marks.first ? String(localized: "Auto") : Self.label(mark)
    }

    private var percentText: String {
        isAuto ? String(localized: "Auto · \(Self.label(autoValue))") : Self.label(basisPoints)
    }

    /// Muda para o valor do controle; a ponta esquerda, com o automatico disponivel, e
    /// "Auto".
    private func choose(_ value: Int) {
        if let automatic, value <= Self.range.lowerBound {
            automatic.wrappedValue = true
        } else {
            automatic?.wrappedValue = false
            basisPoints = value
        }
    }

    private var explanation: String {
        if isAuto {
            // Curto e sem o amarelo (pedido do dono, 17/10/2026).
            return String(localized: "A menor que costuma passar para este par, recalculada a cada cotação.")
        }
        switch basisPoints {
        case ..<30:
            return String(localized: "Protege mais o preço, mas a troca pode falhar se o mercado se mexer, e a taxa da rede é cobrada mesmo assim.")
        case ..<101:
            return String(localized: "Equilíbrio: passa na maioria das trocas sem deixar espaço grande para robôs.")
        case ..<301:
            return String(localized: "Passa mesmo com o mercado agitado ou com pouca liquidez. Em troca, você aceita receber até \(percentText) a menos, e robôs podem explorar essa diferença.")
        default:
            return String(localized: "Só para token com taxa na transferência ou liquidez muito baixa. Você aceita receber até \(percentText) a menos, e robôs podem explorar essa diferença.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack {
                Text("Tolerância de preço").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                Spacer()
                Text(percentText).typeStyle(.row).foregroundStyle(Palette.ink)
                    .contentTransition(.numericText(value: Double(basisPoints)))
            }
            GeometryReader { geometry in
                let width = geometry.size.width
                let knob: CGFloat = dragging ? 30 : 24
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous).fill(Palette.rail).frame(height: 6)
                    Capsule(style: .continuous).fill(Palette.ink)
                        .frame(width: max(6, shown * width), height: 6)
                    // As marcas de referencia, sobre o trilho.
                    ForEach(Self.marks, id: \.self) { mark in
                        Circle()
                            .fill(mark <= basisPoints ? Palette.void.opacity(0.35) : Palette.edgeStrong)
                            .frame(width: 4, height: 4)
                            .offset(x: Self.position(mark) * width - 2)
                    }
                    Circle()
                        .fill(Palette.ink)
                        .frame(width: knob, height: knob)
                        .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                        .offset(x: max(0, min(width - knob, shown * width - knob / 2)))
                }
                .frame(height: 34)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            // Arrastando, o botao fica embaixo do dedo, sem animacao: a mola
                            // que segue o valor deixava o botao atrasado (relatado no iPhone).
                            let ratio = min(max(value.location.x / width, 0), 1)
                            var instant = Transaction()
                            instant.disablesAnimations = true
                            withTransaction(instant) {
                                dragging = true
                                shown = ratio
                            }
                            choose(Self.value(at: Double(ratio)))
                        }
                        .onEnded { _ in
                            // Ao soltar, assenta no passo de 0,1% escolhido.
                            withAnimation(.easeOut(duration: 0.12)) {
                                dragging = false
                                shown = fraction
                            }
                        }
                )
            }
            .frame(height: 34)
            // Os rotulos das marcas: tocar leva direto ao valor.
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .topLeading) {
                    ForEach(Self.marks, id: \.self) { mark in
                        Button { choose(mark) } label: {
                            Text(markLabel(mark))
                                .typeStyle(.note)
                                .foregroundStyle((isAuto ? mark == Self.marks.first : mark == basisPoints) ? Palette.ink : Palette.inkMuted)
                                .fixedSize()
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .alignmentGuide(.leading) { d in
                            let x = Self.position(mark) * width
                            // A primeira e a ultima ficam dentro da borda.
                            if mark == Self.marks.first { return 0 }
                            if mark == Self.marks.last { return d.width - width }
                            return d.width / 2 - x
                        }
                        .accessibilityHidden(true)
                    }
                }
            }
            .frame(height: 24)
            // A explicacao em cinza, sem cor de alerta: o texto ja diz o que se troca.
            Text(explanation).typeStyle(.note).foregroundStyle(Palette.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
                .animation(Motion.fade, value: explanation)
        }
        .onAppear {
            // O preenchimento entra correndo da esquerda ate o valor.
            withAnimation(.spring(response: 0.7, dampingFraction: 0.8).delay(0.1)) { shown = fraction }
        }
        .onChange(of: basisPoints) { _, _ in
            // So o toque numa marca anima; o arrasto ja posicionou o botao.
            guard !dragging else { return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { shown = fraction }
        }
        .onChange(of: isAuto) { _, _ in
            guard !dragging else { return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { shown = fraction }
        }
        .sensoryFeedback(.selection, trigger: basisPoints)
        .sensoryFeedback(.selection, trigger: isAuto)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tolerância de preço")
        .accessibilityValue(percentText)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: choose(isAuto ? Self.range.lowerBound + Self.step : min(basisPoints + Self.step, Self.range.upperBound))
            case .decrement: choose(isAuto ? Self.range.lowerBound : max(basisPoints - Self.step, Self.range.lowerBound))
            @unknown default: break
            }
        }
    }
}

/// Enquanto a troca (ou o cancelamento) e montada ou enviada: as duas moedas nas pontas
/// de um arco, e um cometa lima com rastro correndo de uma para a outra. Quando ele chega,
/// uma onda sai da moeda de destino. No cancelamento o cometa volta para a moeda vendida
/// (o valor fica na carteira) e a outra fica apagada.
///
/// Tudo sai de um relogio de quadros (`TimelineView` com `Canvas`), sem animacao
/// implicita: a que repete para sempre, ligada no `onAppear`, pegava carona na transicao
/// da tela e fazia o desenho inteiro deslizar. Cores chapadas, sem brilho.
struct SwapProcessingIndicator: View {
    let sell: Asset?
    let buy: Asset?
    var cancelling = false
    /// No envio nao ha moeda do outro lado: o destino e este simbolo num circulo.
    var destinationSymbol: String? = nil
    /// Parado: so o arco e as moedas, sem cometa. A ponte que terminou sem entrega fica assim.
    var still = false

    static let period = 1.6
    static let logoSize: CGFloat = 56
    static let width: CGFloat = 280
    /// Quanto o topo do arco fica acima do centro das moedas.
    static let rise: CGFloat = 68
    /// Folga acima do arco para a cabeca do cometa.
    static let headroom: CGFloat = 8
    /// A caixa vai do topo do arco ao pe das moedas: centralizar a figura centraliza o
    /// que se ve, sem vazio em cima.
    static let height = headroom + rise + logoSize / 2
    /// A onda de chegada passa da caixa; o desenho tem esta sobra em volta, fora do layout.
    static let bleed: CGFloat = 24

    var body: some View {
        TimelineView(.animation(paused: still)) { context in
            let time = still ? 0 : context.date.timeIntervalSinceReferenceDate
            let cycle = time.truncatingRemainder(dividingBy: Self.period) / Self.period
            let inset = Self.logoSize / 2
            let base = Self.bleed + Self.headroom + Self.rise
            let start = CGPoint(x: Self.bleed + inset, y: base)
            let end = CGPoint(x: Self.bleed + Self.width - inset, y: base)
            // O topo de uma curva quadratica simetrica fica na metade do caminho ate o controle.
            let control = CGPoint(x: Self.bleed + Self.width / 2, y: base - 2 * Self.rise)
            ZStack {
                Canvas { context, _ in
                    var arc = Path()
                    arc.move(to: start)
                    arc.addQuadCurve(to: end, control: control)
                    context.stroke(arc, with: .color(Palette.edgeStrong), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [3, 6]))
                    if !still { Self.drawComet(context, cycle: cycle, start: start, control: control, end: end, cancelling: cancelling) }
                }
                logo(sell)
                    .scaleEffect(1 + 0.03 * CGFloat(sin(time * 2 * .pi / 2.2)))
                    .position(start)
                Group {
                    if let destinationSymbol, buy == nil { destination(destinationSymbol) } else { logo(buy) }
                }
                    .scaleEffect(1 + 0.03 * CGFloat(sin(time * 2 * .pi / 2.2 + .pi)))
                    .opacity(cancelling ? 0.35 : 1)
                    .position(end)
            }
            .frame(width: Self.width + 2 * Self.bleed, height: Self.height + 2 * Self.bleed)
            .padding(-Self.bleed)
        }
        .frame(width: Self.width, height: Self.height)
        .accessibilityHidden(true)
    }

    /// Ponto do arco em `t` (0 na moeda vendida, 1 na comprada).
    static func point(_ t: Double, _ start: CGPoint, _ control: CGPoint, _ end: CGPoint) -> CGPoint {
        let u = 1 - t
        return CGPoint(x: u * u * start.x + 2 * u * t * control.x + t * t * end.x,
                       y: u * u * start.y + 2 * u * t * control.y + t * t * end.y)
    }

    /// Sai devagar, corre no meio, chega devagar.
    static func ease(_ x: Double) -> Double { x * x * (3 - 2 * x) }

    static func drawComet(_ context: GraphicsContext, cycle: Double, start: CGPoint, control: CGPoint, end: CGPoint, cancelling: Bool) {
        // O cometa corre nos primeiros 80% do ciclo; a onda ocupa o resto.
        let travel = min(1, cycle / 0.8)
        // Na troca, da moeda vendida para a comprada; no cancelamento, do meio do
        // caminho de volta para a vendida.
        let head = cancelling ? 0.7 * (1 - ease(travel)) : ease(travel)
        let direction = cancelling ? 1.0 : -1.0
        if cycle < 0.8 {
            for k in 0..<14 {
                let t = head + direction * Double(k) * 0.022
                guard (0...1).contains(t) else { continue }
                let center = point(t, start, control, end)
                let radius = max(1, 5.5 - CGFloat(k) * 0.35)
                let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                context.fill(Path(ellipseIn: rect), with: .color(Palette.accent.opacity(1 - Double(k) / 14)))
            }
        } else {
            let wave = (cycle - 0.8) / 0.2
            let target = cancelling ? start : end
            let radius = logoSize / 2 + 2 + CGFloat(wave) * 16
            let rect = CGRect(x: target.x - radius, y: target.y - radius, width: radius * 2, height: radius * 2)
            context.stroke(Path(ellipseIn: rect), with: .color(Palette.accent.opacity(1 - wave)), lineWidth: 2)
        }
    }

    private func destination(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 22, weight: .semibold)).foregroundStyle(Palette.ink)
            .frame(width: Self.logoSize, height: Self.logoSize)
            .background(Circle().fill(Palette.rail))
            .overlay(Circle().stroke(Palette.edgeStrong, lineWidth: 1))
    }

    private func logo(_ asset: Asset?) -> some View {
        let unverified = asset?.origin != nil
        return CoinLogo(coingeckoID: asset?.coingeckoID, symbol: asset?.symbol ?? "", size: Self.logoSize, network: asset?.chain,
                        ringColor: Palette.void, unverified: unverified, logoAsset: unverified ? asset : nil)
    }
}

/// A troca na revisao: a moeda que sai, uma seta, a que entra, com os valores do plano.
struct TradeDirectionHeader: View {
    let sell: Asset?
    let buy: Asset?
    let sellAmount: BigUInt?
    let buyMinimum: BigUInt?

    var body: some View {
        HStack(alignment: .top, spacing: Space.sm) {
            side(sell, amount: sellAmount, prefix: "")
            Image(systemName: "arrow.forward")
                .font(.system(size: 18, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                .frame(width: 36, height: 52)
            side(buy, amount: buyMinimum, prefix: String(localized: "no mínimo "))
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func side(_ asset: Asset?, amount: BigUInt?, prefix: String) -> some View {
        let unverified = asset?.origin != nil
        return VStack(spacing: Space.xs) {
            CoinLogo(coingeckoID: asset?.coingeckoID, symbol: asset?.symbol ?? "", size: 52, network: asset?.chain,
                     unverified: unverified, logoAsset: unverified ? asset : nil)
            if let asset, let amount {
                Text(prefix + Fmt.crypto(amount, decimals: asset.decimals, symbol: asset.symbol))
                    .typeStyle(.note).foregroundStyle(Palette.ink).multilineTextAlignment(.center)
                    .lineLimit(2).minimumScaleFactor(0.7)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// O que pode ir para a troca. A lista conferida, em toda rede com troca; e, nas redes
/// EVM e na Solana, o token fora da lista que a carteira tem (sem suspeita) e a moeda
/// que o dono adicionou: se os provedores tem rota, a troca existe. O motor confere as
/// casas na rede e simula em duas fontes antes de qualquer assinatura.
enum TradeAccess {
    /// `buying`: o lado comprado. Na Solana o token fora da lista so pode ser vendido: o motor recusa a compra dele em todo
    /// plano, e oferecer levava o dono ate a revisao para parar ali (pentest final, C7).
    static func supportsUnlisted(_ chain: Chain, buying: Bool = false) -> Bool {
        guard TradeEngines.engine(for: chain) != nil else { return false }
        return chain.family == .evm || (chain.family == .solana && !buying)
    }

    static func allows(_ asset: Asset) -> Bool {
        guard let chain = asset.chain, TradeEngines.engine(for: chain) != nil else { return false }
        return asset.origin == nil || supportsUnlisted(chain)
    }
}

/// O selo de "ordem criada": um circulo que gira no eixo vertical como uma moeda jogada,
/// com a logo da moeda da ordem de um lado e o checkmark em verde do outro (pedido do
/// dono, 14/10/2026). Gira rapido tres
/// vezes ao aparecer e depois vira devagar de tempos em tempos. Com "reduzir movimento",
/// fica parado no checkmark.
struct CoinFlipBadge: View {
    let asset: Asset?
    var size: CGFloat = 112
    /// O selo da rede sobre a moeda. O envio concluido mostra so a moeda (pedido do dono,
    /// 23/10/2026).
    var showsNetwork = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var angle: Double = 0

    /// O lado de cima e o da logo quando o angulo esta perto de 0, 360, 720...
    private var showsCoin: Bool {
        let turn = angle.truncatingRemainder(dividingBy: 360)
        return turn < 90 || turn > 270
    }

    var body: some View {
        ZStack {
            Circle().fill(Palette.body)
                .overlay(Circle().stroke(Palette.edgeStrong, lineWidth: 1))
            if showsCoin {
                if let asset {
                    CoinLogo(coingeckoID: asset.coingeckoID, symbol: asset.symbol, size: size * 0.72, network: showsNetwork ? asset.chain : nil,
                             ringColor: Palette.body, unverified: asset.origin != nil, logoAsset: asset.origin != nil ? asset : nil)
                }
            } else {
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.42, weight: .bold))
                    .foregroundStyle(Palette.onLime)
                    .frame(width: size, height: size)
                    .background(Circle().fill(Palette.up))
                    // O verso de um giro em Y aparece espelhado: desfaz o espelho.
                    .rotation3DEffect(.degrees(180), axis: (x: 0, y: 1, z: 0))
            }
        }
        .frame(width: size, height: size)
        .rotation3DEffect(.degrees(angle), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
        .shadow(color: Palette.up.opacity(showsCoin ? 0 : 0.3), radius: 24)
        .accessibilityElement()
        .accessibilityLabel("Concluído")
        .task {
            guard !reduceMotion else {
                angle = 180
                return
            }
            // Jogada: tres voltas e meia, terminando no checkmark.
            withAnimation(.timingCurve(0.2, 0.8, 0.25, 1, duration: 1.6)) { angle = 1080 + 180 }
            try? await Task.sleep(for: .seconds(2.6))
            // Depois, vira devagar: mostra a moeda, volta ao checkmark.
            while !Task.isCancelled {
                withAnimation(.easeInOut(duration: 0.7)) { angle += 180 }
                try? await Task.sleep(for: .seconds(1.6))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.7)) { angle += 180 }
                try? await Task.sleep(for: .seconds(3.2))
            }
        }
    }
}

// MARK: Autorizacoes (08/12/2026)

/// As autorizacoes de token que estao valendo nesta carteira, nos contratos que a carteira usa (routers da troca, CoW,
/// 1inch, Permit2, pontes), com Retirar: `approve(spender, 0)`, pela mesma revisao e assinatura da troca. A leitura e o
/// maior de duas fontes (`TradeStateReader.allowances`), e a retirada le de novo e simula antes de montar. Os tokens lidos: os que a
/// carteira tem, os que ja trocou e as moedas adicionadas. Na Escalibur Cold, o aparelho assina o `approve(spender, 0)`
/// como faz com o zerar antes do USDT.
struct AllowancesView: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    @State private var found: [TradeAllowance] = []
    @State private var loading = true
    @State private var unread: [String] = []
    @State private var reviewing: TradeReviewFlow.Item?
    /// As autorizacoes que uma ordem aberta usa (`SignedOrders.usedByOpenOrder`): a linha e a revisao da retirada avisam.
    @State private var inUse: Set<String> = []
    /// A2 (caca de bugs de 09/12/2026): o que cada linha oferece, decidido com as ordens que o `load()` acabou de ler, da
    /// carteira em uso (`SignedOrders.allowanceOffer`, a mesma regra do Android). Antes vinha do livro da aba Trocar, que so
    /// ela preenche e que nao e separado por carteira.
    @State private var offers: [String: SignedOrders.AllowanceOffer] = [:]

    private var wallet: WalletMeta? { session.selectedWallet }
    private var chains: [Chain] {
        guard let wallet else { return [] }
        let disabled = session.metadata.settings.disabledChainIDs
        return TradeEngines.chains.filter { $0.family == .evm && !disabled.contains($0.id) && wallet.account($0) != nil }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(spacing: Space.xs) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 26, weight: .semibold)).foregroundStyle(Palette.ink)
                        .frame(width: 64, height: 64).background(Circle().fill(Palette.control))
                    Text("Autorizações").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.xs)
                    // M3 (revisao final de 08/12/2026): a tela so le os contratos que a Escalibur usa (`TradeAllowanceSpenders.known`), e diz isso.
                    Text("Contratos que a Escalibur usa e que podem gastar um token seu. Retirar custa a taxa de uma transação.")
                        .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity).multilineTextAlignment(.center)
                .padding(.horizontal, Space.gutter).padding(.top, Space.md)

                if loading {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, Space.xl)
                } else {
                    if found.isEmpty, unread.isEmpty {
                        Text("Nenhuma autorização aos contratos que a Escalibur usa.")
                            .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                            .frame(maxWidth: .infinity).padding(.top, Space.xl)
                    }
                    ForEach(chains.filter { chain in found.contains { $0.asset.chainID == chain.id } }, id: \.id) { chain in
                        SettingsSection(title: chain.name) {
                            ForEach(found.filter { $0.asset.chainID == chain.id }) { allowance in row(allowance, chain: chain) }
                        }
                    }
                    if !unread.isEmpty {
                        Banner(kind: .caution, title: String(localized: "Não deu para ler agora: \(unread.joined(separator: ", "))."))
                            .padding(.horizontal, Space.gutter).padding(.top, Space.lg)
                        SecondaryButton(title: String(localized: "Tentar de novo")) { Task { await load() } }
                            .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                    }
                }
            }
            .padding(.bottom, Space.lg)
        }
        .refreshable { await load() }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle("")
        .task { await load() }
        // Outra carteira: a lista e os botoes sao dela, lidos de novo.
        .onChange(of: wallet?.id) { _, _ in
            found = []
            offers = [:]
            inUse = []
            unread = []
            Task { await load() }
        }
        .fullScreenCover(item: $reviewing) { item in
            TradeReviewFlow(item: item) { completed in
                reviewing = nil
                if completed { Task { await load() } }
            }
        }
    }

    private func row(_ allowance: TradeAllowance, chain: Chain) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(allowance.asset.symbol).typeStyle(.row).foregroundStyle(Palette.ink)
                Spacer(minLength: Space.sm)
                Text(allowance.amountText).typeStyle(.note).foregroundStyle(Palette.ink)
            }
            Text(verbatim: "\(allowance.spenderName) · \(Fmt.address(allowance.spender.checksummed, chain: chain))")
                .typeStyle(.note).foregroundStyle(Palette.inkSoft)
            // Retirar esta impede uma ordem aberta de executar, e nenhum livro avisa (o mesmo texto do Android).
            if inUse.contains(allowance.id) {
                Text(SignedOrders.allowanceInUseNote)
                    .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("autorizacao-ordem-aberta")
            }
            if wallet?.trades(on: chain) == true {
                // Item 4 (08/12/2026): a do livro de ordem limite (VaultRelayer da CoW, router da 1inch) com ordem aberta reduz
                // ao que elas usam, nunca abaixo; sem sobra, nada a fazer aqui. As outras, a retirada de sempre. Sem a leitura
                // das ordens da rede, a do livro fica sem botao ate ler (A2).
                switch offers[allowance.id] ?? .ordersUnread {
                case .reduce(let keep):
                    SecondaryButton(title: String(localized: "Reduzir")) {
                        var reduced = allowance
                        reduced.keep = keep
                        reviewing = TradeReviewFlow.Item(kind: .revoke(reduced), chain: chain, fiat: nil, allowanceInUse: inUse.contains(allowance.id))
                    }
                    .padding(.top, Space.xxs)
                case .revoke:
                    SecondaryButton(title: String(localized: "Retirar")) {
                        reviewing = TradeReviewFlow.Item(kind: .revoke(allowance), chain: chain, fiat: nil,
                                                         allowanceInUse: inUse.contains(allowance.id))
                    }
                    .padding(.top, Space.xxs)
                case .nothing:
                    EmptyView()
                case .ordersUnread:
                    Text(SignedOrders.ordersUnreadNote)
                        .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("autorizacao-ordens-nao-lidas")
                    SecondaryButton(title: String(localized: "Tentar de novo")) { Task { await load() } }
                        .padding(.top, Space.xxs)
                }
            }
        }
        .padding(.horizontal, Space.md).padding(.vertical, Space.sm)
        .accessibilityElement(children: .contain)
    }

    /// Os tokens desta carteira numa rede: os que ela tem, os que ja trocou e as moedas adicionadas.
    private func tokens(on chain: Chain) -> [Asset] {
        let held = portfolio.allRows.flatMap(\.positions).map(\.asset) + portfolio.allOthers.map(\.asset)
        let extra = session.metadata.customTokens + (session.metadata.tradedAssets ?? [])
        return (held + extra).filter { $0.chainID == chain.id }
    }

    private func load() async {
        guard let wallet else { return }
        loading = found.isEmpty
        // C4 (caca de bugs de 09/12/2026): os tokens lidos vem dos saldos. Aberta antes de eles chegarem (logo na abertura do
        // app), a lista saia vazia e a tela dizia "Nenhuma autorizacao": agora espera os saldos, como a Troca e o Envio.
        await portfolio.ensureLoaded(wallet, session: session)
        guard session.selectedWallet?.id == wallet.id else { return }
        var all = [TradeAllowance]()
        var failedChains = [String]()
        await withTaskGroup(of: (Chain, [TradeAllowance]?).self) { group in
            for chain in chains {
                guard let account = wallet.account(chain), let engine = TradeEngines.engine(for: chain) else { continue }
                let tokens = tokens(on: chain)
                guard !tokens.isEmpty else { continue }
                group.addTask { (chain, try? await engine.allowances(account: account, tokens: tokens)) }
            }
            for await (chain, result) in group {
                if let result { all += result } else { failedChains.append(chain.name) }
            }
        }
        // As ordens abertas desta carteira nas redes com autorizacao a CoW ou a 1inch, lidas agora: a autorizacao que uma delas
        // usa ganha o aviso, e o Reduzir e o Retirar sao decididos com elas (A2). A rede que nao responde nao usa lista velha
        // nem de outra carteira: as linhas de livro dela ficam sem botao, com tentar de novo.
        let orderChains = chains.filter { chain in all.contains { $0.asset.chainID == chain.id && SignedOrders.isBookSpender($0.spender) } }
        let read = orderChains.isEmpty ? (orders: [OpenOrder](), unread: Set<String>())
            : await OpenOrdersBook.shared.readChecked(wallet: wallet, chains: orderChains, session: session)
        // A carteira mudou durante a leitura: o resultado era da anterior (a leitura nova ja foi pedida).
        guard session.selectedWallet?.id == wallet.id else { return }
        inUse = Set(all.filter { SignedOrders.usedByOpenOrder($0, orders: read.orders) }.map(\.id))
        offers = Dictionary(all.map { allowance in
            (allowance.id, SignedOrders.allowanceOffer(allowance, orders: read.unread.contains(allowance.asset.chainID) ? nil : read.orders))
        }, uniquingKeysWith: { first, _ in first })
        found = all.sorted { ($0.asset.chainID, $0.asset.symbol, $0.spenderName) < ($1.asset.chainID, $1.asset.symbol, $1.spenderName) }
        unread = failedChains.sorted()
        loading = false
    }
}


extension AllowancesView {
    /// O token que exige zerar antes (o USDT da Ethereum) nao reduz para outro valor numa transacao so.
    static func zeroFirst(_ allowance: TradeAllowance, chain: Chain) -> Bool {
        guard case .token(let contract) = allowance.asset.kind, let address = try? EVMAddress(contract),
              let decimals = UInt8(exactly: allowance.asset.decimals) else { return true }
        return EVMPlanner.requiresZeroFirstApproval(EVMToken(chain: chain, contract: address, symbol: allowance.asset.symbol, decimals: decimals))
    }
}

/// O cartao "A autorizacao ficou valendo" (F3b e item 4 de 08/12/2026): a troca que falhou, o cancelamento confirmado, a
/// ordem que venceu ou foi recusada. Com ordem ainda aberta no livro, a reducao ao que ela usa; sem nenhuma, a retirada.
struct AllowanceLeftCard: View {
    let left: TradeAllowance
    let action: () -> Void

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: Space.xs) {
                // C3: a volta das ordens abertas sem autorizacao (a reducao do USDT em que so o approve(0) entrou).
                Text(left.restore ? String(localized: "As ordens abertas ficaram sem autorização.") : String(localized: "A autorização ficou valendo. Retirar?"))
                    .typeStyle(.row).foregroundStyle(Palette.ink)
                Text(left.restore
                     ? String(localized: "As ordens abertas usam \(left.keepText), e \(left.spenderName) só pode gastar \(left.amountText). Autorizar custa a taxa de uma transação.")
                     : left.keep.isZero
                     ? String(localized: "\(left.spenderName) ainda pode gastar \(left.amountText). Retirar custa a taxa de uma transação.")
                     : String(localized: "\(left.spenderName) ainda pode gastar \(left.amountText). As ordens abertas usam \(left.keepText): a autorização fica nesse valor. Custa a taxa de uma transação."))
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                SecondaryButton(title: left.restore ? String(localized: "Autorizar") : left.keep.isZero ? String(localized: "Retirar") : String(localized: "Reduzir"),
                                surface: .body, action: action)
                    .padding(.top, Space.xxs)
            }
            .multilineTextAlignment(.leading)
        }
        .padding(.top, Space.lg)
    }
}
