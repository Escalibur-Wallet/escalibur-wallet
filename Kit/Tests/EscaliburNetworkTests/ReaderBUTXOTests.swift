import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// Leitores UTXO contra respostas gravadas (FixturesB/LEIA-ME.txt). Sem rede.
@Suite("ReaderB UTXO: respostas gravadas")
struct ReaderBUTXOTests {
    typealias T = ReaderBTest

    // MARK: Derivacao e descoberta

    @Test("Enderecos saem da xpub localmente: vetores do BIP-84")
    func derivation() throws {
        let account = try T.abandonAccount()
        #expect(try account.address(change: false, index: 0).address == T.abandonReceive0)
        #expect(try account.address(change: true, index: 0).address == T.abandonChange0)
        #expect(try account.address(change: true, index: 3).path.description == "m/84'/0'/0'/1/3")
        // Dogecoin so tem P2PKH; conta segwit de DOGE e recusada.
        #expect(throws: ChainReaderError.unsupportedAccount) { try T.abandonAccount(chain: .dogecoin, kind: .p2wpkh) }
        #expect(try T.abandonAccount(chain: .dogecoin, kind: .p2pkh).address(change: false, index: 0).address.hasPrefix("D"))
        #expect(try T.abandonAccount(chain: .litecoin).address(change: false, index: 0).address.hasPrefix("ltc1q"))
    }

    /// Enderecos usados: recebimento 0, 1 e 5; troco 0.
    static func discoveryTransport(account: UTXOAccount) throws -> ReaderBFakeTransport {
        let used = Set(try [(false, 0), (false, 1), (false, 5), (true, 0)].map { try account.address(change: $0.0, index: UInt32($0.1)).address })
        let template = String(decoding: try T.fixture("esplora-address.json"), as: UTF8.self)
        let transport = ReaderBFakeTransport()
        for host in ["esplora-a.test", "esplora-b.test", "esplora-c.test"] {
            transport.onPrefix("\(host)/api/address/") { url, _ in
                let address = url.lastPathComponent
                let count = used.contains(address) ? "3" : "0"
                return Data(template
                    .replacingOccurrences(of: T.abandonReceive0, with: address)
                    .replacingOccurrences(of: "\"tx_count\":176", with: "\"tx_count\":\(count)")
                    .utf8)
            }
        }
        return transport
    }

    /// O `hedge` dos testes com todos os provedores respondendo na hora, que contam os pedidos de cada um: com o padrao (2 s),
    /// a suite inteira carregava a maquina, uma resposta de mentira passava disso e o endereco ia tambem ao provedor seguinte
    /// (o certo no app, e a contagem errada no teste: c-117). Os testes do `hedge` usam os deles (`scanHedge`, 50 ms na sonda).
    static let healthyHedge: Duration = .seconds(600)

    @Test("Gap limit 20 em cada cadeia, um endereco por consulta, nunca a xpub")
    func discovery() async throws {
        let account = try T.abandonAccount()
        let transport = try Self.discoveryTransport(account: account)
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: T.esploraProviders)
        let found = try await reader.discover(account, hedge: Self.healthyHedge)

        #expect(found.usedReceiveIndices == [0, 1, 5])
        #expect(found.usedChangeIndices == [0])
        #expect(found.nextReceive.index == 2 && !found.nextReceive.isChange)
        #expect(found.nextChange.index == 1 && found.nextChange.isChange)
        // 0...25 no recebimento (20 livres depois do 5), 0...20 no troco.
        #expect(found.scanned.count == 26 + 21)
        #expect(transport.requests.count == 47)

        // Privacidade: cada consulta leva um endereco so; a xpub (nem em hex) nunca sai.
        let keyHex = Hex.encode(account.accountKey.publicKey)
        let chainCodeHex = Hex.encode(account.accountKey.chainCode)
        for request in transport.requests {
            let text = request.url.absoluteString
            #expect(!text.contains("zpub") && !text.contains("xpub") && !text.contains(keyHex) && !text.contains(chainCodeHex))
            #expect(request.url.pathComponents.filter { $0.hasPrefix("bc1") }.count == 1)
        }
        let asked = transport.requests.map(\.url.lastPathComponent)
        #expect(Set(asked).count == asked.count, "cada endereco consultado uma vez")
        // Os enderecos se espalham entre os provedores: nenhum ve a conta inteira.
        #expect(Set(transport.requests.compactMap(\.url.host)).count == 3)

