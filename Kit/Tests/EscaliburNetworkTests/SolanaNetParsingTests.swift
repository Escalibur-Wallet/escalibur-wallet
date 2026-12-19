import EscaliburChains
import EscaliburCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburNetwork

/// Respostas reais dos RPCs publicos, gravadas em 26/09/2026 (FixturesSolana/).
/// Contas: toly.sol (86xC...), o ATA de USDC dele (9SHQ...), os mints de USDC e
/// PYUSD, o programa da Jupiter, um endereco vazio e uma tabela de enderecos usada
/// pela Jupiter (CdAS...). Simulacoes: a troca SOL -> USDC montada pelo planejador
/// para toly.sol e uma transferencia impossivel. Envio: uma transacao assinada por
/// chave descartavel sem saldo, recusada no preflight.
enum SolanaNetFixtures {
    static func data(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "FixturesSolana"))
        return try Data(contentsOf: url)
    }

    static func decode<T: Decodable>(_ name: String, method: String = "fixture", as type: T.Type = T.self) throws -> T {
        try SolanaRPC.decode(try data(name), method: method, as: T.self)
    }

    static let toly = try! SolanaPublicKey(base58: "86xCnPeV69n6t3DnyGvkKobf9FdN2H9oiVDdaMpo2MMY")
    static let tolyUSDC = try! SolanaPublicKey(base58: "9SHQTA66Ekh7ZgMnKWsjxXk6DwXku8przs45E8bcEe38")
    static let usdc = try! SolanaPublicKey(base58: "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v")
    static let pyusd = try! SolanaPublicKey(base58: "2b1kV6DkPAnxd5ixfnxCpjxmKwqjjaYmCZfHsFu24GXo")
}

private typealias N = SolanaNetFixtures

@Suite("Solana rede: destino e mint de duas fontes")
struct SolanaNetTwoSourceTests {
    static let other = try! SolanaPublicKey(base58: "JUP6LkbZbjS1jKKwapdHNy74zcZ3tLUZoi5QNyVTaV4")

    func token(amount: BigUInt, owner: SolanaPublicKey = N.toly, frozen: Bool = false) -> SolanaTokenAccountState {
        SolanaTokenAccountState(address: N.tolyUSDC, program: .token, mint: N.usdc, owner: owner, amount: amount, isFrozen: frozen)
    }

    @Test("Regressao B3: o destino so vale com os dois provedores concordando no tipo e no dono; saldo, o menor")
    func destination() throws {
        typealias R = SolanaNetworkReader
        #expect(try R.mergeDestination(.nonexistent, .nonexistent) == .nonexistent)
        #expect(try R.mergeDestination(.system(lamports: 10), .system(lamports: 7)) == .system(lamports: 7))
        #expect(try R.mergeDestination(.tokenAccount(token(amount: 5)), .tokenAccount(token(amount: 3))) == .tokenAccount(token(amount: 3)))
        #expect(try R.mergeDestination(.programOwned(owner: Self.other), .programOwned(owner: Self.other)) == .programOwned(owner: Self.other))
        // Um provedor que diz "carteira comum" para uma conta de token (ou o contrario)
        // faria o envio ir para o lugar errado: recusa.
        #expect(throws: SolanaInconsistentResponse.self) { try R.mergeDestination(.system(lamports: 1), .tokenAccount(token(amount: 1))) }
        #expect(throws: SolanaInconsistentResponse.self) { try R.mergeDestination(.nonexistent, .programOwned(owner: Self.other)) }
        #expect(throws: SolanaInconsistentResponse.self) {
            try R.mergeDestination(.tokenAccount(token(amount: 1)), .tokenAccount(token(amount: 1, owner: Self.other)))
        }
        #expect(throws: SolanaInconsistentResponse.self) { try R.mergeTokenAccount(.missing, .existing(token(amount: 1))) }
        #expect(throws: SolanaInconsistentResponse.self) {
            try R.mergeTokenAccount(.existing(token(amount: 1)), .existing(token(amount: 1, frozen: true)))
        }
        #expect(try R.mergeTokenAccount(.existing(token(amount: 9)), .existing(token(amount: 4))) == .existing(token(amount: 4)))
    }
}

