import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Enviar XRP.
///
/// Junta o `XRPLReader` (conta do dono e destino lidos em dois servidores no mesmo
/// ledger validado; reservas e taxa do `server_info`) e o `XRPLPlanner` (RequireDest,
/// DepositAuth, DisallowXRP, reserva de ativacao, teto de taxa, LastLedgerSequence de
/// ledger validado + 20). A tag de destino sai de `SendRequest.tag`. Nada e assinado
/// aqui.
struct XRPLSendEngine: SendEngine {
    let reader: XRPLReader
    /// O relogio do registro dos envios sem resposta (`silenceOutlasted`); os testes dao o seu.
    let now: @Sendable () -> Date

    init(reader: XRPLReader = .shared, now: @escaping @Sendable () -> Date = { Date() }) {
        self.reader = reader
        self.now = now
    }

    // MARK: Destino

    /// Se a conta existe e se exige tag (lsfRequireDestTag). Conta que nao existe so
    /// nasce com a reserva base, lida agora do `server_info`.
    ///
    /// `destinationState` pede a conta de origem so para o `deposit_authorized`, que o
    /// plano le de novo com a conta certa. Aqui vai o proprio destino, que sempre pode
    /// depositar em si mesmo: a resposta nao e usada.
    func destination(_ address: String, chain: Chain) async throws -> DestinationInfo {
        try requireChain(chain)
        guard case .success(let parsed) = Address.validate(address, for: .xrpl) else {
            throw SendEngineError.message(XRPLEngineSupport.text(.invalidDestination(.malformed)))
        }
        do {
            let state = try await reader.destinationState(address: parsed.address, source: parsed.address)
            guard state.readings.count >= 2, Set(state.readings).count == 1 else {
                throw SendEngineError.message(NetworkFailureText.disagree)
            }
            switch state.readings[0] {
            case .notFound:
                let ledger = try await reader.ledgerState()
                return DestinationInfo(
                    exists: false, activationMinimum: ledger.reserveBase,
                    note: kitText("Esta conta ainda não existe no XRP Ledger. O primeiro envio ativa a conta e precisa ser de pelo menos \(XRPLEngineSupport.xrp(ledger.reserveBase)).")
                )
            case .found(let flags):
                var notes: [String] = []
                if flags & XRPLAccountFlags.disallowXRP != 0 {
                    notes.append(kitText("Esta conta pediu para não receber XRP. Nesta versão a carteira não envia para ela."))
                }
                if flags & XRPLAccountFlags.depositAuth != 0 {
                    notes.append(kitText("Esta conta só aceita depósitos de quem ela autorizou antes. O envio é conferido na revisão."))
                }
                return DestinationInfo(
                    exists: true, requiresTag: flags & XRPLAccountFlags.requireDestTag != 0,
                    note: notes.isEmpty ? nil : notes.joined(separator: " ")
                )
            }
        } catch {
            throw XRPLEngineSupport.translate(error)
        }
    }

    // MARK: Maximo

    /// Saldo menos a reserva (base mais uma por objeto da conta) menos a taxa.
    func spendable(_ request: SendRequest) async throws -> Spendable {
        try check(request)
        let owner = try XRPLEngineSupport.owner(request.account)
        do {
            async let ledgerState = reader.ledgerState()
            async let accountState = reader.accountState(address: owner)
            let ledger = try await ledgerState
            let account: XRPLAccountState
            do {
                account = try await accountState
            } catch ReaderError.accountNotFound {
                return Spendable(
                    amount: BigUInt(),
                    reserveNote: kitText("Esta conta ainda não existe no XRP Ledger. Ela passa a existir quando receber pelo menos \(XRPLEngineSupport.xrp(ledger.reserveBase)).")
                )
            }
            let fee = XRPLPlanner.fee(openLedgerFee: ledger.openLedgerFee)
            guard fee <= XRPLPlanner.maxFeeDrops else { throw XRPLPlanError.feeAboveCap(fee: fee, cap: XRPLPlanner.maxFeeDrops) }
            let reserve = ledger.reserveBase + BigUInt(account.ownerCount) * ledger.reserveIncrement
            let objects = account.ownerCount == 0
                ? ""
                : " " + (account.ownerCount == 1
                    ? kitText("Inclui 1 objeto da conta, como linha de confiança ou oferta aberta.")
                    : kitText("Inclui \(account.ownerCount) objetos da conta, como linha de confiança ou oferta aberta."))
            let free = XRPLPlanner.spendable(account: account, ledger: ledger)
            return .native(
                maximum: free.subtractingReportingUnderflow(fee) ?? BigUInt(), free: free, fee: fee, chain: .xrpl,
                reserveNote: kitText("\(XRPLEngineSupport.xrp(reserve)) ficam reservados pela rede enquanto a conta existir.\(objects)"),
                feeNote: kitText("Já descontada a taxa da rede, de \(XRPLEngineSupport.xrp(fee)).")
            )
        } catch {
            throw XRPLEngineSupport.translate(error)
        }
    }

