import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// A leitura da faixa da 1inch (revisao de seguranca de 07/12/2026): o contrato le `_raw[x >> 8]` com o `x` recebido
/// (`BitInvalidatorLib.checkSlot`), entao vai o nonce da ordem (`faixa << 8`), e nao a faixa.
@Suite("Leitura da faixa da 1inch")
struct OneInchSlotReadTests {
    @Test("bitInvalidatorForOrder recebe o nonce da ordem (faixa << 8), no contrato da 1inch e no bloco pedido")
    func callEncodesNonce() throws {
        let owner = try EVMAddress("0x00000000000000000000000000000000000000aa")
        let slot: UInt64 = 0x1234_5678
        let params = try TradeStateReader.bitInvalidatorCall(owner: owner, slot: slot, block: "0x10")
        guard case .object(let call) = params[0], case .string(let data)? = call["data"], case .string(let to)? = call["to"] else {
            Issue.record("chamada sem data")
            return
        }
        #expect(to.lowercased() == "0x" + Hex.encode(OneInchProtocol.router.bytes))
        let bytes = try #require(Hex.decode(String(data.dropFirst(2))))
        // seletor (4) + dono (32) + nonce (32)
        #expect(bytes.count == 68)
        #expect(BigUInt(bigEndian: Array(bytes[36..<68])) == BigUInt(slot << 8))
        #expect(params[1] == .string("0x10"))
    }

    @Test("O evento OrderFilled do limit-order-protocol 4 e o seletor de bitInvalidatorForOrder, fixos e conferidos")
    func orderFilledTopic() throws {
        let topic = TradeStateReader.orderFilledTopic
        #expect(topic == "0xfec331350fce78ba658e082a71da20ac9f8d798a99b3c79681c8440cbfe77e07")
        #expect(topic == Hex.encode(Hash.keccak256(Array("OrderFilled(bytes32,uint256)".utf8)), prefix: true))
        let params = try TradeStateReader.bitInvalidatorCall(owner: try EVMAddress("0x00000000000000000000000000000000000000aa"), slot: 1)
        guard case .object(let call) = params[0], case .string(let data)? = call["data"] else {
            Issue.record("chamada sem data")
            return
        }
        #expect(data.lowercased().hasPrefix("0x143e86a7"))
        #expect(Array(Hash.keccak256(Array("bitInvalidatorForOrder(address,uint256)".utf8)).prefix(4)) == [0x14, 0x3e, 0x86, 0xa7])
    }
}

/// A base do cancelamento da 1inch (`TradeStateReader.cancelBase`, build 27, 17/12/2026): a leitura que falha numa altura passa
/// para a seguinte; so a ultima falha sobe; a faixa acabada e a discordancia sobre a faixa sobem na hora.
@Suite("Base do cancelamento da 1inch")
struct OneInchCancelBaseTests {
    struct ReadFailure: Error {}
    final class Reads: @unchecked Sendable {
        let lock = NSLock()
        var asked: [UInt64] = []
        func note(_ number: UInt64) { lock.withLock { asked.append(number) } }
    }

    static func hash(_ number: UInt64) -> String { "0x" + String(repeating: String(format: "%02x", number % 256), count: 32) }

    @Test("Erro de leitura na primeira altura: a seguinte e usada")
    func errorThenDeeper() async throws {
        let reads = Reads()
        let base = try await TradeStateReader.cancelBase(head: 1_000, depths: [2, 6, 12], slotCount: 2, hashes: { number in
            reads.note(number)
            if number == 998 { throw ReadFailure() }
            return [Self.hash(number), Self.hash(number)]
        }, words: { _ in [[0, 0], [0, 0]] })
        #expect(base.number == 994 && base.hash == Self.hash(994))
        #expect(reads.asked == [998, 994])
        // A falha na leitura das faixas tambem passa para a altura seguinte.
        let second = try await TradeStateReader.cancelBase(head: 1_000, depths: [6, 12, 24], slotCount: 1, hashes: { [Self.hash($0), Self.hash($0)] },
                                                           words: { hash in
                                                               if hash == Self.hash(994) { throw ReadFailure() }
                                                               return [[0], [0]]
                                                           })
        #expect(second.number == 988)
    }

