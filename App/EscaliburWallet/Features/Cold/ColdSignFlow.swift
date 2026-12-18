import EscaliburChains
import EscaliburCold
import EscaliburCore
import EscaliburEngines
import SwiftUI

/// Assinar com a Escalibur Cold (galeria E, e os passos da troca em F): uma tela por etapa, com a arte do aparelho
/// mostrando o que o dono deve ver nele, selo e texto centralizados. Abre por cima da revisao do envio; a assinatura volta
/// pela camera (os QR cifrados do aparelho), e o resultado conferido volta para o envio, que transmite.
struct ColdSignFlow: View {
    @Bindable var model: ColdSignModel
    /// "Conectar este aparelho" (aparelho errado): o pareamento, por cima.
    @State private var connecting = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                ColdCornerButton(systemImage: "xmark", label: "Fechar") {
                    if closesWithoutAsking { model.onClose() } else { model.confirmingCancel = true }
                }
                Spacer()
            }
            .padding(.horizontal, Space.md)
            content
        }
        .background(Palette.void.ignoresSafeArea())
        .overlay {
            if model.confirmingCancel { cancelScreen.transition(.opacity) }
        }
        .animation(Motion.crossfade, value: model.confirmingCancel)
        .fullScreenCover(isPresented: $connecting) { ColdConnectFlow { connecting = false } }
        .coldClosesOnLock { model.cancel() }
        .accessibilityIdentifier("fria-assinar-\(Self.identifier(model.screen))")
    }

    /// Nas telas de fim (nada foi assinado, rede que ele nao assina), o X so fecha.
    private var closesWithoutAsking: Bool {
        switch model.screen {
        case .declined, .problem(.formatPending), .problem(.nfcUnavailable), .problem(.tooLarge), .problem(.signatureMismatch),
             .problem(.locked), .problem(.passphraseChanged), .problem(.deadlinePassed), .problem(.batchRefused):
            return true
        default: return false
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.screen {
        case .deliver(let step, let total): deliverScreen(step: step, of: total)
        case .onDevice: onDeviceScreen
        case .scan: ColdScanScreen(model: model)
        case .declined:
            ColdNoticeScreen(icon: "xmark", title: String(localized: "Nada foi assinado"),
                             body: String(localized: "Você recusou na Escalibur Cold. Nada saiu da carteira."),
                             action: String(localized: "Concluir"), loading: false) { model.onClose() }
        case .steps: ColdSwapSteps(model: model)
        case .problem(let problem): problemScreen(problem)
        }
    }

    // MARK: Telas

    private func deliverScreen(step: Int, of total: Int) -> some View {
        let big = total > 1
        return VStack(spacing: 0) {
            Spacer(minLength: Space.md)
            ColdDeviceArt(screen: .tapToSign(step: step, of: total), withPhone: true, height: 220)
            ColdCentered(title: String(localized: "Encoste a Escalibur Cold"),
                         body: big
                            ? String(localized: "Este envio junta \(model.summary.parts) partes recebidas em vezes diferentes e é grande para um toque só. O pedido vai em \(total) toques: encoste, afaste quando vibrar, e encoste de novo.")
                            : String(localized: "O app entrega o pedido. No aparelho, abra Assinar com o celular antes de encostar."),
                         note: big ? String(localized: "Pedido: toque \(step) de \(total) · assinatura: pela câmera")
                            : String(localized: "Um toque. A assinatura volta pela câmera."))
                .padding(.top, Space.lg)
            Spacer()
            ActionFooter { PrimaryButton(title: String(localized: "Encostar"), loading: model.reading) { model.deliver() } }
        }
    }

    private var onDeviceScreen: some View {
        let summary = model.summary
        let art: ColdDeviceArt.Screen = summary.riskMarked ? .risk : (summary.hasPassphrase ? .passphrase : .review(amount: summary.amount, address: summary.destination))
        return VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    ColdDeviceArt(screen: art, height: 220).padding(.top, Space.sm)
                    ColdCentered(title: summary.hasPassphrase && !summary.riskMarked ? String(localized: "Confira e assine no aparelho")
                                    : String(localized: "Confira e confirme no aparelho"),
                                 body: String(localized: "Pode afastar o iPhone. Na Escalibur Cold, toque em Conferir, confira tudo e deslize para assinar."))
                        .padding(.top, Space.lg)
                    Group {
                        if summary.riskMarked {
                            riskCard
                        } else if summary.hasPassphrase {
                            passphraseCard
                        } else {
                            mustShowCard
                        }
                    }
                    .padding(.top, Space.lg)
                    Text("Sem pressa para conferir. Depois que você desliza, a Escalibur Cold mostra um código por 30 segundos, e a câmera do app lê.").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                        .multilineTextAlignment(.center).padding(.top, Space.md)
                }
                .padding(.horizontal, Space.gutter)
            }
            ActionFooter {
                PrimaryButton(title: String(localized: "Ler o código da assinatura")) { model.signedOnDevice() }
                    .accessibilityIdentifier("fria-ja-assinei")
                TertiaryButton(title: String(localized: "Recusei no aparelho")) { model.declinedOnDevice() }
            }
        }
    }

    /// "O aparelho tem de mostrar": valor, destino com as pontas em amarelo, taxa.
    private var mustShowCard: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text("O aparelho tem de mostrar").typeStyle(.note).foregroundStyle(Palette.inkSoft)
            fact(String(localized: "Valor")) { Text(verbatim: model.summary.amount).typeStyle(.note).foregroundStyle(Palette.ink) }
            fact(String(localized: "Para")) { ColdShortAddress(address: model.summary.destination) }
            fact(String(localized: "Taxa")) { Text(verbatim: model.summary.fee).typeStyle(.note).foregroundStyle(Palette.ink) }
        }
        .padding(Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ColdCard())
    }

    private var passphraseCard: some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Image(systemName: "lock.fill").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.ink).padding(.top, 2)
            Text("Esta carteira tem passphrase. Depois de conferir, o aparelho pede a passphrase. Digite lá, nunca aqui.")
                .typeStyle(.note).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(Space.md)
        .background(ColdCard())
    }

    private var riskCard: some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.down).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text("O aparelho vai mostrar Risco alto").typeStyle(.row).foregroundStyle(Palette.ink)
                Text("Este endereço está numa lista de golpes. O app mandou essa marca com o pedido, e o aparelho mostra o alerta com a origem Avisado pelo app. Se não conhece o endereço, recuse lá.")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(Space.md)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.downTint))
    }

    private func fact<V: View>(_ label: String, @ViewBuilder _ value: () -> V) -> some View {
        HStack {
            Text(label).typeStyle(.note).foregroundStyle(Palette.inkSoft)
            Spacer()
            value()
        }
    }

    // MARK: Problemas

    @ViewBuilder
    private func problemScreen(_ problem: ColdSignModel.Problem) -> some View {
        switch problem {
        case .movedAway:
            ColdNoticeScreen(icon: "wave.3.right", title: String(localized: "O iPhone saiu antes do fim"),
                             body: String(localized: "Nada foi assinado nem enviado. Encoste de novo: o app continua de onde parou."),
                             action: String(localized: "Encostar de novo"), loading: model.reading) { model.retry() }
        case .wrongDevice:
            ColdNoticeScreen(icon: "candybarphone", tint: Palette.caution, fill: Palette.cautionTint,
                             title: String(localized: "Este não é o aparelho desta carteira"),
                             body: String(localized: "A Escalibur Cold que você encostou não está conectada a este iPhone. Nada foi entregue. Encoste a Escalibur Cold desta carteira."),
                             action: String(localized: "Encostar de novo"), loading: model.reading,
                             secondary: String(localized: "Conectar este aparelho"), secondaryAction: { connecting = true }) { model.retry() }
        case .codeDidNotOpen:
            ColdNoticeScreen(icon: "qrcode", tint: Palette.caution, fill: Palette.cautionTint, title: String(localized: "Este código não abriu"),
                             body: String(localized: "Aponte só para a tela da sua Escalibur Cold e tente de novo."),
                             note: String(localized: "Nada foi enviado."),
                             action: String(localized: "Tentar de novo"), loading: false,
                             secondary: String(localized: "Refazer o pedido"), secondaryAction: { model.redo() }) { model.rescan() }
        case .locked:
            ColdNoticeScreen(icon: "lock", title: String(localized: "A Escalibur Cold está bloqueada"),
                             body: String(localized: "Nada foi entregue nem enviado. Destrave com o PIN e monte o envio de novo."),
                             action: String(localized: "Montar de novo"), loading: false) { model.onClose() }
        case .tooLarge:
            ColdNoticeScreen(icon: "shippingbox", title: String(localized: "Este envio é grande demais para a Escalibur Cold"),
                             body: String(localized: "Ele junta partes demais para o aparelho guardar. Envie um valor menor, ou divida em dois envios."),
                             action: String(localized: "Entendi"), loading: false) { model.onClose() }
        case .formatPending:
            ColdNoticeScreen(icon: "cpu", title: String(localized: "Ainda não dá para assinar por aproximação"),
                             body: String(localized: "Esta versão do app e do aparelho ainda não leva o pedido de assinatura pelo toque. Nada foi entregue nem assinado."),
                             note: String(localized: "Quando a versão nova chegar, o envio sai daqui mesmo."),
                             action: String(localized: "Entendi"), loading: false) { model.onClose() }
        case .signatureMismatch:
            ColdNoticeScreen(icon: "xmark", tint: Palette.down, fill: Palette.downTint, title: String(localized: "A assinatura não confere"),
                             body: String(localized: "O que voltou da Escalibur Cold não bate com o envio que você revisou. Nada foi enviado. Monte o envio de novo e, se acontecer outra vez, fale com o suporte."),
                             action: String(localized: "Montar de novo"), loading: false) { model.onClose() }
        case .deadlinePassed:
            ColdNoticeScreen(icon: "clock", title: String(localized: "O prazo deste envio venceu"),
                             body: String(localized: "Nada foi enviado. A rede só aceita o envio por alguns minutos depois de montado, e esse tempo passou enquanto ele esperava no aparelho. Monte de novo."),
                             action: String(localized: "Montar de novo"), loading: false) { model.onClose() }
        case .passphraseChanged:
            ColdNoticeScreen(icon: "lock", title: String(localized: "A passphrase do aparelho mudou"),
                             body: String(localized: "Desde a última busca das contas, a passphrase foi ligada ou desligada na Escalibur Cold, ou ainda não terminou de ser ligada nela. O aparelho só assina pela carteira que está ligada nele. Nada foi entregue nem assinado."),
                             note: String(localized: "Nos ajustes desta carteira, toque em Buscar as contas de novo. A passphrase é digitada só no aparelho, nunca aqui."),
                             action: String(localized: "Entendi"), loading: false) { model.onClose() }
        case .batchRefused:
            ColdNoticeScreen(icon: "xmark", tint: Palette.caution, fill: Palette.cautionTint, title: String(localized: "A Escalibur Cold recusou o lote"),
                             body: String(localized: "Nada foi assinado nem enviado. O aparelho não leu o pedido em lote, ou uma das ordens precisa ser assinada sozinha. O aparelho diz qual na tela dele."),
                             note: String(localized: "Assinando uma a uma, cada ordem vai num toque com a revisão de hoje."),
                             action: String(localized: "Assinar uma a uma"), loading: false,
                             secondary: String(localized: "Fechar"), secondaryAction: { model.onClose() }) { model.fallBackToOneByOne() }
        case .busy:
            ColdNoticeScreen(icon: "hourglass", title: String(localized: "O aparelho está com outro pedido"),
                             body: String(localized: "Termine ou recuse o pedido que está na tela da Escalibur Cold e encoste de novo."),
                             action: String(localized: "Encostar de novo"), loading: model.reading) { model.deliver() }
        case .nfcUnavailable:
            ColdNoticeScreen(icon: "iphone", title: String(localized: "Este aparelho não lê NFC"),
                             body: String(localized: "A Escalibur Cold conversa com o app por aproximação, e este aparelho não tem leitor de NFC. Use um iPhone para assinar."),
                             action: String(localized: "Entendi"), loading: false) { model.onClose() }
        case .nfcBusy:
            ColdNoticeScreen(icon: "wave.3.right", title: String(localized: "O NFC do iPhone está ocupado"),
                             body: String(localized: "Outro app ou a Carteira da Apple está usando o leitor agora. Feche e tente de novo."),
                             action: String(localized: "Tentar de novo"), loading: model.reading) { model.retry() }
        case .failed:
            ColdNoticeScreen(icon: "exclamationmark", title: String(localized: "Não deu certo"),
                             body: String(localized: "A conversa com a Escalibur Cold parou no meio. Nada foi enviado. Monte o envio de novo."),
                             action: String(localized: "Montar de novo"), loading: false) { model.onClose() }
        }
    }

    private var cancelScreen: some View {
        VStack(spacing: 0) {
            Spacer()
            ColdSeal(systemImage: "xmark")
            ColdCentered(title: String(localized: "Cancelar este envio?"),
                         body: String(localized: "Se o app não ler o código da assinatura, nada sai da carteira. No aparelho, recuse na revisão ou toque em Encerrar."),
                         note: model.signsWithDurableNonce
                            ? String(localized: "Na Solana, um envio já assinado continua valendo até o próximo envio desta conta. Para anulá-lo, basta fazer outro envio.")
                            : nil)
                .padding(.top, Space.md)
            Spacer()
            ActionFooter {
                DestructiveButton(title: String(localized: "Cancelar o envio")) { model.cancel() }
                TertiaryButton(title: String(localized: "Voltar")) { model.confirmingCancel = false }
            }
        }
        .padding(.top, Height.touch)
        .background(Palette.void.ignoresSafeArea())
        .accessibilityIdentifier("fria-assinar-cancelar")
    }

    static func identifier(_ screen: ColdSignModel.Screen) -> String {
        switch screen {
        case .deliver: return "entregar"
        case .onDevice: return "conferir"
        case .scan: return "ler"
        case .declined: return "recusado"
        case .steps: return "passos"
        case .problem: return "aviso"
        }
    }
}

