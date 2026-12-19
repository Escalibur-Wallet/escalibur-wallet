import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// O prazo de uma transacao para a prova do "venceu": o do livro desta sessao (`SolanaTransferBook.Transfer`) ou o gravado
/// no registro sem resposta (`UnsureBound`, c-214).
struct SolanaDeadline: Sendable, Equatable {
    let blockhash: SolanaBlockhash
    let lastValidBlockHeight: UInt64
    /// O slot em que o blockhash foi lido para o plano; sem ele, nenhum `false` do `isBlockhashValid` conta.
    let readSlot: UInt64?
    /// Desde quando o aparelho conhece o blockhash: o piso de tempo do "venceu" conta daqui.
    let knownSince: Date
}

/// Transmitir e acompanhar uma transacao da Solana, igual para envio e troca.
///
/// A transmissao manda os mesmos bytes assinados a dois provedores
/// (`SolanaBroadcaster`, com a simulacao previa do no ligada) e devolve o id
/// calculado dos bytes. O acompanhamento segue o prazo do blockhash: enquanto a rede
/// nao ve a transacao e o prazo nao passou, ela esta pendente e os mesmos bytes sao
/// reenviados (o `sendTransaction` vai com `maxRetries: 0`, e o no nao reenvia por
/// conta propria). "Venceu" so com tudo isto junto (`confirmation`): passou um minuto
/// no relogio do aparelho, o prazo passou com folga na altura finalizada de dois
/// provedores, o blockhash dos bytes ja nao vale no estado finalizado de nenhum dos tres
/// donos (um estado que ja passou do slot em que ele foi lido), e o historico de nenhum
/// dono conhece a transacao. "Confirmada" so com dois donos dizendo.
enum SolanaTransfers {
    static func transmit(
        _ signed: SignedTransaction, envelope: SolanaSignedEnvelope, network: any SolanaEngineNetwork, book: SolanaTransferBook,
        lastValidBlockHeight: UInt64?
    ) async throws -> String {
        let receipt = try await network.send(signed)
        // O transmissor so aceita a assinatura que ele mesmo tirou dos bytes; conferir
        // de novo aqui mantem o id da tela independente de qualquer resposta.
        guard receipt.signature == envelope.id else { throw SolanaEngineProblem.signedMismatch }
        let readSlot = await network.blockhashReadSlot(envelope.message.recentBlockhash)
        await book.sent(envelope, signed: signed, lastValidBlockHeight: lastValidBlockHeight, readSlot: readSlot)
        return envelope.id
    }

