import EscaliburChains
import EscaliburCore
import Foundation

// A leitura na rede das ordens da 1inch e das gemeas (CoW + 1inch). Quem decide que uma ordem executou e a rede,
// nunca a API de nenhuma das duas: `filledAmount(uid)` no GPv2Settlement e a palavra da faixa da
// ordem da 1inch (`bitInvalidatorForOrder(dono, nonce)` no contrato da 1inch). Duas fontes de
// operadores diferentes em cada leitura; na duvida, vale o que diz "ainda aberta" (nada e marcado
// como executado ou cancelado sem as duas fontes concordarem).
extension TradeStateReader {
    static let bitInvalidatorFunction = try! ABIFunction("bitInvalidatorForOrder(address,uint256)")

    /// A chamada que le a palavra da faixa `slot`. O contrato le `_bitInvalidator[maker]._raw[x >> 8]` com o `x` recebido
    /// (`BitInvalidatorLib.checkSlot`, limit-order-protocol 4.0.0 e master, conferido em 07/12/2026): o argumento e um nonce, e
    /// nao a faixa. Por isso vai o nonce da ordem (`faixa << 8`). Antes ia a propria faixa, e a leitura caia na palavra
    /// `faixa >> 8`, que nao e a da ordem.
    static func bitInvalidatorCall(owner: EVMAddress, slot: UInt64, block: String = "latest") throws -> [JSONValue] {
        let data = try bitInvalidatorFunction.encodeCall([.address(owner), .uint(BigUInt(OneInchNonces.nonce(slot: slot)))])
        return [.object(["to": address(OneInchProtocol.router), "data": Self.data(data)]), .string(block)]
    }

    /// A palavra da faixa em cada fonte (duas de operadores diferentes), no bloco `block`.
    func slotWords(chain: Chain, owner: EVMAddress, slot: UInt64, block: String = "latest") async throws -> [BigUInt] {
        let params = try Self.bitInvalidatorCall(owner: owner, slot: slot, block: block)
        let answers = try await collect(readProviders(chain), count: 2, what: "bitInvalidatorForOrder") { provider in
            let text = try await self.rpc(provider, chain: chain, "eth_call", params, as: String.self)
            guard let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text), bytes.count == 32 else {
                throw TradeStateError.badResponse("bitInvalidatorForOrder")
            }
            return BigUInt(bigEndian: bytes)
        }
        return answers.map(\.1)
    }

    /// A palavra do invalidador da faixa. Se as duas fontes discordam, zero (aberta).
    public func oneInchSlotWord(chain: Chain, owner: EVMAddress, slot: UInt64) async throws -> BigUInt {
        guard OneInchProtocol.deployed(chain) else { throw TradeStateError.badResponse("1inch") }
        let words = try await slotWords(chain: chain, owner: owner, slot: slot)
        return Set(words).count == 1 ? words[0] : 0
    }

    /// A palavra da faixa, estrita: as duas fontes iguais; senao, erro. Para o "Refazer quando vencer" (pentest final de
    /// 07/12/2026): na duvida, `oneInchSlotWord` diz "aberta", o lado seguro da lista e do cancelamento, mas o lado errado
    /// de quem vai refazer uma ordem (refazer a que executou vende de novo).
    public func oneInchSlotWordStrict(chain: Chain, owner: EVMAddress, slot: UInt64) async throws -> BigUInt {
        guard OneInchProtocol.deployed(chain) else { throw TradeStateError.badResponse("1inch") }
        let words = try await slotWords(chain: chain, owner: owner, slot: slot)
        guard words.count >= 2, Set(words).count == 1 else { throw TradeStateError.sourcesDisagree("bitInvalidatorForOrder") }
        return words[0]
    }

    /// Uma faixa nova, sorteada, que a rede diz estar vazia (as duas fontes) e que nao e de nenhuma ordem desta carteira que o
    /// app conhece (`excluding`: as faixas dos registros locais e das ordens listadas). Ate 4 sorteios.
    public func freshOneInchSlot(chain: Chain, owner: EVMAddress, excluding: Set<UInt64> = []) async throws -> (slot: UInt64, word: BigUInt) {
        for _ in 0..<4 {
            let slot = try OneInchNonces.randomSlot()
            guard !excluding.contains(slot) else { continue }
            let words = try await slotWords(chain: chain, owner: owner, slot: slot)
            if words.allSatisfy({ $0.isZero }) { return (slot, 0) }
        }
        throw TradeStateError.badResponse("faixa da 1inch")
    }
}

/// O que houve com uma ordem da 1inch quando o cancelamento do dono entrou na rede (`oneInchCancelOutcome`).
public enum OneInchCancelOutcome: Sendable, Equatable {
    /// O cancelamento chegou antes: nenhuma execucao da ordem desde a base (`OneInchCancelBase`) ate o bloco dele.
    case cancelledFirst
    /// A ordem ja tinha executado (entre a base e o cancelamento, ou antes dele no mesmo bloco): o cancelamento so ligou o
    /// bit 1.
    case filledFirst
    /// Uma das fontes ainda nao tem o bloco do cancelamento (`OneInchFinality`, o ultimo bloco de cada fonte). Nada e
    /// decidido; a prova e lida de novo depois.
    case pendingFinality
}

/// Quando o bloco do cancelamento conta para a prova (regra do dono de 16/12/2026, "o tempo de confirmar e o tempo de fazer a
/// ordem nova"): o recibo minerado com sucesso basta, uma confirmacao, nas duas fontes. Antes (revisao de 07/12/2026) a prova
/// esperava o `safe`/`finalized` de cada rede (6 a 20 minutos), e o dono ficava sem ordem no mercado esse tempo todo; as
/// ordens limite sao de precos distantes, e uma reorganizacao que desfizesse o cancelamento depois da ordem nova e um risco
/// que o dono aceitou. O resto da prova fica igual: o recibo igual nas duas fontes (bloco e hash), as duas fontes ja com o
/// bloco dele, o hash do bloco e o da base conferidos, e nenhuma execucao da ordem da base ate o bloco do cancelamento.
public enum OneInchFinality {
    public struct Policy: Sendable, Equatable {
        public let tag: String?
        public let confirmations: UInt64
    }

    /// Toda rede: o ultimo bloco de cada fonte (sem etiqueta, zero confirmacoes a mais). O bloco do recibo so conta quando as
    /// duas fontes ja o tem.
    public static func policy(_ chain: Chain) -> Policy {
        Policy(tag: nil, confirmations: 0)
    }

