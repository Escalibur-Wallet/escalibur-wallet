import EscaliburChains
import EscaliburCore
import Foundation

/// Leitura de estado, transmissao e historico de Bitcoin, Litecoin e Dogecoin.
///
/// Provedores, na ordem de preferencia (`UTXOReader.providers(for:)`):
/// - Bitcoin: mempool.space, blockstream.info e mempool.emzy.de, todos Esplora.
/// - Litecoin: litecoinspace.org (Esplora) e Blockbook da Atomic Wallet, que repartem os
///   enderecos; Blockcypher; Bitcore da BitPay; Blockchair por ultimo.
/// - Dogecoin: Bitcore da BitPay e SoChain da Block.io, que repartem os enderecos (11/12/2026,
///   no lugar do Blockbook da Atomic da Dogecoin, fora do ar desde 10/12/2026); Blockcypher e
///   Blockchair por ultimo. A SoChain so le enderecos: nao transmite, nao da taxa, nao entrega
///   a transacao crua nem o status (`UTXOBackend.servesFeesAndBroadcast`).
///
/// O banco de provedores e um por rede para o app inteiro (`sharedPool`): quem recusou
/// por limite (429, 430) fica de fora por minutos em todas as leituras, nao so na que
/// levou a recusa.
///
/// O que o leitor confere, e por que:
/// - enderecos saem da xpub **aqui**; o provedor so ve endereco, um por vez;
/// - cada moeda vem com a transacao anterior inteira, e `UTXOPreviousOutput.verify`
///   prova o valor pelo txid; a saida tem de pagar o script da chave derivada;
/// - taxa de pelo menos duas fontes que nao discordem mais de 3x, cada nivel pelo menor
///   de duas ou pela mediana de tres (`UTXOFeeConsensus`), sob o teto compilado;
/// - transmissao dos mesmos bytes em todos os provedores, com o txid calculado local.
/// O provedor que uma leitura pergunta agora (`UTXOReader.hedged`).
final class ProviderTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ProviderPool.Provider?
    var current: ProviderPool.Provider? { lock.withLock { value } }
    /// Metodo, e nao `set` da propriedade: o `modify` dela chamava malloc no nucleo do Android em Debug.
    func set(_ provider: ProviderPool.Provider?) { lock.withLock { value = provider } }
}

public struct UTXOReader: Sendable {
    public let chain: Chain
    let pool: ProviderPool
    let transport: ChainReaderTransport
    /// Moeda e recebimento "confirmados" so com a prova de que estao num bloco minerado
    /// (`BitcoinSPV`). Ligado no Bitcoin com os provedores do app; os testes que montam
    /// provedores de mentira so ligam quando pedem.
    let provesInclusion: Bool
    /// O limite de `hedgeBenchLatency` deste leitor. So os testes mudam: com a maquina carregada, a segunda resposta de mentira
    /// passava de 1 s e o provedor mudo nao ia para o banco (falha falsa na suite inteira, 11/12/2026).
    var benchLatency: Duration = UTXOReader.hedgeBenchLatency
    /// A espera do `hedge` antes da segunda pergunta (`hedged`), com o provedor da primeira. So os testes trocam
    /// (`$hedgeWait.withValue`): com a suite inteira em paralelo e a maquina carregada, a resposta de mentira de um provedor sao
    /// passava dos 500 ms reais e o endereco ia tambem a um segundo provedor (falha falsa, 17/12/2026). Valor da tarefa, e nao
    /// propriedade: uma propriedade guardada a mais mudava o init que lanca, e o transporte era solto duas vezes (SIGBUS no
    /// `UTXOReader.init`, como em 22/10/2026).
    @TaskLocal static var hedgeWait: (@Sendable (_ hedge: Duration, _ first: ProviderTrace) async throws -> Void)? = nil

    /// Teto de enderecos varridos por cadeia (recebimento ou troco). Uma conta real
    /// nao chega perto; um provedor que diz "usado" para tudo nao prende o app.
    public static let maxAddressesPerBranch: UInt32 = 2_000
    /// Diferenca maxima de altura entre dois provedores (propagacao de bloco).
    static let tipTolerance: UInt32 = 3
    /// Requisicoes simultaneas por leitura.
    static let parallelism = 4

    public init(chain: Chain, transport: ChainReaderTransport? = nil, providers: [ProviderPool.Provider]? = nil) throws {
        guard chain.family == .utxo else { throw ChainReaderError.unsupportedAccount }
        self.chain = chain
        self.provesInclusion = (chain == .bitcoin || chain == .litecoin) && providers == nil
        let chosen = transport ?? PacedChainTransport(base: HTTPReaderTransport(), intervals: Endpoints.utxoPacing)
        self.transport = chosen
        self.pool = providers.map { ProviderPool($0, draws: chosen.drawsProviders) } ?? Self.sharedPool(for: chain, draws: chosen.drawsProviders)
    }

    /// Com a prova de inclusao escolhida por quem chama (os testes de SPV). Sem delegar
    /// para o init de cima: a delegacao num init de struct que lanca soltava o transporte
    /// duas vezes (crash nos testes, 22/10/2026).
    public init(chain: Chain, transport: ChainReaderTransport?, providers: [ProviderPool.Provider]?, provesInclusion: Bool) throws {
        guard chain.family == .utxo else { throw ChainReaderError.unsupportedAccount }
        self.chain = chain
        self.provesInclusion = provesInclusion
        let chosen = transport ?? PacedChainTransport(base: HTTPReaderTransport(), intervals: Endpoints.utxoPacing)
        self.transport = chosen
        self.pool = providers.map { ProviderPool($0, draws: chosen.drawsProviders) } ?? Self.sharedPool(for: chain, draws: chosen.drawsProviders)
    }

    public static func providers(for chain: Chain) -> [ProviderPool.Provider] {
        switch chain.id {
        case Chain.dogecoin.id: return Endpoints.dogecoin
        // Litecoin: litecoinspace e Atomic repartem os enderecos; a Blockcypher separa a Bitcore, que
        // le a Dogecoin na frente (11/12/2026; antes, Bitcore e Atomic trocadas).
        case Chain.litecoin.id:
            return (Endpoints.esplora["litecoin"] ?? []) + Endpoints.litecoinBlockbook + [Endpoints.litecoinExtra[0]]
                + Endpoints.litecoinBitcore + Endpoints.litecoinExtra.dropFirst()
        default: return Endpoints.esplora[chain.id] ?? []
        }
    }

    private final class Pools: @unchecked Sendable {
        let lock = NSLock()
        var byChain: [String: ProviderPool] = [:]
    }
    private static let pools = Pools()

    /// Um banco por rede, para o processo inteiro: o limite dos provedores e por IP.
    static func sharedPool(for chain: Chain, draws: Bool) -> ProviderPool {
        pools.lock.withLock {
            if let existing = pools.byChain[chain.id] { return existing }
            let created = ProviderPool(providers(for: chain), draws: draws)
            pools.byChain[chain.id] = created
            return created
        }
    }

    // MARK: Provedores

    private func client(_ provider: ProviderPool.Provider) -> UTXOProviderClient {
        UTXOProviderClient(provider: provider, transport: transport, chain: chain)
    }

    /// Conta a falha no banco, menos "nao serve esta operacao", que nao e culpa dele.
    private func report(_ provider: ProviderPool.Provider, _ error: Error) async {
        guard !(error is UTXOProviderClient.Unsupported) else { return }
        await pool.reportFailure(provider, error: error)
    }

