import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Envio na Solana: SOL e os tokens SPL da lista compilada.
///
/// O motor so junta as pecas. Quem le e o modulo de rede; quem valida e monta e o
/// `SolanaPlanner`, pelo `SolanaPlanningService`. Aqui ficam as conferencias que so
/// o motor pode fazer, porque so ele ve o pedido inteiro:
///   - a conta do dono gera o endereco guardado;
///   - so SOL e token da lista; token cujo mint, lido da rede, tem outras casas e
///     recusado;
///   - conta de token colada no lugar de carteira e recusada com o motivo, antes
///     do plano;
///   - o destino que volta no plano (`review.recipient`) e o digitado, a transacao e
///     uma so, do dono, no caminho dele;
///   - o id transmitido e recalculado dos bytes assinados.
struct SolanaSendEngine: SendEngine {
    static let shared = SolanaSendEngine(network: SolanaLiveNetwork(), book: .shared)

    let network: any SolanaEngineNetwork
    let book: SolanaTransferBook

    // MARK: Destino

    func destination(_ address: String, chain: Chain) async throws -> DestinationInfo {
        do {
            try SolanaEngineGuard.chain(chain)
            let key = try SolanaEngineGuard.destination(address)
            switch try await network.destinationAccount(key) {
            case .nonexistent:
                // Endereco nunca usado: um envio de SOL so cria a conta com pelo menos o
                // minimo de rent. Este metodo nao recebe o ativo; num envio de token esse
                // minimo nao se aplica (a conta de token do destino e paga pelo dono, e o
                // plano mostra quanto).
                let minimum = try await network.emptyAccountRentMinimum()
                return DestinationInfo(exists: false, isContract: !key.isOnCurve, activationMinimum: minimum, note: Self.note(for: key, exists: false))
            case .system:
                return DestinationInfo(exists: true, isContract: !key.isOnCurve, note: Self.note(for: key, exists: true))
            case .tokenAccount:
                throw SolanaEngineProblem.destinationIsTokenAccount
            case .programOwned(let owner):
                // Dono Token ou Token-2022 sem ser conta de token: o proprio mint.
                throw SolanaTokenProgram(programID: owner) == nil ? SolanaEngineProblem.destinationIsProgram : SolanaEngineProblem.destinationIsMint
            }
        } catch {
            throw SolanaEngineMessages.map(error, .destination)
        }
    }

    static func note(for key: SolanaPublicKey, exists: Bool) -> String? {
        if !key.isOnCurve {
            return kitText("Este endereço é de uma conta de programa, como um cofre multiassinatura. Envio de SOL passa com aviso; envio de token não.")
        }
        return exists ? nil : kitText("Este endereço ainda não existe na Solana. Um envio de SOL precisa cobrir a reserva mínima da rede.")
    }

    // MARK: Quanto pode sair

    func spendable(_ request: SendRequest) async throws -> Spendable {
        var flow = SolanaEngineMessages.Flow.sendSOL
        do {
            try SolanaEngineGuard.chain(request.chain)
            let owner = try SolanaEngineGuard.owner(request.account)
            // O destino so ajusta a estimativa (prioridade das contas gravaveis, conta
            // de token a criar). Destino ainda invalido nao impede a conta.
            let destination = try? SolanaEngineGuard.destination(request.destination)
            switch try SolanaEngineAsset(request.asset, allowCustom: true) {
            case .sol:
                return try await spendableSOL(owner: owner, destination: destination, durableNonce: request.signingWindow == .coldDevice)
            case .token(let mint, let listed):
                flow = .sendToken
                return try await spendableToken(owner: owner, mint: mint, listed: listed, destination: destination)
            }
        } catch {
            throw SolanaEngineMessages.map(error, flow)
        }
    }