    // MARK: Plano

    func plan(_ request: SendRequest) async throws -> SigningPlan {
        try check(request)
        let owner = try XRPLEngineSupport.owner(request.account)
        let tag = try XRPLEngineSupport.tag(request.tag)
        do {
            async let ledgerState = reader.ledgerState()
            async let accountState = reader.accountState(address: owner)
            async let destinationState = reader.destinationState(address: request.destination, source: owner)
            let ledger = try await ledgerState
            let account = try await accountState
            let destination = try await destinationState
            // "Enviar tudo" com o estado lido agora, nao com o maximo que a tela mostrou.
            let drops = request.sendAll
                ? XRPLPlanner.spendable(account: account, ledger: ledger)
                    .subtractingReportingUnderflow(XRPLPlanner.fee(openLedgerFee: ledger.openLedgerFee)) ?? BigUInt()
                : request.amount
            return try XRPLPlanner.planSend(
                XRPLSendIntent(destination: request.destination, destinationTag: tag, drops: drops),
                signer: try .init(path: request.account.path, publicKey: request.account.publicKey),
                account: account, ledger: ledger, destination: destination, walletID: request.walletID,
                window: request.signingWindow
            )
        } catch {
            throw XRPLEngineSupport.translate(error)
        }
    }

    // MARK: Transmissao

    func broadcast(_ signed: [SignedTransaction], chain: Chain) async throws -> String {
        try requireChain(chain)
        guard signed.count == 1, let transaction = signed.first else {
            throw SendEngineError.message(NetworkFailureText.inconsistent)
        }
        let ledger: XRPLLedgerState
        do {
            ledger = try await reader.ledgerState()
        } catch {
            throw XRPLEngineSupport.translate(error)
        }
        return try await Self.submit(transaction, validatedLedger: ledger.validatedLedgerIndex, reader: reader).id
    }

    /// Antes de anotar e transmitir: o LastLedgerSequence gravado na transacao contra o ultimo ledger validado, a mesma
    /// conta do `submit`. Ledger validado igual ou alem dele: nenhum ledger futuro a aceita.
    func expiry(of signed: [SignedTransaction], plan: SigningPlan, chain: Chain) async -> SignedExpiry {
        guard chain == .xrpl, signed.count == 1, let transaction = signed.first,
              let last = XRPLEngineSupport.lastLedgerSequence(transaction.raw),
              let ledger = try? await reader.ledgerState()
        else { return .unknown }
        return last > ledger.validatedLedgerIndex ? .valid : .expired
    }

    /// Transmite uma transacao assinada e devolve o id calculado aqui e o resultado
    /// provisorio do servidor.
    ///
    /// Antes, confere que ela ainda pode entrar: o LastLedgerSequence gravado nela tem de
    /// estar a frente do ultimo ledger validado. Depois, guarda esse numero para o
    /// acompanhamento.
    static func submit(
        _ signed: SignedTransaction, validatedLedger: UInt32, reader: XRPLReader
    ) async throws -> (id: String, provisional: String?) {
        let (id, last) = try readyToSubmit(signed, validatedLedger: validatedLedger)
        do {
            let receipt = try await reader.broadcast(signed)
            guard receipt.id.uppercased() == id else { throw ReaderError.broadcastMismatch }
            XRPLSubmissions.lastLedger.remember(last, for: id)
            return (id, receipt.provisionalResult)
        } catch {
            throw XRPLEngineSupport.translate(error)
        }
    }

    /// As conferencias de `submit` antes de qualquer byte sair: o id dos bytes e o prazo ainda aberto. O que falha aqui prova
    /// que nada foi transmitido (a troca le isto antes do primeiro passo, auditoria de 19/12/2026, M1).
    static func readyToSubmit(_ signed: SignedTransaction, validatedLedger: UInt32) throws -> (id: String, last: UInt32) {
        let id = try XRPLEngineSupport.localID(signed)
        guard let last = XRPLEngineSupport.lastLedgerSequence(signed.raw) else {
            throw SendEngineError.message(NetworkFailureText.inconsistent)
        }
        guard last > validatedLedger else {
            throw SendEngineError.message(kitText("O prazo da transação venceu antes do envio. Nada foi debitado. Revise de novo."))
        }
        return (id, last)
    }

