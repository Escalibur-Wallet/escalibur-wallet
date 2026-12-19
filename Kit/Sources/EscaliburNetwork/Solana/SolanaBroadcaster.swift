import EscaliburChains
import EscaliburCore
import Foundation

// Transmissao e acompanhamento.
//
// Os mesmos bytes assinados vao para dois provedores ao mesmo tempo (os dois sem limite baixo; o de cota baixa e a reserva,
// chamada so quando nenhum aceitou e algum dos dois nem recebeu), e sao
// reenviados (os mesmos bytes, nunca reassinados: o Ed25519 do CryptoKit e
// aleatorizado e outra assinatura seria outro id) ate a rede confirmar ou ate o
// blockhash vencer, quando a transacao nunca mais pode entrar. Quem decide que venceu
// e `SolanaTransfers.confirmation`, com a prova de varios donos.
//
// O `/tx/v1/submit` da Jupiter (e o novo `tx.jup.ag`) existe e aceita a chamada sem
// chave, mas exige uma gorjeta de pelo menos 0,001 SOL para uma das 16 contas de
// gorjeta da Jupiter DENTRO da transacao (conferido em 26/09/2026: sem ela recusa
// com "Transaction must include a Jupiter tip instruction"). Como os mesmos bytes
// vao a todos os provedores, a gorjeta seria cobrada em todo envio, e o verificador
// recusa transferencia de SOL para conta fora do destino. Por isso nao e terceira via.

/// O resultado do envio.
public struct SolanaBroadcastReceipt: Sendable, Equatable {
    /// O id da transacao (a primeira assinatura), o mesmo de `SignedTransaction.id`.
    public let signature: String
    /// Provedores que aceitaram.
    public let acceptedBy: [String]
    /// Provedores que recusaram, com o motivo.
    public let rejections: [String: String]
}

public enum SolanaBroadcastError: Error, Sendable, Equatable {
    case wrongChain
    case malformedTransaction
    /// A simulacao previa do no (`skipPreflight: false`) recusou: a transacao falharia.
    case preflightFailed(String)
    /// Nenhum provedor aceitou, ou algum nao respondeu: nao prova que os bytes nao chegaram a rede.
    case rejected([String: String])
    /// Um provedor recusou pela simulacao e outro ficou em silencio (fora do ar, prazo vencido): o motivo da recusa fica no
    /// detalhe, sem afirmar que nada saiu.
    case preflightUnconfirmed(String)
}

/// Onde a transacao esta.
public enum SolanaConfirmation: Sendable, Equatable {
    /// O no ainda nao viu, e o blockhash ainda vale.
    case pending
    case processed(slot: UInt64)
    case confirmed(slot: UInt64)
    case finalized(slot: UInt64)
    /// Entrou num bloco e falhou: a taxa foi cobrada, o resto nao aconteceu.
    case failed(slot: UInt64, error: String)
    /// O blockhash venceu sem a transacao entrar: nunca mais entra. Pode montar outra.
    case expired

    public var isFinal: Bool {
        switch self {
        case .finalized, .failed, .expired: return true
        case .pending, .processed, .confirmed: return false
        }
    }
}

/// Ate onde acompanhar.
public enum SolanaCommitment: String, Sendable {
    case processed, confirmed, finalized
}

public enum SolanaConfirmationTracker {
    /// O estado a partir de UMA linha do `getSignatureStatuses` e de uma altura de bloco. Funcao pura, de uma fonte: o
    /// "venceu" e o "confirmada" que a tela mostra nunca saem daqui sozinhos (`SolanaTransfers.confirmation` junta varios
    /// donos e so usa esta conta para ler cada linha, sem altura).
    public static func evaluate(status: SolanaSignatureStatus?, currentBlockHeight: UInt64, lastValidBlockHeight: UInt64) -> SolanaConfirmation {
        guard let status else {
            return currentBlockHeight > lastValidBlockHeight ? .expired : .pending
        }
        if let error = status.error { return .failed(slot: status.slot, error: error) }
        switch status.confirmationStatus {
        case "finalized": return .finalized(slot: status.slot)
        case "confirmed": return .confirmed(slot: status.slot)
        default: return .processed(slot: status.slot)
        }
    }
}

