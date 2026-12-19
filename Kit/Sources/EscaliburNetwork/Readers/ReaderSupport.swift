import EscaliburChains
import EscaliburCore
import Foundation

// O que os leitores de estado tem em comum: transporte, erros, consenso entre
// provedores e o resultado de transmissao e acompanhamento.
//
// Regras que valem para todos (docs/seguranca.md §5.4 a §5.6):
// - Nada que decide seguranca vem de provedor: chainId, contrato, emissor, endereco de
//   destino e allowlist sao compilados ou vem do dono. O provedor so informa estado.
// - Nonce, sequence e seqno: dois provedores. Divergencia vira erro com nome.
// - Resposta estrita: campo faltando e erro, nunca zero. A unica excecao e o JSON
//   protobuf da Tron, que omite campo numerico igual a zero por definicao do formato
//   (proto3), e cada ponto que usa isso diz.
// - Nenhum erro carrega endereco, valor, hash ou texto de resposta: o erro pode ir para
//   a tela e para relatorio, e §5.6 proibe esses dados em qualquer registro.

/// Por que uma leitura ou transmissao falhou.
public enum ReaderError: Error, Equatable, Sendable {
    /// Resposta fora do formato: campo faltando, tipo errado, numero invalido. `field` e
    /// o caminho do campo, nunca o valor.
    case malformed(field: String)
    /// O no respondeu com erro do protocolo. `code` e o codigo curto do no (`actMalformed`,
    /// `-32000`, `CONTRACT_VALIDATE_ERROR`), nunca a mensagem, que pode trazer endereco.
    case providerError(code: String)
    /// Menos provedores responderam do que a leitura exige.
    case notEnoughProviders(needed: Int, got: Int)
    /// Provedores discordam de um dado que entra na transacao.
    case providersDisagree(field: String)
    /// O provedor esta em outra rede (chainId ou network_id diferente do compilado).
    case wrongNetwork
    /// Valor fora da faixa de sanidade compilada (taxa, gas, bloco velho).
    case implausibleValue(field: String)
    /// A resposta nao e da conta ou do objeto perguntado: provedor trocando dado.
    case responseMismatch(field: String)
    /// A conta do dono nao existe na rede (XRP Ledger antes do primeiro recebimento).
    case accountNotFound
    /// A simulacao da chamada reverteu: com o estado de agora a transacao falharia.
    case executionReverted
    /// A rede nao tem esta leitura nesta versao (ex.: historico da X Layer, que nao
    /// tem indexador publico sem chave).
    case unsupported(String)
    /// A transacao assinada nao e desta rede, ou o hash devolvido nao e o calculado aqui.
    case broadcastMismatch
    /// Todos os provedores recusaram a transmissao.
    case broadcastRejected(BroadcastRejection, code: String)
    case invalidInput(String)
    /// XRP Ledger: as pontas do par estao perto uma da outra e as duas longe do relogio do aparelho. A rede atrasada ou a
    /// hora do aparelho errada: a leitura e recusada como no `providersDisagree`, e o texto pede para conferir a data e a hora.
    case staleLedgerOrClock
}

extension ReaderError {
    /// Codigo de erro vindo de provedor, saneado: so letras, digitos, `_` e `-`, ate 40
    /// caracteres. Um provedor malicioso nao consegue por endereco, valor ou link num
    /// erro que pode chegar a tela ou a um relatorio (docs/seguranca.md §5.4 e §5.6).
    static func sanitized(_ code: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        let clean = String(code.filter { allowed.contains($0) }.prefix(40))
        return clean.isEmpty ? "error" : clean
    }
}

/// O motivo de uma recusa de transmissao, traduzido do que cada rede diz. A tela fala
/// com o dono por estes casos, sem repetir o texto do no.
public enum BroadcastRejection: String, Sendable, Equatable {
    /// Nonce ou sequence ja usado: outra transacao entrou antes.
    case nonceTooLow
    /// Nonce ou sequence a frente do da conta.
    case nonceTooHigh
    /// A rede ja tem esta transacao. Na transmissao para dois provedores, o segundo
    /// costuma dizer isto, e conta como aceita.
    case alreadyKnown
    case insufficientFunds
    /// Taxa abaixo do minimo aceito agora.
    case underpriced
    /// Validade vencida (LastLedgerSequence, expiration, valid_until).
    case expired
    case invalidSignature
    case wrongNetwork
    case other
}