    /// A politica de antes (revisao de 07/12/2026): o `safe`/`finalized` de cada rede. Desde 16/12/2026 so serve para o que
    /// fica gravado como certo para sempre: a marca `proved` da prova (o atalho que pula a leitura de novo), as marcas
    /// permanentes do vigia das gemeas (cancelada contra executada), e a prova do `invalidateOrder` da Escalibur Cold. A
    /// troca em si (a ordem nova) segue `policy`: ate o bloco ficar definitivo, a prova e simplesmente lida de novo a cada vez.
    public static func finalPolicy(_ chain: Chain) -> Policy {
        switch chain.evmChainID {
        // Ethereum: o `safe` (o checkpoint justificado, uns 6 a 13 minutos); sem ele, 64 blocos (dois epochs).
        case 1: return Policy(tag: "safe", confirmations: 64)
        // Arbitrum: o `safe` (o lote no L1 seguro); sem ele, 4.800 blocos (uns 20 minutos de blocos de 0,25 s).
        case 42161: return Policy(tag: "safe", confirmations: 4_800)
        // Base: o `safe` (o lote no L1); sem ele, 600 blocos (20 minutos).
        case 8453: return Policy(tag: "safe", confirmations: 600)
        // Polygon: o `finalized` dos marcos do Heimdall; sem ele, 256 blocos (uns 9 minutos).
        case 137: return Policy(tag: "finalized", confirmations: 256)
        // BNB Chain: o `finalized` da finalidade rapida; sem ele, 60 blocos (uns 45 segundos).
        case 56: return Policy(tag: "finalized", confirmations: 60)
        // Avalanche: finalidade imediata (o `finalized` e o ultimo aceito); sem ele, 12 blocos.
        case 43114: return Policy(tag: "finalized", confirmations: 12)
        // Linea: o `finalized` dela e o do L1 e leva horas; 300 blocos (uns 10 minutos) do sequenciador unico.
        case 59144: return Policy(tag: nil, confirmations: 300)
        default: return Policy(tag: "finalized", confirmations: 600)
        }
    }

    /// Os minutos da politica de antes (`finalPolicy`): o que a Escalibur Cold diz antes de editar uma ordem da CoW.
    public static func finalWaitMinutes(_ chain: Chain) -> (low: Int?, high: Int) {
        switch chain.evmChainID {
        case 1: return (6, 13)
        case 42161, 8453: return (nil, 20)
        case 137, 59144: return (nil, 10)
        case 56, 43114: return (nil, 2)
        default: return (nil, 20)
        }
    }

    /// Quanto a rede leva, em minutos, para o cancelamento entrar num bloco e as duas fontes o verem: o que a tela diz ANTES
    /// de o dono editar ou renovar. Um bloco em qualquer rede, mais a leitura de 5 em 5 segundos: ate uns 2 minutos.
    public static func waitMinutes(_ chain: Chain) -> (low: Int?, high: Int) {
        (nil, 2)
    }

    /// Ate onde uma fonte da o bloco como definitivo: o da etiqueta, ou o ultimo menos as confirmacoes.
    public static func height(tagged: UInt64?, latest: UInt64, policy: Policy) -> UInt64 {
        if let tagged { return tagged }
        return latest > policy.confirmations ? latest - policy.confirmations : 0
    }
}

/// Um bloco numa fonte: o hash e o do pai (minusculos). A prova liga os blocos recentes ao do cancelamento por eles.
struct OneInchBlockLink: Sendable, Hashable {
    let hash: String
    let parent: String
}

/// O que a prova ja leu e nao muda mais (pentest de 16/12/2026, F2): os `OrderFilled` de um bloco pelo hash dele, e os hashes
/// dos blocos antes de um bloco (pelo hash dele: o hash do bloco fixa toda a cadeia abaixo). As ordens canceladas numa mesma
/// transacao dividem o bloco e a base, e a prova de cada uma le o mesmo; sem isto, 56 ordens liam os mesmos 64 blocos 56
/// vezes. Nada aqui depende de numero de bloco nem de "o ultimo".
actor OneInchProofCache {
    static let shared = OneInchProofCache()
    private var logs: [String: [[JSONValue]]] = [:]
    private var ancestors: [String: [String]] = [:]
    /// Re-auditoria de 16/12/2026, N5: a mesma caminhada (ou a mesma leitura de logs) pedida por varias provas ao mesmo tempo
    /// (as ordens canceladas na mesma transacao) e feita uma vez so; as outras esperam a resposta dela.
    private var walks: [String: Task<[String], any Error>] = [:]
    private var reads: [String: Task<[[JSONValue]], any Error>] = [:]
    private static let limit = 4_096
    /// Auditoria final de 16/12/2026: os elos (hash e pai) de cada bloco ja lidos e iguais nas duas fontes, pelo numero. A
    /// caminhada que falhou no meio (uma fonte atras, o limite do RPC) recomeca de onde parou na proxima tentativa. O elo
    /// guardado nunca prova nada sozinho: a caminhada confere a ligacao de N para tras, e a que nao liga apaga os elos dela.
    private var links: [String: OneInchBlockLink] = [:]

    func link(_ key: String) -> OneInchBlockLink? { links[key] }

    func keep(_ key: String, _ link: OneInchBlockLink) {
        if links.count >= Self.limit * 4 { links.removeAll() }
        links[key] = link
    }

    func forget(_ keys: [String]) {
        for key in keys { links[key] = nil }
    }

    /// A cadeia abaixo de um bloco: a guardada, a que ja esta sendo lida, ou `walk` (guardada so se deu certo).
    func ancestors(_ key: String, walk: @escaping @Sendable () async throws -> [String]) async throws -> [String] {
        if let kept = ancestors[key] { return kept }
        if let running = walks[key] { return try await running.value }
        let task = Task { try await walk() }
        walks[key] = task
        defer { walks[key] = nil }
        let value = try await task.value
        if ancestors.count >= Self.limit { ancestors.removeAll() }
        ancestors[key] = value
        return value
    }

    /// Os logs de um bloco pelo hash: os guardados, os que ja estao sendo lidos, ou `read`. N3: guardados so quando as duas
    /// fontes deram a mesma resposta (`OneInchCancelProver.sameAnswers`); a discordancia nunca fica guardada, e a proxima prova
    /// le de novo.
    func logs(_ key: String, read: @escaping @Sendable () async throws -> [[JSONValue]]) async throws -> [[JSONValue]] {
        if let kept = logs[key] { return kept }
        if let running = reads[key] { return try await running.value }
        let task = Task { try await read() }
        reads[key] = task
        defer { reads[key] = nil }
        let value = try await task.value
        if OneInchCancelProver.sameAnswers(value) {
            if logs.count >= Self.limit { logs.removeAll() }
            logs[key] = value
        }
        return value
    }
}

/// O recibo do cancelamento numa fonte, ja conferido (sucesso, do dono para o contrato da 1inch).
struct OneInchCancelReceipt: Sendable, Hashable {
    let number: UInt64
    let blockHash: String
}