    /// Final quando dois servidores dizem o mesmo. Com o LastLedgerSequence guardado na
    /// transmissao, "nao achada" com a busca completa ate ele vira "venceu".
    /// c-216: o "venceu" so com o ledger validado de todos os donos `proofMargin` alem do prazo, lido a parte
    /// (`expiryProven`); sem isso, pendente, e a tela segue perguntando.
    /// c-217: as pontas sao lidas ANTES do `tx` (elas so andam para frente: lidas depois, nao mostram que ja estavam la quando
    /// a busca respondeu). Sem elas, a pergunta sem o prazo, que nunca diz "venceu" (o mesmo resultado de antes: o "venceu"
    /// sem a prova virava pendente).
    func status(_ id: String, chain: Chain) async -> TransferStatus {
        guard chain == .xrpl else { return .pending }
        var last = XRPLSubmissions.lastLedger.recall(id.uppercased())
        if let known = last, await !expiryProven(known) { last = nil }
        guard let answer = try? await reader.status(of: id, lastLedgerSequence: last) else { return .pending }
        return Self.transfer(answer)
    }

    /// c-216: o ledger validado de todos os donos ja passou do prazo com a folga, lido a parte do `tx`
    /// (`XRPLReader.everyoneValidatedThrough`): a busca completa so prova "nao entra mais" com isso. Qualquer leitura que
    /// falhe, ou um dono abaixo, e "nao provado".
    func expiryProven(_ last: UInt32) async -> Bool {
        let (through, overflow) = last.addingReportingOverflow(Self.proofMargin)
        guard !overflow else { return false }
        return await reader.everyoneValidatedThrough(through)
    }

    /// Para o registro dos envios sem resposta. O `LastLedgerSequence` vem da transmissao aceita nesta sessao ou, c-214, do
    /// prazo gravado com o registro antes de os bytes sairem (`UnsureBound`): com ele, o `tx` de todos os donos com a busca
    /// completa ate esse ledger e sem a transacao prova que ela nao entra mais, e o registro sai uns 80 s depois do plano (na
    /// fria, depois dos 150 ou 300 ledgers dela), e nao 30 minutos depois.
    ///
    /// c-215: a busca completa vai ate `proofMargin` ledgers alem do prazo (a busca so e completa com esses ledgers ja
    /// validados no servidor). Sem a prova (um dono fora do ar, no banco do disjuntor ou discordando, ou "pendente", que com o
    /// prazo na pergunta tambem e um servidor dizendo "nao entra mais" e o outro ainda nao), a pergunta sem o prazo, a regra de
    /// antes: "nao conhece" comeca os 30 minutos, e a conta nao fica presa enquanto um dono estiver fora do ar. Essa pergunta
    /// separa a transacao vista (na fila de um servidor, ou validada) da que ninguem conhece; nada sai antes da regra de antes.
    ///
    /// c-216/c-217: a pergunta com o prazo so depois de o ledger validado de todos os donos, lido ANTES dela, ja estar
    /// `proofMargin` alem do prazo (`expiryProven`); sem isso, direto a pergunta sem o prazo, a regra de antes.
    ///
    /// CI de d025400b (suite "Veredito negativo sem todos os donos", revisao de 08/12/2026): com o prazo conhecido, um dono
    /// que NAO RESPONDE (as pontas ou a busca com o prazo) e "sem resposta", e a conta segue segurada, como antes de c-215.
    /// A pergunta sem o prazo, que com "nao conhece" comecaria os 30 minutos, so quando todos responderam: as pontas ainda
    /// abaixo do prazo com a folga (a transacao pode estar a caminho: "vista" ou "nao conhece", a regra de antes, que tambem
    /// contava os 30 minutos antes do prazo), ou a busca com o prazo dizendo "pendente". O c-215 tirava a trava de um dono
    /// fora do ar; isso contrariava esta regra da auditoria e foi desfeito so para o dono em silencio.
    func lookup(_ send: UnsureSend, chain: Chain) async -> SendLookup {
        guard chain == .xrpl else { return .noAnswer }
        let recorded = send.bound.flatMap { $0.kind == .xrplLedger ? UInt32(exactly: $0.last) : nil }
        if let last = XRPLSubmissions.lastLedger.recall(send.hash.uppercased()) ?? recorded,
           case let (proofLedger, overflow) = last.addingReportingOverflow(Self.proofMargin), !overflow {
            // c-221 (auditoria, L1): o dono em silencio segura so ate uma hora depois do prazo previsto da transacao
            // (`silenceOutlasted`); dali, a pergunta sem o prazo, em que "nao conhece" comeca a regra dos 30 minutos. "Venceu"
            // continua so com a prova inteira: a pergunta sem o prazo nunca diz isso.
            let outlasted = Self.silenceOutlasted(send, now: now())
            switch await reader.validatedHeads(through: proofLedger) {
            case .unanswered:
                guard outlasted else { return .noAnswer }
            case .through:
                if let bounded = try? await reader.status(of: send.hash, lastLedgerSequence: proofLedger) {
                    if case .pending = bounded {} else { return Self.unsureLookup(bounded) }
                } else if !outlasted {
                    return .noAnswer
                }
            case .below:
                break
            }
        }
        guard let plain = try? await reader.status(of: send.hash) else { return .noAnswer }
        return Self.unsureLookup(plain)
    }

