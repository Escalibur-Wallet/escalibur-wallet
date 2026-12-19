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

    /// As em curso e acompanhadas primeiro; das terminadas, as 5 mais recentes. As paradas ficam fora (`stopped`).
    func visible(_ session: AppSession) -> [BridgeRecord] {
        let all = records(session)
        return all.filter(\.tracked) + all.filter { $0.state != .pending }.prefix(5)
    }

    /// As que o dono parou de acompanhar (re-auditoria de 19/12/2026, N2): so em "Mostrar pontes paradas", de onde voltam.
    func stopped(_ session: AppSession) -> [BridgeRecord] {
        records(session).filter(\.stopped)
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

    /// "Parar de acompanhar", com a confirmacao do dono: so a ponte que nao fecha sozinha (`BridgeEngine.stopsWithConfirmation`:
    /// o deposito sem confirmacao, a cunhagem sem conferir; auditoria de 19/12/2026, L8). O registro nao e apagado (re-auditoria,
    /// N2): sai de "Suas pontes", nao e mais lido na rede, e volta com `resume`. No CCTP, o resgate sai dele.
    func stop(_ id: UUID, session: AppSession) {
        guard var list = session.metadata.bridges, let index = list.firstIndex(where: { $0.id == id }), list[index].tracked,
              BridgeEngine.stopsWithConfirmation(progress[id]) else { return }
        list[index].stoppedAt = Date()
        session.metadata.bridges = list
        try? session.persist()
        progress[id] = nil
    }

    /// "Voltar a acompanhar": a ponte parada volta para "Suas pontes" e para a leitura, com a busca da cunhagem sem esperar.
    func resume(_ id: UUID, session: AppSession) {
        guard var list = session.metadata.bridges, let index = list.firstIndex(where: { $0.id == id }), list[index].stoppedAt != nil else { return }
        list[index].stoppedAt = nil
        session.metadata.bridges = list
        try? session.persist()
        BridgeEngine.shared.searchMintSoon(id)
    }

    /// O resgate do CCTP assinado, anotado ANTES de transmitir (como a fila de nonces): o acompanhamento confere ele no
    /// destino. `nil`: a transmissao recusada com certeza, nada saiu. `false`: a marca nao foi gravada (o registro sumiu ou a
    /// gravacao falhou), e nada muda; quem transmite nao transmite (auditoria de 19/12/2026, L5).
    @discardableResult
    func markClaim(_ id: UUID, hash: String?, session: AppSession) -> Bool {
        guard let before = session.metadata.bridges, let index = before.firstIndex(where: { $0.id == id }) else { return false }
        var list = before
        list[index].claimTxHash = hash?.lowercased()
        list[index].claimedAt = hash == nil ? nil : Date()
        session.metadata.bridges = list
        do {
            try session.persist()
        } catch {
            session.metadata.bridges = before
            return false
        }
        progress[id] = hash == nil ? .needsClaim : .claiming
        return true
    }

    /// Le o andamento das pontes em curso. Chegada e reembolso conferidos ficam gravados.
    ///
    /// So as da carteira aberta, e como as outras leituras dela (auditoria de 17/12/2026, M-1, varredura): logo depois de uma
    /// troca de ou para uma silenciosa, o primeiro pedido espera o intervalo (`WalletSwitchGap`); outra carteira escolhida ou o
    /// travar no meio, nada mais sai (antes a leitura da anterior seguia ate a ultima ponte dela).
    func refresh(session: AppSession) async {
        guard !checking, session.phase == .unlocked, let wallet = session.selectedWallet else { return }
        // As paradas pelo dono nao vao a rede (N2).
        let pending = records(session).filter(\.tracked)
        guard !pending.isEmpty else { return }
        checking = true
        defer { checking = false }
        let stillWanted: @MainActor () -> Bool = { session.phase == .unlocked && session.selectedWallet?.id == wallet.id }
        guard let pass = await WalletSwitchGap.shared.clear(for: wallet, stillWanted: stillWanted) else { return }
        defer { WalletSwitchGap.shared.ended(pass) }
        for record in pending {
            guard !Task.isCancelled, stillWanted() else { return }
            guard let read = try? await BridgeEngine.shared.progress(record) else { continue }
            // O resgate marcado ou desmarcado durante a leitura: ela e de antes dele, e nao apaga o "resgatando" (L2).
            guard let current = session.metadata.bridges?.first(where: { $0.id == record.id }), current.claimTxHash == record.claimTxHash,
                  current.tracked else { continue }
            progress[record.id] = read
            switch read {
            case .arrived(let hash, let amount):
                // Sempre com a entrega conferida no destino e o hash dela (o nonce usado sozinho nao chega aqui: `mintedUnverified`).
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
    /// `cold`: a ponte e de uma Escalibur Cold, que ainda nao assina o resgate do CCTP (re-auditoria de 19/12/2026, N3).
    static func status(_ record: BridgeRecord, _ progress: BridgeEngine.Progress?, cold: Bool = false) -> (title: String, detail: String, done: Bool) {
        let from = record.from?.chain.name ?? record.fromChainID
        let to = record.to?.chain.name ?? record.toChainID
        if record.stopped {
            return (String(localized: "Acompanhamento parado"),
                    String(localized: "A Escalibur não confere mais esta ponte. Toque em “Voltar a acompanhar” para ver o andamento de novo."), true)
        }
        switch record.state {
        case .arrived:
            let amount = record.receivedAmount.flatMap(BigUInt.init(decimal:)).map {
                Fmt.crypto($0, decimals: record.to.map { record.asset.decimals(on: $0) } ?? 18, symbol: record.asset.symbol)
            } ?? record.asset.symbol
            return (String(localized: "Chegou na \(to)"), String(localized: "\(amount), conferido na rede de destino."), true)
        case .refunded:
            return (String(localized: "Devolvido na \(from)"), String(localized: "Nenhum relayer entregou no prazo, e o Across devolveu o depósito para a sua conta."), true)
        case .failed:
            if record.notSent == true { return (String(localized: "O depósito não saiu"), notSentDetail(record, from: from), true) }
            return (String(localized: "O depósito não saiu"), String(localized: "A transação falhou na \(from). Só a taxa de rede foi cobrada."), true)
        case .pending:
            switch progress {
            case .depositPending?, nil:
                return (String(localized: "Confirmando na \(from)"), String(localized: "O depósito está entrando na rede."), false)
            case .notSent?:
                return (String(localized: "O depósito não saiu"), notSentDetail(record, from: from), true)
            case .depositUnknown?:
                return (String(localized: "Depósito sem confirmação"), String(localized: "A rede não mostra este depósito, e a carteira não consegue provar se ele ainda entra. Confira a Atividade da \(from) e o seu saldo."), false)
            case .mintedUnverified?:
                return (String(localized: "Cunhagem sem conferir"), String(localized: "A rede de destino diz que a mensagem da Circle desta ponte já foi recebida, mas a carteira não achou a transação para conferir que o USDC chegou à sua conta. Confira o seu saldo de USDC na \(to)."), false)
            case .needsClaim?:
                // O resgate existe (`BridgeClaimFlow`): o botao "Resgatar" aparece no painel da ponte, na carteira do aparelho que
                // assina. A Escalibur Cold ainda nao assina o resgate (N3): sem botao, e o texto diz isso.
                if cold, !BridgeClaimFlow.coldSignsClaim {
                    return (String(localized: "A entrega da Circle falhou"), String(localized: "O USDC queimado só pode ser cunhado para a sua conta na \(to). A Escalibur Cold ainda não assina o resgate nesta versão, e a carteira continua acompanhando esta ponte."), false)
                }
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

    /// O deposito que nunca entrou, com prova: o valor da ponte nao saiu. A autorizacao que saiu antes dele, no mesmo plano,
    /// pode ter entrado, com a taxa dela (auditoria de 19/12/2026, L8).
    static func notSentDetail(_ record: BridgeRecord, from: String) -> String {
        record.approvalSent == true
            ? String(localized: "Este depósito não entrou na \(from) e não entra mais: o valor da ponte não saiu da conta. A autorização enviada antes dele pode ter entrado, com a taxa dela; ela vale só para este valor.")
            : String(localized: "Este depósito não entrou na \(from) e não entra mais: o valor da ponte não saiu da conta.")
    }

    /// A confirmacao de "Parar de acompanhar" (re-auditoria de 19/12/2026, N2). No CCTP, o resgate sai do registro: nao parar
    /// sem o USDC na conta. Nos dois, de onde a ponte volta.
    static var stopCCTP: String {
        String(localized: "Se o USDC ainda não chegou à sua conta, não pare: o resgate, se for preciso, sai deste acompanhamento. Parada, a ponte sai de “Suas pontes” e fica em “Mostrar pontes paradas”, de onde volta com “Voltar a acompanhar”.")
    }

    static var stopOther: String {
        String(localized: "A Escalibur deixa de conferir esta ponte, e ela sai de “Suas pontes”. Ela fica em “Mostrar pontes paradas”, de onde volta com “Voltar a acompanhar”. Se o valor chegar ou voltar, ele aparece no saldo e na Atividade das redes.")
    }

    /// O tempo da transferencia padrao pela rede de origem, da tabela da Circle (`CCTPStandardTime`).
    static func standardTime(_ record: BridgeRecord) -> String {
        record.from.map { CCTPStandardTime.of($0.chain).text } ?? CCTPStandardTime.unlisted.text
    }
}