/// O que a prova le da rede, cada passo em duas fontes de operadores diferentes (`TradeStateReader.collect`). Separado para
/// os testes lerem a regra sem HTTP.
protocol OneInchProofReading: Sendable {
    /// O recibo do cancelamento em cada fonte (conferido: sucesso, de `owner` para o contrato da 1inch).
    func receipts(_ transaction: String, owner: EVMAddress) async throws -> [OneInchCancelReceipt]
    /// Ate onde cada fonte vai pela politica pedida (`OneInchFinality.policy`: o ultimo bloco; `finalPolicy`: o definitivo).
    func finalHeights(_ policy: OneInchFinality.Policy) async throws -> [UInt64]
    /// O hash do bloco `number` em cada fonte (minusculo).
    func blockHashes(_ number: UInt64) async throws -> [String]
    /// O hash e o do pai do bloco `number` em cada fonte (minusculos).
    func blockLinks(_ number: UInt64) async throws -> [OneInchBlockLink]
    /// O guardado do que nao muda (`OneInchProofCache`) e o prefixo das chaves (a rede, o contrato, os topicos). nil: sem.
    var proofCache: OneInchProofCache? { get }
    var proofCacheKey: String { get }
    /// Quantos blocos antes do do cancelamento sao lidos pelo hash (auditoria final de 16/12/2026): `batchWindow(chain)` quando todo
    /// provedor de leitura da rede aceita o lote JSON-RPC (a altura e a faixa na mesma resposta), senao `recentWindow`.
    func recentWindow(_ chain: Chain) async -> UInt64
    /// Os `OrderFilled` do contrato da 1inch entre `from` e `to` (inclusive), em cada fonte.
    func orderFilledLogs(from: UInt64, to: UInt64) async throws -> [[JSONValue]]
    /// Os `OrderFilled` do contrato da 1inch no bloco com este hash (EIP-234), em cada fonte.
    func orderFilledLogs(blockHash: String) async throws -> [[JSONValue]]
}

extension OneInchProofReading {
    var proofCache: OneInchProofCache? { nil }
    var proofCacheKey: String { "" }
    func recentWindow(_ chain: Chain) async -> UInt64 { OneInchCancelProver.recentWindow(chain) }
}

/// A prova do cancelamento da 1inch, sem estado historico (revisao de 07/12/2026). O cancelamento (`cancelOrders`, os bits 0
/// e 1 da faixa) nao prova sozinho que a ordem nao executou: o preenchimento liga o bit 0, e o cancelamento liga os dois por
/// cima (`massInvalidate` nao reverte), entao a palavra 3 vale para os dois casos. A prova:
/// 1. o recibo do cancelamento nas duas fontes, com o mesmo bloco N e o mesmo hash, sucesso, do dono para o contrato;
/// 2. N ja visto nas duas fontes (`OneInchFinality`: o ultimo bloco de cada uma, regra de 16/12/2026); senao,
///    `pendingFinality`, e nada e decidido;
/// 3. o hash de N e o da base B0 (gravada ao montar o cancelamento, com o bit 0 desligado nas duas fontes) iguais nas duas
///    fontes ao que foi lido: B0 e N na cadeia que vale;
/// 4. nenhum `OrderFilled` desta ordem de B0 + 1 ate N. Os ultimos `recentWindow` blocos antes de N (pentest de 16/12/2026, F2) e
///    o proprio N, pelo hash de cada bloco (EIP-234), com os hashes ligados a N pelo hash do pai nas duas fontes: uma fonte
///    cujo indice de logs esta atras recusa o hash que nao conhece, em vez de devolver a lista vazia de uma faixa cortada. So
///    os blocos mais antigos que isso vao por faixa numerada. Um preenchimento depois do cancelamento, no mesmo bloco,
///    reverte (`BitInvalidatedOrder`): qualquer `OrderFilled` desta ordem em N veio antes dele.
/// Duas fontes concordando em cada passo; senao, erro, e quem chama nao trata a ordem como cancelada.
enum OneInchCancelProver {
    /// Quantos blocos por `eth_getLogs`: os RPCs publicos limitam a faixa. Uma faixa recusada e dividida ao meio, ate 3
    /// vezes.
    static let logChunk: UInt64 = 1_000
    /// O maximo de blocos entre a base e o cancelamento que a prova le (100 faixas). Acima disso (o cancelamento ficou horas
    /// entre montar e transmitir), sem prova.
    static let maxSpan: UInt64 = 100_000
    /// Pentest de 16/12/2026, F2 (e a re-auditoria): quantos blocos antes do do cancelamento sao lidos pelo hash (e nao por
    /// faixa numerada), por rede: uns 5 minutos de blocos, com teto de 256 nas redes de bloco curto (Arbitrum, BNB), onde a
    /// faixa numerada mais antiga ainda confere a altura da fonte (`LiveOneInchProof.orderFilledLogs(from:to:)`).
    static func recentWindow(_ chain: Chain) -> UInt64 {
        switch chain.evmChainID {
        case 1: return 64
        case 42161, 56: return 256
        default: return 150
        }
    }
    /// Auditoria final de 16/12/2026: a janela pelo hash quando a faixa numerada vem no lote JSON-RPC com as duas alturas
    /// (`eth_blockNumber`, `eth_getLogs`, `eth_blockNumber` num POST so). Na Arbitrum, a janela de 256 com as duas fontes e os
    /// logs de cada bloco custava perto de mil chamadas na primeira prova, e o limite dos RPCs publicos a deixava esperando.
    ///
    /// Auditoria do delta (16/12/2026): 64 so onde 64 blocos sao pelo menos uns 2 minutos de cadeia (a Ethereum e as redes de
    /// 2 s). Na Arbitrum (~0,25 s) e na BNB (~0,75 s), 64 blocos seriam 16 s e 48 s: um gateway que divide o lote entre
    /// servidores poderia esconder um preenchimento pouco mais antigo. La fica a janela da rede (`recentWindow`), e o lote ja
    /// tirou quase todo o custo da faixa numerada.
    static func batchWindow(_ chain: Chain) -> UInt64 {
        switch chain.evmChainID {
        case 42161, 56: return recentWindow(chain)
        default: return min(64, recentWindow(chain))
        }
    }
    /// Quantas leituras de bloco (ou de logs de um bloco) ao mesmo tempo.
    static let readWidth = 6

    static func outcome(_ reading: some OneInchProofReading, chain: Chain, owner: EVMAddress, orderHash: [UInt8],
                        transaction: String, base: OneInchCancelBase, policy: OneInchFinality.Policy? = nil) async throws -> OneInchCancelOutcome {
        guard OneInchProtocol.deployed(chain), orderHash.count == 32 else { throw TradeStateError.badResponse("cancelamento da 1inch") }
        return try await outcome(reading, chain: chain, owner: owner, transaction: transaction, baseNumber: base.number, baseHash: base.hash,
                                 policy: policy) {
            matches($0, orderHash: orderHash)
        }
    }