    /// Onde a transacao esta agora. Falha de leitura nunca vira "falhou" nem
    /// "venceu": fica pendente, e a proxima consulta tenta de novo.
    static func status(_ id: String, network: any SolanaEngineNetwork, book: SolanaTransferBook) async -> TransferStatus {
        let transfer = await book.transfer(id)
        let state: SolanaConfirmation
        do {
            state = try await confirmation(id, transfer: transfer, network: network, floor: book.expiryFloor)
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
    /// - sem o livro (o app reabriu, e o prazo nao esta mais na memoria), so o historico de todos os donos: todos sem a
    ///   transacao, a rede nao conhece; algum com ela, o que eles fecham (`agreed`).
    ///
    /// c-214: o registro gravado com o prazo da transacao (`UnsureBound`, a ultima altura do blockhash, o blockhash e o slot em
    /// que ele foi lido) leva a mesma prova do livro, tambem depois de o app reabrir e tambem para os bytes que nunca tiveram
    /// resposta (o livro so guarda a transmissao aceita): vencido com prova, "falhou, nada foi debitado", e a conta solta em
    /// cerca de dois minutos e meio. Sem a prova inteira (o prazo ainda aberto, um dono sem responder), o caminho de antes, pelo
    /// historico de todos os donos.
    static func lookup(
        _ id: String, network: any SolanaEngineNetwork, book: SolanaTransferBook, recorded: SolanaDeadline? = nil, now: Date = .now
    ) async -> SendLookup {
        if let transfer = await book.transfer(id) {
            guard let state = try? await confirmation(id, transfer: transfer, network: network, now: now, floor: book.expiryFloor)
            else { return .noAnswer }
            return lookup(state)
        }
        if let recorded,
           let state = try? await confirmation(id, deadline: recorded, searchHistory: false, network: network, now: now, floor: book.expiryFloor),
           state != .pending {
            return lookup(state)
        }
        guard let histories = try? await network.historyStatuses(id), histories.count >= 2 else { return .noAnswer }
        if histories.allSatisfy({ $0 == nil }) { return .notFound }
        return lookup(agreed(histories))
    }

    /// O prazo gravado no registro, como a prova o le. nil: outro tipo de prazo, ou o blockhash ilegivel.
    static func deadline(_ bound: UnsureBound?) -> SolanaDeadline? {
        guard let bound, bound.kind == .solanaBlockHeight, let text = bound.blockhash, let blockhash = try? SolanaBlockhash(base58: text)
        else { return nil }
        return SolanaDeadline(blockhash: blockhash, lastValidBlockHeight: bound.last, readSlot: bound.readSlot, knownSince: bound.knownSince)
    }

    /// Da hora do plano ate a conta soltar, pelo relogio do aparelho, so para o texto da tela: o blockhash vale 150 blocos (de
    /// 32 a 60 s), a prova espera mais 150 na altura finalizada e o estado finalizado anda uns 32 blocos atras: de 2 a 2,5
    /// minutos (c-215: eram 120 s, e o "cerca de N minutos" da tela nunca pode dizer menos que a espera de verdade).
    static let expectedRelease: TimeInterval = 150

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

    /// Onde a transacao esta. Sem prazo conhecido (a transacao nao foi transmitida nesta
    /// sessao), a busca vai direto ao historico e nunca conclui que venceu.
    ///
    /// "Confirmada" so com dois donos dizendo (pentest final, A3): os dois sorteados de acordo fecham; um vendo e o outro
    /// nao, o historico de todos decide, e ela so conta como vista ate dois confirmarem. "Falhou" so com todos (auditoria
    /// de 31/10/2026): um RPC so dizendo que falhou faria o dono enviar de novo e pagar duas vezes.
    ///
    /// "Venceu, pode enviar de novo" so com prova de que a primeira nao entra mais (auditoria 2, M4, pentest final, A1, e
    /// revisao de 08/12/2026, M1), nesta ordem:
    /// 0. passaram `expiryFloor` segundos, no relogio do aparelho, desde que ele conhece o blockhash: antes disso nenhum
    ///    blockhash venceu de verdade, e quem diz que sim mente a altura;
    /// 1. a altura finalizada de dois provedores passou do prazo do plano com folga (o prazo ja foi conferido contra um
    ///    segundo dono ao montar, `SolanaNetworkReader.networkState`);
    /// 2. o blockhash dos bytes assinados nao vale mais no estado finalizado dos tres donos (ou de todos os da lista, se
    ///    forem menos), cada `false` vindo de um estado que ja passou do slot em que o blockhash foi lido
    ///    (`SolanaNetworkReader.blockhashValidity`): a prova que nao depende do numero guardado. O `false` de antes disso
    ///    e so o estado finalizado que ainda nao chegou no blockhash, e vira `true` em seguida. Com dois bastando e esse
    ///    `false` contando, o par fixo que entregasse o prazo encurtado e segurasse os bytes fechava "venceu" com a
    ///    transacao ainda valida;
    /// 3. o historico de todos os donos nao conhece a transacao.
    /// Faltando qualquer resposta, pendente.
    static func confirmation(
        _ id: String, transfer: SolanaTransferBook.Transfer?, network: any SolanaEngineNetwork, now: Date = .now,
        floor: TimeInterval = expiryFloor
    ) async throws -> SolanaConfirmation {
        try await confirmation(id, deadline: transfer?.deadline, searchHistory: transfer == nil, network: network, now: now, floor: floor)
    }

    /// A mesma prova, com o prazo do livro ou o gravado no registro sem resposta (`deadline(_:)`). O piso de tempo conta nos
    /// dois sentidos do relogio do aparelho: ele so atrasa o "venceu", e o relogio que andou para tras nao segura a conta por
    /// horas (o resto da prova e todo da rede). Com o valor absoluto, um salto do relogio, para qualquer lado, segura no
    /// maximo dois pisos (2 minutos) a mais. O relogio monotonico (o tempo ligado) nao serve: o `knownSince` vai gravado
    /// com o registro e precisa valer depois de o aparelho reiniciar.
    static func confirmation(
        _ id: String, deadline: SolanaDeadline?, searchHistory: Bool, network: any SolanaEngineNetwork, now: Date = .now,
        floor: TimeInterval = expiryFloor
    ) async throws -> SolanaConfirmation {
        let recent = try await network.signatureStatuses(id, searchHistory: searchHistory)
        if recent.contains(where: { $0 != nil }) {
            // Os dois sorteados conhecem e nenhum fala em falha: o que os dois fecham. Senao (um so conhece, ou ha falha), o
            // historico de todos os donos.
            if recent.count >= 2, recent.allSatisfy({ $0 != nil }) {
                switch agreed(recent) {
                case .processed(let slot): return .processed(slot: slot)
                case .confirmed(let slot): return .confirmed(slot: slot)
                case .finalized(let slot): return .finalized(slot: slot)
                case .pending, .failed, .expired: break
                }
            }
            return agreed(try await network.historyStatuses(id))
        }
        guard let deadline else { return .pending }
        guard abs(now.timeIntervalSince(deadline.knownSince)) >= floor else { return .pending }
        let height = try await network.blockHeight()
        guard height > deadline.lastValidBlockHeight else { return .pending }
        let (limit, overflow) = deadline.lastValidBlockHeight.addingReportingOverflow(expiryMargin)
        guard !overflow, let finalized = try await network.finalizedBlockHeights().min(), finalized > limit else { return .pending }
        let validity = try await network.blockhashValidity(deadline.blockhash, readSlot: deadline.readSlot)
        guard validity.count >= 2, validity.allSatisfy({ !$0 }) else { return .pending }
        // O prazo passou e o blockhash nao vale mais. Antes de dizer que venceu, o historico de todos:
        // ela pode ter entrado e saido do cache de status recentes.
        let histories = try await network.historyStatuses(id)
        guard histories.count >= 2 else { return .pending }
        if histories.contains(where: { $0 != nil }) { return agreed(histories) }
        return .expired
    }

    /// O "venceu" nunca sai antes disto, contado de quando o aparelho passou a conhecer o blockhash (o plano), no relogio
    /// dele. Um blockhash vale 150 blocos e o veredito ainda espera a folga de mais 150 na altura finalizada: medido ao
    /// vivo em 08/12/2026, a rede anda a uns 4,65 blocos por segundo (150 blocos, 32 s) e o estado finalizado vem junto do
    /// confirmado, entao o "venceu" de verdade nunca fecha antes de uns 65 s. O piso nao atrasa nenhum "venceu" honesto, e
    /// tira do par que mente a altura a janela em que o terceiro dono, honesto, ainda responderia `false` so porque o
    /// estado finalizado dele nao chegou no blockhash (com um minuto de folga, so um no parado ha mais de um minuto). E a
    /// defesa que nao depende de numero nenhum vindo da rede: o slot da leitura tambem vem do par.
    static let expiryFloor: TimeInterval = 60

    /// O que varios donos dizem da mesma assinatura, um status por dono.
    /// - "Falhou" so com todos dizendo falhou; um falhou e outro sem a transacao (ou com ela entrando), pendente: a tela
    ///   continua perguntando.
    /// - "Confirmada" (ou "finalizada") so com dois donos dizendo (pentest final, A3). Antes bastava um, e um provedor so
    ///   encerrava o acompanhamento.
    /// - Vista por algum, sem dois confirmando: `processed`, que a tela mostra como pendente e o registro dos envios sem
    ///   resposta como "a rede conhece".
    static func agreed(_ statuses: [SolanaSignatureStatus?]) -> SolanaConfirmation {
        let seen = statuses.map { SolanaConfirmationTracker.evaluate(status: $0, currentBlockHeight: 0, lastValidBlockHeight: .max) }
        guard seen.count >= 2 else { return .pending }
        let failed = seen.filter { if case .failed = $0 { true } else { false } }
        if !failed.isEmpty { return failed.count == seen.count ? failed[0] : .pending }
        let finalized = seen.filter { if case .finalized = $0 { true } else { false } }
        if finalized.count >= 2 { return finalized[0] }
        let settled = statuses.compactMap { $0 }.filter { $0.confirmationStatus == "confirmed" || $0.confirmationStatus == "finalized" }
        if settled.count >= 2 { return .confirmed(slot: settled[0].slot) }
        if let known = statuses.compactMap({ $0 }).first { return .processed(slot: known.slot) }
        return .pending
    }
}
