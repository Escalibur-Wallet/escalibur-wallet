import EscaliburChains
import EscaliburCore
import EscaliburEngines
import Foundation
import UserNotifications

/// As pontes da carteira: guardadas nos metadados cifrados (`BridgeRecord`, sem segredo) e
/// acompanhadas enquanto o app esta aberto e destrancado. A chegada so conta com a entrega
/// conferida no destino em dois RPCs (`BridgeEngine.progress`).
@MainActor
@Observable
final class BridgeCenter {
    static let shared = BridgeCenter()
    nonisolated static let category = "ponte"

    /// O ultimo andamento lido de cada ponte em curso, por id.
    private(set) var progress: [UUID: BridgeEngine.Progress] = [:]
    private var checking = false

    func records(_ session: AppSession) -> [BridgeRecord] {
        guard let wallet = session.selectedWallet else { return [] }
        return (session.metadata.bridges ?? []).filter { $0.walletID == wallet.id }.sorted { $0.createdAt > $1.createdAt }
    }

    /// As em curso primeiro; das terminadas, as 5 mais recentes.
    func visible(_ session: AppSession) -> [BridgeRecord] {
        let all = records(session)
        return all.filter { $0.state == .pending } + all.filter { $0.state != .pending }.prefix(5)
    }

    func add(_ record: BridgeRecord, session: AppSession) {
        var list = session.metadata.bridges ?? []
        list.removeAll { $0.depositTxHash == record.depositTxHash }
        list.append(record)
        // Guarda as 50 mais recentes: o resto ja esta na Atividade das duas redes.
        session.metadata.bridges = Array(list.sorted { $0.createdAt > $1.createdAt }.prefix(50))
        try? session.persist()
        progress[record.id] = .depositPending
    }

    /// Tira da lista, a pedido do dono ("Tirar da lista"), so o registro terminado (`BridgeRecord.removable`): o que ainda
    /// pode estar a caminho nunca sai. `force`: o deposito recusado com certeza na transmissao (`BridgeNothingSent`), que nada
    /// levou.
    func forget(_ id: UUID, session: AppSession, force: Bool = false) {
        guard let record = session.metadata.bridges?.first(where: { $0.id == id }), force || record.removable else { return }
        session.metadata.bridges?.removeAll { $0.id == id }
        try? session.persist()
        progress[id] = nil
    }

    /// O resgate do CCTP assinado, anotado ANTES de transmitir (como a fila de nonces): o acompanhamento confere ele no
    /// destino. `nil`: a transmissao recusada com certeza, nada saiu.
    func markClaim(_ id: UUID, hash: String?, session: AppSession) {
        guard var list = session.metadata.bridges, let index = list.firstIndex(where: { $0.id == id }) else { return }
        list[index].claimTxHash = hash?.lowercased()
        list[index].claimedAt = hash == nil ? nil : Date()
        session.metadata.bridges = list
        try? session.persist()
        progress[id] = hash == nil ? .needsClaim : .claiming
    }

    /// Le o andamento das pontes em curso. Chegada e reembolso conferidos ficam gravados.
    ///
    /// So as da carteira aberta, e como as outras leituras dela (auditoria de 17/12/2026, M-1, varredura): logo depois de uma
    /// troca de ou para uma silenciosa, o primeiro pedido espera o intervalo (`WalletSwitchGap`); outra carteira escolhida ou o
    /// travar no meio, nada mais sai (antes a leitura da anterior seguia ate a ultima ponte dela).
    func refresh(session: AppSession) async {
        guard !checking, session.phase == .unlocked, let wallet = session.selectedWallet else { return }
        let pending = records(session).filter { $0.state == .pending }
        guard !pending.isEmpty else { return }
        checking = true
        defer { checking = false }
        let stillWanted: @MainActor () -> Bool = { session.phase == .unlocked && session.selectedWallet?.id == wallet.id }
        guard let pass = await WalletSwitchGap.shared.clear(for: wallet, stillWanted: stillWanted) else { return }
        defer { WalletSwitchGap.shared.ended(pass) }
        for record in pending {
            guard !Task.isCancelled, stillWanted() else { return }
            guard let read = try? await BridgeEngine.shared.progress(record) else { continue }
            progress[record.id] = read
            switch read {
            case .arrived(let hash, let amount):
                // Hash vazio: cunhado no destino por outra transacao (o nonce da mensagem usado), sem o hash dela.
                settle(record.id, state: .arrived, hash: hash.isEmpty ? nil : hash, amount: amount, session: session)
                // A ponte da fria nao vira aviso: a Central de Notificacoes guardaria a chegada depois de a sessao acabar.
                if !session.coldIDsSeen.contains(record.walletID) { await notifyArrival(record, amount: amount) }
            case .refunded(let hash):
                settle(record.id, state: .refunded, hash: hash, amount: nil, session: session)
            case .depositFailed:
                settle(record.id, state: .failed, hash: nil, amount: nil, session: session)
            case .notSent:
                // Nunca entrou na rede, com prova (`BridgeEngine.depositNeverLeft`): para de acompanhar; o dono tira da lista.
                settle(record.id, state: .failed, hash: nil, amount: nil, notSent: true, session: session)
            default:
                break
            }
        }
    }

