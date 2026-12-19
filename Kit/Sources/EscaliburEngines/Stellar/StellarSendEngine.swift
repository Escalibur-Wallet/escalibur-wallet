import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Enviar XLM e os ativos da lista curada pela Stellar.
///
/// Junta o `StellarReader` (sequence da conta confirmada por dois provedores, destino
/// lido nos dois, com o memo obrigatorio do SEP-29 valendo se qualquer um disser) e o
/// `StellarPlanner` (CreateAccount para destino novo, reserva, teto de taxa, validade de
/// 180 s). O memo sai de `SendRequest.tag`. Nada e assinado aqui.
struct StellarSendEngine: SendEngine {
    let reader: StellarReader
    /// O relogio. Os testes usam a hora das respostas gravadas.
    let now: @Sendable () -> Date

    init(reader: StellarReader = StellarReader(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.reader = reader
        self.now = now
    }

    // MARK: Destino

    /// Se a conta existe e se exige memo. Conta que nao existe recebe so XLM, por um
    /// CreateAccount de pelo menos o minimo do planejador (duas reservas de base).
    func destination(_ address: String, chain: Chain) async throws -> DestinationInfo {
        try requireChain(chain)
        guard case .success = Address.validate(address, for: .stellar) else {
            throw SendEngineError.message(StellarPlanError.invalidDestination(.malformed).reason)
        }
        do {
            let state = try await reader.destination(address)
            if state.exists {
                // Endereco M ja carrega o id do cliente: o SEP-29 nao se aplica a ele.
                let requiresMemo = state.memoRequired && StellarMuxedAccount(address: address)?.isMuxed != true
                return DestinationInfo(
                    exists: true, requiresTag: requiresMemo,
                    note: requiresMemo ? kitText("Esta conta exige memo (SEP-29). Sem ele o depósito se perde.") : nil
                )
            }
            let minimum = try StellarEngineSupport.activationMinimum(try await reader.networkState())
            return DestinationInfo(
                exists: false, activationMinimum: minimum,
                note: kitText("Esta conta ainda não existe na Stellar. O primeiro envio cria a conta, só pode ser em XLM e precisa ser de pelo menos \(StellarEngineSupport.xlm(minimum)).")
            )
        } catch {
            throw StellarEngineSupport.translate(error)
        }
    }

    // MARK: Maximo

    /// XLM: saldo menos a reserva da conta e das subentradas, o que ofertas ja
    /// prometeram vender e a taxa. Ativo emitido: o saldo livre da linha de confianca.
    func spendable(_ request: SendRequest) async throws -> Spendable {
        try requireChain(request.chain)
        let source = try StellarEngineSupport.source(request.account)
        let asset = try StellarEngineSupport.stellar(request.asset, allowCustom: true)
        do {
            async let owner = reader.ownerAccount(source.account)
            async let networkState = reader.networkState()
            let network = try await networkState
            guard let account = try await owner else {
                return Spendable(amount: BigUInt(), reserveNote: StellarEngineSupport.accountMissing)
            }
            guard let fee = StellarEngineSupport.feePerOperation(network) else { throw StellarPlanError.feeAboveCeiling }
            _ = try StellarEngineSupport.activationMinimum(network)
            let free = account.spendable(baseReserve: network.baseReserve)
            if asset.isNative {
                let locked = account.balance.subtractingReportingUnderflow(free) ?? BigUInt()
                return .native(
                    maximum: free.subtractingReportingUnderflow(fee) ?? BigUInt(), free: free, fee: fee, chain: .stellar,
                    reserveNote: kitText("\(StellarEngineSupport.xlm(locked)) ficam reservados pela rede enquanto a conta, as linhas de confiança e as ofertas dela existirem."),
                    feeNote: kitText("Já descontada a taxa máxima da rede, de \(StellarEngineSupport.xlm(fee)).")
                )
            }
            guard let line = account.trustline(for: asset) else {
                return Spendable(amount: BigUInt(), reserveNote: kitText("A conta ainda não aceita \(asset.code)."))
            }
            // Sem XLM livre para a taxa: o saldo do ativo e a falta (antes, o saldo com uma nota pequena e o botao ligado).
            if free < fee, !line.available.isZero {
                return .tokenWithoutFee(balance: line.available, chain: .stellar, needed: fee, available: free)
            }
            return Spendable(
                amount: line.available,
                feeNote: free >= fee ? kitText("A taxa da rede sai em XLM.") : kitText("Falta XLM livre para pagar a taxa da rede.")
            )
        } catch {
            throw StellarEngineSupport.translate(error)
        }
    }

    // MARK: Plano

    func plan(_ request: SendRequest) async throws -> SigningPlan {
        try requireChain(request.chain)
        let source = try StellarEngineSupport.source(request.account)
        let asset = try StellarEngineSupport.stellar(request.asset, allowCustom: true)
        let isCustom = !asset.isNative && !StellarEngineSupport.allowedAssets.contains(asset)
        let memo = try StellarEngineSupport.memo(request.tag)
        do {
            async let owner = reader.ownerAccount(source.account)
            async let networkState = reader.networkState()
            async let destinationState = reader.destination(request.destination)
            let network = try await networkState
            let destination = try await destinationState
            guard let account = try await owner else { throw SendEngineError.message(StellarEngineSupport.accountMissing) }
            let at = now()
            // Escalibur Cold: o maxTime de 10 minutos sai deste relogio, conferido antes contra o fechamento do ultimo ledger.
            if request.signingWindow == .coldDevice {
                try StellarPlanner.checkClock(networkTime: try await reader.ledgerCloseTime(), now: at)
            }
            let context = StellarPlanContext(
                walletID: request.walletID, source: source, account: account, network: network,
                allowedAssets: StellarEngineSupport.allowedAssets + (isCustom ? [asset] : []), now: at,
                window: request.signingWindow
            )
            let amount = request.sendAll ? try Self.sendAllAmount(asset, account: account, network: network) : request.amount
            if asset.isNative {
                return try StellarPlanner.planSendNative(
                    amount: amount, to: request.destination, memo: memo, destination: destination, context: context
                )
            }
            let plan = try StellarPlanner.planSendAsset(
                asset, amount: amount, to: request.destination, memo: memo, destination: destination, context: context
            )
            // Moeda custom: o emissor nao foi conferido pela Escalibur, e a revisao diz.
            return isCustom ? plan.addingWarnings([.unverifiedToken(symbol: asset.code)]) : plan
        } catch {
            throw StellarEngineSupport.translate(error)
        }
    }

    /// "Enviar tudo" com o estado lido agora, nao com o maximo que a tela mostrou antes.
    static func sendAllAmount(_ asset: StellarAsset, account: StellarAccountState, network: StellarNetworkState) throws -> BigUInt {
        if asset.isNative {
            guard let fee = StellarEngineSupport.feePerOperation(network) else { throw StellarPlanError.feeAboveCeiling }
            return account.spendable(baseReserve: network.baseReserve).subtractingReportingUnderflow(fee) ?? BigUInt()
        }
        return account.trustline(for: asset)?.available ?? BigUInt()
    }

    // MARK: Transmissao

    func broadcast(_ signed: [SignedTransaction], chain: Chain) async throws -> String {
        try requireChain(chain)
        guard signed.count == 1, let transaction = signed.first else {
            throw SendEngineError.message(NetworkFailureText.inconsistent)
        }
        return try await StellarEngineSupport.broadcast(transaction, reader: reader)
    }

    /// Antes de anotar e transmitir: o fechamento do ultimo ledger contra o maxTime gravado na transacao do plano (a mesma
    /// que foi assinada: o id tem de ser o hash dela). A rede so aceita a transacao num ledger que fecha ate o maxTime, e o
    /// proximo ledger fecha depois do ultimo: fechamento igual ou alem do maxTime, nenhum ledger futuro a aceita.
    func expiry(of signed: [SignedTransaction], plan: SigningPlan, chain: Chain) async -> SignedExpiry {
        guard chain == .stellar, signed.count == 1, plan.transactions.count == 1, let transaction = signed.first,
              let planned = plan.transactions.first as? StellarTransaction,
              transaction.id.lowercased() == Hex.encode(planned.hash).lowercased(),
              let maxTime = planned.tx.timeBounds?.maxTime, maxTime != 0,
              let closed = try? await reader.ledgerCloseTime()
        else { return .unknown }
        return UInt64(max(0, closed.timeIntervalSince1970)) >= maxTime ? .expired : .valid
    }

    /// Final quando os dois provedores dizem o mesmo; na Stellar o ledger fechado ja e
    /// final. Sem resposta, pendente.
    func status(_ id: String, chain: Chain) async -> TransferStatus {
        guard chain == .stellar, let answer = try? await reader.status(hash: id) else { return .pending }
        return ChainTransferStatus.transfer(answer, finalLedger: true)
    }

    /// Para o registro dos envios sem resposta. c-214: com o `maxTime` gravado com o registro antes de os bytes sairem
    /// (`UnsureBound`), as duas Horizons sem a transacao e o ultimo ledger que cada uma ja ingeriu, lido antes dela, fechado
    /// depois do `maxTime` mais a folga (`absentMargin`): nenhum ledger que podia levar a transacao a tem, e nenhum seguinte a
    /// aceita. "Falhou, nada foi debitado", e a conta solta uns 3,5 minutos depois do plano (180 s de validade e a folga), e
    /// nao 30 minutos depois. A hora e a da rede, nunca a do aparelho. Sem essa prova, o de antes.
    ///
    /// c-215: a leitura com o ledger que falha (a pagina de ledgers fora do ar numa Horizon, a hora ilegivel) cai na pergunta
    /// de antes, so pela transacao: "nao conhece" comeca os 30 minutos, em vez de "sem resposta", que segurava a conta
    /// enquanto a pagina de ledgers nao voltasse.
    func lookup(_ send: UnsureSend, chain: Chain) async -> SendLookup {
        guard chain == .stellar else { return .noAnswer }
        if let bound = send.bound, bound.kind == .stellarCloseTime, let reading = try? await reader.statusAfterClose(hash: send.hash) {
            if case .notFound = reading.status, Self.closedPast(reading.closedAt, maxTime: bound.last) {
                return .failed(reason: Self.expiredText)
            }
            return ChainTransferStatus.lookup(reading.status)
        }
        guard let answer = try? await reader.status(hash: send.hash) else { return .noAnswer }
        return ChainTransferStatus.lookup(answer)
    }

    /// O fechamento do ultimo ledger passou do `maxTime` com a folga: nenhum ledger ainda por fechar aceita a transacao, e todo
    /// ledger que podia levar ela ja foi ingerido pela Horizon que respondeu.
    static func closedPast(_ closedAt: Date, maxTime: UInt64) -> Bool {
        let (limit, overflow) = maxTime.addingReportingOverflow(absentMargin)
        return !overflow && UInt64(max(0, closedAt.timeIntervalSince1970)) > limit
    }

    /// A folga alem do `maxTime` (uns cinco ledgers): uma instancia da mesma Horizon atras de outra na ingestao, entre a leitura
    /// do ultimo ledger e a da transacao.
    static let absentMargin: UInt64 = 30

    static var expiredText: String { kitText("O prazo venceu antes de a transação entrar num ledger. Nada foi debitado.") }

    /// c-214: o `maxTime` da transacao assinada (a ultima, a do id do registro), lido da transacao do plano com o mesmo hash.
    func unsureBound(for plan: SigningPlan, signed: [SignedTransaction], window: SigningWindow) async -> UnsureBound? {
        guard plan.chain == .stellar, let last = signed.last,
              let planned = plan.transactions.compactMap({ $0 as? StellarTransaction })
                  .first(where: { Hex.encode($0.hash).lowercased() == last.id.lowercased() }),
              let maxTime = planned.tx.timeBounds?.maxTime, maxTime != 0, maxTime < UInt64(Int64.max)
        else { return nil }
        return UnsureBound(kind: .stellarCloseTime, last: maxTime, knownSince: Date(),
                           expectedBy: Date(timeIntervalSince1970: TimeInterval(maxTime) + TimeInterval(Self.absentMargin) + 10))
    }

    private func requireChain(_ chain: Chain) throws {
        guard chain == .stellar else { throw SendEngineError.message(NetworkFailureText.wrongAccount) }
    }
}