    /// A mesma prova para qualquer contrato (a 1inch e, desde o pentest final de 07/12/2026, o `invalidateOrder` da CoW):
    /// `matches` diz se um log e a execucao da ordem. O recibo, a finalidade, os hashes e as faixas sao os mesmos.
    static func outcome(_ reading: some OneInchProofReading, chain: Chain, owner: EVMAddress, transaction: String,
                        baseNumber: UInt64, baseHash: String, policy: OneInchFinality.Policy? = nil,
                        matches: @Sendable (JSONValue) -> Bool) async throws -> OneInchCancelOutcome {
        guard transaction.hasPrefix("0x"), Hex.decode(String(transaction.dropFirst(2)))?.count == 32, baseHash.hasPrefix("0x"),
              Hex.decode(String(baseHash.dropFirst(2)))?.count == 32
        else { throw TradeStateError.badResponse("cancelamento") }
        let receipts = try await reading.receipts(transaction, owner: owner)
        guard receipts.count >= 2, Set(receipts).count == 1, let receipt = receipts.first, receipt.number > baseNumber
        else { throw TradeStateError.badResponse("recibo do cancelamento") }
        let heights = try await reading.finalHeights(policy ?? OneInchFinality.policy(chain))
        guard heights.count >= 2 else { throw TradeStateError.badResponse("bloco definitivo") }
        guard heights.allSatisfy({ $0 >= receipt.number }) else { return .pendingFinality }
        let atN = try await reading.blockHashes(receipt.number)
        guard atN.count >= 2, atN.allSatisfy({ $0 == receipt.blockHash }) else { throw TradeStateError.badResponse("bloco do cancelamento") }
        let atBase = try await reading.blockHashes(baseNumber)
        guard atBase.count >= 2, atBase.allSatisfy({ $0 == baseHash.lowercased() }) else { throw TradeStateError.badResponse("bloco da base") }
        guard receipt.number - baseNumber <= maxSpan else { throw TradeStateError.badResponse("faixa longa demais") }
        // F2: os blocos recentes (de `recent` ate N - 1) e N pelo hash; os mais antigos (de B0 + 1 ate `recent` - 1) por faixa.
        let window = await reading.recentWindow(chain)
        let recent = max(baseNumber + 1, receipt.number > window ? receipt.number - window : 0)
        if recent > baseNumber + 1 {
            var from = baseNumber + 1
            while from <= recent - 1 {
                let to = min(from + logChunk - 1, recent - 1)
                if try await filled(reading, from: from, to: to, splits: 3, matches: matches) { return .filledFirst }
                from = to + 1
            }
        }
        // A janela chegou a base: o pai do primeiro bloco dela tem de ser a base (a mesma cadeia, sem buraco).
        let hashes = try await ancestors(reading, of: receipt, from: recent, baseHash: recent == baseNumber + 1 ? baseHash.lowercased() : nil)
        let answers = try await concurrently(hashes + [receipt.blockHash]) { hash in try await logs(reading, blockHash: hash) }
        for answer in answers where try agreed(answer, matches: matches) { return .filledFirst }
        return .cancelledFirst
    }

    /// `body` em cada item, ate `readWidth` ao mesmo tempo, as respostas na ordem dos itens. O primeiro erro sobe.
    static func concurrently<T: Sendable, R: Sendable>(_ items: [T], _ body: @escaping @Sendable (T) async throws -> R) async throws -> [R] {
        try await withThrowingTaskGroup(of: (Int, R).self) { group in
            var results = [R?](repeating: nil, count: items.count)
            var next = 0
            while next < min(readWidth, items.count) {
                let index = next, item = items[index]
                group.addTask { (index, try await body(item)) }
                next += 1
            }
            while let (index, value) = try await group.next() {
                results[index] = value
                if next < items.count {
                    let at = next, item = items[at]
                    group.addTask { (at, try await body(item)) }
                    next += 1
                }
            }
            return results.compactMap { $0 }
        }
    }

    /// As duas fontes deram a mesma resposta (os mesmos logs, pelo contrato, topicos, dados e "removido"), para guardar.
    static func sameAnswers(_ answers: [[JSONValue]]) -> Bool {
        guard answers.count >= 2 else { return false }
        let normalized = answers.map { logs in
            logs.map { log in
                [log["address"]?.stringValue?.lowercased() ?? "",
                 (log["topics"]?.arrayValue ?? []).compactMap { $0.stringValue?.lowercased() }.joined(separator: ","),
                 log["data"]?.stringValue?.lowercased() ?? "", log["removed"]?.boolValue == true ? "1" : "0"].joined(separator: "|")
            }.sorted()
        }
        return Set(normalized).count == 1
    }

    /// Os hashes dos blocos de `from` ate N - 1, ligados ao do cancelamento pelo hash do pai, iguais nas duas fontes (pentest
    /// de 16/12/2026, F2). Os blocos sao lidos ao mesmo tempo (`readWidth`) e a ligacao conferida depois, de N para tras.
    /// `baseHash`: a janela chegou a base, e o pai do bloco `from` tem de ser ela. Uma fonte sem o bloco, ou com outro, e
    /// erro: a prova espera e le de novo. N5: a mesma caminhada pedida por varias provas ao mesmo tempo e feita uma vez.
    static func ancestors(_ reading: some OneInchProofReading, of receipt: OneInchCancelReceipt, from: UInt64,
                          baseHash: String? = nil) async throws -> [String] {
        guard from < receipt.number else { return [] }
        let key = "\(reading.proofCacheKey)|\(receipt.blockHash)|\(from)|\(baseHash ?? "")"
        let cache = reading.proofCache
        let prefix = reading.proofCacheKey
        let walk: @Sendable () async throws -> [String] = {
            let numbers = Array(from...receipt.number)
            let linkKeys = numbers.map { "\(prefix)|link|\($0)" }
            // O elo de cada bloco: o guardado de uma tentativa anterior, ou lido agora (e guardado com as fontes iguais).
            let links = try await concurrently(Array(zip(numbers, linkKeys))) { number, linkKey -> OneInchBlockLink in
                if let kept = await cache?.link(linkKey) { return kept }
                let answers = try await reading.blockLinks(number)
                guard answers.count >= 2, Set(answers).count == 1, let link = answers.first,
                      link.parent.hasPrefix("0x"), Hex.decode(String(link.parent.dropFirst(2)))?.count == 32
                else { throw TradeStateError.badResponse("blocos do cancelamento") }
                await cache?.keep(linkKey, link)
                return link
            }
            guard links.count == numbers.count else { throw TradeStateError.badResponse("blocos do cancelamento") }
            var expected = receipt.blockHash.lowercased()
            for link in links.reversed() {
                guard link.hash == expected else {
                    await cache?.forget(linkKeys)
                    throw TradeStateError.badResponse("blocos do cancelamento")
                }
                expected = link.parent
            }
            if let baseHash, links.first?.parent != baseHash {
                await cache?.forget(linkKeys)
                throw TradeStateError.badResponse("bloco da base")
            }
            return links.dropLast().map(\.hash)
        }
        guard let cache else { return try await walk() }
        return try await cache.ancestors(key, walk: walk)
    }