        // O troco que o planejamento confere: caminho da cadeia 1, chave da xpub.
        let change = found.changeAddress
        #expect(change.path.description == "m/84'/0'/0'/1/1")
        #expect(change.publicKey == (try account.accountKey.derive([1, 1]).publicKey))
    }

    @Test("Caminhos ja sabidos usados nao sao consultados de novo")
    func discoveryKnownUsed() async throws {
        let account = try T.abandonAccount()
        let transport = try Self.discoveryTransport(account: account)
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: T.esploraProviders)
        let known: Set<DerivationPath> = [try account.address(change: false, index: 0).path, try account.address(change: false, index: 1).path]
        let found = try await reader.discover(account, knownUsed: known, hedge: Self.healthyHedge)
        #expect(found.usedReceiveIndices == [0, 1, 5])
        #expect(transport.requests.count == 45)
    }

    @Test("Resposta sobre outro endereco e recusada")
    func discoveryMismatch() async throws {
        let account = try T.abandonAccount()
        let transport = ReaderBFakeTransport()
        transport.onPrefix("esplora-a.test/api/address/") { _, _ in try T.fixture("esplora-address.json") }
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: [T.esploraProviders[0]])
        // O primeiro endereco e justamente o da fixture; o segundo nao.
        await #expect(throws: ChainReaderError.mismatchedResponse) { try await reader.discover(account, gapLimit: 3) }
    }

    // MARK: Sonda de uso (10/12/2026)

    /// Esplora nos tres provedores de teste: `used` com historico, `failing` com 500 em todos.
    static func probeTransport(account: UTXOAccount, used: [(Bool, Int)] = [], failing: [(Bool, Int)] = []) throws -> ReaderBFakeTransport {
        let usedSet = Set(try used.map { try account.address(change: $0.0, index: UInt32($0.1)).address })
        let failingSet = Set(try failing.map { try account.address(change: $0.0, index: UInt32($0.1)).address })
        let template = String(decoding: try T.fixture("esplora-address.json"), as: UTF8.self)
        let transport = ReaderBFakeTransport()
        for host in ["esplora-a.test", "esplora-b.test", "esplora-c.test"] {
            transport.onPrefix("\(host)/api/address/") { url, _ in
                let address = url.lastPathComponent
                if failingSet.contains(address) { throw HTTPClient.Failure.status(500) }
                return Data(template
                    .replacingOccurrences(of: T.abandonReceive0, with: address)
                    .replacingOccurrences(of: "\"tx_count\":176", with: "\"tx_count\":\(usedSet.contains(address) ? 2 : 0)")
                    .utf8)
            }
        }
        return transport
    }

    static func probeAddresses(_ account: UTXOAccount) throws -> [String] {
        try [account.address(change: false, index: 0).address, account.address(change: true, index: 0).address]
            + (1..<20).map { try account.address(change: false, index: UInt32($0)).address }
    }

    @Test("Sonda de uso: vazia so com o recebimento 0 a 19 e o troco 0 lidos, um endereco por consulta, sem a xpub")
    func usageProbeEmpty() async throws {
        let account = try T.abandonAccount()
        let transport = try Self.probeTransport(account: account)
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: T.esploraProviders)
        // Sem a segunda pergunta (`hedge`): com a maquina carregada, uma resposta de mentira passava dos 2 s e o mesmo
        // endereco ia a um segundo provedor (falha falsa na suite inteira, 12/12/2026). A segunda pergunta tem os testes dela.
        #expect(try await reader.usageProbe(account, hedge: nil) == false)
        let asked = transport.requests.map(\.url.lastPathComponent)
        let expected = Set(try Self.probeAddresses(account))
        #expect(asked.count == 21 && Set(asked) == expected)
        let keyHex = Hex.encode(account.accountKey.publicKey)
        #expect(transport.requests.allSatisfy { !$0.url.absoluteString.contains("pub") && !$0.url.absoluteString.contains(keyHex) })
        // Repartidos entre os provedores, como a varredura.
        #expect(Set(transport.requests.compactMap(\.url.host)).count == 3)
        // Os valores medidos em 10/12/2026.
        #expect(UTXOReader.usageProbeParallelism(for: .bitcoin) == 12)
        #expect(UTXOReader.usageProbeParallelism(for: .litecoin) == 4 && UTXOReader.usageProbeParallelism(for: .dogecoin) == 4)
        #expect(UTXOReader.usageProbeHedge == .seconds(2))
    }

    /// As respostas na ordem da sonda (`order`): o endereco da posicao k so responde depois de todos os de antes dele terem
    /// respondido. Sem isso, a contagem dependia do agendador: com varios no ar, os de depois do usado podiam responder antes
    /// dele e abrir vagas para mais enderecos (a falha de 10/12/2026 na suite inteira, que passava sozinha). A espera e um
    /// sinal do proprio teste (as posicoes respondidas), e cede ao cancelamento: o que o grupo cancela depois do usado sai sem
    /// ser contado nem respondido. `sent`: os enderecos que sairam, cada um uma vez.
    final class InOrderTransport: ChainReaderTransport, @unchecked Sendable {
        let base: ReaderBFakeTransport
        let order: [String: Int]
        private let lock = NSLock()
        private var answered = Set<Int>()
        private var log: [String] = []
        init(base: ReaderBFakeTransport, order: [String]) {
            self.base = base
            self.order = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        }
        var sent: [String] { lock.withLock { log } }
        func fetch(_ url: URL) async throws -> Data {
            try Task.checkCancellation()
            let address = url.lastPathComponent
            guard let position = order[address] else { return try await base.fetch(url) }
            lock.withLock { log.append(address) }
            while !lock.withLock({ (0..<position).allSatisfy(answered.contains) }) {
                try await Task.sleep(for: .milliseconds(1))
            }
            let data = try await base.fetch(url)
            lock.withLock { _ = answered.insert(position) }
            return data
        }
        func send(_ url: URL, body: Data, contentType: String, timeout: TimeInterval) async throws -> Data {
            try await base.send(url, body: body, contentType: contentType, timeout: timeout)
        }
    }

    @Test("Sonda de uso: para no primeiro endereco com historico", arguments: [1, 4, UTXOReader.usageProbeParallelism(for: .bitcoin)])
    func usageProbeStopsAtFirstUsed(parallelism: Int) async throws {
        let account = try T.abandonAccount()
        // Recebimento 5: o setimo da ordem (recebimento 0, troco 0, recebimento 1 a 19).
        let order = try Self.probeAddresses(account)
        let transport = InOrderTransport(base: try Self.probeTransport(account: account, used: [(false, 5)]), order: order)
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: T.esploraProviders)
        // Sem o `hedge` (o teste dele e outro): nenhum relogio decide quantos pedidos saem.
        #expect(try await reader.usageProbe(account, parallelism: parallelism, hedge: nil) == true)
        // Ate o usado, mais os que ja estavam no ar com ele; nunca a lista inteira. Um pedido por endereco, na ordem.
        let sent = transport.sent
        #expect(sent.count >= 7 && sent.count <= 7 + parallelism - 1, "\(sent.count) pedidos com \(parallelism) por vez")
        #expect(Set(sent).count == sent.count && Set(order.prefix(7)).isSubset(of: Set(sent)))
        #expect(Set(sent).isSubset(of: Set(order.prefix(7 + parallelism - 1))))
        if parallelism == 1 { #expect(sent == Array(order.prefix(7))) }

        let first = InOrderTransport(base: try Self.probeTransport(account: account, used: [(false, 0)]), order: order)
        #expect(try await UTXOReader(chain: .bitcoin, transport: first, providers: T.esploraProviders)
            .usageProbe(account, parallelism: 1, hedge: nil) == true)
        #expect(first.sent == [order[0]])
    }

    @Test("Sonda de uso: o troco 0 com historico conta, e o troco 1 em diante nao e lido")
    func usageProbeChangeZero() async throws {
        let account = try T.abandonAccount()
        let change = try Self.probeTransport(account: account, used: [(true, 0)])
        #expect(try await UTXOReader(chain: .bitcoin, transport: change, providers: T.esploraProviders).usageProbe(account) == true)
        let later = try Self.probeTransport(account: account, used: [(true, 1)])
        #expect(try await UTXOReader(chain: .bitcoin, transport: later, providers: T.esploraProviders).usageProbe(account) == false)
        #expect(!later.requests.contains { $0.url.lastPathComponent == (try? account.address(change: true, index: 1).address) })
    }

    @Test("Sonda de uso: um endereco que falha em todos os provedores lanca, nunca vazia", arguments: [1, UTXOReader.usageProbeParallelism(for: .bitcoin)])
    func usageProbeFailure(parallelism: Int) async throws {
        let account = try T.abandonAccount()
        let transport = try Self.probeTransport(account: account, failing: [(false, 12)])
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: T.esploraProviders)
        await #expect(throws: HTTPClient.Failure.status(500)) { try await reader.usageProbe(account, parallelism: parallelism) }
        // Com historico num endereco antes do que falha, a resposta e "usada".
        let used = try Self.probeTransport(account: account, used: [(false, 3)], failing: [(false, 12)])
        let usedReader = try UTXOReader(chain: .bitcoin, transport: used, providers: T.esploraProviders)
        #expect(try await usedReader.usageProbe(account, parallelism: 1) == true)
    }

    /// Um provedor que nunca responde (so volta cancelado), como o mempool.emzy.de no timeout; os outros, os de `base`.
    final class StalledHostTransport: ChainReaderTransport, @unchecked Sendable {
        let base: ReaderBFakeTransport
        let stalled: String
        private let lock = NSLock()
        private var stalledLog: [String] = []
        init(base: ReaderBFakeTransport, stalled: String) { self.base = base; self.stalled = stalled }
        var stalledRequests: Int { lock.withLock { stalledLog.count } }
        /// O ultimo pedaco do caminho de cada pedido ao provedor mudo (o endereco, nas leituras por endereco).
        var stalledAddresses: [String] { lock.withLock { stalledLog } }
        func fetch(_ url: URL) async throws -> Data {
            if url.host == stalled {
                lock.withLock { stalledLog.append(url.lastPathComponent) }
                try await Task.sleep(for: .seconds(600))
                throw HTTPClient.Failure.timeout
            }
            return try await base.fetch(url)
        }
        func send(_ url: URL, body: Data, contentType: String, timeout: TimeInterval) async throws -> Data {
            try await base.send(url, body: body, contentType: contentType, timeout: timeout)
        }
    }

    @Test("Sonda de uso: o endereco preso num provedor mudo vai ao seguinte depois do `hedge`", .timeLimit(.minutes(10)))
    func usageProbeHedge() async throws {
        let account = try T.abandonAccount()
        let empty = StalledHostTransport(base: try Self.probeTransport(account: account), stalled: "esplora-b.test")
        let reader = try UTXOReader(chain: .bitcoin, transport: empty, providers: T.esploraProviders)
        // Sem o `hedge`, os enderecos do esplora-b esperavam os 600 s; com ele, a resposta sai dos outros dois.
        #expect(try await reader.usageProbe(account, hedge: .milliseconds(50)) == false)
        #expect(empty.stalledRequests > 0)

        let used = StalledHostTransport(base: try Self.probeTransport(account: account, used: [(false, 4)]), stalled: "esplora-b.test")
        let usedReader = try UTXOReader(chain: .bitcoin, transport: used, providers: T.esploraProviders)
        #expect(try await usedReader.usageProbe(account, hedge: .milliseconds(50)) == true)
    }

    @Test("Sonda de uso: a carteira de observacao le so o endereco dela")
    func usageProbeAddressOnly() async throws {
        let account = try T.abandonAccount()
        let transport = try Self.probeTransport(account: account, used: [(false, 0)])
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: T.esploraProviders)
        #expect(try await reader.usageProbe(address: T.abandonReceive0, hedge: Self.healthyHedge) == true)
        #expect(try await reader.usageProbe(address: try account.address(change: false, index: 1).address, hedge: Self.healthyHedge) == false)
        #expect(transport.requests.count == 2)
    }

    // MARK: Varredura com o hedge (11/12/2026)

    /// O provedor mudo nunca responde, e o hedge sempre vence por ele; os outros respondem na hora. Meio segundo: com a suite
    /// inteira rodando, uma resposta na hora nunca demora isso, e nenhum endereco que respondeu ganha segunda pergunta (com
    /// 20 ms, ganhava, e a contagem de pedidos variava).
    static let scanHedge: Duration = .milliseconds(500)

    /// O `hedge` sem relogio (17/12/2026): a segunda pergunta sai quando a primeira esta no provedor mudo, e nunca com ela num
    /// provedor que responde (a resposta dele cancela a espera). Com os 500 ms reais, a suite inteira em paralelo numa maquina
    /// carregada fazia a resposta de mentira de um provedor sao passar do `hedge`, e o endereco ia tambem a outro provedor.
    static func hedgeAtMute(_ host: String) -> @Sendable (Duration, ProviderTrace) async throws -> Void {
        { _, first in
            while first.current?.baseURL.host != host { try await Task.sleep(for: .milliseconds(2)) }
        }
    }

    /// Os enderecos que cada host recebeu, do registro do dublê.
    static func addresses(_ transport: ReaderBFakeTransport, host: String) -> [String] {
        transport.requests.filter { $0.url.host == host }.map(\.url.lastPathComponent)
    }

    @Test("Varredura: o provedor mudo nao segura a varredura, o endereco atrasado vai a um segundo provedor so, e o mudo sai")
    func discoveryHedgeMuteProvider() async throws {
        let account = try T.abandonAccount()
        let base = try Self.probeTransport(account: account)
        let transport = StalledHostTransport(base: base, stalled: "esplora-b.test")
        var reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: T.esploraProviders)
        // Sem depender da carga da maquina: a segunda resposta conta como rapida (`benchLatency`), e a segunda pergunta sai
        // pela primeira presa no mudo, e nao pelo relogio (`hedgeAtMute`).
        reader.benchLatency = .seconds(600)
        // O mudo nunca responde: sem o hedge, a varredura esperaria por ele para sempre.
        let found = try await UTXOReader.$hedgeWait.withValue(Self.hedgeAtMute("esplora-b.test")) {
            try await reader.discover(account, hedge: Self.scanHedge)
        }
        #expect(found.used.isEmpty && found.scanned.count == 40)
        #expect(found.nextReceive.index == 0 && found.nextChange.index == 0)

        // O mudo recebeu so o endereco dele do primeiro lote (recebimento 0 a 3, um por provedor na ordem: o 1 e dele). A
        // segunda pergunta venceu, e ele foi para o banco com os dois outros donos ainda repartindo.
        let delayed = try account.address(change: false, index: 1).address
        #expect(transport.stalledAddresses == [delayed])
        #expect(await reader.pool.benched(T.esploraProviders[1]) != nil)
        #expect(await reader.pool.benched(T.esploraProviders[0]) == nil)
        #expect(await reader.pool.benched(T.esploraProviders[2]) == nil)

        // Os outros dois leram cada endereco uma vez, e o atrasado so mais uma: no seguinte da ordem dele.
        let a = Self.addresses(base, host: "esplora-a.test"), c = Self.addresses(base, host: "esplora-c.test")
        #expect(a.count + c.count == 40 && Set(a + c).count == 40, "\(a.count) \(c.count) \(Set(a + c).count)")
        #expect(c.contains(delayed) && !a.contains(delayed))
        // A reparticao: um terco no primeiro lote, metade depois do banco, mais o atrasado. Ninguem ve a conta inteira.
        #expect(a.count <= 40 / 2 + 1 && c.count <= 40 / 2 + 1, "\(a.count) e \(c.count)")
    }

    @Test("Dois provedores lentos ao mesmo tempo: so um vai para o banco, e os dois que sobram continuam repartindo")
    func slowBenchKeepsTwoOwners() async throws {
        let pool = ProviderPool(T.esploraProviders)
        let sharing: @Sendable (ProviderPool.Provider) -> Bool = { UTXOBackend.of($0).sharesAddressLoad }
        await pool.benchSlow(T.esploraProviders[2], keeping: 2, eligible: sharing)
        await pool.benchSlow(T.esploraProviders[0], keeping: 2, eligible: sharing)
        #expect(await pool.benched(T.esploraProviders[2]) != nil)
        // O segundo so conta uma falha: tirado, sobraria a blockstream sozinha com a conta inteira.
        #expect(await pool.benched(T.esploraProviders[0]) == nil)
        #expect(await pool.available().count == 2)
        // Tres seguidas tiram mesmo assim (a regra das falhas de sempre).
        await pool.benchSlow(T.esploraProviders[0], keeping: 2, eligible: sharing)
        await pool.benchSlow(T.esploraProviders[0], keeping: 2, eligible: sharing)
        #expect(await pool.benched(T.esploraProviders[0]) != nil)
    }

    @Test("Varredura: com so mais um dono repartindo, o mudo nao vai para o banco de vez, e cada endereco dele vai a um outro so")
    func discoveryHedgeTwoProviders() async throws {
        let account = try T.abandonAccount()
        let base = try Self.probeTransport(account: account)
        let transport = StalledHostTransport(base: base, stalled: "esplora-b.test")
        let providers = Array(T.esploraProviders.prefix(2))
        var reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: providers)
        // Sem depender da carga da maquina: a segunda resposta conta como rapida (`benchLatency`), e a segunda pergunta sai
        // pela primeira presa no mudo (`hedgeAtMute`).
        reader.benchLatency = .seconds(600)
        let found = try await UTXOReader.$hedgeWait.withValue(Self.hedgeAtMute("esplora-b.test")) {
            try await reader.discover(account, hedge: Self.scanHedge)
        }
        #expect(found.used.isEmpty && found.scanned.count == 40)
        // Cada atrasado conta uma falha (tres seguidas tiram por 60 s): o mudo recebe os do comeco e para de receber, em vez
        // de ir para o banco no primeiro e mandar a conta inteira para o outro desde ali.
        let muted = transport.stalledAddresses
        #expect(muted.count >= 3 && muted.count < 20 && Set(muted).count == muted.count, "\(muted.count)")
        #expect(await reader.pool.benched(providers[1]) != nil)
        // Cada endereco atrasado foi ao outro exatamente uma vez, e nenhum endereco foi pedido duas vezes a ele.
        let a = Self.addresses(base, host: "esplora-a.test")
        #expect(a.count == 40 && Set(a).count == 40 && Set(muted).isSubset(of: Set(a)), "\(a.count) \(Set(a).count) \(muted.count)")
    }

    @Test("Varredura com o hedge: o endereco que falha em todos os provedores lanca, nunca sai vazia")
    func discoveryHedgeAllFail() async throws {
        let account = try T.abandonAccount()
        let failing = try Self.probeTransport(account: account, failing: [(false, 12)])
        let reader = try UTXOReader(chain: .bitcoin, transport: failing, providers: T.esploraProviders)
        await #expect(throws: HTTPClient.Failure.status(500)) { try await reader.discover(account, hedge: Self.scanHedge) }
        // O troco tambem: o troco 7 falha em todos.
        let change = try Self.probeTransport(account: account, failing: [(true, 7)])
        let changeReader = try UTXOReader(chain: .bitcoin, transport: change, providers: T.esploraProviders)
        await #expect(throws: HTTPClient.Failure.status(500)) { try await changeReader.discover(account, hedge: Self.scanHedge) }
        // Mudo num e falha nos outros: a segunda pergunta falha e a primeira segue esperando o mudo (no app, ate o timeout
        // dele). Cortada, a varredura sai com erro, nunca vazia.
        let stalled = StalledHostTransport(base: try Self.probeTransport(account: account, failing: [(false, 1)]), stalled: "esplora-b.test")
        let stuck = try UTXOReader(chain: .bitcoin, transport: stalled, providers: T.esploraProviders)
        let attempt = Task { try await stuck.discover(account, gapLimit: 3, hedge: Self.scanHedge) }
        while stalled.stalledRequests == 0 { try await Task.sleep(for: .milliseconds(5)) }
        attempt.cancel()
        await #expect(throws: (any Error).self) { _ = try await attempt.value }
    }

    /// A Dogecoin na ordem do app (`Endpoints.dogecoin`), em hosts de mentira: Bitcore sem moedas, SoChain com o resumo de
    /// endereco sem uso gravado, Blockcypher sem transacao.
    static func dogeTransport() throws -> ReaderBFakeTransport {
        let transport = ReaderBFakeTransport()
        let unused = try T.fixture("sochain-doge-summary-unused.json")
        transport.onPrefix("bitcore.test/api/DOGE/mainnet/address/") { _, _ in Data("[]".utf8) }
        transport.onPrefix("sochain.test/api/v3/address_summary/DOGE/") { _, _ in unused }
        transport.onPrefix("cypher.test/v1/doge/main/addrs/") { url, _ in
            Data(#"{"address":"\#(url.lastPathComponent)","final_n_tx":0}"#.utf8)
        }
        return transport
    }

    static let dogeProviders = [
        T.provider("bitcore", "https://bitcore.test/api/DOGE/mainnet"),
        T.provider("sochain", "https://sochain.test/api/v3"),
        T.provider("blockcypher", "https://cypher.test/v1/doge/main"),
        T.provider("blockchair", "https://chair.test/dogecoin"),
    ]

    /// Desde 11/12/2026 (SoChain no lugar da Atomic da Dogecoin): antes a Bitcore lia sozinha e a Blockcypher recebia os
    /// atrasados.
    @Test("Dogecoin: a Bitcore e a SoChain repartem a varredura na frente; com a Bitcore muda, a SoChain le o resto")
    func dogecoinDiscoveryOrder() async throws {
        #expect(Endpoints.dogecoin.map(\.name) == Self.dogeProviders.map(\.name))
        let account = try T.abandonAccount(chain: .dogecoin, kind: .p2pkh)
        let healthy = try Self.dogeTransport()
        // Com o `hedge` longo (`healthyHedge`): na suite inteira uma resposta de mentira passou dos 2 s e o endereco foi tambem a
        // SoChain (a Bitcore com 21, c-117).
        let found = try await UTXOReader(chain: .dogecoin, transport: healthy, providers: Self.dogeProviders)
            .discover(account, hedge: Self.healthyHedge)
        #expect(found.scanned.count == 40 && found.used.isEmpty)
        #expect(Set(healthy.requests.compactMap(\.url.host)) == ["bitcore.test", "sochain.test"])
        // Cada dono ve a metade: os indices pares na Bitcore, os impares na SoChain, sem endereco repetido entre os dois.
        let bitcore = Self.addresses(healthy, host: "bitcore.test")
        let sochain = Self.addresses(healthy, host: "sochain.test")
        #expect(bitcore.count == 20 && sochain.count == 20 && Set(bitcore).isDisjoint(with: Set(sochain)))
        #expect(Set(bitcore + sochain) == Set(found.scanned.map(\.address)))
        #expect(Set(found.scanned.filter { $0.index % 2 == 0 }.map(\.address)) == Set(bitcore))

        // A Bitcore muda: o hedge leva cada endereco dela a SoChain, um a um, e nunca a Blockcypher, a Blockchair nem de
        // volta a Bitcore.
        let base = try Self.dogeTransport()
        let mute = StalledHostTransport(base: base, stalled: "bitcore.test")
        let reader = try UTXOReader(chain: .dogecoin, transport: mute, providers: Self.dogeProviders)
        // A segunda pergunta pela primeira presa na Bitcore, e nao pelo relogio (`hedgeAtMute`).
        let slow = try await UTXOReader.$hedgeWait.withValue(Self.hedgeAtMute("bitcore.test")) {
            try await reader.discover(account, hedge: Self.scanHedge)
        }
        #expect(slow.scanned.count == 40)
        let soChain = Self.addresses(base, host: "sochain.test")
        #expect(soChain.count == 40 && Set(soChain).count == 40, "\(soChain.count) \(Set(soChain).count) \(mute.stalledAddresses.count)")
        #expect(Set(mute.stalledAddresses).isSubset(of: Set(soChain)) && Set(mute.stalledAddresses).count == mute.stalledAddresses.count)
        #expect(!base.requests.contains { ["cypher.test", "chair.test"].contains($0.url.host ?? "") })
    }

    /// Uma descoberta com os enderecos usados escolhidos, de recebimento e de troco, para o historico.
    static func discovery(_ account: UTXOAccount, receive: [UInt32], change: [UInt32]) throws -> UTXODiscovery {
        let used = try receive.map { try account.address(change: false, index: $0) } + change.map { try account.address(change: true, index: $0) }
        let nextReceive = try account.address(change: false, index: (receive.max() ?? 0) + 1)
        let nextChange = try account.address(change: true, index: (change.max() ?? 0) + 1)
        return UTXODiscovery(
            account: account, gapLimit: 20, used: used, scanned: used + [nextReceive, nextChange], nextReceive: nextReceive, nextChange: nextChange
        )
    }

    /// Os hosts que receberam algum pedido com o endereco no caminho, por endereco usado.
    static func hosts(_ transport: ReaderBFakeTransport, of discovery: UTXODiscovery) -> [String: Set<String>] {
        Dictionary(uniqueKeysWithValues: discovery.used.map { address in
            (address.address, Set(transport.requests.filter { $0.url.pathComponents.contains(address.address) }.compactMap(\.url.host)))
        })
    }

    /// Na Dogecoin ninguem da o historico com a transacao inteira (`servesFullHistory`). Antes de 11/12/2026 o `prefer` sem
    /// ninguem que o servisse cortava o giro, e o historico de todo endereco usado ia a Bitcore: um dono so via a conta.
    @Test("Dogecoin: o historico reparte os enderecos usados como a varredura, pares na Bitcore e impares na SoChain")
    func dogecoinHistoryOrder() async throws {
        let account = try T.abandonAccount(chain: .dogecoin, kind: .p2pkh)
        let discovery = try Self.discovery(account, receive: [0, 1, 2, 3, 4, 5], change: [0, 1, 2])
        let transport = try Self.dogeTransport()
        // Historico vazio nos dois donos: a Bitcore ja responde `[]` em todo endereco (`dogeTransport`); a SoChain, no
        // envelope dela, pagina 1 sem transacao.
        transport.onPrefix("sochain.test/api/v3/transactions/DOGE/") { _, _ in
            Data(#"{"status":"success","data":{"transactions":[]}}"#.utf8)
        }
        // A altura (`tipHeight`) vai aos tres primeiros, sem endereco nenhum.
        transport.on("bitcore.test/api/DOGE/mainnet/block/tip", data: try T.fixture("bitcore-doge-tip.json"))
        transport.on("sochain.test/api/v3/network_info/DOGE", data: try T.fixture("sochain-doge-network-info.json"))
        transport.on("cypher.test/v1/doge/main", data: try T.fixture("blockcypher-doge-chain.json"))
        let reader = try UTXOReader(chain: .dogecoin, transport: transport, providers: Self.dogeProviders)
        _ = try await reader.history(discovery, hedge: Self.healthyHedge)

        // Cada endereco usado foi a um dono so, o mesmo da varredura: indice par na Bitcore, impar na SoChain (recebimento e
        // troco pela mesma regra). Nenhum foi aos dois, nem a Blockcypher ou a Blockchair.
        let hosts = Self.hosts(transport, of: discovery)
        for address in discovery.used {
            let owner = address.index % 2 == 0 ? "bitcore.test" : "sochain.test"
            #expect(hosts[address.address] == [owner], "\(address.path): \(hosts[address.address] ?? [])")
        }
        // E foi o historico que cada um leu: um pedido por endereco, no caminho do historico de cada provedor.
        let even = discovery.used.filter { $0.index % 2 == 0 }.count
        let bitcore = transport.requests.filter { $0.url.host == "bitcore.test" && $0.url.lastPathComponent == "txs" }
        let sochain = transport.requests.filter { $0.url.host == "sochain.test" && $0.url.path.contains("/transactions/DOGE/") }
        #expect(bitcore.count == even && sochain.count == discovery.used.count - even, "\(bitcore.count) \(sochain.count)")
        // A Blockcypher so deu a altura; a Blockchair nem foi perguntada.
        #expect(transport.requests.allSatisfy { $0.url.host != "chair.test" && ($0.url.host != "cypher.test" || $0.url.path == "/v1/doge/main") })
    }

    /// O giro com `prefer` de quem tem quem o sirva, como antes de 11/12/2026: os que servem giram entre si, e quem nao
    /// serve, mesmo repartindo a carga (Bitcore), nunca le na frente.
    @Test("Bitcoin e Litecoin: o historico gira so entre os que dao a transacao inteira, e os outros nunca leem na frente")
    func historyOrderWithPreferred() async throws {
        // Bitcoin na ordem do app (tres Esplora), e com uma Bitcore de mentira na frente da lista.
        #expect(UTXOReader.providers(for: .bitcoin).map(\.name) == T.esploraProviders.map(\.name))
        let bitcoin = try Self.discovery(try T.abandonAccount(), receive: [0, 1, 2, 3, 4, 5], change: [0, 1, 2])
        let btcBitcore = T.provider("bitcore", "https://btc-bc.test/api/BTC/mainnet")
        for providers in [T.esploraProviders, [btcBitcore] + T.esploraProviders] {
            let transport = ReaderBFakeTransport()
            for host in ["esplora-a.test", "esplora-b.test", "esplora-c.test"] {
                transport.on("\(host)/api/blocks/tip/height", text: try T.text("esplora-tip-height.txt"))
                transport.onPrefix("\(host)/api/address/") { _, _ in Data("[]".utf8) }
            }
            let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: providers)
            _ = try await reader.history(bitcoin, hedge: Self.healthyHedge)
            let hosts = Self.hosts(transport, of: bitcoin)
            for address in bitcoin.used {
                let owner = ["esplora-a.test", "esplora-b.test", "esplora-c.test"][Int(address.index) % 3]
                #expect(hosts[address.address] == [owner], "\(providers.count) \(address.path): \(hosts[address.address] ?? [])")
            }
        }

        // Litecoin na ordem do app: litecoinspace e Atomic giram; a Bitcore reparte a carga mas nao da a transacao inteira.
        let litecoin = [
            T.provider("litecoinspace", "https://ltc-space.test/api"), T.provider("atomic", "https://ltc-bb.test/api/v2"),
            T.provider("blockcypher", "https://ltc-cy.test/v1/ltc/main"), T.provider("bitcore", "https://ltc-bc.test/api/LTC/mainnet"),
            T.provider("blockchair", "https://ltc-ch.test/litecoin"),
        ]
        #expect(UTXOReader.providers(for: .litecoin).map(\.name) == litecoin.map(\.name))
        let discovery = try Self.discovery(try T.abandonAccount(chain: .litecoin), receive: [0, 1, 2, 3, 4, 5], change: [0, 1, 2])
        func ltcTransport() throws -> ReaderBFakeTransport {
            let transport = ReaderBFakeTransport()
            transport.on("ltc-space.test/api/blocks/tip/height", text: try T.text("esplora-tip-height.txt"))
            transport.onPrefix("ltc-space.test/api/address/") { _, _ in Data("[]".utf8) }
            transport.onPrefix("ltc-bb.test/api/v2/address/") { url, _ in
                Data(#"{"address":"\#(url.lastPathComponent)","transactions":[]}"#.utf8)
            }
            return transport
        }
        let healthy = try ltcTransport()
        _ = try await UTXOReader(chain: .litecoin, transport: healthy, providers: litecoin).history(discovery, hedge: Self.healthyHedge)
        let hosts = Self.hosts(healthy, of: discovery)
        for address in discovery.used {
            let owner = address.index % 2 == 0 ? "ltc-space.test" : "ltc-bb.test"
            #expect(hosts[address.address] == [owner], "\(address.path): \(hosts[address.address] ?? [])")
        }

        // Com a Atomic no banco sobra um so que serve: ele le tudo, e a Bitcore continua fora do giro.
        let alone = try ltcTransport()
        var reader = try UTXOReader(chain: .litecoin, transport: alone, providers: litecoin)
        // Sem depender da carga da maquina: a segunda resposta conta como rapida (`benchLatency`).
        reader.benchLatency = .seconds(600)
        await reader.pool.reportFailure(litecoin[1], error: HTTPClient.Failure.status(429))
        #expect(await reader.pool.benched(litecoin[1]) != nil)
        _ = try await reader.history(discovery, hedge: Self.healthyHedge)
        #expect(Self.hosts(alone, of: discovery).values.allSatisfy { $0 == ["ltc-space.test"] })
    }

    // MARK: Moedas

    static func coinTransport(utxo: Data? = nil, hex: String? = nil) throws -> ReaderBFakeTransport {
        let transport = ReaderBFakeTransport()
        transport.on("esplora-a.test/api/blocks/tip/height", text: try T.text("esplora-tip-height.txt"))
        transport.on("esplora-a.test/api/address/\(T.fundedAddress)/utxo", data: try utxo ?? T.fixture("esplora-utxo.json"))
        transport.on("esplora-a.test/api/tx/\(T.fundedTxid)/hex", text: try hex ?? T.text("esplora-tx-hex.txt"))
        return transport
    }

    @Test("Moeda com a transacao anterior inteira, conferida pelo txid e pelo script")
    func coins() async throws {
        let address = try T.derived(publicKeyHex: T.fundedPublicKey)
        #expect(address.address == T.fundedAddress)
        let reader = try UTXOReader(chain: .bitcoin, transport: try Self.coinTransport(), providers: [T.esploraProviders[0]])
        let reading = try await reader.coins(for: [address])
        #expect(reading.rejected.isEmpty)
        #expect(reading.coins.count == 1)
        let coin = try #require(reading.coins.first)
        #expect(coin.outpoint.txid.hex == T.fundedTxid && coin.outpoint.vout == 1)
        #expect(coin.path == address.path && coin.publicKey == address.publicKey)
        // Bloco 968.627, topo 968.650.
        #expect(coin.confirmations == 24)
        #expect(reading.values[coin.outpoint] == 98_089)
        #expect(reading.confirmedTotal == 98_089 && reading.pendingTotal == 0)
        #expect(try UTXOPreviousOutput.verify(previousTransaction: coin.previousTransaction, outpoint: coin.outpoint).value == 98_089)
    }

    /// Moedas de um endereco numa resposta Esplora: (valor, confirmada).
    static func esploraUTXO(_ coins: [(UInt64, Bool)]) -> Data {
        let items = coins.enumerated().map { index, coin in
            let status = coin.1 ? "{\"confirmed\":true,\"block_height\":968627,\"block_hash\":\"\(String(repeating: "0", count: 64))\",\"block_time\":1760000000}" : "{\"confirmed\":false}"
            return "{\"txid\":\"\(String(repeating: String(index % 10), count: 64))\",\"vout\":\(index),\"status\":\(status),\"value\":\(coin.0)}"
        }
        return Data("[\(items.joined(separator: ","))]".utf8)
    }

    @Test("Aviso de recebimento: so o confirmado, em dois provedores, o menor (pentest M1)")
    func confirmedBalanceForReceipts() async throws {
        let address = T.abandonReceive0
        let transport = ReaderBFakeTransport()
        // A: 50.000 confirmados e 40.000 na mempool (o pagamento que o RBF desfaz).
        transport.on("esplora-a.test/api/address/\(address)/utxo", data: Self.esploraUTXO([(50_000, true), (40_000, false)]))
        // B mente para cima: 90.000 confirmados. Vale o menor.
        transport.on("esplora-b.test/api/address/\(address)/utxo", data: Self.esploraUTXO([(90_000, true)]))
        transport.on("esplora-c.test/api/address/\(address)/utxo", status: 500)
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: T.esploraProviders)
        #expect(try await reader.confirmedBalance(addresses: [address]) == 50_000)

        // Um provedor so respondendo: nao basta, nada de aviso.
        let lonely = ReaderBFakeTransport()
        lonely.on("esplora-a.test/api/address/\(address)/utxo", data: Self.esploraUTXO([(50_000, true)]))
        lonely.on("esplora-b.test/api/address/\(address)/utxo", status: 500)
        lonely.on("esplora-c.test/api/address/\(address)/utxo", status: 500)
        let single = try UTXOReader(chain: .bitcoin, transport: lonely, providers: T.esploraProviders)
        await #expect(throws: ChainReaderError.notEnoughSources(needed: 2, got: 1)) {
            _ = try await single.confirmedBalance(addresses: [address])
        }
        let alone = try UTXOReader(chain: .bitcoin, transport: transport, providers: [T.esploraProviders[0]])
        await #expect(throws: ChainReaderError.notEnoughSources(needed: 2, got: 1)) {
            _ = try await alone.confirmedBalance(addresses: [address])
        }
    }

    @Test("Envio sem resposta: o Esplora que diz {\"confirmed\":false} de um id que nunca viu nao conta como quem conhece")
    func knowledgeOfANeverBroadcastTransaction() async throws {
        let txid = String(repeating: "ab", count: 32)
        let neverSeen = ReaderBFakeTransport()
        for host in ["esplora-a.test", "esplora-b.test", "esplora-c.test"] {
            // O que a Blockstream e a mempool.space respondem de verdade (18/11/2026) para um id sorteado.
            neverSeen.on("\(host)/api/tx/\(txid)/status", text: #"{"confirmed":false}"#)
            neverSeen.on("\(host)/api/tx/\(txid)", status: 404)
        }
        let unknown = try await UTXOReader(chain: .bitcoin, transport: neverSeen, providers: T.esploraProviders).knowledge(txid: txid)
        #expect(unknown.answered == 2 && unknown.knowing == 0)

        // Na fila de um so: conhece. A transacao com outro id nao vale como resposta.
        let inOneMempool = ReaderBFakeTransport()
        inOneMempool.on("esplora-a.test/api/tx/\(txid)", status: 404)
        inOneMempool.on("esplora-b.test/api/tx/\(txid)", text: Self.esploraTransaction(txid))
        inOneMempool.on("esplora-c.test/api/tx/\(txid)", status: 404)
        let seen = try await UTXOReader(chain: .bitcoin, transport: inOneMempool, providers: T.esploraProviders).knowledge(txid: txid)
        #expect(seen.answered == 2 && seen.knowing == 1)
        let lying = ReaderBFakeTransport()
        lying.on("esplora-a.test/api/tx/\(txid)", text: Self.esploraTransaction(String(repeating: "cd", count: 32)))
        lying.on("esplora-b.test/api/tx/\(txid)", status: 404)
        lying.on("esplora-c.test/api/tx/\(txid)", status: 404)
        let refused = try await UTXOReader(chain: .bitcoin, transport: lying, providers: T.esploraProviders).knowledge(txid: txid)
        #expect(refused.answered == 2 && refused.knowing == 0)
    }

    static func esploraTransaction(_ txid: String) -> String {
        #"{"txid":"\#(txid)","vin":[],"vout":[],"fee":200,"status":{"confirmed":false}}"#
    }

    @Test("Aviso de recebimento: endereco por endereco, provedor fixo sem contingencia, outro dono confere toda mudanca")
    func receiptBalancesPerAddress() async throws {
        let address = T.abandonReceive0
        let providers = T.esploraProviders
        func host(_ provider: ProviderPool.Provider) -> String { provider.baseURL.host ?? "" }
        // Um sal em que o fixo e o primeiro da lista, e o segundo dono e o segundo.
        let salt = try #require((UInt64(0)..<500).first { salt in
            UTXOReader.fixedProvider(address, salt: salt, providers: providers) == providers[0]
                && UTXOReader.witnessProvider(address, salt: salt, providers: providers) == providers[1]
        })
        let (a, b, c) = (host(providers[0]), host(providers[1]), host(providers[2]))
        func read(_ values: [String: Int?], previous: UInt64?) async throws -> UInt64? {
            let transport = ReaderBFakeTransport()
            for provider in providers {
                let key = "\(host(provider))/api/address/\(address)/utxo"
                if let value = values[host(provider)] ?? nil {
                    transport.on(key, data: Self.esploraUTXO([(UInt64(value), true)]))
                } else {
                    transport.on(key, status: 500)
                }
            }
            let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: providers)
            return try await reader.receiptBalances(addresses: [address], salt: salt, previous: previous.map { [address: $0] } ?? [:])[address]
        }

        // A revisao: o fixo (A) cai, B mente 1 BTC, C diz a verdade. Fica o valor anterior, nunca o de B.
        #expect(try await read([a: nil, b: 100_000_000, c: 0], previous: 0) == 0)
        // Subida: o fixo e o outro dono tem de bater exatamente.
        #expect(try await read([a: 50_000, b: 50_000, c: 0], previous: 0) == 50_000)
        #expect(try await read([a: 60_000, b: 50_000, c: 0], previous: 0) == 0)
        // O fixo inventa e o outro dono nao confirma: fica o anterior.
        #expect(try await read([a: 100_000_000, b: 0, c: 0], previous: 0) == 0)
        // O fixo diz 0 com 1 BTC na verdade: a queda nao e aceita.
        #expect(try await read([a: 0, b: 100_000_000, c: 0], previous: 100_000_000) == 100_000_000)
        // Queda de verdade, nos dois donos.
        #expect(try await read([a: 40_000, b: 40_000, c: 0], previous: 100_000) == 40_000)
        // Sem mudanca: um so.
        #expect(try await read([a: 70_000, b: nil, c: nil], previous: 70_000) == 70_000)
        // Saldo de partida: os dois donos iguais; o fixo mentindo 0 nao vira base.
        #expect(try await read([a: 70_000, b: 70_000, c: nil], previous: nil) == 70_000)
        #expect(try await read([a: 0, b: 100_000_000, c: 0], previous: nil) == nil)
        #expect(try await read([a: 70_000, b: nil, c: 70_000], previous: nil) == nil)
        #expect(try await read([a: nil, b: 70_000, c: 70_000], previous: nil) == nil)
    }

    @Test("Aviso: um provedor fora do ar cala so os enderecos dele, e os outros seguem")
    func receiptOneOwnerDown() async throws {
        let providers = T.esploraProviders
        let addresses = try (0..<6).map { try ReaderBTest.abandonAccount().address(change: false, index: UInt32($0)).address }
        let down = providers[0].baseURL.host ?? ""
        let transport = ReaderBFakeTransport()
        for provider in providers where provider.baseURL.host != down {
            for address in addresses { transport.on("\(provider.baseURL.host ?? "")/api/address/\(address)/utxo", data: Self.esploraUTXO([(10_000, true)])) }
        }
        for address in addresses { transport.on("\(down)/api/address/\(address)/utxo", status: 500) }
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: providers)
        let salt: UInt64 = 7
        let read = try await reader.receiptBalances(addresses: addresses, salt: salt, previous: [:])
        for address in addresses {
            let touched = [UTXOReader.fixedProvider(address, salt: salt, providers: providers), UTXOReader.witnessProvider(address, salt: salt, providers: providers)]
            #expect((read[address] != nil) == !touched.contains { $0.baseURL.host == down }, "\(address)")
        }
    }

    @Test("O provedor fixo do aviso depende do sal e nao da lista dos que estao no ar")
    func receiptFixedProvider() {
        let providers = T.esploraProviders
        let picks = Set((UInt64(0)..<64).map { UTXOReader.fixedProvider(T.abandonReceive0, salt: $0, providers: providers) })
        #expect(picks.count == providers.count)
        for salt in UInt64(0)..<64 {
            let fixed = UTXOReader.fixedProvider(T.abandonReceive0, salt: salt, providers: providers)
            #expect(UTXOReader.fixedProvider(T.abandonReceive0, salt: salt, providers: providers) == fixed)
            #expect(UTXOReader.witnessProvider(T.abandonReceive0, salt: salt, providers: providers).operatorName != fixed.operatorName)
        }
    }

    @Test("O que nao confere e descartado, com o motivo")
    func coinsRejected() async throws {
        let address = try T.derived(publicKeyHex: T.fundedPublicKey)
        let hex = try T.text("esplora-tx-hex.txt")

        func reason(utxo: Data? = nil, hex: String? = nil, address: UTXODerivedAddress = address, dropHex: Bool = false) async throws -> UTXORejectedCoin.Reason? {
            let transport = try Self.coinTransport(utxo: utxo, hex: hex)
            if dropHex { transport.on("esplora-a.test/api/tx/\(T.fundedTxid)/hex", status: 404) }
            let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: [T.esploraProviders[0]])
            let reading = try await reader.coins(for: [address])
            #expect(reading.coins.isEmpty)
            return reading.rejected.first?.reason
        }

        // Valor adulterado dentro da transacao: o txid deixa de bater.
        let tampered = hex.replacingOccurrences(of: "297f010000000000", with: "297f010000000001")
        #expect(tampered != hex)
        #expect(try await reason(hex: tampered) == .previousTransactionMismatch)
        #expect(try await reason(hex: String(hex.dropLast(10))) == .previousTransactionMalformed)
        #expect(try await reason(dropHex: true) == .previousTransactionUnavailable)
        // O provedor anuncia um valor que nao e o da saida.
        #expect(try await reason(utxo: try T.fixture("esplora-utxo.json", replacing: [("\"value\":98089", "\"value\":98090")])) == .claimedValueMismatch)
        #expect(try await reason(utxo: try T.fixture("esplora-utxo.json", replacing: [("\"vout\":1", "\"vout\":9")])) == .outputIndexOutOfRange)
        // Saida paga outro script: a chave derivada nao e a desse endereco.
        let other = try T.abandonAccount().address(change: false, index: 0)
        let impostor = UTXODerivedAddress(
            address: T.fundedAddress, path: other.path, publicKey: other.publicKey,
            scriptPubKey: other.scriptPubKey, isChange: false, index: 0
        )
        #expect(try await reason(address: impostor) == .notOurScript)
    }

    @Test("Resposta sem campo obrigatorio e recusada inteira")
    func strictUTXO() async throws {
        let address = try T.derived(publicKeyHex: T.fundedPublicKey)
        let broken = try T.fixture("esplora-utxo.json", replacing: [("\"value\":98089", "\"valor\":98089")])
        let reader = try UTXOReader(chain: .bitcoin, transport: try Self.coinTransport(utxo: broken), providers: [T.esploraProviders[0]])
        await #expect(throws: ChainReaderError.malformedResponse(field: "0.value")) { try await reader.coins(for: [address]) }

        let unconfirmedWithoutHeight = try T.fixture("esplora-utxo.json", replacing: [("\"block_height\":968627,", "")])
        let second = try UTXOReader(chain: .bitcoin, transport: try Self.coinTransport(utxo: unconfirmedWithoutHeight), providers: [T.esploraProviders[0]])
        await #expect(throws: ChainReaderError.self) { try await second.coins(for: [address]) }
    }

    // MARK: Taxa

    static func feeTransport() throws -> ReaderBFakeTransport {
        let transport = ReaderBFakeTransport()
        transport.on("esplora-a.test/api/v1/fees/precise", data: try T.fixture("esplora-fees-precise.json"))
        transport.on("esplora-b.test/api/fee-estimates", data: try T.fixture("esplora-fee-estimates.json"))
        return transport
    }

    @Test("Bitcoin: com duas fontes, o menor de cada nivel, com o piso de 1 sat/vB")
    func feesBitcoin() async throws {
        let reader = try UTXOReader(chain: .bitcoin, transport: try Self.feeTransport(), providers: T.esploraProviders)
        let fees = try await reader.feeLevels()
        // mempool: 1 / 0,619 / 0,341; blockstream (1, 3, 6 blocos): 3,303 / 2,112 / 2,003.
        // O menor de cada nivel, com o piso: 1 / 1 / 1. Antes era a media das duas, e uma
        // fonte que inflasse levava metade do exagero para a taxa.
        #expect(fees.sources == ["mempool", "blockstream"])
        #expect(fees.estimates == [UTXOFeeRate(satPerKvB: 1_000), UTXOFeeRate(satPerKvB: 3_303)])
        #expect(fees.slow == UTXOFeeRate(satPerKvB: 1_000))
        #expect(fees.normal == UTXOFeeRate(satPerKvB: 1_000))
        #expect(fees.fast == UTXOFeeRate(satPerKvB: 1_000))
    }

    @Test("Regressao M2: tres fontes dao a mediana; uma fonte mais de 3x acima das outras e recusa")
    func feesConsensus() throws {
        let rules = UTXORules.for(.bitcoin)
        func quote(_ fast: UInt64, _ normal: UInt64, _ slow: UInt64) -> UTXOFeeQuote {
            UTXOFeeQuote(source: "x", fastest: UTXOFeeRate(satPerVByte: fast),
                         levels: (UTXOFeeRate(satPerVByte: slow), UTXOFeeRate(satPerVByte: normal), UTXOFeeRate(satPerVByte: fast)))
        }
        let three = try UTXOReader.combine([quote(20, 12, 6), quote(24, 14, 8), quote(30, 20, 10)], rules: rules)
        #expect(three.fast == UTXOFeeRate(satPerVByte: 24) && three.normal == UTXOFeeRate(satPerVByte: 14) && three.slow == UTXOFeeRate(satPerVByte: 8))
        #expect(throws: ChainReaderError.providersDisagree) { try UTXOReader.combine([quote(20, 12, 6), quote(80, 60, 40)], rules: rules) }
        #expect(throws: ChainReaderError.providersDisagree) {
            try UTXOReader.combine([quote(20, 12, 6), quote(22, 14, 8), quote(200, 150, 100)], rules: rules)
        }
    }

    @Test("Uma fonte so nao basta: o teto do planejamento pede duas")
    func feesNeedTwo() async throws {
        let transport = ReaderBFakeTransport()
        transport.on("esplora-a.test/api/v1/fees/recommended", data: try T.fixture("esplora-fees-precise.json"))
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: T.esploraProviders)
        await #expect(throws: ChainReaderError.notEnoughSources(needed: 2, got: 1)) { try await reader.feeLevels() }
    }

    @Test("Litecoin: litecoinspace e Blockcypher; Dogecoin: Blockcypher e Blockchair")
    func feesLitecoinDogecoin() async throws {
        let ltc = ReaderBFakeTransport()
        ltc.on("ltc-a.test/api/v1/fees/precise", data: try T.fixture("litecoinspace-fees-precise.json"))
        ltc.on("ltc-b.test/v1/ltc/main", data: try T.fixture("blockcypher-ltc-chain.json"))
        let ltcReader = try UTXOReader(chain: .litecoin, transport: ltc, providers: [
            T.provider("litecoinspace", "https://ltc-a.test/api"), T.provider("blockcypher", "https://ltc-b.test/v1/ltc/main"),
            T.provider("blockchair", "https://ltc-c.test/litecoin"),
        ])
        let ltcFees = try await ltcReader.feeLevels()
        // A Blockcypher cota 8x o litecoinspace; perto do piso a comparacao parte de 5x o
        // piso (5 lit/vB), e 12 fica dentro de 3x disso. Vale o menor de cada nivel
        // (litecoinspace: 1 / 1,25 / 1,5).
        #expect(ltcFees.estimates == [UTXOFeeRate(satPerKvB: 1_500), UTXOFeeRate(satPerKvB: 12_095)])
        #expect(ltcFees.slow == UTXOFeeRate(satPerKvB: 1_000))
        #expect(ltcFees.normal == UTXOFeeRate(satPerKvB: 1_250))
        #expect(ltcFees.fast == UTXOFeeRate(satPerKvB: 1_500))

        let doge = ReaderBFakeTransport()
        doge.on("doge-a.test/v1/doge/main", data: try T.fixture("blockcypher-doge-chain.json"))
        doge.on("doge-b.test/dogecoin/stats", data: try T.fixture("blockchair-doge-stats.json"))
        let dogeReader = try UTXOReader(chain: .dogecoin, transport: doge, providers: [
            T.provider("blockcypher", "https://doge-a.test/v1/doge/main"), T.provider("blockchair", "https://doge-b.test/dogecoin"),
        ])
        let dogeFees = try await dogeReader.feeLevels()
        // Blockchair so da um numero (500.000 koinu/byte), que vale para os tres niveis; o
        // menor de cada nivel e o da Blockcypher.
        #expect(dogeFees.estimates == [UTXOFeeRate(satPerKvB: 198_329_878), UTXOFeeRate(satPerKvB: 500_000_000)])
        #expect(dogeFees.slow == UTXOFeeRate(satPerKvB: 13_854_085))
        #expect(dogeFees.normal == UTXOFeeRate(satPerKvB: 60_447_023))
        #expect(dogeFees.fast == UTXOFeeRate(satPerKvB: 198_329_878))
        // As duas gravacoes sao de momentos diferentes: 215 blocos de distancia e demais.
        await #expect(throws: ChainReaderError.providersDisagree) { try await dogeReader.tipHeight() }
        doge.on("doge-b.test/dogecoin/stats", data: try T.fixture("blockchair-doge-stats.json", replacing: [("\"best_block_height\": 6389965", "\"best_block_height\": 6389752")]))
        #expect(try await dogeReader.tipHeight() == 6_389_750)
    }

    @Test("Altura: dois provedores longe demais um do outro e recusa; perto, vale a menor")
    func tipHeight() async throws {
        let transport = ReaderBFakeTransport()
        transport.on("esplora-a.test/api/blocks/tip/height", text: "968650")
        transport.on("esplora-b.test/api/blocks/tip/height", text: "968649\n")
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: T.esploraProviders)
        #expect(try await reader.tipHeight() == 968_649)
        transport.on("esplora-c.test/api/blocks/tip/height", text: "969650")
        await #expect(throws: ChainReaderError.providersDisagree) { try await reader.tipHeight() }
        transport.on("esplora-c.test/api/blocks/tip/height", text: "96865O")
        #expect(try await reader.tipHeight() == 968_649)
    }

    // MARK: Do estado ao plano

    @Test("Estado gravado ate o SigningPlan: moeda conferida, taxas de duas fontes, altura")
    func planFromRecordedState() async throws {
        let address = try T.derived(publicKeyHex: T.fundedPublicKey)
        let transport = try Self.coinTransport()
        for (key, name) in [("esplora-a.test/api/v1/fees/precise", "esplora-fees-precise.json"), ("esplora-b.test/api/fee-estimates", "esplora-fee-estimates.json")] {
            transport.on(key, data: try T.fixture(name))
        }
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: T.esploraProviders)
        let reading = try await reader.coins(for: [address])
        let fees = try await reader.feeLevels()
        let state = UTXONetworkState(coins: reading.coins, feeEstimates: fees.estimates, tipHeight: reading.tipHeight)

        let destination = try Address.validate(T.abandonReceive0, for: .bitcoin).get()
        let plan = try UTXOPlanner.planSend(
            walletID: UUID(), chain: .bitcoin,
            intent: UTXOSendIntent(destination: destination, amount: .all, feeRate: fees.normal, change: nil),
            network: state
        )
        #expect(plan.transactions.count == 1)
        let request = try #require(plan.transactions.first?.signingRequests.first)
        #expect(request.expectedPublicKey == address.publicKey)
        #expect(request.path == address.path)
        #expect(plan.review.lines.contains { $0.value == T.abandonReceive0 })
    }

    // MARK: Transmissao e acompanhamento

    static func signed(chain: Chain = .bitcoin) throws -> SignedTransaction {
        let hex = try T.text("esplora-tx-hex.txt")
        return SignedTransaction(chainID: chain.id, raw: try #require(Hex.decode(hex)), encoded: hex, id: T.fundedTxid)
    }

    @Test("Os mesmos bytes em todos os provedores; txid devolvido tem de ser o local")
    func broadcast() async throws {
        let signed = try Self.signed()
        let transport = ReaderBFakeTransport()
        transport.on("esplora-a.test/api/tx", text: T.fundedTxid)
        transport.on("esplora-b.test/api/tx", text: T.fundedTxid.uppercased() + "\n")
        transport.on("esplora-c.test/api/tx", text: String(repeating: "ab", count: 32))
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: T.esploraProviders)
        let receipt = try await reader.broadcast(signed)
        #expect(receipt.txid == T.fundedTxid)
        #expect(Set(receipt.acceptedBy) == ["mempool", "blockstream"])
        #expect(receipt.rejectedBy == ["emzy"])
        #expect(transport.requests.count == 3)
        for request in transport.requests {
            #expect(request.body == Data(signed.encoded.utf8))
            #expect(request.contentType == "text/plain")
        }
    }

    @Test("Transacao que nao fecha consigo mesma nao sai do aparelho")
    func broadcastRefusesInconsistent() async throws {
        let good = try Self.signed()
        let transport = ReaderBFakeTransport()
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: T.esploraProviders)
        let wrongID = SignedTransaction(chainID: "bitcoin", raw: good.raw, encoded: good.encoded, id: String(repeating: "0", count: 64))
        let wrongChain = SignedTransaction(chainID: "litecoin", raw: good.raw, encoded: good.encoded, id: good.id)
        let wrongHex = SignedTransaction(chainID: "bitcoin", raw: good.raw, encoded: String(good.encoded.dropLast(2)) + "01", id: good.id)
        for signed in [wrongID, wrongChain, wrongHex] {
            await #expect(throws: ChainReaderError.signedTransactionInconsistent) { try await reader.broadcast(signed) }
        }
        #expect(transport.requests.isEmpty)
        // Nenhum provedor aceitou.
        await #expect(throws: ChainReaderError.broadcastRejected) { try await reader.broadcast(good) }
    }

    @Test("Nenhum aceite: a transacao que um provedor ja conhece sai como aceita; sem quem conheca, recusada como antes")
    func broadcastAlreadyKnown() async throws {
        let signed = try Self.signed()
        func refusingAll() -> ReaderBFakeTransport {
            let transport = ReaderBFakeTransport()
            // O "Transmitir de novo" de uma que ja saiu: um diz "ja esta na fila", um esgota o tempo, um sem conexao.
            transport.on("esplora-a.test/api/tx", status: 400)
            transport.on("esplora-b.test/api/tx") { _, _ in throw HTTPClient.Failure.timeout }
            transport.on("esplora-c.test/api/tx") { _, _ in throw HTTPClient.Failure.offline }
            return transport
        }

        // (1) Um conhece: recibo aceito por ele, sem erro.
        let known = refusingAll()
        known.on("esplora-a.test/api/tx/\(T.fundedTxid)", status: 404)
        known.on("esplora-b.test/api/tx/\(T.fundedTxid)", text: Self.esploraTransaction(T.fundedTxid))
        let receipt = try await UTXOReader(chain: .bitcoin, transport: known, providers: T.esploraProviders).broadcast(signed)
        #expect(receipt.txid == T.fundedTxid)
        #expect(receipt.acceptedBy == ["blockstream"])
        #expect(Set(receipt.rejectedBy) == ["mempool", "emzy"])

        // (2) Os dois que respondem nao conhecem (um com outro id nao conta): recusada.
        let unknown = refusingAll()
        unknown.on("esplora-a.test/api/tx/\(T.fundedTxid)", status: 404)
        unknown.on("esplora-b.test/api/tx/\(T.fundedTxid)", text: Self.esploraTransaction(String(repeating: "cd", count: 32)))
        unknown.on("esplora-c.test/api/tx/\(T.fundedTxid)", status: 404)
        await #expect(throws: ChainReaderError.broadcastRejected) {
            try await UTXOReader(chain: .bitcoin, transport: unknown, providers: T.esploraProviders).broadcast(signed)
        }

        // (3) A pergunta tambem falha em todos: recusada.
        let silent = refusingAll()
        for host in ["esplora-a.test", "esplora-b.test", "esplora-c.test"] {
            silent.on("\(host)/api/tx/\(T.fundedTxid)") { _, _ in throw HTTPClient.Failure.offline }
        }
        await #expect(throws: ChainReaderError.broadcastRejected) {
            try await UTXOReader(chain: .bitcoin, transport: silent, providers: T.esploraProviders).broadcast(signed)
        }
    }

    @Test("Dogecoin: Blockcypher em JSON, Blockchair em formulario, mesmos bytes")
    func broadcastDogecoinFormats() async throws {
        let signed = try Self.signed(chain: .dogecoin)
        let transport = ReaderBFakeTransport()
        transport.on("doge-a.test/v1/doge/main/txs/push", data: Data("{\"tx\":{\"hash\":\"\(T.fundedTxid)\"}}".utf8))
        transport.on("doge-b.test/dogecoin/push/transaction", data: Data("{\"data\":{\"transaction_hash\":\"\(T.fundedTxid)\"}}".utf8))
        let reader = try UTXOReader(chain: .dogecoin, transport: transport, providers: [
            T.provider("blockcypher", "https://doge-a.test/v1/doge/main"), T.provider("blockchair", "https://doge-b.test/dogecoin"),
        ])
        let receipt = try await reader.broadcast(signed)
        #expect(Set(receipt.acceptedBy) == ["blockcypher", "blockchair"])
        let bodies = Dictionary(uniqueKeysWithValues: transport.requests.map { ($0.url.host ?? "", $0) })
        let json = try JSONDecoder().decode([String: String].self, from: try #require(bodies["doge-a.test"]?.body))
        #expect(json == ["tx": signed.encoded])
        #expect(bodies["doge-b.test"]?.body == Data("data=\(signed.encoded)".utf8))
        #expect(bodies["doge-b.test"]?.contentType == "application/x-www-form-urlencoded")
    }

    @Test("Status: confirmada so quando dois provedores confirmam")
    func status() async throws {
        let transport = ReaderBFakeTransport()
        for host in ["esplora-a.test", "esplora-b.test"] {
            transport.on("\(host)/api/blocks/tip/height", text: try T.text("esplora-tip-height.txt"))
            transport.on("\(host)/api/tx/\(T.fundedTxid)/status", data: try T.fixture("esplora-tx-status.json"))
        }
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: Array(T.esploraProviders.prefix(2)))
        #expect(try await reader.status(txid: T.fundedTxid) == .confirmed(height: 956_025, confirmations: 12_626))
        transport.on("esplora-b.test/api/tx/\(T.fundedTxid)/status", status: 404)
        #expect(try await reader.status(txid: T.fundedTxid) == .pending)
        transport.on("esplora-a.test/api/tx/\(T.fundedTxid)/status", status: 404)
        #expect(try await reader.status(txid: T.fundedTxid) == .notFound)
        transport.on("esplora-a.test/api/tx/\(T.fundedTxid)/status", data: try T.fixture("esplora-tx-status.json", replacing: [("956025", "956026")]))
        transport.on("esplora-b.test/api/tx/\(T.fundedTxid)/status", data: try T.fixture("esplora-tx-status.json"))
        await #expect(throws: ChainReaderError.providersDisagree) { try await reader.status(txid: T.fundedTxid) }
    }

    // MARK: Historico

    static func abandonDiscovery() throws -> UTXODiscovery {
        let account = try T.abandonAccount()
        let receive = try (0..<3).map { try account.address(change: false, index: $0) }
        let change = try account.address(change: true, index: 0)
        return UTXODiscovery(account: account, gapLimit: 20, used: [receive[0]], scanned: receive + [change], nextReceive: receive[1], nextChange: change)
    }

    @Test("Esplora: efeito liquido na carteira, taxa so quando a carteira pagou, poeira marcada")
    func historyEsplora() async throws {
        let transport = ReaderBFakeTransport()
        transport.on("esplora-a.test/api/blocks/tip/height", text: try T.text("esplora-tip-height.txt"))
        transport.on("esplora-a.test/api/address/\(T.abandonReceive0)/txs", data: try T.fixture("esplora-txs.json"))
        let reader = try UTXOReader(chain: .bitcoin, transport: transport, providers: [T.esploraProviders[0]])
        let items = try await reader.history(try Self.abandonDiscovery(), knownCounterparties: ["bc1q923wsupdm5xm0ctaahcc7ljfuf2v4ashu8nsem"])
        #expect(items.count == 6)
        let byID = Dictionary(uniqueKeysWithValues: items.map { (String($0.id.prefix(8)), $0) })

        // So OP_RETURN de valor zero: nada saiu alem da taxa.
        let burn = try #require(byID["fd4b2c20"])
        #expect(burn.kind == .selfTransfer && burn.movements.isEmpty && burn.fee == 1_000)
        // 1.000 sat de desconhecido: poeira.
        let dust = try #require(byID["f5a6d77a"])
        #expect(dust.kind == .receive && dust.movements == [.init(asset: .native, amount: 1_000, incoming: true)])
        #expect(dust.suspicion == .dust && dust.counterparty == "bc1q4hl33ar4c7lpry6ynu8a7v8duu0rz6wumwny3m")
        // Mesmo valor pequeno, de quem o dono conhece: nao e suspeito.
        #expect(byID["db40e263"]?.suspicion == nil)
        // Entrada de terceiro junto com a nossa: sem taxa atribuida, vale a perda liquida.
        let mixed = try #require(byID["e98b09d8"])
        #expect(mixed.kind == .send && mixed.fee == nil && mixed.movements.first?.amount == 670)
        let received = try #require(byID["bbdb8f9d"])
        #expect(received.kind == .receive && received.suspicion == nil && received.movements.first?.amount == 14_584)
        // Mais novo primeiro, com confirmacoes contadas do topo.
        let confirmations = items.map { item -> UInt32 in
            if case .confirmed(let count?) = item.status { return count }
            return 0
        }
        #expect(confirmations == confirmations.sorted())
        #expect(burn.status == .confirmed(confirmations: 968_650 - 956_025 + 1))
        #expect(try await reader.history(try Self.abandonDiscovery(), limit: 2).count == 2)
    }

    @Test("Blockcypher: efeito por endereco somado por transacao")
    func historyBlockcypher() async throws {
        let account = try T.abandonAccount(chain: .dogecoin, kind: .p2pkh)
        let first = try account.address(change: false, index: 0)
        // O endereco da fixture no lugar do derivado: o historico por delta so usa o texto.
        let recorded = UTXODerivedAddress(
            address: "DBus3bamQjgJULBJtYXpEzDWQRwF5iwxgC", path: first.path, publicKey: first.publicKey,
            scriptPubKey: first.scriptPubKey, isChange: false, index: 0
        )
        let discovery = UTXODiscovery(account: account, gapLimit: 20, used: [recorded], scanned: [recorded], nextReceive: first, nextChange: first)
        let transport = ReaderBFakeTransport()
        transport.on("doge-a.test/v1/doge/main", data: try T.fixture("blockcypher-doge-chain.json"))
        transport.on("doge-a.test/v1/doge/main/addrs/DBus3bamQjgJULBJtYXpEzDWQRwF5iwxgC", data: try T.fixture("blockcypher-doge-address.json"))
        let reader = try UTXOReader(chain: .dogecoin, transport: transport, providers: [T.provider("blockcypher", "https://doge-a.test/v1/doge/main")])
        let items = try await reader.history(discovery)
        let byID = Dictionary(uniqueKeysWithValues: items.map { (String($0.id.prefix(8)), $0) })
        #expect(byID["8a9fad93"]?.kind == .send)
        #expect(byID["8a9fad93"]?.movements.first?.amount == 214_674_000_000)
        #expect(byID["d1e3b968"]?.kind == .receive)
        #expect(byID["d1e3b968"]?.suspicion == nil)
        #expect(items.allSatisfy { if case .confirmed = $0.status { return true } else { return false } })
    }

    // MARK: Pecas

    @Test("Valores decimais sem ponto flutuante, e formulario com base64 codificado")
    func units() throws {
        #expect(try DecimalUnits.parse("154.0697710", decimals: 7, field: "") == 1_540_697_710)
        #expect(try DecimalUnits.parse("7", decimals: 7, field: "") == 70_000_000)
        #expect(throws: ChainReaderError.self) { try DecimalUnits.parse("1.23456789", decimals: 7, field: "") }
        #expect(throws: ChainReaderError.self) { try DecimalUnits.parse("-1.0", decimals: 7, field: "") }
        #expect(throws: ChainReaderError.self) { try DecimalUnits.parse("1e5", decimals: 7, field: "") }
        #expect(throws: ChainReaderError.self) { try DecimalUnits.parse("1.", decimals: 7, field: "") }
        #expect(DecimalUnits.format(1_000_000_000, decimals: 7) == "100.0000000")
        #expect(DecimalUnits.format(1, decimals: 7) == "0.0000001")
        #expect(ReaderURL.formBody([("tx", "AA+/b=")]) == Data("tx=AA%2B%2Fb%3D".utf8))
        // sat/vB do JSON para sat/kvB: para cima, sem o ruido do ponto flutuante.
        #expect(try UTXOProviderClient.rate(satPerVByte: 3.303) == UTXOFeeRate(satPerKvB: 3_303))
        #expect(try UTXOProviderClient.rate(satPerVByte: 0.619) == UTXOFeeRate(satPerKvB: 619))
        #expect(try UTXOProviderClient.rate(satPerVByte: 2.1109999999999998) == UTXOFeeRate(satPerKvB: 2_111))
        #expect(try UTXOProviderClient.rate(satPerVByte: 0.3411) == UTXOFeeRate(satPerKvB: 342))
        #expect(try UTXOProviderClient.rate(satPerVByte: 0.0001) == UTXOFeeRate(satPerKvB: 1))
        #expect(throws: ChainReaderError.self) { try UTXOProviderClient.rate(satPerVByte: -1) }
        #expect(throws: ChainReaderError.self) { try UTXOProviderClient.rate(satPerVByte: .nan) }
    }

    @Test("Numero no maximo vindo do provedor: resposta malformada, nunca o app derrubado (auditoria de 31/10/2026)")
    func overflowingCounts() throws {
        #expect(try UTXOProviderClient.sum(UInt64(2), 3, field: "tx_count") == 5)
        #expect(throws: ChainReaderError.self) { try UTXOProviderClient.sum(UInt64.max, 1, field: "tx_count") }
        #expect(throws: ChainReaderError.self) { try UTXOProviderClient.sum(Int64.max, 1, field: "balance") }
    }
}