/// O resultado de uma transmissao aceita.
public struct BroadcastReceipt: Sendable, Equatable {
    public let chainID: String
    /// O id calculado localmente (`SignedTransaction.id`). Nunca o que o provedor devolve:
    /// um provedor que devolvesse outro hash faria a tela acompanhar outra transacao.
    public let id: String
    /// Nomes compilados dos provedores que aceitaram.
    public let acceptedBy: [String]
    /// Resultado provisorio do no, quando a rede informa (XRP Ledger: `engine_result`).
    public let provisionalResult: String?

    public init(chainID: String, id: String, acceptedBy: [String], provisionalResult: String? = nil) {
        self.chainID = chainID
        self.id = id
        self.acceptedBy = acceptedBy
        self.provisionalResult = provisionalResult
    }
}

/// Onde uma transacao enviada esta.
public enum TransactionStatus: Sendable, Equatable {
    /// Nenhum provedor conhece a transacao (ainda nao propagou, ou caiu).
    case notFound
    /// Aceita, sem resultado final. Tambem quando so um provedor viu o final: o
    /// "confirmado" exige dois (docs/seguranca.md §5.5).
    case pending
    /// Resultado final com sucesso. `block` e o numero do bloco (ledger, seqno de
    /// masterchain); `confirmations`, quando a rede tem esse conceito (EVM).
    case confirmed(block: UInt64?, confirmations: UInt64?)
    /// Entrou e falhou (taxa cobrada), ou venceu sem entrar. `reason` e o codigo da
    /// rede (`tecUNFUNDED_PAYMENT`, `REVERT`, `OUT_OF_ENERGY`, `expired`).
    case failed(reason: String)

    public var isFinal: Bool {
        switch self {
        case .confirmed, .failed: return true
        case .notFound, .pending: return false
        }
    }
}

/// O que todos os donos dizem de uma transacao que os dois sorteados do `status` nao conheciam (o registro dos envios sem
/// resposta, `Quorum.presence`). Um no podado diz "nao conheco" tambem da transacao antiga que entrou.
public enum TransactionPresence: Sendable, Equatable {
    /// Pelo menos um dono que respondeu conhece a transacao, na fila ou num bloco.
    case known
    /// Todos os donos que responderam nao conhecem, e foram pelo menos tres (ou todos os da lista, se forem menos).
    case unknown
    /// Nem um nem outro: responderam poucos, ou a pergunta foi cancelada.
    case unclear
}

// MARK: Transporte

/// Uma requisicao HTTP de leitor. Existe para os testes trocarem a rede por respostas
/// gravadas sem tocar no `HTTPClient`.
public struct ReaderRequest: Sendable, Hashable {
    public enum Method: String, Sendable { case get = "GET", post = "POST" }

    public let method: Method
    public let url: URL
    public let body: Data?
    public let headers: [String: String]
    /// 10 s para RPC; 30 s para indexador de historico, que monta pagina grande
    /// (docs/seguranca.md §5.1).
    public let timeout: TimeInterval

    public init(method: Method, url: URL, body: Data? = nil, headers: [String: String] = [:], timeout: TimeInterval = 10) {
        self.method = method
        self.url = url
        self.body = body
        self.headers = headers
        self.timeout = timeout
    }

    static func post(_ url: URL, _ json: StrictJSON) -> ReaderRequest {
        ReaderRequest(method: .post, url: url, body: json.serialized)
    }

    static func get(_ url: URL, timeout: TimeInterval = 10) -> ReaderRequest {
        ReaderRequest(method: .get, url: url, timeout: timeout)
    }
}

public protocol ReaderTransport: Sendable {
    func send(_ request: ReaderRequest) async throws -> Data
    /// O consenso sorteia a ordem dos donos (`ProviderPool.consensusOrder`). So a rede de verdade: um transporte de
    /// teste fica na ordem da lista, para o teste saber quem e perguntado.
    var drawsProviders: Bool { get }
}

public extension ReaderTransport {
    var drawsProviders: Bool { false }
}

extension HTTPClient: ReaderTransport {
    public func send(_ request: ReaderRequest) async throws -> Data {
        switch request.method {
        case .get: return try await get(request.url, headers: request.headers, timeout: request.timeout)
        case .post: return try await post(request.url, json: request.body ?? Data(), headers: request.headers, timeout: request.timeout)
        }
    }
}

