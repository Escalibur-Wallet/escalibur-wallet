import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Transmitir e acompanhar uma transacao da Solana, igual para envio e troca.
///
/// A transmissao manda os mesmos bytes assinados a dois provedores
/// (`SolanaBroadcaster`, com a simulacao previa do no ligada) e devolve o id
/// calculado dos bytes. O acompanhamento segue o prazo do blockhash: enquanto a rede
/// nao ve a transacao e o prazo nao passou, ela esta pendente e os mesmos bytes sao
/// reenviados (o `sendTransaction` vai com `maxRetries: 0`, e o no nao reenvia por
/// conta propria); passou do `lastValidBlockHeight` com folga na altura finalizada de
/// dois provedores, sem aparecer no historico de nenhum dos dois, ela nunca mais entra.
enum SolanaTransfers {
    static func transmit(
        _ signed: SignedTransaction, envelope: SolanaSignedEnvelope, network: any SolanaEngineNetwork, book: SolanaTransferBook,
        lastValidBlockHeight: UInt64?
    ) async throws -> String {
        let receipt = try await network.send(signed)
        // O transmissor so aceita a assinatura que ele mesmo tirou dos bytes; conferir
        // de novo aqui mantem o id da tela independente de qualquer resposta.
        guard receipt.signature == envelope.id else { throw SolanaEngineProblem.signedMismatch }
        await book.sent(envelope, signed: signed, lastValidBlockHeight: lastValidBlockHeight)
        return envelope.id
    }

    /// Onde a transacao esta agora. Falha de leitura nunca vira "falhou" nem
    /// "venceu": fica pendente, e a proxima consulta tenta de novo.
    static func status(_ id: String, network: any SolanaEngineNetwork, book: SolanaTransferBook) async -> TransferStatus {
        let transfer = await book.transfer(id)
        let state: SolanaConfirmation
        do {
            state = try await confirmation(id, deadline: transfer?.lastValidBlockHeight, known: transfer != nil, network: network)
        } catch {
            return .pending
        }
        switch state {
        case .pending:
            // A rede ainda nao viu e o prazo nao passou: os mesmos bytes de novo.
            if let signed = await book.claimResend(id) { _ = try? await network.send(signed) }
            return .pending
        case .processed:
            return .pending
        case .confirmed:
            await book.finished(id)
            return .confirmed(detail: kitText("Confirmada na rede Solana."))
        case .finalized:
            await book.finished(id)
            return .confirmed(detail: kitText("Finalizada na rede Solana."))
        case .failed:
            await book.finished(id)
            return .failed(reason: kitText("A transação entrou num bloco e falhou. A taxa da rede foi cobrada e o valor não saiu."))
        case .expired:
            await book.finished(id)
            return .failed(reason: kitText("A transação venceu antes de entrar num bloco. Nada foi debitado. Pode enviar de novo."))
        }
    }

    /// O que a rede diz, para o registro dos envios sem resposta (`SendEngine.lookup`), sem transmitir nada de novo e sem
    /// mexer no livro. "A rede nao conhece" nunca sai de um provedor so (a regra da auditoria 2, M4: um no que mente ou
    /// esta atrasado faria o dono pagar duas vezes, numa rede sem numero de sequencia):
    /// - com o envio no livro (o processo que transmitiu segue vivo), a conferencia do `status` decide, e "ainda nao viu"
    ///   conta como sem resposta: vencido o prazo, o caminho de duas fontes diz "venceu" com prova;
    /// - sem o livro (o app reabriu, e o prazo nao esta mais na memoria), so o historico de duas fontes: as duas sem a
    ///   transacao, a rede nao conhece; uma com ela, o que as duas fecham.
    static func lookup(_ id: String, network: any SolanaEngineNetwork, book: SolanaTransferBook) async -> SendLookup {
        if let transfer = await book.transfer(id) {
            guard let state = try? await confirmation(id, deadline: transfer.lastValidBlockHeight, known: true, network: network)
            else { return .noAnswer }
            return lookup(state)
        }
        guard let histories = try? await network.historyStatuses(id), histories.count >= 2 else { return .noAnswer }
        if histories.allSatisfy({ $0 == nil }) { return .notFound }
        return lookup(agreed(histories))
    }

    /// O prefixo do `UnsureSend.context` do envio da Escalibur Cold: o valor do nonce duravel que a transacao usa (base58).
    static let noncePrefix = "nonce:"

