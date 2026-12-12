import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// O motor de envio da TON: TON e USDT (jetton do mestre compilado em `TONJetton`).
///
/// Junta o `TONReader`, que le o estado com o consenso dele (`seqno`, as contas do dono
/// e do destino e o saldo de USDT em dois provedores concordando), e o `TONPlanner`, que
/// valida e monta. Nada aqui assina, nenhum valor
/// que entra na mensagem e lido fora do leitor, e o destino segue para o planejador
/// exatamente como o dono digitou: a grafia (UQ, EQ ou raw) decide o bounce, pela regra
/// do planejador.
///
/// `feeLevel` nao se aplica: a TON nao tem mercado de taxa; a rede cobra o custo real.
struct TONSendEngine: SendEngine {
    let reader: TONReader
    let deadlines: Deadlines
    /// O relogio. Os testes fixam a hora para a validade e o `query_id` serem os mesmos.
    let now: @Sendable () -> Date

    init(reader: TONReader = .shared, deadlines: Deadlines = .shared, now: @escaping @Sendable () -> Date = { Date() }) {
        self.reader = reader
        self.deadlines = deadlines
        self.now = now
    }

    enum Coin: Sendable, Equatable { case ton, usdt }

    // MARK: Destino

    func destination(_ address: String, chain: Chain) async throws -> DestinationInfo {
        do {
            try Self.requireTON(chain)
            let target = try Self.parsedDestination(address)
            let state = try await reader.destinationState(target.address)
            // Mestre ou carteira jetton do USDT no lugar de uma carteira: os dois
            // planejadores recusam. Qualquer outro codigo pode ser carteira de outra
            // versao, e nao ha como dizer que e contrato.
            let tokenContract = target.address == TONJetton.usdtMaster || TONJetton.isUSDTJettonWallet(codeHash: state.codeHash)
            return DestinationInfo(
                exists: state.status != .uninitialized, requiresTag: false, isContract: tokenContract,
                activationMinimum: nil, note: TONEngineText.destinationNote(status: state.status, tokenContract: tokenContract)
            )
        } catch {
            throw TONEngineText.userError(error)
        }
    }

    // MARK: Maximo

    func spendable(_ request: SendRequest) async throws -> Spendable {
        var coin: Coin?
        do {
            let order = try Order(request)
            coin = order.coin
            let at = now()
            switch order.coin {
            case .ton:
                let state = try await reader.chainState(
                    wallet: order.wallet, intent: .ton(to: request.destination, amount: request.amount, comment: order.comment), now: at
                )
                // Com TON e sem caber a taxa com a margem: o saldo e a falta, em vez de zero (pedido do dono, 07/12/2026).
                return .native(
                    maximum: Self.maximumTON(state), free: state.balance, fee: state.estimatedFee + state.estimatedFee, chain: .ton,
                    reserveNote: TONEngineText.margin(state.estimatedFee),
                    feeNote: TONEngineText.tonFee(state.estimatedFee, activatesWallet: state.accountStatus == .uninitialized)
                )
            case .usdt:
                let jetton = try await reader.jettonState(owner: order.wallet.address)
                guard !jetton.balance.isZero else { return Spendable(amount: 0) }
                let state = try await reader.chainState(
                    wallet: order.wallet, intent: .usdt(to: request.destination, amount: jetton.balance, comment: order.comment), now: at
                )
                // O TON nao cobre o que vai junto e a taxa: o planejador recusa (`insufficientBalance`), e a tela diz a falta.
                let needed = TONJetton.attachedTON + state.estimatedFee
                if state.balance < needed {
                    return .tokenWithoutFee(balance: jetton.balance, chain: .ton, needed: needed, available: state.balance)
                }
                return Spendable(
                    amount: jetton.balance,
                    feeNote: TONEngineText.usdtFee(attached: TONJetton.attachedTON, fee: state.estimatedFee, balance: state.balance)
                )
            }
        } catch {
            throw TONEngineText.userError(error, coin: coin)
        }
    }

    // MARK: Plano