extension URL {
    /// Caminho relativo a uma URL base compilada. So acrescenta segmentos; nunca
    /// troca o host.
    func adding(path: String) -> URL {
        path.split(separator: "/").reduce(self) { $0.appendingPathComponent(String($1)) }
    }

    func adding(query: [(String, String)]) -> URL {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return self }
        components.queryItems = (components.queryItems ?? []) + query.map { URLQueryItem(name: $0.0, value: $0.1) }
        return components.url ?? self
    }
}

// MARK: Consenso entre provedores

typealias Provider = ProviderPool.Provider

/// Perguntas a varios provedores, com o circuit breaker do `ProviderPool`.
///
/// Falha de transporte e resposta fora do formato contam contra o provedor (tres
/// seguidas o tiram por 60 s). Erro do protocolo (o no respondeu, mas com erro) nao
/// conta: o provedor esta de pe, a pergunta e que nao tinha resposta.
enum Quorum {
    static func record(_ error: Error, _ provider: Provider, _ pool: ProviderPool) async {
        // A consulta cancelada por quem pediu (a pausa da rodada, a tela que fechou) nao e falha do operador: contada, tirava
        // da lista por 5 min um operador que respondia (rodada 3 da auditoria 8).
        guard !Task.isCancelled else { return }
        // O 429 tambem vai para o banco por host do processo (`ProviderPool.refusals`): so muda a ordem dos outros conjuntos.
        if (error as? HTTPClient.Failure) == .status(429) { pool.noteLimitRefusal(provider) }
        switch error {
        case is HTTPClient.Failure, ReaderError.malformed, ReaderError.wrongNetwork, ReaderError.responseMismatch:
            await pool.reportFailure(provider)
        default:
            break
        }
    }

    /// O primeiro provedor que responde, na ordem de preferencia.
    static func first<T: Sendable>(
        _ providers: [Provider], pool: ProviderPool, _ operation: @Sendable (Provider) async throws -> T
    ) async throws -> T {
        var lastError: Error = ReaderError.notEnoughProviders(needed: 1, got: 0)
        for provider in providers {
            do {
                let value = try await operation(provider)
                await pool.reportSuccess(provider)
                return value
            } catch {
                await record(error, provider, pool)
                lastError = error
            }
        }
        throw lastError
    }

    /// Respostas de ate `count` provedores de donos diferentes, na ordem de preferencia. A primeira
    /// onda pergunta a `firstWave` provedores em paralelo (padrao: `count`); as seguintes,
    /// a um de cada vez. Provedor que falha e trocado pelo proximo da lista; `until`
    /// encerra antes quando as respostas ja bastam. A ordem dos donos e sorteada a cada
    /// pergunta na rede de verdade (`ProviderPool.consensusOrder`); `drawn: false` segue a ordem
    /// de quem chama (o par do XRP Ledger, ja escolhido pelos ledgers validados, vai na frente).
    static func gather<T: Sendable>(
        _ providers: [Provider], pool: ProviderPool, count: Int, firstWave: Int? = nil, drawn: Bool = true,
        until done: @Sendable ([T]) -> Bool = { _ in false },
        _ operation: @escaping @Sendable (Provider) async throws -> T
    ) async -> (answers: [(provider: Provider, value: T)], lastError: Error?) {
        var answers: [(provider: Provider, value: T)] = []
        var lastError: Error?
        var remaining = (drawn ? pool.consensusOrder(providers) : ProviderPool.spreadingOperators(providers))[...]
        var first = true
        // Cancelada, nao pergunta a mais ninguem (rodada 3 da auditoria 8).
        while !remaining.isEmpty, !Task.isCancelled {
            let size = first ? (firstWave ?? count) : (firstWave == nil ? max(1, count - answers.count) : 1)
            first = false
            let wave = Array(remaining.prefix(max(1, size)))
            remaining = remaining.dropFirst(wave.count)
            let results = await withTaskGroup(of: (Int, Result<T, Error>).self) { group in
                for (offset, provider) in wave.enumerated() {
                    group.addTask {
                        do { return (offset, .success(try await operation(provider))) } catch { return (offset, .failure(error)) }
                    }
                }
                var collected: [(Int, Result<T, Error>)] = []
                for await result in group { collected.append(result) }
                return collected.sorted { $0.0 < $1.0 }
            }
            for (offset, result) in results {
                switch result {
                case .success(let value):
                    await pool.reportSuccess(wave[offset])
                    // Um segundo endereco do mesmo dono nao e uma segunda opiniao.
                    guard !answers.contains(where: { $0.provider.operatorName == wave[offset].operatorName }) else { continue }
                    answers.append((wave[offset], value))
                case .failure(let error):
                    await record(error, wave[offset], pool)
                    lastError = error
                }
            }
            if answers.count >= count || done(answers.map(\.value)) { break }
        }
        return (answers, lastError)
    }