    @Test("Todas as alturas falham: o erro sobe")
    func allDepthsFail() async {
        await #expect(throws: ReadFailure.self) {
            _ = try await TradeStateReader.cancelBase(head: 1_000, depths: [2, 6, 12], slotCount: 1, hashes: { _ in throw ReadFailure() },
                                                      words: { _ in [[0], [0]] })
        }
    }

    @Test("Hashes diferentes nas fontes: a altura seguinte")
    func hashDisagreement() async throws {
        let base = try await TradeStateReader.cancelBase(head: 1_000, depths: [2, 6, 12], slotCount: 1, hashes: { number in
            number == 998 ? [Self.hash(1), Self.hash(2)] : [Self.hash(number), Self.hash(number)]
        }, words: { _ in [[0], [0]] })
        #expect(base.number == 994)
    }

    @Test("Faixa acabada e fontes discordando sobre a faixa: sobem na hora, sem procurar mais atras")
    func verdictsRethrown() async {
        let reads = Reads()
        await #expect(throws: OneInchSlotEnded.self) {
            _ = try await TradeStateReader.cancelBase(head: 1_000, depths: [2, 6, 12], slotCount: 2, hashes: { number in
                reads.note(number)
                return [Self.hash(number), Self.hash(number)]
            }, words: { _ in [[0, 1], [0, 1]] })
        }
        #expect(reads.asked == [998])
        await #expect(throws: TradeStateError.badResponse("faixa da 1inch discorda")) {
            _ = try await TradeStateReader.cancelBase(head: 1_000, depths: [2, 6, 12], slotCount: 1, hashes: { [Self.hash($0), Self.hash($0)] },
                                                      words: { _ in [[0], [1]] })
        }
    }

    @Test("Ethereum comeca 2 blocos atras; as redes de blocos rapidos, 6")
    func depthsPerChain() {
        #expect(TradeStateReader.baseDepths(.ethereum) == [2, 6, 12])
        #expect(TradeStateReader.baseDepths(.bnb) == [6, 12, 24])
        #expect(TradeStateReader.baseDepths(.base) == [6, 12, 24])
    }
}

/// A prova do cancelamento da 1inch sem estado historico (revisao de 07/12/2026): recibo nas duas fontes, bloco definitivo,
/// base e bloco do cancelamento na cadeia que vale, e nenhum `OrderFilled` da ordem desde a base.
@Suite("Prova do cancelamento da 1inch")
struct OneInchCancelProofTests {
    static let owner = try! EVMAddress("0x00000000000000000000000000000000000000aa")
    static let hash = [UInt8](repeating: 0x5a, count: 32)
    static let tx = "0x" + String(repeating: "ee", count: 32)
    static let baseHash = "0x" + String(repeating: "b0", count: 32)
    static let cancelHash = "0x" + String(repeating: "c1", count: 32)
    static let base = OneInchCancelBase(number: 1_000, hash: baseHash)