    /// Tenta os provedores em ordem ate um responder.
    ///
    /// `spread` gira a ordem entre os provedores do topo da lista que aguentam carga
    /// (`sharesAddressLoad`: Esplora, Blockbook, Bitcore): cada um ve so parte dos
    /// enderecos da conta, em vez de um so ver todos, e a cota de cada um rende mais.
    /// Nao substitui no proprio, mas corta o que cada provedor consegue ligar sozinho
    /// (§1.6). `prefer` passa para a frente os provedores que servem melhor a operacao.
    ///
    /// `planned`: a ordem ja calculada (`providerOrder`), no lugar de uma nova. `avoid` sai da ordem (a segunda pergunta do
    /// `hedged`, que nao repete o provedor parado: a primeira ainda espera por ele). `trace` guarda o provedor perguntado
    /// agora, e fica vazio quando a leitura termina.
    private func withProvider<T: Sendable>(
        spread: Int? = nil, prefer: (@Sendable (UTXOBackend) -> Bool)? = nil,
        planned: [ProviderPool.Provider]? = nil, avoid: ProviderPool.Provider? = nil, trace: ProviderTrace? = nil,
        _ operation: @Sendable (UTXOProviderClient) async throws -> T
    ) async throws -> T {
        defer { trace?.set(nil) }
        var providers: [ProviderPool.Provider]
        if let planned { providers = planned } else { providers = await providerOrder(spread: spread, prefer: prefer) }
        if let avoid { providers.removeAll { $0 == avoid } }
        var lastError: Error = HTTPClient.Failure.offline
        for provider in providers {
            // A leitura cancelada (a primeira do `hedged`, que perdeu) nao segue para o proximo provedor: levaria o endereco
            // a um terceiro sem ninguem esperar a resposta.
            try Task.checkCancellation()
            trace?.set(provider)
            do {
                let value = try await operation(client(provider))
                await pool.reportSuccess(provider)
                return value
            } catch {
                await report(provider, error)
                lastError = error
            }
        }
        throw lastError
    }

    /// A ordem de `withProvider`: os disponiveis, `prefer` na frente, girados por `spread`.
    private func providerOrder(spread: Int?, prefer: (@Sendable (UTXOBackend) -> Bool)?) async -> [ProviderPool.Provider] {
        var providers = await pool.available()
        if let prefer {
            providers = providers.filter { prefer(UTXOBackend.of($0)) } + providers.filter { !prefer(UTXOBackend.of($0)) }
        }
        if let spread {
            // Sem nenhum provedor que sirva o `prefer` (Dogecoin: ninguem da o historico com a transacao inteira), a
            // reparticao vale entre todos os que repartem, como na varredura: senao o historico de todo endereco usado ia
            // ao primeiro da lista, e um dono so via a conta inteira (revisao de 11/12/2026). O mesmo indice cai no mesmo
            // provedor na varredura e no historico.
            let preferred = prefer.map { wanted in providers.contains { wanted(UTXOBackend.of($0)) } } ?? false
            let leading = providers.prefix { provider in
                let backend = UTXOBackend.of(provider)
                return backend.sharesAddressLoad && (preferred ? (prefer?(backend) ?? true) : true)
            }.count
            if leading > 1 {
                let shift = spread % leading
                providers = Array(providers[shift..<leading] + providers[..<shift] + providers[leading...])
            }
        }
        return providers
    }

    // MARK: Saldo

    /// Saldo somado dos enderecos, para exibir. Um endereco por consulta, repartidos
    /// entre os provedores como na varredura.
    public func balance(addresses: [String]) async throws -> UInt64 {
        let values = try await ReaderConcurrency.map(Array(addresses.enumerated()), limit: Self.parallelism) { entry in
            try await self.withProvider(spread: entry.offset) { try await $0.balance(entry.element) }
        }
        var total: UInt64 = 0
        for value in values {
            let (sum, overflow) = total.addingReportingOverflow(value)
            guard !overflow else { throw ChainReaderError.malformedResponse(field: "balance") }
            total = sum
        }
        return total
    }

    /// Saldo so do que ja entrou num bloco, lido em dois provedores diferentes, o menor
    /// dos dois. E o do aviso de recebimento (pentest de 14/10/2026, M1): o saldo de
    /// exibicao conta a mempool, e um pagamento com taxa baixa trocado por RBF depois do
    /// aviso devolvia as moedas a quem pagou. Um provedor sozinho tambem nao inventa
    /// recebimento: vale o menor.
    public func confirmedBalance(addresses: [String]) async throws -> UInt64 {
        let providers = await pool.available()
        guard providers.count >= 2 else { throw ChainReaderError.notEnoughSources(needed: 2, got: providers.count) }
        let values = try await ReaderConcurrency.map(Array(addresses.enumerated()), limit: Self.parallelism) { entry in
            try await self.confirmedInTwo(entry.element, providers: providers, start: entry.offset)
        }
        var total: UInt64 = 0
        for value in values {
            let (sum, overflow) = total.addingReportingOverflow(value)
            guard !overflow else { throw ChainReaderError.malformedResponse(field: "balance") }
            total = sum
        }
        return total
    }

    /// O saldo confirmado de cada endereco para o aviso de recebimento, com o menor rastro e sem
    /// aviso falso (revisoes de 23/10/2026).
    ///
    /// - Cada endereco vai sempre ao mesmo provedor (`fixedProvider`), sem contingencia.
    /// - Quando o valor muda em relacao a `previous` do endereco, ou ainda nao ha valor visto (o
    ///   saldo de partida), um provedor de outro dono (`witnessProvider`) le o mesmo endereco, e
    ///   os dois tem de bater exatamente. Se nao batem, ou um falha, o endereco fica com o valor
    ///   anterior (ou sem valor, no saldo de partida). Um provedor sozinho nao inventa
    ///   recebimento, nem baixa o saldo para depois "devolver", nem pega carona num recebimento
    ///   de verdade.
    /// - Um provedor fora do ar cala so os enderecos dele, nao a conta.
    ///
    /// Devolve o valor confirmado de cada endereco que tem um (os sem valor ficam de fora).
    public func receiptBalances(addresses: [String], salt: UInt64, previous: [String: UInt64]) async throws -> [String: UInt64] {
        let providers = Self.receiptProviders(chain: chain, pool.providers)
        guard Set(providers.map(\.operatorName)).count >= 2 else {
            throw ChainReaderError.notEnoughSources(needed: 2, got: Set(providers.map(\.operatorName)).count)
        }
        let live = Set(await pool.available().map(\.baseURL))
        let values = try await ReaderConcurrency.map(addresses, limit: Self.parallelism) { address -> UInt64? in
            let before = previous[address]
            guard let first = try? await self.confirmedReading(address, provider: Self.fixedProvider(address, salt: salt, providers: providers), live: live)
            else { return before }
            if let before, first == before { return first }
            let second = try? await self.confirmedReading(address, provider: Self.witnessProvider(address, salt: salt, providers: providers), live: live)
            return second == first ? first : before
        }
        var out: [String: UInt64] = [:]
        for (address, value) in zip(addresses, values) { if let value { out[address] = value } }
        return out
    }

    /// Quem le os enderecos do aviso: na Litecoin e na Dogecoin, so os donos que nao leem a outra
    /// rede na frente, para a mesma empresa nao receber as duas na mesma rodada.
    static func receiptProviders(chain: Chain, _ providers: [ProviderPool.Provider]) -> [ProviderPool.Provider] {
        let allowed: Set<String>
        switch chain.id {
        case Chain.litecoin.id: allowed = ["litecoinspace", "atomic"]
        case Chain.dogecoin.id: allowed = ["bitcore", "blockcypher"]
        default: return providers
        }
        let kept = providers.filter { allowed.contains($0.operatorName) }
        return Set(kept.map(\.operatorName)).count >= 2 ? kept : providers
    }

    /// O provedor fixo de um endereco nesta instalacao, na lista inteira.
    static func fixedProvider(_ address: String, salt: UInt64, providers: [ProviderPool.Provider]) -> ProviderPool.Provider {
        providers[stableIndex(address, salt: salt, count: providers.count)]
    }

    /// O segundo, de outro dono, fixo tambem.
    static func witnessProvider(_ address: String, salt: UInt64, providers: [ProviderPool.Provider]) -> ProviderPool.Provider {
        let owner = fixedProvider(address, salt: salt, providers: providers).operatorName
        let others = providers.filter { $0.operatorName != owner }
        return others[stableIndex("2|" + address, salt: salt, count: others.count)]
    }

    /// HMAC-SHA256 do endereco com o sal como chave, os 8 primeiros bytes, modulo `count`.
    static func stableIndex(_ address: String, salt: UInt64, count: Int) -> Int {
        let mac = Hash.hmacSHA256(key: withUnsafeBytes(of: salt.littleEndian, Array.init), data: Array(address.utf8))
        let value = mac.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return Int(value % UInt64(max(count, 1)))
    }