    /// SOL: o saldo menos a taxa de um envio e a reserva de rent. A reserva fica
    /// porque a conta so pode terminar zerada ou acima dela, e a taxa real sai do
    /// consumo simulado, quase sempre menor que o limite padrao usado aqui: a sobra
    /// entre as duas cai na reserva, nunca abaixo dela.
    ///
    /// `durableNonce`: o envio pela Escalibur Cold, que leva o avanco do nonce na frente e por isso o limite de computacao um
    /// pouco maior (o valor do nonce nao muda a taxa; o blockhash recente fica no lugar dele so para a conta).
    func spendableSOL(owner: SolanaOwner, destination: SolanaPublicKey?, durableNonce: Bool = false) async throws -> Spendable {
        var state = try await network.networkState(owner: owner.publicKey, writableAccounts: destination.map { [$0] } ?? [])
        if durableNonce { state = state.withDurableNonce(state.recentBlockhash) }
        let fee = try SolanaPlanner.sendSOLFee(network: state)
        let reserve = state.rentExemptMinimum
        let amount = state.balance.subtractingReportingUnderflow(fee + reserve) ?? BigUInt()
        // Com SOL fora da reserva e sem caber a taxa: o saldo livre e a falta, em vez de zero (pedido do dono, 07/12/2026).
        return .native(
            maximum: amount, free: state.balance.subtractingReportingUnderflow(reserve) ?? BigUInt(), fee: fee, chain: .solana,
            reserveNote: kitText("\(SolanaAmountText.sol(reserve)) ficam na conta: é a reserva mínima que a rede exige para ela continuar existindo."),
            feeNote: kitText("Taxa da rede de até \(SolanaAmountText.sol(fee)) já descontada.")
        )
    }

    /// Token: o saldo inteiro do token, desde que o SOL cubra a taxa e, se o destino
    /// ainda nao tiver conta deste token, o rent dela. Sem SOL para isso, o saldo do
    /// token com `feeShortfall`. E estimativa: quem decide e o planejador, com o estado da hora.
    func spendableToken(owner: SolanaOwner, mint: SolanaPublicKey, listed: Asset, destination: SolanaPublicKey?) async throws -> Spendable {
        let token = try await network.tokenState(owner: owner.publicKey, mint: mint)
        // Moeda custom nunca e "verificada"; as casas da rede tem de ser as salvas.
        guard token.isVerified || listed.isCustom, Int(token.decimals) == listed.decimals else { throw SolanaEngineProblem.tokenNotVerified }
        // Sem destino legivel, o pior caso: criar a conta de token dele.
        var createsAccount = true
        var writable = [token.source.address]
        if let destination {
            switch try await network.destinationAccount(destination) {
            case .nonexistent, .system:
                if destination.isOnCurve,
                   case .existing(let account) = try await network.destinationTokenAccount(owner: destination, mint: mint, program: token.program) {
                    createsAccount = false
                    writable.append(account.address)
                }
            case .tokenAccount(let account):
                createsAccount = false
                writable.append(account.address)
            case .programOwned:
                break
            }
        }
        let state = try await network.networkState(owner: owner.publicKey, writableAccounts: writable)
        let fee = SolanaFeeCeiling.fee(state, units: SolanaPlanner.tokenTransferComputeUnits(token.program, createsAccount: createsAccount))
        let rent = createsAccount ? token.tokenAccountRentMinimum : BigUInt()
        let needed = fee + rent
        let covered: Bool
        if let remainder = state.balance.subtractingReportingUnderflow(needed) {
            // A mesma regra do planejador: a conta termina zerada ou acima da reserva.
            covered = remainder.isZero || remainder >= state.rentExemptMinimum
        } else {
            covered = false
        }
        let symbol = listed.symbol
        guard covered else {
            // O saldo do token que a conta tem, e a falta de SOL: antes saia zero, como se o token nao existisse (pedido do
            // dono, 07/12/2026). O que falta: a taxa (e o deposito da conta do destino), e, se sobraria um resto abaixo da
            // reserva, a reserva tambem.
            guard !token.source.amount.isZero else { return Spendable(amount: BigUInt()) }
            let target = state.balance >= needed ? needed + state.rentExemptMinimum : needed
            return .tokenWithoutFee(
                balance: token.source.amount, chain: .solana, needed: target, available: state.balance,
                tokenAccountFor: createsAccount ? symbol : nil
            )
        }
        let note = createsAccount
            ? kitText("A taxa da rede e a criação da conta de \(symbol) do destino, até \(SolanaAmountText.sol(needed)), saem do seu saldo de SOL.")
            : kitText("A taxa da rede, até \(SolanaAmountText.sol(fee)), sai do seu saldo de SOL.")
        return Spendable(amount: token.source.amount, reserveNote: nil, feeNote: note)
    }