    /// Exatamente `count` respostas de provedores diferentes, ou erro.
    static func collect<T: Sendable>(
        _ providers: [Provider], pool: ProviderPool, count: Int, drawn: Bool = true,
        _ operation: @escaping @Sendable (Provider) async throws -> T
    ) async throws -> [(provider: Provider, value: T)] {
        let (answers, lastError) = await gather(providers, pool: pool, count: count, drawn: drawn, operation)
        guard answers.count >= count else {
            if answers.isEmpty, let lastError { throw lastError }
            throw ReaderError.notEnoughProviders(needed: count, got: answers.count)
        }
        return Array(answers.prefix(count))
    }

    /// Duas respostas iguais de provedores diferentes. Pergunta a dois em paralelo; se
    /// discordarem, pergunta ao proximo, ate acabar a lista.
    static func agree<T: Sendable & Equatable>(
        _ providers: [Provider], pool: ProviderPool, field: String, _ operation: @escaping @Sendable (Provider) async throws -> T
    ) async throws -> T {
        try await agreeing(providers, pool: pool, field: field, operation).value
    }

    /// Como `agree`, e diz quais dois provedores concordaram (a previa da moeda custom
    /// mostra ao dono de onde vieram as casas decimais).
    static func agreeing<T: Sendable & Equatable>(
        _ providers: [Provider], pool: ProviderPool, field: String, _ operation: @escaping @Sendable (Provider) async throws -> T
    ) async throws -> (value: T, providers: [String]) {
        let (answers, lastError) = await gather(providers, pool: pool, count: providers.count, firstWave: 2, until: { values in
            values.enumerated().contains { index, value in values[(index + 1)...].contains(value) }
        }, operation)
        let values = answers.map(\.value)
        for (index, value) in values.enumerated() {
            if let other = values[(index + 1)...].firstIndex(of: value) {
                return (value, [answers[index].provider.name, answers[other].provider.name])
            }
        }
        if answers.isEmpty, let lastError { throw lastError }
        if answers.count < 2 { throw ReaderError.notEnoughProviders(needed: 2, got: answers.count) }
        throw ReaderError.providersDisagree(field: field)
    }

    /// Para o que poe ou tira uma marca de outra chave no controle (rodada 1 da auditoria 8). Os dois primeiros de acordo
    /// decidem; discordando, pergunta a todos e vale so o que `decided` decide, com margem: no `agree`, o primeiro par igual
    /// decidia, e com um honesto e dois mentindo ([H, M, M]) os dois venciam. `everyone`: pergunta a todos sempre e so devolve
    /// o valor que todos deram, para tirar uma marca, que reabre o deposito. Nil quando nada decide.
    static func firm<T: Sendable & Equatable>(
        _ providers: [Provider], pool: ProviderPool, everyone: Bool = false, _ operation: @escaping @Sendable (Provider) async throws -> T
    ) async throws -> T? {
        if everyone { return try await unanimous(providers, pool: pool, operation) }
        let (answers, lastError) = await gather(providers, pool: pool, count: providers.count, firstWave: 2, until: { values in
            values.count >= 2 && values.allSatisfy { $0 == values[0] }
        }, operation)
        let values = answers.map(\.value)
        if answers.isEmpty, let lastError { throw lastError }
        guard values.count >= 2 else { throw ReaderError.notEnoughProviders(needed: 2, got: values.count) }
        return decided(values)
    }