    /// O que ja entrou num bloco neste endereco, so deste provedor: fora do ar ou em pausa, erro.
    private func confirmedReading(_ address: String, provider: ProviderPool.Provider, live: Set<URL>) async throws -> UInt64 {
        guard live.contains(provider.baseURL) else { throw ChainReaderError.notEnoughSources(needed: 1, got: 0) }
        do {
            let claims = try await client(provider).unspent(address)
            var sum: UInt64 = 0
            for claim in claims where claim.height != nil {
                let (next, overflow) = sum.addingReportingOverflow(claim.claimedValue)
                guard !overflow else { throw ChainReaderError.malformedResponse(field: "value") }
                sum = next
            }
            await pool.reportSuccess(provider)
            return sum
        } catch {
            await report(provider, error)
            throw error
        }
    }

    private static func sum(_ values: [UInt64]) throws -> UInt64 {
        var total: UInt64 = 0
        for value in values {
            let (next, overflow) = total.addingReportingOverflow(value)
            guard !overflow else { throw ChainReaderError.malformedResponse(field: "balance") }
            total = next
        }
        return total
    }

    /// Dois provedores diferentes, a partir de `start` (espalha a carga entre enderecos);
    /// um que falha da a vez ao seguinte.
    private func confirmedInTwo(_ address: String, providers: [ProviderPool.Provider], start: Int) async throws -> UInt64 {
        var readings: [UInt64] = []
        var lastError: Error = ChainReaderError.notEnoughSources(needed: 2, got: 0)
        for step in 0..<providers.count where readings.count < 2 {
            let provider = providers[(start + step) % providers.count]
            do {
                let claims = try await client(provider).unspent(address)
                var sum: UInt64 = 0
                for claim in claims where claim.height != nil {
                    let (next, overflow) = sum.addingReportingOverflow(claim.claimedValue)
                    guard !overflow else { throw ChainReaderError.malformedResponse(field: "value") }
                    sum = next
                }
                readings.append(sum)
                await pool.reportSuccess(provider)
            } catch {
                await report(provider, error)
                lastError = error
            }
        }
        guard readings.count == 2 else {
            if readings.isEmpty { throw lastError }
            throw ChainReaderError.notEnoughSources(needed: 2, got: readings.count)
        }
        return readings.min() ?? 0
    }

    // MARK: Descoberta

    /// Varre recebimento (cadeia 0) e troco (cadeia 1) ate `gapLimit` enderecos
    /// seguidos sem historico em cada uma (BIP-44). Deriva localmente e consulta um
    /// endereco por vez; a xpub nunca sai do aparelho.
    ///
    /// `knownUsed`: caminhos que o app ja sabe usados (varreduras anteriores). Historico
    /// nao some, entao nao sao consultados de novo.
    ///
    /// `hedge`: como na sonda de uso (`hedged`), o endereco cujo provedor nao respondeu nesse tempo e perguntado tambem ao
    /// seguinte. Medido em 11/12/2026 (conta sorteada, 40 enderecos, 3 rodadas, banco novo em cada): sem ele, 25 a 28 s, com
    /// o mempool.emzy.de respondendo em 2,5 s em media (ate 4,2 s, sem erro, entao sem banco) e cada lote de 4 esperando por
    /// ele (12 enderecos para ele, 14 para cada um dos outros). Com ele, 4,7 a 7,8 s: o emzy perde o primeiro endereco dele
    /// para o seguinte e vai para o banco (`benchSlow`), e os outros dois leem 18 a 21 cada.
    public func discover(
        _ account: UTXOAccount, gapLimit: Int = 20, knownUsed: Set<DerivationPath> = [], hedge: Duration? = UTXOReader.usageProbeHedge
    ) async throws -> UTXODiscovery {
        guard account.chain == chain else { throw ChainReaderError.unsupportedAccount }
        guard (1...100).contains(gapLimit) else { throw ChainReaderError.invalidGapLimit }
        var used: [UTXODerivedAddress] = []
        var scanned: [UTXODerivedAddress] = []
        var firstUnused: [Bool: UTXODerivedAddress] = [:]

        for change in [false, true] {
            var index: UInt32 = 0
            var trailingUnused = 0
            while trailingUnused < gapLimit {
                // Nunca pergunta mais do que falta para fechar o gap.
                let size = min(gapLimit - trailingUnused, Self.parallelism)
                guard index + UInt32(size) <= Self.maxAddressesPerBranch else { throw ChainReaderError.tooManyAddresses }
                let batch = try (0..<size).map { try account.address(change: change, index: index + UInt32($0)) }
                let flags = try await ReaderConcurrency.map(batch, limit: Self.parallelism) { address in
                    if knownUsed.contains(address.path) { return true }
                    return try await self.hasHistory(address.address, spread: Int(address.index), hedge: hedge)
                }
                for (address, isUsed) in zip(batch, flags) {
                    scanned.append(address)
                    if isUsed {
                        used.append(address)
                        trailingUnused = 0
                    } else {
                        trailingUnused += 1
                        if firstUnused[change] == nil { firstUnused[change] = address }
                    }
                }
                index += UInt32(size)
            }
        }
        // O laco so termina com gap cheio, entao as duas cadeias tem um livre.
        guard let nextReceive = firstUnused[false], let nextChange = firstUnused[true] else { throw ChainReaderError.tooManyAddresses }
        return UTXODiscovery(account: account, gapLimit: gapLimit, used: used, scanned: scanned, nextReceive: nextReceive, nextChange: nextChange)
    }

    /// O endereco ja teve alguma transacao, segundo o primeiro provedor que responder.
    public func isUsed(_ address: String) async throws -> Bool {
        try await withProvider { try await $0.transactionCount(address) > 0 }
    }

    /// O endereco nunca recebeu nada, segundo dois provedores diferentes: basta um ver
    /// historico para contar como usado. Serve ao troco, que a varredura achou livre com
    /// um provedor so por endereco (auditoria 2, B6): um provedor que esconde o historico
    /// faria o troco cair num endereco ja usado, e isso liga os pagamentos na cadeia.
    public func isUnused(_ address: String) async throws -> Bool {
        var answers = [UInt64]()
        for provider in await pool.available() where answers.count < 2 {
            do {
                answers.append(try await client(provider).transactionCount(address))
                await pool.reportSuccess(provider)
            } catch {
                await report(provider, error)
            }
        }
        guard answers.count == 2 else { throw ChainReaderError.notEnoughSources(needed: 2, got: answers.count) }
        return answers.allSatisfy { $0 == 0 }
    }

    // MARK: Busca de uso

    /// Consultas simultaneas da sonda de uso (`usageProbe`), por rede. Medido em 10/12/2026 (carteira sorteada, 21
    /// enderecos, com o `hedge`): Bitcoin 7,7 s com 4, 4,1 s com 8, 2,3 s com 12 e 2,3 s com 16; mempool.space e
    /// blockstream.info sem nenhum 429 ate 16, e o mempool.emzy.de recusando (429) ou estourando o timeout em qualquer um,
    /// ate com 4. Doze: o tempo de 16 com menos rajada. Litecoin (1,6 a 2,3 s) e Dogecoin (4,0 a 5,0 s) nao ganham nada
    /// acima de 4: o Bitcore e o Atomic tem intervalo minimo por pedido (`Endpoints.utxoPacing`), e na Dogecoin cada vaga
    /// a mais so levava mais pedidos a Blockcypher, que recusava com 429 (4 com 4 por vez, 16 com 16).
    public static func usageProbeParallelism(for chain: Chain) -> Int {
        chain == .bitcoin ? 12 : 4
    }