    func plan(_ request: SendRequest) async throws -> SigningPlan {
        var coin: Coin?
        do {
            let order = try Order(request)
            coin = order.coin
            let at = now()
            let plan: SigningPlan
            switch order.coin {
            case .ton:
                let state = try await reader.chainState(
                    wallet: order.wallet, intent: .ton(to: request.destination, amount: request.amount, comment: order.comment), now: at
                )
                var amount = request.amount
                if request.sendAll {
                    // Nunca mais do que o dono viu; menos, se o saldo ou a taxa mudaram.
                    amount = min(amount, Self.maximumTON(state))
                    guard !amount.isZero else { throw SendEngineError.message(TONEngineText.insufficientTON) }
                }
                plan = try TONPlanner.planSendTON(
                    walletID: request.walletID, wallet: order.wallet, path: order.path, to: request.destination,
                    amount: amount, comment: order.comment, state: state, now: at, window: request.signingWindow
                )
            case .usdt:
                let jetton = try await reader.jettonState(owner: order.wallet.address)
                let amount = request.sendAll ? min(request.amount, jetton.balance) : request.amount
                let state = try await reader.chainState(
                    wallet: order.wallet, intent: .usdt(to: request.destination, amount: amount, comment: order.comment), now: at
                )
                plan = try TONPlanner.planSendUSDT(
                    walletID: request.walletID, wallet: order.wallet, path: order.path, to: request.destination,
                    amount: amount, comment: order.comment, state: state, jetton: jetton, now: at, window: request.signingWindow
                )
            }
            return try Self.reviewed(plan, for: request)
        } catch {
            throw TONEngineText.userError(error, coin: coin)
        }
    }

    // MARK: Transmissao e acompanhamento

    /// Antes de transmitir o que a Escalibur Cold assinou: a hora da rede (o menor `gen_utime` do ultimo bloco da masterchain
    /// em duas fontes) ja chegou ao `valid_until` gravado na transacao? A carteira recusa com `valid_until <= now`. Sem
    /// leitura, nada se conclui.
    func expiry(of signed: [SignedTransaction], plan: SigningPlan, chain: Chain) async -> SignedExpiry {
        guard chain == .ton, signed.count == 1, plan.transactions.count == 1, let planned = plan.transactions.first as? TONTransfer,
              let now = try? await reader.networkTime()
        else { return .unknown }
        return now >= UInt64(planned.validUntil) ? .expired : .valid
    }

    /// So transmite uma mensagem externa (`ext_in_msg_info$10`) cujo hash de celula e o
    /// id que veio com ela. O id devolvido e esse hash, calculado aqui a partir dos
    /// bytes, e e o mesmo que `status` procura.
    func broadcast(_ signed: [SignedTransaction], chain: Chain) async throws -> String {
        try Self.requireTON(chain)
        guard signed.count == 1, let message = signed.first, message.chainID == Chain.ton.id,
              let decoded = Data(base64Encoded: message.encoded), [UInt8](decoded) == message.raw,
              let root = try? TONBOC.parseRoot(message.raw), Self.isExternalInbound(root),
              Hex.encode(root.hash) == message.id.lowercased()
        else { throw SendEngineError.message(TONEngineText.notOurTransaction) }
        let id = Hex.encode(root.hash)
        let receipt: BroadcastReceipt
        do {
            receipt = try await reader.broadcast(message)
        } catch {
            throw TONEngineText.broadcastError(error)
        }
        guard receipt.id == id else { throw SendEngineError.message(TONEngineText.answerMismatch) }
        if let sent = Self.sentMessage(root) { await deadlines.record(id, sent: sent) }
        return id
    }

    /// O `valid_until` da mensagem externa (2 minutos assinada aqui, 600 s na Escalibur Cold), lido do corpo assinado.
    static func validUntil(_ root: TONCell) -> UInt32? { sentMessage(root)?.validUntil }

    /// O que o acompanhamento precisa da mensagem externa (`TONTransfer.externalMessage`), lido dos proprios bytes: a
    /// carteira de destino dela (a do dono), o `valid_until` e o `seqno`. O corpo vem por referencia: V5R1 com o op "sign" e
    /// 642 bits (a assinatura no fim), V4R2 com a assinatura na frente e 616 bits mais 8 por mensagem; nos dois, o
    /// `valid_until` e o `seqno` vem um depois do outro. Corpo que nao e o de uma carteira V4R2 ou V5R1 da forma que o
    /// app monta: nil, e o acompanhamento nunca a da por vencida.
    static func sentMessage(_ root: TONCell) -> TONSentMessage? {
        do {
            var slice = root.beginParse()
            guard try slice.loadUInt(bits: 2) == 0b10, try slice.loadAddress() == nil, let wallet = try slice.loadAddress() else { return nil }
            _ = try slice.loadCoins()
            if try slice.loadBit() {
                guard try slice.loadBit() else { return nil }
                _ = try slice.loadRef()
            }
            guard try slice.loadBit() else { return nil }
            let body = try slice.loadRef()
            var reader = body.beginParse()
            if body.bitCount == 642 {
                guard try reader.loadUInt(bits: 32) == 0x7369_676E else { return nil }
            } else {
                guard body.bitCount >= 624, (body.bitCount - 616) % 8 == 0 else { return nil }
                _ = try reader.loadBytes(64)
            }
            _ = try reader.loadUInt(bits: 32)
            guard let until = UInt32(exactly: try reader.loadUInt(bits: 32)), let seqno = UInt32(exactly: try reader.loadUInt(bits: 32)) else {
                return nil
            }
            return TONSentMessage(wallet: wallet, seqno: seqno, validUntil: until)
        } catch {
            return nil
        }
    }