    // MARK: Plano

    func plan(_ request: SendRequest) async throws -> SigningPlan {
        var flow = SolanaEngineMessages.Flow.sendSOL
        do {
            try SolanaEngineGuard.chain(request.chain)
            let asset = try SolanaEngineAsset(request.asset, allowCustom: true)
            guard (request.tag ?? "").isEmpty else { throw SolanaEngineProblem.tagNotSupported }
            let owner = try SolanaEngineGuard.owner(request.account)
            let destination = try SolanaEngineGuard.destination(request.destination)
            if case .token(let mint, _) = asset, destination == mint { throw SolanaEngineProblem.destinationIsMint }
            // Pela Escalibur Cold: o envio comeca avancando a conta de nonce da Escalibur desta carteira e usa o valor dela no
            // lugar do blockhash recente (a revisao no aparelho e o QR de volta passam dos 60 a 90 s do blockhash). Sem a
            // conta ainda, nada e montado: o app pede o "Preparar a Solana" antes.
            var nonce: SolanaBlockhash?
            if request.signingWindow == .coldDevice {
                guard case .ready(let value) = try await network.escaliburNonce(owner: owner.publicKey) else {
                    throw SolanaEngineProblem.nonceNotPrepared
                }
                nonce = value
            }
            let plan: SigningPlan
            switch asset {
            case .sol:
                let lamports = request.sendAll
                    ? try await sendAllLamports(shown: request.amount, owner: owner, destination: destination, durableNonce: nonce != nil)
                    : request.amount
                plan = try await network.planSendSOL(walletID: request.walletID, owner: owner, to: request.destination, lamports: lamports,
                                                     durableNonce: nonce)
            case .token(let mint, let saved):
                flow = .sendToken
                // Conta de token colada no lugar de carteira: o planejador aceitaria, mas
                // o destino do plano seria o dono dela, nao o endereco digitado, e o app
                // recusaria sem dizer por que. Recusa aqui, com o motivo.
                if case .tokenAccount = try await network.destinationAccount(destination) { throw SolanaEngineProblem.destinationIsTokenAccount }
                if asset.isCustom {
                    // Moeda custom: o mint lido em dois provedores tem as casas salvas.
                    // O planejador le de novo e grava essas casas no transferChecked.
                    let onChain = try await network.swapAsset(mint: mint)
                    guard Int(onChain.decimals) == saved.decimals else { throw SolanaEngineProblem.tokenNotVerified }
                }
                plan = try await network.planSendToken(walletID: request.walletID, owner: owner, to: request.destination, mint: mint,
                                                       amount: request.amount, durableNonce: nonce)
                // Mint da lista com casas diferentes na rede: o planejador so avisa. Na
                // moeda custom o aviso de nao verificado e esperado e fica na revisao.
                if !asset.isCustom, plan.review.warnings.contains(where: { if case .unverifiedToken = $0 { true } else { false } }) {
                    throw SolanaEngineProblem.tokenNotVerified
                }
            }
            try Self.check(plan, request: request, owner: owner)
            await book.planned(plan)
            return plan
        } catch {
            throw SolanaEngineMessages.map(error, flow)
        }
    }

    /// "Enviar tudo" de SOL: o maximo recalculado com o estado de agora, nunca acima
    /// do que a tela mostrou. A prioridade pode ter subido desde `spendable`; com o
    /// valor antigo, o plano deixaria na conta menos que a reserva e seria recusado.
    func sendAllLamports(shown: BigUInt, owner: SolanaOwner, destination: SolanaPublicKey, durableNonce: Bool = false) async throws -> BigUInt {
        let now = try await spendableSOL(owner: owner, destination: destination, durableNonce: durableNonce).amount
        guard !now.isZero else { throw SolanaEngineProblem.nothingToSpend }
        return min(shown, now)
    }