    /// Os logs do bloco com este hash nas duas fontes (o guardado, se ja lidos e iguais: o hash fixa o bloco).
    static func logs(_ reading: some OneInchProofReading, blockHash: String) async throws -> [[JSONValue]] {
        guard let cache = reading.proofCache else { return try await reading.orderFilledLogs(blockHash: blockHash) }
        let key = "\(reading.proofCacheKey)|\(blockHash.lowercased())"
        return try await cache.logs(key) { try await reading.orderFilledLogs(blockHash: blockHash) }
    }

    /// Algum `OrderFilled` desta ordem na faixa, com as duas fontes concordando. A faixa recusada (limite do RPC) e dividida.
    static func filled(_ reading: some OneInchProofReading, orderHash: [UInt8], from: UInt64, to: UInt64, splits: Int) async throws -> Bool {
        try await filled(reading, from: from, to: to, splits: splits) { matches($0, orderHash: orderHash) }
    }

    static func filled(_ reading: some OneInchProofReading, from: UInt64, to: UInt64, splits: Int,
                       matches: @Sendable (JSONValue) -> Bool) async throws -> Bool {
        do {
            return try agreed(try await reading.orderFilledLogs(from: from, to: to), matches: matches)
        } catch let error as TradeStateError where error == .badResponse("execucoes discordam") {
            throw error
        } catch {
            guard splits > 0, to > from else { throw error }
            let middle = from + (to - from) / 2
            if try await filled(reading, from: from, to: middle, splits: splits - 1, matches: matches) { return true }
            return try await filled(reading, from: middle + 1, to: to, splits: splits - 1, matches: matches)
        }
    }

    /// Cada fonte diz se achou a ordem; as duas tem de concordar.
    static func agreed(_ answers: [[JSONValue]], orderHash: [UInt8]) throws -> Bool {
        try agreed(answers) { matches($0, orderHash: orderHash) }
    }

    static func agreed(_ answers: [[JSONValue]], matches: (JSONValue) -> Bool) throws -> Bool {
        guard answers.count >= 2 else { throw TradeStateError.badResponse("execucoes") }
        let found = answers.map { logs in logs.contains(where: matches) }
        guard Set(found).count == 1 else { throw TradeStateError.badResponse("execucoes discordam") }
        return found[0]
    }

    /// `OrderFilled(bytes32 orderHash, uint256 remainingAmount)`: nada indexado, o hash e a primeira palavra dos dados. Do
    /// contrato da 1inch, com o topico do evento, e nao removido por reorganizacao.
    static func matches(_ log: JSONValue, orderHash: [UInt8]) -> Bool {
        guard log["removed"]?.boolValue != true,
              let address = log["address"]?.stringValue?.lowercased(), address == "0x" + Hex.encode(OneInchProtocol.router.bytes),
              let topic = log["topics"]?[0]?.stringValue?.lowercased(), topic == TradeStateReader.orderFilledTopic,
              let data = log["data"]?.stringValue,
              let bytes = Hex.decode(data.hasPrefix("0x") ? String(data.dropFirst(2)) : data), bytes.count >= 32
        else { return false }
        return Array(bytes.prefix(32)) == orderHash
    }
}

extension TradeStateReader {
    /// `OrderFilled(bytes32 orderHash, uint256 remainingAmount)` do limit-order-protocol 4 (nada indexado): o hash da ordem e
    /// a primeira palavra dos dados. Fixo, conferido contra keccak256 da assinatura em `OneInchSlotReadTests`.
    static let orderFilledTopic = "0xfec331350fce78ba658e082a71da20ac9f8d798a99b3c79681c8440cbfe77e07"

    /// A prova do cancelamento da 1inch (`OneInchCancelProver`) pelos RPCs de leitura da rede.
    public func oneInchCancelOutcome(chain: Chain, owner: EVMAddress, orderHash: [UInt8], transaction: String,
                                     base: OneInchCancelBase) async throws -> OneInchCancelOutcome {
        try await oneInchCancelOutcome(chain: chain, owner: owner, orderHash: orderHash, transaction: transaction, base: base, final: false)
    }

    /// A mesma prova; `final`: com o bloco do cancelamento ja definitivo pela politica de antes (`OneInchFinality.finalPolicy`),
    /// para o que fica gravado como certo (pentest de 16/12/2026, F3).
    public func oneInchCancelOutcome(chain: Chain, owner: EVMAddress, orderHash: [UInt8], transaction: String,
                                     base: OneInchCancelBase, final: Bool) async throws -> OneInchCancelOutcome {
        try await OneInchCancelProver.outcome(LiveOneInchProof(reader: self, chain: chain), chain: chain, owner: owner,
                                              orderHash: orderHash, transaction: transaction, base: base,
                                              policy: final ? OneInchFinality.finalPolicy(chain) : nil)
    }

    /// A base do cancelamento (`OneInchCancelBase`): um bloco um pouco atras do ultimo das duas fontes, com o mesmo hash
    /// nas duas, em que a faixa de cada ordem tem o bit 0 desligado nas duas (`eth_call` fixado pelo hash, EIP-1898). Com
    /// o bit 0 ligado nas duas, a ordem ja acabou (`OneInchSlotEnded`); fontes discordando sobre a faixa, erro. Ate 3
    /// tentativas, cada uma mais atras (`baseDepths`).
    ///
    /// Build 27 (17/12/2026): a leitura que falha numa altura (o no balanceado da BNB Chain sem o bloco `head-2`, "header not
    /// found"; um operador sem resposta) passa para a altura seguinte, mais atras, e so a ultima falha sobe. Antes, o primeiro
    /// erro saia da funcao, e o "Renovar todas" nas duas recusava a rede inteira depois da assinatura. A base mais antiga so
    /// alarga a faixa que a prova confere (`OneInchCancelProver`: nenhum `OrderFilled` de base+1 ate o bloco do cancelamento):
    /// e o lado seguro. As faixas de todas as ordens vao num lote JSON-RPC so por fonte, fixado no mesmo hash, quando todas as
    /// fontes da rede aceitam lote; senao, uma a uma, como antes.
    public func oneInchCancelBase(chain: Chain, owner: EVMAddress, slots: [UInt64]) async throws -> OneInchCancelBase {
        guard OneInchProtocol.deployed(chain), !slots.isEmpty, slots.allSatisfy(OneInchNonces.slotRange.contains) else {
            throw TradeStateError.badResponse("faixa da 1inch")
        }
        let providers = readProviders(chain)
        let latest = try await collect(providers, count: 2, what: "eth_blockNumber") { provider in
            try Self.hex(try await self.rpc(provider, chain: chain, "eth_blockNumber", [], as: String.self)).uint64 ?? 0
        }
        guard let head = latest.map(\.1).min(), head > 32 else { throw TradeStateError.badResponse("eth_blockNumber") }
        let batched = await batchesSupported(chain)
        let proof = LiveOneInchProof(reader: self, chain: chain)
        return try await Self.cancelBase(head: head, depths: Self.baseDepths(chain), slotCount: slots.count,
                                         hashes: { try await proof.blockHashes($0) },
                                         words: { hash in
                                             try await self.slotWords(chain: chain, providers: providers, owner: owner, slots: slots,
                                                                      blockHash: hash, batched: batched)
                                         })
    }