/// Os passos de uma troca com permissao (galeria F): dois pedidos em sequencia, cada um entregue num toque e buscado em
/// outro. A troca so e montada depois que a permissao confirmar na rede.
struct ColdSwapSteps: View {
    @Bindable var model: ColdSignModel

    var body: some View {
        if let titles = model.stepTitles { named(titles) } else { swap }
    }

    /// Um passo por pedido, com o nome de cada um: o feito leva o visto, o da vez "Assinar no aparelho". Nada vai para a rede
    /// antes de todas as assinaturas voltarem conferidas.
    private func named(_ titles: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Em \(titles.count) pedidos").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
            Text("Cada pedido é entregue num toque e assinado no aparelho, e a câmera lê a assinatura na tela dele. O app só envia depois de ler todas.")
                .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xxs).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: Space.lg) {
                    ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                        step(index + 1, title, active: index == model.current, badge: badge(index),
                             detail: index > model.current ? String(localized: "Depois do pedido anterior") : nil)
                    }
                }
                .padding(.top, Space.xl)
            }
            Spacer(minLength: Space.md)
            PrimaryButton(title: String(localized: "Encostar para o pedido \(model.current + 1)")) { model.continueSteps() }
                .padding(.bottom, Space.md)
        }
        .padding(.horizontal, Space.gutter)
    }

    private func badge(_ index: Int) -> (String, Bool)? {
        if index < model.current { return (String(localized: "Assinado"), true) }
        if index == model.current { return (String(localized: "Assinar no aparelho"), false) }
        return nil
    }

    private var swap: some View {
        let first = model.current == 0
        return VStack(alignment: .leading, spacing: 0) {
            Text("Troca em dois pedidos").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
            Text("Cada pedido é entregue num toque. Depois que você assina no aparelho, a câmera lê a assinatura na tela dele.")
                .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xxs).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: Space.lg) {
                step(1, String(localized: "Permissão de \(model.summary.amount)"), active: first,
                     badge: first ? (String(localized: "Assinar no aparelho"), false) : (String(localized: "Confirmada na rede"), true), detail: nil)
                step(2, model.summary.title, active: !first, badge: nil,
                     detail: first ? String(localized: "Depois que a permissão confirmar") : String(localized: "Agora"))
            }
            .padding(.top, Space.xl)
            Spacer()
            PrimaryButton(title: first ? String(localized: "Encostar para a permissão") : String(localized: "Encostar para a troca")) {
                model.continueSteps()
            }
            .padding(.bottom, Space.md)
        }
        .padding(.horizontal, Space.gutter)
    }

    private func step(_ n: Int, _ title: String, active: Bool, badge: (String, Bool)?, detail: String?) -> some View {
        HStack(alignment: .top, spacing: Space.md) {
            Text(verbatim: "\(n)").typeStyle(.row).foregroundStyle(active ? Palette.ink : Palette.inkSoft)
                .frame(width: 40, height: 40).background(Circle().fill(Palette.rail))
                .overlay(Circle().stroke(active ? Palette.edgeStrong : Palette.edge, lineWidth: 1))
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(title).typeStyle(.row).foregroundStyle(active || badge?.1 == true ? Palette.ink : Palette.inkSoft)
                if let badge {
                    HStack(spacing: 4) {
                        Image(systemName: badge.1 ? "checkmark" : "circle.fill").font(.system(size: badge.1 ? 10 : 5, weight: .bold))
                            .foregroundStyle(badge.1 ? Palette.success : Palette.inkSoft)
                        Text(badge.0).typeStyle(.note).foregroundStyle(Palette.ink)
                    }
                    .padding(.horizontal, Space.xs).padding(.vertical, 3)
                    .background(Capsule().fill(Palette.control))
                }
                if let detail { Text(detail).typeStyle(.note).foregroundStyle(Palette.inkSoft) }
            }
            .padding(.top, 8)
        }
    }
}