    /// O plano que voltou e o do pedido: rede, carteira, envio, destino digitado sem
    /// tag, e uma transacao so, do dono, no caminho de derivacao dele. O app confere o
    /// destino de novo antes de assinar; esta e a mesma regra, do lado do motor.
    static func check(_ plan: SigningPlan, request: SendRequest, owner: SolanaOwner) throws {
        guard plan.chain == .solana, plan.walletID == request.walletID, plan.review.kind == .send,
              Address.sameRecipient(plan.review.recipient, request.destination, chain: .solana), plan.review.recipientTag == nil,
              plan.transactions.count == 1, let transaction = plan.transactions.first as? SolanaTransaction,
              transaction.signer == owner.publicKey, transaction.signerPath == owner.path
        else { throw SolanaEngineProblem.planMismatch }
    }

    // MARK: Transmissao

    func broadcast(_ signed: [SignedTransaction], chain: Chain) async throws -> String {
        do {
            try SolanaEngineGuard.chain(chain)
            guard signed.count == 1 else { throw SolanaEngineProblem.signedMismatch }
            let envelope = try SolanaSignedEnvelope(signed[0])
            return try await SolanaTransfers.transmit(signed[0], envelope: envelope, network: network, book: book, lastValidBlockHeight: nil)
        } catch {
            throw SolanaEngineMessages.map(error, .broadcast)
        }
    }

    func status(_ id: String, chain: Chain) async -> TransferStatus {
        guard chain == .solana else { return .failed(reason: SolanaEngineMessages.text(SolanaEngineProblem.wrongChain)) }
        return await SolanaTransfers.status(id, network: network, book: book)
    }

    /// Para o registro dos envios sem resposta. O envio da fria com o nonce duravel pergunta pelo nonce da conta
    /// (`SolanaTransfers.nonceLookup`); o resto, pelo prazo do blockhash e pelo historico.
    func lookup(_ send: UnsureSend, chain: Chain) async -> SendLookup {
        guard chain == .solana else { return .noAnswer }
        if let context = send.context, context.hasPrefix(SolanaTransfers.noncePrefix),
           let value = try? SolanaBlockhash(base58: String(context.dropFirst(SolanaTransfers.noncePrefix.count))) {
            return await SolanaTransfers.nonceLookup(send, value: value, network: network)
        }
        return await SolanaTransfers.lookup(send.hash, network: network, book: book, recorded: SolanaTransfers.deadline(send.bound))
    }

    /// c-214: o prazo dos bytes assinados (envio e troca, os dois motores dividem o livro e o leitor), lido antes de eles
    /// sairem: a ultima altura do blockhash do plano, o blockhash relido dos bytes e o slot em que o leitor o leu. O envio da
    /// fria com o nonce duravel nao tem prazo por altura (`unsureContext`), e nada e gravado aqui.
    func unsureBound(for plan: SigningPlan, signed: [SignedTransaction], window: SigningWindow) async -> UnsureBound? {
        guard plan.chain == .solana, plan.transactions.count == 1, let transaction = plan.transactions.first as? SolanaTransaction,
              transaction.lastValidBlockHeight != .max, signed.count == 1, let envelope = try? SolanaSignedEnvelope(signed[0]),
              envelope.message.recentBlockhash == transaction.message.recentBlockhash
        else { return nil }
        let blockhash = envelope.message.recentBlockhash
        let readSlot = await network.blockhashReadSlot(blockhash)
        let since = await book.firstKnown(blockhash) ?? Date()
        return UnsureBound(kind: .solanaBlockHeight, last: transaction.lastValidBlockHeight, blockhash: blockhash.base58, readSlot: readSlot,
                           knownSince: since, expectedBy: since.addingTimeInterval(SolanaTransfers.expectedRelease))
    }

    /// Na Escalibur Cold: o valor do nonce duravel que a transacao usa, para o registro saber, depois de o app reabrir, se
    /// ela ainda pode entrar (`SolanaTransfers.nonceLookup`). O envio deste aparelho, com blockhash recente, nao grava nada.
    func unsureContext(for plan: SigningPlan, window: SigningWindow) -> String? {
        guard window == .coldDevice, plan.transactions.count == 1, let transaction = plan.transactions.first as? SolanaTransaction,
              transaction.lastValidBlockHeight == .max
        else { return nil }
        return SolanaTransfers.noncePrefix + transaction.message.recentBlockhash.base58
    }
}