    /// A procura da base por altura (`oneInchCancelBase`), com as leituras de fora: `hashes`, o hash do bloco em cada fonte;
    /// `words`, a palavra de cada faixa naquele hash (`[fonte][faixa]`). A falha de leitura numa altura passa para a
    /// seguinte; o bloco de hashes diferentes tambem. A faixa acabada (`OneInchSlotEnded`) e as fontes discordando sobre a
    /// faixa no mesmo bloco sobem na hora. Nenhuma altura deu: sobe a ultima falha.
    static func cancelBase(head: UInt64, depths: [UInt64], slotCount: Int, hashes: @Sendable (UInt64) async throws -> [String],
                           words: @Sendable (String) async throws -> [[BigUInt]]) async throws -> OneInchCancelBase {
        var lastFailure: Error = TradeStateError.badResponse("bloco da base")
        for back in depths where head > back {
            let number = head - back
            do {
                let read = try await hashes(number)
                guard read.count >= 2, Set(read).count == 1, let hash = read.first else {
                    lastFailure = TradeStateError.badResponse("bloco da base")
                    continue
                }
                let bySource = try await words(hash)
                guard bySource.count >= 2, bySource.allSatisfy({ $0.count == slotCount }) else {
                    throw TradeStateError.badResponse("bitInvalidatorForOrder")
                }
                for index in 0..<slotCount {
                    let bits = Set(bySource.map { $0[index] % 2 })
                    guard bits.count == 1 else { throw TradeStateError.badResponse("faixa da 1inch discorda") }
                    if bits.first == 1 { throw OneInchSlotEnded() }
                }
                return OneInchCancelBase(number: number, hash: hash)
            } catch let ended as OneInchSlotEnded {
                throw ended
            } catch let error as TradeStateError where error == .badResponse("faixa da 1inch discorda") {
                // As duas fontes no MESMO bloco (pelo hash) dizendo coisas diferentes da faixa: nao e falta de bloco, e nada
                // se escolhe.
                throw error
            } catch {
                lastFailure = error
            }
        }
        throw lastFailure
    }

    /// Quantos blocos atras do ultimo a base e procurada, em ordem. Fora da Ethereum (blocos de 12 s), as redes de blocos
    /// rapidos e nos publicos balanceados (BNB Chain, Arbitrum, Polygon, Base, Optimism, Gnosis) comecam mais atras: o no
    /// que respondeu o ultimo bloco nem sempre ja tem os de 2 atras.
    static func baseDepths(_ chain: Chain) -> [UInt64] {
        chain.evmChainID == 1 ? [2, 6, 12] : [6, 12, 24]
    }

    /// A palavra do invalidador de cada faixa (`bitInvalidatorForOrder`), no bloco do hash, de duas fontes de operadores
    /// diferentes: `[fonte][faixa]`.
    private func slotWords(chain: Chain, providers: [ProviderPool.Provider], owner: EVMAddress, slots: [UInt64], blockHash: String,
                           batched: Bool) async throws -> [[BigUInt]] {
        let calls = try slots.map { slot -> (method: String, params: [JSONValue]) in
            let params = try Self.bitInvalidatorCall(owner: owner, slot: slot, block: "")
            return ("eth_call", [params[0], JSONValue.object(["blockHash": .string(blockHash)])])
        }
        @Sendable func word(_ text: String?) throws -> BigUInt {
            guard let text, let bytes = Hex.decode(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text), bytes.count == 32 else {
                throw TradeStateError.badResponse("bitInvalidatorForOrder")
            }
            return BigUInt(bigEndian: bytes)
        }
        if batched, calls.count > 1 {
            return try await collect(providers, count: 2, what: "bitInvalidatorForOrder") { provider in
                guard case .answers(let items) = try await self.rpcBatch(provider, chain: chain, calls), items.count == calls.count else {
                    throw TradeStateError.badResponse("bitInvalidatorForOrder")
                }
                return try items.map { try word($0.stringValue) }
            }.map(\.1)
        }
        var bySource: [[BigUInt]] = [[], []]
        for call in calls {
            let words = try await collect(providers, count: 2, what: "bitInvalidatorForOrder") { provider in
                try word(try await self.rpc(provider, chain: chain, "eth_call", call.params, as: String.self))
            }.map(\.1)
            guard words.count == 2 else { throw TradeStateError.badResponse("bitInvalidatorForOrder") }
            bySource[0].append(words[0])
            bySource[1].append(words[1])
        }
        return bySource
    }
}

/// A faixa de uma ordem ja tem o bit 0 ligado nas duas fontes: executou ou acabou, e nao ha o que cancelar.
public struct OneInchSlotEnded: Error, Equatable, Sendable {
    public init() {}
}

/// A prova pelos RPCs de leitura da rede (`readProviders`), duas fontes de operadores diferentes em cada passo.
struct LiveOneInchProof: OneInchProofReading {
    let reader: TradeStateReader
    let chain: Chain
    /// O contrato que recebe o cancelamento e emite o evento de execucao, os topicos do filtro e, se dada, a conferencia a
    /// mais do recibo (a CoW: o `OrderInvalidated` do UID). O padrao e a 1inch.
    var contract: EVMAddress = OneInchProtocol.router
    var topics: [JSONValue] = [.string(TradeStateReader.orderFilledTopic)]
    var receiptCheck: (@Sendable (JSONValue) -> Bool)?
    var proofCache: OneInchProofCache? { OneInchProofCache.shared }
    var proofCacheKey: String { "\(chain.id)|\(Hex.encode(contract.bytes))|\(topics.compactMap(\.stringValue).joined(separator: ","))" }

    func receipts(_ transaction: String, owner: EVMAddress) async throws -> [OneInchCancelReceipt] {
        let chain = self.chain, reader = self.reader, contract = self.contract, receiptCheck = self.receiptCheck
        return try await reader.collect(reader.readProviders(chain), count: 2, what: "eth_getTransactionReceipt") { provider in
            let receipt = try await reader.rpc(provider, chain: chain, "eth_getTransactionReceipt", [.string(transaction)], as: JSONValue.self)
            guard let number = receipt["blockNumber"]?.stringValue.flatMap({ BigUInt(hex: $0)?.uint64 }), number > 0,
                  let blockHash = receipt["blockHash"]?.stringValue?.lowercased(), Hex.decode(String(blockHash.dropFirst(2)))?.count == 32,
                  receipt["status"]?.stringValue.flatMap({ BigUInt(hex: $0) }) == 1,
                  let to = receipt["to"]?.stringValue.flatMap({ try? EVMAddress($0.lowercased()) }), to == contract,
                  let from = receipt["from"]?.stringValue.flatMap({ try? EVMAddress($0.lowercased()) }), from == owner,
                  receiptCheck?(receipt) ?? true
            else { throw TradeStateError.badResponse("recibo do cancelamento") }
            return OneInchCancelReceipt(number: number, blockHash: blockHash)
        }.map(\.1)
    }

