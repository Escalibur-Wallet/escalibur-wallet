import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// Os vereditos do acompanhamento depois do envio (pentest final, lote A): "venceu" e "falhou" so com todos os
/// operadores, "confirmada" com dois, e nada decidido por uma fonte so.
@Suite("Acompanhamento depois do envio: vereditos com varios operadores")
struct FollowUpVerdictTests {
    // MARK: Polkadot

    static let missing = "0x" + String(repeating: "cd", count: 32)
    /// O nonce gravado em storage-dono.json (os 4 primeiros bytes, e5 01 00 00).
    static let recordedNonce: UInt32 = 485

    /// A conta do dono com o nonce 486, como um provedor que ja ve o numero usado.
    static func advancedStorage() throws -> Data {
        let recorded = String(decoding: try PolkadotRecorded.data("storage-dono"), as: UTF8.self)
        let advanced = recorded.replacingOccurrences(of: "\"0xe5010000", with: "\"0xe6010000")
        #expect(advanced != recorded)
        return Data(advanced.utf8)
    }

    static func expiring(_ transport: FixtureTransport) async -> PolkadotReader {
        let reader = PolkadotRecorded.reader(transport)
        await reader.track(missing, birth: PolkadotRecorded.checkpointNumber - 70, death: PolkadotRecorded.checkpointNumber - 40,
                           sender: PolkadotRecorded.address(PolkadotRecorded.owner), nonce: recordedNonce)
        return reader
    }

    @Test("A4 Polkadot: venceu so com todos os operadores vendo o numero da conta parado; um que discorda segura")
    func polkadotExpiredNeedsEveryone() async throws {
        // Os tres de acordo: venceu.
        #expect(try await Self.expiring(PolkadotRecorded.transport()).status(of: Self.missing) == .failed(reason: "expired"))
        // Dois dizem parado e o terceiro ja ve o numero usado: antes dois bastavam; agora, pendente.
        let advanced = try Self.advancedStorage()
        let split = PolkadotRecorded.transport(override: { host, method, _ in host == "c.test" && method == "state_getStorage" ? advanced : nil })
        #expect(try await Self.expiring(split).status(of: Self.missing) == .pending)
        let owner = PolkadotRecorded.address(PolkadotRecorded.owner)
        #expect(try await PolkadotRecorded.reader(split).status(sender: owner, nonce: Self.recordedNonce, death: PolkadotRecorded.checkpointNumber - 40) == .pending)
        // Dois ja veem o numero usado: o numero foi usado, nunca "nada saiu".
        let used = PolkadotRecorded.transport(override: { host, method, _ in host != "a.test" && method == "state_getStorage" ? advanced : nil })
        #expect(try await Self.expiring(used).status(of: Self.missing) == .failed(reason: "nonceUsed"))
        // Um operador para quem o numero do bloco de referencia tem outro hash (os outros dois fixaram um bloco que ele nao
        // reconhece naquela altura): nao e "todos", pendente.
        let other = rpcResult("\"0x" + String(repeating: "ab", count: 32) + "\"")
        let forked = PolkadotRecorded.transport(override: { host, method, params in
            guard host == "c.test", method == "chain_getBlockHash", case .number(let text)? = params.first,
                  UInt64(text) == PolkadotRecorded.checkpointNumber else { return nil }
            return other
        })
        #expect(try await Self.expiring(forked).status(of: Self.missing) == .pending)
        // So dois operadores respondendo sobre a conta: menos que o piso de tres, pendente.
        let two = PolkadotRecorded.transport(override: { host, method, _ in
            if host == "c.test", method == "state_getStorage" { throw HTTPClient.Failure.timeout }
            return nil
        })
        #expect(try await Self.expiring(two).status(of: Self.missing) == .pending)
        // Sem a conta e o numero anotados nao ha prova: a varredura sozinha nunca diz "venceu".
        let bare = PolkadotRecorded.reader(PolkadotRecorded.transport())
        await bare.track(Self.missing, birth: PolkadotRecorded.checkpointNumber - 70, death: PolkadotRecorded.checkpointNumber - 40)
        #expect(try await bare.status(of: Self.missing) == .pending)
    }