    /// A conta ja teve movimento? So para a busca de uso da carteira com passphrase (`UsageCheck`): a Atividade e o envio
    /// continuam com a varredura inteira (`discover`), que le no minimo 40 enderecos, 4 por vez, e segurava a busca de uso
    /// ate o prazo dela (10/12/2026: 14 a mais de 20 s no Bitcoin).
    ///
    /// Quais enderecos provam "nunca usada": o recebimento de 0 a `gapLimit - 1` e o troco 0.
    /// - O troco so recebe num gasto da propria carteira, e o gasto pede um recebimento antes. Numa carteira que respeita o
    ///   gap limit (nunca entrega `gapLimit` enderecos de recebimento seguidos sem uso), o primeiro recebimento cai entre 0 e
    ///   `gapLimit - 1`: com todos esses sem historico, nao houve recebimento, nem gasto, nem troco.
    /// - O troco 0 cobre a carteira que nao respeitou o gap (recebeu alem do 19 e gastou): o troco sai em ordem, e o primeiro
    ///   troco de qualquer carteira BIP-44 e o 0. A varredura inteira so via esse caso pelo troco, e via pelo 0 tambem.
    /// - Fica de fora o que nenhuma regra cobre: alguem que recebeu num endereco de troco alto, copiado a mao, sem nunca usar
    ///   o recebimento nem o troco 0. Outros caminhos (BIP-44/49/86 no Bitcoin, de outra carteira com a mesma frase) a
    ///   varredura inteira tambem nao le.
    ///
    /// Le `parallelism` enderecos por vez (sem ele, `usageProbeParallelism`), repartidos entre os provedores como a varredura, e para no primeiro com historico
    /// (confirmado ou na mempool): devolve `true`. `false` so com todos lidos sem falha. Um endereco que falhou em todos os
    /// provedores lanca o erro e para o resto: a rede sai nao lida, nunca vazia.
    ///
    /// `hedge`: o endereco cujo provedor nao respondeu nesse tempo e perguntado tambem ao provedor seguinte, e vale a
    /// primeira resposta. Medido em 10/12/2026: o mempool.emzy.de, um dos tres do Bitcoin, ora demorava os 10 s do timeout,
    /// ora recusava com 429, e o endereco que caia nele segurava a sonda inteira em 11 a 21 s; os outros respondem em menos
    /// de 1 s. So o endereco atrasado vai a um segundo provedor: nenhum provedor passa a ver a conta inteira.
    public func usageProbe(
        _ account: UTXOAccount, gapLimit: Int = 20, parallelism: Int? = nil, hedge: Duration? = UTXOReader.usageProbeHedge
    ) async throws -> Bool {
        guard account.chain == chain else { throw ChainReaderError.unsupportedAccount }
        guard (1...100).contains(gapLimit) else { throw ChainReaderError.invalidGapLimit }
        let receive = try (0..<UInt32(gapLimit)).map { try account.address(change: false, index: $0).address }
        // Os de uso mais provavel primeiro: o recebimento 0 e o troco 0.
        let addresses = [receive[0], try account.address(change: true, index: 0).address] + receive.dropFirst()
        return try await anyUsed(addresses, parallelism: parallelism ?? Self.usageProbeParallelism(for: chain), hedge: hedge)
    }

    /// A sonda da carteira de observacao: so o endereco observado.
    public func usageProbe(address: String, hedge: Duration? = UTXOReader.usageProbeHedge) async throws -> Bool {
        try await anyUsed([address], parallelism: 1, hedge: hedge)
    }

    /// Quanto a sonda espera um provedor antes de perguntar o mesmo endereco ao seguinte.
    public static let usageProbeHedge: Duration = .seconds(2)

