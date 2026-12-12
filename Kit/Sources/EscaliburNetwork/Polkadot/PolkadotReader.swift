import EscaliburChains
import EscaliburCore
import Foundation

/// Leitura de estado, taxa, transmissao, acompanhamento e historico da Polkadot Asset
/// Hub, pelo JSON-RPC de quatro operadores sem chave (`Endpoints.polkadot`).
///
/// O que decide o dinheiro vem de dois provedores concordando, no mesmo bloco
/// (docs/seguranca.md §5.5):
/// - o bloco de referencia: o finalizado mais baixo de dois provedores, com o hash igual
///   em dois. A era da transacao nasce nele, e todo o resto e lido nele;
/// - o runtime desse bloco (nome, `spec_version`, `transaction_version`) e as contas do
///   dono e do destino (`System.Account`: nonce, livre, reservado, congelado), iguais;
/// - a taxa da transacao exata (`TransactionPaymentApi_query_info`), igual. A avaliacao
///   tambem prova que o no decodifica a transacao que a carteira monta: uma extensao nova
///   no runtime faz os dois recusarem, e o plano para;
/// - a genese, conferida uma vez por provedor contra a compilada.
///
/// Uma fonte so, com o motivo: o saldo da tela (exibicao; o plano rele nos dois), o
/// sucesso da transacao no acompanhamento (o sidecar da Parity, depois de dois RPCs acharem a
/// transacao no mesmo bloco finalizado; a falha de fonte unica nunca vira "falhou") e o
/// historico (informativo, do indexador da Nova). "Venceu" so com o numero da conta parado
/// segundo todos os operadores que respondem, e pelo menos tres.
public actor PolkadotReader {
    public static let shared = PolkadotReader()

    /// `twox128("System") ++ twox128("Account")`, o prefixo do mapa `System.Account`.
    /// Constante do Substrate (docs.substrate.io, "Storage keys"; o mesmo prefixo que o
    /// polkadot-js monta para `api.query.system.account`). A chave de cada conta e este
    /// prefixo, o BLAKE2b-128 da conta e a conta (`Blake2_128Concat`).
    static let systemAccountPrefix: [UInt8] = [UInt8](hex: "26aa394eea5630e07c48ae0c9558cef7b99d880ec681799c0cf30e8886371da9")!
    /// Quantos blocos o acompanhamento percorre por consulta, no maximo.
    static let scanBatch: UInt64 = 40

    let transport: ReaderTransport
    let providers: [ProviderPool.Provider]
    let pool: ProviderPool
    let sidecar: URL
    let historyURL: URL
    private var verifiedGenesis: Set<String> = []
    private var historyVerified = false
    private var scans: [String: Scan] = [:]

    /// Uma transacao transmitida por este aparelho, e ate onde o acompanhamento ja olhou.
    struct Scan: Sendable {
        let birth: UInt64
        let death: UInt64
        var next: UInt64
        var found: (block: UInt64, index: Int)?
        /// Quem assinou e o nonce da transacao: antes de dizer "venceu", o nonce da conta num
        /// bloco finalizado, igual em dois provedores, tem de continuar no dela.
        var sender: PolkadotAddress? = nil
        var nonce: UInt32? = nil
        /// O sidecar disse, na ultima leitura, que a transacao entrou num bloco final e a transferencia nao saiu. E uma fonte
        /// so: o `status` fica pendente, e o motor fecha o envio sem resposta com a nota que manda conferir.
        var unproven = false
    }

    public init(
        transport: ReaderTransport = HTTPClient.shared, providers: [ProviderPool.Provider] = Endpoints.polkadot,
        sidecar: URL = Endpoints.polkadotSidecar, history: URL = Endpoints.polkadotHistory, pacing: TimeInterval = 0.1
    ) {
        // Os nos publicos limitam por IP. Um decimo de segundo entre chamadas ao mesmo host,
        // e o 429 repete uma vez.
        let hosts = (providers.map(\.baseURL) + [sidecar, history]).compactMap(\.host)
        self.transport = PacedTransport(base: transport, intervals: Dictionary(hosts.map { ($0, pacing) }, uniquingKeysWith: { a, _ in a }))
        self.providers = providers
        self.pool = ProviderPool(providers, draws: transport.drawsProviders)
        self.sidecar = sidecar
        self.historyURL = history
    }

    // MARK: Estado para o plano

    /// O que o plano precisa antes da taxa: bloco de referencia, runtime e as duas contas,
    /// em dois provedores concordando.
    public struct AccountReading: Equatable, Sendable {
        public let checkpoint: PolkadotCheckpoint
        public let runtime: PolkadotRuntimeState
        public let sender: PolkadotAccountInfo
        public let destination: PolkadotAccountInfo
    }

    struct StateAnswer: Equatable, Sendable {
        let runtime: PolkadotRuntimeState
        let sender: [UInt8]?
        let destination: [UInt8]?
    }

    public func accountState(owner: PolkadotAddress, destination: PolkadotAddress) async throws -> AccountReading {
        let checkpoint = try await checkpoint()
        let at = Hex.encode(checkpoint.hash, prefix: true)
        let senderKey = Self.accountKey(owner)
        let destinationKey = Self.accountKey(destination)
        let answer = try await Quorum.agree(await live(), pool: pool, field: "state") { provider in
            try await self.ensureGenesis(provider)
            async let version = self.call(provider, "state_getRuntimeVersion", [.string(at)])
            async let sender = self.call(provider, "state_getStorage", [.string(senderKey), .string(at)])
            async let target = self.call(provider, "state_getStorage", [.string(destinationKey), .string(at)])
            return StateAnswer(
                runtime: try Self.parseRuntime(try await version),
                sender: try Self.optionalHex(try await sender, "storage"),
                destination: try Self.optionalHex(try await target, "storage")
            )
        }
        return AccountReading(
            checkpoint: checkpoint, runtime: answer.runtime,
            sender: try Self.accountInfo(answer.sender), destination: try Self.accountInfo(answer.destination)
        )
    }

    /// `twox128("Proxy") ++ twox128("Proxies")`, o prefixo do mapa `Proxy.Proxies` (`Twox64Concat`): a chave de cada
    /// conta e este prefixo, o xxHash64 da conta e a conta. Conferido com o mesmo xxHash que da o `System.Account` acima.
    static let proxiesPrefix: [UInt8] = [UInt8](hex: "1809d78346727a0ef58c0fa03bafa3231d885dcfb277f185f2d8e62a5f290c85")!

    /// Outra conta registrada como procuradora da do dono (`Proxy.Proxies`): ela assina no lugar dele, e no tipo `Any`
    /// move o saldo. Dois provedores no bloco de referencia; sem registro, nao ha (auditoria 8, 14/11/2026).
    /// Por `Quorum.firm`; com `everyone` (para tirar a marca), todos os provedores iguais. Nil quando nada decide.
    public func proxies(owner: PolkadotAddress, everyone: Bool = false) async throws -> Bool? {
        // Para tirar a marca (`everyone`), cada dono no bloco mais novo dele, e nao no fixado por dois (rodada 2 da auditoria 8).
        let at: String? = everyone ? nil : Hex.encode(try await checkpoint().hash, prefix: true)
        let key = Self.proxiesKey(owner)
        return try await Quorum.firm(await live(), pool: pool, everyone: everyone) { provider in
            try await self.ensureGenesis(provider)
            let params: [StrictJSON] = [.string(key)] + (at.map { [.string($0)] } ?? [])
            return Self.hasProxies(try Self.optionalHex(try await self.call(provider, "state_getStorage", params), "storage"))
        }
    }

    static func proxiesKey(_ address: PolkadotAddress) -> String {
        Hex.encode(proxiesPrefix + XXHash64.twox64(address.accountID) + address.accountID, prefix: true)
    }

    /// O valor e `(Vec<ProxyDefinition>, Balance)`: o comprimento compacto da lista na frente. Zero (o byte `0x00`), ou
    /// nada guardado, e lista vazia.
    static func hasProxies(_ raw: [UInt8]?) -> Bool {
        guard let first = raw?.first else { return false }
        return first != 0
    }

    /// A taxa da transacao exata no bloco de referencia, igual em dois provedores. Um no
    /// que nao decodifica a transacao responde com erro, e nao ha taxa.
    public func fee(for extrinsic: [UInt8], at checkpoint: PolkadotCheckpoint) async throws -> BigUInt {
        let argument = Hex.encode(extrinsic + UInt32(extrinsic.count).littleEndianByteArray, prefix: true)
        let at = Hex.encode(checkpoint.hash, prefix: true)
        return try await Quorum.agree(await live(), pool: pool, field: "fee") { provider in
            let result = try await self.call(provider, "state_call", [.string("TransactionPaymentApi_query_info"), .string(argument), .string(at)])
            return try Self.parsePartialFee(try result.hexData("query_info"))
        }
    }

    /// O nonce da conta no bloco `point`, igual em dois provedores. Nil: a conta nao existe nele.
    func accountNonce(_ owner: PolkadotAddress, at point: PolkadotCheckpoint) async throws -> UInt32? {
        let at = Hex.encode(point.hash, prefix: true)
        return try await Quorum.agree(await live(), pool: pool, field: "nonce") { provider in
            let raw = try Self.optionalHex(try await self.call(provider, "state_getStorage", [.string(Self.accountKey(owner)), .string(at)]), "storage")
            return raw == nil ? nil : try Self.accountInfo(raw).nonce
        }
    }

    /// "Venceu" so com todos (pentest final, A4): o nonce da conta no bloco `point` ainda nao passou do da transacao segundo
    /// todos os donos que respondem, e pelo menos tres (`Quorum.everyoneSays`). Com dois de quatro (`accountNonce`), o par
    /// sorteado a cada consulta acabava sendo o combinado. Cada dono confere tambem que o hash de `point` e o do numero
    /// dele na cadeia que ele ve: sem isso, dois combinados davam o hash de um bloco antigo (de antes de a transacao entrar)
    /// com um numero alem da era, e os honestos respondiam "parado" pelo estado desse bloco antigo. A conta que nem existe
    /// mais no bloco nao esta parada: algo saiu.
    func everyoneSeesNonceUnused(_ owner: PolkadotAddress, nonce: UInt32, at point: PolkadotCheckpoint) async -> Bool {
        let at = Hex.encode(point.hash, prefix: true)
        // Tambem quem esta no banco do disjuntor (`ProviderPool.everyone`, como na XRPL, na Tron e na Sui, revisao de
        // 08/12/2026): so com os disponiveis, um dono no banco ficava de fora e "venceu" nunca fechava.
        return await Quorum.everyoneSays(true, await pool.everyone(), pool: pool) { provider in
            guard try await self.blockHash(provider, point.number) == point.hash else { return false }
            let raw = try Self.optionalHex(try await self.call(provider, "state_getStorage", [.string(Self.accountKey(owner)), .string(at)]), "storage")
            guard raw != nil else { return false }
            return try Self.accountInfo(raw).nonce <= nonce
        }
    }

    /// Quantos blocos finalizados as duas pontas podem diferir.
    static let maxHeadGap: UInt64 = 10

    /// O bloco finalizado, o menor de dois provedores (a conferencia de prazo antes de transmitir o que a Escalibur Cold
    /// assinou: "venceu" so quando os dois ja passaram do ultimo bloco da era).
    public func finalizedHeight() async throws -> UInt64 {
        try await checkpoint().number
    }

    /// O finalizado mais baixo de dois provedores, e o hash dele igual em dois.
    func checkpoint() async throws -> PolkadotCheckpoint {
        let providers = await live()
        let heads = try await Quorum.collect(providers, pool: pool, count: 2) { provider in
            try await self.finalizedNumber(provider)
        }
        guard let number = heads.map(\.value).min(), let high = heads.map(\.value).max() else { throw ReaderError.notEnoughProviders(needed: 2, got: 0) }
        // As duas pontas finalizadas perto uma da outra (uns 60 s): o menor de dois sem limite deixava um no fixar um bloco antigo,
        // de antes do procurador (rodada 1 da auditoria 8).
        guard high - number <= Self.maxHeadGap else { throw ReaderError.providersDisagree(field: "chain_getFinalizedHead") }
        let hash = try await Quorum.agree(providers, pool: pool, field: "checkpoint") { provider in
            try await self.blockHash(provider, number)
        }
        return PolkadotCheckpoint(number: number, hash: hash)
    }

    // MARK: Saldo da tela

    /// DOT livre mais reservado, num provedor (o primeiro que responde). So exibicao: o
    /// plano rele nos dois.
    public func displayBalance(owner text: String) async throws -> ChainBalance {
        guard case .success(let owner) = PolkadotAddress.parse(text) else { throw ReaderError.invalidInput("address") }
        let info = try await Quorum.first(await live(), pool: pool) { provider in
            try await self.ensureGenesis(provider)
            let raw = try Self.optionalHex(try await self.call(provider, "state_getStorage", [.string(Self.accountKey(owner))]), "storage")
            return try Self.accountInfo(raw)
        }
        // Os ativos da Asset Hub (pallet assets) pelo sidecar da Parity: saldo de todos
        // numa chamada, nome, simbolo e casas de cada um com saldo. Sem o sidecar, so o DOT.
        let unlisted = try? await otherAssets(text)
        return ChainBalance(
            chainID: Chain.polkadot.id, holdings: [Holding(asset: .native(.polkadot), amount: info.total)],
            accountExists: !info.total.isZero, unknownTokenCount: 0, fetchedAt: .now, unlisted: unlisted.map(UnlistedHolding.sorted)
        )
    }

    func otherAssets(_ owner: String) async throws -> [UnlistedHolding] {
        let balances = try StrictJSON.parse(try await transport.send(.get(sidecar.adding(path: "accounts/\(owner)/asset-balances"), timeout: 20)))
        var out: [UnlistedHolding] = []
        for (id, amount) in try Self.assetBalances(balances).prefix(20) {
            let info = try? StrictJSON.parse(try await transport.send(.get(sidecar.adding(path: "pallets/assets/\(id)/asset-info"))))
            out.append(Self.assetHolding(id: id, amount: amount, info: info))
        }
        return out
    }

    /// Os ativos com saldo de `/accounts/{a}/asset-balances` (o sidecar lista todos, a
    /// maioria com zero).
    static func assetBalances(_ json: StrictJSON) throws -> [(id: String, amount: BigUInt)] {
        try json.field("assets", "asset-balances").array("assets").compactMap { asset in
            guard let id = try? asset.field("assetId", "asset").integer("assetId"),
                  let amount = try? asset.field("balance", "asset").integer("balance"), !amount.isZero
            else { return nil }
            return (id.decimalString, amount)
        }
    }

    /// Nome e simbolo vem em hex (bytes do pallet); casas em texto. Sem metadados, o
    /// numero do ativo.
    static func assetHolding(id: String, amount: BigUInt, info: StrictJSON?) -> UnlistedHolding {
        let metadata = info?.optionalField("assetMetaData")
        func text(_ key: String) -> String {
            guard let hex = (metadata?.optionalField(key)).flatMap({ try? $0.string(key) }), let bytes = Hex.decode(hex) else { return "" }
            return String(bytes: bytes, encoding: .utf8) ?? ""
        }
        let decimals = (metadata?.optionalField("decimals")).flatMap { try? $0.integer("decimals") }.flatMap(\.uint64).map { $0 <= 36 ? Int($0) : 0 } ?? 0
        let symbol = text("symbol")
        return UnlistedHolding.make(
            chain: .polkadot, kind: .token(contract: id), symbol: symbol.isEmpty ? "#\(id)" : symbol, name: text("name"),
            decimals: decimals, amount: amount
        )
    }

    // MARK: Transmissao e acompanhamento

    /// Os mesmos bytes para dois provedores. Aceita se um aceitou; o hash que o no devolve
    /// tem de ser o calculado aqui. Depois, anota de onde o acompanhamento comeca a
    /// procurar: o bloco de nascimento da era, que e o finalizado de agora recuado ate a
    /// fase dela.
    public func broadcast(_ signed: SignedTransaction) async throws -> BroadcastReceipt {
        guard let parsed = try? PolkadotSignedExtrinsic.parse(signed) else { throw ReaderError.broadcastMismatch }
        let id = signed.id.lowercased()
        let targets = Array(await live().prefix(2))
        guard !targets.isEmpty else { throw ReaderError.notEnoughProviders(needed: 1, got: 0) }
        let results = await withTaskGroup(of: (Int, Result<String, Error>).self) { group in
            for (index, provider) in targets.enumerated() {
                group.addTask { (index, await self.submit(provider, signed.encoded, id: id)) }
            }
            var collected: [(Int, Result<String, Error>)] = []
            for await result in group { collected.append(result) }
            return collected.sorted { $0.0 < $1.0 }
        }
        var tally = BroadcastTally()
        for (index, result) in results { tally.add(result, provider: targets[index]) }
        let receipt = try tally.receipt(chainID: Chain.polkadot.id, id: id, refusalNeedsEveryAnswer: true)
        // O finalizado de dois provedores (`checkpoint`), e nao de um so (pentest final, A6).
        if let finalized = try? await checkpoint().number {
            // Centrado no finalizado de agora: um provedor ate meio periodo atrasado (ou
            // adiantado) ainda acha o nascimento certo. Antes, um bloco de atraso jogava a busca
            // na era anterior, e a tela dizia "venceu, nada saiu" de um envio que entrou
            // (auditoria de 31/10/2026).
            let birth = Self.birth(era: parsed.era, finalized: finalized + parsed.era.period / 2)
            track(id, birth: birth, death: birth + parsed.era.period - 1, sender: parsed.sender, nonce: parsed.nonce)
        }
        return receipt
    }

    /// Anota de onde o acompanhamento procura uma transacao: do nascimento ao ultimo
    /// bloco da era. So na memoria.
    /// Este processo ainda acompanha a transacao (a varredura dos blocos da era dela esta na memoria).
    public func tracks(_ id: String) -> Bool { scans[id.lowercased()] != nil }

    /// O que da para dizer de uma transacao sem a varredura (a transmissao ficou sem resposta, ou o app reabriu): pelo numero
    /// da conta num bloco final igual em dois provedores, a mesma prova que o `status` usa antes de dizer "venceu". Andou
    /// alem do dela, ou a conta nem existe mais: o numero foi usado, e o envio pode ter saido (`nonceUsed`). Parado, com o
    /// bloco final ja depois do ultimo bloco da era: venceu, nada saiu. Senao, pendente.
    public func status(sender: PolkadotAddress, nonce: UInt32, death: UInt64) async throws -> TransactionStatus {
        let point = try await checkpoint()
        guard let current = try await accountNonce(sender, at: point), current <= nonce else { return .failed(reason: "nonceUsed") }
        guard point.number > death else { return .pending }
        // "Venceu" so com todos os donos vendo o numero parado nesse bloco (A4); senao, nada se conclui ainda.
        return await everyoneSeesNonceUnused(sender, nonce: nonce, at: point) ? .failed(reason: "expired") : .pending
    }

    func track(_ id: String, birth: UInt64, death: UInt64, sender: PolkadotAddress? = nil, nonce: UInt32? = nil) {
        scans[id.lowercased()] = Scan(birth: birth, death: death, next: birth, found: nil, sender: sender, nonce: nonce)
    }

    /// O nascimento da era: o maior bloco ate o finalizado com a fase dela. O bloco de
    /// referencia do plano era finalizado quando o plano nasceu, e o plano vive 60 s,
    /// muito menos que o periodo da era.
    static func birth(era: PolkadotEra, finalized: UInt64) -> UInt64 {
        let back = (finalized + era.period - era.phase % era.period) % era.period
        return finalized >= back ? finalized - back : 0
    }

    private func submit(_ provider: ProviderPool.Provider, _ encoded: String, id: String) async -> Result<String, Error> {
        do {
            let result = try await call(provider, "author_submitExtrinsic", [.string(encoded)], timeout: 30)
            guard try result.string("hash").lowercased() == id else { return .failure(ReaderError.broadcastMismatch) }
            return .success(id)
        } catch RPCFailure.error(let code, let text) {
            return .failure(ReaderError.broadcastRejected(Self.rejection(code: code, text: text), code: ReaderError.sanitized(String(code))))
        } catch {
            return .failure(error)
        }
    }

    /// A transacao nos blocos finalizados desde o nascimento da era. O finalizado e o de dois provedores (`checkpoint`,
    /// pentest final, A6), e cada bloco da varredura e lido em dois RPCs que tem de dar a mesma lista de transacoes (A3):
    /// um provedor so nao escolhe ate onde a varredura vai nem diz em que bloco ela esta. Achada, o resultado
    /// vem do sidecar, conferido pelo hash na mesma posicao: sucesso confirma, e a falha fica
    /// pendente (fonte unica, `unproven`). Nao achada com o finalizado ja
    /// alem da era: venceu, a rede nao aceita mais, e so com todos os donos vendo o numero da conta parado (A4). Sem
    /// registro (o app foi reaberto), nao ha de onde procurar, e fica `notFound`.
    ///
    /// O limite que sobra: "confirmada" tem a inclusao provada por dois RPCs, mas o sucesso da transferencia ainda vem so do
    /// sidecar. Um sidecar que minta "sucesso" de uma transacao que entrou e falhou faz a tela dizer "confirmada" de um
    /// envio que so pagou a taxa; nao leva a pagar duas vezes. A segunda prova e o evento `System.ExtrinsicSuccess` lido
    /// do armazenamento `System.Events` do bloco em dois RPCs, que pede decodificar os eventos com os metadados do runtime.
    public func status(of id: String) async throws -> TransactionStatus {
        let key = id.lowercased()
        guard key.hasPrefix("0x"), key.count == 66, Hex.decode(key) != nil else { throw ReaderError.invalidInput("id") }
        guard var scan = scans[key] else { return .notFound }
        let providers = await live()
        let point = try await checkpoint()
        let finalized = point.number
        if scan.found == nil {
            let last = min(finalized, scan.death, scan.next + Self.scanBatch - 1)
            while scan.next <= last, scan.found == nil {
                let number = scan.next
                let ids = try await Quorum.agree(providers, pool: pool, field: "chain_getBlock") { provider in
                    let hash = try await self.blockHash(provider, number)
                    let block = try await self.call(provider, "chain_getBlock", [.string(Hex.encode(hash, prefix: true))])
                    return try Self.extrinsicIDs(block)
                }
                if let index = ids.firstIndex(of: key) { scan.found = (number, index) }
                scan.next += 1
            }
            // A varredura suspende entre as chamadas: grava so o avanco, sem desfazer o que outra consulta ja anotou.
            if var stored = scans[key] {
                stored.next = max(stored.next, scan.next)
                if stored.found == nil { stored.found = scan.found }
                scans[key] = stored
            }
        }
        guard let found = scan.found else {
            guard finalized > scan.death && scan.next > scan.death else { return .pending }
            // "Venceu" so com a conta parada: o nonce dela no bloco finalizado de dois provedores
            // ainda no da transacao. Se andou, uma transacao com este numero entrou (talvez esta),
            // e a tela nao pode dizer que nada saiu (auditoria de 31/10/2026). O bloco desse nonce
            // tambem tem de estar alem da era: um provedor que diga um finalizado antigo nao escolhe
            // o bloco de antes da transacao entrar (revisao de seguranca de 01/11/2026).
            // Sem a conta e o numero nao ha essa prova, e a varredura sozinha nunca diz "venceu" (a transmissao sempre os
            // anota; antes, sem eles, a ausencia nos blocos bastava).
            guard let sender = scan.sender, let nonce = scan.nonce else { return .pending }
            // A conta que nem existe mais nesse bloco foi esvaziada: algo saiu, nunca "nada saiu".
            guard let current = try await accountNonce(sender, at: point), current <= nonce else {
                return .failed(reason: "nonceUsed")
            }
            // E o numero parado segundo todos os donos, nao so dois (pentest final, A4): sem isso, pendente.
            return await everyoneSeesNonceUnused(sender, nonce: nonce, at: point) ? .failed(reason: "expired") : .pending
        }
        let url = sidecar.adding(path: "blocks/\(found.block)").adding(query: [("noFees", "true"), ("eventDocs", "false"), ("extrinsicDocs", "false")])
        let success = try Self.parseSidecarSuccess(try await transport.send(.get(url, timeout: 30)), index: found.index, id: key)
        scans[key]?.unproven = !success
        // "Falhou" de uma fonte so nao sai daqui: com o sidecar errado, o dono enviaria de novo com o nonce ja usado, e o
        // segundo envio seria um pagamento novo. Fica pendente (`unproven`). O "falhou" com prova depende de ler os
        // `System.Events` do bloco em dois RPCs, ainda nao feito.
        return success ? .confirmed(block: found.block, confirmations: nil) : .pending
    }

    /// O sidecar disse que a transacao entrou num bloco final e a transferencia nao saiu, sem outra fonte que confirme
    /// (`Scan.unproven`).
    public func unproven(_ id: String) -> Bool { scans[id.lowercased()]?.unproven == true }

    // MARK: Historico

    /// As ultimas transferencias de DOT da conta, pelo indexador da Nova. Informativo.
    public func history(owner text: String) async throws -> ActivityPage {
        guard case .success(let owner) = PolkadotAddress.parse(text) else { throw ReaderError.invalidInput("address") }
        if !historyVerified {
            let meta = try StrictJSON.parse(try await transport.send(.post(historyURL, .object([
                "query": .string("{ _metadata { genesisHash } }"),
            ]))))
            let genesis = try meta.field("data", "history").field("_metadata", "history.data").field("genesisHash", "history._metadata").hexData("genesisHash")
            guard genesis == PolkadotRuntime.genesisHash else { throw ReaderError.wrongNetwork }
            historyVerified = true
        }
        let query = """
        query($a: String!) { historyElements(filter: {address: {equalTo: $a}, transfer: {isNull: false}}, \
        orderBy: TIMESTAMP_DESC, first: \(ActivityRules.pageSize)) { nodes { id extrinsicHash timestamp transfer } } }
        """
        let data = try await transport.send(ReaderRequest(
            method: .post, url: historyURL,
            body: StrictJSON.object(["query": .string(query), "variables": .object(["a": .string(owner.ss58)])]).serialized, timeout: 30
        ))
        return try Self.parseHistory(data, owner: owner)
    }

    // MARK: JSON-RPC

    enum RPCFailure: Error { case error(code: Int64, text: String) }

    /// Uma chamada JSON-RPC. Erro do no volta como `RPCFailure` so para a transmissao
    /// classificar; nos outros usos vira `providerError` com o codigo, sem a mensagem.
    nonisolated func call(_ provider: ProviderPool.Provider, _ method: String, _ params: [StrictJSON], timeout: TimeInterval = 10) async throws -> StrictJSON {
        let body = StrictJSON.object(["jsonrpc": .string("2.0"), "id": .int(1), "method": .string(method), "params": .array(params)])
        let data = try await transport.send(ReaderRequest(method: .post, url: provider.baseURL, body: body.serialized, timeout: timeout))
        return try Self.result(data, method: method)
    }

    static func result(_ data: Data, method: String) throws -> StrictJSON {
        let json = try StrictJSON.parse(data)
        if let error = json.optionalField("error") {
            let code = (try? error.field("code", "error").int64("error.code")) ?? 0
            let text = [error.optionalField("message"), error.optionalField("data")].compactMap { try? $0?.string("error") }.joined(separator: " ")
            if method == "author_submitExtrinsic" { throw RPCFailure.error(code: code, text: text) }
            throw ReaderError.providerError(code: ReaderError.sanitized(String(code)))
        }
        return try json.field("result", method)
    }

    private nonisolated func finalizedNumber(_ provider: ProviderPool.Provider) async throws -> UInt64 {
        let hash = try await call(provider, "chain_getFinalizedHead", []).hexData("finalizedHead")
        guard hash.count == 32 else { throw ReaderError.malformed(field: "finalizedHead") }
        let header = try await call(provider, "chain_getHeader", [.string(Hex.encode(hash, prefix: true))])
        return try Self.headerNumber(header)
    }

    private nonisolated func blockHash(_ provider: ProviderPool.Provider, _ number: UInt64) async throws -> [UInt8] {
        let result = try await call(provider, "chain_getBlockHash", [.int(number)])
        guard !result.isNull else { throw ReaderError.malformed(field: "blockHash") }
        let hash = try result.hexData("blockHash")
        guard hash.count == 32 else { throw ReaderError.malformed(field: "blockHash") }
        return hash
    }

    /// A genese do provedor tem de ser a compilada, uma vez por provedor.
    private func ensureGenesis(_ provider: ProviderPool.Provider) async throws {
        guard !verifiedGenesis.contains(provider.name) else { return }
        guard try await blockHash(provider, 0) == PolkadotRuntime.genesisHash else { throw ReaderError.wrongNetwork }
        verifiedGenesis.insert(provider.name)
    }

    private func live() async -> [ProviderPool.Provider] {
        let available = await pool.available()
        return available.isEmpty ? providers : available
    }

    // MARK: Leitura das respostas

    static func accountKey(_ address: PolkadotAddress) -> String {
        Hex.encode(systemAccountPrefix + Blake2b.hash(address.accountID, outputLength: 16) + address.accountID, prefix: true)
    }

    static func optionalHex(_ value: StrictJSON, _ path: String) throws -> [UInt8]? {
        value.isNull ? nil : try value.hexData(path)
    }

    /// Conta sem valor no armazenamento nao existe: tudo zero.
    static func accountInfo(_ raw: [UInt8]?) throws -> PolkadotAccountInfo {
        guard let raw else { return .empty }
        do {
            return try PolkadotAccountInfo.decode(raw)
        } catch {
            throw ReaderError.malformed(field: "System.Account")
        }
    }

    static func headerNumber(_ header: StrictJSON) throws -> UInt64 {
        let text = try header.field("number", "header").string("header.number")
        guard text.hasPrefix("0x"), text.count <= 18, let value = UInt64(text.dropFirst(2), radix: 16) else {
            throw ReaderError.malformed(field: "header.number")
        }
        return value
    }

    static func parseRuntime(_ value: StrictJSON) throws -> PolkadotRuntimeState {
        PolkadotRuntimeState(
            specName: try value.field("specName", "runtime").string("runtime.specName"),
            specVersion: try value.field("specVersion", "runtime").uint32("runtime.specVersion"),
            transactionVersion: try value.field("transactionVersion", "runtime").uint32("runtime.transactionVersion"),
            genesisHash: PolkadotRuntime.genesisHash
        )
    }

    /// `RuntimeDispatchInfo { weight: { ref_time: Compact<u64>, proof_size: Compact<u64> },
    /// class: DispatchClass, partial_fee: u128 }`, nada sobrando.
    static func parsePartialFee(_ bytes: [UInt8]) throws -> BigUInt {
        var reader = PolkadotSCALE.Reader(bytes)
        do {
            _ = try reader.compact()
            _ = try reader.compact()
            guard try reader.byte() <= 2 else { throw ReaderError.malformed(field: "query_info.class") }
            let fee = try reader.unsigned(width: 16)
            try reader.requireEnd()
            return fee
        } catch let error as ReaderError {
            throw error
        } catch {
            throw ReaderError.malformed(field: "query_info")
        }
    }

    /// Os ids (BLAKE2b-256 da extrinsic inteira) de um bloco, na ordem.
    static func extrinsicIDs(_ block: StrictJSON) throws -> [String] {
        let list = try block.field("block", "chain_getBlock").field("extrinsics", "block").array("block.extrinsics")
        return try list.map { PolkadotSignedExtrinsic.id(of: try $0.hexData("extrinsic")) }
    }

    /// O resultado da extrinsic na posicao achada, com o hash conferido.
    static func parseSidecarSuccess(_ data: Data, index: Int, id: String) throws -> Bool {
        let extrinsics = try StrictJSON.parse(data).field("extrinsics", "sidecar").array("sidecar.extrinsics")
        guard extrinsics.indices.contains(index) else { throw ReaderError.responseMismatch(field: "sidecar.extrinsics") }
        let item = extrinsics[index]
        guard try item.field("hash", "sidecar.extrinsic").string("sidecar.hash").lowercased() == id else {
            throw ReaderError.responseMismatch(field: "sidecar.hash")
        }
        return try item.field("success", "sidecar.extrinsic").bool("sidecar.success")
    }

    /// Classifica a recusa do no. O texto e lido aqui e descartado: pode trazer endereco e
    /// valor. Codigos do `sc_rpc_api::author` (1010 invalida, 1011 desconhecida, 1012
    /// banida, 1013 ja importada, 1014 prioridade baixa).
    static func rejection(code: Int64, text: String) -> BroadcastRejection {
        let lower = text.lowercased()
        switch code {
        case 1013: return .alreadyKnown
        case 1014: return .nonceTooLow
        default: break
        }
        if lower.contains("bad signature") || lower.contains("badproof") { return .invalidSignature }
        if lower.contains("inability to pay") || lower.contains("payment") { return .insufficientFunds }
        if lower.contains("outdated") || lower.contains("stale") { return .nonceTooLow }
        if lower.contains("future") { return .nonceTooHigh }
        if lower.contains("ancient") || lower.contains("birth block") { return .expired }
        return .other
    }

    /// Os nos do historico, do mais novo para o mais velho. Enviado: a taxa e do dono.
    /// Recebido de valor zero ou po fica de fora e conta como suspeito.
    static func parseHistory(_ data: Data, owner: PolkadotAddress) throws -> ActivityPage {
        let nodes = try StrictJSON.parse(data).field("data", "history").field("historyElements", "history.data")
            .field("nodes", "history.historyElements").array("history.nodes")
        var items: [ActivityItem] = []
        var suspicious = SuspiciousSummary()
        let asset = Asset.native(.polkadot)
        for node in nodes {
            guard let transfer = node.optionalField("transfer") else { continue }
            let hash = try node.field("extrinsicHash", "history.node").string("history.extrinsicHash").lowercased()
            guard hash.hasPrefix("0x"), hash.count == 66, Hex.decode(hash) != nil else { throw ReaderError.malformed(field: "history.extrinsicHash") }
            let from = try transfer.field("from", "transfer").string("transfer.from")
            let to = try transfer.field("to", "transfer").string("transfer.to")
            let amount = try transfer.field("amount", "transfer").decimalString("transfer.amount")
            let success = try transfer.field("success", "transfer").bool("transfer.success")
            let seconds = try node.field("timestamp", "history.node").decimalString("history.timestamp")
            guard let time = seconds.uint64 else { throw ReaderError.malformed(field: "history.timestamp") }
            let sent = PolkadotAddress.parse(from).map { $0 == owner }
            let received = PolkadotAddress.parse(to).map { $0 == owner }
            let direction: ActivityItem.Direction
            let counterparty: String
            switch (sent, received) {
            case (.success(true), .success(true)): direction = .other; counterparty = to
            case (.success(true), _): direction = .sent; counterparty = to
            case (_, .success(true)): direction = .received; counterparty = from
            default: throw ReaderError.responseMismatch(field: "history.address")
            }
            if direction == .received, success, let suspicion = ActivityRules.judgeIncoming(asset: asset, amount: amount) {
                ActivityRules.count(suspicion, in: &suspicious)
                continue
            }
            let fee = direction == .received ? nil : try transfer.field("fee", "transfer").decimalString("transfer.fee")
            items.append(ActivityItem(
                id: try node.field("id", "history.node").string("history.id"), chainID: Chain.polkadot.id,
                direction: direction, asset: asset, amount: amount, counterparty: counterparty,
                date: Date(timeIntervalSince1970: TimeInterval(time)), status: success ? .confirmed : .failed,
                fee: fee, hash: hash, explorerURL: Chain.polkadot.explorerURL(tx: hash)
            ))
        }
        return ActivityRules.page(chainID: Chain.polkadot.id, items: items, suspicious: suspicious)
    }
}