    /// Poe o dono no banco do disjuntor, como depois de um 429 de minutos antes.
    static func bench(_ pool: ProviderPool, _ name: String) async {
        guard let provider = await pool.providers.first(where: { $0.name == name }) else { Issue.record("sem o provedor \(name)"); return }
        await pool.reportFailure(provider, error: HTTPClient.Failure.status(429))
        #expect(await pool.benched(provider) != nil)
    }

    /// No molde de `UnsettledVerdictLookupTests.benchedOwnerIsAsked` (XRPL, Tron e Sui): o "todos" do veredito negativo pergunta
    /// tambem a quem esta no banco do disjuntor (`ProviderPool.everyone`). Antes, na NEAR, na Aptos e na Polkadot, o `everyoneSays`
    /// recebia so os disponiveis: com tres donos e um no banco, respondiam dois, abaixo do piso de tres, e "venceu" nunca fechava.
    // Limite de 10 minutos, o da suite para travamento (17/12/2026): na suite inteira em paralelo, o tempo do teste conta a fila
    // do pool cooperativo (de 40 a 100 s com a maquina carregada, para menos de 1 s de trabalho), e 1 ou 2 minutos falhavam a toa.
    @Test("Revisao de 08/12/2026: o terceiro dono no banco do disjuntor tambem e perguntado, e a vencida fecha (NEAR, Aptos e Polkadot)",
          .timeLimit(.minutes(10)))
    func benchedOwnerIsAsked() async throws {
        // Polkadot: os tres veem o numero da conta parado; o terceiro esta no banco.
        let polkadot = await Self.expiring(PolkadotRecorded.transport())
        await Self.bench(polkadot.pool, "c")
        #expect(try await polkadot.status(of: Self.missing) == .failed(reason: "expired"))
        // O dono no banco que discorda continua segurando: pendente, como com ele disponivel.
        let advanced = try Self.advancedStorage()
        let split = await Self.expiring(PolkadotRecorded.transport(override: { host, method, _ in
            host == "c.test" && method == "state_getStorage" ? advanced : nil
        }))
        await Self.bench(split.pool, "c")
        #expect(try await split.status(of: Self.missing) == .pending)

        // NEAR: os tres, cada um no bloco final dele, ja passaram da validade sem conhecer a transacao; o terceiro esta no banco.
        let unknown = "4Pe8YAruRSTPphJ6aiMQMLyfqCQzo8d5H7XLbeyMKsEj"
        let near = NEARRecorded.reader(NEARRecorded.transport())
        await near.track(unknown, signer: NEARRecorded.owner, height: NEARRecorded.checkpointHeight - NEARRules.validityBlocks - 10)
        await Self.bench(near.pool, "c")
        #expect(try await near.status(of: unknown) == .failed(reason: "expired"))

        // Aptos: os tres nao conhecem a transacao e ja passaram da validade no ledger deles; o terceiro esta no banco.
        let aptos = AptosRecorded.reader(try AptosRecorded.Transport())
        await Self.bench(aptos.pool, "aptoslabs")
        let missingAptos = "0x" + String(repeating: "ab", count: 32)
        #expect(try await aptos.status(of: missingAptos, expiresAt: AptosRecorded.recording.hora - 60) == .failed(reason: "expired"))
    }

