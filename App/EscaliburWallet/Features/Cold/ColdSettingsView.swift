import EscaliburCold
import PhotosUI
import SwiftUI

/// Os ajustes de uma carteira fria (galeria, grupo G): nome, registro de toques, firmware, conferir um endereco no
/// aparelho, buscar as contas de novo, a imagem da tela do aparelho, ajuda e esquecer este aparelho.
struct ColdSettingsView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    let walletID: UUID
    @State private var records: [ColdTapRecord] = []
    @State private var renaming = false
    @State private var newName = ""
    @State private var forgetting = false
    @State private var rereading = false
    @State private var checking: ColdCheckRoute?
    /// A foto escolhida no seletor do sistema (sem acesso a biblioteca): passa direto para a tela do recorte.
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var choosingPhoto = false
    @State private var picture: ColdPictureRoute?

    private var wallet: WalletMeta? { session.metadata.wallets.first { $0.id == walletID } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.md) {
                    ColdDeviceShape().fill(Color(hex: 0x26262B)).overlay(ColdDeviceShape().stroke(Palette.edgeStrong, lineWidth: 1))
                        .frame(width: 52, height: 84).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: wallet?.name ?? "Escalibur Cold").typeStyle(.heading).foregroundStyle(Palette.ink)
                        if let since = wallet?.coldConnectedAt ?? wallet?.createdAt {
                            Text("Sessão aberta às \(since.formatted(date: .omitted, time: .shortened))")
                                .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        }
                    }
                }
                .padding(.top, Space.md)

                group {
                    row("pencil", String(localized: "Nome"), value: wallet?.name) {
                        newName = wallet?.name ?? ""
                        renaming = true
                    }
                    NavigationLink { ColdTapLogView(walletID: walletID) } label: {
                        rowLabel("clock.arrow.circlepath", String(localized: "Registro de toques"), value: "\(records.count)")
                    }
                    .buttonStyle(RowStyle(surface: .body))
                    .accessibilityIdentifier("fria-registro")
                    NavigationLink { ColdFirmwareView(reported: wallet?.coldFirmwareShown) } label: {
                        rowLabel("cpu", String(localized: "Firmware do aparelho"), value: wallet?.coldFirmwareShown)
                    }
                    .buttonStyle(RowStyle(surface: .body))
                    .accessibilityIdentifier("fria-firmware")
                }
                .padding(.top, Space.lg)

                Text("Aparelho").typeStyle(.label).foregroundStyle(Palette.inkSoft).padding(.top, Space.lg)
                group {
                    row("candybarphone", String(localized: "Conferir um endereço"),
                        value: ColdCheckAddressCard.available ? nil : String(localized: "Em breve")) {
                        if let account = wallet?.account(.bitcoin) { checking = ColdCheckRoute(chain: .bitcoin, address: account.address) }
                    }
                    .disabled(!ColdCheckAddressCard.available)
                    .accessibilityIdentifier("fria-conferir-endereco")
                    row("arrow.clockwise", String(localized: "Buscar as contas de novo"), value: nil) { rereading = true }
                    row("photo", String(localized: "Imagem da tela do aparelho"), value: nil) { choosingPhoto = true }
                        .accessibilityIdentifier("fria-imagem")
                    NavigationLink { ColdHelpView() } label: {
                        rowLabel("questionmark.circle", String(localized: "Ajuda"), value: nil)
                    }
                    .buttonStyle(RowStyle(surface: .body))
                    .accessibilityIdentifier("fria-ajuda")
                }
                .padding(.top, Space.xs)

                Button {
                    session.endColdSession()
                    dismiss()
                } label: {
                    HStack(spacing: Space.sm) {
                        Image(systemName: "xmark.circle").font(.system(size: 16, weight: .medium))
                        Text("Fechar a sessão").typeStyle(.row)
                        Spacer()
                    }
                    .foregroundStyle(Palette.ink)
                    .padding(.horizontal, Space.md).frame(height: Height.rowCompact)
                }
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                    .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
                .padding(.top, Space.lg)
                .accessibilityIdentifier("fria-fechar-sessao")
                Text("A carteira fria sai do app até você encostar de novo. A conexão fica.")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs).fixedSize(horizontal: false, vertical: true)

                Button { forgetting = true } label: {
                    HStack(spacing: Space.sm) {
                        Image(systemName: "trash").font(.system(size: 16, weight: .medium))
                        Text("Esquecer este aparelho").typeStyle(.row)
                        Spacer()
                    }
                    .foregroundStyle(Palette.down)
                    .padding(.horizontal, Space.md).frame(height: Height.rowCompact)
                }
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                    .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
                .padding(.top, Space.lg)
                .accessibilityIdentifier("fria-esquecer")
                Text("As chaves nunca estiveram neste iPhone. O app guarda só a conexão. Os endereços e os saldos somem quando o app trava.")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Space.gutter)
            .padding(.bottom, Space.xl)
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle(wallet?.name ?? "Escalibur Cold")
        .navigationBarTitleDisplayMode(.inline)
        // O registro de toques e os ajustes da fria nao ficam abertos com o app travado.
        .coldClosesOnLock {
            records = []
            dismiss()
        }
        .task { records = (try? await ColdServices.tapLog.records(walletID: walletID)) ?? [] }
        .alert("Nome da carteira", isPresented: $renaming) {
            TextField("Nome", text: $newName)
            Button("Cancelar", role: .cancel) {}
            Button("Salvar") { session.rename(walletID, to: newName) }
        }
        .fullScreenCover(isPresented: $forgetting) {
            ColdForgetView { confirmed in
                forgetting = false
                guard confirmed, let wallet else { return }
                Task {
                    await ColdServices.forget(wallet)
                    try? await session.remove(wallet, credential: nil)
                    dismiss()
                }
            }
        }
        .fullScreenCover(isPresented: $rereading) {
            ColdConnectFlow(readingDevice: wallet?.coldDeviceKey) { rereading = false }
        }
        .photosPicker(isPresented: $choosingPhoto, selection: $pickedPhoto, matching: .images, preferredItemEncoding: .compatible)
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            pickedPhoto = nil
            picture = ColdPictureRoute(item: item)
        }
        .fullScreenCover(item: $picture) { route in
            ColdPictureFlow(model: ColdPictureModel(wallet: wallet), item: route.item) { picture = nil }
        }
        .fullScreenCover(item: $checking) { route in
            ColdCheckAddressFlow(model: ColdCheckModel(chain: route.chain, address: route.address, wallet: wallet)) { checking = nil }
        }
    }

    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
            .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
    }

    private func row(_ icon: String, _ title: String, value: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) { rowLabel(icon, title, value: value) }.buttonStyle(RowStyle(surface: .body))
    }

    private func rowLabel(_ icon: String, _ title: String, value: String?) -> some View {
        HStack(spacing: Space.sm) {
            Image(systemName: icon).font(.system(size: 16, weight: .medium)).foregroundStyle(Palette.inkSoft).frame(width: 24)
            Text(title).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
            Spacer(minLength: Space.xs)
            if let value { Text(verbatim: value).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1).fixedSize() }
            Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
        }
        .padding(.horizontal, Space.md)
        .frame(height: Height.rowCompact)
        .contentShape(Rectangle())
    }
}