@Suite("Solana rede: contas vigiadas na troca")
struct SolanaNetGuardedTests {
    @Test("Regressao A2: os ATAs do dono nos mints da lista, fora os dois lados da troca")
    func guardedAccounts() throws {
        // O ATA de USDC de toly.sol e o gravado (9SHQ...): a derivacao e a do Token classico.
        let all = SolanaNetworkReader.guardedAccounts(owner: N.toly, excluding: [])
        #expect(all.contains(N.tolyUSDC))
        #expect(all.count == TokenRegistry.tokens.filter { $0.chainID == Chain.solana.id }.count)
        let withoutUSDC = SolanaNetworkReader.guardedAccounts(owner: N.toly, excluding: [N.usdc])
        #expect(!withoutUSDC.contains(N.tolyUSDC) && withoutUSDC.count == all.count - 1)
    }
}

@Suite("Solana rede: leitura de contas")
struct SolanaNetAccountTests {
    func account(_ name: String) throws -> RPCAccount? {
        try N.decode(name, as: RPCContextualOptional<RPCAccount>.self).value
    }

    @Test("Destino: carteira com lamports exatos (u64, sem passar por Double)")
    func system() throws {
        let destination = try SolanaAccountParser.destination(try account("account-system"), address: N.toly)
        #expect(destination == .system(lamports: BigUInt(1_328_297_670_391)))
    }

    @Test("Destino: conta de token colada, com mint, dono e saldo")
    func tokenAccount() throws {
        let destination = try SolanaAccountParser.destination(try account("account-token"), address: N.tolyUSDC)
        guard case .tokenAccount(let state) = destination else { Issue.record("esperava conta de token"); return }
        #expect(state.mint == N.usdc && state.owner == N.toly && state.program == .token)
        #expect(state.amount == BigUInt(561_367_767) && !state.isFrozen)
    }