extension ColdSignModel: Identifiable {}

/// "Quem assina e a Escalibur Cold": o cartao da revisao do envio de uma carteira fria (galeria E, revisao). `trade`: a
/// revisao da troca, da ordem limite e do cancelamento.
struct ColdSignerCard: View {
    var trade = false

    var body: some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Image(systemName: "candybarphone").font(.system(size: 17, weight: .medium)).foregroundStyle(Palette.ink).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text("Quem assina é a Escalibur Cold").typeStyle(.row).foregroundStyle(Palette.ink)
                Text(trade ? String(localized: "Depois de continuar, encoste o iPhone no aparelho e confira lá cada pedido. O app não consegue assinar sozinho.")
                     : String(localized: "Depois de continuar, encoste o iPhone no aparelho e confira lá o mesmo valor e o mesmo destino. O app não consegue enviar sozinho."))
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(Space.md)
        .background(ColdCard())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("envio-fria-cartao")
    }
}

/// A fria numa rede em que ainda nao assina (galeria E, "A Escalibur Cold ainda nao assina na ...").
struct ColdUnsupportedNetwork: View {
    let chain: Chain
    /// A rede assina, mas a conta foi lida antes de o aparelho mandar a chave publica (Tron e XRP, firmware de antes de
    /// 25/11/2026, ou contas buscadas antes desta versao do app): falta buscar as contas de novo.
    var missingKey = false
    let close: () -> Void

    var body: some View {
        if missingKey {
            ColdNoticeScreen(icon: "arrow.clockwise", title: String(localized: "Busque as contas de novo"),
                             body: String(localized: "Para enviar na \(chain.name), o app precisa da chave pública desta conta, e a última leitura não trouxe. Nos ajustes desta carteira, toque em Buscar as contas de novo. Se ela continuar faltando, o firmware do aparelho precisa de atualização."),
                             note: String(localized: "Até lá, nesta rede a carteira mostra o saldo e recebe."),
                             action: String(localized: "Entendi"), loading: false, perform: close)
                .background(Palette.void.ignoresSafeArea())
                .accessibilityIdentifier("fria-rede-sem-chave")
        } else {
            unsupported
        }
    }

    private var unsupported: some View {
        ColdNoticeScreen(icon: "cpu", title: String(localized: "A Escalibur Cold ainda não assina na \(chain.name)"),
                         body: String(localized: "O app ainda não monta o pedido desta rede para o aparelho. Por enquanto, nela esta carteira só mostra o saldo e recebe."),
                         note: String(localized: "Quando uma versão nova trouxer a rede, o envio aparece aqui."),
                         action: String(localized: "Entendi"), loading: false, perform: close)
            .background(Palette.void.ignoresSafeArea())
            .accessibilityIdentifier("fria-rede-sem-assinatura")
    }
}

// MARK: Pecas das telas da fria

/// Titulo, texto e nota centralizados (telas com selo ou arte).
struct ColdCentered: View {
    let title: String
    let text: String
    var note: String?

    init(title: String, body: String, note: String? = nil) {
        self.title = title
        self.text = body
        self.note = note
    }

    var body: some View {
        VStack(spacing: Space.xs) {
            Text(title).typeStyle(.title).foregroundStyle(Palette.ink)
            Text(text).typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            if let note { Text(note).typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.xxs) }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Space.gutter)
    }

    static func stepNote(_ step: Int, _ total: Int?) -> String {
        if let total { return String(localized: "Toque \(step) de \(total)") }
        return String(localized: "Toque \(step)")
    }
}

/// Uma tela de aviso: selo, titulo, texto e o botao (e um segundo, opcional).
struct ColdNoticeScreen: View {
    let icon: String
    var tint: Color = Palette.ink
    var fill: Color = Palette.rail
    let title: String
    let text: String
    var note: String?
    let action: String
    let loading: Bool
    var secondary: String?
    var secondaryAction: (() -> Void)?
    let perform: () -> Void

    init(icon: String, tint: Color = Palette.ink, fill: Color = Palette.rail, title: String, body: String, note: String? = nil,
         action: String, loading: Bool, secondary: String? = nil, secondaryAction: (() -> Void)? = nil, perform: @escaping () -> Void) {
        self.icon = icon
        self.tint = tint
        self.fill = fill
        self.title = title
        self.text = body
        self.note = note
        self.action = action
        self.loading = loading
        self.secondary = secondary
        self.secondaryAction = secondaryAction
        self.perform = perform
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            ColdSeal(systemImage: icon, tint: tint, fill: fill)
            ColdCentered(title: title, body: text, note: note).padding(.top, Space.md)
            Spacer()
            ActionFooter {
                PrimaryButton(title: action, loading: loading, action: perform)
                if let secondary, let secondaryAction { TertiaryButton(title: secondary, action: secondaryAction) }
            }
        }
    }
}

/// O fundo dos cartoes das telas da fria.
struct ColdCard: View {
    var body: some View {
        RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1))
    }
}

/// O endereco curto, so com as pontas marcadas ("bc1q9h7g…l6qz"), como no cartao "O aparelho tem de mostrar".
struct ColdShortAddress: View {
    let address: String

    var body: some View {
        let (blocks, _) = AddressBlocks.blocks(address)
        let head = blocks.first ?? address
        let tail = blocks.count > 1 ? (blocks.last ?? "") : ""
        HStack(spacing: 2) {
            mark(head)
            if !tail.isEmpty {
                Text(verbatim: "…").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                mark(tail)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: address))
    }

    private func mark(_ text: String) -> some View {
        Text(verbatim: text).font(TypeStyle.mono.font).fontWeight(.bold).foregroundStyle(Palette.onHighlight)
            .padding(.horizontal, 3).background(RoundedRectangle(cornerRadius: 3).fill(Palette.highlight))
    }
}

/// "Sao dois pedidos a Escalibur Cold" (galeria F): a troca ou a ponte com permissao de gasto, entregue em dois pedidos.
struct ColdTwoOrdersCard: View {
    let amount: String
    var bridge = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text("São dois pedidos à Escalibur Cold").typeStyle(.row).foregroundStyle(Palette.ink)
            item(1, String(localized: "Permissão de gasto de \(amount) para o contrato da troca. O aparelho mostra Permitir gasto, com esse valor."))
            item(2, bridge ? String(localized: "A ponte. O aparelho mostra o contrato da ponte como destino e o valor que sai.")
                 : String(localized: "A troca. O aparelho mostra o que sai e o mínimo que entra."))
            Text("São 2 toques, um para cada pedido, e a câmera lê cada assinatura.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
        }
        .padding(Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ColdCard())
    }

    private func item(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
            Text(verbatim: "\(n)").typeStyle(.label).foregroundStyle(Palette.inkSoft)
                .frame(width: 24, height: 24).background(Circle().fill(Palette.control))
            Text(text).typeStyle(.body).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// "Se o aparelho mostrar Sem limite, recuse": a permissao que o app pede e sempre do valor exato.
struct ColdUnlimitedWarning: View {
    var body: some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.caution).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text("Se o aparelho mostrar Sem limite, recuse").typeStyle(.row).foregroundStyle(Palette.ink)
                Text("O app só pede o valor exato. Uma permissão sem limite ou um alerta de Risco alto na primeira etapa não vem deste app.")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(Space.md)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.cautionTint))
    }
}