    /// Algum dos enderecos tem historico? `parallelism` por vez, na ordem; para no primeiro com historico e na primeira falha.
    func anyUsed(_ addresses: [String], parallelism: Int, hedge: Duration?) async throws -> Bool {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            var next = 0
            func launch() {
                let index = next
                let address = addresses[index]
                next += 1
                group.addTask { try await self.hasHistory(address, spread: index, hedge: hedge) }
            }
            while next < min(max(1, parallelism), addresses.count) { launch() }
            // A primeira falha sai daqui pelo `try`, e o grupo cancela o resto.
            while let used = try await group.next() {
                if used {
                    group.cancelAll()
                    return true
                }
                if next < addresses.count { launch() }
            }
            return false
        }
    }

    /// Um endereco da sonda e da varredura: ja teve alguma transacao (`hedged`)?
    private func hasHistory(_ address: String, spread: Int, hedge: Duration?) async throws -> Bool {
        try await hedged(spread: spread, hedge: hedge) { try await $0.transactionCount(address) > 0 }
    }

    /// Uma leitura de um endereco no provedor da vez (`withProvider(spread:)`) e, passado `hedge` sem resposta, tambem no
    /// seguinte da mesma ordem, sem o provedor parado. Vale a primeira resposta; so falha quando as duas falham (cada uma ja
    /// tenta os outros provedores antes de desistir). Sem `hedge`, so a primeira.
    ///
    /// So para o que o app nao gasta: se o endereco ja teve transacao e o historico dele, onde hoje um provedor so ja decide
    /// (o primeiro que responde). Saldo e moedas nao passam por aqui: a regra de fontes deles fica a de sempre.
    ///
    /// Privacidade: so o endereco atrasado vai a um segundo provedor, um so (o seguinte da ordem dele, que e o que a
    /// contingencia ja usaria se o primeiro falhasse). Quando a segunda resposta vence, rapida (`hedgeBenchLatency`), o
    /// provedor parado leva a falha (`benchSlow`), e os enderecos seguintes deixam de passar por ele: senao cada endereco
    /// dele pagava o `hedge` e ia a dois provedores. A primeira pergunta, cancelada, nao conta (`ProviderPool.reportFailure`).
    func hedged<T: Sendable>(
        spread: Int, prefer: (@Sendable (UTXOBackend) -> Bool)? = nil, hedge: Duration?,
        _ operation: @escaping @Sendable (UTXOProviderClient) async throws -> T
    ) async throws -> T {
        guard let hedge else { return try await withProvider(spread: spread, prefer: prefer, operation) }
        // A ordem da primeira pergunta sai antes das duas: se ela ainda nem comecou quando o `hedge` vence (aparelho ocupado),
        // a segunda sabe qual e o primeiro dela e nao vai ao mesmo provedor.
        let planned = await providerOrder(spread: spread, prefer: prefer)
        let first = ProviderTrace()
        return try await withThrowingTaskGroup(of: (second: Bool, stuck: ProviderPool.Provider?, fast: Bool, value: T).self) { group in
            group.addTask { (false, nil, false, try await self.withProvider(planned: planned, trace: first, operation)) }
            group.addTask {
                if let wait = Self.hedgeWait { try await wait(hedge, first) } else { try await Task.sleep(for: hedge) }
                let stuck = first.current ?? planned.first
                let start = ContinuousClock.now
                let value = try await self.withProvider(spread: spread, prefer: prefer, avoid: stuck, operation)
                return (true, stuck, ContinuousClock.now - start < benchLatency, value)
            }
            var failure: Error?
            while true {
                do {
                    guard let answer = try await group.next() else { break }
                    // Antes de cancelar: a primeira, cancelada, esvazia o `first`.
                    var slow: ProviderPool.Provider?
                    if answer.second, answer.fast, let stuck = answer.stuck, stuck == first.current { slow = stuck }
                    group.cancelAll()
                    if let slow { await benchSlow(slow) }
                    return answer.value
                } catch {
                    failure = failure ?? error
                }
            }
            throw failure ?? CancellationError()
        }
    }

    /// A segunda pergunta do `hedged` que responde em menos disto mostra que a rede do aparelho esta boa e o provedor parado
    /// e que atrasa. Numa rede lenta para todos, as duas passam disto e ninguem vai para o banco.
    static let hedgeBenchLatency: Duration = .seconds(1)

    /// O provedor que perdeu para a segunda pergunta do `hedged` sai como num timeout (`ProviderPool.benchTime`) quando
    /// sobram ao menos dois donos que repartem os enderecos (Bitcoin): a reparticao continua entre eles. Com menos (Litecoin,
    /// Dogecoin), conta so como uma falha (tres seguidas tiram por 60 s): um endereco pesado e lento uma vez nao manda a
    /// conta inteira a um provedor so, e o que atrasa sempre sai do mesmo jeito.
    private func benchSlow(_ provider: ProviderPool.Provider) async {
        await pool.benchSlow(provider, keeping: 2, eligible: { UTXOBackend.of($0).sharesAddressLoad })
    }

    // MARK: Moedas

    /// As moedas nao gastas dos enderecos, cada uma com a transacao anterior inteira.
    ///
    /// Para cada moeda: baixa `/tx/{txid}/hex`, confere o txid (`UTXOPreviousOutput.verify`),
    /// confere que a saida paga o script da chave derivada localmente e que o valor
    /// anunciado e o da saida. O que nao fecha vai para `rejected`, com o motivo.
    ///
    /// Poeira de desconhecidos (centenas de moedas minusculas mandadas por robos) nao
    /// pode travar o envio: moeda que vale menos que `minimumValue` nao e baixada, e so
    /// as `maxCoins` maiores sao conferidas. As duas ficam em `rejected` com o motivo.
    /// O valor que decide aqui e o anunciado pelo provedor; um provedor que mente para
    /// baixo so tira uma moeda desta leitura, e um que mente para cima cai na conferencia.
    public func coins(
        for addresses: [UTXODerivedAddress], minimumValue: UInt64 = 0, maxCoins: Int = UTXOReader.maxCoinsVerified
    ) async throws -> UTXOCoinReading {
        let tip = try await tipHeight()
        let everything = try await ReaderConcurrency.map(addresses, limit: Self.parallelism) { address in
            (address, try await self.withProvider(spread: Int(address.index)) { try await $0.unspent(address.address) })
        }
        let (listed, skipped) = Self.selectClaims(everything, minimumValue: minimumValue, maxCoins: maxCoins)

        var txids: [UTXOTxID] = []
        var seenTx = Set<UTXOTxID>()
        for (_, claims) in listed {
            for claim in claims where seenTx.insert(claim.outpoint.txid).inserted { txids.append(claim.outpoint.txid) }
        }
        let raws = try await ReaderConcurrency.map(txids, limit: Self.parallelism) { txid in
            (txid, await self.previousTransaction(txid))
        }
        let rawByTx = Dictionary(raws.map { ($0.0, $0.1) }, uniquingKeysWith: { first, _ in first })

        var coins: [UTXOCoin] = []
        var rejected: [UTXORejectedCoin] = skipped
        var values: [UTXOOutpoint: UInt64] = [:]
        var seenCoin = Set<UTXOOutpoint>()
        for (address, claims) in listed {
            for claim in claims where seenCoin.insert(claim.outpoint).inserted {
                guard let raw = rawByTx[claim.outpoint.txid] ?? nil else {
                    rejected.append(UTXORejectedCoin(outpoint: claim.outpoint, reason: .previousTransactionUnavailable))
                    continue
                }
                let output: UTXOTxOut
                do {
                    output = try UTXOPreviousOutput.verify(previousTransaction: raw, outpoint: claim.outpoint)
                } catch let error as UTXOPlanError {
                    rejected.append(UTXORejectedCoin(outpoint: claim.outpoint, reason: Self.reason(error)))
                    continue
                }
                guard output.scriptPubKey == address.scriptPubKey else {
                    rejected.append(UTXORejectedCoin(outpoint: claim.outpoint, reason: .notOurScript))
                    continue
                }
                guard output.value == claim.claimedValue else {
                    rejected.append(UTXORejectedCoin(outpoint: claim.outpoint, reason: .claimedValueMismatch))
                    continue
                }
                let confirmations: UInt32 = claim.height.map { tip >= $0 ? tip - $0 + 1 : 1 } ?? 0
                coins.append(UTXOCoin(
                    outpoint: claim.outpoint, previousTransaction: raw, confirmations: confirmations,
                    path: address.path, publicKey: address.publicKey
                ))
                values[claim.outpoint] = output.value
            }
        }
        guard provesInclusion else { return UTXOCoinReading(coins: coins, rejected: rejected, tipHeight: tip, values: values) }
        // Confirmada so com a prova de que a transacao esta num bloco minerado. A que nao
        // prova sai do envio como nao conferida; a da mempool nao tem o que provar.
        var proven = Set<UTXOTxID>()
        let confirmedTxids = Array(Set(coins.filter { $0.confirmations > 0 }.map(\.outpoint.txid)))
        let results = try await ReaderConcurrency.map(confirmedTxids, limit: 2) { txid in
            (txid, await self.provenOrUnavailable(txid, tip: tip))
        }
        for (txid, ok) in results where ok { proven.insert(txid) }
        var kept: [UTXOCoin] = []
        for coin in coins {
            if coin.confirmations == 0 || proven.contains(coin.outpoint.txid) {
                kept.append(coin)
            } else {
                rejected.append(UTXORejectedCoin(outpoint: coin.outpoint, reason: .notProvenInBlock))
                values[coin.outpoint] = nil
            }
        }
        return UTXOCoinReading(coins: kept, rejected: rejected, tipHeight: tip, values: values)
    }

    /// Provada, ou sem prova possivel agora numa rede de um provedor de prova so (Litecoin):
    /// la, sem o litecoinspace, vale o consenso de antes em vez de travar o envio. Prova que
    /// chega e nao fecha e sempre recusa. No Bitcoin, com tres provedores de prova, nao ha
    /// esse recuo.
    func provenOrUnavailable(_ txid: UTXOTxID, tip: UInt32) async -> Bool {
        switch await proofOutcome(txid, tip: tip) {
        case .proven: return true
        case .unavailable: return chain == .litecoin
        case .refused: return false
        }
    }

    enum ProofOutcome { case proven, unavailable, refused }

    func proofOutcome(_ txid: UTXOTxID, tip: UInt32) async -> ProofOutcome {
        do {
            try await proveInclusion(txid, tip: tip)
            return .proven
        } catch BitcoinSPV.Failure.unavailable {
            return .unavailable
        } catch {
            return .refused
        }
    }

    /// Prova por SPV que `txid` entrou no bloco que o provedor diz, com ate
    /// `BitcoinSPV.depth` cabecalhos encadeados e com trabalho real (o do bloco e os
    /// seguintes, ate o topo). Um provedor de outro dono, quando responde, tem de dizer o
    /// mesmo bloco naquela altura.
    func proveInclusion(_ txid: UTXOTxID, tip: UInt32) async throws {
        let esplora = await pool.available().filter { if case .esplora = UTXOBackend.of($0) { return true } else { return false } }
        var found: (proof: EsploraMerkleProof, source: ProviderPool.Provider)?
        for provider in esplora where found == nil {
            do {
                found = (try await client(provider).merkleProof(txid), provider)
            } catch {
                await report(provider, error)
            }
        }
        guard let (proof, source) = found else { throw BitcoinSPV.Failure.unavailable }
        let branch = try proof.merkle.map { try BitcoinSPV.internalHash(hex: $0) }
        let height = proof.blockHeight
        // Nada acima do topo: a testemunha honesta nao conhece a altura e responderia erro, e um
        // cabecalho falso no piso passaria sozinho (revisao de 23/10/2026).
        guard height <= tip else { throw BitcoinSPV.Failure.brokenChain }
        let last = min(height + BitcoinSPV.depth - 1, max(tip, height))

        var headers: [BitcoinSPV.Header] = []
        for current in height...last {
            let header: BitcoinSPV.Header
            if let known = await BitcoinHeaderCache.shared.header(chain, at: current) {
                header = known
            } else {
                let fetched = try await client(source).blockHeader(try await client(source).blockHash(atHeight: current))
                guard BitcoinSPV.hasWork(fetched, chain: chain) else { throw BitcoinSPV.Failure.weakWork }
                header = fetched
            }
            if let previous = headers.last { guard header.previous == previous.hash else { throw BitcoinSPV.Failure.brokenChain } }
            headers.append(header)
        }
        guard let block = headers.first,
              try BitcoinSPV.merkleRoot(txid: txid, branch: branch, position: proof.pos) == block.merkleRoot
        else { throw BitcoinSPV.Failure.notInBlock }

        // Um segundo dono tem de ver o mesmo bloco nesta altura (Esplora ou Blockbook: na Litecoin
        // o outro dono e o Blockbook). Sem nenhum respondendo, nao ha prova (`unavailable`), nunca
        // sucesso: um cabecalho falso no piso nao passa sozinho (revisao de 23/10/2026).
        let witnesses = await pool.available().filter {
            switch UTXOBackend.of($0) { case .esplora, .blockbook: return true; default: return false }
        }
        var witnessed = false
        for provider in witnesses where provider.operatorName != source.operatorName {
            let other: [UInt8]
            do {
                other = try await client(provider).blockHash(atHeight: height)
            } catch {
                await report(provider, error)
                continue
            }
            guard other == block.hash else { throw BitcoinSPV.Failure.providersDisagree }
            witnessed = true
            break
        }
        guard witnessed else { throw BitcoinSPV.Failure.unavailable }
        for (offset, header) in headers.enumerated() { await BitcoinHeaderCache.shared.store(header, chain, at: height + UInt32(offset)) }
    }

    /// Teto de moedas conferidas numa leitura. Cada uma custa uma transacao anterior
    /// baixada; 200 cobre qualquer carteira de uso pessoal e ainda termina em segundos.
    public static let maxCoinsVerified = 200

    /// Separa o que vale conferir: acima do minimo, as maiores primeiro, ate o teto.
    static func selectClaims(
        _ listed: [(UTXODerivedAddress, [UTXOUnspentClaim])], minimumValue: UInt64, maxCoins: Int
    ) -> (kept: [(UTXODerivedAddress, [UTXOUnspentClaim])], skipped: [UTXORejectedCoin]) {
        var skipped: [UTXORejectedCoin] = []
        var candidates: [(address: Int, claim: UTXOUnspentClaim)] = []
        for (position, entry) in listed.enumerated() {
            for claim in entry.1 {
                if claim.claimedValue < minimumValue {
                    skipped.append(UTXORejectedCoin(outpoint: claim.outpoint, reason: .uneconomic))
                } else {
                    candidates.append((position, claim))
                }
            }
        }
        candidates.sort { $0.claim.claimedValue > $1.claim.claimedValue }
        for extra in candidates.dropFirst(maxCoins) {
            skipped.append(UTXORejectedCoin(outpoint: extra.claim.outpoint, reason: .overLimit))
        }
        var kept = listed.map { ($0.0, [UTXOUnspentClaim]()) }
        for chosen in candidates.prefix(maxCoins) { kept[chosen.address].1.append(chosen.claim) }
        return (kept, skipped)
    }

    /// A transacao anterior de um provedor cujo txid bate. Se nenhum entregar uma que
    /// bata, devolve a que veio (para a conferencia recusar com o motivo certo).
    private func previousTransaction(_ txid: UTXOTxID) async -> [UInt8]? {
        var fallback: [UInt8]?
        for provider in await pool.available() where UTXOBackend.of(provider).servesRawTransactions {
            let raw: [UInt8]
            do {
                raw = try await client(provider).rawTransaction(txid)
            } catch {
                await report(provider, error)
                continue
            }
            if (try? UTXOTransaction(parsing: raw))?.txid == txid {
                await pool.reportSuccess(provider)
                return raw
            }
            await pool.reportFailure(provider)
            fallback = fallback ?? raw
        }
        return fallback
    }

    static func reason(_ error: UTXOPlanError) -> UTXORejectedCoin.Reason {
        switch error {
        case .previousTransactionMismatch: return .previousTransactionMismatch
        case .outputIndexOutOfRange: return .outputIndexOutOfRange
        default: return .previousTransactionMalformed
        }
    }

    // MARK: Rede

    /// Altura do ultimo bloco. Pergunta aos tres primeiros disponiveis (e aos outros so
    /// se nenhum responder, para nao gastar a cota curta de Blockcypher e Blockchair);
    /// se mais de um responder, tem de estar a ate 3 blocos um do outro, e vale a
    /// menor: nLockTime acima da altura real deixaria a transacao presa ate la.
    public func tipHeight() async throws -> UInt32 {
        let providers = await pool.available()
        var answers: [UInt32] = []
        for group in [Array(providers.prefix(3)), Array(providers.dropFirst(3))] where answers.isEmpty && !group.isEmpty {
            answers = try await ReaderConcurrency.map(group, limit: Self.parallelism) { provider -> UInt32? in
                do {
                    let height = try await self.client(provider).tipHeight()
                    await self.pool.reportSuccess(provider)
                    return height
                } catch {
                    await self.report(provider, error)
                    return nil
                }
            }.compactMap { $0 }
        }
        guard let low = answers.min(), let high = answers.max() else { throw HTTPClient.Failure.offline }
        guard high - low <= Self.tipTolerance else { throw ChainReaderError.providersDisagree }
        return low
    }

    /// Taxa em tres niveis pela regra de `UTXOFeeConsensus`, com o piso da rede.
    ///
    /// Fontes: Bitcoin, `/v1/fees/precise` do mempool.space e do emzy e `/fee-estimates`
    /// da Blockstream; Litecoin, o `estimatesmartfee` do no do Blockbook e do Bitcore,
    /// `/v1/fees/precise` do litecoinspace, o `high/medium/low_fee_per_kb` da Blockcypher
    /// e o sugerido da Blockchair; Dogecoin, Blockbook, Bitcore, Blockcypher e Blockchair.
    /// Exige duas que nao discordem mais de 3x; com duas, cada nivel e o menor delas, e
    /// com tres ou mais, a mediana. O teto e compilado (`UTXORules`).
    ///
    /// Pergunta na ordem de preferencia ate juntar `feeQuorum` respostas: as primeiras
    /// fontes da lista respondem e as do fim (cota curta) so entram no lugar de quem
    /// falhou. No Dogecoin o quorum e dois: o no estima perto de 0,5 DOGE/kB, enquanto
    /// Blockcypher e Blockchair cotam 2 e 5; juntar as quatro faria a regra dos 3x
    /// recusar sempre.
    public func feeLevels() async throws -> UTXOFeeLevels {
        // A taxa nao leva endereco: as fontes completas primeiro, fora da ordem que separa as
        // familias na leitura dos enderecos.
        // A SoChain fica de fora: a taxa dela nao e a do no (`servesFeesAndBroadcast`).
        let providers = Self.completeFirst(await pool.available()).filter { UTXOBackend.of($0).servesFeesAndBroadcast }
        let quorum = Self.feeQuorum(for: chain)
        var quotes: [UTXOFeeQuote] = []
        var next = 0
        while quotes.count < quorum, next < providers.count {
            let batch = Array(providers[next..<min(providers.count, next + quorum - quotes.count)])
            next += batch.count
            quotes += try await ReaderConcurrency.map(batch, limit: Self.parallelism) { provider -> UTXOFeeQuote? in
                do {
                    let quote = try await self.client(provider).fees()
                    await self.pool.reportSuccess(provider)
                    return quote
                } catch {
                    await self.report(provider, error)
                    return nil
                }
            }.compactMap { $0 }
        }
        guard quotes.count >= 2 else { throw ChainReaderError.notEnoughSources(needed: 2, got: quotes.count) }
        return try Self.combine(quotes, rules: UTXORules.for(chain))
    }

    /// Esplora, Blockbook e Bitcore antes da Blockcypher e da Blockchair, que cortam por IP e
    /// respondem incompleto. A ordem da lista separa as familias de redes so na leitura dos
    /// enderecos. A taxa nao leva nada da carteira; o status leva um txid, que na cadeia aponta os
    /// enderecos da transacao, e e consultado so para acompanhar um envio ou um recebimento.
    static func completeFirst(_ providers: [ProviderPool.Provider]) -> [ProviderPool.Provider] {
        providers.filter { UTXOBackend.of($0).sharesAddressLoad } + providers.filter { !UTXOBackend.of($0).sharesAddressLoad }
    }

    /// Quantas fontes de taxa a leitura junta. Bitcoin e Litecoin, tres (a mediana);
    /// Dogecoin, duas (ver `feeLevels`).
    static func feeQuorum(for chain: Chain) -> Int {
        chain.id == Chain.dogecoin.id ? 2 : 3
    }

    static func combine(_ quotes: [UTXOFeeQuote], rules: UTXORules) throws -> UTXOFeeLevels {
        do {
            try UTXOFeeConsensus.check(quotes.map(\.fastest), rules: rules)
        } catch UTXOPlanError.feeEstimatesDisagree {
            throw ChainReaderError.providersDisagree
        }
        // Fonte de numero unico vale o mesmo numero em todos os niveis.
        let levels = quotes.map { $0.levels ?? ($0.fastest, $0.fastest, $0.fastest) }
        let minimum = rules.minimumFeeRate
        let slow = max(UTXOFeeConsensus.level(levels.map(\.slow)) ?? minimum, minimum)
        let normal = max(UTXOFeeConsensus.level(levels.map(\.normal)) ?? slow, slow)
        let fast = max(UTXOFeeConsensus.level(levels.map(\.fast)) ?? normal, normal)
        return UTXOFeeLevels(slow: slow, normal: normal, fast: fast, estimates: quotes.map(\.fastest), sources: quotes.map(\.source))
    }

    /// Moedas, taxas, altura e troco: o que `UTXOPlanner.planSend` pede.
    public func spendState(_ discovery: UTXODiscovery) async throws -> UTXOSpendState {
        guard discovery.account.chain == chain else { throw ChainReaderError.unsupportedAccount }
        // A taxa vem antes: e ela que diz o que e poeira agora (moeda que nao paga a
        // propria entrada na taxa rapida).
        let levels = try await feeLevels()
        let minimum = levels.fast.fee(weight: discovery.account.kind.inputWeight)
        let coins = try await coins(for: discovery.used, minimumValue: minimum)
        return UTXOSpendState(
            network: UTXONetworkState(
                coins: coins.coins, feeEstimates: levels.estimates, tipHeight: coins.tipHeight,
                skipped: coins.rejected.map { UTXOSkippedCoin(outpoint: $0.outpoint, reason: $0.reason.skipped) }
            ),
            change: discovery.changeAddress, fees: levels, rejected: coins.rejected
        )
    }

    // MARK: Transmissao

    /// Transmite os **mesmos bytes** em todos os provedores (pelo menos dois).
    ///
    /// Antes, confere que a transacao assinada fecha: rede certa, hex igual aos bytes,
    /// bytes canonicos e txid calculado deles igual ao `id`. O txid que cada provedor
    /// devolve tem de ser esse; provedor que devolve outro conta como recusa.
    public func broadcast(_ signed: SignedTransaction) async throws -> UTXOBroadcastReceipt {
        guard signed.chainID == chain.id, Hex.encode(signed.raw) == signed.encoded,
              let tx = try? UTXOTransaction(parsing: signed.raw), tx.serialized() == signed.raw,
              tx.txid.hex == signed.id
        else { throw ChainReaderError.signedTransactionInconsistent }
        // A SoChain v3 nao transmite: nem entra na lista, nem conta como recusa.
        let providers = pool.providers.filter { UTXOBackend.of($0).servesFeesAndBroadcast }
        guard providers.count >= 2 else { throw ChainReaderError.notEnoughSources(needed: 2, got: providers.count) }
        let hex = signed.encoded
        let results = try await ReaderConcurrency.map(providers, limit: providers.count) { provider in
            (provider, (try? await self.client(provider).broadcast(hex: hex))?.lowercased() == signed.id)
        }
        var accepted: [String] = []
        var refused: [String] = []
        for (provider, ok) in results {
            if ok {
                accepted.append(provider.name)
                await pool.reportSuccess(provider)
            } else {
                refused.append(provider.name)
            }
        }
        if !accepted.isEmpty {
            return UTXOBroadcastReceipt(txid: signed.id, acceptedBy: accepted, rejectedBy: refused)
        }
        // Nenhum aceite nao quer dizer que a transacao nao saiu: o "Transmitir de novo" de uma que ja saiu recebe
        // "ja esta na fila" ou "ja esta num bloco", e o tempo esgotado tambem cai aqui. Dizer "a rede recusou" disso
        // soltava a conta pelo registro dos envios sem resposta, e um envio novo com outras moedas pagava duas vezes
        // (revisao de 23/11/2026). Quem conhece a transacao pela pergunta propria (`knows`) conta como aceite: um so
        // basta, a mesma regra do aceite acima, e o acompanhamento depois e o do `status`, com a prova de bloco.
        let knowers = (try? await knownBy(txid: signed.id))?.knowing ?? []
        guard !knowers.isEmpty else { throw ChainReaderError.broadcastRejected }
        return UTXOBroadcastReceipt(txid: signed.id, acceptedBy: knowers, rejectedBy: refused.filter { !knowers.contains($0) })
    }

    /// Onde a transacao esta, na opiniao de dois provedores de donos diferentes quando ha dois
    /// (`ChainTransactionStatus.combine`): confirmada so se os dois confirmam.
    ///
    /// "Confirmado" pede mais (revisao de 23/10/2026): recebimento confirmado por provedor
    /// mentiroso e golpe comum em negociacao P2P. Onde ha prova de bloco (Bitcoin, Litecoin), so
    /// com a prova, e sem o topo da cadeia conhecido fica pendente. Sem prova possivel agora na
    /// Litecoin, ou numa rede sem prova (Dogecoin), so com a resposta de dois donos.
    public func status(txid: String) async throws -> ChainTransactionStatus {
        guard let id = UTXOTxID(hex: txid.lowercased()) else { throw ChainReaderError.signedTransactionInconsistent }
        let tip = try? await tipHeight()
        var answers: [ChainTransactionStatus] = []
        var owners = Set<String>()
        // Primeiro os que tem a transacao inteira (Esplora, Blockbook, Bitcore): a Blockcypher e a
        // Blockchair cortam por IP e respondem incompleto, e a resposta de dois donos tem de vir dos
        // que acompanham a cadeia.
        for provider in Self.completeFirst(await pool.available()) where answers.count < 2 && !owners.contains(provider.operatorName) {
            do {
                answers.append(try await client(provider).status(id, tip: tip))
                owners.insert(provider.operatorName)
                await pool.reportSuccess(provider)
            } catch {
                await report(provider, error)
            }
        }
        guard let first = answers.first else { throw HTTPClient.Failure.offline }
        let combined = answers.count == 2 ? try ChainTransactionStatus.combine(first, answers[1]) : first
        guard case .confirmed = combined else { return combined }
        guard provesInclusion else { return answers.count == 2 ? combined : .pending }
        guard let tip else { return .pending }
        switch await proofOutcome(id, tip: tip) {
        case .proven: return combined
        case .unavailable: return chain == .litecoin && answers.count == 2 ? combined : .pending
        case .refused: return .pending
        }
    }

    /// Para o registro dos envios sem resposta: quantos donos diferentes responderam (ate dois, na mesma ordem do `status`) e
    /// quantos conhecem a transacao, na fila ou num bloco. O `status` deixa um so decidir quando os outros falham; "a rede
    /// nao conhece" precisa dos dois. "Conhece" pela pergunta propria de cada provedor (`knows`): o `status` do Esplora diz
    /// "pendente" tambem de um id que ele nunca viu.
    public func knowledge(txid: String) async throws -> (answered: Int, knowing: Int) {
        let said = try await knownBy(txid: txid)
        return (said.answered, said.knowing.count)
    }

    /// O mesmo que `knowledge`, com o nome de quem conhece: o recibo da transmissao que nenhum provedor aceitou (`broadcast`).
    private func knownBy(txid: String) async throws -> (answered: Int, knowing: [String]) {
        guard let id = UTXOTxID(hex: txid.lowercased()) else { throw ChainReaderError.signedTransactionInconsistent }
        let tip = try? await tipHeight()
        var answered = 0
        var knowing: [String] = []
        var owners = Set<String>()
        for provider in Self.completeFirst(await pool.available()) where answered < 2 && !owners.contains(provider.operatorName) {
            do {
                let known = try await client(provider).knows(id, tip: tip)
                owners.insert(provider.operatorName)
                answered += 1
                if known { knowing.append(provider.name) }
                await pool.reportSuccess(provider)
            } catch {
                await report(provider, error)
            }
        }
        return (answered, knowing)
    }

    // MARK: Historico

    /// As ultimas transacoes da conta, com o efeito liquido na carteira.
    ///
    /// Consulta o historico de cada endereco usado e junta por txid. No Esplora a
    /// transacao vem inteira, e "nosso" e qualquer script da janela varrida: o efeito
    /// e o que entrou nos nossos scripts menos o que saiu deles. No Blockcypher e no
    /// Blockchair so ha o efeito por endereco, somado.
    ///
    /// Recebimento de ate `protectionThreshold` (1.000 sat no Bitcoin, o dust no
    /// Dogecoin) de quem a carteira nunca pagou sai marcado como poeira.
    /// `knownCounterparties`: enderecos para os quais o dono ja enviou (catalogo).
    /// `hedge`: o da varredura (`hedged`); o historico so aparece na tela, nao entra em transacao.
    public func history(
        _ discovery: UTXODiscovery, limit: Int = 30, knownCounterparties: Set<String> = [], hedge: Duration? = UTXOReader.usageProbeHedge
    ) async throws -> [ChainActivity] {
        guard discovery.account.chain == chain else { throw ChainReaderError.unsupportedAccount }
        let tip = try? await tipHeight()
        // Historico com a transacao inteira primeiro (Blockbook, Esplora): o efeito so
        // por endereco (Bitcore, Blockcypher, Blockchair) nao tem taxa nem contraparte.
        let pages = try await ReaderConcurrency.map(discovery.used, limit: Self.parallelism) { address in
            try await self.hedged(spread: Int(address.index), prefer: { $0.servesFullHistory }, hedge: hedge) { try await $0.history(address.address) }
        }
        let ours = Set(discovery.scanned.map(\.scriptPubKey))
        let threshold = UTXORules.for(chain).protectionThreshold(for: discovery.account.kind, chain: chain)
        return Self.activities(
            pages: pages, ours: ours, chain: chain, tip: tip, threshold: threshold,
            limit: limit, knownCounterparties: knownCounterparties
        )
    }

    /// O historico de um endereco avulso (carteira de observacao): sem xpub nao ha varredura, e so ele e "nosso". A poeira
    /// segue o tipo do endereco (P2PKH, P2SH, o resto pelo P2WPKH).
    public func history(address: String, limit: Int = 30) async throws -> [ChainActivity] {
        let script = try UTXOScript.scriptPubKey(for: address, chain: chain)
        let tip = try? await tipHeight()
        let page = try await withProvider(prefer: { $0.servesFullHistory }) { try await $0.history(address) }
        let kind: UTXOInputKind
        switch UTXOScript.classify(script)?.type {
        case .p2pkh?: kind = .p2pkh
        case .p2sh?: kind = .p2shP2wpkh
        default: kind = .p2wpkh
        }
        let threshold = UTXORules.for(chain).protectionThreshold(for: kind, chain: chain)
        return Self.activities(pages: [page], ours: [script], chain: chain, tip: tip, threshold: threshold, limit: limit, knownCounterparties: [])
    }

    static func activities(
        pages: [UTXOHistoryPage], ours: Set<[UInt8]>, chain: Chain, tip: UInt32?, threshold: UInt64,
        limit: Int, knownCounterparties: Set<String>
    ) -> [ChainActivity] {
        var full: [String: EsploraTransaction] = [:]
        var deltas: [String: UTXOAddressDelta] = [:]
        for page in pages {
            switch page {
            case .full(let txs):
                for tx in txs { full[tx.txid] = tx }
            case .deltas(let list):
                for delta in list {
                    let previous = deltas[delta.txid]
                    deltas[delta.txid] = UTXOAddressDelta(
                        txid: delta.txid, height: delta.height ?? previous?.height, date: delta.date ?? previous?.date,
                        received: (previous?.received ?? 0) &+ delta.received, spent: (previous?.spent ?? 0) &+ delta.spent
                    )
                }
            }
        }

        /// O efeito de uma transacao na carteira.
        struct Draft {
            let txid: String
            let height: UInt32?
            let date: Date?
            /// Quanto entrou nos nossos scripts e quanto saiu deles.
            let received: UInt64
            let spent: UInt64
            /// A taxa, so quando todas as entradas sao nossas (foi a carteira que pagou).
            let fee: UInt64?
            /// Alguma saida com valor vai para fora da carteira (Esplora; nil quando nao se sabe).
            let paysOutside: Bool?
            let outsideOutput: String?
            let outsideInput: String?
        }
        var drafts: [Draft] = []
        for tx in full.values {
            guard (try? ReaderDecode.txid(tx.txid, field: "txid")) != nil else { continue }
            let mine: (EsploraTransaction.Output) -> Bool = { output in
                Hex.decode(output.scriptpubkey).map { ours.contains($0) } ?? false
            }
            let prevouts = tx.vin.compactMap(\.prevout)
            let received = tx.vout.filter(mine).reduce(UInt64(0)) { $0 &+ $1.value }
            let spent = prevouts.filter(mine).reduce(UInt64(0)) { $0 &+ $1.value }
            let allInputsOurs = !prevouts.isEmpty && prevouts.count == tx.vin.count && prevouts.allSatisfy(mine)
            let others = tx.vout.filter { !mine($0) }
            drafts.append(Draft(
                txid: tx.txid, height: tx.status.confirmed ? tx.status.blockHeight : nil,
                date: tx.status.blockTime.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                received: received, spent: spent, fee: allInputsOurs ? tx.fee : nil,
                // Saida de valor zero (OP_RETURN) nao leva nada para fora: so a taxa saiu.
                paysOutside: others.contains { $0.value > 0 },
                outsideOutput: others.filter { $0.value > 0 }.compactMap(\.scriptpubkeyAddress).first,
                outsideInput: prevouts.first { !mine($0) }?.scriptpubkeyAddress
            ))
        }
        for delta in deltas.values where full[delta.txid] == nil {
            drafts.append(Draft(
                txid: delta.txid, height: delta.height, date: delta.date, received: delta.received, spent: delta.spent,
                fee: nil, paysOutside: nil, outsideOutput: nil, outsideInput: nil
            ))
        }

        // Quem a carteira ja pagou deixa de ser desconhecido.
        var known = knownCounterparties
        for draft in drafts where draft.spent > draft.received { if let to = draft.outsideOutput { known.insert(to) } }

        var items: [ChainActivity] = []
        for draft in drafts {
            let status: ChainActivity.Status = draft.height.map { height in
                .confirmed(confirmations: tip.flatMap { $0 >= height ? $0 - height + 1 : nil })
            } ?? .pending
            var kind = ChainActivity.Kind.receive
            var movement: ChainActivity.Movement?
            var suspicion: ChainActivity.Suspicion?
            var counterparty: String?
            var fee: UInt64?
            if draft.spent > draft.received {
                // Efeito liquido negativo. Com a taxa conhecida (todas as entradas nossas),
                // o valor e o que foi para fora e a taxa aparece a parte; sem ela (entradas
                // de terceiros, ou provedor que so da o saldo), o valor e a perda liquida.
                let loss = draft.spent - draft.received
                let outgoing = draft.fee.map { loss > $0 ? loss - $0 : 0 } ?? loss
                fee = draft.fee
                counterparty = draft.outsideOutput
                if draft.paysOutside == false {
                    kind = .selfTransfer
                } else {
                    kind = .send
                    movement = ChainActivity.Movement(asset: .native, amount: BigUInt(outgoing), incoming: false)
                }
            } else if draft.spent > 0, draft.received == draft.spent {
                kind = .selfTransfer
            } else {
                let gain = draft.received - draft.spent
                movement = ChainActivity.Movement(asset: .native, amount: BigUInt(gain), incoming: true)
                counterparty = draft.outsideInput
                if draft.spent == 0, gain <= threshold, !(counterparty.map(known.contains) ?? false) {
                    suspicion = .dust
                }
            }
            items.append(ChainActivity(
                id: draft.txid, chainID: chain.id, transactionHash: draft.txid, kind: kind,
                movements: movement.map { [$0] } ?? [],
                fee: fee.map { BigUInt($0) },
                counterparty: counterparty, date: draft.date, status: status, suspicion: suspicion
            ))
        }
        // Pendentes primeiro, depois do bloco mais novo para o mais velho.
        let heights = Dictionary(drafts.map { ($0.txid, $0.height) }, uniquingKeysWith: { a, _ in a })
        items.sort { a, b in
            let ha = heights[a.id] ?? nil, hb = heights[b.id] ?? nil
            switch (ha, hb) {
            case (nil, nil): return a.id < b.id
            case (nil, _): return true
            case (_, nil): return false
            case (let x?, let y?): return x != y ? x > y : a.id < b.id
            }
        }
        return Array(items.prefix(max(0, limit)))
    }
}