    /// Duas fontes sinteticas. `logs`: por bloco, os hashes de ordem com `OrderFilled`; `disagree`: a segunda fonte diz outra
    /// coisa nos logs. `rangeLimit`: faixa maior que isto e recusada (o limite dos RPCs publicos).
    final class Fake: OneInchProofReading, @unchecked Sendable {
        var receipts: [OneInchCancelReceipt] = [OneInchCancelReceipt(number: 1_010, blockHash: OneInchCancelProofTests.cancelHash),
                                                OneInchCancelReceipt(number: 1_010, blockHash: OneInchCancelProofTests.cancelHash)]
        var heights: [UInt64] = [2_000, 2_000]
        var hashes: [UInt64: [String]] = [1_000: [OneInchCancelProofTests.baseHash, OneInchCancelProofTests.baseHash],
                                          1_010: [OneInchCancelProofTests.cancelHash, OneInchCancelProofTests.cancelHash]]
        var logs: [UInt64: [[UInt8]]] = [:]
        var disagree = false
        var removed = false
        var rangeLimit: UInt64 = .max
        var ranges: [(UInt64, UInt64)] = []
        var cancelBlockLogs: [[UInt8]] = []
        /// F2: os blocos cujo hash uma das fontes ainda nao conhece (o indice atras): a leitura pelo hash falha.
        var unknownToOne: Set<UInt64> = []
        /// F2: a segunda fonte da outro pai a estes blocos.
        var forkedLinks: Set<UInt64> = []
        var linksRead: [UInt64] = []
        var hashReads: [String] = []
        var proofCache: OneInchProofCache?
        var proofCacheKey: String { "teste" }
        /// A janela pelo hash que a fonte pede (nil: a da rede). Auditoria final: com o lote JSON-RPC, `batchWindow`.
        var window: UInt64?
        func recentWindow(_ chain: Chain) async -> UInt64 { window ?? OneInchCancelProver.recentWindow(chain) }
        /// Blocos cujo elo falha uma vez (a caminhada que para no meio).
        var failLinksOnce: Set<UInt64> = []
        /// Blocos que as duas fontes dao com outro hash (outra cadeia, iguais entre si).
        var otherChain: Set<UInt64> = []

        /// O hash sintetico do bloco `number` (o do cancelamento e `cancelHash`).
        /// A base com outro pai (o bloco B0 + 1 nao liga a ela).
        var baseOrphaned = false

        func hash(_ number: UInt64) -> String {
            if number == receipts.first?.number { return receipts.first?.blockHash ?? "" }
            if number == OneInchCancelProofTests.base.number, !baseOrphaned { return OneInchCancelProofTests.baseHash }
            return "0x" + String(repeating: "0", count: 48) + String(format: "%016llx", number)
        }

        /// Uma vez discordando nos logs pelo hash (N3: a discordancia nunca fica guardada).
        var disagreeOnce = false
        let lock = NSLock()

        func blockLinks(_ number: UInt64) async throws -> [OneInchBlockLink] {
            let fail = lock.withLock { () -> Bool in
                linksRead.append(number)
                return failLinksOnce.remove(number) != nil
            }
            if fail { throw TradeStateError.badResponse("limite") }
            let link = lock.withLock { otherChain.contains(number) }
                ? OneInchBlockLink(hash: "0x" + String(repeating: "ab", count: 32), parent: hash(number - 1))
                : OneInchBlockLink(hash: hash(number), parent: hash(number - 1))
            let other = forkedLinks.contains(number) ? OneInchBlockLink(hash: hash(number), parent: "0x" + String(repeating: "f0", count: 32)) : link
            return [link, other]
        }

        func receipts(_ transaction: String, owner: EVMAddress) async throws -> [OneInchCancelReceipt] { receipts }
        func finalHeights(_ policy: OneInchFinality.Policy) async throws -> [UInt64] { heights }
        func blockHashes(_ number: UInt64) async throws -> [String] { hashes[number] ?? ["0x" + String(repeating: "00", count: 32), "0x" + String(repeating: "00", count: 32)] }

        func log(_ hash: [UInt8]) -> JSONValue {
            .object(["address": .string("0x" + Hex.encode(OneInchProtocol.router.bytes)),
                     "topics": .array([.string(TradeStateReader.orderFilledTopic)]),
                     "data": .string("0x" + Hex.encode(hash) + String(repeating: "0", count: 64)),
                     "removed": .bool(removed)])
        }

        func orderFilledLogs(from: UInt64, to: UInt64) async throws -> [[JSONValue]] {
            if to - from + 1 > rangeLimit { throw TradeStateError.badResponse("faixa grande") }
            ranges.append((from, to))
            let found = logs.filter { (from...to).contains($0.key) }.flatMap(\.value).map(log)
            return [found, disagree ? [] : found]
        }