    @Test("A3 Polkadot: o bloco da varredura em dois RPCs; um operador so mostrando (ou escondendo) a transacao nao decide")
    func polkadotBlockFromTwo() async throws {
        let empty = rpcResult("{\"block\":{\"header\":{},\"extrinsics\":[]}}")
        func reader(_ lying: Set<String>) async -> PolkadotReader {
            let transport = PolkadotRecorded.transport(override: { host, method, params in
                guard lying.contains(host), method == "chain_getBlock", case .string(let hash)? = params.first,
                      hash == PolkadotRecorded.transferBlockHash else { return nil }
                return empty
            })
            let reader = PolkadotRecorded.reader(transport)
            await reader.track(PolkadotRecorded.signedID, birth: PolkadotRecorded.transferBlock - 1, death: PolkadotRecorded.transferBlock + 100)
            return reader
        }
        // Um esconde a transacao: os outros dois fecham, e ela e achada.
        #expect(try await reader(["a.test"]).status(of: PolkadotRecorded.signedID)
            == .confirmed(block: PolkadotRecorded.transferBlock, confirmations: nil))
        // So um a mostra: os dois que fecham dizem que o bloco nao a tem, e ela nao e achada ali (antes, o primeiro que
        // respondia decidia sozinho).
        #expect(try await reader(["b.test", "c.test"]).status(of: PolkadotRecorded.signedID) == .pending)
    }

    @Test("A6 Polkadot: o finalizado da varredura e o menor de dois provedores, perto um do outro")
    func polkadotFinalizedFromTwo() async throws {
        // O primeiro provedor diz um finalizado muito alem dos outros: a leitura e recusada, e nada e decidido por ele.
        let far = rpcResult("{\"number\":\"0x\(String(PolkadotRecorded.checkpointNumber + 5_000, radix: 16))\"}")
        let transport = PolkadotRecorded.transport(override: { host, method, _ in host == "a.test" && method == "chain_getHeader" ? far : nil })
        let reader = PolkadotRecorded.reader(transport)
        await reader.track(Self.missing, birth: PolkadotRecorded.checkpointNumber - 10, death: PolkadotRecorded.checkpointNumber + 100)
        await #expect(throws: ReaderError.providersDisagree(field: "chain_getFinalizedHead")) { _ = try await reader.status(of: Self.missing) }
    }

    // MARK: XRP Ledger

    static let xrplHash = "AA422A0AF62C58042BE3A243954CC1BD2560E2345F475E577F8E21F4D455BEA5"

    /// `tx` nao achado com a busca completa na faixa pedida: o que o leitor le como vencida.
    static func searchedAll() throws -> Data {
        guard case .object(var root) = try ReaderFixtures.json("xrpl", "tx-nao-achado"), case .object(var result)? = root["result"] else {
            throw ReaderError.malformed(field: "fixture")
        }
        result["searched_all"] = .bool(true)
        root["result"] = .object(result)
        return StrictJSON.object(root).serialized
    }

    @Test("A4 XRP Ledger: vencida so com todos os operadores, e pelo menos tres; dois de tres ficam pendentes")
    func xrplExpiredNeedsEveryone() async throws {
        let expired = try Self.searchedAll()
        let notFound = try ReaderFixtures.data("xrpl", "tx-nao-achado")
        func status(_ perHost: [String: [String: Data]], down: Set<String> = []) async throws -> TransactionStatus {
            let transport = try XRPLReaderTests.plainTransport(perHost: perHost, down: down)
            let reader = XRPLReader(transport: transport, providers: testProviders("rippled", "clio", "terceiro"))
            return try await reader.status(of: Self.xrplHash, lastLedgerSequence: 106_836_800)
        }
        let all = ["rippled.test": ["tx": expired], "clio.test": ["tx": expired], "terceiro.test": ["tx": expired]]
        #expect(try await status(all) == .failed(reason: "expired"))
        // Os dois primeiros dizem vencida e o terceiro ainda nao fechou a busca (ou ve a transacao validada): ninguem sabe
        // ainda. E leitura que falhou, e nao "pendente": a tela segue perguntando do mesmo jeito, e o registro dos envios sem
        // resposta fica em "sem resposta" (a conta segurada) em vez de "a rede conhece" (revisao de 08/12/2026).
        let unsettled = ReaderError.notEnoughProviders(needed: 3, got: 2)
        await #expect(throws: unsettled) {
            _ = try await status(["rippled.test": ["tx": expired], "clio.test": ["tx": expired], "terceiro.test": ["tx": notFound]])
        }
        await #expect(throws: unsettled) { _ = try await status(["rippled.test": ["tx": expired], "clio.test": ["tx": expired]]) }
        // O terceiro fora do ar: dois respondendo nao sao "todos" numa lista de tres.
        await #expect(throws: unsettled) { _ = try await status(all, down: ["terceiro.test"]) }
        // "Confirmada" continua com dois.
        #expect(try await status([:], down: ["terceiro.test"]) == .confirmed(block: 106_836_736, confirmations: nil))
    }

    // MARK: Cardano

    /// Marca quando a ponta ja foi lida.
    final class TipSeen: @unchecked Sendable {
        private let lock = NSLock()
        private var seen = false
        func mark() { lock.withLock { seen = true } }
        var value: Bool { lock.withLock { seen } }
    }

    @Test("A5 Cardano: vencida so com folga de slots na ponta e com o status relido depois da ponta")
    func cardanoExpiryOrderAndMargin() async throws {
        let unknown = String(repeating: "0", count: 64)
        let reader = CardanoRecorded.reader(CardanoRecorded.transport())
        // A ponta passou do limite, mas sem a folga: ainda nao venceu.
        #expect(try await reader.status(of: unknown, validUntilSlot: CardanoRecorded.tip - 1) == .notFound)
        #expect(try await reader.status(of: unknown, validUntilSlot: CardanoRecorded.tip - CardanoReader.expiryMarginSlots) == .notFound)
        #expect(try await reader.status(of: unknown, validUntilSlot: CardanoRecorded.tip - CardanoReader.expiryMarginSlots - 1) == .failed(reason: "expired"))

        // A transacao aparece numa fonte entre a primeira leitura do status e a da ponta (entrou no ultimo bloco valido):
        // a releitura depois da ponta a ve, e ela nunca sai como vencida.
        let seen = TipSeen()
        let found = Data(String(decoding: try CardanoRecorded.data("koios-tx_status"), as: UTF8.self)
            .replacingOccurrences(of: CardanoRecorded.knownTx, with: unknown).utf8)
        let inner = CardanoRecorded.transport()
        let racing = FixtureTransport([{ request, body in
            if request.url.host == "api.koios.rest", request.url.lastPathComponent == "tip" { seen.mark() }
            if request.url.host == "api.koios.rest", request.url.lastPathComponent == "tx_status", seen.value { return found }
            return try inner.answer(request, body)
        }])
        #expect(try await CardanoRecorded.reader(racing).status(of: unknown, validUntilSlot: CardanoRecorded.tip - 500) == .pending)
    }

    // MARK: EVM

    @Test("A7 EVM: o gas e a maior de duas estimativas que fecham em 20%; quem diz pouco ou muito demais nao decide")
    func evmGasEstimate() async throws {
        #expect(EVMReader.agreedGasEstimate([21_000, 21_000]) == 21_000)
        #expect(EVMReader.agreedGasEstimate([100_000, 120_000]) == 120_000)
        #expect(EVMReader.agreedGasEstimate([100_000, 120_001]) == nil)
        #expect(EVMReader.agreedGasEstimate([60_000, 100_000]) == nil)
        #expect(EVMReader.agreedGasEstimate([60_000, 100_000, 104_000]) == 104_000)
        #expect(EVMReader.agreedGasEstimate([100_000]) == nil && EVMReader.agreedGasEstimate([]) == nil)

        func gas(_ estimates: [String: UInt64], providers: [String]) async throws -> UInt64 {
            let overrides = estimates.mapValues { ["eth_estimateGas": rpcResult("\"0x\(String($0, radix: 16))\"")] }
            let reader = EVMReaderTests.reader(try EVMReaderTests.transport(overrides: overrides), providers: providers)
            return try await reader.networkState(chain: .ethereum, account: EVMReaderTests.owner, intent: .native(to: EVMReaderTests.destination, amount: 1)).gasEstimate
        }
        // Um provedor diz metade do gas (a transacao sairia com gas de menos): antes valia a menor; agora o terceiro
        // desempata e vale a estimativa dos dois que fecham.
        #expect(try await gas(["a.test": 50_000, "b.test": 100_000, "c.test": 101_000], providers: ["a", "b", "c"]) == 101_000)
        // Dois provedores que nao fecham, sem terceiro: erro de leitura, nada e montado.
        await #expect(throws: ReaderError.providersDisagree(field: "eth_estimateGas")) {
            _ = try await gas(["a.test": 50_000, "b.test": 100_000], providers: ["a", "b"])
        }
        // Dentro da faixa, a maior.
        #expect(try await gas(["a.test": 90_000, "b.test": 100_000], providers: ["a", "b"]) == 100_000)
    }
}