    private func settle(_ id: UUID, state: BridgeRecord.State, hash: String?, amount: BigUInt?, notSent: Bool = false, session: AppSession) {
        guard var list = session.metadata.bridges, let index = list.firstIndex(where: { $0.id == id }) else { return }
        list[index].state = state
        list[index].notSent = notSent ? true : nil
        list[index].settledTxHash = hash
        list[index].receivedAmount = amount?.decimalString
        session.metadata.bridges = list
        try? session.persist()
    }

    private func notifyArrival(_ record: BridgeRecord, amount: BigUInt) async {
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .authorized, let to = record.to else { return }
        // Modo calculadora: nenhum aviso sai (a guarda unica, `CalculatorMode`).
        guard CalculatorMode.notificationsAllowed else { return }
        let content = UNMutableNotificationContent()
        // Sem valor nem moeda (pentest de 14/10/2026, B1): a tela bloqueada nao conta o
        // que a carteira tem. O valor esta na lista de pontes, com o app aberto.
        content.title = String(localized: "Sua ponte chegou")
        content.body = String(localized: "Conferido na \(to.chain.name). Abra a Escalibur para ver.")
        content.sound = .default
        content.categoryIdentifier = Self.category
        try? await center.add(UNNotificationRequest(identifier: "ponte.\(record.id.uuidString)", content: content, trigger: nil))
    }
}

/// O texto do andamento de uma ponte, para a lista e o painel.
enum BridgeText {
    static func status(_ record: BridgeRecord, _ progress: BridgeEngine.Progress?) -> (title: String, detail: String, done: Bool) {
        let from = record.from?.chain.name ?? record.fromChainID
        let to = record.to?.chain.name ?? record.toChainID
        switch record.state {
        case .arrived:
            let amount = record.receivedAmount.flatMap(BigUInt.init(decimal:)).map {
                Fmt.crypto($0, decimals: record.to.map { record.asset.decimals(on: $0) } ?? 18, symbol: record.asset.symbol)
            } ?? record.asset.symbol
            return (String(localized: "Chegou na \(to)"), String(localized: "\(amount), conferido na rede de destino."), true)
        case .refunded:
            return (String(localized: "Devolvido na \(from)"), String(localized: "Nenhum relayer entregou no prazo, e o Across devolveu o depósito para a sua conta."), true)
        case .failed:
            if record.notSent == true {
                return (String(localized: "O depósito não saiu"), String(localized: "Este depósito nunca entrou na \(from) e não entra mais. Nada saiu da conta."), true)
            }
            return (String(localized: "O depósito não saiu"), String(localized: "A transação falhou na \(from). Só a taxa de rede foi cobrada."), true)
        case .pending:
            switch progress {
            case .depositPending?, nil:
                return (String(localized: "Confirmando na \(from)"), String(localized: "O depósito está entrando na rede."), false)
            case .notSent?:
                return (String(localized: "O depósito não saiu"), String(localized: "Este depósito nunca entrou na \(from) e não entra mais. Nada saiu da conta."), true)
            case .needsClaim?:
                // O resgate existe (`BridgeClaimFlow`): o botao "Resgatar" aparece no painel da ponte, na carteira que assina.
                let gas = record.to?.chain.nativeSymbol ?? ""
                return (String(localized: "A entrega da Circle falhou"), String(localized: "O USDC queimado só pode ser cunhado para a sua conta. O resgate é uma transação na \(to) que você assina e paga em \(gas)."), false)
            case .claiming?:
                return (String(localized: "Resgatando na \(to)"), String(localized: "O resgate foi enviado. A chegada é conferida na rede de destino."), false)
            case .refundPending?:
                return (String(localized: "Prazo da entrega vencido"), String(localized: "Nenhum relayer entregou no prazo. O Across devolve o depósito para a sua conta na \(from), o que pode levar algumas horas."), false)
            case .mismatch?:
                return (String(localized: "A entrega não confere"), String(localized: "O destino mostrou algo diferente do que você assinou. Confira a Atividade das duas redes."), false)
            default:
                if record.route == .usdt0 {
                    return (String(localized: "A caminho da Tron"), String(localized: "A LayerZero espera a confirmação na \(from) e o contrato da Tether entrega o USDT na sua conta Tron, em uns minutos."), false)
                }
                if record.route.isCCTP {
                    return (String(localized: "A caminho da \(to)"), record.route == .cctpFast
                        ? String(localized: "A Circle atesta e entrega em menos de 1 minuto.")
                        : String(localized: "A Circle espera a finalidade da \(from), \(standardTime(record)), e entrega."), false)
                }
                // O tempo da cotacao da rota, como no formulario; registros antigos, sem ele, ficam com o texto de antes.
                if let seconds = record.estimatedSeconds, seconds >= 120 {
                    let minutes = seconds / 60
                    return (String(localized: "A caminho da \(to)"), String(localized: "Um relayer do Across entrega em uns \(minutes) minutos."), false)
                }
                return (String(localized: "A caminho da \(to)"), String(localized: "Um relayer do Across entrega em segundos."), false)
            }
        }
    }

    /// O tempo da transferencia padrao pela rede de origem, da tabela da Circle (`CCTPStandardTime`).
    static func standardTime(_ record: BridgeRecord) -> String {
        record.from.map { CCTPStandardTime.of($0.chain).text } ?? CCTPStandardTime.unlisted.text
    }
}