    /// A transacao da carteira que processou a mensagem, nas duas APIs. Enquanto nao ha
    /// resultado final, ou a leitura falha, pendente: a tela continua perguntando. "Venceu" so com a prova do leitor (a
    /// hora da rede alem do prazo e o seqno da carteira parado nas duas fontes); o seqno ja usado sem a transacao nos
    /// indexadores tambem fica pendente: a tela nao diz que nada saiu nem convida a enviar de novo.
    func status(_ id: String, chain: Chain) async -> TransferStatus {
        guard chain.id == Chain.ton.id else { return .pending }
        let sent = await deadlines.sent(for: id)
        guard let status = try? await reader.status(of: id, sent: sent, now: now()) else { return .pending }
        switch status {
        case .notFound, .pending: return .pending
        case .confirmed: return .confirmed(detail: TONEngineText.confirmed)
        case .failed(let reason): return reason == "seqnoUsed" ? .pending : .failed(reason: TONEngineText.failure(reason))
        }
    }

    /// O prefixo do `UnsureSend.context` da TON: "ton|seqno|valid_until".
    static let contextPrefix = "ton"

    /// O que o `lookup` precisa depois de o app reabrir: o `seqno` e o `valid_until` da mensagem (a carteira e a conta do
    /// registro). Com eles, "venceu" sai da hora da rede e do seqno da carteira em duas fontes, e nunca da ausencia da
    /// mensagem nos indexadores (pentest final, A2).
    func unsureContext(for plan: SigningPlan) -> String? {
        guard plan.transactions.count == 1, let transfer = plan.transactions.first as? TONTransfer else { return nil }
        return "\(Self.contextPrefix)|\(transfer.seqno)|\(transfer.validUntil)"
    }

    /// A mensagem do registro: da memoria deste processo, ou do `context` gravado com a conta que enviou.
    static func sentMessage(_ send: UnsureSend) -> TONSentMessage? {
        let parts = (send.context ?? "").split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == contextPrefix, let seqno = UInt32(parts[1]), let until = UInt32(parts[2]),
              case .success(let parsed) = TONAddress.parse(send.address)
        else { return nil }
        return TONSentMessage(wallet: parsed.address, seqno: seqno, validUntil: until)
    }

    /// Para o registro dos envios sem resposta. Com a mensagem conhecida (da memoria ou do `context`), "os indexadores nao
    /// conhecem" nunca solta a conta sozinho: enquanto o prazo nao passou na hora da rede, ou o seqno nao fecha, e "sem
    /// resposta". O seqno ja usado sem a transacao nos indexadores deixa de segurar a conta com a nota que manda conferir,
    /// e nunca diz que nada saiu. Sem a mensagem (registro de versao antiga), vale a regra comum do registro.
    func lookup(_ send: UnsureSend, chain: Chain) async -> SendLookup {
        guard chain.id == Chain.ton.id else { return .noAnswer }
        let memory = await deadlines.sent(for: send.hash)
        let sent = memory ?? Self.sentMessage(send)
        guard let status = try? await reader.status(of: send.hash, sent: sent, now: now()) else { return .noAnswer }
        switch status {
        case .notFound: return sent == nil ? .notFound : .noAnswer
        case .failed(reason: "seqnoUsed"): return .seenUnclear(note: TONEngineText.seqnoUsed)
        default: return SendLookup(status) { TONEngineText.failure($0) }
        }
    }

    // MARK: O pedido conferido

    /// O pedido conferido antes de qualquer leitura: rede, carteira, ativo e destino.
    struct Order {
        let wallet: TONWallet
        let path: DerivationPath
        let coin: Coin
        let comment: String?

        init(_ request: SendRequest) throws {
            try TONSendEngine.requireTON(request.chain)
            wallet = try TONSendEngine.wallet(of: request.account)
            path = request.account.path
            coin = try TONSendEngine.coin(request.asset)
            _ = try TONSendEngine.parsedDestination(request.destination)
            comment = request.tag.flatMap { $0.isEmpty ? nil : $0 }
            // Antes de qualquer leitura da rede: a estimativa da taxa ja leva o comentario a toncenter (revisao de seguranca,
            // 09/11/2026).
            // A conferencia inteira do comentario (tamanho, segredo, caractere de formato): o comentario mal formado tambem nao
            // chega a toncenter.
            _ = try TONPlanner.checkedComment(comment)
        }
    }

    static func requireTON(_ chain: Chain) throws {
        guard chain.id == Chain.ton.id else { throw SendEngineError.unsupported(chain) }
    }