#if DEBUG
/// A revisao da troca e da ponte com a fria (galeria F), com valores da galeria: o esqueleto que a tela de troca usa
/// quando a troca com a fria for ligada.
struct ColdSwapReviewDemo: View {
    let bridge: Bool
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                ColdCornerButton(systemImage: "chevron.backward", label: "Voltar", action: close)
                Spacer()
            }
            .padding(.horizontal, Space.md)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(bridge ? String(localized: "Levar 500 USDT para a Base") : String(localized: "Trocar 500 USDT por ETH"))
                        .typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
                    VStack(spacing: Space.xs) {
                        line(String(localized: "Rede"), bridge ? "Ethereum → Base" : "Ethereum")
                        line(String(localized: "Vende"), "500 USDT")
                        line(bridge ? String(localized: "Chega na Base") : String(localized: "Recebe no mínimo"),
                             bridge ? String(localized: "cerca de \(Fmt.crypto(BigUInt(499_200_000), decimals: 6, symbol: "USDT", style: .full))")
                                : Fmt.crypto(BigUInt(154_400_000_000_000_000), decimals: 18, symbol: "ETH", style: .full))
                        line(String(localized: "De"), "Escalibur Cold")
                    }
                    .padding(.top, Space.md)
                    ColdTwoOrdersCard(amount: "500 USDT", bridge: bridge).padding(.top, Space.lg)
                    ColdUnlimitedWarning().padding(.top, Space.md)
                }
                .padding(.horizontal, Space.gutter)
            }
            ActionFooter { PrimaryButton(title: String(localized: "Continuar na Escalibur Cold"), action: close) }
        }
        .background(Palette.void.ignoresSafeArea())
    }

    private func line(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).typeStyle(.note).foregroundStyle(Palette.inkSoft)
            Spacer()
            Text(verbatim: value).typeStyle(.note).foregroundStyle(Palette.ink)
        }
    }
}
#endif

// MARK: Para assinar

/// "Assinar tudo na Cold": as ordens da lista "Para assinar" montadas juntas (as outras da lista contam na soma de cada
/// token, e so a primeira de cada token autoriza a soma), assinadas na Escalibur Cold e conferidas todas antes de qualquer
/// uma ir a CoW. Com o lote v2 no aparelho (`ColdBatch.available`) seria um toque so; ate la, um toque por pedido, com a
/// mesma regra de tudo ou nada.
@MainActor
@Observable
final class ColdToSignRun {
    enum Stage: Equatable {
        case list
        case planning
        case sending
        /// O envio de cada ordem: quantas foram, quantas ficam na lista e por que.
        case done(ColdBatchSendReport)
        case failed(String)
    }

    var stage: Stage = .list
    var sign: ColdSignModel?
    /// O app travou entre os toques e o envio (`TradeRefusedForSure.sessionChanged`): o que a tela final diz, junto do resto.
    var lockedNote: String?

    func signAll(_ items: [ColdToSignStore.Item], wallet: WalletMeta, session: AppSession) async {
        guard let first = items.first, let chain = Chain.all.first(where: { $0.id == first.entry.chainID }),
              let engine = TradeEngines.engine(for: chain), let account = wallet.account(chain), wallet.isCold
        else { return stage = .failed(String(localized: "A Escalibur Cold ainda não assina esta operação. Nada foi assinado.")) }
        // As recusas da revisao de cada ordem, de novo aqui: a lista pode ser de antes de uma marca ou de uma regra nova. A compra
        // de um token fora da lista (a leitura do contrato) e a conta que nao recebe barram a lista inteira, antes de planejar.
        if let refusal = items.lazy.compactMap({ ColdToSignRules.refusal(buy: $0.buy) }).first { return stage = .failed(refusal) }
        if let closed = session.tradeClosedReason(walletID: wallet.id, chain: chain) { return stage = .failed(closed) }
        stage = .planning
        // XRP Ledger e Stellar: o lote dessas redes (ou uma a uma, sem o anuncio do aparelho).
        if [.xrpl, .stellar].contains(chain.family) {
            return await signAllOnLedger(items, chain: chain, engine: engine, account: account, wallet: wallet, session: session)
        }
        // Com o lote v2 no aparelho: as ordens da lista vao num toque so (token fora da lista do aparelho tambem, com o aviso
        // dele). Sem o anuncio do aparelho, todas uma a uma.
        let lote = ColdBatch.supported(by: wallet.coldBatchVersion) && CoWProtocol.supports(chain)
        // A ordem vende um token (o nativo nao entra na lista) e compra um token ou o nativo (o 0xEeee da CoW).
        func cabe(_ item: ColdToSignStore.Item) -> Bool {
            if case .token = item.sell.kind { return true }
            return false
        }
        let ordered = lote ? items.filter(cabe) + items.filter { !cabe($0) } : items
        let batchCount = lote ? min(items.filter(cabe).count, ColdBatch.maximumOrders) : 0
        await NonceQueue.prune(session, wallet: wallet.id, chain: chain, address: account.address)
        let queue = NonceQueue.queue(session, wallet: wallet.id, chain: chain, address: account.address)
        var plans: [SigningPlan] = []
        var ahead: UInt64 = 0
        var authorized: Set<String> = []
        do {
            for item in ordered {
                let others = items.filter { $0.id != item.id && $0.entry.sellAssetID == item.entry.sellAssetID }
                    .reduce(BigUInt()) { $0 + $1.entry.amountIn }
                let batch = LimitOrderRequest.LimitOrderBatch(othersSelling: others, allowanceCoveredByEarlier: authorized.contains(item.entry.sellAssetID),
                                                              plannedAhead: ahead)
                let request = LimitOrderRequest(walletID: wallet.id, chain: chain, account: account, sell: item.sell, buy: item.buy,
                                                amountIn: item.entry.amountIn, minimumOut: item.entry.minimumOut, validFor: item.entry.validFor,
                                                nonceQueue: queue, batch: batch)
                let plan = try await engine.planLimitOrder(request)
                guard plan.walletID == wallet.id, plan.chain.id == chain.id, plan.transactions.last is EIP712ValidatedMessage else {
                    return stage = .failed(String(localized: "O plano montado não confere com a troca pedida. Nada foi assinado."))
                }
                plans.append(plan)
                ahead += UInt64(plan.transactions.filter { $0 is EVMTransaction }.count)
                authorized.insert(item.entry.sellAssetID)
            }
        } catch {
            return stage = .failed((error as? LocalizedError)?.errorDescription ?? String(localized: "Não foi possível montar agora. Tente de novo."))
        }
        let context = Context(items: ordered, plans: plans, wallet: wallet, chain: chain, account: account, engine: engine, session: session)
        stage = .list
        // O lote: so se ele passa nas mesmas recusas do aparelho (`ColdBatch.package`); senao, tudo uma a uma.
        if batchCount > 0, let combined = try? SigningPlan.limitOrderBatch(Array(plans.prefix(batchCount))),
           let owner = (combined.transactions.last as? EIP712ValidatedMessage)?.account,
           let batchPlan = ColdBatch.Plan(combined, account: owner, wallet: wallet.coldOrderWallet),
           let package = try? ColdBatch.package(batchPlan) {
            let summary = Self.summary(combined, count: batchCount, context: context)
            let model = ColdSignModel(plan: combined, orders: [], summary: summary, wallet: wallet,
                                      batch: ColdSignModel.Batch(package: package, plan: batchPlan)) { [weak self] signed in
                self?.sign = nil
                guard let inOrder = try? ColdBatch.inPlanOrder(signed, plan: combined) else {
                    self?.stage = .failed(String(localized: "As assinaturas não conferem com as ordens revisadas. Nada foi enviado."))
                    return
                }
                self?.oneByOne(from: batchCount, signedBefore: inOrder, context: context)
            } onClose: { [weak self] in
                self?.sign = nil
            }
            // O aparelho recusou o lote: as mesmas ordens, uma a uma (nada foi assinado).
            model.onBatchRefused = { [weak self] in
                self?.sign = nil
                Task { @MainActor in self?.oneByOne(from: 0, signedBefore: [], context: context) }
            }
            sign = model
            return
        }
        oneByOne(from: 0, signedBefore: [], context: context)
    }