    /// Para tirar uma marca de outra chave, que reabre o deposito: todos os donos que respondem dizem o mesmo, e pelo menos
    /// tres (ou todos os donos da lista, se forem menos). Com dois, os honestos derrubados no caminho deixavam dois combinados
    /// tirarem a marca (rodada 2 da auditoria 8). Quem chama le cada dono na propria ponta, e nao num bloco fixado por dois:
    /// dois combinados fixavam um bloco de antes da delegacao, e ate os honestos diziam "limpa" nele. Nil quando nao fecha.
    static func unanimous<T: Sendable & Equatable>(
        _ providers: [Provider], pool: ProviderPool, _ operation: @escaping @Sendable (Provider) async throws -> T
    ) async throws -> T? {
        let (answers, lastError) = await gather(providers, pool: pool, count: providers.count, operation)
        // Cancelada no meio, nao decide com quem respondeu antes: o que discordaria pode ter ficado de fora (rodada 4).
        if Task.isCancelled { return nil }
        if answers.isEmpty, let lastError { throw lastError }
        guard answers.count >= floorOfEveryone(pool), answers.allSatisfy({ $0.value == answers[0].value }) else { return nil }
        return answers[0].value
    }

    /// Quantos donos "todos" tem de ser, no minimo: tres, ou todos os da lista, se forem menos (e nunca menos de dois).
    static func floorOfEveryone(_ pool: ProviderPool) -> Int {
        min(3, max(2, Set(pool.providers.map(\.operatorName)).count))
    }

    /// O veredito negativo que leva o dono a reenviar (a falha, a vencida), fora da EVM: todos os donos que responderem dizem
    /// o mesmo, e pelo menos tres (ou todos os donos da lista, se forem menos). Com o par sorteado a cada consulta, uma tela que
    /// pergunta em laco acabava caindo num par combinado, e a falha forjada de dois valia (rodada 1 da auditoria 8).
    static func everyoneSays<T: Sendable & Equatable>(
        _ expected: T, _ providers: [Provider], pool: ProviderPool, _ operation: @escaping @Sendable (Provider) async throws -> T
    ) async -> Bool {
        let (answers, _) = await gather(providers, pool: pool, count: providers.count, firstWave: 2, operation)
        // Cancelada no meio, nao diz "todos" com quem respondeu antes (rodada 4 da auditoria 8).
        if Task.isCancelled { return false }
        return answers.count >= floorOfEveryone(pool) && answers.allSatisfy { $0.value == expected }
    }

    /// Para o registro dos envios sem resposta, depois de os dois sorteados do `status` nao conhecerem a transacao: um no
    /// podado diz "nao conheco" tambem da transacao antiga que entrou (conferido ao vivo em 18/11/2026: na Aptos, a PublicNode
    /// guarda uns 6 dias e meio e a Aptos Labs uns 10, e so a Sentio guarda tudo). Um dono que conheca basta para "conhecida"
    /// (o pior caso e uma linha pendente a mais). "Nao conhecida", que solta a conta, so com todos os donos da lista
    /// respondendo sem conhecer (e pelo menos dois): o que guarda tudo e um deles, e a regra nao sabe qual. O piso de tres do
    /// `everyoneSays` deixaria tres podados decidirem numa lista de quatro (rodada 4 da revisao de seguranca, 18/11/2026).
    static func presence(
        _ providers: [Provider], pool: ProviderPool, _ knows: @escaping @Sendable (Provider) async throws -> Bool
    ) async -> TransactionPresence {
        let (answers, _) = await gather(providers, pool: pool, count: providers.count, firstWave: 2,
                                        until: { $0.contains(true) }, knows)
        if answers.contains(where: { $0.value }) { return .known }
        // Cancelada no meio, nao diz "ninguem conhece" com quem respondeu antes.
        if Task.isCancelled { return .unclear }
        let everyone = max(2, Set(pool.providers.map(\.operatorName)).count)
        return answers.count >= everyone ? .unknown : .unclear
    }

    /// O valor que decide: o mais votado, com pelo menos dois votos e dois a mais que todos os contra somados (os outros
    /// valores e o que `against` conta, por exemplo a testemunha que nao viu a transacao no bloco dele). Com quatro
    /// operadores, um que mente sozinho nao segura a resposta (`[A, B, A, A]` decide A); dois mentindo contra um honesto
    /// que respondeu nao decidem (`[R, F, F]`). Com tres, um que diverge segura: ali nao ha como saber quem mente pela
    /// contagem (revisao de seguranca de 14/11/2026).
    static func decided<T: Equatable>(_ values: [T], against: (T) -> Int = { _ in 0 }) -> T? {
        let votes = values.map { value in values.filter { $0 == value }.count }
        guard let top = votes.indices.max(by: { votes[$0] < votes[$1] }) else { return nil }
        let best = values[top]
        return votes[top] >= 2 && votes[top] >= values.count - votes[top] + against(best) + 2 ? best : nil
    }
}