    /// O envio da fria com o nonce duravel da Escalibur: ele nao vence por altura de bloco, so quando o nonce da conta avanca.
    /// - O nonce ainda no valor que a transacao usa: ela nao entrou (entrar avancaria o nonce) e ainda pode entrar:
    ///   `stillValid`, sem prazo.
    /// - O nonce mudou: ou ela entrou, ou outro envio da conta a anulou. Decide o historico de duas fontes; as duas sem ela,
    ///   primeiro "nao conhece" e, dois minutos depois dessa primeira resposta (o historico ja indexou o bloco que a teria
    ///   levado), anulada.
    static func nonceLookup(_ send: UnsureSend, value: SolanaBlockhash, network: any SolanaEngineNetwork, now: Date = .now) async -> SendLookup {
        guard let owner = try? SolanaPublicKey(base58: send.address), let current = try? await network.escaliburNonce(owner: owner) else {
            return .noAnswer
        }
        if case .ready(let stored) = current, stored == value { return .stillValid(note: SolanaEngineMessages.nonceStillValid) }
        guard let histories = try? await network.historyStatuses(send.hash), histories.count >= 2 else { return .noAnswer }
        if histories.allSatisfy({ $0 == nil }) {
            guard let since = send.unseenSince, now.timeIntervalSince(since) >= nonceVoidedAfter else { return .notFound }
            return .failed(reason: SolanaEngineMessages.nonceVoided)
        }
        return lookup(agreed(histories))
    }

    /// Com o nonce ja avancado e as duas fontes sem a transacao, quanto tempo depois da primeira resposta dessas ela conta
    /// como anulada.
    static let nonceVoidedAfter: TimeInterval = 120

    private static func lookup(_ state: SolanaConfirmation) -> SendLookup {
        switch state {
        case .pending: return .noAnswer
        case .processed: return .seen
        case .confirmed, .finalized: return .confirmed
        case .failed: return .failed(reason: kitText("A transação entrou num bloco e falhou. A taxa da rede foi cobrada e o valor não saiu."))
        case .expired: return .failed(reason: kitText("A transação venceu antes de entrar num bloco. Nada foi debitado. Pode enviar de novo."))
        }
    }

    /// Blocos alem do `lastValidBlockHeight` antes de dizer que venceu: a altura
    /// finalizada anda atras da confirmada, e um no atrasado ainda poderia aceitar a
    /// transacao perto do limite. 150 blocos sao cerca de um minuto.
    static let expiryMargin: UInt64 = SolanaBroadcaster.expiryMargin

    /// O estado pela regra de `SolanaConfirmationTracker`. Sem prazo conhecido (a
    /// transacao nao foi transmitida nesta sessao), a busca vai direto ao historico e
    /// nunca conclui que venceu.
    ///
    /// "Venceu, pode enviar de novo" so com duas fontes (auditoria 2, M4): a altura
    /// finalizada nos dois provedores passou do prazo com folga, e o historico dos dois
    /// nao conhece a transacao. Com uma fonte so, um no que mente ou esta atrasado faria
    /// o dono pagar duas vezes.
    static func confirmation(_ id: String, deadline: UInt64?, known: Bool, network: any SolanaEngineNetwork) async throws -> SolanaConfirmation {
        if let status = try await network.signatureStatus(id, searchHistory: !known) {
            let seen = SolanaConfirmationTracker.evaluate(status: status, currentBlockHeight: 0, lastValidBlockHeight: .max)
            // "Falhou" so com dois provedores dizendo o mesmo (auditoria de 31/10/2026): um RPC so
            // dizendo que falhou faria o dono enviar de novo e pagar duas vezes.
            if case .failed = seen { return agreed(try await network.historyStatuses(id)) }
            return seen
        }
        guard let deadline else { return .pending }
        let height = try await network.blockHeight()
        guard height > deadline else { return .pending }
        let (limit, overflow) = deadline.addingReportingOverflow(expiryMargin)
        guard !overflow, let finalized = try await network.finalizedBlockHeights().min(), finalized > limit else { return .pending }
        // O prazo passou nas duas fontes. Antes de dizer que venceu, o historico das duas:
        // ela pode ter entrado e saido do cache de status recentes.
        let histories = try await network.historyStatuses(id)
        guard histories.count >= 2 else { return .pending }
        if histories.contains(where: { $0 != nil }) { return agreed(histories) }
        return .expired
    }

    /// O historico de dois provedores. "Falhou" so com os dois dizendo falhou; um falhou e o outro
    /// sem a transacao (ou com ela entrando), pendente: a tela continua perguntando. "Entrou" basta
    /// um: o pior caso e a tela dizer cedo que saiu, nunca o dono pagar duas vezes.
    static func agreed(_ statuses: [SolanaSignatureStatus?]) -> SolanaConfirmation {
        let seen = statuses.map { SolanaConfirmationTracker.evaluate(status: $0, currentBlockHeight: 0, lastValidBlockHeight: .max) }
        guard seen.count >= 2 else { return .pending }
        let failed = seen.filter { if case .failed = $0 { true } else { false } }
        if !failed.isEmpty { return failed.count == seen.count ? failed[0] : .pending }
        return seen.first { if case .confirmed = $0 { true } else { false } }
            ?? seen.first { if case .finalized = $0 { true } else { false } } ?? .pending
    }
}