    /// "Assinar tudo na Cold" no XRP Ledger e na Stellar: cada ordem da lista vira o plano da quente, montado depois das
    /// anteriores (a Sequence seguida, a reserva dos objetos delas, o saldo que elas vendem e a linha de confianca que uma
    /// delas ja abre). Com o lote da rede anunciado pelo aparelho (`ColdLedgerBatch`), um toque so; sem ele, um pedido por
    /// transacao, em sequencia. Nada vai para a rede antes de todas as assinaturas voltarem conferidas, e o prazo de cada
    /// transacao e conferido pela hora da rede antes de enviar.
    private func signAllOnLedger(_ items: [ColdToSignStore.Item], chain: Chain, engine: any TradeEngine, account: DerivedAccount,
                                 wallet: WalletMeta, session: AppSession) async {
        var plans: [SigningPlan] = []
        var ahead: UInt64 = 0
        var objects: UInt32 = 0
        var trusted: Set<String> = []
        do {
            for (index, item) in items.enumerated() {
                let others = items.prefix(index).filter { $0.entry.sellAssetID == item.entry.sellAssetID }.reduce(BigUInt()) { $0 + $1.entry.amountIn }
                let batch = LimitOrderRequest.LimitOrderBatch(othersSelling: others, allowanceCoveredByEarlier: false, plannedAhead: ahead,
                                                              objectsAhead: objects, trustlinesAhead: trusted)
                let request = LimitOrderRequest(walletID: wallet.id, chain: chain, account: account, sell: item.sell, buy: item.buy,
                                                amountIn: item.entry.amountIn, minimumOut: item.entry.minimumOut, validFor: item.entry.validFor,
                                                batch: batch, signsOnColdDevice: true)
                let plan = try await engine.planLimitOrder(request)
                guard plan.walletID == wallet.id, plan.chain.id == chain.id, plan.review.kind == .limitOrder else {
                    return stage = .failed(String(localized: "O plano montado não confere com a troca pedida. Nada foi assinado."))
                }
                plans.append(plan)
                ahead += UInt64(plan.transactions.count)
                // Cada transacao da ordem cria um objeto: a oferta, e a linha de confianca quando vai antes (no XRP, outra
                // transacao; na Stellar, outra operacao da mesma).
                let operations = plan.transactions.reduce(0) { $0 + (($1 as? StellarTransaction)?.tx.operations.count ?? 1) }
                objects += UInt32(operations)
                if operations > 1 { trusted.insert(item.entry.buyAssetID) }
            }
        } catch {
            return stage = .failed((error as? LocalizedError)?.errorDescription ?? String(localized: "Não foi possível montar agora. Tente de novo."))
        }
        let context = Context(items: items, plans: plans, wallet: wallet, chain: chain, account: account, engine: engine, session: session)
        let combined: SigningPlan
        let orders: [ColdOrder]
        do {
            combined = try SigningPlan.limitOrderBatch(plans)
            // O pedido de cada transacao sai do plano dela (o que cada uma vende e mostra), na ordem da lista.
            orders = try plans.flatMap { try ColdOrderBuilder.build($0, wallet: wallet.coldOrderWallet) }
        } catch {
            return stage = .failed(String(localized: "A Escalibur Cold não assina esta ordem nesta forma. No XRP Ledger e na Stellar o aparelho aceita a troca, a ordem limite, o cancelamento e a linha de confiança antes delas, sem memo, com taxa dentro do limite e ativo de código padrão de um emissor que não seja a própria conta. Nada foi assinado."))
        }
        stage = .list
        // O prazo de cada transacao pela hora da rede, plano por plano, antes de qualquer envio.
        let expired: @MainActor ([SignedTransaction]) async -> Bool = { signed in
            var offset = 0
            for plan in plans {
                let slice = Array(signed[offset..<min(signed.count, offset + plan.transactions.count)])
                offset += plan.transactions.count
                if await engine.expiry(of: slice, plan: plan) == .expired { return true }
            }
            return false
        }
        let summary = Self.ledgerSummary(combined, orders: orders, count: items.count, context: context)
        let onSigned: ([SignedTransaction]) -> Void = { [weak self] signed in
            self?.sign = nil
            Task { await self?.send(signed, context: context) }
        }
        let onClose: () -> Void = { [weak self] in self?.sign = nil }
        if ColdLedgerBatch.supported(by: wallet.coldLedgerBatches, chain: chain) {
            let ledger = ColdLedgerBatch.Plan(chain: chain, wallet: wallet.coldOrderWallet, transactions: combined.transactions, orders: orders)
            if let package = try? ColdLedgerBatch.package(ledger) {
                let model = ColdSignModel(plan: combined, orders: [], summary: summary, wallet: wallet, expired: expired,
                                          batch: ColdSignModel.Batch(package: package, ledger: ledger), onSigned: onSigned, onClose: onClose)
                // O aparelho recusou o lote: as mesmas ordens, um pedido por transacao (nada foi assinado).
                model.onBatchRefused = { [weak self] in
                    self?.sign = nil
                    Task { @MainActor in
                        self?.sign = ColdSignModel(plan: combined, orders: orders, summary: summary, wallet: wallet, expired: expired,
                                                   stepTitles: ColdTradeSummary.stepTitles(plan: combined, assets: (nil, nil)),
                                                   onSigned: onSigned, onClose: onClose)
                    }
                }
                sign = model
                return
            }
        }
        sign = ColdSignModel(plan: combined, orders: orders, summary: summary, wallet: wallet, expired: expired,
                             stepTitles: ColdTradeSummary.stepTitles(plan: combined, assets: (nil, nil)), onSigned: onSigned, onClose: onClose)
    }

    /// A espera do "Assinar tudo na Cold" no XRP e na Stellar: quantas ordens, a conta e a taxa somada das transacoes (a
    /// mesma que o aparelho mostra no resumo).
    static func ledgerSummary(_ combined: SigningPlan, orders: [ColdOrder], count: Int, context: Context) -> ColdSignModel.Summary {
        let chain = context.chain
        let fees = orders.compactMap(\.display.fee).reduce(BigUInt(), +)
        return ColdSignModel.Summary(
            title: combined.review.title, amount: String(localized: "\(count) ordens limite"), destination: context.account.address,
            fee: Fmt.crypto(fees, decimals: chain.nativeDecimals, symbol: chain.nativeSymbol, style: .full),
            network: chain.name, parts: 1, hasPassphrase: context.wallet.coldOrderWallet == .passphrase, riskMarked: false, context: combined.review.title
        )
    }

    /// O que cada etapa precisa para seguir: as ordens na ordem dos planos e o que o envio usa.
    struct Context {
        let items: [ColdToSignStore.Item]
        let plans: [SigningPlan]
        let wallet: WalletMeta
        let chain: Chain
        let account: DerivedAccount
        let engine: any TradeEngine
        let session: AppSession
    }

    static func summary(_ combined: SigningPlan, count: Int, context: Context) -> ColdSignModel.Summary {
        let chain = context.chain
        let fees = combined.transactions.compactMap { ($0 as? EVMTransaction)?.maxExecutionCost }.reduce(BigUInt(), +)
        return ColdSignModel.Summary(
            title: combined.review.title, amount: String(localized: "\(count) ordens limite"), destination: context.account.address,
            fee: fees.isZero ? String(localized: "Sem taxa de rede") : Fmt.crypto(fees, decimals: chain.nativeDecimals, symbol: chain.nativeSymbol, style: .full),
            network: chain.name, parts: 1, hasPassphrase: context.wallet.coldOrderWallet == .passphrase, riskMarked: false, context: combined.review.title
        )
    }

    /// Os planos de `start` em diante, um pedido por toque; com tudo assinado (o lote antes, se houve), o envio.
    private func oneByOne(from start: Int, signedBefore: [SignedTransaction], context: Context) {
        let rest = Array(context.plans[start...])
        guard !rest.isEmpty else {
            Task { await send(signedBefore, context: context) }
            return
        }
        let combined: SigningPlan
        let orders: [ColdOrder]
        do {
            combined = try SigningPlan.limitOrderBatch(rest)
            orders = try ColdOrderBuilder.build(combined, wallet: context.wallet.coldOrderWallet)
        } catch {
            stage = .failed(String(localized: "A Escalibur Cold ainda não assina esta operação. Nada foi assinado."))
            return
        }
        sign = ColdSignModel(plan: combined, orders: orders, summary: Self.summary(combined, count: rest.count, context: context), wallet: context.wallet,
                             stepTitles: ColdTradeSummary.stepTitles(plan: combined, assets: (nil, nil))) { [weak self] signed in
            self?.sign = nil
            Task { await self?.send(signedBefore + signed, context: context) }
        } onClose: { [weak self] in
            self?.sign = nil
        }
    }