    @Test("Destino: programa, mint (nao e conta de token) e endereco nunca usado")
    func others() throws {
        #expect(try SolanaAccountParser.destination(try account("account-program"), address: SolanaProgramID.jupiterV6)
                == .programOwned(owner: try SolanaPublicKey(base58: "BPFLoaderUpgradeab1e11111111111111111111111")))
        #expect(try SolanaAccountParser.destination(try account("account-mint-usdc"), address: N.usdc) == .programOwned(owner: SolanaProgramID.token))
        #expect(try SolanaAccountParser.destination(try account("account-null"), address: N.toly) == .nonexistent)
    }

    @Test("Mint do Token: casas, sem extensoes, conta de 165 bytes")
    func usdcMint() throws {
        let mint = try SolanaAccountParser.mint(fromResponse: try N.data("account-mint-usdc"), address: N.usdc)
        #expect(mint.program == .token && mint.decimals == 6 && mint.extensions.isEmpty && mint.tokenAccountSize == 165)
    }

    @Test("Mint do Token-2022 (PYUSD): delegado permanente; hook sem programa e taxa zero nao contam; ATA de 187 bytes")
    func pyusdMint() throws {
        let mint = try SolanaAccountParser.mint(fromResponse: try N.data("account-mint-pyusd"), address: N.pyusd)
        #expect(mint.program == .token2022 && mint.decimals == 6)
        #expect(mint.extensions == [.permanentDelegate])
        #expect(mint.extensionNames.contains("transferHook") && mint.extensionNames.contains("confidentialTransferMint"))
        // Conferido na cadeia: os ATAs de PYUSD tem 187 bytes (immutableOwner, transferFeeAmount, transferHookAccount).
        #expect(mint.tokenAccountSize == 187)
        #expect(throws: SolanaAccountParseError.notAMint(owner: "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA")) {
            try SolanaAccountParser.mint(fromResponse: try N.data("account-token"), address: N.tolyUSDC)
        }
    }

    @Test("Extensoes: taxa com u64 exato, delegado, hook, congelado, pausado, desconhecida")
    func extensions() throws {
        let json = #"""
        {"jsonrpc":"2.0","id":1,"result":{"context":{"slot":1},"value":{"owner":"TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb","lamports":1,"executable":false,"data":{"program":"spl-token-2022","space":300,"parsed":{"type":"mint","info":{"decimals":9,"extensions":[
          {"extension":"transferFeeConfig","state":{"newerTransferFee":{"epoch":900,"maximumFee":18446744073709551615,"transferFeeBasisPoints":250},"olderTransferFee":{"epoch":800,"maximumFee":5,"transferFeeBasisPoints":100}}},
          {"extension":"permanentDelegate","state":{"delegate":null}},
          {"extension":"transferHook","state":{"authority":null,"programId":"HooK111111111111111111111111111111111111111"}},
          {"extension":"defaultAccountState","state":{"accountState":"frozen"}},
          {"extension":"pausableConfig","state":{"authority":null,"paused":true}},
          {"extension":"metadataPointer","state":{}},
          {"extension":"algoNovo","state":{}}
        ]}}}}}}
        """#
        let mint = try SolanaAccountParser.mint(fromResponse: Data(json.utf8), address: N.pyusd)
        #expect(mint.extensions == [
            .transferFee(basisPoints: 250, maximumFee: BigUInt(UInt64.max)), .transferHook, .defaultAccountStateFrozen, .paused, .unknown("algoNovo"),
        ])
    }

    @Test("Tabela de enderecos: layout, desativada, outro dono, e o acordo entre duas leituras")
    func lookupTable() throws {
        let address = try SolanaPublicKey(base58: "CdASjXYwMVqf4PSq6j3uTrqDRKJoKEP6wtFLXhJYpUCi")
        let raw = try #require(try account("account-alt"))
        let table = try SolanaAccountParser.lookupTable(raw, address: address)
        let bytes = try #require(raw.data.bytes)
        #expect(table.addresses.count == (bytes.count - 56) / 32)
        #expect(table.addresses.count == 252)
        #expect(table.addresses.first == (try SolanaPublicKey(bytes: Array(bytes[56..<88]))))

        var deactivated = bytes
        deactivated[4] = 0x10
        #expect(throws: SolanaAccountParseError.lookupTableDeactivated) { try SolanaAccountParser.lookupTable(bytes: deactivated, address: address) }
        var wrongType = bytes
        wrongType[0] = 2
        #expect(throws: SolanaAccountParseError.notALookupTable) { try SolanaAccountParser.lookupTable(bytes: wrongType, address: address) }
        #expect(throws: SolanaAccountParseError.notALookupTable) { try SolanaAccountParser.lookupTable(try account("account-system"), address: address) }

        let shorter = SolanaAddressLookupTable(address: address, addresses: Array(table.addresses.prefix(200)))
        #expect(SolanaAccountParser.agree(table, table) == table)
        #expect(SolanaAccountParser.agree(table, shorter) == shorter)
        var swapped = table.addresses
        swapped[7] = N.toly
        #expect(SolanaAccountParser.agree(table, SolanaAddressLookupTable(address: address, addresses: swapped)) == nil)
    }
}

@Suite("Solana rede: estado para transacao")
struct SolanaNetStateTests {
    @Test("Blockhash, altura, saldo e rent gravados decodificam exatos")
    func state() throws {
        let latest = try N.decode("latest-blockhash", as: RPCContextual<RPCBlockhash>.self)
        #expect(latest.value.blockhash == "CnKX7V8DmVDN4LHHDxgYgjN9S7HHne1guXASxYHtafRH" && latest.value.lastValidBlockHeight == 428_586_980)
        let epoch = try N.decode("epoch-info", as: RPCEpochInfo.self)
        #expect(epoch.blockHeight == 428_586_960 && epoch.absoluteSlot == 450_547_148)
        #expect(try N.decode("balance", as: RPCContextual<UInt64>.self).value == 1_328_297_670_391)
        #expect(try N.decode("rent-0", as: UInt64.self) == 650_240)
    }

    @Test("Janela do blockhash: o slot no lugar da altura (bug visto num provedor publico) e recusado")
    func window() throws {
        try SolanaNetworkReader.checkWindow(lastValid: 428_586_980, current: 428_586_960)
        // getBlockHeight com commitment devolvia 450547020 (o slot) nesse provedor.
        #expect(throws: SolanaInconsistentResponse.self) { try SolanaNetworkReader.checkWindow(lastValid: 428_586_980, current: 450_547_020) }
        #expect(throws: SolanaInconsistentResponse.self) { try SolanaNetworkReader.checkWindow(lastValid: 428_586_980, current: 428_000_000) }
    }

    @Test("Prioridade: percentil 50 a 75, grampeado; lista gravada da rede principal")
    func priority() throws {
        let fees = try N.decode("prioritization-fees", as: [RPCPrioritizationFee].self).map(\.prioritizationFee)
        #expect(fees.count == 150)
        let sorted = fees.sorted()
        #expect(SolanaAccountParser.priorityFee(fees, percentile: 75) == sorted[112])
        #expect(SolanaAccountParser.priorityFee(fees, percentile: 50) == sorted[74])
        let sample: [UInt64] = [0, 10, 20, 30, 40, 50, 60, 70, 80, 90]
        #expect(SolanaAccountParser.priorityFee(sample, percentile: 50) == 40)
        #expect(SolanaAccountParser.priorityFee(sample, percentile: 75) == 70)
        #expect(SolanaAccountParser.priorityFee(sample, percentile: 99) == 70)
        #expect(SolanaAccountParser.priorityFee(sample, percentile: 1) == 40)
        #expect(SolanaAccountParser.priorityFee([], percentile: 75) == 0)
    }

    @Test("Simulacao gravada da troca SOL -> USDC: sucesso, consumo e contas do dono")
    func simulationOK() throws {
        let value = try N.decode("simulate-swap-ok", as: RPCContextual<RPCSimulation>.self).value
        let outcome = try SolanaNetworkReader.outcome(value, accounts: [N.toly, N.tolyUSDC])
        #expect(outcome.succeeded)
        #expect(outcome.unitsConsumed == 143_739)
        #expect(outcome.suggestedComputeUnitLimit == 158_113)
        #expect(outcome.accounts[0].lamports == 1_328_291_003_196 && outcome.accounts[0].programOwner == SolanaProgramID.system)
        #expect(outcome.accounts[1].tokenMint == N.usdc && outcome.accounts[1].tokenOwner == N.toly)
        #expect((outcome.accounts[1].tokenAmount ?? 0) > 561_367_767)
    }

    @Test("Simulacao gravada que falha: erro em texto, conta nula")
    func simulationFail() throws {
        let value = try N.decode("simulate-fail", as: RPCContextual<RPCSimulation>.self).value
        let outcome = try SolanaNetworkReader.outcome(value, accounts: [N.toly])
        #expect(!outcome.succeeded)
        #expect(outcome.error == #"{"InstructionError":[0,{"Custom":1}]}"#)
        #expect(outcome.accounts == [.missing(N.toly)])
        #expect(throws: SolanaInconsistentResponse.self) { try SolanaNetworkReader.outcome(value, accounts: [N.toly, N.usdc]) }
    }
}

@Suite("Solana rede: transmissao e acompanhamento")
struct SolanaNetBroadcastTests {
    static let signed = SignedTransaction(chainID: "solana", raw: [1, 2, 3], encoded: "AQID", id: "SigDaTransacao")

    @Test("Erro de preflight gravado vira SolanaRPCError -32002")
    func preflightFixture() throws {
        #expect(throws: SolanaRPCError(code: -32002, message: "Transaction simulation failed: Attempt to debit an account but found no record of a prior credit.")) {
            _ = try N.decode("send-preflight-error", method: "sendTransaction", as: String.self)
        }
    }

    @Test("Dois provedores: basta um aceitar; id diferente e recusa; ja processada conta como aceita")
    func receipt() throws {
        let preflight = SolanaRPCError(code: -32002, message: "Transaction simulation failed: insufficient funds")
        let ok = try SolanaBroadcaster.receipt(for: Self.signed, outcomes: [("a", .success("SigDaTransacao")), ("b", .failure(preflight))])
        #expect(ok.acceptedBy == ["a"] && ok.rejections["b"] != nil && ok.signature == "SigDaTransacao")
        #expect(throws: SolanaBroadcastError.preflightFailed(preflight.message)) {
            try SolanaBroadcaster.receipt(for: Self.signed, outcomes: [("a", .failure(preflight)), ("b", .failure(preflight))])
        }
        #expect(throws: SolanaBroadcastError.rejected(["a": "id diferente: OutroId"])) {
            try SolanaBroadcaster.receipt(for: Self.signed, outcomes: [("a", .success("OutroId"))])
        }
        // Um recusa na simulacao e o outro nao responde (os bytes podem ter chegado a ele): nao e "a simulacao recusou, nada
        // foi debitado", e transmissao nao confirmada (pentest final).
        #expect(throws: SolanaBroadcastError.self) {
            do {
                _ = try SolanaBroadcaster.receipt(for: Self.signed, outcomes: [("a", .failure(preflight)), ("b", .failure(HTTPClient.Failure.timeout))])
            } catch let error as SolanaBroadcastError {
                // O motivo da recusa segue no erro (o detalhe da tela), sem virar "nada foi debitado" (revisao de 08/12/2026).
                guard case .preflightUnconfirmed = error else { Issue.record("deveria ser nao confirmada, e nao \(error)"); throw error }
                throw error
            }
        }
        // 429 e 403: o provedor recusou a conexao antes de processar, e os bytes nao passaram por ele. Com o outro recusando
        // pela simulacao, a recusa vale: nada foi debitado. So com 429, transmissao nao confirmada.
        for refused in [HTTPClient.Failure.status(429), .status(403)] {
            #expect(throws: SolanaBroadcastError.preflightFailed(preflight.message)) {
                try SolanaBroadcaster.receipt(for: Self.signed, outcomes: [("a", .failure(preflight)), ("b", .failure(refused))])
            }
        }
        #expect(throws: SolanaBroadcastError.preflightUnconfirmed(preflight.message)) {
            try SolanaBroadcaster.receipt(for: Self.signed, outcomes: [("a", .failure(preflight)), ("b", .failure(HTTPClient.Failure.status(503)))])
        }
        #expect(throws: SolanaBroadcastError.self) {
            try SolanaBroadcaster.receipt(for: Self.signed, outcomes: [("a", .failure(HTTPClient.Failure.status(429))), ("b", .failure(HTTPClient.Failure.status(429)))])
        }
        // c-206, L1: um recusa pela simulacao e o outro responde com outro erro JSON-RPC (um gateway que pode ter passado os bytes
        // adiante): nao confirmada, nos dois sentidos da mistura. So simulacao, ou simulacao com 429/403: recusa certa.
        let gateway = SolanaRPCError(code: -32603, message: "Internal error")
        for mix in [[("a", Result<String, Error>.failure(preflight)), ("b", .failure(gateway))],
                    [("a", .failure(gateway)), ("b", .failure(preflight))]] {
            #expect(throws: SolanaBroadcastError.preflightUnconfirmed(preflight.message)) {
                try SolanaBroadcaster.receipt(for: Self.signed, outcomes: mix)
            }
        }
        #expect(throws: SolanaBroadcastError.preflightFailed(preflight.message)) {
            try SolanaBroadcaster.receipt(for: Self.signed, outcomes: [("a", .failure(preflight)), ("b", .failure(preflight)),
                                                                       ("c", .failure(HTTPClient.Failure.status(403)))])
        }
        // Sem simulacao nenhuma, o mesmo de antes: transmissao recusada sem prova.
        #expect(throws: SolanaBroadcastError.rejected(["a": gateway.message])) {
            try SolanaBroadcaster.receipt(for: Self.signed, outcomes: [("a", .failure(gateway))])
        }
        // A reserva (o operador de cota baixa) so entra quando ninguem aceitou e algum dos dois nem deu a resposta do no.
        #expect(SolanaBroadcaster.needsReserve(Self.signed, [("a", .failure(preflight)), ("b", .failure(HTTPClient.Failure.timeout))]))
        #expect(SolanaBroadcaster.needsReserve(Self.signed, [("a", .failure(HTTPClient.Failure.status(429))), ("b", .failure(preflight))]))
        #expect(!SolanaBroadcaster.needsReserve(Self.signed, [("a", .failure(preflight)), ("b", .failure(preflight))]))
        #expect(!SolanaBroadcaster.needsReserve(Self.signed, [("a", .success("SigDaTransacao")), ("b", .failure(HTTPClient.Failure.timeout))]))
        let processed = SolanaRPCError(code: -32002, message: "Transaction simulation failed: This transaction has already been processed")
        #expect(try SolanaBroadcaster.receipt(for: Self.signed, outcomes: [("a", .failure(processed))]).acceptedBy == ["a"])
    }

    @Test("Status gravados: finalizada, falhou, desconhecida; e o vencimento pela altura")
    func statuses() throws {
        let raw = try N.decode("signature-statuses", as: RPCContextual<[RPCSignatureStatus?]>.self).value
        let statuses = raw.map { $0.map(SolanaSignatureStatus.init) }
        #expect(statuses.count == 3)
        #expect(SolanaConfirmationTracker.evaluate(status: statuses[0], currentBlockHeight: 10, lastValidBlockHeight: 5) == .finalized(slot: 450_546_679))
        #expect(SolanaConfirmationTracker.evaluate(status: statuses[1], currentBlockHeight: 1, lastValidBlockHeight: 5)
                == .failed(slot: 450_070_138, error: #"{"InsufficientFundsForRent":{"account_index":9}}"#))
        #expect(SolanaConfirmationTracker.evaluate(status: statuses[2], currentBlockHeight: 5, lastValidBlockHeight: 5) == .pending)
        #expect(SolanaConfirmationTracker.evaluate(status: statuses[2], currentBlockHeight: 6, lastValidBlockHeight: 5) == .expired)
        let confirmed = SolanaSignatureStatus(slot: 9, confirmationStatus: "confirmed", error: nil)
        #expect(SolanaConfirmationTracker.evaluate(status: confirmed, currentBlockHeight: 99, lastValidBlockHeight: 5) == .confirmed(slot: 9))
        #expect(SolanaBroadcaster.reached(.confirmed(slot: 9), .confirmed))
        #expect(!SolanaBroadcaster.reached(.confirmed(slot: 9), .finalized))
        #expect(SolanaBroadcaster.reached(.finalized(slot: 9), .finalized))
        #expect(!SolanaBroadcaster.reached(.processed(slot: 9), .confirmed))
    }
}

/// Tres RPCs de mentira, por host, para a simulacao em dois provedores. Cada host devolve
/// a resposta guardada para ele, ou 503 sem resposta.
final class SolanaSimulationStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var answers: [String: Data] = [:]
    nonisolated(unsafe) private static var asked: [String] = []
    private static let lock = NSLock()

    static func set(_ values: [String: Data]) { lock.withLock { answers = values; asked = [] } }
    static var hosts: [String] { lock.withLock { asked } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        let body = Self.lock.withLock { () -> Data? in
            Self.asked.append(url.host ?? "")
            return Self.answers[url.host ?? ""]
        }
        client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: body == nil ? 503 : 200, httpVersion: "HTTP/1.1", headerFields: [:])!,
                           cacheStoragePolicy: .notAllowed)
        if let body { client.urlProtocol(self, didLoad: body) }
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Solana rede: simulacao da troca em dois provedores", .serialized)
struct SolanaNetSimulationTests {
    static let hosts = ["rpc-a.test", "rpc-b.test", "rpc-c.test"]

    static func reader() -> SolanaNetworkReader {
        SolanaNetworkReader(
            client: HTTPClient(protocolClasses: [SolanaSimulationStub.self], allowedHosts: Set(hosts)),
            providers: hosts.map { ProviderPool.Provider(name: String($0.prefix(5)), baseURL: URL(string: "https://\($0)")!) }
        )
    }

    /// A simulacao que diz "falharia", com as duas contas pedidas, para o caso misto.
    static let failing = Data(#"""
    {"jsonrpc":"2.0","id":1,"result":{"context":{"slot":1},"value":{"err":{"InstructionError":[0,{"Custom":1}]},"accounts":[null,null],"logs":[],"unitsConsumed":150}}}
    """#.utf8)

    @Test("Regressao B1: a mesma simulacao em dois provedores diferentes, cada uma com o nome de quem simulou")
    func twoSources() async throws {
        let ok = try N.data("simulate-swap-ok")
        SolanaSimulationStub.set(Dictionary(uniqueKeysWithValues: Self.hosts.map { ($0, ok) }))
        let outcomes = try await Self.reader().simulateOnTwo(base64: "AQID", accounts: [N.toly, N.tolyUSDC])
        #expect(outcomes.map(\.source) == ["rpc-a", "rpc-b"])
        #expect(outcomes.allSatisfy { $0.succeeded && $0.unitsConsumed == 143_739 && $0.accounts.count == 2 })
        #expect(Set(SolanaSimulationStub.hosts) == ["rpc-a.test", "rpc-b.test"])
    }

    @Test("Regressao B1: provedor fora e trocado pelo proximo; um so respondendo nao basta")
    func oneSourceIsNotEnough() async throws {
        let ok = try N.data("simulate-swap-ok")
        SolanaSimulationStub.set(["rpc-a.test": ok, "rpc-c.test": ok])
        let outcomes = try await Self.reader().simulateOnTwo(base64: "AQID", accounts: [N.toly, N.tolyUSDC])
        #expect(outcomes.map(\.source) == ["rpc-a", "rpc-c"])

        SolanaSimulationStub.set(["rpc-b.test": ok])
        await #expect(throws: ReaderError.notEnoughProviders(needed: 2, got: 1)) {
            _ = try await Self.reader().simulateOnTwo(base64: "AQID", accounts: [N.toly, N.tolyUSDC])
        }

        // A simulacao que diz "falharia" e resposta, nao falha do provedor: chega ao
        // planejador, que recusa a troca.
        SolanaSimulationStub.set(["rpc-a.test": ok, "rpc-b.test": Self.failing])
        let mixed = try await Self.reader().simulateOnTwo(base64: "AQID", accounts: [N.toly, N.tolyUSDC])
        #expect(mixed.map(\.succeeded) == [true, false] && mixed.map(\.source) == ["rpc-a", "rpc-b"])
    }
}