/// "Esquecer este aparelho?": o app apaga a conexao e os enderecos; a Escalibur Cold nao muda.
struct ColdForgetView: View {
    let onDone: (Bool) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                ColdCornerButton(systemImage: "xmark", label: "Fechar") { onDone(false) }
                Spacer()
            }
            .padding(.horizontal, Space.md)
            Spacer()
            ColdSeal(systemImage: "trash", tint: Palette.down, fill: Palette.downTint)
            VStack(spacing: Space.xs) {
                Text("Esquecer este aparelho?").typeStyle(.title).foregroundStyle(Palette.ink)
                Text("O app apaga a conexão com este aparelho e fecha a sessão. Nada muda na Escalibur Cold: as chaves e o saldo continuam nela.")
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                Text("No aparelho, em Celulares conectados, apague também este iPhone.")
                    .typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.xs)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Space.gutter).padding(.top, Space.md)
            Spacer()
            ActionFooter {
                DestructiveButton(title: String(localized: "Esquecer")) { onDone(true) }
                TertiaryButton(title: String(localized: "Cancelar")) { onDone(false) }
            }
        }
        .background(Palette.void.ignoresSafeArea())
    }
}

/// O registro de toques de uma carteira fria (PEDIDO-COMPLETO 7.4): cada toque com o que foi pedido, quanto foi e voltou,
/// como acabou, e as conferencias. So na memoria da sessao da fria: some quando o app trava.
struct ColdTapLogView: View {
    let walletID: UUID
    var preview: [ColdTapRecord]?
    @State private var records: [ColdTapRecord] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if records.isEmpty {
                    Text("Nenhum toque ainda").typeStyle(.row).foregroundStyle(Palette.ink).padding(.top, Space.md)
                    Text("Cada vez que o iPhone encosta na Escalibur Cold, o app anota aqui o que foi pedido, quantos bytes foram e quantos voltaram.")
                        .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xxs).fixedSize(horizontal: false, vertical: true)
                } else {
                    summary.padding(.top, Space.md)
                    ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                        Text(group.title).typeStyle(.label).foregroundStyle(Palette.inkSoft).padding(.top, Space.lg).padding(.bottom, Space.xs)
                        ForEach(group.records) { record in
                            NavigationLink { ColdTapEntryView(record: record) } label: { line(record) }
                                .buttonStyle(RowStyle())
                        }
                    }
                    Text("O registro vale só nesta sessão e some quando o app trava.").typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.lg)
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.bottom, Space.xl)
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle(String(localized: "Registro de toques"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if let preview { records = preview; return }
            records = (try? await ColdServices.tapLog.records(walletID: walletID)) ?? []
        }
    }

    private var summary: some View {
        let failed = records.filter { !$0.passedAllChecks }.count
        return HStack(alignment: .top, spacing: Space.sm) {
            Image(systemName: failed == 0 ? "checkmark" : "exclamationmark.triangle.fill")
                .font(.system(size: 15, weight: .bold)).foregroundStyle(failed == 0 ? Palette.success : Palette.caution)
            VStack(alignment: .leading, spacing: 2) {
                Text(failed == 0 ? String(localized: "Nada além do pedido voltou") : String(localized: "Um toque trouxe algo fora do pedido"))
                    .typeStyle(.row).foregroundStyle(Palette.ink)
                Text(failed == 0 ? String(localized: "Em todos os \(records.count) toques, o aparelho só mandou o que cada pedido espera.")
                     : String(localized: "Toques com aviso: \(failed). Abra cada um para ver o que veio."))
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
    }

    private var groups: [(title: String, records: [ColdTapRecord])] {
        let calendar = Calendar.current
        var result: [(String, [ColdTapRecord])] = []
        for record in records {
            let title: String
            if calendar.isDateInToday(record.startedAt) { title = String(localized: "Hoje") }
            else if calendar.isDateInYesterday(record.startedAt) { title = String(localized: "Ontem") }
            else { title = record.startedAt.formatted(date: .abbreviated, time: .omitted) }
            if result.last?.0 == title { result[result.count - 1].1.append(record) } else { result.append((title, [record])) }
        }
        return result
    }

    private func line(_ record: ColdTapRecord) -> some View {
        HStack(spacing: Space.sm) {
            Image(systemName: ColdTapTexts.icon(record.purpose))
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.ink)
                .frame(width: 36, height: 36).background(Circle().fill(Palette.rail))
            VStack(alignment: .leading, spacing: 2) {
                Text(ColdTapTexts.title(record)).typeStyle(.row).foregroundStyle(Palette.ink)
                HStack(spacing: 0) {
                    if record.outcome != .completed {
                        Text(ColdTapTexts.outcome(record.outcome)).foregroundStyle(Palette.caution)
                        Text(verbatim: " · ").foregroundStyle(Palette.inkSoft)
                    } else if let context = record.context {
                        Text(verbatim: context).foregroundStyle(Palette.inkSoft).lineLimit(1)
                        Text(verbatim: " · ").foregroundStyle(Palette.inkSoft)
                    }
                    Text(record.startedAt.formatted(date: .omitted, time: .shortened)).foregroundStyle(Palette.inkSoft)
                }
                .typeStyle(.note)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("Foram \(record.counters.apduBytesToDevice) B").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                Text("Voltaram \(record.counters.apduBytesFromDevice) B").typeStyle(.note).foregroundStyle(Palette.inkSoft)
            }
        }
        .frame(height: Height.row)
    }
}