// MARK: Transmissao

extension BroadcastRejection {
    /// Classifica a mensagem de erro de um no EVM (geth, erigon, nethermind, reth e os
    /// agregadores de RPC). A mensagem e lida aqui e descartada: ela pode trazer o
    /// endereco e o saldo do dono, e nao sai deste escopo.
    static func evm(message: String) -> BroadcastRejection {
        let text = message.lowercased()
        if text.contains("already known") || text.contains("known transaction") || text.contains("already imported")
            || text.contains("alreadyknown") || text.contains("already exists") {
            return .alreadyKnown
        }
        if text.contains("nonce too low") || text.contains("nonce is too low") || text.contains("old nonce") { return .nonceTooLow }
        if text.contains("nonce too high") || text.contains("nonce gap") { return .nonceTooHigh }
        if text.contains("insufficient funds") || text.contains("insufficient balance") { return .insufficientFunds }
        if text.contains("underpriced") || text.contains("fee too low") || text.contains("less than block base fee")
            || text.contains("max fee per gas less") || text.contains("tip too low") {
            return .underpriced
        }
        if text.contains("invalid sender") || text.contains("invalid signature") { return .invalidSignature }
        if text.contains("chain id") || text.contains("chainid") { return .wrongNetwork }
        return .other
    }
}

/// Junta as respostas de uma transmissao a varios provedores: aceita se pelo menos um
/// aceitou (ou disse que ja conhecia a transacao); se todos recusaram, o motivo do
/// primeiro.
struct BroadcastTally {
    var accepted: [String] = []
    var rejections: [(BroadcastRejection, String)] = []
    /// O ultimo provedor em silencio de verdade (prazo vencido, conexao caida, 5xx, resposta ilegivel): pode ter recebido e
    /// repassado os bytes.
    var lastError: Error?
    /// O ultimo provedor que recusou a conexao antes de processar (429, 403): nao recebeu os bytes. Nao e silencio.
    var notReceived: Error?

    /// O provedor recusou por limite (429) ou bloqueio (403) antes de processar o pedido: os bytes nao passaram por ele.
    static func neverReceived(_ error: Error) -> Bool {
        switch error as? HTTPClient.Failure {
        case .status(429), .status(403): return true
        default: return false
        }
    }

    mutating func add(_ result: Result<String, Error>, provider: Provider) {
        switch result {
        case .success:
            accepted.append(provider.name)
        case .failure(ReaderError.broadcastRejected(.alreadyKnown, _)):
            accepted.append(provider.name)
        case .failure(ReaderError.broadcastRejected(let reason, let code)):
            rejections.append((reason, code))
        case .failure(let error):
            if Self.neverReceived(error) { notReceived = error } else { lastError = error }
        }
    }

    /// `refusalNeedsEveryAnswer`: a recusa so vale como recusa quando nenhum provedor ficou sem responder. Com um recusando e
    /// outro em silencio (fora do ar, prazo vencido), o que ficou em silencio pode ter recebido e repassado os bytes: sai
    /// `BroadcastUnanswered`, com o motivo da recusa, e os motores dizem "nao foi possivel confirmar a transmissao, confira a
    /// Atividade" em vez de "a rede recusou, nada saiu", que afirmava o que ninguem sabia (pentest final de 07/12/2026). Quem
    /// liga: TON, Tron, Polkadot, NEAR, Cardano, Aptos e Sui. A EVM fica como estava: os motores dela reagem ao MOTIVO da
    /// recusa (nonce baixo, ja conhecida, fundos) para decidir o passo seguinte, e la a recusa de um no e a resposta.
    ///
    /// O 429 e o 403 nao sao silencio (revisao de 08/12/2026): o provedor nem processou o pedido. Com um recusando pelo no
    /// e outro em 429, a recusa vale como recusa, com o motivo. So com 429 e 403, sai o erro deles, como antes.
    ///
    /// `everyReason` (so a EVM com `refusalNeedsEveryAnswer`; re-auditoria da ponte de 19/12/2026, info iv): os operadores que
    /// recusaram com motivos diferentes saem como `BroadcastSplitRefusal`, com o motivo de cada um, para quem decide se a recusa
    /// prova que os bytes nao entram (`EVMEngineSupport.provedNotSent`). O resto le o primeiro motivo, como antes
    /// (`EVMEngineSupport.refusal`).
    func receipt(chainID: String, id: String, provisional: String? = nil, refusalNeedsEveryAnswer: Bool = false,
                 everyReason: Bool = false) throws -> BroadcastReceipt {
        if !accepted.isEmpty {
            return BroadcastReceipt(chainID: chainID, id: id, acceptedBy: accepted, provisionalResult: provisional)
        }
        if refusalNeedsEveryAnswer, let (reason, code) = rejections.first, lastError != nil {
            throw BroadcastUnanswered(reason: reason, code: code)
        }
        if everyReason, let (reason, code) = rejections.first, rejections.contains(where: { $0.0 != reason }) {
            throw BroadcastSplitRefusal(reasons: rejections.map(\.0), code: code)
        }
        if let (reason, code) = rejections.first { throw ReaderError.broadcastRejected(reason, code: code) }
        throw lastError ?? notReceived ?? ReaderError.notEnoughProviders(needed: 1, got: 0)
    }
}