    /// Todas as assinaturas voltaram e foram conferidas: cada ordem vai pelo envio do motor, na ordem da lista (a
    /// autorizacao de cada token antes das ordens dele). A que nao saiu fica na lista.
    private func send(_ signed: [SignedTransaction], context: Context) async {
        let (plans, items, wallet, chain, account, engine, session) =
            (context.plans, context.items, context.wallet, context.chain, context.account, context.engine, context.session)
        // Item 4 (auditoria de 17/12/2026): o envio em curso conta como trafego da carteira dele no intervalo da troca.
        let gapPass = WalletSwitchGap.shared.sending(wallet)
        defer { WalletSwitchGap.shared.ended(gapPass) }
        guard signed.count == plans.reduce(0, { $0 + $1.transactions.count }) else {
            return stage = .failed(String(localized: "As assinaturas não conferem com as ordens revisadas. Nada foi enviado."))
        }
        guard session.phase == .unlocked else { return stage = .failed(WalletError.locked.errorDescription ?? "") }
        // Auditoria 4 de 17/12/2026: a epoca do travar deste envio. O motor confere a sessao antes de cada transmissao e de
        // cada envio a um livro (`stillSameSession`), e o laco confere antes de cada linha: travou (ou travou e destravou)
        // depois daqui, nada mais sai.
        let sendEpoch = session.lockEpoch
        let sameSession: @Sendable () async -> Bool = {
            await MainActor.run { session.phase == .unlocked && session.lockEpoch == sendEpoch }
        }
        lockedNote = nil
        // A conta fechada de novo depois dos toques, como na revisao de uma so: a marca de outra chave pode ter chegado no meio.
        if let closed = session.tradeClosedReason(walletID: wallet.id, chain: chain) { return stage = .failed(closed) }
        stage = .sending
        let epoch = await LimitOrderWatch.shared.currentEpoch()
        // A fria so existe na sessao: nenhum aviso de ordem nem arquivo do segundo plano (decisao do dono, 29/11/2026).
        let notices = !wallet.silentWallet
        var report = ColdBatchSendReport(count: items.count)
        var offset = 0
        // Alguma linha ja foi entregue ao motor (pode ter saido algo): o aviso da trava nunca diz que nada foi enviado.
        var handed = false
        for (index, (plan, item)) in zip(plans, items).enumerated() {
            // Travou no meio (ou travou e destravou): nada mais sai, e as que nao foram ficam na lista, com o aviso.
            guard session.phase == .unlocked, session.lockEpoch == sendEpoch else {
                lockedNote = handed
                    ? String(localized: "O app travou no meio do envio. O que não tinha saído não foi enviado; destrave e tente de novo.")
                    : String(localized: "O app travou antes do envio. Nada foi enviado; destrave e tente de novo.")
                break
            }
            let slice = Array(signed[offset..<(offset + plan.transactions.count)])
            offset += plan.transactions.count
            // A gravacao da fila recusada: esta e as seguintes nao saem, e ficam na lista (B3, revisao final de 08/12/2026).
            guard NonceQueue.record(session, wallet: wallet.id, chain: chain, address: account.address, plan: plan, signed: slice,
                                    sells: item.sell.id) else { break }
            let outcome: ColdBatchSendReport.Outcome
            do {
                // Auditoria 4 de 17/12/2026: a chamada completa, com `stillSameSession` (a curta passava nil, e a ordem saia
                // depois da trava: a espera da autorizacao pode levar minutos). A trava da 1inch e o resto como na curta.
                handed = true
                let ids = try await engine.submit(slice, plan: plan, oneInchGate: { true }, stillSameSession: sameSession,
                                                  progress: { _ in }, stop: nil).ids
                outcome = .sent
                TradedAssets.remember([item.sell, item.buy], session: session, wallet: wallet.id)
                if let id = ids.first { afterSent(id, item: item, wallet: wallet, chain: chain, account: account, notices: notices, epoch: epoch, session: session) }
            } catch let refusal as TradeRefusedForSure where refusal.sessionChanged {
                // Pedido de 17/12/2026: o motor conferiu a sessao antes de enviar e o app tinha travado. Nao e recusa de vez: esta
                // e as seguintes ficam na lista (nao foram), as assinadas que nunca sairam saem da fila de nonces, e a tela diz
                // o mesmo da revisao de uma ordem.
                releaseUnbroadcast(refusal.unbroadcast, walletID: wallet.id, chain: chain, session: session)
                // Nada foi enviado so sem nota do motor e sem linha anterior entregue a ele.
                lockedNote = ([refusal.notes.isEmpty && index == 0
                               ? String(localized: "O app travou antes do envio. Nada foi enviado; destrave e tente de novo.")
                               : String(localized: "O app travou no meio do envio. O que não tinha saído não foi enviado; destrave e tente de novo.")]
                              + refusal.notes).joined(separator: " ")
                outcome = .notTried
            } catch let refusal as TradeRefusedForSure {
                // A CoW recusou esta e disse por que: as outras seguem. As assinadas que o motor nunca transmitiu saem da fila.
                releaseUnbroadcast(refusal.unbroadcast, walletID: wallet.id, chain: chain, session: session)
                outcome = .refused(refusal.reason)
            } catch let uncertain as TradeSubmissionUncertain {
                outcome = .uncertain(uncertain.detail)
            } catch {
                outcome = .uncertain((error as? LocalizedError)?.errorDescription)
            }
            guard report.record(index, outcome) else { break }
        }
        // Saem da lista as enviadas e as incertas (podem estar na CoW); ficam as recusadas e as que nao foram.
        let kept = Set(report.keptInList.map { items[$0].id })
        ColdToSignStore.shared.remove(Set(items.map(\.id)).subtracting(kept))
        stage = .done(report)
    }

    /// As transacoes assinadas que o motor nunca transmitiu saem da fila de nonces, ja ou no proximo destravar (o mesmo da revisao
    /// de uma ordem, `TradeReviewFlow.releaseUnbroadcast`).
    private func releaseUnbroadcast(_ ids: [String], walletID: UUID, chain: Chain, session: AppSession) {
        guard !ids.isEmpty else { return }
        session.whenUnlocked { session in
            guard let wallet = session.metadata.wallets.first(where: { $0.id == walletID }), let account = wallet.account(chain) else { return }
            for id in ids { NonceQueue.forget(session, wallet: walletID, chain: chain, address: account.address, hash: id) }
        }
    }

    /// Depois de uma ordem da lista ir para a CoW: o aviso do fim do prazo, e a renovacao quando o dono pediu (a mesma da
    /// ordem de uma so); a ordem vencida que esta refez sai da renovacao.
    private func afterSent(_ orderID: String, item: ColdToSignStore.Item, wallet: WalletMeta, chain: Chain, account: DerivedAccount,
                           notices: Bool, epoch: Int, session: AppSession) {
        if let old = item.entry.replacesRenewal { LimitRenewalCenter.shared.forget(old, session: session) }
        if item.entry.renewOnExpiry {
            let request = LimitOrderRequest(walletID: wallet.id, chain: chain, account: account, sell: item.sell, buy: item.buy,
                                            amountIn: item.entry.amountIn, minimumOut: item.entry.minimumOut, validFor: item.entry.validFor)
            // A lista da fria so tem ordens da CoW: o UID basta.
            LimitRenewalCenter.shared.register(ids: [orderID], plan: nil, request: request, session: session, notify: notices)
        }
        if notices, let uid = Hex.decode(orderID), let validTo = CoWProtocol.validTo(ofUID: uid) {
            Task {
                _ = await PriceAlertCenter.requestPermission()
                await LimitOrderWatch.shared.track(id: orderID, chainID: chain.id, expiresAt: Date(timeIntervalSince1970: TimeInterval(validTo)), epoch: epoch)
            }
        }
    }
}

/// A lista "Para assinar" de uma carteira fria, com "Assinar tudo na Cold".
struct ColdToSignView: View {
    @Environment(AppSession.self) private var session
    let walletID: UUID
    let onClose: () -> Void
    @State private var run = ColdToSignRun()
    private var store: ColdToSignStore { .shared }

    var body: some View {
        let items = store.items(walletID: walletID)
        VStack(spacing: 0) {
            HStack {
                ColdCornerButton(systemImage: "xmark", label: "Fechar") { onClose() }
                Spacer()
            }
            .padding(.horizontal, Space.md)
            switch run.stage {
            case .list: list(items)
            case .planning: waiting(String(localized: "Montando as \(items.count) ordens e conferindo os dados da rede."))
            case .sending: waiting(String(localized: "Enviando as ordens"))
            case .done(let report):
                ColdNoticeScreen(icon: report.allSent ? "checkmark" : (report.sent > 0 ? "checkmark" : "exclamationmark"),
                                 title: ColdToSignTexts.title(report), body: ColdToSignTexts.body(report, ledger: ledger(items)),
                                 note: ColdToSignTexts.note(report, ledger: ledger(items), locked: run.lockedNote),
                                 action: String(localized: "Concluir"), loading: false) { onClose() }
            case .failed(let message):
                ColdNoticeScreen(icon: "exclamationmark", title: String(localized: "Não deu certo"), body: message,
                                 action: String(localized: "Voltar"), loading: false) { run.stage = .list }
            }
        }
        .background(Palette.void.ignoresSafeArea())
        .fullScreenCover(item: Bindable(run).sign) { sign in ColdSignFlow(model: sign) }
        .coldClosesOnLock { onClose() }
        .accessibilityIdentifier("fria-para-assinar")
    }

    private func waiting(_ text: String) -> some View {
        VStack(spacing: Space.md) {
            Spacer()
            ProgressView()
            Text(text).typeStyle(.body).foregroundStyle(Palette.inkSoft).multilineTextAlignment(.center)
            Spacer()
        }
        .padding(.horizontal, Space.gutter)
        .frame(maxWidth: .infinity)
    }

    /// A lista e do XRP Ledger ou da Stellar (a lista e de uma rede por vez).
    private func ledger(_ items: [ColdToSignStore.Item]) -> Bool {
        guard let chain = items.first.flatMap({ Chain.find($0.entry.chainID) }) else { return false }
        return [.xrpl, .stellar].contains(chain.family)
    }