/// Um toque do registro, por inteiro.
struct ColdTapEntryView: View {
    let record: ColdTapRecord

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(ColdTapTexts.title(record)).typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
                Text(verbatim: [record.startedAt.formatted(date: .abbreviated, time: .shortened), record.context].compactMap { $0 }.joined(separator: " · "))
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                VStack(spacing: Space.xs) {
                    fact(String(localized: "Duração"), record.duration.formatted(.number.precision(.fractionLength(1))) + " s")
                    fact(String(localized: "Como acabou"), ColdTapTexts.outcome(record.outcome))
                    fact(String(localized: "Foram ao aparelho"),
                         String(localized: "\(record.counters.apduBytesToDevice) bytes em \(record.counters.messagesToDevice.count) mensagens"))
                    fact(String(localized: "Voltaram do aparelho"),
                         String(localized: "\(record.counters.apduBytesFromDevice) bytes em \(record.counters.messagesFromDevice.count) mensagens"))
                    fact(String(localized: "Trocas de APDU"), "\(record.counters.apdus)")
                    if let order = record.orderID { fact(String(localized: "Pedido"), order) }
                    if let notes = record.returnNotes, !notes.isEmpty {
                        fact(String(localized: "Código que não abriu"), notes.joined(separator: ", "))
                    }
                }
                .padding(Space.md)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                    .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
                .padding(.top, Space.md)