    /// A carteira do dono. A mesma chave tem um endereco por versao de contrato, e a
    /// versao certa e a que da o endereco guardado da conta (V4R2 nas carteiras novas,
    /// W5 em algumas importadas). Nenhuma versao dando o endereco: a conta nao confere.
    static func wallet(of account: DerivedAccount) throws -> TONWallet {
        guard account.chainID == Chain.ton.id, case .success(let stored) = TONAddress.parse(account.address) else {
            throw SendEngineError.message(TONEngineText.keyMismatch)
        }
        for version in TONWalletVersion.allCases {
            if let wallet = try? TONWallet(publicKey: account.publicKey, version: version), wallet.address == stored.address {
                return wallet
            }
        }
        throw SendEngineError.message(TONEngineText.keyMismatch)
    }

    /// TON, ou o USDT do mestre compilado. Qualquer outro jetton fica fora.
    static func coin(_ asset: Asset) throws -> Coin {
        guard asset.chainID == Chain.ton.id else { throw SendEngineError.message(TONEngineText.unsupportedAsset) }
        if asset.isCustom, let reason = CustomToken.sendUnavailableReason(.ton) { throw SendEngineError.unavailable(reason) }
        switch asset.kind {
        case .native:
            return .ton
        case .token(let contract):
            guard case .success(let master) = TONAddress.parse(contract), master.address == TONJetton.usdtMaster else {
                throw SendEngineError.message(TONEngineText.unsupportedAsset)
            }
            return .usdt
        case .issued:
            throw SendEngineError.message(TONEngineText.unsupportedAsset)
        }
    }

    static func parsedDestination(_ text: String) throws -> TONAddress.Parsed {
        switch Address.validate(text, for: .ton) {
        case .failure(let problem):
            throw SendEngineError.message(TONEngineText.address(problem))
        case .success(let destination):
            guard case .success(let parsed) = TONAddress.parse(destination.address) else {
                throw SendEngineError.message(TONEngineText.address(.malformed))
            }
            return parsed
        }
    }

    /// Os dois primeiros bits da celula raiz: `ext_in_msg_info$10`.
    static func isExternalInbound(_ root: TONCell) -> Bool {
        var slice = root.beginParse()
        return (try? slice.loadUInt(bits: 2)) == 0b10
    }

    // MARK: Maximo

    /// O saldo menos a taxa estimada e mais uma taxa de folga. O planejador aceita ate
    /// saldo menos taxa, mas a taxa cobrada e a da execucao real: se passar da estimativa
    /// com a conta no limite, a transferencia falha na fase de acao e a taxa e cobrada do
    /// mesmo jeito. Com valor menor a mensagem nao cresce, entao a estimativa vale.
    static func maximumTON(_ state: TONChainState) -> BigUInt {
        state.balance.subtractingReportingUnderflow(state.estimatedFee + state.estimatedFee) ?? 0
    }

    // MARK: Revisao

    /// O plano so sai se o destino e o comentario dele forem os pedidos. Acrescenta os
    /// avisos que dependem de onde o dono ja enviou: primeiro envio e endereco parecido
    /// com um conhecido (docs/seguranca.md §4.10). O resto fica como o planejador fez.
    static func reviewed(_ plan: SigningPlan, for request: SendRequest) throws -> SigningPlan {
        let review = plan.review
        let comment = request.tag.flatMap { $0.isEmpty ? nil : $0 }
        guard review.kind == .send, plan.chain.id == Chain.ton.id, plan.walletID == request.walletID,
              Address.sameRecipient(review.recipient, request.destination, chain: .ton), review.recipientTag == comment
        else { throw SendEngineError.message(TONEngineText.planMismatch) }

        var warnings = review.warnings
        let known = request.knownAddresses
        if let lookalike = AddressPoisoning.lookalike(request.destination, among: known + [request.account.address], chain: .ton) {
            warnings.append(.lookalikeAddress(known: lookalike))
        }
        if !known.contains(where: { Address.sameRecipient($0, request.destination, chain: .ton) }) {
            warnings.append(.firstSendToAddress)
        }
        return plan.addingWarnings(warnings)
    }
}

extension TONSendEngine {
    /// O que cada mensagem transmitida nesta execucao do app leva nos bytes (carteira, seqno e `valid_until`), para
    /// `status` saber quando "nao encontrada" pode virar "venceu". So na memoria e so as mais recentes: depois
    /// de reabrir o app, vale o `context` do registro dos envios sem resposta; sem nenhum dos dois, a mensagem fica
    /// pendente ate aparecer, o que nunca declara falha cedo demais.
    actor Deadlines {
        static let shared = Deadlines()
        static let capacity = 64

        private var entries: [(id: String, sent: TONSentMessage)] = []

        func record(_ id: String, sent: TONSentMessage) {
            let key = id.lowercased()
            entries.removeAll { $0.id == key }
            entries.append((key, sent))
            if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
        }

        func sent(for id: String) -> TONSentMessage? {
            let key = id.lowercased()
            return entries.last { $0.id == key }?.sent
        }
    }
}