/// Uma linha do `getSignatureStatuses`.
public struct SolanaSignatureStatus: Sendable, Equatable, Codable {
    public let slot: UInt64
    public let confirmationStatus: String?
    public let error: String?

    public init(slot: UInt64, confirmationStatus: String?, error: String?) {
        self.slot = slot
        self.confirmationStatus = confirmationStatus
        self.error = error
    }

    init(_ raw: RPCSignatureStatus) {
        self.init(slot: raw.slot, confirmationStatus: raw.confirmationStatus, error: raw.err.flatMap { $0.isNull ? nil : $0.compactText })
    }
}

public actor SolanaBroadcaster {
    public static let shared = SolanaBroadcaster()

    let client: HTTPClient
    let pool: ProviderPool
    let reader: SolanaNetworkReader

    public init(client: HTTPClient = .shared, providers: [ProviderPool.Provider] = Endpoints.solana, reader: SolanaNetworkReader = .shared) {
        self.client = client
        self.pool = ProviderPool(providers, draws: client.drawsProviders)
        self.reader = reader
    }

    /// Envia para dois provedores ao mesmo tempo, com `skipPreflight: false` (o no
    /// simula antes e recusa o que falharia). Basta um aceitar.
    public func send(_ signed: SignedTransaction) async throws -> SolanaBroadcastReceipt {
        try await send(signed, skipPreflight: false)
    }

    func send(_ signed: SignedTransaction, skipPreflight: Bool) async throws -> SolanaBroadcastReceipt {
        guard signed.chainID == Chain.solana.id else { throw SolanaBroadcastError.wrongChain }
        // Os bytes que vao sao os bytes assinados; o base64 e conferido contra eles.
        guard Data(base64Encoded: signed.encoded).map(Array.init) == signed.raw else { throw SolanaBroadcastError.malformedTransaction }
        // Os dois primeiros disponiveis: na ordem do conjunto, os dois sem limite baixo (`Provider.lowQuota` vai por ultimo).
        let order = await pool.available()
        var outcomes = await deliver(signed, to: Array(order.prefix(2)), skipPreflight: skipPreflight)
        // A reserva (o operador de cota baixa, ou quem sobrou): so quando ninguem aceitou e algum dos dois nem recebeu os
        // bytes (fora do ar, prazo vencido, 429). Com os dois recusando pela simulacao, a recusa e a resposta.
        for provider in order.dropFirst(2) where Self.needsReserve(signed, outcomes) {
            outcomes += await deliver(signed, to: [provider], skipPreflight: skipPreflight)
        }
        return try Self.receipt(for: signed, outcomes: outcomes)
    }

    private func deliver(_ signed: SignedTransaction, to providers: [ProviderPool.Provider], skipPreflight: Bool) async -> [(String, Result<String, Error>)] {
        let client = self.client
        let params: [JSONValue] = [
            .string(signed.encoded),
            .object([
                "encoding": .string("base64"), "skipPreflight": .bool(skipPreflight),
                "preflightCommitment": .string("confirmed"), "maxRetries": .number(0),
            ]),
        ]
        return await withTaskGroup(of: (String, Result<String, Error>).self) { group in
            for provider in providers {
                group.addTask {
                    do {
                        let signature: String = try await SolanaRPC.call(provider.baseURL, "sendTransaction", params, client: client)
                        return (provider.name, .success(signature))
                    } catch {
                        return (provider.name, .failure(error))
                    }
                }
            }
            var all = [(String, Result<String, Error>)]()
            for await outcome in group { all.append(outcome) }
            return all
        }
    }

    /// O provedor recusou por limite (429) ou bloqueio (403) antes de processar o pedido: os bytes nao passaram por ele.
    static func neverReceived(_ error: Error) -> Bool { BroadcastTally.neverReceived(error) }

    /// Ninguem aceitou, e algum provedor nao deu a resposta do no (falha de transporte, 429, 403): vale tentar a reserva.
    static func needsReserve(_ signed: SignedTransaction, _ outcomes: [(String, Result<String, Error>)]) -> Bool {
        var missing = false
        for (_, result) in outcomes {
            switch result {
            case .success(let signature): if signature == signed.id { return false }
            case .failure(let error as SolanaRPCError): if error.message.localizedCaseInsensitiveContains("already been processed") { return false }
            case .failure: missing = true
            }
        }
        return missing
    }

    /// Junta as respostas dos provedores. Pura, para teste.
    ///
    /// "A simulacao recusou, nada foi debitado" (`preflightFailed`) so quando todo provedor perguntado respondeu com a recusa
    /// da simulacao (-32002; pentest final, o mesmo molde do A1), ou nem recebeu os bytes (429, 403). Qualquer outro erro JSON-RPC
    /// na mistura tambem deixa a recusa "nao confirmada" (c-206, L1). Com um recusando e o outro sem responder (a consulta que caiu
    /// depois de os bytes chegarem), ou devolvendo outro id, nao ha prova de que nada saiu: `rejected`, que a tela trata
    /// como transmissao nao confirmada.
    static func receipt(for signed: SignedTransaction, outcomes: [(String, Result<String, Error>)]) throws -> SolanaBroadcastReceipt {
        var accepted = [String]()
        var rejections = [String: String]()
        var preflight: String?
        var unanswered = false
        for (name, result) in outcomes {
            switch result {
            case .success(let signature):
                // Provedor que devolve outro id esta mentindo ou quebrado.
                if signature == signed.id { accepted.append(name) } else { rejections[name] = "id diferente: \(signature)"; unanswered = true }
            case .failure(let error as SolanaRPCError):
                if error.message.localizedCaseInsensitiveContains("already been processed") {
                    accepted.append(name)
                } else {
                    rejections[name] = error.message
                    // -32002: falha na simulacao previa (preflight). Outro erro JSON-RPC (c-206, L1: um gateway que responde -32603
                    // depois de passar os bytes adiante) nao prova que a simulacao recusou nele: conta como sem resposta, e a recusa
                    // de outro provedor fica "nao confirmada".
                    if error.code == -32002 { preflight = error.message } else { unanswered = true }
                }
            case .failure(let error):
                rejections[name] = String(describing: error)
                // 429 e 403: o provedor recusou a conexao antes de processar, e os bytes nao passaram por ele. E resposta
                // ("nao recebeu"), e nao silencio. Silencio de verdade: prazo vencido, conexao caida, 5xx.
                if !Self.neverReceived(error) { unanswered = true }
            }
        }
        guard !accepted.isEmpty else {
            if let preflight { throw unanswered ? SolanaBroadcastError.preflightUnconfirmed(preflight) : SolanaBroadcastError.preflightFailed(preflight) }
            throw SolanaBroadcastError.rejected(rejections)
        }
        return SolanaBroadcastReceipt(signature: signed.id, acceptedBy: accepted.sorted(), rejections: rejections)
    }

    /// O status de uma assinatura agora, num provedor so. So para diagnostico e teste ao vivo: nenhum veredito da tela
    /// ("confirmada", "falhou", "venceu") sai daqui; o acompanhamento usa `statuses(of:)` e `historyStatuses(of:)`.
    public func status(of signature: String, searchHistory: Bool = false) async throws -> SolanaSignatureStatus? {
        let result: RPCContextual<[RPCSignatureStatus?]> = try await reader.call(
            "getSignatureStatuses", [.array([.string(signature)]), .object(["searchTransactionHistory": .bool(searchHistory)])]
        )
        return result.value.first.flatMap { $0 }.map(SolanaSignatureStatus.init)
    }

    /// O status de uma assinatura em dois provedores de donos diferentes, um por dono (nil: aquele nao conhece), na ordem
    /// sorteada, com o operador de cota baixa por ultimo: ele so e perguntado aqui quando um dos outros falha (a tela chama
    /// isto a cada 3 s, e a cota dele acabava em segundos, 08/12/2026). "Confirmada" so com os dois dizendo (pentest final, A3): um provedor so dizendo que entrou encerrava o
    /// acompanhamento de uma transacao que ele mesmo podia estar segurando.
    public func statuses(of signature: String, searchHistory: Bool = false) async throws -> [SolanaSignatureStatus?] {
        let client = self.client
        var answers = [SolanaSignatureStatus?]()
        var asked = Set<String>()
        for provider in pool.consensusOrder(await pool.available()) where answers.count < 2 && !asked.contains(provider.operatorName) {
            guard !Task.isCancelled else { throw CancellationError() }
            do {
                let result: RPCContextual<[RPCSignatureStatus?]> = try await SolanaRPC.call(
                    provider.baseURL, "getSignatureStatuses",
                    [.array([.string(signature)]), .object(["searchTransactionHistory": .bool(searchHistory)])], client: client
                )
                answers.append(result.value.first.flatMap { $0 }.map(SolanaSignatureStatus.init))
                asked.insert(provider.operatorName)
                await pool.reportSuccess(provider)
            } catch {
                await pool.reportFailure(provider, error: error)
            }
        }
        guard answers.count == 2 else { throw ConsensusFailure(answers: answers.count) }
        return answers
    }

    /// O status da assinatura no historico de todos os donos, um por dono (nil: aquele nao conhece), na ordem sorteada. Para
    /// decidir que falhou ou venceu, todos tem de dizer o mesmo, e pelo menos tres (ou todos os donos da lista, se forem
    /// menos): dois combinados, com o par sorteado a cada consulta, acabavam respondendo juntos (rodada 1 da auditoria 8).
    ///
    /// Pergunta tambem a quem esta no banco do disjuntor (`ProviderPool.everyone`): com um dono no banco por um 429 de
    /// minutos antes, a consulta desistia com dois e o "venceu" nunca fechava (08/12/2026). O operador de cota baixa passa
    /// pela cancela (`SolanaQuotaGate`): uma pergunta por veredito, e nao uma por consulta da tela; sem vez agora, ele fica
    /// sem responder (pendente) e a consulta seguinte tenta de novo.
    public func historyStatuses(of signature: String) async throws -> [SolanaSignatureStatus?] {
        let client = self.client
        let gate = reader.gate
        var answers = [SolanaSignatureStatus?]()
        var asked = Set<String>()
        let operators = Set(pool.providers.map(\.operatorName)).count
        for provider in await pool.everyone() where !asked.contains(provider.operatorName) {
            guard !Task.isCancelled else { throw CancellationError() }
            let key = "historico|" + signature
            if provider.lowQuota {
                switch await gate.turn(provider, key: key) {
                case .cached(let data):
                    if let status = try? JSONDecoder().decode(CachedStatus.self, from: data) {
                        answers.append(status.status)
                        asked.insert(provider.operatorName)
                    }
                    continue
                case .wait: continue
                case .go: break
                }
            }
            do {
                let result: RPCContextual<[RPCSignatureStatus?]> = try await SolanaRPC.call(
                    provider.baseURL, "getSignatureStatuses",
                    [.array([.string(signature)]), .object(["searchTransactionHistory": .bool(true)])], client: client
                )
                let status = result.value.first.flatMap { $0 }.map(SolanaSignatureStatus.init)
                answers.append(status)
                asked.insert(provider.operatorName)
                await pool.reportSuccess(provider)
                // So o que nao muda mais fica guardado: o status finalizado. "Nao conhece" e os estados de passagem sao
                // perguntados de novo, na vez da cancela: nenhum veredito negativo sai de resposta velha.
                if provider.lowQuota, status?.confirmationStatus == "finalized", let data = try? JSONEncoder().encode(CachedStatus(status: status)) {
                    await gate.answered(provider, key: key, data: data)
                }
            } catch {
                if provider.lowQuota { await gate.failed(provider, error: error) }
                await pool.reportFailure(provider, error: error)
            }
        }
        guard answers.count >= min(3, max(2, operators)) else { throw ConsensusFailure(answers: answers.count) }
        return answers
    }

    private struct CachedStatus: Codable {
        let status: SolanaSignatureStatus?
    }

    /// Blocos alem do `lastValidBlockHeight` antes de dizer que venceu.
    public static let expiryMargin: UInt64 = 150

    static func reached(_ state: SolanaConfirmation, _ target: SolanaCommitment) -> Bool {
        switch (state, target) {
        case (.finalized, _): return true
        case (.confirmed, .confirmed), (.confirmed, .processed): return true
        case (.processed, .processed): return true
        default: return false
        }
    }
}