    /// c-221: o silencio de um dono ja passou bem do prazo da transacao: uma hora depois do `expectedBy` gravado, ou, sem ele (o
    /// prazo so lembrado nesta sessao), da hora do envio mais a janela mais longa (a da fria com a linha de confianca antes).
    static func silenceOutlasted(_ send: UnsureSend, now: Date) -> Bool {
        let longest = TimeInterval(XRPLPlanner.validityLedgers(.coldDevice, requests: 2) + proofMargin) * secondsPerLedger + proofSlack
        let deadline = send.bound?.expectedBy ?? send.sentAt.addingTimeInterval(longest)
        return now.timeIntervalSince(deadline) > silenceAfterDeadline
    }

    /// c-221: quanto o silencio de um dono segura alem do prazo previsto.
    static let silenceAfterDeadline: TimeInterval = 60 * 60

    /// Ledgers validados alem do `LastLedgerSequence` antes de aceitar "nao entra mais" (a Solana espera 150 blocos, a
    /// Stellar 30 s): um servidor que acabou de validar o ultimo ledger do prazo ainda nao e prova folgada.
    static let proofMargin: UInt32 = 2

    private static func unsureLookup(_ answer: TransactionStatus) -> SendLookup {
        SendLookup(answer) { reason in
            if case .failed(let text) = Self.transfer(.failed(reason: reason)) { return text }
            return reason
        }
    }

    /// c-214: o `LastLedgerSequence` da ultima transacao assinada (a oferta, na troca com a linha de confianca antes; o id do
    /// registro e o dela), lido dos proprios bytes. A estimativa da tela conta da hora do plano, uns 4 s por ledger.
    func unsureBound(for plan: SigningPlan, signed: [SignedTransaction], window: SigningWindow) async -> UnsureBound? {
        guard plan.chain == .xrpl, let transaction = signed.last, let last = XRPLEngineSupport.lastLedgerSequence(transaction.raw) else { return nil }
        let ledgers = XRPLPlanner.validityLedgers(window, requests: plan.transactions.count)
        return UnsureBound(kind: .xrplLedger, last: UInt64(last), knownSince: Date(),
                           expectedBy: plan.createdAt.addingTimeInterval(TimeInterval(ledgers + Self.proofMargin) * Self.secondsPerLedger + Self.proofSlack))
    }

    /// Para a estimativa da tela: um ledger fecha a cada 3,5 a 4 s, e a busca completa ate o prazo chega uns segundos depois.
    static let secondsPerLedger: TimeInterval = 4
    static let proofSlack: TimeInterval = 15

    static func transfer(_ status: TransactionStatus) -> TransferStatus {
        switch status {
        case .notFound, .pending:
            return .pending
        case .confirmed(let block, _):
            return .confirmed(detail: block.map { kitText("Validada no ledger \(EngineFormat.grouped($0)), que já é final.") })
        case .failed(let reason):
            if reason == "expired" {
                return .failed(reason: kitText("O prazo venceu antes de a transação entrar num ledger. Nada foi debitado."))
            }
            return .failed(reason: kitText("A transação entrou num ledger e falhou. Só a taxa foi cobrada."))
        }
    }

    // MARK: Apoio

    private func requireChain(_ chain: Chain) throws {
        guard chain == .xrpl else { throw SendEngineError.message(NetworkFailureText.wrongAccount) }
    }

    /// O pedido e do XRP Ledger e em XRP: o planejador de envio so envia XRP.
    private func check(_ request: SendRequest) throws {
        try requireChain(request.chain)
        if request.asset.isCustom, let reason = CustomToken.sendUnavailableReason(.xrpl) { throw SendEngineError.unavailable(reason) }
        guard request.asset.chainID == Chain.xrpl.id, request.asset.kind == .native else {
            throw SendEngineError.message(kitText("Enviar tokens pelo XRP Ledger chega numa atualização em breve. XRP já funciona."))
        }
    }
}