    private func list(_ items: [ColdToSignStore.Item]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Para assinar").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
            Text(ledger(items) ? String(localized: "As ordens são assinadas juntas na Escalibur Cold, cada uma com a sua sequência. Nada vai para a rede antes de todas as assinaturas voltarem conferidas, e elas saem na ordem da lista.")
                 : String(localized: "Cada ordem vai num toque, com a autorização exata da soma antes, quando falta. Nada vai para a CoW antes de todas as assinaturas voltarem conferidas."))
                .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xxs).fixedSize(horizontal: false, vertical: true)
            Text("A lista some quando o app trava. O que já foi assinado continua na rede.")
                .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.xxs).fixedSize(horizontal: false, vertical: true)
            if items.isEmpty {
                Spacer()
                ColdCentered(title: String(localized: "Nenhuma ordem para assinar"),
                             body: String(localized: "Monte a ordem limite e toque em Adicionar à lista. Depois, assine todas de uma vez na Escalibur Cold."))
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: Space.sm) {
                        ForEach(items) { item in row(item) }
                    }
                    .padding(.top, Space.lg)
                }
                ActionFooter {
                    PrimaryButton(title: String(localized: "Assinar tudo na Cold")) {
                        guard let wallet = session.metadata.wallets.first(where: { $0.id == walletID }) else { return }
                        Task { await run.signAll(items, wallet: wallet, session: session) }
                    }
                }
            }
        }
        .padding(.horizontal, Space.gutter)
    }

    private func row(_ item: ColdToSignStore.Item) -> some View {
        let sells = Fmt.crypto(item.entry.amountIn, decimals: item.sell.decimals, symbol: item.sell.symbol, style: .full)
        let receives = Fmt.crypto(item.entry.minimumOut, decimals: item.buy.decimals, symbol: item.buy.symbol, style: .full)
        return HStack(alignment: .top, spacing: Space.sm) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Vende \(sells) e recebe no mínimo \(receives)").typeStyle(.row).foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(item.entry.validFor.map { String(localized: "Vale \(Self.duration($0)) depois de assinada") } ?? String(localized: "Até cancelar"))
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft)
            }
            Spacer(minLength: 0)
            Button { store.remove([item.id]) } label: {
                Image(systemName: "minus.circle").font(.system(size: 17, weight: .medium)).foregroundStyle(Palette.inkSoft)
            }
            .accessibilityLabel(String(localized: "Tirar da lista"))
        }
        .padding(Space.md)
        .background(ColdCard())
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let hours = Int(seconds / 3600)
        return hours >= 24 ? String(localized: "\(hours / 24) dias") : String(localized: "\(max(hours, 1)) horas")
    }
}

/// O que a tela final do "Assinar tudo na Cold" diz: quantas foram, quantas ficaram na lista e por que.
enum ColdToSignTexts {
    static func title(_ report: ColdBatchSendReport) -> String {
        if report.allSent { return String(localized: "\(report.sent) ordens criadas") }
        if report.sent == 0 { return String(localized: "Nenhuma ordem foi criada") }
        return String(localized: "\(report.sent) de \(report.total) ordens criadas")
    }

    /// `ledger`: a lista do XRP Ledger ou da Stellar, que vai para a rede e nao para a CoW.
    static func body(_ report: ColdBatchSendReport, ledger: Bool = false) -> String {
        if report.allSent { return String(localized: "Elas estão em Ordens abertas.") }
        var parts: [String] = []
        if report.sent > 0 { parts.append(String(localized: "As criadas estão em Ordens abertas.")) }
        if report.refused > 0 {
            parts.append(String(localized: "A CoW recusou \(report.refused) e elas continuam na lista Para assinar."))
        }
        if report.notTried > 0 {
            parts.append(String(localized: "\(report.notTried) não chegaram a ir e continuam na lista."))
        }
        if report.uncertain > 0 {
            parts.append(ledger
                ? String(localized: "\(report.uncertain) ficaram sem resposta certa: podem estar na rede. Confira em Ordens abertas antes de criar de novo.")
                : String(localized: "\(report.uncertain) ficaram sem resposta certa: podem estar na CoW. Confira em Ordens abertas antes de criar de novo."))
        }
        return parts.joined(separator: " ")
    }