        func orderFilledLogs(blockHash: String) async throws -> [[JSONValue]] {
            lock.withLock { hashReads.append(blockHash) }
            if blockHash == receipts.first?.blockHash {
                let found = cancelBlockLogs.map(log)
                return [found, found]
            }
            guard let number = UInt64(blockHash.dropFirst(2), radix: 16), hash(number) == blockHash else {
                throw TradeStateError.badResponse("bloco desconhecido")
            }
            if unknownToOne.contains(number) { throw TradeStateError.badResponse("bloco desconhecido") }
            let found = (logs[number] ?? []).map(log)
            let once = lock.withLock { () -> Bool in
                guard disagreeOnce, !found.isEmpty else { return false }
                disagreeOnce = false
                return true
            }
            if once { return [found, []] }
            return [found, disagree ? [] : found]
        }
    }

    static func outcome(_ fake: Fake, chain: Chain = .base) async throws -> OneInchCancelOutcome {
        try await OneInchCancelProver.outcome(fake, chain: chain, owner: owner, orderHash: hash, transaction: tx, base: base)
    }

    @Test("Nenhuma execucao da ordem desde a base, com o bloco definitivo: cancelada antes")
    func cancelledFirst() async throws {
        let fake = Fake()
        // Execucoes de outras ordens no meio nao contam.
        fake.logs = [1_005: [[UInt8](repeating: 0x11, count: 32)]]
        #expect(try await Self.outcome(fake) == .cancelledFirst)
        // F2: perto do cancelamento, nada por faixa numerada; B0 + 1 ate N - 1 pelo hash, ligados a N pelo pai.
        #expect(fake.ranges.isEmpty)
        #expect(Set(fake.linksRead) == Set(1_001...1_010))
        #expect(Set(fake.hashReads) == Set((1_001...1_009).map(fake.hash) + [Self.cancelHash]))
    }