    func finalHeights(_ policy: OneInchFinality.Policy) async throws -> [UInt64] {
        struct Block: Decodable, Sendable { let number: String }
        let chain = self.chain, reader = self.reader
        return try await reader.collect(reader.readProviders(chain), count: 2, what: "bloco definitivo") { provider in
            var tagged: UInt64?
            if let tag = policy.tag,
               let block = try? await reader.rpc(provider, chain: chain, "eth_getBlockByNumber", [.string(tag), .bool(false)], as: Block.self) {
                tagged = BigUInt(hex: block.number)?.uint64
            }
            if let tagged { return tagged }
            let latest = try TradeStateReader.hex(try await reader.rpc(provider, chain: chain, "eth_blockNumber", [], as: String.self)).uint64 ?? 0
            return OneInchFinality.height(tagged: nil, latest: latest, policy: policy)
        }.map(\.1)
    }

    func blockHashes(_ number: UInt64) async throws -> [String] {
        struct Block: Decodable, Sendable { let hash: String }
        let chain = self.chain, reader = self.reader
        let tag = "0x" + String(number, radix: 16)
        return try await reader.collect(reader.readProviders(chain), count: 2, what: "eth_getBlockByNumber") { provider in
            let block = try await reader.rpc(provider, chain: chain, "eth_getBlockByNumber", [.string(tag), .bool(false)], as: Block.self)
            guard block.hash.hasPrefix("0x"), Hex.decode(String(block.hash.dropFirst(2)))?.count == 32 else {
                throw TradeStateError.badResponse("hash do bloco")
            }
            return block.hash.lowercased()
        }.map(\.1)
    }

    func blockLinks(_ number: UInt64) async throws -> [OneInchBlockLink] {
        struct Block: Decodable, Sendable { let hash: String; let parentHash: String }
        let chain = self.chain, reader = self.reader
        let tag = "0x" + String(number, radix: 16)
        return try await reader.collect(reader.readProviders(chain), count: 2, what: "eth_getBlockByNumber") { provider in
            let block = try await reader.rpc(provider, chain: chain, "eth_getBlockByNumber", [.string(tag), .bool(false)], as: Block.self)
            guard block.hash.hasPrefix("0x"), Hex.decode(String(block.hash.dropFirst(2)))?.count == 32 else {
                throw TradeStateError.badResponse("hash do bloco")
            }
            return OneInchBlockLink(hash: block.hash.lowercased(), parent: block.parentHash.lowercased())
        }.map(\.1)
    }

    func recentWindow(_ chain: Chain) async -> UInt64 {
        await reader.batchesSupported(chain) ? OneInchCancelProver.batchWindow(chain) : OneInchCancelProver.recentWindow(chain)
    }

    /// Re-auditoria de 16/12/2026 (F2) e auditoria final: a faixa numerada so vale da fonte que ja esta em `to`. Primeiro o
    /// lote JSON-RPC (`eth_blockNumber`, `eth_getLogs`, `eth_blockNumber` num POST so, as tres respostas com os ids deste
    /// lote), as duas alturas pelo menos `to`. O provedor que responde que nao aceita lote (um erro, nao um prazo) le as tres
    /// em separado, e ai a altura tem de passar de `to` pela janela inteira da rede (`fallbackCovered`). Atras, erro, e a
    /// prova espera.
    func orderFilledLogs(from: UInt64, to: UInt64) async throws -> [[JSONValue]] {
        let chain = self.chain, reader = self.reader
        var filter: [String: JSONValue] = ["fromBlock": .string("0x" + String(from, radix: 16)), "toBlock": .string("0x" + String(to, radix: 16))]
        filter["address"] = TradeStateReader.address(contract)
        filter["topics"] = .array(topics)
        let query = filter
        return try await reader.collect(reader.readProviders(chain), count: 2, what: "eth_getLogs") { provider in
            let reply = try await reader.rpcBatch(provider, chain: chain, [("eth_blockNumber", []), ("eth_getLogs", [.object(query)]),
                                                                          ("eth_blockNumber", [])])
            if case .answers(let answers) = reply {
                return try Self.batchedLogs(answers, to: to)
            }
            let before = try TradeStateReader.hex(try await reader.rpc(provider, chain: chain, "eth_blockNumber", [], as: String.self)).uint64 ?? 0
            let found = try await reader.rpc(provider, chain: chain, "eth_getLogs", [.object(query)], as: [JSONValue].self)
            let after = try TradeStateReader.hex(try await reader.rpc(provider, chain: chain, "eth_blockNumber", [], as: String.self)).uint64 ?? 0
            guard Self.fallbackCovered(heights: [before, after], to: to, chain: chain) else {
                throw TradeStateError.badResponse("fonte atras da faixa")
            }
            return found
        }.map(\.1)
    }

    /// As tres respostas do lote: a altura antes, os logs, a altura depois; as duas alturas pelo menos `to`.
    static func batchedLogs(_ answers: [JSONValue], to: UInt64) throws -> [JSONValue] {
        guard answers.count == 3, let before = answers[0].stringValue.flatMap({ BigUInt(hex: $0)?.uint64 }),
              let found = answers[1].arrayValue, let after = answers[2].stringValue.flatMap({ BigUInt(hex: $0)?.uint64 })
        else { throw TradeStateError.badResponse("eth_getLogs") }
        guard rangeCovered(heights: [before, after], to: to) else { throw TradeStateError.badResponse("fonte atras da faixa") }
        return found
    }

    /// A fonte estava em `to` (ou depois) antes e depois da leitura da faixa.
    static func rangeCovered(heights: [UInt64], to: UInt64) -> Bool {
        !heights.isEmpty && heights.allSatisfy { $0 >= to }
    }

    /// Sem lote, as alturas em pedidos separados: a fonte tem de estar a janela inteira da rede depois de `to`
    /// (`OneInchCancelProver.recentWindow`), a mesma margem que a prova lia pelo hash antes do lote.
    static func fallbackCovered(heights: [UInt64], to: UInt64, chain: Chain) -> Bool {
        let (margin, overflow) = to.addingReportingOverflow(OneInchCancelProver.recentWindow(chain))
        return !overflow && rangeCovered(heights: heights, to: margin)
    }

    func orderFilledLogs(blockHash: String) async throws -> [[JSONValue]] {
        try await logs(["blockHash": .string(blockHash)])
    }

    private func logs(_ range: [String: JSONValue]) async throws -> [[JSONValue]] {
        let chain = self.chain, reader = self.reader
        var filter = range
        filter["address"] = TradeStateReader.address(contract)
        filter["topics"] = .array(topics)
        let query = filter
        return try await reader.collect(reader.readProviders(chain), count: 2, what: "eth_getLogs") { provider in
            try await reader.rpc(provider, chain: chain, "eth_getLogs", [.object(query)], as: [JSONValue].self)
        }.map(\.1)
    }
}