                Text("Conferências do app").typeStyle(.label).foregroundStyle(Palette.inkSoft).padding(.top, Space.lg)
                ForEach(record.checks, id: \.kind) { check in
                    HStack(alignment: .top, spacing: Space.sm) {
                        Image(systemName: check.passed ? "checkmark" : "exclamationmark.triangle.fill")
                            .font(.system(size: 14, weight: .bold)).foregroundStyle(check.passed ? Palette.success : Palette.caution)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ColdTapTexts.check(check)).typeStyle(.row).foregroundStyle(Palette.ink)
                            Text(check.passed ? ColdTapTexts.checkDetail(check.kind)
                                 : String(localized: "Fora do esperado: \(check.detail.joined(separator: ", "))"))
                                .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, Space.sm)
                }
                HStack(alignment: .top, spacing: Space.sm) {
                    Image(systemName: "info.circle").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Os bytes batem com o aparelho").typeStyle(.row).foregroundStyle(Palette.ink)
                        Text("Compare com Rádio, no aparelho: \(record.counters.apduBytesToDevice + record.counters.apduBytesFromDevice) bytes neste toque.")
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, Space.sm)
                Text("O registro prova que nada além do pedido passou pelo toque. Ele não confere a matemática da assinatura.")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.lg).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Space.gutter)
            .padding(.bottom, Space.xl)
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle(String(localized: "Um toque"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).typeStyle(.note).foregroundStyle(Palette.inkSoft)
            Spacer()
            Text(verbatim: value).typeStyle(.note).foregroundStyle(Palette.ink)
        }
    }
}

enum ColdTapTexts {
    static func title(_ record: ColdTapRecord) -> String {
        switch record.purpose {
        case .pairing: return String(localized: "Conexão, toque \(record.step) de 3")
        case .readAccounts: return String(localized: "Buscar os endereços")
        case .signDeliver: return String(localized: "Entregar o pedido")
        case .signScan: return String(localized: "Ler a assinatura pela câmera")
        case .checkAddress: return String(localized: "Conferir um endereço")
        case .sendPicture: return String(localized: "Mandar a imagem da tela")
        }
    }

    static func icon(_ purpose: ColdTapPurpose) -> String {
        switch purpose {
        case .pairing: return "link"
        case .readAccounts: return "arrow.down"
        case .signScan: return "qrcode.viewfinder"
        case .signDeliver: return "arrow.up"
        case .checkAddress: return "checkmark"
        case .sendPicture: return "photo"
        }
    }

    static func outcome(_ outcome: ColdTapOutcome) -> String {
        switch outcome {
        case .completed: return String(localized: "Concluído")
        case .movedAway: return String(localized: "Saiu antes do fim")
        case .noResponse: return String(localized: "Sem resposta")
        case .wrongDevice: return String(localized: "Outro aparelho")
        case .timedOut: return String(localized: "Tempo esgotado")
        case .cancelled: return String(localized: "Cancelado")
        case .declined: return String(localized: "Recusado no aparelho")
        case .needsPermission: return String(localized: "Pediu licença no aparelho")
        case .failed: return String(localized: "Erro")
        }
    }

    static func check(_ check: ColdTapCheck) -> String {
        switch check.kind {
        case .onlyExpectedMessages: return String(localized: "Só vieram mensagens deste pedido")
        case .sizesWithinBounds: return String(localized: "Os tamanhos são os esperados")
        case .resultSizeExpected: return String(localized: "A assinatura tem o tamanho esperado")
        }
    }

    static func checkDetail(_ kind: ColdTapCheck.Kind) -> String {
        switch kind {
        case .onlyExpectedMessages: return String(localized: "O aparelho só mandou o que este pedido espera.")
        case .sizesWithinBounds: return String(localized: "Nenhuma mensagem maior do que o pedido permite.")
        case .resultSizeExpected: return String(localized: "O app calculou o tamanho antes do toque.")
        }
    }
}

/// A folha dos ajustes da fria, pelo id da carteira.
struct ColdSettingsRoute: Identifiable { let id: UUID }

/// O cartao da Carteira com a fria escolhida: "Conectada a este iPhone · O app le os saldos. So o aparelho assina."
struct ColdConnectedCard: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.sm) {
                Image(systemName: "candybarphone").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.ink).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sessão aberta").typeStyle(.row).foregroundStyle(Palette.ink)
                    Text("Some quando o app trava. Só o aparelho assina.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                }
                Spacer()
                Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
            }
            .padding(.horizontal, Space.md)
            .frame(height: 68)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("fria-cartao")
    }
}