/// Um provedor recusou a transmissao e outro ficou em silencio: nao prova que nada saiu. Leva o motivo da recusa para o
/// detalhe da tela ("Um provedor recusou... Outro nao respondeu. Confira a Atividade antes de enviar de novo.").
public struct BroadcastUnanswered: Error, Equatable, Sendable {
    public let reason: BroadcastRejection
    public let code: String
}

/// Todo operador que respondeu recusou, mas por motivos diferentes (`BroadcastTally`, `everyReason`): o motivo de cada um, na
/// ordem em que vieram. So a EVM, e so para a decisao de que nada saiu; o resto le `reasons[0]`, como a recusa de sempre.
public struct BroadcastSplitRefusal: Error, Equatable, Sendable {
    public let reasons: [BroadcastRejection]
    public let code: String
}

// MARK: Limite de taxa dos provedores sem chave

/// Espaca as requisicoes por host e tenta de novo, uma vez, a que voltar 429.
///
/// Os provedores publicos sem chave limitam por IP: a TronGrid passa a recusar acima de
/// ~2 requisicoes por segundo, a toncenter aceita 1 por segundo (conferido em
/// 25/09/2026). O relogio de cada host e um so para o processo inteiro (`HostPacer`),
/// porque o limite e do aparelho, nao de cada leitor. Um 429 nao processou nada, entao
/// repetir e seguro, inclusive na transmissao (os mesmos bytes, docs/seguranca.md §5.1).
struct PacedTransport: ReaderTransport {
    let base: ReaderTransport
    /// Intervalo minimo entre requisicoes, por host. Host fora da lista nao espera.
    let intervals: [String: TimeInterval]
    let retryDelay: TimeInterval

    init(base: ReaderTransport, intervals: [String: TimeInterval], retryDelay: TimeInterval = 1.5) {
        self.base = base
        self.intervals = intervals
        self.retryDelay = retryDelay
    }

    var drawsProviders: Bool { base.drawsProviders }

    func send(_ request: ReaderRequest) async throws -> Data {
        let interval = request.url.host.flatMap { intervals[$0] } ?? 0
        do {
            try await HostPacer.shared.wait(host: request.url.host ?? "", interval: interval)
            return try await base.send(request)
        } catch HTTPClient.Failure.status(429) {
            try await HostPacer.shared.wait(host: request.url.host ?? "", interval: interval, backoff: retryDelay)
            return try await base.send(request)
        }
    }
}

/// O proximo horario livre de cada host, compartilhado por todos os leitores.
actor HostPacer {
    static let shared = HostPacer()

    private var nextSlot: [String: Date] = [:]

    /// Espera a vez do host. `backoff` empurra o relogio do host para frente (depois de
    /// um 429), atrasando tambem as outras requisicoes para ele.
    func wait(host: String, interval: TimeInterval, backoff: TimeInterval = 0) async throws {
        guard interval > 0 || backoff > 0 else { return }
        let now = Date()
        var slot = max(now, nextSlot[host] ?? now)
        if backoff > 0 { slot = max(slot, now.addingTimeInterval(backoff)) }
        nextSlot[host] = slot.addingTimeInterval(interval)
        let wait = slot.timeIntervalSince(now)
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
    }

    /// So para os testes: o proximo horario reservado do host, se algum. Host sem
    /// intervalo nunca reserva, e por isso nunca espera.
    func reservedSlot(host: String) -> Date? { nextSlot[host] }
}