/// A cancela do operador de cota baixa da Solana (`ProviderPool.Provider.lowQuota`), uma so para o processo: o limite e do
/// aparelho (por IP), e nao de cada leitor.
///
/// Medido em 08/12/2026 no Tatum sem chave: cerca de 5 chamadas por minuto; passou disso, 429 com `retry-after: 60`, e volta
/// um minuto depois. A cancela da no maximo duas vezes seguidas (as duas perguntas de um veredito de "venceu": o blockhash
/// e o historico) e devolve uma vez a cada 20 s: nunca mais de 5 em um minuto. Depois de um 429, 60 s sem perguntar.
/// Sem vez, quem chama segue sem esse dono (o veredito fica pendente e a consulta seguinte tenta de novo). So a resposta
/// que nao muda mais fica guardada e sai sem gastar a vez.
public actor SolanaQuotaGate {
    public static let shared = SolanaQuotaGate()

    public enum Turn: Sendable, Equatable {
        /// Pode perguntar agora.
        case go
        /// Sem vez, e ha resposta guardada que ainda vale.
        case cached(Data)
        /// Sem vez e sem resposta: este dono fica sem responder nesta consulta.
        case wait
    }

    /// Quantas perguntas seguidas, e de quanto em quanto tempo uma vez volta.
    static let burst = 2
    static let refill: TimeInterval = 20
    /// Depois de um 429 (o `retry-after` medido).
    static let afterRefusal: TimeInterval = 60
    private let now: @Sendable () -> Date
    private var turns: [String: (left: Double, at: Date)] = [:]
    private var blockedUntil: [String: Date] = [:]
    private var answers: [String: (data: Data, until: Date)] = [:]

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// A vez de perguntar `key` a `provider`. A resposta guardada que ainda vale sai sem gastar a vez.
    public func turn(_ provider: ProviderPool.Provider, key: String) -> Turn {
        let date = now()
        let slot = provider.name + "|" + key
        if let kept = answers[slot] {
            if kept.until > date { return .cached(kept.data) }
            answers[slot] = nil
        }
        if let blocked = blockedUntil[provider.name], blocked > date { return .wait }
        var state = turns[provider.name] ?? (Double(Self.burst), date)
        state.left = min(Double(Self.burst), state.left + date.timeIntervalSince(state.at) / Self.refill)
        state.at = date
        guard state.left >= 1 else {
            turns[provider.name] = state
            return .wait
        }
        state.left -= 1
        turns[provider.name] = state
        return .go
    }

    /// Guarda a resposta de `key` que nao muda mais (o status finalizado, o blockhash que ja nao vale no estado
    /// finalizado), por uma hora.
    public func answered(_ provider: ProviderPool.Provider, key: String, data: Data) {
        if answers.count > 256 { answers = answers.filter { $0.value.until > now() } }
        answers[provider.name + "|" + key] = (data, now().addingTimeInterval(3600))
    }

    /// A pergunta falhou. Recusa por limite: um minuto sem perguntar a este operador.
    public func failed(_ provider: ProviderPool.Provider, error: Error) {
        if case .status(429)? = error as? HTTPClient.Failure { blockedUntil[provider.name] = now().addingTimeInterval(Self.afterRefusal) }
    }
}