    /// `locked`: o aviso de que o app travou antes do envio (`ColdToSignRun.lockedNote`), depois dos motivos.
    static func note(_ report: ColdBatchSendReport, ledger: Bool = false, locked: String? = nil) -> String? {
        let reasons = report.reasons
        var parts: [String] = []
        if !reasons.isEmpty {
            parts.append(ledger ? String(localized: "Motivo da rede: \(reasons.joined(separator: "; "))")
                : String(localized: "Motivo da CoW: \(reasons.joined(separator: "; "))"))
        }
        if let locked { parts.append(locked) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

// MARK: Preparar a Solana

/// "Preparar a Solana": antes do primeiro envio de uma conta Solana pela Escalibur Cold, o app cria a conta de nonce da
/// Escalibur dela (uma vez por conta). Com ela, todo envio pela fria comeca avancando o nonce e nao vence nos 60 a 90 s do
/// blockhash recente, enquanto o dono confere no aparelho. A preparacao em si ainda usa o blockhash recente: se vencer antes
/// de o codigo voltar, nada sai e o app monta de novo.
///
/// Conta ja pronta: segue direto para o envio, sem tela. Conta que nao da para preparar (endereco ocupado, outra autoridade):
/// o motivo, e o envio pela fria nao abre.
struct ColdSolanaPrepare: View {
    @Environment(AppSession.self) private var session
    let wallet: WalletMeta
    let account: DerivedAccount
    let close: () -> Void
    let ready: () -> Void

    private enum Stage: Equatable {
        case checking
        case needed
        case working
        case waiting
        case problem(String)
    }

    @State private var stage: Stage = .checking
    /// O endereco da conta de nonce ja recebeu SOL de alguem: a preparacao usa esse saldo e so completa o que faltar.
    @State private var hasBalance = false
    @State private var coldSign: ColdSignModel?
    /// A assinatura desta preparacao ja foi transmitida: a tela espera a conta aparecer na rede.
    @State private var sentID: String?

    var body: some View {
        content
            .background(Palette.void.ignoresSafeArea())
            .coldClosesOnLock { close() }
            .fullScreenCover(item: $coldSign) { sign in ColdSignFlow(model: sign) }
            .task { await check(first: true) }
            .accessibilityIdentifier("fria-preparar-solana")
    }

    @ViewBuilder
    private var content: some View {
        switch stage {
        case .checking:
            ColdNoticeScreen(icon: "clock", title: String(localized: "Conferindo a conta Solana"),
                             body: String(localized: "O app confere se esta conta já está preparada para enviar pela Escalibur Cold."),
                             action: String(localized: "Aguarde"), loading: true) {}
        case .needed, .working:
            ColdNoticeScreen(icon: "lock.shield", title: String(localized: "Preparar a Solana"),
                             body: String(localized: "Uma vez por conta, antes do primeiro envio pela Escalibur Cold. O app cria a conta de nonce desta carteira: com ela, o envio não vence enquanto você confere no aparelho."),
                             note: hasBalance
                                ? String(localized: "O endereço da conta de nonce já recebeu SOL de alguém. O app usa esse saldo e só completa o que faltar para o mínimo; se já bastar, nenhum depósito novo. Um envio assinado e não transmitido continua valendo até o próximo envio desta conta: para anulá-lo, basta fazer outro envio.")
                                : String(localized: "Uns 0,0015 SOL ficam guardados na conta de nonce, que é desta carteira. Um envio assinado e não transmitido continua valendo até o próximo envio desta conta: para anulá-lo, basta fazer outro envio."),
                             action: String(localized: "Preparar a Solana"), loading: stage == .working,
                             secondary: String(localized: "Agora não"), secondaryAction: close) { Task { await prepare() } }
        case .waiting:
            ColdNoticeScreen(icon: "clock", title: String(localized: "Preparando a Solana"),
                             body: String(localized: "A preparação foi transmitida. Assim que a rede confirmar, o envio continua."),
                             action: String(localized: "Aguarde"), loading: true) {}
        case .problem(let text):
            ColdNoticeScreen(icon: "exclamationmark", title: String(localized: "A Solana não foi preparada"), body: text,
                             note: String(localized: "Nada saiu da carteira além do que a revisão mostrou."),
                             action: String(localized: "Tentar de novo"), loading: false,
                             secondary: String(localized: "Fechar"), secondaryAction: close) { Task { await check(first: false) } }
        }
    }

    /// Le a conta de nonce. Pronta: segue para o envio. Depois de uma preparacao transmitida, espera a rede ate uns 90 s.
    private func check(first: Bool) async {
        if first || sentID == nil { stage = .checking }
        let attempts = sentID == nil ? 1 : 45
        for attempt in 0..<attempts {
            // Auditoria de 17/12/2026, M3: a conta de nonce da fria so e lida com ela aberta e o app destravado, contada no
            // intervalo da troca de carteira. Saiu: para aqui, com o "Tentar de novo".
            guard WalletSwitchGap.isOpen(wallet.id, in: session) else {
                stage = .problem(String(localized: "Volte para esta carteira para continuar."))
                return
            }
            do {
                let pass = WalletSwitchGap.shared.sending(wallet)
                defer { WalletSwitchGap.shared.ended(pass) }
                let status = try await SolanaColdPreparation.status(of: account)
                if status == .ready { return ready() }
                hasBalance = status == .neededWithBalance
                if sentID == nil {
                    stage = .needed
                    return
                }
            } catch {
                if sentID == nil || attempt == attempts - 1 {
                    stage = .problem(Self.text(error))
                    return
                }
            }
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { return }
        }
        // A preparacao saiu e a conta nao apareceu: venceu antes de entrar num bloco, ou a rede a recusou.
        sentID = nil
        stage = .problem(String(localized: "A rede ainda não mostra a conta de nonce. Se a preparação venceu antes de entrar num bloco, nada saiu da carteira: prepare de novo."))
    }

    private static func text(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(localized: "Não foi possível falar com a rede Solana agora. Tente de novo.")
    }

    private func prepare() async {
        guard session.phase == .unlocked else {
            stage = .problem(WalletError.locked.errorDescription ?? "")
            return
        }
        stage = .working
        let plan: SigningPlan
        let orders: [ColdOrder]
        do {
            plan = try await SolanaColdPreparation.plan(walletID: wallet.id, account: account)
            orders = try ColdOrderBuilder.build(plan, wallet: wallet.coldOrderWallet)
        } catch is ColdOrderError {
            stage = .problem(String(localized: "A Escalibur Cold ainda não assina esta operação. Nada foi assinado."))
            return
        } catch {
            stage = .problem(Self.text(error))
            return
        }
        let line: (String) -> String? = { label in plan.review.lines.first { $0.label == label }?.value }
        // Conta nova: o deposito; conta que ja tinha saldo: o que completa, ou "nenhum deposito novo". Pelo papel da linha.
        let deposit = plan.review.lines.first { $0.role == .deposit }?.value ?? ""
        let summary = ColdSignModel.Summary(
            title: plan.review.title, amount: deposit,
            destination: plan.review.recipient ?? "", fee: line(String(localized: "Taxa da rede")) ?? "", network: Chain.solana.name, parts: 1,
            hasPassphrase: wallet.coldOrderWallet == .passphrase, riskMarked: false, context: String(localized: "Preparar a Solana")
        )
        coldSign = ColdSignModel(plan: plan, orders: orders, summary: summary, wallet: wallet) { signed in
            coldSign = nil
            Task { await transmit(signed) }
        } onClose: {
            coldSign = nil
            stage = .needed
        }
    }

    private func transmit(_ signed: [SignedTransaction]) async {
        // Item 4 (auditoria de 17/12/2026): o envio em curso conta como trafego da carteira dele no intervalo da troca.
        let gapPass = WalletSwitchGap.shared.sending(wallet)
        defer { WalletSwitchGap.shared.ended(gapPass) }
        guard session.phase == .unlocked, let engine = SendEngines.engine(for: .solana) else {
            stage = .problem(WalletError.locked.errorDescription ?? "")
            return
        }
        stage = .waiting
        do {
            sentID = try await engine.broadcast(signed, chain: .solana)
        } catch {
            // Sem resposta, ela pode ter saido: a leitura da conta decide. Se nao saiu, preparar de novo e seguro (a rede
            // recusa criar a conta duas vezes).
            sentID = signed.last?.id ?? ""
        }
        await check(first: false)
    }
}

// MARK: Anular um envio da Solana

/// "Anular este envio": o envio da Solana assinado na Escalibur Cold e ainda nao entrado continua valendo enquanto o nonce
/// da conta guarda o valor dele. O app monta um envio de 1 lamport para a propria conta, com o nonce na frente
/// (`SolanaColdPreparation.planVoid`), o dono assina no aparelho, e ao entrar ele avanca o nonce: o envio antigo deixa de
/// valer. O que acontece com o antigo, a Atividade mostra pela leitura de sempre.
struct ColdSolanaVoid: View {
    @Environment(AppSession.self) private var session
    let wallet: WalletMeta
    let account: DerivedAccount
    let close: () -> Void

    private enum Stage: Equatable {
        case ready
        case working
        case sent
        case problem(String)
    }

    @State private var stage: Stage = .ready
    @State private var coldSign: ColdSignModel?

    var body: some View {
        content
            .background(Palette.void.ignoresSafeArea())
            .coldClosesOnLock { close() }
            .fullScreenCover(item: $coldSign) { sign in ColdSignFlow(model: sign) }
            .accessibilityIdentifier("fria-anular-solana-tela")
    }

    @ViewBuilder
    private var content: some View {
        switch stage {
        case .ready, .working:
            ColdNoticeScreen(icon: "arrow.uturn.backward", title: String(localized: "Anular o envio assinado"),
                             body: String(localized: "O app monta um envio de 1 lamport para esta mesma conta. Quando ele entrar na rede, o envio assinado antes deixa de valer."),
                             note: String(localized: "Sai só a taxa da rede. No aparelho, confira que o destino é a própria conta."),
                             action: String(localized: "Montar o envio"), loading: stage == .working,
                             secondary: String(localized: "Agora não"), secondaryAction: close) { Task { await start() } }
        case .sent:
            ColdNoticeScreen(icon: "checkmark", title: String(localized: "Envio transmitido"),
                             body: String(localized: "Quando ele entrar na rede, o envio assinado antes deixa de valer. A Atividade mostra o que houve com ele."),
                             action: String(localized: "Concluir"), loading: false, perform: close)
        case .problem(let text):
            ColdNoticeScreen(icon: "exclamationmark", title: String(localized: "O envio não foi anulado"), body: text,
                             note: String(localized: "O envio assinado antes ainda pode entrar."),
                             action: String(localized: "Tentar de novo"), loading: false,
                             secondary: String(localized: "Fechar"), secondaryAction: close) { stage = .ready }
        }
    }

    private func start() async {
        guard session.phase == .unlocked else {
            stage = .problem(WalletError.locked.errorDescription ?? "")
            return
        }
        stage = .working
        let plan: SigningPlan
        let orders: [ColdOrder]
        do {
            plan = try await SolanaColdPreparation.planVoid(walletID: wallet.id, account: account)
            orders = try ColdOrderBuilder.build(plan, wallet: wallet.coldOrderWallet)
        } catch is ColdOrderError {
            stage = .problem(String(localized: "A Escalibur Cold ainda não assina esta operação. Nada foi assinado."))
            return
        } catch {
            stage = .problem((error as? LocalizedError)?.errorDescription ?? String(localized: "Não foi possível falar com a rede Solana agora. Tente de novo."))
            return
        }
        let fee = plan.review.lines.first { $0.label == String(localized: "Taxa da rede") }?.value ?? ""
        let summary = ColdSignModel.Summary(
            title: plan.review.title, amount: Fmt.crypto(1, decimals: Chain.solana.nativeDecimals, symbol: Chain.solana.nativeSymbol, style: .full),
            destination: account.address, fee: fee, network: Chain.solana.name, parts: 1,
            hasPassphrase: wallet.coldOrderWallet == .passphrase, riskMarked: false, context: String(localized: "Anular o envio assinado")
        )
        coldSign = ColdSignModel(plan: plan, orders: orders, summary: summary, wallet: wallet) { signed in
            coldSign = nil
            Task { await transmit(signed) }
        } onClose: {
            coldSign = nil
            stage = .ready
        }
    }

    private func transmit(_ signed: [SignedTransaction]) async {
        // Item 4 (auditoria de 17/12/2026): o envio em curso conta como trafego da carteira dele no intervalo da troca.
        let gapPass = WalletSwitchGap.shared.sending(wallet)
        defer { WalletSwitchGap.shared.ended(gapPass) }
        guard session.phase == .unlocked, let engine = SendEngines.engine(for: .solana) else {
            stage = .problem(WalletError.locked.errorDescription ?? "")
            return
        }
        do {
            _ = try await engine.broadcast(signed, chain: .solana)
            stage = .sent
        } catch {
            stage = .problem((error as? LocalizedError)?.errorDescription ?? String(localized: "O envio não saiu. Nada foi debitado."))
        }
    }
}
