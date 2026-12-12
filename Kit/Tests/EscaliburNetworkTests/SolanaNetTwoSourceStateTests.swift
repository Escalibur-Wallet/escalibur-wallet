import EscaliburCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburChains
@testable import EscaliburNetwork

/// Tres RPCs de mentira que respondem por host e por metodo (o corpo JSON-RPC do pedido), para as leituras da Solana que
/// passaram a exigir dois donos no pentest final (A1, A3 e A8). Host sem resposta para o metodo: 503.
final class SolanaMethodStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var answers: [String: [String: String]] = [:]
    nonisolated(unsafe) private static var asked: [String] = []
    nonisolated(unsafe) private static var sent: [Data] = []
    nonisolated(unsafe) private static var answered: [Int] = []
    private static let lock = NSLock()

    /// Os corpos dos pedidos e o tamanho de cada resposta, na ordem.
    static var bodies: [Data] { lock.withLock { sent } }
    static var answerSizes: [Int] { lock.withLock { answered } }

    /// `values[host][metodo]` e o JSON do campo `result`.
    static func set(_ values: [String: [String: String]]) { lock.withLock { answers = values; asked = []; sent = []; answered = [] } }
    static var calls: [String] { lock.withLock { asked } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private static func body(of request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        struct Call: Decodable { let method: String }
        let requestBody = Self.body(of: request)
        let method = (try? JSONDecoder().decode(Call.self, from: requestBody))?.method ?? ""
        let host = url.host ?? ""
        let result = Self.lock.withLock { () -> String? in
            Self.asked.append(host + " " + method)
            Self.sent.append(requestBody)
            return Self.answers[host]?[method]
        }
        let body = result.map { Data(#"{"jsonrpc":"2.0","id":1,"result":\#($0)}"#.utf8) }
        if let body { Self.lock.withLock { Self.answered.append(body.count) } }
        client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: body == nil ? 503 : 200, httpVersion: "HTTP/1.1", headerFields: [:])!,
                           cacheStoragePolicy: .notAllowed)
        if let body { client.urlProtocol(self, didLoad: body) }
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Solana rede: estado do plano, prazo do blockhash e status em dois donos", .serialized)
struct SolanaNetTwoSourceStateTests {
    static let hosts = ["sol-a.test", "sol-b.test", "sol-c.test"]
    static let owner = try! SolanaPublicKey(base58: "86xCnPeV69n6t3DnyGvkKobf9FdN2H9oiVDdaMpo2MMY")
    static let blockhash = "J7rBdM6AecPDEZp8aPq5iPSNKVkU5Q76F3oAV4eW5wsW"
    static let system = "11111111111111111111111111111111"

    static var providers: [ProviderPool.Provider] {
        hosts.map { ProviderPool.Provider(name: String($0.prefix(5)), baseURL: URL(string: "https://\($0)")!) }
    }

    static var client: HTTPClient { HTTPClient(protocolClasses: [SolanaMethodStub.self], allowedHosts: Set(hosts)) }

    static func reader() -> SolanaNetworkReader { SolanaNetworkReader(client: client, providers: providers) }

    /// O que um no responde para o estado de um plano.
    static func node(lastValid: UInt64, height: UInt64, lamports: UInt64 = 5_000_000, rent: UInt64 = 890_880, fees: [UInt64] = [100],
                     programOwner: String = system, slot: UInt64 = 1) -> [String: String] {
        [
            "getLatestBlockhash": #"{"context":{"slot":\#(slot)},"value":{"blockhash":"\#(blockhash)","lastValidBlockHeight":\#(lastValid)}}"#,
            "getEpochInfo": #"{"absoluteSlot":9,"blockHeight":\#(height),"epoch":1}"#,
            "getAccountInfo": #"{"context":{"slot":1},"value":{"lamports":\#(lamports),"owner":"\#(programOwner)","executable":false,"space":0,"data":["","base64"]}}"#,
            "getMinimumBalanceForRentExemption": "\(rent)",
            "getRecentPrioritizationFees": "[" + fees.map { #"{"slot":1,"prioritizationFee":\#($0)}"# }.joined(separator: ",") + "]",
        ]
    }

    @Test("A8: o estado do plano sai de dois donos; saldo o menor, aluguel, prioridade e altura os maiores")
    func stateFromTwo() async throws {
        SolanaMethodStub.set([
            "sol-a.test": Self.node(lastValid: 1_150, height: 1_000, lamports: 5_000_000, rent: 890_880, fees: [10, 20]),
            "sol-b.test": Self.node(lastValid: 1_160, height: 1_010, lamports: 4_000_000, rent: 900_000, fees: [50]),
        ])
        let state = try await Self.reader().networkState(owner: Self.owner)
        #expect(state.recentBlockhash.base58 == Self.blockhash)
        #expect(state.lastValidBlockHeight == 1_150 && state.currentBlockHeight == 1_010)
        #expect(state.balance == BigUInt(4_000_000) && state.rentExemptMinimum == BigUInt(900_000) && state.suggestedComputeUnitPrice == 50)
        // Nada foi perguntado ao terceiro.
        #expect(!SolanaMethodStub.calls.contains { $0.hasPrefix("sol-c.test") })
    }

    @Test("A8: um dono so respondendo nao monta o estado; o que falha e trocado pelo proximo")
    func stateNeedsTwo() async throws {
        SolanaMethodStub.set(["sol-b.test": Self.node(lastValid: 1_150, height: 1_000)])
        await #expect(throws: ConsensusFailure.self) { _ = try await Self.reader().networkState(owner: Self.owner) }

        SolanaMethodStub.set([
            "sol-a.test": Self.node(lastValid: 1_150, height: 1_000), "sol-c.test": Self.node(lastValid: 1_152, height: 1_002),
        ])
        #expect(try await Self.reader().networkState(owner: Self.owner).currentBlockHeight == 1_002)
    }

    @Test("A1: prazo do blockhash 300 blocos abaixo da altura que o outro dono ve (com a altura do proprio no deslocada junto): o plano e recusado")
    func shiftedWindowIsRefused() async throws {
        // O no que mente desloca o prazo e a propria altura: a janela dele fecha em 150, e so o segundo dono mostra o desvio.
        SolanaMethodStub.set([
            "sol-a.test": Self.node(lastValid: 850, height: 700), "sol-b.test": Self.node(lastValid: 1_150, height: 1_000),
        ])
        await #expect(throws: SolanaInconsistentResponse.self) { _ = try await Self.reader().networkState(owner: Self.owner) }
        // Encurtado em 60 blocos (sobram 90 na altura do outro dono): recusado tambem.
        SolanaMethodStub.set([
            "sol-a.test": Self.node(lastValid: 1_090, height: 940), "sol-b.test": Self.node(lastValid: 1_150, height: 1_000),
        ])
        await #expect(throws: SolanaInconsistentResponse.self) { _ = try await Self.reader().networkState(owner: Self.owner) }
        // Esticado alem de 300: recusado.
        SolanaMethodStub.set([
            "sol-a.test": Self.node(lastValid: 1_500, height: 1_350), "sol-b.test": Self.node(lastValid: 1_150, height: 1_000),
        ])
        await #expect(throws: SolanaInconsistentResponse.self) { _ = try await Self.reader().networkState(owner: Self.owner) }
        #expect(throws: SolanaInconsistentResponse.self) { try SolanaNetworkReader.checkSecondWindow(lastValid: 1_099, other: 1_000) }
        #expect(throws: Never.self) { try SolanaNetworkReader.checkSecondWindow(lastValid: 1_100, other: 1_000) }
        #expect(throws: Never.self) { try SolanaNetworkReader.checkSecondWindow(lastValid: 1_300, other: 1_000) }
        #expect(throws: SolanaInconsistentResponse.self) { try SolanaNetworkReader.checkSecondWindow(lastValid: 1_301, other: 1_000) }
    }

    @Test("A8: conta do dono entregue a um programa, em qualquer dos dois, recusa o plano")
    func assignedOwner() async throws {
        SolanaMethodStub.set([
            "sol-a.test": Self.node(lastValid: 1_150, height: 1_000),
            "sol-b.test": Self.node(lastValid: 1_150, height: 1_000, programOwner: "JUP6LkbZbjS1jKKwapdHNy74zcZ3tLUZoi5QNyVTaV4"),
        ])
        await #expect(throws: SolanaAccountParseError.ownerAssignedToProgram) { _ = try await Self.reader().networkState(owner: Self.owner) }
    }

    @Test("A8: o nonce duravel da fria em dois donos; discordando, erro; saldo sem dados, o menor")
    func nonceFromTwo() async throws {
        let missing = ["getAccountInfo": #"{"context":{"slot":1},"value":null}"#]
        func funded(_ lamports: UInt64) -> [String: String] {
            ["getAccountInfo": #"{"context":{"slot":1},"value":{"lamports":\#(lamports),"owner":"\#(Self.system)","executable":false,"space":0,"data":["","base64"]}}"#]
        }
        SolanaMethodStub.set(["sol-a.test": missing, "sol-b.test": missing])
        #expect(try await Self.reader().escaliburNonce(owner: Self.owner) == .missing)
        SolanaMethodStub.set(["sol-a.test": funded(900), "sol-b.test": funded(700)])
        #expect(try await Self.reader().escaliburNonce(owner: Self.owner) == .funded(lamports: 700))
        SolanaMethodStub.set(["sol-a.test": missing, "sol-b.test": funded(700)])
        await #expect(throws: SolanaInconsistentResponse.self) { _ = try await Self.reader().escaliburNonce(owner: Self.owner) }
        SolanaMethodStub.set(["sol-a.test": missing])
        await #expect(throws: ConsensusFailure.self) { _ = try await Self.reader().escaliburNonce(owner: Self.owner) }

        typealias R = SolanaNetworkReader
        let a = try SolanaBlockhash(bytes: Array(repeating: 1, count: 32)), b = try SolanaBlockhash(bytes: Array(repeating: 2, count: 32))
        #expect(try R.mergeNonce(.state(.ready(a)), .state(.ready(a))) == .state(.ready(a)))
        #expect(throws: SolanaInconsistentResponse.self) { try R.mergeNonce(.state(.ready(a)), .state(.ready(b))) }
        #expect(throws: SolanaInconsistentResponse.self) { try R.mergeNonce(.state(.ready(a)), .problem(.occupied)) }
        #expect(try R.mergeNonce(.problem(.occupied), .problem(.occupied)) == .problem(.occupied))
    }

    static func valid(_ value: Bool, slot: UInt64) -> [String: String] { ["isBlockhashValid": #"{"context":{"slot":\#(slot)},"value":\#(value)}"#] }

    @Test("A1 e M1: isBlockhashValid nos tres donos; o `false` so conta de um estado finalizado alem do slot da leitura")
    func blockhashValidity() async throws {
        let hash = try SolanaBlockhash(base58: Self.blockhash)
        let (no, yes) = (Self.valid(false, slot: 900), Self.valid(true, slot: 900))
        SolanaMethodStub.set(["sol-a.test": no, "sol-b.test": yes, "sol-c.test": no])
        #expect(try await Self.reader().blockhashValidity(hash, readSlot: 500).sorted { !$0 && $1 } == [false, false, true])
        SolanaMethodStub.set(["sol-a.test": no, "sol-b.test": no, "sol-c.test": no])
        #expect(try await Self.reader().blockhashValidity(hash, readSlot: 500) == [false, false, false])
        // Dois donos nao fecham mais (o piso do historico: tres, ou todos os da lista).
        SolanaMethodStub.set(["sol-a.test": no, "sol-c.test": no])
        await #expect(throws: ConsensusFailure.self) { _ = try await Self.reader().blockhashValidity(hash, readSlot: 500) }
        // O `false` cedo do terceiro (estado finalizado no slot da leitura, ou antes dele) e "sem resposta".
        for early in [UInt64(1), 499, 500] {
            SolanaMethodStub.set(["sol-a.test": no, "sol-b.test": no, "sol-c.test": Self.valid(false, slot: early)])
            await #expect(throws: ConsensusFailure.self) { _ = try await Self.reader().blockhashValidity(hash, readSlot: 500) }
        }
        SolanaMethodStub.set(["sol-a.test": no, "sol-b.test": no, "sol-c.test": Self.valid(false, slot: 501)])
        #expect(try await Self.reader().blockhashValidity(hash, readSlot: 500) == [false, false, false])
        // Sem o slot da leitura, nenhum `false` conta; o `true` conta sempre, de qualquer slot.
        SolanaMethodStub.set(["sol-a.test": no, "sol-b.test": no, "sol-c.test": no])
        await #expect(throws: ConsensusFailure.self) { _ = try await Self.reader().blockhashValidity(hash, readSlot: nil) }
        let early = Self.valid(true, slot: 3)
        SolanaMethodStub.set(["sol-a.test": early, "sol-b.test": early, "sol-c.test": early])
        #expect(try await Self.reader().blockhashValidity(hash, readSlot: nil) == [true, true, true])
        #expect(SolanaNetworkReader.settledInvalid(answerSlot: 501, readSlot: 500))
        #expect(!SolanaNetworkReader.settledInvalid(answerSlot: 500, readSlot: 500) && !SolanaNetworkReader.settledInvalid(answerSlot: .max, readSlot: nil))
    }

    @Test("M1: o `false` cedo do operador de cota baixa nao fica guardado; o de depois do slot da leitura fica")
    func earlyFalseIsNotKept() async throws {
        let hash = try SolanaBlockhash(base58: Self.blockhash)
        let providers = [
            ProviderPool.Provider(name: "sol-a", baseURL: URL(string: "https://sol-a.test")!),
            ProviderPool.Provider(name: "sol-b", baseURL: URL(string: "https://sol-b.test")!),
            ProviderPool.Provider(name: "sol-c", baseURL: URL(string: "https://sol-c.test")!, lowQuota: true),
        ]
        let no = Self.valid(false, slot: 900)
        // A cancela da duas vezes seguidas: a primeira pega o `false` cedo, a segunda o `true`. Guardado, o `true` nao apareceria.
        let reader = SolanaNetworkReader(client: Self.client, providers: providers, gate: SolanaQuotaGate())
        SolanaMethodStub.set(["sol-a.test": no, "sol-b.test": no, "sol-c.test": Self.valid(false, slot: 400)])
        await #expect(throws: ConsensusFailure.self) { _ = try await reader.blockhashValidity(hash, readSlot: 500) }
        SolanaMethodStub.set(["sol-a.test": no, "sol-b.test": no, "sol-c.test": Self.valid(true, slot: 520)])
        #expect(try await reader.blockhashValidity(hash, readSlot: 500) == [false, false, true])
        // O `false` aceito fica guardado: sai sem nova chamada ao operador de cota baixa.
        let kept = SolanaNetworkReader(client: Self.client, providers: providers, gate: SolanaQuotaGate())
        SolanaMethodStub.set(["sol-a.test": no, "sol-b.test": no, "sol-c.test": no])
        #expect(try await kept.blockhashValidity(hash, readSlot: 500) == [false, false, false])
        SolanaMethodStub.set(["sol-a.test": no, "sol-b.test": no])
        #expect(try await kept.blockhashValidity(hash, readSlot: 500) == [false, false, false])
        #expect(!SolanaMethodStub.calls.contains { $0.hasPrefix("sol-c.test") })
    }

    @Test("M1: o plano guarda o slot em que o blockhash foi lido, o maior dos dois donos")
    func readSlotIsKept() async throws {
        SolanaMethodStub.set([
            "sol-a.test": Self.node(lastValid: 1_150, height: 1_000, slot: 410), "sol-b.test": Self.node(lastValid: 1_160, height: 1_010, slot: 425),
        ])
        let reader = Self.reader()
        let hash = try SolanaBlockhash(base58: Self.blockhash)
        #expect(await reader.readSlot(of: hash) == nil)
        _ = try await reader.networkState(owner: Self.owner)
        #expect(await reader.readSlot(of: hash) == 425)
    }

    @Test("B6: os dois do par discordando, o terceiro dono desempata; sem par de acordo, ou sem o terceiro, a recusa de antes")
    func thirdOwnerBreaksTheTie() async throws {
        // Um dos dois mente o prazo (deslocado 300 blocos): antes, toda leitura era recusada enquanto ele estivesse no par.
        let liar = Self.node(lastValid: 850, height: 700, lamports: 9_000_000)
        let honest = Self.node(lastValid: 1_150, height: 1_000, lamports: 5_000_000)
        SolanaMethodStub.set(["sol-a.test": liar, "sol-b.test": honest, "sol-c.test": Self.node(lastValid: 1_152, height: 1_002, lamports: 4_000_000)])
        for _ in 0..<8 {
            let state = try await Self.reader().networkState(owner: Self.owner)
            // O par que concorda e o dos dois honestos: o prazo e o saldo sao deles, nunca os do que mente.
            #expect([1_150, 1_152].contains(state.lastValidBlockHeight) && state.currentBlockHeight == 1_002)
            #expect(state.balance == BigUInt(4_000_000))
        }
        // O terceiro fora do ar: a recusa de antes.
        SolanaMethodStub.set(["sol-a.test": liar, "sol-b.test": honest])
        await #expect(throws: SolanaInconsistentResponse.self) { _ = try await Self.reader().networkState(owner: Self.owner) }
        // Os tres cada um com um prazo: nenhum par de acordo.
        SolanaMethodStub.set(["sol-a.test": liar, "sol-b.test": honest, "sol-c.test": Self.node(lastValid: 2_150, height: 2_000)])
        await #expect(throws: SolanaInconsistentResponse.self) { _ = try await Self.reader().networkState(owner: Self.owner) }
        // O terceiro e o de cota baixa e esta sem vez na cancela: a recusa, sem chamada a ele.
        let gate = SolanaQuotaGate()
        let low = ProviderPool.Provider(name: "sol-c", baseURL: URL(string: "https://sol-c.test")!, lowQuota: true)
        await gate.failed(low, error: HTTPClient.Failure.status(429))
        let providers = [Self.providers[0], Self.providers[1], low]
        SolanaMethodStub.set(["sol-a.test": liar, "sol-b.test": honest, "sol-c.test": honest])
        await #expect(throws: SolanaInconsistentResponse.self) {
            _ = try await SolanaNetworkReader(client: Self.client, providers: providers, gate: gate).networkState(owner: Self.owner)
        }
        #expect(!SolanaMethodStub.calls.contains { $0.hasPrefix("sol-c.test") })
    }

    @Test("A3: o status de uma assinatura em dois donos, um por dono")
    func statusesFromTwo() async throws {
        let finalized = ["getSignatureStatuses": #"{"context":{"slot":1},"value":[{"slot":7,"confirmations":null,"err":null,"confirmationStatus":"finalized"}]}"#]
        let unknown = ["getSignatureStatuses": #"{"context":{"slot":1},"value":[null]}"#]
        func broadcaster() -> SolanaBroadcaster { SolanaBroadcaster(client: Self.client, providers: Self.providers, reader: Self.reader()) }
        SolanaMethodStub.set(["sol-a.test": finalized, "sol-b.test": unknown, "sol-c.test": finalized])
        let mixed = try await broadcaster().statuses(of: "assinatura")
        #expect(mixed.count == 2 && mixed[0]?.confirmationStatus == "finalized" && mixed[1] == nil)
        SolanaMethodStub.set(["sol-a.test": finalized, "sol-c.test": finalized])
        #expect(try await broadcaster().statuses(of: "assinatura").compactMap { $0?.slot } == [7, 7])
        SolanaMethodStub.set(["sol-c.test": finalized])
        await #expect(throws: ConsensusFailure.self) { _ = try await broadcaster().statuses(of: "assinatura") }
    }

    // MARK: Contas gravaveis da rota (S1)

    static let tokenProgram = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA"
    static let token2022Program = "TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb"
    static let mint = try! SolanaPublicKey(base58: "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v")
    static let stranger = try! SolanaPublicKey(base58: "5tzFkiKscXHK5ZXCGbXZxdw7gTjjD1mBwuoFbhUvuAi9")

    /// Os bytes de uma conta de token (layout base de 165), com `extra` bytes depois (Token-2022 com extensoes: o tipo no 165).
    static func tokenData(owner: SolanaPublicKey, amount: UInt64, extra: [UInt8] = []) -> [UInt8] {
        var data = mint.bytes + owner.bytes
        for index in 0..<8 { data.append(UInt8((amount >> (8 * UInt64(index))) & 0xFF)) }
        return data + [UInt8](repeating: 0, count: 165 - data.count) + extra
    }

    static func account(_ program: String, _ data: [UInt8], space: Int? = nil) -> String {
        #"{"lamports":2039280,"owner":"\#(program)","executable":false,"space":\#(space ?? data.count),"data":["\#(Data(data).base64EncodedString())","base64"]}"#
    }

    static func multiple(_ accounts: [String]) -> [String: String] {
        ["getMultipleAccounts": #"{"context":{"slot":1},"value":["# + accounts.joined(separator: ",") + "]}"]
    }

    static func keys(_ count: Int) -> [SolanaPublicKey] {
        (0..<count).map { try! SolanaPublicKey(bytes: [UInt8](repeating: UInt8($0 + 1), count: 32)) }
    }

    @Test("S1: o estado de antes das contas gravaveis da rota, fatiado, em dois donos de acordo")
    func routeAccountsFromTwo() async throws {
        let addresses = Self.keys(5)
        // Conta de token do dono (Token), a mesma no Token-2022 com extensoes (fatia de 166, tipo 2), um mint do Token-2022 com
        // extensoes (tipo 1: nao e conta de token), uma conta de pool fatiada e uma que nao existe.
        func answer(amount: UInt64) -> [String: String] {
            Self.multiple([
                Self.account(Self.tokenProgram, Self.tokenData(owner: Self.owner, amount: amount)),
                Self.account(Self.token2022Program, Self.tokenData(owner: Self.owner, amount: amount, extra: [2]), space: 300),
                Self.account(Self.token2022Program, Self.tokenData(owner: Self.owner, amount: amount, extra: [1]), space: 300),
                Self.account("JUP6LkbZbjS1jKKwapdHNy74zcZ3tLUZoi5QNyVTaV4", [UInt8](repeating: 7, count: 166), space: 1_500_000),
                "null",
            ])
        }
        // O saldo difere de um bloco para outro e nao impede o acordo.
        SolanaMethodStub.set(["sol-a.test": answer(amount: 900), "sol-b.test": answer(amount: 950)])
        let before = try await Self.reader().routeAccounts(addresses + [addresses[0]])
        #expect(before.map(\.address) == addresses)
        #expect(before[0].tokenOwner == Self.owner && before[0].tokenMint == Self.mint && before[0].tokenAmount == 900)
        #expect(before[1].tokenOwner == Self.owner && before[1].programOwner?.base58 == Self.token2022Program)
        #expect(before[2].exists && before[2].tokenOwner == nil)
        #expect(before[3].exists && before[3].tokenOwner == nil)
        #expect(!before[4].exists)

        // O pedido leva o fatiamento; nenhum dos dois pede a conta inteira.
        struct Sent: Decodable { let params: [JSONValue] }
        let requests = SolanaMethodStub.bodies
        #expect(requests.count == 2)
        for body in requests {
            let config = try JSONDecoder().decode(Sent.self, from: body).params[1]
            #expect(config == .object([
                "encoding": .string("base64"), "commitment": .string("confirmed"),
                "dataSlice": .object(["offset": .number(0), "length": .number(166)]),
            ]))
        }

        // Um provedor que devolve a conta inteira apesar do fatiamento nao e aceito (a resposta cresceria sem teto).
        let whole = Self.multiple([Self.account("JUP6LkbZbjS1jKKwapdHNy74zcZ3tLUZoi5QNyVTaV4", [UInt8](repeating: 7, count: 400))])
        SolanaMethodStub.set(["sol-a.test": whole, "sol-b.test": whole])
        await #expect(throws: ConsensusFailure.self) { _ = try await Self.reader().routeAccounts([addresses[0]]) }
    }

    @Test("Contas vigiadas da troca: dois donos, e o saldo de antes e o maior; um provedor dizendo 0 nao abre a conta (08/12/2026)")
    func guardedFromTwo() async throws {
        let address = Self.keys(1)
        let real = Self.multiple([Self.account(Self.tokenProgram, Self.tokenData(owner: Self.owner, amount: 500_000_000))])
        let zero = Self.multiple([Self.account(Self.tokenProgram, Self.tokenData(owner: Self.owner, amount: 0))])
        // Um provedor diz que a conta de USDT do dono esta vazia: o saldo de antes continua o de verdade, e a simulacao que
        // a esvaziasse nao passa (`SolanaSwapPlanner.checkSimulation` exige o saldo de depois maior ou igual a este).
        for (a, b) in [(zero, real), (real, zero)] {
            SolanaMethodStub.set(["sol-a.test": a, "sol-b.test": b])
            let guarded = try await Self.reader().guardedSnapshots(address)
            #expect(guarded.count == 1 && guarded[0].tokenAmount == 500_000_000 && guarded[0].tokenOwner == Self.owner)
        }
        // Um so respondendo, ou os dois discordando da existencia ou do dono: nada e montado.
        SolanaMethodStub.set(["sol-a.test": zero])
        await #expect(throws: ConsensusFailure.self) { _ = try await Self.reader().guardedSnapshots(address) }
        let theirs = Self.multiple([Self.account(Self.tokenProgram, Self.tokenData(owner: Self.stranger, amount: 0))])
        for other in [theirs, Self.multiple(["null"])] {
            SolanaMethodStub.set(["sol-a.test": real, "sol-b.test": other])
            await #expect(throws: SolanaInconsistentResponse.self) { _ = try await Self.reader().guardedSnapshots(address) }
        }
        // A conta que ainda nao existe, nos dois: segue fora das conhecidas (a rota que a grava e recusada pelo estado de antes).
        SolanaMethodStub.set(["sol-a.test": Self.multiple(["null"]), "sol-b.test": Self.multiple(["null"])])
        #expect(try await Self.reader().guardedSnapshots(address).first?.exists == false)
    }

    @Test("S1: os dois donos discordando do dono de uma conta, ou um so respondendo: nada e montado")
    func routeAccountsDisagree() async throws {
        let address = Self.keys(1)
        let mine = Self.multiple([Self.account(Self.tokenProgram, Self.tokenData(owner: Self.owner, amount: 1))])
        let theirs = Self.multiple([Self.account(Self.tokenProgram, Self.tokenData(owner: Self.stranger, amount: 1))])
        let missing = Self.multiple(["null"])
        for (a, b) in [(mine, theirs), (theirs, mine), (mine, missing), (missing, theirs)] {
            SolanaMethodStub.set(["sol-a.test": a, "sol-b.test": b])
            await #expect(throws: SolanaInconsistentResponse.self) { _ = try await Self.reader().routeAccounts(address) }
        }
        SolanaMethodStub.set(["sol-b.test": mine])
        await #expect(throws: ConsensusFailure.self) { _ = try await Self.reader().routeAccounts(address) }
        // O terceiro entra quando um falha.
        SolanaMethodStub.set(["sol-a.test": mine, "sol-c.test": mine])
        #expect(try await Self.reader().routeAccounts(address).first?.tokenOwner == Self.owner)
        // Sem contas, nenhuma pergunta.
        SolanaMethodStub.set([:])
        #expect(try await Self.reader().routeAccounts([]).isEmpty)
        #expect(SolanaMethodStub.calls.isEmpty)
    }

    @Test("S1: a medida do pedido e da resposta: 64 contas gravaveis cabem em poucos KB; acima de 100 contas, pedidos de 100")
    func routeAccountsSize() async throws {
        // Cada conta com a fatia cheia (166 bytes), o pior caso: uma conta de pool de megabytes custa o mesmo.
        let full = Self.account("JUP6LkbZbjS1jKKwapdHNy74zcZ3tLUZoi5QNyVTaV4", [UInt8](repeating: 0xFF, count: 166), space: 10_485_760)
        // 64 contas e o teto de contas de uma mensagem que cabe num pacote com tabelas; a rota real tem de 10 a 40 gravaveis.
        SolanaMethodStub.set(["sol-a.test": Self.multiple([String](repeating: full, count: 64)), "sol-b.test": Self.multiple([String](repeating: full, count: 64))])
        #expect(try await Self.reader().routeAccounts(Self.keys(64)).count == 64)
        let request = try #require(SolanaMethodStub.bodies.map(\.count).max())
        let response = try #require(SolanaMethodStub.answerSizes.max())
        // Pedido: uns 47 bytes por endereco. Resposta: uns 340 bytes por conta. Longe do teto de 4 MB do HTTPClient.
        #expect(request < 4_096, "pedido de \(request) bytes")
        #expect(response < 32_768, "resposta de \(response) bytes")
        #expect(response / 64 < 400)

        // 130 contas: dois pedidos por provedor (100 e 30).
        let hundred = Self.multiple([String](repeating: full, count: 100))
        SolanaMethodStub.set(["sol-a.test": hundred, "sol-b.test": hundred])
        // O stub responde 100 nas duas vezes, e a segunda (30 pedidas) e recusada por vir com contas a mais.
        await #expect(throws: ConsensusFailure.self) { _ = try await Self.reader().routeAccounts(Self.keys(130)) }
        #expect(SolanaMethodStub.calls.filter { $0 == "sol-a.test getMultipleAccounts" }.count == 2)
    }
}