extension TradeStateReader {
    /// O estado do lado da 1inch de uma ordem: a autorizacao ao contrato da 1inch (igual nas
    /// fontes), o gas do approve exato, o codigo do contrato, a rede e uma faixa nova vazia.
    /// `openSellTotal`: o que as ordens abertas da 1inch do dono ja vendem do token (da API, conferida).
    /// `fee`: os termos da taxa do par (`OneInchClient.feeTerms`, ja conferidos).
    /// `excludingSlots`: as faixas de ordens desta carteira que o app conhece (registros locais e lista da 1inch), que o sorteio evita.
    public func readOneInch(intent: CoWLimitOrderIntent, openSellTotal: BigUInt, fee: OneInchFeeTerms,
                            localNextNonce: UInt64? = nil, excludingSlots: Set<UInt64> = []) async throws -> OneInchChainState {
        // As leituras independentes ao mesmo tempo, esperadas na ordem de antes (`LimitStateCompose.oneInch`).
        let side = try await readOneInchSide(intent: intent, openSellTotal: openSellTotal, localNextNonce: localNextNonce,
                                             excludingSlots: excludingSlots, account: true)
        guard let state = side.state(openSellTotal: openSellTotal, fee: fee) else { throw TradeStateError.badResponse("conta") }
        return state
    }

    /// O gas do `cancelOrders` exato, a taxa L1 e o estado da conta.
    public func readOneInchCancellation(chain: Chain, owner: EVMAddress, call: [UInt8], localNextNonce: UInt64? = nil) async throws -> EVMNetworkState {
        async let gas = gasUsed(chain: chain, calls: [.init(from: owner, to: OneInchProtocol.router, value: 0, data: call)])
        async let l1 = l1DataFee(chain: chain, calldataSize: call.count)
        async let l1Gas = arbitrumL1Gas(chain: chain, to: OneInchProtocol.router, data: call)
        let used = (try await gas).max() ?? 200_000
        return try await network(chain: chain, owner: owner, localNextNonce: localNextNonce, gasEstimate: used + (try await l1Gas),
                                 l1DataFee: try await l1, destinationHasCode: true)
    }
}

extension TradeStateReader {
    /// O que uma ordem aberta deste token pode tirar agora, pelo MAIOR de duas fontes: o saldo e a autorizacao a `spender`
    /// (o VaultRelayer da CoW ou o contrato da 1inch). Serve so para o aviso "sem saldo para executar agora" da lista: com o
    /// maior, o aviso so aparece quando as duas fontes concordam que falta, e nunca esconde uma ordem que ainda pode executar.
    public func tokenFunding(chain: Chain, token: EVMAddress, owner: EVMAddress, spender: EVMAddress) async throws -> (balance: BigUInt, allowance: BigUInt) {
        let readings = try await tokenReadings(chain: chain, token: token, owner: owner, spender: spender)
        return (readings.balances.max() ?? 0, readings.allowances.max() ?? 0)
    }
}

extension DualLimitTwinWatch {
    /// O vigia das gemeas com os leitores de sempre, para a checagem de segundo plano que ja existe (no iOS o arquivo das
    /// ordens nao importa o motor): `filledAmount` pelo menor de duas fontes, a faixa da 1inch pelas duas concordando, e a CoW
    /// so para saber se a ordem dela ainda esta aberta (o aviso da 1inch executada). As mesmas RPCs e a mesma CoW que o app ja
    /// usa, nenhum endereco novo. Nada e enviado. Onde o contrato da 1inch existe (`deployed`), tambem com o interruptor
    /// desligado: as ordens ja estao assinadas.
    public static func live(_ twins: [DualLimitTwin], now: Date = Date(), reader: TradeStateReader = TradeStateReader(),
                            cow: CoWClient = CoWClient()) async -> Report {
        // O prazo pela hora de cada rede (o menor tempo do ultimo bloco de duas fontes), nunca pelo relogio do aparelho: sem
        // ela, o prazo nao aposenta nada (pentest final de 07/12/2026). Uma leitura por rede.
        var times = [String: Date]()
        for chain in Set(twins.compactMap(\.chain)) {
            if let seconds = try? await reader.latestBlockTimestamp(chain: chain) {
                times[chain.id] = Date(timeIntervalSince1970: TimeInterval(seconds))
            }
        }
        var out = [DualLimitTwin]()
        var events = [Event]()
        var open = Set<String>()
        var mayLive = Set<String>()
        for twin in twins {
            // A copia do segundo plano nao guarda o hash da ordem da 1inch nem os cancelamentos: a busca do `OrderFilled` e
            // a prova do cancelamento da CoW ficam com a lista aberta (`EVMTradeEngine.watch`).
            let one = await report(
                [twin], now: now, chainTime: times[twin.chainID],
                filled: { chain, uid in try await reader.cowFilledAmount(chain: chain, uid: uid) },
                slotWord: { chain, owner, slot in try await reader.oneInchSlotWord(chain: chain, owner: owner, slot: slot) },
                cowOpen: { chain, uid in
                    guard let status = try? await cow.order(uid: uid, chain: chain) else { return nil }
                    return status.status == .open && !status.invalidated
                },
                cancelOutcome: { chain, owner, twin in
                    await proof(twin, chain: chain, owner: owner) { hash, tx, base in
                        // Pentest de 16/12/2026, F3: a marca permanente (cancelada contra executada) so com o bloco definitivo
                        // pela politica de antes.
                        try await reader.oneInchCancelOutcome(chain: chain, owner: owner, orderHash: hash, transaction: tx, base: base,
                                                              final: true)
                    }
                }
            )
            out += one.twins
            events += one.events
            open.formUnion(one.oneInchOpen)
            mayLive.formUnion(one.oneInchMayLive)
        }
        return Report(twins: out, events: events, oneInchOpen: open, oneInchMayLive: mayLive, chainTimes: times)
    }

    /// A prova de um registro das gemeas pelo leitor dado: so com o cancelamento do dono e a base guardados. O bloco ainda
    /// nao definitivo, a rede sem resposta ou fontes discordando: sem prova (nil), e a proxima passada tenta de novo.
    public static func proof(_ twin: DualLimitTwin, chain: Chain, owner: EVMAddress,
                             read: @Sendable ([UInt8], String, OneInchCancelBase) async throws -> OneInchCancelOutcome) async -> OneInchCancelProof? {
        guard let tx = twin.oneInchCancelTx, let base = twin.oneInchCancelBase, let hash = Hex.decode(twin.oneInchHash), hash.count == 32
        else { return nil }
        switch try? await read(hash, tx, base) {
        case .cancelledFirst?: return .cancelledFirst
        case .filledFirst?: return .filledFirst
        case .pendingFinality?, nil: return nil
        }
    }
}