    @Test("F2: os ultimos blocos antes do cancelamento pelo hash; a fonte com o indice atras e erro, nunca lista vazia")
    func headBlocksByHash() async throws {
        func far() -> Fake {
            let fake = Fake()
            fake.receipts = [OneInchCancelReceipt(number: 3_500, blockHash: Self.cancelHash), OneInchCancelReceipt(number: 3_500, blockHash: Self.cancelHash)]
            fake.hashes[3_500] = [Self.cancelHash, Self.cancelHash]
            fake.heights = [3_500, 3_500]
            return fake
        }
        // A execucao num dos 64 blocos antes de N: achada pelo hash, e nenhuma faixa numerada chega perto de N.
        let filled = far()
        filled.logs = [3_480: [Self.hash]]
        #expect(try await Self.outcome(filled) == .filledFirst)
        let window = OneInchCancelProver.recentWindow(.base)
        #expect(window >= 150)
        #expect(filled.ranges.allSatisfy { $0.1 <= 3_500 - window - 1 })
        #expect(filled.ranges.last?.1 == 3_500 - window - 1)
        // Uma fonte que ainda nao tem o bloco no indice: erro (a espera le de novo), nunca "cancelada antes".
        let lagging = far()
        lagging.logs = [3_480: [Self.hash]]
        lagging.unknownToOne = [3_480]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(lagging) }
        let laggingEmpty = far()
        laggingEmpty.unknownToOne = [3_499]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(laggingEmpty) }
        // As fontes com pais diferentes num bloco recente (cadeias diferentes): erro.
        let forked = far()
        forked.forkedLinks = [3_470]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(forked) }
        // Tudo limpo: cancelada antes.
        #expect(try await Self.outcome(far()) == .cancelledFirst)
        // A janela chega a base: o pai de B0 + 1 tem de ser a base.
        let orphan = Fake()
        orphan.baseOrphaned = true
        orphan.hashes[1_000] = [Self.baseHash, Self.baseHash]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(orphan) }
        // A janela por rede: uns 5 minutos de blocos, com teto nas de bloco curto.
        #expect(OneInchCancelProver.recentWindow(.ethereum) == 64 && OneInchCancelProver.recentWindow(.arbitrum) == 256)
        // A faixa numerada so vale da fonte que ja estava no fim dela, antes e depois da leitura.
        #expect(LiveOneInchProof.rangeCovered(heights: [3_400, 3_401], to: 3_400))
        #expect(!LiveOneInchProof.rangeCovered(heights: [3_399, 3_401], to: 3_400))
        #expect(!LiveOneInchProof.rangeCovered(heights: [3_401, 3_399], to: 3_400))
    }

    @Test("N3: a discordancia das fontes nunca fica guardada; a leitura seguinte decide")
    func disagreementNotCached() async throws {
        let fake = Fake()
        fake.proofCache = OneInchProofCache()
        fake.logs = [1_004: [Self.hash]]
        fake.disagreeOnce = true
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(fake) }
        #expect(try await Self.outcome(fake) == .filledFirst)
    }

    @Test("Auditoria final: com o lote JSON-RPC a janela pelo hash e curta (64), e a caminhada que parou recomeca de onde parou")
    func batchWindowAndPartialWalk() async throws {
        func far() -> Fake {
            let fake = Fake()
            fake.receipts = [OneInchCancelReceipt(number: 3_500, blockHash: Self.cancelHash), OneInchCancelReceipt(number: 3_500, blockHash: Self.cancelHash)]
            fake.hashes[3_500] = [Self.cancelHash, Self.cancelHash]
            fake.heights = [3_500, 3_500]
            return fake
        }
        // Arbitrum sem lote: a janela larga (256 blocos pelo hash, com as duas fontes).
        let wide = far()
        #expect(try await Self.outcome(wide, chain: .arbitrum) == .cancelledFirst)
        #expect(wide.linksRead.count == 257)
        // Com o lote: 64, e a faixa numerada vai ate N - 65.
        let narrow = far()
        narrow.window = OneInchCancelProver.batchWindow(.ethereum)
        #expect(try await Self.outcome(narrow, chain: .arbitrum) == .cancelledFirst)
        #expect(narrow.linksRead.count == 65)
        #expect(narrow.ranges.last?.1 == 3_500 - 65)
        // A caminhada que falha num bloco: a segunda tentativa le so o que faltou (os elos lidos ficaram guardados).
        let partial = far()
        partial.window = OneInchCancelProver.batchWindow(.ethereum)
        partial.proofCache = OneInchProofCache()
        partial.failLinksOnce = [3_460]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(partial, chain: .arbitrum) }
        let first = partial.linksRead.count
        #expect(try await Self.outcome(partial, chain: .arbitrum) == .cancelledFirst)
        #expect(partial.linksRead.count - first < 65)
        // Elos guardados que nao ligam (outra cadeia): apagados, e a proxima tentativa le tudo de novo.
        let forked = far()
        forked.window = OneInchCancelProver.batchWindow(.ethereum)
        forked.proofCache = OneInchProofCache()
        forked.otherChain = [3_470]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(forked, chain: .arbitrum) }
        forked.otherChain = []
        let before = forked.linksRead.count
        #expect(try await Self.outcome(forked, chain: .arbitrum) == .cancelledFirst)
        #expect(forked.linksRead.count - before == 65)
    }

    @Test("Auditoria do delta: com o lote, 64 so onde 64 blocos sao uns 2 minutos; Arbitrum e BNB ficam com a janela da rede")
    func batchWindowPerChain() throws {
        let bnb = try #require(Chain.all.first { $0.evmChainID == 56 })
        #expect(OneInchCancelProver.batchWindow(.arbitrum) == OneInchCancelProver.recentWindow(.arbitrum))
        #expect(OneInchCancelProver.batchWindow(.arbitrum) == 256)
        #expect(OneInchCancelProver.batchWindow(bnb) == 256)
        #expect(OneInchCancelProver.batchWindow(.ethereum) == 64)
        #expect(OneInchCancelProver.batchWindow(.base) == 64)
    }

    @Test("Auditoria final: o lote JSON-RPC so vale com os ids dele; a recusa do lote volta como nao aceito; as alturas cobrem a faixa")
    func jsonRPCBatch() throws {
        func data(_ text: String) -> Data { Data(text.utf8) }
        let ids = [7, 8, 9]
        // Fora de ordem, cada id uma vez: na ordem das chamadas.
        let ok = try JSONRPC.batchAnswers(data(#"[{"id":9,"result":"0x20"},{"id":7,"result":"0x1f"},{"id":8,"result":[]}]"#), ids: ids)
        #expect(ok == .answers([.string("0x1f"), .array([]), .string("0x20")]))
        // Id de fora, repetido, faltando: erro (nunca respostas de outro pedido).
        #expect(throws: (any Error).self) { try JSONRPC.batchAnswers(data(#"[{"id":7,"result":"0x1"},{"id":8,"result":[]},{"id":10,"result":"0x1"}]"#), ids: ids) }
        #expect(throws: (any Error).self) { try JSONRPC.batchAnswers(data(#"[{"id":7,"result":"0x1"},{"id":7,"result":"0x1"},{"id":9,"result":"0x1"}]"#), ids: ids) }
        #expect(throws: (any Error).self) { try JSONRPC.batchAnswers(data(#"[{"id":7,"result":"0x1"},{"id":8,"result":[]}]"#), ids: ids) }
        // A recusa do lote: um erro no lugar da lista, ou so erros.
        #expect(try JSONRPC.batchAnswers(data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"batch not supported"}}"#), ids: ids) == .unsupported)
        #expect(try JSONRPC.batchAnswers(data(#"[{"id":7,"error":{"code":-32600,"message":"no"}},{"id":8,"error":{"code":-32600,"message":"no"}}]"#), ids: ids) == .unsupported)
        // Uma chamada com erro e as outras respondidas: o erro dela.
        #expect(throws: JSONRPC.RPCError.self) { try JSONRPC.batchAnswers(data(#"[{"id":7,"result":"0x1"},{"id":8,"error":{"code":-32005,"message":"range"}},{"id":9,"result":"0x1"}]"#), ids: ids) }
        // As alturas do lote: as duas pelo menos `to`.
        #expect(try LiveOneInchProof.batchedLogs([.string("0x64"), .array([]), .string("0x65")], to: 100) == [])
        #expect(throws: (any Error).self) { try LiveOneInchProof.batchedLogs([.string("0x63"), .array([]), .string("0x65")], to: 100) }
        #expect(throws: (any Error).self) { try LiveOneInchProof.batchedLogs([.string("0x64"), .string("x"), .string("0x65")], to: 100) }
        // Sem lote: a fonte tem de estar a janela inteira da rede depois de `to`.
        let margin = OneInchCancelProver.recentWindow(.arbitrum)
        #expect(!LiveOneInchProof.fallbackCovered(heights: [100 + margin - 1, 100 + margin], to: 100, chain: .arbitrum))
        #expect(LiveOneInchProof.fallbackCovered(heights: [100 + margin, 100 + margin], to: 100, chain: .arbitrum))
        #expect(!LiveOneInchProof.fallbackCovered(heights: [.max, .max], to: .max - 1, chain: .arbitrum))
    }

    @Test("F2: o que nao muda (logs pelo hash, a cadeia abaixo de N) e lido uma vez para as ordens do mesmo cancelamento")
    func proofCache() async throws {
        let fake = Fake()
        fake.proofCache = OneInchProofCache()
        #expect(try await Self.outcome(fake) == .cancelledFirst)
        let links = fake.linksRead.count, reads = fake.hashReads.count
        #expect(links == 10 && reads == 10)
        // N5: provas ao mesmo tempo da mesma transacao fazem uma caminhada so.
        let shared = Fake()
        shared.proofCache = OneInchProofCache()
        async let one = Self.outcome(shared)
        async let two = Self.outcome(shared)
        _ = try await (one, two)
        #expect(shared.linksRead.count == 10)
        #expect(try await Self.outcome(fake) == .cancelledFirst)
        #expect(fake.linksRead.count == links && fake.hashReads.count == reads)
    }

    @Test("A execucao da ordem entre a base e o cancelamento, ou no bloco dele: executou antes")
    func filledFirst() async throws {
        let between = Fake()
        between.logs = [1_004: [Self.hash]]
        #expect(try await Self.outcome(between) == .filledFirst)
        let sameBlock = Fake()
        sameBlock.cancelBlockLogs = [Self.hash]
        #expect(try await Self.outcome(sameBlock) == .filledFirst)
        // O log removido por reorganizacao nao conta.
        let removed = Fake()
        removed.logs = [1_004: [Self.hash]]
        removed.removed = true
        #expect(try await Self.outcome(removed) == .cancelledFirst)
    }

    @Test("B1: o bloco do cancelamento ainda nao definitivo numa das fontes: espera, nada decidido")
    func pendingFinality() async throws {
        let fake = Fake()
        fake.heights = [2_000, 1_009]
        #expect(try await Self.outcome(fake) == .pendingFinality)
        fake.heights = [1_010, 1_010]
        #expect(try await Self.outcome(fake) == .cancelledFirst)
        // Regra de 16/12/2026: o recibo minerado basta. A altura de cada fonte e o ultimo bloco dela, em toda rede.
        for chain in [Chain.ethereum, .base, .arbitrum, .polygon, .bnb, .avalanche, .linea] {
            let policy = OneInchFinality.policy(chain)
            #expect(policy.tag == nil && policy.confirmations == 0)
            #expect(OneInchFinality.height(tagged: nil, latest: 1_000, policy: policy) == 1_000)
        }
        // O bloco do recibo ja nas duas fontes: decide na hora (sem esperar o `safe`).
        fake.heights = [1_010, 1_010]
        #expect(try await Self.outcome(fake) == .cancelledFirst)
    }

    @Test("B1: recibos, blocos e logs das fontes tem de concordar; a base e o cancelamento na cadeia que vale")
    func sourcesMustAgree() async throws {
        // Recibos em blocos diferentes (uma fonte numa cadeia reorganizada).
        let split = Fake()
        split.receipts = [OneInchCancelReceipt(number: 1_010, blockHash: Self.cancelHash),
                          OneInchCancelReceipt(number: 1_010, blockHash: "0x" + String(repeating: "c2", count: 32))]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(split) }
        // Um recibo so: sem prova.
        let lone = Fake()
        lone.receipts = [lone.receipts[0]]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(lone) }
        // O bloco do cancelamento mudou de hash depois do recibo (reorganizacao).
        let reorg = Fake()
        reorg.hashes[1_010] = [Self.cancelHash, "0x" + String(repeating: "c3", count: 32)]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(reorg) }
        // A base saiu da cadeia.
        let baseGone = Fake()
        baseGone.hashes[1_000] = ["0x" + String(repeating: "b1", count: 32), "0x" + String(repeating: "b1", count: 32)]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(baseGone) }
        // As fontes discordam nos logs.
        let logs = Fake()
        logs.logs = [1_004: [Self.hash]]
        logs.disagree = true
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(logs) }
        // O cancelamento antes da base (nao pode ser): sem prova.
        let early = Fake()
        early.receipts = [OneInchCancelReceipt(number: 999, blockHash: Self.cancelHash), OneInchCancelReceipt(number: 999, blockHash: Self.cancelHash)]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(early) }
    }

    @Test("M3: os logs por faixas limitadas; a faixa recusada pelo RPC e dividida; longa demais, sem prova")
    func chunkedLogs() async throws {
        let fake = Fake()
        fake.receipts = [OneInchCancelReceipt(number: 3_500, blockHash: Self.cancelHash), OneInchCancelReceipt(number: 3_500, blockHash: Self.cancelHash)]
        fake.hashes[3_500] = [Self.cancelHash, Self.cancelHash]
        fake.heights = [4_000, 4_000]
        fake.logs = [3_200: [Self.hash]]
        fake.rangeLimit = 500
        #expect(try await Self.outcome(fake) == .filledFirst)
        #expect(fake.ranges.allSatisfy { $0.1 - $0.0 + 1 <= 500 })
        #expect(fake.ranges.first?.0 == 1_001)
        // Mais que o maximo de blocos: sem prova.
        let far = Fake()
        let n = Self.base.number + OneInchCancelProver.maxSpan + 1
        far.receipts = [OneInchCancelReceipt(number: n, blockHash: Self.cancelHash), OneInchCancelReceipt(number: n, blockHash: Self.cancelHash)]
        far.hashes[n] = [Self.cancelHash, Self.cancelHash]
        far.heights = [n, n]
        await #expect(throws: (any Error).self) { _ = try await Self.outcome(far) }
    }
}
